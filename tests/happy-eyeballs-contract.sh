#!/usr/bin/env bash
# Happy-eyeballs connect contract checks: see tests/happy-eyeballs-contract.md.
#
#   nix develop -c bash tests/happy-eyeballs-contract.sh HE1
#   nix develop -c bash tests/happy-eyeballs-contract.sh HE2
#   nix develop -c bash tests/happy-eyeballs-contract.sh HE3
#   nix develop -c bash tests/happy-eyeballs-contract.sh HE4
#
# Each check drives a temporary downstream native client against a loopback-only fixture and reads the record it
# prints. The fixture also reports what the listeners accepted: the client's record and the listener's log are
# asserted together, so a record cannot pass on its own say-so. `lean --run` cannot invoke the socket shim's
# native externs, so the checks compile and link a temporary driver instead.
#
# A failure before a scenario's own Then — the build, the driver link, an absent or repeated record, a missing or
# malformed field, a non-numeric reading, or a missing fixture observation — is a setup error with exit 2. A
# scenario's own Then that does not hold exits 1. The two are never confused.
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly RSP=".lake/build/bin/tcpClient.rsp"
readonly WATCHDOG="${LEANIN_WATCHDOG:-120}"
DRIVER=""
failures=0
port6=""
port4=""
portctl=""
record_line=""

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }

# bounded <command...> — run the invocation under the watchdog.
bounded() {
  timeout "$WATCHDOG" "$@"
}

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/happy-eyeballs.XXXXXX")"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
# ordinary target response.
a4_loader_so="$tmp/lp-atomic.so"
a4_atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
a4_netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/a4-loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/a4-loader-build.log")"
fi
[ -f "$a4_atomic_obj" ] ||
  setup_error "missing interpreter object: $a4_atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
[ -f "$a4_netuv_lib" ] ||
  setup_error "missing socket shim archive: $a4_netuv_lib" "run: lake build netuv"
if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" "$a4_atomic_obj" "$a4_netuv_lib" -luv \
    >"$tmp/a4-loader.log" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/a4-loader.log")"
fi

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

# --- the downstream native client the HE scenarios drive ————————————————————————————————————————————————————

# driver_source <path> — write the temporary Lean driver. One fake resolver returns `::1` and then `127.0.0.1`
# in that order, with ports the fixture supplies. Each scenario prints one parsed record.
driver_source() {
  cat >"$1" <<'LEAN'
import LeanIn
import LeanIn.Net

open LeanIn

private def errorName : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def ioE {ε α : Type} (act : IO α) : LeanIn.Task.EAsync ε α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def netIO {α : Type} (act : IO α) : LeanIn.Task.EAsync LeanIn.Net.Error α :=
  ioE act

private def liftIOToNet {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (.io (toString e))) ctx') ctx⟩

private def captureNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def v4Addr (port : UInt16) : Std.Net.SocketAddress :=
  .v4 ⟨⟨#v[127, 0, 0, 1]⟩, port⟩

private def v6Addr (port : UInt16) : Std.Net.SocketAddress :=
  .v6 ⟨Std.Net.IPv6Addr.ofParts 0 0 0 0 0 0 0 1, port⟩

/-- IPv6 first, IPv4 second, with each address carrying its own listener's port. -/
private def orderedResolver (p6 p4 : UInt16) : LeanIn.Net.Resolver :=
  { resolve := fun _ _ => pure #[LeanIn.Net.Resolved.ofAddress (v6Addr p6),
                                   LeanIn.Net.Resolved.ofAddress (v4Addr p4)] }

private def closeQuietly (c : LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let _ ← captureNet (liftIOToNet (LeanIn.Net.Tcp.close c))
  pure ()

private def sendText (c : LeanIn.Net.Tcp.Client) (text : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit :=
  liftIOToNet (LeanIn.Net.Tcp.send c text.toUTF8)

/-- Read until the first newline, or end of stream. At most `limit` reads, so an unexpected silent peer cannot
park the driver forever. -/
private def recvLine (c : LeanIn.Net.Tcp.Client) (limit : Nat := 8) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Option String) := do
  let mut buf := ByteArray.empty
  let mut eof := false
  for _ in [:limit] do
    if !eof && !((String.fromUTF8! buf).toList.contains '\n') then
      match ← captureNet (liftIOToNet (LeanIn.Net.Tcp.recv c 256 none)) with
      | .ok (some bytes) => buf := buf ++ bytes
      | .ok none         => eof := true
      | .error e         => throw e
  if buf.isEmpty then return none
  else return some (String.fromUTF8! buf).trimAsciiEnd.toString

/-- One concurrent close call: close the client, then report on this call's own control connection that it
returned. A completion line that arrives while the staggered loser is still held is the early return this
scenario exists to catch. -/
private def closeReporter (tag : String) (c ctl : LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let r ← captureNet (liftIOToNet (LeanIn.Net.Tcp.close c))
  let text := match r with
    | .ok ()   => "ok"
    | .error e => errorName e
  let _ ← captureNet (sendText ctl s!"close={tag}:{text}\n")
  pure ()

/-- Bind the fixture's four-field verdict line to its named values. Any other shape is not a verdict. -/
private def parseVerdict (line : Option String) : String × String × String × String :=
  match line with
  | none => ("none", "none", "no", "no")
  | some l =>
      match l.splitOn "|" with
      | [w, e, lc, bc] =>
          let winner := (w.drop "winner=".length).toString
          let early := (e.drop "early=".length).toString
          let loser := (lc.drop "loserClosed=".length).toString
          let both := (bc.drop "bothClosed=".length).toString
          if w.startsWith "winner=" && e.startsWith "early=" &&
              lc.startsWith "loserClosed=" && bc.startsWith "bothClosed=" &&
              !winner.isEmpty && !early.isEmpty && !loser.isEmpty && !both.isEmpty then
            (winner, early, loser, both)
          else ("malformed", "malformed", "no", "no")
      | _ => ("malformed", "malformed", "no", "no")

/-- HE1: the first family's attempt stays pending behind a full backlog, the second family wins after the
stagger, and the fixture holds the first family's backlog. Two close calls then run concurrently on the
returned client. The fixture watches its control connections: a close that completes while the held first-family
attempt is still pending is an early return and is reported as such. Only when both closes are still blocked does
the fixture release the backlog, accept the late first-family connection, observe its EOF, and let the closes
return. -/
private def runHe1 (p6 p4 pctl : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let result ← captureNet (LeanIn.Net.Tcp.connectHost "happy.test" p4
    (timeout := 5000)
    (resolver := orderedResolver p6 p4)
    (happyEyeballsDelay := some (250 : Std.Time.Millisecond.Offset)))
  match result with
  | .error e =>
      netIO (IO.println s!"happy|he1|result={errorName e}|winner=none|early=none|loserClosed=no|bothClosed=no")
  | .ok c => do
      let won ← captureNet (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback pctl))
      let ca ← captureNet (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback pctl))
      let cb ← captureNet (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback pctl))
      match won, ca, cb with
      | .ok w, .ok a, .ok b => do
          let ha ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.spawn (closeReporter "A" c a))
          let hb ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.spawn (closeReporter "B" c b))
          let _ ← captureNet (sendText w "won\n")
          let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await ha)
          let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hb)
          let got ← captureNet (recvLine w)
          closeQuietly w
          closeQuietly a
          closeQuietly b
          let line := match got with
            | .ok l => l
            | .error _ => none
          let (winner, early, loser, both) := parseVerdict line
          netIO (IO.println s!"happy|he1|result=ok|winner={winner}|early={early}|loserClosed={loser}|bothClosed={both}")
      | _, _, _ => do
          closeQuietly c
          netIO (IO.println "happy|he1|result=ok|winner=none|early=none|loserClosed=no|bothClosed=no")

/-- HE2: the first family's port is closed, so the staggered path must fail over to the second family at once
and carry the exchange under one total budget. The stagger is far longer than the budget, so waiting for it
instead of failing over immediately would leave the call `.deadline`. -/
private def runHe2 (p6 p4 : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let result ← captureNet (LeanIn.Net.Tcp.connectHost "happy.test" p4
    (timeout := 2000)
    (resolver := orderedResolver p6 p4)
    (happyEyeballsDelay := some (60000 : Std.Time.Millisecond.Offset)))
  match result with
  | .error e =>
      netIO (IO.println s!"happy|he2|result={errorName e}|received=-")
  | .ok c =>
      let reply ←
        match ← captureNet (sendText c "he2\n") with
        | .error _ => pure "-"
        | .ok () => do
            match ← captureNet (recvLine c) with
            | .ok (some s) => pure (if s.isEmpty then "-" else s)
            | _ => pure "-"
      closeQuietly c
      netIO (IO.println s!"happy|he2|result=ok|received={reply}")

/-- HE3: no stagger option. The first family's pending attempt consumes the whole budget, so the call reports
`.deadline` and the second family is never attempted. -/
private def runHe3 (p6 p4 : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let result ← captureNet (LeanIn.Net.Tcp.connectHost "happy.test" p4
    (timeout := 1500)
    (resolver := orderedResolver p6 p4))
  match result with
  | .error e =>
      netIO (IO.println s!"happy|he3|result={errorName e}")
  | .ok c =>
      closeQuietly c
      netIO (IO.println "happy|he3|result=ok")

/-- Bind the fixture's two-field accept-count line to its two named values. -/
private def parseAccepts (line : Option String) : String × String :=
  match line with
  | none => ("unknown", "unknown")
  | some l =>
      match l.splitOn "|" with
      | [a, b] =>
          let v6 := (a.drop "accepted6=".length).toString
          let v4 := (b.drop "accepted4=".length).toString
          if a.startsWith "accepted6=" && b.startsWith "accepted4=" &&
              !v6.isEmpty && !v4.isEmpty then
            (v6, v4)
          else ("unknown", "unknown")
      | _ => ("unknown", "unknown")

/-- HE4: both families' backlogs are held, so the first attempt and the staggered second attempt both stay
pending and the one shared budget ends the call with `.deadline`. The driver signals that typed result on a
third loopback control connection; the fixture releases both backlogs and reports how many connections either
listener accepted that were not its own marked filler connections. A started attempt's native connect is closed
at the same shared-budget deadline, so nothing it submitted can be accepted after the return. -/
private def runHe4 (p6 p4 pctl : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let result ← captureNet (LeanIn.Net.Tcp.connectHost "happy.test" p4
    (timeout := 2500)
    (resolver := orderedResolver p6 p4)
    (happyEyeballsDelay := some (500 : Std.Time.Millisecond.Offset)))
  let resultText ←
    match result with
    | .error e => pure (errorName e)
    | .ok c => do
        closeQuietly c
        pure "ok"
  let counts ←
    match ← captureNet (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback pctl)) with
    | .error _ => pure ("unknown", "unknown")
    | .ok c => do
        let _ ← captureNet (sendText c s!"result={resultText}\n")
        let line ← captureNet (recvLine c)
        closeQuietly c
        match line with
        | .ok l => pure (parseAccepts l)
        | .error _ => pure ("unknown", "unknown")
  let (a6, a4) := counts
  netIO (IO.println s!"happy|he4|result={resultText}|accepted6={a6}|accepted4={a4}")

private def parsePort (s : String) : UInt16 := (s.toNat?.getD 0).toUInt16

private def runScenario (prog : LeanIn.Task.EAsync LeanIn.Net.Error Unit) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except LeanIn.Net.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
      IO.eprintln s!"happy|driver-error={errorName err}"
      return 1

public def main (args : List String) : IO UInt32 := do
  match args with
  | "he1" :: p6 :: p4 :: ctl :: _ => runScenario (runHe1 (parsePort p6) (parsePort p4) (parsePort ctl))
  | "he2" :: p6 :: p4 :: _ => runScenario (runHe2 (parsePort p6) (parsePort p4))
  | "he3" :: p6 :: p4 :: _ => runScenario (runHe3 (parsePort p6) (parsePort p4))
  | "he4" :: p6 :: p4 :: ctl :: _ => runScenario (runHe4 (parsePort p6) (parsePort p4) (parsePort ctl))
  | _ =>
      IO.eprintln "happy-eyeballs driver: expected he1|he2|he3 with two ports or he4 with three"
      return 2
LEAN
}

# build_driver — refresh the native link response, compile the temporary driver to C, and link it against the
# response with the executable's main object removed and the resolver object added if the response omits it.
build_driver() {
  local link="$tmp/link.rsp" obj

  bounded lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "lake build tcpClient failed" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"

  driver_source "$tmp/HappyEyeballs.lean"
  bounded lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/HappyEyeballs.c" <"$tmp/HappyEyeballs.lean" \
    >"$tmp/lean.log" 2>&1 ||
    setup_error "the temporary driver did not compile" "$(tail -n 20 "$tmp/lean.log")"
  [ -s "$tmp/HappyEyeballs.c" ] || setup_error "the temporary driver produced no C output"

  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$link" ||
    setup_error "could not read the link response file: $RSP"
  if ! grep -q 'LeanIn/Net/Resolver\.c\.o\.export' "$link"; then
    obj="$repo_root/.lake/build/ir/LeanIn/Net/Resolver.c.o.export"
    [ -f "$obj" ] || setup_error "the resolver object is absent from the link response and the build tree" "$obj"
    printf '"%s"\n' "$obj" >>"$link"
  fi
  bounded lake env leanc -o "$tmp/happyDriver" "$tmp/HappyEyeballs.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the temporary driver did not link" "$(tail -n 20 "$tmp/link.log")"
  [ -x "$tmp/happyDriver" ] || setup_error "the temporary driver was not produced"
  DRIVER="$tmp/happyDriver"
}

# --- the loopback fixture ——————————————————————————————————————————————————————————————————————————————————————

# The fixture owns every listener in the check. It prints `v6=<port>` and `v4=<port>`, holds the IPv6 backlog
# with pending filler connections where a scenario needs the first attempt to stay pending, and writes one
# observation line to its log before it exits. Nothing leaves the loopback interface.
#
#   he1  hold the IPv6 backlog and accept three control connections; once the driver reports `won`, watch for
#        any close completion during a held guard, then release the backlog, accept the late IPv6 connection
#        and record whether it ends in EOF, and answer the close/EOF verdict on the `won` control connection.
#   he2  bind and close an IPv6 port, echo `v4` on the IPv4 listener, and record whether that listener accepted.
#   he3  hold the IPv6 backlog and record whether the IPv4 listener accepted anything.
#   he4  hold both backlogs and accept the driver's control connection; after the driver reports its typed
#        result, release both backlogs and count any connection that is not one of the fixture's marked
#        backlog fillers, then answer those two counts on the control connection.
start_fixture() {
  local mode="$1" log="$2" ports="$3"
  python3 -u - "$mode" "$log" >"$ports" 2>"$tmp/fixture.err" <<'PY' &
import select, socket, sys, time

mode = sys.argv[1]
logfile = sys.argv[2]


def write_log(text):
    with open(logfile, "w") as f:
        f.write(text + "\n")
        f.flush()


def listen_v6():
    s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("::1", 0))
    s.listen(0)
    return s


def listen_v4():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0))
    s.listen(8)
    return s


def fill_backlog(listener, count=16):
    port = listener.getsockname()[1]
    held = []
    for _ in range(count):
        c = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        c.setblocking(False)
        try:
            c.connect_ex(("::1", port))
        except OSError:
            pass
        held.append(c)
    time.sleep(0.2)
    return held


def recv_until_newline(conn, limit=4096):
    conn.settimeout(5)
    buf = b""
    try:
        while b"\n" not in buf and len(buf) < limit:
            data = conn.recv(256)
            if not data:
                break
            buf += data
    except socket.timeout:
        pass
    return buf.decode("utf-8", "replace").strip()


def establish_fillers(family, host, count=4, marker=b"F"):
    """Fill the accept queue with completed connections the fixture never accepts.

    Each completed filler is marked on its client end, so a released connection carrying the marker is this
    fixture's own backlog and anything else is a client attempt that outlived its deadline.
    """
    s = socket.socket(family, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((host, 0))
    s.listen(1)
    port = s.getsockname()[1]
    held = []
    for _ in range(count):
        c = socket.socket(family, socket.SOCK_STREAM)
        c.setblocking(False)
        try:
            c.connect_ex((host, port))
        except OSError:
            c.close()
            break
        _, writable, _ = select.select([], [c], [], 1.0)
        if not writable or c.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) != 0:
            c.close()
            break
        c.setblocking(True)
        try:
            c.sendall(marker)
        except OSError:
            c.close()
            break
        held.append(c)
    return s, held


def release_and_count(listener, guard=6.0, marker=b"F"):
    """Accept everything the listener queued, returning how many accepts were not marked fillers."""
    leaks = 0
    deadline = time.time() + guard
    listener.settimeout(0.5)
    while time.time() < deadline:
        try:
            conn, _ = listener.accept()
        except socket.timeout:
            continue
        conn.settimeout(0.5)
        try:
            data = conn.recv(16)
        except socket.timeout:
            data = None
        except OSError:
            data = b""
        conn.close()
        if data != marker:
            leaks += 1
    return leaks


def release_and_observe(listener, guard=10.0):
    """Accept the queued first-family connections until one ends in EOF, or the guard expires."""
    eof = "no"
    accepted = 0
    deadline = time.time() + guard
    listener.settimeout(0.5)
    while time.time() < deadline:
        try:
            late, _ = listener.accept()
        except socket.timeout:
            continue
        accepted += 1
        late.settimeout(0.4)
        try:
            data = late.recv(256)
            if data == b"":
                eof = "yes"
                late.close()
                break
        except socket.timeout:
            pass
        late.close()
    return eof, accepted


if mode == "he1":
    l6 = listen_v6()
    l4 = listen_v4()
    ctl = listen_v4()
    held = fill_backlog(l6)
    print("v6=%d" % l6.getsockname()[1], flush=True)
    print("v4=%d" % l4.getsockname()[1], flush=True)
    print("ctl=%d" % ctl.getsockname()[1], flush=True)
    ctl.settimeout(8)
    controls = []
    try:
        while len(controls) < 3:
            conn, _ = ctl.accept()
            controls.append(conn)
    except socket.timeout:
        write_log("he1|control=no|early=none|v6Accepted=0|loserEof=no|bothClosed=no")
        sys.exit(0)
    buffers = {c: b"" for c in controls}
    won = None
    early = None
    closed = set()
    released = False
    winner = "none"
    winner_conn = None
    eof = "no"
    vaccepted = 0
    hold_until = None
    deadline = time.time() + 30
    while time.time() < deadline:
        readable, _, _ = select.select(controls, [], [], 0.1)
        for c in readable:
            try:
                data = c.recv(256)
            except OSError:
                data = b""
            if not data:
                continue
            buffers[c] += data
            while b"\n" in buffers[c]:
                raw, buffers[c] = buffers[c].split(b"\n", 1)
                text = raw.decode("utf-8", "replace").strip()
                if text == "won":
                    won = c
                elif text.startswith("close="):
                    tag = text[len("close="):].split(":", 1)[0]
                    closed.add(tag)
                    if not released and early is None:
                        early = tag
        if won is not None and not released:
            if hold_until is None:
                hold_until = time.time() + 2.0
            if time.time() >= hold_until:
                l4.settimeout(2.0)
                try:
                    winner_conn, _ = l4.accept()
                    winner = "v4"
                except socket.timeout:
                    winner = "none"
                eof, vaccepted = release_and_observe(l6)
                released = True
        if released and len(closed) >= 2:
            break
    both = "yes" if len(closed) >= 2 else "no"
    verdict = "winner=%s|early=%s|loserClosed=%s|bothClosed=%s" % (
        winner, early or "none", eof, both)
    if won is not None:
        try:
            won.sendall((verdict + "\n").encode())
        except OSError:
            pass
    write_log("he1|control=yes|early=%s|v6Accepted=%d|loserEof=%s|bothClosed=%s"
              % (early or "none", vaccepted, eof, both))
    sys.exit(0)

if mode == "he2":
    probe = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    probe.bind(("::1", 0))
    closed_port = probe.getsockname()[1]
    probe.close()
    l4 = listen_v4()
    print("v6=%d" % closed_port, flush=True)
    print("v4=%d" % l4.getsockname()[1], flush=True)
    l4.settimeout(12)
    try:
        conn, _ = l4.accept()
    except socket.timeout:
        write_log("he2|v4Accepted=0|payload=none")
        sys.exit(0)
    payload = recv_until_newline(conn)
    try:
        conn.sendall(b"v4\n")
    except OSError:
        pass
    conn.close()
    write_log("he2|v4Accepted=1|payload=%s" % (payload or "none"))
    sys.exit(0)

if mode == "he3":
    l6 = listen_v6()
    l4 = listen_v4()
    held = fill_backlog(l6)
    print("v6=%d" % l6.getsockname()[1], flush=True)
    print("v4=%d" % l4.getsockname()[1], flush=True)
    accepted = 0
    l4.settimeout(6)
    try:
        conn, _ = l4.accept()
        accepted = 1
        conn.close()
    except socket.timeout:
        pass
    write_log("he3|v4Accepted=%d" % accepted)
    sys.exit(0)

if mode == "he4":
    l6, held6 = establish_fillers(socket.AF_INET6, "::1")
    l4, held4 = establish_fillers(socket.AF_INET, "127.0.0.1")
    ctl = listen_v4()
    print("v6=%d" % l6.getsockname()[1], flush=True)
    print("v4=%d" % l4.getsockname()[1], flush=True)
    print("ctl=%d" % ctl.getsockname()[1], flush=True)
    ctl.settimeout(20)
    try:
        control, _ = ctl.accept()
    except socket.timeout:
        write_log("he4|signal=none|accepted6=0|accepted4=0")
        sys.exit(0)
    payload = recv_until_newline(control)
    signal = payload[len("result="):] if payload.startswith("result=") else "malformed"
    leaks6 = release_and_count(l6)
    leaks4 = release_and_count(l4)
    try:
        control.sendall(("accepted6=%d|accepted4=%d\n" % (leaks6, leaks4)).encode())
    except OSError:
        pass
    control.close()
    write_log("he4|signal=%s|accepted6=%d|accepted4=%d" % (signal, leaks6, leaks4))
    sys.exit(0)

sys.exit(3)
PY
  server_pid=$!
}

stop_fixture() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
  fi
}

# read_ports <file> — bind the fixture's two reported ports to port6 and port4.
read_ports() {
  local file="$1" p6 p4 tries=0
  while [ "$tries" -lt 200 ]; do
    p6="$(sed -n 's/^v6=//p' "$file" 2>/dev/null | head -n 1)"
    p4="$(sed -n 's/^v4=//p' "$file" 2>/dev/null | head -n 1)"
    if [ -n "$p6" ] && [ -n "$p4" ]; then
      port6="$p6"
      port4="$p4"
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.05
  done
  return 1
}

# read_ctl <file> — bind the fixture's control port to portctl.
read_ctl() {
  local file="$1" p tries=0
  while [ "$tries" -lt 200 ]; do
    p="$(sed -n 's/^ctl=//p' "$file" 2>/dev/null | head -n 1)"
    if [ -n "$p" ]; then
      portctl="$p"
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.05
  done
  return 1
}

# await_log <file> — wait for the fixture's single observation line.
await_log() {
  local file="$1" tries=0
  while [ "$tries" -lt 300 ]; do
    [ -s "$file" ] && return 0
    tries=$((tries + 1))
    sleep 0.05
  done
  return 1
}

# run_driver <scenario> <p6> <p4> [control] — run one driver scenario and bind its single record line to
# record_line. HE4 takes the fixture's control port as a third port.
run_driver() {
  local scenario="$1" p6="$2" p4="$3" pctl="${4:-}" output status lines
  record_line=""
  if [ -n "$pctl" ]; then
    output="$(bounded "$DRIVER" "$scenario" "$p6" "$p4" "$pctl" 2>&1)"
  else
    output="$(bounded "$DRIVER" "$scenario" "$p6" "$p4" 2>&1)"
  fi
  status=$?
  [ "$status" -eq 124 ] &&
    setup_error "$scenario: the driver did not finish within ${WATCHDOG}s" \
      "output: [$output]" \
      "the invocation was bounded, not budgeted; nothing is asserted either way"
  [ "$status" -eq 0 ] ||
    setup_error "$scenario: the driver exited $status" "output: [$output]"
  lines="$(grep -c "^happy|$scenario|" <<<"$output" || true)"
  [ "$lines" -eq 1 ] ||
    setup_error "$scenario: the driver's record is missing or repeated" \
      "expected exactly one happy|$scenario| record, saw ${lines:-0}" \
      "exit status: $status (context only)" "output: [$output]"
  printf -v record_line '%s' "$(grep "^happy|$scenario|" <<<"$output")"
}

# --- HE1 — concurrent closes outlast the held first-family attempt and its cleanup ——————————————————————————

check_he1() {
  local line body result_text winner early loser both fline fbody control fearly vaccepted loser_eof fboth bad=0

  start_fixture he1 "$tmp/he1.log" "$tmp/he1.ports"
  read_ports "$tmp/he1.ports" ||
    { stop_fixture; setup_error "HE1: the loopback fixture did not report its ports" "$(cat "$tmp/fixture.err")"; }
  read_ctl "$tmp/he1.ports" ||
    { stop_fixture; setup_error "HE1: the loopback fixture did not report its control port" "$(cat "$tmp/fixture.err")"; }
  run_driver he1 "$port6" "$port4" "$portctl"
  if ! await_log "$tmp/he1.log"; then
    stop_fixture
    setup_error "HE1: the fixture did not report its observation" "driver record: [$record_line]"
  fi
  stop_fixture

  line="$record_line"
  body="${line#happy|he1|}"
  record_is "$body" result winner early loserClosed bothClosed ||
    setup_error "HE1: the driver's record is not the fixture's shape" "record: [$line]"
  bound_field result_text result "$body" "HE1 driver record"
  bound_field winner winner "$body" "HE1 driver record"
  bound_field early early "$body" "HE1 driver record"
  bound_field loser loserClosed "$body" "HE1 driver record"
  bound_field both bothClosed "$body" "HE1 driver record"

  fline="$(head -n 1 "$tmp/he1.log")"
  fbody="${fline#he1|}"
  record_is "$fbody" control early v6Accepted loserEof bothClosed ||
    setup_error "HE1: the fixture's observation is not the expected shape" "fixture: [$fline]"
  bound_field control control "$fbody" "HE1 fixture observation"
  bound_field fearly early "$fbody" "HE1 fixture observation"
  bound_nat_field vaccepted v6Accepted "$fbody" "HE1 fixture observation"
  bound_field loser_eof loserEof "$fbody" "HE1 fixture observation"
  bound_field fboth bothClosed "$fbody" "HE1 fixture observation"

  [ "$result_text" = "ok" ] || bad=1
  [ "$winner" = "v4" ] || bad=1
  [ "$early" = "none" ] || bad=1
  [ "$loser" = "yes" ] || bad=1
  [ "$both" = "yes" ] || bad=1
  [ "$control" = "yes" ] || bad=1
  [ "$fearly" = "none" ] || bad=1
  [ "$vaccepted" -ge 1 ] || bad=1
  [ "$loser_eof" = "yes" ] || bad=1
  [ "$fboth" = "yes" ] || bad=1

  # An early completion is an assertion outcome: a close returned while the held first-family attempt was
  # still pending, before the fixture released the backlog or observed the late attempt's EOF.
  if [ "$bad" -ne 0 ]; then
    note "HE1|fail|$line"
    note "  fixture|$fline"
    [ "$result_text" = "ok" ] ||
      note "  result=$result_text, expected ok: the second family must be returned under the one deadline"
    [ "$winner" = "v4" ] ||
      note "  winner=$winner, expected v4: the fixture's IPv4 listener must accept the returned client"
    [ "$early" = "none" ] || [ "$fearly" = "none" ] ||
      note "  early=$early (fixture $fearly), expected none: a concurrent close returned while the held first-family attempt was still pending"
    [ "$loser" = "yes" ] || [ "$loser_eof" = "yes" ] ||
      note "  loserClosed=$loser (fixture $loser_eof), expected yes: the late successful attempt must be closed"
    [ "$both" = "yes" ] || [ "$fboth" = "yes" ] ||
      note "  bothClosed=$both (fixture $fboth), expected yes: both concurrent closes must return after the release"
    [ "$control" = "yes" ] ||
      note "  control=$control, expected yes: the fixture must accept all three control connections"
    [ "$vaccepted" -ge 1 ] ||
      note "  v6Accepted=$vaccepted, expected at least one: the released attempt must be accepted"
    return 1
  fi
  note "HE1|ok|$line"
  note "  fixture|$fline"
}

# --- HE2 — a refused first family fails over under the same budget ————————————————————————————————————————————

check_he2() {
  local line body result_text received fline fbody accepted payload bad=0

  start_fixture he2 "$tmp/he2.log" "$tmp/he2.ports"
  read_ports "$tmp/he2.ports" ||
    { stop_fixture; setup_error "HE2: the loopback fixture did not report its ports" "$(cat "$tmp/fixture.err")"; }
  run_driver he2 "$port6" "$port4"
  if ! await_log "$tmp/he2.log"; then
    stop_fixture
    setup_error "HE2: the fixture did not report its observation" "driver record: [$record_line]"
  fi
  stop_fixture

  line="$record_line"
  body="${line#happy|he2|}"
  record_is "$body" result received ||
    setup_error "HE2: the driver's record is not the fixture's shape" "record: [$line]"
  bound_field result_text result "$body" "HE2 driver record"
  bound_field received received "$body" "HE2 driver record"

  fline="$(head -n 1 "$tmp/he2.log")"
  fbody="${fline#he2|}"
  record_is "$fbody" v4Accepted payload ||
    setup_error "HE2: the fixture's observation is not the expected shape" "fixture: [$fline]"
  bound_nat_field accepted v4Accepted "$fbody" "HE2 fixture observation"
  bound_field payload payload "$fbody" "HE2 fixture observation"

  [ "$result_text" = "ok" ] ||
    bad=1
  [ "$received" = "v4" ] || bad=1
  [ "$accepted" -eq 1 ] || bad=1
  [ "$payload" = "he2" ] || bad=1

  if [ "$bad" -ne 0 ]; then
    note "HE2|fail|$line"
    note "  fixture|$fline"
    [ "$result_text" = "ok" ] ||
      note "  result=$result_text, expected ok: a refused first family must not end the staggered connect"
    [ "$received" = "v4" ] ||
      note "  received=$received, expected v4: the payload must come from the second family's echo listener"
    [ "$accepted" -eq 1 ] ||
      note "  v4Accepted=$accepted, expected 1: the second family must be attempted and accepted exactly once"
    [ "$payload" = "he2" ] ||
      note "  payload=$payload, expected he2: the accepted connection must carry the client's payload"
    return 1
  fi
  note "HE2|ok|$line"
  note "  fixture|$fline"
}

# --- HE3 — no option keeps the sequential order ————————————————————————————————————————————————————————————————

check_he3() {
  local line body result_text fline fbody accepted bad=0

  start_fixture he3 "$tmp/he3.log" "$tmp/he3.ports"
  read_ports "$tmp/he3.ports" ||
    { stop_fixture; setup_error "HE3: the loopback fixture did not report its ports" "$(cat "$tmp/fixture.err")"; }
  run_driver he3 "$port6" "$port4"
  if ! await_log "$tmp/he3.log"; then
    stop_fixture
    setup_error "HE3: the fixture did not report its observation" "driver record: [$record_line]"
  fi
  stop_fixture

  line="$record_line"
  body="${line#happy|he3|}"
  record_is "$body" result ||
    setup_error "HE3: the driver's record is not the fixture's shape" "record: [$line]"
  bound_field result_text result "$body" "HE3 driver record"

  fline="$(head -n 1 "$tmp/he3.log")"
  fbody="${fline#he3|}"
  record_is "$fbody" v4Accepted ||
    setup_error "HE3: the fixture's observation is not the expected shape" "fixture: [$fline]"
  bound_nat_field accepted v4Accepted "$fbody" "HE3 fixture observation"

  [ "$result_text" = "deadline" ] ||
    bad=1
  [ "$accepted" -eq 0 ] || bad=1

  if [ "$bad" -ne 0 ]; then
    note "HE3|fail|$line"
    note "  fixture|$fline"
    [ "$result_text" = "deadline" ] ||
      note "  result=$result_text, expected deadline: the first pending attempt must consume the whole budget"
    [ "$accepted" -eq 0 ] ||
      note "  v4Accepted=$accepted, expected 0: without the option the second family must not be attempted"
    return 1
  fi
  note "HE3|ok|$line"
  note "  fixture|$fline"
}

# --- HE4 — the shared budget ends two pending families without leaking a connection ————————————————————————————

check_he4() {
  local line body result_text a6 a4 fline fbody signal fa6 fa4 bad=0

  start_fixture he4 "$tmp/he4.log" "$tmp/he4.ports"
  read_ports "$tmp/he4.ports" ||
    { stop_fixture; setup_error "HE4: the loopback fixture did not report its family ports" "$(cat "$tmp/fixture.err")"; }
  read_ctl "$tmp/he4.ports" ||
    { stop_fixture; setup_error "HE4: the loopback fixture did not report its control port" "$(cat "$tmp/fixture.err")"; }
  run_driver he4 "$port6" "$port4" "$portctl"
  if ! await_log "$tmp/he4.log"; then
    stop_fixture
    setup_error "HE4: the fixture did not report its observation" "driver record: [$record_line]"
  fi
  stop_fixture

  line="$record_line"
  body="${line#happy|he4|}"
  record_is "$body" result accepted6 accepted4 ||
    setup_error "HE4: the driver's record is not the fixture's shape" "record: [$line]"
  bound_field result_text result "$body" "HE4 driver record"
  bound_nat_field a6 accepted6 "$body" "HE4 driver record"
  bound_nat_field a4 accepted4 "$body" "HE4 driver record"

  fline="$(head -n 1 "$tmp/he4.log")"
  fbody="${fline#he4|}"
  record_is "$fbody" signal accepted6 accepted4 ||
    setup_error "HE4: the fixture's observation is not the expected shape" "fixture: [$fline]"
  bound_field signal signal "$fbody" "HE4 fixture observation"
  bound_nat_field fa6 accepted6 "$fbody" "HE4 fixture observation"
  bound_nat_field fa4 accepted4 "$fbody" "HE4 fixture observation"

  [ "$signal" = "none" ] &&
    setup_error "HE4: the fixture never accepted the driver's control connection" \
      "driver record: [$line]"

  [ "$result_text" = "deadline" ] || bad=1
  [ "$a6" -eq 0 ] || bad=1
  [ "$a4" -eq 0 ] || bad=1
  [ "$signal" = "deadline" ] || bad=1
  [ "$fa6" -eq 0 ] || bad=1
  [ "$fa4" -eq 0 ] || bad=1

  if [ "$bad" -ne 0 ]; then
    note "HE4|fail|$line"
    note "  fixture|$fline"
    [ "$result_text" = "deadline" ] ||
      note "  result=$result_text, expected deadline: one shared budget must end both pending attempts"
    [ "$signal" = "deadline" ] ||
      note "  signal=$signal, expected deadline: the control connection must carry the typed result"
    [ "$a6" -eq 0 ] || [ "$fa6" -eq 0 ] ||
      note "  accepted6=$a6 (fixture $fa6), expected 0: no started attempt may reach the IPv6 listener after the return"
    [ "$a4" -eq 0 ] || [ "$fa4" -eq 0 ] ||
      note "  accepted4=$a4 (fixture $fa4), expected 0: no started attempt may reach the IPv4 listener after the return"
    return 1
  fi
  note "HE4|ok|$line"
  note "  fixture|$fline"
}

# --- dispatch ————————————————————————————————————————————————————————————————————————————————————————————————————

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected HE1, HE2, HE3 or HE4"
fi
for id in "$@"; do
  case "$id" in
  HE1 | HE2 | HE3 | HE4) : ;;
  *) setup_error "unknown scenario: $id" "expected HE1, HE2, HE3 or HE4" ;;
  esac
done

build_driver

for id in "$@"; do
  case "$id" in
  HE1) check_he1 || failures=$((failures + 1)) ;;
  HE2) check_he2 || failures=$((failures + 1)) ;;
  HE3) check_he3 || failures=$((failures + 1)) ;;
  HE4) check_he4 || failures=$((failures + 1)) ;;
  esac
done

exit "$failures"

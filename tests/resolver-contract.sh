#!/usr/bin/env bash
# Resolver seam contract checks: see tests/resolver-contract.md.
#
#   nix develop -c bash tests/resolver-contract.sh R1
#   nix develop -c bash tests/resolver-contract.sh R2
#   nix develop -c bash tests/resolver-contract.sh R3
#   nix develop -c bash tests/resolver-contract.sh DOC1
#
# R1-R3 drive a temporary downstream native client against a loopback-only fixture and read the records it
# prints; the fixture builds `tcpClient` first so Lake refreshes the native link response it links against. DOC1
# reads the resolver seam's documentation and its implementation backing.
#
# A failure before a scenario's own assertion — the build, the driver link, an absent or repeated record, a
# malformed field, a non-numeric reading, or a false affirmative control — is a setup error with exit 2. A
# scenario's own Then that does not hold exits 1. The two are never confused.
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly RSP=".lake/build/bin/tcpClient.rsp"
readonly WATCHDOG="${LEANIN_WATCHDOG:-300}"
DRIVER=""
failures=0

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
tmp="$(mktemp -d "$repo_root/.lake/resolver.XXXXXX")"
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

# tokens <record> — the |-separated fields of a record, one per line, the final line newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field, from a repeat of the key, or
# from the tail of a longer one.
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

# bound_nat_field <variable> <key> <record> <what> — bind the record's single numeric `key` value, or report a
# setup error naming <what>. It writes through `printf -v` rather than stdout so that a setup error here exits
# this shell instead of a command-substitution subshell.
bound_nat_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  is_nat "$val" ||
    setup_error "$what's $key is not a numeric reading" "record: [$rec]" "$key=$val"
  printf -v "$var" '%s' "$val"
}

# bound_field <variable> <key> <record> <what> — bind the record's single nonempty `key` value.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# --- the downstream native client the R scenarios drive ——————————————————————————————————————————————————————

# driver_source <path> — write the temporary Lean driver. It imports the public `LeanIn` toolkit and the
# `LeanIn.Net` umbrella, records each fake-resolution call, reads the native started counter around each
# operation, and prints one parsed record per scenario.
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

private def exchange (c : LeanIn.Net.Tcp.Client) (msg : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error String := do
  liftIOToNet (LeanIn.Net.Tcp.send c msg.toUTF8)
  let read ← captureNet (liftIOToNet (LeanIn.Net.Tcp.recv c 4096 none))
  match read with
  | .ok (some bytes) => return String.fromUTF8! bytes
  | .ok none => return "eof"
  | .error e => throw e

private def closeQuietly (c : LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let _ ← captureNet (liftIOToNet (LeanIn.Net.Tcp.close c))
  pure ()

private def connectAndEcho (c : LeanIn.Net.Tcp.Client) (msg : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error String := do
  let r ← captureNet (exchange c msg)
  closeQuietly c
  match r with
  | .ok s => return s
  | .error e => return s!"error:{errorName e}"

private def callHost (seen : Array (String × Nat)) : String :=
  match seen[0]? with
  | some (h, _) => h
  | none => "-"

private def callPort (seen : Array (String × Nat)) : String :=
  match seen[0]? with
  | some (_, p) => toString p
  | none => "-"

private def runR1 (port : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let s0 ← netIO LeanIn.Runtime.Io.resolveStats
  let control ← captureNet (LeanIn.Net.Tcp.connectHost "127.0.0.1" port)
  let controlText ← match control with
    | .ok c => connectAndEcho c "control"
    | .error e => pure s!"error:{errorName e}"
  let s1 ← netIO LeanIn.Runtime.Io.resolveStats
  let calls ← netIO (IO.mkRef (#[] : Array (String × Nat)))
  let fake : LeanIn.Net.Resolver :=
    { resolve := fun host p => do
        let seen ← ioE calls.get
        let _ ← ioE (calls.set (seen.push (host, p)))
        return #[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback port)] }
  let s2 ← netIO LeanIn.Runtime.Io.resolveStats
  let injected ← captureNet (LeanIn.Net.Tcp.connectHost "127.0.0.2" port (resolver := fake))
  let injectedText ← match injected with
    | .ok c => connectAndEcho c "injected"
    | .error e => pure s!"error:{errorName e}"
  let s3 ← netIO LeanIn.Runtime.Io.resolveStats
  let seen ← netIO calls.get
  netIO (IO.println s!"resolve|r1|defaultStartedDelta={s1.started - s0.started}|injectedStartedDelta={s3.started - s2.started}|calls={seen.size}|callHost={callHost seen}|callPort={callPort seen}|control={controlText}|injected={injectedText}")

private def runRefusal (id : String) (failure : LeanIn.Runtime.Io.ResolveFailure) (port : UInt16) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let calls ← netIO (IO.mkRef (#[] : Array (String × Nat)))
  let fake : LeanIn.Net.Resolver :=
    { resolve := fun host p => do
        let seen ← ioE calls.get
        let _ ← ioE (calls.set (seen.push (host, p)))
        throw failure }
  let result ← captureNet (LeanIn.Net.Tcp.connectHost "127.0.0.2" port (resolver := fake))
  let text ← match result with
    | .ok c => do closeQuietly c; pure "none"
    | .error e => pure (errorName e)
  let seen ← netIO calls.get
  netIO (IO.println s!"resolve|{id}|calls={seen.size}|callHost={callHost seen}|callPort={callPort seen}|connect={text}")

private def parsePort (s : String) : UInt16 := (s.toNat?.getD 0).toUInt16

private def runScenario (prog : LeanIn.Task.EAsync LeanIn.Net.Error Unit) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except LeanIn.Net.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
      IO.eprintln s!"resolve|driver-error={errorName err}"
      return 1

public def main (args : List String) : IO UInt32 := do
  match args with
  | "r1" :: p :: _ => runScenario (runR1 (parsePort p))
  | "r2" :: p :: _ => runScenario (runRefusal "r2" (.failed "resolver-contract: scripted refusal") (parsePort p))
  | "r3" :: p :: _ => runScenario (runRefusal "r3" (.local "resolver-contract: scripted local failure") (parsePort p))
  | _ =>
      IO.eprintln "resolver-contract driver: expected r1|r2|r3 and a port"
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

  driver_source "$tmp/ResolverContract.lean"
  bounded lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/ResolverContract.c" <"$tmp/ResolverContract.lean" \
    >"$tmp/lean.log" 2>&1 ||
    setup_error "the temporary driver did not compile" "$(tail -n 20 "$tmp/lean.log")"
  [ -s "$tmp/ResolverContract.c" ] || setup_error "the temporary driver produced no C output"

  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$link" ||
    setup_error "could not read the link response file: $RSP"
  if ! grep -q 'LeanIn/Net/Resolver\.c\.o\.export' "$link"; then
    obj="$repo_root/.lake/build/ir/LeanIn/Net/Resolver.c.o.export"
    [ -f "$obj" ] || setup_error "the resolver object is absent from the link response and the build tree" "$obj"
    printf '"%s"\n' "$obj" >>"$link"
  fi
  bounded lake env leanc -o "$tmp/resolverDriver" "$tmp/ResolverContract.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the temporary driver did not link" "$(tail -n 20 "$tmp/link.log")"
  [ -x "$tmp/resolverDriver" ] || setup_error "the temporary driver was not produced"
  DRIVER="$tmp/resolverDriver"
}

# --- the loopback fixture ——————————————————————————————————————————————————————————————————————————————————————

echo_port() {
  local file="$1"
  for _ in $(seq 1 100); do
    [ -s "$file" ] && head -n 1 "$file" && return 0
    sleep 0.05
  done
  return 1
}

# start_echo_server <log> <portfile> — a 127.0.0.1 echo fixture that records each connection's payload in <log>.
# It accepts at most two connections and exits when the driver does, so a refused injected connect leaves the
# log holding only the control's payload.
start_echo_server() {
  local log="$1" portfile="$2"
  : >"$log"
  python3 -u - "$log" >"$portfile" 2>"$tmp/echo.err" <<'PY' &
import socket, sys
log = sys.argv[1]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(4)
print(s.getsockname()[1], flush=True)
s.settimeout(10)
for _ in range(2):
    try:
        c, _ = s.accept()
    except socket.timeout:
        break
    data = c.recv(4096)
    with open(log, "a") as f:
        f.write(data.decode("utf-8", "replace") + "\n")
        f.flush()
    c.sendall(data)
    c.close()
s.close()
PY
  server_pid=$!
}

stop_echo_server() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
  fi
}

unused_port() {
  python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
'
}

# run_driver <scenario> <port> — run one driver scenario and bind its single record line to record_line.
run_driver() {
  local scenario="$1" port="$2" output status lines
  record_line=""
  output="$(bounded "$DRIVER" "$scenario" "$port" 2>&1)"
  status=$?
  [ "$status" -eq 124 ] &&
    setup_error "$scenario: the driver did not finish within ${WATCHDOG}s" \
      "output: [$output]" \
      "the invocation was bounded, not budgeted; nothing is asserted either way"
  [ "$status" -eq 0 ] ||
    setup_error "$scenario: the driver exited $status" "output: [$output]"
  lines="$(grep -c "^resolve|$scenario|" <<<"$output" || true)"
  [ "$lines" -eq 1 ] ||
    setup_error "$scenario: the driver's record is missing or repeated" \
      "expected exactly one resolve|$scenario| record, saw ${lines:-0}" \
      "exit status: $status (context only)" "output: [$output]"
  printf -v record_line '%s' "$(grep "^resolve|$scenario|" <<<"$output")"
}

# --- R1 — one injected lookup, and no native lookup on the injected path ——————————————————————————————————————

check_r1() {
  local port line body default_started injected_started calls call_host call_port control_text injected_text
  local -a acked=() bad=()

  start_echo_server "$tmp/r1.log" "$tmp/r1.port"
  port="$(echo_port "$tmp/r1.port")" ||
    { stop_echo_server; setup_error "R1: the loopback fixture did not report its port"; }
  run_driver r1 "$port"
  line="$record_line"
  stop_echo_server
  body="${line#resolve|r1|}"
  record_is "$body" defaultStartedDelta injectedStartedDelta calls callHost callPort control injected ||
    setup_error "R1: the record is not the fixture's shape" "record: [$line]"

  bound_nat_field default_started defaultStartedDelta "$body" "R1 record"
  bound_nat_field injected_started injectedStartedDelta "$body" "R1 record"
  bound_nat_field calls calls "$body" "R1 record"
  bound_field call_host callHost "$body" "R1 record"
  bound_field call_port callPort "$body" "R1 record"
  bound_field control_text control "$body" "R1 record"
  bound_field injected_text injected "$body" "R1 record"

  # The affirmative control: the same started detector must see the default lookup run, and the default
  # connection must carry the control payload. An injected reading means nothing if this control does not hold.
  [ "$default_started" -eq 1 ] && [ "$control_text" = "control" ] ||
    setup_error "R1: the affirmative default control did not hold" \
      "defaultStartedDelta=$default_started, control=$control_text (expected 1 and control)" \
      "record: [$line]"

  [ "$injected_started" -eq 0 ] ||
    bad+=("injectedStartedDelta=$injected_started, expected 0: an injected resolver must not start a native lookup")
  [ "$calls" -eq 1 ] ||
    bad+=("calls=$calls, expected exactly one fake invocation")
  [ "$call_host" = "127.0.0.2" ] ||
    bad+=("callHost=$call_host, expected the injected host 127.0.0.2")
  [ "$call_port" = "$port" ] ||
    bad+=("callPort=$call_port, expected the connect port $port")
  [ "$injected_text" = "injected" ] ||
    bad+=("injected=$injected_text, expected the exchange through the fake's 127.0.0.1 address")
  mapfile -t acked <"$tmp/r1.log"
  if [ "${#acked[@]}" -ne 2 ] || [ "${acked[0]:-}" != "control" ] || [ "${acked[1]:-}" != "injected" ]; then
    bad+=("fixture accepted [$(printf '%s, ' "${acked[@]}")], expected exactly: control, injected")
  fi

  if [ "${#bad[@]}" -gt 0 ]; then
    note "R1|fail|$line"
    for detail in "${bad[@]}"; do note "  $detail"; done
    return 1
  fi
  note "R1|ok|$line"
}

# --- R2 — a resolver refusal is .dns ————————————————————————————————————————————————————————————————————————————

check_r2() {
  local port line body calls call_host call_port connect_text bad=0

  port="$(unused_port)" || setup_error "R2: could not obtain an unused port"
  run_driver r2 "$port"
  line="$record_line"
  body="${line#resolve|r2|}"
  record_is "$body" calls callHost callPort connect ||
    setup_error "R2: the record is not the fixture's shape" "record: [$line]"

  bound_nat_field calls calls "$body" "R2 record"
  bound_field call_host callHost "$body" "R2 record"
  bound_field call_port callPort "$body" "R2 record"
  bound_field connect_text connect "$body" "R2 record"

  [ "$calls" -eq 1 ] || { note "  calls=$calls, expected exactly one fake invocation"; bad=1; }
  [ "$call_host" = "127.0.0.2" ] || { note "  callHost=$call_host, expected the injected host 127.0.0.2"; bad=1; }
  [ "$call_port" = "$port" ] || { note "  callPort=$call_port, expected the connect port $port"; bad=1; }
  [ "$connect_text" = "dns" ] || { note "  connect=$connect_text, expected the resolver .failed result as .dns"; bad=1; }

  if [ "$bad" -ne 0 ]; then
    note "R2|fail|$line"
    return 1
  fi
  note "R2|ok|$line"
}

# --- R3 — a local resolver failure is .io ————————————————————————————————————————————————————————————————————————

check_r3() {
  local port line body calls call_host call_port connect_text bad=0

  port="$(unused_port)" || setup_error "R3: could not obtain an unused port"
  run_driver r3 "$port"
  line="$record_line"
  body="${line#resolve|r3|}"
  record_is "$body" calls callHost callPort connect ||
    setup_error "R3: the record is not the fixture's shape" "record: [$line]"

  bound_nat_field calls calls "$body" "R3 record"
  bound_field call_host callHost "$body" "R3 record"
  bound_field call_port callPort "$body" "R3 record"
  bound_field connect_text connect "$body" "R3 record"

  [ "$calls" -eq 1 ] || { note "  calls=$calls, expected exactly one fake invocation"; bad=1; }
  [ "$call_host" = "127.0.0.2" ] || { note "  callHost=$call_host, expected the injected host 127.0.0.2"; bad=1; }
  [ "$call_port" = "$port" ] || { note "  callPort=$call_port, expected the connect port $port"; bad=1; }
  [ "$connect_text" = "io" ] || { note "  connect=$connect_text, expected the resolver .local result as .io"; bad=1; }

  if [ "$bad" -ne 0 ]; then
    note "R3|fail|$line"
    return 1
  fi
  note "R3|ok|$line"
}

# --- DOC1 — the seam's default/custom documentation and its implementation backing ————————————————————————————

contains() {
  case "$1" in
  *"$2"*) return 0 ;;
  *) return 1 ;;
  esac
}

check_doc1() {
  local seam default_doc default_body checked_body core_body submit_body extern_line apply_block
  local resolve_branch resolve_block bad=0

  [ -f LeanIn/Net/Resolver.lean ] || setup_error "DOC1: LeanIn/Net/Resolver.lean is missing"
  [ -f LeanIn/Runtime/Io.lean ] || setup_error "DOC1: LeanIn/Runtime/Io.lean is missing"
  [ -f c/netuv.c ] || setup_error "DOC1: c/netuv.c is missing"

  seam="$(sed -n '/^\*\*The default resolver is the runtime/,/^-\/$/p' LeanIn/Net/Resolver.lean)"
  default_doc="$(sed -n '/^\/-- The default resolver:/,/^-\/$/p' LeanIn/Net/Resolver.lean)"
  if [ -z "$seam" ]; then
    note "DOC1|fail|the default-resolver paragraph is absent from LeanIn/Net/Resolver.lean"
    return 1
  fi
  if [ -z "$default_doc" ]; then
    note "DOC1|fail|the Resolver.default docstring is absent from LeanIn/Net/Resolver.lean"
    return 1
  fi
  # The passages wrap at the source's line width; flatten their whitespace so a phrase is matched inside the
  # extracted passage rather than depending on where the wrap fell.
  seam="$(printf '%s' "$seam" | tr '\n\t' '  ' | tr -s ' ')"
  default_doc="$(printf '%s' "$default_doc" | tr '\n\t' '  ' | tr -s ' ')"

  # The seam paragraph scopes the platform's lookup semantics to the default resolver and names the mechanism.
  contains "$seam" "only the default carries" ||
    { note "DOC1|fail|the seam paragraph does not scope the platform semantics to the default resolver"; bad=1; }
  contains "$seam" "uv_getaddrinfo" ||
    { note "DOC1|fail|the seam paragraph does not name uv_getaddrinfo"; bad=1; }
  contains "$seam" "platform libc \`getaddrinfo\`" ||
    { note "DOC1|fail|the seam paragraph does not name the platform libc getaddrinfo"; bad=1; }
  contains "$seam" "libuv's threadpool" ||
    { note "DOC1|fail|the seam paragraph does not place the lookup on libuv's threadpool"; bad=1; }
  contains "$seam" "/etc/hosts" ||
    { note "DOC1|fail|the seam paragraph does not name /etc/hosts"; bad=1; }
  contains "$seam" "search domains" ||
    { note "DOC1|fail|the seam paragraph does not name search domains"; bad=1; }
  contains "$seam" "A custom resolver promises only what its own implementation does" ||
    { note "DOC1|fail|the seam paragraph does not scope custom resolvers to their own implementation"; bad=1; }

  # The Resolver.default docstring repeats the default-only claim where a reader of the value meets it.
  contains "$default_doc" "platform libc \`getaddrinfo\` through libuv's threadpool" ||
    { note "DOC1|fail|the Resolver.default docstring does not state libc getaddrinfo through libuv"; bad=1; }
  contains "$default_doc" "/etc/hosts" ||
    { note "DOC1|fail|the Resolver.default docstring does not name /etc/hosts"; bad=1; }
  contains "$default_doc" "search domains" ||
    { note "DOC1|fail|the Resolver.default docstring does not name search domains"; bad=1; }
  contains "$default_doc" "this resolver's semantics, not the seam's" ||
    { note "DOC1|fail|the Resolver.default docstring does not keep the platform semantics local to itself"; bad=1; }

  # The claimed backing: Resolver.default -> Runtime.Io.resolveChecked -> npUvResolve -> uv_getaddrinfo.
  default_body="$(sed -n '/^def Resolver.default/,/^$/p' LeanIn/Net/Resolver.lean)"
  contains "$default_body" "Runtime.Io.resolveChecked" ||
    { note "DOC1|fail|Resolver.default does not delegate to Runtime.Io.resolveChecked"; bad=1; }

  checked_body="$(sed -n '/^def resolveChecked /,/^$/p' LeanIn/Runtime/Io.lean)"
  contains "$checked_body" "resolveCore" ||
    { note "DOC1|fail|Runtime.Io.resolveChecked does not route through resolveCore"; bad=1; }

  core_body="$(sed -n '/^private def resolveCore /,/^$/p' LeanIn/Runtime/Io.lean)"
  contains "$core_body" "submitResolve" ||
    { note "DOC1|fail|Runtime.Io.resolveCore does not submit through submitResolve"; bad=1; }

  submit_body="$(sed -n '/^private def submitResolve /,/^$/p' LeanIn/Runtime/Io.lean)"
  contains "$submit_body" "npUvResolve" ||
    { note "DOC1|fail|Runtime.Io.submitResolve does not submit through npUvResolve"; bad=1; }

  extern_line="$(sed -n '/@\[extern "np_uv_resolve"\]/p' LeanIn/Runtime/Io.lean)"
  contains "$extern_line" "npUvResolve" ||
    { note "DOC1|fail|npUvResolve is not the np_uv_resolve extern"; bad=1; }

  resolve_block="$(awk '/^LEAN_EXPORT lean_object \*np_uv_resolve\(/{f=1} f{print} f && /^}$/{exit}' c/netuv.c)"
  contains "$resolve_block" "np_uv_ctx_resolve(0, host, token)" ||
    { note "DOC1|fail|c/netuv.c np_uv_resolve does not delegate to the default loop context"; bad=1; }

  resolve_wrapper="$(awk '/^LEAN_EXPORT lean_object \*np_uv_ctx_resolve\(/{f=1} f{print} f && /^}$/{exit}' c/netuv.c)"
  contains "$resolve_wrapper" "np_uv_ctx_resolve_t(handle, host, token, 0)" ||
    { note "DOC1|fail|c/netuv.c np_uv_ctx_resolve does not delegate to the timed submission"; bad=1; }

  ctx_resolve_block="$(awk '/^LEAN_EXPORT lean_object \*np_uv_ctx_resolve_t\(/{f=1} f{print} f && /^}$/{exit}' c/netuv.c)"
  contains "$ctx_resolve_block" "submit_t *s = &ctx->sub[ctx->sub_n++]" ||
    { note "DOC1|fail|c/netuv.c the timed resolver does not allocate a submission-queue slot"; bad=1; }
  contains "$ctx_resolve_block" "s->kind = SUB_RESOLVE" ||
    { note "DOC1|fail|c/netuv.c the timed resolver does not enqueue a SUB_RESOLVE submission"; bad=1; }

  # Only `apply_submit`'s `SUB_RESOLVE` branch, ending at that branch's own closing brace, so a call in a later
  # branch or elsewhere in the file cannot satisfy the check.
  resolve_branch="$(awk '
    /^static void apply_submit\(loop_ctx \*ctx, submit_t \*s\) \{/ { in_fn = 1 }
    in_fn && /^[[:space:]]*if \(s->kind == SUB_RESOLVE\) \{/ { in_branch = 1 }
    in_branch {
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (c == "{") depth++
        else if (c == "}") depth--
      }
      print
      if (depth == 0) exit
    }
  ' c/netuv.c)"
  contains "$resolve_branch" "uv_getaddrinfo(ctx->loop" ||
    { note "DOC1|fail|c/netuv.c apply_submit's SUB_RESOLVE branch does not call uv_getaddrinfo on the context loop"; bad=1; }

  if [ "$bad" -ne 0 ]; then
    note "DOC1|fail|default resolver semantics and implementation backing"
    return 1
  fi
  note "DOC1|ok|default resolver semantics and implementation backing"
}

# --- dispatch ————————————————————————————————————————————————————————————————————————————————————————————————————

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected R1, R2, R3 or DOC1"
fi
for id in "$@"; do
  case "$id" in
  R1 | R2 | R3 | DOC1) : ;;
  *) setup_error "unknown scenario: $id" "expected R1, R2, R3 or DOC1" ;;
  esac
done

need_driver=0
for id in "$@"; do
  case "$id" in
  R1 | R2 | R3) need_driver=1 ;;
  esac
done
if [ "$need_driver" -eq 1 ]; then
  build_driver
fi

for id in "$@"; do
  case "$id" in
  R1) check_r1 || failures=$((failures + 1)) ;;
  R2) check_r2 || failures=$((failures + 1)) ;;
  R3) check_r3 || failures=$((failures + 1)) ;;
  DOC1) check_doc1 || failures=$((failures + 1)) ;;
  esac
done

exit "$failures"

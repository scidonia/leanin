#!/usr/bin/env bash
#
# Concurrent callers on one default-context loop. See tests/concurrent-driver-contract.md.
#
#   nix develop -c bash tests/concurrent-driver-contract.sh CD1
#
# CD1 compiles a public caller into the fixture's temporary directory. The caller binds one default-context
# loopback listener with `Runtime.Listener.bind (Runtime.loopback 0)`, creates one shared
# `Sched.Executor`, and starts two dedicated-thread tasks that each call public `Runtime.run` on that
# executor. Each computation connects to a local-only loopback peer, sends one request line
# `cd1 <id> payload-<id>`, reads the reply to end of stream, and closes. The peer records each complete
# request and withholds both replies until it holds one request for each distinct id; it then logs a
# barrier and sends exactly `reply:<that request line>` on the connection that carried the request.
#
# The `Then` is the correlation the peer and the caller together make observable: two complete distinct
# requests, a barrier after both and before any reply, and exactly one parsed success record per run whose
# reply equals the response derived from that run's own request, with the caller exiting 0. A missing,
# repeated, malformed, failed, swapped or misassociated record fails the `Then`. An abort before either
# exchange returns leaves the success records absent; that absence is what the `Then` asserts, and the exit
# status is reported with it, never used by itself.
#
# The same correlation detector is exercised before the run on a well-formed synthetic pair and on swapped
# and repeated-reply negative controls derived from it. A control that does not hold is a fixture defect,
# reported as a setup error.
#
# Exit: 0 when the controls and the `Then` hold; 1 when CD1's `Then` fails; 2 on a setup error (the build,
# the caller's compile or link, the peer's startup, the caller's start line, a watchdog expiry, or a false
# detector control). A watchdog bounds a hang; elapsed time is not an outcome.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-CD1}"
build_watchdog="${LEANIN_CD1_BUILD_WATCHDOG:-1800}"
run_watchdog="${LEANIN_CD1_RUN_WATCHDOG:-60}"
peer_deadline="${LEANIN_CD1_PEER_DEADLINE:-20}"
peer_watchdog=$((peer_deadline + 15))

case "$scenario" in
CD1) ;;
*)
  printf 'setup error: unknown scenario %s (expected CD1)\n' "$scenario" >&2
  exit 2
  ;;
esac

setup_error() {
  printf 'concurrent-driver-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'concurrent-driver-contract: CD1 Then failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/concurrent-driver.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory under the package root\n' >&2
  exit 2
}
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; fi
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

# --- the correlation detector ————————————————————————————————————————————————————————————————
#
# field <key> <body> — the value of the body's single `key=` field. Exits nonzero when the key is absent,
# repeated, or empty, so a value is never bound from a neighbouring field or the tail of a longer one.
cd1_field() {
  local key="$1" body="$2" tok count=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*) count=$((count + 1)); val="${tok#"$key="}" ;;
    esac
  done < <(printf '%s\n' "$body" | tr '|' '\n')
  [ "$count" -eq 1 ] || return 1
  [ -n "$val" ] || return 1
  printf '%s' "$val"
}

# cd1_correlate <caller output> <peer log> — 0 when the pair holds CD1's relation, 1 with a diagnosis
# otherwise. The relation is: exactly two success records, one per id; the peer recorded two distinct,
# well-formed requests; one barrier sits after both requests and before either reply; and each record's
# reply equals the reply the peer derived from that id's exact request.
cd1_correlate() {
  local out_file="$1" peer_file="$2"
  local line body id reply req ids bytes expected
  local -a run_lines=() tokens=()
  local -A caller_reply=() peer_req=() peer_reply=()
  local peer_no=0 last_req_no=0 barrier_no=0 first_reply_no=0 barrier_count=0 reply_count=0

  while IFS= read -r line; do
    case "$line" in
    'cd1Run|'*) run_lines+=("$line") ;;
    esac
  done <"$out_file"

  if [ "${#run_lines[@]}" -ne 2 ]; then
    printf 'the caller printed %d success records, not exactly two\n' "${#run_lines[@]}"
    return 1
  fi

  for line in "${run_lines[@]}"; do
    body="${line#cd1Run|}"
    mapfile -t tokens < <(printf '%s\n' "$body" | tr '|' '\n')
    if [ "${#tokens[@]}" -ne 2 ]; then
      printf 'a success record is not two fields: [%s]\n' "$line"
      return 1
    fi
    if ! id="$(cd1_field id "$body")"; then
      printf 'a success record has no single id field: [%s]\n' "$line"
      return 1
    fi
    if ! reply="$(cd1_field reply "$body")"; then
      printf 'a success record has no single reply field: [%s]\n' "$line"
      return 1
    fi
    case "$id" in
    A | B) ;;
    *)
      printf 'a success record names an id other than A or B: [%s]\n' "$line"
      return 1
      ;;
    esac
    if [ -n "${caller_reply[$id]+set}" ]; then
      printf 'the caller printed more than one success record for id %s\n' "$id"
      return 1
    fi
    caller_reply[$id]="$reply"
  done

  if [ ! -f "$peer_file" ]; then
    printf 'the peer wrote no record\n'
    return 1
  fi

  while IFS= read -r line; do
    peer_no=$((peer_no + 1))
    case "$line" in
    '') continue ;;
    cd1Peer\|request\|*)
      body="${line#cd1Peer|request|}"
      mapfile -t tokens < <(printf '%s\n' "$body" | tr '|' '\n')
      if [ "${#tokens[@]}" -ne 2 ]; then
        printf 'a peer request record is not two fields: [%s]\n' "$line"
        return 1
      fi
      if ! id="$(cd1_field id "$body")"; then
        printf 'a peer request record has no single id field: [%s]\n' "$line"
        return 1
      fi
      if ! req="$(cd1_field line "$body")"; then
        printf 'a peer request record has no single line field: [%s]\n' "$line"
        return 1
      fi
      case "$id" in
      A | B) ;;
      *)
        printf 'a peer request record names an id other than A or B: [%s]\n' "$line"
        return 1
        ;;
      esac
      if [ "$req" != "cd1 $id payload-$id" ]; then
        printf 'the peer recorded a request that is not the frame for id %s: [%s]\n' "$id" "$req"
        return 1
      fi
      if [ -n "${peer_req[$id]+set}" ]; then
        printf 'the peer recorded more than one complete request for id %s\n' "$id"
        return 1
      fi
      peer_req[$id]="$req"
      last_req_no=$peer_no
      ;;
    cd1Peer\|barrier\|*)
      barrier_count=$((barrier_count + 1))
      barrier_no=$peer_no
      body="${line#cd1Peer|barrier|}"
      if ! ids="$(cd1_field ids "$body")"; then
        printf 'a peer barrier record has no single ids field: [%s]\n' "$line"
        return 1
      fi
      case "$ids" in
      A,B | B,A) ;;
      *)
        printf 'a peer barrier record does not name the two distinct requests: [%s]\n' "$line"
        return 1
        ;;
      esac
      ;;
    cd1Peer\|reply\|*)
      reply_count=$((reply_count + 1))
      if [ "$first_reply_no" -eq 0 ]; then first_reply_no=$peer_no; fi
      body="${line#cd1Peer|reply|}"
      mapfile -t tokens < <(printf '%s\n' "$body" | tr '|' '\n')
      if [ "${#tokens[@]}" -ne 2 ]; then
        printf 'a peer reply record is not two fields: [%s]\n' "$line"
        return 1
      fi
      if ! id="$(cd1_field id "$body")"; then
        printf 'a peer reply record has no single id field: [%s]\n' "$line"
        return 1
      fi
      if ! bytes="$(cd1_field bytes "$body")"; then
        printf 'a peer reply record has no single bytes field: [%s]\n' "$line"
        return 1
      fi
      case "$id" in
      A | B) ;;
      *)
        printf 'a peer reply record names an id other than A or B: [%s]\n' "$line"
        return 1
        ;;
      esac
      if [ -n "${peer_reply[$id]+set}" ]; then
        printf 'the peer recorded more than one reply for id %s\n' "$id"
        return 1
      fi
      peer_reply[$id]="$bytes"
      ;;
    *)
      printf 'the peer wrote an unrecognized record: [%s]\n' "$line"
      return 1
      ;;
    esac
  done <"$peer_file"

  if [ "$barrier_count" -ne 1 ]; then
    printf 'the peer recorded %d barrier lines, not exactly one\n' "$barrier_count"
    return 1
  fi
  if [ -z "${peer_req[A]+set}" ] || [ -z "${peer_req[B]+set}" ]; then
    printf 'the peer did not record one complete request for each of A and B\n'
    return 1
  fi
  if [ "$barrier_no" -le "$last_req_no" ]; then
    printf 'the peer barrier does not follow both complete requests\n'
    return 1
  fi
  if [ "$reply_count" -ne 2 ]; then
    printf 'the peer recorded %d replies, not exactly one per request\n' "$reply_count"
    return 1
  fi
  if [ "$barrier_no" -ge "$first_reply_no" ]; then
    printf 'the peer released a reply before its two-request barrier\n'
    return 1
  fi
  for id in A B; do
    expected="reply:${peer_req[$id]}"
    if [ "${peer_reply[$id]-}" != "$expected" ]; then
      printf 'the peer reply for id %s is not the response derived from its exact request: expected [%s], recorded [%s]\n' \
        "$id" "$expected" "${peer_reply[$id]-}"
      return 1
    fi
    if [ "${caller_reply[$id]-}" != "$expected" ]; then
      printf 'the record for id %s does not carry the response derived from its request: expected [%s], recorded [%s]\n' \
        "$id" "$expected" "${caller_reply[$id]-}"
      return 1
    fi
  done
  return 0
}

# --- the controls, in this invocation ——————————————————————————————————————————————————————————
#
# The detector is exercised on a well-formed pair built from the record syntax alone and on swapped and
# repeated-reply negative controls derived from it. A control that does not hold is a fixture defect,
# reported as a setup error separately from the scenario's Then.
cat >"$tmp/control.out" <<'EOF'
cd1Driver|started
cd1Run|id=A|reply=reply:cd1 A payload-A
cd1Run|id=B|reply=reply:cd1 B payload-B
EOF
cat >"$tmp/control.peer" <<'EOF'
cd1Peer|request|id=A|line=cd1 A payload-A
cd1Peer|request|id=B|line=cd1 B payload-B
cd1Peer|barrier|ids=A,B
cd1Peer|reply|id=A|bytes=reply:cd1 A payload-A
cd1Peer|reply|id=B|bytes=reply:cd1 B payload-B
EOF

if ! control_diag="$(cd1_correlate "$tmp/control.out" "$tmp/control.peer")"; then
  setup_error "CD1: the detector rejected a well-formed caller/peer pair" "$control_diag"
fi

cat >"$tmp/swap.out" <<'EOF'
cd1Run|id=A|reply=reply:cd1 B payload-B
cd1Run|id=B|reply=reply:cd1 A payload-A
EOF
if swap_diag="$(cd1_correlate "$tmp/swap.out" "$tmp/control.peer")"; then
  setup_error "CD1: the detector accepted replies swapped between the two records"
fi

cat >"$tmp/repeat.out" <<'EOF'
cd1Run|id=A|reply=reply:cd1 A payload-A
cd1Run|id=B|reply=reply:cd1 A payload-A
EOF
if repeat_diag="$(cd1_correlate "$tmp/repeat.out" "$tmp/control.peer")"; then
  setup_error "CD1: the detector accepted one record repeating the other's reply"
fi

printf 'CD1 control: the detector accepted a well-formed pair, rejected swapped replies (%s), and rejected a repeated reply (%s)\n' \
  "$swap_diag" "$repeat_diag"

# --- the caller and the peer, under the fixture's temporary directory ————————————————————————————
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"
# A manifest that declares no packages needs no resolved package set: Lake creates `.lake/packages` only when
# it resolves dependencies, so create the empty directory for a fresh checkout.
if [[ ! -d .lake/packages ]] &&
    grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  mkdir -p .lake/packages || setup_error "cannot create the resolved package directory"
fi
[[ -d .lake/packages ]] ||
  setup_error ".lake/packages is absent; resolved local dependencies are required and this fixture does not fetch" \
    "run from a tree whose dependencies are already resolved"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the local loopback peer needs it"

cat >"$tmp/CD1Caller.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Tcp

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def requestLine (id body : String) : ByteArray :=
  (s!"cd1 {id} {body}\n").toUTF8

private partial def recvToEnd (c : LeanIn.Net.Tcp.Client) (acc : ByteArray) :
    LeanIn.Task.EAsync IO.Error ByteArray := do
  match ← LeanIn.Net.Tcp.recv c 4096 none with
  | some bytes => recvToEnd c (acc ++ bytes)
  | none => pure acc

private def exchange (id body : String) (peerPort : UInt16) :
    LeanIn.Task.EAsync IO.Error (String × String) := do
  let c ← LeanIn.Net.Tcp.connect (LeanIn.Runtime.loopback peerPort)
  LeanIn.Net.Tcp.sendAll c #[requestLine id body]
  let reply ← recvToEnd c ByteArray.empty
  LeanIn.Net.Tcp.close c
  return (id, String.fromUTF8! reply)

private def reportRun (id : String)
    (t : _root_.Task (Except IO.Error (Except IO.Error (String × String)))) : IO Unit := do
  try
    match ← IO.wait t with
    | .ok (.ok (_, reply)) => say s!"cd1Run|id={id}|reply={reply}"
    | .ok (.error err) => say s!"cd1Run|id={id}|failed={err}"
    | .error err => say s!"cd1Run|id={id}|failed={err}"
  catch err =>
    say s!"cd1Run|id={id}|failed={err}"

def main (args : List String) : IO UInt32 := do
  let peerPort : UInt16 :=
    match args with
    | p :: _ => (p.toNat?.getD 0).toUInt16
    | [] => 0
  if peerPort == 0 then
    IO.eprintln "cd1Driver: the peer port is absent"
    return 2
  say "cd1Driver|started"
  let _listener ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let ta ← IO.asTask (LeanIn.Runtime.run e (exchange "A" "payload-A" peerPort))
    _root_.Task.Priority.dedicated
  let tb ← IO.asTask (LeanIn.Runtime.run e (exchange "B" "payload-B" peerPort))
    _root_.Task.Priority.dedicated
  reportRun "A" ta
  reportRun "B" tb
  LeanIn.Runtime.Io.stop
  say "cd1Driver|done"
  return 0
LEAN

cat >"$tmp/cd1_peer.py" <<'PY'
import select
import socket
import sys
import time

port_file = sys.argv[1]
deadline = time.monotonic() + float(sys.argv[2])


def emit(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(2)
with open(port_file, "w") as handle:
    handle.write(str(srv.getsockname()[1]) + "\n")

conns = []
srv.settimeout(0.2)
while len(conns) < 2 and time.monotonic() < deadline:
    try:
        sock, _ = srv.accept()
    except socket.timeout:
        continue
    except OSError:
        break
    sock.setblocking(False)
    conns.append({"sock": sock, "buf": b"", "line": None, "id": None, "eof": False})

if len(conns) < 2:
    emit("cd1Peer|incomplete|accepted=%d" % len(conns))
    sys.exit(0)

observed = {}
complete = 0
while complete < 2 and time.monotonic() < deadline:
    socks = [e["sock"] for e in conns if not e["eof"]]
    if not socks:
        break
    try:
        readable, _, _ = select.select(socks, [], [], 0.2)
    except OSError:
        break
    for sock in readable:
        entry = next(e for e in conns if e["sock"] is sock)
        try:
            chunk = sock.recv(4096)
        except OSError:
            chunk = b""
        if not chunk:
            entry["eof"] = True
            continue
        entry["buf"] += chunk
        if entry["line"] is None and b"\n" in entry["buf"]:
            raw, rest = entry["buf"].split(b"\n", 1)
            entry["buf"] = rest
            line = raw.decode("utf-8", "replace")
            parts = line.split(" ")
            if (
                len(parts) != 3
                or parts[0] != "cd1"
                or parts[1] not in ("A", "B")
                or parts[2] != "payload-" + parts[1]
                or parts[1] in observed
            ):
                emit("cd1Peer|malformed|line=%s" % line)
                sys.exit(0)
            entry["line"] = line
            entry["id"] = parts[1]
            observed[parts[1]] = line
            emit("cd1Peer|request|id=%s|line=%s" % (parts[1], line))
            complete += 1
    if complete < 2 and any(e["eof"] and e["line"] is None for e in conns):
        emit("cd1Peer|incomplete|ids=%s" % ",".join(sorted(observed)))
        sys.exit(0)

if complete < 2:
    emit("cd1Peer|incomplete|ids=%s" % ",".join(sorted(observed)))
    sys.exit(0)

emit("cd1Peer|barrier|ids=%s" % ",".join(sorted(observed)))
for entry in conns:
    payload = ("reply:" + entry["line"]).encode("utf-8")
    try:
        entry["sock"].settimeout(5)
        entry["sock"].sendall(payload)
        entry["sock"].shutdown(socket.SHUT_WR)
        emit("cd1Peer|reply|id=%s|bytes=reply:%s" % (entry["id"], entry["line"]))
    except OSError:
        emit("cd1Peer|replyFailed|id=%s" % entry["id"])
for entry in conns:
    try:
        entry["sock"].close()
    except OSError:
        pass
srv.close()
PY

# Build the tree the fixture is run in. `tcpClient` imports the public client and runtime modules the
# caller uses, so its link response carries every object the compiled caller needs.
timeout "$build_watchdog" lake build tcpClient >"$tmp/build.log" 2>&1
build_status=$?
if [ "$build_status" -eq 124 ]; then
  setup_error "the build did not finish within ${build_watchdog}s" "invocation: lake build tcpClient"
fi
if [ "$build_status" -ne 0 ]; then
  setup_error "the tcpClient target did not build" \
    "invocation: lake build tcpClient" \
    "log tail: $(tail -n 20 "$tmp/build.log" | tr '\n' ' ')"
fi

rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
[ -f "$rsp" ] ||
  setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$tmp/link.rsp" ||
  setup_error "could not read the link response file: $rsp"

timeout "$build_watchdog" lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/CD1Caller.c" \
  <"$tmp/CD1Caller.lean" >"$tmp/lean.log" 2>&1
lean_status=$?
if [ "$lean_status" -eq 124 ]; then
  setup_error "the caller compile did not finish within ${build_watchdog}s"
fi
if [ "$lean_status" -ne 0 ]; then
  setup_error "the scenario caller did not compile" \
    "log tail: $(tail -n 40 "$tmp/lean.log" | tr '\n' ' ')"
fi
[ -s "$tmp/CD1Caller.c" ] || setup_error "the scenario caller produced no C output"

timeout "$build_watchdog" lake env leanc -o "$tmp/cd1Driver" "$tmp/CD1Caller.c" "@$tmp/link.rsp" \
  >"$tmp/link.log" 2>&1
link_status=$?
if [ "$link_status" -eq 124 ]; then
  setup_error "the caller link did not finish within ${build_watchdog}s"
fi
if [ "$link_status" -ne 0 ]; then
  setup_error "the scenario caller did not link" \
    "log tail: $(tail -n 30 "$tmp/link.log" | tr '\n' ' ')"
fi
[ -x "$tmp/cd1Driver" ] || setup_error "the scenario caller was not produced"

# --- the scenario, once ——————————————————————————————————————————————————————————————————————
timeout "$peer_watchdog" python3 -u "$tmp/cd1_peer.py" "$tmp/peer.port" "$peer_deadline" \
  >"$tmp/peer.log" 2>"$tmp/peer.err" &
peer_pid=$!

port=""
for _ in $(seq 1 500); do
  if [ -s "$tmp/peer.port" ]; then
    port="$(head -n 1 "$tmp/peer.port")"
    break
  fi
  kill -0 "$peer_pid" 2>/dev/null || break
  sleep 0.02
done
if [ -z "$port" ]; then
  kill "$peer_pid" 2>/dev/null || true
  wait "$peer_pid" 2>/dev/null || true
  peer_pid=""
  setup_error "the local peer did not announce its loopback port" \
    "peer stderr: $(tail -n 5 "$tmp/peer.err" | tr '\n' ' ')"
fi

timeout "$run_watchdog" "$tmp/cd1Driver" "$port" >"$tmp/caller.out" 2>"$tmp/caller.err"
caller_status=$?

wait "$peer_pid" 2>/dev/null
peer_status=$?
peer_pid=""

if [ "$caller_status" -eq 124 ]; then
  setup_error "CD1: the invocation did not finish within ${run_watchdog}s; a bounded wait is not the assertion" \
    "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
    "peer log: $(tail -n 12 "$tmp/peer.log" | tr '\n' ' ')" \
    "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
fi
if [ "$peer_status" -eq 124 ]; then
  setup_error "the local peer did not finish within ${peer_watchdog}s" \
    "peer log: $(tail -n 10 "$tmp/peer.log" | tr '\n' ' ')"
fi
if [ "$peer_status" -ne 0 ]; then
  setup_error "the local peer exited $peer_status" \
    "peer stderr: $(tail -n 10 "$tmp/peer.err" | tr '\n' ' ')"
fi

if ! grep -qx 'cd1Driver|started' "$tmp/caller.out"; then
  setup_error "the caller did not reach its start line" \
    "caller exit status: $caller_status" \
    "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
    "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
fi

if ! correlation="$(cd1_correlate "$tmp/caller.out" "$tmp/peer.log")"; then
  then_failed "the two overlapping public runs did not each return the response derived from their own request" \
    "$correlation" \
    "caller exit status: $caller_status" \
    "caller stdout:" "$(sed 's/^/  /' "$tmp/caller.out")" \
    "peer log:" "$(sed 's/^/  /' "$tmp/peer.log")" \
    "caller stderr tail:" "$(tail -n 8 "$tmp/caller.err" | sed 's/^/  /')"
fi

if [ "$caller_status" -ne 0 ]; then
  then_failed "the caller exited $caller_status after the two exchanges" \
    "caller stderr tail:" "$(tail -n 8 "$tmp/caller.err" | sed 's/^/  /')"
fi

printf 'concurrent-driver-contract|CD1|ok|ids=A,B|caller-exit=0\n'

#!/usr/bin/env bash
#
# Behaviour check for the explicit fresh-loop entry: a client created inside `Runtime.runFresh` is usable only
# while that call runs, whatever default-context listener is bound, while a client created through the plain
# `Runtime.run` route stays usable across separate calls. See tests/run-fresh-contract.md.
#
# The boundary is this invocation: it builds the tree it runs in, links the standalone caller in
# `tests/run-fresh-contract.lean` against the tree's own link response, starts a deterministic loopback echo
# peer, runs the caller once, and asserts on the records the caller and the peer printed. Nothing here reads a
# loop registry, a client field, or a private queue, and nothing here asserts a diagnostic string or an elapsed
# time.
#
# A failure before the scenario's own assertion — the build, the caller's compile or link, the peer's startup,
# the caller's start line, a watchdog expiry, or the detector's own controls not holding — is a setup error with
# exit 2. A scenario assertion that does not hold exits 1 with its own text, so the two are never confused. The
# watchdogs only bound the invocation so a wait which never returns cannot hang the command forever; a bound
# expiry is a defect of the invocation, not an outcome.
#
# Usage, from the repository root:
#   nix develop -c bash tests/run-fresh-contract.sh RF1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-RF1}"
build_watchdog="${LEANIN_RF1_BUILD_WATCHDOG:-1800}"
run_watchdog="${LEANIN_RF1_RUN_WATCHDOG:-120}"
peer_deadline="${LEANIN_RF1_PEER_DEADLINE:-60}"
peer_watchdog=$((peer_deadline + 15))

case "$scenario" in
RF1) ;;
*)
  printf 'setup error: unknown scenario %s (expected RF1)\n' "$scenario" >&2
  exit 2
  ;;
esac

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

setup_error() {
  printf 'run-fresh-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'run-fresh-contract: RF1 Then failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

# bounded_build <command...> — one build, compile or link step under its own bound.
bounded_build() {
  timeout "$build_watchdog" "$@"
}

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

# rf1_request_line <id> — the request line the caller sends for that exchange id. The body is derived from the
# id, so the fixture and the caller cannot disagree about what a request is.
rf1_request_line() {
  case "$1" in
  fresh-1 | plain-1 | plain-2) printf 'rf1 %s payload-%s' "$1" "$1" ;;
  *) return 1 ;;
  esac
}

# rf1_expected_id <who> — the id the caller's record for that exchange names.
rf1_expected_id() {
  case "$1" in
  fresh) printf 'fresh-1' ;;
  plain-1) printf 'plain-1' ;;
  plain-2) printf 'plain-2' ;;
  *) return 1 ;;
  esac
}

# rf1_correlate <caller output> <peer log> — 0 when the pair holds RF1's relation, 1 with a diagnosis
# otherwise. The relation is: one exchange record per id carrying the reply derived from that id's request; one
# post-return record whose attempt did not succeed; one peer request and one peer reply per id on the same
# connection, with the two plain exchanges sharing one connection because the caller retained that one client
# across both calls; and no peer record for the post-return id and none it could not parse. The fresh
# exchange's connection is never compared with a plain one: connection identity is not evidence about which
# loop ran an exchange.
rf1_correlate() {
  local out_file="$1" peer_file="$2"
  local record body rest kind who id reply conn expected expect_id
  local -A caller_reply=() caller_seen=()
  local -A peer_line=() peer_conn=() peer_bytes=() peer_reply_conn=()
  local post_count=0 post_result=""
  local exchange_count=0

  while IFS= read -r record; do
    case "$record" in
    'rf1|exchange|'*)
      exchange_count=$((exchange_count + 1))
      body="${record#rf1|}"
      rest="${body#exchange|}"
      record_is "$rest" who id reply ||
        { printf 'an exchange record is not exchange/who/id/reply: [%s]\n' "$record"; return 1; }
      who="$(field who "$rest")" ||
        { printf 'an exchange record has no single who field: [%s]\n' "$record"; return 1; }
      id="$(field id "$rest")" ||
        { printf 'an exchange record has no single id field: [%s]\n' "$record"; return 1; }
      reply="$(field reply "$rest")" ||
        { printf 'an exchange record has no single reply field: [%s]\n' "$record"; return 1; }
      expect_id="$(rf1_expected_id "$who")" ||
        { printf 'an exchange record names an unknown who: [%s]\n' "$record"; return 1; }
      [ "$id" = "$expect_id" ] ||
        { printf 'the exchange for %s names id %s, not %s: [%s]\n' "$who" "$id" "$expect_id" "$record"; return 1; }
      [ -z "${caller_seen[$who]+set}" ] ||
        { printf 'the caller recorded the %s exchange more than once\n' "$who"; return 1; }
      caller_seen[$who]=1
      caller_reply[$who]="$reply"
      ;;
    'rf1|postReturn|'*)
      post_count=$((post_count + 1))
      body="${record#rf1|}"
      rest="${body#postReturn|}"
      record_is "$rest" result detail ||
        { printf 'the post-return record is not postReturn/result/detail: [%s]\n' "$record"; return 1; }
      post_result="$(field result "$rest")" ||
        { printf 'the post-return record has no single result field: [%s]\n' "$record"; return 1; }
      ;;
    'rf1|'*)
      printf 'the caller wrote an unrecognized record: [%s]\n' "$record"
      return 1
      ;;
    esac
  done <"$out_file"

  [ "$exchange_count" -eq 3 ] ||
    { printf 'the caller wrote %d exchange records, not one per id\n' "$exchange_count"; return 1; }
  for who in fresh plain-1 plain-2; do
    [ -n "${caller_seen[$who]+set}" ] ||
      { printf 'the caller recorded no %s exchange\n' "$who"; return 1; }
  done
  [ "$post_count" -eq 1 ] ||
    { printf 'the caller wrote %d post-return records, not exactly one\n' "$post_count"; return 1; }
  [ "$post_result" != "ok" ] ||
    { printf 'the post-return send was expected to be refused but succeeded\n'; return 1; }

  while IFS= read -r record; do
    case "$record" in
    'rf1Peer|request|'* | 'rf1Peer|reply|'*)
      body="${record#rf1Peer|}"
      kind="${body%%|*}"
      rest="${body#*|}"
      case "$kind" in
      request)
        record_is "$rest" conn id line ||
          { printf 'a peer request record is not request/conn/id/line: [%s]\n' "$record"; return 1; }
        conn="$(field conn "$rest")" ||
          { printf 'a peer request record has no single conn field: [%s]\n' "$record"; return 1; }
        id="$(field id "$rest")" ||
          { printf 'a peer request record has no single id field: [%s]\n' "$record"; return 1; }
        if [ -n "${peer_line[$id]+set}" ]; then
          printf 'the peer recorded more than one request for id %s\n' "$id"
          return 1
        fi
        peer_line[$id]="$(field line "$rest")" ||
          { printf 'a peer request record has no single line field: [%s]\n' "$record"; return 1; }
        peer_conn[$id]="$conn"
        expected="$(rf1_request_line "$id")" ||
          { printf 'the peer recorded a request for an unknown id %s: [%s]\n' "$id" "$record"; return 1; }
        [ "${peer_line[$id]}" = "$expected" ] ||
          { printf 'the peer request for id %s is not the request that id names: expected [%s], recorded [%s]\n' \
              "$id" "$expected" "${peer_line[$id]}"; return 1; }
        ;;
      reply)
        record_is "$rest" conn id bytes ||
          { printf 'a peer reply record is not reply/conn/id/bytes: [%s]\n' "$record"; return 1; }
        conn="$(field conn "$rest")" ||
          { printf 'a peer reply record has no single conn field: [%s]\n' "$record"; return 1; }
        id="$(field id "$rest")" ||
          { printf 'a peer reply record has no single id field: [%s]\n' "$record"; return 1; }
        if [ -n "${peer_bytes[$id]+set}" ]; then
          printf 'the peer recorded more than one reply for id %s\n' "$id"
          return 1
        fi
        peer_bytes[$id]="$(field bytes "$rest")" ||
          { printf 'a peer reply record has no single bytes field: [%s]\n' "$record"; return 1; }
        peer_reply_conn[$id]="$conn"
        expected="$(rf1_request_line "$id")" ||
          { printf 'the peer recorded a reply for an unknown id %s: [%s]\n' "$id" "$record"; return 1; }
        [ "${peer_bytes[$id]}" = "reply:$expected" ] ||
          { printf 'the peer reply for id %s is not the response derived from its request: expected [%s], recorded [%s]\n' \
              "$id" "reply:$expected" "${peer_bytes[$id]}"; return 1; }
        ;;
      esac
      ;;
    'rf1Peer|'*)
      printf 'the peer wrote an unrecognized record: [%s]\n' "$record"
      return 1
      ;;
    *)
      printf 'the peer log holds an unrecognized line: [%s]\n' "$record"
      return 1
      ;;
    esac
  done <"$peer_file"

  for id in fresh-1 plain-1 plain-2; do
    expected="$(rf1_request_line "$id")"
    who="$id"
    case "$id" in
    fresh-1) who="fresh" ;;
    esac
    [ -n "${peer_line[$id]+set}" ] ||
      { printf 'the peer recorded no request for id %s\n' "$id"; return 1; }
    [ -n "${peer_bytes[$id]+set}" ] ||
      { printf 'the peer recorded no reply for id %s\n' "$id"; return 1; }
    [ "${peer_reply_conn[$id]-}" = "${peer_conn[$id]-}" ] ||
      { printf 'the peer reply for id %s is on connection %s, but its request arrived on %s\n' \
          "$id" "${peer_reply_conn[$id]-}" "${peer_conn[$id]-}"; return 1; }
    [ "${caller_reply[$who]-}" = "reply:$expected" ] ||
      { printf 'the %s exchange did not receive the reply derived from its own request: expected [%s], recorded [%s]\n' \
          "$who" "reply:$expected" "${caller_reply[$who]-}"; return 1; }
  done

  [ "${peer_conn[plain-1]-}" = "${peer_conn[plain-2]-}" ] ||
    { printf 'the two plain exchanges arrived on different peer connections (%s, %s); the client the caller retained across the two calls must be the same client\n' \
        "${peer_conn[plain-1]-}" "${peer_conn[plain-2]-}"; return 1; }

  return 0
}

# --- the detector's own controls, in this invocation ————————————————————————————————————————————————————————
#
# The detector is exercised on a well-formed pair built from the record syntax alone, then on negative controls
# derived from it. A control that does not hold is a fixture defect, reported as a setup error separately from
# the scenario's Then.
cat >"$tmp/control.out" <<'EOF'
rf1Driver|started
rf1|exchange|who=fresh|id=fresh-1|reply=reply:rf1 fresh-1 payload-fresh-1
rf1|postReturn|result=refused|detail=Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop
rf1|exchange|who=plain-1|id=plain-1|reply=reply:rf1 plain-1 payload-plain-1
rf1|exchange|who=plain-2|id=plain-2|reply=reply:rf1 plain-2 payload-plain-2
rf1Driver|done
EOF
cat >"$tmp/control.peer" <<'EOF'
rf1Peer|request|conn=1|id=fresh-1|line=rf1 fresh-1 payload-fresh-1
rf1Peer|reply|conn=1|id=fresh-1|bytes=reply:rf1 fresh-1 payload-fresh-1
rf1Peer|request|conn=2|id=plain-1|line=rf1 plain-1 payload-plain-1
rf1Peer|reply|conn=2|id=plain-1|bytes=reply:rf1 plain-1 payload-plain-1
rf1Peer|request|conn=2|id=plain-2|line=rf1 plain-2 payload-plain-2
rf1Peer|reply|conn=2|id=plain-2|bytes=reply:rf1 plain-2 payload-plain-2
EOF

if ! control_diag="$(rf1_correlate "$tmp/control.out" "$tmp/control.peer")"; then
  setup_error "RF1: the detector rejected a well-formed caller/peer pair" "$control_diag"
fi

reject_pair() {
  local label="$1" out="$2" peer="$3" diag
  if diag="$(rf1_correlate "$out" "$peer")"; then
    setup_error "RF1: the detector accepted a near miss" "$label"
  fi
  [ -n "$diag" ] ||
    setup_error "RF1: the detector rejected a near miss without a diagnosis" "$label"
}

# A reply under the wrong id: the two plain replies swapped between the records.
sed 's/^rf1|exchange|who=plain-1|id=plain-1|reply=reply:rf1 plain-1 payload-plain-1$/rf1|exchange|who=plain-1|id=plain-1|reply=reply:rf1 plain-2 payload-plain-2/' \
  "$tmp/control.out" >"$tmp/swapped.out"
reject_pair "replies swapped between the two plain exchanges" "$tmp/swapped.out" "$tmp/control.peer"

# The fresh reply recorded as a plain exchange's: a reply that is not the response to that id's request.
sed 's/^rf1|exchange|who=plain-1|id=plain-1|reply=reply:rf1 plain-1 payload-plain-1$/rf1|exchange|who=plain-1|id=plain-1|reply=reply:rf1 fresh-1 payload-fresh-1/' \
  "$tmp/control.out" >"$tmp/misassociated.out"
reject_pair "a plain exchange carrying the fresh reply" "$tmp/misassociated.out" "$tmp/control.peer"

# An exchange record whose id is the other exchange's.
sed 's/^rf1|exchange|who=plain-2|id=plain-2|reply=reply:rf1 plain-2 payload-plain-2$/rf1|exchange|who=plain-2|id=fresh-1|reply=reply:rf1 plain-2 payload-plain-2/' \
  "$tmp/control.out" >"$tmp/wrongid.out"
reject_pair "an exchange record naming another exchange's id" "$tmp/wrongid.out" "$tmp/control.peer"

# One exchange record missing.
grep -v '^rf1|exchange|who=plain-2|' "$tmp/control.out" >"$tmp/missing.out"
reject_pair "a missing exchange record" "$tmp/missing.out" "$tmp/control.peer"

# One exchange recorded twice.
cat "$tmp/control.out" >"$tmp/repeated.out"
grep '^rf1|exchange|who=plain-1|' "$tmp/control.out" >>"$tmp/repeated.out"
reject_pair "a repeated exchange record" "$tmp/repeated.out" "$tmp/control.peer"

# The post-return attempt reported as a success.
sed 's/^rf1|postReturn|result=refused|/rf1|postReturn|result=ok|/' \
  "$tmp/control.out" >"$tmp/postok.out"
reject_pair "a post-return attempt reported as a success" "$tmp/postok.out" "$tmp/control.peer"

# The two plain requests on different peer connections.
sed 's/^rf1Peer|request|conn=2|id=plain-2|/rf1Peer|request|conn=3|id=plain-2|/; s/^rf1Peer|reply|conn=2|id=plain-2|/rf1Peer|reply|conn=3|id=plain-2|/' \
  "$tmp/control.peer" >"$tmp/plain-split.peer"
reject_pair "the two plain requests on different peer connections" "$tmp/control.out" "$tmp/plain-split.peer"

# The fresh request on the plain connection is not a control: RF1 makes no claim that the two routes use
# different peer connections, so such a pair is well-formed for this contract.

# A peer reply that is not the response derived from its request line.
sed 's/^rf1Peer|reply|conn=2|id=plain-1|bytes=reply:rf1 plain-1 payload-plain-1$/rf1Peer|reply|conn=2|id=plain-1|bytes=reply:rf1 plain-1 payload-plain-other/' \
  "$tmp/control.peer" >"$tmp/underived.peer"
reject_pair "a peer reply not derived from its request" "$tmp/control.out" "$tmp/underived.peer"

# A peer reply that arrived on another connection than its request.
sed 's/^rf1Peer|reply|conn=2|id=plain-1|/rf1Peer|reply|conn=1|id=plain-1|/' \
  "$tmp/control.peer" >"$tmp/reply-elsewhere.peer"
reject_pair "a peer reply on a connection its request did not use" "$tmp/control.out" "$tmp/reply-elsewhere.peer"

# An unexpected line delivered to the peer, which is what a successful post-return send would leave behind.
cp "$tmp/control.peer" "$tmp/unexpected.peer"
printf 'rf1Peer|request|conn=1|id=postreturn|line=rf1 postreturn payload-postreturn\n' >>"$tmp/unexpected.peer"
reject_pair "a request for the post-return id" "$tmp/control.out" "$tmp/unexpected.peer"

printf 'RF1 control: the detector accepted a well-formed caller/peer pair and rejected a swapped reply, a fresh reply under a plain id, a record naming another id, a missing record, a repeated record, a post-return success, the two plain requests on different connections, a reply not derived from its request, a reply on another connection, and a peer request for the post-return id\n'

# --- the caller and the peer, under the fixture's temporary directory ——————————————————————————————————————
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"
[[ -d .lake/packages ]] ||
  setup_error ".lake/packages is absent; resolved local dependencies are required and this fixture does not fetch" \
    "run from a tree whose dependencies are already resolved"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the local loopback peer needs it"

cat >"$tmp/rf1_peer.py" <<'PY'
import select
import socket
import sys
import time

port_file = sys.argv[1]
deadline = time.monotonic() + float(sys.argv[2])
expected_ids = ("fresh-1", "plain-1", "plain-2")


def emit(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(4)
with open(port_file, "w") as handle:
    handle.write(str(srv.getsockname()[1]) + "\n")
srv.setblocking(False)

conns = []
accepted = 0
served = set()

while len(served) < len(expected_ids) and time.monotonic() < deadline:
    open_conns = [c["sock"] for c in conns if not c["eof"]]
    try:
        readable, _, _ = select.select([srv] + open_conns, [], [], 0.2)
    except OSError:
        break
    for sock in readable:
        if sock is srv:
            try:
                conn, _ = srv.accept()
            except OSError:
                continue
            conn.setblocking(False)
            accepted += 1
            conns.append({"sock": conn, "buf": b"", "conn": accepted, "eof": False})
            continue
        entry = next(e for e in conns if e["sock"] is sock)
        try:
            chunk = sock.recv(4096)
        except OSError:
            chunk = b""
        if not chunk:
            entry["eof"] = True
            continue
        entry["buf"] += chunk
        while b"\n" in entry["buf"]:
            raw, entry["buf"] = entry["buf"].split(b"\n", 1)
            line = raw.decode("utf-8", "replace")
            parts = line.split(" ")
            if len(parts) != 3 or parts[0] != "rf1":
                emit("rf1Peer|malformed|conn=%d|line=%s" % (entry["conn"], line))
                continue
            tag = parts[1]
            emit("rf1Peer|request|conn=%d|id=%s|line=%s" % (entry["conn"], tag, line))
            payload = ("reply:" + line + "\n").encode("utf-8")
            try:
                entry["sock"].sendall(payload)
            except OSError:
                emit("rf1Peer|refused|conn=%d|id=%s" % (entry["conn"], tag))
                continue
            emit("rf1Peer|reply|conn=%d|id=%s|bytes=reply:%s" % (entry["conn"], tag, line))
            if tag in expected_ids:
                served.add(tag)

if len(served) < len(expected_ids):
    emit("rf1Peer|incomplete|served=%s" % ",".join(sorted(served)))
for entry in conns:
    try:
        entry["sock"].close()
    except OSError:
        pass
srv.close()
PY

# Build the tree the fixture is run in. `tcpClient` imports the public client and runtime modules the caller
# uses, so its link response carries every object the compiled caller needs.
bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
  setup_error "the tcpClient target did not build" \
    "invocation: lake build tcpClient" \
    "log tail: $(tail -n 20 "$tmp/build.log" | tr '\n' ' ')"
rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
[ -f "$rsp" ] ||
  setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$tmp/link.rsp" ||
  setup_error "could not read the link response file: $rsp"

bounded_build lake env lean --stdin -c "$tmp/RF1Caller.c" <"tests/run-fresh-contract.lean" \
  >"$tmp/lean.log" 2>&1 ||
  setup_error "the scenario caller did not compile" "$(tail -n 30 "$tmp/lean.log")"
[ -s "$tmp/RF1Caller.c" ] ||
  setup_error "the scenario caller produced no C output" "expected a nonempty $tmp/RF1Caller.c"

bounded_build lake env leanc -o "$tmp/rf1Driver" "$tmp/RF1Caller.c" "@$tmp/link.rsp" \
  >"$tmp/link.log" 2>&1 ||
  setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
[ -x "$tmp/rf1Driver" ] ||
  setup_error "the scenario caller was not produced" "expected $tmp/rf1Driver to be executable"

# --- the scenario, once ————————————————————————————————————————————————————————————————————————————————————
timeout "$peer_watchdog" python3 -u "$tmp/rf1_peer.py" "$tmp/peer.port" "$peer_deadline" \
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

timeout "$run_watchdog" "$tmp/rf1Driver" "$port" >"$tmp/caller.out" 2>"$tmp/caller.err"
caller_status=$?

wait "$peer_pid" 2>/dev/null
peer_status=$?
peer_pid=""

if [ "$caller_status" -eq 124 ]; then
  setup_error "RF1: the invocation did not finish within ${run_watchdog}s; a bounded wait is not the assertion" \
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
if ! grep -qx 'rf1Driver|started' "$tmp/caller.out"; then
  setup_error "the caller did not reach its start line" \
    "caller exit status: $caller_status" \
    "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
    "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
fi

if ! correlation="$(rf1_correlate "$tmp/caller.out" "$tmp/peer.log")"; then
  then_failed "RF1 did not observe the fresh entry's post-return send refused and the listener-bound plain client reused across two calls" \
    "$correlation" \
    "caller exit status: $caller_status" \
    "caller stdout:" "$(sed 's/^/  /' "$tmp/caller.out")" \
    "peer log:" "$(sed 's/^/  /' "$tmp/peer.log")" \
    "caller stderr tail:" "$(tail -n 8 "$tmp/caller.err" | sed 's/^/  /')"
fi

if [ "$caller_status" -ne 0 ]; then
  then_failed "the caller exited $caller_status after emitting its records" \
    "caller stderr tail:" "$(tail -n 8 "$tmp/caller.err" | sed 's/^/  /')"
fi

post_result="$(grep '^rf1|postReturn|' "$tmp/caller.out" | head -n 1 | sed 's/^rf1|postReturn|result=//; s/|detail=.*$//')"

printf 'run-fresh-contract|RF1|ok|postReturn=%s|plain-client-reuse=cross-call|plain-client-calls=2|caller-exit=0\n' \
  "$post_result"

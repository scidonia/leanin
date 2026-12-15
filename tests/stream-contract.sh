#!/usr/bin/env bash
# Connected-stream contract checks: see tests/stream-contract.md.
#
#   nix develop -c bash tests/stream-contract.sh CS1
#   nix develop -c bash tests/stream-contract.sh CS2
#   nix develop -c bash tests/stream-contract.sh CS3
#   nix develop -c bash tests/stream-contract.sh CS4
#   nix develop -c bash tests/stream-contract.sh CS5
#   nix develop -c bash tests/stream-contract.sh CS6
#   nix develop -c bash tests/stream-contract.sh CS7
#   nix develop -c bash tests/stream-contract.sh CS8
#   nix develop -c bash tests/stream-contract.sh CS9
#   nix develop -c bash tests/stream-contract.sh CS10
#   nix develop -c bash tests/stream-contract.sh CS11
#
# The fixture is local only: a deterministic in-process fake for CS1-CS3 and CS10, temporary Python loopback peers
# for CS4, CS5, CS6 and CS11, and real adopted socketpair ends with the harness clock for CS7-CS9. It reaches no
# external network; the CS11 subject reads the live clock only to arm its deadline, whose assertion binds the
# typed error name, never elapsed time. Its exit statuses classify a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (the subject's missing, repeated, malformed or empty record or field)
#   2   setup only (a missing executable, an unavailable peer, port or peer output file, a structurally
#       malformed peer record, or GNU timeout failing to run the subject, statuses 125-127)
#   124 the subject outlived the bounded invocation (subject watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'stream-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/streamContract"
readonly CONN_DEADLINE_MESSAGE="Runtime.Conn: the receive deadline expired"

setup_error() {
  printf 'stream-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <scenario> <detail>...
  printf 'stream-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <scenario> <detail>...
  printf 'stream-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# subject_status <scenario> <rc> <stdout> <stderr file> — a zero subject exit proceeds to the scenario's own Then.
# A nonzero one is classified instead: 124 is the subject outliving the watchdog and 137 is a SIGKILL termination;
# both are reported distinctly and are neither a Then failure nor a setup failure. GNU timeout's own execution
# errors (125-127) are setup failures. Every other nonzero exit is the subject's observable outcome, so it fails
# the scenario's own Then.
subject_status() {
  local id="$1" rc="$2" out="$3" errfile="$4" err
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$id" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$id" "stdout: [$out]" "stderr: [$err]" ;;
  125 | 126 | 127)
    setup_error "$id: GNU timeout could not run the subject (exit $rc)" "stdout: [$out]" "stderr: [$err]"
    ;;
  *)
    then_failed "$id: the subject exited $rc: stdout=[$out] stderr=[$err]"
    ;;
  esac
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/stream-contract.sh <CS1|CS2|CS3|CS4|CS5|CS6|CS7|CS8|CS9|CS10|CS11>"
scenario="$1"

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build streamContract"

tmp="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record reading ------------------------------------------------------------------------------

# tokens <record> — the |-separated fields of a record, one per line.
tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

# field <key> <record> — the record's single nonempty `key=` value. Absent, repeated or empty fails, so a value
# is never bound from a neighbouring field or a repeat of the key.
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

# field_allow_empty <key> <record> — the record's single `key=` value, which may be empty. Peer records use it
# for bytes the client may not have sent.
field_allow_empty() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] || return 1
  printf '%s' "$val"
}

# bound_field <variable> <key> <record> <what> — bind the subject record's single nonempty `key` value. A
# missing, repeated or empty subject field is an observable outcome, so it fails the scenario's own Then.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    then_failed "$what has no single nonempty $key field (record: [$rec])"
  printf -v "$var" '%s' "$val"
}

# fields_of <record> — the record with its id and label fields removed.
fields_of() {
  local rec="$1"
  case "$rec" in
  *'|'*'|'*) printf '%s' "${rec#*|*|}" ;;
  *) printf '%s' "$rec" ;;
  esac
}

# record_is <fields> <key>... — true when `fields_of` output splits into exactly the named `key=value` fields, in
# that order, each nonempty and appearing once. A near miss that keeps the expected tokens cannot pass.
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

# only_record <output> <prefix> <what> — the one structured record on that stream. A subject that prints none,
# or more than one, has an observable outcome, so this fails the scenario's own Then.
only_record() {
  local output="$1" prefix="$2" what="$3"
  local -a lines=()
  mapfile -t lines <<< "$output"
  [ "${#lines[@]}" -eq 1 ] && [[ "${lines[0]}" == "$prefix"* ]] ||
    then_failed "$what did not print exactly one $prefix record (output: [$output])"
  printf '%s' "${lines[0]}"
}

# case_record <output> <prefix> <case> <what> — the single record whose line starts with
# <prefix>case=<case>|. A subject that prints none or more than one has an observable outcome, so this fails
# the scenario's own Then.
case_record() {
  local output="$1" prefix="$2" name="$3" what="$4"
  local -a matches=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [[ "$line" == "${prefix}case=${name}|"* ]] && matches+=("$line")
  done <<< "$output"
  [ "${#matches[@]}" -eq 1 ] ||
    then_failed "$what did not print exactly one ${prefix}case=${name} record (output: [$output])"
  printf '%s' "${matches[0]}"
}

# deadline_detail_is <value> — the exact-message detector for the D4 expiry text.
deadline_detail_is() { [ "$1" = "$CONN_DEADLINE_MESSAGE" ]; }

# stub_recv_absent <record> — true only when the record is the exact well-formed `streamContract|stub|recv?=none`
# projection. A near miss that keeps the tokens cannot pass.
stub_recv_absent() {
  local rec="$1" val
  [[ "$rec" == "streamContract|stub|"* ]] || return 1
  record_is "$(fields_of "$rec")" "recv?" || return 1
  val="$(field "recv?" "$rec")" || return 1
  [ "$val" = "none" ]
}

# --- peer helpers --------------------------------------------------------------------------------

wait_file() { # <file> <what>
  local i
  for i in $(seq 1 400); do [ -s "$1" ] && return 0; sleep 0.05; done
  setup_error "$2: the fixture did not report within the bounded wait" "file: $1"
}

wait_peer() { # <donefile> <what>
  local i
  for i in $(seq 1 400); do [ -s "$1" ] && return 0; sleep 0.05; done
  setup_error "$2: the peer did not finish within the bounded wait" "file: $1"
}

echo_port() { # <portfile>
  wait_file "$1" "the loopback peer"
  head -n 1 "$1"
}

peer_record() { # <record file> <what>
  [ -s "$1" ] || setup_error "$2: the peer wrote no record" "file: $1"
  cat "$1"
}

# peer_fields_is <record> <prefix> <key>... — true when the peer record starts with <prefix> and carries exactly
# the named fields, in that order, each once. Values may be empty because they record bytes the client may not
# have sent; a malformed structure is a fixture failure, not a subject outcome.
peer_fields_is() {
  local rec="$1" prefix="$2"
  shift 2
  local -a want=("$@")
  [[ "$rec" == "$prefix"* ]] || return 1
  local rest="${rec#"$prefix"}" tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="*) : ;;
    *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(tokens "$rest")
  [ "$n" -eq "${#want[@]}" ]
}

# peer_value <variable> <key> <record> <what> — bind the peer's single `key` value, which may be empty. Callers
# run peer_fields_is first, so a failure here is a fixture-structure failure.
peer_value() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field_allow_empty "$key" "$rec")" ||
    setup_error "$what has no single $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# --- scenarios -----------------------------------------------------------------------------------

cs1() {
  local out rc rec data reads partial
  out="$(bounded "$EXE" fake 2>"$tmp/cs1.err")"
  rc=$?
  subject_status CS1 "$rc" "$out" "$tmp/cs1.err"
  rec="$(only_record "$out" "streamContract|fake|" CS1)"
  bound_field data read "$rec" "CS1 record"
  bound_field reads reads "$rec" "CS1 record"
  bound_field partial partial "$rec" "CS1 record"
  [ "$data" = "abcdefghijkl" ] ||
    then_failed "CS1: read=[$data] expected abcdefghijkl (record: $rec)"
  [ "$reads" = "3" ] || then_failed "CS1: reads=[$reads] expected 3 (record: $rec)"
  [ "$partial" = "yes" ] || then_failed "CS1: partial=[$partial] expected yes (record: $rec)"
  note "CS1|ok|$rec"
}

cs2() {
  local out rc rec data writes shortw flush close refused detail
  out="$(bounded "$EXE" fake 2>"$tmp/cs2.err")"
  rc=$?
  subject_status CS2 "$rc" "$out" "$tmp/cs2.err"
  rec="$(only_record "$out" "streamContract|fake|" CS2)"
  bound_field data write "$rec" "CS2 record"
  bound_field writes writes "$rec" "CS2 record"
  bound_field shortw shortWrite "$rec" "CS2 record"
  bound_field flush flush "$rec" "CS2 record"
  bound_field close close "$rec" "CS2 record"
  bound_field refused refused "$rec" "CS2 record"
  bound_field detail detail "$rec" "CS2 record"
  [ "$data" = "hello world" ] ||
    then_failed "CS2: write=[$data] expected the accepted bytes hello world (record: $rec)"
  [ "$writes" = "3" ] || then_failed "CS2: writes=[$writes] expected 3 (record: $rec)"
  [ "$shortw" = "yes" ] || then_failed "CS2: shortWrite=[$shortw] expected yes (record: $rec)"
  [ "$flush" = "1" ] || then_failed "CS2: flush=[$flush] expected 1 (record: $rec)"
  [ "$close" = "ok" ] || then_failed "CS2: close=[$close] expected ok (record: $rec)"
  [ "$refused" = "yes" ] || then_failed "CS2: refused=[$refused] expected yes (record: $rec)"
  case "$detail" in
  eof | data)
    then_failed "CS2: the read after close reported $detail instead of an error (record: $rec)"
    ;;
  esac
  note "CS2|ok|$rec"
}

cs3() {
  local out rc errout rec errrec close detail error
  out="$(bounded "$EXE" fake-close-refused 2>"$tmp/cs3.err")"
  rc=$?
  subject_status CS3 "$rc" "$out" "$tmp/cs3.err"
  errout="$(cat "$tmp/cs3.err")"
  rec="$(only_record "$out" "streamContract|fake-close-refused|" CS3)"
  record_is "$(fields_of "$rec")" close detail ||
    then_failed "CS3: stdout record does not have the declared close/detail shape: $rec"
  errrec="$(only_record "$errout" "streamContract|fake-close-refused|" "CS3 stderr")"
  record_is "$(fields_of "$errrec")" error ||
    then_failed "CS3: stderr record does not have the declared error shape: $errrec"
  bound_field close close "$rec" "CS3 stdout record"
  bound_field detail detail "$rec" "CS3 stdout record"
  bound_field error error "$errrec" "CS3 stderr record"
  [ "$close" = "refused" ] ||
    then_failed "CS3: reported close=$close instead of a refusal: $rec"
  [ "$detail" = "streamContract fake: close refused" ] ||
    then_failed "CS3: stdout detail=[$detail] does not name the refusal (record: $rec)"
  [ "$error" = "streamContract fake: close refused" ] ||
    then_failed "CS3: stderr error=[$error] does not name the refusal (record: $errrec)"
  [ "$detail" = "$error" ] ||
    then_failed "CS3: stdout detail=[$detail] and stderr error=[$error] disagree"
  note "CS3|ok|stdout=$rec|stderr=$errrec"
}

cs4() {
  local portfile recf donef port out rc rec peer
  local sent sync payload data reads partial wrote writes shortw flush close refused
  portfile="$tmp/cs4.port"
  recf="$tmp/cs4.rec"
  donef="$tmp/cs4.done"

  cat >"$tmp/cs4_peer.py" <<'PY'
import socket, sys

portf, recf, donef, label = sys.argv[1:5]
sent = b""
sync = b""
payload = b""


def esc(raw):
    return (raw.decode("utf-8", "replace")
            .replace("\\", "\\\\")
            .replace("\n", "\\n")
            .replace("|", "\\x7c"))


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
try:
    c, _ = s.accept()
    c.settimeout(60.0)
    c.sendall(b"abcdefgh")
    sent += b"abcdefgh"
    while not sync.endswith(b"sync\n"):
        d = c.recv(4096)
        if not d:
            break
        sync += d
    c.sendall(b"ijkl")
    sent += b"ijkl"
    while len(payload) < 11:
        d = c.recv(4096)
        if not d:
            break
        payload += d
    c.close()
except OSError:
    pass
finally:
    try:
        s.close()
    except OSError:
        pass
    open(recf, "w").write("%s|peer|sent=%s|sync=%s|payload=%s\n"
                          % (label, esc(sent), esc(sync), esc(payload)))
    open(donef, "w").write("done\n")
PY

  python3 -u "$tmp/cs4_peer.py" "$portfile" "$recf" "$donef" CS4 >"$tmp/cs4.peer.log" 2>&1 &
  server_pid=$!
  port="$(echo_port "$portfile")" || setup_error "the CS4 loopback peer did not report its port"
  out="$(bounded "$EXE" tcp "$port" 2>"$tmp/cs4.err")"
  rc=$?
  subject_status CS4 "$rc" "$out" "$tmp/cs4.err"
  rec="$(only_record "$out" "streamContract|tcp|" CS4)"
  wait_peer "$donef" "CS4 peer"
  peer="$(peer_record "$recf" "CS4 peer")"
  peer_fields_is "$peer" "CS4|peer|" sent sync payload ||
    setup_error "CS4 peer record does not have the declared sent/sync/payload shape" "record: [$peer]"
  peer_value sent sent "$peer" "CS4 peer record"
  peer_value sync sync "$peer" "CS4 peer record"
  peer_value payload payload "$peer" "CS4 peer record"
  bound_field data read "$rec" "CS4 client record"
  bound_field reads reads "$rec" "CS4 client record"
  bound_field partial partial "$rec" "CS4 client record"
  bound_field wrote write "$rec" "CS4 client record"
  bound_field writes writes "$rec" "CS4 client record"
  bound_field shortw shortWrite "$rec" "CS4 client record"
  bound_field flush flush "$rec" "CS4 client record"
  bound_field close close "$rec" "CS4 client record"
  bound_field refused refused "$rec" "CS4 client record"
  bound_field detail detail "$rec" "CS4 client record"
  [ "$sent" = "abcdefghijkl" ] ||
    then_failed "CS4: the peer sent=[$sent] expected abcdefghijkl (peer record: $peer)"
  [ "$sync" = 'sync\n' ] ||
    then_failed "CS4: the peer's sync field=[$sync] expected the escaped line sync\\n (peer record: $peer)"
  [ "$payload" = "hello world" ] ||
    then_failed "CS4: the peer received payload=[$payload] expected hello world (peer record: $peer)"
  [ "$data" = "$sent" ] ||
    then_failed "CS4: client read=[$data] differs from the peer's sent=[$sent]"
  [ "$wrote" = "$payload" ] ||
    then_failed "CS4: client write=[$wrote] differs from the peer's received payload=[$payload]"
  [ "$partial" = "yes" ] || then_failed "CS4: partial=[$partial] expected yes (record: $rec)"
  [ "$writes" = "3" ] ||
    then_failed "CS4: writes=[$writes] expected 3 (record: $rec)"
  [ "$shortw" = "yes" ] || then_failed "CS4: shortWrite=[$shortw] expected yes (record: $rec)"
  [ "$flush" = "ok" ] || then_failed "CS4: flush=[$flush] expected ok (record: $rec)"
  [ "$close" = "ok" ] || then_failed "CS4: close=[$close] expected ok (record: $rec)"
  [ "$refused" = "yes" ] || then_failed "CS4: refused=[$refused] expected yes (record: $rec)"
  case "$detail" in
  eof | data)
    then_failed "CS4: the read after close reported $detail instead of an error (record: $rec)"
    ;;
  esac
  case "$reads" in
  '' | *[!0-9]*)
    then_failed "CS4: the reads field is not a count (record: $rec)"
    ;;
  esac
  [ "$reads" -ge 2 ] ||
    then_failed "CS4: reads=[$reads] but the two reads require at least two calls (record: $rec)"
  note "CS4|ok|client=$rec|peer=$peer"
}

cs5() {
  local portfile recf donef port out rc rec peer
  local wrote flush data reads partial close refused req resp
  portfile="$tmp/cs5.port"
  recf="$tmp/cs5.rec"
  donef="$tmp/cs5.done"

  cat >"$tmp/cs5_peer.py" <<'PY'
import socket, sys

portf, recf, donef, label = sys.argv[1:5]
req = b""
resp = b""
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
try:
    c, _ = s.accept()
    c.settimeout(60.0)
    while len(req) < 4:
        d = c.recv(4096)
        if not d:
            break
        req += d
    c.sendall(b"pong")
    resp = b"pong"
    c.close()
except OSError:
    pass
finally:
    try:
        s.close()
    except OSError:
        pass
    open(recf, "w").write("%s|peer|request=%s|response=%s\n"
                          % (label, req.decode("utf-8", "replace"), resp.decode("utf-8", "replace")))
    open(donef, "w").write("done\n")
PY

  python3 -u "$tmp/cs5_peer.py" "$portfile" "$recf" "$donef" CS5 >"$tmp/cs5.peer.log" 2>&1 &
  server_pid=$!
  port="$(echo_port "$portfile")" || setup_error "the CS5 loopback peer did not report its port"
  out="$(bounded "$EXE" pinned "$port" 2>"$tmp/cs5.err")"
  rc=$?
  subject_status CS5 "$rc" "$out" "$tmp/cs5.err"
  rec="$(only_record "$out" "streamContract|pinned|" CS5)"
  wait_peer "$donef" "CS5 peer"
  peer="$(peer_record "$recf" "CS5 peer")"
  record_is "$(fields_of "$rec")" write flush read reads partial close refused ||
    then_failed "CS5: client record does not have the declared write/flush/read/reads/partial/close/refused shape: $rec"
  peer_fields_is "$peer" "CS5|peer|" request response ||
    setup_error "CS5 peer record does not have the declared request/response shape" "record: [$peer]"
  bound_field wrote write "$rec" "CS5 client record"
  bound_field flush flush "$rec" "CS5 client record"
  bound_field data read "$rec" "CS5 client record"
  bound_field reads reads "$rec" "CS5 client record"
  bound_field partial partial "$rec" "CS5 client record"
  bound_field close close "$rec" "CS5 client record"
  bound_field refused refused "$rec" "CS5 client record"
  peer_value req request "$peer" "CS5 peer record"
  peer_value resp response "$peer" "CS5 peer record"
  [ "$wrote" = "4" ] ||
    then_failed "CS5: write=[$wrote] expected the four accepted bytes (record: $rec)"
  [ "$flush" = "ok" ] || then_failed "CS5: flush=[$flush] expected ok (record: $rec)"
  [ "$req" = "ping" ] ||
    then_failed "CS5: the peer received request=[$req] expected ping (peer record: $peer)"
  [ "$resp" = "pong" ] ||
    then_failed "CS5: the peer response=[$resp] expected pong (peer record: $peer)"
  [ "$data" = "$resp" ] ||
    then_failed "CS5: client read=[$data] differs from the peer's response=[$resp]"
  [ "$data" = "pong" ] ||
    then_failed "CS5: client read=[$data] expected pong (record: $rec)"
  [ "$reads" = "4" ] ||
    then_failed "CS5: reads=[$reads] expected 4 (record: $rec)"
  [ "$partial" = "yes" ] || then_failed "CS5: partial=[$partial] expected yes (record: $rec)"
  [ "$close" = "ok" ] || then_failed "CS5: close=[$close] expected ok (record: $rec)"
  [ "$refused" = "closed" ] ||
    then_failed "CS5: refused=[$refused] expected closed (record: $rec)"
  note "CS5|ok|client=$rec|peer=$peer"
}

cs6() {
  local portfile recf donef port out rc rec peer
  local sent sync payload data reads partial wrote writes shortw flush close refused detail
  portfile="$tmp/cs6.port"
  recf="$tmp/cs6.rec"
  donef="$tmp/cs6.done"

  cat >"$tmp/cs6_peer.py" <<'PY'
import socket, sys

portf, recf, donef, label = sys.argv[1:5]
sent = b""
sync = b""
payload = b""


def esc(raw):
    return (raw.decode("utf-8", "replace")
            .replace("\\", "\\\\")
            .replace("\n", "\\n")
            .replace("|", "\\x7c"))


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
try:
    c, _ = s.accept()
    c.settimeout(60.0)
    c.sendall(b"abcdefgh")
    sent += b"abcdefgh"
    while not sync.endswith(b"sync\n"):
        d = c.recv(4096)
        if not d:
            break
        sync += d
    c.sendall(b"ijkl")
    sent += b"ijkl"
    while len(payload) < 11:
        d = c.recv(4096)
        if not d:
            break
        payload += d
    c.close()
except OSError:
    pass
finally:
    try:
        s.close()
    except OSError:
        pass
    open(recf, "w").write("%s|peer|sent=%s|sync=%s|payload=%s\n"
                          % (label, esc(sent), esc(sync), esc(payload)))
    open(donef, "w").write("done\n")
PY

  python3 -u "$tmp/cs6_peer.py" "$portfile" "$recf" "$donef" CS6 >"$tmp/cs6.peer.log" 2>&1 &
  server_pid=$!
  port="$(echo_port "$portfile")" || setup_error "the CS6 loopback peer did not report its port"
  out="$(bounded "$EXE" tcp "$port" 2>"$tmp/cs6.err")"
  rc=$?
  subject_status CS6 "$rc" "$out" "$tmp/cs6.err"
  rec="$(only_record "$out" "streamContract|tcp|" CS6)"
  wait_peer "$donef" "CS6 peer"
  peer="$(peer_record "$recf" "CS6 peer")"
  record_is "$(fields_of "$rec")" read reads partial write writes shortWrite flush close refused detail ||
    then_failed "CS6: client record does not have the declared read/reads/partial/write/writes/shortWrite/flush/close/refused/detail shape: $rec"
  peer_fields_is "$peer" "CS6|peer|" sent sync payload ||
    setup_error "CS6 peer record does not have the declared sent/sync/payload shape" "record: [$peer]"
  peer_value sent sent "$peer" "CS6 peer record"
  peer_value sync sync "$peer" "CS6 peer record"
  peer_value payload payload "$peer" "CS6 peer record"
  bound_field data read "$rec" "CS6 client record"
  bound_field reads reads "$rec" "CS6 client record"
  bound_field partial partial "$rec" "CS6 client record"
  bound_field wrote write "$rec" "CS6 client record"
  bound_field writes writes "$rec" "CS6 client record"
  bound_field shortw shortWrite "$rec" "CS6 client record"
  bound_field flush flush "$rec" "CS6 client record"
  bound_field close close "$rec" "CS6 client record"
  bound_field refused refused "$rec" "CS6 client record"
  bound_field detail detail "$rec" "CS6 client record"
  [ "$sent" = "abcdefghijkl" ] ||
    then_failed "CS6: the peer sent=[$sent] expected abcdefghijkl (peer record: $peer)"
  [ "$sync" = 'sync\n' ] ||
    then_failed "CS6: the peer's sync field=[$sync] expected the escaped line sync\\n (peer record: $peer)"
  [ "$payload" = "hello world" ] ||
    then_failed "CS6: the peer received payload=[$payload] expected hello world (peer record: $peer)"
  [ "$data" = "$sent" ] ||
    then_failed "CS6: client read=[$data] differs from the peer's sent=[$sent]"
  [ "$data" = "abcdefghijkl" ] ||
    then_failed "CS6: client read=[$data] expected abcdefghijkl (record: $rec)"
  [ "$wrote" = "$payload" ] ||
    then_failed "CS6: client write=[$wrote] differs from the peer's received payload=[$payload]"
  [ "$partial" = "yes" ] || then_failed "CS6: partial=[$partial] expected yes (record: $rec)"
  [ "$writes" = "3" ] ||
    then_failed "CS6: writes=[$writes] expected 3 (record: $rec)"
  [ "$shortw" = "yes" ] || then_failed "CS6: shortWrite=[$shortw] expected yes (record: $rec)"
  [ "$flush" = "ok" ] || then_failed "CS6: flush=[$flush] expected ok (record: $rec)"
  [ "$close" = "ok" ] || then_failed "CS6: close=[$close] expected ok (record: $rec)"
  [ "$refused" = "yes" ] || then_failed "CS6: refused=[$refused] expected yes (record: $rec)"
  [ "$detail" = "closed" ] ||
    then_failed "CS6: detail=[$detail] expected the typed carrier failure name closed (record: $rec)"
  case "$reads" in
  '' | *[!0-9]*)
    then_failed "CS6: the reads field is not a count (record: $rec)"
    ;;
  esac
  [ "$reads" -ge 2 ] ||
    then_failed "CS6: reads=[$reads] but the two reads require at least two calls (record: $rec)"
  note "CS6|ok|client=$rec|peer=$peer"
}

cs7() {
  local out rc rec caseval outcome bytes
  out="$(bounded "$EXE" pipe 2>"$tmp/cs7.err")"
  rc=$?
  subject_status CS7 "$rc" "$out" "$tmp/cs7.err"
  rec="$(case_record "$out" "streamContract|pipe|" data CS7)"
  record_is "$(fields_of "$rec")" case outcome bytes ||
    then_failed "CS7: data record does not have the declared case/outcome/bytes shape: $rec"
  bound_field caseval case "$rec" "CS7 record"
  bound_field outcome outcome "$rec" "CS7 record"
  bound_field bytes bytes "$rec" "CS7 record"
  [ "$caseval" = "data" ] ||
    then_failed "CS7: case=[$caseval] expected data (record: $rec)"
  [ "$outcome" = "data" ] ||
    then_failed "CS7: outcome=[$outcome] expected data (record: $rec)"
  [ "$bytes" = "hello" ] ||
    then_failed "CS7: bytes=[$bytes] expected the peer's scripted send hello (record: $rec)"
  note "CS7|ok|$rec"
}

cs8() {
  local out rc rec caseval outcome detail after
  out="$(bounded "$EXE" pipe 2>"$tmp/cs8.err")"
  rc=$?
  subject_status CS8 "$rc" "$out" "$tmp/cs8.err"
  rec="$(case_record "$out" "streamContract|pipe|" deadline CS8)"
  record_is "$(fields_of "$rec")" case outcome detail after ||
    then_failed "CS8: deadline record does not have the declared case/outcome/detail/after shape: $rec"
  bound_field caseval case "$rec" "CS8 record"
  bound_field outcome outcome "$rec" "CS8 record"
  bound_field detail detail "$rec" "CS8 record"
  bound_field after after "$rec" "CS8 record"
  deadline_detail_is "$CONN_DEADLINE_MESSAGE" ||
    then_failed "CS8: the deadline-message detector's affirmative control did not match the D4 message"
  if deadline_detail_is "${CONN_DEADLINE_MESSAGE% expired}"; then
    then_failed "CS8: the deadline-message detector accepted a prefix near miss"
  fi
  if deadline_detail_is "${CONN_DEADLINE_MESSAGE}."; then
    then_failed "CS8: the deadline-message detector accepted a suffix near miss"
  fi
  [ "$caseval" = "deadline" ] ||
    then_failed "CS8: case=[$caseval] expected deadline (record: $rec)"
  [ "$outcome" = "error" ] ||
    then_failed "CS8: outcome=[$outcome] expected error (record: $rec)"
  [ "$detail" = "$CONN_DEADLINE_MESSAGE" ] ||
    then_failed "CS8: detail=[$detail] expected the exact D4 message [$CONN_DEADLINE_MESSAGE] (record: $rec)"
  [ "$after" = "kept" ] ||
    then_failed "CS8: after=[$after] expected kept: the expiry must consume nothing (record: $rec)"
  note "CS8|ok|$rec"
}

cs9() {
  local out rc rec caseval outcome advance after
  out="$(bounded "$EXE" pipe 2>"$tmp/cs9.err")"
  rc=$?
  subject_status CS9 "$rc" "$out" "$tmp/cs9.err"
  rec="$(case_record "$out" "streamContract|pipe|" stop CS9)"
  record_is "$(fields_of "$rec")" case outcome advance after ||
    then_failed "CS9: stop record does not have the declared case/outcome/advance/after shape: $rec"
  bound_field caseval case "$rec" "CS9 record"
  bound_field outcome outcome "$rec" "CS9 record"
  bound_field advance advance "$rec" "CS9 record"
  bound_field after after "$rec" "CS9 record"
  [ "$caseval" = "stop" ] ||
    then_failed "CS9: case=[$caseval] expected stop (record: $rec)"
  [ "$outcome" = "stop" ] ||
    then_failed "CS9: outcome=[$outcome] expected stop, the outer none stop winner (record: $rec)"
  [ "$advance" = "yes" ] ||
    then_failed "CS9: advance=[$advance] expected yes: the withdraw step must run after the stop win (record: $rec)"
  [ "$after" = "kept" ] ||
    then_failed "CS9: after=[$after] expected the peer's scripted post-settle bytes kept (record: $rec)"
  note "CS9|ok|$rec"
}

cs10() {
  local out rc rec recvField
  stub_recv_absent "streamContract|stub|recv?=some" &&
    then_failed "CS10: the absence detector treated recv?=some as absent"
  stub_recv_absent "streamContract|stub|recv?=none" ||
    then_failed "CS10: the absence detector rejected its well-formed positive control"
  if stub_recv_absent "streamContract|stub|recv?=none|recv?=none"; then
    then_failed "CS10: the absence detector accepted a repeated field"
  fi
  if stub_recv_absent "streamContract|stub|recv?=none|extra=yes"; then
    then_failed "CS10: the absence detector accepted an extra field"
  fi
  if stub_recv_absent "streamContract|stub|recv?="; then
    then_failed "CS10: the absence detector accepted an empty field"
  fi
  if stub_recv_absent "streamContract|stub|recv?=None"; then
    then_failed "CS10: the absence detector accepted wrong-case None"
  fi
  if stub_recv_absent "streamContract|other|recv?=none"; then
    then_failed "CS10: the absence detector accepted a wrong record prefix"
  fi
  out="$(bounded "$EXE" stub 2>"$tmp/cs10.err")"
  rc=$?
  subject_status CS10 "$rc" "$out" "$tmp/cs10.err"
  rec="$(only_record "$out" "streamContract|stub|" CS10)"
  record_is "$(fields_of "$rec")" "recv?" ||
    then_failed "CS10: the stub record does not have the declared recv? shape: $rec"
  bound_field recvField "recv?" "$rec" "CS10 record"
  stub_recv_absent "$rec" ||
    then_failed "CS10: recv?=[$recvField] expected the default none (record: $rec)"
  [ "$recvField" = "none" ] ||
    then_failed "CS10: recv?=[$recvField] expected none (record: $rec)"
  note "CS10|ok|$rec"
}

cs11() {
  local portfile recf donef port out rc rec peer
  local datarec deadrec stoprec
  local sent after data outcome detail stop afterBytes
  portfile="$tmp/cs11.port"
  recf="$tmp/cs11.rec"
  donef="$tmp/cs11.done"

  cat >"$tmp/cs11_peer.py" <<'PY'
import socket, sys

portf, recf, donef, label = sys.argv[1:5]
sent = b""
after = b""


def esc(raw):
    return (raw.decode("utf-8", "replace")
            .replace("\\", "\\\\")
            .replace("\n", "\\n")
            .replace("|", "\\x7c"))


def wait_close(c):
    while c.recv(64):
        pass
    c.close()


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(3)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
try:
    c, _ = s.accept()
    c.settimeout(60.0)
    c.sendall(b"abcdefgh")
    sent = b"abcdefgh"
    wait_close(c)

    c, _ = s.accept()
    c.settimeout(60.0)
    wait_close(c)

    c, _ = s.accept()
    c.settimeout(60.0)
    buf = b""
    while b"\n" not in buf:
        d = c.recv(64)
        if not d:
            break
        buf += d
    if buf.split(b"\n", 1)[0] == b"stop-resolved":
        c.sendall(b"after-payload")
        after = b"after-payload"
    wait_close(c)
except OSError:
    pass
finally:
    try:
        s.close()
    except OSError:
        pass
    open(recf, "w").write("%s|peer|sent=%s|after=%s\n"
                          % (label, esc(sent), esc(after)))
    open(donef, "w").write("done\n")
PY

  python3 -u "$tmp/cs11_peer.py" "$portfile" "$recf" "$donef" CS11 >"$tmp/cs11.peer.log" 2>&1 &
  server_pid=$!
  port="$(echo_port "$portfile")" || setup_error "the CS11 loopback peer did not report its port"
  out="$(bounded "$EXE" tcp-recv "$port" 2>"$tmp/cs11.err")"
  rc=$?
  subject_status CS11 "$rc" "$out" "$tmp/cs11.err"
  wait_peer "$donef" "CS11 peer"
  peer="$(peer_record "$recf" "CS11 peer")"
  peer_fields_is "$peer" "CS11|peer|" sent after ||
    setup_error "CS11 peer record does not have the declared sent/after shape" "record: [$peer]"
  peer_value sent sent "$peer" "CS11 peer record"
  peer_value after after "$peer" "CS11 peer record"
  [ "$sent" = "abcdefgh" ] ||
    then_failed "CS11: the peer sent=[$sent] expected abcdefgh (peer record: $peer)"
  [ "$after" = "after-payload" ] ||
    then_failed "CS11: the peer's post-trigger bytes=[$after] expected after-payload (peer record: $peer)"

  datarec="$(case_record "$out" "streamContract|tcp-recv|" data CS11)"
  record_is "$(fields_of "$datarec")" case outcome bytes ||
    then_failed "CS11: data record does not have the declared case/outcome/bytes shape: $datarec"
  bound_field data case "$datarec" "CS11 data record"
  bound_field outcome outcome "$datarec" "CS11 data record"
  local dataBytes
  bound_field dataBytes bytes "$datarec" "CS11 data record"
  [ "$data" = "data" ] ||
    then_failed "CS11: data record case=[$data] expected data (record: $datarec)"
  [ "$outcome" = "data" ] ||
    then_failed "CS11: data record outcome=[$outcome] expected data (record: $datarec)"
  [ "$dataBytes" = "$sent" ] ||
    then_failed "CS11: data bytes=[$dataBytes] differ from the peer's sent=[$sent] (record: $datarec)"

  deadrec="$(case_record "$out" "streamContract|tcp-recv|" deadline CS11)"
  record_is "$(fields_of "$deadrec")" case outcome detail ||
    then_failed "CS11: deadline record does not have the declared case/outcome/detail shape: $deadrec"
  bound_field data case "$deadrec" "CS11 deadline record"
  bound_field outcome outcome "$deadrec" "CS11 deadline record"
  bound_field detail detail "$deadrec" "CS11 deadline record"
  [ "$data" = "deadline" ] ||
    then_failed "CS11: deadline record case=[$data] expected deadline (record: $deadrec)"
  [ "$outcome" = "error" ] ||
    then_failed "CS11: deadline record outcome=[$outcome] expected error (record: $deadrec)"
  [ "$detail" = "deadline" ] ||
    then_failed "CS11: deadline record detail=[$detail] expected the typed constructor name deadline (record: $deadrec)"

  stoprec="$(case_record "$out" "streamContract|tcp-recv|" stop CS11)"
  record_is "$(fields_of "$stoprec")" case outcome after ||
    then_failed "CS11: stop record does not have the declared case/outcome/after shape: $stoprec"
  bound_field data case "$stoprec" "CS11 stop record"
  bound_field outcome outcome "$stoprec" "CS11 stop record"
  local stopAfter
  bound_field stopAfter after "$stoprec" "CS11 stop record"
  [ "$data" = "stop" ] ||
    then_failed "CS11: stop record case=[$data] expected stop (record: $stoprec)"
  [ "$outcome" = "stop" ] ||
    then_failed "CS11: stop record outcome=[$outcome] expected stop, the outer none stop winner (record: $stoprec)"
  [ "$stopAfter" = "$after" ] ||
    then_failed "CS11: stop record after=[$stopAfter] differs from the peer's post-trigger bytes=[$after] (record: $stoprec)"
  note "CS11|ok|data=$datarec|deadline=$deadrec|stop=$stoprec|peer=$peer"
}

case "$scenario" in
CS1) cs1 ;;
CS2) cs2 ;;
CS3) cs3 ;;
CS4) cs4 ;;
CS5) cs5 ;;
CS6) cs6 ;;
CS7) cs7 ;;
CS8) cs8 ;;
CS9) cs9 ;;
CS10) cs10 ;;
CS11) cs11 ;;
*)
  setup_error "unknown scenario: $scenario" "expected CS1-CS11"
  ;;
esac

exit 0

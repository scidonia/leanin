#!/usr/bin/env bash
#
# Behaviour contract for cross-carrier IoSource wake on p>=2 carriers. See tests/iowake-multicarrier-contract.md.
#
# Usage (one scenario per invocation, from the repository root):
#
#   nix develop -c bash tests/iowake-multicarrier-contract.sh IW1
#   nix develop -c bash tests/iowake-multicarrier-contract.sh IW2
#   nix develop -c bash tests/iowake-multicarrier-contract.sh IW3
#   nix develop -c bash tests/iowake-multicarrier-contract.sh IW4
#   nix develop -c bash tests/iowake-multicarrier-contract.sh PARSER
#
# IW1-IW3 compile the checked-in public-API Lean caller from tests/iowake-multicarrier-contract.lean, link it
# against the filtered controls response and run one scenario under Runtime.runCarriers e 2 with a same-process
# Python peer over passed socketpair descriptors. IW4 is a pure-text documentation and awaitability-row
# preservation pin over the checked-in files, with temporary mutant copies, dispatched before any build or peer
# setup. PARSER runs the record parser self-control only.
#
# Exit statuses:
#   0   every named field and relation holds (IW1-IW3), IW4 pins hold, or PARSER self-control holds
#   1   the scenario's own Then failed, an IW4 required literal or row is missing or malformed, or an IW4 mutant
#       was accepted
#   2   setup only (build, compile, link, peer staging, malformed peer/record, missing python3, watchdog, or a
#       failed parser/IW4 detector self-control)
#   124 the subject outlived its bounded invocation (watchdog expiry; invocation-only, never a Then red)
#   137 the subject was terminated by SIGKILL
set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'iowake-multicarrier-contract: SETUP ERROR: cannot locate repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'iowake-multicarrier-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly BASE_REVISION="edc8f2c8742eb2cd8407fa52fc71635368fc021c"
readonly WATCHDOG="${LEANIN_IOWAKE_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_IOWAKE_BUILD_WATCHDOG:-1800}"
readonly scenario="${1:-}"

readonly IW1_CONTROL_PAYLOAD="iw1-ctl"
readonly IW1_TARGET_PAYLOAD="iw1-tgt"
readonly IW2_CONTROL_PAYLOAD="iw2-ctl"
readonly IW2_TARGET_PAYLOAD="iw2-tgt"
readonly IW3_PAYLOAD="iw3-payload"

case "$scenario" in
IW1 | IW2 | IW3 | IW4 | PARSER) ;;
*)
  printf 'iowake-multicarrier-contract: SETUP ERROR: usage: %s IW1|IW2|IW3|IW4|PARSER\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf 'iowake-multicarrier-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'iowake-multicarrier-contract: %s THEN FAILED: %s\n' "$scenario" "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

watchdog_expired() {
  printf 'iowake-multicarrier-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss\n' "$scenario" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() {
  printf 'iowake-multicarrier-contract: TERMINATED: %s: the subject was terminated by SIGKILL\n' "$scenario" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ]; then
    kill "$peer_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record grammar and assertions ---------------------------------------------------------------

tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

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

bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    then_failed "$what has no single nonempty $key field (record: [$rec])"
  printf -v "$var" '%s' "$val"
}

# fields_of <record> — the record with its two leading identifier fields removed.
fields_of() {
  local rec="$1"
  case "$rec" in
  *'|'*'|'*) printf '%s' "${rec#*|*|}" ;;
  *) printf '%s' "$rec" ;;
  esac
}

# record_is <fields> <key>... — true when fields split into exactly the named key=value fields in order,
# each nonempty, each key appearing once, with no extra or reordered field.
record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k key
  local -A seen=()
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    key="${tok%%=*}"
    [ -z "${seen[$key]:-}" ] || return 1
    seen[$key]=1
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

case_record() {
  local file="$1" id="$2" what="$3" line
  local -a matches=()
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$line" ] || continue
      case "$line" in
      "record:iowakemulti|case=$id|"*) matches+=("$line") ;;
      esac
    done < "$file"
  fi
  [ "${#matches[@]}" -eq 1 ] ||
    then_failed "$what did not produce exactly one record:iowakemulti|case=$id| line (found ${#matches[@]})" \
      "output: [$(head -c 800 "$file" 2>/dev/null || true)]"
  printf '%s' "${matches[0]}"
}

peer_record() {
  local file="$1" id="$2" what="$3" line
  local -a lines=()
  [ -f "$file" ] || setup_error "$what: the peer produced no result file: $file"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    lines+=("$line")
  done < "$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "$what: the peer produced ${#lines[@]} nonempty lines, expected one" \
      "content: [$(cat "$file" 2>/dev/null || true)]"
  case "${lines[0]}" in
  "IWPEER|case=$id|"*) : ;;
  *) setup_error "$what: the peer record does not start IWPEER|case=$id|" "content: [${lines[0]}]" ;;
  esac
  printf '%s' "${lines[0]}"
}

peer_record_is() {
  local rec="$1" id="$2" what="$3"
  shift 3
  local -a want=("$@")
  case "$rec" in
  "IWPEER|case=$id|"*) : ;;
  *) return 1 ;;
  esac
  local tail="${rec#"IWPEER|case=$id|"}"
  local tok n=0 k key
  local -A seen=()
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    key="${tok%%=*}"
    [ -z "${seen[$key]:-}" ] || return 1
    seen[$key]=1
    n=$((n + 1))
  done < <(tokens "$tail")
  [ "$n" -eq "${#want[@]}" ]
}

require_peer_shape() {
  local rec="$1" id="$2" what="$3"
  shift 3
  peer_record_is "$rec" "$id" "$what" "$@" ||
    setup_error "$what: the peer record is structurally malformed" "record: [$rec]"
}

require_done() {
  local rec="$1" what="$2" val
  val="$(field done "$rec")" || then_failed "$what has no single done field (record: [$rec])"
  [ "$val" = 1 ] || then_failed "$what: done field is [$val], not 1 (record: [$rec])"
}

peer_field() {
  local key="$1" rec="$2" what="$3" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field (record: [$rec])"
  printf '%s' "$val"
}

require_decimal() {
  local value="$1" what="$2" rec="$3"
  [ -n "$value" ] || then_failed "$what is empty (record: [$rec])"
  case "$value" in
  *[!0-9]*) then_failed "$what [$value] is not decimal (record: [$rec])" ;;
  esac
}

hex_valid() {
  local hex="$1" len="$2"
  case "$hex" in *[!0-9a-f]*) return 1 ;; esac
  [ $((${#hex} % 2)) -eq 0 ] || return 1
  [ $((${#hex} / 2)) -eq "$len" ] || return 1
  return 0
}

hex_or_none_valid() {
  local hex="$1" len="$2"
  case "$hex" in
  none) [ "$len" -eq 0 ] ;;
  *) hex_valid "$hex" "$len" ;;
  esac
}

require_hex_or_none() {
  local hex="$1" len="$2" what="$3" rec="$4"
  require_decimal "$len" "$what length" "$rec"
  hex_or_none_valid "$hex" "$len" ||
    then_failed "$what [$hex]/$len is not lower-case hex or none for zero length (record: [$rec])"
}

hex_of_string() {
  printf '%s' "$1" | od -An -tx1 | tr -d ' \n'
}

expect_eq() {
  local actual="$1" expected="$2" what="$3" rec="$4"
  [ "$actual" = "$expected" ] ||
    then_failed "$what is [$actual], expected [$expected] (record: [$rec])"
}

expect_gt() {
  local a="$1" b="$2" what="$3" rec="$4"
  require_decimal "$a" "$what left" "$rec"
  require_decimal "$b" "$what right" "$rec"
  [ "$a" -gt "$b" ] ||
    then_failed "$what: [$a] is not greater than [$b] (record: [$rec])"
}

expect_ne() {
  local a="$1" b="$2" what="$3" rec="$4"
  [ "$a" != "$b" ] ||
    then_failed "$what: [$a] and [$b] are equal (record: [$rec])"
}

outcome_word_valid() {
  case "$1" in
  ok | error:userError | error:other | none) return 0 ;;
  *) return 1 ;;
  esac
}

bool_word_valid() {
  case "$1" in yes | no) return 0 ;; *) return 1 ;; esac
}

outcome_word() {
  local value="$1" what="$2" rec="$3"
  outcome_word_valid "$value" || then_failed "$what [$value] is not an outcome word (record: [$rec])"
}

bool_word() {
  local value="$1" what="$2" rec="$3"
  bool_word_valid "$value" || then_failed "$what [$value] is not yes/no (record: [$rec])"
}

check_record_shape() {
  local rec="$1" what="$2"
  shift 2
  record_is "$(fields_of "$rec")" "$@" ||
    then_failed "$what: the record does not have exactly the declared fields in order (record: [$rec])"
  require_done "$rec" "$what"
}

self_control() {
  local canon='record:iowakemulti|case=IW1|ownerTid=10|controlSubmitTid=10|controlReadyOutcome=ok|controlReadyReadable=yes|controlReadOutcome=ok|controlReadHex=6977312d63746c|controlReadLen=7|controlCloseOutcome=ok|ownerParkBefore=2|ownerUnparkBefore=1|ownerPinnedBefore=0|targetSubmitTid=11|targetReadyOutcome=ok|targetReadyReadable=yes|targetReadyWritable=no|targetReadOutcome=ok|targetReadHex=6977312d746774|targetReadLen=7|targetCloseOutcome=ok|done=1'
  local fields
  fields="$(fields_of "$canon")"
  record_is "$fields" ownerTid controlSubmitTid controlReadyOutcome controlReadyReadable \
    controlReadOutcome controlReadHex controlReadLen controlCloseOutcome ownerParkBefore \
    ownerUnparkBefore ownerPinnedBefore targetSubmitTid targetReadyOutcome targetReadyReadable \
    targetReadyWritable targetReadOutcome targetReadHex targetReadLen targetCloseOutcome done ||
    setup_error "self-control: record parser rejected the canonical declared shape"
  local canon3='record:iowakemulti|case=IW3|ownerTid=10|ownerParkBefore=2|ownerUnparkBefore=1|ownerPinnedBefore=0|targetSubmitTid=11|waitReadySubmitUnparkDelta=1|readSubmitUnparkDelta=1|writeSubmitUnparkDelta=1|waitReadyResumeCount=0|readResumeCount=0|writeResumeCount=0|readOutcome=ok|readHex=6977332d7061796c6f6164|readLen=11|closeOutcome=ok|done=1'
  record_is "$(fields_of "$canon3")" ownerTid ownerParkBefore ownerUnparkBefore ownerPinnedBefore \
    targetSubmitTid waitReadySubmitUnparkDelta readSubmitUnparkDelta writeSubmitUnparkDelta \
    waitReadyResumeCount readResumeCount writeResumeCount readOutcome readHex readLen closeOutcome done ||
    setup_error "self-control: record parser rejected the canonical IW3 declared shape"
  record_is "ownerTid=10|done=1" ownerTid controlSubmitTid done &&
    setup_error "self-control: record parser accepted a missing field"
  record_is "ownerTid=10|ownerTid=10|controlSubmitTid=10|done=1" ownerTid controlSubmitTid done &&
    setup_error "self-control: record parser accepted a duplicated field"
  record_is "ownerTid=|controlSubmitTid=10|done=1" ownerTid controlSubmitTid done &&
    setup_error "self-control: record parser accepted an empty value"
  record_is "ownerTid=10|controlSubmitTid=10|extra=1|done=1" ownerTid controlSubmitTid done &&
    setup_error "self-control: record parser accepted an extra field"
  record_is "controlSubmitTid=10|ownerTid=10|done=1" ownerTid controlSubmitTid done &&
    setup_error "self-control: record parser accepted a reordered field"
  require_hex_or_none 6977312d63746c 7 "self-control" "$canon" ||
    setup_error "self-control: hex check rejected lowercase hex"
  hex_or_none_valid none 0 || setup_error "self-control: hex check rejected none/0"
  hex_or_none_valid none 1 && setup_error "self-control: hex check accepted none with nonzero length"
  hex_valid 6977312d63746c 8 && setup_error "self-control: hex check accepted wrong length"
  hex_valid 6977312d63746 7 && setup_error "self-control: hex check accepted odd-length hex"
  hex_valid 6977312D63746C 7 && setup_error "self-control: hex check accepted uppercase hex"
  hex_valid 6977312dzzzzzz 7 && setup_error "self-control: hex check accepted non-hex"
  local v
  for v in ok error:userError error:other none; do
    outcome_word_valid "$v" || setup_error "self-control: outcome detector rejected $v"
  done
  outcome_word_valid bogus && setup_error "self-control: outcome detector accepted a bogus token"
  bool_word_valid yes || setup_error "self-control: bool detector rejected yes"
  bool_word_valid no || setup_error "self-control: bool detector rejected no"
  bool_word_valid maybe && setup_error "self-control: bool detector accepted maybe"
  [ "$(hex_of_string 'AB')" = "4142" ] || setup_error "self-control: hex_of_string failed"
}

self_control

# --- build and link the standalone caller --------------------------------------------------------

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" atomic_obj netuv_lib loader runtime_obj
  bounded_build lake build controls LeanIn.Runtime.Io:o >"$tmp/build.log" 2>&1 ||
    setup_error "the controls target or Io object did not build" "$(tail -n 40 "$tmp/build.log")"
  [ -f "$rsp" ] || setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" > "$link" ||
    setup_error "could not read the link response file: $rsp"
  while IFS= read -r runtime_obj; do
    if ! grep -qF "\"$runtime_obj\"" "$link"; then
      printf '"%s"\n' "$runtime_obj" >> "$link"
    fi
  done < <(find "$repo_root/.lake/build/ir/LeanIn/Runtime" -maxdepth 1 -name '*.c.o.export' | sort)
  netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  if ! grep -qF "\"$netuv_lib\"" "$link"; then
    printf '"%s"\n' "$netuv_lib" >> "$link"
  fi
  atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj"
  loader="$tmp/lp-atomic.so"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 30 "$tmp/dynlib.log")"
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c "$tmp/caller.c" \
    < tests/iowake-multicarrier-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the contract caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/caller.c" ] || setup_error "the contract caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/caller.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the contract caller did not link" "$(tail -n 60 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the contract caller was not produced"
  SELF="$(realpath "$tmp/caller")"
}

require_python() {
  command -v python3 >/dev/null 2>&1 || setup_error "python3 is absent; the local peer needs it"
}

# --- local peer and subject runner ---------------------------------------------------------------

write_peer_script() {
  cat > "$tmp/peer.py" <<'PY'
import os
import select
import signal
import socket
import subprocess
import sys
import time


class ChildExited(Exception):
    def __init__(self, rc, marker):
        self.rc = rc
        self.marker = marker


case = sys.argv[1]
lean_exe = sys.argv[2]
workdir = sys.argv[3]
peer_out = sys.argv[4]
os.makedirs(workdir, exist_ok=True)
subject_out_path = os.path.join(workdir, "subject.out")
subject_err_path = os.path.join(workdir, "subject.err")
child = None
peer_fields = []
resources = []
case = case


def add_field(key, value):
    peer_fields.append((key, str(value)))


def rec_hex(data):
    return data.hex() if data else "none"


def write_peer_record():
    line = "IWPEER|case=" + case + "|" + "|".join(f"{k}={v}" for k, v in peer_fields) + "|done=1\n"
    with open(peer_out, "w") as fh:
        fh.write(line)


def marker_path(name):
    return os.path.join(workdir, name)


def wait_marker(name):
    path = marker_path(name)
    while not os.path.exists(path):
        if child is not None:
            rc = child.poll()
            if rc is not None:
                if os.path.exists(path):
                    break
                raise ChildExited(rc, name)
        time.sleep(0.005)
    return path


def close_quiet(obj):
    try:
        if isinstance(obj, int):
            os.close(obj)
        else:
            obj.close()
    except Exception:
        pass


def observe_eof(sock, wait_seconds=5.0):
    ready, _, _ = select.select([sock], [], [], wait_seconds)
    if not ready:
        return "no"
    data = sock.recv(16)
    return "yes" if data == b"" else "no"


def drain_peer_stream(sock, wait_seconds=5.0):
    data = bytearray()
    while True:
        ready, _, _ = select.select([sock], [], [], wait_seconds)
        if not ready:
            return bytes(data), "no"
        chunk = sock.recv(65536)
        if not chunk:
            return bytes(data), "yes"
        data.extend(chunk)


def sigterm(signum, frame):
    if child is not None and child.poll() is None:
        try:
            child.kill()
        except Exception:
            pass
    sys.exit(124)


signal.signal(signal.SIGTERM, sigterm)
signal.signal(signal.SIGINT, sigterm)

try:
    pass_fds = []
    fd_args = []
    close_after_spawn = []
    resources = []
    prepared = {}

    if case == "IW1":
        a1, b1 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        a2, b2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        resources.extend([a1, b1, a2, b2])
        fd1 = a1.fileno()
        fd2 = a2.fileno()
        control_payload = b"iw1-ctl"
        target_payload = b"iw1-tgt"
        b1.sendall(control_payload)
        b2.sendall(target_payload)
        pass_fds = [fd1, fd2]
        fd_args = [str(fd1), str(fd2)]
        close_after_spawn = [a1, a2]
        prepared = {"fd1": fd1, "fd2": fd2, "b1": b1, "b2": b2,
                    "control_payload": control_payload, "target_payload": target_payload}
    elif case == "IW2":
        a1, b1 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        a2, b2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        resources.extend([a1, b1, a2, b2])
        fd1 = a1.fileno()
        fd2 = a2.fileno()
        pass_fds = [fd1, fd2]
        fd_args = [str(fd1), str(fd2)]
        close_after_spawn = [a1, a2]
        prepared = {"fd1": fd1, "fd2": fd2, "b1": b1, "b2": b2}
    elif case == "IW3":
        a1, b1 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        r1, w1 = os.pipe()
        resources.extend([a1, b1, r1, w1])
        os.set_blocking(w1, False)
        chunk = b"x" * 4096
        while True:
            try:
                os.write(w1, chunk)
            except BlockingIOError:
                break
        fd1 = a1.fileno()
        pipe_fd = w1
        pass_fds = [fd1, pipe_fd]
        fd_args = [str(fd1), str(pipe_fd)]
        close_after_spawn = [a1, w1]
        prepared = {"fd1": fd1, "b1": b1, "payload": b"iw3-payload"}
    else:
        raise RuntimeError("unknown peer case: " + case)

    out_fh = open(subject_out_path, "wb")
    err_fh = open(subject_err_path, "wb")
    resources.extend([out_fh, err_fh])
    child = subprocess.Popen(
        [lean_exe, case, workdir] + fd_args,
        pass_fds=tuple(pass_fds),
        stdout=out_fh,
        stderr=err_fh,
    )
    for obj in close_after_spawn:
        close_quiet(obj)

    if case == "IW3":
        wait_marker("iw3_withdrawn")
        payload = prepared["payload"]
        prepared["b1"].sendall(payload)

    rc = child.wait()
    if rc != 0:
        try:
            err_text = open(subject_err_path, "r", errors="replace").read()
        except Exception:
            err_text = ""
        sys.stderr.write(err_text)
        sys.exit(2 if rc == 2 else 1)

    if case == "IW1":
        control_eof = observe_eof(prepared["b1"])
        target_eof = observe_eof(prepared["b2"])
        add_field("controlFd", prepared["fd1"])
        add_field("targetFd", prepared["fd2"])
        add_field("controlSentHex", rec_hex(prepared["control_payload"]))
        add_field("controlSentLen", len(prepared["control_payload"]))
        add_field("targetSentHex", rec_hex(prepared["target_payload"]))
        add_field("targetSentLen", len(prepared["target_payload"]))
        add_field("controlEof", control_eof)
        add_field("targetEof", target_eof)
    elif case == "IW2":
        control_data, control_eof = drain_peer_stream(prepared["b1"])
        target_data, target_eof = drain_peer_stream(prepared["b2"])
        add_field("controlFd", prepared["fd1"])
        add_field("targetFd", prepared["fd2"])
        add_field("controlRecvHex", rec_hex(control_data))
        add_field("controlRecvLen", len(control_data))
        add_field("targetRecvHex", rec_hex(target_data))
        add_field("targetRecvLen", len(target_data))
        add_field("controlEof", control_eof)
        add_field("targetEof", target_eof)
    elif case == "IW3":
        payload = prepared["payload"]
        add_field("targetFd", prepared["fd1"])
        add_field("sentHex", rec_hex(payload))
        add_field("sentLen", len(payload))

    write_peer_record()
    sys.exit(0)
except ChildExited as exc:
    try:
        err_text = open(subject_err_path, "r", errors="replace").read()
    except Exception:
        err_text = ""
    if exc.rc == 2:
        sys.stderr.write(f"subject exited 2 before marker {exc.marker}\n" + err_text)
        sys.exit(2)
    try:
        markers = sorted(f for f in os.listdir(workdir) if not f.startswith("subject."))
    except Exception:
        markers = []
    sys.stderr.write(f"subject exited {exc.rc} before marker {exc.marker}; markers={markers}\n" + err_text)
    sys.exit(1)
except Exception as exc:
    sys.stderr.write(f"peer staging error: {exc}\n")
    sys.exit(2)
finally:
    if child is not None and child.poll() is None:
        try:
            child.kill()
        except Exception:
            pass
    for obj in resources:
        close_quiet(obj)
PY
}

wait_peer_classified() {
  local pid="$1" errfile="$2" what="$3" rc
  wait "$pid"
  rc=$?
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$what: peer reached watchdog bound" "$(tail -n 20 "$errfile" 2>/dev/null || true)" ;;
  137) sigkill_terminated "$what: peer terminated by SIGKILL" "$(tail -n 20 "$errfile" 2>/dev/null || true)" ;;
  2) setup_error "$what: staging or subject setup failed (exit 2)" "$(tail -n 30 "$errfile" 2>/dev/null || true)" ;;
  1) then_failed "$what: subject ran and exited nonzero" "$(tail -n 30 "$errfile" 2>/dev/null || true)" ;;
  125 | 126 | 127) setup_error "$what: GNU timeout could not run the peer (exit $rc)" ;;
  *) setup_error "$what: peer exited $rc" "$(tail -n 30 "$errfile" 2>/dev/null || true)" ;;
  esac
}

run_peer_scenario() {
  local case_id="$1"
  local run_dir="$tmp/run-$case_id"
  local peer_file="$tmp/$case_id.peer"
  mkdir -p "$run_dir"
  rm -f "$peer_file"
  timeout "$WATCHDOG" python3 "$tmp/peer.py" "$case_id" "$SELF" "$run_dir" "$peer_file" \
    >"$tmp/$case_id.peer.out" 2>"$tmp/$case_id.peer.err" &
  peer_pid=$!
  wait_peer_classified "$peer_pid" "$tmp/$case_id.peer.err" "$case_id peer"
  peer_pid=""
  SUBJECT_OUT="$run_dir/subject.out"
  PEER_FILE="$peer_file"
}

# --- scenario checks -----------------------------------------------------------------------------

check_iw1() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" IW1 "IW1 caller")"
  peer="$(peer_record "$PEER_FILE" IW1 "IW1 peer")"
  require_peer_shape "$peer" IW1 "IW1 peer" controlFd targetFd controlSentHex controlSentLen \
    targetSentHex targetSentLen controlEof targetEof done
  require_done "$peer" "IW1 peer"
  check_record_shape "$rec" "IW1 record" ownerTid controlSubmitTid controlReadyOutcome \
    controlReadyReadable controlReadOutcome controlReadHex controlReadLen controlCloseOutcome \
    ownerParkBefore ownerUnparkBefore ownerPinnedBefore targetSubmitTid targetReadyOutcome \
    targetReadyReadable targetReadyWritable targetReadOutcome targetReadHex targetReadLen \
    targetCloseOutcome done
  local ownerTid controlTid controlReadyOut controlReadyRead controlReadOut controlReadHex \
    controlReadLen controlClose ownerPark ownerUnpark ownerPinned targetTid targetReadyOut \
    targetReadyRead targetReadyWrite targetReadOut targetReadHex targetReadLen targetClose \
    controlFd targetFd controlSentHex controlSentLen targetSentHex targetSentLen controlEof targetEof
  bound_field ownerTid ownerTid "$rec" "IW1 record"
  bound_field controlTid controlSubmitTid "$rec" "IW1 record"
  bound_field controlReadyOut controlReadyOutcome "$rec" "IW1 record"
  bound_field controlReadyRead controlReadyReadable "$rec" "IW1 record"
  bound_field controlReadOut controlReadOutcome "$rec" "IW1 record"
  bound_field controlReadHex controlReadHex "$rec" "IW1 record"
  bound_field controlReadLen controlReadLen "$rec" "IW1 record"
  bound_field controlClose controlCloseOutcome "$rec" "IW1 record"
  bound_field ownerPark ownerParkBefore "$rec" "IW1 record"
  bound_field ownerUnpark ownerUnparkBefore "$rec" "IW1 record"
  bound_field ownerPinned ownerPinnedBefore "$rec" "IW1 record"
  bound_field targetTid targetSubmitTid "$rec" "IW1 record"
  bound_field targetReadyOut targetReadyOutcome "$rec" "IW1 record"
  bound_field targetReadyRead targetReadyReadable "$rec" "IW1 record"
  bound_field targetReadyWrite targetReadyWritable "$rec" "IW1 record"
  bound_field targetReadOut targetReadOutcome "$rec" "IW1 record"
  bound_field targetReadHex targetReadHex "$rec" "IW1 record"
  bound_field targetReadLen targetReadLen "$rec" "IW1 record"
  bound_field targetClose targetCloseOutcome "$rec" "IW1 record"
  controlFd="$(peer_field controlFd "$peer" "IW1 peer")"
  targetFd="$(peer_field targetFd "$peer" "IW1 peer")"
  controlSentHex="$(peer_field controlSentHex "$peer" "IW1 peer")"
  controlSentLen="$(peer_field controlSentLen "$peer" "IW1 peer")"
  targetSentHex="$(peer_field targetSentHex "$peer" "IW1 peer")"
  targetSentLen="$(peer_field targetSentLen "$peer" "IW1 peer")"
  controlEof="$(peer_field controlEof "$peer" "IW1 peer")"
  targetEof="$(peer_field targetEof "$peer" "IW1 peer")"

  require_decimal "$ownerTid" "IW1 ownerTid" "$rec"
  require_decimal "$controlTid" "IW1 controlSubmitTid" "$rec"
  require_decimal "$targetTid" "IW1 targetSubmitTid" "$rec"
  require_decimal "$controlFd" "IW1 peer controlFd" "$peer"
  require_decimal "$targetFd" "IW1 peer targetFd" "$peer"
  expect_eq "$controlTid" "$ownerTid" "IW1 controlSubmitTid vs ownerTid" "$rec"
  outcome_word "$controlReadyOut" "IW1 controlReadyOutcome" "$rec"
  outcome_word "$controlReadOut" "IW1 controlReadOutcome" "$rec"
  outcome_word "$controlClose" "IW1 controlCloseOutcome" "$rec"
  bool_word "$controlReadyRead" "IW1 controlReadyReadable" "$rec"
  expect_eq "$controlReadyOut" ok "IW1 controlReadyOutcome" "$rec"
  expect_eq "$controlReadyRead" yes "IW1 controlReadyReadable" "$rec"
  expect_eq "$controlReadOut" ok "IW1 controlReadOutcome" "$rec"
  require_hex_or_none "$controlReadHex" "$controlReadLen" "IW1 controlRead" "$rec"
  require_hex_or_none "$controlSentHex" "$controlSentLen" "IW1 peer controlSent" "$peer"
  expect_eq "$controlSentHex" "$(hex_of_string "$IW1_CONTROL_PAYLOAD")" "IW1 peer controlSentHex vs fixed payload" "$peer"
  expect_eq "$controlSentLen" "$(printf '%s' "$IW1_CONTROL_PAYLOAD" | wc -c | tr -d ' ')" "IW1 peer controlSentLen vs fixed payload" "$peer"
  expect_eq "$controlReadHex" "$controlSentHex" "IW1 controlReadHex vs peer controlSentHex" "$rec"
  expect_eq "$controlReadLen" "$controlSentLen" "IW1 controlReadLen vs peer controlSentLen" "$rec"
  expect_eq "$controlClose" ok "IW1 controlCloseOutcome" "$rec"

  expect_gt "$ownerPark" "$ownerUnpark" "IW1 ownerParkBefore > ownerUnparkBefore" "$rec"
  require_decimal "$ownerPinned" "IW1 ownerPinnedBefore" "$rec"
  expect_eq "$ownerPinned" 0 "IW1 ownerPinnedBefore" "$rec"
  expect_ne "$targetTid" "$ownerTid" "IW1 targetSubmitTid vs ownerTid" "$rec"
  outcome_word "$targetReadyOut" "IW1 targetReadyOutcome" "$rec"
  outcome_word "$targetReadOut" "IW1 targetReadOutcome" "$rec"
  outcome_word "$targetClose" "IW1 targetCloseOutcome" "$rec"
  bool_word "$targetReadyRead" "IW1 targetReadyReadable" "$rec"
  bool_word "$targetReadyWrite" "IW1 targetReadyWritable" "$rec"
  expect_eq "$targetReadyOut" ok "IW1 targetReadyOutcome" "$rec"
  expect_eq "$targetReadyRead" yes "IW1 targetReadyReadable" "$rec"
  expect_eq "$targetReadyWrite" no "IW1 targetReadyWritable" "$rec"
  expect_eq "$targetReadOut" ok "IW1 targetReadOutcome" "$rec"
  require_hex_or_none "$targetReadHex" "$targetReadLen" "IW1 targetRead" "$rec"
  require_hex_or_none "$targetSentHex" "$targetSentLen" "IW1 peer targetSent" "$peer"
  expect_eq "$targetSentHex" "$(hex_of_string "$IW1_TARGET_PAYLOAD")" "IW1 peer targetSentHex vs fixed payload" "$peer"
  expect_eq "$targetSentLen" "$(printf '%s' "$IW1_TARGET_PAYLOAD" | wc -c | tr -d ' ')" "IW1 peer targetSentLen vs fixed payload" "$peer"
  expect_eq "$targetReadHex" "$targetSentHex" "IW1 targetReadHex vs peer targetSentHex" "$rec"
  expect_eq "$targetReadLen" "$targetSentLen" "IW1 targetReadLen vs peer targetSentLen" "$rec"
  expect_eq "$targetClose" ok "IW1 targetCloseOutcome" "$rec"
  bool_word "$controlEof" "IW1 peer controlEof" "$peer"
  bool_word "$targetEof" "IW1 peer targetEof" "$peer"
  expect_eq "$controlEof" yes "IW1 peer controlEof" "$peer"
  expect_eq "$targetEof" yes "IW1 peer targetEof" "$peer"
  printf 'iowake-multicarrier-contract|IW1|ok\n'
}

check_iw2() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" IW2 "IW2 caller")"
  peer="$(peer_record "$PEER_FILE" IW2 "IW2 peer")"
  require_peer_shape "$peer" IW2 "IW2 peer" controlFd targetFd controlRecvHex controlRecvLen \
    targetRecvHex targetRecvLen controlEof targetEof done
  require_done "$peer" "IW2 peer"
  check_record_shape "$rec" "IW2 record" ownerTid controlSubmitTid controlWriteOutcome \
    controlWriteAccepted controlWriteHex controlWriteLen controlCloseOutcome ownerParkBefore \
    ownerUnparkBefore ownerPinnedBefore targetSubmitTid targetWriteOutcome targetWriteAccepted \
    targetWriteHex targetWriteLen targetCloseOutcome done
  local ownerTid controlTid controlWriteOut controlWriteAccepted controlWriteHex controlWriteLen \
    controlClose ownerPark ownerUnpark ownerPinned targetTid targetWriteOut targetWriteAccepted \
    targetWriteHex targetWriteLen targetClose controlFd targetFd controlRecvHex controlRecvLen \
    targetRecvHex targetRecvLen controlEof targetEof
  bound_field ownerTid ownerTid "$rec" "IW2 record"
  bound_field controlTid controlSubmitTid "$rec" "IW2 record"
  bound_field controlWriteOut controlWriteOutcome "$rec" "IW2 record"
  bound_field controlWriteAccepted controlWriteAccepted "$rec" "IW2 record"
  bound_field controlWriteHex controlWriteHex "$rec" "IW2 record"
  bound_field controlWriteLen controlWriteLen "$rec" "IW2 record"
  bound_field controlClose controlCloseOutcome "$rec" "IW2 record"
  bound_field ownerPark ownerParkBefore "$rec" "IW2 record"
  bound_field ownerUnpark ownerUnparkBefore "$rec" "IW2 record"
  bound_field ownerPinned ownerPinnedBefore "$rec" "IW2 record"
  bound_field targetTid targetSubmitTid "$rec" "IW2 record"
  bound_field targetWriteOut targetWriteOutcome "$rec" "IW2 record"
  bound_field targetWriteAccepted targetWriteAccepted "$rec" "IW2 record"
  bound_field targetWriteHex targetWriteHex "$rec" "IW2 record"
  bound_field targetWriteLen targetWriteLen "$rec" "IW2 record"
  bound_field targetClose targetCloseOutcome "$rec" "IW2 record"
  controlFd="$(peer_field controlFd "$peer" "IW2 peer")"
  targetFd="$(peer_field targetFd "$peer" "IW2 peer")"
  controlRecvHex="$(peer_field controlRecvHex "$peer" "IW2 peer")"
  controlRecvLen="$(peer_field controlRecvLen "$peer" "IW2 peer")"
  targetRecvHex="$(peer_field targetRecvHex "$peer" "IW2 peer")"
  targetRecvLen="$(peer_field targetRecvLen "$peer" "IW2 peer")"
  controlEof="$(peer_field controlEof "$peer" "IW2 peer")"
  targetEof="$(peer_field targetEof "$peer" "IW2 peer")"

  require_decimal "$ownerTid" "IW2 ownerTid" "$rec"
  require_decimal "$controlTid" "IW2 controlSubmitTid" "$rec"
  require_decimal "$targetTid" "IW2 targetSubmitTid" "$rec"
  require_decimal "$controlFd" "IW2 peer controlFd" "$peer"
  require_decimal "$targetFd" "IW2 peer targetFd" "$peer"
  expect_eq "$controlTid" "$ownerTid" "IW2 controlSubmitTid vs ownerTid" "$rec"
  outcome_word "$controlWriteOut" "IW2 controlWriteOutcome" "$rec"
  outcome_word "$controlClose" "IW2 controlCloseOutcome" "$rec"
  expect_eq "$controlWriteOut" ok "IW2 controlWriteOutcome" "$rec"
  require_hex_or_none "$controlWriteHex" "$controlWriteLen" "IW2 controlWrite" "$rec"
  require_decimal "$controlWriteAccepted" "IW2 controlWriteAccepted" "$rec"
  expect_eq "$controlWriteHex" "$(hex_of_string "$IW2_CONTROL_PAYLOAD")" "IW2 controlWriteHex vs fixed payload" "$rec"
  expect_eq "$controlWriteLen" "$(printf '%s' "$IW2_CONTROL_PAYLOAD" | wc -c | tr -d ' ')" "IW2 controlWriteLen vs fixed payload" "$rec"
  expect_eq "$controlWriteAccepted" "$controlWriteLen" "IW2 controlWriteAccepted vs controlWriteLen" "$rec"
  require_hex_or_none "$controlRecvHex" "$controlRecvLen" "IW2 peer controlRecv" "$peer"
  expect_eq "$controlRecvHex" "$controlWriteHex" "IW2 peer controlRecvHex vs controlWriteHex" "$rec"
  expect_eq "$controlRecvLen" "$controlWriteLen" "IW2 peer controlRecvLen vs controlWriteLen" "$rec"
  expect_eq "$controlClose" ok "IW2 controlCloseOutcome" "$rec"

  expect_gt "$ownerPark" "$ownerUnpark" "IW2 ownerParkBefore > ownerUnparkBefore" "$rec"
  require_decimal "$ownerPinned" "IW2 ownerPinnedBefore" "$rec"
  expect_eq "$ownerPinned" 0 "IW2 ownerPinnedBefore" "$rec"
  expect_ne "$targetTid" "$ownerTid" "IW2 targetSubmitTid vs ownerTid" "$rec"
  outcome_word "$targetWriteOut" "IW2 targetWriteOutcome" "$rec"
  outcome_word "$targetClose" "IW2 targetCloseOutcome" "$rec"
  expect_eq "$targetWriteOut" ok "IW2 targetWriteOutcome" "$rec"
  require_hex_or_none "$targetWriteHex" "$targetWriteLen" "IW2 targetWrite" "$rec"
  require_decimal "$targetWriteAccepted" "IW2 targetWriteAccepted" "$rec"
  expect_eq "$targetWriteHex" "$(hex_of_string "$IW2_TARGET_PAYLOAD")" "IW2 targetWriteHex vs fixed payload" "$rec"
  expect_eq "$targetWriteLen" "$(printf '%s' "$IW2_TARGET_PAYLOAD" | wc -c | tr -d ' ')" "IW2 targetWriteLen vs fixed payload" "$rec"
  expect_eq "$targetWriteAccepted" "$targetWriteLen" "IW2 targetWriteAccepted vs targetWriteLen" "$rec"
  require_hex_or_none "$targetRecvHex" "$targetRecvLen" "IW2 peer targetRecv" "$peer"
  expect_eq "$targetRecvHex" "$targetWriteHex" "IW2 peer targetRecvHex vs targetWriteHex" "$rec"
  expect_eq "$targetRecvLen" "$targetWriteLen" "IW2 peer targetRecvLen vs targetWriteLen" "$rec"
  expect_eq "$targetClose" ok "IW2 targetCloseOutcome" "$rec"
  bool_word "$controlEof" "IW2 peer controlEof" "$peer"
  bool_word "$targetEof" "IW2 peer targetEof" "$peer"
  expect_eq "$controlEof" yes "IW2 peer controlEof" "$peer"
  expect_eq "$targetEof" yes "IW2 peer targetEof" "$peer"
  printf 'iowake-multicarrier-contract|IW2|ok\n'
}

check_iw3() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" IW3 "IW3 caller")"
  peer="$(peer_record "$PEER_FILE" IW3 "IW3 peer")"
  require_peer_shape "$peer" IW3 "IW3 peer" targetFd sentHex sentLen done
  require_done "$peer" "IW3 peer"
  check_record_shape "$rec" "IW3 record" ownerTid ownerParkBefore ownerUnparkBefore ownerPinnedBefore \
    targetSubmitTid waitReadySubmitUnparkDelta readSubmitUnparkDelta writeSubmitUnparkDelta \
    waitReadyResumeCount readResumeCount writeResumeCount readOutcome readHex \
    readLen closeOutcome done
  local ownerTid ownerPark ownerUnpark ownerPinned targetTid waitDelta readDelta writeDelta \
    waitCount readCount writeCount readOut readHex readLen closeOut targetFd sentHex sentLen
  bound_field ownerTid ownerTid "$rec" "IW3 record"
  bound_field ownerPark ownerParkBefore "$rec" "IW3 record"
  bound_field ownerUnpark ownerUnparkBefore "$rec" "IW3 record"
  bound_field ownerPinned ownerPinnedBefore "$rec" "IW3 record"
  bound_field targetTid targetSubmitTid "$rec" "IW3 record"
  bound_field waitDelta waitReadySubmitUnparkDelta "$rec" "IW3 record"
  bound_field readDelta readSubmitUnparkDelta "$rec" "IW3 record"
  bound_field writeDelta writeSubmitUnparkDelta "$rec" "IW3 record"
  bound_field waitCount waitReadyResumeCount "$rec" "IW3 record"
  bound_field readCount readResumeCount "$rec" "IW3 record"
  bound_field writeCount writeResumeCount "$rec" "IW3 record"
  bound_field readOut readOutcome "$rec" "IW3 record"
  bound_field readHex readHex "$rec" "IW3 record"
  bound_field readLen readLen "$rec" "IW3 record"
  bound_field closeOut closeOutcome "$rec" "IW3 record"
  targetFd="$(peer_field targetFd "$peer" "IW3 peer")"
  sentHex="$(peer_field sentHex "$peer" "IW3 peer")"
  sentLen="$(peer_field sentLen "$peer" "IW3 peer")"

  require_decimal "$ownerTid" "IW3 ownerTid" "$rec"
  require_decimal "$targetTid" "IW3 targetSubmitTid" "$rec"
  require_decimal "$targetFd" "IW3 peer targetFd" "$peer"
  expect_gt "$ownerPark" "$ownerUnpark" "IW3 ownerParkBefore > ownerUnparkBefore" "$rec"
  require_decimal "$ownerPinned" "IW3 ownerPinnedBefore" "$rec"
  expect_eq "$ownerPinned" 0 "IW3 ownerPinnedBefore" "$rec"
  expect_ne "$targetTid" "$ownerTid" "IW3 targetSubmitTid vs ownerTid" "$rec"
  require_decimal "$waitDelta" "IW3 waitReadySubmitUnparkDelta" "$rec"
  require_decimal "$readDelta" "IW3 readSubmitUnparkDelta" "$rec"
  require_decimal "$writeDelta" "IW3 writeSubmitUnparkDelta" "$rec"
  [ "$waitDelta" -gt 0 ] || then_failed "IW3 waitReadySubmitUnparkDelta is [$waitDelta], expected > 0 (record: [$rec])"
  [ "$readDelta" -gt 0 ] || then_failed "IW3 readSubmitUnparkDelta is [$readDelta], expected > 0 (record: [$rec])"
  [ "$writeDelta" -gt 0 ] || then_failed "IW3 writeSubmitUnparkDelta is [$writeDelta], expected > 0 (record: [$rec])"
  require_decimal "$waitCount" "IW3 waitReadyResumeCount" "$rec"
  require_decimal "$readCount" "IW3 readResumeCount" "$rec"
  require_decimal "$writeCount" "IW3 writeResumeCount" "$rec"
  expect_eq "$waitCount" 0 "IW3 waitReadyResumeCount" "$rec"
  expect_eq "$readCount" 0 "IW3 readResumeCount" "$rec"
  expect_eq "$writeCount" 0 "IW3 writeResumeCount" "$rec"
  outcome_word "$readOut" "IW3 readOutcome" "$rec"
  outcome_word "$closeOut" "IW3 closeOutcome" "$rec"
  expect_eq "$readOut" ok "IW3 readOutcome" "$rec"
  require_hex_or_none "$readHex" "$readLen" "IW3 read" "$rec"
  require_hex_or_none "$sentHex" "$sentLen" "IW3 peer sent" "$peer"
  expect_eq "$sentHex" "$(hex_of_string "$IW3_PAYLOAD")" "IW3 peer sentHex vs fixed payload" "$peer"
  expect_eq "$sentLen" "$(printf '%s' "$IW3_PAYLOAD" | wc -c | tr -d ' ')" "IW3 peer sentLen vs fixed payload" "$peer"
  expect_eq "$readHex" "$sentHex" "IW3 readHex vs peer sentHex" "$rec"
  expect_eq "$readLen" "$sentLen" "IW3 readLen vs peer sentLen" "$rec"
  expect_eq "$closeOut" ok "IW3 closeOutcome" "$rec"
  printf 'iowake-multicarrier-contract|IW3|ok\n'
}

# --- IW4 pure-text documentation and awaitability-row preservation pin ---------------------------

iw4_literals_for() {
  case "$1" in
  docs/design/06-io-and-timers.md)
    cat <<'EOF'
A source operation submitted from a carrier other than the owning loop's carrier wakes the owning carrier loop through the targeted owner wake — the native wheel wake plus the installed executor owner wake — so an owner parked on the executor condition variable applies the submission; this covers waitReady, read, write, close and CPS withdrawal/cancel submissions, while a same-owner submission adds no extra owner wake.
EOF
    ;;
  docs/decisions.md)
    cat <<'EOF'
Cross-carrier source submissions and CPS withdrawal/cancel submissions wake the owning carrier loop through the targeted owner wake (native wheel wake plus installed executor owner wake), while same-owner submissions add no extra wake; no public API or awaitability row changes.
EOF
    ;;
  docs/interface.md)
    cat <<'EOF'
A source operation submitted from a foreign carrier wakes the owning carrier loop through the targeted owner wake, so an owner parked on the executor condition variable applies the submission; same-owner submissions add no extra wake.
EOF
    ;;
  AGENTS.md)
    cat <<'EOF'
tests/iowake-multicarrier-contract.md
tests/iowake-multicarrier-contract.sh
tests/iowake-multicarrier-contract.lean
nix develop -c bash tests/iowake-multicarrier-contract.sh IW1` (also `IW2`, `IW3`, `IW4`, `PARSER`)
local socketpair peer/marker synchronization
no live clock/network/model is reached
the watchdog only bounds a hang
EOF
    ;;
  README.md)
    cat <<'EOF'
tests/iowake-multicarrier-contract.md
nix develop -c bash tests/iowake-multicarrier-contract.sh IW1
cross-carrier IoSource submissions and CPS withdrawal/cancel submissions wake the owning carrier loop through the targeted owner wake; same-owner submissions add no extra wake
EOF
    ;;
  *) return 1 ;;
  esac
}

iw4_rows() {
  cat <<'EOF'
| `LeanIn.Runtime.Io.IoSource.adopt` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.close` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.read` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.register` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.waitReady` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.write` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.readWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |
| `LeanIn.Runtime.Io.IoSource.waitReadyWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |
| `LeanIn.Runtime.Io.IoSource.writeWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |
| `LeanIn.Runtime.Io.IoSource.isClosed` | io | synchronous IO action; not machine-awaitable. |
| `LeanIn.Runtime.Io.IoSource.rawFd?` | io | synchronous IO action; not machine-awaitable. |
EOF
}

iw4_literal_present() {
  local file="$1" literal="$2" rc
  grep -Fq -- "$literal" "$file"
  rc=$?
  if [ "$rc" -gt 1 ]; then
    setup_error "IW4 grep failed while checking a literal in $file" "literal: $literal"
  fi
  return "$rc"
}

iw4_row_present() {
  local file="$1" row="$2" rc
  grep -Fxq -- "$row" "$file"
  rc=$?
  if [ "$rc" -gt 1 ]; then
    setup_error "IW4 grep failed while checking an exact row in $file" "row: $row"
  fi
  return "$rc"
}

iw4_row_matcher() {
  local file="$1" count rc row
  iw4_match_reason=""
  count="$(grep -Ec '^\| `LeanIn\.Runtime\.Io\.IoSource\.' "$file")"
  rc=$?
  if [ "$rc" -gt 1 ]; then
    setup_error "IW4 grep failed while counting IoSource rows in $file"
  fi
  if [ "$count" -ne 11 ]; then
    iw4_match_reason="expected 11 IoSource rows in $file, found $count"
    return 1
  fi
  while IFS= read -r row || [ -n "$row" ]; do
    [ -n "$row" ] || continue
    iw4_row_present "$file" "$row" ||
      {
        iw4_match_reason="missing exact row in $file: $row"
        return 1
      }
  done < <(iw4_rows)
  return 0
}

iw4_near_miss_literal_present() {
  local file="$1" literal="$2"
  local altered="${literal/targeted owner wake/targeted owner wakes}"
  [ "$altered" != "$literal" ] || altered="${literal}."
  grep -Fq -- "$altered" "$file"
  return $?
}

iw4_mutant_replace() {
  local src="$1" old="$2" new="$3" out="$4"
  awk -v old="$old" -v new="$new" '{
    out = ""
    while ((p = index($0, old)) > 0) {
      out = out substr($0, 1, p - 1) new
      $0 = substr($0, p + length(old))
    }
    print out $0
  }' "$src" > "$out" ||
    setup_error "IW4 failed detector self-control: could not create a literal mutant copy"
}

iw4_source_helper_present() {
  local file="$1" rc
  grep -Eq '^(private )?def wakeSourceOwnerIfForeign([ (:]|$)' "$file"
  rc=$?
  if [ "$rc" -gt 1 ]; then
    setup_error "IW4 grep failed while checking the wakeSourceOwnerIfForeign helper in $file"
  fi
  return "$rc"
}

iw4_source_call_lines() {
  local file="$1" name="$2"
  awk -v name="$name" '
    BEGIN { inblk = 0 }
    !inblk && $0 ~ ("^def IoSource\\." name "([ (:]|$)") { inblk = 1; next }
    inblk && $0 ~ "^(/--|def |private def |end |@\\[)" { exit }
    inblk && index($0, "wakeSourceOwnerIfForeign") > 0 { print NR }
  ' "$file"
}

iw4_source_matcher() {
  local file="$1" name min lines count spec
  iw4_source_reason=""
  if ! iw4_source_helper_present "$file"; then
    iw4_source_reason="missing helper definition wakeSourceOwnerIfForeign in $file"
    return 1
  fi
  for spec in waitReady:1 read:1 write:1 close:1 waitReadyWithdrawable:2 readWithdrawable:2 writeWithdrawable:2; do
    name="${spec%:*}"
    min="${spec#*:}"
    lines="$(iw4_source_call_lines "$file" "$name")" ||
      setup_error "IW4 source call-line scan failed for $name in $file"
    count=0
    if [ -n "$lines" ]; then
      count="$(printf '%s\n' "$lines" | grep -c .)"
    fi
    if [ "$count" -lt "$min" ]; then
      iw4_source_reason="$name has $count wakeSourceOwnerIfForeign call line(s) in $file, expected at least $min"
      return 1
    fi
  done
  return 0
}

iw4_source_delete_line() {
  local src="$1" line="$2" out="$3"
  awk -v n="$line" 'NR != n { print }' "$src" > "$out" ||
    setup_error "IW4 failed detector self-control: could not delete source line $line for a mutant copy"
  [ -s "$out" ] || setup_error "IW4 failed detector self-control: source mutant copy is empty"
}

iw4_source_self_control() {
  local syn="$tmp/iw4-source-synthetic.lean"
  local mutant="$tmp/iw4-source-mutant.lean"
  cat > "$syn" <<'LEAN'
private def wakeSourceOwnerIfForeign (ctx : UInt64) : IO Unit := do
  pure ()

def IoSource.waitReady (s : IoSource) : Task.EAsync IO.Error IoReady :=
  wakeSourceOwnerIfForeign 0

def IoSource.read (s : IoSource) : Task.EAsync IO.Error (Option ByteArray) :=
  wakeSourceOwnerIfForeign 0

def IoSource.write (s : IoSource) : Task.EAsync IO.Error Nat :=
  wakeSourceOwnerIfForeign 0

def IoSource.close (s : IoSource) : Task.EAsync IO.Error Unit :=
  wakeSourceOwnerIfForeign 0

def IoSource.waitReadyWithdrawable (s : IoSource) : IO (IO Unit) :=
  wakeSourceOwnerIfForeign 0
  pure (do
    wakeSourceOwnerIfForeign 0)

def IoSource.readWithdrawable (s : IoSource) : IO (IO Unit) :=
  wakeSourceOwnerIfForeign 0
  pure (do
    wakeSourceOwnerIfForeign 0)

def IoSource.writeWithdrawable (s : IoSource) : IO (IO Unit) :=
  wakeSourceOwnerIfForeign 0
  pure (do
    wakeSourceOwnerIfForeign 0)
LEAN
  iw4_source_matcher "$syn" ||
    setup_error "IW4 failed detector self-control: synthetic affirmative source was rejected: $iw4_source_reason"

  local spec name min lines line
  for spec in waitReady:1 read:1 write:1 close:1 waitReadyWithdrawable:2 readWithdrawable:2 writeWithdrawable:2; do
    name="${spec%:*}"
    min="${spec#*:}"
    lines="$(iw4_source_call_lines "$syn" "$name")" ||
      setup_error "IW4 source call-line scan failed for $name in $syn"
    [ -n "$lines" ] ||
      setup_error "IW4 failed detector self-control: synthetic source has no call line in $name"
    local count
    count="$(printf '%s\n' "$lines" | grep -c .)"
    [ "$count" -ge "$min" ] ||
      setup_error "IW4 failed detector self-control: synthetic source has $count call line(s) in $name, expected $min"
    for line in $lines; do
      iw4_source_delete_line "$syn" "$line" "$mutant"
      if iw4_source_matcher "$mutant"; then
        setup_error "IW4 failed detector self-control: mutant removing $name call line $line was accepted"
      fi
    done
  done

  grep -v '^private def wakeSourceOwnerIfForeign' "$syn" > "$mutant" ||
    setup_error "IW4 failed detector self-control: could not remove the synthetic helper definition"
  if iw4_source_matcher "$mutant"; then
    setup_error "IW4 failed detector self-control: mutant missing the helper definition was accepted"
  fi
}

iw4_source_actual_controls() {
  local src="LeanIn/Runtime/Io.lean"
  [ -f "$src" ] || setup_error "IW4 source file is absent: $src"
  local spec name lines line mutant="$tmp/iw4-actual-source-mutant.lean"
  for spec in waitReady:1 read:1 write:1 close:1 waitReadyWithdrawable:2 readWithdrawable:2 writeWithdrawable:2; do
    name="${spec%:*}"
    lines="$(iw4_source_call_lines "$src" "$name")" ||
      setup_error "IW4 source call-line scan failed for $name in $src"
    [ -n "$lines" ] ||
      then_failed "IW4 structural coverage pin failed" "no wakeSourceOwnerIfForeign call line in IoSource.$name in $src"
    for line in $lines; do
      iw4_source_delete_line "$src" "$line" "$mutant"
      if iw4_source_matcher "$mutant"; then
        setup_error "IW4 failed detector self-control: actual-source mutant removing $name call line $line was accepted"
      fi
    done
  done
  grep -v '^private def wakeSourceOwnerIfForeign' "$src" > "$mutant" ||
    setup_error "IW4 failed detector self-control: could not remove the helper definition from an actual-source mutant"
  if iw4_source_matcher "$mutant"; then
    setup_error "IW4 failed detector self-control: actual-source mutant missing wakeSourceOwnerIfForeign was accepted"
  fi
}

iw4_self_control() {
  local files=(docs/design/06-io-and-timers.md docs/decisions.md docs/interface.md AGENTS.md README.md)
  local syn="$tmp/iw4-synthetic.md"
  : > "$syn"
  local file literal mutant
  for file in "${files[@]}"; do
    while IFS= read -r literal || [ -n "$literal" ]; do
      [ -n "$literal" ] || continue
      printf '%s\n' "$literal" >> "$syn"
    done < <(iw4_literals_for "$file")
  done
  for file in "${files[@]}"; do
    while IFS= read -r literal || [ -n "$literal" ]; do
      [ -n "$literal" ] || continue
      iw4_literal_present "$syn" "$literal" ||
        setup_error "IW4 failed detector self-control: synthetic affirmative literal was not found" "literal: $literal"
      mutant="$tmp/iw4-literal-mutant.md"
      iw4_mutant_replace "$syn" "$literal" "IW4-MUTANT" "$mutant"
      if iw4_literal_present "$mutant" "$literal"; then
        setup_error "IW4 failed detector self-control: mutated literal was accepted" "literal: $literal"
      fi
      if iw4_near_miss_literal_present "$syn" "$literal"; then
        setup_error "IW4 failed detector self-control: near-miss literal check found a false match" "literal: $literal"
      fi
    done < <(iw4_literals_for "$file")
  done

  local rows="$tmp/iw4-rows-synthetic.md"
  iw4_rows > "$rows"
  iw4_row_matcher "$rows" ||
    setup_error "IW4 failed detector self-control: synthetic 11-row table was rejected: $iw4_match_reason"

  local row_mutant="$tmp/iw4-rows-mutant.md"
  sed 's/^| `LeanIn\.Runtime\.Io\.IoSource\.readWithdrawable` | cps-only |/| `LeanIn.Runtime.Io.IoSource.readWithdrawable` | machine-op |/' \
    "$rows" > "$row_mutant" ||
    setup_error "IW4 failed detector self-control: could not create the mutated row copy"
  if iw4_row_matcher "$row_mutant"; then
    setup_error "IW4 failed detector self-control: class-mutated row was accepted"
  fi
  grep -vF -- '| `LeanIn.Runtime.Io.IoSource.adopt` | machine-op |' "$rows" > "$row_mutant" ||
    setup_error "IW4 failed detector self-control: could not remove a row for the mutant copy"
  if iw4_row_matcher "$row_mutant"; then
    setup_error "IW4 failed detector self-control: table with a removed row was accepted"
  fi
  cp "$rows" "$row_mutant" ||
    setup_error "IW4 failed detector self-control: could not copy the row table for the mutant copy"
  grep -F -- '| `LeanIn.Runtime.Io.IoSource.adopt` | machine-op |' "$rows" >> "$row_mutant" ||
    setup_error "IW4 failed detector self-control: could not append a row for the mutant copy"
  if iw4_row_matcher "$row_mutant"; then
    setup_error "IW4 failed detector self-control: table with an extra row was accepted"
  fi
  iw4_source_self_control
}

check_iw4() {
  local files=(docs/design/06-io-and-timers.md docs/decisions.md docs/interface.md AGENTS.md README.md)
  local file literal rc
  for file in "${files[@]}"; do
    [ -f "$file" ] || setup_error "IW4 required documentation file is absent: $file"
  done

  iw4_self_control

  for file in "${files[@]}"; do
    while IFS= read -r literal || [ -n "$literal" ]; do
      [ -n "$literal" ] || continue
      grep -Fq -- "$literal" "$file"
      rc=$?
      if [ "$rc" -eq 1 ]; then
        then_failed "IW4 required documentation literal is missing" "file: $file" "literal: $literal"
      elif [ "$rc" -gt 1 ]; then
        setup_error "IW4 grep failed while reading $file" "literal: $literal"
      fi
    done < <(iw4_literals_for "$file")
  done

  iw4_row_matcher docs/interface.md ||
    then_failed "IW4 IoSource awaitability rows did not match" "$iw4_match_reason"

  local mutant
  for file in "${files[@]}"; do
    while IFS= read -r literal || [ -n "$literal" ]; do
      [ -n "$literal" ] || continue
      mutant="$tmp/iw4-actual-mutant.md"
      iw4_mutant_replace "$file" "$literal" "IW4-MUTANT" "$mutant"
      if iw4_literal_present "$mutant" "$literal"; then
        setup_error "IW4 failed detector self-control: mutant copy of $file still carried the literal" "literal: $literal"
      fi
    done < <(iw4_literals_for "$file")
  done

  local row_mutant="$tmp/iw4-actual-rows-mutant.md"
  sed 's/^| `LeanIn\.Runtime\.Io\.IoSource\.readWithdrawable` | cps-only |/| `LeanIn.Runtime.Io.IoSource.readWithdrawable` | machine-op |/' \
    docs/interface.md > "$row_mutant" ||
    setup_error "IW4 failed detector self-control: could not create the mutated interface row copy"
  if iw4_row_matcher "$row_mutant"; then
    setup_error "IW4 failed detector self-control: class-mutated interface row was accepted"
  fi
  grep -vF -- '| `LeanIn.Runtime.Io.IoSource.adopt` | machine-op |' docs/interface.md > "$row_mutant" ||
    setup_error "IW4 failed detector self-control: could not remove an interface row for the mutant copy"
  if iw4_row_matcher "$row_mutant"; then
    setup_error "IW4 failed detector self-control: interface table with a removed row was accepted"
  fi
  cp docs/interface.md "$row_mutant" ||
    setup_error "IW4 failed detector self-control: could not copy interface.md for the mutant copy"
  grep -F -- '| `LeanIn.Runtime.Io.IoSource.adopt` | machine-op |' docs/interface.md >> "$row_mutant" ||
    setup_error "IW4 failed detector self-control: could not append an interface row for the mutant copy"
  if iw4_row_matcher "$row_mutant"; then
    setup_error "IW4 failed detector self-control: interface table with an extra row was accepted"
  fi

  iw4_source_matcher LeanIn/Runtime/Io.lean ||
    then_failed "IW4 structural coverage pin failed: $iw4_source_reason"
  iw4_source_actual_controls

  printf 'iowake-multicarrier-contract|IW4|ok\n'
}

# --- dispatch ------------------------------------------------------------------------------------

if [ "$scenario" = "PARSER" ]; then
  printf 'iowake-multicarrier-contract|PARSER|ok\n'
  exit 0
fi

if [ "$scenario" = "IW4" ]; then
  check_iw4
  exit 0
fi

require_python
write_peer_script
build_driver

case "$scenario" in
IW1)
  run_peer_scenario IW1
  check_iw1
  ;;
IW2)
  run_peer_scenario IW2
  check_iw2
  ;;
IW3)
  run_peer_scenario IW3
  check_iw3
  ;;
esac

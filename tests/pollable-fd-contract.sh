#!/usr/bin/env bash
#
# Behaviour contract for generic pollable descriptor sources (IoSource). See tests/pollable-fd-contract.md.
#
# Usage (one scenario per invocation, from the repository root):
#
#   nix develop -c bash tests/pollable-fd-contract.sh PF1
#   ...
#   nix develop -c bash tests/pollable-fd-contract.sh PF8
#   nix develop -c bash tests/pollable-fd-contract.sh PF9
#   nix develop -c bash tests/pollable-fd-contract.sh PF10
#   nix develop -c bash tests/pollable-fd-contract.sh PARSER
#   nix develop -c bash tests/pollable-fd-contract.sh BASE
#
# PF1-PF8 compile the checked-in public-API Lean caller from tests/pollable-fd-contract.lean, link it
# against the filtered controls response and run one scenario with a same-process Python peer. PF9 and PF10
# are pure-text documentation and source-tree pins over the checked-in files, dispatched before any build or
# Python peer setup. PARSER runs the record parser self-control only. BASE extracts the nominated base
# revision into a temporary isolated archive, runs the absence and detector-validity searches and compile
# probes, and exits 3 when the intended public boundary is confirmed absent at that base.
#
# Exit statuses:
#   0   every named field and relation holds (PF1-PF8), PF9/PF10 pins hold, or PARSER self-control holds
#   1   the scenario's own Then failed, a PF9/PF10 required row or literal is missing or a forbidden token
#       is present, or BASE found the intended boundary present
#   2   setup only (build, compile, link, peer staging, malformed peer/record, missing python3, watchdog,
#       or a failed PF9/PF10 detector self-control)
#   3   BASE confirmed the intended public boundary absent at the nominated revision
#   124 the subject outlived its bounded invocation (watchdog expiry)
#   137 the subject was terminated by SIGKILL
set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'pollable-fd-contract: SETUP ERROR: cannot locate repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'pollable-fd-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly BASE_REVISION="9899c1dafeb0922b309d3002abf99a5c6b93c1ef"
readonly WATCHDOG="${LEANIN_POLLABLEFD_WATCHDOG:-180}"
readonly BUILD_WATCHDOG="${LEANIN_POLLABLEFD_BUILD_WATCHDOG:-1800}"
readonly scenario="${1:-}"

readonly IO_SOURCE_CLOSED_MESSAGE="IoSource: the source is closed"
readonly IO_SOURCE_BUSY_MESSAGE="IoSource: an operation is already outstanding"
readonly IO_SOURCE_CLOSED_BEFORE_MESSAGE="IoSource: the source was closed before the operation completed"
readonly INVALID_ADOPT_MESSAGE="IoSource.adopt: invalid file descriptor"
readonly INVALID_REGISTER_MESSAGE="IoSource.register: invalid file descriptor"
readonly WAIT_INTEREST_MESSAGE="IoSource.waitReady: at least one of readable or writable must be true"
readonly READ_SIZE_MESSAGE="IoSource.read: size must be between 1 and 4194304"
readonly LOOP_GONE_MESSAGE="Io: the connection's carrier loop is no longer registered"

case "$scenario" in
PF1 | PF2 | PF3 | PF4 | PF5 | PF6 | PF7 | PF8 | PF9 | PF10 | PARSER | BASE) ;;
*)
  printf 'pollable-fd-contract: SETUP ERROR: usage: %s PF1|PF2|PF3|PF4|PF5|PF6|PF7|PF8|PF9|PF10|PARSER|BASE\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf 'pollable-fd-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'pollable-fd-contract: %s THEN FAILED: %s\n' "$scenario" "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

watchdog_expired() {
  printf 'pollable-fd-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss\n' "$scenario" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() {
  printf 'pollable-fd-contract: TERMINATED: %s: the subject was terminated by SIGKILL\n' "$scenario" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

bounded() { timeout "$WATCHDOG" "$@"; }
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
      "record:pollablefd|case=$id|"*) matches+=("$line") ;;
      esac
    done < "$file"
  fi
  [ "${#matches[@]}" -eq 1 ] ||
    then_failed "$what did not produce exactly one record:pollablefd|case=$id| line (found ${#matches[@]})" \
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
  "PFPEER|case=$id|"*) : ;;
  *) setup_error "$what: the peer record does not start PFPEER|case=$id|" "content: [${lines[0]}]" ;;
  esac
  printf '%s' "${lines[0]}"
}

peer_record_is() {
  local rec="$1" id="$2" what="$3"
  shift 3
  local -a want=("$@")
  case "$rec" in
  "PFPEER|case=$id|"*) : ;;
  *) return 1 ;;
  esac
  local tail="${rec#"PFPEER|case=$id|"}"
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

require_hex_len() {
  local hex="$1" len="$2" what="$3" rec="$4"
  require_decimal "$len" "$what length" "$rec"
  hex_valid "$hex" "$len" ||
    then_failed "$what [$hex] is not lower-case even-length hex of length $len (record: [$rec])"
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

require_hex_value() {
  local hex="$1" len="$2" what="$3" rec="$4"
  hex_valid "$hex" "$len" ||
    then_failed "$what [$hex] is not lower-case even-length hex of length $len (record: [$rec])"
}

hex_of_string() {
  printf '%s' "$1" | od -An -tx1 | tr -d ' \n'
}

string_len() {
  printf '%s' "$1" | wc -c | tr -d ' '
}

expect_eq() {
  local actual="$1" expected="$2" what="$3" rec="$4"
  [ "$actual" = "$expected" ] ||
    then_failed "$what is [$actual], expected [$expected] (record: [$rec])"
}

expect_contains() {
  local actual="$1" needle="$2" what="$3" rec="$4"
  case "$actual" in
  *"$needle"*) : ;;
  *) then_failed "$what [$actual] does not contain [$needle] (record: [$rec])" ;;
  esac
}

expect_not_contains() {
  local actual="$1" needle="$2" what="$3" rec="$4"
  case "$actual" in
  *"$needle"*) then_failed "$what [$actual] unexpectedly contains [$needle] (record: [$rec])" ;;
  *) : ;;
  esac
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

case_word() {
  local value="$1" what="$2" rec="$3"
  shift 3
  local allowed
  for allowed in "$@"; do
    [ "$value" = "$allowed" ] && return 0
  done
  then_failed "$what [$value] is not one of the declared words (record: [$rec])"
}

check_record_shape() {
  local rec="$1" what="$2"
  shift 2
  record_is "$(fields_of "$rec")" "$@" ||
    then_failed "$what: the record does not have exactly the declared fields in order (record: [$rec])"
  require_done "$rec" "$what"
}

self_control() {
  local canon='record:pollablefd|case=PF1|fd=7|rawFd=7|done=1'
  local fields
  fields="$(fields_of "$canon")"
  record_is "$fields" fd rawFd done ||
    setup_error "self-control: record parser rejected the canonical declared shape"
  record_is "fd=7|done=1" fd rawFd done &&
    setup_error "self-control: record parser accepted a missing field"
  record_is "fd=7|fd=7|rawFd=7|done=1" fd rawFd done &&
    setup_error "self-control: record parser accepted a duplicated field"
  record_is "fd=|rawFd=7|done=1" fd rawFd done &&
    setup_error "self-control: record parser accepted an empty value"
  record_is "fd=7|rawFd=7|extra=1|done=1" fd rawFd done &&
    setup_error "self-control: record parser accepted an extra field"
  record_is "rawFd=7|fd=7|done=1" fd rawFd done &&
    setup_error "self-control: record parser accepted a reordered field"
  require_hex_or_none 6162 2 "self-control" "$canon" ||
    setup_error "self-control: hex check rejected lowercase hex"
  hex_or_none_valid none 0 || setup_error "self-control: hex check rejected none/0"
  hex_or_none_valid none 1 && setup_error "self-control: hex check accepted none with nonzero length"
  hex_valid 6162 3 && setup_error "self-control: hex check accepted wrong length"
  hex_valid 616 2 && setup_error "self-control: hex check accepted odd-length hex"
  hex_valid 61A2 2 && setup_error "self-control: hex check accepted uppercase hex"
  hex_valid 61zz 2 && setup_error "self-control: hex check accepted non-hex"
  local v
  for v in ok error:userError error:other none; do
    outcome_word_valid "$v" || setup_error "self-control: outcome detector rejected $v"
  done
  outcome_word_valid bogus && setup_error "self-control: outcome detector accepted a bogus token"
  bool_word_valid yes || setup_error "self-control: bool detector rejected yes"
  bool_word_valid no || setup_error "self-control: bool detector rejected no"
  bool_word_valid maybe && setup_error "self-control: bool detector accepted maybe"
  [ "$(hex_of_string 'AB')" = "4142" ] || setup_error "self-control: hex_of_string failed"
  [ "$(string_len 'AB')" = 2 ] || setup_error "self-control: string_len failed"
}

self_control

# --- build and link the standalone caller --------------------------------------------------------

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" atomic_obj netuv_lib loader name obj
  bounded_build lake build controls LeanIn.Runtime.Io:o >"$tmp/build.log" 2>&1 ||
    setup_error "the controls target or Io object did not build" "$(tail -n 40 "$tmp/build.log")"
  [ -f "$rsp" ] || setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" > "$link" ||
    setup_error "could not read the link response file: $rsp"
  local runtime_obj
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
    < tests/pollable-fd-contract.lean >"$tmp/lean.log" 2>&1 ||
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
import fcntl
import os
import select
import signal
import socket
import subprocess
import sys
import tempfile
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


def add_field(key, value):
    peer_fields.append((key, str(value)))


def rec_hex(data):
    return data.hex() if data else "none"


def write_peer_record():
    line = "PFPEER|case=" + case + "|" + "|".join(f"{k}={v}" for k, v in peer_fields) + "|done=1\n"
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


def marker_exists(name):
    return os.path.exists(marker_path(name))


def read_exact(sock, count):
    data = bytearray()
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            break
        data.extend(chunk)
    return bytes(data)


def observe_eof(sock, wait_seconds=5.0):
    ready, _, _ = select.select([sock], [], [], wait_seconds)
    if not ready:
        return "no"
    data = sock.recv(16)
    return "yes" if data == b"" else "no"


def close_quiet(obj):
    try:
        if isinstance(obj, int):
            os.close(obj)
        else:
            obj.close()
    except Exception:
        pass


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

    if case == "PF1":
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        resources.extend([a, b])
        pass_fd = a.fileno()
        pass_fds = [pass_fd]
        fd_args = [str(pass_fd)]
        close_after_spawn = [a]
    elif case == "PF2":
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        tf = tempfile.TemporaryFile(dir=workdir)
        resources.extend([a, b, tf])
        sock_fd = a.fileno()
        file_fd = tf.fileno()
        pass_fds = [sock_fd, file_fd]
        fd_args = [str(sock_fd), str(file_fd)]
        close_after_spawn = [a]
    elif case == "PF3":
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        resources.extend([a, b])
        pass_fd = a.fileno()
        pass_fds = [pass_fd]
        fd_args = [str(pass_fd)]
        close_after_spawn = [a]
    elif case == "PF4":
        a1, b1 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        a2, b2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        resources.extend([a1, b1, a2, b2])
        fd1 = a1.fileno()
        fd2 = a2.fileno()
        pass_fds = [fd1, fd2]
        fd_args = [str(fd1), str(fd2)]
        close_after_spawn = [a1, a2]
    elif case == "PF5":
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        resources.extend([a, b])
        pass_fd = a.fileno()
        pass_fds = [pass_fd]
        fd_args = [str(pass_fd)]
        close_after_spawn = [a]
    elif case == "PF6":
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        resources.extend([a, b])
        pass_fd = a.fileno()
        pass_fds = [pass_fd]
        fd_args = [str(pass_fd)]
        close_after_spawn = [a]
    elif case == "PF7":
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        resources.extend([a, b])
        pass_fd = a.fileno()
        pass_fds = [pass_fd]
        fd_args = [str(pass_fd)]
        close_after_spawn = [a]
    elif case == "PF8":
        a1, b1 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        a2, b2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        tf = tempfile.TemporaryFile(dir=workdir)
        resources.extend([a1, b1, a2, b2, tf])
        own_fd = fcntl.fcntl(a1.fileno(), fcntl.F_DUPFD, 50)
        borrow_fd = fcntl.fcntl(a2.fileno(), fcntl.F_DUPFD, 50)
        file_fd = fcntl.fcntl(tf.fileno(), fcntl.F_DUPFD, 50)
        resources.extend([own_fd, borrow_fd, file_fd])
        close_quiet(a1)
        close_quiet(a2)
        pass_fds = [own_fd, borrow_fd, file_fd]
        fd_args = [str(own_fd), str(borrow_fd), str(file_fd)]
        close_after_spawn = [own_fd, borrow_fd, file_fd]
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

    if case == "PF1":
        wait_marker("pf1_closed")
        eof = observe_eof(b)
        add_field("passFd", pass_fd)
        add_field("eof", eof)
    elif case == "PF2":
        wait_marker("pf2_write")
        payload = b"pf2-data"
        b.sendall(payload)
        add_field("passFd", sock_fd)
        add_field("fileFd", file_fd)
        add_field("sentHex", rec_hex(payload))
        add_field("sentLen", len(payload))
    elif case == "PF3":
        sent1 = b"A"
        sent2 = b"B"
        sent3 = b"C"
        sent_all = sent1 + sent2 + sent3
        wait_marker("pf3_arm1")
        b.sendall(sent1)
        wait_marker("pf3_arm2")
        early2 = "yes" if marker_exists("pf3_ready2") else "no"
        b.sendall(sent2)
        wait_marker("pf3_ready2")
        wait_marker("pf3_fresh_arm")
        early3 = "yes" if marker_exists("pf3_ready3") else "no"
        b.sendall(sent3)
        wait_marker("pf3_ready3")
        add_field("passFd", pass_fd)
        add_field("sent1Hex", rec_hex(sent1))
        add_field("sent2Hex", rec_hex(sent2))
        add_field("sent3Hex", rec_hex(sent3))
        add_field("sentAllHex", rec_hex(sent_all))
        add_field("sentLen", len(sent_all))
        add_field("earlyDoneArm2", early2)
        add_field("earlyDoneFresh", early3)
    elif case == "PF4":
        first = b"D"
        late = b"L"
        wait_marker("pf4_arm1")
        b1.sendall(first)
        wait_marker("pf4_late_arm")
        b2.sendall(late)
        add_field("passFd1", fd1)
        add_field("passFd2", fd2)
        add_field("sent1Hex", rec_hex(first))
        add_field("sent2Hex", rec_hex(late))
    elif case == "PF5":
        wait_marker("pf5_short_arm")
        short_b = b"abc"
        b.sendall(short_b)
        wait_marker("pf5_four_arm")
        four_b = b"WXYZ"
        b.sendall(four_b)
        wait_marker("pf5_two_arm")
        two_b = b"Hi"
        b.sendall(two_b)
        wait_marker("pf5_eof")
        close_quiet(b)
        add_field("passFd", pass_fd)
        add_field("sentShortHex", rec_hex(short_b))
        add_field("sentShortLen", len(short_b))
        add_field("sentFourHex", rec_hex(four_b))
        add_field("sentFourLen", len(four_b))
        add_field("sentTwoHex", rec_hex(two_b))
        add_field("sentTwoLen", len(two_b))
    elif case == "PF6":
        payload1 = b"write-payload-0123456789"
        wait_marker("pf6_written")
        recv1 = read_exact(b, len(payload1))
        wait_marker("pf6_zero_written")
        sentinel = b"Z"
        b.sendall(sentinel)
        payload2 = b"wd-payload-abcdef"
        wait_marker("pf6_wd_done")
        recv2 = read_exact(b, len(payload2))
        wait_marker("pf6_epipe_arm")
        close_quiet(b)
        add_field("passFd", pass_fd)
        add_field("recv1Hex", rec_hex(recv1))
        add_field("recv1Len", len(recv1))
        add_field("sentinelHex", rec_hex(sentinel))
        add_field("sentinelLen", len(sentinel))
        add_field("recv2Hex", rec_hex(recv2))
        add_field("recv2Len", len(recv2))
    elif case == "PF7":
        add_field("passFd", pass_fd)
    elif case == "PF8":
        wait_marker("pf8_own_arm")
        own_req = b"OWNIN"
        b1.sendall(own_req)
        wait_marker("pf8_own_written")
        own_reply = read_exact(b1, len(b"OWNREPLY"))
        wait_marker("pf8_borrow_arm")
        bor_req = b"BORIN"
        b2.sendall(bor_req)
        wait_marker("pf8_borrow_written")
        bor_reply = read_exact(b2, len(b"BORREPLY"))
        wait_marker("pf8_teardown")
        owned_eof = observe_eof(b1)
        wait_marker("pf8_reregistered")
        close_quiet(b2)
        add_field("passFdOwn", own_fd)
        add_field("passFdBorrow", borrow_fd)
        add_field("passFdFile", file_fd)
        add_field("ownReqHex", rec_hex(own_req))
        add_field("ownReqLen", len(own_req))
        add_field("ownRecvHex", rec_hex(own_reply))
        add_field("ownRecvLen", len(own_reply))
        add_field("borrowReqHex", rec_hex(bor_req))
        add_field("borrowReqLen", len(bor_req))
        add_field("borrowRecvHex", rec_hex(bor_reply))
        add_field("borrowRecvLen", len(bor_reply))
        add_field("ownedEof", owned_eof)

    rc = child.wait()
    if rc != 0:
        try:
            err_text = open(subject_err_path, "r", errors="replace").read()
        except Exception:
            err_text = ""
        sys.stderr.write(err_text)
        sys.exit(2 if rc == 2 else 1)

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

check_pf1() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" PF1 "PF1 caller")"
  peer="$(peer_record "$PEER_FILE" PF1 "PF1 peer")"
  require_peer_shape "$peer" PF1 "PF1 peer" passFd eof done
  check_record_shape "$rec" "PF1 record" fd rawFd adoptOutcome adoptMessage closedRawFd isClosed \
    concurrentClose1 concurrentClose2 secondClose readoptOutcome readoptMessage badFdOutcome badFdMessage done
  local fd rawFd adoptOutcome admitMsg closedRawFd isClosed c1 c2 second readoptOutcome readoptMsg badOutcome badMsg pFd eof
  bound_field fd fd "$rec" "PF1 record"
  bound_field rawFd rawFd "$rec" "PF1 record"
  bound_field adoptOutcome adoptOutcome "$rec" "PF1 record"
  bound_field admitMsg adoptMessage "$rec" "PF1 record"
  bound_field closedRawFd closedRawFd "$rec" "PF1 record"
  bound_field isClosed isClosed "$rec" "PF1 record"
  bound_field c1 concurrentClose1 "$rec" "PF1 record"
  bound_field c2 concurrentClose2 "$rec" "PF1 record"
  bound_field second secondClose "$rec" "PF1 record"
  bound_field readoptOutcome readoptOutcome "$rec" "PF1 record"
  bound_field readoptMsg readoptMessage "$rec" "PF1 record"
  bound_field badOutcome badFdOutcome "$rec" "PF1 record"
  bound_field badMsg badFdMessage "$rec" "PF1 record"
  pFd="$(peer_field passFd "$peer" "PF1 peer")"
  eof="$(peer_field eof "$peer" "PF1 peer")"
  require_decimal "$fd" "PF1 fd" "$rec"
  require_decimal "$rawFd" "PF1 rawFd" "$rec"
  expect_eq "$fd" "$pFd" "PF1 fd vs peer passFd" "$rec"
  expect_eq "$rawFd" "$fd" "PF1 rawFd vs fd" "$rec"
  outcome_word "$adoptOutcome" "PF1 adoptOutcome" "$rec"
  expect_eq "$adoptOutcome" ok "PF1 adoptOutcome" "$rec"
  expect_eq "$admitMsg" none "PF1 adoptMessage" "$rec"
  expect_eq "$closedRawFd" none "PF1 closedRawFd" "$rec"
  bool_word "$isClosed" "PF1 isClosed" "$rec"
  expect_eq "$isClosed" yes "PF1 isClosed" "$rec"
  outcome_word "$c1" "PF1 concurrentClose1" "$rec"
  outcome_word "$c2" "PF1 concurrentClose2" "$rec"
  outcome_word "$second" "PF1 secondClose" "$rec"
  expect_eq "$c1" ok "PF1 concurrentClose1" "$rec"
  expect_eq "$c2" ok "PF1 concurrentClose2" "$rec"
  expect_eq "$second" ok "PF1 secondClose" "$rec"
  outcome_word "$readoptOutcome" "PF1 readoptOutcome" "$rec"
  expect_eq "$readoptOutcome" error:userError "PF1 readoptOutcome" "$rec"
  expect_contains "$readoptMsg" "EBADF" "PF1 readoptMessage" "$rec"
  outcome_word "$badOutcome" "PF1 badFdOutcome" "$rec"
  expect_eq "$badOutcome" error:userError "PF1 badFdOutcome" "$rec"
  expect_contains "$badMsg" "EBADF" "PF1 badFdMessage" "$rec"
  bool_word "$eof" "PF1 peer eof" "$peer"
  expect_eq "$eof" yes "PF1 peer eof" "$peer"
  printf 'pollable-fd-contract|PF1|ok\n'
}

check_pf2() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" PF2 "PF2 caller")"
  peer="$(peer_record "$PEER_FILE" PF2 "PF2 peer")"
  require_peer_shape "$peer" PF2 "PF2 peer" passFd fileFd sentHex sentLen done
  check_record_shape "$rec" "PF2 record" fd fileFd register1Outcome register1RawFd close1Outcome \
    closedRawFd reregisterOutcome reregisterRawFd armedPendingOutcome armedPendingMessage armedCloseOutcome \
    adoptInvalidOutcome adoptInvalidMessage registerInvalidOutcome registerInvalidMessage adoptHugeOutcome \
    adoptHugeMessage registerHugeOutcome registerHugeMessage registerFileOutcome registerFileMessage \
    registerFileAgainOutcome registerFileAgainMessage adoptFileOutcome adoptFileMessage readoptFileOutcome \
    readoptFileMessage readBackHex readBackLen close3Outcome done
  local fd fileFd reg1 raw1 close1 closedRaw reg2 raw2 armedOut armedMsg armedClose
  local invA invAM invR invRM hugeA hugeAM hugeR hugeRM fileReg fileRegM fileReg2 fileReg2M fileAd fileAdM fileReadopt fileReadoptM
  local backHex backLen close3 pFd pFile sentHex sentLen
  bound_field fd fd "$rec" "PF2 record"
  bound_field fileFd fileFd "$rec" "PF2 record"
  bound_field reg1 register1Outcome "$rec" "PF2 record"
  bound_field raw1 register1RawFd "$rec" "PF2 record"
  bound_field close1 close1Outcome "$rec" "PF2 record"
  bound_field closedRaw closedRawFd "$rec" "PF2 record"
  bound_field reg2 reregisterOutcome "$rec" "PF2 record"
  bound_field raw2 reregisterRawFd "$rec" "PF2 record"
  bound_field armedOut armedPendingOutcome "$rec" "PF2 record"
  bound_field armedMsg armedPendingMessage "$rec" "PF2 record"
  bound_field armedClose armedCloseOutcome "$rec" "PF2 record"
  bound_field invA adoptInvalidOutcome "$rec" "PF2 record"
  bound_field invAM adoptInvalidMessage "$rec" "PF2 record"
  bound_field invR registerInvalidOutcome "$rec" "PF2 record"
  bound_field invRM registerInvalidMessage "$rec" "PF2 record"
  bound_field hugeA adoptHugeOutcome "$rec" "PF2 record"
  bound_field hugeAM adoptHugeMessage "$rec" "PF2 record"
  bound_field hugeR registerHugeOutcome "$rec" "PF2 record"
  bound_field hugeRM registerHugeMessage "$rec" "PF2 record"
  bound_field fileReg registerFileOutcome "$rec" "PF2 record"
  bound_field fileRegM registerFileMessage "$rec" "PF2 record"
  bound_field fileReg2 registerFileAgainOutcome "$rec" "PF2 record"
  bound_field fileReg2M registerFileAgainMessage "$rec" "PF2 record"
  bound_field fileAd adoptFileOutcome "$rec" "PF2 record"
  bound_field fileAdM adoptFileMessage "$rec" "PF2 record"
  bound_field fileReadopt readoptFileOutcome "$rec" "PF2 record"
  bound_field fileReadoptM readoptFileMessage "$rec" "PF2 record"
  bound_field backHex readBackHex "$rec" "PF2 record"
  bound_field backLen readBackLen "$rec" "PF2 record"
  bound_field close3 close3Outcome "$rec" "PF2 record"
  pFd="$(peer_field passFd "$peer" "PF2 peer")"
  pFile="$(peer_field fileFd "$peer" "PF2 peer")"
  sentHex="$(peer_field sentHex "$peer" "PF2 peer")"
  sentLen="$(peer_field sentLen "$peer" "PF2 peer")"
  expect_eq "$fd" "$pFd" "PF2 fd vs peer passFd" "$rec"
  expect_eq "$fileFd" "$pFile" "PF2 fileFd vs peer fileFd" "$rec"
  expect_eq "$reg1" ok "PF2 register1Outcome" "$rec"
  expect_eq "$raw1" "$fd" "PF2 register1RawFd vs fd" "$rec"
  expect_eq "$close1" ok "PF2 close1Outcome" "$rec"
  expect_eq "$closedRaw" none "PF2 closedRawFd" "$rec"
  expect_eq "$reg2" ok "PF2 reregisterOutcome" "$rec"
  expect_eq "$raw2" "$fd" "PF2 reregisterRawFd vs fd" "$rec"
  outcome_word "$armedOut" "PF2 armedPendingOutcome" "$rec"
  expect_eq "$armedOut" error:userError "PF2 armedPendingOutcome" "$rec"
  expect_contains "$armedMsg" "IoSource:" "PF2 armedPendingMessage" "$rec"
  expect_eq "$armedClose" ok "PF2 armedCloseOutcome" "$rec"
  outcome_word "$invA" "PF2 adoptInvalidOutcome" "$rec"
  outcome_word "$invR" "PF2 registerInvalidOutcome" "$rec"
  outcome_word "$hugeA" "PF2 adoptHugeOutcome" "$rec"
  outcome_word "$hugeR" "PF2 registerHugeOutcome" "$rec"
  expect_eq "$invA" error:userError "PF2 adoptInvalidOutcome" "$rec"
  expect_eq "$invR" error:userError "PF2 registerInvalidOutcome" "$rec"
  expect_eq "$hugeA" error:userError "PF2 adoptHugeOutcome" "$rec"
  expect_eq "$hugeR" error:userError "PF2 registerHugeOutcome" "$rec"
  expect_eq "$invAM" "$INVALID_ADOPT_MESSAGE" "PF2 adoptInvalidMessage" "$rec"
  expect_eq "$hugeAM" "$INVALID_ADOPT_MESSAGE" "PF2 adoptHugeMessage" "$rec"
  expect_eq "$invRM" "$INVALID_REGISTER_MESSAGE" "PF2 registerInvalidMessage" "$rec"
  expect_eq "$hugeRM" "$INVALID_REGISTER_MESSAGE" "PF2 registerHugeMessage" "$rec"
  expect_eq "$fileReg" error:userError "PF2 registerFileOutcome" "$rec"
  expect_contains "$fileRegM" "EPERM" "PF2 registerFileMessage" "$rec"
  expect_not_contains "$fileRegM" "EBADF" "PF2 registerFileMessage" "$rec"
  expect_eq "$fileReg2" error:userError "PF2 registerFileAgainOutcome" "$rec"
  expect_eq "$fileReg2M" "$fileRegM" "PF2 registerFileAgainMessage vs registerFileMessage" "$rec"
  expect_contains "$fileReg2M" "EPERM" "PF2 registerFileAgainMessage" "$rec"
  expect_not_contains "$fileReg2M" "EBADF" "PF2 registerFileAgainMessage" "$rec"
  expect_eq "$fileAd" error:userError "PF2 adoptFileOutcome" "$rec"
  expect_contains "$fileAdM" "EPERM" "PF2 adoptFileMessage" "$rec"
  expect_not_contains "$fileAdM" "EBADF" "PF2 adoptFileMessage" "$rec"
  expect_eq "$fileReadopt" error:userError "PF2 readoptFileOutcome" "$rec"
  expect_contains "$fileReadoptM" "EBADF" "PF2 readoptFileMessage" "$rec"
  expect_not_contains "$fileReadoptM" "EPERM" "PF2 readoptFileMessage" "$rec"
  expect_eq "$backHex" "$sentHex" "PF2 readBackHex vs peer sentHex" "$rec"
  expect_eq "$backLen" "$sentLen" "PF2 readBackLen vs peer sentLen" "$rec"
  require_hex_or_none "$sentHex" "$sentLen" "PF2 peer sent" "$peer"
  [ "$sentLen" -gt 0 ] || then_failed "PF2 peer sent empty payload (record: [$peer])"
  expect_eq "$close3" ok "PF2 close3Outcome" "$rec"
  printf 'pollable-fd-contract|PF2|ok\n'
}

check_pf3() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" PF3 "PF3 caller")"
  peer="$(peer_record "$PEER_FILE" PF3 "PF3 peer")"
  require_peer_shape "$peer" PF3 "PF3 peer" passFd sent1Hex sent2Hex sent3Hex sentAllHex sentLen earlyDoneArm2 earlyDoneFresh done
  check_record_shape "$rec" "PF3 record" fd rawFd invalidOutcome invalidMessage ready1Readable ready1Writable \
    read1Hex read2Hex ready2Readable ready2Writable completedResumeCount withdrawResumeCount \
    ready3Readable ready3Writable read3Hex close done
  local fd rawFd invOut invMsg r1r r1w h1 h2 r2r r2w ccount wcount r3r r3w h3 close pFd s1 s2 s3 sall slen early2 early3 all
  bound_field fd fd "$rec" "PF3 record"
  bound_field rawFd rawFd "$rec" "PF3 record"
  bound_field invOut invalidOutcome "$rec" "PF3 record"
  bound_field invMsg invalidMessage "$rec" "PF3 record"
  bound_field r1r ready1Readable "$rec" "PF3 record"
  bound_field r1w ready1Writable "$rec" "PF3 record"
  bound_field h1 read1Hex "$rec" "PF3 record"
  bound_field h2 read2Hex "$rec" "PF3 record"
  bound_field r2r ready2Readable "$rec" "PF3 record"
  bound_field r2w ready2Writable "$rec" "PF3 record"
  bound_field ccount completedResumeCount "$rec" "PF3 record"
  bound_field wcount withdrawResumeCount "$rec" "PF3 record"
  bound_field r3r ready3Readable "$rec" "PF3 record"
  bound_field r3w ready3Writable "$rec" "PF3 record"
  bound_field h3 read3Hex "$rec" "PF3 record"
  bound_field close close "$rec" "PF3 record"
  pFd="$(peer_field passFd "$peer" "PF3 peer")"
  s1="$(peer_field sent1Hex "$peer" "PF3 peer")"
  s2="$(peer_field sent2Hex "$peer" "PF3 peer")"
  s3="$(peer_field sent3Hex "$peer" "PF3 peer")"
  sall="$(peer_field sentAllHex "$peer" "PF3 peer")"
  slen="$(peer_field sentLen "$peer" "PF3 peer")"
  early2="$(peer_field earlyDoneArm2 "$peer" "PF3 peer")"
  early3="$(peer_field earlyDoneFresh "$peer" "PF3 peer")"
  expect_eq "$fd" "$pFd" "PF3 fd vs peer passFd" "$rec"
  expect_eq "$rawFd" "$fd" "PF3 rawFd vs fd" "$rec"
  outcome_word "$invOut" "PF3 invalidOutcome" "$rec"
  expect_eq "$invOut" error:userError "PF3 invalidOutcome" "$rec"
  expect_eq "$invMsg" "$WAIT_INTEREST_MESSAGE" "PF3 invalidMessage" "$rec"
  bool_word "$r1r" "PF3 ready1Readable" "$rec"
  bool_word "$r1w" "PF3 ready1Writable" "$rec"
  bool_word "$r2r" "PF3 ready2Readable" "$rec"
  bool_word "$r2w" "PF3 ready2Writable" "$rec"
  bool_word "$r3r" "PF3 ready3Readable" "$rec"
  bool_word "$r3w" "PF3 ready3Writable" "$rec"
  expect_eq "$r1r" yes "PF3 ready1Readable" "$rec"
  expect_eq "$r1w" no "PF3 ready1Writable" "$rec"
  expect_eq "$r2r" yes "PF3 ready2Readable" "$rec"
  expect_eq "$r2w" no "PF3 ready2Writable" "$rec"
  expect_eq "$r3r" yes "PF3 ready3Readable" "$rec"
  expect_eq "$r3w" no "PF3 ready3Writable" "$rec"
  require_hex_value "$s1" 1 "PF3 peer sent1" "$peer"
  require_hex_value "$s2" 1 "PF3 peer sent2" "$peer"
  require_hex_value "$s3" 1 "PF3 peer sent3" "$peer"
  expect_eq "$h1" "$s1" "PF3 read1Hex vs peer sent1Hex" "$rec"
  expect_eq "$h2" "$s2" "PF3 read2Hex vs peer sent2Hex" "$rec"
  expect_eq "$h3" "$s3" "PF3 read3Hex vs peer sent3Hex" "$rec"
  all="$s1$s2$s3"
  expect_eq "$all" "$sall" "PF3 peer sentAllHex vs concatenated sends" "$peer"
  require_hex_len "$sall" "$slen" "PF3 peer sentAllHex" "$peer"
  expect_eq "$slen" 3 "PF3 peer sentLen" "$peer"
  require_decimal "$ccount" "PF3 completedResumeCount" "$rec"
  expect_eq "$ccount" 1 "PF3 completedResumeCount" "$rec"
  require_decimal "$wcount" "PF3 withdrawResumeCount" "$rec"
  expect_eq "$wcount" 0 "PF3 withdrawResumeCount" "$rec"
  expect_eq "$close" ok "PF3 close" "$rec"
  bool_word "$early2" "PF3 peer earlyDoneArm2" "$peer"
  bool_word "$early3" "PF3 peer earlyDoneFresh" "$peer"
  expect_eq "$early2" no "PF3 peer earlyDoneArm2" "$peer"
  expect_eq "$early3" no "PF3 peer earlyDoneFresh" "$peer"
  printf 'pollable-fd-contract|PF3|ok\n'
}

check_pf4() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" PF4 "PF4 caller")"
  peer="$(peer_record "$PEER_FILE" PF4 "PF4 peer")"
  require_peer_shape "$peer" PF4 "PF4 peer" passFd1 passFd2 sent1Hex sent2Hex done
  check_record_shape "$rec" "PF4 record" fd1 rawFd1 fd2 rawFd2 ready1Readable resumeCount1 \
    resumeAfterWithdraw1 withdrawAgainCount1 resumeCount2BeforeLate freshReady2Readable \
    resumeCount2AfterLate withdrawAgainCount2 close1 close2 done
  local fd1 raw1 fd2 raw2 r1 c1 c1a c1b c2pre fresh2 c2post c2again close1 close2 p1 p2 s1 s2
  bound_field fd1 fd1 "$rec" "PF4 record"
  bound_field raw1 rawFd1 "$rec" "PF4 record"
  bound_field fd2 fd2 "$rec" "PF4 record"
  bound_field raw2 rawFd2 "$rec" "PF4 record"
  bound_field r1 ready1Readable "$rec" "PF4 record"
  bound_field c1 resumeCount1 "$rec" "PF4 record"
  bound_field c1a resumeAfterWithdraw1 "$rec" "PF4 record"
  bound_field c1b withdrawAgainCount1 "$rec" "PF4 record"
  bound_field c2pre resumeCount2BeforeLate "$rec" "PF4 record"
  bound_field fresh2 freshReady2Readable "$rec" "PF4 record"
  bound_field c2post resumeCount2AfterLate "$rec" "PF4 record"
  bound_field c2again withdrawAgainCount2 "$rec" "PF4 record"
  bound_field close1 close1 "$rec" "PF4 record"
  bound_field close2 close2 "$rec" "PF4 record"
  p1="$(peer_field passFd1 "$peer" "PF4 peer")"
  p2="$(peer_field passFd2 "$peer" "PF4 peer")"
  s1="$(peer_field sent1Hex "$peer" "PF4 peer")"
  s2="$(peer_field sent2Hex "$peer" "PF4 peer")"
  expect_eq "$fd1" "$p1" "PF4 fd1 vs peer passFd1" "$rec"
  expect_eq "$fd2" "$p2" "PF4 fd2 vs peer passFd2" "$rec"
  expect_eq "$raw1" "$fd1" "PF4 rawFd1 vs fd1" "$rec"
  expect_eq "$raw2" "$fd2" "PF4 rawFd2 vs fd2" "$rec"
  bool_word "$r1" "PF4 ready1Readable" "$rec"
  bool_word "$fresh2" "PF4 freshReady2Readable" "$rec"
  expect_eq "$r1" yes "PF4 ready1Readable" "$rec"
  expect_eq "$fresh2" yes "PF4 freshReady2Readable" "$rec"
  require_decimal "$c1" "PF4 resumeCount1" "$rec"
  require_decimal "$c1a" "PF4 resumeAfterWithdraw1" "$rec"
  require_decimal "$c1b" "PF4 withdrawAgainCount1" "$rec"
  require_decimal "$c2pre" "PF4 resumeCount2BeforeLate" "$rec"
  require_decimal "$c2post" "PF4 resumeCount2AfterLate" "$rec"
  require_decimal "$c2again" "PF4 withdrawAgainCount2" "$rec"
  expect_eq "$c1" 1 "PF4 resumeCount1" "$rec"
  expect_eq "$c1a" 1 "PF4 resumeAfterWithdraw1" "$rec"
  expect_eq "$c1b" 1 "PF4 withdrawAgainCount1" "$rec"
  expect_eq "$c2pre" 0 "PF4 resumeCount2BeforeLate" "$rec"
  expect_eq "$c2post" 0 "PF4 resumeCount2AfterLate" "$rec"
  expect_eq "$c2again" 0 "PF4 withdrawAgainCount2" "$rec"
  require_hex_value "$s1" 1 "PF4 peer sent1" "$peer"
  require_hex_value "$s2" 1 "PF4 peer sent2" "$peer"
  expect_eq "$close1" ok "PF4 close1" "$rec"
  expect_eq "$close2" ok "PF4 close2" "$rec"
  printf 'pollable-fd-contract|PF4|ok\n'
}

check_pf5() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" PF5 "PF5 caller")"
  peer="$(peer_record "$PEER_FILE" PF5 "PF5 peer")"
  require_peer_shape "$peer" PF5 "PF5 peer" passFd sentShortHex sentShortLen sentFourHex sentFourLen \
    sentTwoHex sentTwoLen done
  check_record_shape "$rec" "PF5 record" fd rawFd sizeZeroOutcome sizeZeroMessage sizeMaxOutcome \
    sizeMaxMessage busyOutcome busyMessage busyIsBusy busyWithdrawResumeCount normalReadResumeCount \
    shortHex shortLen fourHex fourLen twoHex twoLen eof close done
  local fd rawFd zOut zMsg mOut mMsg bOut bMsg bIsBusy bCount nCount sh sl fh fl th tl eof close
  local pFd ssh ssl sfh sfl sth stl
  bound_field fd fd "$rec" "PF5 record"
  bound_field rawFd rawFd "$rec" "PF5 record"
  bound_field zOut sizeZeroOutcome "$rec" "PF5 record"
  bound_field zMsg sizeZeroMessage "$rec" "PF5 record"
  bound_field mOut sizeMaxOutcome "$rec" "PF5 record"
  bound_field mMsg sizeMaxMessage "$rec" "PF5 record"
  bound_field bOut busyOutcome "$rec" "PF5 record"
  bound_field bMsg busyMessage "$rec" "PF5 record"
  bound_field bIsBusy busyIsBusy "$rec" "PF5 record"
  bound_field bCount busyWithdrawResumeCount "$rec" "PF5 record"
  bound_field nCount normalReadResumeCount "$rec" "PF5 record"
  bound_field sh shortHex "$rec" "PF5 record"
  bound_field sl shortLen "$rec" "PF5 record"
  bound_field fh fourHex "$rec" "PF5 record"
  bound_field fl fourLen "$rec" "PF5 record"
  bound_field th twoHex "$rec" "PF5 record"
  bound_field tl twoLen "$rec" "PF5 record"
  bound_field eof eof "$rec" "PF5 record"
  bound_field close close "$rec" "PF5 record"
  pFd="$(peer_field passFd "$peer" "PF5 peer")"
  ssh="$(peer_field sentShortHex "$peer" "PF5 peer")"
  ssl="$(peer_field sentShortLen "$peer" "PF5 peer")"
  sfh="$(peer_field sentFourHex "$peer" "PF5 peer")"
  sfl="$(peer_field sentFourLen "$peer" "PF5 peer")"
  sth="$(peer_field sentTwoHex "$peer" "PF5 peer")"
  stl="$(peer_field sentTwoLen "$peer" "PF5 peer")"
  expect_eq "$fd" "$pFd" "PF5 fd vs peer passFd" "$rec"
  expect_eq "$rawFd" "$fd" "PF5 rawFd vs fd" "$rec"
  outcome_word "$zOut" "PF5 sizeZeroOutcome" "$rec"
  outcome_word "$mOut" "PF5 sizeMaxOutcome" "$rec"
  outcome_word "$bOut" "PF5 busyOutcome" "$rec"
  expect_eq "$zOut" error:userError "PF5 sizeZeroOutcome" "$rec"
  expect_eq "$mOut" error:userError "PF5 sizeMaxOutcome" "$rec"
  expect_eq "$bOut" error:userError "PF5 busyOutcome" "$rec"
  expect_eq "$zMsg" "$READ_SIZE_MESSAGE" "PF5 sizeZeroMessage" "$rec"
  expect_eq "$mMsg" "$READ_SIZE_MESSAGE" "PF5 sizeMaxMessage" "$rec"
  expect_eq "$bMsg" "$IO_SOURCE_BUSY_MESSAGE" "PF5 busyMessage" "$rec"
  bool_word "$bIsBusy" "PF5 busyIsBusy" "$rec"
  expect_eq "$bIsBusy" yes "PF5 busyIsBusy" "$rec"
  require_decimal "$bCount" "PF5 busyWithdrawResumeCount" "$rec"
  expect_eq "$bCount" 0 "PF5 busyWithdrawResumeCount" "$rec"
  require_decimal "$nCount" "PF5 normalReadResumeCount" "$rec"
  expect_eq "$nCount" 1 "PF5 normalReadResumeCount" "$rec"
  require_hex_or_none "$sh" "$sl" "PF5 short" "$rec"
  require_hex_or_none "$fh" "$fl" "PF5 four" "$rec"
  require_hex_or_none "$th" "$tl" "PF5 two" "$rec"
  expect_eq "$sh" "$ssh" "PF5 shortHex vs peer sentShortHex" "$rec"
  expect_eq "$sl" "$ssl" "PF5 shortLen vs peer sentShortLen" "$rec"
  expect_eq "$fh" "$sfh" "PF5 fourHex vs peer sentFourHex" "$rec"
  expect_eq "$fl" "$sfl" "PF5 fourLen vs peer sentFourLen" "$rec"
  expect_eq "$th" "$sth" "PF5 twoHex vs peer sentTwoHex" "$rec"
  expect_eq "$tl" "$stl" "PF5 twoLen vs peer sentTwoLen" "$rec"
  require_hex_or_none "$ssh" "$ssl" "PF5 peer sentShort" "$peer"
  require_hex_or_none "$sfh" "$sfl" "PF5 peer sentFour" "$peer"
  require_hex_or_none "$sth" "$stl" "PF5 peer sentTwo" "$peer"
  expect_eq "$ssl" 3 "PF5 peer sentShortLen" "$peer"
  expect_eq "$sfl" 4 "PF5 peer sentFourLen" "$peer"
  expect_eq "$stl" 2 "PF5 peer sentTwoLen" "$peer"
  expect_eq "$eof" yes "PF5 eof" "$rec"
  expect_eq "$close" ok "PF5 close" "$rec"
  printf 'pollable-fd-contract|PF5|ok\n'
}

check_pf6() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" PF6 "PF6 caller")"
  peer="$(peer_record "$PEER_FILE" PF6 "PF6 peer")"
  require_peer_shape "$peer" PF6 "PF6 peer" passFd recv1Hex recv1Len sentinelHex sentinelLen \
    recv2Hex recv2Len done
  check_record_shape "$rec" "PF6 record" fd rawFd sent1Hex sent1Len accepted1 zeroAccepted \
    zeroReadHex zeroReadLen wdSentHex wdSentLen wdAccepted wdResumeCount wdResumeAfterWithdraw \
    withdrawnResumeCount epipeReadEof epipeOutcome epipeMessage close done
  local fd rawFd s1 s1l acc1 zAcc zrHex zrLen wdS wdSl wdAcc wdCount wdAfter wdWithdrawn eof epipeOut epipeMsg close
  local pFd r1 r1l sentHex sentLen r2 r2l
  local exp1 exp1len exp2 exp2len
  bound_field fd fd "$rec" "PF6 record"
  bound_field rawFd rawFd "$rec" "PF6 record"
  bound_field s1 sent1Hex "$rec" "PF6 record"
  bound_field s1l sent1Len "$rec" "PF6 record"
  bound_field acc1 accepted1 "$rec" "PF6 record"
  bound_field zAcc zeroAccepted "$rec" "PF6 record"
  bound_field zrHex zeroReadHex "$rec" "PF6 record"
  bound_field zrLen zeroReadLen "$rec" "PF6 record"
  bound_field wdS wdSentHex "$rec" "PF6 record"
  bound_field wdSl wdSentLen "$rec" "PF6 record"
  bound_field wdAcc wdAccepted "$rec" "PF6 record"
  bound_field wdCount wdResumeCount "$rec" "PF6 record"
  bound_field wdAfter wdResumeAfterWithdraw "$rec" "PF6 record"
  bound_field wdWithdrawn withdrawnResumeCount "$rec" "PF6 record"
  bound_field eof epipeReadEof "$rec" "PF6 record"
  bound_field epipeOut epipeOutcome "$rec" "PF6 record"
  bound_field epipeMsg epipeMessage "$rec" "PF6 record"
  bound_field close close "$rec" "PF6 record"
  pFd="$(peer_field passFd "$peer" "PF6 peer")"
  r1="$(peer_field recv1Hex "$peer" "PF6 peer")"
  r1l="$(peer_field recv1Len "$peer" "PF6 peer")"
  sentHex="$(peer_field sentinelHex "$peer" "PF6 peer")"
  sentLen="$(peer_field sentinelLen "$peer" "PF6 peer")"
  r2="$(peer_field recv2Hex "$peer" "PF6 peer")"
  r2l="$(peer_field recv2Len "$peer" "PF6 peer")"
  exp1="$(hex_of_string 'write-payload-0123456789')"
  exp1len="$(string_len 'write-payload-0123456789')"
  exp2="$(hex_of_string 'wd-payload-abcdef')"
  exp2len="$(string_len 'wd-payload-abcdef')"
  expect_eq "$fd" "$pFd" "PF6 fd vs peer passFd" "$rec"
  expect_eq "$rawFd" "$fd" "PF6 rawFd vs fd" "$rec"
  require_hex_or_none "$s1" "$s1l" "PF6 sent1" "$rec"
  expect_eq "$s1" "$exp1" "PF6 sent1Hex vs input payload" "$rec"
  expect_eq "$s1l" "$exp1len" "PF6 sent1Len vs input length" "$rec"
  expect_eq "$acc1" "$s1l" "PF6 accepted1 vs sent1Len" "$rec"
  expect_eq "$r1" "$s1" "PF6 peer recv1Hex vs sent1Hex" "$peer"
  expect_eq "$r1l" "$s1l" "PF6 peer recv1Len vs sent1Len" "$peer"
  require_decimal "$zAcc" "PF6 zeroAccepted" "$rec"
  expect_eq "$zAcc" 0 "PF6 zeroAccepted" "$rec"
  require_hex_value "$sentHex" "$sentLen" "PF6 peer sentinel" "$peer"
  expect_eq "$zrHex" "$sentHex" "PF6 zeroReadHex vs peer sentinelHex" "$rec"
  expect_eq "$zrLen" "$sentLen" "PF6 zeroReadLen vs peer sentinelLen" "$rec"
  require_hex_or_none "$wdS" "$wdSl" "PF6 wdSent" "$rec"
  expect_eq "$wdS" "$exp2" "PF6 wdSentHex vs input payload" "$rec"
  expect_eq "$wdSl" "$exp2len" "PF6 wdSentLen vs input length" "$rec"
  expect_eq "$wdAcc" "$wdSl" "PF6 wdAccepted vs wdSentLen" "$rec"
  expect_eq "$r2" "$wdS" "PF6 peer recv2Hex vs wdSentHex" "$peer"
  expect_eq "$r2l" "$wdSl" "PF6 peer recv2Len vs wdSentLen" "$peer"
  require_decimal "$wdCount" "PF6 wdResumeCount" "$rec"
  require_decimal "$wdAfter" "PF6 wdResumeAfterWithdraw" "$rec"
  require_decimal "$wdWithdrawn" "PF6 withdrawnResumeCount" "$rec"
  expect_eq "$wdCount" 1 "PF6 wdResumeCount" "$rec"
  expect_eq "$wdAfter" 1 "PF6 wdResumeAfterWithdraw" "$rec"
  expect_eq "$wdWithdrawn" 0 "PF6 withdrawnResumeCount" "$rec"
  expect_eq "$eof" yes "PF6 epipeReadEof" "$rec"
  outcome_word "$epipeOut" "PF6 epipeOutcome" "$rec"
  expect_eq "$epipeOut" error:userError "PF6 epipeOutcome" "$rec"
  expect_contains "$epipeMsg" "EPIPE" "PF6 epipeMessage" "$rec"
  expect_eq "$close" ok "PF6 close" "$rec"
  printf 'pollable-fd-contract|PF6|ok\n'
}

check_pf7() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" PF7 "PF7 caller")"
  peer="$(peer_record "$PEER_FILE" PF7 "PF7 peer")"
  require_peer_shape "$peer" PF7 "PF7 peer" passFd done
  check_record_shape "$rec" "PF7 record" fd initialRawFd readPendingOutcome readPendingMessage \
    readPendingIsClosedBefore readPendingCount readCloseOutcome closedRawFd closedIsClosed \
    closedWaitOutcome closedWaitMessage closedReadOutcome closedReadMessage closedWriteOutcome \
    closedWriteMessage secondClose waitPendingOutcome waitPendingMessage waitPendingCount waitCloseOutcome \
    withdrawnResumeCount withdrawnCloseOutcome done
  local fd rawFd rpOut rpMsg rpCB rpCount rpClose cRaw cClosed cWaitOut cWaitMsg cReadOut cReadMsg \
    cWriteOut cWriteMsg second wpOut wpMsg wpCount wpClose wdCount wdClose pFd
  bound_field fd fd "$rec" "PF7 record"
  bound_field rawFd initialRawFd "$rec" "PF7 record"
  bound_field rpOut readPendingOutcome "$rec" "PF7 record"
  bound_field rpMsg readPendingMessage "$rec" "PF7 record"
  bound_field rpCB readPendingIsClosedBefore "$rec" "PF7 record"
  bound_field rpCount readPendingCount "$rec" "PF7 record"
  bound_field rpClose readCloseOutcome "$rec" "PF7 record"
  bound_field cRaw closedRawFd "$rec" "PF7 record"
  bound_field cClosed closedIsClosed "$rec" "PF7 record"
  bound_field cWaitOut closedWaitOutcome "$rec" "PF7 record"
  bound_field cWaitMsg closedWaitMessage "$rec" "PF7 record"
  bound_field cReadOut closedReadOutcome "$rec" "PF7 record"
  bound_field cReadMsg closedReadMessage "$rec" "PF7 record"
  bound_field cWriteOut closedWriteOutcome "$rec" "PF7 record"
  bound_field cWriteMsg closedWriteMessage "$rec" "PF7 record"
  bound_field second secondClose "$rec" "PF7 record"
  bound_field wpOut waitPendingOutcome "$rec" "PF7 record"
  bound_field wpMsg waitPendingMessage "$rec" "PF7 record"
  bound_field wpCount waitPendingCount "$rec" "PF7 record"
  bound_field wpClose waitCloseOutcome "$rec" "PF7 record"
  bound_field wdCount withdrawnResumeCount "$rec" "PF7 record"
  bound_field wdClose withdrawnCloseOutcome "$rec" "PF7 record"
  pFd="$(peer_field passFd "$peer" "PF7 peer")"
  expect_eq "$fd" "$pFd" "PF7 fd vs peer passFd" "$rec"
  expect_eq "$rawFd" "$fd" "PF7 initialRawFd vs fd" "$rec"
  outcome_word "$rpOut" "PF7 readPendingOutcome" "$rec"
  expect_eq "$rpOut" error:userError "PF7 readPendingOutcome" "$rec"
  expect_eq "$rpMsg" "$IO_SOURCE_CLOSED_BEFORE_MESSAGE" "PF7 readPendingMessage" "$rec"
  bool_word "$rpCB" "PF7 readPendingIsClosedBefore" "$rec"
  expect_eq "$rpCB" yes "PF7 readPendingIsClosedBefore" "$rec"
  require_decimal "$rpCount" "PF7 readPendingCount" "$rec"
  expect_eq "$rpCount" 1 "PF7 readPendingCount" "$rec"
  expect_eq "$rpClose" ok "PF7 readCloseOutcome" "$rec"
  expect_eq "$cRaw" none "PF7 closedRawFd" "$rec"
  bool_word "$cClosed" "PF7 closedIsClosed" "$rec"
  expect_eq "$cClosed" yes "PF7 closedIsClosed" "$rec"
  outcome_word "$cWaitOut" "PF7 closedWaitOutcome" "$rec"
  outcome_word "$cReadOut" "PF7 closedReadOutcome" "$rec"
  outcome_word "$cWriteOut" "PF7 closedWriteOutcome" "$rec"
  expect_eq "$cWaitOut" error:userError "PF7 closedWaitOutcome" "$rec"
  expect_eq "$cReadOut" error:userError "PF7 closedReadOutcome" "$rec"
  expect_eq "$cWriteOut" error:userError "PF7 closedWriteOutcome" "$rec"
  expect_eq "$cWaitMsg" "$IO_SOURCE_CLOSED_MESSAGE" "PF7 closedWaitMessage" "$rec"
  expect_eq "$cReadMsg" "$IO_SOURCE_CLOSED_MESSAGE" "PF7 closedReadMessage" "$rec"
  expect_eq "$cWriteMsg" "$IO_SOURCE_CLOSED_MESSAGE" "PF7 closedWriteMessage" "$rec"
  expect_eq "$second" ok "PF7 secondClose" "$rec"
  outcome_word "$wpOut" "PF7 waitPendingOutcome" "$rec"
  expect_eq "$wpOut" error:userError "PF7 waitPendingOutcome" "$rec"
  expect_eq "$wpMsg" "$IO_SOURCE_CLOSED_BEFORE_MESSAGE" "PF7 waitPendingMessage" "$rec"
  require_decimal "$wpCount" "PF7 waitPendingCount" "$rec"
  expect_eq "$wpCount" 1 "PF7 waitPendingCount" "$rec"
  expect_eq "$wpClose" ok "PF7 waitCloseOutcome" "$rec"
  require_decimal "$wdCount" "PF7 withdrawnResumeCount" "$rec"
  expect_eq "$wdCount" 0 "PF7 withdrawnResumeCount" "$rec"
  expect_eq "$wdClose" ok "PF7 withdrawnCloseOutcome" "$rec"
  printf 'pollable-fd-contract|PF7|ok\n'
}

check_pf8() {
  local rec peer
  rec="$(case_record "$SUBJECT_OUT" PF8 "PF8 caller")"
  peer="$(peer_record "$PEER_FILE" PF8 "PF8 peer")"
  require_peer_shape "$peer" PF8 "PF8 peer" passFdOwn passFdBorrow passFdFile ownReqHex ownReqLen \
    ownRecvHex ownRecvLen borrowReqHex borrowReqLen borrowRecvHex borrowRecvLen ownedEof done
  check_record_shape "$rec" "PF8 record" ownFd borrowFd fileFd ownRawFdOpen borrowRawFdOpen \
    ownReadyReadable ownReadHex ownReadLen ownSentHex ownSentLen ownWriteCount borrowReadyReadable \
    borrowReadHex borrowReadLen borrowSentHex borrowSentLen borrowWriteCount teardownOwnRawFd \
    teardownOwnIsClosed releasedOutcome releasedMessage releasedIsLoopGone readoptOutcome \
    readoptMessage fileProbeOutcome fileProbeMessage reregisterOutcome reregisterRawFd reregisterClose done
  local ownFd borFd fileFd ownRaw borRaw ownReady ownRead ownReadLen ownSent ownSentLen ownWCount
  local borReady borRead borReadLen borSent borSentLen borWCount tdRaw tdClosed relOut relMsg relGone
  local readoptOut readoptMsg fileOut fileMsg reregOut reregRaw reregClose
  local pOwn pBor pFile ownReq ownReqLen ownRecv ownRecvLen borReq borReqLen borRecv borRecvLen ownedEof
  local expOwn expBorrow ownReqExp borReqExp
  bound_field ownFd ownFd "$rec" "PF8 record"
  bound_field borFd borrowFd "$rec" "PF8 record"
  bound_field fileFd fileFd "$rec" "PF8 record"
  bound_field ownRaw ownRawFdOpen "$rec" "PF8 record"
  bound_field borRaw borrowRawFdOpen "$rec" "PF8 record"
  bound_field ownReady ownReadyReadable "$rec" "PF8 record"
  bound_field ownRead ownReadHex "$rec" "PF8 record"
  bound_field ownReadLen ownReadLen "$rec" "PF8 record"
  bound_field ownSent ownSentHex "$rec" "PF8 record"
  bound_field ownSentLen ownSentLen "$rec" "PF8 record"
  bound_field ownWCount ownWriteCount "$rec" "PF8 record"
  bound_field borReady borrowReadyReadable "$rec" "PF8 record"
  bound_field borRead borrowReadHex "$rec" "PF8 record"
  bound_field borReadLen borrowReadLen "$rec" "PF8 record"
  bound_field borSent borrowSentHex "$rec" "PF8 record"
  bound_field borSentLen borrowSentLen "$rec" "PF8 record"
  bound_field borWCount borrowWriteCount "$rec" "PF8 record"
  bound_field tdRaw teardownOwnRawFd "$rec" "PF8 record"
  bound_field tdClosed teardownOwnIsClosed "$rec" "PF8 record"
  bound_field relOut releasedOutcome "$rec" "PF8 record"
  bound_field relMsg releasedMessage "$rec" "PF8 record"
  bound_field relGone releasedIsLoopGone "$rec" "PF8 record"
  bound_field readoptOut readoptOutcome "$rec" "PF8 record"
  bound_field readoptMsg readoptMessage "$rec" "PF8 record"
  bound_field fileOut fileProbeOutcome "$rec" "PF8 record"
  bound_field fileMsg fileProbeMessage "$rec" "PF8 record"
  bound_field reregOut reregisterOutcome "$rec" "PF8 record"
  bound_field reregRaw reregisterRawFd "$rec" "PF8 record"
  bound_field reregClose reregisterClose "$rec" "PF8 record"
  pOwn="$(peer_field passFdOwn "$peer" "PF8 peer")"
  pBor="$(peer_field passFdBorrow "$peer" "PF8 peer")"
  pFile="$(peer_field passFdFile "$peer" "PF8 peer")"
  ownReq="$(peer_field ownReqHex "$peer" "PF8 peer")"
  ownReqLen="$(peer_field ownReqLen "$peer" "PF8 peer")"
  ownRecv="$(peer_field ownRecvHex "$peer" "PF8 peer")"
  ownRecvLen="$(peer_field ownRecvLen "$peer" "PF8 peer")"
  borReq="$(peer_field borrowReqHex "$peer" "PF8 peer")"
  borReqLen="$(peer_field borrowReqLen "$peer" "PF8 peer")"
  borRecv="$(peer_field borrowRecvHex "$peer" "PF8 peer")"
  borRecvLen="$(peer_field borrowRecvLen "$peer" "PF8 peer")"
  ownedEof="$(peer_field ownedEof "$peer" "PF8 peer")"
  expOwn="$(hex_of_string 'OWNREPLY')"
  expBorrow="$(hex_of_string 'BORREPLY')"
  ownReqExp="$(hex_of_string 'OWNIN')"
  borReqExp="$(hex_of_string 'BORIN')"
  expect_eq "$ownFd" "$pOwn" "PF8 ownFd vs peer passFdOwn" "$rec"
  expect_eq "$borFd" "$pBor" "PF8 borrowFd vs peer passFdBorrow" "$rec"
  expect_eq "$fileFd" "$pFile" "PF8 fileFd vs peer passFdFile" "$rec"
  expect_eq "$ownRaw" "$ownFd" "PF8 ownRawFdOpen vs ownFd" "$rec"
  expect_eq "$borRaw" "$borFd" "PF8 borrowRawFdOpen vs borrowFd" "$rec"
  bool_word "$ownReady" "PF8 ownReadyReadable" "$rec"
  bool_word "$borReady" "PF8 borrowReadyReadable" "$rec"
  expect_eq "$ownReady" yes "PF8 ownReadyReadable" "$rec"
  expect_eq "$borReady" yes "PF8 borrowReadyReadable" "$rec"
  require_hex_value "$ownReq" "$ownReqLen" "PF8 peer ownReq" "$peer"
  require_hex_value "$borReq" "$borReqLen" "PF8 peer borrowReq" "$peer"
  expect_eq "$ownReq" "$ownReqExp" "PF8 peer ownReqHex" "$peer"
  expect_eq "$borReq" "$borReqExp" "PF8 peer borrowReqHex" "$peer"
  require_hex_or_none "$ownRead" "$ownReadLen" "PF8 ownRead" "$rec"
  require_hex_or_none "$borRead" "$borReadLen" "PF8 borrowRead" "$rec"
  expect_eq "$ownRead" "$ownReq" "PF8 ownReadHex vs peer ownReqHex" "$rec"
  expect_eq "$ownReadLen" "$ownReqLen" "PF8 ownReadLen vs peer ownReqLen" "$rec"
  expect_eq "$borRead" "$borReq" "PF8 borrowReadHex vs peer borrowReqHex" "$rec"
  expect_eq "$borReadLen" "$borReqLen" "PF8 borrowReadLen vs peer borrowReqLen" "$rec"
  require_hex_or_none "$ownSent" "$ownSentLen" "PF8 ownSent" "$rec"
  require_hex_or_none "$borSent" "$borSentLen" "PF8 borrowSent" "$rec"
  expect_eq "$ownSent" "$expOwn" "PF8 ownSentHex vs input" "$rec"
  expect_eq "$borSent" "$expBorrow" "PF8 borrowSentHex vs input" "$rec"
  expect_eq "$ownWCount" "$ownSentLen" "PF8 ownWriteCount vs ownSentLen" "$rec"
  expect_eq "$borWCount" "$borSentLen" "PF8 borrowWriteCount vs borrowSentLen" "$rec"
  expect_eq "$ownRecv" "$ownSent" "PF8 peer ownRecvHex vs ownSentHex" "$peer"
  expect_eq "$ownRecvLen" "$ownSentLen" "PF8 peer ownRecvLen vs ownSentLen" "$peer"
  expect_eq "$borRecv" "$borSent" "PF8 peer borrowRecvHex vs borrowSentHex" "$peer"
  expect_eq "$borRecvLen" "$borSentLen" "PF8 peer borrowRecvLen vs borrowSentLen" "$peer"
  expect_eq "$tdRaw" none "PF8 teardownOwnRawFd" "$rec"
  bool_word "$tdClosed" "PF8 teardownOwnIsClosed" "$rec"
  expect_eq "$tdClosed" yes "PF8 teardownOwnIsClosed" "$rec"
  outcome_word "$relOut" "PF8 releasedOutcome" "$rec"
  expect_eq "$relOut" error:userError "PF8 releasedOutcome" "$rec"
  expect_eq "$relMsg" "$LOOP_GONE_MESSAGE" "PF8 releasedMessage" "$rec"
  bool_word "$relGone" "PF8 releasedIsLoopGone" "$rec"
  expect_eq "$relGone" yes "PF8 releasedIsLoopGone" "$rec"
  outcome_word "$readoptOut" "PF8 readoptOutcome" "$rec"
  expect_eq "$readoptOut" error:userError "PF8 readoptOutcome" "$rec"
  expect_contains "$readoptMsg" "EBADF" "PF8 readoptMessage" "$rec"
  outcome_word "$fileOut" "PF8 fileProbeOutcome" "$rec"
  expect_eq "$fileOut" error:userError "PF8 fileProbeOutcome" "$rec"
  expect_contains "$fileMsg" "EPERM" "PF8 fileProbeMessage" "$rec"
  expect_not_contains "$fileMsg" "EBADF" "PF8 fileProbeMessage" "$rec"
  outcome_word "$reregOut" "PF8 reregisterOutcome" "$rec"
  expect_eq "$reregOut" ok "PF8 reregisterOutcome" "$rec"
  expect_eq "$reregRaw" "$borFd" "PF8 reregisterRawFd vs borrowFd" "$rec"
  expect_eq "$reregClose" ok "PF8 reregisterClose" "$rec"
  bool_word "$ownedEof" "PF8 peer ownedEof" "$peer"
  expect_eq "$ownedEof" yes "PF8 peer ownedEof" "$peer"
  printf 'pollable-fd-contract|PF8|ok\n'
}

# --- PF9/PF10 pure-text documentation and source-tree pins -----------------------------------------

pf9_row_present() {
  local file="$1" line="$2" rc
  grep -Fxq -- "$line" "$file"
  rc=$?
  if [ "$rc" -gt 1 ]; then
    setup_error "PF9 grep failed while checking an exact row in $file" "row: $line"
  fi
  return "$rc"
}

pf9_row_matcher() {
  local file="$1" line count rc
  pf9_match_reason=""
  count="$(grep -Ec '^\| `LeanIn\.Runtime\.Io\.IoSource\.' "$file")"
  rc=$?
  if [ "$rc" -gt 1 ]; then
    setup_error "PF9 grep failed while counting IoSource rows in $file"
  fi
  if [ "$count" -ne 11 ]; then
    pf9_match_reason="expected 11 IoSource rows in $file, found $count"
    return 1
  fi
  for line in \
    '| `LeanIn.Runtime.Io.IoSource.adopt` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' \
    '| `LeanIn.Runtime.Io.IoSource.close` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' \
    '| `LeanIn.Runtime.Io.IoSource.read` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' \
    '| `LeanIn.Runtime.Io.IoSource.register` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' \
    '| `LeanIn.Runtime.Io.IoSource.waitReady` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' \
    '| `LeanIn.Runtime.Io.IoSource.write` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' \
    '| `LeanIn.Runtime.Io.IoSource.readWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |' \
    '| `LeanIn.Runtime.Io.IoSource.waitReadyWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |' \
    '| `LeanIn.Runtime.Io.IoSource.writeWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |' \
    '| `LeanIn.Runtime.Io.IoSource.isClosed` | io | synchronous IO action; not machine-awaitable. |' \
    '| `LeanIn.Runtime.Io.IoSource.rawFd?` | io | synchronous IO action; not machine-awaitable. |'; do
    pf9_row_present "$file" "$line" ||
      {
        pf9_match_reason="missing exact row in $file: $line"
        return 1
      }
  done
  return 0
}

pf9_literal_matcher() {
  local file="$1" literal="$2" rc
  grep -Fq -- "$literal" "$file"
  rc=$?
  if [ "$rc" -gt 1 ]; then
    setup_error "PF9 grep failed while checking a literal in $file" "literal: $literal"
  fi
  return "$rc"
}

pf9_required_literals() {
  local file="$1" literal rc
  [ -f "$file" ] || setup_error "PF9 required documentation file is absent: $file"
  while IFS= read -r literal || [ -n "$literal" ]; do
    [ -n "$literal" ] || continue
    grep -Fq -- "$literal" "$file"
    rc=$?
    if [ "$rc" -eq 1 ]; then
      then_failed "PF9 required documentation literal is missing" "file: $file" "literal: $literal"
    elif [ "$rc" -gt 1 ]; then
      setup_error "PF9 grep failed while reading $file" "literal: $literal"
    fi
  done
}

check_pf9() {
  local file rc
  for file in docs/interface.md docs/async-guide.md docs/transport.md \
    docs/design/06-io-and-timers.md docs/design/13-runtime-contract.md docs/decisions.md \
    docs/design/00-glossary.md AGENTS.md README.md; do
    [ -f "$file" ] || setup_error "PF9 required documentation file is absent: $file"
  done
  pf9_row_matcher docs/interface.md ||
    then_failed "PF9 IoSource awaitability rows did not match" "$pf9_match_reason"

  pf9_required_literals docs/interface.md <<'EOF'
regular files are refused with `EPERM`
`O_NONBLOCK` is set on the shared open-file-description
one loop owns a source
at most one wait, read or write is outstanding at a time (a second refuses with `IoSource: an operation is already outstanding`; close is separate and supports concurrent close tickets)
a read has no read-ahead or buffering across calls and returns a short read as-is
between 1 and `IoSource.maxReadSize` (4 MiB, 4194304)
a zero-length write returns 0 without a syscall
a write copies its bytes at submission and returns a short accepted count without retry
socket writes use `MSG_NOSIGNAL` while non-socket writes block or consume `SIGPIPE`
the runtime closes the descriptor exactly once on explicit close or loop teardown
the runtime never closes it
`IoSource.rawFd? : IO (Option Nat)` (live descriptor only while open and not closing)
there is no ioctl wrapper, no `writev` in v1, and no FUSE protocol, passthrough, `SCM_RIGHTS` or device-protocol knowledge
a source already closed completes immediately; concurrent closers each submit their own close ticket and share the one acknowledgement
close settles a pending operation with `IoSource: the source was closed before the operation completed`
post-close operations fail with `IoSource: the source is closed`
an invalid descriptor is refused locally as `IoSource.adopt`/`IoSource.register: invalid file descriptor`
an owned refusal closes the descriptor once, a borrowed refusal leaves it untouched
EOF

  pf9_required_literals docs/async-guide.md <<'EOF'
regular files are refused with `EPERM`
`O_NONBLOCK` is set on the shared open-file-description
one loop owns a source
one wait/read/write is outstanding at a time
read size is `1..4194304` with no read-ahead or buffering across calls
socket writes use `MSG_NOSIGNAL`
there is no ioctl wrapper or `writev` in v1
no FUSE protocol, passthrough, `SCM_RIGHTS` or device-protocol knowledge
exact-ticket idempotent withdrawal action that removes the operation's Lean registration and cancels it if its syscall has not yet executed; it never invokes the callback after withdrawal, a completion that already won the first-wins guard still delivers once, and an executed syscall result that arrives after withdrawal is consumed and discarded without resuming the callback
reads once up to `IoSource.maxReadSize` (`4194304`) bytes
transfers ownership (the runtime closes it exactly once on close or loop teardown)
borrows it (the runtime never closes it; keep it open until close completes)
writes once from a submission-time copy and returns the accepted count
short reads and accepted write counts are returned as-is
EOF

  pf9_required_literals docs/transport.md <<'EOF'
regular files are refused with `EPERM`
`O_NONBLOCK` is set on the shared open-file-description
one loop owns each source
at most one wait, read or write is outstanding per source
no read-ahead or buffering across calls
socket writes use `MSG_NOSIGNAL` while non-socket writes block or consume `SIGPIPE`
There is no ioctl wrapper, no `writev` in v1, and no FUSE protocol, passthrough, `SCM_RIGHTS` or device-protocol knowledge
zero length returns `0` without a syscall; a short count is not retried
`IoSource.close` is idempotent and shares one acknowledgement across concurrent closers
close settles a pending operation as closed-before-completion and post-close operations fail with `IoSource: the source is closed`
an invalid descriptor is refused locally
an owned refusal closes the descriptor once, a borrowed refusal leaves it untouched
closed exactly once by the runtime on explicit close or loop teardown
never closed by the runtime; the caller keeps it open until close completes
writes once from a submission-time copy and returns the accepted count
EOF

  pf9_required_literals docs/design/06-io-and-timers.md <<'EOF'
regular files are refused with `EPERM`
an owned refusal closes the descriptor once, a borrowed refusal leaves it untouched
`O_NONBLOCK` is set on the shared open-file-description
one loop owns a source
at most one wait, read or write is outstanding per source
`IoSource.maxReadSize` is `4194304`
no read-ahead or buffering across calls
zero length returns `0` without a syscall, a short count is not retried
`MSG_NOSIGNAL` is used for socket writes while non-socket writes block or consume `SIGPIPE`
there is no ioctl wrapper and no `writev` in v1
no FUSE protocol, passthrough, `SCM_RIGHTS` or device-protocol knowledge
the descriptor is reported only while the source is open and not closing
`IoSource.close` is idempotent and awaits the close acknowledgement
close settles a pending operation as closed-before-completion
writes once from a copy taken at submission and returns the accepted count
EOF

  pf9_required_literals docs/design/13-runtime-contract.md <<'EOF'
regular files are refused with `EPERM`
sets `O_NONBLOCK` on the shared open-file-description
binds one owning loop per source
permits one outstanding wait, read or write per source with an idempotent close
explicit owned/borrowed descriptor ownership
carries no FUSE protocol, passthrough, `SCM_RIGHTS` or device-protocol knowledge
EOF

  pf9_required_literals docs/decisions.md <<'EOF'
regular files are refused with `EPERM`
an owned refusal closes the descriptor once and a borrowed refusal leaves it untouched
`O_NONBLOCK` set on the shared open-file-description
one owning loop per descriptor and one outstanding wait, read or write per source
the runtime closes the descriptor exactly once on explicit close or loop teardown
the runtime never closes it
read size 1..4194304 with no read-ahead or buffering across calls
write copies bytes at submission and a zero-length write returns 0 without a syscall
socket writes use `MSG_NOSIGNAL` while non-socket writes block or consume `SIGPIPE`
close is idempotent, closes an owned descriptor once, never closes a borrowed one and settles a pending operation as closed-before-completion
there is no ioctl wrapper and no `writev` in v1
no FUSE protocol, passthrough, `SCM_RIGHTS` or device-protocol knowledge
are synchronous `io` accessors
EOF

  pf9_required_literals docs/design/00-glossary.md <<'EOF'
maxReadSize = 4194304
one outstanding wait/read/write, no read-ahead, idempotent close, owned closed once and borrowed never
no FUSE/passthrough/`SCM_RIGHTS`/device-protocol knowledge
cps-only withdrawable forms, and io `isClosed`/`rawFd?`
EOF

  pf9_required_literals AGENTS.md <<'EOF'
tests/pollable-fd-contract.md
tests/pollable-fd-contract.sh
tests/pollable-fd-contract.lean
`IoSource` adopt/register ownership
the watchdog only bounds a hang
no scenario reaches an external network, model or live-clock assertion
EOF

  pf9_required_literals README.md <<'EOF'
tests/pollable-fd-contract.md
Generic pollable descriptor source `LeanIn.Runtime.Io.IoSource`
owned/borrowed adoption, readiness, one-shot read/write, close settlement, CPS withdrawal, local refusals and limits
EOF

  local udp_row='| `LeanIn.Runtime.Io.UdpSocket.close` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  pf9_row_present docs/interface.md "$udp_row" || {
    rc=$?
    setup_error "PF9 failed detector self-control: affirmative UdpSocket.close row was not found in docs/interface.md"
  }

  local row_mutant="$tmp/pf9-interface-row-mutant.md"
  sed 's/^| `LeanIn\.Runtime\.Io\.IoSource\.readWithdrawable` | cps-only |/| `LeanIn.Runtime.Io.IoSource.readWithdrawable` | machine-op |/' \
    docs/interface.md > "$row_mutant" ||
    setup_error "PF9 failed detector self-control: could not create the mutated row copy"
  if pf9_row_matcher "$row_mutant"; then
    setup_error "PF9 failed detector self-control: mutated readWithdrawable row was accepted"
  fi

  local literal_mutant="$tmp/pf9-interface-literal-mutant.md"
  sed 's/regular files are refused with `EPERM`/regular files are refused with `EACCES`/' \
    docs/interface.md > "$literal_mutant" ||
    setup_error "PF9 failed detector self-control: could not create the mutated literal copy"
  if pf9_literal_matcher "$literal_mutant" 'regular files are refused with `EPERM`'; then
    setup_error "PF9 failed detector self-control: mutated EPERM literal was accepted"
  fi

  printf 'pollable-fd-contract|PF9|ok\n'
}

pf10_preservation() {
  local file="$1" token="$2" rc
  [ -f "$file" ] || setup_error "PF10 source path is absent: $file"
  grep -Fq -- "$token" "$file"
  rc=$?
  if [ "$rc" -eq 1 ]; then
    then_failed "PF10 preservation token is missing" "file: $file" "token: $token"
  elif [ "$rc" -gt 1 ]; then
    setup_error "PF10 grep failed while checking $file" "token: $token"
  fi
}

check_pf10() {
  local forbidden_re='FUSE_|fuse_|/dev/fuse|SCM_RIGHTS|FUSE_DEV_IOC|fuse_backing_map|FUSE_PASSTHROUGH|ioctl'
  [ -d LeanIn ] || setup_error "PF10 source directory is absent: LeanIn"
  [ -f c/netuv.c ] || setup_error "PF10 source file is absent: c/netuv.c"

  local hits="$tmp/pf10-forbidden-hits.txt"
  local err="$tmp/pf10-forbidden-err.txt"
  local rc
  grep -rnE -- "$forbidden_re" LeanIn c/netuv.c > "$hits" 2> "$err"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    then_failed "PF10 forbidden FUSE/device-protocol/ioctl token found" "$(head -n 40 "$hits")"
  elif [ "$rc" -ne 1 ]; then
    setup_error "PF10 forbidden-token scan failed" "$(head -n 20 "$err")"
  fi
  if [ -s "$hits" ]; then
    then_failed "PF10 forbidden-token scan produced output" "$(head -n 40 "$hits")"
  fi

  local control_out="$tmp/pf10-detector-controls.txt"
  grep -nE 'uv_poll_t' c/netuv.c > "$control_out" 2>/dev/null
  rc=$?
  [ "$rc" -eq 0 ] && [ -s "$control_out" ] ||
    setup_error "PF10 failed detector self-control: uv_poll_t was not found in c/netuv.c"
  grep -nE 'IoSource' LeanIn/Runtime/Io.lean > "$control_out" 2>/dev/null
  rc=$?
  [ "$rc" -eq 0 ] && [ -s "$control_out" ] ||
    setup_error "PF10 failed detector self-control: IoSource was not found in LeanIn/Runtime/Io.lean"

  local mutant="$tmp/pf10-forbidden-mutant.txt"
  printf 'ioctl\nFUSE_PASSTHROUGH\n' > "$mutant" ||
    setup_error "PF10 failed detector self-control: could not create the synthetic token file"
  grep -nE -- "$forbidden_re" "$mutant" > "$control_out" 2>/dev/null
  rc=$?
  if [ "$rc" -ne 0 ] || [ ! -s "$control_out" ] ||
    ! grep -Fq 'ioctl' "$control_out" || ! grep -Fq 'FUSE_PASSTHROUGH' "$control_out"; then
    setup_error "PF10 failed detector self-control: synthetic forbidden tokens were not detected"
  fi

  pf10_preservation LeanIn/Runtime/Io.lean 'def IoSource'
  pf10_preservation LeanIn/Runtime/Io.lean 'def UdpSocket'
  pf10_preservation LeanIn/Runtime/Io.lean 'def processSpawn'
  pf10_preservation LeanIn/Runtime/Io.lean 'def signalChannel'
  pf10_preservation LeanIn/Runtime/Io.lean 'def End.adopt'
  pf10_preservation LeanIn/Runtime/Net.lean 'partial def serveForever'
  pf10_preservation c/netuv.c 'uv_poll_t'
  pf10_preservation c/netuv.c 'np_uv_udp_'

  printf 'pollable-fd-contract|PF10|ok\n'
}

# --- BASE observation on an isolated archive of the nominated base revision -----------------------

base_observation() {
  local base_src="$tmp/base-src"
  local base_mod="$tmp/base-mod"
  local absence_re="$1"
  local control_re="$2"
  git cat-file -e "$BASE_REVISION^{commit}" 2>/dev/null ||
    setup_error "nominated base revision is absent: $BASE_REVISION"
  mkdir -p "$base_src" "$base_mod" || setup_error "cannot create base observation directories"
  git archive "$BASE_REVISION" | tar -x -C "$base_src" ||
    setup_error "could not extract base revision archive"
  [ -f "$base_src/LeanIn/Runtime/Io.lean" ] ||
    setup_error "base archive lacks LeanIn/Runtime/Io.lean"
  [ -f "$base_src/c/netuv.c" ] || setup_error "base archive lacks c/netuv.c"

  local absence_out="$tmp/base-absence-search.txt"
  grep -nE "$absence_re" "$base_src/LeanIn/Runtime/Io.lean" "$base_src/c/netuv.c" > "$absence_out" 2>/dev/null
  local rc=$?
  [ "$rc" -eq 1 ] && [ ! -s "$absence_out" ] ||
    then_failed "base literal search for absent names did not yield zero matches" "$(head -n 20 "$absence_out")"
  local control_out="$tmp/base-control-search.txt"
  grep -nE "$control_re" "$base_src/LeanIn/Runtime/Io.lean" "$base_src/c/netuv.c" > "$control_out" 2>/dev/null
  rc=$?
  [ "$rc" -eq 0 ] && [ -s "$control_out" ] ||
    setup_error "detector-validity control search found no matching existing UdpSocket family in the same files"
  local other_re='pollable|IoSource|FdOwnership|IoReady|np_uv_ctx_io_|poll\(2\)'
  local other_out="$tmp/base-other-search.txt"
  grep -rnE "$other_re" "$base_src/LeanIn" "$base_src/c/netuv.c" > "$other_out" 2>/dev/null
  rc=$?
  [ "$rc" -eq 1 ] && [ ! -s "$other_out" ] ||
    then_failed "base equivalent-exposure search found unexpected abstraction names" "$(head -n 20 "$other_out")"
  local uv_lean_out="$tmp/base-uvpoll-lean-search.txt"
  grep -rn 'uv_poll' "$base_src/LeanIn" > "$uv_lean_out" 2>/dev/null
  rc=$?
  [ "$rc" -eq 1 ] && [ ! -s "$uv_lean_out" ] ||
    then_failed "base equivalent-exposure search found uv_poll in LeanIn" "$(head -n 20 "$uv_lean_out")"
  local uv_c_out="$tmp/base-uvpoll-c-search.txt"
  grep -n 'uv_poll' "$base_src/c/netuv.c" > "$uv_c_out" 2>/dev/null
  rc=$?
  [ "$rc" -eq 0 ] && [ -s "$uv_c_out" ] ||
    setup_error "base equivalent-exposure control search found no existing uv_poll use in c/netuv.c"
  if grep -vE 'on_udp_poll|uv_poll_(stop|start|init)|uv_poll_t' "$uv_c_out" > "$tmp/base-uvpoll-other.txt"; then
    then_failed "base equivalent-exposure search found uv_poll outside the existing UDP machinery" \
      "$(head -n 20 "$tmp/base-uvpoll-other.txt")"
  fi

  [ -d .lake/build/lib/lean ] ||
    setup_error ".lake/build/lib/lean is absent; run 'nix develop -c lake build controls' first"
  cp -rs "$repo_root/.lake/build/lib/lean/." "$base_mod/" 2>"$tmp/base-overlay.err" ||
    setup_error "could not create base module overlay" "$(tail -n 20 "$tmp/base-overlay.err")"
  cp -rsn "$repo_root/leanin-core/.lake/build/lib/lean/." "$base_mod/" 2>/dev/null || true
  rm -f "$base_mod/LeanIn/Runtime/Io."*
  bounded_build lake env lean -R "$base_src" -o "$base_mod/LeanIn/Runtime/Io.olean" \
    "$base_src/LeanIn/Runtime/Io.lean" >"$tmp/base-build-io.log" 2>&1 ||
    setup_error "could not compile the base Io module for the compile probe" "$(tail -n 40 "$tmp/base-build-io.log")"

  cat > "$tmp/base-probe-absence.lean" <<'LEAN'
module

import LeanIn.Runtime.Io

open LeanIn.Runtime.Io

#check IoSource
#check FdOwnership
#check IoReady
#check IoSource.adopt
#check IoSource.register
#check IoSource.waitReady
#check IoSource.read
#check IoSource.write
#check IoSource.close
#check IoSource.rawFd?
LEAN
  cat > "$tmp/base-probe-control.lean" <<'LEAN'
module

import LeanIn.Runtime.Io

open LeanIn.Runtime.Io

#check UdpSocket
#check udpBind
#check UdpSocket.localAddr
#check UdpSocket.sendTo
#check UdpSocket.recvFrom
#check UdpSocket.close
LEAN
  bounded_build lake env env LEAN_PATH="$base_mod" lean --stdin -c "$tmp/base-absence-probe.c" \
    < "$tmp/base-probe-absence.lean" >"$tmp/base-probe-absence.out" 2>&1
  rc=$?
  [ "$rc" -ne 0 ] ||
    then_failed "base compile probe unexpectedly elaborated the intended public boundary" \
      "$(head -n 20 "$tmp/base-probe-absence.out")"
  grep -q 'unknownIdentifier' "$tmp/base-probe-absence.out" &&
    grep -q 'IoSource' "$tmp/base-probe-absence.out" ||
    setup_error "base compile probe failed for a reason other than unknown identifier" \
      "$(head -n 30 "$tmp/base-probe-absence.out")"
  bounded_build lake env env LEAN_PATH="$base_mod" lean --stdin -c "$tmp/base-control-probe.c" \
    < "$tmp/base-probe-control.lean" >"$tmp/base-probe-control.out" 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && [ -s "$tmp/base-control-probe.c" ] ||
    setup_error "detector-validity control compile probe failed against the base archive" \
      "$(head -n 30 "$tmp/base-probe-control.out")"
  printf 'pollable-fd-contract|BASE|absent-base-route|commit=%s\n' "$BASE_REVISION"
  exit 3
}

# --- dispatch ------------------------------------------------------------------------------------

if [ "$scenario" = "PARSER" ]; then
  printf 'pollable-fd-contract|PARSER|ok\n'
  exit 0
fi

if [ "$scenario" = "PF9" ]; then
  check_pf9
  exit 0
fi

if [ "$scenario" = "PF10" ]; then
  check_pf10
  exit 0
fi

if [ "$scenario" = "BASE" ]; then
  base_observation 'IoSource|FdOwnership|IoReady|np_uv_ctx_io_|EV_SRC_|SUB_SRC_' 'UdpSocket|np_uv_udp_'
fi

require_python
write_peer_script
build_driver

case "$scenario" in
PF1)
  run_peer_scenario PF1
  check_pf1
  ;;
PF2)
  run_peer_scenario PF2
  check_pf2
  ;;
PF3)
  run_peer_scenario PF3
  check_pf3
  ;;
PF4)
  run_peer_scenario PF4
  check_pf4
  ;;
PF5)
  run_peer_scenario PF5
  check_pf5
  ;;
PF6)
  run_peer_scenario PF6
  check_pf6
  ;;
PF7)
  run_peer_scenario PF7
  check_pf7
  ;;
PF8)
  run_peer_scenario PF8
  check_pf8
  ;;
esac

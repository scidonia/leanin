#!/usr/bin/env bash
# Unix peer-credentials contract: see tests/unix-peer-credentials-contract.md.
#
#   nix develop -c bash tests/unix-peer-credentials-contract.sh BASE
#   nix develop -c bash tests/unix-peer-credentials-contract.sh UPC1
#   nix develop -c bash tests/unix-peer-credentials-contract.sh UPC2
#   nix develop -c bash tests/unix-peer-credentials-contract.sh UPC3
#   nix develop -c bash tests/unix-peer-credentials-contract.sh UPC4
#   nix develop -c bash tests/unix-peer-credentials-contract.sh UPC5
#   nix develop -c bash tests/unix-peer-credentials-contract.sh UPC6
#   nix develop -c bash tests/unix-peer-credentials-contract.sh UPC7
#   nix develop -c bash tests/unix-peer-credentials-contract.sh UPC8
#
# BASE extracts the fixed base revision with `git archive` into a temporary directory and runs an absence
# search, an equivalent-exposure search, and two positive same-search controls on files from that revision;
# it builds nothing and emits no scenario record.
#
# UPC1-UPC7 build the interpreter loader, the LeanIn.Net.Unix / LeanIn.Net.Pipe modules and link objects and
# tcpClient, compile tests/unix-peer-credentials-contract.lean from stdin into a temporary directory, link it
# there with `lake env leanc`, stage exact local Python AF_UNIX / loopback-TCP / FIFO peers inside the
# fixture's temporary directory, and run one scenario under a watchdog. UPC8 compiles public-surface probes
# with `lake env lean` against the built modules and the same loader.
#
# The exit status classifies a run exactly:
#   0   the scenario's Then holds (or UPC8's surface/compile probes hold)
#   1   the scenario's own Then failed: a shape-valid record whose arm/value/cause/field relation disagrees
#       with the peer or expected literal, a malformed/missing driver record, a driver that did not elaborate,
#       a compile probe whose outcome contradicts the public surface, or BASE observed the intended boundary
#       present
#   2   setup only: unknown/missing scenario id, a build/link/loader failure, missing python3, peer staging
#       failure, missing/FIFO/record-file I/O failure, malformed peer record, a driver that exited without a
#       classified record, a failed parser or detector self-control, or a false affirmative control
#   3   BASE confirmed the intended public boundary absent at the fixed base revision; no scenario record
#       was produced
#   124 the subject outlived the bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'unix-peer-credentials-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'unix-peer-credentials-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly BASE_REVISION="02b5feb520ee03e2a33eef7cb38591c84be6e70a"
readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-300}"
readonly RSP=".lake/build/bin/tcpClient.rsp"
readonly DRIVER_SOURCE="tests/unix-peer-credentials-contract.lean"

setup_error() {
  printf 'unix-peer-credentials-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'unix-peer-credentials-contract: THEN FAILED: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

watchdog_expired() { # <what> <detail>...
  printf 'unix-peer-credentials-contract: WATCHDOG EXPIRED: %s did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <what> <detail>...
  printf 'unix-peer-credentials-contract: TERMINATED: %s was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/unix-peer-credentials-contract.sh <BASE|UPC1|UPC2|UPC3|UPC4|UPC5|UPC6|UPC7|UPC8>"
scenario="$1"
case "$scenario" in
BASE | UPC1 | UPC2 | UPC3 | UPC4 | UPC5 | UPC6 | UPC7 | UPC8) : ;;
*) setup_error "unknown scenario '$scenario'" "known: BASE, UPC1, UPC2, UPC3, UPC4, UPC5, UPC6, UPC7, UPC8" ;;
esac

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
peer_pids=()
cleanup() {
  local pid
  for pid in "${peer_pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record grammar, strict parser, self-control -------------------------------------------------

declare -A FIELDS=()
declare -A PEER=()
declare -A SELF=()
declare -a KEYS=()

record_fail() { # <mode then|setup> <what> <detail>
  local mode="$1" what="$2" detail="$3"
  if [ "$mode" = then ]; then
    then_failed "$what: $detail"
  else
    setup_error "$what: $detail"
  fi
}

is_uint() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

map_get() { # <target fields|peer|self> <key>
  local target="$1" key="$2"
  case "$target" in
  fields) printf '%s' "${FIELDS[$key]-}" ;;
  peer) printf '%s' "${PEER[$key]-}" ;;
  self) printf '%s' "${SELF[$key]-}" ;;
  esac
}

map_set() { # <target fields|peer|self> <key> <value>
  local target="$1" key="$2" val="$3"
  case "$target" in
  fields) FIELDS["$key"]="$val" ;;
  peer) PEER["$key"]="$val" ;;
  self) SELF["$key"]="$val" ;;
  esac
}

# parse_exact_into <target fields|peer|self> <record> <prefix> <what> <mode> <key>...
# The record must carry exactly the expected keys in the expected order, each as key=value with a nonempty
# value, a `[A-Za-z][A-Za-z0-9]*` key, no duplicate, no extra field, and the terminal key done=1.
parse_exact_into() {
  local target="$1"
  shift
  local rec="$1" prefix="$2" what="$3" mode="$4"
  shift 4
  local -a keys=("$@")
  case "$target" in
  fields) FIELDS=() ;;
  peer) PEER=() ;;
  self) SELF=() ;;
  *) setup_error "internal parser target is unknown: $target" ;;
  esac
  [[ "$rec" == "$prefix"* ]] ||
    record_fail "$mode" "$what" "record is not prefixed [$prefix]: [$rec]"
  local rest="${rec#"$prefix"}"
  [ -n "$rest" ] || record_fail "$mode" "$what" "record carries no fields: [$rec]"
  local tok key val n=0
  while IFS= read -r tok; do
    [ -n "$tok" ] || record_fail "$mode" "$what" "empty field in record: [$rec]"
    case "$tok" in
    *=*) : ;;
    *) record_fail "$mode" "$what" "field without key=value form: [$tok] (record: [$rec])" ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    case "$key" in
    '' | [!A-Za-z]* | *[!A-Za-z0-9]*) record_fail "$mode" "$what" "malformed field key: [$key] (record: [$rec])" ;;
    esac
    [ -n "$val" ] || record_fail "$mode" "$what" "empty value for field $key (record: [$rec])"
    [ "$n" -lt "${#keys[@]}" ] ||
      record_fail "$mode" "$what" "extra field [$tok] (record: [$rec])"
    [ "$key" = "${keys[$n]}" ] ||
      record_fail "$mode" "$what" "field $((n + 1)) is [$key], expected [${keys[$n]}] (record: [$rec])"
    map_set "$target" "$key" "$val"
    n=$((n + 1))
  done < <(printf '%s\n' "$rest" | tr '|' '\n')
  [ "$n" -eq "${#keys[@]}" ] ||
    record_fail "$mode" "$what" "expected ${#keys[@]} fields, found $n (record: [$rec])"
  [ "$(map_get "$target" done)" = 1 ] ||
    record_fail "$mode" "$what" "terminal done=1 is missing (record: [$rec])"
}

cred_field_names() { # <prefix> — sets CK_CRED CK_UID CK_GID CK_PID CK_CAUSE
  local p="$1"
  if [ -z "$p" ]; then
    CK_CRED=cred CK_UID=uid CK_GID=gid CK_PID=pid CK_CAUSE=cause
  else
    CK_CRED="${p}Cred" CK_UID="${p}Uid" CK_GID="${p}Gid" CK_PID="${p}Pid" CK_CAUSE="${p}Cause"
  fi
}

# cred_outcome_ok <target> <prefix> <what> <mode> — validate one credential outcome group before any assertion.
cred_outcome_ok() {
  local target="$1" p="$2" what="$3" mode="$4"
  local cred uid gid pid cause
  cred_field_names "$p"
  cred="$(map_get "$target" "$CK_CRED")"
  uid="$(map_get "$target" "$CK_UID")"
  gid="$(map_get "$target" "$CK_GID")"
  pid="$(map_get "$target" "$CK_PID")"
  cause="$(map_get "$target" "$CK_CAUSE")"
  case "$cred" in
  ok)
    if ! { is_uint "$uid" && is_uint "$gid" && is_uint "$pid" && [ "$cause" = none ]; }; then
      record_fail "$mode" "$what" "ok arm requires decimal uid/gid/pid and cause=none"
    fi
    ;;
  unsupported)
    if ! { [ "$uid" = none ] && [ "$gid" = none ] && [ "$pid" = none ] && [ "$cause" = none ]; }; then
      record_fail "$mode" "$what" "unsupported arm requires uid=gid=pid=none and cause=none"
    fi
    ;;
  unavailable)
    if ! { [ "$uid" = none ] && [ "$gid" = none ] && [ "$pid" = none ] && [ -n "$cause" ] && [ "$cause" != none ]; }; then
      record_fail "$mode" "$what" "unavailable arm requires uid=gid=pid=none and a nonempty cause other than none"
    fi
    ;;
  *)
    record_fail "$mode" "$what" "unknown credential outcome arm [$cred]"
    ;;
  esac
}

self_test_parser() {
  local prefix='upc|UPC1|' canon='upc|UPC1|cred=ok|uid=1|gid=2|pid=3|cause=none|done=1'
  ( parse_exact_into self "$canon" "$prefix" 'parser self-control' then cred uid gid pid cause done >/dev/null 2>&1
    cred_outcome_ok self '' 'parser self-control' then >/dev/null 2>&1 ) ||
    setup_error "parser self-control rejected a canonical ok record" "record: [$canon]"
  for arm in \
    'cred=unavailable|uid=none|gid=none|pid=none|cause=the connection is closed' \
    'cred=unsupported|uid=none|gid=none|pid=none|cause=none'; do
    local rec="upc|UPC1|${arm}|done=1"
    ( parse_exact_into self "$rec" "$prefix" 'parser self-control' then cred uid gid pid cause done >/dev/null 2>&1
      cred_outcome_ok self '' 'parser self-control' then >/dev/null 2>&1 ) ||
      setup_error "parser self-control rejected a canonical arm record" "record: [$rec]"
  done
  local peer_canon='upcPeer|UPC1|uid=1|gid=2|pid=3|done=1'
  ( parse_exact_into peer "$peer_canon" 'upcPeer|UPC1|' 'parser self-control' setup uid gid pid done >/dev/null 2>&1 ) ||
    setup_error "parser self-control rejected a canonical peer record" "record: [$peer_canon]"

  local bad rec
  for bad in \
    'upc|UPC1|cred=ok|uid=1|pid=3|cause=none|done=1' \
    'upc|UPC1|cred=ok|uid=1|gid=2|pid=3|cause=none|done=1|uid=1' \
    'upc|UPC1|cred=ok|uid=|gid=2|pid=3|cause=none|done=1' \
    'upc|UPC1|cred=ok|uid=1|gid=2|pid=3|cause=none|extra=1|done=1' \
    'upc|UPC1|cred=ok|gid=2|uid=1|pid=3|cause=none|done=1' \
    'upc|UPC1|cred=maybe|uid=1|gid=2|pid=3|cause=none|done=1' \
    'upc|UPC1|cred=ok|uid=none|gid=2|pid=3|cause=none|done=1' \
    'upc|UPC1|cred=unavailable|uid=none|gid=none|pid=none|cause=none|done=1' \
    'upc|UPC1|cred=unsupported|uid=1|gid=none|pid=none|cause=none|done=1' \
    'upc|UPC1|cred=ok|uid=1|gid=2|pid=3|cause=none' \
    'upc|UPC1|cred=ok|uid=1|gid=2|pid=3|cause=none|done=0'; do
    ( parse_exact_into self "$bad" "$prefix" 'parser self-control' then cred uid gid pid cause done >/dev/null 2>&1
      cred_outcome_ok self '' 'parser self-control' then >/dev/null 2>&1 ) >/dev/null 2>&1
    [ "$?" -ne 0 ] || setup_error "parser self-control accepted a malformed driver record" "record: [$bad]"
  done
  for bad in \
    'upcPeer|UPC1|uid=1|gid=2|done=1' \
    'upcPeer|UPC1|uid=1|gid=2|pid=3|done=1|uid=1' \
    'upcPeer|UPC1|uid=1|gid=|pid=3|done=1' \
    'upcPeer|UPC1|uid=1|gid=2|pid=3|done=1|extra=1' \
    'upcPeer|UPC1|gid=2|uid=1|pid=3|done=1' \
    'upcPeer|UPC1|uid=1|gid=2|pid=3|done=0'; do
    ( parse_exact_into peer "$bad" 'upcPeer|UPC1|' 'parser self-control' setup uid gid pid done >/dev/null 2>&1 ) >/dev/null 2>&1
    [ "$?" -ne 0 ] || setup_error "parser self-control accepted a malformed peer record" "record: [$bad]"
  done
}

self_test_parser

# --- BASE selector -------------------------------------------------------------------------------

run_base() {
  command -v git >/dev/null 2>&1 || setup_error "git is absent"
  command -v tar >/dev/null 2>&1 || setup_error "tar is absent"
  command -v grep >/dev/null 2>&1 || setup_error "grep is absent"
  git cat-file -e "${BASE_REVISION}^{commit}" 2>/dev/null ||
    setup_error "fixed base revision is absent: $BASE_REVISION"
  local base_src="$tmp/base-src"
  mkdir -p "$base_src" || setup_error "cannot create the base extraction directory"
  if ! git archive "$BASE_REVISION" 2>"$tmp/base-archive.err" | tar -x -C "$base_src" 2>"$tmp/base-tar.err"; then
    setup_error "could not extract the base revision archive" \
      "$(cat "$tmp/base-archive.err" "$tmp/base-tar.err" 2>/dev/null || true)"
  fi

  note "BASE revision: $BASE_REVISION"
  note "BASE extraction: git archive $BASE_REVISION | tar -x -C <fresh mktemp dir> -> exit 0"

  local absent_file="$tmp/base-absent.txt" absent_rc=0 absent_err="$tmp/base-absent.err"
  ( cd "$base_src" && grep -nE 'PeerCredentials|peerCredentials|pinnedPeerCredentials|SO_PEERCRED|struct ucred|ucred' \
      LeanIn/Net/Unix.lean LeanIn/Runtime/Io.lean LeanIn/Runtime/Net.lean c/netuv.c ) \
    >"$absent_file" 2>"$absent_err" || absent_rc=$?
  note "BASE absence search:"
  note "  cd <base> && grep -nE 'PeerCredentials|peerCredentials|pinnedPeerCredentials|SO_PEERCRED|struct ucred|ucred' LeanIn/Net/Unix.lean LeanIn/Runtime/Io.lean LeanIn/Runtime/Net.lean c/netuv.c"
  note "  exit $absent_rc; $(wc -l <"$absent_file" | tr -d ' ') matching line(s)"
  if [ -s "$absent_file" ]; then
    sed 's/^/    /' "$absent_file" >&2
  fi
  [ -s "$absent_err" ] || true
  if [ "$absent_rc" -eq 0 ]; then
    then_failed "BASE found the intended peer-credential boundary present at the fixed base revision"
  fi
  if [ "$absent_rc" -ne 1 ] || [ -s "$absent_file" ]; then
    setup_error "the absence search did not complete as a clean no-match search" \
      "exit: $absent_rc" "stderr: $(cat "$absent_err" 2>/dev/null || true)"
  fi

  local equiv_file="$tmp/base-equiv.txt" equiv_rc=0 equiv_err="$tmp/base-equiv.err"
  ( cd "$base_src" && grep -rnEi 'peer.*(cred|uid|gid|pid)|ucred|SO_PEERCRED|peerCredential|peer_credential' \
      LeanIn c/netuv.c ) >"$equiv_file" 2>"$equiv_err" || equiv_rc=$?
  local equiv_count
  equiv_count="$(wc -l <"$equiv_file" | tr -d ' ')"
  note "BASE equivalent-exposure search:"
  note "  cd <base> && grep -rnEi 'peer.*(cred|uid|gid|pid)|ucred|SO_PEERCRED|peerCredential|peer_credential' LeanIn c/netuv.c"
  note "  exit $equiv_rc; $equiv_count matching line(s)"
  sed 's/^/    /' "$equiv_file"
  if [ "$equiv_rc" -eq 1 ] || [ "$equiv_count" -eq 0 ]; then
    setup_error "the equivalent-exposure search found the expected base prose line absent" \
      "exit: $equiv_rc" "stderr: $(cat "$equiv_err" 2>/dev/null || true)"
  fi
  if [ "$equiv_rc" -ne 0 ]; then
    setup_error "the equivalent-exposure search failed" "exit: $equiv_rc" \
      "stderr: $(cat "$equiv_err" 2>/dev/null || true)"
  fi
  local expected_prose='LeanIn/Net/Unix.lean:38:names, descriptor passing and peer credential or address properties are likewise outside this route. The'
  if [ "$equiv_count" -ne 1 ] || [ "$(cat "$equiv_file")" != "$expected_prose" ]; then
    then_failed "BASE equivalent-exposure search did not find exactly the one expected prose line at LeanIn/Net/Unix.lean:38" \
      "expected: $expected_prose"
  fi

  local control1_file="$tmp/base-control1.txt" control1_rc=0
  ( cd "$base_src" && grep -nE 'connectPinned|servePinned' LeanIn/Net/Unix.lean ) \
    >"$control1_file" 2>"$tmp/base-control1.err" || control1_rc=$?
  local control1_count
  control1_count="$(wc -l <"$control1_file" | tr -d ' ')"
  note "BASE positive search control 1 (search on files from the extracted base revision):"
  note "  cd <base> && grep -nE 'connectPinned|servePinned' LeanIn/Net/Unix.lean"
  note "  exit $control1_rc; $control1_count matching line(s)"
  [ "$control1_rc" -eq 0 ] && [ "$control1_count" -ge 1 ] ||
    setup_error "BASE positive search control 1 was not positive" \
      "exit: $control1_rc; lines: $control1_count" "$(cat "$tmp/base-control1.err" 2>/dev/null || true)"

  local control2_file="$tmp/base-control2.txt" control2_rc=0
  ( cd "$base_src" && grep -nE 'peerAddr|peer_snapshot' LeanIn/Runtime/Io.lean c/netuv.c ) \
    >"$control2_file" 2>"$tmp/base-control2.err" || control2_rc=$?
  local control2_count
  control2_count="$(wc -l <"$control2_file" | tr -d ' ')"
  note "BASE positive search control 2 (search on files from the extracted base revision):"
  note "  cd <base> && grep -nE 'peerAddr|peer_snapshot' LeanIn/Runtime/Io.lean c/netuv.c"
  note "  exit $control2_rc; $control2_count matching line(s)"
  [ "$control2_rc" -eq 0 ] && [ "$control2_count" -ge 1 ] ||
    setup_error "BASE positive search control 2 was not positive" \
      "exit: $control2_rc; lines: $control2_count" "$(cat "$tmp/base-control2.err" 2>/dev/null || true)"

  note "BASE: intended public peer-credential boundary absent at $BASE_REVISION; absence search empty, one expected equivalent-exposure prose line at LeanIn/Net/Unix.lean:38, and both positive search controls; no scenario record produced"
  exit 3
}

if [ "$scenario" = BASE ]; then
  run_base
fi

# --- host prerequisites and build -----------------------------------------------------------------

for cmd in python3 timeout mkfifo cat wc tr sed grep mktemp; do
  command -v "$cmd" >/dev/null 2>&1 || setup_error "host prerequisite command is absent: $cmd"
done
command -v "${CC:-cc}" >/dev/null 2>&1 || setup_error "C compiler is absent"
[ -f "$DRIVER_SOURCE" ] || setup_error "the driver source is absent: $DRIVER_SOURCE"

driver="$tmp/upcDriver"
loader="$tmp/lp-atomic.so"

build_inputs() {
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  bounded_build lake build tcpClient LeanIn.Net.Pipe LeanIn.Net.Unix >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient, LeanIn.Net.Pipe and LeanIn.Net.Unix targets did not build" \
      "$(tail -n 30 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
}

build_driver() {
  local pipe_obj="$repo_root/.lake/build/ir/LeanIn/Net/Pipe.c.o.export"
  local obj found=0
  bounded_build lake build LeanIn.Net.Unix:o LeanIn.Net.Pipe:o tcpClient >"$tmp/objects.log" 2>&1 ||
    setup_error "the LeanIn.Net.Unix and LeanIn.Net.Pipe link objects did not build" "$(tail -n 20 "$tmp/objects.log")"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  local -a link_extra=()
  for obj in "$repo_root"/.lake/build/ir/LeanIn/Net/Unix*.c.o.export; do
    [ -e "$obj" ] || continue
    found=1
    link_extra+=("$obj")
  done
  [ "$found" -eq 1 ] ||
    setup_error "the Unix-domain module built no link object" \
      "expected $repo_root/.lake/build/ir/LeanIn/Net/Unix.c.o.export"
  [ -f "$pipe_obj" ] || setup_error "missing link input: $pipe_obj" "run: nix develop -c lake build LeanIn.Net.Pipe:o"
  link_extra+=("$pipe_obj")

  bounded_build lake env lean --load-dynlib="$loader" --stdin -c "$tmp/UpcDriver.c" \
    <"$DRIVER_SOURCE" >"$tmp/driver-lean.log" 2>&1
  local rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the driver compile" "$(tail -n 10 "$tmp/driver-lean.log")"
  if [ "$rc" -ne 0 ]; then
    sed -n '1,40p' "$tmp/driver-lean.log" >&2
    then_failed "the driver did not elaborate against the public peer-credential surface"
  fi
  [ -s "$tmp/UpcDriver.c" ] || setup_error "the driver produced no C output" "$tmp/UpcDriver.c is empty"

  bounded_build lake env leanc -o "$driver" "$tmp/UpcDriver.c" "${link_extra[@]}" "@$tmp/link.rsp" \
    >"$tmp/driver-link.log" 2>&1 ||
    setup_error "the driver did not link" "$(tail -n 20 "$tmp/driver-link.log")"
  [ -x "$driver" ] || setup_error "the driver was not produced" "expected $driver to be executable"
}

build_inputs

# --- peer fixtures -------------------------------------------------------------------------------

wait_for_nonempty() { # <file> <what> [attempts]
  local file="$1" what="$2" attempts="${3:-3000}" i
  for ((i = 0; i < attempts; i++)); do
    [ -s "$file" ] && return 0
    sleep 0.02
  done
  setup_error "$what did not produce its record" "file: $file" \
    "$(cat "$tmp"/*.err 2>/dev/null || true)"
}

# start_unix_peer <scenario> <sock> <out> <err> — a local AF_UNIX client that records its effective
# identity and holds the connection open until the driver closes it.
start_unix_peer() {
  local scenario_id="$1" sock="$2" out="$3" err="$4"
  bounded python3 -u -c '
import os, socket, sys, time
scenario, path = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
last = None
for _ in range(3000):
    try:
        s.connect(path)
        last = None
        break
    except OSError as e:
        last = e
        time.sleep(0.01)
if last is not None:
    raise last
print("upcPeer|%s|uid=%d|gid=%d|pid=%d|done=1"
      % (scenario, os.geteuid(), os.getegid(), os.getpid()), flush=True)
while True:
    b = s.recv(4096)
    if not b:
        break
s.close()
' "$scenario_id" "$sock" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

# start_unix_server <scenario> <sock> <ready> <out> <err> — a local AF_UNIX server that signals readiness
# after bind/listen, accepts one connection, records its identity and holds it until the driver closes it.
start_unix_server() {
  local scenario_id="$1" sock="$2" ready="$3" out="$4" err="$5"
  bounded python3 -u -c '
import os, socket, sys
scenario, path, ready = sys.argv[1], sys.argv[2], sys.argv[3]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
open(ready, "w").write("ready\n")
conn, _ = s.accept()
print("upcPeer|%s|uid=%d|gid=%d|pid=%d|done=1"
      % (scenario, os.geteuid(), os.getegid(), os.getpid()), flush=True)
while True:
    b = conn.recv(4096)
    if not b:
        break
conn.close()
s.close()
' "$scenario_id" "$sock" "$ready" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

# start_tcp_peer <ready> <out> <err> — a loopback TCP listener on an ephemeral port that signals its port
# in the ready file, accepts one connection, records its identity and holds it until the driver closes it.
start_tcp_peer() {
  local ready="$1" out="$2" err="$3"
  bounded python3 -u -c '
import os, socket, sys
ready = sys.argv[1]
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
port = s.getsockname()[1]
s.listen(1)
open(ready, "w").write("%d\n" % port)
conn, _ = s.accept()
print("upcPeer|UPC4|uid=%d|gid=%d|pid=%d|done=1"
      % (os.geteuid(), os.getegid(), os.getpid()), flush=True)
while True:
    b = conn.recv(4096)
    if not b:
        break
conn.close()
s.close()
' "$ready" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

# start_fifo_reader <fifo> <ready> <err> — opens and holds the FIFO read end open before the driver is
# launched, then blocks; the fixture kills it on exit.
start_fifo_reader() {
  local fifo="$1" ready="$2" err="$3"
  bounded python3 -u -c '
import os, sys
fifo, ready = sys.argv[1], sys.argv[2]
fd = os.open(fifo, os.O_RDWR)
open(ready, "w").write("ready\n")
os.read(fd, 4096)
' "$fifo" "$ready" >/dev/null 2>"$err" &
  peer_pids+=("$!")
}

read_peer_record() { # <file> <scenario> <what> — fills PEER; a malformed/missing peer record is setup.
  local file="$1" scenario_id="$2" what="$3" content
  wait_for_nonempty "$file" "$what"
  content="$(cat "$file" 2>/dev/null || true)"
  local -a lines=()
  mapfile -t lines <<<"$content"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "$what did not print exactly one upcPeer record line" "output: [$content]"
  parse_exact_into peer "${lines[0]}" "upcPeer|$scenario_id|" "$what" setup uid gid pid done
  is_uint "${PEER[uid]}" || setup_error "$what has a non-decimal uid: [${PEER[uid]}]"
  is_uint "${PEER[gid]}" || setup_error "$what has a non-decimal gid: [${PEER[gid]}]"
  is_uint "${PEER[pid]}" || setup_error "$what has a non-decimal pid: [${PEER[pid]}]"
}

driver_status() { # <what> <rc> <stdout file> <stderr file>
  local what="$1" rc="$2" outfile="$3" errfile="$4" out err
  out="$(cat "$outfile" 2>/dev/null || true)"
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$what" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$what" "stdout: [$out]" "stderr: [$err]" ;;
  *)
    setup_error "$what exited $rc without a classified record" \
      "stdout: [$out]" "stderr: [$err]"
    ;;
  esac
}

# --- driver record keys, validation, and parsing -------------------------------------------------

expected_driver_keys() {
  KEYS=()
  case "$1" in
  UPC1) KEYS=(cred uid gid pid cause done) ;;
  UPC2)
    KEYS=(outCred outUid outGid outPid outCause
          ctlCred ctlUid ctlGid ctlPid ctlCause done)
    ;;
  UPC3)
    KEYS=(preCloseCred preCloseUid preCloseGid preClosePid preCloseCause
          postCloseCred postCloseUid postCloseGid postClosePid postCloseCause
          freshCred freshUid freshGid freshPid freshCause
          oldAfterFreshCred oldAfterFreshUid oldAfterFreshGid oldAfterFreshPid oldAfterFreshCause
          done)
    ;;
  UPC4)
    KEYS=(tcpCred tcpUid tcpGid tcpPid tcpCause
          ctlCred ctlUid ctlGid ctlPid ctlCause done)
    ;;
  UPC5)
    KEYS=(selfCred selfUid selfGid selfPid selfCause
          ctlCred ctlUid ctlGid ctlPid ctlCause done)
    ;;
  UPC6)
    KEYS=(preCloseCred preCloseUid preCloseGid preClosePid preCloseCause preThrew
          postCloseCred postCloseUid postCloseGid postClosePid postCloseCause postThrew
          done)
    ;;
  UPC7)
    KEYS=(ownerWorker foreignLane crossExecLane
          cred uid gid pid cause
          foreignAttempt foreignKind foreignText
          crossAttempt crossKind crossText done)
    ;;
  *) setup_error "no driver record grammar for $1" ;;
  esac
}

validate_driver_fields() {
  local id="$1" p tag k
  case "$id" in
  UPC1)
    cred_outcome_ok fields "" "the UPC1 driver record" then
    ;;
  UPC2)
    cred_outcome_ok fields "out" "the UPC2 driver record" then
    cred_outcome_ok fields "ctl" "the UPC2 driver record" then
    ;;
  UPC3)
    for p in preClose postClose fresh oldAfterFresh; do
      cred_outcome_ok fields "$p" "the UPC3 driver record" then
    done
    ;;
  UPC4)
    for p in tcp ctl; do
      cred_outcome_ok fields "$p" "the UPC4 driver record" then
    done
    ;;
  UPC5)
    for p in self ctl; do
      cred_outcome_ok fields "$p" "the UPC5 driver record" then
    done
    ;;
  UPC6)
    for p in preClose postClose; do
      cred_outcome_ok fields "$p" "the UPC6 driver record" then
    done
    for k in preThrew postThrew; do
      case "${FIELDS[$k]}" in yes | no) : ;; *) then_failed "the UPC6 driver record has $k=[${FIELDS[$k]}]" ;; esac
    done
    ;;
  UPC7)
    cred_outcome_ok fields "" "the UPC7 driver record" then
    for k in ownerWorker foreignLane crossExecLane; do
      is_uint "${FIELDS[$k]}" ||
        then_failed "the UPC7 driver record has non-decimal $k=[${FIELDS[$k]}]"
    done
    for tag in foreign cross; do
      case "${FIELDS[${tag}Attempt]}" in
      refused)
        [ "${FIELDS[${tag}Kind]}" != none ] && [ "${FIELDS[${tag}Text]}" != none ] ||
          then_failed "the UPC7 driver record's $tag refusal lacks a kind or text"
        ;;
      ok | missing)
        [ "${FIELDS[${tag}Kind]}" = none ] && [ "${FIELDS[${tag}Text]}" = none ] ||
          then_failed "the UPC7 driver record's $tag $tagAttempt carries unexpected kind/text"
        ;;
      *) then_failed "the UPC7 driver record has unknown ${tag}Attempt=[${FIELDS[${tag}Attempt]}]" ;;
      esac
    done
    ;;
  esac
}

read_driver_record() { # <recfile> <scenario>
  local recfile="$1" id="$2" content
  [ -f "$recfile" ] ||
    then_failed "$id: the driver wrote no record file ($recfile)"
  content="$(cat "$recfile" 2>/dev/null || true)"
  [ -n "$content" ] ||
    then_failed "$id: the driver record file is empty ($recfile)"
  local -a lines=()
  mapfile -t lines <<<"$content"
  [ "${#lines[@]}" -eq 1 ] ||
    then_failed "$id: the driver wrote more than one record line" "content: [$content]"
  expected_driver_keys "$id"
  parse_exact_into fields "${lines[0]}" "upc|$id|" "the $id driver record" then "${KEYS[@]}"
  validate_driver_fields "$id"
}

expect_field() { # <key> <expected> <what> <record>
  local key="$1" expected="$2" what="$3" rec="$4"
  [ "${FIELDS[$key]}" = "$expected" ] ||
    then_failed "$what: $key is [${FIELDS[$key]}], expected [$expected] (record: $rec)"
}

expect_bool_field() { # <key> <expected> <what> <record>
  expect_field "$1" "$2" "$3" "$4"
}

# --- scenarios -----------------------------------------------------------------------------------

run_driver_capture() { # <scenario> <args...> — runs the driver to the standard record file, returns nothing
  local id="$1"
  shift
  peer_record_stdout="$tmp/$id.driver.out"
  peer_record_stderr="$tmp/$id.driver.err"
  bounded "$driver" "$id" "$tmp/$id.record" "$@" >"$peer_record_stdout" 2>"$peer_record_stderr"
  driver_status "the $id driver" "$?" "$peer_record_stdout" "$peer_record_stderr"
}

upc1() {
  local sock="$tmp/upc1.sock"
  local peer_out="$tmp/upc1.peer" peer_err="$tmp/upc1.peer.err" rec
  build_driver
  start_unix_peer UPC1 "$sock" "$peer_out" "$peer_err"
  run_driver_capture UPC1 "$sock"
  read_driver_record "$tmp/UPC1.record" UPC1
  read_peer_record "$peer_out" UPC1 "the UPC1 peer"
  local peer_uid="${PEER[uid]}" peer_gid="${PEER[gid]}" peer_pid="${PEER[pid]}"
  [ "${FIELDS[cred]}" = ok ] ||
    then_failed "UPC1: cred is [${FIELDS[cred]}], expected [ok] (record has uid=${FIELDS[uid]} gid=${FIELDS[gid]} pid=${FIELDS[pid]})"
  [ "${FIELDS[cause]}" = none ] ||
    then_failed "UPC1: cause is [${FIELDS[cause]}], expected [none]"
  [ "${FIELDS[uid]}" = "$peer_uid" ] ||
    then_failed "UPC1: uid is [${FIELDS[uid]}], expected the peer record's uid [$peer_uid]"
  [ "${FIELDS[gid]}" = "$peer_gid" ] ||
    then_failed "UPC1: gid is [${FIELDS[gid]}], expected the peer record's gid [$peer_gid]"
  [ "${FIELDS[pid]}" = "$peer_pid" ] ||
    then_failed "UPC1: pid is [${FIELDS[pid]}], expected the peer record's pid [$peer_pid]"
  note "UPC1 ok: cred=ok uid=${FIELDS[uid]} gid=${FIELDS[gid]} pid=${FIELDS[pid]} bound to peer uid=$peer_uid gid=$peer_gid pid=$peer_pid"
}

upc2() {
  local server_path="$tmp/upc2-server.sock" listener_path="$tmp/upc2-listener.sock"
  local server_ready="$tmp/upc2-server.ready"
  local server_out="$tmp/upc2-server.peer" server_err="$tmp/upc2-server.peer.err"
  local ctl_out="$tmp/upc2-ctl.peer" ctl_err="$tmp/upc2-ctl.peer.err"
  build_driver
  start_unix_server UPC2 "$server_path" "$server_ready" "$server_out" "$server_err"
  wait_for_nonempty "$server_ready" "the UPC2 server peer readiness"
  start_unix_peer UPC2 "$listener_path" "$ctl_out" "$ctl_err"
  run_driver_capture UPC2 "$server_path" "$listener_path"
  read_driver_record "$tmp/UPC2.record" UPC2
  read_peer_record "$server_out" UPC2 "the UPC2 server peer"
  local s_uid="${PEER[uid]}" s_gid="${PEER[gid]}" s_pid="${PEER[pid]}"
  read_peer_record "$ctl_out" UPC2 "the UPC2 control peer"
  local c_uid="${PEER[uid]}" c_gid="${PEER[gid]}" c_pid="${PEER[pid]}"
  [ "$s_pid" != "$c_pid" ] ||
    setup_error "UPC2 premise failed: the two distinct Python peer processes reported the same pid [$s_pid]"
  [ "${FIELDS[outCred]}" = ok ] ||
    then_failed "UPC2: outbound cred is [${FIELDS[outCred]}], expected [ok]"
  [ "${FIELDS[outCause]}" = none ] ||
    then_failed "UPC2: outbound cause is [${FIELDS[outCause]}], expected [none]"
  [ "${FIELDS[outUid]}" = "$s_uid" ] ||
    then_failed "UPC2: outbound uid is [${FIELDS[outUid]}], expected server uid [$s_uid]"
  [ "${FIELDS[outGid]}" = "$s_gid" ] ||
    then_failed "UPC2: outbound gid is [${FIELDS[outGid]}], expected server gid [$s_gid]"
  [ "${FIELDS[outPid]}" = "$s_pid" ] ||
    then_failed "UPC2: outbound pid is [${FIELDS[outPid]}], expected server pid [$s_pid]"
  [ "${FIELDS[ctlCred]}" = ok ] ||
    then_failed "UPC2: control cred is [${FIELDS[ctlCred]}], expected [ok]"
  [ "${FIELDS[ctlCause]}" = none ] ||
    then_failed "UPC2: control cause is [${FIELDS[ctlCause]}], expected [none]"
  [ "${FIELDS[ctlUid]}" = "$c_uid" ] ||
    then_failed "UPC2: control uid is [${FIELDS[ctlUid]}], expected control peer uid [$c_uid]"
  [ "${FIELDS[ctlGid]}" = "$c_gid" ] ||
    then_failed "UPC2: control gid is [${FIELDS[ctlGid]}], expected control peer gid [$c_gid]"
  [ "${FIELDS[ctlPid]}" = "$c_pid" ] ||
    then_failed "UPC2: control pid is [${FIELDS[ctlPid]}], expected control peer pid [$c_pid]"
  [ "${FIELDS[outPid]}" != "${FIELDS[ctlPid]}" ] ||
    then_failed "UPC2: outbound pid and control pid are equal [${FIELDS[outPid]}] despite distinct peers"
  note "UPC2 ok: outbound bound to server uid=$s_uid gid=$s_gid pid=$s_pid; control bound to peer uid=$c_uid gid=$c_gid pid=$c_pid"
}

upc3() {
  local sock="$tmp/upc3.sock"
  local a_out="$tmp/upc3-a.peer" a_err="$tmp/upc3-a.peer.err"
  local b_out="$tmp/upc3-b.peer" b_err="$tmp/upc3-b.peer.err"
  build_driver
  start_unix_peer UPC3 "$sock" "$a_out" "$a_err"
  local drv_out="$tmp/UPC3.driver.out" drv_err="$tmp/UPC3.driver.err" drv_rc=0 drv_pid
  bounded "$driver" UPC3 "$tmp/UPC3.record" "$sock" >"$drv_out" 2>"$drv_err" &
  drv_pid=$!
  peer_pids+=("$drv_pid")
  wait_for_nonempty "$a_out" "the UPC3 peer A connection"
  start_unix_peer UPC3 "$sock" "$b_out" "$b_err"
  wait "$drv_pid" || drv_rc=$?
  driver_status "the UPC3 driver" "$drv_rc" "$drv_out" "$drv_err"
  read_driver_record "$tmp/UPC3.record" UPC3
  read_peer_record "$a_out" UPC3 "the UPC3 peer A"
  local a_uid="${PEER[uid]}" a_gid="${PEER[gid]}" a_pid="${PEER[pid]}"
  read_peer_record "$b_out" UPC3 "the UPC3 peer B"
  local b_uid="${PEER[uid]}" b_gid="${PEER[gid]}" b_pid="${PEER[pid]}"
  [ "$a_pid" != "$b_pid" ] ||
    setup_error "UPC3 premise failed: peer A and peer B reported the same pid [$a_pid]"
  [ "${FIELDS[preCloseCred]}" = ok ] ||
    then_failed "UPC3: preClose cred is [${FIELDS[preCloseCred]}], expected [ok]"
  [ "${FIELDS[preCloseCause]}" = none ] ||
    then_failed "UPC3: preClose cause is [${FIELDS[preCloseCause]}], expected [none]"
  [ "${FIELDS[preCloseUid]}" = "$a_uid" ] ||
    then_failed "UPC3: preClose uid is [${FIELDS[preCloseUid]}], expected peer A uid [$a_uid]"
  [ "${FIELDS[preCloseGid]}" = "$a_gid" ] ||
    then_failed "UPC3: preClose gid is [${FIELDS[preCloseGid]}], expected peer A gid [$a_gid]"
  [ "${FIELDS[preClosePid]}" = "$a_pid" ] ||
    then_failed "UPC3: preClose pid is [${FIELDS[preClosePid]}], expected peer A pid [$a_pid]"
  [ "${FIELDS[postCloseCred]}" = unavailable ] ||
    then_failed "UPC3: postClose cred is [${FIELDS[postCloseCred]}], expected [unavailable]"
  expect_field postCloseUid none "UPC3 postClose" "$tmp/UPC3.record"
  expect_field postCloseGid none "UPC3 postClose" "$tmp/UPC3.record"
  expect_field postClosePid none "UPC3 postClose" "$tmp/UPC3.record"
  expect_field postCloseCause "the connection is closed" "UPC3 postClose" "$tmp/UPC3.record"
  [ "${FIELDS[freshCred]}" = ok ] ||
    then_failed "UPC3: fresh cred is [${FIELDS[freshCred]}], expected [ok]"
  [ "${FIELDS[freshCause]}" = none ] ||
    then_failed "UPC3: fresh cause is [${FIELDS[freshCause]}], expected [none]"
  [ "${FIELDS[freshUid]}" = "$b_uid" ] ||
    then_failed "UPC3: fresh uid is [${FIELDS[freshUid]}], expected peer B uid [$b_uid]"
  [ "${FIELDS[freshGid]}" = "$b_gid" ] ||
    then_failed "UPC3: fresh gid is [${FIELDS[freshGid]}], expected peer B gid [$b_gid]"
  [ "${FIELDS[freshPid]}" = "$b_pid" ] ||
    then_failed "UPC3: fresh pid is [${FIELDS[freshPid]}], expected peer B pid [$b_pid]"
  [ "${FIELDS[oldAfterFreshCred]}" = unavailable ] ||
    then_failed "UPC3: oldAfterFresh cred is [${FIELDS[oldAfterFreshCred]}], expected [unavailable]"
  expect_field oldAfterFreshUid none "UPC3 oldAfterFresh" "$tmp/UPC3.record"
  expect_field oldAfterFreshGid none "UPC3 oldAfterFresh" "$tmp/UPC3.record"
  expect_field oldAfterFreshPid none "UPC3 oldAfterFresh" "$tmp/UPC3.record"
  expect_field oldAfterFreshCause "the connection is closed" "UPC3 oldAfterFresh" "$tmp/UPC3.record"
  note "UPC3 ok: preClose bound to peer A pid=$a_pid; postClose unavailable exact closed cause; fresh bound to peer B pid=$b_pid; oldAfterFresh unavailable exact closed cause"
}

upc4() {
  local tcp_ready="$tmp/upc4.tcp.ready" tcp_out="$tmp/upc4.tcp.peer" tcp_err="$tmp/upc4.tcp.peer.err"
  local sock="$tmp/upc4.sock" ctl_out="$tmp/upc4.ctl.peer" ctl_err="$tmp/upc4.ctl.peer.err"
  build_driver
  start_tcp_peer "$tcp_ready" "$tcp_out" "$tcp_err"
  wait_for_nonempty "$tcp_ready" "the UPC4 TCP peer readiness"
  local port
  port="$(cat "$tcp_ready")"
  is_uint "$port" && [ "$port" -gt 0 ] ||
    setup_error "the UPC4 TCP peer reported an invalid port: [$port]"
  start_unix_peer UPC4 "$sock" "$ctl_out" "$ctl_err"
  run_driver_capture UPC4 "$port" "$sock"
  read_driver_record "$tmp/UPC4.record" UPC4
  read_peer_record "$tcp_out" UPC4 "the UPC4 TCP peer"
  read_peer_record "$ctl_out" UPC4 "the UPC4 AF_UNIX control peer"
  local c_uid="${PEER[uid]}" c_gid="${PEER[gid]}" c_pid="${PEER[pid]}"
  [ "${FIELDS[tcpCred]}" = unavailable ] ||
    then_failed "UPC4: tcpCred is [${FIELDS[tcpCred]}], expected [unavailable]"
  expect_field tcpUid none "UPC4 tcp" "$tmp/UPC4.record"
  expect_field tcpGid none "UPC4 tcp" "$tmp/UPC4.record"
  expect_field tcpPid none "UPC4 tcp" "$tmp/UPC4.record"
  expect_field tcpCause "SO_PEERCRED: no captured credential snapshot for this connection (errno 0)" \
    "UPC4 tcp" "$tmp/UPC4.record"
  [ "${FIELDS[ctlCred]}" = ok ] ||
    then_failed "UPC4: AF_UNIX control cred is [${FIELDS[ctlCred]}], expected [ok]"
  [ "${FIELDS[ctlCause]}" = none ] ||
    then_failed "UPC4: AF_UNIX control cause is [${FIELDS[ctlCause]}], expected [none]"
  [ "${FIELDS[ctlUid]}" = "$c_uid" ] ||
    then_failed "UPC4: AF_UNIX control uid is [${FIELDS[ctlUid]}], expected [$c_uid]"
  [ "${FIELDS[ctlGid]}" = "$c_gid" ] ||
    then_failed "UPC4: AF_UNIX control gid is [${FIELDS[ctlGid]}], expected [$c_gid]"
  [ "${FIELDS[ctlPid]}" = "$c_pid" ] ||
    then_failed "UPC4: AF_UNIX control pid is [${FIELDS[ctlPid]}], expected [$c_pid]"
  note "UPC4 ok: TCP unavailable missing-snapshot cause; AF_UNIX control bound to peer pid=$c_pid"
}

upc5() {
  local sock="$tmp/upc5.sock" ctl_out="$tmp/upc5.ctl.peer" ctl_err="$tmp/upc5.ctl.peer.err"
  local fifo="$tmp/upc5.stdout.fifo" fifo_ready="$tmp/upc5.fifo.ready" fifo_err="$tmp/upc5.fifo.err"
  build_driver
  mkfifo "$fifo" || setup_error "could not create the UPC5 FIFO: $fifo"
  start_fifo_reader "$fifo" "$fifo_ready" "$fifo_err"
  wait_for_nonempty "$fifo_ready" "the UPC5 FIFO reader readiness"
  start_unix_peer UPC5 "$sock" "$ctl_out" "$ctl_err"
  local out="$tmp/UPC5.driver.out" err="$tmp/UPC5.driver.err" rc=0
  : >"$out"
  bounded "$driver" UPC5 "$tmp/UPC5.record" "$sock" >"$fifo" 2>"$err" || rc=$?
  driver_status "the UPC5 driver" "$rc" "$out" "$err"
  read_driver_record "$tmp/UPC5.record" UPC5
  read_peer_record "$ctl_out" UPC5 "the UPC5 AF_UNIX control peer"
  local c_uid="${PEER[uid]}" c_gid="${PEER[gid]}" c_pid="${PEER[pid]}"
  [ "${FIELDS[selfCred]}" = unavailable ] ||
    then_failed "UPC5: selfCred is [${FIELDS[selfCred]}], expected [unavailable]"
  expect_field selfUid none "UPC5 self" "$tmp/UPC5.record"
  expect_field selfGid none "UPC5 self" "$tmp/UPC5.record"
  expect_field selfPid none "UPC5 self" "$tmp/UPC5.record"
  local self_cause="${FIELDS[selfCause]}"
  local cause_re='^SO_PEERCRED getsockopt failed with errno [0-9]+$'
  [[ "$self_cause" =~ $cause_re ]] ||
    then_failed "UPC5: selfCause is [$self_cause], expected the getsockopt-failure form [$cause_re]"
  [ "${FIELDS[ctlCred]}" = ok ] ||
    then_failed "UPC5: AF_UNIX control cred is [${FIELDS[ctlCred]}], expected [ok]"
  [ "${FIELDS[ctlCause]}" = none ] ||
    then_failed "UPC5: AF_UNIX control cause is [${FIELDS[ctlCause]}], expected [none]"
  [ "${FIELDS[ctlUid]}" = "$c_uid" ] ||
    then_failed "UPC5: AF_UNIX control uid is [${FIELDS[ctlUid]}], expected [$c_uid]"
  [ "${FIELDS[ctlGid]}" = "$c_gid" ] ||
    then_failed "UPC5: AF_UNIX control gid is [${FIELDS[ctlGid]}], expected [$c_gid]"
  [ "${FIELDS[ctlPid]}" = "$c_pid" ] ||
    then_failed "UPC5: AF_UNIX control pid is [${FIELDS[ctlPid]}], expected [$c_pid]"
  note "UPC5 ok: FIFO self stdout unavailable with cause [$self_cause]; AF_UNIX control bound to peer pid=$c_pid"
}

upc6() {
  local sock="$tmp/upc6.sock" peer_out="$tmp/upc6.peer" peer_err="$tmp/upc6.peer.err"
  build_driver
  start_unix_peer UPC6 "$sock" "$peer_out" "$peer_err"
  run_driver_capture UPC6 "$sock"
  read_driver_record "$tmp/UPC6.record" UPC6
  read_peer_record "$peer_out" UPC6 "the UPC6 peer"
  local p_uid="${PEER[uid]}" p_gid="${PEER[gid]}" p_pid="${PEER[pid]}"
  [ "${FIELDS[preCloseCred]}" = ok ] ||
    then_failed "UPC6: preClose cred is [${FIELDS[preCloseCred]}], expected [ok]"
  [ "${FIELDS[preCloseCause]}" = none ] ||
    then_failed "UPC6: preClose cause is [${FIELDS[preCloseCause]}], expected [none]"
  [ "${FIELDS[preCloseUid]}" = "$p_uid" ] ||
    then_failed "UPC6: preClose uid is [${FIELDS[preCloseUid]}], expected peer uid [$p_uid]"
  [ "${FIELDS[preCloseGid]}" = "$p_gid" ] ||
    then_failed "UPC6: preClose gid is [${FIELDS[preCloseGid]}], expected peer gid [$p_gid]"
  [ "${FIELDS[preClosePid]}" = "$p_pid" ] ||
    then_failed "UPC6: preClose pid is [${FIELDS[preClosePid]}], expected peer pid [$p_pid]"
  expect_field preThrew no "UPC6 preClose" "$tmp/UPC6.record"
  [ "${FIELDS[postCloseCred]}" = unavailable ] ||
    then_failed "UPC6: postClose cred is [${FIELDS[postCloseCred]}], expected [unavailable]"
  expect_field postCloseUid none "UPC6 postClose" "$tmp/UPC6.record"
  expect_field postCloseGid none "UPC6 postClose" "$tmp/UPC6.record"
  expect_field postClosePid none "UPC6 postClose" "$tmp/UPC6.record"
  expect_field postCloseCause "the connection is closed" "UPC6 postClose" "$tmp/UPC6.record"
  expect_field postThrew no "UPC6 postClose" "$tmp/UPC6.record"
  note "UPC6 ok: owner pinned preClose bound to peer pid=$p_pid with preThrew=no; postClose typed unavailable closed cause with postThrew=no"
}

upc7() {
  local owner_sock="$tmp/upc7-owner.sock" foreign_sock="$tmp/upc7-foreign.sock" cross_sock="$tmp/upc7-cross.sock"
  local owner_out="$tmp/upc7-owner.peer" owner_err="$tmp/upc7-owner.peer.err"
  local foreign_out="$tmp/upc7-foreign.peer" foreign_err="$tmp/upc7-foreign.peer.err"
  local cross_out="$tmp/upc7-cross.peer" cross_err="$tmp/upc7-cross.peer.err"
  build_driver
  start_unix_peer UPC7 "$owner_sock" "$owner_out" "$owner_err"
  start_unix_peer UPC7 "$foreign_sock" "$foreign_out" "$foreign_err"
  start_unix_peer UPC7 "$cross_sock" "$cross_out" "$cross_err"
  run_driver_capture UPC7 "$owner_sock" "$foreign_sock" "$cross_sock"
  read_driver_record "$tmp/UPC7.record" UPC7
  read_peer_record "$owner_out" UPC7 "the UPC7 owner peer"
  local o_uid="${PEER[uid]}" o_gid="${PEER[gid]}" o_pid="${PEER[pid]}"
  read_peer_record "$foreign_out" UPC7 "the UPC7 foreign-attempt peer"
  read_peer_record "$cross_out" UPC7 "the UPC7 cross-executor peer"
  local owner_worker="${FIELDS[ownerWorker]}" foreign_lane="${FIELDS[foreignLane]}"
  local cross_lane="${FIELDS[crossExecLane]}"
  local foreign_expected="PinnedConn.peerCredentials: the step is firing on worker ${foreign_lane}, not the connection's owner worker ${owner_worker} (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)"
  local cross_expected="PinnedConn.peerCredentials: the step is firing on worker ${cross_lane}, not the connection's owner worker ${owner_worker} (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)"
  [ "${FIELDS[cred]}" = ok ] ||
    then_failed "UPC7: owner cred is [${FIELDS[cred]}], expected [ok]"
  [ "${FIELDS[cause]}" = none ] ||
    then_failed "UPC7: owner cause is [${FIELDS[cause]}], expected [none]"
  [ "${FIELDS[uid]}" = "$o_uid" ] ||
    then_failed "UPC7: owner uid is [${FIELDS[uid]}], expected owner peer uid [$o_uid]"
  [ "${FIELDS[gid]}" = "$o_gid" ] ||
    then_failed "UPC7: owner gid is [${FIELDS[gid]}], expected owner peer gid [$o_gid]"
  [ "${FIELDS[pid]}" = "$o_pid" ] ||
    then_failed "UPC7: owner pid is [${FIELDS[pid]}], expected owner peer pid [$o_pid]"
  [ "${FIELDS[foreignAttempt]}" = refused ] ||
    then_failed "UPC7: foreignAttempt is [${FIELDS[foreignAttempt]}], expected [refused]"
  expect_field foreignKind userError "UPC7 foreign" "$tmp/UPC7.record"
  [ "${FIELDS[foreignText]}" = "$foreign_expected" ] ||
    then_failed "UPC7: foreign refusal text does not equal the whole expected sentence" \
      "actual:   [${FIELDS[foreignText]}]" "expected: [$foreign_expected]"
  [ "${FIELDS[crossAttempt]}" = refused ] ||
    then_failed "UPC7: crossAttempt is [${FIELDS[crossAttempt]}], expected [refused]"
  expect_field crossKind userError "UPC7 cross" "$tmp/UPC7.record"
  [ "${FIELDS[crossText]}" = "$cross_expected" ] ||
    then_failed "UPC7: cross-executor refusal text does not equal the whole expected sentence" \
      "actual:   [${FIELDS[crossText]}]" "expected: [$cross_expected]"
  note "UPC7 ok: owner bound pid=$o_pid; foreign worker $foreign_lane and cross-executor worker $cross_lane refused with exact userError sentences"
}

upc8() {
  # Build the modules and loader; compile the positive, negative and control probes independently.
  local pos="$tmp/upc8-positive.lean" neg="$tmp/upc8-negative.lean" ctl="$tmp/upc8-control.lean"
  cat >"$pos" <<'LEAN'
import LeanIn.Net.Unix

open LeanIn.Net.Unix

private def construct (u g p : UInt32) : PeerCredentials :=
  { uid := u, gid := g, pid := p }

private def uidOf (c : PeerCredentials) : UInt32 := c.uid
private def gidOf (c : PeerCredentials) : UInt32 := c.gid
private def pidOf (c : PeerCredentials) : UInt32 := c.pid

private def errorArm : PeerCredentialsError → String
  | .unsupported => "unsupported"
  | .unavailable cause => cause

example : LeanIn.Runtime.Conn → LeanIn.Task.EAsync PeerCredentialsError PeerCredentials :=
  LeanIn.Net.Unix.peerCredentials

example : LeanIn.Runtime.PinnedConn →
    LeanIn.Runtime.Pinned (Except PeerCredentialsError PeerCredentials) :=
  LeanIn.Net.Unix.pinnedPeerCredentials

private def reprOf (c : PeerCredentials) : Std.Format := repr c
private def eqOf (a b : PeerCredentials) : Bool := a == b
private def decEqOf (a b : PeerCredentials) : Bool := decide (a = b)

example : Repr PeerCredentials := inferInstance
example : BEq PeerCredentials := inferInstance
example : DecidableEq PeerCredentials := inferInstance
LEAN
  cat >"$neg" <<'LEAN'
import LeanIn.Net.Unix
#synth Inhabited LeanIn.Net.Unix.PeerCredentials
#check (default : LeanIn.Net.Unix.PeerCredentials)
LEAN
  cat >"$ctl" <<'LEAN'
#synth Inhabited UInt32
#check (default : UInt32)
LEAN

  local pos_rc=0 neg_rc=0 ctl_rc=0
  bounded_build lake env lean --load-dynlib="$loader" "$pos" >"$tmp/upc8-positive.log" 2>&1 || pos_rc=$?
  [ "$pos_rc" -eq 124 ] && watchdog_expired "the UPC8 positive compile probe" "$(tail -n 10 "$tmp/upc8-positive.log")"
  if [ "$pos_rc" -ne 0 ]; then
    sed -n '1,40p' "$tmp/upc8-positive.log" >&2
    then_failed "UPC8: the positive public-surface probe did not compile"
  fi
  bounded_build lake env lean --load-dynlib="$loader" "$neg" >"$tmp/upc8-negative.log" 2>&1 || neg_rc=$?
  [ "$neg_rc" -eq 124 ] && watchdog_expired "the UPC8 negative compile probe" "$(tail -n 10 "$tmp/upc8-negative.log")"
  if [ "$neg_rc" -eq 0 ]; then
    then_failed "UPC8: the negative probe elaborated Inhabited/default PeerCredentials; no default identity must be supplied"
  fi
  local neg_log
  neg_log="$(cat "$tmp/upc8-negative.log")"
  case "$neg_log" in
  *Inhabited*) : ;;
  *) then_failed "UPC8: the negative probe diagnostic does not name Inhabited" "diagnostics: [$neg_log]" ;;
  esac
  case "$neg_log" in
  *PeerCredentials*) : ;;
  *) then_failed "UPC8: the negative probe diagnostic does not name PeerCredentials" "diagnostics: [$neg_log]" ;;
  esac
  bounded_build lake env lean "$ctl" >"$tmp/upc8-control.log" 2>&1 || ctl_rc=$?
  [ "$ctl_rc" -eq 124 ] && watchdog_expired "the UPC8 affirmative control compile probe" "$(tail -n 10 "$tmp/upc8-control.log")"
  if [ "$ctl_rc" -ne 0 ]; then
    setup_error "UPC8 affirmative same-detector control failed to elaborate Inhabited/default UInt32" \
      "$(tail -n 20 "$tmp/upc8-control.log")"
  fi
  note "UPC8 ok: positive surface probe exit 0; negative no-default probe exit $neg_rc naming Inhabited and PeerCredentials; control probe exit 0"
}

case "$scenario" in
UPC1) upc1 ;;
UPC2) upc2 ;;
UPC3) upc3 ;;
UPC4) upc4 ;;
UPC5) upc5 ;;
UPC6) upc6 ;;
UPC7) upc7 ;;
UPC8)
  # UPC8 compiles probes only; it needs the modules and loader, not the linked driver.
  upc8
  ;;
esac

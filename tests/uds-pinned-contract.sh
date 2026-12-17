#!/usr/bin/env bash
# Pinned Unix-domain connect and promotion-compatibility contract: see tests/uds-pinned-contract.md.
#
#   nix develop -c bash tests/uds-pinned-contract.sh UP1
#   nix develop -c bash tests/uds-pinned-contract.sh UP2
#   nix develop -c bash tests/uds-pinned-contract.sh UP3
#   nix develop -c bash tests/uds-pinned-contract.sh UP4
#   nix develop -c bash tests/uds-pinned-contract.sh UP5
#   nix develop -c bash tests/uds-pinned-contract.sh UP6
#
# The fixture builds the link objects it consumes — the `:o` facet of the Unix-domain module and of the pipe
# module, which building the modules themselves does not produce — together with the tcpClient target, compiles a
# temporary native driver from stdin against the built tree (with the AtomicUInt64 interpreter library loaded),
# and links it through the tcpClient link response file after removing that executable's own root object and
# appending the objects of the modules tcpClient does not import. The scenario's route probe runs before those
# object-facet builds, so a tree without the route reports its absence (status 3) rather than a missing object;
# the builds are the driver run's own setup, not product behaviour. No tracked executable and no Lake target is
# added.
#
# Every local peer is a Python AF_UNIX socket in the fixture's temporary directory. No assertion reads a live
# clock, and a watchdog only bounds a hang.
#
# The exit status classifies a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (a field the outcome names is missing or reports the other value, a peer
#       fixture that could not complete its side, or the driver did not elaborate after the route probe accepted
#       the public route)
#   2   setup only (no scenario id or an unknown one, a target or the interpreter library that did not build, a
#       missing link input, a driver that did not link, a fixture setup failure reported by the driver, a run
#       that exited without a classified record, a premise the scenario cannot express, or a false affirmative
#       control)
#   3   the intended public route is absent at this revision (no LeanIn.Net.Unix module, or a module without the
#       probe's route names): the driver produced no record, so nothing was asserted
#   124 the subject outlived the bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'uds-pinned-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-300}"
readonly RSP=".lake/build/bin/tcpClient.rsp"

setup_error() {
  printf 'uds-pinned-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <what> <detail>...
  printf 'uds-pinned-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <what> <detail>...
  printf 'uds-pinned-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# driver_status <what> <rc> <stdout> <stderr file> — a zero driver exit is the only one whose record the
# scenario asserts. 124 and 137 are reported apart; 2 is the driver's own fixture setup failure; any other exit
# produced no classified record, so it never reached the scenario's assertion and is a setup failure.
driver_status() {
  local what="$1" rc="$2" out="$3" errfile="$4" err
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$what" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$what" "stdout: [$out]" "stderr: [$err]" ;;
  2)
    setup_error "$what reported a fixture setup failure (exit 2)" \
      "stdout: [$out]" "stderr: [$err]"
    ;;
  *)
    setup_error "$what exited $rc without a classified record" \
      "stdout: [$out]" "stderr: [$err]"
    ;;
  esac
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" "usage: nix develop -c bash tests/uds-pinned-contract.sh <UP1|UP2|UP3|UP4|UP5|UP6>"
scenario="$1"
case "$scenario" in
UP1 | UP2 | UP3 | UP4 | UP5 | UP6) : ;;
*) setup_error "unknown scenario '$scenario'" "known: UP1, UP2, UP3, UP4, UP5, UP6" ;;
esac

tmp="$(mktemp -d)"
peer_pids=()
cleanup() {
  local pid
  for pid in "${peer_pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record reading ------------------------------------------------------------------------------

# only_record <output> <prefix> <what> — the one structured record on stdout. A subject that prints none, or
# more than one line, has an observable outcome, so this fails the scenario's own Then.
only_record() {
  local output="$1" prefix="$2" what="$3"
  local -a lines=()
  mapfile -t lines <<<"$output"
  [ "${#lines[@]}" -eq 1 ] && [[ "${lines[0]}" == "$prefix"* ]] ||
    then_failed "$what did not print exactly one $prefix record (output: [$output])"
  printf '%s' "${lines[0]}"
}

# FIELDS is the parsed key/value map of the current record.
declare -A FIELDS=()

# parse_record <record> <prefix> <what> — fill FIELDS from the record's `key=value` segments after its leading
# label. A segment without `=`, an empty or malformed key, and a repeated key are all rejected, so a required
# value can never be read from a duplicate or a neighbouring field.
parse_record() {
  local rec="$1" prefix="$2" what="$3" rest tok key
  FIELDS=()
  [[ "$rec" == "$prefix"* ]] ||
    then_failed "$what is not a $prefix record (record: [$rec])"
  rest="${rec#"$prefix"}"
  [ -n "$rest" ] || then_failed "$what carries no fields (record: [$rec])"
  while IFS= read -r tok; do
    case "$tok" in
    *=*) : ;;
    *) then_failed "$what has a field without key=value form: [$tok] (record: [$rec])" ;;
    esac
    key="${tok%%=*}"
    case "$key" in
    '' | *[!A-Za-z0-9_]*) then_failed "$what has a malformed field key: [$key] (record: [$rec])" ;;
    esac
    [ -z "${FIELDS[$key]+present}" ] || then_failed "$what repeats the $key field (record: [$rec])"
    FIELDS["$key"]="${tok#*=}"
  done < <(printf '%s\n' "$rest" | tr '|' '\n')
}

# require_field <key> <what> — print the record's single nonempty field value. A missing or empty required field
# is an observable subject outcome.
require_field() {
  local key="$1" what="$2"
  [ -n "${FIELDS[$key]+present}" ] || then_failed "$what has no $key field"
  [ -n "${FIELDS[$key]}" ] || then_failed "$what has an empty $key field"
  printf '%s' "${FIELDS[$key]}"
}

# bound_field <variable> <key> <what> — bind a required field's value to a shell variable.
bound_field() {
  local var="$1" key="$2" what="$3"
  printf -v "$var" '%s' "$(require_field "$key" "$what")"
}

# require_no_failure <what> — the driver's own unexpected-failure field must be absent; the per-operation fields
# are what localise a subject failure.
require_no_failure() {
  local what="$1"
  [ -z "${FIELDS[failure]+present}" ] ||
    then_failed "$what carries failure=[${FIELDS[failure]}]"
}

# serve_joined_ok — the UP2 join detector over the currently parsed FIELDS: no `failure` field, `serveJoined=ok`
# and a `serveFailureText` equal to the body's typed join-probe failure. Returns nonzero rather than exiting so
# its own control reuses the same predicate.
serve_joined_ok() {
  local joined text
  [ -z "${FIELDS[failure]+present}" ] || return 1
  joined="${FIELDS[serveJoined]-}"
  [ -n "$joined" ] || return 1
  [ "$joined" = ok ] || return 1
  text="${FIELDS[serveFailureText]-}"
  [ -n "$text" ] || return 1
  [ "$text" = "up2 join probe: the body completed its pinned echo" ]
}

# serve_joined_control — the detector's own control in the same invocation: a well-formed record is accepted, and
# synthetic defective records (missing fields, and `serveJoined=ok` with a non-marker failure text) are rejected
# by the same predicate. A detector that fails to fire is a false control, so it is setup (2), not the scenario's
# Then.
serve_joined_control() {
  local good='uds|UP2|serveJoined=ok|serveFailureText=up2 join probe: the body completed its pinned echo' near rc
  if ! ( parse_record "$good" 'uds|UP2|' 'the UP2 serveJoined control record' >/dev/null 2>&1 ); then
    setup_error "the UP2 serveJoined detector control's well-formed record did not parse"
  fi
  (
    parse_record "$good" 'uds|UP2|' 'the UP2 serveJoined control record'
    serve_joined_ok
  ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "the UP2 serveJoined detector rejected a well-formed record" \
      "detector exit: [$rc]" \
      "a detector that rejects a conforming record is a false control, not the scenario's Then"
  for near in \
    'uds|UP2|ownerWorker=0|foreignLane=1' \
    'uds|UP2|serveJoined=ok|serveFailureText=Conn.servePinned: some other failure'; do
    if ! ( parse_record "$near" 'uds|UP2|' 'the UP2 serveJoined control record' >/dev/null 2>&1 ); then
      setup_error "the UP2 serveJoined detector control's synthetic record did not parse" "record: [$near]"
    fi
    (
      parse_record "$near" 'uds|UP2|' 'the UP2 serveJoined control record'
      serve_joined_ok
    ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 1 ] ||
      setup_error "the UP2 serveJoined detector did not reject a synthetic defective record" \
        "record: [$near] detector exit: [$rc]" \
        "a detector that fails to fire on a defective record is a false control, not the scenario's Then"
  done
}

# assert_hex_len <hex> <len> <what> — the length field is the byte count of that same record's hex payload, so a
# count cannot be satisfied by a retyped number or by the other direction.
assert_hex_len() {
  local hex="$1" len="$2" what="$3" bytes
  case "$hex" in
  *[!0-9a-fA-F]*) then_failed "$what hex is not hexadecimal: [$hex]" ;;
  esac
  [ $(( ${#hex} % 2 )) -eq 0 ] || then_failed "$what hex has an odd digit count: [$hex]"
  bytes=$(( ${#hex} / 2 ))
  [ "$len" = "$bytes" ] ||
    then_failed "$what length [$len] is not the byte count $bytes of its own hex payload"
}

# hex_len_ok <hex> <len> — the predicate form of assert_hex_len, returning 1 rather than exiting so scenario
# field-binding predicates and their same-run controls share the exact relation.
hex_len_ok() {
  local hex="$1" len="$2" bytes
  case "$hex" in
  *[!0-9a-fA-F]*) return 1 ;;
  esac
  [ $(( ${#hex} % 2 )) -eq 0 ] || return 1
  bytes=$(( ${#hex} / 2 ))
  [ "$len" = "$bytes" ]
}

# lane_refusal_parse <voice> <text> — parse an exact `PinnedConn.<op>` owner refusal sentence into PARSED_ATTEMPT
# and PARSED_OWNER, returning 1 when the voice or the sentence does not match. The whole sentence is matched, so
# a different route's voice or the absent-identity arm fails rather than yielding a plausible owner index.
PARSED_ATTEMPT=""
PARSED_OWNER=""
lane_refusal_parse() {
  local voice="$1" text="$2" re
  PARSED_ATTEMPT=""
  PARSED_OWNER=""
  case "$voice" in
  PinnedConn.send)
    re="^PinnedConn\\.send: the step is firing on worker ([0-9]+), not the connection's owner worker ([0-9]+) \\(or it is on another executor\\); run the operation on the connection's owner lane \\(for cross-carrier cancellation use Pinned\\.cancelShared\\)$"
    ;;
  PinnedConn.recv)
    re="^PinnedConn\\.recv: the step is firing on worker ([0-9]+), not the connection's owner worker ([0-9]+) \\(or it is on another executor\\); run the operation on the connection's owner lane \\(for cross-carrier cancellation use Pinned\\.cancelShared\\)$"
    ;;
  *) return 1 ;;
  esac
  [[ "$text" =~ $re ]] || return 1
  PARSED_ATTEMPT="${BASH_REMATCH[1]}"
  PARSED_OWNER="${BASH_REMATCH[2]}"
  return 0
}

# parse_lane_refusal_voice <voice> <text> <what> — assert the exact operation-voice owner refusal sentence.
parse_lane_refusal_voice() {
  local voice="$1" text="$2" what="$3"
  if ! lane_refusal_parse "$voice" "$text"; then
    then_failed "$what refusal text is not the $voice owner-refusal voice: [$text]"
  fi
}

# parse_lane_refusal <text> <what> — the landed send-voice entry point kept for UP1/UP2.
parse_lane_refusal() {
  parse_lane_refusal_voice "PinnedConn.send" "$1" "$2"
}

# --- build inputs, route probe, and the temporary driver -----------------------------------------

# probe_absent <log> <scenario> — the probe's diagnostics are exactly the absent-module or absent-route names
# for the scenario's probed surface, so the intended public route does not exist at this revision. Any other
# diagnostic is a fixture or setup fault.
probe_absent() {
  local log="$1" id="$2" count=0 line
  while IFS= read -r line; do
    case "$line" in
    *"error:"* | *"error(lean."*)
      count=$((count + 1))
      case "$line" in
      *"of module LeanIn.Net.Unix does not exist"*) : ;;
      *"unknown module prefix 'LeanIn.Net.Unix'"*) : ;;
      *"Unknown identifier \`LeanIn.Net.Unix.connectPinned\`"*) [ "$id" = UP1 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Net.Unix.connectPinned"*) [ "$id" = UP1 ] || return 1 ;;
      *"invalid field"*"LeanIn.Net.Unix.connectPinned"*) [ "$id" = UP1 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Net.Unix.connectPinned"*) [ "$id" = UP1 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.Pinned.awaitShared\`"*) [ "$id" = UP1 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.Pinned.awaitShared"*) [ "$id" = UP1 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.Shared.ofEAsync\`"*) [ "$id" = UP1 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.Shared.ofEAsync"*) [ "$id" = UP1 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.PinnedConn\`"*) [ "$id" = UP1 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.PinnedConn"*) [ "$id" = UP1 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.Pinned\`"*) [ "$id" = UP1 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.Io.connectPipePinnedChecked\`"*) [ "$id" = UP3 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.Io.connectPipePinnedChecked"*) [ "$id" = UP3 ] || return 1 ;;
      *"invalid field"*"LeanIn.Runtime.Io.connectPipePinnedChecked"*) [ "$id" = UP3 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Runtime.Io.connectPipePinnedChecked"*) [ "$id" = UP3 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.PinnedStream\`"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.PinnedStream"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"invalid field"*"LeanIn.Runtime.PinnedStream"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Runtime.PinnedStream"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"Unknown constant"*"LeanIn.Runtime.PinnedStream"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.PinnedConn.stream\`"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.PinnedConn.stream"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"invalid field"*"LeanIn.Runtime.PinnedConn.stream"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Runtime.PinnedConn.stream"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"Unknown constant"*"LeanIn.Runtime.PinnedConn.stream"*) [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.PinnedBufReader\`"*) [ "$id" = UP6 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.PinnedBufReader"*) [ "$id" = UP6 ] || return 1 ;;
      *"invalid field"*"LeanIn.Runtime.PinnedBufReader"*) [ "$id" = UP6 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Runtime.PinnedBufReader"*) [ "$id" = UP6 ] || return 1 ;;
      *"Unknown constant"*"LeanIn.Runtime.PinnedBufReader"*) [ "$id" = UP6 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.PinnedBufReader.create\`"*) [ "$id" = UP6 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.PinnedBufReader.create"*) [ "$id" = UP6 ] || return 1 ;;
      *"invalid field"*"LeanIn.Runtime.PinnedBufReader.create"*) [ "$id" = UP6 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Runtime.PinnedBufReader.create"*) [ "$id" = UP6 ] || return 1 ;;
      *"Unknown constant"*"LeanIn.Runtime.PinnedBufReader.create"*) [ "$id" = UP6 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.PinnedBufReader.read\`"*) [ "$id" = UP6 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.PinnedBufReader.read"*) [ "$id" = UP6 ] || return 1 ;;
      *"invalid field"*"LeanIn.Runtime.PinnedBufReader.read"*) [ "$id" = UP6 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Runtime.PinnedBufReader.read"*) [ "$id" = UP6 ] || return 1 ;;
      *"Unknown constant"*"LeanIn.Runtime.PinnedBufReader.read"*) [ "$id" = UP6 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Net.Unix.servePinned\`"*) [ "$id" = UP2 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Net.Unix.servePinned"*) [ "$id" = UP2 ] || return 1 ;;
      *"invalid field"*"LeanIn.Net.Unix.servePinned"*) [ "$id" = UP2 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Net.Unix.servePinned"*) [ "$id" = UP2 ] || return 1 ;;
      *"Unknown identifier \`LeanIn.Runtime.servePinnedJoin\`"*) [ "$id" = UP2 ] || return 1 ;;
      *"unknown identifier"*"LeanIn.Runtime.servePinnedJoin"*) [ "$id" = UP2 ] || return 1 ;;
      *"invalid field"*"LeanIn.Runtime.servePinnedJoin"*) [ "$id" = UP2 ] || return 1 ;;
      *"unknown constant"*"LeanIn.Runtime.servePinnedJoin"*) [ "$id" = UP2 ] || return 1 ;;
      *) return 1 ;;
      esac
      ;;
    esac
  done <"$log"
  [ "$count" -ge 1 ]
}

# route_probe <scenario> — compiles the probe that names only that scenario's public route. A success means the
# route exists; the exact absence diagnostics mean it does not; anything else is setup.
route_probe() {
  local id="$1" log="$tmp/probe-lean.log" rc
  case "$id" in
  UP1)
    cat >"$tmp/RouteProbe.lean" <<'LEAN'
import LeanIn.Net.Unix

open LeanIn

private def probeConnectPinned (e : LeanIn.Runtime.Executor 256) (path : ByteArray) :
    LeanIn.Task.EAsync LeanIn.Runtime.Io.ConnectFailure LeanIn.Runtime.PinnedConn :=
  LeanIn.Net.Unix.connectPinned e path

private def probeAwaitShared :
    LeanIn.Runtime.Pinned Unit :=
  LeanIn.Runtime.Pinned.awaitShared
    (LeanIn.Runtime.Shared.ofEAsync
      (LeanIn.Task.EAsync.fail (IO.userError "probe") : LeanIn.Task.EAsync IO.Error Unit))

private def probePinnedConnType (pc : LeanIn.Runtime.PinnedConn) : LeanIn.Runtime.PinnedConn := pc
LEAN
    ;;
  UP2)
    cat >"$tmp/RouteProbe.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Unix

open LeanIn

private def probeServePinned {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hooks : LeanIn.Runtime.Hooks) (l : LeanIn.Net.Unix.Listener)
    (body : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit) :
    LeanIn.Task.EAsync IO.Error Unit :=
  LeanIn.Net.Unix.servePinned e hooks l 1 body

private def probeServePinnedJoin {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hooks : LeanIn.Runtime.Hooks) (l : LeanIn.Runtime.Listener)
    (body : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit) :
    LeanIn.Task.EAsync IO.Error Unit :=
  LeanIn.Runtime.servePinnedJoin e hooks l 1 body
LEAN
    ;;
  UP3)
    cat >"$tmp/RouteProbe.lean" <<'LEAN'
import LeanIn

open LeanIn

private def probeConnectPipePinnedChecked (path : ByteArray) :
    LeanIn.Task.EAsync LeanIn.Runtime.Io.ConnectFailure
      (LeanIn.Runtime.Conn × LeanIn.Sched.Executor.OwnerToken × Nat) :=
  LeanIn.Runtime.Io.connectPipePinnedChecked path 5000
LEAN
    ;;
  UP4 | UP5)
    cat >"$tmp/RouteProbe.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Unix

open LeanIn

private def probePinnedStream (pc : LeanIn.Runtime.PinnedConn) :
    LeanIn.Runtime.PinnedStream LeanIn.Runtime.PinnedConn :=
  LeanIn.Runtime.PinnedConn.stream

private def probePinnedStreamRead (pc : LeanIn.Runtime.PinnedConn)
    (st : LeanIn.Runtime.PinnedStream LeanIn.Runtime.PinnedConn) :
    LeanIn.Runtime.Pinned (Option ByteArray) :=
  st.read pc 1
LEAN
    ;;
  UP6)
    cat >"$tmp/RouteProbe.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Unix

open LeanIn

private def probePinnedBufReader (st : LeanIn.Runtime.PinnedStream LeanIn.Runtime.PinnedConn)
    (pc : LeanIn.Runtime.PinnedConn) :
    LeanIn.Runtime.Pinned (Option ByteArray) := do
  let r ← LeanIn.Runtime.PinnedBufReader.create st pc
  LeanIn.Runtime.PinnedBufReader.read r 1
LEAN
    ;;
  esac
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/RouteProbe.c" \
    <"$tmp/RouteProbe.lean" >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the route probe compile" "$(tail -n 10 "$log")"
  [ "$rc" -eq 0 ] && return 0
  if probe_absent "$log" "$id"; then
    printf 'uds-pinned-contract: the intended public route is absent at this revision; no record was produced\n' >&2
    sed -n '1,24p' "$log" >&2
    exit 3
  fi
  setup_error "the route probe failed with diagnostics that are not the absent-route rejection" \
    "$(tail -n 30 "$log")"
}

# build_absent <log> — the module build failed only because LeanIn/Net/Unix.lean does not exist.
build_absent() {
  local log="$1" errors
  grep -q 'file: .*LeanIn/Net/Unix\.lean' "$log" || return 1
  grep -q 'no such file or directory (error code: 2)' "$log" || return 1
  errors="$(grep -E '^error:' "$log" || true)"
  [ "$(printf '%s\n' "$errors" | grep -c .)" -eq 2 ] || return 1
  printf '%s\n' "$errors" | grep -qx 'error: no such file or directory (error code: 2)' || return 1
  printf '%s\n' "$errors" | grep -qx 'error: build failed' || return 1
}

# unix_surface <scenario> — builds the module and corroborates its absence with the probe when the source is
# missing. A build failure that is not the missing source, and a probe failure that is not the absent route,
# are setup.
unix_surface() {
  local id="$1" log="$tmp/unix-build.log" rc
  bounded_build lake build LeanIn.Net.Unix >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the LeanIn.Net.Unix build" "$(tail -n 10 "$log")"
  if [ "$rc" -eq 0 ]; then
    route_probe "$id"
    return 0
  fi
  if build_absent "$log"; then
    printf 'uds-pinned-contract: LeanIn/Net/Unix.lean is absent at this revision; the probe corroborates it\n' >&2
    sed -n '1,12p' "$log" >&2
  else
    setup_error "the LeanIn.Net.Unix target did not build for a reason other than a missing source" \
      "$(tail -n 20 "$log")"
  fi
  route_probe "$id"
}

driver_source() { # <output> <scenario>
  local out="$1" id="$2"
  cat >"$out" <<'LEAN'
import LeanIn
import LeanIn.Net.Pipe
import LeanIn.Net.Unix

open LeanIn

namespace UdsPinnedContract

/-! ## Record helpers -/

/-- A record field holds one `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def connectFailureText : LeanIn.Runtime.Io.ConnectFailure → String
  | .timedOut => "timedOut"
  | .failed message => "failed:" ++ oneLine message
  | .local message => "local:" ++ oneLine message

/-- Map a pinned connect's typed failure into the fixture's IO error channel so it can travel through the pinned
shared computation and be reported. -/
private def liftConnect {α : Type} (a : LeanIn.Task.EAsync LeanIn.Runtime.Io.ConnectFailure α) :
    LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' =>
    k (match r with
      | .ok v => .ok v
      | .error e => .error (.userError (connectFailureText e))) ctx') ctx⟩

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def natText : Option Nat → String
  | some n => toString n
  | none => "-"

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def addField (fields : IO.Ref (List String)) (field : String) : IO Unit :=
  fields.modify (fun fs => fs ++ [field])

private def addFailure (fields : IO.Ref (List String)) (detail : String) : IO Unit := do
  let fs ← fields.get
  unless fs.any (fun f => f.startsWith "failure=") do
    addField fields s!"failure={detail}"

/-- A one-shot completion latch, so the driver thread waits without a clock. -/
private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit :=
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit :=
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

/-- The worker-lane push used where a continuation must resume on a chosen worker's pinned lane. -/
private def lanePush {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat) :
    LeanIn.Task.Item → BaseIO Unit :=
  fun it => do
    match ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable it).val with
    | .accepted => pure ()
    | .refused  => pure ()

/-- Await a join cell whose value is the failing channel's outcome. -/
private def awaitUnitCell (cell : LeanIn.Task.Join (Except IO.Error Unit)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let cancel ← liftIO LeanIn.Task.Cancel.new
  let t : LeanIn.Task.Task (Except IO.Error Unit) := ⟨cell, cancel⟩
  let _ ← LeanIn.Task.Async.await t
  pure ()

/-- Await a spawned task's value as a value of the error-channel computation rather than throwing it, so the
caller can bind an expected `.error` result's fields. -/
private def awaitTaskResult {α : Type} (t : LeanIn.Task.Task α) :
    LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await t)

/-- Run one computation as an item on `worker`'s pinned lane and await it. The item's completion is resolved
onto the same lane, so the caller's continuation resumes there too. -/
private def runOnLaneOn {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (act : LeanIn.Task.EAsync IO.Error Unit) : LeanIn.Task.EAsync IO.Error Unit := do
  let cell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let cancel ← liftIO LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (fun i => do
      try
        LeanIn.Runtime.fired cancel e act
          (fun v _ => LeanIn.Task.Join.resolveFirst cell (lanePush e worker) v) i
      catch err =>
        LeanIn.Task.Join.resolveFirst cell (lanePush e worker) (.error err))
  match ← liftM (LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable item).val) with
  | .accepted => pure ()
  | .refused => throw (.userError "uds-pinned-contract: the lane item was refused")
  let waitCancel ← liftIO LeanIn.Task.Cancel.new
  let waitTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨cell, waitCancel⟩
  let _ ← LeanIn.Task.Async.await waitTask
  pure ()

/-- Run one `IO` action on the pinned connection's carrier. -/
private def ownerIO {α : Type} (pc : LeanIn.Runtime.PinnedConn) (act : IO α) :
    LeanIn.Runtime.Pinned α := do
  match ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private abbrev DoneResume := LeanIn.Runtime.PinnedConn.LeafResult Unit → IO Unit

/-- A one-shot signal for a pinned body parked on `PinnedConn.awaitLeaf`. -/
private structure DoneGate where
  state : Std.Mutex (Bool × Option DoneResume)

private def DoneGate.new : IO DoneGate := do
  return ⟨← Std.Mutex.new (false, (none : Option DoneResume))⟩

private def DoneGate.register (g : DoneGate) (resume : DoneResume) : IO Unit := do
  let already ← g.state.atomically do
    let st ← get
    if st.1 then return true
    else
      set (false, (some resume : Option DoneResume))
      return false
  if already then resume (.value ()) else pure ()

private def DoneGate.signal (g : DoneGate) : IO Unit := do
  let cb? ← g.state.atomically do
    let st ← get
    if st.1 then return (none : Option DoneResume)
    else
      set (true, (none : Option DoneResume))
      return st.2
  match cb? with
  | some cb => cb (.value ())
  | none => pure ()

private def parseDigitsPrefix (s : String) : Option Nat :=
  let ds := s.toList.takeWhile (fun c => '0' ≤ c && c ≤ '9')
  if ds.isEmpty then none
  else some (ds.foldl (fun n c => n * 10 + (c.toNat - '0'.toNat)) 0)

private def parseOwnerFromRefusal (text : String) : Option Nat :=
  match text.splitOn "not the connection's owner worker " with
  | [_, rest] => parseDigitsPrefix rest
  | _ => none

private def parseAttemptLaneFromRefusal (text : String) : Option Nat :=
  match text.splitOn "the step is firing on worker " with
  | [_, rest] => parseDigitsPrefix rest
  | _ => none

private partial def readPinnedLine (pc : LeanIn.Runtime.PinnedConn) (acc : ByteArray) :
    LeanIn.Runtime.Pinned ByteArray := do
  if acc.toList.any (fun b => b == (10 : UInt8)) then return acc
  match ← LeanIn.Runtime.PinnedConn.recv pc 65536 with
  | none => return acc
  | some bs => readPinnedLine pc (acc ++ bs)

private def up1Request : ByteArray := "up1-request\n".toUTF8
private def up1AttemptPayload : ByteArray := "up1-offowner\n".toUTF8
private def up3EchoRequest : ByteArray := "up3-echo-request\n".toUTF8

private partial def readStreamLine (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (c : LeanIn.Runtime.Conn) (acc : ByteArray) : LeanIn.Task.EAsync IO.Error ByteArray := do
  if acc.toList.any (fun b => b == (10 : UInt8)) then return acc
  match ← stream.read c 65536 with
  | none => return acc
  | some bs => readStreamLine stream c (acc ++ bs)

/-- UP1 body on a connection accepted on worker 0: connect outbound born pinned, echo through the owner, hand
the handle to the fixture, and stay parked until the driver has run the off-owner attempts. -/
private def up1Body1Core {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (echoPath : ByteArray) (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String)) (readyCell : LeanIn.Task.Join (Except IO.Error Unit))
    (doneGate : DoneGate) : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun c0pc => do
  let pc ← LeanIn.Runtime.Pinned.awaitShared
    (LeanIn.Runtime.Shared.ofEAsync
      (liftConnect (LeanIn.Net.Unix.connectPinned e echoPath 5000)))
  ownerIO c0pc do
    addField fields "connect=ok"
    pcRef.set (some pc)
  LeanIn.Runtime.PinnedConn.send pc up1Request
  let reply ← readPinnedLine pc ByteArray.empty
  ownerIO c0pc do
    addField fields s!"replyHex={hexBytes reply}"
    addField fields s!"replyLen={reply.size}"
  ownerIO c0pc (LeanIn.Task.Join.resolveFirst readyCell (lanePush e 0) (.ok ()))
  let _ ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => doneGate.register resume)
  try
    LeanIn.Runtime.PinnedConn.close pc
    ownerIO c0pc (addField fields "pcClose=ok")
  catch err =>
    ownerIO c0pc (addField fields s!"pcCloseKind={errorKind err}")

/-- UP1 body on worker 0: accept the driver's in-process client, serve it pinned and run `up1Body1Core`. -/
private def up1Body1 {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (l0 : LeanIn.Net.Unix.Listener) (c0Client : LeanIn.Runtime.Conn)
    (echoPath : ByteArray) (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String)) (readyCell : LeanIn.Task.Join (Except IO.Error Unit))
    (doneGate : DoneGate) : LeanIn.Task.EAsync IO.Error Unit := do
  try
    let c0 ← LeanIn.Net.Unix.listener.accept l0
    LeanIn.Runtime.Conn.servePinned e c0
      (up1Body1Core e echoPath pcRef fields readyCell doneGate)
    let _ ← try LeanIn.Runtime.Io.closeWait c0Client catch _ => pure ()
    let _ ← LeanIn.Net.Unix.listener.close l0
    pure ()
  catch err =>
    liftIO (LeanIn.Task.Join.resolveFirst readyCell (lanePush e 0) (.error err))
    throw err

/-- A Pinned body that attempts an off-owner send on the stored born-pinned handle and records the refusal. -/
private def up1AttemptBody (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String)) (tag : String) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun ownPc => do
  let pc? ← ownerIO ownPc pcRef.get
  match pc? with
  | none => ownerIO ownPc (addField fields (tag ++ "Attempt=missing"))
  | some pc =>
    try
      LeanIn.Runtime.PinnedConn.send pc up1AttemptPayload
      ownerIO ownPc (addField fields (tag ++ "Attempt=ok"))
    catch err =>
      let text := errorText err
      ownerIO ownPc do
        addField fields (tag ++ "Attempt=refused")
        addField fields (tag ++ "RefusalKind=" ++ errorKind err)
        addField fields (tag ++ "RefusalText=" ++ text)
        addField fields (tag ++ "RefusalOwner=" ++ natText (parseOwnerFromRefusal text))
        addField fields (tag ++ "RefusalAttemptLane=" ++ natText (parseAttemptLaneFromRefusal text))

/-- Run a failing computation with its shared route overridden, so a parked accept resumes on `push`. -/
private def withSharedPush {α : Type} (push : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.EAsync IO.Error α) : LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => a.step k { ctx with resumeShared := push }⟩

/-- Accept one connection on the calling worker's loop through the public listener capability and serve it
pinned on that worker. The accept's parked continuation is routed to the same worker's pinned lane, so both the
serve and its body run on the accepting carrier. -/
private def acceptAndServe {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (path : ByteArray) (body : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit)
    : LeanIn.Task.EAsync IO.Error Unit :=
  withSharedPush (lanePush e worker) do
    let l ← LeanIn.Net.Unix.listener.bind path
    try
      let c ← LeanIn.Net.Unix.listener.accept l
      LeanIn.Runtime.Conn.servePinned e c body
      let _ ← LeanIn.Net.Unix.listener.close l
      pure ()
    catch err =>
      let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
      throw err

/-- UP1 main program on worker 0. -/
private def up1Program {cap : Nat} (e e2 : LeanIn.Runtime.Executor cap)
    (echoPath path0 path1 path2 : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  liftIO do
    addField fields "ownerWorker=0"
    addField fields "foreignLane=1"
    addField fields "crossExecLane=0"
  let l0 ← LeanIn.Net.Unix.listener.bind path0
  let c0Client ← LeanIn.Net.Unix.connector.connect path0
  let pcRef ← liftIO (IO.mkRef (none : Option LeanIn.Runtime.PinnedConn))
  let readyCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let doneGate ← liftIO DoneGate.new
  let body1Task ← liftIO (LeanIn.Runtime.Spawn.spawnCallerLane e
    (up1Body1 e l0 c0Client echoPath pcRef fields readyCell doneGate))
  let readyCancel ← liftIO LeanIn.Task.Cancel.new
  let readyTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨readyCell, readyCancel⟩
  let _ ← LeanIn.Task.Async.await readyTask
  runOnLaneOn e 1 (acceptAndServe e 1 path1 (up1AttemptBody pcRef fields "foreign"))
  runOnLaneOn e2 0 (acceptAndServe e2 0 path2 (up1AttemptBody pcRef fields "crossExec"))
  liftIO doneGate.signal
  let _ ← LeanIn.Task.Async.await body1Task
  pure ()

private def stopJoin {cap : Nat} (fields : IO.Ref (List String))
    (c : LeanIn.Runtime.Carriers cap) : IO Unit := do
  try
    LeanIn.Runtime.Carriers.stop c
    LeanIn.Runtime.Carriers.join c
  catch err => addFailure fields (errorKind err ++ ":" ++ errorText err)

/-- UP1 runner: two executors, `e` with two workers and `e2` with one, each with its carriers started; the main
program runs on worker 0's pinned caller lane. -/
private def runUp1 (echoPath path0 path1 path2 : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let e2 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let cE ← LeanIn.Runtime.startCarriers e 2
  let cE2 ← LeanIn.Runtime.startCarriers e2 1
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      up1Program e e2 echoPath path0 path1 path2 fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields cE
  stopJoin fields cE2
  say s!"uds|UP1|{String.intercalate "|" (← fields.get)}"
  return 0

/-! ## UP3 — promotion compatibility -/

private def up3BodyNoop : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit :=
  fun _ => pure ()

/-- UP3 owner-lane item: run the public pinned path connect on the calling lane and record its handle. -/
private def up3PinnedConnectItem (pathPinned : ByteArray)
    (c0Ref : IO.Ref (Option LeanIn.Runtime.Conn)) : LeanIn.Task.EAsync IO.Error Unit := do
  let (c0, _, _) ← liftConnect (LeanIn.Runtime.Io.connectPipePinnedChecked pathPinned 5000)
  liftIO (c0Ref.set (some c0))

/-- UP3 driver program on worker 0: the born-pinned refusal, the unpinned echo exchange through
`Pipe.connectedStream`, and the same-call servePinned success on a fresh accepted unpinned connection. -/
private def up3Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (pathPinned pathEcho pathAccept : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let c0Ref ← liftIO (IO.mkRef (none : Option LeanIn.Runtime.Conn))
  runOnLaneOn e 0 (up3PinnedConnectItem pathPinned c0Ref)
  let some c0 ← liftIO c0Ref.get
    | throw (.userError "uds-pinned-contract: UP3 pinned connect missing")
  liftIO (addField fields "pinnedConnect=ok")
  try
    LeanIn.Runtime.Conn.servePinned e c0 up3BodyNoop
    liftIO (addField fields "servePinnedBornPinned=ok")
  catch err =>
    liftIO do
      addField fields "servePinnedBornPinned=refused"
      addField fields ("refusalText=" ++ errorText err)
  let stream := LeanIn.Net.Pipe.connectedStream
  let echoConn ← LeanIn.Net.Unix.connector.connect pathEcho
  let _ ← stream.write echoConn up3EchoRequest
  let reply ← readStreamLine stream echoConn ByteArray.empty
  liftIO do
    addField fields ("replyHex=" ++ hexBytes reply)
    addField fields ("replyLen=" ++ toString reply.size)
  let _ ← stream.close echoConn
  liftIO (addField fields "unpinnedEcho=ok")
  try
    runOnLaneOn e 1 (acceptAndServe e 1 pathAccept up3BodyNoop)
    liftIO (addField fields "servePinnedUnpinned=ok")
  catch err =>
    liftIO do
      addField fields "servePinnedUnpinned=refused"
      addField fields ("servePinnedUnpinnedFailure=" ++ errorKind err ++ ":" ++ errorText err)

/-- UP3 runner: one executor with two workers and two bound carrier loops; the driver program runs on worker
0's pinned caller lane and the accepted-connection control runs on worker 1's carrier. -/
private def runUp3 (pathPinned pathEcho pathAccept : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      up3Program e pathPinned pathEcho pathAccept fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  say s!"uds|UP3|{String.intercalate "|" (← fields.get)}"
  return 0

/-! ## UP2 — pinned accept -/

/-- UP2 pinned body on the accepting carrier: store the accepted handle, echo one line through it, record the
accepting carrier's worker, the connection's accepting loop id and the echoed bytes, park on the done gate, then
fail with the typed join-probe error so the serve's joined-body failure is observable from its result. -/
private def up2Body {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String))
    (readyCell : LeanIn.Task.Join (Except IO.Error Unit))
    (doneGate : DoneGate) : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  ownerIO pc (pcRef.set (some pc))
  let data ← readPinnedLine pc ByteArray.empty
  LeanIn.Runtime.PinnedConn.send pc data
  let loop? ← LeanIn.Runtime.PinnedConn.acceptedLoopId? pc
  ownerIO pc do
    addField fields "ownerWorker=0"
    addField fields ("acceptedLoopId=" ++ natText loop?)
    addField fields ("replyHex=" ++ hexBytes data)
    addField fields ("replyLen=" ++ toString data.size)
  ownerIO pc (LeanIn.Task.Join.resolveFirst readyCell (lanePush e 0) (.ok ()))
  let _ ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => doneGate.register resume)
  LeanIn.Runtime.Pinned.fail (IO.userError "up2 join probe: the body completed its pinned echo")

/-- UP2 foreign-attempt helper: wait for the body's echo to finish, serve an owned accepted connection on
worker 1 through `Conn.servePinned` and fire the off-owner send on the stored accepted handle from that body,
then release the body's done gate whether or not the attempt completed. -/
private def up2ForeignHelper {cap : Nat} (e : LeanIn.Runtime.Executor cap) (path1 : ByteArray)
    (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String))
    (readyCell : LeanIn.Task.Join (Except IO.Error Unit))
    (doneGate : DoneGate) : LeanIn.Task.EAsync IO.Error Unit := do
  let attempt : LeanIn.Task.EAsync IO.Error Unit := do
    let readyCancel ← liftIO LeanIn.Task.Cancel.new
    let readyTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨readyCell, readyCancel⟩
    let _ ← LeanIn.Task.Async.await readyTask
    runOnLaneOn e 1 (acceptAndServe e 1 path1 (up1AttemptBody pcRef fields "foreign"))
  try
    attempt
  catch err =>
    liftIO (addFailure fields ("foreignHelper:" ++ errorKind err ++ ":" ++ errorText err))
  liftIO doneGate.signal

/-- UP2 main program on worker 0: bind the path listener on the calling carrier, spawn the foreign-attempt
helper and the pinned serve task, await the helper's gate release, then await the serve task's result and bind
its joined-body failure. -/
private def up2Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (path0 path1 : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  liftIO (addField fields "foreignLane=1")
  let l ← LeanIn.Net.Unix.listener.bind path0
  let pcRef ← liftIO (IO.mkRef (none : Option LeanIn.Runtime.PinnedConn))
  let readyCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let doneGate ← liftIO DoneGate.new
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let helperTask ← liftIO (LeanIn.Runtime.Spawn.spawnCallerLane e
    (up2ForeignHelper e path1 pcRef fields readyCell doneGate))
  let serveTask ← liftIO (LeanIn.Runtime.Spawn.spawnCallerLane e
    (LeanIn.Net.Unix.servePinned e hooks l 1 (up2Body e pcRef fields readyCell doneGate)))
  try
    let _ ← LeanIn.Task.Async.await helperTask
    pure ()
  catch err =>
    liftIO (addFailure fields ("foreignHelper:" ++ errorKind err ++ ":" ++ errorText err))
  let serveResult ← awaitTaskResult serveTask
  match serveResult with
  | .error err =>
      liftIO do
        addField fields "serveJoined=ok"
        addField fields ("serveFailureText=" ++ errorText err)
  | .ok () =>
      liftIO do
        addField fields "serveJoined=early"
        addFailure fields "the pinned serve returned ok without the body's join-probe failure"
  let _ ← LeanIn.Net.Unix.listener.close l
  pure ()

/-- UP2 runner: one executor with two workers and two bound carrier loops; the driver program runs on worker
0's pinned caller lane and the foreign attempt runs on worker 1's carrier. -/
private def runUp2 (path0 path1 : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      up2Program e path0 path1 fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  say s!"uds|UP2|{String.intercalate "|" (← fields.get)}"
  return 0
LEAN
  case "$id" in
  UP4 | UP5 | UP6)
    cat >>"$out" <<'LEAN'

/-! ## UP4 — on-lane consumer through the record -/

private def up4Seg1 : ByteArray := "up4-seg1:alpha-0123456789\n".toUTF8
private def up4Seg2 : ByteArray := "up4-seg2:beta-fedcba9876543210\n".toUTF8
private def up4Seg3 : ByteArray := "up4-seg3:gamma-abcdef0123456789\n".toUTF8
private def up4Reply : ByteArray := "up4-reply:ok!\n".toUTF8

/-- Accumulate exactly `want` bytes across however many short reads the stream produces, asking only for the
remaining count so a read cannot consume bytes belonging to a later segment. -/
private partial def readExact {α : Type} (st : LeanIn.Runtime.PinnedStream α) (carrier : α)
    (want : Nat) (acc : ByteArray) : LeanIn.Runtime.Pinned ByteArray := do
  if want ≤ acc.size then return acc
  match ← st.read carrier (want - acc.size).toUInt64 with
  | none => return acc
  | some chunk =>
      if chunk.size == 0 then return acc
      else readExact st carrier want (acc ++ chunk)

private structure StreamDriveResult where
  seg1 : ByteArray
  seg2 : ByteArray
  seg3 : ByteArray
  writeReported : Nat
  eos : Option ByteArray

/-- The on-lane consumer, generic over the stream record: it names only `read` and `write` on `PinnedStream`. -/
private def driveStream {α : Type} (st : LeanIn.Runtime.PinnedStream α) (carrier : α) :
    LeanIn.Runtime.Pinned StreamDriveResult := do
  let seg1 ← readExact st carrier up4Seg1.size ByteArray.empty
  let seg2 ← readExact st carrier up4Seg2.size ByteArray.empty
  let wrote ← st.write carrier up4Reply
  let seg3 ← readExact st carrier up4Seg3.size ByteArray.empty
  let eos ← st.read carrier (1 : UInt64)
  return { seg1 := seg1, seg2 := seg2, seg3 := seg3, writeReported := wrote, eos := eos }

private def up4Body (fields : IO.Ref (List String)) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  let result ← driveStream LeanIn.Runtime.PinnedConn.stream pc
  ownerIO pc do
    addField fields "ownerWorker=0"
    addField fields ("seg1Hex=" ++ hexBytes result.seg1)
    addField fields ("seg1Len=" ++ toString result.seg1.size)
    addField fields ("seg2Hex=" ++ hexBytes result.seg2)
    addField fields ("seg2Len=" ++ toString result.seg2.size)
    addField fields ("seg3Hex=" ++ hexBytes result.seg3)
    addField fields ("seg3Len=" ++ toString result.seg3.size)
    addField fields ("writtenHex=" ++ hexBytes up4Reply)
    addField fields ("writtenLen=" ++ toString up4Reply.size)
    addField fields ("writeReported=" ++ toString result.writeReported)
    match result.eos with
    | none => addField fields "eosRead=none"
    | some chunk => addField fields ("eosRead=some:" ++ hexBytes chunk)

private def up4Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (path0 : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind path0
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let serveTask ← liftIO (LeanIn.Runtime.Spawn.spawnCallerLane e
    (LeanIn.Net.Unix.servePinned e hooks l 1 (up4Body fields)))
  let serveResult ← awaitTaskResult serveTask
  match serveResult with
  | .ok () => liftIO (addField fields "served=ok")
  | .error err => liftIO (addFailure fields ("serve:" ++ errorKind err ++ ":" ++ errorText err))
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
  pure ()

private def runUp4 (path0 : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      up4Program e path0 fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  say s!"uds|UP4|{String.intercalate "|" (← fields.get)}"
  return 0

/-! ## UP5 — off-lane refusal through the record -/

private def up5Request : ByteArray := "up5-echo-request\n".toUTF8
private def up5AttemptPayload : ByteArray := "up5-offlane\n".toUTF8

private def refusalCase (text : String) : String :=
  if (text.splitOn "the step is firing on worker ").length > 1 then "worker"
  else if (text.splitOn "the step carries no current firing identity").length > 1 then "noIdentity"
  else "other"

private def combinedRefusalCase (a b : Option String) : String :=
  match a, b with
  | some x, some y =>
      let cx := refusalCase x
      let cy := refusalCase y
      if cx == "worker" && cy == "worker" then "worker"
      else if cx == "noIdentity" || cy == "noIdentity" then "noIdentity"
      else if cx == cy then cx else "mixed"
  | _, _ => "missing"

private partial def readRecordLine {α : Type} (st : LeanIn.Runtime.PinnedStream α) (carrier : α)
    (acc : ByteArray) : LeanIn.Runtime.Pinned ByteArray := do
  if acc.toList.any (fun b => b == (10 : UInt8)) then return acc
  match ← st.read carrier (65536 : UInt64) with
  | none => return acc
  | some bs => readRecordLine st carrier (acc ++ bs)

private def up5OwnerBody {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String))
    (readyCell : LeanIn.Task.Join (Except IO.Error Unit))
    (doneGate : DoneGate) : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  let st := LeanIn.Runtime.PinnedConn.stream
  let data ← readRecordLine st pc ByteArray.empty
  let wrote ← st.write pc data
  ownerIO pc do
    pcRef.set (some pc)
    addField fields "ownerEcho=ok"
    addField fields ("ownerReplyHex=" ++ hexBytes data)
    addField fields ("ownerReplyLen=" ++ toString data.size)
    addField fields ("ownerWriteReported=" ++ toString wrote)
    addField fields "ownerWorker=0"
    addField fields "offWorkerLane=1"
    addField fields "offExecLane=0"
  ownerIO pc (LeanIn.Task.Join.resolveFirst readyCell (lanePush e 0) (.ok ()))
  let _ ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => doneGate.register resume)

private def up5AttemptBody (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String)) (textRef : IO.Ref (Option String))
    (tag : String) (isRead : Bool) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun ownPc => do
  let pc? ← ownerIO ownPc pcRef.get
  match pc? with
  | none => ownerIO ownPc (addField fields (tag ++ "=missing"))
  | some pc =>
      let st := LeanIn.Runtime.PinnedConn.stream
      try
        if isRead then
          let _ ← st.read pc (16 : UInt64)
          ownerIO ownPc (addField fields (tag ++ "=ok"))
        else
          let _ ← st.write pc up5AttemptPayload
          ownerIO ownPc (addField fields (tag ++ "=ok"))
      catch err =>
        let text := errorText err
        ownerIO ownPc do
          addField fields (tag ++ "=refused")
          addField fields (tag ++ "RefusalKind=" ++ errorKind err)
          addField fields (tag ++ "RefusalText=" ++ text)
          addField fields (tag ++ "RefusalOwner=" ++ natText (parseOwnerFromRefusal text))
          addField fields (tag ++ "RefusalAttemptLane=" ++ natText (parseAttemptLaneFromRefusal text))
          textRef.set (some text)

private def up5Program {cap : Nat} (e e2 : LeanIn.Runtime.Executor cap)
    (path0 path1 path2 : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind path0
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let pcRef ← liftIO (IO.mkRef (none : Option LeanIn.Runtime.PinnedConn))
  let readyCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let doneGate ← liftIO DoneGate.new
  let offWorkerTextRef ← liftIO (IO.mkRef (none : Option String))
  let offExecTextRef ← liftIO (IO.mkRef (none : Option String))
  let serveTask ← liftIO (LeanIn.Runtime.Spawn.spawnCallerLane e
    (LeanIn.Net.Unix.servePinned e hooks l 1
      (up5OwnerBody e pcRef fields readyCell doneGate)))
  let readyCancel ← liftIO LeanIn.Task.Cancel.new
  let readyTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨readyCell, readyCancel⟩
  let _ ← LeanIn.Task.Async.await readyTask
  runOnLaneOn e 1 (acceptAndServe e 1 path1
    (up5AttemptBody pcRef fields offWorkerTextRef "offWorkerRead" true))
  runOnLaneOn e2 0 (acceptAndServe e2 0 path2
    (up5AttemptBody pcRef fields offExecTextRef "offExecWrite" false))
  let wt ← liftIO offWorkerTextRef.get
  let et ← liftIO offExecTextRef.get
  liftIO (addField fields ("case=" ++ combinedRefusalCase wt et))
  liftIO doneGate.signal
  let serveResult ← awaitTaskResult serveTask
  match serveResult with
  | .ok () => pure ()
  | .error err => liftIO (addFailure fields ("ownerServe:" ++ errorKind err ++ ":" ++ errorText err))
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
  pure ()

private def runUp5 (path0 path1 path2 : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let e2 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let carriers2 ← LeanIn.Runtime.startCarriers e2 1
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      up5Program e e2 path0 path1 path2 fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  stopJoin fields carriers2
  say s!"uds|UP5|{String.intercalate "|" (← fields.get)}"
  return 0

/-! ## UP6 — twin reader short reads, retention, EOS -/

private def optHex : Option ByteArray → String
  | some bs => hexBytes bs
  | none => "none"

private def optLen : Option ByteArray → String
  | some bs => toString bs.size
  | none => "-"

private partial def drainReader {α : Type} (r : LeanIn.Runtime.PinnedBufReader α) (acc : ByteArray) :
    LeanIn.Runtime.Pinned (ByteArray × String) := do
  match ← LeanIn.Runtime.PinnedBufReader.read r (4096 : UInt64) with
  | none => return (acc, "none")
  | some bs =>
      if bs.size == 0 then return (acc, "some-empty")
      else drainReader r (acc ++ bs)

private def up6Body (fields : IO.Ref (List String)) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  let st := LeanIn.Runtime.PinnedConn.stream
  let reader ← LeanIn.Runtime.PinnedBufReader.create st pc
  let big? ← LeanIn.Runtime.PinnedBufReader.read reader (9000 : UInt64)
  let slice? ← LeanIn.Runtime.PinnedBufReader.read reader (100 : UInt64)
  let (tail, eos) ← drainReader reader ByteArray.empty
  ownerIO pc do
    let total := (big?.getD ByteArray.empty) ++ (slice?.getD ByteArray.empty) ++ tail
    addField fields "ownerWorker=0"
    addField fields ("bigHex=" ++ optHex big?)
    addField fields ("bigLen=" ++ optLen big?)
    addField fields ("sliceHex=" ++ optHex slice?)
    addField fields ("sliceLen=" ++ optLen slice?)
    addField fields ("tailHex=" ++ hexBytes tail)
    addField fields ("tailLen=" ++ toString tail.size)
    addField fields ("totalHex=" ++ hexBytes total)
    addField fields ("totalLen=" ++ toString total.size)
    addField fields ("eosAfterDrain=" ++ eos)

private def up6Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (path0 : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind path0
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let serveTask ← liftIO (LeanIn.Runtime.Spawn.spawnCallerLane e
    (LeanIn.Net.Unix.servePinned e hooks l 1 (up6Body fields)))
  let serveResult ← awaitTaskResult serveTask
  match serveResult with
  | .ok () => liftIO (addField fields "readerServed=ok")
  | .error err => liftIO (addFailure fields ("readerServe:" ++ errorKind err ++ ":" ++ errorText err))
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
  pure ()

private def runUp6 (path0 : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      up6Program e path0 fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  say s!"uds|UP6|{String.intercalate "|" (← fields.get)}"
  return 0
LEAN
    ;;
  esac
  cat >>"$out" <<'LEAN'

end UdsPinnedContract

public def main (args : List String) : IO UInt32 :=
  let bytes (s : String) : ByteArray := s.toUTF8
  match args with
LEAN
  if [ "$id" = UP4 ] || [ "$id" = UP5 ] || [ "$id" = UP6 ]; then
    cat >>"$out" <<'LEAN'
  | ["UP4", path0] =>
      UdsPinnedContract.runUp4 (bytes path0)
  | ["UP5", path0, path1, path2] =>
      UdsPinnedContract.runUp5 (bytes path0) (bytes path1) (bytes path2)
  | ["UP6", path0] =>
      UdsPinnedContract.runUp6 (bytes path0)
  | _ => do
      IO.eprintln "usage: udsPinnedContract UP4 <path0> | UP5 <path0> <path1> <path2> | UP6 <path0>"
      return 2
LEAN
  else
    cat >>"$out" <<'LEAN'
  | ["UP1", echoPath, path0, path1, path2] =>
      UdsPinnedContract.runUp1 (bytes echoPath) (bytes path0) (bytes path1) (bytes path2)
  | ["UP2", path0, path1] =>
      UdsPinnedContract.runUp2 (bytes path0) (bytes path1)
  | ["UP3", pathPinned, pathEcho, pathAccept] =>
      UdsPinnedContract.runUp3 (bytes pathPinned) (bytes pathEcho) (bytes pathAccept)
  | _ => do
      IO.eprintln "usage: udsPinnedContract UP1 <echoPath> <path0> <path1> <path2> | UP2 <path0> <path1> | UP3 <pathPinned> <pathEcho> <pathAccept>"
      return 2
LEAN
  fi
}

# build_and_link <scenario> — the existing targets the driver runs against, the interpreter library the compile
# step loads, the filtered link response, and the driver itself. Building and linking are setup, not observations.
build_and_link() {
  local id="$1"
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local pipe_obj="$repo_root/.lake/build/ir/LeanIn/Net/Pipe.c.o.export"
  local obj found=0

  bounded_build lake build tcpClient LeanIn.Net.Pipe >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient and LeanIn.Net.Pipe targets did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"

  # Test-only import support: the interpreter runs imported module initialisers while it elaborates the caller,
  # and Task.Basic creates its atomic cell through a native extern. Load the built interpreter implementation of
  # AtomicUInt64 and the shim that provides its C symbol for the compile step; the linked driver uses the
  # ordinary target response below.
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"

  unix_surface "$id"

  # The link objects are their own Lake facets: building a module produces its olean and its C file but not its
  # object, so a tree with no prior object build has nothing for the link below. Build them here, after
  # `unix_surface`, because that function's missing-source route classification (exit 3) has to be reached before
  # an object build could turn the absence into a setup failure.
  bounded_build lake build LeanIn.Net.Unix:o LeanIn.Net.Pipe:o tcpClient >"$tmp/objects.log" 2>&1 ||
    setup_error "the LeanIn.Net.Unix and LeanIn.Net.Pipe link objects did not build" "$(tail -n 20 "$tmp/objects.log")"

  # The objects of the modules tcpClient does not import go before the response file's archives, so a symbol they
  # reference is still undefined when the linker reaches the archive that provides it.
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

  driver_source "$tmp/UdsPinnedDriver.lean" "$id"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/UdsPinnedDriver.c" \
    <"$tmp/UdsPinnedDriver.lean" >"$tmp/driver-lean.log" 2>&1
  local rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the driver compile" "$(tail -n 10 "$tmp/driver-lean.log")"
  if [ "$rc" -ne 0 ]; then
    sed -n '1,40p' "$tmp/driver-lean.log" >&2
    then_failed "the driver did not elaborate against the public route the probe accepted"
  fi
  [ -s "$tmp/UdsPinnedDriver.c" ] || setup_error "the driver produced no C output" "$tmp/UdsPinnedDriver.c is empty"

  bounded_build lake env leanc -o "$tmp/udsPinnedDriver" "$tmp/UdsPinnedDriver.c" "${link_extra[@]}" "@$tmp/link.rsp" \
    >"$tmp/driver-link.log" 2>&1 ||
    setup_error "the driver did not link" "$(tail -n 20 "$tmp/driver-link.log")"
  [ -x "$tmp/udsPinnedDriver" ] ||
    setup_error "the driver was not produced" "expected $tmp/udsPinnedDriver to be executable"
}

readonly driver="$tmp/udsPinnedDriver"

# --- scenarios -----------------------------------------------------------------------------------

wait_ready_file() { # <path> <what>
  local path="$1" what="$2" i
  for i in $(seq 1 300); do
    [ -f "$path" ] && return 0
    sleep 0.02
  done
  setup_error "$what did not start listening" "$(cat "$tmp"/*.peer.err 2>/dev/null || true)"
}

# The UP2 echo peer is the connecting client: it retries until the driver's listener is bound, sends one fixed
# line, reads the echoed line back, and records what it sent and received.
start_echo_client() { # <sock> <out> <err>
  local sock="$1" out="$2" err="$3"
  bounded python3 -u -c '
import socket, sys, time
path = sys.argv[1]
data = b"up2-echo-request\n"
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
s.sendall(data)
received = b""
while not received.endswith(b"\n"):
    b = s.recv(4096)
    if not b:
        break
    received += b
s.close()
print("udsPeer|UP2|sentHex=%s|sentLen=%d|receivedHex=%s|receivedLen=%d"
      % (data.hex(), len(data), received.hex(), len(received)))
' "$sock" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

start_accept_client() { # <sock> <out> <err>
  local sock="$1" out="$2" err="$3"
  bounded python3 -u -c '
import socket, sys, time
path = sys.argv[1]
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
s.close()
print("udsPeer|UP1Accept|connected=1")
' "$sock" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

up1() {
  local echo="$tmp/up1-echo.sock" ready="$tmp/up1-echo.ready"
  local path0="$tmp/up1-accept0.sock" path1="$tmp/up1-accept1.sock" path2="$tmp/up1-accept2.sock"
  local out rc rec peer_out peer_rc i pid
  local connect owner_worker reply_hex reply_len
  local foreign_lane cross_lane foreign_attempt cross_attempt
  local foreign_text cross_text foreign_owner cross_owner
  local peer_sent peer_sent_len peer_received peer_received_len
  local echo_pid client1_pid client2_pid

  bounded python3 -u -c '
import socket, sys
path, ready = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
open(ready, "w").close()
c, _ = s.accept()
data = b""
while not data.endswith(b"\n"):
    b = c.recv(4096)
    if not b:
        break
    data += b
c.sendall(data)
c.close()
s.close()
print("udsPeer|UP1|sentHex=%s|sentLen=%d|receivedHex=%s|receivedLen=%d"
      % (data.hex(), len(data), data.hex(), len(data)))
' "$echo" "$ready" >"$tmp/up1.peer" 2>"$tmp/up1.peer.err" &
  echo_pid=$!
  peer_pids+=("$echo_pid")
  wait_ready_file "$ready" "the UP1 echo peer"

  start_accept_client "$path1" "$tmp/up1-accept1.peer" "$tmp/up1-accept1.peer.err"
  client1_pid="${peer_pids[${#peer_pids[@]}-1]}"
  start_accept_client "$path2" "$tmp/up1-accept2.peer" "$tmp/up1-accept2.peer.err"
  client2_pid="${peer_pids[${#peer_pids[@]}-1]}"

  out="$(bounded "$driver" UP1 "$echo" "$path0" "$path1" "$path2" 2>"$tmp/up1.err")"
  rc=$?
  driver_status "the UP1 driver" "$rc" "$out" "$tmp/up1.err"
  rec="$(only_record "$out" "uds|UP1|" "the UP1 driver")"
  parse_record "$rec" "uds|UP1|" "the UP1 driver record"
  require_no_failure "the UP1 driver record"
  bound_field connect connect "the UP1 driver record"
  [ "$connect" = ok ] || then_failed "UP1: the pinned connect reported [$connect], not ok (record: $rec)"
  bound_field owner_worker ownerWorker "the UP1 driver record"
  [ "$owner_worker" = 0 ] ||
    then_failed "UP1: the record declares ownerWorker=[$owner_worker], not the connect lane 0 (record: $rec)"
  bound_field reply_hex replyHex "the UP1 driver record"
  bound_field reply_len replyLen "the UP1 driver record"
  assert_hex_len "$reply_hex" "$reply_len" "UP1 reply"
  [ -n "$reply_hex" ] || then_failed "UP1: the owner-side exchange read no reply bytes (record: $rec)"

  bound_field foreign_lane foreignLane "the UP1 driver record"
  bound_field cross_lane crossExecLane "the UP1 driver record"
  [ "$foreign_lane" != "$owner_worker" ] ||
    then_failed "UP1: the off-owner lane [$foreign_lane] is not a different worker index from the owner [$owner_worker]"
  [ "$cross_lane" = "$owner_worker" ] ||
    then_failed "UP1: the cross-executor attempt lane [$cross_lane] is not the equal worker index [$owner_worker]"
  bound_field foreign_attempt foreignAttempt "the UP1 driver record"
  bound_field cross_attempt crossExecAttempt "the UP1 driver record"
  [ "$foreign_attempt" = refused ] ||
    then_failed "UP1: the off-owner send reported [$foreign_attempt], not refused (record: $rec)"
  [ "$cross_attempt" = refused ] ||
    then_failed "UP1: the cross-executor same-index send reported [$cross_attempt], not refused (record: $rec)"
  bound_field foreign_text foreignRefusalText "the UP1 driver record"
  bound_field cross_text crossExecRefusalText "the UP1 driver record"
  parse_lane_refusal "$foreign_text" "UP1 foreign"
  local foreign_parsed_lane="$PARSED_ATTEMPT" foreign_parsed_owner="$PARSED_OWNER"
  parse_lane_refusal "$cross_text" "UP1 cross-executor"
  local cross_parsed_lane="$PARSED_ATTEMPT" cross_parsed_owner="$PARSED_OWNER"
  [ "$foreign_parsed_lane" = "$foreign_lane" ] ||
    then_failed "UP1: the foreign refusal names attempt worker [$foreign_parsed_lane], not the record lane [$foreign_lane]"
  [ "$cross_parsed_lane" = "$cross_lane" ] ||
    then_failed "UP1: the cross-executor refusal names attempt worker [$cross_parsed_lane], not the record lane [$cross_lane]"
  [ "$foreign_parsed_owner" = "$owner_worker" ] ||
    then_failed "UP1: the foreign refusal names owner worker [$foreign_parsed_owner], not [$owner_worker]"
  [ "$cross_parsed_owner" = "$owner_worker" ] ||
    then_failed "UP1: the cross-executor refusal names owner worker [$cross_parsed_owner], not [$owner_worker]"
  [ "$foreign_parsed_lane" != "$foreign_parsed_owner" ] ||
    then_failed "UP1: the foreign refusal binds the same worker on both sides: [$foreign_text]"
  bound_field foreign_owner foreignRefusalOwner "the UP1 driver record"
  bound_field cross_owner crossExecRefusalOwner "the UP1 driver record"
  [ "$foreign_owner" = "$foreign_parsed_owner" ] ||
    then_failed "UP1: the record's foreignRefusalOwner [$foreign_owner] does not bind the parsed owner [$foreign_parsed_owner]"
  [ "$cross_owner" = "$cross_parsed_owner" ] ||
    then_failed "UP1: the record's crossExecRefusalOwner [$cross_owner] does not bind the parsed owner [$cross_parsed_owner]"

  peer_out="$(cat "$tmp/up1.peer")"
  wait "$echo_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP1: the echo peer did not complete its side (exit $peer_rc): $(cat "$tmp/up1.peer.err")"
  parse_record "$(only_record "$peer_out" "udsPeer|UP1|" "the UP1 echo peer")" \
    "udsPeer|UP1|" "the UP1 echo peer record"
  bound_field peer_sent sentHex "the UP1 echo peer record"
  bound_field peer_sent_len sentLen "the UP1 echo peer record"
  bound_field peer_received receivedHex "the UP1 echo peer record"
  bound_field peer_received_len receivedLen "the UP1 echo peer record"
  assert_hex_len "$peer_sent" "$peer_sent_len" "UP1 peer echo"
  assert_hex_len "$peer_received" "$peer_received_len" "UP1 peer received"
  [ -n "$peer_sent" ] || then_failed "UP1: the echo peer sent no bytes"
  [ "$reply_hex" = "$peer_sent" ] ||
    then_failed "UP1: the owner-side exchange read [$reply_hex], not the peer's sent bytes [$peer_sent]"
  [ "$peer_received" = "$peer_sent" ] ||
    then_failed "UP1: the echo peer received [$peer_received] and sent [$peer_sent], which differ"

  wait "$client1_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP1: the accept-socket peer 1 did not connect (exit $peer_rc): $(cat "$tmp/up1-accept1.peer.err")"
  wait "$client2_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP1: the accept-socket peer 2 did not connect (exit $peer_rc): $(cat "$tmp/up1-accept2.peer.err")"
  note "UP1|ok|$rec|$peer_out"
}

up3() {
  local path_pinned="$tmp/up3-pinned.sock" pinned_ready="$tmp/up3-pinned.ready"
  local path_echo="$tmp/up3-echo.sock" echo_ready="$tmp/up3-echo.ready"
  local path_accept="$tmp/up3-accept.sock"
  local out rc rec pinned_pid echo_pid accept_pid
  local pinned_connect born_result born_text reply_hex reply_len unpinned_echo serve_unpinned
  local peer_out peer_rc peer_sent peer_sent_len peer_received peer_received_len
  local phrase="constructed on a pinned owner route"
  local full_voice="Conn.servePinned: the connection was constructed on a pinned owner route (a group listener, a pinned connect, or a born-pinned process's stdio end), so this wrapper does not install its owner route; serve group-listener, pinned-connect and born-pinned stdio connections through their existing serving route instead"

  bounded python3 -u -c '
import socket, sys
path, ready = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
open(ready, "w").close()
c, _ = s.accept()
# Hold the pinned connect liveness socket open; the fixture terminates this peer.
try:
    c.recv(1)
except OSError:
    pass
' "$path_pinned" "$pinned_ready" >"$tmp/up3-pinned.peer" 2>"$tmp/up3-pinned.peer.err" &
  pinned_pid=$!
  peer_pids+=("$pinned_pid")
  wait_ready_file "$pinned_ready" "the UP3 pinned-connect peer"

  bounded python3 -u -c '
import socket, sys
path, ready = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
open(ready, "w").close()
c, _ = s.accept()
data = b""
while not data.endswith(b"\n"):
    b = c.recv(4096)
    if not b:
        break
    data += b
c.sendall(data)
c.close()
s.close()
print("udsPeer|UP3|sentHex=%s|sentLen=%d|receivedHex=%s|receivedLen=%d"
      % (data.hex(), len(data), data.hex(), len(data)))
' "$path_echo" "$echo_ready" >"$tmp/up3.peer" 2>"$tmp/up3.peer.err" &
  echo_pid=$!
  peer_pids+=("$echo_pid")
  wait_ready_file "$echo_ready" "the UP3 echo peer"

  start_accept_client "$path_accept" "$tmp/up3-accept.peer" "$tmp/up3-accept.peer.err"
  accept_pid="${peer_pids[${#peer_pids[@]}-1]}"

  out="$(bounded "$driver" UP3 "$path_pinned" "$path_echo" "$path_accept" 2>"$tmp/up3.err")"
  rc=$?
  driver_status "the UP3 driver" "$rc" "$out" "$tmp/up3.err"
  rec="$(only_record "$out" "uds|UP3|" "the UP3 driver")"
  parse_record "$rec" "uds|UP3|" "the UP3 driver record"
  require_no_failure "the UP3 driver record"
  bound_field pinned_connect pinnedConnect "the UP3 driver record"
  [ "$pinned_connect" = ok ] ||
    then_failed "UP3: the pinned connect reported [$pinned_connect], not ok (record: $rec)"
  bound_field born_result servePinnedBornPinned "the UP3 driver record"
  [ "$born_result" = refused ] ||
    then_failed "UP3: Conn.servePinned on the born-pinned handle reported [$born_result], not refused (record: $rec)"
  bound_field born_text refusalText "the UP3 driver record"
  [[ "$born_text" == *"$phrase"* ]] ||
    then_failed "UP3: the refusal text does not bind the already-pinned phrase: [$born_text]"
  [ "$born_text" = "$full_voice" ] ||
    then_failed "UP3: the refusal text is [$born_text], not the already-pinned voice [$full_voice]"
  bound_field reply_hex replyHex "the UP3 driver record"
  bound_field reply_len replyLen "the UP3 driver record"
  assert_hex_len "$reply_hex" "$reply_len" "UP3 reply"
  [ -n "$reply_hex" ] || then_failed "UP3: the unpinned echo exchange read no reply bytes (record: $rec)"
  bound_field unpinned_echo unpinnedEcho "the UP3 driver record"
  [ "$unpinned_echo" = ok ] ||
    then_failed "UP3: the unpinned echo exchange reported [$unpinned_echo], not ok (record: $rec)"
  bound_field serve_unpinned servePinnedUnpinned "the UP3 driver record"
  [ "$serve_unpinned" = ok ] ||
    then_failed "UP3: Conn.servePinned on the unpinned accepted connection reported [$serve_unpinned], not ok (record: $rec)"

  peer_out="$(cat "$tmp/up3.peer")"
  wait "$echo_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP3: the echo peer did not complete its side (exit $peer_rc): $(cat "$tmp/up3.peer.err")"
  parse_record "$(only_record "$peer_out" "udsPeer|UP3|" "the UP3 echo peer")" \
    "udsPeer|UP3|" "the UP3 echo peer record"
  bound_field peer_sent sentHex "the UP3 echo peer record"
  bound_field peer_sent_len sentLen "the UP3 echo peer record"
  bound_field peer_received receivedHex "the UP3 echo peer record"
  bound_field peer_received_len receivedLen "the UP3 echo peer record"
  assert_hex_len "$peer_sent" "$peer_sent_len" "UP3 peer echo"
  assert_hex_len "$peer_received" "$peer_received_len" "UP3 peer received"
  [ -n "$peer_sent" ] || then_failed "UP3: the echo peer sent no bytes"
  [ "$reply_hex" = "$peer_sent" ] ||
    then_failed "UP3: the unpinned echo read [$reply_hex], not the peer's sent bytes [$peer_sent]"
  [ "$peer_received" = "$peer_sent" ] ||
    then_failed "UP3: the echo peer received [$peer_received] and sent [$peer_sent], which differ"
  wait "$accept_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP3: the accept-socket peer did not connect (exit $peer_rc): $(cat "$tmp/up3-accept.peer.err")"
  kill "$pinned_pid" 2>/dev/null || true
  note "UP3|ok|$rec|$peer_out"
}

up2() {
  local path0="$tmp/up2-echo.sock" path1="$tmp/up2-accept.sock"
  local out rc rec peer_out peer_rc
  local owner_worker reply_hex reply_len accepted_loop
  local foreign_lane foreign_attempt foreign_text foreign_owner
  local parsed_lane parsed_owner
  local peer_sent peer_sent_len peer_received peer_received_len
  local echo_pid accept_pid

  serve_joined_control
  start_echo_client "$path0" "$tmp/up2.peer" "$tmp/up2.peer.err"
  echo_pid="${peer_pids[${#peer_pids[@]}-1]}"
  start_accept_client "$path1" "$tmp/up2-accept.peer" "$tmp/up2-accept.peer.err"
  accept_pid="${peer_pids[${#peer_pids[@]}-1]}"

  out="$(bounded "$driver" UP2 "$path0" "$path1" 2>"$tmp/up2.err")"
  rc=$?
  driver_status "the UP2 driver" "$rc" "$out" "$tmp/up2.err"
  rec="$(only_record "$out" "uds|UP2|" "the UP2 driver")"
  parse_record "$rec" "uds|UP2|" "the UP2 driver record"
  require_no_failure "the UP2 driver record"
  serve_joined_ok ||
    then_failed "UP2: the record does not bind serveJoined=ok with the body's join-probe failure text (record: $rec)"
  bound_field owner_worker ownerWorker "the UP2 driver record"
  [ "$owner_worker" = 0 ] ||
    then_failed "UP2: the record declares ownerWorker=[$owner_worker], not the accepting carrier worker 0 (record: $rec)"
  bound_field reply_hex replyHex "the UP2 driver record"
  bound_field reply_len replyLen "the UP2 driver record"
  assert_hex_len "$reply_hex" "$reply_len" "UP2 reply"
  [ -n "$reply_hex" ] || then_failed "UP2: the pinned body read no reply bytes (record: $rec)"
  bound_field accepted_loop acceptedLoopId "the UP2 driver record"
  [[ "$accepted_loop" =~ ^[0-9]+$ ]] ||
    then_failed "UP2: acceptedLoopId [$accepted_loop] is not the accepting loop thread's numeric id"
  bound_field foreign_lane foreignLane "the UP2 driver record"
  [ "$foreign_lane" != "$owner_worker" ] ||
    then_failed "UP2: the foreign attempt lane [$foreign_lane] is not a different worker index from the owner [$owner_worker]"
  bound_field foreign_attempt foreignAttempt "the UP2 driver record"
  [ "$foreign_attempt" = refused ] ||
    then_failed "UP2: the foreign send reported [$foreign_attempt], not refused (record: $rec)"
  bound_field foreign_text foreignRefusalText "the UP2 driver record"
  parse_lane_refusal "$foreign_text" "UP2 foreign"
  parsed_lane="$PARSED_ATTEMPT"
  parsed_owner="$PARSED_OWNER"
  [ "$parsed_lane" = "$foreign_lane" ] ||
    then_failed "UP2: the foreign refusal names attempt worker [$parsed_lane], not the record lane [$foreign_lane]"
  [ "$parsed_owner" = "$owner_worker" ] ||
    then_failed "UP2: the foreign refusal names owner worker [$parsed_owner], not [$owner_worker]"
  [ "$parsed_lane" != "$parsed_owner" ] ||
    then_failed "UP2: the foreign refusal binds the same worker on both sides: [$foreign_text]"
  bound_field foreign_owner foreignRefusalOwner "the UP2 driver record"
  [ "$foreign_owner" = "$parsed_owner" ] ||
    then_failed "UP2: the record's foreignRefusalOwner [$foreign_owner] does not bind the parsed owner [$parsed_owner]"

  wait "$echo_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP2: the echo peer did not complete its side (exit $peer_rc): $(cat "$tmp/up2.peer.err")"
  peer_out="$(cat "$tmp/up2.peer")"
  parse_record "$(only_record "$peer_out" "udsPeer|UP2|" "the UP2 echo peer")" \
    "udsPeer|UP2|" "the UP2 echo peer record"
  bound_field peer_sent sentHex "the UP2 echo peer record"
  bound_field peer_sent_len sentLen "the UP2 echo peer record"
  bound_field peer_received receivedHex "the UP2 echo peer record"
  bound_field peer_received_len receivedLen "the UP2 echo peer record"
  assert_hex_len "$peer_sent" "$peer_sent_len" "UP2 peer echo"
  assert_hex_len "$peer_received" "$peer_received_len" "UP2 peer received"
  [ -n "$peer_sent" ] || then_failed "UP2: the echo peer sent no bytes"
  [ "$reply_hex" = "$peer_sent" ] ||
    then_failed "UP2: the pinned body echoed [$reply_hex], not the peer's sent bytes [$peer_sent]"
  [ "$peer_received" = "$peer_sent" ] ||
    then_failed "UP2: the echo peer received [$peer_received] and sent [$peer_sent], which differ"

  wait "$accept_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP2: the accept-socket peer did not connect (exit $peer_rc): $(cat "$tmp/up2-accept.peer.err")"
  note "UP2|ok|$rec|$peer_out"
}

# --- UP4-UP6 checks and peers --------------------------------------------------------------------

# up4_relations_ok <sent1> <sent2> <sent3> <received> — the UP4 field-binding predicate over the current FIELDS:
# the three consumer-read segments bind the peer's sent segments, the writer's returned count binds the byte
# count of its own written hex, and the peer receives exactly that written hex.
up4_relations_ok() {
  local sent1="$1" sent2="$2" sent3="$3" received="$4"
  local seg1 seg2 seg3 written written_len wrote
  [ -z "${FIELDS[failure]+present}" ] || return 1
  [ "${FIELDS[served]-}" = ok ] || return 1
  [ "${FIELDS[ownerWorker]-}" = 0 ] || return 1
  [ "${FIELDS[eosRead]-}" = none ] || return 1
  seg1="${FIELDS[seg1Hex]-}"
  seg2="${FIELDS[seg2Hex]-}"
  seg3="${FIELDS[seg3Hex]-}"
  written="${FIELDS[writtenHex]-}"
  [ -n "$seg1" ] && [ -n "$seg2" ] && [ -n "$seg3" ] && [ -n "$written" ] || return 1
  [ "$seg1" = "$sent1" ] || return 1
  [ "$seg2" = "$sent2" ] || return 1
  [ "$seg3" = "$sent3" ] || return 1
  hex_len_ok "$seg1" "${FIELDS[seg1Len]-}" || return 1
  hex_len_ok "$seg2" "${FIELDS[seg2Len]-}" || return 1
  hex_len_ok "$seg3" "${FIELDS[seg3Len]-}" || return 1
  hex_len_ok "$written" "${FIELDS[writtenLen]-}" || return 1
  [ "$written" = "$received" ] || return 1
  wrote="${FIELDS[writeReported]-}"
  written_len="${FIELDS[writtenLen]-}"
  [ "$wrote" = "$written_len" ] || return 1
}

up4_control() {
  local good='uds|UP4|served=ok|ownerWorker=0|seg1Hex=6162|seg1Len=2|seg2Hex=6364|seg2Len=2|seg3Hex=6566|seg3Len=2|writtenHex=6f6b|writtenLen=2|writeReported=2|eosRead=none'
  local sent1=6162 sent2=6364 sent3=6566 received=6f6b near rc
  if ! ( parse_record "$good" 'uds|UP4|' 'the UP4 relations control record' >/dev/null 2>&1 ); then
    setup_error "the UP4 relations detector control's well-formed record did not parse"
  fi
  (
    parse_record "$good" 'uds|UP4|' 'the UP4 relations control record'
    up4_relations_ok "$sent1" "$sent2" "$sent3" "$received"
  ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "the UP4 relations detector rejected a well-formed record" \
      "detector exit: [$rc]" \
      "a detector that rejects a conforming record is a false control, not the scenario's Then"
  for near in \
    "${good/seg1Hex=6162/seg1Hex=6163}" \
    "${good/writeReported=2/writeReported=3}"; do
    if ! ( parse_record "$near" 'uds|UP4|' 'the UP4 relations control record' >/dev/null 2>&1 ); then
      setup_error "the UP4 relations detector control's synthetic record did not parse" "record: [$near]"
    fi
    (
      parse_record "$near" 'uds|UP4|' 'the UP4 relations control record'
      up4_relations_ok "$sent1" "$sent2" "$sent3" "$received"
    ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 1 ] ||
      setup_error "the UP4 relations detector did not reject a synthetic defective record" \
        "record: [$near] detector exit: [$rc]" \
        "a detector that fails to fire on a defective record is a false control, not the scenario's Then"
  done
}

# up5_relations_ok — the UP5 field-binding predicate over the current FIELDS: both refusals are the exact
# operation-voice sentences with the declared lanes, the parsed indices bind the declared fields, and `case=worker`
# distinguishes the different-worker sentence from the absent-identity arm.
up5_relations_ok() {
  local owner_worker=0 off_worker_lane=1 off_exec_lane=0
  local ow_text oe_text ow_attempt ow_owner oe_attempt oe_owner
  [ -z "${FIELDS[failure]+present}" ] || return 1
  [ "${FIELDS[ownerEcho]-}" = ok ] || return 1
  [ "${FIELDS[ownerWorker]-}" = "$owner_worker" ] || return 1
  [ "${FIELDS[offWorkerLane]-}" = "$off_worker_lane" ] || return 1
  [ "${FIELDS[offExecLane]-}" = "$off_exec_lane" ] || return 1
  [ "${FIELDS[case]-}" = worker ] || return 1
  [ "${FIELDS[offWorkerRead]-}" = refused ] || return 1
  [ "${FIELDS[offExecWrite]-}" = refused ] || return 1
  [ "${FIELDS[offExecLane]-}" = "${FIELDS[ownerWorker]-}" ] || return 1
  hex_len_ok "${FIELDS[ownerReplyHex]-}" "${FIELDS[ownerReplyLen]-}" || return 1
  [ -n "${FIELDS[ownerReplyHex]-}" ] || return 1
  ow_text="${FIELDS[offWorkerReadRefusalText]-}"
  oe_text="${FIELDS[offExecWriteRefusalText]-}"
  lane_refusal_parse PinnedConn.recv "$ow_text" || return 1
  ow_attempt="$PARSED_ATTEMPT"
  ow_owner="$PARSED_OWNER"
  lane_refusal_parse PinnedConn.send "$oe_text" || return 1
  oe_attempt="$PARSED_ATTEMPT"
  oe_owner="$PARSED_OWNER"
  [ "$ow_attempt" = "$off_worker_lane" ] || return 1
  [ "$ow_owner" = "$owner_worker" ] || return 1
  [ "$oe_attempt" = "$off_exec_lane" ] || return 1
  [ "$oe_owner" = "$owner_worker" ] || return 1
  [ "${FIELDS[offWorkerReadRefusalAttemptLane]-}" = "$ow_attempt" ] || return 1
  [ "${FIELDS[offWorkerReadRefusalOwner]-}" = "$ow_owner" ] || return 1
  [ "${FIELDS[offExecWriteRefusalAttemptLane]-}" = "$oe_attempt" ] || return 1
  [ "${FIELDS[offExecWriteRefusalOwner]-}" = "$oe_owner" ] || return 1
  return 0
}

up5_control() {
  local good='uds|UP5|ownerEcho=ok|ownerWorker=0|offWorkerLane=1|offExecLane=0|case=worker|ownerReplyHex=6162|ownerReplyLen=2|offWorkerRead=refused|offWorkerReadRefusalText=PinnedConn.recv: the step is firing on worker 1, not the connection'"'"'s owner worker 0 (or it is on another executor); run the operation on the connection'"'"'s owner lane (for cross-carrier cancellation use Pinned.cancelShared)|offWorkerReadRefusalOwner=0|offWorkerReadRefusalAttemptLane=1|offExecWrite=refused|offExecWriteRefusalText=PinnedConn.send: the step is firing on worker 0, not the connection'"'"'s owner worker 0 (or it is on another executor); run the operation on the connection'"'"'s owner lane (for cross-carrier cancellation use Pinned.cancelShared)|offExecWriteRefusalOwner=0|offExecWriteRefusalAttemptLane=0'
  local ow_voice="PinnedConn.recv: the step is firing on worker 1, not the connection's owner worker 0 (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)"
  local ow_none="PinnedConn.recv: the step carries no current firing identity, so the connection's owner lane cannot be checked; run the operation from a pinned body on the connection's owner lane"
  local ow_swap="PinnedConn.recv: the step is firing on worker 0, not the connection's owner worker 1 (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)"
  local ow_wrong="Conn.servePinned: the step is firing on worker 1, not the connection's owner worker 0 (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)"
  local near_none near_swap near_wrong near rc
  if ! ( parse_record "$good" 'uds|UP5|' 'the UP5 relations control record' >/dev/null 2>&1 ); then
    setup_error "the UP5 relations detector control's well-formed record did not parse"
  fi
  (
    parse_record "$good" 'uds|UP5|' 'the UP5 relations control record'
    up5_relations_ok
  ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "the UP5 relations detector rejected a well-formed record" \
      "detector exit: [$rc]" \
      "a detector that rejects a conforming record is a false control, not the scenario's Then"
  near_none="${good/offWorkerReadRefusalText=$ow_voice/offWorkerReadRefusalText=$ow_none}"
  near_none="${near_none/case=worker/case=noIdentity}"
  near_swap="${good/offWorkerReadRefusalText=$ow_voice/offWorkerReadRefusalText=$ow_swap}"
  near_swap="${near_swap/offWorkerReadRefusalOwner=0/offWorkerReadRefusalOwner=1}"
  near_swap="${near_swap/offWorkerReadRefusalAttemptLane=1/offWorkerReadRefusalAttemptLane=0}"
  near_wrong="${good/offWorkerReadRefusalText=$ow_voice/offWorkerReadRefusalText=$ow_wrong}"
  for near in "$near_none" "$near_swap" "$near_wrong"; do
    if ! ( parse_record "$near" 'uds|UP5|' 'the UP5 relations control record' >/dev/null 2>&1 ); then
      setup_error "the UP5 relations detector control's synthetic record did not parse" "record: [$near]"
    fi
    (
      parse_record "$near" 'uds|UP5|' 'the UP5 relations control record'
      up5_relations_ok
    ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 1 ] ||
      setup_error "the UP5 relations detector did not reject a synthetic defective record" \
        "record: [$near] detector exit: [$rc]" \
        "a detector that fails to fire on a defective record is a false control, not the scenario's Then"
  done
}

# up6_windows_ok <sentHex> — the UP6 window-binding predicate over the current FIELDS: each read window binds
# the peer's sent bytes at its scenario position, the total binds the whole payload, and every length field is
# the byte count of its own hex.
up6_windows_ok() {
  local sent="$1"
  local big_hex=$((9000 * 2)) slice_hex=$((100 * 2))
  local total big slice tail
  [ -z "${FIELDS[failure]+present}" ] || return 1
  [ "${FIELDS[readerServed]-}" = ok ] || return 1
  [ "${FIELDS[ownerWorker]-}" = 0 ] || return 1
  [ "${FIELDS[eosAfterDrain]-}" = none ] || return 1
  [ -n "$sent" ] || return 1
  [ $(( ${#sent} % 2 )) -eq 0 ] || return 1
  [ "${#sent}" -eq $((10000 * 2)) ] || return 1
  total="${FIELDS[totalHex]-}"
  big="${FIELDS[bigHex]-}"
  slice="${FIELDS[sliceHex]-}"
  tail="${FIELDS[tailHex]-}"
  [ -n "$total" ] && [ -n "$big" ] && [ -n "$slice" ] && [ -n "$tail" ] || return 1
  hex_len_ok "$big" "${FIELDS[bigLen]-}" || return 1
  hex_len_ok "$slice" "${FIELDS[sliceLen]-}" || return 1
  hex_len_ok "$tail" "${FIELDS[tailLen]-}" || return 1
  hex_len_ok "$total" "${FIELDS[totalLen]-}" || return 1
  [ "$total" = "$sent" ] || return 1
  [ "$total" = "${big}${slice}${tail}" ] || return 1
  [ "$big" = "${sent:0:$big_hex}" ] || return 1
  [ "$slice" = "${sent:$big_hex:$slice_hex}" ] || return 1
  [ "$tail" = "${sent:$((big_hex + slice_hex))}" ] || return 1
  return 0
}

up6_control() {
  local sent big slice tail total flipped total_alt good near_swap near_total near_len near rc
  printf -v sent 'ab%.0s' {1..10000}
  big="${sent:0:18000}"
  slice="${sent:18000:200}"
  tail="${sent:18200}"
  total="$sent"
  flipped="${total:0:1}"
  if [ "$flipped" = a ]; then flipped=b; else flipped=a; fi
  total_alt="${flipped}${total:1}"
  good="uds|UP6|readerServed=ok|ownerWorker=0|bigHex=$big|bigLen=9000|sliceHex=$slice|sliceLen=100|tailHex=$tail|tailLen=900|totalHex=$total|totalLen=10000|eosAfterDrain=none"
  near_swap="uds|UP6|readerServed=ok|ownerWorker=0|bigHex=$big|bigLen=9000|sliceHex=$tail|sliceLen=900|tailHex=$slice|tailLen=100|totalHex=$total|totalLen=10000|eosAfterDrain=none"
  near_total="uds|UP6|readerServed=ok|ownerWorker=0|bigHex=$big|bigLen=9000|sliceHex=$slice|sliceLen=100|tailHex=$tail|tailLen=900|totalHex=$total_alt|totalLen=10000|eosAfterDrain=none"
  near_len="uds|UP6|readerServed=ok|ownerWorker=0|bigHex=$big|bigLen=8999|sliceHex=$slice|sliceLen=100|tailHex=$tail|tailLen=900|totalHex=$total|totalLen=10000|eosAfterDrain=none"
  if ! ( parse_record "$good" 'uds|UP6|' 'the UP6 window control record' >/dev/null 2>&1 ); then
    setup_error "the UP6 window detector control's well-formed record did not parse"
  fi
  (
    parse_record "$good" 'uds|UP6|' 'the UP6 window control record'
    up6_windows_ok "$sent"
  ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "the UP6 window detector rejected a well-formed record" \
      "detector exit: [$rc]" \
      "a detector that rejects a conforming record is a false control, not the scenario's Then"
  for near in "$near_swap" "$near_total" "$near_len"; do
    if ! ( parse_record "$near" 'uds|UP6|' 'the UP6 window control record' >/dev/null 2>&1 ); then
      setup_error "the UP6 window detector control's synthetic record did not parse"
    fi
    (
      parse_record "$near" 'uds|UP6|' 'the UP6 window control record'
      up6_windows_ok "$sent"
    ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 1 ] ||
      setup_error "the UP6 window detector did not reject a synthetic defective record" \
        "detector exit: [$rc]" \
        "a detector that fails to fire on a defective record is a false control, not the scenario's Then"
  done
}

start_up4_client() { # <sock> <out> <err>
  local sock="$1" out="$2" err="$3"
  bounded python3 -u -c '
import socket, sys, time
path = sys.argv[1]
seg1 = b"up4-seg1:alpha-0123456789\n"
seg2 = b"up4-seg2:beta-fedcba9876543210\n"
seg3 = b"up4-seg3:gamma-abcdef0123456789\n"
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
s.sendall(seg1)
s.sendall(seg2)
received = b""
while not received.endswith(b"\n"):
    b = s.recv(4096)
    if not b:
        break
    received += b
s.sendall(seg3)
s.close()
print("udsPeer|UP4|sent1Hex=%s|sent1Len=%d|sent2Hex=%s|sent2Len=%d|sent3Hex=%s|sent3Len=%d|receivedHex=%s|receivedLen=%d"
      % (seg1.hex(), len(seg1), seg2.hex(), len(seg2), seg3.hex(), len(seg3),
         received.hex(), len(received)))
' "$sock" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

start_up5_client() { # <sock> <out> <err>
  local sock="$1" out="$2" err="$3"
  bounded python3 -u -c '
import socket, sys, time
path = sys.argv[1]
data = b"up5-echo-request\n"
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
s.sendall(data)
received = b""
while not received.endswith(b"\n"):
    b = s.recv(4096)
    if not b:
        break
    received += b
s.close()
print("udsPeer|UP5|sentHex=%s|sentLen=%d|receivedHex=%s|receivedLen=%d"
      % (data.hex(), len(data), received.hex(), len(received)))
' "$sock" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

start_up6_client() { # <sock> <out> <err>
  local sock="$1" out="$2" err="$3"
  bounded python3 -u -c '
import socket, sys, time
path = sys.argv[1]
data = bytes(((i * 37 + 11) % 256) for i in range(10000))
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
s.sendall(data)
s.close()
print("udsPeer|UP6|sentHex=%s|sentLen=%d" % (data.hex(), len(data)))
' "$sock" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

up4() {
  local path0="$tmp/up4.sock"
  local out rc rec peer_out peer_rc peer_pid
  local served owner_worker eos_read write_reported
  local seg1_hex seg1_len seg2_hex seg2_len seg3_hex seg3_len written_hex written_len
  local peer_sent1 peer_sent1_len peer_sent2 peer_sent2_len peer_sent3 peer_sent3_len
  local peer_received peer_received_len

  up4_control
  start_up4_client "$path0" "$tmp/up4.peer" "$tmp/up4.peer.err"
  peer_pid="${peer_pids[${#peer_pids[@]}-1]}"

  out="$(bounded "$driver" UP4 "$path0" 2>"$tmp/up4.err")"
  rc=$?
  driver_status "the UP4 driver" "$rc" "$out" "$tmp/up4.err"
  rec="$(only_record "$out" "uds|UP4|" "the UP4 driver")"
  parse_record "$rec" "uds|UP4|" "the UP4 driver record"
  require_no_failure "the UP4 driver record"
  bound_field served served "the UP4 driver record"
  [ "$served" = ok ] ||
    then_failed "UP4: the served field is [$served], not ok (record: $rec)"
  bound_field owner_worker ownerWorker "the UP4 driver record"
  [ "$owner_worker" = 0 ] ||
    then_failed "UP4: ownerWorker is [$owner_worker], not the accepting carrier worker 0 (record: $rec)"
  bound_field seg1_hex seg1Hex "the UP4 driver record"
  bound_field seg1_len seg1Len "the UP4 driver record"
  bound_field seg2_hex seg2Hex "the UP4 driver record"
  bound_field seg2_len seg2Len "the UP4 driver record"
  bound_field seg3_hex seg3Hex "the UP4 driver record"
  bound_field seg3_len seg3Len "the UP4 driver record"
  bound_field written_hex writtenHex "the UP4 driver record"
  bound_field written_len writtenLen "the UP4 driver record"
  bound_field write_reported writeReported "the UP4 driver record"
  bound_field eos_read eosRead "the UP4 driver record"
  assert_hex_len "$seg1_hex" "$seg1_len" "UP4 seg1"
  assert_hex_len "$seg2_hex" "$seg2_len" "UP4 seg2"
  assert_hex_len "$seg3_hex" "$seg3_len" "UP4 seg3"
  assert_hex_len "$written_hex" "$written_len" "UP4 written"
  [ -n "$seg1_hex" ] && [ -n "$seg2_hex" ] && [ -n "$seg3_hex" ] && [ -n "$written_hex" ] ||
    then_failed "UP4: the consumer read or wrote an empty payload (record: $rec)"
  [ "$eos_read" = none ] ||
    then_failed "UP4: end of stream read as [$eos_read], not none (record: $rec)"

  wait "$peer_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP4: the peer did not complete its side (exit $peer_rc): $(cat "$tmp/up4.peer.err")"
  peer_out="$(cat "$tmp/up4.peer")"
  parse_record "$(only_record "$peer_out" "udsPeer|UP4|" "the UP4 peer")" \
    "udsPeer|UP4|" "the UP4 peer record"
  bound_field peer_sent1 sent1Hex "the UP4 peer record"
  bound_field peer_sent1_len sent1Len "the UP4 peer record"
  bound_field peer_sent2 sent2Hex "the UP4 peer record"
  bound_field peer_sent2_len sent2Len "the UP4 peer record"
  bound_field peer_sent3 sent3Hex "the UP4 peer record"
  bound_field peer_sent3_len sent3Len "the UP4 peer record"
  bound_field peer_received receivedHex "the UP4 peer record"
  bound_field peer_received_len receivedLen "the UP4 peer record"
  assert_hex_len "$peer_sent1" "$peer_sent1_len" "UP4 peer sent1"
  assert_hex_len "$peer_sent2" "$peer_sent2_len" "UP4 peer sent2"
  assert_hex_len "$peer_sent3" "$peer_sent3_len" "UP4 peer sent3"
  assert_hex_len "$peer_received" "$peer_received_len" "UP4 peer received"
  [ "$seg1_hex" = "$peer_sent1" ] ||
    then_failed "UP4: seg1 [$seg1_hex] does not bind the peer's sent1 [$peer_sent1]"
  [ "$seg2_hex" = "$peer_sent2" ] ||
    then_failed "UP4: seg2 [$seg2_hex] does not bind the peer's sent2 [$peer_sent2]"
  [ "$seg3_hex" = "$peer_sent3" ] ||
    then_failed "UP4: seg3 [$seg3_hex] does not bind the peer's sent3 [$peer_sent3]"
  [ "$written_hex" = "$peer_received" ] ||
    then_failed "UP4: written [$written_hex] does not bind the peer's received [$peer_received]"
  [ "$write_reported" = "$written_len" ] ||
    then_failed "UP4: writeReported [$write_reported] is not the written byte count [$written_len]"
  parse_record "$rec" "uds|UP4|" "the UP4 driver record"
  if ! up4_relations_ok "$peer_sent1" "$peer_sent2" "$peer_sent3" "$peer_received"; then
    then_failed "UP4: the driver record does not satisfy the UP4 field relations (record: $rec)"
  fi
  note "UP4|ok|$rec|$peer_out"
}

up5() {
  local path0="$tmp/up5-echo.sock" path1="$tmp/up5-accept1.sock" path2="$tmp/up5-accept2.sock"
  local out rc rec peer_out peer_rc echo_pid acc1_pid acc2_pid
  local owner_echo owner_worker owner_reply_hex owner_reply_len owner_write_reported
  local off_worker_lane off_exec_lane refusal_case
  local off_worker_read off_exec_write off_worker_text off_exec_text
  local off_worker_owner off_worker_attempt off_exec_owner off_exec_attempt
  local parsed_attempt parsed_owner expected_text
  local peer_sent peer_sent_len peer_received peer_received_len

  up5_control
  start_up5_client "$path0" "$tmp/up5.peer" "$tmp/up5.peer.err"
  echo_pid="${peer_pids[${#peer_pids[@]}-1]}"
  start_accept_client "$path1" "$tmp/up5-accept1.peer" "$tmp/up5-accept1.peer.err"
  acc1_pid="${peer_pids[${#peer_pids[@]}-1]}"
  start_accept_client "$path2" "$tmp/up5-accept2.peer" "$tmp/up5-accept2.peer.err"
  acc2_pid="${peer_pids[${#peer_pids[@]}-1]}"

  out="$(bounded "$driver" UP5 "$path0" "$path1" "$path2" 2>"$tmp/up5.err")"
  rc=$?
  driver_status "the UP5 driver" "$rc" "$out" "$tmp/up5.err"
  rec="$(only_record "$out" "uds|UP5|" "the UP5 driver")"
  parse_record "$rec" "uds|UP5|" "the UP5 driver record"
  require_no_failure "the UP5 driver record"
  bound_field owner_echo ownerEcho "the UP5 driver record"
  [ "$owner_echo" = ok ] ||
    then_failed "UP5: the owner-lane echo reported [$owner_echo], not ok (record: $rec)"
  bound_field owner_worker ownerWorker "the UP5 driver record"
  [ "$owner_worker" = 0 ] ||
    then_failed "UP5: ownerWorker is [$owner_worker], not the accepting carrier worker 0 (record: $rec)"
  bound_field off_worker_lane offWorkerLane "the UP5 driver record"
  bound_field off_exec_lane offExecLane "the UP5 driver record"
  [ "$off_worker_lane" != "$owner_worker" ] ||
    then_failed "UP5: the off-worker lane [$off_worker_lane] is not a different worker index from the owner [$owner_worker]"
  [ "$off_exec_lane" = "$owner_worker" ] ||
    then_failed "UP5: the cross-executor attempt lane [$off_exec_lane] is not the equal worker index [$owner_worker]"
  bound_field refusal_case case "the UP5 driver record"
  [ "$refusal_case" = worker ] ||
    then_failed "UP5: the refusal case field is [$refusal_case], not worker (record: $rec)"
  bound_field owner_reply_hex ownerReplyHex "the UP5 driver record"
  bound_field owner_reply_len ownerReplyLen "the UP5 driver record"
  assert_hex_len "$owner_reply_hex" "$owner_reply_len" "UP5 owner reply"
  [ -n "$owner_reply_hex" ] || then_failed "UP5: the owner echo read no bytes (record: $rec)"
  bound_field owner_write_reported ownerWriteReported "the UP5 driver record"
  [ "$owner_write_reported" = "$owner_reply_len" ] ||
    then_failed "UP5: ownerWriteReported [$owner_write_reported] is not the echoed byte count [$owner_reply_len]"

  bound_field off_worker_read offWorkerRead "the UP5 driver record"
  [ "$off_worker_read" = refused ] ||
    then_failed "UP5: the off-worker read reported [$off_worker_read], not refused (record: $rec)"
  bound_field off_worker_text offWorkerReadRefusalText "the UP5 driver record"
  parse_lane_refusal_voice "PinnedConn.recv" "$off_worker_text" "UP5 off-worker read"
  parsed_attempt="$PARSED_ATTEMPT"
  parsed_owner="$PARSED_OWNER"
  [ "$parsed_attempt" = "$off_worker_lane" ] ||
    then_failed "UP5: the off-worker refusal names attempt worker [$parsed_attempt], not [$off_worker_lane]"
  [ "$parsed_owner" = "$owner_worker" ] ||
    then_failed "UP5: the off-worker refusal names owner worker [$parsed_owner], not [$owner_worker]"
  expected_text="PinnedConn.recv: the step is firing on worker ${off_worker_lane}, not the connection's owner worker ${owner_worker} (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)"
  [ "$off_worker_text" = "$expected_text" ] ||
    then_failed "UP5: the off-worker refusal text [$off_worker_text] is not the exact landed sentence [$expected_text]"
  bound_field off_worker_owner offWorkerReadRefusalOwner "the UP5 driver record"
  bound_field off_worker_attempt offWorkerReadRefusalAttemptLane "the UP5 driver record"
  [ "$off_worker_owner" = "$parsed_owner" ] ||
    then_failed "UP5: offWorkerReadRefusalOwner [$off_worker_owner] does not bind the parsed owner [$parsed_owner]"
  [ "$off_worker_attempt" = "$parsed_attempt" ] ||
    then_failed "UP5: offWorkerReadRefusalAttemptLane [$off_worker_attempt] does not bind the parsed attempt [$parsed_attempt]"

  bound_field off_exec_write offExecWrite "the UP5 driver record"
  [ "$off_exec_write" = refused ] ||
    then_failed "UP5: the cross-executor write reported [$off_exec_write], not refused (record: $rec)"
  bound_field off_exec_text offExecWriteRefusalText "the UP5 driver record"
  parse_lane_refusal_voice "PinnedConn.send" "$off_exec_text" "UP5 cross-executor write"
  parsed_attempt="$PARSED_ATTEMPT"
  parsed_owner="$PARSED_OWNER"
  [ "$parsed_attempt" = "$off_exec_lane" ] ||
    then_failed "UP5: the cross-executor refusal names attempt worker [$parsed_attempt], not [$off_exec_lane]"
  [ "$parsed_owner" = "$owner_worker" ] ||
    then_failed "UP5: the cross-executor refusal names owner worker [$parsed_owner], not [$owner_worker]"
  expected_text="PinnedConn.send: the step is firing on worker ${off_exec_lane}, not the connection's owner worker ${owner_worker} (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)"
  [ "$off_exec_text" = "$expected_text" ] ||
    then_failed "UP5: the cross-executor refusal text [$off_exec_text] is not the exact landed sentence [$expected_text]"
  bound_field off_exec_owner offExecWriteRefusalOwner "the UP5 driver record"
  bound_field off_exec_attempt offExecWriteRefusalAttemptLane "the UP5 driver record"
  [ "$off_exec_owner" = "$parsed_owner" ] ||
    then_failed "UP5: offExecWriteRefusalOwner [$off_exec_owner] does not bind the parsed owner [$parsed_owner]"
  [ "$off_exec_attempt" = "$parsed_attempt" ] ||
    then_failed "UP5: offExecWriteRefusalAttemptLane [$off_exec_attempt] does not bind the parsed attempt [$parsed_attempt]"

  wait "$echo_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP5: the echo peer did not complete its side (exit $peer_rc): $(cat "$tmp/up5.peer.err")"
  peer_out="$(cat "$tmp/up5.peer")"
  parse_record "$(only_record "$peer_out" "udsPeer|UP5|" "the UP5 peer")" \
    "udsPeer|UP5|" "the UP5 peer record"
  bound_field peer_sent sentHex "the UP5 peer record"
  bound_field peer_sent_len sentLen "the UP5 peer record"
  bound_field peer_received receivedHex "the UP5 peer record"
  bound_field peer_received_len receivedLen "the UP5 peer record"
  assert_hex_len "$peer_sent" "$peer_sent_len" "UP5 peer sent"
  assert_hex_len "$peer_received" "$peer_received_len" "UP5 peer received"
  [ -n "$peer_sent" ] || then_failed "UP5: the peer sent no bytes"
  [ "$owner_reply_hex" = "$peer_sent" ] ||
    then_failed "UP5: the owner echo [$owner_reply_hex] does not bind the peer's sent bytes [$peer_sent]"
  [ "$peer_received" = "$peer_sent" ] ||
    then_failed "UP5: the peer received [$peer_received] and sent [$peer_sent], which differ"
  wait "$acc1_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP5: the first accept-socket peer did not connect (exit $peer_rc): $(cat "$tmp/up5-accept1.peer.err")"
  wait "$acc2_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP5: the second accept-socket peer did not connect (exit $peer_rc): $(cat "$tmp/up5-accept2.peer.err")"
  parse_record "$rec" "uds|UP5|" "the UP5 driver record"
  if ! up5_relations_ok; then
    then_failed "UP5: the driver record does not satisfy the UP5 field relations (record: $rec)"
  fi
  note "UP5|ok|$rec|$peer_out"
}

up6() {
  local path0="$tmp/up6.sock"
  local out rc rec peer_out peer_rc peer_pid
  local reader_served owner_worker eos_after
  local big_hex big_len slice_hex slice_len tail_hex tail_len total_hex total_len
  local peer_sent peer_sent_len

  up6_control
  start_up6_client "$path0" "$tmp/up6.peer" "$tmp/up6.peer.err"
  peer_pid="${peer_pids[${#peer_pids[@]}-1]}"

  out="$(bounded "$driver" UP6 "$path0" 2>"$tmp/up6.err")"
  rc=$?
  driver_status "the UP6 driver" "$rc" "$out" "$tmp/up6.err"
  rec="$(only_record "$out" "uds|UP6|" "the UP6 driver")"
  parse_record "$rec" "uds|UP6|" "the UP6 driver record"
  require_no_failure "the UP6 driver record"
  bound_field reader_served readerServed "the UP6 driver record"
  [ "$reader_served" = ok ] ||
    then_failed "UP6: readerServed is [$reader_served], not ok (record: $rec)"
  bound_field owner_worker ownerWorker "the UP6 driver record"
  [ "$owner_worker" = 0 ] ||
    then_failed "UP6: ownerWorker is [$owner_worker], not the accepting carrier worker 0 (record: $rec)"
  bound_field eos_after eosAfterDrain "the UP6 driver record"
  [ "$eos_after" = none ] ||
    then_failed "UP6: end of stream after the drain was [$eos_after], not none (record: $rec)"
  bound_field big_hex bigHex "the UP6 driver record"
  bound_field big_len bigLen "the UP6 driver record"
  bound_field slice_hex sliceHex "the UP6 driver record"
  bound_field slice_len sliceLen "the UP6 driver record"
  bound_field tail_hex tailHex "the UP6 driver record"
  bound_field tail_len tailLen "the UP6 driver record"
  bound_field total_hex totalHex "the UP6 driver record"
  bound_field total_len totalLen "the UP6 driver record"
  assert_hex_len "$big_hex" "$big_len" "UP6 big"
  assert_hex_len "$slice_hex" "$slice_len" "UP6 slice"
  assert_hex_len "$tail_hex" "$tail_len" "UP6 tail"
  assert_hex_len "$total_hex" "$total_len" "UP6 total"

  wait "$peer_pid"
  peer_rc=$?
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UP6: the peer did not complete its side (exit $peer_rc): $(cat "$tmp/up6.peer.err")"
  peer_out="$(cat "$tmp/up6.peer")"
  parse_record "$(only_record "$peer_out" "udsPeer|UP6|" "the UP6 peer")" \
    "udsPeer|UP6|" "the UP6 peer record"
  bound_field peer_sent sentHex "the UP6 peer record"
  bound_field peer_sent_len sentLen "the UP6 peer record"
  assert_hex_len "$peer_sent" "$peer_sent_len" "UP6 peer sent"
  [ -n "$peer_sent" ] || then_failed "UP6: the peer sent no bytes"
  parse_record "$rec" "uds|UP6|" "the UP6 driver record"
  if ! up6_windows_ok "$peer_sent"; then
    then_failed "UP6: the reader record does not bind its read windows to the peer's sent bytes (record: $rec)"
  fi
  note "UP6|ok|$rec|$peer_out"
}

build_and_link "$scenario"
case "$scenario" in
UP1) up1 ;;
UP2) up2 ;;
UP3) up3 ;;
UP4) up4 ;;
UP5) up5 ;;
UP6) up6 ;;
esac

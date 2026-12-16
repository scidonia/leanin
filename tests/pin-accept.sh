#!/usr/bin/env bash
#
# Pin-at-accept contract for ordinary/exclusive accepted connections. See tests/pin-accept.md.
#
# Build the executable once in a clean checkout:
#
#   nix develop -c lake build pinAcceptTest
#
# Then run one scenario:
#
#   nix develop -c bash tests/pin-accept.sh PA1
#
# PA1: an ordinary connection accepted by public `Listener.accept` inside a caller-owned
# `Runtime.Spawn.spawnCallerLane` is served with `Conn.servePinned`; the body entry and the receive and send
# completions are the accepting loop's thread, and the peer's bytes and the handler's bytes cross unchanged.
#
# PA2: a control connection is served on its caller-owned route; a second accepted connection is handed
# through an in-process gate to worker 1 of the accepting executor. The control and attempt connections have
# their own ordinary listener. The shared-root subcase uses a separate `sharedExec`/`sharedListener`: that
# listener is bound and public `Listener.accept` runs on its real caller/carrier loop, its peer connected
# before that accept, and the caller/carrier then hands the already-accepted connection to a general
# shared-root task for `Conn.servePinned`, which refuses it. Both attempts are refused as `userError` before
# body entry or socket work, and their peers see an empty stream. A close failure on either refused
# connection is reported, never discarded.
#
# PA3: the same shape with the second connection handed to worker 0 of a distinct executor, so the equal
# worker index does not stand in for ownership.
#
# PA4: one connection is served and then offered to `Conn.servePinned` again; the second call is refused
# and the body-entry count stays at one.
#
# PA5: an ordinary control connection is served and pinned; a connection accepted from the public
# low-level group-listener surface is refused before route installation, body entry or socket work.
#
# Exit: 0 when the selected scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup
# error (build, run, watchdog, or an absent/repeated/malformed record).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PIN_ACCEPT_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PIN_ACCEPT_BUILD_WATCHDOG:-1800}"

# The ordinary-route positive controls use the executable's fixed peer protocol. The control reply is also
# carried by each record's `controlReplyHex` field where the scenario emits one; the request is compared
# with the bytes the control body read.
readonly control_request_hex="636f6e74726f6c2d726571756573740a" # "control-request\n"
readonly control_reply_hex="636f6e74726f6c2d7265706c790a"       # "control-reply\n"

case "$scenario" in
  PA1 | PA2 | PA3 | PA4 | PA5) ;;
  *)
    printf 'setup error: usage: %s PA1|PA2|PA3|PA4|PA5\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pin-accept: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pin-accept: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the first `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Exe/PinAcceptTest.lean ]] || setup_error "LeanIn/Exe/PinAcceptTest.lean is absent"

# A zero-package checkout declares `"packages": []`, and `lake build` does not create the packages
# directory for it. Create that ignored directory here rather than requiring a package-fetching build in
# the caller's checkout; a manifest that declares packages still needs them resolved first.
if [ ! -d .lake/packages ]; then
  manifest_compact="$(tr -d '[:space:]' <lake-manifest.json)"
  case "$manifest_compact" in
    *'"packages":[]'*)
      mkdir -p .lake/packages ||
        setup_error "cannot create the ignored .lake/packages directory"
      ;;
    *)
      setup_error ".lake/packages is absent and lake-manifest.json declares packages" \
        "run 'nix develop -c lake build pinAcceptTest' so the local dependencies resolve first"
      ;;
  esac
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

readonly binary="$repo_root/.lake/build/bin/pinAcceptTest"

build_binary() {
  bounded_build lake build pinAcceptTest >"$tmp/build.log" 2>&1 ||
    setup_error "pinAcceptTest did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -x "$binary" ] || setup_error "pinAcceptTest was not produced" "$binary"
}

# run_scenario <name> <log> — the executable is the whole boundary; it prints one record and exits 0.
run_scenario() {
  local name="$1" log="$2" rc
  timeout "$watchdog" "$binary" "$name" >"$log" 2>&1
  rc=$?
  [ "$rc" -ne 124 ] || setup_error "the $name caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the $name caller exited $rc" "$(tail -n 20 "$log")"
}

# scenario_record <log> <name> — exactly one `pa|` record, and it is the selected scenario's.
scenario_record() {
  local log="$1" name="$2" count line
  count="$(grep -c '^pa|' "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the $name caller did not produce exactly one record (found $count)" "$(tail -n 20 "$log")"
  line="$(grep '^pa|' "$log" | head -1)"
  case "$line" in
    "pa|scenario=$name|"*) ;;
    *) setup_error "the produced record is not a $name record" "record: $line" ;;
  esac
  printf '%s' "$line"
}

# record_field <record> <name> <key> — the field, present exactly once.
record_field() {
  local line="$1" name="$2" key="$3" count
  count="$(printf '%s\n' "$line" | tr '|' '\n' | grep -c "^$key=" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$name record field '$key' appears $count time(s), expected exactly once" "record: $line"
  field "$line" "$key"
}

problems=()

reset_problems() {
  problems=()
}

add_problem() {
  problems+=("$1")
}

expect_field() {
  local name="$1" line="$2" key="$3" want="$4" got
  got="$(record_field "$line" "$name" "$key")"
  if [ "$got" != "$want" ]; then
    add_problem "$key='$got' (expected '$want')"
  fi
}

expect_same() {
  local name="$1" line="$2" key_a="$3" key_b="$4" va vb
  va="$(record_field "$line" "$name" "$key_a")"
  vb="$(record_field "$line" "$name" "$key_b")"
  if [ "$va" != "$vb" ]; then
    add_problem "$key_a='$va' differs from $key_b='$vb'"
  fi
}

expect_nat() {
  local name="$1" line="$2" key="$3" got
  got="$(record_field "$line" "$name" "$key")"
  is_nat "$got" || add_problem "$key='$got' is not a decimal value"
}

expect_positive() {
  local name="$1" line="$2" key="$3" got
  got="$(record_field "$line" "$name" "$key")"
  if ! is_nat "$got" || [ "$got" -eq 0 ]; then
    add_problem "$key='$got' is not a positive decimal value"
  fi
}

finish_check() {
  local name="$1" line="$2"
  if [ "${#problems[@]}" -ne 0 ]; then
    assertion_failed "$name record does not hold" "${problems[@]}" "record: $line"
  fi
}

check_pa1() {
  local log="$1" line
  line="$(scenario_record "$log" PA1)"
  reset_problems
  # The body entry and both completions run on the thread that accepted this connection.
  expect_nat PA1 "$line" acceptedLoop
  expect_same PA1 "$line" ownerTid acceptedLoop
  expect_same PA1 "$line" bodyEntry acceptedLoop
  expect_same PA1 "$line" recvCompletion acceptedLoop
  expect_same PA1 "$line" sendCompletion acceptedLoop
  # The peer's bytes are the bytes the body read, and the body's bytes are the bytes the peer received.
  expect_same PA1 "$line" handlerRecvHex clientSentHex
  expect_same PA1 "$line" handlerRecvLen clientSentLen
  expect_same PA1 "$line" handlerSentHex clientRecvHex
  expect_same PA1 "$line" handlerSentLen clientRecvLen
  expect_positive PA1 "$line" clientSentLen
  expect_positive PA1 "$line" clientRecvLen
  expect_field PA1 "$line" clientEof 1
  expect_field PA1 "$line" clientFailure none
  expect_field PA1 "$line" serve ok
  expect_field PA1 "$line" serveCloseFailure none
  expect_field PA1 "$line" failure none
  expect_field PA1 "$line" done 1
  finish_check PA1 "$line"
  printf 'pin-accept|PA1|acceptedLoop=%s|bodyEntry=%s|recvCompletion=%s|sendCompletion=%s' \
    "$(field "$line" acceptedLoop)" "$(field "$line" bodyEntry)" \
    "$(field "$line" recvCompletion)" "$(field "$line" sendCompletion)"
  printf '|handlerRecvLen=%s|clientRecvLen=%s|clientEof=%s|serve=%s|clientFailure=%s|serveCloseFailure=%s\n' \
    "$(field "$line" handlerRecvLen)" "$(field "$line" clientRecvLen)" \
    "$(field "$line" clientEof)" "$(field "$line" serve)" \
    "$(field "$line" clientFailure)" "$(field "$line" serveCloseFailure)"
}

# The control relation shared by PA2 and PA3: the body ran once, read the peer's request, and answered with
# the marker the peer read.
check_control() {
  local name="$1" line="$2"
  expect_nat "$name" "$line" controlAcceptedLoop
  expect_field "$name" "$line" controlEntries 1
  expect_field "$name" "$line" controlBodyRecvHex "$control_request_hex"
  expect_same "$name" "$line" controlClientRecvHex controlReplyHex
  expect_field "$name" "$line" controlClientEof 1
  expect_field "$name" "$line" controlClientFailure none
}

# A refused connection: no body entry, no bytes on the peer's stream, a typed refusal, and a clean close.
check_refusal() {
  local name="$1" line="$2" prefix="$3"
  local entries="${prefix}Entries" result="${prefix}Result" kind="${prefix}Kind"
  local recv_hex="${prefix}ClientRecvHex" recv_len="${prefix}ClientRecvLen"
  local eof="${prefix}ClientEof" failure="${prefix}ClientFailure" loop="${prefix}AcceptedLoop"
  expect_nat "$name" "$line" "$loop"
  expect_field "$name" "$line" "$entries" 0
  expect_field "$name" "$line" "$result" refused
  expect_field "$name" "$line" "$kind" userError
  expect_field "$name" "$line" "$recv_hex" ""
  expect_field "$name" "$line" "$recv_len" 0
  expect_field "$name" "$line" "$eof" 1
  expect_field "$name" "$line" "$failure" none
}

check_pa2() {
  local log="$1" line
  line="$(scenario_record "$log" PA2)"
  reset_problems
  check_control PA2 "$line"
  # The foreign worker's attempt is refused before body entry or socket work.
  check_refusal PA2 "$line" attempt
  # The general shared-root serve step is refused by the same wrapper. The listener is bound and accepted on a
  # real caller/carrier loop, so the accepted connection records that accepting loop identity; the refusal is
  # observed through body entry, the peer stream and the typed error.
  expect_nat PA2 "$line" sharedAcceptedLoop
  expect_field PA2 "$line" sharedEntries 0
  expect_field PA2 "$line" sharedResult refused
  expect_field PA2 "$line" sharedKind userError
  expect_field PA2 "$line" sharedClientRecvHex ""
  expect_field PA2 "$line" sharedClientRecvLen 0
  expect_field PA2 "$line" sharedClientEof 1
  expect_field PA2 "$line" sharedClientFailure none
  expect_field PA2 "$line" sharedCloseFailure none
  expect_field PA2 "$line" attemptCloseFailure none
  expect_field PA2 "$line" failure none
  expect_field PA2 "$line" done 1
  finish_check PA2 "$line"
  printf 'pin-accept|PA2|controlEntries=%s|attemptEntries=%s|attemptResult=%s|attemptKind=%s' \
    "$(field "$line" controlEntries)" "$(field "$line" attemptEntries)" \
    "$(field "$line" attemptResult)" "$(field "$line" attemptKind)"
  printf '|sharedAcceptedLoop=%s|sharedEntries=%s|sharedResult=%s|sharedKind=%s' \
    "$(field "$line" sharedAcceptedLoop)" "$(field "$line" sharedEntries)" \
    "$(field "$line" sharedResult)" "$(field "$line" sharedKind)"
  printf '|attemptClientEof=%s|sharedClientEof=%s|attemptCloseFailure=%s|sharedCloseFailure=%s' \
    "$(field "$line" attemptClientEof)" "$(field "$line" sharedClientEof)" \
    "$(field "$line" attemptCloseFailure)" "$(field "$line" sharedCloseFailure)"
  printf '|controlClientFailure=%s|attemptClientFailure=%s|sharedClientFailure=%s\n' \
    "$(field "$line" controlClientFailure)" "$(field "$line" attemptClientFailure)" \
    "$(field "$line" sharedClientFailure)"
}

check_pa3() {
  local log="$1" line
  line="$(scenario_record "$log" PA3)"
  reset_problems
  check_control PA3 "$line"
  # A worker-index match on a distinct executor is not ownership.
  check_refusal PA3 "$line" attempt
  expect_field PA3 "$line" attemptCloseFailure none
  expect_field PA3 "$line" failure none
  expect_field PA3 "$line" done 1
  finish_check PA3 "$line"
  printf 'pin-accept|PA3|controlEntries=%s|attemptEntries=%s|attemptResult=%s|attemptKind=%s' \
    "$(field "$line" controlEntries)" "$(field "$line" attemptEntries)" \
    "$(field "$line" attemptResult)" "$(field "$line" attemptKind)"
  printf '|attemptClientEof=%s|attemptCloseFailure=%s|controlClientFailure=%s|attemptClientFailure=%s\n' \
    "$(field "$line" attemptClientEof)" "$(field "$line" attemptCloseFailure)" \
    "$(field "$line" controlClientFailure)" "$(field "$line" attemptClientFailure)"
}

check_pa4() {
  local log="$1" line
  line="$(scenario_record "$log" PA4)"
  reset_problems
  expect_nat PA4 "$line" acceptedLoop
  # The first serve is the affirmative control; the second is refused and does not re-enter the body.
  expect_field PA4 "$line" bodyEntries 1
  expect_field PA4 "$line" firstResult ok
  expect_field PA4 "$line" firstReceivedHex "$control_request_hex"
  expect_field PA4 "$line" clientRecvHex "$control_reply_hex"
  expect_field PA4 "$line" clientEof 1
  expect_field PA4 "$line" clientFailure none
  expect_field PA4 "$line" secondResult refused
  expect_field PA4 "$line" secondKind userError
  expect_field PA4 "$line" serveCloseFailure none
  expect_field PA4 "$line" failure none
  expect_field PA4 "$line" done 1
  finish_check PA4 "$line"
  printf 'pin-accept|PA4|acceptedLoop=%s|bodyEntries=%s|firstResult=%s|secondResult=%s|secondKind=%s' \
    "$(field "$line" acceptedLoop)" "$(field "$line" bodyEntries)" \
    "$(field "$line" firstResult)" "$(field "$line" secondResult)" "$(field "$line" secondKind)"
  printf '|clientEof=%s|clientFailure=%s|serveCloseFailure=%s\n' \
    "$(field "$line" clientEof)" "$(field "$line" clientFailure)" \
    "$(field "$line" serveCloseFailure)"
}

check_pa5() {
  local log="$1" line pinned
  line="$(scenario_record "$log" PA5)"
  reset_problems
  # The ordinary control is pinned and served on its accepting carrier.
  expect_nat PA5 "$line" controlAcceptedLoop
  expect_field PA5 "$line" controlEntries 1
  expect_same PA5 "$line" controlClientRecvHex controlReplyHex
  expect_field PA5 "$line" controlClientEof 1
  expect_field PA5 "$line" controlClientFailure none
  # The wrapper's observable refusal is the assertion; the construction marker is recorded as a diagnostic.
  pinned="$(record_field "$line" PA5 groupPinned)"
  expect_nat PA5 "$line" groupAcceptedLoop
  expect_field PA5 "$line" groupEntries 0
  expect_field PA5 "$line" groupResult refused
  expect_field PA5 "$line" groupKind userError
  expect_field PA5 "$line" groupClientRecvHex ""
  expect_field PA5 "$line" groupClientRecvLen 0
  expect_field PA5 "$line" groupClientEof 1
  expect_field PA5 "$line" groupClientFailure none
  expect_field PA5 "$line" groupCloseFailure none
  expect_field PA5 "$line" failure none
  expect_field PA5 "$line" done 1
  finish_check PA5 "$line"
  printf 'pin-accept|PA5|controlEntries=%s|groupPinned=%s|groupEntries=%s|groupResult=%s|groupKind=%s' \
    "$(field "$line" controlEntries)" "$pinned" "$(field "$line" groupEntries)" \
    "$(field "$line" groupResult)" "$(field "$line" groupKind)"
  printf '|groupClientEof=%s|groupCloseFailure=%s|controlClientFailure=%s|groupClientFailure=%s\n' \
    "$(field "$line" groupClientEof)" "$(field "$line" groupCloseFailure)" \
    "$(field "$line" controlClientFailure)" "$(field "$line" groupClientFailure)"
}

build_binary

case "$scenario" in
  PA1)
    run_scenario PA1 "$tmp/pa1.log"
    check_pa1 "$tmp/pa1.log"
    ;;
  PA2)
    run_scenario PA2 "$tmp/pa2.log"
    check_pa2 "$tmp/pa2.log"
    ;;
  PA3)
    run_scenario PA3 "$tmp/pa3.log"
    check_pa3 "$tmp/pa3.log"
    ;;
  PA4)
    run_scenario PA4 "$tmp/pa4.log"
    check_pa4 "$tmp/pa4.log"
    ;;
  PA5)
    run_scenario PA5 "$tmp/pa5.log"
    check_pa5 "$tmp/pa5.log"
    ;;
esac

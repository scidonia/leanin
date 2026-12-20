#!/usr/bin/env bash
#
# Connected-stream finish contract fixture. See tests/connected-stream-finish-contract.md.
#
# Usage (one scenario per invocation):
#
#   nix develop -c bash tests/connected-stream-finish-contract.sh CF1
#   ...
#   nix develop -c bash tests/connected-stream-finish-contract.sh CF12
#   nix develop -c bash tests/connected-stream-finish-contract.sh CF13
#
# Setup builds the controls target and the link objects for the imported networking modules, compiles
# tests/connected-stream-finish-contract.lean to a temporary caller, links it against the filtered controls
# response file plus the module objects the response omits, and stages only local peers under a temporary
# directory. No tracked executable or Lake target is added.
#
# Exit statuses:
#   0   every named field and relation holds
#   1   the scenario's own Then failed (a shape-valid subject record with a missing, repeated, empty,
#       reordered or wrong-valued field, or a wrong byte relation), or the subject process ran and exited
#       nonzero for a reason other than setup
#   2   setup only (build, compile, link, missing python3, peer/listener/port/socket-path staging failure,
#       structurally malformed or absent peer record, subject setup exit 2, usage, or a staging watchdog)
#   124 the subject outlived its bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'connected-stream-finish-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_STREAMFINISH_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_STREAMFINISH_BUILD_WATCHDOG:-1800}"
readonly scenario="${1:-}"
readonly FINISH_UNSUPPORTED_MESSAGE="Io: the connection does not support a write-side finish"
readonly STOPPED_LOOP_MESSAGE="Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop"

case "$scenario" in
CF1 | CF2 | CF3 | CF4 | CF5 | CF6 | CF7 | CF8 | CF9 | CF10 | CF11 | CF12 | CF13) ;;
*)
  printf 'connected-stream-finish-contract: SETUP ERROR: usage: %s CF1|CF2|CF3|CF4|CF5|CF6|CF7|CF8|CF9|CF10|CF11|CF12|CF13\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf 'connected-stream-finish-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'connected-stream-finish-contract: %s THEN FAILED: %s\n' "$scenario" "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

watchdog_expired() {
  printf 'connected-stream-finish-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$scenario" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() {
  printf 'connected-stream-finish-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$scenario" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

# subject_status <what> <rc> <stdout-file> <stderr-file> — classify one subject invocation.
subject_status() {
  local what="$1" rc="$2" outfile="$3" errfile="$4" out err
  out="$(cat "$outfile" 2>/dev/null || true)"
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$what" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$what" "stdout: [$out]" "stderr: [$err]" ;;
  125 | 126 | 127)
    setup_error "$what: GNU timeout could not run the subject (exit $rc)" "stdout: [$out]" "stderr: [$err]"
    ;;
  2)
    setup_error "$what: the subject reported a fixture setup failure (exit 2)" "stdout: [$out]" "stderr: [$err]"
    ;;
  *)
    then_failed "$what: the subject exited $rc" "stdout: [$out]" "stderr: [$err]"
    ;;
  esac
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
peer_pids=()
cleanup() {
  local pid
  for pid in "${peer_pids[@]:-}"; do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record reading ------------------------------------------------------------------------------

tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

# field <key> <record> — the record's single nonempty key= value. Absent, repeated or empty fails.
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

# bound_field <var> <key> <record> <what> — bind a subject record's single nonempty field.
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

# record_is <fields> <key>... — true when the fields split into exactly the named key=value fields in order,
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

# case_record <file> <case-id> <what> — the single subject record line for that case in the file.
# Absent or repeated subject records are the subject's observable outcome and fail its Then.
case_record() {
  local file="$1" id="$2" what="$3" line
  local -a matches=()
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$line" ] || continue
      case "$line" in
      "record:streamfinish|case=$id|"*) matches+=("$line") ;;
      esac
    done < "$file"
  fi
  [ "${#matches[@]}" -eq 1 ] ||
    then_failed "$what did not produce exactly one record:streamfinish|case=$id| line (found ${#matches[@]})" \
      "output: [$(head -c 500 "$file" 2>/dev/null || true)]"
  printf '%s' "${matches[0]}"
}

# peer_record <file> <case-id> <what> — the single peer record line in the peer's result file. A missing,
# repeated or structurally malformed peer output is a setup failure, not a subject Then failure.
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
  "SFPEER|case=$id|"*) : ;;
  *) setup_error "$what: the peer record does not start SFPEER|case=$id|" \
       "content: [${lines[0]}]" ;;
  esac
  printf '%s' "${lines[0]}"
}

# peer_record_is <record> <case-id> <what> <key>... — check the exact ordered peer fields; returns nonzero on
# any structural mismatch (caller treats malformed peer output as setup).
peer_record_is() {
  local rec="$1" id="$2" what="$3"
  shift 3
  local -a want=("$@")
  case "$rec" in
  "SFPEER|case=$id|"*) : ;;
  *) return 1 ;;
  esac
  local tail="${rec#"SFPEER|case=$id|"}"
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

require_hex() {
  local hex="$1" len="$2" what="$3" rec="$4"
  require_decimal "$len" "$what length" "$rec"
  hex_valid "$hex" "$len" ||
    then_failed "$what [$hex] is not lower-case even-length hex of length $len (record: [$rec])"
}

# Vocabulary detectors.
finish_kind_valid() {
  case "$1" in ok | unsupported | stream | noProgress | closed | busy) return 0 ;; *) return 1 ;; esac
}
writer_kind_valid() {
  case "$1" in ok | stream | noProgress | closed | busy) return 0 ;; *) return 1 ;; esac
}
io_kind_valid() {
  case "$1" in userError | other) return 0 ;; *) return 1 ;; esac
}
net_word_valid() {
  case "$1" in connect | dns | deadline | cancelled | busy | closed | io) return 0 ;; *) return 1 ;; esac
}
close_outcome_valid() {
  case "$1" in
  ok | error | error:userError | error:other | error:connect | error:dns | error:deadline | error:cancelled | error:busy | error:closed | error:io) return 0 ;;
  *) return 1 ;;
  esac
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

finish_kind() {
  local value="$1" what="$2" rec="$3"
  finish_kind_valid "$value" || then_failed "$what [$value] is not a declared finish kind (record: [$rec])"
}
writer_kind() {
  local value="$1" what="$2" rec="$3"
  writer_kind_valid "$value" || then_failed "$what [$value] is not a declared writer kind (record: [$rec])"
}
io_kind() {
  local value="$1" what="$2" rec="$3"
  io_kind_valid "$value" || then_failed "$what [$value] is not a declared IO.Error kind (record: [$rec])"
}
net_word() {
  local value="$1" what="$2" rec="$3"
  net_word_valid "$value" || then_failed "$what [$value] is not a declared LeanIn.Net.Error word (record: [$rec])"
}
close_outcome() {
  local value="$1" what="$2" rec="$3"
  close_outcome_valid "$value" || then_failed "$what [$value] is not an ok/error close outcome (record: [$rec])"
}

# Detector self-controls: the same parser and vocabulary checks accept the canonical declared shape and reject
# the near misses. A false self-control is a setup error.
self_control() {
  local canon='record:streamfinish|case=CF1|payloadHex=6162|payloadLen=2|done=1'
  local fields
  fields="$(fields_of "$canon")"
  record_is "$fields" payloadHex payloadLen done ||
    setup_error "self-control: record parser rejected the canonical declared shape"
  record_is "payloadHex=6162|done=1" payloadHex payloadLen done &&
    setup_error "self-control: record parser accepted a missing field"
  record_is "payloadHex=6162|payloadHex=6162|payloadLen=2|done=1" payloadHex payloadLen done &&
    setup_error "self-control: record parser accepted a duplicated field"
  record_is "payloadHex=|payloadLen=2|done=1" payloadHex payloadLen done &&
    setup_error "self-control: record parser accepted an empty value"
  record_is "payloadHex=6162|payloadLen=2|extra=1|done=1" payloadHex payloadLen done &&
    setup_error "self-control: record parser accepted an extra field"
  record_is "payloadLen=2|payloadHex=6162|done=1" payloadHex payloadLen done &&
    setup_error "self-control: record parser accepted a reordered field"
  hex_valid 6162 2 || setup_error "self-control: require_hex rejected canonical lowercase hex"
  hex_valid 6162 3 && setup_error "self-control: require_hex accepted a wrong length"
  hex_valid 616 2 && setup_error "self-control: require_hex accepted odd-length hex"
  hex_valid 61A2 2 && setup_error "self-control: require_hex accepted uppercase hex"
  hex_valid 61zz 2 && setup_error "self-control: require_hex accepted non-hex"
  local v
  for v in ok unsupported stream noProgress closed busy; do
    finish_kind_valid "$v" || setup_error "self-control: finish_kind detector rejected $v"
  done
  finish_kind_valid bogus && setup_error "self-control: finish_kind detector accepted an unknown token"
  for v in ok stream noProgress closed busy; do
    writer_kind_valid "$v" || setup_error "self-control: writer_kind detector rejected $v"
  done
  writer_kind_valid bogus && setup_error "self-control: writer_kind detector accepted an unknown token"
  for v in userError other; do
    io_kind_valid "$v" || setup_error "self-control: io_kind detector rejected $v"
  done
  io_kind_valid bogus && setup_error "self-control: io_kind detector accepted an unknown token"
  for v in connect dns deadline cancelled busy closed io; do
    net_word_valid "$v" || setup_error "self-control: net_word detector rejected $v"
  done
  net_word_valid bogus && setup_error "self-control: net_word detector accepted an unknown token"
}

self_control

# --- setup ---------------------------------------------------------------------------------------

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" name obj
  bounded_build lake build controls LeanIn.Net.BufWriter:o LeanIn.Net.SelfStdio:o LeanIn.Net.Unix:o \
    >"$tmp/build.log" 2>&1 ||
    setup_error "the controls target or link objects did not build" "$(tail -n 30 "$tmp/build.log")"
  [ -f "$rsp" ] || setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" > "$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Net/BufWriter Net/SelfStdio Net/Unix; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] || setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >> "$link"
    fi
  done
  bounded_build lake env lean --stdin -c "$tmp/caller.c" < tests/connected-stream-finish-contract.lean \
    >"$tmp/lean.log" 2>&1 ||
    setup_error "the contract caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/caller.c" ] || setup_error "the contract caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/caller.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the contract caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the contract caller was not produced"
  SELF="$(realpath "$tmp/caller")"
}

require_python() {
  command -v python3 >/dev/null 2>&1 ||
    setup_error "python3 is absent; the local loopback peer needs it"
}

# wait_for_file_line <file> <regex> <pid> — bounded poll for a staging marker; expiry or early exit is setup.
wait_for_file_line() {
  local file="$1" pattern="$2" pid="$3" attempt
  for attempt in $(seq 1 1500); do
    if [ -f "$file" ] && grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

start_peer() {
  local script="$1" out="$2" err="$3"
  shift 3
  timeout "$WATCHDOG" python3 - "$@" >"$out" 2>"$err" <<<"$script" &
  peer_pid=$!
  peer_pids+=("$peer_pid")
}

wait_peer() {
  local pid="$1" errfile="$2" what="$3" rc
  wait "$pid"
  rc=$?
  case "$rc" in
  0) return 0 ;;
  124) setup_error "$what: the peer outlived its bound (staging watchdog)" "$(tail -n 20 "$errfile" 2>/dev/null || true)" ;;
  137) setup_error "$what: the peer was terminated by SIGKILL" "$(tail -n 20 "$errfile" 2>/dev/null || true)" ;;
  *)
    setup_error "$what: the peer exited $rc" "$(tail -n 20 "$errfile" 2>/dev/null || true)"
    ;;
  esac
}

# check_record_shape <record> <what> <key>... — exact ordered fields for a subject record, then done=1.
check_record_shape() {
  local rec="$1" what="$2"
  shift 2
  record_is "$(fields_of "$rec")" "$@" ||
    then_failed "$what: the record does not have exactly the declared fields in order (record: [$rec])"
  require_done "$rec" "$what"
}

# check_hex_field <record> <hexkey> <lenkey> <what> — bind the paired hex/len fields, validate and print them
# as two lines? The caller compares direct values; this checks the lexical contract only.
check_hex_pair() {
  local rec="$1" hkey="$2" lkey="$3" what="$4" hex len
  bound_field hex "$hkey" "$rec" "$what"
  bound_field len "$lkey" "$rec" "$what"
  require_hex "$hex" "$len" "$what $hkey" "$rec"
}

expect_eq() {
  local actual="$1" expected="$2" what="$3" rec="$4"
  [ "$actual" = "$expected" ] ||
    then_failed "$what is [$actual], expected [$expected] (record: [$rec])"
}

# --- CF1 -----------------------------------------------------------------------------------------

check_cf1() {
  local rec payloadHex payloadLen preCloseEvents preCloseWrittenHex preCloseWrittenLen
  local preCloseFinishCalls preCloseCloseCalls readAfterHex readAfterLen finish1 finish2 writeAfter
  local flushAfter close1 close2 postCloseEvents postCloseCloseCalls postCloseFinishCalls finishAfterClose
  local emptyFinish1 emptyFinish2 emptyEvents emptyFinishCalls emptyCloseCalls
  rec="$(case_record "$tmp/out" CF1 "CF1")"
  check_record_shape "$rec" "CF1 record" payloadHex payloadLen preCloseEvents preCloseWrittenHex \
    preCloseWrittenLen preCloseFinishCalls preCloseCloseCalls readAfterHex readAfterLen finish1 finish2 \
    writeAfter flushAfter close1 close2 postCloseEvents postCloseCloseCalls postCloseFinishCalls \
    finishAfterClose emptyFinish1 emptyFinish2 emptyEvents emptyFinishCalls emptyCloseCalls done
  bound_field payloadHex payloadHex "$rec" "CF1 record"
  bound_field payloadLen payloadLen "$rec" "CF1 record"
  require_hex "$payloadHex" "$payloadLen" "CF1 payloadHex" "$rec"
  expect_eq "$payloadHex" 66696e6973682d6d65 "CF1 payloadHex" "$rec"
  expect_eq "$payloadLen" 9 "CF1 payloadLen" "$rec"
  bound_field preCloseEvents preCloseEvents "$rec" "CF1 record"
  expect_eq "$preCloseEvents" write,flush,finish "CF1 preCloseEvents" "$rec"
  bound_field preCloseWrittenHex preCloseWrittenHex "$rec" "CF1 record"
  bound_field preCloseWrittenLen preCloseWrittenLen "$rec" "CF1 record"
  require_hex "$preCloseWrittenHex" "$preCloseWrittenLen" "CF1 preCloseWrittenHex" "$rec"
  expect_eq "$preCloseWrittenHex" "$payloadHex" "CF1 preCloseWrittenHex" "$rec"
  expect_eq "$preCloseWrittenLen" "$payloadLen" "CF1 preCloseWrittenLen" "$rec"
  bound_field preCloseFinishCalls preCloseFinishCalls "$rec" "CF1 record"
  require_decimal "$preCloseFinishCalls" "CF1 preCloseFinishCalls" "$rec"
  expect_eq "$preCloseFinishCalls" 1 "CF1 preCloseFinishCalls" "$rec"
  bound_field preCloseCloseCalls preCloseCloseCalls "$rec" "CF1 record"
  require_decimal "$preCloseCloseCalls" "CF1 preCloseCloseCalls" "$rec"
  expect_eq "$preCloseCloseCalls" 0 "CF1 preCloseCloseCalls" "$rec"
  bound_field readAfterHex readAfterHex "$rec" "CF1 record"
  bound_field readAfterLen readAfterLen "$rec" "CF1 record"
  require_hex "$readAfterHex" "$readAfterLen" "CF1 readAfterHex" "$rec"
  expect_eq "$readAfterHex" 726561642d6261636b "CF1 readAfterHex" "$rec"
  expect_eq "$readAfterLen" 9 "CF1 readAfterLen" "$rec"
  bound_field finish1 finish1 "$rec" "CF1 record"
  finish_kind "$finish1" "CF1 finish1" "$rec"
  expect_eq "$finish1" ok "CF1 finish1" "$rec"
  bound_field finish2 finish2 "$rec" "CF1 record"
  finish_kind "$finish2" "CF1 finish2" "$rec"
  expect_eq "$finish2" ok "CF1 finish2" "$rec"
  bound_field writeAfter writeAfter "$rec" "CF1 record"
  writer_kind "$writeAfter" "CF1 writeAfter" "$rec"
  expect_eq "$writeAfter" closed "CF1 writeAfter" "$rec"
  bound_field flushAfter flushAfter "$rec" "CF1 record"
  writer_kind "$flushAfter" "CF1 flushAfter" "$rec"
  expect_eq "$flushAfter" closed "CF1 flushAfter" "$rec"
  bound_field close1 close1 "$rec" "CF1 record"
  writer_kind "$close1" "CF1 close1" "$rec"
  expect_eq "$close1" ok "CF1 close1" "$rec"
  bound_field close2 close2 "$rec" "CF1 record"
  writer_kind "$close2" "CF1 close2" "$rec"
  expect_eq "$close2" ok "CF1 close2" "$rec"
  bound_field postCloseEvents postCloseEvents "$rec" "CF1 record"
  expect_eq "$postCloseEvents" write,flush,finish,close "CF1 postCloseEvents" "$rec"
  bound_field postCloseCloseCalls postCloseCloseCalls "$rec" "CF1 record"
  require_decimal "$postCloseCloseCalls" "CF1 postCloseCloseCalls" "$rec"
  expect_eq "$postCloseCloseCalls" 1 "CF1 postCloseCloseCalls" "$rec"
  bound_field postCloseFinishCalls postCloseFinishCalls "$rec" "CF1 record"
  require_decimal "$postCloseFinishCalls" "CF1 postCloseFinishCalls" "$rec"
  expect_eq "$postCloseFinishCalls" 1 "CF1 postCloseFinishCalls" "$rec"
  bound_field finishAfterClose finishAfterClose "$rec" "CF1 record"
  finish_kind "$finishAfterClose" "CF1 finishAfterClose" "$rec"
  expect_eq "$finishAfterClose" closed "CF1 finishAfterClose" "$rec"
  bound_field emptyFinish1 emptyFinish1 "$rec" "CF1 record"
  finish_kind "$emptyFinish1" "CF1 emptyFinish1" "$rec"
  expect_eq "$emptyFinish1" ok "CF1 emptyFinish1" "$rec"
  bound_field emptyFinish2 emptyFinish2 "$rec" "CF1 record"
  finish_kind "$emptyFinish2" "CF1 emptyFinish2" "$rec"
  expect_eq "$emptyFinish2" ok "CF1 emptyFinish2" "$rec"
  bound_field emptyEvents emptyEvents "$rec" "CF1 record"
  expect_eq "$emptyEvents" flush,finish "CF1 emptyEvents" "$rec"
  bound_field emptyFinishCalls emptyFinishCalls "$rec" "CF1 record"
  require_decimal "$emptyFinishCalls" "CF1 emptyFinishCalls" "$rec"
  expect_eq "$emptyFinishCalls" 1 "CF1 emptyFinishCalls" "$rec"
  bound_field emptyCloseCalls emptyCloseCalls "$rec" "CF1 record"
  require_decimal "$emptyCloseCalls" "CF1 emptyCloseCalls" "$rec"
  expect_eq "$emptyCloseCalls" 0 "CF1 emptyCloseCalls" "$rec"
  printf 'connected-stream-finish-contract|CF1|ok\n'
}

# --- CF2 -----------------------------------------------------------------------------------------

check_cf2() {
  local rec unsupportedFinish eventsAfterUnsupported bufferedLenAfter flushAfterKind flushedHex flushedLen
  local streamNoneFinish receiveOnlyFinish closedFinish closedFinishCarrierCalls supportedFinish
  local supportedFinishCarrierCalls
  rec="$(case_record "$tmp/out" CF2 "CF2")"
  check_record_shape "$rec" "CF2 record" unsupportedFinish eventsAfterUnsupported bufferedLenAfter \
    flushAfterKind flushedHex flushedLen streamNoneFinish receiveOnlyFinish closedFinish \
    closedFinishCarrierCalls supportedFinish supportedFinishCarrierCalls done
  bound_field unsupportedFinish unsupportedFinish "$rec" "CF2 record"
  finish_kind "$unsupportedFinish" "CF2 unsupportedFinish" "$rec"
  expect_eq "$unsupportedFinish" unsupported "CF2 unsupportedFinish" "$rec"
  bound_field eventsAfterUnsupported eventsAfterUnsupported "$rec" "CF2 record"
  expect_eq "$eventsAfterUnsupported" none "CF2 eventsAfterUnsupported" "$rec"
  bound_field bufferedLenAfter bufferedLenAfter "$rec" "CF2 record"
  require_decimal "$bufferedLenAfter" "CF2 bufferedLenAfter" "$rec"
  expect_eq "$bufferedLenAfter" 13 "CF2 bufferedLenAfter" "$rec"
  bound_field flushAfterKind flushAfterKind "$rec" "CF2 record"
  writer_kind "$flushAfterKind" "CF2 flushAfterKind" "$rec"
  expect_eq "$flushAfterKind" ok "CF2 flushAfterKind" "$rec"
  bound_field flushedHex flushedHex "$rec" "CF2 record"
  bound_field flushedLen flushedLen "$rec" "CF2 record"
  require_hex "$flushedHex" "$flushedLen" "CF2 flushedHex" "$rec"
  expect_eq "$flushedHex" 6b6565702d6275666665726564 "CF2 flushedHex" "$rec"
  expect_eq "$flushedLen" 13 "CF2 flushedLen" "$rec"
  bound_field streamNoneFinish streamNoneFinish "$rec" "CF2 record"
  finish_kind "$streamNoneFinish" "CF2 streamNoneFinish" "$rec"
  expect_eq "$streamNoneFinish" unsupported "CF2 streamNoneFinish" "$rec"
  bound_field receiveOnlyFinish receiveOnlyFinish "$rec" "CF2 record"
  finish_kind "$receiveOnlyFinish" "CF2 receiveOnlyFinish" "$rec"
  expect_eq "$receiveOnlyFinish" unsupported "CF2 receiveOnlyFinish" "$rec"
  bound_field closedFinish closedFinish "$rec" "CF2 record"
  finish_kind "$closedFinish" "CF2 closedFinish" "$rec"
  expect_eq "$closedFinish" closed "CF2 closedFinish" "$rec"
  bound_field closedFinishCarrierCalls closedFinishCarrierCalls "$rec" "CF2 record"
  require_decimal "$closedFinishCarrierCalls" "CF2 closedFinishCarrierCalls" "$rec"
  expect_eq "$closedFinishCarrierCalls" 0 "CF2 closedFinishCarrierCalls" "$rec"
  bound_field supportedFinish supportedFinish "$rec" "CF2 record"
  finish_kind "$supportedFinish" "CF2 supportedFinish" "$rec"
  expect_eq "$supportedFinish" ok "CF2 supportedFinish" "$rec"
  bound_field supportedFinishCarrierCalls supportedFinishCarrierCalls "$rec" "CF2 record"
  require_decimal "$supportedFinishCarrierCalls" "CF2 supportedFinishCarrierCalls" "$rec"
  expect_eq "$supportedFinishCarrierCalls" 1 "CF2 supportedFinishCarrierCalls" "$rec"
  printf 'connected-stream-finish-contract|CF2|ok\n'
}

# --- CF3 -----------------------------------------------------------------------------------------

check_cf3() {
  local rec busyFinish busyAfterRelease busyWrittenHex busyWrittenLen noProgressFinish
  local noProgressBufferedLen noProgressRetry noProgressWrittenHex noProgressWrittenLen noProgressFinishCalls
  local flushFailFinish flushFailDetail flushFailWriteAfter flushFailFlushAfter flushFailFinishAgain
  local flushFailClose1 flushFailClose2 flushFailFinishAfterClose flushFailCloseCalls
  local finishFailResult finishFailDetail finishFailClose finishFailCloseCalls
  local storedFailFinish storedFailDetail storedFailCarrierCallsDelta
  rec="$(case_record "$tmp/out" CF3 "CF3")"
  check_record_shape "$rec" "CF3 record" busyFinish busyAfterRelease busyWrittenHex busyWrittenLen \
    noProgressFinish noProgressBufferedLen noProgressRetry noProgressWrittenHex noProgressWrittenLen \
    noProgressFinishCalls flushFailFinish flushFailDetail flushFailWriteAfter flushFailFlushAfter \
    flushFailFinishAgain flushFailClose1 flushFailClose2 flushFailFinishAfterClose flushFailCloseCalls \
    finishFailResult finishFailDetail finishFailClose finishFailCloseCalls storedFailFinish storedFailDetail \
    storedFailCarrierCallsDelta done
  bound_field busyFinish busyFinish "$rec" "CF3 record"
  finish_kind "$busyFinish" "CF3 busyFinish" "$rec"
  expect_eq "$busyFinish" busy "CF3 busyFinish" "$rec"
  bound_field busyAfterRelease busyAfterRelease "$rec" "CF3 record"
  finish_kind "$busyAfterRelease" "CF3 busyAfterRelease" "$rec"
  expect_eq "$busyAfterRelease" ok "CF3 busyAfterRelease" "$rec"
  bound_field busyWrittenHex busyWrittenHex "$rec" "CF3 record"
  bound_field busyWrittenLen busyWrittenLen "$rec" "CF3 record"
  require_hex "$busyWrittenHex" "$busyWrittenLen" "CF3 busyWrittenHex" "$rec"
  expect_eq "$busyWrittenHex" 62757379 "CF3 busyWrittenHex" "$rec"
  expect_eq "$busyWrittenLen" 4 "CF3 busyWrittenLen" "$rec"
  bound_field noProgressFinish noProgressFinish "$rec" "CF3 record"
  finish_kind "$noProgressFinish" "CF3 noProgressFinish" "$rec"
  expect_eq "$noProgressFinish" noProgress "CF3 noProgressFinish" "$rec"
  bound_field noProgressBufferedLen noProgressBufferedLen "$rec" "CF3 record"
  require_decimal "$noProgressBufferedLen" "CF3 noProgressBufferedLen" "$rec"
  expect_eq "$noProgressBufferedLen" 4 "CF3 noProgressBufferedLen" "$rec"
  bound_field noProgressRetry noProgressRetry "$rec" "CF3 record"
  finish_kind "$noProgressRetry" "CF3 noProgressRetry" "$rec"
  expect_eq "$noProgressRetry" ok "CF3 noProgressRetry" "$rec"
  bound_field noProgressWrittenHex noProgressWrittenHex "$rec" "CF3 record"
  bound_field noProgressWrittenLen noProgressWrittenLen "$rec" "CF3 record"
  require_hex "$noProgressWrittenHex" "$noProgressWrittenLen" "CF3 noProgressWrittenHex" "$rec"
  expect_eq "$noProgressWrittenHex" 686f6c64 "CF3 noProgressWrittenHex" "$rec"
  expect_eq "$noProgressWrittenLen" 4 "CF3 noProgressWrittenLen" "$rec"
  bound_field noProgressFinishCalls noProgressFinishCalls "$rec" "CF3 record"
  require_decimal "$noProgressFinishCalls" "CF3 noProgressFinishCalls" "$rec"
  expect_eq "$noProgressFinishCalls" 1 "CF3 noProgressFinishCalls" "$rec"
  bound_field flushFailFinish flushFailFinish "$rec" "CF3 record"
  finish_kind "$flushFailFinish" "CF3 flushFailFinish" "$rec"
  expect_eq "$flushFailFinish" stream "CF3 flushFailFinish" "$rec"
  bound_field flushFailDetail flushFailDetail "$rec" "CF3 record"
  expect_eq "$flushFailDetail" flush-refused "CF3 flushFailDetail" "$rec"
  bound_field flushFailWriteAfter flushFailWriteAfter "$rec" "CF3 record"
  writer_kind "$flushFailWriteAfter" "CF3 flushFailWriteAfter" "$rec"
  expect_eq "$flushFailWriteAfter" stream "CF3 flushFailWriteAfter" "$rec"
  bound_field flushFailFlushAfter flushFailFlushAfter "$rec" "CF3 record"
  writer_kind "$flushFailFlushAfter" "CF3 flushFailFlushAfter" "$rec"
  expect_eq "$flushFailFlushAfter" stream "CF3 flushFailFlushAfter" "$rec"
  bound_field flushFailFinishAgain flushFailFinishAgain "$rec" "CF3 record"
  finish_kind "$flushFailFinishAgain" "CF3 flushFailFinishAgain" "$rec"
  expect_eq "$flushFailFinishAgain" stream "CF3 flushFailFinishAgain" "$rec"
  bound_field flushFailClose1 flushFailClose1 "$rec" "CF3 record"
  writer_kind "$flushFailClose1" "CF3 flushFailClose1" "$rec"
  expect_eq "$flushFailClose1" stream "CF3 flushFailClose1" "$rec"
  bound_field flushFailClose2 flushFailClose2 "$rec" "CF3 record"
  writer_kind "$flushFailClose2" "CF3 flushFailClose2" "$rec"
  expect_eq "$flushFailClose2" ok "CF3 flushFailClose2" "$rec"
  bound_field flushFailFinishAfterClose flushFailFinishAfterClose "$rec" "CF3 record"
  finish_kind "$flushFailFinishAfterClose" "CF3 flushFailFinishAfterClose" "$rec"
  expect_eq "$flushFailFinishAfterClose" closed "CF3 flushFailFinishAfterClose" "$rec"
  bound_field flushFailCloseCalls flushFailCloseCalls "$rec" "CF3 record"
  require_decimal "$flushFailCloseCalls" "CF3 flushFailCloseCalls" "$rec"
  expect_eq "$flushFailCloseCalls" 1 "CF3 flushFailCloseCalls" "$rec"
  bound_field finishFailResult finishFailResult "$rec" "CF3 record"
  finish_kind "$finishFailResult" "CF3 finishFailResult" "$rec"
  expect_eq "$finishFailResult" stream "CF3 finishFailResult" "$rec"
  bound_field finishFailDetail finishFailDetail "$rec" "CF3 record"
  expect_eq "$finishFailDetail" finish-refused "CF3 finishFailDetail" "$rec"
  bound_field finishFailClose finishFailClose "$rec" "CF3 record"
  writer_kind "$finishFailClose" "CF3 finishFailClose" "$rec"
  expect_eq "$finishFailClose" stream "CF3 finishFailClose" "$rec"
  bound_field finishFailCloseCalls finishFailCloseCalls "$rec" "CF3 record"
  require_decimal "$finishFailCloseCalls" "CF3 finishFailCloseCalls" "$rec"
  expect_eq "$finishFailCloseCalls" 1 "CF3 finishFailCloseCalls" "$rec"
  bound_field storedFailFinish storedFailFinish "$rec" "CF3 record"
  finish_kind "$storedFailFinish" "CF3 storedFailFinish" "$rec"
  expect_eq "$storedFailFinish" stream "CF3 storedFailFinish" "$rec"
  bound_field storedFailDetail storedFailDetail "$rec" "CF3 record"
  expect_eq "$storedFailDetail" write-broke "CF3 storedFailDetail" "$rec"
  bound_field storedFailCarrierCallsDelta storedFailCarrierCallsDelta "$rec" "CF3 record"
  require_decimal "$storedFailCarrierCallsDelta" "CF3 storedFailCarrierCallsDelta" "$rec"
  expect_eq "$storedFailCarrierCallsDelta" 0 "CF3 storedFailCarrierCallsDelta" "$rec"
  printf 'connected-stream-finish-contract|CF3|ok\n'
}

# --- CF4 -----------------------------------------------------------------------------------------

check_cf4() {
  local rec sendFinish1 sendFinish2 engineFinCalls sentHex sentLen recvAfterHex recvAfterLen
  local resetFinish resetDetail stopFinish stopDetail closedFinish closedDetail idleFinish idleDetail
  local recvOnlyFinish
  rec="$(case_record "$tmp/out" CF4 "CF4")"
  check_record_shape "$rec" "CF4 record" sendFinish1 sendFinish2 engineFinCalls sentHex sentLen \
    recvAfterHex recvAfterLen resetFinish resetDetail stopFinish stopDetail closedFinish closedDetail \
    idleFinish idleDetail recvOnlyFinish done
  bound_field sendFinish1 sendFinish1 "$rec" "CF4 record"
  finish_kind "$sendFinish1" "CF4 sendFinish1" "$rec"
  expect_eq "$sendFinish1" ok "CF4 sendFinish1" "$rec"
  bound_field sendFinish2 sendFinish2 "$rec" "CF4 record"
  finish_kind "$sendFinish2" "CF4 sendFinish2" "$rec"
  expect_eq "$sendFinish2" ok "CF4 sendFinish2" "$rec"
  bound_field engineFinCalls engineFinCalls "$rec" "CF4 record"
  require_decimal "$engineFinCalls" "CF4 engineFinCalls" "$rec"
  expect_eq "$engineFinCalls" 1 "CF4 engineFinCalls" "$rec"
  bound_field sentHex sentHex "$rec" "CF4 record"
  bound_field sentLen sentLen "$rec" "CF4 record"
  require_hex "$sentHex" "$sentLen" "CF4 sentHex" "$rec"
  expect_eq "$sentHex" 72657175657374 "CF4 sentHex" "$rec"
  expect_eq "$sentLen" 7 "CF4 sentLen" "$rec"
  bound_field recvAfterHex recvAfterHex "$rec" "CF4 record"
  bound_field recvAfterLen recvAfterLen "$rec" "CF4 record"
  require_hex "$recvAfterHex" "$recvAfterLen" "CF4 recvAfterHex" "$rec"
  expect_eq "$recvAfterHex" 7265706c79 "CF4 recvAfterHex" "$rec"
  expect_eq "$recvAfterLen" 5 "CF4 recvAfterLen" "$rec"
  bound_field resetFinish resetFinish "$rec" "CF4 record"
  finish_kind "$resetFinish" "CF4 resetFinish" "$rec"
  expect_eq "$resetFinish" stream "CF4 resetFinish" "$rec"
  bound_field resetDetail resetDetail "$rec" "CF4 record"
  expect_eq "$resetDetail" reset "CF4 resetDetail" "$rec"
  bound_field stopFinish stopFinish "$rec" "CF4 record"
  finish_kind "$stopFinish" "CF4 stopFinish" "$rec"
  expect_eq "$stopFinish" stream "CF4 stopFinish" "$rec"
  bound_field stopDetail stopDetail "$rec" "CF4 record"
  expect_eq "$stopDetail" stopSending "CF4 stopDetail" "$rec"
  bound_field closedFinish closedFinish "$rec" "CF4 record"
  finish_kind "$closedFinish" "CF4 closedFinish" "$rec"
  expect_eq "$closedFinish" stream "CF4 closedFinish" "$rec"
  bound_field closedDetail closedDetail "$rec" "CF4 record"
  expect_eq "$closedDetail" closed "CF4 closedDetail" "$rec"
  bound_field idleFinish idleFinish "$rec" "CF4 record"
  finish_kind "$idleFinish" "CF4 idleFinish" "$rec"
  expect_eq "$idleFinish" stream "CF4 idleFinish" "$rec"
  bound_field idleDetail idleDetail "$rec" "CF4 idleDetail"
  expect_eq "$idleDetail" idleTimeout "CF4 idleDetail" "$rec"
  bound_field recvOnlyFinish recvOnlyFinish "$rec" "CF4 record"
  finish_kind "$recvOnlyFinish" "CF4 recvOnlyFinish" "$rec"
  expect_eq "$recvOnlyFinish" unsupported "CF4 recvOnlyFinish" "$rec"
  printf 'connected-stream-finish-contract|CF4|ok\n'
}

# --- CF5 -----------------------------------------------------------------------------------------

cf5_peer_py() {
  cat <<'PY'
import socket
import sys

record_path = sys.argv[1]
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(1)
print(server.getsockname()[1], flush=True)
conn, _ = server.accept()
conn.settimeout(30)
data = b""
eof = 0
while True:
    chunk = conn.recv(4096)
    if not chunk:
        eof = 1
        break
    data += chunk
reply = b"pong"
conn.sendall(reply)
conn.close()
server.close()
with open(record_path, "w", encoding="utf-8") as handle:
    handle.write("SFPEER|case=CF5|receivedHex=%s|receivedLen=%d|eof=%d|replyHex=%s|replyLen=%d|done=1\n"
                 % (data.hex(), len(data), eof, reply.hex(), len(reply)))
PY
}

check_cf5() {
  local rec peer port out="$tmp/cf5.out" err="$tmp/cf5.err" rc
  local writtenHex writtenLen finish1 finish2 readAfterHex readAfterLen readAfterEof writeAfterWriter
  local flushAfterWriter writeAfterDirect close readAfterClose writerFinishAfterClose
  local streamFinishAfterClose streamFinishAfterCloseDetail
  local p_receivedHex p_receivedLen p_eof p_replyHex p_replyLen
  rec="$(case_record "$out" CF5 "CF5")"
  check_record_shape "$rec" "CF5 record" writtenHex writtenLen finish1 finish2 readAfterHex readAfterLen \
    readAfterEof writeAfterWriter flushAfterWriter writeAfterDirect close readAfterClose \
    writerFinishAfterClose streamFinishAfterClose streamFinishAfterCloseDetail done
  peer="$(peer_record "$tmp/cf5.peer" CF5 "CF5 peer")"
  require_peer_shape "$peer" CF5 "CF5 peer" receivedHex receivedLen eof replyHex replyLen done
  p_receivedHex="$(peer_field receivedHex "$peer" "CF5 peer")"
  p_receivedLen="$(peer_field receivedLen "$peer" "CF5 peer")"
  require_hex "$p_receivedHex" "$p_receivedLen" "CF5 peer receivedHex" "$peer"
  p_eof="$(peer_field eof "$peer" "CF5 peer")"
  p_replyHex="$(peer_field replyHex "$peer" "CF5 peer")"
  p_replyLen="$(peer_field replyLen "$peer" "CF5 peer")"
  require_hex "$p_replyHex" "$p_replyLen" "CF5 peer replyHex" "$peer"
  bound_field writtenHex writtenHex "$rec" "CF5 record"
  bound_field writtenLen writtenLen "$rec" "CF5 record"
  require_hex "$writtenHex" "$writtenLen" "CF5 writtenHex" "$rec"
  expect_eq "$writtenHex" "$p_receivedHex" "CF5 writtenHex vs peer receivedHex" "$rec"
  expect_eq "$writtenLen" "$p_receivedLen" "CF5 writtenLen vs peer receivedLen" "$rec"
  expect_eq "$writtenHex" 70696e672d64617461 "CF5 writtenHex" "$rec"
  expect_eq "$writtenLen" 9 "CF5 writtenLen" "$rec"
  expect_eq "$p_eof" 1 "CF5 peer eof" "$peer"
  bound_field readAfterHex readAfterHex "$rec" "CF5 record"
  bound_field readAfterLen readAfterLen "$rec" "CF5 record"
  require_hex "$readAfterHex" "$readAfterLen" "CF5 readAfterHex" "$rec"
  expect_eq "$readAfterHex" "$p_replyHex" "CF5 readAfterHex vs peer replyHex" "$rec"
  expect_eq "$readAfterLen" "$p_replyLen" "CF5 readAfterLen vs peer replyLen" "$rec"
  expect_eq "$readAfterHex" 706f6e67 "CF5 readAfterHex" "$rec"
  expect_eq "$readAfterLen" 4 "CF5 readAfterLen" "$rec"
  bound_field readAfterEof readAfterEof "$rec" "CF5 record"
  case_word "$readAfterEof" "CF5 readAfterEof" "$rec" eof data error
  expect_eq "$readAfterEof" eof "CF5 readAfterEof" "$rec"
  bound_field finish1 finish1 "$rec" "CF5 record"
  finish_kind "$finish1" "CF5 finish1" "$rec"
  expect_eq "$finish1" ok "CF5 finish1" "$rec"
  bound_field finish2 finish2 "$rec" "CF5 record"
  finish_kind "$finish2" "CF5 finish2" "$rec"
  expect_eq "$finish2" ok "CF5 finish2" "$rec"
  bound_field writeAfterWriter writeAfterWriter "$rec" "CF5 record"
  writer_kind "$writeAfterWriter" "CF5 writeAfterWriter" "$rec"
  expect_eq "$writeAfterWriter" closed "CF5 writeAfterWriter" "$rec"
  bound_field flushAfterWriter flushAfterWriter "$rec" "CF5 record"
  writer_kind "$flushAfterWriter" "CF5 flushAfterWriter" "$rec"
  expect_eq "$flushAfterWriter" closed "CF5 flushAfterWriter" "$rec"
  bound_field writeAfterDirect writeAfterDirect "$rec" "CF5 record"
  net_word "$writeAfterDirect" "CF5 writeAfterDirect" "$rec"
  expect_eq "$writeAfterDirect" io "CF5 writeAfterDirect" "$rec"
  bound_field close close "$rec" "CF5 record"
  writer_kind "$close" "CF5 close" "$rec"
  expect_eq "$close" ok "CF5 close" "$rec"
  bound_field readAfterClose readAfterClose "$rec" "CF5 record"
  case_word "$readAfterClose" "CF5 readAfterClose" "$rec" closed busy deadline cancelled io eof data
  expect_eq "$readAfterClose" closed "CF5 readAfterClose" "$rec"
  bound_field writerFinishAfterClose writerFinishAfterClose "$rec" "CF5 record"
  finish_kind "$writerFinishAfterClose" "CF5 writerFinishAfterClose" "$rec"
  expect_eq "$writerFinishAfterClose" closed "CF5 writerFinishAfterClose" "$rec"
  bound_field streamFinishAfterClose streamFinishAfterClose "$rec" "CF5 record"
  finish_kind "$streamFinishAfterClose" "CF5 streamFinishAfterClose" "$rec"
  expect_eq "$streamFinishAfterClose" stream "CF5 streamFinishAfterClose" "$rec"
  bound_field streamFinishAfterCloseDetail streamFinishAfterCloseDetail "$rec" "CF5 record"
  net_word "$streamFinishAfterCloseDetail" "CF5 streamFinishAfterCloseDetail" "$rec"
  expect_eq "$streamFinishAfterCloseDetail" closed "CF5 streamFinishAfterCloseDetail" "$rec"
  printf 'connected-stream-finish-contract|CF5|ok\n'
}

# --- CF6 -----------------------------------------------------------------------------------------

cf6_peer_py() {
  cat <<'PY'
import socket
import sys

record_path = sys.argv[1]
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(3)
print(server.getsockname()[1], flush=True)
accepted = 0
eofs = 0
server.settimeout(30)
while accepted < 3:
    conn, _ = server.accept()
    accepted += 1
    conn.settimeout(30)
    while True:
        chunk = conn.recv(4096)
        if not chunk:
            eofs += 1
            break
    conn.close()
server.close()
with open(record_path, "w", encoding="utf-8") as handle:
    handle.write("SFPEER|case=CF6|accepted=%d|eofs=%d|done=1\n" % (accepted, eofs))
PY
}

check_cf6() {
  local rec peer out="$tmp/cf6.out" err="$tmp/cf6.err" rc
  local claimed freshFinish freshFinish2 freshClose afterCloseClose afterCloseFinish afterCloseDetail
  local claimedFinish claimedDetail claimedClose
  local p_accepted p_eofs
  rec="$(case_record "$out" CF6 "CF6")"
  check_record_shape "$rec" "CF6 record" claimed freshFinish freshFinish2 freshClose afterCloseClose \
    afterCloseFinish afterCloseDetail claimedFinish claimedDetail claimedClose done
  peer="$(peer_record "$tmp/cf6.peer" CF6 "CF6 peer")"
  require_peer_shape "$peer" CF6 "CF6 peer" accepted eofs done
  p_accepted="$(peer_field accepted "$peer" "CF6 peer")"
  p_eofs="$(peer_field eofs "$peer" "CF6 peer")"
  require_decimal "$p_accepted" "CF6 peer accepted" "$peer"
  require_decimal "$p_eofs" "CF6 peer eofs" "$peer"
  bound_field claimed claimed "$rec" "CF6 record"
  close_outcome "$claimed" "CF6 claimed" "$rec"
  expect_eq "$claimed" ok "CF6 claimed" "$rec"
  bound_field freshFinish freshFinish "$rec" "CF6 record"
  finish_kind "$freshFinish" "CF6 freshFinish" "$rec"
  expect_eq "$freshFinish" ok "CF6 freshFinish" "$rec"
  bound_field freshFinish2 freshFinish2 "$rec" "CF6 record"
  finish_kind "$freshFinish2" "CF6 freshFinish2" "$rec"
  expect_eq "$freshFinish2" ok "CF6 freshFinish2" "$rec"
  bound_field freshClose freshClose "$rec" "CF6 record"
  close_outcome "$freshClose" "CF6 freshClose" "$rec"
  expect_eq "$freshClose" ok "CF6 freshClose" "$rec"
  bound_field afterCloseClose afterCloseClose "$rec" "CF6 record"
  close_outcome "$afterCloseClose" "CF6 afterCloseClose" "$rec"
  expect_eq "$afterCloseClose" ok "CF6 afterCloseClose" "$rec"
  bound_field afterCloseFinish afterCloseFinish "$rec" "CF6 record"
  finish_kind "$afterCloseFinish" "CF6 afterCloseFinish" "$rec"
  expect_eq "$afterCloseFinish" stream "CF6 afterCloseFinish" "$rec"
  bound_field afterCloseDetail afterCloseDetail "$rec" "CF6 record"
  net_word "$afterCloseDetail" "CF6 afterCloseDetail" "$rec"
  expect_eq "$afterCloseDetail" closed "CF6 afterCloseDetail" "$rec"
  bound_field claimedFinish claimedFinish "$rec" "CF6 record"
  finish_kind "$claimedFinish" "CF6 claimedFinish" "$rec"
  expect_eq "$claimedFinish" stream "CF6 claimedFinish" "$rec"
  bound_field claimedDetail claimedDetail "$rec" "CF6 record"
  net_word "$claimedDetail" "CF6 claimedDetail" "$rec"
  expect_eq "$claimedDetail" busy "CF6 claimedDetail" "$rec"
  bound_field claimedClose claimedClose "$rec" "CF6 record"
  close_outcome "$claimedClose" "CF6 claimedClose" "$rec"
  expect_eq "$claimedClose" ok "CF6 claimedClose" "$rec"
  expect_eq "$p_accepted" 3 "CF6 peer accepted" "$peer"
  expect_eq "$p_eofs" 3 "CF6 peer eofs" "$peer"
  printf 'connected-stream-finish-contract|CF6|ok\n'
}

# --- CF7 -----------------------------------------------------------------------------------------

cf7_peer_py() {
  cat <<'PY'
import socket
import sys

record_path = sys.argv[1]
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(1)
print(server.getsockname()[1], flush=True)
conn, _ = server.accept()
conn.settimeout(30)
data = b""
eof = 0
while True:
    chunk = conn.recv(4096)
    if not chunk:
        eof = 1
        break
    data += chunk
reply = b"pong"
conn.sendall(reply)
conn.close()
server.close()
with open(record_path, "w", encoding="utf-8") as handle:
    handle.write("SFPEER|case=CF7|receivedHex=%s|receivedLen=%d|eof=%d|replyHex=%s|replyLen=%d|done=1\n"
                 % (data.hex(), len(data), eof, reply.hex(), len(reply)))
PY
}

check_cf7() {
  local rec peer out="$tmp/cf7.out" err="$tmp/cf7.err" rc
  local offOwnerFinish offOwnerDetail offOwnerMessage writeAfterOffOwner writtenHex writtenLen
  local finish1 finish2 readAfterHex readAfterLen writeAfterWriter writeAfterDirect close
  local writerFinishAfterClose streamFinishAfterClose streamFinishAfterCloseDetail
  local p_receivedHex p_receivedLen p_eof p_replyHex p_replyLen
  local expected_off_owner
  expected_off_owner='PinnedClient.finish: the step is not firing on the PinnedClient'"'"'s owning carrier; run the operation on the lane that connected the client, or return the handle to that lane'
  rec="$(case_record "$out" CF7 "CF7")"
  check_record_shape "$rec" "CF7 record" offOwnerFinish offOwnerDetail offOwnerMessage \
    writeAfterOffOwner writtenHex writtenLen finish1 finish2 readAfterHex readAfterLen writeAfterWriter \
    writeAfterDirect close writerFinishAfterClose streamFinishAfterClose streamFinishAfterCloseDetail done
  peer="$(peer_record "$tmp/cf7.peer" CF7 "CF7 peer")"
  require_peer_shape "$peer" CF7 "CF7 peer" receivedHex receivedLen eof replyHex replyLen done
  p_receivedHex="$(peer_field receivedHex "$peer" "CF7 peer")"
  p_receivedLen="$(peer_field receivedLen "$peer" "CF7 peer")"
  require_hex "$p_receivedHex" "$p_receivedLen" "CF7 peer receivedHex" "$peer"
  p_eof="$(peer_field eof "$peer" "CF7 peer")"
  p_replyHex="$(peer_field replyHex "$peer" "CF7 peer")"
  p_replyLen="$(peer_field replyLen "$peer" "CF7 peer")"
  require_hex "$p_replyHex" "$p_replyLen" "CF7 peer replyHex" "$peer"
  bound_field offOwnerFinish offOwnerFinish "$rec" "CF7 record"
  finish_kind "$offOwnerFinish" "CF7 offOwnerFinish" "$rec"
  expect_eq "$offOwnerFinish" stream "CF7 offOwnerFinish" "$rec"
  bound_field offOwnerDetail offOwnerDetail "$rec" "CF7 record"
  net_word "$offOwnerDetail" "CF7 offOwnerDetail" "$rec"
  expect_eq "$offOwnerDetail" io "CF7 offOwnerDetail" "$rec"
  bound_field offOwnerMessage offOwnerMessage "$rec" "CF7 record"
  expect_eq "$offOwnerMessage" "$expected_off_owner" "CF7 offOwnerMessage" "$rec"
  bound_field writeAfterOffOwner writeAfterOffOwner "$rec" "CF7 record"
  writer_kind "$writeAfterOffOwner" "CF7 writeAfterOffOwner" "$rec"
  expect_eq "$writeAfterOffOwner" ok "CF7 writeAfterOffOwner" "$rec"
  bound_field writtenHex writtenHex "$rec" "CF7 record"
  bound_field writtenLen writtenLen "$rec" "CF7 record"
  require_hex "$writtenHex" "$writtenLen" "CF7 writtenHex" "$rec"
  expect_eq "$writtenHex" "$p_receivedHex" "CF7 writtenHex vs peer receivedHex" "$rec"
  expect_eq "$writtenLen" "$p_receivedLen" "CF7 writtenLen vs peer receivedLen" "$rec"
  expect_eq "$writtenHex" 70696e2d64617461 "CF7 writtenHex" "$rec"
  expect_eq "$writtenLen" 8 "CF7 writtenLen" "$rec"
  expect_eq "$p_eof" 1 "CF7 peer eof" "$peer"
  bound_field finish1 finish1 "$rec" "CF7 record"
  finish_kind "$finish1" "CF7 finish1" "$rec"
  expect_eq "$finish1" ok "CF7 finish1" "$rec"
  bound_field finish2 finish2 "$rec" "CF7 record"
  finish_kind "$finish2" "CF7 finish2" "$rec"
  expect_eq "$finish2" ok "CF7 finish2" "$rec"
  bound_field readAfterHex readAfterHex "$rec" "CF7 record"
  bound_field readAfterLen readAfterLen "$rec" "CF7 record"
  require_hex "$readAfterHex" "$readAfterLen" "CF7 readAfterHex" "$rec"
  expect_eq "$readAfterHex" "$p_replyHex" "CF7 readAfterHex vs peer replyHex" "$rec"
  expect_eq "$readAfterLen" "$p_replyLen" "CF7 readAfterLen vs peer replyLen" "$rec"
  expect_eq "$readAfterHex" 706f6e67 "CF7 readAfterHex" "$rec"
  expect_eq "$readAfterLen" 4 "CF7 readAfterLen" "$rec"
  bound_field writeAfterWriter writeAfterWriter "$rec" "CF7 record"
  writer_kind "$writeAfterWriter" "CF7 writeAfterWriter" "$rec"
  expect_eq "$writeAfterWriter" closed "CF7 writeAfterWriter" "$rec"
  bound_field writeAfterDirect writeAfterDirect "$rec" "CF7 record"
  net_word "$writeAfterDirect" "CF7 writeAfterDirect" "$rec"
  expect_eq "$writeAfterDirect" io "CF7 writeAfterDirect" "$rec"
  bound_field close close "$rec" "CF7 record"
  writer_kind "$close" "CF7 close" "$rec"
  expect_eq "$close" ok "CF7 close" "$rec"
  bound_field writerFinishAfterClose writerFinishAfterClose "$rec" "CF7 record"
  finish_kind "$writerFinishAfterClose" "CF7 writerFinishAfterClose" "$rec"
  expect_eq "$writerFinishAfterClose" closed "CF7 writerFinishAfterClose" "$rec"
  bound_field streamFinishAfterClose streamFinishAfterClose "$rec" "CF7 record"
  finish_kind "$streamFinishAfterClose" "CF7 streamFinishAfterClose" "$rec"
  expect_eq "$streamFinishAfterClose" stream "CF7 streamFinishAfterClose" "$rec"
  bound_field streamFinishAfterCloseDetail streamFinishAfterCloseDetail "$rec" "CF7 record"
  net_word "$streamFinishAfterCloseDetail" "CF7 streamFinishAfterCloseDetail" "$rec"
  expect_eq "$streamFinishAfterCloseDetail" closed "CF7 streamFinishAfterCloseDetail" "$rec"
  printf 'connected-stream-finish-contract|CF7|ok\n'
}

# --- CF8 -----------------------------------------------------------------------------------------

cf8_client_py() {
  cat <<'PY'
import socket
import sys

port = int(sys.argv[1])
record_path = sys.argv[2]
sock = socket.create_connection(("127.0.0.1", port), timeout=30)
sock.settimeout(30)
sent = b"req\n"
sock.sendall(sent)
buf = b""
reply = b""
while True:
    chunk = sock.recv(4096)
    if not chunk:
        break
    buf += chunk
    if b"\n" in buf:
        cut = buf.index(b"\n") + 1
        reply = buf[:cut]
        break
eof = 0
rest = buf[len(reply):]
while True:
    chunk = sock.recv(4096)
    if not chunk:
        eof = 1
        break
    rest += chunk
tail = b"Z"
sock.sendall(tail)
closed_by_handler = 0
while True:
    chunk = sock.recv(4096)
    if not chunk:
        closed_by_handler = 1
        break
sock.close()
with open(record_path, "w", encoding="utf-8") as handle:
    handle.write("SFPEER|case=CF8|sentHex=%s|sentLen=%d|replyHex=%s|replyLen=%d|eof=%d|tailSentHex=%s|closedByHandler=%d|done=1\n"
                 % (sent.hex(), len(sent), reply.hex(), len(reply), eof, tail.hex(), closed_by_handler))
PY
}

check_cf8() {
  local log="$tmp/cf8.log" err="$tmp/cf8.err" peerfile="$tmp/cf8.peer"
  local clientout="$tmp/cf8.client.out" clienterr="$tmp/cf8.client.err"
  local rc port= rec peer
  local requestHex requestLen replyHex replyLen finish1 finish2 sendAfterFinish sendAfterFinishMessage
  local sendAfterFinishIsWriteClosed tailHex tailLen fakeNone fakeErr fakeErrKind fakeErrMessage fakeOk close
  local finishAfterClose finishAfterCloseDetail finishAfterCloseMessage finishAfterCloseIsConnClosed
  local p_sentHex p_sentLen p_replyHex p_replyLen p_eof p_tailSentHex p_closedByHandler
  rec="$(case_record "$log" CF8 "CF8")"
  check_record_shape "$rec" "CF8 record" requestHex requestLen replyHex replyLen finish1 finish2 \
    sendAfterFinish sendAfterFinishMessage sendAfterFinishIsWriteClosed tailHex tailLen fakeNone fakeErr \
    fakeErrKind fakeErrMessage fakeOk close finishAfterClose finishAfterCloseDetail finishAfterCloseMessage \
    finishAfterCloseIsConnClosed done
  peer="$(peer_record "$peerfile" CF8 "CF8 peer")"
  require_peer_shape "$peer" CF8 "CF8 peer" sentHex sentLen replyHex replyLen eof tailSentHex \
    closedByHandler done
  p_sentHex="$(peer_field sentHex "$peer" "CF8 peer")"
  p_sentLen="$(peer_field sentLen "$peer" "CF8 peer")"
  require_hex "$p_sentHex" "$p_sentLen" "CF8 peer sentHex" "$peer"
  p_replyHex="$(peer_field replyHex "$peer" "CF8 peer")"
  p_replyLen="$(peer_field replyLen "$peer" "CF8 peer")"
  require_hex "$p_replyHex" "$p_replyLen" "CF8 peer replyHex" "$peer"
  p_eof="$(peer_field eof "$peer" "CF8 peer")"
  p_tailSentHex="$(peer_field tailSentHex "$peer" "CF8 peer")"
  p_closedByHandler="$(peer_field closedByHandler "$peer" "CF8 peer")"
  bound_field requestHex requestHex "$rec" "CF8 record"
  bound_field requestLen requestLen "$rec" "CF8 record"
  require_hex "$requestHex" "$requestLen" "CF8 requestHex" "$rec"
  expect_eq "$requestHex" "$p_sentHex" "CF8 requestHex vs peer sentHex" "$rec"
  expect_eq "$requestLen" "$p_sentLen" "CF8 requestLen vs peer sentLen" "$rec"
  expect_eq "$requestHex" 7265710a "CF8 requestHex" "$rec"
  expect_eq "$requestLen" 4 "CF8 requestLen" "$rec"
  bound_field replyHex replyHex "$rec" "CF8 record"
  bound_field replyLen replyLen "$rec" "CF8 record"
  require_hex "$replyHex" "$replyLen" "CF8 replyHex" "$rec"
  expect_eq "$replyHex" "$p_replyHex" "CF8 replyHex vs peer replyHex" "$rec"
  expect_eq "$replyLen" "$p_replyLen" "CF8 replyLen vs peer replyLen" "$rec"
  expect_eq "$replyHex" 726573700a "CF8 replyHex" "$rec"
  expect_eq "$replyLen" 5 "CF8 replyLen" "$rec"
  expect_eq "$p_eof" 1 "CF8 peer eof" "$peer"
  bound_field finish1 finish1 "$rec" "CF8 record"
  finish_kind "$finish1" "CF8 finish1" "$rec"
  expect_eq "$finish1" ok "CF8 finish1" "$rec"
  bound_field finish2 finish2 "$rec" "CF8 record"
  finish_kind "$finish2" "CF8 finish2" "$rec"
  expect_eq "$finish2" ok "CF8 finish2" "$rec"
  bound_field sendAfterFinish sendAfterFinish "$rec" "CF8 record"
  io_kind "$sendAfterFinish" "CF8 sendAfterFinish" "$rec"
  expect_eq "$sendAfterFinish" userError "CF8 sendAfterFinish" "$rec"
  bound_field sendAfterFinishMessage sendAfterFinishMessage "$rec" "CF8 record"
  expect_eq "$sendAfterFinishMessage" "Io: the connection's write side is shut down" "CF8 sendAfterFinishMessage" "$rec"
  bound_field sendAfterFinishIsWriteClosed sendAfterFinishIsWriteClosed "$rec" "CF8 record"
  case_word "$sendAfterFinishIsWriteClosed" "CF8 sendAfterFinishIsWriteClosed" "$rec" yes no
  expect_eq "$sendAfterFinishIsWriteClosed" yes "CF8 sendAfterFinishIsWriteClosed" "$rec"
  bound_field tailHex tailHex "$rec" "CF8 record"
  bound_field tailLen tailLen "$rec" "CF8 record"
  require_hex "$tailHex" "$tailLen" "CF8 tailHex" "$rec"
  expect_eq "$tailHex" 5a "CF8 tailHex" "$rec"
  expect_eq "$tailLen" 1 "CF8 tailLen" "$rec"
  expect_eq "$tailHex" "$p_tailSentHex" "CF8 tailHex vs peer tailSentHex" "$rec"
  bound_field fakeNone fakeNone "$rec" "CF8 record"
  finish_kind "$fakeNone" "CF8 fakeNone" "$rec"
  expect_eq "$fakeNone" unsupported "CF8 fakeNone" "$rec"
  bound_field fakeErr fakeErr "$rec" "CF8 record"
  finish_kind "$fakeErr" "CF8 fakeErr" "$rec"
  expect_eq "$fakeErr" stream "CF8 fakeErr" "$rec"
  bound_field fakeErrKind fakeErrKind "$rec" "CF8 record"
  io_kind "$fakeErrKind" "CF8 fakeErrKind" "$rec"
  expect_eq "$fakeErrKind" userError "CF8 fakeErrKind" "$rec"
  bound_field fakeErrMessage fakeErrMessage "$rec" "CF8 record"
  expect_eq "$fakeErrMessage" engine-reset "CF8 fakeErrMessage" "$rec"
  bound_field fakeOk fakeOk "$rec" "CF8 record"
  finish_kind "$fakeOk" "CF8 fakeOk" "$rec"
  expect_eq "$fakeOk" ok "CF8 fakeOk" "$rec"
  bound_field close close "$rec" "CF8 record"
  case_word "$close" "CF8 close" "$rec" ok error
  expect_eq "$close" ok "CF8 close" "$rec"
  bound_field finishAfterClose finishAfterClose "$rec" "CF8 record"
  finish_kind "$finishAfterClose" "CF8 finishAfterClose" "$rec"
  expect_eq "$finishAfterClose" stream "CF8 finishAfterClose" "$rec"
  bound_field finishAfterCloseDetail finishAfterCloseDetail "$rec" "CF8 record"
  io_kind "$finishAfterCloseDetail" "CF8 finishAfterCloseDetail" "$rec"
  expect_eq "$finishAfterCloseDetail" userError "CF8 finishAfterCloseDetail" "$rec"
  bound_field finishAfterCloseMessage finishAfterCloseMessage "$rec" "CF8 record"
  expect_eq "$finishAfterCloseMessage" "Io: the connection is closed" "CF8 finishAfterCloseMessage" "$rec"
  bound_field finishAfterCloseIsConnClosed finishAfterCloseIsConnClosed "$rec" "CF8 record"
  case_word "$finishAfterCloseIsConnClosed" "CF8 finishAfterCloseIsConnClosed" "$rec" yes no
  expect_eq "$finishAfterCloseIsConnClosed" yes "CF8 finishAfterCloseIsConnClosed" "$rec"
  expect_eq "$p_closedByHandler" 1 "CF8 peer closedByHandler" "$peer"
  printf 'connected-stream-finish-contract|CF8|ok\n'
}

# --- CF9 -----------------------------------------------------------------------------------------

check_cf9() {
  local rec payloadHex payloadLen peerReadHex peerReadLen peerEof finish1 finish2 readAfterHex readAfterLen
  local writeAfterKind writeAfterIsWriteClosed closeClient finishAfterClose finishAfterCloseDetail
  local finishAfterCloseMessage finishAfterCloseIsClosed directShutdownAfterClose directShutdownIsClosed closePeer
  rec="$(case_record "$tmp/out" CF9 "CF9")"
  check_record_shape "$rec" "CF9 record" payloadHex payloadLen peerReadHex peerReadLen peerEof finish1 \
    finish2 readAfterHex readAfterLen writeAfterKind writeAfterIsWriteClosed closeClient finishAfterClose \
    finishAfterCloseDetail finishAfterCloseMessage finishAfterCloseIsClosed directShutdownAfterClose \
    directShutdownIsClosed closePeer done
  bound_field payloadHex payloadHex "$rec" "CF9 record"
  bound_field payloadLen payloadLen "$rec" "CF9 record"
  require_hex "$payloadHex" "$payloadLen" "CF9 payloadHex" "$rec"
  expect_eq "$payloadHex" 7061796c6f61642d313233 "CF9 payloadHex" "$rec"
  expect_eq "$payloadLen" 11 "CF9 payloadLen" "$rec"
  bound_field peerReadHex peerReadHex "$rec" "CF9 record"
  bound_field peerReadLen peerReadLen "$rec" "CF9 record"
  require_hex "$peerReadHex" "$peerReadLen" "CF9 peerReadHex" "$rec"
  expect_eq "$peerReadHex" "$payloadHex" "CF9 peerReadHex vs payloadHex" "$rec"
  expect_eq "$peerReadLen" 11 "CF9 peerReadLen" "$rec"
  bound_field peerEof peerEof "$rec" "CF9 record"
  case_word "$peerEof" "CF9 peerEof" "$rec" yes no
  expect_eq "$peerEof" yes "CF9 peerEof" "$rec"
  bound_field finish1 finish1 "$rec" "CF9 record"
  finish_kind "$finish1" "CF9 finish1" "$rec"
  expect_eq "$finish1" ok "CF9 finish1" "$rec"
  bound_field finish2 finish2 "$rec" "CF9 record"
  finish_kind "$finish2" "CF9 finish2" "$rec"
  expect_eq "$finish2" ok "CF9 finish2" "$rec"
  bound_field readAfterHex readAfterHex "$rec" "CF9 record"
  bound_field readAfterLen readAfterLen "$rec" "CF9 record"
  require_hex "$readAfterHex" "$readAfterLen" "CF9 readAfterHex" "$rec"
  expect_eq "$readAfterHex" 7265706c792d343536 "CF9 readAfterHex" "$rec"
  expect_eq "$readAfterLen" 9 "CF9 readAfterLen" "$rec"
  bound_field writeAfterKind writeAfterKind "$rec" "CF9 record"
  io_kind "$writeAfterKind" "CF9 writeAfterKind" "$rec"
  expect_eq "$writeAfterKind" userError "CF9 writeAfterKind" "$rec"
  bound_field writeAfterIsWriteClosed writeAfterIsWriteClosed "$rec" "CF9 record"
  case_word "$writeAfterIsWriteClosed" "CF9 writeAfterIsWriteClosed" "$rec" yes no
  expect_eq "$writeAfterIsWriteClosed" yes "CF9 writeAfterIsWriteClosed" "$rec"
  bound_field closeClient closeClient "$rec" "CF9 record"
  close_outcome "$closeClient" "CF9 closeClient" "$rec"
  expect_eq "$closeClient" ok "CF9 closeClient" "$rec"
  bound_field finishAfterClose finishAfterClose "$rec" "CF9 record"
  finish_kind "$finishAfterClose" "CF9 finishAfterClose" "$rec"
  expect_eq "$finishAfterClose" stream "CF9 finishAfterClose" "$rec"
  bound_field finishAfterCloseDetail finishAfterCloseDetail "$rec" "CF9 record"
  io_kind "$finishAfterCloseDetail" "CF9 finishAfterCloseDetail" "$rec"
  expect_eq "$finishAfterCloseDetail" userError "CF9 finishAfterCloseDetail" "$rec"
  bound_field finishAfterCloseMessage finishAfterCloseMessage "$rec" "CF9 record"
  expect_eq "$finishAfterCloseMessage" "Io: the connection is closed" "CF9 finishAfterCloseMessage" "$rec"
  bound_field finishAfterCloseIsClosed finishAfterCloseIsClosed "$rec" "CF9 record"
  case_word "$finishAfterCloseIsClosed" "CF9 finishAfterCloseIsClosed" "$rec" yes no
  expect_eq "$finishAfterCloseIsClosed" yes "CF9 finishAfterCloseIsClosed" "$rec"
  bound_field directShutdownAfterClose directShutdownAfterClose "$rec" "CF9 record"
  io_kind "$directShutdownAfterClose" "CF9 directShutdownAfterClose" "$rec"
  expect_eq "$directShutdownAfterClose" userError "CF9 directShutdownAfterClose" "$rec"
  bound_field directShutdownIsClosed directShutdownIsClosed "$rec" "CF9 record"
  case_word "$directShutdownIsClosed" "CF9 directShutdownIsClosed" "$rec" yes no
  expect_eq "$directShutdownIsClosed" yes "CF9 directShutdownIsClosed" "$rec"
  bound_field closePeer closePeer "$rec" "CF9 record"
  close_outcome "$closePeer" "CF9 closePeer" "$rec"
  expect_eq "$closePeer" ok "CF9 closePeer" "$rec"
  printf 'connected-stream-finish-contract|CF9|ok\n'
}

# --- CF10 ----------------------------------------------------------------------------------------

check_cf10() {
  local rec spawn stdinPresent stdoutPresent requestHex requestLen finish1 finish1Kind finish1Message
  local finish1IsFinishUnsupported finish2 finish2Kind finish2Message finish2IsFinishUnsupported
  local writeAfterFinish writeAfterIsWriteClosed closeIn responseHex responseLen stdoutEof closeOut wait
  rec="$(case_record "$tmp/out" CF10 "CF10")"
  check_record_shape "$rec" "CF10 record" spawn stdinPresent stdoutPresent requestHex requestLen finish1 \
    finish1Kind finish1Message finish1IsFinishUnsupported finish2 finish2Kind finish2Message \
    finish2IsFinishUnsupported writeAfterFinish writeAfterIsWriteClosed closeIn responseHex responseLen \
    stdoutEof closeOut wait done
  bound_field spawn spawn "$rec" "CF10 record"
  case_word "$spawn" "CF10 spawn" "$rec" ok error
  expect_eq "$spawn" ok "CF10 spawn" "$rec"
  bound_field stdinPresent stdinPresent "$rec" "CF10 record"
  case_word "$stdinPresent" "CF10 stdinPresent" "$rec" yes no
  expect_eq "$stdinPresent" yes "CF10 stdinPresent" "$rec"
  bound_field stdoutPresent stdoutPresent "$rec" "CF10 record"
  case_word "$stdoutPresent" "CF10 stdoutPresent" "$rec" yes no
  expect_eq "$stdoutPresent" yes "CF10 stdoutPresent" "$rec"
  bound_field requestHex requestHex "$rec" "CF10 record"
  bound_field requestLen requestLen "$rec" "CF10 record"
  require_hex "$requestHex" "$requestLen" "CF10 requestHex" "$rec"
  expect_eq "$requestHex" 706172656e742d726571756573740a "CF10 requestHex" "$rec"
  expect_eq "$requestLen" 15 "CF10 requestLen" "$rec"
  bound_field finish1 finish1 "$rec" "CF10 record"
  finish_kind "$finish1" "CF10 finish1" "$rec"
  expect_eq "$finish1" stream "CF10 finish1" "$rec"
  bound_field finish1Kind finish1Kind "$rec" "CF10 record"
  io_kind "$finish1Kind" "CF10 finish1Kind" "$rec"
  expect_eq "$finish1Kind" userError "CF10 finish1Kind" "$rec"
  bound_field finish1Message finish1Message "$rec" "CF10 record"
  expect_eq "$finish1Message" "$FINISH_UNSUPPORTED_MESSAGE" "CF10 finish1Message" "$rec"
  bound_field finish1IsFinishUnsupported finish1IsFinishUnsupported "$rec" "CF10 record"
  case_word "$finish1IsFinishUnsupported" "CF10 finish1IsFinishUnsupported" "$rec" yes no
  expect_eq "$finish1IsFinishUnsupported" yes "CF10 finish1IsFinishUnsupported" "$rec"
  bound_field finish2 finish2 "$rec" "CF10 record"
  finish_kind "$finish2" "CF10 finish2" "$rec"
  expect_eq "$finish2" stream "CF10 finish2" "$rec"
  bound_field finish2Kind finish2Kind "$rec" "CF10 record"
  io_kind "$finish2Kind" "CF10 finish2Kind" "$rec"
  expect_eq "$finish2Kind" userError "CF10 finish2Kind" "$rec"
  bound_field finish2Message finish2Message "$rec" "CF10 record"
  expect_eq "$finish2Message" "$finish1Message" "CF10 finish2Message vs finish1Message" "$rec"
  bound_field finish2IsFinishUnsupported finish2IsFinishUnsupported "$rec" "CF10 record"
  case_word "$finish2IsFinishUnsupported" "CF10 finish2IsFinishUnsupported" "$rec" yes no
  expect_eq "$finish2IsFinishUnsupported" yes "CF10 finish2IsFinishUnsupported" "$rec"
  bound_field writeAfterFinish writeAfterFinish "$rec" "CF10 record"
  case_word "$writeAfterFinish" "CF10 writeAfterFinish" "$rec" ok error:userError error:other
  expect_eq "$writeAfterFinish" ok "CF10 writeAfterFinish" "$rec"
  bound_field writeAfterIsWriteClosed writeAfterIsWriteClosed "$rec" "CF10 record"
  case_word "$writeAfterIsWriteClosed" "CF10 writeAfterIsWriteClosed" "$rec" yes no
  expect_eq "$writeAfterIsWriteClosed" no "CF10 writeAfterIsWriteClosed" "$rec"
  bound_field closeIn closeIn "$rec" "CF10 record"
  case_word "$closeIn" "CF10 closeIn" "$rec" ok error:userError error:other
  expect_eq "$closeIn" ok "CF10 closeIn" "$rec"
  bound_field responseHex responseHex "$rec" "CF10 record"
  bound_field responseLen responseLen "$rec" "CF10 record"
  require_hex "$responseHex" "$responseLen" "CF10 responseHex" "$rec"
  expect_eq "$responseHex" 6368696c642d726573706f6e73650a "CF10 responseHex" "$rec"
  expect_eq "$responseLen" 15 "CF10 responseLen" "$rec"
  bound_field stdoutEof stdoutEof "$rec" "CF10 record"
  case_word "$stdoutEof" "CF10 stdoutEof" "$rec" yes no
  expect_eq "$stdoutEof" yes "CF10 stdoutEof" "$rec"
  bound_field closeOut closeOut "$rec" "CF10 record"
  case_word "$closeOut" "CF10 closeOut" "$rec" ok error:userError error:other
  expect_eq "$closeOut" ok "CF10 closeOut" "$rec"
  bound_field wait wait "$rec" "CF10 record"
  expect_eq "$wait" exited:0 "CF10 wait" "$rec"
  printf 'connected-stream-finish-contract|CF10|ok\n'
}

# --- CF11 ----------------------------------------------------------------------------------------

check_cf11() {
  local pipe_result="$tmp/cf11-pipe.result" pipe_out="$tmp/cf11-pipe.out" pipe_err="$tmp/cf11-pipe.err"
  local file_result="$tmp/cf11-file.result" file_out="$tmp/cf11-file.out" file_err="$tmp/cf11-file.err"
  local rc rec leg finish1 finish1Kind finish1Message finish1IsFinishUnsupported finish2 finish2Kind
  local finish2Message finish2IsFinishUnsupported writeAfter writeAfterIsWriteClosed closeOut
  local readAfterFinishHex readAfterFinishLen adoptOutcome adoptKind adoptMessage finish finishKind
  local finishMessage finishIsFinishUnsupported expected_pipe_output="$tmp/cf11.expected"
  printf 'child-ready\nlate' > "$expected_pipe_output"

  timeout "$WATCHDOG" bash -c 'set -o pipefail; printf "self-line\n" | "$1" CF11-pipe "$2" | cat > "$3"' \
    _ "$SELF" "$pipe_result" "$pipe_out" 2>"$pipe_err"
  rc=$?
  case "$rc" in
  0) : ;;
  124) watchdog_expired "CF11 pipe leg" "stderr: [$(cat "$pipe_err" 2>/dev/null || true)]" ;;
  137) sigkill_terminated "CF11 pipe leg" "stderr: [$(cat "$pipe_err" 2>/dev/null || true)]" ;;
  2) setup_error "CF11 pipe leg reported a fixture setup failure (exit 2)" "stderr: [$(cat "$pipe_err" 2>/dev/null || true)]" ;;
  125 | 126 | 127) setup_error "CF11 pipe leg: GNU timeout could not run the pipeline (exit $rc)" "stderr: [$(cat "$pipe_err" 2>/dev/null || true)]" ;;
  *) then_failed "CF11 pipe leg exited $rc" "stderr: [$(cat "$pipe_err" 2>/dev/null || true)]" ;;
  esac
  [ -f "$pipe_out" ] || then_failed "CF11 pipe leg produced no parent-visible output file"
  if ! cmp -s "$expected_pipe_output" "$pipe_out"; then
    then_failed "CF11 pipe leg parent-visible bytes are not exactly child-ready\\nlate" \
      "observed: [$(cat "$pipe_out" 2>/dev/null || true)]" \
      "observedHex: [$(od -An -tx1 -v "$pipe_out" 2>/dev/null | tr -d ' \n')]"
  fi
  rec="$(case_record "$pipe_result" CF11 "CF11 pipe")"
  check_record_shape "$rec" "CF11 pipe record" leg finish1 finish1Kind finish1Message \
    finish1IsFinishUnsupported finish2 finish2Kind finish2Message finish2IsFinishUnsupported writeAfter \
    writeAfterIsWriteClosed closeOut readAfterFinishHex readAfterFinishLen done
  bound_field leg leg "$rec" "CF11 pipe record"
  expect_eq "$leg" pipe "CF11 pipe leg" "$rec"
  bound_field finish1 finish1 "$rec" "CF11 pipe record"
  finish_kind "$finish1" "CF11 pipe finish1" "$rec"
  expect_eq "$finish1" stream "CF11 pipe finish1" "$rec"
  bound_field finish1Kind finish1Kind "$rec" "CF11 pipe record"
  io_kind "$finish1Kind" "CF11 pipe finish1Kind" "$rec"
  expect_eq "$finish1Kind" userError "CF11 pipe finish1Kind" "$rec"
  bound_field finish1Message finish1Message "$rec" "CF11 pipe record"
  expect_eq "$finish1Message" "$FINISH_UNSUPPORTED_MESSAGE" "CF11 pipe finish1Message" "$rec"
  bound_field finish1IsFinishUnsupported finish1IsFinishUnsupported "$rec" "CF11 pipe record"
  case_word "$finish1IsFinishUnsupported" "CF11 pipe finish1IsFinishUnsupported" "$rec" yes no
  expect_eq "$finish1IsFinishUnsupported" yes "CF11 pipe finish1IsFinishUnsupported" "$rec"
  bound_field finish2 finish2 "$rec" "CF11 pipe record"
  finish_kind "$finish2" "CF11 pipe finish2" "$rec"
  expect_eq "$finish2" stream "CF11 pipe finish2" "$rec"
  bound_field finish2Kind finish2Kind "$rec" "CF11 pipe record"
  io_kind "$finish2Kind" "CF11 pipe finish2Kind" "$rec"
  expect_eq "$finish2Kind" userError "CF11 pipe finish2Kind" "$rec"
  bound_field finish2Message finish2Message "$rec" "CF11 pipe record"
  expect_eq "$finish2Message" "$finish1Message" "CF11 pipe finish2Message vs finish1Message" "$rec"
  bound_field finish2IsFinishUnsupported finish2IsFinishUnsupported "$rec" "CF11 pipe record"
  case_word "$finish2IsFinishUnsupported" "CF11 pipe finish2IsFinishUnsupported" "$rec" yes no
  expect_eq "$finish2IsFinishUnsupported" yes "CF11 pipe finish2IsFinishUnsupported" "$rec"
  bound_field writeAfter writeAfter "$rec" "CF11 pipe record"
  case_word "$writeAfter" "CF11 pipe writeAfter" "$rec" ok error:userError error:other
  expect_eq "$writeAfter" ok "CF11 pipe writeAfter" "$rec"
  bound_field writeAfterIsWriteClosed writeAfterIsWriteClosed "$rec" "CF11 pipe record"
  case_word "$writeAfterIsWriteClosed" "CF11 pipe writeAfterIsWriteClosed" "$rec" yes no
  expect_eq "$writeAfterIsWriteClosed" no "CF11 pipe writeAfterIsWriteClosed" "$rec"
  bound_field closeOut closeOut "$rec" "CF11 pipe record"
  case_word "$closeOut" "CF11 pipe closeOut" "$rec" ok error:userError error:other
  expect_eq "$closeOut" ok "CF11 pipe closeOut" "$rec"
  bound_field readAfterFinishHex readAfterFinishHex "$rec" "CF11 pipe record"
  bound_field readAfterFinishLen readAfterFinishLen "$rec" "CF11 pipe record"
  require_hex "$readAfterFinishHex" "$readAfterFinishLen" "CF11 pipe readAfterFinishHex" "$rec"
  expect_eq "$readAfterFinishHex" 73656c662d6c696e650a "CF11 pipe readAfterFinishHex" "$rec"
  expect_eq "$readAfterFinishLen" 10 "CF11 pipe readAfterFinishLen" "$rec"

  bounded "$SELF" CF11-file "$file_result" >"$file_out" 2>"$file_err"
  rc=$?
  subject_status "CF11 file leg" "$rc" "$file_out" "$file_err"
  rec="$(case_record "$file_result" CF11 "CF11 file")"
  check_record_shape "$rec" "CF11 file record" leg adoptOutcome adoptKind adoptMessage finish \
    finishKind finishMessage finishIsFinishUnsupported closeOut done
  bound_field leg leg "$rec" "CF11 file record"
  expect_eq "$leg" file "CF11 file leg" "$rec"
  bound_field adoptOutcome adoptOutcome "$rec" "CF11 file record"
  case_word "$adoptOutcome" "CF11 file adoptOutcome" "$rec" ok error
  expect_eq "$adoptOutcome" ok "CF11 file adoptOutcome" "$rec"
  bound_field adoptKind adoptKind "$rec" "CF11 file record"
  expect_eq "$adoptKind" none "CF11 file adoptKind" "$rec"
  bound_field adoptMessage adoptMessage "$rec" "CF11 file record"
  expect_eq "$adoptMessage" none "CF11 file adoptMessage" "$rec"
  bound_field finish finish "$rec" "CF11 file record"
  finish_kind "$finish" "CF11 file finish" "$rec"
  expect_eq "$finish" stream "CF11 file finish" "$rec"
  bound_field finishKind finishKind "$rec" "CF11 file record"
  io_kind "$finishKind" "CF11 file finishKind" "$rec"
  expect_eq "$finishKind" userError "CF11 file finishKind" "$rec"
  bound_field finishMessage finishMessage "$rec" "CF11 file record"
  expect_eq "$finishMessage" "$FINISH_UNSUPPORTED_MESSAGE" "CF11 file finishMessage" "$rec"
  bound_field finishIsFinishUnsupported finishIsFinishUnsupported "$rec" "CF11 file record"
  case_word "$finishIsFinishUnsupported" "CF11 file finishIsFinishUnsupported" "$rec" yes no
  expect_eq "$finishIsFinishUnsupported" yes "CF11 file finishIsFinishUnsupported" "$rec"
  bound_field closeOut closeOut "$rec" "CF11 file record"
  case_word "$closeOut" "CF11 file closeOut" "$rec" ok error:userError error:other
  expect_eq "$closeOut" ok "CF11 file closeOut" "$rec"
  printf 'connected-stream-finish-contract|CF11|ok\n'
}

# --- CF12 ----------------------------------------------------------------------------------------

cf12_peer_py() {
  cat <<'PY'
import socket
import sys

path = sys.argv[1]
ready = sys.argv[2]
record_path = sys.argv[3]
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
server.listen(1)
with open(ready, "w", encoding="utf-8") as handle:
    handle.write("ready\n")
conn, _ = server.accept()
conn.settimeout(30)
data = b""
eof = 0
while True:
    chunk = conn.recv(4096)
    if not chunk:
        eof = 1
        break
    data += chunk
reply = b"uds-reply"
conn.sendall(reply)
conn.shutdown(socket.SHUT_WR)
while True:
    chunk = conn.recv(4096)
    if not chunk:
        break
conn.close()
server.close()
with open(record_path, "w", encoding="utf-8") as handle:
    handle.write("SFPEER|case=CF12|receivedHex=%s|receivedLen=%d|eof=%d|replyHex=%s|replyLen=%d|done=1\n"
                 % (data.hex(), len(data), eof, reply.hex(), len(reply)))
PY
}

check_cf12() {
  local rec peer out="$tmp/cf12.out" err="$tmp/cf12.err" rc
  local connected writtenHex writtenLen finish1 finish2 readAfterHex readAfterLen readAfterEof writeAfterKind
  local writeAfterIsWriteClosed close finishAfterClose finishAfterCloseDetail finishAfterCloseMessage
  local finishAfterCloseIsClosed directShutdownAfterClose directShutdownIsClosed
  local p_receivedHex p_receivedLen p_eof p_replyHex p_replyLen
  rec="$(case_record "$out" CF12 "CF12")"
  check_record_shape "$rec" "CF12 record" connected writtenHex writtenLen finish1 finish2 readAfterHex \
    readAfterLen readAfterEof writeAfterKind writeAfterIsWriteClosed close finishAfterClose \
    finishAfterCloseDetail finishAfterCloseMessage finishAfterCloseIsClosed directShutdownAfterClose \
    directShutdownIsClosed done
  peer="$(peer_record "$tmp/cf12.peer" CF12 "CF12 peer")"
  require_peer_shape "$peer" CF12 "CF12 peer" receivedHex receivedLen eof replyHex replyLen done
  p_receivedHex="$(peer_field receivedHex "$peer" "CF12 peer")"
  p_receivedLen="$(peer_field receivedLen "$peer" "CF12 peer")"
  require_hex "$p_receivedHex" "$p_receivedLen" "CF12 peer receivedHex" "$peer"
  p_eof="$(peer_field eof "$peer" "CF12 peer")"
  p_replyHex="$(peer_field replyHex "$peer" "CF12 peer")"
  p_replyLen="$(peer_field replyLen "$peer" "CF12 peer")"
  require_hex "$p_replyHex" "$p_replyLen" "CF12 peer replyHex" "$peer"
  bound_field connected connected "$rec" "CF12 record"
  close_outcome "$connected" "CF12 connected" "$rec"
  expect_eq "$connected" ok "CF12 connected" "$rec"
  bound_field writtenHex writtenHex "$rec" "CF12 record"
  bound_field writtenLen writtenLen "$rec" "CF12 record"
  require_hex "$writtenHex" "$writtenLen" "CF12 writtenHex" "$rec"
  expect_eq "$writtenHex" "$p_receivedHex" "CF12 writtenHex vs peer receivedHex" "$rec"
  expect_eq "$writtenLen" "$p_receivedLen" "CF12 writtenLen vs peer receivedLen" "$rec"
  expect_eq "$writtenHex" 7564732d726571 "CF12 writtenHex" "$rec"
  expect_eq "$writtenLen" 7 "CF12 writtenLen" "$rec"
  expect_eq "$p_eof" 1 "CF12 peer eof" "$peer"
  bound_field finish1 finish1 "$rec" "CF12 record"
  finish_kind "$finish1" "CF12 finish1" "$rec"
  expect_eq "$finish1" ok "CF12 finish1" "$rec"
  bound_field finish2 finish2 "$rec" "CF12 record"
  finish_kind "$finish2" "CF12 finish2" "$rec"
  expect_eq "$finish2" ok "CF12 finish2" "$rec"
  bound_field readAfterHex readAfterHex "$rec" "CF12 record"
  bound_field readAfterLen readAfterLen "$rec" "CF12 record"
  require_hex "$readAfterHex" "$readAfterLen" "CF12 readAfterHex" "$rec"
  expect_eq "$readAfterHex" "$p_replyHex" "CF12 readAfterHex vs peer replyHex" "$rec"
  expect_eq "$readAfterLen" "$p_replyLen" "CF12 readAfterLen vs peer replyLen" "$rec"
  expect_eq "$readAfterHex" 7564732d7265706c79 "CF12 readAfterHex" "$rec"
  expect_eq "$readAfterLen" 9 "CF12 readAfterLen" "$rec"
  bound_field readAfterEof readAfterEof "$rec" "CF12 record"
  case_word "$readAfterEof" "CF12 readAfterEof" "$rec" eof data error
  expect_eq "$readAfterEof" eof "CF12 readAfterEof" "$rec"
  bound_field writeAfterKind writeAfterKind "$rec" "CF12 record"
  io_kind "$writeAfterKind" "CF12 writeAfterKind" "$rec"
  expect_eq "$writeAfterKind" userError "CF12 writeAfterKind" "$rec"
  bound_field writeAfterIsWriteClosed writeAfterIsWriteClosed "$rec" "CF12 record"
  case_word "$writeAfterIsWriteClosed" "CF12 writeAfterIsWriteClosed" "$rec" yes no
  expect_eq "$writeAfterIsWriteClosed" yes "CF12 writeAfterIsWriteClosed" "$rec"
  bound_field close close "$rec" "CF12 record"
  close_outcome "$close" "CF12 close" "$rec"
  expect_eq "$close" ok "CF12 close" "$rec"
  bound_field finishAfterClose finishAfterClose "$rec" "CF12 record"
  finish_kind "$finishAfterClose" "CF12 finishAfterClose" "$rec"
  expect_eq "$finishAfterClose" stream "CF12 finishAfterClose" "$rec"
  bound_field finishAfterCloseDetail finishAfterCloseDetail "$rec" "CF12 record"
  io_kind "$finishAfterCloseDetail" "CF12 finishAfterCloseDetail" "$rec"
  expect_eq "$finishAfterCloseDetail" userError "CF12 finishAfterCloseDetail" "$rec"
  bound_field finishAfterCloseMessage finishAfterCloseMessage "$rec" "CF12 record"
  expect_eq "$finishAfterCloseMessage" "Io: the connection is closed" "CF12 finishAfterCloseMessage" "$rec"
  bound_field finishAfterCloseIsClosed finishAfterCloseIsClosed "$rec" "CF12 record"
  case_word "$finishAfterCloseIsClosed" "CF12 finishAfterCloseIsClosed" "$rec" yes no
  expect_eq "$finishAfterCloseIsClosed" yes "CF12 finishAfterCloseIsClosed" "$rec"
  bound_field directShutdownAfterClose directShutdownAfterClose "$rec" "CF12 record"
  io_kind "$directShutdownAfterClose" "CF12 directShutdownAfterClose" "$rec"
  expect_eq "$directShutdownAfterClose" userError "CF12 directShutdownAfterClose" "$rec"
  bound_field directShutdownIsClosed directShutdownIsClosed "$rec" "CF12 record"
  case_word "$directShutdownIsClosed" "CF12 directShutdownIsClosed" "$rec" yes no
  expect_eq "$directShutdownIsClosed" yes "CF12 directShutdownIsClosed" "$rec"
  printf 'connected-stream-finish-contract|CF12|ok\n'
}

# --- CF13 ----------------------------------------------------------------------------------------

cf13_peer_py() {
  cat <<'PY'
import socket

server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(1)
print(server.getsockname()[1], flush=True)
conn, _ = server.accept()
conn.settimeout(30)
try:
    while True:
        chunk = conn.recv(4096)
        if not chunk:
            break
except OSError:
    pass
conn.close()
server.close()
PY
}

check_cf13() {
  local rec finish1 finish1Detail finish1Message finish2 finish2Detail finish2Message
  local shutdown1 shutdown1Message shutdown1IsStoppedLoop shutdown1IsLoopGone
  local shutdown2 shutdown2Message shutdown2IsStoppedLoop shutdown2IsLoopGone
  rec="$(case_record "$tmp/cf13.out" CF13 "CF13")"
  check_record_shape "$rec" "CF13 record" finish1 finish1Detail finish1Message finish2 finish2Detail \
    finish2Message shutdown1 shutdown1Message shutdown1IsStoppedLoop shutdown1IsLoopGone \
    shutdown2 shutdown2Message shutdown2IsStoppedLoop shutdown2IsLoopGone done
  bound_field finish1 finish1 "$rec" "CF13 record"
  finish_kind "$finish1" "CF13 finish1" "$rec"
  expect_eq "$finish1" stream "CF13 finish1" "$rec"
  bound_field finish1Detail finish1Detail "$rec" "CF13 record"
  net_word "$finish1Detail" "CF13 finish1Detail" "$rec"
  expect_eq "$finish1Detail" io "CF13 finish1Detail" "$rec"
  bound_field finish1Message finish1Message "$rec" "CF13 record"
  expect_eq "$finish1Message" "$STOPPED_LOOP_MESSAGE" "CF13 finish1Message" "$rec"
  bound_field finish2 finish2 "$rec" "CF13 record"
  finish_kind "$finish2" "CF13 finish2" "$rec"
  expect_eq "$finish2" stream "CF13 finish2" "$rec"
  bound_field finish2Detail finish2Detail "$rec" "CF13 record"
  net_word "$finish2Detail" "CF13 finish2Detail" "$rec"
  expect_eq "$finish2Detail" io "CF13 finish2Detail" "$rec"
  bound_field finish2Message finish2Message "$rec" "CF13 record"
  expect_eq "$finish2Message" "$finish1Message" "CF13 finish2Message vs finish1Message" "$rec"
  bound_field shutdown1 shutdown1 "$rec" "CF13 record"
  case_word "$shutdown1" "CF13 shutdown1" "$rec" ok error:userError error:other
  expect_eq "$shutdown1" error:userError "CF13 shutdown1" "$rec"
  bound_field shutdown1Message shutdown1Message "$rec" "CF13 record"
  expect_eq "$shutdown1Message" "$finish1Message" "CF13 shutdown1Message vs finish1Message" "$rec"
  bound_field shutdown1IsStoppedLoop shutdown1IsStoppedLoop "$rec" "CF13 record"
  case_word "$shutdown1IsStoppedLoop" "CF13 shutdown1IsStoppedLoop" "$rec" yes no
  expect_eq "$shutdown1IsStoppedLoop" yes "CF13 shutdown1IsStoppedLoop" "$rec"
  bound_field shutdown1IsLoopGone shutdown1IsLoopGone "$rec" "CF13 record"
  case_word "$shutdown1IsLoopGone" "CF13 shutdown1IsLoopGone" "$rec" yes no
  expect_eq "$shutdown1IsLoopGone" no "CF13 shutdown1IsLoopGone" "$rec"
  bound_field shutdown2 shutdown2 "$rec" "CF13 record"
  case_word "$shutdown2" "CF13 shutdown2" "$rec" ok error:userError error:other
  expect_eq "$shutdown2" error:userError "CF13 shutdown2" "$rec"
  bound_field shutdown2Message shutdown2Message "$rec" "CF13 record"
  expect_eq "$shutdown2Message" "$finish1Message" "CF13 shutdown2Message vs finish1Message" "$rec"
  bound_field shutdown2IsStoppedLoop shutdown2IsStoppedLoop "$rec" "CF13 record"
  case_word "$shutdown2IsStoppedLoop" "CF13 shutdown2IsStoppedLoop" "$rec" yes no
  expect_eq "$shutdown2IsStoppedLoop" yes "CF13 shutdown2IsStoppedLoop" "$rec"
  bound_field shutdown2IsLoopGone shutdown2IsLoopGone "$rec" "CF13 record"
  case_word "$shutdown2IsLoopGone" "CF13 shutdown2IsLoopGone" "$rec" yes no
  expect_eq "$shutdown2IsLoopGone" no "CF13 shutdown2IsLoopGone" "$rec"
  printf 'connected-stream-finish-contract|CF13|ok\n'
}

# --- scenario execution --------------------------------------------------------------------------

case "$scenario" in
CF5 | CF6 | CF7 | CF8 | CF12 | CF13) require_python ;;
esac

build_driver

case "$scenario" in
CF1 | CF2 | CF3 | CF4 | CF9)
  bounded "$SELF" "$scenario" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  subject_status "$scenario" "$rc" "$tmp/out" "$tmp/err"
  case "$scenario" in
  CF1) check_cf1 ;;
  CF2) check_cf2 ;;
  CF3) check_cf3 ;;
  CF4) check_cf4 ;;
  CF9) check_cf9 ;;
  esac
  ;;
CF10)
  bounded "$SELF" CF10 "$SELF" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  subject_status "CF10" "$rc" "$tmp/out" "$tmp/err"
  check_cf10
  ;;
CF5)
  cf5_peer_py > "$tmp/cf5-peer.py"
  timeout "$WATCHDOG" python3 "$tmp/cf5-peer.py" "$tmp/cf5.peer" >"$tmp/cf5.port" 2>"$tmp/cf5.peer.err" &
  peer_pid=$!
  peer_pids+=("$peer_pid")
  wait_for_file_line "$tmp/cf5.port" '^[0-9]+$' "$peer_pid" || setup_error "CF5 peer did not publish its port"
  port="$(head -n 1 "$tmp/cf5.port" | tr -d '[:space:]')"
  bounded "$SELF" CF5 "$port" >"$tmp/cf5.out" 2>"$tmp/cf5.err"
  rc=$?
  subject_status "CF5" "$rc" "$tmp/cf5.out" "$tmp/cf5.err"
  wait_peer "$peer_pid" "$tmp/cf5.peer.err" "CF5 peer"
  check_cf5
  ;;
CF6)
  cf6_peer_py > "$tmp/cf6-peer.py"
  timeout "$WATCHDOG" python3 "$tmp/cf6-peer.py" "$tmp/cf6.peer" >"$tmp/cf6.port" 2>"$tmp/cf6.peer.err" &
  peer_pid=$!
  peer_pids+=("$peer_pid")
  wait_for_file_line "$tmp/cf6.port" '^[0-9]+$' "$peer_pid" || setup_error "CF6 peer did not publish its port"
  port="$(head -n 1 "$tmp/cf6.port" | tr -d '[:space:]')"
  bounded "$SELF" CF6 "$port" >"$tmp/cf6.out" 2>"$tmp/cf6.err"
  rc=$?
  subject_status "CF6" "$rc" "$tmp/cf6.out" "$tmp/cf6.err"
  wait_peer "$peer_pid" "$tmp/cf6.peer.err" "CF6 peer"
  check_cf6
  ;;
CF7)
  cf7_peer_py > "$tmp/cf7-peer.py"
  timeout "$WATCHDOG" python3 "$tmp/cf7-peer.py" "$tmp/cf7.peer" >"$tmp/cf7.port" 2>"$tmp/cf7.peer.err" &
  peer_pid=$!
  peer_pids+=("$peer_pid")
  wait_for_file_line "$tmp/cf7.port" '^[0-9]+$' "$peer_pid" || setup_error "CF7 peer did not publish its port"
  port="$(head -n 1 "$tmp/cf7.port" | tr -d '[:space:]')"
  bounded "$SELF" CF7 "$port" >"$tmp/cf7.out" 2>"$tmp/cf7.err"
  rc=$?
  subject_status "CF7" "$rc" "$tmp/cf7.out" "$tmp/cf7.err"
  wait_peer "$peer_pid" "$tmp/cf7.peer.err" "CF7 peer"
  check_cf7
  ;;
CF8)
  cf8_client_py > "$tmp/cf8-client.py"
  timeout "$WATCHDOG" "$SELF" CF8 >"$tmp/cf8.log" 2>"$tmp/cf8.err" &
  peer_pid=$!
  peer_pids+=("$peer_pid")
  wait_for_file_line "$tmp/cf8.log" '^sf\|ready=127\.0\.0\.1:[0-9]+$' "$peer_pid" ||
    setup_error "CF8 caller did not publish its ready address" "$(tail -n 20 "$tmp/cf8.log" 2>/dev/null || true)" "$(tail -n 20 "$tmp/cf8.err" 2>/dev/null || true)"
  port="$(sed -n 's/^sf|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$tmp/cf8.log" | head -n 1)"
  [ -n "$port" ] || setup_error "CF8 ready address could not be parsed"
  timeout "$WATCHDOG" python3 "$tmp/cf8-client.py" "$port" "$tmp/cf8.peer" \
    >"$tmp/cf8.client.out" 2>"$tmp/cf8.client.err"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    kill "$peer_pid" 2>/dev/null || true
    setup_error "CF8 loopback client did not complete (exit $rc)" \
      "$(tail -n 20 "$tmp/cf8.client.err" 2>/dev/null || true)"
  fi
  wait "$peer_pid"
  rc=$?
  case "$rc" in
  0) : ;;
  124) watchdog_expired "CF8" "stderr: [$(tail -n 20 "$tmp/cf8.err" 2>/dev/null || true)]" ;;
  137) sigkill_terminated "CF8" "stderr: [$(tail -n 20 "$tmp/cf8.err" 2>/dev/null || true)]" ;;
  2) setup_error "CF8 caller reported a fixture setup failure (exit 2)" "stderr: [$(tail -n 20 "$tmp/cf8.err" 2>/dev/null || true)]" ;;
  125 | 126 | 127) setup_error "CF8: GNU timeout could not run the caller (exit $rc)" ;;
  *) then_failed "CF8 caller exited $rc" "stderr: [$(tail -n 20 "$tmp/cf8.err" 2>/dev/null || true)]" ;;
  esac
  check_cf8
  ;;
CF11)
  check_cf11
  ;;
CF12)
  path="$tmp/cf12.sock"
  if [ "${#path}" -gt 107 ]; then
    setup_error "CF12 AF_UNIX socket path exceeds 107 bytes (${#path}): $path"
  fi
  cf12_peer_py > "$tmp/cf12-peer.py"
  timeout "$WATCHDOG" python3 "$tmp/cf12-peer.py" "$path" "$tmp/cf12.ready" "$tmp/cf12.peer" \
    >"$tmp/cf12.peer.out" 2>"$tmp/cf12.peer.err" &
  peer_pid=$!
  peer_pids+=("$peer_pid")
  wait_for_file_line "$tmp/cf12.ready" '^ready$' "$peer_pid" || setup_error "CF12 peer did not publish its ready marker"
  bounded "$SELF" CF12 "$path" >"$tmp/cf12.out" 2>"$tmp/cf12.err"
  rc=$?
  subject_status "CF12" "$rc" "$tmp/cf12.out" "$tmp/cf12.err"
  wait_peer "$peer_pid" "$tmp/cf12.peer.err" "CF12 peer"
  check_cf12
  ;;
CF13)
  cf13_peer_py > "$tmp/cf13-peer.py"
  timeout "$WATCHDOG" python3 "$tmp/cf13-peer.py" >"$tmp/cf13.port" 2>"$tmp/cf13.peer.err" &
  peer_pid=$!
  peer_pids+=("$peer_pid")
  wait_for_file_line "$tmp/cf13.port" '^[0-9]+$' "$peer_pid" || setup_error "CF13 peer did not publish its port"
  port="$(head -n 1 "$tmp/cf13.port" | tr -d '[:space:]')"
  bounded "$SELF" CF13 "$port" >"$tmp/cf13.out" 2>"$tmp/cf13.err"
  rc=$?
  subject_status "CF13" "$rc" "$tmp/cf13.out" "$tmp/cf13.err"
  wait_peer "$peer_pid" "$tmp/cf13.peer.err" "CF13 peer"
  check_cf13
  ;;
esac

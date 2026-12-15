#!/usr/bin/env bash
# Buffered-reader contract checks: see tests/buf-reader.md.
#
#   nix develop -c lake build bufReaderTest
#   nix develop -c bash tests/buf-reader.sh BR1
#   nix develop -c bash tests/buf-reader.sh BR2
#   nix develop -c bash tests/buf-reader.sh BR3
#   nix develop -c bash tests/buf-reader.sh BR4
#   nix develop -c bash tests/buf-reader.sh BR5
#   nix develop -c bash tests/buf-reader.sh BR6
#
# Each scenario invokes one or more modes of the public test-only bufReaderTest executable over a deterministic
# in-process fake, the stub dictionary, or real adopted pipe ends with the harness clock. It reaches no network,
# language model or live clock. Its exit statuses classify a run:
#   0   the scenario passed
#   1   the scenario's own Then failed: a parsed field does not stand in the required relation
#   2   setup only: the build executable is missing, the driver exited nonzero, or stdout did not carry exactly
#       one well-formed subject record with every required nonempty field
#   124 the subject outlived the bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail
export LC_ALL=C

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/bufReaderTest"

setup_error() {
  printf 'buf-reader: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <scenario> <detail>...
  printf 'buf-reader: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <scenario> <detail>...
  printf 'buf-reader: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || setup_error "cannot enter the repository root: $repo_root"

[ "$#" -ge 1 ] ||
  setup_error "expected at least one scenario id" \
    "usage: nix develop -c bash tests/buf-reader.sh <BR1|BR2|BR3|BR4|BR5|BR6> [<id>...]"

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build bufReaderTest"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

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

# record_of <output> <prefix> — the one structured record on that stream, or nonzero when the output is not
# exactly one line carrying the prefix.
record_of() {
  local output="$1" prefix="$2"
  local -a lines=()
  mapfile -t lines <<<"$output"
  [ "${#lines[@]}" -eq 1 ] && [[ "${lines[0]}" == "$prefix"* ]] || return 1
  printf '%s' "${lines[0]}"
}

# assign_field <variable> <key> <record> <what> — bind the record's single nonempty `key` value. A missing,
# repeated or empty field is a malformed record, so it is a setup failure rather than a Then result.
assign_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# require_nat <value> <what> — a record count must be a decimal number before it addresses or sizes bytes.
require_nat() {
  case "$1" in
  '' | *[!0-9]*) setup_error "$2 is not a decimal count: [$1]" ;;
  *) : ;;
  esac
}

# subject_status <scenario> <rc> <stdout> <stderr file> — a zero subject exit proceeds to the scenario's own
# Then. A watchdog expiry or SIGKILL termination is reported distinctly; GNU timeout's own execution errors
# (125-127) and every other nonzero exit are setup failures, because no record was produced to assert against.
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
    setup_error "$id: the subject exited $rc without producing a record" "stdout: [$out]" "stderr: [$err]"
    ;;
  esac
}

# --- scenarios -----------------------------------------------------------------------------------

br1() {
  local out rc rec source request read read_size eof short expected
  out="$(bounded "$EXE" short-read 2>"$tmp/br1.err")"
  rc=$?
  subject_status BR1 "$rc" "$out" "$tmp/br1.err"
  rec="$(record_of "$out" 'bufReaderTest|short-read|')" ||
    setup_error "BR1: stdout did not carry exactly one bufReaderTest|short-read| record" "stdout: [$out]"
  assign_field source source "$rec" "BR1 record"
  assign_field request request "$rec" "BR1 record"
  assign_field read read "$rec" "BR1 record"
  assign_field read_size readSize "$rec" "BR1 record"
  assign_field eof eof "$rec" "BR1 record"
  assign_field short underlyingShort "$rec" "BR1 record"
  [ "$source" = "abcdefghij" ] ||
    then_failed "BR1: source=[$source] is not the scripted source abcdefghij (record: $rec)"
  require_nat "$request" "BR1 request"
  [ "$request" = "10" ] ||
    then_failed "BR1: request=[$request] is not the caller's ten-byte request (record: $rec)"
  expected="${source:0:$request}"
  [ "$read" = "$expected" ] ||
    then_failed "BR1: read=[$read] is not the first $request bytes [$expected] of the parsed source [$source] (record: $rec)"
  [ "$read_size" = "${#read}" ] ||
    then_failed "BR1: readSize=[$read_size] disagrees with the returned bytes [$read] (record: $rec)"
  [ "$read_size" = "$request" ] ||
    then_failed "BR1: readSize=[$read_size] is not the requested $request bytes (record: $rec)"
  [ "$eof" = "no" ] ||
    then_failed "BR1: eof=[$eof] while bytes were returned (record: $rec)"
  [ "$short" = "yes" ] ||
    then_failed "BR1: underlyingShort=[$short] so the source was not delivered through short reads (record: $rec)"
  note "BR1|ok|$rec"
}

br2() {
  local out rc rec source first_request second_request first second first_size second_size
  local first_eof second_eof first_under second_under expected_first expected_second
  out="$(bounded "$EXE" retain 2>"$tmp/br2.err")"
  rc=$?
  subject_status BR2 "$rc" "$out" "$tmp/br2.err"
  rec="$(record_of "$out" 'bufReaderTest|retain|')" ||
    setup_error "BR2: stdout did not carry exactly one bufReaderTest|retain| record" "stdout: [$out]"
  assign_field source source "$rec" "BR2 record"
  assign_field first_request firstRequest "$rec" "BR2 record"
  assign_field second_request secondRequest "$rec" "BR2 record"
  assign_field first first "$rec" "BR2 record"
  assign_field first_size firstReadSize "$rec" "BR2 record"
  assign_field first_eof firstEof "$rec" "BR2 record"
  assign_field second second "$rec" "BR2 record"
  assign_field second_size secondReadSize "$rec" "BR2 record"
  assign_field second_eof secondEof "$rec" "BR2 record"
  assign_field first_under firstUnderlying "$rec" "BR2 record"
  assign_field second_under secondUnderlying "$rec" "BR2 record"
  [ "$source" = "abcdefgh" ] ||
    then_failed "BR2: source=[$source] is not the scripted source abcdefgh (record: $rec)"
  require_nat "$first_request" "BR2 firstRequest"
  require_nat "$second_request" "BR2 secondRequest"
  [ "$first_request" = "4" ] && [ "$second_request" = "4" ] ||
    then_failed "BR2: requests=[$first_request,$second_request] are not the caller's two four-byte requests (record: $rec)"
  expected_first="${source:0:$first_request}"
  expected_second="${source:$first_request:$second_request}"
  [ "$first" = "$expected_first" ] ||
    then_failed "BR2: first=[$first] is not the first $first_request bytes [$expected_first] of the parsed source [$source] (record: $rec)"
  [ "$second" = "$expected_second" ] ||
    then_failed "BR2: second=[$second] is not the $second_request bytes [$expected_second] following the first request in the parsed source [$source] (record: $rec)"
  [ "$first_size" = "${#first}" ] ||
    then_failed "BR2: firstReadSize=[$first_size] disagrees with the returned first bytes [$first] (record: $rec)"
  [ "$second_size" = "${#second}" ] ||
    then_failed "BR2: secondReadSize=[$second_size] disagrees with the returned second bytes [$second] (record: $rec)"
  [ "$first_size" = "$first_request" ] ||
    then_failed "BR2: firstReadSize=[$first_size] is not the first request's $first_request bytes (record: $rec)"
  [ "$second_size" = "$second_request" ] ||
    then_failed "BR2: secondReadSize=[$second_size] is not the second request's $second_request bytes (record: $rec)"
  [ "$first_eof" = "no" ] ||
    then_failed "BR2: firstEof=[$first_eof] while bytes were returned (record: $rec)"
  [ "$second_eof" = "no" ] ||
    then_failed "BR2: secondEof=[$second_eof] while retained source bytes were returned (record: $rec)"
  [ "$first_under" = "1" ] ||
    then_failed "BR2: firstUnderlying=[$first_under] so the first request did not consume the single scripted delivery once (record: $rec)"
  [ "$second_under" = "0" ] ||
    then_failed "BR2: secondUnderlying=[$second_under] so the second request reached the carrier instead of the retained suffix (record: $rec)"
  note "BR2|ok|$rec"
}

br3() {
  local out rc rec source first_request second_request third_request first second third
  local first_eof second_eof third_eof expected_first expected_second
  out="$(bounded "$EXE" eof 2>"$tmp/br3.err")"
  rc=$?
  subject_status BR3 "$rc" "$out" "$tmp/br3.err"
  rec="$(record_of "$out" 'bufReaderTest|eof|')" ||
    setup_error "BR3: stdout did not carry exactly one bufReaderTest|eof| record" "stdout: [$out]"
  assign_field source source "$rec" "BR3 record"
  assign_field first_request firstRequest "$rec" "BR3 record"
  assign_field second_request secondRequest "$rec" "BR3 record"
  assign_field third_request thirdRequest "$rec" "BR3 record"
  assign_field first first "$rec" "BR3 record"
  assign_field first_eof firstEof "$rec" "BR3 record"
  assign_field second second "$rec" "BR3 record"
  assign_field second_eof secondEof "$rec" "BR3 record"
  assign_field third third "$rec" "BR3 record"
  assign_field third_eof thirdEof "$rec" "BR3 record"
  [ "$source" = "abcdef" ] ||
    then_failed "BR3: source=[$source] is not the scripted source abcdef (record: $rec)"
  require_nat "$first_request" "BR3 firstRequest"
  require_nat "$second_request" "BR3 secondRequest"
  require_nat "$third_request" "BR3 thirdRequest"
  [ "$first_request" = "4" ] && [ "$second_request" = "4" ] && [ "$third_request" = "4" ] ||
    then_failed "BR3: requests=[$first_request,$second_request,$third_request] are not the caller's three four-byte requests (record: $rec)"
  expected_first="${source:0:$first_request}"
  expected_second="${source:$first_request}"
  [ "$first" = "$expected_first" ] ||
    then_failed "BR3: first=[$first] is not the first $first_request bytes [$expected_first] of the parsed source [$source] (record: $rec)"
  [ "$second" = "$expected_second" ] ||
    then_failed "BR3: second=[$second] is not the source suffix [$expected_second] remaining after the first $first_request bytes (record: $rec)"
  [ "$first_eof" = "no" ] ||
    then_failed "BR3: firstEof=[$first_eof] while bytes were returned (record: $rec)"
  [ "$second_eof" = "no" ] ||
    then_failed "BR3: secondEof=[$second_eof] while the retained source suffix [$expected_second] was returned (record: $rec)"
  [ "$third" = "eof" ] ||
    then_failed "BR3: third=[$third] is not the end-of-stream marker after the source was drained (record: $rec)"
  [ "$third_eof" = "yes" ] ||
    then_failed "BR3: thirdEof=[$third_eof] is not yes at the end of the drained stream (record: $rec)"
  note "BR3|ok|$rec"
}

br4() {
  local out rc rec source request1 request2 request3
  local first_outcome first_read first_size first_eof second_outcome second_read second_size second_eof
  local third_outcome third_read third_size third_eof detail
  local under_first under_second under_third stop_id hooks_marker clock_now deadline1 deadline2
  local call1_hooks call1_clock call1_stop call1_res call1_deadline
  local call2_hooks call2_clock call2_stop call2_res call2_deadline
  local expected_first expected_second expected_third rec_read rec_stop rec_deadline

  # field-read: two refills carry the caller's hooks/clock/stop/deadline; request2 is served from the suffix.
  out="$(bounded "$EXE" field-read 2>"$tmp/br4-field-read.err")"
  rc=$?
  subject_status BR4 "$rc" "$out" "$tmp/br4-field-read.err"
  rec="$(record_of "$out" 'bufReaderTest|field-read|')" ||
    setup_error "BR4: stdout did not carry exactly one bufReaderTest|field-read| record" "stdout: [$out]"
  assign_field source source "$rec" "BR4 field-read record"
  assign_field request1 request1 "$rec" "BR4 field-read record"
  assign_field first_outcome firstOutcome "$rec" "BR4 field-read record"
  assign_field first_read firstRead "$rec" "BR4 field-read record"
  assign_field first_size firstReadSize "$rec" "BR4 field-read record"
  assign_field first_eof firstEof "$rec" "BR4 field-read record"
  assign_field under_first underlyingAfterFirst "$rec" "BR4 field-read record"
  assign_field request2 request2 "$rec" "BR4 field-read record"
  assign_field second_outcome secondOutcome "$rec" "BR4 field-read record"
  assign_field second_read secondRead "$rec" "BR4 field-read record"
  assign_field second_size secondReadSize "$rec" "BR4 field-read record"
  assign_field second_eof secondEof "$rec" "BR4 field-read record"
  assign_field under_second underlyingAfterSecond "$rec" "BR4 field-read record"
  assign_field stop_id stopId "$rec" "BR4 field-read record"
  assign_field hooks_marker hooksMarker "$rec" "BR4 field-read record"
  assign_field clock_now clockNow "$rec" "BR4 field-read record"
  assign_field deadline1 deadline1 "$rec" "BR4 field-read record"
  assign_field deadline2 deadline2 "$rec" "BR4 field-read record"
  assign_field call1_hooks call1Hooks "$rec" "BR4 field-read record"
  assign_field call1_clock call1Clock "$rec" "BR4 field-read record"
  assign_field call1_stop call1Stop "$rec" "BR4 field-read record"
  assign_field call1_res call1StopResolved "$rec" "BR4 field-read record"
  assign_field call1_deadline call1Deadline "$rec" "BR4 field-read record"
  assign_field call2_hooks call2Hooks "$rec" "BR4 field-read record"
  assign_field call2_clock call2Clock "$rec" "BR4 field-read record"
  assign_field call2_stop call2Stop "$rec" "BR4 field-read record"
  assign_field call2_res call2StopResolved "$rec" "BR4 field-read record"
  assign_field call2_deadline call2Deadline "$rec" "BR4 field-read record"
  [ "$source" = "abcdefgh" ] ||
    then_failed "BR4 field-read: source=[$source] is not the scripted source abcdefgh (record: $rec)"
  require_nat "$request1" "BR4 field-read request1"
  require_nat "$request2" "BR4 field-read request2"
  require_nat "$under_first" "BR4 field-read underlyingAfterFirst"
  require_nat "$under_second" "BR4 field-read underlyingAfterSecond"
  [ "$request1" = "4" ] && [ "$request2" = "4" ] ||
    then_failed "BR4 field-read: requests=[$request1,$request2] are not the caller's two four-byte requests (record: $rec)"
  [ "$hooks_marker" = "4242" ] ||
    then_failed "BR4 field-read: hooksMarker=[$hooks_marker] is not the supplied marker 4242 (record: $rec)"
  [ "$clock_now" = "4241" ] ||
    then_failed "BR4 field-read: clockNow=[$clock_now] is not the supplied clock marker 4241 (record: $rec)"
  [ "$deadline1" = "1000" ] && [ "$deadline2" = "2000" ] ||
    then_failed "BR4 field-read: deadlines=[$deadline1,$deadline2] are not the supplied 1000 and 2000 (record: $rec)"
  expected_first="${source:0:$request1}"
  expected_second="${source:$request1:$request2}"
  [ "$first_outcome" = "data" ] ||
    then_failed "BR4 field-read: firstOutcome=[$first_outcome] is not data (record: $rec)"
  [ "$first_read" = "$expected_first" ] ||
    then_failed "BR4 field-read: firstRead=[$first_read] is not the first $request1 bytes [$expected_first] of the parsed source [$source] (record: $rec)"
  [ "$first_size" = "${#first_read}" ] && [ "$first_size" = "$request1" ] ||
    then_failed "BR4 field-read: firstReadSize=[$first_size] disagrees with the returned first bytes [$first_read] or the request (record: $rec)"
  [ "$first_eof" = "no" ] ||
    then_failed "BR4 field-read: firstEof=[$first_eof] while bytes were returned (record: $rec)"
  [ "$second_outcome" = "data" ] ||
    then_failed "BR4 field-read: secondOutcome=[$second_outcome] is not data (record: $rec)"
  [ "$second_read" = "$expected_second" ] ||
    then_failed "BR4 field-read: secondRead=[$second_read] is not the $request2 retained bytes [$expected_second] following the first request in the parsed source [$source] (record: $rec)"
  [ "$second_size" = "${#second_read}" ] && [ "$second_size" = "$request2" ] ||
    then_failed "BR4 field-read: secondReadSize=[$second_size] disagrees with the returned second bytes [$second_read] or the request (record: $rec)"
  [ "$second_eof" = "no" ] ||
    then_failed "BR4 field-read: secondEof=[$second_eof] while retained bytes were returned (record: $rec)"
  [ "$under_first" -gt 0 ] ||
    then_failed "BR4 field-read: underlyingAfterFirst=[$under_first] so no field refill was observed (record: $rec)"
  [ "$under_second" = "$under_first" ] ||
    then_failed "BR4 field-read: underlyingAfterSecond=[$under_second] so the second request reached the carrier instead of the retained suffix (record: $rec)"
  [ "$call1_hooks" = "$hooks_marker" ] && [ "$call1_clock" = "$clock_now" ] &&
    [ "$call1_stop" = "$stop_id" ] && [ "$call1_deadline" = "$deadline1" ] ||
    then_failed "BR4 field-read: call1 did not receive the caller's hooks/clock/stop/deadline [hooks=$call1_hooks clock=$call1_clock stop=$call1_stop deadline=$call1_deadline] (record: $rec)"
  [ "$call1_res" = "no" ] ||
    then_failed "BR4 field-read: call1StopResolved=[$call1_res] while the stop was unresolved (record: $rec)"
  [ "$call2_hooks" = "$hooks_marker" ] && [ "$call2_clock" = "$clock_now" ] &&
    [ "$call2_stop" = "$stop_id" ] && [ "$call2_deadline" = "$deadline1" ] ||
    then_failed "BR4 field-read: call2 did not receive the caller's hooks/clock/stop/deadline [hooks=$call2_hooks clock=$call2_clock stop=$call2_stop deadline=$call2_deadline] (record: $rec)"
  [ "$call2_res" = "no" ] ||
    then_failed "BR4 field-read: call2StopResolved=[$call2_res] while the stop was unresolved (record: $rec)"
  rec_read="$rec"

  # field-stop: a resolved stop wins, the bytes already taken are restored, and the next read serves them.
  out="$(bounded "$EXE" field-stop 2>"$tmp/br4-field-stop.err")"
  rc=$?
  subject_status BR4 "$rc" "$out" "$tmp/br4-field-stop.err"
  rec="$(record_of "$out" 'bufReaderTest|field-stop|')" ||
    setup_error "BR4: stdout did not carry exactly one bufReaderTest|field-stop| record" "stdout: [$out]"
  assign_field source source "$rec" "BR4 field-stop record"
  assign_field request1 request1 "$rec" "BR4 field-stop record"
  assign_field first_outcome firstOutcome "$rec" "BR4 field-stop record"
  assign_field first_read firstRead "$rec" "BR4 field-stop record"
  assign_field first_size firstReadSize "$rec" "BR4 field-stop record"
  assign_field first_eof firstEof "$rec" "BR4 field-stop record"
  assign_field under_first underlyingAfterFirst "$rec" "BR4 field-stop record"
  assign_field request2 request2 "$rec" "BR4 field-stop record"
  assign_field second_outcome secondOutcome "$rec" "BR4 field-stop record"
  assign_field second_read secondRead "$rec" "BR4 field-stop record"
  assign_field second_size secondReadSize "$rec" "BR4 field-stop record"
  assign_field second_eof secondEof "$rec" "BR4 field-stop record"
  assign_field under_second underlyingAfterSecond "$rec" "BR4 field-stop record"
  assign_field request3 request3 "$rec" "BR4 field-stop record"
  assign_field third_outcome thirdOutcome "$rec" "BR4 field-stop record"
  assign_field third_read thirdRead "$rec" "BR4 field-stop record"
  assign_field third_size thirdReadSize "$rec" "BR4 field-stop record"
  assign_field third_eof thirdEof "$rec" "BR4 field-stop record"
  assign_field under_third underlyingAfterThird "$rec" "BR4 field-stop record"
  assign_field stop_id stopId "$rec" "BR4 field-stop record"
  assign_field hooks_marker hooksMarker "$rec" "BR4 field-stop record"
  assign_field clock_now clockNow "$rec" "BR4 field-stop record"
  assign_field deadline1 deadline1 "$rec" "BR4 field-stop record"
  assign_field deadline2 deadline2 "$rec" "BR4 field-stop record"
  assign_field call1_hooks call1Hooks "$rec" "BR4 field-stop record"
  assign_field call1_clock call1Clock "$rec" "BR4 field-stop record"
  assign_field call1_stop call1Stop "$rec" "BR4 field-stop record"
  assign_field call1_res call1StopResolved "$rec" "BR4 field-stop record"
  assign_field call1_deadline call1Deadline "$rec" "BR4 field-stop record"
  assign_field call2_hooks call2Hooks "$rec" "BR4 field-stop record"
  assign_field call2_clock call2Clock "$rec" "BR4 field-stop record"
  assign_field call2_stop call2Stop "$rec" "BR4 field-stop record"
  assign_field call2_res call2StopResolved "$rec" "BR4 field-stop record"
  assign_field call2_deadline call2Deadline "$rec" "BR4 field-stop record"
  [ "$source" = "abcdef" ] ||
    then_failed "BR4 field-stop: source=[$source] is not the scripted source abcdef (record: $rec)"
  require_nat "$request1" "BR4 field-stop request1"
  require_nat "$request2" "BR4 field-stop request2"
  require_nat "$request3" "BR4 field-stop request3"
  require_nat "$under_first" "BR4 field-stop underlyingAfterFirst"
  require_nat "$under_second" "BR4 field-stop underlyingAfterSecond"
  require_nat "$under_third" "BR4 field-stop underlyingAfterThird"
  [ "$request1" = "4" ] && [ "$request2" = "4" ] && [ "$request3" = "2" ] ||
    then_failed "BR4 field-stop: requests=[$request1,$request2,$request3] are not the caller's 4, 4 and 2 byte requests (record: $rec)"
  [ "$hooks_marker" = "4242" ] ||
    then_failed "BR4 field-stop: hooksMarker=[$hooks_marker] is not the supplied marker 4242 (record: $rec)"
  [ "$clock_now" = "4241" ] ||
    then_failed "BR4 field-stop: clockNow=[$clock_now] is not the supplied clock marker 4241 (record: $rec)"
  [ "$deadline1" = "1000" ] && [ "$deadline2" = "2000" ] ||
    then_failed "BR4 field-stop: deadlines=[$deadline1,$deadline2] are not the supplied 1000 and 2000 (record: $rec)"
  expected_first="${source:0:$request1}"
  expected_third="${source:$request1:$request3}"
  [ "$first_outcome" = "data" ] && [ "$first_read" = "$expected_first" ] &&
    [ "$first_size" = "${#first_read}" ] && [ "$first_size" = "$request1" ] && [ "$first_eof" = "no" ] ||
    then_failed "BR4 field-stop: first request was not served [$expected_first] from the parsed source [$source] (record: $rec)"
  [ "$second_outcome" = "stop" ] ||
    then_failed "BR4 field-stop: secondOutcome=[$second_outcome] is not the stop winner (record: $rec)"
  [ "$second_read" = "stop" ] && [ "$second_size" = "0" ] && [ "$second_eof" = "no" ] ||
    then_failed "BR4 field-stop: a stop winner rendered bytes or eof [read=$second_read size=$second_size eof=$second_eof] (record: $rec)"
  [ "$third_outcome" = "data" ] && [ "$third_read" = "$expected_third" ] &&
    [ "$third_size" = "${#third_read}" ] && [ "$third_size" = "$request3" ] && [ "$third_eof" = "no" ] ||
    then_failed "BR4 field-stop: third read=[$third_read] is not the restored suffix [$expected_third] served after the stop (record: $rec)"
  [ "$under_first" -gt 0 ] && [ "$under_second" -gt "$under_first" ] ||
    then_failed "BR4 field-stop: underlying counts after first and second [$under_first,$under_second] did not show the interrupted refill reaching the field (record: $rec)"
  [ "$under_third" = "$under_second" ] ||
    then_failed "BR4 field-stop: underlyingAfterThird=[$under_third] so the restored suffix was not served without a further field call (record: $rec)"
  [ "$call1_hooks" = "$hooks_marker" ] && [ "$call1_clock" = "$clock_now" ] &&
    [ "$call1_stop" = "$stop_id" ] && [ "$call1_deadline" = "$deadline1" ] && [ "$call1_res" = "no" ] ||
    then_failed "BR4 field-stop: call1 did not receive the caller's unresolved hooks/clock/stop/deadline (record: $rec)"
  [ "$call2_hooks" = "$hooks_marker" ] && [ "$call2_clock" = "$clock_now" ] &&
    [ "$call2_stop" = "$stop_id" ] && [ "$call2_deadline" = "$deadline2" ] && [ "$call2_res" = "yes" ] ||
    then_failed "BR4 field-stop: call2 did not receive the caller's resolved stop and deadline2 (record: $rec)"
  rec_stop="$rec"

  # field-deadline: the field's scripted expiry is propagated and the collected suffix stays available.
  out="$(bounded "$EXE" field-deadline 2>"$tmp/br4-field-deadline.err")"
  rc=$?
  subject_status BR4 "$rc" "$out" "$tmp/br4-field-deadline.err"
  rec="$(record_of "$out" 'bufReaderTest|field-deadline|')" ||
    setup_error "BR4: stdout did not carry exactly one bufReaderTest|field-deadline| record" "stdout: [$out]"
  assign_field source source "$rec" "BR4 field-deadline record"
  assign_field request1 request1 "$rec" "BR4 field-deadline record"
  assign_field first_outcome firstOutcome "$rec" "BR4 field-deadline record"
  assign_field first_read firstRead "$rec" "BR4 field-deadline record"
  assign_field first_size firstReadSize "$rec" "BR4 field-deadline record"
  assign_field first_eof firstEof "$rec" "BR4 field-deadline record"
  assign_field under_first underlyingAfterFirst "$rec" "BR4 field-deadline record"
  assign_field request2 request2 "$rec" "BR4 field-deadline record"
  assign_field second_outcome secondOutcome "$rec" "BR4 field-deadline record"
  assign_field second_size secondReadSize "$rec" "BR4 field-deadline record"
  assign_field second_eof secondEof "$rec" "BR4 field-deadline record"
  assign_field detail secondDetail "$rec" "BR4 field-deadline record"
  assign_field under_second underlyingAfterSecond "$rec" "BR4 field-deadline record"
  assign_field request3 request3 "$rec" "BR4 field-deadline record"
  assign_field third_outcome thirdOutcome "$rec" "BR4 field-deadline record"
  assign_field third_read thirdRead "$rec" "BR4 field-deadline record"
  assign_field third_size thirdReadSize "$rec" "BR4 field-deadline record"
  assign_field third_eof thirdEof "$rec" "BR4 field-deadline record"
  assign_field under_third underlyingAfterThird "$rec" "BR4 field-deadline record"
  assign_field stop_id stopId "$rec" "BR4 field-deadline record"
  assign_field hooks_marker hooksMarker "$rec" "BR4 field-deadline record"
  assign_field clock_now clockNow "$rec" "BR4 field-deadline record"
  assign_field deadline1 deadline1 "$rec" "BR4 field-deadline record"
  assign_field deadline2 deadline2 "$rec" "BR4 field-deadline record"
  assign_field call1_hooks call1Hooks "$rec" "BR4 field-deadline record"
  assign_field call1_clock call1Clock "$rec" "BR4 field-deadline record"
  assign_field call1_stop call1Stop "$rec" "BR4 field-deadline record"
  assign_field call1_res call1StopResolved "$rec" "BR4 field-deadline record"
  assign_field call1_deadline call1Deadline "$rec" "BR4 field-deadline record"
  assign_field call2_hooks call2Hooks "$rec" "BR4 field-deadline record"
  assign_field call2_clock call2Clock "$rec" "BR4 field-deadline record"
  assign_field call2_stop call2Stop "$rec" "BR4 field-deadline record"
  assign_field call2_res call2StopResolved "$rec" "BR4 field-deadline record"
  assign_field call2_deadline call2Deadline "$rec" "BR4 field-deadline record"
  [ "$source" = "abcdef" ] ||
    then_failed "BR4 field-deadline: source=[$source] is not the scripted source abcdef (record: $rec)"
  require_nat "$request1" "BR4 field-deadline request1"
  require_nat "$request2" "BR4 field-deadline request2"
  require_nat "$request3" "BR4 field-deadline request3"
  require_nat "$under_first" "BR4 field-deadline underlyingAfterFirst"
  require_nat "$under_second" "BR4 field-deadline underlyingAfterSecond"
  require_nat "$under_third" "BR4 field-deadline underlyingAfterThird"
  [ "$request1" = "4" ] && [ "$request2" = "4" ] && [ "$request3" = "2" ] ||
    then_failed "BR4 field-deadline: requests=[$request1,$request2,$request3] are not the caller's 4, 4 and 2 byte requests (record: $rec)"
  [ "$hooks_marker" = "4242" ] ||
    then_failed "BR4 field-deadline: hooksMarker=[$hooks_marker] is not the supplied marker 4242 (record: $rec)"
  [ "$clock_now" = "4241" ] ||
    then_failed "BR4 field-deadline: clockNow=[$clock_now] is not the supplied clock marker 4241 (record: $rec)"
  [ "$deadline1" = "1000" ] && [ "$deadline2" = "2000" ] ||
    then_failed "BR4 field-deadline: deadlines=[$deadline1,$deadline2] are not the supplied 1000 and 2000 (record: $rec)"
  expected_first="${source:0:$request1}"
  expected_third="${source:$request1:$request3}"
  [ "$first_outcome" = "data" ] && [ "$first_read" = "$expected_first" ] &&
    [ "$first_size" = "${#first_read}" ] && [ "$first_size" = "$request1" ] && [ "$first_eof" = "no" ] ||
    then_failed "BR4 field-deadline: first request was not served [$expected_first] from the parsed source [$source] (record: $rec)"
  [ "$second_outcome" = "error" ] ||
    then_failed "BR4 field-deadline: secondOutcome=[$second_outcome] is not the propagated field error (record: $rec)"
  [ "$detail" = "bufReaderTest fake: deadline expired" ] ||
    then_failed "BR4 field-deadline: secondDetail=[$detail] is not the fake's scripted expiry message (record: $rec)"
  [ "$second_size" = "0" ] && [ "$second_eof" = "no" ] ||
    then_failed "BR4 field-deadline: an error outcome rendered bytes or eof [size=$second_size eof=$second_eof] (record: $rec)"
  [ "$third_outcome" = "data" ] && [ "$third_read" = "$expected_third" ] &&
    [ "$third_size" = "${#third_read}" ] && [ "$third_size" = "$request3" ] && [ "$third_eof" = "no" ] ||
    then_failed "BR4 field-deadline: third read=[$third_read] is not the restored suffix [$expected_third] served after the expiry (record: $rec)"
  [ "$under_first" -gt 0 ] && [ "$under_second" -gt "$under_first" ] ||
    then_failed "BR4 field-deadline: underlying counts after first and second [$under_first,$under_second] did not show the second request reaching the field (record: $rec)"
  [ "$under_third" = "$under_second" ] ||
    then_failed "BR4 field-deadline: underlyingAfterThird=[$under_third] so the restored suffix was not served without a further field call (record: $rec)"
  [ "$call1_hooks" = "$hooks_marker" ] && [ "$call1_clock" = "$clock_now" ] &&
    [ "$call1_stop" = "$stop_id" ] && [ "$call1_deadline" = "$deadline1" ] && [ "$call1_res" = "no" ] ||
    then_failed "BR4 field-deadline: call1 did not receive the caller's hooks/clock/stop/deadline1 (record: $rec)"
  [ "$call2_hooks" = "$hooks_marker" ] && [ "$call2_clock" = "$clock_now" ] &&
    [ "$call2_stop" = "$stop_id" ] && [ "$call2_deadline" = "$deadline2" ] && [ "$call2_res" = "no" ] ||
    then_failed "BR4 field-deadline: call2 did not receive the caller's hooks/clock/stop/deadline2 (record: $rec)"
  rec_deadline="$rec"

  note "BR4|ok|$rec_read"
  note "BR4|ok|$rec_stop"
  note "BR4|ok|$rec_deadline"
}

br5() {
  local out rc rec source recv_field stop_id stop_resolved hooks_marker clock_now deadline
  local request1 first_outcome first_read first_size first_eof under_first field_first
  local request2 second_outcome second_read second_size second_eof under_second field_second
  local expected_first

  out="$(bounded "$EXE" fallback 2>"$tmp/br5.err")"
  rc=$?
  subject_status BR5 "$rc" "$out" "$tmp/br5.err"
  rec="$(record_of "$out" 'bufReaderTest|fallback|')" ||
    setup_error "BR5: stdout did not carry exactly one bufReaderTest|fallback| record" "stdout: [$out]"
  assign_field source source "$rec" "BR5 record"
  assign_field recv_field recvField "$rec" "BR5 record"
  assign_field stop_id stopId "$rec" "BR5 record"
  assign_field stop_resolved stopResolved "$rec" "BR5 record"
  assign_field hooks_marker hooksMarker "$rec" "BR5 record"
  assign_field clock_now clockNow "$rec" "BR5 record"
  assign_field deadline deadline "$rec" "BR5 record"
  assign_field request1 request1 "$rec" "BR5 record"
  assign_field first_outcome firstOutcome "$rec" "BR5 record"
  assign_field first_read firstRead "$rec" "BR5 record"
  assign_field first_size firstReadSize "$rec" "BR5 record"
  assign_field first_eof firstEof "$rec" "BR5 record"
  assign_field under_first underlyingAfterFirst "$rec" "BR5 record"
  assign_field field_first fieldAfterFirst "$rec" "BR5 record"
  assign_field request2 request2 "$rec" "BR5 record"
  assign_field second_outcome secondOutcome "$rec" "BR5 record"
  assign_field second_read secondRead "$rec" "BR5 record"
  assign_field second_size secondReadSize "$rec" "BR5 record"
  assign_field second_eof secondEof "$rec" "BR5 record"
  assign_field under_second underlyingAfterSecond "$rec" "BR5 record"
  assign_field field_second fieldAfterSecond "$rec" "BR5 record"
  [ "$source" = "abcdefgh" ] ||
    then_failed "BR5: source=[$source] is not the scripted source abcdefgh (record: $rec)"
  [ "$recv_field" = "none" ] ||
    then_failed "BR5: recvField=[$recv_field] is not none on the stub dictionary (record: $rec)"
  [ "$stop_resolved" = "yes" ] ||
    then_failed "BR5: stopResolved=[$stop_resolved] so the caller's resolved stop was not supplied (record: $rec)"
  [ "$hooks_marker" = "4242" ] ||
    then_failed "BR5: hooksMarker=[$hooks_marker] is not the supplied marker 4242 (record: $rec)"
  [ "$clock_now" = "4241" ] ||
    then_failed "BR5: clockNow=[$clock_now] is not the supplied clock marker 4241 (record: $rec)"
  [ "$deadline" = "1000" ] ||
    then_failed "BR5: deadline=[$deadline] is not the supplied 1000 (record: $rec)"
  require_nat "$request1" "BR5 request1"
  require_nat "$request2" "BR5 request2"
  require_nat "$under_first" "BR5 underlyingAfterFirst"
  require_nat "$under_second" "BR5 underlyingAfterSecond"
  require_nat "$field_first" "BR5 fieldAfterFirst"
  require_nat "$field_second" "BR5 fieldAfterSecond"
  [ "$request1" = "10" ] && [ "$request2" = "4" ] ||
    then_failed "BR5: requests=[$request1,$request2] are not the caller's ten-byte and four-byte requests (record: $rec)"
  expected_first="${source:0:$request1}"
  [ "$first_outcome" = "data" ] ||
    then_failed "BR5: firstOutcome=[$first_outcome] is not data: plain read must serve a field-none carrier regardless of stop and deadline (record: $rec)"
  [ "$first_read" = "$expected_first" ] ||
    then_failed "BR5: firstRead=[$first_read] is not the parsed source prefix [$expected_first] served through plain read (record: $rec)"
  [ "$first_size" = "${#first_read}" ] && [ "$first_size" = "${#expected_first}" ] ||
    then_failed "BR5: firstReadSize=[$first_size] disagrees with the returned bytes [$first_read] (record: $rec)"
  [ "$first_eof" = "no" ] ||
    then_failed "BR5: firstEof=[$first_eof] while bytes were returned (record: $rec)"
  [ "$under_first" -gt 0 ] ||
    then_failed "BR5: underlyingAfterFirst=[$under_first] so no plain read served the first request (record: $rec)"
  [ "$field_first" = "0" ] ||
    then_failed "BR5: fieldAfterFirst=[$field_first] so the field was consulted on a field-none carrier (record: $rec)"
  [ "$second_outcome" = "eof" ] ||
    then_failed "BR5: secondOutcome=[$second_outcome] is not eof on the drained plain-read stream (record: $rec)"
  [ "$second_read" = "eof" ] && [ "$second_size" = "0" ] && [ "$second_eof" = "yes" ] ||
    then_failed "BR5: second request did not report eof [read=$second_read size=$second_size eof=$second_eof] (record: $rec)"
  [ "$under_second" -gt "$under_first" ] ||
    then_failed "BR5: underlyingAfterSecond=[$under_second] so the second request did not reach the plain read path (record: $rec)"
  [ "$field_second" = "0" ] ||
    then_failed "BR5: fieldAfterSecond=[$field_second] so the field was consulted on a field-none carrier (record: $rec)"
  note "BR5|ok|$rec"
}

br6() {
  local out rc rec_assemble rec_stop source request outcome read read_size eof deadline second_delay
  local stop_id first_request first_outcome first_read first_size first_eof
  local second_request second_outcome second_read second_size second_eof deadline2 advance
  local third_request third_outcome third_read third_size third_eof
  local expected_read expected_first expected_third

  # pipe-assemble: one reader over a real adopted pipe end assembles a request across underlying recv? reads.
  out="$(bounded "$EXE" pipe-assemble 2>"$tmp/br6-pipe-assemble.err")"
  rc=$?
  subject_status BR6 "$rc" "$out" "$tmp/br6-pipe-assemble.err"
  rec_assemble="$(record_of "$out" 'bufReaderTest|pipe-assemble|')" ||
    setup_error "BR6: stdout did not carry exactly one bufReaderTest|pipe-assemble| record" "stdout: [$out]"
  assign_field source source "$rec_assemble" "BR6 pipe-assemble record"
  assign_field request request "$rec_assemble" "BR6 pipe-assemble record"
  assign_field outcome outcome "$rec_assemble" "BR6 pipe-assemble record"
  assign_field read read "$rec_assemble" "BR6 pipe-assemble record"
  assign_field read_size readSize "$rec_assemble" "BR6 pipe-assemble record"
  assign_field eof eof "$rec_assemble" "BR6 pipe-assemble record"
  assign_field deadline deadline "$rec_assemble" "BR6 pipe-assemble record"
  assign_field second_delay secondWriteDelay "$rec_assemble" "BR6 pipe-assemble record"
  [ "$source" = "abcdef" ] ||
    then_failed "BR6 pipe-assemble: source=[$source] is not the scripted source abcdef (record: $rec_assemble)"
  require_nat "$request" "BR6 pipe-assemble request"
  require_nat "$read_size" "BR6 pipe-assemble readSize"
  require_nat "$second_delay" "BR6 pipe-assemble secondWriteDelay"
  [ "$request" = "6" ] ||
    then_failed "BR6 pipe-assemble: request=[$request] is not the caller's six-byte request (record: $rec_assemble)"
  expected_read="${source:0:$request}"
  [ "$outcome" = "data" ] ||
    then_failed "BR6 pipe-assemble: outcome=[$outcome] is not data (record: $rec_assemble)"
  [ "$read" = "$expected_read" ] ||
    then_failed "BR6 pipe-assemble: read=[$read] is not the parsed source bytes [$expected_read] assembled across the peer's two writes (record: $rec_assemble)"
  [ "$read_size" = "${#read}" ] && [ "$read_size" = "$request" ] ||
    then_failed "BR6 pipe-assemble: readSize=[$read_size] disagrees with the returned bytes [$read] or the request (record: $rec_assemble)"
  [ "$eof" = "no" ] ||
    then_failed "BR6 pipe-assemble: eof=[$eof] while bytes were returned (record: $rec_assemble)"
  [ "$deadline" = "none" ] ||
    then_failed "BR6 pipe-assemble: deadline=[$deadline] is not the stated deadline=none of this leg (record: $rec_assemble)"
  [ "$second_delay" -gt 0 ] ||
    then_failed "BR6 pipe-assemble: secondWriteDelay=[$second_delay] so the peer's second write was not scheduled after the read began (record: $rec_assemble)"

  # pipe-stop: the real-carrier stop winner preserves the over-delivered suffix for the next read.
  out="$(bounded "$EXE" pipe-stop 2>"$tmp/br6-pipe-stop.err")"
  rc=$?
  subject_status BR6 "$rc" "$out" "$tmp/br6-pipe-stop.err"
  rec_stop="$(record_of "$out" 'bufReaderTest|pipe-stop|')" ||
    setup_error "BR6: stdout did not carry exactly one bufReaderTest|pipe-stop| record" "stdout: [$out]"
  assign_field source source "$rec_stop" "BR6 pipe-stop record"
  assign_field stop_id stopId "$rec_stop" "BR6 pipe-stop record"
  assign_field first_request firstRequest "$rec_stop" "BR6 pipe-stop record"
  assign_field first_outcome firstOutcome "$rec_stop" "BR6 pipe-stop record"
  assign_field first_read firstRead "$rec_stop" "BR6 pipe-stop record"
  assign_field first_size firstReadSize "$rec_stop" "BR6 pipe-stop record"
  assign_field first_eof firstEof "$rec_stop" "BR6 pipe-stop record"
  assign_field second_request secondRequest "$rec_stop" "BR6 pipe-stop record"
  assign_field second_outcome secondOutcome "$rec_stop" "BR6 pipe-stop record"
  assign_field second_read secondRead "$rec_stop" "BR6 pipe-stop record"
  assign_field second_size secondReadSize "$rec_stop" "BR6 pipe-stop record"
  assign_field second_eof secondEof "$rec_stop" "BR6 pipe-stop record"
  assign_field deadline2 deadline2 "$rec_stop" "BR6 pipe-stop record"
  assign_field advance advance "$rec_stop" "BR6 pipe-stop record"
  assign_field third_request thirdRequest "$rec_stop" "BR6 pipe-stop record"
  assign_field third_outcome thirdOutcome "$rec_stop" "BR6 pipe-stop record"
  assign_field third_read thirdRead "$rec_stop" "BR6 pipe-stop record"
  assign_field third_size thirdReadSize "$rec_stop" "BR6 pipe-stop record"
  assign_field third_eof thirdEof "$rec_stop" "BR6 pipe-stop record"
  [ "$source" = "abcdef" ] ||
    then_failed "BR6 pipe-stop: source=[$source] is not the scripted source abcdef (record: $rec_stop)"
  require_nat "$first_request" "BR6 pipe-stop firstRequest"
  require_nat "$second_request" "BR6 pipe-stop secondRequest"
  require_nat "$third_request" "BR6 pipe-stop thirdRequest"
  [ "$first_request" = "4" ] && [ "$second_request" = "4" ] && [ "$third_request" = "2" ] ||
    then_failed "BR6 pipe-stop: requests=[$first_request,$second_request,$third_request] are not the caller's 4, 4 and 2 byte requests (record: $rec_stop)"
  expected_first="${source:0:$first_request}"
  expected_third="${source:$first_request:$third_request}"
  [ "$first_outcome" = "data" ] && [ "$first_read" = "$expected_first" ] &&
    [ "$first_size" = "${#first_read}" ] && [ "$first_size" = "$first_request" ] && [ "$first_eof" = "no" ] ||
    then_failed "BR6 pipe-stop: first request was not served [$expected_first] from the parsed source [$source] (record: $rec_stop)"
  [ "$second_outcome" = "stop" ] ||
    then_failed "BR6 pipe-stop: secondOutcome=[$second_outcome] is not the stop winner (record: $rec_stop)"
  [ "$second_read" = "stop" ] && [ "$second_size" = "0" ] && [ "$second_eof" = "no" ] ||
    then_failed "BR6 pipe-stop: a stop winner rendered bytes or eof [read=$second_read size=$second_size eof=$second_eof] (record: $rec_stop)"
  [ "$deadline2" = "1000" ] ||
    then_failed "BR6 pipe-stop: deadline2=[$deadline2] is not the armed 1000 deadline (record: $rec_stop)"
  [ "$advance" = "yes" ] ||
    then_failed "BR6 pipe-stop: advance=[$advance] so the harness clock did not run the advance-withdraw step after the stop win (record: $rec_stop)"
  [ "$third_outcome" = "data" ] && [ "$third_read" = "$expected_third" ] &&
    [ "$third_size" = "${#third_read}" ] && [ "$third_size" = "$third_request" ] && [ "$third_eof" = "no" ] ||
    then_failed "BR6 pipe-stop: third read=[$third_read] is not the retained suffix [$expected_third] served after the stop (record: $rec_stop)"

  note "BR6|ok|$rec_assemble"
  note "BR6|ok|$rec_stop"
}

for scenario in "$@"; do
  case "$scenario" in
  BR1) br1 ;;
  BR2) br2 ;;
  BR3) br3 ;;
  BR4) br4 ;;
  BR5) br5 ;;
  BR6) br6 ;;
  *) setup_error "unknown scenario '$scenario'" "known: BR1 BR2 BR3 BR4 BR5 BR6" ;;
  esac
  note "buf-reader: $scenario passed"
done
exit 0

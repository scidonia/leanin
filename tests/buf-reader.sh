#!/usr/bin/env bash
# Buffered-reader contract checks: see tests/buf-reader.md.
#
#   nix develop -c lake build bufReaderTest
#   nix develop -c bash tests/buf-reader.sh BR1
#   nix develop -c bash tests/buf-reader.sh BR2
#   nix develop -c bash tests/buf-reader.sh BR3
#
# Each scenario invokes one mode of the public test-only bufReaderTest executable over a deterministic
# in-process fake. It reaches no network, language model or live clock. Its exit statuses classify a run:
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

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/buf-reader.sh <BR1|BR2|BR3>"
scenario="$1"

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

case "$scenario" in
BR1) br1 ;;
BR2) br2 ;;
BR3) br3 ;;
*) setup_error "unknown scenario '$scenario'" "known: BR1 BR2 BR3" ;;
esac

note "buf-reader: $scenario passed"
exit 0

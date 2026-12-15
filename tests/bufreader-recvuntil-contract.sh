#!/usr/bin/env bash
# Delimiter-delimited buffered-reader contract checks: see tests/bufreader-recvuntil-contract.md.
#
#   nix develop -c lake build bufReaderTest
#   nix develop -c bash tests/bufreader-recvuntil-contract.sh RU1
#   nix develop -c bash tests/bufreader-recvuntil-contract.sh RU2
#   nix develop -c bash tests/bufreader-recvuntil-contract.sh RU3
#   nix develop -c bash tests/bufreader-recvuntil-contract.sh RU4
#   nix develop -c bash tests/bufreader-recvuntil-contract.sh RU5
#   nix develop -c bash tests/bufreader-recvuntil-contract.sh RU6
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
  printf 'recv-until-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <scenario> <detail>...
  printf 'recv-until-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <scenario> <detail>...
  printf 'recv-until-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || setup_error "cannot enter the repository root: $repo_root"

[ "$#" -ge 1 ] ||
  setup_error "expected at least one scenario id" \
    "usage: nix develop -c bash tests/bufreader-recvuntil-contract.sh <RU1|RU2|RU3|RU4|RU5|RU6> [<id>...]"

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

# escaped_byte_len <escaped> — the byte length represented by a field rendered with \n, \r, \\ and \xNN
# escapes. A malformed escape rendering fails so a size is never compared against a misread field.
escaped_byte_len() {
  local s="$1" n=0 i=0 len c next two
  len="${#s}"
  while [ "$i" -lt "$len" ]; do
    c="${s:i:1}"
    if [ "$c" = "\\" ]; then
      next="${s:i+1:1}"
      case "$next" in
      n | r | "\\") i=$((i + 2)) ;;
      x)
        two="${s:i+2:2}"
        case "$two" in
        [0-9A-Fa-f][0-9A-Fa-f]) i=$((i + 4)) ;;
        *) return 1 ;;
        esac
        ;;
      *) return 1 ;;
      esac
    else
      i=$((i + 1))
    fi
    n=$((n + 1))
  done
  printf '%s' "$n"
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

ru1() {
  local out rc rec source delimiter outcome read read_size under_reads under_short
  local tok key value index pos delivery joined expected_count
  local -a delivery_values=()
  out="$(bounded "$EXE" until-straddle 2>"$tmp/ru1.err")"
  rc=$?
  subject_status RU1 "$rc" "$out" "$tmp/ru1.err"
  rec="$(record_of "$out" 'bufReaderTest|until-straddle|')" ||
    setup_error "RU1: stdout did not carry exactly one bufReaderTest|until-straddle| record" "stdout: [$out]"
  assign_field source source "$rec" "RU1 record"
  assign_field delimiter delimiter "$rec" "RU1 record"
  assign_field outcome outcome "$rec" "RU1 record"
  assign_field read read "$rec" "RU1 record"
  assign_field read_size readSize "$rec" "RU1 record"
  assign_field under_reads underlyingReads "$rec" "RU1 record"
  assign_field under_short underlyingShort "$rec" "RU1 record"
  [ "$source" = "abcde" ] ||
    then_failed "RU1: source=[$source] is not the scripted source abcde (record: $rec)"
  [ "$delimiter" = "cde" ] ||
    then_failed "RU1: delimiter=[$delimiter] is not the scripted delimiter cde (record: $rec)"
  [ "$outcome" = "found" ] ||
    then_failed "RU1: outcome=[$outcome] is not found (record: $rec)"
  [ "$read" = "$source" ] ||
    then_failed "RU1: read=[$read] is not the whole parsed source [$source] (record: $rec)"
  case "$read" in
  *"$delimiter") : ;;
  *) then_failed "RU1: read=[$read] does not end with the delimiter [$delimiter] (record: $rec)" ;;
  esac
  require_nat "$read_size" "RU1 readSize"
  [ "$read_size" = "${#read}" ] ||
    then_failed "RU1: readSize=[$read_size] disagrees with the returned bytes [$read] (record: $rec)"
  [ "$read_size" = "5" ] ||
    then_failed "RU1: readSize=[$read_size] is not 5 (record: $rec)"
  require_nat "$under_reads" "RU1 underlyingReads"
  [ "$under_reads" -ge 2 ] ||
    then_failed "RU1: underlyingReads=[$under_reads] so the delimiter did not straddle underlying reads (record: $rec)"
  [ "$under_short" = "yes" ] ||
    then_failed "RU1: underlyingShort=[$under_short] so the source was not delivered through short reads (record: $rec)"

  while IFS= read -r tok; do
    case "$tok" in
    delivery*=*)
      key="${tok%%=*}"
      value="${tok#*=}"
      index="${key#delivery}"
      require_nat "$index" "RU1 $key index"
      [ "$index" -ge 1 ] ||
        setup_error "RU1 record has a nonpositive delivery index: [$key]" "record: [$rec]"
      [ -n "$value" ] ||
        setup_error "RU1 record has an empty $key field" "record: [$rec]"
      pos=$(( ${#delivery_values[@]} + 1 ))
      [ "$index" = "$pos" ] ||
        setup_error "RU1 delivery fields are not numbered contiguously from 1: found $key at position $pos" "record: [$rec]"
      delivery_values+=("$value")
      ;;
    esac
  done < <(tokens "$rec")
  joined=""
  for value in "${delivery_values[@]}"; do
    case "$value" in
    *"$delimiter"*)
      then_failed "RU1: delivery [$value] contains the whole delimiter [$delimiter] in one underlying read (record: $rec)"
      ;;
    esac
    joined="$joined$value"
  done
  expected_count="${#delivery_values[@]}"
  [ "$expected_count" -gt 0 ] ||
    setup_error "RU1 record carries no delivery fields" "record: [$rec]"
  [ "$joined" = "$source" ] ||
    then_failed "RU1: deliveries [$joined] do not concatenate to the parsed source [$source] (record: $rec)"
  note "RU1|ok|$rec"
}

ru2() {
  local out rc rec source delimiter max_len1 first_outcome under_first max_len2
  local second_outcome second_read second_read_size under_second
  out="$(bounded "$EXE" until-cap 2>"$tmp/ru2.err")"
  rc=$?
  subject_status RU2 "$rc" "$out" "$tmp/ru2.err"
  rec="$(record_of "$out" 'bufReaderTest|until-cap|')" ||
    setup_error "RU2: stdout did not carry exactly one bufReaderTest|until-cap| record" "stdout: [$out]"
  assign_field source source "$rec" "RU2 record"
  assign_field delimiter delimiter "$rec" "RU2 record"
  assign_field max_len1 maxLen1 "$rec" "RU2 record"
  assign_field first_outcome firstOutcome "$rec" "RU2 record"
  assign_field under_first underlyingAfterFirst "$rec" "RU2 record"
  assign_field max_len2 maxLen2 "$rec" "RU2 record"
  assign_field second_outcome secondOutcome "$rec" "RU2 record"
  assign_field second_read secondRead "$rec" "RU2 record"
  assign_field second_read_size secondReadSize "$rec" "RU2 record"
  assign_field under_second underlyingAfterSecond "$rec" "RU2 record"
  [ "$source" = "abcde" ] ||
    then_failed "RU2: source=[$source] is not the scripted source abcde (record: $rec)"
  [ "$delimiter" = "de" ] ||
    then_failed "RU2: delimiter=[$delimiter] is not the scripted delimiter de (record: $rec)"
  require_nat "$max_len1" "RU2 maxLen1"
  [ "$max_len1" = "3" ] ||
    then_failed "RU2: maxLen1=[$max_len1] is not the caller's first cap 3 (record: $rec)"
  [ "$first_outcome" = "capped" ] ||
    then_failed "RU2: firstOutcome=[$first_outcome] is not the typed capped outcome (record: $rec)"
  require_nat "$under_first" "RU2 underlyingAfterFirst"
  [ "$under_first" -ge 1 ] ||
    then_failed "RU2: underlyingAfterFirst=[$under_first] so the capped scan never reached the carrier (record: $rec)"
  require_nat "$max_len2" "RU2 maxLen2"
  [ "$max_len2" = "10" ] ||
    then_failed "RU2: maxLen2=[$max_len2] is not the caller's retry cap 10 (record: $rec)"
  [ "$second_outcome" = "found" ] ||
    then_failed "RU2: secondOutcome=[$second_outcome] is not found on the bigger-cap retry (record: $rec)"
  [ "$second_read" = "$source" ] ||
    then_failed "RU2: secondRead=[$second_read] is not the full parsed source [$source] from the original start (record: $rec)"
  case "$second_read" in
  *"$delimiter") : ;;
  *) then_failed "RU2: secondRead=[$second_read] does not end with the delimiter [$delimiter] (record: $rec)" ;;
  esac
  require_nat "$second_read_size" "RU2 secondReadSize"
  [ "$second_read_size" = "${#second_read}" ] ||
    then_failed "RU2: secondReadSize=[$second_read_size] disagrees with the returned bytes [$second_read] (record: $rec)"
  [ "$second_read_size" = "5" ] ||
    then_failed "RU2: secondReadSize=[$second_read_size] is not 5 (record: $rec)"
  require_nat "$under_second" "RU2 underlyingAfterSecond"
  [ "$under_second" = "$under_first" ] ||
    then_failed "RU2: underlyingAfterSecond=[$under_second] differs from underlyingAfterFirst=[$under_first], so the retry re-read the carrier instead of using the restored bytes (record: $rec)"
  note "RU2|ok|$rec"
}

ru3() {
  local out rc rec source delimiter outcome read read_size under_first
  local next_request next_read next_eof next_under under_next expected suffix
  out="$(bounded "$EXE" until-suffix 2>"$tmp/ru3.err")"
  rc=$?
  subject_status RU3 "$rc" "$out" "$tmp/ru3.err"
  rec="$(record_of "$out" 'bufReaderTest|until-suffix|')" ||
    setup_error "RU3: stdout did not carry exactly one bufReaderTest|until-suffix| record" "stdout: [$out]"
  assign_field source source "$rec" "RU3 record"
  assign_field delimiter delimiter "$rec" "RU3 record"
  assign_field outcome outcome "$rec" "RU3 record"
  assign_field read read "$rec" "RU3 record"
  assign_field read_size readSize "$rec" "RU3 record"
  assign_field under_first underlyingAfterFirst "$rec" "RU3 record"
  assign_field next_request nextRequest "$rec" "RU3 record"
  assign_field next_read nextRead "$rec" "RU3 record"
  assign_field next_eof nextEof "$rec" "RU3 record"
  assign_field next_under nextUnderlying "$rec" "RU3 record"
  assign_field under_next underlyingAfterNext "$rec" "RU3 record"
  [ "$source" = "abcXdef" ] ||
    then_failed "RU3: source=[$source] is not the scripted source abcXdef (record: $rec)"
  [ "$delimiter" = "X" ] ||
    then_failed "RU3: delimiter=[$delimiter] is not the scripted delimiter X (record: $rec)"
  [ "$outcome" = "found" ] ||
    then_failed "RU3: outcome=[$outcome] is not found (record: $rec)"
  expected="${source%%"$delimiter"*}$delimiter"
  [ "$read" = "$expected" ] ||
    then_failed "RU3: read=[$read] is not the parsed source prefix through the delimiter [$expected] (record: $rec)"
  case "$read" in
  *"$delimiter") : ;;
  *) then_failed "RU3: read=[$read] does not end with the delimiter [$delimiter] (record: $rec)" ;;
  esac
  require_nat "$read_size" "RU3 readSize"
  [ "$read_size" = "${#read}" ] ||
    then_failed "RU3: readSize=[$read_size] disagrees with the returned bytes [$read] (record: $rec)"
  [ "$read_size" = "4" ] ||
    then_failed "RU3: readSize=[$read_size] is not 4 (record: $rec)"
  require_nat "$under_first" "RU3 underlyingAfterFirst"
  [ "$under_first" -ge 1 ] ||
    then_failed "RU3: underlyingAfterFirst=[$under_first] so the delimiter read never reached the carrier (record: $rec)"
  require_nat "$next_request" "RU3 nextRequest"
  [ "$next_request" = "3" ] ||
    then_failed "RU3: nextRequest=[$next_request] is not the caller's three-byte follow-up request (record: $rec)"
  suffix="${source#*"$delimiter"}"
  [ "$next_read" = "$suffix" ] ||
    then_failed "RU3: nextRead=[$next_read] is not the source suffix [$suffix] after the delimiter (record: $rec)"
  [ "$next_eof" = "no" ] ||
    then_failed "RU3: nextEof=[$next_eof] while the retained suffix bytes were returned (record: $rec)"
  require_nat "$next_under" "RU3 nextUnderlying"
  [ "$next_under" = "0" ] ||
    then_failed "RU3: nextUnderlying=[$next_under] so the follow-up read reached the carrier instead of the retained suffix (record: $rec)"
  require_nat "$under_next" "RU3 underlyingAfterNext"
  [ "$under_next" = "$under_first" ] ||
    then_failed "RU3: underlyingAfterNext=[$under_next] differs from underlyingAfterFirst=[$under_first], so the suffix was re-fetched (record: $rec)"
  note "RU3|ok|$rec"
}

ru4() {
  local out rc rec source max_len
  local line1_outcome line1_read line1_read_size line1_under
  local next_request next_read next_eof next_under
  local line2_outcome line2_read line2_read_size line2_under
  local line3_outcome line3_read line3_read_size line3_under
  local crlf lf expected1 rest expected_next after_next expected2 tail bytes
  out="$(bounded "$EXE" readline-strip 2>"$tmp/ru4.err")"
  rc=$?
  subject_status RU4 "$rc" "$out" "$tmp/ru4.err"
  rec="$(record_of "$out" 'bufReaderTest|readline-strip|')" ||
    setup_error "RU4: stdout did not carry exactly one bufReaderTest|readline-strip| record" "stdout: [$out]"
  assign_field source source "$rec" "RU4 record"
  assign_field max_len maxLen "$rec" "RU4 record"
  assign_field line1_outcome line1Outcome "$rec" "RU4 record"
  assign_field line1_read line1Read "$rec" "RU4 record"
  assign_field line1_read_size line1ReadSize "$rec" "RU4 record"
  assign_field line1_under line1Underlying "$rec" "RU4 record"
  assign_field next_request nextRequest "$rec" "RU4 record"
  assign_field next_read nextRead "$rec" "RU4 record"
  assign_field next_eof nextEof "$rec" "RU4 record"
  assign_field next_under nextUnderlying "$rec" "RU4 record"
  assign_field line2_outcome line2Outcome "$rec" "RU4 record"
  assign_field line2_read line2Read "$rec" "RU4 record"
  assign_field line2_read_size line2ReadSize "$rec" "RU4 record"
  assign_field line2_under line2Underlying "$rec" "RU4 record"
  assign_field line3_outcome line3Outcome "$rec" "RU4 record"
  assign_field line3_read line3Read "$rec" "RU4 record"
  assign_field line3_read_size line3ReadSize "$rec" "RU4 record"
  assign_field line3_under line3Underlying "$rec" "RU4 record"
  [ "$source" = 'alpha\r\nXYZbe\rta\nlast\r' ] ||
    then_failed "RU4: source=[$source] is not the scripted escaped source alpha\\r\\nXYZbe\\rta\\nlast\\r (record: $rec)"
  require_nat "$max_len" "RU4 maxLen"
  [ "$max_len" = "32" ] ||
    then_failed "RU4: maxLen=[$max_len] is not the caller's 32-byte line cap (record: $rec)"
  crlf='\r\n'
  lf='\n'
  expected1="${source%%"$crlf"*}"
  rest="${source#*"$crlf"}"
  [ "$line1_outcome" = "found" ] ||
    then_failed "RU4: line1Outcome=[$line1_outcome] is not found (record: $rec)"
  [ "$line1_read" = "$expected1" ] ||
    then_failed "RU4: line1Read=[$line1_read] is not the source prefix before the first \\r\\n [$expected1] (record: $rec)"
  require_nat "$line1_read_size" "RU4 line1ReadSize"
  bytes="$(escaped_byte_len "$line1_read")" ||
    setup_error "RU4: line1Read is not a valid escaped rendering: [$line1_read]"
  [ "$line1_read_size" = "$bytes" ] ||
    then_failed "RU4: line1ReadSize=[$line1_read_size] disagrees with the returned bytes [$line1_read] (record: $rec)"
  [ "$line1_read_size" = "5" ] ||
    then_failed "RU4: line1ReadSize=[$line1_read_size] is not 5 (record: $rec)"
  require_nat "$line1_under" "RU4 line1Underlying"
  [ "$line1_under" -ge 1 ] ||
    then_failed "RU4: line1Underlying=[$line1_under] so the first line read never reached the carrier (record: $rec)"
  require_nat "$next_request" "RU4 nextRequest"
  [ "$next_request" = "3" ] ||
    then_failed "RU4: nextRequest=[$next_request] is not the caller's three-byte follow-up request (record: $rec)"
  expected_next="${rest:0:$next_request}"
  [ "$next_read" = "$expected_next" ] ||
    then_failed "RU4: nextRead=[$next_read] is not the source bytes [$expected_next] following the first \\r\\n (record: $rec)"
  [ "$next_eof" = "no" ] ||
    then_failed "RU4: nextEof=[$next_eof] while retained suffix bytes were returned (record: $rec)"
  require_nat "$next_under" "RU4 nextUnderlying"
  [ "$next_under" = "0" ] ||
    then_failed "RU4: nextUnderlying=[$next_under] so the follow-up read reached the carrier instead of the retained suffix (record: $rec)"
  after_next="${rest:$next_request}"
  expected2="${after_next%%"$lf"*}"
  tail="${after_next#*"$lf"}"
  [ "$line2_outcome" = "found" ] ||
    then_failed "RU4: line2Outcome=[$line2_outcome] is not found (record: $rec)"
  [ "$line2_read" = "$expected2" ] ||
    then_failed "RU4: line2Read=[$line2_read] is not the source span before the next \\n with the line break stripped [$expected2] (record: $rec)"
  require_nat "$line2_read_size" "RU4 line2ReadSize"
  bytes="$(escaped_byte_len "$line2_read")" ||
    setup_error "RU4: line2Read is not a valid escaped rendering: [$line2_read]"
  [ "$line2_read_size" = "$bytes" ] ||
    then_failed "RU4: line2ReadSize=[$line2_read_size] disagrees with the returned bytes [$line2_read] (record: $rec)"
  [ "$line2_read_size" = "5" ] ||
    then_failed "RU4: line2ReadSize=[$line2_read_size] is not 5 (record: $rec)"
  require_nat "$line2_under" "RU4 line2Underlying"
  [ "$line2_under" = "0" ] ||
    then_failed "RU4: line2Underlying=[$line2_under] so the second line read reached the carrier instead of the retained suffix (record: $rec)"
  [ "$line3_outcome" = "eof" ] ||
    then_failed "RU4: line3Outcome=[$line3_outcome] is not eof (record: $rec)"
  [ "$line3_read" = "$tail" ] ||
    then_failed "RU4: line3Read=[$line3_read] is not the source tail [$tail] as-is (record: $rec)"
  require_nat "$line3_read_size" "RU4 line3ReadSize"
  bytes="$(escaped_byte_len "$line3_read")" ||
    setup_error "RU4: line3Read is not a valid escaped rendering: [$line3_read]"
  [ "$line3_read_size" = "$bytes" ] ||
    then_failed "RU4: line3ReadSize=[$line3_read_size] disagrees with the returned bytes [$line3_read] (record: $rec)"
  [ "$line3_read_size" = "5" ] ||
    then_failed "RU4: line3ReadSize=[$line3_read_size] is not 5 (record: $rec)"
  require_nat "$line3_under" "RU4 line3Underlying"
  [ "$line3_under" -ge 1 ] ||
    then_failed "RU4: line3Underlying=[$line3_under] so the end-of-stream refill was not observed (record: $rec)"
  note "RU4|ok|$rec"
}

ru5() {
  local out rc rec source delimiter stop_id hooks_marker clock_now
  local first_outcome first_field_calls first_plain_reads
  local second_outcome second_read second_read_size second_field_calls second_plain_reads
  local expected
  local call1_hooks call1_clock call1_stop call1_res
  local call2_hooks call2_clock call2_stop call2_res
  out="$(bounded "$EXE" until-stop 2>"$tmp/ru5.err")"
  rc=$?
  subject_status RU5 "$rc" "$out" "$tmp/ru5.err"
  rec="$(record_of "$out" 'bufReaderTest|until-stop|')" ||
    setup_error "RU5: stdout did not carry exactly one bufReaderTest|until-stop| record" "stdout: [$out]"
  assign_field source source "$rec" "RU5 record"
  assign_field delimiter delimiter "$rec" "RU5 record"
  assign_field stop_id stopId "$rec" "RU5 record"
  assign_field hooks_marker hooksMarker "$rec" "RU5 record"
  assign_field clock_now clockNow "$rec" "RU5 record"
  assign_field first_outcome firstOutcome "$rec" "RU5 record"
  assign_field first_field_calls firstFieldCalls "$rec" "RU5 record"
  assign_field first_plain_reads firstPlainReads "$rec" "RU5 record"
  assign_field second_outcome secondOutcome "$rec" "RU5 record"
  assign_field second_read secondRead "$rec" "RU5 record"
  assign_field second_read_size secondReadSize "$rec" "RU5 record"
  assign_field second_field_calls secondFieldCalls "$rec" "RU5 record"
  assign_field second_plain_reads secondPlainReads "$rec" "RU5 record"
  assign_field call1_hooks call1Hooks "$rec" "RU5 record"
  assign_field call1_clock call1Clock "$rec" "RU5 record"
  assign_field call1_stop call1Stop "$rec" "RU5 record"
  assign_field call1_res call1StopResolved "$rec" "RU5 record"
  assign_field call2_hooks call2Hooks "$rec" "RU5 record"
  assign_field call2_clock call2Clock "$rec" "RU5 record"
  assign_field call2_stop call2Stop "$rec" "RU5 record"
  assign_field call2_res call2StopResolved "$rec" "RU5 record"
  [ "$source" = "abcdef" ] ||
    then_failed "RU5: source=[$source] is not the scripted source abcdef (record: $rec)"
  [ "$delimiter" = "de" ] ||
    then_failed "RU5: delimiter=[$delimiter] is not the scripted delimiter de (record: $rec)"
  [ "$first_outcome" = "stop" ] ||
    then_failed "RU5: firstOutcome=[$first_outcome] is not the outer stop outcome (record: $rec)"
  require_nat "$first_field_calls" "RU5 firstFieldCalls"
  require_nat "$first_plain_reads" "RU5 firstPlainReads"
  [ "$first_field_calls" = "2" ] ||
    then_failed "RU5: firstFieldCalls=[$first_field_calls] is not the two field calls the stop choreography stages (record: $rec)"
  [ "$first_plain_reads" = "0" ] ||
    then_failed "RU5: firstPlainReads=[$first_plain_reads] so the race was observed away from the field (record: $rec)"
  [ "$call1_res" = "no" ] ||
    then_failed "RU5: call1StopResolved=[$call1_res] while the first call was to deliver data (record: $rec)"
  [ "$call2_res" = "yes" ] ||
    then_failed "RU5: call2StopResolved=[$call2_res] while the second call was to observe the resolved stop (record: $rec)"
  [ "$hooks_marker" = "4242" ] ||
    then_failed "RU5: hooksMarker=[$hooks_marker] is not the supplied marker 4242 (record: $rec)"
  [ "$clock_now" = "4241" ] ||
    then_failed "RU5: clockNow=[$clock_now] is not the supplied clock marker 4241 (record: $rec)"
  [ "$call1_hooks" = "$hooks_marker" ] && [ "$call2_hooks" = "$hooks_marker" ] ||
    then_failed "RU5: calls did not both receive the caller's hooks marker [call1=$call1_hooks call2=$call2_hooks marker=$hooks_marker] (record: $rec)"
  [ "$call1_clock" = "$clock_now" ] && [ "$call2_clock" = "$clock_now" ] ||
    then_failed "RU5: calls did not both receive the caller's clock marker [call1=$call1_clock call2=$call2_clock clock=$clock_now] (record: $rec)"
  [ "$call1_stop" = "$stop_id" ] && [ "$call2_stop" = "$stop_id" ] ||
    then_failed "RU5: calls did not both receive the caller's stop id [call1=$call1_stop call2=$call2_stop stopId=$stop_id] (record: $rec)"
  [ "$second_outcome" = "found" ] ||
    then_failed "RU5: secondOutcome=[$second_outcome] is not found on the plain continuation (record: $rec)"
  expected="${source%%"$delimiter"*}$delimiter"
  [ "$second_read" = "$expected" ] ||
    then_failed "RU5: secondRead=[$second_read] is not the source prefix through the delimiter [$expected], so the restored span was lost or reordered (record: $rec)"
  case "$second_read" in
  *"$delimiter") : ;;
  *) then_failed "RU5: secondRead=[$second_read] does not end with the delimiter [$delimiter] (record: $rec)" ;;
  esac
  require_nat "$second_read_size" "RU5 secondReadSize"
  [ "$second_read_size" = "${#second_read}" ] ||
    then_failed "RU5: secondReadSize=[$second_read_size] disagrees with the returned bytes [$second_read] (record: $rec)"
  [ "$second_read_size" = "5" ] ||
    then_failed "RU5: secondReadSize=[$second_read_size] is not 5 (record: $rec)"
  require_nat "$second_field_calls" "RU5 secondFieldCalls"
  require_nat "$second_plain_reads" "RU5 secondPlainReads"
  [ "$second_field_calls" = "$first_field_calls" ] ||
    then_failed "RU5: secondFieldCalls=[$second_field_calls] differs from firstFieldCalls=[$first_field_calls], so the continuation consulted the field (record: $rec)"
  [ "$second_plain_reads" -ge 1 ] ||
    then_failed "RU5: secondPlainReads=[$second_plain_reads] so the continuation did not use the plain-read path (record: $rec)"
  note "RU5|ok|$rec"
}

ru6() {
  local out rc rec rec_until rec_none
  local recv_until_field delimiter1 max_len1 first_outcome first_read first_read_size
  local first_suffix first_suffix_size first_chunk delimiter2 max_len2 second_outcome
  local second_read second_read_size second_suffix_size second_chunk
  local delimiter3 max_len3 third_outcome third_read_size third_suffix third_suffix_size third_chunk
  local delimiter4 max_len4 fourth_outcome fourth_read fourth_read_size fourth_suffix_size fourth_chunk
  local stop_id hooks_marker clock_now field_calls
  local call1_hooks call1_clock call1_stop call1_res call1_deadline
  local call2_hooks call2_clock call2_stop call2_res call2_deadline
  local call3_hooks call3_clock call3_stop call3_res call3_deadline
  local call4_hooks call4_clock call4_stop call4_res call4_deadline
  local field_route under_reads none_field_calls none_chunk none_stop_id none_hooks none_clock none_deadline

  # field-until: the wired dictionary's recvUntil? passes four legs through with carrier-side retention.
  out="$(bounded "$EXE" field-until 2>"$tmp/ru6-field-until.err")"
  rc=$?
  subject_status RU6 "$rc" "$out" "$tmp/ru6-field-until.err"
  rec_until="$(record_of "$out" 'bufReaderTest|field-until|')" ||
    setup_error "RU6: stdout did not carry exactly one bufReaderTest|field-until| record" "stdout: [$out]"
  rec="$rec_until"
  assign_field recv_until_field recvUntilField "$rec" "RU6 field-until record"
  assign_field delimiter1 delimiter1 "$rec" "RU6 field-until record"
  assign_field max_len1 maxLen1 "$rec" "RU6 field-until record"
  assign_field first_outcome firstOutcome "$rec" "RU6 field-until record"
  assign_field first_read firstRead "$rec" "RU6 field-until record"
  assign_field first_read_size firstReadSize "$rec" "RU6 field-until record"
  assign_field first_suffix firstSuffix "$rec" "RU6 field-until record"
  assign_field first_suffix_size firstSuffixSize "$rec" "RU6 field-until record"
  assign_field first_chunk firstChunkDeliveries "$rec" "RU6 field-until record"
  assign_field delimiter2 delimiter2 "$rec" "RU6 field-until record"
  assign_field max_len2 maxLen2 "$rec" "RU6 field-until record"
  assign_field second_outcome secondOutcome "$rec" "RU6 field-until record"
  assign_field second_read secondRead "$rec" "RU6 field-until record"
  assign_field second_read_size secondReadSize "$rec" "RU6 field-until record"
  assign_field second_suffix_size secondSuffixSize "$rec" "RU6 field-until record"
  assign_field second_chunk secondChunkDeliveries "$rec" "RU6 field-until record"
  assign_field delimiter3 delimiter3 "$rec" "RU6 field-until record"
  assign_field max_len3 maxLen3 "$rec" "RU6 field-until record"
  assign_field third_outcome thirdOutcome "$rec" "RU6 field-until record"
  assign_field third_read_size thirdReadSize "$rec" "RU6 field-until record"
  assign_field third_suffix thirdSuffix "$rec" "RU6 field-until record"
  assign_field third_suffix_size thirdSuffixSize "$rec" "RU6 field-until record"
  assign_field third_chunk thirdChunkDeliveries "$rec" "RU6 field-until record"
  assign_field delimiter4 delimiter4 "$rec" "RU6 field-until record"
  assign_field max_len4 maxLen4 "$rec" "RU6 field-until record"
  assign_field fourth_outcome fourthOutcome "$rec" "RU6 field-until record"
  assign_field fourth_read fourthRead "$rec" "RU6 field-until record"
  assign_field fourth_read_size fourthReadSize "$rec" "RU6 field-until record"
  assign_field fourth_suffix_size fourthSuffixSize "$rec" "RU6 field-until record"
  assign_field fourth_chunk fourthChunkDeliveries "$rec" "RU6 field-until record"
  assign_field stop_id stopId "$rec" "RU6 field-until record"
  assign_field hooks_marker hooksMarker "$rec" "RU6 field-until record"
  assign_field clock_now clockNow "$rec" "RU6 field-until record"
  assign_field field_calls fieldCalls "$rec" "RU6 field-until record"
  assign_field call1_hooks call1Hooks "$rec" "RU6 field-until record"
  assign_field call1_clock call1Clock "$rec" "RU6 field-until record"
  assign_field call1_stop call1Stop "$rec" "RU6 field-until record"
  assign_field call1_res call1StopResolved "$rec" "RU6 field-until record"
  assign_field call1_deadline call1Deadline "$rec" "RU6 field-until record"
  assign_field call2_hooks call2Hooks "$rec" "RU6 field-until record"
  assign_field call2_clock call2Clock "$rec" "RU6 field-until record"
  assign_field call2_stop call2Stop "$rec" "RU6 field-until record"
  assign_field call2_res call2StopResolved "$rec" "RU6 field-until record"
  assign_field call2_deadline call2Deadline "$rec" "RU6 field-until record"
  assign_field call3_hooks call3Hooks "$rec" "RU6 field-until record"
  assign_field call3_clock call3Clock "$rec" "RU6 field-until record"
  assign_field call3_stop call3Stop "$rec" "RU6 field-until record"
  assign_field call3_res call3StopResolved "$rec" "RU6 field-until record"
  assign_field call3_deadline call3Deadline "$rec" "RU6 field-until record"
  assign_field call4_hooks call4Hooks "$rec" "RU6 field-until record"
  assign_field call4_clock call4Clock "$rec" "RU6 field-until record"
  assign_field call4_stop call4Stop "$rec" "RU6 field-until record"
  assign_field call4_res call4StopResolved "$rec" "RU6 field-until record"
  assign_field call4_deadline call4Deadline "$rec" "RU6 field-until record"
  [ "$recv_until_field" = "some" ] ||
    then_failed "RU6 field-until: recvUntilField=[$recv_until_field] is not some on the wired dictionary (record: $rec)"
  [ "$delimiter1" = "X" ] ||
    then_failed "RU6 field-until: delimiter1=[$delimiter1] is not X (record: $rec)"
  require_nat "$max_len1" "RU6 field-until maxLen1"
  [ "$max_len1" = "10" ] ||
    then_failed "RU6 field-until: maxLen1=[$max_len1] is not 10 (record: $rec)"
  [ "$first_outcome" = "found" ] ||
    then_failed "RU6 field-until: firstOutcome=[$first_outcome] is not found (record: $rec)"
  [ "$first_read" = "abcX" ] ||
    then_failed "RU6 field-until: firstRead=[$first_read] is not abcX (record: $rec)"
  require_nat "$first_read_size" "RU6 field-until firstReadSize"
  [ "$first_read_size" = "${#first_read}" ] ||
    then_failed "RU6 field-until: firstReadSize=[$first_read_size] disagrees with firstRead [$first_read] (record: $rec)"
  [ "$first_read_size" = "4" ] ||
    then_failed "RU6 field-until: firstReadSize=[$first_read_size] is not 4 (record: $rec)"
  [ "$first_suffix" = "def" ] ||
    then_failed "RU6 field-until: firstSuffix=[$first_suffix] is not the carrier-retained suffix def (record: $rec)"
  require_nat "$first_suffix_size" "RU6 field-until firstSuffixSize"
  [ "$first_suffix_size" = "3" ] ||
    then_failed "RU6 field-until: firstSuffixSize=[$first_suffix_size] is not 3 (record: $rec)"
  require_nat "$first_chunk" "RU6 field-until firstChunkDeliveries"
  [ "$first_chunk" = "1" ] ||
    then_failed "RU6 field-until: firstChunkDeliveries=[$first_chunk] is not 1 (record: $rec)"
  [ "$delimiter2" = "f" ] ||
    then_failed "RU6 field-until: delimiter2=[$delimiter2] is not f (record: $rec)"
  require_nat "$max_len2" "RU6 field-until maxLen2"
  [ "$max_len2" = "10" ] ||
    then_failed "RU6 field-until: maxLen2=[$max_len2] is not 10 (record: $rec)"
  [ "$second_outcome" = "found" ] ||
    then_failed "RU6 field-until: secondOutcome=[$second_outcome] is not found (record: $rec)"
  [ "$second_read" = "def" ] ||
    then_failed "RU6 field-until: secondRead=[$second_read] is not the retained suffix def (record: $rec)"
  require_nat "$second_read_size" "RU6 field-until secondReadSize"
  [ "$second_read_size" = "3" ] ||
    then_failed "RU6 field-until: secondReadSize=[$second_read_size] is not 3 (record: $rec)"
  require_nat "$second_suffix_size" "RU6 field-until secondSuffixSize"
  [ "$second_suffix_size" = "0" ] ||
    then_failed "RU6 field-until: secondSuffixSize=[$second_suffix_size] is not 0 (record: $rec)"
  require_nat "$second_chunk" "RU6 field-until secondChunkDeliveries"
  [ "$second_chunk" = "0" ] ||
    then_failed "RU6 field-until: secondChunkDeliveries=[$second_chunk] so the second leg did not use the carrier-side suffix (record: $rec)"
  [ "$delimiter3" = "Z" ] ||
    then_failed "RU6 field-until: delimiter3=[$delimiter3] is not Z (record: $rec)"
  require_nat "$max_len3" "RU6 field-until maxLen3"
  [ "$max_len3" = "3" ] ||
    then_failed "RU6 field-until: maxLen3=[$max_len3] is not 3 (record: $rec)"
  [ "$third_outcome" = "capped" ] ||
    then_failed "RU6 field-until: thirdOutcome=[$third_outcome] is not the typed capped outcome (record: $rec)"
  require_nat "$third_read_size" "RU6 field-until thirdReadSize"
  [ "$third_read_size" = "0" ] ||
    then_failed "RU6 field-until: thirdReadSize=[$third_read_size] is not 0 (record: $rec)"
  [ "$third_suffix" = "ghij" ] ||
    then_failed "RU6 field-until: thirdSuffix=[$third_suffix] is not the restored suffix ghij (record: $rec)"
  require_nat "$third_suffix_size" "RU6 field-until thirdSuffixSize"
  [ "$third_suffix_size" = "4" ] ||
    then_failed "RU6 field-until: thirdSuffixSize=[$third_suffix_size] is not 4 (record: $rec)"
  require_nat "$third_chunk" "RU6 field-until thirdChunkDeliveries"
  [ "$third_chunk" = "1" ] ||
    then_failed "RU6 field-until: thirdChunkDeliveries=[$third_chunk] is not 1 (record: $rec)"
  [ "$delimiter4" = "Z" ] ||
    then_failed "RU6 field-until: delimiter4=[$delimiter4] is not Z (record: $rec)"
  require_nat "$max_len4" "RU6 field-until maxLen4"
  [ "$max_len4" = "20" ] ||
    then_failed "RU6 field-until: maxLen4=[$max_len4] is not 20 (record: $rec)"
  [ "$fourth_outcome" = "eof" ] ||
    then_failed "RU6 field-until: fourthOutcome=[$fourth_outcome] is not eof (record: $rec)"
  [ "$fourth_read" = "ghijklmn" ] ||
    then_failed "RU6 field-until: fourthRead=[$fourth_read] is not the restored-plus-refilled span ghijklmn (record: $rec)"
  require_nat "$fourth_read_size" "RU6 field-until fourthReadSize"
  [ "$fourth_read_size" = "${#fourth_read}" ] ||
    then_failed "RU6 field-until: fourthReadSize=[$fourth_read_size] disagrees with fourthRead [$fourth_read] (record: $rec)"
  [ "$fourth_read_size" = "8" ] ||
    then_failed "RU6 field-until: fourthReadSize=[$fourth_read_size] is not 8 (record: $rec)"
  require_nat "$fourth_suffix_size" "RU6 field-until fourthSuffixSize"
  [ "$fourth_suffix_size" = "0" ] ||
    then_failed "RU6 field-until: fourthSuffixSize=[$fourth_suffix_size] is not 0 (record: $rec)"
  require_nat "$fourth_chunk" "RU6 field-until fourthChunkDeliveries"
  [ "$fourth_chunk" = "1" ] ||
    then_failed "RU6 field-until: fourthChunkDeliveries=[$fourth_chunk] is not 1 (record: $rec)"
  require_nat "$field_calls" "RU6 field-until fieldCalls"
  [ "$field_calls" = "4" ] ||
    then_failed "RU6 field-until: fieldCalls=[$field_calls] is not 4 (record: $rec)"
  require_nat "$stop_id" "RU6 field-until stopId"
  [ "$hooks_marker" = "4242" ] ||
    then_failed "RU6 field-until: hooksMarker=[$hooks_marker] is not 4242 (record: $rec)"
  [ "$clock_now" = "4241" ] ||
    then_failed "RU6 field-until: clockNow=[$clock_now] is not 4241 (record: $rec)"
  [ "$call1_hooks" = "4242" ] && [ "$call1_clock" = "4241" ] &&
    [ "$call1_stop" = "$stop_id" ] && [ "$call1_res" = "no" ] && [ "$call1_deadline" = "1000" ] ||
    then_failed "RU6 field-until: call1 did not receive the caller's context [hooks=$call1_hooks clock=$call1_clock stop=$call1_stop resolved=$call1_res deadline=$call1_deadline] (record: $rec)"
  [ "$call2_hooks" = "4242" ] && [ "$call2_clock" = "4241" ] &&
    [ "$call2_stop" = "$stop_id" ] && [ "$call2_res" = "no" ] && [ "$call2_deadline" = "2000" ] ||
    then_failed "RU6 field-until: call2 did not receive the caller's context [hooks=$call2_hooks clock=$call2_clock stop=$call2_stop resolved=$call2_res deadline=$call2_deadline] (record: $rec)"
  [ "$call3_hooks" = "4242" ] && [ "$call3_clock" = "4241" ] &&
    [ "$call3_stop" = "$stop_id" ] && [ "$call3_res" = "no" ] && [ "$call3_deadline" = "3000" ] ||
    then_failed "RU6 field-until: call3 did not receive the caller's context [hooks=$call3_hooks clock=$call3_clock stop=$call3_stop resolved=$call3_res deadline=$call3_deadline] (record: $rec)"
  [ "$call4_hooks" = "4242" ] && [ "$call4_clock" = "4241" ] &&
    [ "$call4_stop" = "$stop_id" ] && [ "$call4_res" = "no" ] && [ "$call4_deadline" = "4000" ] ||
    then_failed "RU6 field-until: call4 did not receive the caller's context [hooks=$call4_hooks clock=$call4_clock stop=$call4_stop resolved=$call4_res deadline=$call4_deadline] (record: $rec)"

  # field-none: the stub dictionary's none is an honest refusal that consumes nothing.
  out="$(bounded "$EXE" field-none 2>"$tmp/ru6-field-none.err")"
  rc=$?
  subject_status RU6 "$rc" "$out" "$tmp/ru6-field-none.err"
  rec_none="$(record_of "$out" 'bufReaderTest|field-none|')" ||
    setup_error "RU6: stdout did not carry exactly one bufReaderTest|field-none| record" "stdout: [$out]"
  rec="$rec_none"
  assign_field recv_until_field recvUntilField "$rec" "RU6 field-none record"
  assign_field field_route fieldRoute "$rec" "RU6 field-none record"
  assign_field none_stop_id stopId "$rec" "RU6 field-none record"
  assign_field none_hooks hooksMarker "$rec" "RU6 field-none record"
  assign_field none_clock clockNow "$rec" "RU6 field-none record"
  assign_field none_deadline deadline "$rec" "RU6 field-none record"
  assign_field under_reads underlyingReads "$rec" "RU6 field-none record"
  assign_field none_field_calls fieldCalls "$rec" "RU6 field-none record"
  assign_field none_chunk chunkDeliveries "$rec" "RU6 field-none record"
  [ "$recv_until_field" = "none" ] ||
    then_failed "RU6 field-none: recvUntilField=[$recv_until_field] is not none on the stub dictionary (record: $rec)"
  [ "$field_route" = "refused" ] ||
    then_failed "RU6 field-none: fieldRoute=[$field_route] is not the honest none refusal (record: $rec)"
  require_nat "$none_stop_id" "RU6 field-none stopId"
  [ "$none_hooks" = "4242" ] ||
    then_failed "RU6 field-none: hooksMarker=[$none_hooks] is not 4242 (record: $rec)"
  [ "$none_clock" = "4241" ] ||
    then_failed "RU6 field-none: clockNow=[$none_clock] is not 4241 (record: $rec)"
  [ "$none_deadline" = "1000" ] ||
    then_failed "RU6 field-none: deadline=[$none_deadline] is not 1000 (record: $rec)"
  require_nat "$under_reads" "RU6 field-none underlyingReads"
  [ "$under_reads" = "0" ] ||
    then_failed "RU6 field-none: underlyingReads=[$under_reads] so the refusal consumed a plain read (record: $rec)"
  require_nat "$none_field_calls" "RU6 field-none fieldCalls"
  [ "$none_field_calls" = "0" ] ||
    then_failed "RU6 field-none: fieldCalls=[$none_field_calls] so the refusal made a field call (record: $rec)"
  require_nat "$none_chunk" "RU6 field-none chunkDeliveries"
  [ "$none_chunk" = "0" ] ||
    then_failed "RU6 field-none: chunkDeliveries=[$none_chunk] so the refusal consumed a chunk (record: $rec)"
  # Affirmative control: the same record-boundary field match is some in field-until and none here, in one run.
  note "RU6|ok|$rec_until"
  note "RU6|ok|$rec_none"
}

for scenario in "$@"; do
  case "$scenario" in
  RU1) ru1 ;;
  RU2) ru2 ;;
  RU3) ru3 ;;
  RU4) ru4 ;;
  RU5) ru5 ;;
  RU6) ru6 ;;
  *) setup_error "unknown scenario '$scenario'" "known: RU1 RU2 RU3 RU4 RU5 RU6" ;;
  esac
  note "recv-until-contract: $scenario passed"
done
exit 0

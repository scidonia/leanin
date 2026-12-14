#!/usr/bin/env bash
# Capability contract checks: see tests/capability.md.
#
#   nix develop -c bash tests/capability.sh CAP1
#   nix develop -c bash tests/capability.sh CAP2
#
# Build the executable first: nix develop -c lake build capabilityTest
#
# The fixture is local only. CAP1 binds and reaches an ephemeral IPv4 loopback endpoint inside the executable
# and exchanges a fixed byte payload; CAP2 runs an in-process fake with no socket. No assertion reads a live
# clock. The exit status classifies a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (a missing, repeated, malformed or empty record or field)
#   2   setup only (a missing executable, or no scenario id or an unknown one)
#   124 the subject outlived the bounded invocation (subject watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'capability: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/capabilityTest"

setup_error() {
  printf 'capability: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <scenario> <detail>...
  printf 'capability: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <scenario> <detail>...
  printf 'capability: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# subject_status <scenario> <rc> <stdout> <stderr file> — a zero subject exit proceeds to the scenario's own Then.
# A nonzero one is classified: 124 is the subject outliving the watchdog and 137 is a SIGKILL termination; both
# are reported distinctly and are neither a Then failure nor a setup failure. GNU timeout's own execution errors
# (125-127) are setup failures. Every other nonzero exit is the subject's observable outcome, so it fails the
# scenario's own Then.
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
    "usage: nix develop -c bash tests/capability.sh <CAP1|CAP2>"
scenario="$1"

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build capabilityTest"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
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

# parse_record <record> <prefix> <what> — fill FIELDS from the record's `key=value` segments after its two
# leading labels. A segment without `=`, an empty or malformed key, and a repeated key are all rejected, so a
# required value can never be read from a duplicate or a neighbouring field.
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

# --- scenarios -----------------------------------------------------------------------------------

# CAP1: the connector's written bytes are the accepted side's read bytes.
cap1() {
  local out rc rec bound port sent received payload match close expected port_number payload_len
  expected='capability'
  out="$(bounded "$EXE" listener-connector 2>"$tmp/cap1.err")"
  rc=$?
  subject_status CAP1 "$rc" "$out" "$tmp/cap1.err"
  rec="$(only_record "$out" "capabilityTest|listener-connector|" CAP1)"
  parse_record "$rec" "capabilityTest|listener-connector|" "the CAP1 record"
  bound_field bound bound "the CAP1 record"
  bound_field port port "the CAP1 record"
  bound_field sent sent "the CAP1 record"
  bound_field received received "the CAP1 record"
  bound_field payload payload "the CAP1 record"
  bound_field match match "the CAP1 record"
  bound_field close close "the CAP1 record"

  [ "$bound" = "v4" ] ||
    then_failed "CAP1: bound=[$bound] is not the IPv4 address the loopback listener bound (record: $rec)"
  case "$port" in
  '' | *[!0-9]*) then_failed "CAP1: port=[$port] is not a decimal port (record: $rec)" ;;
  esac
  # A decimal port has at most five digits; longer input must not reach the arithmetic.
  [ "${#port}" -le 5 ] ||
    then_failed "CAP1: port=[$port] is longer than a decimal port (record: $rec)"
  # 10# forces base ten so a leading zero is not read as octal.
  port_number=$((10#$port))
  [ "$port_number" -ge 1 ] && [ "$port_number" -le 65535 ] ||
    then_failed "CAP1: port=[$port] is outside 1-65535 (record: $rec)"

  # Byte-for-byte: the accepted side's read payload against the fixed source bytes, written as files so the
  # comparison cannot pass on a substring or a token.
  printf '%s' "$expected" >"$tmp/cap1.expected"
  printf '%s' "$payload" >"$tmp/cap1.payload"
  cmp -s "$tmp/cap1.expected" "$tmp/cap1.payload" ||
    then_failed "CAP1: payload=[$payload] is not the source bytes [$expected] (record: $rec)"
  payload_len="$(wc -c <"$tmp/cap1.expected")"
  payload_len="${payload_len//[[:space:]]/}"
  [ "$sent" = "$payload_len" ] ||
    then_failed "CAP1: sent=[$sent] is not the connector write's accepted count $payload_len (record: $rec)"
  [ "$received" = "$payload_len" ] ||
    then_failed "CAP1: received=[$received] is not the accepted side's read count $payload_len (record: $rec)"
  [ "$match" = "yes" ] ||
    then_failed "CAP1: match=[$match] does not report the payload as the connector's bytes (record: $rec)"
  [ "$close" = "ok" ] ||
    then_failed "CAP1: close=[$close] does not report a released listener (record: $rec)"
  note "CAP1|ok|$rec"
}

# CAP2: a fake assigned only ConnectedStream runs the four stream operations.
cap2() {
  local out rc rec data reads partial write writes shortw flush close after
  out="$(bounded "$EXE" stream-only 2>"$tmp/cap2.err")"
  rc=$?
  subject_status CAP2 "$rc" "$out" "$tmp/cap2.err"
  rec="$(only_record "$out" "capabilityTest|stream-only|" CAP2)"
  parse_record "$rec" "capabilityTest|stream-only|" "the CAP2 record"
  bound_field data read "the CAP2 record"
  bound_field reads reads "the CAP2 record"
  bound_field partial partial "the CAP2 record"
  bound_field write write "the CAP2 record"
  bound_field writes writes "the CAP2 record"
  bound_field shortw shortWrite "the CAP2 record"
  bound_field flush flush "the CAP2 record"
  bound_field close close "the CAP2 record"
  bound_field after readAfterClose "the CAP2 record"

  [ "$data" = "abcdefghijkl" ] ||
    then_failed "CAP2: read=[$data] is not the concatenation of the scripted chunks (record: $rec)"
  [ "$reads" = "3" ] ||
    then_failed "CAP2: reads=[$reads] is not the three capped reads 12 bytes need (record: $rec)"
  [ "$partial" = "yes" ] ||
    then_failed "CAP2: partial=[$partial] does not report the capped reads as short (record: $rec)"
  [ "$write" = "hello world" ] ||
    then_failed "CAP2: write=[$write] is not the accepted bytes hello world (record: $rec)"
  [ "$writes" = "3" ] ||
    then_failed "CAP2: writes=[$writes] is not the three capped writes 11 bytes need (record: $rec)"
  [ "$shortw" = "yes" ] ||
    then_failed "CAP2: shortWrite=[$shortw] does not report the capped writes as short (record: $rec)"
  [ "$flush" = "1" ] ||
    then_failed "CAP2: flush=[$flush] is not the single successful flush (record: $rec)"
  [ "$close" = "ok" ] ||
    then_failed "CAP2: close=[$close] is not the fake's successful close (record: $rec)"
  [ "$after" = "error" ] ||
    then_failed "CAP2: readAfterClose=[$after] is not the fake's refusal after close (record: $rec)"
  note "CAP2|ok|$rec"
}

case "$scenario" in
CAP1) cap1 ;;
CAP2) cap2 ;;
*) setup_error "unknown scenario '$scenario'" "known: CAP1 CAP2" ;;
esac

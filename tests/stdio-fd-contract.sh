#!/usr/bin/env bash
# Caller-owned stdio descriptor contract checks: see tests/stdio-fd-contract.md.
#
#   nix develop -c bash tests/stdio-fd-contract.sh SF1
#   nix develop -c bash tests/stdio-fd-contract.sh SF2
#   nix develop -c bash tests/stdio-fd-contract.sh SF3
#
# The fixture is local only: it drives the test-only `processTest` executable, which spawns children from its own
# `child` modes. Each scenario stages a temporary file, opens it as descriptor 7 in this shell (`exec 7<>file`),
# and invokes the driver with descriptor 7 inherited; the driver passes 7 to the public `Process.spawn` stdio
# option and the child's stdio writes land in the staged file through the inherited descriptor. The exit statuses
# classify a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (a typed spawn failure where a process was required, a wrong slot kind, a
#       wrong or out-of-order record or field, a stdio byte relation that did not hold, or a staged file whose
#       bytes did not match the inherited-fd expectation)
#   2   setup only (a missing executable, a staging failure, or GNU timeout failing to run it, statuses 125-127)
#   124 the subject outlived the bounded invocation (subject watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'stdio-fd-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/processTest"
readonly FD=7

setup_error() {
  printf 'stdio-fd-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}
note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() {
  printf 'stdio-fd-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() {
  printf 'stdio-fd-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# subject_status <scenario> <rc> <stdout file> <stderr file> — a zero subject exit proceeds to the scenario's own
# Then. The subject reports its own setup premise as exit 2. A nonzero one otherwise is classified: 124 is the
# subject outliving the watchdog, 137 is a SIGKILL termination, and GNU timeout's own execution errors (125-127)
# are setup failures. Every other nonzero exit is the subject's observable outcome and fails the scenario's own
# Then.
subject_status() {
  local id="$1" rc="$2" outfile="$3" errfile="$4" out err
  out="$(cat "$outfile" 2>/dev/null || true)"
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$id" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$id" "stdout: [$out]" "stderr: [$err]" ;;
  2)
    setup_error "$id: the subject could not establish its setup premise (exit 2)" \
      "stdout: [$out]" "stderr: [$err]"
    ;;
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
    "usage: nix develop -c bash tests/stdio-fd-contract.sh <SF1|SF2|SF3>"
scenario="$1"

[ -x "$EXE" ] || setup_error "missing executable: $EXE" \
  "build the processTest executable before running this scenario"
SELF="$(realpath "$EXE")"
[ -x "$SELF" ] || setup_error "the executable path did not resolve: $EXE"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- record reading ------------------------------------------------------------------------------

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

bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" bound
  bound="$(field "$key" "$rec")" ||
    then_failed "$what has no single nonempty $key field (record: [$rec])"
  printf -v "$var" '%s' "$bound"
}

fields_of() {
  local rec="$1"
  case "$rec" in
  *'|'*'|'*) printf '%s' "${rec#*|*|}" ;;
  *) printf '%s' "$rec" ;;
  esac
}

# record_is <fields> <key>... — true when `fields_of` output splits into exactly the named `key=value` fields, in
# that order, each nonempty and appearing once. A near miss that keeps the expected tokens cannot pass.
record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

line_count_is() {
  local file="$1" want="$2" what="$3"
  local -a lines=()
  mapfile -t lines < "$file"
  [ "${#lines[@]}" -eq "$want" ] ||
    then_failed "$what: expected $want record lines, got ${#lines[@]} (stdout: [$(cat "$file")])"
  local line
  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "$what printed a blank record line (stdout: [$(cat "$file")])"
  done
}

# single_line <file> <prefix> <what> — the one nonempty stdout line beginning with <prefix>. None or more than
# one is the subject's observable outcome, so it fails the scenario's own Then.
single_line() {
  local file="$1" prefix="$2" what="$3" line found="" n=0
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
    "$prefix"*)
      n=$((n + 1))
      found="$line"
      ;;
    esac
  done < "$file"
  [ "$n" -eq 1 ] ||
    then_failed "$what: expected exactly one $prefix line, found $n (stdout: [$(cat "$file")])"
  printf '%s' "$found"
}

# line_no <file> <prefix> — the first line number (1-based) beginning with <prefix>; callers only use prefixes
# `single_line` already proved unique.
line_no() {
  local file="$1" prefix="$2"
  grep -n -F -m1 "$prefix" "$file" | cut -d: -f1
}

require_decimal() {
  local value="$1" what="$2"
  case "$value" in
  '' | *[!0-9]*) then_failed "$what is not a decimal observation: [$value]" ;;
  esac
}

require_hex_chunk() {
  local chunk="$1" what="$2" record="$3"
  [ -n "$chunk" ] || then_failed "$what is empty (record: $record)"
  case "$chunk" in
  *[!0-9a-f]*) then_failed "$what [$chunk] is not lowercase hex (record: $record)" ;;
  esac
  [ $((${#chunk} % 2)) -eq 0 ] ||
    then_failed "$what [$chunk] has an odd number of hex digits (record: $record)"
}

hex_of() { printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n'; }
file_hex() { od -An -tx1 -v "$1" | tr -d ' \n'; }

PAYLOAD="0123456789abcdef0123456789abcdef"
BANNER=$'process-test-stderr-banner\n'
PAYLOAD_HEX="$(hex_of "$PAYLOAD")"
BANNER_HEX="$(hex_of "$BANNER")"

# --- record checks -------------------------------------------------------------------------------

# check_spawn <stdout file> <case label> <stdin kind> <stdout kind> <stderr kind> <what>
check_spawn() {
  local out="$1" label="$2" want_in="$3" want_out="$4" want_err="$5" what="$6" rec
  local route rec_case res pid stdin_kind stdout_kind stderr_kind
  rec="$(single_line "$out" "process|spawn|route=default|case=$label|" "$what spawn $label")"
  record_is "$(fields_of "$rec")" route case result pid stdin stdout stderr ||
    then_failed "$what spawn $label: the spawn record has the wrong shape: $rec"
  bound_field route route "$rec" "$what spawn $label"
  bound_field rec_case case "$rec" "$what spawn $label"
  bound_field res result "$rec" "$what spawn $label"
  bound_field pid pid "$rec" "$what spawn $label"
  bound_field stdin_kind stdin "$rec" "$what spawn $label"
  bound_field stdout_kind stdout "$rec" "$what spawn $label"
  bound_field stderr_kind stderr "$rec" "$what spawn $label"
  [ "$route" = default ] || then_failed "$what spawn $label: named route [$route] rather than default"
  [ "$rec_case" = "$label" ] || then_failed "$what spawn $label: named case [$rec_case] rather than [$label]"
  [ "$res" = ok ] || then_failed "$what spawn $label: the child was not spawned: $rec"
  require_decimal "$pid" "$what spawn $label pid"
  [ "$stdin_kind" = "$want_in" ] ||
    then_failed "$what spawn $label: stdin slot kind [$stdin_kind] rather than [$want_in]"
  [ "$stdout_kind" = "$want_out" ] ||
    then_failed "$what spawn $label: stdout slot kind [$stdout_kind] rather than [$want_out]"
  [ "$stderr_kind" = "$want_err" ] ||
    then_failed "$what spawn $label: stderr slot kind [$stderr_kind] rather than [$want_err]"
}

# check_echo_roundtrip <stdout file> <what> <case label> <stdin kind> <stdout kind> <stderr kind> — verify the
# spawn record's slot kinds and the pipe-backed stdin write, pipe-backed stderr banner and termination records.
check_echo_roundtrip() {
  local out="$1" what="$2" label="$3" want_in="$4" want_out="$5" want_err="$6" rec
  local route rec_case op channel bytes accepted res status
  check_spawn "$out" "$label" "$want_in" "$want_out" "$want_err" "$what"

  rec="$(single_line "$out" "process|stdio|route=default|case=$label|op=write|channel=stdin|" "$what stdin write $label")"
  record_is "$(fields_of "$rec")" route case op channel bytes accepted ||
    then_failed "$what $label: the stdin write record has the wrong shape: $rec"
  bound_field route route "$rec" "$what $label stdin write"
  bound_field rec_case case "$rec" "$what $label stdin write"
  bound_field op op "$rec" "$what $label stdin write"
  bound_field channel channel "$rec" "$what $label stdin write"
  bound_field bytes bytes "$rec" "$what $label stdin write"
  bound_field accepted accepted "$rec" "$what $label stdin write"
  { [ "$route" = default ] && [ "$rec_case" = "$label" ] && [ "$op" = write ] && [ "$channel" = stdin ]; } ||
    then_failed "$what $label: the stdin write record names the wrong operation: $rec"
  require_hex_chunk "$bytes" "$what $label stdin payload" "$rec"
  [ "$bytes" = "$PAYLOAD_HEX" ] ||
    then_failed "$what $label: the stdin write reported bytes [$bytes] rather than the payload"
  [ "$accepted" = 32 ] || then_failed "$what $label: the stdin write accepted [$accepted] bytes"

  rec="$(single_line "$out" "process|stdio|route=default|case=$label|op=bytes|channel=stderr|" "$what stderr bytes $label")"
  record_is "$(fields_of "$rec")" route case op channel bytes ||
    then_failed "$what $label: the stderr bytes record has the wrong shape: $rec"
  bound_field route route "$rec" "$what $label stderr bytes"
  bound_field rec_case case "$rec" "$what $label stderr bytes"
  bound_field op op "$rec" "$what $label stderr bytes"
  bound_field channel channel "$rec" "$what $label stderr bytes"
  bound_field bytes bytes "$rec" "$what $label stderr bytes"
  { [ "$route" = default ] && [ "$rec_case" = "$label" ] && [ "$op" = bytes ] && [ "$channel" = stderr ]; } ||
    then_failed "$what $label: the stderr bytes record names the wrong operation: $rec"
  require_hex_chunk "$bytes" "$what $label stderr banner" "$rec"
  [ "$bytes" = "$BANNER_HEX" ] ||
    then_failed "$what $label: stderr delivered [$bytes] rather than the banner"

  rec="$(single_line "$out" "process|wait|route=default|case=$label|" "$what wait $label")"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "$what $label: the wait record has the wrong shape: $rec"
  bound_field route route "$rec" "$what $label wait"
  bound_field rec_case case "$rec" "$what $label wait"
  bound_field res result "$rec" "$what $label wait"
  bound_field status status "$rec" "$what $label wait"
  { [ "$route" = default ] && [ "$rec_case" = "$label" ]; } ||
    then_failed "$what $label: the wait record names another route or case: $rec"
  [ "$res" = exited ] || then_failed "$what $label: the child did not exit normally: $rec"
  [ "$status" = 0 ] || then_failed "$what $label: the child exited [$status]"
}

# --- scenarios -----------------------------------------------------------------------------------

sf1() {
  local out="$tmp/sf1.out" err="$tmp/sf1.err" rc file="$tmp/sf1.staged" got want
  local n_s1 n_w1 n_e1 n_t1 n_s2 n_w2 n_e2 n_t2
  : >"$file" || setup_error "SF1: cannot create the staged file under $tmp"
  exec 7<>"$file" || setup_error "SF1: cannot open the staged file as descriptor $FD"
  bounded "$SELF" sf1 "$tmp" "$SELF" "$FD" >"$out" 2>"$err"
  rc=$?
  exec 7>&- || true
  subject_status SF1 "$rc" "$out" "$err"
  line_count_is "$out" 8 SF1

  check_echo_roundtrip "$out" SF1 sf1 some none some
  check_echo_roundtrip "$out" SF1 sf1-reuse some none some

  n_s1="$(line_no "$out" "process|spawn|route=default|case=sf1|")"
  n_w1="$(line_no "$out" "process|stdio|route=default|case=sf1|op=write|channel=stdin|")"
  n_e1="$(line_no "$out" "process|stdio|route=default|case=sf1|op=bytes|channel=stderr|")"
  n_t1="$(line_no "$out" "process|wait|route=default|case=sf1|")"
  n_s2="$(line_no "$out" "process|spawn|route=default|case=sf1-reuse|")"
  n_w2="$(line_no "$out" "process|stdio|route=default|case=sf1-reuse|op=write|channel=stdin|")"
  n_e2="$(line_no "$out" "process|stdio|route=default|case=sf1-reuse|op=bytes|channel=stderr|")"
  n_t2="$(line_no "$out" "process|wait|route=default|case=sf1-reuse|")"
  { [ "$n_s1" -lt "$n_w1" ] && [ "$n_w1" -lt "$n_e1" ] && [ "$n_e1" -lt "$n_t1" ] &&
      [ "$n_t1" -lt "$n_s2" ] && [ "$n_s2" -lt "$n_w2" ] && [ "$n_w2" -lt "$n_e2" ] &&
      [ "$n_e2" -lt "$n_t2" ]; } ||
    then_failed "SF1: the records did not follow spawn, stdin write, stderr banner and wait for both spawns"

  got="$(file_hex "$file")"
  want="${PAYLOAD_HEX}${PAYLOAD_HEX}"
  [ "$got" = "$want" ] ||
    then_failed "SF1: the inherited fd file holds [$got], expected two payload echoes [$want]"
}

sf2() {
  local out="$tmp/sf2.out" err="$tmp/sf2.err" rc file="$tmp/sf2.staged" got want
  local n_s n_w n_e n_t
  : >"$file" || setup_error "SF2: cannot create the staged file under $tmp"
  exec 7<>"$file" || setup_error "SF2: cannot open the staged file as descriptor $FD"
  bounded "$SELF" sf2 "$tmp" "$SELF" "$FD" >"$out" 2>"$err"
  rc=$?
  exec 7>&- || true
  subject_status SF2 "$rc" "$out" "$err"
  line_count_is "$out" 4 SF2

  check_echo_roundtrip "$out" SF2 sf2 some none some

  n_s="$(line_no "$out" "process|spawn|route=default|case=sf2|")"
  n_w="$(line_no "$out" "process|stdio|route=default|case=sf2|op=write|channel=stdin|")"
  n_e="$(line_no "$out" "process|stdio|route=default|case=sf2|op=bytes|channel=stderr|")"
  n_t="$(line_no "$out" "process|wait|route=default|case=sf2|")"
  { [ "$n_s" -lt "$n_w" ] && [ "$n_w" -lt "$n_e" ] && [ "$n_e" -lt "$n_t" ]; } ||
    then_failed "SF2: the records did not follow spawn, stdin write, stderr banner and wait"

  got="$(file_hex "$file")"
  want="$PAYLOAD_HEX"
  [ "$got" = "$want" ] ||
    then_failed "SF2: the inherited fd file holds [$got], expected one payload echo [$want]"
}

sf3() {
  local out="$tmp/sf3.out" err="$tmp/sf3.err" rc file="$tmp/sf3.staged" got want rec
  local route rec_case res status n_spawn n_wait
  printf '%s' "$PAYLOAD" >"$file" || setup_error "SF3: cannot pre-stage the payload under $tmp"
  exec 7<>"$file" || setup_error "SF3: cannot open the staged file as descriptor $FD"
  bounded "$SELF" sf3 "$tmp" "$SELF" "$FD" >"$out" 2>"$err"
  rc=$?
  exec 7>&- || true
  subject_status SF3 "$rc" "$out" "$err"
  line_count_is "$out" 2 SF3

  check_spawn "$out" sf3 none none none SF3

  rec="$(single_line "$out" "process|wait|route=default|case=sf3|" "SF3 wait")"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "SF3: the wait record has the wrong shape: $rec"
  bound_field route route "$rec" "SF3 wait"
  bound_field rec_case case "$rec" "SF3 wait"
  bound_field res result "$rec" "SF3 wait"
  bound_field status status "$rec" "SF3 wait"
  { [ "$route" = default ] && [ "$rec_case" = sf3 ]; } ||
    then_failed "SF3: the wait record names another route or case: $rec"
  [ "$res" = exited ] || then_failed "SF3: the child did not exit normally: $rec"
  [ "$status" = 0 ] || then_failed "SF3: the child exited [$status]"

  n_spawn="$(line_no "$out" "process|spawn|route=default|case=sf3|")"
  n_wait="$(line_no "$out" "process|wait|route=default|case=sf3|")"
  [ "$n_spawn" -lt "$n_wait" ] ||
    then_failed "SF3: the spawn record did not precede the wait record"

  got="$(file_hex "$file")"
  want="${PAYLOAD_HEX}${PAYLOAD_HEX}${BANNER_HEX}"
  [ "$got" = "$want" ] ||
    then_failed "SF3: the shared-fd file holds [$got], expected payload, echo and banner [$want]"
}

case "$scenario" in
SF1) sf1 ;;
SF2) sf2 ;;
SF3) sf3 ;;
*)
  setup_error "unknown scenario id: $scenario" \
    "usage: nix develop -c bash tests/stdio-fd-contract.sh <SF1|SF2|SF3>"
  ;;
esac

note "stdio-fd-contract: $scenario passed"

#!/usr/bin/env bash
# Subprocess contract checks: see tests/process-contract.md.
#
#   nix develop -c bash tests/process-contract.sh C1
#   nix develop -c bash tests/process-contract.sh C2
#   nix develop -c bash tests/process-contract.sh C3
#   nix develop -c bash tests/process-contract.sh C4
#   nix develop -c bash tests/process-contract.sh C5
#   nix develop -c bash tests/process-contract.sh C6
#   nix develop -c bash tests/process-contract.sh C7
#   nix develop -c bash tests/process-contract.sh C8
#   nix develop -c bash tests/process-contract.sh C9
#   nix develop -c bash tests/process-contract.sh PP1
#   nix develop -c bash tests/process-contract.sh PP1B
#   nix develop -c bash tests/process-contract.sh PP1C
#   nix develop -c bash tests/process-contract.sh PP2
#   nix develop -c bash tests/process-contract.sh PP2B
#   nix develop -c bash tests/process-contract.sh PP3
#   nix develop -c bash tests/process-contract.sh PP4
#   nix develop -c bash tests/process-contract.sh SS1
#   nix develop -c bash tests/process-contract.sh SS2
#   nix develop -c bash tests/process-contract.sh SS3
#   nix develop -c bash tests/process-contract.sh SS4
#
# The fixture is local only: it drives the test-only `processTest` executable, which spawns children from its own
# `child` modes. The children are named by an absolute executable path, so a supplied environment that replaces
# `PATH` cannot change which file runs. The long-lived child blocks on a FIFO whose writer the driver holds
# through kill and reap; if the driver fails, the writer closes and the child reads EOF and exits. Its exit
# statuses classify a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (a typed spawn failure where a process was required, a wrong termination
#       variant or status, a refusal that did not name the launched pid, a release that succeeded while a child
#       was live, a stdio byte relation that did not hold, or a missing, repeated, malformed, empty or
#       out-of-order record or field)
#   2   setup only (a missing executable, the subject's own setup premise, or GNU timeout failing to run it,
#       statuses 125-127)
#   124 the subject outlived the bounded invocation (subject watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'process-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/processTest"

setup_error() {
  printf 'process-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}
note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() {
  printf 'process-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() {
  printf 'process-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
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
    "usage: nix develop -c bash tests/process-contract.sh <C1|C2|C3|C4|C5|C6|C7|C8|C9|PP1|PP1B|PP1C|PP2|PP2B|PP3|PP4|SS1|SS2|SS3|SS4>"
scenario="$1"

[ -x "$EXE" ] || setup_error "missing executable: $EXE" \
  "build the processTest executable before running this scenario"
SELF="$(realpath "$EXE")"
[ -x "$SELF" ] || setup_error "the executable path did not resolve: $EXE"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT
mkfifo "$tmp/block.fifo" || setup_error "cannot create the block FIFO under $tmp"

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

# require_int <value> <what> — an optionally negative decimal, for a native spawn-failure status.
require_int() {
  local value="$1" what="$2" digits
  case "$value" in
  -*) digits="${value#-}" ;;
  *) digits="$value" ;;
  esac
  case "$digits" in
  '' | *[!0-9]*) then_failed "$what is not a decimal integer: [$value]" ;;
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

PAYLOAD="0123456789abcdef0123456789abcdef"
BANNER=$'process-test-stderr-banner\n'
PAYLOAD_HEX="$(hex_of "$PAYLOAD")"
BANNER_HEX="$(hex_of "$BANNER")"
BANNER_LEN="$(printf '%s' "$BANNER" | wc -c | tr -d ' ')"

# --- scenarios -----------------------------------------------------------------------------------

# refusal_record <file> <route> <label> <scenario> — the record an invalid input produces: exactly the route,
# case and result=refused fields, so a pid or any other field is rejected.
refusal_record() {
  local file="$1" route="$2" label="$3" what="$4" rec got_route got_case res
  rec="$(single_line "$file" "process|spawn|route=$route|case=$label|" "$what $label")"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "$what $label: the refusal record has the wrong shape: $rec"
  bound_field got_route route "$rec" "$what $label"
  bound_field got_case case "$rec" "$what $label"
  bound_field res result "$rec" "$what $label"
  [ "$got_route" = "$route" ] || then_failed "$what $label: the record names route [$got_route]"
  [ "$got_case" = "$label" ] || then_failed "$what $label: the record names case [$got_case]"
  [ "$res" = refused ] || then_failed "$what $label: the invalid entry was not refused: $rec"
}

c1() {
  local out="$tmp/c1.out" err="$tmp/c1.err" rc rec spawn_rec kill_rec wait_rec
  local route kase pres val res sig pid
  local n_spawn n_kill n_wait
  local n_inv_key n_inv_value n_inv_equals n_inv_file n_inv_argv n_inv_cwd

  LEANIN_PROC_SENTINEL=parent-sentinel bounded "$SELF" c1 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C1 "$rc" "$out" "$err"
  line_count_is "$out" 17 C1

  # The parent's own environment is the affirmative control for the inherited key and for the replacement
  # case's absence assertion.
  rec="$(single_line "$out" "process|env|route=carrier|control=sentinel|" C1)"
  record_is "$(fields_of "$rec")" route control present value ||
    then_failed "C1: control record does not have the declared route/control/present/value shape: $rec"
  bound_field route route "$rec" "C1 control record"
  bound_field kase control "$rec" "C1 control record"
  bound_field pres present "$rec" "C1 control record"
  bound_field val value "$rec" "C1 control record"
  [ "$route" = carrier ] || then_failed "C1: the control record names route [$route]"
  [ "$kase" = sentinel ] || then_failed "C1: the control record names [$kase]"
  [ "$pres" = 1 ] || then_failed "C1: the parent sentinel was not present in the parent"
  [ "$val" = parent-sentinel ] || then_failed "C1: the parent sentinel value was [$val]"

  rec="$(single_line "$out" "process|env|route=carrier|case=none|variable=LEANIN_PROC_SENTINEL|" C1)"
  record_is "$(fields_of "$rec")" route case variable present value ||
    then_failed "C1: the inheritance record has the wrong shape: $rec"
  bound_field pres present "$rec" "C1 inheritance record"
  [ "$pres" = 1 ] || then_failed "C1: the inheritance child did not see the parent sentinel"
  bound_field val value "$rec" "C1 inheritance record"
  [ "$val" = parent-sentinel ] ||
    then_failed "C1: the inheritance child saw [$val] rather than parent-sentinel"

  rec="$(single_line "$out" "process|env|route=carrier|case=some|variable=LEANIN_PROC_SUPPLIED|" C1)"
  record_is "$(fields_of "$rec")" route case variable present value ||
    then_failed "C1: the replacement record has the wrong shape: $rec"
  bound_field pres present "$rec" "C1 replacement record"
  bound_field val value "$rec" "C1 replacement record"
  [ "$pres" = 1 ] || then_failed "C1: the supplied key was not present under exact replacement"
  [ "$val" = supplied-value ] ||
    then_failed "C1: the supplied key carried [$val] rather than supplied-value"

  rec="$(single_line "$out" "process|env|route=carrier|case=some|variable=LEANIN_PROC_SENTINEL|" C1)"
  [ "$rec" = "process|env|route=carrier|case=some|variable=LEANIN_PROC_SENTINEL|present=0|value=" ] ||
    then_failed "C1: the replacement child did not report the inherited sentinel absent: $rec"

  rec="$(single_line "$out" "process|env|route=carrier|case=dup|variable=LEANIN_PROC_DUP|" C1)"
  record_is "$(fields_of "$rec")" route case variable present value ||
    then_failed "C1: the duplicate-key record has the wrong shape: $rec"
  bound_field pres present "$rec" "C1 duplicate-key record"
  bound_field val value "$rec" "C1 duplicate-key record"
  [ "$pres" = 1 ] || then_failed "C1: the duplicate key was not present"
  [ "$val" = second ] ||
    then_failed "C1: the duplicate key carried [$val] rather than its last value second"

  # The six invalid inputs (three environment entries and NUL in file, argv element or cwd) are refused
  # locally; each record carries only the route, case and result fields, and the driver exits nonzero on a
  # spawn failure or a produced process.
  refusal_record "$out" carrier invalid-nul-key C1
  refusal_record "$out" carrier invalid-nul-value C1
  refusal_record "$out" carrier invalid-equals-key C1
  refusal_record "$out" carrier invalid-nul-file C1
  refusal_record "$out" carrier invalid-nul-argv C1
  refusal_record "$out" carrier invalid-nul-cwd C1

  spawn_rec="$(single_line "$out" "process|spawn|route=carrier|case=async|" C1)"
  record_is "$(fields_of "$spawn_rec")" route case result pid ||
    then_failed "C1: the async spawn record has the wrong shape: $spawn_rec"
  bound_field res result "$spawn_rec" "C1 async spawn"
  bound_field pid pid "$spawn_rec" "C1 async spawn"
  [ "$res" = ok ] || then_failed "C1: the async child was not spawned"
  require_decimal "$pid" "C1 async spawn pid"

  kill_rec="$(single_line "$out" "process|kill|route=carrier|case=async|" C1)"
  record_is "$(fields_of "$kill_rec")" route case signal result ||
    then_failed "C1: the async kill record has the wrong shape: $kill_rec"
  bound_field sig signal "$kill_rec" "C1 async kill"
  bound_field res result "$kill_rec" "C1 async kill"
  [ "$sig" = 9 ] || then_failed "C1: the async kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "C1: the async kill was refused"

  wait_rec="$(single_line "$out" "process|wait|route=carrier|case=async|" C1)"
  record_is "$(fields_of "$wait_rec")" route case result signal ||
    then_failed "C1: the async wait record has the wrong shape: $wait_rec"
  bound_field res result "$wait_rec" "C1 async wait"
  bound_field sig signal "$wait_rec" "C1 async wait"
  [ "$res" = signalled ] ||
    then_failed "C1: the async child did not report a signal result: $wait_rec"
  [ "$sig" = 9 ] || then_failed "C1: the async child reported signal [$sig]"

  n_spawn="$(line_no "$out" "process|spawn|route=carrier|case=async|")"
  n_kill="$(line_no "$out" "process|kill|route=carrier|case=async|")"
  n_wait="$(line_no "$out" "process|wait|route=carrier|case=async|")"
  n_inv_key="$(line_no "$out" "process|spawn|route=carrier|case=invalid-nul-key|")"
  n_inv_value="$(line_no "$out" "process|spawn|route=carrier|case=invalid-nul-value|")"
  n_inv_equals="$(line_no "$out" "process|spawn|route=carrier|case=invalid-equals-key|")"
  n_inv_file="$(line_no "$out" "process|spawn|route=carrier|case=invalid-nul-file|")"
  n_inv_argv="$(line_no "$out" "process|spawn|route=carrier|case=invalid-nul-argv|")"
  n_inv_cwd="$(line_no "$out" "process|spawn|route=carrier|case=invalid-nul-cwd|")"
  { [ "$n_inv_key" -lt "$n_spawn" ] && [ "$n_inv_value" -lt "$n_spawn" ] &&
      [ "$n_inv_equals" -lt "$n_spawn" ] && [ "$n_inv_file" -lt "$n_spawn" ] &&
      [ "$n_inv_argv" -lt "$n_spawn" ] && [ "$n_inv_cwd" -lt "$n_spawn" ]; } ||
    then_failed "C1: the refusal records did not all precede the async spawn"
  { [ "$n_spawn" -lt "$n_kill" ] && [ "$n_kill" -lt "$n_wait" ]; } ||
    then_failed "C1: spawn, kill and wait did not appear in that order"
}

c2() {
  local out="$tmp/c2.out" err="$tmp/c2.err" rc rec route kase res stat name pid
  local n_missing n_valid n_wait

  bounded "$SELF" c2 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C2 "$rc" "$out" "$err"
  line_count_is "$out" 3 C2

  rec="$(single_line "$out" "process|spawn|route=carrier|case=missing|" C2)"
  record_is "$(fields_of "$rec")" route case result status name ||
    then_failed "C2: the failed-spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "C2 failed spawn"
  bound_field stat status "$rec" "C2 failed spawn"
  bound_field name name "$rec" "C2 failed spawn"
  [ "$res" = spawnFailed ] ||
    then_failed "C2: a missing executable was not reported as a typed spawn failure: $rec"
  require_int "$stat" "C2 spawn-failure status"
  [ "$name" = /nonexistent/leanin-process-test-missing ] ||
    then_failed "C2: the spawn failure named [$name]"

  rec="$(single_line "$out" "process|spawn|route=carrier|case=valid|" C2)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "C2: the valid-spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "C2 valid spawn"
  bound_field pid pid "$rec" "C2 valid spawn"
  [ "$res" = ok ] || then_failed "C2: the valid child was not spawned after the failed spawn"
  require_decimal "$pid" "C2 valid spawn pid"

  rec="$(single_line "$out" "process|wait|route=carrier|case=valid|" C2)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "C2: the valid wait record has the wrong shape: $rec"
  bound_field res result "$rec" "C2 valid wait"
  bound_field stat status "$rec" "C2 valid wait"
  [ "$res" = exited ] || then_failed "C2: the valid child did not exit normally: $rec"
  [ "$stat" = 0 ] || then_failed "C2: the valid child exited [$stat]"

  n_missing="$(line_no "$out" "process|spawn|route=carrier|case=missing|")"
  n_valid="$(line_no "$out" "process|spawn|route=carrier|case=valid|")"
  n_wait="$(line_no "$out" "process|wait|route=carrier|case=valid|")"
  { [ "$n_missing" -lt "$n_valid" ] && [ "$n_valid" -lt "$n_wait" ]; } ||
    then_failed "C2: the failed spawn, valid spawn and wait did not appear in that order"
}

c3() {
  local out="$tmp/c3.out" err="$tmp/c3.err" rc rec res stat pid
  bounded "$SELF" c3 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C3 "$rc" "$out" "$err"
  line_count_is "$out" 2 C3

  rec="$(single_line "$out" "process|spawn|route=carrier|case=exit|" C3)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "C3: the spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "C3 spawn"
  bound_field pid pid "$rec" "C3 spawn"
  [ "$res" = ok ] || then_failed "C3: the exit child was not spawned"
  require_decimal "$pid" "C3 spawn pid"

  rec="$(single_line "$out" "process|wait|route=carrier|case=exit|" C3)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "C3: the wait record has the wrong shape: $rec"
  bound_field res result "$rec" "C3 wait"
  bound_field stat status "$rec" "C3 wait"
  [ "$res" = exited ] || then_failed "C3: the child did not report a normal exit: $rec"
  [ "$stat" = 7 ] || then_failed "C3: the exit status was [$stat] rather than 7"
}

c4() {
  local out="$tmp/c4.out" err="$tmp/c4.err" rc rec res sig pid
  local n_spawn n_kill n_wait
  bounded "$SELF" c4 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C4 "$rc" "$out" "$err"
  line_count_is "$out" 3 C4

  rec="$(single_line "$out" "process|spawn|route=carrier|case=signal|" C4)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "C4: the spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "C4 spawn"
  bound_field pid pid "$rec" "C4 spawn"
  [ "$res" = ok ] || then_failed "C4: the signal child was not spawned"
  require_decimal "$pid" "C4 spawn pid"

  rec="$(single_line "$out" "process|kill|route=carrier|case=signal|" C4)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "C4: the kill record has the wrong shape: $rec"
  bound_field sig signal "$rec" "C4 kill"
  bound_field res result "$rec" "C4 kill"
  [ "$sig" = 9 ] || then_failed "C4: the kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "C4: the kill was refused"

  rec="$(single_line "$out" "process|wait|route=carrier|case=signal|" C4)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "C4: the wait record has the wrong shape: $rec"
  bound_field res result "$rec" "C4 wait"
  bound_field sig signal "$rec" "C4 wait"
  [ "$res" = signalled ] || then_failed "C4: the child did not report a signal: $rec"
  [ "$sig" = 9 ] || then_failed "C4: the child reported signal [$sig]"

  n_spawn="$(line_no "$out" "process|spawn|route=carrier|case=signal|")"
  n_kill="$(line_no "$out" "process|kill|route=carrier|case=signal|")"
  n_wait="$(line_no "$out" "process|wait|route=carrier|case=signal|")"
  { [ "$n_spawn" -lt "$n_kill" ] && [ "$n_kill" -lt "$n_wait" ]; } ||
    then_failed "C4: spawn, kill and wait did not appear in that order"
}

# c5_route <stdout file> <route> — the within-route relations for C5.
c5_route() {
  local out="$1" r="$2"
  local spawn_rec rel1 rel2 kill_rec wait_rec route attempt res pid message sig
  local n_spawn n_rel1 n_kill n_wait n_rel2

  spawn_rec="$(single_line "$out" "process|spawn|route=$r|case=live|" "C5 $r")"
  record_is "$(fields_of "$spawn_rec")" route case result pid ||
    then_failed "C5 $r: the spawn record has the wrong shape: $spawn_rec"
  bound_field res result "$spawn_rec" "C5 $r spawn"
  bound_field pid pid "$spawn_rec" "C5 $r spawn"
  [ "$res" = ok ] || then_failed "C5 $r: the live child was not spawned"
  require_decimal "$pid" "C5 $r spawn pid"
  local launch_pid="$pid"

  rel1="$(single_line "$out" "process|release|route=$r|attempt=1|" "C5 $r")"
  record_is "$(fields_of "$rel1")" route attempt result pid message ||
    then_failed "C5 $r: the refusal record has the wrong shape: $rel1"
  bound_field attempt attempt "$rel1" "C5 $r refusal"
  bound_field res result "$rel1" "C5 $r refusal"
  bound_field pid pid "$rel1" "C5 $r refusal"
  bound_field message message "$rel1" "C5 $r refusal"
  [ "$attempt" = 1 ] || then_failed "C5 $r: the refusal did not name attempt 1"
  [ "$res" = refused ] ||
    then_failed "C5 $r: the release did not refuse while the child was live: $rel1"
  [ "$pid" = "$launch_pid" ] ||
    then_failed "C5 $r: the refusal named pid [$pid] rather than the launched [$launch_pid]"
  case "$message" in
  *"$launch_pid"*) : ;;
  *) then_failed "C5 $r: the refusal message does not name the launched pid: $rel1" ;;
  esac

  kill_rec="$(single_line "$out" "process|kill|route=$r|case=live|" "C5 $r")"
  record_is "$(fields_of "$kill_rec")" route case signal result ||
    then_failed "C5 $r: the kill record has the wrong shape: $kill_rec"
  bound_field sig signal "$kill_rec" "C5 $r kill"
  bound_field res result "$kill_rec" "C5 $r kill"
  [ "$sig" = 9 ] || then_failed "C5 $r: the kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "C5 $r: kill was not usable after the refusal"

  wait_rec="$(single_line "$out" "process|wait|route=$r|case=live|" "C5 $r")"
  record_is "$(fields_of "$wait_rec")" route case result signal ||
    then_failed "C5 $r: the wait record has the wrong shape: $wait_rec"
  bound_field res result "$wait_rec" "C5 $r wait"
  bound_field sig signal "$wait_rec" "C5 $r wait"
  [ "$res" = signalled ] || then_failed "C5 $r: the child did not report a signal: $wait_rec"
  [ "$sig" = 9 ] || then_failed "C5 $r: the child reported signal [$sig]"

  rel2="$(single_line "$out" "process|release|route=$r|attempt=2|" "C5 $r")"
  record_is "$(fields_of "$rel2")" route attempt result ||
    then_failed "C5 $r: the retry record has the wrong shape: $rel2"
  bound_field attempt attempt "$rel2" "C5 $r retry"
  bound_field res result "$rel2" "C5 $r retry"
  [ "$attempt" = 2 ] || then_failed "C5 $r: the retry did not name attempt 2"
  [ "$res" = ok ] || then_failed "C5 $r: the retried release did not succeed after reap"

  n_spawn="$(line_no "$out" "process|spawn|route=$r|case=live|")"
  n_rel1="$(line_no "$out" "process|release|route=$r|attempt=1|")"
  n_kill="$(line_no "$out" "process|kill|route=$r|case=live|")"
  n_wait="$(line_no "$out" "process|wait|route=$r|case=live|")"
  n_rel2="$(line_no "$out" "process|release|route=$r|attempt=2|")"
  { [ "$n_spawn" -lt "$n_rel1" ] && [ "$n_rel1" -lt "$n_kill" ] &&
      [ "$n_kill" -lt "$n_wait" ] && [ "$n_wait" -lt "$n_rel2" ]; } ||
    then_failed "C5 $r: the records did not follow spawn, refused release, kill, wait, successful release"
}

c5() {
  local out="$tmp/c5.out" err="$tmp/c5.err" rc
  local n_carrier_release n_default_spawn
  bounded "$SELF" c5 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C5 "$rc" "$out" "$err"
  line_count_is "$out" 10 C5
  c5_route "$out" carrier
  c5_route "$out" default
  n_carrier_release="$(line_no "$out" "process|release|route=carrier|attempt=2|")"
  n_default_spawn="$(line_no "$out" "process|spawn|route=default|case=live|")"
  [ "$n_carrier_release" -lt "$n_default_spawn" ] ||
    then_failed "C5: the carrier route's records did not precede the default route's"
}

c6() {
  local out="$tmp/c6.out" err="$tmp/c6.err" rc rec res pid bytes accepted
  bounded "$SELF" c6 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C6 "$rc" "$out" "$err"
  line_count_is "$out" 5 C6

  rec="$(single_line "$out" "process|spawn|route=carrier|case=roundtrip|" C6)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "C6: the spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "C6 spawn"
  bound_field pid pid "$rec" "C6 spawn"
  [ "$res" = ok ] || then_failed "C6: the stdio child was not spawned"
  require_decimal "$pid" "C6 spawn pid"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=roundtrip|op=write|channel=stdin|" C6)"
  record_is "$(fields_of "$rec")" route case op channel bytes accepted ||
    then_failed "C6: the stdin write record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "C6 stdin write"
  bound_field accepted accepted "$rec" "C6 stdin write"
  require_hex_chunk "$bytes" "C6 stdin payload" "$rec"
  [ "$bytes" = "$PAYLOAD_HEX" ] ||
    then_failed "C6: the stdin write reported bytes [$bytes] rather than the payload"
  [ "$accepted" = 32 ] || then_failed "C6: the stdin write accepted [$accepted] bytes"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=roundtrip|op=bytes|channel=stdout|" C6)"
  record_is "$(fields_of "$rec")" route case op channel bytes ||
    then_failed "C6: the stdout record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "C6 stdout"
  require_hex_chunk "$bytes" "C6 stdout bytes" "$rec"
  [ "$bytes" = "$PAYLOAD_HEX" ] ||
    then_failed "C6: stdout delivered [$bytes] rather than the bytes written to stdin"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=roundtrip|op=bytes|channel=stderr|" C6)"
  record_is "$(fields_of "$rec")" route case op channel bytes ||
    then_failed "C6: the stderr record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "C6 stderr"
  require_hex_chunk "$bytes" "C6 stderr bytes" "$rec"
  [ "$bytes" = "$BANNER_HEX" ] ||
    then_failed "C6: stderr delivered [$bytes] rather than the banner"

  rec="$(single_line "$out" "process|wait|route=carrier|case=roundtrip|" C6)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "C6: the wait record has the wrong shape: $rec"
  bound_field res result "$rec" "C6 wait"
  bound_field accepted status "$rec" "C6 wait"
  [ "$res" = exited ] || then_failed "C6: the child did not exit normally: $rec"
  [ "$accepted" = 0 ] || then_failed "C6: the child exited [$accepted]"
}

c7() {
  local out="$tmp/c7.out" err="$tmp/c7.err" rc rec res bytes after chunks accepted
  local n_write n_close_in n_out_bytes n_out_eof n_err_bytes n_err_eof
  local n_close_out n_close_err n_wait
  bounded "$SELF" c7 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C7 "$rc" "$out" "$err"
  line_count_is "$out" 10 C7

  rec="$(single_line "$out" "process|spawn|route=carrier|case=eof|" C7)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "C7: the spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "C7 spawn"
  bound_field accepted pid "$rec" "C7 spawn"
  [ "$res" = ok ] || then_failed "C7: the stdio child was not spawned"
  require_decimal "$accepted" "C7 spawn pid"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=eof|op=write|channel=stdin|" C7)"
  record_is "$(fields_of "$rec")" route case op channel bytes accepted ||
    then_failed "C7: the stdin write record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "C7 stdin write"
  bound_field accepted accepted "$rec" "C7 stdin write"
  [ "$bytes" = "$PAYLOAD_HEX" ] || then_failed "C7: the stdin write reported [$bytes]"
  [ "$accepted" = 32 ] || then_failed "C7: the stdin write accepted [$accepted] bytes"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=eof|op=close|channel=stdin|" C7)"
  record_is "$(fields_of "$rec")" route case op channel result ||
    then_failed "C7: the stdin close record has the wrong shape: $rec"
  bound_field res result "$rec" "C7 stdin close"
  [ "$res" = ok ] || then_failed "C7: closing child stdin was refused"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=eof|op=bytes|channel=stdout|" C7)"
  record_is "$(fields_of "$rec")" route case op channel bytes ||
    then_failed "C7: the stdout bytes record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "C7 stdout bytes"
  require_hex_chunk "$bytes" "C7 stdout bytes" "$rec"
  [ "$bytes" = "$PAYLOAD_HEX" ] ||
    then_failed "C7: stdout delivered [$bytes] rather than the echoed payload"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=eof|op=eof|channel=stdout|" C7)"
  record_is "$(fields_of "$rec")" route case op channel after chunks ||
    then_failed "C7: the stdout eof record has the wrong shape: $rec"
  bound_field after after "$rec" "C7 stdout eof"
  bound_field chunks chunks "$rec" "C7 stdout eof"
  [ "$after" = 32 ] || then_failed "C7: stdout reached end of stream after [$after] bytes"
  require_decimal "$chunks" "C7 stdout chunk count"
  [ "$chunks" -ge 1 ] || then_failed "C7: stdout reached end of stream with no read at all"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=eof|op=bytes|channel=stderr|" C7)"
  record_is "$(fields_of "$rec")" route case op channel bytes ||
    then_failed "C7: the stderr bytes record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "C7 stderr bytes"
  require_hex_chunk "$bytes" "C7 stderr bytes" "$rec"
  [ "$bytes" = "$BANNER_HEX" ] ||
    then_failed "C7: stderr delivered [$bytes] rather than the banner"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=eof|op=eof|channel=stderr|" C7)"
  record_is "$(fields_of "$rec")" route case op channel after chunks ||
    then_failed "C7: the stderr eof record has the wrong shape: $rec"
  bound_field after after "$rec" "C7 stderr eof"
  bound_field chunks chunks "$rec" "C7 stderr eof"
  [ "$after" = "$BANNER_LEN" ] ||
    then_failed "C7: stderr reached end of stream after [$after] bytes rather than $BANNER_LEN"
  require_decimal "$chunks" "C7 stderr chunk count"
  [ "$chunks" -ge 1 ] || then_failed "C7: stderr reached end of stream with no read at all"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=eof|op=close|channel=stdout|" C7)"
  record_is "$(fields_of "$rec")" route case op channel result ||
    then_failed "C7: the stdout close record has the wrong shape: $rec"
  bound_field res result "$rec" "C7 stdout close"
  [ "$res" = ok ] || then_failed "C7: closing stdout was refused"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=eof|op=close|channel=stderr|" C7)"
  record_is "$(fields_of "$rec")" route case op channel result ||
    then_failed "C7: the stderr close record has the wrong shape: $rec"
  bound_field res result "$rec" "C7 stderr close"
  [ "$res" = ok ] || then_failed "C7: closing stderr was refused"

  rec="$(single_line "$out" "process|wait|route=carrier|case=eof|" C7)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "C7: the wait record has the wrong shape: $rec"
  bound_field res result "$rec" "C7 wait"
  bound_field after status "$rec" "C7 wait"
  [ "$res" = exited ] || then_failed "C7: the child did not exit normally: $rec"
  [ "$after" = 0 ] || then_failed "C7: the child exited [$after]"

  n_write="$(line_no "$out" "process|stdio|route=carrier|case=eof|op=write|channel=stdin|")"
  n_close_in="$(line_no "$out" "process|stdio|route=carrier|case=eof|op=close|channel=stdin|")"
  n_out_bytes="$(line_no "$out" "process|stdio|route=carrier|case=eof|op=bytes|channel=stdout|")"
  n_out_eof="$(line_no "$out" "process|stdio|route=carrier|case=eof|op=eof|channel=stdout|")"
  n_err_bytes="$(line_no "$out" "process|stdio|route=carrier|case=eof|op=bytes|channel=stderr|")"
  n_err_eof="$(line_no "$out" "process|stdio|route=carrier|case=eof|op=eof|channel=stderr|")"
  n_close_out="$(line_no "$out" "process|stdio|route=carrier|case=eof|op=close|channel=stdout|")"
  n_close_err="$(line_no "$out" "process|stdio|route=carrier|case=eof|op=close|channel=stderr|")"
  n_wait="$(line_no "$out" "process|wait|route=carrier|case=eof|")"
  { [ "$n_write" -lt "$n_close_in" ] && [ "$n_out_bytes" -lt "$n_out_eof" ] &&
      [ "$n_err_bytes" -lt "$n_err_eof" ] && [ "$n_out_eof" -lt "$n_close_out" ] &&
      [ "$n_err_eof" -lt "$n_close_err" ] && [ "$n_close_err" -lt "$n_wait" ]; } ||
    then_failed "C7: the records did not follow write, close, bytes/eof per channel, closes, wait"
  { [ "$n_close_in" -lt "$n_out_eof" ] && [ "$n_close_in" -lt "$n_err_eof" ]; } ||
    then_failed "C7: closing stdin did not precede the stdout and stderr end of stream"
}

c9() {
  local out="$tmp/c9.out" err="$tmp/c9.err" rc rec res stat name pid sig
  local route pres val
  local n_missing n_valid n_exit n_signal n_valid_wait
  local n_inv_key n_inv_value n_inv_equals n_inv_file n_inv_argv n_inv_cwd

  LEANIN_PROC_SENTINEL=parent-sentinel bounded "$SELF" c9 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C9 "$rc" "$out" "$err"
  line_count_is "$out" 22 C9

  rec="$(single_line "$out" "process|env|route=default|control=sentinel|" C9)"
  record_is "$(fields_of "$rec")" route control present value ||
    then_failed "C9: the control record has the wrong shape: $rec"
  bound_field route route "$rec" "C9 control"
  bound_field pres present "$rec" "C9 control"
  bound_field val value "$rec" "C9 control"
  [ "$route" = default ] || then_failed "C9: the control record names route [$route]"
  [ "$pres" = 1 ] || then_failed "C9: the parent sentinel was not present in the parent"
  [ "$val" = parent-sentinel ] || then_failed "C9: the parent sentinel value was [$val]"

  rec="$(single_line "$out" "process|env|route=default|case=none|variable=LEANIN_PROC_SENTINEL|" C9)"
  record_is "$(fields_of "$rec")" route case variable present value ||
    then_failed "C9: the inheritance record has the wrong shape: $rec"
  bound_field pres present "$rec" "C9 inheritance"
  bound_field val value "$rec" "C9 inheritance"
  [ "$pres" = 1 ] || then_failed "C9: the inheritance child did not see the parent sentinel"
  [ "$val" = parent-sentinel ] ||
    then_failed "C9: the inheritance child saw [$val] rather than parent-sentinel"

  rec="$(single_line "$out" "process|env|route=default|case=some|variable=LEANIN_PROC_SUPPLIED|" C9)"
  record_is "$(fields_of "$rec")" route case variable present value ||
    then_failed "C9: the replacement record has the wrong shape: $rec"
  bound_field pres present "$rec" "C9 replacement"
  bound_field val value "$rec" "C9 replacement"
  [ "$pres" = 1 ] || then_failed "C9: the supplied key was not present under exact replacement"
  [ "$val" = supplied-value ] ||
    then_failed "C9: the supplied key carried [$val] rather than supplied-value"

  rec="$(single_line "$out" "process|env|route=default|case=some|variable=LEANIN_PROC_SENTINEL|" C9)"
  [ "$rec" = "process|env|route=default|case=some|variable=LEANIN_PROC_SENTINEL|present=0|value=" ] ||
    then_failed "C9: the replacement child did not report the inherited sentinel absent: $rec"

  rec="$(single_line "$out" "process|env|route=default|case=dup|variable=LEANIN_PROC_DUP|" C9)"
  record_is "$(fields_of "$rec")" route case variable present value ||
    then_failed "C9: the duplicate-key record has the wrong shape: $rec"
  bound_field pres present "$rec" "C9 duplicate key"
  bound_field val value "$rec" "C9 duplicate key"
  [ "$pres" = 1 ] || then_failed "C9: the duplicate key was not present"
  [ "$val" = second ] ||
    then_failed "C9: the duplicate key carried [$val] rather than its last value second"

  # The six invalid inputs (three environment entries and NUL in file, argv element or cwd) are refused
  # locally; each record carries only the route, case and result fields, and the driver exits nonzero on a
  # spawn failure or a produced process.
  refusal_record "$out" default invalid-nul-key C9
  refusal_record "$out" default invalid-nul-value C9
  refusal_record "$out" default invalid-equals-key C9
  refusal_record "$out" default invalid-nul-file C9
  refusal_record "$out" default invalid-nul-argv C9
  refusal_record "$out" default invalid-nul-cwd C9

  rec="$(single_line "$out" "process|spawn|route=default|case=missing|" C9)"
  record_is "$(fields_of "$rec")" route case result status name ||
    then_failed "C9: the failed-spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "C9 failed spawn"
  bound_field stat status "$rec" "C9 failed spawn"
  bound_field name name "$rec" "C9 failed spawn"
  [ "$res" = spawnFailed ] ||
    then_failed "C9: a missing executable was not reported as a typed spawn failure: $rec"
  require_int "$stat" "C9 spawn-failure status"
  [ "$name" = /nonexistent/leanin-process-test-missing ] ||
    then_failed "C9: the spawn failure named [$name]"

  rec="$(single_line "$out" "process|spawn|route=default|case=valid|" C9)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "C9: the valid-spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "C9 valid spawn"
  bound_field pid pid "$rec" "C9 valid spawn"
  [ "$res" = ok ] || then_failed "C9: the valid child was not spawned after the failed spawn"
  require_decimal "$pid" "C9 valid spawn pid"

  rec="$(single_line "$out" "process|wait|route=default|case=valid|" C9)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "C9: the valid wait record has the wrong shape: $rec"
  bound_field res result "$rec" "C9 valid wait"
  bound_field stat status "$rec" "C9 valid wait"
  [ "$res" = exited ] || then_failed "C9: the valid child did not exit normally: $rec"
  [ "$stat" = 0 ] || then_failed "C9: the valid child exited [$stat]"

  rec="$(single_line "$out" "process|wait|route=default|case=exit|" C9)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "C9: the exit wait record has the wrong shape: $rec"
  bound_field res result "$rec" "C9 exit wait"
  bound_field stat status "$rec" "C9 exit wait"
  [ "$res" = exited ] || then_failed "C9: the exit child did not report a normal exit: $rec"
  [ "$stat" = 5 ] || then_failed "C9: the exit status was [$stat] rather than 5"

  rec="$(single_line "$out" "process|kill|route=default|case=signal|" C9)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "C9: the signal kill record has the wrong shape: $rec"
  bound_field sig signal "$rec" "C9 signal kill"
  bound_field res result "$rec" "C9 signal kill"
  [ "$sig" = 9 ] || then_failed "C9: the kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "C9: the kill was refused"

  rec="$(single_line "$out" "process|wait|route=default|case=signal|" C9)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "C9: the signal wait record has the wrong shape: $rec"
  bound_field res result "$rec" "C9 signal wait"
  bound_field sig signal "$rec" "C9 signal wait"
  [ "$res" = signalled ] || then_failed "C9: the child did not report a signal: $rec"
  [ "$sig" = 9 ] || then_failed "C9: the child reported signal [$sig]"

  n_missing="$(line_no "$out" "process|spawn|route=default|case=missing|")"
  n_valid="$(line_no "$out" "process|spawn|route=default|case=valid|")"
  n_exit="$(line_no "$out" "process|wait|route=default|case=exit|")"
  n_signal="$(line_no "$out" "process|wait|route=default|case=signal|")"
  n_valid_wait="$(line_no "$out" "process|wait|route=default|case=valid|")"
  n_inv_key="$(line_no "$out" "process|spawn|route=default|case=invalid-nul-key|")"
  n_inv_value="$(line_no "$out" "process|spawn|route=default|case=invalid-nul-value|")"
  n_inv_equals="$(line_no "$out" "process|spawn|route=default|case=invalid-equals-key|")"
  n_inv_file="$(line_no "$out" "process|spawn|route=default|case=invalid-nul-file|")"
  n_inv_argv="$(line_no "$out" "process|spawn|route=default|case=invalid-nul-argv|")"
  n_inv_cwd="$(line_no "$out" "process|spawn|route=default|case=invalid-nul-cwd|")"
  { [ "$n_inv_key" -lt "$n_missing" ] && [ "$n_inv_value" -lt "$n_missing" ] &&
      [ "$n_inv_equals" -lt "$n_missing" ] && [ "$n_inv_file" -lt "$n_missing" ] &&
      [ "$n_inv_argv" -lt "$n_missing" ] && [ "$n_inv_cwd" -lt "$n_missing" ]; } ||
    then_failed "C9: the refusal records did not all precede the failed spawn"
  { [ "$n_missing" -lt "$n_valid" ] && [ "$n_valid" -lt "$n_exit" ] && [ "$n_exit" -lt "$n_signal" ]; } ||
    then_failed "C9: the failed spawn, valid child, exit child and signal child did not appear in that order"
  [ "$n_valid" -lt "$n_valid_wait" ] ||
    then_failed "C9: the valid spawn did not precede its own wait"
}

c8() {
  local out="$tmp/c8.out" err="$tmp/c8.err" rc rec
  local route kase res pid attempt sig message
  local w_staged w_reached w_cancel w_released w_spawn w_kill w_wait w_release
  local c_spawn c_kill c_wait c_release

  bounded "$SELF" c8 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status C8 "$rc" "$out" "$err"

  # Window phase — the gate handshake frames the cancellation window.
  rec="$(single_line "$out" "process|gate|route=default|case=window|staged=" C8)"
  record_is "$(fields_of "$rec")" route case staged ||
    then_failed "C8: the window staged gate record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 window staged gate"
  bound_field kase case "$rec" "C8 window staged gate"
  bound_field res staged "$rec" "C8 window staged gate"
  [ "$route" = default ] || then_failed "C8: the window staged gate record names route [$route]"
  [ "$kase" = window ] || then_failed "C8: the window staged gate record names case [$kase]"
  [ "$res" = 1 ] || then_failed "C8: the window gate was not staged: $rec"

  rec="$(single_line "$out" "process|gate|route=default|case=window|reached=" C8)"
  record_is "$(fields_of "$rec")" route case reached ||
    then_failed "C8: the window reached gate record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 window reached gate"
  bound_field kase case "$rec" "C8 window reached gate"
  bound_field res reached "$rec" "C8 window reached gate"
  [ "$route" = default ] || then_failed "C8: the window reached gate record names route [$route]"
  [ "$kase" = window ] || then_failed "C8: the window reached gate record names case [$kase]"
  [ "$res" = 1 ] ||
    then_failed "C8: the spawn-delivery continuation did not park at the staged gate: $rec"

  rec="$(single_line "$out" "process|cancel|route=default|case=window|" C8)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "C8: the window cancel record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 window cancel"
  bound_field kase case "$rec" "C8 window cancel"
  bound_field res result "$rec" "C8 window cancel"
  [ "$route" = default ] || then_failed "C8: the window cancel record names route [$route]"
  [ "$kase" = window ] || then_failed "C8: the window cancel record names case [$kase]"
  [ "$res" = submitted ] || then_failed "C8: the window cancel was not submitted: $rec"

  rec="$(single_line "$out" "process|gate|route=default|case=window|released=" C8)"
  record_is "$(fields_of "$rec")" route case released ||
    then_failed "C8: the window released gate record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 window released gate"
  bound_field kase case "$rec" "C8 window released gate"
  bound_field res released "$rec" "C8 window released gate"
  [ "$route" = default ] || then_failed "C8: the window released gate record names route [$route]"
  [ "$kase" = window ] || then_failed "C8: the window released gate record names case [$kase]"
  [ "$res" = 1 ] || then_failed "C8: the window gate was not released: $rec"

  rec="$(single_line "$out" "process|spawn|route=default|case=window|" C8)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "C8: the window spawn record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 window spawn"
  bound_field kase case "$rec" "C8 window spawn"
  bound_field res result "$rec" "C8 window spawn"
  bound_field pid pid "$rec" "C8 window spawn"
  [ "$route" = default ] || then_failed "C8: the window spawn record names route [$route]"
  [ "$kase" = window ] || then_failed "C8: the window spawn record names case [$kase]"
  [ "$res" = ok ] ||
    then_failed "C8: the window spawn did not deliver a handle after the cancel: $rec"
  require_decimal "$pid" "C8 window spawn pid"

  rec="$(single_line "$out" "process|kill|route=default|case=window|" C8)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "C8: the window kill record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 window kill"
  bound_field kase case "$rec" "C8 window kill"
  bound_field sig signal "$rec" "C8 window kill"
  bound_field res result "$rec" "C8 window kill"
  [ "$route" = default ] || then_failed "C8: the window kill record names route [$route]"
  [ "$kase" = window ] || then_failed "C8: the window kill record names case [$kase]"
  [ "$sig" = 9 ] || then_failed "C8: the window kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "C8: the window kill was refused: $rec"

  rec="$(single_line "$out" "process|wait|route=default|case=window|" C8)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "C8: the window wait record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 window wait"
  bound_field kase case "$rec" "C8 window wait"
  bound_field res result "$rec" "C8 window wait"
  bound_field sig signal "$rec" "C8 window wait"
  [ "$route" = default ] || then_failed "C8: the window wait record names route [$route]"
  [ "$kase" = window ] || then_failed "C8: the window wait record names case [$kase]"
  [ "$res" = signalled ] ||
    then_failed "C8: the window child did not report a signal termination: $rec"
  [ "$sig" = 9 ] || then_failed "C8: the window child reported signal [$sig]"

  rec="$(single_line "$out" "process|release|route=default|case=window|" C8)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "C8: the window release record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 window release"
  bound_field kase case "$rec" "C8 window release"
  bound_field attempt attempt "$rec" "C8 window release"
  bound_field res result "$rec" "C8 window release"
  [ "$route" = default ] || then_failed "C8: the window release record names route [$route]"
  [ "$kase" = window ] || then_failed "C8: the window release record names case [$kase]"
  [ "$res" = ok ] || then_failed "C8: the window release did not succeed: $rec"
  require_decimal "$attempt" "C8 window release attempt"
  { [ "$attempt" -ge 1 ] && [ "$attempt" -le 64 ]; } ||
    then_failed "C8: the window release attempt count [$attempt] is outside 1..64"
  if grep -q -E '^process\|release\|route=default\|case=window\|.*message=Io: child process cleanup for pid ' "$out"; then
    then_failed "C8: a window release refusal carried the cleanup-only wording where the caller-owned child was delivered: $(grep -m1 -E '^process\|release\|route=default\|case=window\|' "$out")"
  fi

  # Control phase — the gate unstaged, the same record kinds parsed by the same detectors.
  rec="$(single_line "$out" "process|spawn|route=default|case=control|" C8)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "C8: the control spawn record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 control spawn"
  bound_field kase case "$rec" "C8 control spawn"
  bound_field res result "$rec" "C8 control spawn"
  bound_field pid pid "$rec" "C8 control spawn"
  [ "$route" = default ] || then_failed "C8: the control spawn record names route [$route]"
  [ "$kase" = control ] || then_failed "C8: the control spawn record names case [$kase]"
  [ "$res" = ok ] || then_failed "C8: the control child was not spawned: $rec"
  require_decimal "$pid" "C8 control spawn pid"

  rec="$(single_line "$out" "process|kill|route=default|case=control|" C8)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "C8: the control kill record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 control kill"
  bound_field kase case "$rec" "C8 control kill"
  bound_field sig signal "$rec" "C8 control kill"
  bound_field res result "$rec" "C8 control kill"
  [ "$route" = default ] || then_failed "C8: the control kill record names route [$route]"
  [ "$kase" = control ] || then_failed "C8: the control kill record names case [$kase]"
  [ "$sig" = 9 ] || then_failed "C8: the control kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "C8: the control kill was refused: $rec"

  rec="$(single_line "$out" "process|wait|route=default|case=control|" C8)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "C8: the control wait record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 control wait"
  bound_field kase case "$rec" "C8 control wait"
  bound_field res result "$rec" "C8 control wait"
  bound_field sig signal "$rec" "C8 control wait"
  [ "$route" = default ] || then_failed "C8: the control wait record names route [$route]"
  [ "$kase" = control ] || then_failed "C8: the control wait record names case [$kase]"
  [ "$res" = signalled ] ||
    then_failed "C8: the control child did not report a signal termination: $rec"
  [ "$sig" = 9 ] || then_failed "C8: the control child reported signal [$sig]"

  rec="$(single_line "$out" "process|release|route=default|case=control|" C8)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "C8: the control release record has the wrong shape: $rec"
  bound_field route route "$rec" "C8 control release"
  bound_field kase case "$rec" "C8 control release"
  bound_field attempt attempt "$rec" "C8 control release"
  bound_field res result "$rec" "C8 control release"
  [ "$route" = default ] || then_failed "C8: the control release record names route [$route]"
  [ "$kase" = control ] || then_failed "C8: the control release record names case [$kase]"
  [ "$res" = ok ] || then_failed "C8: the control release did not succeed: $rec"
  require_decimal "$attempt" "C8 control release attempt"
  { [ "$attempt" -ge 1 ] && [ "$attempt" -le 64 ]; } ||
    then_failed "C8: the control release attempt count [$attempt] is outside 1..64"

  if grep -q -E '^process\|gate\|route=default\|case=control\|' "$out"; then
    then_failed "C8: a control-phase gate record appeared with the gate unstaged: $(grep -m1 -E '^process\|gate\|route=default\|case=control\|' "$out")"
  fi

  w_staged="$(line_no "$out" "process|gate|route=default|case=window|staged=")"
  w_reached="$(line_no "$out" "process|gate|route=default|case=window|reached=")"
  w_cancel="$(line_no "$out" "process|cancel|route=default|case=window|")"
  w_released="$(line_no "$out" "process|gate|route=default|case=window|released=")"
  w_spawn="$(line_no "$out" "process|spawn|route=default|case=window|")"
  w_kill="$(line_no "$out" "process|kill|route=default|case=window|")"
  w_wait="$(line_no "$out" "process|wait|route=default|case=window|")"
  w_release="$(line_no "$out" "process|release|route=default|case=window|")"
  c_spawn="$(line_no "$out" "process|spawn|route=default|case=control|")"
  c_kill="$(line_no "$out" "process|kill|route=default|case=control|")"
  c_wait="$(line_no "$out" "process|wait|route=default|case=control|")"
  c_release="$(line_no "$out" "process|release|route=default|case=control|")"
  { [ "$w_staged" -lt "$w_reached" ] && [ "$w_reached" -lt "$w_cancel" ] &&
      [ "$w_cancel" -lt "$w_released" ] && [ "$w_released" -lt "$w_spawn" ] &&
      [ "$w_spawn" -lt "$w_kill" ] && [ "$w_kill" -lt "$w_wait" ] &&
      [ "$w_wait" -lt "$w_release" ]; } ||
    then_failed "C8: the window records did not follow staged, reached, cancel, released, spawn, kill, wait, release"
  { [ "$w_release" -lt "$c_spawn" ] && [ "$c_spawn" -lt "$c_kill" ] &&
      [ "$c_kill" -lt "$c_wait" ] && [ "$c_wait" -lt "$c_release" ]; } ||
    then_failed "C8: the control records did not follow the window phase as spawn, kill, wait, release"

  line_count_is "$out" 12 C8
}

# --- pinned-process scenarios --------------------------------------------------------------------

pp1() {
  local out="$tmp/pp1.out" err="$tmp/pp1.err" rc rec
  local route kase res pid lane bytes accepted message present tid
  local n_owner_spawn n_write n_out n_err n_close n_wait n_nocap n_nocar n_pump_before
  local n_ctrl_spawn n_ctrl_wait n_pump_after n_nul

  bounded "$SELF" p1 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status PP1 "$rc" "$out" "$err"
  line_count_is "$out" 13 PP1

  rec="$(single_line "$out" "process|spawn|route=pinned|case=owner|" PP1)"
  record_is "$(fields_of "$rec")" route case result pid lane ||
    then_failed "PP1: the owner spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1 owner spawn"
  bound_field pid pid "$rec" "PP1 owner spawn"
  bound_field lane lane "$rec" "PP1 owner spawn"
  [ "$res" = ok ] || then_failed "PP1: the owner-lane pinned launch did not succeed: $rec"
  require_decimal "$pid" "PP1 owner spawn pid"
  require_decimal "$lane" "PP1 owner spawn lane"

  rec="$(single_line "$out" "process|stdio|route=pinned|case=owner-roundtrip|op=write|channel=stdin|" PP1)"
  record_is "$(fields_of "$rec")" route case op channel bytes accepted ||
    then_failed "PP1: the owner stdin write record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "PP1 owner stdin write"
  bound_field accepted accepted "$rec" "PP1 owner stdin write"
  require_hex_chunk "$bytes" "PP1 stdin payload" "$rec"
  [ "$bytes" = "$PAYLOAD_HEX" ] ||
    then_failed "PP1: the stdin write reported bytes [$bytes] rather than the payload"
  [ "$accepted" = 32 ] || then_failed "PP1: the stdin write accepted [$accepted] bytes"

  rec="$(single_line "$out" "process|stdio|route=pinned|case=owner-roundtrip|op=bytes|channel=stdout|" PP1)"
  record_is "$(fields_of "$rec")" route case op channel bytes ||
    then_failed "PP1: the owner stdout bytes record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "PP1 owner stdout bytes"
  require_hex_chunk "$bytes" "PP1 stdout bytes" "$rec"
  [ "$bytes" = "$PAYLOAD_HEX" ] ||
    then_failed "PP1: stdout delivered [$bytes] rather than the bytes written to stdin"

  rec="$(single_line "$out" "process|stdio|route=pinned|case=owner-roundtrip|op=bytes|channel=stderr|" PP1)"
  record_is "$(fields_of "$rec")" route case op channel bytes ||
    then_failed "PP1: the owner stderr bytes record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "PP1 owner stderr bytes"
  require_hex_chunk "$bytes" "PP1 stderr bytes" "$rec"
  [ "$bytes" = "$BANNER_HEX" ] ||
    then_failed "PP1: stderr delivered [$bytes] rather than the banner"

  rec="$(single_line "$out" "process|stdio|route=pinned|case=owner-roundtrip|op=close|channel=stdin|" PP1)"
  record_is "$(fields_of "$rec")" route case op channel result ||
    then_failed "PP1: the owner stdin close record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1 owner stdin close"
  [ "$res" = ok ] || then_failed "PP1: closing the born-pinned stdin was refused"

  rec="$(single_line "$out" "process|wait|route=pinned|case=owner|" PP1)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "PP1: the owner wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1 owner wait"
  bound_field accepted status "$rec" "PP1 owner wait"
  [ "$res" = exited ] || then_failed "PP1: the owner child did not exit normally: $rec"
  [ "$accepted" = 0 ] || then_failed "PP1: the owner child exited [$accepted]"

  rec="$(single_line "$out" "process|spawn|route=pinned|case=no-capability|" PP1)"
  record_is "$(fields_of "$rec")" route case result message ||
    then_failed "PP1: the no-capability refusal has the wrong shape: $rec"
  bound_field res result "$rec" "PP1 no-capability refusal"
  bound_field message message "$rec" "PP1 no-capability refusal"
  [ "$res" = refused ] || then_failed "PP1: the no-capability attempt was not refused: $rec"
  [ "$message" = "Process.spawnPinned: pinned spawn requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop" ] ||
    then_failed "PP1: the no-capability refusal wording was [$message]"

  rec="$(single_line "$out" "process|spawn|route=pinned|case=no-carrier-loop|" PP1)"
  record_is "$(fields_of "$rec")" route case result message ||
    then_failed "PP1: the no-carrier-loop refusal has the wrong shape: $rec"
  bound_field res result "$rec" "PP1 no-carrier-loop refusal"
  bound_field message message "$rec" "PP1 no-carrier-loop refusal"
  [ "$res" = refused ] || then_failed "PP1: the no-carrier-loop attempt was not refused: $rec"
  [ "$message" = "Process.spawnPinned: pinned spawn requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn" ] ||
    then_failed "PP1: the no-carrier-loop refusal wording was [$message]"

  rec="$(single_line "$out" "process|pump|case=no-carrier-loop|" PP1)"
  record_is "$(fields_of "$rec")" case present tid ||
    then_failed "PP1: the pump observation after the no-carrier-loop refusal has the wrong shape: $rec"
  bound_field present present "$rec" "PP1 pump observation"
  bound_field tid tid "$rec" "PP1 pump observation"
  [ "$present" = 0 ] ||
    then_failed "PP1: the no-carrier-loop refusal published a default pump: $rec"
  [ "$tid" = none ] ||
    then_failed "PP1: the pump observation names a thread after the no-carrier-loop refusal: $rec"

  rec="$(single_line "$out" "process|spawn|route=default|case=pump-control|" PP1)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "PP1: the pump-control spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1 pump-control spawn"
  bound_field pid pid "$rec" "PP1 pump-control spawn"
  [ "$res" = ok ] || then_failed "PP1: the pump-control child was not spawned: $rec"
  require_decimal "$pid" "PP1 pump-control spawn pid"

  rec="$(single_line "$out" "process|wait|route=default|case=pump-control|" PP1)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "PP1: the pump-control wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1 pump-control wait"
  bound_field accepted status "$rec" "PP1 pump-control wait"
  [ "$res" = exited ] || then_failed "PP1: the pump-control child did not exit normally: $rec"
  [ "$accepted" = 0 ] || then_failed "PP1: the pump-control child exited [$accepted]"

  rec="$(single_line "$out" "process|pump|case=pump-control|" PP1)"
  record_is "$(fields_of "$rec")" case present tid ||
    then_failed "PP1: the pump-control observation has the wrong shape: $rec"
  bound_field present present "$rec" "PP1 pump-control observation"
  bound_field tid tid "$rec" "PP1 pump-control observation"
  [ "$present" = 1 ] ||
    then_failed "PP1: the default-route control spawn did not publish a pump thread: $rec"
  require_decimal "$tid" "PP1 pump-control thread id"

  rec="$(single_line "$out" "process|spawn|route=pinned|case=nul-file|" PP1)"
  record_is "$(fields_of "$rec")" route case result message ||
    then_failed "PP1: the NUL-file refusal has the wrong shape: $rec"
  bound_field res result "$rec" "PP1 NUL-file refusal"
  bound_field message message "$rec" "PP1 NUL-file refusal"
  [ "$res" = refused ] || then_failed "PP1: the NUL-file attempt was not refused: $rec"
  [ "$message" = "Process.spawnPinned: the executable path contains a NUL byte" ] ||
    then_failed "PP1: the NUL-file refusal wording was [$message]"

  n_owner_spawn="$(line_no "$out" "process|spawn|route=pinned|case=owner|")"
  n_write="$(line_no "$out" "process|stdio|route=pinned|case=owner-roundtrip|op=write|channel=stdin|")"
  n_out="$(line_no "$out" "process|stdio|route=pinned|case=owner-roundtrip|op=bytes|channel=stdout|")"
  n_err="$(line_no "$out" "process|stdio|route=pinned|case=owner-roundtrip|op=bytes|channel=stderr|")"
  n_close="$(line_no "$out" "process|stdio|route=pinned|case=owner-roundtrip|op=close|channel=stdin|")"
  n_wait="$(line_no "$out" "process|wait|route=pinned|case=owner|")"
  n_nocap="$(line_no "$out" "process|spawn|route=pinned|case=no-capability|")"
  n_nocar="$(line_no "$out" "process|spawn|route=pinned|case=no-carrier-loop|")"
  n_pump_before="$(line_no "$out" "process|pump|case=no-carrier-loop|")"
  n_ctrl_spawn="$(line_no "$out" "process|spawn|route=default|case=pump-control|")"
  n_ctrl_wait="$(line_no "$out" "process|wait|route=default|case=pump-control|")"
  n_pump_after="$(line_no "$out" "process|pump|case=pump-control|")"
  n_nul="$(line_no "$out" "process|spawn|route=pinned|case=nul-file|")"
  { [ "$n_owner_spawn" -lt "$n_write" ] && [ "$n_write" -lt "$n_out" ] &&
      [ "$n_out" -lt "$n_err" ] && [ "$n_err" -lt "$n_close" ] &&
      [ "$n_close" -lt "$n_wait" ] && [ "$n_wait" -lt "$n_nocap" ] &&
      [ "$n_nocap" -lt "$n_nocar" ] && [ "$n_nocar" -lt "$n_pump_before" ] &&
      [ "$n_pump_before" -lt "$n_ctrl_spawn" ] && [ "$n_ctrl_spawn" -lt "$n_ctrl_wait" ] &&
      [ "$n_ctrl_wait" -lt "$n_pump_after" ] && [ "$n_pump_after" -lt "$n_nul" ]; } ||
    then_failed "PP1: the records did not follow spawn, stdio round-trip, wait, the refusals and the pump control"
}

pp1b() {
  local out="$tmp/pp1b.out" err="$tmp/pp1b.err" rc rec
  local route kase res pid owner_lane bytes accepted message expected
  local n_spawn n_refuse n_owner_write n_close n_wait

  bounded "$SELF" p1b "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status PP1B "$rc" "$out" "$err"
  line_count_is "$out" 5 PP1B

  rec="$(single_line "$out" "process|spawn|route=pinned|case=owner|" PP1B)"
  record_is "$(fields_of "$rec")" route case result pid lane ||
    then_failed "PP1B: the owner spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1B owner spawn"
  bound_field pid pid "$rec" "PP1B owner spawn"
  bound_field owner_lane lane "$rec" "PP1B owner spawn"
  [ "$res" = ok ] || then_failed "PP1B: the pinned echo child was not spawned: $rec"
  require_decimal "$pid" "PP1B spawn pid"
  require_decimal "$owner_lane" "PP1B owner lane"
  [ "$owner_lane" != 1 ] ||
    then_failed "PP1B: the spawn record named the off-owner worker 1 as the owner lane"

  rec="$(single_line "$out" "process|stdio|route=pinned|case=off-owner-send|op=write|channel=stdin|" PP1B)"
  record_is "$(fields_of "$rec")" route case op channel result message ||
    then_failed "PP1B: the off-owner refusal record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1B off-owner refusal"
  bound_field message message "$rec" "PP1B off-owner refusal"
  [ "$res" = refused ] ||
    then_failed "PP1B: the off-owner send was not refused: $rec"
  expected="Io.Conn.send: the step is firing on worker 1, not the connection's owner worker $owner_lane (or it is on another executor); run the operation on the connection's owner lane"
  [ "$message" = "$expected" ] ||
    then_failed "PP1B: the off-owner refusal was [$message] rather than [$expected]"

  rec="$(single_line "$out" "process|stdio|route=pinned|case=owner-send|op=write|channel=stdin|" PP1B)"
  record_is "$(fields_of "$rec")" route case op channel bytes accepted ||
    then_failed "PP1B: the owner-side write record has the wrong shape: $rec"
  bound_field bytes bytes "$rec" "PP1B owner-side write"
  bound_field accepted accepted "$rec" "PP1B owner-side write"
  require_hex_chunk "$bytes" "PP1B owner-side payload" "$rec"
  [ "$bytes" = "$PAYLOAD_HEX" ] ||
    then_failed "PP1B: the owner-side write reported bytes [$bytes] rather than the payload"
  [ "$accepted" = 32 ] ||
    then_failed "PP1B: the owner-side write accepted [$accepted] bytes"

  rec="$(single_line "$out" "process|stdio|route=pinned|case=owner-send|op=close|channel=stdin|" PP1B)"
  record_is "$(fields_of "$rec")" route case op channel result ||
    then_failed "PP1B: the owner-side close record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1B owner-side close"
  [ "$res" = ok ] || then_failed "PP1B: closing the born-pinned stdin was refused"

  rec="$(single_line "$out" "process|wait|route=pinned|case=owner|" PP1B)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "PP1B: the owner wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1B owner wait"
  bound_field accepted status "$rec" "PP1B owner wait"
  [ "$res" = exited ] || then_failed "PP1B: the owner child did not exit normally: $rec"
  [ "$accepted" = 0 ] || then_failed "PP1B: the owner child exited [$accepted]"

  n_spawn="$(line_no "$out" "process|spawn|route=pinned|case=owner|")"
  n_refuse="$(line_no "$out" "process|stdio|route=pinned|case=off-owner-send|")"
  n_owner_write="$(line_no "$out" "process|stdio|route=pinned|case=owner-send|op=write|channel=stdin|")"
  n_close="$(line_no "$out" "process|stdio|route=pinned|case=owner-send|op=close|channel=stdin|")"
  n_wait="$(line_no "$out" "process|wait|route=pinned|case=owner|")"
  { [ "$n_spawn" -lt "$n_refuse" ] && [ "$n_refuse" -lt "$n_owner_write" ] &&
      [ "$n_owner_write" -lt "$n_close" ] && [ "$n_close" -lt "$n_wait" ]; } ||
    then_failed "PP1B: the records did not follow spawn, off-owner refusal, owner write, close and wait"
}

pp1c() {
  local out="$tmp/pp1c.out" err="$tmp/pp1c.err" rc rec
  local route kase res pid owner_lane wait_lane waiter status
  local n_spawn1 n_wait1 n_spawn2 n_wait2 n_ctrl_spawn n_ctrl_wait

  bounded "$SELF" p1c "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status PP1C "$rc" "$out" "$err"
  line_count_is "$out" 6 PP1C

  # Phase 1 — the owner-lane waiter's wake resumes on the owner lane.
  rec="$(single_line "$out" "process|spawn|route=pinned|case=owner-lane|" PP1C)"
  record_is "$(fields_of "$rec")" route case result pid lane ||
    then_failed "PP1C: the owner-lane pinned spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1C owner-lane pinned spawn"
  bound_field pid pid "$rec" "PP1C owner-lane pinned spawn"
  bound_field owner_lane lane "$rec" "PP1C owner-lane pinned spawn"
  [ "$res" = ok ] || then_failed "PP1C: the owner-lane child was not spawned: $rec"
  require_decimal "$pid" "PP1C owner-lane pinned spawn pid"
  require_decimal "$owner_lane" "PP1C owner lane"
  [ "$owner_lane" = 0 ] || then_failed "PP1C: the owner-lane spawn recorded lane [$owner_lane] rather than 0"

  rec="$(single_line "$out" "process|wait|route=pinned|case=owner-lane|" PP1C)"
  record_is "$(fields_of "$rec")" route case result status lane waiter ||
    then_failed "PP1C: the owner-lane wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1C owner-lane wait"
  bound_field status status "$rec" "PP1C owner-lane wait"
  bound_field wait_lane lane "$rec" "PP1C owner-lane wait"
  bound_field waiter waiter "$rec" "PP1C owner-lane wait"
  [ "$res" = exited ] || then_failed "PP1C: the owner-lane child did not exit normally: $rec"
  [ "$status" = 0 ] || then_failed "PP1C: the owner-lane child exited [$status] rather than 0"
  require_decimal "$wait_lane" "PP1C owner-lane wait lane"
  [ "$wait_lane" = "$owner_lane" ] ||
    then_failed "PP1C: the wake resumed on lane [$wait_lane] rather than the spawn lane [$owner_lane]"
  require_decimal "$waiter" "PP1C owner-lane waiter"
  [ "$waiter" = 0 ] || then_failed "PP1C: the owner-lane wait named waiter lane [$waiter] rather than 0"

  # Phase 2 — the waiter fires on worker 1 while the wake's owner lane is worker 0.
  rec="$(single_line "$out" "process|spawn|route=pinned|case=off-owner-waiter|" PP1C)"
  record_is "$(fields_of "$rec")" route case result pid lane ||
    then_failed "PP1C: the off-owner-waiter pinned spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1C off-owner-waiter pinned spawn"
  bound_field pid pid "$rec" "PP1C off-owner-waiter pinned spawn"
  bound_field owner_lane lane "$rec" "PP1C off-owner-waiter pinned spawn"
  [ "$res" = ok ] || then_failed "PP1C: the off-owner-waiter child was not spawned: $rec"
  require_decimal "$pid" "PP1C off-owner-waiter pinned spawn pid"
  require_decimal "$owner_lane" "PP1C off-owner-waiter owner lane"
  [ "$owner_lane" = 0 ] ||
    then_failed "PP1C: the off-owner-waiter spawn recorded lane [$owner_lane] rather than 0"

  rec="$(single_line "$out" "process|wait|route=pinned|case=off-owner-waiter|" PP1C)"
  record_is "$(fields_of "$rec")" route case result status lane waiter ||
    then_failed "PP1C: the off-owner-waiter wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1C off-owner-waiter wait"
  bound_field status status "$rec" "PP1C off-owner-waiter wait"
  bound_field wait_lane lane "$rec" "PP1C off-owner-waiter wait"
  bound_field waiter waiter "$rec" "PP1C off-owner-waiter wait"
  [ "$res" = exited ] || then_failed "PP1C: the off-owner-waiter child did not exit normally: $rec"
  [ "$status" = 0 ] || then_failed "PP1C: the off-owner-waiter child exited [$status] rather than 0"
  [ "$wait_lane" = "$owner_lane" ] ||
    then_failed "PP1C: the wake resumed on lane [$wait_lane] rather than the spawn lane [$owner_lane]"
  [ "$waiter" = 1 ] ||
    then_failed "PP1C: the off-owner wait named waiter lane [$waiter] rather than 1"
  [ "$wait_lane" != "$waiter" ] ||
    then_failed "PP1C: the off-owner wait's lane and waiter fields both name lane [$wait_lane], which does not distinguish the owner wake"

  # Phase 3 — the unpinned carrier-route control.
  rec="$(single_line "$out" "process|spawn|route=carrier|case=unpinned-control|" PP1C)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "PP1C: the unpinned control spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1C unpinned control spawn"
  bound_field pid pid "$rec" "PP1C unpinned control spawn"
  [ "$res" = ok ] || then_failed "PP1C: the unpinned control child was not spawned: $rec"
  require_decimal "$pid" "PP1C unpinned control spawn pid"

  rec="$(single_line "$out" "process|wait|route=carrier|case=unpinned-control|" PP1C)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "PP1C: the unpinned control wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP1C unpinned control wait"
  bound_field status status "$rec" "PP1C unpinned control wait"
  [ "$res" = exited ] || then_failed "PP1C: the unpinned control child did not exit normally: $rec"
  [ "$status" = 5 ] || then_failed "PP1C: the unpinned control child exited [$status] rather than 5"

  n_spawn1="$(line_no "$out" "process|spawn|route=pinned|case=owner-lane|")"
  n_wait1="$(line_no "$out" "process|wait|route=pinned|case=owner-lane|")"
  n_spawn2="$(line_no "$out" "process|spawn|route=pinned|case=off-owner-waiter|")"
  n_wait2="$(line_no "$out" "process|wait|route=pinned|case=off-owner-waiter|")"
  n_ctrl_spawn="$(line_no "$out" "process|spawn|route=carrier|case=unpinned-control|")"
  n_ctrl_wait="$(line_no "$out" "process|wait|route=carrier|case=unpinned-control|")"
  { [ "$n_spawn1" -lt "$n_wait1" ] && [ "$n_wait1" -lt "$n_spawn2" ] &&
      [ "$n_spawn2" -lt "$n_wait2" ] && [ "$n_wait2" -lt "$n_ctrl_spawn" ] &&
      [ "$n_ctrl_spawn" -lt "$n_ctrl_wait" ]; } ||
    then_failed "PP1C: the records did not follow owner-lane spawn and wait, off-owner-waiter spawn and wait, unpinned spawn and wait"
}

pp2() {
  local out="$tmp/pp2.out" err="$tmp/pp2.err" rc rec
  local route kase attempt res pid message cleanup_wording sig
  local n_submitted n_rel1 n_rel2 n_kill n_wait n_ctrl_rel cancel_releases

  bounded "$SELF" p2 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status PP2 "$rc" "$out" "$err"
  line_count_is "$out" 6 PP2

  rec="$(single_line "$out" "process|spawn|route=pinned|case=cancel|" PP2)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "PP2: the cancelled launch record has the wrong shape: $rec"
  bound_field res result "$rec" "PP2 cancelled launch"
  [ "$res" = submitted ] ||
    then_failed "PP2: the cancelled launch did not record its submission: $rec"

  rec="$(single_line "$out" "process|release|route=pinned|case=cancel|attempt=1|" PP2)"
  record_is "$(fields_of "$rec")" route case attempt result pid message ||
    then_failed "PP2: the first release refusal has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "PP2 first release"
  bound_field res result "$rec" "PP2 first release"
  bound_field pid pid "$rec" "PP2 first release"
  bound_field message message "$rec" "PP2 first release"
  [ "$attempt" = 1 ] || then_failed "PP2: the refusal did not name attempt 1"
  [ "$res" = refused ] ||
    then_failed "PP2: the release did not refuse while the cleanup-only child was unreaped: $rec"
  require_decimal "$pid" "PP2 release refusal pid"
  case "$message" in
  *"the loop still owns live child process"* | *"has not been delivered"*)
    then_failed "PP2: the release refusal used a caller-owned or awaiting-delivery wording: $rec"
    ;;
  esac
  cleanup_wording="Io: child process cleanup for pid $pid is in progress; retry after reap"
  case "$message" in
  "$cleanup_wording"*) : ;;
  *) then_failed "PP2: the release refusal does not carry the cleanup-only wording for pid $pid: $rec" ;;
  esac
  case "$message" in
  *"$pid"*) : ;;
  *) then_failed "PP2: the release refusal message does not name its pid: $rec" ;;
  esac

  rec="$(single_line "$out" "process|release|route=pinned|case=cancel|attempt=2|" PP2)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "PP2: the retried release record has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "PP2 retried release"
  bound_field res result "$rec" "PP2 retried release"
  [ "$attempt" = 2 ] || then_failed "PP2: the retry did not name attempt 2"
  [ "$res" = ok ] ||
    then_failed "PP2: the retried release did not succeed after reap: $rec"

  cancel_releases="$(grep -c -F "process|release|route=pinned|case=cancel|" "$out" || true)"
  [ "$cancel_releases" = 2 ] ||
    then_failed "PP2: expected exactly two cancellation release records, found $cancel_releases"
  if grep -q -E '^process\|(kill|wait)\|.*\|case=cancel\|' "$out"; then
    then_failed "PP2: a kill or wait record was emitted for the cancelled launch: $(cat "$out")"
  fi

  rec="$(single_line "$out" "process|kill|route=pinned|case=kill-control|" PP2)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "PP2: the kill-control kill record has the wrong shape: $rec"
  bound_field sig signal "$rec" "PP2 kill-control kill"
  bound_field res result "$rec" "PP2 kill-control kill"
  [ "$sig" = 9 ] || then_failed "PP2: the kill-control kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "PP2: the kill-control kill was refused: $rec"

  rec="$(single_line "$out" "process|wait|route=pinned|case=kill-control|" PP2)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "PP2: the kill-control wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP2 kill-control wait"
  bound_field sig signal "$rec" "PP2 kill-control wait"
  [ "$res" = signalled ] || then_failed "PP2: the kill-control child did not report a signal: $rec"
  [ "$sig" = 9 ] || then_failed "PP2: the kill-control child reported signal [$sig]"

  rec="$(single_line "$out" "process|release|route=pinned|case=kill-control|attempt=1|" PP2)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "PP2: the kill-control release record has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "PP2 kill-control release"
  bound_field res result "$rec" "PP2 kill-control release"
  [ "$attempt" = 1 ] || then_failed "PP2: the kill-control release did not name attempt 1"
  [ "$res" = ok ] || then_failed "PP2: the kill-control release did not succeed: $rec"

  n_submitted="$(line_no "$out" "process|spawn|route=pinned|case=cancel|")"
  n_rel1="$(line_no "$out" "process|release|route=pinned|case=cancel|attempt=1|")"
  n_rel2="$(line_no "$out" "process|release|route=pinned|case=cancel|attempt=2|")"
  n_kill="$(line_no "$out" "process|kill|route=pinned|case=kill-control|")"
  n_wait="$(line_no "$out" "process|wait|route=pinned|case=kill-control|")"
  n_ctrl_rel="$(line_no "$out" "process|release|route=pinned|case=kill-control|attempt=1|")"
  { [ "$n_submitted" -lt "$n_rel1" ] && [ "$n_rel1" -lt "$n_rel2" ] &&
      [ "$n_rel2" -lt "$n_kill" ] && [ "$n_kill" -lt "$n_wait" ] &&
      [ "$n_wait" -lt "$n_ctrl_rel" ]; } ||
    then_failed "PP2: the records did not follow submission, refused release, successful retry, kill, wait and release"
}

pp2b() {
  local out="$tmp/pp2b.out" err="$tmp/pp2b.err" rc rec
  local route kase res pid spawn_pid lane sig
  local n_spawn n_cancelled n_rel1 n_kill n_wait n_rel2

  bounded "$SELF" p2b "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status PP2B "$rc" "$out" "$err"
  line_count_is "$out" 6 PP2B

  rec="$(single_line "$out" "process|spawn|route=pinned|case=handle-cancel|" PP2B)"
  record_is "$(fields_of "$rec")" route case result pid lane ||
    then_failed "PP2B: the pinned spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "PP2B pinned spawn"
  bound_field spawn_pid pid "$rec" "PP2B pinned spawn"
  bound_field lane lane "$rec" "PP2B pinned spawn"
  [ "$res" = ok ] || then_failed "PP2B: the pinned block child was not spawned: $rec"
  require_decimal "$spawn_pid" "PP2B spawn pid"
  require_decimal "$lane" "PP2B spawn lane"

  rec="$(single_line "$out" "process|wait|route=pinned|case=wait-cancelled|" PP2B)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "PP2B: the cancelled wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP2B cancelled wait"
  [ "$res" = cancelled ] ||
    then_failed "PP2B: the parked wait was not recorded as cancelled: $rec"

  rec="$(single_line "$out" "process|release|route=pinned|case=live-after-cancel|attempt=1|" PP2B)"
  record_is "$(fields_of "$rec")" route case attempt result pid message ||
    then_failed "PP2B: the first release refusal has the wrong shape: $rec"
  bound_field res result "$rec" "PP2B first release"
  bound_field pid pid "$rec" "PP2B first release"
  bound_field message message "$rec" "PP2B first release"
  [ "$res" = refused ] ||
    then_failed "PP2B: the release did not refuse while the child was live: $rec"
  require_decimal "$pid" "PP2B release refusal pid"
  [ "$pid" = "$spawn_pid" ] ||
    then_failed "PP2B: the release refusal named pid [$pid] rather than the spawned [$spawn_pid]"
  case "$message" in
  *"child process cleanup for pid"* | *"is in progress; retry after reap"*)
    then_failed "PP2B: the release refusal used the cleanup-only near-miss wording: $rec"
    ;;
  esac
  [ "$message" = "Io: the loop still owns live child process $spawn_pid; kill it and await its termination (reaping) before releasing the loop" ] ||
    then_failed "PP2B: the release refusal did not carry the caller-owned wording for pid $spawn_pid: $rec"

  rec="$(single_line "$out" "process|kill|route=pinned|case=explicit|" PP2B)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "PP2B: the explicit kill record has the wrong shape: $rec"
  bound_field sig signal "$rec" "PP2B explicit kill"
  bound_field res result "$rec" "PP2B explicit kill"
  [ "$sig" = 9 ] || then_failed "PP2B: the explicit kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "PP2B: the explicit kill was refused: $rec"

  rec="$(single_line "$out" "process|wait|route=pinned|case=after-kill|" PP2B)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "PP2B: the wait after kill record has the wrong shape: $rec"
  bound_field res result "$rec" "PP2B wait after kill"
  bound_field sig signal "$rec" "PP2B wait after kill"
  [ "$res" = signalled ] || then_failed "PP2B: the child did not report a signal after kill: $rec"
  [ "$sig" = 9 ] || then_failed "PP2B: the child reported signal [$sig]"

  rec="$(single_line "$out" "process|release|route=pinned|case=live-after-cancel|attempt=2|" PP2B)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "PP2B: the retried release record has the wrong shape: $rec"
  bound_field res result "$rec" "PP2B retried release"
  [ "$res" = ok ] || then_failed "PP2B: the retried release did not succeed: $rec"

  n_spawn="$(line_no "$out" "process|spawn|route=pinned|case=handle-cancel|")"
  n_cancelled="$(line_no "$out" "process|wait|route=pinned|case=wait-cancelled|")"
  n_rel1="$(line_no "$out" "process|release|route=pinned|case=live-after-cancel|attempt=1|")"
  n_kill="$(line_no "$out" "process|kill|route=pinned|case=explicit|")"
  n_wait="$(line_no "$out" "process|wait|route=pinned|case=after-kill|")"
  n_rel2="$(line_no "$out" "process|release|route=pinned|case=live-after-cancel|attempt=2|")"
  { [ "$n_spawn" -lt "$n_cancelled" ] && [ "$n_cancelled" -lt "$n_rel1" ] &&
      [ "$n_rel1" -lt "$n_kill" ] && [ "$n_kill" -lt "$n_wait" ] &&
      [ "$n_wait" -lt "$n_rel2" ]; } ||
    then_failed "PP2B: the records did not follow spawn, cancelled wait, refused release, kill, wait and successful release"
}

pp3() {
  local out="$tmp/pp3.out" err="$tmp/pp3.err" rc rec
  local route kase res pid lane bytes accepted message status write_bytes out_bytes
  local n_spawn_p n_serve_p n_write n_out n_close n_wait
  local n_spawn_b n_serve_b n_close_b n_wait_b
  local n_spawn_d n_serve_d n_wait_d

  bounded "$SELF" pp3 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status PP3 "$rc" "$out" "$err"
  line_count_is "$out" 13 PP3

  # Phase 1 — promotion of a spawn-created carrier-route end before first I/O.
  rec="$(single_line "$out" "process|spawn|route=carrier|case=promote|" PP3)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "PP3: the promote spawn record has the wrong shape: $rec"
  bound_field route route "$rec" "PP3 promote spawn"
  bound_field kase case "$rec" "PP3 promote spawn"
  bound_field res result "$rec" "PP3 promote spawn"
  bound_field pid pid "$rec" "PP3 promote spawn"
  [ "$route" = carrier ] || then_failed "PP3: the promote spawn record names route [$route]"
  [ "$kase" = promote ] || then_failed "PP3: the promote spawn record names case [$kase]"
  [ "$res" = ok ] || then_failed "PP3: the promote child was not spawned: $rec"
  require_decimal "$pid" "PP3 promote spawn pid"

  rec="$(single_line "$out" "process|serve|route=carrier|case=promote|" PP3)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "PP3: the promote serve record has the wrong shape: $rec"
  bound_field route route "$rec" "PP3 promote serve"
  bound_field kase case "$rec" "PP3 promote serve"
  bound_field res result "$rec" "PP3 promote serve"
  [ "$route" = carrier ] || then_failed "PP3: the promote serve record names route [$route]"
  [ "$kase" = promote ] || then_failed "PP3: the promote serve record names case [$kase]"
  [ "$res" = ok ] || then_failed "PP3: the spawn-created carrier-route end was not promoted: $rec"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=promote|op=write|channel=stdin|" PP3)"
  record_is "$(fields_of "$rec")" route case op channel bytes accepted ||
    then_failed "PP3: the promote stdin write record has the wrong shape: $rec"
  bound_field write_bytes bytes "$rec" "PP3 promote stdin write"
  bound_field accepted accepted "$rec" "PP3 promote stdin write"
  require_hex_chunk "$write_bytes" "PP3 promote stdin payload" "$rec"
  [ "$write_bytes" = "$PAYLOAD_HEX" ] ||
    then_failed "PP3: the promote stdin write reported bytes [$write_bytes] rather than the payload"
  [ "$accepted" = 32 ] || then_failed "PP3: the promote stdin write accepted [$accepted] bytes"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=promote|op=bytes|channel=stdout|" PP3)"
  record_is "$(fields_of "$rec")" route case op channel bytes ||
    then_failed "PP3: the promote stdout bytes record has the wrong shape: $rec"
  bound_field out_bytes bytes "$rec" "PP3 promote stdout bytes"
  require_hex_chunk "$out_bytes" "PP3 promote stdout bytes" "$rec"
  [ "$out_bytes" = "$write_bytes" ] ||
    then_failed "PP3: the promoted stdout delivered [$out_bytes] rather than the bytes written to stdin [$write_bytes]"

  rec="$(single_line "$out" "process|stdio|route=carrier|case=promote|op=close|channel=stdin|" PP3)"
  record_is "$(fields_of "$rec")" route case op channel result ||
    then_failed "PP3: the promote stdin close record has the wrong shape: $rec"
  bound_field res result "$rec" "PP3 promote stdin close"
  [ "$res" = ok ] || then_failed "PP3: closing the promoted child's stdin was refused"

  rec="$(single_line "$out" "process|wait|route=carrier|case=promote|" PP3)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "PP3: the promote wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP3 promote wait"
  bound_field status status "$rec" "PP3 promote wait"
  [ "$res" = exited ] || then_failed "PP3: the promote child did not exit normally: $rec"
  [ "$status" = 0 ] || then_failed "PP3: the promote child exited [$status]"

  # Phase 2 — a born-pinned end refuses servePinned and stays usable.
  rec="$(single_line "$out" "process|spawn|route=pinned|case=pinned-refusal|" PP3)"
  record_is "$(fields_of "$rec")" route case result pid lane ||
    then_failed "PP3: the born-pinned spawn record has the wrong shape: $rec"
  bound_field route route "$rec" "PP3 born-pinned spawn"
  bound_field kase case "$rec" "PP3 born-pinned spawn"
  bound_field res result "$rec" "PP3 born-pinned spawn"
  bound_field pid pid "$rec" "PP3 born-pinned spawn"
  bound_field lane lane "$rec" "PP3 born-pinned spawn"
  [ "$route" = pinned ] || then_failed "PP3: the born-pinned spawn record names route [$route]"
  [ "$kase" = pinned-refusal ] || then_failed "PP3: the born-pinned spawn record names case [$kase]"
  [ "$res" = ok ] || then_failed "PP3: the born-pinned echo child was not spawned: $rec"
  require_decimal "$pid" "PP3 born-pinned spawn pid"
  require_decimal "$lane" "PP3 born-pinned spawn lane"

  rec="$(single_line "$out" "process|serve|route=pinned|case=pinned-refusal|" PP3)"
  record_is "$(fields_of "$rec")" route case result message ||
    then_failed "PP3: the born-pinned serve record has the wrong shape: $rec"
  bound_field res result "$rec" "PP3 born-pinned serve"
  bound_field message message "$rec" "PP3 born-pinned serve"
  [ "$res" = refused ] ||
    then_failed "PP3: serving a born-pinned end was not refused: $rec"
  [ "$message" = "Conn.servePinned: the connection was constructed on a pinned owner route (a group listener, a pinned connect, or a born-pinned process's stdio end), so this wrapper does not install its owner route; serve group-listener, pinned-connect and born-pinned stdio connections through their existing serving route instead" ] ||
    then_failed "PP3: the born-pinned refusal wording was [$message]"
  if grep -q -E '^process\|stdio\|route=pinned\|case=pinned-refusal\|op=(write|bytes)\|' "$out"; then
    then_failed "PP3: a body byte record appeared after the refused born-pinned serve: $(cat "$out")"
  fi

  rec="$(single_line "$out" "process|stdio|route=pinned|case=pinned-refusal|op=close|channel=stdin|" PP3)"
  record_is "$(fields_of "$rec")" route case op channel result ||
    then_failed "PP3: the born-pinned stdin close record has the wrong shape: $rec"
  bound_field res result "$rec" "PP3 born-pinned stdin close"
  [ "$res" = ok ] ||
    then_failed "PP3: closing the born-pinned stdin after the refused serve was refused"

  rec="$(single_line "$out" "process|wait|route=pinned|case=pinned-refusal|" PP3)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "PP3: the born-pinned wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP3 born-pinned wait"
  bound_field status status "$rec" "PP3 born-pinned wait"
  [ "$res" = exited ] || then_failed "PP3: the born-pinned child did not exit normally: $rec"
  [ "$status" = 0 ] || then_failed "PP3: the born-pinned child exited [$status]"

  # Phase 3 — the default route keeps acceptedLoop = none and refuses servePinned.
  rec="$(single_line "$out" "process|spawn|route=default|case=default-unpromoted|" PP3)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "PP3: the default-route spawn record has the wrong shape: $rec"
  bound_field route route "$rec" "PP3 default-route spawn"
  bound_field kase case "$rec" "PP3 default-route spawn"
  bound_field res result "$rec" "PP3 default-route spawn"
  bound_field pid pid "$rec" "PP3 default-route spawn"
  [ "$route" = default ] || then_failed "PP3: the default-route spawn record names route [$route]"
  [ "$kase" = default-unpromoted ] || then_failed "PP3: the default-route spawn record names case [$kase]"
  [ "$res" = ok ] || then_failed "PP3: the default-route echo child was not spawned: $rec"
  require_decimal "$pid" "PP3 default-route spawn pid"

  rec="$(single_line "$out" "process|serve|route=default|case=default-unpromoted|" PP3)"
  record_is "$(fields_of "$rec")" route case result message ||
    then_failed "PP3: the default-route serve record has the wrong shape: $rec"
  bound_field res result "$rec" "PP3 default-route serve"
  bound_field message message "$rec" "PP3 default-route serve"
  [ "$res" = refused ] ||
    then_failed "PP3: serving a default-route end was not refused: $rec"
  [ "$message" = "Conn.servePinned: the connection was not accepted on a carrier loop, so there is no current owner loop to pin it to; serve only a connection accepted on a carrier loop (or use the runtime client route for a connected handle)" ] ||
    then_failed "PP3: the default-route refusal wording was [$message]"
  if grep -q -E '^process\|stdio\|route=default\|case=default-unpromoted\|op=(write|bytes)\|' "$out"; then
    then_failed "PP3: a body byte record appeared after the refused default-route serve: $(cat "$out")"
  fi

  rec="$(single_line "$out" "process|wait|route=default|case=default-unpromoted|" PP3)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "PP3: the default-route wait record has the wrong shape: $rec"
  bound_field res result "$rec" "PP3 default-route wait"
  bound_field status status "$rec" "PP3 default-route wait"
  [ "$res" = exited ] || then_failed "PP3: the default-route child did not exit normally: $rec"
  [ "$status" = 0 ] || then_failed "PP3: the default-route child exited [$status]"

  n_spawn_p="$(line_no "$out" "process|spawn|route=carrier|case=promote|")"
  n_serve_p="$(line_no "$out" "process|serve|route=carrier|case=promote|")"
  n_write="$(line_no "$out" "process|stdio|route=carrier|case=promote|op=write|channel=stdin|")"
  n_out="$(line_no "$out" "process|stdio|route=carrier|case=promote|op=bytes|channel=stdout|")"
  n_close="$(line_no "$out" "process|stdio|route=carrier|case=promote|op=close|channel=stdin|")"
  n_wait="$(line_no "$out" "process|wait|route=carrier|case=promote|")"
  n_spawn_b="$(line_no "$out" "process|spawn|route=pinned|case=pinned-refusal|")"
  n_serve_b="$(line_no "$out" "process|serve|route=pinned|case=pinned-refusal|")"
  n_close_b="$(line_no "$out" "process|stdio|route=pinned|case=pinned-refusal|op=close|channel=stdin|")"
  n_wait_b="$(line_no "$out" "process|wait|route=pinned|case=pinned-refusal|")"
  n_spawn_d="$(line_no "$out" "process|spawn|route=default|case=default-unpromoted|")"
  n_serve_d="$(line_no "$out" "process|serve|route=default|case=default-unpromoted|")"
  n_wait_d="$(line_no "$out" "process|wait|route=default|case=default-unpromoted|")"
  { [ "$n_spawn_p" -lt "$n_serve_p" ] && [ "$n_serve_p" -lt "$n_write" ] &&
      [ "$n_write" -lt "$n_out" ] && [ "$n_out" -lt "$n_close" ] &&
      [ "$n_close" -lt "$n_wait" ] && [ "$n_wait" -lt "$n_spawn_b" ] &&
      [ "$n_spawn_b" -lt "$n_serve_b" ] && [ "$n_serve_b" -lt "$n_close_b" ] &&
      [ "$n_close_b" -lt "$n_wait_b" ] && [ "$n_wait_b" -lt "$n_spawn_d" ] &&
      [ "$n_spawn_d" -lt "$n_serve_d" ] && [ "$n_serve_d" -lt "$n_wait_d" ]; } ||
    then_failed "PP3: the records did not follow promotion, born-pinned refusal and the default-route refusal"
}

pp4() {
  local out="$tmp/pp4.out" err="$tmp/pp4.err" rc rec
  local route kase res status lane waiter

  bounded "$SELF" pp4 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status PP4 "$rc" "$out" "$err"
  line_count_is "$out" 1 PP4

  rec="$(single_line "$out" "process|wait|route=pinned|case=stop-recovery|" PP4)"
  record_is "$(fields_of "$rec")" route case result status lane waiter ||
    then_failed "PP4: the stop-recovery wait record has the wrong shape: $rec"
  bound_field route route "$rec" "PP4 wait"
  bound_field kase case "$rec" "PP4 wait"
  bound_field res result "$rec" "PP4 wait"
  bound_field status status "$rec" "PP4 wait"
  bound_field lane lane "$rec" "PP4 wait"
  bound_field waiter waiter "$rec" "PP4 wait"
  [ "$route" = pinned ] || then_failed "PP4: the wait record names route [$route]"
  [ "$kase" = stop-recovery ] || then_failed "PP4: the wait record names case [$kase]"
  [ "$res" = exited ] || then_failed "PP4: the parked wait did not resolve with a normal exit: $rec"
  [ "$status" = 0 ] || then_failed "PP4: the child exited [$status] rather than 0"
  require_decimal "$lane" "PP4 wait lane"
  require_decimal "$waiter" "PP4 wait waiter"
  [ "$lane" = 0 ] || then_failed "PP4: the wait continuation reported firing lane [$lane] rather than 0"
  [ "$waiter" = 0 ] || then_failed "PP4: the wait record named waiter lane [$waiter] rather than 0"
}

# --- scoped-spawn scenarios --------------------------------------------------------------------

ss1() {
  local out="$tmp/ss1.out" err="$tmp/ss1.err" rc rec
  local route kase res pid attempt sig message status expected
  local n_ctrl_spawn n_ctrl_rel1 n_ctrl_kill n_ctrl_wait n_ctrl_rel2
  local n_p1_bracket n_p1_rel n_p2a_spawn n_p2a_wait n_p2a_kill
  local n_p2b_wait n_p2b_bracket n_p2b_rel n_p3_bracket n_p3_rel

  bounded "$SELF" ss1 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status SS1 "$rc" "$out" "$err"
  line_count_is "$out" 15 SS1

  # Phase 0 — the un-bracketed control's refusal is the same-run affirmative control for the release guard.
  rec="$(single_line "$out" "process|spawn|route=carrier|case=control|" SS1)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "SS1: the control spawn record has the wrong shape: $rec"
  bound_field route route "$rec" "SS1 control spawn"
  bound_field kase case "$rec" "SS1 control spawn"
  bound_field res result "$rec" "SS1 control spawn"
  bound_field pid pid "$rec" "SS1 control spawn"
  [ "$route" = carrier ] || then_failed "SS1: the control spawn record names route [$route]"
  [ "$kase" = control ] || then_failed "SS1: the control spawn record names case [$kase]"
  [ "$res" = ok ] || then_failed "SS1: the control child was not spawned: $rec"
  require_decimal "$pid" "SS1 control spawn pid"
  local control_pid="$pid"

  rec="$(single_line "$out" "process|release|route=carrier|case=control|attempt=1|" SS1)"
  record_is "$(fields_of "$rec")" route case attempt result pid message ||
    then_failed "SS1: the control release refusal has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS1 control release refusal"
  bound_field res result "$rec" "SS1 control release refusal"
  bound_field pid pid "$rec" "SS1 control release refusal"
  bound_field message message "$rec" "SS1 control release refusal"
  [ "$attempt" = 1 ] || then_failed "SS1: the control refusal did not name attempt 1"
  [ "$res" = refused ] ||
    then_failed "SS1: the control release did not refuse while the child was live: $rec"
  [ "$pid" = "$control_pid" ] ||
    then_failed "SS1: the control refusal named pid [$pid] rather than the launched [$control_pid]"
  expected="Io: the loop still owns live child process $control_pid; kill it and await its termination (reaping) before releasing the loop"
  [ "$message" = "$expected" ] ||
    then_failed "SS1: the control refusal did not carry the caller-owned wording for pid $control_pid: $rec"

  rec="$(single_line "$out" "process|kill|route=carrier|case=control|" SS1)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "SS1: the control kill record has the wrong shape: $rec"
  bound_field sig signal "$rec" "SS1 control kill"
  bound_field res result "$rec" "SS1 control kill"
  [ "$sig" = 9 ] || then_failed "SS1: the control kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "SS1: the control kill was refused: $rec"

  rec="$(single_line "$out" "process|wait|route=carrier|case=control|" SS1)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "SS1: the control wait record has the wrong shape: $rec"
  bound_field res result "$rec" "SS1 control wait"
  bound_field sig signal "$rec" "SS1 control wait"
  [ "$res" = signalled ] || then_failed "SS1: the control child did not report a signal: $rec"
  [ "$sig" = 9 ] || then_failed "SS1: the control child reported signal [$sig]"

  rec="$(single_line "$out" "process|release|route=carrier|case=control|attempt=2|" SS1)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS1: the control retry release has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS1 control retry release"
  bound_field res result "$rec" "SS1 control retry release"
  [ "$attempt" = 2 ] || then_failed "SS1: the control retry did not name attempt 2"
  [ "$res" = ok ] || then_failed "SS1: the control retried release did not succeed: $rec"

  # Phase 1 — the bracket's normal return reaped the child while the FIFO writer was held.
  rec="$(single_line "$out" "process|bracket|route=carrier|case=no-wait|" SS1)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "SS1: the no-wait bracket record has the wrong shape: $rec"
  bound_field route route "$rec" "SS1 no-wait bracket"
  bound_field kase case "$rec" "SS1 no-wait bracket"
  bound_field res result "$rec" "SS1 no-wait bracket"
  [ "$route" = carrier ] || then_failed "SS1: the no-wait bracket record names route [$route]"
  [ "$kase" = no-wait ] || then_failed "SS1: the no-wait bracket record names case [$kase]"
  [ "$res" = ok ] || then_failed "SS1: the carrier-route bracket did not return ok: $rec"

  rec="$(single_line "$out" "process|release|route=carrier|case=no-wait|attempt=1|" SS1)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS1: the no-wait release record has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS1 no-wait release"
  bound_field res result "$rec" "SS1 no-wait release"
  [ "$attempt" = 1 ] || then_failed "SS1: the no-wait release did not name attempt 1"
  [ "$res" = ok ] ||
    then_failed "SS1: the loop release refused after the carrier-route bracket returned: $rec"

  # Phase 2a — the same-run observation pins the production ESRCH render.
  rec="$(single_line "$out" "process|spawn|route=carrier|case=render|" SS1)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "SS1: the render spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "SS1 render spawn"
  bound_field pid pid "$rec" "SS1 render spawn"
  [ "$res" = ok ] || then_failed "SS1: the render child was not spawned: $rec"
  require_decimal "$pid" "SS1 render spawn pid"

  rec="$(single_line "$out" "process|wait|route=carrier|case=render|" SS1)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "SS1: the render wait record has the wrong shape: $rec"
  bound_field res result "$rec" "SS1 render wait"
  bound_field status status "$rec" "SS1 render wait"
  [ "$res" = exited ] || then_failed "SS1: the render child did not exit normally: $rec"
  [ "$status" = 7 ] || then_failed "SS1: the render child exited [$status] rather than 7"

  rec="$(single_line "$out" "process|kill|route=carrier|case=render|" SS1)"
  record_is "$(fields_of "$rec")" route case signal result message ||
    then_failed "SS1: the render kill refusal has the wrong shape: $rec"
  bound_field sig signal "$rec" "SS1 render kill refusal"
  bound_field res result "$rec" "SS1 render kill refusal"
  bound_field message message "$rec" "SS1 render kill refusal"
  [ "$sig" = 9 ] || then_failed "SS1: the render kill used signal [$sig]"
  [ "$res" = refused ] ||
    then_failed "SS1: kill after the render child exited was not refused: $rec"
  [ "$message" = "signalling a child process failed: ESRCH (-3)" ] ||
    then_failed "SS1: the render kill refusal wording was [$message]"

  # Phase 2b — the body reaps its own child; the teardown's ESRCH refusal is tolerated.
  rec="$(single_line "$out" "process|wait|route=carrier|case=self-reap|" SS1)"
  record_is "$(fields_of "$rec")" route case result status ||
    then_failed "SS1: the self-reap wait record has the wrong shape: $rec"
  bound_field res result "$rec" "SS1 self-reap wait"
  bound_field status status "$rec" "SS1 self-reap wait"
  [ "$res" = exited ] || then_failed "SS1: the self-reap child did not exit normally: $rec"
  [ "$status" = 7 ] || then_failed "SS1: the self-reap child exited [$status] rather than 7"

  rec="$(single_line "$out" "process|bracket|route=carrier|case=self-reap|" SS1)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "SS1: the self-reap bracket record has the wrong shape: $rec"
  bound_field res result "$rec" "SS1 self-reap bracket"
  [ "$res" = ok ] || then_failed "SS1: the self-reap bracket did not return ok: $rec"

  rec="$(single_line "$out" "process|release|route=carrier|case=self-reap|attempt=1|" SS1)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS1: the self-reap release record has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS1 self-reap release"
  bound_field res result "$rec" "SS1 self-reap release"
  [ "$attempt" = 1 ] || then_failed "SS1: the self-reap release did not name attempt 1"
  [ "$res" = ok ] || then_failed "SS1: the self-reap release did not succeed: $rec"

  # Phase 3 — the default route's bracket reaped the child while the FIFO writer was held.
  rec="$(single_line "$out" "process|bracket|route=default|case=no-wait|" SS1)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "SS1: the default no-wait bracket record has the wrong shape: $rec"
  bound_field route route "$rec" "SS1 default no-wait bracket"
  bound_field kase case "$rec" "SS1 default no-wait bracket"
  bound_field res result "$rec" "SS1 default no-wait bracket"
  [ "$route" = default ] || then_failed "SS1: the default bracket record names route [$route]"
  [ "$kase" = no-wait ] || then_failed "SS1: the default bracket record names case [$kase]"
  [ "$res" = ok ] || then_failed "SS1: the default-route bracket did not return ok: $rec"

  rec="$(single_line "$out" "process|release|route=default|case=no-wait|attempt=1|" SS1)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS1: the default no-wait release record has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS1 default no-wait release"
  bound_field res result "$rec" "SS1 default no-wait release"
  [ "$attempt" = 1 ] || then_failed "SS1: the default release did not name attempt 1"
  [ "$res" = ok ] ||
    then_failed "SS1: the default context release refused after the bracket returned: $rec"

  n_ctrl_spawn="$(line_no "$out" "process|spawn|route=carrier|case=control|")"
  n_ctrl_rel1="$(line_no "$out" "process|release|route=carrier|case=control|attempt=1|")"
  n_ctrl_kill="$(line_no "$out" "process|kill|route=carrier|case=control|")"
  n_ctrl_wait="$(line_no "$out" "process|wait|route=carrier|case=control|")"
  n_ctrl_rel2="$(line_no "$out" "process|release|route=carrier|case=control|attempt=2|")"
  n_p1_bracket="$(line_no "$out" "process|bracket|route=carrier|case=no-wait|")"
  n_p1_rel="$(line_no "$out" "process|release|route=carrier|case=no-wait|attempt=1|")"
  n_p2a_spawn="$(line_no "$out" "process|spawn|route=carrier|case=render|")"
  n_p2a_wait="$(line_no "$out" "process|wait|route=carrier|case=render|")"
  n_p2a_kill="$(line_no "$out" "process|kill|route=carrier|case=render|")"
  n_p2b_wait="$(line_no "$out" "process|wait|route=carrier|case=self-reap|")"
  n_p2b_bracket="$(line_no "$out" "process|bracket|route=carrier|case=self-reap|")"
  n_p2b_rel="$(line_no "$out" "process|release|route=carrier|case=self-reap|attempt=1|")"
  n_p3_bracket="$(line_no "$out" "process|bracket|route=default|case=no-wait|")"
  n_p3_rel="$(line_no "$out" "process|release|route=default|case=no-wait|attempt=1|")"
  { [ "$n_ctrl_spawn" -lt "$n_ctrl_rel1" ] && [ "$n_ctrl_rel1" -lt "$n_ctrl_kill" ] &&
      [ "$n_ctrl_kill" -lt "$n_ctrl_wait" ] && [ "$n_ctrl_wait" -lt "$n_ctrl_rel2" ] &&
      [ "$n_ctrl_rel2" -lt "$n_p1_bracket" ] && [ "$n_p1_bracket" -lt "$n_p1_rel" ] &&
      [ "$n_p1_rel" -lt "$n_p2a_spawn" ] && [ "$n_p2a_spawn" -lt "$n_p2a_wait" ] &&
      [ "$n_p2a_wait" -lt "$n_p2a_kill" ] && [ "$n_p2a_kill" -lt "$n_p2b_wait" ] &&
      [ "$n_p2b_wait" -lt "$n_p2b_bracket" ] && [ "$n_p2b_bracket" -lt "$n_p2b_rel" ] &&
      [ "$n_p2b_rel" -lt "$n_p3_bracket" ] && [ "$n_p3_bracket" -lt "$n_p3_rel" ]; } ||
    then_failed "SS1: the records did not follow the control, carrier no-wait, render, self-reap and default phases in order"
}

ss2() {
  local out="$tmp/ss2.out" err="$tmp/ss2.err" rc rec
  local route kase res pid attempt sig message status expected
  local n_probe_spawn n_probe_bracket n_probe_rel1 n_probe_kill n_probe_wait n_probe_rel2
  local n_body_bracket n_body_rel

  bounded "$SELF" ss2 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status SS2 "$rc" "$out" "$err"
  line_count_is "$out" 8 SS2

  # Phase 0 — the un-bracketed probe leak is the affirmative control for the refusal detector.
  rec="$(single_line "$out" "process|spawn|route=carrier|case=probe|" SS2)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "SS2: the probe spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "SS2 probe spawn"
  bound_field pid pid "$rec" "SS2 probe spawn"
  [ "$res" = ok ] || then_failed "SS2: the probe child was not spawned: $rec"
  require_decimal "$pid" "SS2 probe spawn pid"
  local probe_pid="$pid"

  rec="$(single_line "$out" "process|bracket|route=carrier|case=probe|" SS2)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "SS2: the probe annotation has the wrong shape: $rec"
  bound_field res result "$rec" "SS2 probe annotation"
  [ "$res" = error ] ||
    then_failed "SS2: the probe body-error annotation was not recorded: $rec"

  rec="$(single_line "$out" "process|release|route=carrier|case=probe|attempt=1|" SS2)"
  record_is "$(fields_of "$rec")" route case attempt result pid message ||
    then_failed "SS2: the probe release refusal has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS2 probe release refusal"
  bound_field res result "$rec" "SS2 probe release refusal"
  bound_field pid pid "$rec" "SS2 probe release refusal"
  bound_field message message "$rec" "SS2 probe release refusal"
  [ "$attempt" = 1 ] || then_failed "SS2: the probe refusal did not name attempt 1"
  [ "$res" = refused ] ||
    then_failed "SS2: the probe release did not refuse while the child was live: $rec"
  [ "$pid" = "$probe_pid" ] ||
    then_failed "SS2: the probe refusal named pid [$pid] rather than the launched [$probe_pid]"
  expected="Io: the loop still owns live child process $probe_pid; kill it and await its termination (reaping) before releasing the loop"
  [ "$message" = "$expected" ] ||
    then_failed "SS2: the probe refusal did not carry the caller-owned wording for pid $probe_pid: $rec"

  rec="$(single_line "$out" "process|kill|route=carrier|case=probe|" SS2)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "SS2: the probe kill record has the wrong shape: $rec"
  bound_field sig signal "$rec" "SS2 probe kill"
  bound_field res result "$rec" "SS2 probe kill"
  [ "$sig" = 9 ] || then_failed "SS2: the probe kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "SS2: the probe kill was refused: $rec"

  rec="$(single_line "$out" "process|wait|route=carrier|case=probe|" SS2)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "SS2: the probe wait record has the wrong shape: $rec"
  bound_field res result "$rec" "SS2 probe wait"
  bound_field sig signal "$rec" "SS2 probe wait"
  [ "$res" = signalled ] || then_failed "SS2: the probe child did not report a signal: $rec"
  [ "$sig" = 9 ] || then_failed "SS2: the probe child reported signal [$sig]"

  rec="$(single_line "$out" "process|release|route=carrier|case=probe|attempt=2|" SS2)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS2: the probe retry release has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS2 probe retry release"
  bound_field res result "$rec" "SS2 probe retry release"
  [ "$attempt" = 2 ] || then_failed "SS2: the probe retry did not name attempt 2"
  [ "$res" = ok ] || then_failed "SS2: the probe retried release did not succeed: $rec"

  # Phase 1 — the bracket's body error is delivered unchanged and its teardown reaped the child.
  rec="$(single_line "$out" "process|bracket|route=carrier|case=body-error|" SS2)"
  record_is "$(fields_of "$rec")" route case result message ||
    then_failed "SS2: the body-error bracket record has the wrong shape: $rec"
  bound_field res result "$rec" "SS2 body-error bracket"
  bound_field message message "$rec" "SS2 body-error bracket"
  [ "$res" = error ] ||
    then_failed "SS2: the bracket did not surface the body error: $rec"
  [ "$message" = ss2-body-sentinel ] ||
    then_failed "SS2: the bracket surfaced message [$message] rather than the body sentinel"

  rec="$(single_line "$out" "process|release|route=carrier|case=body-error|attempt=1|" SS2)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS2: the body-error release record has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS2 body-error release"
  bound_field res result "$rec" "SS2 body-error release"
  [ "$attempt" = 1 ] || then_failed "SS2: the body-error release did not name attempt 1"
  [ "$res" = ok ] ||
    then_failed "SS2: the loop release refused after the body-error bracket returned: $rec"

  n_probe_spawn="$(line_no "$out" "process|spawn|route=carrier|case=probe|")"
  n_probe_bracket="$(line_no "$out" "process|bracket|route=carrier|case=probe|")"
  n_probe_rel1="$(line_no "$out" "process|release|route=carrier|case=probe|attempt=1|")"
  n_probe_kill="$(line_no "$out" "process|kill|route=carrier|case=probe|")"
  n_probe_wait="$(line_no "$out" "process|wait|route=carrier|case=probe|")"
  n_probe_rel2="$(line_no "$out" "process|release|route=carrier|case=probe|attempt=2|")"
  n_body_bracket="$(line_no "$out" "process|bracket|route=carrier|case=body-error|")"
  n_body_rel="$(line_no "$out" "process|release|route=carrier|case=body-error|attempt=1|")"
  { [ "$n_probe_spawn" -lt "$n_probe_bracket" ] && [ "$n_probe_bracket" -lt "$n_probe_rel1" ] &&
      [ "$n_probe_rel1" -lt "$n_probe_kill" ] && [ "$n_probe_kill" -lt "$n_probe_wait" ] &&
      [ "$n_probe_wait" -lt "$n_probe_rel2" ] && [ "$n_probe_rel2" -lt "$n_body_bracket" ] &&
      [ "$n_body_bracket" -lt "$n_body_rel" ]; } ||
    then_failed "SS2: the records did not follow the probe control, then the body-error bracket and release"
}

ss3() {
  local out="$tmp/ss3.out" err="$tmp/ss3.err" rc rec
  local route kase res pid attempt sig message value expected
  local n_ctrl_spawn n_ctrl_rel1 n_ctrl_kill n_ctrl_wait n_ctrl_rel2
  local n_parked n_cancel n_rel

  bounded "$SELF" ss3 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status SS3 "$rc" "$out" "$err"
  line_count_is "$out" 8 SS3

  # Phase 0 — the un-bracketed control's refusal is the affirmative control for the release guard.
  rec="$(single_line "$out" "process|spawn|route=carrier|case=control|" SS3)"
  record_is "$(fields_of "$rec")" route case result pid ||
    then_failed "SS3: the control spawn record has the wrong shape: $rec"
  bound_field res result "$rec" "SS3 control spawn"
  bound_field pid pid "$rec" "SS3 control spawn"
  [ "$res" = ok ] || then_failed "SS3: the control child was not spawned: $rec"
  require_decimal "$pid" "SS3 control spawn pid"
  local control_pid="$pid"

  rec="$(single_line "$out" "process|release|route=carrier|case=control|attempt=1|" SS3)"
  record_is "$(fields_of "$rec")" route case attempt result pid message ||
    then_failed "SS3: the control release refusal has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS3 control release refusal"
  bound_field res result "$rec" "SS3 control release refusal"
  bound_field pid pid "$rec" "SS3 control release refusal"
  bound_field message message "$rec" "SS3 control release refusal"
  [ "$attempt" = 1 ] || then_failed "SS3: the control refusal did not name attempt 1"
  [ "$res" = refused ] ||
    then_failed "SS3: the control release did not refuse while the child was live: $rec"
  [ "$pid" = "$control_pid" ] ||
    then_failed "SS3: the control refusal named pid [$pid] rather than the launched [$control_pid]"
  expected="Io: the loop still owns live child process $control_pid; kill it and await its termination (reaping) before releasing the loop"
  [ "$message" = "$expected" ] ||
    then_failed "SS3: the control refusal did not carry the caller-owned wording for pid $control_pid: $rec"

  rec="$(single_line "$out" "process|kill|route=carrier|case=control|" SS3)"
  record_is "$(fields_of "$rec")" route case signal result ||
    then_failed "SS3: the control kill record has the wrong shape: $rec"
  bound_field sig signal "$rec" "SS3 control kill"
  bound_field res result "$rec" "SS3 control kill"
  [ "$sig" = 9 ] || then_failed "SS3: the control kill used signal [$sig]"
  [ "$res" = ok ] || then_failed "SS3: the control kill was refused: $rec"

  rec="$(single_line "$out" "process|wait|route=carrier|case=control|" SS3)"
  record_is "$(fields_of "$rec")" route case result signal ||
    then_failed "SS3: the control wait record has the wrong shape: $rec"
  bound_field res result "$rec" "SS3 control wait"
  bound_field sig signal "$rec" "SS3 control wait"
  [ "$res" = signalled ] || then_failed "SS3: the control child did not report a signal: $rec"
  [ "$sig" = 9 ] || then_failed "SS3: the control child reported signal [$sig]"

  rec="$(single_line "$out" "process|release|route=carrier|case=control|attempt=2|" SS3)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS3: the control retry release has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS3 control retry release"
  bound_field res result "$rec" "SS3 control retry release"
  [ "$attempt" = 2 ] || then_failed "SS3: the control retry did not name attempt 2"
  [ "$res" = ok ] || then_failed "SS3: the control retried release did not succeed: $rec"

  # Phase 1 — the parked bracket is cancelled, its cell settles with the sentinel, and release succeeds.
  rec="$(single_line "$out" "process|bracket|route=carrier|case=parked|" SS3)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "SS3: the parked bracket record has the wrong shape: $rec"
  bound_field res result "$rec" "SS3 parked bracket"
  [ "$res" = parked ] || then_failed "SS3: the bracket body did not record its park: $rec"

  rec="$(single_line "$out" "process|bracket|route=carrier|case=cancel|" SS3)"
  record_is "$(fields_of "$rec")" route case result value ||
    then_failed "SS3: the cancelled bracket record has the wrong shape: $rec"
  bound_field res result "$rec" "SS3 cancelled bracket"
  bound_field value value "$rec" "SS3 cancelled bracket"
  [ "$res" = cancelled ] ||
    then_failed "SS3: the bracket task did not settle as cancelled: $rec"
  [ "$value" = ss3-cancelled ] ||
    then_failed "SS3: the settled cancellation value was [$value] rather than the sentinel ss3-cancelled"

  rec="$(single_line "$out" "process|release|route=carrier|case=cancel|attempt=1|" SS3)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS3: the cancelled bracket release record has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS3 cancelled bracket release"
  bound_field res result "$rec" "SS3 cancelled bracket release"
  [ "$attempt" = 1 ] || then_failed "SS3: the cancelled bracket release did not name attempt 1"
  [ "$res" = ok ] ||
    then_failed "SS3: the loop release refused after the cancelled bracket settled: $rec"

  n_ctrl_spawn="$(line_no "$out" "process|spawn|route=carrier|case=control|")"
  n_ctrl_rel1="$(line_no "$out" "process|release|route=carrier|case=control|attempt=1|")"
  n_ctrl_kill="$(line_no "$out" "process|kill|route=carrier|case=control|")"
  n_ctrl_wait="$(line_no "$out" "process|wait|route=carrier|case=control|")"
  n_ctrl_rel2="$(line_no "$out" "process|release|route=carrier|case=control|attempt=2|")"
  n_parked="$(line_no "$out" "process|bracket|route=carrier|case=parked|")"
  n_cancel="$(line_no "$out" "process|bracket|route=carrier|case=cancel|")"
  n_rel="$(line_no "$out" "process|release|route=carrier|case=cancel|attempt=1|")"
  { [ "$n_ctrl_spawn" -lt "$n_ctrl_rel1" ] && [ "$n_ctrl_rel1" -lt "$n_ctrl_kill" ] &&
      [ "$n_ctrl_kill" -lt "$n_ctrl_wait" ] && [ "$n_ctrl_wait" -lt "$n_ctrl_rel2" ] &&
      [ "$n_ctrl_rel2" -lt "$n_parked" ] && [ "$n_parked" -lt "$n_cancel" ] &&
      [ "$n_cancel" -lt "$n_rel" ]; } ||
    then_failed "SS3: the records did not follow the control, then parked, cancelled and release"
}

# The same per-case spawn-record detector used for SS4's phase-A affirmative control and phase-B absence.
ss4_spawn_records() {
  local file="$1" label="$2"
  grep -c -F "process|spawn|route=pinned|case=$label|" "$file" || true
}

ss4() {
  local out="$tmp/ss4.out" err="$tmp/ss4.err" rc rec
  local route kase res pid lane message attempt
  local owner_lane ctrl_spawns refused_spawns
  local n_lane n_spawn n_body n_refuse n_release

  bounded "$SELF" ss4 "$tmp" "$SELF" >"$out" 2>"$err"
  rc=$?
  subject_status SS4 "$rc" "$out" "$err"
  line_count_is "$out" 5 SS4

  # Phase A — the body's firing lane on the owner lane (worker 1).
  rec="$(single_line "$out" "process|bracket|route=pinned|case=body|lane=" SS4)"
  record_is "$(fields_of "$rec")" route case lane ||
    then_failed "SS4: the body lane record has the wrong shape: $rec"
  bound_field route route "$rec" "SS4 body lane"
  bound_field kase case "$rec" "SS4 body lane"
  bound_field owner_lane lane "$rec" "SS4 body lane"
  [ "$route" = pinned ] || then_failed "SS4: the body lane record names route [$route]"
  [ "$kase" = body ] || then_failed "SS4: the body lane record names case [$kase]"
  require_decimal "$owner_lane" "SS4 body lane"
  [ "$owner_lane" = 1 ] ||
    then_failed "SS4: the body fired on lane [$owner_lane] rather than the owner worker 1"

  # Phase A's successful pinned spawn is the affirmative control for the refusal-absence detector.
  rec="$(single_line "$out" "process|spawn|route=pinned|case=body|" SS4)"
  record_is "$(fields_of "$rec")" route case result pid lane ||
    then_failed "SS4: the body spawn record has the wrong shape: $rec"
  bound_field route route "$rec" "SS4 body spawn"
  bound_field kase case "$rec" "SS4 body spawn"
  bound_field res result "$rec" "SS4 body spawn"
  bound_field pid pid "$rec" "SS4 body spawn"
  bound_field lane lane "$rec" "SS4 body spawn"
  [ "$route" = pinned ] || then_failed "SS4: the body spawn record names route [$route]"
  [ "$kase" = body ] || then_failed "SS4: the body spawn record names case [$kase]"
  [ "$res" = ok ] || then_failed "SS4: the body spawn record did not report a delivered child: $rec"
  require_decimal "$pid" "SS4 body spawn pid"
  require_decimal "$lane" "SS4 body spawn lane"
  [ "$lane" = "$owner_lane" ] ||
    then_failed "SS4: the body spawn record named lane [$lane] rather than the body's [$owner_lane]"

  rec="$(single_line "$out" "process|bracket|route=pinned|case=body|result=" SS4)"
  record_is "$(fields_of "$rec")" route case result ||
    then_failed "SS4: the body result record has the wrong shape: $rec"
  bound_field route route "$rec" "SS4 body result"
  bound_field kase case "$rec" "SS4 body result"
  bound_field res result "$rec" "SS4 body result"
  [ "$route" = pinned ] || then_failed "SS4: the body result record names route [$route]"
  [ "$kase" = body ] || then_failed "SS4: the body result record names case [$kase]"
  [ "$res" = ok ] || then_failed "SS4: the pinned bracket did not return ok: $rec"

  # Phase B — the loop-less actor's delegation refusal carries the exact spawnPinned wording and no pid.
  rec="$(single_line "$out" "process|bracket|route=pinned|case=no-carrier-loop|" SS4)"
  record_is "$(fields_of "$rec")" route case result message ||
    then_failed "SS4: the no-carrier-loop refusal has the wrong shape: $rec"
  bound_field res result "$rec" "SS4 no-carrier-loop refusal"
  bound_field message message "$rec" "SS4 no-carrier-loop refusal"
  [ "$res" = refused ] ||
    then_failed "SS4: the loop-less pinned attempt was not refused: $rec"
  [ "$message" = "Process.spawnPinned: pinned spawn requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn" ] ||
    then_failed "SS4: the loop-less refusal wording was [$message]"

  ctrl_spawns="$(ss4_spawn_records "$out" body)"
  refused_spawns="$(ss4_spawn_records "$out" no-carrier-loop)"
  [ "$ctrl_spawns" = 1 ] ||
    then_failed "SS4: the spawn-record detector did not find phase A's successful spawn record (found $ctrl_spawns)"
  [ "$refused_spawns" = 0 ] ||
    then_failed "SS4: a spawn record exists for the refused loop-less attempt: $(grep -m1 -F 'process|spawn|route=pinned|case=no-carrier-loop|' "$out")"

  rec="$(single_line "$out" "process|release|route=pinned|case=teardown|attempt=1|" SS4)"
  record_is "$(fields_of "$rec")" route case attempt result ||
    then_failed "SS4: the pinned teardown release record has the wrong shape: $rec"
  bound_field attempt attempt "$rec" "SS4 pinned teardown release"
  bound_field res result "$rec" "SS4 pinned teardown release"
  [ "$attempt" = 1 ] || then_failed "SS4: the pinned teardown release did not name attempt 1"
  [ "$res" = ok ] ||
    then_failed "SS4: the pinned owner-loop release refused after the bracket returned: $rec"

  n_lane="$(line_no "$out" "process|bracket|route=pinned|case=body|lane=")"
  n_spawn="$(line_no "$out" "process|spawn|route=pinned|case=body|")"
  n_body="$(line_no "$out" "process|bracket|route=pinned|case=body|result=")"
  n_refuse="$(line_no "$out" "process|bracket|route=pinned|case=no-carrier-loop|")"
  n_release="$(line_no "$out" "process|release|route=pinned|case=teardown|attempt=1|")"
  { [ "$n_lane" -lt "$n_spawn" ] && [ "$n_spawn" -lt "$n_body" ] &&
      [ "$n_body" -lt "$n_refuse" ] && [ "$n_refuse" -lt "$n_release" ]; } ||
    then_failed "SS4: the records did not follow the body lane, phase-A spawn control, body result, loop-less refusal and release"
}

case "$scenario" in
C1) c1 ;;
C2) c2 ;;
C3) c3 ;;
C4) c4 ;;
C5) c5 ;;
C6) c6 ;;
C7) c7 ;;
C8) c8 ;;
C9) c9 ;;
PP1) pp1 ;;
PP1B) pp1b ;;
PP1C) pp1c ;;
PP2) pp2 ;;
PP2B) pp2b ;;
PP3) pp3 ;;
PP4) pp4 ;;
SS1) ss1 ;;
SS2) ss2 ;;
SS3) ss3 ;;
SS4) ss4 ;;
*)
  setup_error "unknown scenario id: $scenario" \
    "usage: nix develop -c bash tests/process-contract.sh <C1|C2|C3|C4|C5|C6|C7|C8|C9|PP1|PP1B|PP1C|PP2|PP2B|PP3|PP4|SS1|SS2|SS3|SS4>"
  ;;
esac

note "process-contract: $scenario passed"

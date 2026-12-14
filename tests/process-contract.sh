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
#   nix develop -c bash tests/process-contract.sh C9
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
    "usage: nix develop -c bash tests/process-contract.sh <C1|C2|C3|C4|C5|C6|C7|C9>"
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

case "$scenario" in
C1) c1 ;;
C2) c2 ;;
C3) c3 ;;
C4) c4 ;;
C5) c5 ;;
C6) c6 ;;
C7) c7 ;;
C9) c9 ;;
*)
  setup_error "unknown scenario id: $scenario" \
    "usage: nix develop -c bash tests/process-contract.sh <C1|C2|C3|C4|C5|C6|C7|C9>"
  ;;
esac

note "process-contract: $scenario passed"

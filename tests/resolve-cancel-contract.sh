#!/usr/bin/env bash
#
# Behaviour check for name-resolution cancellation: a cancellation that arrives while a lookup's native
# submission is still queued withdraws the parked registration and never lets the lookup start.
#
# The check drives the public boundary — the `controls` executable — and asserts on the two records that
# boundary produced. Nothing here calls a private function: the boundary is the executable's stdout.
#
# A failure before the check's own assertion — the executable did not run, the library did not build, a record
# is absent, repeated or malformed, a reading is missing or non-numeric, or the affirmative control did not
# hold — is a setup error with exit 2. The check's own assertion that does not hold exits 1 with its text, so
# the two are never confused. Once complete, well-shaped records have been parsed and the affirmative control
# holds, a nonzero executable status is a check failure, not context: the executable's own diagnostic rejected
# the same readings this check asserts on. An invalid affirmative control is a setup error even when the status
# is nonzero, because the detector it exercises has not yet shown that it can see a lookup run.
#
# Usage, from the repository root:
#   nix develop -c bash tests/resolve-cancel-contract.sh RC1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

# Seconds the invocation is allowed before it is bounded. Generous: it bounds a hang, it does not budget a run.
watchdog_seconds="${LEANIN_WATCHDOG:-300}"

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

# bounded <command...> — run the invocation under the watchdog.
bounded() {
  timeout "$watchdog_seconds" "$@"
}

# The control executable prints an affirmative baseline header before any observation.
require_header() {
  case "$1" in
  *"controls for the bridge axioms"*) : ;;
  *) setup_error "the control executable did not print its baseline header" \
    "stdout began: $(printf '%s' "$1" | head -c 200)" ;;
  esac
}

# tokens <record> — the |-separated fields of a record, one per line, the final line newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field, from a repeat of the key, or
# from the tail of a longer one.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. An extra, missing, empty, reordered or duplicated field is rejected,
# so a near miss that keeps the expected tokens cannot pass.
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

# is_nat <value> — true for a nonempty decimal reading.
is_nat() {
  case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac
}

# bound_nat_field <variable> <key> <record> <what> — bind the record's single numeric `key` value, or report a
# setup error naming <what>. It writes through `printf -v` rather than stdout so that a setup error here exits
# this shell instead of a command-substitution subshell.
bound_nat_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  is_nat "$val" ||
    setup_error "$what's $key is not a numeric reading" "record: [$rec]" "$key=$val"
  printf -v "$var" '%s' "$val"
}

# started_delta <record> — the record's own `startedDelta` reading. The affirmative and cancelled records are
# both read through this one extractor, so the two readings cannot come from differently named fields.
started_delta() {
  local v
  v="$(field startedDelta "$1")" || return 1
  is_nat "$v" || return 1
  printf '%s' "$v"
}

# control_ok <record> — the affirmative control: a parked registration was observed at the acknowledgement, no
# lookup had started when it was taken, exactly one started by the time the run completed, and the native
# submission did not outlive the resolution: `nativeAfter` is zero.
control_ok() {
  local rec="$1" parked atRegister started native
  parked="$(field parkedAtRegister "$rec")" || return 1
  atRegister="$(field startedAtRegisterDelta "$rec")" || return 1
  started="$(started_delta "$rec")" || return 1
  native="$(field nativeAfter "$rec")" || return 1
  is_nat "$parked" && is_nat "$atRegister" && is_nat "$native" || return 1
  [ "$parked" -eq 1 ] && [ "$atRegister" -eq 0 ] && [ "$started" -eq 1 ] && [ "$native" -eq 0 ]
}

# canceled_ok <record> — the cancelled queued case: the registration was seen at the acknowledgement, the
# outer-handle resolution point that follows the cancellation already reads it gone, the explicit pass leaves it
# gone, the same started reading that is 1 in the affirmative record is 0 here, and the withdrawal's own counts
# show the submission removed from the queue. `parkedAtOuterResolve` is the reading taken at the cancelling
# computation's outer-handle resolution point, after the loop withdrawal and before the handle is settled: a
# withdrawal that only happens later, or not at all, leaves the parked registration visible there even if a
# subsequent pass clears it. `nativeAfterPass` is zero (no native submission survived the cancelled pass) and
# `lateDelta` is zero (no late completion followed the cancellation).
canceled_ok() {
  local rec="$1" parked outer atRegister parkedAfter started native late withdrawn queuedRemoved
  parked="$(field parkedAtRegister "$rec")" || return 1
  outer="$(field parkedAtOuterResolve "$rec")" || return 1
  atRegister="$(field startedAtRegisterDelta "$rec")" || return 1
  parkedAfter="$(field parkedAfterPass "$rec")" || return 1
  started="$(started_delta "$rec")" || return 1
  native="$(field nativeAfterPass "$rec")" || return 1
  late="$(field lateDelta "$rec")" || return 1
  withdrawn="$(field withdrawn "$rec")" || return 1
  queuedRemoved="$(field queuedRemoved "$rec")" || return 1
  is_nat "$parked" && is_nat "$outer" && is_nat "$atRegister" && is_nat "$parkedAfter" && is_nat "$native" &&
    is_nat "$late" && is_nat "$withdrawn" && is_nat "$queuedRemoved" || return 1
  [ "$parked" -eq 1 ] && [ "$outer" -eq 0 ] && [ "$atRegister" -eq 0 ] && [ "$parkedAfter" -eq 0 ] &&
    [ "$started" -eq 0 ] && [ "$native" -eq 0 ] && [ "$late" -eq 0 ] && [ "$withdrawn" -eq 1 ] &&
    [ "$queuedRemoved" -eq 1 ]
}

# --- RC1 — a cancellation withdraws a queued resolution before it starts —————————————————————————————————————
check_rc1() {
  local out status
  local -a control_records=() canceled_records=()
  local control_line canceled_line control_body canceled_body
  local c_parked c_atRegister c_started c_native
  local x_parked x_outer x_atRegister x_parkedAfter x_started x_native x_late x_withdrawn x_queuedRemoved
  local control_started canceled_started

  out="$(bounded lake exe controls --runtime-resolve-cancel)"
  status=$?
  [ "$status" -eq 124 ] &&
    setup_error "RC1: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
      "invocation: lake exe controls --runtime-resolve-cancel" \
      "no record was read, so nothing is asserted either way"
  require_header "$out"

  mapfile -t control_records < <(grep '^resolveCancel|control|' <<<"$out" || true)
  [ "${#control_records[@]}" -eq 1 ] ||
    setup_error "RC1: the control record is missing or repeated" \
      "expected exactly one resolveCancel|control| record from --runtime-resolve-cancel, saw ${#control_records[@]}" \
      "an absent dedicated mode or record is a setup failure, not a check result" \
      "executable exit status: $status (reported for diagnosis; the missing record is the setup failure)"

  mapfile -t canceled_records < <(grep '^resolveCancel|canceled|' <<<"$out" || true)
  [ "${#canceled_records[@]}" -eq 1 ] ||
    setup_error "RC1: the cancelled record is missing or repeated" \
      "expected exactly one resolveCancel|canceled| record from --runtime-resolve-cancel, saw ${#canceled_records[@]}" \
      "an absent dedicated mode or record is a setup failure, not a check result" \
      "executable exit status: $status (reported for diagnosis; the missing record is the setup failure)"

  control_line="${control_records[0]}"
  control_body="${control_line#resolveCancel|control|}"
  record_is "$control_body" parkedAtRegister startedAtRegisterDelta startedDelta nativeAfter ||
    setup_error "RC1: the control record is not the fixture's shape" \
      "expected exactly parkedAtRegister/startedAtRegisterDelta/startedDelta/nativeAfter with nonempty values: [$control_line]"

  canceled_line="${canceled_records[0]}"
  canceled_body="${canceled_line#resolveCancel|canceled|}"
  record_is "$canceled_body" parkedAtRegister parkedAtOuterResolve startedAtRegisterDelta parkedAfterPass \
    startedDelta nativeAfterPass lateDelta withdrawn queuedRemoved ||
    setup_error "RC1: the cancelled record is not the fixture's shape" \
      "expected exactly parkedAtRegister/parkedAtOuterResolve/startedAtRegisterDelta/parkedAfterPass/startedDelta/nativeAfterPass/lateDelta/withdrawn/queuedRemoved with nonempty values: [$canceled_line]"

  # Every compared value is bound to its own record's named field before it is read.
  bound_nat_field c_parked parkedAtRegister "$control_body" "RC1 control record"
  bound_nat_field c_atRegister startedAtRegisterDelta "$control_body" "RC1 control record"
  bound_nat_field c_started startedDelta "$control_body" "RC1 control record"
  bound_nat_field c_native nativeAfter "$control_body" "RC1 control record"

  bound_nat_field x_parked parkedAtRegister "$canceled_body" "RC1 cancelled record"
  bound_nat_field x_outer parkedAtOuterResolve "$canceled_body" "RC1 cancelled record"
  bound_nat_field x_atRegister startedAtRegisterDelta "$canceled_body" "RC1 cancelled record"
  bound_nat_field x_parkedAfter parkedAfterPass "$canceled_body" "RC1 cancelled record"
  bound_nat_field x_started startedDelta "$canceled_body" "RC1 cancelled record"
  bound_nat_field x_native nativeAfterPass "$canceled_body" "RC1 cancelled record"
  bound_nat_field x_late lateDelta "$canceled_body" "RC1 cancelled record"
  bound_nat_field x_withdrawn withdrawn "$canceled_body" "RC1 cancelled record"
  bound_nat_field x_queuedRemoved queuedRemoved "$canceled_body" "RC1 cancelled record"

  # The same started detector reads both records. The affirmative control must hold before the cancelled
  # reading means anything: a detector that cannot see a lookup run in the control says nothing about one that
  # did not run here.
  control_started="$(started_delta "$control_body")" ||
    setup_error "RC1: the affirmative control's startedDelta cannot be read" "record: [$control_line]"
  canceled_started="$(started_delta "$canceled_body")" ||
    setup_error "RC1: the cancelled record's startedDelta cannot be read" "record: [$canceled_line]"

  # The affirmative control is a precondition of the cancelled reading and of the executable's own diagnostic:
  # an invalid control remains a setup error with exit 2 even when the status is nonzero, because the detector
  # it exercises has not yet shown that it can see a lookup run.
  control_ok "$control_body" ||
    setup_error "RC1: the affirmative control did not hold" \
      "parkedAtRegister=$c_parked (expected 1: a registration was observed at the acknowledgement)" \
      "startedAtRegisterDelta=$c_atRegister (expected 0: no lookup had started at the acknowledgement)" \
      "startedDelta=$control_started (expected 1: the detector must see a lookup that runs)" \
      "nativeAfter=$c_native (expected 0: the native submission did not outlive the resolution)" \
      "the affirmative control is a precondition of the cancelled reading, not this check's Then"

  # Complete, well-shaped records have been parsed and the affirmative control holds: from here the
  # executable's own status is evidence, not context. The timeout, absent, repeated, malformed and non-numeric
  # cases above are setup errors; a nonzero status with records that parsed and a valid control is the
  # executable's diagnostic rejecting the readings this check asserts.
  [ "$status" -eq 0 ] ||
    fail "RC1: the control executable rejected its own readings" \
      "lake exe controls --runtime-resolve-cancel exited $status after printing complete, well-shaped records" \
      "the records were parsed and the affirmative control held, so the exit status is this check's evidence rather than context"

  canceled_ok "$canceled_body" ||
    fail "RC1 Then: the cancelled queued resolution was not withdrawn before the lookup started" \
      "parkedAtRegister=$x_parked (expected 1: the same acknowledgement saw a registration)" \
      "parkedAtOuterResolve=$x_outer (expected 0: the registration was withdrawn before the outer handle was resolved)" \
      "startedAtRegisterDelta=$x_atRegister (expected 0: no lookup had started when cancellation ran)" \
      "parkedAfterPass=$x_parkedAfter (expected 0: the registration is gone after the explicit pass)" \
      "startedDelta=$x_started (expected 0: the same detector that read $control_started in the affirmative control)" \
      "nativeAfterPass=$x_native (expected 0: no native submission survived the cancelled pass)" \
      "lateDelta=$x_late (expected 0: no late completion followed the cancellation)" \
      "withdrawn=$x_withdrawn (expected 1: the withdrawal removed the registration)" \
      "queuedRemoved=$x_queuedRemoved (expected 1: the queued native submission was removed)" \
      "executable exit status: $status (zero: the invocation's diagnostic accepted its readings)"

  printf 'RC1 ok: control parkedAtRegister=%s startedDelta=%s; cancelled parkedAtRegister=%s parkedAtOuterResolve=%s parkedAfterPass=%s startedDelta=%s withdrawn=%s queuedRemoved=%s — the queued lookup was withdrawn and never started\n' \
    "$c_parked" "$control_started" "$x_parked" "$x_outer" "$x_parkedAfter" "$x_started" "$x_withdrawn" "$x_queuedRemoved"
}

case "${1:-}" in
RC1) check_rc1 ;;
*)
  printf 'usage: bash tests/resolve-cancel-contract.sh RC1\n' >&2
  exit 2
  ;;
esac

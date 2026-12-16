#!/usr/bin/env bash
#
# The native heterogeneous select contract: three-arm heterogeneous select (SL1), timer-as-effect
# winner and loser retirement (SL2), atomic loser-waiter retirement and cancellation withdrawal
# (SL3), homogeneous select-cancels-nothing and producer non-cancellation (SL4), and a ParkedLane
# step running the three-arm select with idle reaping (SL5). See tests/select-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/select-contract.sh SL1
#   nix develop -c bash tests/select-contract.sh SL2
#   nix develop -c bash tests/select-contract.sh SL3
#   nix develop -c bash tests/select-contract.sh SL4
#   nix develop -c bash tests/select-contract.sh SL5
#
# The fixture builds the public controls executable as setup and drives
# `lake exe controls --select-contract <scenario>`. The control prints the baseline header and one
# `record:selectcontract|case=<scenario>|...` line, or the setup marker
# `record:selectcontract|case=<scenario>|setupError=<text>`; it emits no stage markers. The shell
# owns every assertion about the record's named fields. Exit 0 when the selected scenario's Then
# holds; 1 when its own Then fails; 2 on a setup condition before the assertion — missing or
# repeated record, missing or repeated or malformed field, malformed record, missing baseline
# header, failed build or run, unknown selector, or the external watchdog.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_SELECT_WATCHDOG:-300}"

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

# tokens <record-body> — the |-separated fields of a record body, one per line, newline terminated
# so a `read` loop delivers the final field.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record-body> — the value of the record body's single `key=` field. Exits nonzero when
# the key is absent, repeated or empty, so a value is never bound from a neighbouring field, from a
# repeat of the key, or from the tail of a longer one.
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

# bound_field <variable> <key> <record-body> <what> — set <variable> to the record body's single
# nonempty `key` value, or report a setup error naming <what>. Writes through `printf -v` so a setup
# error exits this shell rather than a command-substitution subshell.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record=[$rec]"
  printf -v "$var" '%s' "$val"
}

# record_is <record-body> <field>... — true when the body splits into exactly the named `key=value`
# fields, in that order, each nonempty and appearing once. An extra, missing, empty, reordered or
# duplicated field is rejected, so a near miss that keeps the expected tokens cannot pass.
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

# require_nat_field <scenario> <record-body> <key> — the named field is a decimal Nat. A non-number
# is a malformed field: setup, not the Then.
require_nat_field() {
  local scenario="$1" rec="$2" key="$3" value
  value="$(field "$key" "$rec")" ||
    setup_error "${scenario}: ${key} is missing, repeated or empty" "record=[$rec]"
  case "$value" in
    '' | *[!0-9]*)
      setup_error "${scenario}: ${key}=${value} is not a decimal Nat" "record=[$rec]"
      ;;
  esac
}

out=""

run_case() {
  local scenario="$1" status=0 marker
  lake build controls >/dev/null 2>&1 ||
    setup_error "the controls executable did not build" "invocation: lake build controls"
  out="$(timeout "$watchdog_seconds" lake exe controls --select-contract "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${scenario}: the control did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "invocation: lake exe controls --select-contract ${scenario}" "output=[$out]"
  fi
  marker="$(printf '%s\n' "$out" \
    | grep "^record:selectcontract|case=${scenario}|setupError=" \
    | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "${scenario}: the control reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${scenario}: controls exited $status before the scenario's assertion" "output=[$out]"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<<"$out"; then
    setup_error "${scenario}: the controls executable did not print its baseline header" "output=[$out]"
  fi
}

record_lines() {
  local scenario="$1"
  printf '%s\n' "$out" \
    | grep "^record:selectcontract|case=${scenario}|" \
    | grep -v -e '|setupError=' -e '|stage=' || true
}

# select_record <scenario> <variable> — bind <variable> to the single record body for <scenario>
# (the record line without its `record:selectcontract|case=<scenario>|` prefix), or report setup.
select_record() {
  local scenario="$1" var_name="$2" line
  local -a lines=()
  mapfile -t lines < <(record_lines "$scenario")
  if [ "${#lines[@]}" -ne 1 ]; then
    setup_error "${scenario}: expected exactly one record:selectcontract|case=${scenario}| line, saw ${#lines[@]}" \
      "output=[$out]"
  fi
  line="${lines[0]}"
  case "$line" in
    "record:selectcontract|case=${scenario}|"?*) : ;;
    *)
      setup_error "${scenario}: the selected line does not carry the record prefix" "line=[$line]"
      ;;
  esac
  printf -v "$var_name" '%s' "${line#record:selectcontract|case=${scenario}|}"
}

# --- SL1 — three-arm heterogeneous select ————————————————————————————————————————————————————————————

sl1_fields="readyTag readyValue readyReadWaiters readyPending \
  parkedPreReadWaiters parkedPreWakeWaiters parkedPrePending \
  parkedTag parkedValue parkedReadWaiters parkedWakeWaiters parkedPending \
  timerPreReadWaiters timerPreWakeWaiters timerPrePending timerAdvance \
  timerTag timerValue timerReadWaiters timerWakeWaiters timerPending"

# sl1_ok <record-body> — the record is exactly the SL1 fields and every observation holds: an
# already-ready later wake cell wins with the earlier read registration and timer withdrawn, a
# parked wake completion wins with the read waiter and timer withdrawn, and a harness timer arm
# wins with both cell waiters withdrawn. The pre-winner counts are positive affirmative controls.
sl1_ok() {
  local rec="$1"
  record_is "$rec" $sl1_fields || return 1
  local readyTag readyValue readyReadWaiters readyPending
  local parkedPreReadWaiters parkedPreWakeWaiters parkedPrePending
  local parkedTag parkedValue parkedReadWaiters parkedWakeWaiters parkedPending
  local timerPreReadWaiters timerPreWakeWaiters timerPrePending timerAdvance
  local timerTag timerValue timerReadWaiters timerWakeWaiters timerPending
  readyTag="$(field readyTag "$rec")" || return 1
  readyValue="$(field readyValue "$rec")" || return 1
  readyReadWaiters="$(field readyReadWaiters "$rec")" || return 1
  readyPending="$(field readyPending "$rec")" || return 1
  parkedPreReadWaiters="$(field parkedPreReadWaiters "$rec")" || return 1
  parkedPreWakeWaiters="$(field parkedPreWakeWaiters "$rec")" || return 1
  parkedPrePending="$(field parkedPrePending "$rec")" || return 1
  parkedTag="$(field parkedTag "$rec")" || return 1
  parkedValue="$(field parkedValue "$rec")" || return 1
  parkedReadWaiters="$(field parkedReadWaiters "$rec")" || return 1
  parkedWakeWaiters="$(field parkedWakeWaiters "$rec")" || return 1
  parkedPending="$(field parkedPending "$rec")" || return 1
  timerPreReadWaiters="$(field timerPreReadWaiters "$rec")" || return 1
  timerPreWakeWaiters="$(field timerPreWakeWaiters "$rec")" || return 1
  timerPrePending="$(field timerPrePending "$rec")" || return 1
  timerAdvance="$(field timerAdvance "$rec")" || return 1
  timerTag="$(field timerTag "$rec")" || return 1
  timerValue="$(field timerValue "$rec")" || return 1
  timerReadWaiters="$(field timerReadWaiters "$rec")" || return 1
  timerWakeWaiters="$(field timerWakeWaiters "$rec")" || return 1
  timerPending="$(field timerPending "$rec")" || return 1
  [ "$readyTag" = "wake" ] || return 1
  [ "$readyValue" = "7" ] || return 1
  [ "$readyReadWaiters" = "0" ] || return 1
  [ "$readyPending" = "0" ] || return 1
  [ "$parkedPreReadWaiters" = "1" ] || return 1
  [ "$parkedPreWakeWaiters" = "1" ] || return 1
  [ "$parkedPrePending" = "1" ] || return 1
  [ "$parkedTag" = "wake" ] || return 1
  [ "$parkedValue" = "42" ] || return 1
  [ "$parkedReadWaiters" = "0" ] || return 1
  [ "$parkedWakeWaiters" = "0" ] || return 1
  [ "$parkedPending" = "0" ] || return 1
  [ "$timerPreReadWaiters" = "1" ] || return 1
  [ "$timerPreWakeWaiters" = "1" ] || return 1
  [ "$timerPrePending" = "1" ] || return 1
  [ "$timerAdvance" = "yes" ] || return 1
  [ "$timerTag" = "idle" ] || return 1
  [ "$timerValue" = "idle" ] || return 1
  [ "$timerReadWaiters" = "0" ] || return 1
  [ "$timerWakeWaiters" = "0" ] || return 1
  [ "$timerPending" = "0" ] || return 1
}

check_sl1() {
  local body good near
  local readyTag readyValue readyReadWaiters readyPending
  local parkedPreReadWaiters parkedPreWakeWaiters parkedPrePending
  local parkedTag parkedValue parkedReadWaiters parkedWakeWaiters parkedPending
  local timerPreReadWaiters timerPreWakeWaiters timerPrePending timerAdvance
  local timerTag timerValue timerReadWaiters timerWakeWaiters timerPending
  local key

  run_case SL1
  select_record SL1 body
  record_is "$body" $sl1_fields ||
    setup_error "SL1: the record is not the fixture's shape" \
      "expected exactly readyTag/readyValue/readyReadWaiters/readyPending/parkedPreReadWaiters/parkedPreWakeWaiters/parkedPrePending/parkedTag/parkedValue/parkedReadWaiters/parkedWakeWaiters/parkedPending/timerPreReadWaiters/timerPreWakeWaiters/timerPrePending/timerAdvance/timerTag/timerValue/timerReadWaiters/timerWakeWaiters/timerPending with nonempty values: [$body]"
  for key in readyReadWaiters readyPending parkedPreReadWaiters parkedPreWakeWaiters \
    parkedPrePending parkedReadWaiters parkedWakeWaiters parkedPending \
    timerPreReadWaiters timerPreWakeWaiters timerPrePending \
    timerReadWaiters timerWakeWaiters timerPending; do
    require_nat_field SL1 "$body" "$key"
  done

  good='readyTag=wake|readyValue=7|readyReadWaiters=0|readyPending=0|parkedPreReadWaiters=1|parkedPreWakeWaiters=1|parkedPrePending=1|parkedTag=wake|parkedValue=42|parkedReadWaiters=0|parkedWakeWaiters=0|parkedPending=0|timerPreReadWaiters=1|timerPreWakeWaiters=1|timerPrePending=1|timerAdvance=yes|timerTag=idle|timerValue=idle|timerReadWaiters=0|timerWakeWaiters=0|timerPending=0'
  sl1_ok "$good" ||
    setup_error "SL1: the detector rejected a well-formed record" \
      "the detector's own control, not the SL1 Then"
  for near in \
    "${good/readyTag=wake/readyTag=read}" \
    "${good/readyValue=7/readyValue=8}" \
    "${good/readyReadWaiters=0/readyReadWaiters=1}" \
    "${good/readyPending=0/readyPending=1}" \
    "${good/parkedPreReadWaiters=1/parkedPreReadWaiters=0}" \
    "${good/parkedPreWakeWaiters=1/parkedPreWakeWaiters=0}" \
    "${good/parkedPrePending=1/parkedPrePending=0}" \
    "${good/parkedTag=wake/parkedTag=idle}" \
    "${good/parkedValue=42/parkedValue=7}" \
    "${good/parkedReadWaiters=0/parkedReadWaiters=1}" \
    "${good/parkedWakeWaiters=0/parkedWakeWaiters=1}" \
    "${good/parkedPending=0/parkedPending=1}" \
    "${good/timerPreReadWaiters=1/timerPreReadWaiters=0}" \
    "${good/timerPreWakeWaiters=1/timerPreWakeWaiters=0}" \
    "${good/timerPrePending=1/timerPrePending=0}" \
    "${good/timerAdvance=yes/timerAdvance=no}" \
    "${good/timerTag=idle/timerTag=wake}" \
    "${good/timerValue=idle/timerValue=9}" \
    "${good/timerReadWaiters=0/timerReadWaiters=1}" \
    "${good/timerWakeWaiters=0/timerWakeWaiters=1}" \
    "${good/timerPending=0/timerPending=1}" \
    "${good/readyPending=0/readyPending=0|readyPending=0}" \
    "${good/readyTag=wake|readyValue=7/readyValue=7|readyTag=wake}" \
    "${good/readyValue=7/readyValue=}" \
    "${good/|timerPending=0/}"; do
    if sl1_ok "$near"; then
      setup_error "SL1: the detector accepted a near miss" "record: [$near]" \
        "the detector's own control, not the SL1 Then"
    fi
  done
  printf 'SL1 control: rejected a wrong winner, wrong payload, retained read/wake waiter, retained timer, missing pre-winner affirmative reading, and missing, repeated, reordered or empty fields\n'

  bound_field readyTag readyTag "$body" "SL1 Then"
  bound_field readyValue readyValue "$body" "SL1 Then"
  bound_field readyReadWaiters readyReadWaiters "$body" "SL1 Then"
  bound_field readyPending readyPending "$body" "SL1 Then"
  bound_field parkedPreReadWaiters parkedPreReadWaiters "$body" "SL1 Then"
  bound_field parkedPreWakeWaiters parkedPreWakeWaiters "$body" "SL1 Then"
  bound_field parkedPrePending parkedPrePending "$body" "SL1 Then"
  bound_field parkedTag parkedTag "$body" "SL1 Then"
  bound_field parkedValue parkedValue "$body" "SL1 Then"
  bound_field parkedReadWaiters parkedReadWaiters "$body" "SL1 Then"
  bound_field parkedWakeWaiters parkedWakeWaiters "$body" "SL1 Then"
  bound_field parkedPending parkedPending "$body" "SL1 Then"
  bound_field timerPreReadWaiters timerPreReadWaiters "$body" "SL1 Then"
  bound_field timerPreWakeWaiters timerPreWakeWaiters "$body" "SL1 Then"
  bound_field timerPrePending timerPrePending "$body" "SL1 Then"
  bound_field timerAdvance timerAdvance "$body" "SL1 Then"
  bound_field timerTag timerTag "$body" "SL1 Then"
  bound_field timerValue timerValue "$body" "SL1 Then"
  bound_field timerReadWaiters timerReadWaiters "$body" "SL1 Then"
  bound_field timerWakeWaiters timerWakeWaiters "$body" "SL1 Then"
  bound_field timerPending timerPending "$body" "SL1 Then"
  if ! sl1_ok "$body"; then
    fail "SL1 Then: the three-arm heterogeneous select did not bind the winning arm's mapped value and withdraw the losing registrations" \
      "ready: tag=$readyTag value=$readyValue readWaiters=$readyReadWaiters pending=$readyPending (expected wake, 7, 0, 0)" \
      "parked: pre=($parkedPreReadWaiters,$parkedPreWakeWaiters,$parkedPrePending) tag=$parkedTag value=$parkedValue post=($parkedReadWaiters,$parkedWakeWaiters,$parkedPending) (expected pre=(1,1,1), wake, 42, post=(0,0,0))" \
      "timer: pre=($timerPreReadWaiters,$timerPreWakeWaiters,$timerPrePending) advance=$timerAdvance tag=$timerTag value=$timerValue post=($timerReadWaiters,$timerWakeWaiters,$timerPending) (expected pre=(1,1,1), yes, idle, idle, post=(0,0,0))" \
      "record=[$body]"
  fi

  printf 'SL1 ok: readyTag=%s readyValue=%s readyReadWaiters=%s readyPending=%s parkedTag=%s parkedValue=%s parkedReadWaiters=%s parkedWakeWaiters=%s parkedPending=%s timerAdvance=%s timerTag=%s timerReadWaiters=%s timerWakeWaiters=%s timerPending=%s\n' \
    "$readyTag" "$readyValue" "$readyReadWaiters" "$readyPending" \
    "$parkedTag" "$parkedValue" "$parkedReadWaiters" "$parkedWakeWaiters" "$parkedPending" \
    "$timerAdvance" "$timerTag" "$timerReadWaiters" "$timerWakeWaiters" "$timerPending"
}

# --- SL2 — timer-as-effect winner and loser retirement ———————————————————————————————————————————————

sl2_fields="timerPrePending timerPreCellWaiters timerAdvance timerTag timerValue \
  timerPostCellWaiters timerPostPending timerPostAdvancePending \
  cellPrePending cellPreCellWaiters cellTag cellValue \
  cellPostCellWaiters cellPostPending cellLateAdvance cellIdleContinuations cellLatePending"

# sl2_ok <record-body> — the record is exactly the SL2 fields and every observation holds: the
# parked timer arm fires as winner on harness advance and retires the cell waiter, and a cell
# winner retires the timer wheel entry synchronously before its continuation so a later advance
# finds nothing to fire.
sl2_ok() {
  local rec="$1"
  record_is "$rec" $sl2_fields || return 1
  local timerPrePending timerPreCellWaiters timerAdvance timerTag timerValue
  local timerPostCellWaiters timerPostPending timerPostAdvancePending
  local cellPrePending cellPreCellWaiters cellTag cellValue
  local cellPostCellWaiters cellPostPending cellLateAdvance cellIdleContinuations cellLatePending
  timerPrePending="$(field timerPrePending "$rec")" || return 1
  timerPreCellWaiters="$(field timerPreCellWaiters "$rec")" || return 1
  timerAdvance="$(field timerAdvance "$rec")" || return 1
  timerTag="$(field timerTag "$rec")" || return 1
  timerValue="$(field timerValue "$rec")" || return 1
  timerPostCellWaiters="$(field timerPostCellWaiters "$rec")" || return 1
  timerPostPending="$(field timerPostPending "$rec")" || return 1
  timerPostAdvancePending="$(field timerPostAdvancePending "$rec")" || return 1
  cellPrePending="$(field cellPrePending "$rec")" || return 1
  cellPreCellWaiters="$(field cellPreCellWaiters "$rec")" || return 1
  cellTag="$(field cellTag "$rec")" || return 1
  cellValue="$(field cellValue "$rec")" || return 1
  cellPostCellWaiters="$(field cellPostCellWaiters "$rec")" || return 1
  cellPostPending="$(field cellPostPending "$rec")" || return 1
  cellLateAdvance="$(field cellLateAdvance "$rec")" || return 1
  cellIdleContinuations="$(field cellIdleContinuations "$rec")" || return 1
  cellLatePending="$(field cellLatePending "$rec")" || return 1
  [ "$timerPrePending" = "1" ] || return 1
  [ "$timerPreCellWaiters" = "1" ] || return 1
  [ "$timerAdvance" = "yes" ] || return 1
  [ "$timerTag" = "idle" ] || return 1
  [ "$timerValue" = "idle" ] || return 1
  [ "$timerPostCellWaiters" = "0" ] || return 1
  [ "$timerPostPending" = "0" ] || return 1
  [ "$timerPostAdvancePending" = "0" ] || return 1
  [ "$cellPrePending" = "1" ] || return 1
  [ "$cellPreCellWaiters" = "1" ] || return 1
  [ "$cellTag" = "cell" ] || return 1
  [ "$cellValue" = "11" ] || return 1
  [ "$cellPostCellWaiters" = "0" ] || return 1
  [ "$cellPostPending" = "0" ] || return 1
  [ "$cellLateAdvance" = "no" ] || return 1
  [ "$cellIdleContinuations" = "0" ] || return 1
  [ "$cellLatePending" = "0" ] || return 1
}

check_sl2() {
  local body good near
  local timerPrePending timerPreCellWaiters timerAdvance timerTag timerValue
  local timerPostCellWaiters timerPostPending timerPostAdvancePending
  local cellPrePending cellPreCellWaiters cellTag cellValue
  local cellPostCellWaiters cellPostPending cellLateAdvance cellIdleContinuations cellLatePending
  local key

  run_case SL2
  select_record SL2 body
  record_is "$body" $sl2_fields ||
    setup_error "SL2: the record is not the fixture's shape" \
      "expected exactly timerPrePending/timerPreCellWaiters/timerAdvance/timerTag/timerValue/timerPostCellWaiters/timerPostPending/timerPostAdvancePending/cellPrePending/cellPreCellWaiters/cellTag/cellValue/cellPostCellWaiters/cellPostPending/cellLateAdvance/cellIdleContinuations/cellLatePending with nonempty values: [$body]"
  for key in timerPrePending timerPreCellWaiters timerPostCellWaiters timerPostPending \
    timerPostAdvancePending cellPrePending cellPreCellWaiters cellPostCellWaiters \
    cellPostPending cellIdleContinuations cellLatePending; do
    require_nat_field SL2 "$body" "$key"
  done

  good='timerPrePending=1|timerPreCellWaiters=1|timerAdvance=yes|timerTag=idle|timerValue=idle|timerPostCellWaiters=0|timerPostPending=0|timerPostAdvancePending=0|cellPrePending=1|cellPreCellWaiters=1|cellTag=cell|cellValue=11|cellPostCellWaiters=0|cellPostPending=0|cellLateAdvance=no|cellIdleContinuations=0|cellLatePending=0'
  sl2_ok "$good" ||
    setup_error "SL2: the detector rejected a well-formed record" \
      "the detector's own control, not the SL2 Then"
  for near in \
    "${good/timerPrePending=1/timerPrePending=0}" \
    "${good/timerPreCellWaiters=1/timerPreCellWaiters=0}" \
    "${good/timerAdvance=yes/timerAdvance=no}" \
    "${good/timerTag=idle/timerTag=cell}" \
    "${good/timerValue=idle/timerValue=11}" \
    "${good/timerPostCellWaiters=0/timerPostCellWaiters=1}" \
    "${good/timerPostPending=0/timerPostPending=1}" \
    "${good/timerPostAdvancePending=0/timerPostAdvancePending=1}" \
    "${good/cellPrePending=1/cellPrePending=0}" \
    "${good/cellPreCellWaiters=1/cellPreCellWaiters=0}" \
    "${good/cellTag=cell/cellTag=idle}" \
    "${good/cellValue=11/cellValue=12}" \
    "${good/cellPostCellWaiters=0/cellPostCellWaiters=1}" \
    "${good/cellPostPending=0/cellPostPending=1}" \
    "${good/cellLateAdvance=no/cellLateAdvance=yes}" \
    "${good/cellIdleContinuations=0/cellIdleContinuations=1}" \
    "${good/cellLatePending=0/cellLatePending=1}" \
    "${good/cellPostPending=0/cellPostPending=0|cellPostPending=0}" \
    "${good/timerPrePending=1|timerPreCellWaiters=1/timerPreCellWaiters=1|timerPrePending=1}" \
    "${good/cellValue=11/cellValue=}" \
    "${good/|cellLatePending=0/}"; do
    if sl2_ok "$near"; then
      setup_error "SL2: the detector accepted a near miss" "record: [$near]" \
        "the detector's own control, not the SL2 Then"
    fi
  done
  printf 'SL2 control: rejected a timer that did not fire, a wrong winner or value, a retained cell waiter or timer entry, a late fire, a missing pre-winner affirmative reading, and missing, repeated, reordered or empty fields\n'

  bound_field timerPrePending timerPrePending "$body" "SL2 Then"
  bound_field timerPreCellWaiters timerPreCellWaiters "$body" "SL2 Then"
  bound_field timerAdvance timerAdvance "$body" "SL2 Then"
  bound_field timerTag timerTag "$body" "SL2 Then"
  bound_field timerValue timerValue "$body" "SL2 Then"
  bound_field timerPostCellWaiters timerPostCellWaiters "$body" "SL2 Then"
  bound_field timerPostPending timerPostPending "$body" "SL2 Then"
  bound_field timerPostAdvancePending timerPostAdvancePending "$body" "SL2 Then"
  bound_field cellPrePending cellPrePending "$body" "SL2 Then"
  bound_field cellPreCellWaiters cellPreCellWaiters "$body" "SL2 Then"
  bound_field cellTag cellTag "$body" "SL2 Then"
  bound_field cellValue cellValue "$body" "SL2 Then"
  bound_field cellPostCellWaiters cellPostCellWaiters "$body" "SL2 Then"
  bound_field cellPostPending cellPostPending "$body" "SL2 Then"
  bound_field cellLateAdvance cellLateAdvance "$body" "SL2 Then"
  bound_field cellIdleContinuations cellIdleContinuations "$body" "SL2 Then"
  bound_field cellLatePending cellLatePending "$body" "SL2 Then"
  if ! sl2_ok "$body"; then
    fail "SL2 Then: the timer arm did not win on advance or retire as a loser, or the cell winner did not retire the timer synchronously" \
      "timer: pre=($timerPrePending,$timerPreCellWaiters) advance=$timerAdvance tag=$timerTag value=$timerValue post=($timerPostCellWaiters,$timerPostPending,$timerPostAdvancePending) (expected pre=(1,1), yes, idle, idle, post=(0,0,0))" \
      "cell: pre=($cellPrePending,$cellPreCellWaiters) tag=$cellTag value=$cellValue post=($cellPostCellWaiters,$cellPostPending) lateAdvance=$cellLateAdvance idleContinuations=$cellIdleContinuations latePending=$cellLatePending (expected pre=(1,1), cell, 11, post=(0,0), no, 0, 0)" \
      "record=[$body]"
  fi

  printf 'SL2 ok: timerPrePending=%s timerPreCellWaiters=%s timerAdvance=%s timerTag=%s timerPostCellWaiters=%s timerPostPending=%s cellTag=%s cellValue=%s cellPostCellWaiters=%s cellPostPending=%s cellLateAdvance=%s cellIdleContinuations=%s\n' \
    "$timerPrePending" "$timerPreCellWaiters" "$timerAdvance" "$timerTag" \
    "$timerPostCellWaiters" "$timerPostPending" "$cellTag" "$cellValue" \
    "$cellPostCellWaiters" "$cellPostPending" "$cellLateAdvance" "$cellIdleContinuations"
}

# --- SL3 — atomic loser-waiter retirement and cancellation withdrawal —————————————————————————————————

sl3_fields="readWinPreReadWaiters readWinPreWakeWaiters readWinPrePending \
  readWinTag readWinValue readWinReadWaiters readWinWakeWaiters readWinPending \
  readWinContinuations readWinWakeValue \
  cancelPreReadWaiters cancelPreWakeWaiters cancelPrePending \
  cancelReadWaiters cancelWakeWaiters cancelPending cancelContinuations"

# sl3_ok <record-body> — the record is exactly the SL3 fields and every observation holds: the read
# winner retires the wake waiter and timer before its continuation, leaves the wake value available,
# and runs one continuation; cancelling the selecting task withdraws both cell waiters and the timer
# and runs no continuation. The pre-winner counts are positive affirmative controls.
sl3_ok() {
  local rec="$1"
  record_is "$rec" $sl3_fields || return 1
  local readWinPreReadWaiters readWinPreWakeWaiters readWinPrePending
  local readWinTag readWinValue readWinReadWaiters readWinWakeWaiters readWinPending
  local readWinContinuations readWinWakeValue
  local cancelPreReadWaiters cancelPreWakeWaiters cancelPrePending
  local cancelReadWaiters cancelWakeWaiters cancelPending cancelContinuations
  readWinPreReadWaiters="$(field readWinPreReadWaiters "$rec")" || return 1
  readWinPreWakeWaiters="$(field readWinPreWakeWaiters "$rec")" || return 1
  readWinPrePending="$(field readWinPrePending "$rec")" || return 1
  readWinTag="$(field readWinTag "$rec")" || return 1
  readWinValue="$(field readWinValue "$rec")" || return 1
  readWinReadWaiters="$(field readWinReadWaiters "$rec")" || return 1
  readWinWakeWaiters="$(field readWinWakeWaiters "$rec")" || return 1
  readWinPending="$(field readWinPending "$rec")" || return 1
  readWinContinuations="$(field readWinContinuations "$rec")" || return 1
  readWinWakeValue="$(field readWinWakeValue "$rec")" || return 1
  cancelPreReadWaiters="$(field cancelPreReadWaiters "$rec")" || return 1
  cancelPreWakeWaiters="$(field cancelPreWakeWaiters "$rec")" || return 1
  cancelPrePending="$(field cancelPrePending "$rec")" || return 1
  cancelReadWaiters="$(field cancelReadWaiters "$rec")" || return 1
  cancelWakeWaiters="$(field cancelWakeWaiters "$rec")" || return 1
  cancelPending="$(field cancelPending "$rec")" || return 1
  cancelContinuations="$(field cancelContinuations "$rec")" || return 1
  [ "$readWinPreReadWaiters" = "1" ] || return 1
  [ "$readWinPreWakeWaiters" = "1" ] || return 1
  [ "$readWinPrePending" = "1" ] || return 1
  [ "$readWinTag" = "read" ] || return 1
  [ "$readWinValue" = "17" ] || return 1
  [ "$readWinReadWaiters" = "0" ] || return 1
  [ "$readWinWakeWaiters" = "0" ] || return 1
  [ "$readWinPending" = "0" ] || return 1
  [ "$readWinContinuations" = "1" ] || return 1
  [ "$readWinWakeValue" = "some:23" ] || return 1
  [ "$cancelPreReadWaiters" = "1" ] || return 1
  [ "$cancelPreWakeWaiters" = "1" ] || return 1
  [ "$cancelPrePending" = "1" ] || return 1
  [ "$cancelReadWaiters" = "0" ] || return 1
  [ "$cancelWakeWaiters" = "0" ] || return 1
  [ "$cancelPending" = "0" ] || return 1
  [ "$cancelContinuations" = "0" ] || return 1
}

check_sl3() {
  local body good near
  local readWinPreReadWaiters readWinPreWakeWaiters readWinPrePending
  local readWinTag readWinValue readWinReadWaiters readWinWakeWaiters readWinPending
  local readWinContinuations readWinWakeValue
  local cancelPreReadWaiters cancelPreWakeWaiters cancelPrePending
  local cancelReadWaiters cancelWakeWaiters cancelPending cancelContinuations
  local key

  run_case SL3
  select_record SL3 body
  record_is "$body" $sl3_fields ||
    setup_error "SL3: the record is not the fixture's shape" \
      "expected exactly readWinPreReadWaiters/readWinPreWakeWaiters/readWinPrePending/readWinTag/readWinValue/readWinReadWaiters/readWinWakeWaiters/readWinPending/readWinContinuations/readWinWakeValue/cancelPreReadWaiters/cancelPreWakeWaiters/cancelPrePending/cancelReadWaiters/cancelWakeWaiters/cancelPending/cancelContinuations with nonempty values: [$body]"
  for key in readWinPreReadWaiters readWinPreWakeWaiters readWinPrePending \
    readWinReadWaiters readWinWakeWaiters readWinPending readWinContinuations \
    cancelPreReadWaiters cancelPreWakeWaiters cancelPrePending \
    cancelReadWaiters cancelWakeWaiters cancelPending cancelContinuations; do
    require_nat_field SL3 "$body" "$key"
  done

  good='readWinPreReadWaiters=1|readWinPreWakeWaiters=1|readWinPrePending=1|readWinTag=read|readWinValue=17|readWinReadWaiters=0|readWinWakeWaiters=0|readWinPending=0|readWinContinuations=1|readWinWakeValue=some:23|cancelPreReadWaiters=1|cancelPreWakeWaiters=1|cancelPrePending=1|cancelReadWaiters=0|cancelWakeWaiters=0|cancelPending=0|cancelContinuations=0'
  sl3_ok "$good" ||
    setup_error "SL3: the detector rejected a well-formed record" \
      "the detector's own control, not the SL3 Then"
  for near in \
    "${good/readWinPreReadWaiters=1/readWinPreReadWaiters=0}" \
    "${good/readWinPreWakeWaiters=1/readWinPreWakeWaiters=0}" \
    "${good/readWinPrePending=1/readWinPrePending=0}" \
    "${good/readWinTag=read/readWinTag=wake}" \
    "${good/readWinValue=17/readWinValue=23}" \
    "${good/readWinReadWaiters=0/readWinReadWaiters=1}" \
    "${good/readWinWakeWaiters=0/readWinWakeWaiters=1}" \
    "${good/readWinPending=0/readWinPending=1}" \
    "${good/readWinContinuations=1/readWinContinuations=0}" \
    "${good/readWinContinuations=1/readWinContinuations=2}" \
    "${good/readWinWakeValue=some:23/readWinWakeValue=none}" \
    "${good/cancelPreReadWaiters=1/cancelPreReadWaiters=0}" \
    "${good/cancelPreWakeWaiters=1/cancelPreWakeWaiters=0}" \
    "${good/cancelPrePending=1/cancelPrePending=0}" \
    "${good/cancelReadWaiters=0/cancelReadWaiters=1}" \
    "${good/cancelWakeWaiters=0/cancelWakeWaiters=1}" \
    "${good/cancelPending=0/cancelPending=1}" \
    "${good/cancelContinuations=0/cancelContinuations=1}" \
    "${good/readWinPending=0/readWinPending=0|readWinPending=0}" \
    "${good/readWinTag=read|readWinValue=17/readWinValue=17|readWinTag=read}" \
    "${good/readWinValue=17/readWinValue=}" \
    "${good/|cancelContinuations=0/}"; do
    if sl3_ok "$near"; then
      setup_error "SL3: the detector accepted a near miss" "record: [$near]" \
        "the detector's own control, not the SL3 Then"
    fi
  done
  printf 'SL3 control: rejected a retained cell waiter or timer, a lost losing-cell value, a second continuation, a cancellation continuation, a missing pre-winner affirmative reading, and missing, repeated, reordered or empty fields\n'

  bound_field readWinPreReadWaiters readWinPreReadWaiters "$body" "SL3 Then"
  bound_field readWinPreWakeWaiters readWinPreWakeWaiters "$body" "SL3 Then"
  bound_field readWinPrePending readWinPrePending "$body" "SL3 Then"
  bound_field readWinTag readWinTag "$body" "SL3 Then"
  bound_field readWinValue readWinValue "$body" "SL3 Then"
  bound_field readWinReadWaiters readWinReadWaiters "$body" "SL3 Then"
  bound_field readWinWakeWaiters readWinWakeWaiters "$body" "SL3 Then"
  bound_field readWinPending readWinPending "$body" "SL3 Then"
  bound_field readWinContinuations readWinContinuations "$body" "SL3 Then"
  bound_field readWinWakeValue readWinWakeValue "$body" "SL3 Then"
  bound_field cancelPreReadWaiters cancelPreReadWaiters "$body" "SL3 Then"
  bound_field cancelPreWakeWaiters cancelPreWakeWaiters "$body" "SL3 Then"
  bound_field cancelPrePending cancelPrePending "$body" "SL3 Then"
  bound_field cancelReadWaiters cancelReadWaiters "$body" "SL3 Then"
  bound_field cancelWakeWaiters cancelWakeWaiters "$body" "SL3 Then"
  bound_field cancelPending cancelPending "$body" "SL3 Then"
  bound_field cancelContinuations cancelContinuations "$body" "SL3 Then"
  if ! sl3_ok "$body"; then
    fail "SL3 Then: loser-waiter retirement was not synchronous at the winner continuation or cancellation left registrations or a continuation behind" \
      "readWin: pre=($readWinPreReadWaiters,$readWinPreWakeWaiters,$readWinPrePending) tag=$readWinTag value=$readWinValue post=($readWinReadWaiters,$readWinWakeWaiters,$readWinPending) continuations=$readWinContinuations wakeValue=$readWinWakeValue (expected pre=(1,1,1), read, 17, post=(0,0,0), 1, some:23)" \
      "cancel: pre=($cancelPreReadWaiters,$cancelPreWakeWaiters,$cancelPrePending) post=($cancelReadWaiters,$cancelWakeWaiters,$cancelPending) continuations=$cancelContinuations (expected pre=(1,1,1), post=(0,0,0), 0)" \
      "record=[$body]"
  fi

  printf 'SL3 ok: readWinPreReadWaiters=%s readWinPreWakeWaiters=%s readWinPrePending=%s readWinTag=%s readWinValue=%s readWinReadWaiters=%s readWinWakeWaiters=%s readWinPending=%s readWinContinuations=%s readWinWakeValue=%s cancelPreReadWaiters=%s cancelPreWakeWaiters=%s cancelPrePending=%s cancelReadWaiters=%s cancelWakeWaiters=%s cancelPending=%s cancelContinuations=%s\n' \
    "$readWinPreReadWaiters" "$readWinPreWakeWaiters" "$readWinPrePending" \
    "$readWinTag" "$readWinValue" "$readWinReadWaiters" "$readWinWakeWaiters" "$readWinPending" \
    "$readWinContinuations" "$readWinWakeValue" \
    "$cancelPreReadWaiters" "$cancelPreWakeWaiters" "$cancelPrePending" \
    "$cancelReadWaiters" "$cancelWakeWaiters" "$cancelPending" "$cancelContinuations"
}

# --- SL4 — homogeneous select-cancels-nothing and producer non-cancellation ————————————————————————————

sl4_fields="homIndex homValue homLoserValue newTag newValue newReadWaiters newReadValue newReadAwait"

# sl4_ok <record-body> — the record is exactly the SL4 fields and every observation holds: the
# homogeneous Task.select returns the resolved second handle's index and value and leaves the first
# handle awaitable with its later value; the new select withdraws its read registration when the
# already-resolved wake cell wins and leaves the read cell's value available and awaitable.
sl4_ok() {
  local rec="$1"
  record_is "$rec" $sl4_fields || return 1
  local homIndex homValue homLoserValue newTag newValue newReadWaiters newReadValue newReadAwait
  homIndex="$(field homIndex "$rec")" || return 1
  homValue="$(field homValue "$rec")" || return 1
  homLoserValue="$(field homLoserValue "$rec")" || return 1
  newTag="$(field newTag "$rec")" || return 1
  newValue="$(field newValue "$rec")" || return 1
  newReadWaiters="$(field newReadWaiters "$rec")" || return 1
  newReadValue="$(field newReadValue "$rec")" || return 1
  newReadAwait="$(field newReadAwait "$rec")" || return 1
  [ "$homIndex" = "1" ] || return 1
  [ "$homValue" = "20" ] || return 1
  [ "$homLoserValue" = "10" ] || return 1
  [ "$newTag" = "wake" ] || return 1
  [ "$newValue" = "7" ] || return 1
  [ "$newReadWaiters" = "0" ] || return 1
  [ "$newReadValue" = "some:17" ] || return 1
  [ "$newReadAwait" = "17" ] || return 1
}

check_sl4() {
  local body good near
  local homIndex homValue homLoserValue newTag newValue newReadWaiters newReadValue newReadAwait
  local key

  run_case SL4
  select_record SL4 body
  record_is "$body" $sl4_fields ||
    setup_error "SL4: the record is not the fixture's shape" \
      "expected exactly homIndex/homValue/homLoserValue/newTag/newValue/newReadWaiters/newReadValue/newReadAwait with nonempty values: [$body]"
  for key in homIndex homValue homLoserValue newReadWaiters newReadAwait; do
    require_nat_field SL4 "$body" "$key"
  done

  good='homIndex=1|homValue=20|homLoserValue=10|newTag=wake|newValue=7|newReadWaiters=0|newReadValue=some:17|newReadAwait=17'
  sl4_ok "$good" ||
    setup_error "SL4: the detector rejected a well-formed record" \
      "the detector's own control, not the SL4 Then"
  for near in \
    "${good/homIndex=1/homIndex=0}" \
    "${good/homValue=20/homValue=10}" \
    "${good/homLoserValue=10/homLoserValue=20}" \
    "${good/newTag=wake/newTag=read}" \
    "${good/newValue=7/newValue=17}" \
    "${good/newReadWaiters=0/newReadWaiters=1}" \
    "${good/newReadValue=some:17/newReadValue=none}" \
    "${good/newReadAwait=17/newReadAwait=0}" \
    "${good/newReadWaiters=0/newReadWaiters=0|newReadWaiters=0}" \
    "${good/homIndex=1|homValue=20/homValue=20|homIndex=1}" \
    "${good/newValue=7/newValue=}" \
    "${good/|newReadAwait=17/}"; do
    if sl4_ok "$near"; then
      setup_error "SL4: the detector accepted a near miss" "record: [$near]" \
        "the detector's own control, not the SL4 Then"
    fi
  done
  printf 'SL4 control: rejected a wrong winning index or value, a cancelled or lost homogeneous loser, a retained read waiter, a lost read value, a non-awaitable read cell, and missing, repeated, reordered or empty fields\n'

  bound_field homIndex homIndex "$body" "SL4 Then"
  bound_field homValue homValue "$body" "SL4 Then"
  bound_field homLoserValue homLoserValue "$body" "SL4 Then"
  bound_field newTag newTag "$body" "SL4 Then"
  bound_field newValue newValue "$body" "SL4 Then"
  bound_field newReadWaiters newReadWaiters "$body" "SL4 Then"
  bound_field newReadValue newReadValue "$body" "SL4 Then"
  bound_field newReadAwait newReadAwait "$body" "SL4 Then"
  if ! sl4_ok "$body"; then
    fail "SL4 Then: homogeneous select did not preserve its awaitable loser or the new select cancelled the cell producer" \
      "homogeneous: index=$homIndex value=$homValue loserValue=$homLoserValue (expected 1, 20, 10)" \
      "new select: tag=$newTag value=$newValue readWaiters=$newReadWaiters readValue=$newReadValue readAwait=$newReadAwait (expected wake, 7, 0, some:17, 17)" \
      "record=[$body]"
  fi

  printf 'SL4 ok: homIndex=%s homValue=%s homLoserValue=%s newTag=%s newValue=%s newReadWaiters=%s newReadValue=%s newReadAwait=%s\n' \
    "$homIndex" "$homValue" "$homLoserValue" "$newTag" "$newValue" \
    "$newReadWaiters" "$newReadValue" "$newReadAwait"
}

# --- SL5 — ParkedLane step three-arm select and idle reaping ————————————————————————————————————————————

sl5_fields="prePending preReadWaiters preWakeWaiters fenceFound fenceRounds advance \
  postAdvancePending checkpointWinner checkpointValue checkpointReadWaiters \
  checkpointWakeWaiters checkpointPending ticket exit finalReadWaiters \
  finalWakeWaiters finalPending"

# sl5_ok <record-body> — the record is exactly the SL5 fields and every observation holds: the
# bounded parked fence saw the timer pending and both cell waiters registered, the controller's
# advance fired the idle timer winner, the step's continuation checkpoint saw both waiters and the
# timer pending already withdrawn, the ticket and lane exit carry 900, and no registration remains.
sl5_ok() {
  local rec="$1"
  record_is "$rec" $sl5_fields || return 1
  local prePending preReadWaiters preWakeWaiters fenceFound fenceRounds advance
  local postAdvancePending checkpointWinner checkpointValue
  local checkpointReadWaiters checkpointWakeWaiters checkpointPending
  local ticket exitText finalReadWaiters finalWakeWaiters finalPending
  prePending="$(field prePending "$rec")" || return 1
  preReadWaiters="$(field preReadWaiters "$rec")" || return 1
  preWakeWaiters="$(field preWakeWaiters "$rec")" || return 1
  fenceFound="$(field fenceFound "$rec")" || return 1
  fenceRounds="$(field fenceRounds "$rec")" || return 1
  advance="$(field advance "$rec")" || return 1
  postAdvancePending="$(field postAdvancePending "$rec")" || return 1
  checkpointWinner="$(field checkpointWinner "$rec")" || return 1
  checkpointValue="$(field checkpointValue "$rec")" || return 1
  checkpointReadWaiters="$(field checkpointReadWaiters "$rec")" || return 1
  checkpointWakeWaiters="$(field checkpointWakeWaiters "$rec")" || return 1
  checkpointPending="$(field checkpointPending "$rec")" || return 1
  ticket="$(field ticket "$rec")" || return 1
  exitText="$(field exit "$rec")" || return 1
  finalReadWaiters="$(field finalReadWaiters "$rec")" || return 1
  finalWakeWaiters="$(field finalWakeWaiters "$rec")" || return 1
  finalPending="$(field finalPending "$rec")" || return 1
  case "$fenceRounds" in '' | *[!0-9]*) return 1 ;; esac
  [ "$fenceRounds" -ge 1 ] || return 1
  [ "$prePending" = "1" ] || return 1
  [ "$preReadWaiters" = "1" ] || return 1
  [ "$preWakeWaiters" = "1" ] || return 1
  [ "$fenceFound" = "yes" ] || return 1
  [ "$advance" = "yes" ] || return 1
  [ "$postAdvancePending" = "0" ] || return 1
  [ "$checkpointWinner" = "idle" ] || return 1
  [ "$checkpointValue" = "idle" ] || return 1
  [ "$checkpointReadWaiters" = "0" ] || return 1
  [ "$checkpointWakeWaiters" = "0" ] || return 1
  [ "$checkpointPending" = "0" ] || return 1
  [ "$ticket" = "900" ] || return 1
  [ "$exitText" = "done:900" ] || return 1
  [ "$finalReadWaiters" = "0" ] || return 1
  [ "$finalWakeWaiters" = "0" ] || return 1
  [ "$finalPending" = "0" ] || return 1
}

check_sl5() {
  local body good near
  local prePending preReadWaiters preWakeWaiters fenceFound fenceRounds advance
  local postAdvancePending checkpointWinner checkpointValue
  local checkpointReadWaiters checkpointWakeWaiters checkpointPending
  local ticket exitText finalReadWaiters finalWakeWaiters finalPending
  local key

  run_case SL5
  select_record SL5 body
  record_is "$body" $sl5_fields ||
    setup_error "SL5: the record is not the fixture's shape" \
      "expected exactly prePending/preReadWaiters/preWakeWaiters/fenceFound/fenceRounds/advance/postAdvancePending/checkpointWinner/checkpointValue/checkpointReadWaiters/checkpointWakeWaiters/checkpointPending/ticket/exit/finalReadWaiters/finalWakeWaiters/finalPending with nonempty values: [$body]"
  for key in prePending preReadWaiters preWakeWaiters fenceRounds postAdvancePending \
    checkpointReadWaiters checkpointWakeWaiters checkpointPending ticket \
    finalReadWaiters finalWakeWaiters finalPending; do
    require_nat_field SL5 "$body" "$key"
  done

  good='prePending=1|preReadWaiters=1|preWakeWaiters=1|fenceFound=yes|fenceRounds=2|advance=yes|postAdvancePending=0|checkpointWinner=idle|checkpointValue=idle|checkpointReadWaiters=0|checkpointWakeWaiters=0|checkpointPending=0|ticket=900|exit=done:900|finalReadWaiters=0|finalWakeWaiters=0|finalPending=0'
  sl5_ok "$good" ||
    setup_error "SL5: the detector rejected a well-formed record" \
      "the detector's own control, not the SL5 Then"
  for near in \
    "${good/prePending=1/prePending=0}" \
    "${good/preReadWaiters=1/preReadWaiters=0}" \
    "${good/preWakeWaiters=1/preWakeWaiters=0}" \
    "${good/fenceFound=yes/fenceFound=no}" \
    "${good/fenceRounds=2/fenceRounds=0}" \
    "${good/advance=yes/advance=no}" \
    "${good/postAdvancePending=0/postAdvancePending=1}" \
    "${good/checkpointWinner=idle/checkpointWinner=read}" \
    "${good/checkpointValue=idle/checkpointValue=17}" \
    "${good/checkpointReadWaiters=0/checkpointReadWaiters=1}" \
    "${good/checkpointWakeWaiters=0/checkpointWakeWaiters=1}" \
    "${good/checkpointPending=0/checkpointPending=1}" \
    "${good/ticket=900/ticket=901}" \
    "${good/exit=done:900/exit=done:901}" \
    "${good/finalReadWaiters=0/finalReadWaiters=1}" \
    "${good/finalWakeWaiters=0/finalWakeWaiters=1}" \
    "${good/finalPending=0/finalPending=1}" \
    "${good/advance=yes/advance=yes|advance=yes}" \
    "${good/fenceFound=yes|fenceRounds=2/fenceRounds=2|fenceFound=yes}" \
    "${good/ticket=900/ticket=}" \
    "${good/|finalPending=0/}"; do
    if sl5_ok "$near"; then
      setup_error "SL5: the detector accepted a near miss" "record: [$near]" \
        "the detector's own control, not the SL5 Then"
    fi
  done
  printf 'SL5 control: rejected a missing parked registration or affirmative reading, a dead fence or advance, a wrong winner value, a retained waiter or timer at the continuation or afterwards, a wrong ticket or exit, and missing, repeated, reordered or empty fields\n'

  bound_field prePending prePending "$body" "SL5 Then"
  bound_field preReadWaiters preReadWaiters "$body" "SL5 Then"
  bound_field preWakeWaiters preWakeWaiters "$body" "SL5 Then"
  bound_field fenceFound fenceFound "$body" "SL5 Then"
  bound_field fenceRounds fenceRounds "$body" "SL5 Then"
  bound_field advance advance "$body" "SL5 Then"
  bound_field postAdvancePending postAdvancePending "$body" "SL5 Then"
  bound_field checkpointWinner checkpointWinner "$body" "SL5 Then"
  bound_field checkpointValue checkpointValue "$body" "SL5 Then"
  bound_field checkpointReadWaiters checkpointReadWaiters "$body" "SL5 Then"
  bound_field checkpointWakeWaiters checkpointWakeWaiters "$body" "SL5 Then"
  bound_field checkpointPending checkpointPending "$body" "SL5 Then"
  bound_field ticket ticket "$body" "SL5 Then"
  bound_field exitText exit "$body" "SL5 Then"
  bound_field finalReadWaiters finalReadWaiters "$body" "SL5 Then"
  bound_field finalWakeWaiters finalWakeWaiters "$body" "SL5 Then"
  bound_field finalPending finalPending "$body" "SL5 Then"
  if ! sl5_ok "$body"; then
    fail "SL5 Then: the ParkedLane step's three-arm select did not park, reap idle arms at the continuation, or deliver the typed exit" \
      "pre: pending=$prePending read=$preReadWaiters wake=$preWakeWaiters found=$fenceFound rounds=$fenceRounds advance=$advance postAdvancePending=$postAdvancePending (expected pending=1 read=1 wake=1 found=yes rounds>=1 advance=yes postAdvancePending=0)" \
      "checkpoint: winner=$checkpointWinner value=$checkpointValue read=$checkpointReadWaiters wake=$checkpointWakeWaiters pending=$checkpointPending (expected idle, idle, 0, 0, 0)" \
      "result: ticket=$ticket exit=$exitText final=($finalReadWaiters,$finalWakeWaiters,$finalPending) (expected 900, done:900, (0,0,0))" \
      "record=[$body]"
  fi

  printf 'SL5 ok: prePending=%s preReadWaiters=%s preWakeWaiters=%s fenceRounds=%s advance=%s checkpointWinner=%s checkpointValue=%s checkpointReadWaiters=%s checkpointWakeWaiters=%s checkpointPending=%s ticket=%s exit=%s finalReadWaiters=%s finalWakeWaiters=%s finalPending=%s\n' \
    "$prePending" "$preReadWaiters" "$preWakeWaiters" "$fenceRounds" "$advance" \
    "$checkpointWinner" "$checkpointValue" "$checkpointReadWaiters" "$checkpointWakeWaiters" \
    "$checkpointPending" "$ticket" "$exitText" \
    "$finalReadWaiters" "$finalWakeWaiters" "$finalPending"
}

if [ "$#" -ne 1 ]; then
  setup_error "usage: bash tests/select-contract.sh SL1|SL2|SL3|SL4|SL5 (exactly one scenario selector)"
fi

scenario="$1"
case "$scenario" in
  SL1)
    check_sl1
    ;;
  SL2)
    check_sl2
    ;;
  SL3)
    check_sl3
    ;;
  SL4)
    check_sl4
    ;;
  SL5)
    check_sl5
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select SL1, SL2, SL3, SL4 or SL5"
    ;;
esac

exit 0

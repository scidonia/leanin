#!/usr/bin/env bash
#
# The persistent-read probe contract: pre-resolution quiescent checkpoint with live payloads 0 and
# waiters 1 then loser retirement (PR1), and repeated losing cycles against one persistent read cell
# keeping live payloads 0 and waiters bounded (PR2). See tests/persistent-read-probe.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/persistent-read-probe.sh PR1
#   nix develop -c bash tests/persistent-read-probe.sh PR2
#
# The fixture builds the public controls executable as setup and drives
# `lake exe controls --persistent-read-probe <scenario>`. The control prints the baseline header and
# one `record:persistentread|case=<scenario>|...` line, or the setup marker
# `record:persistentread|case=<scenario>|setupError=<text>`; it emits no stage markers. The shell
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

watchdog_seconds="${LEANIN_PERSISTENT_READ_WATCHDOG:-300}"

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
# nonempty `key` value, or report a setup error naming <what>. Writes through `printf -v` so a
# setup error exits this shell rather than a command-substitution subshell.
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

# require_hex_field <scenario> <record-body> <key> — the named field is a nonempty even-length
# lowercase hexadecimal string. Any other shape is a malformed field: setup.
require_hex_field() {
  local scenario="$1" rec="$2" key="$3" value
  value="$(field "$key" "$rec")" ||
    setup_error "${scenario}: ${key} is missing, repeated or empty" "record=[$rec]"
  case "$value" in
    '' | *[!0-9a-f]*)
      setup_error "${scenario}: ${key}=${value} is not lowercase hex" "record=[$rec]"
      ;;
  esac
  if [ $(( ${#value} % 2 )) -ne 0 ]; then
    setup_error "${scenario}: ${key}=${value} has an odd hex length" "record=[$rec]"
  fi
}

# require_winner_sequence <scenario> <record-body> <key> — the named field is a comma-separated list
# of winner tokens drawn from `idle`, `wake:<nat>` and `read:<hex>`. Any other shape is a malformed
# field: setup.
require_winner_sequence() {
  local scenario="$1" rec="$2" key="$3" value tok rest
  value="$(field "$key" "$rec")" ||
    setup_error "${scenario}: ${key} is missing, repeated or empty" "record=[$rec]"
  case "$value" in
    ,* | *, | *,,*)
      setup_error "${scenario}: ${key}=${value} is not a comma-separated winner list" "record=[$rec]"
      ;;
  esac
  while IFS= read -r tok; do
    case "$tok" in
      idle) : ;;
      wake:*)
        rest="${tok#wake:}"
        case "$rest" in
          '' | *[!0-9]*)
            setup_error "${scenario}: ${key} token '${tok}' is not wake:<nat>" "record=[$rec]"
            ;;
        esac
        ;;
      read:*)
        rest="${tok#read:}"
        case "$rest" in
          '' | *[!0-9a-f]*)
            setup_error "${scenario}: ${key} token '${tok}' is not read:<hex>" "record=[$rec]"
            ;;
        esac
        ;;
      *)
        setup_error "${scenario}: ${key} token '${tok}' is not a winner token" "record=[$rec]"
        ;;
    esac
  done < <(printf '%s\n' "$value" | tr ',' '\n')
}

out=""

run_case() {
  local scenario="$1" status=0 marker
  lake build controls >/dev/null 2>&1 ||
    setup_error "the controls executable did not build" "invocation: lake build controls"
  out="$(timeout "$watchdog_seconds" lake exe controls --persistent-read-probe "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${scenario}: the control did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "invocation: lake exe controls --persistent-read-probe ${scenario}" "output=[$out]"
  fi
  marker="$(printf '%s\n' "$out" \
    | grep "^record:persistentread|case=${scenario}|setupError=" \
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
    | grep "^record:persistentread|case=${scenario}|" \
    | grep -v -e '|setupError=' -e '|stage=' || true
}

# select_record <scenario> <variable> — bind <variable> to the single record body for <scenario>
# (the record line without its `record:persistentread|case=<scenario>|` prefix), or report setup.
select_record() {
  local scenario="$1" var_name="$2" line
  local -a lines=()
  mapfile -t lines < <(record_lines "$scenario")
  if [ "${#lines[@]}" -ne 1 ]; then
    setup_error "${scenario}: expected exactly one record:persistentread|case=${scenario}| line, saw ${#lines[@]}" \
      "output=[$out]"
  fi
  line="${lines[0]}"
  case "$line" in
    "record:persistentread|case=${scenario}|"?*) : ;;
    *)
      setup_error "${scenario}: the selected line does not carry the record prefix" "line=[$line]"
      ;;
  esac
  printf -v "$var_name" '%s' "${line#record:persistentread|case=${scenario}|}"
}

# hex_of <text> — the lowercase hexadecimal of the text's UTF-8 bytes.
hex_of() {
  printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'
}

pr1_payload_hex="$(hex_of 'pr1-persistent-read-payload')"
pr2_payload_hex="$(hex_of 'pr2-persistent-read-payload')"

# pr2_winner_sequence — the expected `wake:1001` through `wake:1064` comma-separated cycle list.
pr2_winner_sequence() {
  local i out=""
  for ((i = 1001; i <= 1064; i++)); do
    if [ -n "$out" ]; then out+=","; fi
    out+="wake:$i"
  done
  printf '%s' "$out"
}

expected_pr2_sequence="$(pr2_winner_sequence)"

# --- PR1 — pre-resolution quiescent checkpoint and loser retirement ——————————————————————————————————

pr1_fields="controlWaiters controlLivePayloads controlReadDeliveries controlTimerPending \
  postWaiterCount postLivePayloads postReadDeliveries postTimerPending \
  winnerTag winnerValue finalTag finalPayload finalCellValue payloadMatches \
  finalReadWaiterCount livePayloadsAfterResolution finalReadDeliveries"

# pr1_ok <record-body> — the record is exactly the PR1 fields and every observation holds:
# checkpoint A sees one read waiter, zero live payloads, zero read deliveries and one pending timer
# (affirmative controls); the continuation checkpoint sees the read waiter and timer retired, zero
# live payloads and read deliveries, and the wake winner 11; after resolving the read cell once the
# final select returns the exact payload with one live payload and one read delivery.
pr1_ok() {
  local rec="$1"
  record_is "$rec" $pr1_fields || return 1
  local controlWaiters controlLivePayloads controlReadDeliveries controlTimerPending
  local postWaiterCount postLivePayloads postReadDeliveries postTimerPending
  local winnerTag winnerValue finalTag finalPayload finalCellValue payloadMatches
  local finalReadWaiterCount livePayloadsAfterResolution finalReadDeliveries
  controlWaiters="$(field controlWaiters "$rec")" || return 1
  controlLivePayloads="$(field controlLivePayloads "$rec")" || return 1
  controlReadDeliveries="$(field controlReadDeliveries "$rec")" || return 1
  controlTimerPending="$(field controlTimerPending "$rec")" || return 1
  postWaiterCount="$(field postWaiterCount "$rec")" || return 1
  postLivePayloads="$(field postLivePayloads "$rec")" || return 1
  postReadDeliveries="$(field postReadDeliveries "$rec")" || return 1
  postTimerPending="$(field postTimerPending "$rec")" || return 1
  winnerTag="$(field winnerTag "$rec")" || return 1
  winnerValue="$(field winnerValue "$rec")" || return 1
  finalTag="$(field finalTag "$rec")" || return 1
  finalPayload="$(field finalPayload "$rec")" || return 1
  finalCellValue="$(field finalCellValue "$rec")" || return 1
  payloadMatches="$(field payloadMatches "$rec")" || return 1
  finalReadWaiterCount="$(field finalReadWaiterCount "$rec")" || return 1
  livePayloadsAfterResolution="$(field livePayloadsAfterResolution "$rec")" || return 1
  finalReadDeliveries="$(field finalReadDeliveries "$rec")" || return 1
  [ "$controlWaiters" = "1" ] || return 1
  [ "$controlLivePayloads" = "0" ] || return 1
  [ "$controlReadDeliveries" = "0" ] || return 1
  [ "$controlTimerPending" = "1" ] || return 1
  [ "$postWaiterCount" = "0" ] || return 1
  [ "$postLivePayloads" = "0" ] || return 1
  [ "$postReadDeliveries" = "0" ] || return 1
  [ "$postTimerPending" = "0" ] || return 1
  [ "$winnerTag" = "wake" ] || return 1
  [ "$winnerValue" = "11" ] || return 1
  [ "$finalTag" = "read" ] || return 1
  [ "$finalPayload" = "$pr1_payload_hex" ] || return 1
  [ "$finalCellValue" = "$pr1_payload_hex" ] || return 1
  [ "$payloadMatches" = "yes" ] || return 1
  [ "$finalReadWaiterCount" = "0" ] || return 1
  [ "$livePayloadsAfterResolution" = "1" ] || return 1
  [ "$finalReadDeliveries" = "1" ] || return 1
}

check_pr1() {
  local body good near
  local controlWaiters controlLivePayloads controlReadDeliveries controlTimerPending
  local postWaiterCount postLivePayloads postReadDeliveries postTimerPending
  local winnerTag winnerValue finalTag finalPayload finalCellValue payloadMatches
  local finalReadWaiterCount livePayloadsAfterResolution finalReadDeliveries
  local key

  run_case PR1
  select_record PR1 body
  record_is "$body" $pr1_fields ||
    setup_error "PR1: the record is not the fixture's shape" \
      "expected exactly controlWaiters/controlLivePayloads/controlReadDeliveries/controlTimerPending/postWaiterCount/postLivePayloads/postReadDeliveries/postTimerPending/winnerTag/winnerValue/finalTag/finalPayload/finalCellValue/payloadMatches/finalReadWaiterCount/livePayloadsAfterResolution/finalReadDeliveries with nonempty values: [$body]"
  for key in controlWaiters controlLivePayloads controlReadDeliveries controlTimerPending \
    postWaiterCount postLivePayloads postReadDeliveries postTimerPending \
    winnerValue finalReadWaiterCount livePayloadsAfterResolution finalReadDeliveries; do
    require_nat_field PR1 "$body" "$key"
  done
  for key in finalPayload finalCellValue; do
    require_hex_field PR1 "$body" "$key"
  done

  good="controlWaiters=1|controlLivePayloads=0|controlReadDeliveries=0|controlTimerPending=1|postWaiterCount=0|postLivePayloads=0|postReadDeliveries=0|postTimerPending=0|winnerTag=wake|winnerValue=11|finalTag=read|finalPayload=${pr1_payload_hex}|finalCellValue=${pr1_payload_hex}|payloadMatches=yes|finalReadWaiterCount=0|livePayloadsAfterResolution=1|finalReadDeliveries=1"
  pr1_ok "$good" ||
    setup_error "PR1: the detector rejected a well-formed record" \
      "the detector's own control, not the PR1 Then"
  for near in \
    "${good/controlWaiters=1/controlWaiters=0}" \
    "${good/controlLivePayloads=0/controlLivePayloads=1}" \
    "${good/controlReadDeliveries=0/controlReadDeliveries=1}" \
    "${good/controlTimerPending=1/controlTimerPending=0}" \
    "${good/postWaiterCount=0/postWaiterCount=1}" \
    "${good/postLivePayloads=0/postLivePayloads=1}" \
    "${good/postReadDeliveries=0/postReadDeliveries=1}" \
    "${good/postTimerPending=0/postTimerPending=1}" \
    "${good/winnerTag=wake/winnerTag=idle}" \
    "${good/winnerValue=11/winnerValue=7}" \
    "${good/finalTag=read/finalTag=wake}" \
    "${good/finalPayload=${pr1_payload_hex}/finalPayload=00}" \
    "${good/finalCellValue=${pr1_payload_hex}/finalCellValue=00}" \
    "${good/payloadMatches=yes/payloadMatches=no}" \
    "${good/finalReadWaiterCount=0/finalReadWaiterCount=1}" \
    "${good/livePayloadsAfterResolution=1/livePayloadsAfterResolution=0}" \
    "${good/finalReadDeliveries=1/finalReadDeliveries=0}" \
    "${good/controlWaiters=1/controlWaiters=1|controlWaiters=1}" \
    "${good/controlWaiters=1|controlLivePayloads=0/controlLivePayloads=0|controlWaiters=1}" \
    "${good/controlLivePayloads=0/controlLivePayloads=}" \
    "${good/|finalReadDeliveries=1/}"; do
    if pr1_ok "$near"; then
      setup_error "PR1: the detector accepted a near miss" "record: [$near]" \
        "the detector's own control, not the PR1 Then"
    fi
  done
  printf 'PR1 control: rejected a wrong payload, waiter, timer or delivery count, a missing pre-resolution affirmative reading, a wrong winner or final tag, a payload mismatch, and missing, repeated, reordered or empty fields\n'

  bound_field controlWaiters controlWaiters "$body" "PR1 Then"
  bound_field controlLivePayloads controlLivePayloads "$body" "PR1 Then"
  bound_field controlReadDeliveries controlReadDeliveries "$body" "PR1 Then"
  bound_field controlTimerPending controlTimerPending "$body" "PR1 Then"
  bound_field postWaiterCount postWaiterCount "$body" "PR1 Then"
  bound_field postLivePayloads postLivePayloads "$body" "PR1 Then"
  bound_field postReadDeliveries postReadDeliveries "$body" "PR1 Then"
  bound_field postTimerPending postTimerPending "$body" "PR1 Then"
  bound_field winnerTag winnerTag "$body" "PR1 Then"
  bound_field winnerValue winnerValue "$body" "PR1 Then"
  bound_field finalTag finalTag "$body" "PR1 Then"
  bound_field finalPayload finalPayload "$body" "PR1 Then"
  bound_field finalCellValue finalCellValue "$body" "PR1 Then"
  bound_field payloadMatches payloadMatches "$body" "PR1 Then"
  bound_field finalReadWaiterCount finalReadWaiterCount "$body" "PR1 Then"
  bound_field livePayloadsAfterResolution livePayloadsAfterResolution "$body" "PR1 Then"
  bound_field finalReadDeliveries finalReadDeliveries "$body" "PR1 Then"
  if ! pr1_ok "$body"; then
    fail "PR1 Then: the persistent-read pre-resolution checkpoint or loser retirement did not hold" \
      "checkpoint A: waiters=$controlWaiters livePayloads=$controlLivePayloads readDeliveries=$controlReadDeliveries timerPending=$controlTimerPending (expected 1, 0, 0, 1)" \
      "checkpoint B: waiters=$postWaiterCount livePayloads=$postLivePayloads readDeliveries=$postReadDeliveries timerPending=$postTimerPending winner=$winnerTag:$winnerValue (expected 0, 0, 0, 0, wake:11)" \
      "after resolution: tag=$finalTag payload=$finalPayload cellValue=$finalCellValue matches=$payloadMatches readWaiters=$finalReadWaiterCount livePayloads=$livePayloadsAfterResolution readDeliveries=$finalReadDeliveries (expected read, ${pr1_payload_hex}, ${pr1_payload_hex}, yes, 0, 1, 1)" \
      "record=[$body]"
  fi

  printf 'PR1 ok: controlWaiters=%s controlLivePayloads=%s controlTimerPending=%s postWaiterCount=%s postLivePayloads=%s postTimerPending=%s winner=%s:%s finalTag=%s payloadMatches=%s livePayloadsAfterResolution=%s finalReadDeliveries=%s\n' \
    "$controlWaiters" "$controlLivePayloads" "$controlTimerPending" \
    "$postWaiterCount" "$postLivePayloads" "$postTimerPending" \
    "$winnerTag" "$winnerValue" "$finalTag" "$payloadMatches" \
    "$livePayloadsAfterResolution" "$finalReadDeliveries"
}

# --- PR2 — repeated cycles against one persistent read cell ——————————————————————————————————————————

pr2_fields="controlWaiters controlLivePayloads controlReadDeliveries controlTimerPending \
  cycle1Winner cycle1PostWaiters cycle1PostLivePayloads cycle1PostReadDeliveries \
  cycle1PostTimerPending cycleCount winnerNonReadCount winnerSequence \
  maxRetainedWaiters retainedAfterCycles maxLivePayloadsBeforeResolution \
  maxReadDeliveriesBeforeResolution timerPendingAfterCycle maxTimerPendingAfterCycle \
  finalTag finalPayload finalCellValue payloadMatches finalReadWaiterCount \
  livePayloadsAfterResolution finalReadDeliveries"

# pr2_ok <record-body> — the record is exactly the PR2 fields and every observation holds: the
# cycle-1 pre-resolution affirmative control sees one read waiter, zero live payloads, zero read
# deliveries and one pending timer, and its continuation sees all retired with wake:1001; all 64
# cycles win non-read in exact sequence wake:1001..wake:1064 with live payloads 0, read deliveries 0,
# retained read waiters bounded at most 1, zero retained after the cycles and zero timer pending;
# after resolving the read cell once the final select returns the exact payload with one live payload
# and one read delivery.
pr2_ok() {
  local rec="$1"
  record_is "$rec" $pr2_fields || return 1
  local controlWaiters controlLivePayloads controlReadDeliveries controlTimerPending
  local cycle1Winner cycle1PostWaiters cycle1PostLivePayloads cycle1PostReadDeliveries
  local cycle1PostTimerPending cycleCount winnerNonReadCount winnerSequence
  local maxRetainedWaiters retainedAfterCycles maxLivePayloadsBeforeResolution
  local maxReadDeliveriesBeforeResolution timerPendingAfterCycle maxTimerPendingAfterCycle
  local finalTag finalPayload finalCellValue payloadMatches finalReadWaiterCount
  local livePayloadsAfterResolution finalReadDeliveries
  controlWaiters="$(field controlWaiters "$rec")" || return 1
  controlLivePayloads="$(field controlLivePayloads "$rec")" || return 1
  controlReadDeliveries="$(field controlReadDeliveries "$rec")" || return 1
  controlTimerPending="$(field controlTimerPending "$rec")" || return 1
  cycle1Winner="$(field cycle1Winner "$rec")" || return 1
  cycle1PostWaiters="$(field cycle1PostWaiters "$rec")" || return 1
  cycle1PostLivePayloads="$(field cycle1PostLivePayloads "$rec")" || return 1
  cycle1PostReadDeliveries="$(field cycle1PostReadDeliveries "$rec")" || return 1
  cycle1PostTimerPending="$(field cycle1PostTimerPending "$rec")" || return 1
  cycleCount="$(field cycleCount "$rec")" || return 1
  winnerNonReadCount="$(field winnerNonReadCount "$rec")" || return 1
  winnerSequence="$(field winnerSequence "$rec")" || return 1
  maxRetainedWaiters="$(field maxRetainedWaiters "$rec")" || return 1
  retainedAfterCycles="$(field retainedAfterCycles "$rec")" || return 1
  maxLivePayloadsBeforeResolution="$(field maxLivePayloadsBeforeResolution "$rec")" || return 1
  maxReadDeliveriesBeforeResolution="$(field maxReadDeliveriesBeforeResolution "$rec")" || return 1
  timerPendingAfterCycle="$(field timerPendingAfterCycle "$rec")" || return 1
  maxTimerPendingAfterCycle="$(field maxTimerPendingAfterCycle "$rec")" || return 1
  finalTag="$(field finalTag "$rec")" || return 1
  finalPayload="$(field finalPayload "$rec")" || return 1
  finalCellValue="$(field finalCellValue "$rec")" || return 1
  payloadMatches="$(field payloadMatches "$rec")" || return 1
  finalReadWaiterCount="$(field finalReadWaiterCount "$rec")" || return 1
  livePayloadsAfterResolution="$(field livePayloadsAfterResolution "$rec")" || return 1
  finalReadDeliveries="$(field finalReadDeliveries "$rec")" || return 1
  case "$maxRetainedWaiters" in '' | *[!0-9]*) return 1 ;; esac
  [ "$controlWaiters" = "1" ] || return 1
  [ "$controlLivePayloads" = "0" ] || return 1
  [ "$controlReadDeliveries" = "0" ] || return 1
  [ "$controlTimerPending" = "1" ] || return 1
  [ "$cycle1Winner" = "wake:1001" ] || return 1
  [ "$cycle1PostWaiters" = "0" ] || return 1
  [ "$cycle1PostLivePayloads" = "0" ] || return 1
  [ "$cycle1PostReadDeliveries" = "0" ] || return 1
  [ "$cycle1PostTimerPending" = "0" ] || return 1
  [ "$cycleCount" = "64" ] || return 1
  [ "$winnerNonReadCount" = "64" ] || return 1
  [ "$winnerSequence" = "$expected_pr2_sequence" ] || return 1
  [ "$maxRetainedWaiters" -le 1 ] || return 1
  [ "$retainedAfterCycles" = "0" ] || return 1
  [ "$maxLivePayloadsBeforeResolution" = "0" ] || return 1
  [ "$maxReadDeliveriesBeforeResolution" = "0" ] || return 1
  [ "$timerPendingAfterCycle" = "0" ] || return 1
  [ "$maxTimerPendingAfterCycle" = "0" ] || return 1
  [ "$finalTag" = "read" ] || return 1
  [ "$finalPayload" = "$pr2_payload_hex" ] || return 1
  [ "$finalCellValue" = "$pr2_payload_hex" ] || return 1
  [ "$payloadMatches" = "yes" ] || return 1
  [ "$finalReadWaiterCount" = "0" ] || return 1
  [ "$livePayloadsAfterResolution" = "1" ] || return 1
  [ "$finalReadDeliveries" = "1" ] || return 1
}

check_pr2() {
  local body good near
  local controlWaiters controlLivePayloads controlReadDeliveries controlTimerPending
  local cycle1Winner cycle1PostWaiters cycle1PostLivePayloads cycle1PostReadDeliveries
  local cycle1PostTimerPending cycleCount winnerNonReadCount winnerSequence
  local maxRetainedWaiters retainedAfterCycles maxLivePayloadsBeforeResolution
  local maxReadDeliveriesBeforeResolution timerPendingAfterCycle maxTimerPendingAfterCycle
  local finalTag finalPayload finalCellValue payloadMatches finalReadWaiterCount
  local livePayloadsAfterResolution finalReadDeliveries
  local key

  run_case PR2
  select_record PR2 body
  record_is "$body" $pr2_fields ||
    setup_error "PR2: the record is not the fixture's shape" \
      "expected exactly controlWaiters/controlLivePayloads/controlReadDeliveries/controlTimerPending/cycle1Winner/cycle1PostWaiters/cycle1PostLivePayloads/cycle1PostReadDeliveries/cycle1PostTimerPending/cycleCount/winnerNonReadCount/winnerSequence/maxRetainedWaiters/retainedAfterCycles/maxLivePayloadsBeforeResolution/maxReadDeliveriesBeforeResolution/timerPendingAfterCycle/maxTimerPendingAfterCycle/finalTag/finalPayload/finalCellValue/payloadMatches/finalReadWaiterCount/livePayloadsAfterResolution/finalReadDeliveries with nonempty values: [$body]"
  for key in controlWaiters controlLivePayloads controlReadDeliveries controlTimerPending \
    cycle1PostWaiters cycle1PostLivePayloads cycle1PostReadDeliveries cycle1PostTimerPending \
    cycleCount winnerNonReadCount maxRetainedWaiters retainedAfterCycles \
    maxLivePayloadsBeforeResolution maxReadDeliveriesBeforeResolution \
    timerPendingAfterCycle maxTimerPendingAfterCycle finalReadWaiterCount \
    livePayloadsAfterResolution finalReadDeliveries; do
    require_nat_field PR2 "$body" "$key"
  done
  for key in finalPayload finalCellValue; do
    require_hex_field PR2 "$body" "$key"
  done
  require_winner_sequence PR2 "$body" winnerSequence

  good="controlWaiters=1|controlLivePayloads=0|controlReadDeliveries=0|controlTimerPending=1|cycle1Winner=wake:1001|cycle1PostWaiters=0|cycle1PostLivePayloads=0|cycle1PostReadDeliveries=0|cycle1PostTimerPending=0|cycleCount=64|winnerNonReadCount=64|winnerSequence=${expected_pr2_sequence}|maxRetainedWaiters=1|retainedAfterCycles=0|maxLivePayloadsBeforeResolution=0|maxReadDeliveriesBeforeResolution=0|timerPendingAfterCycle=0|maxTimerPendingAfterCycle=0|finalTag=read|finalPayload=${pr2_payload_hex}|finalCellValue=${pr2_payload_hex}|payloadMatches=yes|finalReadWaiterCount=0|livePayloadsAfterResolution=1|finalReadDeliveries=1"
  pr2_ok "$good" ||
    setup_error "PR2: the detector rejected a well-formed record" \
      "the detector's own control, not the PR2 Then"
  for near in \
    "${good/controlWaiters=1/controlWaiters=0}" \
    "${good/controlLivePayloads=0/controlLivePayloads=1}" \
    "${good/controlReadDeliveries=0/controlReadDeliveries=1}" \
    "${good/controlTimerPending=1/controlTimerPending=0}" \
    "${good/cycle1Winner=wake:1001/cycle1Winner=wake:1002}" \
    "${good/cycle1PostWaiters=0/cycle1PostWaiters=1}" \
    "${good/cycle1PostLivePayloads=0/cycle1PostLivePayloads=1}" \
    "${good/cycle1PostReadDeliveries=0/cycle1PostReadDeliveries=1}" \
    "${good/cycle1PostTimerPending=0/cycle1PostTimerPending=1}" \
    "${good/cycleCount=64/cycleCount=63}" \
    "${good/winnerNonReadCount=64/winnerNonReadCount=63}" \
    "${good/wake:1064/read:7072}" \
    "${good/,wake:1064/}" \
    "${good/maxRetainedWaiters=1/maxRetainedWaiters=2}" \
    "${good/maxRetainedWaiters=1/maxRetainedWaiters=64}" \
    "${good/retainedAfterCycles=0/retainedAfterCycles=1}" \
    "${good/maxLivePayloadsBeforeResolution=0/maxLivePayloadsBeforeResolution=1}" \
    "${good/maxReadDeliveriesBeforeResolution=0/maxReadDeliveriesBeforeResolution=1}" \
    "${good/timerPendingAfterCycle=0/timerPendingAfterCycle=1}" \
    "${good/maxTimerPendingAfterCycle=0/maxTimerPendingAfterCycle=1}" \
    "${good/finalTag=read/finalTag=wake}" \
    "${good/finalPayload=${pr2_payload_hex}/finalPayload=00}" \
    "${good/finalCellValue=${pr2_payload_hex}/finalCellValue=00}" \
    "${good/payloadMatches=yes/payloadMatches=no}" \
    "${good/finalReadWaiterCount=0/finalReadWaiterCount=1}" \
    "${good/livePayloadsAfterResolution=1/livePayloadsAfterResolution=0}" \
    "${good/finalReadDeliveries=1/finalReadDeliveries=0}" \
    "${good/controlWaiters=1/controlWaiters=1|controlWaiters=1}" \
    "${good/controlWaiters=1|controlLivePayloads=0/controlLivePayloads=0|controlWaiters=1}" \
    "${good/controlLivePayloads=0/controlLivePayloads=}" \
    "${good/|finalReadDeliveries=1/}"; do
    if pr2_ok "$near"; then
      setup_error "PR2: the detector accepted a near miss" "record: [$near]" \
        "the detector's own control, not the PR2 Then"
    fi
  done
  printf 'PR2 control: rejected a wrong cycle count or winner sequence, a read-arm win, an unbounded waiter retention, a wrong live-payload, timer or delivery count, a missing pre-resolution affirmative reading, a wrong final tag or payload, and missing, repeated, reordered or empty fields\n'

  bound_field controlWaiters controlWaiters "$body" "PR2 Then"
  bound_field controlLivePayloads controlLivePayloads "$body" "PR2 Then"
  bound_field controlReadDeliveries controlReadDeliveries "$body" "PR2 Then"
  bound_field controlTimerPending controlTimerPending "$body" "PR2 Then"
  bound_field cycle1Winner cycle1Winner "$body" "PR2 Then"
  bound_field cycle1PostWaiters cycle1PostWaiters "$body" "PR2 Then"
  bound_field cycle1PostLivePayloads cycle1PostLivePayloads "$body" "PR2 Then"
  bound_field cycle1PostReadDeliveries cycle1PostReadDeliveries "$body" "PR2 Then"
  bound_field cycle1PostTimerPending cycle1PostTimerPending "$body" "PR2 Then"
  bound_field cycleCount cycleCount "$body" "PR2 Then"
  bound_field winnerNonReadCount winnerNonReadCount "$body" "PR2 Then"
  bound_field winnerSequence winnerSequence "$body" "PR2 Then"
  bound_field maxRetainedWaiters maxRetainedWaiters "$body" "PR2 Then"
  bound_field retainedAfterCycles retainedAfterCycles "$body" "PR2 Then"
  bound_field maxLivePayloadsBeforeResolution maxLivePayloadsBeforeResolution "$body" "PR2 Then"
  bound_field maxReadDeliveriesBeforeResolution maxReadDeliveriesBeforeResolution "$body" "PR2 Then"
  bound_field timerPendingAfterCycle timerPendingAfterCycle "$body" "PR2 Then"
  bound_field maxTimerPendingAfterCycle maxTimerPendingAfterCycle "$body" "PR2 Then"
  bound_field finalTag finalTag "$body" "PR2 Then"
  bound_field finalPayload finalPayload "$body" "PR2 Then"
  bound_field finalCellValue finalCellValue "$body" "PR2 Then"
  bound_field payloadMatches payloadMatches "$body" "PR2 Then"
  bound_field finalReadWaiterCount finalReadWaiterCount "$body" "PR2 Then"
  bound_field livePayloadsAfterResolution livePayloadsAfterResolution "$body" "PR2 Then"
  bound_field finalReadDeliveries finalReadDeliveries "$body" "PR2 Then"
  if ! pr2_ok "$body"; then
    fail "PR2 Then: repeated losing cycles against the persistent read cell did not keep live payloads 0 and waiters bounded, or the final read did not return its exact payload" \
      "cycle 1: control=($controlWaiters,$controlLivePayloads,$controlReadDeliveries,$controlTimerPending) winner=$cycle1Winner post=($cycle1PostWaiters,$cycle1PostLivePayloads,$cycle1PostReadDeliveries,$cycle1PostTimerPending) (expected control=(1,0,0,1), wake:1001, post=(0,0,0,0))" \
      "cycles: cycleCount=$cycleCount winnerNonReadCount=$winnerNonReadCount maxRetainedWaiters=$maxRetainedWaiters retainedAfterCycles=$retainedAfterCycles maxLivePayloadsBeforeResolution=$maxLivePayloadsBeforeResolution maxReadDeliveriesBeforeResolution=$maxReadDeliveriesBeforeResolution timerPendingAfterCycle=$timerPendingAfterCycle maxTimerPendingAfterCycle=$maxTimerPendingAfterCycle (expected 64, 64, <=1, 0, 0, 0, 0, 0)" \
      "winnerSequence=[$winnerSequence]" \
      "after resolution: tag=$finalTag payload=$finalPayload cellValue=$finalCellValue matches=$payloadMatches readWaiters=$finalReadWaiterCount livePayloads=$livePayloadsAfterResolution readDeliveries=$finalReadDeliveries (expected read, ${pr2_payload_hex}, ${pr2_payload_hex}, yes, 0, 1, 1)" \
      "record=[$body]"
  fi

  printf 'PR2 ok: controlWaiters=%s controlLivePayloads=%s controlTimerPending=%s cycleCount=%s winnerNonReadCount=%s maxRetainedWaiters=%s retainedAfterCycles=%s maxLivePayloadsBeforeResolution=%s maxReadDeliveriesBeforeResolution=%s maxTimerPendingAfterCycle=%s finalTag=%s payloadMatches=%s livePayloadsAfterResolution=%s finalReadDeliveries=%s\n' \
    "$controlWaiters" "$controlLivePayloads" "$controlTimerPending" \
    "$cycleCount" "$winnerNonReadCount" "$maxRetainedWaiters" "$retainedAfterCycles" \
    "$maxLivePayloadsBeforeResolution" "$maxReadDeliveriesBeforeResolution" \
    "$maxTimerPendingAfterCycle" "$finalTag" "$payloadMatches" \
    "$livePayloadsAfterResolution" "$finalReadDeliveries"
}

if [ "$#" -ne 1 ]; then
  setup_error "usage: bash tests/persistent-read-probe.sh PR1|PR2 (exactly one scenario selector)"
fi

scenario="$1"
case "$scenario" in
  PR1)
    check_pr1
    ;;
  PR2)
    check_pr2
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select PR1 or PR2"
    ;;
esac

exit 0

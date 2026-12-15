#!/usr/bin/env bash
# UDP datagram contract checks: see tests/udp-contract.md.
#
#   nix develop -c bash tests/udp-contract.sh UD1
#   nix develop -c bash tests/udp-contract.sh UD2
#   nix develop -c bash tests/udp-contract.sh UD3
#   nix develop -c bash tests/udp-contract.sh PARSER
#
# The fixture drives the public `controls` executable in its `--udp-contract <scenario>` record mode and
# reads its single `record:udp|case=<scenario>|` record from stdout, binding every assertion to the record's
# own named field. No external peer or network service is reached: every scenario uses two same-process
# loopback UDP endpoints (UD3 uses one), and no assertion reads a live clock. A watchdog only bounds the whole
# invocation; it is never a Then.
#
# The exit status classifies a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (a required field reports the other value or the wrong relation, the
#       received payload is not bound to its own hex length, a required field is missing or empty)
#   2   setup only (no scenario id or an unknown one, the controls executable did not run or did not print
#       its baseline header, a record line was absent or repeated, a malformed record field, a premise the
#       scenario cannot express, or a same-run detector control that failed to fire)
#   3   the intended public route is absent at this revision — reserved for the pinned-route probe; UD1–UD3
#       drive the public controls mode directly and never exit 3
#   124 the subject outlived the bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'udp-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"

setup_error() {
  printf 'udp-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <what> <detail>...
  printf 'udp-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <what> <detail>...
  printf 'udp-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# --- record reading ------------------------------------------------------------------------------

# FIELDS is the parsed key/value map of the current record.
declare -A FIELDS=()

# parse_record <record> <prefix> <what> — fill FIELDS from the record's `key=value` segments after its leading
# prefix. A segment without `=`, an empty or malformed key, and a repeated key are all rejected, so a required
# value can never be read from a duplicate or a neighbouring field.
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

# assert_hex_len <hex> <len> <what> — the length field is the byte count of that same record's hex payload, so a
# count cannot be satisfied by a retyped number or by the other direction.
assert_hex_len() {
  local hex="$1" len="$2" what="$3" bytes
  case "$hex" in
  *[!0-9a-fA-F]*) then_failed "$what hex is not hexadecimal: [$hex]" ;;
  esac
  [ $(( ${#hex} % 2 )) -eq 0 ] || then_failed "$what hex has an odd digit count: [$hex]"
  bytes=$(( ${#hex} / 2 ))
  [ "$len" = "$bytes" ] ||
    then_failed "$what length [$len] is not the byte count $bytes of its own hex payload"
}

# is_decimal <value> — a nonnegative decimal integer, so a numeric comparison can never silently parse prose.
is_decimal() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

# hex_len_ok <hex> <len> — predicate form of assert_hex_len, returning 1 on a vacuous or wrong reading so its
# same-run control reuses the exact relation.
hex_len_ok() {
  local hex="$1" len="$2" bytes
  case "$hex" in
  *[!0-9a-fA-F]*) return 1 ;;
  esac
  [ $(( ${#hex} % 2 )) -eq 0 ] || return 1
  bytes=$(( ${#hex} / 2 ))
  [ "$len" = "$bytes" ]
}

# hex_equal_ok <a> <b> — byte-identical payloads, with an affirmative control for the inequality direction.
hex_equal_ok() {
  [ -n "$1" ] && [ "$1" = "$2" ]
}

# prefix_ok <fullHex> <prefixHex> — the received payload hex is a prefix of the sender's payload hex.
prefix_ok() {
  local full="$1" pre="$2"
  [ -n "$pre" ] && [ -n "$full" ] && [ "${full:0:${#pre}}" = "$pre" ]
}

field_is_false() { [ "$1" = false ]; }
field_is_true() { [ "$1" = true ]; }
field_is_none() { [ "$1" = none ]; }

# closed_voice_parse <op> <text> — the exact per-operation closed-handle sentence: the voice names the operation
# and the closed state, and the whole sentence is anchored so a near-miss or another operation's voice fails.
closed_voice_parse() {
  local op="$1" text="$2"
  case "$op" in
  sendTo) [[ "$text" =~ ^Udp\.Client:\ sendTo:\ the\ socket\ is\ closed$ ]] ;;
  recvFrom) [[ "$text" =~ ^Udp\.Client:\ recvFrom:\ the\ socket\ is\ closed$ ]] ;;
  localAddr) [[ "$text" =~ ^Udp\.Client:\ localAddr:\ the\ socket\ is\ closed$ ]] ;;
  *) return 1 ;;
  esac
}

# closed_refusal_ok <op> <result> <voice> — a closed operation reports an error carrying the exact voice; a
# success or `none` result is rejected, so a silent success can never satisfy the refusal detector.
closed_refusal_ok() {
  local op="$1" result="$2" voice="$3"
  [ "$result" = error ] && closed_voice_parse "$op" "$voice"
}

# live_success_ok <result> <voice> — the affirmative-control form of the same detector: a live operation reports
# `ok` with no failure voice.
live_success_ok() {
  [ "$1" = ok ] && [ "$2" = none ]
}

# --- same-run detector controls ---------------------------------------------------------------

ud1_detector_control() {
  if ! hex_len_ok "abcd" 2; then
    setup_error "UD1 detector control: hex_len_ok rejected a well-formed length"
  fi
  if hex_len_ok "abcd" 3; then
    setup_error "UD1 detector control: hex_len_ok accepted a wrong length"
  fi
  if hex_len_ok "abc" 2; then
    setup_error "UD1 detector control: hex_len_ok accepted an odd digit count"
  fi
  if ! hex_equal_ok "abcd" "abcd"; then
    setup_error "UD1 detector control: hex_equal_ok rejected equal payloads"
  fi
  if hex_equal_ok "abcd" "abce"; then
    setup_error "UD1 detector control: hex_equal_ok accepted a mismatched payload"
  fi
  if ! field_is_false false; then
    setup_error "UD1 detector control: field_is_false rejected the false reading"
  fi
  if field_is_false true; then
    setup_error "UD1 detector control: field_is_false accepted the true reading"
  fi
  if ! field_is_none none; then
    setup_error "UD1 detector control: field_is_none rejected the none reading"
  fi
  if field_is_none "some:failed"; then
    setup_error "UD1 detector control: field_is_none accepted a failure reading"
  fi
}

ud2_detector_control() {
  if ! hex_len_ok "abcd" 2; then
    setup_error "UD2 detector control: hex_len_ok rejected a well-formed length"
  fi
  if hex_len_ok "abcd" 1; then
    setup_error "UD2 detector control: hex_len_ok accepted a wrong length"
  fi
  if ! prefix_ok "abcdef01" "abcd"; then
    setup_error "UD2 detector control: prefix_ok rejected a true prefix"
  fi
  if prefix_ok "abcdef01" "abce"; then
    setup_error "UD2 detector control: prefix_ok accepted a non-prefix"
  fi
  if ! field_is_true true; then
    setup_error "UD2 detector control: field_is_true rejected the true reading"
  fi
  if field_is_true false; then
    setup_error "UD2 detector control: field_is_true accepted the false reading"
  fi
  if ! field_is_none none; then
    setup_error "UD2 detector control: field_is_none rejected the none reading"
  fi
  if field_is_none "some:failed"; then
    setup_error "UD2 detector control: field_is_none accepted a failure reading"
  fi
}

ud3_detector_control() {
  if ! closed_voice_parse sendTo "Udp.Client: sendTo: the socket is closed"; then
    setup_error "UD3 detector control: the closed-voice parser rejected the exact sendTo sentence"
  fi
  if ! closed_voice_parse recvFrom "Udp.Client: recvFrom: the socket is closed"; then
    setup_error "UD3 detector control: the closed-voice parser rejected the exact recvFrom sentence"
  fi
  if ! closed_voice_parse localAddr "Udp.Client: localAddr: the socket is closed"; then
    setup_error "UD3 detector control: the closed-voice parser rejected the exact localAddr sentence"
  fi
  if closed_voice_parse recvFrom "Udp.Client: sendTo: the socket is closed"; then
    setup_error "UD3 detector control: the closed-voice parser accepted another operation's voice"
  fi
  if closed_voice_parse sendTo "Udp.Client: sendTo: the socket is closed."; then
    setup_error "UD3 detector control: the closed-voice parser accepted a near-miss sentence"
  fi
  if closed_refusal_ok sendTo ok "Udp.Client: sendTo: the socket is closed"; then
    setup_error "UD3 detector control: closed_refusal_ok accepted a success result"
  fi
  if closed_refusal_ok recvFrom none "Udp.Client: recvFrom: the socket is closed"; then
    setup_error "UD3 detector control: closed_refusal_ok accepted a none result"
  fi
  if ! live_success_ok ok none; then
    setup_error "UD3 detector control: live_success_ok rejected the live success reading"
  fi
  if live_success_ok error "Udp.Client: sendTo: the socket is closed"; then
    setup_error "UD3 detector control: live_success_ok accepted the closed refusal as a success"
  fi
  if ! closed_refusal_ok sendTo error "Udp.Client: sendTo: the socket is closed"; then
    setup_error "UD3 detector control: closed_refusal_ok rejected the exact closed refusal"
  fi
}

# --- driver invocation and record selection ---------------------------------------------------

out=""
REC=""

run_control() {
  local scenario="$1" status=0 n
  out="$(bounded lake exe controls --udp-contract "$scenario" 2>&1)" || status=$?
  case "$status" in
  0) : ;;
  124) watchdog_expired "$scenario" "output: [$out]" ;;
  137) sigkill_terminated "$scenario" "output: [$out]" ;;
  2)
    setup_error "$scenario: controls reported a fixture setup failure (exit 2)" \
      "output: [$out]"
    ;;
  3)
    setup_error "$scenario: exit 3 names an absent public route, reserved for the pinned-route probe; UD1–UD3 never exit 3" \
      "output: [$out]"
    ;;
  *)
    setup_error "$scenario: controls exited $status without a classified record" \
      "output: [$out]"
    ;;
  esac
  grep -qx 'controls for the bridge axioms' <<<"$out" ||
    setup_error "$scenario: the controls executable did not print its baseline header" \
      "output: [$out]"
  n="$(grep -c "^record:udp|case=${scenario}|" <<<"$out" || true)"
  if [ "$n" -ne 1 ]; then
    setup_error "$scenario: expected exactly one record:udp|case=${scenario}| line, saw $n" \
      "output: [$out]"
  fi
  REC="$(grep "^record:udp|case=${scenario}|" <<<"$out" | head -n 1)"
}

# --- scenario checks ---------------------------------------------------------------------------

check_ud1() {
  local recv failureVoice payloadHex payloadLen sentHex sentLen srcHost srcPort senderHost senderPort
  local truncated datagramSize
  ud1_detector_control
  run_control UD1
  parse_record "$REC" "record:udp|case=UD1|" "the UD1 record"
  for key in recv failureVoice payloadHex payloadLen sentPayloadHex sentPayloadLen srcHost srcPort \
    senderHost senderPort truncated datagramSize; do
    require_field "$key" "the UD1 record" >/dev/null
  done
  bound_field recv recv "the UD1 record"
  bound_field failureVoice failureVoice "the UD1 record"
  bound_field payloadHex payloadHex "the UD1 record"
  bound_field payloadLen payloadLen "the UD1 record"
  bound_field sentHex sentPayloadHex "the UD1 record"
  bound_field sentLen sentPayloadLen "the UD1 record"
  bound_field srcHost srcHost "the UD1 record"
  bound_field srcPort srcPort "the UD1 record"
  bound_field senderHost senderHost "the UD1 record"
  bound_field senderPort senderPort "the UD1 record"
  bound_field truncated truncated "the UD1 record"
  bound_field datagramSize datagramSize "the UD1 record"
  [ "$recv" = some ] || then_failed "UD1 Then: Option RecvFrom was not some (recv=$recv)"
  field_is_none "$failureVoice" ||
    then_failed "UD1 Then: failureVoice=[$failureVoice], expected none"
  assert_hex_len "$sentHex" "$sentLen" "UD1 sent payload"
  assert_hex_len "$payloadHex" "$payloadLen" "UD1 received payload"
  hex_equal_ok "$payloadHex" "$sentHex" ||
    then_failed "UD1 Then: received payloadHex does not equal the submitted sentPayloadHex"
  [ "$payloadLen" = "$sentLen" ] ||
    then_failed "UD1 Then: payloadLen=$payloadLen, expected the sender's byte count $sentLen"
  field_is_false "$truncated" ||
    then_failed "UD1 Then: truncated=$truncated, expected false"
  is_decimal "$datagramSize" ||
    then_failed "UD1 Then: datagramSize=$datagramSize is not a decimal byte count"
  [ "$datagramSize" = "$payloadLen" ] ||
    then_failed "UD1 Then: datagramSize=$datagramSize, expected the payload byte count $payloadLen"
  [ "$srcHost" = "$senderHost" ] ||
    then_failed "UD1 Then: source host [$srcHost] is not the sender's bound host [$senderHost]"
  [ "$srcPort" = "$senderPort" ] ||
    then_failed "UD1 Then: source port [$srcPort] is not the sender's bound port [$senderPort]"
  [ "$senderHost" = "127.0.0.1" ] ||
    then_failed "UD1 Then: sender host [$senderHost] is not loopback 127.0.0.1"
  is_decimal "$senderPort" ||
    then_failed "UD1 Then: senderPort [$senderPort] is not a decimal port"
  note "UD1|ok|payloadLen=$payloadLen|datagramSize=$datagramSize|truncated=$truncated|src=$srcHost:$srcPort"
}

check_ud2() {
  local recv failureVoice sentHex sentLen maxSize payloadHex payloadLen datagramSize truncated
  local srcHost srcPort senderHost senderPort
  ud2_detector_control
  run_control UD2
  parse_record "$REC" "record:udp|case=UD2|" "the UD2 record"
  for key in recv failureVoice sentPayloadHex sentPayloadLen maxSize payloadHex payloadLen \
    datagramSize truncated srcHost srcPort senderHost senderPort; do
    require_field "$key" "the UD2 record" >/dev/null
  done
  bound_field recv recv "the UD2 record"
  bound_field failureVoice failureVoice "the UD2 record"
  bound_field sentHex sentPayloadHex "the UD2 record"
  bound_field sentLen sentPayloadLen "the UD2 record"
  bound_field maxSize maxSize "the UD2 record"
  bound_field payloadHex payloadHex "the UD2 record"
  bound_field payloadLen payloadLen "the UD2 record"
  bound_field datagramSize datagramSize "the UD2 record"
  bound_field truncated truncated "the UD2 record"
  bound_field srcHost srcHost "the UD2 record"
  bound_field srcPort srcPort "the UD2 record"
  bound_field senderHost senderHost "the UD2 record"
  bound_field senderPort senderPort "the UD2 record"
  [ "$recv" = some ] || then_failed "UD2 Then: Option RecvFrom was not some (recv=$recv)"
  field_is_none "$failureVoice" ||
    then_failed "UD2 Then: failureVoice=[$failureVoice], expected none"
  field_is_true "$truncated" ||
    then_failed "UD2 Then: truncated=$truncated, expected true"
  assert_hex_len "$sentHex" "$sentLen" "UD2 sent payload"
  assert_hex_len "$payloadHex" "$payloadLen" "UD2 received payload"
  for value in maxSize sentLen payloadLen datagramSize; do
    is_decimal "${!value}" || then_failed "UD2 Then: $value=${!value} is not a decimal byte count"
  done
  [ "$sentLen" -gt "$maxSize" ] ||
    then_failed "UD2 Then: sentPayloadLen=$sentLen is not larger than maxSize=$maxSize"
  [ "$payloadLen" = "$maxSize" ] ||
    then_failed "UD2 Then: payloadLen=$payloadLen, expected exactly maxSize=$maxSize"
  [ "$payloadLen" -lt "$sentLen" ] ||
    then_failed "UD2 Then: payloadLen=$payloadLen is not shorter than the sender's $sentLen bytes"
  prefix_ok "$sentHex" "$payloadHex" ||
    then_failed "UD2 Then: payloadHex is not the first maxSize bytes of the submitted sentPayloadHex"
  [ "$datagramSize" = "$sentLen" ] ||
    then_failed "UD2 Then: datagramSize=$datagramSize, expected the sender's actual byte count $sentLen"
  [ "$datagramSize" -gt "$maxSize" ] ||
    then_failed "UD2 Then: datagramSize=$datagramSize is not larger than maxSize=$maxSize"
  [ "$datagramSize" != "$maxSize" ] ||
    then_failed "UD2 Then: datagramSize=$datagramSize equals maxSize=$maxSize instead of the sender's size"
  [ "$srcHost" = "$senderHost" ] ||
    then_failed "UD2 Then: source host [$srcHost] is not the sender's bound host [$senderHost]"
  [ "$srcPort" = "$senderPort" ] ||
    then_failed "UD2 Then: source port [$srcPort] is not the sender's bound port [$senderPort]"
  [ "$senderHost" = "127.0.0.1" ] ||
    then_failed "UD2 Then: sender host [$senderHost] is not loopback 127.0.0.1"
  note "UD2|ok|maxSize=$maxSize|payloadLen=$payloadLen|datagramSize=$datagramSize|truncated=$truncated"
}

check_ud3() {
  local liveSendResult liveSendVoice liveLocalResult liveLocalVoice liveLocalHost liveLocalPort
  local sendResult sendVoice recvResult recvVoice localResult localVoice failureVoice
  ud3_detector_control
  run_control UD3
  parse_record "$REC" "record:udp|case=UD3|" "the UD3 record"
  for key in liveSendResult liveSendVoice liveLocalResult liveLocalVoice liveLocalHost liveLocalPort \
    sendResult sendVoice recvResult recvVoice localResult localVoice failureVoice; do
    require_field "$key" "the UD3 record" >/dev/null
  done
  bound_field liveSendResult liveSendResult "the UD3 record"
  bound_field liveSendVoice liveSendVoice "the UD3 record"
  bound_field liveLocalResult liveLocalResult "the UD3 record"
  bound_field liveLocalVoice liveLocalVoice "the UD3 record"
  bound_field liveLocalHost liveLocalHost "the UD3 record"
  bound_field liveLocalPort liveLocalPort "the UD3 record"
  bound_field sendResult sendResult "the UD3 record"
  bound_field sendVoice sendVoice "the UD3 record"
  bound_field recvResult recvResult "the UD3 record"
  bound_field recvVoice recvVoice "the UD3 record"
  bound_field localResult localResult "the UD3 record"
  bound_field localVoice localVoice "the UD3 record"
  bound_field failureVoice failureVoice "the UD3 record"
  field_is_none "$failureVoice" ||
    then_failed "UD3 Then: failureVoice=[$failureVoice], expected none"
  # The pre-close live observations are the affirmative control of the same success/refusal detector: a live
  # handle's operations report success and no failure voice, and the same detector rejects the closed results.
  live_success_ok "$liveSendResult" "$liveSendVoice" ||
    then_failed "UD3 Then: the live send did not report success (result=$liveSendResult voice=[$liveSendVoice])"
  live_success_ok "$liveLocalResult" "$liveLocalVoice" ||
    then_failed "UD3 Then: the live localAddr did not report success (result=$liveLocalResult voice=[$liveLocalVoice])"
  [ "$liveLocalHost" = "127.0.0.1" ] ||
    then_failed "UD3 Then: live localAddr host [$liveLocalHost] is not loopback 127.0.0.1"
  is_decimal "$liveLocalPort" ||
    then_failed "UD3 Then: liveLocalPort [$liveLocalPort] is not a decimal port"
  if live_success_ok "$sendResult" "$sendVoice"; then
    then_failed "UD3 Then: the closed sendTo reported a live success"
  fi
  if live_success_ok "$recvResult" "$recvVoice"; then
    then_failed "UD3 Then: the closed recvFrom reported a live success"
  fi
  closed_refusal_ok sendTo "$sendResult" "$sendVoice" ||
    then_failed "UD3 Then: closed sendTo did not refuse with the exact voice (result=$sendResult voice=[$sendVoice])"
  closed_refusal_ok recvFrom "$recvResult" "$recvVoice" ||
    then_failed "UD3 Then: closed recvFrom did not refuse with the exact voice (result=$recvResult voice=[$recvVoice])"
  closed_refusal_ok localAddr "$localResult" "$localVoice" ||
    then_failed "UD3 Then: closed localAddr did not refuse with the exact voice (result=$localResult voice=[$localVoice])"
  [ "$recvResult" != none ] ||
    then_failed "UD3 Then: the closed recvFrom reported none instead of a loud failure"
  note "UD3|ok|liveLocal=$liveLocalHost:$liveLocalPort|send=$sendVoice|recv=$recvVoice|local=$localVoice"
}

# --- parser self-test --------------------------------------------------------------------------

parser_selftest() {
  local good='record:udp|case=UD1|recv=some|payloadHex=abcd|payloadLen=2|failureVoice=none'
  local bad rc
  (
    parse_record "$good" 'record:udp|case=UD1|' 'the PARSER good record'
    require_field recv 'the PARSER good record' >/dev/null
    require_field payloadHex 'the PARSER good record' >/dev/null
    assert_hex_len "$(require_field payloadHex 'the PARSER good record')" \
      "$(require_field payloadLen 'the PARSER good record')" 'the PARSER good payload'
  ) >/dev/null 2>&1 || setup_error "PARSER: a well-formed record was rejected"
  for bad in \
    'record:udp|case=UD1|recv=some|novalue' \
    'record:udp|case=UD1|recv=some|bad-key=1' \
    'record:udp|case=UD1|recv=some|recv=none' \
    'record:udp|case=UD2|recv=some' \
    'udp|case=UD1|recv=some' \
    'record:udp|case=UD1|'; do
    rc=0
    ( parse_record "$bad" 'record:udp|case=UD1|' 'the PARSER bad record' ) >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] ||
      setup_error "PARSER: a malformed record was not rejected with the Then status 1" \
        "record: [$bad] exit: [$rc]"
  done
  # A missing required field and a payload-length mismatch are also the Then status, never a pass.
  rc=0
  ( parse_record "$good" 'record:udp|case=UD1|' 'the PARSER good record'
    require_field missingKey 'the PARSER good record' ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "PARSER: a missing required field was not rejected with the Then status 1" "exit: [$rc]"
  rc=0
  ( parse_record 'record:udp|case=UD1|recv=' 'record:udp|case=UD1|' 'the PARSER empty record'
    require_field recv 'the PARSER empty record' ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "PARSER: an empty required field was not rejected with the Then status 1" "exit: [$rc]"
  rc=0
  ( parse_record "$good" 'record:udp|case=UD1|' 'the PARSER good record'
    assert_hex_len abcd 3 'the PARSER bad payload' ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "PARSER: a payload length mismatch was not rejected with the Then status 1" "exit: [$rc]"
  note "PARSER self-test holds — well-formed records parse; missing '=', malformed keys, repeated keys, near-miss records, missing fields and length mismatches are rejected"
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" "usage: nix develop -c bash tests/udp-contract.sh <UD1|UD2|UD3|PARSER>"
scenario="$1"
case "$scenario" in
UD1 | UD2 | UD3 | PARSER) : ;;
*)
  setup_error "unknown scenario '$scenario'" "known: UD1, UD2, UD3, PARSER"
  ;;
esac

case "$scenario" in
UD1) check_ud1 ;;
UD2) check_ud2 ;;
UD3) check_ud3 ;;
PARSER) parser_selftest ;;
esac

exit 0

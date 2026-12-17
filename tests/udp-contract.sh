#!/usr/bin/env bash
# UDP datagram contract checks: see tests/udp-contract.md.
#
#   nix develop -c bash tests/udp-contract.sh UD1
#   nix develop -c bash tests/udp-contract.sh UD2
#   nix develop -c bash tests/udp-contract.sh UD3
#   nix develop -c bash tests/udp-contract.sh UD4
#   nix develop -c bash tests/udp-contract.sh UD5
#   nix develop -c bash tests/udp-contract.sh PARSER
#
# UD1–UD3 drive the public `controls` executable in its `--udp-contract <scenario>` record mode and read its
# single `record:udp|case=<scenario>|` record from stdout, binding every assertion to the record's own named
# field. UD4–UD5 use the pinned-idiom fixture: a route probe for the pinned route names runs before the object
# facet and the temporary native driver are built, the driver is compiled from stdin against the built tree and
# linked through the tcpClient response file with the UDP module's object appended (no tracked executable, no
# Lake target), and its single record is read the same way. No external peer or network service is reached:
# every scenario uses two same-process loopback UDP endpoints (UD3 uses one), and no assertion reads a live
# clock. A watchdog only bounds the whole invocation; it is never a Then.
#
# The exit status classifies a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (a required field reports the other value or the wrong relation, the
#       received payload is not bound to its own hex length, a required field is missing or empty)
#   2   setup only (no scenario id or an unknown one, the controls executable did not run or did not print
#       its baseline header, a record line was absent or repeated, a malformed record field, a premise the
#       scenario cannot express, or a same-run detector control that failed to fire)
#   3   the intended public route is absent at this revision — the pinned-route probe of UD4/UD5 reports the
#       absent module or absent route names; UD1–UD3 drive the public controls mode directly and never exit 3
#   124 the subject outlived the bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'udp-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-300}"
readonly RSP=".lake/build/bin/tcpClient.rsp"

setup_error() {
  printf 'udp-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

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
field_absent_ok() { [ -z "${FIELDS[$1]+present}" ]; }

# require_no_failure <what> — the driver's own unexpected-failure field must be absent; the per-operation
# fields localise a subject failure.
require_no_failure() {
  local what="$1"
  [ -z "${FIELDS[failure]+present}" ] ||
    then_failed "$what carries failure=[${FIELDS[failure]}]"
}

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

# --- pinned datagram client (UD4/UD5) ------------------------------------------------------------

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

# lane_refusal_parse <voice> <text> — parse an exact Udp.PinnedClient.<op> owner-refusal sentence into
# PARSED_ATTEMPT and PARSED_OWNER, returning 1 when the voice or the whole sentence does not match.
PARSED_ATTEMPT=""
PARSED_OWNER=""
lane_refusal_parse() {
  local voice="$1" text="$2" re
  PARSED_ATTEMPT=""
  PARSED_OWNER=""
  case "$voice" in
  Udp.PinnedClient.sendTo)
    re="^Udp\\.PinnedClient\\.sendTo: the step is firing on worker ([0-9]+), not the client's owner worker ([0-9]+) \\(or it is on another executor\\); run the operation on the client's owner lane$"
    ;;
  Udp.PinnedClient.recvFrom)
    re="^Udp\\.PinnedClient\\.recvFrom: the step is firing on worker ([0-9]+), not the client's owner worker ([0-9]+) \\(or it is on another executor\\); run the operation on the client's owner lane$"
    ;;
  Udp.PinnedClient.close)
    re="^Udp\\.PinnedClient\\.close: the step is firing on worker ([0-9]+), not the client's owner worker ([0-9]+) \\(or it is on another executor\\); run the operation on the client's owner lane$"
    ;;
  *) return 1 ;;
  esac
  [[ "$text" =~ $re ]] || return 1
  PARSED_ATTEMPT="${BASH_REMATCH[1]}"
  PARSED_OWNER="${BASH_REMATCH[2]}"
  return 0
}

parse_lane_refusal_voice() {
  local voice="$1" text="$2" what="$3"
  if ! lane_refusal_parse "$voice" "$text"; then
    then_failed "$what refusal text is not the $voice owner-refusal voice: [$text]"
  fi
}

ud4_detector_control() {
  local good='record:udp|case=UD4|recv=some|payloadHex=abcd|payloadLen=2|ownerWorker=0|deliverWorker=0'
  local with_field='record:udp|case=UD4|recv=some|payloadHex=abcd|payloadLen=2|ownerWorker=0|deliverWorker=0|foreignLane=1'
  if ! hex_len_ok "abcd" 2; then
    setup_error "UD4 detector control: hex_len_ok rejected a well-formed length"
  fi
  if hex_len_ok "abcd" 3; then
    setup_error "UD4 detector control: hex_len_ok accepted a wrong length"
  fi
  if ! hex_equal_ok "abcd" "abcd"; then
    setup_error "UD4 detector control: hex_equal_ok rejected equal payloads"
  fi
  if hex_equal_ok "abcd" "abce"; then
    setup_error "UD4 detector control: hex_equal_ok accepted a mismatched payload"
  fi
  if ! field_is_false false; then
    setup_error "UD4 detector control: field_is_false rejected the false reading"
  fi
  if field_is_false true; then
    setup_error "UD4 detector control: field_is_false accepted the true reading"
  fi
  if ! field_is_none none; then
    setup_error "UD4 detector control: field_is_none rejected the none reading"
  fi
  if field_is_none "some:failed"; then
    setup_error "UD4 detector control: field_is_none accepted a failure reading"
  fi
  if ! is_decimal 0; then
    setup_error "UD4 detector control: is_decimal rejected the worker index 0"
  fi
  if is_decimal "-1" || is_decimal "1x"; then
    setup_error "UD4 detector control: is_decimal accepted a non-decimal worker index"
  fi
  if ! ( parse_record "$good" 'record:udp|case=UD4|' 'the UD4 absence control record'
    field_absent_ok foreignLane ); then
    setup_error "UD4 detector control: field_absent_ok rejected a record without foreignLane"
  fi
  if ( parse_record "$with_field" 'record:udp|case=UD4|' 'the UD4 absence control record'
    field_absent_ok foreignLane ); then
    setup_error "UD4 detector control: field_absent_ok accepted a record carrying foreignLane"
  fi
}

ud5_detector_control() {
  if ! lane_refusal_parse "Udp.PinnedClient.sendTo" \
    "Udp.PinnedClient.sendTo: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD5 detector control: the parser rejected the exact sendTo sentence"
  fi
  [ "$PARSED_ATTEMPT" = 1 ] && [ "$PARSED_OWNER" = 0 ] ||
    setup_error "UD5 detector control: the parser bound attempt=[$PARSED_ATTEMPT] owner=[$PARSED_OWNER]"
  if ! lane_refusal_parse "Udp.PinnedClient.recvFrom" \
    "Udp.PinnedClient.recvFrom: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD5 detector control: the parser rejected the exact recvFrom sentence"
  fi
  if ! lane_refusal_parse "Udp.PinnedClient.close" \
    "Udp.PinnedClient.close: the step is firing on worker 2, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD5 detector control: the parser rejected the exact close sentence"
  fi
  if lane_refusal_parse "Udp.PinnedClient.sendTo" \
    "Udp.PinnedClient.recvFrom: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD5 detector control: the parser accepted another operation's voice"
  fi
  if lane_refusal_parse "Udp.PinnedClient.sendTo" \
    "Udp.PinnedClient.sendTo: the step is firing on worker 1, not the client's owner worker (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD5 detector control: the parser accepted a sentence missing the owner index"
  fi
  if lane_refusal_parse "Udp.PinnedClient.close" \
    "Udp.PinnedClient.close: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane."; then
    setup_error "UD5 detector control: the parser accepted a near-miss sentence"
  fi
}

# probe_absent <log> — the probe's diagnostics are exactly the absent-module or absent-route names for the
# pinned datagram surface, so the intended public route does not exist at this revision. Any other diagnostic
# is a fixture or setup fault.
probe_absent() {
  local log="$1" count=0 line
  while IFS= read -r line; do
    case "$line" in
    *"error:"* | *"error(lean."*)
      count=$((count + 1))
      case "$line" in
      *"of module LeanIn.Net.Udp does not exist"*) : ;;
      *"unknown module prefix 'LeanIn.Net.Udp'"*) : ;;
      *"object file"*"LeanIn/Net/Udp.olean"*"does not exist"*) : ;;
      *"Unknown identifier \`LeanIn.Net.Udp.PinnedClient"*) : ;;
      *"unknown identifier"*"LeanIn.Net.Udp.PinnedClient"*) : ;;
      *"Unknown constant \`LeanIn.Net.Udp.PinnedClient"*) : ;;
      *"unknown constant"*"LeanIn.Net.Udp.PinnedClient"*) : ;;
      *"invalid field"*"LeanIn.Net.Udp.PinnedClient"*) : ;;
      *) return 1 ;;
      esac
      ;;
    esac
  done <"$log"
  [ "$count" -ge 1 ]
}

# route_probe <scenario> — compiles the probe that names the pinned route and its operations. A success means
# the route exists; the exact absence diagnostics mean it does not; anything else is setup.
route_probe() {
  local id="$1" log="$tmp/probe-lean.log" rc
  cat >"$tmp/RouteProbe.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Udp

open LeanIn

private def probeOpen (addr : Std.Net.SocketAddress) :
    LeanIn.Task.EAsync LeanIn.Net.Error LeanIn.Net.Udp.PinnedClient :=
  LeanIn.Net.Udp.PinnedClient.«open» addr

private def probeSendTo (pc : LeanIn.Net.Udp.PinnedClient) (data : ByteArray)
    (target : Std.Net.SocketAddress) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit :=
  LeanIn.Net.Udp.PinnedClient.sendTo pc data target

private def probeRecvFrom (pc : LeanIn.Net.Udp.PinnedClient) (maxSize : Nat) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Option LeanIn.Net.Udp.RecvFrom) :=
  LeanIn.Net.Udp.PinnedClient.recvFrom pc maxSize

private def probeClose (pc : LeanIn.Net.Udp.PinnedClient) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit :=
  LeanIn.Net.Udp.PinnedClient.close pc

private def probeLocalAddr (pc : LeanIn.Net.Udp.PinnedClient) :
    IO Std.Net.SocketAddress :=
  LeanIn.Net.Udp.PinnedClient.localAddr pc
LEAN
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/RouteProbe.c" \
    <"$tmp/RouteProbe.lean" >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the route probe compile" "$(tail -n 10 "$log")"
  [ "$rc" -eq 0 ] && return 0
  if probe_absent "$log"; then
    printf 'udp-contract: the intended public route is absent at this revision; no record was produced\n' >&2
    sed -n '1,24p' "$log" >&2
    exit 3
  fi
  setup_error "the route probe failed with diagnostics that are not the absent-route rejection" \
    "$(tail -n 30 "$log")"
}

# build_absent <log> — the module build failed only because LeanIn/Net/Udp.lean does not exist.
build_absent() {
  local log="$1" errors
  grep -q 'file: .*LeanIn/Net/Udp\.lean' "$log" || return 1
  grep -q 'no such file or directory (error code: 2)' "$log" || return 1
  errors="$(grep -E '^error:' "$log" || true)"
  [ "$(printf '%s\n' "$errors" | grep -c .)" -eq 2 ] || return 1
  printf '%s\n' "$errors" | grep -qx 'error: no such file or directory (error code: 2)' || return 1
  printf '%s\n' "$errors" | grep -qx 'error: build failed' || return 1
}

# udp_surface <scenario> — builds the module and corroborates its absence with the probe when the source is
# missing. A build failure that is not the missing source, and a probe failure that is not the absent route,
# are setup.
udp_surface() {
  local id="$1" log="$tmp/udp-build.log" rc
  bounded_build lake build LeanIn.Net.Udp >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the LeanIn.Net.Udp build" "$(tail -n 10 "$log")"
  if [ "$rc" -eq 0 ]; then
    route_probe "$id"
    return 0
  fi
  if build_absent "$log"; then
    printf 'udp-contract: LeanIn/Net/Udp.lean is absent at this revision; the probe corroborates it\n' >&2
    sed -n '1,12p' "$log" >&2
  else
    setup_error "the LeanIn.Net.Udp target did not build for a reason other than a missing source" \
      "$(tail -n 20 "$log")"
  fi
  route_probe "$id"
}

driver_source() {
  local out="$1"
  cat >"$out" <<'LEAN'
import LeanIn
import LeanIn.Net.Udp

open LeanIn

namespace UdpPinnedContract

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def netText : LeanIn.Net.Error → String
  | .connect m => oneLine m
  | .dns m => oneLine m
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io m => oneLine m

private def netWord : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

private abbrev EA := LeanIn.Task.EAsync LeanIn.Net.Error

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def netIO {α : Type} (a : EA α) : LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (.userError (netText e))) ctx') ctx⟩

private def captureNet {α : Type} (a : EA α) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def addrHost (a : Std.Net.SocketAddress) : String :=
  match a with
  | .v4 x =>
      let o := x.addr.octets
      s!"{o[0]!}.{o[1]!}.{o[2]!}.{o[3]!}"
  | .v6 x =>
      let segs := x.addr.segments.toArray
      String.intercalate ":" (segs.toList.map toString)

private def addrPort (a : Std.Net.SocketAddress) : Nat :=
  match a with
  | .v4 x => x.port.toNat
  | .v6 x => x.port.toNat

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def addField (fields : IO.Ref (List String)) (field : String) : IO Unit :=
  fields.modify (fun fs => fs ++ [field])

private def addFailure (fields : IO.Ref (List String)) (detail : String) : IO Unit := do
  let fs ← fields.get
  unless fs.any (fun f => f.startsWith "failure=") do
    addField fields s!"failure={detail}"

private def currentWorker : LeanIn.Task.EAsync IO.Error Nat :=
  ⟨fun k ctx => k (.ok (match ctx.currentOwnerLane? with
    | some (_, index) => index
    | none => 999999)) ctx⟩

private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit :=
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit :=
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

private def lanePush {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat) :
    LeanIn.Task.Item → BaseIO Unit :=
  fun it => do
    match ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable it).val with
    | .accepted => pure ()
    | .refused  => pure ()

private def runOnLaneTo {cap : Nat} (e : LeanIn.Runtime.Executor cap) (workLane resumeLane : Nat)
    (act : LeanIn.Task.EAsync IO.Error Unit) : LeanIn.Task.EAsync IO.Error Unit := do
  let cell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let cancel ← liftIO LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (fun i => do
      try
        LeanIn.Runtime.fired cancel e act
          (fun v _ => LeanIn.Task.Join.resolveFirst cell (lanePush e resumeLane) v) i
      catch err =>
        LeanIn.Task.Join.resolveFirst cell (lanePush e resumeLane) (.error err))
  match ← liftM (LeanIn.Sched.Executor.tryPushPinnedRaw e workLane (LeanIn.Task.Item.sendable item).val) with
  | .accepted => pure ()
  | .refused => throw (.userError "udp-pinned-contract: the lane item was refused")
  let waitCancel ← liftIO LeanIn.Task.Cancel.new
  let waitTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨cell, waitCancel⟩
  let _ ← LeanIn.Task.Async.await waitTask
  pure ()

private def stopJoin {cap : Nat} (fields : IO.Ref (List String))
    (c : LeanIn.Runtime.Carriers cap) : IO Unit := do
  try
    LeanIn.Runtime.Carriers.stop c
    LeanIn.Runtime.Carriers.join c
  catch err => addFailure fields (errorText err)

private def ud4Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let receiver ← netIO (LeanIn.Net.Udp.PinnedClient.«open» (LeanIn.Runtime.loopback 0))
  let sender ← netIO (LeanIn.Net.Udp.PinnedClient.«open» (LeanIn.Runtime.loopback 0))
  let ownerWorker ← currentWorker
  let rAddr ← liftIO (receiver.localAddr : IO Std.Net.SocketAddress)
  let sAddr ← liftIO (sender.localAddr : IO Std.Net.SocketAddress)
  let payload : ByteArray := "leanin-udp-pinned-round-trip".toUTF8
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let started ← liftIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let recvTask ← LeanIn.Task.MonadAsync.spawn (do
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
    netIO (LeanIn.Net.Udp.PinnedClient.recvFrom receiver 64))
  let _ ← LeanIn.Runtime.Leaf.awaitPromiseE hooks started
  let sendRes ← captureNet (LeanIn.Net.Udp.PinnedClient.sendTo sender payload rAddr)
  match sendRes with
  | .error err =>
      liftIO do
        addField fields "recv=error"
        addField fields s!"failureVoice={netText err}"
        addField fields s!"ownerWorker={ownerWorker}"
  | .ok () =>
      let res ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await recvTask)
      let deliverWorker ← currentWorker
      match res with
      | .error err =>
          liftIO do
            addField fields "recv=error"
            addField fields s!"failureVoice={errorText err}"
            addField fields s!"ownerWorker={ownerWorker}"
      | .ok none =>
          liftIO do
            addField fields "recv=none"
            addField fields "failureVoice=none"
            addField fields s!"ownerWorker={ownerWorker}"
      | .ok (some d) =>
          liftIO do
            addField fields "recv=some"
            addField fields "failureVoice=none"
            addField fields s!"sentPayloadHex={hexBytes payload}"
            addField fields s!"sentPayloadLen={payload.size}"
            addField fields s!"payloadHex={hexBytes d.payload}"
            addField fields s!"payloadLen={d.payload.size}"
            addField fields s!"srcHost={addrHost d.source}"
            addField fields s!"srcPort={addrPort d.source}"
            addField fields s!"senderHost={addrHost sAddr}"
            addField fields s!"senderPort={addrPort sAddr}"
            addField fields s!"truncated={d.truncated}"
            addField fields s!"datagramSize={d.datagramSize}"
            addField fields s!"ownerWorker={ownerWorker}"
            addField fields s!"deliverWorker={deliverWorker}"
  let _ ← try netIO (LeanIn.Net.Udp.PinnedClient.close receiver) catch _ => pure ()
  let _ ← try netIO (LeanIn.Net.Udp.PinnedClient.close sender) catch _ => pure ()
  pure ()

private def ud5AttemptBody {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (sender : LeanIn.Net.Udp.PinnedClient) (target : Std.Net.SocketAddress)
    (attemptPayload : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let lane ← currentWorker
  let res ← captureNet (LeanIn.Net.Udp.PinnedClient.sendTo sender attemptPayload target)
  match res with
  | .ok () =>
      liftIO do
        addField fields s!"foreignLane={lane}"
        addField fields "sendResult=ok"
        addField fields "sendVoice=none"
  | .error err =>
      liftIO do
        addField fields s!"foreignLane={lane}"
        addField fields "sendResult=error"
        addField fields s!"sendVoice={netText err}"

private def ud5Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let receiver ← netIO (LeanIn.Net.Udp.PinnedClient.«open» (LeanIn.Runtime.loopback 0))
  let sender ← netIO (LeanIn.Net.Udp.PinnedClient.«open» (LeanIn.Runtime.loopback 0))
  let ownerWorker ← currentWorker
  let rAddr ← liftIO (receiver.localAddr : IO Std.Net.SocketAddress)
  let sAddr ← liftIO (sender.localAddr : IO Std.Net.SocketAddress)
  let attemptPayload : ByteArray := "udp5-offowner-attempt".toUTF8
  let controlPayload : ByteArray := "udp5-owner-control".toUTF8
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let started ← liftIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let recvTask ← LeanIn.Task.MonadAsync.spawn (do
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
    netIO (LeanIn.Net.Udp.PinnedClient.recvFrom receiver 64))
  let _ ← LeanIn.Runtime.Leaf.awaitPromiseE hooks started
  liftIO (addField fields s!"ownerWorker={ownerWorker}")
  liftIO (addField fields s!"attemptPayloadHex={hexBytes attemptPayload}")
  liftIO (addField fields s!"attemptPayloadLen={attemptPayload.size}")
  runOnLaneTo e 1 0 (ud5AttemptBody e sender rAddr attemptPayload fields)
  let sendRes ← captureNet (LeanIn.Net.Udp.PinnedClient.sendTo sender controlPayload rAddr)
  match sendRes with
  | .error err =>
      liftIO do
        addField fields "recv=error"
        addField fields s!"failureVoice={netText err}"
  | .ok () =>
      let res ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await recvTask)
      let deliverWorker ← currentWorker
      match res with
      | .error err =>
          liftIO do
            addField fields "recv=error"
            addField fields s!"failureVoice={errorText err}"
      | .ok none =>
          liftIO do
            addField fields "recv=none"
            addField fields "failureVoice=none"
      | .ok (some d) =>
          liftIO do
            addField fields "recv=some"
            addField fields "failureVoice=none"
            addField fields s!"sentPayloadHex={hexBytes controlPayload}"
            addField fields s!"sentPayloadLen={controlPayload.size}"
            addField fields s!"payloadHex={hexBytes d.payload}"
            addField fields s!"payloadLen={d.payload.size}"
            addField fields s!"srcHost={addrHost d.source}"
            addField fields s!"srcPort={addrPort d.source}"
            addField fields s!"senderHost={addrHost sAddr}"
            addField fields s!"senderPort={addrPort sAddr}"
            addField fields s!"truncated={d.truncated}"
            addField fields s!"datagramSize={d.datagramSize}"
            addField fields s!"deliverWorker={deliverWorker}"
  let _ ← try netIO (LeanIn.Net.Udp.PinnedClient.close receiver) catch _ => pure ()
  let _ ← try netIO (LeanIn.Net.Udp.PinnedClient.close sender) catch _ => pure ()
  pure ()

end UdpPinnedContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "UD4" | "UD5" =>
          let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
          let carriers ← LeanIn.Runtime.startCarriers e 2
          let fields ← IO.mkRef ([] : List String)
          let done ← UdpPinnedContract.Latch.new
          let guarded : LeanIn.Task.EAsync IO.Error Unit := do
            try
              match id with
              | "UD4" => UdpPinnedContract.ud4Program e fields
              | _ => UdpPinnedContract.ud5Program e fields
            catch err =>
              UdpPinnedContract.liftIO (UdpPinnedContract.addFailure fields (UdpPinnedContract.errorText err))
            UdpPinnedContract.liftIO done.signal
          let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
          done.wait
          UdpPinnedContract.stopJoin fields carriers
          let fs ← fields.get
          UdpPinnedContract.say s!"record:udp|case={id}|{String.intercalate "|" fs}"
          return 0
      | _ =>
          IO.eprintln "usage: udpPinnedContract <UD4|UD5>"
          return 2
  | _ =>
      IO.eprintln "usage: udpPinnedContract <UD4|UD5>"
      return 2
LEAN
}

# build_and_link <scenario> — the existing targets the driver runs against, the interpreter library, the filtered
# link response, the object facet of the UDP module, and the driver itself. Building and linking are setup.
build_and_link() {
  local id="$1"
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local udp_obj found=0 obj

  bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient target did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"

  udp_surface "$id"

  bounded_build lake build LeanIn.Net.Udp:o tcpClient >"$tmp/objects.log" 2>&1 ||
    setup_error "the LeanIn.Net.Udp link object did not build" "$(tail -n 20 "$tmp/objects.log")"
  local -a link_extra=()
  for obj in "$repo_root"/.lake/build/ir/LeanIn/Net/Udp*.c.o.export; do
    [ -e "$obj" ] || continue
    found=1
    link_extra+=("$obj")
  done
  [ "$found" -eq 1 ] ||
    setup_error "the UDP module built no link object" \
      "expected $repo_root/.lake/build/ir/LeanIn/Net/Udp.c.o.export"

  driver_source "$tmp/UdpPinnedDriver.lean"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/UdpPinnedDriver.c" \
    <"$tmp/UdpPinnedDriver.lean" >"$tmp/driver-lean.log" 2>&1
  local rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the driver compile" "$(tail -n 10 "$tmp/driver-lean.log")"
  if [ "$rc" -ne 0 ]; then
    sed -n '1,40p' "$tmp/driver-lean.log" >&2
    then_failed "the driver did not elaborate against the public route the probe accepted"
  fi
  [ -s "$tmp/UdpPinnedDriver.c" ] || setup_error "the driver produced no C output" "$tmp/UdpPinnedDriver.c is empty"

  bounded_build lake env leanc -o "$tmp/udpPinnedDriver" "$tmp/UdpPinnedDriver.c" "${link_extra[@]}" "@$tmp/link.rsp" \
    >"$tmp/driver-link.log" 2>&1 ||
    setup_error "the driver did not link" "$(tail -n 20 "$tmp/driver-link.log")"
  [ -x "$tmp/udpPinnedDriver" ] ||
    setup_error "the driver was not produced" "expected $tmp/udpPinnedDriver to be executable"
}

run_pinned_driver() {
  local id="$1" out rc=0 errfile
  errfile="$tmp/${id}.err"
  out="$(bounded "$tmp/udpPinnedDriver" "$id" 2>"$errfile")" || rc=$?
  case "$rc" in
  0) : ;;
  124) watchdog_expired "the $id driver" "stdout: [$out]" "stderr: [$(cat "$errfile" 2>/dev/null || true)]" ;;
  137) sigkill_terminated "the $id driver" "stdout: [$out]" "stderr: [$(cat "$errfile" 2>/dev/null || true)]" ;;
  2)
    setup_error "the $id driver reported a fixture setup failure (exit 2)" \
      "stdout: [$out]" "stderr: [$(cat "$errfile" 2>/dev/null || true)]"
    ;;
  *)
    setup_error "the $id driver exited $rc without a classified record" \
      "stdout: [$out]" "stderr: [$(cat "$errfile" 2>/dev/null || true)]"
    ;;
  esac
  REC="$(only_record "$out" "record:udp|case=${id}|" "the $id driver")"
}

check_ud4() {
  local recv failureVoice sentHex sentLen payloadHex payloadLen srcHost srcPort senderHost senderPort
  local truncated datagramSize ownerWorker deliverWorker
  ud4_detector_control
  build_and_link UD4
  run_pinned_driver UD4
  parse_record "$REC" "record:udp|case=UD4|" "the UD4 record"
  require_no_failure "the UD4 record"
  for key in recv failureVoice sentPayloadHex sentPayloadLen payloadHex payloadLen srcHost srcPort \
    senderHost senderPort truncated datagramSize ownerWorker deliverWorker; do
    require_field "$key" "the UD4 record" >/dev/null
  done
  bound_field recv recv "the UD4 record"
  bound_field failureVoice failureVoice "the UD4 record"
  bound_field payloadHex payloadHex "the UD4 record"
  bound_field payloadLen payloadLen "the UD4 record"
  bound_field sentHex sentPayloadHex "the UD4 record"
  bound_field sentLen sentPayloadLen "the UD4 record"
  bound_field srcHost srcHost "the UD4 record"
  bound_field srcPort srcPort "the UD4 record"
  bound_field senderHost senderHost "the UD4 record"
  bound_field senderPort senderPort "the UD4 record"
  bound_field truncated truncated "the UD4 record"
  bound_field datagramSize datagramSize "the UD4 record"
  bound_field ownerWorker ownerWorker "the UD4 record"
  bound_field deliverWorker deliverWorker "the UD4 record"
  [ "$recv" = some ] || then_failed "UD4 Then: Option RecvFrom was not some (recv=$recv)"
  field_is_none "$failureVoice" ||
    then_failed "UD4 Then: failureVoice=[$failureVoice], expected none"
  assert_hex_len "$sentHex" "$sentLen" "UD4 sent payload"
  assert_hex_len "$payloadHex" "$payloadLen" "UD4 received payload"
  hex_equal_ok "$payloadHex" "$sentHex" ||
    then_failed "UD4 Then: received payloadHex does not equal the submitted sentPayloadHex"
  [ "$payloadLen" = "$sentLen" ] ||
    then_failed "UD4 Then: payloadLen=$payloadLen, expected the sender's byte count $sentLen"
  field_is_false "$truncated" ||
    then_failed "UD4 Then: truncated=$truncated, expected false"
  is_decimal "$datagramSize" ||
    then_failed "UD4 Then: datagramSize=$datagramSize is not a decimal byte count"
  [ "$datagramSize" = "$payloadLen" ] ||
    then_failed "UD4 Then: datagramSize=$datagramSize, expected the payload byte count $payloadLen"
  [ "$srcHost" = "$senderHost" ] ||
    then_failed "UD4 Then: source host [$srcHost] is not the sender's bound host [$senderHost]"
  [ "$srcPort" = "$senderPort" ] ||
    then_failed "UD4 Then: source port [$srcPort] is not the sender's bound port [$senderPort]"
  [ "$senderHost" = "127.0.0.1" ] ||
    then_failed "UD4 Then: sender host [$senderHost] is not loopback 127.0.0.1"
  is_decimal "$senderPort" ||
    then_failed "UD4 Then: senderPort [$senderPort] is not a decimal port"
  is_decimal "$ownerWorker" ||
    then_failed "UD4 Then: ownerWorker=[$ownerWorker] is not a decimal worker index"
  is_decimal "$deliverWorker" ||
    then_failed "UD4 Then: deliverWorker=[$deliverWorker] is not a decimal worker index"
  [ "$ownerWorker" = 0 ] ||
    then_failed "UD4 Then: ownerWorker=[$ownerWorker], expected the pinned owner worker 0"
  [ "$deliverWorker" = "$ownerWorker" ] ||
    then_failed "UD4 Then: delivering worker [$deliverWorker] is not the pinned owner worker [$ownerWorker]"
  if ! field_absent_ok foreignLane; then
    then_failed "UD4 Then: a successful owner-lane delivery record carries a foreignLane field"
  fi
  note "UD4|ok|ownerWorker=$ownerWorker|deliverWorker=$deliverWorker|payloadLen=$payloadLen|datagramSize=$datagramSize"
}

check_ud5() {
  local recv failureVoice sentHex sentLen payloadHex payloadLen attemptHex attemptLen
  local srcHost srcPort senderHost senderPort truncated datagramSize
  local ownerWorker foreignLane sendResult sendVoice deliverWorker expected parsedAttempt parsedOwner
  ud5_detector_control
  build_and_link UD5
  run_pinned_driver UD5
  parse_record "$REC" "record:udp|case=UD5|" "the UD5 record"
  require_no_failure "the UD5 record"
  for key in recv failureVoice sentPayloadHex sentPayloadLen payloadHex payloadLen srcHost srcPort \
    senderHost senderPort truncated datagramSize ownerWorker foreignLane sendResult sendVoice \
    attemptPayloadHex attemptPayloadLen deliverWorker; do
    require_field "$key" "the UD5 record" >/dev/null
  done
  bound_field recv recv "the UD5 record"
  bound_field failureVoice failureVoice "the UD5 record"
  bound_field payloadHex payloadHex "the UD5 record"
  bound_field payloadLen payloadLen "the UD5 record"
  bound_field sentHex sentPayloadHex "the UD5 record"
  bound_field sentLen sentPayloadLen "the UD5 record"
  bound_field attemptHex attemptPayloadHex "the UD5 record"
  bound_field attemptLen attemptPayloadLen "the UD5 record"
  bound_field srcHost srcHost "the UD5 record"
  bound_field srcPort srcPort "the UD5 record"
  bound_field senderHost senderHost "the UD5 record"
  bound_field senderPort senderPort "the UD5 record"
  bound_field truncated truncated "the UD5 record"
  bound_field datagramSize datagramSize "the UD5 record"
  bound_field ownerWorker ownerWorker "the UD5 record"
  bound_field foreignLane foreignLane "the UD5 record"
  bound_field sendResult sendResult "the UD5 record"
  bound_field sendVoice sendVoice "the UD5 record"
  bound_field deliverWorker deliverWorker "the UD5 record"
  [ "$recv" = some ] || then_failed "UD5 Then: the owner control receive was not some (recv=$recv)"
  field_is_none "$failureVoice" ||
    then_failed "UD5 Then: failureVoice=[$failureVoice], expected none"
  assert_hex_len "$sentHex" "$sentLen" "UD5 control sent payload"
  assert_hex_len "$payloadHex" "$payloadLen" "UD5 received payload"
  assert_hex_len "$attemptHex" "$attemptLen" "UD5 attempt payload"
  [ "$payloadLen" = "$sentLen" ] ||
    then_failed "UD5 Then: payloadLen=$payloadLen, expected the control byte count $sentLen"
  hex_equal_ok "$payloadHex" "$sentHex" ||
    then_failed "UD5 Then: the delivered payload is not the owner-lane control payload"
  if hex_equal_ok "$payloadHex" "$attemptHex"; then
    then_failed "UD5 Then: the refused off-owner attempt was delivered"
  fi
  field_is_false "$truncated" ||
    then_failed "UD5 Then: truncated=$truncated, expected false"
  is_decimal "$datagramSize" ||
    then_failed "UD5 Then: datagramSize=$datagramSize is not a decimal byte count"
  [ "$datagramSize" = "$payloadLen" ] ||
    then_failed "UD5 Then: datagramSize=$datagramSize, expected the payload byte count $payloadLen"
  [ "$srcHost" = "$senderHost" ] ||
    then_failed "UD5 Then: source host [$srcHost] is not the sender's bound host [$senderHost]"
  [ "$srcPort" = "$senderPort" ] ||
    then_failed "UD5 Then: source port [$srcPort] is not the sender's bound port [$senderPort]"
  [ "$senderHost" = "127.0.0.1" ] ||
    then_failed "UD5 Then: sender host [$senderHost] is not loopback 127.0.0.1"
  is_decimal "$senderPort" ||
    then_failed "UD5 Then: senderPort [$senderPort] is not a decimal port"
  is_decimal "$ownerWorker" ||
    then_failed "UD5 Then: ownerWorker=[$ownerWorker] is not a decimal worker index"
  is_decimal "$foreignLane" ||
    then_failed "UD5 Then: foreignLane=[$foreignLane] is not a decimal worker index"
  is_decimal "$deliverWorker" ||
    then_failed "UD5 Then: deliverWorker=[$deliverWorker] is not a decimal worker index"
  [ "$ownerWorker" = 0 ] ||
    then_failed "UD5 Then: ownerWorker=[$ownerWorker], expected the pinned owner worker 0"
  [ "$deliverWorker" = "$ownerWorker" ] ||
    then_failed "UD5 Then: owner control delivering worker [$deliverWorker] is not [$ownerWorker]"
  [ "$foreignLane" != "$ownerWorker" ] ||
    then_failed "UD5 Then: foreignLane=[$foreignLane] is not a different worker index from ownerWorker=[$ownerWorker]"
  [ "$sendResult" = error ] ||
    then_failed "UD5 Then: the off-owner send reported [$sendResult], not error"
  parse_lane_refusal_voice "Udp.PinnedClient.sendTo" "$sendVoice" "UD5 off-owner sendTo"
  parsedAttempt="$PARSED_ATTEMPT"
  parsedOwner="$PARSED_OWNER"
  [ "$parsedAttempt" = "$foreignLane" ] ||
    then_failed "UD5 Then: the refusal names attempt worker [$parsedAttempt], not [$foreignLane]"
  [ "$parsedOwner" = "$ownerWorker" ] ||
    then_failed "UD5 Then: the refusal names owner worker [$parsedOwner], not [$ownerWorker]"
  [ "$parsedAttempt" != "$parsedOwner" ] ||
    then_failed "UD5 Then: the refusal binds the same worker on both sides: [$sendVoice]"
  expected="Udp.PinnedClient.sendTo: the step is firing on worker ${foreignLane}, not the client's owner worker ${ownerWorker} (or it is on another executor); run the operation on the client's owner lane"
  [ "$sendVoice" = "$expected" ] ||
    then_failed "UD5 Then: the refusal text [$sendVoice] is not the exact sentence [$expected]"
  note "UD5|ok|ownerWorker=$ownerWorker|foreignLane=$foreignLane|send=$sendVoice"
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" "usage: nix develop -c bash tests/udp-contract.sh <UD1|UD2|UD3|UD4|UD5|PARSER>"
scenario="$1"
case "$scenario" in
UD1 | UD2 | UD3 | UD4 | UD5 | PARSER) : ;;
*)
  setup_error "unknown scenario '$scenario'" "known: UD1, UD2, UD3, UD4, UD5, PARSER"
  ;;
esac

case "$scenario" in
UD1) check_ud1 ;;
UD2) check_ud2 ;;
UD3) check_ud3 ;;
UD4) check_ud4 ;;
UD5) check_ud5 ;;
PARSER) parser_selftest ;;
esac

exit 0

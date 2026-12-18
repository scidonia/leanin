#!/usr/bin/env bash
# UDP datagram contract checks: see tests/udp-contract.md.
#
#   nix develop -c bash tests/udp-contract.sh UD1
#   nix develop -c bash tests/udp-contract.sh UD2
#   nix develop -c bash tests/udp-contract.sh UD3
#   nix develop -c bash tests/udp-contract.sh UD4
#   nix develop -c bash tests/udp-contract.sh UD5
#   nix develop -c bash tests/udp-contract.sh UD6
#   nix develop -c bash tests/udp-contract.sh UD7
#   nix develop -c bash tests/udp-contract.sh UD8
#   nix develop -c bash tests/udp-contract.sh UD9
#   nix develop -c bash tests/udp-contract.sh UD10
#   nix develop -c bash tests/udp-contract.sh UD11
#   nix develop -c bash tests/udp-contract.sh UD12
#   nix develop -c bash tests/udp-contract.sh UD13
#   nix develop -c bash tests/udp-contract.sh UD14
#   nix develop -c bash tests/udp-contract.sh UD15
#   nix develop -c bash tests/udp-contract.sh UD16
#   nix develop -c bash tests/udp-contract.sh UD17
#   nix develop -c bash tests/udp-contract.sh UD18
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

# --- controlled datagram client (UD6–UD10) ------------------------------------------------------

require_all_fields() { # <what> <key>...
  local what="$1" key
  shift
  for key in "$@"; do
    require_field "$key" "$what" >/dev/null
  done
}

net_ok_outcome() { # <outcome> <errorKind>
  [ "$1" = ok ] && [ "$2" = none ]
}

net_error_outcome() { # <kind> <outcome> <errorKind>
  [ "$2" = error ] && [ "$3" = "$1" ]
}

settlement_count_ok() { [ "$1" = 1 ]; }
pending_armed_ok() { [ "$1" = 1 ]; }
pending_zero_ok() { [ "$1" = 0 ]; }
waiter_armed_ok() { [ "$1" = 1 ]; }
waiter_cleared_ok() { [ "$1" = 0 ]; }

busy_voice_ok() { # <voice>
  [ "$1" = "Udp.Client: a receive is already in progress" ]
}

busy_refusal_ok() { # <result> <voice>
  [ "$1" = error ] && busy_voice_ok "$2"
}

ud6_detector_control() {
  if ! hex_len_ok "abcd" 2; then
    setup_error "UD6 detector control: hex_len_ok rejected a well-formed length"
  fi
  if hex_len_ok "abcd" 3 || hex_len_ok "abc" 2; then
    setup_error "UD6 detector control: hex_len_ok accepted a wrong or odd length"
  fi
  if ! hex_equal_ok "abcd" "abcd"; then
    setup_error "UD6 detector control: hex_equal_ok rejected equal payloads"
  fi
  if hex_equal_ok "abcd" "abce"; then
    setup_error "UD6 detector control: hex_equal_ok accepted a mismatched payload"
  fi
  if ! prefix_ok "abcdef01" "abcd"; then
    setup_error "UD6 detector control: prefix_ok rejected a true prefix"
  fi
  if prefix_ok "abcdef01" "abce"; then
    setup_error "UD6 detector control: prefix_ok accepted a non-prefix"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD6 detector control: field_is_false control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD6 detector control: field_is_true control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD6 detector control: field_is_none control failed"
  fi
  if ! is_decimal 0 || is_decimal "-1" || is_decimal "1x"; then
    setup_error "UD6 detector control: is_decimal control failed"
  fi
  if ! net_ok_outcome ok none; then
    setup_error "UD6 detector control: net_ok_outcome rejected the ok/none reading"
  fi
  if net_ok_outcome error none || net_ok_outcome ok closed; then
    setup_error "UD6 detector control: net_ok_outcome accepted an error or another kind"
  fi
  if ! settlement_count_ok 1; then
    setup_error "UD6 detector control: settlement_count_ok rejected a single settlement"
  fi
  if settlement_count_ok 0 || settlement_count_ok 2 || settlement_count_ok "1x"; then
    setup_error "UD6 detector control: settlement_count_ok accepted 0, 2 or a non-decimal count"
  fi
}

ud7_detector_control() {
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD7 detector control: net_ok_outcome control failed"
  fi
  if ! net_error_outcome deadline error deadline; then
    setup_error "UD7 detector control: net_error_outcome deadline rejected the exact deadline reading"
  fi
  if net_error_outcome deadline ok none || net_error_outcome deadline error cancelled; then
    setup_error "UD7 detector control: net_error_outcome deadline accepted ok or another kind"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD7 detector control: settlement_count_ok control failed"
  fi
  if ! pending_armed_ok 1 || pending_armed_ok 0 || pending_armed_ok 2; then
    setup_error "UD7 detector control: pending_armed_ok control failed"
  fi
  if ! pending_zero_ok 0 || pending_zero_ok 1; then
    setup_error "UD7 detector control: pending_zero_ok control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD7 detector control: field_is_true control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD7 detector control: field_is_false control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD7 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD7 detector control: hex_equal_ok control failed"
  fi
  if ! prefix_ok "abcdef01" "abcd" || prefix_ok "abcdef01" "abce"; then
    setup_error "UD7 detector control: prefix_ok control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD7 detector control: field_is_none control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD7 detector control: is_decimal control failed"
  fi
}

ud8_detector_control() {
  if ! net_error_outcome cancelled error cancelled; then
    setup_error "UD8 detector control: net_error_outcome cancelled rejected the exact cancelled reading"
  fi
  if net_error_outcome cancelled error deadline || net_error_outcome cancelled ok none; then
    setup_error "UD8 detector control: net_error_outcome cancelled accepted deadline or ok"
  fi
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD8 detector control: net_ok_outcome control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD8 detector control: settlement_count_ok control failed"
  fi
  if ! pending_armed_ok 1 || pending_armed_ok 0 || pending_armed_ok 2; then
    setup_error "UD8 detector control: pending_armed_ok control failed"
  fi
  if ! pending_zero_ok 0 || pending_zero_ok 1; then
    setup_error "UD8 detector control: pending_zero_ok control failed"
  fi
  if ! waiter_armed_ok 1 || waiter_armed_ok 0 || waiter_armed_ok 2; then
    setup_error "UD8 detector control: waiter_armed_ok control failed"
  fi
  if ! waiter_cleared_ok 0 || waiter_cleared_ok 1; then
    setup_error "UD8 detector control: waiter_cleared_ok control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD8 detector control: field_is_true control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD8 detector control: field_is_false control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD8 detector control: field_is_none control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD8 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD8 detector control: hex_equal_ok control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD8 detector control: is_decimal control failed"
  fi
}

ud9_detector_control() {
  if ! net_error_outcome closed error closed; then
    setup_error "UD9 detector control: net_error_outcome closed rejected the exact closed reading"
  fi
  if net_error_outcome closed error busy || net_error_outcome closed ok none; then
    setup_error "UD9 detector control: net_error_outcome closed accepted busy or ok"
  fi
  if ! closed_voice_parse recvFrom "Udp.Client: recvFrom: the socket is closed"; then
    setup_error "UD9 detector control: closed_voice_parse rejected the exact recvFrom sentence"
  fi
  if closed_voice_parse recvFrom "Udp.Client: sendTo: the socket is closed" ||
    closed_voice_parse recvFrom "Udp.Client: recvFrom: the socket is closed."; then
    setup_error "UD9 detector control: closed_voice_parse accepted another voice or a near-miss"
  fi
  if ! closed_refusal_ok recvFrom error "Udp.Client: recvFrom: the socket is closed"; then
    setup_error "UD9 detector control: closed_refusal_ok rejected the exact closed refusal"
  fi
  if closed_refusal_ok recvFrom ok "Udp.Client: recvFrom: the socket is closed" ||
    closed_refusal_ok recvFrom none "Udp.Client: recvFrom: the socket is closed"; then
    setup_error "UD9 detector control: closed_refusal_ok accepted a success or none result"
  fi
  if ! live_success_ok ok none || live_success_ok error "Udp.Client: recvFrom: the socket is closed"; then
    setup_error "UD9 detector control: live_success_ok control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD9 detector control: field_is_none control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD9 detector control: settlement_count_ok control failed"
  fi
  if ! pending_armed_ok 1 || pending_armed_ok 0 || pending_armed_ok 2; then
    setup_error "UD9 detector control: pending_armed_ok control failed"
  fi
  if ! pending_zero_ok 0 || pending_zero_ok 1; then
    setup_error "UD9 detector control: pending_zero_ok control failed"
  fi
  if ! waiter_armed_ok 1 || waiter_armed_ok 0 || waiter_armed_ok 2; then
    setup_error "UD9 detector control: waiter_armed_ok control failed"
  fi
  if ! waiter_cleared_ok 0 || waiter_cleared_ok 1; then
    setup_error "UD9 detector control: waiter_cleared_ok control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD9 detector control: field_is_true control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD9 detector control: field_is_false control failed"
  fi
}

ud10_detector_control() {
  if ! net_error_outcome busy error busy; then
    setup_error "UD10 detector control: net_error_outcome busy rejected the exact busy reading"
  fi
  if net_error_outcome busy error closed || net_error_outcome busy ok none; then
    setup_error "UD10 detector control: net_error_outcome busy accepted closed or ok"
  fi
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD10 detector control: net_ok_outcome control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD10 detector control: settlement_count_ok control failed"
  fi
  if ! busy_voice_ok "Udp.Client: a receive is already in progress"; then
    setup_error "UD10 detector control: busy_voice_ok rejected the exact busy sentence"
  fi
  if busy_voice_ok "Udp.Client: a receive is already in progress." ||
    busy_voice_ok "Udp.Client: recvFrom: the socket is closed"; then
    setup_error "UD10 detector control: busy_voice_ok accepted a near-miss or closed voice"
  fi
  if ! busy_refusal_ok error "Udp.Client: a receive is already in progress"; then
    setup_error "UD10 detector control: busy_refusal_ok rejected the exact refusal"
  fi
  if busy_refusal_ok ok "Udp.Client: a receive is already in progress" ||
    busy_refusal_ok some "Udp.Client: a receive is already in progress" ||
    busy_refusal_ok error "Udp.Client: recvFrom: the socket is closed"; then
    setup_error "UD10 detector control: busy_refusal_ok accepted ok, some or another voice"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD10 detector control: field_is_none control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD10 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD10 detector control: hex_equal_ok control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD10 detector control: is_decimal control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD10 detector control: field_is_false control failed"
  fi
}

# controlled_probe_absent <log> — the controlled-route probe failed only with unknown identifier/constant
# (or invalid-field) diagnostics naming RecvFromControls and Client.recvFromWith?, so the intended controlled
# public route does not exist at this revision. Any other diagnostic is a fixture or setup fault.
controlled_probe_absent() {
  local log="$1" count=0 line saw_controls=0 saw_recv=0
  while IFS= read -r line; do
    case "$line" in
    *"error:"* | *"error(lean."*)
      count=$((count + 1))
      case "$line" in
      *"RecvFromControls"*"nknown "*) saw_controls=1 ;;
      *"nknown "*"RecvFromControls"*) saw_controls=1 ;;
      *"invalid field"*"RecvFromControls"*) saw_controls=1 ;;
      *"recvFromWith?"*"nknown "*) saw_recv=1 ;;
      *"nknown "*"recvFromWith?"*) saw_recv=1 ;;
      *"invalid field"*"recvFromWith"*) saw_recv=1 ;;
      *) return 1 ;;
      esac
      ;;
    esac
  done <"$log"
  [ "$count" -ge 1 ] && [ "$saw_controls" -eq 1 ] && [ "$saw_recv" -eq 1 ]
}

legacy_route_probe() {
  local id="$1" log="$tmp/ctl-legacy-probe.log" rc
  cat >"$tmp/LegacyRouteProbe.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Udp

open LeanIn

private def probeRecvFrom (c : LeanIn.Net.Udp.Client) (maxSize : Nat) :
    LeanIn.Task.EAsync IO.Error (Option LeanIn.Net.Udp.RecvFrom) :=
  LeanIn.Net.Udp.Client.recvFrom c maxSize

private def probeRecvFields (d : LeanIn.Net.Udp.RecvFrom) : Nat × Bool :=
  (d.datagramSize, d.truncated)
LEAN
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/LegacyRouteProbe.c" \
    <"$tmp/LegacyRouteProbe.lean" >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the legacy datagram route probe compile" "$(tail -n 10 "$log")"
  [ "$rc" -eq 0 ] && return 0
  setup_error "the same-run legacy datagram route probe did not compile green; the compiler/detector control failed" \
    "$(tail -n 30 "$log")"
}

controlled_route_probe() {
  local id="$1" log="$tmp/ctl-controlled-probe.log" rc
  cat >"$tmp/ControlledRouteProbe.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Udp

open LeanIn

private def probeControls : LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := 64, deadline := none, stop := none }

private def probeRecvWith (c : LeanIn.Net.Udp.Client) (clock : LeanIn.Runtime.Clock) :
    LeanIn.Task.EAsync LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom :=
  LeanIn.Net.Udp.Client.recvFromWith? c clock probeControls
LEAN
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/ControlledRouteProbe.c" \
    <"$tmp/ControlledRouteProbe.lean" >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the controlled datagram route probe compile" "$(tail -n 10 "$log")"
  [ "$rc" -eq 0 ] && return 0
  if controlled_probe_absent "$log"; then
    printf 'udp-contract: the controlled public route (RecvFromControls / Client.recvFromWith?) is absent at this revision; no record was produced\n' >&2
    sed -n '1,24p' "$log" >&2
    exit 3
  fi
  setup_error "the controlled-route probe failed with diagnostics that are not the absent-route rejection" \
    "$(tail -n 30 "$log")"
}

controlled_driver_source() {
  local out="$1"
  cat >"$out" <<'LEAN'
import LeanIn
import LeanIn.Net.Udp

open LeanIn

namespace UdpControlledContract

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

private def netKind : LeanIn.Net.Error → String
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

private def captureNet {α : Type} (a : EA α) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def captureIO {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync IO.Error (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def awaitHandle {α : Type} (h : LeanIn.Task.Task (Except IO.Error α)) :
    LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.Async.await h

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

private def msOffset (ms : Nat) : Std.Time.Millisecond.Offset :=
  Std.Time.Millisecond.Offset.ofNat ms

private def controlsNo (maxSize : Nat) : LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := maxSize, deadline := none, stop := none }

private def controlsDeadline (maxSize : Nat) (ms : Nat) : LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := maxSize, deadline := some (msOffset ms), stop := none }

private def controlsDeadlineStop (maxSize : Nat) (ms : Nat) (stop : LeanIn.Task.Task Unit) :
    LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := maxSize, deadline := some (msOffset ms), stop := some stop }

private def controlsStop (maxSize : Nat) (stop : LeanIn.Task.Task Unit) :
    LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := maxSize, deadline := none, stop := some stop }

private def openPair : LeanIn.Task.EAsync IO.Error
    (LeanIn.Net.Udp.Client × LeanIn.Net.Udp.Client) := do
  let receiver ← LeanIn.Net.Udp.«open» (LeanIn.Runtime.loopback 0)
  let sender ← LeanIn.Net.Udp.«open» (LeanIn.Runtime.loopback 0)
  pure (receiver, sender)

private def closePair (receiver sender : LeanIn.Net.Udp.Client) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let _ ← captureIO (LeanIn.Net.Udp.Client.close receiver)
  let _ ← captureIO (LeanIn.Net.Udp.Client.close sender)
  pure ()

private def newStarted :
    LeanIn.Task.EAsync IO.Error (IO.Promise (Except IO.Error Unit)) :=
  liftIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))

private def armControlled (started : IO.Promise (Except IO.Error Unit)) (count : IO.Ref Nat)
    (receiver : LeanIn.Net.Udp.Client) (clock : LeanIn.Runtime.Clock)
    (controls : LeanIn.Net.Udp.RecvFromControls) :
    LeanIn.Task.EAsync IO.Error
      (LeanIn.Task.Task (Except IO.Error (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom))) := do
  LeanIn.Task.MonadAsync.spawn (do
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
    let r ← captureNet (LeanIn.Net.Udp.Client.recvFromWith? receiver clock controls)
    liftIO (count.modify (fun n => n + 1))
    pure r)

private def awaitArmed (hooks : LeanIn.Runtime.Hooks)
    (started : IO.Promise (Except IO.Error Unit)) : LeanIn.Task.EAsync IO.Error Unit := do
  let _ ← LeanIn.Runtime.Leaf.awaitPromiseE hooks started
  pure ()

private def armLegacy (started : IO.Promise (Except IO.Error Unit)) (count : IO.Ref Nat)
    (receiver : LeanIn.Net.Udp.Client) (maxSize : Nat) :
    LeanIn.Task.EAsync IO.Error
      (LeanIn.Task.Task (Except IO.Error (Except IO.Error (Option LeanIn.Net.Udp.RecvFrom)))) := do
  LeanIn.Task.MonadAsync.spawn (do
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
    let r ← captureIO (LeanIn.Net.Udp.Client.recvFrom receiver maxSize)
    liftIO (count.modify (fun n => n + 1))
    pure r)

private def directControlled (count : IO.Ref Nat) (receiver : LeanIn.Net.Udp.Client)
    (clock : LeanIn.Runtime.Clock) (controls : LeanIn.Net.Udp.RecvFromControls) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) := do
  let r ← captureNet (LeanIn.Net.Udp.Client.recvFromWith? receiver clock controls)
  liftIO (count.modify (fun n => n + 1))
  pure r

private def emitControlledBasic (fields : IO.Ref (List String)) (pfx : String)
    (res : Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) (count : Nat) : IO Unit := do
  match res with
  | .ok _ =>
      addField fields s!"{pfx}Outcome=ok"
      addField fields s!"{pfx}ErrorKind=none"
      addField fields s!"{pfx}Count={count}"
  | .error e =>
      addField fields s!"{pfx}Outcome=error"
      addField fields s!"{pfx}ErrorKind={netKind e}"
      addField fields s!"{pfx}Count={count}"

private def emitControlledData (fields : IO.Ref (List String)) (pfx : String)
    (sent : ByteArray) (senderAddr : Std.Net.SocketAddress)
    (res : Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) (count : Nat)
    (emitCount : Bool := true) : IO Unit := do
  match res with
  | .ok d =>
      addField fields s!"{pfx}Outcome=ok"
      addField fields s!"{pfx}ErrorKind=none"
      if emitCount then addField fields s!"{pfx}Count={count}" else pure ()
      addField fields s!"{pfx}SentPayloadHex={hexBytes sent}"
      addField fields s!"{pfx}SentPayloadLen={sent.size}"
      addField fields s!"{pfx}PayloadHex={hexBytes d.payload}"
      addField fields s!"{pfx}PayloadLen={d.payload.size}"
      addField fields s!"{pfx}SrcHost={addrHost d.source}"
      addField fields s!"{pfx}SrcPort={addrPort d.source}"
      addField fields s!"{pfx}SenderHost={addrHost senderAddr}"
      addField fields s!"{pfx}SenderPort={addrPort senderAddr}"
      addField fields s!"{pfx}DatagramSize={d.datagramSize}"
      addField fields s!"{pfx}Truncated={d.truncated}"
  | .error e =>
      addField fields s!"{pfx}Outcome=error"
      addField fields s!"{pfx}ErrorKind={netKind e}"
      if emitCount then addField fields s!"{pfx}Count={count}" else pure ()

private def emitControlledZero (fields : IO.Ref (List String)) (maxSize : Nat)
    (sent : ByteArray) (senderAddr : Std.Net.SocketAddress)
    (res : Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) (count : Nat) : IO Unit := do
  match res with
  | .ok d =>
      addField fields "zeroOutcome=ok"
      addField fields "zeroErrorKind=none"
      addField fields s!"zeroCount={count}"
      addField fields s!"zeroMaxSize={maxSize}"
      addField fields s!"zeroSentPayloadHex={hexBytes sent}"
      addField fields s!"zeroSentPayloadLen={sent.size}"
      addField fields s!"zeroPayloadEmpty={d.payload.isEmpty}"
      addField fields s!"zeroPayloadLen={d.payload.size}"
      addField fields s!"zeroSrcHost={addrHost d.source}"
      addField fields s!"zeroSrcPort={addrPort d.source}"
      addField fields s!"zeroSenderHost={addrHost senderAddr}"
      addField fields s!"zeroSenderPort={addrPort senderAddr}"
      addField fields s!"zeroDatagramSize={d.datagramSize}"
      addField fields s!"zeroTruncated={d.truncated}"
  | .error e =>
      addField fields "zeroOutcome=error"
      addField fields s!"zeroErrorKind={netKind e}"
      addField fields s!"zeroCount={count}"
      addField fields s!"zeroMaxSize={maxSize}"

private def emitControlledLegacy (fields : IO.Ref (List String)) (pfx : String)
    (sent : ByteArray) (senderAddr : Std.Net.SocketAddress)
    (res : Except IO.Error (Option LeanIn.Net.Udp.RecvFrom)) : IO Unit := do
  match res with
  | .error e =>
      addField fields s!"{pfx}Recv=error"
      addField fields s!"{pfx}FailureVoice={errorText e}"
  | .ok none =>
      addField fields s!"{pfx}Recv=none"
      addField fields s!"{pfx}FailureVoice=none"
  | .ok (some d) =>
      addField fields s!"{pfx}Recv=some"
      addField fields s!"{pfx}FailureVoice=none"
      addField fields s!"{pfx}SentPayloadHex={hexBytes sent}"
      addField fields s!"{pfx}SentPayloadLen={sent.size}"
      addField fields s!"{pfx}PayloadHex={hexBytes d.payload}"
      addField fields s!"{pfx}PayloadLen={d.payload.size}"
      addField fields s!"{pfx}SrcHost={addrHost d.source}"
      addField fields s!"{pfx}SrcPort={addrPort d.source}"
      addField fields s!"{pfx}SenderHost={addrHost senderAddr}"
      addField fields s!"{pfx}SenderPort={addrPort senderAddr}"
      addField fields s!"{pfx}DatagramSize={d.datagramSize}"
      addField fields s!"{pfx}Truncated={d.truncated}"

private def ud6Program (clock : LeanIn.Runtime.Clock)
    (hooks : LeanIn.Runtime.Hooks) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let (receiver, sender) ← openPair
  let rAddr ← liftIO (LeanIn.Net.Udp.Client.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.Client.localAddr sender)
  let pExact : ByteArray := "udp6-exact-payload".toUTF8
  let started1 ← newStarted
  let count1 ← liftIO (IO.mkRef (0 : Nat))
  let h1 ← armControlled started1 count1 receiver clock (controlsNo 64)
  awaitArmed hooks started1
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pExact rAddr
  let res1 ← awaitHandle h1
  let c1 ← liftIO (count1.get)
  liftIO (emitControlledData fields "exact" pExact sAddr res1 c1)
  let pSlice : ByteArray := "0123456789abcdefghijklmnopqrstuvwxyz0123".toUTF8
  let started2 ← newStarted
  let count2 ← liftIO (IO.mkRef (0 : Nat))
  let h2 ← armControlled started2 count2 receiver clock (controlsNo 8)
  awaitArmed hooks started2
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pSlice rAddr
  let res2 ← awaitHandle h2
  let c2 ← liftIO (count2.get)
  liftIO (emitControlledData fields "slice" pSlice sAddr res2 c2)
  liftIO (addField fields "sliceMaxSize=8")
  let pZero : ByteArray := "udp6-zero-cap-payload".toUTF8
  let started0 ← newStarted
  let count0 ← liftIO (IO.mkRef (0 : Nat))
  let h0 ← armControlled started0 count0 receiver clock (controlsNo 0)
  awaitArmed hooks started0
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pZero rAddr
  let res0 ← awaitHandle h0
  let c0 ← liftIO (count0.get)
  liftIO (emitControlledZero fields 0 pZero sAddr res0 c0)
  let pMonadic : ByteArray := "udp6-monadic-await-payload".toUTF8
  let started4 ← newStarted
  let count4 ← liftIO (IO.mkRef (0 : Nat))
  let h4 ← armControlled started4 count4 receiver clock (controlsNo 64)
  awaitArmed hooks started4
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pMonadic rAddr
  let res4 ← awaitHandle h4
  let c4 ← liftIO (count4.get)
  liftIO (emitControlledData fields "monadic" pMonadic sAddr res4 c4)
  closePair receiver sender

private def ud7Program (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (hooks : LeanIn.Runtime.Hooks) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let (receiver, sender) ← openPair
  let rAddr ← liftIO (LeanIn.Net.Udp.Client.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.Client.localAddr sender)
  let started1 ← newStarted
  let count1 ← liftIO (IO.mkRef (0 : Nat))
  let h1 ← armControlled started1 count1 receiver clock (controlsDeadline 64 1000)
  awaitArmed hooks started1
  let pendArmed ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"expiryPendArmed={pendArmed}")
  let advanced ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO (addField fields s!"expiryAdvance={advanced}")
  let res1 ← awaitHandle h1
  let c1 ← liftIO (count1.get)
  liftIO (emitControlledBasic fields "expiry" res1 c1)
  let pendAfter ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"expiryPendAfter={pendAfter}")
  let started2 ← newStarted
  let count2 ← liftIO (IO.mkRef (0 : Nat))
  let h2 ← armControlled started2 count2 receiver clock (controlsNo 64)
  awaitArmed hooks started2
  let pendArmed2 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"afterDeadlinePendWhileArmed={pendArmed2}")
  let pAfter : ByteArray := "udp7-after-deadline".toUTF8
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pAfter rAddr
  let res2 ← awaitHandle h2
  let c2 ← liftIO (count2.get)
  liftIO (emitControlledData fields "afterDeadline" pAfter sAddr res2 c2 false)
  let pendAfter2 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"afterDeadlinePendAfter={pendAfter2}")
  let c1Final ← liftIO (count1.get)
  liftIO (addField fields s!"expiryCountFinal={c1Final}")
  let started3 ← newStarted
  let count3 ← liftIO (IO.mkRef (0 : Nat))
  let h3 ← armControlled started3 count3 receiver clock (controlsDeadline 64 1000)
  awaitArmed hooks started3
  let pendArmed3 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"earlyPendArmed={pendArmed3}")
  let pEarly : ByteArray := "udp7-early-win".toUTF8
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pEarly rAddr
  let res3 ← awaitHandle h3
  let c3 ← liftIO (count3.get)
  liftIO (emitControlledData fields "early" pEarly sAddr res3 c3)
  let pendAfter3 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"earlyPendAfter={pendAfter3}")
  let advAfter ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO (addField fields s!"earlyAdvanceAfterWin={advAfter}")
  closePair receiver sender

private def ud8Program (e : LeanIn.Runtime.Executor 256) (hc : LeanIn.Runtime.HarnessClock)
    (clock : LeanIn.Runtime.Clock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let push := LeanIn.Runtime.sharedPush e
  let (receiver, sender) ← openPair
  let rAddr ← liftIO (LeanIn.Net.Udp.Client.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.Client.localAddr sender)
  let cell1 ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token1 ← liftIO LeanIn.Task.Cancel.new
  let stop1 := LeanIn.Task.Task.mk cell1 token1
  let started1 ← newStarted
  let count1 ← liftIO (IO.mkRef (0 : Nat))
  let h1 ← armControlled started1 count1 receiver clock (controlsDeadlineStop 64 1000 stop1)
  awaitArmed hooks started1
  let pendArmed ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterArmed ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  liftIO (addField fields s!"tokPendArmed={pendArmed}")
  liftIO (addField fields s!"tokWaiterArmed={waiterArmed}")
  liftIO (LeanIn.Task.Task.cancel stop1 push ())
  let tokenSet ← monadLift (LeanIn.Task.Cancel.isSet stop1.token)
  liftIO (addField fields s!"tokTokenSetAfter={tokenSet}")
  let res1 ← awaitHandle h1
  let c1 ← liftIO (count1.get)
  liftIO (emitControlledBasic fields "tok" res1 c1)
  let pendAfter ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterAfter ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  liftIO (addField fields s!"tokPendAfter={pendAfter}")
  liftIO (addField fields s!"tokWaiterAfter={waiterAfter}")
  let advStop ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO (addField fields s!"tokAdvanceAfterStop={advStop}")
  let startedN ← newStarted
  let countN ← liftIO (IO.mkRef (0 : Nat))
  let hN ← armControlled startedN countN receiver clock (controlsNo 64)
  awaitArmed hooks startedN
  let pendN ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"tokNextPendWhileArmed={pendN}")
  let pNext : ByteArray := "udp8-token-next".toUTF8
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pNext rAddr
  let resN ← awaitHandle hN
  let cN ← liftIO (countN.get)
  liftIO (emitControlledData fields "tokNext" pNext sAddr resN cN false)
  let pLegacy : ByteArray := "udp8-token-legacy".toUTF8
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pLegacy rAddr
  let legacyRes ← captureIO (LeanIn.Net.Udp.Client.recvFrom receiver 64)
  liftIO (emitControlledLegacy fields "tokLegacy" pLegacy sAddr legacyRes)
  let c1Final ← liftIO (count1.get)
  liftIO (addField fields s!"tokCountFinal={c1Final}")
  closePair receiver sender
  let (receiver2, sender2) ← openPair
  let rAddr2 ← liftIO (LeanIn.Net.Udp.Client.localAddr receiver2)
  let sAddr2 ← liftIO (LeanIn.Net.Udp.Client.localAddr sender2)
  let cell2 ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token2 ← liftIO LeanIn.Task.Cancel.new
  let stop2 := LeanIn.Task.Task.mk cell2 token2
  let started2 ← newStarted
  let count2 ← liftIO (IO.mkRef (0 : Nat))
  let h2 ← armControlled started2 count2 receiver2 clock (controlsStop 64 stop2)
  awaitArmed hooks started2
  let pend2 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiter2 ← liftIO (LeanIn.Task.Join.waiterCount stop2.cell)
  liftIO (addField fields s!"cellPendArmed={pend2}")
  liftIO (addField fields s!"cellWaiterArmed={waiter2}")
  liftIO (LeanIn.Task.Join.resolveFirst stop2.cell push ())
  let tokenSet2 ← monadLift (LeanIn.Task.Cancel.isSet stop2.token)
  liftIO (addField fields s!"cellTokenSetAfter={tokenSet2}")
  let res2 ← awaitHandle h2
  let c2 ← liftIO (count2.get)
  liftIO (emitControlledBasic fields "cell" res2 c2)
  let pendAfter2 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterAfter2 ← liftIO (LeanIn.Task.Join.waiterCount stop2.cell)
  liftIO (addField fields s!"cellPendAfter={pendAfter2}")
  liftIO (addField fields s!"cellWaiterAfter={waiterAfter2}")
  let pCell : ByteArray := "udp8-cell-legacy".toUTF8
  let _ ← LeanIn.Net.Udp.Client.sendTo sender2 pCell rAddr2
  let legacyRes2 ← captureIO (LeanIn.Net.Udp.Client.recvFrom receiver2 64)
  liftIO (emitControlledLegacy fields "cellLegacy" pCell sAddr2 legacyRes2)
  let c2Final ← liftIO (count2.get)
  liftIO (addField fields s!"cellCountFinal={c2Final}")
  closePair receiver2 sender2

private def ud9Program (e : LeanIn.Runtime.Executor 256) (hc : LeanIn.Runtime.HarnessClock)
    (clock : LeanIn.Runtime.Clock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let push := LeanIn.Runtime.sharedPush e
  let (receiver, sender) ← openPair
  let cell1 ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token1 ← liftIO LeanIn.Task.Cancel.new
  let stop1 := LeanIn.Task.Task.mk cell1 token1
  let started1 ← newStarted
  let count1 ← liftIO (IO.mkRef (0 : Nat))
  let h1 ← armControlled started1 count1 receiver clock (controlsDeadlineStop 64 1000 stop1)
  awaitArmed hooks started1
  let pend1 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiter1 ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  liftIO (addField fields s!"parkedPendArmed={pend1}")
  liftIO (addField fields s!"parkedWaiterArmed={waiter1}")
  let closeRes ← captureIO (LeanIn.Net.Udp.Client.close receiver)
  match closeRes with
  | .ok () =>
      liftIO (addField fields "closeResult=ok")
      liftIO (addField fields "closeVoice=none")
  | .error err =>
      liftIO (addField fields "closeResult=error")
      liftIO (addField fields s!"closeVoice={errorText err}")
  let res1 ← awaitHandle h1
  let c1 ← liftIO (count1.get)
  liftIO (emitControlledBasic fields "parked" res1 c1)
  let pendAfter1 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterAfter1 ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  liftIO (addField fields s!"parkedPendAfter={pendAfter1}")
  liftIO (addField fields s!"parkedWaiterAfter={waiterAfter1}")
  let advAfter ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO (addField fields s!"parkedAdvanceAfter={advAfter}")
  liftIO (LeanIn.Task.Task.cancel stop1 push ())
  let _ ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  let c1Late ← liftIO (count1.get)
  let pendAfterLate ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterAfterLate ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  liftIO (addField fields s!"parkedCountAfterLate={c1Late}")
  liftIO (addField fields s!"parkedPendAfterLate={pendAfterLate}")
  liftIO (addField fields s!"parkedWaiterAfterLate={waiterAfterLate}")
  let cell2 ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token2 ← liftIO LeanIn.Task.Cancel.new
  let stop2 := LeanIn.Task.Task.mk cell2 token2
  let count2 ← liftIO (IO.mkRef (0 : Nat))
  let res2 ← directControlled count2 receiver clock (controlsDeadlineStop 64 1000 stop2)
  let c2 ← liftIO (count2.get)
  liftIO (emitControlledBasic fields "closedControlled" res2 c2)
  let pend2 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiter2 ← liftIO (LeanIn.Task.Join.waiterCount stop2.cell)
  liftIO (addField fields s!"closedControlledPendAfter={pend2}")
  liftIO (addField fields s!"closedControlledWaiterAfter={waiter2}")
  let closedLegacy ← captureIO (LeanIn.Net.Udp.Client.recvFrom receiver 64)
  match closedLegacy with
  | .ok _ =>
      liftIO (addField fields "closedLegacyResult=ok")
      liftIO (addField fields "closedLegacyVoice=none")
  | .error err =>
      liftIO (addField fields "closedLegacyResult=error")
      liftIO (addField fields s!"closedLegacyVoice={errorText err}")
  closePair receiver sender
  let (receiver2, sender2) ← openPair
  let started2 ← newStarted
  let legacyCount ← liftIO (IO.mkRef (0 : Nat))
  let hLegacy ← armLegacy started2 legacyCount receiver2 64
  awaitArmed hooks started2
  let closeRes2 ← captureIO (LeanIn.Net.Udp.Client.close receiver2)
  match closeRes2 with
  | .ok () =>
      liftIO (addField fields "legacyCloseResult=ok")
      liftIO (addField fields "legacyCloseVoice=none")
  | .error err =>
      liftIO (addField fields "legacyCloseResult=error")
      liftIO (addField fields s!"legacyCloseVoice={errorText err}")
  let legacyRes2 ← awaitHandle hLegacy
  let lc2 ← liftIO (legacyCount.get)
  match legacyRes2 with
  | .ok none =>
      liftIO (addField fields "legacyCloseRecv=none")
      liftIO (addField fields "legacyCloseFailureVoice=none")
  | .ok (some _) =>
      liftIO (addField fields "legacyCloseRecv=some")
      liftIO (addField fields "legacyCloseFailureVoice=none")
  | .error err =>
      liftIO (addField fields "legacyCloseRecv=error")
      liftIO (addField fields s!"legacyCloseFailureVoice={errorText err}")
  liftIO (addField fields s!"legacyCloseCount={lc2}")
  closePair receiver2 sender2

private def ud10Program (clock : LeanIn.Runtime.Clock)
    (hooks : LeanIn.Runtime.Hooks) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let (receiver, sender) ← openPair
  let rAddr ← liftIO (LeanIn.Net.Udp.Client.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.Client.localAddr sender)
  let started1 ← newStarted
  let count1 ← liftIO (IO.mkRef (0 : Nat))
  let h1 ← armControlled started1 count1 receiver clock (controlsNo 64)
  awaitArmed hooks started1
  let countB ← liftIO (IO.mkRef (0 : Nat))
  let resB ← directControlled countB receiver clock (controlsNo 64)
  let cB ← liftIO (countB.get)
  liftIO (emitControlledBasic fields "secondControlled" resB cB)
  let legacyBusy ← captureIO (LeanIn.Net.Udp.Client.recvFrom receiver 64)
  match legacyBusy with
  | .ok _ =>
      liftIO (addField fields "legacyWhileControlledResult=ok")
      liftIO (addField fields "legacyWhileControlledVoice=none")
  | .error err =>
      liftIO (addField fields "legacyWhileControlledResult=error")
      liftIO (addField fields s!"legacyWhileControlledVoice={errorText err}")
  let pFirst : ByteArray := "udp10-controlled-first".toUTF8
  let _ ← LeanIn.Net.Udp.Client.sendTo sender pFirst rAddr
  let res1 ← awaitHandle h1
  let c1 ← liftIO (count1.get)
  liftIO (emitControlledData fields "first" pFirst sAddr res1 c1)
  closePair receiver sender
  let (receiver2, sender2) ← openPair
  let rAddr2 ← liftIO (LeanIn.Net.Udp.Client.localAddr receiver2)
  let sAddr2 ← liftIO (LeanIn.Net.Udp.Client.localAddr sender2)
  let started2 ← newStarted
  let legacyCount ← liftIO (IO.mkRef (0 : Nat))
  let hLegacy ← armLegacy started2 legacyCount receiver2 64
  awaitArmed hooks started2
  let countC ← liftIO (IO.mkRef (0 : Nat))
  let resC ← directControlled countC receiver2 clock (controlsNo 64)
  let cC ← liftIO (countC.get)
  liftIO (emitControlledBasic fields "controlledWhileLegacy" resC cC)
  let pLegacy : ByteArray := "udp10-legacy-first".toUTF8
  let _ ← LeanIn.Net.Udp.Client.sendTo sender2 pLegacy rAddr2
  let legacyRes ← awaitHandle hLegacy
  let lc ← liftIO (legacyCount.get)
  liftIO (emitControlledLegacy fields "legacy" pLegacy sAddr2 legacyRes)
  liftIO (addField fields s!"legacyCount={lc}")
  closePair receiver2 sender2

private def dispatch (id : String) (e : LeanIn.Runtime.Executor 256)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  match id with
  | "UD6" => ud6Program clock hooks fields
  | "UD7" => ud7Program hc clock hooks fields
  | "UD8" => ud8Program e hc clock hooks fields
  | "UD9" => ud9Program e hc clock hooks fields
  | "UD10" => ud10Program clock hooks fields
  | _ => pure ()

end UdpControlledContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "UD6" | "UD7" | "UD8" | "UD9" | "UD10" =>
          let fields ← IO.mkRef ([] : List String)
          let mut failure : String := "none"
          try
            let hc ← LeanIn.Runtime.HarnessClock.new
            let hooks ← LeanIn.Runtime.Hooks.new
            let e : LeanIn.Runtime.Executor 256 ←
              LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let res ← LeanIn.Runtime.runFresh e
              (UdpControlledContract.dispatch id e hc hooks fields)
            match res with
            | .ok () => pure ()
            | .error err => failure := UdpControlledContract.errorText err
          catch err =>
            failure := UdpControlledContract.errorText err
          let fs ← fields.get
          let sep := if fs.isEmpty then "" else "|"
          UdpControlledContract.say
            s!"record:udp|case={id}|failureVoice={failure}{sep}{String.intercalate "|" fs}"
          return 0
      | _ =>
          IO.eprintln "usage: udpControlledContract <UD6|UD7|UD8|UD9|UD10>"
          return 2
  | _ =>
      IO.eprintln "usage: udpControlledContract <UD6|UD7|UD8|UD9|UD10>"
      return 2
LEAN
}

build_controlled_driver() {
  local id="$1"
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local found=0 obj
  bounded_build lake build tcpClient >"$tmp/ctl-build.log" 2>&1 ||
    setup_error "the tcpClient target did not build" "$(tail -n 20 "$tmp/ctl-build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/ctl-dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/ctl-dynlib.log")"
  bounded_build lake build LeanIn.Net.Udp >"$tmp/ctl-udp-build.log" 2>&1 ||
    setup_error "the LeanIn.Net.Udp module did not build" "$(tail -n 20 "$tmp/ctl-udp-build.log")"
  legacy_route_probe "$id"
  controlled_route_probe "$id"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/ctl-link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  bounded_build lake build LeanIn.Net.Udp:o tcpClient >"$tmp/ctl-objects.log" 2>&1 ||
    setup_error "the LeanIn.Net.Udp link object did not build" "$(tail -n 20 "$tmp/ctl-objects.log")"
  local -a link_extra=()
  for obj in "$repo_root"/.lake/build/ir/LeanIn/Net/Udp*.c.o.export; do
    [ -e "$obj" ] || continue
    found=1
    link_extra+=("$obj")
  done
  [ "$found" -eq 1 ] ||
    setup_error "the UDP module built no link object" \
      "expected $repo_root/.lake/build/ir/LeanIn/Net/Udp.c.o.export"
  controlled_driver_source "$tmp/UdpControlledDriver.lean"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/UdpControlledDriver.c" \
    <"$tmp/UdpControlledDriver.lean" >"$tmp/ctl-driver-lean.log" 2>&1
  local rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the controlled driver compile" "$(tail -n 10 "$tmp/ctl-driver-lean.log")"
  if [ "$rc" -ne 0 ]; then
    sed -n '1,60p' "$tmp/ctl-driver-lean.log" >&2
    then_failed "the controlled driver did not elaborate against the public route the probe accepted"
  fi
  [ -s "$tmp/UdpControlledDriver.c" ] || setup_error "the driver produced no C output" "$tmp/UdpControlledDriver.c is empty"
  bounded_build lake env leanc -o "$tmp/udpControlledDriver" "$tmp/UdpControlledDriver.c" "${link_extra[@]}" \
    "@$tmp/ctl-link.rsp" >"$tmp/ctl-driver-link.log" 2>&1 ||
    setup_error "the controlled driver did not link" "$(tail -n 20 "$tmp/ctl-driver-link.log")"
  [ -x "$tmp/udpControlledDriver" ] ||
    setup_error "the controlled driver was not produced" "expected $tmp/udpControlledDriver to be executable"
}

run_controlled_driver() {
  local id="$1" out rc=0 errfile
  errfile="$tmp/${id}.err"
  out="$(bounded "$tmp/udpControlledDriver" "$id" 2>"$errfile")" || rc=$?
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

check_ud6() {
  local failureVoice
  local exactOutcome exactErrorKind exactCount exactSentHex exactSentLen exactPayloadHex exactPayloadLen
  local exactSrcHost exactSrcPort exactSenderHost exactSenderPort exactDatagramSize exactTruncated
  local sliceMaxSize sliceOutcome sliceErrorKind sliceCount sliceSentHex sliceSentLen slicePayloadHex slicePayloadLen
  local sliceSrcHost sliceSrcPort sliceSenderHost sliceSenderPort sliceDatagramSize sliceTruncated
  local zeroMaxSize zeroOutcome zeroErrorKind zeroCount zeroSentHex zeroSentLen zeroPayloadEmpty zeroPayloadLen
  local zeroSrcHost zeroSrcPort zeroSenderHost zeroSenderPort zeroDatagramSize zeroTruncated
  local monadicOutcome monadicErrorKind monadicCount monadicSentHex monadicSentLen monadicPayloadHex monadicPayloadLen
  local monadicSrcHost monadicSrcPort monadicSenderHost monadicSenderPort monadicDatagramSize monadicTruncated
  local value
  ud6_detector_control
  build_controlled_driver UD6
  run_controlled_driver UD6
  parse_record "$REC" "record:udp|case=UD6|" "the UD6 record"
  require_all_fields "the UD6 record" failureVoice \
    exactOutcome exactErrorKind exactCount exactSentPayloadHex exactSentPayloadLen exactPayloadHex exactPayloadLen \
    exactSrcHost exactSrcPort exactSenderHost exactSenderPort exactDatagramSize exactTruncated \
    sliceMaxSize sliceOutcome sliceErrorKind sliceCount sliceSentPayloadHex sliceSentPayloadLen slicePayloadHex \
    slicePayloadLen sliceSrcHost sliceSrcPort sliceSenderHost sliceSenderPort sliceDatagramSize sliceTruncated \
    zeroMaxSize zeroOutcome zeroErrorKind zeroCount zeroSentPayloadHex zeroSentPayloadLen zeroPayloadEmpty \
    zeroPayloadLen zeroSrcHost zeroSrcPort zeroSenderHost zeroSenderPort zeroDatagramSize zeroTruncated \
    monadicOutcome monadicErrorKind monadicCount monadicSentPayloadHex monadicSentPayloadLen monadicPayloadHex \
    monadicPayloadLen monadicSrcHost monadicSrcPort monadicSenderHost monadicSenderPort monadicDatagramSize \
    monadicTruncated
  bound_field failureVoice failureVoice "the UD6 record"
  field_is_none "$failureVoice" || then_failed "UD6 Then: failureVoice=[$failureVoice], expected none"
  bound_field exactOutcome exactOutcome "the UD6 record"
  bound_field exactErrorKind exactErrorKind "the UD6 record"
  bound_field exactCount exactCount "the UD6 record"
  bound_field exactSentHex exactSentPayloadHex "the UD6 record"
  bound_field exactSentLen exactSentPayloadLen "the UD6 record"
  bound_field exactPayloadHex exactPayloadHex "the UD6 record"
  bound_field exactPayloadLen exactPayloadLen "the UD6 record"
  bound_field exactSrcHost exactSrcHost "the UD6 record"
  bound_field exactSrcPort exactSrcPort "the UD6 record"
  bound_field exactSenderHost exactSenderHost "the UD6 record"
  bound_field exactSenderPort exactSenderPort "the UD6 record"
  bound_field exactDatagramSize exactDatagramSize "the UD6 record"
  bound_field exactTruncated exactTruncated "the UD6 record"
  net_ok_outcome "$exactOutcome" "$exactErrorKind" ||
    then_failed "UD6 Then: exact controlled receive was not ok/none (outcome=$exactOutcome errorKind=$exactErrorKind)"
  settlement_count_ok "$exactCount" ||
    then_failed "UD6 Then: exactCount=[$exactCount], expected a single settlement (1)"
  assert_hex_len "$exactSentHex" "$exactSentLen" "UD6 exact sent payload"
  assert_hex_len "$exactPayloadHex" "$exactPayloadLen" "UD6 exact received payload"
  hex_equal_ok "$exactPayloadHex" "$exactSentHex" ||
    then_failed "UD6 Then: exactPayloadHex does not equal exactSentPayloadHex"
  [ "$exactPayloadLen" = "$exactSentLen" ] ||
    then_failed "UD6 Then: exactPayloadLen=$exactPayloadLen, expected the sender's byte count $exactSentLen"
  field_is_false "$exactTruncated" || then_failed "UD6 Then: exactTruncated=$exactTruncated, expected false"
  is_decimal "$exactDatagramSize" || then_failed "UD6 Then: exactDatagramSize=$exactDatagramSize is not decimal"
  [ "$exactDatagramSize" = "$exactPayloadLen" ] ||
    then_failed "UD6 Then: exactDatagramSize=$exactDatagramSize, expected the payload byte count $exactPayloadLen"
  [ "$exactSrcHost" = "$exactSenderHost" ] ||
    then_failed "UD6 Then: exact source host [$exactSrcHost] is not the sender's bound host [$exactSenderHost]"
  [ "$exactSrcPort" = "$exactSenderPort" ] ||
    then_failed "UD6 Then: exact source port [$exactSrcPort] is not the sender's bound port [$exactSenderPort]"
  [ "$exactSenderHost" = "127.0.0.1" ] || then_failed "UD6 Then: exactSenderHost=[$exactSenderHost], expected 127.0.0.1"
  is_decimal "$exactSenderPort" || then_failed "UD6 Then: exactSenderPort=[$exactSenderPort] is not a decimal port"
  bound_field sliceMaxSize sliceMaxSize "the UD6 record"
  bound_field sliceOutcome sliceOutcome "the UD6 record"
  bound_field sliceErrorKind sliceErrorKind "the UD6 record"
  bound_field sliceCount sliceCount "the UD6 record"
  bound_field sliceSentHex sliceSentPayloadHex "the UD6 record"
  bound_field sliceSentLen sliceSentPayloadLen "the UD6 record"
  bound_field slicePayloadHex slicePayloadHex "the UD6 record"
  bound_field slicePayloadLen slicePayloadLen "the UD6 record"
  bound_field sliceSrcHost sliceSrcHost "the UD6 record"
  bound_field sliceSrcPort sliceSrcPort "the UD6 record"
  bound_field sliceSenderHost sliceSenderHost "the UD6 record"
  bound_field sliceSenderPort sliceSenderPort "the UD6 record"
  bound_field sliceDatagramSize sliceDatagramSize "the UD6 record"
  bound_field sliceTruncated sliceTruncated "the UD6 record"
  net_ok_outcome "$sliceOutcome" "$sliceErrorKind" ||
    then_failed "UD6 Then: slice controlled receive was not ok/none (outcome=$sliceOutcome errorKind=$sliceErrorKind)"
  settlement_count_ok "$sliceCount" ||
    then_failed "UD6 Then: sliceCount=[$sliceCount], expected a single settlement (1)"
  for value in sliceMaxSize sliceSentLen slicePayloadLen sliceDatagramSize; do
    is_decimal "${!value}" || then_failed "UD6 Then: $value=${!value} is not a decimal byte count"
  done
  assert_hex_len "$sliceSentHex" "$sliceSentLen" "UD6 slice sent payload"
  assert_hex_len "$slicePayloadHex" "$slicePayloadLen" "UD6 slice received payload"
  [ "$sliceSentLen" -gt "$sliceMaxSize" ] ||
    then_failed "UD6 Then: sliceSentPayloadLen=$sliceSentLen is not larger than sliceMaxSize=$sliceMaxSize"
  [ "$slicePayloadLen" = "$sliceMaxSize" ] ||
    then_failed "UD6 Then: slicePayloadLen=$slicePayloadLen, expected exactly sliceMaxSize=$sliceMaxSize"
  prefix_ok "$sliceSentHex" "$slicePayloadHex" ||
    then_failed "UD6 Then: slicePayloadHex is not the first sliceMaxSize bytes of sliceSentPayloadHex"
  field_is_true "$sliceTruncated" || then_failed "UD6 Then: sliceTruncated=$sliceTruncated, expected true"
  [ "$sliceDatagramSize" = "$sliceSentLen" ] ||
    then_failed "UD6 Then: sliceDatagramSize=$sliceDatagramSize, expected the sender's actual size $sliceSentLen"
  [ "$sliceDatagramSize" -gt "$sliceMaxSize" ] ||
    then_failed "UD6 Then: sliceDatagramSize=$sliceDatagramSize is not larger than sliceMaxSize=$sliceMaxSize"
  [ "$sliceDatagramSize" != "$sliceMaxSize" ] ||
    then_failed "UD6 Then: sliceDatagramSize=$sliceDatagramSize equals sliceMaxSize=$sliceMaxSize"
  [ "$sliceSrcHost" = "$sliceSenderHost" ] ||
    then_failed "UD6 Then: slice source host [$sliceSrcHost] is not the sender's bound host [$sliceSenderHost]"
  [ "$sliceSrcPort" = "$sliceSenderPort" ] ||
    then_failed "UD6 Then: slice source port [$sliceSrcPort] is not the sender's bound port [$sliceSenderPort]"
  [ "$sliceSenderHost" = "127.0.0.1" ] || then_failed "UD6 Then: sliceSenderHost=[$sliceSenderHost], expected 127.0.0.1"
  is_decimal "$sliceSenderPort" || then_failed "UD6 Then: sliceSenderPort=[$sliceSenderPort] is not a decimal port"
  bound_field zeroMaxSize zeroMaxSize "the UD6 record"
  bound_field zeroOutcome zeroOutcome "the UD6 record"
  bound_field zeroErrorKind zeroErrorKind "the UD6 record"
  bound_field zeroCount zeroCount "the UD6 record"
  bound_field zeroSentHex zeroSentPayloadHex "the UD6 record"
  bound_field zeroSentLen zeroSentPayloadLen "the UD6 record"
  bound_field zeroPayloadEmpty zeroPayloadEmpty "the UD6 record"
  bound_field zeroPayloadLen zeroPayloadLen "the UD6 record"
  bound_field zeroSrcHost zeroSrcHost "the UD6 record"
  bound_field zeroSrcPort zeroSrcPort "the UD6 record"
  bound_field zeroSenderHost zeroSenderHost "the UD6 record"
  bound_field zeroSenderPort zeroSenderPort "the UD6 record"
  bound_field zeroDatagramSize zeroDatagramSize "the UD6 record"
  bound_field zeroTruncated zeroTruncated "the UD6 record"
  net_ok_outcome "$zeroOutcome" "$zeroErrorKind" ||
    then_failed "UD6 Then: zero-cap controlled receive was not ok/none (outcome=$zeroOutcome errorKind=$zeroErrorKind)"
  settlement_count_ok "$zeroCount" ||
    then_failed "UD6 Then: zeroCount=[$zeroCount], expected a single settlement (1)"
  is_decimal "$zeroMaxSize" && [ "$zeroMaxSize" = 0 ] ||
    then_failed "UD6 Then: zeroMaxSize=[$zeroMaxSize], expected 0"
  field_is_true "$zeroPayloadEmpty" || then_failed "UD6 Then: zeroPayloadEmpty=$zeroPayloadEmpty, expected true"
  for value in zeroSentLen zeroPayloadLen zeroDatagramSize; do
    is_decimal "${!value}" || then_failed "UD6 Then: $value=${!value} is not a decimal byte count"
  done
  assert_hex_len "$zeroSentHex" "$zeroSentLen" "UD6 zero-cap sent payload"
  [ "$zeroSentLen" -gt 0 ] || then_failed "UD6 Then: zeroSentPayloadLen=$zeroSentLen is not non-empty"
  [ "$zeroPayloadLen" = 0 ] || then_failed "UD6 Then: zeroPayloadLen=$zeroPayloadLen, expected 0"
  [ "$zeroDatagramSize" = "$zeroSentLen" ] ||
    then_failed "UD6 Then: zeroDatagramSize=$zeroDatagramSize, expected the sender's actual size $zeroSentLen"
  field_is_true "$zeroTruncated" || then_failed "UD6 Then: zeroTruncated=$zeroTruncated, expected true"
  [ "$zeroSrcHost" = "$zeroSenderHost" ] ||
    then_failed "UD6 Then: zero source host [$zeroSrcHost] is not the sender's bound host [$zeroSenderHost]"
  [ "$zeroSrcPort" = "$zeroSenderPort" ] ||
    then_failed "UD6 Then: zero source port [$zeroSrcPort] is not the sender's bound port [$zeroSenderPort]"
  [ "$zeroSenderHost" = "127.0.0.1" ] || then_failed "UD6 Then: zeroSenderHost=[$zeroSenderHost], expected 127.0.0.1"
  is_decimal "$zeroSenderPort" || then_failed "UD6 Then: zeroSenderPort=[$zeroSenderPort] is not a decimal port"
  bound_field monadicOutcome monadicOutcome "the UD6 record"
  bound_field monadicErrorKind monadicErrorKind "the UD6 record"
  bound_field monadicCount monadicCount "the UD6 record"
  bound_field monadicSentHex monadicSentPayloadHex "the UD6 record"
  bound_field monadicSentLen monadicSentPayloadLen "the UD6 record"
  bound_field monadicPayloadHex monadicPayloadHex "the UD6 record"
  bound_field monadicPayloadLen monadicPayloadLen "the UD6 record"
  bound_field monadicSrcHost monadicSrcHost "the UD6 record"
  bound_field monadicSrcPort monadicSrcPort "the UD6 record"
  bound_field monadicSenderHost monadicSenderHost "the UD6 record"
  bound_field monadicSenderPort monadicSenderPort "the UD6 record"
  bound_field monadicDatagramSize monadicDatagramSize "the UD6 record"
  bound_field monadicTruncated monadicTruncated "the UD6 record"
  net_ok_outcome "$monadicOutcome" "$monadicErrorKind" ||
    then_failed "UD6 Then: monadic controlled receive was not ok/none (outcome=$monadicOutcome errorKind=$monadicErrorKind)"
  settlement_count_ok "$monadicCount" ||
    then_failed "UD6 Then: monadicCount=[$monadicCount], expected a single settlement (1)"
  assert_hex_len "$monadicSentHex" "$monadicSentLen" "UD6 monadic sent payload"
  assert_hex_len "$monadicPayloadHex" "$monadicPayloadLen" "UD6 monadic received payload"
  hex_equal_ok "$monadicPayloadHex" "$monadicSentHex" ||
    then_failed "UD6 Then: monadicPayloadHex does not equal monadicSentPayloadHex"
  [ "$monadicPayloadLen" = "$monadicSentLen" ] ||
    then_failed "UD6 Then: monadicPayloadLen=$monadicPayloadLen, expected $monadicSentLen"
  field_is_false "$monadicTruncated" ||
    then_failed "UD6 Then: monadicTruncated=$monadicTruncated, expected false"
  is_decimal "$monadicDatagramSize" || then_failed "UD6 Then: monadicDatagramSize=$monadicDatagramSize is not decimal"
  [ "$monadicDatagramSize" = "$monadicPayloadLen" ] ||
    then_failed "UD6 Then: monadicDatagramSize=$monadicDatagramSize, expected $monadicPayloadLen"
  [ "$monadicSrcHost" = "$monadicSenderHost" ] ||
    then_failed "UD6 Then: monadic source host [$monadicSrcHost] is not the sender's bound host [$monadicSenderHost]"
  [ "$monadicSrcPort" = "$monadicSenderPort" ] ||
    then_failed "UD6 Then: monadic source port [$monadicSrcPort] is not the sender's bound port [$monadicSenderPort]"
  [ "$monadicSenderHost" = "127.0.0.1" ] || then_failed "UD6 Then: monadicSenderHost=[$monadicSenderHost], expected 127.0.0.1"
  is_decimal "$monadicSenderPort" || then_failed "UD6 Then: monadicSenderPort=[$monadicSenderPort] is not a decimal port"
  note "UD6|ok|exact=$exactPayloadLen|slice=$slicePayloadLen/$sliceDatagramSize|zero=$zeroPayloadLen/$zeroDatagramSize|monadic=$monadicPayloadLen"
}

check_ud7() {
  local failureVoice expiryPendArmed expiryAdvance expiryOutcome expiryErrorKind expiryCount expiryPendAfter
  local expiryCountFinal afterDeadlinePendWhileArmed afterDeadlineSentHex afterDeadlineSentLen
  local afterDeadlineOutcome afterDeadlineErrorKind afterDeadlinePayloadHex afterDeadlinePayloadLen
  local afterDeadlineSrcHost afterDeadlineSrcPort afterDeadlineSenderHost afterDeadlineSenderPort
  local afterDeadlineDatagramSize afterDeadlineTruncated afterDeadlinePendAfter earlyPendArmed
  local earlySentHex earlySentLen earlyOutcome earlyErrorKind earlyCount earlyPayloadHex earlyPayloadLen
  local earlySrcHost earlySrcPort earlySenderHost earlySenderPort earlyDatagramSize earlyTruncated
  local earlyPendAfter earlyAdvanceAfterWin
  ud7_detector_control
  build_controlled_driver UD7
  run_controlled_driver UD7
  parse_record "$REC" "record:udp|case=UD7|" "the UD7 record"
  require_all_fields "the UD7 record" failureVoice expiryPendArmed expiryAdvance expiryOutcome expiryErrorKind \
    expiryCount expiryPendAfter expiryCountFinal afterDeadlinePendWhileArmed afterDeadlineSentPayloadHex \
    afterDeadlineSentPayloadLen afterDeadlineOutcome afterDeadlineErrorKind afterDeadlinePayloadHex \
    afterDeadlinePayloadLen afterDeadlineSrcHost afterDeadlineSrcPort afterDeadlineSenderHost \
    afterDeadlineSenderPort afterDeadlineDatagramSize afterDeadlineTruncated afterDeadlinePendAfter \
    earlyPendArmed earlySentPayloadHex earlySentPayloadLen earlyOutcome earlyErrorKind earlyCount \
    earlyPayloadHex earlyPayloadLen earlySrcHost earlySrcPort earlySenderHost earlySenderPort \
    earlyDatagramSize earlyTruncated earlyPendAfter earlyAdvanceAfterWin
  bound_field failureVoice failureVoice "the UD7 record"
  field_is_none "$failureVoice" || then_failed "UD7 Then: failureVoice=[$failureVoice], expected none"
  bound_field expiryPendArmed expiryPendArmed "the UD7 record"
  bound_field expiryAdvance expiryAdvance "the UD7 record"
  bound_field expiryOutcome expiryOutcome "the UD7 record"
  bound_field expiryErrorKind expiryErrorKind "the UD7 record"
  bound_field expiryCount expiryCount "the UD7 record"
  bound_field expiryPendAfter expiryPendAfter "the UD7 record"
  bound_field expiryCountFinal expiryCountFinal "the UD7 record"
  pending_armed_ok "$expiryPendArmed" ||
    then_failed "UD7 Then: expiryPendArmed=[$expiryPendArmed], expected the armed timer reading 1"
  field_is_true "$expiryAdvance" || then_failed "UD7 Then: expiryAdvance=$expiryAdvance, expected true"
  net_error_outcome deadline "$expiryOutcome" "$expiryErrorKind" ||
    then_failed "UD7 Then: expiry receive was not error/deadline (outcome=$expiryOutcome errorKind=$expiryErrorKind)"
  settlement_count_ok "$expiryCount" ||
    then_failed "UD7 Then: expiryCount=[$expiryCount], expected a single settlement (1)"
  pending_zero_ok "$expiryPendAfter" ||
    then_failed "UD7 Then: expiryPendAfter=[$expiryPendAfter], expected 0 after settlement"
  settlement_count_ok "$expiryCountFinal" ||
    then_failed "UD7 Then: expiryCountFinal=[$expiryCountFinal], expected 1 after the later datagram"
  bound_field afterDeadlinePendWhileArmed afterDeadlinePendWhileArmed "the UD7 record"
  bound_field afterDeadlineSentHex afterDeadlineSentPayloadHex "the UD7 record"
  bound_field afterDeadlineSentLen afterDeadlineSentPayloadLen "the UD7 record"
  bound_field afterDeadlineOutcome afterDeadlineOutcome "the UD7 record"
  bound_field afterDeadlineErrorKind afterDeadlineErrorKind "the UD7 record"
  bound_field afterDeadlinePayloadHex afterDeadlinePayloadHex "the UD7 record"
  bound_field afterDeadlinePayloadLen afterDeadlinePayloadLen "the UD7 record"
  bound_field afterDeadlineSrcHost afterDeadlineSrcHost "the UD7 record"
  bound_field afterDeadlineSrcPort afterDeadlineSrcPort "the UD7 record"
  bound_field afterDeadlineSenderHost afterDeadlineSenderHost "the UD7 record"
  bound_field afterDeadlineSenderPort afterDeadlineSenderPort "the UD7 record"
  bound_field afterDeadlineDatagramSize afterDeadlineDatagramSize "the UD7 record"
  bound_field afterDeadlineTruncated afterDeadlineTruncated "the UD7 record"
  bound_field afterDeadlinePendAfter afterDeadlinePendAfter "the UD7 record"
  pending_zero_ok "$afterDeadlinePendWhileArmed" ||
    then_failed "UD7 Then: afterDeadlinePendWhileArmed=[$afterDeadlinePendWhileArmed], expected 0 for deadline=none"
  net_ok_outcome "$afterDeadlineOutcome" "$afterDeadlineErrorKind" ||
    then_failed "UD7 Then: after-deadline receive was not ok/none (outcome=$afterDeadlineOutcome errorKind=$afterDeadlineErrorKind)"
  assert_hex_len "$afterDeadlineSentHex" "$afterDeadlineSentLen" "UD7 after-deadline sent payload"
  assert_hex_len "$afterDeadlinePayloadHex" "$afterDeadlinePayloadLen" "UD7 after-deadline received payload"
  hex_equal_ok "$afterDeadlinePayloadHex" "$afterDeadlineSentHex" ||
    then_failed "UD7 Then: afterDeadlinePayloadHex does not equal afterDeadlineSentPayloadHex"
  [ "$afterDeadlinePayloadLen" = "$afterDeadlineSentLen" ] ||
    then_failed "UD7 Then: afterDeadlinePayloadLen=$afterDeadlinePayloadLen, expected $afterDeadlineSentLen"
  field_is_false "$afterDeadlineTruncated" ||
    then_failed "UD7 Then: afterDeadlineTruncated=$afterDeadlineTruncated, expected false"
  is_decimal "$afterDeadlineDatagramSize" ||
    then_failed "UD7 Then: afterDeadlineDatagramSize=$afterDeadlineDatagramSize is not decimal"
  [ "$afterDeadlineDatagramSize" = "$afterDeadlineSentLen" ] ||
    then_failed "UD7 Then: afterDeadlineDatagramSize=$afterDeadlineDatagramSize, expected $afterDeadlineSentLen"
  [ "$afterDeadlineSrcHost" = "$afterDeadlineSenderHost" ] ||
    then_failed "UD7 Then: afterDeadline source host [$afterDeadlineSrcHost] is not the sender's bound host [$afterDeadlineSenderHost]"
  [ "$afterDeadlineSrcPort" = "$afterDeadlineSenderPort" ] ||
    then_failed "UD7 Then: afterDeadline source port [$afterDeadlineSrcPort] is not the sender's bound port [$afterDeadlineSenderPort]"
  [ "$afterDeadlineSenderHost" = "127.0.0.1" ] ||
    then_failed "UD7 Then: afterDeadlineSenderHost=[$afterDeadlineSenderHost], expected 127.0.0.1"
  is_decimal "$afterDeadlineSenderPort" ||
    then_failed "UD7 Then: afterDeadlineSenderPort=[$afterDeadlineSenderPort] is not a decimal port"
  pending_zero_ok "$afterDeadlinePendAfter" ||
    then_failed "UD7 Then: afterDeadlinePendAfter=[$afterDeadlinePendAfter], expected 0"
  bound_field earlyPendArmed earlyPendArmed "the UD7 record"
  bound_field earlySentHex earlySentPayloadHex "the UD7 record"
  bound_field earlySentLen earlySentPayloadLen "the UD7 record"
  bound_field earlyOutcome earlyOutcome "the UD7 record"
  bound_field earlyErrorKind earlyErrorKind "the UD7 record"
  bound_field earlyCount earlyCount "the UD7 record"
  bound_field earlyPayloadHex earlyPayloadHex "the UD7 record"
  bound_field earlyPayloadLen earlyPayloadLen "the UD7 record"
  bound_field earlySrcHost earlySrcHost "the UD7 record"
  bound_field earlySrcPort earlySrcPort "the UD7 record"
  bound_field earlySenderHost earlySenderHost "the UD7 record"
  bound_field earlySenderPort earlySenderPort "the UD7 record"
  bound_field earlyDatagramSize earlyDatagramSize "the UD7 record"
  bound_field earlyTruncated earlyTruncated "the UD7 record"
  bound_field earlyPendAfter earlyPendAfter "the UD7 record"
  bound_field earlyAdvanceAfterWin earlyAdvanceAfterWin "the UD7 record"
  pending_armed_ok "$earlyPendArmed" ||
    then_failed "UD7 Then: earlyPendArmed=[$earlyPendArmed], expected the armed timer reading 1"
  net_ok_outcome "$earlyOutcome" "$earlyErrorKind" ||
    then_failed "UD7 Then: early receive was not ok/none (outcome=$earlyOutcome errorKind=$earlyErrorKind)"
  settlement_count_ok "$earlyCount" ||
    then_failed "UD7 Then: earlyCount=[$earlyCount], expected a single settlement (1)"
  assert_hex_len "$earlySentHex" "$earlySentLen" "UD7 early sent payload"
  assert_hex_len "$earlyPayloadHex" "$earlyPayloadLen" "UD7 early received payload"
  hex_equal_ok "$earlyPayloadHex" "$earlySentHex" ||
    then_failed "UD7 Then: earlyPayloadHex does not equal earlySentPayloadHex"
  [ "$earlyPayloadLen" = "$earlySentLen" ] ||
    then_failed "UD7 Then: earlyPayloadLen=$earlyPayloadLen, expected $earlySentLen"
  field_is_false "$earlyTruncated" || then_failed "UD7 Then: earlyTruncated=$earlyTruncated, expected false"
  is_decimal "$earlyDatagramSize" || then_failed "UD7 Then: earlyDatagramSize=$earlyDatagramSize is not decimal"
  [ "$earlyDatagramSize" = "$earlyPayloadLen" ] ||
    then_failed "UD7 Then: earlyDatagramSize=$earlyDatagramSize, expected $earlyPayloadLen"
  [ "$earlySrcHost" = "$earlySenderHost" ] ||
    then_failed "UD7 Then: early source host [$earlySrcHost] is not the sender's bound host [$earlySenderHost]"
  [ "$earlySrcPort" = "$earlySenderPort" ] ||
    then_failed "UD7 Then: early source port [$earlySrcPort] is not the sender's bound port [$earlySenderPort]"
  [ "$earlySenderHost" = "127.0.0.1" ] || then_failed "UD7 Then: earlySenderHost=[$earlySenderHost], expected 127.0.0.1"
  is_decimal "$earlySenderPort" || then_failed "UD7 Then: earlySenderPort=[$earlySenderPort] is not a decimal port"
  pending_zero_ok "$earlyPendAfter" ||
    then_failed "UD7 Then: earlyPendAfter=[$earlyPendAfter], expected 0 after an early data win"
  field_is_false "$earlyAdvanceAfterWin" ||
    then_failed "UD7 Then: earlyAdvanceAfterWin=$earlyAdvanceAfterWin, expected false (no timer left to advance)"
  note "UD7|ok|expiry=$expiryErrorKind|afterDeadline=$afterDeadlinePayloadLen|early=$earlyPayloadLen"
}

check_ud8() {
  local failureVoice tokPendArmed tokWaiterArmed tokTokenSetAfter tokOutcome tokErrorKind tokCount tokPendAfter
  local tokWaiterAfter tokAdvanceAfterStop tokCountFinal tokNextPendWhileArmed tokNextSentHex tokNextSentLen
  local tokNextOutcome tokNextErrorKind tokNextPayloadHex tokNextPayloadLen tokNextSrcHost tokNextSrcPort
  local tokNextSenderHost tokNextSenderPort tokNextDatagramSize tokNextTruncated tokLegacyRecv
  local tokLegacyFailureVoice tokLegacySentHex tokLegacySentLen tokLegacyPayloadHex tokLegacyPayloadLen
  local tokLegacySrcHost tokLegacySrcPort tokLegacySenderHost tokLegacySenderPort tokLegacyDatagramSize
  local tokLegacyTruncated cellPendArmed cellWaiterArmed cellTokenSetAfter cellOutcome cellErrorKind cellCount
  local cellPendAfter cellWaiterAfter cellCountFinal cellLegacyRecv cellLegacyFailureVoice cellLegacySentHex
  local cellLegacySentLen cellLegacyPayloadHex cellLegacyPayloadLen cellLegacySrcHost cellLegacySrcPort
  local cellLegacySenderHost cellLegacySenderPort cellLegacyDatagramSize cellLegacyTruncated
  ud8_detector_control
  build_controlled_driver UD8
  run_controlled_driver UD8
  parse_record "$REC" "record:udp|case=UD8|" "the UD8 record"
  require_all_fields "the UD8 record" failureVoice tokPendArmed tokWaiterArmed tokTokenSetAfter tokOutcome \
    tokErrorKind tokCount tokPendAfter tokWaiterAfter tokAdvanceAfterStop tokCountFinal tokNextPendWhileArmed \
    tokNextSentPayloadHex tokNextSentPayloadLen tokNextOutcome tokNextErrorKind tokNextPayloadHex \
    tokNextPayloadLen tokNextSrcHost tokNextSrcPort tokNextSenderHost tokNextSenderPort tokNextDatagramSize \
    tokNextTruncated tokLegacyRecv tokLegacyFailureVoice tokLegacySentPayloadHex tokLegacySentPayloadLen \
    tokLegacyPayloadHex tokLegacyPayloadLen tokLegacySrcHost tokLegacySrcPort tokLegacySenderHost \
    tokLegacySenderPort tokLegacyDatagramSize tokLegacyTruncated cellPendArmed cellWaiterArmed \
    cellTokenSetAfter cellOutcome cellErrorKind cellCount cellPendAfter cellWaiterAfter cellCountFinal \
    cellLegacyRecv cellLegacyFailureVoice cellLegacySentPayloadHex cellLegacySentPayloadLen \
    cellLegacyPayloadHex cellLegacyPayloadLen cellLegacySrcHost cellLegacySrcPort cellLegacySenderHost \
    cellLegacySenderPort cellLegacyDatagramSize cellLegacyTruncated
  bound_field failureVoice failureVoice "the UD8 record"
  field_is_none "$failureVoice" || then_failed "UD8 Then: failureVoice=[$failureVoice], expected none"
  bound_field tokPendArmed tokPendArmed "the UD8 record"
  bound_field tokWaiterArmed tokWaiterArmed "the UD8 record"
  bound_field tokTokenSetAfter tokTokenSetAfter "the UD8 record"
  bound_field tokOutcome tokOutcome "the UD8 record"
  bound_field tokErrorKind tokErrorKind "the UD8 record"
  bound_field tokCount tokCount "the UD8 record"
  bound_field tokPendAfter tokPendAfter "the UD8 record"
  bound_field tokWaiterAfter tokWaiterAfter "the UD8 record"
  bound_field tokAdvanceAfterStop tokAdvanceAfterStop "the UD8 record"
  bound_field tokCountFinal tokCountFinal "the UD8 record"
  pending_armed_ok "$tokPendArmed" || then_failed "UD8 Then: tokPendArmed=[$tokPendArmed], expected 1"
  waiter_armed_ok "$tokWaiterArmed" || then_failed "UD8 Then: tokWaiterArmed=[$tokWaiterArmed], expected 1"
  field_is_true "$tokTokenSetAfter" || then_failed "UD8 Then: tokTokenSetAfter=$tokTokenSetAfter, expected true"
  net_error_outcome cancelled "$tokOutcome" "$tokErrorKind" ||
    then_failed "UD8 Then: token stop was not error/cancelled (outcome=$tokOutcome errorKind=$tokErrorKind)"
  settlement_count_ok "$tokCount" || then_failed "UD8 Then: tokCount=[$tokCount], expected 1"
  pending_zero_ok "$tokPendAfter" || then_failed "UD8 Then: tokPendAfter=[$tokPendAfter], expected 0"
  waiter_cleared_ok "$tokWaiterAfter" || then_failed "UD8 Then: tokWaiterAfter=[$tokWaiterAfter], expected 0"
  field_is_false "$tokAdvanceAfterStop" ||
    then_failed "UD8 Then: tokAdvanceAfterStop=$tokAdvanceAfterStop, expected false (timer retired)"
  settlement_count_ok "$tokCountFinal" ||
    then_failed "UD8 Then: tokCountFinal=[$tokCountFinal], expected 1 (no second settlement)"
  bound_field tokNextPendWhileArmed tokNextPendWhileArmed "the UD8 record"
  bound_field tokNextSentHex tokNextSentPayloadHex "the UD8 record"
  bound_field tokNextSentLen tokNextSentPayloadLen "the UD8 record"
  bound_field tokNextOutcome tokNextOutcome "the UD8 record"
  bound_field tokNextErrorKind tokNextErrorKind "the UD8 record"
  bound_field tokNextPayloadHex tokNextPayloadHex "the UD8 record"
  bound_field tokNextPayloadLen tokNextPayloadLen "the UD8 record"
  bound_field tokNextSrcHost tokNextSrcHost "the UD8 record"
  bound_field tokNextSrcPort tokNextSrcPort "the UD8 record"
  bound_field tokNextSenderHost tokNextSenderHost "the UD8 record"
  bound_field tokNextSenderPort tokNextSenderPort "the UD8 record"
  bound_field tokNextDatagramSize tokNextDatagramSize "the UD8 record"
  bound_field tokNextTruncated tokNextTruncated "the UD8 record"
  pending_zero_ok "$tokNextPendWhileArmed" ||
    then_failed "UD8 Then: tokNextPendWhileArmed=[$tokNextPendWhileArmed], expected 0 for deadline=none"
  net_ok_outcome "$tokNextOutcome" "$tokNextErrorKind" ||
    then_failed "UD8 Then: next controlled receive was not ok/none (outcome=$tokNextOutcome errorKind=$tokNextErrorKind)"
  assert_hex_len "$tokNextSentHex" "$tokNextSentLen" "UD8 token-next sent payload"
  assert_hex_len "$tokNextPayloadHex" "$tokNextPayloadLen" "UD8 token-next received payload"
  hex_equal_ok "$tokNextPayloadHex" "$tokNextSentHex" ||
    then_failed "UD8 Then: tokNextPayloadHex does not equal tokNextSentPayloadHex"
  [ "$tokNextPayloadLen" = "$tokNextSentLen" ] ||
    then_failed "UD8 Then: tokNextPayloadLen=$tokNextPayloadLen, expected $tokNextSentLen"
  field_is_false "$tokNextTruncated" || then_failed "UD8 Then: tokNextTruncated=$tokNextTruncated, expected false"
  is_decimal "$tokNextDatagramSize" || then_failed "UD8 Then: tokNextDatagramSize=$tokNextDatagramSize is not decimal"
  [ "$tokNextDatagramSize" = "$tokNextSentLen" ] ||
    then_failed "UD8 Then: tokNextDatagramSize=$tokNextDatagramSize, expected $tokNextSentLen"
  [ "$tokNextSrcHost" = "$tokNextSenderHost" ] ||
    then_failed "UD8 Then: tokNext source host [$tokNextSrcHost] is not the sender's bound host [$tokNextSenderHost]"
  [ "$tokNextSrcPort" = "$tokNextSenderPort" ] ||
    then_failed "UD8 Then: tokNext source port [$tokNextSrcPort] is not the sender's bound port [$tokNextSenderPort]"
  [ "$tokNextSenderHost" = "127.0.0.1" ] || then_failed "UD8 Then: tokNextSenderHost=[$tokNextSenderHost], expected 127.0.0.1"
  is_decimal "$tokNextSenderPort" || then_failed "UD8 Then: tokNextSenderPort=[$tokNextSenderPort] is not decimal"
  bound_field tokLegacyRecv tokLegacyRecv "the UD8 record"
  bound_field tokLegacyFailureVoice tokLegacyFailureVoice "the UD8 record"
  bound_field tokLegacySentHex tokLegacySentPayloadHex "the UD8 record"
  bound_field tokLegacySentLen tokLegacySentPayloadLen "the UD8 record"
  bound_field tokLegacyPayloadHex tokLegacyPayloadHex "the UD8 record"
  bound_field tokLegacyPayloadLen tokLegacyPayloadLen "the UD8 record"
  bound_field tokLegacySrcHost tokLegacySrcHost "the UD8 record"
  bound_field tokLegacySrcPort tokLegacySrcPort "the UD8 record"
  bound_field tokLegacySenderHost tokLegacySenderHost "the UD8 record"
  bound_field tokLegacySenderPort tokLegacySenderPort "the UD8 record"
  bound_field tokLegacyDatagramSize tokLegacyDatagramSize "the UD8 record"
  bound_field tokLegacyTruncated tokLegacyTruncated "the UD8 record"
  [ "$tokLegacyRecv" = some ] || then_failed "UD8 Then: legacy recv after token stop was [$tokLegacyRecv], expected some"
  field_is_none "$tokLegacyFailureVoice" ||
    then_failed "UD8 Then: tokLegacyFailureVoice=[$tokLegacyFailureVoice], expected none"
  assert_hex_len "$tokLegacySentHex" "$tokLegacySentLen" "UD8 token-legacy sent payload"
  assert_hex_len "$tokLegacyPayloadHex" "$tokLegacyPayloadLen" "UD8 token-legacy received payload"
  hex_equal_ok "$tokLegacyPayloadHex" "$tokLegacySentHex" ||
    then_failed "UD8 Then: tokLegacyPayloadHex does not equal tokLegacySentPayloadHex"
  [ "$tokLegacyPayloadLen" = "$tokLegacySentLen" ] ||
    then_failed "UD8 Then: tokLegacyPayloadLen=$tokLegacyPayloadLen, expected $tokLegacySentLen"
  field_is_false "$tokLegacyTruncated" || then_failed "UD8 Then: tokLegacyTruncated=$tokLegacyTruncated, expected false"
  is_decimal "$tokLegacyDatagramSize" || then_failed "UD8 Then: tokLegacyDatagramSize=$tokLegacyDatagramSize is not decimal"
  [ "$tokLegacyDatagramSize" = "$tokLegacySentLen" ] ||
    then_failed "UD8 Then: tokLegacyDatagramSize=$tokLegacyDatagramSize, expected $tokLegacySentLen"
  [ "$tokLegacySrcHost" = "$tokLegacySenderHost" ] ||
    then_failed "UD8 Then: tokLegacy source host [$tokLegacySrcHost] is not the sender's bound host [$tokLegacySenderHost]"
  [ "$tokLegacySrcPort" = "$tokLegacySenderPort" ] ||
    then_failed "UD8 Then: tokLegacy source port [$tokLegacySrcPort] is not the sender's bound port [$tokLegacySenderPort]"
  [ "$tokLegacySenderHost" = "127.0.0.1" ] || then_failed "UD8 Then: tokLegacySenderHost=[$tokLegacySenderHost], expected 127.0.0.1"
  is_decimal "$tokLegacySenderPort" || then_failed "UD8 Then: tokLegacySenderPort=[$tokLegacySenderPort] is not decimal"
  bound_field cellPendArmed cellPendArmed "the UD8 record"
  bound_field cellWaiterArmed cellWaiterArmed "the UD8 record"
  bound_field cellTokenSetAfter cellTokenSetAfter "the UD8 record"
  bound_field cellOutcome cellOutcome "the UD8 record"
  bound_field cellErrorKind cellErrorKind "the UD8 record"
  bound_field cellCount cellCount "the UD8 record"
  bound_field cellPendAfter cellPendAfter "the UD8 record"
  bound_field cellWaiterAfter cellWaiterAfter "the UD8 record"
  bound_field cellCountFinal cellCountFinal "the UD8 record"
  pending_zero_ok "$cellPendArmed" || then_failed "UD8 Then: cellPendArmed=[$cellPendArmed], expected 0"
  waiter_armed_ok "$cellWaiterArmed" || then_failed "UD8 Then: cellWaiterArmed=[$cellWaiterArmed], expected 1"
  field_is_false "$cellTokenSetAfter" || then_failed "UD8 Then: cellTokenSetAfter=$cellTokenSetAfter, expected false"
  net_error_outcome cancelled "$cellOutcome" "$cellErrorKind" ||
    then_failed "UD8 Then: cell stop was not error/cancelled (outcome=$cellOutcome errorKind=$cellErrorKind)"
  settlement_count_ok "$cellCount" || then_failed "UD8 Then: cellCount=[$cellCount], expected 1"
  pending_zero_ok "$cellPendAfter" || then_failed "UD8 Then: cellPendAfter=[$cellPendAfter], expected 0"
  waiter_cleared_ok "$cellWaiterAfter" || then_failed "UD8 Then: cellWaiterAfter=[$cellWaiterAfter], expected 0"
  settlement_count_ok "$cellCountFinal" ||
    then_failed "UD8 Then: cellCountFinal=[$cellCountFinal], expected 1 (no second settlement)"
  bound_field cellLegacyRecv cellLegacyRecv "the UD8 record"
  bound_field cellLegacyFailureVoice cellLegacyFailureVoice "the UD8 record"
  bound_field cellLegacySentHex cellLegacySentPayloadHex "the UD8 record"
  bound_field cellLegacySentLen cellLegacySentPayloadLen "the UD8 record"
  bound_field cellLegacyPayloadHex cellLegacyPayloadHex "the UD8 record"
  bound_field cellLegacyPayloadLen cellLegacyPayloadLen "the UD8 record"
  bound_field cellLegacySrcHost cellLegacySrcHost "the UD8 record"
  bound_field cellLegacySrcPort cellLegacySrcPort "the UD8 record"
  bound_field cellLegacySenderHost cellLegacySenderHost "the UD8 record"
  bound_field cellLegacySenderPort cellLegacySenderPort "the UD8 record"
  bound_field cellLegacyDatagramSize cellLegacyDatagramSize "the UD8 record"
  bound_field cellLegacyTruncated cellLegacyTruncated "the UD8 record"
  [ "$cellLegacyRecv" = some ] || then_failed "UD8 Then: legacy recv after cell stop was [$cellLegacyRecv], expected some"
  field_is_none "$cellLegacyFailureVoice" ||
    then_failed "UD8 Then: cellLegacyFailureVoice=[$cellLegacyFailureVoice], expected none"
  assert_hex_len "$cellLegacySentHex" "$cellLegacySentLen" "UD8 cell-legacy sent payload"
  assert_hex_len "$cellLegacyPayloadHex" "$cellLegacyPayloadLen" "UD8 cell-legacy received payload"
  hex_equal_ok "$cellLegacyPayloadHex" "$cellLegacySentHex" ||
    then_failed "UD8 Then: cellLegacyPayloadHex does not equal cellLegacySentPayloadHex"
  [ "$cellLegacyPayloadLen" = "$cellLegacySentLen" ] ||
    then_failed "UD8 Then: cellLegacyPayloadLen=$cellLegacyPayloadLen, expected $cellLegacySentLen"
  field_is_false "$cellLegacyTruncated" || then_failed "UD8 Then: cellLegacyTruncated=$cellLegacyTruncated, expected false"
  is_decimal "$cellLegacyDatagramSize" || then_failed "UD8 Then: cellLegacyDatagramSize=$cellLegacyDatagramSize is not decimal"
  [ "$cellLegacyDatagramSize" = "$cellLegacySentLen" ] ||
    then_failed "UD8 Then: cellLegacyDatagramSize=$cellLegacyDatagramSize, expected $cellLegacySentLen"
  [ "$cellLegacySrcHost" = "$cellLegacySenderHost" ] ||
    then_failed "UD8 Then: cellLegacy source host [$cellLegacySrcHost] is not the sender's bound host [$cellLegacySenderHost]"
  [ "$cellLegacySrcPort" = "$cellLegacySenderPort" ] ||
    then_failed "UD8 Then: cellLegacy source port [$cellLegacySrcPort] is not the sender's bound port [$cellLegacySenderPort]"
  [ "$cellLegacySenderHost" = "127.0.0.1" ] || then_failed "UD8 Then: cellLegacySenderHost=[$cellLegacySenderHost], expected 127.0.0.1"
  is_decimal "$cellLegacySenderPort" || then_failed "UD8 Then: cellLegacySenderPort=[$cellLegacySenderPort] is not decimal"
  note "UD8|ok|tokNext=$tokNextPayloadLen|tokLegacy=$tokLegacyPayloadLen|cellLegacy=$cellLegacyPayloadLen"
}

check_ud9() {
  local failureVoice parkedPendArmed parkedWaiterArmed closeResult closeVoice parkedOutcome parkedErrorKind
  local parkedCount parkedPendAfter parkedWaiterAfter parkedAdvanceAfter parkedCountAfterLate
  local parkedPendAfterLate parkedWaiterAfterLate closedControlledOutcome closedControlledErrorKind
  local closedControlledCount closedControlledPendAfter closedControlledWaiterAfter closedLegacyResult
  local closedLegacyVoice legacyCloseRecv legacyCloseFailureVoice legacyCloseCount legacyCloseResult legacyCloseVoice
  ud9_detector_control
  build_controlled_driver UD9
  run_controlled_driver UD9
  parse_record "$REC" "record:udp|case=UD9|" "the UD9 record"
  require_all_fields "the UD9 record" failureVoice parkedPendArmed parkedWaiterArmed closeResult closeVoice \
    parkedOutcome parkedErrorKind parkedCount parkedPendAfter parkedWaiterAfter parkedAdvanceAfter \
    parkedCountAfterLate parkedPendAfterLate parkedWaiterAfterLate closedControlledOutcome \
    closedControlledErrorKind closedControlledCount closedControlledPendAfter closedControlledWaiterAfter \
    closedLegacyResult closedLegacyVoice legacyCloseRecv legacyCloseFailureVoice legacyCloseCount \
    legacyCloseResult legacyCloseVoice
  bound_field failureVoice failureVoice "the UD9 record"
  field_is_none "$failureVoice" || then_failed "UD9 Then: failureVoice=[$failureVoice], expected none"
  bound_field parkedPendArmed parkedPendArmed "the UD9 record"
  bound_field parkedWaiterArmed parkedWaiterArmed "the UD9 record"
  bound_field closeResult closeResult "the UD9 record"
  bound_field closeVoice closeVoice "the UD9 record"
  bound_field parkedOutcome parkedOutcome "the UD9 record"
  bound_field parkedErrorKind parkedErrorKind "the UD9 record"
  bound_field parkedCount parkedCount "the UD9 record"
  bound_field parkedPendAfter parkedPendAfter "the UD9 record"
  bound_field parkedWaiterAfter parkedWaiterAfter "the UD9 record"
  bound_field parkedAdvanceAfter parkedAdvanceAfter "the UD9 record"
  bound_field parkedCountAfterLate parkedCountAfterLate "the UD9 record"
  bound_field parkedPendAfterLate parkedPendAfterLate "the UD9 record"
  bound_field parkedWaiterAfterLate parkedWaiterAfterLate "the UD9 record"
  pending_armed_ok "$parkedPendArmed" || then_failed "UD9 Then: parkedPendArmed=[$parkedPendArmed], expected 1"
  waiter_armed_ok "$parkedWaiterArmed" || then_failed "UD9 Then: parkedWaiterArmed=[$parkedWaiterArmed], expected 1"
  live_success_ok "$closeResult" "$closeVoice" ||
    then_failed "UD9 Then: close did not report success (result=$closeResult voice=[$closeVoice])"
  net_error_outcome closed "$parkedOutcome" "$parkedErrorKind" ||
    then_failed "UD9 Then: parked receive was not error/closed (outcome=$parkedOutcome errorKind=$parkedErrorKind)"
  settlement_count_ok "$parkedCount" || then_failed "UD9 Then: parkedCount=[$parkedCount], expected 1"
  pending_zero_ok "$parkedPendAfter" || then_failed "UD9 Then: parkedPendAfter=[$parkedPendAfter], expected 0"
  waiter_cleared_ok "$parkedWaiterAfter" || then_failed "UD9 Then: parkedWaiterAfter=[$parkedWaiterAfter], expected 0"
  field_is_false "$parkedAdvanceAfter" || then_failed "UD9 Then: parkedAdvanceAfter=$parkedAdvanceAfter, expected false"
  settlement_count_ok "$parkedCountAfterLate" ||
    then_failed "UD9 Then: parkedCountAfterLate=[$parkedCountAfterLate], expected 1"
  pending_zero_ok "$parkedPendAfterLate" ||
    then_failed "UD9 Then: parkedPendAfterLate=[$parkedPendAfterLate], expected 0"
  waiter_cleared_ok "$parkedWaiterAfterLate" ||
    then_failed "UD9 Then: parkedWaiterAfterLate=[$parkedWaiterAfterLate], expected 0"
  bound_field closedControlledOutcome closedControlledOutcome "the UD9 record"
  bound_field closedControlledErrorKind closedControlledErrorKind "the UD9 record"
  bound_field closedControlledCount closedControlledCount "the UD9 record"
  bound_field closedControlledPendAfter closedControlledPendAfter "the UD9 record"
  bound_field closedControlledWaiterAfter closedControlledWaiterAfter "the UD9 record"
  net_error_outcome closed "$closedControlledOutcome" "$closedControlledErrorKind" ||
    then_failed "UD9 Then: closed-handle controlled receive was not error/closed (outcome=$closedControlledOutcome errorKind=$closedControlledErrorKind)"
  settlement_count_ok "$closedControlledCount" ||
    then_failed "UD9 Then: closedControlledCount=[$closedControlledCount], expected 1"
  pending_zero_ok "$closedControlledPendAfter" ||
    then_failed "UD9 Then: closedControlledPendAfter=[$closedControlledPendAfter], expected 0"
  waiter_cleared_ok "$closedControlledWaiterAfter" ||
    then_failed "UD9 Then: closedControlledWaiterAfter=[$closedControlledWaiterAfter], expected 0"
  bound_field closedLegacyResult closedLegacyResult "the UD9 record"
  bound_field closedLegacyVoice closedLegacyVoice "the UD9 record"
  closed_refusal_ok recvFrom "$closedLegacyResult" "$closedLegacyVoice" ||
    then_failed "UD9 Then: closed-handle legacy recvFrom did not refuse with the exact voice (result=$closedLegacyResult voice=[$closedLegacyVoice])"
  bound_field legacyCloseRecv legacyCloseRecv "the UD9 record"
  bound_field legacyCloseFailureVoice legacyCloseFailureVoice "the UD9 record"
  bound_field legacyCloseCount legacyCloseCount "the UD9 record"
  bound_field legacyCloseResult legacyCloseResult "the UD9 record"
  bound_field legacyCloseVoice legacyCloseVoice "the UD9 record"
  [ "$legacyCloseRecv" = none ] ||
    then_failed "UD9 Then: legacy close-settled recvFrom reported [$legacyCloseRecv], expected none"
  field_is_none "$legacyCloseFailureVoice" ||
    then_failed "UD9 Then: legacyCloseFailureVoice=[$legacyCloseFailureVoice], expected none"
  settlement_count_ok "$legacyCloseCount" ||
    then_failed "UD9 Then: legacyCloseCount=[$legacyCloseCount], expected 1"
  live_success_ok "$legacyCloseResult" "$legacyCloseVoice" ||
    then_failed "UD9 Then: legacy close did not report success (result=$legacyCloseResult voice=[$legacyCloseVoice])"
  note "UD9|ok|parked=$parkedErrorKind|legacy=$legacyCloseRecv"
}

check_ud10() {
  local failureVoice secondControlledOutcome secondControlledErrorKind secondControlledCount
  local legacyWhileControlledResult legacyWhileControlledVoice firstOutcome firstErrorKind firstCount
  local firstSentHex firstSentLen firstPayloadHex firstPayloadLen firstSrcHost firstSrcPort firstSenderHost
  local firstSenderPort firstDatagramSize firstTruncated controlledWhileLegacyOutcome
  local controlledWhileLegacyErrorKind controlledWhileLegacyCount legacyRecv legacyFailureVoice legacyCount
  local legacySentHex legacySentLen legacyPayloadHex legacyPayloadLen legacySrcHost legacySrcPort
  local legacySenderHost legacySenderPort legacyDatagramSize legacyTruncated
  ud10_detector_control
  build_controlled_driver UD10
  run_controlled_driver UD10
  parse_record "$REC" "record:udp|case=UD10|" "the UD10 record"
  require_all_fields "the UD10 record" failureVoice secondControlledOutcome secondControlledErrorKind \
    secondControlledCount legacyWhileControlledResult legacyWhileControlledVoice firstOutcome firstErrorKind \
    firstCount firstSentPayloadHex firstSentPayloadLen firstPayloadHex firstPayloadLen firstSrcHost firstSrcPort \
    firstSenderHost firstSenderPort firstDatagramSize firstTruncated controlledWhileLegacyOutcome \
    controlledWhileLegacyErrorKind controlledWhileLegacyCount legacyRecv legacyFailureVoice legacyCount \
    legacySentPayloadHex legacySentPayloadLen legacyPayloadHex legacyPayloadLen legacySrcHost legacySrcPort \
    legacySenderHost legacySenderPort legacyDatagramSize legacyTruncated
  bound_field failureVoice failureVoice "the UD10 record"
  field_is_none "$failureVoice" || then_failed "UD10 Then: failureVoice=[$failureVoice], expected none"
  bound_field secondControlledOutcome secondControlledOutcome "the UD10 record"
  bound_field secondControlledErrorKind secondControlledErrorKind "the UD10 record"
  bound_field secondControlledCount secondControlledCount "the UD10 record"
  net_error_outcome busy "$secondControlledOutcome" "$secondControlledErrorKind" ||
    then_failed "UD10 Then: second controlled receive was not error/busy (outcome=$secondControlledOutcome errorKind=$secondControlledErrorKind)"
  settlement_count_ok "$secondControlledCount" ||
    then_failed "UD10 Then: secondControlledCount=[$secondControlledCount], expected 1"
  bound_field legacyWhileControlledResult legacyWhileControlledResult "the UD10 record"
  bound_field legacyWhileControlledVoice legacyWhileControlledVoice "the UD10 record"
  busy_refusal_ok "$legacyWhileControlledResult" "$legacyWhileControlledVoice" ||
    then_failed "UD10 Then: legacy recvFrom while controlled receive was parked did not refuse with the exact busy voice (result=$legacyWhileControlledResult voice=[$legacyWhileControlledVoice])"
  bound_field firstOutcome firstOutcome "the UD10 record"
  bound_field firstErrorKind firstErrorKind "the UD10 record"
  bound_field firstCount firstCount "the UD10 record"
  bound_field firstSentHex firstSentPayloadHex "the UD10 record"
  bound_field firstSentLen firstSentPayloadLen "the UD10 record"
  bound_field firstPayloadHex firstPayloadHex "the UD10 record"
  bound_field firstPayloadLen firstPayloadLen "the UD10 record"
  bound_field firstSrcHost firstSrcHost "the UD10 record"
  bound_field firstSrcPort firstSrcPort "the UD10 record"
  bound_field firstSenderHost firstSenderHost "the UD10 record"
  bound_field firstSenderPort firstSenderPort "the UD10 record"
  bound_field firstDatagramSize firstDatagramSize "the UD10 record"
  bound_field firstTruncated firstTruncated "the UD10 record"
  net_ok_outcome "$firstOutcome" "$firstErrorKind" ||
    then_failed "UD10 Then: parked controlled receive was not ok/none (outcome=$firstOutcome errorKind=$firstErrorKind)"
  settlement_count_ok "$firstCount" || then_failed "UD10 Then: firstCount=[$firstCount], expected 1"
  assert_hex_len "$firstSentHex" "$firstSentLen" "UD10 first sent payload"
  assert_hex_len "$firstPayloadHex" "$firstPayloadLen" "UD10 first received payload"
  hex_equal_ok "$firstPayloadHex" "$firstSentHex" ||
    then_failed "UD10 Then: firstPayloadHex does not equal firstSentPayloadHex"
  [ "$firstPayloadLen" = "$firstSentLen" ] ||
    then_failed "UD10 Then: firstPayloadLen=$firstPayloadLen, expected $firstSentLen"
  field_is_false "$firstTruncated" || then_failed "UD10 Then: firstTruncated=$firstTruncated, expected false"
  is_decimal "$firstDatagramSize" || then_failed "UD10 Then: firstDatagramSize=$firstDatagramSize is not decimal"
  [ "$firstDatagramSize" = "$firstPayloadLen" ] ||
    then_failed "UD10 Then: firstDatagramSize=$firstDatagramSize, expected $firstPayloadLen"
  [ "$firstSrcHost" = "$firstSenderHost" ] ||
    then_failed "UD10 Then: first source host [$firstSrcHost] is not the sender's bound host [$firstSenderHost]"
  [ "$firstSrcPort" = "$firstSenderPort" ] ||
    then_failed "UD10 Then: first source port [$firstSrcPort] is not the sender's bound port [$firstSenderPort]"
  [ "$firstSenderHost" = "127.0.0.1" ] || then_failed "UD10 Then: firstSenderHost=[$firstSenderHost], expected 127.0.0.1"
  is_decimal "$firstSenderPort" || then_failed "UD10 Then: firstSenderPort=[$firstSenderPort] is not decimal"
  bound_field controlledWhileLegacyOutcome controlledWhileLegacyOutcome "the UD10 record"
  bound_field controlledWhileLegacyErrorKind controlledWhileLegacyErrorKind "the UD10 record"
  bound_field controlledWhileLegacyCount controlledWhileLegacyCount "the UD10 record"
  net_error_outcome busy "$controlledWhileLegacyOutcome" "$controlledWhileLegacyErrorKind" ||
    then_failed "UD10 Then: controlled receive while legacy was parked was not error/busy (outcome=$controlledWhileLegacyOutcome errorKind=$controlledWhileLegacyErrorKind)"
  settlement_count_ok "$controlledWhileLegacyCount" ||
    then_failed "UD10 Then: controlledWhileLegacyCount=[$controlledWhileLegacyCount], expected 1"
  bound_field legacyRecv legacyRecv "the UD10 record"
  bound_field legacyFailureVoice legacyFailureVoice "the UD10 record"
  bound_field legacyCount legacyCount "the UD10 record"
  bound_field legacySentHex legacySentPayloadHex "the UD10 record"
  bound_field legacySentLen legacySentPayloadLen "the UD10 record"
  bound_field legacyPayloadHex legacyPayloadHex "the UD10 record"
  bound_field legacyPayloadLen legacyPayloadLen "the UD10 record"
  bound_field legacySrcHost legacySrcHost "the UD10 record"
  bound_field legacySrcPort legacySrcPort "the UD10 record"
  bound_field legacySenderHost legacySenderHost "the UD10 record"
  bound_field legacySenderPort legacySenderPort "the UD10 record"
  bound_field legacyDatagramSize legacyDatagramSize "the UD10 record"
  bound_field legacyTruncated legacyTruncated "the UD10 record"
  [ "$legacyRecv" = some ] || then_failed "UD10 Then: parked legacy recvFrom reported [$legacyRecv], expected some"
  field_is_none "$legacyFailureVoice" || then_failed "UD10 Then: legacyFailureVoice=[$legacyFailureVoice], expected none"
  settlement_count_ok "$legacyCount" || then_failed "UD10 Then: legacyCount=[$legacyCount], expected 1"
  assert_hex_len "$legacySentHex" "$legacySentLen" "UD10 legacy sent payload"
  assert_hex_len "$legacyPayloadHex" "$legacyPayloadLen" "UD10 legacy received payload"
  hex_equal_ok "$legacyPayloadHex" "$legacySentHex" ||
    then_failed "UD10 Then: legacyPayloadHex does not equal legacySentPayloadHex"
  [ "$legacyPayloadLen" = "$legacySentLen" ] ||
    then_failed "UD10 Then: legacyPayloadLen=$legacyPayloadLen, expected $legacySentLen"
  field_is_false "$legacyTruncated" || then_failed "UD10 Then: legacyTruncated=$legacyTruncated, expected false"
  is_decimal "$legacyDatagramSize" || then_failed "UD10 Then: legacyDatagramSize=$legacyDatagramSize is not decimal"
  [ "$legacyDatagramSize" = "$legacyPayloadLen" ] ||
    then_failed "UD10 Then: legacyDatagramSize=$legacyDatagramSize, expected $legacyPayloadLen"
  [ "$legacySrcHost" = "$legacySenderHost" ] ||
    then_failed "UD10 Then: legacy source host [$legacySrcHost] is not the sender's bound host [$legacySenderHost]"
  [ "$legacySrcPort" = "$legacySenderPort" ] ||
    then_failed "UD10 Then: legacy source port [$legacySrcPort] is not the sender's bound port [$legacySenderPort]"
  [ "$legacySenderHost" = "127.0.0.1" ] || then_failed "UD10 Then: legacySenderHost=[$legacySenderHost], expected 127.0.0.1"
  is_decimal "$legacySenderPort" || then_failed "UD10 Then: legacySenderPort=[$legacySenderPort] is not decimal"
  note "UD10|ok|first=$firstPayloadLen|legacy=$legacyPayloadLen"
}

# --- pinned controlled datagram client (UD11–UD18) ---------------------------------------------

tid_ok() { # <tid> — a nonzero decimal thread id
  is_decimal "$1" && [ "$1" -gt 0 ]
}

recv_with_refusal_parse() { # <voice> <text> — parse the exact recvFromWith? refusal into PARSED_ATTEMPT/PARSED_OWNER
  local voice="$1" text="$2" re
  PARSED_ATTEMPT=""
  PARSED_OWNER=""
  case "$voice" in
  "Udp.PinnedClient.recvFromWith?") : ;;
  *) return 1 ;;
  esac
  re="^Udp\\.PinnedClient\\.recvFromWith\\?: the step is firing on worker ([0-9]+), not the client's owner worker ([0-9]+) \\(or it is on another executor\\); run the operation on the client's owner lane$"
  [[ "$text" =~ $re ]] || return 1
  PARSED_ATTEMPT="${BASH_REMATCH[1]}"
  PARSED_OWNER="${BASH_REMATCH[2]}"
  return 0
}

# pinned_controlled_probe_absent <log> — the probe failed only with unknown identifier/constant (or
# invalid-field) diagnostics naming RecvFromControls and PinnedClient.recvFromWith?, so the intended pinned
# controlled public route does not exist at this revision. Any other diagnostic is a fixture or setup fault.
pinned_controlled_probe_absent() {
  local log="$1" count=0 line saw_controls=0 saw_with=0
  while IFS= read -r line; do
    case "$line" in
    *"error:"* | *"error(lean."*)
      count=$((count + 1))
      case "$line" in
      *"RecvFromControls"*"nknown "*) saw_controls=1 ;;
      *"nknown "*"RecvFromControls"*) saw_controls=1 ;;
      *"invalid field"*"RecvFromControls"*) saw_controls=1 ;;
      *"recvFromWith?"*"nknown "*) saw_with=1 ;;
      *"nknown "*"recvFromWith?"*) saw_with=1 ;;
      *"recvFromWith"*"nknown "*) saw_with=1 ;;
      *"nknown "*"recvFromWith"*) saw_with=1 ;;
      *"invalid field"*"recvFromWith"*) saw_with=1 ;;
      *) return 1 ;;
      esac
      ;;
    esac
  done <"$log"
  [ "$count" -ge 1 ] && [ "$saw_controls" -eq 1 ] && [ "$saw_with" -eq 1 ]
}

legacy_pinned_route_probe() {
  local id="$1" log="$tmp/pctl-legacy-probe.log" rc
  cat >"$tmp/LegacyPinnedProbe.lean" <<'LEAN'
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

private def probeRecvFields (d : LeanIn.Net.Udp.RecvFrom) : Nat × Bool :=
  (d.datagramSize, d.truncated)
LEAN
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/LegacyPinnedProbe.c" \
    <"$tmp/LegacyPinnedProbe.lean" >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the legacy pinned datagram route probe compile" "$(tail -n 10 "$log")"
  [ "$rc" -eq 0 ] && return 0
  setup_error "the same-run legacy pinned datagram route probe did not compile green; the compiler/detector control failed" \
    "$(tail -n 30 "$log")"
}

pinned_controlled_route_probe() {
  local id="$1" log="$tmp/pctl-probe.log" rc
  cat >"$tmp/PinnedControlledRouteProbe.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Udp

open LeanIn

private def probeControls : LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := 64, deadline := none, stop := none }

private def probeRecvWith (pc : LeanIn.Net.Udp.PinnedClient) (clock : LeanIn.Runtime.Clock)
    (controls : LeanIn.Net.Udp.RecvFromControls) :
    LeanIn.Task.EAsync LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom :=
  LeanIn.Net.Udp.PinnedClient.recvFromWith? pc clock controls

private def probeRecvFields (d : LeanIn.Net.Udp.RecvFrom) : Nat × Bool :=
  (d.datagramSize, d.truncated)
LEAN
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/PinnedControlledRouteProbe.c" \
    <"$tmp/PinnedControlledRouteProbe.lean" >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the pinned controlled datagram route probe compile" "$(tail -n 10 "$log")"
  [ "$rc" -eq 0 ] && return 0
  if pinned_controlled_probe_absent "$log"; then
    printf 'udp-contract: the pinned controlled public route (RecvFromControls / PinnedClient.recvFromWith?) is absent at this revision; no record was produced\n' >&2
    sed -n '1,24p' "$log" >&2
    exit 3
  fi
  setup_error "the pinned-controlled-route probe failed with diagnostics that are not the absent-route rejection" \
    "$(tail -n 30 "$log")"
}

pinned_controlled_driver_source() {
  local out="$1"
  cat >"$out" <<'LEAN'
import LeanIn
import LeanIn.Net.Udp

open LeanIn

namespace UdpPinnedControlledContract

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

private def netKind : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

private def netText : LeanIn.Net.Error → String
  | .connect m => oneLine m
  | .dns m => oneLine m
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io m => oneLine m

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

private def awaitHandle {α : Type} (h : LeanIn.Task.Task (Except IO.Error α)) :
    LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.Async.await h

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

private def currentWorker : LeanIn.Task.EAsync IO.Error Nat :=
  ⟨fun k ctx => k (.ok (match ctx.currentOwnerLane? with
    | some (_, index) => index
    | none => 999999)) ctx⟩

private def currentTid : LeanIn.Task.EAsync IO.Error Nat := do
  let tid : UInt64 ← monadLift (show BaseIO UInt64 from IO.getTID)
  pure tid.toNat

private def msOffset (ms : Nat) : Std.Time.Millisecond.Offset :=
  Std.Time.Millisecond.Offset.ofNat ms

private def controlsNo (maxSize : Nat) : LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := maxSize, deadline := none, stop := none }

private def controlsDeadline (maxSize : Nat) (ms : Nat) : LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := maxSize, deadline := some (msOffset ms), stop := none }

private def controlsDeadlineStop (maxSize : Nat) (ms : Nat) (stop : LeanIn.Task.Task Unit) :
    LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := maxSize, deadline := some (msOffset ms), stop := some stop }

private def controlsStop (maxSize : Nat) (stop : LeanIn.Task.Task Unit) :
    LeanIn.Net.Udp.RecvFromControls :=
  { maxSize := maxSize, deadline := none, stop := some stop }

private def openPinnedPair : LeanIn.Task.EAsync IO.Error
    (LeanIn.Net.Udp.PinnedClient × LeanIn.Net.Udp.PinnedClient) := do
  let receiver ← netIO (LeanIn.Net.Udp.PinnedClient.«open» (LeanIn.Runtime.loopback 0))
  let sender ← netIO (LeanIn.Net.Udp.PinnedClient.«open» (LeanIn.Runtime.loopback 0))
  pure (receiver, sender)

private def closePinnedQuiet (pc : LeanIn.Net.Udp.PinnedClient) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let _ ← captureNet (LeanIn.Net.Udp.PinnedClient.close pc)
  pure ()

private def newStarted :
    LeanIn.Task.EAsync IO.Error (IO.Promise (Except IO.Error Unit)) :=
  liftIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))

private def armControlled (started : IO.Promise (Except IO.Error Unit)) (count : IO.Ref Nat)
    (deliver : IO.Ref (Nat × Nat)) (receiver : LeanIn.Net.Udp.PinnedClient)
    (clock : LeanIn.Runtime.Clock) (controls : LeanIn.Net.Udp.RecvFromControls) :
    LeanIn.Task.EAsync IO.Error
      (LeanIn.Task.Task (Except IO.Error (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom))) := do
  LeanIn.Task.MonadAsync.spawn (do
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
    let r ← captureNet (LeanIn.Net.Udp.PinnedClient.recvFromWith? receiver clock controls)
    let dw ← currentWorker
    let dt ← currentTid
    liftIO do
      count.modify (fun n => n + 1)
      deliver.set (dw, dt)
    pure r)

private def directRecv (count : IO.Ref Nat) (deliver : IO.Ref (Nat × Nat))
    (receiver : LeanIn.Net.Udp.PinnedClient) (clock : LeanIn.Runtime.Clock)
    (controls : LeanIn.Net.Udp.RecvFromControls) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) := do
  let r ← captureNet (LeanIn.Net.Udp.PinnedClient.recvFromWith? receiver clock controls)
  let dw ← currentWorker
  let dt ← currentTid
  liftIO do
    count.modify (fun n => n + 1)
    deliver.set (dw, dt)
  pure r

private def armLegacy (started : IO.Promise (Except IO.Error Unit)) (count : IO.Ref Nat)
    (deliver : IO.Ref (Nat × Nat)) (receiver : LeanIn.Net.Udp.PinnedClient) (maxSize : Nat) :
    LeanIn.Task.EAsync IO.Error
      (LeanIn.Task.Task (Except IO.Error (Except LeanIn.Net.Error (Option LeanIn.Net.Udp.RecvFrom)))) := do
  LeanIn.Task.MonadAsync.spawn (do
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
    let r ← captureNet (LeanIn.Net.Udp.PinnedClient.recvFrom receiver maxSize)
    let dw ← currentWorker
    let dt ← currentTid
    liftIO do
      count.modify (fun n => n + 1)
      deliver.set (dw, dt)
    pure r)

private def directLegacy (count : IO.Ref Nat) (deliver : IO.Ref (Nat × Nat))
    (receiver : LeanIn.Net.Udp.PinnedClient) (maxSize : Nat) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Error (Option LeanIn.Net.Udp.RecvFrom)) := do
  let r ← captureNet (LeanIn.Net.Udp.PinnedClient.recvFrom receiver maxSize)
  let dw ← currentWorker
  let dt ← currentTid
  liftIO do
    count.modify (fun n => n + 1)
    deliver.set (dw, dt)
  pure r

private def awaitArmed (hooks : LeanIn.Runtime.Hooks)
    (started : IO.Promise (Except IO.Error Unit)) : LeanIn.Task.EAsync IO.Error Unit := do
  let _ ← LeanIn.Runtime.Leaf.awaitPromiseE hooks started
  pure ()

private def emitOwner (fields : IO.Ref (List String)) (ow ot fl ft : Nat) : IO Unit := do
  addField fields s!"ownerWorker={ow}"
  addField fields s!"ownerTid={ot}"
  addField fields s!"foreignLane={fl}"
  addField fields s!"foreignTid={ft}"

private def emitBasic (fields : IO.Ref (List String)) (pfx : String)
    (res : Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) (count : Nat)
    (deliverWorker deliverTid : Nat) : IO Unit := do
  match res with
  | .ok _ =>
      addField fields s!"{pfx}Outcome=ok"
      addField fields s!"{pfx}ErrorKind=none"
  | .error e =>
      addField fields s!"{pfx}Outcome=error"
      addField fields s!"{pfx}ErrorKind={netKind e}"
  addField fields s!"{pfx}Count={count}"
  addField fields s!"{pfx}DeliverWorker={deliverWorker}"
  addField fields s!"{pfx}DeliverTid={deliverTid}"

private def emitData (fields : IO.Ref (List String)) (pfx : String)
    (sent : ByteArray) (senderAddr : Std.Net.SocketAddress)
    (res : Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) (count : Nat)
    (deliverWorker deliverTid : Nat) : IO Unit := do
  match res with
  | .ok d =>
      addField fields s!"{pfx}Outcome=ok"
      addField fields s!"{pfx}ErrorKind=none"
      addField fields s!"{pfx}Count={count}"
      addField fields s!"{pfx}DeliverWorker={deliverWorker}"
      addField fields s!"{pfx}DeliverTid={deliverTid}"
      addField fields s!"{pfx}SentPayloadHex={hexBytes sent}"
      addField fields s!"{pfx}SentPayloadLen={sent.size}"
      addField fields s!"{pfx}PayloadHex={hexBytes d.payload}"
      addField fields s!"{pfx}PayloadLen={d.payload.size}"
      addField fields s!"{pfx}SrcHost={addrHost d.source}"
      addField fields s!"{pfx}SrcPort={addrPort d.source}"
      addField fields s!"{pfx}SenderHost={addrHost senderAddr}"
      addField fields s!"{pfx}SenderPort={addrPort senderAddr}"
      addField fields s!"{pfx}DatagramSize={d.datagramSize}"
      addField fields s!"{pfx}Truncated={d.truncated}"
  | .error e =>
      addField fields s!"{pfx}Outcome=error"
      addField fields s!"{pfx}ErrorKind={netKind e}"
      addField fields s!"{pfx}Count={count}"
      addField fields s!"{pfx}DeliverWorker={deliverWorker}"
      addField fields s!"{pfx}DeliverTid={deliverTid}"

private def emitLegacyRecv (fields : IO.Ref (List String)) (pfx : String)
    (sent : ByteArray) (senderAddr : Std.Net.SocketAddress)
    (res : Except LeanIn.Net.Error (Option LeanIn.Net.Udp.RecvFrom)) : IO Unit := do
  match res with
  | .error e =>
      addField fields s!"{pfx}Recv=error"
      addField fields s!"{pfx}FailureVoice={netText e}"
      addField fields s!"{pfx}ErrorKind={netKind e}"
  | .ok none =>
      addField fields s!"{pfx}Recv=none"
      addField fields s!"{pfx}FailureVoice=none"
      addField fields s!"{pfx}ErrorKind=none"
  | .ok (some d) =>
      addField fields s!"{pfx}Recv=some"
      addField fields s!"{pfx}FailureVoice=none"
      addField fields s!"{pfx}ErrorKind=none"
      addField fields s!"{pfx}SentPayloadHex={hexBytes sent}"
      addField fields s!"{pfx}SentPayloadLen={sent.size}"
      addField fields s!"{pfx}PayloadHex={hexBytes d.payload}"
      addField fields s!"{pfx}PayloadLen={d.payload.size}"
      addField fields s!"{pfx}SrcHost={addrHost d.source}"
      addField fields s!"{pfx}SrcPort={addrPort d.source}"
      addField fields s!"{pfx}SenderHost={addrHost senderAddr}"
      addField fields s!"{pfx}SenderPort={addrPort senderAddr}"
      addField fields s!"{pfx}DatagramSize={d.datagramSize}"
      addField fields s!"{pfx}Truncated={d.truncated}"

private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit := do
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
  match ← liftIO (LeanIn.Sched.Executor.tryPushPinnedRaw e workLane (LeanIn.Task.Item.sendable item).val) with
  | .accepted => pure ()
  | .refused => throw (.userError "udp-pinned-controlled-contract: the lane item was refused")
  let waitCancel ← liftIO LeanIn.Task.Cancel.new
  let waitTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨cell, waitCancel⟩
  let _ ← LeanIn.Task.Async.await waitTask
  pure ()

private def probeLane {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat) :
    LeanIn.Task.EAsync IO.Error (Nat × Nat) := do
  let wref ← liftIO (IO.mkRef (999999 : Nat))
  let tref ← liftIO (IO.mkRef (0 : Nat))
  runOnLaneTo e worker 0 (do
    let w ← currentWorker
    let t ← currentTid
    liftIO do
      wref.set w
      tref.set t)
  let w ← liftIO wref.get
  let t ← liftIO tref.get
  pure (w, t)

private def stopJoin {cap : Nat} (fields : IO.Ref (List String))
    (c : LeanIn.Runtime.Carriers cap) : IO Unit := do
  try
    LeanIn.Runtime.Carriers.stop c
    LeanIn.Runtime.Carriers.join c
  catch err => addField fields s!"failure={errorText err}"

private def ud11Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  let (receiver, sender) ← openPinnedPair
  let rAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr sender)
  let ow ← currentWorker
  let ot ← currentTid
  let ftPair ← probeLane e 1
  liftIO (emitOwner fields ow ot ftPair.1 ftPair.2)
  let pExact : ByteArray := "udp11-exact-payload".toUTF8
  let started1 ← newStarted
  let count1 ← liftIO (IO.mkRef (0 : Nat))
  let deliver1 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h1 ← armControlled started1 count1 deliver1 receiver clock (controlsNo 64)
  awaitArmed hooks started1
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender pExact rAddr)
  let res1 ← awaitHandle h1
  let c1 ← liftIO count1.get
  let d1 ← liftIO deliver1.get
  liftIO (emitData fields "exact" pExact sAddr res1 c1 d1.1 d1.2)
  let pSlice : ByteArray := "0123456789abcdefghijklmnopqrstuvwxyz0123".toUTF8
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender pSlice rAddr)
  let sliceCount ← liftIO (IO.mkRef (0 : Nat))
  let sliceDeliver ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let sliceRes ← directRecv sliceCount sliceDeliver receiver clock (controlsNo 8)
  let sc ← liftIO sliceCount.get
  let sd ← liftIO sliceDeliver.get
  liftIO do
    addField fields "sliceMaxSize=8"
    emitData fields "slice" pSlice sAddr sliceRes sc sd.1 sd.2
  closePinnedQuiet receiver
  closePinnedQuiet sender

private def ud12Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  let (h, t) ← openPinnedPair
  let hAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr h)
  let tAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr t)
  let ow ← currentWorker
  let ot ← currentTid
  let ftPair ← probeLane e 1
  liftIO do
    emitOwner fields ow ot ftPair.1 ftPair.2
    addField fields s!"hHost={addrHost hAddr}"
    addField fields s!"hPort={addrPort hAddr}"
  let pDirect : ByteArray := "udp12-direct-payload".toUTF8
  let pTimer : ByteArray := "udp12-timer-payload".toUTF8
  let startedR1 ← newStarted
  let countR1 ← liftIO (IO.mkRef (0 : Nat))
  let deliverR1 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let hR1 ← armControlled startedR1 countR1 deliverR1 h clock (controlsDeadline 64 1000)
  awaitArmed hooks startedR1
  let pendArmed ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"parkedPendArmed={pendArmed}")
  let directSendRes ← captureNet (LeanIn.Net.Udp.PinnedClient.sendTo h pDirect tAddr)
  let dsw ← currentWorker
  let dst ← currentTid
  liftIO do
    match directSendRes with
    | .ok () =>
        addField fields "directSendOutcome=ok"
        addField fields "directSendErrorKind=none"
    | .error err =>
        addField fields "directSendOutcome=error"
        addField fields s!"directSendErrorKind={netKind err}"
    addField fields s!"directSendWorker={dsw}"
    addField fields s!"directSendTid={dst}"
    addField fields s!"directSentPayloadHex={hexBytes pDirect}"
    addField fields s!"directSentPayloadLen={pDirect.size}"
  let directCount ← liftIO (IO.mkRef (0 : Nat))
  let directDeliver ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let directRes ← directRecv directCount directDeliver t clock (controlsNo 64)
  let dc ← liftIO directCount.get
  let dd ← liftIO directDeliver.get
  liftIO (emitData fields "directRecv" pDirect hAddr directRes dc dd.1 dd.2)
  let parkedCountBefore ← liftIO countR1.get
  liftIO (addField fields s!"parkedCountBeforeDeadline={parkedCountBefore}")
  let adv ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO (addField fields s!"deadlineAdvance={adv}")
  let deadlineRes ← awaitHandle hR1
  let deadlineCount ← liftIO countR1.get
  let deadlineDeliver ← liftIO deliverR1.get
  liftIO do
    match deadlineRes with
    | .ok _ =>
        addField fields "deadlineOutcome=ok"
        addField fields "deadlineErrorKind=none"
    | .error err =>
        addField fields "deadlineOutcome=error"
        addField fields s!"deadlineErrorKind={netKind err}"
    addField fields s!"deadlineCount={deadlineCount}"
    addField fields s!"deadlineDeliverWorker={deadlineDeliver.1}"
    addField fields s!"deadlineDeliverTid={deadlineDeliver.2}"
  let pendAfter ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let advAfter ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO do
    addField fields s!"deadlinePendAfter={pendAfter}"
    addField fields s!"deadlineAdvanceAfter={advAfter}"
  let timerFireTidRef ← liftIO (IO.mkRef (0 : Nat))
  let commandWorkerRef ← liftIO (IO.mkRef (999999 : Nat))
  let commandTidRef ← liftIO (IO.mkRef (0 : Nat))
  let timerSendOutcomeRef ← liftIO (IO.mkRef ("none" : String))
  let timerSendErrorKindRef ← liftIO (IO.mkRef ("none" : String))
  let doneCell ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join (Except IO.Error Unit)))
  let cmdCancel ← liftIO LeanIn.Task.Cancel.new
  let cmdAct : LeanIn.Task.EAsync IO.Error Unit := do
    let cw ← currentWorker
    let ct ← currentTid
    let sendRes ← captureNet (LeanIn.Net.Udp.PinnedClient.sendTo h pTimer tAddr)
    liftIO do
      commandWorkerRef.set cw
      commandTidRef.set ct
      match sendRes with
      | .ok () =>
          timerSendOutcomeRef.set "ok"
          timerSendErrorKindRef.set "none"
      | .error err =>
          timerSendOutcomeRef.set "error"
          timerSendErrorKindRef.set (netKind err)
      LeanIn.Task.Join.resolveFirst doneCell (lanePush e 0) (.ok ())
  let cmdItem := LeanIn.Task.Item.ofIndexed (some cmdCancel)
    (fun i => LeanIn.Runtime.fired cmdCancel e cmdAct (fun _ _ => pure ()) i)
  let timerCancel ← liftIO LeanIn.Task.Cancel.new
  let timerFire : IO Unit := do
    let tid : Nat := (← IO.getTID).toNat
    timerFireTidRef.set tid
    lanePush e 0 cmdItem
  let _ ← liftIO (clock.scheduleCancel (msOffset 1000) timerCancel timerFire (pure ()))
  let timerAdv ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO (addField fields s!"timerAdvance={timerAdv}")
  let doneCancel ← liftIO LeanIn.Task.Cancel.new
  let doneTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨doneCell, doneCancel⟩
  let _ ← awaitHandle doneTask
  let tfTid ← liftIO timerFireTidRef.get
  let cw ← liftIO commandWorkerRef.get
  let ct ← liftIO commandTidRef.get
  let tso ← liftIO timerSendOutcomeRef.get
  let tsek ← liftIO timerSendErrorKindRef.get
  liftIO do
    addField fields s!"timerFireTid={tfTid}"
    addField fields s!"commandWorker={cw}"
    addField fields s!"commandTid={ct}"
    addField fields s!"timerSendOutcome={tso}"
    addField fields s!"timerSendErrorKind={tsek}"
    addField fields s!"timerSentPayloadHex={hexBytes pTimer}"
    addField fields s!"timerSentPayloadLen={pTimer.size}"
  let timerCount ← liftIO (IO.mkRef (0 : Nat))
  let timerDeliver ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let timerRes ← directRecv timerCount timerDeliver t clock (controlsNo 64)
  let tc ← liftIO timerCount.get
  let td ← liftIO timerDeliver.get
  liftIO (emitData fields "timerRecv" pTimer hAddr timerRes tc td.1 td.2)
  let receiveCountFinal ← liftIO countR1.get
  liftIO (addField fields s!"receiveCountFinal={receiveCountFinal}")
  closePinnedQuiet h
  closePinnedQuiet t

private def ud13Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  let (receiver, sender) ← openPinnedPair
  let rAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr sender)
  let ow ← currentWorker
  let ot ← currentTid
  let ftPair ← probeLane e 1
  liftIO (emitOwner fields ow ot ftPair.1 ftPair.2)
  let s1 ← newStarted
  let c1 ← liftIO (IO.mkRef (0 : Nat))
  let d1 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h1 ← armControlled s1 c1 d1 receiver clock (controlsDeadline 64 1000)
  awaitArmed hooks s1
  let pendArmed ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"expiryPendArmed={pendArmed}")
  let adv ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO (addField fields s!"expiryAdvance={adv}")
  let res1 ← awaitHandle h1
  let cnt1 ← liftIO c1.get
  let dl1 ← liftIO d1.get
  liftIO (emitBasic fields "expiry" res1 cnt1 dl1.1 dl1.2)
  let pendAfter ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let advAfter ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO do
    addField fields s!"expiryPendAfter={pendAfter}"
    addField fields s!"expiryAdvanceAfterWin={advAfter}"
  let s2 ← newStarted
  let c2 ← liftIO (IO.mkRef (0 : Nat))
  let d2 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h2 ← armControlled s2 c2 d2 receiver clock (controlsNo 64)
  awaitArmed hooks s2
  let pendWhile ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"afterDeadlinePendWhileArmed={pendWhile}")
  let pAfter : ByteArray := "udp13-after-deadline".toUTF8
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender pAfter rAddr)
  let res2 ← awaitHandle h2
  let cnt2 ← liftIO c2.get
  let dl2 ← liftIO d2.get
  liftIO (emitData fields "afterDeadline" pAfter sAddr res2 cnt2 dl2.1 dl2.2)
  let pendAfter2 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let cnt1Final ← liftIO c1.get
  liftIO do
    addField fields s!"afterDeadlinePendAfter={pendAfter2}"
    addField fields s!"expiryCountFinal={cnt1Final}"
  let s3 ← newStarted
  let c3 ← liftIO (IO.mkRef (0 : Nat))
  let d3 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h3 ← armControlled s3 c3 d3 receiver clock (controlsDeadline 64 1000)
  awaitArmed hooks s3
  let pendArmed3 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"earlyPendArmed={pendArmed3}")
  let pEarly : ByteArray := "udp13-early-win".toUTF8
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender pEarly rAddr)
  let res3 ← awaitHandle h3
  let cnt3 ← liftIO c3.get
  let dl3 ← liftIO d3.get
  liftIO (emitData fields "early" pEarly sAddr res3 cnt3 dl3.1 dl3.2)
  let pendAfter3 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let advAfter3 ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO do
    addField fields s!"earlyPendAfter={pendAfter3}"
    addField fields s!"earlyAdvanceAfterWin={advAfter3}"
  closePinnedQuiet receiver
  closePinnedQuiet sender

private def ud14Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  let push := LeanIn.Runtime.sharedPush e
  let (receiver, sender) ← openPinnedPair
  let rAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr sender)
  let ow ← currentWorker
  let ot ← currentTid
  let ftPair ← probeLane e 1
  liftIO (emitOwner fields ow ot ftPair.1 ftPair.2)
  let cell1 ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token1 ← liftIO LeanIn.Task.Cancel.new
  let stop1 := LeanIn.Task.Task.mk cell1 token1
  let s1 ← newStarted
  let c1 ← liftIO (IO.mkRef (0 : Nat))
  let d1 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h1 ← armControlled s1 c1 d1 receiver clock (controlsDeadlineStop 64 1000 stop1)
  awaitArmed hooks s1
  let pend1 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiter1 ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  liftIO do
    addField fields s!"tokPendArmed={pend1}"
    addField fields s!"tokWaiterArmed={waiter1}"
  let twRef ← liftIO (IO.mkRef (999999 : Nat))
  runOnLaneTo e 1 0 (do
    let w ← currentWorker
    liftIO (twRef.set w)
    liftIO (LeanIn.Task.Task.cancel stop1 push ()))
  let fireW1 ← liftIO twRef.get
  let tokenSet1 ← monadLift (LeanIn.Task.Cancel.isSet stop1.token)
  let res1 ← awaitHandle h1
  let cnt1 ← liftIO c1.get
  let dl1 ← liftIO d1.get
  liftIO do
    addField fields s!"tokFireWorker={fireW1}"
    addField fields s!"tokTokenSetAfter={tokenSet1}"
    emitBasic fields "tok" res1 cnt1 dl1.1 dl1.2
  let pendAfter1 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterAfter1 ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  let advStop ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO do
    addField fields s!"tokPendAfter={pendAfter1}"
    addField fields s!"tokWaiterAfter={waiterAfter1}"
    addField fields s!"tokAdvanceAfterStop={advStop}"
  liftIO (LeanIn.Task.Task.cancel stop1 push ())
  let _ ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  let cnt1Final ← liftIO c1.get
  liftIO (addField fields s!"tokCountFinal={cnt1Final}")
  let sn ← newStarted
  let cn ← liftIO (IO.mkRef (0 : Nat))
  let dn ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let hn ← armControlled sn cn dn receiver clock (controlsNo 64)
  awaitArmed hooks sn
  let pendN ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  liftIO (addField fields s!"tokNextPendWhileArmed={pendN}")
  let pNext : ByteArray := "udp14-token-next".toUTF8
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender pNext rAddr)
  let resN ← awaitHandle hn
  let cntN ← liftIO cn.get
  let dlN ← liftIO dn.get
  liftIO (emitData fields "tokNext" pNext sAddr resN cntN dlN.1 dlN.2)
  closePinnedQuiet receiver
  closePinnedQuiet sender
  let (receiver2, sender2) ← openPinnedPair
  let rAddr2 ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr receiver2)
  let sAddr2 ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr sender2)
  let cell2 ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token2 ← liftIO LeanIn.Task.Cancel.new
  let stop2 := LeanIn.Task.Task.mk cell2 token2
  let s2 ← newStarted
  let c2 ← liftIO (IO.mkRef (0 : Nat))
  let d2 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h2 ← armControlled s2 c2 d2 receiver2 clock (controlsStop 64 stop2)
  awaitArmed hooks s2
  let pend2 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiter2 ← liftIO (LeanIn.Task.Join.waiterCount stop2.cell)
  liftIO do
    addField fields s!"cellPendArmed={pend2}"
    addField fields s!"cellWaiterArmed={waiter2}"
  let cwRef ← liftIO (IO.mkRef (999999 : Nat))
  runOnLaneTo e 1 0 (do
    let w ← currentWorker
    liftIO do
      cwRef.set w
      LeanIn.Task.Join.resolveFirst stop2.cell push ())
  let fireW2 ← liftIO cwRef.get
  let tokenSet2 ← monadLift (LeanIn.Task.Cancel.isSet stop2.token)
  let res2 ← awaitHandle h2
  let cnt2 ← liftIO c2.get
  let dl2 ← liftIO d2.get
  liftIO do
    addField fields s!"cellFireWorker={fireW2}"
    addField fields s!"cellTokenSetAfter={tokenSet2}"
    emitBasic fields "cell" res2 cnt2 dl2.1 dl2.2
  let pendAfter2 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterAfter2 ← liftIO (LeanIn.Task.Join.waiterCount stop2.cell)
  liftIO do
    addField fields s!"cellPendAfter={pendAfter2}"
    addField fields s!"cellWaiterAfter={waiterAfter2}"
  let pLegacy : ByteArray := "udp14-cell-legacy".toUTF8
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender2 pLegacy rAddr2)
  let lcRef ← liftIO (IO.mkRef (0 : Nat))
  let ldRef ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let legacyRes ← directLegacy lcRef ldRef receiver2 64
  let ldw ← liftIO ldRef.get
  liftIO do
    emitLegacyRecv fields "cellLegacy" pLegacy sAddr2 legacyRes
    addField fields s!"cellLegacyWorker={ldw.1}"
    addField fields s!"cellLegacyTid={ldw.2}"
  let cnt2Final ← liftIO c2.get
  liftIO (addField fields s!"cellCountFinal={cnt2Final}")
  closePinnedQuiet receiver2
  closePinnedQuiet sender2

private def ud15Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  let push := LeanIn.Runtime.sharedPush e
  let (receiver, sender) ← openPinnedPair
  let ow ← currentWorker
  let ot ← currentTid
  let ftPair ← probeLane e 1
  liftIO (emitOwner fields ow ot ftPair.1 ftPair.2)
  let cell1 ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token1 ← liftIO LeanIn.Task.Cancel.new
  let stop1 := LeanIn.Task.Task.mk cell1 token1
  let s1 ← newStarted
  let c1 ← liftIO (IO.mkRef (0 : Nat))
  let d1 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h1 ← armControlled s1 c1 d1 receiver clock (controlsDeadlineStop 64 1000 stop1)
  awaitArmed hooks s1
  let pend1 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiter1 ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  liftIO do
    addField fields s!"parkedPendArmed={pend1}"
    addField fields s!"parkedWaiterArmed={waiter1}"
  let closeRes ← captureNet (LeanIn.Net.Udp.PinnedClient.close receiver)
  liftIO do
    match closeRes with
    | .ok () =>
        addField fields "closeResult=ok"
        addField fields "closeErrorKind=none"
    | .error err =>
        addField fields "closeResult=error"
        addField fields s!"closeErrorKind={netKind err}"
  let res1 ← awaitHandle h1
  let cnt1 ← liftIO c1.get
  let dl1 ← liftIO d1.get
  liftIO (emitBasic fields "parked" res1 cnt1 dl1.1 dl1.2)
  let pendAfter1 ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterAfter1 ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  let advAfter ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  liftIO do
    addField fields s!"parkedPendAfter={pendAfter1}"
    addField fields s!"parkedWaiterAfter={waiterAfter1}"
    addField fields s!"parkedAdvanceAfter={advAfter}"
  liftIO (LeanIn.Task.Task.cancel stop1 push ())
  let _ ← liftIO (LeanIn.Runtime.HarnessClock.advance hc)
  let cnt1Late ← liftIO c1.get
  let pendLate ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let waiterLate ← liftIO (LeanIn.Task.Join.waiterCount stop1.cell)
  liftIO do
    addField fields s!"parkedCountAfterLate={cnt1Late}"
    addField fields s!"parkedPendAfterLate={pendLate}"
    addField fields s!"parkedWaiterAfterLate={waiterLate}"
  let cell2 ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token2 ← liftIO LeanIn.Task.Cancel.new
  let stop2 := LeanIn.Task.Task.mk cell2 token2
  let ccRef ← liftIO (IO.mkRef (0 : Nat))
  let cdRef ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let res2 ← directRecv ccRef cdRef receiver clock (controlsDeadlineStop 64 1000 stop2)
  let cc ← liftIO ccRef.get
  let cd ← liftIO cdRef.get
  liftIO (emitBasic fields "closedControlled" res2 cc cd.1 cd.2)
  let ccPend ← liftIO (LeanIn.Runtime.HarnessClock.pending hc)
  let ccWaiter ← liftIO (LeanIn.Task.Join.waiterCount stop2.cell)
  liftIO do
    addField fields s!"closedControlledPendAfter={ccPend}"
    addField fields s!"closedControlledWaiterAfter={ccWaiter}"
  let lcRef ← liftIO (IO.mkRef (0 : Nat))
  let ldRef ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let res3 ← directLegacy lcRef ldRef receiver 64
  let ldw ← liftIO ldRef.get
  liftIO do
    match res3 with
    | .ok _ =>
        addField fields "closedLegacyOutcome=ok"
        addField fields "closedLegacyErrorKind=none"
    | .error err =>
        addField fields "closedLegacyOutcome=error"
        addField fields s!"closedLegacyErrorKind={netKind err}"
    addField fields s!"closedLegacyDeliverWorker={ldw.1}"
    addField fields s!"closedLegacyDeliverTid={ldw.2}"
  closePinnedQuiet receiver
  closePinnedQuiet sender
  let (receiver2, sender2) ← openPinnedPair
  let s2 ← newStarted
  let c2 ← liftIO (IO.mkRef (0 : Nat))
  let d2 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h2 ← armLegacy s2 c2 d2 receiver2 64
  awaitArmed hooks s2
  let closeRes2 ← captureNet (LeanIn.Net.Udp.PinnedClient.close receiver2)
  liftIO do
    match closeRes2 with
    | .ok () =>
        addField fields "legacyCloseResult=ok"
        addField fields "legacyCloseCallErrorKind=none"
    | .error err =>
        addField fields "legacyCloseResult=error"
        addField fields s!"legacyCloseCallErrorKind={netKind err}"
  let res4 ← awaitHandle h2
  let cnt4 ← liftIO c2.get
  let dl4 ← liftIO d2.get
  liftIO do
    match res4 with
    | .ok none =>
        addField fields "legacyCloseRecv=none"
        addField fields "legacyCloseFailureVoice=none"
        addField fields "legacyCloseErrorKind=none"
    | .ok (some _) =>
        addField fields "legacyCloseRecv=some"
        addField fields "legacyCloseFailureVoice=none"
        addField fields "legacyCloseErrorKind=none"
    | .error err =>
        addField fields "legacyCloseRecv=error"
        addField fields s!"legacyCloseFailureVoice={netText err}"
        addField fields s!"legacyCloseErrorKind={netKind err}"
    addField fields s!"legacyCloseCount={cnt4}"
    addField fields s!"legacyCloseDeliverWorker={dl4.1}"
    addField fields s!"legacyCloseDeliverTid={dl4.2}"
  closePinnedQuiet receiver2
  closePinnedQuiet sender2

private def ud16Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  let (receiver, sender) ← openPinnedPair
  let rAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr sender)
  let ow ← currentWorker
  let ot ← currentTid
  let ftPair ← probeLane e 1
  liftIO (emitOwner fields ow ot ftPair.1 ftPair.2)
  let s1 ← newStarted
  let c1 ← liftIO (IO.mkRef (0 : Nat))
  let d1 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h1 ← armControlled s1 c1 d1 receiver clock (controlsNo 64)
  awaitArmed hooks s1
  let c1Before ← liftIO c1.get
  liftIO (addField fields s!"firstCountBeforeProbe={c1Before}")
  let c2 ← liftIO (IO.mkRef (0 : Nat))
  let d2 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let res2 ← directRecv c2 d2 receiver clock (controlsNo 64)
  let cnt2 ← liftIO c2.get
  let dl2 ← liftIO d2.get
  liftIO (emitBasic fields "secondControlled" res2 cnt2 dl2.1 dl2.2)
  let c3 ← liftIO (IO.mkRef (0 : Nat))
  let d3 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let res3 ← directLegacy c3 d3 receiver 64
  let cnt3 ← liftIO c3.get
  let dl3 ← liftIO d3.get
  liftIO do
    match res3 with
    | .ok _ =>
        addField fields "legacyWhileControlledOutcome=ok"
        addField fields "legacyWhileControlledErrorKind=none"
    | .error err =>
        addField fields "legacyWhileControlledOutcome=error"
        addField fields s!"legacyWhileControlledErrorKind={netKind err}"
    addField fields s!"legacyWhileControlledCount={cnt3}"
    addField fields s!"legacyWhileControlledDeliverWorker={dl3.1}"
    addField fields s!"legacyWhileControlledDeliverTid={dl3.2}"
  let pFirst : ByteArray := "udp16-controlled-first".toUTF8
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender pFirst rAddr)
  let res1 ← awaitHandle h1
  let cnt1 ← liftIO c1.get
  let dl1 ← liftIO d1.get
  liftIO (emitData fields "first" pFirst sAddr res1 cnt1 dl1.1 dl1.2)
  closePinnedQuiet receiver
  closePinnedQuiet sender
  let (receiver2, sender2) ← openPinnedPair
  let rAddr2 ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr receiver2)
  let sAddr2 ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr sender2)
  let s2 ← newStarted
  let lc ← liftIO (IO.mkRef (0 : Nat))
  let ld ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let hLegacy ← armLegacy s2 lc ld receiver2 64
  awaitArmed hooks s2
  let cC ← liftIO (IO.mkRef (0 : Nat))
  let dC ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let resC ← directRecv cC dC receiver2 clock (controlsNo 64)
  let cntC ← liftIO cC.get
  let dlC ← liftIO dC.get
  liftIO (emitBasic fields "controlledWhileLegacy" resC cntC dlC.1 dlC.2)
  let pLegacy : ByteArray := "udp16-legacy-first".toUTF8
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender2 pLegacy rAddr2)
  let resL ← awaitHandle hLegacy
  let cntL ← liftIO lc.get
  let dlL ← liftIO ld.get
  liftIO do
    emitLegacyRecv fields "legacy" pLegacy sAddr2 resL
    addField fields s!"legacyCount={cntL}"
    addField fields s!"legacyDeliverWorker={dlL.1}"
    addField fields s!"legacyDeliverTid={dlL.2}"
  closePinnedQuiet receiver2
  closePinnedQuiet sender2

private def ud17AttemptBody {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (receiver sender : LeanIn.Net.Udp.PinnedClient) (clock : LeanIn.Runtime.Clock)
    (attemptPayload : ByteArray) (receiverAddr : Std.Net.SocketAddress)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let lane ← currentWorker
  let tid ← currentTid
  liftIO do
    addField fields s!"attemptWorker={lane}"
    addField fields s!"attemptTid={tid}"
  let withRes ← captureNet
    (LeanIn.Net.Udp.PinnedClient.recvFromWith? receiver clock (controlsNo 64))
  liftIO do
    match withRes with
    | .ok _ =>
        addField fields "withRefusalOutcome=ok"
        addField fields "withRefusalErrorKind=none"
        addField fields "withRefusalVoice=none"
    | .error err =>
        addField fields "withRefusalOutcome=error"
        addField fields s!"withRefusalErrorKind={netKind err}"
        addField fields s!"withRefusalVoice={netText err}"
  let recvRes ← captureNet (LeanIn.Net.Udp.PinnedClient.recvFrom receiver 64)
  liftIO do
    match recvRes with
    | .ok _ =>
        addField fields "recvRefusalOutcome=ok"
        addField fields "recvRefusalErrorKind=none"
        addField fields "recvRefusalVoice=none"
    | .error err =>
        addField fields "recvRefusalOutcome=error"
        addField fields s!"recvRefusalErrorKind={netKind err}"
        addField fields s!"recvRefusalVoice={netText err}"
  let sendRes ← captureNet
    (LeanIn.Net.Udp.PinnedClient.sendTo sender attemptPayload receiverAddr)
  liftIO do
    match sendRes with
    | .ok () =>
        addField fields "sendRefusalOutcome=ok"
        addField fields "sendRefusalErrorKind=none"
        addField fields "sendRefusalVoice=none"
    | .error err =>
        addField fields "sendRefusalOutcome=error"
        addField fields s!"sendRefusalErrorKind={netKind err}"
        addField fields s!"sendRefusalVoice={netText err}"
  let closeRes ← captureNet (LeanIn.Net.Udp.PinnedClient.close receiver)
  liftIO do
    match closeRes with
    | .ok () =>
        addField fields "closeRefusalOutcome=ok"
        addField fields "closeRefusalErrorKind=none"
        addField fields "closeRefusalVoice=none"
    | .error err =>
        addField fields "closeRefusalOutcome=error"
        addField fields s!"closeRefusalErrorKind={netKind err}"
        addField fields s!"closeRefusalVoice={netText err}"

private def ud17ClosedAttemptBody {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (receiver : LeanIn.Net.Udp.PinnedClient) (clock : LeanIn.Runtime.Clock)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let lane ← currentWorker
  liftIO (addField fields s!"closedWithAttemptWorker={lane}")
  let res ← captureNet
    (LeanIn.Net.Udp.PinnedClient.recvFromWith? receiver clock (controlsNo 64))
  liftIO do
    match res with
    | .ok _ =>
        addField fields "closedWithRefusalOutcome=ok"
        addField fields "closedWithRefusalErrorKind=none"
        addField fields "closedWithRefusalVoice=none"
    | .error err =>
        addField fields "closedWithRefusalOutcome=error"
        addField fields s!"closedWithRefusalErrorKind={netKind err}"
        addField fields s!"closedWithRefusalVoice={netText err}"

private def ud17Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  let (receiver, sender) ← openPinnedPair
  let rAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr sender)
  let pAttempt : ByteArray := "udp17-offowner-attempt".toUTF8
  let pControl : ByteArray := "udp17-owner-control".toUTF8
  let ow ← currentWorker
  let ot ← currentTid
  let ftPair ← probeLane e 1
  liftIO do
    emitOwner fields ow ot ftPair.1 ftPair.2
    addField fields s!"attemptPayloadHex={hexBytes pAttempt}"
    addField fields s!"attemptPayloadLen={pAttempt.size}"
  let s1 ← newStarted
  let c1 ← liftIO (IO.mkRef (0 : Nat))
  let d1 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h1 ← armControlled s1 c1 d1 receiver clock (controlsNo 64)
  awaitArmed hooks s1
  let before ← liftIO c1.get
  liftIO (addField fields s!"ownerParkedCountBefore={before}")
  runOnLaneTo e 1 0 (ud17AttemptBody e receiver sender clock pAttempt rAddr fields)
  let after ← liftIO c1.get
  liftIO (addField fields s!"ownerParkedCountAfter={after}")
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender pControl rAddr)
  let res1 ← awaitHandle h1
  let cnt1 ← liftIO c1.get
  let dl1 ← liftIO d1.get
  liftIO (emitData fields "control" pControl sAddr res1 cnt1 dl1.1 dl1.2)
  let closeRes ← captureNet (LeanIn.Net.Udp.PinnedClient.close receiver)
  liftIO do
    match closeRes with
    | .ok () =>
        addField fields "ownerCloseOutcome=ok"
        addField fields "ownerCloseErrorKind=none"
    | .error err =>
        addField fields "ownerCloseOutcome=error"
        addField fields s!"ownerCloseErrorKind={netKind err}"
  runOnLaneTo e 1 0 (ud17ClosedAttemptBody e receiver clock fields)
  closePinnedQuiet sender

private def ud18Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let liveHooks ← liftIO LeanIn.Runtime.Hooks.new
  let liveClock := LeanIn.Runtime.Clock.live liveHooks
  let (receiver, sender) ← openPinnedPair
  let rAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr receiver)
  let sAddr ← liftIO (LeanIn.Net.Udp.PinnedClient.localAddr sender)
  let ow ← currentWorker
  let ot ← currentTid
  let ftPair ← probeLane e 1
  liftIO (emitOwner fields ow ot ftPair.1 ftPair.2)
  let s1 ← newStarted
  let c1 ← liftIO (IO.mkRef (0 : Nat))
  let d1 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let h1 ← armControlled s1 c1 d1 receiver liveClock (controlsDeadline 64 50)
  awaitArmed liveHooks s1
  let res1 ← awaitHandle h1
  let cnt1 ← liftIO c1.get
  let dl1 ← liftIO d1.get
  liftIO (emitBasic fields "live" res1 cnt1 dl1.1 dl1.2)
  let pPost : ByteArray := "udp18-post-deadline".toUTF8
  let _ ← netIO (LeanIn.Net.Udp.PinnedClient.sendTo sender pPost rAddr)
  let c2 ← liftIO (IO.mkRef (0 : Nat))
  let d2 ← liftIO (IO.mkRef ((999999 : Nat), (0 : Nat)))
  let res2 ← directRecv c2 d2 receiver liveClock (controlsNo 64)
  let cnt2 ← liftIO c2.get
  let dl2 ← liftIO d2.get
  liftIO (emitData fields "post" pPost sAddr res2 cnt2 dl2.1 dl2.2)
  closePinnedQuiet receiver
  closePinnedQuiet sender

private def dispatch (id : String) (e : LeanIn.Runtime.Executor 256)
    (hc : LeanIn.Runtime.HarnessClock) (hooks : LeanIn.Runtime.Hooks)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  match id with
  | "UD11" => ud11Program e hc hooks fields
  | "UD12" => ud12Program e hc hooks fields
  | "UD13" => ud13Program e hc hooks fields
  | "UD14" => ud14Program e hc hooks fields
  | "UD15" => ud15Program e hc hooks fields
  | "UD16" => ud16Program e hc hooks fields
  | "UD17" => ud17Program e hc hooks fields
  | "UD18" => ud18Program e hc hooks fields
  | _ => pure ()

end UdpPinnedControlledContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "UD11" | "UD12" | "UD13" | "UD14" | "UD15" | "UD16" | "UD17" | "UD18" =>
          let e : LeanIn.Runtime.Executor 256 ←
            LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
          let carriers ← LeanIn.Runtime.startCarriers e 2
          let fields ← IO.mkRef ([] : List String)
          let failureRef ← IO.mkRef ("none" : String)
          let hc ← LeanIn.Runtime.HarnessClock.new
          let hooks ← LeanIn.Runtime.Hooks.new
          let done ← UdpPinnedControlledContract.Latch.new
          let guarded : LeanIn.Task.EAsync IO.Error Unit := do
            try
              UdpPinnedControlledContract.dispatch id e hc hooks fields
            catch err =>
              UdpPinnedControlledContract.liftIO (failureRef.set (UdpPinnedControlledContract.errorText err))
            UdpPinnedControlledContract.liftIO done.signal
          let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
          done.wait
          UdpPinnedControlledContract.stopJoin fields carriers
          let fs ← fields.get
          let failure ← failureRef.get
          let sep := if fs.isEmpty then "" else "|"
          UdpPinnedControlledContract.say
            s!"record:udp|case={id}|failureVoice={failure}{sep}{String.intercalate "|" fs}"
          return 0
      | _ =>
          IO.eprintln "usage: udpPinnedControlledContract <UD11|UD12|UD13|UD14|UD15|UD16|UD17|UD18>"
          return 2
  | _ =>
      IO.eprintln "usage: udpPinnedControlledContract <UD11|UD12|UD13|UD14|UD15|UD16|UD17|UD18>"
      return 2
LEAN
}

build_pinned_controlled_driver() {
  local id="$1"
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local found=0 obj
  bounded_build lake build tcpClient >"$tmp/pctl-build.log" 2>&1 ||
    setup_error "the tcpClient target did not build" "$(tail -n 20 "$tmp/pctl-build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/pctl-dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/pctl-dynlib.log")"
  bounded_build lake build LeanIn.Net.Udp >"$tmp/pctl-udp-build.log" 2>&1 ||
    setup_error "the LeanIn.Net.Udp module did not build" "$(tail -n 20 "$tmp/pctl-udp-build.log")"
  legacy_pinned_route_probe "$id"
  pinned_controlled_route_probe "$id"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/pctl-link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  bounded_build lake build LeanIn.Net.Udp:o tcpClient >"$tmp/pctl-objects.log" 2>&1 ||
    setup_error "the LeanIn.Net.Udp link object did not build" "$(tail -n 20 "$tmp/pctl-objects.log")"
  local -a link_extra=()
  for obj in "$repo_root"/.lake/build/ir/LeanIn/Net/Udp*.c.o.export; do
    [ -e "$obj" ] || continue
    found=1
    link_extra+=("$obj")
  done
  [ "$found" -eq 1 ] ||
    setup_error "the UDP module built no link object" \
      "expected $repo_root/.lake/build/ir/LeanIn/Net/Udp.c.o.export"
  pinned_controlled_driver_source "$tmp/UdpPinnedControlledDriver.lean"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/UdpPinnedControlledDriver.c" \
    <"$tmp/UdpPinnedControlledDriver.lean" >"$tmp/pctl-driver-lean.log" 2>&1
  local rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the pinned controlled driver compile" "$(tail -n 10 "$tmp/pctl-driver-lean.log")"
  if [ "$rc" -ne 0 ]; then
    sed -n '1,100p' "$tmp/pctl-driver-lean.log" >&2
    then_failed "the pinned controlled driver did not elaborate against the public route the probe accepted"
  fi
  [ -s "$tmp/UdpPinnedControlledDriver.c" ] || setup_error "the driver produced no C output" "$tmp/UdpPinnedControlledDriver.c is empty"
  bounded_build lake env leanc -o "$tmp/udpPinnedControlledDriver" "$tmp/UdpPinnedControlledDriver.c" "${link_extra[@]}" \
    "@$tmp/pctl-link.rsp" >"$tmp/pctl-driver-link.log" 2>&1 ||
    setup_error "the pinned controlled driver did not link" "$(tail -n 20 "$tmp/pctl-driver-link.log")"
  [ -x "$tmp/udpPinnedControlledDriver" ] ||
    setup_error "the pinned controlled driver was not produced" "expected $tmp/udpPinnedControlledDriver to be executable"
}

run_pinned_controlled_driver() {
  local id="$1" out rc=0 errfile
  errfile="$tmp/${id}.pctl.err"
  out="$(bounded "$tmp/udpPinnedControlledDriver" "$id" 2>"$errfile")" || rc=$?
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

ud11_detector_control() {
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3 || hex_len_ok "abc" 2; then
    setup_error "UD11 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD11 detector control: hex_equal_ok control failed"
  fi
  if ! prefix_ok "abcdef01" "abcd" || prefix_ok "abcdef01" "abce"; then
    setup_error "UD11 detector control: prefix_ok control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD11 detector control: field_is_false control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD11 detector control: field_is_true control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD11 detector control: field_is_none control failed"
  fi
  if ! is_decimal 0 || is_decimal "-1" || is_decimal "1x"; then
    setup_error "UD11 detector control: is_decimal control failed"
  fi
  if ! tid_ok 12345 || tid_ok 0 || tid_ok "-1" || tid_ok "12x" || tid_ok ""; then
    setup_error "UD11 detector control: tid_ok control failed"
  fi
  if ! net_ok_outcome ok none || net_ok_outcome error none || net_ok_outcome ok closed; then
    setup_error "UD11 detector control: net_ok_outcome control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD11 detector control: settlement_count_ok control failed"
  fi
}

ud12_detector_control() {
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD12 detector control: net_ok_outcome control failed"
  fi
  if ! net_error_outcome deadline error deadline || net_error_outcome deadline ok none ||
    net_error_outcome deadline error cancelled; then
    setup_error "UD12 detector control: net_error_outcome deadline control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD12 detector control: settlement_count_ok control failed"
  fi
  if ! pending_armed_ok 1 || pending_armed_ok 0 || pending_armed_ok 2; then
    setup_error "UD12 detector control: pending_armed_ok control failed"
  fi
  if ! pending_zero_ok 0 || pending_zero_ok 1; then
    setup_error "UD12 detector control: pending_zero_ok control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD12 detector control: field_is_true control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD12 detector control: field_is_false control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD12 detector control: field_is_none control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD12 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD12 detector control: hex_equal_ok control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD12 detector control: is_decimal control failed"
  fi
  if ! tid_ok 12345 || tid_ok 0 || tid_ok "1x"; then
    setup_error "UD12 detector control: tid_ok control failed"
  fi
}

ud13_detector_control() {
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD13 detector control: net_ok_outcome control failed"
  fi
  if ! net_error_outcome deadline error deadline || net_error_outcome deadline error cancelled ||
    net_error_outcome deadline ok none; then
    setup_error "UD13 detector control: net_error_outcome deadline control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD13 detector control: settlement_count_ok control failed"
  fi
  if ! pending_armed_ok 1 || pending_armed_ok 0 || pending_armed_ok 2; then
    setup_error "UD13 detector control: pending_armed_ok control failed"
  fi
  if ! pending_zero_ok 0 || pending_zero_ok 1; then
    setup_error "UD13 detector control: pending_zero_ok control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD13 detector control: field_is_true control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD13 detector control: field_is_false control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD13 detector control: field_is_none control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD13 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD13 detector control: hex_equal_ok control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD13 detector control: is_decimal control failed"
  fi
  if ! tid_ok 12345 || tid_ok 0 || tid_ok "1x"; then
    setup_error "UD13 detector control: tid_ok control failed"
  fi
}

check_ud11() {
  local failureVoice ownerWorker ownerTid foreignLane foreignTid
  local exactOutcome exactErrorKind exactCount exactDeliverWorker exactDeliverTid
  local exactSentHex exactSentLen exactPayloadHex exactPayloadLen exactSrcHost exactSrcPort
  local exactSenderHost exactSenderPort exactDatagramSize exactTruncated
  local sliceMaxSize sliceOutcome sliceErrorKind sliceCount sliceDeliverWorker sliceDeliverTid
  local sliceSentHex sliceSentLen slicePayloadHex slicePayloadLen sliceSrcHost sliceSrcPort
  local sliceSenderHost sliceSenderPort sliceDatagramSize sliceTruncated value
  ud11_detector_control
  build_pinned_controlled_driver UD11
  run_pinned_controlled_driver UD11
  parse_record "$REC" "record:udp|case=UD11|" "the UD11 record"
  require_no_failure "the UD11 record"
  require_all_fields "the UD11 record" failureVoice ownerWorker ownerTid foreignLane foreignTid \
    exactOutcome exactErrorKind exactCount exactDeliverWorker exactDeliverTid exactSentPayloadHex \
    exactSentPayloadLen exactPayloadHex exactPayloadLen exactSrcHost exactSrcPort exactSenderHost \
    exactSenderPort exactDatagramSize exactTruncated sliceMaxSize sliceOutcome sliceErrorKind sliceCount \
    sliceDeliverWorker sliceDeliverTid sliceSentPayloadHex sliceSentPayloadLen slicePayloadHex \
    slicePayloadLen sliceSrcHost sliceSrcPort sliceSenderHost sliceSenderPort sliceDatagramSize sliceTruncated
  bound_field failureVoice failureVoice "the UD11 record"
  field_is_none "$failureVoice" || then_failed "UD11 Then: failureVoice=[$failureVoice], expected none"
  bound_field ownerWorker ownerWorker "the UD11 record"
  bound_field ownerTid ownerTid "the UD11 record"
  bound_field foreignLane foreignLane "the UD11 record"
  bound_field foreignTid foreignTid "the UD11 record"
  for value in ownerWorker foreignLane; do
    is_decimal "${!value}" || then_failed "UD11 Then: $value=${!value} is not a decimal worker index"
  done
  [ "$ownerWorker" = 0 ] || then_failed "UD11 Then: ownerWorker=[$ownerWorker], expected 0"
  [ "$foreignLane" = 1 ] || then_failed "UD11 Then: foreignLane=[$foreignLane], expected 1"
  tid_ok "$ownerTid" || then_failed "UD11 Then: ownerTid=[$ownerTid] is not a nonzero decimal TID"
  tid_ok "$foreignTid" || then_failed "UD11 Then: foreignTid=[$foreignTid] is not a nonzero decimal TID"
  [ "$ownerTid" != "$foreignTid" ] || then_failed "UD11 Then: ownerTid=[$ownerTid] equals foreignTid=[$foreignTid]"
  bound_field exactOutcome exactOutcome "the UD11 record"
  bound_field exactErrorKind exactErrorKind "the UD11 record"
  bound_field exactCount exactCount "the UD11 record"
  bound_field exactDeliverWorker exactDeliverWorker "the UD11 record"
  bound_field exactDeliverTid exactDeliverTid "the UD11 record"
  bound_field exactSentHex exactSentPayloadHex "the UD11 record"
  bound_field exactSentLen exactSentPayloadLen "the UD11 record"
  bound_field exactPayloadHex exactPayloadHex "the UD11 record"
  bound_field exactPayloadLen exactPayloadLen "the UD11 record"
  bound_field exactSrcHost exactSrcHost "the UD11 record"
  bound_field exactSrcPort exactSrcPort "the UD11 record"
  bound_field exactSenderHost exactSenderHost "the UD11 record"
  bound_field exactSenderPort exactSenderPort "the UD11 record"
  bound_field exactDatagramSize exactDatagramSize "the UD11 record"
  bound_field exactTruncated exactTruncated "the UD11 record"
  net_ok_outcome "$exactOutcome" "$exactErrorKind" ||
    then_failed "UD11 Then: exact controlled receive was not ok/none (outcome=$exactOutcome errorKind=$exactErrorKind)"
  settlement_count_ok "$exactCount" || then_failed "UD11 Then: exactCount=[$exactCount], expected 1"
  is_decimal "$exactDeliverWorker" || then_failed "UD11 Then: exactDeliverWorker=[$exactDeliverWorker] is not decimal"
  [ "$exactDeliverWorker" = 0 ] || then_failed "UD11 Then: exactDeliverWorker=[$exactDeliverWorker], expected 0"
  [ "$exactDeliverWorker" = "$ownerWorker" ] ||
    then_failed "UD11 Then: exactDeliverWorker=[$exactDeliverWorker] is not ownerWorker=[$ownerWorker]"
  tid_ok "$exactDeliverTid" || then_failed "UD11 Then: exactDeliverTid=[$exactDeliverTid] is not a nonzero decimal TID"
  [ "$exactDeliverTid" = "$ownerTid" ] ||
    then_failed "UD11 Then: exactDeliverTid=[$exactDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$exactDeliverTid" != "$foreignTid" ] ||
    then_failed "UD11 Then: exactDeliverTid=[$exactDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$exactSentHex" "$exactSentLen" "UD11 exact sent payload"
  assert_hex_len "$exactPayloadHex" "$exactPayloadLen" "UD11 exact received payload"
  hex_equal_ok "$exactPayloadHex" "$exactSentHex" || then_failed "UD11 Then: exactPayloadHex does not equal exactSentPayloadHex"
  [ "$exactPayloadLen" = "$exactSentLen" ] ||
    then_failed "UD11 Then: exactPayloadLen=$exactPayloadLen, expected $exactSentLen"
  field_is_false "$exactTruncated" || then_failed "UD11 Then: exactTruncated=$exactTruncated, expected false"
  is_decimal "$exactDatagramSize" || then_failed "UD11 Then: exactDatagramSize=$exactDatagramSize is not decimal"
  [ "$exactDatagramSize" = "$exactPayloadLen" ] ||
    then_failed "UD11 Then: exactDatagramSize=$exactDatagramSize, expected $exactPayloadLen"
  [ "$exactSrcHost" = "$exactSenderHost" ] ||
    then_failed "UD11 Then: exact source host [$exactSrcHost] is not sender host [$exactSenderHost]"
  [ "$exactSrcPort" = "$exactSenderPort" ] ||
    then_failed "UD11 Then: exact source port [$exactSrcPort] is not sender port [$exactSenderPort]"
  [ "$exactSenderHost" = "127.0.0.1" ] || then_failed "UD11 Then: exactSenderHost=[$exactSenderHost], expected 127.0.0.1"
  is_decimal "$exactSenderPort" || then_failed "UD11 Then: exactSenderPort=[$exactSenderPort] is not decimal"
  bound_field sliceMaxSize sliceMaxSize "the UD11 record"
  bound_field sliceOutcome sliceOutcome "the UD11 record"
  bound_field sliceErrorKind sliceErrorKind "the UD11 record"
  bound_field sliceCount sliceCount "the UD11 record"
  bound_field sliceDeliverWorker sliceDeliverWorker "the UD11 record"
  bound_field sliceDeliverTid sliceDeliverTid "the UD11 record"
  bound_field sliceSentHex sliceSentPayloadHex "the UD11 record"
  bound_field sliceSentLen sliceSentPayloadLen "the UD11 record"
  bound_field slicePayloadHex slicePayloadHex "the UD11 record"
  bound_field slicePayloadLen slicePayloadLen "the UD11 record"
  bound_field sliceSrcHost sliceSrcHost "the UD11 record"
  bound_field sliceSrcPort sliceSrcPort "the UD11 record"
  bound_field sliceSenderHost sliceSenderHost "the UD11 record"
  bound_field sliceSenderPort sliceSenderPort "the UD11 record"
  bound_field sliceDatagramSize sliceDatagramSize "the UD11 record"
  bound_field sliceTruncated sliceTruncated "the UD11 record"
  net_ok_outcome "$sliceOutcome" "$sliceErrorKind" ||
    then_failed "UD11 Then: slice controlled receive was not ok/none (outcome=$sliceOutcome errorKind=$sliceErrorKind)"
  settlement_count_ok "$sliceCount" || then_failed "UD11 Then: sliceCount=[$sliceCount], expected 1"
  is_decimal "$sliceDeliverWorker" || then_failed "UD11 Then: sliceDeliverWorker=[$sliceDeliverWorker] is not decimal"
  [ "$sliceDeliverWorker" = 0 ] || then_failed "UD11 Then: sliceDeliverWorker=[$sliceDeliverWorker], expected 0"
  [ "$sliceDeliverWorker" = "$ownerWorker" ] ||
    then_failed "UD11 Then: sliceDeliverWorker=[$sliceDeliverWorker] is not ownerWorker=[$ownerWorker]"
  tid_ok "$sliceDeliverTid" || then_failed "UD11 Then: sliceDeliverTid=[$sliceDeliverTid] is not a nonzero decimal TID"
  [ "$sliceDeliverTid" = "$ownerTid" ] ||
    then_failed "UD11 Then: sliceDeliverTid=[$sliceDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$sliceDeliverTid" != "$foreignTid" ] ||
    then_failed "UD11 Then: sliceDeliverTid=[$sliceDeliverTid] equals foreignTid=[$foreignTid]"
  for value in sliceMaxSize sliceSentLen slicePayloadLen sliceDatagramSize; do
    is_decimal "${!value}" || then_failed "UD11 Then: $value=${!value} is not a decimal byte count"
  done
  [ "$sliceMaxSize" = 8 ] || then_failed "UD11 Then: sliceMaxSize=[$sliceMaxSize], expected 8"
  [ "$sliceSentLen" = 40 ] || then_failed "UD11 Then: sliceSentPayloadLen=[$sliceSentLen], expected 40"
  assert_hex_len "$sliceSentHex" "$sliceSentLen" "UD11 slice sent payload"
  assert_hex_len "$slicePayloadHex" "$slicePayloadLen" "UD11 slice received payload"
  [ "$sliceSentLen" -gt "$sliceMaxSize" ] ||
    then_failed "UD11 Then: sliceSentPayloadLen=$sliceSentLen is not larger than sliceMaxSize=$sliceMaxSize"
  [ "$slicePayloadLen" = "$sliceMaxSize" ] ||
    then_failed "UD11 Then: slicePayloadLen=$slicePayloadLen, expected $sliceMaxSize"
  prefix_ok "$sliceSentHex" "$slicePayloadHex" || then_failed "UD11 Then: slicePayloadHex is not the prefix of sliceSentPayloadHex"
  field_is_true "$sliceTruncated" || then_failed "UD11 Then: sliceTruncated=$sliceTruncated, expected true"
  [ "$sliceDatagramSize" = "$sliceSentLen" ] ||
    then_failed "UD11 Then: sliceDatagramSize=$sliceDatagramSize, expected $sliceSentLen"
  [ "$sliceDatagramSize" -gt "$sliceMaxSize" ] ||
    then_failed "UD11 Then: sliceDatagramSize=$sliceDatagramSize is not larger than $sliceMaxSize"
  [ "$sliceSrcHost" = "$sliceSenderHost" ] ||
    then_failed "UD11 Then: slice source host [$sliceSrcHost] is not sender host [$sliceSenderHost]"
  [ "$sliceSrcPort" = "$sliceSenderPort" ] ||
    then_failed "UD11 Then: slice source port [$sliceSrcPort] is not sender port [$sliceSenderPort]"
  [ "$sliceSenderHost" = "127.0.0.1" ] || then_failed "UD11 Then: sliceSenderHost=[$sliceSenderHost], expected 127.0.0.1"
  is_decimal "$sliceSenderPort" || then_failed "UD11 Then: sliceSenderPort=[$sliceSenderPort] is not decimal"
  note "UD11|ok|owner=$ownerWorker|exact=$exactPayloadLen|slice=$slicePayloadLen/$sliceDatagramSize"
}

check_ud12() {
  local failureVoice ownerWorker ownerTid foreignLane foreignTid hHost hPort parkedPendArmed
  local directSendOutcome directSendErrorKind directSendWorker directSendTid directSentHex directSentLen
  local directRecvOutcome directRecvErrorKind directRecvCount directRecvDeliverWorker directRecvDeliverTid
  local directRecvPayloadHex directRecvPayloadLen directRecvSrcHost directRecvSrcPort directRecvSenderHost
  local directRecvSenderPort directRecvDatagramSize directRecvTruncated parkedCountBeforeDeadline
  local deadlineAdvance deadlineOutcome deadlineErrorKind deadlineCount deadlineDeliverWorker deadlineDeliverTid
  local deadlinePendAfter deadlineAdvanceAfter timerFireTid commandWorker commandTid timerSendOutcome
  local timerSendErrorKind timerSentHex timerSentLen timerAdvance receiveCountFinal
  local timerRecvOutcome timerRecvErrorKind timerRecvCount timerRecvDeliverWorker timerRecvDeliverTid
  local timerRecvPayloadHex timerRecvPayloadLen timerRecvSrcHost timerRecvSrcPort timerRecvSenderHost
  local timerRecvSenderPort timerRecvDatagramSize timerRecvTruncated value
  ud12_detector_control
  build_pinned_controlled_driver UD12
  run_pinned_controlled_driver UD12
  parse_record "$REC" "record:udp|case=UD12|" "the UD12 record"
  require_no_failure "the UD12 record"
  require_all_fields "the UD12 record" failureVoice ownerWorker ownerTid foreignLane foreignTid hHost hPort \
    parkedPendArmed directSendOutcome directSendErrorKind directSendWorker directSendTid directSentPayloadHex \
    directSentPayloadLen directRecvOutcome directRecvErrorKind directRecvCount directRecvDeliverWorker \
    directRecvDeliverTid directRecvPayloadHex directRecvPayloadLen directRecvSrcHost directRecvSrcPort \
    directRecvSenderHost directRecvSenderPort directRecvDatagramSize directRecvTruncated \
    parkedCountBeforeDeadline deadlineAdvance deadlineOutcome deadlineErrorKind deadlineCount \
    deadlineDeliverWorker deadlineDeliverTid deadlinePendAfter deadlineAdvanceAfter timerFireTid commandWorker \
    commandTid timerSendOutcome timerSendErrorKind timerSentPayloadHex timerSentPayloadLen timerAdvance \
    receiveCountFinal timerRecvOutcome timerRecvErrorKind timerRecvCount timerRecvDeliverWorker \
    timerRecvDeliverTid timerRecvPayloadHex timerRecvPayloadLen timerRecvSrcHost timerRecvSrcPort \
    timerRecvSenderHost timerRecvSenderPort timerRecvDatagramSize timerRecvTruncated
  bound_field failureVoice failureVoice "the UD12 record"
  field_is_none "$failureVoice" || then_failed "UD12 Then: failureVoice=[$failureVoice], expected none"
  bound_field ownerWorker ownerWorker "the UD12 record"
  bound_field ownerTid ownerTid "the UD12 record"
  bound_field foreignLane foreignLane "the UD12 record"
  bound_field foreignTid foreignTid "the UD12 record"
  for value in ownerWorker foreignLane; do
    is_decimal "${!value}" || then_failed "UD12 Then: $value=${!value} is not a decimal worker index"
  done
  [ "$ownerWorker" = 0 ] || then_failed "UD12 Then: ownerWorker=[$ownerWorker], expected 0"
  [ "$foreignLane" = 1 ] || then_failed "UD12 Then: foreignLane=[$foreignLane], expected 1"
  tid_ok "$ownerTid" || then_failed "UD12 Then: ownerTid=[$ownerTid] is not a nonzero decimal TID"
  tid_ok "$foreignTid" || then_failed "UD12 Then: foreignTid=[$foreignTid] is not a nonzero decimal TID"
  [ "$ownerTid" != "$foreignTid" ] || then_failed "UD12 Then: ownerTid=[$ownerTid] equals foreignTid=[$foreignTid]"
  bound_field hHost hHost "the UD12 record"
  bound_field hPort hPort "the UD12 record"
  [ "$hHost" = "127.0.0.1" ] || then_failed "UD12 Then: hHost=[$hHost], expected 127.0.0.1"
  is_decimal "$hPort" || then_failed "UD12 Then: hPort=[$hPort] is not a decimal port"
  bound_field parkedPendArmed parkedPendArmed "the UD12 record"
  pending_armed_ok "$parkedPendArmed" || then_failed "UD12 Then: parkedPendArmed=[$parkedPendArmed], expected 1"
  bound_field directSendOutcome directSendOutcome "the UD12 record"
  bound_field directSendErrorKind directSendErrorKind "the UD12 record"
  bound_field directSendWorker directSendWorker "the UD12 record"
  bound_field directSendTid directSendTid "the UD12 record"
  bound_field directSentHex directSentPayloadHex "the UD12 record"
  bound_field directSentLen directSentPayloadLen "the UD12 record"
  net_ok_outcome "$directSendOutcome" "$directSendErrorKind" ||
    then_failed "UD12 Then: directSend was not ok/none (outcome=$directSendOutcome errorKind=$directSendErrorKind)"
  is_decimal "$directSendWorker" || then_failed "UD12 Then: directSendWorker=[$directSendWorker] is not decimal"
  [ "$directSendWorker" = 0 ] || then_failed "UD12 Then: directSendWorker=[$directSendWorker], expected 0"
  [ "$directSendWorker" = "$ownerWorker" ] || then_failed "UD12 Then: directSendWorker=[$directSendWorker] is not ownerWorker=[$ownerWorker]"
  tid_ok "$directSendTid" || then_failed "UD12 Then: directSendTid=[$directSendTid] is not a nonzero decimal TID"
  [ "$directSendTid" = "$ownerTid" ] || then_failed "UD12 Then: directSendTid=[$directSendTid] is not ownerTid=[$ownerTid]"
  [ "$directSendTid" != "$foreignTid" ] || then_failed "UD12 Then: directSendTid=[$directSendTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$directSentHex" "$directSentLen" "UD12 direct sent payload"
  bound_field directRecvOutcome directRecvOutcome "the UD12 record"
  bound_field directRecvErrorKind directRecvErrorKind "the UD12 record"
  bound_field directRecvCount directRecvCount "the UD12 record"
  bound_field directRecvDeliverWorker directRecvDeliverWorker "the UD12 record"
  bound_field directRecvDeliverTid directRecvDeliverTid "the UD12 record"
  bound_field directRecvPayloadHex directRecvPayloadHex "the UD12 record"
  bound_field directRecvPayloadLen directRecvPayloadLen "the UD12 record"
  bound_field directRecvSrcHost directRecvSrcHost "the UD12 record"
  bound_field directRecvSrcPort directRecvSrcPort "the UD12 record"
  bound_field directRecvSenderHost directRecvSenderHost "the UD12 record"
  bound_field directRecvSenderPort directRecvSenderPort "the UD12 record"
  bound_field directRecvDatagramSize directRecvDatagramSize "the UD12 record"
  bound_field directRecvTruncated directRecvTruncated "the UD12 record"
  net_ok_outcome "$directRecvOutcome" "$directRecvErrorKind" ||
    then_failed "UD12 Then: directRecv was not ok/none (outcome=$directRecvOutcome errorKind=$directRecvErrorKind)"
  settlement_count_ok "$directRecvCount" || then_failed "UD12 Then: directRecvCount=[$directRecvCount], expected 1"
  is_decimal "$directRecvDeliverWorker" || then_failed "UD12 Then: directRecvDeliverWorker=[$directRecvDeliverWorker] is not decimal"
  [ "$directRecvDeliverWorker" = 0 ] || then_failed "UD12 Then: directRecvDeliverWorker=[$directRecvDeliverWorker], expected 0"
  [ "$directRecvDeliverWorker" = "$ownerWorker" ] ||
    then_failed "UD12 Then: directRecvDeliverWorker=[$directRecvDeliverWorker] is not ownerWorker=[$ownerWorker]"
  tid_ok "$directRecvDeliverTid" || then_failed "UD12 Then: directRecvDeliverTid=[$directRecvDeliverTid] is not a nonzero decimal TID"
  [ "$directRecvDeliverTid" = "$ownerTid" ] ||
    then_failed "UD12 Then: directRecvDeliverTid=[$directRecvDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$directRecvDeliverTid" != "$foreignTid" ] ||
    then_failed "UD12 Then: directRecvDeliverTid=[$directRecvDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$directRecvPayloadHex" "$directRecvPayloadLen" "UD12 directRecv payload"
  hex_equal_ok "$directRecvPayloadHex" "$directSentHex" ||
    then_failed "UD12 Then: directRecvPayloadHex does not equal directSentPayloadHex"
  [ "$directRecvPayloadLen" = "$directSentLen" ] ||
    then_failed "UD12 Then: directRecvPayloadLen=$directRecvPayloadLen, expected $directSentLen"
  field_is_false "$directRecvTruncated" || then_failed "UD12 Then: directRecvTruncated=$directRecvTruncated, expected false"
  is_decimal "$directRecvDatagramSize" || then_failed "UD12 Then: directRecvDatagramSize=[$directRecvDatagramSize] is not decimal"
  [ "$directRecvDatagramSize" = "$directRecvPayloadLen" ] ||
    then_failed "UD12 Then: directRecvDatagramSize=$directRecvDatagramSize, expected $directRecvPayloadLen"
  [ "$directRecvSrcHost" = "$directRecvSenderHost" ] ||
    then_failed "UD12 Then: directRecv source host [$directRecvSrcHost] is not sender host [$directRecvSenderHost]"
  [ "$directRecvSrcPort" = "$directRecvSenderPort" ] ||
    then_failed "UD12 Then: directRecv source port [$directRecvSrcPort] is not sender port [$directRecvSenderPort]"
  [ "$directRecvSenderHost" = "$hHost" ] ||
    then_failed "UD12 Then: directRecv sender host [$directRecvSenderHost] is not H's bound host [$hHost]"
  [ "$directRecvSenderPort" = "$hPort" ] ||
    then_failed "UD12 Then: directRecv sender port [$directRecvSenderPort] is not H's bound port [$hPort]"
  bound_field parkedCountBeforeDeadline parkedCountBeforeDeadline "the UD12 record"
  [ "$parkedCountBeforeDeadline" = 0 ] ||
    then_failed "UD12 Then: parkedCountBeforeDeadline=[$parkedCountBeforeDeadline], expected 0 (R1 still parked)"
  bound_field deadlineAdvance deadlineAdvance "the UD12 record"
  bound_field deadlineOutcome deadlineOutcome "the UD12 record"
  bound_field deadlineErrorKind deadlineErrorKind "the UD12 record"
  bound_field deadlineCount deadlineCount "the UD12 record"
  bound_field deadlineDeliverWorker deadlineDeliverWorker "the UD12 record"
  bound_field deadlineDeliverTid deadlineDeliverTid "the UD12 record"
  bound_field deadlinePendAfter deadlinePendAfter "the UD12 record"
  bound_field deadlineAdvanceAfter deadlineAdvanceAfter "the UD12 record"
  field_is_true "$deadlineAdvance" || then_failed "UD12 Then: deadlineAdvance=$deadlineAdvance, expected true"
  net_error_outcome deadline "$deadlineOutcome" "$deadlineErrorKind" ||
    then_failed "UD12 Then: R1 deadline was not error/deadline (outcome=$deadlineOutcome errorKind=$deadlineErrorKind)"
  settlement_count_ok "$deadlineCount" || then_failed "UD12 Then: deadlineCount=[$deadlineCount], expected 1"
  is_decimal "$deadlineDeliverWorker" || then_failed "UD12 Then: deadlineDeliverWorker=[$deadlineDeliverWorker] is not decimal"
  [ "$deadlineDeliverWorker" = 0 ] || then_failed "UD12 Then: deadlineDeliverWorker=[$deadlineDeliverWorker], expected 0"
  tid_ok "$deadlineDeliverTid" || then_failed "UD12 Then: deadlineDeliverTid=[$deadlineDeliverTid] is not a nonzero decimal TID"
  [ "$deadlineDeliverTid" = "$ownerTid" ] || then_failed "UD12 Then: deadlineDeliverTid=[$deadlineDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$deadlineDeliverTid" != "$foreignTid" ] || then_failed "UD12 Then: deadlineDeliverTid=[$deadlineDeliverTid] equals foreignTid=[$foreignTid]"
  pending_zero_ok "$deadlinePendAfter" || then_failed "UD12 Then: deadlinePendAfter=[$deadlinePendAfter], expected 0"
  field_is_false "$deadlineAdvanceAfter" || then_failed "UD12 Then: deadlineAdvanceAfter=$deadlineAdvanceAfter, expected false"
  bound_field timerFireTid timerFireTid "the UD12 record"
  bound_field commandWorker commandWorker "the UD12 record"
  bound_field commandTid commandTid "the UD12 record"
  bound_field timerSendOutcome timerSendOutcome "the UD12 record"
  bound_field timerSendErrorKind timerSendErrorKind "the UD12 record"
  bound_field timerSentHex timerSentPayloadHex "the UD12 record"
  bound_field timerSentLen timerSentPayloadLen "the UD12 record"
  bound_field timerAdvance timerAdvance "the UD12 record"
  bound_field receiveCountFinal receiveCountFinal "the UD12 record"
  tid_ok "$timerFireTid" || then_failed "UD12 Then: timerFireTid=[$timerFireTid] is not a nonzero decimal TID"
  [ "$timerFireTid" = "$ownerTid" ] || then_failed "UD12 Then: timerFireTid=[$timerFireTid] is not ownerTid=[$ownerTid]"
  [ "$timerFireTid" != "$foreignTid" ] || then_failed "UD12 Then: timerFireTid=[$timerFireTid] equals foreignTid=[$foreignTid]"
  is_decimal "$commandWorker" || then_failed "UD12 Then: commandWorker=[$commandWorker] is not decimal"
  [ "$commandWorker" = 0 ] || then_failed "UD12 Then: commandWorker=[$commandWorker], expected 0"
  [ "$commandWorker" = "$ownerWorker" ] || then_failed "UD12 Then: commandWorker=[$commandWorker] is not ownerWorker=[$ownerWorker]"
  tid_ok "$commandTid" || then_failed "UD12 Then: commandTid=[$commandTid] is not a nonzero decimal TID"
  [ "$commandTid" = "$ownerTid" ] || then_failed "UD12 Then: commandTid=[$commandTid] is not ownerTid=[$ownerTid]"
  [ "$commandTid" != "$foreignTid" ] || then_failed "UD12 Then: commandTid=[$commandTid] equals foreignTid=[$foreignTid]"
  net_ok_outcome "$timerSendOutcome" "$timerSendErrorKind" ||
    then_failed "UD12 Then: timerSend was not ok/none (outcome=$timerSendOutcome errorKind=$timerSendErrorKind)"
  field_is_true "$timerAdvance" || then_failed "UD12 Then: timerAdvance=$timerAdvance, expected true"
  assert_hex_len "$timerSentHex" "$timerSentLen" "UD12 timer sent payload"
  settlement_count_ok "$receiveCountFinal" || then_failed "UD12 Then: receiveCountFinal=[$receiveCountFinal], expected 1"
  bound_field timerRecvOutcome timerRecvOutcome "the UD12 record"
  bound_field timerRecvErrorKind timerRecvErrorKind "the UD12 record"
  bound_field timerRecvCount timerRecvCount "the UD12 record"
  bound_field timerRecvDeliverWorker timerRecvDeliverWorker "the UD12 record"
  bound_field timerRecvDeliverTid timerRecvDeliverTid "the UD12 record"
  bound_field timerRecvPayloadHex timerRecvPayloadHex "the UD12 record"
  bound_field timerRecvPayloadLen timerRecvPayloadLen "the UD12 record"
  bound_field timerRecvSrcHost timerRecvSrcHost "the UD12 record"
  bound_field timerRecvSrcPort timerRecvSrcPort "the UD12 record"
  bound_field timerRecvSenderHost timerRecvSenderHost "the UD12 record"
  bound_field timerRecvSenderPort timerRecvSenderPort "the UD12 record"
  bound_field timerRecvDatagramSize timerRecvDatagramSize "the UD12 record"
  bound_field timerRecvTruncated timerRecvTruncated "the UD12 record"
  net_ok_outcome "$timerRecvOutcome" "$timerRecvErrorKind" ||
    then_failed "UD12 Then: timerRecv was not ok/none (outcome=$timerRecvOutcome errorKind=$timerRecvErrorKind)"
  settlement_count_ok "$timerRecvCount" || then_failed "UD12 Then: timerRecvCount=[$timerRecvCount], expected 1"
  is_decimal "$timerRecvDeliverWorker" || then_failed "UD12 Then: timerRecvDeliverWorker=[$timerRecvDeliverWorker] is not decimal"
  [ "$timerRecvDeliverWorker" = 0 ] || then_failed "UD12 Then: timerRecvDeliverWorker=[$timerRecvDeliverWorker], expected 0"
  [ "$timerRecvDeliverWorker" = "$ownerWorker" ] ||
    then_failed "UD12 Then: timerRecvDeliverWorker=[$timerRecvDeliverWorker] is not ownerWorker=[$ownerWorker]"
  tid_ok "$timerRecvDeliverTid" || then_failed "UD12 Then: timerRecvDeliverTid=[$timerRecvDeliverTid] is not a nonzero decimal TID"
  [ "$timerRecvDeliverTid" = "$ownerTid" ] ||
    then_failed "UD12 Then: timerRecvDeliverTid=[$timerRecvDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$timerRecvDeliverTid" != "$foreignTid" ] ||
    then_failed "UD12 Then: timerRecvDeliverTid=[$timerRecvDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$timerRecvPayloadHex" "$timerRecvPayloadLen" "UD12 timerRecv payload"
  hex_equal_ok "$timerRecvPayloadHex" "$timerSentHex" ||
    then_failed "UD12 Then: timerRecvPayloadHex does not equal timerSentPayloadHex"
  if hex_equal_ok "$timerRecvPayloadHex" "$directRecvPayloadHex"; then
    then_failed "UD12 Then: the timer datagram payload equals the direct datagram payload"
  fi
  [ "$timerRecvPayloadLen" = "$timerSentLen" ] ||
    then_failed "UD12 Then: timerRecvPayloadLen=$timerRecvPayloadLen, expected $timerSentLen"
  field_is_false "$timerRecvTruncated" || then_failed "UD12 Then: timerRecvTruncated=$timerRecvTruncated, expected false"
  is_decimal "$timerRecvDatagramSize" || then_failed "UD12 Then: timerRecvDatagramSize=[$timerRecvDatagramSize] is not decimal"
  [ "$timerRecvDatagramSize" = "$timerRecvPayloadLen" ] ||
    then_failed "UD12 Then: timerRecvDatagramSize=$timerRecvDatagramSize, expected $timerRecvPayloadLen"
  [ "$timerRecvSrcHost" = "$timerRecvSenderHost" ] ||
    then_failed "UD12 Then: timerRecv source host [$timerRecvSrcHost] is not sender host [$timerRecvSenderHost]"
  [ "$timerRecvSrcPort" = "$timerRecvSenderPort" ] ||
    then_failed "UD12 Then: timerRecv source port [$timerRecvSrcPort] is not sender port [$timerRecvSenderPort]"
  [ "$timerRecvSenderHost" = "$hHost" ] ||
    then_failed "UD12 Then: timerRecv sender host [$timerRecvSenderHost] is not H's bound host [$hHost]"
  [ "$timerRecvSenderPort" = "$hPort" ] ||
    then_failed "UD12 Then: timerRecv sender port [$timerRecvSenderPort] is not H's bound port [$hPort]"
  note "UD12|ok|direct=$directRecvPayloadLen|deadline=$deadlineErrorKind|timer=$timerRecvPayloadLen"
}

check_ud13() {
  local failureVoice ownerWorker ownerTid foreignLane foreignTid
  local expiryPendArmed expiryAdvance expiryOutcome expiryErrorKind expiryCount expiryDeliverWorker
  local expiryDeliverTid expiryPendAfter expiryAdvanceAfterWin expiryCountFinal
  local afterDeadlinePendWhileArmed afterDeadlineOutcome afterDeadlineErrorKind afterDeadlineCount
  local afterDeadlineDeliverWorker afterDeadlineDeliverTid afterDeadlineSentHex afterDeadlineSentLen
  local afterDeadlinePayloadHex afterDeadlinePayloadLen afterDeadlineSrcHost afterDeadlineSrcPort
  local afterDeadlineSenderHost afterDeadlineSenderPort afterDeadlineDatagramSize afterDeadlineTruncated
  local afterDeadlinePendAfter earlyPendArmed earlyOutcome earlyErrorKind earlyCount earlyDeliverWorker
  local earlyDeliverTid earlySentHex earlySentLen earlyPayloadHex earlyPayloadLen earlySrcHost earlySrcPort
  local earlySenderHost earlySenderPort earlyDatagramSize earlyTruncated earlyPendAfter
  local earlyAdvanceAfterWin value
  ud13_detector_control
  build_pinned_controlled_driver UD13
  run_pinned_controlled_driver UD13
  parse_record "$REC" "record:udp|case=UD13|" "the UD13 record"
  require_no_failure "the UD13 record"
  require_all_fields "the UD13 record" failureVoice ownerWorker ownerTid foreignLane foreignTid \
    expiryPendArmed expiryAdvance expiryOutcome expiryErrorKind expiryCount expiryDeliverWorker \
    expiryDeliverTid expiryPendAfter expiryAdvanceAfterWin expiryCountFinal afterDeadlinePendWhileArmed \
    afterDeadlineOutcome afterDeadlineErrorKind afterDeadlineCount afterDeadlineDeliverWorker \
    afterDeadlineDeliverTid afterDeadlineSentPayloadHex afterDeadlineSentPayloadLen afterDeadlinePayloadHex \
    afterDeadlinePayloadLen afterDeadlineSrcHost afterDeadlineSrcPort afterDeadlineSenderHost \
    afterDeadlineSenderPort afterDeadlineDatagramSize afterDeadlineTruncated afterDeadlinePendAfter \
    earlyPendArmed earlyOutcome earlyErrorKind earlyCount earlyDeliverWorker earlyDeliverTid \
    earlySentPayloadHex earlySentPayloadLen earlyPayloadHex earlyPayloadLen earlySrcHost earlySrcPort \
    earlySenderHost earlySenderPort earlyDatagramSize earlyTruncated earlyPendAfter earlyAdvanceAfterWin
  bound_field failureVoice failureVoice "the UD13 record"
  field_is_none "$failureVoice" || then_failed "UD13 Then: failureVoice=[$failureVoice], expected none"
  bound_field ownerWorker ownerWorker "the UD13 record"
  bound_field ownerTid ownerTid "the UD13 record"
  bound_field foreignLane foreignLane "the UD13 record"
  bound_field foreignTid foreignTid "the UD13 record"
  for value in ownerWorker foreignLane; do
    is_decimal "${!value}" || then_failed "UD13 Then: $value=${!value} is not a decimal worker index"
  done
  [ "$ownerWorker" = 0 ] || then_failed "UD13 Then: ownerWorker=[$ownerWorker], expected 0"
  [ "$foreignLane" = 1 ] || then_failed "UD13 Then: foreignLane=[$foreignLane], expected 1"
  tid_ok "$ownerTid" || then_failed "UD13 Then: ownerTid=[$ownerTid] is not a nonzero decimal TID"
  tid_ok "$foreignTid" || then_failed "UD13 Then: foreignTid=[$foreignTid] is not a nonzero decimal TID"
  [ "$ownerTid" != "$foreignTid" ] || then_failed "UD13 Then: ownerTid=[$ownerTid] equals foreignTid=[$foreignTid]"
  bound_field expiryPendArmed expiryPendArmed "the UD13 record"
  bound_field expiryAdvance expiryAdvance "the UD13 record"
  bound_field expiryOutcome expiryOutcome "the UD13 record"
  bound_field expiryErrorKind expiryErrorKind "the UD13 record"
  bound_field expiryCount expiryCount "the UD13 record"
  bound_field expiryDeliverWorker expiryDeliverWorker "the UD13 record"
  bound_field expiryDeliverTid expiryDeliverTid "the UD13 record"
  bound_field expiryPendAfter expiryPendAfter "the UD13 record"
  bound_field expiryAdvanceAfterWin expiryAdvanceAfterWin "the UD13 record"
  bound_field expiryCountFinal expiryCountFinal "the UD13 record"
  pending_armed_ok "$expiryPendArmed" || then_failed "UD13 Then: expiryPendArmed=[$expiryPendArmed], expected 1"
  field_is_true "$expiryAdvance" || then_failed "UD13 Then: expiryAdvance=$expiryAdvance, expected true"
  net_error_outcome deadline "$expiryOutcome" "$expiryErrorKind" ||
    then_failed "UD13 Then: expiry receive was not error/deadline (outcome=$expiryOutcome errorKind=$expiryErrorKind)"
  settlement_count_ok "$expiryCount" || then_failed "UD13 Then: expiryCount=[$expiryCount], expected 1"
  is_decimal "$expiryDeliverWorker" || then_failed "UD13 Then: expiryDeliverWorker=[$expiryDeliverWorker] is not decimal"
  [ "$expiryDeliverWorker" = 0 ] || then_failed "UD13 Then: expiryDeliverWorker=[$expiryDeliverWorker], expected 0"
  tid_ok "$expiryDeliverTid" || then_failed "UD13 Then: expiryDeliverTid=[$expiryDeliverTid] is not a nonzero decimal TID"
  [ "$expiryDeliverTid" = "$ownerTid" ] || then_failed "UD13 Then: expiryDeliverTid=[$expiryDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$expiryDeliverTid" != "$foreignTid" ] || then_failed "UD13 Then: expiryDeliverTid=[$expiryDeliverTid] equals foreignTid=[$foreignTid]"
  pending_zero_ok "$expiryPendAfter" || then_failed "UD13 Then: expiryPendAfter=[$expiryPendAfter], expected 0"
  field_is_false "$expiryAdvanceAfterWin" || then_failed "UD13 Then: expiryAdvanceAfterWin=$expiryAdvanceAfterWin, expected false"
  bound_field afterDeadlinePendWhileArmed afterDeadlinePendWhileArmed "the UD13 record"
  bound_field afterDeadlineOutcome afterDeadlineOutcome "the UD13 record"
  bound_field afterDeadlineErrorKind afterDeadlineErrorKind "the UD13 record"
  bound_field afterDeadlineCount afterDeadlineCount "the UD13 record"
  bound_field afterDeadlineDeliverWorker afterDeadlineDeliverWorker "the UD13 record"
  bound_field afterDeadlineDeliverTid afterDeadlineDeliverTid "the UD13 record"
  bound_field afterDeadlineSentHex afterDeadlineSentPayloadHex "the UD13 record"
  bound_field afterDeadlineSentLen afterDeadlineSentPayloadLen "the UD13 record"
  bound_field afterDeadlinePayloadHex afterDeadlinePayloadHex "the UD13 record"
  bound_field afterDeadlinePayloadLen afterDeadlinePayloadLen "the UD13 record"
  bound_field afterDeadlineSrcHost afterDeadlineSrcHost "the UD13 record"
  bound_field afterDeadlineSrcPort afterDeadlineSrcPort "the UD13 record"
  bound_field afterDeadlineSenderHost afterDeadlineSenderHost "the UD13 record"
  bound_field afterDeadlineSenderPort afterDeadlineSenderPort "the UD13 record"
  bound_field afterDeadlineDatagramSize afterDeadlineDatagramSize "the UD13 record"
  bound_field afterDeadlineTruncated afterDeadlineTruncated "the UD13 record"
  bound_field afterDeadlinePendAfter afterDeadlinePendAfter "the UD13 record"
  pending_zero_ok "$afterDeadlinePendWhileArmed" ||
    then_failed "UD13 Then: afterDeadlinePendWhileArmed=[$afterDeadlinePendWhileArmed], expected 0 for deadline=none"
  net_ok_outcome "$afterDeadlineOutcome" "$afterDeadlineErrorKind" ||
    then_failed "UD13 Then: after-deadline receive was not ok/none (outcome=$afterDeadlineOutcome errorKind=$afterDeadlineErrorKind)"
  settlement_count_ok "$afterDeadlineCount" || then_failed "UD13 Then: afterDeadlineCount=[$afterDeadlineCount], expected 1"
  is_decimal "$afterDeadlineDeliverWorker" || then_failed "UD13 Then: afterDeadlineDeliverWorker=[$afterDeadlineDeliverWorker] is not decimal"
  [ "$afterDeadlineDeliverWorker" = 0 ] || then_failed "UD13 Then: afterDeadlineDeliverWorker=[$afterDeadlineDeliverWorker], expected 0"
  tid_ok "$afterDeadlineDeliverTid" || then_failed "UD13 Then: afterDeadlineDeliverTid=[$afterDeadlineDeliverTid] is not a nonzero decimal TID"
  [ "$afterDeadlineDeliverTid" = "$ownerTid" ] ||
    then_failed "UD13 Then: afterDeadlineDeliverTid=[$afterDeadlineDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$afterDeadlineDeliverTid" != "$foreignTid" ] ||
    then_failed "UD13 Then: afterDeadlineDeliverTid=[$afterDeadlineDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$afterDeadlineSentHex" "$afterDeadlineSentLen" "UD13 afterDeadline sent payload"
  assert_hex_len "$afterDeadlinePayloadHex" "$afterDeadlinePayloadLen" "UD13 afterDeadline received payload"
  hex_equal_ok "$afterDeadlinePayloadHex" "$afterDeadlineSentHex" ||
    then_failed "UD13 Then: afterDeadlinePayloadHex does not equal afterDeadlineSentPayloadHex"
  [ "$afterDeadlinePayloadLen" = "$afterDeadlineSentLen" ] ||
    then_failed "UD13 Then: afterDeadlinePayloadLen=$afterDeadlinePayloadLen, expected $afterDeadlineSentLen"
  field_is_false "$afterDeadlineTruncated" || then_failed "UD13 Then: afterDeadlineTruncated=$afterDeadlineTruncated, expected false"
  is_decimal "$afterDeadlineDatagramSize" || then_failed "UD13 Then: afterDeadlineDatagramSize=[$afterDeadlineDatagramSize] is not decimal"
  [ "$afterDeadlineDatagramSize" = "$afterDeadlineSentLen" ] ||
    then_failed "UD13 Then: afterDeadlineDatagramSize=$afterDeadlineDatagramSize, expected $afterDeadlineSentLen"
  [ "$afterDeadlineSrcHost" = "$afterDeadlineSenderHost" ] ||
    then_failed "UD13 Then: afterDeadline source host [$afterDeadlineSrcHost] is not sender host [$afterDeadlineSenderHost]"
  [ "$afterDeadlineSrcPort" = "$afterDeadlineSenderPort" ] ||
    then_failed "UD13 Then: afterDeadline source port [$afterDeadlineSrcPort] is not sender port [$afterDeadlineSenderPort]"
  [ "$afterDeadlineSenderHost" = "127.0.0.1" ] || then_failed "UD13 Then: afterDeadlineSenderHost=[$afterDeadlineSenderHost], expected 127.0.0.1"
  is_decimal "$afterDeadlineSenderPort" || then_failed "UD13 Then: afterDeadlineSenderPort=[$afterDeadlineSenderPort] is not decimal"
  pending_zero_ok "$afterDeadlinePendAfter" || then_failed "UD13 Then: afterDeadlinePendAfter=[$afterDeadlinePendAfter], expected 0"
  settlement_count_ok "$expiryCountFinal" || then_failed "UD13 Then: expiryCountFinal=[$expiryCountFinal], expected 1"
  bound_field earlyPendArmed earlyPendArmed "the UD13 record"
  bound_field earlyOutcome earlyOutcome "the UD13 record"
  bound_field earlyErrorKind earlyErrorKind "the UD13 record"
  bound_field earlyCount earlyCount "the UD13 record"
  bound_field earlyDeliverWorker earlyDeliverWorker "the UD13 record"
  bound_field earlyDeliverTid earlyDeliverTid "the UD13 record"
  bound_field earlySentHex earlySentPayloadHex "the UD13 record"
  bound_field earlySentLen earlySentPayloadLen "the UD13 record"
  bound_field earlyPayloadHex earlyPayloadHex "the UD13 record"
  bound_field earlyPayloadLen earlyPayloadLen "the UD13 record"
  bound_field earlySrcHost earlySrcHost "the UD13 record"
  bound_field earlySrcPort earlySrcPort "the UD13 record"
  bound_field earlySenderHost earlySenderHost "the UD13 record"
  bound_field earlySenderPort earlySenderPort "the UD13 record"
  bound_field earlyDatagramSize earlyDatagramSize "the UD13 record"
  bound_field earlyTruncated earlyTruncated "the UD13 record"
  bound_field earlyPendAfter earlyPendAfter "the UD13 record"
  bound_field earlyAdvanceAfterWin earlyAdvanceAfterWin "the UD13 record"
  pending_armed_ok "$earlyPendArmed" || then_failed "UD13 Then: earlyPendArmed=[$earlyPendArmed], expected 1"
  net_ok_outcome "$earlyOutcome" "$earlyErrorKind" ||
    then_failed "UD13 Then: early receive was not ok/none (outcome=$earlyOutcome errorKind=$earlyErrorKind)"
  settlement_count_ok "$earlyCount" || then_failed "UD13 Then: earlyCount=[$earlyCount], expected 1"
  is_decimal "$earlyDeliverWorker" || then_failed "UD13 Then: earlyDeliverWorker=[$earlyDeliverWorker] is not decimal"
  [ "$earlyDeliverWorker" = 0 ] || then_failed "UD13 Then: earlyDeliverWorker=[$earlyDeliverWorker], expected 0"
  tid_ok "$earlyDeliverTid" || then_failed "UD13 Then: earlyDeliverTid=[$earlyDeliverTid] is not a nonzero decimal TID"
  [ "$earlyDeliverTid" = "$ownerTid" ] || then_failed "UD13 Then: earlyDeliverTid=[$earlyDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$earlyDeliverTid" != "$foreignTid" ] || then_failed "UD13 Then: earlyDeliverTid=[$earlyDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$earlySentHex" "$earlySentLen" "UD13 early sent payload"
  assert_hex_len "$earlyPayloadHex" "$earlyPayloadLen" "UD13 early received payload"
  hex_equal_ok "$earlyPayloadHex" "$earlySentHex" || then_failed "UD13 Then: earlyPayloadHex does not equal earlySentPayloadHex"
  [ "$earlyPayloadLen" = "$earlySentLen" ] || then_failed "UD13 Then: earlyPayloadLen=$earlyPayloadLen, expected $earlySentLen"
  field_is_false "$earlyTruncated" || then_failed "UD13 Then: earlyTruncated=$earlyTruncated, expected false"
  is_decimal "$earlyDatagramSize" || then_failed "UD13 Then: earlyDatagramSize=[$earlyDatagramSize] is not decimal"
  [ "$earlyDatagramSize" = "$earlyPayloadLen" ] || then_failed "UD13 Then: earlyDatagramSize=$earlyDatagramSize, expected $earlyPayloadLen"
  [ "$earlySrcHost" = "$earlySenderHost" ] || then_failed "UD13 Then: early source host [$earlySrcHost] is not sender host [$earlySenderHost]"
  [ "$earlySrcPort" = "$earlySenderPort" ] || then_failed "UD13 Then: early source port [$earlySrcPort] is not sender port [$earlySenderPort]"
  [ "$earlySenderHost" = "127.0.0.1" ] || then_failed "UD13 Then: earlySenderHost=[$earlySenderHost], expected 127.0.0.1"
  is_decimal "$earlySenderPort" || then_failed "UD13 Then: earlySenderPort=[$earlySenderPort] is not decimal"
  pending_zero_ok "$earlyPendAfter" || then_failed "UD13 Then: earlyPendAfter=[$earlyPendAfter], expected 0"
  field_is_false "$earlyAdvanceAfterWin" || then_failed "UD13 Then: earlyAdvanceAfterWin=$earlyAdvanceAfterWin, expected false"
  note "UD13|ok|expiry=$expiryErrorKind|afterDeadline=$afterDeadlinePayloadLen|early=$earlyPayloadLen"
}

ud14_detector_control() {
  if ! net_error_outcome cancelled error cancelled || net_error_outcome cancelled error deadline ||
    net_error_outcome cancelled ok none; then
    setup_error "UD14 detector control: net_error_outcome cancelled control failed"
  fi
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD14 detector control: net_ok_outcome control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD14 detector control: settlement_count_ok control failed"
  fi
  if ! pending_armed_ok 1 || pending_armed_ok 0 || pending_armed_ok 2; then
    setup_error "UD14 detector control: pending_armed_ok control failed"
  fi
  if ! pending_zero_ok 0 || pending_zero_ok 1; then
    setup_error "UD14 detector control: pending_zero_ok control failed"
  fi
  if ! waiter_armed_ok 1 || waiter_armed_ok 0 || waiter_armed_ok 2; then
    setup_error "UD14 detector control: waiter_armed_ok control failed"
  fi
  if ! waiter_cleared_ok 0 || waiter_cleared_ok 1; then
    setup_error "UD14 detector control: waiter_cleared_ok control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD14 detector control: field_is_true control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD14 detector control: field_is_false control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD14 detector control: field_is_none control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD14 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD14 detector control: hex_equal_ok control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD14 detector control: is_decimal control failed"
  fi
  if ! tid_ok 12345 || tid_ok 0 || tid_ok "1x"; then
    setup_error "UD14 detector control: tid_ok control failed"
  fi
}

ud15_detector_control() {
  if ! net_error_outcome closed error closed || net_error_outcome closed error busy ||
    net_error_outcome closed ok none; then
    setup_error "UD15 detector control: net_error_outcome closed control failed"
  fi
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD15 detector control: net_ok_outcome control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD15 detector control: settlement_count_ok control failed"
  fi
  if ! pending_armed_ok 1 || pending_armed_ok 0 || pending_armed_ok 2; then
    setup_error "UD15 detector control: pending_armed_ok control failed"
  fi
  if ! pending_zero_ok 0 || pending_zero_ok 1; then
    setup_error "UD15 detector control: pending_zero_ok control failed"
  fi
  if ! waiter_armed_ok 1 || waiter_armed_ok 0 || waiter_armed_ok 2; then
    setup_error "UD15 detector control: waiter_armed_ok control failed"
  fi
  if ! waiter_cleared_ok 0 || waiter_cleared_ok 1; then
    setup_error "UD15 detector control: waiter_cleared_ok control failed"
  fi
  if ! field_is_true true || field_is_true false; then
    setup_error "UD15 detector control: field_is_true control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD15 detector control: field_is_false control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD15 detector control: field_is_none control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD15 detector control: is_decimal control failed"
  fi
  if ! tid_ok 12345 || tid_ok 0 || tid_ok "1x"; then
    setup_error "UD15 detector control: tid_ok control failed"
  fi
  if ! live_success_ok ok none || live_success_ok error none; then
    setup_error "UD15 detector control: live_success_ok control failed"
  fi
}

ud16_detector_control() {
  if ! net_error_outcome busy error busy || net_error_outcome busy error closed ||
    net_error_outcome busy ok none; then
    setup_error "UD16 detector control: net_error_outcome busy control failed"
  fi
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD16 detector control: net_ok_outcome control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD16 detector control: settlement_count_ok control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD16 detector control: field_is_none control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD16 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD16 detector control: hex_equal_ok control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD16 detector control: is_decimal control failed"
  fi
  if ! tid_ok 12345 || tid_ok 0 || tid_ok "1x"; then
    setup_error "UD16 detector control: tid_ok control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD16 detector control: field_is_false control failed"
  fi
}

ud17_detector_control() {
  local good="Udp.PinnedClient.recvFromWith?: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane"
  local swapped="Udp.PinnedClient.recvFromWith?: the step is firing on worker 0, not the client's owner worker 1 (or it is on another executor); run the operation on the client's owner lane"
  if ! recv_with_refusal_parse "Udp.PinnedClient.recvFromWith?" "$good"; then
    setup_error "UD17 detector control: recv_with_refusal_parse rejected the exact recvFromWith? sentence"
  fi
  [ "$PARSED_ATTEMPT" = 1 ] && [ "$PARSED_OWNER" = 0 ] ||
    setup_error "UD17 detector control: recv_with_refusal_parse bound attempt=[$PARSED_ATTEMPT] owner=[$PARSED_OWNER]"
  if recv_with_refusal_parse "Udp.PinnedClient.recvFromWith?" "$swapped" &&
    [ "$PARSED_ATTEMPT" = 1 ] && [ "$PARSED_OWNER" = 0 ]; then
    setup_error "UD17 detector control: recv_with_refusal_parse accepted swapped operands as attempt=1 owner=0"
  fi
  if recv_with_refusal_parse "Udp.PinnedClient.recvFrom" \
    "Udp.PinnedClient.recvFrom: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD17 detector control: recv_with_refusal_parse accepted another operation's voice"
  fi
  if recv_with_refusal_parse "Udp.PinnedClient.recvFromWith?" \
    "Udp.PinnedClient.recvFromWith?: the step is firing on worker 1, not the client's owner worker (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD17 detector control: recv_with_refusal_parse accepted a sentence missing the owner index"
  fi
  if recv_with_refusal_parse "Udp.PinnedClient.recvFromWith?" \
    "Udp.PinnedClient.recvFromWith?: the step is firing on worker , not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD17 detector control: recv_with_refusal_parse accepted a sentence missing the attempt index"
  fi
  if recv_with_refusal_parse "Udp.PinnedClient.recvFromWith?" \
    "Udp.PinnedClient.recvFromWith?: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane."; then
    setup_error "UD17 detector control: recv_with_refusal_parse accepted a near-miss trailing period"
  fi
  if ! lane_refusal_parse "Udp.PinnedClient.sendTo" \
    "Udp.PinnedClient.sendTo: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane" ||
    [ "$PARSED_ATTEMPT" != 1 ] || [ "$PARSED_OWNER" != 0 ]; then
    setup_error "UD17 detector control: lane_refusal_parse sendTo control failed"
  fi
  if ! lane_refusal_parse "Udp.PinnedClient.recvFrom" \
    "Udp.PinnedClient.recvFrom: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane" ||
    ! lane_refusal_parse "Udp.PinnedClient.close" \
    "Udp.PinnedClient.close: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane"; then
    setup_error "UD17 detector control: lane_refusal_parse recvFrom/close control failed"
  fi
  if lane_refusal_parse "Udp.PinnedClient.sendTo" \
    "Udp.PinnedClient.recvFrom: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane" ||
    lane_refusal_parse "Udp.PinnedClient.sendTo" \
    "Udp.PinnedClient.sendTo: the step is firing on worker 1, not the client's owner worker (or it is on another executor); run the operation on the client's owner lane" ||
    lane_refusal_parse "Udp.PinnedClient.close" \
    "Udp.PinnedClient.close: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane."; then
    setup_error "UD17 detector control: lane_refusal_parse accepted a defective sentence"
  fi
  if ! net_error_outcome io error io || ! net_error_outcome busy error busy ||
    ! net_error_outcome closed error closed || ! net_ok_outcome ok none ||
    net_error_outcome io ok none || net_ok_outcome error broken; then
    setup_error "UD17 detector control: net outcome control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD17 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD17 detector control: hex_equal_ok control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD17 detector control: field_is_false control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD17 detector control: field_is_none control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD17 detector control: is_decimal control failed"
  fi
  if ! tid_ok 12345 || tid_ok 0 || tid_ok "1x"; then
    setup_error "UD17 detector control: tid_ok control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD17 detector control: settlement_count_ok control failed"
  fi
  if ! live_success_ok ok none || live_success_ok error none || live_success_ok ok io; then
    setup_error "UD17 detector control: live_success_ok control failed"
  fi
}

ud18_detector_control() {
  if ! net_error_outcome deadline error deadline || net_error_outcome deadline ok none ||
    net_error_outcome deadline error cancelled; then
    setup_error "UD18 detector control: net_error_outcome deadline control failed"
  fi
  if ! net_ok_outcome ok none || net_ok_outcome error none; then
    setup_error "UD18 detector control: net_ok_outcome control failed"
  fi
  if ! settlement_count_ok 1 || settlement_count_ok 0 || settlement_count_ok 2; then
    setup_error "UD18 detector control: settlement_count_ok control failed"
  fi
  if ! hex_len_ok "abcd" 2 || hex_len_ok "abcd" 3; then
    setup_error "UD18 detector control: hex_len_ok control failed"
  fi
  if ! hex_equal_ok "abcd" "abcd" || hex_equal_ok "abcd" "abce"; then
    setup_error "UD18 detector control: hex_equal_ok control failed"
  fi
  if ! field_is_false false || field_is_false true; then
    setup_error "UD18 detector control: field_is_false control failed"
  fi
  if ! field_is_none none || field_is_none "some:failed"; then
    setup_error "UD18 detector control: field_is_none control failed"
  fi
  if ! is_decimal 0 || is_decimal "1x"; then
    setup_error "UD18 detector control: is_decimal control failed"
  fi
  if ! tid_ok 12345 || tid_ok 0 || tid_ok "1x"; then
    setup_error "UD18 detector control: tid_ok control failed"
  fi
}

check_ud14() {
  local failureVoice ownerWorker ownerTid foreignLane foreignTid
  local tokPendArmed tokWaiterArmed tokFireWorker tokTokenSetAfter tokOutcome tokErrorKind tokCount
  local tokDeliverWorker tokDeliverTid tokPendAfter tokWaiterAfter tokAdvanceAfterStop tokCountFinal
  local tokNextPendWhileArmed tokNextOutcome tokNextErrorKind tokNextCount tokNextDeliverWorker
  local tokNextDeliverTid tokNextSentHex tokNextSentLen tokNextPayloadHex tokNextPayloadLen
  local tokNextSrcHost tokNextSrcPort tokNextSenderHost tokNextSenderPort tokNextDatagramSize
  local tokNextTruncated cellPendArmed cellWaiterArmed cellFireWorker cellTokenSetAfter cellOutcome
  local cellErrorKind cellCount cellDeliverWorker cellDeliverTid cellPendAfter cellWaiterAfter
  local cellCountFinal cellLegacyRecv cellLegacyFailureVoice cellLegacyErrorKind cellLegacyWorker
  local cellLegacyTid cellLegacySentHex cellLegacySentLen cellLegacyPayloadHex cellLegacyPayloadLen
  local cellLegacySrcHost cellLegacySrcPort cellLegacySenderHost cellLegacySenderPort
  local cellLegacyDatagramSize cellLegacyTruncated value
  ud14_detector_control
  build_pinned_controlled_driver UD14
  run_pinned_controlled_driver UD14
  parse_record "$REC" "record:udp|case=UD14|" "the UD14 record"
  require_no_failure "the UD14 record"
  require_all_fields "the UD14 record" failureVoice ownerWorker ownerTid foreignLane foreignTid tokPendArmed \
    tokWaiterArmed tokFireWorker tokTokenSetAfter tokOutcome tokErrorKind tokCount tokDeliverWorker \
    tokDeliverTid tokPendAfter tokWaiterAfter tokAdvanceAfterStop tokCountFinal tokNextPendWhileArmed \
    tokNextOutcome tokNextErrorKind tokNextCount tokNextDeliverWorker tokNextDeliverTid \
    tokNextSentPayloadHex tokNextSentPayloadLen tokNextPayloadHex tokNextPayloadLen tokNextSrcHost \
    tokNextSrcPort tokNextSenderHost tokNextSenderPort tokNextDatagramSize tokNextTruncated cellPendArmed \
    cellWaiterArmed cellFireWorker cellTokenSetAfter cellOutcome cellErrorKind cellCount \
    cellDeliverWorker cellDeliverTid cellPendAfter cellWaiterAfter cellCountFinal cellLegacyRecv \
    cellLegacyFailureVoice cellLegacyErrorKind cellLegacyWorker cellLegacyTid cellLegacySentPayloadHex \
    cellLegacySentPayloadLen cellLegacyPayloadHex cellLegacyPayloadLen cellLegacySrcHost \
    cellLegacySrcPort cellLegacySenderHost cellLegacySenderPort cellLegacyDatagramSize cellLegacyTruncated
  bound_field failureVoice failureVoice "the UD14 record"
  field_is_none "$failureVoice" || then_failed "UD14 Then: failureVoice=[$failureVoice], expected none"
  bound_field ownerWorker ownerWorker "the UD14 record"
  bound_field ownerTid ownerTid "the UD14 record"
  bound_field foreignLane foreignLane "the UD14 record"
  bound_field foreignTid foreignTid "the UD14 record"
  for value in ownerWorker foreignLane; do
    is_decimal "${!value}" || then_failed "UD14 Then: $value=${!value} is not a decimal worker index"
  done
  [ "$ownerWorker" = 0 ] || then_failed "UD14 Then: ownerWorker=[$ownerWorker], expected 0"
  [ "$foreignLane" = 1 ] || then_failed "UD14 Then: foreignLane=[$foreignLane], expected 1"
  tid_ok "$ownerTid" || then_failed "UD14 Then: ownerTid=[$ownerTid] is not a nonzero decimal TID"
  tid_ok "$foreignTid" || then_failed "UD14 Then: foreignTid=[$foreignTid] is not a nonzero decimal TID"
  [ "$ownerTid" != "$foreignTid" ] || then_failed "UD14 Then: ownerTid=[$ownerTid] equals foreignTid=[$foreignTid]"
  bound_field tokPendArmed tokPendArmed "the UD14 record"
  bound_field tokWaiterArmed tokWaiterArmed "the UD14 record"
  bound_field tokFireWorker tokFireWorker "the UD14 record"
  bound_field tokTokenSetAfter tokTokenSetAfter "the UD14 record"
  bound_field tokOutcome tokOutcome "the UD14 record"
  bound_field tokErrorKind tokErrorKind "the UD14 record"
  bound_field tokCount tokCount "the UD14 record"
  bound_field tokDeliverWorker tokDeliverWorker "the UD14 record"
  bound_field tokDeliverTid tokDeliverTid "the UD14 record"
  bound_field tokPendAfter tokPendAfter "the UD14 record"
  bound_field tokWaiterAfter tokWaiterAfter "the UD14 record"
  bound_field tokAdvanceAfterStop tokAdvanceAfterStop "the UD14 record"
  bound_field tokCountFinal tokCountFinal "the UD14 record"
  pending_armed_ok "$tokPendArmed" || then_failed "UD14 Then: tokPendArmed=[$tokPendArmed], expected 1"
  waiter_armed_ok "$tokWaiterArmed" || then_failed "UD14 Then: tokWaiterArmed=[$tokWaiterArmed], expected 1"
  is_decimal "$tokFireWorker" || then_failed "UD14 Then: tokFireWorker=[$tokFireWorker] is not decimal"
  [ "$tokFireWorker" = "$foreignLane" ] || then_failed "UD14 Then: tokFireWorker=[$tokFireWorker] is not foreignLane=[$foreignLane]"
  [ "$tokFireWorker" != "$ownerWorker" ] || then_failed "UD14 Then: tokFireWorker=[$tokFireWorker] equals ownerWorker=[$ownerWorker]"
  field_is_true "$tokTokenSetAfter" || then_failed "UD14 Then: tokTokenSetAfter=$tokTokenSetAfter, expected true"
  net_error_outcome cancelled "$tokOutcome" "$tokErrorKind" ||
    then_failed "UD14 Then: token stop was not error/cancelled (outcome=$tokOutcome errorKind=$tokErrorKind)"
  settlement_count_ok "$tokCount" || then_failed "UD14 Then: tokCount=[$tokCount], expected 1"
  is_decimal "$tokDeliverWorker" || then_failed "UD14 Then: tokDeliverWorker=[$tokDeliverWorker] is not decimal"
  [ "$tokDeliverWorker" = 0 ] || then_failed "UD14 Then: tokDeliverWorker=[$tokDeliverWorker], expected 0"
  tid_ok "$tokDeliverTid" || then_failed "UD14 Then: tokDeliverTid=[$tokDeliverTid] is not a nonzero decimal TID"
  [ "$tokDeliverTid" = "$ownerTid" ] || then_failed "UD14 Then: tokDeliverTid=[$tokDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$tokDeliverTid" != "$foreignTid" ] || then_failed "UD14 Then: tokDeliverTid=[$tokDeliverTid] equals foreignTid=[$foreignTid]"
  pending_zero_ok "$tokPendAfter" || then_failed "UD14 Then: tokPendAfter=[$tokPendAfter], expected 0"
  waiter_cleared_ok "$tokWaiterAfter" || then_failed "UD14 Then: tokWaiterAfter=[$tokWaiterAfter], expected 0"
  field_is_false "$tokAdvanceAfterStop" || then_failed "UD14 Then: tokAdvanceAfterStop=$tokAdvanceAfterStop, expected false"
  settlement_count_ok "$tokCountFinal" || then_failed "UD14 Then: tokCountFinal=[$tokCountFinal], expected 1"
  bound_field tokNextPendWhileArmed tokNextPendWhileArmed "the UD14 record"
  bound_field tokNextOutcome tokNextOutcome "the UD14 record"
  bound_field tokNextErrorKind tokNextErrorKind "the UD14 record"
  bound_field tokNextCount tokNextCount "the UD14 record"
  bound_field tokNextDeliverWorker tokNextDeliverWorker "the UD14 record"
  bound_field tokNextDeliverTid tokNextDeliverTid "the UD14 record"
  bound_field tokNextSentHex tokNextSentPayloadHex "the UD14 record"
  bound_field tokNextSentLen tokNextSentPayloadLen "the UD14 record"
  bound_field tokNextPayloadHex tokNextPayloadHex "the UD14 record"
  bound_field tokNextPayloadLen tokNextPayloadLen "the UD14 record"
  bound_field tokNextSrcHost tokNextSrcHost "the UD14 record"
  bound_field tokNextSrcPort tokNextSrcPort "the UD14 record"
  bound_field tokNextSenderHost tokNextSenderHost "the UD14 record"
  bound_field tokNextSenderPort tokNextSenderPort "the UD14 record"
  bound_field tokNextDatagramSize tokNextDatagramSize "the UD14 record"
  bound_field tokNextTruncated tokNextTruncated "the UD14 record"
  pending_zero_ok "$tokNextPendWhileArmed" || then_failed "UD14 Then: tokNextPendWhileArmed=[$tokNextPendWhileArmed], expected 0"
  net_ok_outcome "$tokNextOutcome" "$tokNextErrorKind" ||
    then_failed "UD14 Then: tokNext was not ok/none (outcome=$tokNextOutcome errorKind=$tokNextErrorKind)"
  settlement_count_ok "$tokNextCount" || then_failed "UD14 Then: tokNextCount=[$tokNextCount], expected 1"
  is_decimal "$tokNextDeliverWorker" || then_failed "UD14 Then: tokNextDeliverWorker=[$tokNextDeliverWorker] is not decimal"
  [ "$tokNextDeliverWorker" = 0 ] || then_failed "UD14 Then: tokNextDeliverWorker=[$tokNextDeliverWorker], expected 0"
  tid_ok "$tokNextDeliverTid" || then_failed "UD14 Then: tokNextDeliverTid=[$tokNextDeliverTid] is not a nonzero decimal TID"
  [ "$tokNextDeliverTid" = "$ownerTid" ] || then_failed "UD14 Then: tokNextDeliverTid=[$tokNextDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$tokNextDeliverTid" != "$foreignTid" ] || then_failed "UD14 Then: tokNextDeliverTid=[$tokNextDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$tokNextSentHex" "$tokNextSentLen" "UD14 tokNext sent payload"
  assert_hex_len "$tokNextPayloadHex" "$tokNextPayloadLen" "UD14 tokNext received payload"
  hex_equal_ok "$tokNextPayloadHex" "$tokNextSentHex" || then_failed "UD14 Then: tokNextPayloadHex does not equal tokNextSentPayloadHex"
  [ "$tokNextPayloadLen" = "$tokNextSentLen" ] || then_failed "UD14 Then: tokNextPayloadLen=$tokNextPayloadLen, expected $tokNextSentLen"
  field_is_false "$tokNextTruncated" || then_failed "UD14 Then: tokNextTruncated=$tokNextTruncated, expected false"
  is_decimal "$tokNextDatagramSize" || then_failed "UD14 Then: tokNextDatagramSize=[$tokNextDatagramSize] is not decimal"
  [ "$tokNextDatagramSize" = "$tokNextSentLen" ] || then_failed "UD14 Then: tokNextDatagramSize=$tokNextDatagramSize, expected $tokNextSentLen"
  [ "$tokNextSrcHost" = "$tokNextSenderHost" ] || then_failed "UD14 Then: tokNext source host [$tokNextSrcHost] is not sender host [$tokNextSenderHost]"
  [ "$tokNextSrcPort" = "$tokNextSenderPort" ] || then_failed "UD14 Then: tokNext source port [$tokNextSrcPort] is not sender port [$tokNextSenderPort]"
  [ "$tokNextSenderHost" = "127.0.0.1" ] || then_failed "UD14 Then: tokNextSenderHost=[$tokNextSenderHost], expected 127.0.0.1"
  is_decimal "$tokNextSenderPort" || then_failed "UD14 Then: tokNextSenderPort=[$tokNextSenderPort] is not decimal"
  bound_field cellPendArmed cellPendArmed "the UD14 record"
  bound_field cellWaiterArmed cellWaiterArmed "the UD14 record"
  bound_field cellFireWorker cellFireWorker "the UD14 record"
  bound_field cellTokenSetAfter cellTokenSetAfter "the UD14 record"
  bound_field cellOutcome cellOutcome "the UD14 record"
  bound_field cellErrorKind cellErrorKind "the UD14 record"
  bound_field cellCount cellCount "the UD14 record"
  bound_field cellDeliverWorker cellDeliverWorker "the UD14 record"
  bound_field cellDeliverTid cellDeliverTid "the UD14 record"
  bound_field cellPendAfter cellPendAfter "the UD14 record"
  bound_field cellWaiterAfter cellWaiterAfter "the UD14 record"
  bound_field cellCountFinal cellCountFinal "the UD14 record"
  pending_zero_ok "$cellPendArmed" || then_failed "UD14 Then: cellPendArmed=[$cellPendArmed], expected 0"
  waiter_armed_ok "$cellWaiterArmed" || then_failed "UD14 Then: cellWaiterArmed=[$cellWaiterArmed], expected 1"
  is_decimal "$cellFireWorker" || then_failed "UD14 Then: cellFireWorker=[$cellFireWorker] is not decimal"
  [ "$cellFireWorker" = "$foreignLane" ] || then_failed "UD14 Then: cellFireWorker=[$cellFireWorker] is not foreignLane=[$foreignLane]"
  [ "$cellFireWorker" != "$ownerWorker" ] || then_failed "UD14 Then: cellFireWorker=[$cellFireWorker] equals ownerWorker=[$ownerWorker]"
  field_is_false "$cellTokenSetAfter" || then_failed "UD14 Then: cellTokenSetAfter=$cellTokenSetAfter, expected false"
  net_error_outcome cancelled "$cellOutcome" "$cellErrorKind" ||
    then_failed "UD14 Then: cell stop was not error/cancelled (outcome=$cellOutcome errorKind=$cellErrorKind)"
  settlement_count_ok "$cellCount" || then_failed "UD14 Then: cellCount=[$cellCount], expected 1"
  is_decimal "$cellDeliverWorker" || then_failed "UD14 Then: cellDeliverWorker=[$cellDeliverWorker] is not decimal"
  [ "$cellDeliverWorker" = 0 ] || then_failed "UD14 Then: cellDeliverWorker=[$cellDeliverWorker], expected 0"
  tid_ok "$cellDeliverTid" || then_failed "UD14 Then: cellDeliverTid=[$cellDeliverTid] is not a nonzero decimal TID"
  [ "$cellDeliverTid" = "$ownerTid" ] || then_failed "UD14 Then: cellDeliverTid=[$cellDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$cellDeliverTid" != "$foreignTid" ] || then_failed "UD14 Then: cellDeliverTid=[$cellDeliverTid] equals foreignTid=[$foreignTid]"
  pending_zero_ok "$cellPendAfter" || then_failed "UD14 Then: cellPendAfter=[$cellPendAfter], expected 0"
  waiter_cleared_ok "$cellWaiterAfter" || then_failed "UD14 Then: cellWaiterAfter=[$cellWaiterAfter], expected 0"
  settlement_count_ok "$cellCountFinal" || then_failed "UD14 Then: cellCountFinal=[$cellCountFinal], expected 1"
  bound_field cellLegacyRecv cellLegacyRecv "the UD14 record"
  bound_field cellLegacyFailureVoice cellLegacyFailureVoice "the UD14 record"
  bound_field cellLegacyErrorKind cellLegacyErrorKind "the UD14 record"
  bound_field cellLegacyWorker cellLegacyWorker "the UD14 record"
  bound_field cellLegacyTid cellLegacyTid "the UD14 record"
  bound_field cellLegacySentHex cellLegacySentPayloadHex "the UD14 record"
  bound_field cellLegacySentLen cellLegacySentPayloadLen "the UD14 record"
  bound_field cellLegacyPayloadHex cellLegacyPayloadHex "the UD14 record"
  bound_field cellLegacyPayloadLen cellLegacyPayloadLen "the UD14 record"
  bound_field cellLegacySrcHost cellLegacySrcHost "the UD14 record"
  bound_field cellLegacySrcPort cellLegacySrcPort "the UD14 record"
  bound_field cellLegacySenderHost cellLegacySenderHost "the UD14 record"
  bound_field cellLegacySenderPort cellLegacySenderPort "the UD14 record"
  bound_field cellLegacyDatagramSize cellLegacyDatagramSize "the UD14 record"
  bound_field cellLegacyTruncated cellLegacyTruncated "the UD14 record"
  [ "$cellLegacyRecv" = some ] || then_failed "UD14 Then: cellLegacyRecv=[$cellLegacyRecv], expected some"
  field_is_none "$cellLegacyFailureVoice" || then_failed "UD14 Then: cellLegacyFailureVoice=[$cellLegacyFailureVoice], expected none"
  field_is_none "$cellLegacyErrorKind" || then_failed "UD14 Then: cellLegacyErrorKind=[$cellLegacyErrorKind], expected none"
  is_decimal "$cellLegacyWorker" || then_failed "UD14 Then: cellLegacyWorker=[$cellLegacyWorker] is not decimal"
  [ "$cellLegacyWorker" = 0 ] || then_failed "UD14 Then: cellLegacyWorker=[$cellLegacyWorker], expected 0"
  tid_ok "$cellLegacyTid" || then_failed "UD14 Then: cellLegacyTid=[$cellLegacyTid] is not a nonzero decimal TID"
  [ "$cellLegacyTid" = "$ownerTid" ] || then_failed "UD14 Then: cellLegacyTid=[$cellLegacyTid] is not ownerTid=[$ownerTid]"
  [ "$cellLegacyTid" != "$foreignTid" ] || then_failed "UD14 Then: cellLegacyTid=[$cellLegacyTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$cellLegacySentHex" "$cellLegacySentLen" "UD14 cellLegacy sent payload"
  assert_hex_len "$cellLegacyPayloadHex" "$cellLegacyPayloadLen" "UD14 cellLegacy received payload"
  hex_equal_ok "$cellLegacyPayloadHex" "$cellLegacySentHex" || then_failed "UD14 Then: cellLegacyPayloadHex does not equal cellLegacySentPayloadHex"
  [ "$cellLegacyPayloadLen" = "$cellLegacySentLen" ] || then_failed "UD14 Then: cellLegacyPayloadLen=$cellLegacyPayloadLen, expected $cellLegacySentLen"
  field_is_false "$cellLegacyTruncated" || then_failed "UD14 Then: cellLegacyTruncated=$cellLegacyTruncated, expected false"
  is_decimal "$cellLegacyDatagramSize" || then_failed "UD14 Then: cellLegacyDatagramSize=[$cellLegacyDatagramSize] is not decimal"
  [ "$cellLegacyDatagramSize" = "$cellLegacySentLen" ] || then_failed "UD14 Then: cellLegacyDatagramSize=$cellLegacyDatagramSize, expected $cellLegacySentLen"
  [ "$cellLegacySrcHost" = "$cellLegacySenderHost" ] || then_failed "UD14 Then: cellLegacy source host [$cellLegacySrcHost] is not sender host [$cellLegacySenderHost]"
  [ "$cellLegacySrcPort" = "$cellLegacySenderPort" ] || then_failed "UD14 Then: cellLegacy source port [$cellLegacySrcPort] is not sender port [$cellLegacySenderPort]"
  [ "$cellLegacySenderHost" = "127.0.0.1" ] || then_failed "UD14 Then: cellLegacySenderHost=[$cellLegacySenderHost], expected 127.0.0.1"
  is_decimal "$cellLegacySenderPort" || then_failed "UD14 Then: cellLegacySenderPort=[$cellLegacySenderPort] is not decimal"
  note "UD14|ok|tok=$tokErrorKind|tokNext=$tokNextPayloadLen|cellLegacy=$cellLegacyPayloadLen"
}

check_ud15() {
  local failureVoice ownerWorker ownerTid foreignLane foreignTid
  local parkedPendArmed parkedWaiterArmed closeResult closeErrorKind parkedOutcome parkedErrorKind
  local parkedCount parkedDeliverWorker parkedDeliverTid parkedPendAfter parkedWaiterAfter
  local parkedAdvanceAfter parkedCountAfterLate parkedPendAfterLate parkedWaiterAfterLate
  local closedControlledOutcome closedControlledErrorKind closedControlledCount
  local closedControlledDeliverWorker closedControlledDeliverTid closedControlledPendAfter
  local closedControlledWaiterAfter closedLegacyOutcome closedLegacyErrorKind closedLegacyDeliverWorker
  local closedLegacyDeliverTid legacyCloseRecv legacyCloseFailureVoice legacyCloseErrorKind
  local legacyCloseCount legacyCloseResult legacyCloseCallErrorKind legacyCloseDeliverWorker
  local legacyCloseDeliverTid value
  ud15_detector_control
  build_pinned_controlled_driver UD15
  run_pinned_controlled_driver UD15
  parse_record "$REC" "record:udp|case=UD15|" "the UD15 record"
  require_no_failure "the UD15 record"
  require_all_fields "the UD15 record" failureVoice ownerWorker ownerTid foreignLane foreignTid \
    parkedPendArmed parkedWaiterArmed closeResult closeErrorKind parkedOutcome parkedErrorKind \
    parkedCount parkedDeliverWorker parkedDeliverTid parkedPendAfter parkedWaiterAfter \
    parkedAdvanceAfter parkedCountAfterLate parkedPendAfterLate parkedWaiterAfterLate \
    closedControlledOutcome closedControlledErrorKind closedControlledCount closedControlledDeliverWorker \
    closedControlledDeliverTid closedControlledPendAfter closedControlledWaiterAfter \
    closedLegacyOutcome closedLegacyErrorKind closedLegacyDeliverWorker closedLegacyDeliverTid \
    legacyCloseRecv legacyCloseFailureVoice legacyCloseErrorKind legacyCloseCount legacyCloseResult \
    legacyCloseCallErrorKind legacyCloseDeliverWorker legacyCloseDeliverTid
  bound_field failureVoice failureVoice "the UD15 record"
  field_is_none "$failureVoice" || then_failed "UD15 Then: failureVoice=[$failureVoice], expected none"
  bound_field ownerWorker ownerWorker "the UD15 record"
  bound_field ownerTid ownerTid "the UD15 record"
  bound_field foreignLane foreignLane "the UD15 record"
  bound_field foreignTid foreignTid "the UD15 record"
  for value in ownerWorker foreignLane; do
    is_decimal "${!value}" || then_failed "UD15 Then: $value=${!value} is not a decimal worker index"
  done
  [ "$ownerWorker" = 0 ] || then_failed "UD15 Then: ownerWorker=[$ownerWorker], expected 0"
  [ "$foreignLane" = 1 ] || then_failed "UD15 Then: foreignLane=[$foreignLane], expected 1"
  tid_ok "$ownerTid" || then_failed "UD15 Then: ownerTid=[$ownerTid] is not a nonzero decimal TID"
  tid_ok "$foreignTid" || then_failed "UD15 Then: foreignTid=[$foreignTid] is not a nonzero decimal TID"
  [ "$ownerTid" != "$foreignTid" ] || then_failed "UD15 Then: ownerTid=[$ownerTid] equals foreignTid=[$foreignTid]"
  bound_field parkedPendArmed parkedPendArmed "the UD15 record"
  bound_field parkedWaiterArmed parkedWaiterArmed "the UD15 record"
  bound_field closeResult closeResult "the UD15 record"
  bound_field closeErrorKind closeErrorKind "the UD15 record"
  bound_field parkedOutcome parkedOutcome "the UD15 record"
  bound_field parkedErrorKind parkedErrorKind "the UD15 record"
  bound_field parkedCount parkedCount "the UD15 record"
  bound_field parkedDeliverWorker parkedDeliverWorker "the UD15 record"
  bound_field parkedDeliverTid parkedDeliverTid "the UD15 record"
  bound_field parkedPendAfter parkedPendAfter "the UD15 record"
  bound_field parkedWaiterAfter parkedWaiterAfter "the UD15 record"
  bound_field parkedAdvanceAfter parkedAdvanceAfter "the UD15 record"
  bound_field parkedCountAfterLate parkedCountAfterLate "the UD15 record"
  bound_field parkedPendAfterLate parkedPendAfterLate "the UD15 record"
  bound_field parkedWaiterAfterLate parkedWaiterAfterLate "the UD15 record"
  pending_armed_ok "$parkedPendArmed" || then_failed "UD15 Then: parkedPendArmed=[$parkedPendArmed], expected 1"
  waiter_armed_ok "$parkedWaiterArmed" || then_failed "UD15 Then: parkedWaiterArmed=[$parkedWaiterArmed], expected 1"
  live_success_ok "$closeResult" "$closeErrorKind" ||
    then_failed "UD15 Then: close did not report success (result=$closeResult errorKind=$closeErrorKind)"
  net_error_outcome closed "$parkedOutcome" "$parkedErrorKind" ||
    then_failed "UD15 Then: parked receive was not error/closed (outcome=$parkedOutcome errorKind=$parkedErrorKind)"
  settlement_count_ok "$parkedCount" || then_failed "UD15 Then: parkedCount=[$parkedCount], expected 1"
  is_decimal "$parkedDeliverWorker" || then_failed "UD15 Then: parkedDeliverWorker=[$parkedDeliverWorker] is not decimal"
  [ "$parkedDeliverWorker" = 0 ] || then_failed "UD15 Then: parkedDeliverWorker=[$parkedDeliverWorker], expected 0"
  tid_ok "$parkedDeliverTid" || then_failed "UD15 Then: parkedDeliverTid=[$parkedDeliverTid] is not a nonzero decimal TID"
  [ "$parkedDeliverTid" = "$ownerTid" ] || then_failed "UD15 Then: parkedDeliverTid=[$parkedDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$parkedDeliverTid" != "$foreignTid" ] || then_failed "UD15 Then: parkedDeliverTid=[$parkedDeliverTid] equals foreignTid=[$foreignTid]"
  pending_zero_ok "$parkedPendAfter" || then_failed "UD15 Then: parkedPendAfter=[$parkedPendAfter], expected 0"
  waiter_cleared_ok "$parkedWaiterAfter" || then_failed "UD15 Then: parkedWaiterAfter=[$parkedWaiterAfter], expected 0"
  field_is_false "$parkedAdvanceAfter" || then_failed "UD15 Then: parkedAdvanceAfter=$parkedAdvanceAfter, expected false"
  settlement_count_ok "$parkedCountAfterLate" || then_failed "UD15 Then: parkedCountAfterLate=[$parkedCountAfterLate], expected 1"
  pending_zero_ok "$parkedPendAfterLate" || then_failed "UD15 Then: parkedPendAfterLate=[$parkedPendAfterLate], expected 0"
  waiter_cleared_ok "$parkedWaiterAfterLate" || then_failed "UD15 Then: parkedWaiterAfterLate=[$parkedWaiterAfterLate], expected 0"
  bound_field closedControlledOutcome closedControlledOutcome "the UD15 record"
  bound_field closedControlledErrorKind closedControlledErrorKind "the UD15 record"
  bound_field closedControlledCount closedControlledCount "the UD15 record"
  bound_field closedControlledDeliverWorker closedControlledDeliverWorker "the UD15 record"
  bound_field closedControlledDeliverTid closedControlledDeliverTid "the UD15 record"
  bound_field closedControlledPendAfter closedControlledPendAfter "the UD15 record"
  bound_field closedControlledWaiterAfter closedControlledWaiterAfter "the UD15 record"
  net_error_outcome closed "$closedControlledOutcome" "$closedControlledErrorKind" ||
    then_failed "UD15 Then: closed-handle controlled receive was not error/closed (outcome=$closedControlledOutcome errorKind=$closedControlledErrorKind)"
  settlement_count_ok "$closedControlledCount" || then_failed "UD15 Then: closedControlledCount=[$closedControlledCount], expected 1"
  is_decimal "$closedControlledDeliverWorker" || then_failed "UD15 Then: closedControlledDeliverWorker=[$closedControlledDeliverWorker] is not decimal"
  [ "$closedControlledDeliverWorker" = 0 ] || then_failed "UD15 Then: closedControlledDeliverWorker=[$closedControlledDeliverWorker], expected 0"
  tid_ok "$closedControlledDeliverTid" || then_failed "UD15 Then: closedControlledDeliverTid=[$closedControlledDeliverTid] is not a nonzero decimal TID"
  [ "$closedControlledDeliverTid" = "$ownerTid" ] || then_failed "UD15 Then: closedControlledDeliverTid=[$closedControlledDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$closedControlledDeliverTid" != "$foreignTid" ] || then_failed "UD15 Then: closedControlledDeliverTid=[$closedControlledDeliverTid] equals foreignTid=[$foreignTid]"
  pending_zero_ok "$closedControlledPendAfter" || then_failed "UD15 Then: closedControlledPendAfter=[$closedControlledPendAfter], expected 0"
  waiter_cleared_ok "$closedControlledWaiterAfter" || then_failed "UD15 Then: closedControlledWaiterAfter=[$closedControlledWaiterAfter], expected 0"
  bound_field closedLegacyOutcome closedLegacyOutcome "the UD15 record"
  bound_field closedLegacyErrorKind closedLegacyErrorKind "the UD15 record"
  bound_field closedLegacyDeliverWorker closedLegacyDeliverWorker "the UD15 record"
  bound_field closedLegacyDeliverTid closedLegacyDeliverTid "the UD15 record"
  net_error_outcome closed "$closedLegacyOutcome" "$closedLegacyErrorKind" ||
    then_failed "UD15 Then: closed-handle legacy receive was not error/closed (outcome=$closedLegacyOutcome errorKind=$closedLegacyErrorKind)"
  is_decimal "$closedLegacyDeliverWorker" || then_failed "UD15 Then: closedLegacyDeliverWorker=[$closedLegacyDeliverWorker] is not decimal"
  [ "$closedLegacyDeliverWorker" = 0 ] || then_failed "UD15 Then: closedLegacyDeliverWorker=[$closedLegacyDeliverWorker], expected 0"
  tid_ok "$closedLegacyDeliverTid" || then_failed "UD15 Then: closedLegacyDeliverTid=[$closedLegacyDeliverTid] is not a nonzero decimal TID"
  [ "$closedLegacyDeliverTid" = "$ownerTid" ] || then_failed "UD15 Then: closedLegacyDeliverTid=[$closedLegacyDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$closedLegacyDeliverTid" != "$foreignTid" ] || then_failed "UD15 Then: closedLegacyDeliverTid=[$closedLegacyDeliverTid] equals foreignTid=[$foreignTid]"
  bound_field legacyCloseRecv legacyCloseRecv "the UD15 record"
  bound_field legacyCloseFailureVoice legacyCloseFailureVoice "the UD15 record"
  bound_field legacyCloseErrorKind legacyCloseErrorKind "the UD15 record"
  bound_field legacyCloseCount legacyCloseCount "the UD15 record"
  bound_field legacyCloseResult legacyCloseResult "the UD15 record"
  bound_field legacyCloseCallErrorKind legacyCloseCallErrorKind "the UD15 record"
  bound_field legacyCloseDeliverWorker legacyCloseDeliverWorker "the UD15 record"
  bound_field legacyCloseDeliverTid legacyCloseDeliverTid "the UD15 record"
  [ "$legacyCloseRecv" = none ] || then_failed "UD15 Then: legacyCloseRecv=[$legacyCloseRecv], expected none"
  field_is_none "$legacyCloseFailureVoice" || then_failed "UD15 Then: legacyCloseFailureVoice=[$legacyCloseFailureVoice], expected none"
  field_is_none "$legacyCloseErrorKind" || then_failed "UD15 Then: legacyCloseErrorKind=[$legacyCloseErrorKind], expected none"
  settlement_count_ok "$legacyCloseCount" || then_failed "UD15 Then: legacyCloseCount=[$legacyCloseCount], expected 1"
  live_success_ok "$legacyCloseResult" "$legacyCloseCallErrorKind" ||
    then_failed "UD15 Then: legacy close did not report success (result=$legacyCloseResult errorKind=$legacyCloseCallErrorKind)"
  is_decimal "$legacyCloseDeliverWorker" || then_failed "UD15 Then: legacyCloseDeliverWorker=[$legacyCloseDeliverWorker] is not decimal"
  [ "$legacyCloseDeliverWorker" = 0 ] || then_failed "UD15 Then: legacyCloseDeliverWorker=[$legacyCloseDeliverWorker], expected 0"
  tid_ok "$legacyCloseDeliverTid" || then_failed "UD15 Then: legacyCloseDeliverTid=[$legacyCloseDeliverTid] is not a nonzero decimal TID"
  [ "$legacyCloseDeliverTid" = "$ownerTid" ] || then_failed "UD15 Then: legacyCloseDeliverTid=[$legacyCloseDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$legacyCloseDeliverTid" != "$foreignTid" ] || then_failed "UD15 Then: legacyCloseDeliverTid=[$legacyCloseDeliverTid] equals foreignTid=[$foreignTid]"
  note "UD15|ok|parked=$parkedErrorKind|legacy=$legacyCloseRecv"
}

check_ud16() {
  local failureVoice ownerWorker ownerTid foreignLane foreignTid firstCountBeforeProbe
  local secondControlledOutcome secondControlledErrorKind secondControlledCount
  local secondControlledDeliverWorker secondControlledDeliverTid legacyWhileControlledOutcome
  local legacyWhileControlledErrorKind legacyWhileControlledCount legacyWhileControlledDeliverWorker
  local legacyWhileControlledDeliverTid firstOutcome firstErrorKind firstCount firstDeliverWorker
  local firstDeliverTid firstSentHex firstSentLen firstPayloadHex firstPayloadLen firstSrcHost
  local firstSrcPort firstSenderHost firstSenderPort firstDatagramSize firstTruncated
  local controlledWhileLegacyOutcome controlledWhileLegacyErrorKind controlledWhileLegacyCount
  local controlledWhileLegacyDeliverWorker controlledWhileLegacyDeliverTid legacyRecv
  local legacyFailureVoice legacyErrorKind legacyCount legacyDeliverWorker legacyDeliverTid
  local legacySentHex legacySentLen legacyPayloadHex legacyPayloadLen legacySrcHost legacySrcPort
  local legacySenderHost legacySenderPort legacyDatagramSize legacyTruncated value
  ud16_detector_control
  build_pinned_controlled_driver UD16
  run_pinned_controlled_driver UD16
  parse_record "$REC" "record:udp|case=UD16|" "the UD16 record"
  require_no_failure "the UD16 record"
  require_all_fields "the UD16 record" failureVoice ownerWorker ownerTid foreignLane foreignTid \
    firstCountBeforeProbe secondControlledOutcome secondControlledErrorKind secondControlledCount \
    secondControlledDeliverWorker secondControlledDeliverTid legacyWhileControlledOutcome \
    legacyWhileControlledErrorKind legacyWhileControlledCount legacyWhileControlledDeliverWorker \
    legacyWhileControlledDeliverTid firstOutcome firstErrorKind firstCount firstDeliverWorker \
    firstDeliverTid firstSentPayloadHex firstSentPayloadLen firstPayloadHex firstPayloadLen \
    firstSrcHost firstSrcPort firstSenderHost firstSenderPort firstDatagramSize firstTruncated \
    controlledWhileLegacyOutcome controlledWhileLegacyErrorKind controlledWhileLegacyCount \
    controlledWhileLegacyDeliverWorker controlledWhileLegacyDeliverTid legacyRecv legacyFailureVoice \
    legacyErrorKind legacyCount legacyDeliverWorker legacyDeliverTid legacySentPayloadHex \
    legacySentPayloadLen legacyPayloadHex legacyPayloadLen legacySrcHost legacySrcPort \
    legacySenderHost legacySenderPort legacyDatagramSize legacyTruncated
  bound_field failureVoice failureVoice "the UD16 record"
  field_is_none "$failureVoice" || then_failed "UD16 Then: failureVoice=[$failureVoice], expected none"
  bound_field ownerWorker ownerWorker "the UD16 record"
  bound_field ownerTid ownerTid "the UD16 record"
  bound_field foreignLane foreignLane "the UD16 record"
  bound_field foreignTid foreignTid "the UD16 record"
  for value in ownerWorker foreignLane; do
    is_decimal "${!value}" || then_failed "UD16 Then: $value=${!value} is not a decimal worker index"
  done
  [ "$ownerWorker" = 0 ] || then_failed "UD16 Then: ownerWorker=[$ownerWorker], expected 0"
  [ "$foreignLane" = 1 ] || then_failed "UD16 Then: foreignLane=[$foreignLane], expected 1"
  tid_ok "$ownerTid" || then_failed "UD16 Then: ownerTid=[$ownerTid] is not a nonzero decimal TID"
  tid_ok "$foreignTid" || then_failed "UD16 Then: foreignTid=[$foreignTid] is not a nonzero decimal TID"
  [ "$ownerTid" != "$foreignTid" ] || then_failed "UD16 Then: ownerTid=[$ownerTid] equals foreignTid=[$foreignTid]"
  bound_field firstCountBeforeProbe firstCountBeforeProbe "the UD16 record"
  [ "$firstCountBeforeProbe" = 0 ] || then_failed "UD16 Then: firstCountBeforeProbe=[$firstCountBeforeProbe], expected 0"
  bound_field secondControlledOutcome secondControlledOutcome "the UD16 record"
  bound_field secondControlledErrorKind secondControlledErrorKind "the UD16 record"
  bound_field secondControlledCount secondControlledCount "the UD16 record"
  bound_field secondControlledDeliverWorker secondControlledDeliverWorker "the UD16 record"
  bound_field secondControlledDeliverTid secondControlledDeliverTid "the UD16 record"
  net_error_outcome busy "$secondControlledOutcome" "$secondControlledErrorKind" ||
    then_failed "UD16 Then: second controlled receive was not error/busy (outcome=$secondControlledOutcome errorKind=$secondControlledErrorKind)"
  settlement_count_ok "$secondControlledCount" || then_failed "UD16 Then: secondControlledCount=[$secondControlledCount], expected 1"
  is_decimal "$secondControlledDeliverWorker" || then_failed "UD16 Then: secondControlledDeliverWorker=[$secondControlledDeliverWorker] is not decimal"
  [ "$secondControlledDeliverWorker" = 0 ] || then_failed "UD16 Then: secondControlledDeliverWorker=[$secondControlledDeliverWorker], expected 0"
  tid_ok "$secondControlledDeliverTid" || then_failed "UD16 Then: secondControlledDeliverTid=[$secondControlledDeliverTid] is not a nonzero decimal TID"
  [ "$secondControlledDeliverTid" = "$ownerTid" ] || then_failed "UD16 Then: secondControlledDeliverTid=[$secondControlledDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$secondControlledDeliverTid" != "$foreignTid" ] || then_failed "UD16 Then: secondControlledDeliverTid=[$secondControlledDeliverTid] equals foreignTid=[$foreignTid]"
  bound_field legacyWhileControlledOutcome legacyWhileControlledOutcome "the UD16 record"
  bound_field legacyWhileControlledErrorKind legacyWhileControlledErrorKind "the UD16 record"
  bound_field legacyWhileControlledCount legacyWhileControlledCount "the UD16 record"
  bound_field legacyWhileControlledDeliverWorker legacyWhileControlledDeliverWorker "the UD16 record"
  bound_field legacyWhileControlledDeliverTid legacyWhileControlledDeliverTid "the UD16 record"
  net_error_outcome busy "$legacyWhileControlledOutcome" "$legacyWhileControlledErrorKind" ||
    then_failed "UD16 Then: legacy recvFrom while controlled was parked was not error/busy (outcome=$legacyWhileControlledOutcome errorKind=$legacyWhileControlledErrorKind)"
  settlement_count_ok "$legacyWhileControlledCount" || then_failed "UD16 Then: legacyWhileControlledCount=[$legacyWhileControlledCount], expected 1"
  is_decimal "$legacyWhileControlledDeliverWorker" || then_failed "UD16 Then: legacyWhileControlledDeliverWorker=[$legacyWhileControlledDeliverWorker] is not decimal"
  [ "$legacyWhileControlledDeliverWorker" = 0 ] || then_failed "UD16 Then: legacyWhileControlledDeliverWorker=[$legacyWhileControlledDeliverWorker], expected 0"
  tid_ok "$legacyWhileControlledDeliverTid" || then_failed "UD16 Then: legacyWhileControlledDeliverTid=[$legacyWhileControlledDeliverTid] is not a nonzero decimal TID"
  [ "$legacyWhileControlledDeliverTid" = "$ownerTid" ] || then_failed "UD16 Then: legacyWhileControlledDeliverTid=[$legacyWhileControlledDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$legacyWhileControlledDeliverTid" != "$foreignTid" ] || then_failed "UD16 Then: legacyWhileControlledDeliverTid=[$legacyWhileControlledDeliverTid] equals foreignTid=[$foreignTid]"
  bound_field firstOutcome firstOutcome "the UD16 record"
  bound_field firstErrorKind firstErrorKind "the UD16 record"
  bound_field firstCount firstCount "the UD16 record"
  bound_field firstDeliverWorker firstDeliverWorker "the UD16 record"
  bound_field firstDeliverTid firstDeliverTid "the UD16 record"
  bound_field firstSentHex firstSentPayloadHex "the UD16 record"
  bound_field firstSentLen firstSentPayloadLen "the UD16 record"
  bound_field firstPayloadHex firstPayloadHex "the UD16 record"
  bound_field firstPayloadLen firstPayloadLen "the UD16 record"
  bound_field firstSrcHost firstSrcHost "the UD16 record"
  bound_field firstSrcPort firstSrcPort "the UD16 record"
  bound_field firstSenderHost firstSenderHost "the UD16 record"
  bound_field firstSenderPort firstSenderPort "the UD16 record"
  bound_field firstDatagramSize firstDatagramSize "the UD16 record"
  bound_field firstTruncated firstTruncated "the UD16 record"
  net_ok_outcome "$firstOutcome" "$firstErrorKind" ||
    then_failed "UD16 Then: first controlled receive was not ok/none (outcome=$firstOutcome errorKind=$firstErrorKind)"
  settlement_count_ok "$firstCount" || then_failed "UD16 Then: firstCount=[$firstCount], expected 1"
  is_decimal "$firstDeliverWorker" || then_failed "UD16 Then: firstDeliverWorker=[$firstDeliverWorker] is not decimal"
  [ "$firstDeliverWorker" = 0 ] || then_failed "UD16 Then: firstDeliverWorker=[$firstDeliverWorker], expected 0"
  tid_ok "$firstDeliverTid" || then_failed "UD16 Then: firstDeliverTid=[$firstDeliverTid] is not a nonzero decimal TID"
  [ "$firstDeliverTid" = "$ownerTid" ] || then_failed "UD16 Then: firstDeliverTid=[$firstDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$firstDeliverTid" != "$foreignTid" ] || then_failed "UD16 Then: firstDeliverTid=[$firstDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$firstSentHex" "$firstSentLen" "UD16 first sent payload"
  assert_hex_len "$firstPayloadHex" "$firstPayloadLen" "UD16 first received payload"
  hex_equal_ok "$firstPayloadHex" "$firstSentHex" || then_failed "UD16 Then: firstPayloadHex does not equal firstSentPayloadHex"
  [ "$firstPayloadLen" = "$firstSentLen" ] || then_failed "UD16 Then: firstPayloadLen=$firstPayloadLen, expected $firstSentLen"
  field_is_false "$firstTruncated" || then_failed "UD16 Then: firstTruncated=$firstTruncated, expected false"
  is_decimal "$firstDatagramSize" || then_failed "UD16 Then: firstDatagramSize=[$firstDatagramSize] is not decimal"
  [ "$firstDatagramSize" = "$firstPayloadLen" ] || then_failed "UD16 Then: firstDatagramSize=$firstDatagramSize, expected $firstPayloadLen"
  [ "$firstSrcHost" = "$firstSenderHost" ] || then_failed "UD16 Then: first source host [$firstSrcHost] is not sender host [$firstSenderHost]"
  [ "$firstSrcPort" = "$firstSenderPort" ] || then_failed "UD16 Then: first source port [$firstSrcPort] is not sender port [$firstSenderPort]"
  [ "$firstSenderHost" = "127.0.0.1" ] || then_failed "UD16 Then: firstSenderHost=[$firstSenderHost], expected 127.0.0.1"
  is_decimal "$firstSenderPort" || then_failed "UD16 Then: firstSenderPort=[$firstSenderPort] is not decimal"
  bound_field controlledWhileLegacyOutcome controlledWhileLegacyOutcome "the UD16 record"
  bound_field controlledWhileLegacyErrorKind controlledWhileLegacyErrorKind "the UD16 record"
  bound_field controlledWhileLegacyCount controlledWhileLegacyCount "the UD16 record"
  bound_field controlledWhileLegacyDeliverWorker controlledWhileLegacyDeliverWorker "the UD16 record"
  bound_field controlledWhileLegacyDeliverTid controlledWhileLegacyDeliverTid "the UD16 record"
  net_error_outcome busy "$controlledWhileLegacyOutcome" "$controlledWhileLegacyErrorKind" ||
    then_failed "UD16 Then: controlled receive while legacy was parked was not error/busy (outcome=$controlledWhileLegacyOutcome errorKind=$controlledWhileLegacyErrorKind)"
  settlement_count_ok "$controlledWhileLegacyCount" || then_failed "UD16 Then: controlledWhileLegacyCount=[$controlledWhileLegacyCount], expected 1"
  is_decimal "$controlledWhileLegacyDeliverWorker" || then_failed "UD16 Then: controlledWhileLegacyDeliverWorker=[$controlledWhileLegacyDeliverWorker] is not decimal"
  [ "$controlledWhileLegacyDeliverWorker" = 0 ] || then_failed "UD16 Then: controlledWhileLegacyDeliverWorker=[$controlledWhileLegacyDeliverWorker], expected 0"
  tid_ok "$controlledWhileLegacyDeliverTid" || then_failed "UD16 Then: controlledWhileLegacyDeliverTid=[$controlledWhileLegacyDeliverTid] is not a nonzero decimal TID"
  [ "$controlledWhileLegacyDeliverTid" = "$ownerTid" ] || then_failed "UD16 Then: controlledWhileLegacyDeliverTid=[$controlledWhileLegacyDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$controlledWhileLegacyDeliverTid" != "$foreignTid" ] || then_failed "UD16 Then: controlledWhileLegacyDeliverTid=[$controlledWhileLegacyDeliverTid] equals foreignTid=[$foreignTid]"
  bound_field legacyRecv legacyRecv "the UD16 record"
  bound_field legacyFailureVoice legacyFailureVoice "the UD16 record"
  bound_field legacyErrorKind legacyErrorKind "the UD16 record"
  bound_field legacyCount legacyCount "the UD16 record"
  bound_field legacyDeliverWorker legacyDeliverWorker "the UD16 record"
  bound_field legacyDeliverTid legacyDeliverTid "the UD16 record"
  bound_field legacySentHex legacySentPayloadHex "the UD16 record"
  bound_field legacySentLen legacySentPayloadLen "the UD16 record"
  bound_field legacyPayloadHex legacyPayloadHex "the UD16 record"
  bound_field legacyPayloadLen legacyPayloadLen "the UD16 record"
  bound_field legacySrcHost legacySrcHost "the UD16 record"
  bound_field legacySrcPort legacySrcPort "the UD16 record"
  bound_field legacySenderHost legacySenderHost "the UD16 record"
  bound_field legacySenderPort legacySenderPort "the UD16 record"
  bound_field legacyDatagramSize legacyDatagramSize "the UD16 record"
  bound_field legacyTruncated legacyTruncated "the UD16 record"
  [ "$legacyRecv" = some ] || then_failed "UD16 Then: legacyRecv=[$legacyRecv], expected some"
  field_is_none "$legacyFailureVoice" || then_failed "UD16 Then: legacyFailureVoice=[$legacyFailureVoice], expected none"
  field_is_none "$legacyErrorKind" || then_failed "UD16 Then: legacyErrorKind=[$legacyErrorKind], expected none"
  settlement_count_ok "$legacyCount" || then_failed "UD16 Then: legacyCount=[$legacyCount], expected 1"
  is_decimal "$legacyDeliverWorker" || then_failed "UD16 Then: legacyDeliverWorker=[$legacyDeliverWorker] is not decimal"
  [ "$legacyDeliverWorker" = 0 ] || then_failed "UD16 Then: legacyDeliverWorker=[$legacyDeliverWorker], expected 0"
  tid_ok "$legacyDeliverTid" || then_failed "UD16 Then: legacyDeliverTid=[$legacyDeliverTid] is not a nonzero decimal TID"
  [ "$legacyDeliverTid" = "$ownerTid" ] || then_failed "UD16 Then: legacyDeliverTid=[$legacyDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$legacyDeliverTid" != "$foreignTid" ] || then_failed "UD16 Then: legacyDeliverTid=[$legacyDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$legacySentHex" "$legacySentLen" "UD16 legacy sent payload"
  assert_hex_len "$legacyPayloadHex" "$legacyPayloadLen" "UD16 legacy received payload"
  hex_equal_ok "$legacyPayloadHex" "$legacySentHex" || then_failed "UD16 Then: legacyPayloadHex does not equal legacySentPayloadHex"
  [ "$legacyPayloadLen" = "$legacySentLen" ] || then_failed "UD16 Then: legacyPayloadLen=$legacyPayloadLen, expected $legacySentLen"
  field_is_false "$legacyTruncated" || then_failed "UD16 Then: legacyTruncated=$legacyTruncated, expected false"
  is_decimal "$legacyDatagramSize" || then_failed "UD16 Then: legacyDatagramSize=[$legacyDatagramSize] is not decimal"
  [ "$legacyDatagramSize" = "$legacyPayloadLen" ] || then_failed "UD16 Then: legacyDatagramSize=$legacyDatagramSize, expected $legacyPayloadLen"
  [ "$legacySrcHost" = "$legacySenderHost" ] || then_failed "UD16 Then: legacy source host [$legacySrcHost] is not sender host [$legacySenderHost]"
  [ "$legacySrcPort" = "$legacySenderPort" ] || then_failed "UD16 Then: legacy source port [$legacySrcPort] is not sender port [$legacySenderPort]"
  [ "$legacySenderHost" = "127.0.0.1" ] || then_failed "UD16 Then: legacySenderHost=[$legacySenderHost], expected 127.0.0.1"
  is_decimal "$legacySenderPort" || then_failed "UD16 Then: legacySenderPort=[$legacySenderPort] is not decimal"
  note "UD16|ok|first=$firstPayloadLen|legacy=$legacyPayloadLen"
}

check_ud17() {
  local failureVoice ownerWorker ownerTid foreignLane foreignTid attemptWorker attemptTid
  local ownerParkedCountBefore ownerParkedCountAfter withRefusalOutcome withRefusalErrorKind
  local withRefusalVoice recvRefusalOutcome recvRefusalErrorKind recvRefusalVoice sendRefusalOutcome
  local sendRefusalErrorKind sendRefusalVoice closeRefusalOutcome closeRefusalErrorKind
  local closeRefusalVoice attemptHex attemptLen controlOutcome controlErrorKind controlCount
  local controlSentHex controlSentLen controlPayloadHex controlPayloadLen controlSrcHost controlSrcPort
  local controlSenderHost controlSenderPort controlDatagramSize controlTruncated
  local controlDeliverWorker controlDeliverTid ownerCloseOutcome ownerCloseErrorKind
  local closedWithAttemptWorker closedWithRefusalOutcome closedWithRefusalErrorKind closedWithRefusalVoice
  local pa po expected value
  ud17_detector_control
  build_pinned_controlled_driver UD17
  run_pinned_controlled_driver UD17
  parse_record "$REC" "record:udp|case=UD17|" "the UD17 record"
  require_no_failure "the UD17 record"
  require_all_fields "the UD17 record" failureVoice ownerWorker ownerTid foreignLane foreignTid \
    attemptWorker attemptTid ownerParkedCountBefore ownerParkedCountAfter withRefusalOutcome \
    withRefusalErrorKind withRefusalVoice recvRefusalOutcome recvRefusalErrorKind recvRefusalVoice \
    sendRefusalOutcome sendRefusalErrorKind sendRefusalVoice closeRefusalOutcome closeRefusalErrorKind \
    closeRefusalVoice attemptPayloadHex attemptPayloadLen controlOutcome controlErrorKind controlCount \
    controlSentPayloadHex controlSentPayloadLen controlPayloadHex controlPayloadLen controlSrcHost \
    controlSrcPort controlSenderHost controlSenderPort controlDatagramSize controlTruncated \
    controlDeliverWorker controlDeliverTid ownerCloseOutcome ownerCloseErrorKind closedWithAttemptWorker \
    closedWithRefusalOutcome closedWithRefusalErrorKind closedWithRefusalVoice
  bound_field failureVoice failureVoice "the UD17 record"
  field_is_none "$failureVoice" || then_failed "UD17 Then: failureVoice=[$failureVoice], expected none"
  bound_field ownerWorker ownerWorker "the UD17 record"
  bound_field ownerTid ownerTid "the UD17 record"
  bound_field foreignLane foreignLane "the UD17 record"
  bound_field foreignTid foreignTid "the UD17 record"
  for value in ownerWorker foreignLane; do
    is_decimal "${!value}" || then_failed "UD17 Then: $value=${!value} is not a decimal worker index"
  done
  [ "$ownerWorker" = 0 ] || then_failed "UD17 Then: ownerWorker=[$ownerWorker], expected 0"
  [ "$foreignLane" = 1 ] || then_failed "UD17 Then: foreignLane=[$foreignLane], expected 1"
  tid_ok "$ownerTid" || then_failed "UD17 Then: ownerTid=[$ownerTid] is not a nonzero decimal TID"
  tid_ok "$foreignTid" || then_failed "UD17 Then: foreignTid=[$foreignTid] is not a nonzero decimal TID"
  [ "$ownerTid" != "$foreignTid" ] || then_failed "UD17 Then: ownerTid=[$ownerTid] equals foreignTid=[$foreignTid]"
  bound_field attemptWorker attemptWorker "the UD17 record"
  bound_field attemptTid attemptTid "the UD17 record"
  is_decimal "$attemptWorker" || then_failed "UD17 Then: attemptWorker=[$attemptWorker] is not decimal"
  [ "$attemptWorker" = "$foreignLane" ] || then_failed "UD17 Then: attemptWorker=[$attemptWorker] is not foreignLane=[$foreignLane]"
  [ "$attemptWorker" = 1 ] || then_failed "UD17 Then: attemptWorker=[$attemptWorker], expected 1"
  [ "$attemptWorker" != "$ownerWorker" ] || then_failed "UD17 Then: attemptWorker=[$attemptWorker] equals ownerWorker=[$ownerWorker]"
  tid_ok "$attemptTid" || then_failed "UD17 Then: attemptTid=[$attemptTid] is not a nonzero decimal TID"
  [ "$attemptTid" = "$foreignTid" ] || then_failed "UD17 Then: attemptTid=[$attemptTid] is not foreignTid=[$foreignTid]"
  [ "$attemptTid" != "$ownerTid" ] || then_failed "UD17 Then: attemptTid=[$attemptTid] equals ownerTid=[$ownerTid]"
  bound_field ownerParkedCountBefore ownerParkedCountBefore "the UD17 record"
  bound_field ownerParkedCountAfter ownerParkedCountAfter "the UD17 record"
  [ "$ownerParkedCountBefore" = 0 ] || then_failed "UD17 Then: ownerParkedCountBefore=[$ownerParkedCountBefore], expected 0"
  [ "$ownerParkedCountAfter" = 0 ] || then_failed "UD17 Then: ownerParkedCountAfter=[$ownerParkedCountAfter], expected 0"
  bound_field withRefusalOutcome withRefusalOutcome "the UD17 record"
  bound_field withRefusalErrorKind withRefusalErrorKind "the UD17 record"
  bound_field withRefusalVoice withRefusalVoice "the UD17 record"
  net_error_outcome io "$withRefusalOutcome" "$withRefusalErrorKind" ||
    then_failed "UD17 Then: off-owner recvFromWith? was not error/io (outcome=$withRefusalOutcome errorKind=$withRefusalErrorKind)"
  if ! recv_with_refusal_parse "Udp.PinnedClient.recvFromWith?" "$withRefusalVoice"; then
    then_failed "UD17 Then: withRefusalVoice is not the Udp.PinnedClient.recvFromWith? owner-refusal voice: [$withRefusalVoice]"
  fi
  pa="$PARSED_ATTEMPT"
  po="$PARSED_OWNER"
  [ "$pa" = "$attemptWorker" ] || then_failed "UD17 Then: recvFromWith? refusal names attempt worker [$pa], not [$attemptWorker]"
  [ "$po" = "$ownerWorker" ] || then_failed "UD17 Then: recvFromWith? refusal names owner worker [$po], not [$ownerWorker]"
  [ "$pa" != "$po" ] || then_failed "UD17 Then: recvFromWith? refusal binds the same worker on both sides: [$withRefusalVoice]"
  expected="Udp.PinnedClient.recvFromWith?: the step is firing on worker ${attemptWorker}, not the client's owner worker ${ownerWorker} (or it is on another executor); run the operation on the client's owner lane"
  [ "$withRefusalVoice" = "$expected" ] ||
    then_failed "UD17 Then: the recvFromWith? refusal text [$withRefusalVoice] is not the exact sentence [$expected]"
  bound_field recvRefusalOutcome recvRefusalOutcome "the UD17 record"
  bound_field recvRefusalErrorKind recvRefusalErrorKind "the UD17 record"
  bound_field recvRefusalVoice recvRefusalVoice "the UD17 record"
  net_error_outcome io "$recvRefusalOutcome" "$recvRefusalErrorKind" ||
    then_failed "UD17 Then: off-owner legacy recvFrom was not error/io (outcome=$recvRefusalOutcome errorKind=$recvRefusalErrorKind)"
  lane_refusal_parse "Udp.PinnedClient.recvFrom" "$recvRefusalVoice" ||
    then_failed "UD17 Then: recvRefusalVoice is not the recvFrom owner-refusal voice: [$recvRefusalVoice]"
  pa="$PARSED_ATTEMPT"
  po="$PARSED_OWNER"
  [ "$pa" = "$attemptWorker" ] && [ "$po" = "$ownerWorker" ] && [ "$pa" != "$po" ] ||
    then_failed "UD17 Then: recvFrom refusal operands attempt=[$pa] owner=[$po] are not [$attemptWorker]/[$ownerWorker]"
  expected="Udp.PinnedClient.recvFrom: the step is firing on worker ${attemptWorker}, not the client's owner worker ${ownerWorker} (or it is on another executor); run the operation on the client's owner lane"
  [ "$recvRefusalVoice" = "$expected" ] ||
    then_failed "UD17 Then: the recvFrom refusal text [$recvRefusalVoice] is not the exact sentence [$expected]"
  bound_field sendRefusalOutcome sendRefusalOutcome "the UD17 record"
  bound_field sendRefusalErrorKind sendRefusalErrorKind "the UD17 record"
  bound_field sendRefusalVoice sendRefusalVoice "the UD17 record"
  net_error_outcome io "$sendRefusalOutcome" "$sendRefusalErrorKind" ||
    then_failed "UD17 Then: off-owner sendTo was not error/io (outcome=$sendRefusalOutcome errorKind=$sendRefusalErrorKind)"
  lane_refusal_parse "Udp.PinnedClient.sendTo" "$sendRefusalVoice" ||
    then_failed "UD17 Then: sendRefusalVoice is not the sendTo owner-refusal voice: [$sendRefusalVoice]"
  pa="$PARSED_ATTEMPT"
  po="$PARSED_OWNER"
  [ "$pa" = "$attemptWorker" ] && [ "$po" = "$ownerWorker" ] && [ "$pa" != "$po" ] ||
    then_failed "UD17 Then: sendTo refusal operands attempt=[$pa] owner=[$po] are not [$attemptWorker]/[$ownerWorker]"
  expected="Udp.PinnedClient.sendTo: the step is firing on worker ${attemptWorker}, not the client's owner worker ${ownerWorker} (or it is on another executor); run the operation on the client's owner lane"
  [ "$sendRefusalVoice" = "$expected" ] ||
    then_failed "UD17 Then: the sendTo refusal text [$sendRefusalVoice] is not the exact sentence [$expected]"
  bound_field closeRefusalOutcome closeRefusalOutcome "the UD17 record"
  bound_field closeRefusalErrorKind closeRefusalErrorKind "the UD17 record"
  bound_field closeRefusalVoice closeRefusalVoice "the UD17 record"
  net_error_outcome io "$closeRefusalOutcome" "$closeRefusalErrorKind" ||
    then_failed "UD17 Then: off-owner close was not error/io (outcome=$closeRefusalOutcome errorKind=$closeRefusalErrorKind)"
  lane_refusal_parse "Udp.PinnedClient.close" "$closeRefusalVoice" ||
    then_failed "UD17 Then: closeRefusalVoice is not the close owner-refusal voice: [$closeRefusalVoice]"
  pa="$PARSED_ATTEMPT"
  po="$PARSED_OWNER"
  [ "$pa" = "$attemptWorker" ] && [ "$po" = "$ownerWorker" ] && [ "$pa" != "$po" ] ||
    then_failed "UD17 Then: close refusal operands attempt=[$pa] owner=[$po] are not [$attemptWorker]/[$ownerWorker]"
  expected="Udp.PinnedClient.close: the step is firing on worker ${attemptWorker}, not the client's owner worker ${ownerWorker} (or it is on another executor); run the operation on the client's owner lane"
  [ "$closeRefusalVoice" = "$expected" ] ||
    then_failed "UD17 Then: the close refusal text [$closeRefusalVoice] is not the exact sentence [$expected]"
  bound_field attemptHex attemptPayloadHex "the UD17 record"
  bound_field attemptLen attemptPayloadLen "the UD17 record"
  assert_hex_len "$attemptHex" "$attemptLen" "UD17 attempt payload"
  bound_field controlOutcome controlOutcome "the UD17 record"
  bound_field controlErrorKind controlErrorKind "the UD17 record"
  bound_field controlCount controlCount "the UD17 record"
  bound_field controlSentHex controlSentPayloadHex "the UD17 record"
  bound_field controlSentLen controlSentPayloadLen "the UD17 record"
  bound_field controlPayloadHex controlPayloadHex "the UD17 record"
  bound_field controlPayloadLen controlPayloadLen "the UD17 record"
  bound_field controlSrcHost controlSrcHost "the UD17 record"
  bound_field controlSrcPort controlSrcPort "the UD17 record"
  bound_field controlSenderHost controlSenderHost "the UD17 record"
  bound_field controlSenderPort controlSenderPort "the UD17 record"
  bound_field controlDatagramSize controlDatagramSize "the UD17 record"
  bound_field controlTruncated controlTruncated "the UD17 record"
  bound_field controlDeliverWorker controlDeliverWorker "the UD17 record"
  bound_field controlDeliverTid controlDeliverTid "the UD17 record"
  net_ok_outcome "$controlOutcome" "$controlErrorKind" ||
    then_failed "UD17 Then: owner control receive was not ok/none (outcome=$controlOutcome errorKind=$controlErrorKind)"
  settlement_count_ok "$controlCount" || then_failed "UD17 Then: controlCount=[$controlCount], expected 1"
  is_decimal "$controlDeliverWorker" || then_failed "UD17 Then: controlDeliverWorker=[$controlDeliverWorker] is not decimal"
  [ "$controlDeliverWorker" = 0 ] || then_failed "UD17 Then: controlDeliverWorker=[$controlDeliverWorker], expected 0"
  tid_ok "$controlDeliverTid" || then_failed "UD17 Then: controlDeliverTid=[$controlDeliverTid] is not a nonzero decimal TID"
  [ "$controlDeliverTid" = "$ownerTid" ] || then_failed "UD17 Then: controlDeliverTid=[$controlDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$controlDeliverTid" != "$foreignTid" ] || then_failed "UD17 Then: controlDeliverTid=[$controlDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$controlSentHex" "$controlSentLen" "UD17 control sent payload"
  assert_hex_len "$controlPayloadHex" "$controlPayloadLen" "UD17 control received payload"
  hex_equal_ok "$controlPayloadHex" "$controlSentHex" || then_failed "UD17 Then: controlPayloadHex does not equal controlSentPayloadHex"
  if hex_equal_ok "$controlPayloadHex" "$attemptHex"; then
    then_failed "UD17 Then: the refused off-owner attempt payload was delivered"
  fi
  [ "$controlPayloadLen" = "$controlSentLen" ] || then_failed "UD17 Then: controlPayloadLen=$controlPayloadLen, expected $controlSentLen"
  field_is_false "$controlTruncated" || then_failed "UD17 Then: controlTruncated=$controlTruncated, expected false"
  is_decimal "$controlDatagramSize" || then_failed "UD17 Then: controlDatagramSize=[$controlDatagramSize] is not decimal"
  [ "$controlDatagramSize" = "$controlPayloadLen" ] || then_failed "UD17 Then: controlDatagramSize=$controlDatagramSize, expected $controlPayloadLen"
  [ "$controlSrcHost" = "$controlSenderHost" ] || then_failed "UD17 Then: control source host [$controlSrcHost] is not sender host [$controlSenderHost]"
  [ "$controlSrcPort" = "$controlSenderPort" ] || then_failed "UD17 Then: control source port [$controlSrcPort] is not sender port [$controlSenderPort]"
  [ "$controlSenderHost" = "127.0.0.1" ] || then_failed "UD17 Then: controlSenderHost=[$controlSenderHost], expected 127.0.0.1"
  is_decimal "$controlSenderPort" || then_failed "UD17 Then: controlSenderPort=[$controlSenderPort] is not decimal"
  bound_field ownerCloseOutcome ownerCloseOutcome "the UD17 record"
  bound_field ownerCloseErrorKind ownerCloseErrorKind "the UD17 record"
  live_success_ok "$ownerCloseOutcome" "$ownerCloseErrorKind" ||
    then_failed "UD17 Then: owner close did not report success (result=$ownerCloseOutcome errorKind=$ownerCloseErrorKind)"
  bound_field closedWithAttemptWorker closedWithAttemptWorker "the UD17 record"
  bound_field closedWithRefusalOutcome closedWithRefusalOutcome "the UD17 record"
  bound_field closedWithRefusalErrorKind closedWithRefusalErrorKind "the UD17 record"
  bound_field closedWithRefusalVoice closedWithRefusalVoice "the UD17 record"
  is_decimal "$closedWithAttemptWorker" || then_failed "UD17 Then: closedWithAttemptWorker=[$closedWithAttemptWorker] is not decimal"
  [ "$closedWithAttemptWorker" = "$foreignLane" ] || then_failed "UD17 Then: closedWithAttemptWorker=[$closedWithAttemptWorker] is not foreignLane=[$foreignLane]"
  [ "$closedWithAttemptWorker" = 1 ] || then_failed "UD17 Then: closedWithAttemptWorker=[$closedWithAttemptWorker], expected 1"
  [ "$closedWithAttemptWorker" != "$ownerWorker" ] || then_failed "UD17 Then: closedWithAttemptWorker=[$closedWithAttemptWorker] equals ownerWorker=[$ownerWorker]"
  net_error_outcome io "$closedWithRefusalOutcome" "$closedWithRefusalErrorKind" ||
    then_failed "UD17 Then: off-owner recvFromWith? on the closed handle was not error/io (outcome=$closedWithRefusalOutcome errorKind=$closedWithRefusalErrorKind)"
  if ! recv_with_refusal_parse "Udp.PinnedClient.recvFromWith?" "$closedWithRefusalVoice"; then
    then_failed "UD17 Then: closedWithRefusalVoice is not the Udp.PinnedClient.recvFromWith? owner-refusal voice: [$closedWithRefusalVoice]"
  fi
  pa="$PARSED_ATTEMPT"
  po="$PARSED_OWNER"
  [ "$pa" = "$closedWithAttemptWorker" ] || then_failed "UD17 Then: closed-handle refusal names attempt worker [$pa], not [$closedWithAttemptWorker]"
  [ "$po" = "$ownerWorker" ] || then_failed "UD17 Then: closed-handle refusal names owner worker [$po], not [$ownerWorker]"
  [ "$pa" != "$po" ] || then_failed "UD17 Then: closed-handle refusal binds the same worker on both sides: [$closedWithRefusalVoice]"
  expected="Udp.PinnedClient.recvFromWith?: the step is firing on worker ${closedWithAttemptWorker}, not the client's owner worker ${ownerWorker} (or it is on another executor); run the operation on the client's owner lane"
  [ "$closedWithRefusalVoice" = "$expected" ] ||
    then_failed "UD17 Then: the closed-handle refusal text [$closedWithRefusalVoice] is not the exact sentence [$expected]"
  note "UD17|ok|attempt=$attemptWorker|withRefusal=$withRefusalErrorKind|control=$controlPayloadLen"
}

check_ud18() {
  local failureVoice ownerWorker ownerTid foreignLane foreignTid liveOutcome liveErrorKind liveCount
  local liveDeliverWorker liveDeliverTid postOutcome postErrorKind postCount postDeliverWorker
  local postDeliverTid postSentHex postSentLen postPayloadHex postPayloadLen postSrcHost postSrcPort
  local postSenderHost postSenderPort postDatagramSize postTruncated value
  ud18_detector_control
  build_pinned_controlled_driver UD18
  run_pinned_controlled_driver UD18
  parse_record "$REC" "record:udp|case=UD18|" "the UD18 record"
  require_no_failure "the UD18 record"
  require_all_fields "the UD18 record" failureVoice ownerWorker ownerTid foreignLane foreignTid \
    liveOutcome liveErrorKind liveCount liveDeliverWorker liveDeliverTid postOutcome postErrorKind \
    postCount postDeliverWorker postDeliverTid postSentPayloadHex postSentPayloadLen postPayloadHex \
    postPayloadLen postSrcHost postSrcPort postSenderHost postSenderPort postDatagramSize postTruncated
  bound_field failureVoice failureVoice "the UD18 record"
  field_is_none "$failureVoice" || then_failed "UD18 Then: failureVoice=[$failureVoice], expected none"
  bound_field ownerWorker ownerWorker "the UD18 record"
  bound_field ownerTid ownerTid "the UD18 record"
  bound_field foreignLane foreignLane "the UD18 record"
  bound_field foreignTid foreignTid "the UD18 record"
  for value in ownerWorker foreignLane; do
    is_decimal "${!value}" || then_failed "UD18 Then: $value=${!value} is not a decimal worker index"
  done
  [ "$ownerWorker" = 0 ] || then_failed "UD18 Then: ownerWorker=[$ownerWorker], expected 0"
  [ "$foreignLane" = 1 ] || then_failed "UD18 Then: foreignLane=[$foreignLane], expected 1"
  tid_ok "$ownerTid" || then_failed "UD18 Then: ownerTid=[$ownerTid] is not a nonzero decimal TID"
  tid_ok "$foreignTid" || then_failed "UD18 Then: foreignTid=[$foreignTid] is not a nonzero decimal TID"
  [ "$ownerTid" != "$foreignTid" ] || then_failed "UD18 Then: ownerTid=[$ownerTid] equals foreignTid=[$foreignTid]"
  bound_field liveOutcome liveOutcome "the UD18 record"
  bound_field liveErrorKind liveErrorKind "the UD18 record"
  bound_field liveCount liveCount "the UD18 record"
  bound_field liveDeliverWorker liveDeliverWorker "the UD18 record"
  bound_field liveDeliverTid liveDeliverTid "the UD18 record"
  net_error_outcome deadline "$liveOutcome" "$liveErrorKind" ||
    then_failed "UD18 Then: live-clock receive was not error/deadline (outcome=$liveOutcome errorKind=$liveErrorKind)"
  settlement_count_ok "$liveCount" || then_failed "UD18 Then: liveCount=[$liveCount], expected 1"
  is_decimal "$liveDeliverWorker" || then_failed "UD18 Then: liveDeliverWorker=[$liveDeliverWorker] is not decimal"
  [ "$liveDeliverWorker" = 0 ] || then_failed "UD18 Then: liveDeliverWorker=[$liveDeliverWorker], expected 0"
  tid_ok "$liveDeliverTid" || then_failed "UD18 Then: liveDeliverTid=[$liveDeliverTid] is not a nonzero decimal TID"
  [ "$liveDeliverTid" = "$ownerTid" ] || then_failed "UD18 Then: liveDeliverTid=[$liveDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$liveDeliverTid" != "$foreignTid" ] || then_failed "UD18 Then: liveDeliverTid=[$liveDeliverTid] equals foreignTid=[$foreignTid]"
  bound_field postOutcome postOutcome "the UD18 record"
  bound_field postErrorKind postErrorKind "the UD18 record"
  bound_field postCount postCount "the UD18 record"
  bound_field postDeliverWorker postDeliverWorker "the UD18 record"
  bound_field postDeliverTid postDeliverTid "the UD18 record"
  bound_field postSentHex postSentPayloadHex "the UD18 record"
  bound_field postSentLen postSentPayloadLen "the UD18 record"
  bound_field postPayloadHex postPayloadHex "the UD18 record"
  bound_field postPayloadLen postPayloadLen "the UD18 record"
  bound_field postSrcHost postSrcHost "the UD18 record"
  bound_field postSrcPort postSrcPort "the UD18 record"
  bound_field postSenderHost postSenderHost "the UD18 record"
  bound_field postSenderPort postSenderPort "the UD18 record"
  bound_field postDatagramSize postDatagramSize "the UD18 record"
  bound_field postTruncated postTruncated "the UD18 record"
  net_ok_outcome "$postOutcome" "$postErrorKind" ||
    then_failed "UD18 Then: post-deadline receive was not ok/none (outcome=$postOutcome errorKind=$postErrorKind)"
  settlement_count_ok "$postCount" || then_failed "UD18 Then: postCount=[$postCount], expected 1"
  is_decimal "$postDeliverWorker" || then_failed "UD18 Then: postDeliverWorker=[$postDeliverWorker] is not decimal"
  [ "$postDeliverWorker" = 0 ] || then_failed "UD18 Then: postDeliverWorker=[$postDeliverWorker], expected 0"
  tid_ok "$postDeliverTid" || then_failed "UD18 Then: postDeliverTid=[$postDeliverTid] is not a nonzero decimal TID"
  [ "$postDeliverTid" = "$ownerTid" ] || then_failed "UD18 Then: postDeliverTid=[$postDeliverTid] is not ownerTid=[$ownerTid]"
  [ "$postDeliverTid" != "$foreignTid" ] || then_failed "UD18 Then: postDeliverTid=[$postDeliverTid] equals foreignTid=[$foreignTid]"
  assert_hex_len "$postSentHex" "$postSentLen" "UD18 post sent payload"
  assert_hex_len "$postPayloadHex" "$postPayloadLen" "UD18 post received payload"
  hex_equal_ok "$postPayloadHex" "$postSentHex" || then_failed "UD18 Then: postPayloadHex does not equal postSentPayloadHex"
  [ "$postPayloadLen" = "$postSentLen" ] || then_failed "UD18 Then: postPayloadLen=$postPayloadLen, expected $postSentLen"
  field_is_false "$postTruncated" || then_failed "UD18 Then: postTruncated=$postTruncated, expected false"
  is_decimal "$postDatagramSize" || then_failed "UD18 Then: postDatagramSize=[$postDatagramSize] is not decimal"
  [ "$postDatagramSize" = "$postPayloadLen" ] || then_failed "UD18 Then: postDatagramSize=$postDatagramSize, expected $postPayloadLen"
  [ "$postSrcHost" = "$postSenderHost" ] || then_failed "UD18 Then: post source host [$postSrcHost] is not sender host [$postSenderHost]"
  [ "$postSrcPort" = "$postSenderPort" ] || then_failed "UD18 Then: post source port [$postSrcPort] is not sender port [$postSenderPort]"
  [ "$postSenderHost" = "127.0.0.1" ] || then_failed "UD18 Then: postSenderHost=[$postSenderHost], expected 127.0.0.1"
  is_decimal "$postSenderPort" || then_failed "UD18 Then: postSenderPort=[$postSenderPort] is not decimal"
  note "UD18|ok|live=$liveErrorKind|post=$postPayloadLen"
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" "usage: nix develop -c bash tests/udp-contract.sh <UD1|UD2|UD3|UD4|UD5|UD6|UD7|UD8|UD9|UD10|UD11|UD12|UD13|UD14|UD15|UD16|UD17|UD18|PARSER>"
scenario="$1"
case "$scenario" in
UD1 | UD2 | UD3 | UD4 | UD5 | UD6 | UD7 | UD8 | UD9 | UD10 | UD11 | UD12 | UD13 | UD14 | UD15 | UD16 | UD17 | UD18 | PARSER) : ;;
*)
  setup_error "unknown scenario '$scenario'" "known: UD1, UD2, UD3, UD4, UD5, UD6, UD7, UD8, UD9, UD10, UD11, UD12, UD13, UD14, UD15, UD16, UD17, UD18, PARSER"
  ;;
esac

case "$scenario" in
UD1) check_ud1 ;;
UD2) check_ud2 ;;
UD3) check_ud3 ;;
UD4) check_ud4 ;;
UD5) check_ud5 ;;
UD6) check_ud6 ;;
UD7) check_ud7 ;;
UD8) check_ud8 ;;
UD9) check_ud9 ;;
UD10) check_ud10 ;;
UD11) check_ud11 ;;
UD12) check_ud12 ;;
UD13) check_ud13 ;;
UD14) check_ud14 ;;
UD15) check_ud15 ;;
UD16) check_ud16 ;;
UD17) check_ud17 ;;
UD18) check_ud18 ;;
PARSER) parser_selftest ;;
esac

exit 0

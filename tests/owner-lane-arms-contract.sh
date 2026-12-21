#!/usr/bin/env bash
#
# The owner-lane wait-any-of arms contract: OA1–OA9 over the public Submitted / SelectArm.submitted /
# SelectArm.deadline / selectOwner boundary. See tests/owner-lane-arms-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/owner-lane-arms-contract.sh OA1
#   ...
#   nix develop -c bash tests/owner-lane-arms-contract.sh OA8
#   nix develop -c bash tests/owner-lane-arms-contract.sh OA9
#
# The fixture builds the LeanIn static library and native archives, compiles the standalone linked driver in
# tests/owner-lane-arms-contract.lean from stdin, links it into a temporary directory (no tracked executable and
# no Lake target), and runs that driver for the selected scenario under an external watchdog. The driver prints
# the baseline header `owner-lane-arms-contract driver` and one record line
# `record:ownerlanearms|case=OA<n>|...`, or the setup marker `record:ownerlanearms|case=OA<n>|setupError=...`.
# The shell owns every assertion about the record's named fields.
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds
#   1  the selected scenario's own Then failed from the record's named fields
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing
#      baseline header, missing/repeated/malformed record, field absent/repeated/reordered/empty/malformed,
#      non-decimal value in a Nat field, a setup failure marker, or the external watchdog.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog_seconds="${LEANIN_OWNER_LANE_ARMS_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_OWNER_LANE_ARMS_BUILD_WATCHDOG:-1800}"

case "$scenario" in
OA1 | OA2 | OA3 | OA4 | OA5 | OA6 | OA7 | OA8 | OA9) ;;
*)
  printf 'setup error: usage: %s OA1|OA2|OA3|OA4|OA5|OA6|OA7|OA8|OA9\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

fail() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

# --- record reading -------------------------------------------------------------------------------

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record-body> — the record body's single nonempty key value. Exits nonzero when the key is
# absent, repeated or empty.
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

# record_is <record-body> <field>... — true when the body splits into exactly the named key=value fields,
# in that order, each nonempty and appearing once.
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

must_field() {
  local var="$1" key="$2" rec="$3" val
  if ! val="$(field "$key" "$rec")"; then
    setup_error "${scenario}: field ${key} is missing, repeated or empty" "record=[${rec}]"
  fi
  printf -v "$var" '%s' "$val"
}

is_decimal() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

require_nat_field() {
  local rec="$1" key="$2" v
  must_field v "$key" "$rec"
  if ! is_decimal "$v"; then
    setup_error "${scenario}: field ${key}=${v} is not a decimal Nat" "record=[${rec}]"
  fi
}

# detector_control <record-body> <field>... — the same-run detector-validity control: the parser and binder
# reject reordered, repeated, missing and empty-valued records, repeat/absent/empty fields, and non-decimal
# Nat text.
detector_control() {
  local rec="$1"
  shift
  local -a want=("$@")
  local -a toks=()
  mapfile -t toks < <(tokens "$rec")
  local n="${#toks[@]}" i
  [ "$n" -ge 2 ] || setup_error "detector control: record has fewer than two fields" "record=[${rec}]"
  local swapped="${toks[1]}|${toks[0]}"
  for ((i = 2; i < n; i++)); do swapped="${swapped}|${toks[$i]}"; done
  if record_is "$swapped" "${want[@]}"; then
    setup_error "detector control: record_is accepted a reordered record" "record=[${swapped}]"
  fi
  local dup="${rec}|${toks[0]}"
  if record_is "$dup" "${want[@]}"; then
    setup_error "detector control: record_is accepted a repeated field" "record=[${dup}]"
  fi
  local missing="${toks[0]}"
  for ((i = 1; i < n - 1; i++)); do missing="${missing}|${toks[$i]}"; done
  if record_is "$missing" "${want[@]}"; then
    setup_error "detector control: record_is accepted a missing field" "record=[${missing}]"
  fi
  local first_key="${toks[0]%%=*}"
  local empty="${first_key}="
  for ((i = 1; i < n; i++)); do empty="${empty}|${toks[$i]}"; done
  if record_is "$empty" "${want[@]}"; then
    setup_error "detector control: record_is accepted an empty field value" "record=[${empty}]"
  fi
  if field a "a=1|a=2" >/dev/null 2>&1; then
    setup_error "detector control: field accepted a repeated key"
  fi
  if field a "a=" >/dev/null 2>&1; then
    setup_error "detector control: field accepted an empty value"
  fi
  if field b "a=1" >/dev/null 2>&1; then
    setup_error "detector control: field accepted an absent key"
  fi
  if ! is_decimal 12 || is_decimal 12x || is_decimal ""; then
    setup_error "detector control: decimal predicate failed its positive or negative control"
  fi
}

recv_field_list() {
  local p="$1"
  printf '%s ' "${p}Outcome" "${p}ErrorKind" "${p}SentHex" "${p}SentLen" \
    "${p}PayloadHex" "${p}PayloadLen" "${p}SrcHost" "${p}SrcPort" \
    "${p}SenderHost" "${p}SenderPort" "${p}DatagramSize" "${p}Truncated"
}

recv_nat_field_list() {
  local p="$1"
  printf '%s ' "${p}SentLen" "${p}PayloadLen" "${p}SrcPort" "${p}SenderPort" "${p}DatagramSize"
}

assert_eq_val() {
  local rec="$1" key="$2" want="$3" what="$4" got
  must_field got "$key" "$rec"
  [ "$got" = "$want" ] || fail "${what}: ${key}=${got}, expected ${want}" "record=[${rec}]"
}

assert_eq_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  must_field l "$left" "$rec"
  must_field r "$right" "$rec"
  [ "$l" = "$r" ] || fail "${what}: ${left}=${l} differs from ${right}=${r}" "record=[${rec}]"
}

assert_gt_zero() {
  local rec="$1" key="$2" what="$3" v
  must_field v "$key" "$rec"
  if ! is_decimal "$v" || [ "$((10#$v))" -le 0 ]; then
    fail "${what}: ${key}=${v} is not a positive decimal Nat" "record=[${rec}]"
  fi
}

assert_field_gt() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  must_field l "$left" "$rec"
  must_field r "$right" "$rec"
  if ! is_decimal "$l" || ! is_decimal "$r"; then
    setup_error "${what}: ${left}=${l} or ${right}=${r} is not decimal" "record=[${rec}]"
  fi
  [ "$((10#$l))" -gt "$((10#$r))" ] || fail "${what}: ${left}=${l} is not greater than ${right}=${r}" "record=[${rec}]"
}

assert_field_ge() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  must_field l "$left" "$rec"
  must_field r "$right" "$rec"
  if ! is_decimal "$l" || ! is_decimal "$r"; then
    setup_error "${what}: ${left}=${l} or ${right}=${r} is not decimal" "record=[${rec}]"
  fi
  [ "$((10#$l))" -ge "$((10#$r))" ] || fail "${what}: ${left}=${l} is below ${right}=${r}" "record=[${rec}]"
}

assert_field_diff() {
  local rec="$1" left="$2" right="$3" diff="$4" what="$5" l r
  must_field l "$left" "$rec"
  must_field r "$right" "$rec"
  if ! is_decimal "$l" || ! is_decimal "$r" || ! is_decimal "$diff"; then
    setup_error "${what}: non-decimal operand" "record=[${rec}]"
  fi
  [ "$((10#$l - 10#$r))" -eq "$((10#$diff))" ] ||
    fail "${what}: ${left}-${right} differs from ${diff}" "record=[${rec}]"
}

check_hex_len() {
  local rec="$1" hex_key="$2" len_key="$3" what="$4" hex len
  must_field hex "$hex_key" "$rec"
  must_field len "$len_key" "$rec"
  is_decimal "$len" || setup_error "${what}: ${len_key}=${len} is not decimal" "record=[${rec}]"
  [ "$((10#$len))" -gt 0 ] || fail "${what}: ${len_key}=0 has no hex payload" "record=[${rec}]"
  case "$hex" in
  none | *[!0-9a-f]*) fail "${what}: ${hex_key}=${hex} is not lowercase hex" "record=[${rec}]" ;;
  esac
  [ "${#hex}" -eq $((2 * 10#$len)) ] ||
    fail "${what}: ${hex_key} has ${#hex} hex chars, expected $((2 * 10#$len)) for ${len_key}=${len}" "record=[${rec}]"
}

# full_recv_check <record-body> <prefix> <what> — the prefix's RecvFrom is a nonempty full receive matching
# its own recorded sent payload and sender endpoint.
full_recv_check() {
  local rec="$1" p="$2" what="$3" key
  for key in $(recv_nat_field_list "$p"); do require_nat_field "$rec" "$key"; done
  assert_eq_val "$rec" "${p}Outcome" ok "${what}"
  assert_eq_val "$rec" "${p}ErrorKind" none "${what}"
  check_hex_len "$rec" "${p}SentHex" "${p}SentLen" "${what} sent"
  check_hex_len "$rec" "${p}PayloadHex" "${p}PayloadLen" "${what} payload"
  assert_eq_fields "$rec" "${p}PayloadHex" "${p}SentHex" "${what} payload hex"
  assert_eq_fields "$rec" "${p}PayloadLen" "${p}SentLen" "${what} payload len"
  assert_eq_fields "$rec" "${p}DatagramSize" "${p}SentLen" "${what} datagramSize"
  assert_eq_val "$rec" "${p}Truncated" no "${what}"
  assert_eq_val "$rec" "${p}SrcHost" 127.0.0.1 "${what}"
  assert_eq_val "$rec" "${p}SenderHost" 127.0.0.1 "${what}"
  assert_eq_fields "$rec" "${p}SrcPort" "${p}SenderPort" "${what} source port"
  assert_gt_zero "$rec" "${p}SenderPort" "${what}"
}

assert_recv_winner() {
  local rec="$1" winner_key="$2" p="$3" what="$4" len
  must_field len "${p}PayloadLen" "$rec"
  assert_eq_val "$rec" "$winner_key" "ok:recv:ok:${len}" "${what}"
}

# --- build and run ---------------------------------------------------------------------------------

driver_built=""
build_driver() {
  [ -n "$driver_built" ] && return 0
  local -a build_targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    build_targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${build_targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" "$(tail -n 30 "$tmp/build.log")"
  [ -f tests/owner-lane-arms-contract.lean ] ||
    setup_error "tests/owner-lane-arms-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/ownerLaneArms.c" \
    <tests/owner-lane-arms-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the owner-lane arms driver did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/ownerLaneArms.c" ] || setup_error "the owner-lane arms driver produced no C output"
  bounded_build lake env leanc -o "$tmp/ownerLaneArms" "$tmp/ownerLaneArms.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export \
    .lake/build/lib/liblane_handoff_mpsc.a .lake/build/lib/liblane_handoff_spsc.a leanin-core/.lake/build/lib/libsync_core.a \
    .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv >"$tmp/link.log" 2>&1 ||
    setup_error "the owner-lane arms driver did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/ownerLaneArms" ] || setup_error "the owner-lane arms driver executable was not produced"
  driver_built=1
}

out=""
SELECTED_RECORD=""
run_case() {
  local id="$1" status=0 marker
  build_driver
  out="$(timeout "$watchdog_seconds" "$tmp/ownerLaneArms" "$id" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${id}: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$out]"
  fi
  marker="$(printf '%s\n' "$out" | grep "^record:ownerlanearms|case=${id}|setupError=" | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "${id}: the driver reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${id}: the driver exited $status before the scenario's assertion" "output=[$out]"
  fi
  if ! grep -qx 'owner-lane-arms-contract driver' <<<"$out"; then
    setup_error "${id}: the driver did not print its baseline header" "output=[$out]"
  fi
}

select_record() {
  local id="$1" var="$2" line
  local -a lines=()
  mapfile -t lines < <(printf '%s\n' "$out" \
    | grep "^record:ownerlanearms|case=${id}|" \
    | grep -v -e '|setupError=' -e '|stage=' || true)
  if [ "${#lines[@]}" -ne 1 ]; then
    setup_error "${id}: expected exactly one record:ownerlanearms|case=${id}| line, saw ${#lines[@]}" \
      "output=[$out]"
  fi
  line="${lines[0]}"
  case "$line" in
  "record:ownerlanearms|case=${id}|"?*) : ;;
  *) setup_error "${id}: the selected line does not carry the record prefix" "line=[$line]" ;;
  esac
  printf -v "$var" '%s' "${line#record:ownerlanearms|case=${id}|}"
  SELECTED_RECORD="${line#record:ownerlanearms|case=${id}|}"
}

# --- OA1 — Retained submitted-op arms -----------------------------------------------------------------

check_oa1() {
  local body
  run_case OA1
  select_record OA1 body
  local -a fields=(
    aPreWc aPrePend aWinner aCont aWcPost aPendPost aTakeAfter
    bPreWc bPrePend bWinner bCont bPendPost bWcPost bTakePending
    bRearmWinner bRearmCont bTakeAfterRearm
    cPreWc cPrePend cCancelValue cCont cWcPost cPendPost cRearmWinner
    dRefusal dWcAfter dPendAfter dPlanWinner dPlanWc dPlanTake dExtra
  )
  record_is "$body" "${fields[@]}" ||
    setup_error "OA1: the record is not the fixture's shape: [${body}]"
  local k
  for k in aPreWc aPrePend aCont aWcPost aPendPost bPreWc bPrePend bCont bPendPost bWcPost \
    bRearmCont cPreWc cPrePend cCont cWcPost cPendPost dWcAfter dPendAfter dPlanWc dExtra; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" aPreWc 1 "OA1 affirmative pre-winner submitted waiter count"
  assert_gt_zero "$body" aPrePend "OA1 affirmative pre-winner pending timer/deadline count"
  assert_eq_val "$body" aWinner ok:submitted:11 "OA1 submitted arm winner"
  assert_eq_val "$body" aCont 1 "OA1 winner continuation count"
  assert_eq_val "$body" aWcPost 0 "OA1 submitted waiter withdrawn"
  assert_eq_val "$body" aPendPost 0 "OA1 timer/deadline retired"
  assert_eq_val "$body" aTakeAfter none "OA1 consumed result not re-taken"

  assert_eq_val "$body" bPreWc 1 "OA1 episode b pre-winner waiter count"
  assert_gt_zero "$body" bPrePend "OA1 episode b pre-winner pending count"
  assert_eq_val "$body" bWinner ok:timer "OA1 timer winner while op pending"
  assert_eq_val "$body" bCont 1 "OA1 episode b continuation count"
  assert_eq_val "$body" bPendPost 0 "OA1 episode b timer retired"
  assert_eq_val "$body" bWcPost 0 "OA1 episode b losing submitted waiter withdrawn"
  assert_eq_val "$body" bTakePending none "OA1 losing op pending not consumable"
  assert_eq_val "$body" bRearmWinner ok:submitted:22 "OA1 re-armed submitted arm retains result"
  assert_eq_val "$body" bRearmCont 1 "OA1 re-arm continuation count"
  assert_eq_val "$body" bTakeAfterRearm none "OA1 no second value after consumption"

  assert_eq_val "$body" cPreWc 1 "OA1 cancel pre-winner waiter count"
  assert_gt_zero "$body" cPrePend "OA1 cancel pre-winner pending count"
  assert_eq_val "$body" cCancelValue cancelled "OA1 cancelled selecting task value"
  assert_eq_val "$body" cCont 0 "OA1 cancel runs no continuation"
  assert_eq_val "$body" cWcPost 0 "OA1 cancel withdraws waiter"
  assert_eq_val "$body" cPendPost 0 "OA1 cancel retires timer"
  assert_eq_val "$body" cRearmWinner ok:submitted:33 "OA1 cancelled select leaves op result available"

  assert_eq_val "$body" dRefusal err:spentSubmitted:selectOwner "OA1 spent slot refused by selectOwner"
  assert_eq_val "$body" dWcAfter 0 "OA1 spent refusal registers no waiter"
  assert_eq_val "$body" dPendAfter 0 "OA1 spent refusal arms no timer"
  assert_eq_val "$body" dPlanWinner cell:cellReady "OA1 plain select skips spent arm non-destructively"
  assert_eq_val "$body" dPlanWc 0 "OA1 plain select leaves spent waiter count zero"
  assert_eq_val "$body" dPlanTake none "OA1 plain select does not re-deliver spent result"
  assert_eq_val "$body" dExtra 0 "OA1 same-run negative control: no second continuation value"
}

# --- OA2 — Owner-lane placement and typed refusals ----------------------------------------------------

check_oa2() {
  local body
  run_case OA2
  select_record OA2 body
  local -a fields=(
    failureVoice ownerWorker ownerTokenSame
    ctlWinner ctlWorker ctlTokenSame ctlCont
    wrongRefusal wrongPending wrongWcBefore wrongWcAfter wrongRearmWinner
    mismatchRefusal mismatchPending
    foreignRefusal foreignTake
    unboundSelect unboundStart noLaneSelect noLaneStart noRouteSelect noRouteStart
    refusalPending extraOk
  )
  record_is "$body" "${fields[@]}" ||
    setup_error "OA2: the record is not the fixture's shape: [${body}]"
  local k
  for k in ownerWorker ctlWorker ctlCont wrongPending wrongWcBefore wrongWcAfter \
    mismatchPending refusalPending extraOk; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" failureVoice none "OA2 no actor failure"
  assert_eq_val "$body" ownerWorker 0 "OA2 owner lane worker"
  assert_eq_val "$body" ownerTokenSame yes "OA2 owner executor token"
  assert_eq_val "$body" ctlWinner ok:submitted:7 "OA2 owner-lane control winner"
  assert_eq_val "$body" ctlWorker 0 "OA2 control continuation on owner worker"
  assert_eq_val "$body" ctlTokenSame yes "OA2 control continuation executor token"
  assert_eq_val "$body" ctlCont 1 "OA2 control continuation count"
  assert_eq_val "$body" wrongRefusal err:wrongLane:selectOwner:1:0 "OA2 wrong-lane refusal"
  assert_eq_val "$body" wrongPending 0 "OA2 wrong-lane refusal arms no timer"
  assert_eq_val "$body" wrongWcBefore 0 "OA2 wrong-lane slot waiter count before"
  assert_eq_val "$body" wrongWcAfter 0 "OA2 wrong-lane slot waiter count after"
  assert_eq_val "$body" wrongRearmWinner ok:submitted:8 "OA2 refused call did not consume result"
  assert_eq_val "$body" mismatchRefusal err:ownerCapabilityMismatch:selectOwner:0 "OA2 capability mismatch refusal"
  assert_eq_val "$body" mismatchPending 0 "OA2 capability mismatch arms no timer"
  assert_eq_val "$body" foreignRefusal err:foreignSubmitted:selectOwner:0:0 "OA2 foreign executor refusal"
  assert_eq_val "$body" foreignTake some:5 "OA2 foreign refusal consumed nothing"
  assert_eq_val "$body" unboundSelect err:noOwnerCapability:selectOwner "OA2 no owner capability selectOwner"
  assert_eq_val "$body" unboundStart err:noOwnerCapability:Submitted.start "OA2 no owner capability start"
  assert_eq_val "$body" noLaneSelect err:noLaneIdentity:selectOwner "OA2 no lane identity selectOwner"
  assert_eq_val "$body" noLaneStart err:noLaneIdentity:Submitted.start "OA2 no lane identity start"
  assert_eq_val "$body" noRouteSelect err:noOwnerRoute:selectOwner "OA2 no owner route selectOwner"
  assert_eq_val "$body" noRouteStart err:noOwnerRoute:Submitted.start "OA2 no owner route start"
  assert_eq_val "$body" refusalPending 0 "OA2 refused calls arm no timer"
  assert_eq_val "$body" extraOk 0 "OA2 refused calls run no continuation"
}

# --- OA3 — UDP retained receive wait-any-of -----------------------------------------------------------

check_oa3() {
  local body
  run_case OA3
  select_record OA3 body
  local -a fields=(
    failureVoice ownerWorker ownerTokenSame
    aPreWc aPrePend aWinner aCont aWcPost aPendPost
    bPreWc bPrePend bWinner bCont bPendPost bWcPost bTakeAfterTimer
    bRearmWinner bRearmCont bTakeAfterRearm
    mPreWc mPreMailWc mPrePend mOfferControl mOfferData mWinner mCont
    mPendPost mWcPost mTakeAfterWinner mRearmWinner mRearmCont
    cWinner cCont cPendPost cWcPost cRearmWinner cTakeAfterRearm
    dPreWc dPrePend dBusyOutcome dBusyKind dWinner dCont dPendPost
    dFreshOutcome dFreshKind
  )
  fields+=($(recv_field_list aRecv) $(recv_field_list bRearmRecv) $(recv_field_list mRearmRecv)
    $(recv_field_list cRearmRecv) $(recv_field_list dRecv) $(recv_field_list dFreshRecv))
  record_is "$body" "${fields[@]}" ||
    setup_error "OA3: the record is not the fixture's shape: [${body}]"
  local k
  for k in ownerWorker aPreWc aPrePend aCont aWcPost aPendPost bPreWc bPrePend bCont bPendPost bWcPost \
    bRearmCont mPreWc mPreMailWc mPrePend mCont mPendPost mWcPost mRearmCont \
    cCont cPendPost cWcPost dPreWc dPrePend dCont dPendPost; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" failureVoice none "OA3 no actor failure"
  assert_eq_val "$body" ownerWorker 0 "OA3 owner lane worker"
  assert_eq_val "$body" ownerTokenSame yes "OA3 owner executor token"

  assert_eq_val "$body" aPreWc 1 "OA3 a affirmative pre-winner waiter"
  assert_gt_zero "$body" aPrePend "OA3 a affirmative pre-winner pending count"
  full_recv_check "$body" aRecv "OA3 a datagram winner"
  assert_recv_winner "$body" aWinner aRecv "OA3 a winner arm"
  assert_eq_val "$body" aCont 1 "OA3 a continuation count"
  assert_eq_val "$body" aWcPost 0 "OA3 a losing waiter withdrawn"
  assert_eq_val "$body" aPendPost 0 "OA3 a timer/deadline retired"

  assert_eq_val "$body" bPreWc 1 "OA3 b affirmative pre-winner waiter"
  assert_gt_zero "$body" bPrePend "OA3 b affirmative pre-winner pending count"
  assert_eq_val "$body" bWinner ok:timer "OA3 b timer wins while receive in flight"
  assert_eq_val "$body" bCont 1 "OA3 b continuation count"
  assert_eq_val "$body" bPendPost 0 "OA3 b timer pending after timer win"
  assert_eq_val "$body" bWcPost 0 "OA3 b losing receive waiter withdrawn"
  assert_eq_val "$body" bTakeAfterTimer none "OA3 b receive still pending after timer win"
  full_recv_check "$body" bRearmRecv "OA3 b re-armed receive"
  assert_recv_winner "$body" bRearmWinner bRearmRecv "OA3 b re-arm winner"
  assert_eq_val "$body" bRearmCont 1 "OA3 b re-arm continuation count"
  assert_eq_val "$body" bTakeAfterRearm none "OA3 b no second datagram after consumption"

  assert_eq_val "$body" mPreWc 1 "OA3 m affirmative pre-winner receive waiter"
  assert_eq_val "$body" mPreMailWc 1 "OA3 m affirmative pre-winner mailbox waiter"
  assert_gt_zero "$body" mPrePend "OA3 m affirmative pre-winner pending count"
  assert_eq_val "$body" mOfferControl accepted "OA3 m control offer accepted"
  assert_eq_val "$body" mOfferData accepted "OA3 m data offer accepted"
  assert_eq_val "$body" mWinner ok:mail:work "OA3 m mailbox wake winner"
  assert_eq_val "$body" mCont 1 "OA3 m continuation count"
  assert_eq_val "$body" mPendPost 0 "OA3 m timer pending after mailbox win"
  assert_eq_val "$body" mWcPost 0 "OA3 m losing receive waiter withdrawn"
  assert_eq_val "$body" mTakeAfterWinner none "OA3 m receive pending after mailbox win"
  full_recv_check "$body" mRearmRecv "OA3 m re-armed receive"
  assert_recv_winner "$body" mRearmWinner mRearmRecv "OA3 m re-arm winner"
  assert_eq_val "$body" mRearmCont 1 "OA3 m re-arm continuation count"

  assert_eq_val "$body" cWinner ok:deadline "OA3 c expired deadline wins before completed submitted arm"
  assert_eq_val "$body" cCont 1 "OA3 c continuation count"
  assert_eq_val "$body" cPendPost 0 "OA3 c expired deadline arms no pending timer"
  assert_eq_val "$body" cWcPost 0 "OA3 c pre-completed losing submitted waiter count"
  full_recv_check "$body" cRearmRecv "OA3 c preserved pre-completed receive"
  assert_recv_winner "$body" cRearmWinner cRearmRecv "OA3 c next-turn receive winner"
  assert_eq_val "$body" cTakeAfterRearm none "OA3 c consumed once on next turn"

  assert_eq_val "$body" dPreWc 1 "OA3 d affirmative pre-winner receive waiter"
  assert_gt_zero "$body" dPrePend "OA3 d affirmative pre-winner pending count"
  assert_eq_val "$body" dBusyOutcome error "OA3 d concurrent second receive is an error"
  assert_eq_val "$body" dBusyKind busy "OA3 d concurrent second receive is .busy"
  full_recv_check "$body" dRecv "OA3 d first receive"
  assert_recv_winner "$body" dWinner dRecv "OA3 d first receive winner"
  assert_eq_val "$body" dCont 1 "OA3 d continuation count"
  assert_eq_val "$body" dPendPost 0 "OA3 d timer pending after settlement"
  assert_eq_val "$body" dFreshOutcome ok "OA3 d fresh receive after settlement succeeds"
  assert_eq_val "$body" dFreshKind none "OA3 d fresh receive error kind"
  full_recv_check "$body" dFreshRecv "OA3 d fresh receive"
}

# --- OA4 — Close, stop, deadline teardown and cancel settlement --------------------------------------

check_oa4() {
  local body
  run_case OA4
  select_record OA4 body
  local -a fields=(
    failureVoice ownerWorker ownerTokenSame
    aPreWc aPrePend aWinner aErrorKind aCont aPendPost aWcPost
    aTakeAfter aCloseFirst aCloseAgain aSecondSelect
    bPreWc bPrePend bWinner bErrorKind bCont bPendPost bWcPost bContFinal
    cPreWc cPrePend cWinner cErrorKind cCont cPendPost cWcPost
    dPreWc dPrePend dBusyOutcome dBusyKind dCancelValue dCont
    dWcPost dPendPost dRearmWinner dRearmCont
  )
  fields+=($(recv_field_list bFreshRecv) $(recv_field_list cFreshRecv) $(recv_field_list dRearmRecv))
  record_is "$body" "${fields[@]}" ||
    setup_error "OA4: the record is not the fixture's shape: [${body}]"
  local k
  for k in ownerWorker aPreWc aPrePend aCont aPendPost aWcPost bPreWc bPrePend bCont bPendPost bWcPost \
    bContFinal cPreWc cPrePend cCont cPendPost cWcPost dPreWc dPrePend dCont dWcPost dPendPost dRearmCont; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" failureVoice none "OA4 no actor failure"
  assert_eq_val "$body" ownerWorker 0 "OA4 owner lane worker"
  assert_eq_val "$body" ownerTokenSame yes "OA4 owner executor token"

  assert_eq_val "$body" aPreWc 1 "OA4 a affirmative pre-close waiter"
  assert_gt_zero "$body" aPrePend "OA4 a affirmative pre-close pending"
  assert_eq_val "$body" aWinner ok:recv:error:closed "OA4 a close settlement typed closed"
  assert_eq_val "$body" aErrorKind closed "OA4 a close error kind"
  assert_eq_val "$body" aCont 1 "OA4 a continuation count"
  assert_eq_val "$body" aPendPost 0 "OA4 a timer retired on close"
  assert_eq_val "$body" aWcPost 0 "OA4 a waiter withdrawn on close"
  assert_eq_val "$body" aTakeAfter none "OA4 a no second settlement through take?"
  assert_eq_val "$body" aCloseFirst ok "OA4 a first close ok"
  assert_eq_val "$body" aCloseAgain ok "OA4 a close idempotent"
  assert_eq_val "$body" aSecondSelect err:spentSubmitted:selectOwner "OA4 a no second settlement through selectOwner"

  assert_eq_val "$body" bPreWc 1 "OA4 b affirmative pre-stop waiter"
  assert_gt_zero "$body" bPrePend "OA4 b affirmative pre-stop pending"
  assert_eq_val "$body" bWinner ok:recv:error:cancelled "OA4 b stop settlement typed cancelled"
  assert_eq_val "$body" bErrorKind cancelled "OA4 b stop error kind"
  assert_eq_val "$body" bCont 1 "OA4 b continuation count"
  assert_eq_val "$body" bPendPost 0 "OA4 b timer retired on stop"
  assert_eq_val "$body" bWcPost 0 "OA4 b waiter withdrawn on stop"
  assert_eq_val "$body" bContFinal 1 "OA4 b repeated stop inert"
  full_recv_check "$body" bFreshRecv "OA4 b preserved datagram on fresh receive"

  assert_eq_val "$body" cPreWc 1 "OA4 c affirmative pre-deadline waiter"
  assert_gt_zero "$body" cPrePend "OA4 c affirmative pre-deadline pending"
  assert_eq_val "$body" cWinner ok:recv:error:deadline "OA4 c deadline settlement typed deadline"
  assert_eq_val "$body" cErrorKind deadline "OA4 c deadline error kind"
  assert_eq_val "$body" cCont 1 "OA4 c continuation count"
  assert_eq_val "$body" cPendPost 0 "OA4 c timer pending after deadline"
  assert_eq_val "$body" cWcPost 0 "OA4 c waiter withdrawn on deadline"
  full_recv_check "$body" cFreshRecv "OA4 c preserved datagram on fresh receive"

  assert_eq_val "$body" dPreWc 1 "OA4 d affirmative pre-cancel waiter"
  assert_gt_zero "$body" dPrePend "OA4 d affirmative pre-cancel pending"
  assert_eq_val "$body" dBusyOutcome error "OA4 d concurrent receive is an error"
  assert_eq_val "$body" dBusyKind busy "OA4 d concurrent receive is .busy"
  assert_eq_val "$body" dCancelValue err:spentSubmitted:cancelled "OA4 d cancelled selecting task value"
  assert_eq_val "$body" dCont 0 "OA4 d cancel runs no continuation"
  assert_eq_val "$body" dWcPost 0 "OA4 d cancel withdraws waiter"
  assert_eq_val "$body" dPendPost 0 "OA4 d cancel retires timer"
  full_recv_check "$body" dRearmRecv "OA4 d later datagram recovered after cancel"
  assert_recv_winner "$body" dRearmWinner dRearmRecv "OA4 d re-arm winner"
  assert_eq_val "$body" dRearmCont 1 "OA4 d re-arm continuation count"
}

# --- OA5 — Mailbox wake and bounded control-priority turn ---------------------------------------------

check_oa5() {
  local body
  run_case OA5
  select_record OA5 body
  local -a fields=(
    failureVoice ownerWorker ownerTokenSame
    aPreWc aPrePend aOwnerArmed aOfferControl aOfferData aWinner aCont
    aContWorker aContTokenSame aPendPost aWcPost aTakeAfter
    bPreWc bPrePend bOwnerArmed bWinner bCont bPendPost bWcPost bTakePending
    bOfferLate bRearmWinner bRearmCont bTurnControl bTurnData
    cOfferControl cOfferData
    cT1Control cT1Data cT1Keepalive cT1Phase cT1RemainControl cT1RemainData
    cT1InFlight cT1SettleRemain
    cT2Control cT2Data cT2Keepalive cT2Phase cT2RemainControl cT2RemainData
    cT2InFlight cT2SettleRemain
    dSealedWinner dSealedCont dClosedWinner dClosedCont
  )
  record_is "$body" "${fields[@]}" ||
    setup_error "OA5: the record is not the fixture's shape: [${body}]"
  local k
  for k in ownerWorker aPreWc aPrePend aCont aContWorker aPendPost aWcPost bPreWc bPrePend bCont \
    bPendPost bWcPost bRearmCont cT1RemainControl cT1RemainData cT1InFlight cT1SettleRemain \
    cT2RemainControl cT2RemainData cT2InFlight cT2SettleRemain dSealedCont dClosedCont; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" failureVoice none "OA5 no actor failure"
  assert_eq_val "$body" ownerWorker 0 "OA5 owner lane worker"
  assert_eq_val "$body" ownerTokenSame yes "OA5 owner executor token"

  assert_eq_val "$body" aPreWc 1 "OA5 a affirmative pre-wake waiter"
  assert_gt_zero "$body" aPrePend "OA5 a affirmative pre-wake pending"
  assert_eq_val "$body" aOwnerArmed yes "OA5 a affirmative owner wake armed"
  assert_eq_val "$body" aOfferControl accepted "OA5 a control offer"
  assert_eq_val "$body" aOfferData accepted "OA5 a data offer"
  assert_eq_val "$body" aWinner ok:mail:work "OA5 a mailbox arm returns work"
  assert_eq_val "$body" aCont 1 "OA5 a continuation count"
  assert_eq_val "$body" aContWorker 0 "OA5 a continuation owner worker"
  assert_eq_val "$body" aContTokenSame yes "OA5 a continuation executor token"
  assert_eq_val "$body" aPendPost 0 "OA5 a losing timer retired"
  assert_eq_val "$body" aWcPost 0 "OA5 a mailbox waiter withdrawn"
  assert_eq_val "$body" aTakeAfter none "OA5 a consumed mailbox result not re-taken"

  assert_eq_val "$body" bPreWc 1 "OA5 b affirmative pre-winner waiter"
  assert_gt_zero "$body" bPrePend "OA5 b affirmative pre-winner pending"
  assert_eq_val "$body" bOwnerArmed yes "OA5 b affirmative owner wake armed"
  assert_eq_val "$body" bWinner ok:timer "OA5 b timer winner"
  assert_eq_val "$body" bCont 1 "OA5 b continuation count"
  assert_eq_val "$body" bPendPost 0 "OA5 b timer retired"
  assert_eq_val "$body" bWcPost 0 "OA5 b losing mailbox waiter withdrawn"
  assert_eq_val "$body" bTakePending none "OA5 b losing mailbox await not consumed"
  assert_eq_val "$body" bOfferLate accepted "OA5 b later control accepted"
  assert_eq_val "$body" bRearmWinner ok:mail:work "OA5 b retained wake delivered next turn"
  assert_eq_val "$body" bRearmCont 1 "OA5 b re-arm continuation count"
  assert_eq_val "$body" bTurnControl 7 "OA5 b control retained for next turn"
  assert_eq_val "$body" bTurnData none "OA5 b no data retained"

  assert_eq_val "$body" cOfferControl accepted "OA5 c control offer"
  assert_eq_val "$body" cOfferData accepted "OA5 c data offer"
  assert_eq_val "$body" cT1Control 1,2 "OA5 c turn1 bounded FIFO control prefix"
  assert_eq_val "$body" cT1Data 10,11 "OA5 c turn1 bounded FIFO data batch"
  assert_eq_val "$body" cT1Keepalive yes "OA5 c turn1 keepalive echo"
  assert_eq_val "$body" cT1Phase open "OA5 c turn1 public phase"
  assert_eq_val "$body" cT1RemainControl 1 "OA5 c turn1 bounded control remainder"
  assert_eq_val "$body" cT1RemainData 1 "OA5 c turn1 bounded data remainder"
  assert_eq_val "$body" cT1InFlight 4 "OA5 c turn1 taken items charged in flight"
  assert_eq_val "$body" cT1SettleRemain 0 "OA5 c turn1 settle in-flight accounting"
  assert_eq_val "$body" cT2Control 3 "OA5 c turn2 control remainder"
  assert_eq_val "$body" cT2Data 12 "OA5 c turn2 data remainder"
  assert_eq_val "$body" cT2Keepalive no "OA5 c turn2 keepalive echo"
  assert_eq_val "$body" cT2Phase open "OA5 c turn2 public phase"
  assert_eq_val "$body" cT2RemainControl 0 "OA5 c turn2 control drained"
  assert_eq_val "$body" cT2RemainData 0 "OA5 c turn2 data drained"
  assert_eq_val "$body" cT2InFlight 2 "OA5 c turn2 taken items charged in flight"
  assert_eq_val "$body" cT2SettleRemain 0 "OA5 c turn2 settle in-flight accounting"
  assert_gt_zero "$body" cT1RemainControl "OA5 c bounded batch leaves control for next turn"

  assert_eq_val "$body" dSealedWinner ok:mail:sealed "OA5 d sealed mailbox arm returns sealed"
  assert_eq_val "$body" dSealedCont 1 "OA5 d sealed continuation count"
  assert_eq_val "$body" dClosedWinner ok:mail:closed "OA5 d closed mailbox arm returns closed"
  assert_eq_val "$body" dClosedCont 1 "OA5 d closed continuation count"
}

# --- OA6 — Absolute deadline readiness, timer retirement, idle park and zero-length edges -------------

check_oa6() {
  local body
  run_case OA6
  select_record OA6 body
  local -a fields=(
    failureVoice now0
    d1Winner d2Winner d3Winner d4Winner d3TakeAfter d4TakeAfter
    d1Pending d2Pending d3Pending d4Pending dAdvanceAfter
    bPrePending bAfterWaitPending bAfterWaitCont bAdvance bWinner
    bCont bContPend bPendingAfter bAdvanceAgain
    b2NowAtArm b2AtNanos b2PrePending b2Advance b2Winner
    b2Cont b2NowAfter b2PendingAfter b2AdvanceAgain
    cPrePending cCellWc cWinner cCont cContPend
    cLateAdvance cLateCont cPendingAfter
    uPreWc uPrePend uWinner uCont uPendPost uWcPost
    uSecondOutcome uSecondKind uOwnerWorker uOwnerTokenSame
  )
  fields+=($(recv_field_list uRecv) $(recv_field_list uSecondRecv))
  record_is "$body" "${fields[@]}" ||
    setup_error "OA6: the record is not the fixture's shape: [${body}]"
  local k
  for k in now0 d1Pending d2Pending d3Pending d4Pending \
    bPrePending bAfterWaitPending bAfterWaitCont bCont bContPend bPendingAfter \
    b2NowAtArm b2AtNanos b2PrePending b2Cont b2NowAfter b2PendingAfter \
    cPrePending cCellWc cCont cContPend cLateCont cPendingAfter \
    uPreWc uPrePend uCont uPendPost uWcPost uOwnerWorker; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" failureVoice none "OA6 no actor failure"
  assert_gt_zero "$body" now0 "OA6 warm harness instant"
  assert_eq_val "$body" d1Winner ok:deadlineNow "OA6 deadline at now wins in list order"
  assert_eq_val "$body" d2Winner ok:cell:cellReady "OA6 resolved cell wins over later past deadline"
  assert_eq_val "$body" d3Winner ok:deadlinePast "OA6 past deadline wins over later submitted arm"
  assert_eq_val "$body" d4Winner ok:submitted:42 "OA6 pre-completed submitted arm wins in list order"
  assert_eq_val "$body" d3TakeAfter some:41 "OA6 losing pre-completed submitted arm not consumed"
  assert_eq_val "$body" d4TakeAfter none "OA6 winning submitted arm consumed once"
  assert_eq_val "$body" d1Pending 0 "OA6 immediate deadline arms no timer (1)"
  assert_eq_val "$body" d2Pending 0 "OA6 immediate deadline arms no timer (2)"
  assert_eq_val "$body" d3Pending 0 "OA6 immediate deadline arms no timer (3)"
  assert_eq_val "$body" d4Pending 0 "OA6 immediate deadline arms no timer (4)"
  assert_eq_val "$body" dAdvanceAfter no "OA6 no late advance after immediate deadlines"

  assert_eq_val "$body" bPrePending 1 "OA6 parked idle select holds one pending timer"
  assert_eq_val "$body" bAfterWaitPending 1 "OA6 pending stays one across explicit checkpoints"
  assert_eq_val "$body" bAfterWaitCont 0 "OA6 no fire before advance"
  assert_eq_val "$body" bAdvance yes "OA6 advance fires future deadline"
  assert_eq_val "$body" bWinner ok:deadline10 "OA6 future deadline delivers onFire"
  assert_eq_val "$body" bCont 1 "OA6 future deadline continuation count"
  assert_eq_val "$body" bContPend 0 "OA6 timer retired before continuation"
  assert_eq_val "$body" bPendingAfter 0 "OA6 timer pending after fire"
  assert_eq_val "$body" bAdvanceAgain no "OA6 no late second fire"

  assert_eq_val "$body" b2PrePending 1 "OA6 sub-millisecond remainder arms one timer"
  assert_field_ge "$body" b2AtNanos b2NowAtArm "OA6 deadline instant"
  assert_field_diff "$body" b2AtNanos b2NowAtArm 1 "OA6 one-nanosecond remainder"
  assert_field_gt "$body" b2AtNanos b2NowAtArm "OA6 not reached before advance"
  assert_eq_val "$body" b2Advance yes "OA6 ceiling timer fires on advance"
  assert_eq_val "$body" b2Winner ok:deadlineDelta "OA6 ceiling deadline winner"
  assert_eq_val "$body" b2Cont 1 "OA6 ceiling continuation count"
  assert_field_ge "$body" b2NowAfter b2AtNanos "OA6 advance reaches at least atNanos"
  assert_field_diff "$body" b2NowAfter b2NowAtArm 1000000 "OA6 advance reaches the 1 ms ceiling"
  assert_eq_val "$body" b2PendingAfter 0 "OA6 ceiling timer pending after fire"
  assert_eq_val "$body" b2AdvanceAgain no "OA6 ceiling timer no late fire"

  assert_eq_val "$body" cPrePending 1 "OA6 c affirmative pre-winner pending timer"
  assert_eq_val "$body" cCellWc 1 "OA6 c affirmative pre-winner cell waiter"
  assert_eq_val "$body" cWinner ok:cell:5 "OA6 c cell winner"
  assert_eq_val "$body" cCont 1 "OA6 c continuation count"
  assert_eq_val "$body" cContPend 0 "OA6 c losing deadline retired before continuation"
  assert_eq_val "$body" cLateAdvance no "OA6 c later advance finds nothing"
  assert_eq_val "$body" cLateCont 1 "OA6 c no late continuation"
  assert_eq_val "$body" cPendingAfter 0 "OA6 c pending after late advance"

  assert_eq_val "$body" uPreWc 1 "OA6 u affirmative zero-length receive waiter"
  assert_gt_zero "$body" uPrePend "OA6 u affirmative pre-winner pending count"
  assert_eq_val "$body" uOwnerWorker 0 "OA6 u owner lane worker"
  assert_eq_val "$body" uOwnerTokenSame yes "OA6 u owner executor token"
  assert_eq_val "$body" uWinner ok:recv:ok:0 "OA6 u zero-length receive winner"
  assert_eq_val "$body" uCont 1 "OA6 u continuation count"
  assert_eq_val "$body" uPendPost 0 "OA6 u timer retired"
  assert_eq_val "$body" uWcPost 0 "OA6 u waiter withdrawn"
  assert_eq_val "$body" uRecvOutcome ok "OA6 u zero-length receive ok"
  assert_eq_val "$body" uRecvErrorKind none "OA6 u zero-length receive error kind"
  check_hex_len "$body" uRecvSentHex uRecvSentLen "OA6 u sent payload"
  assert_eq_val "$body" uRecvPayloadHex none "OA6 u empty payload slice"
  assert_eq_val "$body" uRecvPayloadLen 0 "OA6 u empty payload length"
  assert_eq_fields "$body" uRecvDatagramSize uRecvSentLen "OA6 u datagramSize"
  assert_eq_val "$body" uRecvTruncated yes "OA6 u truncated nonempty datagram"
  assert_eq_val "$body" uRecvSrcHost 127.0.0.1 "OA6 u source host"
  assert_eq_val "$body" uRecvSenderHost 127.0.0.1 "OA6 u sender host"
  assert_eq_fields "$body" uRecvSrcPort uRecvSenderPort "OA6 u source port"
  assert_gt_zero "$body" uRecvSenderPort "OA6 u source port positive"
  assert_eq_val "$body" uSecondOutcome ok "OA6 u second receive after zero-length succeeds"
  assert_eq_val "$body" uSecondKind none "OA6 u second receive error kind"
  full_recv_check "$body" uSecondRecv "OA6 u second receive"
}

# --- OA7 — Owner-route placement and no shared fallback -----------------------------------------------

check_oa7() {
  local body
  run_case OA7
  select_record OA7 body
  local -a fields=(
    failureVoice ownerTid ownerWorker ownerTokenSame
    aTimerPreWc aTimerPrePend aTimerWinner aTimerCont aTimerWorker aTimerTokenSame aTimerPendPost
    aOpWinner aOpCont aOpWorker aOpTokenSame aOpOpWorker aOpOpTokenSame
    aOpChildWorker aOpChildTokenSame aOpActionTid aOpTakeAfter
    aRecvPreWc aRecvPrePend aRecvWinner aRecvCont aRecvWorker aRecvTokenSame aRecvPendPost
    aForeignPushes
    bPreWc bPrePend bWinnerCont bCancelValue bWcPost bPendPost
    bForeignPushes bRefusedRouteCalls
  )
  fields+=($(recv_field_list aRecv))
  record_is "$body" "${fields[@]}" ||
    setup_error "OA7: the record is not the fixture's shape: [${body}]"
  local k
  for k in ownerTid ownerWorker aTimerPreWc aTimerPrePend aTimerCont aTimerWorker aTimerPendPost \
    aOpCont aOpWorker aOpOpWorker aOpChildWorker aOpActionTid \
    aRecvPreWc aRecvPrePend aRecvCont aRecvWorker aRecvPendPost \
    aForeignPushes bPreWc bPrePend bWinnerCont bWcPost bPendPost bForeignPushes bRefusedRouteCalls; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" failureVoice none "OA7 no actor failure"
  assert_gt_zero "$body" ownerTid "OA7 owner thread id"
  assert_eq_val "$body" ownerWorker 0 "OA7 owner worker"
  assert_eq_val "$body" ownerTokenSame yes "OA7 owner executor token"
  assert_eq_val "$body" aTimerPreWc 1 "OA7 a affirmative pre-winner submitted waiter"
  assert_gt_zero "$body" aTimerPrePend "OA7 a affirmative pre-winner pending count"
  assert_eq_val "$body" aTimerWinner ok:timer "OA7 timer/deadline fire under foreign resume ctx"
  assert_eq_val "$body" aTimerCont 1 "OA7 timer continuation count"
  assert_eq_val "$body" aTimerWorker 0 "OA7 timer winner on owner lane"
  assert_eq_val "$body" aTimerTokenSame yes "OA7 timer continuation executor token"
  assert_eq_val "$body" aTimerPendPost 0 "OA7 timer pending after timer win"
  assert_eq_val "$body" aOpWinner ok:num:77 "OA7 gated op completed and submitted arm won"
  assert_eq_val "$body" aOpCont 1 "OA7 op continuation count"
  assert_eq_val "$body" aOpWorker 0 "OA7 op winner continuation on owner lane"
  assert_eq_val "$body" aOpTokenSame yes "OA7 op winner executor token"
  assert_eq_val "$body" aOpOpWorker 0 "OA7 op runs on owner lane"
  assert_eq_val "$body" aOpOpTokenSame yes "OA7 op executor token"
  assert_eq_val "$body" aOpChildWorker 0 "OA7 op-internal spawned child on owner lane"
  assert_eq_val "$body" aOpChildTokenSame yes "OA7 op-internal child executor token"
  assert_eq_fields "$body" aOpActionTid ownerTid "OA7 op-internal ctx.resume item on owner thread"
  assert_eq_val "$body" aOpTakeAfter none "OA7 op submitted result consumed once"
  assert_eq_val "$body" aRecvPreWc 1 "OA7 a affirmative pinned receive waiter"
  assert_gt_zero "$body" aRecvPrePend "OA7 a affirmative pinned receive pending count"
  full_recv_check "$body" aRecv "OA7 recvFromWith? retained-reader op"
  assert_recv_winner "$body" aRecvWinner aRecv "OA7 recv winner"
  assert_eq_val "$body" aRecvCont 1 "OA7 recv continuation count"
  assert_eq_val "$body" aRecvWorker 0 "OA7 recv continuation on owner lane"
  assert_eq_val "$body" aRecvTokenSame yes "OA7 recv continuation executor token"
  assert_eq_val "$body" aRecvPendPost 0 "OA7 recv pending after win"
  assert_eq_val "$body" aForeignPushes 0 "OA7 foreign/shared push count stays zero on success route"

  assert_eq_val "$body" bPreWc 1 "OA7 b affirmative pre-winner waiter"
  assert_gt_zero "$body" bPrePend "OA7 b affirmative pre-winner pending count"
  assert_eq_val "$body" bWinnerCont 0 "OA7 b refused owner route runs no continuation"
  assert_eq_val "$body" bCancelValue cancelled "OA7 b cancelled selecting task value"
  assert_eq_val "$body" bWcPost 0 "OA7 b cancel withdraws waiter"
  assert_eq_val "$body" bPendPost 0 "OA7 b cancel retires timer"
  assert_eq_val "$body" bForeignPushes 0 "OA7 b refused admission no shared fallback"
  assert_gt_zero "$body" bRefusedRouteCalls "OA7 b refused owner route was consulted"
}

# --- OA8 — Competing consumers share one atomic claim across take? and select winners -----------------

check_oa8() {
  local body
  run_case OA8
  select_record OA8 body
  local -a fields=(
    aPreWc aPrePend aCellWcPre aOutcome1 aOutcome2
    aValueDeliveries aSpentRefusals aOtherOutcomes aTakeAfter
    aWcPost aCellWcPost aPendPost
    b1PreWc b1PrePend b1Take b1Outcome b1Cont b1WcPost b1PendPost
    b2PreWc b2PrePend b2Take b2Outcome b2Cont b2WcPost b2PendPost
    cPreWc cPrePend cTake cPendingAfterLost cAdvance cTimerWinner
    cTimerCont cWcPost cPendPost cTakeAfter
    dPreWc dPrePend dCancelledValue dCancelledDelivered
    dCancelledWcPost dCancelledPendPost dRearmWinner dRearmCont dTakeAfter
  )
  record_is "$body" "${fields[@]}" ||
    setup_error "OA8: the record is not the fixture's shape: [${body}]"
  local k
  for k in aPreWc aPrePend aCellWcPre aValueDeliveries aSpentRefusals aOtherOutcomes \
    aWcPost aCellWcPost aPendPost \
    b1PreWc b1PrePend b1Cont b1WcPost b1PendPost \
    b2PreWc b2PrePend b2Cont b2WcPost b2PendPost \
    cPreWc cPrePend cPendingAfterLost cTimerCont cWcPost cPendPost \
    dPreWc dPrePend dCancelledDelivered dCancelledWcPost dCancelledPendPost dRearmCont; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" aPreWc 2 "OA8 a affirmative pre-winner shared waiter count"
  assert_gt_zero "$body" aPrePend "OA8 a affirmative pre-winner pending timer count"
  assert_eq_val "$body" aCellWcPre 2 "OA8 a affirmative pre-winner cell arm waiter count"
  local aO1 aO2
  must_field aO1 aOutcome1 "$body"
  must_field aO2 aOutcome2 "$body"
  if { [ "$aO1" = "ok:submitted:101" ] && [ "$aO2" = "err:spentSubmitted:selectOwner" ]; } ||
    { [ "$aO2" = "ok:submitted:101" ] && [ "$aO1" = "err:spentSubmitted:selectOwner" ]; }; then
    :
  else
    fail "OA8 a competing selectOwner outcomes: aOutcome1=${aO1}, aOutcome2=${aO2}, expected one ok:submitted:101 and one err:spentSubmitted:selectOwner" \
      "record=[${body}]"
  fi
  assert_eq_val "$body" aValueDeliveries 1 "OA8 a exactly one value delivery"
  assert_eq_val "$body" aSpentRefusals 1 "OA8 a exactly one spentSubmitted refusal"
  assert_eq_val "$body" aOtherOutcomes 0 "OA8 a no other selector outcome"
  assert_eq_val "$body" aTakeAfter none "OA8 a no second value after consumption"
  assert_eq_val "$body" aWcPost 0 "OA8 a post shared waiter count zero"
  assert_eq_val "$body" aCellWcPost 0 "OA8 a losing selectOwner withdraws its cell arm"
  assert_eq_val "$body" aPendPost 0 "OA8 a timers retired"

  assert_eq_val "$body" b1PreWc 1 "OA8 b1 affirmative pre-winner waiter"
  assert_gt_zero "$body" b1PrePend "OA8 b1 affirmative pre-winner pending count"
  assert_eq_val "$body" b1Take none "OA8 b1 losing take? returns none"
  assert_eq_val "$body" b1Outcome ok:submitted:102 "OA8 b1 parked selectOwner delivers retained value"
  assert_eq_val "$body" b1Cont 1 "OA8 b1 selectOwner continuation count"
  assert_eq_val "$body" b1WcPost 0 "OA8 b1 waiter count after settlement"
  assert_eq_val "$body" b1PendPost 0 "OA8 b1 timer retired"

  assert_eq_val "$body" b2PreWc 1 "OA8 b2 affirmative pre-winner waiter"
  assert_gt_zero "$body" b2PrePend "OA8 b2 affirmative pre-winner pending count"
  assert_eq_val "$body" b2Take some:103 "OA8 b2 winning take? returns retained value"
  assert_eq_val "$body" b2Outcome err:spentSubmitted:selectOwner "OA8 b2 parked selectOwner loses claim and refuses"
  assert_eq_val "$body" b2Cont 0 "OA8 b2 losing selectOwner runs no continuation"
  assert_eq_val "$body" b2WcPost 0 "OA8 b2 waiter count after settlement"
  assert_eq_val "$body" b2PendPost 0 "OA8 b2 losing selectOwner withdraws its timer"

  assert_eq_val "$body" cPreWc 1 "OA8 c affirmative pre-winner waiter"
  assert_gt_zero "$body" cPrePend "OA8 c affirmative pre-winner pending count"
  assert_eq_val "$body" cTake some:104 "OA8 c take? wins the claim"
  assert_eq_val "$body" cPendingAfterLost 1 "OA8 c lost claim leaves the future timer registered"
  assert_eq_val "$body" cAdvance yes "OA8 c advance fires the timer"
  assert_eq_val "$body" cTimerWinner ok:timer "OA8 c plain select later wins on its timer, no duplicate"
  assert_eq_val "$body" cTimerCont 1 "OA8 c timer continuation count"
  assert_eq_val "$body" cWcPost 0 "OA8 c waiter count retired"
  assert_eq_val "$body" cPendPost 0 "OA8 c timer retired"
  assert_eq_val "$body" cTakeAfter none "OA8 c no duplicate value"

  assert_eq_val "$body" dPreWc 1 "OA8 d affirmative pre-winner waiter"
  assert_gt_zero "$body" dPrePend "OA8 d affirmative pre-winner pending count"
  assert_eq_val "$body" dCancelledValue cancelled "OA8 d cancelled selecting task value"
  assert_eq_val "$body" dCancelledDelivered 0 "OA8 d cancelled select never consumes or continues"
  assert_eq_val "$body" dCancelledWcPost 0 "OA8 d cancel withdraws waiter"
  assert_eq_val "$body" dCancelledPendPost 0 "OA8 d cancel retires timer"
  assert_eq_val "$body" dRearmWinner ok:submitted:105 "OA8 d value remains available once to the winner"
  assert_eq_val "$body" dRearmCont 1 "OA8 d winner continuation count"
  assert_eq_val "$body" dTakeAfter none "OA8 d no second value after consumption"
}

# --- OA9 — Claim-before-pendingWin: lost claim keeps already-registered arms eligible -----------------

check_oa9() {
  local body
  run_case OA9
  select_record OA9 body
  local -a fields=(
    aPreSlotWc aPreCellWc aPrePend aTake aPendAfterLost aContBeforeC
    aWinner aCont aPendPost aSlotWcPost aCellWcPost aTakeAfter
    bPreTakeA bWinner bCont bPendPost bSlotAWcPost bSlotBWcPost
    bTakeBAfter bSlotAWcAfterA bTakeA bTakeAAfter
    cSpentTake cWinner cCont cPendPost cSlotDWcPost cLaterCellWc
    cTakeAfterD cTakeAfterC
  )
  record_is "$body" "${fields[@]}" ||
    setup_error "OA9: the record is not the fixture's shape: [${body}]"
  local k
  for k in aPreSlotWc aPreCellWc aPrePend aPendAfterLost aContBeforeC aCont aPendPost \
    aSlotWcPost aCellWcPost bCont bPendPost bSlotAWcPost bSlotBWcPost bSlotAWcAfterA \
    cCont cPendPost cSlotDWcPost cLaterCellWc; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" aPreSlotWc 1 "OA9 a affirmative pre-winner submitted waiter"
  assert_eq_val "$body" aPreCellWc 1 "OA9 a affirmative pre-winner cell waiter"
  assert_gt_zero "$body" aPrePend "OA9 a affirmative pre-winner pending timer"
  assert_eq_val "$body" aTake some:201 "OA9 a take? wins the claim before the parked select callback"
  assert_eq_val "$body" aPendAfterLost 1 "OA9 a lost claim leaves the other arms registered"
  assert_eq_val "$body" aContBeforeC 0 "OA9 a lost claim runs no continuation"
  assert_eq_val "$body" aWinner ok:cell:cellReady "OA9 a already-registered cell arm wins after lost claim"
  assert_eq_val "$body" aCont 1 "OA9 a continuation count"
  assert_eq_val "$body" aPendPost 0 "OA9 a timer retired by cell win"
  assert_eq_val "$body" aSlotWcPost 0 "OA9 a submitted waiter retired"
  assert_eq_val "$body" aCellWcPost 0 "OA9 a cell waiter retired"
  assert_eq_val "$body" aTakeAfter none "OA9 a no duplicate value delivered"

  assert_eq_val "$body" bPreTakeA none "OA9 b pending submitted A has no value before select"
  assert_eq_val "$body" bWinner ok:submittedB:203 "OA9 b already-ready submitted B wins over pending A"
  assert_eq_val "$body" bCont 1 "OA9 b one continuation"
  assert_eq_val "$body" bPendPost 0 "OA9 b timer retired on B win"
  assert_eq_val "$body" bSlotAWcPost 0 "OA9 b pending A waiter withdrawn"
  assert_eq_val "$body" bSlotBWcPost 0 "OA9 b ready B waiter count zero"
  assert_eq_val "$body" bTakeBAfter none "OA9 b B consumed once by select"
  assert_eq_val "$body" bSlotAWcAfterA 0 "OA9 b later A completion not registered"
  assert_eq_val "$body" bTakeA some:202 "OA9 b A later completion retained for take?"
  assert_eq_val "$body" bTakeAAfter none "OA9 b A retained once only"

  assert_eq_val "$body" cSpentTake some:204 "OA9 c submitted arm spent before select via take?"
  assert_eq_val "$body" cWinner ok:submittedD:205 "OA9 c spent arm skipped in list order and next ready wins"
  assert_eq_val "$body" cCont 1 "OA9 c continuation count"
  assert_eq_val "$body" cPendPost 0 "OA9 c later timer not armed"
  assert_eq_val "$body" cSlotDWcPost 0 "OA9 c winner submitted waiter retired"
  assert_eq_val "$body" cLaterCellWc 0 "OA9 c later cell arm not registered after ready winner"
  assert_eq_val "$body" cTakeAfterD none "OA9 c winner consumed once"
  assert_eq_val "$body" cTakeAfterC none "OA9 c skipped spent arm not re-delivered"
}

case "$scenario" in
OA1) check_oa1 ;;
OA2) check_oa2 ;;
OA3) check_oa3 ;;
OA4) check_oa4 ;;
OA5) check_oa5 ;;
OA6) check_oa6 ;;
OA7) check_oa7 ;;
OA8) check_oa8 ;;
OA9) check_oa9 ;;
esac
printf '%s ok: %s\n' "$scenario" "$SELECTED_RECORD"
exit 0

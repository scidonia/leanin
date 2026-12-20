#!/usr/bin/env bash
#
# Behavior contract for the owner-lane synchronous IO lift on pinned computations,
# see tests/pinned-owner-lane-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake`/`.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1a
#
# OWN1a-OWN1f drive the public `Runtime.PinnedConn.liftIO`, `Runtime.PinnedConn.awaitLeaf`,
# `Runtime.PinnedConn.acceptedLoopId?`, `Runtime.PinnedConn.close`, `Runtime.PinnedConn.send`,
# `Runtime.Pinned.handle`, `Runtime.Pinned.start`/`startOn`, `Runtime.PinnedEntry.await`, and
# `Runtime.serveGroupCarriers` from a temporary public-API-only caller compiled into mktemp scratch and
# linked with the in-process loopback peer. The shell parses the caller's single structured record and owns
# the assertions.
#
# Exit: 0 when the scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup error (usage,
# missing repository file or built tree, build/compile/link failure, peer/route startup failure, watchdog
# timeout, caller nonzero exit, missing/repeated/extra/malformed record or field, or record-loader self-test
# failure).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_OWNER_LANE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_OWNER_LANE_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  OWN1a | OWN1b | OWN1c | OWN1d | OWN1e | OWN1f) ;;
  *)
    printf 'setup error: usage: %s OWN1a|OWN1b|OWN1c|OWN1d|OWN1e|OWN1f\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-owner-lane-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-owner-lane-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

readonly -a OWN1A_KEYS=(
  acceptedLoop metric0Tid ownerTid liftTid continuationTid value
  cellBefore cellAfter continuationCell actRuns sentHex sentLen peerHex peerLen peerEof done
)
readonly -a OWN1B_KEYS=(
  ownerTid metric0Tid actRuns caught caughtKind caughtText postLiftRuns
  sentHex sentLen peerHex peerLen peerEof done
)
readonly -a OWN1C_KEYS=(
  ownerTid metric0Tid preRuns preValue closed postResult postErrKind
  postErrIsConnClosed postErrText postActRuns done
)
readonly -a OWN1D_KEYS=(
  callerTid worker1Tid
  startSettlement startLiftTid startContTid startValue startCell startActRuns startThrowRuns
  startCaughtKind startCaughtText
  startOnSettlement startOnLiftTid startOnContTid startOnValue startOnCell startOnActRuns startOnThrowRuns
  startOnCaughtKind startOnCaughtText done
)
readonly -a OWN1E_KEYS=(
  ownerTid metric0Tid preActRuns stopActRuns refusedActRuns routeKind routeText done
)
readonly -a OWN1F_KEYS=(
  ownerTid metric0Tid closed preActRuns postActRuns routeKind routeText done
)

case "$scenario" in
  OWN1a) scenario_keys=("${OWN1A_KEYS[@]}") ;;
  OWN1b) scenario_keys=("${OWN1B_KEYS[@]}") ;;
  OWN1c) scenario_keys=("${OWN1C_KEYS[@]}") ;;
  OWN1d) scenario_keys=("${OWN1D_KEYS[@]}") ;;
  OWN1e) scenario_keys=("${OWN1E_KEYS[@]}") ;;
  OWN1f) scenario_keys=("${OWN1F_KEYS[@]}") ;;
esac

check_nat() {
  local key="$1" v
  v="$(field "$record" "$key")"
  is_nat "$v" || setup_error "record field '$key' is not decimal: [$v]" "record=[$record]"
}

check_nat_or_none() {
  local key="$1" v
  v="$(field "$record" "$key")"
  if [ "$v" != "none" ]; then
    is_nat "$v" || setup_error "record field '$key' is neither none nor decimal: [$v]" "record=[$record]"
  fi
}

check_hex() {
  local key="$1" v
  v="$(field "$record" "$key")"
  case "$v" in
    *[!0-9a-f]*) setup_error "record field '$key' is not lower-case hexadecimal: [$v]" "record=[$record]" ;;
  esac
}

check_text() {
  local key="$1" v
  v="$(field "$record" "$key")"
  case "$v" in
    *'|'* | *$'\n'*) setup_error "record field '$key' contains a pipe or newline" "record=[$record]" ;;
  esac
}

check_kind() {
  local key="$1"
  case "$(field "$record" "$key")" in
    none | userError | other) ;;
    *) setup_error "record field '$key' is not none|userError|other" "record=[$record]" ;;
  esac
}

check_settlement() {
  local key="$1"
  case "$(field "$record" "$key")" in
    none | refused | completed | failed | cancelled | laneStopped) ;;
    *) setup_error "record field '$key' is not a pinned-entry settlement" "record=[$record]" ;;
  esac
}

check_post_result() {
  local key="$1"
  case "$(field "$record" "$key")" in
    value | error | none) ;;
    *) setup_error "record field '$key' is not value|error|none" "record=[$record]" ;;
  esac
}

check_bit() {
  local key="$1"
  case "$(field "$record" "$key")" in
    0 | 1) ;;
    *) setup_error "record field '$key' is not 0|1" "record=[$record]" ;;
  esac
}

check_done() {
  [ "$(field "$record" done)" = "1" ] ||
    setup_error "record field 'done' is not 1" "record=[$record]"
}

validate_fields() {
  local case_id="$1" key
  case "$case_id" in
    OWN1a)
      for key in acceptedLoop metric0Tid ownerTid liftTid continuationTid value \
          cellBefore cellAfter continuationCell; do
        check_nat_or_none "$key"
      done
      for key in actRuns sentLen peerLen; do check_nat "$key"; done
      for key in sentHex peerHex; do check_hex "$key"; done
      check_bit peerEof
      check_done
      ;;
    OWN1b)
      for key in ownerTid metric0Tid; do check_nat_or_none "$key"; done
      for key in actRuns postLiftRuns sentLen peerLen; do check_nat "$key"; done
      check_bit caught
      check_kind caughtKind
      check_text caughtText
      for key in sentHex peerHex; do check_hex "$key"; done
      check_bit peerEof
      check_done
      ;;
    OWN1c)
      for key in ownerTid metric0Tid preValue; do check_nat_or_none "$key"; done
      for key in preRuns postActRuns; do check_nat "$key"; done
      check_bit closed
      check_post_result postResult
      check_kind postErrKind
      check_bit postErrIsConnClosed
      check_text postErrText
      check_done
      ;;
    OWN1d)
      for key in callerTid worker1Tid; do check_nat "$key"; done
      for key in startSettlement startOnSettlement; do check_settlement "$key"; done
      for key in startLiftTid startContTid startValue startCell \
          startOnLiftTid startOnContTid startOnValue startOnCell; do
        check_nat_or_none "$key"
      done
      for key in startActRuns startThrowRuns startOnActRuns startOnThrowRuns; do check_nat "$key"; done
      for key in startCaughtKind startOnCaughtKind; do check_kind "$key"; done
      for key in startCaughtText startOnCaughtText; do check_text "$key"; done
      check_done
      ;;
    OWN1e)
      for key in ownerTid metric0Tid; do check_nat_or_none "$key"; done
      for key in preActRuns stopActRuns refusedActRuns; do check_nat "$key"; done
      check_kind routeKind
      check_text routeText
      check_done
      ;;
    OWN1f)
      for key in ownerTid metric0Tid; do check_nat_or_none "$key"; done
      check_bit closed
      for key in preActRuns postActRuns; do check_nat "$key"; done
      check_kind routeKind
      check_text routeText
      check_done
      ;;
    *)
      setup_error "unknown scenario id: $case_id"
      ;;
  esac
}

# load_record_file <file> <case-id> <expected-key>...: exactly one stdout line carrying exactly one
# record:pinnedOwnerLane record for the case with the exact expected keys in order, a final done=1, and
# well-formed fields. A missing, repeated, extra or malformed record or field is a setup error.
load_record_file() {
  local file="$1" case_id="$2"
  shift 2
  local expected_keys=("$@")
  local -a lines tokens
  local i key tok
  [ -f "$file" ] || setup_error "stdout capture is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one stdout line, found ${#lines[@]}" "$(cat "$file")"
  local line="${lines[0]}"
  IFS='|' read -r -a tokens <<<"$line"
  [ "${tokens[0]:-}" = "record:pinnedOwnerLane" ] ||
    setup_error "record does not begin with record:pinnedOwnerLane" "record=[$line]"
  [ "${tokens[1]:-}" = "case=$case_id" ] ||
    setup_error "record does not carry case=$case_id" "record=[$line]"
  [ "${#tokens[@]}" -eq "$((2 + ${#expected_keys[@]}))" ] ||
    setup_error "record has ${#tokens[@]} members, expected $((2 + ${#expected_keys[@]}))" "record=[$line]"
  [ "${tokens[${#tokens[@]}-1]:-}" = "done=1" ] ||
    setup_error "record does not end with done=1" "record=[$line]"
  for i in "${!expected_keys[@]}"; do
    key="${expected_keys[$i]}"
    tok="${tokens[$((i + 2))]}"
    case "$tok" in
      "$key="*) ;;
      *) setup_error "record member $((i + 2)) is not a $key field" "record=[$line]" ;;
    esac
  done
  record="$line"
  validate_fields "$case_id"
}

record_loader_selftest() {
  local dir="$tmp/selftest" valid rc
  mkdir -p "$dir" || setup_error "cannot create the record-loader self-test directory"
  valid='record:pinnedOwnerLane|case=OWN1a|acceptedLoop=1|metric0Tid=1|ownerTid=1|liftTid=1|continuationTid=1|value=7|cellBefore=0|cellAfter=1|continuationCell=1|actRuns=1|sentHex=4142|sentLen=2|peerHex=4142|peerLen=2|peerEof=1|done=1'

  local expect
  selftest_case() {
    local file="$1" desc="$2" expect="$3" rc
    ( load_record_file "$file" OWN1a "${OWN1A_KEYS[@]}" ) >/dev/null 2>&1
    rc=$?
    if [ "$expect" = "reject" ]; then
      [ "$rc" -eq 2 ] ||
        setup_error "record-loader self-test: $desc was not rejected with exit 2 (got $rc)"
    else
      [ "$rc" -eq 0 ] ||
        setup_error "record-loader self-test: $desc was rejected with exit $rc"
    fi
  }

  printf '%s\n' "$valid" >"$dir/valid"
  selftest_case "$dir/valid" "a well-formed record" accept

  : >"$dir/missing_record"
  selftest_case "$dir/missing_record" "a missing record" reject

  printf '%s\n%s\n' "$valid" "$valid" >"$dir/repeated_record"
  selftest_case "$dir/repeated_record" "a repeated record" reject

  printf '%s\nextra\n' "$valid" >"$dir/extra_line"
  selftest_case "$dir/extra_line" "an extra stdout line" reject

  printf '%s\n' "${valid/|value=7/}" >"$dir/missing_key"
  selftest_case "$dir/missing_key" "a missing key" reject

  printf '%s\n' "$valid|extra=1" >"$dir/extra_key"
  selftest_case "$dir/extra_key" "an extra key" reject

  printf '%s\n' "${valid/value=7/value=7|value=7}" >"$dir/repeated_key"
  selftest_case "$dir/repeated_key" "a repeated key" reject

  printf '%s\n' "${valid/acceptedLoop=1|metric0Tid=1/metric0Tid=1|acceptedLoop=1}" >"$dir/out_of_order"
  selftest_case "$dir/out_of_order" "keys out of order" reject

  printf '%s\n' "${valid/actRuns=1/actRuns=abc}" >"$dir/malformed_nat"
  selftest_case "$dir/malformed_nat" "a non-decimal counter" reject

  printf '%s\n' "${valid/actRuns=1/actRuns=none}" >"$dir/malformed_counter_none"
  selftest_case "$dir/malformed_counter_none" "none for a required counter" reject

  printf '%s\n' "${valid/sentHex=4142/sentHex=4A}" >"$dir/malformed_hex_upper"
  selftest_case "$dir/malformed_hex_upper" "upper-case hex" reject

  printf '%s\n' "${valid/sentHex=4142/sentHex=41zz}" >"$dir/malformed_hex_digits"
  selftest_case "$dir/malformed_hex_digits" "non-hex digits" reject

  printf '%s\n' "${valid/peerEof=1/peerEof=2}" >"$dir/malformed_bit"
  selftest_case "$dir/malformed_bit" "a bit outside 0|1" reject

  printf '%s\n' "${valid/done=1/done=0}" >"$dir/malformed_done"
  selftest_case "$dir/malformed_done" "done other than 1" reject

  printf '%s\n' "${valid/|done=1/}" >"$dir/missing_done"
  selftest_case "$dir/missing_done" "a missing done member" reject

  printf '%s\n' "${valid/case=OWN1a/case=OWN1b}" >"$dir/wrong_case"
  selftest_case "$dir/wrong_case" "a wrong case id" reject

  printf '%s\n' "${valid/record:pinnedOwnerLane/record:pinnedOwnerLaneX}" >"$dir/bad_prefix"
  selftest_case "$dir/bad_prefix" "a wrong prefix" reject

  printf '%s\n' "${valid/value=7/value=7$'\n'extra}" >"$dir/embedded_newline"
  selftest_case "$dir/embedded_newline" "an embedded newline" reject

  printf '%s\n' "${valid/|value=7/|value=7|}" >"$dir/empty_member"
  selftest_case "$dir/empty_member" "an extra empty member" reject
}

assert_present() {
  local key="$1" what="$2" got
  got="$(field "$record" "$key")"
  [ "$got" != "none" ] ||
    assertion_failed "$what (field $key is none)" "record=[$record]"
}

assert_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(field "$record" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)" "record=[$record]"
}

assert_num_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(field "$record" "$key")"
  if [ "$got" = "none" ] || ! is_nat "$got"; then
    assertion_failed "$what (field $key=$got is not a present decimal)" "record=[$record]"
  fi
  [ "$got" -eq "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)" "record=[$record]"
}

assert_num_gt() {
  local key="$1" bound="$2" what="$3" got
  got="$(field "$record" "$key")"
  if [ "$got" = "none" ] || ! is_nat "$got"; then
    assertion_failed "$what (field $key=$got is not a present decimal)" "record=[$record]"
  fi
  [ "$got" -gt "$bound" ] ||
    assertion_failed "$what (field $key=$got, want > $bound)" "record=[$record]"
}

assert_same_num() {
  local k1="$1" k2="$2" what="$3" a b
  a="$(field "$record" "$k1")"
  b="$(field "$record" "$k2")"
  if [ "$a" = "none" ] || [ "$b" = "none" ] || ! is_nat "$a" || ! is_nat "$b"; then
    assertion_failed "$what (fields $k1=$a and $k2=$b are not both present decimals)" "record=[$record]"
  fi
  [ "$a" -eq "$b" ] ||
    assertion_failed "$what (field $k1=$a != $k2=$b)" "record=[$record]"
}

assert_hex_len() {
  local hexkey="$1" lenkey="$2" what="$3" hex len
  hex="$(field "$record" "$hexkey")"
  len="$(field "$record" "$lenkey")"
  [ "${#hex}" -eq "$((2 * len))" ] ||
    assertion_failed "$what (${#hex} hex digits for $lenkey=$len)" "record=[$record]"
}

expected_hex_of() {
  printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'
}

assert_own1a() {
  local expected_payload expected_hex key
  for key in acceptedLoop metric0Tid ownerTid liftTid continuationTid value \
      cellBefore cellAfter continuationCell; do
    assert_present "$key" "the $key observation is absent"
  done
  assert_num_gt sentLen 0 "the sent reply length is zero"
  assert_same_num acceptedLoop metric0Tid "the accepted loop identity differs from worker 0's carrier identity"
  assert_same_num acceptedLoop ownerTid "the handler owner identity differs from the accepted loop identity"
  assert_same_num acceptedLoop liftTid "the lifted action's identity differs from the accepted loop identity"
  assert_same_num acceptedLoop continuationTid "the continuation identity differs from the accepted loop identity"
  assert_num_eq value 7 "the lifted action did not return its value"
  assert_num_eq cellBefore 0 "the mutable cell did not start at 0"
  assert_num_eq cellAfter 1 "the lifted action did not update the mutable cell"
  assert_num_eq continuationCell 1 "the continuation did not observe the lifted action's cell update"
  assert_num_eq actRuns 1 "the lifted action did not run exactly once"
  expected_payload=$'OWN1a-v7-c1\n'
  expected_hex="$(expected_hex_of "$expected_payload")"
  assert_eq sentHex "$expected_hex" "the handler did not send the expected reply bytes"
  assert_num_eq sentLen 12 "the sent reply length is not 12"
  assert_hex_len sentHex sentLen "the sent hex length does not match sentLen"
  assert_num_eq peerLen 12 "the peer did not receive 12 bytes"
  assert_hex_len peerHex peerLen "the peer hex length does not match peerLen"
  assert_same_num peerLen sentLen "the peer's byte count differs from the sent byte count"
  assert_eq peerHex "$expected_hex" "the peer's received bytes differ from the sent reply bytes"
  assert_eq peerEof 1 "the peer did not observe end of stream after the route closed the connection"
}

assert_own1b() {
  local expected_payload expected_hex
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_num_eq actRuns 1 "the thrown lifted action did not run exactly once"
  assert_eq caught 1 "the lifted action's thrown error was not caught"
  assert_eq caughtKind userError "the caught error is not a userError"
  assert_eq caughtText ol-lift-boom "the caught userError message differs"
  assert_num_eq postLiftRuns 1 "the handler did not continue on the owner lane after catching"
  assert_num_gt sentLen 0 "the sent reply length is zero"
  expected_payload=$'OWN1b-caught-userError\n'
  expected_hex="$(expected_hex_of "$expected_payload")"
  assert_eq sentHex "$expected_hex" "the handler did not send the expected reply bytes"
  assert_num_eq sentLen 23 "the sent reply length is not 23"
  assert_hex_len sentHex sentLen "the sent hex length does not match sentLen"
  assert_num_eq peerLen 23 "the peer did not receive 23 bytes"
  assert_hex_len peerHex peerLen "the peer hex length does not match peerLen"
  assert_same_num peerLen sentLen "the peer's byte count differs from the sent byte count"
  assert_eq peerHex "$expected_hex" "the peer's received bytes differ from the sent reply bytes"
  assert_eq peerEof 1 "the peer did not observe end of stream after the route closed the connection"
}

assert_own1c() {
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_num_eq preRuns 1 "the pre-close lifted action did not run exactly once"
  assert_present preValue "the pre-close lifted value is absent"
  assert_num_eq preValue 33 "the pre-close lifted action did not return 33"
  assert_eq closed 1 "the post-close await-leaf registration did not record completion"
  assert_eq postResult error "the post-close liftIO did not fail"
  assert_eq postErrKind userError "the post-close liftIO error is not a userError"
  assert_eq postErrIsConnClosed 1 "the post-close liftIO error is not Io.isConnClosed"
  assert_num_eq postActRuns 0 "the post-close liftIO ran its action after the connection was closed"
}

assert_own1d() {
  assert_num_gt callerTid 0 "the caller thread identity is absent"
  assert_num_gt worker1Tid 0 "worker 1's carrier identity is absent"
  assert_present startLiftTid "the start body's lifted identity is absent"
  assert_present startContTid "the start body's continuation identity is absent"
  assert_present startValue "the start body's lifted value is absent"
  assert_present startCell "the start body's cell observation is absent"
  assert_present startOnLiftTid "the startOn body's lifted identity is absent"
  assert_present startOnContTid "the startOn body's continuation identity is absent"
  assert_present startOnValue "the startOn body's lifted value is absent"
  assert_present startOnCell "the startOn body's cell observation is absent"
  assert_num_eq startActRuns 1 "the start body's lifted action did not run exactly once"
  assert_num_eq startThrowRuns 1 "the start body's throwing action did not run exactly once"
  assert_num_eq startOnActRuns 1 "the startOn body's lifted action did not run exactly once"
  assert_num_eq startOnThrowRuns 1 "the startOn body's throwing action did not run exactly once"
  assert_eq startSettlement completed "the start body did not settle completed"
  assert_eq startOnSettlement completed "the startOn body did not settle completed"
  assert_same_num startLiftTid startContTid "the start body's continuation ran on a different identity than its lift"
  assert_same_num startLiftTid callerTid "the start body's lift did not run on the caller's worker 0 lane"
  assert_same_num startContTid callerTid "the start body's continuation did not run on the caller's worker 0 lane"
  assert_num_eq startValue 41 "the start body's lifted action did not return 41"
  assert_num_eq startCell 1 "the start body's cell was not updated"
  assert_eq startCaughtKind userError "the start body's caught error is not a userError"
  assert_eq startCaughtText ol-start-boom "the start body's caught userError message differs"
  assert_same_num startOnLiftTid startOnContTid "the startOn body's continuation ran on a different identity than its lift"
  assert_same_num startOnLiftTid worker1Tid "the startOn body's lift did not run on worker 1's lane"
  assert_same_num startOnContTid worker1Tid "the startOn body's continuation did not run on worker 1's lane"
  assert_num_eq startOnValue 42 "the startOn body's lifted action did not return 42"
  assert_num_eq startOnCell 1 "the startOn body's cell was not updated"
  assert_eq startOnCaughtKind userError "the startOn body's caught error is not a userError"
  assert_eq startOnCaughtText ol-start-on-boom "the startOn body's caught userError message differs"
}

assert_own1e() {
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_num_eq preActRuns 1 "the pre-stop lifted action did not run exactly once"
  assert_num_eq stopActRuns 1 "the stop calling lifted action did not run exactly once"
  assert_num_eq refusedActRuns 0 "the refused lifted action ran after the route stopped"
  assert_eq routeKind userError "the route outcome is not a userError"
  assert_eq routeText "OL1E:err:userError:closed:0:matchesPinned:1" "the route outcome does not carry the pinned closed error classification"
}

assert_own1f() {
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_eq closed 1 "the post-close await-leaf registration did not record completion"
  assert_num_eq preActRuns 1 "the pre-close lifted action did not run exactly once"
  assert_num_eq postActRuns 0 "the refused lifted action ran after the close and route stop"
  assert_eq routeKind userError "the route outcome is not a userError"
  assert_eq routeText "OL1F:err:userError:closed:0:matchesPinned:1" "the route-live refusal did not precede the connection-close refusal"
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Net.lean ]] || setup_error "LeanIn/Runtime/Net.lean is absent"
if grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "a built checkout is required (no fetch, no lake update, no manifest mutation)"
else
  [[ -d .lake/packages ]] ||
    setup_error ".lake/packages is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

record_loader_selftest

readonly loader_so="$tmp/lp-atomic.so"
readonly atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
readonly netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"

  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/OWN1-peer.o" \
    tests/pinned-owner-lane/OWN1-peer.c >"$tmp/peer.log" 2>&1 ||
    setup_error "the loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer.log")"

  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN1-caller.c" \
    <tests/pinned-owner-lane/OWN1-caller.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the OWN1 caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/OWN1-caller.c" ] || setup_error "the OWN1 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/OWN1-caller.c" "$tmp/OWN1-peer.o" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the OWN1 caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the OWN1 caller was not produced"
}

build_driver

timeout "$watchdog" "$tmp/caller" "$scenario" >"$tmp/run.log" 2>"$tmp/run.err"
rc=$?
if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
  setup_error "the $scenario caller did not finish within ${watchdog}s" \
    "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/run.err")"
fi
if [ "$rc" -ne 0 ]; then
  setup_error "the $scenario caller exited $rc" \
    "$(tail -n 30 "$tmp/run.log")" "$(tail -n 30 "$tmp/run.err")"
fi

load_record_file "$tmp/run.log" "$scenario" "${scenario_keys[@]}"

case "$scenario" in
  OWN1a) assert_own1a ;;
  OWN1b) assert_own1b ;;
  OWN1c) assert_own1c ;;
  OWN1d) assert_own1d ;;
  OWN1e) assert_own1e ;;
  OWN1f) assert_own1f ;;
esac

printf '%s\n' "$record"

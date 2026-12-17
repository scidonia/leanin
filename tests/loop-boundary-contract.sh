#!/usr/bin/env bash
# Carrier-loop boundary contract checks: see tests/loop-boundary-contract.md.
#
# Build the public executable once in a clean checkout:
#   nix develop -c lake build controls
#
# Then run the scenario from the repository root:
#   nix develop -c bash tests/loop-boundary-contract.sh LB1
#
# The fixture drives the public `controls` executable's `--loop-boundary` modes (`LB1 plain` and `LB1 carrier`)
# and parses each record field by field. It stages only temporary files for stdout/stderr capture; no network
# service, model or live clock is reached.
#
# Exit statuses classify a run exactly:
#   0   the scenario's Then holds
#   1   the scenario's own Then failed (a named record field or captured-stream relation did not hold, or the
#       driver reported its own scenario assertion failed)
#   2   setup only (missing executable, invocation failure, watchdog expiry, missing/repeated/malformed record,
#       or a false affirmative control)
set -euo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'loop-boundary-contract: SETUP ERROR: cannot resolve the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'loop-boundary-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-120}"
readonly EXE=".lake/build/bin/controls"
readonly scenario="${1:-}"

setup_error() {
  printf 'loop-boundary-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'loop-boundary-contract: %s THEN FAILED: %s\n' "$scenario" "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }

case "$scenario" in
LB1) ;;
*)
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/loop-boundary-contract.sh LB1"
  ;;
esac

[ -x "$EXE" ] || setup_error "missing executable: $EXE" \
  "run 'nix develop -c lake build controls' in this checkout first"
SELF="$(realpath "$EXE")" || setup_error "the executable path did not resolve: $EXE"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- record readers ----------------------------------------------------------------------------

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
  if [ "$n" -ne 1 ] || [ -z "$val" ]; then return 1; fi
  printf '%s' "$val"
}

bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" bound
  bound="$(field "$key" "$rec")" ||
    setup_error "$what: record has no single nonempty $key field (record: [$rec])"
  printf -v "$var" '%s' "$bound"
}

# check_record_shape <record> <case id> <what> <field>... — the record is `record:loopboundary|case=<id>|`
# followed by exactly the named `field=value` fields in order, each nonempty and appearing once. An extra,
# missing, empty, reordered or duplicated field is a malformed record, a setup failure rather than a scenario
# result.
check_record_shape() {
  local rec="$1" id="$2" what="$3"
  shift 3
  case "$rec" in
  "record:loopboundary|case=$id|"*) ;;
  *) setup_error "$what: record does not begin record:loopboundary|case=$id| (record: [$rec])" ;;
  esac
  local tail="${rec#"record:loopboundary|case=$id|"}"
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || setup_error "$what: unexpected extra field [$tok] (record: [$rec])"
    case "$tok" in
    "$k="?*) ;;
    *) setup_error "$what: expected field $k=<value>, got [$tok] (record: [$rec])" ;;
    esac
    n=$((n + 1))
  done < <(tokens "$tail")
  [ "$n" -eq "${#want[@]}" ] ||
    setup_error "$what: expected fields ${want[*]} in order, got $n (record: [$rec])"
}

# extract_record <file> <case id> <what> — the one nonempty stdout line beginning with
# `record:loopboundary|case=<id>|`. None or more than one is reported as a setup condition with the observed
# output.
extract_record() {
  local file="$1" id="$2" what="$3" line
  local -a matches=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    "record:loopboundary|case=$id|"*) matches+=("$line") ;;
    esac
  done < "$file"
  if [ "${#matches[@]}" -ne 1 ]; then
    setup_error "$what: expected exactly one record:loopboundary|case=$id| line, found ${#matches[@]}" \
      "output: [$(head -c 400 "$file" 2>/dev/null || true)]"
  fi
  printf '%s' "${matches[0]}"
}

require_decimal() {
  local value="$1" what="$2" record="$3"
  if [ -z "$value" ]; then then_failed "$what is empty (record: [$record])"; fi
  case "$value" in
  *[!0-9]*) then_failed "$what [$value] is not decimal (record: [$record])" ;;
  esac
}

check_subject_status() {
  local what="$1" rc="$2" out="$3" err="$4" out_text err_text
  case "$rc" in
  0) return 0 ;;
  1)
    out_text="$(cat "$out" 2>/dev/null || true)"
    err_text="$(cat "$err" 2>/dev/null || true)"
    then_failed "$what: the subject reported its own scenario assertion failed (exit 1)" \
      "stdout: [$out_text]" "stderr: [$err_text]"
    ;;
  2)
    out_text="$(cat "$out" 2>/dev/null || true)"
    err_text="$(cat "$err" 2>/dev/null || true)"
    setup_error "$what: the subject reported a setup failure (exit 2)" \
      "stdout: [$out_text]" "stderr: [$err_text]"
    ;;
  124)
    setup_error "$what: the invocation did not finish within ${WATCHDOG}s (watchdog bound; neither Then nor assertion evidence)" \
      "stdout: [$(cat "$out" 2>/dev/null || true)]" "stderr: [$(cat "$err" 2>/dev/null || true)]"
    ;;
  137)
    setup_error "$what: the invocation was terminated by SIGKILL (neither Then nor setup evidence)" \
      "stdout: [$(cat "$out" 2>/dev/null || true)]" "stderr: [$(cat "$err" 2>/dev/null || true)]"
    ;;
  *)
    setup_error "$what: the invocation exited $rc" \
      "stdout: [$(cat "$out" 2>/dev/null || true)]" "stderr: [$(cat "$err" 2>/dev/null || true)]"
    ;;
  esac
}

# line_count <file> <literal line> — the number of lines of <file> exactly equal to the literal line. Used both
# for the sent token's presence and for the unsent token's absence on the same captured stream.
line_count() {
  local file="$1" want="$2" line n=0
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "$want" ]; then n=$((n + 1)); fi
  done < "$file"
  printf '%s' "$n"
}

# --- LB1 — plain Runtime.run adopts for the run and refuses after it; withCarrierLoop + runOn adopts -----------

lb1() {
  local pout="$tmp/plain.out" perr="$tmp/plain.err" prc=0 prec
  local cout="$tmp/carrier.out" cerr="$tmp/carrier.err" crc=0 crec

  # Plain variant: adoption under plain Runtime.run, a within-run send, then a post-return send.
  bounded "$SELF" --loop-boundary LB1 plain >"$pout" 2>"$perr" || prc=$?
  check_subject_status "LB1 plain" "$prc" "$pout" "$perr"
  prec="$(extract_record "$pout" LB1 "LB1 plain")"
  check_record_shape "$prec" LB1 "LB1 plain record" variant outcome isAffinityNoCarrier error \
    loopContext withinRunSend withinRunBytes withinRunError postReturnSend postReturnError

  local p_variant p_outcome p_affinity p_error p_loop p_within p_bytes p_within_error
  local p_post p_post_error n_within n_post
  bound_field p_variant variant "$prec" "LB1 plain record"
  bound_field p_outcome outcome "$prec" "LB1 plain record"
  bound_field p_affinity isAffinityNoCarrier "$prec" "LB1 plain record"
  bound_field p_error error "$prec" "LB1 plain record"
  bound_field p_loop loopContext "$prec" "LB1 plain record"
  bound_field p_within withinRunSend "$prec" "LB1 plain record"
  bound_field p_bytes withinRunBytes "$prec" "LB1 plain record"
  bound_field p_within_error withinRunError "$prec" "LB1 plain record"
  bound_field p_post postReturnSend "$prec" "LB1 plain record"
  bound_field p_post_error postReturnError "$prec" "LB1 plain record"

  if [ "$p_variant" != plain ]; then
    then_failed "LB1 plain: variant=[$p_variant], expected plain (record: [$prec])"
  fi
  if [ "$p_outcome" != adopted ]; then
    then_failed "LB1 plain: outcome=[$p_outcome], expected adopted under plain Runtime.run's fresh loop (record: [$prec])"
  fi
  if [ "$p_affinity" != no ]; then
    then_failed "LB1 plain: isAffinityNoCarrier=[$p_affinity], expected no when adoption succeeded"
  fi
  if [ "$p_error" != none ]; then
    then_failed "LB1 plain: error=[$p_error], expected none when adoption succeeded"
  fi
  require_decimal "$p_loop" "LB1 plain loopContext" "$prec"
  if [ "$p_within" != ok ]; then
    then_failed "LB1 plain: withinRunSend=[$p_within], expected ok (record: [$prec])"
  fi
  if [ "$p_bytes" != 21 ]; then
    then_failed "LB1 plain: withinRunBytes=[$p_bytes], expected 21"
  fi
  if [ "$p_within_error" != none ]; then
    then_failed "LB1 plain: withinRunError=[$p_within_error], expected none when within-run send succeeded"
  fi
  if [ "$p_post" != failed ]; then
    then_failed "LB1 plain: postReturnSend=[$p_post], expected failed after the creating run released its loop" \
      "record: [$prec]"
  fi
  if [ "$p_post_error" != "Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop" ]; then
    then_failed "LB1 plain: postReturnError=[$p_post_error], expected the stopped-loop refusal" \
      "record: [$prec]"
  fi

  # Captured stream: the affirmative control is the within-run token's presence with the same line detector that
  # then finds the post-return token absent.
  n_within="$(line_count "$pout" "LB1-PLAIN-WITHIN:END")"
  if [ "$n_within" -ne 1 ]; then
    then_failed "LB1 plain: captured stdout held $n_within within-run token lines, expected exactly 1" \
      "stdout: [$(cat "$pout")]"
  fi
  n_post="$(line_count "$pout" "LB1-PLAIN-POST:END")"
  if [ "$n_post" -ne 0 ]; then
    then_failed "LB1 plain: captured stdout held $n_post post-return token lines, expected 0 (the post-return send failed)"
  fi

  # Carrier variant: adoption under Runtime.withCarrierLoop + Runtime.runOn, with the connection's context
  # observed equal to the loop's own native handle.
  bounded "$SELF" --loop-boundary LB1 carrier >"$cout" 2>"$cerr" || crc=$?
  check_subject_status "LB1 carrier" "$crc" "$cout" "$cerr"
  crec="$(extract_record "$cout" LB1 "LB1 carrier")"
  check_record_shape "$crec" LB1 "LB1 carrier record" variant outcome isAffinityNoCarrier error \
    loopContext connContext sameContext withinRunSend withinRunBytes withinRunError

  local c_variant c_outcome c_affinity c_error c_loop c_conn c_same c_within c_bytes c_within_error
  bound_field c_variant variant "$crec" "LB1 carrier record"
  bound_field c_outcome outcome "$crec" "LB1 carrier record"
  bound_field c_affinity isAffinityNoCarrier "$crec" "LB1 carrier record"
  bound_field c_error error "$crec" "LB1 carrier record"
  bound_field c_loop loopContext "$crec" "LB1 carrier record"
  bound_field c_conn connContext "$crec" "LB1 carrier record"
  bound_field c_same sameContext "$crec" "LB1 carrier record"
  bound_field c_within withinRunSend "$crec" "LB1 carrier record"
  bound_field c_bytes withinRunBytes "$crec" "LB1 carrier record"
  bound_field c_within_error withinRunError "$crec" "LB1 carrier record"

  if [ "$c_variant" != carrier ]; then
    then_failed "LB1 carrier: variant=[$c_variant], expected carrier (record: [$crec])"
  fi
  if [ "$c_outcome" != adopted ]; then
    then_failed "LB1 carrier: outcome=[$c_outcome], expected adopted under withCarrierLoop + runOn (record: [$crec])"
  fi
  if [ "$c_affinity" != no ]; then
    then_failed "LB1 carrier: isAffinityNoCarrier=[$c_affinity], expected no when adoption succeeded"
  fi
  if [ "$c_error" != none ]; then
    then_failed "LB1 carrier: error=[$c_error], expected none when adoption succeeded"
  fi
  require_decimal "$c_loop" "LB1 carrier loopContext" "$crec"
  require_decimal "$c_conn" "LB1 carrier connContext" "$crec"
  if [ "$c_conn" != "$c_loop" ]; then
    then_failed "LB1 carrier: connContext=[$c_conn] differs from loopContext=[$c_loop]; the connection did not adopt on the loop"
  fi
  if [ "$c_same" != yes ]; then
    then_failed "LB1 carrier: sameContext=[$c_same], expected yes"
  fi
  if [ "$c_within" != ok ]; then
    then_failed "LB1 carrier: withinRunSend=[$c_within], expected ok (record: [$crec])"
  fi
  if [ "$c_bytes" != 23 ]; then
    then_failed "LB1 carrier: withinRunBytes=[$c_bytes], expected 23"
  fi
  if [ "$c_within_error" != none ]; then
    then_failed "LB1 carrier: withinRunError=[$c_within_error], expected none when within-run send succeeded"
  fi
  if [ "$(line_count "$cout" "LB1-CARRIER-WITHIN:END")" -ne 1 ]; then
    then_failed "LB1 carrier: captured stdout did not hold exactly one carrier within-run token line" \
      "stdout: [$(cat "$cout")]"
  fi

  note "LB1|ok|plain=adopted-within-ok-post-refused|carrier=adopted-sameContext=yes"
}

lb1

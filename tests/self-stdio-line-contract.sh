#!/usr/bin/env bash
# Self-stdio line protocol contract checks: see tests/self-stdio-line-contract.md.
#
# Run one scenario from the repository root; the fixture builds the public executable it drives
# (`lake build selfStdioLineTest`) before observation:
#   nix develop -c bash tests/self-stdio-line-contract.sh SL1
#   nix develop -c bash tests/self-stdio-line-contract.sh SL2
#   nix develop -c bash tests/self-stdio-line-contract.sh SL3
#   nix develop -c bash tests/self-stdio-line-contract.sh SL4
#   nix develop -c bash tests/self-stdio-line-contract.sh SL5
#
# The fixture drives the public `selfStdioLineTest` executable's modes and parses its
# `record:selfstdioline|case=<id>|...` lines field by field. It stages only local pipes, scripted input and
# temporary files; no network service, model or live clock is reached.
#
# Exit statuses classify a run exactly:
#   0   the scenario's Then holds
#   1   the scenario's own Then failed (a named record field or captured-byte relation did not hold, or the
#       driver reported its own scenario assertion failed)
#   2   setup only (missing executable, invocation failure, watchdog expiry, missing/repeated/malformed record,
#       or a false affirmative control)
set -euo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'self-stdio-line-contract: SETUP ERROR: cannot resolve the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'self-stdio-line-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-900}"
readonly EXE=".lake/build/bin/selfStdioLineTest"
readonly scenario="${1:-}"
readonly EXPECTED_LOOP_STOPPED_VOICE='Io: the handle'\''s carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop'
readonly DELIMITER_DECISION='strip-lf-and-one-cr'

setup_error() {
  printf 'self-stdio-line-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'self-stdio-line-contract: %s THEN FAILED: %s\n' "$scenario" "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

case "$scenario" in
SL1 | SL2 | SL3 | SL4 | SL5) ;;
*)
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/self-stdio-line-contract.sh <SL1|SL2|SL3|SL4|SL5>"
  ;;
esac

build_out=""
build_status=0
build_out="$(bounded_build lake build selfStdioLineTest 2>&1)" || build_status=$?
if [ "$build_status" -eq 124 ]; then
  setup_error "selfStdioLineTest did not build within ${BUILD_WATCHDOG}s" "$(tail -n 20 <<<"$build_out")"
fi
if [ "$build_status" -ne 0 ]; then
  setup_error "selfStdioLineTest did not build (status $build_status)" "$(tail -n 20 <<<"$build_out")"
fi
[ -x "$EXE" ] || setup_error "missing executable after build: $EXE" \
  "run 'nix develop -c lake build selfStdioLineTest' in this checkout first"
SELF="$(realpath "$EXE")" || setup_error "the executable path did not resolve: $EXE"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- record readers -----------------------------------------------------------------------------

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

# check_record_shape <record> <case id> <what> <field>... — the record is
# `record:selfstdioline|case=<id>|` followed by exactly the named `field=value` fields in order, each nonempty
# and appearing once. An extra, missing, empty, reordered or duplicated field is a malformed record, a setup
# failure rather than a scenario result.
check_record_shape() {
  local rec="$1" id="$2" what="$3"
  shift 3
  case "$rec" in
  "record:selfstdioline|case=$id|"*) ;;
  *) setup_error "$what: record does not begin record:selfstdioline|case=$id| (record: [$rec])" ;;
  esac
  local tail="${rec#"record:selfstdioline|case=$id|"}"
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

# collect_records <file> <case id> <what> — fill RECORD_LINES with every stdout line beginning with
# `record:selfstdioline|case=<id>|`. Zero records is reported as a setup condition with the observed output.
RECORD_LINES=()
collect_records() {
  local file="$1" id="$2" what="$3" line
  RECORD_LINES=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    "record:selfstdioline|case=$id|"*) RECORD_LINES+=("$line") ;;
    esac
  done < "$file"
  if [ "${#RECORD_LINES[@]}" -eq 0 ]; then
    setup_error "$what: expected at least one record:selfstdioline|case=$id| line, found 0" \
      "output: [$(head -c 400 "$file" 2>/dev/null || true)]"
  fi
}

# extract_record <file> <case id> <what> — the one nonempty stdout line beginning with
# `record:selfstdioline|case=<id>|`. None or more than one is reported as a setup condition with the observed
# output.
extract_record() {
  local file="$1" id="$2" what="$3" line
  local -a matches=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    "record:selfstdioline|case=$id|"*) matches+=("$line") ;;
    esac
  done < "$file"
  if [ "${#matches[@]}" -ne 1 ]; then
    setup_error "$what: expected exactly one record:selfstdioline|case=$id| line, found ${#matches[@]}" \
      "output: [$(head -c 400 "$file" 2>/dev/null || true)]"
  fi
  printf '%s' "${matches[0]}"
}

require_decimal() {
  local value="$1" what="$2" record="$3"
  if [ -z "$value" ]; then setup_error "$what is empty (record: [$record])"; fi
  case "$value" in
  *[!0-9]*) setup_error "$what [$value] is not decimal (record: [$record])" ;;
  esac
}

require_hex() {
  local value="$1" what="$2" record="$3"
  if [ -z "$value" ]; then setup_error "$what is empty (record: [$record])"; fi
  case "$value" in
  *[!0-9a-f]*) setup_error "$what [$value] is not lowercase hex (record: [$record])" ;;
  esac
  if [ $((${#value} % 2)) -ne 0 ]; then
    setup_error "$what [$value] has an odd number of hex digits (record: [$record])"
  fi
}

hex_of() { od -An -tx1 -v | tr -d ' \n'; }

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
    setup_error "$what: the invocation was terminated by SIGKILL (watchdog bound; neither Then nor assertion evidence)" \
      "stdout: [$(cat "$out" 2>/dev/null || true)]" "stderr: [$(cat "$err" 2>/dev/null || true)]"
    ;;
  *)
    setup_error "$what: the invocation exited $rc" \
      "stdout: [$(cat "$out" 2>/dev/null || true)]" "stderr: [$(cat "$err" 2>/dev/null || true)]"
    ;;
  esac
}

# --- SL1 — short accept is a typed refusal with no flush after it -------------------------------

sl1() {
  local out="$tmp/sl1.out" err="$tmp/sl1.err" rc=0
  bounded "$SELF" SL1 >"$out" 2>"$err" || rc=$?
  check_subject_status SL1 "$rc" "$out" "$err"

  collect_records "$out" SL1 "SL1"
  if [ "${#RECORD_LINES[@]}" -ne 2 ]; then
    setup_error "SL1: expected exactly two record:selfstdioline|case=SL1| lines, found ${#RECORD_LINES[@]}" \
      "output: [$(head -c 400 "$out" 2>/dev/null || true)]"
  fi
  local short_rec="${RECORD_LINES[0]}" full_rec="${RECORD_LINES[1]}"
  local leg short_write accepted size ops expected_voice stderr_text
  local full_leg full_short full_accepted full_size full_ops

  check_record_shape "$short_rec" SL1 "SL1 short-leg record" leg shortWrite accepted size ops
  bound_field leg leg "$short_rec" "SL1 short-leg record"
  if [ "$leg" != short ]; then
    setup_error "SL1: first record leg=[$leg], expected short (record: [$short_rec])"
  fi
  bound_field short_write shortWrite "$short_rec" "SL1 short-leg record"
  bound_field accepted accepted "$short_rec" "SL1 short-leg record"
  bound_field size size "$short_rec" "SL1 short-leg record"
  bound_field ops ops "$short_rec" "SL1 short-leg record"
  require_decimal "$accepted" "SL1 short-leg accepted" "$short_rec"
  require_decimal "$size" "SL1 short-leg size" "$short_rec"

  if [ "$short_write" != yes ]; then
    then_failed "SL1: short-leg shortWrite=[$short_write], expected yes (record: [$short_rec])"
  fi
  if [ "$accepted" != 3 ]; then
    then_failed "SL1: short-leg accepted=[$accepted], expected 3 (record: [$short_rec])"
  fi
  if [ "$size" != 10 ]; then
    then_failed "SL1: short-leg size=[$size], expected 10 (record: [$short_rec])"
  fi
  if [ "$ops" != write ]; then
    then_failed "SL1: short-leg ops=[$ops], expected write with no flush entry after the refusal (record: [$short_rec])"
  fi
  expected_voice="Net.SelfStdio: write accepted ${accepted} of ${size} bytes"
  stderr_text="$(cat "$err" 2>/dev/null || true)"
  if [ "$stderr_text" != "$expected_voice" ]; then
    then_failed "SL1: captured stderr does not equal the typed voice derived from the record's accepted=$accepted size=$size" \
      "expected stderr: [$expected_voice]" "observed stderr: [$stderr_text]"
  fi

  # Affirmative control, same run: full-accept leg through the same stub/detector/record grammar.
  check_record_shape "$full_rec" SL1 "SL1 full-accept control record" leg shortWrite accepted size ops
  bound_field full_leg leg "$full_rec" "SL1 full-accept control record"
  if [ "$full_leg" != full ]; then
    setup_error "SL1 affirmative control: second record leg=[$full_leg], expected full (record: [$full_rec])"
  fi
  bound_field full_short shortWrite "$full_rec" "SL1 full-accept control record"
  bound_field full_accepted accepted "$full_rec" "SL1 full-accept control record"
  bound_field full_size size "$full_rec" "SL1 full-accept control record"
  bound_field full_ops ops "$full_rec" "SL1 full-accept control record"
  require_decimal "$full_accepted" "SL1 full-accept control accepted" "$full_rec"
  require_decimal "$full_size" "SL1 full-accept control size" "$full_rec"
  if [ "$full_short" != no ] || [ "$full_ops" != write,flush ] ||
    [ "$full_accepted" != "$full_size" ] || [ "$full_size" != 10 ]; then
    setup_error "SL1 affirmative control: full-accept leg did not report shortWrite=no, accepted=size=10, ops=write,flush (record: [$full_rec])"
  fi

  note "SL1|ok|shortWrite=$short_write|accepted=$accepted|size=$size|ops=$ops|voiceDerived=yes|controlFull=write,flush"
}

# --- SL2 — full send flushes strictly after write completion ------------------------------------

sl2() {
  local out="$tmp/sl2.out" err="$tmp/sl2.err" rc=0
  bounded "$SELF" SL2 >"$out" 2>"$err" || rc=$?
  check_subject_status SL2 "$rc" "$out" "$err"

  local rec ops accepted size op_log stderr_text write_end_accepted
  rec="$(extract_record "$out" SL2 "SL2")"
  check_record_shape "$rec" SL2 "SL2 record" ops accepted size opLog
  bound_field ops ops "$rec" "SL2 record"
  bound_field accepted accepted "$rec" "SL2 record"
  bound_field size size "$rec" "SL2 record"
  bound_field op_log opLog "$rec" "SL2 record"
  require_decimal "$accepted" "SL2 accepted" "$rec"
  require_decimal "$size" "SL2 size" "$rec"

  if [ "$ops" != write,flush ]; then
    then_failed "SL2: ops=[$ops], expected write,flush (record: [$rec])"
  fi
  if [ "$accepted" != "$size" ]; then
    then_failed "SL2: accepted=[$accepted] differs from size=[$size] (record: [$rec])"
  fi
  if [ "$size" != 10 ] || [ "$accepted" != 10 ]; then
    then_failed "SL2: accepted=[$accepted] size=[$size], expected the 10-byte payload fully accepted (record: [$rec])"
  fi

  local -a entries=()
  IFS=',' read -r -a entries <<< "$op_log"
  if [ "${#entries[@]}" -ne 3 ]; then
    then_failed "SL2: opLog=[$op_log] does not hold exactly the three ordered entries write-start, write-end:<n>, flush" \
      "record: [$rec]"
  fi
  if [ "${entries[0]}" != write-start ]; then
    then_failed "SL2: opLog first entry is [${entries[0]}], expected write-start (record: [$rec])"
  fi
  case "${entries[1]}" in
  write-end:*) write_end_accepted="${entries[1]#write-end:}" ;;
  *)
    then_failed "SL2: opLog second entry is [${entries[1]}], expected write-end:<n> (record: [$rec])"
    ;;
  esac
  require_decimal "$write_end_accepted" "SL2 opLog write-end accepted count" "$rec"
  if [ "${entries[2]}" != flush ]; then
    then_failed "SL2: opLog third entry is [${entries[2]}], expected flush after write-end (record: [$rec])"
  fi
  if [ "$write_end_accepted" != "$accepted" ]; then
    then_failed "SL2: opLog write-end accepted count [$write_end_accepted] disagrees with accepted=[$accepted] (record: [$rec])"
  fi

  stderr_text="$(cat "$err" 2>/dev/null || true)"
  if [ -n "$stderr_text" ]; then
    then_failed "SL2: unexpected stderr on a no-throw full send: [$stderr_text]" "record: [$rec]"
  fi

  note "SL2|ok|ops=$ops|accepted=$accepted|size=$size|opLog=$op_log"
}

# --- SL3 — capped line read over the real self-stdio pair --------------------------------------

DETECTOR_IS_CONTROL=no

record_fail() {
  local msg="$1"
  shift
  if [ "$DETECTOR_IS_CONTROL" = yes ]; then
    setup_error "$msg" "$@"
  else
    then_failed "$msg" "$@"
  fi
}

sl3_check_alpha() {
  local rec="$1" what="$2" exp_hex="$3" exp_bytes="$4" exp_delim="$5"
  local leg outcome bytes hex delimiter
  check_record_shape "$rec" SL3 "$what" leg outcome bytes hex delimiter
  bound_field leg leg "$rec" "$what"
  bound_field outcome outcome "$rec" "$what"
  bound_field bytes bytes "$rec" "$what"
  bound_field hex hex "$rec" "$what"
  bound_field delimiter delimiter "$rec" "$what"
  if [ "$leg" != alpha ]; then
    record_fail "$what: leg=[$leg], expected alpha (record: [$rec])"
  fi
  if [ "$outcome" != found ]; then
    record_fail "$what: outcome=[$outcome], expected found (record: [$rec])"
  fi
  require_decimal "$bytes" "$what bytes" "$rec"
  if [ "$bytes" -ne "$exp_bytes" ]; then
    record_fail "$what: bytes=$bytes is not the scanned line length $exp_bytes (record: [$rec])"
  fi
  require_hex "$hex" "$what hex" "$rec"
  if [ "$hex" != "$exp_hex" ]; then
    record_fail "$what: returned line hex does not equal the expected line hex byte-for-byte" \
      "observed: [$hex]" "expected: [$exp_hex]"
  fi
  if [ "$delimiter" != "$exp_delim" ]; then
    record_fail "$what: delimiter=[$delimiter], expected $exp_delim (record: [$rec])"
  fi
}

sl3_check_oversize() {
  local rec="$1" what="$2" exp_hex="$3" exp_bytes="$4" exp_delim="$5"
  local leg first retry bytes hex delimiter
  check_record_shape "$rec" SL3 "$what" leg first retry bytes hex delimiter
  bound_field leg leg "$rec" "$what"
  bound_field first first "$rec" "$what"
  bound_field retry retry "$rec" "$what"
  bound_field bytes bytes "$rec" "$what"
  bound_field hex hex "$rec" "$what"
  bound_field delimiter delimiter "$rec" "$what"
  if [ "$leg" != oversize ]; then
    record_fail "$what: leg=[$leg], expected oversize (record: [$rec])"
  fi
  if [ "$first" != capped ]; then
    record_fail "$what: first=[$first], expected capped on the maxLen 4096 read (record: [$rec])"
  fi
  if [ "$retry" != found ]; then
    record_fail "$what: retry=[$retry], expected found on the maxLen 8192 retry (record: [$rec])"
  fi
  require_decimal "$bytes" "$what bytes" "$rec"
  if [ "$bytes" -ne "$exp_bytes" ]; then
    record_fail "$what: bytes=$bytes is not the scanned line length $exp_bytes (record: [$rec])"
  fi
  require_hex "$hex" "$what hex" "$rec"
  if [ "$hex" != "$exp_hex" ]; then
    record_fail "$what: returned line hex does not equal the expected complete line hex byte-for-byte" \
      "observed length: [$((${#hex} / 2)) bytes]" "expected length: [$((${#exp_hex} / 2)) bytes]"
  fi
  if [ "$delimiter" != "$exp_delim" ]; then
    record_fail "$what: delimiter=[$delimiter], expected $exp_delim (record: [$rec])"
  fi
}

sl3_check_crlf() {
  local rec="$1" what="$2" exp_hex="$3" exp_bytes="$4" exp_delim="$5"
  local leg outcome stripped bytes hex delimiter
  check_record_shape "$rec" SL3 "$what" leg outcome stripped bytes hex delimiter
  bound_field leg leg "$rec" "$what"
  bound_field outcome outcome "$rec" "$what"
  bound_field stripped stripped "$rec" "$what"
  bound_field bytes bytes "$rec" "$what"
  bound_field hex hex "$rec" "$what"
  bound_field delimiter delimiter "$rec" "$what"
  if [ "$leg" != crlf ]; then
    record_fail "$what: leg=[$leg], expected crlf (record: [$rec])"
  fi
  if [ "$outcome" != found ]; then
    record_fail "$what: outcome=[$outcome], expected found (record: [$rec])"
  fi
  if [ "$stripped" != yes ]; then
    record_fail "$what: stripped=[$stripped], expected yes (record: [$rec])"
  fi
  require_decimal "$bytes" "$what bytes" "$rec"
  if [ "$bytes" -ne "$exp_bytes" ]; then
    record_fail "$what: bytes=$bytes is not the scanned line length $exp_bytes (record: [$rec])"
  fi
  require_hex "$hex" "$what hex" "$rec"
  if [ "$hex" != "$exp_hex" ]; then
    record_fail "$what: returned line hex does not equal the CRLF-stripped line hex byte-for-byte" \
      "observed: [$hex]" "expected: [$exp_hex]"
  fi
  if [ "$delimiter" != "$exp_delim" ]; then
    record_fail "$what: delimiter=[$delimiter], expected $exp_delim (record: [$rec])"
  fi
}

sl3_check_bare_cr() {
  local rec="$1" what="$2" exp_hex="$3" exp_bytes="$4" exp_delim="$5"
  local leg outcome stripped bytes hex delimiter
  check_record_shape "$rec" SL3 "$what" leg outcome stripped bytes hex delimiter
  bound_field leg leg "$rec" "$what"
  bound_field outcome outcome "$rec" "$what"
  bound_field stripped stripped "$rec" "$what"
  bound_field bytes bytes "$rec" "$what"
  bound_field hex hex "$rec" "$what"
  bound_field delimiter delimiter "$rec" "$what"
  if [ "$leg" != bareCR ]; then
    record_fail "$what: leg=[$leg], expected bareCR (record: [$rec])"
  fi
  if [ "$outcome" != found ]; then
    record_fail "$what: outcome=[$outcome], expected found (record: [$rec])"
  fi
  if [ "$stripped" != no ]; then
    record_fail "$what: stripped=[$stripped], expected no (the bare CR is never stripped) (record: [$rec])"
  fi
  require_decimal "$bytes" "$what bytes" "$rec"
  if [ "$bytes" -ne "$exp_bytes" ]; then
    record_fail "$what: bytes=$bytes is not the scanned line length $exp_bytes (record: [$rec])"
  fi
  require_hex "$hex" "$what hex" "$rec"
  if [ "$hex" != "$exp_hex" ]; then
    record_fail "$what: returned line hex does not equal the bare-CR-preserving line hex byte-for-byte" \
      "observed: [$hex]" "expected: [$exp_hex]"
  fi
  if [ "$delimiter" != "$exp_delim" ]; then
    record_fail "$what: delimiter=[$delimiter], expected $exp_delim (record: [$rec])"
  fi
}

sl3() {
  local out="$tmp/sl3.out" err="$tmp/sl3.err" rc=0
  local ctrl_out="$tmp/sl3.control.out" ctrl_err="$tmp/sl3.control.err" crc=0
  local alpha_line='SL3-ALPHA' crlf_line='SL3-CRLF' bare_line=$'SL3-BARE\rCR'
  local crlf_payload=$'SL3-CRLF\r' bare_payload=$'SL3-BARE\rCR'
  local big_payload big_hex alpha_hex crlf_hex bare_hex
  local alpha_bytes crlf_bytes bare_bytes big_bytes

  big_payload="SL3-BIG-$(printf '%4992s' '' | tr ' ' 'x')"
  if [ "${#big_payload}" -ne 5000 ]; then
    setup_error "SL3: internal payload length ${#big_payload}, expected 5000"
  fi
  alpha_hex="$(printf '%s' "$alpha_line" | hex_of)"
  big_hex="$(printf '%s' "$big_payload" | hex_of)"
  crlf_hex="$(printf '%s' "$crlf_line" | hex_of)"
  bare_hex="$(printf '%s' "$bare_line" | hex_of)"
  alpha_bytes=$((${#alpha_line} + 1))
  big_bytes=$((${#big_payload} + 1))
  crlf_bytes=$((${#crlf_payload} + 1))
  bare_bytes=$((${#bare_payload} + 1))

  : > "$err"
  {
    bounded "$SELF" SL3 2>>"$err" |
      bounded "$SELF" SL3-read 2>>"$err" >"$out"
  } || rc=$?
  check_subject_status SL3 "$rc" "$out" "$err"

  collect_records "$out" SL3 "SL3 reader"
  if [ "${#RECORD_LINES[@]}" -ne 4 ]; then
    setup_error "SL3: expected exactly four record:selfstdioline|case=SL3| lines, found ${#RECORD_LINES[@]}" \
      "output: [$(head -c 400 "$out" 2>/dev/null || true)]"
  fi
  DETECTOR_IS_CONTROL=no
  sl3_check_alpha "${RECORD_LINES[0]}" "SL3 alpha record" "$alpha_hex" "$alpha_bytes" "$DELIMITER_DECISION"
  sl3_check_oversize "${RECORD_LINES[1]}" "SL3 oversize record" "$big_hex" "$big_bytes" "$DELIMITER_DECISION"
  sl3_check_crlf "${RECORD_LINES[2]}" "SL3 crlf record" "$crlf_hex" "$crlf_bytes" "$DELIMITER_DECISION"
  sl3_check_bare_cr "${RECORD_LINES[3]}" "SL3 bareCR record" "$bare_hex" "$bare_bytes" "$DELIMITER_DECISION"

  # Affirmative control: the same child reader mode on plain shell printf into real fd 0, with no adoption on
  # the source side. The stream ends before the oversize leg, so the child stops after the alpha record.
  printf '%s\n' "$alpha_line" |
    bounded "$SELF" SL3-read >"$ctrl_out" 2>"$ctrl_err" || crc=$?
  if [ "$crc" -ne 0 ]; then
    setup_error "SL3 affirmative control (printf -> SL3-read) exited $crc: a false control proves nothing about the reader/detector" \
      "stdout: [$(cat "$ctrl_out" 2>/dev/null || true)]" "stderr: [$(cat "$ctrl_err" 2>/dev/null || true)]"
  fi
  collect_records "$ctrl_out" SL3 "SL3 affirmative control reader"
  if [ "${#RECORD_LINES[@]}" -ne 1 ]; then
    setup_error "SL3 affirmative control: expected exactly one record:selfstdioline|case=SL3| alpha line, found ${#RECORD_LINES[@]}" \
      "stdout: [$(cat "$ctrl_out" 2>/dev/null || true)]"
  fi
  DETECTOR_IS_CONTROL=yes
  sl3_check_alpha "${RECORD_LINES[0]}" "SL3 affirmative control alpha record" "$alpha_hex" "$alpha_bytes" "$DELIMITER_DECISION"
  DETECTOR_IS_CONTROL=no

  note "SL3|ok|alpha=found|oversize=capped->found|crlf=stripped|bareCR=preserved|delimiter=$DELIMITER_DECISION|control=printf-alpha-equal"
}

# --- SL4 — plain Runtime.run versus carrier loop across calls ----------------------------------

sl4() {
  local plain_out="$tmp/sl4.plain.out" plain_err="$tmp/sl4.plain.err" plain_rc=0
  local carrier_out="$tmp/sl4.carrier.out" carrier_err="$tmp/sl4.carrier.err" carrier_rc=0
  local plain_body="$tmp/sl4.plain.body" carrier_body="$tmp/sl4.carrier.body"
  local plain_expected="$tmp/sl4.plain.expected" carrier_expected="$tmp/sl4.carrier.expected"
  printf 'P1\n' > "$plain_expected"
  printf 'C1\nC2\n' > "$carrier_expected"

  # Plain leg: two sequential plain Runtime.run calls in its own process (the singleton cell is process-global).
  bounded "$SELF" SL4 plain >"$plain_out" 2>"$plain_err" || plain_rc=$?
  check_subject_status "SL4 plain" "$plain_rc" "$plain_out" "$plain_err"

  local plain_rec plain_variant plain_first plain_second plain_voice
  plain_rec="$(extract_record "$plain_out" SL4 "SL4 plain")"
  check_record_shape "$plain_rec" SL4 "SL4 plain record" variant plainFirst plainSecond plainSecondVoice
  bound_field plain_variant variant "$plain_rec" "SL4 plain record"
  if [ "$plain_variant" != plain ]; then
    setup_error "SL4 plain: record variant=[$plain_variant], expected plain (record: [$plain_rec])"
  fi
  bound_field plain_first plainFirst "$plain_rec" "SL4 plain record"
  bound_field plain_second plainSecond "$plain_rec" "SL4 plain record"
  bound_field plain_voice plainSecondVoice "$plain_rec" "SL4 plain record"

  # Carrier leg: two sequential runOn calls on one withCarrierLoop, in its own process.
  bounded "$SELF" SL4 carrier >"$carrier_out" 2>"$carrier_err" || carrier_rc=$?
  check_subject_status "SL4 carrier" "$carrier_rc" "$carrier_out" "$carrier_err"

  local carrier_rec carrier_variant carrier_first carrier_second
  carrier_rec="$(extract_record "$carrier_out" SL4 "SL4 carrier")"
  check_record_shape "$carrier_rec" SL4 "SL4 carrier record" variant carrierFirst carrierSecond
  bound_field carrier_variant variant "$carrier_rec" "SL4 carrier record"
  if [ "$carrier_variant" != carrier ]; then
    setup_error "SL4 carrier: record variant=[$carrier_variant], expected carrier (record: [$carrier_rec])"
  fi
  bound_field carrier_first carrierFirst "$carrier_rec" "SL4 carrier record"
  bound_field carrier_second carrierSecond "$carrier_rec" "SL4 carrier record"

  # Delivered bytes at the captured stdout boundary, independent of the record's self-reported fields.
  grep -v -x -F "$plain_rec" "$plain_out" > "$plain_body" || true
  if ! cmp -s "$plain_expected" "$plain_body"; then
    then_failed "SL4 plain: captured stdout (excluding the record line) is not byte-equal to P1\\n (P2 must never be delivered)" \
      "expected: [$(cat "$plain_expected")]" "observed: [$(cat "$plain_body" 2>/dev/null || true)]"
  fi
  grep -v -x -F "$carrier_rec" "$carrier_out" > "$carrier_body" || true
  if ! cmp -s "$carrier_expected" "$carrier_body"; then
    then_failed "SL4 carrier: captured stdout (excluding the record line) is not byte-equal to C1\\nC2\\n" \
      "expected: [$(cat "$carrier_expected")]" "observed: [$(cat "$carrier_body" 2>/dev/null || true)]"
  fi

  # claimVerified is computed from both legs' outcomes together in this fixture run.
  local claim_verified=no
  if [ "$plain_first" = ok ] && [ "$plain_second" = refused ] &&
    [ "$plain_voice" = "$EXPECTED_LOOP_STOPPED_VOICE" ] &&
    [ "$carrier_first" = ok ] && [ "$carrier_second" = ok ]; then
    claim_verified=yes
  fi
  if [ "$claim_verified" != yes ]; then
    then_failed "SL4: claimVerified=$claim_verified, expected yes (both legs' outcomes together)" \
      "plain record: [$plain_rec]" "carrier record: [$carrier_rec]" \
      "expected plainSecondVoice: [$EXPECTED_LOOP_STOPPED_VOICE]"
  fi

  note "SL4|ok|plain=ok/refused:$plain_voice|carrier=ok/ok|claimVerified=$claim_verified"
}

# --- SL5 — demo-grade REPL body end-to-end -----------------------------------------------------

sl5() {
  local out="$tmp/sl5.out" err="$tmp/sl5.err" input="$tmp/sl5.in"
  local expected="$tmp/sl5.expected" clean="$tmp/sl5.responses" rc=0
  local line1='SL5-LINE-ONE' line2='SL5-LINE-TWO' line3='SL5-LINE-THREE'
  local big_payload

  big_payload="SL5-BIG-$(printf '%4992s' '' | tr ' ' 'x')"
  if [ "${#big_payload}" -le 4096 ]; then
    setup_error "SL5: internal oversize line length ${#big_payload}, expected > 4096"
  fi

  : > "$input"
  printf '%s\n' "$line1" "$line2" "$line3" >> "$input"
  printf '%s\n' "$big_payload" >> "$input"

  # Expected responses derived from the fixture's own input lines.
  : > "$expected"
  printf 'repl: %s\n' "$line1" "$line2" "$line3" >> "$expected"
  printf 'repl: line too long\n' >> "$expected"

  cat "$input" | bounded "$SELF" SL5 >"$out" 2>"$err" || rc=$?
  check_subject_status SL5 "$rc" "$out" "$err"

  local rec lines echoed capped_responses exit_reason eof
  rec="$(extract_record "$out" SL5 "SL5")"
  check_record_shape "$rec" SL5 "SL5 record" lines echoed cappedResponses exitReason eof
  bound_field lines lines "$rec" "SL5 record"
  bound_field echoed echoed "$rec" "SL5 record"
  bound_field capped_responses cappedResponses "$rec" "SL5 record"
  bound_field exit_reason exitReason "$rec" "SL5 record"
  bound_field eof eof "$rec" "SL5 record"
  require_decimal "$lines" "SL5 lines" "$rec"
  require_decimal "$echoed" "SL5 echoed" "$rec"
  require_decimal "$capped_responses" "SL5 cappedResponses" "$rec"

  if [ "$lines" != 4 ]; then
    then_failed "SL5: lines=[$lines], expected 4 (three found lines and one capped line) (record: [$rec])"
  fi
  if [ "$echoed" != 3 ]; then
    then_failed "SL5: echoed=[$echoed], expected 3 (record: [$rec])"
  fi
  if [ "$capped_responses" != 1 ]; then
    then_failed "SL5: cappedResponses=[$capped_responses], expected 1 (record: [$rec])"
  fi
  if [ "$exit_reason" != capped ]; then
    then_failed "SL5: exitReason=[$exit_reason], expected capped (the over-cap line ends the loop) (record: [$rec])"
  fi
  if [ "$eof" != no ]; then
    then_failed "SL5: eof=[$eof], expected no (the loop ended on capped before EOF) (record: [$rec])"
  fi

  # Remove the single record line; the remaining captured stdout must be the responses byte-for-byte.
  grep -v -x -F "$rec" "$out" > "$clean" || true
  if ! cmp -s "$expected" "$clean"; then
    then_failed "SL5: captured stdout (excluding the record line) is not byte-equal to the expected responses derived from the fixture input" \
      "expected: [$(cat "$expected")]" "observed: [$(cat "$clean" 2>/dev/null || true)]"
  fi

  note "SL5|ok|lines=$lines|echoed=$echoed|cappedResponses=$capped_responses|exitReason=$exit_reason|eof=$eof|responses=byte-equal"
}

case "$scenario" in
SL1) sl1 ;;
SL2) sl2 ;;
SL3) sl3 ;;
SL4) sl4 ;;
SL5) sl5 ;;
esac

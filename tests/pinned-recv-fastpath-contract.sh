#!/usr/bin/env bash
#
# Behavior/measurement contract for the cross-thread FastRecvState allocation trim,
# see tests/pinned-recv-fastpath-contract.md.
#
# Build the head tree's controls target once (like the sibling contract fixtures):
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP1
#   nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP2
#   nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP3
#
# FP1 measures the closed-connection no-controls recvWithPinned fallback arm at N=0 and N=1 on
# both the isolated base archive of ef137cc and the current head tree, in fresh Valgrind callgrind
# processes, parses normalized symbol call totals, and applies the strict record assertions.
# FP2/FP3 measure the same closed-connection N=0/N=1 arm on the current tree, then run the
# public-API-only behavior caller with the measured allocation deltas and assert the single
# validated record line.
#
# Base archive for head FP1: when LEANIN_PINNED_RECV_FASTPATH_BASE_REPO names an isolated base
# checkout it is used directly; otherwise, in a git checkout that contains ef137cc, `git archive`
# extracts it into external mktemp scratch. An isolated base archive (no .git) serves as both
# sides, so its own Then fails on the allocation fields.
#
# Exit: 0 when the scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup
# error (usage, missing repository file/built tree, build/compile/link failure, peer/route/caller
# failure, watchdog timeout, missing/repeated/extra/reordered/malformed record/field, malformed or
# missing callgrind output, unresolved callgrind function id, or record-loader self-test failure).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly base_commit="ef137ccf2d1094b676d24a6b7203f97bfd24a287"
readonly scenario="${1:-}"
readonly build_watchdog="${LEANIN_PINNED_RECV_FASTPATH_BUILD_WATCHDOG:-1800}"
readonly measure_watchdog="${LEANIN_PINNED_RECV_FASTPATH_MEASURE_WATCHDOG:-600}"
readonly run_watchdog="${LEANIN_PINNED_RECV_FASTPATH_WATCHDOG:-300}"

case "$scenario" in
  FP1 | FP2 | FP3) ;;
  *)
    printf 'setup error: usage: %s FP1|FP2|FP3\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-recv-fastpath-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-recv-fastpath-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_hex() {
  case "$1" in
    *[!0-9a-f]*) return 1 ;;
  esac
  [ "$(( ${#1} % 2 ))" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Strict record schemas (exact field order and value classes).
# ---------------------------------------------------------------------------
readonly -a FP1_KEYS=(
  baseAtomicNew0 baseAtomicNew1 headAtomicNew0 headAtomicNew1
  baseAtomicNewDelta headAtomicNewDelta
  baseRefNew0 baseRefNew1 headRefNew0 headRefNew1
  baseRefNewDelta headRefNewDelta
  baseCellDelta headCellDelta
  baseBasemutexLockDelta headBasemutexLockDelta
  baseLeafWatchDelta headLeafWatchDelta
  baseLeafUnwatchDelta headLeafUnwatchDelta
  baseCancelWatchDelta headCancelWatchDelta
  baseMutexNewDelta headMutexNewDelta
  fallbackCount
  headAllocReduced lockResidualClosedTwelve lockResidualUnchanged
  leafObserverRetained cancelWatchAbsent noFreshMutex
  done
)
readonly -a FP1_KINDS=(
  nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat
  nat
  bit bit bit bit bit bit done
)

readonly -a FP2_KEYS=(
  ownerTid
  dataClass dataHex dataLen dataSize dataCount dataTid
  lateHex lateLen lateCount lateTid
  splitFirstHex splitFirstLen splitRestHex splitRestLen splitFirstCount splitRestCount
  cancelClass cancelErrKind cancelCount cancelAfterLate cancelTid
  readyCancelClass readyCancelErrKind readyCancelCount
  readyCancelPreservedHex readyCancelPreservedLen
  closeClass closeErrKind closeCount closeAfterLate closeTid
  firstWinClass firstWinHex firstWinLen firstWinCount firstWinAfterClose
  withqClass withqHex withqLen withqCount withqTid
  allocAtomicNewDelta allocRefNewDelta allocCellDelta allocReduced
  done
)
readonly -a FP2_KINDS=(
  nat
  dataClass hex nat nat nat nat
  hex nat nat nat
  hex nat hex nat nat nat
  shapeClass errKind nat nat nat
  shapeClass errKind nat hex nat
  shapeClass errKind nat nat nat
  shapeClass hex nat nat nat
  shapeClass hex nat nat nat
  nat nat nat bit
  done
)

readonly -a FP3_KEYS=(
  ownerTid
  bareCancelTokenSet bareCancelResumeBeforeData
  bareCancelClass bareCancelDataHex bareCancelDataLen bareCancelCount bareCancelTid
  taskCancelClass taskCancelErrKind taskCancelCount taskCancelAfterLate taskCancelTid
  leafWatchDelta leafUnwatchDelta cancelWatchDelta closedBasemutexLockDelta
  allocAtomicNewDelta allocRefNewDelta allocCellDelta allocReduced
  done
)
readonly -a FP3_KINDS=(
  nat
  bit nat
  shapeClass hex nat nat nat
  shapeClass errKind nat nat nat
  nat nat nat nat
  nat nat nat bit
  done
)

declare -A REC_VAL=()
RECORD_LINE=""

load_record_file() {
  local file="$1" case_id="$2"
  local -a lines=() tokens=() keys=() kinds=()
  local line i key tok val kind
  [ -f "$file" ] || setup_error "stdout capture is absent: $file"
  mapfile -t lines <"$file" || setup_error "cannot read stdout capture: $file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one stdout line, found ${#lines[@]}" \
      "$(head -n 3 "$file" 2>/dev/null)"
  line="${lines[0]}"
  [ -n "$line" ] || setup_error "record line is empty"
  case "$line" in
    '|'* | *'|' | *'||'*) setup_error "record has an empty member" "record=[$line]" ;;
  esac
  IFS='|' read -r -a tokens <<<"$line"
  case "$case_id" in
    FP1) keys=("${FP1_KEYS[@]}"); kinds=("${FP1_KINDS[@]}") ;;
    FP2) keys=("${FP2_KEYS[@]}"); kinds=("${FP2_KINDS[@]}") ;;
    FP3) keys=("${FP3_KEYS[@]}"); kinds=("${FP3_KINDS[@]}") ;;
    *) setup_error "unknown record case id: $case_id" ;;
  esac
  [ "${#tokens[@]}" -eq "$((2 + ${#keys[@]}))" ] ||
    setup_error "record has ${#tokens[@]} members, expected $((2 + ${#keys[@]}))" \
      "record=[$line]"
  [ "${tokens[0]:-}" = "record:pinnedRecvFastpath" ] ||
    setup_error "record does not begin with record:pinnedRecvFastpath" "record=[$line]"
  [ "${tokens[1]:-}" = "case=$case_id" ] ||
    setup_error "record does not carry case=$case_id" "record=[$line]"
  REC_VAL=()
  for i in "${!keys[@]}"; do
    key="${keys[$i]}"
    kind="${kinds[$i]}"
    tok="${tokens[$((i + 2))]:-}"
    case "$tok" in
      "$key="*) val="${tok#"$key="}" ;;
      *) setup_error "record member $((i + 2)) is not a $key field" "record=[$line]" ;;
    esac
    case "$kind" in
      nat)
        is_nat "$val" || setup_error "record field '$key' is not decimal: [$val]" \
          "record=[$line]"
        ;;
      bit)
        case "$val" in
          0 | 1) ;;
          *) setup_error "record field '$key' is '$val', not 0 or 1" "record=[$line]" ;;
        esac
        ;;
      dataClass)
        case "$val" in
          data | eof | error) ;;
          *) setup_error "record field '$key' is '$val', not a dataClass" "record=[$line]" ;;
        esac
        ;;
      shapeClass)
        case "$val" in
          data | eof | none | error) ;;
          *) setup_error "record field '$key' is '$val', not a shapeClass" "record=[$line]" ;;
        esac
        ;;
      errKind)
        case "$val" in
          none | io | closed | cancelled | deadline | busy | connect | dns) ;;
          *) setup_error "record field '$key' is '$val', not an errKind" "record=[$line]" ;;
        esac
        ;;
      hex)
        is_hex "$val" || setup_error "record field '$key' is not even lowercase hex: [$val]" \
          "record=[$line]"
        ;;
      done)
        [ "$key" = "done" ] && [ "$val" = "1" ] ||
          setup_error "record does not end with done=1" "record=[$line]"
        ;;
      *) setup_error "unknown record kind '$kind'" ;;
    esac
    REC_VAL["$key"]="$val"
  done
  RECORD_LINE="$line"
}

rec_get() {
  local key="$1"
  [ -n "${REC_VAL[$key]+x}" ] || setup_error "record field '$key' is absent"
  printf '%s' "${REC_VAL[$key]}"
}

assert_field_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(rec_get "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)"
}

assert_num_field_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(rec_get "$key")"
  [ "$got" -eq "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)"
}

assert_num_field_gt() {
  local key="$1" bound="$2" what="$3" got
  got="$(rec_get "$key")"
  [ "$got" -gt "$bound" ] ||
    assertion_failed "$what (field $key=$got, want > $bound)"
}

assert_num_field_ge() {
  local key="$1" bound="$2" what="$3" got
  got="$(rec_get "$key")"
  [ "$got" -ge "$bound" ] ||
    assertion_failed "$what (field $key=$got, want >= $bound)"
}

assert_num_field_relation() {
  local key="$1" rhs_key="$2" offset="$3" what="$4" a b
  a="$(rec_get "$key")"
  b="$(rec_get "$rhs_key")"
  [ "$a" -eq "$((b + offset))" ] ||
    assertion_failed "$what (field $key=$a, $rhs_key=$b, want $key == $rhs_key + ($offset))"
}

assert_num_field_sum() {
  local key="$1" a_key="$2" b_key="$3" what="$4" a b c
  a="$(rec_get "$key")"
  b="$(rec_get "$a_key")"
  c="$(rec_get "$b_key")"
  [ "$a" -eq "$((b + c))" ] ||
    assertion_failed "$what (field $key=$a, want $a_key+$b_key=$((b + c)))"
}

assert_field_same() {
  local key="$1" other="$2" what="$3" a b
  a="$(rec_get "$key")"
  b="$(rec_get "$other")"
  [ "$a" = "$b" ] ||
    assertion_failed "$what (field $key=$a, $other=$b, want equal)"
}

load_record_file_selftest_case() {
  local file="$1" case_id="$2" desc="$3" expect="$4" rc
  ( load_record_file "$file" "$case_id" ) >/dev/null 2>&1
  rc=$?
  if [ "$expect" = reject ]; then
    [ "$rc" -eq 2 ] ||
      setup_error "record-loader self-test: $desc was not rejected with exit 2 (got $rc)"
  else
    [ "$rc" -eq 0 ] ||
      setup_error "record-loader self-test: $desc was rejected with exit $rc"
  fi
}

build_valid_record() {
  local case_id="$1" rec key kind val i
  local -a keys=() kinds=()
  case "$case_id" in
    FP1) keys=("${FP1_KEYS[@]}"); kinds=("${FP1_KINDS[@]}") ;;
    FP2) keys=("${FP2_KEYS[@]}"); kinds=("${FP2_KINDS[@]}") ;;
    FP3) keys=("${FP3_KEYS[@]}"); kinds=("${FP3_KINDS[@]}") ;;
  esac
  rec="record:pinnedRecvFastpath|case=$case_id"
  for i in "${!keys[@]}"; do
    key="${keys[$i]}"
    kind="${kinds[$i]}"
    case "$kind" in
      nat | bit | done) val="1" ;;
      dataClass | shapeClass) val="data" ;;
      errKind) val="none" ;;
      hex) val="00" ;;
      *) setup_error "record-loader self-test: unknown kind '$kind'" ;;
    esac
    rec="$rec|$key=$val"
  done
  printf '%s\n' "$rec"
}

record_loader_selftest() {
  local dir="$tmp/selftest" valid rc
  mkdir -p "$dir" || setup_error "cannot create the record-loader self-test directory"

  for case_id in FP1 FP2 FP3; do
    valid="$(build_valid_record "$case_id")"
    printf '%s\n' "$valid" >"$dir/valid_$case_id"
    load_record_file_selftest_case "$dir/valid_$case_id" "$case_id" "a well-formed $case_id record" accept
  done

  valid="$(build_valid_record FP1)"
  load_record_file_selftest_case "$dir/absent" FP1 "a missing record file" reject
  : >"$dir/empty"
  load_record_file_selftest_case "$dir/empty" FP1 "an empty record file" reject
  printf '%s\n%s\n' "$valid" "$valid" >"$dir/repeated_record"
  load_record_file_selftest_case "$dir/repeated_record" FP1 "a repeated record line" reject
  printf '%s\nextra\n' "$valid" >"$dir/extra_line"
  load_record_file_selftest_case "$dir/extra_line" FP1 "an extra stdout line" reject
  printf '%s\n' "${valid/record:pinnedRecvFastpath/record:pinnedRecvFastpathX}" >"$dir/wrong_prefix"
  load_record_file_selftest_case "$dir/wrong_prefix" FP1 "a wrong record prefix" reject
  printf '%s\n' "${valid/case=FP1/case=FP2}" >"$dir/wrong_case"
  load_record_file_selftest_case "$dir/wrong_case" FP1 "a wrong case id" reject
  printf '%s\n' "${valid/|baseAtomicNew0=1/}" >"$dir/missing_key"
  load_record_file_selftest_case "$dir/missing_key" FP1 "a missing key" reject
  printf '%s\n' "${valid/|baseAtomicNew0=1/|baseAtomicNew0=1|baseAtomicNew0=1}" \
    >"$dir/repeated_key"
  load_record_file_selftest_case "$dir/repeated_key" FP1 "a repeated key" reject
  printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/extra_key"
  load_record_file_selftest_case "$dir/extra_key" FP1 "an extra key" reject
  printf '%s\n' "${valid/|baseAtomicNew0=1|baseAtomicNew1=1/|baseAtomicNew1=1|baseAtomicNew0=1}" \
    >"$dir/out_of_order"
  load_record_file_selftest_case "$dir/out_of_order" FP1 "keys out of order" reject
  printf '%s\n' "${valid/|baseAtomicNew0=1/|baseAtomicNew0=1|}" >"$dir/empty_member"
  load_record_file_selftest_case "$dir/empty_member" FP1 "an empty member" reject
  printf '%s\n' "${valid/|baseAtomicNew0=1/|baseAtomicNew0=x}" >"$dir/bad_nat"
  load_record_file_selftest_case "$dir/bad_nat" FP1 "a non-decimal numeric field" reject
  printf '%s\n' "${valid/|baseAtomicNew0=1/|baseAtomicNew0=}" >"$dir/empty_value"
  load_record_file_selftest_case "$dir/empty_value" FP1 "an empty field value" reject
  printf '%s\n' "${valid/|headAllocReduced=1/|headAllocReduced=2}" >"$dir/bad_bit"
  load_record_file_selftest_case "$dir/bad_bit" FP1 "a non-bit value 2" reject
  printf '%s\n' "${valid/|done=1/|done=0}" >"$dir/wrong_done"
  load_record_file_selftest_case "$dir/wrong_done" FP1 "done=0" reject
  printf '%s\n' "${valid/|done=1/}" >"$dir/missing_done"
  load_record_file_selftest_case "$dir/missing_done" FP1 "a missing done member" reject

  valid="$(build_valid_record FP2)"
  printf '%s\n' "${valid/|dataClass=data/|dataClass=none}" >"$dir/bad_dataClass"
  load_record_file_selftest_case "$dir/bad_dataClass" FP2 "a dataClass=none value" reject
  printf '%s\n' "${valid/|cancelClass=data/|cancelClass=bogus}" >"$dir/bad_shapeClass"
  load_record_file_selftest_case "$dir/bad_shapeClass" FP2 "an out-of-domain shapeClass" reject
  printf '%s\n' "${valid/|cancelErrKind=none/|cancelErrKind=bogus}" >"$dir/bad_errKind"
  load_record_file_selftest_case "$dir/bad_errKind" FP2 "an out-of-domain errKind" reject
  printf '%s\n' "${valid/|dataHex=00/|dataHex=zz}" >"$dir/bad_hex_chars"
  load_record_file_selftest_case "$dir/bad_hex_chars" FP2 "non-hex characters" reject
  printf '%s\n' "${valid/|dataHex=00/|dataHex=0}" >"$dir/bad_hex_odd"
  load_record_file_selftest_case "$dir/bad_hex_odd" FP2 "odd-length hex" reject
  printf '%s\n' "${valid/|allocReduced=1/|allocReduced=3}" >"$dir/bad_fp2_bit"
  load_record_file_selftest_case "$dir/bad_fp2_bit" FP2 "an out-of-domain FP2 bit" reject
  printf '%s\n' "${valid/|allocCellDelta=1/|allocCellDelta=abc}" >"$dir/bad_fp2_nat"
  load_record_file_selftest_case "$dir/bad_fp2_nat" FP2 "a non-decimal FP2 counter" reject
  printf '%s\n' "${valid/|ownerTid=1/}" >"$dir/fp2_missing"
  load_record_file_selftest_case "$dir/fp2_missing" FP2 "a missing FP2 key" reject
  printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/fp2_extra"
  load_record_file_selftest_case "$dir/fp2_extra" FP2 "an extra FP2 key" reject
  printf '%s\n' "${valid/|ownerTid=1|dataClass=data/|dataClass=data|ownerTid=1}" \
    >"$dir/fp2_reordered"
  load_record_file_selftest_case "$dir/fp2_reordered" FP2 "reordered FP2 keys" reject

  valid="$(build_valid_record FP3)"
  printf '%s\n' "${valid/|bareCancelClass=data/|bareCancelClass=bogus}" >"$dir/bad_fp3_class"
  load_record_file_selftest_case "$dir/bad_fp3_class" FP3 "an out-of-domain FP3 class" reject
  printf '%s\n' "${valid/|taskCancelErrKind=none/|taskCancelErrKind=bogus}" >"$dir/bad_fp3_err"
  load_record_file_selftest_case "$dir/bad_fp3_err" FP3 "an out-of-domain FP3 errKind" reject
  printf '%s\n' "${valid/|bareCancelDataHex=00/|bareCancelDataHex=0x}" >"$dir/bad_fp3_hex"
  load_record_file_selftest_case "$dir/bad_fp3_hex" FP3 "a non-hex FP3 value" reject
  printf '%s\n' "${valid/|ownerTid=1/|ownerTid=1|ownerTid=1}" >"$dir/fp3_repeated"
  load_record_file_selftest_case "$dir/fp3_repeated" FP3 "a repeated FP3 key" reject
  printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/fp3_extra"
  load_record_file_selftest_case "$dir/fp3_extra" FP3 "an extra FP3 key" reject
  printf '%s\n' "${valid/|ownerTid=1|bareCancelTokenSet=1/|bareCancelTokenSet=1|ownerTid=1}" \
    >"$dir/fp3_reordered"
  load_record_file_selftest_case "$dir/fp3_reordered" FP3 "reordered FP3 keys" reject
  ( assert_num_field_eq ownerTid 0 "selftest wrong count" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "record-loader self-test: a wrong declaration did not fail with exit 1 (got $rc)"
}

# ---------------------------------------------------------------------------
# Closed-connection N=0/N=1 measurement record and callgrind parser.
# ---------------------------------------------------------------------------
MEASURE_N=0
MEASURE_FALLBACKS=0

measure_load_record() {
  local file="$1" expect_n="$2"
  local -a lines=() tokens=()
  local line n fb er
  [ -f "$file" ] || setup_error "measurement record capture is absent: $file"
  mapfile -t lines <"$file" || setup_error "cannot read measurement capture: $file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "measurement expected exactly one stdout line, found ${#lines[@]}" \
      "$(head -n 5 "$file" 2>/dev/null)"
  line="${lines[0]}"
  case "$line" in
    '|'* | *'|' | *'||'*) setup_error "measurement record has an empty member" "record=[$line]" ;;
  esac
  IFS='|' read -r -a tokens <<<"$line"
  [ "${#tokens[@]}" -eq 5 ] ||
    setup_error "measurement record has ${#tokens[@]} members, expected 5" "record=[$line]"
  [ "${tokens[0]}" = "pinnedRecvFastpathMeasure" ] ||
    setup_error "measurement record does not begin with pinnedRecvFastpathMeasure" "record=[$line]"
  case "${tokens[1]}" in n=*) n="${tokens[1]#n=}" ;; *) setup_error "measurement member 1 is not n=<N>" "record=[$line]" ;; esac
  case "${tokens[2]}" in fallbacks=*) fb="${tokens[2]#fallbacks=}" ;; *) setup_error "measurement member 2 is not fallbacks=<N>" "record=[$line]" ;; esac
  case "${tokens[3]}" in errors=*) er="${tokens[3]#errors=}" ;; *) setup_error "measurement member 3 is not errors=<N>" "record=[$line]" ;; esac
  [ "${tokens[4]}" = "done=1" ] ||
    setup_error "measurement record does not end with done=1" "record=[$line]"
  is_nat "$n" || setup_error "measurement n is not decimal: [$n]"
  is_nat "$fb" || setup_error "measurement fallbacks is not decimal: [$fb]"
  is_nat "$er" || setup_error "measurement errors is not decimal: [$er]"
  [ "$n" -eq "$expect_n" ] ||
    setup_error "measurement n=$n does not match requested $expect_n" "record=[$line]"
  [ "$fb" -eq "$n" ] ||
    setup_error "measurement fallbacks=$fb does not match n=$n" "record=[$line]"
  [ "$er" -eq "$n" ] ||
    setup_error "measurement errors=$er does not match n=$n" "record=[$line]"
  MEASURE_N="$n"
  MEASURE_FALLBACKS="$fb"
}

measure_loader_selftest() {
  local dir="$tmp/selftest" rc
  mkdir -p "$dir" || setup_error "cannot create the measurement-loader self-test directory"
  printf 'pinnedRecvFastpathMeasure|n=1|fallbacks=1|errors=1|done=1\n' >"$dir/m_valid"
  ( measure_load_record "$dir/m_valid" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "measurement-loader self-test: a well-formed record was rejected with exit $rc"
  printf 'pinnedRecvFastpathMeasure|n=1|fallbacks=1|errors=1\n' >"$dir/m_missing_done"
  ( measure_load_record "$dir/m_missing_done" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement-loader self-test: a missing done was not rejected with exit 2 (got $rc)"
  printf 'pinnedRecvFastpathMeasure|n=1|fallbacks=1|errors=1|done=1|extra=1\n' >"$dir/m_extra"
  ( measure_load_record "$dir/m_extra" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement-loader self-test: an extra member was not rejected with exit 2 (got $rc)"
  printf 'pinnedRecvFastpathMeasure|n=x|fallbacks=1|errors=1|done=1\n' >"$dir/m_bad_nat"
  ( measure_load_record "$dir/m_bad_nat" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement-loader self-test: a non-decimal n was not rejected with exit 2 (got $rc)"
}

readonly -a CG_SYMBOLS=(
  np_atomic_u64_new
  lean_st_mk_ref
  lean_io_basemutex_lock
  l_Std_Mutex_new___redArg
  lean_io_basemutex_new
  lp_leanin_LeanIn_Runtime_Leaf_watchCancel
  lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel
  lp_leanin_LeanIn_Task_Cancel_watch
)

cg_build_queries() {
  local qfile="$1" sym
  : >"$qfile" || setup_error "cannot create the callgrind query file: $qfile"
  for sym in "${CG_SYMBOLS[@]}"; do
    printf 'total\t%s\n' "$sym" >>"$qfile"
  done
}

cg_parse_file() {
  local cg="$1" qfile="$2" out="$3" rc
  [ -f "$cg" ] || setup_error "callgrind output is absent: $cg"
  [ -s "$cg" ] || setup_error "callgrind output is empty: $cg"
  awk '
    function norm(name) {
      sub(/'"'"'[0-9]+$/, "", name)
      return name
    }
    function parse_name(rest, id, rparen, tail) {
      if (rest ~ /^\(/) {
        rparen = index(rest, ")")
        if (rparen == 0) { bad = 1; return "" }
        id = substr(rest, 2, rparen - 2)
        if (id !~ /^[0-9]+$/) { bad = 1; return "" }
        tail = substr(rest, rparen + 1)
        sub(/^[ \t]+/, "", tail)
        if (tail != "") {
          tail = norm(tail)
          name_by_id[id] = tail
          return tail
        }
        if (!(id in name_by_id)) { bad = 1; return "" }
        return norm(name_by_id[id])
      }
      return norm(rest)
    }
    FNR == NR {
      if ($0 == "") next
      nq++
      split($0, q, "\t")
      qk[nq] = q[1]; qa[nq] = q[2]
      next
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^version:/) saw_version = 1
      else if (line ~ /^events:/) saw_events = 1
      else if (line ~ /^fn=/) {
        name = parse_name(substr(line, 4))
        if (bad) {
          if (!bad_reported) print "malformed callgrind fn line: " line > "/dev/stderr"
          bad_reported = 1
          next
        }
        cur_fn = name; saw_fn = 1
      } else if (line ~ /^cfn=/) {
        name = parse_name(substr(line, 5))
        if (bad) {
          if (!bad_reported) print "malformed callgrind cfn line: " line > "/dev/stderr"
          bad_reported = 1
          next
        }
        cur_cfn = name
      } else if (line ~ /^calls=/) {
        val = substr(line, 7)
        sub(/^[ \t]+/, "", val)
        sub(/[ \t].*$/, "", val)
        if (val !~ /^[0-9]+$/ || cur_fn == "" || cur_cfn == "") {
          if (!bad_reported) print "malformed callgrind calls line: " line > "/dev/stderr"
          bad = 1
          bad_reported = 1
          next
        }
        total[cur_cfn] += val
      }
    }
    END {
      if (bad) exit 2
      if (!saw_version || !saw_events || !saw_fn) {
        print "malformed callgrind file: missing version/events/fn header" > "/dev/stderr"
        exit 2
      }
      for (i = 1; i <= nq; i++) {
        if (qk[i] == "total") {
          printf "total\t%s\t%.0f\n", qa[i], (qa[i] in total ? total[qa[i]] : 0)
        }
      }
    }
  ' "$qfile" "$cg" >"$out" 2>"$out.err"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "malformed callgrind output: $cg" "$(cat "$out.err" 2>/dev/null)"
  fi
  [ -s "$out" ] || setup_error "callgrind parser produced no query output for: $cg"
}

cg_get() {
  local out="$1" sym="$2" val rc
  val="$(awk -F '\t' -v s="$sym" '$1 == "total" && $2 == s { print $NF; found = 1; exit }
    END { if (!found) exit 2 }' "$out")"
  rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$val" ]; then
    setup_error "callgrind query result missing in $out: total $sym"
  fi
  CG_VALUE="$val"
}

cg_mutex_new_total() {
  local out="$1" a b
  cg_get "$out" l_Std_Mutex_new___redArg; a="$CG_VALUE"
  cg_get "$out" lean_io_basemutex_new; b="$CG_VALUE"
  CG_VALUE=$((a + b))
}

cg_parser_selftest() {
  local dir="$tmp/cgselftest" q="$tmp/cgselftest/queries" rc
  mkdir -p "$dir" || setup_error "cannot create the callgrind parser self-test directory"
  cat >"$q" <<'CGQ_EOF'
total	main
total	callee
total	clonecallee
total	absent_symbol
CGQ_EOF
  cat >"$dir/valid.cg" <<'CGV_EOF'
version: 1
creator: selftest
positions: instr
events: Ir
summary: 10
fl=(1) test.c
fn=(1) main
1 1
cfn=(2) callee
calls=3 5
5 2
fn=(2) callee
2 1
cfn=(3) clonecallee'12
calls=2 3
3 1
CGV_EOF
  cg_parse_file "$dir/valid.cg" "$q" "$dir/valid.out"
  cg_get "$dir/valid.out" callee
  [ "$CG_VALUE" = "3" ] || setup_error "callgrind parser self-test: callee calls are $CG_VALUE, want 3"
  cg_get "$dir/valid.out" clonecallee
  [ "$CG_VALUE" = "2" ] ||
    setup_error "callgrind parser self-test: clone-suffixed callee calls are $CG_VALUE, want 2"
  cg_get "$dir/valid.out" absent_symbol
  [ "$CG_VALUE" = "0" ] ||
    setup_error "callgrind parser self-test: absent symbol parsed as $CG_VALUE, want 0"

  : >"$dir/empty.cg"
  printf 'fn=main\n' >"$dir/no_header.cg"
  sed 's/calls=3/calls=abc/' "$dir/valid.cg" >"$dir/bad_calls.cg"
  sed 's/^cfn=(2) callee$/cfn=(9)/' "$dir/valid.cg" >"$dir/unresolved_id.cg"
  local bad
  for bad in empty no_header bad_calls unresolved_id; do
    ( cg_parse_file "$dir/$bad.cg" "$q" "$dir/$bad.out" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "callgrind parser self-test: malformed $bad.cg was not rejected with exit 2 (got $rc)"
  done
}

# ---------------------------------------------------------------------------
# Tree preparation (head or isolated base archive) and fresh callgrind runs.
# ---------------------------------------------------------------------------
declare -A CG_OUT=() MEASURE_FALLBACKS_BY_TAG=()

prepare_tree() {
  local tree="$1" tag="$2"
  local rsp="$tree/.lake/build/bin/controls.rsp"
  local link="$tmp/${tag}-link.rsp"
  local loader_so="$tmp/${tag}-loader.so"
  local atomic_obj="$tree/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$tree/.lake/build/lib/libnetuv.a"
  local obj name
  [ -f "$tree/lakefile.lean" ] || setup_error "$tag tree lacks lakefile.lean: $tree"
  [ -f "$tree/LeanIn/Runtime/Net.lean" ] || setup_error "$tag tree lacks LeanIn/Runtime/Net.lean"
  if grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' "$tree/lake-manifest.json" 2>/dev/null; then
    [ -d "$tree/.lake" ] || setup_error "$tag tree lacks .lake; run 'nix develop -c lake build controls' there"
  else
    [ -d "$tree/.lake/packages" ] || [ -d "$tree/leanin-core" ] ||
      setup_error "$tag tree lacks its resolved local dependency checkout: $tree"
  fi
  ( cd "$tree" && bounded_build lake build controls ) >"$tmp/${tag}-build.log" 2>&1 ||
    setup_error "the $tag controls executable did not build" "$(tail -n 25 "$tmp/${tag}-build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing $tag link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] || setup_error "missing $tag interpreter object: $atomic_obj"
  [ -f "$netuv_lib" ] || setup_error "missing $tag socket shim archive: $netuv_lib"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/${tag}-loader.log" 2>&1 ||
    setup_error "the $tag fixture interpreter library did not build" \
      "$(tail -n 20 "$tmp/${tag}-loader.log")"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the $tag link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$tree/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $tag $name object is absent from the link response and build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  [ -f "$tree/tests/pinned-owner-lane/OWN1-peer.c" ] ||
    setup_error "$tag tree lacks the loopback peer fixture tests/pinned-owner-lane/OWN1-peer.c"
  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/${tag}-peer.o" \
    "$tree/tests/pinned-owner-lane/OWN1-peer.c" >"$tmp/${tag}-peer.log" 2>&1 ||
    setup_error "the $tag loopback peer fixture did not compile" \
      "$(tail -n 30 "$tmp/${tag}-peer.log")"
  ( cd "$tree" && bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c \
      "$tmp/${tag}-caller.c" ) <"$repo_root/tests/pinned-recv-fastpath-contract.lean" \
    >"$tmp/${tag}-lean.log" 2>&1 ||
    setup_error "the $tag caller did not compile" "$(tail -n 60 "$tmp/${tag}-lean.log")"
  [ -s "$tmp/${tag}-caller.c" ] || setup_error "the $tag caller produced no C output"
  ( cd "$tree" && bounded_build lake env leanc -o "$tmp/${tag}-caller" \
      "$tmp/${tag}-caller.c" "$tmp/${tag}-peer.o" "@$link" ) \
    >"$tmp/${tag}-link.log" 2>&1 ||
    setup_error "the $tag caller did not link" "$(tail -n 40 "$tmp/${tag}-link.log")"
  [ -x "$tmp/${tag}-caller" ] || setup_error "the $tag caller executable was not produced"
}

run_callgrind_measure() {
  local binary="$1" tree_tag="$2" n="$3" out_key="$4"
  local cg="$tmp/cg-${tree_tag}-${n}.cg"
  local log="$tmp/cg-${tree_tag}-${n}.log"
  local err="$tmp/cg-${tree_tag}-${n}.err"
  local parsed="$tmp/cg-${tree_tag}-${n}.parsed" rc
  timeout --kill-after=10 "$measure_watchdog" valgrind --tool=callgrind --quiet \
    --callgrind-out-file="$cg" "$binary" measure "$n" >"$log" 2>"$err"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "callgrind measurement $tree_tag N=$n did not finish within ${measure_watchdog}s" \
      "$(tail -n 20 "$log" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "callgrind measurement $tree_tag N=$n exited $rc" \
      "$(tail -n 20 "$log" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  [ -s "$cg" ] || setup_error "callgrind produced no dump for $tree_tag N=$n: $cg"
  measure_load_record "$log" "$n"
  MEASURE_FALLBACKS_BY_TAG[$out_key]="$MEASURE_FALLBACKS"
  cg_parse_file "$cg" "$cg_queries" "$parsed"
  CG_OUT[$out_key]="$parsed"
  if [ -n "$scratch_dir" ]; then
    mkdir -p "$scratch_dir" || setup_error "cannot create scratch retention directory: $scratch_dir"
    cp "$cg" "$log" "$err" "$parsed" "$scratch_dir/" ||
      setup_error "cannot retain scratch files for $tree_tag N=$n"
  fi
}

resolve_base_tree() {
  local env_base="${LEANIN_PINNED_RECV_FASTPATH_BASE_REPO:-}"
  if [ -n "$env_base" ]; then
    [ -f "$env_base/LeanIn/Runtime/Net.lean" ] ||
      setup_error "LEANIN_PINNED_RECV_FASTPATH_BASE_REPO is not a checkout: $env_base"
    base_tree="$(cd "$env_base" && pwd)"
    return 0
  fi
  if [ -e "$repo_root/.git" ] &&
      git -C "$repo_root" cat-file -e "${base_commit}^{commit}" 2>/dev/null; then
    base_tree="$tmp/base-repo"
    mkdir -p "$base_tree" || setup_error "cannot create the base archive directory"
    git -C "$repo_root" archive "$base_commit" | tar -x -C "$base_tree" ||
      setup_error "cannot extract the base archive $base_commit"
    return 0
  fi
  base_tree="$repo_root"
}

# ---------------------------------------------------------------------------
# Scenario FP1
# ---------------------------------------------------------------------------
run_fp1() {
  local head_tree="$repo_root"
  local base_tree
  resolve_base_tree
  prepare_tree "$head_tree" head
  prepare_tree "$base_tree" base
  cg_build_queries "$cg_queries"
  run_callgrind_measure "$tmp/base-caller" base 0 base0
  run_callgrind_measure "$tmp/base-caller" base 1 base1
  run_callgrind_measure "$tmp/head-caller" head 0 head0
  run_callgrind_measure "$tmp/head-caller" head 1 head1

  local b_a0 b_a1 h_a0 h_a1 b_a_d h_a_d
  local b_r0 b_r1 h_r0 h_r1 b_r_d h_r_d
  local b_lock h_lock b_watch h_watch b_unwatch h_unwatch
  local b_cancel h_cancel b_mnew h_mnew
  local b_cell h_cell fb head_alloc_reduced lock_closed_twelve lock_unchanged
  local leaf_retained cancel_absent no_mutex

  cg_get "${CG_OUT[base0]}" np_atomic_u64_new; b_a0="$CG_VALUE"
  cg_get "${CG_OUT[base1]}" np_atomic_u64_new; b_a1="$CG_VALUE"
  cg_get "${CG_OUT[head0]}" np_atomic_u64_new; h_a0="$CG_VALUE"
  cg_get "${CG_OUT[head1]}" np_atomic_u64_new; h_a1="$CG_VALUE"
  b_a_d=$((b_a1 - b_a0)); h_a_d=$((h_a1 - h_a0))

  cg_get "${CG_OUT[base0]}" lean_st_mk_ref; b_r0="$CG_VALUE"
  cg_get "${CG_OUT[base1]}" lean_st_mk_ref; b_r1="$CG_VALUE"
  cg_get "${CG_OUT[head0]}" lean_st_mk_ref; h_r0="$CG_VALUE"
  cg_get "${CG_OUT[head1]}" lean_st_mk_ref; h_r1="$CG_VALUE"
  b_r_d=$((b_r1 - b_r0)); h_r_d=$((h_r1 - h_r0))

  cg_get "${CG_OUT[base0]}" lean_io_basemutex_lock
  local tmp_b0="$CG_VALUE"
  cg_get "${CG_OUT[base1]}" lean_io_basemutex_lock
  local tmp_b1="$CG_VALUE"
  b_lock=$((tmp_b1 - tmp_b0))
  cg_get "${CG_OUT[head0]}" lean_io_basemutex_lock
  local tmp_h0="$CG_VALUE"
  cg_get "${CG_OUT[head1]}" lean_io_basemutex_lock
  local tmp_h1="$CG_VALUE"
  h_lock=$((tmp_h1 - tmp_h0))

  cg_get "${CG_OUT[base0]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel
  tmp_b0="$CG_VALUE"
  cg_get "${CG_OUT[base1]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel
  tmp_b1="$CG_VALUE"
  b_watch=$((tmp_b1 - tmp_b0))
  cg_get "${CG_OUT[head0]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel
  tmp_h0="$CG_VALUE"
  cg_get "${CG_OUT[head1]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel
  tmp_h1="$CG_VALUE"
  h_watch=$((tmp_h1 - tmp_h0))

  cg_get "${CG_OUT[base0]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel
  tmp_b0="$CG_VALUE"
  cg_get "${CG_OUT[base1]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel
  tmp_b1="$CG_VALUE"
  b_unwatch=$((tmp_b1 - tmp_b0))
  cg_get "${CG_OUT[head0]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel
  tmp_h0="$CG_VALUE"
  cg_get "${CG_OUT[head1]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel
  tmp_h1="$CG_VALUE"
  h_unwatch=$((tmp_h1 - tmp_h0))

  cg_get "${CG_OUT[base0]}" lp_leanin_LeanIn_Task_Cancel_watch
  tmp_b0="$CG_VALUE"
  cg_get "${CG_OUT[base1]}" lp_leanin_LeanIn_Task_Cancel_watch
  tmp_b1="$CG_VALUE"
  b_cancel=$((tmp_b1 - tmp_b0))
  cg_get "${CG_OUT[head0]}" lp_leanin_LeanIn_Task_Cancel_watch
  tmp_h0="$CG_VALUE"
  cg_get "${CG_OUT[head1]}" lp_leanin_LeanIn_Task_Cancel_watch
  tmp_h1="$CG_VALUE"
  h_cancel=$((tmp_h1 - tmp_h0))

  cg_mutex_new_total "${CG_OUT[base0]}"; tmp_b0="$CG_VALUE"
  cg_mutex_new_total "${CG_OUT[base1]}"; tmp_b1="$CG_VALUE"
  b_mnew=$((tmp_b1 - tmp_b0))
  cg_mutex_new_total "${CG_OUT[head0]}"; tmp_h0="$CG_VALUE"
  cg_mutex_new_total "${CG_OUT[head1]}"; tmp_h1="$CG_VALUE"
  h_mnew=$((tmp_h1 - tmp_h0))

  b_cell=$((b_a_d + b_r_d)); h_cell=$((h_a_d + h_r_d))
  fb=$((MEASURE_FALLBACKS_BY_TAG[head1] - MEASURE_FALLBACKS_BY_TAG[head0]))
  head_alloc_reduced=0
  [ "$h_cell" -eq "$((b_cell - 2))" ] && head_alloc_reduced=1
  lock_closed_twelve=0
  [ "$h_lock" -eq 12 ] && [ "$b_lock" -eq 12 ] && lock_closed_twelve=1
  lock_unchanged=0
  [ "$h_lock" -eq "$b_lock" ] && lock_unchanged=1
  leaf_retained=0
  [ "$h_watch" -eq 1 ] && [ "$h_unwatch" -eq 1 ] && [ "$b_watch" -eq 1 ] && \
    [ "$b_unwatch" -eq 1 ] && leaf_retained=1
  cancel_absent=0
  [ "$h_cancel" -eq 0 ] && [ "$b_cancel" -eq 0 ] && cancel_absent=1
  no_mutex=0
  [ "$h_mnew" -eq 0 ] && [ "$b_mnew" -eq 0 ] && no_mutex=1

  local rec="record:pinnedRecvFastpath|case=FP1"
  rec="$rec|baseAtomicNew0=$b_a0|baseAtomicNew1=$b_a1"
  rec="$rec|headAtomicNew0=$h_a0|headAtomicNew1=$h_a1"
  rec="$rec|baseAtomicNewDelta=$b_a_d|headAtomicNewDelta=$h_a_d"
  rec="$rec|baseRefNew0=$b_r0|baseRefNew1=$b_r1"
  rec="$rec|headRefNew0=$h_r0|headRefNew1=$h_r1"
  rec="$rec|baseRefNewDelta=$b_r_d|headRefNewDelta=$h_r_d"
  rec="$rec|baseCellDelta=$b_cell|headCellDelta=$h_cell"
  rec="$rec|baseBasemutexLockDelta=$b_lock|headBasemutexLockDelta=$h_lock"
  rec="$rec|baseLeafWatchDelta=$b_watch|headLeafWatchDelta=$h_watch"
  rec="$rec|baseLeafUnwatchDelta=$b_unwatch|headLeafUnwatchDelta=$h_unwatch"
  rec="$rec|baseCancelWatchDelta=$b_cancel|headCancelWatchDelta=$h_cancel"
  rec="$rec|baseMutexNewDelta=$b_mnew|headMutexNewDelta=$h_mnew"
  rec="$rec|fallbackCount=$fb"
  rec="$rec|headAllocReduced=$head_alloc_reduced|lockResidualClosedTwelve=$lock_closed_twelve"
  rec="$rec|lockResidualUnchanged=$lock_unchanged"
  rec="$rec|leafObserverRetained=$leaf_retained|cancelWatchAbsent=$cancel_absent"
  rec="$rec|noFreshMutex=$no_mutex|done=1"
  printf '%s\n' "$rec" >"$tmp/fp1-record"
  load_record_file "$tmp/fp1-record" FP1

  # Known IO.mkRef control and affirmative fields first.
  assert_num_field_ge baseRefNew0 1 "the known IO.mkRef control (lean_st_mk_ref) was not observed in base N=0"
  assert_num_field_ge headRefNew0 1 "the known IO.mkRef control (lean_st_mk_ref) was not observed in head N=0"
  assert_num_field_gt headAtomicNewDelta 0 "head atomic allocation slope is not positive"
  assert_num_field_gt headRefNewDelta 0 "head ref allocation slope is not positive"
  assert_num_field_gt headCellDelta 0 "head cell slope is not positive"
  assert_num_field_eq headBasemutexLockDelta 12 "head closed-arm basemutex lock residual is not twelve"
  assert_num_field_eq baseBasemutexLockDelta 12 "base closed-arm basemutex lock residual is not twelve"
  assert_num_field_eq headLeafWatchDelta 1 "head Leaf.watchCancel observer is not retained once"
  assert_num_field_eq headLeafUnwatchDelta 1 "head Leaf.unwatchCancel observer is not retained once"
  assert_num_field_eq baseLeafWatchDelta 1 "base Leaf.watchCancel observer is not retained once"
  assert_num_field_eq baseLeafUnwatchDelta 1 "base Leaf.unwatchCancel observer is not retained once"
  assert_num_field_eq fallbackCount 1 "the N=0 to N=1 fallback count delta is not one"

  # Exact pinned values and base relations; the base observation fails first here.
  assert_num_field_eq headAtomicNewDelta 2 "head cross-thread packed atomic count is not two"
  assert_num_field_eq headRefNewDelta 1 "head IO.mkRef cleanup allocation count is not one"
  assert_num_field_eq headCellDelta 3 "head total cell allocation count is not three"
  assert_num_field_relation headAtomicNewDelta baseAtomicNewDelta -1 \
    "head atomic delta is not one below base"
  assert_num_field_relation headRefNewDelta baseRefNewDelta -1 \
    "head ref delta is not one below base"
  assert_num_field_relation headCellDelta baseCellDelta -2 \
    "head cell delta is not two below base"
  assert_num_field_sum headCellDelta headAtomicNewDelta headRefNewDelta \
    "head cell delta is not atomic plus ref delta"
  assert_num_field_sum baseCellDelta baseAtomicNewDelta baseRefNewDelta \
    "base cell delta is not atomic plus ref delta"
  assert_num_field_relation headBasemutexLockDelta baseBasemutexLockDelta 0 \
    "head closed-arm basemutex lock residual differs from base"

  # Absence fields after affirmative controls and exact allocation values.
  assert_num_field_eq headCancelWatchDelta 0 "head Task.Cancel.watch slope is not zero"
  assert_num_field_eq baseCancelWatchDelta 0 "base Task.Cancel.watch slope is not zero"
  assert_num_field_eq headMutexNewDelta 0 "head fresh mutex/condvar slope is not zero"
  assert_num_field_eq baseMutexNewDelta 0 "base fresh mutex/condvar slope is not zero"
  assert_num_field_eq headAllocReduced 1 "headAllocReduced is not one"
  assert_num_field_eq lockResidualClosedTwelve 1 "lockResidualClosedTwelve is not one"
  assert_num_field_eq lockResidualUnchanged 1 "lockResidualUnchanged is not one"
  assert_num_field_eq leafObserverRetained 1 "leafObserverRetained is not one"
  assert_num_field_eq cancelWatchAbsent 1 "cancelWatchAbsent is not one"
  assert_num_field_eq noFreshMutex 1 "noFreshMutex is not one"

  printf '%s\n' "$RECORD_LINE"
  exit 0
}

# ---------------------------------------------------------------------------
# Shared allocation arm for FP2/FP3.
# ---------------------------------------------------------------------------
measure_alloc_deltas() {
  cg_build_queries "$cg_queries"
  run_callgrind_measure "$tmp/head-caller" head0measure 0 alloc0
  run_callgrind_measure "$tmp/head-caller" head1measure 1 alloc1
  local a0 a1 r0 r1 aa rr cc
  cg_get "${CG_OUT[alloc0]}" np_atomic_u64_new; a0="$CG_VALUE"
  cg_get "${CG_OUT[alloc1]}" np_atomic_u64_new; a1="$CG_VALUE"
  cg_get "${CG_OUT[alloc0]}" lean_st_mk_ref; r0="$CG_VALUE"
  cg_get "${CG_OUT[alloc1]}" lean_st_mk_ref; r1="$CG_VALUE"
  if [ "$r0" -lt 1 ] || [ "$r1" -lt 1 ]; then
    assertion_failed "the known IO.mkRef control (lean_st_mk_ref) was not observed in the allocation arm (N=0=$r0, N=1=$r1)"
  fi
  AA=$((a1 - a0)); RR=$((r1 - r0)); CC=$((AA + RR))
  if [ "$CC" -eq 3 ] && [ "$AA" -eq 2 ] && [ "$RR" -eq 1 ]; then
    REDUCED=1
  else
    REDUCED=0
  fi
}

# ---------------------------------------------------------------------------
# Scenario FP2
# ---------------------------------------------------------------------------
run_fp2() {
  prepare_tree "$repo_root" head
  local AA RR CC REDUCED
  measure_alloc_deltas
  timeout --kill-after=10 "$run_watchdog" "$tmp/head-caller" FP2 "$AA" "$RR" "$CC" "$REDUCED" \
    >"$tmp/fp2-caller.log" 2>"$tmp/fp2-caller.err"
  local rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "the FP2 behavior caller did not finish within ${run_watchdog}s" \
      "$(tail -n 20 "$tmp/fp2-caller.log" 2>/dev/null)" "$(tail -n 20 "$tmp/fp2-caller.err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "the FP2 behavior caller exited $rc" \
      "$(tail -n 30 "$tmp/fp2-caller.log" 2>/dev/null)" "$(tail -n 30 "$tmp/fp2-caller.err" 2>/dev/null)"
  fi
  load_record_file "$tmp/fp2-caller.log" FP2

  assert_num_field_gt ownerTid 0 "ownerTid is not positive"
  assert_field_eq dataClass data "short data did not complete as data"
  assert_field_eq dataHex 4650322d3962797465 "short data hex differs from FP2-9byte"
  assert_num_field_eq dataLen 9 "short data length is not nine"
  assert_num_field_eq dataSize 64 "short data requested size is not sixty-four"
  assert_num_field_eq dataCount 1 "short data did not settle exactly once"
  assert_field_same dataTid ownerTid "short data did not resume on the owner thread"
  assert_field_eq lateHex 6c61746521 "late data hex differs from late!"
  assert_num_field_eq lateLen 5 "late data length is not five"
  assert_num_field_eq lateCount 1 "late data was not returned exactly once"
  assert_field_same lateTid ownerTid "late data did not resume on the owner thread"

  assert_field_eq splitFirstHex 3031323334353637 "split first hex differs from 01234567"
  assert_num_field_eq splitFirstLen 8 "split first length is not eight"
  assert_field_eq splitRestHex 38396162636465666768696a "split remainder hex differs from 89abcdefghij"
  assert_num_field_eq splitRestLen 12 "split remainder length is not twelve"
  assert_num_field_eq splitFirstCount 1 "split first call did not settle once"
  assert_num_field_eq splitRestCount 1 "split remainder call did not settle once"

  assert_field_eq cancelClass error "parked cancellation did not complete as error"
  assert_field_eq cancelErrKind cancelled "parked cancellation error is not cancelled"
  assert_num_field_eq cancelCount 1 "parked cancellation did not settle exactly once"
  assert_field_same cancelTid ownerTid "parked cancellation did not resume on the owner thread"
  assert_field_eq readyCancelClass error "ready cancellation did not complete as error"
  assert_field_eq readyCancelErrKind cancelled "ready cancellation error is not cancelled"
  assert_num_field_eq readyCancelCount 1 "ready cancellation did not settle exactly once"
  assert_field_eq readyCancelPreservedHex 4650322d6b656570 "preserved bytes hex differs from FP2-keep"
  assert_num_field_eq readyCancelPreservedLen 8 "preserved bytes length is not eight"

  assert_field_eq closeClass error "owner close did not complete as error"
  assert_field_eq closeErrKind closed "owner close error is not closed"
  assert_num_field_eq closeCount 1 "owner close did not settle exactly once"
  assert_field_same closeTid ownerTid "owner close did not resume on the owner thread"
  assert_field_eq firstWinClass data "first-wins read did not complete as data"
  assert_field_eq firstWinHex 66697273742d77696e "first-wins read hex differs from first-win"
  assert_num_field_eq firstWinLen 9 "first-wins read length is not nine"
  assert_num_field_eq firstWinCount 1 "first-wins read did not settle exactly once"
  assert_field_eq withqClass data "recvWith? control did not complete as data"
  assert_field_eq withqHex 77697468712d6f6b "recvWith? control hex differs from withq-ok"
  assert_num_field_eq withqLen 8 "recvWith? control length is not eight"
  assert_num_field_eq withqCount 1 "recvWith? control did not settle exactly once"
  assert_field_same withqTid ownerTid "recvWith? control did not resume on the owner thread"

  # Late/after assertions before the allocation assertion.
  assert_num_field_eq cancelAfterLate 1 "late peer data changed the parked cancellation count"
  assert_num_field_eq closeAfterLate 1 "late peer data changed the owner close count"
  assert_num_field_eq firstWinAfterClose 1 "owner stop produced a second settlement after the read win"

  # Changed allocation; red at base observed 5 and allocReduced=0.
  assert_num_field_eq allocCellDelta 3 "changed allocation cell delta is not three"
  assert_num_field_eq allocAtomicNewDelta 2 "changed allocation atomic delta is not two"
  assert_num_field_eq allocRefNewDelta 1 "changed allocation ref delta is not one"
  assert_num_field_eq allocReduced 1 "allocReduced is not one"

  printf '%s\n' "$RECORD_LINE"
  exit 0
}

# ---------------------------------------------------------------------------
# Scenario FP3
# ---------------------------------------------------------------------------
run_fp3() {
  prepare_tree "$repo_root" head
  local AA RR CC REDUCED
  measure_alloc_deltas
  local out="${CG_OUT[alloc0]}" out1="${CG_OUT[alloc1]}"
  local lw0 lw1 lu0 lu1 cw0 cw1 lk0 lk1 LW LU CW LK
  cg_get "$out" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; lw0="$CG_VALUE"
  cg_get "$out1" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; lw1="$CG_VALUE"
  cg_get "$out" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; lu0="$CG_VALUE"
  cg_get "$out1" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; lu1="$CG_VALUE"
  cg_get "$out" lp_leanin_LeanIn_Task_Cancel_watch; cw0="$CG_VALUE"
  cg_get "$out1" lp_leanin_LeanIn_Task_Cancel_watch; cw1="$CG_VALUE"
  cg_get "$out" lean_io_basemutex_lock; lk0="$CG_VALUE"
  cg_get "$out1" lean_io_basemutex_lock; lk1="$CG_VALUE"
  LW=$((lw1 - lw0)); LU=$((lu1 - lu0)); CW=$((cw1 - cw0)); LK=$((lk1 - lk0))

  timeout --kill-after=10 "$run_watchdog" "$tmp/head-caller" FP3 \
    "$LW" "$LU" "$CW" "$LK" "$AA" "$RR" "$CC" "$REDUCED" \
    >"$tmp/fp3-caller.log" 2>"$tmp/fp3-caller.err"
  local rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "the FP3 behavior caller did not finish within ${run_watchdog}s" \
      "$(tail -n 20 "$tmp/fp3-caller.log" 2>/dev/null)" "$(tail -n 20 "$tmp/fp3-caller.err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "the FP3 behavior caller exited $rc" \
      "$(tail -n 30 "$tmp/fp3-caller.log" 2>/dev/null)" "$(tail -n 30 "$tmp/fp3-caller.err" 2>/dev/null)"
  fi
  load_record_file "$tmp/fp3-caller.log" FP3

  # Affirmative behavior/lock/observer controls first.
  assert_num_field_gt ownerTid 0 "ownerTid is not positive"
  assert_num_field_eq bareCancelTokenSet 1 "bare Cancel.cancel did not set the token"
  assert_field_eq bareCancelClass data "bare Cancel.cancel receive did not complete as data"
  assert_field_eq bareCancelDataHex 4650332d6261726521 "bare cancel data hex differs from FP3-bare!"
  assert_num_field_eq bareCancelDataLen 9 "bare cancel data length is not nine"
  assert_field_same bareCancelTid ownerTid "bare cancel data did not resume on the owner thread"
  assert_field_eq taskCancelClass error "Task.Task.cancel receive did not complete as error"
  assert_field_eq taskCancelErrKind cancelled "Task.Task.cancel error is not cancelled"
  assert_num_field_eq taskCancelCount 1 "Task.Task.cancel did not settle exactly once"
  assert_field_same taskCancelTid ownerTid "Task.Task.cancel did not resume on the owner thread"
  assert_num_field_eq leafWatchDelta 1 "Leaf.watchCancel slope is not one"
  assert_num_field_eq leafUnwatchDelta 1 "Leaf.unwatchCancel slope is not one"
  assert_num_field_eq closedBasemutexLockDelta 12 "closed-arm basemutex lock residual is not twelve"

  # Absence/ordering fields after affirmative controls.
  assert_num_field_eq bareCancelResumeBeforeData 0 "bare Cancel.cancel resumed the parked receive before data"
  assert_num_field_eq bareCancelCount 1 "bare cancel data did not settle exactly once"
  assert_num_field_eq taskCancelAfterLate 1 "late peer data changed the task-cancel count"
  assert_num_field_eq cancelWatchDelta 0 "Task.Cancel.watch slope is not zero"

  # Changed allocation; red at base observed 5 and allocReduced=0.
  assert_num_field_eq allocCellDelta 3 "changed allocation cell delta is not three"
  assert_num_field_eq allocAtomicNewDelta 2 "changed allocation atomic delta is not two"
  assert_num_field_eq allocRefNewDelta 1 "changed allocation ref delta is not one"
  assert_num_field_eq allocReduced 1 "allocReduced is not one"

  printf '%s\n' "$RECORD_LINE"
  exit 0
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT
scratch_dir="${LEANIN_PINNED_RECV_FASTPATH_SCRATCH:-}"
cg_queries="$tmp/cg-queries"

record_loader_selftest
measure_loader_selftest
cg_parser_selftest

case "$scenario" in
  FP1) run_fp1 ;;
  FP2) run_fp2 ;;
  FP3) run_fp3 ;;
esac

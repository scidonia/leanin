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
#   nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP4
#   nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP5
#   nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP5-base
#   nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP6
#
# FP1 measures the closed-connection no-controls recvWithPinned fallback arm at N=0 and N=1 on
# both the isolated base archive of ef137cc and the current head tree, in fresh Valgrind callgrind
# processes, parses normalized symbol call totals, and applies the strict record assertions.
# FP2/FP3 measure the same closed-connection N=0/N=1 arm on the current tree, then run the
# public-API-only behavior caller with the measured allocation deltas and assert the single
# validated record line. FP4 is a pure-text read-only detector over the tracked P319 docs and pin
# files; it builds nothing, runs no caller, clock or network, and checks the required claims,
# affirmative controls, OWN11 line-count pin and self-control, dogfood/lock-scope pins and the
# lock-free absence detector with a same-run positive control. FP5 compiles the native owner-wait slot probe
# (tests/pinned-owner-lane/OWN15-slot-probe.c) with a temporary -DPINNED_CELL_TEST object of c/pinned_cell.c and
# asserts the strict single-line record; FP5-base extracts base 1640384f into external mktemp scratch and prints
# the absence-evidence, detector-validity-control and equivalent-exposure observation lines. FP6 measures the live
# open-route and closed-connection no-controls fallback arms at N=0/N=1 on base e9e06d3 and the current worktree,
# extends the callgrind symbols with np_owner_wait_register/commit/seal, and drives the public behavior caller
# with the 24 measurement values.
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
readonly fp5_base_commit="1640384ff664d64f75256c5df079621af6342efb"
readonly fp5_base_short="1640384f"
readonly fp6_base_commit="e9e06d327d5d6075f378596bf64b87c8796d4ae2"
readonly fp6_base_short="e9e06d3"
readonly scenario="${1:-}"
readonly build_watchdog="${LEANIN_PINNED_RECV_FASTPATH_BUILD_WATCHDOG:-1800}"
readonly measure_watchdog="${LEANIN_PINNED_RECV_FASTPATH_MEASURE_WATCHDOG:-600}"
readonly run_watchdog="${LEANIN_PINNED_RECV_FASTPATH_WATCHDOG:-300}"

case "$scenario" in
  FP1 | FP2 | FP3 | FP4 | FP5 | FP5-base | FP6) ;;
  *)
    printf 'setup error: usage: %s FP1|FP2|FP3|FP4|FP5|FP5-base|FP6\n' "$0" >&2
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
  headAllocReduced lockResidualHeadTen lockResidualReduced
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

readonly -a FP4_KEYS=(
  ctlPerfP300Heading ctlPerfP302Heading ctlPconnEagerPath ctlIfaceRows
  ctlOwn11Pin ctlLockFreeDetector
  perfP319Heading perfP319Provenance perfP319CellFourToTwo
  perfP319AtomicSlope perfP319RefSlope perfP319CellSlope
  perfP319ClosedLockTwelve perfP319LiveLockFive
  perfP319LeafRetained perfP319CancelWatchAbsent perfP319MutexNewAbsent
  perfP319RejectedWatch perfP319NoLockFreeClaim perfP319NoLosslessClaim
  perfP319NoWallRatio perfP319CancelNewDeferred perfP319NoApiChange
  perfP319SectionOrder
  perfP319ContinuationHeading perfP319ContinuationProvenance
  perfP319ContinuationClosedTen perfP319ContinuationLiveDerivation
  perfP319ContinuationOwnerWait perfP319ContinuationResidual
  perfP319ContinuationLimits
  pconnP319Heading pconnFallbackCells pconnClosedLockTen
  pconnContinuationLink pconnLeafRetained pconnCancelNewDeferred
  ifacePublicRowsUnchanged ifaceNoNewAwaitability
  own11NetLineCount own11PinnedLineCount
  own11LineCountMatch own11SelfControlMatch own11DocLiteralMatch
  dogfoodPinConsistent lockScopePinConsistent noStrictLockFreeInP319
  done
)
readonly -a FP4_KINDS=(
  bit bit bit bit bit bit
  bit bit bit
  bit bit bit
  bit bit
  bit bit bit
  bit bit bit
  bit bit bit
  bit
  bit bit bit bit bit bit bit
  bit bit bit bit bit bit
  bit bit
  nat nat
  bit bit bit
  bit bit bit
  done
)

readonly -a FP5_KEYS=(
  ctlPinnedCellNew ctlPinnedCellQueue ctlFinalizerCounter probeCapacity probeOobMax
  regIdOk regSlot regGen regPhase regResidual regMt regRc regFinalizedBeforeDrop
  cancelResult cancelResidual cancelPhase cancelGenKept cancelRcAfterCell
  cancelFinalizedBeforeCallerDrop cancelFinalizedAfterCallerDrop repeatCancel repeatCancelResidual
  reuseSameSlot reuseGenDelta staleCommitRefused staleCancelRefused reusePhase reuseRc reuseMt
  reuseCancelResult
  decodeRefusedCount decodeSlotUnchanged decodeAfterCancelCommit decodeCancelResult
  commitOwnerResult commitOwnerDepth commitOwnerReady commitOwnerPhase commitOwnerResidual
  commitOldFinalizedBefore commitOldFinalizedAfter
  commitNewMt commitNewRc commitNewFinalizedBeforeTake commitRepeatResult commitRepeatRc
  commitRepeatMt commitTakenCount commitTakenTagMatches commitSecondTakeNone commitNewFinalizedDelta
  commitForeignResult commitForeignReady commitForeignDepth commitForeignPhase
  commitForeignOldFinalizedDelta commitForeignNewMt commitForeignNewRc commitForeignTakenTagMatches
  commitForeignFinalizedDelta
  sealResultCount sealClosing sealResidual sealAllEmpty sealReady sealDepth sealRepeatCount
  sealRepeatDepth
  sealRefuseRegister sealRefusePayloadMt sealRefusePayloadRc sealCommitOld sealCancelOld
  sealTakenCount sealTakenBothTags sealThirdTakeNone sealFinalizedDelta
  fullRegistered fullDistinctSlots fullResidual fullExtraResult fullExtraMt fullExtraRc
  fullExtraFinalizedBeforeDrop fullCancelAccepted fullResidualAfterCancel fullFinalizedAfterCancel
  fullExtraFinalizedAfterDrop fullReuseResultNonzero fullReuseCancel fullReuseFinalized
  teardownLiveRegistered teardownDestroyed teardownClosing teardownResidual teardownTombstones
  teardownFinalizedBeforeDestroy teardownFinalizedAfterDestroy teardownLateRegister
  teardownLateRegisterMt teardownLateRegisterRc teardownLateCommit teardownLateCancel
  teardownLateSeal teardownRepeatDestroyDelta teardownShellDropDelta
  shellLiveRegisterOk shellDropFinalizedDelta reentrantCommitClose reentrantTakenNewTag
  raceCommitWinnerCount raceCommitLoserResult raceCommitDepth raceCommitLoserMt raceCommitLoserRc
  raceCommitTakenMatchesWinner raceCommitSecondTakeNone raceCommitFinalizedDelta
  raceCancelCommitResult raceCancelCancelResult raceCancelDepth raceCancelTakenMatches
  raceCancelNewRc raceCancelNewMt raceCancelRegisteredFinalizedDelta raceCancelFinalizedDelta
  raceSealRounds raceSealRegisteredTotal raceSealCommitWinsTotal raceSealSealWinsTotal
  raceSealQueueTotal raceSealTakenTotal raceSealUniqueTaken raceSealAllocatedTotal
  raceSealFinalizedTotal raceSealLosersUntouched raceSealBadRounds raceSealHangFree
  dualSealSum dualSealDepth dualSealTakenCount dualSealUniqueTags dualSealFinalized dualSealResidual
  dualSealClosing dualSealThirdTakeNone
  stressRounds stressRegistered stressRegisterFailures stressCommits stressCancels
  stressLeftRegistered stressSealed stressQueued stressTaken stressUniqueTaken stressAllocated
  stressFinalized stressRefusalsUntouched stressHangFree
  done
)
readonly -a FP5_KINDS=(
  bit bit bit nat bit
  bit nat nat nat nat nat nat nat
  nat nat nat bit nat nat nat nat nat
  bit nat nat nat nat nat nat nat
  nat bit nat nat
  nat nat nat nat nat nat nat
  nat nat nat nat nat nat nat bit bit nat
  nat nat nat nat nat nat nat bit nat
  nat nat nat bit nat nat nat nat
  nat nat nat nat nat nat bit bit nat
  nat nat nat nat nat nat nat nat nat nat nat bit nat nat
  nat nat nat nat nat nat nat nat nat nat nat nat nat nat nat
  bit nat bit bit
  nat nat nat nat nat bit bit nat
  nat nat nat bit nat nat nat nat
  nat nat nat nat nat nat nat nat nat bit nat bit
  nat nat nat nat nat nat nat bit
  nat nat nat nat nat nat nat nat nat nat nat nat bit bit
  done
)

readonly -a FP6_KEYS=(
  ownerTid
  liveFallbackCount closedFallbackCount
  baseLiveLockDelta headLiveLockDelta
  headLiveLeafWatchDelta headLiveLeafUnwatchDelta headLiveCancelWatchDelta headLiveMutexNewDelta
  baseLiveOwnerWaitRegisterDelta headLiveOwnerWaitRegisterDelta
  baseLiveOwnerWaitCommitDelta headLiveOwnerWaitCommitDelta
  baseLiveOwnerWaitSealTotal headLiveOwnerWaitSealTotal
  baseClosedLockDelta headClosedLockDelta
  headClosedLeafWatchDelta headClosedLeafUnwatchDelta headClosedCancelWatchDelta headClosedMutexNewDelta
  baseClosedOwnerWaitRegisterDelta headClosedOwnerWaitRegisterDelta
  baseClosedOwnerWaitCommitDelta headClosedOwnerWaitCommitDelta
  liveClass liveHex liveLen liveCount liveTid
  lateHex lateLen lateCount lateTid
  splitFirstHex splitFirstLen splitRestHex splitRestLen splitFirstCount splitRestCount
  cancelClass cancelErrKind cancelCount cancelAfterLate cancelTid
  closeClass closeErrKind closeCount closeAfterLate closeTid
  firstWinClass firstWinHex firstWinLen firstWinCount firstWinAfterClose
  withqClass withqHex withqLen withqCount withqTid
  postStopClass postStopErrKind postStopCount postStopStopping postStopTid
  done
)
readonly -a FP6_KINDS=(
  nat
  nat nat
  nat nat
  nat nat nat nat
  nat nat
  nat nat
  nat nat
  nat nat
  nat nat nat nat
  nat nat
  nat nat
  shapeClass hex nat nat nat
  hex nat nat nat
  hex nat hex nat nat nat
  shapeClass errKind nat nat nat
  shapeClass errKind nat nat nat
  shapeClass hex nat nat nat
  shapeClass hex nat nat nat
  shapeClass errKind nat bit nat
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
    FP4) keys=("${FP4_KEYS[@]}"); kinds=("${FP4_KINDS[@]}") ;;
    FP5) keys=("${FP5_KEYS[@]}"); kinds=("${FP5_KINDS[@]}") ;;
    FP6) keys=("${FP6_KEYS[@]}"); kinds=("${FP6_KINDS[@]}") ;;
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
    FP4) keys=("${FP4_KEYS[@]}"); kinds=("${FP4_KINDS[@]}") ;;
    FP5) keys=("${FP5_KEYS[@]}"); kinds=("${FP5_KINDS[@]}") ;;
    FP6) keys=("${FP6_KEYS[@]}"); kinds=("${FP6_KINDS[@]}") ;;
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

  for case_id in FP1 FP2 FP3 FP4 FP5 FP6; do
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

  valid="$(build_valid_record FP4)"
  printf '%s\n' "${valid/|perfP319Heading=1/|perfP319Heading=2}" >"$dir/bad_fp4_bit"
  load_record_file_selftest_case "$dir/bad_fp4_bit" FP4 "a non-bit FP4 value" reject
  printf '%s\n' "${valid/|own11NetLineCount=1/|own11NetLineCount=abc}" >"$dir/bad_fp4_nat"
  load_record_file_selftest_case "$dir/bad_fp4_nat" FP4 "a non-decimal FP4 counter" reject
  printf '%s\n' "${valid/|ctlPerfP300Heading=1/}" >"$dir/fp4_missing"
  load_record_file_selftest_case "$dir/fp4_missing" FP4 "a missing FP4 key" reject
  printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/fp4_extra"
  load_record_file_selftest_case "$dir/fp4_extra" FP4 "an extra FP4 key" reject
  printf '%s\n' "${valid/|ctlPerfP300Heading=1|ctlPerfP302Heading=1/|ctlPerfP302Heading=1|ctlPerfP300Heading=1}" \
    >"$dir/fp4_reordered"
  load_record_file_selftest_case "$dir/fp4_reordered" FP4 "reordered FP4 keys" reject
  printf '%s\n' "${valid/|perfP319ContinuationHeading=1/}" >"$dir/fp4_continuation_missing"
  load_record_file_selftest_case "$dir/fp4_continuation_missing" FP4 "a missing FP4 continuation key" reject
  printf '%s\n' "${valid/|pconnContinuationLink=1/|pconnContinuationLink=2}" >"$dir/bad_fp4_cont_bit"
  load_record_file_selftest_case "$dir/bad_fp4_cont_bit" FP4 "a non-bit FP4 continuation value" reject

  valid="$(build_valid_record FP5)"
  printf '%s\n' "${valid/|ctlPinnedCellNew=1/|ctlPinnedCellNew=2}" >"$dir/bad_fp5_bit"
  load_record_file_selftest_case "$dir/bad_fp5_bit" FP5 "a non-bit FP5 value" reject
  printf '%s\n' "${valid/|probeCapacity=1/|probeCapacity=abc}" >"$dir/bad_fp5_nat"
  load_record_file_selftest_case "$dir/bad_fp5_nat" FP5 "a non-decimal FP5 counter" reject
  printf '%s\n' "${valid/|probeCapacity=1/}" >"$dir/fp5_missing"
  load_record_file_selftest_case "$dir/fp5_missing" FP5 "a missing FP5 key" reject
  printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/fp5_extra"
  load_record_file_selftest_case "$dir/fp5_extra" FP5 "an extra FP5 key" reject
  printf '%s\n' "${valid/|ctlPinnedCellNew=1|ctlPinnedCellQueue=1/|ctlPinnedCellQueue=1|ctlPinnedCellNew=1}" \
    >"$dir/fp5_reordered"
  load_record_file_selftest_case "$dir/fp5_reordered" FP5 "reordered FP5 keys" reject

  valid="$(build_valid_record FP6)"
  printf '%s\n' "${valid/|postStopStopping=1/|postStopStopping=2}" >"$dir/bad_fp6_bit"
  load_record_file_selftest_case "$dir/bad_fp6_bit" FP6 "a non-bit FP6 value" reject
  printf '%s\n' "${valid/|ownerTid=1/|ownerTid=abc}" >"$dir/bad_fp6_nat"
  load_record_file_selftest_case "$dir/bad_fp6_nat" FP6 "a non-decimal FP6 counter" reject
  printf '%s\n' "${valid/|liveClass=data/|liveClass=bogus}" >"$dir/bad_fp6_class"
  load_record_file_selftest_case "$dir/bad_fp6_class" FP6 "an out-of-domain FP6 shapeClass" reject
  printf '%s\n' "${valid/|cancelErrKind=none/|cancelErrKind=bogus}" >"$dir/bad_fp6_err"
  load_record_file_selftest_case "$dir/bad_fp6_err" FP6 "an out-of-domain FP6 errKind" reject
  printf '%s\n' "${valid/|liveHex=00/|liveHex=0}" >"$dir/bad_fp6_hex"
  load_record_file_selftest_case "$dir/bad_fp6_hex" FP6 "odd-length FP6 hex" reject
  printf '%s\n' "${valid/|ownerTid=1/}" >"$dir/fp6_missing"
  load_record_file_selftest_case "$dir/fp6_missing" FP6 "a missing FP6 key" reject
  printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/fp6_extra"
  load_record_file_selftest_case "$dir/fp6_extra" FP6 "an extra FP6 key" reject
  printf '%s\n' "${valid/|ownerTid=1|liveFallbackCount=1/|liveFallbackCount=1|ownerTid=1}" \
    >"$dir/fp6_reordered"
  load_record_file_selftest_case "$dir/fp6_reordered" FP6 "reordered FP6 keys" reject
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

LIVE_MEASURE_N=0
LIVE_MEASURE_RECEIVES=0
live_measure_load_record() {
  local file="$1" expect_n="$2"
  local -a lines=() tokens=()
  local line n rec er
  [ -f "$file" ] || setup_error "live measurement record capture is absent: $file"
  mapfile -t lines <"$file" || setup_error "cannot read live measurement capture: $file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "live measurement expected exactly one stdout line, found ${#lines[@]}" \
      "$(head -n 5 "$file" 2>/dev/null)"
  line="${lines[0]}"
  case "$line" in
    '|'* | *'|' | *'||'*) setup_error "live measurement record has an empty member" "record=[$line]" ;;
  esac
  IFS='|' read -r -a tokens <<<"$line"
  [ "${#tokens[@]}" -eq 6 ] ||
    setup_error "live measurement record has ${#tokens[@]} members, expected 6" "record=[$line]"
  [ "${tokens[0]}" = "pinnedRecvFastpathMeasure" ] ||
    setup_error "live measurement record does not begin with pinnedRecvFastpathMeasure" "record=[$line]"
  [ "${tokens[1]}" = "mode=live" ] ||
    setup_error "live measurement record member 1 is not mode=live" "record=[$line]"
  case "${tokens[2]}" in n=*) n="${tokens[2]#n=}" ;; *) setup_error "live measurement member 2 is not n=<N>" "record=[$line]" ;; esac
  case "${tokens[3]}" in receives=*) rec="${tokens[3]#receives=}" ;; *) setup_error "live measurement member 3 is not receives=<N>" "record=[$line]" ;; esac
  case "${tokens[4]}" in errors=*) er="${tokens[4]#errors=}" ;; *) setup_error "live measurement member 4 is not errors=<N>" "record=[$line]" ;; esac
  [ "${tokens[5]}" = "done=1" ] ||
    setup_error "live measurement record does not end with done=1" "record=[$line]"
  is_nat "$n" || setup_error "live measurement n is not decimal: [$n]"
  is_nat "$rec" || setup_error "live measurement receives is not decimal: [$rec]"
  is_nat "$er" || setup_error "live measurement errors is not decimal: [$er]"
  [ "$n" -eq "$expect_n" ] ||
    setup_error "live measurement n=$n does not match requested $expect_n" "record=[$line]"
  [ "$rec" -eq "$expect_n" ] ||
    setup_error "live measurement receives=$rec does not match requested $expect_n" "record=[$line]"
  [ "$er" -eq 0 ] ||
    setup_error "live measurement errors=$er is not zero" "record=[$line]"
  LIVE_MEASURE_N="$n"
  LIVE_MEASURE_RECEIVES="$rec"
}

live_measure_loader_selftest() {
  local dir="$tmp/selftest" rc
  mkdir -p "$dir" || setup_error "cannot create the live-measurement self-test directory"
  printf 'pinnedRecvFastpathMeasure|mode=live|n=1|receives=1|errors=0|done=1\n' >"$dir/lm_valid"
  ( live_measure_load_record "$dir/lm_valid" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "live-measurement self-test: a well-formed record was rejected with exit $rc"
  printf 'pinnedRecvFastpathMeasure|mode=live|n=1|receives=1|errors=0\n' >"$dir/lm_no_done"
  ( live_measure_load_record "$dir/lm_no_done" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "live-measurement self-test: a missing done was not rejected with exit 2 (got $rc)"
  printf 'pinnedRecvFastpathMeasure|mode=closed|n=1|receives=1|errors=0|done=1\n' >"$dir/lm_mode"
  ( live_measure_load_record "$dir/lm_mode" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "live-measurement self-test: a wrong mode was not rejected with exit 2 (got $rc)"
  printf 'pinnedRecvFastpathMeasure|mode=live|n=1|receives=0|errors=0|done=1\n' >"$dir/lm_receives"
  ( live_measure_load_record "$dir/lm_receives" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "live-measurement self-test: a receives mismatch was not rejected with exit 2 (got $rc)"
  printf 'pinnedRecvFastpathMeasure|mode=live|n=1|receives=1|errors=1|done=1\n' >"$dir/lm_errors"
  ( live_measure_load_record "$dir/lm_errors" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "live-measurement self-test: nonzero errors was not rejected with exit 2 (got $rc)"
  printf 'pinnedRecvFastpathMeasure|mode=live|n=x|receives=1|errors=0|done=1\n' >"$dir/lm_bad_nat"
  ( live_measure_load_record "$dir/lm_bad_nat" 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "live-measurement self-test: a non-decimal n was not rejected with exit 2 (got $rc)"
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
  np_owner_wait_register
  np_owner_wait_commit
  np_owner_wait_seal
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

declare -A LIVE_RECEIVES_BY_TAG=()

run_callgrind_live_measure() {
  local binary="$1" tree_tag="$2" n="$3" out_key="$4"
  local cg="$tmp/cg-${tree_tag}-${n}.cg"
  local log="$tmp/cg-${tree_tag}-${n}.log"
  local err="$tmp/cg-${tree_tag}-${n}.err"
  local parsed="$tmp/cg-${tree_tag}-${n}.parsed" rc
  timeout --kill-after=10 "$measure_watchdog" valgrind --tool=callgrind --quiet \
    --callgrind-out-file="$cg" "$binary" measure-live "$n" >"$log" 2>"$err"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "live callgrind measurement $tree_tag N=$n did not finish within ${measure_watchdog}s" \
      "$(tail -n 20 "$log" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "live callgrind measurement $tree_tag N=$n exited $rc" \
      "$(tail -n 20 "$log" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  [ -s "$cg" ] || setup_error "callgrind produced no live dump for $tree_tag N=$n: $cg"
  live_measure_load_record "$log" "$n"
  LIVE_RECEIVES_BY_TAG[$out_key]="$LIVE_MEASURE_RECEIVES"
  cg_parse_file "$cg" "$cg_queries" "$parsed"
  CG_OUT[$out_key]="$parsed"
  if [ -n "$scratch_dir" ]; then
    mkdir -p "$scratch_dir" || setup_error "cannot create scratch retention directory: $scratch_dir"
    cp "$cg" "$log" "$err" "$parsed" "$scratch_dir/" ||
      setup_error "cannot retain live scratch files for $tree_tag N=$n"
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

resolve_fp6_base_tree() {
  if [ -e "$repo_root/.git" ] &&
      git -C "$repo_root" cat-file -e "${fp6_base_commit}^{commit}" 2>/dev/null; then
    fp6_base_tree="$tmp/fp6-base-repo"
    mkdir -p "$fp6_base_tree" || setup_error "cannot create the FP6 base archive directory"
    git -C "$repo_root" archive "$fp6_base_commit" | tar -x -C "$fp6_base_tree" ||
      setup_error "cannot extract the FP6 base archive $fp6_base_commit"
  else
    fp6_base_tree="$repo_root"
  fi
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
  local b_cell h_cell fb head_alloc_reduced lock_head_ten lock_reduced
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
  lock_head_ten=0
  [ "$h_lock" -eq 10 ] && [ "$b_lock" -eq 12 ] && lock_head_ten=1
  lock_reduced=0
  [ "$h_lock" -eq "$((b_lock - 2))" ] && lock_reduced=1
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
  rec="$rec|headAllocReduced=$head_alloc_reduced|lockResidualHeadTen=$lock_head_ten"
  rec="$rec|lockResidualReduced=$lock_reduced"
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
  assert_num_field_eq headBasemutexLockDelta 10 "head closed-arm basemutex lock residual is not ten"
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
  assert_num_field_relation headBasemutexLockDelta baseBasemutexLockDelta -2 \
    "head closed-arm basemutex lock residual is not two below base"

  # Absence fields after affirmative controls and exact allocation values.
  assert_num_field_eq headCancelWatchDelta 0 "head Task.Cancel.watch slope is not zero"
  assert_num_field_eq baseCancelWatchDelta 0 "base Task.Cancel.watch slope is not zero"
  assert_num_field_eq headMutexNewDelta 0 "head fresh mutex/condvar slope is not zero"
  assert_num_field_eq baseMutexNewDelta 0 "base fresh mutex/condvar slope is not zero"
  assert_num_field_eq headAllocReduced 1 "headAllocReduced is not one"
  assert_num_field_eq lockResidualHeadTen 1 "lockResidualHeadTen is not one"
  assert_num_field_eq lockResidualReduced 1 "lockResidualReduced is not one"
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
  assert_num_field_eq closedBasemutexLockDelta 10 "closed-arm basemutex lock residual is not ten"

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

# ---------------------------------------------------------------------------
# Scenario FP4 — pure-text documentation and pins detector
# ---------------------------------------------------------------------------
fp4_count_exact() {
  local n
  n="$(grep -Fxc -- "$2" "$1" 2>/dev/null || true)"
  is_nat "$n" || n=0
  printf '%s' "$n"
}

fp4_has() {
  grep -Fq -- "$2" "$1" 2>/dev/null
}

fp4_all_has() {
  local file="$1" lit
  shift
  for lit in "$@"; do
    fp4_has "$file" "$lit" || return 1
  done
  return 0
}

fp4_has_exact1() {
  [ "$(fp4_count_exact "$1" "$2")" -eq 1 ]
}

fp4_section() {
  awk -v pat="$2" '
    $0 ~ pat { if (started) exit; started = 1; print; next }
    started && /^## / { exit }
    started { print }
  ' "$1" >"$3"
}

fp4_lockfree_clean() {
  awk '
    index($0, "is strictly lock-free") > 0 { bad = 1 }
    index($0, "lock-free sequential receive") > 0 {
      if (index($0, "no strict lock-free sequential receive") == 0 &&
          index($0, "no lock-free sequential receive") == 0 &&
          index($0, "not lock-free sequential receive") == 0) bad = 1
    }
    END { exit bad ? 1 : 0 }
  ' "$1"
}

run_fp4() {
  local perf="docs/PERFORMANCE.md"
  local pconn="docs/pinned-conn.md"
  local iface="docs/interface.md"
  local own11="tests/pinned-owner-lane-contract.sh"
  local dogsh="tests/dogfood-census-contract.sh"
  local dogmd="tests/dogfood-census-contract.md"
  local locksh="tests/lock-executor-hotpath-contract.sh"
  local net="LeanIn/Runtime/Net.lean"
  local f
  for f in "$perf" "$pconn" "$iface" "$own11" "$dogsh" "$dogmd" "$locksh" "$net"; do
    [ -f "$f" ] || setup_error "required tracked file is absent: $f"
  done

  local perf_sec="$tmp/fp4-perf-p319.txt"
  local perf_cont_sec="$tmp/fp4-perf-p319-continuation.txt"
  local pconn_sec="$tmp/fp4-pconn-p319.txt"
  local repin_sec="$tmp/fp4-dog-repin.txt"
  local repin_new_sec="$tmp/fp4-dog-repin-new.txt"
  fp4_section "$perf" '^## P319:' "$perf_sec"
  fp4_section "$perf" '^## P319 continuation:' "$perf_cont_sec"
  fp4_section "$pconn" '^## Cross-thread fast-receive allocation trim [(]P319[)]$' "$pconn_sec"

  local h_p295='## P295: owner-lane eager pinned send fast path (measured on 02a6d90 against 494592a)'
  local h_p297='## P297: owner-lane eager pinned receive fast path (measured on 2ecbab4 against 1141cf43)'
  local h_p300='## P300: owner-lane no-controls eager receive/settlement fast path (measured on df0a20b against f9f2456)'
  local h_p302='## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)'
  local h_p319='## P319: cross-thread FastRecvState fallback allocation trim (measured on ad4c04d against ef137cc)'
  local h_p319_cont='## P319 continuation: native owner-close wait slots and stop-registration partial (measured on 9e7146f against e9e06d3)'
  local h_a255='## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)'
  local h_pconn_eager='## The owner-lane direct raw receive fast path'
  local h_pconn_p319='## Cross-thread fast-receive allocation trim (P319)'
  local pconn_noapi='The receive fast path makes no existing public API or signature change (its additive internal non-consumer plumbing is excluded by EN1 above) and makes no threshold, ratio or wall-time speedup claim; the bounded shared-host callgrind record in [docs/PERFORMANCE.md](PERFORMANCE.md) states instruction and call counts only.'
  local iface_recvq='| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local iface_recvp='| `LeanIn.Runtime.PinnedConn.recvWithPinned` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |'
  local iface_default='With default controls (`deadline = none`, `stop = none`) the receive takes a lightweight owner-lane path: one close registration and one one-shot read/close/context-cancel winner with cleanup, no fresh mutex, condition variable, timer or stop observer and no timer arming'

  local c_p300=0 c_p302=0 c_pconn=0 c_iface=0 c_own11=0 c_lockfree=0
  if fp4_has_exact1 "$perf" "$h_p300"; then c_p300=1; fi
  if fp4_has_exact1 "$perf" "$h_p302"; then c_p302=1; fi
  if fp4_has_exact1 "$pconn" "$h_pconn_eager" && \
      fp4_has "$pconn" "$pconn_noapi" && \
      fp4_has "$pconn" "$h_pconn_eager"; then
    c_pconn=1
  fi
  if fp4_has_exact1 "$iface" "$iface_recvq" && fp4_has_exact1 "$iface" "$iface_recvp"; then
    c_iface=1
  fi

  local pin_lines pin_val net_lines
  pin_lines="$(awk -F '\t' '$1 == "netLineCount" && $2 == "LeanIn/Runtime/Net.lean" && $3 == "linecount" { n++ } END { print n + 0 }' "$own11")"
  pin_val="$(awk -F '\t' '$1 == "netLineCount" && $2 == "LeanIn/Runtime/Net.lean" && $3 == "linecount" { print $4; exit }' "$own11")"
  if [ "$pin_lines" -eq 1 ] && is_nat "${pin_val:-}"; then
    c_own11=1
  else
    pin_val="0"
  fi
  net_lines="$(wc -l <"$net" | tr -d '[:space:]')"
  is_nat "$net_lines" || setup_error "could not read LeanIn/Runtime/Net.lean line count"

  if awk '
    /^## Cross-thread fast-receive allocation trim [(]P319[)]$/ { exit }
    index($0, "The eager gate is strictly lock-free") > 0 { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$pconn"; then
    c_lockfree=1
  fi

  local l_prov='The measured runtime commit is `ad4c04d8271134bdcabc3f32b2615ce19dba41ce` (`ad4c04d`); the measured base commit is `ef137ccf2d1094b676d24a6b7203f97bfd24a287` (`ef137cc`).'
  local l_cell_base='allocated four cells at base'
  local l_cell_head='allocates two cells at head: one packed `doneBit`-tagged `AtomicUInt64` claim/done word (`FastRecvClaim.shared`) plus `cleanup IO.Ref`'
  local l_cell_owner='The owner-lane `watchContextCancel = false` branch keeps its two `IO.Ref` cells (`laneClaim`+`cleanup`) and is unchanged.'
  local l_atomic='- `np_atomic_u64_new`: `3 -> 2` (base -> head);'
  local l_ref='- `lean_st_mk_ref`: `2 -> 1`;'
  local l_cellslope='- combined cell delta (`np_atomic_u64_new + lean_st_mk_ref`): `5 -> 3`;'
  local l_closedlock='- `lean_io_basemutex_lock`: `12` on both sides, with observed breakdown `Leaf.watchCancel` table `3`, `publishSubmitted` `3`, `ProcessWaits.register` `4`, `tryPushPinnedRaw` `2`'
  local l_livelock='- the live open-route fast path retains `5` locks (`2` executor inject + `3` Leaf table), stated separately from the closed-connection arm;'
  local l_leaf='- `Leaf.watchCancel` / `Leaf.unwatchCancel`: `1` / `1` on both sides (context-cancellation observer retained);'
  local l_cancelwatch='- `Task.Cancel.watch`: `0` on both sides;'
  local l_mutexnew='- `Std.Mutex.new` / `lean_io_basemutex_new`: `0` on both sides.'
  local l_rejected='**Rejected alternative:** replacing `Leaf.watchCancel` with `Task.Cancel.watch` is not made: bare `Task.Cancel.cancel` would wake a parked receive, and `preSettlement` ordering and failure precedence would change. The `Leaf.watchCancel`/`Leaf.unwatchCancel` observer therefore remains.'
  local l_nolockfree='There is no strict lock-free sequential receive claim;'
  local l_nolossless='There is no lossless-cancelable receive promise: withdrawing the Lean registration cannot recall a native read already accepted by a loop.'
  local l_callgrind='Callgrind serializes execution and models no cache hierarchy.'
  local l_nowall='No wall-time, throughput, ratio or threshold claim is made.'
  local l_cancelnew='Downstream inline `Task.Cancel.new` and its two `Std.Mutex` allocations remain outside this path and deferred.'
  local l_noapi='No public API, signature, awaitability, typed-outcome or consumer semantic change is made.'

  local p_heading=0 p_prov=0 p_cell=0 p_atomic=0 p_ref=0 p_cellslope=0
  local p_closedlock=0 p_livelock=0 p_leaf=0 p_cancelwatch=0 p_mutexnew=0
  local p_rejected=0 p_nolockfree=0 p_nolossless=0 p_nowall=0 p_cancelnew=0 p_noapi=0
  if fp4_has_exact1 "$perf" "$h_p319" && \
      [ "$(grep -c '^## P319:' "$perf" 2>/dev/null || true)" -eq 1 ]; then
    p_heading=1
  fi
  if fp4_has "$perf_sec" "$l_prov"; then p_prov=1; fi
  if fp4_all_has "$perf_sec" "$l_cell_base" "$l_cell_head" "$l_cell_owner"; then p_cell=1; fi
  if fp4_has "$perf_sec" "$l_atomic"; then p_atomic=1; fi
  if fp4_has "$perf_sec" "$l_ref"; then p_ref=1; fi
  if fp4_has "$perf_sec" "$l_cellslope"; then p_cellslope=1; fi
  if fp4_has "$perf_sec" "$l_closedlock"; then p_closedlock=1; fi
  if fp4_has "$perf_sec" "$l_livelock"; then p_livelock=1; fi
  if fp4_has "$perf_sec" "$l_leaf"; then p_leaf=1; fi
  if fp4_has "$perf_sec" "$l_cancelwatch"; then p_cancelwatch=1; fi
  if fp4_has "$perf_sec" "$l_mutexnew"; then p_mutexnew=1; fi
  if fp4_has "$perf_sec" "$l_rejected"; then p_rejected=1; fi
  if fp4_has "$perf_sec" "$l_nolockfree"; then p_nolockfree=1; fi
  if fp4_has "$perf_sec" "$l_nolossless"; then p_nolossless=1; fi
  if fp4_all_has "$perf_sec" "$l_callgrind" "$l_nowall"; then p_nowall=1; fi
  if fp4_has "$perf_sec" "$l_cancelnew"; then p_cancelnew=1; fi
  if fp4_has "$perf_sec" "$l_noapi"; then p_noapi=1; fi

  local l_c_prov='The measured runtime commit is `9e7146f7218e4ba3fc99ec173ceb377660642fee` (`9e7146f`); the measured base commit is `e9e06d327d5d6075f378596bf64b87c8796d4ae2` (`e9e06d3`).'
  local l_c_closed='On the closed-connection no-controls fallback arm, `lean_io_basemutex_lock` is `12 -> 10` (base -> head), removing the same two Executor inject-cell locks and retaining the closed-socket `Io.recvWithdrawable -> recvRawTicket` submission locks and the `Leaf` observer locks.'
  local l_c_live='- `lean_io_basemutex_lock`: `8 -> 6` (base -> head); the scaffold carries `3` continuation-wrapper `Std.Mutex.atomically` locks from `runDriving lam2` on both sides, so the fallback-only derivation is `(8 - 3) -> (6 - 3) = 5 -> 3`, removing the `2` Executor inject-cell locks (`onStopItem` registration and `commitStopItemCore` commit) and leaving the `3` `Leaf` observer-table locks;'
  local l_c_leaf='- `Leaf.watchCancel` / `Leaf.unwatchCancel`: `1` / `1` on both sides (context-cancellation observer retained);'
  local l_c_cancelwatch='- `Task.Cancel.watch`: `0` on both sides;'
  local l_c_mutexnew='- `Std.Mutex.new` / `lean_io_basemutex_new`: `0` on both sides.'
  local l_c_reg='- `np_owner_wait_register`: `0 -> 1` and `np_owner_wait_commit`: `0 -> 1` per receive;'
  local l_c_seal='- `np_owner_wait_seal`: total `0 -> 1` per process from `Executor.stop`;'
  local l_c_res='- a foreign-origin close-slot commit wakes through the existing inject cell (`pinnedBroadcasts` and `cv.notifyAll`) plus `runWorkerWake`, so the cross-thread/foreign commit wake path keeps that inject-cell residual;'
  local l_c_res2='- the closed-connection arm retains its submission/registry locks: `Leaf.watchCancel` table `3`, `publishSubmitted` `3`, and `ProcessWaits.register` folded mutex family `4`; the base `12` also included `tryPushPinnedRaw` `2`, the two Executor inject-cell locks (`onStopItem` registration and `commitStopItemCore` commit) removed on head, so head is `10`;'
  local l_c_tab='- the native table-full fallback path is covered by the native probe but is not staged as a public-boundary scenario (the serialized single-connection public receive cannot deterministically fill 16 slots);'
  local l_c_nostrict='There is no strict lock-free sequential receive claim; the native owner-close wait-slot partial removes the two Executor inject-cell locks on the normal owner-lane path only.'
  local l_c_nolossless='There is no lossless-cancelable receive promise: withdrawing the Lean registration cannot recall a native read already accepted by a loop.'
  local l_c_callgrind='Callgrind serializes execution and models no cache hierarchy.'
  local l_c_nowall='No wall-time, throughput, ratio or threshold claim is made.'
  local l_c_noapi='No public API, signature, awaitability, typed-outcome or consumer semantic change is made.'
  local l_c_cancelnew='- downstream inline `Task.Cancel.new` and its two `Std.Mutex` allocations remain deferred.'
  local c_heading=0 c_prov=0 c_closed=0 c_live=0 c_ownerwait=0 c_res=0 c_limits=0
  if fp4_has_exact1 "$perf" "$h_p319_cont" && \
      [ "$(grep -c '^## P319 continuation:' "$perf" 2>/dev/null || true)" -eq 1 ]; then
    c_heading=1
  fi
  if fp4_has "$perf_cont_sec" "$l_c_prov"; then c_prov=1; fi
  if fp4_has "$perf_cont_sec" "$l_c_closed"; then c_closed=1; fi
  if fp4_all_has "$perf_cont_sec" "$l_c_live" "$l_c_leaf" "$l_c_cancelwatch" "$l_c_mutexnew"; then c_live=1; fi
  if fp4_all_has "$perf_cont_sec" "$l_c_reg" "$l_c_seal"; then c_ownerwait=1; fi
  if fp4_all_has "$perf_cont_sec" "$l_c_res" "$l_c_res2" "$l_c_tab"; then c_res=1; fi
  if fp4_all_has "$perf_cont_sec" "$l_c_nostrict" "$l_c_nolossless" "$l_c_callgrind" \
      "$l_c_nowall" "$l_c_noapi" "$l_c_cancelnew"; then c_limits=1; fi

  local p302ln p319ln p319cln a255ln p_order=0
  p302ln="$(grep -nFx -- "$h_p302" "$perf" 2>/dev/null | head -n 1 | cut -d: -f1 || true)"
  p319ln="$(grep -nFx -- "$h_p319" "$perf" 2>/dev/null | head -n 1 | cut -d: -f1 || true)"
  p319cln="$(grep -nFx -- "$h_p319_cont" "$perf" 2>/dev/null | head -n 1 | cut -d: -f1 || true)"
  a255ln="$(grep -nFx -- "$h_a255" "$perf" 2>/dev/null | head -n 1 | cut -d: -f1 || true)"
  if [ "$p_heading" -eq 1 ] && [ "$c_heading" -eq 1 ] &&
      fp4_has_exact1 "$perf" "$h_p295" && fp4_has_exact1 "$perf" "$h_p297" &&
      fp4_has_exact1 "$perf" "$h_p300" && fp4_has_exact1 "$perf" "$h_p302" &&
      fp4_has_exact1 "$perf" "$h_a255" &&
      is_nat "${p302ln:-}" && is_nat "${p319ln:-}" && is_nat "${p319cln:-}" && is_nat "${a255ln:-}" &&
      [ "$p302ln" -lt "$p319ln" ] && [ "$p319ln" -lt "$p319cln" ] &&
      [ "$p319cln" -lt "$a255ln" ]; then
    p_order=1
  fi

  local l_pc_heading='## Cross-thread fast-receive allocation trim (P319)'
  local l_pc_fallback='allocates two cells — one packed claim/done atomic word plus one cleanup `IO.Ref` — instead of four (`laneClaim`, separate `action`/`doneCell` atomics and `cleanup`); the owner-lane branch keeps `laneClaim`+`cleanup` and is unchanged.'
  local l_pc_closed='On the closed-connection callgrind arm, the record is `10` `lean_io_basemutex_lock` per fallback (down from `12`, including `Io.recvWithdrawable -> recvRawTicket` submission locks) while the live open-route scaffold measures `8 -> 6` locks (`3` continuation-wrapper locks constant on both sides, so the fallback-only derivation is `5 -> 3`: the two Executor inject-cell locks removed, leaving the `3` Leaf observer-table locks and the foreign close-slot commit wake inject residual), stated separately.'
  local l_pc_link='The bounded record and explicit residuals are in [docs/PERFORMANCE.md](PERFORMANCE.md) under the [P319 continuation section](PERFORMANCE.md#p319-continuation-native-owner-close-wait-slots-and-stop-registration-partial-measured-on-9e7146f-against-e9e06d3).'
  local l_pc_leaf='The `Leaf.watchCancel`/`Leaf.unwatchCancel` context-cancellation observer remains, and no strict lock-free sequential receive claim is made.'
  local l_pc_cancelnew='Downstream inline `Task.Cancel.new` and its two `Std.Mutex` allocations are deferred; no public API or signature change is made.'
  local pc_heading=0 pc_fallback=0 pc_closed_ten=0 pc_link=0 pc_leaf=0 pc_cancelnew=0
  if fp4_has_exact1 "$pconn" "$l_pc_heading"; then pc_heading=1; fi
  if fp4_has "$pconn_sec" "$l_pc_fallback"; then pc_fallback=1; fi
  if fp4_has "$pconn_sec" "$l_pc_closed"; then pc_closed_ten=1; fi
  if fp4_has "$pconn_sec" "$l_pc_link"; then pc_link=1; fi
  if fp4_has "$pconn_sec" "$l_pc_leaf"; then pc_leaf=1; fi
  if fp4_has "$pconn_sec" "$l_pc_cancelnew"; then pc_cancelnew=1; fi

  local iface_public=0 iface_await=0
  local pin_rows mach_rows
  pin_rows="$(grep -Ec '^\| `LeanIn\.Runtime\.PinnedConn\.recvWithPinned` \|' "$iface" 2>/dev/null || true)"
  mach_rows="$(grep -Ec '^\| `LeanIn\.Runtime\.PinnedConn\.recvWithPinned` \|.*machine-op' "$iface" 2>/dev/null || true)"
  is_nat "$pin_rows" || pin_rows=0
  is_nat "$mach_rows" || mach_rows=0
  if fp4_has_exact1 "$iface" "$iface_recvq" && \
      fp4_has_exact1 "$iface" "$iface_recvp" && \
      fp4_has "$iface" "$iface_default"; then
    iface_public=1
  fi
  if fp4_has "$iface" "$iface_default" && [ "$pin_rows" -eq 1 ] && [ "$mach_rows" -eq 0 ]; then
    iface_await=1
  fi

  local own_match=0 own_self=0 own_doc=0
  if [ "$net_lines" -eq "$pin_val" ]; then own_match=1; fi
  if [ "$pin_val" -eq 10072 ] && \
      fp4_has "$own11" 'lines10072' && \
      fp4_has "$own11" 'own11_check_field "$lc" linecount 10072'; then
    own_self=1
  fi
  if [ "$c_pconn" -eq 1 ] && [ "$c_iface" -eq 1 ] && [ "$c_p300" -eq 1 ] && \
      [ "$c_p302" -eq 1 ] && fp4_has "$iface" "$iface_default"; then
    own_doc=1
  fi

  local dog_ok=1 dog_sum=0 spec m v sh_line sh_val md_val
  for spec in "M1:295" "M2:321" "M3a:875" "M3b:641"; do
    m="${spec%%:*}"
    v="${spec##*:}"
    dog_sum=$((dog_sum + v))
    sh_line="check_equal \"total $m\" \"\$total_$(printf '%s' "$m" | tr '[:upper:]' '[:lower:]')\" $v"
    [ "$(fp4_count_exact "$dogsh" "$sh_line")" -eq 1 ] || dog_ok=0
    [ "$(fp4_count_exact "$dogmd" "| $m | $v |")" -eq 1 ] || dog_ok=0
    sh_val="$(awk -v m="$m" '
      BEGIN { prefix = "check_equal \"total " m "\" " }
      index($0, prefix) == 1 { n = split($0, a, " "); print a[n] }
    ' "$dogsh" | head -n 1)"
    md_val="$(awk -F '|' -v m="$m" '
      $2 == " " m " " { x = $3; gsub(/[ \t]/, "", x); print x; exit }
    ' "$dogmd")"
    [ "${sh_val:-}" = "$v" ] && [ "${md_val:-}" = "$v" ] || dog_ok=0
  done
  [ "$dog_sum" -eq 2132 ] || dog_ok=0
  awk '
    /^### Re-pin \(2026-12-23\) — P319 pinned receive fast-path contract fixtures census$/ { f = 1; next }
    f && /^### / { exit }
    f { print }
  ' "$dogmd" >"$repin_sec"
  if ! [ -s "$repin_sec" ] ||
      ! fp4_has "$repin_sec" '240 -> 242' ||
      ! fp4_has "$repin_sec" '2037 -> 2044' ||
      ! fp4_has "$dogmd" '### Re-pin (2026-12-23) — 0.32.0 merge with P302 bounded client-Pinned fast-path contract fixtures census'; then
    dog_ok=0
  fi
  awk '
    /^### Re-pin \(2026-12-27\) — P319 pinned receive fast-path FP6 fixture census$/ { f = 1; next }
    f && /^### / { exit }
    f { print }
  ' "$dogmd" >"$repin_new_sec"
  if ! [ -s "$repin_new_sec" ] ||
      ! fp4_has "$dogmd" '### Re-pin (2026-12-27) — P319 pinned receive fast-path FP6 fixture census' ||
      ! fp4_has "$repin_new_sec" '295/321/875/641' ||
      ! fp4_has "$repin_new_sec" '2131 -> 2132' ||
      ! fp4_has "$repin_new_sec" 'M1 = 295`, `M2 = 321`, `M3a = 875`, `M3b = 641`' ||
      ! fp4_has "$repin_new_sec" 'tests/pinned-recv-fastpath-contract.lean' ||
      ! fp4_has "$repin_new_sec" '0/0/0/1'; then
    dog_ok=0
  fi

  local lock_ok=1 p
  for p in tests/pinned-recv-fastpath-contract.lean tests/pinned-recv-fastpath-contract.md \
      tests/pinned-recv-fastpath-contract.sh LeanIn/Runtime/Net.lean; do
    fp4_has "$locksh" "scope_allow[$p]=1" || lock_ok=0
  done

  local no_strict=0
  if fp4_has "$perf_sec" 'no strict lock-free' && \
      fp4_has "$perf_cont_sec" 'no strict lock-free' && \
      fp4_has "$pconn_sec" 'no strict lock-free' && \
      fp4_lockfree_clean "$perf_sec" && fp4_lockfree_clean "$perf_cont_sec" && \
      fp4_lockfree_clean "$pconn_sec"; then
    no_strict=1
  fi

  local -A fp4=()
  fp4[ctlPerfP300Heading]="$c_p300"
  fp4[ctlPerfP302Heading]="$c_p302"
  fp4[ctlPconnEagerPath]="$c_pconn"
  fp4[ctlIfaceRows]="$c_iface"
  fp4[ctlOwn11Pin]="$c_own11"
  fp4[ctlLockFreeDetector]="$c_lockfree"
  fp4[perfP319Heading]="$p_heading"
  fp4[perfP319Provenance]="$p_prov"
  fp4[perfP319CellFourToTwo]="$p_cell"
  fp4[perfP319AtomicSlope]="$p_atomic"
  fp4[perfP319RefSlope]="$p_ref"
  fp4[perfP319CellSlope]="$p_cellslope"
  fp4[perfP319ClosedLockTwelve]="$p_closedlock"
  fp4[perfP319LiveLockFive]="$p_livelock"
  fp4[perfP319LeafRetained]="$p_leaf"
  fp4[perfP319CancelWatchAbsent]="$p_cancelwatch"
  fp4[perfP319MutexNewAbsent]="$p_mutexnew"
  fp4[perfP319RejectedWatch]="$p_rejected"
  fp4[perfP319NoLockFreeClaim]="$p_nolockfree"
  fp4[perfP319NoLosslessClaim]="$p_nolossless"
  fp4[perfP319NoWallRatio]="$p_nowall"
  fp4[perfP319CancelNewDeferred]="$p_cancelnew"
  fp4[perfP319NoApiChange]="$p_noapi"
  fp4[perfP319SectionOrder]="$p_order"
  fp4[perfP319ContinuationHeading]="$c_heading"
  fp4[perfP319ContinuationProvenance]="$c_prov"
  fp4[perfP319ContinuationClosedTen]="$c_closed"
  fp4[perfP319ContinuationLiveDerivation]="$c_live"
  fp4[perfP319ContinuationOwnerWait]="$c_ownerwait"
  fp4[perfP319ContinuationResidual]="$c_res"
  fp4[perfP319ContinuationLimits]="$c_limits"
  fp4[pconnP319Heading]="$pc_heading"
  fp4[pconnFallbackCells]="$pc_fallback"
  fp4[pconnClosedLockTen]="$pc_closed_ten"
  fp4[pconnContinuationLink]="$pc_link"
  fp4[pconnLeafRetained]="$pc_leaf"
  fp4[pconnCancelNewDeferred]="$pc_cancelnew"
  fp4[ifacePublicRowsUnchanged]="$iface_public"
  fp4[ifaceNoNewAwaitability]="$iface_await"
  fp4[own11NetLineCount]="$net_lines"
  fp4[own11PinnedLineCount]="$pin_val"
  fp4[own11LineCountMatch]="$own_match"
  fp4[own11SelfControlMatch]="$own_self"
  fp4[own11DocLiteralMatch]="$own_doc"
  fp4[dogfoodPinConsistent]="$dog_ok"
  fp4[lockScopePinConsistent]="$lock_ok"
  fp4[noStrictLockFreeInP319]="$no_strict"
  fp4[done]="1"

  local rec="record:pinnedRecvFastpath|case=FP4" key
  for key in "${FP4_KEYS[@]}"; do
    [ -n "${fp4[$key]+x}" ] || setup_error "FP4 detector did not produce field '$key'"
    rec="$rec|$key=${fp4[$key]}"
  done
  printf '%s\n' "$rec" >"$tmp/fp4-record"
  load_record_file "$tmp/fp4-record" FP4

  # Affirmative controls first.
  assert_field_eq ctlPerfP300Heading 1 "the existing P300 PERFORMANCE heading is absent or not unique"
  assert_field_eq ctlPerfP302Heading 1 "the existing P302 PERFORMANCE heading is absent or not unique"
  assert_field_eq ctlPconnEagerPath 1 "the existing pinned-conn eager-path anchors are absent"
  assert_field_eq ctlIfaceRows 1 "the existing interface receive rows are absent"
  assert_field_eq ctlOwn11Pin 1 "the existing OWN11 netLineCount pin line is absent or malformed"
  assert_field_eq ctlLockFreeDetector 1 "the lock-free detector positive control is absent"

  # Required P319 claims.
  assert_field_eq perfP319Heading 1 "the P319 PERFORMANCE heading is absent or not unique"
  assert_field_eq perfP319Provenance 1 "the P319 provenance line differs"
  assert_field_eq perfP319CellFourToTwo 1 "the P319 4-to-2 cell claim differs"
  assert_field_eq perfP319AtomicSlope 1 "the P319 atomic slope claim differs"
  assert_field_eq perfP319RefSlope 1 "the P319 ref slope claim differs"
  assert_field_eq perfP319CellSlope 1 "the P319 cell slope claim differs"
  assert_field_eq perfP319ClosedLockTwelve 1 "the P319 closed-arm lock claim differs"
  assert_field_eq perfP319LiveLockFive 1 "the P319 live fast-path lock claim differs"
  assert_field_eq perfP319LeafRetained 1 "the P319 Leaf observer claim differs"
  assert_field_eq perfP319CancelWatchAbsent 1 "the P319 Task.Cancel.watch absence claim differs"
  assert_field_eq perfP319MutexNewAbsent 1 "the P319 mutex-new absence claim differs"
  assert_field_eq perfP319RejectedWatch 1 "the P319 rejected-watch alternative claim differs"
  assert_field_eq perfP319NoLockFreeClaim 1 "the P319 no-strict-lock-free claim differs"
  assert_field_eq perfP319NoLosslessClaim 1 "the P319 no-lossless claim differs"
  assert_field_eq perfP319NoWallRatio 1 "the P319 wall/ratio limit claims differ"
  assert_field_eq perfP319CancelNewDeferred 1 "the P319 deferred Task.Cancel.new claim differs"
  assert_field_eq perfP319NoApiChange 1 "the P319 no-API-change claim differs"
  assert_field_eq perfP319SectionOrder 1 "the P319 section order or existing headings differ"
  assert_field_eq perfP319ContinuationHeading 1 "the P319 continuation PERFORMANCE heading is absent or not unique"
  assert_field_eq perfP319ContinuationProvenance 1 "the P319 continuation provenance line differs"
  assert_field_eq perfP319ContinuationClosedTen 1 "the P319 continuation closed-arm lock claim differs"
  assert_field_eq perfP319ContinuationLiveDerivation 1 "the P319 continuation live slope/reduction claim differs"
  assert_field_eq perfP319ContinuationOwnerWait 1 "the P319 continuation owner-wait slope claim differs"
  assert_field_eq perfP319ContinuationResidual 1 "the P319 continuation residual claim differs"
  assert_field_eq perfP319ContinuationLimits 1 "the P319 continuation limit claims differ"
  assert_field_eq pconnP319Heading 1 "the pinned-conn P319 heading is absent or not unique"
  assert_field_eq pconnFallbackCells 1 "the pinned-conn P319 cell claim differs"
  assert_field_eq pconnClosedLockTen 1 "the pinned-conn P319 closed-arm lock claim differs"
  assert_field_eq pconnContinuationLink 1 "the pinned-conn P319 continuation link differs"
  assert_field_eq pconnLeafRetained 1 "the pinned-conn P319 Leaf claim differs"
  assert_field_eq pconnCancelNewDeferred 1 "the pinned-conn P319 deferred cancellation claim differs"
  assert_field_eq ifacePublicRowsUnchanged 1 "the interface public receive rows or default literal changed"
  assert_field_eq ifaceNoNewAwaitability 1 "the interface recvWithPinned awaitability row changed"

  # Pins, consistency and absence.
  assert_num_field_relation own11NetLineCount own11PinnedLineCount 0 \
    "OWN11 pinned line count differs from LeanIn/Runtime/Net.lean"
  assert_num_field_eq own11PinnedLineCount 10072 "OWN11 pinned line count is not 10072"
  assert_field_eq own11LineCountMatch 1 "OWN11 line-count match is not one"
  assert_field_eq own11SelfControlMatch 1 "OWN11 self-control does not use the 10072 literal"
  assert_field_eq own11DocLiteralMatch 1 "OWN11 documentation literal anchors differ"
  assert_field_eq dogfoodPinConsistent 1 "dogfood census pins are inconsistent"
  assert_field_eq lockScopePinConsistent 1 "lock SCOPE allowlist is missing a P319 path"
  assert_field_eq noStrictLockFreeInP319 1 "P319 sections contain a positive strict lock-free claim"

  printf '%s\n' "$RECORD_LINE"
  exit 0
}

# ---------------------------------------------------------------------------
# Scenario FP5 — native owner-wait slot state-machine probe
# ---------------------------------------------------------------------------
fp5_build_probe() {
  local src_tree="$1" tag="$2"
  command -v lean >/dev/null 2>&1 || setup_error "lean is not on PATH; run this script through the dev shell"
  command -v leanc >/dev/null 2>&1 || setup_error "leanc is not on PATH; run this script through the dev shell"
  local cc="${CC:-cc}"
  command -v "$cc" >/dev/null 2>&1 || setup_error "C compiler '$cc' is not on PATH"
  local inc
  inc="$(lean --print-prefix)/include"
  [ -f "$src_tree/c/pinned_cell.c" ] || setup_error "$tag tree lacks c/pinned_cell.c: $src_tree"
  [ -f "$src_tree/tests/pinned-owner-lane/OWN15-slot-probe.c" ] ||
    setup_error "$tag tree lacks the OWN15-slot-probe.c fixture"
  local cell_o="$tmp/${tag}-fp5-pinned_cell_test.o"
  local probe_o="$tmp/${tag}-fp5-probe.o"
  local exe="$tmp/${tag}-fp5-probe"
  bounded_build "$cc" -O2 -fPIC -pthread -DPINNED_CELL_TEST -I"$inc" -c \
    -o "$cell_o" "$src_tree/c/pinned_cell.c" >"$tmp/${tag}-fp5-cell.log" 2>&1 ||
    setup_error "the $tag pinned_cell.c test object did not compile" \
      "$(tail -n 30 "$tmp/${tag}-fp5-cell.log")"
  bounded_build "$cc" -O2 -fPIC -pthread -I"$inc" -c \
    -o "$probe_o" "$src_tree/tests/pinned-owner-lane/OWN15-slot-probe.c" \
    >"$tmp/${tag}-fp5-probe.log" 2>&1 ||
    setup_error "the $tag FP5 probe did not compile" \
      "$(tail -n 30 "$tmp/${tag}-fp5-probe.log")"
  bounded_build leanc -O2 -pthread -o "$exe" "$probe_o" "$cell_o" -luv \
    >"$tmp/${tag}-fp5-link.log" 2>&1 ||
    setup_error "the $tag FP5 probe did not link" \
      "$(tail -n 30 "$tmp/${tag}-fp5-link.log")"
  [ -x "$exe" ] || setup_error "the $tag FP5 probe executable was not produced"
  printf '%s' "$exe"
}

run_fp5() {
  local exe
  exe="$(fp5_build_probe "$repo_root" head)"
  timeout --kill-after=10 "$run_watchdog" "$exe" >"$tmp/fp5-record.log" 2>"$tmp/fp5-record.err"
  local rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "the FP5 probe did not finish within ${run_watchdog}s" \
      "$(tail -n 20 "$tmp/fp5-record.log" 2>/dev/null)" \
      "$(tail -n 20 "$tmp/fp5-record.err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "the FP5 probe exited $rc" \
      "$(tail -n 30 "$tmp/fp5-record.log" 2>/dev/null)" \
      "$(tail -n 30 "$tmp/fp5-record.err" 2>/dev/null)"
  fi
  load_record_file "$tmp/fp5-record.log" FP5
  if [ -n "$scratch_dir" ]; then
    mkdir -p "$scratch_dir" || setup_error "cannot create scratch retention directory: $scratch_dir"
    cp "$tmp/fp5-record.log" "$tmp/fp5-record.err" "$tmp/head-fp5-cell.log" \
      "$tmp/head-fp5-probe.log" "$tmp/head-fp5-link.log" "$scratch_dir/" ||
      setup_error "cannot retain FP5 scratch files"
  fi

  # Affirmative controls first, then deterministic state-machine fields.
  while read -r key want; do
    assert_num_field_eq "$key" "$want" "FP5 field $key"
  done <<'FP5_EXACT_EOF'
ctlPinnedCellNew 1
ctlPinnedCellQueue 1
ctlFinalizerCounter 1
probeCapacity 16
probeOobMax 1
regIdOk 1
regPhase 2
regResidual 1
regMt 1
regRc 2
regFinalizedBeforeDrop 0
cancelResult 1
cancelResidual 0
cancelPhase 0
cancelGenKept 1
cancelRcAfterCell 1
cancelFinalizedBeforeCallerDrop 0
cancelFinalizedAfterCallerDrop 1
repeatCancel 0
repeatCancelResidual 0
reuseSameSlot 1
reuseGenDelta 1
staleCommitRefused 0
staleCancelRefused 0
reusePhase 2
reuseRc 2
reuseMt 1
reuseCancelResult 1
decodeRefusedCount 8
decodeSlotUnchanged 1
decodeAfterCancelCommit 0
decodeCancelResult 1
commitOwnerResult 1
commitOwnerDepth 1
commitOwnerReady 0
commitOwnerPhase 0
commitOwnerResidual 0
commitOldFinalizedBefore 0
commitOldFinalizedAfter 1
commitNewMt 1
commitNewRc 2
commitNewFinalizedBeforeTake 0
commitRepeatResult 0
commitRepeatRc 2
commitRepeatMt 1
commitTakenCount 1
commitTakenTagMatches 1
commitSecondTakeNone 1
commitNewFinalizedDelta 1
commitForeignResult 2
commitForeignReady 1
commitForeignDepth 1
commitForeignPhase 0
commitForeignOldFinalizedDelta 1
commitForeignNewMt 1
commitForeignNewRc 2
commitForeignTakenTagMatches 1
commitForeignFinalizedDelta 1
sealResultCount 2
sealClosing 1
sealResidual 0
sealAllEmpty 1
sealReady 1
sealDepth 2
sealRepeatCount 0
sealRepeatDepth 2
sealRefuseRegister 0
sealRefusePayloadMt 0
sealRefusePayloadRc 1
sealCommitOld 0
sealCancelOld 0
sealTakenCount 2
sealTakenBothTags 1
sealThirdTakeNone 1
sealFinalizedDelta 2
fullRegistered 16
fullDistinctSlots 16
fullResidual 16
fullExtraResult 0
fullExtraMt 0
fullExtraRc 1
fullExtraFinalizedBeforeDrop 0
fullCancelAccepted 16
fullResidualAfterCancel 0
fullFinalizedAfterCancel 16
fullExtraFinalizedAfterDrop 1
fullReuseResultNonzero 1
fullReuseCancel 1
fullReuseFinalized 1
teardownLiveRegistered 2
teardownDestroyed 1
teardownClosing 1
teardownResidual 0
teardownTombstones 16
teardownFinalizedBeforeDestroy 0
teardownFinalizedAfterDestroy 2
teardownLateRegister 0
teardownLateRegisterMt 0
teardownLateRegisterRc 1
teardownLateCommit 0
teardownLateCancel 0
teardownLateSeal 0
teardownRepeatDestroyDelta 0
teardownShellDropDelta 0
shellLiveRegisterOk 1
shellDropFinalizedDelta 1
reentrantCommitClose 1
reentrantTakenNewTag 1
raceCommitWinnerCount 1
raceCommitLoserResult 0
raceCommitDepth 1
raceCommitLoserMt 0
raceCommitLoserRc 1
raceCommitTakenMatchesWinner 1
raceCommitSecondTakeNone 1
raceCommitFinalizedDelta 3
raceCancelTakenMatches 1
raceCancelRegisteredFinalizedDelta 1
raceCancelFinalizedDelta 2
raceSealRounds 64
raceSealRegisteredTotal 1024
raceSealQueueTotal 1024
raceSealTakenTotal 1024
raceSealUniqueTaken 1024
raceSealAllocatedTotal 2048
raceSealFinalizedTotal 2048
raceSealLosersUntouched 1
raceSealBadRounds 0
raceSealHangFree 1
dualSealSum 16
dualSealDepth 16
dualSealTakenCount 16
dualSealUniqueTags 16
dualSealFinalized 16
dualSealResidual 0
dualSealClosing 1
dualSealThirdTakeNone 1
stressRounds 1024
stressRefusalsUntouched 1
stressHangFree 1
FP5_EXACT_EOF

  local reg_slot
  reg_slot="$(rec_get regSlot)"
  [ "$reg_slot" -lt 16 ] ||
    assertion_failed "FP5 field regSlot is not below 16 (field regSlot=$reg_slot)"
  assert_num_field_ge regGen 1 "FP5 field regGen is below one"

  local a b c d
  a="$(rec_get raceCancelCommitResult)"
  b="$(rec_get raceCancelCancelResult)"
  [ "$((a + b))" -eq 1 ] ||
    assertion_failed "FP5 race cancel winner bits do not sum to one (commit=$a, cancel=$b)"
  assert_field_same raceCancelDepth raceCancelCommitResult \
    "FP5 race cancel depth does not match the commit winner bit"
  assert_num_field_relation raceCancelNewRc raceCancelCommitResult 1 \
    "FP5 race cancel new item rc is not one plus the commit winner bit"
  assert_field_same raceCancelNewMt raceCancelCommitResult \
    "FP5 race cancel new item MT does not match the commit winner bit"

  a="$(rec_get raceSealCommitWinsTotal)"
  b="$(rec_get raceSealSealWinsTotal)"
  [ "$((a + b))" -eq 1024 ] ||
    assertion_failed "FP5 race seal commit and seal wins do not sum to 1024 (commit=$a, seal=$b)"

  a="$(rec_get stressRegistered)"
  b="$(rec_get stressRegisterFailures)"
  [ "$((a + b))" -eq 1024 ] ||
    assertion_failed "FP5 stress registered plus register failures is not 1024 (registered=$a, failures=$b)"
  a="$(rec_get stressRegistered)"
  b="$(rec_get stressCommits)"
  c="$(rec_get stressCancels)"
  d="$(rec_get stressLeftRegistered)"
  [ "$a" -eq "$((b + c + d))" ] ||
    assertion_failed "FP5 stress registered is not commits plus cancels plus left registered (registered=$a, commits=$b, cancels=$c, left=$d)"
  assert_field_same stressSealed stressLeftRegistered \
    "FP5 stress sealed count does not match left registered"
  assert_num_field_sum stressQueued stressCommits stressSealed \
    "FP5 stress queued depth is not commits plus sealed"
  assert_field_same stressTaken stressQueued \
    "FP5 stress taken count does not match queued depth"
  assert_field_same stressUniqueTaken stressQueued \
    "FP5 stress unique taken tags do not match queued depth"
  assert_num_field_sum stressAllocated stressRounds stressCommits \
    "FP5 stress allocated count is not rounds plus commits"
  assert_field_same stressFinalized stressAllocated \
    "FP5 stress finalized count does not match allocated"
  assert_num_field_gt stressRegistered 0 "FP5 stress registered no attempts"

  printf '%s\n' "$RECORD_LINE"
  exit 0
}

# ---------------------------------------------------------------------------
# Scenario FP5-base — new-surface absence observation at base 1640384f
# ---------------------------------------------------------------------------
fp5_grep_count() {
  local file="$1" pattern="$2" n
  n="$(grep -cE -- "$pattern" "$file" 2>/dev/null || true)"
  is_nat "$n" || n=0
  printf '%s' "$n"
}

run_fp5_base() {
  command -v lean >/dev/null 2>&1 || setup_error "lean is not on PATH; run this script through the dev shell"
  command -v leanc >/dev/null 2>&1 || setup_error "leanc is not on PATH; run this script through the dev shell"
  local cc="${CC:-cc}"
  command -v "$cc" >/dev/null 2>&1 || setup_error "C compiler '$cc' is not on PATH"
  local inc
  inc="$(lean --print-prefix)/include"
  if ! git -C "$repo_root" cat-file -e "${fp5_base_commit}^{commit}" 2>/dev/null; then
    setup_error "the repository does not contain base commit $fp5_base_commit for FP5-base"
  fi
  local base="$tmp/fp5-base"
  mkdir -p "$base" || setup_error "cannot create the FP5-base extraction directory"
  git -C "$repo_root" archive "$fp5_base_commit" | tar -x -C "$base" ||
    setup_error "could not extract base revision $fp5_base_commit into $base"
  local f
  for f in c/pinned_cell.c LeanIn/Runtime/PinnedCell.lean LeanIn/Sched/Executor.lean \
      LeanIn/Runtime/Net.lean; do
    [ -f "$base/$f" ] || setup_error "the base archive lacks required file: $f"
  done

  local base_cell_o="$tmp/fp5-base-pinned_cell_test.o"
  bounded_build "$cc" -O2 -fPIC -pthread -DPINNED_CELL_TEST -I"$inc" -c \
    -o "$base_cell_o" "$base/c/pinned_cell.c" >"$tmp/fp5-base-cell.log" 2>&1 ||
    setup_error "the base pinned_cell.c test object did not compile" \
      "$(tail -n 30 "$tmp/fp5-base-cell.log")"

  local base_fail=0

  # (a) absence evidence: source search and link refusal on the same base object.
  local search_out search_rc search_lines
  search_out="$(cd "$base" && grep -rnE 'np_owner_wait_|owner_wait_|np_owner_wait_test_' \
    c/pinned_cell.c LeanIn/Runtime/PinnedCell.lean LeanIn/Sched/Executor.lean \
    LeanIn/Runtime/Net.lean 2>&1)"
  search_rc=$?
  search_lines=0
  [ -n "$search_out" ] &&
    search_lines="$(printf '%s\n' "$search_out" | wc -l | tr -d '[:space:]')"

  cat >"$tmp/fp5-absence-probe.c" <<'FP5_ABSENCE_PROBE_C'
#include <lean/lean.h>
#include <stdint.h>
extern uint64_t np_owner_wait_register(b_lean_obj_arg, lean_object *);
extern uint64_t np_owner_wait_test_capacity(void);
uint64_t (*volatile fp5_ref_register)(b_lean_obj_arg, lean_object *) = np_owner_wait_register;
uint64_t (*volatile fp5_ref_capacity)(void) = np_owner_wait_test_capacity;
int main(void) { return (fp5_ref_register == 0 || fp5_ref_capacity == 0) ? 1 : 0; }
FP5_ABSENCE_PROBE_C
  local abs_o="$tmp/fp5-absence-probe.o"
  local abs_exe="$tmp/fp5-absence-probe"
  bounded_build "$cc" -O2 -fPIC -pthread -I"$inc" -c -o "$abs_o" \
    "$tmp/fp5-absence-probe.c" >"$tmp/fp5-absence-probe-compile.log" 2>&1 ||
    setup_error "the FP5 absence probe did not compile" \
      "$(tail -n 30 "$tmp/fp5-absence-probe-compile.log")"
  bounded_build leanc -O2 -pthread -o "$abs_exe" "$abs_o" "$base_cell_o" -luv \
    >"$tmp/fp5-absence-link.log" 2>&1
  local abs_link_rc=$?
  local undef_register=0 undef_capacity=0 link_refused=0
  if grep -Eqi 'undefined' "$tmp/fp5-absence-link.log"; then
    grep -q 'np_owner_wait_register' "$tmp/fp5-absence-link.log" && undef_register=1
    grep -q 'np_owner_wait_test_capacity' "$tmp/fp5-absence-link.log" && undef_capacity=1
  fi
  if [ "$abs_link_rc" -ne 0 ] && [ "$undef_register" -eq 1 ] && [ "$undef_capacity" -eq 1 ]; then
    link_refused=1
  fi
  printf 'base|rev=%s|role=absence-evidence|searchRc=%s|searchLines=%s|linkRc=%s|linkRefused=%s|undefinedRegister=%s|undefinedCapacity=%s|done=1\n' \
    "$fp5_base_short" "$search_rc" "$search_lines" "$abs_link_rc" "$link_refused" \
    "$undef_register" "$undef_capacity"
  if [ "$search_rc" -ne 1 ] || [ "$search_lines" -ne 0 ] || [ "$abs_link_rc" -eq 0 ] ||
      [ "$link_refused" -ne 1 ]; then
    base_fail=1
  fi

  # (b) detector-validity control on the same grep and compile/link/run invocation shape.
  local c_new lean_new lean_pc exec_pc net_env net_onstop
  c_new="$(fp5_grep_count "$base/c/pinned_cell.c" 'NP_CELL\(new\)')"
  lean_new="$(fp5_grep_count "$base/LeanIn/Runtime/PinnedCell.lean" 'np_pinned_cell_new')"
  lean_pc="$(fp5_grep_count "$base/LeanIn/Runtime/PinnedCell.lean" 'PinnedCell')"
  exec_pc="$(fp5_grep_count "$base/LeanIn/Sched/Executor.lean" 'PinnedCell')"
  net_env="$(fp5_grep_count "$base/LeanIn/Runtime/Net.lean" 'PinnedEnv')"
  net_onstop="$(fp5_grep_count "$base/LeanIn/Runtime/Net.lean" 'onStopItem')"

  cat >"$tmp/fp5-control-probe.c" <<'FP5_CONTROL_PROBE_C'
#include <lean/lean.h>
extern void lean_initialize_runtime_module(void);
extern lean_object *np_pinned_cell_new(void);
extern lean_object *np_pinned_cell_destroy(b_lean_obj_arg);
int main(void) {
  lean_initialize_runtime_module();
  lean_object *r = np_pinned_cell_new();
  if (r == 0 || lean_is_scalar(r) || !lean_io_result_is_ok(r)) {
    if (r != 0) lean_dec(r);
    return 1;
  }
  lean_object *cell = (lean_object *)lean_io_result_take_value(r);
  (void)np_pinned_cell_destroy(cell);
  lean_dec(cell);
  return 0;
}
FP5_CONTROL_PROBE_C
  local ctl_o="$tmp/fp5-control-probe.o"
  local ctl_exe="$tmp/fp5-control-probe"
  local ctl_compile_rc=0 ctl_link_rc=127 ctl_run_rc=127
  bounded_build "$cc" -O2 -fPIC -pthread -I"$inc" -c -o "$ctl_o" \
    "$tmp/fp5-control-probe.c" >"$tmp/fp5-control-compile.log" 2>&1
  ctl_compile_rc=$?
  if [ "$ctl_compile_rc" -ne 0 ]; then
    setup_error "the FP5 control probe did not compile" \
      "$(tail -n 30 "$tmp/fp5-control-compile.log")"
  fi
  bounded_build leanc -O2 -pthread -o "$ctl_exe" "$ctl_o" "$base_cell_o" -luv \
    >"$tmp/fp5-control-link.log" 2>&1
  ctl_link_rc=$?
  if [ "$ctl_link_rc" -eq 0 ] && [ -x "$ctl_exe" ]; then
    timeout --kill-after=10 "$run_watchdog" "$ctl_exe" \
      >"$tmp/fp5-control-run.log" 2>"$tmp/fp5-control-run.err"
    ctl_run_rc=$?
    if [ "$ctl_run_rc" -eq 124 ] || [ "$ctl_run_rc" -eq 137 ]; then
      setup_error "the FP5 control probe did not finish within ${run_watchdog}s" \
        "$(tail -n 20 "$tmp/fp5-control-run.err" 2>/dev/null)"
    fi
  fi
  printf 'base|rev=%s|role=detector-validity-control|cPinnedCellNewMatches=%s|leanPinnedCellNewMatches=%s|leanPinnedCellMatches=%s|executorPinnedCellMatches=%s|netPinnedEnvMatches=%s|netOnStopItemMatches=%s|controlCompileRc=%s|controlLinkRc=%s|controlRunRc=%s|done=1\n' \
    "$fp5_base_short" "$c_new" "$lean_new" "$lean_pc" "$exec_pc" "$net_env" "$net_onstop" \
    "$ctl_compile_rc" "$ctl_link_rc" "$ctl_run_rc"
  if [ "$c_new" -lt 1 ] || [ "$lean_new" -lt 1 ] || [ "$lean_pc" -lt 1 ] ||
      [ "$exec_pc" -lt 1 ] || [ "$net_env" -lt 1 ] || [ "$net_onstop" -lt 1 ] ||
      [ "$ctl_compile_rc" -ne 0 ] || [ "$ctl_link_rc" -ne 0 ] || [ "$ctl_run_rc" -ne 0 ]; then
    base_fail=1
  fi

  # (c) equivalent exposure under other names and zero owner-wait slot-table exposure.
  local c_new_eq c_push_owner c_push_after c_take c_close c_destroy
  local lean_ops exec_onstop exec_commit
  c_new_eq="$c_new"
  c_push_owner="$(fp5_grep_count "$base/c/pinned_cell.c" 'NP_CELL\(push_owner\)')"
  c_push_after="$(fp5_grep_count "$base/c/pinned_cell.c" 'NP_CELL\(push_after_close\)')"
  c_take="$(fp5_grep_count "$base/c/pinned_cell.c" 'NP_CELL\(take\)')"
  c_close="$(fp5_grep_count "$base/c/pinned_cell.c" 'NP_CELL\(close\)')"
  c_destroy="$(fp5_grep_count "$base/c/pinned_cell.c" 'NP_CELL\(destroy\)')"
  lean_ops="$(fp5_grep_count "$base/LeanIn/Runtime/PinnedCell.lean" 'np_pinned_cell_')"
  exec_onstop="$(fp5_grep_count "$base/LeanIn/Sched/Executor.lean" 'onStopItem')"
  exec_commit="$(fp5_grep_count "$base/LeanIn/Sched/Executor.lean" 'commitStopItemCore')"
  local exp_out exp_count=0
  exp_out="$(cd "$base" && grep -rEin 'owner_?wait|ownerWait|OwnerWait|wait_?slot|WaitSlot|waitSlot|wait_?table|WaitTable' \
    c/pinned_cell.c LeanIn/Runtime/PinnedCell.lean LeanIn/Sched/Executor.lean \
    LeanIn/Runtime/Net.lean 2>&1 || true)"
  [ -n "$exp_out" ] &&
    exp_count="$(printf '%s\n' "$exp_out" | wc -l | tr -d '[:space:]')"
  is_nat "$exp_count" || exp_count=0
  local eq_boundary=0
  if [ "$c_new_eq" -ge 1 ] && [ "$c_push_owner" -ge 1 ] && [ "$c_push_after" -ge 1 ] &&
      [ "$c_take" -ge 1 ] && [ "$c_close" -ge 1 ] && [ "$c_destroy" -ge 1 ] &&
      [ "$lean_ops" -ge 1 ] && [ "$exec_onstop" -ge 1 ] && [ "$exec_commit" -ge 1 ] &&
      [ "$net_env" -ge 1 ] && [ "$net_onstop" -ge 1 ] && [ "$exp_count" -eq 0 ]; then
    eq_boundary=1
  fi
  printf 'base|rev=%s|role=equivalent-exposure|cNewMatches=%s|cPushOwnerMatches=%s|cPushAfterCloseMatches=%s|cTakeMatches=%s|cCloseMatches=%s|cDestroyMatches=%s|leanPinnedCellOpsMatches=%s|executorOnStopItemMatches=%s|executorCommitStopItemCoreMatches=%s|netPinnedEnvMatches=%s|netOnStopItemMatches=%s|slotWaitTableExposureCount=%s|equivalentBoundary=%s|done=1\n' \
    "$fp5_base_short" "$c_new_eq" "$c_push_owner" "$c_push_after" "$c_take" "$c_close" \
    "$c_destroy" "$lean_ops" "$exec_onstop" "$exec_commit" "$net_env" "$net_onstop" \
    "$exp_count" "$eq_boundary"
  if [ "$eq_boundary" -ne 1 ]; then
    base_fail=1
  fi

  if [ -n "$scratch_dir" ]; then
    mkdir -p "$scratch_dir" || setup_error "cannot create scratch retention directory: $scratch_dir"
    cp "$tmp/fp5-base-cell.log" "$tmp/fp5-absence-link.log" "$tmp/fp5-control-link.log" \
      "$scratch_dir/" 2>/dev/null || true
  fi
  exit "$base_fail"
}

# ---------------------------------------------------------------------------
# Scenario FP6 — sequential empty-buffer fallback behavior, lock reduction and residual
# ---------------------------------------------------------------------------
run_fp6() {
  local head_tree="$repo_root"
  local fp6_base_tree
  resolve_fp6_base_tree
  prepare_tree "$head_tree" head
  prepare_tree "$fp6_base_tree" base
  cg_build_queries "$cg_queries"
  run_callgrind_live_measure "$tmp/base-caller" base-live 0 baseLive0
  run_callgrind_live_measure "$tmp/base-caller" base-live 1 baseLive1
  run_callgrind_live_measure "$tmp/head-caller" head-live 0 headLive0
  run_callgrind_live_measure "$tmp/head-caller" head-live 1 headLive1
  run_callgrind_measure "$tmp/base-caller" base-closed 0 baseClosed0
  run_callgrind_measure "$tmp/base-caller" base-closed 1 baseClosed1
  run_callgrind_measure "$tmp/head-caller" head-closed 0 headClosed0
  run_callgrind_measure "$tmp/head-caller" head-closed 1 headClosed1

  local live_fb closed_fb
  live_fb=$((LIVE_RECEIVES_BY_TAG[headLive1] - LIVE_RECEIVES_BY_TAG[headLive0]))
  closed_fb=$((MEASURE_FALLBACKS_BY_TAG[headClosed1] - MEASURE_FALLBACKS_BY_TAG[headClosed0]))

  local base_live_lock head_live_lock base_live_leaf_watch head_live_leaf_watch
  local base_live_leaf_unwatch head_live_leaf_unwatch
  local base_live_cancel_watch head_live_cancel_watch
  local base_live_mutex_new head_live_mutex_new
  local base_live_ow_reg head_live_ow_reg base_live_ow_commit head_live_ow_commit
  local base_live_seal head_live_seal
  local base_closed_lock head_closed_lock
  local base_closed_leaf_watch head_closed_leaf_watch
  local base_closed_leaf_unwatch head_closed_leaf_unwatch
  local base_closed_cancel_watch head_closed_cancel_watch
  local base_closed_mutex_new head_closed_mutex_new
  local base_closed_ow_reg head_closed_ow_reg base_closed_ow_commit head_closed_ow_commit
  local v0 v1

  cg_get "${CG_OUT[baseLive0]}" lean_io_basemutex_lock; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseLive1]}" lean_io_basemutex_lock; v1="$CG_VALUE"
  base_live_lock=$((v1 - v0))
  cg_get "${CG_OUT[headLive0]}" lean_io_basemutex_lock; v0="$CG_VALUE"
  cg_get "${CG_OUT[headLive1]}" lean_io_basemutex_lock; v1="$CG_VALUE"
  head_live_lock=$((v1 - v0))

  cg_get "${CG_OUT[baseLive0]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseLive1]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; v1="$CG_VALUE"
  base_live_leaf_watch=$((v1 - v0))
  cg_get "${CG_OUT[headLive0]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; v0="$CG_VALUE"
  cg_get "${CG_OUT[headLive1]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; v1="$CG_VALUE"
  head_live_leaf_watch=$((v1 - v0))

  cg_get "${CG_OUT[baseLive0]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseLive1]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; v1="$CG_VALUE"
  base_live_leaf_unwatch=$((v1 - v0))
  cg_get "${CG_OUT[headLive0]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; v0="$CG_VALUE"
  cg_get "${CG_OUT[headLive1]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; v1="$CG_VALUE"
  head_live_leaf_unwatch=$((v1 - v0))

  cg_get "${CG_OUT[baseLive0]}" lp_leanin_LeanIn_Task_Cancel_watch; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseLive1]}" lp_leanin_LeanIn_Task_Cancel_watch; v1="$CG_VALUE"
  base_live_cancel_watch=$((v1 - v0))
  cg_get "${CG_OUT[headLive0]}" lp_leanin_LeanIn_Task_Cancel_watch; v0="$CG_VALUE"
  cg_get "${CG_OUT[headLive1]}" lp_leanin_LeanIn_Task_Cancel_watch; v1="$CG_VALUE"
  head_live_cancel_watch=$((v1 - v0))

  cg_mutex_new_total "${CG_OUT[baseLive0]}"; v0="$CG_VALUE"
  cg_mutex_new_total "${CG_OUT[baseLive1]}"; v1="$CG_VALUE"
  base_live_mutex_new=$((v1 - v0))
  cg_mutex_new_total "${CG_OUT[headLive0]}"; v0="$CG_VALUE"
  cg_mutex_new_total "${CG_OUT[headLive1]}"; v1="$CG_VALUE"
  head_live_mutex_new=$((v1 - v0))

  cg_get "${CG_OUT[baseLive0]}" np_owner_wait_register; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseLive1]}" np_owner_wait_register; v1="$CG_VALUE"
  base_live_ow_reg=$((v1 - v0))
  cg_get "${CG_OUT[headLive0]}" np_owner_wait_register; v0="$CG_VALUE"
  cg_get "${CG_OUT[headLive1]}" np_owner_wait_register; v1="$CG_VALUE"
  head_live_ow_reg=$((v1 - v0))

  cg_get "${CG_OUT[baseLive0]}" np_owner_wait_commit; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseLive1]}" np_owner_wait_commit; v1="$CG_VALUE"
  base_live_ow_commit=$((v1 - v0))
  cg_get "${CG_OUT[headLive0]}" np_owner_wait_commit; v0="$CG_VALUE"
  cg_get "${CG_OUT[headLive1]}" np_owner_wait_commit; v1="$CG_VALUE"
  head_live_ow_commit=$((v1 - v0))

  cg_get "${CG_OUT[baseLive1]}" np_owner_wait_seal; base_live_seal="$CG_VALUE"
  cg_get "${CG_OUT[headLive1]}" np_owner_wait_seal; head_live_seal="$CG_VALUE"

  cg_get "${CG_OUT[baseClosed0]}" lean_io_basemutex_lock; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseClosed1]}" lean_io_basemutex_lock; v1="$CG_VALUE"
  base_closed_lock=$((v1 - v0))
  cg_get "${CG_OUT[headClosed0]}" lean_io_basemutex_lock; v0="$CG_VALUE"
  cg_get "${CG_OUT[headClosed1]}" lean_io_basemutex_lock; v1="$CG_VALUE"
  head_closed_lock=$((v1 - v0))

  cg_get "${CG_OUT[baseClosed0]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseClosed1]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; v1="$CG_VALUE"
  base_closed_leaf_watch=$((v1 - v0))
  cg_get "${CG_OUT[headClosed0]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; v0="$CG_VALUE"
  cg_get "${CG_OUT[headClosed1]}" lp_leanin_LeanIn_Runtime_Leaf_watchCancel; v1="$CG_VALUE"
  head_closed_leaf_watch=$((v1 - v0))

  cg_get "${CG_OUT[baseClosed0]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseClosed1]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; v1="$CG_VALUE"
  base_closed_leaf_unwatch=$((v1 - v0))
  cg_get "${CG_OUT[headClosed0]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; v0="$CG_VALUE"
  cg_get "${CG_OUT[headClosed1]}" lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel; v1="$CG_VALUE"
  head_closed_leaf_unwatch=$((v1 - v0))

  cg_get "${CG_OUT[baseClosed0]}" lp_leanin_LeanIn_Task_Cancel_watch; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseClosed1]}" lp_leanin_LeanIn_Task_Cancel_watch; v1="$CG_VALUE"
  base_closed_cancel_watch=$((v1 - v0))
  cg_get "${CG_OUT[headClosed0]}" lp_leanin_LeanIn_Task_Cancel_watch; v0="$CG_VALUE"
  cg_get "${CG_OUT[headClosed1]}" lp_leanin_LeanIn_Task_Cancel_watch; v1="$CG_VALUE"
  head_closed_cancel_watch=$((v1 - v0))

  cg_mutex_new_total "${CG_OUT[baseClosed0]}"; v0="$CG_VALUE"
  cg_mutex_new_total "${CG_OUT[baseClosed1]}"; v1="$CG_VALUE"
  base_closed_mutex_new=$((v1 - v0))
  cg_mutex_new_total "${CG_OUT[headClosed0]}"; v0="$CG_VALUE"
  cg_mutex_new_total "${CG_OUT[headClosed1]}"; v1="$CG_VALUE"
  head_closed_mutex_new=$((v1 - v0))

  cg_get "${CG_OUT[baseClosed0]}" np_owner_wait_register; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseClosed1]}" np_owner_wait_register; v1="$CG_VALUE"
  base_closed_ow_reg=$((v1 - v0))
  cg_get "${CG_OUT[headClosed0]}" np_owner_wait_register; v0="$CG_VALUE"
  cg_get "${CG_OUT[headClosed1]}" np_owner_wait_register; v1="$CG_VALUE"
  head_closed_ow_reg=$((v1 - v0))

  cg_get "${CG_OUT[baseClosed0]}" np_owner_wait_commit; v0="$CG_VALUE"
  cg_get "${CG_OUT[baseClosed1]}" np_owner_wait_commit; v1="$CG_VALUE"
  base_closed_ow_commit=$((v1 - v0))
  cg_get "${CG_OUT[headClosed0]}" np_owner_wait_commit; v0="$CG_VALUE"
  cg_get "${CG_OUT[headClosed1]}" np_owner_wait_commit; v1="$CG_VALUE"
  head_closed_ow_commit=$((v1 - v0))

  timeout --kill-after=10 "$run_watchdog" "$tmp/head-caller" FP6 \
    "$live_fb" "$closed_fb" \
    "$base_live_lock" "$head_live_lock" \
    "$head_live_leaf_watch" "$head_live_leaf_unwatch" "$head_live_cancel_watch" \
    "$head_live_mutex_new" \
    "$base_live_ow_reg" "$head_live_ow_reg" \
    "$base_live_ow_commit" "$head_live_ow_commit" \
    "$base_live_seal" "$head_live_seal" \
    "$base_closed_lock" "$head_closed_lock" \
    "$head_closed_leaf_watch" "$head_closed_leaf_unwatch" "$head_closed_cancel_watch" \
    "$head_closed_mutex_new" \
    "$base_closed_ow_reg" "$head_closed_ow_reg" \
    "$base_closed_ow_commit" "$head_closed_ow_commit" \
    >"$tmp/fp6-caller.log" 2>"$tmp/fp6-caller.err"
  local rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "the FP6 behavior caller did not finish within ${run_watchdog}s" \
      "$(tail -n 20 "$tmp/fp6-caller.log" 2>/dev/null)" \
      "$(tail -n 20 "$tmp/fp6-caller.err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "the FP6 behavior caller exited $rc" \
      "$(tail -n 30 "$tmp/fp6-caller.log" 2>/dev/null)" \
      "$(tail -n 30 "$tmp/fp6-caller.err" 2>/dev/null)"
  fi
  load_record_file "$tmp/fp6-caller.log" FP6

  # Affirmative controls and behavior first.
  assert_num_field_gt ownerTid 0 "FP6 ownerTid is not positive"
  assert_field_eq liveClass data "FP6 live receive did not complete as data"
  assert_field_eq liveHex 6c6976652d6f6b21 "FP6 live receive hex differs from live-ok!"
  assert_num_field_eq liveLen 8 "FP6 live receive length is not eight"
  assert_num_field_eq liveCount 1 "FP6 live receive did not settle exactly once"
  assert_field_same liveTid ownerTid "FP6 live receive did not resume on the owner thread"
  assert_field_eq lateHex 6c61746521 "FP6 late receive hex differs from late!"
  assert_num_field_eq lateLen 5 "FP6 late receive length is not five"
  assert_num_field_eq lateCount 1 "FP6 late receive was not returned exactly once"
  assert_field_same lateTid ownerTid "FP6 late receive did not resume on the owner thread"
  assert_field_eq splitFirstHex 3031323334353637 "FP6 split first hex differs from 01234567"
  assert_num_field_eq splitFirstLen 8 "FP6 split first length is not eight"
  assert_field_eq splitRestHex 38396162636465666768696a "FP6 split remainder hex differs from 89abcdefghij"
  assert_num_field_eq splitRestLen 12 "FP6 split remainder length is not twelve"
  assert_num_field_eq splitFirstCount 1 "FP6 split first call did not settle once"
  assert_num_field_eq splitRestCount 1 "FP6 split remainder call did not settle once"
  assert_field_eq cancelClass error "FP6 parked cancellation did not complete as error"
  assert_field_eq cancelErrKind cancelled "FP6 parked cancellation error is not cancelled"
  assert_num_field_eq cancelCount 1 "FP6 parked cancellation did not settle exactly once"
  assert_num_field_eq cancelAfterLate 1 "FP6 late peer data changed the parked cancellation count"
  assert_field_same cancelTid ownerTid "FP6 parked cancellation did not resume on the owner thread"
  assert_field_eq closeClass error "FP6 owner close did not complete as error"
  assert_field_eq closeErrKind closed "FP6 owner close error is not closed"
  assert_num_field_eq closeCount 1 "FP6 owner close did not settle exactly once"
  assert_num_field_eq closeAfterLate 1 "FP6 late peer data changed the owner close count"
  assert_field_same closeTid ownerTid "FP6 owner close did not resume on the owner thread"
  assert_field_eq firstWinClass data "FP6 read-vs-close did not complete as data"
  assert_field_eq firstWinHex 66697273742d77696e "FP6 first-win hex differs from first-win"
  assert_num_field_eq firstWinLen 9 "FP6 first-win length is not nine"
  assert_num_field_eq firstWinCount 1 "FP6 first-win read did not settle exactly once"
  assert_num_field_eq firstWinAfterClose 1 "FP6 owner stop produced a second settlement after the read win"
  assert_field_eq withqClass data "FP6 recvWith? control did not complete as data"
  assert_field_eq withqHex 77697468712d6f6b "FP6 recvWith? control hex differs from withq-ok"
  assert_num_field_eq withqLen 8 "FP6 recvWith? control length is not eight"
  assert_num_field_eq withqCount 1 "FP6 recvWith? control did not settle exactly once"
  assert_field_same withqTid ownerTid "FP6 recvWith? control did not resume on the owner thread"
  assert_field_eq postStopClass error "FP6 post-stop receive did not complete as error"
  assert_field_eq postStopErrKind cancelled "FP6 post-stop receive error is not cancelled"
  assert_num_field_eq postStopCount 1 "FP6 post-stop receive did not settle exactly once"
  assert_num_field_eq postStopStopping 1 "FP6 post-stop stopping control is not one"
  assert_field_same postStopTid ownerTid "FP6 post-stop receive did not resume on the owner thread"

  # Measurement last, so the base observation fails at these assertions.
  assert_num_field_eq liveFallbackCount 1 "FP6 live fallback count is not one"
  assert_num_field_eq closedFallbackCount 1 "FP6 closed fallback count is not one"
  assert_num_field_eq baseLiveLockDelta 8 "FP6 base live lock delta is not eight"
  assert_num_field_eq headLiveLockDelta 6 "FP6 head live lock delta is not six"
  assert_num_field_relation headLiveLockDelta baseLiveLockDelta -2 \
    "FP6 head live lock delta is not base minus two"
  assert_num_field_eq headLiveLeafWatchDelta 1 "FP6 head live Leaf.watchCancel slope is not one"
  assert_num_field_eq headLiveLeafUnwatchDelta 1 "FP6 head live Leaf.unwatchCancel slope is not one"
  assert_num_field_eq headLiveCancelWatchDelta 0 "FP6 head live Task.Cancel.watch slope is not zero"
  assert_num_field_eq headLiveMutexNewDelta 0 "FP6 head live mutex/condvar slope is not zero"
  assert_num_field_eq baseLiveOwnerWaitRegisterDelta 0 \
    "FP6 base live np_owner_wait_register slope is not zero"
  assert_num_field_eq headLiveOwnerWaitRegisterDelta 1 \
    "FP6 head live np_owner_wait_register slope is not one"
  assert_num_field_eq baseLiveOwnerWaitCommitDelta 0 \
    "FP6 base live np_owner_wait_commit slope is not zero"
  assert_num_field_eq headLiveOwnerWaitCommitDelta 1 \
    "FP6 head live np_owner_wait_commit slope is not one"
  assert_num_field_eq baseLiveOwnerWaitSealTotal 0 \
    "FP6 base live np_owner_wait_seal total is not zero"
  assert_num_field_eq headLiveOwnerWaitSealTotal 1 \
    "FP6 head live np_owner_wait_seal total is not one"
  assert_num_field_eq baseClosedLockDelta 12 "FP6 base closed lock residual is not twelve"
  assert_num_field_eq headClosedLockDelta 10 "FP6 head closed lock residual is not ten"
  assert_num_field_relation headClosedLockDelta baseClosedLockDelta -2 \
    "FP6 head closed lock delta is not base minus two"
  assert_num_field_eq headClosedLeafWatchDelta 1 "FP6 head closed Leaf.watchCancel slope is not one"
  assert_num_field_eq headClosedLeafUnwatchDelta 1 "FP6 head closed Leaf.unwatchCancel slope is not one"
  assert_num_field_eq headClosedCancelWatchDelta 0 "FP6 head closed Task.Cancel.watch slope is not zero"
  assert_num_field_eq headClosedMutexNewDelta 0 "FP6 head closed mutex/condvar slope is not zero"
  assert_num_field_eq baseClosedOwnerWaitRegisterDelta 0 \
    "FP6 base closed np_owner_wait_register slope is not zero"
  assert_num_field_eq headClosedOwnerWaitRegisterDelta 1 \
    "FP6 head closed np_owner_wait_register slope is not one"
  assert_num_field_eq baseClosedOwnerWaitCommitDelta 0 \
    "FP6 base closed np_owner_wait_commit slope is not zero"
  assert_num_field_eq headClosedOwnerWaitCommitDelta 1 \
    "FP6 head closed np_owner_wait_commit slope is not one"

  printf '%s\n' "$RECORD_LINE"
  exit 0
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT
scratch_dir="${LEANIN_PINNED_RECV_FASTPATH_SCRATCH:-}"
cg_queries="$tmp/cg-queries"

record_loader_selftest
measure_loader_selftest
live_measure_loader_selftest
cg_parser_selftest

case "$scenario" in
  FP1) run_fp1 ;;
  FP2) run_fp2 ;;
  FP3) run_fp3 ;;
  FP4) run_fp4 ;;
  FP5) run_fp5 ;;
  FP5-base) run_fp5_base ;;
  FP6) run_fp6 ;;
esac

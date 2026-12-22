#!/usr/bin/env bash
#
# Documentation and campaign-record contract for the async/executor primitives surface. See
# tests/async-primitives-doc-contract.md.
#
# Usage, from the repository root:
#   bash tests/async-primitives-doc-contract.sh AP9
#   LEANIN_ROOT=<tree> bash tests/async-primitives-doc-contract.sh BASE
#
# The fixture is a pure shell text/file detector over the selected tree root (`LEANIN_ROOT` when
# set, otherwise the repository root derived from this script). It builds nothing, executes no
# repository command, reads no live clock and reaches no network or external service. Synthetic
# snippets and parser self-tests use a private temporary directory that is removed on exit.
#
# Exit status: 0 when the well-formed record matches the expected observation and all same-run
# controls hold; 1 when a well-formed observation fails its assertion; 2 on a setup error before the
# assertion (unknown selector, absent root or required file, malformed raw record, failed parser
# self-test or detector control, or a malformed observation record).

set -uo pipefail
export LC_ALL=C

script_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'async-primitives-doc-contract: SETUP ERROR: cannot locate the repository root from the script path\n' >&2
  exit 2
}
readonly script_root
readonly root="${LEANIN_ROOT:-$script_root}"

readonly scenario="${1:-}"
case "$scenario" in
  AP9 | BASE) ;;
  *)
    printf 'async-primitives-doc-contract: SETUP ERROR: usage: %s AP9|BASE\n' "$0" >&2
    exit 2
    ;;
esac

tmpdir=""
cleanup() {
  if [ -n "$tmpdir" ] && [ -d "$tmpdir" ]; then
    rm -rf -- "$tmpdir"
  fi
}
trap cleanup EXIT

setup_error() {
  printf 'async-primitives-doc-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'async-primitives-doc-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

printf 'async-primitives-doc-contract: %s root=%s\n' "$scenario" "$root" >&2
[ -d "$root" ] || setup_error "repository root does not exist: $root"

readonly FULL_COMMIT="0a295a9c66317cc1e21aa9dcf69091522dad7075"
readonly DESIGN_REL="docs/design/21-async-executor-primitives.md"
readonly PERF_REL="docs/PERFORMANCE.md"
readonly RAW_REL="bench/results/async-primitives-${FULL_COMMIT}.txt"
readonly SIDECAR_REL="bench/results/campaign-${FULL_COMMIT}.md"
readonly INTERFACE_REL="docs/interface.md"
readonly AGENTS_REL="AGENTS.md"
readonly SCRIPT_REL="bench/async-primitives.sh"
readonly DRIVER_EXISTING_REL="bench/async-primitives/ExistingBench.lean"
readonly DRIVER_NEW_REL="bench/async-primitives/NewPrimitivesBench.lean"
readonly DECISIONS_REL="docs/decisions.md"

readonly -a REQUIRED_FILES=(
  "$DESIGN_REL"
  "$PERF_REL"
  "$RAW_REL"
  "$SIDECAR_REL"
  "$INTERFACE_REL"
  "$AGENTS_REL"
  "$SCRIPT_REL"
  "$DRIVER_EXISTING_REL"
  "$DRIVER_NEW_REL"
)
readonly -a NEW_FILES=(
  "$DESIGN_REL"
  "$SCRIPT_REL"
  "$DRIVER_EXISTING_REL"
  "$DRIVER_NEW_REL"
  "$RAW_REL"
  "$SIDECAR_REL"
)

readonly -a DESIGN_PRIMITIVES=(
  Slot AwaitSlot StreamMailbox InlineStart startInlineWithCancel submitContinuation
  spawnBlockingDirect Drain.Ticket.settle waitFinished waitCarriers takeFor attemptPinned popInject
)
readonly -a DESIGN_DECISIONS=(
  PinnedConn Task.Cancel spawnShared spawnBlockingE ParkedLane "owner-lane batching" gettid
  rejected deferred custom unsupported
)
readonly -a LIMIT_EXACT_BASE=(
  "no general scheduler/progress proof claim"
  "no integrated serve-route claim"
  "AwaitSlot throughput is omitted"
)
readonly -a LIMIT_TOKENS_BASE=(
  beginStopAndDrainRehomeDeliveries
  per-submit
  "not wired into routes"
)
readonly -a LIMIT_EXACT=(
  "${LIMIT_EXACT_BASE[@]}"
  "bounded native idle-wait polling"
  "5 ms cap"
)
readonly -a LIMIT_TOKENS=(
  "${LIMIT_TOKENS_BASE[@]}"
  idleWaitMs
  drainAfterStop
  generation-scoped
  accepted-vs-cancel
  "not deterministically forced"
  "owner-poll condvar"
)
readonly -a BOUNDED_TOKENS=(
  drain-settle blocking-submit wait-finished run-carriers take-empty slot-lifecycle inline-spawn
  blocking-direct stream-mailbox slot join inline spawn-await direct spawn mailbox mpsc
)
readonly -a INTERFACE_SYMBOLS=(
  "LeanIn.Task.Slot.new"
  "LeanIn.Task.Slot.complete"
  "LeanIn.Task.Slot.value?"
  "LeanIn.Task.Slot.reset"
  "LeanIn.Task.Slot.await"
  "LeanIn.Runtime.AwaitSlot.new"
  "LeanIn.Runtime.AwaitSlot.start"
  "LeanIn.Runtime.startInline"
  "LeanIn.Runtime.startInlineWithCancel"
  "LeanIn.Runtime.BlockingPool.submitContinuation"
  "LeanIn.Runtime.spawnBlockingDirect"
  "LeanIn.Runtime.StreamMailbox.new"
  "LeanIn.Runtime.StreamMailbox.attachOwner"
  "LeanIn.Runtime.StreamMailbox.trySubmit"
  "LeanIn.Runtime.StreamMailbox.submit"
  "LeanIn.Runtime.StreamMailbox.awaitOwner"
  "LeanIn.Runtime.StreamMailbox.takeBatch"
  "LeanIn.Runtime.StreamMailbox.settle"
  "LeanIn.Runtime.StreamMailbox.sealData"
  "LeanIn.Runtime.StreamMailbox.close"
  "LeanIn.Runtime.StreamMailbox.cancel"
  "LeanIn.Runtime.StreamMailbox.destroy"
  "LeanIn.Runtime.StreamMailbox.Ticket.await"
  "LeanIn.Runtime.StreamMailbox.Ticket.value?"
  "LeanIn.Runtime.StreamMailbox.Job.complete"
)
readonly -a AGENTS_ANCHORS=(
  "tests/async-wait-contract.sh"
  "tests/await-slot-contract.sh"
  "tests/inline-start-contract.sh"
  "tests/direct-blocking-contract.sh"
  "tests/stream-mailbox-contract.sh"
  "tests/async-primitives-doc-contract.sh"
  "bench/async-primitives.sh"
)
readonly -a CLASS_TOKENS=(task-op io plumbing driver machine-op pure)

# Normalize prose whitespace to single spaces so wrapped Markdown lines still match literal anchors.
normalize_string() {
  printf '%s\n' "$1" | tr '\n\r\t' '   ' | tr -s ' '
}

normalize_file() {
  local file="$1"
  tr '\n\r\t' '   ' < "$file" | tr -s ' '
}

contains_exact() {
  local hay="$1" needle="$2"
  [[ "$hay" == *"$needle"* ]]
}

contains_ci() {
  local hay="${1,,}" needle="${2,,}"
  [[ "$hay" == *"$needle"* ]]
}

check_text_ci_group() {
  local hay="$1" tok
  shift
  for tok in "$@"; do
    contains_ci "$hay" "$tok" || return 1
  done
  return 0
}

check_text_exact_group() {
  local hay="$1" tok
  shift
  for tok in "$@"; do
    contains_exact "$hay" "$tok" || return 1
  done
  return 0
}

check_limit_group() {
  local hay="$1" phrase tok
  for phrase in "${LIMIT_EXACT[@]}"; do
    contains_exact "$hay" "$phrase" || return 1
  done
  for tok in "${LIMIT_TOKENS[@]}"; do
    contains_ci "$hay" "$tok" || return 1
  done
  return 0
}

check_sidecar_limit_group() {
  local hay="$1" phrase tok
  for phrase in "${LIMIT_EXACT_BASE[@]}"; do
    contains_exact "$hay" "$phrase" || return 1
  done
  for tok in "${LIMIT_TOKENS_BASE[@]}"; do
    contains_ci "$hay" "$tok" || return 1
  done
  return 0
}

report_missing_ci() {
  local label="$1" hay="$2" tok
  shift 2
  for tok in "$@"; do
    if ! contains_ci "$hay" "$tok"; then
      printf 'async-primitives-doc-contract: %s missing anchor: %s\n' "$label" "$tok" >&2
    fi
  done
}

report_missing_exact() {
  local label="$1" hay="$2" tok
  shift 2
  for tok in "$@"; do
    if ! contains_exact "$hay" "$tok"; then
      printf 'async-primitives-doc-contract: %s missing anchor: %s\n' "$label" "$tok" >&2
    fi
  done
}

repeat_token_ok() {
  local hay="$1" alias_documented="$2"
  if contains_exact "$hay" "--repeat 3"; then
    return 0
  fi
  if [ "$alias_documented" -eq 1 ] && contains_exact "$hay" "--repeats 3"; then
    return 0
  fi
  return 1
}

check_perf_provenance() {
  local hay="$1" alias_documented="$2"
  contains_exact "$hay" "$FULL_COMMIT" || return 1
  [[ "$hay" =~ 2026-[0-9]{2}-[0-9]{2} ]] || return 1
  contains_exact "$hay" "Ryzen 9 7950X3D" || return 1
  contains_exact "$hay" "6.18.68" || return 1
  contains_exact "$hay" "0-31" || return 1
  contains_exact "$hay" "bench/async-primitives.sh" || return 1
  contains_exact "$hay" "--scenario all" || return 1
  repeat_token_ok "$hay" "$alias_documented" || return 1
  contains_exact "$hay" "$RAW_REL" || return 1
  contains_exact "$hay" "$SIDECAR_REL" || return 1
  contains_ci "$hay" "load" || return 1
  return 0
}

check_perf_limits() {
  local hay="$1"
  check_limit_group "$hay" || return 1
  contains_ci "$hay" "noisy" || return 1
  contains_ci "$hay" "take-empty" || return 1
  return 0
}

check_sidecar_text() {
  local hay="$1" alias_documented="$2"
  contains_exact "$hay" "$FULL_COMMIT" || return 1
  [[ "$hay" =~ 2026-[0-9]{2}-[0-9]{2} ]] || return 1
  contains_exact "$hay" "Ryzen 9 7950X3D" || return 1
  contains_exact "$hay" "6.18.68" || return 1
  contains_exact "$hay" "0-31" || return 1
  contains_exact "$hay" "bench/async-primitives.sh" || return 1
  contains_exact "$hay" "--scenario all" || return 1
  repeat_token_ok "$hay" "$alias_documented" || return 1
  contains_exact "$hay" "$RAW_REL" || return 1
  contains_ci "$hay" "load" || return 1
  check_text_ci_group "$hay" "${BOUNDED_TOKENS[@]}" || return 1
  check_sidecar_limit_group "$hay" || return 1
  contains_ci "$hay" "noisy" || return 1
  contains_ci "$hay" "take-empty" || return 1
  return 0
}

line_has_class_token() {
  local line_lc="${1,,}" cls_lc="${2,,}" re
  re="(^|[^a-z0-9_-])${cls_lc}([^a-z0-9_-]|$)"
  [[ "$line_lc" =~ $re ]]
}

line_has_any_class() {
  local line="$1" cls
  for cls in "${CLASS_TOKENS[@]}"; do
    line_has_class_token "$line" "$cls" && return 0
  done
  return 1
}

interface_matches_file() {
  local file="$1"
  shift
  local -a syms=("$@")
  local -a seen=()
  local i line count=0
  for i in "${!syms[@]}"; do seen[i]=0; done
  while IFS= read -r line || [ -n "$line" ]; do
    for i in "${!syms[@]}"; do
      [ "${seen[$i]}" -eq 0 ] || continue
      if [[ "$line" == *"${syms[$i]}"* ]] && line_has_any_class "$line"; then
        seen[i]=1
      fi
    done
  done < "$file"
  for i in "${!seen[@]}"; do
    [ "${seen[$i]}" -eq 1 ] && count=$((count + 1))
  done
  printf '%d\n' "$count"
}

interface_row_present_file() {
  local file="$1" sym="$2" cls="$3" line
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == *"$sym"* ]] && line_has_class_token "$line" "$cls"; then
      return 0
    fi
  done < "$file"
  return 1
}

no_new_d_entry_ok() {
  local file="$1"
  grep -Eq '\bD40\b' "$file" || return 1
  grep -Eq '\bD41\b' "$file" || return 1
  if grep -Eq '\bD(4[3-9]|[5-9][0-9]|[0-9]{3,})\b' "$file"; then
    return 1
  fi
  return 0
}

has_stale_driver_name() {
  local text="$1"
  contains_exact "$text" "NewBench.lean"
}

script_has_token() {
  local hay="$1" tok="$2"
  if [ "$tok" = "run-carriers" ]; then
    contains_ci "$hay" "run-carriers" || contains_ci "$hay" "runCarriers"
  else
    contains_ci "$hay" "$tok"
  fi
}

check_bench_script_text() {
  local hay="$1" tok
  for tok in "${BOUNDED_TOKENS[@]}"; do
    script_has_token "$hay" "$tok" || return 1
  done
  contains_exact "$hay" "ExistingBench.lean" || return 1
  contains_exact "$hay" "NewPrimitivesBench.lean" || return 1
  contains_ci "$hay" "arm" || return 1
  contains_exact "$hay" "--arm" || return 1
  return 0
}

# field <record> <key> — the record's single nonempty `key=` value; fails when absent or repeated.
field() {
  local rec="$1" key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

record_is() {
  local body="$1"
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
  done < <(printf '%s\n' "$body" | tr '|' '\n')
  [ "$n" -eq "${#want[@]}" ]
}

record_shape_ok() {
  local rec="$1" head="$2"
  shift 2
  [ "${rec%%|*}" = "$head" ] || return 1
  [ "$rec" != "$head" ] || return 1
  record_is "${rec#*|}" "$@"
}

validate_ap9_record() {
  local rec="$1"
  local -a keys=(case files designPrimitives designDecisions designLimits performanceHeading
    performanceProvenance performanceArms performanceLimits rawRecords rawGrammar rawCommit sidecar
    interfaceRows agents benchScript noNewDEntry affirmative nearMiss)
  record_shape_ok "$rec" "record:asyncprimitivesdoc" "${keys[@]}" || return 1
  [ "$(field "$rec" case)" = "AP9" ] || return 1
  is_nat "$(field "$rec" files)" || return 1
  is_nat "$(field "$rec" rawRecords)" || return 1
  is_nat "$(field "$rec" interfaceRows)" || return 1
  local key
  for key in designPrimitives designDecisions designLimits performanceHeading performanceProvenance \
    performanceArms performanceLimits rawGrammar rawCommit sidecar agents benchScript noNewDEntry; do
    case "$(field "$rec" "$key")" in
      ok | missing) ;;
      *) return 1 ;;
    esac
  done
  case "$(field "$rec" affirmative)" in
    yes | no) ;;
    *) return 1 ;;
  esac
  case "$(field "$rec" nearMiss)" in
    rejected | accepted) ;;
    *) return 1 ;;
  esac
  return 0
}

validate_base_record() {
  local rec="$1"
  local -a keys=(case absentFiles absentInterfaceRows absentPerformanceHeading absentAgentsAnchors
    controlFilesPresent controlInterfaceRowPresent controlPerformanceHeadingPresent controlD40Present)
  record_shape_ok "$rec" "record:asyncprimitivesdocbase" "${keys[@]}" || return 1
  [ "$(field "$rec" case)" = "BASE" ] || return 1
  local key
  for key in absentFiles absentInterfaceRows absentAgentsAnchors controlFilesPresent; do
    is_nat "$(field "$rec" "$key")" || return 1
  done
  for key in absentPerformanceHeading controlInterfaceRowPresent controlPerformanceHeadingPresent \
    controlD40Present; do
    case "$(field "$rec" "$key")" in
      yes | no) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

self_test_record_parser() {
  local ap9_canonical="record:asyncprimitivesdoc|case=AP9|files=9|designPrimitives=ok|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected"
  local base_canonical="record:asyncprimitivesdocbase|case=BASE|absentFiles=6|absentInterfaceRows=25|absentPerformanceHeading=yes|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes|controlD40Present=yes"
  validate_ap9_record "$ap9_canonical" ||
    setup_error "record parser self-test: canonical AP9 record was rejected" "record: $ap9_canonical"
  validate_base_record "$base_canonical" ||
    setup_error "record parser self-test: canonical BASE record was rejected" "record: $base_canonical"

  local bad
  for bad in \
    "record:asyncprimitivesdoc|case=AP9|files=9|designPrimitives=ok|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes" \
    "record:asyncprimitivesdoc|case=AP9|files=9|designDecisions=ok|designPrimitives=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected" \
    "record:asyncprimitivesdoc|case=AP9|files=9|files=9|designPrimitives=ok|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected" \
    "record:asyncprimitivesdoc|case=AP9|files=|designPrimitives=ok|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected" \
    "record:asyncprimitivesdoc|case=AP9|files=9|designPrimitives=maybe|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected" \
    "record:asyncprimitivesdoc|case=AP9|files=9|designPrimitives=ok|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected|" \
    "record:other|case=AP9|files=9|designPrimitives=ok|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected"; do
    if validate_ap9_record "$bad"; then
      setup_error "record parser self-test: malformed AP9 record was accepted" "record: $bad"
    fi
  done
  for bad in \
    "record:asyncprimitivesdocbase|case=BASE|absentFiles=6|absentInterfaceRows=25|absentPerformanceHeading=yes|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes" \
    "record:asyncprimitivesdocbase|case=BASE|absentInterfaceRows=25|absentFiles=6|absentPerformanceHeading=yes|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes|controlD40Present=yes" \
    "record:asyncprimitivesdocbase|case=BASE|absentFiles=x|absentInterfaceRows=25|absentPerformanceHeading=yes|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes|controlD40Present=yes" \
    "record:asyncprimitivesdocbase|case=BASE|absentFiles=6|absentInterfaceRows=25|absentPerformanceHeading=maybe|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes|controlD40Present=yes" \
    "record:asyncprimitivesdocbase|case=BASE|absentFiles=6|absentInterfaceRows=25|absentPerformanceHeading=yes|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes|controlD40Present=yes|extra=1" \
    "record:other|case=BASE|absentFiles=6|absentInterfaceRows=25|absentPerformanceHeading=yes|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes|controlD40Present=yes"; do
    if validate_base_record "$bad"; then
      setup_error "record parser self-test: malformed BASE record was accepted" "record: $bad"
    fi
  done
}

RAW_PARSE_ERR=""
RAW_COMMIT=""

parse_raw_line() {
  local row="$1"
  RAW_PARSE_ERR=""
  RAW_COMMIT=""
  case "$row" in
    bench\|*) ;;
    *)
      RAW_PARSE_ERR="record does not begin with bench|"
      return 1
      ;;
  esac
  case "$row" in
    *\|)
      RAW_PARSE_ERR="record ends with a trailing pipe"
      return 1
      ;;
  esac
  local -a toks=()
  IFS='|' read -r -a toks <<<"$row"
  local min_tokens=19
  [ "${#toks[@]}" -ge "$min_tokens" ] || {
    RAW_PARSE_ERR="record has ${#toks[@]} fields, expected at least $min_tokens"
    return 1
  }
  [ "${toks[0]}" = "bench" ] || {
    RAW_PARSE_ERR="first field is '${toks[0]}', expected bench"
    return 1
  }
  [ "${toks[1]}" = "protocol=1" ] || {
    RAW_PARSE_ERR="second field is '${toks[1]}', expected protocol=1"
    return 1
  }
  local -a req=(repeat scenario mode iterations wallNs nsPerOp processWallMs processCpuUserMs
    processCpuSysMs processCpuMs cores pinning commit kernel cpuPlatform loadBefore loadAfter)
  local -A vals=()
  local -A seen=()
  local i tok key val
  for i in "${!req[@]}"; do
    tok="${toks[$((i + 2))]}"
    case "$tok" in
      *=*) ;;
      *)
        RAW_PARSE_ERR="field $((i + 3)) has no '=' value"
        return 1
        ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    [ "$key" = "${req[$i]}" ] || {
      RAW_PARSE_ERR="field $((i + 3)) is '$key', expected '${req[$i]}'"
      return 1
    }
    [ -n "$val" ] || {
      RAW_PARSE_ERR="field '$key' is empty"
      return 1
    }
    vals["$key"]="$val"
    seen["$key"]=1
  done
  local name
  for name in repeat iterations wallNs nsPerOp processWallMs processCpuUserMs processCpuSysMs \
    processCpuMs cores; do
    [[ "${vals[$name]}" =~ ^[0-9]+$ ]] || {
      RAW_PARSE_ERR="field '$name' is not a decimal integer: '${vals[$name]}'"
      return 1
    }
  done
  for ((i = min_tokens; i < ${#toks[@]}; i++)); do
    tok="${toks[$i]}"
    case "$tok" in
      *=*) ;;
      *)
        RAW_PARSE_ERR="optional field $((i + 1)) has no '=' value"
        return 1
        ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    [ -n "$key" ] && [ -n "$val" ] || {
      RAW_PARSE_ERR="optional field $((i + 1)) has an empty key or value"
      return 1
    }
    [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*$ ]] || {
      RAW_PARSE_ERR="optional field key '$key' is malformed"
      return 1
    }
    [ -z "${seen[$key]:-}" ] || {
      RAW_PARSE_ERR="duplicate field '$key'"
      return 1
    }
    seen["$key"]=1
  done
  RAW_COMMIT="${vals[commit]}"
  return 0
}

perf_section_from_file() {
  local file="$1" matches count ln
  matches="$(grep -inE '^## [0-9]+\. .*async.*executor.*primitives' "$file" || true)"
  [ -n "$matches" ] || return 1
  count="$(printf '%s\n' "$matches" | wc -l | tr -d ' ')"
  [ "$count" -eq 1 ] || return 2
  ln="${matches%%:*}"
  awk -v start="$ln" 'NR >= start { if (NR > start && /^## /) exit; print }' "$file"
}

run_detector_controls() {
  local design_aff="$tmpdir/design.md"
  local perf_aff="$tmpdir/performance.md"
  local sidecar_aff="$tmpdir/sidecar.md"
  local interface_aff="$tmpdir/interface.md"
  local agents_aff="$tmpdir/agents.md"
  local script_aff="$tmpdir/bench.sh"
  local decisions_aff="$tmpdir/decisions.md"
  local near_file="$tmpdir/near.md"
  local norm section section_rc count

  {
    printf '%s\n' "${DESIGN_PRIMITIVES[*]}"
    printf '%s\n' "${DESIGN_DECISIONS[*]}"
    printf '%s\n' "${LIMIT_EXACT[*]}"
    printf '%s\n' "${LIMIT_TOKENS[*]}"
    printf '%s\n' "ExistingBench NewPrimitivesBench"
  } >"$design_aff" || setup_error "control: cannot write synthetic design snippet"
  norm="$(normalize_file "$design_aff")"
  check_text_ci_group "$norm" "${DESIGN_PRIMITIVES[@]}" ||
    setup_error "affirmative control: design primitives snippet was rejected"
  check_text_ci_group "$norm" "${DESIGN_DECISIONS[@]}" ||
    setup_error "affirmative control: design decisions snippet was rejected"
  check_limit_group "$norm" ||
    setup_error "affirmative control: design limits snippet was rejected"

  {
    printf '%s\n' '## 21. Async and executor primitives: synthetic'
    printf '%s\n' "Measured on 2026-12-21 commit $FULL_COMMIT on Ryzen 9 7950X3D kernel 6.18.68 pinning 0-31 load"
    printf '%s\n' 'bash bench/async-primitives.sh --scenario all --repeat 3'
    printf '%s\n' "$RAW_REL"
    printf '%s\n' "$SIDECAR_REL"
    printf '%s\n' "${BOUNDED_TOKENS[*]}"
    printf '%s\n' "${LIMIT_EXACT[*]}"
    printf '%s\n' "${LIMIT_TOKENS[*]}"
    printf '%s\n' 'noisy take-empty ExistingBench.lean NewPrimitivesBench.lean'
    printf '%s\n' '## 22. Synthetic next section'
    printf '%s\n' 'outside-section-marker'
  } >"$perf_aff" || setup_error "control: cannot write synthetic PERFORMANCE snippet"
  section=""
  section_rc=0
  section="$(perf_section_from_file "$perf_aff")" || section_rc=$?
  [ "$section_rc" -eq 0 ] ||
    setup_error "affirmative control: synthetic PERFORMANCE heading was not detected (status $section_rc)"
  norm="$(normalize_string "$section")"
  contains_exact "$norm" "outside-section-marker" &&
    setup_error "control: synthetic PERFORMANCE section did not stop at the next heading"
  check_perf_provenance "$norm" 1 ||
    setup_error "affirmative control: PERFORMANCE provenance snippet was rejected"
  check_text_ci_group "$norm" "${BOUNDED_TOKENS[@]}" ||
    setup_error "affirmative control: PERFORMANCE arms snippet was rejected"
  check_perf_limits "$norm" ||
    setup_error "affirmative control: PERFORMANCE limits snippet was rejected"

  {
    printf '%s\n' "commit $FULL_COMMIT date 2026-12-21 host Ryzen 9 7950X3D kernel 6.18.68 pinning 0-31 load"
    printf '%s\n' 'bench/async-primitives.sh --scenario all --repeat 3'
    printf '%s\n' "$RAW_REL"
    printf '%s\n' "${BOUNDED_TOKENS[*]}"
    printf '%s\n' "${LIMIT_EXACT[*]}"
    printf '%s\n' "${LIMIT_TOKENS[*]}"
    printf '%s\n' 'noisy take-empty ExistingBench.lean NewPrimitivesBench.lean'
  } >"$sidecar_aff" || setup_error "control: cannot write synthetic sidecar snippet"
  norm="$(normalize_file "$sidecar_aff")"
  check_sidecar_text "$norm" 1 ||
    setup_error "affirmative control: sidecar metadata snippet was rejected"

  for sym in "${INTERFACE_SYMBOLS[@]}"; do
    printf '| `%s` | task-op | synthetic |\n' "$sym"
  done >"$interface_aff" || setup_error "control: cannot write synthetic interface snippet"
  count="$(interface_matches_file "$interface_aff" "${INTERFACE_SYMBOLS[@]}")"
  [ "$count" -eq "${#INTERFACE_SYMBOLS[@]}" ] ||
    setup_error "affirmative control: interface rows snippet matched $count/${#INTERFACE_SYMBOLS[@]} rows"

  printf '%s\n' "${AGENTS_ANCHORS[@]}" >"$agents_aff" ||
    setup_error "control: cannot write synthetic AGENTS snippet"
  check_text_exact_group "$(normalize_file "$agents_aff")" "${AGENTS_ANCHORS[@]}" ||
    setup_error "affirmative control: AGENTS anchor snippet was rejected"

  {
    printf '%s\n' "${BOUNDED_TOKENS[*]}"
    printf '%s\n' 'ExistingBench.lean NewPrimitivesBench.lean arm --arm --repeat --repeats'
  } >"$script_aff" || setup_error "control: cannot write synthetic script snippet"
  check_bench_script_text "$(normalize_file "$script_aff")" ||
    setup_error "affirmative control: bench script anchor snippet was rejected"

  printf 'D40 synthetic decision.\n### D41 synthetic decision.\n' >"$decisions_aff" ||
    setup_error "control: cannot write synthetic decisions snippet"
  no_new_d_entry_ok "$decisions_aff" ||
    setup_error "affirmative control: D40+D41 decisions snippet was rejected"
  printf 'D40 synthetic decision.\n### D41 synthetic decision.\n### D42 synthetic decision.\n' >"$decisions_aff" ||
    setup_error "control: cannot write synthetic decisions snippet"
  no_new_d_entry_ok "$decisions_aff" ||
    setup_error "affirmative control: D40+D41+D42 decisions snippet was rejected"

  local valid_raw="bench|protocol=1|repeat=1|scenario=slot-lifecycle|mode=cps|iterations=1000|wallNs=1000|nsPerOp=1|processWallMs=1|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=0-31|commit=${FULL_COMMIT}|kernel=6.18.68|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=5.05/3.60/3.53|loadAfter=5.05/3.60/3.53|arm=slot"
  parse_raw_line "$valid_raw" ||
    setup_error "affirmative control: valid raw record with optional arm was rejected" "detail: $RAW_PARSE_ERR"
  case "$RAW_COMMIT" in
    0a295a9*) ;;
    *) setup_error "affirmative control: raw commit token was not bound" "commit: $RAW_COMMIT" ;;
  esac

  # Near-miss controls: each malformed shape must be rejected by the same detector function.
  printf '%s\n' "${DESIGN_PRIMITIVES[@]:0:${#DESIGN_PRIMITIVES[@]}-1}" >"$near_file" ||
    setup_error "near-miss control: cannot write snippet"
  if check_text_ci_group "$(normalize_file "$near_file")" "${DESIGN_PRIMITIVES[@]}"; then
    setup_error "near-miss control: a missing design primitive was accepted"
  fi

  {
    printf '%s\n' "${LIMIT_EXACT[@]}"
    printf '%s\n' "${LIMIT_TOKENS[@]:0:2}"
  } >"$near_file" || setup_error "near-miss control: cannot write snippet"
  if check_limit_group "$(normalize_file "$near_file")"; then
    setup_error "near-miss control: a missing limit anchor was accepted"
  fi

  {
    printf '%s\n' '## 21. Async and executor primitives: synthetic'
    printf '%s\n' "commit $FULL_COMMIT on Ryzen 9 7950X3D kernel 6.18.68 pinning 0-31 load"
    printf '%s\n' 'bash bench/async-primitives.sh --scenario all'
    printf '%s\n' "$RAW_REL"
    printf '%s\n' "$SIDECAR_REL"
  } >"$near_file" || setup_error "near-miss control: cannot write snippet"
  section="$(perf_section_from_file "$near_file")" ||
    setup_error "near-miss control: synthetic heading should have been detected"
  if check_perf_provenance "$(normalize_string "$section")" 1; then
    setup_error "near-miss control: PERFORMANCE provenance missing a command anchor was accepted"
  fi

  printf '%s\n' '## 21. Unrelated synthetic heading' >"$near_file" ||
    setup_error "near-miss control: cannot write snippet"
  if perf_section_from_file "$near_file" >/dev/null; then
    setup_error "near-miss control: a non-matching PERFORMANCE heading was accepted"
  fi

  for sym in "${INTERFACE_SYMBOLS[@]:0:${#INTERFACE_SYMBOLS[@]}-1}"; do
    printf '| `%s` | task-op | synthetic |\n' "$sym"
  done >"$near_file" || setup_error "near-miss control: cannot write snippet"
  count="$(interface_matches_file "$near_file" "${INTERFACE_SYMBOLS[@]}")"
  [ "$count" -ne "${#INTERFACE_SYMBOLS[@]}" ] ||
    setup_error "near-miss control: an interface row missing was accepted"

  {
    for sym in "${INTERFACE_SYMBOLS[@]:0:${#INTERFACE_SYMBOLS[@]}-1}"; do
      printf '| `%s` | task-op | synthetic |\n' "$sym"
    done
    printf '| `%s` | unclassified | synthetic |\n' "${INTERFACE_SYMBOLS[${#INTERFACE_SYMBOLS[@]}-1]}"
  } >"$near_file" || setup_error "near-miss control: cannot write snippet"
  count="$(interface_matches_file "$near_file" "${INTERFACE_SYMBOLS[@]}")"
  [ "$count" -ne "${#INTERFACE_SYMBOLS[@]}" ] ||
    setup_error "near-miss control: an interface row missing its awaitability class was accepted"

  local bad_raw
  for bad_raw in \
    "bench|protocol=1|scenario=slot-lifecycle|repeat=1|mode=cps|iterations=1000|wallNs=1000|nsPerOp=1|processWallMs=1|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=0-31|commit=${FULL_COMMIT}|kernel=6.18.68|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=5.05/3.60/3.53|loadAfter=5.05/3.60/3.53" \
    "bench|protocol=1|repeat=1|scenario=slot-lifecycle|mode=cps|iterations=1000|wallNs=1000|nsPerOp=1|processWallMs=1|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=0-31|commit=${FULL_COMMIT}|kernel=6.18.68|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=5.05/3.60/3.53" \
    "bench|protocol=1|repeat=1|scenario=slot-lifecycle|mode=cps|iterations=1000|wallNs=1000|nsPerOp=1|processWallMs=1|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=0-31|commit=${FULL_COMMIT}|kernel=6.18.68|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=5.05/3.60/3.53|arm=slot|loadAfter=5.05/3.60/3.53" \
    "bench|protocol=1|repeat=1|scenario=slot-lifecycle|mode=cps|iterations=1000|wallNs=abc|nsPerOp=1|processWallMs=1|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=0-31|commit=${FULL_COMMIT}|kernel=6.18.68|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=5.05/3.60/3.53|loadAfter=5.05/3.60/3.53" \
    "bench|protocol=1|repeat=1|scenario=slot-lifecycle|mode=cps|iterations=1000|wallNs=1000|nsPerOp=1|processWallMs=1|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=0-31|commit=${FULL_COMMIT}|kernel=6.18.68|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=5.05/3.60/3.53|loadAfter=5.05/3.60/3.53|" \
    "not-a-record"; do
    if parse_raw_line "$bad_raw"; then
      setup_error "near-miss control: a malformed or reordered raw record was accepted" "record: $bad_raw"
    fi
  done

  printf 'D40 synthetic decision.\n' >"$near_file" ||
    setup_error "near-miss control: cannot write snippet"
  if no_new_d_entry_ok "$near_file"; then
    setup_error "near-miss control: a D40-only decision history missing D41 was accepted"
  fi
  printf 'D40 synthetic decision.\n### D41 synthetic decision.\n### D42 synthetic decision.\n### D43 synthetic decision.\n' >"$near_file" ||
    setup_error "near-miss control: cannot write snippet"
  if no_new_d_entry_ok "$near_file"; then
    setup_error "near-miss control: a D43 decision entry after D42 was accepted"
  fi
  printf '### D41 synthetic decision.\n' >"$near_file" ||
    setup_error "near-miss control: cannot write snippet"
  if no_new_d_entry_ok "$near_file"; then
    setup_error "near-miss control: a decisions snippet missing D40 was accepted"
  fi

  {
    printf '%s\n' "${LIMIT_EXACT[@]}"
  } >"$near_file" || setup_error "near-miss control: cannot write snippet"
  if check_sidecar_text "$(normalize_file "$near_file")" 1; then
    setup_error "near-miss control: a sidecar missing metadata was accepted"
  fi

  printf '%s\n' "${AGENTS_ANCHORS[@]:0:${#AGENTS_ANCHORS[@]}-1}" >"$near_file" ||
    setup_error "near-miss control: cannot write snippet"
  if check_text_exact_group "$(normalize_file "$near_file")" "${AGENTS_ANCHORS[@]}"; then
    setup_error "near-miss control: an AGENTS anchor missing was accepted"
  fi

  printf '%s\n' "${BOUNDED_TOKENS[*]}" 'ExistingBench.lean arm --arm' >"$near_file" ||
    setup_error "near-miss control: cannot write snippet"
  if check_bench_script_text "$(normalize_file "$near_file")"; then
    setup_error "near-miss control: a bench script missing a driver name was accepted"
  fi

  if ! has_stale_driver_name 'stale NewBench.lean reference'; then
    setup_error "near-miss control: a stale NewBench.lean token was not flagged"
  fi
}

self_test_record_parser

if [ "$scenario" = "AP9" ]; then
  tmpdir="$(mktemp -d)" ||
    setup_error "cannot create a temporary directory for detector controls"
  run_detector_controls
  readonly affirmative="yes"
  readonly near_miss="rejected"
fi

if [ "$scenario" = "BASE" ]; then
  control_files_present=0
  for rel in "$PERF_REL" "$INTERFACE_REL" "$AGENTS_REL"; do
    if [ -f "$root/$rel" ] && [ -r "$root/$rel" ]; then
      control_files_present=$((control_files_present + 1))
    fi
  done
  [ "$control_files_present" -eq 3 ] ||
    setup_error "BASE control files present: expected 3, got $control_files_present" "root: $root"

  decisions_file="$root/$DECISIONS_REL"
  [ -f "$decisions_file" ] && [ -r "$decisions_file" ] ||
    setup_error "BASE control file missing or unreadable: $root/$DECISIONS_REL"

  control_interface=no
  interface_row_present_file "$root/$INTERFACE_REL" "LeanIn.Runtime.Drain.Ticket.settle" "task-op" &&
    control_interface=yes
  [ "$control_interface" = "yes" ] ||
    setup_error "BASE control interface row LeanIn.Runtime.Drain.Ticket.settle with task-op is absent"

  control_performance=no
  grep -Eq '^## ' "$root/$PERF_REL" && control_performance=yes
  [ "$control_performance" = "yes" ] ||
    setup_error "BASE control PERFORMANCE section heading is absent"

  control_d40=no
  grep -Eq '\bD40\b' "$decisions_file" && control_d40=yes
  [ "$control_d40" = "yes" ] ||
    setup_error "BASE control D40 decision entry is absent"

  absent_files=0
  for rel in "${NEW_FILES[@]}"; do
    if [ ! -e "$root/$rel" ]; then
      absent_files=$((absent_files + 1))
    fi
  done

  absent_interface=0
  for sym in "${INTERFACE_SYMBOLS[@]}"; do
    if ! grep -Fq -- "$sym" "$root/$INTERFACE_REL"; then
      absent_interface=$((absent_interface + 1))
    fi
  done

  if grep -qiE '^## [0-9]+\. .*async.*executor.*primitives' "$root/$PERF_REL"; then
    absent_performance=no
  else
    absent_performance=yes
  fi

  absent_agents=0
  for anchor in "${AGENTS_ANCHORS[@]}"; do
    if ! grep -Fq -- "$anchor" "$root/$AGENTS_REL"; then
      absent_agents=$((absent_agents + 1))
    fi
  done

  existing_perf_headings="$(grep -cE '^## ' "$root/$PERF_REL" || true)"
  existing_bench_scripts=0
  for script_path in "$root"/bench/*.sh; do
    [ -e "$script_path" ] && existing_bench_scripts=$((existing_bench_scripts + 1))
  done
  printf 'async-primitives-doc-contract: BASE absence evidence: absentFiles=%d/%d absentInterfaceRows=%d/%d absentPerformanceHeading=%s absentAgentsAnchors=%d/%d controls=%d/3 interfaceRow=%s performanceHeading=%s D40=%s\n' \
    "$absent_files" "${#NEW_FILES[@]}" "$absent_interface" "${#INTERFACE_SYMBOLS[@]}" \
    "$absent_performance" "$absent_agents" "${#AGENTS_ANCHORS[@]}" "$control_files_present" \
    "$control_interface" "$control_performance" "$control_d40" >&2
  printf 'async-primitives-doc-contract: BASE equivalent exposure: existing PERFORMANCE sections=%s existing bench scripts=%s; no async-executor design page, bench/async-primitives.sh campaign files or the 25 new interface symbols at this tree\n' \
    "$existing_perf_headings" "$existing_bench_scripts" >&2

  record="record:asyncprimitivesdocbase|case=BASE|absentFiles=$absent_files|absentInterfaceRows=$absent_interface|absentPerformanceHeading=$absent_performance|absentAgentsAnchors=$absent_agents|controlFilesPresent=$control_files_present|controlInterfaceRowPresent=$control_interface|controlPerformanceHeadingPresent=$control_performance|controlD40Present=$control_d40"
  validate_base_record "$record" ||
    setup_error "the observed BASE record does not have the contract's shape" "record: $record"
  printf '%s\n' "$record"
  expected_base="record:asyncprimitivesdocbase|case=BASE|absentFiles=6|absentInterfaceRows=25|absentPerformanceHeading=yes|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes|controlD40Present=yes"
  [ "$record" = "$expected_base" ] && exit 0
  assertion_failed "BASE absence observation does not match the expected new-surface observation" \
    "expected: $expected_base" \
    "observed: $record"
fi

# AP9: required files must all exist and be readable.
missing_required=""
for rel in "${REQUIRED_FILES[@]}"; do
  if [ ! -f "$root/$rel" ] || [ ! -r "$root/$rel" ]; then
    missing_required="${missing_required}${missing_required:+ }$rel"
  fi
done
[ -z "$missing_required" ] ||
  setup_error "required file missing or unreadable" "root: $root" $missing_required

decisions_file="$root/$DECISIONS_REL"
[ -f "$decisions_file" ] && [ -r "$decisions_file" ] ||
  setup_error "required decision-history file missing or unreadable: $root/$DECISIONS_REL"

design_norm="$(normalize_file "$root/$DESIGN_REL")"
script_norm="$(normalize_file "$root/$SCRIPT_REL")"
sidecar_norm="$(normalize_file "$root/$SIDECAR_REL")"
agents_norm="$(normalize_file "$root/$AGENTS_REL")"

repeat_alias_documented=0
contains_exact "$script_norm" "--repeats" && repeat_alias_documented=1

if check_text_ci_group "$design_norm" "${DESIGN_PRIMITIVES[@]}"; then
  design_primitives="ok"
else
  design_primitives="missing"
  report_missing_ci "designPrimitives" "$design_norm" "${DESIGN_PRIMITIVES[@]}"
fi

if check_text_ci_group "$design_norm" "${DESIGN_DECISIONS[@]}"; then
  design_decisions="ok"
else
  design_decisions="missing"
  report_missing_ci "designDecisions" "$design_norm" "${DESIGN_DECISIONS[@]}"
fi

if check_limit_group "$design_norm"; then
  design_limits="ok"
else
  design_limits="missing"
  report_missing_exact "designLimits" "$design_norm" "${LIMIT_EXACT[@]}"
  report_missing_ci "designLimits" "$design_norm" "${LIMIT_TOKENS[@]}"
fi

perf_file="$root/$PERF_REL"
perf_section=""
perf_section_rc=0
perf_section="$(perf_section_from_file "$perf_file")" || perf_section_rc=$?
perf_section_norm=""
if [ "$perf_section_rc" -eq 0 ]; then
  performance_heading="ok"
  perf_section_norm="$(normalize_string "$perf_section")"
else
  performance_heading="missing"
  printf 'async-primitives-doc-contract: performanceHeading missing or ambiguous (section status %s)\n' "$perf_section_rc" >&2
fi

if [ "$perf_section_rc" -eq 0 ] &&
  check_perf_provenance "$perf_section_norm" "$repeat_alias_documented"; then
  performance_provenance="ok"
else
  performance_provenance="missing"
fi

if [ "$perf_section_rc" -eq 0 ] &&
  check_text_ci_group "$perf_section_norm" "${BOUNDED_TOKENS[@]}"; then
  performance_arms="ok"
else
  performance_arms="missing"
  [ "$perf_section_rc" -eq 0 ] &&
    report_missing_ci "performanceArms" "$perf_section_norm" "${BOUNDED_TOKENS[@]}"
fi

if [ "$perf_section_rc" -eq 0 ] && check_perf_limits "$perf_section_norm"; then
  performance_limits="ok"
else
  performance_limits="missing"
  if [ "$perf_section_rc" -eq 0 ]; then
    report_missing_exact "performanceLimits" "$perf_section_norm" "${LIMIT_EXACT[@]}"
    report_missing_ci "performanceLimits" "$perf_section_norm" "${LIMIT_TOKENS[@]}"
  fi
fi

raw_file="$root/$RAW_REL"
raw_records=0
raw_commit_bad=0
raw_commit_bad_lines=""
line_no=0
while IFS= read -r raw_line || [ -n "$raw_line" ]; do
  line_no=$((line_no + 1))
  if [[ "$raw_line" =~ ^[[:space:]]*$ ]]; then
    continue
  fi
  raw_records=$((raw_records + 1))
  if ! parse_raw_line "$raw_line"; then
    setup_error "malformed raw record at $RAW_REL line $line_no: $RAW_PARSE_ERR" "line: $raw_line"
  fi
  case "$RAW_COMMIT" in
    0a295a9*) ;;
    *)
      raw_commit_bad=1
      raw_commit_bad_lines="${raw_commit_bad_lines}${raw_commit_bad_lines:+ }${line_no}"
      ;;
  esac
done <"$raw_file"
raw_grammar="ok"
if [ "$raw_commit_bad" -eq 0 ] && [ "$raw_records" -gt 0 ]; then
  raw_commit="ok"
else
  raw_commit="missing"
  [ "$raw_commit_bad" -eq 0 ] ||
    printf 'async-primitives-doc-contract: rawCommit mismatch at line(s): %s\n' "$raw_commit_bad_lines" >&2
fi

if check_sidecar_text "$sidecar_norm" "$repeat_alias_documented"; then
  sidecar="ok"
else
  sidecar="missing"
fi

interface_rows="$(interface_matches_file "$root/$INTERFACE_REL" "${INTERFACE_SYMBOLS[@]}")"
is_nat "$interface_rows" ||
  setup_error "interface row matcher returned a non-decimal count: '$interface_rows'"

if check_text_exact_group "$agents_norm" "${AGENTS_ANCHORS[@]}"; then
  agents="ok"
else
  agents="missing"
  report_missing_exact "agents" "$agents_norm" "${AGENTS_ANCHORS[@]}"
fi

stale_newbench=0
for rel in "${REQUIRED_FILES[@]}"; do
  if grep -Fq 'NewBench.lean' "$root/$rel"; then
    stale_newbench=1
    printf 'async-primitives-doc-contract: stale NewBench.lean token in %s\n' "$rel" >&2
  fi
done

if check_bench_script_text "$script_norm" &&
  [ -f "$root/$DRIVER_EXISTING_REL" ] && [ -r "$root/$DRIVER_EXISTING_REL" ] &&
  [ -f "$root/$DRIVER_NEW_REL" ] && [ -r "$root/$DRIVER_NEW_REL" ] &&
  contains_exact "$design_norm" "ExistingBench" &&
  contains_exact "$design_norm" "NewPrimitivesBench" &&
  contains_exact "$perf_section_norm" "ExistingBench.lean" &&
  contains_exact "$perf_section_norm" "NewPrimitivesBench.lean" &&
  contains_exact "$sidecar_norm" "ExistingBench.lean" &&
  contains_exact "$sidecar_norm" "NewPrimitivesBench.lean" &&
  [ "$stale_newbench" -eq 0 ]; then
  bench_script="ok"
else
  bench_script="missing"
fi

if no_new_d_entry_ok "$decisions_file"; then
  no_new_d="ok"
else
  no_new_d="missing"
fi

record="record:asyncprimitivesdoc|case=AP9|files=9|designPrimitives=$design_primitives|designDecisions=$design_decisions|designLimits=$design_limits|performanceHeading=$performance_heading|performanceProvenance=$performance_provenance|performanceArms=$performance_arms|performanceLimits=$performance_limits|rawRecords=$raw_records|rawGrammar=$raw_grammar|rawCommit=$raw_commit|sidecar=$sidecar|interfaceRows=$interface_rows|agents=$agents|benchScript=$bench_script|noNewDEntry=$no_new_d|affirmative=$affirmative|nearMiss=$near_miss"
validate_ap9_record "$record" ||
  setup_error "the observed AP9 record does not have the contract's shape" "record: $record"
printf '%s\n' "$record"
expected_ap9="record:asyncprimitivesdoc|case=AP9|files=9|designPrimitives=ok|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected"
[ "$record" = "$expected_ap9" ] && exit 0
assertion_failed "AP9 documentation and campaign-record observation does not match the expected record" \
  "expected: $expected_ap9" \
  "observed: $record"

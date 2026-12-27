#!/usr/bin/env bash
#
# The pure trace-context contract: TRC1–TRC6 over the public LeanIn.TraceContext type and W3C
# traceparent/tracestate codec, the additive LeanIn.Task.Local.traceContext field, and the module's
# no-OTel/HTTP/OTLP import/metadata closure. See tests/trace-context-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/trace-context-contract.sh TRC1
#   ...
#   nix develop -c bash tests/trace-context-contract.sh TRC6
#   nix develop -c bash tests/trace-context-contract.sh BASE
#
# TRC1–TRC5 build LeanIn:static and the native link archives if needed, compile
# tests/trace-context-contract.lean from stdin with `lake env lean --stdin -c` into a temporary
# directory, link it there with `lake env leanc`, and run it under an external watchdog. TRC6 is a
# pure-text source/import/metadata detector with same-run affirmative and mutant controls and needs no
# build. BASE stages an isolated archive of the nominated base revision 1640384ff664d64f75256c5df079621af6342efb
# into a fresh mktemp directory outside the repository and records the new-surface base observation
# (absence evidence, detector-validity control, equivalent-exposure check); it never modifies the
# archive or the working tree.
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds, or BASE's absence and control observations hold
#   1  the selected scenario's own Then failed (a record field, source/docstring detector result, or BASE
#      absence/exposure observation)
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing
#      or malformed/repeated record, failed parser self-control, failed detector control, missing required
#      file, missing archive/archive extraction failure, or external watchdog expiry

set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'trace-context-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'trace-context-contract: SETUP ERROR: cannot enter the repository root\n' >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_TRACE_CONTEXT_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_TRACE_CONTEXT_BUILD_WATCHDOG:-600}"
readonly base_rev="${LEANIN_TRACE_CONTEXT_BASE_REV:-1640384ff664d64f75256c5df079621af6342efb}"

case "$scenario" in
TRC1 | TRC2 | TRC3 | TRC4 | TRC5 | TRC6 | BASE) ;;
*)
  printf 'trace-context-contract: SETUP ERROR: usage: %s TRC1|TRC2|TRC3|TRC4|TRC5|TRC6|BASE\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
base_tmp=""
cleanup() {
  rm -rf "$tmp"
  if [ -n "$base_tmp" ]; then rm -rf "$base_tmp"; fi
}
trap cleanup EXIT

# --- record grammar and parser self-control ---------------------------------------------------------

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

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

parser_control() {
  local canonical='alpha=1|beta=yes'
  record_is "$canonical" alpha beta || setup_error "parser control: rejected the canonical record"
  if record_is 'alpha=1|alpha=2' alpha beta; then
    setup_error "parser control: accepted a repeated field"
  fi
  if record_is 'beta=yes|alpha=1' alpha beta; then
    setup_error "parser control: accepted a reordered record"
  fi
  if record_is 'alpha=1' alpha beta; then
    setup_error "parser control: accepted a missing field"
  fi
  if record_is 'alpha=|beta=yes' alpha beta; then
    setup_error "parser control: accepted an empty field value"
  fi
  if record_is 'alpha=1|beta=yes|gamma=1' alpha beta; then
    setup_error "parser control: accepted an extra field"
  fi
  if record_is 'alpha=1|alpha=' alpha beta; then
    setup_error "parser control: accepted a repeated empty field"
  fi
  if field alpha 'alpha=1|alpha=2' >/dev/null 2>&1; then
    setup_error "parser control: field accepted a repeated key"
  fi
  if field alpha 'alpha=' >/dev/null 2>&1; then
    setup_error "parser control: field accepted an empty value"
  fi
  if field gamma 'alpha=1' >/dev/null 2>&1; then
    setup_error "parser control: field accepted an absent key"
  fi
}

assert_expected() {
  local rec="$1" expected="$2" tok key want got
  while IFS= read -r tok; do
    key="${tok%%=*}"
    want="${tok#*=}"
    got="$(field "$key" "$rec")" ||
      setup_error "${scenario}: field ${key} missing or repeated after shape validation" "record=[$rec]"
    [ "$got" = "$want" ] ||
      then_failed "${key}=${got}, expected ${want}" "record=[$rec]"
  done < <(tokens "$expected")
}

# --- expected records (field order matches the Lean driver's output) --------------------------------

readonly -a trc1_fields=(zeroHi zeroLo zeroSpan zeroFlags zeroStateLen isAbsentZero hasTraceZero hasSpanZero
  fmtZero localZero localTraceEmpty parseEmptyParent parseEmptyStateEmpty formatEmptyStateEmpty
  flagsOnlyAbsent stateOnlyAbsent flagsOnlyFmt stateOnlyFmt)
readonly expected_trc1='record:tracecontext|case=TRC1|zeroHi=0|zeroLo=0|zeroSpan=0|zeroFlags=0|zeroStateLen=0|isAbsentZero=yes|hasTraceZero=no|hasSpanZero=no|fmtZero=none|localZero=yes|localTraceEmpty=yes|parseEmptyParent=none|parseEmptyStateEmpty=yes|formatEmptyStateEmpty=yes|flagsOnlyAbsent=yes|stateOnlyAbsent=yes|flagsOnlyFmt=none|stateOnlyFmt=none'

readonly -a trc2_fields=(parsedHi parsedLo parsedSpan parsedFlags parsedState formatted roundTrip boundaryFmt
  boundaryRoundTrip noTraceFmt noSpanFmt rejVersion01 rejVersionFf rejUppercase rejWrongLen rejSeparator
  rejNonHex rejZeroTrace rejZeroSpan rejEmpty rejMalformed)
readonly expected_trc2='record:tracecontext|case=TRC2|parsedHi=5474458728733560230|parsedLo=11803532876627986230|parsedSpan=67667974448284343|parsedFlags=1|parsedState=empty|formatted=some:00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01|roundTrip=yes|boundaryFmt=some:00-00000000000000010000000000000000-0000000000000001-ff|boundaryRoundTrip=yes|noTraceFmt=none|noSpanFmt=none|rejVersion01=none|rejVersionFf=none|rejUppercase=none|rejWrongLen=none|rejSeparator=none|rejNonHex=none|rejZeroTrace=none|rejZeroSpan=none|rejEmpty=none|rejMalformed=none'

readonly -a trc3_fields=(parseEmpty formatEmpty normalized formatSimple multiTenant multiMember rejDuplicate
  rejTooMany rejUppercaseKey rejLeadingDigitKey rejInvalidKeyChar rejEmptyValue rejEqualsInValue
  rejTabInValue rejControlInValue rejOver512 rejRawOver512 formatRejDuplicate combineState combineHi combineLo
  combineSpan combineFlags combineRejState combineRejHeader)
readonly expected_trc3='record:tracecontext|case=TRC3|parseEmpty=empty|formatEmpty=empty|normalized=some:a=1,b=2|formatSimple=some:a=1,b=2|multiTenant=some:t@sys=1|multiMember=some:rojo=1,congo=t61rcWkgMzE|rejDuplicate=none|rejTooMany=none|rejUppercaseKey=none|rejLeadingDigitKey=none|rejInvalidKeyChar=none|rejEmptyValue=none|rejEqualsInValue=none|rejTabInValue=none|rejControlInValue=none|rejOver512=none|rejRawOver512=none|formatRejDuplicate=none|combineState=some:a=1,b=2|combineHi=5474458728733560230|combineLo=11803532876627986230|combineSpan=67667974448284343|combineFlags=1|combineRejState=none|combineRejHeader=none'

readonly -a trc4_fields=(defaultReqId defaultDeadline defaultTraceLen defaultContextZero explicitPreserved
  explicitTrace explicitState updatePreserved ctxCopyPreserved ctxRebindPreserved eqSame eqDiffState
  eqDiffSpan eqDiffFlags legacyFormPreserved)
readonly expected_trc4='record:tracecontext|case=TRC4|defaultReqId=0|defaultDeadline=none|defaultTraceLen=0|defaultContextZero=yes|explicitPreserved=yes|explicitTrace=legacy-x|explicitState=some:a=1|updatePreserved=yes|ctxCopyPreserved=yes|ctxRebindPreserved=yes|eqSame=yes|eqDiffState=yes|eqDiffSpan=yes|eqDiffFlags=yes|legacyFormPreserved=yes'

readonly -a trc5_fields=(bothTrace bothState bothIds retainedBoth runtimeRetainsBoth)
readonly expected_trc5='record:tracecontext|case=TRC5|bothTrace=legacy-both|bothState=some:a=1|bothIds=yes|retainedBoth=yes|runtimeRetainsBoth=yes'

readonly -a trc6_fields=(sourceClean metadataClean forbiddenHits importCount requireCount manifestNames allowedControl
  otelImportControl httpImportControl otlpDeclControl metadataControl)
readonly expected_trc6='record:tracecontext|case=TRC6|sourceClean=yes|metadataClean=yes|forbiddenHits=0|importCount=1|requireCount=1|manifestNames=2|allowedControl=pass|otelImportControl=flagged|httpImportControl=flagged|otlpDeclControl=flagged|metadataControl=flagged'

# --- driver build and execution (TRC1–TRC5) ---------------------------------------------------------

driver_built=""
build_driver() {
  [ -n "$driver_built" ] && return 0
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc
    sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" "$(tail -n 40 "$tmp/build.log")"
  [ -f tests/trace-context-contract.lean ] || setup_error "tests/trace-context-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/traceContextContract.c" \
    <tests/trace-context-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the trace-context contract probe did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/traceContextContract.c" ] ||
    setup_error "the trace-context contract probe produced no C output"
  local -a archives=(
    .lake/build/lib/libleanin_LeanIn.a
    leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
    .lake/build/lib/liblane_handoff_mpsc.a
    .lake/build/lib/liblane_handoff_spsc.a
    leanin-core/.lake/build/lib/libsync_core.a
    .lake/build/lib/liblane_handoff_common.a
    .lake/build/lib/libpinned_cell.a
    .lake/build/lib/libnetuv.a
  )
  local archive
  for archive in "${archives[@]}"; do
    [ -f "$archive" ] ||
      setup_error "missing link archive: $archive" "run: lake build ${targets[*]}"
  done
  bounded_build lake env leanc -o "$tmp/traceContextContract" "$tmp/traceContextContract.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${archives[@]}" -luv \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the trace-context contract probe did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/traceContextContract" ] ||
    setup_error "the trace-context contract probe executable was not produced"
  driver_built=1
}

run_probe_scenario() {
  local fields_var="$1" expected_var="$2"
  local -n fields="$fields_var" expected="$expected_var"
  parser_control
  local prefix="record:tracecontext|case=${scenario}|"
  build_driver
  local out="$tmp/${scenario}.out" err="$tmp/${scenario}.err" status=0
  timeout "$watchdog" "$tmp/traceContextContract" "$scenario" >"$out" 2>"$err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${scenario}: the probe did not finish within ${watchdog}s; a bounded wait is not an assertion" \
      "stdout: $(tail -n 5 "$out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$err" | tr '\n' ' ')"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${scenario}: the probe exited with status ${status}" "$(tail -n 10 "$err")"
  fi
  if grep -q 'SETUP ERROR' "$err"; then
    setup_error "${scenario}: the probe reported a setup error" "$(tail -n 10 "$err")"
  fi
  local -a lines=()
  mapfile -t lines < <(grep -v '^[[:space:]]*$' "$out")
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "${scenario}: expected exactly one record line, got ${#lines[@]}" "output: $(tail -n 5 "$out")"
  local line="${lines[0]}"
  case "$line" in
  "$prefix"*) : ;;
  *) setup_error "${scenario}: record line lacks prefix ${prefix}" "line=[$line]" ;;
  esac
  local body="${line#"$prefix"}"
  record_is "$body" "${fields[@]}" ||
    setup_error "${scenario}: record fields are missing, repeated, reordered or extra" "record=[$line]"
  assert_expected "$body" "${expected#"$prefix"}"
  printf 'record: %s\n' "$line"
}

# --- TRC6: no OTel/HTTP/OTLP dependency source/import/metadata detector ------------------------------

strip_lean_comments() {
  perl -0777 -pe 's{/\-.*?\-/}{}gs; s{--[^\n]*}{}g' "$1"
}

source_detector_clean() {
  local file="$1" code
  code="$(strip_lean_comments "$file")" || return 2
  if printf '%s\n' "$code" | grep -Eiq 'otel|opentelemetry|otlp|http|leanin-otel'; then
    return 1
  fi
  local imports line mod
  imports="$(printf '%s\n' "$code" | grep -E '^[[:space:]]*(public[[:space:]]+)?import[[:space:]]+' || true)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    mod="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*(public[[:space:]]+)?import[[:space:]]+([^[:space:]]+).*/\2/')"
    case "$mod" in
    Std | Std.*) : ;;
    *) return 1 ;;
    esac
  done <<< "$imports"
  return 0
}

metadata_detector_clean() {
  local lakefile="$1" manifest="$2"
  [ -r "$lakefile" ] && [ -r "$manifest" ] || return 2
  if grep -Eiq 'otel|opentelemetry|otlp|http|leanin-otel' "$lakefile" "$manifest"; then
    return 1
  fi
  local line bad=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    printf '%s\n' "$line" |
      grep -Eq '^[[:space:]]*require[[:space:]]+«leanin-core»[[:space:]]+from[[:space:]]+"leanin-core"[[:space:]]*$' ||
      bad=1
  done < <(grep -E '^[[:space:]]*require[[:space:]]' "$lakefile" || true)
  [ "$bad" -eq 0 ] || return 1
  local names name count=0
  names="$(grep -o '"name": *"[^"]*"' "$manifest" | sed -E 's/.*"name": *"([^"]*)"/\1/' || true)"
  [ -n "$names" ] || return 1
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    count=$((count + 1))
    case "$name" in
    leanin | «leanin-core») : ;;
    *) bad=1 ;;
    esac
  done <<< "$names"
  [ "$count" -gt 0 ] && [ "$bad" -eq 0 ] || return 1
  return 0
}

run_trc6() {
  parser_control
  local source="LeanIn/TraceContext.lean" lakefile="lakefile.lean" manifest="lake-manifest.json"
  for f in "$source" "$lakefile" "$manifest"; do
    [ -f "$f" ] || setup_error "required file is absent: $f"
  done
  command -v perl >/dev/null 2>&1 || setup_error "perl is absent (needed to strip Lean comments)"
  command -v grep >/dev/null 2>&1 || setup_error "grep is absent"

  local code forbidden_hits import_count require_count manifest_names
  code="$(strip_lean_comments "$source")" || setup_error "could not read/strip ${source}"
  forbidden_hits="$(printf '%s\n' "$code" | grep -Eic 'otel|opentelemetry|otlp|http|leanin-otel' || true)"
  import_count="$(printf '%s\n' "$code" |
    grep -Ec '^[[:space:]]*(public[[:space:]]+)?import[[:space:]]+' || true)"
  require_count="$(grep -Ec '^[[:space:]]*require[[:space:]]' "$lakefile" || true)"
  manifest_names="$(grep -o '"name": *"[^"]*"' "$manifest" | wc -l | tr -d ' ')"

  # Scratch controls: same detector, allowed Std-only module passes; synthetic OTel/HTTP imports and an
  # OTLP-named declaration are flagged; metadata mutant adding a leanin-otel requirement is flagged.
  cat >"$tmp/allowed.lean" <<'LEAN'
module
public import Std
public section
structure TraceContext where
  traceIdHi : UInt64 := 0
LEAN
  cat >"$tmp/otel-import.lean" <<'LEAN'
module
import OpenTelemetry.Trace
LEAN
  cat >"$tmp/http-import.lean" <<'LEAN'
module
import LeanIn.Http
LEAN
  cat >"$tmp/otlp-decl.lean" <<'LEAN'
module
public import Std
namespace LeanIn
def traceOtlp : Nat := 0
end LeanIn
LEAN
  cat >"$tmp/mutant-lakefile.lean" <<'LAKE'
import Lake
open Lake DSL
package mutant where
require leanin-otel from "leanin-otel"
LAKE
  cat >"$tmp/mutant-manifest.json" <<'JSON'
{"name": "leanin", "packages": [{"name": "leanin-otel"}]}
JSON

  local real_source_rc=0 real_meta_rc=0
  source_detector_clean "$source" || real_source_rc=$?
  metadata_detector_clean "$lakefile" "$manifest" || real_meta_rc=$?
  [ "$real_source_rc" -ne 2 ] || setup_error "source detector could not read its input"
  [ "$real_meta_rc" -ne 2 ] || setup_error "metadata detector could not read its inputs"

  local allowed_rc=0 otel_rc=0 http_rc=0 otlp_rc=0 meta_mutant_rc=0
  source_detector_clean "$tmp/allowed.lean" || allowed_rc=$?
  source_detector_clean "$tmp/otel-import.lean" || otel_rc=$?
  source_detector_clean "$tmp/http-import.lean" || http_rc=$?
  source_detector_clean "$tmp/otlp-decl.lean" || otlp_rc=$?
  metadata_detector_clean "$tmp/mutant-lakefile.lean" "$tmp/mutant-manifest.json" || meta_mutant_rc=$?
  [ "$allowed_rc" -eq 0 ] ||
    setup_error "detector control: the allowed Std-only module was flagged (rc=${allowed_rc})"
  [ "$otel_rc" -eq 1 ] ||
    setup_error "detector control: the synthetic OTel import was not flagged (rc=${otel_rc})"
  [ "$http_rc" -eq 1 ] ||
    setup_error "detector control: the synthetic HTTP import was not flagged (rc=${http_rc})"
  [ "$otlp_rc" -eq 1 ] ||
    setup_error "detector control: the synthetic OTLP declaration was not flagged (rc=${otlp_rc})"
  [ "$meta_mutant_rc" -eq 1 ] ||
    setup_error "detector control: the synthetic leanin-otel metadata dependency was not flagged (rc=${meta_mutant_rc})"

  printf 'role=source-detector|forbiddenHits=%s|imports=%s|allowedControl=pass|otelImport=flagged|httpImport=flagged|otlpDecl=flagged\n' \
    "$forbidden_hits" "$import_count" >&2
  printf 'role=metadata-detector|requires=%s|manifestNames=%s|metadataMutant=flagged\n' \
    "$require_count" "$manifest_names" >&2

  if [ "$real_source_rc" -ne 0 ] || [ "$real_meta_rc" -ne 0 ]; then
    then_failed "the tree imports or declares an OTel/HTTP/OTLP dependency" \
      "sourceDetectorRc=${real_source_rc}" "metadataDetectorRc=${real_meta_rc}" \
      "source=${source}" "lakefile=${lakefile}" "manifest=${manifest}"
  fi

  local record_line="record:tracecontext|case=TRC6|sourceClean=yes|metadataClean=yes|forbiddenHits=${forbidden_hits}|importCount=${import_count}|requireCount=${require_count}|manifestNames=${manifest_names}|allowedControl=pass|otelImportControl=flagged|httpImportControl=flagged|otlpDeclControl=flagged|metadataControl=flagged"
  local -a fields=("${trc6_fields[@]}")
  local body="${record_line#record:tracecontext|case=TRC6|}"
  local expected_body="${expected_trc6#record:tracecontext|case=TRC6|}"
  record_is "$body" "${fields[@]}" || setup_error "TRC6: malformed record shape" "record=[$record_line]"
  assert_expected "$body" "$expected_body"
  printf 'record: %s\n' "$record_line"
}

# --- TRC5 documentation detector over the Local field docstrings -------------------------------------

check_trc5_docs() {
  local basic="LeanIn/Task/Basic.lean"
  [ -r "$basic" ] || setup_error "required file is absent: $basic"
  local region flattened
  region="$(awk '
    /^structure Local where$/ { inlocal = 1; print; next }
    inlocal && /^structure / { exit }
    inlocal { print }
  ' "$basic")"
  [ -n "$region" ] || setup_error "could not extract the Local structure region from $basic"
  flattened="$(printf '%s\n' "$region" | tr '\n\t' '  ' | tr -s ' ')"
  case "$flattened" in
  *'trace : String := ""'*) : ;;
  *) then_failed "Local legacy trace field declaration is missing from the region" "region=[$flattened]" ;;
  esac
  case "$flattened" in
  *'traceContext : TraceContext := {}'*) : ;;
  *) then_failed "Local traceContext field declaration is missing from the region" "region=[$flattened]" ;;
  esac
  case "$flattened" in
  *'Legacy tracing context'*) : ;;
  *) then_failed "Local trace field docstring does not name the legacy tracing context" ;;
  esac
  case "$flattened" in
  *'prefer `traceContext` when it is non-absent'*) : ;;
  *) then_failed "Local docstrings do not state that readers prefer traceContext when non-absent" ;;
  esac
  case "$flattened" in
  *'fall back to this legacy `trace` string only when `traceContext` is absent'*) : ;;
  *) then_failed "Local docstrings do not state the legacy fallback only when traceContext is absent" ;;
  esac
  case "$flattened" in
  *'LeanIn itself reads neither field'*) : ;;
  *) then_failed "Local docstrings do not state that LeanIn itself reads neither field" ;;
  esac
}

# --- BASE: new-surface observation on the archived base revision -------------------------------------

base_lean_search() {
  local pattern="$1" root="$2"
  grep -rnE --include='*.lean' -- "$pattern" "$root" 2>/dev/null || true
}

run_base() {
  command -v git >/dev/null 2>&1 || setup_error "git is absent"
  command -v grep >/dev/null 2>&1 || setup_error "grep is absent"
  command -v tar >/dev/null 2>&1 || setup_error "tar is absent"
  base_tmp="$(mktemp -d)" || setup_error "cannot create a fresh base archive directory"
  case "$base_tmp" in
  "$repo_root"/* | "$repo_root") setup_error "base archive directory is inside the repository: $base_tmp" ;;
  esac
  git archive "$base_rev" | tar -x -C "$base_tmp" ||
    setup_error "could not extract base revision $base_rev into $base_tmp"
  [ -f "$base_tmp/LeanIn/Task/Basic.lean" ] ||
    setup_error "base archive lacks LeanIn/Task/Basic.lean" "base=$base_rev"
  [ -f "$base_tmp/lakefile.lean" ] || setup_error "base archive lacks lakefile.lean" "base=$base_rev"

  local module_abs=no
  [ ! -e "$base_tmp/LeanIn/TraceContext.lean" ] && module_abs=yes

  # Absence evidence: word-bounded search of base Lean sources (and the metadata files) for the typed
  # trace-context module, field, codec helpers and fixed-width ids under any name.
  local absent_pattern='\b(TraceContext|traceContext|traceState|traceparent|tracestate|parseTraceparent|formatTraceparent|parseTracestate|formatTracestate|parseTraceContext|traceIdHi|traceIdLo|spanId|isAbsent)\b'
  local source_hits source_lines
  source_lines="$(base_lean_search "$absent_pattern" "$base_tmp")"
  source_hits="$(printf '%s\n' "$source_lines" | grep -c '^' || true)"
  [ -n "$source_lines" ] || source_hits=0
  local meta_hits=0
  for f in "$base_tmp/lakefile.lean" "$base_tmp/lake-manifest.json"; do
    if [ -f "$f" ] && grep -Eiq "$absent_pattern" "$f"; then meta_hits=$((meta_hits + 1)); fi
  done

  # Detector-validity control: the same recursive word-bounded search detector over the base archive finds
  # known-positive byte-pinned existing Local declarations; fixed-line checks on the one file are secondary.
  local local_file="$base_tmp/LeanIn/Task/Basic.lean"
  local recursive_structure_lines recursive_trace_lines recursive_structure recursive_trace
  recursive_structure_lines="$(base_lean_search 'structure Local where' "$base_tmp")"
  recursive_trace_lines="$(base_lean_search '  trace : String := ""' "$base_tmp")"
  recursive_structure="$(printf '%s\n' "$recursive_structure_lines" | grep -c '^' || true)"
  recursive_trace="$(printf '%s\n' "$recursive_trace_lines" | grep -c '^' || true)"
  [ -n "$recursive_structure_lines" ] || recursive_structure=0
  [ -n "$recursive_trace_lines" ] || recursive_trace=0
  local recursive_control=no
  if [ "$recursive_structure" -gt 0 ] && [ "$recursive_trace" -gt 0 ] &&
    printf '%s\n' "$recursive_structure_lines" | grep -q 'LeanIn/Task/Basic.lean' &&
    printf '%s\n' "$recursive_trace_lines" | grep -q 'LeanIn/Task/Basic.lean'; then
    recursive_control=yes
  fi
  local pinned_field pinned_doc structure_local
  pinned_field="$(grep -cFx -- '  trace : String := ""' "$local_file" || true)"
  pinned_doc="$(grep -cFx -- '  /-- A tracing context: the one string a log line quotes. -/' "$local_file" || true)"
  structure_local="$(grep -cFx -- 'structure Local where' "$local_file" || true)"

  # Equivalent-exposure check: no typed trace fields, codec helpers or W3C header names exist under
  # another name anywhere in base Lean sources, and the base Local has only the legacy String trace field.
  local alt_pattern='\b(traceId|trace_id|spanId|span_id|traceparent|tracestate|tracecontext|traceContext|traceState|isAbsent|w3c)\b'
  local alt_lines alt_hits
  alt_lines="$(base_lean_search "$alt_pattern" "$base_tmp")"
  alt_hits="$(printf '%s\n' "$alt_lines" | grep -c '^' || true)"
  [ -n "$alt_lines" ] || alt_hits=0

  local local_region local_fields region_has_context=no
  local_region="$(awk '
    /^structure Local where$/ { inlocal = 1; print; next }
    inlocal && /^structure / { exit }
    inlocal { print }
  ' "$local_file")"
  local_fields="$(printf '%s\n' "$local_region" | grep -Ec '^  [a-zA-Z][a-zA-Z0-9_]* : ' || true)"
  if printf '%s\n' "$local_region" | grep -Eq 'traceContext|TraceContext|traceState|traceIdHi|traceIdLo|spanId'; then
    region_has_context=yes
  fi
  local exposure_ok=no
  if [ "$module_abs" = yes ] && [ "$source_hits" -eq 0 ] && [ "$meta_hits" -eq 0 ] &&
    [ "$alt_hits" -eq 0 ] && [ "$local_fields" -eq 3 ] && [ "$region_has_context" = no ]; then
    exposure_ok=yes
  fi

  if [ "$recursive_control" != yes ]; then
    setup_error "base recursive detector-validity control failed: the same recursive search over the base archive did not find the pinned Local structure/field" \
      "recursiveStructure=${recursive_structure}" "recursiveTrace=${recursive_trace}"
  fi
  if [ "$pinned_field" -ne 1 ] || [ "$pinned_doc" -ne 1 ] || [ "$structure_local" -ne 1 ]; then
    setup_error "base fixed-line detector-validity control failed: the pinned Local declaration line was not found exactly once" \
      "pinnedField=${pinned_field}" "pinnedDoc=${pinned_doc}" "structureLocal=${structure_local}"
  fi

  printf 'role=absence-evidence-search|baseRev=%s|moduleFileAbsent=%s|identifierHits=%s|metadataHits=%s\n' \
    "$base_rev" "$module_abs" "$source_hits" "$meta_hits" >&2
  printf 'role=detector-validity-control-search|recursiveStructure=%s|recursiveTrace=%s|recursiveControl=%s|pinnedLocalTraceField=%s|pinnedLocalDoc=%s|structureLocal=%s\n' \
    "$recursive_structure" "$recursive_trace" "$recursive_control" "$pinned_field" "$pinned_doc" "$structure_local" >&2
  printf 'role=equivalent-exposure-check|alternativeHits=%s|localFields=%s|localHasTypedContext=%s|exposureOk=%s\n' \
    "$alt_hits" "$local_fields" "$region_has_context" "$exposure_ok" >&2

  local record_line="record:tracecontextbase|case=BASE|baseRev=${base_rev}|moduleFileAbsent=${module_abs}|identifierHits=${source_hits}|metadataHits=${meta_hits}|alternativeHits=${alt_hits}|localFields=${local_fields}|exposureOk=${exposure_ok}|recursiveControl=${recursive_control}|recursiveStructure=${recursive_structure}|recursiveTrace=${recursive_trace}|pinnedLocalTrace=${pinned_field}|pinnedLocalDoc=${pinned_doc}|structureLocal=${structure_local}"
  printf 'record: %s\n' "$record_line"
  if [ "$module_abs" = yes ] && [ "$source_hits" -eq 0 ] && [ "$meta_hits" -eq 0 ] &&
    [ "$alt_hits" -eq 0 ] && [ "$local_fields" -eq 3 ] && [ "$region_has_context" = no ] &&
    [ "$exposure_ok" = yes ] && [ "$recursive_control" = yes ]; then
    printf 'BASE: new surface confirmed at %s (absence evidence, detector-validity control and equivalent-exposure check hold)\n' "$base_rev"
    exit 0
  fi
  then_failed "base observation did not confirm the absent new surface at ${base_rev}" \
    "record=[$record_line]"
}

case "$scenario" in
TRC1) run_probe_scenario trc1_fields expected_trc1 ;;
TRC2) run_probe_scenario trc2_fields expected_trc2 ;;
TRC3) run_probe_scenario trc3_fields expected_trc3 ;;
TRC4) run_probe_scenario trc4_fields expected_trc4 ;;
TRC5)
  check_trc5_docs
  run_probe_scenario trc5_fields expected_trc5
  ;;
TRC6) run_trc6 ;;
BASE) run_base ;;
esac

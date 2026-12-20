#!/usr/bin/env bash
#
# Lean runtime boundary contract checks. See tests/runtime-boundary-contract.md.
#
# The selected scenario reads the model/design/source bytes, builds LeanIn.Model.RuntimeBoundary,
# compiles a temporary Lean checker, or reads an isolated archive of the base revision. Every
# temporary copy, synthetic control, compiled checker, archive and log lives under `mktemp -d`;
# no tracked file is written outside this fixture and its Markdown page. Exit 0: every relation and
# control of the selected scenario holds; exit 1: the selected scenario's own relation failed;
# exit 2: a setup/build/compile/watchdog/parser/detector-control failure; exit 3: the base absence
# observation on an isolated base archive with all three role relations and both near-equivalent
# controls holding.
#
# Usage, from the repository root:
#   nix develop -c bash tests/runtime-boundary-contract.sh RB1
#   nix develop -c bash tests/runtime-boundary-contract.sh RB2
#   nix develop -c bash tests/runtime-boundary-contract.sh RB3
#   nix develop -c bash tests/runtime-boundary-contract.sh RB4
#   nix develop -c bash tests/runtime-boundary-contract.sh RB5
# Any extra argument, including --base-root, is a setup failure (exit 2).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  {
    printf 'runtime-boundary-contract: SETUP ERROR: cannot locate the repository root\n' >&2
    exit 2
  }
cd "$repo_root" || {
  printf 'runtime-boundary-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly base_commit="56fa1406853bf388fa41d2b491af3c15d4578075"
readonly watchdog="${LEANIN_RUNTIME_BOUNDARY_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_RUNTIME_BOUNDARY_BUILD_WATCHDOG:-1800}"

readonly model_rel="LeanIn/Model/RuntimeBoundary.lean"
readonly doc_rel="docs/design/19-runtime-boundary.md"
readonly contract_md_rel="tests/runtime-boundary-contract.md"
readonly contract_sh_rel="tests/runtime-boundary-contract.sh"

scenario="${1:-}"
shift || true
if [ "$#" -gt 0 ]; then
  printf 'runtime-boundary-contract: SETUP ERROR: unexpected argument: %s\n' "$1" >&2
  exit 2
fi

setup_error() {
  printf 'runtime-boundary-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'runtime-boundary-contract: %s assertion failed: %s\n' "${scenario:-preflight}" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
RB1 | RB2 | RB3 | RB4 | RB5) ;;
*)
  setup_error "usage: nix develop -c bash tests/runtime-boundary-contract.sh RB1|RB2|RB3|RB4|RB5"
  ;;
esac

require_file() {
  local path="$1" label="${2:-$1}"
  [ -f "$path" ] || setup_error "required file is absent: $label ($path)"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
case "$tmp" in
"$repo_root" | "$repo_root"/*) setup_error "temporary directory lies inside the repository: $tmp" ;;
esac
trap 'rm -rf "$tmp"' EXIT

# ---------------------------------------------------------------------------------------------------
# Records and parser
# ---------------------------------------------------------------------------------------------------

record_field_value() {
  # record_field_value <record> <key> — the single nonempty key=value value; return 1 otherwise.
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

validate_record() {
  # validate_record <record> <scenario-prefix> <role> — structure: prefix|role=...|k=v...|done=1.
  local rec="$1" prefix="$2" role="$3"
  local -a parts=()
  [ -n "$rec" ] || return 1
  case "$rec" in
  *'|'*) ;;
  *) return 1 ;;
  esac
  IFS='|' read -r -a parts <<<"$rec"
  [ "${#parts[@]}" -ge 3 ] || return 1
  [ "${parts[0]}" = "$prefix" ] || return 1
  [ "${parts[1]}" = "role=$role" ] || return 1
  local last=$((${#parts[@]} - 1))
  [ "${parts[$last]}" = "done=1" ] || return 1
  local -A seen=()
  local i tok key val
  for ((i = 2; i < last; i++)); do
    tok="${parts[$i]}"
    case "$tok" in
    *=*) ;;
    *) return 1 ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    [ -n "$key" ] && [ -n "$val" ] || return 1
    [ -z "${seen[$key]:-}" ] || return 1
    seen[$key]=1
  done
  [ -z "${seen[done]:-}" ] || return 1
  [ -z "${seen[role]:-}" ] || return 1
  return 0
}

escape_regex() {
  printf '%s' "$1" | sed -E 's/[][(){}.^$*+?|\\]/\\&/g'
}

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(record_field_value "$rec" "$key")" || setup_error "record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] || assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

assert_record_fields() {
  local rec="$1" prefix="$2" role="$3"
  shift 3
  validate_record "$rec" "$prefix" "$role" || setup_error "malformed or repeated $prefix|role=$role record" "record: [$rec]"
  local pair
  for pair in "$@"; do
    assert_field "$rec" "${pair%%=*}" "${pair#*=}"
  done
}

emit_checked_record() {
  local rec="$1" prefix="$2" role="$3"
  shift 3
  assert_record_fields "$rec" "$prefix" "$role" "$@"
  printf '%s\n' "$rec"
}

field_value_equals() {
  local rec="$1" key="$2" want="$3" got
  got="$(record_field_value "$rec" "$key")" || return 2
  [ "$got" = "$want" ]
}

extract_single_record() {
  # extract_single_record <logfile> <prefix> <role> <outfile>; return 2 if count != 1.
  local file="$1" prefix="$2" role="$3" out="$4" pattern count
  pattern="${prefix}|role=${role}|"
  count="$(grep -Fc -- "$pattern" "$file" 2>/dev/null || true)"
  if [ "$count" -ne 1 ]; then
    printf 'count=%s\n' "$count" >"$out"
    return 2
  fi
  grep -F -- "$pattern" "$file" | head -n 1 >"$out"
  return 0
}

exact_record_keys_check() {
  # exact_record_keys_check <record> <prefix> <role> <key...>: keys after role exactly match.
  local rec="$1" prefix="$2" role="$3"
  shift 3
  validate_record "$rec" "$prefix" "$role" || return 1
  local -a parts=()
  IFS='|' read -r -a parts <<<"$rec"
  local last=$((${#parts[@]} - 1))
  local -a actual=() expected=()
  local i tok
  for ((i = 2; i < last; i++)); do
    tok="${parts[$i]}"
    actual+=("${tok%%=*}")
  done
  for tok in "$@"; do expected+=("$tok"); done
  local a e
  a="$(printf '%s\n' "${actual[@]}" | sort)"
  e="$(printf '%s\n' "${expected[@]}" | sort)"
  [ "$a" = "$e" ]
}

# ---------------------------------------------------------------------------------------------------
# Source stripping and source detectors
# ---------------------------------------------------------------------------------------------------

strip_lean_source() {
  # strip_lean_source <raw-in> <stripped-out> — remove comments and string contents; return 3 if a
  # block comment or string is unterminated.
  perl -0777 -e '
    local $/;
    my $s = <STDIN>;
    my $out = "";
    my $i = 0;
    my $n = length($s);
    my $depth = 0;
    my $bad = 0;
    while ($i < $n) {
      my $c = substr($s, $i, 1);
      my $c2 = substr($s, $i, 2);
      if ($depth > 0) {
        if ($c2 eq "/-") { $depth++; $out .= "  "; $i += 2; next; }
        if ($c2 eq "-/") { $depth--; $out .= "  "; $i += 2; next; }
        $out .= ($c eq "\n" ? "\n" : " ");
        $i++;
        next;
      }
      if ($c2 eq "--") {
        while ($i < $n && substr($s, $i, 1) ne "\n") { $out .= " "; $i++; }
        next;
      }
      if ($c2 eq "/-") { $depth++; $out .= "  "; $i += 2; next; }
      if ($c eq "\"") {
        $out .= " ";
        $i++;
        my $closed = 0;
        while ($i < $n) {
          my $ch = substr($s, $i, 1);
          if ($ch eq "\\") {
            my $nx = ($i + 1 < $n) ? substr($s, $i + 1, 1) : "";
            $out .= ($nx eq "\n" ? " \n" : "  ");
            $i += 2;
            next;
          }
          if ($ch eq "\"") { $out .= " "; $i++; $closed = 1; last; }
          $out .= ($ch eq "\n" ? "\n" : " ");
          $i++;
        }
        $bad = 1 unless $closed;
        next;
      }
      $out .= $c;
      $i++;
    }
    $bad = 1 if $depth > 0;
    print $out;
    exit($bad ? 3 : 0);
  ' <"$1" >"$2"
}

source_detector() {
  # source_detector <raw-model-file> <outdir>
  # Return 0 accepted structure; 1 header/import rejection (reason file); 3 strip/inventory failure.
  local raw="$1" out="$2"
  mkdir -p "$out" || return 3
  local stripped="$out/stripped.lean"
  strip_lean_source "$raw" "$stripped" || {
    printf 'unterminated comment or string in %s\n' "$raw" >"$out/reason"
    return 3
  }
  local reason="$out/reason"
  : >"$reason"
  local bad_header=0
  local module_count import_total import_good namespace_count import_lines
  module_count="$(grep -cxE '^module$' "$stripped" || true)"
  import_total="$(grep -cE '^[[:space:]]*(public[[:space:]]+)?import[[:space:]]' "$stripped" || true)"
  import_good="$(grep -cxE '^public import Std$' "$stripped" || true)"
  namespace_count="$(grep -cxE '^namespace LeanIn\.Model\.RuntimeBoundary$' "$stripped" || true)"
  if [ "$module_count" -ne 1 ]; then
    printf 'module header count=%s expected 1\n' "$module_count" >>"$reason"
    bad_header=1
  fi
  if [ "$import_total" -ne 1 ] || [ "$import_good" -ne 1 ]; then
    import_lines="$(grep -nE '^[[:space:]]*(public[[:space:]]+)?import[[:space:]]' "$stripped" | tr '\n' ';' || true)"
    printf 'import lines count=%s publicStdCount=%s expected single public import Std: %s\n' \
      "$import_total" "$import_good" "$import_lines" >>"$reason"
    bad_header=1
  fi
  if [ "$namespace_count" -ne 1 ]; then
    printf 'namespace LeanIn.Model.RuntimeBoundary count=%s expected 1\n' "$namespace_count" >>"$reason"
    bad_header=1
  fi
  if [ "$bad_header" -ne 0 ]; then
    return 1
  fi

  local inv="$out/inventory.tsv"
  if ! awk '
    {
      raw = $0
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line == "") next
      if (line ~ /^(private[[:space:]]+)?theorem[[:space:]]+/) {
        priv = (line ~ /^private[[:space:]]+/) ? "private" : "public"
        sub(/^(private[[:space:]]+)?theorem[[:space:]]+/, "", line)
        if (line ~ /^[A-Za-z_][A-Za-z0-9_'"'"'.]*/) {
          match(line, /^[A-Za-z_][A-Za-z0-9_'"'"'.]*/)
          name = substr(line, 1, RLENGTH)
          print priv "\t" name
        } else {
          print "inventory error: unclassified theorem declaration: " raw > "/dev/stderr"
          bad = 1
        }
      } else if (line ~ /(^|[^A-Za-z0-9_.])(theorem|lemma)([^A-Za-z0-9_]|$)/) {
        print "inventory error: unclassified theorem/lemma mention: " raw > "/dev/stderr"
        bad = 1
      }
    }
    END { if (bad) exit 3 }
  ' "$stripped" >"$inv" 2>"$out/inventory.err"; then
    return 3
  fi
  awk -F'\t' '$1 == "public" { print $2 }' "$inv" >"$out/public.txt"
  awk -F'\t' '$1 == "private" { print $2 }' "$inv" >"$out/private.txt"
  return 0
}

declare -a rb1_shell_theorems=(
  shell_initial_inv shell_step_inv shell_reachable_inv
  borrowed_accept_retains_once owned_accept_moves_reference
  borrowed_refusal_keeps_reference owned_refusal_returns_reference
  publish_requires_marked_and_initialized unmarked_publish_refused
  publish_after_destroy_refused mark_after_destroy_refused
  retain_at_zero_refs_refused owned_accept_zero_refs_refused
  finalize_requires_quiescence destroy_idempotent finalize_idempotent
  destroy_then_finalize_releases_once_witness finalize_only_releases_once_witness
  shell_publication_witness shell_mutant_unmarked_publish_breaks
  shell_mutant_double_drop_breaks shell_mutant_early_finalize_breaks
)
declare -a rb1_class_theorems=(
  class_initial_inv class_step_inv class_reachable_inv
  class_register_once class_register_idempotent
  class_conflicting_registration_refused class_register_witness
  class_mutant_double_register_breaks class_mutant_unregistered_count_breaks
)
declare -a rb1_foreach_theorems=(
  foreach_initial_inv foreach_step_inv foreach_reachable_inv
  foreach_empty_reports_none foreach_empty_hides_stored_payload_witness
  foreach_explicit_root_witness foreach_duplicate_root_refused
  foreach_mutant_empty_reports_payload_breaks foreach_mutant_dropped_root_breaks
)
declare -a rb1_root_theorems=(
  root_initial_inv root_step_inv root_reachable_inv
  root_publish_requires_mark_and_authority root_destroy_drains_residual_credits
  root_double_release_refused root_publish_after_destroy_refused
  root_publish_then_destroy_witness root_mutant_double_release_breaks
  root_mutant_credit_after_destroy_breaks
)
declare -a rb1_register_theorems=(
  boundaryAssumptionRegister_nodup boundaryAssumptionRegister_complete
  boundaryAssumptionRegister_class_counts boundaryLimitRegister_nodup
  boundaryLimitRegister_complete boundaryMissingDependencies_subset
)
declare -a rb1_private_helpers=(
  shell_destroy_destroyed shell_step_destroy_eq shell_destroy_inv shell_finalize_inv
)
declare -a rb2_refusal_theorems=(
  unmarked_publish_refused publish_after_destroy_refused mark_after_destroy_refused
  retain_at_zero_refs_refused owned_accept_zero_refs_refused
  finalize_requires_quiescence class_conflicting_registration_refused
  foreach_duplicate_root_refused root_double_release_refused
  root_publish_after_destroy_refused
)
declare -a rb2_mutation_theorems=(
  shell_mutant_unmarked_publish_breaks shell_mutant_double_drop_breaks
  shell_mutant_early_finalize_breaks class_mutant_double_register_breaks
  class_mutant_unregistered_count_breaks
  foreach_mutant_empty_reports_payload_breaks foreach_mutant_dropped_root_breaks
  root_mutant_double_release_breaks root_mutant_credit_after_destroy_breaks
)

write_expected_theorems() {
  # write_expected_theorems <outdir>
  local out="$1"
  mkdir -p "$out"
  printf '%s\n' "${rb1_shell_theorems[@]}" | sed '/^$/d' | sort -u >"$out/exp-shell.sorted"
  printf '%s\n' "${rb1_class_theorems[@]}" | sed '/^$/d' | sort -u >"$out/exp-class.sorted"
  printf '%s\n' "${rb1_foreach_theorems[@]}" | sed '/^$/d' | sort -u >"$out/exp-foreach.sorted"
  printf '%s\n' "${rb1_root_theorems[@]}" | sed '/^$/d' | sort -u >"$out/exp-root.sorted"
  printf '%s\n' "${rb1_register_theorems[@]}" | sed '/^$/d' | sort -u >"$out/exp-register.sorted"
  cat "$out/exp-shell.sorted" "$out/exp-class.sorted" "$out/exp-foreach.sorted" \
    "$out/exp-root.sorted" "$out/exp-register.sorted" | sort -u >"$out/exp-public.sorted"
  printf '%s\n' "${rb1_private_helpers[@]}" | sed '/^$/d' | sort -u >"$out/exp-private.sorted"
  printf '%s\n' "${rb2_refusal_theorems[@]}" | sed '/^$/d' | sort -u >"$out/exp-refusal.sorted"
  printf '%s\n' "${rb2_mutation_theorems[@]}" | sed '/^$/d' | sort -u >"$out/exp-mutation.sorted"
}

compare_manifest() {
  # compare_manifest <outdir> <logfile>: 0 exact manifest, 1 mismatch.
  local out="$1" log="$2"
  write_expected_theorems "$out"
  sort "$out/public.txt" >"$out/public.sorted"
  sort "$out/private.txt" >"$out/private.sorted"
  : >"$log"
  local failed=0 item
  local dup
  dup="$(uniq -d "$out/public.sorted" | tr '\n' ' ' || true)"
  if [ -n "$dup" ]; then printf 'duplicate public theorem names: %s\n' "$dup" >>"$log"; failed=1; fi
  dup="$(uniq -d "$out/private.sorted" | tr '\n' ' ' || true)"
  if [ -n "$dup" ]; then printf 'duplicate private helper names: %s\n' "$dup" >>"$log"; failed=1; fi
  sort -u "$out/public.sorted" >"$out/public.uniq"
  sort -u "$out/private.sorted" >"$out/private.uniq"
  local missing extra
  missing="$(comm -23 "$out/exp-public.sorted" "$out/public.uniq" | tr '\n' ' ')"
  extra="$(comm -13 "$out/exp-public.sorted" "$out/public.uniq" | tr '\n' ' ')"
  if [ -n "$missing" ]; then printf 'missing public theorems: %s\n' "$missing" >>"$log"; failed=1; fi
  if [ -n "$extra" ]; then printf 'extra public theorems: %s\n' "$extra" >>"$log"; failed=1; fi
  missing="$(comm -23 "$out/exp-private.sorted" "$out/private.uniq" | tr '\n' ' ')"
  extra="$(comm -13 "$out/exp-private.sorted" "$out/private.uniq" | tr '\n' ' ')"
  if [ -n "$missing" ]; then printf 'missing private helpers: %s\n' "$missing" >>"$log"; failed=1; fi
  if [ -n "$extra" ]; then printf 'extra private helpers: %s\n' "$extra" >>"$log"; failed=1; fi
  return "$failed"
}

source_token_counts() {
  # source_token_counts <stripped-file> — prints eight `key=count` fields separated by `|`.
  local file="$1"
  local sorry admit axiom extern_attr unsafe ffi io libuv
  sorry="$(grep -oE '\bsorry(Ax)?\b' "$file" 2>/dev/null | wc -l | tr -d ' ')"
  admit="$(grep -oE '\badmit\b' "$file" 2>/dev/null | wc -l | tr -d ' ')"
  axiom="$(grep -oE '\baxiom\b' "$file" 2>/dev/null | wc -l | tr -d ' ')"
  extern_attr="$(grep -oE '@\[extern\b' "$file" 2>/dev/null | wc -l | tr -d ' ')"
  unsafe="$(grep -oE '\bunsafe\b' "$file" 2>/dev/null | wc -l | tr -d ' ')"
  ffi="$(grep -oE '\bFFI\b' "$file" 2>/dev/null | wc -l | tr -d ' ')"
  io="$(grep -oE '\bIO\b' "$file" 2>/dev/null | wc -l | tr -d ' ')"
  libuv="$(grep -oiE '\blibuv\b' "$file" 2>/dev/null | wc -l | tr -d ' ')"
  printf 'sorry=%s|admit=%s|axiom=%s|externAttr=%s|unsafe=%s|ffi=%s|io=%s|libuv=%s' \
    "$sorry" "$admit" "$axiom" "$extern_attr" "$unsafe" "$ffi" "$io" "$libuv"
}

source_forbidden_any() {
  # source_forbidden_any <counts-fields>: 0 if any token count > 0, 1 if all zero.
  local fields="$1" pair
  while IFS= read -r pair; do
    [ "${pair#*=}" -eq 0 ] || return 0
  done < <(printf '%s\n' "$fields" | tr '|' '\n')
  return 1
}

# ---------------------------------------------------------------------------------------------------
# Lean build and checker helpers
# ---------------------------------------------------------------------------------------------------

run_lake_build() {
  local work="$1" rc=0
  timeout "$build_watchdog" lake build LeanIn.Model.RuntimeBoundary >"$work/build.log" 2>&1
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "lake build LeanIn.Model.RuntimeBoundary exceeded its watchdog ($build_watchdog s)"
  fi
  [ "$rc" -eq 0 ] || setup_error "lake build LeanIn.Model.RuntimeBoundary failed (exit $rc)" \
    "$(tail -n 30 "$work/build.log")"
}

run_lean_checker() {
  # run_lean_checker <lean-file> <log> <label> <seconds>: returns lean's status; 124 -> setup error.
  local file="$1" log="$2" label="$3" seconds="${4:-$build_watchdog}" rc=0
  timeout "$seconds" lake env lean "$file" >"$log" 2>&1
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "$label exceeded its watchdog ($seconds s)"
  fi
  return "$rc"
}

# =====================================================================================================
# RB1 — model build, declaration presence and compiled positive controls
# =====================================================================================================

run_rb1() {
  local work="$tmp/work-rb1"
  mkdir -p "$work" || setup_error "cannot create RB1 work directory"
  require_file "$model_rel"

  local srcwork="$work/source" sdr=0
  source_detector "$model_rel" "$srcwork" || sdr=$?
  if [ "$sdr" -eq 3 ]; then
    setup_error "cannot strip or classify declarations in $model_rel" \
      "$(cat "$srcwork/reason" 2>/dev/null || true)" \
      "$(cat "$srcwork/inventory.err" 2>/dev/null || true)"
  fi
  if [ "$sdr" -ne 0 ]; then
    assertion_failed "model header/import relation failed" "$(cat "$srcwork/reason" 2>/dev/null || true)"
  fi
  if ! compare_manifest "$srcwork" "$srcwork/manifest.log"; then
    assertion_failed "source declaration manifest mismatch" "$(cat "$srcwork/manifest.log")"
  fi

  local shell_n class_n foreach_n root_n register_n total_n private_n
  shell_n="$(comm -12 "$srcwork/exp-shell.sorted" "$srcwork/public.uniq" | wc -l | tr -d ' ')"
  class_n="$(comm -12 "$srcwork/exp-class.sorted" "$srcwork/public.uniq" | wc -l | tr -d ' ')"
  foreach_n="$(comm -12 "$srcwork/exp-foreach.sorted" "$srcwork/public.uniq" | wc -l | tr -d ' ')"
  root_n="$(comm -12 "$srcwork/exp-root.sorted" "$srcwork/public.uniq" | wc -l | tr -d ' ')"
  register_n="$(comm -12 "$srcwork/exp-register.sorted" "$srcwork/public.uniq" | wc -l | tr -d ' ')"
  total_n="$(wc -l <"$srcwork/public.uniq" | tr -d ' ')"
  private_n="$(wc -l <"$srcwork/private.uniq" | tr -d ' ')"
  local inv_rec="rb1|role=source-inventory|shellTheorems=$shell_n|classTheorems=$class_n|foreachTheorems=$foreach_n|rootTheorems=$root_n|registerTheorems=$register_n|totalTheorems=$total_n|privateHelpers=$private_n|done=1"
  emit_checked_record "$inv_rec" rb1 source-inventory \
    shellTheorems=22 classTheorems=9 foreachTheorems=9 rootTheorems=10 \
    registerTheorems=6 totalTheorems=56 privateHelpers=4

  run_lake_build "$work"

  local -a decls=(
    ChildRoot RefKind ForeachKind ForeachKind.reportedRoots ShellState shellInitial
    ShellState.destroy ShellState.finalize ShellOp ShellStep ShellInv ShellReachable
    ClassState classInitial ClassOp ClassStep ClassInv ClassReachable
    ForeachState foreachInitial ForeachOp ForeachStep ForeachInv ForeachReachable
    RootState rootInitial RootOp RootStep RootInv RootReachable
    BoundaryAssumptionId BoundaryAssumptionClass boundaryAssumptionClass
    boundaryAssumptionRegister BoundaryLimitId boundaryLimitRegister
    boundaryAssumptionMissingDependencies
    shellMutUnmarkedPublish shellMutDoubleDrop shellMutEarlyFinalize
    classMutDoubleRegister classMutUnregisteredCount
    foreachMutEmptyReportsPayload foreachMutDroppedExplicitRoot
    rootMutDoubleRelease rootMutCreditAfterDestroy
  )
  decls+=("${rb1_shell_theorems[@]}" "${rb1_class_theorems[@]}" "${rb1_foreach_theorems[@]}" \
    "${rb1_root_theorems[@]}" "${rb1_register_theorems[@]}")
  {
    printf 'import Lean\nimport LeanIn.Model.RuntimeBoundary\n\nopen LeanIn.Model.RuntimeBoundary\n\n'
    local d
    for d in "${decls[@]}"; do printf '#check @%s\n' "$d"; done
    cat <<'LEAN'

def rb1Bool (b : Bool) : Nat := if b then 1 else 0

#eval IO.println s!"rb1|role=positive-model|shellInitialRefs={shellInitial.refs}|shellInitialMarked={rb1Bool shellInitial.marked}|shellInitialInitialized={rb1Bool shellInitial.initialized}|shellInitialPublished={rb1Bool shellInitial.published}|shellInitialDestroyed={rb1Bool shellInitial.destroyed}|shellInitialFinalized={rb1Bool shellInitial.finalized}|shellInitialResidual={rb1Bool shellInitial.residual}|shellInitialDrops={shellInitial.drops}|shellDestroyDrops={(shellInitial.destroy).drops}|shellDestroyDestroyed={rb1Bool (shellInitial.destroy).destroyed}|shellDestroyResidual={rb1Bool (shellInitial.destroy).residual}|shellDoubleDestroyDrops={((shellInitial.destroy).destroy).drops}|shellFinalizeDrops={(shellInitial.finalize).drops}|shellDestroyThenFinalizeDrops={((shellInitial.destroy).finalize).drops}|classInitialRegistered={rb1Bool classInitial.registered}|classInitialRegistrations={classInitial.registrations}|classInitialForeachEmpty={rb1Bool (classInitial.foreachKind = ForeachKind.empty)}|foreachEmptyReported={(ForeachKind.empty.reportedRoots).length}|foreachExplicitReported={((ForeachKind.explicitRoots [ChildRoot.mk 3, ChildRoot.mk 4]).reportedRoots).length}|rootInitialCredits={rootInitial.payloadCredits}|rootInitialDrops={rootInitial.payloadDrops}|rootInitialTotal={rootInitial.publishedTotal}|done=1"

def rb1PlatformCount : Nat :=
  (boundaryAssumptionRegister.filter
    (fun a => boundaryAssumptionClass a = .platformGuarantee)).length

def rb1DutyCount : Nat :=
  (boundaryAssumptionRegister.filter
    (fun a => boundaryAssumptionClass a = .implementationDuty)).length

#eval IO.println s!"rb1|role=register-positive|assumptionCount={boundaryAssumptionRegister.length}|platformCount={rb1PlatformCount}|dutyCount={rb1DutyCount}|limitCount={boundaryLimitRegister.length}|classCountMatch={rb1Bool (rb1PlatformCount = 5 && rb1DutyCount = 5)}|done=1"
LEAN
  } >"$work/RB1Checker.lean"

  local crc=0
  run_lean_checker "$work/RB1Checker.lean" "$work/RB1Checker.log" "RB1 temporary checker" || crc=$?
  [ "$crc" -eq 0 ] || setup_error "RB1 temporary checker failed to compile (exit $crc)" \
    "$(grep -n -m 30 -E 'error:|unknown identifier|type mismatch' "$work/RB1Checker.log" || true)" \
    "$(tail -n 25 "$work/RB1Checker.log")"

  local recfile="$work/positive.rec" rec erc=0
  extract_single_record "$work/RB1Checker.log" rb1 positive-model "$recfile" || erc=$?
  [ "$erc" -eq 0 ] || setup_error "expected exactly one rb1 positive-model record (count=$(cat "$recfile" 2>/dev/null))" \
    "$(tail -n 20 "$work/RB1Checker.log")"
  rec="$(head -n 1 "$recfile")"
  emit_checked_record "$rec" rb1 positive-model \
    shellInitialRefs=1 shellInitialMarked=0 shellInitialInitialized=0 \
    shellInitialPublished=0 shellInitialDestroyed=0 shellInitialFinalized=0 \
    shellInitialResidual=1 shellInitialDrops=0 \
    shellDestroyDrops=1 shellDestroyDestroyed=1 shellDestroyResidual=0 \
    shellDoubleDestroyDrops=1 shellFinalizeDrops=1 shellDestroyThenFinalizeDrops=1 \
    classInitialRegistered=0 classInitialRegistrations=0 classInitialForeachEmpty=1 \
    foreachEmptyReported=0 foreachExplicitReported=2 \
    rootInitialCredits=0 rootInitialDrops=0 rootInitialTotal=0

  recfile="$work/register.rec"
  erc=0
  extract_single_record "$work/RB1Checker.log" rb1 register-positive "$recfile" || erc=$?
  [ "$erc" -eq 0 ] || setup_error "expected exactly one rb1 register-positive record (count=$(cat "$recfile" 2>/dev/null))" \
    "$(tail -n 20 "$work/RB1Checker.log")"
  rec="$(head -n 1 "$recfile")"
  emit_checked_record "$rec" rb1 register-positive \
    assumptionCount=10 platformCount=5 dutyCount=5 limitCount=5 classCountMatch=1

  # Same-run source detector controls.
  local ctl="$work/controls"
  mkdir -p "$ctl" || setup_error "cannot create RB1 control directory"

  cp "$model_rel" "$ctl/clean.lean"
  local cdr=0
  source_detector "$ctl/clean.lean" "$ctl/clean-out" || cdr=$?
  if [ "$cdr" -ne 0 ]; then
    setup_error "RB1 clean-copy source detector control rejected the clean copy" "$(cat "$ctl/clean-out/reason" 2>/dev/null || true)"
  fi
  if ! compare_manifest "$ctl/clean-out" "$ctl/clean.log"; then
    setup_error "RB1 clean-copy manifest control rejected the clean copy" "$(cat "$ctl/clean.log")"
  fi
  emit_checked_record 'rb1|role=detector-control|case=clean-copy|accepted=1|done=1' rb1 detector-control accepted=1

  cp "$model_rel" "$ctl/extra.lean"
  printf '\ntheorem rb1_extra_unapproved : True := trivial\n' >>"$ctl/extra.lean"
  cdr=0
  source_detector "$ctl/extra.lean" "$ctl/extra-out" || cdr=$?
  if [ "$cdr" -eq 0 ]; then
    compare_manifest "$ctl/extra-out" "$ctl/extra.log" || cdr=$?
  fi
  if [ "$cdr" -eq 0 ]; then
    setup_error "RB1 extra-theorem source detector control was accepted"
  fi
  emit_checked_record 'rb1|role=detector-control|case=extra-theorem|rejected=1|done=1' rb1 detector-control rejected=1

  cp "$model_rel" "$ctl/missing.lean"
  perl -0pi -e 's/theorem shell_initial_inv/theorem shell_initial_inv_renamed/' "$ctl/missing.lean"
  cdr=0
  source_detector "$ctl/missing.lean" "$ctl/missing-out" || cdr=$?
  if [ "$cdr" -eq 0 ]; then
    compare_manifest "$ctl/missing-out" "$ctl/missing.log" || cdr=$?
  fi
  if [ "$cdr" -eq 0 ]; then
    setup_error "RB1 missing-theorem source detector control was accepted"
  fi
  emit_checked_record 'rb1|role=detector-control|case=missing-theorem|rejected=1|done=1' rb1 detector-control rejected=1

  cp "$model_rel" "$ctl/wrong-import.lean"
  perl -0pi -e 's/^public import Std$/public import LeanInCore.Model.RuntimeContract/m' "$ctl/wrong-import.lean"
  cdr=0
  source_detector "$ctl/wrong-import.lean" "$ctl/wrong-import-out" || cdr=$?
  if [ "$cdr" -eq 0 ]; then
    setup_error "RB1 wrong-import source detector control was accepted"
  fi
  emit_checked_record 'rb1|role=detector-control|case=wrong-import|rejected=1|done=1' rb1 detector-control rejected=1

  # Record parser self-controls.
  local bad_rec
  bad_rec='rb1|role=source-inventory|shellTheorems=22|shellTheorems=22|done=1'
  if validate_record "$bad_rec" rb1 source-inventory; then
    setup_error "RB1 record parser accepted a duplicate-field record"
  fi
  emit_checked_record 'rb1|role=parser-control|case=duplicate-field|rejected=1|done=1' rb1 parser-control rejected=1
  bad_rec='rb1|role=source-inventory|shellTheorems=22'
  if validate_record "$bad_rec" rb1 source-inventory; then
    setup_error "RB1 record parser accepted a missing-field record"
  fi
  emit_checked_record 'rb1|role=parser-control|case=missing-field|rejected=1|done=1' rb1 parser-control rejected=1
  bad_rec='rb1|role=source-inventory|shellTheorems=22|empty=|done=1'
  if validate_record "$bad_rec" rb1 source-inventory; then
    setup_error "RB1 record parser accepted an empty-field record"
  fi
  emit_checked_record 'rb1|role=parser-control|case=empty-field|rejected=1|done=1' rb1 parser-control rejected=1
  bad_rec='rb1|role=source-inventory|shellTheorems=21|totalTheorems=56|done=1'
  if field_value_equals "$bad_rec" shellTheorems 22; then
    setup_error "RB1 record parser accepted an altered field value"
  fi
  emit_checked_record 'rb1|role=parser-control|case=altered-field-value|rejected=1|done=1' rb1 parser-control rejected=1
  local dup_log="$ctl/duplicate-records.log" missing_log="$ctl/missing-records.log" exp_rec="$ctl/parser.rec"
  printf '%s\n%s\n' "$inv_rec" "$inv_rec" >"$dup_log"
  if extract_single_record "$dup_log" rb1 source-inventory "$exp_rec"; then
    setup_error "RB1 record parser accepted a duplicated record"
  fi
  emit_checked_record 'rb1|role=parser-control|case=duplicate-record|rejected=1|done=1' rb1 parser-control rejected=1
  : >"$missing_log"
  if extract_single_record "$missing_log" rb1 source-inventory "$exp_rec"; then
    setup_error "RB1 record parser accepted a missing record"
  fi
  emit_checked_record 'rb1|role=parser-control|case=missing-record|rejected=1|done=1' rb1 parser-control rejected=1
}

# =====================================================================================================
# RB2 — negative, refusal and mutation controls
# =====================================================================================================

source_mutation_record() {
  # source_mutation_record <raw-model-file> <outdir> <outfile>: return 0 on parse, 1 on failure.
  local raw="$1" outdir="$2" outfile="$3"
  mkdir -p "$outdir" || return 1
  local stripped="$outdir/source.stripped"
  strip_lean_source "$raw" "$stripped" || return 1
  perl - "$stripped" "$outfile" <<'PERL'
use strict;
use warnings;
my ($file, $out) = @ARGV;
open my $fh, '<', $file or die "cannot open $file: $!\n";
local $/;
my $src = <$fh>;
close $fh;
sub def_body {
  my ($name) = @_;
  if ($src =~ /(?:^|\n)[ \t]*def\s+\Q$name\E\s*:[^:]*:=\s*\{([^}]*)\}/s) {
    return $1;
  }
  return undef;
}
sub raw_field {
  my ($body, $field) = @_;
  return undef unless defined $body;
  my $b = $body;
  $b =~ s/\s+/ /g;
  $b =~ s/^\s+//;
  $b =~ s/\s+$//;
  if ($b =~ /(?:^|,|\bwith)\s*\Q$field\E\s*:=\s*(.*?)(?=,\s*[A-Za-z_][A-Za-z0-9_]*\s*:=|$)/) {
    my $v = $1;
    $v =~ s/\s+$//;
    return $v;
  }
  return undef;
}
sub nat_of {
  my ($v, $d) = @_;
  return $d unless defined $v;
  $v =~ s/\s+//g;
  die "unparsed nat value [$v]\n" unless $v =~ /^[0-9]+$/;
  return 0 + $v;
}
sub bool_of {
  my ($v, $d) = @_;
  return $d unless defined $v;
  $v =~ s/\s+//g;
  return 1 if $v eq 'true';
  return 0 if $v eq 'false';
  die "unparsed bool value [$v]\n";
}
sub list_len_of {
  my ($v, $d) = @_;
  return $d unless defined $v;
  die "unparsed list value [$v]\n" unless $v =~ /\[.*\]/s;
  my $n = 0;
  $n++ while $v =~ /ChildRoot\.mk/g;
  return $n;
}
my $b;
$b = def_body('shellMutUnmarkedPublish'); die "missing shellMutUnmarkedPublish\n" unless defined $b;
my $shellUnmarkedPublished = bool_of(raw_field($b, 'published'), 0);
my $shellUnmarkedMarked = bool_of(raw_field($b, 'marked'), 0);
$b = def_body('shellMutDoubleDrop'); die "missing shellMutDoubleDrop\n" unless defined $b;
my $shellDoubleDropDrops = nat_of(raw_field($b, 'drops'), 0);
$b = def_body('shellMutEarlyFinalize'); die "missing shellMutEarlyFinalize\n" unless defined $b;
my $shellEarlyFinalizeRefs = nat_of(raw_field($b, 'refs'), 1);
$b = def_body('classMutDoubleRegister'); die "missing classMutDoubleRegister\n" unless defined $b;
my $classDoubleRegistrations = nat_of(raw_field($b, 'registrations'), 0);
$b = def_body('classMutUnregisteredCount'); die "missing classMutUnregisteredCount\n" unless defined $b;
my $classUnregisteredRegistered = bool_of(raw_field($b, 'registered'), 0);
$b = def_body('foreachMutEmptyReportsPayload'); die "missing foreachMutEmptyReportsPayload\n" unless defined $b;
my $foreachEmptyReported = list_len_of(raw_field($b, 'reported'), 0);
$b = def_body('foreachMutDroppedExplicitRoot'); die "missing foreachMutDroppedExplicitRoot\n" unless defined $b;
my $foreachDroppedReported = list_len_of(raw_field($b, 'reported'), 0);
$b = def_body('rootMutDoubleRelease'); die "missing rootMutDoubleRelease\n" unless defined $b;
my $rootDoubleCredits = nat_of(raw_field($b, 'payloadCredits'), 0);
$b = def_body('rootMutCreditAfterDestroy'); die "missing rootMutCreditAfterDestroy\n" unless defined $b;
my $rootAfterDestroyCredits = nat_of(raw_field($b, 'payloadCredits'), 0);
open my $of, '>', $out or die "cannot write $out: $!\n";
print $of "rb2|role=source-mutation|shellUnmarkedPublished=$shellUnmarkedPublished|shellUnmarkedMarked=$shellUnmarkedMarked|shellDoubleDropDrops=$shellDoubleDropDrops|shellEarlyFinalizeRefs=$shellEarlyFinalizeRefs|classDoubleRegistrations=$classDoubleRegistrations|classUnregisteredRegistered=$classUnregisteredRegistered|foreachEmptyReported=$foreachEmptyReported|foreachDroppedReported=$foreachDroppedReported|rootDoubleCredits=$rootDoubleCredits|rootAfterDestroyCredits=$rootAfterDestroyCredits|done=1\n";
close $of;
PERL
}

mutation_mismatches() {
  # mutation_mismatches <record> <logfile>: writes mismatches to log; return 0 if exact, 1 if mismatch.
  local rec="$1" log="$2"
  local -a expected=(
    shellUnmarkedPublished=1 shellUnmarkedMarked=0 shellDoubleDropDrops=2
    shellEarlyFinalizeRefs=1 classDoubleRegistrations=2
    classUnregisteredRegistered=0 foreachEmptyReported=1
    foreachDroppedReported=1 rootDoubleCredits=2 rootAfterDestroyCredits=1
  )
  : >"$log"
  local failed=0 pair key want got
  for pair in "${expected[@]}"; do
    key="${pair%%=*}"
    want="${pair#*=}"
    got="$(record_field_value "$rec" "$key")" || {
      printf '%s missing\n' "$key" >>"$log"
      failed=1
      continue
    }
    if [ "$got" != "$want" ]; then
      printf '%s=%s expected %s\n' "$key" "$got" "$want" >>"$log"
      failed=1
    fi
  done
  return "$failed"
}

run_rb2() {
  local work="$tmp/work-rb2"
  mkdir -p "$work" || setup_error "cannot create RB2 work directory"
  require_file "$model_rel"

  local srcwork="$work/source" sdr=0
  source_detector "$model_rel" "$srcwork" || sdr=$?
  if [ "$sdr" -eq 3 ]; then
    setup_error "cannot strip or classify declarations in $model_rel" \
      "$(cat "$srcwork/reason" 2>/dev/null || true)" \
      "$(cat "$srcwork/inventory.err" 2>/dev/null || true)"
  fi
  if [ "$sdr" -ne 0 ]; then
    assertion_failed "model header/import relation failed" "$(cat "$srcwork/reason" 2>/dev/null || true)"
  fi
  write_expected_theorems "$srcwork"
  sort -u "$srcwork/public.txt" >"$srcwork/public.uniq"
  local missing_ref missing_mut
  missing_ref="$(comm -23 "$srcwork/exp-refusal.sorted" "$srcwork/public.uniq" | tr '\n' ' ')"
  missing_mut="$(comm -23 "$srcwork/exp-mutation.sorted" "$srcwork/public.uniq" | tr '\n' ' ')"
  [ -z "$missing_ref" ] || assertion_failed "refusal theorem set is incomplete" "missing: $missing_ref"
  [ -z "$missing_mut" ] || assertion_failed "mutation-rejection theorem set is incomplete" "missing: $missing_mut"
  local refusal_count mutation_count
  refusal_count="$(comm -12 "$srcwork/exp-refusal.sorted" "$srcwork/public.uniq" | wc -l | tr -d ' ')"
  mutation_count="$(comm -12 "$srcwork/exp-mutation.sorted" "$srcwork/public.uniq" | wc -l | tr -d ' ')"

  run_lake_build "$work"

  {
    printf 'import Lean\nimport LeanIn.Model.RuntimeBoundary\n\nopen LeanIn.Model.RuntimeBoundary\n\n'
    local d
    for d in "${rb2_refusal_theorems[@]}"; do printf '#check @%s\n' "$d"; done
    for d in "${rb2_mutation_theorems[@]}"; do printf '#check @%s\n' "$d"; done
    cat <<'LEAN'

def rb2Bool (b : Bool) : Nat := if b then 1 else 0

#eval IO.println s!"rb2|role=mutation|shellUnmarkedPublished={rb2Bool shellMutUnmarkedPublish.published}|shellUnmarkedMarked={rb2Bool shellMutUnmarkedPublish.marked}|shellDoubleDropDrops={shellMutDoubleDrop.drops}|shellEarlyFinalizeRefs={shellMutEarlyFinalize.refs}|classDoubleRegistrations={classMutDoubleRegister.registrations}|classUnregisteredRegistered={rb2Bool classMutUnregisteredCount.registered}|foreachEmptyReported={foreachMutEmptyReportsPayload.reported.length}|foreachDroppedReported={foreachMutDroppedExplicitRoot.reported.length}|rootDoubleCredits={rootMutDoubleRelease.payloadCredits}|rootAfterDestroyCredits={rootMutCreditAfterDestroy.payloadCredits}|done=1"
LEAN
  } >"$work/RB2Checker.lean"

  local crc=0
  run_lean_checker "$work/RB2Checker.lean" "$work/RB2Checker.log" "RB2 temporary checker" || crc=$?
  [ "$crc" -eq 0 ] || setup_error "RB2 temporary checker failed to compile (exit $crc)" \
    "$(grep -n -m 30 -E 'error:|unknown identifier|type mismatch' "$work/RB2Checker.log" || true)" \
    "$(tail -n 25 "$work/RB2Checker.log")"

  local recfile="$work/mutation.rec" rec erc=0
  extract_single_record "$work/RB2Checker.log" rb2 mutation "$recfile" || erc=$?
  [ "$erc" -eq 0 ] || setup_error "expected exactly one rb2 mutation record (count=$(cat "$recfile" 2>/dev/null))" \
    "$(tail -n 20 "$work/RB2Checker.log")"
  rec="$(head -n 1 "$recfile")"
  emit_checked_record "$rec" rb2 mutation \
    shellUnmarkedPublished=1 shellUnmarkedMarked=0 shellDoubleDropDrops=2 \
    shellEarlyFinalizeRefs=1 classDoubleRegistrations=2 classUnregisteredRegistered=0 \
    foreachEmptyReported=1 foreachDroppedReported=1 rootDoubleCredits=2 rootAfterDestroyCredits=1

  local neg_rec="rb2|role=negative-refusal|refusalTheorems=$refusal_count|mutationRejectionTheorems=$mutation_count|done=1"
  emit_checked_record "$neg_rec" rb2 negative-refusal refusalTheorems=10 mutationRejectionTheorems=9

  # Same-run source mutation detector on the real module.
  local ctl="$work/controls"
  mkdir -p "$ctl" || setup_error "cannot create RB2 control directory"
  local srce=$ctl/real-source.rec srcrc=0
  source_mutation_record "$model_rel" "$ctl/real-source-out" "$srce" || srcrc=$?
  [ "$srcrc" -eq 0 ] || setup_error "RB2 source mutation detector could not parse the real model"
  if ! mutation_mismatches "$(head -n 1 "$srce")" "$ctl/real-source.log"; then
    assertion_failed "source mutation-field relation failed" "$(cat "$ctl/real-source.log")"
  fi
  emit_checked_record 'rb2|role=detector-control|case=source-mutation-match|accepted=1|done=1' rb2 detector-control accepted=1

  # Clean temporary copy accepted by the source mutation detector.
  cp "$model_rel" "$ctl/clean.lean"
  local clean_rec="$ctl/clean.rec" cleanrc=0
  source_mutation_record "$ctl/clean.lean" "$ctl/clean-out" "$clean_rec" || cleanrc=$?
  if [ "$cleanrc" -ne 0 ]; then
    setup_error "RB2 source mutation detector rejected the clean temporary copy"
  fi
  if ! mutation_mismatches "$(head -n 1 "$clean_rec")" "$ctl/clean.log"; then
    setup_error "RB2 source mutation detector found a mismatch on the clean copy" "$(cat "$ctl/clean.log")"
  fi
  emit_checked_record 'rb2|role=detector-control|case=clean-copy|accepted=1|done=1' rb2 detector-control accepted=1

  # Mutated copy: shellMutDoubleDrop drops := 2 changed to 1.
  cp "$model_rel" "$ctl/mut-double-drop.lean"
  perl -0pi -e 's/\{ shellInitial with destroyed := true, residual := false, drops := 2 \}/{ shellInitial with destroyed := true, residual := false, drops := 1 }/' "$ctl/mut-double-drop.lean"
  local mut_rec="$ctl/mut-double-drop.rec" mutrc=0
  source_mutation_record "$ctl/mut-double-drop.lean" "$ctl/mut-double-drop-out" "$mut_rec" || mutrc=$?
  if [ "$mutrc" -ne 0 ]; then
    setup_error "RB2 mutated double-drop copy could not be parsed by the source mutation detector"
  fi
  if mutation_mismatches "$(head -n 1 "$mut_rec")" "$ctl/mut-double-drop.log"; then
    setup_error "RB2 source mutation detector accepted shellMutDoubleDrop drops := 1"
  fi
  grep -Fq 'shellDoubleDropDrops=1 expected 2' "$ctl/mut-double-drop.log" ||
    setup_error "RB2 mutated double-drop control did not report the field mismatch" "$(cat "$ctl/mut-double-drop.log")"
  emit_checked_record 'rb2|role=detector-control|case=mutated-double-drop|field=shellDoubleDropDrops|got=1|expected=2|rejected=1|done=1' \
    rb2 detector-control field=shellDoubleDropDrops got=1 expected=2 rejected=1

  # Mutated copy: shellMutUnmarkedPublish marked := false changed to true.
  cp "$model_rel" "$ctl/mut-unmarked.lean"
  perl -0pi -e 's/\{ shellInitial with published := true, initialized := true, marked := false \}/{ shellInitial with published := true, initialized := true, marked := true }/' "$ctl/mut-unmarked.lean"
  mut_rec="$ctl/mut-unmarked.rec"
  mutrc=0
  source_mutation_record "$ctl/mut-unmarked.lean" "$ctl/mut-unmarked-out" "$mut_rec" || mutrc=$?
  if [ "$mutrc" -ne 0 ]; then
    setup_error "RB2 mutated unmarked-publish copy could not be parsed by the source mutation detector"
  fi
  if mutation_mismatches "$(head -n 1 "$mut_rec")" "$ctl/mut-unmarked.log"; then
    setup_error "RB2 source mutation detector accepted shellMutUnmarkedPublish marked := true"
  fi
  grep -Fq 'shellUnmarkedMarked=1 expected 0' "$ctl/mut-unmarked.log" ||
    setup_error "RB2 mutated unmarked-publish control did not report the field mismatch" "$(cat "$ctl/mut-unmarked.log")"
  emit_checked_record 'rb2|role=detector-control|case=mutated-unmarked-publish|field=shellUnmarkedMarked|got=1|expected=0|rejected=1|done=1' \
    rb2 detector-control field=shellUnmarkedMarked got=1 expected=0 rejected=1

  # Record parser self-controls.
  local bad_rec
  bad_rec='rb2|role=mutation|shellDoubleDropDrops=2|shellDoubleDropDrops=2|done=1'
  if validate_record "$bad_rec" rb2 mutation; then
    setup_error "RB2 record parser accepted a duplicate-field record"
  fi
  emit_checked_record 'rb2|role=parser-control|case=duplicate-field|rejected=1|done=1' rb2 parser-control rejected=1
  bad_rec='rb2|role=mutation|shellDoubleDropDrops=2'
  if validate_record "$bad_rec" rb2 mutation; then
    setup_error "RB2 record parser accepted a missing-field record"
  fi
  emit_checked_record 'rb2|role=parser-control|case=missing-field|rejected=1|done=1' rb2 parser-control rejected=1
  bad_rec='rb2|role=mutation|shellDoubleDropDrops=1|done=1'
  if mutation_mismatches "$bad_rec" "$ctl/altered.log"; then
    setup_error "RB2 mutation relation accepted an altered mutant value"
  fi
  emit_checked_record 'rb2|role=parser-control|case=altered-mutant-value|rejected=1|done=1' rb2 parser-control rejected=1
}

# =====================================================================================================
# RB3 — transitive axiom audit and source restrictions
# =====================================================================================================

run_rb3() {
  local work="$tmp/work-rb3"
  mkdir -p "$work" || setup_error "cannot create RB3 work directory"
  require_file "$model_rel"

  local srcwork="$work/source" sdr=0
  source_detector "$model_rel" "$srcwork" || sdr=$?
  if [ "$sdr" -eq 3 ]; then
    setup_error "cannot strip or classify declarations in $model_rel" \
      "$(cat "$srcwork/reason" 2>/dev/null || true)" \
      "$(cat "$srcwork/inventory.err" 2>/dev/null || true)"
  fi
  if [ "$sdr" -ne 0 ]; then
    assertion_failed "model header/import relation failed" "$(cat "$srcwork/reason" 2>/dev/null || true)"
  fi
  if ! compare_manifest "$srcwork" "$srcwork/manifest.log"; then
    assertion_failed "source declaration manifest mismatch" "$(cat "$srcwork/manifest.log")"
  fi

  # Source restriction record over the real stripped source.
  local stripped="$srcwork/stripped.lean"
  local real_counts
  real_counts="$(source_token_counts "$stripped")"
  local restriction_rec="rb3|role=source-restriction|${real_counts}|done=1"
  emit_checked_record "$restriction_rec" rb3 source-restriction \
    sorry=0 admit=0 axiom=0 externAttr=0 unsafe=0 ffi=0 io=0 libuv=0

  local ctl="$work/controls"
  mkdir -p "$ctl" || setup_error "cannot create RB3 control directory"

  # Synthetic forbidden-token file (in code, outside comments/strings).
  cat >"$ctl/synthetic-forbidden.lean" <<'LEAN'
sorry
admit
axiom seeded_bad_axiom : False
@[extern "seeded_extern"] opaque seededExtern : Nat
unsafe def seededUnsafe : Nat := 0
FFI
IO
libuv
LEAN
  strip_lean_source "$ctl/synthetic-forbidden.lean" "$ctl/synthetic-forbidden.stripped" ||
    setup_error "RB3 synthetic forbidden file could not be stripped"
  local synth_counts
  synth_counts="$(source_token_counts "$ctl/synthetic-forbidden.stripped")"
  local pair
  while IFS= read -r pair; do
    [ "${pair#*=}" -gt 0 ] || setup_error "RB3 synthetic forbidden control missed token ${pair%%=*}" "counts: $synth_counts"
  done < <(printf '%s\n' "$synth_counts" | tr '|' '\n')
  source_forbidden_any "$synth_counts" || setup_error "RB3 synthetic forbidden control was accepted"
  emit_checked_record \
    "rb3|role=source-detector-control|case=synthetic-forbidden-tokens|${synth_counts}|rejected=1|done=1" \
    rb3 source-detector-control sorry=1 admit=1 axiom=1 externAttr=1 unsafe=1 ffi=1 io=1 libuv=1 rejected=1

  # Affirmative control: @[extern] in an existing tracked source and sorry synthetic.
  local tracked_extern="LeanIn/Runtime/AtomicUInt64.lean"
  require_file "$tracked_extern"
  strip_lean_source "$tracked_extern" "$ctl/existing-extern.stripped" ||
    setup_error "RB3 existing tracked source could not be stripped: $tracked_extern"
  local extern_counts extern_attr_count
  extern_counts="$(source_token_counts "$ctl/existing-extern.stripped")"
  extern_attr_count="$(record_field_value "rb3|role=probe|${extern_counts}|done=1" externAttr)" || extern_attr_count=0
  [ "$extern_attr_count" -gt 0 ] ||
    setup_error "RB3 existing tracked source affirmative control found no @[extern]" "counts: $extern_counts"
  emit_checked_record \
    'rb3|role=source-detector-control|case=existing-extern|externAttrAboveZero=1|rejected=1|done=1' \
    rb3 source-detector-control externAttrAboveZero=1 rejected=1

  local syn_sorry
  syn_sorry="$(record_field_value "$restriction_rec" sorry)" || setup_error "RB3 real source restriction record lacks sorry field"
  [ "$(record_field_value "rb3|role=probe|${synth_counts}|done=1" sorry)" -gt 0 ] ||
    setup_error "RB3 synthetic sorry control found no sorry"
  emit_checked_record \
    'rb3|role=source-detector-control|case=synthetic-sorry|sorry=1|rejected=1|done=1' \
    rb3 source-detector-control sorry=1 rejected=1

  # Clean copy accepted.
  cp "$model_rel" "$ctl/clean.lean"
  strip_lean_source "$ctl/clean.lean" "$ctl/clean.stripped" ||
    setup_error "RB3 clean copy could not be stripped"
  local clean_counts
  clean_counts="$(source_token_counts "$ctl/clean.stripped")"
  if source_forbidden_any "$clean_counts"; then
    setup_error "RB3 stripped source detector rejected a clean copy of the model" "counts: $clean_counts"
  fi
  emit_checked_record 'rb3|role=source-detector-control|case=clean-copy|accepted=1|done=1' rb3 source-detector-control accepted=1

  # Comment/string-only tokens are ignored by stripping and accepted.
  cat >"$ctl/comment-string-only.lean" <<'LEAN'
-- sorry admit axiom @[extern] unsafe FFI IO libuv
/- nested /- sorry admit axiom -/ @[extern] unsafe FFI IO libuv -/
def seededString : String := "sorry admit axiom @[extern] unsafe FFI IO libuv"
LEAN
  strip_lean_source "$ctl/comment-string-only.lean" "$ctl/comment-string-only.stripped" ||
    setup_error "RB3 comment/string-only control could not be stripped"
  local ignored_counts
  ignored_counts="$(source_token_counts "$ctl/comment-string-only.stripped")"
  if source_forbidden_any "$ignored_counts"; then
    setup_error "RB3 stripped source detector did not ignore comment/string-only tokens" "counts: $ignored_counts"
  fi
  emit_checked_record 'rb3|role=source-detector-control|case=comment-string-ignored|accepted=1|done=1' rb3 source-detector-control accepted=1

  # Near-miss copy with one injected forbidden token in code.
  cp "$model_rel" "$ctl/injected.lean"
  printf '\ndef rb3Injected : Prop := by sorry\n' >>"$ctl/injected.lean"
  strip_lean_source "$ctl/injected.lean" "$ctl/injected.stripped" ||
    setup_error "RB3 injected-token copy could not be stripped"
  local injected_counts
  injected_counts="$(source_token_counts "$ctl/injected.stripped")"
  source_forbidden_any "$injected_counts" ||
    setup_error "RB3 stripped source detector accepted an injected forbidden token" "counts: $injected_counts"
  [ "$(record_field_value "rb3|role=probe|${injected_counts}|done=1" sorry)" -gt 0 ] ||
    setup_error "RB3 injected-token control did not report sorry" "counts: $injected_counts"
  emit_checked_record 'rb3|role=source-detector-control|case=near-miss-injected-token|sorry=1|rejected=1|done=1' \
    rb3 source-detector-control sorry=1 rejected=1

  # A forbidden token after a comment and string must still be found.
  cat >"$ctl/comment-then-token.lean" <<'LEAN'
-- sorry admit axiom @[extern] unsafe FFI IO libuv
/- nested /- comment -/ -/
def seededAfter : String := "sorry admit axiom @[extern] unsafe FFI IO libuv"
admit
LEAN
  strip_lean_source "$ctl/comment-then-token.lean" "$ctl/comment-then-token.stripped" ||
    setup_error "RB3 comment-then-token copy could not be stripped"
  local after_counts
  after_counts="$(source_token_counts "$ctl/comment-then-token.stripped")"
  source_forbidden_any "$after_counts" ||
    setup_error "RB3 stripped source detector missed a token after comment/string" "counts: $after_counts"
  [ "$(record_field_value "rb3|role=probe|${after_counts}|done=1" admit)" -gt 0 ] ||
    setup_error "RB3 comment-then-token control did not report admit" "counts: $after_counts"
  emit_checked_record 'rb3|role=source-detector-control|case=comment-then-token|admit=1|rejected=1|done=1' \
    rb3 source-detector-control admit=1 rejected=1

  # Build and run the transitive axiom checker over the exact source manifest.
  run_lake_build "$work"
  {
    printf 'import Lean\nimport Lean.Util.CollectAxioms\nimport LeanIn.Model.RuntimeBoundary\n\nopen Lean\n\n'
    printf 'def rb3PublicNames : List Name := [\n'
    local name
    while IFS= read -r name; do
      [ -n "$name" ] && printf '  String.toName "LeanIn.Model.RuntimeBoundary.%s",\n' "$name"
    done <"$srcwork/public.uniq"
    printf ']\n\ndef rb3PrivateNames : List Name := [\n'
    while IFS= read -r name; do
      [ -n "$name" ] && printf '  String.toName "_private.LeanIn.Model.RuntimeBoundary.0.LeanIn.Model.RuntimeBoundary.%s",\n' "$name"
    done <"$srcwork/private.uniq"
    printf ']\n\n'
    cat <<'LEAN'
def rb3Permitted : List Name := [``propext, ``Classical.choice, ``Quot.sound]

#eval show CoreM Unit from do
  let env ← getEnv
  let permitted := rb3Permitted
  let entries : List (Name × Bool) :=
    rb3PublicNames.map (fun n => (n, false)) ++ rb3PrivateNames.map (fun n => (n, true))
  let mut seen : List Name := []
  let mut publicCount := 0
  let mut privateCount := 0
  let mut disallowed : List Name := []
  let mut sorryDeps := 0
  let mut failed := false
  for (n, isPrivate) in entries do
    if isPrivate then privateCount := privateCount + 1 else publicCount := publicCount + 1
    if seen.contains n then
      IO.println s!"rb3 audit: duplicate declaration {n}"
      failed := true
    seen := n :: seen
    match env.find? n with
    | none =>
      IO.println s!"rb3 audit: unknown declaration {n}"
      failed := true
    | some ci =>
      match ci with
      | .thmInfo _ =>
        let axs ← Lean.collectAxioms n
        let axList := axs.toList
        for a in axList do
          if a == `sorryAx then
            sorryDeps := sorryDeps + 1
          if !permitted.contains a then
            if !disallowed.contains a then
              disallowed := a :: disallowed
        let bad := axList.filter (fun a => !permitted.contains a)
        if bad.isEmpty then
          IO.println s!"rb3 audit: PASS {n} [{String.intercalate ", " (axList.map toString)}]"
        else
          IO.println s!"rb3 audit: FAIL {n} [{String.intercalate ", " (axList.map toString)}]"
          IO.println s!"rb3 audit: theorem {n} depends on disallowed axiom {String.intercalate ", " (bad.map toString)}"
          failed := true
      | _ =>
        IO.println s!"rb3 audit: not a theorem declaration {n}"
        failed := true
  let total := publicCount + privateCount
  IO.println s!"rb3|role=axiom-audit|publicTheorems={publicCount}|privateHelpers={privateCount}|totalDeclarations={total}|allowedAxioms={permitted.length}|disallowedAxioms={disallowed.length}|sorryAx={sorryDeps}|done=1"
  if failed || !disallowed.isEmpty || sorryDeps > 0 then
    throwError "runtime boundary axiom audit rejected one or more declarations"
LEAN
  } >"$work/RB3Audit.lean"

  local crc=0
  run_lean_checker "$work/RB3Audit.lean" "$work/RB3Audit.log" "RB3 axiom checker" || crc=$?
  local recfile="$work/axiom.rec" rec erc=0
  extract_single_record "$work/RB3Audit.log" rb3 axiom-audit "$recfile" || erc=$?
  if [ "$erc" -ne 0 ]; then
    setup_error "RB3 axiom checker produced no unique axiom-audit record (exit $crc, count=$(cat "$recfile" 2>/dev/null))" \
      "$(grep -n -m 20 -E 'error:|rb3 audit:' "$work/RB3Audit.log" || true)" \
      "$(tail -n 20 "$work/RB3Audit.log")"
  fi
  rec="$(head -n 1 "$recfile")"
  emit_checked_record "$rec" rb3 axiom-audit \
    publicTheorems=56 privateHelpers=4 totalDeclarations=60 \
    allowedAxioms=3 disallowedAxioms=0 sorryAx=0
  if [ "$crc" -ne 0 ]; then
    setup_error "RB3 axiom checker exited nonzero despite a matching axiom-audit record" \
      "$(grep -n -m 20 -E 'error:|rb3 audit:' "$work/RB3Audit.log" || true)"
  fi
  emit_checked_record 'rb3|role=axiom-control|case=clean-module|accepted=1|done=1' rb3 axiom-control accepted=1

  # Same-run axiom controls: seeded custom axiom, synthetic sorry, nonexistent theorem probe.
  cat >"$ctl/custom-axiom.lean" <<'LEAN'
import Lean
import Lean.Util.CollectAxioms
open Lean

axiom seeded_bad_axiom : False
theorem seeded_bad_theorem : False := seeded_bad_axiom

#eval show CoreM Unit from do
  let permitted : List Name := [``propext, ``Classical.choice, ``Quot.sound]
  let axs ← Lean.collectAxioms (String.toName "seeded_bad_theorem")
  let bad := axs.toList.filter (fun a => !permitted.contains a)
  if bad.isEmpty then
    IO.println "unexpected: seeded_bad_theorem accepted"
  else
    throwError "axiom audit rejected seeded_bad_theorem: disallowed axiom {String.intercalate ", " (bad.map toString)}"
LEAN
  local ctlrc=0
  run_lean_checker "$ctl/custom-axiom.lean" "$ctl/custom-axiom.log" "RB3 custom-axiom control" || ctlrc=$?
  if [ "$ctlrc" -eq 0 ] || ! grep -Fq 'seeded_bad_theorem' "$ctl/custom-axiom.log" ||
    ! grep -Fq 'seeded_bad_axiom' "$ctl/custom-axiom.log"; then
    setup_error "RB3 seeded custom-axiom control was not rejected naming theorem and axiom" \
      "$(tail -n 20 "$ctl/custom-axiom.log" 2>/dev/null || true)"
  fi
  emit_checked_record \
    'rb3|role=axiom-control|case=custom-axiom|rejected=1|theorem=seeded_bad_theorem|axiom=seeded_bad_axiom|done=1' \
    rb3 axiom-control rejected=1 theorem=seeded_bad_theorem axiom=seeded_bad_axiom

  cat >"$ctl/sorry.lean" <<'LEAN'
import Lean
import Lean.Util.CollectAxioms
open Lean

theorem seeded_sorry : True := by sorry

#eval show CoreM Unit from do
  let permitted : List Name := [``propext, ``Classical.choice, ``Quot.sound]
  let axs ← Lean.collectAxioms (String.toName "seeded_sorry")
  let bad := axs.toList.filter (fun a => !permitted.contains a)
  if bad.isEmpty then
    IO.println "unexpected: seeded_sorry accepted"
  else
    throwError "axiom audit rejected seeded_sorry: disallowed axiom {String.intercalate ", " (bad.map toString)}"
LEAN
  ctlrc=0
  run_lean_checker "$ctl/sorry.lean" "$ctl/sorry.log" "RB3 sorry control" || ctlrc=$?
  if [ "$ctlrc" -eq 0 ] || ! grep -Fq 'seeded_sorry' "$ctl/sorry.log" ||
    ! grep -Fq 'sorryAx' "$ctl/sorry.log"; then
    setup_error "RB3 synthetic sorry control was not rejected naming seeded_sorry and sorryAx" \
      "$(tail -n 20 "$ctl/sorry.log" 2>/dev/null || true)"
  fi
  emit_checked_record \
    'rb3|role=axiom-control|case=synthetic-sorry|rejected=1|theorem=seeded_sorry|axiom=sorryAx|done=1' \
    rb3 axiom-control rejected=1 theorem=seeded_sorry axiom=sorryAx

  cat >"$ctl/nonexistent.lean" <<'LEAN'
import LeanIn.Model.RuntimeBoundary

#check LeanIn.Model.RuntimeBoundary.rb3_no_such_theorem
LEAN
  ctlrc=0
  run_lean_checker "$ctl/nonexistent.lean" "$ctl/nonexistent.log" "RB3 nonexistent-theorem probe" || ctlrc=$?
  if [ "$ctlrc" -eq 0 ]; then
    setup_error "RB3 nonexistent-theorem probe compiled unexpectedly"
  fi
  emit_checked_record \
    'rb3|role=axiom-control|case=nonexistent-theorem|rejected=1|exit=nonzero|done=1' \
    rb3 axiom-control rejected=1 exit=nonzero
}

# =====================================================================================================
# RB4 — assumption/limit register and documentation consistency detector
# =====================================================================================================

parse_model_registers() {
  # parse_model_registers <stripped-model> <outdir>
  local file="$1" out="$2"
  mkdir -p "$out" || return 1
  perl - "$file" "$out" <<'PERL'
use strict;
use warnings;
my ($file, $out) = @ARGV;
open my $fh, '<', $file or die "cannot open $file: $!\n";
local $/;
my $src = <$fh>;
close $fh;
my @lines = split /\n/, $src;

sub inductive_ids {
  my ($name) = @_;
  my @ids;
  my $inside = 0;
  for my $l (@lines) {
    if ($l =~ /^inductive\s+\Q$name\E\s+where\s*$/) { $inside = 1; next; }
    if ($inside) {
      last if $l =~ /^deriving\b/;
      if ($l =~ /^\s*\|\s*([A-Za-z0-9_]+)\s*$/) { push @ids, $1; }
    }
  }
  return @ids;
}

sub pipe_block_after_def {
  my ($name) = @_;
  my $i = 0;
  my $found = 0;
  for (; $i < @lines; $i++) {
    if ($lines[$i] =~ /^def\s+\Q$name\E\b/) { $found = 1; $i++; last; }
  }
  return () unless $found;
  my @out;
  for (; $i < @lines; $i++) {
    my $l = $lines[$i];
    if ($l =~ /^\s*\|\s*(.*)$/) { push @out, $1; next; }
    if (@out) { last; }
  }
  return @out;
}

sub def_list_after {
  my ($name) = @_;
  if ($src =~ /^def\s+\Q$name\E\b[^\n]*:=\s*\[(.*?)\]/ms) {
    my $blk = $1;
    my @xs = ($blk =~ /\.([A-Za-z0-9_]+)/g);
    return @xs;
  }
  return ();
}

my @assumption_ids = inductive_ids('BoundaryAssumptionId');
my @limit_ids = inductive_ids('BoundaryLimitId');
my @assumption_register = def_list_after('boundaryAssumptionRegister');
my @limit_register = def_list_after('boundaryLimitRegister');
my @class_lines = pipe_block_after_def('boundaryAssumptionClass');
my @missing_lines = pipe_block_after_def('boundaryAssumptionMissingDependencies');

my %class_of;
for my $l (@class_lines) {
  if ($l =~ /^\.([A-Za-z0-9_]+)\s*=>\s*\.([A-Za-z0-9_]+)\s*$/) {
    $class_of{$1} = $2;
  }
}
my %missing_of;
for my $l (@missing_lines) {
  if ($l =~ /^\.([A-Za-z0-9_]+)\s*=>\s*\[(.*)\]\s*$/) {
    my $id = $1;
    my $blk = $2;
    my @ls = ($blk =~ /\.([A-Za-z0-9_]+)/g);
    $missing_of{$id} = join(",", sort @ls);
  }
}

sub write_lines {
  my ($path, @xs) = @_;
  open my $of, '>', $path or die "cannot write $path: $!\n";
  print $of "$_\n" for @xs;
  close $of;
}

write_lines("$out/model_assumption_ids.txt", @assumption_ids);
write_lines("$out/model_limit_ids.txt", @limit_ids);
write_lines("$out/model_assumption_register.txt", @assumption_register);
write_lines("$out/model_limit_register.txt", @limit_register);

open my $ac, '>', "$out/model_assumption_classes.tsv" or die "cannot write classes: $!\n";
for my $id (@assumption_ids) {
  print $ac $id, "\t", (defined $class_of{$id} ? $class_of{$id} : ""), "\n";
}
close $ac;
open my $mm, '>', "$out/model_missing.tsv" or die "cannot write missing deps: $!\n";
for my $id (@assumption_ids) {
  print $mm $id, "\t", (defined $missing_of{$id} ? $missing_of{$id} : ""), "\n";
}
close $mm;
PERL
}

parse_doc_registers() {
  # parse_doc_registers <doc-file> <outdir>
  local file="$1" out="$2"
  mkdir -p "$out" || return 1
  perl - "$file" "$out" <<'PERL'
use strict;
use warnings;
my ($file, $out) = @ARGV;
open my $fh, '<', $file or die "cannot open $file: $!\n";
local $/;
my $doc = <$fh>;
close $fh;
my @lines = split /\n/, $doc;

sub section_lines {
  my ($heading) = @_;
  my @out;
  my $inside = 0;
  for my $l (@lines) {
    if (!$inside) {
      if ($l eq $heading) { $inside = 1; }
      next;
    }
    last if $l =~ /^## /;
    push @out, $l;
  }
  return @out;
}

my @sec3 = section_lines('## 3. Named assumption register');
my (@assumption_ids, @assumption_classes, @assumption_missing);
for my $l (@sec3) {
  if ($l =~ /^\|\s*`([^`]+)`\s*\|\s*`([^`]+)`\s*\|\s*(.*?)\s*\|\s*$/) {
    my ($id, $cls, $rest) = ($1, $2, $3);
    my @deps;
    while ($rest =~ /`([^`]+)`/g) {
      my $t = $1;
      push @deps, $t if $t =~ /^[A-Za-z][A-Za-z0-9_]*$/;
    }
    my $dep = join(",", sort @deps);
    push @assumption_ids, $id;
    push @assumption_classes, "$id\t$cls";
    push @assumption_missing, "$id\t$dep";
  }
}

my @sec4 = section_lines('## 4. Explicit unverified limits');
my (@limit_ids, @limit_descriptions);
for my $l (@sec4) {
  if ($l =~ /^\|\s*`([^`]+)`\s*\|\s*(.*?)\s*\|\s*$/) {
    my ($id, $desc) = ($1, $2);
    $desc =~ s/\s+/ /g;
    $desc =~ s/^\s+|\s+$//g;
    push @limit_ids, $id;
    push @limit_descriptions, "$id\t$desc";
  }
}

sub write_lines {
  my ($path, @xs) = @_;
  open my $of, '>', $path or die "cannot write $path: $!\n";
  print $of "$_\n" for @xs;
  close $of;
}
write_lines("$out/doc_assumption_ids.txt", @assumption_ids);
write_lines("$out/doc_limit_ids.txt", @limit_ids);
write_lines("$out/doc_assumption_classes.tsv", @assumption_classes);
write_lines("$out/doc_missing.tsv", @assumption_missing);
write_lines("$out/doc_limit_descriptions.tsv", @limit_descriptions);
PERL
}

normalize_deps() {
  local s="$1"
  if [ -z "$s" ]; then
    printf ''
    return 0
  fi
  printf '%s\n' "$s" | tr ',' '\n' | sed '/^$/d' | sort -u | paste -sd, -
}

register_consistency_eval() {
  # register_consistency_eval <model-dir> <doc-dir> <log> <out-record>
  local mdir="$1" ddir="$2" log="$3" outrec="$4"
  : >"$log"
  local assumptionIds limitIds missingMappings docAssumptionRows docLimitRows
  assumptionIds="$(wc -l <"$mdir/model_assumption_ids.txt" | tr -d ' ')"
  limitIds="$(wc -l <"$mdir/model_limit_ids.txt" | tr -d ' ')"
  missingMappings="$(wc -l <"$mdir/model_missing.tsv" | tr -d ' ')"
  docAssumptionRows="$(wc -l <"$ddir/doc_assumption_ids.txt" | tr -d ' ')"
  docLimitRows="$(wc -l <"$ddir/doc_limit_ids.txt" | tr -d ' ')"
  local mappingMismatches=0 docClassMismatches=0

  declare -A mclass=() mdep=() dclass=() ddep=() known=()
  local id cls dep
  while IFS=$'\t' read -r id cls; do
    [ -n "$id" ] || continue
    mclass["$id"]="$cls"
    known["$id"]=1
  done <"$mdir/model_assumption_classes.tsv"
  while IFS=$'\t' read -r id dep; do
    [ -n "$id" ] || continue
    mdep["$id"]="$(normalize_deps "$dep")"
  done <"$mdir/model_missing.tsv"
  while IFS=$'\t' read -r id cls; do
    [ -n "$id" ] || continue
    dclass["$id"]="$cls"
  done <"$ddir/doc_assumption_classes.tsv"
  while IFS=$'\t' read -r id dep; do
    [ -n "$id" ] || continue
    ddep["$id"]="$(normalize_deps "$dep")"
  done <"$ddir/doc_missing.tsv"

  local platform=0 duty=0 c
  for id in "${!mclass[@]}"; do
    c="${mclass[$id]}"
    if [ "$c" = "platformGuarantee" ]; then
      platform=$((platform + 1))
    elif [ "$c" = "implementationDuty" ]; then
      duty=$((duty + 1))
    else
      printf 'model assumption class mismatch for %s: [%s]\n' "$id" "$c" >>"$log"
      mappingMismatches=$((mappingMismatches + 1))
    fi
  done

  if ! diff -q "$mdir/model_assumption_register.txt" "$mdir/model_assumption_ids.txt" >/dev/null 2>&1; then
    printf 'model boundaryAssumptionRegister differs from constructors\n' >>"$log"
    mappingMismatches=$((mappingMismatches + 1))
  fi
  if ! diff -q "$mdir/model_limit_register.txt" "$mdir/model_limit_ids.txt" >/dev/null 2>&1; then
    printf 'model boundaryLimitRegister differs from constructors\n' >>"$log"
    mappingMismatches=$((mappingMismatches + 1))
  fi

  if ! diff -q "$ddir/doc_assumption_ids.txt" "$mdir/model_assumption_register.txt" >/dev/null 2>&1; then
    printf 'doc assumption rows differ from boundaryAssumptionRegister order or ids\n' >>"$log"
    mappingMismatches=$((mappingMismatches + 1))
  fi
  if ! diff -q "$ddir/doc_limit_ids.txt" "$mdir/model_limit_register.txt" >/dev/null 2>&1; then
    printf 'doc limit rows differ from boundaryLimitRegister order or ids\n' >>"$log"
    mappingMismatches=$((mappingMismatches + 1))
  fi

  # Model missing-dependency limits must exist in the limit manifest.
  for id in "${!mdep[@]}"; do
    local norm="${mdep[$id]}" lid
    if [ -n "$norm" ]; then
      while IFS= read -r lid; do
        [ -n "$lid" ] || continue
        if ! grep -Fxq -- "$lid" "$mdir/model_limit_ids.txt"; then
          printf 'model missing-dependency limit %s for %s is not in BoundaryLimitId\n' "$lid" "$id" >>"$log"
          mappingMismatches=$((mappingMismatches + 1))
        fi
      done < <(printf '%s\n' "$norm" | tr ',' '\n')
    fi
  done

  local dkeys
  for id in "${!known[@]}"; do
    if [ -z "${dclass[$id]:-}" ] && [ ! -f "$ddir/doc_assumption_classes.tsv" ]; then
      :
    fi
    if ! grep -Fxq -- "$id" "$ddir/doc_assumption_ids.txt"; then
      printf 'doc assumption row missing: %s\n' "$id" >>"$log"
      mappingMismatches=$((mappingMismatches + 1))
      docClassMismatches=$((docClassMismatches + 1))
      continue
    fi
    if [ "${dclass[$id]:-}" != "${mclass[$id]:-}" ]; then
      printf 'docClassMismatches: %s doc class [%s] expected [%s]\n' "$id" "${dclass[$id]:-}" "${mclass[$id]:-}" >>"$log"
      docClassMismatches=$((docClassMismatches + 1))
    fi
    if [ "${ddep[$id]:-}" != "${mdep[$id]:-}" ]; then
      printf 'mappingMismatches: %s doc deps [%s] expected [%s]\n' "$id" "${ddep[$id]:-}" "${mdep[$id]:-}" >>"$log"
      mappingMismatches=$((mappingMismatches + 1))
    fi
  done
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ -z "${known[$id]:-}" ]; then
      printf 'mappingMismatches: extra doc assumption row %s\n' "$id" >>"$log"
      mappingMismatches=$((mappingMismatches + 1))
    fi
  done <"$ddir/doc_assumption_ids.txt"

  printf 'rb4|role=register-consistency|assumptionIds=%s|platform=%s|duty=%s|limitIds=%s|missingMappings=%s|docAssumptionRows=%s|docLimitRows=%s|mappingMismatches=%s|docClassMismatches=%s|done=1\n' \
    "$assumptionIds" "$platform" "$duty" "$limitIds" "$missingMappings" \
    "$docAssumptionRows" "$docLimitRows" "$mappingMismatches" "$docClassMismatches" >"$outrec"
  return 0
}

limit_descriptions_eval() {
  # limit_descriptions_eval <doc-dir> <log> <out-record>
  local ddir="$1" log="$2" outrec="$3"
  : >"$log"
  local req="$ddir/required-limit-descriptions.tsv"
  cat >"$req" <<'EOF'
noCSourceProof	No C-source proof: the model does not prove `leanin-core/c/sync_core.c`, `c/lane_handoff_*.c`, `c/pinned_cell.c`, `c/netuv.c`, or any other C implementation.
noNativeRuntimeProof	No native implementation proof: the model does not prove a native runtime, shell, external-class, reference-count, GC or finalizer implementation.
noCompilerBoundaryProof	No Lean runtime/ABI/compiler/FFI semantics proof: the model does not prove Lean runtime ABI mapping, compiler lowering, wrapper refinement, or FFI semantics.
noWeakMemoryProof	No weak-memory, linearizability, progress/fairness or concurrent-interleaving proof; atomic once-registration and mark-before-publication are model transitions under named assumptions.
noObligationDischarge	No obligation discharge: no refinement or verification obligation is discharged by this model or its controls.
EOF
  local -A required=() seen=()
  local id desc
  while IFS=$'\t' read -r id desc; do
    [ -n "$id" ] || continue
    required["$id"]="$desc"
  done <"$req"
  local limitIds rowsParsed idDescriptionMatches=0 mappingMismatches=0
  limitIds="$(wc -l <"$ddir/doc_limit_ids.txt" | tr -d ' ')"
  rowsParsed="$(wc -l <"$ddir/doc_limit_descriptions.tsv" | tr -d ' ')"
  while IFS=$'\t' read -r id desc; do
    [ -n "$id" ] || continue
    if [ -n "${seen[$id]:-}" ]; then
      printf 'duplicate limit row: %s\n' "$id" >>"$log"
      mappingMismatches=$((mappingMismatches + 1))
      continue
    fi
    seen["$id"]=1
    if [ -z "${required[$id]:-}" ]; then
      printf 'extra limit row: %s\n' "$id" >>"$log"
      mappingMismatches=$((mappingMismatches + 1))
      continue
    fi
    if [ "$desc" = "${required[$id]}" ]; then
      idDescriptionMatches=$((idDescriptionMatches + 1))
    else
      printf 'limit description mismatch for %s: got [%s] expected [%s]\n' \
        "$id" "$desc" "${required[$id]}" >>"$log"
      mappingMismatches=$((mappingMismatches + 1))
    fi
  done <"$ddir/doc_limit_descriptions.tsv"
  for id in "${!required[@]}"; do
    if [ -z "${seen[$id]:-}" ]; then
      printf 'missing limit row: %s\n' "$id" >>"$log"
      mappingMismatches=$((mappingMismatches + 1))
    fi
  done
  printf 'rb4|role=limit-descriptions|limitIds=%s|rowsParsed=%s|idDescriptionMatches=%s|mappingMismatches=%s|done=1\n' \
    "$limitIds" "$rowsParsed" "$idDescriptionMatches" "$mappingMismatches" >"$outrec"
  return 0
}

document_requirements_eval() {
  # document_requirements_eval <doc-file> <check-root> <log> <out-record> <noclaim-out>
  local doc="$1" root="$2" log="$3" outrec="$4" noclaim_out="$5"
  : >"$log"
  local -a headings=(
    "## 1. Scope and boundary"
    "## 2. Model states, transitions and table mapping"
    "## 3. Named assumption register"
    "## 4. Explicit unverified limits"
    "## 5. Declaration map"
    "## 6. Verification pointers and shared updates"
  )
  local foundSections=0 h n
  for h in "${headings[@]}"; do
    n="$(grep -Fxc -- "$h" "$doc" 2>/dev/null || true)"
    if [ "$n" -eq 1 ]; then
      foundSections=$((foundSections + 1))
    else
      printf 'required section %s count=%s expected 1\n' "$h" "$n" >>"$log"
    fi
  done

  local -a limit_terms=(
    "no C-source proof"
    "no native implementation proof"
    "no Lean runtime/compiler/FFI semantics proof"
    "no weak-memory proof"
    "no obligation discharge"
  )
  local foundLimitTerms=0
  for h in "${limit_terms[@]}"; do
    if grep -Fq -- "$h" "$doc" 2>/dev/null; then
      foundLimitTerms=$((foundLimitTerms + 1))
    else
      printf 'required limit term missing: %s\n' "$h" >>"$log"
    fi
  done

  local links="$log.links"
  perl -ne 'while (/\]\(([^)]+)\)/g) { print "$1\n" }' "$doc" | sort -u >"$links" || true
  local -a req_links=(
    "../../LeanIn/Model/RuntimeBoundary.lean"
    "../../tests/runtime-boundary-contract.md"
    "../../tests/runtime-boundary-contract.sh"
    "13-runtime-contract.md"
    "09-proofs.md"
    "../proof-strategy.md"
    "../decisions.md"
    "../../leanin-core/LeanInCore/Model/RuntimeContract.lean"
  )
  local resolvedLinks=0 t
  for t in "${req_links[@]}"; do
    if grep -Fxq -- "$t" "$links" && [ -f "$root/docs/design/$t" ]; then
      resolvedLinks=$((resolvedLinks + 1))
    else
      printf 'required link target missing or unresolved: %s\n' "$t" >>"$log"
    fi
  done

  local forbiddenClaims
  forbiddenClaims="$(grep -oiE 'proves the C source|proves a C source|proves the native implementation|discharges (the|an|any|all) (refinement )?obligation|provides a public API route|adds a public API route|is a performance claim' "$doc" 2>/dev/null | wc -l | tr -d ' ' || true)"
  if [ "$forbiddenClaims" -gt 0 ]; then
    printf 'contradictory proof/discharge/public-API claim count=%s\n' "$forbiddenClaims" >>"$log"
  fi

  local noClaimPresent=0
  tr '\n\t' '  ' <"$doc" | tr -s ' ' >"$log.norm"
  if grep -Fq -- "The model explicitly does not claim a C-source proof, a native implementation proof, a Lean runtime/ABI/compiler/FFI semantics proof, a weak-memory proof, or any obligation discharge." "$log.norm"; then
    noClaimPresent=1
  else
    printf 'explicit no-claim statement missing\n' >>"$log"
  fi
  printf '%s' "$noClaimPresent" >"$noclaim_out"

  printf 'rb4|role=document-requirements|requiredSections=%s|foundSections=%s|requiredLimitTerms=%s|foundLimitTerms=%s|requiredLinkTargets=%s|resolvedLinks=%s|forbiddenClaims=%s|done=1\n' \
    6 "$foundSections" 5 "$foundLimitTerms" 8 "$resolvedLinks" "$forbiddenClaims" >"$outrec"
  return 0
}

run_rb4() {
  local work="$tmp/work-rb4"
  mkdir -p "$work" || setup_error "cannot create RB4 work directory"
  require_file "$model_rel"
  require_file "$doc_rel"

  local model_stripped="$work/model.stripped"
  strip_lean_source "$model_rel" "$model_stripped" ||
    setup_error "cannot strip comments/strings from $model_rel"
  local mdir="$work/model" ddir="$work/doc"
  parse_model_registers "$model_stripped" "$mdir" ||
    setup_error "cannot parse the model assumption/limit registers"
  parse_doc_registers "$doc_rel" "$ddir" ||
    setup_error "cannot parse the assumption/limit tables in $doc_rel"

  local reglog="$work/register.log" regrec="$work/register.rec" rec
  register_consistency_eval "$mdir" "$ddir" "$reglog" "$regrec" ||
    setup_error "RB4 register consistency evaluator failed"
  rec="$(head -n 1 "$regrec")"
  emit_checked_record "$rec" rb4 register-consistency \
    assumptionIds=10 platform=5 duty=5 limitIds=5 missingMappings=10 \
    docAssumptionRows=10 docLimitRows=5 mappingMismatches=0 docClassMismatches=0

  local limlog="$work/limitdesc.log" limrec="$work/limitdesc.rec"
  limit_descriptions_eval "$ddir" "$limlog" "$limrec" ||
    setup_error "RB4 limit-description evaluator failed"
  rec="$(head -n 1 "$limrec")"
  exact_record_keys_check "$rec" rb4 limit-descriptions limitIds rowsParsed \
    idDescriptionMatches mappingMismatches ||
    setup_error "malformed limit-descriptions record" "record: [$rec]"
  emit_checked_record "$rec" rb4 limit-descriptions \
    limitIds=5 rowsParsed=5 idDescriptionMatches=5 mappingMismatches=0

  local doclog="$work/docreq.log" docrec="$work/docreq.rec" noclaim="$work/docreq.noclaim"
  document_requirements_eval "$doc_rel" "$repo_root" "$doclog" "$docrec" "$noclaim" ||
    setup_error "RB4 document requirements evaluator failed"
  rec="$(head -n 1 "$docrec")"
  emit_checked_record "$rec" rb4 document-requirements \
    requiredSections=6 foundSections=6 requiredLimitTerms=5 foundLimitTerms=5 \
    requiredLinkTargets=8 resolvedLinks=8 forbiddenClaims=0
  [ "$(cat "$noclaim")" = "1" ] ||
    assertion_failed "explicit no-claim statement is missing from $doc_rel" "$(cat "$doclog")"

  # Same-run controls on temporary copies.
  local ctl="$work/controls"
  mkdir -p "$ctl" || setup_error "cannot create RB4 control directory"

  cp "$doc_rel" "$ctl/clean.md"
  parse_doc_registers "$ctl/clean.md" "$ctl/clean-doc" ||
    setup_error "RB4 clean-copy doc parser failed"
  register_consistency_eval "$mdir" "$ctl/clean-doc" "$ctl/clean-reg.log" "$ctl/clean-reg.rec" ||
    setup_error "RB4 clean-copy register evaluator failed"
  if ! field_value_equals "$(head -n 1 "$ctl/clean-reg.rec")" mappingMismatches 0 ||
    ! field_value_equals "$(head -n 1 "$ctl/clean-reg.rec")" docClassMismatches 0; then
    setup_error "RB4 register detector rejected the clean copy" "$(cat "$ctl/clean-reg.log")"
  fi
  limit_descriptions_eval "$ctl/clean-doc" "$ctl/clean-limit.log" "$ctl/clean-limit.rec" ||
    setup_error "RB4 clean-copy limit-description evaluator failed"
  if ! field_value_equals "$(head -n 1 "$ctl/clean-limit.rec")" idDescriptionMatches 5 ||
    ! field_value_equals "$(head -n 1 "$ctl/clean-limit.rec")" mappingMismatches 0; then
    setup_error "RB4 limit-description detector rejected the clean copy" "$(cat "$ctl/clean-limit.log")"
  fi
  document_requirements_eval "$ctl/clean.md" "$repo_root" "$ctl/clean-doc.log" "$ctl/clean-doc.rec" "$ctl/clean-doc.noclaim" ||
    setup_error "RB4 clean-copy document evaluator failed"
  if ! field_value_equals "$(head -n 1 "$ctl/clean-doc.rec")" foundSections 6 ||
    ! field_value_equals "$(head -n 1 "$ctl/clean-doc.rec")" foundLimitTerms 5 ||
    ! field_value_equals "$(head -n 1 "$ctl/clean-doc.rec")" resolvedLinks 8 ||
    ! field_value_equals "$(head -n 1 "$ctl/clean-doc.rec")" forbiddenClaims 0 ||
    [ "$(cat "$ctl/clean-doc.noclaim")" != "1" ]; then
    setup_error "RB4 document detector rejected the clean copy" "$(cat "$ctl/clean-doc.log")"
  fi
  emit_checked_record 'rb4|role=detector-control|case=clean-copy|accepted=1|done=1' rb4 detector-control accepted=1

  # Missing section control.
  cp "$doc_rel" "$ctl/missing-section.md"
  perl -0pi -e 's/^## 5\. Declaration map$/## 5. Declaration map relocated/m' "$ctl/missing-section.md"
  document_requirements_eval "$ctl/missing-section.md" "$repo_root" "$ctl/missing-section.log" "$ctl/missing-section.rec" "$ctl/missing-section.noclaim" ||
    setup_error "RB4 missing-section control evaluator failed"
  local v
  v="$(record_field_value "$(head -n 1 "$ctl/missing-section.rec")" foundSections)" || v=0
  [ "$v" -lt 6 ] || setup_error "RB4 missing-section control was accepted"
  emit_checked_record "rb4|role=detector-control|case=missing-section|foundSections=$v|rejected=1|done=1" \
    rb4 detector-control rejected=1

  # Removed limit phrase control.
  cp "$doc_rel" "$ctl/missing-limit.md"
  perl -0pi -e 's/no obligation discharge/omitting the fifth limit/g; s/No obligation discharge/Omitting the fifth limit/g' "$ctl/missing-limit.md"
  document_requirements_eval "$ctl/missing-limit.md" "$repo_root" "$ctl/missing-limit.log" "$ctl/missing-limit.rec" "$ctl/missing-limit.noclaim" ||
    setup_error "RB4 missing-limit control evaluator failed"
  v="$(record_field_value "$(head -n 1 "$ctl/missing-limit.rec")" foundLimitTerms)" || v=0
  [ "$v" -lt 5 ] || setup_error "RB4 missing-limit-term control was accepted"
  emit_checked_record "rb4|role=detector-control|case=missing-limit-term|foundLimitTerms=$v|rejected=1|done=1" \
    rb4 detector-control rejected=1

  # Altered register row id control.
  cp "$doc_rel" "$ctl/altered-id.md"
  perl -0pi -e 's/\| `leanRuntimeObjectAbi` \|/| `leanRuntimeObjectAbiX` |/' "$ctl/altered-id.md"
  parse_doc_registers "$ctl/altered-id.md" "$ctl/altered-id-doc" ||
    setup_error "RB4 altered-id doc parser failed"
  register_consistency_eval "$mdir" "$ctl/altered-id-doc" "$ctl/altered-id.log" "$ctl/altered-id.rec" ||
    setup_error "RB4 altered-id evaluator failed"
  v="$(record_field_value "$(head -n 1 "$ctl/altered-id.rec")" mappingMismatches)" || v=0
  [ "$v" -gt 0 ] || setup_error "RB4 altered-register-row-id control was accepted"
  emit_checked_record "rb4|role=detector-control|case=altered-register-id|mappingMismatches=$v|rejected=1|done=1" \
    rb4 detector-control rejected=1

  # Altered register class control.
  cp "$doc_rel" "$ctl/altered-class.md"
  perl -0pi -e 's/\Q| `leanRuntimeObjectAbi` | `platformGuarantee` |\E/| `leanRuntimeObjectAbi` | `implementationDuty` |/' "$ctl/altered-class.md"
  parse_doc_registers "$ctl/altered-class.md" "$ctl/altered-class-doc" ||
    setup_error "RB4 altered-class doc parser failed"
  register_consistency_eval "$mdir" "$ctl/altered-class-doc" "$ctl/altered-class.log" "$ctl/altered-class.rec" ||
    setup_error "RB4 altered-class evaluator failed"
  v="$(record_field_value "$(head -n 1 "$ctl/altered-class.rec")" docClassMismatches)" || v=0
  [ "$v" -gt 0 ] || setup_error "RB4 altered-register-class control was accepted"
  emit_checked_record "rb4|role=detector-control|case=altered-register-class|docClassMismatches=$v|rejected=1|done=1" \
    rb4 detector-control rejected=1

  # Altered missing-dependency mapping control.
  cp "$doc_rel" "$ctl/altered-mapping.md"
  perl -0pi -e 's/\| `markBeforePublishDuty` \| `implementationDuty` \| `noWeakMemoryProof` \|/| `markBeforePublishDuty` \| `implementationDuty` \| none (`[]`) |/' "$ctl/altered-mapping.md"
  parse_doc_registers "$ctl/altered-mapping.md" "$ctl/altered-mapping-doc" ||
    setup_error "RB4 altered-mapping doc parser failed"
  register_consistency_eval "$mdir" "$ctl/altered-mapping-doc" "$ctl/altered-mapping.log" "$ctl/altered-mapping.rec" ||
    setup_error "RB4 altered-mapping evaluator failed"
  v="$(record_field_value "$(head -n 1 "$ctl/altered-mapping.rec")" mappingMismatches)" || v=0
  [ "$v" -gt 0 ] || setup_error "RB4 altered-register-mapping control was accepted"
  emit_checked_record "rb4|role=detector-control|case=altered-register-mapping|mappingMismatches=$v|rejected=1|done=1" \
    rb4 detector-control rejected=1

  # Swapped limit-description control: exchange noCSourceProof and noObligationDischarge rows.
  cp "$doc_rel" "$ctl/swapped-limit-description.md"
  perl - "$ctl/swapped-limit-description.md" <<'PERL'
use strict;
use warnings;
my ($file) = @ARGV;
open my $fh, '<', $file or die "cannot read $file: $!\n";
my @lines = <$fh>;
close $fh;
my ($ia, $ib, $da, $db);
for my $i (0 .. $#lines) {
  my $l = $lines[$i];
  chomp $l;
  if ($l =~ /^\|\s*`noCSourceProof`\s*\|\s*(.*?)\s*\|\s*$/) { $ia = $i; $da = $1; }
  if ($l =~ /^\|\s*`noObligationDischarge`\s*\|\s*(.*?)\s*\|\s*$/) { $ib = $i; $db = $1; }
}
die "limit rows not found\n" unless defined $ia && defined $ib;
for my $pair ([$ia, $db], [$ib, $da]) {
  my ($i, $d) = @$pair;
  my $l = $lines[$i];
  $l =~ s/^(\|\s*`[^`]+`\s*\|\s*).*?(\s*\|\s*\n?)$/${1}${d}${2}/ or die "swap failed\n";
  $lines[$i] = $l;
}
open my $oh, '>', $file or die "cannot write $file: $!\n";
print $oh @lines;
close $oh;
PERL
  parse_doc_registers "$ctl/swapped-limit-description.md" "$ctl/swapped-doc" ||
    setup_error "RB4 swapped-description doc parser failed"
  limit_descriptions_eval "$ctl/swapped-doc" "$ctl/swapped.log" "$ctl/swapped.rec" ||
    setup_error "RB4 swapped-description evaluator failed"
  local sm smm
  sm="$(record_field_value "$(head -n 1 "$ctl/swapped.rec")" idDescriptionMatches)" ||
    setup_error "RB4 swapped-description record has no idDescriptionMatches field"
  smm="$(record_field_value "$(head -n 1 "$ctl/swapped.rec")" mappingMismatches)" ||
    setup_error "RB4 swapped-description record has no mappingMismatches field"
  if [ "$sm" -ne 3 ] || [ "$smm" -ne 2 ]; then
    setup_error "RB4 swapped-limit-description control was not rejected as required (idDescriptionMatches=$sm mappingMismatches=$smm)" \
      "$(cat "$ctl/swapped.log")"
  fi
  emit_checked_record "rb4|role=detector-control|case=swapped-limit-description|idDescriptionMatches=$sm|mappingMismatches=$smm|rejected=1|done=1" \
    rb4 detector-control case=swapped-limit-description idDescriptionMatches=3 mappingMismatches=2 rejected=1

  # Contradictory proof/discharge claim control.
  cp "$doc_rel" "$ctl/contradictory.md"
  printf '\nThe model proves the C source and discharges the obligation.\n' >>"$ctl/contradictory.md"
  document_requirements_eval "$ctl/contradictory.md" "$repo_root" "$ctl/contradictory.log" "$ctl/contradictory.rec" "$ctl/contradictory.noclaim" ||
    setup_error "RB4 contradictory-claim evaluator failed"
  v="$(record_field_value "$(head -n 1 "$ctl/contradictory.rec")" forbiddenClaims)" || v=0
  [ "$v" -gt 0 ] || setup_error "RB4 contradictory-claim control was accepted"
  emit_checked_record "rb4|role=detector-control|case=contradictory-claim|forbiddenClaims=$v|rejected=1|done=1" \
    rb4 detector-control rejected=1

  # Broken relative link control.
  cp "$doc_rel" "$ctl/broken-link.md"
  perl -0pi -e 's#\.\./\.\./LeanIn/Model/RuntimeBoundary\.lean#../../LeanIn/Model/MissingBoundary.lean#' "$ctl/broken-link.md"
  document_requirements_eval "$ctl/broken-link.md" "$repo_root" "$ctl/broken-link.log" "$ctl/broken-link.rec" "$ctl/broken-link.noclaim" ||
    setup_error "RB4 broken-link evaluator failed"
  v="$(record_field_value "$(head -n 1 "$ctl/broken-link.rec")" resolvedLinks)" || v=0
  [ "$v" -lt 8 ] || setup_error "RB4 broken-link control was accepted"
  emit_checked_record "rb4|role=detector-control|case=broken-link|resolvedLinks=$v|rejected=1|done=1" \
    rb4 detector-control rejected=1
}

# =====================================================================================================
# RB5 — base absence observation at 56fa1406853bf388fa41d2b491af3c15d4578075
# =====================================================================================================

scoped_count() {
  local root="$1" literal="$2"
  grep -rIF -- "$literal" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null | wc -l | tr -d ' '
}

scoped_has() {
  local root="$1" literal="$2" n
  n="$(scoped_count "$root" "$literal")"
  if [ "$n" -gt 0 ]; then printf '1'; else printf '0'; fi
}

file_present() {
  [ -e "$1" ] && printf '1' || printf '0'
}

equivalence_scan() {
  # equivalence_scan <root> <outdir> — structural feature comparison over stripped Lean sources
  # and documentation pages; writes <outdir>/features.tsv.
  local root="$1" out="$2"
  mkdir -p "$out" || return 1
  find "$root" -type f -name '*.lean' | LC_ALL=C sort >"$out/lean.list" || return 1
  find "$root/docs" -type f -name '*.md' | LC_ALL=C sort >"$out/doc.list" || return 1
  perl - "$root" "$out" <<'PERL'
use strict;
use warnings;

my ($root, $out) = @ARGV;
$root =~ s{/+$}{};

sub strip_lean {
  my ($s) = @_;
  my $out = "";
  my $i = 0;
  my $n = length($s);
  my $depth = 0;
  while ($i < $n) {
    my $c = substr($s, $i, 1);
    my $c2 = substr($s, $i, 2);
    if ($depth > 0) {
      if ($c2 eq "/-") { $depth++; $out .= "  "; $i += 2; next; }
      if ($c2 eq "-/") { $depth--; $out .= "  "; $i += 2; next; }
      $out .= ($c eq "\n" ? "\n" : " ");
      $i++;
      next;
    }
    if ($c2 eq "--") {
      while ($i < $n && substr($s, $i, 1) ne "\n") { $out .= " "; $i++; }
      next;
    }
    if ($c2 eq "/-") { $depth++; $out .= "  "; $i += 2; next; }
    if ($c eq "\"") {
      $out .= " ";
      $i++;
      while ($i < $n) {
        my $ch = substr($s, $i, 1);
        if ($ch eq "\\") {
          my $nx = ($i + 1 < $n) ? substr($s, $i + 1, 1) : "";
          $out .= ($nx eq "\n" ? " \n" : "  ");
          $i += 2;
          next;
        }
        if ($ch eq "\"") { $out .= " "; $i++; last; }
        $out .= ($ch eq "\n" ? "\n" : " ");
        $i++;
      }
      next;
    }
    $out .= $c;
    $i++;
  }
  return $out;
}

sub read_file {
  my ($file) = @_;
  open my $fh, '<', $file or return "";
  local $/;
  my $c = <$fh>;
  close $fh;
  return defined $c ? $c : "";
}

sub model_features {
  my ($src) = @_;
  my @lines = split /\n/, $src;
  my @struct_fields;
  my (@type_names, @def_names);
  for my $idx (0 .. $#lines) {
    my $line = $lines[$idx];
    if ($line =~ /^\s*(?:@\[[^\]]*\]\s*)?(?:private\s+|protected\s+|noncomputable\s+)*(inductive|structure|def|abbrev|class|opaque)\s+([A-Za-z_][A-Za-z0-9_'.]*)/) {
      my ($kw, $name) = ($1, $2);
      if ($kw eq 'inductive' || $kw eq 'structure' || $kw eq 'abbrev') { push @type_names, $name; }
      if ($kw eq 'def' || $kw eq 'abbrev') { push @def_names, $name; }
      if ($kw eq 'structure') {
        my %fields;
        my $j = $idx + 1;
        while ($j <= $#lines) {
          my $sl = $lines[$j];
          last if $sl =~ /^\S/ && $sl =~ /\S/;
          last if $sl =~ /^\s*deriving\b/;
          if ($sl =~ /^\s+([A-Za-z_][A-Za-z0-9_'.]*)\s*:/) { $fields{$1} = 1; }
          $j++;
        }
        push @struct_fields, \%fields;
      }
    }
  }
  my ($m1, $m2, $m3, $m4, $m5, $m6) = (0, 0, 0, 0, 0, 0);
  for my $f (@struct_fields) {
    $m1 = 1 if $f->{refs} && $f->{marked} && $f->{published} && $f->{destroyed} && $f->{finalized} && $f->{drops};
    $m4 = 1 if $f->{registered} && $f->{registrations} && $f->{foreachKind};
    $m5 = 1 if $f->{kind} && $f->{storedPayloads} && $f->{reported};
    $m6 = 1 if $f->{payloadCredits} && $f->{payloadDrops} && $f->{publishedTotal};
  }
  my ($has_aid, $has_lid) = (0, 0);
  for my $n (@type_names) {
    $has_aid = 1 if $n =~ /AssumptionId$/;
    $has_lid = 1 if $n =~ /LimitId$/;
  }
  my ($has_areg, $has_lreg, $has_mdep) = (0, 0, 0);
  for my $n (@def_names) {
    $has_areg = 1 if $n =~ /assumptionRegister$/i;
    $has_lreg = 1 if $n =~ /limitRegister$/i;
    $has_mdep = 1 if $n =~ /MissingDependencies$/;
  }
  $m2 = ($has_aid && $has_areg) ? 1 : 0;
  $m3 = ($has_lid && $has_lreg && $has_mdep) ? 1 : 0;
  return ($m1, $m2, $m3, $m4, $m5, $m6);
}

sub doc_section_body {
  my ($lines, $idx) = @_;
  my @out;
  for my $j ($idx + 1 .. $#$lines) {
    last if $lines->[$j] =~ /^#{1,6}\s/;
    push @out, $lines->[$j];
  }
  return @out;
}

sub doc_features {
  my ($content) = @_;
  my @lines = split /\n/, $content;
  my ($d1, $d2, $d3, $d4, $d5) = (0, 0, 0, 0, 0);
  for my $i (0 .. $#lines) {
    if ($lines[$i] =~ /^#{1,6}\s+.*Scope/i) {
      my $b = join("\n", doc_section_body(\@lines, $i));
      if ($b =~ /lean/i && $b =~ /native/i &&
          $b =~ /(boundary|ownership|refcount|reference[- ]?count)/i) {
        $d1 = 1;
        last;
      }
    }
  }
  for my $i (0 .. $#lines) {
    if ($lines[$i] =~ /^#{1,6}\s+.*assumption/i) {
      my $b = join("\n", doc_section_body(\@lines, $i));
      if ($b =~ /(?<![A-Za-z0-9_])AssumptionId(?![A-Za-z0-9_])/ &&
          $b =~ /(?<![A-Za-z0-9_])assumptionRegister(?![A-Za-z0-9_])/) {
        $d2 = 1;
        last;
      }
    }
  }
  $d3 = ($content =~ /external\s+class/i && $content =~ /foreach/i) ? 1 : 0;
  if ($content =~ /BoundaryLimitId/ || $content =~ /boundaryLimitRegister/) {
    $d4 = 1;
  } else {
    for my $i (0 .. $#lines) {
      if ($lines[$i] =~ /^#{1,6}\s+.*Explicit unverified limits/i) {
        my @body = doc_section_body(\@lines, $i);
        my $rows = 0;
        for my $l (@body) { $rows++ if $l =~ /^\s*\|\s*`[^`]+`\s*\|/; }
        if ($rows >= 5) { $d4 = 1; last; }
      }
    }
  }
  my $title_names = 0;
  for my $l (@lines) {
    if ($l =~ /^#{1,6}\s+.*(runtime[- ]boundary|runtime ABI|external[- ]class)/i) {
      $title_names = 1;
      last;
    }
  }
  my $has_assumption = ($content =~ /^#{1,6}\s+.*assumption register/im) ? 1 : 0;
  my $has_limits = ($content =~ /^#{1,6}\s+.*explicit unverified limits/im) ? 1 : 0;
  my $has_declmap = ($content =~ /^#{1,6}\s+.*declaration map/im) ? 1 : 0;
  $d5 = ($title_names && $has_assumption && $has_limits && $has_declmap) ? 1 : 0;
  return ($d1, $d2, $d3, $d4, $d5);
}

sub relpath {
  my ($p) = @_;
  $p =~ s/^\Q$root\E\/?//;
  return $p;
}

my $candidate_model = "LeanIn/Model/RuntimeBoundary.lean";
my $candidate_doc = "docs/design/19-runtime-boundary.md";

my $em_src = strip_lean(read_file("$root/LeanIn/Model/RuntimeContract.lean"));
my @em = model_features($em_src);
my $em_count = $em[0] + $em[1] + $em[2] + $em[3] + $em[4] + $em[5];

my $ed_content = read_file("$root/docs/design/13-runtime-contract.md");
my @ed = doc_features($ed_content);
my @scan_docs;
open my $dl, '<', "$out/doc.list" or die "cannot read doc list: $!\n";
while (my $f = <$dl>) {
  chomp $f;
  next if $f eq "";
  my $rel = relpath($f);
  my @df = doc_features(read_file($f));
  push @scan_docs, [$rel, \@df];
}
close $dl;
my $standalone_doc_exists = 0;
for my $entry (@scan_docs) {
  next if $entry->[0] eq $candidate_doc;
  if ($entry->[0] =~ m{^docs/design/} && $entry->[1][4]) { $standalone_doc_exists = 1; last; }
}
my @ed_full = ($ed[0], $ed[1], $ed[2], $ed[3], $standalone_doc_exists);
my $ed_count = $ed_full[0] + $ed_full[1] + $ed_full[2] + $ed_full[3] + $ed_full[4];

my $equivalent_surfaces = 0;
open my $ll, '<', "$out/lean.list" or die "cannot read lean list: $!\n";
while (my $f = <$ll>) {
  chomp $f;
  next if $f eq "";
  my $rel = relpath($f);
  next if $rel eq $candidate_model;
  my $src = strip_lean(read_file($f));
  my @mf = model_features($src);
  $equivalent_surfaces++ if ($mf[0] + $mf[1] + $mf[2] + $mf[3] + $mf[4] + $mf[5]) == 6;
}
close $ll;
for my $entry (@scan_docs) {
  next if $entry->[0] eq $candidate_doc;
  my @df = @{$entry->[1]};
  $equivalent_surfaces++ if ($df[0] + $df[1] + $df[2] + $df[3] + $df[4]) == 5;
}
my $equivalent_boundary = $equivalent_surfaces > 0 ? 1 : 0;

open my $ft, '>', "$out/features.tsv" or die "cannot write features: $!\n";
print $ft join("\t", "existingModelShellState", $em[0]), "\n";
print $ft join("\t", "existingModelAssumptionRegister", $em[1]), "\n";
print $ft join("\t", "existingModelLimitRegister", $em[2]), "\n";
print $ft join("\t", "existingModelExternalClassState", $em[3]), "\n";
print $ft join("\t", "existingModelForeachRootState", $em[4]), "\n";
print $ft join("\t", "existingModelRootCreditState", $em[5]), "\n";
print $ft join("\t", "existingModelEquivalentFeatures", $em_count), "\n";
print $ft join("\t", "existingDocBoundaryScope", $ed_full[0]), "\n";
print $ft join("\t", "existingDocAssumptionRegister", $ed_full[1]), "\n";
print $ft join("\t", "existingDocExternalClassForeach", $ed_full[2]), "\n";
print $ft join("\t", "existingDocExplicitLimitRegister", $ed_full[3]), "\n";
print $ft join("\t", "existingDocStandaloneBoundaryPage", $ed_full[4]), "\n";
print $ft join("\t", "existingDocEquivalentFeatures", $ed_count), "\n";
print $ft join("\t", "equivalentSurfaces", $equivalent_surfaces), "\n";
print $ft join("\t", "equivalentBoundary", $equivalent_boundary), "\n";
close $ft;
PERL
}

run_rb5() {
  local work="$tmp/work-rb5"
  mkdir -p "$work" || setup_error "cannot create RB5 work directory"
  command -v git >/dev/null 2>&1 || setup_error "git is unavailable"
  command -v tar >/dev/null 2>&1 || setup_error "tar is unavailable"
  local root="$tmp/base-archive"
  mkdir -p "$root" || setup_error "cannot create the isolated base archive directory"
  local tarfile="$tmp/base-archive.tar"
  local rc=0
  timeout "$watchdog" git archive "$base_commit" >"$tarfile" 2>"$tmp/base-archive.err" || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "git archive $base_commit exceeded its watchdog ($watchdog s)"
  fi
  [ "$rc" -eq 0 ] || setup_error "could not create the isolated base archive for $base_commit" "$(cat "$tmp/base-archive.err" 2>/dev/null || true)"
  rc=0
  timeout "$watchdog" tar -x -f "$tarfile" -C "$root" 2>"$tmp/base-extract.err" || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "tar extraction of the base archive exceeded its watchdog ($watchdog s)"
  fi
  [ "$rc" -eq 0 ] || setup_error "could not extract the isolated base archive for $base_commit" "$(cat "$tmp/base-extract.err" 2>/dev/null || true)"
  [ -d "$root/docs" ] || setup_error "base archive has no docs directory: $root"
  [ -d "$root/LeanIn" ] || setup_error "base archive has no LeanIn directory: $root"

  # Relation 1: absence evidence.
  local model_present contract_md_present contract_sh_present doc_present
  model_present="$(file_present "$root/$model_rel")"
  contract_md_present="$(file_present "$root/$contract_md_rel")"
  contract_sh_present="$(file_present "$root/$contract_sh_rel")"
  doc_present="$(file_present "$root/$doc_rel")"
  local namespace_matches assumption_id_matches limit_id_matches
  local shell_state_matches class_state_matches foreach_state_matches root_state_matches
  namespace_matches="$(scoped_count "$root" 'namespace LeanIn.Model.RuntimeBoundary')"
  assumption_id_matches="$(scoped_count "$root" 'BoundaryAssumptionId')"
  limit_id_matches="$(scoped_count "$root" 'BoundaryLimitId')"
  shell_state_matches="$(scoped_count "$root" 'ShellState')"
  class_state_matches="$(scoped_count "$root" 'ClassState')"
  foreach_state_matches="$(scoped_count "$root" 'ForeachState')"
  root_state_matches="$(scoped_count "$root" 'RootState')"
  local source_name_matches roadmap_path_matches tree_path_matches
  source_name_matches="$(scoped_count "$root" '19-runtime-boundary.md')"
  roadmap_path_matches=0
  local p n
  for p in "LeanIn/Model/RuntimeBoundary.lean" "tests/runtime-boundary-contract.md" \
    "tests/runtime-boundary-contract.sh" "docs/design/19-runtime-boundary.md"; do
    n="$(grep -oF -- "$p" "$root/ROADMAP.md" 2>/dev/null | wc -l | tr -d ' ' || true)"
    roadmap_path_matches=$((roadmap_path_matches + n))
  done
  tree_path_matches=0
  for p in "LeanIn/Model/RuntimeBoundary.lean" "tests/runtime-boundary-contract.md" \
    "tests/runtime-boundary-contract.sh" "docs/design/19-runtime-boundary.md"; do
    n="$(grep -rIF -- "$p" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null | wc -l | tr -d ' ' || true)"
    tree_path_matches=$((tree_path_matches + n))
  done
  local absence_rec="rb5|role=absence-evidence|baseCommit=$base_commit|modelPresent=$model_present|contractMdPresent=$contract_md_present|contractShPresent=$contract_sh_present|docPresent=$doc_present|namespaceMatches=$namespace_matches|assumptionIdMatches=$assumption_id_matches|limitIdMatches=$limit_id_matches|shellStateMatches=$shell_state_matches|classStateMatches=$class_state_matches|foreachStateMatches=$foreach_state_matches|rootStateMatches=$root_state_matches|sourceNameMatches=$source_name_matches|roadmapPathMatches=$roadmap_path_matches|treePathMatches=$tree_path_matches|done=1"
  exact_record_keys_check "$absence_rec" rb5 absence-evidence baseCommit modelPresent \
    contractMdPresent contractShPresent docPresent namespaceMatches assumptionIdMatches \
    limitIdMatches shellStateMatches classStateMatches foreachStateMatches rootStateMatches \
    sourceNameMatches roadmapPathMatches treePathMatches ||
    setup_error "malformed, repeated or missing-field absence-evidence role record" "record: [$absence_rec]"
  assert_field "$absence_rec" baseCommit "$base_commit"
  assert_field "$absence_rec" modelPresent 0
  assert_field "$absence_rec" contractMdPresent 0
  assert_field "$absence_rec" contractShPresent 0
  assert_field "$absence_rec" docPresent 0
  assert_field "$absence_rec" namespaceMatches 0
  assert_field "$absence_rec" assumptionIdMatches 0
  assert_field "$absence_rec" limitIdMatches 0
  assert_field "$absence_rec" shellStateMatches 0
  assert_field "$absence_rec" classStateMatches 0
  assert_field "$absence_rec" foreachStateMatches 0
  assert_field "$absence_rec" rootStateMatches 0
  assert_field "$absence_rec" sourceNameMatches 0
  assert_field "$absence_rec" roadmapPathMatches 4
  assert_field "$absence_rec" treePathMatches 0
  printf '%s\n' "$absence_rec"

  # Relation 2: detector-validity control on the same archive and detectors.
  local contract13_present runtime_model_present fixture_md_present fixture_sh_present
  contract13_present="$(file_present "$root/docs/design/13-runtime-contract.md")"
  runtime_model_present="$(file_present "$root/LeanIn/Model/RuntimeContract.lean")"
  fixture_md_present="$(file_present "$root/tests/lower-layer-contract.md")"
  fixture_sh_present="$(file_present "$root/tests/lower-layer-contract.sh")"
  local section2_matches ctrl_namespace_matches objstate_matches objinitial_matches
  local ctrl_assumption_id_matches ctrl_assumption_register_matches mark_mt_matches
  section2_matches="$(grep -Fxc -- '## 2. Lean object ownership and reference counting' "$root/docs/design/13-runtime-contract.md" 2>/dev/null | sed 's/^0$/0/')"
  if [ "${section2_matches:-0}" -gt 0 ]; then section2_matches=1; else section2_matches=0; fi
  ctrl_namespace_matches="$(grep -Fq -- 'namespace LeanIn.Model.RuntimeContract' "$root/LeanIn/Model/RuntimeContract.lean" 2>/dev/null && printf 1 || printf 0)"
  objstate_matches="$(grep -Fq -- 'ObjState' "$root/LeanIn/Model/RuntimeContract.lean" 2>/dev/null && printf 1 || printf 0)"
  objinitial_matches="$(grep -Fq -- 'objInitial_inv' "$root/LeanIn/Model/RuntimeContract.lean" 2>/dev/null && printf 1 || printf 0)"
  ctrl_assumption_id_matches="$(scoped_has "$root" 'AssumptionId')"
  ctrl_assumption_register_matches="$(scoped_has "$root" 'assumptionRegister')"
  mark_mt_matches="$(scoped_has "$root" 'lean_mark_mt')"
  local ctrl_rec="rb5|role=detector-validity-control|baseCommit=$base_commit|contract13Present=$contract13_present|modelPresent=$runtime_model_present|fixtureMdPresent=$fixture_md_present|fixtureShPresent=$fixture_sh_present|section2Matches=$section2_matches|namespaceMatches=$ctrl_namespace_matches|objStateMatches=$objstate_matches|objInitialInvMatches=$objinitial_matches|assumptionIdMatches=$ctrl_assumption_id_matches|assumptionRegisterMatches=$ctrl_assumption_register_matches|markMtMatches=$mark_mt_matches|done=1"
  exact_record_keys_check "$ctrl_rec" rb5 detector-validity-control baseCommit \
    contract13Present modelPresent fixtureMdPresent fixtureShPresent section2Matches \
    namespaceMatches objStateMatches objInitialInvMatches assumptionIdMatches \
    assumptionRegisterMatches markMtMatches ||
    setup_error "malformed, repeated or missing-field detector-validity-control role record" "record: [$ctrl_rec]"
  assert_field "$ctrl_rec" baseCommit "$base_commit"
  assert_field "$ctrl_rec" contract13Present 1
  assert_field "$ctrl_rec" modelPresent 1
  assert_field "$ctrl_rec" fixtureMdPresent 1
  assert_field "$ctrl_rec" fixtureShPresent 1
  assert_field "$ctrl_rec" section2Matches 1
  assert_field "$ctrl_rec" namespaceMatches 1
  assert_field "$ctrl_rec" objStateMatches 1
  assert_field "$ctrl_rec" objInitialInvMatches 1
  assert_field "$ctrl_rec" assumptionIdMatches 1
  assert_field "$ctrl_rec" assumptionRegisterMatches 1
  assert_field "$ctrl_rec" markMtMatches 1
  printf '%s\n' "$ctrl_rec"

  # Relation 3: equivalent exposure under another name.
  local runtime_contract_present lower_layer_fixture_present proofs09_present
  runtime_contract_present="$(file_present "$root/LeanIn/Model/RuntimeContract.lean")"
  lower_layer_fixture_present="$(file_present "$root/tests/lower-layer-contract.sh")"
  proofs09_present="$(file_present "$root/docs/design/09-proofs.md")"
  local runtime_shells_with_foreach=0 f
  for f in "LeanIn/Runtime/LaneHandoff/Core.lean" "LeanIn/Runtime/PinnedCell.lean" \
    "LeanIn/Runtime/VM.lean"; do
    if [ -f "$root/$f" ] && grep -Fq -- 'foreach' "$root/$f" 2>/dev/null; then
      runtime_shells_with_foreach=$((runtime_shells_with_foreach + 1))
    fi
  done
  local eqdir="$work/equivalence"
  equivalence_scan "$root" "$eqdir" ||
    setup_error "RB5 equivalence feature scan failed"
  local -A eq=()
  local k v
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] || continue
    eq["$k"]="$v"
  done <"$eqdir/features.tsv"
  for k in existingModelShellState existingModelAssumptionRegister existingModelLimitRegister \
    existingModelExternalClassState existingModelForeachRootState existingModelRootCreditState \
    existingModelEquivalentFeatures existingDocBoundaryScope existingDocAssumptionRegister \
    existingDocExternalClassForeach existingDocExplicitLimitRegister \
    existingDocStandaloneBoundaryPage existingDocEquivalentFeatures equivalentSurfaces \
    equivalentBoundary; do
    [ -n "${eq[$k]:-}" ] || setup_error "RB5 equivalence scan did not produce field $k"
  done
  local exposure_rec="rb5|role=equivalent-exposure|baseCommit=$base_commit|runtimeContractPresent=$runtime_contract_present|contract13Present=$contract13_present|lowerLayerFixturePresent=$lower_layer_fixture_present|proofs09Present=$proofs09_present|runtimeShellsWithForeach=$runtime_shells_with_foreach|existingModelShellState=${eq[existingModelShellState]}|existingModelAssumptionRegister=${eq[existingModelAssumptionRegister]}|existingModelLimitRegister=${eq[existingModelLimitRegister]}|existingModelExternalClassState=${eq[existingModelExternalClassState]}|existingModelForeachRootState=${eq[existingModelForeachRootState]}|existingModelRootCreditState=${eq[existingModelRootCreditState]}|existingModelEquivalentFeatures=${eq[existingModelEquivalentFeatures]}|requiredModelBoundaryFeatures=6|existingDocBoundaryScope=${eq[existingDocBoundaryScope]}|existingDocAssumptionRegister=${eq[existingDocAssumptionRegister]}|existingDocExternalClassForeach=${eq[existingDocExternalClassForeach]}|existingDocExplicitLimitRegister=${eq[existingDocExplicitLimitRegister]}|existingDocStandaloneBoundaryPage=${eq[existingDocStandaloneBoundaryPage]}|existingDocEquivalentFeatures=${eq[existingDocEquivalentFeatures]}|requiredDocBoundaryFeatures=5|equivalentSurfaces=${eq[equivalentSurfaces]}|equivalentBoundary=${eq[equivalentBoundary]}|done=1"
  exact_record_keys_check "$exposure_rec" rb5 equivalent-exposure baseCommit \
    runtimeContractPresent contract13Present lowerLayerFixturePresent proofs09Present \
    runtimeShellsWithForeach existingModelShellState existingModelAssumptionRegister \
    existingModelLimitRegister existingModelExternalClassState existingModelForeachRootState \
    existingModelRootCreditState existingModelEquivalentFeatures requiredModelBoundaryFeatures \
    existingDocBoundaryScope existingDocAssumptionRegister existingDocExternalClassForeach \
    existingDocExplicitLimitRegister existingDocStandaloneBoundaryPage existingDocEquivalentFeatures \
    requiredDocBoundaryFeatures equivalentSurfaces equivalentBoundary ||
    setup_error "malformed, repeated or missing-field equivalent-exposure role record" "record: [$exposure_rec]"
  assert_field "$exposure_rec" baseCommit "$base_commit"
  assert_field "$exposure_rec" runtimeContractPresent 1
  assert_field "$exposure_rec" contract13Present 1
  assert_field "$exposure_rec" lowerLayerFixturePresent 1
  assert_field "$exposure_rec" proofs09Present 1
  assert_field "$exposure_rec" runtimeShellsWithForeach 3
  assert_field "$exposure_rec" existingModelShellState 1
  assert_field "$exposure_rec" existingModelAssumptionRegister 1
  assert_field "$exposure_rec" existingModelLimitRegister 0
  assert_field "$exposure_rec" existingModelExternalClassState 0
  assert_field "$exposure_rec" existingModelForeachRootState 0
  assert_field "$exposure_rec" existingModelRootCreditState 0
  assert_field "$exposure_rec" existingModelEquivalentFeatures 2
  assert_field "$exposure_rec" requiredModelBoundaryFeatures 6
  assert_field "$exposure_rec" existingDocBoundaryScope 1
  assert_field "$exposure_rec" existingDocAssumptionRegister 1
  assert_field "$exposure_rec" existingDocExternalClassForeach 1
  assert_field "$exposure_rec" existingDocExplicitLimitRegister 0
  assert_field "$exposure_rec" existingDocStandaloneBoundaryPage 0
  assert_field "$exposure_rec" existingDocEquivalentFeatures 3
  assert_field "$exposure_rec" requiredDocBoundaryFeatures 5
  assert_field "$exposure_rec" equivalentSurfaces 0
  assert_field "$exposure_rec" equivalentBoundary 0
  printf '%s\n' "$exposure_rec"

  # Same-run near-equivalent controls on temporary copies of the isolated archive.
  local complete_root="$tmp/rb5-control-complete"
  cp -a "$root" "$complete_root" ||
    setup_error "cannot copy the isolated base archive for the complete near-equivalent control"
  cat >"$complete_root/LeanIn/Model/AlternateRuntimeBoundary.lean" <<'EOF'
module

public import Std

namespace LeanIn.Model.AlternateRuntimeBoundary

structure AltShellFields where
  refs : Nat := 0
  marked : Bool := false
  published : Bool := false
  destroyed : Bool := false
  finalized : Bool := false
  drops : Nat := 0

inductive AltAssumptionId where
  | altOne

def altAssumptionRegister : List AltAssumptionId := [.altOne]

inductive AltLimitId where
  | altLimit

def altLimitRegister : List AltLimitId := [.altLimit]

def altMissingDependencies : AltAssumptionId → List AltLimitId
  | .altOne => [.altLimit]

structure AltClassState where
  registered : Bool := false
  registrations : Nat := 0
  foreachKind : Nat := 0

structure AltForeachState where
  kind : Nat := 0
  storedPayloads : List Nat := []
  reported : List Nat := []

structure AltRootState where
  payloadCredits : Nat := 0
  payloadDrops : Nat := 0
  publishedTotal : Nat := 0

end LeanIn.Model.AlternateRuntimeBoundary
EOF
  cat >"$complete_root/docs/design/alternate-runtime-boundary.md" <<'EOF'
# Alternate runtime-boundary and external-class model

## 1. Scope and boundary

This alternate page describes the Lean/native boundary, ownership and reference refcount scope.

## 2. Named assumption register

The register names mirror `AssumptionId` and `assumptionRegister`.

## 3. External class and foreach

The external class registration and `foreach` boundary text.

## 4. Explicit unverified limits

| Limit id | Explicit unverified limit |
| --- | --- |
| `altLimitA` | Alternate limit one. |
| `altLimitB` | Alternate limit two. |
| `altLimitC` | Alternate limit three. |
| `altLimitD` | Alternate limit four. |
| `altLimitE` | Alternate limit five. |

## 5. Declaration map

Declaration map for the alternate page.
EOF
  local complete_scan="$tmp/rb5-control-complete-scan"
  equivalence_scan "$complete_root" "$complete_scan" ||
    setup_error "RB5 complete near-equivalent control scan failed"
  local cmp_surfaces cmp_boundary
  cmp_surfaces="$(awk -F'\t' '$1 == "equivalentSurfaces" { print $2 }' "$complete_scan/features.tsv")"
  cmp_boundary="$(awk -F'\t' '$1 == "equivalentBoundary" { print $2 }' "$complete_scan/features.tsv")"
  if [ "$cmp_surfaces" != "2" ] || [ "$cmp_boundary" != "1" ]; then
    setup_error "RB5 complete near-equivalent control was not detected (equivalentSurfaces=$cmp_surfaces equivalentBoundary=$cmp_boundary)" \
      "$(cat "$complete_scan/features.tsv")"
  fi
  local complete_rec="rb5|role=equivalent-exposure-control|case=near-equivalent-complete|equivalentSurfaces=$cmp_surfaces|equivalentBoundary=$cmp_boundary|detected=1|done=1"
  exact_record_keys_check "$complete_rec" rb5 equivalent-exposure-control case \
    equivalentSurfaces equivalentBoundary detected ||
    setup_error "malformed complete near-equivalent control record" "record: [$complete_rec]"
  emit_checked_record "$complete_rec" rb5 equivalent-exposure-control \
    case=near-equivalent-complete equivalentSurfaces=2 equivalentBoundary=1 detected=1
  rm -rf "$complete_root" "$complete_scan"

  local partial_root="$tmp/rb5-control-partial"
  cp -a "$root" "$partial_root" ||
    setup_error "cannot copy the isolated base archive for the partial near-miss control"
  cat >"$partial_root/LeanIn/Model/NearMissBoundary.lean" <<'EOF'
module

public import Std

namespace LeanIn.Model.NearMissBoundary

structure NearShellFields where
  refs : Nat := 0
  marked : Bool := false
  published : Bool := false
  destroyed : Bool := false
  finalized : Bool := false
  drops : Nat := 0

inductive NearAssumptionId where
  | nearOne

def nearAssumptionRegister : List NearAssumptionId := [.nearOne]

structure NearClassState where
  registered : Bool := false
  registrations : Nat := 0
  foreachKind : Nat := 0

structure NearForeachState where
  kind : Nat := 0
  storedPayloads : List Nat := []
  reported : List Nat := []

structure NearRootState where
  payloadCredits : Nat := 0
  payloadDrops : Nat := 0
  publishedTotal : Nat := 0

end LeanIn.Model.NearMissBoundary
EOF
  cat >"$partial_root/docs/design/near-miss-boundary.md" <<'EOF'
# Near miss notes

## 1. Scope and boundary

This page covers the Lean/native boundary, ownership and refcount notes.

## 2. Named assumption register

The register names mirror `AssumptionId` and `assumptionRegister`.

## 3. External class and foreach

The external class registration and `foreach` notes.

## 4. Explicit unverified limits

| Limit id | Explicit unverified limit |
| --- | --- |
| `nearLimitA` | Near-miss limit one. |
| `nearLimitB` | Near-miss limit two. |
| `nearLimitC` | Near-miss limit three. |
| `nearLimitD` | Near-miss limit four. |
| `nearLimitE` | Near-miss limit five. |
EOF
  local partial_scan="$tmp/rb5-control-partial-scan"
  equivalence_scan "$partial_root" "$partial_scan" ||
    setup_error "RB5 partial near-miss control scan failed"
  local p_surfaces p_boundary
  p_surfaces="$(awk -F'\t' '$1 == "equivalentSurfaces" { print $2 }' "$partial_scan/features.tsv")"
  p_boundary="$(awk -F'\t' '$1 == "equivalentBoundary" { print $2 }' "$partial_scan/features.tsv")"
  if [ "$p_surfaces" != "0" ] || [ "$p_boundary" != "0" ]; then
    setup_error "RB5 partial near-miss control was flagged (equivalentSurfaces=$p_surfaces equivalentBoundary=$p_boundary)" \
      "$(cat "$partial_scan/features.tsv")"
  fi
  local partial_rec="rb5|role=equivalent-exposure-control|case=partial-near-miss|equivalentSurfaces=$p_surfaces|equivalentBoundary=$p_boundary|detected=1|done=1"
  exact_record_keys_check "$partial_rec" rb5 equivalent-exposure-control case \
    equivalentSurfaces equivalentBoundary detected ||
    setup_error "malformed partial near-miss control record" "record: [$partial_rec]"
  emit_checked_record "$partial_rec" rb5 equivalent-exposure-control \
    case=partial-near-miss equivalentSurfaces=0 equivalentBoundary=0 detected=1
  rm -rf "$partial_root" "$partial_scan"

  # Role-record parser self-controls: malformed, repeated, missing and extra fields are rejected.
  local bad_rec
  bad_rec="rb5|role=absence-evidence|baseCommit=$base_commit|modelPresent=0|modelPresent=0|done=1"
  if exact_record_keys_check "$bad_rec" rb5 absence-evidence baseCommit modelPresent; then
    setup_error "RB5 role-record parser accepted a repeated-field record"
  fi
  bad_rec="rb5|role=absence-evidence|baseCommit=$base_commit|done=1"
  if exact_record_keys_check "$bad_rec" rb5 absence-evidence baseCommit modelPresent; then
    setup_error "RB5 role-record parser accepted a missing-field record"
  fi
  bad_rec="rb5|role=absence-evidence|baseCommit=$base_commit|modelPresent=0|extraField=1|done=1"
  if exact_record_keys_check "$bad_rec" rb5 absence-evidence baseCommit modelPresent; then
    setup_error "RB5 role-record parser accepted an extra-field record"
  fi
  bad_rec="rb5|role=equivalent-exposure-control|case=near-equivalent-complete|equivalentSurfaces=2|equivalentSurfaces=2|equivalentBoundary=1|detected=1|done=1"
  if exact_record_keys_check "$bad_rec" rb5 equivalent-exposure-control case equivalentSurfaces equivalentBoundary detected; then
    setup_error "RB5 control-record parser accepted a repeated-field record"
  fi
  bad_rec="rb5|role=equivalent-exposure-control|case=near-equivalent-complete|equivalentSurfaces=2|equivalentBoundary=1|done=1"
  if exact_record_keys_check "$bad_rec" rb5 equivalent-exposure-control case equivalentSurfaces equivalentBoundary detected; then
    setup_error "RB5 control-record parser accepted a missing-field record"
  fi
  bad_rec="rb5|role=equivalent-exposure-control|case=near-equivalent-complete|equivalentSurfaces=2|equivalentBoundary=1|detected=1|extraField=1|done=1"
  if exact_record_keys_check "$bad_rec" rb5 equivalent-exposure-control case equivalentSurfaces equivalentBoundary detected; then
    setup_error "RB5 control-record parser accepted an extra-field record"
  fi

  printf 'runtime-boundary-contract: base absence observation complete (not a scenario red)\n'
  exit 3
}

case "$scenario" in
RB1) run_rb1 ;;
RB2) run_rb2 ;;
RB3) run_rb3 ;;
RB4) run_rb4 ;;
RB5) run_rb5 ;;
esac

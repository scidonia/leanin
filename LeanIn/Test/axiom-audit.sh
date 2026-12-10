#!/usr/bin/env bash
#
# axiom-audit.sh — the compile-failing axiom audit for the four model modules.
#
# LeanIn/Test/AxiomAudit.lean resolves every source-authored theorem in LeanIn/Model/Cancel.lean,
# Cell.lean, OwnerLifetime.lean and Ordering.lean, collects each theorem's transitive axioms, and fails
# elaboration outside {propext, Classical.choice, Quot.sound}. This wrapper supplies the checks the Lean
# command cannot make by itself:
#
#   1. the explicit manifest matches each source file's own `theorem`/`lemma` declaration names and count,
#      including modifier forms such as `protected`, and holds no duplicate name; a declaration-shaped
#      line the scan cannot classify fails the check instead of being skipped;
#   2. the clean compile accepts every manifest name exactly once, reporting a pass for each;
#   3. a temporary copy seeded with `axiom seeded_bad_axiom : False` and a theorem that depends on it fails
#      compilation, naming both the theorem and the offending axiom;
#   4. temporary source copies add an unlisted `protected theorem`, an unlisted `public theorem`, a valid
#      string containing `/-` before an inventoried theorem, an unterminated block comment, and an
#      unclassifiable declaration form; each must be identified as unaccounted, still inventoried, or
#      reported, never silently skipped.
#
# The seeded fixture lives only in a temporary directory; no model theorem or proof is touched. A clean
# audit failure is this check's assertion failure (exit 1). A manifest that disagrees with the sources, a
# missing build artifact, or a report that does not match the manifest is a defect of this check (exit 2),
# never a silent pass.
#
# Build the model modules before this check; LeanIn/Test is outside the Lake library globs:
#   nix develop -c lake build LeanIn.Model.Cancel LeanIn.Model.Cell LeanIn.Model.OwnerLifetime LeanIn.Model.Ordering
#   nix develop -c bash LeanIn/Test/axiom-audit.sh

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

audit_lean="LeanIn/Test/AxiomAudit.lean"
[ -f "$audit_lean" ] || setup_error "missing audit file $audit_lean"

for module in Cancel Cell OwnerLifetime Ordering; do
  [ -f "LeanIn/Model/$module.lean" ] || setup_error "missing model source LeanIn/Model/$module.lean"
  [ -f ".lake/build/lib/lean/LeanIn/Model/$module.olean" ] || setup_error \
    "missing build artifact .lake/build/lib/lean/LeanIn/Model/$module.olean" \
    "build the model modules first: nix develop -c lake build LeanIn.Model.Cancel LeanIn.Model.Cell LeanIn.Model.OwnerLifetime LeanIn.Model.Ordering"
done

# The manifest: every indented line between the two sentinel comments. The command line and comments are
# not names.
manifest="$tmp/manifest.txt"
awk '
  /^-- BEGIN axiom-audit manifest$/ { inside = 1; next }
  /^-- END axiom-audit manifest$/   { inside = 0; next }
  inside {
    line = $0
    sub(/^[[:space:]]+/, "", line)
    sub(/[[:space:]]+$/, "", line)
    if (line != "" && line !~ /^#/ && line !~ /^--/) print line
  }
' "$audit_lean" > "$manifest" || setup_error "cannot extract the manifest from $audit_lean"

manifest_count="$(wc -l < "$manifest")"
[ "$manifest_count" -gt 0 ] || setup_error "manifest in $audit_lean is empty"

duplicates="$(sort "$manifest" | uniq -d)"
[ -z "$duplicates" ] || setup_error "duplicate names in the manifest" $duplicates

declare -a modules=(Cancel Cell OwnerLifetime Ordering)

# Emit the fully qualified names of one module's theorem/lemma declarations. Every valid declaration
# modifier is accepted, including `public` and `protected`; attributes and modifiers may appear in any
# order. Block comments (including doc comments), line comments and string-literal contents are removed
# first, so a comment marker inside a valid string cannot hide later declarations. A code line that still
# contains `theorem`/`lemma` as a keyword but that the scan cannot classify is reported as an inventory
# error, and so is a block comment or string left open at end of file: an unparsed or hidden declaration
# is never treated as absent.
source_inventory() { # <module> <model-dir>
  awk -v module="$1" '
    function inventory_error(text) {
      print "inventory error: cannot classify potential theorem/lemma declaration: " text > "/dev/stderr"
      bad = 1
    }
    BEGIN { credit = 0; depth = 0; instring = 0; bad = 0 }
    {
      raw = $0
      if (raw ~ /^namespace[[:space:]]+Credit([[:space:]]|$)/) credit = 1
      if (raw ~ /^end[[:space:]]+Credit([[:space:]]|$)/) credit = 0

      # Remove nested block comments, line comments and string contents, keeping only code text.
      code = raw
      text = ""
      while (1) {
        if (depth > 0) {
          o = index(code, "/-")
          c = index(code, "-/")
          if (o != 0 && (c == 0 || o < c)) { depth = depth + 1; code = substr(code, o + 2); continue }
          if (c == 0) { code = ""; break }
          depth = depth - 1
          code = substr(code, c + 2)
          continue
        }
        if (instring) {
          p = 1
          close_at = 0
          while (p <= length(code)) {
            ch = substr(code, p, 1)
            if (ch == "\\") { p = p + 2; continue }
            if (ch == "\"") { close_at = p; break }
            p = p + 1
          }
          if (close_at == 0) { code = ""; break }
          code = substr(code, close_at + 1)
          instring = 0
          continue
        }
        q = index(code, "\"")
        p = index(code, "/-")
        d = index(code, "--")
        first = 0
        kind = ""
        if (q != 0) { first = q; kind = "string" }
        if (p != 0 && (first == 0 || p < first)) { first = p; kind = "comment" }
        if (d != 0 && (first == 0 || d < first)) { first = d; kind = "line" }
        if (first == 0) { text = text code; break }
        if (kind == "line") { text = text substr(code, 1, first - 1); break }
        text = text substr(code, 1, first - 1)
        if (kind == "string") { code = substr(code, first + 1); instring = 1 }
        else { code = substr(code, first + 2); depth = 1 }
      }
      sub(/^[[:space:]]+/, "", text)
      sub(/[[:space:]]+$/, "", text)
      if (text == "") next

      # Consume attributes and declaration modifiers in any order.
      changed = 1
      while (changed) {
        changed = 0
        if (text ~ /^@\[[^]]*\][[:space:]]*/) {
          sub(/^@\[[^]]*\][[:space:]]*/, "", text)
          changed = 1
          continue
        }
        if (text ~ /^(public|private|protected|noncomputable|unsafe|partial|nonrec)[[:space:]]+/) {
          sub(/^(public|private|protected|noncomputable|unsafe|partial|nonrec)[[:space:]]+/, "", text)
          changed = 1
        }
      }

      if (text ~ /^(theorem|lemma)[[:space:]]/) {
        sub(/^(theorem|lemma)[[:space:]]+/, "", text)
        if (text ~ /^[A-Za-z_]/) {
          match(text, /^[A-Za-z0-9_'"'"'.]+/)
          name = substr(text, 1, RLENGTH)
          if (module == "Cancel") prefix = "LeanIn.Model."
          else if (module == "Ordering") prefix = "LeanIn.Model.Ordering."
          else if (credit) prefix = "LeanIn.Model." module ".Credit."
          else prefix = "LeanIn.Model." module "."
          print prefix name
        } else {
          inventory_error(raw)
        }
      } else if (text ~ /(^|[^A-Za-z0-9_])(theorem|lemma)([^A-Za-z0-9_]|$)/) {
        inventory_error(raw)
      }
    }
    END {
      if (depth > 0) {
        print "inventory error: unterminated block comment at end of file" > "/dev/stderr"
        bad = 1
      }
      if (instring) {
        print "inventory error: unterminated string literal at end of file" > "/dev/stderr"
        bad = 1
      }
      if (bad) exit 3
    }
  ' "$2/$1.lean"
}

source_names="$tmp/source-names.txt"
: > "$source_names"
for module in "${modules[@]}"; do
  module_names="$tmp/inventory-$module.txt"
  module_errors="$tmp/inventory-$module.err"
  if ! source_inventory "$module" LeanIn/Model > "$module_names" 2> "$module_errors"; then
    cat "$module_errors" >&2
    setup_error "cannot classify a potential theorem/lemma declaration in LeanIn/Model/$module.lean"
  fi
  cat "$module_names" >> "$source_names"
done

sort -u "$source_names" > "$tmp/source-names.sorted" || setup_error "cannot sort source theorem names"
sort -u "$manifest" > "$tmp/manifest.sorted" || setup_error "cannot sort manifest names"

omitted="$(comm -23 "$tmp/source-names.sorted" "$tmp/manifest.sorted")"
[ -z "$omitted" ] || setup_error "the manifest omits source theorem declarations" $omitted

unlisted="$(comm -13 "$tmp/source-names.sorted" "$tmp/manifest.sorted")"
[ -z "$unlisted" ] || setup_error "the manifest names constants that are not source theorem declarations" $unlisted

# The same inventory as per-module counts: a module whose declarations are not one-for-one with its
# manifest names is a defect of this check.
declare -a patterns=(
  '^LeanIn\.Model\.[^.]+$'
  '^LeanIn\.Model\.Cell\.'
  '^LeanIn\.Model\.OwnerLifetime\.'
  '^LeanIn\.Model\.Ordering\.'
)
declare -a source_counts=()
for i in "${!modules[@]}"; do
  module="${modules[$i]}"
  pattern="${patterns[$i]}"
  source_count="$(wc -l < "$tmp/inventory-$module.txt")"
  module_manifest_count="$(grep -cE "$pattern" "$manifest" || true)"
  source_counts+=("$source_count")
  if [ "$source_count" != "$module_manifest_count" ]; then
    setup_error "manifest disagrees with LeanIn/Model/$module.lean" \
      "source theorem/lemma declarations: $source_count" \
      "manifest names in this module:     $module_manifest_count"
  fi
done

# The clean positive control: every manifest name must be a theorem, depend only on the permitted axioms,
# and be reported exactly once.
clean_log="$tmp/clean.log"
if ! lake env lean "$audit_lean" > "$clean_log" 2>&1; then
  cat "$clean_log" >&2
  fail "clean audit rejected one or more theorems (exit 1)"
fi
cat "$clean_log"

report_names="$tmp/report-names.txt"
grep -E 'axiom-audit: (PASS|FAIL) ' "$clean_log" \
  | sed -E 's/.*axiom-audit: (PASS|FAIL) ([^ ]+).*/\2/' \
  | sort > "$report_names" || true

report_count="$(wc -l < "$report_names")"
if [ "$report_count" != "$manifest_count" ]; then
  cat "$clean_log" >&2
  fail "the audit reported $report_count results for $manifest_count manifest names"
fi

repeated="$(uniq -d "$report_names")"
[ -z "$repeated" ] || fail "the audit reported some names more than once" $repeated

missing="$(comm -23 <(sort "$manifest") "$report_names")"
[ -z "$missing" ] || fail "the manifest names below have no audit result" $missing

extra="$(comm -13 <(sort "$manifest") "$report_names")"
[ -z "$extra" ] || fail "the audit reported names outside the manifest" $extra

failed_results="$(grep -c 'axiom-audit: FAIL ' "$clean_log" || true)"
[ "$failed_results" = 0 ] || fail "the clean run reports $failed_results failing theorems"

# The seeded negative control: a temporary copy of the same check, extended with a fresh axiom and a
# theorem that depends on it. The copy must fail to compile, and the failure must name the theorem and the
# offending axiom together.
negative_lean="$tmp/AxiomAuditNegative.lean"
{
  cat "$audit_lean"
  cat <<'FIXTURE'

axiom seeded_bad_axiom : False
theorem seeded_bad : False := seeded_bad_axiom
#assert_core_axioms seeded_bad
FIXTURE
} > "$negative_lean" || setup_error "cannot create the seeded negative control"

negative_log="$tmp/negative.log"
if lake env lean "$negative_lean" > "$negative_log" 2>&1; then
  cat "$negative_log" >&2
  fail "the seeded forbidden dependency compiled; the audit did not reject it"
fi

# The manifest portion must still pass in the negative run: the seeded theorem alone causes the rejection.
negative_passes="$(grep -c 'axiom-audit: PASS ' "$negative_log" || true)"
if [ "$negative_passes" != "$manifest_count" ]; then
  cat "$negative_log" >&2
  fail "the seeded negative control lost clean results ($negative_passes of $manifest_count passed)"
fi

flat="$(tr '\n' ' ' < "$negative_log" | tr -s ' ')"
expected="theorem seeded_bad depends on disallowed axiom seeded_bad_axiom"
if ! grep -qF "$expected" <<< "$flat"; then
  cat "$negative_log" >&2
  fail "the seeded negative control failed without naming the theorem and its offending axiom" \
    "expected to find: $expected"
fi

# The inventory control: a temporary copy of the four sources gains an unlisted `protected theorem`
# inside the Cell namespace. The scan must see it (a skipped modifier would omit it), and the comparison
# against the unchanged manifest must name it as unaccounted rather than passing.
protected_root="$tmp/inventory-protected"
mkdir -p "$protected_root/Model" || setup_error "cannot create the protected-declaration control directory"
for module in "${modules[@]}"; do
  if [ "$module" = Cell ]; then
    awk '
      /^end LeanIn\.Model\.Cell$/ && !inserted {
        print "protected theorem audit_inventory_probe : True := trivial"
        print ""
        inserted = 1
      }
      { print }
    ' "LeanIn/Model/Cell.lean" > "$protected_root/Model/Cell.lean" \
      || setup_error "cannot create the protected-theorem inventory control"
  else
    cp "LeanIn/Model/$module.lean" "$protected_root/Model/$module.lean" \
      || setup_error "cannot copy LeanIn/Model/$module.lean for the inventory control"
  fi
done
grep -qF 'protected theorem audit_inventory_probe' "$protected_root/Model/Cell.lean" \
  || setup_error "the protected-theorem inventory control was not created"

protected_names="$tmp/inventory-protected-names.txt"
: > "$protected_names"
for module in "${modules[@]}"; do
  if ! source_inventory "$module" "$protected_root/Model" >> "$protected_names" \
      2> "$tmp/inventory-protected.err"; then
    cat "$tmp/inventory-protected.err" >&2
    fail "inventory control: the scan could not classify the seeded protected theorem"
  fi
done
sort -u "$protected_names" > "$tmp/inventory-protected.sorted" \
  || setup_error "cannot sort the protected-declaration control names"
unaccounted="$(comm -23 "$tmp/inventory-protected.sorted" "$tmp/manifest.sorted")"
expected_probe='LeanIn.Model.Cell.audit_inventory_probe'
if [ "$unaccounted" != "$expected_probe" ]; then
  fail "inventory control: the seeded protected theorem was not identified as unaccounted" \
    "unaccounted names: ${unaccounted:-<none>}"
fi

# `public` is a valid declaration modifier in the module files, so an unlisted `public theorem` must be
# seen and named as unaccounted rather than rejected or skipped.
public_root="$tmp/inventory-public"
mkdir -p "$public_root/Model" || setup_error "cannot create the public-declaration control directory"
for module in "${modules[@]}"; do
  if [ "$module" = Cell ]; then
    awk '
      /^end LeanIn\.Model\.Cell$/ && !inserted {
        print "public theorem audit_inventory_probe_public : True := trivial"
        print ""
        inserted = 1
      }
      { print }
    ' "LeanIn/Model/Cell.lean" > "$public_root/Model/Cell.lean" \
      || setup_error "cannot create the public-declaration inventory control"
  else
    cp "LeanIn/Model/$module.lean" "$public_root/Model/$module.lean" \
      || setup_error "cannot copy LeanIn/Model/$module.lean for the public control"
  fi
done
grep -qF 'public theorem audit_inventory_probe_public' "$public_root/Model/Cell.lean" \
  || setup_error "the public-declaration inventory control was not created"

public_names="$tmp/inventory-public-names.txt"
: > "$public_names"
for module in "${modules[@]}"; do
  if ! source_inventory "$module" "$public_root/Model" >> "$public_names" \
      2> "$tmp/inventory-public.err"; then
    cat "$tmp/inventory-public.err" >&2
    fail "inventory control: the scan could not classify the seeded public theorem"
  fi
done
sort -u "$public_names" > "$tmp/inventory-public.sorted" \
  || setup_error "cannot sort the public-declaration control names"
public_unaccounted="$(comm -23 "$tmp/inventory-public.sorted" "$tmp/manifest.sorted")"
expected_public='LeanIn.Model.Cell.audit_inventory_probe_public'
if [ "$public_unaccounted" != "$expected_public" ]; then
  fail "inventory control: the seeded public theorem was not identified as unaccounted" \
    "unaccounted names: ${public_unaccounted:-<none>}"
fi

# A valid string literal containing `/-` must not open a block comment: the inventoried theorem that
# follows it must still be found, with the full Cell inventory and no error.
string_root="$tmp/inventory-string"
mkdir -p "$string_root/Model" || setup_error "cannot create the string-comment control directory"
awk '
  /^theorem init_inv[[:space:]]/ && !inserted {
    print "def audit_string_probe : String := \"/-\""
    inserted = 1
  }
  { print }
' "LeanIn/Model/Cell.lean" > "$string_root/Model/Cell.lean" \
  || setup_error "cannot create the string-comment inventory control"
grep -qF 'def audit_string_probe : String := "/-"' "$string_root/Model/Cell.lean" \
  || setup_error "the string-comment inventory control was not created"

if ! source_inventory Cell "$string_root/Model" > "$tmp/inventory-string.names" \
    2> "$tmp/inventory-string.err"; then
  cat "$tmp/inventory-string.err" >&2
  fail "inventory control: a valid string containing /- was read as a block comment"
fi
if ! grep -qxF 'LeanIn.Model.Cell.init_inv' "$tmp/inventory-string.names"; then
  fail "inventory control: the theorem after a valid string containing /- was not inventoried"
fi
string_count="$(wc -l < "$tmp/inventory-string.names")"
if [ "$string_count" != "${source_counts[1]}" ]; then
  fail "inventory control: the string copy lost declarations ($string_count of ${source_counts[1]})"
fi

# An actual unterminated block comment must fail at end of file, never pass with declarations hidden.
comment_root="$tmp/inventory-comment"
mkdir -p "$comment_root/Model" || setup_error "cannot create the unterminated-comment control directory"
{
  cat "LeanIn/Model/Cell.lean"
  printf '\n/-\n'
} > "$comment_root/Model/Cell.lean" \
  || setup_error "cannot create the unterminated-comment inventory control"
if source_inventory Cell "$comment_root/Model" > "$tmp/inventory-comment.names" \
    2> "$tmp/inventory-comment.err"; then
  fail "inventory control: an unterminated block comment was not reported"
fi
if ! grep -qF 'unterminated block comment at end of file' "$tmp/inventory-comment.err"; then
  cat "$tmp/inventory-comment.err" >&2
  fail "inventory control: the unterminated-comment diagnostic was not reported"
fi

# The fail-closed control: a declaration-shaped line with an unknown modifier must be reported, not
# skipped. The scan exits nonzero and its diagnostic quotes the line that could not be classified.
unparsed_root="$tmp/inventory-unparsed"
mkdir -p "$unparsed_root/Model" || setup_error "cannot create the fail-closed control directory"
awk '
  /^end LeanIn\.Model\.Cell$/ && !inserted {
    print "unknownmodifier theorem audit_inventory_probe_unparsed : True := trivial"
    print ""
    inserted = 1
  }
  { print }
' "LeanIn/Model/Cell.lean" > "$unparsed_root/Model/Cell.lean" \
  || setup_error "cannot create the fail-closed inventory control"
grep -qF 'audit_inventory_probe_unparsed' "$unparsed_root/Model/Cell.lean" \
  || setup_error "the fail-closed inventory control was not created"

if source_inventory Cell "$unparsed_root/Model" > "$tmp/inventory-unparsed.names" \
    2> "$tmp/inventory-unparsed.err"; then
  fail "inventory control: an unclassifiable declaration-like line was silently skipped"
fi
if ! grep -qF 'audit_inventory_probe_unparsed' "$tmp/inventory-unparsed.err"; then
  cat "$tmp/inventory-unparsed.err" >&2
  fail "inventory control: the fail-closed diagnostic did not name the unparsed declaration"
fi

printf 'axiom-audit: %s source theorems checked (Cancel %s, Cell %s, OwnerLifetime %s, Ordering %s); %s\n' \
  "$manifest_count" "${source_counts[0]}" "${source_counts[1]}" "${source_counts[2]}" "${source_counts[3]}" \
  "all within {propext, Classical.choice, Quot.sound}"
printf 'axiom-audit: negative control rejected seeded_bad on seeded_bad_axiom as required\n'
printf 'axiom-audit: inventory control rejected unaccounted protected theorem %s\n' "$expected_probe"
printf 'axiom-audit: inventory control rejected unaccounted public theorem %s\n' "$expected_public"
printf 'axiom-audit: inventory control kept the theorem after a valid string containing /-\n'
printf 'axiom-audit: inventory control rejected an unterminated block comment\n'
printf 'axiom-audit: inventory control rejected an unclassifiable declaration form\n'

#!/usr/bin/env bash
#
# Effect-naming acceptance fixture. See tests/effect-naming-contract.md.
#
# Two scenarios:
#   EN1  the awaitability table in docs/interface.md is complete, unique, and truthfully labeled;
#        a mutated table with three flipped labels must fail the checker naming all three rows.
#   EN2  the classifier's recognized-name groups and the table's machine-direct rows agree in both
#        directions; a positive HarnessClock-driven machine awaits sleepRaw and RawCell.await green,
#        and awaiting the post-rename WithCompletion verb fails compilation with the classifier's
#        "async: unsupported effect in await" diagnostic.
#
# Usage, from the repository root:
#   nix develop -c bash tests/effect-naming-contract.sh EN1
#   nix develop -c bash tests/effect-naming-contract.sh EN2
#
# Exit 2 is a setup failure — the library did not build, the loader or probe did not build, a probe
# record was malformed, the parser self-test failed, an affirmative control failed, or a recorded
# absence (the awaitability table section or the not-yet-renamed declaration at base) was observed.
# Exit 1 is the selected scenario's own Then failing. Exit 0 is every assertion of the selected
# scenario holding.
#
# The table location defaults to docs/interface.md and may be overridden with EFFECT_TABLE. No probe
# reaches a network service, a live clock, or a language model: the positive machine runs under a
# fresh HarnessClock and HarnessState, and the negative probes are compile-time checks.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'effect-naming: setup failure — cannot enter repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'effect-naming: setup failure — cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly build_watchdog="${LEANIN_EFFECT_NAMING_BUILD_WATCHDOG:-1800}"
readonly run_watchdog="${LEANIN_EFFECT_NAMING_WATCHDOG:-300}"

case "$scenario" in
  EN1 | EN2) ;;
  *)
    printf 'effect-naming: setup failure — usage: bash tests/effect-naming-contract.sh EN1|EN2\n' >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'effect-naming: setup failure — %s\n' "$1" >&2
  shift
  for line in "$@"; do printf '  %s\n' "$line" >&2; done
  exit 2
}

emit() { sed 's/^/  /' "$1" >&2; }
note() { printf 'effect-naming: %s\n' "$*"; }

fail_exit() {
  local tag="$1"
  shift
  for line in "$@"; do
    printf 'effect-naming: %s FAIL — %s\n' "$tag" "$line" >&2
  done
  exit 1
}

if [ ! -f lakefile.lean ]; then
  setup_error "lakefile.lean is absent"
fi
mkdir -p "$repo_root/.lake" || setup_error "cannot create .lake"
tmp="$(mktemp -d "$repo_root/.lake/effect-naming-contract.XXXXXX")" ||
  setup_error "cannot create a scratch directory under .lake"
trap 'rm -rf "$tmp"' EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates a
# probe, and the library reaches native externs. Load the package's static library plus the shim
# archives for the compile/run steps.
prepare_build() {
  local build_log="$tmp/build.log"
  local leanin_lib="$repo_root/.lake/build/lib/libleanin_LeanIn.a"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local pinned_lib="$repo_root/.lake/build/lib/libpinned_cell.a"
  local lane_handoff_lib="$repo_root/.lake/build/lib/liblane_handoff_common.a"
  local spsc_handoff_lib="$repo_root/.lake/build/lib/liblane_handoff_spsc.a"
  local sync_core_lib="$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
  local file_core_lib="$repo_root/leanin-core/.lake/build/lib/libfile_core.a"
  local core_export_lib="$repo_root/leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export"
  local mpsc_handoff_lib="$repo_root/.lake/build/lib/liblane_handoff_mpsc.a"
  local stream_job_lib="$repo_root/.lake/build/lib/libstream_job.a"
  a4_loader_so="$tmp/lp.so"
  if ! timeout "$build_watchdog" lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_spsc sync_core file_core lane_handoff_mpsc stream_job @leanin-core/LeanInCore:static.export >"$build_log" 2>&1; then
    setup_error "LeanIn:static, netuv, pinned_cell, lane_handoff_common, lane_handoff_spsc, sync_core, file_core or lane_handoff_mpsc did not build" "$(tail -n 20 "$build_log")"
  fi
  [ -f "$leanin_lib" ] ||
    setup_error "missing library archive: $leanin_lib" "run: lake build LeanIn:static"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: lake build netuv"
  [ -f "$pinned_lib" ] ||
    setup_error "missing pinned-cell shim archive: $pinned_lib" "run: lake build pinned_cell"
  [ -f "$lane_handoff_lib" ] ||
    setup_error "missing lane-handoff shim archive: $lane_handoff_lib" "run: lake build lane_handoff_common"
  [ -f "$spsc_handoff_lib" ] ||
    setup_error "missing SPSC handoff shim archive: $spsc_handoff_lib" "run: lake build lane_handoff_spsc"
  [ -f "$sync_core_lib" ] ||
    setup_error "missing native sync core archive: $sync_core_lib" "run: lake build sync_core"
  [ -f "$file_core_lib" ] ||
    setup_error "missing native file core archive: $file_core_lib" "run: lake build file_core"
  [ -f "$core_export_lib" ] ||
    setup_error "missing core exported Lean archive: $core_export_lib" "run: lake build LeanIn:static"
  [ -f "$mpsc_handoff_lib" ] ||
    setup_error "missing MPSC handoff shim archive: $mpsc_handoff_lib" "run: lake build lane_handoff_mpsc"
  [ -f "$stream_job_lib" ] ||
    setup_error "missing stream-job shim archive: $stream_job_lib" "run: lake build stream_job"
  if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" \
      -Wl,--whole-archive "$leanin_lib" "$core_export_lib" -Wl,--no-whole-archive "$netuv_lib" "$pinned_lib" "$stream_job_lib" "$lane_handoff_lib" "$spsc_handoff_lib" "$sync_core_lib" "$file_core_lib" "$mpsc_handoff_lib" -luv -pthread \
      >"$tmp/loader.log" 2>&1; then
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"
  fi
}

# --- awaitability table detection and parsing ------------------------------------------------------

# count_awaitability_headings <file> — headings matching the awaitability section detector.
count_awaitability_headings() {
  local n
  n="$(grep -Ec '^#{1,6}[[:space:]]+.*[Aa]waitability' "$1" 2>/dev/null || true)"
  printf '%s' "${n:-0}"
}

# count_task_layer_heading <file> — the affirmative control for the same detector on the base file.
count_task_layer_heading() {
  local n
  n="$(grep -Ec '^## 4\. Task layer[[:space:]]*$' "$1" 2>/dev/null || true)"
  printf '%s' "${n:-0}"
}

# extract_table_rows <file> — rows of the awaitability table as line<TAB>name<TAB>class<TAB>raw.
# The section starts at the first heading whose title contains "awaitability" (any case), and ends
# at the next heading of the same or higher level. Only pipe-table rows whose first cell, after
# whitespace and backtick stripping, is a fully qualified `LeanIn.` name are table rows; marker
# tables and ordinary prose tables are ignored. A missing class is emitted as `<missing-class>`.
extract_table_rows() {
  awk '
    function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
    function stripbt(s) { gsub(/`/, "", s); return s }
    function levelof(s,   n) {
      n = 0
      if (substr(s, 1, 1) == "#") {
        while (substr(s, n + 1, 1) == "#") n++
      }
      return n
    }
    BEGIN { in_sec = 0; sec_level = 0 }
    {
      line = $0
      if (line ~ /^#{1,6}[[:space:]]+/) {
        lvl = levelof(line)
        title = line
        sub(/^#+[[:space:]]+/, "", title)
        if (!in_sec) {
          if (tolower(title) ~ /awaitability/) {
            in_sec = 1
            sec_level = lvl
            next
          }
        } else {
          if (lvl < sec_level) exit
          if (lvl == sec_level && tolower(title) !~ /awaitability/) exit
        }
      }
      if (!in_sec) next
      t = trim(line)
      if (t !~ /^\|.*\|$/) next
      n = split(t, cells, "|")
      if (n < 3) next
      name = stripbt(trim(cells[2]))
      if (name !~ /^LeanIn\./) next
      cls = stripbt(trim(cells[3]))
      if (cls == "") cls = "<missing-class>"
      printf "%d\t%s\t%s\t%s\n", FNR, name, cls, line
    }
  ' "$1"
}

# parser_self_test — checks the extractor on a synthetic document: a marker table row and a row
# after the section end are ignored, and the two effect rows in the section are read with class.
parser_self_test() {
  local file="$tmp/parser-self.md" rows count
  cat >"$file" <<'MD'
# Fixture

## 4. Task layer

### Naming and awaitability

| Marker | Meaning |
| --- | --- |
| `_Raw` | machine-direct |

| Name | Class | Route |
| --- | --- | --- |
| `LeanIn.Runtime.Io.recv` | machine-op | await via awaitOp |
| `LeanIn.Runtime.Io.sleepRaw` | machine-direct | classifier leaf |

#### Notes

Some prose.

### Awaitability table

| Name | Class | Route |
| --- | --- | --- |
| `LeanIn.Runtime.Io.closeRaw` | machine-direct | in-step |

## 5. Deliberately absent

| `LeanIn.Runtime.Outside` | io | outside the section |
MD
  rows="$(extract_table_rows "$file")"
  count="$(printf '%s\n' "$rows" | grep -c '^[0-9]' || true)"
  if [ "${count:-0}" -ne 3 ]; then
    setup_error "awaitability table parser self-test read $count rows, expected 3" \
      "$(printf '%s\n' "$rows")"
  fi
  if ! printf '%s\n' "$rows" | awk -F'\t' '
      $2 == "LeanIn.Runtime.Io.recv" && $3 == "machine-op" { a = 1 }
      $2 == "LeanIn.Runtime.Io.sleepRaw" && $3 == "machine-direct" { b = 1 }
      $2 == "LeanIn.Runtime.Io.closeRaw" && $3 == "machine-direct" { c = 1 }
      END { exit !(a && b && c) }
    '; then
    setup_error "awaitability table parser self-test did not read the expected names and classes" \
      "$(printf '%s\n' "$rows")"
  fi
  if [ "$(count_awaitability_headings "$file")" -lt 1 ]; then
    setup_error "awaitability heading detector self-test failed"
  fi
}

# --- EN1: the table is complete, unique, and truthfully labeled ------------------------------------

write_enum_probe() {
  cat >"$tmp/enumerate.lean" <<'LEAN'
import Lean
import LeanIn
import LeanIn.Net.Udp
import LeanIn.Net.Process
import LeanIn.Net.Unix
import LeanIn.Net.BufWriter
open Lean Elab Command

private def kindStr : ConstantInfo → String
  | .defnInfo _ => "def"
  | .thmInfo _ => "thm"
  | .axiomInfo _ => "axiom"
  | .inductInfo _ => "induct"
  | .ctorInfo _ => "ctor"
  | .recInfo _ => "rec"
  | .opaqueInfo _ => "opaque"
  | .quotInfo _ => "quot"

private partial def resultExpr (e : Expr) : Expr :=
  match e with
  | .forallE _ _ b _ => resultExpr b
  | e => e

private def headName (e : Expr) : String :=
  match resultExpr e with
  | .sort _ => "Sort"
  | e => match e.getAppFn with
    | .const n _ => n.toString
    | _ => "other"

elab "#effect_surface" : command => do
  let env ← getEnv
  let prefixes := ["LeanIn.Runtime", "LeanIn.Task", "LeanIn.Async", "LeanIn.Net"]
  for p in prefixes do
    let mut n := 0
    for (name, ci) in env.constants.toList do
      let s := name.toString
      if !Lean.isPrivateName name && (s == p || s.startsWith (p ++ ".")) then
        n := n + 1
        let head := headName ci.type
        let proj := if env.isProjectionFn name then "proj" else "plain"
        let inst := if Lean.Meta.isInstanceCore env name then "inst" else "plain"
        let ext := if (Lean.getExternAttrData? env name).isSome then "extern" else "plain"
        let line := s!"SURFACE|{p}|{kindStr ci}|{s}|{head}|{proj}|{inst}|{ext}"
        logInfo (MessageData.ofFormat (Format.text line))
    if n == 0 then
      throwError s!"effect surface probe: prefix `{p}` yielded zero constants"
    let line := s!"SURFACE_COUNT|{p}|{n}"
    logInfo (MessageData.ofFormat (Format.text line))

#effect_surface
LEAN
}

# build_surface — runs the environment probe and writes the filtered candidate surface as
# name<TAB>result-head rows to $tmp/surface.tsv.
build_surface() {
  write_enum_probe
  if ! timeout "$run_watchdog" lake env lean --load-dynlib="$a4_loader_so" "$tmp/enumerate.lean" \
      >"$tmp/surface.out" 2>"$tmp/surface.err"; then
    setup_error "the environment enumeration probe did not compile" "$(tail -n 20 "$tmp/surface.err")"
  fi
  grep -E '^SURFACE(\||_COUNT\|)' "$tmp/surface.out" >"$tmp/surface.recs" || true
  for prefix in LeanIn.Runtime LeanIn.Task LeanIn.Async LeanIn.Net; do
    local n
    n="$(awk -F'|' -v p="$prefix" '$1=="SURFACE_COUNT" && $2==p { print $3; exit }' "$tmp/surface.recs")"
    if [ -z "$n" ]; then
      setup_error "the environment enumeration probe emitted no count for prefix $prefix" \
        "$(tail -n 20 "$tmp/surface.err")"
    fi
    if [ "$n" -eq 0 ]; then
      setup_error "the environment enumeration probe reported zero constants under $prefix"
    fi
  done
  awk -F'|' '
    $1 == "SURFACE" {
      kind = $3; name = $4; head = $5; proj = $6; inst = $7; ext = $8
      if (kind != "def" && kind != "opaque") next
      if (proj == "proj" || inst == "inst" || ext == "extern") next
      if (head == "Sort" || head == "other") next
      if (head == "LeanIn.Net.Udp.Async") head = "LeanIn.Task.EAsync"
      heads["IO"] = 1; heads["BaseIO"] = 1
      heads["LeanIn.Task.Async"] = 1; heads["LeanIn.Task.EAsync"] = 1
      heads["LeanIn.Runtime.Pinned"] = 1; heads["LeanIn.Runtime.Shared"] = 1
      heads["LeanIn.Runtime.VMOf"] = 1
      if (!(head in heads)) next
      if (name ~ /(^|\.)(noConfusionType|noConfusion|brecOn|casesOn|recOn|rec|below|induct|ctorElimType|ctorElim|ctorIdx|elim|inj|injEq|sizeOf_spec|mk|_default|_flat_ctor|_unsafe_rec)(\.|$)/) next
      if (name ~ /\._sizeOf_/) next
      if (name ~ /(^|\.)inst[A-Z]|\.inst[A-Z]|\.default$/) next
      if (name ~ /\.(match|proof|eq)_[0-9]+/) next
      print name "\t" head
    }
  ' "$tmp/surface.recs" | sort >"$tmp/surface.tsv"
  if [ ! -s "$tmp/surface.tsv" ]; then
    setup_error "the filtered effect surface is empty"
  fi
}

# head_label_error <name> <head> <class> — prints the (e) failure or nothing.
head_label_error() {
  local name="$1" head="$2" cls="$3"
  case "$cls" in
    machine-direct | cps-only)
      return 0
      ;;
  esac
  case "$head" in
    LeanIn.Task.Async | LeanIn.Task.EAsync)
      case "$cls" in
        machine-op | task-op) ;;
        *) printf 'row %s: (e) type-head %s requires class machine-op or task-op (got %s)' \
             "$name" "$head" "$cls"; return 1 ;;
      esac
      ;;
    LeanIn.Runtime.Pinned)
      [ "$cls" = "pinned" ] || {
        printf 'row %s: (e) type-head %s requires class pinned (got %s)' "$name" "$head" "$cls"
        return 1
      }
      ;;
    LeanIn.Runtime.Shared)
      [ "$cls" = "shared" ] || {
        printf 'row %s: (e) type-head %s requires class shared (got %s)' "$name" "$head" "$cls"
        return 1
      }
      ;;
    LeanIn.Runtime.VMOf)
      [ "$cls" = "vmof" ] || {
        printf 'row %s: (e) type-head %s requires class vmof (got %s)' "$name" "$head" "$cls"
        return 1
      }
      ;;
  esac
  case "$cls" in
    io)
      case "$head" in
        IO | BaseIO) ;;
        *) printf 'row %s: (e) class io requires an IO or BaseIO head (got %s)' "$name" "$head"
           return 1 ;;
      esac
      ;;
    pinned)
      [ "$head" = "LeanIn.Runtime.Pinned" ] || {
        printf 'row %s: (e) class pinned requires head LeanIn.Runtime.Pinned (got %s)' "$name" "$head"
        return 1
      }
      ;;
    shared)
      [ "$head" = "LeanIn.Runtime.Shared" ] || {
        printf 'row %s: (e) class shared requires head LeanIn.Runtime.Shared (got %s)' "$name" "$head"
        return 1
      }
      ;;
    vmof)
      [ "$head" = "LeanIn.Runtime.VMOf" ] || {
        printf 'row %s: (e) class vmof requires head LeanIn.Runtime.VMOf (got %s)' "$name" "$head"
        return 1
      }
      ;;
    machine-op)
      case "$head" in
        LeanIn.Task.Async | LeanIn.Task.EAsync) ;;
        *) printf 'row %s: (e) class machine-op requires a Task.Async/Task.EAsync head (got %s)' \
             "$name" "$head"; return 1 ;;
      esac
      ;;
    task-op)
      case "$head" in
        LeanIn.Task.Async | LeanIn.Task.EAsync | IO | BaseIO) ;;
        *) printf 'row %s: (e) class task-op requires a Task.Async/Task.EAsync or IO/BaseIO head (got %s)' \
             "$name" "$head"; return 1 ;;
      esac
      ;;
    driver | plumbing) ;;
    *) return 1 ;;
  esac
  return 0
}

# check_en1_table <table_file> — writes one failure per line to $tmp/en1.failures and returns 1
# when any (a)-(e) check fails.
check_en1_table() {
  local table="$1"
  : >"$tmp/en1.failures"
  extract_table_rows "$table" >"$tmp/rows.tsv"
  if [ ! -s "$tmp/rows.tsv" ]; then
    printf '%s\n' "(a) awaitability section is present but contains no LeanIn.* table rows" >>"$tmp/en1.failures"
    return 1
  fi

  local -A seen=() head_of=()
  local line_no name cls raw
  while IFS=$'\t' read -r line_no name cls raw; do
    [ -n "$name" ] || continue
    head_of["$name"]="$(awk -F'\t' -v n="$name" '$1 == n { print $2; exit }' "$tmp/surface.tsv")"
    if [ -n "${seen[$name]:-}" ]; then
      printf '%s\n' "(a) row $name appears more than once" >>"$tmp/en1.failures"
    else
      seen["$name"]=1
    fi
    case "$cls" in
      machine-op | machine-direct | cps-only | io | pinned | shared | vmof | task-op | driver | plumbing) ;;
      *)
        printf '%s\n' "(c) row $name has class '$cls' outside the closed vocabulary" >>"$tmp/en1.failures"
        ;;
    esac
    case "$name" in
      *Raw)
        [ "$cls" = "machine-direct" ] || {
          printf '%s\n' "(d) name-rule: row $name ends in Raw and must be machine-direct (got $cls)" >>"$tmp/en1.failures"
        }
        ;;
    esac
    case "$name" in
      *WithCompletion)
        [ "$cls" = "cps-only" ] || {
          printf '%s\n' "(d) name-rule: row $name ends in WithCompletion and must be cps-only (got $cls)" >>"$tmp/en1.failures"
        }
        ;;
    esac
    if [ "$name" = "LeanIn.Runtime.timeoutRaw" ]; then
      continue
    fi
    if [ -z "${head_of[$name]}" ]; then
      printf '%s\n' "(a) row $name is not an enumerated public effect verb" >>"$tmp/en1.failures"
      continue
    fi
    local err
    if ! err="$(head_label_error "$name" "${head_of[$name]}" "$cls")"; then
      printf '%s\n' "$err" >>"$tmp/en1.failures"
    fi
  done <"$tmp/rows.tsv"

  # Completeness: every enumerated surface name has exactly one row.
  while IFS= read -r name; do
    if [ -z "${seen[$name]:-}" ]; then
      printf '%s\n' "(a) missing awaitability table row for $name" >>"$tmp/en1.failures"
    fi
  done < <(cut -f1 "$tmp/surface.tsv")

  # (b) every non-syntax table row resolves to a real declaration via a generated #check probe.
  {
    printf 'import LeanIn\n'
    printf 'import LeanIn.Net.Udp\n'
    printf 'import LeanIn.Net.Process\n'
    printf 'import LeanIn.Net.Unix\n'
    printf 'import LeanIn.Net.BufWriter\n'
    awk -F'\t' '$2 != "LeanIn.Runtime.timeoutRaw" { print "#check @" $2 }' "$tmp/rows.tsv" | awk '!seen[$0]++'
  } >"$tmp/resolve.lean"
  if ! timeout "$run_watchdog" lake env lean --load-dynlib="$a4_loader_so" "$tmp/resolve.lean" \
      >"$tmp/resolve.out" 2>"$tmp/resolve.err"; then
    local line errtext missing_line=0
    while IFS= read -r line; do
      if [[ "$line" =~ resolve\.lean:([0-9]+):[0-9]+:\ error ]]; then
        local lno="${BASH_REMATCH[1]}"
        local decl
        decl="$(sed -n "${lno}p" "$tmp/resolve.lean" | sed -E 's/^#check @//')"
        printf '%s\n' "(b) row $decl failed to resolve: $line" >>"$tmp/en1.failures"
        missing_line=1
      fi
    done <"$tmp/resolve.err"
    if [ "$missing_line" -eq 0 ]; then
      setup_error "the generated #check probe failed without a row diagnostic" \
        "$(tail -n 20 "$tmp/resolve.err")"
    fi
  fi

  [ ! -s "$tmp/en1.failures" ]
}

# mutate_table_label <src> <dest> <row-name> <new-class> — copies src to dest changing only the
# class cell of the fully qualified row; fails when the row is absent.
mutate_table_label() {
  local src="$1" dest="$2" target="$3" newlabel="$4" rc
  awk -v target="$target" -v new="$newlabel" '
    function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
    function clean(s) { s = trim(s); gsub(/`/, "", s); return s }
    function putcell(cell, val,   lead, trail) {
      lead = ""; trail = ""
      if (match(cell, /^[[:space:]]*/)) lead = substr(cell, RSTART, RLENGTH)
      if (match(cell, /[[:space:]]*$/)) trail = substr(cell, RSTART, RLENGTH)
      return lead val trail
    }
    {
      line = $0
      if (line ~ /^[[:space:]]*\|.*\|[[:space:]]*$/) {
        n = split(line, a, "|")
        if (n >= 4) {
          name = clean(a[2])
          if (name == target) {
            a[3] = putcell(a[3], new)
            changed = 1
          }
          out = a[1]
          for (i = 2; i <= n; i++) out = out "|" a[i]
          print out
          next
        }
      }
      print line
    }
    END { if (!changed) exit 3 }
  ' "$src" >"$dest"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "EN1 mutation control could not stage the row $target" "awk exit $rc"
  fi
}

run_en1() {
  local table="${EFFECT_TABLE:-docs/interface.md}"
  [ -f "$table" ] || setup_error "table file is absent: $table"

  prepare_build
  parser_self_test
  build_surface

  local matches control
  matches="$(count_awaitability_headings "$table")"
  control="$(count_task_layer_heading "$table")"
  if [ "$matches" -eq 0 ]; then
    if [ "$control" -ne 1 ]; then
      setup_error "EN1 absence observation: affirmative control heading '## 4. Task layer' matched $control times in $table, expected 1"
    fi
    printf 'effect-naming: EN1 new surface — awaitability table section absent from %s (heading matches=0; affirmative control "## 4. Task layer" matches=1)\n' "$table"
    exit 2
  fi

  if ! check_en1_table "$table"; then
    local line
    while IFS= read -r line; do
      printf 'effect-naming: EN1 FAIL — %s\n' "$line" >&2
    done <"$tmp/en1.failures"
    exit 1
  fi

  # The unmutated table passed. Three flipped labels must fail with all three rows named.
  mutate_table_label "$table" "$tmp/mutated-1.md" "LeanIn.Runtime.Io.recv" "io"
  mutate_table_label "$tmp/mutated-1.md" "$tmp/mutated-2.md" \
    "LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion" "machine-direct"
  mutate_table_label "$tmp/mutated-2.md" "$tmp/mutated-3.md" \
    "LeanIn.Runtime.PinnedConn.awaitLeaf" "machine-op"

  local mut_out mut_rc
  mut_out="$(EFFECT_TABLE="$tmp/mutated-3.md" timeout "$run_watchdog" bash "${BASH_SOURCE[0]}" EN1 2>&1)"
  mut_rc=$?
  if [ "$mut_rc" -ne 1 ]; then
    setup_error "EN1 mutated-table control exited $mut_rc, expected 1" \
      "$(printf '%s\n' "$mut_out" | tail -n 30)"
  fi
  local row
  for row in \
    "LeanIn.Runtime.Io.recv" \
    "LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion" \
    "LeanIn.Runtime.PinnedConn.awaitLeaf"; do
    if ! printf '%s\n' "$mut_out" | grep -qF "$row"; then
      setup_error "EN1 mutated-table control did not name row $row" \
        "$(printf '%s\n' "$mut_out" | tail -n 30)"
    fi
  done

  printf 'effect-naming: EN1 ok\n'
  exit 0
}

# --- EN2: the classifier agrees with the table, in both directions --------------------------------

extract_classifier_group() {
  local prefix="$1"
  grep -E "^[[:space:]]*\|[[:space:]]*\`\\(LeanIn\\.${prefix}\\." LeanIn/Async.lean |
    sed -E "s/.*\`\\((LeanIn\\.${prefix}\\.[A-Za-z0-9_.?!]+).*/\\1/" |
    sort -u
}

write_pinned_groups() {
  cat >"$tmp/expected-runtime.txt" <<'EOF'
LeanIn.Runtime.Io.acceptRaw
LeanIn.Runtime.Io.closeRaw
LeanIn.Runtime.Io.recvRaw
LeanIn.Runtime.Io.recvStallRaw
LeanIn.Runtime.Io.recvTimeoutRaw
LeanIn.Runtime.Io.sendAllRaw
LeanIn.Runtime.Io.sendRaw
LeanIn.Runtime.Io.sleepRaw
LeanIn.Runtime.RawCell.await
LeanIn.Runtime.RawCell.new
LeanIn.Runtime.RawCell.resolve
LeanIn.Runtime.VM.runAsync
LeanIn.Runtime.selectRaw
LeanIn.Runtime.timeoutRaw
LeanIn.Runtime.timerRaw
EOF
  cat >"$tmp/expected-async.txt" <<'EOF'
LeanIn.Async.Machine.awaitOp
LeanIn.Async.Op.close
LeanIn.Async.Op.read
LeanIn.Async.Op.send
LeanIn.Async.Op.sendAll
LeanIn.Async.awaitOp
EOF
}

run_en2() {
  local table="${EFFECT_TABLE:-docs/interface.md}"
  [ -f "$table" ] || setup_error "table file is absent: $table"

  prepare_build
  write_pinned_groups
  extract_classifier_group Runtime >"$tmp/runtime.txt"
  extract_classifier_group Async >"$tmp/async.txt"

  local classifier_ok=1 diff_out
  if ! diff_out="$(diff -u "$tmp/expected-runtime.txt" "$tmp/runtime.txt")"; then
    printf 'effect-naming: EN2 FAIL — classifier Runtime group differs from the pinned fifteen names\n%s\n' "$diff_out" >&2
    classifier_ok=0
  fi
  if ! diff_out="$(diff -u "$tmp/expected-async.txt" "$tmp/async.txt")"; then
    printf 'effect-naming: EN2 FAIL — classifier Async group differs from the pinned six adapter names\n%s\n' "$diff_out" >&2
    classifier_ok=0
  fi
  [ "$classifier_ok" -eq 1 ] || exit 1

  # Positive probe: a HarnessClock-driven machine awaits sleepRaw and RawCell.await and runs green.
  cat >"$tmp/positive.lean" <<'LEAN'
import LeanIn
import LeanIn.Async

open LeanIn

async def en2Child (u : Unit) (v : Nat) : Nat := do
  return v

async def en2Probe (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : Except IO.Error Nat := do
  let cell := await (en2Child.spawn push () 41)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return r

def main : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let push := Runtime.sharedPush e
  let out ← Runtime.runVirtual hc e (en2Probe () push clock)
  match out with
  | .ok (.ok 41) => IO.println "effectnaming|scenario=EN2|positive=ok:41"; return 0
  | _ => IO.println "effectnaming|scenario=EN2|positive=unexpected"; return 1
LEAN
  local pos_rc=0
  timeout "$run_watchdog" lake env lean --load-dynlib="$a4_loader_so" --run "$tmp/positive.lean" \
    >"$tmp/positive.out" 2>&1 || pos_rc=$?
  if [ "$pos_rc" -ne 0 ]; then
    fail_exit EN2 "positive sleepRaw and RawCell.await probe did not compile and run green (exit $pos_rc)" \
      "$(tail -n 20 "$tmp/positive.out")"
  fi
  local pos_row pos_value
  pos_row="$(grep -E '^effectnaming\|scenario=EN2\|' "$tmp/positive.out" | head -n 1 || true)"
  if [ -z "$pos_row" ]; then
    setup_error "EN2 positive probe emitted no named record" "$(tail -n 20 "$tmp/positive.out")"
  fi
  pos_value="$(printf '%s\n' "$pos_row" | tr '|' '\n' | sed -n 's/^positive=//p' | head -n 1)"
  if [ "$pos_value" != "ok:41" ]; then
    fail_exit EN2 "positive sleepRaw and RawCell.await probe reported positive='$pos_value', expected 'ok:41'"
  fi

  # Name-existence detector for the post-rename verb, with an existing-name affirmative control.
  cat >"$tmp/existence-control.lean" <<'LEAN'
import LeanIn
#check @LeanIn.Runtime.Io.sleepRaw
LEAN
  local ctl_rc=0
  timeout "$run_watchdog" lake env lean --load-dynlib="$a4_loader_so" \
    "$tmp/existence-control.lean" >"$tmp/existence-control.out" 2>&1 || ctl_rc=$?
  if [ "$ctl_rc" -ne 0 ]; then
    setup_error "EN2 name-existence detector affirmative control (Io.sleepRaw) did not resolve" \
      "$(tail -n 20 "$tmp/existence-control.out")"
  fi
  cat >"$tmp/existence.lean" <<'LEAN'
import LeanIn
#check @LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion
LEAN
  local name_rc=0
  timeout "$run_watchdog" lake env lean --load-dynlib="$a4_loader_so" \
    "$tmp/existence.lean" >"$tmp/existence.out" 2>&1 || name_rc=$?
  local name_present=no name_absent_detail=""
  if [ "$name_rc" -eq 0 ]; then
    name_present=yes
  elif grep -qE 'Unknown (identifier|constant) `LeanIn\.Runtime\.Io\.recvTimeoutAfterSubmitWithCompletion`' \
      "$tmp/existence.out"; then
    name_present=no
    name_absent_detail="$(grep -oE 'Unknown (identifier|constant) `LeanIn\.Runtime\.Io\.recvTimeoutAfterSubmitWithCompletion`' "$tmp/existence.out" | head -n 1 || true)"
  else
    setup_error "EN2 post-rename existence probe failed for a reason other than absence" \
      "$(tail -n 20 "$tmp/existence.out")"
  fi

  # Negative probe: awaiting the WithCompletion verb must fail with the classifier diagnostic.
  cat >"$tmp/negative.lean" <<'LEAN'
import LeanIn
import LeanIn.Async

open LeanIn

async def en2Negative (u : Unit) (c : LeanIn.Runtime.Conn)
    (schedule : Std.Time.Millisecond.Offset → LeanIn.Task.Cancel → IO Unit → IO Unit) :
    Unit := do
  let resume : Option (Except IO.Error (Option ByteArray)) → IO Unit := fun _ => pure ()
  await (LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion c schedule 1000 1024 resume)
  return ()
LEAN
  local neg_rc=0
  timeout "$run_watchdog" lake env lean --load-dynlib="$a4_loader_so" \
    "$tmp/negative.lean" >"$tmp/negative.out" 2>&1 || neg_rc=$?
  local neg_unsupported=no neg_compiled=no
  if [ "$neg_rc" -eq 0 ]; then
    neg_compiled=yes
  elif grep -qF 'async: unsupported effect in await' "$tmp/negative.out"; then
    neg_unsupported=yes
  fi

  local matches control
  matches="$(count_awaitability_headings "$table")"
  control="$(count_task_layer_heading "$table")"

  if [ "$matches" -eq 0 ]; then
    if [ "$control" -ne 1 ]; then
      setup_error "EN2 absence observation: affirmative control heading '## 4. Task layer' matched $control times in $table, expected 1"
    fi
    note "EN2 base observation — classifier groups match the pinned sets (Runtime=15, Async=6)"
    note "EN2 base observation — positive sleepRaw/RawCell.await probe ran green (positive=$pos_value)"
    if [ "$name_present" = "no" ]; then
      note "EN2 base observation — post-rename declaration LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion is absent: $name_absent_detail (affirmative control LeanIn.Runtime.Io.sleepRaw resolved)"
    else
      note "EN2 base observation — post-rename declaration LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion resolved"
    fi
    if [ "$neg_unsupported" = "yes" ]; then
      note "EN2 base observation — negative WithCompletion await probe rejected: async: unsupported effect in await"
    elif [ "$neg_compiled" = "yes" ]; then
      note "EN2 base observation — negative WithCompletion await probe compiled"
    else
      note "EN2 base observation — negative WithCompletion await probe failed without the classifier diagnostic"
    fi
    note "EN2 base observation — awaitability table section absent from $table (heading matches=0; affirmative control \"## 4. Task layer\" matches=1)"
    note "EN2 new surface — name-to-class binding and surface-complete pin absent at base"
    exit 2
  fi

  # Table present: the binding must hold in both directions.
  if [ "$name_present" = "no" ]; then
    fail_exit EN2 "post-rename declaration LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion is absent" \
      "$name_absent_detail"
  fi
  if [ "$neg_compiled" = "yes" ]; then
    fail_exit EN2 "awaiting LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion compiled; the classifier recognized the WithCompletion verb"
  fi
  if [ "$neg_unsupported" != "yes" ]; then
    setup_error "EN2 negative probe failed for a reason other than the classifier diagnostic" \
      "$(tail -n 20 "$tmp/negative.out")"
  fi

  extract_table_rows "$table" >"$tmp/rows.tsv"
  if [ ! -s "$tmp/rows.tsv" ]; then
    fail_exit EN2 "(a) awaitability section is present but contains no LeanIn.* table rows"
  fi

  awk -F'\t' '$3 == "machine-direct" && $2 ~ /^LeanIn\.Runtime\./ { print $2 }' "$tmp/rows.tsv" |
    sort -u >"$tmp/table-runtime.txt"
  awk -F'\t' '$3 == "machine-direct" && $2 ~ /^LeanIn\.Async\./ { print $2 }' "$tmp/rows.tsv" |
    sort -u >"$tmp/table-async.txt"
  {
    cat "$tmp/table-runtime.txt"
    printf 'LeanIn.Runtime.timeoutRaw\n'
  } | sort -u >"$tmp/table-runtime-union.txt"

  local failures=()
  if ! diff_out="$(diff -u "$tmp/runtime.txt" "$tmp/table-runtime-union.txt")"; then
    failures+=("(a) classifier Runtime group does not equal the table's machine-direct Runtime rows plus the timeoutRaw syntax-only row"$'\n'"$diff_out")
  fi
  if ! diff_out="$(diff -u "$tmp/async.txt" "$tmp/table-async.txt")"; then
    failures+=("(a) classifier Async group does not equal the table's machine-direct Async rows"$'\n'"$diff_out")
  fi

  local row in_step_ok=1
  for row in \
    "LeanIn.Runtime.RawCell.new" \
    "LeanIn.Runtime.RawCell.resolve" \
    "LeanIn.Runtime.timerRaw" \
    "LeanIn.Runtime.Io.closeRaw"; do
    local raw_lines count
    raw_lines="$(awk -F'\t' -v n="$row" '$2 == n && $3 == "machine-direct" { print $4 }' "$tmp/rows.tsv")"
    if [ -z "$raw_lines" ]; then
      failures+=("(a) table has no machine-direct row for in-step name $row")
      in_step_ok=0
      continue
    fi
    count="$(printf '%s\n' "$raw_lines" | grep -c '^' || true)"
    if [ "$count" -ne 1 ]; then
      failures+=("(a) table has $count machine-direct rows for $row, expected 1")
      in_step_ok=0
      continue
    fi
    if ! printf '%s\n' "$raw_lines" | grep -qi 'in-step'; then
      failures+=("(a) machine-direct row $row lacks the in-step marker")
      in_step_ok=0
    fi
  done

  if [ "${#failures[@]}" -ne 0 ]; then
    for row in "${failures[@]}"; do
      printf 'effect-naming: EN2 FAIL — %s\n' "$row" >&2
    done
    exit 1
  fi

  note "EN2 ok"
  exit 0
}

case "$scenario" in
  EN1) run_en1 ;;
  EN2) run_en2 ;;
esac

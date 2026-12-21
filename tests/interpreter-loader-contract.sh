#!/usr/bin/env bash
#
# LeanIn interpreter loader contract. See tests/interpreter-loader-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/interpreter-loader-contract.sh NL1
#   nix develop -c bash tests/interpreter-loader-contract.sh NL2
#   nix develop -c bash tests/interpreter-loader-contract.sh NL3
#   nix develop -c bash tests/interpreter-loader-contract.sh NL4
#
# NL1 builds `LeanIn:shared` and runs one interpreter probe from the repository tree with a single
# `--load-dynlib` entry, then checks that the library is self-contained and folds every production native
# archive (and no benchmark symbol).
# NL2 copies the LeanIn sources into a temporary dependency package outside the repository, builds
# `@leanin/LeanIn:shared` from a downstream package, and runs the probe through `lake env lean --run` from
# both that package and a separate benchmark package directory, using one loader entry.
# NL3 copies only `libleanin_LeanIn.so` and the `.olean` tree into a temporary closure with no sibling native
# library, runs `lean --load-dynlib=... --run` from an unrelated directory with only the copied closure on
# `LEAN_PATH`, and checks that a missing loader path fails the run loudly with its path in the message.
# NL4 is the pure-text documentation check over README, docs/design/10-using.md, AGENTS.md and this page;
# it runs no build or executable.
#
# Exit status: 0 the selected scenario and its controls hold; 1 the selected scenario's own Then does not
# hold (a self-contained check finds an unresolved symbol or LeanIn native NEEDED entry, the probe does not
# run or print its record, a copied closure fails, a missing path does not fail loudly, or a required
# documentation sentence is absent); 2 a setup error before the assertion (the selected scenario is unknown,
# the shared library or a native archive did not build, a scratch directory or probe could not be created,
# `nm`/`readelf` is unavailable, a build or probe did not finish within the watchdog, or the fixture's own
# detector control does not hold). A watchdog expiry is a setup error, never a red.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'setup error: cannot resolve the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly run_watchdog="${LEANIN_INTERPRETER_LOADER_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_INTERPRETER_LOADER_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  NL1 | NL2 | NL3 | NL4) ;;
  *)
    printf 'setup error: usage: %s NL1|NL2|NL3|NL4\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'interpreter-loader-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'interpreter-loader-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() { timeout "$build_watchdog" "$@"; }
bounded_run() { timeout "$run_watchdog" "$@"; }

field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
}

expected_record() {
  printf 'loader|atomic=7,9,9,14|pinned=0|slot=2,1|mpsc=ok|channel=empty|done=1'
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

probe="$tmp/InterpreterLoaderProbe.lean"
cat >"$probe" <<'LEAN'
import LeanIn.Runtime.AtomicUInt64
import LeanIn.Runtime.PinnedCell
import LeanIn.Runtime.LaneHandoff.Core
import LeanIn.Runtime.LaneHandoff.Spsc
import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Task.Sync

def main : IO Unit := do
  let a ← LeanIn.Runtime.AtomicUInt64.new 7
  let v0 ← LeanIn.Runtime.AtomicUInt64.loadAcquire a
  LeanIn.Runtime.AtomicUInt64.storeRelease a 9
  let v1 ← LeanIn.Runtime.AtomicUInt64.loadAcquire a
  let old ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed a 5
  let v2 ← LeanIn.Runtime.AtomicUInt64.loadAcquire a
  let cell ← LeanIn.Runtime.PinnedCell.new
  let pinnedDepth ← LeanIn.Runtime.PinnedCell.depth cell
  LeanIn.Runtime.PinnedCell.destroy cell
  let slots ← LeanIn.Runtime.LaneHandoff.SlotTable.new 2
  let slotCap ← LeanIn.Runtime.LaneHandoff.SlotTable.capacity slots
  LeanIn.Runtime.LaneHandoff.SlotTable.close slots
  LeanIn.Runtime.LaneHandoff.SlotTable.destroy slots
  let ring ← LeanIn.Runtime.LaneHandoff.SpscRing.new 2
  let spscAttached ← match ← LeanIn.Runtime.LaneHandoff.SpscRing.attachProducer ring 1 with
    | .attached p =>
      let _ ← LeanIn.Runtime.LaneHandoff.SpscProducer.close p 1
      pure "1"
    | _ => pure "0"
  let mpsc ← LeanIn.Runtime.LaneHandoff.Mpsc.new 2 2
  LeanIn.Runtime.LaneHandoff.Mpsc.destroy mpsc
  let ch ← LeanIn.Task.Sync.Channel.new Unit 2
  let recv ← LeanIn.Task.Sync.Channel.tryRecv ch (fun _ => pure ())
  let channelTag := match recv with
    | .empty => "empty"
    | .closed => "closed"
    | .value _ => "value"
  LeanIn.Task.Sync.Channel.close ch
  IO.println s!"loader|atomic={v0},{v1},{old},{v2}|pinned={pinnedDepth}|slot={slotCap},{spscAttached}|mpsc=ok|channel={channelTag}|done=1"
LEAN

require_tool() {
  command -v "$1" >/dev/null 2>&1 || setup_error "required tool '$1' is not on PATH"
}

require_tool nm
require_tool readelf

# root_extern_names — every non-benchmark extern_lib declared in the root package lakefile.
root_extern_names() {
  sed -n 's/^[[:space:]]*extern_lib[[:space:]]\+\([A-Za-z0-9_]*\).*/\1/p' "$repo_root/lakefile.lean" |
    grep -v 'bench' || true
}

# core_extern_names — every extern_lib declared in the quoted leanin-core package lakefile.
core_extern_names() {
  sed -n 's/^[[:space:]]*extern_lib[[:space:]]\+\([A-Za-z0-9_]*\).*/\1/p' \
    "$repo_root/leanin-core/lakefile.lean" || true
}

# production_extern_specs — one `name|repository-relative-archive-path` line per production extern_lib,
# across the root and core packages. The core package's quoted name is checked before its extern_libs
# are used: the sync_core archive belongs to `leanin-core`, not the root package.
production_extern_specs() {
  local name
  [ -f "$repo_root/leanin-core/lakefile.lean" ] ||
    setup_error "leanin-core/lakefile.lean is absent"
  grep -Eq '^[[:space:]]*package[[:space:]]+«leanin-core»[[:space:]]+where' \
    "$repo_root/leanin-core/lakefile.lean" ||
    setup_error "leanin-core/lakefile.lean does not declare the quoted package «leanin-core»"
  grep -Eq '^[[:space:]]*require[[:space:]]+«leanin-core»' "$repo_root/lakefile.lean" ||
    setup_error "root lakefile.lean does not require the quoted package «leanin-core»"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    printf '%s|%s\n' "$name" ".lake/build/lib/lib$name.a"
  done < <(root_extern_names)
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    printf '%s|%s\n' "$name" "leanin-core/.lake/build/lib/lib$name.a"
  done < <(core_extern_names)
}

# build_loader — build the repository's shared library and production native archives under the build watchdog.
build_loader() {
  local log="$tmp/loader-build.log" specs spec name
  local -a targets=(LeanIn:shared)
  specs="$(production_extern_specs)"
  [ -n "$specs" ] || setup_error "lakefiles declare no production extern_lib target"
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    name="${spec%%|*}"
    targets+=("$name")
  done <<<"$specs"
  if ! bounded_build lake build "${targets[@]}" >"$log" 2>&1; then
    setup_error "LeanIn:shared or a production native archive did not build" "$(tail -n 20 "$log")"
  fi
  [ -f "$repo_root/.lake/build/lib/libleanin_LeanIn.so" ] ||
    setup_error "missing shared library" "$repo_root/.lake/build/lib/libleanin_LeanIn.so"
}

# classify_probe_failure <label> <output> <status>
# A loader symbol/load failure is the scenario's own Then; any other failure before a record is a setup error.
classify_probe_failure() {
  local label="$1" output="$2" status="$3"
  if printf '%s\n' "$output" | grep -Eq 'undefined symbol|symbol lookup error|error loading library'; then
    assertion_failed "$label failed to load the single loader entry" \
      "status=$status" "$(printf '%s\n' "$output" | tail -n 12)"
  fi
  setup_error "$label did not run to its record" "status=$status" "$(printf '%s\n' "$output" | tail -n 20)"
}

# check_record <label> <output>
check_record() {
  local label="$1" output="$2" count rec expected
  expected="$(expected_record)"
  count="$(printf '%s\n' "$output" | grep -c '^loader|' || true)"
  [ "$count" -eq 1 ] ||
    assertion_failed "$label printed $count loader record line(s), expected exactly one" \
      "$(printf '%s\n' "$output" | tail -n 20)"
  rec="$(printf '%s\n' "$output" | grep '^loader|' | head -n 1)"
  [ "$rec" = "$expected" ] ||
    assertion_failed "$label printed a different loader record" \
      "found:    $rec" "expected: $expected"
  [ "$(field "$rec" done)" = "1" ] ||
    assertion_failed "$label record does not end with done=1" "$rec"
}

run_probe_in_repo() {
  local out rc
  out="$(bounded_run lake env lean --load-dynlib="$repo_root/.lake/build/lib/libleanin_LeanIn.so" --run "$probe" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    classify_probe_failure "repository-tree lake env lean --run" "$out" "$rc"
  fi
  check_record "repository-tree lake env lean --run" "$out"
}

check_self_contained() {
  local loader="$repo_root/.lake/build/lib/libleanin_LeanIn.so"
  local undefined needed shared_syms shared_undefined archive name missing specs spec relpath
  undefined="$(nm -D --undefined-only "$loader" | awk '{print $NF}' | grep -E '^(np_|uv_|lp_leanin_x2dcore_)' || true)"
  [ -z "$undefined" ] ||
    assertion_failed "libleanin_LeanIn.so has unresolved native or core Lean symbols" \
      "$(printf '%s\n' "$undefined" | head -n 12)"
  needed="$(readelf -d "$loader" | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p')"
  if printf '%s\n' "$needed" | grep -Eq '^lib(netuv|pinned_cell|lane_handoff_|sync_core|.*LeanInCore)'; then
    assertion_failed "libleanin_LeanIn.so declares a LeanIn native or dependency shared-library NEEDED entry" "$needed"
  fi
  if nm -D --defined-only "$loader" | grep -Eq 'np_pinned_bench_cell_|np_pinned_probe_'; then
    assertion_failed "libleanin_LeanIn.so carries benchmark-only pinned_cell symbols"
  fi
  shared_syms="$tmp/shared-symbols.txt"
  nm -D --defined-only "$loader" | awk '{print $3}' | sort -u >"$shared_syms"
  shared_undefined="$tmp/shared-undefined.txt"
  nm -D --undefined-only "$loader" | awk '{print $NF}' | sort -u >"$shared_undefined"
  specs="$(production_extern_specs)"
  [ -n "$specs" ] || setup_error "lakefiles declare no production extern_lib target"
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    name="${spec%%|*}"
    relpath="${spec#*|}"
    archive="$repo_root/$relpath"
    [ -f "$archive" ] || setup_error "missing production native archive" "$archive"
    nm --defined-only "$archive" | awk '$2 ~ /^[TDBR]$/ {print $3}' | sort -u >"$tmp/archive-$name-symbols.txt"
    missing="$(comm -23 "$tmp/archive-$name-symbols.txt" "$shared_syms")"
    [ -z "$missing" ] ||
      assertion_failed "libleanin_LeanIn.so lacks symbols defined by $relpath" \
        "$(printf '%s\n' "$missing" | head -n 12)"
    missing="$(comm -12 "$tmp/archive-$name-symbols.txt" "$shared_undefined")"
    [ -z "$missing" ] ||
      assertion_failed "libleanin_LeanIn.so leaves $relpath symbols unresolved" \
        "$(printf '%s\n' "$missing" | head -n 12)"
  done <<<"$specs"
  [ -f "$repo_root/leanin-core/.lake/build/lib/libsync_core.a" ] ||
    setup_error "missing core sync_core archive" "$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
}

if [ "$scenario" = "NL1" ]; then
  build_loader
  run_probe_in_repo
  check_self_contained
  printf 'interpreter-loader-contract: NL1 holds - one --load-dynlib entry ran the native probe; libleanin_LeanIn.so has no unresolved np_/uv_ symbols, no LeanIn native NEEDED entry, no benchmark symbol and every production extern_lib archive symbol\n'
  exit 0
fi

if [ "$scenario" = "NL2" ]; then
  require_tool cp
  require_tool lake

  leanin_copy="$tmp/leanin-copy"
  mkdir -p "$leanin_copy/leanin-core" || setup_error "cannot create $leanin_copy"
  cp -R "$repo_root/LeanIn" "$leanin_copy/LeanIn" || setup_error "cannot copy LeanIn sources"
  cp -R "$repo_root/c" "$leanin_copy/c" || setup_error "cannot copy c sources"
  cp -R "$repo_root/leanin-core/LeanInCore" "$leanin_copy/leanin-core/LeanInCore" ||
    setup_error "cannot copy leanin-core Lean sources"
  cp -R "$repo_root/leanin-core/c" "$leanin_copy/leanin-core/c" ||
    setup_error "cannot copy leanin-core c sources"
  cp "$repo_root/leanin-core/LeanInCore.lean" "$repo_root/leanin-core/lakefile.lean" \
    "$repo_root/leanin-core/lean-toolchain" "$repo_root/leanin-core/lake-manifest.json" \
    "$leanin_copy/leanin-core/" ||
    setup_error "cannot copy leanin-core package files"
  cp "$repo_root/LeanIn.lean" "$repo_root/lakefile.lean" "$repo_root/lean-toolchain" \
    "$repo_root/lake-manifest.json" "$leanin_copy/" ||
    setup_error "cannot copy LeanIn package files"

  downstream="$tmp/downstream"
  bench="$tmp/bench-package"
  mkdir -p "$downstream" "$bench" || setup_error "cannot create downstream package directories"
  cp "$repo_root/lean-toolchain" "$downstream/lean-toolchain" ||
    setup_error "cannot copy toolchain file into downstream package"
  cp "$repo_root/lean-toolchain" "$bench/lean-toolchain" ||
    setup_error "cannot copy toolchain file into benchmark package"
  cat >"$downstream/lakefile.lean" <<LAKE
import Lake
open Lake DSL

package downstream where
  version := v!"0.1.0"

require leanin from "$leanin_copy"
LAKE
  cat >"$bench/lakefile.lean" <<LAKE
import Lake
open Lake DSL

package benchpkg where
  version := v!"0.1.0"

require leanin from "$leanin_copy"
LAKE
  cp "$probe" "$downstream/InterpreterLoaderProbe.lean"
  cp "$probe" "$bench/InterpreterLoaderProbe.lean"

  build_log="$tmp/downstream-build.log"
  if ! (cd "$downstream" && bounded_build lake build @leanin/LeanIn:shared) >"$build_log" 2>&1; then
    setup_error "the downstream package could not build @leanin/LeanIn:shared" "$(tail -n 20 "$build_log")"
  fi
  loader_copy="$leanin_copy/.lake/build/lib/libleanin_LeanIn.so"
  [ -f "$loader_copy" ] ||
    setup_error "the downstream build produced no loader" "$loader_copy"

  out="$(cd "$downstream" && bounded_run lake env lean --load-dynlib="$loader_copy" --run "$downstream/InterpreterLoaderProbe.lean" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    classify_probe_failure "downstream package lake env lean --run" "$out" "$rc"
  fi
  check_record "downstream package lake env lean --run" "$out"

  out="$(cd "$bench" && bounded_run lake env lean --load-dynlib="$loader_copy" --run "$bench/InterpreterLoaderProbe.lean" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    classify_probe_failure "downstream benchmark package lake env lean --run" "$out" "$rc"
  fi
  check_record "downstream benchmark package lake env lean --run" "$out"

  printf 'interpreter-loader-contract: NL2 holds - a copied LeanIn dependency built @leanin/LeanIn:shared and one --load-dynlib entry ran the probe from downstream and benchmark package directories\n'
  exit 0
fi

if [ "$scenario" = "NL3" ]; then
  require_tool cp
  require_tool find
  require_tool lean
  build_loader

  closure="$tmp/closure"
  arbitrary="$tmp/arbitrary"
  mkdir -p "$closure/lib" "$arbitrary" || setup_error "cannot create copied closure directories"
  cp "$repo_root/.lake/build/lib/libleanin_LeanIn.so" "$closure/lib/libleanin_LeanIn.so" ||
    setup_error "cannot copy libleanin_LeanIn.so into the closure"
  cp -R "$repo_root/.lake/build/lib/lean" "$closure/lib/lean" ||
    setup_error "cannot copy the compiled root Lean tree into the closure"
  [ -d "$repo_root/leanin-core/.lake/build/lib/lean" ] ||
    setup_error "the compiled core Lean tree is absent" "$repo_root/leanin-core/.lake/build/lib/lean"
  cp -R "$repo_root/leanin-core/.lake/build/lib/lean/." "$closure/lib/lean/" ||
    setup_error "cannot merge the compiled core Lean tree into the closure"
  [ -f "$closure/lib/lean/LeanInCore/Model/RuntimeContract.olean" ] ||
    setup_error "the copied closure lacks the compiled core Lean tree" \
      "$closure/lib/lean/LeanInCore/Model/RuntimeContract.olean"
  cp "$probe" "$arbitrary/InterpreterLoaderProbe.lean" ||
    setup_error "cannot copy the probe into the unrelated directory"
  siblings="$(find "$closure" -type f \( -name '*.so' -o -name '*.a' \) ! -path "$closure/lib/libleanin_LeanIn.so" -print)"
  [ -z "$siblings" ] ||
    setup_error "the copied closure unexpectedly contains another native library" "$siblings"

  out="$(cd "$arbitrary" && LEAN_PATH="$closure/lib/lean" bounded_run lean --load-dynlib="$closure/lib/libleanin_LeanIn.so" --run "$arbitrary/InterpreterLoaderProbe.lean" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    classify_probe_failure "copied-closure lean --run" "$out" "$rc"
  fi
  check_record "copied-closure lean --run" "$out"

  missing="$closure/lib/missing/libleanin_LeanIn.so"
  out="$(cd "$arbitrary" && LEAN_PATH="$closure/lib/lean" bounded_run lean --load-dynlib="$missing" --run "$arbitrary/InterpreterLoaderProbe.lean" 2>&1)"
  rc=$?
  [ "$rc" -ne 0 ] ||
    assertion_failed "a missing loader path did not fail the run" "missing=$missing"
  printf '%s\n' "$out" | grep -Fq "$missing" ||
    assertion_failed "the missing-loader failure did not name the missing path" \
      "missing=$missing" "$(printf '%s\n' "$out" | tail -n 6)"
  printf '%s\n' "$out" | grep -Fq 'error loading library' ||
    assertion_failed "the missing-loader failure did not report a library load error" \
      "$(printf '%s\n' "$out" | tail -n 6)"

  printf 'interpreter-loader-contract: NL3 holds - a copied closure with only libleanin_LeanIn.so and the Lean tree ran from an unrelated directory, and a missing loader path failed loudly naming the path\n'
  exit 0
fi

# NL4 — documentation pin; pure text, no build or execution.
require_phrase() {
  local file="$1" phrase="$2" label="$3"
  [ -f "$file" ] || setup_error "required documentation file is absent" "$file"
  grep -Fq -- "$phrase" "$file" ||
    assertion_failed "$label documentation lacks the required phrase" "file=$file" "phrase=$phrase"
}

detector_control="$tmp/nl4-detector-control.txt"
printf 'present phrase\n' >"$detector_control" || setup_error "cannot write NL4 detector control"
grep -Fq -- 'present phrase' "$detector_control" || setup_error "NL4 phrase detector rejected its affirmative control"
if grep -Fq -- 'absent phrase' "$detector_control"; then
  setup_error "NL4 phrase detector accepted a synthetic absent phrase"
fi

readme="$repo_root/README.md"
using_doc="$repo_root/docs/design/10-using.md"
agents_doc="$repo_root/AGENTS.md"
contract_doc="$repo_root/tests/interpreter-loader-contract.md"

require_phrase "$readme" 'lake build LeanIn:shared' 'README build entry'
require_phrase "$readme" 'lake env lean --load-dynlib=.lake/build/lib/libleanin_LeanIn.so --run' 'README interpreter entry'
require_phrase "$readme" 'libleanin_LeanIn.so' 'README loader name'
require_phrase "$readme" 'tests/interpreter-loader-contract.md' 'README contract link'
require_phrase "$using_doc" 'lake build LeanIn:shared' 'using build entry'
require_phrase "$using_doc" 'lake env lean --load-dynlib=' 'using interpreter entry'
require_phrase "$using_doc" 'lake build @leanin/LeanIn:shared' 'using downstream build entry'
require_phrase "$using_doc" 'libleanin_LeanIn.so' 'using loader name'
require_phrase "$using_doc" 'fails the run loudly' 'using loud failure'
require_phrase "$using_doc" 'tests/interpreter-loader-contract.md' 'using contract link'
require_phrase "$agents_doc" 'tests/interpreter-loader-contract.md' 'AGENTS contract link'
require_phrase "$agents_doc" 'interpreter-loader-contract.sh NL1' 'AGENTS command'
require_phrase "$contract_doc" '## NL1' 'contract NL1 section'
require_phrase "$contract_doc" '## NL2' 'contract NL2 section'
require_phrase "$contract_doc" '## NL3' 'contract NL3 section'
require_phrase "$contract_doc" '## NL4' 'contract NL4 section'

printf 'interpreter-loader-contract: NL4 holds - README, docs/design/10-using.md, AGENTS.md and the contract page name the single supported loader entry and its scenarios\n'
exit 0

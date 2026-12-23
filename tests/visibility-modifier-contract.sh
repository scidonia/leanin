#!/usr/bin/env bash
#
# Visibility-modifier async def contract fixture. See tests/visibility-modifier-contract.md.
#
# Scenarios:
#   VM1  a visibility-modified async def declaration form (private/public, doc comment first) compiles
#   VM2  a public async def outside a public section compiles and runs, delivering its result
#   VM3  a private async def inside a public section is not exported; unmodified async def visibility is preserved
#   VM4  a public async def outside a public section is exported, with cross-module family/helper resolution
#
# Usage, from the repository root:
#   nix develop -c bash tests/visibility-modifier-contract.sh VM1
#   nix develop -c bash tests/visibility-modifier-contract.sh VM2
#   nix develop -c bash tests/visibility-modifier-contract.sh VM3
#   nix develop -c bash tests/visibility-modifier-contract.sh VM4
#
# Exit status:
#   0  every assertion of the selected scenario holds
#   1  the selected scenario's own Then fails (including the compiler rejecting the visibility-modified
#      async def declaration at its declaration line, an exported name not resolving, a private name
#      resolving, or the compiled machine failing to deliver its result)
#   2  setup failure: the library or loader did not build, a preflight unmodified control failed, the
#      defining module failed for a reason other than the visibility-modified declaration, an olean is
#      missing after an exit-0 compile, a probe record is malformed/absent/duplicate, a negative probe
#      failed for an unrelated diagnostic, a watchdog timed out, or another fixture/environment failure
#
# The defining modules are Lean `module` files compiled to oleans in a scratch directory under .lake;
# consumers import them by their scratch module name. Visibility is observed through the compiler's own
# name resolution and export behavior; no source-text grep of LeanIn decides visibility. Every scenario
# first runs an unmodified public-section async def control through the same compile/import/run machinery.
# No scenario reaches a network service, a live clock, a language model, or any external system.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'visibility-modifier-contract: setup failure: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'visibility-modifier-contract: setup failure: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
  VM1|VM2|VM3|VM4) ;;
  *)
    printf 'visibility-modifier-contract: setup failure: usage: %s VM1|VM2|VM3|VM4\n' "$0" >&2
    exit 2
    ;;
esac

readonly build_watchdog="${VIS_BUILD_WATCHDOG:-1800}"
readonly run_watchdog="${VIS_WATCHDOG:-300}"

setup_error() {
  printf 'visibility-modifier-contract: %s: setup failure: %s\n' "$scenario" "$1" >&2
  shift
  local line
  for line in "$@"; do
    printf '%s\n' "$line" | sed 's/^/  /' >&2
  done
  exit 2
}

assertion_failed() {
  printf 'visibility-modifier-contract: %s: assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  local line
  for line in "$@"; do
    printf '%s\n' "$line" | sed 's/^/  /' >&2
  done
  exit 1
}

note() {
  printf 'visibility-modifier-contract: %s: %s\n' "$scenario" "$*"
}

if [ ! -f lakefile.lean ]; then
  setup_error "lakefile.lean is absent"
fi
mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/visibility-modifier-contract.XXXXXX")" ||
  setup_error "cannot create a scratch directory under .lake"
trap 'rm -rf "$tmp"' EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates a
# probe or module, and the library reaches native externs. Load the package's static library plus the
# shim archives for the compile/run steps, the repository's existing interpreter-loader idiom.
prepare_build() {
  local build_log="$tmp/build.log"
  local leanin_lib="$repo_root/.lake/build/lib/libleanin_LeanIn.a"
  local core_lib="$repo_root/leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export"
  local sync_lib="$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
  local file_core_lib="$repo_root/leanin-core/.lake/build/lib/libfile_core.a"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local pinned_lib="$repo_root/.lake/build/lib/libpinned_cell.a"
  local lane_common_lib="$repo_root/.lake/build/lib/liblane_handoff_common.a"
  local lane_mpsc_lib="$repo_root/.lake/build/lib/liblane_handoff_mpsc.a"
  local lane_spsc_lib="$repo_root/.lake/build/lib/liblane_handoff_spsc.a"
  local stream_job_lib="$repo_root/.lake/build/lib/libstream_job.a"
  loader="$tmp/lp.so"
  if ! timeout "$build_watchdog" lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc stream_job sync_core file_core @leanin-core/LeanInCore:static.export >"$build_log" 2>&1; then
    setup_error "LeanIn:static, netuv or pinned_cell did not build" "$(tail -n 20 "$build_log")"
  fi
  [ -f "$leanin_lib" ] ||
    setup_error "missing library archive: $leanin_lib" "run: lake build LeanIn:static"
  [ -f "$core_lib" ] ||
    setup_error "missing core exported archive: $core_lib" "run: lake build @leanin-core/LeanInCore:static.export"
  [ -f "$sync_lib" ] ||
    setup_error "missing core sync archive: $sync_lib" "run: lake build sync_core"
  [ -f "$file_core_lib" ] ||
    setup_error "missing core file archive: $file_core_lib" "run: lake build file_core"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: lake build netuv"
  [ -f "$pinned_lib" ] ||
    setup_error "missing pinned-cell shim archive: $pinned_lib" "run: lake build pinned_cell"
  [ -f "$stream_job_lib" ] ||
    setup_error "missing stream-job shim archive: $stream_job_lib" "run: lake build stream_job"
  if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader" \
      -Wl,--whole-archive "$leanin_lib" "$core_lib" -Wl,--no-whole-archive "$netuv_lib" "$pinned_lib" "$stream_job_lib" "$lane_common_lib" "$lane_mpsc_lib" "$lane_spsc_lib" "$sync_lib" "$file_core_lib" -luv \
      >"$tmp/loader.log" 2>&1; then
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"
  fi
}

# The scratch modules live in $tmp; the built LeanIn library is the repository's .lake build directory.
export LEAN_PATH="$tmp:$repo_root/.lake/build/lib/lean:$repo_root/leanin-core/.lake/build/lib/lean"

# --- shared compile/elaborate/run helpers ---------------------------------------------------------

module_status=0
elab_status=0
probe_status=0

# compile_module <name>: compiles $tmp/<name>.lean to $tmp/<name>.olean with an explicit root.
compile_module() {
  local name="$1"
  local log="$tmp/$name.compile.log"
  module_status=0
  timeout "$run_watchdog" lean --load-dynlib="$loader" --root="$tmp" \
    -o "$tmp/$name.olean" "$tmp/$name.lean" >"$log" 2>&1 || module_status=$?
  if [ "$module_status" -eq 124 ]; then
    setup_error "compiling the defining module $name did not finish within ${run_watchdog}s" "$(tail -n 20 "$log")"
  fi
}

# elaborate_file <file> <log>: compiles/elaborates a consumer file with the interpreter loader.
elaborate_file() {
  local file="$1" log="$2"
  elab_status=0
  timeout "$run_watchdog" lean --load-dynlib="$loader" "$file" >"$log" 2>&1 || elab_status=$?
  if [ "$elab_status" -eq 124 ]; then
    setup_error "elaborating $file did not finish within ${run_watchdog}s" "$(tail -n 20 "$log")"
  fi
}

# run_probe <file> <log>: compiles and runs a main-bearing consumer file with the interpreter loader.
run_probe() {
  local file="$1" log="$2"
  probe_status=0
  timeout "$run_watchdog" lean --load-dynlib="$loader" --run "$file" >"$log" 2>&1 || probe_status=$?
  if [ "$probe_status" -eq 124 ]; then
    setup_error "running $file did not finish within ${run_watchdog}s" "$(tail -n 20 "$log")"
  fi
}

error_lines() { # <log>
  grep -E 'error(\([a-zA-Z0-9._-]+\))?:' "$1" 2>/dev/null || true
}

# declaration_line <module> <regex>: the 1-based line of the matching declaration in the scratch module.
declaration_line() {
  local file="$tmp/$1.lean" pattern="$2" line
  line="$(grep -nE "$pattern" "$file" | head -n 1 | cut -d: -f1)"
  [ -n "$line" ] || setup_error "the fixture could not locate $pattern in $file"
  printf '%s' "$line"
}

# has_error_at_decl_line <module> <log> <line>: whether the diagnostic names this module at that line.
has_error_at_decl_line() {
  local name="$1" log="$2" line="$3"
  grep -Eq "(^|[[:space:]/])${name}\\.lean:${line}(:[0-9]+)?: error" "$log"
}

# has_setup_diagnostic <log>: an import/path/toolchain failure, never a modifier rejection.
has_setup_diagnostic() {
  local log="$1"
  grep -Eiq 'unknown module|object file .*(does not exist|not found)|could not find|failed to build|bad import' "$log"
}

# check_modified_module_compile <module> <line> [<line> ...]: classify a nonzero defining-module compile.
# A rejection at the visibility-modified declaration line is the scenario's own Then failing (exit 1);
# any other failure is a setup error (exit 2).
check_modified_module_compile() {
  local name="$1"
  shift
  local log="$tmp/$name.compile.log" line matched=0
  for line in "$@"; do
    if has_error_at_decl_line "$name" "$log" "$line"; then
      matched=1
    fi
  done
  if [ "$matched" -eq 0 ] || has_setup_diagnostic "$log"; then
    setup_error "compiling $name failed for a reason other than the visibility-modified declaration" \
      "$(cat "$log")"
  fi
  assertion_failed "the compiler rejected the visibility-modified async def declaration in $name at its declaration line" \
    "$(error_lines "$log" | head -n 5)"
}

# --- preflight affirmative control -----------------------------------------------------------------

write_control_module() {
  cat >"$tmp/VisControl.lean" <<'LEAN'
module

public import LeanIn
public import LeanIn.Async
open LeanIn

namespace VisControl

public section

async def controlMachine (u : Unit) : Nat := do
  return 13

end

end VisControl
LEAN
}

write_control_consumer() {
  cat >"$tmp/VisControlConsumer.lean" <<'LEAN'
import VisControl

#check VisControl.controlMachine
LEAN
}

# preflight_compile_control: for the compile/resolve scenarios, the unmodified control module compiles to
# an olean and an importing consumer resolves its public entry.
preflight_compile_control() {
  write_control_module
  compile_module VisControl
  [ "$module_status" -eq 0 ] ||
    setup_error "the unmodified preflight control module did not compile" "$(cat "$tmp/VisControl.compile.log")"
  [ -s "$tmp/VisControl.olean" ] ||
    setup_error "the unmodified preflight control module produced no olean"
  write_control_consumer
  elaborate_file "$tmp/VisControlConsumer.lean" "$tmp/VisControlConsumer.log"
  [ "$elab_status" -eq 0 ] ||
    setup_error "the unmodified preflight control consumer did not elaborate" "$(cat "$tmp/VisControlConsumer.log")"
  grep -qF 'VisControl.controlMachine' "$tmp/VisControlConsumer.log" ||
    setup_error "the unmodified preflight control consumer did not check the control entry" \
      "$(cat "$tmp/VisControlConsumer.log")"
}

# --- VM2 record probe ------------------------------------------------------------------------------

write_vm2_consumer() { # <import-module> <entry> <dest>
  local import_mod="$1" entry="$2" dest="$3"
  cat >"$dest" <<LEAN
import LeanIn
import LeanIn.Async
import $import_mod

open LeanIn

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

def main : IO UInt32 := do
  try
    let hc ← LeanIn.Runtime.HarnessClock.new
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let outcome ← LeanIn.Runtime.runVirtual hc e ($entry ())
    match outcome with
    | .ok n =>
      IO.println s!"vis|scenario=VM2|result={n}"
    | .error err =>
      IO.println s!"vis|scenario=VM2|error={oneLine (toString err)}"
    (← IO.getStdout).flush
    return 0
  catch err =>
    IO.println s!"vis|scenario=VM2|error={oneLine (toString err)}"
    (← IO.getStdout).flush
    return 0
LEAN
}

# parse_vm2_record <log> <expected> <role>; role is control (mismatch is setup) or scenario (mismatch is
# the scenario's Then failing). The record's result field is bound and compared numerically.
parse_vm2_record() {
  local log="$1" expected="$2" role="$3"
  local -a lines fields
  mapfile -t lines < <(grep -E '^vis\|scenario=VM2\|' "$log" || true)
  if [ "${#lines[@]}" -ne 1 ]; then
    if [ "$role" = control ]; then
      setup_error "the VM2 preflight control emitted ${#lines[@]} VM2 record lines, expected one" "$(cat "$log")"
    fi
    setup_error "the VM2 probe emitted ${#lines[@]} VM2 record lines, expected one" "$(cat "$log")"
  fi
  IFS='|' read -r -a fields <<<"${lines[0]}"
  if [ "${#fields[@]}" -ne 3 ] || [ "${fields[0]}" != "vis" ] || [ "${fields[1]}" != "scenario=VM2" ]; then
    setup_error "the VM2 probe record is malformed: ${lines[0]}"
  fi
  local field="${fields[2]}" value
  case "$field" in
    result=*)
      value="${field#result=}"
      if ! printf '%s\n' "$value" | grep -Eq '^[0-9]+$'; then
        setup_error "the VM2 probe's result field is not an integer: ${lines[0]}"
      fi
      if [ "$value" -eq "$expected" ]; then
        return 0
      fi
      if [ "$role" = control ]; then
        setup_error "the VM2 preflight control delivered result=$value, expected $expected" "$(cat "$log")"
      fi
      assertion_failed "the compiled visibility-modified machine delivered result=$value, expected $expected" \
        "${lines[0]}"
      ;;
    error=*)
      if [ "$role" = control ]; then
        setup_error "the VM2 preflight control machine did not deliver its result" "$(cat "$log")"
      fi
      assertion_failed "the compiled visibility-modified machine did not deliver its result" "${lines[0]}"
      ;;
    *)
      setup_error "the VM2 probe record carries no result field: ${lines[0]}"
      ;;
  esac
}

preflight_vm2() {
  write_control_module
  compile_module VisControl
  [ "$module_status" -eq 0 ] ||
    setup_error "the unmodified preflight control module did not compile" "$(cat "$tmp/VisControl.compile.log")"
  [ -s "$tmp/VisControl.olean" ] ||
    setup_error "the unmodified preflight control module produced no olean"
  write_vm2_consumer VisControl VisControl.controlMachine "$tmp/Vm2ControlConsumer.lean"
  run_probe "$tmp/Vm2ControlConsumer.lean" "$tmp/Vm2ControlConsumer.log"
  [ "$probe_status" -eq 0 ] ||
    setup_error "the unmodified preflight control probe did not compile and run" "$(cat "$tmp/Vm2ControlConsumer.log")"
  parse_vm2_record "$tmp/Vm2ControlConsumer.log" 13 control
}

# --- VM1 -------------------------------------------------------------------------------------------

run_vm1() {
  prepare_build
  preflight_compile_control

  cat >"$tmp/Vis1.lean" <<'LEAN'
module

public import LeanIn
public import LeanIn.Async
open LeanIn

public section

/-- hidden -/
private async def visHidden (u : Unit) : Nat := do
  return 5

end

/-- exposed -/
public async def visExposed (u : Unit) : Nat := do
  return 41
LEAN

  # The declaration line is the one carrying the visibility-modified `async def`, not its doc comment.
  local hidden_line exposed_line
  hidden_line="$(grep -nE 'private async def visHidden' "$tmp/Vis1.lean" | head -n 1 | cut -d: -f1)"
  exposed_line="$(grep -nE 'public async def visExposed' "$tmp/Vis1.lean" | head -n 1 | cut -d: -f1)"

  compile_module Vis1
  if [ "$module_status" -ne 0 ]; then
    check_modified_module_compile Vis1 "$hidden_line" "$exposed_line"
  fi
  [ -s "$tmp/Vis1.olean" ] ||
    setup_error "the defining module Vis1 compiled with exit 0 but produced no olean" "$(cat "$tmp/Vis1.compile.log")"
  note "ok: both visibility-modified declarations compiled to a nonempty olean"
}

# --- VM2 -------------------------------------------------------------------------------------------

run_vm2() {
  prepare_build
  preflight_vm2

  cat >"$tmp/VisRun.lean" <<'LEAN'
module

public import LeanIn
public import LeanIn.Async
open LeanIn

namespace VisRun

public async def machine (u : Unit) : Nat := do
  return 41

end VisRun
LEAN

  local decl_line
  decl_line="$(declaration_line VisRun 'public async def machine')"

  compile_module VisRun
  if [ "$module_status" -ne 0 ]; then
    check_modified_module_compile VisRun "$decl_line"
  fi
  [ -s "$tmp/VisRun.olean" ] ||
    setup_error "the defining module VisRun compiled with exit 0 but produced no olean" "$(cat "$tmp/VisRun.compile.log")"

  write_vm2_consumer VisRun VisRun.machine "$tmp/Vm2Consumer.lean"
  run_probe "$tmp/Vm2Consumer.lean" "$tmp/Vm2Consumer.log"
  if [ "$probe_status" -ne 0 ]; then
    if error_lines "$tmp/Vm2Consumer.log" | grep -Eq 'VisRun|machine|unknown (identifier|constant)|type mismatch|application'; then
      assertion_failed "the consumer of the visibility-modified machine did not compile and run" \
        "$(error_lines "$tmp/Vm2Consumer.log" | head -n 5)"
    fi
    setup_error "the consumer probe failed for a reason other than the visibility-modified machine" \
      "$(cat "$tmp/Vm2Consumer.log")"
  fi
  parse_vm2_record "$tmp/Vm2Consumer.log" 41 scenario
  note "ok: the compiled visibility-modified machine delivered result=41"
}

# --- VM3 -------------------------------------------------------------------------------------------

is_unknown_name_error_for() { # <error-line> <name>
  local line="$1" name="$2" escaped
  case "$line" in
    *"unknown identifier"*|*"unknown constant"*|*"Unknown identifier"*|*"Unknown constant"*) ;;
    *) return 1 ;;
  esac
  escaped="${name//./\\.}"
  grep -Eq "(^|[^A-Za-z0-9_.])${escaped}(['\`]|[^A-Za-z0-9_.]|$)" <<<"$line"
}

run_vm3() {
  prepare_build
  preflight_compile_control

  cat >"$tmp/VisPriv.lean" <<'LEAN'
module

public import LeanIn
public import LeanIn.Async
open LeanIn

namespace VisPriv

public def visControl : Nat := 1

async def defaultPrivate (u : Unit) : Nat := do
  return 7

public section

private async def hidden (u : Unit) : Nat := do
  return 5

async def defaultPublic (u : Unit) : Nat := do
  return 6

end

end VisPriv
LEAN

  local hidden_line
  hidden_line="$(grep -nE 'private async def hidden' "$tmp/VisPriv.lean" | head -n 1 | cut -d: -f1)"

  compile_module VisPriv
  if [ "$module_status" -ne 0 ]; then
    check_modified_module_compile VisPriv "$hidden_line"
  fi
  [ -s "$tmp/VisPriv.olean" ] ||
    setup_error "the defining module VisPriv compiled with exit 0 but produced no olean" "$(cat "$tmp/VisPriv.compile.log")"

  cat >"$tmp/Vm3Positive.lean" <<'LEAN'
import VisPriv

#check VisPriv.visControl
#check VisPriv.defaultPublic
LEAN
  elaborate_file "$tmp/Vm3Positive.lean" "$tmp/Vm3Positive.log"
  if [ "$elab_status" -ne 0 ]; then
    if grep -Eq 'unknown (identifier|constant).*VisPriv\.(visControl|defaultPublic)' "$tmp/Vm3Positive.log"; then
      assertion_failed "the positive consumer did not resolve the public control declarations" \
        "$(error_lines "$tmp/Vm3Positive.log" | head -n 5)"
    fi
    setup_error "the positive consumer failed for a reason other than the public controls" \
      "$(cat "$tmp/Vm3Positive.log")"
  fi
  grep -qF 'VisPriv.visControl' "$tmp/Vm3Positive.log" &&
    grep -qF 'VisPriv.defaultPublic' "$tmp/Vm3Positive.log" ||
    setup_error "the positive consumer elaborated without checking both public controls" \
      "$(cat "$tmp/Vm3Positive.log")"

  cat >"$tmp/Vm3Negative.lean" <<'LEAN'
import VisPriv

#check VisPriv.hidden
#check VisPriv.hidden.St
#check VisPriv.hidden.step
#check VisPriv.hidden.run
#check VisPriv.hidden.spawn
#check VisPriv.hidden.spawnAwait
#check VisPriv.defaultPrivate
LEAN

  local -a names=(
    "VisPriv.hidden"
    "VisPriv.hidden.St"
    "VisPriv.hidden.step"
    "VisPriv.hidden.run"
    "VisPriv.hidden.spawn"
    "VisPriv.hidden.spawnAwait"
    "VisPriv.defaultPrivate"
  )
  elaborate_file "$tmp/Vm3Negative.lean" "$tmp/Vm3Negative.log"
  if [ "$elab_status" -eq 0 ]; then
    assertion_failed "the private async def family or unmodified private machine resolved in a consumer" \
      "$(cat "$tmp/Vm3Negative.log")"
  fi

  local -a errs=()
  local line name covered missing=() unrelated=0
  mapfile -t errs < <(error_lines "$tmp/Vm3Negative.log")
  if [ "${#errs[@]}" -eq 0 ]; then
    setup_error "the negative consumer failed without an error diagnostic" "$(cat "$tmp/Vm3Negative.log")"
  fi
  declare -A seen=()
  for line in "${errs[@]}"; do
    local matched=""
    for name in "${names[@]}"; do
      if is_unknown_name_error_for "$line" "$name"; then
        matched="$name"
        break
      fi
    done
    if [ -z "$matched" ]; then
      unrelated=1
    else
      seen["$matched"]=1
    fi
  done
  if [ "$unrelated" -eq 1 ]; then
    setup_error "the negative consumer failed with a diagnostic other than the expected unknown-name rejections" \
      "$(cat "$tmp/Vm3Negative.log")"
  fi
  for name in "${names[@]}"; do
    if [ -z "${seen[$name]:-}" ]; then
      missing+=("$name")
    fi
  done
  if [ "${#missing[@]}" -ne 0 ]; then
    assertion_failed "a name expected to be unexported was not rejected as unknown: ${missing[*]}" \
      "$(cat "$tmp/Vm3Negative.log")"
  fi
  note "ok: private family and unmodified outside-section machine are unexported; unmodified public-section machine is exported"
}

# --- VM4 -------------------------------------------------------------------------------------------

run_vm4() {
  prepare_build
  preflight_compile_control

  cat >"$tmp/VisPub.lean" <<'LEAN'
module

public import LeanIn
public import LeanIn.Async
open LeanIn

namespace VisPub

public def visControl : Nat := 1

public async def exposed (u : Unit) : Nat := do
  return 41

end VisPub
LEAN

  local decl_line
  decl_line="$(grep -nE 'public async def exposed' "$tmp/VisPub.lean" | head -n 1 | cut -d: -f1)"

  compile_module VisPub
  if [ "$module_status" -ne 0 ]; then
    check_modified_module_compile VisPub "$decl_line"
  fi
  [ -s "$tmp/VisPub.olean" ] ||
    setup_error "the defining module VisPub compiled with exit 0 but produced no olean" "$(cat "$tmp/VisPub.compile.log")"

  cat >"$tmp/Vm4Consumer.lean" <<'LEAN'
import LeanIn
import LeanIn.Async
import VisPub

open LeanIn

#check VisPub.visControl
#check VisPub.exposed
#check VisPub.exposed.St
#check VisPub.exposed.step
#check VisPub.exposed.run
#check VisPub.exposed.spawn
#check VisPub.exposed.spawnAwait

async def consumerCaller (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) : Nat := do
  let first : Nat := await (VisPub.exposed.run ())
  let cell : LeanIn.Runtime.RawCell (Except IO.Error Nat) := await (VisPub.exposed.spawn push ())
  let second : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
  match second with
  | .ok n => return first + n
  | .error e => throw e
LEAN

  elaborate_file "$tmp/Vm4Consumer.lean" "$tmp/Vm4Consumer.log"
  if [ "$elab_status" -ne 0 ]; then
    if grep -Eq 'VisPub\.(exposed|visControl)|consumerCaller|async:' "$tmp/Vm4Consumer.log"; then
      assertion_failed "the public visibility-modified family or its cross-module helper resolution failed in the consumer" \
        "$(error_lines "$tmp/Vm4Consumer.log" | head -n 5)"
    fi
    setup_error "the consumer failed for a reason other than the expected exported names/helper resolution" \
      "$(cat "$tmp/Vm4Consumer.log")"
  fi
  local expected
  for expected in "VisPub.visControl" "VisPub.exposed" "VisPub.exposed.St" "VisPub.exposed.step" \
      "VisPub.exposed.run" "VisPub.exposed.spawn" "VisPub.exposed.spawnAwait"; do
    grep -qF "$expected" "$tmp/Vm4Consumer.log" ||
      setup_error "the consumer elaborated without checking the expected name $expected" \
        "$(cat "$tmp/Vm4Consumer.log")"
  done
  note "ok: public visibility-modified machine, its family and cross-module helper resolution compile in the consumer"
}

case "$scenario" in
  VM1) run_vm1 ;;
  VM2) run_vm2 ;;
  VM3) run_vm3 ;;
  VM4) run_vm4 ;;
esac

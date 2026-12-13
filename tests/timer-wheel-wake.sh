#!/usr/bin/env bash
#
# Focused ABI check for the timer-wheel wake exports.
#
# `np_uv_ctx_wheel_wake` and its default-context wrapper `np_uv_wheel_wake` are declared `BaseIO Unit`, so each
# export must return the raw Lean `Unit` object (`lean_box(0)`) and must not return an `IO` result envelope.
# This check reads both declarations in LeanIn/Runtime/Io.lean, builds the socket shim, then calls both exports
# from a temporary native probe and compares each returned pointer with `lean_box(0)`. The context export is
# called with the default handle, so its success path runs, and with an unregistered handle, so its refusal
# path runs; both must produce the raw object.
#
# The probe's C main initializes the Lean runtime (`lean_initialize_runtime_module`), because the positive
# control is an allocated `lean_io_result_mk_ok` envelope. That control is `np_uv_ctx_stop(0)`: a live export
# whose success value is the same raw Unit object. The probe must see a real heap envelope whose payload is
# that Unit, so a detector that cannot distinguish the two representations fails as a setup error instead of
# passing. The probe exits 2 when the control is not a real envelope and 1 only when a wake export's own
# assertion does not hold, so the script keeps the two outcomes apart.
#
# Usage, from the repository root:
#   nix develop -c bash tests/timer-wheel-wake.sh
#
# Exit status: 0 both declarations say `BaseIO Unit` and both exports return the raw Unit object; 1 one of
# those properties does not hold; 2 a declaration could not be read, the shim or probe did not build, or the
# positive control was not a real allocated IO result envelope.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_WATCHDOG:-120}"
lean_file=LeanIn/Runtime/Io.lean
netuv_lib=.lake/build/lib/libnetuv.a

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

fail() {
  printf 'timer-wheel-wake: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

[ -f "$lean_file" ] || setup_error "missing source file: $lean_file"

# --- the Lean declarations -------------------------------------------------------------------------
# The declaration starts at its `@[extern "symbol"]` attribute and ends on the line carrying the result
# type (`: BaseIO …` or `: IO …`). Folding that text makes the result type the substring after its final
# colon, so a wrapper declared in the IO envelope is rejected exactly rather than by a token search.
lean_declaration() {
  awk -v sym="$1" '
    index($0, "@[extern \"" sym "\"]") { capturing = 1 }
    capturing {
      print
      if ($0 ~ /:[[:space:]]*(BaseIO|IO)([[:space:]]|$)/) exit
    }
  ' "$lean_file"
}

lean_result_type() {
  printf '%s\n' "$1" | tr '\n' ' ' | sed 's/.*:[[:space:]]*//; s/[[:space:]]*$//'
}

declaration_is_raw_unit() {
  [ "$(lean_result_type "$1")" = "BaseIO Unit" ]
}

check_lean_binding() {
  local sym="$1" name="$2" decl
  decl="$(lean_declaration "$sym")"
  [ -n "$decl" ] ||
    setup_error "no @[extern \"$sym\"] declaration in $lean_file"
  case "$decl" in
  *"opaque $name"*) : ;;
  *) setup_error "the @[extern \"$sym\"] declaration does not bind $name" \
    "declaration: $(printf '%s' "$decl" | tr '\n' ' ')" ;;
  esac
  declaration_is_raw_unit "$decl" ||
    fail "$sym is declared as '$(lean_result_type "$decl")', not 'BaseIO Unit'" \
      "declaration: $(printf '%s' "$decl" | tr '\n' ' ')"
}

# The detector must reject the envelope form; otherwise both acceptances below mean nothing.
declaration_control='@[extern "np_uv_ctx_wheel_wake"] opaque npUvCtxWheelWake (ctx : UInt64) : IO Unit'
if declaration_is_raw_unit "$declaration_control"; then
  setup_error "the declaration detector accepts an IO Unit sample"
fi

check_lean_binding np_uv_wheel_wake npUvWheelWake
check_lean_binding np_uv_ctx_wheel_wake npUvCtxWheelWake

# --- the native probe ------------------------------------------------------------------------------
command -v lake >/dev/null 2>&1 ||
  setup_error "lake is not on PATH; run this script through the dev shell" \
    "usage: nix develop -c bash tests/timer-wheel-wake.sh"

if ! timeout "$watchdog_seconds" lake build netuv >"$tmp/build.log" 2>&1; then
  setup_error "lake build netuv failed" "$(tail -n 20 "$tmp/build.log")"
fi
[ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib"

cat >"$tmp/probe.c" <<'PROBE'
#include <lean/lean.h>
#include <stdint.h>
#include <stdio.h>

extern void lean_initialize_runtime_module(void);
extern lean_object *np_uv_ctx_wheel_wake(uint64_t handle);
extern lean_object *np_uv_wheel_wake(void);
extern lean_object *np_uv_ctx_stop(uint64_t handle);

int main(void) {
  lean_initialize_runtime_module();
  lean_object *unit = lean_box(0);
  lean_object *ctx_result = np_uv_ctx_wheel_wake(0);
  lean_object *refused_result = np_uv_ctx_wheel_wake(1);
  lean_object *default_result = np_uv_wheel_wake();
  /* Positive control: a live `IO Unit` export whose success value is the same raw Unit object. The identity
     check below must see the envelope, so it cannot be satisfied by a detector that matches nothing. */
  lean_object *control = np_uv_ctx_stop(0);
  int ctx_raw = ctx_result == unit && lean_is_scalar(ctx_result) && lean_unbox(ctx_result) == 0;
  int refused_raw = refused_result == unit && lean_is_scalar(refused_result) && lean_unbox(refused_result) == 0;
  int default_raw = default_result == unit && lean_is_scalar(default_result) && lean_unbox(default_result) == 0;
  int control_is_envelope = !lean_is_scalar(control) && lean_io_result_is_ok(control) &&
    lean_io_result_get_value(control) == unit;
  printf("ctx_raw=%d refused_raw=%d default_raw=%d control_is_envelope=%d"
         " ctx=%p refused=%p default=%p control=%p unit=%p\n",
         ctx_raw, refused_raw, default_raw, control_is_envelope, (void *)ctx_result,
         (void *)refused_result, (void *)default_result, (void *)control, (void *)unit);
  lean_dec(control);
  if (!control_is_envelope) return 2;
  if (!ctx_raw || !refused_raw || !default_raw) return 1;
  return 0;
}
PROBE

lean_prefix="$(lean --print-prefix)" ||
  setup_error "lean --print-prefix failed"
if ! timeout "$watchdog_seconds" "${CC:-cc}" -O2 -I"$lean_prefix/include" -c \
    -o "$tmp/probe.o" "$tmp/probe.c" >"$tmp/compile.log" 2>&1; then
  setup_error "the probe did not compile" "$(tail -n 20 "$tmp/compile.log")"
fi
if ! timeout "$watchdog_seconds" leanc -O2 -o "$tmp/probe" "$tmp/probe.o" "$netuv_lib" -luv \
    >"$tmp/link.log" 2>&1; then
  setup_error "the probe did not link" "$(tail -n 20 "$tmp/link.log")"
fi
[ -x "$tmp/probe" ] || setup_error "the probe was not produced"

out="$(timeout "$watchdog_seconds" "$tmp/probe" 2>&1)"
status=$?
[ "$status" -eq 124 ] &&
  setup_error "the probe did not finish within ${watchdog_seconds}s" "probe: $out"

field() { printf '%s\n' "$out" | tr ' ' '\n' | sed -n "s/^$1=//p" | head -n 1; }
ctx_raw="$(field ctx_raw)"
refused_raw="$(field refused_raw)"
default_raw="$(field default_raw)"
control_is_envelope="$(field control_is_envelope)"
case "$ctx_raw$refused_raw$default_raw$control_is_envelope" in
  [01][01][01][01]) : ;;
  *) setup_error "the probe record is absent or malformed" "probe: $out" ;;
esac

if [ "$status" -eq 2 ] || [ "$control_is_envelope" != 1 ]; then
  setup_error "the positive control is not a real allocated IO result envelope; the detector is blind" \
    "probe: $out"
fi

if [ "$ctx_raw" != 1 ] || [ "$refused_raw" != 1 ] || [ "$default_raw" != 1 ]; then
  fail "a timer-wheel wake export does not return the raw Lean Unit object" "probe: $out"
fi
[ "$status" -eq 0 ] ||
  setup_error "the probe exited $status although its record reports the ABI properties" "probe: $out"

printf 'timer-wheel-wake: ok|ctx_raw=%s|refused_raw=%s|default_raw=%s|control_is_envelope=%s\n' \
  "$ctx_raw" "$refused_raw" "$default_raw" "$control_is_envelope"

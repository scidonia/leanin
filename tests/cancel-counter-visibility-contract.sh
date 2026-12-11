#!/usr/bin/env bash
#
# CV1 — the allocator cell is not a downstream source name. See tests/cancel-counter-visibility-contract.md.
#
# A downstream module imports only `LeanIn.Task.Basic`, names the public token identity, and attempts the
# allocator cell in the same run. `LeanIn.Task.Cancel.id` must resolve; `LeanIn.Task.Cancel.counter` must not:
# the binding is a private `IO.Ref (Option AtomicUInt64)` in 0.13.0, and the 0.12 public `Std.Mutex Nat` name is
# gone. The compiler's name resolution is the observation; the check reads no source text.
#
# The compile loads the built `AtomicUInt64` interpreter object and the socket shim, because the module's
# initializer creates its atomic cell through the native extern. That is fixture scaffolding only.
#
# Usage, from the repository root:
#   nix develop -c bash tests/cancel-counter-visibility-contract.sh CV1
#
# Exit 2 is a setup failure: the library or loader did not build, the public control did not resolve, or the
# compile failed for a reason other than the private name. Exit 1 is the consumer resolving
# `LeanIn.Task.Cancel.counter`; the scenario's own Then does not hold. Exit 0 is the public control resolving and
# the private name remaining unknown.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'cv1: setup failure: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'cv1: setup failure: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

case "${1:-}" in
  CV1) ;;
  *)
    printf 'usage: %s CV1\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'cv1: setup failure: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'cv1: assertion failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

count_errors() {
  local n
  n="$(grep -cE 'error(\([a-zA-Z0-9._-]+\))?:' "$1" 2>/dev/null)" || n=0
  printf '%s' "${n:-0}"
}

readonly build_watchdog="${CV1_BUILD_WATCHDOG:-1800}"

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/cv1.XXXXXX")" ||
  setup_error "cannot create a scratch directory under the package root"
trap 'rm -rf "$tmp"' EXIT

if ! timeout "$build_watchdog" lake build LeanIn.Task.Basic >"$tmp/build.log" 2>&1; then
  setup_error "LeanIn.Task.Basic did not build" "$(tail -n 30 "$tmp/build.log")"
fi
if ! timeout "$build_watchdog" lake build LeanIn.Runtime.AtomicUInt64 netuv \
    'LeanIn.Runtime.AtomicUInt64:o.export' >"$tmp/loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 30 "$tmp/loader-build.log")"
fi

# The interpreter object is the module's compiled C, built explicitly because a module build alone does not
# produce it. `AtomicUInt64.new` is an `@[extern]` that `c/netuv.c` implements, so the shared object needs both.
atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
[ -f "$atomic_obj" ] ||
  setup_error "missing interpreter object: $atomic_obj" "run: lake build 'LeanIn.Runtime.AtomicUInt64:o.export'"
[ -f "$netuv_lib" ] ||
  setup_error "missing socket shim archive: $netuv_lib" "run: lake build netuv"
loader="$tmp/lp-atomic.so"
if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"
fi

# --- CV1: the public control resolves in the same run that the allocator cell is refused -----------------
cat >"$tmp/consumer.lean" <<'LEAN'
import LeanIn.Task.Basic

-- The public control: a token's identity stays nameable from a downstream module.
#check LeanIn.Task.Cancel.id

-- The target: the token allocator's cell must not be a public source name.
#check LeanIn.Task.Cancel.counter
LEAN
timeout "$build_watchdog" lake env lean --load-dynlib="$loader" "$tmp/consumer.lean" \
  >"$tmp/consumer.out" 2>"$tmp/consumer.err"
status=$?
cat "$tmp/consumer.out" "$tmp/consumer.err" >"$tmp/consumer.all"

if [ "$status" -eq 0 ]; then
  assertion_failed "LeanIn.Task.Cancel.counter still resolves from a downstream module" \
    "the 0.12 public Std.Mutex Nat binding is source-visible again" \
    "$(cat "$tmp/consumer.out")"
fi

grep -qE 'LeanIn\.Task\.Cancel\.id[[:space:]]*[:(]' "$tmp/consumer.out" ||
  setup_error "the public control did not resolve in the same run" "$(cat "$tmp/consumer.all")"

if [ "$(count_errors "$tmp/consumer.all")" -ne 1 ]; then
  setup_error "the consumer failed with $(count_errors "$tmp/consumer.all") diagnostics, not one" \
    "$(cat "$tmp/consumer.all")"
fi

error_line="$(grep -E 'error(\([a-zA-Z0-9._-]+\))?:' "$tmp/consumer.all" | head -n 1)"
printf '%s\n' "$error_line" | grep -qiE 'unknown (constant|identifier)' ||
  setup_error "the consumer failed for a reason other than name resolution" "$(cat "$tmp/consumer.all")"
printf '%s\n' "$error_line" | grep -qF 'LeanIn.Task.Cancel.counter' ||
  setup_error "the single diagnostic does not name the counter" "$(cat "$tmp/consumer.all")"

printf 'cv1 ok: LeanIn.Task.Cancel.id resolves, and LeanIn.Task.Cancel.counter is not source-visible\n'

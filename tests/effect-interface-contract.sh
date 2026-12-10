#!/usr/bin/env bash
# Effect-interface acceptance fixture. See tests/effect-interface-contract.md.
#
# The supported import keeps the baseline signature for `LeanIn.Async.awaitOp`; a module importing only
# `LeanIn.Async.Op` must not resolve `LeanIn.Async.awaitOp`; and `LeanIn/Async/Op.lean`'s direct import
# declarations are exactly `Std`.
#
# Exit 2 is a setup failure: the library did not build, or the compatibility probe failed for a reason
# other than the name-resolution failure this contract expects. Exit 1 is the contract's own outcome.
# The checks are compile-time; none reaches a network service or a live clock.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"

setup_error() {
  printf 'effect-interface: setup failure — %s\n' "$1" >&2
  shift
  for line in "$@"; do printf '  %s\n' "$line" >&2; done
  exit 2
}

emit() { sed 's/^/  /' "$1" >&2; }

if ! lake build LeanIn.Async >/dev/null 2>&1; then
  setup_error "LeanIn.Async did not build"
fi

tmp="$(mktemp -d "$here/.lake/effect-interface-contract.XXXXXX")" ||
  setup_error "cannot create a scratch directory under .lake"
trap 'rm -rf "$tmp"' EXIT

# --- The supported import keeps the baseline signature ----------------------------------------------
# The expected block is the `#check` output of the baseline tree for this name. The `#check` line is
# compared byte for byte, so a changed argument, binder, or result type fails, not only a missing name.
cat >"$tmp/surface.lean" <<'LEAN'
import LeanIn.Async

#check LeanIn.Async.awaitOp
LEAN

cat >"$tmp/expected-surface.txt" <<'EXPECTED'
LeanIn.Async.awaitOp {α : Type} (push : LeanIn.Task.Item → BaseIO Unit) (op : LeanIn.Task.Async α)
  (resume : α → IO Unit) : IO Unit
EXPECTED

if ! lake env lean "$tmp/surface.lean" >"$tmp/surface.out" 2>"$tmp/surface.err"; then
  printf 'effect-interface: FAIL — the supported LeanIn.Async import did not compile the promised surface\n' >&2
  emit "$tmp/surface.err"
  exit 1
fi
diff -u "$tmp/expected-surface.txt" "$tmp/surface.out" >"$tmp/surface.diff"
case "$?" in
  0) ;;
  1)
    printf 'effect-interface: FAIL — the supported import resolved a different signature than the baseline\n' >&2
    emit "$tmp/surface.diff"
    exit 1
    ;;
  *)
    setup_error "the signature comparison could not run"
    ;;
esac

# --- A module importing only LeanIn.Async.Op must not resolve LeanIn.Async.awaitOp -----------------
cat >"$tmp/old-import.lean" <<'LEAN'
import LeanIn.Async.Op

#check LeanIn.Async.awaitOp
LEAN

old_out="$(lake env lean "$tmp/old-import.lean" 2>&1)"
old_rc=$?
if [ "$old_rc" -eq 0 ]; then
  printf 'effect-interface: FAIL — the old direct import still resolves LeanIn.Async.awaitOp\n' >&2
  printf '  the probe imported only LeanIn.Async.Op and #check succeeded:\n' >&2
  printf '%s\n' "$old_out" | sed 's/^/  /' >&2
  printf '  expected: Unknown identifier `LeanIn.Async.awaitOp`\n' >&2
  exit 1
fi
if ! printf '%s\n' "$old_out" | grep -qF 'Unknown identifier `LeanIn.Async.awaitOp`'; then
  printf 'effect-interface: setup failure — the old-import probe failed for another reason\n' >&2
  printf '%s\n' "$old_out" | sed 's/^/  /' >&2
  exit 2
fi

# --- LeanIn/Async/Op.lean's direct import declarations are exactly Std ------------------------------
# Checked after the compatibility probe. The property is the module's own import declarations, not a
# transitive import closure: it must pull in nothing from the runtime or the task/scheduler packages.
direct_imports="$(grep -E '^[[:space:]]*(public[[:space:]]+)?import[[:space:]]' LeanIn/Async/Op.lean |
  sed -E 's/^[[:space:]]*(public[[:space:]]+)?import[[:space:]]+//' |
  tr '\n' ' ' | sed -E 's/[[:space:]]+$//')"
if [ "$direct_imports" != "Std" ]; then
  printf 'effect-interface: FAIL — LeanIn.Async.Op no longer declares only Std as its direct imports\n' >&2
  printf '  observed direct import declarations: %s\n' "${direct_imports:-<none>}" >&2
  printf '  expected: Std\n' >&2
  exit 1
fi

echo "effect-interface: ok"
exit 0

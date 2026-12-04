#!/usr/bin/env bash
# Effect-interface acceptance fixture. See tests/effect-interface-contract.md.
#
# The supported import keeps the baseline signatures for `LeanIn.Async.awaitOp` and the generated
# `drive`/`driveStream` names; a module importing only `LeanIn.Async.Op` must not resolve
# `LeanIn.Async.awaitOp`; `LeanIn/Async/Op.lean`'s direct import declarations are exactly `Std`; and the
# interface-backed server machine runs through `tests/executor-contract.sh SC20`.
#
# Exit 2 is a setup failure: the library did not build, or the compatibility probe failed for a reason
# other than the name-resolution failure this contract expects. Exit 1 is the contract's own outcome.
# The first checks are compile-time; SC20 binds a loopback listener on port 0 and uses a harness clock,
# never an external service.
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

if ! lake build LeanIn.Async LeanIn.Http.Server >/dev/null 2>&1; then
  setup_error "LeanIn.Async and LeanIn.Http.Server did not build"
fi

tmp="$(mktemp -d "$here/.lake/effect-interface-contract.XXXXXX")" ||
  setup_error "cannot create a scratch directory under .lake"
trap 'rm -rf "$tmp"' EXIT

# --- The supported import keeps the baseline signatures --------------------------------------------
# The expected block is the `#check` output of the baseline tree for these nine names. The `#check`
# lines are compared byte for byte, so a changed argument, binder, or result type fails, not only a
# missing name. The two `.St` declarations are checked as type names only: their constructor layout
# is internal and is not part of this promise.
cat >"$tmp/surface.lean" <<'LEAN'
import LeanIn.Async
import LeanIn.Http.Server

#check LeanIn.Async.awaitOp
#check LeanIn.Http.Server.drive.run
#check LeanIn.Http.Server.drive.spawn
#check LeanIn.Http.Server.drive.step
#check LeanIn.Http.Server.drive.St
#check LeanIn.Http.Server.driveStream.run
#check LeanIn.Http.Server.driveStream.spawn
#check LeanIn.Http.Server.driveStream.step
#check LeanIn.Http.Server.driveStream.St
LEAN

cat >"$tmp/expected-surface.txt" <<'EXPECTED'
LeanIn.Async.awaitOp {α : Type} (push : LeanIn.Task.Item → BaseIO Unit) (op : LeanIn.Task.Async α)
  (resume : α → IO Unit) : IO Unit
LeanIn.Http.Server.drive.run (c : LeanIn.Runtime.Conn) (cfg : LeanIn.Http.Server.Config)
  (handler : LeanIn.Http.Server.Handler) (m : LeanIn.Http.H1.Machine) (__asyncDone : LeanIn.Async.Completion Unit) :
  IO Unit
LeanIn.Http.Server.drive.spawn (push : LeanIn.Task.Item → BaseIO Unit) (c : LeanIn.Runtime.Conn)
  (cfg : LeanIn.Http.Server.Config) (handler : LeanIn.Http.Server.Handler) (m : LeanIn.Http.H1.Machine) :
  IO (LeanIn.Runtime.RawCell (Except IO.Error Unit))
LeanIn.Http.Server.drive.step (c : LeanIn.Runtime.Conn) : LeanIn.Http.Server.drive.St → IO Unit
LeanIn.Http.Server.drive.St : Type
LeanIn.Http.Server.driveStream.run (c : LeanIn.Runtime.Conn) (cfg : LeanIn.Http.Server.Config)
  (handler : LeanIn.Http.Server.StreamHandler) (m : LeanIn.Http.H1.Machine)
  (__asyncDone : LeanIn.Async.Completion Unit) : IO Unit
LeanIn.Http.Server.driveStream.spawn (push : LeanIn.Task.Item → BaseIO Unit) (c : LeanIn.Runtime.Conn)
  (cfg : LeanIn.Http.Server.Config) (handler : LeanIn.Http.Server.StreamHandler) (m : LeanIn.Http.H1.Machine) :
  IO (LeanIn.Runtime.RawCell (Except IO.Error Unit))
LeanIn.Http.Server.driveStream.step (c : LeanIn.Runtime.Conn) : LeanIn.Http.Server.driveStream.St → IO Unit
LeanIn.Http.Server.driveStream.St : Type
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

# --- The interface-backed server machine runs (tests/executor-contract.sh SC20) --------------------
# SC20 binds a listener on port 0, uses real loopback sockets, and drives the stalled-peer clause on a
# harness clock; it uses no external service and no live clock. This contract does not invoke SC23,
# SC25, SC27, or tests/http-stream.sh, which use fixed ports or fixed `/tmp` paths.
if ! bash tests/executor-contract.sh SC20 >"$tmp/sc20.out" 2>&1; then
  printf 'effect-interface: FAIL — the interface-backed server-machine check (SC20) did not pass\n' >&2
  emit "$tmp/sc20.out"
  exit 1
fi
if ! grep -q '^SC20 ok:' "$tmp/sc20.out"; then
  printf 'effect-interface: FAIL — SC20 exited 0 without its SC20 record\n' >&2
  emit "$tmp/sc20.out"
  exit 1
fi

echo "effect-interface: ok"
exit 0

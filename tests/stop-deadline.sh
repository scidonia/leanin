#!/usr/bin/env bash
# A scoped 60 s sleep must be aborted by `Runtime.stopWithDeadline`, not awaited.
set -euo pipefail
cd "$(dirname "$0")/.."
# CI runs this fixture without nix (lean-action provides lake); locally the dev shell is the default.
if command -v nix >/dev/null 2>&1; then
  out=$(nix develop -c lake exe stopDeadline)
else
  out=$(lake exe stopDeadline)
fi
echo "$out"
grep -q 'aborted=yes' <<<"$out"
elapsed=$(sed -n 's/.*elapsedMs=\([0-9]*\).*/\1/p' <<<"$out")
test -n "$elapsed" && test "$elapsed" -lt 2000
echo "stop-deadline: ok"

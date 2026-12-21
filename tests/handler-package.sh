#!/usr/bin/env bash
# Handler authoring from a package outside the library.
#
# `examples/handler-package` is a separate Lake package that requires `leanin` by path and declares its
# result-bearing machines with `async def`: one awaits a harness-clock timer and then a pending computation it
# owns, one awaits the first machine's generated `run`, one joins its generated `spawn`, and one throws. The
# check builds the package from its own directory and runs the external executable, which drives every machine
# on a HarnessClock (`Runtime.runVirtual`) — no live clock, no network.
#
# The executable asserts its own records and exits nonzero on a mismatch. This fixture asserts the record text
# as well, so a silently changed check cannot pass. Exit 2 is a setup failure (the shim, the dependency, or the
# external package did not build); exit 1 is the external check's own outcome.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"

if ! lake build netuv >/dev/null 2>&1; then
  echo "handler-package: setup failure — the socket shim did not build" >&2
  exit 2
fi

if ! (cd examples/handler-package && lake build handlerCheck >/dev/null 2>&1); then
  echo "handler-package: setup failure — the external package did not build from its own directory" >&2
  exit 2
fi

out="$(cd examples/handler-package && LD_LIBRARY_PATH="$here/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ./.lake/build/bin/handlerCheck)"
rc=$?
printf '%s\n' "$out"

expected='handler-package|echo=true|timerStopsAt=5000000|outer=true|spawn=true|failure=true|service=true'
if ! printf '%s\n' "$out" | grep -qxF "$expected"; then
  echo "handler-package: the external check's record does not match the promised surface" >&2
  exit 1
fi
if ! printf '%s\n' "$out" | grep -qxF 'handler-package: external machines compiled and ran'; then
  echo "handler-package: the external check did not report success" >&2
  exit 1
fi
exit "$rc"

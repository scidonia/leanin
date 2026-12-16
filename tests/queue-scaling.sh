#!/usr/bin/env bash
# A queue's per-operation cost must not rise with its depth. Exit 2 is a setup failure (the build, or the copying
# control not being flagged, which means the detector is blind); exit 1 is a case that rises.
#   nix develop -c bash tests/queue-scaling.sh
set -uo pipefail
cd "$(dirname "$0")/.."
# Capture the build's combined output on failure: this Lake version prints errors to stdout,
# and discarding it (>/dev/null) made CI setup failures undiagnosable (#203). The retry policy
# in ci.yml absorbs a first-attempt setup failure; this fixture still says why when both fail.
lake_build_log=$(mktemp)
if ! lake build queueScaling >"$lake_build_log" 2>&1; then
  echo "queue-scaling: setup: build failed; lake output follows:"
  cat "$lake_build_log"
  rm -f "$lake_build_log"
  exit 2
fi
rm -f "$lake_build_log"
out=$(lake exe queueScaling)
status=$?
echo "$out"
case "$status" in
  0) ;;
  1) echo "queue-scaling: a queue's cost rises with depth"; exit 1 ;;
  *) echo "queue-scaling: setup failure (status $status)"; exit 2 ;;
esac
for c in control-array inject timers; do
  grep -q "case=$c|" <<<"$out" || { echo "queue-scaling: setup: no record for $c"; exit 2; }
done
echo "queue-scaling: ok"

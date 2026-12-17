#!/usr/bin/env bash
#
# Paired pinned-lane take-latency harness. Test-only: nothing under tests/pinned-lane/ is imported by LeanIn.
#
# Compiles PinnedLaneMeasure.lean, the test-only base reference cell (base_cell_ref.c, distinct
# np_pinned_basecell_* symbols) and the counted payload fixture into a temporary scratch directory using the
# existing .lake build (the same lake env lean/leanc + link-response idiom as tests/pinned-lane-contract.sh),
# then runs one process that measures paired, interleaved arms:
#
#   candidate  production PinnedCell (np_pinned_cell_*, linked from libpinned_cell.a)
#   reference  mechanism replica of base revision a9b7fa7's take semantics
#              (foreign take pops one node under the submission lock per call, owner FIFO first);
#              it is NOT the whole base revision and carries no executor or wake path
#
# Defaults: bursts 1,8,64 and producers 1,4, with 64 paired rounds each. Every arm validates exact item
# tags/order, full drain, depth/taken/ready, and counted-payload finalizers after destroy; a mismatch or
# incomplete arm is a setup error (exit 2) and prints no measurement row. Timing is printed (nearest-rank
# p50Ns/p99Ns/p999Ns, ns/op), never asserted.
#
# Usage:
#   nix develop -c bash tests/pinned-lane/measure.sh [--bursts 1,8,64] [--producers 1,4] [--rounds 64]
#   nix develop -c bash tests/pinned-lane/measure.sh --self-defect drop-item   # expect exit 2, no row
#   nix develop -c bash tests/pinned-lane/measure.sh --self-defect bad-id      # expect exit 2, no row
#
# Exit: 0 when measurement rows were printed after all arm checks passed; 2 on a setup error, a bad/dropped
# arm, an incomplete arm, a compile/link failure, or a watchdog timeout.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root" || { printf 'measure: cannot enter repository root\n' >&2; exit 2; }

orig_args=("$@")
bursts="1,8,64"
producers="1,4"
rounds="64"
self_defect=""

setup_error() {
  printf 'measure: setup error: %s\n' "$1" >&2
  if [ -n "${2:-}" ]; then
    printf '%s\n' "$2" >&2
  fi
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --bursts)
      [ "$#" -ge 2 ] || setup_error "--bursts needs a value"
      bursts="$2"; shift 2 ;;
    --producers)
      [ "$#" -ge 2 ] || setup_error "--producers needs a value"
      producers="$2"; shift 2 ;;
    --rounds)
      [ "$#" -ge 2 ] || setup_error "--rounds needs a value"
      rounds="$2"; shift 2 ;;
    --self-defect)
      if [ "$#" -ge 2 ] && [[ "$2" != --* ]]; then
        self_defect="$2"; shift 2
      else
        self_defect="drop-item"; shift
      fi ;;
    --help|-h)
      sed -n '1,26p' "${BASH_SOURCE[0]}"
      exit 0 ;;
    *)
      setup_error "unknown argument: $1" ;;
  esac
done

case "$self_defect" in
  ""|drop-item|bad-id) ;;
  *) setup_error "--self-defect must be drop-item or bad-id, got: $self_defect" ;;
esac

command -v lake >/dev/null 2>&1 ||
  setup_error "lake is not on PATH; run through: nix develop -c bash tests/pinned-lane/measure.sh"
command -v cc >/dev/null 2>&1 ||
  setup_error "cc is not on PATH; run through the repository dev shell"

[ -f lakefile.lean ] || setup_error "lakefile.lean is absent"
[ -f lake-manifest.json ] || setup_error "lake-manifest.json is absent"
[ -f tests/pinned-lane/PinnedLaneMeasure.lean ] || setup_error "tests/pinned-lane/PinnedLaneMeasure.lean is absent"
[ -f tests/pinned-lane/base_cell_ref.c ] || setup_error "tests/pinned-lane/base_cell_ref.c is absent"
[ -f tests/pinned-lane/fixture_payload.c ] || setup_error "tests/pinned-lane/fixture_payload.c is absent"
[ -d .lake/packages ] ||
  setup_error ".lake/packages is absent; unresolved local dependencies" \
    "no fetch, no lake update, no manifest mutation"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

readonly build_watchdog="${LEANIN_PINNED_LANE_BUILD_WATCHDOG:-1800}"
readonly run_watchdog="${LEANIN_PINNED_LANE_MEASURE_WATCHDOG:-300}"

# Existing lake build brings the link response file and the production extern archive up to date. A failure
# here is a setup error, not a measurement.
timeout "$build_watchdog" lake build controls >"$tmp/build.log" 2>&1 ||
  setup_error "the controls executable (and its link response) did not build" "$(tail -n 20 "$tmp/build.log")"

rsp="$repo_root/.lake/build/bin/controls.rsp"
[ -f "$rsp" ] ||
  setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$tmp/link.rsp" ||
  setup_error "could not prepare the link response file from: $rsp"

lean_prefix="$(lake env lean --print-prefix 2>"$tmp/prefix.log")" ||
  setup_error "lake env lean --print-prefix failed" "$(cat "$tmp/prefix.log")"
[ -n "$lean_prefix" ] || setup_error "lake env lean --print-prefix returned nothing"

cc -O2 -fPIC -std=gnu11 -pthread -I"$lean_prefix/include" \
  -c tests/pinned-lane/base_cell_ref.c -o "$tmp/base_cell_ref.o" >"$tmp/cc-base.log" 2>&1 ||
  setup_error "the test-only base reference cell did not compile" "$(tail -n 30 "$tmp/cc-base.log")"
cc -O2 -fPIC -std=gnu11 -pthread -I"$lean_prefix/include" \
  -c tests/pinned-lane/fixture_payload.c -o "$tmp/fixture_payload.o" >"$tmp/cc-payload.log" 2>&1 ||
  setup_error "the counted payload fixture did not compile" "$(tail -n 30 "$tmp/cc-payload.log")"

timeout "$build_watchdog" lake env lean --stdin -c "$tmp/PinnedLaneMeasure.c" \
  <tests/pinned-lane/PinnedLaneMeasure.lean >"$tmp/lean.log" 2>&1 ||
  setup_error "PinnedLaneMeasure.lean did not compile" "$(tail -n 40 "$tmp/lean.log")"
[ -s "$tmp/PinnedLaneMeasure.c" ] ||
  setup_error "PinnedLaneMeasure.lean produced no C output"

timeout "$build_watchdog" lake env leanc -o "$tmp/pinnedLaneMeasure" \
  "$tmp/PinnedLaneMeasure.c" "$tmp/base_cell_ref.o" "$tmp/fixture_payload.o" "@$tmp/link.rsp" \
  >"$tmp/link.log" 2>&1 ||
  setup_error "the measurement driver did not link" "$(tail -n 40 "$tmp/link.log")"
[ -x "$tmp/pinnedLaneMeasure" ] || setup_error "the measurement driver was not produced"

commit="$(git rev-parse HEAD 2>/dev/null || printf 'unknown')"
date_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
host="$(uname -srm 2>/dev/null || printf 'unknown')"
if [ "${#orig_args[@]}" -gt 0 ]; then
  printf -v joined_args '%s ' "${orig_args[@]}"
  command_text="bash tests/pinned-lane/measure.sh ${joined_args% }"
else
  command_text="bash tests/pinned-lane/measure.sh"
fi

driver_args=(
  --bursts "$bursts"
  --producers "$producers"
  --rounds "$rounds"
  --commit "$commit"
  --date "$date_utc"
  --command "$command_text"
  --host "$host"
)
if [ -n "$self_defect" ]; then
  driver_args+=(--self-defect "$self_defect")
fi

set +e
timeout "$run_watchdog" "$tmp/pinnedLaneMeasure" "${driver_args[@]}"
rc=$?
set -e
if [ "$rc" -eq 124 ]; then
  setup_error "measurement watchdog (${run_watchdog}s) expired before all arms completed"
fi
if [ "$rc" -eq 2 ]; then
  exit 2
fi
if [ "$rc" -ne 0 ]; then
  setup_error "measurement driver failed with status $rc"
fi
exit 0

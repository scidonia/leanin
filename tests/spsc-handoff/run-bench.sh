#!/usr/bin/env bash
#
# Paired, interleaved Spsc/Channel/ParkedLane mailbox benchmark. See tests/spsc-handoff/SpscBench.lean.
#
# Builds a temporary driver with `lake env lean --stdin -c` and `lake env leanc`, runs one invocation,
# and prints `spsc-bench|...` records in stable field order. Records are printed, not asserted as a
# speed ratio. Runtime is bounded: default stream rows use 10000 iterations, mailbox rows (ParkedLane
# Home) use 1000, with 5 interleaved repeats at capacities 1 and 64.
#
# Usage, from the repository root:
#   nix develop -c bash tests/spsc-handoff/run-bench.sh
#   nix develop -c bash tests/spsc-handoff/run-bench.sh --iterations 2000 --repeats 3
#   nix develop -c bash tests/spsc-handoff/run-bench.sh --stream-iterations 5000 --mailbox-iterations 200
#   nix develop -c bash tests/spsc-handoff/run-bench.sh --capacities 1,16,64 --repeats 5
#
# Options:
#   --iterations N          set both stream and mailbox iterations
#   --stream-iterations N   stream shape iterations (default 10000)
#   --mailbox-iterations N  mailbox shape iterations (default 1000)
#   --repeats N             interleaved repeats per variant (default 5)
#   --capacities a,b,...    comma-separated capacities (default 1,64)
#   -h, --help              print this usage and exit 0
#
# Exit 0: records printed; exit 1: driver run failed; exit 2: setup/build/link failure.
# Every temporary source, object, executable and log lives under `mktemp -d`.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root" || {
  printf 'spsc-bench: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

usage() {
  sed -n '3,21p' "$0" | sed 's/^# \{0,1\}//'
}

user_args=()
for arg in "$@"; do
  case "$arg" in
  -h | --help)
    usage
    exit 0
    ;;
  *) user_args+=("$arg") ;;
  esac
done

setup_error() {
  printf 'spsc-bench: setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

clean() {
  local s="$1"
  s="${s//|//}"
  s="${s//$'\n'/ }"
  s="${s//$'\r'/ }"
  printf '%s' "$s"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

readonly watchdog="${SPSC_BENCH_WATCHDOG:-300}"
readonly build_watchdog="${SPSC_BENCH_BUILD_WATCHDOG:-1200}"

bounded_build() {
  timeout "$build_watchdog" "$@"
}

bounded_build lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_spsc \
  >"$tmp/build.log" 2>&1 ||
  setup_error "the LeanIn static library or native shims did not build" "$(tail -n 40 "$tmp/build.log")"

bounded_build lake env lean --stdin -c "$tmp/SpscBench.c" <"$repo_root/tests/spsc-handoff/SpscBench.lean" \
  >"$tmp/lean.log" 2>&1 ||
  setup_error "the benchmark driver did not compile" "$(tail -n 50 "$tmp/lean.log")"
[ -s "$tmp/SpscBench.c" ] || setup_error "the benchmark driver produced no C output"

bounded_build lake env leanc -o "$tmp/spsc-bench" "$tmp/SpscBench.c" \
  -L .lake/build/lib -lleanin_LeanIn -lpinned_cell -llane_handoff_spsc -llane_handoff_common -lnetuv -luv \
  >"$tmp/link.log" 2>&1 ||
  setup_error "the benchmark driver did not link" "$(tail -n 30 "$tmp/link.log")"
[ -x "$tmp/spsc-bench" ] || setup_error "the benchmark driver executable was not produced"

commit="${SPSC_BENCH_COMMIT:-$(git rev-parse HEAD 2>/dev/null || printf 'unknown')}"
date_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf 'unknown')"
host="$(uname -srm 2>/dev/null || printf 'unknown')"
loadavg="$(awk '{print $1 "/" $2 "/" $3}' /proc/loadavg 2>/dev/null || printf 'unknown')"
command_label="bash tests/spsc-handoff/run-bench.sh"
if [ "${#user_args[@]}" -gt 0 ]; then
  command_label="$command_label ${user_args[*]}"
fi

set +e
timeout "$watchdog" "$tmp/spsc-bench" \
  --commit "$(clean "$commit")" \
  --date "$(clean "$date_utc")" \
  --command "$(clean "$command_label")" \
  --host "$(clean "$host")" \
  --load "$(clean "$loadavg")" \
  "${user_args[@]}"
status=$?
set -e

if [ "$status" -eq 124 ]; then
  printf 'spsc-bench: setup error: the driver did not finish within %ss\n' "$watchdog" >&2
  exit 2
fi
exit "$status"

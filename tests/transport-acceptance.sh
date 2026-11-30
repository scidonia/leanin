#!/usr/bin/env bash
# Aggregate acceptance for the four carriers: see tests/transport-acceptance.md.
#
#   nix develop -c bash tests/transport-acceptance.sh
#
# Builds the socket executables, then runs each carrier contract fixture with every scenario ID and prints one
# result line per group. The fixtures are manual and loopback-only; this script adds no CI job.
#
# Exit: 0 every group passed; 1 a scenario's own assertion failed; 2 a setup error (missing dev-shell tool, the
# build failed, a fixture reported a setup error, or a group exhausted its watchdog).
set -u -o pipefail

readonly WATCHDOG="${LEANIN_ACCEPTANCE_WATCHDOG:-900}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-1800}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'transport-acceptance: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

setup_error() {
  printf 'transport-acceptance: SETUP ERROR: %s\n' "$1" >&2
  printf '  %s\n' "${2:-}" >&2
  exit 2
}
note() { printf '%s\n' "$*"; }

command -v lake >/dev/null 2>&1 ||
  setup_error "lake is not on PATH" "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is not on PATH" "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh"
command -v openssl >/dev/null 2>&1 ||
  setup_error "openssl is not on PATH" "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# Build the public boundary before any fixture can mistake a missing executable for a failed assertion.
build_log="$tmp/build.log"
timeout "$BUILD_WATCHDOG" lake build tcpClient wsClient wsCheck tlsClient tcpClaim controls \
  >"$build_log" 2>&1
build_rc=$?
if [ "$build_rc" -ne 0 ]; then
  note "transport-acceptance|build|setup-error|exit=$build_rc"
  sed 's/^/  /' "$build_log" >&2
  exit 2
fi
note "transport-acceptance|build|ok"

status=0

# run_group <name> <fixture> <scenario-count> <scenario ids...>
#
# The fixture's own exit status carries the classification: 2 is a setup error (absent or repeated record,
# malformed fixture, missing executable), 1 is the scenario's own assertion, and 0 is a pass. A watchdog expiry
# is a setup error: the group never reported its assertions.
run_group() {
  local name="$1" fixture="$2" expected="$3" log rc
  shift 3
  log="$tmp/$name.log"
  timeout "$WATCHDOG" bash "$fixture" "$@" >"$log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then
    note "transport-acceptance|$name|ok|scenarios=$expected"
    return 0
  fi
  if [ "$rc" -eq 2 ]; then
    note "transport-acceptance|$name|setup-error|exit=2"
    sed 's/^/  /' "$log" >&2
    return 2
  fi
  if [ "$rc" -eq 124 ]; then
    note "transport-acceptance|$name|setup-error|timeout=${WATCHDOG}s"
    sed 's/^/  /' "$log" >&2
    return 2
  fi
  note "transport-acceptance|$name|assertion-failed|exit=$rc"
  sed 's/^/  /' "$log" >&2
  return 1
}

record() {
  local rc="$1"
  if [ "$rc" -eq 2 ]; then
    status=2
  elif [ "$rc" -eq 1 ] && [ "$status" -eq 0 ]; then
    status=1
  fi
}

run_group tcp tests/tcp-client-contract.sh 8 TC1 TC2 TC3 TC4 TC5 TC6 TC7 TC8
record $?
run_group claim tests/tcp-claim-contract.sh 5 C1a C1b C1c C1d C1e
record $?
run_group tls tests/tls-client-contract.sh 12 S1 S2 S3 S4 S5 S6 S7 S8 S9 S10 S11 S12
record $?
run_group websocket tests/websocket-client-contract.sh 11 WS1 WS2 WS3 W1 W2 W3 W4 W5 W6 W7 W8
record $?
run_group runtime tests/service-runtime-contract.sh 3 R1 R2 R3
record $?

case "$status" in
  0) note "transport-acceptance|result|ok|groups=5" ;;
  1) note "transport-acceptance|result|assertion-failed" ;;
  2) note "transport-acceptance|result|setup-error" ;;
esac
exit "$status"

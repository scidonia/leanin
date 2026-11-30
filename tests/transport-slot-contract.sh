#!/usr/bin/env bash
#
# Runtime contract for the one-slot read behind `Transport.recv?`.
#
# The check drives the public boundary — the `controls` executable's
# `--transport-slot-contract` mode — and asserts on the record that boundary
# produced. It uses a harness clock and one carrier: no socket, no live clock,
# no real sleep.
#
# A failure before the scenario's own assertions — the executable did not build
# or run, the baseline header is absent, the record is absent or repeated, a
# field is malformed — is a setup error with exit 2. An assertion that does not
# hold exits 1 with its own text. The watchdog only bounds the invocation; it
# reads no clock towards any relation.
#
# Usage, from the repository root:
#   nix develop -c bash tests/transport-slot-contract.sh

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_WATCHDOG:-300}"

fail() {
  printf '%s\n' "$1" >&2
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

field() {
  printf '%s\n' "$record" | tr '|' '\n' | sed -n "s/^$1=//p"
}

lake build controls >/dev/null 2>&1 ||
  setup_error "the controls executable did not build" "invocation: lake build controls"

out="$(timeout "$watchdog_seconds" ./.lake/build/bin/controls --transport-slot-contract 2>&1)"
status=$?
if [ "$status" -eq 124 ]; then
  setup_error "the slot contract did not finish within ${watchdog_seconds}s" \
    "invocation: ./.lake/build/bin/controls --transport-slot-contract"
fi
[ "$status" -eq 0 ] ||
  setup_error "the slot contract executable exited $status" "output: $out"

case "$out" in
*"controls for the bridge axioms"*) : ;;
*) setup_error "the controls executable did not print its baseline header" \
  "stdout began: $(printf '%s' "$out" | head -c 200)" ;;
esac

records="$(printf '%s\n' "$out" | grep -c '^transportSlot|')"
[ "$records" -eq 1 ] ||
  setup_error "expected exactly one transportSlot record, found $records" \
    "output: $out"

record="$(printf '%s\n' "$out" | grep '^transportSlot|' | head -1)"

for name in publishWakes stopStopped stopKept deadlineExpired deadlineKept bounded closeDrains closedSecond; do
  value="$(field "$name")"
  [ "$value" = true ] ||
    fail "transport-slot-contract: $name=$value, expected true" "record: $record"
done

count="$(field readyCount)"
case "$count" in
'' | *[!0-9]*) setup_error "readyCount is absent or not a natural number" "record: $record" ;;
esac
# The affirmative control for the bound: the 64 cancelled waits did register.
[ "$count" -ge 1 ] ||
  fail "transport-slot-contract: no readiness registration was retained (readyCount=0); the bound is vacuous" \
    "record: $record"
[ "$count" -le 2 ] ||
  fail "transport-slot-contract: repeated cancelled waits retained $count readiness registrations, expected at most 2" \
    "record: $record"

printf 'transport-slot-contract|ok|readyCount=%s\n' "$count"

#!/usr/bin/env bash
#
# Cross-carrier cancellation owner-action contract: a non-owner carrier's public `Pinned.cancelShared` request
# is taken from the target owner's pinned lane, and the action reaches that owner. See
# tests/cancel-shared-owner-contract.md.
#
# Select the scenario, from the repository root:
#   nix develop -c bash tests/cancel-shared-owner-contract.sh CS1
#
# The shell drives `lake exe controls --cancel-shared CS1`, which runs one public pinned group route on a
# metered two-carrier executor. Both connections are local loopback and the clock is the fixture's fake one;
# no network service, language model or live clock participates.
#
# Exit status: 0 the scenario and its controls hold; 1 the scenario's own Then does not hold; 2 a setup
# condition before the assertion — the executable did not build or run, the route did not start, the two worker
# roles did not materialise, or a staged control value is not the one the fixture records.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  return 1
}

field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
}

record_fields() {
  printf '%s' "$1" | awk -F'|' '{
    for (i = 1; i <= NF; i++) { split($i, a, "="); printf "%s%s", (i > 1 ? " " : ""), a[1] }
    printf "\n"
  }'
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

scenario="${1:-CS1}"
case "$scenario" in
  CS1) ;;
  *) setup_error "unknown scenario '$scenario'; select CS1" ;;
esac

out=""
run_case() {
  local status=0
  out="$(timeout "${CS_WATCHDOG:-300}" lake exe controls --cancel-shared CS1 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "CS1: the control did not finish within ${CS_WATCHDOG:-300}s" "$out"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "CS1: controls exited $status before the scenario's assertion" "$out"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<<"$out"; then
    setup_error "CS1: the controls executable did not print its baseline header" "$out"
  fi
}

run_case

n="$(grep -c '^cs|scenario=CS1|.*|beforeTaken=' <<<"$out" || true)"
if [ "$n" -eq 0 ]; then
  setup_error "CS1 produced no complete owner-lane record; the run never reached its assertion" "$out"
fi
if [ "$n" -ne 1 ]; then
  setup_error "CS1 produced $n complete owner-lane records, not exactly one" "$out"
fi
rec="$(grep '^cs|scenario=CS1|.*|beforeTaken=' <<<"$out" | head -n 1)"

fields="$(record_fields "${rec#cs|}")"
if [ "$fields" != "scenario ownerWorker requestWorker firstCancelResult childOutcome beforeTaken afterTaken" ]; then
  setup_error "CS1 record fields are [$fields], not the staged order" "record=[$rec]"
fi

owner="$(field "$rec" ownerWorker)"
request="$(field "$rec" requestWorker)"
first="$(field "$rec" firstCancelResult)"
child="$(field "$rec" childOutcome)"
before="$(field "$rec" beforeTaken)"
after="$(field "$rec" afterTaken)"

if ! is_nat "$owner" || ! is_nat "$request"; then
  setup_error "CS1 worker controls are not numeric" "record=[$rec]"
fi
IFS=',' read -r -a before_arr <<<"$before"
IFS=',' read -r -a after_arr <<<"$after"
for v in "${before_arr[@]}" "${after_arr[@]}"; do
  if ! is_nat "$v"; then
    setup_error "CS1 pinnedTaken list is not numeric" "record=[$rec]"
  fi
done
if [ "${#before_arr[@]}" -ne "${#after_arr[@]}" ]; then
  setup_error "CS1 pinnedTaken lists differ in length" "record=[$rec]"
fi
if [ "$owner" -ge "${#before_arr[@]}" ]; then
  setup_error "CS1 ownerWorker $owner is outside the pinnedTaken list" "record=[$rec]"
fi

if [ "$owner" = "$request" ]; then
  setup_error "CS1 ownerWorker and requestWorker are both $owner; the request was not foreign" "record=[$rec]"
fi
if [ "$owner" != "0" ] || [ "$request" != "1" ]; then
  setup_error "CS1 worker controls owner=$owner request=$request, not the staged 0/1" "record=[$rec]"
fi
if [ "$first" != "ok" ]; then
  setup_error "CS1 firstCancelResult is $first, not .ok" "record=[$rec]"
fi
if [ "$child" != "error" ]; then
  setup_error "CS1 childOutcome is $child, not the caller's cancellation error" "record=[$rec]"
fi

b="${before_arr[$owner]}"
a="${after_arr[$owner]}"
delta=$((a - b))
case "$delta" in
  0)
    printf 'CS1 Then failed — ownerActionDelta=0: the cancellation was not taken from worker %s'"'"'s pinned lane\n' "$owner" >&2
    exit 1
    ;;
  1) ;;
  *)
    setup_error "CS1 ownerActionDelta is $delta, neither the pre-fix 0 nor the fixed 1" "record=[$rec]"
    ;;
esac

printf 'CS1 Then holds — ownerActionDelta=1 from worker %s'"'"'s pinned lane, requester worker %s, .ok observed, detached child outcome error\n' \
  "$owner" "$request"

#!/usr/bin/env bash
#
# Service-affinity contract: one local service handler keeps its post-await continuation on the carrier its
# first step fired on.
#
# The check drives the public boundary — the `controls` executable's
# `--service-affinity-contract SA1` mode — and asserts on the records that
# boundary produced in one process. The scenario uses runtime carriers, executor
# items and one-shot events only: no live clock, no network, no model call.
#
# A failure before the scenario's own assertions — the executable did not build
# or run, the baseline header is absent, a record is absent or repeated, a field
# is empty or malformed — is a setup error with exit 2. An assertion that does
# not hold exits 1 with its own text. The watchdog only bounds the invocation; it
# reads no clock towards any relation.
#
# Usage, from the repository root:
#   nix develop -c bash tests/service-affinity-contract.sh SA1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_WATCHDOG:-300}"
failures=0
out=""
record=""

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  return 1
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

# is_nat <value> <field> <label>: a field the scenario compares must be a natural number.
is_nat() {
  case "$1" in
  '' | *[!0-9]*) setup_error "the $3 record's $2 is not a natural number: '$1'" "record: $record" ;;
  esac
}

# expect <field> <value> <what>
expect() {
  local got
  got="$(field "$1")"
  if [ "$got" != "$2" ]; then
    fail "$3: $1=$got, expected $2" "record: $record"
    return 1
  fi
  return 0
}

# one_arm <label>: set `record` to this arm's single record, or fail as setup if it is absent or repeated.
one_arm() {
  local label="$1" matching count
  matching="$(printf '%s\n' "$out" | grep "^serviceAffinity|arm=$label|" || true)"
  count="$(printf '%s\n' "$matching" | grep -c . || true)"
  [ "$count" -eq 1 ] ||
    setup_error "expected exactly one $label record, found $count" "output: $out"
  record="$(printf '%s\n' "$matching" | head -1)"
}

# run_mode <id> <record prefix>
run_mode() {
  local id="$1" prefix="$2" status records
  lake build controls >/dev/null 2>&1 ||
    setup_error "the controls executable did not build" "invocation: lake build controls"
  out="$(timeout "$watchdog_seconds" ./.lake/build/bin/controls --service-affinity-contract "$id" 2>&1)"
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "the service affinity contract $id did not finish within ${watchdog_seconds}s" \
      "invocation: ./.lake/build/bin/controls --service-affinity-contract $id"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "the service affinity contract $id exited $status" "output: $out"
  case "$out" in
  *"controls for the bridge axioms"*) : ;;
  *) setup_error "the controls executable did not print its baseline header" \
       "stdout began: $(printf '%s' "$out" | head -c 200)" ;;
  esac
  records="$(printf '%s\n' "$out" | grep -c "^$prefix|" || true)"
  [ "$records" -eq 3 ] ||
    setup_error "expected exactly three $prefix records, found $records" "output: $out"
}

sa1() {
  run_mode SA1 serviceAffinity
  local ok=0 actors actor_count w0 w1 label before after flag published faults outstanding
  actors="$(printf '%s\n' "$out" | grep '^serviceAffinityActors|' || true)"
  actor_count="$(printf '%s\n' "$actors" | grep -c . || true)"
  [ "$actor_count" -eq 1 ] ||
    setup_error "expected exactly one serviceAffinityActors record, found $actor_count" "output: $out"
  record="$actors"
  w0="$(field worker0Index)"
  w1="$(field worker1Index)"
  is_nat "$w0" worker0Index actors
  is_nat "$w1" worker1Index actors
  [ "$w0" -ne "$w1" ] ||
    setup_error "the two started carriers share worker index $w0" "record: $record"

  for label in candidate baseline foreign; do
    one_arm "$label"
    before="$(field beforeWorker)"
    after="$(field afterWorker)"
    is_nat "$before" beforeWorker "$label"
    is_nat "$after" afterWorker "$label"
    [ "$before" = "$w0" ] || [ "$before" = "$w1" ] ||
      setup_error "the $label record's beforeWorker=$before is not a started carrier" "record: $record"
    [ "$after" = "$w0" ] || [ "$after" = "$w1" ] ||
      setup_error "the $label record's afterWorker=$after is not a started carrier" "record: $record"

    flag="$(field continuationOnHandlerCarrier)"
    if [ "$after" -eq "$before" ]; then
      [ "$flag" = "true" ] ||
        setup_error "the $label record's continuationOnHandlerCarrier=$flag contradicts beforeWorker=$before afterWorker=$after" \
          "record: $record"
    else
      [ "$flag" = "false" ] ||
        setup_error "the $label record's continuationOnHandlerCarrier=$flag contradicts beforeWorker=$before afterWorker=$after" \
          "record: $record"
    fi

    if [ "$label" = "candidate" ] && [ "$after" -ne "$before" ]; then
      fail "SA1 Then: candidate afterWorker=$after, beforeWorker=$before: the post-await continuation did not return to the handler's carrier" \
        "record: $record"
      ok=1
    fi
    if [ "$label" != "candidate" ] && [ "$after" -eq "$before" ]; then
      fail "SA1 control: $label afterWorker=$after, beforeWorker=$before: the shared-resume arm resumed on the handler's carrier" \
        "record: $record"
      ok=1
    fi

    published="$(field published)"
    faults="$(field faults)"
    outstanding="$(field outstanding)"
    expect published "[7]" "SA1 Then: $label published the handler's answer" || ok=1
    expect faults "0" "SA1 Then: $label reported no fault" || ok=1
    expect outstanding "0" "SA1 Then: $label drained with nothing outstanding" || ok=1
  done

  [ "$ok" -eq 0 ] && printf 'service-affinity-contract|SA1|ok|candidate beforeWorker=%s afterWorker=%s\n' \
    "$(printf '%s\n' "$out" | grep '^serviceAffinity|arm=candidate|' | head -1 | tr '|' '\n' | sed -n 's/^beforeWorker=//p')" \
    "$(printf '%s\n' "$out" | grep '^serviceAffinity|arm=candidate|' | head -1 | tr '|' '\n' | sed -n 's/^afterWorker=//p')"
  return "$ok"
}

for id in "$@"; do
  case "$id" in
  SA1) sa1 || failures=$((failures + 1)) ;;
  *) setup_error "unknown scenario: $id" "expected SA1" ;;
  esac
done

[ "$failures" -eq 0 ] || exit 1
exit 0

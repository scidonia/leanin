#!/usr/bin/env bash
#
# Runtime contract for the closeable channel, the outstanding-work wait, and the reader lifecycle.
#
# The check drives the public boundary — the `controls` executable's
# `--service-runtime-contract R1|R2|R3` modes — and asserts on the record that
# boundary produced. R1 and R3 use no clock; R2 uses a harness clock and
# promises: no live clock, no real sleep, no network.
#
# A failure before the scenario's own assertions — the executable did not build
# or run, the baseline header is absent, the record is absent or repeated, a
# field is empty or malformed — is a setup error with exit 2. An assertion that
# does not hold exits 1 with its own text. The watchdog only bounds the
# invocation; it reads no clock towards any relation.
#
# Usage, from the repository root:
#   nix develop -c bash tests/service-runtime-contract.sh R1
#   nix develop -c bash tests/service-runtime-contract.sh R2
#   nix develop -c bash tests/service-runtime-contract.sh R3

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_WATCHDOG:-300}"
failures=0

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

# run_mode <id> <record prefix>
run_mode() {
  local id="$1" prefix="$2" out status records
  lake build controls >/dev/null 2>&1 ||
    setup_error "the controls executable did not build" "invocation: lake build controls"
  out="$(timeout "$watchdog_seconds" ./.lake/build/bin/controls --service-runtime-contract "$id" 2>&1)"
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "the service runtime contract $id did not finish within ${watchdog_seconds}s" \
      "invocation: ./.lake/build/bin/controls --service-runtime-contract $id"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "the service runtime contract $id exited $status" "output: $out"
  case "$out" in
  *"controls for the bridge axioms"*) : ;;
  *) setup_error "the controls executable did not print its baseline header" \
       "stdout began: $(printf '%s' "$out" | head -c 200)" ;;
  esac
  records="$(printf '%s\n' "$out" | grep -c "^$prefix|")"
  [ "$records" -eq 1 ] ||
    setup_error "expected exactly one $prefix record, found $records" "output: $out"
  record="$(printf '%s\n' "$out" | grep "^$prefix|" | head -1)"
}

r1() {
  run_mode R1 serviceChannel
  local ok=0
  expect acceptedCount 2 "R1 Then: accepted sends" || ok=1
  # Queued values stay readable after close: the drained list is exactly the accepted values.
  if [ "$(field drained)" != "$(field acceptedValues)" ] || [ "$(field drained)" = "" ]; then
    fail "R1 Then: the drained values are not the accepted values" \
      "acceptedValues=$(field acceptedValues) drained=$(field drained)" "record: $record"
    ok=1
  fi
  # The affirmative control that the parked-sender detector sees one while it is parked.
  expect parkedBeforeClose 2 "R1 Given: senders parked before the close" || ok=1
  expect noSenderParked true "R1 Then: every sender finished" || ok=1
  expect closedSenders 2 "R1 Then: parked senders were refused with closed" || ok=1
  expect valuesMatch true "R1 Then: drained values equal accepted values" || ok=1
  expect drainClosed true "R1 Then: drain ends in closed" || ok=1
  expect secondClose true "R1 Then: close is idempotent" || ok=1
  expect sendAfterClose closed "R1 Then: a send after close is refused" || ok=1
  expect nothingEnqueuedAfterClose true "R1 Then: the refused send enqueued nothing" || ok=1
  expect ctlOpen value "R1 control: an open channel returns a value" || ok=1
  expect ctlClosed closed "R1 Then: a drained closed channel reports closed" || ok=1
  expect ctlSendAfter closed "R1 Then: a closed channel refuses trySend" || ok=1
  expect fifo '[1,2,3]' "R1 Then: one sender's values arrive in FIFO order" || ok=1
  expect fifoClosed true "R1 Then: the FIFO channel reports closed after its values" || ok=1
  [ "$ok" -eq 0 ] && printf 'service-runtime-contract|R1|ok|accepted=%s|drained=%s|fifo=%s\n' \
    "$(field acceptedCount)" "$(field drained)" "$(field fifo)"
  return "$ok"
}

r2() {
  run_mode R2 serviceReader
  local ok=0 name
  for name in stopStopped stopBound stopKept readerAliveAfterStop deadlineExpired deadlineBound \
              deadlineKept readerAliveBeforeClose readerCompleted readerRetired; do
    expect "$name" true "R2 Then: $name" || ok=1
  done
  [ "$ok" -eq 0 ] && printf 'service-runtime-contract|R2|ok|stopBound=%s|deadlineBound=%s|readerRetired=%s\n' \
    "$(field stopBound)" "$(field deadlineBound)" "$(field readerRetired)"
  return "$ok"
}

r3() {
  run_mode R3 serviceWait
  local ok=0 name
  for name in zeroWait waitBlockedWhileOutstanding waitReturned drainedMatch; do
    expect "$name" true "R3 Then: $name" || ok=1
  done
  expect allFinished 3 "R3 Then: successful handlers finished" || ok=1
  expect failureCounted 1 "R3 Then: the failed handler was counted out" || ok=1
  expect pendingAfter 0 "R3 Then: nothing outstanding after wait" || ok=1
  expect pendingAtReturn 0 "R3 Then: the count at wait's return is zero" || ok=1
  expect drained '[100,101,102]' "R3 Then: the drain returns the published values" || ok=1
  expect overdone refused "R3 Then: done with nothing outstanding is refused" || ok=1
  expect normalDone accepted "R3 control: a matched done is accepted" || ok=1
  [ "$ok" -eq 0 ] && printf 'service-runtime-contract|R3|ok|drained=%s|allFinished=%s|failureCounted=%s\n' \
    "$(field drained)" "$(field allFinished)" "$(field failureCounted)"
  return "$ok"
}

for id in "$@"; do
  case "$id" in
    R1) r1 || failures=$((failures + 1)) ;;
    R2) r2 || failures=$((failures + 1)) ;;
    R3) r3 || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected R1, R2 or R3" ;;
  esac
done

[ "$failures" -eq 0 ] || exit 1
exit 0

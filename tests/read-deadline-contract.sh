#!/usr/bin/env bash
#
# Behaviour check for the read-deadline byte loss: a stall sweep that fires while a read is parked must not
# drop the bytes that read would have returned.
#
# The check drives the public boundary — the `controls` executable — and asserts on the records that boundary
# produced. The order inside the executable is scripted through the driver's public entry points: expire the
# stall, run the driver once to deliver the read's completion, then read again. Nothing here decides the
# scenario by socket timing or an elapsed measurement.
#
# A failure before the scenario's own assertion — the executable did not run, the library did not build, a
# record is absent, repeated or malformed, the scripted expiry did not happen, or the detector's own
# affirmative control does not hold — is a setup error with exit 2. The scenario assertion exits 1 with its own
# text, so the two are never confused. The watchdog below only bounds the invocation so a wait that never
# returns cannot hang the command; a bound expiry is a defect of the invocation, never a scenario result.
#
# Usage, from the repository root:
#   nix develop -c bash tests/read-deadline-contract.sh T7

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_WATCHDOG:-300}"

# The bytes the peer sends and closes with. Both runs read one byte, then read the rest; the assertion binds
# the rest to this same payload, which the fixture and the executable both receive.
readonly payload="read-deadline-bytes"
readonly expected_head="${payload:0:1}"
readonly expected_rest="${payload:1}"

port_file=""
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; fi
  if [ -n "$port_file" ]; then rm -f "$port_file"; fi
}
trap cleanup EXIT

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

bounded() {
  timeout "$watchdog_seconds" "$@"
}

check_status() {
  local check="$1" status="$2"
  shift 2
  [ "$status" -eq 0 ] && return 0
  if [ "$status" -eq 124 ]; then
    setup_error "$check: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
      "invocation: $*" \
      "no record was read, so nothing is asserted either way"
  fi
  setup_error "$check: invocation exited $status" "invocation: $*"
}

require_header() {
  case "$1" in
  *"controls for the bridge axioms"*) : ;;
  *) setup_error "the control executable did not print its baseline header" \
    "stdout began: $(printf '%s' "$1" | head -c 200)" ;;
  esac
}

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — the record's single nonempty `key` value; nonzero when absent, repeated or empty.
field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

# record_is <record> <field>... — exactly the named `key=value` fields, in that order, each nonempty once.
record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

# read_ok <record> <run> <expected-rest> <expected-expired> — the detector both runs go through. The first byte
# the run consumed, the bytes it read afterwards, whether its deadline won, and the raw registry's live count
# are each bound to their own named field. A near miss that keeps the expected tokens — a recorded end of
# stream, a short or long remainder, the wrong outcome flag, a stranded registration — fails.
read_ok() {
  local rec="$1" want_run="$2" want_rest="$3" want_expired="$4"
  local run head rest expired registry
  record_is "$rec" run head rest expired registry || return 1
  run="$(field run "$rec")" || return 1
  head="$(field head "$rec")" || return 1
  rest="$(field rest "$rec")" || return 1
  expired="$(field expired "$rec")" || return 1
  registry="$(field registry "$rec")" || return 1
  [ "$run" = "$want_run" ] || return 1
  [ "$head" = "$expected_head" ] || return 1
  [ "$rest" = "$want_rest" ] || return 1
  [ "$expired" = "$want_expired" ] || return 1
  [ "$registry" = "0" ]
}

# --- T7 — a sweep that fires while a read is parked does not drop the read's bytes ——————————————————————————
check_t7() {
  local port out status rec
  local -a records=()
  local -a control=()
  local -a expiry=()
  local ctrl_rec exp_rec near

  # A local peer: two connections, each sent the payload and closed. No external network and no echo.
  port_file="$(mktemp)"
  python3 -u -c '
import socket, sys
payload = sys.argv[1].encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(4)
print(s.getsockname()[1], flush=True)
for _ in range(2):
    c, _ = s.accept()
    c.sendall(payload)
    c.close()
s.close()
' "$payload" >"$port_file" 2>&1 &
  server_pid=$!
  port=""
  for _ in $(seq 1 100); do
    if [ -s "$port_file" ]; then
      port="$(head -n 1 "$port_file")"
      break
    fi
    sleep 0.05
  done
  [ -n "$port" ] || setup_error "the local peer did not report its port"

  out="$(bounded lake exe controls --runtime-read-deadline --port "$port" --payload "$payload")"
  status=$?
  check_status T7 "$status" "lake exe controls --runtime-read-deadline --port $port --payload $payload"
  require_header "$out"

  mapfile -t records < <(grep '^readDeadline|' <<<"$out" || true)
  [ "${#records[@]}" -eq 2 ] ||
    setup_error "T7: the read-deadline records are missing or repeated" \
      "expected exactly two readDeadline| records from --runtime-read-deadline, saw ${#records[@]}" \
      "an absent or repeated record is a setup failure, not a scenario result"
  for rec in "${records[@]}"; do
    case "$rec" in
    'readDeadline|run=control|'*) control+=("$rec") ;;
    'readDeadline|run=expiry|'*) expiry+=("$rec") ;;
    *) setup_error "T7: a read-deadline record names neither run" "record: [$rec]" ;;
    esac
  done
  [ "${#control[@]}" -eq 1 ] && [ "${#expiry[@]}" -eq 1 ] ||
    setup_error "T7: the control and expiry records are not each present once" \
      "records: ${records[*]}"

  ctrl_rec="${control[0]#readDeadline|}"
  exp_rec="${expiry[0]#readDeadline|}"

  record_is "$ctrl_rec" run head rest expired registry ||
    setup_error "T7: the control record is not the fixture's shape" \
      "expected exactly run/head/rest/expired/registry with nonempty values: [$ctrl_rec]"
  record_is "$exp_rec" run head rest expired registry ||
    setup_error "T7: the expiry record is not the fixture's shape" \
      "expected exactly run/head/rest/expired/registry with nonempty values: [$exp_rec]"

  # The detector's own control, from the record syntax and the expectation alone.
  read_ok "run=control|head=$expected_head|rest=$expected_rest|expired=false|registry=0" \
    control "$expected_rest" false ||
    setup_error "T7: the read-deadline detector rejected a well-formed record" \
      "the detector's own control, not the T7 Then"
  for near in \
    "run=control|head=$expected_head|rest=end|expired=false|registry=0" \
    "run=control|head=$expected_head|rest=${expected_rest}x|expired=false|registry=0" \
    "run=control|head=$expected_head|rest=${expected_rest%?}|expired=false|registry=0" \
    "run=control|head=$expected_head|rest=$expected_rest|expired=true|registry=0" \
    "run=control|head=$expected_head|rest=$expected_rest|expired=false|registry=1" \
    "run=expiry|head=$expected_head|rest=$expected_rest|expired=false|registry=0" \
    "run=control|head=$expected_head|rest=$expected_rest|expired=false" \
    "run=control|head=$expected_head|rest=$expected_rest|rest=$expected_rest|expired=false|registry=0" \
    "run=control|head=x|rest=$expected_rest|expired=false|registry=0" \
    "run=control|head=$expected_head|rest=|expired=false|registry=0"; do
    if read_ok "$near" control "$expected_rest" false; then
      setup_error "T7: the read-deadline detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the T7 Then"
    fi
  done
  printf 'T7 control: the detector rejected an end of stream, a remainder with a byte added, a remainder with a byte removed, the wrong expiry flag, a stranded registration, the wrong run, a missing field, a repeated field, the wrong first byte and an empty remainder\n'

  # The affirmative control is a precondition of reading the expiry run: the same reads without an expiry must
  # return the bytes. A false control is a fixture or script failure, not T7's Then.
  [ "$(field expired "$ctrl_rec")" = "false" ] ||
    setup_error "T7: the control run recorded an expiry" \
      "record: [$ctrl_rec]" \
      "the control's stall deadline is far beyond the run, so a sweep here is a fixture or script failure"
  read_ok "$ctrl_rec" control "$expected_rest" false ||
    setup_error "T7: the affirmative control did not read the payload normally" \
      "record: [$ctrl_rec]" \
      "expected head=$expected_head rest=$expected_rest expired=false registry=0" \
      "a control that cannot read the bytes says nothing about the expiring run"

  # The scripted expiry must have happened before the assertion is read.
  [ "$(field expired "$exp_rec")" = "true" ] ||
    setup_error "T7: the scripted stall did not expire" \
      "record: [$exp_rec]" \
      "the run submits a read whose deadline is already due and drives the sweep; a false flag means that step did not happen"

  read_ok "$exp_rec" expiry "$expected_rest" true || {
    local head rest damaged
    head="$(field head "$exp_rec" || true)"
    rest="$(field rest "$exp_rec" || true)"
    damaged="$(field registry "$exp_rec" || true)"
    fail "T7 Then: the bytes that were parked under the expiring read were not there for the next read" \
      "head=$head (expected $expected_head: the same first byte the control consumed)" \
      "rest=${rest:-<empty>} (expected $expected_rest: the bytes the read had in flight)" \
      "registry=${damaged:-<absent>} (expected 0: the sweep took the registration, it did not strand it)" \
      "record: [$exp_rec]"
  }

  printf 'T7 ok: control rest=%s and expiry rest=%s with expired=true, registry=0 — the read that lost its deadline kept its bytes\n' \
    "$expected_rest" "$expected_rest"
}

case "${1:-}" in
T7) check_t7 ;;
*)
  printf 'usage: bash tests/read-deadline-contract.sh T7\n' >&2
  exit 2
  ;;
esac

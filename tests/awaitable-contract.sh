#!/usr/bin/env bash
#
# Awaitable channel receives, sends, spawn-and-join and mixed racing in compiled machines. See
# tests/awaitable-contract.md.
#
# Twelve scenarios. The compiled `async def` probe machines are run by the public `awaitcontrols` executable
# as the root computation of `Runtime.runVirtual` against a fresh single-carrier executor and a fresh
# in-memory harness clock, and the shell binds each compared value to the record's named field. Nothing here
# reads a channel representation or a machine's internal state: every observation is a delivered result
# outcome.
#
#   AC1  an un-ascribed qualified receive binds RecvResult Nat from the threaded channel parameter and
#        delivers the sent payload after a second suspension; the ascribed receive and the namespace-open
#        un-ascribed send run in the same invocation as controls
#   AC2  an un-ascribed qualified send binds SendResult after a second suspension and reports the commit; the
#        ascribed send and the namespace-open un-ascribed receive run in the same invocation as controls
#   AJ1  an un-ascribed spawn-and-join carries the spawned machine's result type through the join and
#        delivers the callee's success and error payloads after a second suspension; the ascribed join runs
#        in the same invocation as control
#   AR1  the timer wins a mixed channel-or-timer race through one shared first-wins cell, and closing the
#        channel settles the still-parked losing receive wrapper's outcome .closed
#   AR2  after the timer wins the same race, a message sent to the channel is consumed by the still-parked
#        losing receive wrapper and appears in its own joined outcome while the winner stays timed
#   AA1  a foreign thread's trySend completes a machine parked on an awaited typed receive and the
#        continuation runs on the serving carrier thread, never on the completing thread
#   AA2  a foreign thread's close settles the parked awaited receive .closed and the continuation still
#        runs on the serving carrier thread, never on the completing thread
#   AA3  cancelling a parked awaited receive's handle does not withdraw the wait: the body is still served
#        the message and completes, the handle cell keeps the cancellation value first-wins, and tryRecv
#        after the serve finds the channel empty
#   SE1  a two-branch select! over an empty channel receive and a one-tick timer selects the timer, sends the
#        payload after the winner, and the still-parked losing receive consumes it
#   SE2  a two-branch select! over a preloaded channel receive and a timer selects the channel with the
#        received payload, and the losing timer stays live and completes when the harness clock advances
#   SE3  a three-branch select! over channel receive, timer and a nested async def machine application,
#        consumed from a compiled machine body through the ascribed awaitOp route, selects the timer and
#        leaves the channel and machine losers live with each branch's own value type rendered
#   SE4  cancelling a task parked inside a select! settles its handle cell with the cancellation value
#        first-wins while both losers stay live: the channel loser consumes a later message and the timer
#        loser fires on the harness clock advance
#
# Usage, from the repository root:
#   nix develop -c bash tests/awaitable-contract.sh AC1
#
# Exit 2 is a setup failure: the target did not build, the executable did not run or exited nonzero, a record
# is missing, repeated or malformed, a checker control was insensitive, or the watchdog expired. Exit 1 is a
# scenario's own Then failing. Exit 0 is every assertion of the selected scenario holding.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'awaitable-contract: setup failure: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'awaitable-contract: setup failure: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly label="$scenario"
readonly watchdog="${LEANIN_AWAITABLE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_AWAITABLE_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  AC1 | AC2 | AJ1 | AR1 | AR2 | AA1 | AA2 | AA3 | SE1 | SE2 | SE3 | SE4) ;;
  *)
    printf 'usage: %s AC1|AC2|AJ1|AR1|AR2|AA1|AA2|AA3|SE1|SE2|SE3|SE4\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'awaitable-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# tokens <record> — the `|`-separated fields of a record, one per line.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <record> <key> — the record's single nonempty `key=` value; exits nonzero when absent or repeated.
field() {
  local key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(tokens "$1")
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

line_count() {
  if [ -z "$1" ]; then printf '0'; else printf '%s\n' "$1" | grep -c '^'; fi
}

# records <file> <tag> — every record line the file carries under that tag, whatever its field order.
records() {
  grep -E "^$2\|" "$1" || true
}

single_tag_row() {
  local file="$1" tag="$2" found n
  found="$(records "$file" "$tag")"
  n="$(line_count "$found")"
  [ "$n" -eq 1 ] ||
    setup_error "$tag: expected exactly one record (found $n)" "file: $file"
  printf '%s' "$found"
}

# record_shape_is <record> <tag> <key>... — true when the record is the tag followed by exactly the named
# `key=value` fields, in any order, each nonempty and appearing once.
record_shape_is() {
  local rec="$1" tag="$2"
  shift 2
  local want=("$@") tok key n=0 i found
  while IFS= read -r tok; do
    if [ "$n" -eq 0 ]; then
      [ "$tok" = "$tag" ] || return 1
      n=$((n + 1))
      continue
    fi
    key="${tok%%=*}"
    [ "$key" != "$tok" ] || return 1
    [ -n "${tok#"$key="}" ] || return 1
    found=0
    for i in "${!want[@]}"; do
      if [ "${want[$i]}" = "$key" ]; then
        found=$((found + 1))
        unset 'want[i]'
      fi
    done
    [ "$found" -eq 1 ] || return 1
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "${#want[@]}" -eq 0 ]
}

permute_row() {
  printf '%s' "$1" | awk -F'|' '{ printf "%s", $1; for (i = NF; i >= 2; i--) printf "|%s", $i; printf "\n" }'
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f LeanIn/Test/AwaitControl.lean ]] || setup_error "LeanIn/Test/AwaitControl.lean is absent"
[[ -f LeanIn/Exe/AwaitControls.lean ]] || setup_error "LeanIn/Exe/AwaitControls.lean is absent"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

out="$tmp/awaitcontrols.out"

build_and_run() {
  local mode="$1" status
  if ! bounded_build lake build awaitcontrols >"$tmp/build.log" 2>&1; then
    setup_error "the awaitcontrols executable did not build" "$(tail -n 30 "$tmp/build.log")"
  fi
  timeout "$watchdog" lake exe awaitcontrols "$mode" >"$out" 2>&1
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the invocation did not finish within ${watchdog}s — a bounded wait, not a check result" \
      "output: $(tail -n 20 "$out")"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: awaitcontrols exited $status" "output: $(tail -n 20 "$out")"
  fi
}

failures=()
record_failure() {
  failures+=("$1")
}

# capture_check <checker> [args…] — run a checker against a control record set with a fresh failure list;
# returns 0 when the checker recorded nothing. The real run's failures are left untouched.
capture_check() {
  local saved=("${failures[@]}")
  failures=()
  "$@" >/dev/null
  local count="${#failures[@]}"
  failures=("${saved[@]}")
  [ "$count" -eq 0 ]
}

report_failures() {
  if [ "${#failures[@]}" -gt 0 ]; then
    local failure
    for failure in "${failures[@]}"; do
      printf 'awaitable-contract: %s assertion failed: %s\n' "$label" "$failure"
    done
    exit 1
  fi
  printf 'awaitable-contract|%s|ok\n' "$label"
  return 0
}

# check_ac1_rows <file> — the AC1 Then against the record in <file>.
check_ac1_rows() {
  local file="$1" row payload unasc ascribed send
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload unascRecv ascribedRecv typedSend ||
    setup_error "AC1: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|unascRecv|ascribedRecv|typedSend with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "AC1: the record has no single nonempty payload field" "record: [$row]"
  unasc="$(field "$row" unascRecv)" || setup_error "AC1: the record has no single nonempty unascRecv field" "record: [$row]"
  ascribed="$(field "$row" ascribedRecv)" || setup_error "AC1: the record has no single nonempty ascribedRecv field" "record: [$row]"
  send="$(field "$row" typedSend)" || setup_error "AC1: the record has no single nonempty typedSend field" "record: [$row]"
  [ "$(field "$row" scenario)" = "AC1" ] ||
    setup_error "AC1: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "AC1: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "AC1: the record's payload was '$payload', expected '41'"
  [ "$unasc" = "value:$payload" ] ||
    record_failure "AC1: the un-ascribed receive delivered '$unasc', expected 'value:$payload' (the record's own payload)"
  [ "$ascribed" = "value:$payload" ] ||
    record_failure "AC1: the ascribed receive control delivered '$ascribed', expected 'value:$payload' (the record's own payload)"
  [ "$send" = "sent" ] ||
    record_failure "AC1: the un-ascribed typed send reported '$send', expected 'sent'"
}

# check_aj1_rows <file> — the AJ1 Then against the record in <file>.
check_aj1_rows() {
  local file="$1" row payload unasc error ascribed
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload unascJoin errorJoin ascribedJoin ||
    setup_error "AJ1: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|unascJoin|errorJoin|ascribedJoin with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "AJ1: the record has no single nonempty payload field" "record: [$row]"
  unasc="$(field "$row" unascJoin)" || setup_error "AJ1: the record has no single nonempty unascJoin field" "record: [$row]"
  error="$(field "$row" errorJoin)" || setup_error "AJ1: the record has no single nonempty errorJoin field" "record: [$row]"
  ascribed="$(field "$row" ascribedJoin)" || setup_error "AJ1: the record has no single nonempty ascribedJoin field" "record: [$row]"
  [ "$(field "$row" scenario)" = "AJ1" ] ||
    setup_error "AJ1: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "AJ1: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "AJ1: the record's payload was '$payload', expected '41'"
  [ "$unasc" = "ok:$payload" ] ||
    record_failure "AJ1: the un-ascribed join delivered '$unasc', expected 'ok:$payload' (the record's own payload)"
  [ "$error" = "error:aj1-callee-failed-$payload" ] ||
    record_failure "AJ1: the failing-callee join delivered '$error', expected 'error:aj1-callee-failed-$payload' (the record's own payload)"
  [ "$ascribed" = "ok:$payload" ] ||
    record_failure "AJ1: the ascribed join control delivered '$ascribed', expected 'ok:$payload' (the record's own payload)"
}

# check_ac2_rows <file> — the AC2 Then against the record in <file>.
check_ac2_rows() {
  local file="$1" row payload send unasc ascribed recv
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload unascSend ascribedSend typedRecv ||
    setup_error "AC2: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|unascSend|ascribedSend|typedRecv with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "AC2: the record has no single nonempty payload field" "record: [$row]"
  unasc="$(field "$row" unascSend)" || setup_error "AC2: the record has no single nonempty unascSend field" "record: [$row]"
  ascribed="$(field "$row" ascribedSend)" || setup_error "AC2: the record has no single nonempty ascribedSend field" "record: [$row]"
  recv="$(field "$row" typedRecv)" || setup_error "AC2: the record has no single nonempty typedRecv field" "record: [$row]"
  [ "$(field "$row" scenario)" = "AC2" ] ||
    setup_error "AC2: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "AC2: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "AC2: the record's payload was '$payload', expected '41'"
  [ "$unasc" = "sent" ] ||
    record_failure "AC2: the un-ascribed send reported '$unasc', expected 'sent'"
  [ "$ascribed" = "sent" ] ||
    record_failure "AC2: the ascribed send control reported '$ascribed', expected 'sent'"
  [ "$recv" = "value:$payload" ] ||
    record_failure "AC2: the namespace-open un-ascribed receive delivered '$recv', expected 'value:$payload' (the record's own payload)"
}

# check_ar1_rows <file> — the AR1 Then against the record in <file>.
check_ar1_rows() {
  local file="$1" row payload winner timer channel
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload winner timerWrapper channelWrapper ||
    setup_error "AR1: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|winner|timerWrapper|channelWrapper with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "AR1: the record has no single nonempty payload field" "record: [$row]"
  winner="$(field "$row" winner)" || setup_error "AR1: the record has no single nonempty winner field" "record: [$row]"
  timer="$(field "$row" timerWrapper)" || setup_error "AR1: the record has no single nonempty timerWrapper field" "record: [$row]"
  channel="$(field "$row" channelWrapper)" || setup_error "AR1: the record has no single nonempty channelWrapper field" "record: [$row]"
  [ "$(field "$row" scenario)" = "AR1" ] ||
    setup_error "AR1: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "AR1: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "AR1: the record's payload was '$payload', expected '41'"
  [ "$winner" = "timed" ] ||
    record_failure "AR1: the race winner was '$winner', expected 'timed'"
  [ "$timer" = "ok:unit" ] ||
    record_failure "AR1: the timer wrapper delivered '$timer', expected 'ok:unit'"
  [ "$channel" = "ok:closed" ] ||
    record_failure "AR1: the channel wrapper delivered '$channel', expected 'ok:closed'"
}

# check_ar2_rows <file> — the AR2 Then against the record in <file>.
check_ar2_rows() {
  local file="$1" row payload winner send timer channel
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload winner send timerWrapper channelWrapper ||
    setup_error "AR2: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|winner|send|timerWrapper|channelWrapper with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "AR2: the record has no single nonempty payload field" "record: [$row]"
  winner="$(field "$row" winner)" || setup_error "AR2: the record has no single nonempty winner field" "record: [$row]"
  send="$(field "$row" send)" || setup_error "AR2: the record has no single nonempty send field" "record: [$row]"
  timer="$(field "$row" timerWrapper)" || setup_error "AR2: the record has no single nonempty timerWrapper field" "record: [$row]"
  channel="$(field "$row" channelWrapper)" || setup_error "AR2: the record has no single nonempty channelWrapper field" "record: [$row]"
  [ "$(field "$row" scenario)" = "AR2" ] ||
    setup_error "AR2: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "AR2: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "AR2: the record's payload was '$payload', expected '41'"
  [ "$winner" = "timed" ] ||
    record_failure "AR2: the race winner was '$winner', expected 'timed'"
  [ "$send" = "sent" ] ||
    record_failure "AR2: the post-race send reported '$send', expected 'sent'"
  [ "$timer" = "ok:unit" ] ||
    record_failure "AR2: the timer wrapper delivered '$timer', expected 'ok:unit'"
  [ "$channel" = "ok:value:$payload" ] ||
    record_failure "AR2: the channel wrapper delivered '$channel', expected 'ok:value:$payload' (the record's own payload)"
}

# check_aa1_rows <file> — the AA1 Then against the record in <file>.
check_aa1_rows() {
  local file="$1" row payload ct st rt recv
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload carrierTid senderTid continuationTid recv ||
    setup_error "AA1: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|carrierTid|senderTid|continuationTid|recv with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "AA1: the record has no single nonempty payload field" "record: [$row]"
  ct="$(field "$row" carrierTid)" || setup_error "AA1: the record has no single nonempty carrierTid field" "record: [$row]"
  st="$(field "$row" senderTid)" || setup_error "AA1: the record has no single nonempty senderTid field" "record: [$row]"
  rt="$(field "$row" continuationTid)" || setup_error "AA1: the record has no single nonempty continuationTid field" "record: [$row]"
  recv="$(field "$row" recv)" || setup_error "AA1: the record has no single nonempty recv field" "record: [$row]"
  [ "$(field "$row" scenario)" = "AA1" ] ||
    setup_error "AA1: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "AA1: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "AA1: the record's payload was '$payload', expected '41'"
  if ! is_nat "$ct" || [ "$ct" = "0" ]; then
    record_failure "AA1: carrierTid '$ct' is not a nonzero decimal thread id"
  fi
  if ! is_nat "$st" || [ "$st" = "0" ]; then
    record_failure "AA1: senderTid '$st' is not a nonzero decimal thread id"
  fi
  if ! is_nat "$rt" || [ "$rt" = "0" ]; then
    record_failure "AA1: continuationTid '$rt' is not a nonzero decimal thread id"
  fi
  [ "$rt" = "$ct" ] ||
    record_failure "AA1: the continuation ran on thread '$rt', expected the carrier thread '$ct' (continuationTid = carrierTid)"
  [ "$st" != "$ct" ] ||
    record_failure "AA1: the sender thread '$st' equals the carrier thread '$ct' (carrierTid != senderTid)"
  [ "$recv" = "value:$payload" ] ||
    record_failure "AA1: the awaited receive delivered '$recv', expected 'value:$payload' (the record's own payload)"
}

# check_aa2_rows <file> — the AA2 Then against the record in <file>.
check_aa2_rows() {
  local file="$1" row payload ct st rt recv
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload carrierTid senderTid continuationTid recv ||
    setup_error "AA2: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|carrierTid|senderTid|continuationTid|recv with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "AA2: the record has no single nonempty payload field" "record: [$row]"
  ct="$(field "$row" carrierTid)" || setup_error "AA2: the record has no single nonempty carrierTid field" "record: [$row]"
  st="$(field "$row" senderTid)" || setup_error "AA2: the record has no single nonempty senderTid field" "record: [$row]"
  rt="$(field "$row" continuationTid)" || setup_error "AA2: the record has no single nonempty continuationTid field" "record: [$row]"
  recv="$(field "$row" recv)" || setup_error "AA2: the record has no single nonempty recv field" "record: [$row]"
  [ "$(field "$row" scenario)" = "AA2" ] ||
    setup_error "AA2: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "AA2: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "AA2: the record's payload was '$payload', expected '41'"
  if ! is_nat "$ct" || [ "$ct" = "0" ]; then
    record_failure "AA2: carrierTid '$ct' is not a nonzero decimal thread id"
  fi
  if ! is_nat "$st" || [ "$st" = "0" ]; then
    record_failure "AA2: senderTid '$st' is not a nonzero decimal thread id"
  fi
  if ! is_nat "$rt" || [ "$rt" = "0" ]; then
    record_failure "AA2: continuationTid '$rt' is not a nonzero decimal thread id"
  fi
  [ "$rt" = "$ct" ] ||
    record_failure "AA2: the continuation ran on thread '$rt', expected the carrier thread '$ct' (continuationTid = carrierTid)"
  [ "$st" != "$ct" ] ||
    record_failure "AA2: the sender thread '$st' equals the carrier thread '$ct' (carrierTid != senderTid)"
  [ "$recv" = "closed" ] ||
    record_failure "AA2: the awaited receive delivered '$recv', expected 'closed'"
}

# check_aa3_rows <file> — the AA3 Then against the record in <file>.
check_aa3_rows() {
  local file="$1" row payload recvServed completed handleCell channelAfter
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload recvServed bodyCompleted handleCell channelAfter ||
    setup_error "AA3: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|recvServed|bodyCompleted|handleCell|channelAfter with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "AA3: the record has no single nonempty payload field" "record: [$row]"
  recvServed="$(field "$row" recvServed)" || setup_error "AA3: the record has no single nonempty recvServed field" "record: [$row]"
  completed="$(field "$row" bodyCompleted)" || setup_error "AA3: the record has no single nonempty bodyCompleted field" "record: [$row]"
  handleCell="$(field "$row" handleCell)" || setup_error "AA3: the record has no single nonempty handleCell field" "record: [$row]"
  channelAfter="$(field "$row" channelAfter)" || setup_error "AA3: the record has no single nonempty channelAfter field" "record: [$row]"
  [ "$(field "$row" scenario)" = "AA3" ] ||
    setup_error "AA3: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "AA3: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "AA3: the record's payload was '$payload', expected '41'"
  [ "$recvServed" = "value:$payload" ] ||
    record_failure "AA3: the cancelled body's receive delivered '$recvServed', expected 'value:$payload' (the record's own payload)"
  [ "$completed" = "yes" ] ||
    record_failure "AA3: the body's completion flag was '$completed', expected 'yes'"
  [ "$handleCell" = "error:aa3-cancelled" ] ||
    record_failure "AA3: the handle cell settled to '$handleCell', expected 'error:aa3-cancelled'"
  [ "$channelAfter" = "empty" ] ||
    record_failure "AA3: tryRecv after the serve reported '$channelAfter', expected 'empty'"
}

# write_tid_swap_control <dest> — a copy of the affinity record whose continuationTid and senderTid values
# are swapped: both values stay nonzero plausible thread ids and both tokens stay present, while the
# continuationTid = carrierTid relation is broken.
write_tid_swap_control() {
  local dest="$1" row ct st rt mutated
  row="$(single_tag_row "$out" awaitable)"
  ct="$(field "$row" carrierTid)" ||
    setup_error "$scenario control: the record has no single nonempty carrierTid field" "record: [$row]"
  st="$(field "$row" senderTid)" ||
    setup_error "$scenario control: the record has no single nonempty senderTid field" "record: [$row]"
  rt="$(field "$row" continuationTid)" ||
    setup_error "$scenario control: the record has no single nonempty continuationTid field" "record: [$row]"
  [ "$rt" = "$ct" ] && [ "$st" != "$ct" ] ||
    setup_error "$scenario control: the record's thread ids are not carrier=continuation != sender" "record: [$row]"
  mutated="${row/continuationTid=$rt/continuationTid=$st}"
  mutated="${mutated/senderTid=$st/senderTid=$rt}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the thread-id swap changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# write_aa2_shape_control <dest> — a copy of the AA2 record whose recv field is the wrong outcome shape
# `value:<payload>` instead of `closed`, with the payload token still present elsewhere in the record.
write_aa2_shape_control() {
  local dest="$1" row payload recv mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  is_nat "$payload" ||
    setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
  recv="$(field "$row" recv)" ||
    setup_error "$scenario control: the record has no single nonempty recv field" "record: [$row]"
  [ "$recv" = "closed" ] ||
    setup_error "$scenario control: the record's recv is not 'closed'" "record: [$row]"
  mutated="${row/recv=closed/recv=value:$payload}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the recv-field mutation changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# write_aa3_handle_control <dest> — a copy of the AA3 record whose handleCell field is the body's completion
# shape `ok:value:<payload>` instead of the cancellation value, with the payload and value tokens still
# present elsewhere in the record.
write_aa3_handle_control() {
  local dest="$1" row payload handle mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  is_nat "$payload" ||
    setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
  handle="$(field "$row" handleCell)" ||
    setup_error "$scenario control: the record has no single nonempty handleCell field" "record: [$row]"
  [ "$handle" = "error:aa3-cancelled" ] ||
    setup_error "$scenario control: the record's handleCell is not 'error:aa3-cancelled'" "record: [$row]"
  mutated="${row/handleCell=$handle/handleCell=ok:value:$payload}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the handleCell-field mutation changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# write_aa3_channel_control <dest> — a copy of the AA3 record whose channelAfter field is the waiter-skipped
# shape `value:<payload>` instead of `empty`, with the payload and value tokens still present elsewhere.
write_aa3_channel_control() {
  local dest="$1" row payload channel mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  is_nat "$payload" ||
    setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
  channel="$(field "$row" channelAfter)" ||
    setup_error "$scenario control: the record has no single nonempty channelAfter field" "record: [$row]"
  [ "$channel" = "empty" ] ||
    setup_error "$scenario control: the record's channelAfter is not 'empty'" "record: [$row]"
  mutated="${row/channelAfter=$channel/channelAfter=value:$payload}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the channelAfter-field mutation changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# check_se1_rows <file> — the SE1 Then against the record in <file>.
check_se1_rows() {
  local file="$1" row payload winner send loser
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload winner send loserRecv ||
    setup_error "SE1: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|winner|send|loserRecv with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "SE1: the record has no single nonempty payload field" "record: [$row]"
  winner="$(field "$row" winner)" || setup_error "SE1: the record has no single nonempty winner field" "record: [$row]"
  send="$(field "$row" send)" || setup_error "SE1: the record has no single nonempty send field" "record: [$row]"
  loser="$(field "$row" loserRecv)" || setup_error "SE1: the record has no single nonempty loserRecv field" "record: [$row]"
  [ "$(field "$row" scenario)" = "SE1" ] ||
    setup_error "SE1: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "SE1: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "SE1: the record's payload was '$payload', expected '41'"
  [ "$winner" = "timed" ] ||
    record_failure "SE1: the select winner was '$winner', expected 'timed'"
  [ "$send" = "sent" ] ||
    record_failure "SE1: the post-winner send reported '$send', expected 'sent'"
  [ "$loser" = "value:$payload" ] ||
    record_failure "SE1: the losing receive delivered '$loser', expected 'value:$payload' (the record's own payload)"
}

# check_se2_rows <file> — the SE2 Then against the record in <file>.
check_se2_rows() {
  local file="$1" row payload winner timer
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload winner timerLoser ||
    setup_error "SE2: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|winner|timerLoser with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "SE2: the record has no single nonempty payload field" "record: [$row]"
  winner="$(field "$row" winner)" || setup_error "SE2: the record has no single nonempty winner field" "record: [$row]"
  timer="$(field "$row" timerLoser)" || setup_error "SE2: the record has no single nonempty timerLoser field" "record: [$row]"
  [ "$(field "$row" scenario)" = "SE2" ] ||
    setup_error "SE2: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "SE2: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "SE2: the record's payload was '$payload', expected '41'"
  [ "$winner" = "value:$payload" ] ||
    record_failure "SE2: the select winner delivered '$winner', expected 'value:$payload' (the record's own payload)"
  [ "$timer" = "done" ] ||
    record_failure "SE2: the losing timer reported '$timer', expected 'done'"
}

# check_se3_rows <file> — the SE3 Then against the record in <file>.
check_se3_rows() {
  local file="$1" row payload winner send channel machine
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload winner send channelLoser machineLoser ||
    setup_error "SE3: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|winner|send|channelLoser|machineLoser with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "SE3: the record has no single nonempty payload field" "record: [$row]"
  winner="$(field "$row" winner)" || setup_error "SE3: the record has no single nonempty winner field" "record: [$row]"
  send="$(field "$row" send)" || setup_error "SE3: the record has no single nonempty send field" "record: [$row]"
  channel="$(field "$row" channelLoser)" || setup_error "SE3: the record has no single nonempty channelLoser field" "record: [$row]"
  machine="$(field "$row" machineLoser)" || setup_error "SE3: the record has no single nonempty machineLoser field" "record: [$row]"
  [ "$(field "$row" scenario)" = "SE3" ] ||
    setup_error "SE3: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "SE3: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "SE3: the record's payload was '$payload', expected '41'"
  [ "$winner" = "timed" ] ||
    record_failure "SE3: the select winner was '$winner', expected 'timed'"
  [ "$send" = "sent" ] ||
    record_failure "SE3: the post-winner send reported '$send', expected 'sent'"
  [ "$channel" = "value:$payload" ] ||
    record_failure "SE3: the losing channel receive delivered '$channel', expected 'value:$payload' (the record's own payload)"
  [ "$machine" = "ok:$payload" ] ||
    record_failure "SE3: the losing machine branch delivered '$machine', expected 'ok:$payload' (the record's own payload)"
}

# check_se4_rows <file> — the SE4 Then against the record in <file>.
check_se4_rows() {
  local file="$1" row payload handle loser timer
  row="$(single_tag_row "$file" awaitable)"
  record_shape_is "$row" awaitable scenario payload handleCell loserRecv timerLoser ||
    setup_error "SE4: the record is not the fixture's shape" \
      "expected awaitable|scenario|payload|handleCell|loserRecv|timerLoser with nonempty fields: [$row]"
  payload="$(field "$row" payload)" || setup_error "SE4: the record has no single nonempty payload field" "record: [$row]"
  handle="$(field "$row" handleCell)" || setup_error "SE4: the record has no single nonempty handleCell field" "record: [$row]"
  loser="$(field "$row" loserRecv)" || setup_error "SE4: the record has no single nonempty loserRecv field" "record: [$row]"
  timer="$(field "$row" timerLoser)" || setup_error "SE4: the record has no single nonempty timerLoser field" "record: [$row]"
  [ "$(field "$row" scenario)" = "SE4" ] ||
    setup_error "SE4: the record names scenario '$(field "$row" scenario)'" "record: [$row]"
  is_nat "$payload" ||
    setup_error "SE4: payload is not a decimal observation" "record: [$row]"
  [ "$payload" = "41" ] ||
    record_failure "SE4: the record's payload was '$payload', expected '41'"
  [ "$handle" = "error:se4-cancelled" ] ||
    record_failure "SE4: the handle cell settled to '$handle', expected 'error:se4-cancelled'"
  [ "$loser" = "value:$payload" ] ||
    record_failure "SE4: the losing channel receive delivered '$loser', expected 'value:$payload' (the record's own payload)"
  [ "$timer" = "done" ] ||
    record_failure "SE4: the losing timer reported '$timer', expected 'done'"
}

# write_se2_loser_control <dest> — a copy of the SE2 record whose winner field is replaced with the losing
# timer's `timed` rendering while the payload token remains present elsewhere in the record.
write_se2_loser_control() {
  local dest="$1" row payload winner mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  is_nat "$payload" ||
    setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
  winner="$(field "$row" winner)" ||
    setup_error "$scenario control: the record has no single nonempty winner field" "record: [$row]"
  [ "$winner" = "value:$payload" ] ||
    setup_error "$scenario control: the record's winner is not value:<payload>" "record: [$row]"
  mutated="${row/winner=$winner/winner=timed}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the winner-field mutation changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# write_se3_machine_control <dest> — a copy of the SE3 record whose machineLoser field is replaced with the
# channel branch's `value:<payload>` rendering, a shape an Except IO.Error Nat branch cannot produce, while
# the payload token remains present elsewhere in the record.
write_se3_machine_control() {
  local dest="$1" row payload machine mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  is_nat "$payload" ||
    setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
  machine="$(field "$row" machineLoser)" ||
    setup_error "$scenario control: the record has no single nonempty machineLoser field" "record: [$row]"
  [ "$machine" = "ok:$payload" ] ||
    setup_error "$scenario control: the record's machineLoser is not ok:<payload>" "record: [$row]"
  mutated="${row/machineLoser=$machine/machineLoser=value:$payload}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the machineLoser-field mutation changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# write_se4_handle_control <dest> — a copy of the SE4 record whose handleCell field is the body's completion
# shape `ok:value:<payload>` instead of the cancellation value, with the payload and value tokens still
# present elsewhere in the record.
write_se4_handle_control() {
  local dest="$1" row payload handle mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  is_nat "$payload" ||
    setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
  handle="$(field "$row" handleCell)" ||
    setup_error "$scenario control: the record has no single nonempty handleCell field" "record: [$row]"
  [ "$handle" = "error:se4-cancelled" ] ||
    setup_error "$scenario control: the record's handleCell is not 'error:se4-cancelled'" "record: [$row]"
  mutated="${row/handleCell=$handle/handleCell=ok:value:$payload}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the handleCell-field mutation changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# write_se4_channel_control <dest> — a copy of the SE4 record whose loserRecv field is the waiter-skipped
# reading `error` (no delivered receive result recorded) instead of `value:<payload>`, with the payload
# token still present elsewhere in the record.
write_se4_channel_control() {
  local dest="$1" row payload loser mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  is_nat "$payload" ||
    setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
  loser="$(field "$row" loserRecv)" ||
    setup_error "$scenario control: the record has no single nonempty loserRecv field" "record: [$row]"
  [ "$loser" = "value:$payload" ] ||
    setup_error "$scenario control: the record's loserRecv is not value:<payload>" "record: [$row]"
  mutated="${row/loserRecv=$loser/loserRecv=error}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the loserRecv-field mutation changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# write_ar1_loser_control <dest> — a copy of the AR1 record whose winner field is the loser's
# `msg:value:<payload>` shape while the payload token remains present elsewhere in the record.
write_ar1_loser_control() {
  local dest="$1" row payload winner mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  is_nat "$payload" ||
    setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
  winner="$(field "$row" winner)" ||
    setup_error "$scenario control: the record has no single nonempty winner field" "record: [$row]"
  [ "$winner" = "timed" ] ||
    setup_error "$scenario control: the record's winner is not 'timed'" "record: [$row]"
  mutated="${row/winner=timed/winner=msg:value:$payload}"
  [ "$mutated" != "$row" ] ||
    setup_error "$scenario control: the winner-field mutation changed nothing" "record: [$row]"
  printf '%s\n' "$mutated" >"$dest"
}

# write_control <mode> <result-field> <dest> — a permuted or mutated copy of the scenario's record.
# The mutation keeps the result's prefix and the payload token present elsewhere in the record and changes
# only the named result field's trailing payload to a value other than the payload.
write_control() {
  local mode="$1" result_field="$2" dest="$3"
  local row payload current prefix replacement mutated
  row="$(single_tag_row "$out" awaitable)"
  payload="$(field "$row" payload)" ||
    setup_error "$scenario control: the record has no single nonempty payload field" "record: [$row]"
  case "$mode" in
    permute)
      permute_row "$row" >"$dest"
      ;;
    mutate)
      is_nat "$payload" ||
        setup_error "$scenario control: payload is not a decimal observation" "record: [$row]"
      current="$(field "$row" "$result_field")" ||
        setup_error "$scenario control: the record has no single nonempty $result_field field" "record: [$row]"
      case "$current" in
        *"$payload") prefix="${current%$payload}" ;;
        *)
          setup_error "$scenario control: $result_field does not carry the record's own payload" "record: [$row]"
          ;;
      esac
      replacement="${prefix}$((payload + 1))"
      mutated="${row/"$result_field=$current"/"$result_field=$replacement"}"
      [ "$mutated" != "$row" ] ||
        setup_error "$scenario control: the result-field mutation changed nothing" "record: [$row]"
      printf '%s\n' "$mutated" >"$dest"
      ;;
  esac
}

run_aa1() {
  build_and_run --affinity-serve
  check_aa1_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute recv "$tmp/aa1-permute.txt"
  if ! capture_check check_aa1_rows "$tmp/aa1-permute.txt"; then
    setup_error "AA1: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_tid_swap_control "$tmp/aa1-tid-swap.txt"
  if capture_check check_aa1_rows "$tmp/aa1-tid-swap.txt"; then
    setup_error "AA1: the checker accepted a record whose continuationTid and senderTid are swapped" \
      "the affinity assertion must enforce continuationTid = carrierTid, not token presence"
  fi
  write_control mutate recv "$tmp/aa1-mutate.txt"
  if capture_check check_aa1_rows "$tmp/aa1-mutate.txt"; then
    setup_error "AA1: the checker accepted a record whose recv no longer names the payload" \
      "the receive assertion must bind the delivered value to the record's own payload field"
  fi
}

run_aa2() {
  build_and_run --affinity-close
  check_aa2_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute recv "$tmp/aa2-permute.txt"
  if ! capture_check check_aa2_rows "$tmp/aa2-permute.txt"; then
    setup_error "AA2: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_tid_swap_control "$tmp/aa2-tid-swap.txt"
  if capture_check check_aa2_rows "$tmp/aa2-tid-swap.txt"; then
    setup_error "AA2: the checker accepted a record whose continuationTid and senderTid are swapped" \
      "the affinity assertion must enforce continuationTid = carrierTid, not token presence"
  fi
  write_aa2_shape_control "$tmp/aa2-shape.txt"
  if capture_check check_aa2_rows "$tmp/aa2-shape.txt"; then
    setup_error "AA2: the checker accepted a record whose recv names value:<payload> instead of closed" \
      "the close assertion must require recv=closed, not merely the presence of value: and the payload token"
  fi
}

run_aa3() {
  build_and_run --cancel-not-withdrawn
  check_aa3_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute handleCell "$tmp/aa3-permute.txt"
  if ! capture_check check_aa3_rows "$tmp/aa3-permute.txt"; then
    setup_error "AA3: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_aa3_handle_control "$tmp/aa3-handle-nearmiss.txt"
  if capture_check check_aa3_rows "$tmp/aa3-handle-nearmiss.txt"; then
    setup_error "AA3: the checker accepted a record whose handleCell names the body's completion shape" \
      "the handle assertion must require error:aa3-cancelled and must not be satisfied by ok:value:<payload> tokens present elsewhere"
  fi
  write_aa3_channel_control "$tmp/aa3-channel-nearmiss.txt"
  if capture_check check_aa3_rows "$tmp/aa3-channel-nearmiss.txt"; then
    setup_error "AA3: the checker accepted a record whose channelAfter names value:<payload> instead of empty" \
      "the consumption assertion must bind the still-parked waiter's consumption to empty, not merely the presence of value: and the payload token"
  fi
}

run_se1() {
  build_and_run --select-timer-first
  check_se1_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute winner "$tmp/se1-permute.txt"
  if ! capture_check check_se1_rows "$tmp/se1-permute.txt"; then
    setup_error "SE1: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_control mutate loserRecv "$tmp/se1-mutate.txt"
  if capture_check check_se1_rows "$tmp/se1-mutate.txt"; then
    setup_error "SE1: the checker accepted a record whose loserRecv no longer names the payload" \
      "the losing-receive assertion must bind the consumed value to the record's own payload field"
  fi
}

run_se2() {
  build_and_run --select-channel-first
  check_se2_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute winner "$tmp/se2-permute.txt"
  if ! capture_check check_se2_rows "$tmp/se2-permute.txt"; then
    setup_error "SE2: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_se2_loser_control "$tmp/se2-loser-mutate.txt"
  if capture_check check_se2_rows "$tmp/se2-loser-mutate.txt"; then
    setup_error "SE2: the checker accepted a record whose winner is the losing timer's rendering" \
      "the winner assertion must bind the winner to the channel branch's value:<payload> rendering"
  fi
}

run_se3() {
  build_and_run --select-three-branch
  check_se3_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute machineLoser "$tmp/se3-permute.txt"
  if ! capture_check check_se3_rows "$tmp/se3-permute.txt"; then
    setup_error "SE3: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_se3_machine_control "$tmp/se3-machine-mutate.txt"
  if capture_check check_se3_rows "$tmp/se3-machine-mutate.txt"; then
    setup_error "SE3: the checker accepted a record whose machineLoser has a shape its branch type cannot produce" \
      "the machine-branch assertion must require ok:<payload> and must not be satisfied by the channel branch's value:<payload> shape"
  fi
}

run_se4() {
  build_and_run --select-cancel-losers
  check_se4_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute handleCell "$tmp/se4-permute.txt"
  if ! capture_check check_se4_rows "$tmp/se4-permute.txt"; then
    setup_error "SE4: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_se4_handle_control "$tmp/se4-handle-mutate.txt"
  if capture_check check_se4_rows "$tmp/se4-handle-mutate.txt"; then
    setup_error "SE4: the checker accepted a record whose handleCell names the body's completion shape" \
      "the handle assertion must require error:se4-cancelled and must not be satisfied by ok:value:<payload> tokens present elsewhere"
  fi
  write_se4_channel_control "$tmp/se4-channel-mutate.txt"
  if capture_check check_se4_rows "$tmp/se4-channel-mutate.txt"; then
    setup_error "SE4: the checker accepted a record whose loserRecv is the waiter-skipped reading 'error'" \
      "the channel-loser assertion must bind the delivered receive result to value:<payload>"
  fi
}

run_ac1() {
  build_and_run --chan-recv-typed
  check_ac1_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute unascRecv "$tmp/ac1-permute.txt"
  if ! capture_check check_ac1_rows "$tmp/ac1-permute.txt"; then
    setup_error "AC1: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_control mutate unascRecv "$tmp/ac1-mutate.txt"
  if capture_check check_ac1_rows "$tmp/ac1-mutate.txt"; then
    setup_error "AC1: the checker accepted a record whose unascRecv no longer names the payload" \
      "the receive assertion must bind the delivered value to the record's own payload field"
  fi
}

run_ac2() {
  build_and_run --chan-send-typed
  check_ac2_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute typedRecv "$tmp/ac2-permute.txt"
  if ! capture_check check_ac2_rows "$tmp/ac2-permute.txt"; then
    setup_error "AC2: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_control mutate typedRecv "$tmp/ac2-mutate.txt"
  if capture_check check_ac2_rows "$tmp/ac2-mutate.txt"; then
    setup_error "AC2: the checker accepted a record whose typedRecv no longer names the payload" \
      "the receive assertion must bind the delivered value to the record's own payload field"
  fi
}

run_ar1() {
  build_and_run --race-timer-first
  check_ar1_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute winner "$tmp/ar1-permute.txt"
  if ! capture_check check_ar1_rows "$tmp/ar1-permute.txt"; then
    setup_error "AR1: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_ar1_loser_control "$tmp/ar1-loser-mutate.txt"
  if capture_check check_ar1_rows "$tmp/ar1-loser-mutate.txt"; then
    setup_error "AR1: the checker accepted a record whose winner names the loser's msg:value shape" \
      "the race assertion must bind the winner to 'timed' while the payload token stays present elsewhere"
  fi
}

run_ar2() {
  build_and_run --race-loser-consumes
  check_ar2_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute channelWrapper "$tmp/ar2-permute.txt"
  if ! capture_check check_ar2_rows "$tmp/ar2-permute.txt"; then
    setup_error "AR2: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_control mutate channelWrapper "$tmp/ar2-mutate.txt"
  if capture_check check_ar2_rows "$tmp/ar2-mutate.txt"; then
    setup_error "AR2: the checker accepted a record whose channelWrapper no longer names the payload" \
      "the loser-consumes assertion must bind the consumed value to the record's own payload field"
  fi
}

run_aj1() {
  build_and_run --spawn-join-typed
  check_aj1_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_control permute unascJoin "$tmp/aj1-permute.txt"
  if ! capture_check check_aj1_rows "$tmp/aj1-permute.txt"; then
    setup_error "AJ1: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_control mutate unascJoin "$tmp/aj1-mutate.txt"
  if capture_check check_aj1_rows "$tmp/aj1-mutate.txt"; then
    setup_error "AJ1: the checker accepted a record whose unascJoin no longer names the payload" \
      "the join assertion must bind the delivered value to the record's own payload field"
  fi
  write_control mutate errorJoin "$tmp/aj1-mutate-error.txt"
  if capture_check check_aj1_rows "$tmp/aj1-mutate-error.txt"; then
    setup_error "AJ1: the checker accepted a record whose errorJoin no longer names the payload" \
      "the failing-callee assertion must bind the delivered error to the record's own payload field"
  fi
}

case "$scenario" in
  AC1) run_ac1 ;;
  AC2) run_ac2 ;;
  AJ1) run_aj1 ;;
  AR1) run_ar1 ;;
  AR2) run_ar2 ;;
  AA1) run_aa1 ;;
  AA2) run_aa2 ;;
  AA3) run_aa3 ;;
  SE1) run_se1 ;;
  SE2) run_se2 ;;
  SE3) run_se3 ;;
  SE4) run_se4 ;;
esac

report_failures

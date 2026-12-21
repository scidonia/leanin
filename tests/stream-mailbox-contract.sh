#!/usr/bin/env bash
#
# Bounded stream job mailbox contract. See tests/stream-mailbox-contract.md.
#
#   nix develop -c bash tests/stream-mailbox-contract.sh AP7
#   nix develop -c bash tests/stream-mailbox-contract.sh AP8
#   nix develop -c bash tests/stream-mailbox-contract.sh BASE
#
# AP7 and AP8 build the LeanIn static library, the native archives and the core static export, compile the
# standalone driver in tests/stream-mailbox-contract.lean from stdin with `lake env lean --stdin -c` into a
# temporary directory, link it there with `lake env leanc`, and run the selected scenario under a watchdog.
# BASE observes the intended public surface on the tree selected by LEANIN_ROOT (defaulting to the repository
# root containing this fixture) with a compile probe, an exact word-bounded declaration search, and same-run
# controls on both detectors; it does not use the driver.
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds, or BASE's absence and controls hold
#   1  the selected scenario's own Then failed from the record's named fields, or BASE observed the intended
#      surface present
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing record
#      or field, malformed record or field value, failed parser or detector control, setup failure, or watchdog

set -uo pipefail
export LC_ALL=C

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || {
  printf 'stream-mailbox-contract: SETUP ERROR: cannot locate the fixture directory\n' >&2
  exit 2
}
repo_root="$(cd "$script_dir/.." && pwd)" || {
  printf 'stream-mailbox-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}

readonly scenario="${1:-}"
readonly run_watchdog="${LEANIN_STREAM_MAILBOX_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_STREAM_MAILBOX_BUILD_WATCHDOG:-1800}"

case "$scenario" in
AP7 | AP8 | BASE) ;;
*)
  printf 'stream-mailbox-contract: SETUP ERROR: usage: %s AP7|AP8|BASE\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

root_input="${LEANIN_ROOT:-$repo_root}"
[ -d "$root_input" ] || setup_error "the root directory is absent: $root_input"
cd "$root_input" || setup_error "cannot enter the root directory: $root_input"
readonly root_dir="$(pwd)"

tmp="$(mktemp -d)" || {
  printf 'stream-mailbox-contract: SETUP ERROR: cannot create a temporary directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

# --- record grammar and parsers ---------------------------------------------------------------------

readonly -a ap7_fields=(
  ownerAttach ownerWakeParked ownerWakeProducerSubmitted ownerWakeReady
  trySubmitA trySubmitB trySubmitC takeBatchOrder takeBatchCount
  takeBatchMaxRespected completeFirst completeSecond ticketAValue ticketBValue
  awaitInlineBeforeReturn awaitInlineValue trySubmitD awaitDeferredPending
  awaitDeferredDelivered ticketDValue settleRemaining trySubmitClosed)

readonly -a ap8_fields=(
  sealTrySubmitClosed sealQueuedOrder sealTicketA sealTicketB sealTakeClosed
  sealCloseIdempotent sealSettleRemaining parkedSubmitResult parkedTakeOrder
  parkedSubmitContinuationCount cancelPendingBefore cancelQueuedClosed
  cancelInFlightClosed cancelClosedErrorMatches cancelTicketAwait
  cancelTicketAwaitInline cancelDeliveredContinuationCount cancelDeliveredValue
  canceledTokenWaiterDeliveries canceledTokenContinuationCount cancelIdempotent
  postCancelTrySubmit postCancelSubmit completeBeforeCancelFirst
  completeBeforeCancelSecond completeBeforeCancelValue
  cancelBeforeCompleteReturned cancelBeforeCompleteValue
  attachMissingOwnerRefused attachDuplicateRefused ownerWakeAcceptance)

readonly expected_ap7='record:streammailbox|case=AP7|ownerAttach=yes|ownerWakeParked=yes|ownerWakeProducerSubmitted=submitted|ownerWakeReady=yes|trySubmitA=submitted|trySubmitB=submitted|trySubmitC=full|takeBatchOrder=ab|takeBatchCount=2|takeBatchMaxRespected=yes|completeFirst=yes|completeSecond=no|ticketAValue=some:ok:101|ticketBValue=some:ok:102|awaitInlineBeforeReturn=yes|awaitInlineValue=ok:101|trySubmitD=submitted|awaitDeferredPending=yes|awaitDeferredDelivered=ok:104|ticketDValue=some:ok:104|settleRemaining=0|trySubmitClosed=closed'

readonly expected_ap8='record:streammailbox|case=AP8|sealTrySubmitClosed=closed|sealQueuedOrder=ab|sealTicketA=some:ok:201|sealTicketB=some:ok:202|sealTakeClosed=closed|sealCloseIdempotent=yes|sealSettleRemaining=0|parkedSubmitResult=closed|parkedTakeOrder=f|parkedSubmitContinuationCount=1|cancelPendingBefore=yes|cancelQueuedClosed=some:error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|cancelInFlightClosed=some:error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|cancelClosedErrorMatches=yes|cancelTicketAwait=error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|cancelTicketAwaitInline=yes|cancelDeliveredContinuationCount=1|cancelDeliveredValue=error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|canceledTokenWaiterDeliveries=0|canceledTokenContinuationCount=0|cancelIdempotent=yes|postCancelTrySubmit=closed|postCancelSubmit=closed|completeBeforeCancelFirst=yes|completeBeforeCancelSecond=no|completeBeforeCancelValue=some:ok:301|cancelBeforeCompleteReturned=no|cancelBeforeCompleteValue=some:error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|attachMissingOwnerRefused=yes|attachDuplicateRefused=yes|ownerWakeAcceptance=yes'

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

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

is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

validate_outcome() {
  local val="$1" n
  case "$val" in
  ok:*)
    n="${val#ok:}"
    is_nat "$n"
    return $?
    ;;
  error:*)
    n="${val#error:}"
    [ -n "$n" ]
    return $?
    ;;
  *) return 1 ;;
  esac
}

validate_opt_outcome() {
  local val="$1" inner
  case "$val" in
  none) return 0 ;;
  some:*)
    inner="${val#some:}"
    validate_outcome "$inner"
    return $?
    ;;
  *) return 1 ;;
  esac
}

validate_value() {
  local key="$1" val="$2"
  case "$val" in
  '' | *[[:space:]]*) return 1 ;;
  esac
  case "$val" in
  *'|'*) return 1 ;;
  esac
  case "$key" in
  ownerAttach | ownerWakeParked | ownerWakeReady | takeBatchMaxRespected | \
    completeFirst | completeSecond | awaitInlineBeforeReturn | awaitDeferredPending | \
    sealCloseIdempotent | cancelPendingBefore | cancelClosedErrorMatches | \
    cancelTicketAwaitInline | cancelIdempotent | completeBeforeCancelFirst | \
    completeBeforeCancelSecond | cancelBeforeCompleteReturned | \
    attachMissingOwnerRefused | attachDuplicateRefused | ownerWakeAcceptance)
    case "$val" in yes | no) return 0 ;; *) return 1 ;; esac
    ;;
  ownerWakeProducerSubmitted | trySubmitA | trySubmitB | trySubmitC | trySubmitD | \
    trySubmitClosed | sealTrySubmitClosed | parkedSubmitResult | postCancelTrySubmit | \
    postCancelSubmit)
    case "$val" in submitted | full | closed) return 0 ;; *) return 1 ;; esac
    ;;
  sealTakeClosed)
    case "$val" in closed | empty | batch) return 0 ;; *) return 1 ;; esac
    ;;
  takeBatchOrder | sealQueuedOrder | parkedTakeOrder)
    return 0
    ;;
  ticketAValue | ticketBValue | ticketDValue | sealTicketA | sealTicketB | \
    cancelQueuedClosed | cancelInFlightClosed | completeBeforeCancelValue | \
    cancelBeforeCompleteValue)
    validate_opt_outcome "$val"
    return $?
    ;;
  awaitInlineValue | awaitDeferredDelivered | cancelTicketAwait | cancelDeliveredValue)
    validate_outcome "$val"
    return $?
    ;;
  takeBatchCount | settleRemaining | sealSettleRemaining | \
    parkedSubmitContinuationCount | cancelDeliveredContinuationCount | \
    canceledTokenWaiterDeliveries | canceledTokenContinuationCount)
    is_nat "$val"
    return $?
    ;;
  *) return 1 ;;
  esac
}

validate_record_body() {
  local rec="$1" tok key val
  while IFS= read -r tok; do
    key="${tok%%=*}"
    val="${tok#*=}"
    validate_value "$key" "$val" || return 1
  done < <(tokens "$rec")
}

reject_near_misses() {
  local rec="$1"
  shift
  local -a keys=("$@")
  local -a toks=()
  mapfile -t toks < <(tokens "$rec")
  local n="${#toks[@]}" i bad
  [ "$n" -ge 2 ] || setup_error "parser control: record has fewer than two fields" "record=[$rec]"
  bad="${toks[1]}|${toks[0]}"
  for ((i = 2; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a reordered record" "record=[$bad]"
  fi
  bad="$rec|${toks[0]}"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a repeated field" "record=[$bad]"
  fi
  bad="${toks[0]}"
  for ((i = 1; i < n - 1; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a missing field" "record=[$bad]"
  fi
  local first_key="${toks[0]%%=*}"
  bad="${first_key}="
  for ((i = 1; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted an empty field value" "record=[$bad]"
  fi
  bad="$rec|extra=1"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted an extra field" "record=[$bad]"
  fi
  bad="$rec|"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a trailing pipe" "record=[$bad]"
  fi
  if field a "a=1|a=2" >/dev/null 2>&1; then
    setup_error "parser control: field accepted a repeated key"
  fi
  if field a "a=" >/dev/null 2>&1; then
    setup_error "parser control: field accepted an empty value"
  fi
  if field b "a=1" >/dev/null 2>&1; then
    setup_error "parser control: field accepted an absent key"
  fi
}

record_values_match() {
  local rec="$1" expected="$2" tok key want got
  while IFS= read -r tok; do
    key="${tok%%=*}"
    want="${tok#*=}"
    got="$(field "$key" "$rec")" || return 1
    [ "$got" = "$want" ] || return 1
  done < <(tokens "$expected")
  return 0
}

self_test_parser() {
  local canonical="$1" prefix="$2"
  shift 2
  local -a keys=("$@")
  case "$canonical" in
  "$prefix"?*) ;;
  *) setup_error "parser self-test: canonical record does not carry its prefix" "record=[$canonical]" ;;
  esac
  local body="${canonical#"$prefix"}"
  record_is "$body" "${keys[@]}" ||
    setup_error "parser self-test: canonical record was rejected" "record=[$canonical]"
  validate_record_body "$body" "${keys[@]}" ||
    setup_error "parser self-test: canonical record has a malformed value" "record=[$canonical]"
  record_values_match "$body" "$body" ||
    setup_error "parser self-test: the value comparator rejected the canonical record"
  reject_near_misses "$body" "${keys[@]}"
  local first_key="${keys[0]}" mutated
  mutated="$body|sentinel=1"
  if record_values_match "$body" "$mutated"; then
    setup_error "parser self-test: the value comparator accepted an extra expected field"
  fi
  local first_tok="${body%%|*}"
  local rest="${body#*|}"
  mutated="${first_key}=sentinel"
  [ "$rest" = "$body" ] || mutated="$mutated|$rest"
  if record_values_match "$mutated" "$body"; then
    setup_error "parser self-test: the value comparator accepted a changed field value"
  fi
  if [ "${first_tok%%=*}" != "$first_key" ]; then
    setup_error "parser self-test: first field does not match the declared key list"
  fi
  if validate_record_body "${first_key}=bad_value" 2>/dev/null; then
    setup_error "parser self-test: the value validator accepted a malformed first field"
  fi
  if ! is_nat 12 || is_nat 12x || is_nat ""; then
    setup_error "parser self-test: the decimal predicate failed its positive or negative control"
  fi
  if ! validate_value ownerAttach yes || ! validate_value ownerAttach no ||
    validate_value ownerAttach maybe; then
    setup_error "parser self-test: the boolean validator failed its positive or negative control"
  fi
  if ! validate_value ownerWakeProducerSubmitted submitted ||
    ! validate_value ownerWakeProducerSubmitted closed ||
    validate_value ownerWakeProducerSubmitted pending; then
    setup_error "parser self-test: the submit-result validator failed its positive or negative control"
  fi
  if ! validate_value sealTakeClosed closed || ! validate_value sealTakeClosed empty ||
    validate_value sealTakeClosed pending; then
    setup_error "parser self-test: the batch tag validator failed its positive or negative control"
  fi
  if ! validate_value ticketAValue none || ! validate_value ticketAValue some:ok:7 ||
    ! validate_value ticketAValue some:error:StreamMailbox:_closed ||
    validate_value ticketAValue some:pending || validate_value ticketAValue some:none ||
    validate_value ticketAValue ok:7; then
    setup_error "parser self-test: the option-outcome validator failed its positive or negative control"
  fi
  if ! validate_value awaitInlineValue ok:7 ||
    ! validate_value awaitDeferredDelivered error:StreamMailbox:_closed ||
    validate_value awaitInlineValue error: || validate_value awaitInlineValue none ||
    validate_value awaitInlineValue pending; then
    setup_error "parser self-test: the outcome validator failed its positive or negative control"
  fi
}

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$key" "$rec")" ||
    setup_error "${scenario}: field ${key} is missing or repeated after shape validation" "record=[$rec]"
  [ "$got" = "$want" ] ||
    then_failed "${key}=${got}, expected ${want}" "record=[$rec]"
}

assert_expected() {
  local rec="$1" expected="$2" tok key want
  while IFS= read -r tok; do
    key="${tok%%=*}"
    want="${tok#*=}"
    assert_field "$rec" "$key" "$want"
  done < <(tokens "$expected")
}

# --- AP7 and AP8: build and run the standalone driver ------------------------------------------------

driver_built=""
build_driver() {
  [ -n "$driver_built" ] && return 0
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" "$(tail -n 40 "$tmp/build.log")"
  [ -f tests/stream-mailbox-contract.lean ] ||
    setup_error "tests/stream-mailbox-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/streamMailboxContract.c" \
    <tests/stream-mailbox-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the stream-mailbox contract driver did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/streamMailboxContract.c" ] ||
    setup_error "the stream-mailbox contract driver produced no C output"
  local -a archives=(
    .lake/build/lib/libleanin_LeanIn.a
    leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
    .lake/build/lib/liblane_handoff_mpsc.a
    .lake/build/lib/liblane_handoff_spsc.a
    leanin-core/.lake/build/lib/libsync_core.a
    .lake/build/lib/liblane_handoff_common.a
    .lake/build/lib/libpinned_cell.a
    .lake/build/lib/libnetuv.a
  )
  local archive
  for archive in "${archives[@]}"; do
    [ -f "$archive" ] ||
      setup_error "missing link archive: $archive" "run: lake build ${targets[*]}"
  done
  bounded_build lake env leanc -o "$tmp/streamMailboxContract" "$tmp/streamMailboxContract.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${archives[@]}" -luv \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the stream-mailbox contract driver did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/streamMailboxContract" ] ||
    setup_error "the stream-mailbox contract driver executable was not produced"
  driver_built=1
}

run_ap_scenario() {
  local fields_var="$1" expected_var="$2"
  local -n fields="$fields_var" expected="$expected_var"
  local prefix="record:streammailbox|case=${scenario}|"
  self_test_parser "$expected" "$prefix" "${fields[@]}"
  build_driver
  local out="$tmp/${scenario}.out" err="$tmp/${scenario}.err" status=0
  timeout "$run_watchdog" "$tmp/streamMailboxContract" "$scenario" >"$out" 2>"$err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${scenario}: the driver did not finish within ${run_watchdog}s; a bounded wait is not an assertion" \
      "stdout: $(tail -n 5 "$out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$err" | tr '\n' ' ')"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${scenario}: the driver exited $status before its record" \
      "stderr: $(tail -n 10 "$err" | tr '\n' ' ')" "stdout: $(tail -n 5 "$out" | tr '\n' ' ')"
  fi
  local -a lines=()
  mapfile -t lines <"$out"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "${scenario}: expected exactly one record line on stdout, saw ${#lines[@]}" \
      "stdout: $(tr '\n' ' ' <"$out")"
  local line="${lines[0]}"
  case "$line" in
  "$prefix"?*) ;;
  *) setup_error "${scenario}: record line does not carry exact prefix ${prefix}" "line=[$line]" ;;
  esac
  local body="${line#"$prefix"}"
  record_is "$body" "${fields[@]}" ||
    setup_error "${scenario}: record fields are absent, repeated, extra, reordered, or empty" "record=[$body]"
  validate_record_body "$body" ||
    setup_error "${scenario}: a record field value is malformed" "record=[$body]"
  reject_near_misses "$body" "${fields[@]}"
  printf '%s\n' "$line"
  assert_expected "$body" "${expected#"$prefix"}"
  printf '%s: fields and controls hold\n' "$scenario" >&2
}

# --- BASE: compile probe, declaration search, detector-validity controls ----------------------------

readonly -a absent_names=(
  LeanIn.Runtime.StreamMailbox
  LeanIn.Runtime.StreamMailbox.new
  LeanIn.Runtime.StreamMailbox.trySubmit
  LeanIn.Runtime.StreamMailbox.SubmitResult
  LeanIn.Runtime.StreamMailbox.Ticket
  LeanIn.Runtime.StreamMailbox.Job
  LeanIn.Runtime.StreamMailbox.closedError
)

readonly -a absent_literals=(
  'LeanIn.Runtime.StreamMailbox'
  'StreamMailbox.SubmitResult'
  'StreamMailbox.closedError'
  'StreamMailbox.trySubmit'
  'StreamMailbox.attachOwner'
  'StreamMailbox.Ticket'
  'StreamMailbox.Job'
)

readonly -a control_literals=(
  'def tryOffer'
  'def attachOwner'
  'def awaitOwner'
  'def takeDataBatch'
  'namespace ParkedLane'
)

count_literal() {
  local literal="$1" errfile="$2"
  { grep -rnFw --include='*.lean' -- "$literal" LeanIn 2>>"$errfile" || true; } | wc -l | tr -d ' '
}

run_base() {
  command -v grep >/dev/null 2>&1 || setup_error "grep is absent"
  [ -d LeanIn ] || setup_error "LeanIn source directory is absent"
  [ -f lakefile.lean ] || setup_error "lakefile.lean is absent"
  bounded_build lake build LeanIn LeanIn.Runtime.AtomicUInt64:c.o.export netuv \
    >"$tmp/base-build.log" 2>&1 ||
    setup_error "the base LeanIn library or probe loader dependencies did not build" \
      "$(tail -n 40 "$tmp/base-build.log")"
  local atomic_obj="$root_dir/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$root_dir/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib"
  command -v "${CC:-cc}" >/dev/null 2>&1 || setup_error "C compiler is absent"
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$tmp/base-loader.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/base-cc.log" 2>&1 ||
    setup_error "the probe interpreter library did not build" "$(tail -n 20 "$tmp/base-cc.log")"

  cat >"$tmp/base-absent.lean" <<'LEAN'
import LeanIn
#check LeanIn.Runtime.StreamMailbox
#check LeanIn.Runtime.StreamMailbox.new
#check LeanIn.Runtime.StreamMailbox.trySubmit
#check LeanIn.Runtime.StreamMailbox.SubmitResult
#check LeanIn.Runtime.StreamMailbox.Ticket
#check LeanIn.Runtime.StreamMailbox.Job
#check LeanIn.Runtime.StreamMailbox.closedError
LEAN

  cat >"$tmp/base-control.lean" <<'LEAN'
import LeanIn
#check LeanIn.Runtime.LaneHandoff.Mpsc.new
#check LeanIn.Runtime.LaneHandoff.Mpsc.attachOwner
#check LeanIn.Runtime.LaneHandoff.Mpsc.takeDataBatch
#check LeanIn.Runtime.ParkedLane.Home.new
#check LeanIn.Task.Sync.Channel.new
LEAN

  local absent_status=0 control_status=0
  bounded_build lake env lean --load-dynlib="$tmp/base-loader.so" --stdin -c "$tmp/base-absent.c" \
    <"$tmp/base-absent.lean" >"$tmp/base-absent.log" 2>&1 || absent_status=$?
  [ "$absent_status" -ne 124 ] ||
    setup_error "the absence compile probe did not finish within ${build_watchdog}s"
  bounded_build lake env lean --load-dynlib="$tmp/base-loader.so" --stdin -c "$tmp/base-control.c" \
    <"$tmp/base-control.lean" >"$tmp/base-control.log" 2>&1 || control_status=$?
  [ "$control_status" -ne 124 ] ||
    setup_error "the control compile probe did not finish within ${build_watchdog}s"
  [ "$control_status" -eq 0 ] ||
    setup_error "the compile detector did not resolve existing declarations" \
      "$(tail -n 20 "$tmp/base-control.log")"

  local compile_absent=no
  if [ "$absent_status" -eq 0 ]; then
    compile_absent=no
  else
    if ! grep -Eqi 'unknown identifier|unknown constant' "$tmp/base-absent.log"; then
      setup_error "the absence compile probe failed for a non-absence reason" \
        "$(tail -n 20 "$tmp/base-absent.log")"
    fi
    local all_unknown=yes name
    for name in "${absent_names[@]}"; do
      if ! grep -Ei 'unknown identifier|unknown constant' "$tmp/base-absent.log" |
        grep -Fq -- "\`$name\`"; then
        all_unknown=no
        break
      fi
    done
    [ "$all_unknown" = yes ] && compile_absent=yes
  fi

  : >"$tmp/absent-search.err"
  local absent_hits=0 hits literal
  for literal in "${absent_literals[@]}"; do
    hits="$(count_literal "$literal" "$tmp/absent-search.err")"
    absent_hits=$((absent_hits + hits))
  done
  [ -s "$tmp/absent-search.err" ] &&
    setup_error "the declaration search detector failed" "$(head -n 5 "$tmp/absent-search.err" | tr '\n' ' ')"
  local source_absent=no
  [ "$absent_hits" -eq 0 ] && source_absent=yes

  : >"$tmp/control-search.err"
  local control_hits
  for literal in "${control_literals[@]}"; do
    control_hits="$(count_literal "$literal" "$tmp/control-search.err")"
    [ "$control_hits" -gt 0 ] ||
      setup_error "the declaration search control found no hits for ${literal}"
  done
  [ -s "$tmp/control-search.err" ] &&
    setup_error "the control declaration search detector failed" "$(head -n 5 "$tmp/control-search.err" | tr '\n' ' ')"

  printf 'record:streammailboxbase|case=BASE|compileAbsent=%s|sourceAbsent=%s|controlCompile=resolved|controlSource=present\n' \
    "$compile_absent" "$source_absent"
  if [ "$compile_absent" = yes ] && [ "$source_absent" = yes ]; then
    exit 0
  fi
  exit 1
}

if [ "$scenario" = BASE ]; then
  run_base
fi

if [ "$scenario" = AP7 ]; then
  run_ap_scenario ap7_fields expected_ap7
else
  run_ap_scenario ap8_fields expected_ap8
fi

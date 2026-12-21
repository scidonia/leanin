#!/usr/bin/env bash
#
# Reusable owner-lane await-slot contract. See tests/await-slot-contract.md.
#
#   nix develop -c bash tests/await-slot-contract.sh AP2
#   nix develop -c bash tests/await-slot-contract.sh AP3
#   nix develop -c bash tests/await-slot-contract.sh BASE
#
# AP2 and AP3 build the LeanIn static library, the native archives and the core static export, compile the
# standalone driver in tests/await-slot-contract.lean from stdin with `lake env lean --stdin -c` into a
# temporary directory, link it there with `lake env leanc`, and run the selected scenario under a watchdog.
# BASE observes the intended public surface on the tree that contains this fixture with a compile probe, an
# exact literal declaration search, and same-run controls on both detectors; it does not use the driver.
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds, or BASE's absence and controls hold
#   1  the selected scenario's own Then failed from the record's named fields, or BASE observed the intended
#      surface present
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing record
#      or field, malformed record or field value, failed parser or detector control, setup failure, or watchdog

set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'await-slot-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'await-slot-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly run_watchdog="${LEANIN_AWAIT_SLOT_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_AWAIT_SLOT_BUILD_WATCHDOG:-1800}"

case "$scenario" in
AP2 | AP3 | BASE) ;;
*)
  printf 'await-slot-contract: SETUP ERROR: usage: %s AP2|AP3|BASE\n' "$0" >&2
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

tmp="$(mktemp -d)" || {
  printf 'await-slot-contract: SETUP ERROR: cannot create a temporary directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

# --- record grammar and parsers ---------------------------------------------------------------------

readonly -a ap2_fields=(
  slotInitial slotDeferredPending slotResetWhilePending slotCompleteFirst
  slotValueFirst slotDeliveredCount slotDeliveredValue slotCompleteSecond
  slotValueSecond slotInlineBeforeReturn slotInlineValue slotResetAfterValue
  slotResetValueAfter slotResetEmpty slotCancelPending slotCancelRemoved
  slotCancelAwaitCount slotCanceledCompleteFirst slotCanceledDelivered
  awaitFirstStart awaitBusyResult awaitBusySecondOpRuns awaitFirstValue
  awaitFirstContinuationCount awaitFirstContinuationWorker awaitSecondStart
  awaitSecondValue awaitSecondContinuationCount awaitSecondContinuationWorker
  awaitNoOwnerResult awaitNoOwnerOpRuns awaitPostRefusalStart
  awaitPostRefusalContinuationCount awaitPostRefusalValue)

readonly -a ap3_fields=(
  stopStart stopContinuationCount stopAbortCount stopAbortIsClosedError
  stopAbortMessage stopAbortWorker stopPostStart stopPostStartOpRuns
  stopRepeatAbortCount refusedStart refusedStopPublished refusedCompletionCalled
  refusedPostCompletionStart refusedContinuationCount refusedAbortCount
  refusedAbortIsClosedError refusedAbortWorker refusedPostAbortStart cancelStart
  cancelCallerTokenSet cancelCompletionCalled cancelContinuationCount cancelAbortCount
  cancelPostCompletionStart cancelPostContinuationCount cancelPostContinuationWorker
  cancelPostValue throwStartThrew throwMessage throwAbortCount throwPostStart
  throwPostContinuationCount throwPostContinuationWorker throwPostValue)

readonly expected_ap2='record:awaitslot|case=AP2|slotInitial=none|slotDeferredPending=yes|slotResetWhilePending=no|slotCompleteFirst=yes|slotValueFirst=some:7|slotDeliveredCount=1|slotDeliveredValue=7|slotCompleteSecond=no|slotValueSecond=some:7|slotInlineBeforeReturn=yes|slotInlineValue=7|slotResetAfterValue=yes|slotResetValueAfter=none|slotResetEmpty=yes|slotCancelPending=yes|slotCancelRemoved=yes|slotCancelAwaitCount=0|slotCanceledCompleteFirst=yes|slotCanceledDelivered=no|awaitFirstStart=ok|awaitBusyResult=error:busy|awaitBusySecondOpRuns=no|awaitFirstValue=41|awaitFirstContinuationCount=1|awaitFirstContinuationWorker=0|awaitSecondStart=ok|awaitSecondValue=42|awaitSecondContinuationCount=1|awaitSecondContinuationWorker=0|awaitNoOwnerResult=error:noOwnerCapability|awaitNoOwnerOpRuns=no|awaitPostRefusalStart=ok|awaitPostRefusalContinuationCount=1|awaitPostRefusalValue=43'

readonly expected_ap3='record:awaitslot|case=AP3|stopStart=ok|stopContinuationCount=0|stopAbortCount=1|stopAbortIsClosedError=yes|stopAbortMessage=AwaitSlot:_the_owner_stopped_before_the_await_settled|stopAbortWorker=0|stopPostStart=error:closed|stopPostStartOpRuns=no|stopRepeatAbortCount=1|refusedStart=ok|refusedStopPublished=yes|refusedCompletionCalled=yes|refusedPostCompletionStart=error:closed|refusedContinuationCount=0|refusedAbortCount=1|refusedAbortIsClosedError=yes|refusedAbortWorker=0|refusedPostAbortStart=error:closed|cancelStart=ok|cancelCallerTokenSet=yes|cancelCompletionCalled=yes|cancelContinuationCount=0|cancelAbortCount=0|cancelPostCompletionStart=ok|cancelPostContinuationCount=1|cancelPostContinuationWorker=0|cancelPostValue=44|throwStartThrew=yes|throwMessage=await-slot-sync-throw|throwAbortCount=0|throwPostStart=ok|throwPostContinuationCount=1|throwPostContinuationWorker=0|throwPostValue=45'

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

validate_value() {
  local key="$1" val="$2" n
  case "$val" in
  '' | *[[:space:]]*) return 1 ;;
  esac
  case "$val" in
  *'|'*) return 1 ;;
  esac
  case "$key" in
  slotDeferredPending | slotResetWhilePending | slotCompleteFirst | slotCompleteSecond | \
    slotInlineBeforeReturn | slotResetAfterValue | slotResetEmpty | slotCancelPending | \
    slotCancelRemoved | slotCanceledCompleteFirst | slotCanceledDelivered | \
    awaitBusySecondOpRuns | awaitNoOwnerOpRuns | \
    stopAbortIsClosedError | stopPostStartOpRuns | refusedStopPublished | \
    refusedCompletionCalled | refusedAbortIsClosedError | cancelCallerTokenSet | \
    cancelCompletionCalled | throwStartThrew)
    case "$val" in yes | no) return 0 ;; *) return 1 ;; esac
    ;;
  slotInitial | slotValueFirst | slotValueSecond | slotResetValueAfter)
    case "$val" in
    none) return 0 ;;
    some:*)
      n="${val#some:}"
      is_nat "$n"
      return $?
      ;;
    *) return 1 ;;
    esac
    ;;
  awaitFirstStart | awaitBusyResult | awaitSecondStart | awaitNoOwnerResult | \
    awaitPostRefusalStart | stopStart | stopPostStart | refusedStart | \
    refusedPostCompletionStart | refusedPostAbortStart | cancelStart | \
    cancelPostCompletionStart | throwPostStart)
    case "$val" in ok | error:busy | error:noOwnerCapability | error:closed) return 0 ;; *) return 1 ;; esac
    ;;
  stopAbortMessage | throwMessage)
    return 0
    ;;
  *)
    is_nat "$val"
    ;;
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
  if validate_record_body "${first_key}=bad_value" "${keys[@]}" 2>/dev/null; then
    setup_error "parser self-test: the value validator accepted a malformed first field"
  fi
  if ! is_nat 12 || is_nat 12x || is_nat ""; then
    setup_error "parser self-test: the decimal predicate failed its positive or negative control"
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

# --- AP2 and AP3: build and run the standalone driver -------------------------------------------------

driver_built=""
build_driver() {
  [ -n "$driver_built" ] && return 0
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" "$(tail -n 40 "$tmp/build.log")"
  [ -f tests/await-slot-contract.lean ] ||
    setup_error "tests/await-slot-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/awaitSlotContract.c" \
    <tests/await-slot-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the await-slot contract driver did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/awaitSlotContract.c" ] ||
    setup_error "the await-slot contract driver produced no C output"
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
  bounded_build lake env leanc -o "$tmp/awaitSlotContract" "$tmp/awaitSlotContract.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${archives[@]}" -luv \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the await-slot contract driver did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/awaitSlotContract" ] ||
    setup_error "the await-slot contract driver executable was not produced"
  driver_built=1
}

run_ap_scenario() {
  local fields_var="$1" expected_var="$2"
  local -n fields="$fields_var" expected="$expected_var"
  local prefix="record:awaitslot|case=${scenario}|"
  self_test_parser "$expected" "$prefix" "${fields[@]}"
  build_driver
  local out="$tmp/${scenario}.out" err="$tmp/${scenario}.err" status=0
  timeout "$run_watchdog" "$tmp/awaitSlotContract" "$scenario" >"$out" 2>"$err" || status=$?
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
  validate_record_body "$body" "${fields[@]}" ||
    setup_error "${scenario}: a record field value is malformed" "record=[$body]"
  reject_near_misses "$body" "${fields[@]}"
  printf '%s\n' "$line"
  assert_expected "$body" "${expected#"$prefix"}"
  printf '%s: fields and controls hold\n' "$scenario" >&2
}

# --- BASE: compile probe, declaration search, detector-validity controls ----------------------------

readonly -a absent_names=(
  LeanIn.Task.Slot
  LeanIn.Task.Slot.new
  LeanIn.Task.Slot.complete
  LeanIn.Task.Slot.value?
  LeanIn.Task.Slot.reset
  LeanIn.Task.Slot.await
  LeanIn.Runtime.AwaitSlot
  LeanIn.Runtime.AwaitSlot.new
  LeanIn.Runtime.AwaitSlot.start
  LeanIn.Runtime.AwaitSlot.closedError
  LeanIn.Runtime.AwaitSlotRefusal
  LeanIn.Runtime.AwaitSlotRefusal.busy
  LeanIn.Runtime.AwaitSlotRefusal.noOwnerCapability
  LeanIn.Runtime.AwaitSlotRefusal.closed
)

readonly -a absent_literals=(
  'LeanIn.Runtime.AwaitSlot'
  'AwaitSlotRefusal'
  'AwaitSlot.start'
  'LeanIn.Task.Slot'
  'namespace Slot'
  'Slot.complete'
  'Slot.reset'
  'Slot.await'
)

readonly -a control_literals=(
  'Task.Join'
  'Task.Async'
  'Task.Cancel'
  'OwnerStop'
  'PinnedConn.route'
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
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib"
  command -v "${CC:-cc}" >/dev/null 2>&1 || setup_error "C compiler is absent"
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$tmp/base-loader.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/base-cc.log" 2>&1 ||
    setup_error "the probe interpreter library did not build" "$(tail -n 20 "$tmp/base-cc.log")"

  cat >"$tmp/base-absent.lean" <<'LEAN'
import LeanIn
#check LeanIn.Task.Slot
#check LeanIn.Task.Slot.new
#check LeanIn.Task.Slot.complete
#check LeanIn.Task.Slot.value?
#check LeanIn.Task.Slot.reset
#check LeanIn.Task.Slot.await
#check LeanIn.Runtime.AwaitSlot
#check LeanIn.Runtime.AwaitSlot.new
#check LeanIn.Runtime.AwaitSlot.start
#check LeanIn.Runtime.AwaitSlot.closedError
#check LeanIn.Runtime.AwaitSlotRefusal
#check LeanIn.Runtime.AwaitSlotRefusal.busy
#check LeanIn.Runtime.AwaitSlotRefusal.noOwnerCapability
#check LeanIn.Runtime.AwaitSlotRefusal.closed
LEAN

  cat >"$tmp/base-control.lean" <<'LEAN'
import LeanIn
#check LeanIn.Task.Join.new
#check LeanIn.Task.Async.await
#check LeanIn.Task.Cancel.new
#check LeanIn.Task.Cancel.set
#check LeanIn.Sched.Executor.OwnerStop.register
#check LeanIn.Sched.Executor.OwnerStop.commitOwner
#check LeanIn.Runtime.PinnedConn.route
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
    if ! grep -Eq 'Unknown identifier|unknown constant' "$tmp/base-absent.log"; then
      setup_error "the absence compile probe failed for a non-absence reason" \
        "$(tail -n 20 "$tmp/base-absent.log")"
    fi
    local all_unknown=yes name
    for name in "${absent_names[@]}"; do
      if ! grep -E 'Unknown identifier|unknown constant' "$tmp/base-absent.log" |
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

  printf 'record:awaitslotbase|case=BASE|compileAbsent=%s|sourceAbsent=%s|controlCompile=resolved|controlSource=present\n' \
    "$compile_absent" "$source_absent"
  if [ "$compile_absent" = yes ] && [ "$source_absent" = yes ]; then
    exit 0
  fi
  exit 1
}

if [ "$scenario" = BASE ]; then
  run_base
fi

if [ "$scenario" = AP2 ]; then
  run_ap_scenario ap2_fields expected_ap2
else
  run_ap_scenario ap3_fields expected_ap3
fi

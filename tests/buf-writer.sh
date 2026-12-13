#!/usr/bin/env bash
# Buffered-writer checks: see tests/buf-writer.md.
#
#   nix develop -c bash tests/buf-writer.sh threshold
#   nix develop -c bash tests/buf-writer.sh zero-threshold
#   nix develop -c bash tests/buf-writer.sh flush
#   nix develop -c bash tests/buf-writer.sh flush-error
#   nix develop -c bash tests/buf-writer.sh partial-zero
#   nix develop -c bash tests/buf-writer.sh close-order
#   nix develop -c bash tests/buf-writer.sh close-failure
#   nix develop -c bash tests/buf-writer.sh closed
#   nix develop -c bash tests/buf-writer.sh overlap
#   nix develop -c bash tests/buf-writer.sh write-error
#   nix develop -c bash tests/buf-writer.sh cancel-parked
#
# The fixture is local only: a deterministic in-process fake carrier that records the bytes it accepted, the
# carrier write calls that carried them, its flush and close calls, and an ordered event log. A scripted write
# plan can accept a chosen prefix, accept zero bytes, or fail with a fixed typed error. The overlap check parks
# the first carrier write on a Join, so an overlapping operation is deterministic. No check reaches an external
# network or reads a live clock. Exit statuses classify a run:
#   0   the check passed
#   1   the check's own Then failed (a missing, repeated, malformed or empty record or field)
#   2   setup only (a missing executable or an unusable invocation, or GNU timeout failing to run the subject,
#       statuses 125-127)
#   124 the subject outlived the bounded invocation (subject watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'buf-writer: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/bufWriterTest"

setup_error() {
  printf 'buf-writer: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <check> <detail>...
  printf 'buf-writer: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <check> <detail>...
  printf 'buf-writer: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# subject_status <check> <rc> <stdout> <stderr file> — a zero subject exit proceeds to the check's own Then.
# A nonzero one is classified instead: 124 is the subject outliving the watchdog and 137 is a SIGKILL termination;
# both are reported distinctly and are neither a Then failure nor a setup failure. GNU timeout's own execution
# errors (125-127) are setup failures. An explicit `bufWriterTest|<mode>|error=...` record on stderr is a
# top-level subject IO/setup failure, not a Then mismatch, so it exits 2. Every other nonzero exit is the
# subject's observable outcome and fails the check's own Then.
subject_status() {
  local id="$1" rc="$2" out="$3" errfile="$4" err failure
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$id" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$id" "stdout: [$out]" "stderr: [$err]" ;;
  125 | 126 | 127)
    setup_error "$id: GNU timeout could not run the subject (exit $rc)" "stdout: [$out]" "stderr: [$err]"
    ;;
  *)
    failure="$(printf '%s\n' "$err" | grep -E '^bufWriterTest\|[a-z-]+\|error=' | head -n 1 || true)"
    if [ -n "$failure" ]; then
      setup_error "$id: the subject reported a top-level IO failure (exit $rc): $failure" \
        "stdout: [$out]" "stderr: [$err]"
    fi
    then_failed "$id: the subject exited $rc: stdout=[$out] stderr=[$err]"
    ;;
  esac
}

[ "$#" -eq 1 ] ||
  setup_error "expected one check name" \
    "usage: nix develop -c bash tests/buf-writer.sh <threshold|zero-threshold|flush|flush-error|partial-zero|close-order|close-failure|closed|overlap|write-error|cancel-parked>"
check="$1"

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build bufWriterTest"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- record reading ------------------------------------------------------------------------------

# tokens <record> — the |-separated fields of a record, one per line.
tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

# field <key> <record> — the record's single nonempty `key=` value. Absent, repeated or empty fails, so a value
# is never bound from a neighbouring field or a repeat of the key.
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

# bound_field <variable> <key> <record> <what> — bind the subject record's single nonempty `key` value. A
# missing, repeated or empty subject field is an observable outcome, so it fails the check's own Then.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    then_failed "$what has no single nonempty $key field (record: [$rec])"
  printf -v "$var" '%s' "$val"
}

# only_record <output> <prefix> <what> — the one structured record on that stream. A subject that prints none,
# or more than one, has an observable outcome, so this fails the check's own Then.
only_record() {
  local output="$1" prefix="$2" what="$3"
  local -a lines=()
  mapfile -t lines <<< "$output"
  [ "${#lines[@]}" -eq 1 ] && [[ "${lines[0]}" == "$prefix"* ]] ||
    then_failed "$what did not print exactly one $prefix record (output: [$output])"
  printf '%s' "${lines[0]}"
}

# expect_field <record> <key> <value> <what> — the record's named field equals the expected value.
expect_field() {
  local rec="$1" key="$2" want="$3" what="$4" got
  bound_field got "$key" "$rec" "$what"
  [ "$got" = "$want" ] ||
    then_failed "$what: $key=[$got] expected [$want] (record: [$rec])"
}

# --- checks --------------------------------------------------------------------------------------

threshold() {
  local out rc rec
  out="$(bounded "$EXE" threshold 2>"$tmp/threshold.err")"
  rc=$?
  subject_status threshold "$rc" "$out" "$tmp/threshold.err"
  rec="$(only_record "$out" "bufWriterTest|threshold|" threshold)"
  expect_field "$rec" first ok:2 threshold
  expect_field "$rec" firstWritten none threshold
  expect_field "$rec" firstWrites 0 threshold
  expect_field "$rec" second ok:3 threshold
  expect_field "$rec" submitted abcde threshold
  expect_field "$rec" submits 1 threshold
  note "threshold|ok|$rec"
}

zero_threshold() {
  local out rc rec
  out="$(bounded "$EXE" zero-threshold 2>"$tmp/zero-threshold.err")"
  rc=$?
  subject_status zero-threshold "$rc" "$out" "$tmp/zero-threshold.err"
  rec="$(only_record "$out" "bufWriterTest|zero-threshold|" zero-threshold)"
  expect_field "$rec" first ok:2 zero-threshold
  expect_field "$rec" afterFirst ab zero-threshold
  expect_field "$rec" firstSubmits 1 zero-threshold
  expect_field "$rec" second ok:2 zero-threshold
  expect_field "$rec" afterSecond abcd zero-threshold
  expect_field "$rec" secondSubmits 2 zero-threshold
  note "zero-threshold|ok|$rec"
}

flush() {
  local out rc rec
  out="$(bounded "$EXE" flush 2>"$tmp/flush.err")"
  rc=$?
  subject_status flush "$rc" "$out" "$tmp/flush.err"
  rec="$(only_record "$out" "bufWriterTest|flush|" flush)"
  expect_field "$rec" write ok:5 flush
  expect_field "$rec" buffered none flush
  expect_field "$rec" flush ok flush
  expect_field "$rec" submitted flush flush
  expect_field "$rec" flushes 1 flush
  expect_field "$rec" events write:flush,flush flush
  note "flush|ok|$rec"
}

flush_error() {
  local out rc rec
  out="$(bounded "$EXE" flush-error 2>"$tmp/flush-error.err")"
  rc=$?
  subject_status flush-error "$rc" "$out" "$tmp/flush-error.err"
  rec="$(only_record "$out" "bufWriterTest|flush-error|" flush-error)"
  expect_field "$rec" write ok:4 flush-error
  expect_field "$rec" buffered none flush-error
  expect_field "$rec" flush stream:flush-refused flush-error
  expect_field "$rec" submitted data flush-error
  expect_field "$rec" flushes 0 flush-error
  expect_field "$rec" events write:data,flush-failed flush-error
  expect_field "$rec" secondWrite stream:flush-refused flush-error
  expect_field "$rec" secondWritten data flush-error
  expect_field "$rec" secondWriteCalls 1 flush-error
  expect_field "$rec" secondFlush stream:flush-refused flush-error
  expect_field "$rec" secondFlushCalls 1 flush-error
  expect_field "$rec" closeAfterStored stream:flush-refused flush-error
  expect_field "$rec" closeAfterStoredAttempts 1 flush-error
  expect_field "$rec" closeAfterStoredWriteCalls 1 flush-error
  expect_field "$rec" closeAfterStoredFlushCalls 1 flush-error
  expect_field "$rec" closeAfterStoredEvents write:data,flush-failed,close flush-error
  expect_field "$rec" postCloseWrite closed flush-error
  expect_field "$rec" postCloseFlush closed flush-error
  expect_field "$rec" reClose ok flush-error
  expect_field "$rec" reCloseAttempts 1 flush-error
  expect_field "$rec" drainFail stream:write-refused flush-error
  expect_field "$rec" drainFailBuffered none flush-error
  expect_field "$rec" drainFailOffered data flush-error
  expect_field "$rec" drainFailWriteCalls 1 flush-error
  expect_field "$rec" drainFailFlushCalls 0 flush-error
  expect_field "$rec" drainFailEvents write-failed:write-refused,close flush-error
  expect_field "$rec" drainFailSecondWrite stream:write-refused flush-error
  expect_field "$rec" drainFailSecondWriteCalls 1 flush-error
  expect_field "$rec" drainFailSecondFlush stream:write-refused flush-error
  expect_field "$rec" drainFailSecondFlushCalls 0 flush-error
  expect_field "$rec" drainFailClose stream:write-refused flush-error
  expect_field "$rec" drainFailCloseAttempts 1 flush-error
  expect_field "$rec" drainFailCloseWriteCalls 1 flush-error
  expect_field "$rec" drainFailCloseFlushCalls 0 flush-error
  expect_field "$rec" drainFailCloseEvents write-failed:write-refused,close flush-error
  expect_field "$rec" drainFailPostWrite closed flush-error
  expect_field "$rec" drainFailPostFlush closed flush-error
  expect_field "$rec" drainFailReClose ok flush-error
  expect_field "$rec" drainFailReCloseAttempts 1 flush-error
  note "flush-error|ok|$rec"
}

partial_zero() {
  local out rc rec
  out="$(bounded "$EXE" partial-zero 2>"$tmp/partial-zero.err")"
  rc=$?
  subject_status partial-zero "$rc" "$out" "$tmp/partial-zero.err"
  rec="$(only_record "$out" "bufWriterTest|partial-zero|" partial-zero)"
  expect_field "$rec" first noProgress partial-zero
  expect_field "$rec" firstSubmitted ab partial-zero
  expect_field "$rec" firstWriteCalls 2 partial-zero
  expect_field "$rec" firstFlushes 0 partial-zero
  expect_field "$rec" firstEvents write:ab,write:0 partial-zero
  expect_field "$rec" retry ok partial-zero
  expect_field "$rec" retrySubmitted abcd partial-zero
  expect_field "$rec" retryWriteCalls 3 partial-zero
  expect_field "$rec" retryFlushes 1 partial-zero
  expect_field "$rec" retryEvents write:ab,write:0,write:cd,flush partial-zero
  note "partial-zero|ok|$rec"
}

close_order() {
  local out rc rec
  out="$(bounded "$EXE" close-order 2>"$tmp/close-order.err")"
  rc=$?
  subject_status close-order "$rc" "$out" "$tmp/close-order.err"
  rec="$(only_record "$out" "bufWriterTest|close-order|" close-order)"
  expect_field "$rec" write ok:3 close-order
  expect_field "$rec" pending none close-order
  expect_field "$rec" close ok close-order
  expect_field "$rec" submitted bye close-order
  expect_field "$rec" flushes 1 close-order
  expect_field "$rec" events write:bye,flush,close close-order
  expect_field "$rec" closeAttempts 1 close-order
  note "close-order|ok|$rec"
}

close_failure() {
  local out rc rec
  out="$(bounded "$EXE" close-failure 2>"$tmp/close-failure.err")"
  rc=$?
  subject_status close-failure "$rc" "$out" "$tmp/close-failure.err"
  rec="$(only_record "$out" "bufWriterTest|close-failure|" close-failure)"
  expect_field "$rec" prefix stream:write-refused close-failure
  expect_field "$rec" prefixWritten ab close-failure
  expect_field "$rec" prefixWriteCalls 2 close-failure
  expect_field "$rec" prefixFlushCalls 0 close-failure
  expect_field "$rec" prefixCloseAttempts 1 close-failure
  expect_field "$rec" prefixEvents write:ab,write-failed:write-refused,close close-failure
  expect_field "$rec" noProgress noProgress close-failure
  expect_field "$rec" noProgressWritten none close-failure
  expect_field "$rec" noProgressWriteCalls 1 close-failure
  expect_field "$rec" noProgressFlushCalls 0 close-failure
  expect_field "$rec" noProgressCloseAttempts 1 close-failure
  expect_field "$rec" noProgressEvents write:0,close close-failure
  expect_field "$rec" flushError stream:flush-refused close-failure
  expect_field "$rec" flushErrorWritten data close-failure
  expect_field "$rec" flushErrorFlushCalls 1 close-failure
  expect_field "$rec" flushErrorCloseAttempts 1 close-failure
  expect_field "$rec" flushErrorEvents write:data,flush-failed,close close-failure
  expect_field "$rec" closeErrorStored stream:write-refused close-failure
  expect_field "$rec" closeError stream:close-refused close-failure
  expect_field "$rec" closeErrorWritten ab close-failure
  expect_field "$rec" closeErrorWriteCalls 2 close-failure
  expect_field "$rec" closeErrorFlushCalls 0 close-failure
  expect_field "$rec" closeErrorCloseAttempts 1 close-failure
  expect_field "$rec" closeErrorEvents write:ab,write-failed:write-refused,close-failed close-failure
  expect_field "$rec" noProgressCloseError stream:close-refused close-failure
  expect_field "$rec" noProgressCloseErrorWritten none close-failure
  expect_field "$rec" noProgressCloseErrorWriteCalls 1 close-failure
  expect_field "$rec" noProgressCloseErrorFlushCalls 0 close-failure
  expect_field "$rec" noProgressCloseErrorAttempts 1 close-failure
  expect_field "$rec" noProgressCloseErrorEvents write:0,close-failed close-failure
  expect_field "$rec" drainAndCloseFail stream:close-refused close-failure
  expect_field "$rec" drainAndCloseFailWritten none close-failure
  expect_field "$rec" drainAndCloseFailWriteCalls 1 close-failure
  expect_field "$rec" drainAndCloseFailFlushCalls 0 close-failure
  expect_field "$rec" drainAndCloseFailCloseAttempts 1 close-failure
  expect_field "$rec" drainAndCloseFailEvents write-failed:write-refused,close-failed close-failure
  expect_field "$rec" drainAndCloseFailPostWrite closed close-failure
  expect_field "$rec" drainAndCloseFailPostFlush closed close-failure
  expect_field "$rec" drainAndCloseFailReClose ok close-failure
  expect_field "$rec" drainAndCloseFailReCloseAttempts 1 close-failure
  expect_field "$rec" flushAndCloseFail stream:close-refused close-failure
  expect_field "$rec" flushAndCloseFailWritten data close-failure
  expect_field "$rec" flushAndCloseFailWriteCalls 1 close-failure
  expect_field "$rec" flushAndCloseFailFlushCalls 1 close-failure
  expect_field "$rec" flushAndCloseFailCloseAttempts 1 close-failure
  expect_field "$rec" flushAndCloseFailEvents write:data,flush-failed,close-failed close-failure
  expect_field "$rec" flushAndCloseFailPostWrite closed close-failure
  expect_field "$rec" flushAndCloseFailPostFlush closed close-failure
  expect_field "$rec" flushAndCloseFailReClose ok close-failure
  expect_field "$rec" flushAndCloseFailReCloseAttempts 1 close-failure
  note "close-failure|ok|$rec"
}

closed() {
  local out rc rec
  out="$(bounded "$EXE" closed 2>"$tmp/closed.err")"
  rc=$?
  subject_status closed "$rc" "$out" "$tmp/closed.err"
  rec="$(only_record "$out" "bufWriterTest|closed|" closed)"
  expect_field "$rec" write ok:7 closed
  expect_field "$rec" afterWrite control closed
  expect_field "$rec" writeCallsAfterWrite 1 closed
  expect_field "$rec" firstClose ok closed
  expect_field "$rec" writeAfter closed closed
  expect_field "$rec" flushAfter closed closed
  expect_field "$rec" reClose ok closed
  expect_field "$rec" writeCalls 1 closed
  expect_field "$rec" flushCalls 1 closed
  expect_field "$rec" flushes 1 closed
  expect_field "$rec" closeAttempts 1 closed
  expect_field "$rec" events write:control,flush,close closed
  note "closed|ok|$rec"
}

overlap() {
  local out rc rec
  out="$(bounded "$EXE" overlap 2>"$tmp/overlap.err")"
  rc=$?
  subject_status overlap "$rc" "$out" "$tmp/overlap.err"
  rec="$(only_record "$out" "bufWriterTest|overlap|" overlap)"
  expect_field "$rec" write busy overlap
  expect_field "$rec" flush busy overlap
  expect_field "$rec" close busy overlap
  expect_field "$rec" whileParked none overlap
  expect_field "$rec" whileWriteCalls 0 overlap
  expect_field "$rec" whileFlushCalls 0 overlap
  expect_field "$rec" whileCloseCalls 0 overlap
  expect_field "$rec" first ok:4 overlap
  expect_field "$rec" submitted hold overlap
  expect_field "$rec" submits 1 overlap
  expect_field "$rec" controlFlush ok overlap
  expect_field "$rec" controlClose ok overlap
  expect_field "$rec" flushes 2 overlap
  expect_field "$rec" closeAttempts 1 overlap
  expect_field "$rec" events write:hold,flush,flush,close overlap
  note "overlap|ok|$rec"
}

write_error() {
  local out rc rec
  out="$(bounded "$EXE" write-error 2>"$tmp/write-error.err")"
  rc=$?
  subject_status write-error "$rc" "$out" "$tmp/write-error.err"
  rec="$(only_record "$out" "bufWriterTest|write-error|" write-error)"
  expect_field "$rec" controlWrite ok:4 write-error
  expect_field "$rec" controlWritten test write-error
  expect_field "$rec" controlWriteCalls 1 write-error
  expect_field "$rec" controlFlush ok write-error
  expect_field "$rec" controlFlushCalls 1 write-error
  expect_field "$rec" controlEvents write:test,flush write-error
  expect_field "$rec" storedWrite stream:write-refused write-error
  expect_field "$rec" storedWritten testab write-error
  expect_field "$rec" storedWrites 2 write-error
  expect_field "$rec" storedWriteCalls 2 write-error
  expect_field "$rec" secondWrite stream:write-refused write-error
  expect_field "$rec" secondWritten testab write-error
  expect_field "$rec" secondWriteCalls 2 write-error
  expect_field "$rec" secondFlush stream:write-refused write-error
  expect_field "$rec" secondFlushCalls 1 write-error
  expect_field "$rec" closeAfterStored stream:write-refused write-error
  expect_field "$rec" closeAfterStoredAttempts 1 write-error
  expect_field "$rec" closeAfterStoredWriteCalls 2 write-error
  expect_field "$rec" closeAfterStoredFlushCalls 1 write-error
  expect_field "$rec" closeAfterStoredEvents write:test,flush,write-failed-after:ab:write-refused,close write-error
  expect_field "$rec" reCloseAfterStored ok write-error
  expect_field "$rec" reCloseAfterStoredAttempts 1 write-error
  expect_field "$rec" postCloseWrite closed write-error
  expect_field "$rec" postCloseFlush closed write-error
  note "write-error|ok|$rec"
}

cancel_parked() {
  local out rc rec
  out="$(bounded "$EXE" cancel-parked 2>"$tmp/cancel-parked.err")"
  rc=$?
  subject_status cancel-parked "$rc" "$out" "$tmp/cancel-parked.err"
  rec="$(only_record "$out" "bufWriterTest|cancel-parked|" cancel-parked)"
  expect_field "$rec" controlWrite ok:7 cancel-parked
  expect_field "$rec" controlFlush ok cancel-parked
  expect_field "$rec" controlClose ok cancel-parked
  expect_field "$rec" controlWritten control cancel-parked
  expect_field "$rec" controlWriteCalls 1 cancel-parked
  expect_field "$rec" controlFlushCalls 2 cancel-parked
  expect_field "$rec" controlCloseCalls 1 cancel-parked
  expect_field "$rec" controlEvents write:control,flush,flush,close cancel-parked
  expect_field "$rec" writeCaseCancelled stream:cancel-sentinel cancel-parked
  expect_field "$rec" writeCaseWrite busy cancel-parked
  expect_field "$rec" writeCaseFlush busy cancel-parked
  expect_field "$rec" writeCaseClose busy cancel-parked
  expect_field "$rec" writeCaseWrittenBefore none cancel-parked
  expect_field "$rec" writeCaseWriteCallsBefore 0 cancel-parked
  expect_field "$rec" writeCaseFlushCallsBefore 0 cancel-parked
  expect_field "$rec" writeCaseCloseCallsBefore 0 cancel-parked
  expect_field "$rec" writeCaseEventsBefore none cancel-parked
  expect_field "$rec" writeCaseTurnWritten none cancel-parked
  expect_field "$rec" writeCaseTurnWriteCalls 0 cancel-parked
  expect_field "$rec" writeCaseTurnFlushCalls 0 cancel-parked
  expect_field "$rec" writeCaseTurnCloseCalls 0 cancel-parked
  expect_field "$rec" writeCaseTurnEvents none cancel-parked
  expect_field "$rec" writeCaseWritten none cancel-parked
  expect_field "$rec" writeCaseWriteCalls 0 cancel-parked
  expect_field "$rec" writeCaseFlushCalls 0 cancel-parked
  expect_field "$rec" writeCaseCloseCalls 0 cancel-parked
  expect_field "$rec" writeCaseEvents none cancel-parked
  expect_field "$rec" flushCaseCancelled stream:cancel-sentinel cancel-parked
  expect_field "$rec" flushCaseWrite busy cancel-parked
  expect_field "$rec" flushCaseFlush busy cancel-parked
  expect_field "$rec" flushCaseClose busy cancel-parked
  expect_field "$rec" flushCaseWrittenBefore data cancel-parked
  expect_field "$rec" flushCaseWriteCallsBefore 1 cancel-parked
  expect_field "$rec" flushCaseFlushCallsBefore 0 cancel-parked
  expect_field "$rec" flushCaseCloseCallsBefore 0 cancel-parked
  expect_field "$rec" flushCaseEventsBefore write:data cancel-parked
  expect_field "$rec" flushCaseTurnWritten data cancel-parked
  expect_field "$rec" flushCaseTurnWriteCalls 1 cancel-parked
  expect_field "$rec" flushCaseTurnFlushCalls 0 cancel-parked
  expect_field "$rec" flushCaseTurnCloseCalls 0 cancel-parked
  expect_field "$rec" flushCaseTurnEvents write:data cancel-parked
  expect_field "$rec" flushCaseWritten data cancel-parked
  expect_field "$rec" flushCaseWriteCalls 1 cancel-parked
  expect_field "$rec" flushCaseFlushCalls 0 cancel-parked
  expect_field "$rec" flushCaseCloseCalls 0 cancel-parked
  expect_field "$rec" flushCaseEvents write:data cancel-parked
  expect_field "$rec" closeCaseCancelled stream:cancel-sentinel cancel-parked
  expect_field "$rec" closeCaseWrite busy cancel-parked
  expect_field "$rec" closeCaseFlush busy cancel-parked
  expect_field "$rec" closeCaseClose busy cancel-parked
  expect_field "$rec" closeCaseWrittenBefore data cancel-parked
  expect_field "$rec" closeCaseWriteCallsBefore 1 cancel-parked
  expect_field "$rec" closeCaseFlushCallsBefore 1 cancel-parked
  expect_field "$rec" closeCaseCloseCallsBefore 0 cancel-parked
  expect_field "$rec" closeCaseEventsBefore write:data,flush cancel-parked
  expect_field "$rec" closeCaseTurnWritten data cancel-parked
  expect_field "$rec" closeCaseTurnWriteCalls 1 cancel-parked
  expect_field "$rec" closeCaseTurnFlushCalls 1 cancel-parked
  expect_field "$rec" closeCaseTurnCloseCalls 0 cancel-parked
  expect_field "$rec" closeCaseTurnEvents write:data,flush cancel-parked
  expect_field "$rec" closeCaseWritten data cancel-parked
  expect_field "$rec" closeCaseWriteCalls 1 cancel-parked
  expect_field "$rec" closeCaseFlushCalls 1 cancel-parked
  expect_field "$rec" closeCaseCloseCalls 0 cancel-parked
  expect_field "$rec" closeCaseEvents write:data,flush cancel-parked
  note "cancel-parked|ok|$rec"
}

case "$check" in
threshold) threshold ;;
zero-threshold) zero_threshold ;;
flush) flush ;;
flush-error) flush_error ;;
partial-zero) partial_zero ;;
close-order) close_order ;;
close-failure) close_failure ;;
closed) closed ;;
overlap) overlap ;;
write-error) write_error ;;
cancel-parked) cancel_parked ;;
*)
  setup_error "unknown check name: $check" \
    "usage: nix develop -c bash tests/buf-writer.sh <threshold|zero-threshold|flush|flush-error|partial-zero|close-order|close-failure|closed|overlap|write-error|cancel-parked>"
  ;;
esac

#!/usr/bin/env bash
# Pipe-pair contract checks: see tests/pipe.md.
#
#   nix develop -c bash tests/pipe.sh C1
#   nix develop -c bash tests/pipe.sh C2
#   nix develop -c bash tests/pipe.sh C3
#   nix develop -c bash tests/pipe.sh C4
#   nix develop -c bash tests/pipe.sh C5
#   nix develop -c bash tests/pipe.sh C6
#   nix develop -c bash tests/pipe.sh C7
#   nix develop -c bash tests/pipe.sh C8
#   nix develop -c bash tests/pipe.sh C9
#   nix develop -c bash tests/pipe.sh C10
#   nix develop -c bash tests/pipe.sh C11
#
# The fixture is local only: it drives the test-only `pipeTest` executable, which creates one unbound local
# AF_UNIX socket pair and adopts one end on each of two carrier loops running on two dedicated threads. C2 also
# writes a fixed payload through one adopted end's connected-stream adapter and reads it back through the other.
# C3 writes the same payload, shuts down only that end's sending direction, and reads the opposite end through the
# same adapter until it reports end of stream.
# C4 writes the forward payload from the caller end, shuts down only that end's sending direction, reads it on the
# peer, writes the distinct reverse payload back, and reads it on the caller end through its still-open receiving
# direction.
# C5 closes the caller end through its connected-stream adapter, observes that only the caller's slot was released
# and that the peer's slot still names its own loop's context, then closes the peer end and observes its slot
# released.
# C6 bounds only the pair it creates, submits the whole 2 MiB payload as one unawaited producer write, stops the
# receiver after an initial slice, wakes the loop with a zero-length write, observes the producer's completion
# still pending in the owner thread's post-driveOnce snapshot, then resumes the drain and binds the received
# sequence to the payload by size and digest.
# C7 adopts the left end on loop A, offers that same opaque end to `End.adopt` on its loop again, and parses the
# recorded refusal; it then binds the first connection's forward write and the peer's reads, and the peer's reverse
# write and the first connection's reads, so the first adopted connection is shown to keep working in both
# directions after the repeated adoption was refused.
# C8 adopts the left end as the receiving connection, leaves the right end an opaque unadopted `Pipe.End`, disposes
# that unused end, and reads the adopted peer through its connected-stream adapter until it reports end of stream;
# the fixture requires that no read record was printed, and carries the subject's lower-level close-error control
# (an invalid descriptor through the private test-only binding) as a supporting record.
# C9 adopts one end and disposes that spent token twice, disposes an unadopted end twice, then binds the fixed
# forward and reverse payloads exchanged on the twice-disposed token's adopted connection through
# `Pipe.connectedStream`, so the disposals are shown to leave that connection usable in both directions.
# C10 adopts one end per selected loop, writes the fixed payload through the writer's `Pipe.connectedStream`
# adapter, reads it on the peer through the same adapter, then calls and awaits that writer adapter's `flush` and
# binds its reported context to the writer's adoption context; the peer's read identifies the route and is not a
# flush barrier.
# C11 owns one fresh carrier loop on the client's own thread with no driver, submits one public `Pipe.End.adopt`
# on it, and calls the public `LeanIn.Runtime.npUvCtxFree` while that adoption is pending. It requires the same
# adoption task's settlement marker, with an `IO.Error` outcome, to precede the free-return marker and binds both
# to one native context, so the task was settled before the free call's complete-teardown result returned; a
# still-pending task fails the Then instead of timing out.
# The fixture reaches no external network, service, model or live clock. Its exit statuses classify a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (an adoption, write, shutdown, read, flush or close refusal, a read error,
#       or the subject's missing, repeated, malformed or empty record or field, or a reported endpoint/loop,
#       source/read, end-of-stream, close/release, direction, backpressure/pending/resumed, repeat-adoption/refusal,
#       unused-end disposal/end-of-stream, spent-end disposal/repeat, flush refusal/result-context,
#       context-free/adoption-settlement, or close-error/descriptor relation that does not hold)
#   2   setup only (a missing executable, the subject's own indistinct-loop premise, a C11 adoption that had
#       already settled before the free call, or GNU timeout failing to run the subject, statuses 125-127)
#   124 the subject outlived the bounded invocation (subject watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'pipe-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/pipeTest"

setup_error() {
  printf 'pipe-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <scenario> <detail>...
  printf 'pipe-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <scenario> <detail>...
  printf 'pipe-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# subject_status <scenario> <rc> <stdout file> <stderr file> — a zero subject exit proceeds to the scenario's own
# Then. The subject reports its own indistinct-loop premise as exit 2, which is setup. A nonzero one otherwise is
# classified: 124 is the subject outliving the watchdog, 137 is a SIGKILL termination, and GNU timeout's own
# execution errors (125-127) are setup failures. Every other nonzero exit, notably a refused adoption at 1, is the
# subject's observable outcome and fails the scenario's own Then. The stdout file is read only to report it; the
# scenario parses that file directly so trailing newlines are not stripped.
subject_status() {
  local id="$1" rc="$2" outfile="$3" errfile="$4" err out
  out="$(cat "$outfile" 2>/dev/null || true)"
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$id" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$id" "stdout: [$out]" "stderr: [$err]" ;;
  2)
    setup_error "$id: the subject could not establish its setup premise (exit 2)" \
      "stdout: [$out]" "stderr: [$err]"
    ;;
  125 | 126 | 127)
    setup_error "$id: GNU timeout could not run the subject (exit $rc)" "stdout: [$out]" "stderr: [$err]"
    ;;
  *)
    then_failed "$id: the subject exited $rc: stdout=[$out] stderr=[$err]"
    ;;
  esac
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/pipe.sh <C1|C2|C3|C4|C5|C6|C7|C8|C9|C10|C11>"
scenario="$1"

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build pipeTest"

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
# missing, repeated or empty subject field is an observable outcome, so it fails the scenario's own Then.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    then_failed "$what has no single nonempty $key field (record: [$rec])"
  printf -v "$var" '%s' "$val"
}

# fields_of <record> — the record with its id and label fields removed.
fields_of() {
  local rec="$1"
  case "$rec" in
  *'|'*'|'*) printf '%s' "${rec#*|*|}" ;;
  *) printf '%s' "$rec" ;;
  esac
}

# record_is <fields> <key>... — true when `fields_of` output splits into exactly the named `key=value` fields, in
# that order, each nonempty and appearing once. A near miss that keeps the expected tokens cannot pass.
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

# line_count_is <file> <count> <what> — the subject's stdout file holds exactly that many record lines and no
# blank line, including a trailing one. `mapfile` reads the file byte-preserving, so a final empty line is an
# extra record and fails; a missing, extra or blank line is the subject's observable outcome.
line_count_is() {
  local file="$1" want="$2" what="$3"
  local -a lines=()
  mapfile -t lines < "$file"
  [ "${#lines[@]}" -eq "$want" ] ||
    then_failed "$what: expected $want record lines, got ${#lines[@]} (stdout: [$(cat "$file")])"
  local line
  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "$what printed a blank record line (stdout: [$(cat "$file")])"
  done
}

# single_line <file> <prefix> <what> — the one nonempty stdout line beginning with <prefix>. None or more than
# one is the subject's observable outcome, so it fails the scenario's own Then.
single_line() {
  local file="$1" prefix="$2" what="$3" line found="" n=0
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
    "$prefix"*)
      n=$((n + 1))
      found="$line"
      ;;
    esac
  done < "$file"
  [ "$n" -eq 1 ] ||
    then_failed "$what: expected exactly one $prefix line, found $n (stdout: [$(cat "$file")])"
  printf '%s' "$found"
}

# named_line <file> <prefix> <key> <value> <what> — the one nonempty stdout line beginning with <prefix> whose
# single nonempty <key> field equals <value>. None or more than one is the subject's observable outcome.
named_line() {
  local file="$1" prefix="$2" key="$3" value="$4" what="$5" line val found="" n=0
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
    "$prefix"*)
      val="$(field "$key" "$line")" || continue
      if [ "$val" = "$value" ]; then
        n=$((n + 1))
        found="$line"
      fi
      ;;
    esac
  done < "$file"
  [ "$n" -eq 1 ] ||
    then_failed "$what: expected exactly one $prefix line with $key=$value, found $n (stdout: [$(cat "$file")])"
  printf '%s' "$found"
}

# require_decimal <value> <what> — a thread id or native context handle the subject reports as one decimal
# number. A missing value or the executable's `-` placeholder fails the scenario's own Then.
require_decimal() {
  local value="$1" what="$2"
  case "$value" in
  '' | *[!0-9]*) then_failed "$what is not a decimal observation: [$value]" ;;
  esac
}

# require_hex_chunk <chunk> <what> <record> — one nonempty, even-length lowercase-hex chunk. An empty chunk, an
# odd digit count or any other character fails the scenario's own Then, so a read that returned nothing or a
# value that is not a byte chunk is never bound as delivered payload.
require_hex_chunk() {
  local chunk="$1" what="$2" record="$3"
  [ -n "$chunk" ] || then_failed "$what is empty (record: $record)"
  case "$chunk" in
  *[!0-9a-f]*) then_failed "$what [$chunk] is not lowercase hex (record: $record)" ;;
  esac
  [ $((${#chunk} % 2)) -eq 0 ] ||
    then_failed "$what [$chunk] has an odd number of hex digits (record: $record)"
}

# --- scenarios -----------------------------------------------------------------------------------

c1() {
  local out rc rec_pair rec_adopt rec_loop_a rec_loop_b rec_end_a rec_end_b
  local ends caller first second
  local loop_a_tid loop_a_ctx loop_b_tid loop_b_ctx
  local end_a_ctx end_b_ctx

  bounded "$EXE" c1 >"$tmp/c1.out" 2>"$tmp/c1.err"
  rc=$?
  subject_status C1 "$rc" "$tmp/c1.out" "$tmp/c1.err"

  line_count_is "$tmp/c1.out" 6 C1

  rec_pair="$(single_line "$tmp/c1.out" "pipe|pair|" C1)"
  record_is "$(fields_of "$rec_pair")" ends ||
    then_failed "C1: pair record does not have the declared ends shape: $rec_pair"
  bound_field ends ends "$rec_pair" "C1 pair record"

  rec_adopt="$(single_line "$tmp/c1.out" "pipe|adopt|" C1)"
  record_is "$(fields_of "$rec_adopt")" caller first second ||
    then_failed "C1: adoption record does not have the declared caller/first/second shape: $rec_adopt"
  bound_field caller caller "$rec_adopt" "C1 adoption record"
  bound_field first first "$rec_adopt" "C1 adoption record"
  bound_field second second "$rec_adopt" "C1 adoption record"

  rec_loop_a="$(named_line "$tmp/c1.out" "pipe|loop|" name a C1)"
  record_is "$(fields_of "$rec_loop_a")" name tid ctx ||
    then_failed "C1: loop a record does not have the declared name/tid/ctx shape: $rec_loop_a"
  bound_field loop_a_tid tid "$rec_loop_a" "C1 loop a record"
  bound_field loop_a_ctx ctx "$rec_loop_a" "C1 loop a record"

  rec_loop_b="$(named_line "$tmp/c1.out" "pipe|loop|" name b C1)"
  record_is "$(fields_of "$rec_loop_b")" name tid ctx ||
    then_failed "C1: loop b record does not have the declared name/tid/ctx shape: $rec_loop_b"
  bound_field loop_b_tid tid "$rec_loop_b" "C1 loop b record"
  bound_field loop_b_ctx ctx "$rec_loop_b" "C1 loop b record"

  rec_end_a="$(named_line "$tmp/c1.out" "pipe|end|" name a C1)"
  record_is "$(fields_of "$rec_end_a")" name ctx ||
    then_failed "C1: end a record does not have the declared name/ctx shape: $rec_end_a"
  bound_field end_a_ctx ctx "$rec_end_a" "C1 end a record"

  rec_end_b="$(named_line "$tmp/c1.out" "pipe|end|" name b C1)"
  record_is "$(fields_of "$rec_end_b")" name ctx ||
    then_failed "C1: end b record does not have the declared name/ctx shape: $rec_end_b"
  bound_field end_b_ctx ctx "$rec_end_b" "C1 end b record"

  [ "$ends" = "2" ] ||
    then_failed "C1: pair ends=[$ends] expected 2 (record: $rec_pair)"
  [ "$first" = "a" ] ||
    then_failed "C1: first adopted end=[$first] expected a (record: $rec_adopt)"
  [ "$second" = "b" ] ||
    then_failed "C1: second adopted end=[$second] expected b (record: $rec_adopt)"

  require_decimal "$caller" "C1 adoption caller thread id"
  require_decimal "$loop_a_tid" "C1 loop a owner thread id"
  require_decimal "$loop_b_tid" "C1 loop b owner thread id"
  require_decimal "$loop_a_ctx" "C1 loop a native context"
  require_decimal "$loop_b_ctx" "C1 loop b native context"

  [ "$loop_a_ctx" != "$loop_b_ctx" ] ||
    then_failed "C1: the two selected loops report the same native context [$loop_a_ctx]"
  [ "$loop_a_tid" != "$loop_b_tid" ] ||
    then_failed "C1: the two selected loops report the same owner thread [$loop_a_tid]"
  [ "$caller" != "$loop_a_tid" ] ||
    then_failed "C1: the adoption caller thread [$caller] is loop a's owner"
  [ "$caller" != "$loop_b_tid" ] ||
    then_failed "C1: the adoption caller thread [$caller] is loop b's owner"

  case "$end_a_ctx" in
  -) then_failed "C1: end a reported no live native context (record: $rec_end_a)" ;;
  esac
  case "$end_b_ctx" in
  -) then_failed "C1: end b reported no live native context (record: $rec_end_b)" ;;
  esac
  require_decimal "$end_a_ctx" "C1 end a native context"
  require_decimal "$end_b_ctx" "C1 end b native context"

  [ "$end_a_ctx" = "$loop_a_ctx" ] ||
    then_failed "C1: end a's actual native context [$end_a_ctx] is not the selected loop a handle [$loop_a_ctx]"
  [ "$end_b_ctx" = "$loop_b_ctx" ] ||
    then_failed "C1: end b's actual native context [$end_b_ctx] is not the selected loop b handle [$loop_b_ctx]"
  [ "$end_a_ctx" != "$end_b_ctx" ] ||
    then_failed "C1: both adopted ends report the same native context [$end_a_ctx]"

  note "C1|ok|$rec_pair|$rec_adopt|$rec_loop_a|$rec_loop_b|$rec_end_a|$rec_end_b"
}

# --- C2 ------------------------------------------------------------------------------------------

# c2 — the peer end writes the fixed 32-byte payload through `Pipe.connectedStream`, and the opposite adopted end
# reads it back through the same adapter in successive calls capped at five bytes. The source record's payload
# and accepted count are bound to the concatenated read chunks; read indices must be the successive positions,
# so a lost, duplicated or reordered chunk cannot reconstruct the payload.
c2() {
  local rc rec_source payload accepted n_reads idx chunk joined line declared expected_bytes
  local -a lines=()
  declared="00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef"
  expected_bytes=$((${#declared} / 2))

  bounded "$EXE" c2 >"$tmp/c2.out" 2>"$tmp/c2.err"
  rc=$?
  subject_status C2 "$rc" "$tmp/c2.out" "$tmp/c2.err"

  mapfile -t lines < "$tmp/c2.out"
  [ "${#lines[@]}" -ge 3 ] ||
    then_failed "C2: expected one source record and at least two read records, got ${#lines[@]} line(s) (stdout: [$(cat "$tmp/c2.out")])"

  rec_source="$(single_line "$tmp/c2.out" "pipe|write|" C2)"
  record_is "$(fields_of "$rec_source")" bytes accepted ||
    then_failed "C2: source record does not have the declared bytes/accepted shape: $rec_source"
  bound_field payload bytes "$rec_source" "C2 source record"
  bound_field accepted accepted "$rec_source" "C2 source record"

  n_reads=0
  joined=""
  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "C2 printed a blank record line (stdout: [$(cat "$tmp/c2.out")])"
    case "$line" in
    "pipe|write|"*)
      [ "$line" = "$rec_source" ] ||
        then_failed "C2: more than one source record (stdout: [$(cat "$tmp/c2.out")])"
      ;;
    "pipe|read|"*)
      record_is "$(fields_of "$line")" index bytes ||
        then_failed "C2: read record does not have the declared index/bytes shape: $line"
      bound_field idx index "$line" "C2 read record"
      bound_field chunk bytes "$line" "C2 read record"
      [ "$idx" = "$n_reads" ] ||
        then_failed "C2: read index [$idx] is not the successive read position [$n_reads] (record: $line)"
      [ "${#chunk}" -le 10 ] ||
        then_failed "C2: read chunk [$chunk] is ${#chunk} hex digits, larger than the five-byte read cap (record: $line)"
      case "$chunk" in
      *[!0-9a-f]*) then_failed "C2: read chunk [$chunk] is not lowercase hex (record: $line)" ;;
      esac
      [ $((${#chunk} % 2)) -eq 0 ] ||
        then_failed "C2: read chunk [$chunk] has an odd number of hex digits (record: $line)"
      joined+="$chunk"
      n_reads=$((n_reads + 1))
      ;;
    *)
      then_failed "C2: unexpected record line: $line"
      ;;
    esac
  done

  [ "$payload" = "$declared" ] ||
    then_failed "C2: source payload [$payload] is not the declared 32-byte payload [$declared]"
  [ "$accepted" = "$expected_bytes" ] ||
    then_failed "C2: source accepted count [$accepted] does not equal the $expected_bytes-byte payload (record: $rec_source)"
  [ "$n_reads" -ge 2 ] ||
    then_failed "C2: expected at least two successive read records, got $n_reads (stdout: [$(cat "$tmp/c2.out")])"
  [ "$joined" = "$payload" ] ||
    then_failed "C2: the read chunks [$joined] do not reconstruct the peer-written payload [$payload]"

  note "C2|ok|$rec_source|reads=$n_reads|joined=$joined"
}

# --- C3 ------------------------------------------------------------------------------------------

# c3 — the peer end writes the fixed 32-byte payload through `Pipe.connectedStream` and then shuts down only its
# sending direction; the opposite adopted end reads through the same adapter until it reports end of stream. The
# source record's payload and accepted count are bound to the concatenated read chunks, the end-of-stream summary
# must be the final record, and its after/chunks counts must equal the delivered byte total and the number of read
# records, so end of stream follows delivery rather than replacing it.
c3() {
  local rc rec_source payload accepted n_reads idx chunk joined line rec_eof after n_chunks
  local declared expected_bytes n_eof past_eof
  local -a lines=()
  declared="00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef"
  expected_bytes=$((${#declared} / 2))

  bounded "$EXE" c3 >"$tmp/c3.out" 2>"$tmp/c3.err"
  rc=$?
  subject_status C3 "$rc" "$tmp/c3.out" "$tmp/c3.err"

  mapfile -t lines < "$tmp/c3.out"
  [ "${#lines[@]}" -ge 2 ] ||
    then_failed "C3: expected a source record and a final end-of-stream summary, got ${#lines[@]} line(s) (stdout: [$(cat "$tmp/c3.out")])"

  rec_source="$(single_line "$tmp/c3.out" "pipe|write|" C3)"
  record_is "$(fields_of "$rec_source")" bytes accepted ||
    then_failed "C3: source record does not have the declared bytes/accepted shape: $rec_source"
  bound_field payload bytes "$rec_source" "C3 source record"
  bound_field accepted accepted "$rec_source" "C3 source record"

  n_reads=0
  joined=""
  rec_eof=""
  n_eof=0
  past_eof=0
  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "C3 printed a blank record line (stdout: [$(cat "$tmp/c3.out")])"
    [ "$past_eof" -eq 0 ] ||
      then_failed "C3: a record follows the final end-of-stream summary: $line"
    case "$line" in
    "pipe|write|"*)
      [ "$line" = "$rec_source" ] ||
        then_failed "C3: more than one source record (stdout: [$(cat "$tmp/c3.out")])"
      ;;
    "pipe|read|"*)
      record_is "$(fields_of "$line")" index bytes ||
        then_failed "C3: read record does not have the declared index/bytes shape: $line"
      bound_field idx index "$line" "C3 read record"
      bound_field chunk bytes "$line" "C3 read record"
      [ "$idx" = "$n_reads" ] ||
        then_failed "C3: read index [$idx] is not the successive read position [$n_reads] (record: $line)"
      case "$chunk" in
      *[!0-9a-f]*) then_failed "C3: read chunk [$chunk] is not lowercase hex (record: $line)" ;;
      esac
      [ $((${#chunk} % 2)) -eq 0 ] ||
        then_failed "C3: read chunk [$chunk] has an odd number of hex digits (record: $line)"
      joined+="$chunk"
      n_reads=$((n_reads + 1))
      ;;
    "pipe|eof|"*)
      n_eof=$((n_eof + 1))
      [ "$n_eof" -eq 1 ] ||
        then_failed "C3: more than one end-of-stream summary (stdout: [$(cat "$tmp/c3.out")])"
      record_is "$(fields_of "$line")" after chunks ||
        then_failed "C3: end-of-stream summary does not have the declared after/chunks shape: $line"
      bound_field after after "$line" "C3 end-of-stream summary"
      bound_field n_chunks chunks "$line" "C3 end-of-stream summary"
      rec_eof="$line"
      past_eof=1
      ;;
    *)
      then_failed "C3: unexpected record line: $line"
      ;;
    esac
  done

  [ "$payload" = "$declared" ] ||
    then_failed "C3: source payload [$payload] is not the declared 32-byte payload [$declared]"
  [ "$accepted" = "$expected_bytes" ] ||
    then_failed "C3: source accepted count [$accepted] does not equal the $expected_bytes-byte payload (record: $rec_source)"
  [ "$n_eof" -eq 1 ] ||
    then_failed "C3: expected exactly one final end-of-stream summary, found $n_eof (stdout: [$(cat "$tmp/c3.out")])"
  require_decimal "$after" "C3 end-of-stream bytes-after count"
  require_decimal "$n_chunks" "C3 end-of-stream chunk count"
  [ "$after" -eq "$expected_bytes" ] ||
    then_failed "C3: end-of-stream after count [$after] does not equal the $expected_bytes-byte source payload"
  [ "$after" -eq $((${#joined} / 2)) ] ||
    then_failed "C3: end-of-stream after count [$after] does not equal the ${#joined}-hex-digit received total"
  [ "$n_chunks" -eq "$n_reads" ] ||
    then_failed "C3: end-of-stream chunks count [$n_chunks] does not equal the $n_reads preceding read records"
  [ "$joined" = "$payload" ] ||
    then_failed "C3: the read chunks [$joined] do not reconstruct the peer-written payload [$payload]"

  note "C3|ok|$rec_source|reads=$n_reads|joined=$joined|$rec_eof"
}

# --- C4 ------------------------------------------------------------------------------------------

# c4 — the caller end writes the fixed 32-byte forward payload through `Pipe.connectedStream`, then shuts down only
# its own sending direction through `Runtime.Io.shutdown`; the peer end reads the forward payload, writes the
# distinct fixed 32-byte reverse payload through its own adapter, and the caller end reads the reverse payload
# through the same adapter whose sending direction it shut down. Each source record's payload and accepted count
# are bound to the reads of its direction, and the shutdown marker must sit between the forward source and the
# forward reads, so an end that lost its receiving direction together with its sending direction cannot pass.
c4() {
  local rc rec_forward rec_shutdown rec_reverse line field_dir idx chunk
  local forward_payload forward_accepted reverse_payload reverse_accepted
  local n_fwd n_rev phase joined_fwd joined_rev
  local forward_declared reverse_declared forward_bytes reverse_bytes
  local -a lines=()
  forward_declared="00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef"
  reverse_declared="0123456789abcdeffedcba98765432100123456789abcdeffedcba9876543210"
  forward_bytes=$((${#forward_declared} / 2))
  reverse_bytes=$((${#reverse_declared} / 2))

  bounded "$EXE" c4 >"$tmp/c4.out" 2>"$tmp/c4.err"
  rc=$?
  subject_status C4 "$rc" "$tmp/c4.out" "$tmp/c4.err"

  mapfile -t lines < "$tmp/c4.out"
  [ "${#lines[@]}" -ge 5 ] ||
    then_failed "C4: expected both source records, one shutdown marker and one or more reads per direction, got ${#lines[@]} line(s) (stdout: [$(cat "$tmp/c4.out")])"

  rec_forward=""
  rec_shutdown=""
  rec_reverse=""
  n_fwd=0
  n_rev=0
  phase=0
  joined_fwd=""
  joined_rev=""
  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "C4 printed a blank record line (stdout: [$(cat "$tmp/c4.out")])"
    case "$phase" in
    0)
      case "$line" in
      "pipe|write|dir=forward|"*)
        rec_forward="$line"
        record_is "$(fields_of "$line")" dir bytes accepted ||
          then_failed "C4: forward source record does not have the declared dir/bytes/accepted shape: $line"
        bound_field field_dir dir "$line" "C4 forward source record"
        [ "$field_dir" = "forward" ] ||
          then_failed "C4: forward source record reports dir=[$field_dir] (record: $line)"
        bound_field forward_payload bytes "$line" "C4 forward source record"
        bound_field forward_accepted accepted "$line" "C4 forward source record"
        phase=1
        ;;
      *)
        then_failed "C4: expected the forward source record first, got: $line"
        ;;
      esac
      ;;
    1)
      [ "$line" = "pipe|shutdown|end=caller|dir=send" ] ||
        then_failed "C4: expected the caller send shutdown marker after the forward source, got: $line"
      rec_shutdown="$line"
      phase=2
      ;;
    2)
      case "$line" in
      "pipe|read|dir=forward|"*)
        record_is "$(fields_of "$line")" dir index bytes ||
          then_failed "C4: forward read record does not have the declared dir/index/bytes shape: $line"
        bound_field field_dir dir "$line" "C4 forward read record"
        [ "$field_dir" = "forward" ] ||
          then_failed "C4: forward read record reports dir=[$field_dir] (record: $line)"
        bound_field idx index "$line" "C4 forward read record"
        bound_field chunk bytes "$line" "C4 forward read record"
        [ "$idx" = "$n_fwd" ] ||
          then_failed "C4: forward read index [$idx] is not the successive read position [$n_fwd] (record: $line)"
        require_hex_chunk "$chunk" "C4 forward read chunk" "$line"
        joined_fwd+="$chunk"
        n_fwd=$((n_fwd + 1))
        ;;
      "pipe|write|dir=reverse|"*)
        [ "$n_fwd" -ge 1 ] ||
          then_failed "C4: the reverse source record precedes every forward read (stdout: [$(cat "$tmp/c4.out")])"
        rec_reverse="$line"
        record_is "$(fields_of "$line")" dir bytes accepted ||
          then_failed "C4: reverse source record does not have the declared dir/bytes/accepted shape: $line"
        bound_field field_dir dir "$line" "C4 reverse source record"
        [ "$field_dir" = "reverse" ] ||
          then_failed "C4: reverse source record reports dir=[$field_dir] (record: $line)"
        bound_field reverse_payload bytes "$line" "C4 reverse source record"
        bound_field reverse_accepted accepted "$line" "C4 reverse source record"
        phase=3
        ;;
      *)
        then_failed "C4: expected a forward read or the reverse source record, got: $line"
        ;;
      esac
      ;;
    3)
      case "$line" in
      "pipe|read|dir=reverse|"*)
        record_is "$(fields_of "$line")" dir index bytes ||
          then_failed "C4: reverse read record does not have the declared dir/index/bytes shape: $line"
        bound_field field_dir dir "$line" "C4 reverse read record"
        [ "$field_dir" = "reverse" ] ||
          then_failed "C4: reverse read record reports dir=[$field_dir] (record: $line)"
        bound_field idx index "$line" "C4 reverse read record"
        bound_field chunk bytes "$line" "C4 reverse read record"
        [ "$idx" = "$n_rev" ] ||
          then_failed "C4: reverse read index [$idx] is not the successive read position [$n_rev] (record: $line)"
        require_hex_chunk "$chunk" "C4 reverse read chunk" "$line"
        joined_rev+="$chunk"
        n_rev=$((n_rev + 1))
        ;;
      *)
        then_failed "C4: expected a reverse read after the reverse source record, got: $line"
        ;;
      esac
      ;;
    esac
  done

  [ "$phase" -eq 3 ] ||
    then_failed "C4: the record set ended before the reverse reads began (stdout: [$(cat "$tmp/c4.out")])"
  [ "$n_rev" -ge 1 ] ||
    then_failed "C4: expected at least one reverse read record (stdout: [$(cat "$tmp/c4.out")])"
  [ "$forward_payload" = "$forward_declared" ] ||
    then_failed "C4: forward source payload [$forward_payload] is not the declared 32-byte forward payload [$forward_declared]"
  require_decimal "$forward_accepted" "C4 forward source accepted count"
  [ "$forward_accepted" = "$forward_bytes" ] ||
    then_failed "C4: forward source accepted count [$forward_accepted] does not equal the $forward_bytes-byte payload (record: $rec_forward)"
  [ "$reverse_payload" = "$reverse_declared" ] ||
    then_failed "C4: reverse source payload [$reverse_payload] is not the declared 32-byte reverse payload [$reverse_declared]"
  require_decimal "$reverse_accepted" "C4 reverse source accepted count"
  [ "$reverse_accepted" = "$reverse_bytes" ] ||
    then_failed "C4: reverse source accepted count [$reverse_accepted] does not equal the $reverse_bytes-byte payload (record: $rec_reverse)"
  [ "$forward_accepted" -eq $((${#joined_fwd} / 2)) ] ||
    then_failed "C4: forward source accepted count [$forward_accepted] does not equal the ${#joined_fwd}-hex-digit forward received total"
  [ "$reverse_accepted" -eq $((${#joined_rev} / 2)) ] ||
    then_failed "C4: reverse source accepted count [$reverse_accepted] does not equal the ${#joined_rev}-hex-digit reverse received total"
  [ "$joined_fwd" = "$forward_payload" ] ||
    then_failed "C4: the forward read chunks [$joined_fwd] do not reconstruct the caller-written payload [$forward_payload]"
  [ "$joined_rev" = "$reverse_payload" ] ||
    then_failed "C4: the reverse read chunks [$joined_rev] do not reconstruct the peer-written payload [$reverse_payload]"

  note "C4|ok|$rec_forward|$rec_shutdown|reads_fwd=$n_fwd|joined_fwd=$joined_fwd|$rec_reverse|reads_rev=$n_rev|joined_rev=$joined_rev"
}

# --- C5 ------------------------------------------------------------------------------------------

# c5 — each adopted end is closed through its own `Pipe.connectedStream` adapter in turn, and the shim's slot
# lookup is read back after each close completion. The caller's close must release only the caller's slot; the
# peer's slot must still name the peer loop's context between the two closes; and the peer's own close must then
# release it. Each record's context binds to the endpoint's live context, and each endpoint's live context binds
# to the loop selected for it, so a close routed to the wrong loop or one that released both endpoints fails.
c5() {
  local rc
  local rec_loop_caller rec_loop_peer rec_end_caller rec_end_peer
  local rec_close_caller rec_released_caller rec_live_peer rec_close_peer rec_released_peer
  local loop_caller_tid loop_caller_ctx loop_peer_tid loop_peer_ctx
  local end_caller_ctx end_peer_ctx close_caller_ctx released_caller_ctx released_caller_slot
  local live_peer_ctx live_peer_slot close_peer_ctx released_peer_ctx released_peer_slot
  local -a lines=()

  bounded "$EXE" c5 >"$tmp/c5.out" 2>"$tmp/c5.err"
  rc=$?
  subject_status C5 "$rc" "$tmp/c5.out" "$tmp/c5.err"

  line_count_is "$tmp/c5.out" 9 C5
  mapfile -t lines < "$tmp/c5.out"

  rec_loop_caller="${lines[0]}"
  rec_loop_peer="${lines[1]}"
  rec_end_caller="${lines[2]}"
  rec_end_peer="${lines[3]}"
  rec_close_caller="${lines[4]}"
  rec_released_caller="${lines[5]}"
  rec_live_peer="${lines[6]}"
  rec_close_peer="${lines[7]}"
  rec_released_peer="${lines[8]}"

  case "$rec_loop_caller" in
  "pipe|loop|name=caller|"*) : ;;
  *) then_failed "C5: expected the caller loop record first, got: $rec_loop_caller" ;;
  esac
  record_is "$(fields_of "$rec_loop_caller")" name tid ctx ||
    then_failed "C5: caller loop record does not have the declared name/tid/ctx shape: $rec_loop_caller"
  bound_field loop_caller_tid tid "$rec_loop_caller" "C5 caller loop record"
  bound_field loop_caller_ctx ctx "$rec_loop_caller" "C5 caller loop record"

  case "$rec_loop_peer" in
  "pipe|loop|name=peer|"*) : ;;
  *) then_failed "C5: expected the peer loop record second, got: $rec_loop_peer" ;;
  esac
  record_is "$(fields_of "$rec_loop_peer")" name tid ctx ||
    then_failed "C5: peer loop record does not have the declared name/tid/ctx shape: $rec_loop_peer"
  bound_field loop_peer_tid tid "$rec_loop_peer" "C5 peer loop record"
  bound_field loop_peer_ctx ctx "$rec_loop_peer" "C5 peer loop record"

  case "$rec_end_caller" in
  "pipe|end|name=caller|"*) : ;;
  *) then_failed "C5: expected the caller end record third, got: $rec_end_caller" ;;
  esac
  record_is "$(fields_of "$rec_end_caller")" name ctx ||
    then_failed "C5: caller end record does not have the declared name/ctx shape: $rec_end_caller"
  bound_field end_caller_ctx ctx "$rec_end_caller" "C5 caller end record"

  case "$rec_end_peer" in
  "pipe|end|name=peer|"*) : ;;
  *) then_failed "C5: expected the peer end record fourth, got: $rec_end_peer" ;;
  esac
  record_is "$(fields_of "$rec_end_peer")" name ctx ||
    then_failed "C5: peer end record does not have the declared name/ctx shape: $rec_end_peer"
  bound_field end_peer_ctx ctx "$rec_end_peer" "C5 peer end record"

  case "$rec_close_caller" in
  "pipe|close|name=caller|"*) : ;;
  *) then_failed "C5: expected the caller close record fifth, got: $rec_close_caller" ;;
  esac
  record_is "$(fields_of "$rec_close_caller")" name ctx ||
    then_failed "C5: caller close record does not have the declared name/ctx shape: $rec_close_caller"
  bound_field close_caller_ctx ctx "$rec_close_caller" "C5 caller close record"

  case "$rec_released_caller" in
  "pipe|released|name=caller|"*) : ;;
  *) then_failed "C5: expected the caller released record sixth, got: $rec_released_caller" ;;
  esac
  record_is "$(fields_of "$rec_released_caller")" name ctx slot ||
    then_failed "C5: caller released record does not have the declared name/ctx/slot shape: $rec_released_caller"
  bound_field released_caller_ctx ctx "$rec_released_caller" "C5 caller released record"
  bound_field released_caller_slot slot "$rec_released_caller" "C5 caller released record"

  case "$rec_live_peer" in
  "pipe|live|name=peer|"*) : ;;
  *) then_failed "C5: expected the peer live record seventh, got: $rec_live_peer" ;;
  esac
  record_is "$(fields_of "$rec_live_peer")" name ctx slot ||
    then_failed "C5: peer live record does not have the declared name/ctx/slot shape: $rec_live_peer"
  bound_field live_peer_ctx ctx "$rec_live_peer" "C5 peer live record"
  bound_field live_peer_slot slot "$rec_live_peer" "C5 peer live record"

  case "$rec_close_peer" in
  "pipe|close|name=peer|"*) : ;;
  *) then_failed "C5: expected the peer close record eighth, got: $rec_close_peer" ;;
  esac
  record_is "$(fields_of "$rec_close_peer")" name ctx ||
    then_failed "C5: peer close record does not have the declared name/ctx shape: $rec_close_peer"
  bound_field close_peer_ctx ctx "$rec_close_peer" "C5 peer close record"

  case "$rec_released_peer" in
  "pipe|released|name=peer|"*) : ;;
  *) then_failed "C5: expected the peer released record ninth, got: $rec_released_peer" ;;
  esac
  record_is "$(fields_of "$rec_released_peer")" name ctx slot ||
    then_failed "C5: peer released record does not have the declared name/ctx/slot shape: $rec_released_peer"
  bound_field released_peer_ctx ctx "$rec_released_peer" "C5 peer released record"
  bound_field released_peer_slot slot "$rec_released_peer" "C5 peer released record"

  require_decimal "$loop_caller_tid" "C5 caller loop owner thread id"
  require_decimal "$loop_caller_ctx" "C5 caller loop native context"
  require_decimal "$loop_peer_tid" "C5 peer loop owner thread id"
  require_decimal "$loop_peer_ctx" "C5 peer loop native context"
  [ "$loop_caller_tid" != "$loop_peer_tid" ] ||
    then_failed "C5: the two selected loops report the same owner thread [$loop_caller_tid]"
  [ "$loop_caller_ctx" != "$loop_peer_ctx" ] ||
    then_failed "C5: the two selected loops report the same native context [$loop_caller_ctx]"

  require_decimal "$end_caller_ctx" "C5 caller end native context"
  require_decimal "$end_peer_ctx" "C5 peer end native context"
  [ "$end_caller_ctx" = "$loop_caller_ctx" ] ||
    then_failed "C5: the caller end's live context [$end_caller_ctx] is not the selected caller loop handle [$loop_caller_ctx]"
  [ "$end_peer_ctx" = "$loop_peer_ctx" ] ||
    then_failed "C5: the peer end's live context [$end_peer_ctx] is not the selected peer loop handle [$loop_peer_ctx]"
  [ "$end_caller_ctx" != "$end_peer_ctx" ] ||
    then_failed "C5: both adopted ends report the same live context [$end_caller_ctx]"

  require_decimal "$close_caller_ctx" "C5 caller close context"
  [ "$close_caller_ctx" = "$end_caller_ctx" ] ||
    then_failed "C5: the caller close record reports ctx=[$close_caller_ctx], not the caller end's context [$end_caller_ctx]"
  require_decimal "$released_caller_ctx" "C5 caller released context"
  [ "$released_caller_ctx" = "$end_caller_ctx" ] ||
    then_failed "C5: the caller released record reports ctx=[$released_caller_ctx], not the caller end's context [$end_caller_ctx]"
  [ "$released_caller_slot" = "none" ] ||
    then_failed "C5: the caller end's slot is [$released_caller_slot] after its close completed, expected none"

  require_decimal "$live_peer_ctx" "C5 peer live context"
  [ "$live_peer_ctx" = "$end_peer_ctx" ] ||
    then_failed "C5: the peer live record reports ctx=[$live_peer_ctx], not the peer end's context [$end_peer_ctx]"
  [ "$live_peer_slot" = "ctx=$end_peer_ctx" ] ||
    then_failed "C5: after the caller's close the peer end's slot is [$live_peer_slot], expected ctx=$end_peer_ctx"

  require_decimal "$close_peer_ctx" "C5 peer close context"
  [ "$close_peer_ctx" = "$end_peer_ctx" ] ||
    then_failed "C5: the peer close record reports ctx=[$close_peer_ctx], not the peer end's context [$end_peer_ctx]"
  require_decimal "$released_peer_ctx" "C5 peer released context"
  [ "$released_peer_ctx" = "$end_peer_ctx" ] ||
    then_failed "C5: the peer released record reports ctx=[$released_peer_ctx], not the peer end's context [$end_peer_ctx]"
  [ "$released_peer_slot" = "none" ] ||
    then_failed "C5: the peer end's slot is [$released_peer_slot] after its close completed, expected none"

  note "C5|ok|$rec_loop_caller|$rec_loop_peer|$rec_end_caller|$rec_end_peer|$rec_close_caller|$rec_released_caller|$rec_live_peer|$rec_close_peer|$rec_released_peer"
}

# --- C6 ------------------------------------------------------------------------------------------

# c6 — a one-shot setting bounds only the next pair C6 creates: the helper requests 4096-byte send and receive
# buffers, reads each effective value back, and fails pair creation rather than defaulting on any error or a
# value above 65536. The producer submits the whole 2 MiB payload as one unawaited write; the receiver drains one
# initial slice and stops. A zero-length write only wakes the loop after the payload. The driver then takes the
# owner thread's post-driveOnce snapshot and requires the producer's one-shot completion cell still unset; the
# receiver resumes draining, the driver awaits completion, and the chunks are scanned against the payload's own
# byte cycle. The records are parsed in their declared order — paused reads, the pending observation, resumed
# reads, the completion, the payload and received digests, and the final total — with the pending received count
# bound to the paused reads, the completion to the full payload, the resumed total to the remainder, and the
# received digest to the payload digest, so a write that already completed while the receiver was paused, a
# resumed drain that did not deliver the rest, or an out-of-order sequence cannot pass.
c6() {
  local rc line rec_phase
  local payload_size=2097152
  local -a lines=()
  local phase=0 n_reads=0 n_paused=0 n_resumed=0 paused_total=0 resumed_total=0 idx size
  local rec_pending="" rec_complete="" rec_payload="" rec_received="" rec_total=""
  local pending_size pending_received complete_size complete_accepted
  local payload_size_field payload_digest received_size_field received_digest
  local total_received total_reads

  bounded "$EXE" c6 >"$tmp/c6.out" 2>"$tmp/c6.err"
  rc=$?
  subject_status C6 "$rc" "$tmp/c6.out" "$tmp/c6.err"

  mapfile -t lines < "$tmp/c6.out"
  [ "${#lines[@]}" -ge 7 ] ||
    then_failed "C6: expected at least seven records (a paused read, pending, a resumed read, complete, payload, received and total), got ${#lines[@]} line(s) (stdout: [$(cat "$tmp/c6.out")])"

  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "C6 printed a blank record line (stdout: [$(cat "$tmp/c6.out")])"
    [ "$phase" -le 5 ] ||
      then_failed "C6: a record follows the final total record: $line"
    case "$line" in
    "pipe|read|"*)
      record_is "$(fields_of "$line")" phase index size ||
        then_failed "C6: read record does not have the declared phase/index/size shape: $line"
      bound_field rec_phase phase "$line" "C6 read record"
      bound_field idx index "$line" "C6 read record"
      bound_field size size "$line" "C6 read record"
      require_decimal "$idx" "C6 read index"
      require_decimal "$size" "C6 read size"
      [ "$size" -gt 0 ] ||
        then_failed "C6: a $rec_phase read returned no bytes (record: $line)"
      [ "$idx" -eq "$n_reads" ] ||
        then_failed "C6: read index [$idx] is not the successive read position [$n_reads] (record: $line)"
      case "$rec_phase" in
      paused)
        [ "$phase" -eq 0 ] ||
          then_failed "C6: a paused read appears outside the paused phase (record: $line)"
        [ "$size" -le 4096 ] ||
          then_failed "C6: a paused read returned $size bytes, above the 4096-byte initial slice (record: $line)"
        paused_total=$((paused_total + size))
        n_paused=$((n_paused + 1))
        ;;
      resumed)
        [ "$phase" -eq 2 ] || {
          if [ "$phase" -eq 0 ]; then
            then_failed "C6: a resumed read appears before the pending record (record: $line)"
          else
            then_failed "C6: a resumed read appears outside the resumed phase (record: $line)"
          fi
        }
        [ "$size" -le 65536 ] ||
          then_failed "C6: a resumed read returned $size bytes, above the 65536-byte drain cap (record: $line)"
        resumed_total=$((resumed_total + size))
        n_resumed=$((n_resumed + 1))
        ;;
      *)
        then_failed "C6: read record names phase=[$rec_phase], expected paused or resumed (record: $line)"
        ;;
      esac
      n_reads=$((n_reads + 1))
      ;;
    "pipe|pending|"*)
      [ "$phase" -eq 0 ] || {
        if [ "$phase" -eq 2 ]; then
          then_failed "C6: more than one pending record (stdout: [$(cat "$tmp/c6.out")])"
        else
          then_failed "C6: the pending record appears out of order: $line"
        fi
      }
      [ "$n_paused" -ge 1 ] ||
        then_failed "C6: the pending record precedes every paused read (stdout: [$(cat "$tmp/c6.out")])"
      record_is "$(fields_of "$line")" size received ||
        then_failed "C6: pending record does not have the declared size/received shape: $line"
      bound_field pending_size size "$line" "C6 pending record"
      bound_field pending_received received "$line" "C6 pending record"
      require_decimal "$pending_size" "C6 pending payload size"
      require_decimal "$pending_received" "C6 pending received count"
      rec_pending="$line"
      phase=2
      ;;
    "pipe|complete|"*)
      [ "$phase" -eq 2 ] ||
        then_failed "C6: the complete record appears out of order: $line"
      [ "$n_resumed" -ge 1 ] ||
        then_failed "C6: the complete record precedes every resumed read (stdout: [$(cat "$tmp/c6.out")])"
      record_is "$(fields_of "$line")" size accepted ||
        then_failed "C6: complete record does not have the declared size/accepted shape: $line"
      bound_field complete_size size "$line" "C6 complete record"
      bound_field complete_accepted accepted "$line" "C6 complete record"
      require_decimal "$complete_size" "C6 complete payload size"
      require_decimal "$complete_accepted" "C6 complete accepted count"
      rec_complete="$line"
      phase=3
      ;;
    "pipe|payload|"*)
      [ "$phase" -eq 3 ] ||
        then_failed "C6: the payload record appears out of order: $line"
      record_is "$(fields_of "$line")" size digest ||
        then_failed "C6: payload record does not have the declared size/digest shape: $line"
      bound_field payload_size_field size "$line" "C6 payload record"
      bound_field payload_digest digest "$line" "C6 payload record"
      require_decimal "$payload_size_field" "C6 payload size"
      rec_payload="$line"
      phase=4
      ;;
    "pipe|received|"*)
      [ "$phase" -eq 4 ] ||
        then_failed "C6: the received record appears out of order: $line"
      record_is "$(fields_of "$line")" size digest ||
        then_failed "C6: received record does not have the declared size/digest shape: $line"
      bound_field received_size_field size "$line" "C6 received record"
      bound_field received_digest digest "$line" "C6 received record"
      require_decimal "$received_size_field" "C6 received size"
      rec_received="$line"
      phase=5
      ;;
    "pipe|total|"*)
      [ "$phase" -eq 5 ] ||
        then_failed "C6: the total record appears out of order: $line"
      record_is "$(fields_of "$line")" received reads ||
        then_failed "C6: total record does not have the declared received/reads shape: $line"
      bound_field total_received received "$line" "C6 total record"
      bound_field total_reads reads "$line" "C6 total record"
      require_decimal "$total_received" "C6 total received count"
      require_decimal "$total_reads" "C6 total read count"
      rec_total="$line"
      phase=6
      ;;
    *)
      then_failed "C6: unexpected record line: $line"
      ;;
    esac
  done

  [ "$phase" -eq 6 ] ||
    then_failed "C6: the record set does not end with exactly one total record (stdout: [$(cat "$tmp/c6.out")])"
  [ "$n_paused" -ge 1 ] ||
    then_failed "C6: no paused read record (stdout: [$(cat "$tmp/c6.out")])"
  [ "$n_resumed" -ge 1 ] ||
    then_failed "C6: no resumed read record (stdout: [$(cat "$tmp/c6.out")])"

  [ "$pending_size" -eq "$payload_size" ] ||
    then_failed "C6: pending payload size [$pending_size] is not the $payload_size-byte payload (record: $rec_pending)"
  [ "$pending_received" -eq "$paused_total" ] ||
    then_failed "C6: pending received count [$pending_received] is not the $paused_total paused bytes (record: $rec_pending)"
  [ "$pending_received" -gt 0 ] ||
    then_failed "C6: pending received count [$pending_received] is not positive (record: $rec_pending)"
  [ "$pending_received" -lt "$payload_size" ] ||
    then_failed "C6: pending received count [$pending_received] is not less than the $payload_size-byte payload (record: $rec_pending)"
  [ "$resumed_total" -eq $((payload_size - pending_received)) ] ||
    then_failed "C6: the resumed reads total [$resumed_total] is not the $((payload_size - pending_received)) remaining payload bytes"
  [ $((paused_total + resumed_total)) -eq "$payload_size" ] ||
    then_failed "C6: the read sizes total $((paused_total + resumed_total)), not the $payload_size-byte payload"

  [ "$complete_size" -eq "$payload_size" ] ||
    then_failed "C6: complete payload size [$complete_size] is not the $payload_size-byte payload (record: $rec_complete)"
  [ "$complete_accepted" -eq "$payload_size" ] ||
    then_failed "C6: complete accepted count [$complete_accepted] is not the $payload_size-byte payload (record: $rec_complete)"

  [ "$payload_size_field" -eq "$payload_size" ] ||
    then_failed "C6: payload record size [$payload_size_field] is not the $payload_size-byte payload (record: $rec_payload)"
  require_hex_chunk "$payload_digest" "C6 payload digest" "$rec_payload"
  [ "${#payload_digest}" -eq 16 ] ||
    then_failed "C6: payload digest [$payload_digest] is not a 16-digit digest (record: $rec_payload)"

  [ "$received_size_field" -eq "$payload_size" ] ||
    then_failed "C6: received record size [$received_size_field] is not the $payload_size-byte payload (record: $rec_received)"
  require_hex_chunk "$received_digest" "C6 received digest" "$rec_received"
  [ "${#received_digest}" -eq 16 ] ||
    then_failed "C6: received digest [$received_digest] is not a 16-digit digest (record: $rec_received)"
  [ "$received_digest" = "$payload_digest" ] ||
    then_failed "C6: the received digest [$received_digest] is not the payload digest [$payload_digest]"

  [ "$total_received" -eq "$payload_size" ] ||
    then_failed "C6: total received count [$total_received] is not the $payload_size-byte payload (record: $rec_total)"
  [ "$total_reads" -eq "$n_reads" ] ||
    then_failed "C6: total reads count [$total_reads] is not the $n_reads read records (record: $rec_total)"

  note "C6|ok|$rec_pending|paused=$n_paused|resumed=$n_resumed|$rec_complete|$rec_payload|$rec_received|$rec_total"
}

# --- C7 ------------------------------------------------------------------------------------------

# c7 — the left end is adopted on loop A, then offered to `End.adopt` again on the same loop. Exactly one ordered
# refusal record must carry a present, nonempty error field (its rendered text is not compared), and a repeat
# reported as accepted fails the Then. The first connection's forward write and the peer's forward reads, then the
# peer's reverse write and the first connection's reverse reads, are bound by parsing each source record's payload
# and accepted count against that direction's concatenated read chunks, so the connection the first adoption
# returned is shown to send and receive after the refusal.
c7() {
  local rc line field_dir idx chunk
  local rec_first rec_repeat rec_forward rec_reverse
  local forward_payload forward_accepted reverse_payload reverse_accepted
  local n_fwd=0 n_rev=0 phase=0 joined_fwd="" joined_rev=""
  local forward_declared reverse_declared forward_bytes reverse_bytes
  local -a lines=() toks=()
  forward_declared="00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef"
  reverse_declared="0123456789abcdeffedcba98765432100123456789abcdeffedcba9876543210"
  forward_bytes=$((${#forward_declared} / 2))
  reverse_bytes=$((${#reverse_declared} / 2))

  bounded "$EXE" c7 >"$tmp/c7.out" 2>"$tmp/c7.err"
  rc=$?
  subject_status C7 "$rc" "$tmp/c7.out" "$tmp/c7.err"

  mapfile -t lines < "$tmp/c7.out"
  [ "${#lines[@]}" -ge 6 ] ||
    then_failed "C7: expected two adoption records, both sources and one or more reads per direction, got ${#lines[@]} line(s) (stdout: [$(cat "$tmp/c7.out")])"

  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "C7 printed a blank record line (stdout: [$(cat "$tmp/c7.out")])"
    case "$phase" in
    0)
      [ "$line" = "pipe|adopt|name=first|result=ok" ] ||
        then_failed "C7: expected the first adoption to succeed, got: $line"
      rec_first="$line"
      phase=1
      ;;
    1)
      case "$line" in
      "pipe|adopt|name=first|repeat|result=accepted")
        then_failed "C7: the second adoption of the same end was accepted instead of refused: $line"
        ;;
      "pipe|adopt|name=first|repeat|result=refused|error="*)
        mapfile -t toks < <(tokens "$line")
        [ "${#toks[@]}" -eq 6 ] && [ "${toks[0]}" = "pipe" ] && [ "${toks[1]}" = "adopt" ] &&
          [ "${toks[2]}" = "name=first" ] && [ "${toks[3]}" = "repeat" ] &&
          [ "${toks[4]}" = "result=refused" ] ||
          then_failed "C7: refusal record does not have the declared name/repeat/result/error shape: $line"
        case "${toks[5]}" in
        error=*) : ;;
        *) then_failed "C7: refusal record does not have the declared name/repeat/result/error shape: $line" ;;
        esac
        field error "$line" >/dev/null ||
          then_failed "C7: refusal record has no single present nonempty error field (record: $line)"
        rec_repeat="$line"
        phase=2
        ;;
      *)
        then_failed "C7: expected the repeat adoption record after the first success, got: $line"
        ;;
      esac
      ;;
    2)
      case "$line" in
      "pipe|write|dir=forward|"*)
        record_is "$(fields_of "$line")" dir bytes accepted ||
          then_failed "C7: forward source record does not have the declared dir/bytes/accepted shape: $line"
        bound_field field_dir dir "$line" "C7 forward source record"
        [ "$field_dir" = "forward" ] ||
          then_failed "C7: forward source record reports dir=[$field_dir] (record: $line)"
        bound_field forward_payload bytes "$line" "C7 forward source record"
        bound_field forward_accepted accepted "$line" "C7 forward source record"
        rec_forward="$line"
        phase=3
        ;;
      *)
        then_failed "C7: expected the forward source record after the refusal, got: $line"
        ;;
      esac
      ;;
    3)
      case "$line" in
      "pipe|read|dir=forward|"*)
        record_is "$(fields_of "$line")" dir index bytes ||
          then_failed "C7: forward read record does not have the declared dir/index/bytes shape: $line"
        bound_field field_dir dir "$line" "C7 forward read record"
        [ "$field_dir" = "forward" ] ||
          then_failed "C7: forward read record reports dir=[$field_dir] (record: $line)"
        bound_field idx index "$line" "C7 forward read record"
        bound_field chunk bytes "$line" "C7 forward read record"
        [ "$idx" = "$n_fwd" ] ||
          then_failed "C7: forward read index [$idx] is not the successive read position [$n_fwd] (record: $line)"
        require_hex_chunk "$chunk" "C7 forward read chunk" "$line"
        joined_fwd+="$chunk"
        n_fwd=$((n_fwd + 1))
        ;;
      "pipe|write|dir=reverse|"*)
        [ "$n_fwd" -ge 1 ] ||
          then_failed "C7: the reverse source record precedes every forward read (stdout: [$(cat "$tmp/c7.out")])"
        record_is "$(fields_of "$line")" dir bytes accepted ||
          then_failed "C7: reverse source record does not have the declared dir/bytes/accepted shape: $line"
        bound_field field_dir dir "$line" "C7 reverse source record"
        [ "$field_dir" = "reverse" ] ||
          then_failed "C7: reverse source record reports dir=[$field_dir] (record: $line)"
        bound_field reverse_payload bytes "$line" "C7 reverse source record"
        bound_field reverse_accepted accepted "$line" "C7 reverse source record"
        rec_reverse="$line"
        phase=4
        ;;
      *)
        then_failed "C7: expected a forward read or the reverse source record, got: $line"
        ;;
      esac
      ;;
    4)
      case "$line" in
      "pipe|read|dir=reverse|"*)
        record_is "$(fields_of "$line")" dir index bytes ||
          then_failed "C7: reverse read record does not have the declared dir/index/bytes shape: $line"
        bound_field field_dir dir "$line" "C7 reverse read record"
        [ "$field_dir" = "reverse" ] ||
          then_failed "C7: reverse read record reports dir=[$field_dir] (record: $line)"
        bound_field idx index "$line" "C7 reverse read record"
        bound_field chunk bytes "$line" "C7 reverse read record"
        [ "$idx" = "$n_rev" ] ||
          then_failed "C7: reverse read index [$idx] is not the successive read position [$n_rev] (record: $line)"
        require_hex_chunk "$chunk" "C7 reverse read chunk" "$line"
        joined_rev+="$chunk"
        n_rev=$((n_rev + 1))
        ;;
      *)
        then_failed "C7: expected a reverse read after the reverse source record, got: $line"
        ;;
      esac
      ;;
    esac
  done

  [ "$phase" -eq 4 ] ||
    then_failed "C7: the record set ended before the reverse reads began (stdout: [$(cat "$tmp/c7.out")])"
  [ "$n_fwd" -ge 1 ] ||
    then_failed "C7: expected at least one forward read record (stdout: [$(cat "$tmp/c7.out")])"
  [ "$n_rev" -ge 1 ] ||
    then_failed "C7: expected at least one reverse read record (stdout: [$(cat "$tmp/c7.out")])"
  [ "$forward_payload" = "$forward_declared" ] ||
    then_failed "C7: forward source payload [$forward_payload] is not the declared 32-byte forward payload [$forward_declared]"
  require_decimal "$forward_accepted" "C7 forward source accepted count"
  [ "$forward_accepted" = "$forward_bytes" ] ||
    then_failed "C7: forward source accepted count [$forward_accepted] does not equal the $forward_bytes-byte payload (record: $rec_forward)"
  [ "$reverse_payload" = "$reverse_declared" ] ||
    then_failed "C7: reverse source payload [$reverse_payload] is not the declared 32-byte reverse payload [$reverse_declared]"
  require_decimal "$reverse_accepted" "C7 reverse source accepted count"
  [ "$reverse_accepted" = "$reverse_bytes" ] ||
    then_failed "C7: reverse source accepted count [$reverse_accepted] does not equal the $reverse_bytes-byte payload (record: $rec_reverse)"
  [ "$joined_fwd" = "$forward_payload" ] ||
    then_failed "C7: the forward read chunks [$joined_fwd] do not reconstruct the first connection's written payload [$forward_payload]"
  [ "$joined_rev" = "$reverse_payload" ] ||
    then_failed "C7: the reverse read chunks [$joined_rev] do not reconstruct the peer-written payload [$reverse_payload]"

  note "C7|ok|$rec_first|$rec_repeat|$rec_forward|reads_fwd=$n_fwd|joined_fwd=$joined_fwd|$rec_reverse|reads_rev=$n_rev|joined_rev=$joined_rev"
}

# --- C8 ------------------------------------------------------------------------------------------

# read_tally <file> — bind `tally_records` and `tally_bytes` to the file's `pipe|read|...` records, each validated
# through the same structural check a present read record must satisfy: the declared index/bytes field shape, a
# decimal index and a nonempty even-length lowercase hex chunk. A malformed read record fails the scenario's own
# Then instead of being skipped, so a zero tally cannot be produced by records the detector did not recognise.
# The function runs in the calling shell so a failure report is not captured with its count.
read_tally() {
  local file="$1" line idx chunk
  tally_records=0
  tally_bytes=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    "pipe|read|"*) ;;
    *) continue ;;
    esac
    record_is "$(fields_of "$line")" index bytes ||
      then_failed "C8: a pipe|read record does not have the declared index/bytes shape: $line"
    bound_field idx index "$line" "C8 read record"
    bound_field chunk bytes "$line" "C8 read record"
    require_decimal "$idx" "C8 read index"
    require_hex_chunk "$chunk" "C8 read chunk" "$line"
    tally_records=$((tally_records + 1))
    tally_bytes=$((tally_bytes + ${#chunk} / 2))
  done < "$file"
}

# c8 — one end is adopted as the receiving connection and the other stays an opaque, unadopted `Pipe.End`; that
# unused end is disposed, and the adopted peer then reads through `Pipe.connectedStream` until the adapter reports
# end of stream, with nothing ever written on the pair. The fixture parses the complete record set in order and
# binds the end-of-stream summary's after/chunks counts to the bytes and number of the actual read records, which
# must be none: an empty-data read, a synthesized or echoed summary, or an out-of-order record cannot pass. The
# no-read detector first counts one fixture-local, well-formed positive-control read record, so a zero result is
# an observation of the subject's stdout rather than a detector that never matches. The final record is the
# subject's lower-level native close-error control; it is parsed and required but is not held as evidence about
# `Pipe.End.dispose`, whose failure stays the subject's own nonzero exit.
c8() {
  local rc line rec_adopt rec_dispose rec_eof rec_close
  local adopt_name adopt_result dispose_name dispose_result
  local after chunks control_records control_bytes subject_records subject_bytes
  local close_source close_fd close_result close_error
  local control_chunk="00"
  local -a lines=()

  bounded "$EXE" c8 >"$tmp/c8.out" 2>"$tmp/c8.err"
  rc=$?
  subject_status C8 "$rc" "$tmp/c8.out" "$tmp/c8.err"

  # The absence detector's same-run affirmative control: one fixture-local, well-formed read record must be counted
  # through the identical detector before that detector is trusted to report the subject's zero. The control line
  # lives in its own file and is never part of the subject's captured stdout, nor counted as an observed read.
  printf 'pipe|read|index=0|bytes=%s\n' "$control_chunk" > "$tmp/c8.read-control"
  read_tally "$tmp/c8.read-control"
  control_records="$tally_records"
  control_bytes="$tally_bytes"
  [ "$control_records" -eq 1 ] ||
    then_failed "C8: the no-read detector counted its positive control $control_records time(s), expected exactly one (control: [$(cat "$tmp/c8.read-control")])"
  [ "$control_bytes" -eq $((${#control_chunk} / 2)) ] ||
    then_failed "C8: the no-read detector bound $control_bytes byte(s) to its positive control, expected $((${#control_chunk} / 2))"

  read_tally "$tmp/c8.out"
  subject_records="$tally_records"
  subject_bytes="$tally_bytes"
  [ "$subject_records" -eq 0 ] ||
    then_failed "C8: the subject printed $subject_records pipe|read record(s) although nothing was written to the pair; end of stream must be observed without a data read (stdout: [$(cat "$tmp/c8.out")])"
  [ "$subject_bytes" -eq 0 ] ||
    then_failed "C8: the subject's pipe|read records total $subject_bytes byte(s); nothing was written to the pair (stdout: [$(cat "$tmp/c8.out")])"

  line_count_is "$tmp/c8.out" 4 C8
  mapfile -t lines < "$tmp/c8.out"

  rec_adopt="${lines[0]}"
  rec_dispose="${lines[1]}"
  rec_eof="${lines[2]}"
  rec_close="${lines[3]}"

  case "$rec_adopt" in
  "pipe|adopt|"*) : ;;
  *) then_failed "C8: expected the adoption record first, got: $rec_adopt" ;;
  esac
  record_is "$(fields_of "$rec_adopt")" name result ||
    then_failed "C8: adoption record does not have the declared name/result shape: $rec_adopt"
  bound_field adopt_name name "$rec_adopt" "C8 adoption record"
  bound_field adopt_result result "$rec_adopt" "C8 adoption record"
  [ "$adopt_name" = "first" ] ||
    then_failed "C8: adoption record names the end [$adopt_name], expected first (record: $rec_adopt)"
  [ "$adopt_result" = "ok" ] ||
    then_failed "C8: the first end's adoption result is [$adopt_result], expected ok (record: $rec_adopt)"

  case "$rec_dispose" in
  "pipe|dispose|"*) : ;;
  *) then_failed "C8: expected the unused-end disposal record second, after the adoption, got: $rec_dispose" ;;
  esac
  record_is "$(fields_of "$rec_dispose")" name result ||
    then_failed "C8: disposal record does not have the declared name/result shape: $rec_dispose"
  bound_field dispose_name name "$rec_dispose" "C8 disposal record"
  bound_field dispose_result result "$rec_dispose" "C8 disposal record"
  [ "$dispose_name" = "unused" ] ||
    then_failed "C8: disposal record names the end [$dispose_name], expected unused (record: $rec_dispose)"
  [ "$dispose_result" = "ok" ] ||
    then_failed "C8: the unused end's disposal result is [$dispose_result], expected ok (record: $rec_dispose)"

  case "$rec_eof" in
  "pipe|eof|"*) : ;;
  *) then_failed "C8: expected the end-of-stream summary third, after the disposal, got: $rec_eof" ;;
  esac
  record_is "$(fields_of "$rec_eof")" after chunks ||
    then_failed "C8: end-of-stream summary does not have the declared after/chunks shape: $rec_eof"
  bound_field after after "$rec_eof" "C8 end-of-stream summary"
  bound_field chunks chunks "$rec_eof" "C8 end-of-stream summary"
  require_decimal "$after" "C8 end-of-stream bytes-after count"
  require_decimal "$chunks" "C8 end-of-stream chunk count"

  case "$rec_close" in
  "pipe|close-error|"*) : ;;
  *) then_failed "C8: expected the lower-level close-error record last, got: $rec_close" ;;
  esac
  record_is "$(fields_of "$rec_close")" source fd result error ||
    then_failed "C8: close-error record does not have the declared source/fd/result/error shape: $rec_close"
  bound_field close_source source "$rec_close" "C8 close-error record"
  bound_field close_fd fd "$rec_close" "C8 close-error record"
  bound_field close_result result "$rec_close" "C8 close-error record"
  bound_field close_error error "$rec_close" "C8 close-error record"
  [ "$close_source" = "raw" ] ||
    then_failed "C8: close-error record reports source=[$close_source], expected raw (record: $rec_close)"
  [ "$close_fd" = "2147483647" ] ||
    then_failed "C8: close-error record reports fd=[$close_fd], expected the invalid descriptor 2147483647 (record: $rec_close)"
  [ "$close_result" = "error" ] ||
    then_failed "C8: close-error record reports result=[$close_result], expected error (record: $rec_close)"

  [ "$after" -eq "$subject_bytes" ] ||
    then_failed "C8: end-of-stream after count [$after] is not the $subject_bytes byte(s) the actual read records delivered"
  [ "$chunks" -eq "$subject_records" ] ||
    then_failed "C8: end-of-stream chunks count [$chunks] is not the $subject_records actual read record(s)"

  note "C8|ok|$rec_adopt|$rec_dispose|$rec_eof|$rec_close|detector-control=$control_records"
}

# --- C9 ------------------------------------------------------------------------------------------

# c9 — the end whose token `End.adopt` consumed is disposed twice through the public `End.dispose`, and an
# unadopted end is disposed twice, all before the adopted connection exchanges the fixed forward and reverse
# payloads through `Pipe.connectedStream`. The five adoption/disposal receipts are required in the order the
# program performed them, then the forward source and its reads and the reverse source and its reads are parsed in
# order, each source payload and accepted count bound to its direction's concatenated read chunks. The
# twice-disposed token's connection is the one that reads the forward payload and writes the reverse payload, so a
# disposal that closed the adopted descriptor, or a second disposal that disturbed it, cannot carry both
# directions. The unadopted end's disposal is asserted only to return and to repeat harmlessly; whether it closed
# that descriptor and left its peer at end of stream is C8's outcome, not this scenario's.
c9() {
  local rc line field_dir idx chunk
  local rec_adopt rec_first_after_adopt rec_first_after_dispose
  local rec_spare_after_unused rec_spare_after_dispose rec_forward rec_reverse
  local forward_payload forward_accepted reverse_payload reverse_accepted
  local n_fwd=0 n_rev=0 phase=0 joined_fwd="" joined_rev=""
  local forward_declared reverse_declared forward_bytes reverse_bytes
  local -a lines=()
  forward_declared="00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef"
  reverse_declared="0123456789abcdeffedcba98765432100123456789abcdeffedcba9876543210"
  forward_bytes=$((${#forward_declared} / 2))
  reverse_bytes=$((${#reverse_declared} / 2))

  bounded "$EXE" c9 >"$tmp/c9.out" 2>"$tmp/c9.err"
  rc=$?
  subject_status C9 "$rc" "$tmp/c9.out" "$tmp/c9.err"

  mapfile -t lines < "$tmp/c9.out"
  [ "${#lines[@]}" -ge 9 ] ||
    then_failed "C9: expected five adoption/disposal receipts, both sources and one or more reads per direction, got ${#lines[@]} line(s) (stdout: [$(cat "$tmp/c9.out")])"

  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "C9 printed a blank record line (stdout: [$(cat "$tmp/c9.out")])"
    case "$phase" in
    0)
      [ "$line" = "pipe|adopt|name=first|result=ok" ] ||
        then_failed "C9: expected the adoption of first to succeed first, got: $line"
      rec_adopt="$line"
      phase=1
      ;;
    1)
      [ "$line" = "pipe|dispose|name=first|after=adopt|result=ok" ] ||
        then_failed "C9: expected the end spent by adoption to be disposed next, got: $line"
      rec_first_after_adopt="$line"
      phase=2
      ;;
    2)
      [ "$line" = "pipe|dispose|name=first|after=dispose|result=ok" ] ||
        then_failed "C9: expected the second disposal of the spent adopted end, got: $line"
      rec_first_after_dispose="$line"
      phase=3
      ;;
    3)
      [ "$line" = "pipe|dispose|name=spare|after=unused|result=ok" ] ||
        then_failed "C9: expected the unused end's first disposal next, got: $line"
      rec_spare_after_unused="$line"
      phase=4
      ;;
    4)
      [ "$line" = "pipe|dispose|name=spare|after=dispose|result=ok" ] ||
        then_failed "C9: expected the unused end's second disposal next, got: $line"
      rec_spare_after_dispose="$line"
      phase=5
      ;;
    5)
      case "$line" in
      "pipe|write|dir=forward|"*)
        record_is "$(fields_of "$line")" dir bytes accepted ||
          then_failed "C9: forward source record does not have the declared dir/bytes/accepted shape: $line"
        bound_field field_dir dir "$line" "C9 forward source record"
        [ "$field_dir" = "forward" ] ||
          then_failed "C9: forward source record reports dir=[$field_dir] (record: $line)"
        bound_field forward_payload bytes "$line" "C9 forward source record"
        bound_field forward_accepted accepted "$line" "C9 forward source record"
        rec_forward="$line"
        phase=6
        ;;
      *)
        then_failed "C9: expected the forward source record after the disposals, got: $line"
        ;;
      esac
      ;;
    6)
      case "$line" in
      "pipe|read|dir=forward|"*)
        record_is "$(fields_of "$line")" dir index bytes ||
          then_failed "C9: forward read record does not have the declared dir/index/bytes shape: $line"
        bound_field field_dir dir "$line" "C9 forward read record"
        [ "$field_dir" = "forward" ] ||
          then_failed "C9: forward read record reports dir=[$field_dir] (record: $line)"
        bound_field idx index "$line" "C9 forward read record"
        bound_field chunk bytes "$line" "C9 forward read record"
        [ "$idx" = "$n_fwd" ] ||
          then_failed "C9: forward read index [$idx] is not the successive read position [$n_fwd] (record: $line)"
        require_hex_chunk "$chunk" "C9 forward read chunk" "$line"
        joined_fwd+="$chunk"
        n_fwd=$((n_fwd + 1))
        ;;
      "pipe|write|dir=reverse|"*)
        [ "$n_fwd" -ge 1 ] ||
          then_failed "C9: the reverse source record precedes every forward read (stdout: [$(cat "$tmp/c9.out")])"
        record_is "$(fields_of "$line")" dir bytes accepted ||
          then_failed "C9: reverse source record does not have the declared dir/bytes/accepted shape: $line"
        bound_field field_dir dir "$line" "C9 reverse source record"
        [ "$field_dir" = "reverse" ] ||
          then_failed "C9: reverse source record reports dir=[$field_dir] (record: $line)"
        bound_field reverse_payload bytes "$line" "C9 reverse source record"
        bound_field reverse_accepted accepted "$line" "C9 reverse source record"
        rec_reverse="$line"
        phase=7
        ;;
      *)
        then_failed "C9: expected a forward read or the reverse source record, got: $line"
        ;;
      esac
      ;;
    7)
      case "$line" in
      "pipe|read|dir=reverse|"*)
        record_is "$(fields_of "$line")" dir index bytes ||
          then_failed "C9: reverse read record does not have the declared dir/index/bytes shape: $line"
        bound_field field_dir dir "$line" "C9 reverse read record"
        [ "$field_dir" = "reverse" ] ||
          then_failed "C9: reverse read record reports dir=[$field_dir] (record: $line)"
        bound_field idx index "$line" "C9 reverse read record"
        bound_field chunk bytes "$line" "C9 reverse read record"
        [ "$idx" = "$n_rev" ] ||
          then_failed "C9: reverse read index [$idx] is not the successive read position [$n_rev] (record: $line)"
        require_hex_chunk "$chunk" "C9 reverse read chunk" "$line"
        joined_rev+="$chunk"
        n_rev=$((n_rev + 1))
        ;;
      *)
        then_failed "C9: expected a reverse read after the reverse source record, got: $line"
        ;;
      esac
      ;;
    esac
  done

  [ "$phase" -eq 7 ] ||
    then_failed "C9: the record set ended before the reverse reads began (stdout: [$(cat "$tmp/c9.out")])"
  [ "$n_fwd" -ge 1 ] ||
    then_failed "C9: expected at least one forward read record (stdout: [$(cat "$tmp/c9.out")])"
  [ "$n_rev" -ge 1 ] ||
    then_failed "C9: expected at least one reverse read record (stdout: [$(cat "$tmp/c9.out")])"
  [ "$forward_payload" = "$forward_declared" ] ||
    then_failed "C9: forward source payload [$forward_payload] is not the declared 32-byte forward payload [$forward_declared]"
  require_decimal "$forward_accepted" "C9 forward source accepted count"
  [ "$forward_accepted" = "$forward_bytes" ] ||
    then_failed "C9: forward source accepted count [$forward_accepted] does not equal the $forward_bytes-byte payload (record: $rec_forward)"
  [ "$reverse_payload" = "$reverse_declared" ] ||
    then_failed "C9: reverse source payload [$reverse_payload] is not the declared 32-byte reverse payload [$reverse_declared]"
  require_decimal "$reverse_accepted" "C9 reverse source accepted count"
  [ "$reverse_accepted" = "$reverse_bytes" ] ||
    then_failed "C9: reverse source accepted count [$reverse_accepted] does not equal the $reverse_bytes-byte payload (record: $rec_reverse)"
  [ "$joined_fwd" = "$forward_payload" ] ||
    then_failed "C9: the forward read chunks [$joined_fwd] do not reconstruct the peer-written payload [$forward_payload]"
  [ "$joined_rev" = "$reverse_payload" ] ||
    then_failed "C9: the reverse read chunks [$joined_rev] do not reconstruct the spent adopted end's written payload [$reverse_payload]"

  note "C9|ok|$rec_adopt|$rec_first_after_adopt|$rec_first_after_dispose|$rec_spare_after_unused|$rec_spare_after_dispose|$rec_forward|reads_fwd=$n_fwd|joined_fwd=$joined_fwd|$rec_reverse|reads_rev=$n_rev|joined_rev=$joined_rev"
}

# --- C10 ------------------------------------------------------------------------------------------

# c10 — one fresh pair is adopted one end per selected loop; the writer sends the fixed 32-byte payload through
# `Pipe.connectedStream`, the peer reads it through the same adapter, and the writer's own adapter `flush` is then
# called and awaited. The two adoption records' contexts must be distinct, and the final flush record's context
# must equal the writer's own adoption context, so the successful flush is bound to the same adopted live slot the
# writer's write crossed rather than to a separately constructed connection. The peer's read chunks are bound to
# the parsed writer payload, so the exchange that identifies the route is a real observation; it is not claimed as
# a flush barrier, and the fixture asserts nothing about flush draining or awaiting pending bytes.
c10() {
  local rc line field_name idx chunk
  local rec_adopt_writer rec_adopt_peer rec_write rec_flush
  local writer_ctx peer_ctx flush_ctx flush_result
  local declared payload accepted accepted_bytes payload_bytes
  local n_reads=0 phase=0 joined=""
  local -a lines=()
  declared="00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef"
  payload_bytes=$((${#declared} / 2))

  bounded "$EXE" c10 >"$tmp/c10.out" 2>"$tmp/c10.err"
  rc=$?
  subject_status C10 "$rc" "$tmp/c10.out" "$tmp/c10.err"

  mapfile -t lines < "$tmp/c10.out"
  [ "${#lines[@]}" -ge 5 ] ||
    then_failed "C10: expected two adoption records, one source record, one or more read records and one flush record, got ${#lines[@]} line(s) (stdout: [$(cat "$tmp/c10.out")])"

  for line in "${lines[@]}"; do
    [ -n "$line" ] || then_failed "C10 printed a blank record line (stdout: [$(cat "$tmp/c10.out")])"
    case "$phase" in
    0)
      case "$line" in
      "pipe|adopt|name=writer|"*)
        record_is "$(fields_of "$line")" name ctx ||
          then_failed "C10: writer adoption record does not have the declared name/ctx shape: $line"
        bound_field field_name name "$line" "C10 writer adoption record"
        [ "$field_name" = "writer" ] ||
          then_failed "C10: first adoption record reports name=[$field_name], expected writer (record: $line)"
        bound_field writer_ctx ctx "$line" "C10 writer adoption record"
        require_decimal "$writer_ctx" "C10 writer adoption context"
        rec_adopt_writer="$line"
        phase=1
        ;;
      *)
        then_failed "C10: expected the writer adoption record first, got: $line"
        ;;
      esac
      ;;
    1)
      case "$line" in
      "pipe|adopt|name=peer|"*)
        record_is "$(fields_of "$line")" name ctx ||
          then_failed "C10: peer adoption record does not have the declared name/ctx shape: $line"
        bound_field field_name name "$line" "C10 peer adoption record"
        [ "$field_name" = "peer" ] ||
          then_failed "C10: second adoption record reports name=[$field_name], expected peer (record: $line)"
        bound_field peer_ctx ctx "$line" "C10 peer adoption record"
        require_decimal "$peer_ctx" "C10 peer adoption context"
        [ "$writer_ctx" != "$peer_ctx" ] ||
          then_failed "C10: the writer and peer adoption records report the same context [$writer_ctx]"
        rec_adopt_peer="$line"
        phase=2
        ;;
      *)
        then_failed "C10: expected the peer adoption record after the writer's, got: $line"
        ;;
      esac
      ;;
    2)
      case "$line" in
      "pipe|write|bytes="*)
        record_is "$(fields_of "$line")" bytes accepted ||
          then_failed "C10: source record does not have the declared bytes/accepted shape: $line"
        bound_field payload bytes "$line" "C10 source record"
        bound_field accepted accepted "$line" "C10 source record"
        require_hex_chunk "$payload" "C10 source payload" "$line"
        [ "$payload" = "$declared" ] ||
          then_failed "C10: source payload [$payload] is not the declared $payload_bytes-byte payload [$declared]"
        require_decimal "$accepted" "C10 source accepted count"
        accepted_bytes=$((${#payload} / 2))
        [ "$accepted" = "$accepted_bytes" ] ||
          then_failed "C10: source accepted count [$accepted] does not equal the $accepted_bytes-byte payload (record: $line)"
        rec_write="$line"
        phase=3
        ;;
      *)
        then_failed "C10: expected the source record after the two adoptions, got: $line"
        ;;
      esac
      ;;
    3)
      case "$line" in
      "pipe|read|index="*)
        record_is "$(fields_of "$line")" index bytes ||
          then_failed "C10: read record does not have the declared index/bytes shape: $line"
        bound_field idx index "$line" "C10 read record"
        bound_field chunk bytes "$line" "C10 read record"
        [ "$idx" = "$n_reads" ] ||
          then_failed "C10: read index [$idx] is not the successive read position [$n_reads] (record: $line)"
        require_hex_chunk "$chunk" "C10 read chunk" "$line"
        joined+="$chunk"
        n_reads=$((n_reads + 1))
        ;;
      "pipe|flush|name=writer|"*)
        [ "$n_reads" -ge 1 ] ||
          then_failed "C10: the flush record precedes every read record (stdout: [$(cat "$tmp/c10.out")])"
        record_is "$(fields_of "$line")" name ctx result ||
          then_failed "C10: flush record does not have the declared name/ctx/result shape: $line"
        bound_field field_name name "$line" "C10 flush record"
        [ "$field_name" = "writer" ] ||
          then_failed "C10: flush record reports name=[$field_name], expected writer (record: $line)"
        bound_field flush_ctx ctx "$line" "C10 flush record"
        bound_field flush_result result "$line" "C10 flush record"
        require_decimal "$flush_ctx" "C10 flush context"
        [ "$flush_result" = "ok" ] ||
          then_failed "C10: flush record reports result=[$flush_result], expected ok (record: $line)"
        rec_flush="$line"
        phase=4
        ;;
      *)
        then_failed "C10: expected a read record or the flush record, got: $line"
        ;;
      esac
      ;;
    4)
      then_failed "C10: unexpected record after the flush record: $line"
      ;;
    esac
  done

  [ "$phase" -eq 4 ] ||
    then_failed "C10: the record set ended before the flush record was observed (stdout: [$(cat "$tmp/c10.out")])"
  [ "$flush_ctx" = "$writer_ctx" ] ||
    then_failed "C10: the flush record's context [$flush_ctx] is not the writer's adoption context [$writer_ctx]"
  [ "$joined" = "$payload" ] ||
    then_failed "C10: the read chunks [$joined] do not reconstruct the writer's payload [$payload]"

  note "C10|ok|$rec_adopt_writer|$rec_adopt_peer|$rec_write|reads=$n_reads|joined=$joined|$rec_flush"
}

# --- C11 ------------------------------------------------------------------------------------------

# c11 — one runtime client owns a fresh carrier loop on the calling thread, bootstraps and registers it, and
# submits one public `Pipe.End.adopt` on it, driving the adoption's step only as far as the park. No thread
# drives the loop, so the queued submission cannot complete. The client then calls the public
# `LeanIn.Runtime.npUvCtxFree` on that loop's handle once. The subject prints the same adoption task's state at
# that boundary first and the free call's result second, so a settlement marker can only precede the
# free-return marker when that task recorded it during the call. The fixture binds both records to one context
# and requires free result 1 and settlement with result=error; a pending task fails the Then.
c11() {
  local rc adopt_line free_line adopt_ctx adopt_after adopt_state adopt_result free_ctx free_result
  local -a lines=()
  bounded "$EXE" c11 >"$tmp/c11.out" 2>"$tmp/c11.err"
  rc=$?
  subject_status C11 "$rc" "$tmp/c11.out" "$tmp/c11.err"

  mapfile -t lines < "$tmp/c11.out"
  [ "${#lines[@]}" -eq 2 ] ||
    then_failed "C11: expected the adoption-boundary record and the free-return record, got ${#lines[@]} line(s) (stdout: [$(cat "$tmp/c11.out")])"
  adopt_line="${lines[0]}"
  free_line="${lines[1]}"
  [ -n "$adopt_line" ] || then_failed "C11 printed a blank first record line (stdout: [$(cat "$tmp/c11.out")])"
  [ -n "$free_line" ] || then_failed "C11 printed a blank second record line (stdout: [$(cat "$tmp/c11.out")])"

  case "$adopt_line" in
  "pipe|adopt|"*) : ;;
  *) then_failed "C11: the free-return record precedes any adoption-settlement record (stdout: [$(cat "$tmp/c11.out")])" ;;
  esac
  bound_field adopt_ctx ctx "$adopt_line" "C11 adoption record"
  require_decimal "$adopt_ctx" "C11 adoption record context"
  bound_field adopt_after after "$adopt_line" "C11 adoption record"
  [ "$adopt_after" = "free" ] ||
    then_failed "C11: the adoption record reports after=[$adopt_after], expected free (record: $adopt_line)"
  bound_field adopt_state state "$adopt_line" "C11 adoption record"
  case "$adopt_state" in
  pending)
    record_is "$(fields_of "$adopt_line")" ctx after state ||
      then_failed "C11: the pending adoption record does not have the declared ctx/after/state shape: $adopt_line"
    ;;
  settled)
    record_is "$(fields_of "$adopt_line")" ctx after state result ||
      then_failed "C11: the settled adoption record does not have the declared ctx/after/state/result shape: $adopt_line"
    bound_field adopt_result result "$adopt_line" "C11 adoption record"
    ;;
  *)
    then_failed "C11: the adoption record reports state=[$adopt_state], expected pending or settled (record: $adopt_line)"
    ;;
  esac

  case "$free_line" in
  "pipe|free|"*) : ;;
  *) then_failed "C11: the second record is not the free-return record: $free_line" ;;
  esac
  record_is "$(fields_of "$free_line")" ctx result ||
    then_failed "C11: the free-return record does not have the declared ctx/result shape: $free_line"
  bound_field free_ctx ctx "$free_line" "C11 free-return record"
  require_decimal "$free_ctx" "C11 free-return record context"
  [ "$free_ctx" = "$adopt_ctx" ] ||
    then_failed "C11: the free-return context [$free_ctx] is not the adoption context [$adopt_ctx]"
  bound_field free_result result "$free_line" "C11 free-return record"
  require_decimal "$free_result" "C11 free-return result"
  [ "$free_result" = "1" ] ||
    then_failed "C11: the public free call returned [$free_result], expected 1 (record: $free_line)"

  # The Then: with the free call's complete-teardown result and context already bound above, the same adoption
  # task must have settled with an error at this boundary.
  [ "$adopt_state" = "settled" ] ||
    then_failed "C11: the same adoption task had not settled before the free call returned (records: [$adopt_line] [$free_line])"
  [ "$adopt_result" = "error" ] ||
    then_failed "C11: the settled adoption task reports result=[$adopt_result], expected error (record: $adopt_line)"

  note "C11|ok|$adopt_line|$free_line"
}

case "$scenario" in
C1) c1 ;;
C2) c2 ;;
C3) c3 ;;
C4) c4 ;;
C5) c5 ;;
C6) c6 ;;
C7) c7 ;;
C8) c8 ;;
C9) c9 ;;
C10) c10 ;;
C11) c11 ;;
*) setup_error "unknown scenario: $scenario" "usage: nix develop -c bash tests/pipe.sh <C1|C2|C3|C4|C5|C6|C7|C8|C9|C10|C11>" ;;
esac

exit 0

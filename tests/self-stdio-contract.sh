#!/usr/bin/env bash
# Self-stdio adopted standard streams contract checks: see tests/self-stdio-contract.md.
#
# Build the public executable once in a clean checkout:
#   nix develop -c lake build controls
#
# Then run one scenario from the repository root:
#   nix develop -c bash tests/self-stdio-contract.sh SS5
#   nix develop -c bash tests/self-stdio-contract.sh SS6
#   nix develop -c bash tests/self-stdio-contract.sh SS7
#   nix develop -c bash tests/self-stdio-contract.sh SS8
#
# The fixture drives the public `controls` executable's `--self-stdio` modes (`SS5`, `SS6` piped into its
# `SS6-read` companion, the `SS7 untouched`/`SS7 adopted` variants, and `SS8`) and parses its records field by
# field. It stages only local pipes and temporary files; no network service, model or live clock is reached.
#
# Exit statuses classify a run exactly:
#   0   the scenario's Then holds
#   1   the scenario's own Then failed (a named record field or captured-stream relation did not hold, or the
#       driver reported its own scenario assertion failed)
#   2   setup only (missing executable, invocation failure, watchdog expiry, missing/repeated/malformed record,
#       or a false affirmative control)
set -euo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'self-stdio-contract: SETUP ERROR: cannot resolve the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'self-stdio-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-120}"
readonly EXE=".lake/build/bin/controls"
readonly scenario="${1:-}"

setup_error() {
  printf 'self-stdio-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'self-stdio-contract: %s THEN FAILED: %s\n' "$scenario" "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }

case "$scenario" in
SS5 | SS6 | SS7 | SS8) ;;
*)
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/self-stdio-contract.sh <SS5|SS6|SS7|SS8>"
  ;;
esac

[ -x "$EXE" ] || setup_error "missing executable: $EXE" \
  "run 'nix develop -c lake build controls' in this checkout first"
SELF="$(realpath "$EXE")" || setup_error "the executable path did not resolve: $EXE"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- record and stream readers -----------------------------------------------------------------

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
  if [ "$n" -ne 1 ] || [ -z "$val" ]; then return 1; fi
  printf '%s' "$val"
}

bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" bound
  bound="$(field "$key" "$rec")" ||
    setup_error "$what: record has no single nonempty $key field (record: [$rec])"
  printf -v "$var" '%s' "$bound"
}

# check_record_shape <record> <case id> <what> <field>... — the record is `record:selfstdio|case=<id>|` followed
# by exactly the named `field=value` fields in order, each nonempty and appearing once. An extra, missing,
# empty, reordered or duplicated field is a malformed record, a setup failure rather than a scenario result.
check_record_shape() {
  local rec="$1" id="$2" what="$3"
  shift 3
  case "$rec" in
  "record:selfstdio|case=$id|"*) ;;
  *) setup_error "$what: record does not begin record:selfstdio|case=$id| (record: [$rec])" ;;
  esac
  local tail="${rec#"record:selfstdio|case=$id|"}"
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || setup_error "$what: unexpected extra field [$tok] (record: [$rec])"
    case "$tok" in
    "$k="?*) ;;
    *) setup_error "$what: expected field $k=<value>, got [$tok] (record: [$rec])" ;;
    esac
    n=$((n + 1))
  done < <(tokens "$tail")
  [ "$n" -eq "${#want[@]}" ] ||
    setup_error "$what: expected fields ${want[*]} in order, got $n (record: [$rec])"
}

# extract_record <file> <case id> <what> — the one nonempty stdout line beginning with
# `record:selfstdio|case=<id>|`. None or more than one is reported as a setup condition with the observed output.
extract_record() {
  local file="$1" id="$2" what="$3" line
  local -a matches=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    "record:selfstdio|case=$id|"*) matches+=("$line") ;;
    esac
  done < "$file"
  if [ "${#matches[@]}" -ne 1 ]; then
    setup_error "$what: expected exactly one record:selfstdio|case=$id| line, found ${#matches[@]}" \
      "output: [$(head -c 400 "$file" 2>/dev/null || true)]"
  fi
  printf '%s' "${matches[0]}"
}

require_decimal() {
  local value="$1" what="$2" record="$3"
  if [ -z "$value" ]; then then_failed "$what is empty (record: [$record])"; fi
  case "$value" in
  *[!0-9]*) then_failed "$what [$value] is not decimal (record: [$record])" ;;
  esac
}

require_hex() {
  local value="$1" what="$2" record="$3"
  if [ -z "$value" ]; then then_failed "$what is empty (record: [$record])"; fi
  case "$value" in
  *[!0-9a-f]*) then_failed "$what [$value] is not lowercase hex (record: [$record])" ;;
  esac
  if [ $((${#value} % 2)) -ne 0 ]; then
    then_failed "$what [$value] has an odd number of hex digits (record: [$record])"
  fi
}

hex_of() { od -An -tx1 -v | tr -d ' \n'; }

hex_to_file() {
  local hex="$1" file="$2" i byte
  : > "$file"
  for ((i = 0; i < ${#hex}; i += 2)); do
    printf -v byte '%d' "0x${hex:i:2}"
    printf "\\$(printf '%03o' "$byte")" >> "$file"
  done
}

pad16() {
  local s="$1" dots="" n
  n=$((16 - ${#s}))
  while [ "$n" -gt 0 ]; do
    dots+="."
    n=$((n - 1))
  done
  printf '%s%s' "$s" "$dots"
}

check_subject_status() {
  local what="$1" rc="$2" out="$3" err="$4" out_text err_text
  case "$rc" in
  0) return 0 ;;
  1)
    out_text="$(cat "$out" 2>/dev/null || true)"
    err_text="$(cat "$err" 2>/dev/null || true)"
    then_failed "$what: the subject reported its own scenario assertion failed (exit 1)" \
      "stdout: [$out_text]" "stderr: [$err_text]"
    ;;
  2)
    out_text="$(cat "$out" 2>/dev/null || true)"
    err_text="$(cat "$err" 2>/dev/null || true)"
    setup_error "$what: the subject reported a setup failure (exit 2)" \
      "stdout: [$out_text]" "stderr: [$err_text]"
    ;;
  124)
    setup_error "$what: the invocation did not finish within ${WATCHDOG}s (watchdog bound; neither Then nor assertion evidence)" \
      "stdout: [$(cat "$out" 2>/dev/null || true)]" "stderr: [$(cat "$err" 2>/dev/null || true)]"
    ;;
  137)
    setup_error "$what: the invocation was terminated by SIGKILL (neither Then nor setup evidence)" \
      "stdout: [$(cat "$out" 2>/dev/null || true)]" "stderr: [$(cat "$err" 2>/dev/null || true)]"
    ;;
  *)
    setup_error "$what: the invocation exited $rc" \
      "stdout: [$(cat "$out" 2>/dev/null || true)]" "stderr: [$(cat "$err" 2>/dev/null || true)]"
    ;;
  esac
}

# --- token grammar parser and its shared split control ----------------------------------------

declare -a VIOLATIONS=()
declare -a WRITER_SEQS=()
declare -a D8_SEQS=()
SCANNED_TOKENS=0

# scan_token_file <file> <W|D8> <label> — parse every line as one whole send token:
#   W<writer>:<seq>:<16-char p<writer>s<seq> padded with '.'>:END
#   D8:<seq>:<16-char d<seq> padded with '.'>:END
# Each malformed, partial, payload-mismatched, out-of-range, duplicated or (for W) non-increasing line appends to
# VIOLATIONS. For W each writer's seqs append to WRITER_SEQS[writer]; for D8 each seq appends to D8_SEQS.
scan_token_file() {
  local file="$1" kind="$2" label="$3"
  local line payload expected writer seq prev existing last n=0
  local -a lines=()
  mapfile -t lines < "$file"
  VIOLATIONS=()
  WRITER_SEQS=("" "" "" "")
  D8_SEQS=()
  SCANNED_TOKENS=0
  if [ -s "$file" ]; then
    last="$(tail -c 1 "$file" | od -An -tu1 | tr -d ' \n')"
    if [ "$last" != 10 ]; then
      VIOLATIONS+=("$label: stream does not end with a newline (last byte [$last])")
    fi
  fi
  for line in "${lines[@]}"; do
    n=$((n + 1))
    if [ "$kind" = W ]; then
      if [[ "$line" =~ ^W([0-9]+):([0-9]+):(.{16}):END$ ]]; then
        writer=$((10#${BASH_REMATCH[1]}))
        seq=$((10#${BASH_REMATCH[2]}))
        payload="${BASH_REMATCH[3]}"
        if [ "$writer" -gt 3 ] || [ "$seq" -gt 7 ]; then
          VIOLATIONS+=("$label line $n: writer/seq out of range: [$line]")
          continue
        fi
        expected="$(pad16 "p${writer}s${seq}")"
        if [ "$payload" != "$expected" ]; then
          VIOLATIONS+=("$label line $n: payload [$payload] is not writer $writer seq $seq expected [$expected]")
          continue
        fi
        prev=""
        if [ -n "${WRITER_SEQS[$writer]}" ]; then prev="${WRITER_SEQS[$writer]##*,}"; fi
        if [ -n "$prev" ] && [ "$seq" -le "$prev" ]; then
          VIOLATIONS+=("$label line $n: writer $writer seq $seq is not strictly after $prev")
        fi
        if [ -n "${WRITER_SEQS[$writer]}" ]; then
          WRITER_SEQS[$writer]="${WRITER_SEQS[$writer]},$seq"
        else
          WRITER_SEQS[$writer]="$seq"
        fi
        SCANNED_TOKENS=$((SCANNED_TOKENS + 1))
      else
        VIOLATIONS+=("$label line $n: malformed or split token [$line]")
      fi
    else
      if [[ "$line" =~ ^D8:([0-9]+):(.{16}):END$ ]]; then
        seq=$((10#${BASH_REMATCH[1]}))
        payload="${BASH_REMATCH[2]}"
        if [ "$seq" -gt 7 ]; then
          VIOLATIONS+=("$label line $n: seq out of range: [$line]")
          continue
        fi
        expected="$(pad16 "d${seq}")"
        if [ "$payload" != "$expected" ]; then
          VIOLATIONS+=("$label line $n: payload [$payload] is not seq $seq expected [$expected]")
          continue
        fi
        if [ "${#D8_SEQS[@]}" -gt 0 ]; then
          for existing in "${D8_SEQS[@]}"; do
            if [ "$existing" = "$seq" ]; then
              VIOLATIONS+=("$label line $n: duplicate D8 seq $seq")
            fi
          done
        fi
        D8_SEQS+=("$seq")
        SCANNED_TOKENS=$((SCANNED_TOKENS + 1))
      else
        VIOLATIONS+=("$label line $n: malformed or split token [$line]")
      fi
    fi
  done
}

# assert_split_control <W|D8> — the split detector's affirmative control: a token cut mid-payload and
# interleaved with another token's bytes, fed through the same parser. If the parser does not flag it, the empty
# violation list on the real stream would be vacuous, so this is a setup failure.
assert_split_control() {
  local kind="$1" ctrl="$tmp/split-$1.txt"
  case "$kind" in
  W) printf '%s\n' 'W0:0:p0s0....W1:0:p1s0............:END........:END' > "$ctrl" ;;
  D8) printf '%s\n' 'D8:0:d0......D8:1:d1..............:END........:END' > "$ctrl" ;;
  *) setup_error "internal: unknown split-control token kind [$kind]" ;;
  esac
  scan_token_file "$ctrl" "$kind" "split-control $kind"
  if [ "${#VIOLATIONS[@]}" -eq 0 ]; then
    setup_error "split detector affirmative control: the parser did not flag a cut-mid-payload interleaved stream" \
      "synthetic stream: [$(cat "$ctrl")]"
  fi
}

# --- SS5 — concurrent-writer whole-send atomicity ----------------------------------------------

ss5() {
  local out="$tmp/ss5.out" err="$tmp/ss5.err" tokfile="$tmp/ss5.tokens" rec
  local rc=0 writers sends_per total_sends completed complete
  local order0 order1 order2 order3 expected_order
  local k msg

  assert_split_control W

  bounded "$SELF" --self-stdio SS5 >"$out" 2>"$err" || rc=$?
  check_subject_status "SS5" "$rc" "$out" "$err"

  rec="$(extract_record "$out" SS5 "SS5")"
  check_record_shape "$rec" SS5 "SS5 record" writers sendsPerWriter totalSends \
    writer0Order writer1Order writer2Order writer3Order completedSends complete
  bound_field writers writers "$rec" "SS5 record"
  bound_field sends_per sendsPerWriter "$rec" "SS5 record"
  bound_field total_sends totalSends "$rec" "SS5 record"
  bound_field order0 writer0Order "$rec" "SS5 record"
  bound_field order1 writer1Order "$rec" "SS5 record"
  bound_field order2 writer2Order "$rec" "SS5 record"
  bound_field order3 writer3Order "$rec" "SS5 record"
  bound_field completed completedSends "$rec" "SS5 record"
  bound_field complete complete "$rec" "SS5 record"

  grep -v -x -F "$rec" "$out" > "$tokfile" || true
  scan_token_file "$tokfile" W "SS5 capture"
  if [ "${#VIOLATIONS[@]}" -ne 0 ]; then
    for msg in "${VIOLATIONS[@]}"; do printf '  %s\n' "$msg" >&2; done
    then_failed "SS5: the captured fd 1 stream reported ${#VIOLATIONS[@]} split/grammar violation(s)"
  fi

  if [ "$SCANNED_TOKENS" -ne 32 ]; then
    then_failed "SS5: the captured fd 1 stream held $SCANNED_TOKENS whole tokens, expected 32 (4 writers x 8 sends)" \
      "stream: [$(cat "$tokfile")]"
  fi
  expected_order="0,1,2,3,4,5,6,7"
  for k in 0 1 2 3; do
    if [ "${WRITER_SEQS[$k]}" != "$expected_order" ]; then
      then_failed "SS5: captured writer $k seq order [${WRITER_SEQS[$k]}] is not strictly increasing 0..7" \
        "stream: [$(cat "$tokfile")]"
    fi
  done

  if [ "$writers" != 4 ]; then then_failed "SS5 record: writers=[$writers], expected 4"; fi
  if [ "$sends_per" != 8 ]; then then_failed "SS5 record: sendsPerWriter=[$sends_per], expected 8"; fi
  if [ "$total_sends" != 32 ]; then then_failed "SS5 record: totalSends=[$total_sends], expected 32"; fi
  if [ "$completed" != 32 ]; then then_failed "SS5 record: completedSends=[$completed], expected 32"; fi
  if [ "$complete" != yes ]; then then_failed "SS5 record: complete=[$complete], expected yes"; fi
  if [ "$order0" != "${WRITER_SEQS[0]}" ]; then
    then_failed "SS5 record: writer0Order=[$order0] differs from the captured stream order [${WRITER_SEQS[0]}]"
  fi
  if [ "$order1" != "${WRITER_SEQS[1]}" ]; then
    then_failed "SS5 record: writer1Order=[$order1] differs from the captured stream order [${WRITER_SEQS[1]}]"
  fi
  if [ "$order2" != "${WRITER_SEQS[2]}" ]; then
    then_failed "SS5 record: writer2Order=[$order2] differs from the captured stream order [${WRITER_SEQS[2]}]"
  fi
  if [ "$order3" != "${WRITER_SEQS[3]}" ]; then
    then_failed "SS5 record: writer3Order=[$order3] differs from the captured stream order [${WRITER_SEQS[3]}]"
  fi

  note "SS5|ok|tokens=$SCANNED_TOKENS|splitViolations=0|writers=$writers|sendsPerWriter=$sends_per|completedSends=$completed"
}

# --- SS6 — a child reads the parent's bytes across the real fd 1 -> pipe -> fd 0 boundary -------------

DETECTOR_IS_CONTROL=no

record_fail() {
  local msg="$1"
  shift
  if [ "$DETECTOR_IS_CONTROL" = yes ]; then
    setup_error "$msg" "$@"
  else
    then_failed "$msg" "$@"
  fi
}

# parse_reader_record <record> <what> — parse and bind the SS6-read record's named fields into R_ROLE,
# R_READ_HEX, R_READ_BYTES, R_CHUNKS and R_RECV_PRESENT, and validate the record's own shapes and invariants.
parse_reader_record() {
  local rec="$1" what="$2" n
  check_record_shape "$rec" SS6 "$what" role read readBytes chunks recvPresent
  bound_field R_ROLE role "$rec" "$what"
  bound_field R_READ_HEX read "$rec" "$what"
  bound_field R_READ_BYTES readBytes "$rec" "$what"
  bound_field R_CHUNKS chunks "$rec" "$what"
  bound_field R_RECV_PRESENT recvPresent "$rec" "$what"
  if [ "$R_ROLE" != reader ]; then
    record_fail "$what: role=[$R_ROLE], expected reader (record: [$rec])"
  fi
  case "$R_READ_HEX" in
  '' | *[!0-9a-f]*) record_fail "$what: read=[$R_READ_HEX] is not lowercase hex (record: [$rec])" ;;
  esac
  if [ $((${#R_READ_HEX} % 2)) -ne 0 ]; then
    record_fail "$what: read hex [$R_READ_HEX] has an odd number of digits (record: [$rec])"
  fi
  case "$R_READ_BYTES" in
  '' | *[!0-9]*) record_fail "$what: readBytes=[$R_READ_BYTES] is not decimal (record: [$rec])" ;;
  esac
  n=$((${#R_READ_HEX} / 2))
  if [ "$R_READ_BYTES" -ne "$n" ]; then
    record_fail "$what: readBytes=$R_READ_BYTES does not equal the decoded read length $n (record: [$rec])"
  fi
  case "$R_CHUNKS" in
  '' | *[!0-9]*) record_fail "$what: chunks=[$R_CHUNKS] is not decimal (record: [$rec])" ;;
  esac
  if [ "$R_CHUNKS" -lt 1 ]; then
    record_fail "$what: chunks=$R_CHUNKS, expected >= 1 (record: [$rec])"
  fi
  if [ "$R_RECV_PRESENT" != yes ]; then
    record_fail "$what: recvPresent=[$R_RECV_PRESENT], expected yes (record: [$rec])"
  fi
}

ss6() {
  local out="$tmp/ss6.out" err="$tmp/ss6.err" rc=0
  local ctrl_out="$tmp/ss6.control.out" ctrl_err="$tmp/ss6.control.err" crc=0
  local rec ctrl_rec read_bin parent_rec p_role sent_hex sent_bytes written tail_hex n
  local main_read_bytes main_chunks main_recv
  local -a plines=()
  local payload_text='SS6-PARENT-PAYLOAD-0123456789abcdef' payload_hex

  read_bin="$tmp/ss6.read.bin"
  payload_hex="$(printf '%s\n' "$payload_text" | hex_of)"

  # Main path: parent adopts fd 1 through selfStdout, child adopts fd 0 through selfStdin; only the OS pipe
  # connects them.
  : > "$err"
  {
    bounded "$SELF" --self-stdio SS6 2>>"$err" |
      bounded "$SELF" --self-stdio SS6-read 2>>"$err" >"$out"
  } || rc=$?
  check_subject_status "SS6" "$rc" "$out" "$err"

  rec="$(extract_record "$out" SS6 "SS6 reader")"
  DETECTOR_IS_CONTROL=no
  parse_reader_record "$rec" "SS6 reader record"
  main_read_bytes="$R_READ_BYTES"
  main_chunks="$R_CHUNKS"
  main_recv="$R_RECV_PRESENT"

  hex_to_file "$R_READ_HEX" "$read_bin"
  mapfile -t plines < <(grep -n '^record:selfstdio|case=SS6|role=parent|' "$read_bin" || true)
  if [ "${#plines[@]}" -ne 1 ]; then
    then_failed "SS6: the child's read bytes carried ${#plines[@]} parent record lines, expected exactly one" \
      "read bytes: [$(cat "$read_bin" 2>/dev/null || true)]"
  fi
  parent_rec="${plines[0]#*:}"
  check_record_shape "$parent_rec" SS6 "SS6 parent record" role sent sentBytes written
  bound_field p_role role "$parent_rec" "SS6 parent record"
  bound_field sent_hex sent "$parent_rec" "SS6 parent record"
  bound_field sent_bytes sentBytes "$parent_rec" "SS6 parent record"
  bound_field written written "$parent_rec" "SS6 parent record"

  if [ "$p_role" != parent ]; then
    then_failed "SS6 parent record: role=[$p_role], expected parent"
  fi
  require_hex "$sent_hex" "SS6 parent sent" "$parent_rec"
  require_decimal "$sent_bytes" "SS6 parent sentBytes" "$parent_rec"
  require_decimal "$written" "SS6 parent written" "$parent_rec"
  n=$((${#sent_hex} / 2))
  if [ "$sent_bytes" -ne "$n" ]; then
    then_failed "SS6 parent record: sentBytes=$sent_bytes does not equal the decoded sent length $n"
  fi
  if [ "$written" -ne "$sent_bytes" ]; then
    then_failed "SS6 parent record: written=$written does not equal sentBytes=$sent_bytes"
  fi
  if [ "$sent_hex" != "$payload_hex" ]; then
    then_failed "SS6 parent record: sent hex [$sent_hex] does not equal the fixed payload hex [$payload_hex]"
  fi
  if [ "${R_READ_HEX:0:${#sent_hex}}" != "$sent_hex" ]; then
    then_failed "SS6 Then: the child's read prefix does not equal the parent's sent bytes byte-for-byte" \
      "reader read: [$R_READ_HEX]" "parent sent: [$sent_hex]"
  fi
  tail_hex="$(printf '%s\n' "$parent_rec" | hex_of)"
  if [ "${R_READ_HEX:${#sent_hex}}" != "$tail_hex" ]; then
    then_failed "SS6 Then: the child's read bytes after the parent payload are not the parent record line" \
      "reader remainder: [${R_READ_HEX:${#sent_hex}}]" "expected parent record line hex: [$tail_hex]"
  fi
  n=$((sent_bytes + ${#parent_rec} + 1))
  if [ "$R_READ_BYTES" -ne "$n" ]; then
    then_failed "SS6 Then: readBytes=$R_READ_BYTES, expected sentBytes=$sent_bytes plus the parent record line (${#parent_rec}+1 bytes) = $n"
  fi

  # Affirmative control: the same reader mode and detector on a plain shell printf into real fd 0, with no
  # adoption on the source side; read must equal the payload byte-for-byte.
  printf '%s\n' "$payload_text" |
    bounded "$SELF" --self-stdio SS6-read >"$ctrl_out" 2>"$ctrl_err" || crc=$?
  if [ "$crc" -ne 0 ]; then
    setup_error "SS6 affirmative control (printf -> SS6-read) exited $crc: a false control proves nothing about the reader/detector" \
      "stdout: [$(cat "$ctrl_out" 2>/dev/null || true)]" "stderr: [$(cat "$ctrl_err" 2>/dev/null || true)]"
  fi
  ctrl_rec="$(extract_record "$ctrl_out" SS6 "SS6 affirmative control reader")"
  DETECTOR_IS_CONTROL=yes
  parse_reader_record "$ctrl_rec" "SS6 affirmative control record"
  if [ "$R_READ_HEX" != "$payload_hex" ]; then
    record_fail "SS6 affirmative control: reader read hex [$R_READ_HEX] does not equal the printf payload hex [$payload_hex]"
  fi
  if [ "$R_READ_BYTES" -ne 36 ]; then
    record_fail "SS6 affirmative control: readBytes=$R_READ_BYTES, expected 36"
  fi
  DETECTOR_IS_CONTROL=no

  note "SS6|ok|sentBytes=$sent_bytes|readBytes=$main_read_bytes|chunks=$main_chunks|recvPresent=$main_recv|control=printf-reader-equal|readPrefixEqualsSent=yes"
}

# --- SS7 — lazy adoption: the untouched process's fd 1 never becomes nonblocking, the adopted one does ----

octal_to_dec() {
  local s="$1" i c n=0
  [ -n "$s" ] || return 1
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
    0 | 1 | 2 | 3 | 4 | 5 | 6 | 7) n=$((n * 8 + c)) ;;
    *) return 1 ;;
    esac
  done
  printf '%s' "$n"
}

# derive_nonblock <outvar> <flags octal text> <what> <record> — derive present|absent from the O_NONBLOCK bit
# (0o4000 = 2048 decimal) in the raw /proc/self/fdinfo/1 flags field, independently of the record's own
# nonblockBefore/nonblockAfter text.
derive_nonblock() {
  local outvar="$1" raw="$2" what="$3" rec="$4" n
  n="$(octal_to_dec "$raw")" ||
    then_failed "$what: flags field [$raw] is not octal (record: [$rec])"
  if [ $((n & 2048)) -ne 0 ]; then
    printf -v "$outvar" '%s' present
  else
    printf -v "$outvar" '%s' absent
  fi
}

ss7() {
  local uout="$tmp/ss7.untouched.out" uerr="$tmp/ss7.untouched.err" urc=0
  local aout="$tmp/ss7.adopted.out" aerr="$tmp/ss7.adopted.err" arc=0
  local urec arec uvar avar detector flags_before flags_after nb_before nb_after touched
  local derived_before derived_after no_carrier loop_ctx first_ctx second_ctx same_ctx
  local fd_first fd_second same_fd

  # Untouched variant: the process never awaits the self-stdio surface.
  bounded "$SELF" --self-stdio SS7 untouched >"$uout" 2>"$uerr" || urc=$?
  check_subject_status "SS7 untouched" "$urc" "$uout" "$uerr"
  urec="$(extract_record "$uout" SS7 "SS7 untouched")"
  uvar="$(field variant "$urec")" ||
    setup_error "SS7 untouched: record has no single variant field (record: [$urec])"
  if [ "$uvar" != untouched ]; then
    then_failed "SS7 untouched: variant=[$uvar], expected untouched (record: [$urec])"
  fi
  check_record_shape "$urec" SS7 "SS7 untouched record" variant detector \
    flagsBefore flagsAfter nonblockBefore nonblockAfter touched
  bound_field uvar variant "$urec" "SS7 untouched record"
  bound_field detector detector "$urec" "SS7 untouched record"
  bound_field flags_before flagsBefore "$urec" "SS7 untouched record"
  bound_field flags_after flagsAfter "$urec" "SS7 untouched record"
  bound_field nb_before nonblockBefore "$urec" "SS7 untouched record"
  bound_field nb_after nonblockAfter "$urec" "SS7 untouched record"
  bound_field touched touched "$urec" "SS7 untouched record"

  if [ "$detector" != proc-self-fdinfo-1-flags ]; then
    then_failed "SS7 untouched: detector=[$detector], expected proc-self-fdinfo-1-flags"
  fi
  if [ "$nb_before" != absent ] || [ "$nb_after" != absent ]; then
    then_failed "SS7 untouched: nonblockBefore=[$nb_before] nonblockAfter=[$nb_after], expected absent then absent" \
      "record: [$urec]"
  fi
  if [ "$touched" != no ]; then
    then_failed "SS7 untouched: touched=[$touched], expected no (record: [$urec])"
  fi
  derive_nonblock derived_before "$flags_before" "SS7 untouched flagsBefore" "$urec"
  derive_nonblock derived_after "$flags_after" "SS7 untouched flagsAfter" "$urec"
  if [ "$derived_before" != absent ] || [ "$derived_after" != absent ]; then
    then_failed "SS7 untouched: the raw fd 1 flags show O_NONBLOCK before=[$derived_before] after=[$derived_after], expected absent" \
      "flagsBefore=$flags_before flagsAfter=$flags_after"
  fi

  # Adopted variant: the presence control for the same detector in the same invocation.
  bounded "$SELF" --self-stdio SS7 adopted >"$aout" 2>"$aerr" || arc=$?
  check_subject_status "SS7 adopted" "$arc" "$aout" "$aerr"
  arec="$(extract_record "$aout" SS7 "SS7 adopted")"
  avar="$(field variant "$arec")" ||
    setup_error "SS7 adopted: record has no single variant field (record: [$arec])"
  if [ "$avar" != adopted ]; then
    then_failed "SS7 adopted: variant=[$avar], expected adopted (record: [$arec])"
  fi
  check_record_shape "$arec" SS7 "SS7 adopted record" variant detector \
    flagsBefore flagsAfter nonblockBefore nonblockAfter noCarrierVoice loopContext \
    firstContext secondContext sameContext fdCountFirst fdCountSecond sameFdCount
  bound_field avar variant "$arec" "SS7 adopted record"
  bound_field detector detector "$arec" "SS7 adopted record"
  bound_field flags_before flagsBefore "$arec" "SS7 adopted record"
  bound_field flags_after flagsAfter "$arec" "SS7 adopted record"
  bound_field nb_before nonblockBefore "$arec" "SS7 adopted record"
  bound_field nb_after nonblockAfter "$arec" "SS7 adopted record"
  bound_field no_carrier noCarrierVoice "$arec" "SS7 adopted record"
  bound_field loop_ctx loopContext "$arec" "SS7 adopted record"
  bound_field first_ctx firstContext "$arec" "SS7 adopted record"
  bound_field second_ctx secondContext "$arec" "SS7 adopted record"
  bound_field same_ctx sameContext "$arec" "SS7 adopted record"
  bound_field fd_first fdCountFirst "$arec" "SS7 adopted record"
  bound_field fd_second fdCountSecond "$arec" "SS7 adopted record"
  bound_field same_fd sameFdCount "$arec" "SS7 adopted record"

  if [ "$detector" != proc-self-fdinfo-1-flags ]; then
    then_failed "SS7 adopted: detector=[$detector], expected proc-self-fdinfo-1-flags"
  fi
  if [ "$nb_before" != absent ] || [ "$nb_after" != present ]; then
    then_failed "SS7 adopted: nonblockBefore=[$nb_before] nonblockAfter=[$nb_after], expected absent then present" \
      "record: [$arec]"
  fi
  derive_nonblock derived_before "$flags_before" "SS7 adopted flagsBefore" "$arec"
  derive_nonblock derived_after "$flags_after" "SS7 adopted flagsAfter" "$arec"
  if [ "$derived_before" != absent ] || [ "$derived_after" != present ]; then
    then_failed "SS7 adopted: the raw fd 1 flags show O_NONBLOCK before=[$derived_before] after=[$derived_after], expected absent then present" \
      "flagsBefore=$flags_before flagsAfter=$flags_after"
  fi
  if [ "$no_carrier" != yes ]; then
    then_failed "SS7 adopted: noCarrierVoice=[$no_carrier], expected yes"
  fi
  case "$loop_ctx" in '' | *[!0-9]*) then_failed "SS7 adopted: loopContext=[$loop_ctx] is not decimal" ;; esac
  case "$first_ctx" in '' | *[!0-9]*) then_failed "SS7 adopted: firstContext=[$first_ctx] is not a decimal native context" ;; esac
  case "$second_ctx" in '' | *[!0-9]*) then_failed "SS7 adopted: secondContext=[$second_ctx] is not a decimal native context" ;; esac
  if [ "$first_ctx" != "$second_ctx" ]; then
    then_failed "SS7 adopted: firstContext=[$first_ctx] and secondContext=[$second_ctx] differ; the singleton was not re-used"
  fi
  if [ "$same_ctx" != yes ]; then
    then_failed "SS7 adopted: sameContext=[$same_ctx], expected yes"
  fi
  require_decimal "$fd_first" "SS7 adopted fdCountFirst" "$arec"
  require_decimal "$fd_second" "SS7 adopted fdCountSecond" "$arec"
  if [ "$fd_first" -ne "$fd_second" ]; then
    then_failed "SS7 adopted: fd count changed across the second await: [$fd_first] -> [$fd_second]"
  fi
  if [ "$same_fd" != yes ]; then
    then_failed "SS7 adopted: sameFdCount=[$same_fd], expected yes"
  fi

  note "SS7|ok|untouched=nonblock-absent-touched-no|adopted=nonblock-absent-to-present|noCarrierVoice=$no_carrier|sameContext=$same_ctx|fdCount=$fd_first->$fd_second"
}

# --- SS8 — shutdown drain ----------------------------------------------------------------------

ss8() {
  local out="$tmp/ss8.out" err="$tmp/ss8.err" tokfile="$tmp/ss8.tokens" rec
  local rc=0 sends bytes_written completed expected_bytes_field shutdown stopped
  local expected_total=0 seq token msg

  assert_split_control D8

  bounded "$SELF" --self-stdio SS8 >"$out" 2>"$err" || rc=$?
  check_subject_status "SS8" "$rc" "$out" "$err"

  rec="$(extract_record "$out" SS8 "SS8")"
  check_record_shape "$rec" SS8 "SS8 record" sends bytesWritten completed expectedBytes shutdown stopped
  bound_field sends sends "$rec" "SS8 record"
  bound_field bytes_written bytesWritten "$rec" "SS8 record"
  bound_field completed completed "$rec" "SS8 record"
  bound_field expected_bytes_field expectedBytes "$rec" "SS8 record"
  bound_field shutdown shutdown "$rec" "SS8 record"
  bound_field stopped stopped "$rec" "SS8 record"

  grep -v -x -F "$rec" "$out" > "$tokfile" || true
  scan_token_file "$tokfile" D8 "SS8 capture"
  if [ "${#VIOLATIONS[@]}" -ne 0 ]; then
    for msg in "${VIOLATIONS[@]}"; do printf '  %s\n' "$msg" >&2; done
    then_failed "SS8: the captured fd 1 stream reported ${#VIOLATIONS[@]} split/grammar violation(s)"
  fi
  if [ "$SCANNED_TOKENS" -ne 8 ]; then
    then_failed "SS8: the captured fd 1 stream held $SCANNED_TOKENS whole tokens, expected 8" \
      "stream: [$(cat "$tokfile")]"
  fi

  for ((seq = 0; seq < 8; seq++)); do
    token="D8:${seq}:$(pad16 "d${seq}"):END"
    expected_total=$((expected_total + ${#token} + 1))
  done

  if [ "$sends" != 8 ]; then then_failed "SS8 record: sends=[$sends], expected 8"; fi
  if [ "$completed" != 8 ]; then then_failed "SS8 record: completed=[$completed], expected 8"; fi
  if [ "$expected_bytes_field" != "$expected_total" ]; then
    then_failed "SS8 record: expectedBytes=[$expected_bytes_field], expected the summed grammar token bytes $expected_total"
  fi
  if [ "$bytes_written" != "$expected_total" ]; then
    then_failed "SS8 record: bytesWritten=[$bytes_written], expected the summed grammar token bytes $expected_total"
  fi
  if [ "$shutdown" != ok ]; then then_failed "SS8 record: shutdown=[$shutdown], expected ok"; fi
  if [ "$stopped" != yes ]; then then_failed "SS8 record: stopped=[$stopped], expected yes"; fi

  note "SS8|ok|tokens=$SCANNED_TOKENS|splitViolations=0|sends=$sends|bytesWritten=$bytes_written|completed=$completed|shutdown=$shutdown"
}

case "$scenario" in
SS5) ss5 ;;
SS6) ss6 ;;
SS7) ss7 ;;
SS8) ss8 ;;
esac

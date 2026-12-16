#!/usr/bin/env bash
# Trace-pairing harness contract checks: see tests/trace-harness-contract.md.
#
# Build the harness and the two demonstration drivers once in a clean checkout:
#   nix develop -c lake build tracePair bufReaderTest selfStdioLineTest
#
# Then run one scenario from the repository root:
#   nix develop -c bash tests/trace-harness-contract.sh TH1
#   nix develop -c bash tests/trace-harness-contract.sh TH2
#   nix develop -c bash tests/trace-harness-contract.sh TH3
#   nix develop -c bash tests/trace-harness-contract.sh TH4
#   nix develop -c bash tests/trace-harness-contract.sh TH5
#   nix develop -c bash tests/trace-harness-contract.sh TH6
#   nix develop -c bash tests/trace-harness-contract.sh TH7
#   nix develop -c bash tests/trace-harness-contract.sh TH8
#   nix develop -c bash tests/trace-harness-contract.sh TH9
#   nix develop -c bash tests/trace-harness-contract.sh TH10
#   nix develop -c bash tests/trace-harness-contract.sh TH11
#   nix develop -c bash tests/trace-harness-contract.sh TH12
#   nix develop -c bash tests/trace-harness-contract.sh TH13
#
# The fixture drives the public `tracePair` executable only. TH1-TH4 stage a bash fake driver in a temporary
# directory (argument `good|bytes|count|loss`), record it, and pair it; TH5-TH6 pair two committed records of
# existing drivers through their built binaries; TH7-TH13 pair the seven shape records through the built
# `tracePair` shape subcommand. No network service, model or live clock is reached; the only inputs are local
# temporary files and the drivers themselves.
#
# Exit statuses classify a run exactly:
#   0   the scenario's Then holds
#   1   the scenario's own Then failed (a named record/report field or captured-byte relation did not hold, a
#       clean-pair control arm diverged, or a corrupt arm failed to diverge)
#   2   setup only (missing executable or committed record, invocation failure, watchdog expiry, malformed
#       committed record header or column, or a fixture staging failure)
#   124 the subject outlived the bounded invocation (subject watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'trace-harness-contract: SETUP ERROR: cannot resolve the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'trace-harness-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly BASE_REV="6a7559941ef82575429410f585c5abc7a54d3b5f"
readonly SHAPE_BASE_REV="335275db0d2047f8f732cf7fc52d538a5bfe8083"
readonly SHAPE_RECORD_PREFIX="tests/trace-harness/records/shape-"
readonly EXE=".lake/build/bin/tracePair"
readonly BUFREADER_EXE=".lake/build/bin/bufReaderTest"
readonly SELFSTDIO_EXE=".lake/build/bin/selfStdioLineTest"
readonly RECORD_BUFREADER="tests/trace-harness/records/bufreader-until-straddle.trace"
readonly RECORD_SELFSTDIO="tests/trace-harness/records/selfstdio-sl1.trace"
readonly TRACE_STDOUT_MARKER="trace-stdout"
readonly scenario="${1:-}"

setup_error() {
  printf 'trace-harness-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'trace-harness-contract: %s THEN FAILED: %s\n' "$scenario" "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }

watchdog_expired() {
  printf 'trace-harness-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() {
  printf 'trace-harness-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

case "$scenario" in
TH1 | TH2 | TH3 | TH4 | TH5 | TH6 | TH7 | TH8 | TH9 | TH10 | TH11 | TH12 | TH13) ;;
*)
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/trace-harness-contract.sh <TH1|TH2|TH3|TH4|TH5|TH6|TH7|TH8|TH9|TH10|TH11|TH12|TH13>"
  ;;
esac

[ -x "$EXE" ] || setup_error "missing executable: $EXE" \
  "build it first: nix develop -c lake build tracePair"
SELF="$(realpath "$EXE")" || setup_error "the executable path did not resolve: $EXE"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- bounded invocation and subject-status classification ------------------------------------------

SUBJECT_RC=0
run_bounded() {
  local out="$1" err="$2"
  shift 2
  bounded "$@" >"$out" 2>"$err"
  SUBJECT_RC=$?
  return 0
}

text_of() { cat "$1" 2>/dev/null || true; }

classify_watchdog() {
  local id="$1" rc="$2" out="$3" err="$4"
  case "$rc" in
  124)
    watchdog_expired "$id" "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  137)
    sigkill_terminated "$id" "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  125 | 126 | 127)
    setup_error "$id: GNU timeout could not run the subject (exit $rc)" \
      "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  esac
}

expect_record_zero() {
  local id="$1" rc="$2" out="$3" err="$4"
  classify_watchdog "$id" "$rc" "$out" "$err"
  case "$rc" in
  0)
    if [ -s "$out" ]; then
      then_failed "$id: tracePair record exited 0 but was not quiet on stdout" \
        "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    fi
    return 0
    ;;
  2)
    setup_error "$id: tracePair record reported a setup failure (exit 2)" \
      "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  *)
    then_failed "$id: tracePair record exited $rc, expected 0" \
      "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  esac
}

expect_pair_zero() {
  local id="$1" rc="$2" out="$3" err="$4"
  classify_watchdog "$id" "$rc" "$out" "$err"
  case "$rc" in
  0) return 0 ;;
  2)
    setup_error "$id: tracePair pair reported a setup failure (exit 2)" \
      "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  *)
    then_failed "$id: tracePair pair exited $rc, expected 0 (no divergence)" \
      "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  esac
}

expect_pair_diverge() {
  local id="$1" rc="$2" out="$3" err="$4"
  classify_watchdog "$id" "$rc" "$out" "$err"
  case "$rc" in
  1) return 0 ;;
  2)
    setup_error "$id: tracePair pair reported a setup failure (exit 2)" \
      "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  0)
    then_failed "$id: tracePair pair exited 0, expected divergence (exit 1)" \
      "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  *)
    then_failed "$id: tracePair pair exited $rc, expected divergence (exit 1)" \
      "stdout: [$(text_of "$out")]" "stderr: [$(text_of "$err")]"
    ;;
  esac
}

# --- field and record parsers ----------------------------------------------------------------------

is_decimal() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

# parse_ordered <line> <prefix> <key>... — strip <prefix> then bind each key's value in the named order to
# `P_<key-with-hyphens-as-underscores>`. The value of a key extends to the next `|<next-key>=` marker, so a
# rendered value containing `|` (a divergent transcript line) stays inside its named field. A wrong prefix, a
# missing or reordered key, or an empty value fails.
parse_ordered() {
  local line="$1" prefix="$2"
  shift 2
  case "$line" in
  "$prefix"*) ;;
  *) return 1 ;;
  esac
  local rest="${line#"$prefix"}"
  local -a keys=("$@")
  local n=${#keys[@]} i k next pattern v after varname
  for ((i = 0; i < n; i++)); do
    k="${keys[$i]}"
    case "$rest" in
    "$k="*) ;;
    *) return 1 ;;
    esac
    rest="${rest#"$k="}"
    if ((i + 1 < n)); then
      next="${keys[$((i + 1))]}"
      pattern="|$next="
      case "$rest" in
      *"$pattern"*)
        v="${rest%%"$pattern"*}"
        after="${rest#*"$pattern"}"
        ;;
      *) return 1 ;;
      esac
      rest="${next}=${after}"
    else
      v="$rest"
    fi
    [ -n "$v" ] || return 1
    varname="P_${k//-/_}"
    printf -v "$varname" '%s' "$v"
  done
  return 0
}

# --- escaped report fields (trace-pair / trace-diverge lines) ------------------------------------

# unescape_value <escaped> — unescape a report field value: `\\` -> `\`, `\|` -> `|`, `\n` -> newline,
# `\r` -> carriage return, `\xNN` -> the byte NN. Sets UNESC. An unknown or truncated escape fails.
UNESC=""
unescape_value() {
  local s="$1" out="" i=0 ch next hex byte
  local len=${#s}
  while ((i < len)); do
    ch="${s:i:1}"
    if [ "$ch" != '\' ]; then
      out+="$ch"
      i=$((i + 1))
      continue
    fi
    if ((i + 1 >= len)); then return 1; fi
    next="${s:i+1:1}"
    case "$next" in
    '\')
      out+='\'
      i=$((i + 2))
      ;;
    '|')
      out+='|'
      i=$((i + 2))
      ;;
    'n')
      out+=$'\n'
      i=$((i + 2))
      ;;
    'r')
      out+=$'\r'
      i=$((i + 2))
      ;;
    'x')
      if ((i + 3 >= len)); then return 1; fi
      hex="${s:i+2:2}"
      case "$hex" in
      [0-9a-fA-F][0-9a-fA-F]) ;;
      *) return 1 ;;
      esac
      printf -v byte "\\x$hex"
      out+="$byte"
      i=$((i + 4))
      ;;
    *) return 1 ;;
    esac
  done
  UNESC="$out"
  return 0
}

# parse_message <line> <protocol-token> — parse a trace-pair/trace-diverge line by the pinned reading rule:
# split on `|` NOT preceded by a backslash, take each field's `key=value`, then unescape the value. Binds the
# unescaped fields into the associative array MSG; requires the leading token to equal <protocol-token> and
# rejects duplicate keys, tokens without `=`, or malformed escapes.
declare -A MSG=()
parse_message() {
  local line="$1" proto="$2"
  MSG=()
  local -a raw=()
  local tok="" i=0 len=${#line} ch entry key esc
  while ((i < len)); do
    ch="${line:i:1}"
    if [ "$ch" = '\' ]; then
      if ((i + 1 >= len)); then return 1; fi
      tok+="${line:i:2}"
      i=$((i + 2))
    elif [ "$ch" = '|' ]; then
      raw+=("$tok")
      tok=""
      i=$((i + 1))
    else
      tok+="$ch"
      i=$((i + 1))
    fi
  done
  raw+=("$tok")
  [ "${#raw[@]}" -ge 1 ] || return 1
  [ "${raw[0]}" = "$proto" ] || return 1
  for entry in "${raw[@]:1}"; do
    case "$entry" in
    *=*) ;;
    *) return 1 ;;
    esac
    key="${entry%%=*}"
    esc="${entry#*=}"
    case "$key" in
    '' | *[!A-Za-z0-9_-]*) return 1 ;;
    esac
    if [ -n "${MSG[$key]+set}" ]; then return 1; fi
    unescape_value "$esc" || return 1
    MSG["$key"]="$UNESC"
  done
  return 0
}

# require_msg_keys <what> <key>... — the parsed report line carries exactly these named fields.
require_msg_keys() {
  local what="$1"
  shift
  local -a keys=("$@")
  [ "${#MSG[@]}" -eq "${#keys[@]}" ] || return 1
  local k
  for k in "${keys[@]}"; do
    [ -n "${MSG[$k]+set}" ] || return 1
  done
  return 0
}

# select_unique_line <file> <prefix> — set SELECTED to the one nonempty line beginning with <prefix>.
SELECTED=""
select_unique_line() {
  local file="$1" prefix="$2" line found="" n=0
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
    "$prefix"*)
      n=$((n + 1))
      found="$line"
      ;;
    esac
  done < "$file"
  [ "$n" -eq 1 ] || return 1
  SELECTED="$found"
}

# --- record artifact parsing -----------------------------------------------------------------------

# parse_artifact_header <artifact> — bind the trace-record header to ART_SCENARIO, ART_BASE, ART_EXIT,
# ART_BYTES_OUT and ART_BYTES_ERR. A malformed or absent header fails.
parse_artifact_header() {
  local artifact="$1" header
  header="$(head -n1 "$artifact" 2>/dev/null || true)"
  [ -n "$header" ] || return 1
  parse_ordered "$header" "trace-record|" scenario base exit bytes-out bytes-err || return 1
  ART_SCENARIO="$P_scenario"
  ART_BASE="$P_base"
  ART_EXIT="$P_exit"
  ART_BYTES_OUT="$P_bytes_out"
  ART_BYTES_ERR="$P_bytes_err"
  return 0
}

# trace_stdout_offset <artifact> — byte offset of the `trace-stdout` section marker line in the metadata.
trace_stdout_offset() {
  local artifact="$1"
  awk 'BEGIN { off = 0 } { if ($0 == "trace-stdout") { print off; exit } off += length($0) + 1 }' "$artifact"
}

# artifact_stdout <artifact> <bytes-out> <outfile> — extract the raw stdout section (exactly <bytes-out> bytes
# following the `trace-stdout` marker line) to <outfile>.
artifact_stdout() {
  local artifact="$1" bytes_out="$2" outfile="$3" offset start
  offset="$(trace_stdout_offset "$artifact")" || return 1
  [ -n "$offset" ] || return 1
  is_decimal "$offset" || return 1
  is_decimal "$bytes_out" || return 1
  start=$((offset + ${#TRACE_STDOUT_MARKER} + 1))
  dd if="$artifact" of="$outfile" bs=1 skip="$start" count="$bytes_out" 2>/dev/null || return 1
  [ "$(wc -c < "$outfile")" -eq "$bytes_out" ] || return 1
  return 0
}

# artifact_column_lines <artifact> — print the trace-column metadata lines (before the trace-stdout marker).
artifact_column_lines() {
  local artifact="$1"
  awk '/^trace-stdout$/ { exit } index($0, "trace-column|") == 1 { print }' "$artifact"
}

# extract_column_value <stdout-file> <where> — extract the decimal value of <field> from the first stdout line
# beginning with <prefix>, where <where> is `<prefix>:<field>` split at the last colon. Sets COL_VALUE or
# EXTRACT_ERROR.
COL_VALUE=""
EXTRACT_ERROR=""
extract_column_value() {
  local file="$1" where="$2" prefix field rest token line found_line="" value="" found=0
  case "$where" in
  *:*) ;;
  *)
    EXTRACT_ERROR="column declaration [$where] has no ':' separator"
    return 1
    ;;
  esac
  prefix="${where%:*}"
  field="${where##*:}"
  if [ -z "$prefix" ] || [ -z "$field" ]; then
    EXTRACT_ERROR="column declaration [$where] has an empty prefix or field"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    "$prefix"*)
      found_line="$line"
      break
      ;;
    esac
  done < "$file"
  if [ -z "$found_line" ]; then
    EXTRACT_ERROR="no stdout line begins with prefix [$prefix]"
    return 1
  fi
  rest="$found_line"
  while :; do
    token="${rest%%|*}"
    case "$token" in
    "$field="*)
      value="${token#"$field="}"
      found=1
      break
      ;;
    esac
    if [ "$rest" = "$token" ]; then break; fi
    rest="${rest#*|}"
  done
  if [ "$found" -ne 1 ]; then
    EXTRACT_ERROR="line [$found_line] has no [$field=] token"
    return 1
  fi
  if ! is_decimal "$value"; then
    EXTRACT_ERROR="field [$field] on line [$found_line] is not a decimal integer: [$value]"
    return 1
  fi
  COL_VALUE="$value"
  return 0
}

# --- scripted fake driver --------------------------------------------------------------------------

# write_fake <path> — one bash fake whose <leg> argument selects good|bytes|count|loss. Its fixed baseline is
# the three lines fake|start, fake|stats|count=7, fake|end; stdin lines are echoed as fake|stdin-echo|<line>;
# each corrupt leg injects exactly one defect (bytes: start->stat; count: count=7->8; loss: drops fake|end),
# and no leg name appears in the transcript.
write_fake() {
  local path="$1"
  cat >"$path" <<'FAKE'
#!/usr/bin/env bash
set -u
leg="${1:-good}"
state=start
if [ "$leg" = bytes ]; then state=stat; fi
printf 'fake|%s\n' "$state"
while IFS= read -r line || [ -n "$line" ]; do
  printf 'fake|stdin-echo|%s\n' "$line"
done
if [ "$leg" = count ]; then
  printf 'fake|stats|count=8\n'
else
  printf 'fake|stats|count=7\n'
fi
if [ "$leg" != loss ]; then
  printf 'fake|end\n'
fi
FAKE
  chmod +x "$path" || setup_error "cannot make the fixture fake executable: $path"
}

# --- pair verdict binding --------------------------------------------------------------------------

# check_pair_verdict <file> <scenario> <expected verdict> <what> — the pair output carries exactly one
# trace-pair verdict line, parsed by the same field-binding parser as divergence lines, binding verdict,
# scenario and base. The verdict is read from its named field, never inferred from the exit status.
check_pair_verdict() {
  local file="$1" id="$2" want="$3" what="$4" line
  select_unique_line "$file" "trace-pair|" ||
    then_failed "$what: expected exactly one trace-pair| verdict line" "stdout: [$(text_of "$file")]"
  line="$SELECTED"
  parse_message "$line" trace-pair ||
    then_failed "$what: malformed trace-pair verdict line: [$line]"
  require_msg_keys "$what verdict line" verdict scenario base ||
    then_failed "$what: verdict line must carry exactly verdict, scenario and base: [$line]"
  [ "${MSG[verdict]}" = "$want" ] ||
    then_failed "$what: verdict=[${MSG[verdict]}], expected $want (line: [$line])"
  [ "${MSG[scenario]}" = "$id" ] ||
    then_failed "$what: verdict scenario=[${MSG[scenario]}], expected $id (line: [$line])"
  [ "${MSG[base]}" = "$BASE_REV" ] ||
    then_failed "$what: verdict base=[${MSG[base]}], expected $BASE_REV (line: [$line])"
}

# check_pair_verdict_base <file> <scenario> <expected verdict> <expected base> <what> — the additive
# shape-summary helper: the same single-verdict-line parse as check_pair_verdict, with a caller-named base.
check_pair_verdict_base() {
  local file="$1" id="$2" want="$3" expected_base="$4" what="$5" line
  select_unique_line "$file" "trace-pair|" ||
    then_failed "$what: expected exactly one trace-pair| verdict line" "stdout: [$(text_of "$file")]"
  line="$SELECTED"
  parse_message "$line" trace-pair ||
    then_failed "$what: malformed trace-pair verdict line: [$line]"
  require_msg_keys "$what verdict line" verdict scenario base ||
    then_failed "$what: verdict line must carry exactly verdict, scenario and base: [$line]"
  [ "${MSG[verdict]}" = "$want" ] ||
    then_failed "$what: verdict=[${MSG[verdict]}], expected $want (line: [$line])"
  [ "${MSG[scenario]}" = "$id" ] ||
    then_failed "$what: verdict scenario=[${MSG[scenario]}], expected $id (line: [$line])"
  [ "${MSG[base]}" = "$expected_base" ] ||
    then_failed "$what: verdict base=[${MSG[base]}], expected $expected_base (line: [$line])"
}

# write_shape_expected_stdout <shape> <outfile> — stage the pinned expected transcript for one shape.
write_shape_expected_stdout() {
  local shape="$1" outfile="$2"
  case "$shape" in
  linear)
    printf '%s\n' \
      'shape-step|name=linear|step=step1|value=1' \
      'shape-step|name=linear|step=step2|value=2' \
      'shape-step|name=linear|step=step3|value=3' \
      'shape-summary|name=linear|arms=3' >"$outfile" ||
      setup_error "cannot stage the expected transcript for shape [$shape]"
    ;;
  result)
    printf '%s\n' \
      'shape-step|name=result|step=seed|value=20' \
      'shape-step|name=result|step=result|value=42' \
      'shape-summary|name=result|arms=2' >"$outfile" ||
      setup_error "cannot stage the expected transcript for shape [$shape]"
    ;;
  trycatch)
    printf '%s\n' \
      'shape-step|name=trycatch|step=body|value=attempt' \
      'shape-step|name=trycatch|step=catch|value=trycatch-boom' \
      'shape-summary|name=trycatch|arms=2' >"$outfile" ||
      setup_error "cannot stage the expected transcript for shape [$shape]"
    ;;
  machinecall)
    printf '%s\n' \
      'shape-step|name=machinecall|step=parent-before|value=1' \
      'shape-step|name=machinecall|step=child-step|value=5' \
      'shape-step|name=machinecall|step=parent-after|value=5' \
      'shape-summary|name=machinecall|arms=3' >"$outfile" ||
      setup_error "cannot stage the expected transcript for shape [$shape]"
    ;;
  spawnawait)
    printf '%s\n' \
      'shape-step|name=spawnawait|step=parent-pre|value=1' \
      'shape-step|name=spawnawait|step=child-step|value=5' \
      'shape-step|name=spawnawait|step=parent-post|value=5' \
      'shape-summary|name=spawnawait|arms=3' >"$outfile" ||
      setup_error "cannot stage the expected transcript for shape [$shape]"
    ;;
  finalizer)
    printf '%s\n' \
      'shape-step|name=finalizer|step=body-ok|value=ok' \
      'shape-step|name=finalizer|step=fin-ok|value=ok' \
      'shape-step|name=finalizer|step=result|value=ok' \
      'shape-step|name=finalizer|step=body-raise|value=raise' \
      'shape-step|name=finalizer|step=fin-raise|value=ok' \
      'shape-step|name=finalizer|step=error|value=finalizer-raise-boom' \
      'shape-summary|name=finalizer|arms=4' >"$outfile" ||
      setup_error "cannot stage the expected transcript for shape [$shape]"
    ;;
  timer)
    printf '%s\n' \
      'shape-step|name=timer|step=pre|value=start' \
      'shape-step|name=timer|step=post|value=done' \
      'shape-summary|name=timer|arms=2' >"$outfile" ||
      setup_error "cannot stage the expected transcript for shape [$shape]"
    ;;
  *)
    setup_error "unknown shape [$shape] for expected transcript staging"
    ;;
  esac
}

# --- TH1 — record->pair wiring over a scripted fake with canned stdin ------------------------------

th1() {
  local dir="$tmp/th1" fake="$tmp/th1/fake.sh" stdin_file="$tmp/th1/stdin.txt"
  local rec="$tmp/th1/rec.trace" out="$tmp/th1/record.out" err="$tmp/th1/record.err"
  local pair_out="$tmp/th1/pair.out" pair_err="$tmp/th1/pair.err"
  local headers line
  local -a cols=()
  mkdir -p "$dir" || setup_error "TH1: cannot create the scenario directory"
  write_fake "$fake"
  printf 'hello-trace\n' >"$stdin_file" || setup_error "TH1: cannot stage the canned stdin file"

  run_bounded "$out" "$err" "$SELF" record --scenario TH1 --base "$BASE_REV" --out "$rec" \
    --column 'count=fake|stats|:count' --stdin-file "$stdin_file" -- "$fake" good
  expect_record_zero TH1 "$SUBJECT_RC" "$out" "$err"

  [ -s "$rec" ] ||
    then_failed "TH1: record exited 0 but did not write a nonempty artifact at [$rec]"
  parse_artifact_header "$rec" ||
    then_failed "TH1: malformed record artifact header: [$(head -n1 "$rec" 2>/dev/null || true)]"
  [ "$ART_SCENARIO" = TH1 ] ||
    then_failed "TH1: record header scenario=[$ART_SCENARIO], expected TH1"
  [ "$ART_BASE" = "$BASE_REV" ] ||
    then_failed "TH1: record header base=[$ART_BASE], expected $BASE_REV"
  [ "$ART_EXIT" = 0 ] ||
    then_failed "TH1: record header exit=[$ART_EXIT], expected 0"
  is_decimal "$ART_BYTES_OUT" ||
    then_failed "TH1: record header bytes-out=[$ART_BYTES_OUT] is not decimal"
  artifact_stdout "$rec" "$ART_BYTES_OUT" "$tmp/th1/record.stdout" ||
    then_failed "TH1: record artifact stdout section does not match header bytes-out=$ART_BYTES_OUT"

  mapfile -t cols < <(artifact_column_lines "$rec")
  [ "${#cols[@]}" -eq 1 ] ||
    then_failed "TH1: expected exactly one trace-column line, found ${#cols[@]}"
  line="${cols[0]}"
  parse_ordered "$line" "trace-column|" label where value ||
    then_failed "TH1: malformed trace-column line: [$line]"
  [ "$P_label" = count ] ||
    then_failed "TH1: trace-column label=[$P_label], expected count (line: [$line])"
  [ "$P_value" = 7 ] ||
    then_failed "TH1: trace-column value=[$P_value], expected 7 from the fake's count=7 (line: [$line])"

  printf 'fake|start\nfake|stdin-echo|hello-trace\nfake|stats|count=7\nfake|end\n' >"$tmp/th1/expected.stdout" ||
    setup_error "TH1: cannot stage the expected transcript"
  cmp -s "$tmp/th1/expected.stdout" "$tmp/th1/record.stdout" ||
    then_failed "TH1: recorded transcript is not the fake's baseline with the canned stdin echo" \
      "expected: [fake|start / fake|stdin-echo|hello-trace / fake|stats|count=7 / fake|end]" \
      "observed: [$(text_of "$tmp/th1/record.stdout")]"

  run_bounded "$pair_out" "$pair_err" "$SELF" pair --record "$rec" --stdin-file "$stdin_file" -- "$fake" good
  expect_pair_zero TH1 "$SUBJECT_RC" "$pair_out" "$pair_err"
  check_pair_verdict "$pair_out" TH1 match "TH1 pair"
}

# --- TH2 — corruption class K1: byte divergence ----------------------------------------------------

th2() {
  local dir="$tmp/th2" fake="$tmp/th2/fake.sh" rec="$tmp/th2/rec.trace"
  local rec_out="$tmp/th2/record.out" rec_err="$tmp/th2/record.err"
  local ctrl_out="$tmp/th2/control.out" ctrl_err="$tmp/th2/control.err"
  local bad_out="$tmp/th2/diverged.out" bad_err="$tmp/th2/diverged.err"
  local line
  mkdir -p "$dir" || setup_error "TH2: cannot create the scenario directory"
  write_fake "$fake"

  run_bounded "$rec_out" "$rec_err" "$SELF" record --scenario TH2 --base "$BASE_REV" --out "$rec" -- "$fake" good
  expect_record_zero TH2 "$SUBJECT_RC" "$rec_out" "$rec_err"

  # Clean-pair control arm: the same detector, same fake and same record, must report no divergence.
  run_bounded "$ctrl_out" "$ctrl_err" "$SELF" pair --record "$rec" -- "$fake" good
  expect_pair_zero "TH2 clean-pair control arm" "$SUBJECT_RC" "$ctrl_out" "$ctrl_err"
  check_pair_verdict "$ctrl_out" TH2 match "TH2 clean-pair control arm"

  # Corrupt arm: leg `bytes` changes line 1 from fake|start to fake|stat.
  run_bounded "$bad_out" "$bad_err" "$SELF" pair --record "$rec" -- "$fake" bytes
  expect_pair_diverge "TH2 corrupt arm" "$SUBJECT_RC" "$bad_out" "$bad_err"
  check_pair_verdict "$bad_out" TH2 diverge "TH2 corrupt arm"

  # The same escaped-field parser binds this known expected value, the parser's affirmative control: the wire
  # field renders fake|start with its pipe escaped and the parser must recover fake|start.
  select_unique_line "$bad_out" "trace-diverge|kind=line-bytes|" ||
    then_failed "TH2: expected exactly one kind=line-bytes divergence line" "stdout: [$(text_of "$bad_out")]"
  line="$SELECTED"
  parse_message "$line" trace-diverge ||
    then_failed "TH2: malformed kind=line-bytes line: [$line]"
  require_msg_keys "TH2 kind=line-bytes line" kind index expected replayed ||
    then_failed "TH2: kind=line-bytes line must carry exactly kind, index, expected and replayed: [$line]"
  [ "${MSG[kind]}" = line-bytes ] ||
    then_failed "TH2: divergence kind=[${MSG[kind]}], expected line-bytes (line: [$line])"
  [ "${MSG[index]}" = 1 ] ||
    then_failed "TH2: divergence index=[${MSG[index]}], expected 1 (the first divergent line) (line: [$line])"
  [ "${MSG[expected]}" = 'fake|start' ] ||
    then_failed "TH2: divergence expected=[${MSG[expected]}], expected fake|start (line: [$line])"
  [ "${MSG[replayed]}" = 'fake|stat' ] ||
    then_failed "TH2: divergence replayed=[${MSG[replayed]}], expected fake|stat (line: [$line])"
}

# --- TH3 — corruption class K2: arm-count divergence -----------------------------------------------

th3() {
  local dir="$tmp/th3" fake="$tmp/th3/fake.sh" rec="$tmp/th3/rec.trace"
  local rec_out="$tmp/th3/record.out" rec_err="$tmp/th3/record.err"
  local ctrl_out="$tmp/th3/control.out" ctrl_err="$tmp/th3/control.err"
  local bad_out="$tmp/th3/diverged.out" bad_err="$tmp/th3/diverged.err"
  local line
  mkdir -p "$dir" || setup_error "TH3: cannot create the scenario directory"
  write_fake "$fake"

  run_bounded "$rec_out" "$rec_err" "$SELF" record --scenario TH3 --base "$BASE_REV" --out "$rec" \
    --column 'count=fake|stats|:count' -- "$fake" good
  expect_record_zero TH3 "$SUBJECT_RC" "$rec_out" "$rec_err"

  run_bounded "$ctrl_out" "$ctrl_err" "$SELF" pair --record "$rec" -- "$fake" good
  expect_pair_zero "TH3 clean-pair control arm" "$SUBJECT_RC" "$ctrl_out" "$ctrl_err"
  check_pair_verdict "$ctrl_out" TH3 match "TH3 clean-pair control arm"

  # Corrupt arm: leg `count` changes line 2's count=7 to count=8, both a differing field and the declared column.
  run_bounded "$bad_out" "$bad_err" "$SELF" pair --record "$rec" -- "$fake" count
  expect_pair_diverge "TH3 corrupt arm" "$SUBJECT_RC" "$bad_out" "$bad_err"
  check_pair_verdict "$bad_out" TH3 diverge "TH3 corrupt arm"

  select_unique_line "$bad_out" "trace-diverge|kind=line-fields|" ||
    then_failed "TH3: expected exactly one kind=line-fields divergence line" "stdout: [$(text_of "$bad_out")]"
  line="$SELECTED"
  parse_message "$line" trace-diverge ||
    then_failed "TH3: malformed kind=line-fields line: [$line]"
  require_msg_keys "TH3 kind=line-fields line" kind index field expected replayed ||
    then_failed "TH3: kind=line-fields line must carry exactly kind, index, field, expected and replayed: [$line]"
  [ "${MSG[kind]}" = line-fields ] ||
    then_failed "TH3: divergence kind=[${MSG[kind]}], expected line-fields (line: [$line])"
  [ "${MSG[index]}" = 2 ] ||
    then_failed "TH3: divergence index=[${MSG[index]}], expected 2 (line: [$line])"
  [ "${MSG[field]}" = count ] ||
    then_failed "TH3: divergence field=[${MSG[field]}], expected count (line: [$line])"
  [ "${MSG[expected]}" = 7 ] ||
    then_failed "TH3: divergence field expected=[${MSG[expected]}], expected 7 (line: [$line])"
  [ "${MSG[replayed]}" = 8 ] ||
    then_failed "TH3: divergence field replayed=[${MSG[replayed]}], expected 8 (line: [$line])"

  select_unique_line "$bad_out" "trace-diverge|kind=column|" ||
    then_failed "TH3: expected exactly one kind=column divergence line" "stdout: [$(text_of "$bad_out")]"
  line="$SELECTED"
  parse_message "$line" trace-diverge ||
    then_failed "TH3: malformed kind=column line: [$line]"
  require_msg_keys "TH3 kind=column line" kind label expected replayed ||
    then_failed "TH3: kind=column line must carry exactly kind, label, expected and replayed: [$line]"
  [ "${MSG[kind]}" = column ] ||
    then_failed "TH3: divergence kind=[${MSG[kind]}], expected column (line: [$line])"
  [ "${MSG[label]}" = count ] ||
    then_failed "TH3: column label=[${MSG[label]}], expected count (line: [$line])"
  [ "${MSG[expected]}" = 7 ] ||
    then_failed "TH3: column expected=[${MSG[expected]}], expected 7 (line: [$line])"
  [ "${MSG[replayed]}" = 8 ] ||
    then_failed "TH3: column replayed=[${MSG[replayed]}], expected 8 (line: [$line])"
}

# --- TH4 — corruption class K3: shape divergence (lost tail) ---------------------------------------

th4() {
  local dir="$tmp/th4" fake="$tmp/th4/fake.sh" rec="$tmp/th4/rec.trace"
  local rec_out="$tmp/th4/record.out" rec_err="$tmp/th4/record.err"
  local ctrl_out="$tmp/th4/control.out" ctrl_err="$tmp/th4/control.err"
  local bad_out="$tmp/th4/diverged.out" bad_err="$tmp/th4/diverged.err"
  local line
  mkdir -p "$dir" || setup_error "TH4: cannot create the scenario directory"
  write_fake "$fake"

  run_bounded "$rec_out" "$rec_err" "$SELF" record --scenario TH4 --base "$BASE_REV" --out "$rec" -- "$fake" good
  expect_record_zero TH4 "$SUBJECT_RC" "$rec_out" "$rec_err"

  run_bounded "$ctrl_out" "$ctrl_err" "$SELF" pair --record "$rec" -- "$fake" good
  expect_pair_zero "TH4 clean-pair control arm" "$SUBJECT_RC" "$ctrl_out" "$ctrl_err"
  check_pair_verdict "$ctrl_out" TH4 match "TH4 clean-pair control arm"

  # Corrupt arm: leg `loss` omits the final fake|end line, so the replay is a strict prefix of the record.
  run_bounded "$bad_out" "$bad_err" "$SELF" pair --record "$rec" -- "$fake" loss
  expect_pair_diverge "TH4 corrupt arm" "$SUBJECT_RC" "$bad_out" "$bad_err"
  check_pair_verdict "$bad_out" TH4 diverge "TH4 corrupt arm"

  select_unique_line "$bad_out" "trace-diverge|kind=line-lost|" ||
    then_failed "TH4: expected exactly one kind=line-lost divergence line" "stdout: [$(text_of "$bad_out")]"
  line="$SELECTED"
  parse_message "$line" trace-diverge ||
    then_failed "TH4: malformed kind=line-lost line: [$line]"
  require_msg_keys "TH4 kind=line-lost line" kind index expected ||
    then_failed "TH4: kind=line-lost line must carry exactly kind, index and expected: [$line]"
  [ "${MSG[kind]}" = line-lost ] ||
    then_failed "TH4: divergence kind=[${MSG[kind]}], expected line-lost (line: [$line])"
  [ "${MSG[index]}" = 3 ] ||
    then_failed "TH4: divergence index=[${MSG[index]}], expected 3 (the first missing line) (line: [$line])"
  [ "${MSG[expected]}" = 'fake|end' ] ||
    then_failed "TH4: divergence expected=[${MSG[expected]}], expected fake|end (line: [$line])"
}

# --- TH5 — demonstration pairing, real driver 1: bufReaderTest until-straddle -----------------------

th5() {
  local dir="$tmp/th5" rec="$RECORD_BUFREADER"
  local out="$tmp/th5/pair.out" err="$tmp/th5/pair.err"
  mkdir -p "$dir" || setup_error "TH5: cannot create the scenario directory"

  [ -x "$BUFREADER_EXE" ] || setup_error "TH5: missing executable: $BUFREADER_EXE" \
    "build it first: nix develop -c lake build bufReaderTest"
  [ -f "$rec" ] || setup_error "TH5: missing committed record: $rec" \
    "capture it with the tracePair harness during implementation, on the driver sources byte-identical to base:" \
    ".lake/build/bin/tracePair record --scenario bufreader-until-straddle --base $BASE_REV --out $rec --column 'underlyingReads=bufReaderTest|until-straddle|:underlyingReads' --column 'readSize=bufReaderTest|until-straddle|:readSize' -- .lake/build/bin/bufReaderTest until-straddle"

  parse_artifact_header "$rec" ||
    setup_error "TH5: committed record header is missing or malformed: [$rec]" \
      "observed first line: [$(head -n1 "$rec" 2>/dev/null || true)]"
  [ "$ART_SCENARIO" = bufreader-until-straddle ] ||
    setup_error "TH5: record header scenario=[$ART_SCENARIO], expected bufreader-until-straddle" "record: $rec"
  [ "$ART_BASE" = "$BASE_REV" ] ||
    setup_error "TH5: record header base=[$ART_BASE], expected $BASE_REV" "record: $rec"
  [ "$ART_EXIT" = 0 ] ||
    setup_error "TH5: record header exit=[$ART_EXIT], expected 0 (affirmative control through the same parser)" "record: $rec"
  is_decimal "$ART_BYTES_OUT" ||
    setup_error "TH5: record header bytes-out=[$ART_BYTES_OUT] is not decimal" "record: $rec"
  is_decimal "$ART_BYTES_ERR" ||
    setup_error "TH5: record header bytes-err=[$ART_BYTES_ERR] is not decimal" "record: $rec"
  artifact_stdout "$rec" "$ART_BYTES_OUT" "$tmp/th5/record.stdout" ||
    setup_error "TH5: record artifact stdout section does not match header bytes-out=$ART_BYTES_OUT" "record: $rec"

  run_bounded "$out" "$err" "$SELF" pair --record "$rec" -- "$BUFREADER_EXE" until-straddle
  expect_pair_zero TH5 "$SUBJECT_RC" "$out" "$err"
  check_pair_verdict "$out" bufreader-until-straddle match "TH5 pair"
}

# --- TH6 — demonstration pairing, real driver 2: selfStdioLineTest SL1 -----------------------------

th6() {
  local dir="$tmp/th6" rec="$RECORD_SELFSTDIO"
  local out="$tmp/th6/pair.out" err="$tmp/th6/pair.err"
  local c line label where value varname lbl
  local -a cols=()
  local -A col_where=() col_value=()
  mkdir -p "$dir" || setup_error "TH6: cannot create the scenario directory"

  [ -x "$SELFSTDIO_EXE" ] || setup_error "TH6: missing executable: $SELFSTDIO_EXE" \
    "build it first: nix develop -c lake build selfStdioLineTest"
  [ -f "$rec" ] || setup_error "TH6: missing committed record: $rec" \
    "capture it with the tracePair harness during implementation, on the driver sources byte-identical to base:" \
    ".lake/build/bin/tracePair record --scenario selfstdio-sl1 --base $BASE_REV --out $rec --column 'shortAccepted=record:selfstdioline|case=SL1|leg=short|:accepted' --column 'fullAccepted=record:selfstdioline|case=SL1|leg=full|:accepted' -- .lake/build/bin/selfStdioLineTest SL1"

  parse_artifact_header "$rec" ||
    setup_error "TH6: committed record header is missing or malformed: [$rec]" \
      "observed first line: [$(head -n1 "$rec" 2>/dev/null || true)]"
  [ "$ART_SCENARIO" = selfstdio-sl1 ] ||
    setup_error "TH6: record header scenario=[$ART_SCENARIO], expected selfstdio-sl1" "record: $rec"
  [ "$ART_BASE" = "$BASE_REV" ] ||
    setup_error "TH6: record header base=[$ART_BASE], expected $BASE_REV" "record: $rec"
  [ "$ART_EXIT" = 0 ] ||
    setup_error "TH6: record header exit=[$ART_EXIT], expected 0 (affirmative control through the same parser)" "record: $rec"
  is_decimal "$ART_BYTES_OUT" ||
    setup_error "TH6: record header bytes-out=[$ART_BYTES_OUT] is not decimal" "record: $rec"
  is_decimal "$ART_BYTES_ERR" ||
    setup_error "TH6: record header bytes-err=[$ART_BYTES_ERR] is not decimal" "record: $rec"
  artifact_stdout "$rec" "$ART_BYTES_OUT" "$tmp/th6/record.stdout" ||
    setup_error "TH6: record artifact stdout section does not match header bytes-out=$ART_BYTES_OUT" "record: $rec"

  mapfile -t cols < <(artifact_column_lines "$rec")
  [ "${#cols[@]}" -eq 2 ] ||
    setup_error "TH6: committed record must declare exactly two trace-column lines, found ${#cols[@]}" "record: $rec"
  for c in "${cols[@]}"; do
    parse_ordered "$c" "trace-column|" label where value ||
      setup_error "TH6: malformed trace-column line: [$c]" "record: $rec"
    label="$P_label"
    where="$P_where"
    value="$P_value"
    [ -z "${col_where[$label]+x}" ] ||
      setup_error "TH6: repeated trace-column label [$label]" "record: $rec"
    is_decimal "$value" ||
      setup_error "TH6: trace-column label [$label] value [$value] is not decimal" "record: $rec"
    col_where["$label"]="$where"
    col_value["$label"]="$value"
  done
  [ "${#col_where[@]}" -eq 2 ] && [ -n "${col_where[shortAccepted]+x}" ] &&
    [ -n "${col_where[fullAccepted]+x}" ] ||
    setup_error "TH6: committed record columns must be shortAccepted and fullAccepted" "record: $rec"

  for lbl in shortAccepted fullAccepted; do
    extract_column_value "$tmp/th6/record.stdout" "${col_where[$lbl]}" ||
      setup_error "TH6: cannot re-extract column [$lbl] from the record stdout section: $EXTRACT_ERROR" "record: $rec"
    [ "$COL_VALUE" = "${col_value[$lbl]}" ] ||
      setup_error "TH6: record-integrity mismatch for column [$lbl]: declared [${col_value[$lbl]}] re-extracted [$COL_VALUE]" "record: $rec"
  done
  [ "${col_value[shortAccepted]}" = 3 ] ||
    setup_error "TH6: shortAccepted=[${col_value[shortAccepted]}], expected 3" "record: $rec"
  [ "${col_value[fullAccepted]}" = 10 ] ||
    setup_error "TH6: fullAccepted=[${col_value[fullAccepted]}], expected 10" "record: $rec"

  run_bounded "$out" "$err" "$SELF" pair --record "$rec" -- "$SELFSTDIO_EXE" SL1
  expect_pair_zero TH6 "$SUBJECT_RC" "$out" "$err"
  check_pair_verdict "$out" selfstdio-sl1 match "TH6 pair"
}

# --- TH7-TH13 — shared shape-record scenario ------------------------------------------------------

shape_scenario() {
  local id="$1" shape="$2" expected_arms="$3"
  local dir="$tmp/$id" rec="${SHAPE_RECORD_PREFIX}${shape}.trace"
  local ctrl_out="$dir/control.out" ctrl_err="$dir/control.err"
  local cps_out="$dir/cps.out" cps_err="$dir/cps.err"
  local line declared_arms where_col summary_prefix summary_count=0 summary_line=""
  local -a cols=()
  mkdir -p "$dir" || setup_error "$id: cannot create the scenario directory"

  [ -f "$rec" ] || setup_error "$id: missing committed record: $rec" \
    ".lake/build/bin/tracePair record --scenario shape-$shape --base $SHAPE_BASE_REV --out $rec --column 'arms=shape-summary|name=$shape|:arms' -- .lake/build/bin/tracePair shape --shape $shape --side compiled"

  parse_artifact_header "$rec" ||
    setup_error "$id: committed record header is missing or malformed: [$rec]" \
      "observed first line: [$(head -n1 "$rec" 2>/dev/null || true)]"
  [ "$ART_SCENARIO" = "shape-$shape" ] ||
    setup_error "$id: record header scenario=[$ART_SCENARIO], expected shape-$shape" "record: $rec"
  [ "$ART_BASE" = "$SHAPE_BASE_REV" ] ||
    setup_error "$id: record header base=[$ART_BASE], expected $SHAPE_BASE_REV" "record: $rec"
  [ "$ART_EXIT" = 0 ] ||
    setup_error "$id: record header exit=[$ART_EXIT], expected 0" "record: $rec"
  is_decimal "$ART_BYTES_OUT" ||
    setup_error "$id: record header bytes-out=[$ART_BYTES_OUT] is not decimal" "record: $rec"
  is_decimal "$ART_BYTES_ERR" ||
    setup_error "$id: record header bytes-err=[$ART_BYTES_ERR] is not decimal" "record: $rec"
  [ "$ART_BYTES_ERR" = 0 ] ||
    setup_error "$id: record header bytes-err=[$ART_BYTES_ERR], expected 0" "record: $rec"
  artifact_stdout "$rec" "$ART_BYTES_OUT" "$dir/record.stdout" ||
    setup_error "$id: record artifact stdout section does not match header bytes-out=$ART_BYTES_OUT" "record: $rec"

  mapfile -t cols < <(artifact_column_lines "$rec")
  [ "${#cols[@]}" -eq 1 ] ||
    setup_error "$id: committed record must declare exactly one trace-column line, found ${#cols[@]}" "record: $rec"
  line="${cols[0]}"
  parse_ordered "$line" "trace-column|" label where value ||
    setup_error "$id: malformed trace-column line: [$line]" "record: $rec"
  [ "$P_label" = arms ] ||
    setup_error "$id: trace-column label=[$P_label], expected arms (line: [$line])" "record: $rec"
  where_col="$P_where"
  declared_arms="$P_value"
  [ "$where_col" = "shape-summary|name=$shape|:arms" ] ||
    setup_error "$id: trace-column where=[$where_col], expected shape-summary|name=$shape|:arms (line: [$line])" "record: $rec"
  is_decimal "$declared_arms" ||
    setup_error "$id: trace-column value=[$declared_arms] is not decimal (line: [$line])" "record: $rec"
  [ "$declared_arms" = "$expected_arms" ] ||
    setup_error "$id: trace-column value=[$declared_arms], expected $expected_arms (line: [$line])" "record: $rec"

  extract_column_value "$dir/record.stdout" "$where_col" ||
    setup_error "$id: cannot re-extract column [arms] from the record stdout section: $EXTRACT_ERROR" "record: $rec"
  [ "$COL_VALUE" = "$declared_arms" ] ||
    setup_error "$id: record-integrity mismatch for column [arms]: declared [$declared_arms] re-extracted [$COL_VALUE]" "record: $rec"
  [ "$COL_VALUE" = "$expected_arms" ] ||
    setup_error "$id: re-extracted arms=[$COL_VALUE], expected $expected_arms" "record: $rec"

  summary_prefix="shape-summary|name=$shape|"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
    "$summary_prefix"*)
      summary_count=$((summary_count + 1))
      summary_line="$line"
      ;;
    esac
  done < "$dir/record.stdout"
  [ "$summary_count" -eq 1 ] ||
    setup_error "$id: expected exactly one record stdout line beginning with [$summary_prefix], found $summary_count" "record: $rec"
  [ "$summary_line" = "${summary_prefix}arms=$expected_arms" ] ||
    setup_error "$id: summary line=[$summary_line], expected ${summary_prefix}arms=$expected_arms" "record: $rec"

  write_shape_expected_stdout "$shape" "$dir/expected.stdout"
  cmp -s "$dir/expected.stdout" "$dir/record.stdout" ||
    setup_error "$id: recorded transcript is not the pinned expected trace for shape [$shape]" \
      "expected: [$(text_of "$dir/expected.stdout")]" \
      "observed: [$(text_of "$dir/record.stdout")]"

  run_bounded "$ctrl_out" "$ctrl_err" "$SELF" pair --record "$rec" -- "$SELF" shape --shape "$shape" --side compiled
  expect_pair_zero "$id clean-pair control arm" "$SUBJECT_RC" "$ctrl_out" "$ctrl_err"
  check_pair_verdict_base "$ctrl_out" "shape-$shape" match "$SHAPE_BASE_REV" "$id clean-pair control arm"
  [ "$(grep -c . "$ctrl_out")" -eq 1 ] ||
    then_failed "$id clean-pair control arm: expected exactly one nonempty stdout line (the verdict)" \
      "stdout: [$(text_of "$ctrl_out")]"
  if grep -q '^trace-diverge|' "$ctrl_out"; then
    then_failed "$id clean-pair control arm: unexpected trace-diverge line" \
      "stdout: [$(text_of "$ctrl_out")]"
  fi

  run_bounded "$cps_out" "$cps_err" "$SELF" pair --record "$rec" -- "$SELF" shape --shape "$shape" --side cps
  expect_pair_zero "$id CPS arm" "$SUBJECT_RC" "$cps_out" "$cps_err"
  check_pair_verdict_base "$cps_out" "shape-$shape" match "$SHAPE_BASE_REV" "$id CPS arm"
  [ "$(grep -c . "$cps_out")" -eq 1 ] ||
    then_failed "$id CPS arm: expected exactly one nonempty stdout line (the verdict)" \
      "stdout: [$(text_of "$cps_out")]"
  if grep -q '^trace-diverge|' "$cps_out"; then
    then_failed "$id CPS arm: unexpected trace-diverge line" \
      "stdout: [$(text_of "$cps_out")]"
  fi
}

th7() { shape_scenario TH7 linear 3; }
th8() { shape_scenario TH8 result 2; }
th9() { shape_scenario TH9 trycatch 2; }
th10() { shape_scenario TH10 machinecall 3; }
th11() { shape_scenario TH11 spawnawait 3; }
th12() { shape_scenario TH12 finalizer 4; }
th13() { shape_scenario TH13 timer 2; }

case "$scenario" in
TH1) th1 ;;
TH2) th2 ;;
TH3) th3 ;;
TH4) th4 ;;
TH5) th5 ;;
TH6) th6 ;;
TH7) th7 ;;
TH8) th8 ;;
TH9) th9 ;;
TH10) th10 ;;
TH11) th11 ;;
TH12) th12 ;;
TH13) th13 ;;
esac
note "trace-harness-contract: $scenario ok"

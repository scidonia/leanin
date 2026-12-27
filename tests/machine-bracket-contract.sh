#!/usr/bin/env bash
#
# Behaviour check for compiled bracket/finalizer integration. An `async def` body may declare one
# top-level `finally do` item; it compiles to a separate `<name>.finally.St/.step/.run` machine family
# whose state carries only used authored captures in authored order and whose terminal continuations
# are direct; generated entries wrap completion/fail/abort through `finallyDirect` and counted cleanup
# through `finallyEntry`/`finallyEntryPinned`; declarations without `finally` keep the unchanged
# shape. Lifecycle precedence pairs against hand-written reference CPS through the public `tracePair`
# executable, cancellation before/during/after registration and finalizer failure on the cleanup
# channel are pinned, shared-route dispatch and pinned owner-lane placement are observed, and invalid
# finalizer declarations are refused with named diagnostics; MB16/MB17 are compiled-environment probes. See tests/machine-bracket-contract.md.
#
# The boundary is this invocation from the repository root:
#   nix develop -c bash tests/machine-bracket-contract.sh MB1
# (MB1–MB17 likewise). It drives the public `controls` executable (`--machine-bracket <case> --side
# <compiled|reference>`), the public `tracePair` record/pair instrument, and `lake env lean` on the
# tracked Lean probe modules under tests/machine-bracket/. Scripted effects are purely in-process: no
# live clock, model or external filesystem is reached; the only socket is MB13's driver-local
# loopback group route. Scratch files live under the fixture's `mktemp` directory and are removed on
# exit.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not
# hold; 2 a setup error before the assertion (the library or executable did not build, a bounded
# invocation did not finish, a probe could not be elaborated for a setup cause, the scratch directory
# could not be created, or a detector's own controls do not hold).

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

scenario="${1:-}"
case "$scenario" in
  MB1 | MB2 | MB3 | MB4 | MB5 | MB6 | MB7 | MB8 | MB9 | MB10 | MB11 | MB12 | MB13 | MB14 | MB15 | MB16 | MB17) ;;
  *)
    printf 'usage: %s MB1|MB2|MB3|MB4|MB5|MB6|MB7|MB8|MB9|MB10|MB11|MB12|MB13|MB14|MB15|MB16|MB17\n' "$0" >&2
    exit 2
    ;;
esac

mb_base="b9ec88b8493b9e88fd1b176dc33f65e44a869aac"
watchdog_seconds="${MCBRACKET_WATCHDOG:-120}"
build_watchdog_seconds="${MCBRACKET_BUILD_WATCHDOG:-1800}"
controls_exe=".lake/build/bin/controls"
tracepair_exe=".lake/build/bin/tracePair"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/machine-bracket-contract.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory\n' >&2
  exit 2
}
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

setup_error() {
  printf '%s: setup error: %s\n' "$scenario" "$1" >&2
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

# tokens <record> — the |-separated fields of a record, one per line, newline terminated.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the
# key is absent, repeated or empty.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields
# in that order, each nonempty and appearing once.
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

# mb_block <header-regex> <text> — print one top-level declaration block from a `#print` dump, from
# its header line through the line before the next top-level declaration.
mb_block() {
  local pat="$1" text="$2"
  printf '%s\n' "$text" | awk -v pat="$pat" '
    function is_header(l) {
      return l ~ /^(private )?(structure|inductive|def|partial def|opaque|theorem) / ||
        l ~ /^@\[[^]]*\][ ]+def /
    }
    {
      if (is_header($0)) {
        if (on) exit
        if ($0 ~ pat) { on = 1; print; next }
      }
      if (on) print
    }
  '
}

# mb_blocks_matching <header-regex> <text> — print every top-level declaration block whose header
# matches <header-regex>, separated by a blank line.
mb_blocks_matching() {
  local pat="$1" text="$2"
  printf '%s\n' "$text" | awk -v pat="$pat" '
    function is_header(l) {
      return l ~ /^(private )?(structure|inductive|def|partial def|opaque|theorem) / ||
        l ~ /^@\[[^]]*\][ ]+def /
    }
    {
      if (is_header($0)) {
        if (on) print ""
        on = ($0 ~ pat)
      }
      if (on) print
    }
  '
}

mb_flat() {
  printf '%s\n' "$1" | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//'
}

mb_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

mb_norm() {
  printf '%s\n' "$1" | sed 's/LeanIn\.//g'
}

# mb_arrows <flattened-type> — split a flattened arrow type on top-level ` → `, one field per line.
mb_arrows() {
  printf '%s\n' "$1" | awk '
    {
      s = $0
      n = length(s)
      depth = 0
      start = 1
      i = 1
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == "(") { depth = depth + 1; i = i + 1; continue }
        if (c == ")") { depth = depth - 1; i = i + 1; continue }
        if (depth == 0 && substr(s, i, 3) == " → ") {
          print substr(s, start, i - start)
          i = i + 3
          start = i
          continue
        }
        i = i + 1
      }
      print substr(s, start)
    }
  '
}

# mb_call_args <flattened-block> <callee> — print each top-level argument after `<callee> ` one per
# line; parenthesised arguments are kept balanced.
mb_call_args() {
  local flat="$1" callee="$2"
  printf '%s\n' "$flat" | awk -v callee="$callee" '
    {
      s = $0
      p = index(s, callee " ")
      if (p == 0) exit 1
      rest = substr(s, p + length(callee) + 1)
      n = length(rest)
      i = 1
      while (i <= n) {
        while (i <= n && substr(rest, i, 1) == " ") i++
        if (i > n) break
        if (substr(rest, i, 1) == "(") {
          d = 0
          start = i
          while (i <= n) {
            c = substr(rest, i, 1)
            if (c == "(") d++
            else if (c == ")") {
              d--
              if (d == 0) { i++; break }
            }
            i++
          }
          print substr(rest, start, i - start)
        } else {
          start = i
          while (i <= n && substr(rest, i, 1) != " " && substr(rest, i, 1) != "(") i++
          print substr(rest, start, i - start)
        }
      }
    }
  '
}

# --- builds and bounded runs -------------------------------------------------

build_library() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build LeanIn >"$tmp/leanin-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the library build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: the LeanIn library did not build" \
      "$(tail -n 20 "$tmp/leanin-build.log")"
  fi
}

build_controls() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build controls >"$tmp/controls-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the controls build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: controls did not build" \
      "$(tail -n 20 "$tmp/controls-build.log")"
  fi
  [ -x "$repo_root/$controls_exe" ] ||
    setup_error "$label: missing built executable: $repo_root/$controls_exe"
}

build_pair_tools() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build controls tracePair >"$tmp/pair-tools-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the controls/tracePair build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: controls and tracePair did not build" \
      "$(tail -n 20 "$tmp/pair-tools-build.log")"
  fi
  [ -x "$repo_root/$controls_exe" ] ||
    setup_error "$label: missing built executable: $repo_root/$controls_exe"
  [ -x "$repo_root/$tracepair_exe" ] ||
    setup_error "$label: missing built executable: $repo_root/$tracepair_exe"
}

# run_subject <out> <err> <command...> — run a bounded subject invocation. A watchdog expiry is a
# setup failure (exit 2); otherwise return the subject's exit status.
run_subject() {
  local out="$1" err="$2"
  shift 2
  local status=0
  timeout "$watchdog_seconds" "$@" >"$out" 2>"$err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: a bounded invocation did not finish within ${watchdog_seconds}s" \
      "command: $*"
  fi
  return "$status"
}

# run_lean_probe <out> <probe> — elaborate a tracked probe module, capturing combined output.
run_lean_probe() {
  local out="$1" probe="$2"
  local status=0
  timeout "$watchdog_seconds" lake env lean "$probe" >"$out" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the probe elaboration did not finish within ${watchdog_seconds}s" \
      "probe: $probe"
  fi
  return "$status"
}

# --- pairing record and transcript helpers -----------------------------------

mb_header_ok() {
  local header="$1" id="$2" bytes_out="$3" rest
  case "$header" in
    "trace-record|"*) rest="${header#trace-record|}" ;;
    *) return 1 ;;
  esac
  record_is "$rest" scenario base exit bytes-out bytes-err || return 1
  [ "$(field scenario "$rest")" = "$id" ] || return 1
  [ "$(field base "$rest")" = "$mb_base" ] || return 1
  [ "$(field exit "$rest")" = "0" ] || return 1
  [ "$(field bytes-out "$rest")" = "$bytes_out" ] || return 1
  [ "$(field bytes-err "$rest")" = "0" ]
}

mb_column_ok() {
  local cols="$1" case_name="$2" arms="$3"
  [ "$cols" = "trace-column|label=arms|where=mcbracket-summary|case=${case_name}|:arms|value=${arms}" ]
}

mb_verdict_file_ok() {
  local file="$1" id="$2" rest
  local -a lines=()
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] || return 1
  case "${lines[0]}" in
    "trace-pair|"*) rest="${lines[0]#trace-pair|}" ;;
    *) return 1 ;;
  esac
  record_is "$rest" verdict scenario base || return 1
  [ "$(field verdict "$rest")" = "match" ] || return 1
  [ "$(field scenario "$rest")" = "$id" ] || return 1
  [ "$(field base "$rest")" = "$mb_base" ]
}

artifact_stdout_to() {
  awk '
    $0 == "trace-stdout" && !started { started = 1; next }
    $0 == "trace-stderr" && started { exit }
    started { print }
  ' "$1" >"$2"
}

artifact_stderr_to() {
  awk '
    $0 == "trace-stderr" { started = 1; next }
    started { print }
  ' "$1" >"$2"
}

# mb_transcript_shape_ok <file> <case> <arms> — parse the transcript: every non-final line is a
# well-formed mcbracket-step record for <case> with unique nonempty step/value fields and no side
# token; the final line parses as mcbracket-summary with case=<case> and arms=<arms>; the summary's
# arm count equals the number of step records.
mb_transcript_shape_ok() {
  local file="$1" case_name="$2" arms="$3"
  [ -f "$file" ] || return 1
  local -a lines=()
  mapfile -t lines <"$file"
  local n="${#lines[@]}"
  [ "$n" -ge 1 ] || return 1
  local i=0 line step value
  local count=0
  while [ "$i" -lt $((n - 1)) ]; do
    line="${lines[$i]}"
    case "$line" in
      mcbracket-step\|case="${case_name}"\|step=*\|value=*) ;;
      *) return 1 ;;
    esac
    [ "$(printf '%s\n' "$line" | tr -cd '|' | wc -c | tr -d '[:space:]')" -eq 3 ] || return 1
    step="$(field step "$line" 2>/dev/null)" || return 1
    value="$(field value "$line" 2>/dev/null)" || return 1
    case "$line" in
      *"side="*) return 1 ;;
      *"side"*) return 1 ;;
    esac
    count=$((count + 1))
    i=$((i + 1))
  done
  local summary="${lines[$((n - 1))]}"
  case "$summary" in
    mcbracket-summary\|case="${case_name}"\|arms=*) ;;
    *) return 1 ;;
  esac
  [ "$(printf '%s\n' "$summary" | tr -cd '|' | wc -c | tr -d '[:space:]')" -eq 2 ] || return 1
  local s_arms
  s_arms="$(field arms "$summary" 2>/dev/null)" || return 1
  case "$s_arms" in ''|*[!0-9]*) return 1 ;; esac
  [ "$s_arms" = "$arms" ] || return 1
  [ "$count" -eq "$arms" ] || return 1
  return 0
}

# mb_transcript_ok <expected> <candidate> <case> <arms> — shape-valid and byte-equal.
mb_transcript_ok() {
  local expected="$1" candidate="$2" case_name="$3" arms="$4"
  mb_transcript_shape_ok "$candidate" "$case_name" "$arms" || return 1
  cmp -s "$expected" "$candidate"
}

mb_pair_metadata_controls() {
  local id="$1" case_name="$2" arms="$3" expected_file="$4"
  local good_bytes verdict_file near_verdict near_header near_col near_line
  good_bytes="$(wc -c <"$expected_file" | tr -d '[:space:]')"
  verdict_file="$tmp/${id}-${case_name}-control-verdict.out"
  near_verdict="$tmp/${id}-${case_name}-control-verdict-near.out"

  mb_header_ok "trace-record|scenario=${id}|base=${mb_base}|exit=0|bytes-out=${good_bytes}|bytes-err=0" "$id" "$good_bytes" ||
    setup_error "$id: the record header detector rejected a well-formed header" \
      "the detector's own control, not the $id Then"
  for near_header in \
    "trace-record|scenario=${id}|base=${mb_base}|exit=1|bytes-out=${good_bytes}|bytes-err=0" \
    "trace-record|scenario=${id}|base=${mb_base}|exit=0|bytes-out=$((good_bytes + 1))|bytes-err=0" \
    "trace-record|scenario=${id}|base=${mb_base}|exit=0|bytes-out=${good_bytes}|bytes-err=1" \
    "trace-record|scenario=MB0|base=${mb_base}|exit=0|bytes-out=${good_bytes}|bytes-err=0" \
    "trace-record|scenario=${id}|base=other|exit=0|bytes-out=${good_bytes}|bytes-err=0"; do
    if mb_header_ok "$near_header" "$id" "$good_bytes"; then
      setup_error "$id: the record header detector accepted a near miss" \
        "header: [$near_header]" \
        "the detector's own control, not the $id Then"
    fi
  done

  mb_column_ok "trace-column|label=arms|where=mcbracket-summary|case=${case_name}|:arms|value=${arms}" "$case_name" "$arms" ||
    setup_error "$id: the arms column detector rejected a well-formed column" \
      "the detector's own control, not the $id Then"
  for near_col in \
    "trace-column|label=arms|where=mcbracket-summary|case=${case_name}|:arms|value=$((arms + 1))" \
    "trace-column|label=arms|where=mcbracket-summary|case=other|:arms|value=${arms}" \
    "trace-column|label=arms|where=mcbracket-summary|case=${case_name}|:arms|value=${arms}"$'\n'"trace-column|label=arms|where=mcbracket-summary|case=${case_name}|:arms|value=${arms}" \
    ""; do
    if mb_column_ok "$near_col" "$case_name" "$arms"; then
      setup_error "$id: the arms column detector accepted a near miss" \
        "column: [$near_col]" \
        "the detector's own control, not the $id Then"
    fi
  done

  printf '%s\n' "trace-pair|verdict=match|scenario=${id}|base=${mb_base}" >"$verdict_file"
  mb_verdict_file_ok "$verdict_file" "$id" ||
    setup_error "$id: the pair verdict detector rejected a well-formed verdict" \
      "the detector's own control, not the $id Then"
  for near_line in \
    "trace-pair|verdict=diverge|scenario=${id}|base=${mb_base}" \
    "trace-pair|verdict=match|scenario=MB0|base=${mb_base}" \
    "trace-pair|verdict=match|scenario=${id}|base=other" \
    "trace-pair|verdict=match|scenario=${id}|base=${mb_base}"$'\n'"trace-diverge|kind=stdout|line=1"; do
    printf '%s\n' "$near_line" >"$near_verdict"
    if mb_verdict_file_ok "$near_verdict" "$id"; then
      setup_error "$id: the pair verdict detector accepted a near miss" \
        "pair output: [$near_line]" \
        "the detector's own control, not the $id Then"
    fi
  done
  : >"$near_verdict"
  if mb_verdict_file_ok "$near_verdict" "$id"; then
    setup_error "$id: the pair verdict detector accepted empty output" \
      "the detector's own control, not the $id Then"
  fi
}

mb_pair_transcript_controls() {
  local id="$1" case_name="$2" arms="$3" expected_file="$4"
  local good="$tmp/${id}-${case_name}-good.trace"
  local near="$tmp/${id}-${case_name}-near.trace"
  cp "$expected_file" "$good"
  mb_transcript_ok "$expected_file" "$good" "$case_name" "$arms" ||
    setup_error "$id: the transcript detector rejected the expected transcript" \
      "the detector's own control, not the $id Then"

  awk '/step=finalizer-start/ && !dropped { dropped = 1; next } { print }' "$expected_file" >"$near"
  if mb_transcript_ok "$expected_file" "$near" "$case_name" "$arms"; then
    setup_error "$id: the transcript detector accepted a transcript missing the finalizer-start arm" \
      "the detector's own control, not the $id Then"
  fi

  awk 'NR == 1 { first = $0; next } NR == 2 { print $0; print first; next } { print }' \
    "$expected_file" >"$near"
  if mb_transcript_ok "$expected_file" "$near" "$case_name" "$arms"; then
    setup_error "$id: the transcript detector accepted reordered arms" \
      "the detector's own control, not the $id Then"
  fi

  awk 'NR == 1 { sub(/\|value=.*/, "|value=wrong") } { print }' "$expected_file" >"$near"
  if mb_transcript_ok "$expected_file" "$near" "$case_name" "$arms"; then
    setup_error "$id: the transcript detector accepted a wrong arm value" \
      "the detector's own control, not the $id Then"
  fi

  sed "s/arms=${arms}\$/arms=$((arms + 1))/" "$expected_file" >"$near"
  if mb_transcript_ok "$expected_file" "$near" "$case_name" "$arms"; then
    setup_error "$id: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the $id Then"
  fi

  local n
  n="$(wc -l <"$expected_file" | tr -d '[:space:]')"
  awk -v n="$n" -v case_name="$case_name" \
    'NR == n { print "mcbracket-step|case=" case_name "|step=extra|value=extra" } { print }' \
    "$expected_file" >"$near"
  if mb_transcript_ok "$expected_file" "$near" "$case_name" "$arms"; then
    setup_error "$id: the transcript detector accepted an extra arm" \
      "the detector's own control, not the $id Then"
  fi

  awk '/step=outcome/ && !dropped { dropped = 1; next } /step=child-outcome/ && !dropped { dropped = 1; next } { print }' \
    "$expected_file" >"$near"
  if mb_transcript_ok "$expected_file" "$near" "$case_name" "$arms"; then
    setup_error "$id: the transcript detector accepted a missing outcome arm" \
      "the detector's own control, not the $id Then"
  fi

  awk -v n="$n" -v case_name="$case_name" \
    'NR == n { print "mcbracket-step|case=" case_name "|step=side|value=compiled" } { print }' \
    "$expected_file" >"$near"
  if mb_transcript_ok "$expected_file" "$near" "$case_name" "$arms"; then
    setup_error "$id: the transcript detector accepted a side token in the transcript" \
      "the detector's own control, not the $id Then"
  fi

  head -n $((n - 1)) "$expected_file" >"$near"
  if mb_transcript_ok "$expected_file" "$near" "$case_name" "$arms"; then
    setup_error "$id: the transcript detector accepted a transcript missing its arm summary" \
      "the detector's own control, not the $id Then"
  fi
}

mb_pair_controls() {
  local id="$1" case_name="$2" arms="$3" expected_file="$4"
  mb_pair_metadata_controls "$id" "$case_name" "$arms" "$expected_file"
  mb_pair_transcript_controls "$id" "$case_name" "$arms" "$expected_file"
}

mb_pair_check() {
  local id="$1" case_name="$2" arms="$3" expected_file="$4"
  local artifact="$tmp/${id}-${case_name}.trace"
  local rec_out="$tmp/${id}-${case_name}-record.out" rec_err="$tmp/${id}-${case_name}-record.err"
  local pair_out="$tmp/${id}-${case_name}-pair.out" pair_err="$tmp/${id}-${case_name}-pair.err"
  local recorded_out="$tmp/${id}-${case_name}-recorded.stdout"
  local recorded_err="$tmp/${id}-${case_name}-recorded.stderr"
  local status=0 expected_bytes=""

  build_pair_tools "$id"

  run_subject "$rec_out" "$rec_err" \
    "$tracepair_exe" record \
    --scenario "$id" --base "$mb_base" --out "$artifact" \
    --column "arms=mcbracket-summary|case=${case_name}|:arms" \
    -- "$controls_exe" --machine-bracket "$case_name" --side compiled || status=$?
  if [ "$status" -eq 2 ]; then
    setup_error "$id: tracePair record reported a setup failure (exit 2)" \
      "stdout: [$(cat "$rec_out")]" "stderr: [$(cat "$rec_err")]"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "$id Then: tracePair record exited $status, expected 0" \
      "stdout: [$(cat "$rec_out")]" "stderr: [$(cat "$rec_err")]"
  fi
  if [ -s "$rec_out" ]; then
    then_failed "$id Then: tracePair record was not quiet on stdout" \
      "stdout: [$(cat "$rec_out")]"
  fi
  if [ ! -f "$artifact" ]; then
    then_failed "$id Then: tracePair record exited 0 but did not write the record artifact" \
      "expected artifact at $artifact"
  fi

  artifact_stdout_to "$artifact" "$recorded_out"
  artifact_stderr_to "$artifact" "$recorded_err"
  expected_bytes="$(wc -c <"$expected_file" | tr -d '[:space:]')"

  if ! mb_header_ok "$(head -n 1 "$artifact")" "$id" "$expected_bytes"; then
    then_failed "$id Then: the record artifact header does not bind scenario=$id, base=$mb_base, exit=0, bytes-out=$expected_bytes and bytes-err=0" \
      "header: $(head -n 1 "$artifact")"
  fi
  if ! mb_column_ok "$(grep '^trace-column|' "$artifact" || true)" "$case_name" "$arms"; then
    then_failed "$id Then: the declared arms column does not equal $arms for case $case_name" \
      "column lines: $(grep '^trace-column|' "$artifact" || true)"
  fi
  if ! mb_transcript_ok "$expected_file" "$recorded_out" "$case_name" "$arms"; then
    then_failed "$id Then: the recorded compiled transcript is not byte-equal to the expected transcript" \
      "expected transcript:" "$(cat "$expected_file")" \
      "recorded transcript:" "$(cat "$recorded_out")"
  fi
  if [ -s "$recorded_err" ]; then
    then_failed "$id Then: the recorded compiled side wrote to stderr" \
      "recorded stderr: $(cat "$recorded_err")"
  fi

  status=0
  run_subject "$pair_out" "$pair_err" \
    "$tracepair_exe" pair --record "$artifact" --scenario "$id" \
    -- "$controls_exe" --machine-bracket "$case_name" --side reference || status=$?
  if [ "$status" -eq 2 ]; then
    setup_error "$id: tracePair pair reported a setup failure (exit 2)" \
      "stdout: [$(cat "$pair_out")]" "stderr: [$(cat "$pair_err")]"
  fi
  if [ "$status" -eq 1 ]; then
    then_failed "$id Then: tracePair pair reported divergence between the compiled record and the reference side" \
      "pair stdout: $(cat "$pair_out")" "pair stderr: $(cat "$pair_err")"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "$id Then: tracePair pair exited $status, expected 0" \
      "stdout: [$(cat "$pair_out")]" "stderr: [$(cat "$pair_err")]"
  fi
  if ! mb_verdict_file_ok "$pair_out" "$id"; then
    then_failed "$id Then: the pair verdict output does not carry exactly one verdict=match line for scenario=$id and base=$mb_base" \
      "pair stdout: [$(cat "$pair_out")]"
  fi
  if [ -s "$pair_err" ]; then
    then_failed "$id Then: tracePair pair wrote to stderr" \
      "pair stderr: $(cat "$pair_err")"
  fi
  printf '%s tracePair ok: recorded compiled transcript byte-equal to expected (%s bytes) with declared arms=%s and empty stderr; reference side paired verdict=match for scenario=%s base=%s\n' \
    "$id" "$expected_bytes" "$arms" "$id" "$mb_base"
}

# --- MB1 ---------------------------------------------------------------------

mb1_detector_controls() {
  local good near
  good="$(cat <<'EOF'
inductive MbDump.finHost.finally.St : Type
number of parameters: 0
constructors:
MbDump.finHost.finally.St.s0 : Nat → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → (Unit → IO Unit) → (MbDump.MbError → IO Unit) → Async.AbortDestination → MbDump.finHost.finally.St
def MbDump.finHost.finally.step : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → MbDump.finHost.finally.St → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c __asyncLocal st =>
  match st with
  | MbDump.finHost.finally.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort =>
    if (alpha == 0) = true then __asyncFail MbDump.MbError.finalizerRefused else if beta = true then __asyncDone () else __asyncDone ()
def MbDump.finHost.finally.run : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → Nat → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → (Unit → IO Unit) → (MbDump.MbError → IO Unit) → Async.AbortDestination → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c __asyncLocal alpha beta rec push __asyncDone __asyncFail __asyncAbort =>
  MbDump.finHost.finally.step c __asyncLocal (MbDump.finHost.finally.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort)
EOF
)"
  mb1_finalizer_ok "$good" ||
    setup_error "MB1: the dump detector rejected a well-formed generated finalizer family" \
      "the detector's own control, not the MB1 Then"

  near="${good/St.s0 : Nat → Bool →/St.s0 : Bool → Nat →}"
  if mb1_finalizer_ok "$near"; then
    setup_error "MB1: the dump detector accepted reordered captured fields" \
      "the detector's own control, not the MB1 Then"
  fi
  near="${good/Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit)/Bool → (Task.Item → BaseIO Unit)}"
  if mb1_finalizer_ok "$near"; then
    setup_error "MB1: the dump detector accepted a finalizer state missing a capture" \
      "the detector's own control, not the MB1 Then"
  fi
  near="${good/St.s0 : Nat → Bool →/St.s0 : Unit → Nat → String → Bool →}"
  if mb1_finalizer_ok "$near"; then
    setup_error "MB1: the dump detector accepted the connection or unused parameter as a state field" \
      "the detector's own control, not the MB1 Then"
  fi
  for forbidden in CompletionOf RawCell EAsync; do
    near="${good/MbDump.finHost.finally.step c/MbDump.finHost.finally.step ($forbidden) c}"
    if mb1_finalizer_ok "$near"; then
      setup_error "MB1: the dump detector accepted $forbidden in a finalizer declaration" \
        "the detector's own control, not the MB1 Then"
    fi
  done
  near="${good/__asyncFail MbDump.MbError.finalizerRefused/__asyncFail.fail MbDump.MbError.finalizerRefused}"
  near="${near/__asyncDone ()/__asyncDone.done ()}"
  if mb1_finalizer_ok "$near"; then
    setup_error "MB1: the dump detector accepted .done/.fail field applications in the finalizer step" \
      "the detector's own control, not the MB1 Then"
  fi
  near="${good//__asyncDone ()/pure ()}"
  if mb1_finalizer_ok "$near"; then
    setup_error "MB1: the dump detector accepted a finalizer step missing its direct done continuation" \
      "the detector's own control, not the MB1 Then"
  fi
  near="${good/(Unit → IO Unit)/(Nat → IO Unit)}"
  if mb1_finalizer_ok "$near"; then
    setup_error "MB1: the dump detector accepted a wrong direct continuation type" \
      "the detector's own control, not the MB1 Then"
  fi
  near="${good/Unit → Task.Local → Nat → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → (Unit → IO Unit) → (MbDump.MbError → IO Unit) → Async.AbortDestination → IO Unit :=/Unit → Task.Local → Nat → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → (Unit → IO Unit) → (MbDump.MbError → IO Unit) → Async.AbortDestination → IO Unit :=}"
  if mb1_finalizer_ok "$near"; then
    setup_error "MB1: the dump detector accepted a finalizer run missing a field" \
      "the detector's own control, not the MB1 Then"
  fi
  near="${good/MbDump.finHost.finally.step c __asyncLocal (MbDump.finHost.finally.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort)/MbDump.finHost.finally.step c __asyncLocal (MbDump.finHost.finally.St.s0 beta alpha rec push __asyncDone __asyncFail __asyncAbort)}"
  if mb1_finalizer_ok "$near"; then
    setup_error "MB1: the dump detector accepted a finalizer run applying state-0 fields out of order" \
      "the detector's own control, not the MB1 Then"
  fi
  printf 'MB1 control: the dump detector accepted a well-formed finalizer family and rejected a field reorder, missing capture, connection/unused field, CompletionOf/RawCell/EAsync in a finalizer declaration, .done/.fail in the finalizer step, missing direct continuation, wrong continuation type, run missing a field and out-of-order state-0 application\n'
}

mb1_finalizer_ok() {
  local dump="$1"
  local st step run st_flat step_flat run_flat sig
  st="$(mb_block '^(private )?inductive MbDump[.]finHost[.]finally[.]St([ ]|$)' "$dump")"
  step="$(mb_block '^(private )?(def|partial def) MbDump[.]finHost[.]finally[.]step([ ]|$)' "$dump")"
  run="$(mb_block '^(private )?def MbDump[.]finHost[.]finally[.]run([ ]|$)' "$dump")"
  [ -n "$st" ] && [ -n "$step" ] && [ -n "$run" ] || return 1

  st_flat="$(mb_flat "$(mb_norm "$st")")"
  step_flat="$(mb_flat "$(mb_norm "$step")")"
  run_flat="$(mb_flat "$(mb_norm "$run")")"

  case "$st_flat" in
    *"MbDump.finHost.finally.St.s0 : "*" → MbDump.finHost.finally.St"*) ;;
    *) return 1 ;;
  esac
  sig="${st_flat#*MbDump.finHost.finally.St.s0 : }"
  sig="${sig% → MbDump.finHost.finally.St}"
  local -a fields=()
  mapfile -t fields < <(mb_arrows "$sig")
  [ "${#fields[@]}" -eq 7 ] || return 1
  [ "${fields[0]}" = "Nat" ] || return 1
  [ "${fields[1]}" = "Bool" ] || return 1
  [ "${fields[2]}" = "MbDump.MbRecorder" ] || return 1
  [ "${fields[3]}" = "(Task.Item → BaseIO Unit)" ] || return 1
  [ "${fields[4]}" = "(Unit → IO Unit)" ] || return 1
  [ "${fields[5]}" = "(MbDump.MbError → IO Unit)" ] || return 1
  [ "${fields[6]}" = "Async.AbortDestination" ] || return 1

  case "$step_flat" in
    "def MbDump.finHost.finally.step : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → MbDump.finHost.finally.St → IO Unit :="*) ;;
    *) return 1 ;;
  esac
  case "$step_flat" in
    *"fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c __asyncLocal st =>"*) ;;
    *) return 1 ;;
  esac
  case "$step_flat" in
    *"| MbDump.finHost.finally.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort =>"*) ;;
    *) return 1 ;;
  esac
  case "$step_flat" in
    *"__asyncDone ()"*) ;;
    *) return 1 ;;
  esac
  case "$step_flat" in
    *"__asyncFail MbDump.MbError.finalizerRefused"*) ;;
    *) return 1 ;;
  esac
  if printf '%s\n' "$step_flat" | grep -Eq '__asyncDone[.]|__asyncFail[.]'; then
    return 1
  fi

  case "$run_flat" in
    "def MbDump.finHost.finally.run : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → Nat → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → (Unit → IO Unit) → (MbDump.MbError → IO Unit) → Async.AbortDestination → IO Unit :="*) ;;
    *) return 1 ;;
  esac
  case "$run_flat" in
    *"c __asyncLocal alpha beta rec push __asyncDone __asyncFail __asyncAbort =>"*) ;;
    *) return 1 ;;
  esac
  case "$run_flat" in
    *"MbDump.finHost.finally.step c __asyncLocal (MbDump.finHost.finally.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort)"*) ;;
    *) return 1 ;;
  esac

  local block
  for block in "$st_flat" "$step_flat" "$run_flat"; do
    if printf '%s\n' "$block" | grep -Eq 'CompletionOf|RawCell|EAsync'; then
      return 1
    fi
  done
  return 0
}

check_mb1() {
  local status=0 dump_out=""
  mb1_detector_controls
  build_library MB1
  run_lean_probe "$tmp/MB1.dump" tests/machine-bracket/mb-dump.lean || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB1 Then: the tracked dump module did not elaborate" \
      "$(tail -n 60 "$tmp/MB1.dump")"
  fi
  dump_out="$(cat "$tmp/MB1.dump")"
  if ! mb1_finalizer_ok "$dump_out"; then
    then_failed "MB1 Then: the generated finalizer family does not carry the captured-parameter, direct-continuation and no-CompletionOf relations" \
      "generated declaration dump (finalizer blocks):" \
      "$(mb_block '^(private )?inductive MbDump[.]finHost[.]finally[.]St([ ]|$)' "$dump_out")" \
      "$(mb_block '^(private )?(def|partial def) MbDump[.]finHost[.]finally[.]step([ ]|$)' "$dump_out")" \
      "$(mb_block '^(private )?def MbDump[.]finHost[.]finally[.]run([ ]|$)' "$dump_out")"
  fi
  printf 'MB1 ok: finHost.finally.St.s0 carries alpha beta rec push in authored order then direct done/fail/abort continuations, step applies __asyncDone ()/__asyncFail MbError.finalizerRefused directly, run passes state-0 fields in order, and the family has no CompletionOf/RawCell/EAsync\n'
}

# --- MB2 ---------------------------------------------------------------------

mb2_helper_canonical() {
  cat <<'EOF'
mb-helper|name=LeanIn.Async.finallyDirect|status=present|visibility=public|kind=defn
mb-helper-type|name=LeanIn.Async.finallyDirect|{ε α : Type} → (LeanIn.Async.CompletionOf ε α → LeanIn.Async.AbortDestination → IO Unit) → ((Unit → IO Unit) → (ε → IO Unit) → LeanIn.Async.AbortDestination → IO Unit) → LeanIn.Async.CompletionOf ε α → LeanIn.Async.AbortDestination → IO Unit
mb-helper|name=LeanIn.Async.finallyEntry|status=present|visibility=public|kind=defn
mb-helper-type|name=LeanIn.Async.finallyEntry|{ε α : Type} → [LeanIn.Runtime.IntoRaise ε] → [LeanIn.Runtime.OutOfRaise ε] → (LeanIn.Async.CompletionOf ε α → LeanIn.Async.AbortDestination → IO Unit) → ((Unit → IO Unit) → (ε → IO Unit) → LeanIn.Async.AbortDestination → IO Unit) → (Except ε α → LeanIn.Task.Ctx → IO Unit) → LeanIn.Async.AbortDestination → LeanIn.Task.Ctx → IO Unit
mb-helper|name=LeanIn.Async.finallyEntryPinned|status=present|visibility=public|kind=defn
mb-helper-type|name=LeanIn.Async.finallyEntryPinned|{ε α : Type} → [LeanIn.Runtime.IntoRaise ε] → [LeanIn.Runtime.OutOfRaise ε] → LeanIn.Runtime.PinnedConn → (LeanIn.Async.CompletionOf ε α → LeanIn.Async.AbortDestination → IO Unit) → ((Unit → IO Unit) → (ε → IO Unit) → LeanIn.Async.AbortDestination → IO Unit) → (Except ε α → LeanIn.Task.Ctx → IO Unit) → LeanIn.Async.AbortDestination → LeanIn.Task.Ctx → IO Unit
mb-helper|name=LeanIn.Task.Async.finallyWith|status=present|visibility=public|kind=defn
mb-helper-type|name=LeanIn.Task.Async.finallyWith|{α : Type} → LeanIn.Task.Async α → ((Except IO.Error Unit → IO Unit) → LeanIn.Task.Ctx → LeanIn.Task.Cancel → IO Unit) → optParam (Option (α → IO.Error → α)) none → LeanIn.Task.Async α
mb-helper|name=LeanIn.Task.Async.«finally»|status=present|visibility=public|kind=defn|factoring=finallyWith
EOF
}

mb2_dump_canonical() {
  cat <<'EOF'
def MbDump.finHost.step : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → MbDump.finHost.St → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c __asyncLocal st => pure ()
def MbDump.finHost.runWithAbort : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → Async.AbortDestination → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c __asyncLocal alpha unused beta rec push __asyncDone __asyncAbort =>
  Async.finallyDirect
    (fun __asyncBodyDone __asyncBodyAbort => MbDump.finHost.step c __asyncLocal (MbDump.finHost.St.s0 alpha unused beta rec push __asyncBodyDone __asyncBodyAbort))
    (fun __asyncFinDone __asyncFinFail __asyncFinAbort => MbDump.finHost.finally.run c __asyncLocal alpha beta rec push __asyncFinDone __asyncFinFail __asyncFinAbort)
    __asyncDone __asyncAbort
def MbDump.finHost.run : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c alpha unused beta rec push __asyncDone =>
  MbDump.finHost.runWithAbort c { } alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped
def MbDump.finHost.spawnWithAbort : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → (Task.Item → BaseIO Unit) → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.AbortDestination → IO (Runtime.RawCell (Except MbDump.MbError Nat)) :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] push c __asyncLocal alpha unused beta rec push_1 __asyncAbort => do
  let cell ← Runtime.RawCell.new
  push_1 (Task.Item.ofAction (MbDump.finHost.runWithAbort c __asyncLocal alpha unused beta rec push_1 { done := fun v => cell.resolve (Except.ok v), fail := fun e => cell.resolve (Except.error e) } __asyncAbort))
  pure cell
def MbDump.finHost.spawnAwaitWithAbort : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → (Task.Item → BaseIO Unit) → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → Async.AbortDestination → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] push c __asyncLocal alpha unused beta rec push_1 __asyncDone __asyncAbort =>
  push_1 (Task.Item.ofAction (MbDump.finHost.runWithAbort c __asyncLocal alpha unused beta rec push_1 __asyncDone __asyncAbort))
def MbDump.finHost.spawn : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → (Task.Item → BaseIO Unit) → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → IO (Runtime.RawCell (Except MbDump.MbError Nat)) :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] push c alpha unused beta rec push_1 =>
  MbDump.finHost.spawnWithAbort push_1 c { } alpha unused beta rec push_1 Async.AbortDestination.unscoped
def MbDump.finHost.spawnAwait : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → (Task.Item → BaseIO Unit) → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] push c alpha unused beta rec push_1 __asyncDone =>
  MbDump.finHost.spawnAwaitWithAbort push_1 c { } alpha unused beta rec push_1 __asyncDone Async.AbortDestination.unscoped
def MbDump.finHost : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Task.EAsync MbDump.MbError Nat :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c alpha unused beta rec push =>
  { step := fun k ctx => Async.finallyEntry (fun __asyncBodyDone __asyncBodyAbort => MbDump.finHost.step c ctx.local (MbDump.finHost.St.s0 alpha unused beta rec push __asyncBodyDone __asyncBodyAbort)) (fun __asyncFinDone __asyncFinFail __asyncFinAbort => MbDump.finHost.finally.run c ctx.local alpha beta rec push __asyncFinDone __asyncFinFail __asyncFinAbort) k Async.AbortDestination.unscoped ctx }
def MbDump.pinHost : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Runtime.PinnedConn → Nat → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Task.EAsync MbDump.MbError Nat :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c alpha rec push =>
  { step := fun k ctx => Async.finallyEntryPinned c (fun __asyncBodyDone __asyncBodyAbort => MbDump.pinHost.step c ctx.local (MbDump.pinHost.St.s0 alpha rec push __asyncBodyDone __asyncBodyAbort)) (fun __asyncFinDone __asyncFinFail __asyncFinAbort => MbDump.pinHost.finally.run c ctx.local alpha rec push __asyncFinDone __asyncFinFail __asyncFinAbort) k Async.AbortDestination.unscoped ctx }
inductive MbDump.plainHost.St : Type
number of parameters: 0
constructors:
MbDump.plainHost.St.s0 : Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → Async.AbortDestination → MbDump.plainHost.St
def MbDump.plainHost.step : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → MbDump.plainHost.St → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c __asyncLocal st => pure ()
def MbDump.plainHost.run : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c alpha unused beta rec push __asyncDone =>
  MbDump.plainHost.step c { } (MbDump.plainHost.St.s0 alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped)
def MbDump.plainHost.runWithAbort : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → Async.AbortDestination → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c __asyncLocal alpha unused beta rec push __asyncDone __asyncAbort =>
  MbDump.plainHost.step c __asyncLocal (MbDump.plainHost.St.s0 alpha unused beta rec push __asyncDone __asyncAbort)
def MbDump.plainHost.spawnWithAbort : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → (Task.Item → BaseIO Unit) → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.AbortDestination → IO (Runtime.RawCell (Except MbDump.MbError Nat)) :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] push c __asyncLocal alpha unused beta rec push_1 __asyncAbort => do
  let cell ← Runtime.RawCell.new
  push_1 (Task.Item.ofAction (MbDump.plainHost.runWithAbort c __asyncLocal alpha unused beta rec push_1 { done := fun v => cell.resolve (Except.ok v), fail := fun e => cell.resolve (Except.error e) } __asyncAbort))
  pure cell
def MbDump.plainHost.spawnAwaitWithAbort : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → (Task.Item → BaseIO Unit) → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → Async.AbortDestination → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] push c __asyncLocal alpha unused beta rec push_1 __asyncDone __asyncAbort =>
  push_1 (Task.Item.ofAction (MbDump.plainHost.runWithAbort c __asyncLocal alpha unused beta rec push_1 __asyncDone __asyncAbort))
def MbDump.plainHost.spawn : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → (Task.Item → BaseIO Unit) → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → IO (Runtime.RawCell (Except MbDump.MbError Nat)) :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] push c alpha unused beta rec push_1 =>
  MbDump.plainHost.spawnWithAbort push_1 c { } alpha unused beta rec push_1 Async.AbortDestination.unscoped
def MbDump.plainHost.spawnAwait : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → (Task.Item → BaseIO Unit) → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → IO Unit :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] push c alpha unused beta rec push_1 __asyncDone =>
  MbDump.plainHost.spawnAwaitWithAbort push_1 c { } alpha unused beta rec push_1 __asyncDone Async.AbortDestination.unscoped
def MbDump.plainHost : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Task.EAsync MbDump.MbError Nat :=
fun [Runtime.IntoRaise MbDump.MbError] [Runtime.OutOfRaise MbDump.MbError] c alpha unused beta rec push =>
  { step := fun k ctx => MbDump.plainHost.runWithAbort c ctx.local alpha unused beta rec push { done := fun v => k (Except.ok v) ctx, fail := fun e => k (Except.error e) ctx } Async.AbortDestination.unscoped }
EOF
}

mb2_helper_ok() {
  local out="$1" name="$2" expected_ty line ty
  printf '%s\n' "$out" | grep -Fxq "mb-helper|name=${name}|status=present|visibility=public|kind=defn" || return 1
  line="$(printf '%s\n' "$out" | grep -F "mb-helper-type|name=${name}|" | head -n 1 || true)"
  [ -n "$line" ] || return 1
  ty="${line#mb-helper-type|name=${name}|}"
  ty="$(mb_flat "$(mb_norm "$ty")")"
  case "$name" in
    LeanIn.Async.finallyDirect)
      expected_ty='{ε α : Type} → (Async.CompletionOf ε α → Async.AbortDestination → IO Unit) → ((Unit → IO Unit) → (ε → IO Unit) → Async.AbortDestination → IO Unit) → Async.CompletionOf ε α → Async.AbortDestination → IO Unit' ;;
    LeanIn.Async.finallyEntry)
      expected_ty='{ε α : Type} → [Runtime.IntoRaise ε] → [Runtime.OutOfRaise ε] → (Async.CompletionOf ε α → Async.AbortDestination → IO Unit) → ((Unit → IO Unit) → (ε → IO Unit) → Async.AbortDestination → IO Unit) → (Except ε α → Task.Ctx → IO Unit) → Async.AbortDestination → Task.Ctx → IO Unit' ;;
    LeanIn.Async.finallyEntryPinned)
      expected_ty='{ε α : Type} → [Runtime.IntoRaise ε] → [Runtime.OutOfRaise ε] → Runtime.PinnedConn → (Async.CompletionOf ε α → Async.AbortDestination → IO Unit) → ((Unit → IO Unit) → (ε → IO Unit) → Async.AbortDestination → IO Unit) → (Except ε α → Task.Ctx → IO Unit) → Async.AbortDestination → Task.Ctx → IO Unit' ;;
    LeanIn.Task.Async.finallyWith)
      expected_ty='{α : Type} → Task.Async α → ((Except IO.Error Unit → IO Unit) → Task.Ctx → Task.Cancel → IO Unit) → optParam (Option (α → IO.Error → α)) none → Task.Async α' ;;
    *) return 1 ;;
  esac
  [ "$ty" = "$expected_ty" ] || return 1
  if [ "$name" = "LeanIn.Async.finallyDirect" ] || [ "$name" = "LeanIn.Async.finallyEntry" ] || [ "$name" = "LeanIn.Async.finallyEntryPinned" ] || [ "$name" = "LeanIn.Task.Async.finallyWith" ]; then
    return 0
  fi
  return 1
}

mb2_helper_report_ok() {
  local out="$1"
  mb2_helper_ok "$out" LeanIn.Async.finallyDirect || return 1
  mb2_helper_ok "$out" LeanIn.Async.finallyEntry || return 1
  mb2_helper_ok "$out" LeanIn.Async.finallyEntryPinned || return 1
  mb2_helper_ok "$out" LeanIn.Task.Async.finallyWith || return 1
  printf '%s\n' "$out" | grep -Fxq 'mb-helper|name=LeanIn.Task.Async.«finally»|status=present|visibility=public|kind=defn|factoring=finallyWith'
}

mb2_dump_ok() {
  local dump="$1"
  local fin_step fin_rwa fin_run fin_swa fin_sawa fin_spawn fin_spawna fin_entry pin_entry
  local plain_all plain_st plain_step plain_run plain_rwa plain_swa plain_sawa plain_entry
  fin_step="$(mb_block '^(private )?(def|partial def) MbDump[.]finHost[.]step([ ]|$)' "$dump")"
  fin_rwa="$(mb_block '^(private )?def MbDump[.]finHost[.]runWithAbort([ ]|$)' "$dump")"
  fin_run="$(mb_block '^(private )?def MbDump[.]finHost[.]run([ ]|$)' "$dump")"
  fin_swa="$(mb_block '^(private )?def MbDump[.]finHost[.]spawnWithAbort([ ]|$)' "$dump")"
  fin_sawa="$(mb_block '^(private )?def MbDump[.]finHost[.]spawnAwaitWithAbort([ ]|$)' "$dump")"
  fin_spawn="$(mb_block '^(private )?def MbDump[.]finHost[.]spawn([ ]|$)' "$dump")"
  fin_spawna="$(mb_block '^(private )?def MbDump[.]finHost[.]spawnAwait([ ]|$)' "$dump")"
  fin_entry="$(mb_block '^(private )?def MbDump[.]finHost([ ]|$)' "$dump")"
  pin_entry="$(mb_block '^(private )?def MbDump[.]pinHost([ ]|$)' "$dump")"
  [ -n "$fin_step" ] && [ -n "$fin_rwa" ] && [ -n "$fin_run" ] && [ -n "$fin_swa" ] &&
    [ -n "$fin_sawa" ] && [ -n "$fin_spawn" ] && [ -n "$fin_spawna" ] &&
    [ -n "$fin_entry" ] && [ -n "$pin_entry" ] || return 1

  local fin_step_flat fin_rwa_flat fin_run_flat fin_swa_flat fin_sawa_flat fin_spawn_flat
  local fin_spawna_flat fin_entry_flat pin_entry_flat
  fin_step_flat="$(mb_flat "$(mb_norm "$fin_step")")"
  fin_rwa_flat="$(mb_flat "$(mb_norm "$fin_rwa")")"
  fin_run_flat="$(mb_flat "$(mb_norm "$fin_run")")"
  fin_swa_flat="$(mb_flat "$(mb_norm "$fin_swa")")"
  fin_sawa_flat="$(mb_flat "$(mb_norm "$fin_sawa")")"
  fin_spawn_flat="$(mb_flat "$(mb_norm "$fin_spawn")")"
  fin_spawna_flat="$(mb_flat "$(mb_norm "$fin_spawna")")"
  fin_entry_flat="$(mb_flat "$(mb_norm "$fin_entry")")"
  pin_entry_flat="$(mb_flat "$(mb_norm "$pin_entry")")"

  case "$fin_entry_flat" in *"Async.finallyEntry ("*) ;; *) return 1 ;; esac
  case "$fin_entry_flat" in *"MbDump.finHost.step c ctx.local (MbDump.finHost.St.s0 alpha unused beta rec push __asyncBodyDone __asyncBodyAbort)"*) ;; *) return 1 ;; esac
  case "$fin_entry_flat" in *"MbDump.finHost.finally.run c ctx.local alpha beta rec push __asyncFinDone __asyncFinFail __asyncFinAbort"*) ;; *) return 1 ;; esac
  case "$fin_entry_flat" in *"Async.AbortDestination.unscoped"*) ;; *) return 1 ;; esac
  case "$fin_entry_flat" in *"finallyEntryPinned"*) return 1 ;; esac
  case "$fin_step_flat" in *"MbDump.finHost.finally.run"* | *"Async.finallyDirect"*) return 1 ;; esac

  case "$fin_rwa_flat" in
    *"Unit → Task.Local → Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → Async.AbortDestination → IO Unit :="*) ;;
    *) return 1 ;;
  esac
  case "$fin_rwa_flat" in *"Async.finallyDirect "* ) ;; *) return 1 ;; esac
  local -a args=()
  mapfile -t args < <(mb_call_args "$fin_rwa_flat" "Async.finallyDirect" || true)
  [ "${#args[@]}" -eq 4 ] || return 1
  [ "${args[2]}" = "__asyncDone" ] || return 1
  [ "${args[3]}" = "__asyncAbort" ] || return 1
  case "${args[0]}" in
    *"(fun __asyncBodyDone __asyncBodyAbort =>"*"MbDump.finHost.step c __asyncLocal (MbDump.finHost.St.s0 alpha unused beta rec push __asyncBodyDone __asyncBodyAbort)"*) ;;
    *) return 1 ;;
  esac
  case "${args[1]}" in
    *"(fun __asyncFinDone __asyncFinFail __asyncFinAbort =>"*"MbDump.finHost.finally.run c __asyncLocal alpha beta rec push __asyncFinDone __asyncFinFail __asyncFinAbort)"*) ;;
    *) return 1 ;;
  esac
  case "$fin_rwa_flat" in *"finallyEntry"*) return 1 ;; esac

  case "$fin_run_flat" in
    *"MbDump.finHost.runWithAbort c { } alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped"*) ;;
    *) return 1 ;;
  esac
  case "$fin_run_flat" in *"finallyDirect"* | *"finallyEntry"* | *"MbDump.finHost.finally.run"*) return 1 ;; esac

  case "$fin_swa_flat" in *"MbDump.finHost.runWithAbort c __asyncLocal alpha unused beta rec push_1"*) ;; *) return 1 ;; esac
  case "$fin_swa_flat" in *"cell.resolve (Except.ok v)"*"cell.resolve (Except.error e)"*"__asyncAbort"*) ;; *) return 1 ;; esac
  case "$fin_swa_flat" in *"finallyDirect"* | *"finallyEntry"* | *"MbDump.finHost.finally.run"*) return 1 ;; esac
  case "$fin_sawa_flat" in *"MbDump.finHost.runWithAbort c __asyncLocal alpha unused beta rec push_1 __asyncDone __asyncAbort"*) ;; *) return 1 ;; esac
  case "$fin_sawa_flat" in *"finallyDirect"* | *"finallyEntry"* | *"MbDump.finHost.finally.run"*) return 1 ;; esac

  case "$fin_spawn_flat" in
    *"MbDump.finHost.spawnWithAbort push_1 c { } alpha unused beta rec push_1 Async.AbortDestination.unscoped"*) ;;
    *) return 1 ;;
  esac
  case "$fin_spawna_flat" in
    *"MbDump.finHost.spawnAwaitWithAbort push_1 c { } alpha unused beta rec push_1 __asyncDone Async.AbortDestination.unscoped"*) ;;
    *) return 1 ;;
  esac

  case "$pin_entry_flat" in *"Async.finallyEntryPinned c "*) ;; *) return 1 ;; esac
  case "$pin_entry_flat" in *"Async.finallyEntry "*) return 1 ;; esac
  case "$pin_entry_flat" in *"Async.AbortDestination.unscoped"*) ;; *) return 1 ;; esac

  plain_all="$(mb_blocks_matching 'MbDump[.]plainHost' "$dump")"
  [ -n "$plain_all" ] || return 1
  if printf '%s\n' "$plain_all" | grep -Eq 'finallyDirect|finallyEntry|finallyEntryPinned|plainHost[.]finally|[.]finally[.]'; then
    return 1
  fi
  plain_st="$(mb_block '^(private )?inductive MbDump[.]plainHost[.]St([ ]|$)' "$dump")"
  plain_step="$(mb_block '^(private )?(def|partial def) MbDump[.]plainHost[.]step([ ]|$)' "$dump")"
  plain_run="$(mb_block '^(private )?def MbDump[.]plainHost[.]run([ ]|$)' "$dump")"
  plain_rwa="$(mb_block '^(private )?def MbDump[.]plainHost[.]runWithAbort([ ]|$)' "$dump")"
  plain_swa="$(mb_block '^(private )?def MbDump[.]plainHost[.]spawnWithAbort([ ]|$)' "$dump")"
  plain_sawa="$(mb_block '^(private )?def MbDump[.]plainHost[.]spawnAwaitWithAbort([ ]|$)' "$dump")"
  plain_entry="$(mb_block '^(private )?def MbDump[.]plainHost([ ]|$)' "$dump")"
  [ -n "$plain_st" ] && [ -n "$plain_step" ] && [ -n "$plain_run" ] && [ -n "$plain_rwa" ] &&
    [ -n "$plain_swa" ] && [ -n "$plain_sawa" ] && [ -n "$plain_entry" ] || return 1

  local plain_st_flat plain_step_flat plain_run_flat plain_rwa_flat plain_swa_flat plain_sawa_flat plain_entry_flat
  plain_st_flat="$(mb_flat "$(mb_norm "$plain_st")")"
  plain_step_flat="$(mb_flat "$(mb_norm "$plain_step")")"
  plain_run_flat="$(mb_flat "$(mb_norm "$plain_run")")"
  plain_rwa_flat="$(mb_flat "$(mb_norm "$plain_rwa")")"
  plain_swa_flat="$(mb_flat "$(mb_norm "$plain_swa")")"
  plain_sawa_flat="$(mb_flat "$(mb_norm "$plain_sawa")")"
  plain_entry_flat="$(mb_flat "$(mb_norm "$plain_entry")")"

  case "$plain_st_flat" in
    *"MbDump.plainHost.St.s0 : Nat → String → Bool → MbDump.MbRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf MbDump.MbError Nat → Async.AbortDestination → MbDump.plainHost.St"*) ;;
    *) return 1 ;;
  esac
  case "$plain_step_flat" in
    "def MbDump.plainHost.step : [Runtime.IntoRaise MbDump.MbError] → [Runtime.OutOfRaise MbDump.MbError] → Unit → Task.Local → MbDump.plainHost.St → IO Unit :="*) ;;
    *) return 1 ;;
  esac
  case "$plain_run_flat" in
    *"MbDump.plainHost.step c { } (MbDump.plainHost.St.s0 alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped)"*) ;;
    *) return 1 ;;
  esac
  case "$plain_run_flat" in *"runWithAbort"* | *"finally"*) return 1 ;; esac
  case "$plain_rwa_flat" in
    *"MbDump.plainHost.step c __asyncLocal (MbDump.plainHost.St.s0 alpha unused beta rec push __asyncDone __asyncAbort)"*) ;;
    *) return 1 ;;
  esac
  local plain_rwa_body="${plain_rwa_flat#*:= }"
  case "$plain_rwa_body" in *"runWithAbort"* | *"finally"*) return 1 ;; esac
  case "$plain_swa_flat" in *"MbDump.plainHost.runWithAbort c __asyncLocal alpha unused beta rec push_1"*) ;; *) return 1 ;; esac
  case "$plain_swa_flat" in *"cell.resolve (Except.ok v)"*"cell.resolve (Except.error e)"*"__asyncAbort"*) ;; *) return 1 ;; esac
  case "$plain_sawa_flat" in *"MbDump.plainHost.runWithAbort c __asyncLocal alpha unused beta rec push_1 __asyncDone __asyncAbort"*) ;; *) return 1 ;; esac
  case "$plain_entry_flat" in
    *"MbDump.plainHost.runWithAbort c ctx.local alpha unused beta rec push { done :="*"fail :="*) ;;
    *) return 1 ;;
  esac
  case "$plain_entry_flat" in *"Task.EAsync MbDump.MbError Nat"*) ;; *) return 1 ;; esac
  return 0
}

mb2_detector_controls() {
  local good_dump good_helper near
  good_dump="$(mb2_dump_canonical)"
  good_helper="$(mb2_helper_canonical)"
  mb2_dump_ok "$good_dump" ||
    setup_error "MB2: the dump detector rejected a well-formed generated dump" \
      "the detector's own control, not the MB2 Then"
  mb2_helper_report_ok "$good_helper" ||
    setup_error "MB2: the helper detector rejected a well-formed helper report" \
      "the detector's own control, not the MB2 Then"

  near="${good_dump/MbDump.finHost.runWithAbort c { } alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped/MbDump.finHost.step c { } (MbDump.finHost.St.s0 alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped)}"
  if mb2_dump_ok "$near"; then
    setup_error "MB2: the dump detector accepted a finalizer host whose run bypasses runWithAbort" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_dump/Async.finallyDirect/Async.finallyOther}"
  if mb2_dump_ok "$near"; then
    setup_error "MB2: the dump detector accepted a runWithAbort not calling finallyDirect" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_dump/MbDump.finHost.finally.run c __asyncLocal alpha beta rec push/MbDump.finHost.other.run c __asyncLocal alpha beta rec push}"
  if mb2_dump_ok "$near"; then
    setup_error "MB2: the dump detector accepted a finalizer lambda pointing at the wrong family" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_dump/MbDump.finHost.finally.run c __asyncLocal alpha beta rec push/MbDump.finHost.finally.run c __asyncLocal beta alpha rec push}"
  if mb2_dump_ok "$near"; then
    setup_error "MB2: the dump detector accepted a finalizer lambda with the wrong capture order" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_dump/Async.finallyEntryPinned c/Async.finallyEntry c}"
  if mb2_dump_ok "$near"; then
    setup_error "MB2: the dump detector accepted a pinned host using finallyEntry instead of finallyEntryPinned" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_dump/Async.finallyEntry (/Async.finallyEntryPinned (}"
  if mb2_dump_ok "$near"; then
    setup_error "MB2: the dump detector accepted a non-pinned host using finallyEntryPinned" \
      "the detector's own control, not the MB2 Then"
  fi
  near="$(printf '%s\n' "$good_dump" | awk '/^def MbDump[.]plainHost[.]runWithAbort :/ { print "def MbDump.plainHost.finally.run : [Runtime.IntoRaise MbDump.MbError] -> IO Unit :="; print "fun _ => pure ()" } { print }')"
  if mb2_dump_ok "$near"; then
    setup_error "MB2: the dump detector accepted a plain host carrying a .finally family" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_dump/MbDump.plainHost.step c { } (MbDump.plainHost.St.s0 alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped)/MbDump.plainHost.runWithAbort c { } alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped}"
  if mb2_dump_ok "$near"; then
    setup_error "MB2: the dump detector accepted a plain host departing from the direct step shape" \
      "the detector's own control, not the MB2 Then"
  fi

  near="$(printf '%s\n' "$good_helper" | grep -v 'name=LeanIn.Async.finallyEntryPinned|status=')"
  if mb2_helper_report_ok "$near"; then
    setup_error "MB2: the helper detector accepted a missing helper" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_helper/name=LeanIn.Async.finallyDirect|status=present|visibility=public/name=LeanIn.Async.finallyDirect|status=present|visibility=private}"
  if mb2_helper_report_ok "$near"; then
    setup_error "MB2: the helper detector accepted a private helper" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_helper/LeanIn.Async.CompletionOf ε α → LeanIn.Async.AbortDestination → IO Unit) → ((Unit → IO Unit) → (ε → IO Unit) → LeanIn.Async.AbortDestination → IO Unit)/LeanIn.Async.AbortDestination → LeanIn.Async.CompletionOf ε α → IO Unit) → ((Unit → IO Unit) → (ε → IO Unit) → LeanIn.Async.AbortDestination → IO Unit)}"
  if mb2_helper_report_ok "$near"; then
    setup_error "MB2: the helper detector accepted a swapped parameter relation" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_helper/optParam (Option (α → IO.Error → α)) none → /}"
  if mb2_helper_report_ok "$near"; then
    setup_error "MB2: the helper detector accepted finallyWith without the optional ordinary-completion failure sink" \
      "the detector's own control, not the MB2 Then"
  fi
  near="${good_helper/factoring=finallyWith/factoring=none}"
  if mb2_helper_report_ok "$near"; then
    setup_error "MB2: the helper detector accepted a task-layer finally value not referencing finallyWith" \
      "the detector's own control, not the MB2 Then"
  fi
  printf 'MB2 control: the dump/helper detectors accepted well-formed reports and rejected a run bypassing runWithAbort, a runWithAbort not calling finallyDirect, wrong finalizer family/capture order, pinned/non-pinned helper mixups, a plain host carrying .finally or departing direct shape, missing/private helpers, a swapped parameter relation, finallyWith without the optional failure sink and factoring=none\n'
}

check_mb2() {
  local status=0 dump_out="" helper_out=""
  mb2_detector_controls
  build_library MB2

  run_lean_probe "$tmp/MB2.dump" tests/machine-bracket/mb-dump.lean || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB2 Then: the tracked dump module did not elaborate" \
      "$(tail -n 60 "$tmp/MB2.dump")"
  fi
  dump_out="$(cat "$tmp/MB2.dump")"
  if ! mb2_dump_ok "$dump_out"; then
    then_failed "MB2 Then: the generated host declarations do not carry the finalizerDirect/finallyEntry/finallyEntryPinned wiring and unchanged plain-host shape" \
      "generated declaration dump:" "$(tail -n 120 "$tmp/MB2.dump")"
  fi

  status=0
  run_lean_probe "$tmp/MB2.helper" tests/machine-bracket/mb-helper.lean || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB2 Then: the helper probe did not elaborate" \
      "$(tail -n 60 "$tmp/MB2.helper")"
  fi
  helper_out="$(cat "$tmp/MB2.helper")"
  if ! mb2_helper_report_ok "$helper_out"; then
    then_failed "MB2 Then: the helper report does not bind finallyDirect/finallyEntry/finallyEntryPinned/finallyWith as public definitions with their declared parameter relations and Async.«finally» referencing finallyWith" \
      "helper output:" "$helper_out"
  fi
  printf 'MB2 ok: finHost runWithAbort wraps body/finalizer through finallyDirect, run calls runWithAbort, spawn variants call it, entry calls finallyEntry, pinHost entry calls finallyEntryPinned, plainHost has no finalizer family and keeps the direct shape, and the four helpers are public with their declared relations and Async.«finally» references finallyWith\n'
}

# --- MB3 ---------------------------------------------------------------------

mb3_duplicate_ok() {
  local status="$1" flat="$2"
  [ "$status" -ne 0 ] || return 1
  local good='error: async: duplicate finalizer in `async def` `MbRefuse.dupHost` — an `async def` may declare at most one top-level `finally` item'
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mb3_nested_ok() {
  local status="$1" flat="$2" host="$3"
  [ "$status" -ne 0 ] || return 1
  local good="error: async: nested \`finally\` in \`async def\` \`${host}\` — a \`finally\` declaration is a top-level item of the enclosing \`async def\` body; it cannot appear inside control flow, a callback or another finalizer"
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mb3_local_ok() {
  local status="$1" flat="$2"
  [ "$status" -ne 0 ] || return 1
  local good="error: async: finalizer in \`async def\` \`MbRefuse.localHost\` captures enclosing local \`localVal\` — a finalizer captures only the carried connection and the enclosing declaration's authored parameters"
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mb3_positive_family_ok() {
  local out="$1"
  local st step run
  st="$(mb_block '^(private )?inductive MbRefuse[.]positiveHost[.]finally[.]St([ ]|$)' "$out")"
  step="$(mb_block '^(private )?(def|partial def) MbRefuse[.]positiveHost[.]finally[.]step([ ]|$)' "$out")"
  run="$(mb_block '^(private )?def MbRefuse[.]positiveHost[.]finally[.]run([ ]|$)' "$out")"
  [ -n "$st" ] && [ -n "$step" ] && [ -n "$run" ] || return 1
  case "$(mb_flat "$(mb_norm "$st")")" in
    *"MbRefuse.positiveHost.finally.St.s0"*) ;;
    *) return 1 ;;
  esac
  return 0
}

mb3_detector_controls() {
  local good_dup good_nested good_local good_family near
  good_dup='error: async: duplicate finalizer in `async def` `MbRefuse.dupHost` — an `async def` may declare at most one top-level `finally` item'
  good_nested='error: async: nested `finally` in `async def` `MbRefuse.nestedHost` — a `finally` declaration is a top-level item of the enclosing `async def` body; it cannot appear inside control flow, a callback or another finalizer'
  good_local='error: async: finalizer in `async def` `MbRefuse.localHost` captures enclosing local `localVal` — a finalizer captures only the carried connection and the enclosing declaration'\''s authored parameters'
  mb3_duplicate_ok 1 "$good_dup" ||
    setup_error "MB3: the duplicate-finalizer detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MB3 Then"
  for near in \
    'error: async: duplicate finalizer in `async def` `MbRefuse.other` — an `async def` may declare at most one top-level `finally` item' \
    'error: async: duplicate finalizer in `async def` `MbRefuse.dupHost`' \
    'duplicate finalizer MbRefuse.dupHost top-level finally'; do
    if mb3_duplicate_ok 1 "$near"; then
      setup_error "MB3: the duplicate-finalizer detector accepted a near miss" \
        "diagnostic: [$near]" "the detector's own control, not the MB3 Then"
    fi
  done
  if mb3_duplicate_ok 0 "$good_dup"; then
    setup_error "MB3: the duplicate-finalizer detector accepted a refusal probe that exited 0" \
      "the detector's own control, not the MB3 Then"
  fi
  mb3_nested_ok 1 "$good_nested" MbRefuse.nestedHost ||
    setup_error "MB3: the nested-finalizer detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MB3 Then"
  for near in \
    'error: async: nested `finally` in `async def` `MbRefuse.other` — a `finally` declaration is a top-level item of the enclosing `async def` body; it cannot appear inside control flow, a callback or another finalizer' \
    'error: async: nested `finally` in `async def` `MbRefuse.nestedHost`' \
    'nested finally MbRefuse.nestedHost top-level item'; do
    if mb3_nested_ok 1 "$near" MbRefuse.nestedHost; then
      setup_error "MB3: the nested-finalizer detector accepted a near miss" \
        "diagnostic: [$near]" "the detector's own control, not the MB3 Then"
    fi
  done
  if mb3_nested_ok 0 "$good_nested" MbRefuse.nestedHost; then
    setup_error "MB3: the nested-finalizer detector accepted a refusal probe that exited 0" \
      "the detector's own control, not the MB3 Then"
  fi
  mb3_local_ok 1 "$good_local" ||
    setup_error "MB3: the local-capture detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MB3 Then"
  for near in \
    "error: async: finalizer in \`async def\` \`MbRefuse.other\` captures enclosing local \`localVal\` — a finalizer captures only the carried connection and the enclosing declaration's authored parameters" \
    "error: async: finalizer in \`async def\` \`MbRefuse.localHost\` captures enclosing local \`otherVal\` — a finalizer captures only the carried connection and the enclosing declaration's authored parameters" \
    "error: async: finalizer in \`async def\` \`MbRefuse.localHost\` captures enclosing local \`localVal\`"; do
    if mb3_local_ok 1 "$near"; then
      setup_error "MB3: the local-capture detector accepted a near miss" \
        "diagnostic: [$near]" "the detector's own control, not the MB3 Then"
    fi
  done
  if mb3_local_ok 0 "$good_local"; then
    setup_error "MB3: the local-capture detector accepted a refusal probe that exited 0" \
      "the detector's own control, not the MB3 Then"
  fi

  good_family="$(cat <<'EOF'
inductive MbRefuse.positiveHost.finally.St : Type
number of parameters: 0
constructors:
MbRefuse.positiveHost.finally.St.s0 : (Unit → IO Unit) → (MbRefuse.MbError → IO Unit) → Async.AbortDestination → MbRefuse.positiveHost.finally.St
def MbRefuse.positiveHost.finally.step : [Runtime.IntoRaise MbRefuse.MbError] → [Runtime.OutOfRaise MbRefuse.MbError] → Unit → MbRefuse.positiveHost.finally.St → IO Unit :=
fun _ _ c st => match st with | .s0 __asyncDone _ _ => __asyncDone ()
def MbRefuse.positiveHost.finally.run : [Runtime.IntoRaise MbRefuse.MbError] → [Runtime.OutOfRaise MbRefuse.MbError] → Unit → (Unit → IO Unit) → (MbRefuse.MbError → IO Unit) → Async.AbortDestination → IO Unit :=
fun _ _ c __asyncDone __asyncFail __asyncAbort => MbRefuse.positiveHost.finally.step c (MbRefuse.positiveHost.finally.St.s0 __asyncDone __asyncFail __asyncAbort)
EOF
)"
  mb3_positive_family_ok "$good_family" ||
    setup_error "MB3: the positive family detector rejected a well-formed family" \
      "the detector's own control, not the MB3 Then"
  near="$(printf '%s\n' "$good_family" | grep -v 'finally.run')"
  if mb3_positive_family_ok "$near"; then
    setup_error "MB3: the positive family detector accepted a family missing its run declaration" \
      "the detector's own control, not the MB3 Then"
  fi
  printf 'MB3 control: the duplicate, nested and local-capture refusal detectors accepted well-formed diagnostics and rejected wrong host/local names, truncated or different-class text and exit-0 refusals; the positive family detector accepted a well-formed family and rejected a missing run declaration\n'
}

check_mb3() {
  local status=0 out="" flat=""
  mb3_detector_controls
  build_library MB3

  local label probe detector host
  for spec in \
    "duplicate mb-duplicate.lean mb3_duplicate_ok" \
    "nested-control mb-nested-control.lean mb3_nested_host" \
    "nested-callback mb-nested-callback.lean mb3_nested_cb" \
    "nested-finalizer mb-nested-finalizer.lean mb3_nested_fin" \
    "local-capture mb-local-capture.lean mb3_local_ok"; do
    set -- $spec
    label="$1" probe="$2" detector="$3"
    status=0
    run_lean_probe "$tmp/MB3-$label.out" "tests/machine-bracket/$probe" || status=$?
    out="$(cat "$tmp/MB3-$label.out")"
    flat="$(mb_flat "$out")"
    case "$detector" in
      mb3_duplicate_ok)
        mb3_duplicate_ok "$status" "$flat" || then_failed "MB3 Then: $probe does not carry the named duplicate-finalizer relation for MbRefuse.dupHost" \
          "exit: $status" "diagnostic output: $(tail -n 40 "$tmp/MB3-$label.out")" ;;
      mb3_nested_host)
        mb3_nested_ok "$status" "$flat" MbRefuse.nestedHost || then_failed "MB3 Then: $probe does not carry the named nested-finalizer relation for MbRefuse.nestedHost" \
          "exit: $status" "diagnostic output: $(tail -n 40 "$tmp/MB3-$label.out")" ;;
      mb3_nested_cb)
        mb3_nested_ok "$status" "$flat" MbRefuse.cbNestedHost || then_failed "MB3 Then: $probe does not carry the named nested-finalizer relation for MbRefuse.cbNestedHost" \
          "exit: $status" "diagnostic output: $(tail -n 40 "$tmp/MB3-$label.out")" ;;
      mb3_nested_fin)
        mb3_nested_ok "$status" "$flat" MbRefuse.finNestedHost || then_failed "MB3 Then: $probe does not carry the named nested-finalizer relation for MbRefuse.finNestedHost" \
          "exit: $status" "diagnostic output: $(tail -n 40 "$tmp/MB3-$label.out")" ;;
      mb3_local_ok)
        mb3_local_ok "$status" "$flat" || then_failed "MB3 Then: $probe does not carry the named local-capture relation for MbRefuse.localHost and localVal" \
          "exit: $status" "diagnostic output: $(tail -n 40 "$tmp/MB3-$label.out")" ;;
    esac
  done

  status=0
  run_lean_probe "$tmp/MB3-positive.out" tests/machine-bracket/mb-positive.lean || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB3 Then: the positive-control probe did not elaborate (exit $status)" \
      "$(tail -n 60 "$tmp/MB3-positive.out")"
  fi
  if ! mb3_positive_family_ok "$(cat "$tmp/MB3-positive.out")"; then
    then_failed "MB3 Then: mb-positive.lean elaborated but did not emit the positiveHost finally family" \
      "$(tail -n 60 "$tmp/MB3-positive.out")"
  fi
  printf 'MB3 ok: duplicate, control-nested, callback-nested, finalizer-nested and local-capture declarations are refused with their named host/local diagnostics, and mb-positive.lean elaborates and emits its finally family\n'
}

# --- MB4 ---------------------------------------------------------------------

mb4_cb_in_fin_ok() {
  local status="$1" flat="$2"
  [ "$status" -ne 0 ] || return 1
  local good='error: async: callback `inner` cannot be declared inside the `finally` of `async def` `MbRefuse.cbInFinHost` — a finalizer cannot declare callbacks; declare `callback inner` at the enclosing body'\''s top level'
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mb4_invoke_ok() {
  local status="$1" flat="$2"
  [ "$status" -ne 0 ] || return 1
  local good='error: async: finalizer in `async def` `MbRefuse.invokeHost` cannot invoke callback `work` — a finalizer compiles to its own machine family and does not invoke enclosing callbacks'
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mb4_cross_raise_ok() {
  local status="$1" flat="$2"
  [ "$status" -ne 0 ] || return 1
  local good='error: async: finalizer in `async def` `MbRefuse.crossHost` awaits machine `MbRefuse.otherCallee.run` with a different raise type: the enclosing declaration raises `MbRefuse.MbError` while the callee raises `MbRefuse.MbOtherError` — a finalizer shares the enclosing machine family'\''s raise type and a differing raise type is refused'
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mb4_same_raise_ok() {
  local out="$1"
  local st step run
  st="$(mb_block '^(private )?inductive MbRefuse[.]sameHost[.]finally[.]St([ ]|$)' "$out")"
  step="$(mb_block '^(private )?(def|partial def) MbRefuse[.]sameHost[.]finally[.]step([ ]|$)' "$out")"
  run="$(mb_block '^(private )?def MbRefuse[.]sameHost[.]finally[.]run([ ]|$)' "$out")"
  [ -n "$st" ] && [ -n "$step" ] && [ -n "$run" ] || return 1
  return 0
}

mb4_detector_controls() {
  local good_cb good_inv good_cross good_same near
  good_cb='error: async: callback `inner` cannot be declared inside the `finally` of `async def` `MbRefuse.cbInFinHost` — a finalizer cannot declare callbacks; declare `callback inner` at the enclosing body'\''s top level'
  good_inv='error: async: finalizer in `async def` `MbRefuse.invokeHost` cannot invoke callback `work` — a finalizer compiles to its own machine family and does not invoke enclosing callbacks'
  good_cross='error: async: finalizer in `async def` `MbRefuse.crossHost` awaits machine `MbRefuse.otherCallee.run` with a different raise type: the enclosing declaration raises `MbRefuse.MbError` while the callee raises `MbRefuse.MbOtherError` — a finalizer shares the enclosing machine family'\''s raise type and a differing raise type is refused'

  mb4_cb_in_fin_ok 1 "$good_cb" ||
    setup_error "MB4: the callback-in-finalizer detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MB4 Then"
  for near in \
    'error: async: callback `other` cannot be declared inside the `finally` of `async def` `MbRefuse.cbInFinHost` — a finalizer cannot declare callbacks; declare `callback other` at the enclosing body'\''s top level' \
    'error: async: callback `inner` cannot be declared inside the `finally` of `async def` `MbRefuse.other` — a finalizer cannot declare callbacks; declare `callback inner` at the enclosing body'\''s top level' \
    'error: async: callback `inner` cannot be declared inside the `finally` of `async def` `MbRefuse.cbInFinHost`'; do
    if mb4_cb_in_fin_ok 1 "$near"; then
      setup_error "MB4: the callback-in-finalizer detector accepted a near miss" \
        "diagnostic: [$near]" "the detector's own control, not the MB4 Then"
    fi
  done
  if mb4_cb_in_fin_ok 0 "$good_cb"; then
    setup_error "MB4: the callback-in-finalizer detector accepted a refusal probe that exited 0" \
      "the detector's own control, not the MB4 Then"
  fi

  mb4_invoke_ok 1 "$good_inv" ||
    setup_error "MB4: the invoke-callback detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MB4 Then"
  for near in \
    'error: async: finalizer in `async def` `MbRefuse.invokeHost` cannot invoke callback `other` — a finalizer compiles to its own machine family and does not invoke enclosing callbacks' \
    'error: async: finalizer in `async def` `MbRefuse.other` cannot invoke callback `work` — a finalizer compiles to its own machine family and does not invoke enclosing callbacks' \
    'error: async: finalizer in `async def` `MbRefuse.invokeHost` cannot invoke callback `work`'; do
    if mb4_invoke_ok 1 "$near"; then
      setup_error "MB4: the invoke-callback detector accepted a near miss" \
        "diagnostic: [$near]" "the detector's own control, not the MB4 Then"
    fi
  done
  if mb4_invoke_ok 0 "$good_inv"; then
    setup_error "MB4: the invoke-callback detector accepted a refusal probe that exited 0" \
      "the detector's own control, not the MB4 Then"
  fi

  mb4_cross_raise_ok 1 "$good_cross" ||
    setup_error "MB4: the cross-raise detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MB4 Then"
  for near in \
    'error: async: finalizer in `async def` `MbRefuse.crossHost` awaits machine `MbRefuse.otherCallee.run` with a different raise type: the enclosing declaration raises `MbRefuse.MbOtherError` while the callee raises `MbRefuse.MbError` — a finalizer shares the enclosing machine family'\''s raise type and a differing raise type is refused' \
    'error: async: finalizer in `async def` `MbRefuse.crossHost` awaits machine `` with a different raise type: the enclosing declaration raises `MbRefuse.MbError` while the callee raises `MbRefuse.MbOtherError` — a finalizer shares the enclosing machine family'\''s raise type and a differing raise type is refused' \
    'error: async: finalizer in `async def` `MbRefuse.other` awaits machine `MbRefuse.otherCallee.run` with a different raise type: the enclosing declaration raises `MbRefuse.MbError` while the callee raises `MbRefuse.MbOtherError` — a finalizer shares the enclosing machine family'\''s raise type and a differing raise type is refused' \
    'error: async: finalizer in `async def` `MbRefuse.crossHost` awaits machine `MbRefuse.otherCallee.run` with a different raise type: the enclosing declaration raises `MbRefuse.MbError` while the callee raises `MbRefuse.MbOtherError`'; do
    if mb4_cross_raise_ok 1 "$near"; then
      setup_error "MB4: the cross-raise detector accepted a near miss" \
        "diagnostic: [$near]" "the detector's own control, not the MB4 Then"
    fi
  done
  if mb4_cross_raise_ok 0 "$good_cross"; then
    setup_error "MB4: the cross-raise detector accepted a refusal probe that exited 0" \
      "the detector's own control, not the MB4 Then"
  fi

  good_same="$(cat <<'EOF'
inductive MbRefuse.sameHost.finally.St : Type
number of parameters: 0
constructors:
MbRefuse.sameHost.finally.St.s0 : (Unit → IO Unit) → (MbRefuse.MbError → IO Unit) → Async.AbortDestination → MbRefuse.sameHost.finally.St
def MbRefuse.sameHost.finally.step : [Runtime.IntoRaise MbRefuse.MbError] → [Runtime.OutOfRaise MbRefuse.MbError] → Unit → MbRefuse.sameHost.finally.St → IO Unit :=
fun _ _ c st => pure ()
def MbRefuse.sameHost.finally.run : [Runtime.IntoRaise MbRefuse.MbError] → [Runtime.OutOfRaise MbRefuse.MbError] → Unit → (Unit → IO Unit) → (MbRefuse.MbError → IO Unit) → Async.AbortDestination → IO Unit :=
fun _ _ c __asyncDone __asyncFail __asyncAbort => pure ()
EOF
)"
  mb4_same_raise_ok "$good_same" ||
    setup_error "MB4: the same-family control detector rejected a well-formed family" \
      "the detector's own control, not the MB4 Then"
  near="$(printf '%s\n' "$good_same" | grep -v 'finally.run')"
  if mb4_same_raise_ok "$near"; then
    setup_error "MB4: the same-family control detector accepted a family missing its run declaration" \
      "the detector's own control, not the MB4 Then"
  fi
  printf 'MB4 control: the callback-in-finalizer, invoke-callback and cross-raise refusal detectors accepted well-formed diagnostics and rejected wrong names, missing callee, swapped raise types, truncated text and exit-0 refusals; the same-family control detector accepted a well-formed family and rejected a missing run declaration\n'
}

check_mb4() {
  local status=0 out="" flat=""
  mb4_detector_controls
  build_library MB4

  local label probe detector
  for spec in \
    "callback-in-finalizer mb-callback-in-finalizer.lean mb4_cb_in_fin_ok" \
    "invoke-callback-in-finalizer mb-invoke-callback-in-finalizer.lean mb4_invoke_ok" \
    "cross-raise mb-cross-raise.lean mb4_cross_raise_ok"; do
    set -- $spec
    label="$1" probe="$2" detector="$3"
    status=0
    run_lean_probe "$tmp/MB4-$label.out" "tests/machine-bracket/$probe" || status=$?
    out="$(cat "$tmp/MB4-$label.out")"
    flat="$(mb_flat "$out")"
    if ! "$detector" "$status" "$flat"; then
      then_failed "MB4 Then: $probe does not carry the named $label relation" \
        "exit: $status" "diagnostic output: $(tail -n 40 "$tmp/MB4-$label.out")"
    fi
  done

  status=0
  run_lean_probe "$tmp/MB4-same-raise.out" tests/machine-bracket/mb-same-raise.lean || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB4 Then: the same-family control mb-same-raise.lean did not elaborate (exit $status)" \
      "$(tail -n 60 "$tmp/MB4-same-raise.out")"
  fi
  if ! mb4_same_raise_ok "$(cat "$tmp/MB4-same-raise.out")"; then
    then_failed "MB4 Then: mb-same-raise.lean elaborated but did not emit the sameHost finally family" \
      "$(tail -n 60 "$tmp/MB4-same-raise.out")"
  fi
  printf 'MB4 ok: a callback declared in a finalizer, a finalizer invoking a callback and a finalizer awaiting a different raise family are refused with their named diagnostics, and the same-family control elaborates and emits its finally family\n'
}

# --- MB5–MB9 -----------------------------------------------------------------

check_mb5() {
  local expected="$tmp/MB5.expected"
  cat >"$expected" <<'EOF'
mcbracket-step|case=success|step=body-start|value=begin
mcbracket-step|case=success|step=body-effect|value=work
mcbracket-step|case=success|step=finalizer-start|value=run
mcbracket-step|case=success|step=finalizer-effect|value=clean
mcbracket-step|case=success|step=outcome|value=ok
mcbracket-summary|case=success|arms=5
EOF
  mb_pair_controls MB5 success 5 "$expected"
  mb_pair_check MB5 success 5 "$expected"
  printf 'MB5 ok: ordinary completion runs the finalizer after the body effect and before delivering the outcome, pairing byte-identically with the reference CPS trace with arms=5\n'
}

check_mb6() {
  local expected="$tmp/MB6.expected"
  cat >"$expected" <<'EOF'
mcbracket-step|case=body-raise|step=body-start|value=begin
mcbracket-step|case=body-raise|step=body-effect|value=work
mcbracket-step|case=body-raise|step=finalizer-start|value=run
mcbracket-step|case=body-raise|step=finalizer-effect|value=clean
mcbracket-step|case=body-raise|step=outcome|value=error:bodyRefused
mcbracket-summary|case=body-raise|arms=5
EOF
  mb_pair_controls MB6 body-raise 5 "$expected"
  mb_pair_check MB6 body-raise 5 "$expected"
  printf 'MB6 ok: a body typed failure runs the finalizer and delivers error:bodyRefused, pairing byte-identically with the reference CPS trace with arms=5\n'
}

check_mb7() {
  local expected="$tmp/MB7.expected"
  cat >"$expected" <<'EOF'
mcbracket-step|case=body-abort|step=body-start|value=begin
mcbracket-step|case=body-abort|step=body-effect|value=abort
mcbracket-step|case=body-abort|step=finalizer-start|value=run
mcbracket-step|case=body-abort|step=finalizer-effect|value=clean
mcbracket-step|case=body-abort|step=abort-observed|value=body-abort
mcbracket-step|case=body-abort|step=outcome|value=ok
mcbracket-summary|case=body-abort|arms=6
EOF
  mb_pair_controls MB7 body-abort 6 "$expected"
  mb_pair_check MB7 body-abort 6 "$expected"
  printf 'MB7 ok: a body transport abort runs the finalizer before the abort destination observes body-abort and delivers ok, pairing byte-identically with the reference CPS trace with arms=6\n'
}

check_mb8() {
  local expected="$tmp/MB8.expected"
  cat >"$expected" <<'EOF'
mcbracket-step|case=finalizer-failure|step=body-start|value=begin
mcbracket-step|case=finalizer-failure|step=body-effect|value=work
mcbracket-step|case=finalizer-failure|step=finalizer-start|value=run
mcbracket-step|case=finalizer-failure|step=finalizer-effect|value=teardown
mcbracket-step|case=finalizer-failure|step=outcome|value=error:teardownRefused
mcbracket-summary|case=finalizer-failure|arms=5
EOF
  mb_pair_controls MB8 finalizer-failure 5 "$expected"
  mb_pair_check MB8 finalizer-failure 5 "$expected"
  printf 'MB8 ok: a finalizer typed failure wins over body completion and delivers error:teardownRefused, pairing byte-identically with the reference CPS trace with arms=5\n'
}

check_mb9() {
  local expected="$tmp/MB9.expected"
  cat >"$expected" <<'EOF'
mcbracket-step|case=body-raise-finalizer-failure|step=body-start|value=begin
mcbracket-step|case=body-raise-finalizer-failure|step=body-effect|value=work
mcbracket-step|case=body-raise-finalizer-failure|step=finalizer-start|value=run
mcbracket-step|case=body-raise-finalizer-failure|step=finalizer-effect|value=teardown
mcbracket-step|case=body-raise-finalizer-failure|step=outcome|value=error:teardownRefused
mcbracket-summary|case=body-raise-finalizer-failure|arms=5
EOF
  mb_pair_controls MB9 body-raise-finalizer-failure 5 "$expected"
  mb_pair_check MB9 body-raise-finalizer-failure 5 "$expected"
  printf 'MB9 ok: body and finalizer typed failures deliver the finalizer failure error:teardownRefused, pairing byte-identically with the reference CPS trace with arms=5\n'
}

# --- MB10 --------------------------------------------------------------------

mb10_order_ok() {
  local file="$1" case_name="$2"
  local fs fe co
  fs="$(grep -n "^mcbracket-step|case=${case_name}|step=finalizer-start|value=run\$" "$file" | cut -d: -f1 || true)"
  fe="$(grep -n "^mcbracket-step|case=${case_name}|step=finalizer-effect|value=\(clean\|teardown\)\$" "$file" | cut -d: -f1 || true)"
  co="$(grep -n "^mcbracket-step|case=${case_name}|step=child-outcome|value=error:sessionRefused\$" "$file" | cut -d: -f1 || true)"
  [ -n "$fs" ] && [ -n "$fe" ] && [ -n "$co" ] || return 1
  [ "$(printf '%s\n' "$fs" | grep -c .)" -eq 1 ] || return 1
  [ "$(printf '%s\n' "$fe" | grep -c .)" -eq 1 ] || return 1
  [ "$(printf '%s\n' "$co" | grep -c .)" -eq 1 ] || return 1
  [ "$fs" -lt "$co" ] && [ "$fe" -lt "$co" ]
}

check_mb10() {
  local expected_cancel="$tmp/MB10-cancellation.expected"
  local expected_fail="$tmp/MB10-cancellation-finalizer-failure.expected"
  local near="$tmp/MB10-near.trace"
  cat >"$expected_cancel" <<'EOF'
mcbracket-step|case=cancellation|step=body-start|value=begin
mcbracket-step|case=cancellation|step=finalizer-start|value=run
mcbracket-step|case=cancellation|step=finalizer-effect|value=clean
mcbracket-step|case=cancellation|step=child-outcome|value=error:sessionRefused
mcbracket-step|case=cancellation|step=cleanup-outcome|value=ok
mcbracket-summary|case=cancellation|arms=5
EOF
  cat >"$expected_fail" <<'EOF'
mcbracket-step|case=cancellation-finalizer-failure|step=body-start|value=begin
mcbracket-step|case=cancellation-finalizer-failure|step=finalizer-start|value=run
mcbracket-step|case=cancellation-finalizer-failure|step=finalizer-effect|value=teardown
mcbracket-step|case=cancellation-finalizer-failure|step=child-outcome|value=error:sessionRefused
mcbracket-step|case=cancellation-finalizer-failure|step=cleanup-outcome|value=error:MbSessionError.teardownRefused
mcbracket-summary|case=cancellation-finalizer-failure|arms=5
EOF
  mb_pair_controls MB10 cancellation 5 "$expected_cancel"
  mb_pair_controls MB10 cancellation-finalizer-failure 5 "$expected_fail"

  mb10_order_ok "$expected_cancel" cancellation ||
    setup_error "MB10: the order detector rejected the well-formed cancellation transcript" \
      "the detector's own control, not the MB10 Then"
  mb10_order_ok "$expected_fail" cancellation-finalizer-failure ||
    setup_error "MB10: the order detector rejected the well-formed cancellation-finalizer-failure transcript" \
      "the detector's own control, not the MB10 Then"
  # Reordered: child-outcome before the finalizer arms.
  awk -v case_name="cancellation" '
    BEGIN { co = "mcbracket-step|case=" case_name "|step=child-outcome|value=error:sessionRefused" }
    /step=child-outcome/ { next }
    /step=finalizer-start/ && !placed { print co; placed = 1 }
    { print }
  ' "$expected_cancel" >"$near"
  if mb10_order_ok "$near" cancellation; then
    setup_error "MB10: the order detector accepted a reordered transcript with child-outcome before finalizer arms" \
      "the detector's own control, not the MB10 Then"
  fi
  if mb_transcript_ok "$expected_cancel" "$near" cancellation 5; then
    setup_error "MB10: the transcript detector accepted a reordered transcript" \
      "the detector's own control, not the MB10 Then"
  fi
  # Duplicate finalizer arms.
  awk -v n="$(wc -l <"$expected_cancel" | tr -d '[:space:]')" '
    NR == n { print "mcbracket-step|case=cancellation|step=finalizer-start|value=run"; print "mcbracket-step|case=cancellation|step=finalizer-effect|value=clean" }
    { print }
  ' "$expected_cancel" >"$near"
  if mb_transcript_ok "$expected_cancel" "$near" cancellation 5; then
    setup_error "MB10: the transcript detector accepted duplicate finalizer arms" \
      "the detector's own control, not the MB10 Then"
  fi
  # cleanup-outcome ok in the failing-finalizer case.
  sed 's/step=cleanup-outcome|value=error:MbSessionError.teardownRefused/step=cleanup-outcome|value=ok/' "$expected_fail" >"$near"
  if mb_transcript_ok "$expected_fail" "$near" cancellation-finalizer-failure 5; then
    setup_error "MB10: the transcript detector accepted cleanup-outcome=ok in the failing-finalizer case" \
      "the detector's own control, not the MB10 Then"
  fi
  sed 's/step=child-outcome|value=error:sessionRefused/step=child-outcome|value=ok/' "$expected_cancel" >"$near"
  if mb_transcript_ok "$expected_cancel" "$near" cancellation 5; then
    setup_error "MB10: the transcript detector accepted child-outcome=ok" \
      "the detector's own control, not the MB10 Then"
  fi

  mb_pair_check MB10 cancellation 5 "$expected_cancel"
  mb_pair_check MB10 cancellation-finalizer-failure 5 "$expected_fail"
  printf 'MB10 ok: cancellation after registration runs the finalizer once before settlement, preserves error:sessionRefused on the child cell, and publishes ok or error:MbSessionError.teardownRefused on the cleanup-result channel, pairing byte-identically with the reference CPS traces with arms=5 each\n'
}

# --- MB11 --------------------------------------------------------------------

mb11_close_tail_ok() {
  local expected="$1" candidate="$2"
  mb_transcript_ok "$expected" "$candidate" close-tail 5 || return 1
  if grep -q 'step=catch-fired' "$candidate"; then
    return 1
  fi
  local start effect findex
  findex="$(grep -n '^mcbracket-step|case=close-tail|step=finalizer-start|value=run$' "$candidate" | cut -d: -f1 || true)"
  start="$(grep -n '^mcbracket-step|case=close-tail|step=body-start|value=begin$' "$candidate" | cut -d: -f1 || true)"
  effect="$(grep -n '^mcbracket-step|case=close-tail|step=body-effect|value=work$' "$candidate" | cut -d: -f1 || true)"
  [ -n "$start" ] && [ -n "$effect" ] && [ -n "$findex" ] || return 1
  [ "$start" -lt "$findex" ] && [ "$effect" -lt "$findex" ]
}

mb11_marker_present() {
  grep -q 'step=catch-fired|value=yes' "$1"
}

check_mb11() {
  local expected="$tmp/MB11.expected" near="$tmp/MB11-near.trace"
  local status=0 out="$tmp/MB11.out" err="$tmp/MB11.err"
  cat >"$expected" <<'EOF'
mcbracket-step|case=close-tail|step=body-start|value=begin
mcbracket-step|case=close-tail|step=body-effect|value=work
mcbracket-step|case=close-tail|step=finalizer-start|value=run
mcbracket-step|case=close-tail|step=finalizer-effect|value=teardown
mcbracket-step|case=close-tail|step=outcome|value=error:teardownRefused
mcbracket-summary|case=close-tail|arms=5
EOF

  mb11_close_tail_ok "$expected" "$expected" ||
    setup_error "MB11: the transcript detector rejected the expected close-tail transcript" \
      "the detector's own control, not the MB11 Then"
  awk -v n="$(wc -l <"$expected" | tr -d '[:space:]')" \
    'NR == n { print "mcbracket-step|case=close-tail|step=catch-fired|value=yes" } { print }' \
    "$expected" >"$near"
  if ! mb11_marker_present "$near"; then
    setup_error "MB11: the catch-fired marker detector failed to detect catch-fired|value=yes in a synthetic near miss" \
      "the detector's own control, not the MB11 Then"
  fi
  if mb11_close_tail_ok "$expected" "$near"; then
    setup_error "MB11: the transcript detector accepted a near miss carrying catch-fired|value=yes" \
      "the detector's own control, not the MB11 Then"
  fi
  if mb11_marker_present "$expected"; then
    setup_error "MB11: the catch-fired marker detector reported a marker in the canonical transcript" \
      "the detector's own control, not the MB11 Then"
  fi
  sed 's/step=outcome|value=error:teardownRefused/step=outcome|value=error:bodyRefused/' "$expected" >"$near"
  if mb11_close_tail_ok "$expected" "$near"; then
    setup_error "MB11: the transcript detector accepted outcome=error:bodyRefused" \
      "the detector's own control, not the MB11 Then"
  fi
  sed 's/step=outcome|value=error:teardownRefused/step=outcome|value=ok/' "$expected" >"$near"
  if mb11_close_tail_ok "$expected" "$near"; then
    setup_error "MB11: the transcript detector accepted outcome=ok" \
      "the detector's own control, not the MB11 Then"
  fi
  awk 'NR == 1 { first = $0; next } NR == 2 { print $0; print first; next } { print }' "$expected" >"$near"
  if mb11_close_tail_ok "$expected" "$near"; then
    setup_error "MB11: the transcript detector accepted reordered arms" \
      "the detector's own control, not the MB11 Then"
  fi
  sed 's/arms=5$/arms=6/' "$expected" >"$near"
  if mb11_close_tail_ok "$expected" "$near"; then
    setup_error "MB11: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the MB11 Then"
  fi

  build_pair_tools MB11
  status=0
  run_subject "$out" "$err" "$controls_exe" --machine-bracket close-tail --side compiled || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB11 Then: controls close-tail --side compiled exited $status, expected 0" \
      "stdout: [$(cat "$out")]" "stderr: [$(cat "$err")]"
  fi
  if [ -s "$err" ]; then
    then_failed "MB11 Then: controls close-tail --side compiled wrote to stderr" \
      "stderr: [$(cat "$err")]"
  fi
  if ! mb11_close_tail_ok "$expected" "$out"; then
    then_failed "MB11 Then: the close-tail transcript is not byte-equal to the expected transcript or carries a catch-fired marker/out-of-order arm" \
      "expected:" "$(cat "$expected")" "observed:" "$(cat "$out")"
  fi

  local usage_line='controls --machine-bracket <case> --side <compiled|reference>'
  local reject_label
  local -a reject_args=()
  for case_name in close-tail shared-route pinned-owner cancel-before-registration cancel-during-cleanup; do
    status=0
    run_subject "$tmp/MB11-reject.out" "$tmp/MB11-reject.err" \
      "$controls_exe" --machine-bracket "$case_name" --side reference || status=$?
    if [ "$status" -ne 2 ]; then
      then_failed "MB11 Then: compiled-only case $case_name with --side reference exited $status, expected 2" \
        "stdout: [$(cat "$tmp/MB11-reject.out")]" "stderr: [$(cat "$tmp/MB11-reject.err")]"
    fi
    if [ -s "$tmp/MB11-reject.out" ]; then
      then_failed "MB11 Then: compiled-only case $case_name with --side reference printed stdout" \
        "stdout: [$(cat "$tmp/MB11-reject.out")]"
    fi
    if [ "$(mb_flat "$(cat "$tmp/MB11-reject.err")")" != "$usage_line" ]; then
      then_failed "MB11 Then: compiled-only case $case_name with --side reference did not print the usage line on stderr" \
        "stderr: [$(cat "$tmp/MB11-reject.err")]"
    fi
  done
  local -a malformed=(
    "--machine-bracket nonesuch --side compiled"
    "--machine-bracket"
    "--machine-bracket success"
    "--machine-bracket success --side bogus"
  )
  local mal
  for mal in "${malformed[@]}"; do
    status=0
    # shellcheck disable=SC2086
    run_subject "$tmp/MB11-reject.out" "$tmp/MB11-reject.err" "$controls_exe" $mal || status=$?
    if [ "$status" -ne 2 ]; then
      then_failed "MB11 Then: malformed invocation [$mal] exited $status, expected 2" \
        "stdout: [$(cat "$tmp/MB11-reject.out")]" "stderr: [$(cat "$tmp/MB11-reject.err")]"
    fi
    if [ -s "$tmp/MB11-reject.out" ]; then
      then_failed "MB11 Then: malformed invocation [$mal] printed stdout" \
        "stdout: [$(cat "$tmp/MB11-reject.out")]"
    fi
    if [ "$(mb_flat "$(cat "$tmp/MB11-reject.err")")" != "$usage_line" ]; then
      then_failed "MB11 Then: malformed invocation [$mal] did not print the usage line on stderr" \
        "stderr: [$(cat "$tmp/MB11-reject.err")]"
    fi
  done
  printf 'MB11 ok: close-tail stays terminal and uncaught by try (no catch-fired arm), the finalizer runs and its typed failure wins, and every compiled-only case with --side reference, an unknown case and missing/malformed arguments exit 2 with empty stdout and the usage line\n'
}

# --- MB12 --------------------------------------------------------------------

mb12_ok() {
  local expected="$1" candidate="$2"
  mb_transcript_ok "$expected" "$candidate" shared-route 6 || return 1
  local route line body fin out_route
  route="$(grep '^mcbracket-step|case=shared-route|step=route|' "$candidate" || true)"
  [ "$(printf '%s\n' "$route" | grep -c .)" -eq 1 ] || return 1
  out_route="$(field value "$route" 2>/dev/null)" || return 1
  [ "$out_route" = "shared" ] || return 1
  line="$(grep '^mcbracket-step|case=shared-route|step=outcome|' "$candidate" || true)"
  [ "$(field value "$line" 2>/dev/null)" = "ok" ] || return 1
  body="$(grep -n '^mcbracket-step|case=shared-route|step=body-start|value=begin$' "$candidate" | cut -d: -f1 || true)"
  fin="$(grep -n '^mcbracket-step|case=shared-route|step=finalizer-start|value=run$' "$candidate" | cut -d: -f1 || true)"
  [ -n "$body" ] && [ -n "$fin" ] || return 1
  [ "$body" -lt "$fin" ] || return 1
  [ "$(grep -c '^mcbracket-step|case=shared-route|step=finalizer-start|' "$candidate")" -eq 1 ] || return 1
  [ "$(grep -c '^mcbracket-step|case=shared-route|step=finalizer-effect|' "$candidate")" -eq 1 ] || return 1
  [ "$(grep -c '^mcbracket-step|case=shared-route|step=body-start|' "$candidate")" -eq 1 ] || return 1
  [ "$(grep -c '^mcbracket-step|case=shared-route|step=body-effect|' "$candidate")" -eq 1 ] || return 1
  return 0
}

check_mb12() {
  local expected="$tmp/MB12.expected" near="$tmp/MB12-near.trace" status=0 out="$tmp/MB12.out" err="$tmp/MB12.err"
  cat >"$expected" <<'EOF'
mcbracket-step|case=shared-route|step=body-start|value=begin
mcbracket-step|case=shared-route|step=body-effect|value=work
mcbracket-step|case=shared-route|step=finalizer-start|value=run
mcbracket-step|case=shared-route|step=finalizer-effect|value=clean
mcbracket-step|case=shared-route|step=outcome|value=ok
mcbracket-step|case=shared-route|step=route|value=shared
mcbracket-summary|case=shared-route|arms=6
EOF
  mb12_ok "$expected" "$expected" ||
    setup_error "MB12: the transcript detector rejected the expected shared-route transcript" \
      "the detector's own control, not the MB12 Then"
  sed 's/step=route|value=shared/step=route|value=local/' "$expected" >"$near"
  if mb12_ok "$expected" "$near"; then
    setup_error "MB12: the transcript detector accepted route=local" \
      "the detector's own control, not the MB12 Then"
  fi
  sed 's/step=route|value=shared/step=route|value=shared,shared/' "$expected" >"$near"
  if mb12_ok "$expected" "$near"; then
    setup_error "MB12: the transcript detector accepted route=shared,shared" \
      "the detector's own control, not the MB12 Then"
  fi
  grep -v 'step=finalizer-start' "$expected" >"$near" || true
  if mb12_ok "$expected" "$near"; then
    setup_error "MB12: the transcript detector accepted a missing finalizer-start arm" \
      "the detector's own control, not the MB12 Then"
  fi
  awk -v n="$(wc -l <"$expected" | tr -d '[:space:]')" \
    'NR == n { print "mcbracket-step|case=shared-route|step=finalizer-start|value=run" } { print }' \
    "$expected" >"$near"
  if mb12_ok "$expected" "$near"; then
    setup_error "MB12: the transcript detector accepted a duplicate finalizer-start arm" \
      "the detector's own control, not the MB12 Then"
  fi
  sed 's/step=outcome|value=ok/step=outcome|value=error:bodyRefused/' "$expected" >"$near"
  if mb12_ok "$expected" "$near"; then
    setup_error "MB12: the transcript detector accepted a wrong outcome" \
      "the detector's own control, not the MB12 Then"
  fi
  sed 's/arms=6$/arms=7/' "$expected" >"$near"
  if mb12_ok "$expected" "$near"; then
    setup_error "MB12: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the MB12 Then"
  fi
  awk 'NR == 1 { first = $0; next } NR == 2 { print $0; print first; next } { print }' "$expected" >"$near"
  if mb12_ok "$expected" "$near"; then
    setup_error "MB12: the transcript detector accepted reordered route/body arms" \
      "the detector's own control, not the MB12 Then"
  fi

  build_pair_tools MB12
  status=0
  run_subject "$out" "$err" "$controls_exe" --machine-bracket shared-route --side compiled || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB12 Then: controls shared-route --side compiled exited $status, expected 0" \
      "stdout: [$(cat "$out")]" "stderr: [$(cat "$err")]"
  fi
  if [ -s "$err" ]; then
    then_failed "MB12 Then: controls shared-route --side compiled wrote to stderr" \
      "stderr: [$(cat "$err")]"
  fi
  if ! mb12_ok "$expected" "$out"; then
    then_failed "MB12 Then: the shared-route transcript does not carry the captured shared route and expected arms" \
      "expected:" "$(cat "$expected")" "observed:" "$(cat "$out")"
  fi
  printf 'MB12 ok: shared finalizer dispatch takes the captured shared route only (route=shared), with body/finalizer arms once in order, outcome=ok and arms=6\n'
}

# --- MB13 --------------------------------------------------------------------

mb13_ok() {
  local expected="$1" candidate="$2"
  mb_transcript_ok "$expected" "$candidate" pinned-owner 8 || return 1
  local line
  line="$(grep '^mcbracket-step|case=pinned-owner|step=owner-lane|' "$candidate" || true)"
  [ "$(field value "$line" 2>/dev/null)" = "handler" ] || return 1
  line="$(grep '^mcbracket-step|case=pinned-owner|step=body-on-owner|' "$candidate" || true)"
  [ "$(field value "$line" 2>/dev/null)" = "yes" ] || return 1
  line="$(grep '^mcbracket-step|case=pinned-owner|step=finalizer-on-owner|' "$candidate" || true)"
  [ "$(field value "$line" 2>/dev/null)" = "yes" ] || return 1
  line="$(grep '^mcbracket-step|case=pinned-owner|step=outcome|' "$candidate" || true)"
  [ "$(field value "$line" 2>/dev/null)" = "ok" ] || return 1
  local body fundex
  body="$(grep -n '^mcbracket-step|case=pinned-owner|step=body-effect|value=work$' "$candidate" | cut -d: -f1 || true)"
  fundex="$(grep -n '^mcbracket-step|case=pinned-owner|step=finalizer-start|value=run$' "$candidate" | cut -d: -f1 || true)"
  [ -n "$body" ] && [ -n "$fundex" ] && [ "$body" -lt "$fundex" ]
}

check_mb13() {
  local expected="$tmp/MB13.expected" near="$tmp/MB13-near.trace" status=0 out="$tmp/MB13.out" err="$tmp/MB13.err"
  cat >"$expected" <<'EOF'
mcbracket-step|case=pinned-owner|step=owner-lane|value=handler
mcbracket-step|case=pinned-owner|step=body-start|value=begin
mcbracket-step|case=pinned-owner|step=body-on-owner|value=yes
mcbracket-step|case=pinned-owner|step=body-effect|value=work
mcbracket-step|case=pinned-owner|step=finalizer-start|value=run
mcbracket-step|case=pinned-owner|step=finalizer-on-owner|value=yes
mcbracket-step|case=pinned-owner|step=finalizer-effect|value=clean
mcbracket-step|case=pinned-owner|step=outcome|value=ok
mcbracket-summary|case=pinned-owner|arms=8
EOF
  mb13_ok "$expected" "$expected" ||
    setup_error "MB13: the transcript detector rejected the expected pinned-owner transcript" \
      "the detector's own control, not the MB13 Then"
  sed 's/step=body-on-owner|value=yes/step=body-on-owner|value=no/' "$expected" >"$near"
  if mb13_ok "$expected" "$near"; then
    setup_error "MB13: the transcript detector accepted body-on-owner=no" \
      "the detector's own control, not the MB13 Then"
  fi
  sed 's/step=finalizer-on-owner|value=yes/step=finalizer-on-owner|value=no/' "$expected" >"$near"
  if mb13_ok "$expected" "$near"; then
    setup_error "MB13: the transcript detector accepted finalizer-on-owner=no" \
      "the detector's own control, not the MB13 Then"
  fi
  grep -v 'step=owner-lane' "$expected" >"$near" || true
  if mb13_ok "$expected" "$near"; then
    setup_error "MB13: the transcript detector accepted a missing owner-lane arm" \
      "the detector's own control, not the MB13 Then"
  fi
  sed 's/step=outcome|value=ok/step=outcome|value=error/' "$expected" >"$near"
  if mb13_ok "$expected" "$near"; then
    setup_error "MB13: the transcript detector accepted outcome=error" \
      "the detector's own control, not the MB13 Then"
  fi
  awk 'NR == 1 { first = $0; next } NR == 2 { print $0; print first; next } { print }' "$expected" >"$near"
  if mb13_ok "$expected" "$near"; then
    setup_error "MB13: the transcript detector accepted reordered arms" \
      "the detector's own control, not the MB13 Then"
  fi
  sed 's/arms=8$/arms=9/' "$expected" >"$near"
  if mb13_ok "$expected" "$near"; then
    setup_error "MB13: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the MB13 Then"
  fi

  build_pair_tools MB13
  status=0
  run_subject "$out" "$err" "$controls_exe" --machine-bracket pinned-owner --side compiled || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB13 Then: controls pinned-owner --side compiled exited $status, expected 0" \
      "stdout: [$(cat "$out")]" "stderr: [$(cat "$err")]"
  fi
  if [ -s "$err" ]; then
    then_failed "MB13 Then: controls pinned-owner --side compiled wrote to stderr" \
      "stderr: [$(cat "$err")]"
  fi
  if ! mb13_ok "$expected" "$out"; then
    then_failed "MB13 Then: the pinned-owner transcript does not bind body/finalizer user effects to the owner lane with arms=8" \
      "expected:" "$(cat "$expected")" "observed:" "$(cat "$out")"
  fi
  printf 'MB13 ok: the handler and both pinned-body user effects run on the connection owner lane (body-on-owner=yes, finalizer-on-owner=yes) with owner-lane=handler, outcome=ok and arms=8\n'
}

# --- MB14 --------------------------------------------------------------------

mb14_marker_present() {
  local file="$1"
  grep -q '^mcbracket-step|case=.*|step=body-start|value=begin$' "$file" &&
    grep -q '^mcbracket-step|case=.*|step=finalizer-start|value=run$' "$file"
}

mb14_ok() {
  local expected="$1" candidate="$2"
  mb_transcript_ok "$expected" "$candidate" cancel-before-registration 2 || return 1
  if mb14_marker_present "$candidate"; then
    return 1
  fi
  local line
  line="$(grep '^mcbracket-step|case=cancel-before-registration|step=child-outcome|' "$candidate" || true)"
  [ "$(field value "$line" 2>/dev/null)" = "error:sessionRefused" ] || return 1
  line="$(grep '^mcbracket-step|case=cancel-before-registration|step=cleanup-outcome|' "$candidate" || true)"
  [ "$(field value "$line" 2>/dev/null)" = "ok" ] || return 1
  return 0
}

check_mb14() {
  local expected="$tmp/MB14.expected" near="$tmp/MB14-near.trace" status=0 out="$tmp/MB14.out" err="$tmp/MB14.err"
  local aff_out="$tmp/MB14-affirmative.out" aff_err="$tmp/MB14-affirmative.err"
  cat >"$expected" <<'EOF'
mcbracket-step|case=cancel-before-registration|step=child-outcome|value=error:sessionRefused
mcbracket-step|case=cancel-before-registration|step=cleanup-outcome|value=ok
mcbracket-summary|case=cancel-before-registration|arms=2
EOF
  mb14_ok "$expected" "$expected" ||
    setup_error "MB14: the transcript detector rejected the expected cancel-before-registration transcript" \
      "the detector's own control, not the MB14 Then"
  if mb14_marker_present "$expected"; then
    setup_error "MB14: the absence marker detector reported body/finalizer arms in the canonical transcript" \
      "the detector's own control, not the MB14 Then"
  fi
  awk -v n="$(wc -l <"$expected" | tr -d '[:space:]')" \
    'NR == n { print "mcbracket-step|case=cancel-before-registration|step=body-start|value=begin"; print "mcbracket-step|case=cancel-before-registration|step=finalizer-start|value=run" } { print }' \
    "$expected" >"$near"
  if ! mb14_marker_present "$near"; then
    setup_error "MB14: the absence marker detector failed to detect body/finalizer arms in a synthetic near miss" \
      "the detector's own control, not the MB14 Then"
  fi
  if mb14_ok "$expected" "$near"; then
    setup_error "MB14: the transcript detector accepted a near miss carrying body/finalizer arms" \
      "the detector's own control, not the MB14 Then"
  fi
  sed 's/child-outcome|value=error:sessionRefused/child-outcome|value=ok/' "$expected" >"$near"
  if mb14_ok "$expected" "$near"; then
    setup_error "MB14: the transcript detector accepted child-outcome=ok" \
      "the detector's own control, not the MB14 Then"
  fi
  sed 's/cleanup-outcome|value=ok/cleanup-outcome|value=error/' "$expected" >"$near"
  if mb14_ok "$expected" "$near"; then
    setup_error "MB14: the transcript detector accepted cleanup-outcome=error" \
      "the detector's own control, not the MB14 Then"
  fi
  sed 's/arms=2$/arms=3/' "$expected" >"$near"
  if mb14_ok "$expected" "$near"; then
    setup_error "MB14: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the MB14 Then"
  fi

  build_pair_tools MB14
  # Same-run affirmative control for the absence marker: the same detector must find body-start and
  # finalizer-start in the cancellation transcript before classifying their absence here.
  status=0
  run_subject "$aff_out" "$aff_err" "$controls_exe" --machine-bracket cancellation --side compiled || status=$?
  if [ "$status" -ne 0 ]; then
    setup_error "MB14: the same-run affirmative control controls cancellation --side compiled exited $status" \
      "stdout: [$(cat "$aff_out")]" "stderr: [$(cat "$aff_err")]"
  fi
  if ! mb14_marker_present "$aff_out"; then
    setup_error "MB14: the absence marker detector did not find body-start/finalizer-start in the affirmative cancellation transcript" \
      "affirmative transcript:" "$(cat "$aff_out")"
  fi

  status=0
  run_subject "$out" "$err" "$controls_exe" --machine-bracket cancel-before-registration --side compiled || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB14 Then: controls cancel-before-registration --side compiled exited $status, expected 0" \
      "stdout: [$(cat "$out")]" "stderr: [$(cat "$err")]"
  fi
  if [ -s "$err" ]; then
    then_failed "MB14 Then: controls cancel-before-registration --side compiled wrote to stderr" \
      "stderr: [$(cat "$err")]"
  fi
  if ! mb14_ok "$expected" "$out"; then
    then_failed "MB14 Then: cancellation before registration did not settle child-outcome=error:sessionRefused and cleanup-outcome=ok with no body/finalizer arms and arms=2" \
      "expected:" "$(cat "$expected")" "observed:" "$(cat "$out")"
  fi
  printf 'MB14 ok: cancellation before the first step settles error:sessionRefused with cleanup-outcome=ok and no body/finalizer arm; the same marker detector finds body-start/finalizer-start in the affirmative cancellation transcript and rejects a near miss carrying them\n'
}

# --- MB15 --------------------------------------------------------------------

mb15_ok() {
  local expected="$1" candidate="$2"
  mb_transcript_ok "$expected" "$candidate" cancel-during-cleanup 6 || return 1
  local fs fe co
  fs="$(grep -c '^mcbracket-step|case=cancel-during-cleanup|step=finalizer-start|value=run$' "$candidate" || true)"
  fe="$(grep -c '^mcbracket-step|case=cancel-during-cleanup|step=finalizer-effect|value=clean$' "$candidate" || true)"
  [ "$fs" -eq 1 ] && [ "$fe" -eq 1 ] || return 1
  local fline eline cline
  fline="$(grep -n '^mcbracket-step|case=cancel-during-cleanup|step=finalizer-effect|value=clean$' "$candidate" | cut -d: -f1)"
  cline="$(grep -n '^mcbracket-step|case=cancel-during-cleanup|step=child-outcome|value=error:sessionRefused$' "$candidate" | cut -d: -f1 || true)"
  [ -n "$cline" ] || return 1
  [ "$fline" -lt "$cline" ] || return 1
  local cleanup_line
  cleanup_line="$(grep '^mcbracket-step|case=cancel-during-cleanup|step=cleanup-outcome|' "$candidate" || true)"
  [ "$(field value "$cleanup_line" 2>/dev/null)" = "ok" ] || return 1
  return 0
}

check_mb15() {
  local expected="$tmp/MB15.expected" near="$tmp/MB15-near.trace" status=0 out="$tmp/MB15.out" err="$tmp/MB15.err"
  cat >"$expected" <<'EOF'
mcbracket-step|case=cancel-during-cleanup|step=body-start|value=begin
mcbracket-step|case=cancel-during-cleanup|step=body-effect|value=work
mcbracket-step|case=cancel-during-cleanup|step=finalizer-start|value=run
mcbracket-step|case=cancel-during-cleanup|step=finalizer-effect|value=clean
mcbracket-step|case=cancel-during-cleanup|step=child-outcome|value=error:sessionRefused
mcbracket-step|case=cancel-during-cleanup|step=cleanup-outcome|value=ok
mcbracket-summary|case=cancel-during-cleanup|arms=6
EOF
  mb15_ok "$expected" "$expected" ||
    setup_error "MB15: the transcript detector rejected the expected cancel-during-cleanup transcript" \
      "the detector's own control, not the MB15 Then"
  awk -v n="$(wc -l <"$expected" | tr -d '[:space:]')" \
    'NR == n { print "mcbracket-step|case=cancel-during-cleanup|step=finalizer-start|value=run"; print "mcbracket-step|case=cancel-during-cleanup|step=finalizer-effect|value=clean" } { print }' \
    "$expected" >"$near"
  if [ "$(grep -c '^mcbracket-step|case=cancel-during-cleanup|step=finalizer-start|' "$near")" -lt 2 ]; then
    setup_error "MB15: the duplicate detector did not find the duplicated finalizer-start in the synthetic near miss" \
      "the detector's own control, not the MB15 Then"
  fi
  if mb15_ok "$expected" "$near"; then
    setup_error "MB15: the transcript detector accepted a second finalizer arm pair" \
      "the detector's own control, not the MB15 Then"
  fi
  awk 'NR == 1 { first = $0; next } NR == 2 { print $0; print first; next } { print }' "$expected" >"$near"
  if mb15_ok "$expected" "$near"; then
    setup_error "MB15: the transcript detector accepted reordered arms" \
      "the detector's own control, not the MB15 Then"
  fi
  sed 's/cleanup-outcome|value=ok/cleanup-outcome|value=error/' "$expected" >"$near"
  if mb15_ok "$expected" "$near"; then
    setup_error "MB15: the transcript detector accepted cleanup-outcome=error" \
      "the detector's own control, not the MB15 Then"
  fi
  sed 's/arms=6$/arms=7/' "$expected" >"$near"
  if mb15_ok "$expected" "$near"; then
    setup_error "MB15: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the MB15 Then"
  fi

  build_pair_tools MB15
  status=0
  run_subject "$out" "$err" "$controls_exe" --machine-bracket cancel-during-cleanup --side compiled || status=$?
  if [ "$status" -ne 0 ]; then
    then_failed "MB15 Then: controls cancel-during-cleanup --side compiled exited $status, expected 0" \
      "stdout: [$(cat "$out")]" "stderr: [$(cat "$err")]"
  fi
  if [ -s "$err" ]; then
    then_failed "MB15 Then: controls cancel-during-cleanup --side compiled wrote to stderr" \
      "stderr: [$(cat "$err")]"
  fi
  if ! mb15_ok "$expected" "$out"; then
    then_failed "MB15 Then: cancellation during ordinary cleanup did not run the finalizer exactly once before child-outcome=error:sessionRefused with cleanup-outcome=ok and arms=6" \
      "expected:" "$(cat "$expected")" "observed:" "$(cat "$out")"
  fi
  printf 'MB15 ok: cancellation during ordinary cleanup never re-runs the finalizer (finalizer-start/effect once each, before child-outcome=error:sessionRefused) with cleanup-outcome=ok and arms=6\n'
}

build_tracepair() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build tracePair >"$tmp/tracepair-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the tracePair build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: tracePair did not build" \
      "$(tail -n 20 "$tmp/tracepair-build.log")"
  fi
  [ -x "$repo_root/$tracepair_exe" ] ||
    setup_error "$label: missing built executable: $repo_root/$tracepair_exe"
}

build_process() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build LeanIn.Net.Process >"$tmp/process-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the LeanIn.Net.Process build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: LeanIn.Net.Process did not build" \
      "$(tail -n 20 "$tmp/process-build.log")"
  fi
  [ -f "$repo_root/.lake/build/lib/lean/LeanIn/Net/Process.olean" ] ||
    setup_error "$label: missing built module: $repo_root/.lake/build/lib/lean/LeanIn/Net/Process.olean"
}

# --- MB16 / MB17 -------------------------------------------------------------

mb_one_line() {
  local report="$1" prefix="$2"
  local -a hits=()
  mapfile -t hits < <(printf '%s\n' "$report" | grep -F "$prefix" || true)
  [ "${#hits[@]}" -eq 1 ] || return 1
  printf '%s' "${hits[0]}"
}

mb_is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

mb_uint_ge() {
  mb_is_uint "$1" && [ "$1" -ge "$2" ]
}

mb16_canonical_report() {
  cat <<'EOF'
mb-tp|slot=St|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.St|visibility=public|kind=induct
mb-tp|slot=step|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.step|visibility=public|kind=defn
mb-tp|slot=run|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.run|visibility=public|kind=defn
mb-tp|slot=entry|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer|visibility=public|kind=defn
mb-tp|slot=runWithAbort|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.runWithAbort|visibility=public|kind=defn
mb-tp-type|slot=entry|type=LeanIn.Runtime.IntoRaise IO.Error → LeanIn.Task.EAsync IO.Error Unit
mb-tp-standin|component=ShapeFinalizerMachine|count=0
mb-tp-driver|driver=runFinalizerCompiled|status=present|entryRefs=1|standinRefs=0
mb-tp-wiring|slot=runWithAbort|status=present|finallyDirect=1|finallyRun=1
EOF
}

mb16_report_ok() {
  local report="$1" line ty er sr fd fr
  line="$(mb_one_line "$report" 'mb-tp|slot=St|')" || return 1
  [ "$line" = "mb-tp|slot=St|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.St|visibility=public|kind=induct" ] || return 1
  line="$(mb_one_line "$report" 'mb-tp|slot=step|')" || return 1
  [ "$line" = "mb-tp|slot=step|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.step|visibility=public|kind=defn" ] || return 1
  line="$(mb_one_line "$report" 'mb-tp|slot=run|')" || return 1
  [ "$line" = "mb-tp|slot=run|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.run|visibility=public|kind=defn" ] || return 1
  line="$(mb_one_line "$report" 'mb-tp|slot=entry|')" || return 1
  [ "$line" = "mb-tp|slot=entry|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer|visibility=public|kind=defn" ] || return 1
  line="$(mb_one_line "$report" 'mb-tp|slot=runWithAbort|')" || return 1
  [ "$line" = "mb-tp|slot=runWithAbort|status=present|name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.runWithAbort|visibility=public|kind=defn" ] || return 1

  line="$(mb_one_line "$report" 'mb-tp-type|slot=entry|')" || return 1
  ty="$(field type "$line" 2>/dev/null)" || return 1
  ty="$(mb_flat "$(mb_norm "$ty")")"
  case "$ty" in
    *"Task.EAsync IO.Error Unit"*) ;;
    *) return 1 ;;
  esac

  line="$(mb_one_line "$report" 'mb-tp-standin|')" || return 1
  [ "$line" = "mb-tp-standin|component=ShapeFinalizerMachine|count=0" ] || return 1

  line="$(mb_one_line "$report" 'mb-tp-driver|')" || return 1
  [ "$(field driver "$line" 2>/dev/null)" = "runFinalizerCompiled" ] || return 1
  [ "$(field status "$line" 2>/dev/null)" = "present" ] || return 1
  er="$(field entryRefs "$line" 2>/dev/null)" || return 1
  sr="$(field standinRefs "$line" 2>/dev/null)" || return 1
  mb_uint_ge "$er" 1 || return 1
  [ "$sr" = "0" ] || return 1
  case "$line" in *"ShapeFinalizerMachine"*) return 1 ;; esac

  line="$(mb_one_line "$report" 'mb-tp-wiring|')" || return 1
  [ "$(field slot "$line" 2>/dev/null)" = "runWithAbort" ] || return 1
  [ "$(field status "$line" 2>/dev/null)" = "present" ] || return 1
  fd="$(field finallyDirect "$line" 2>/dev/null)" || return 1
  fr="$(field finallyRun "$line" 2>/dev/null)" || return 1
  mb_uint_ge "$fd" 1 || return 1
  mb_uint_ge "$fr" 1 || return 1
  return 0
}

check_mb16_detector_controls() {
  local good near
  good="$(mb16_canonical_report)"
  mb16_report_ok "$good" ||
    setup_error "MB16: the report detector rejected a well-formed environment report" \
      "the detector's own control, not the MB16 Then"

  near="$(printf '%s\n' "$good" | grep -v '^mb-tp|slot=St|')"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a report missing finally.St" \
      "the detector's own control, not the MB16 Then"
  fi
  near="$(printf '%s\n' "$good" | grep -v '^mb-tp|slot=step|')"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a report missing finally.step" \
      "the detector's own control, not the MB16 Then"
  fi
  near="$(printf '%s\n' "$good" | grep -v '^mb-tp|slot=run|')"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a report missing finally.run" \
      "the detector's own control, not the MB16 Then"
  fi
  near="$(printf '%s\n' "$good" | grep -v '^mb-tp|slot=runWithAbort|')"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a report missing shapeFinalizer.runWithAbort" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.St|visibility=public|kind=induct/name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.St|visibility=public|kind=defn}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a wrong kind for finally.St" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/shapeFinalizer.finally.step|visibility=public/shapeFinalizer.finally.step|visibility=private}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a private generated family member" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/name=LeanIn.Test.TracePairing.Shapes.shapeFinalizer.finally.St/name=Shapes.shapeFinalizer.finally.St}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a family name not bound to the full module path" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/mb-tp-standin|component=ShapeFinalizerMachine|count=0/mb-tp-standin|component=ShapeFinalizerMachine|count=1}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a present ShapeFinalizerMachine constant" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/mb-tp-type|slot=entry|type=LeanIn.Runtime.IntoRaise IO.Error → LeanIn.Task.EAsync IO.Error Unit/mb-tp-type|slot=entry|type=LeanIn.Runtime.IntoRaise IO.Error → IO Unit}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted an entry not typed Task.EAsync" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/entryRefs=1|standinRefs=0/entryRefs=0|standinRefs=0}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a driver not referencing the compiled entry" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/entryRefs=1|standinRefs=0/entryRefs=1|standinRefs=1}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a driver referencing ShapeFinalizerMachine" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/finallyDirect=1|finallyRun=1/finallyDirect=0|finallyRun=1}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a runWithAbort not referencing finallyDirect" \
      "the detector's own control, not the MB16 Then"
  fi
  near="${good/finallyDirect=1|finallyRun=1/finallyDirect=1|finallyRun=0}"
  if mb16_report_ok "$near"; then
    setup_error "MB16: the report detector accepted a runWithAbort not referencing the finalizer run" \
      "the detector's own control, not the MB16 Then"
  fi
  printf 'MB16 control: the environment detector accepted a well-formed report and rejected a missing finally family member, wrong kind, private family member, family name without the full path, present ShapeFinalizerMachine, non-EAsync entry type, driver not referencing the entry or referencing the stand-in, and runWithAbort missing finallyDirect or finally.run\n'
}

check_mb16() {
  local report="" status=0
  check_mb16_detector_controls
  build_tracepair MB16
  run_lean_probe "$tmp/MB16.report" tests/machine-bracket/mb-tracepairing.lean || status=$?
  if [ "$status" -ne 0 ]; then
    setup_error "MB16: the trace-pairing probe module did not elaborate" \
      "$(tail -n 60 "$tmp/MB16.report")"
  fi
  report="$(cat "$tmp/MB16.report")"
  if ! mb16_report_ok "$report"; then
    then_failed "MB16 Then: the TracePairing compiled environment does not carry the generated shapeFinalizer.finally family wired through finallyDirect with the ShapeFinalizerMachine stand-in absent and runFinalizerCompiled driving the compiled entry" \
      "environment report:" "$report"
  fi
  printf 'MB16 ok: Shapes.shapeFinalizer.finally.St/.step/.run are generated, Shapes.shapeFinalizer is typed Task.EAsync, runWithAbort references finallyDirect and finally.run, ShapeFinalizerMachine is absent and runFinalizerCompiled drives the compiled entry\n'
}

mb17_canonical_report() {
  cat <<'EOF'
mb-proc|family=St|status=present|name=_private.LeanIn.Net.Process.0.reapMachine.St|visibility=private|kind=induct
mb-proc|family=step|status=present|name=_private.LeanIn.Net.Process.0.reapMachine.step|visibility=private|kind=opaque
mb-proc|family=run|status=present|name=_private.LeanIn.Net.Process.0.reapMachine.run|visibility=private|kind=defn
mb-proc|family=runWithAbort|status=present|name=_private.LeanIn.Net.Process.0.reapMachine.runWithAbort|visibility=private|kind=defn
mb-proc-type|family=runWithAbort|type=LeanIn.Runtime.IntoRaise IO.Error → IO.RealWorld → IO Unit
mb-proc|legacy=reap|status=absent
mb-proc-ref|subject=withSpawn|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=0
mb-proc-ref|subject=withSpawnPinned|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=0
EOF
}

mb17_report_ok() {
  local report="$1" line name ty suffix expected_kind subject fw rr lf rp
  for pair in "St:induct" "step:opaque" "run:defn" "runWithAbort:defn"; do
    suffix="${pair%%:*}"
    expected_kind="${pair##*:}"
    line="$(mb_one_line "$report" "mb-proc|family=${suffix}|")" || return 1
    [ "$(field family "$line" 2>/dev/null)" = "$suffix" ] || return 1
    [ "$(field status "$line" 2>/dev/null)" = "present" ] || return 1
    name="$(field name "$line" 2>/dev/null)" || return 1
    [ "$(field visibility "$line" 2>/dev/null)" = "private" ] || return 1
    [ "$(field kind "$line" 2>/dev/null)" = "$expected_kind" ] || return 1
    case "$name" in
      _private.LeanIn.Net.Process.*reapMachine."$suffix") ;;
      *) return 1 ;;
    esac
  done

  line="$(mb_one_line "$report" 'mb-proc-type|family=runWithAbort|')" || return 1
  ty="$(field type "$line" 2>/dev/null)" || return 1
  ty="$(mb_flat "$(mb_norm "$ty")")"
  case "$ty" in
    *"IO Unit"*) ;;
    *) return 1 ;;
  esac
  case "$ty" in
    *"Task.Async"*) return 1 ;;
  esac

  line="$(mb_one_line "$report" 'mb-proc|legacy=reap|')" || return 1
  [ "$(field legacy "$line" 2>/dev/null)" = "reap" ] || return 1
  [ "$(field status "$line" 2>/dev/null)" = "absent" ] || return 1

  for subject in withSpawn withSpawnPinned; do
    line="$(mb_one_line "$report" "mb-proc-ref|subject=${subject}|")" || return 1
    [ "$(field subject "$line" 2>/dev/null)" = "$subject" ] || return 1
    [ "$(field status "$line" 2>/dev/null)" = "present" ] || return 1
    fw="$(field finallyWith "$line" 2>/dev/null)" || return 1
    rr="$(field reapMachineRunWithAbort "$line" 2>/dev/null)" || return 1
    lf="$(field legacyFinally "$line" 2>/dev/null)" || return 1
    rp="$(field reap "$line" 2>/dev/null)" || return 1
    mb_uint_ge "$fw" 1 || return 1
    mb_uint_ge "$rr" 1 || return 1
    [ "$lf" = "0" ] || return 1
    [ "$rp" = "0" ] || return 1
  done
  return 0
}

check_mb17_detector_controls() {
  local good near
  good="$(mb17_canonical_report)"
  mb17_report_ok "$good" ||
    setup_error "MB17: the report detector rejected a well-formed environment report" \
      "the detector's own control, not the MB17 Then"

  for suffix in St step run runWithAbort; do
    near="$(printf '%s\n' "$good" | grep -v "^mb-proc|family=${suffix}|")"
    if mb17_report_ok "$near"; then
      setup_error "MB17: the report detector accepted a report missing reapMachine.${suffix}" \
        "the detector's own control, not the MB17 Then"
    fi
  done
  near="${good/reapMachine.St|visibility=private|kind=induct/reapMachine.St|visibility=private|kind=defn}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted a wrong kind for reapMachine.St" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/reapMachine.step|visibility=private|kind=opaque/reapMachine.step|visibility=private|kind=defn}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted a wrong kind for reapMachine.step" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/reapMachine.St|visibility=private/reapMachine.St|visibility=public}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted a public reapMachine family member" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/name=_private.LeanIn.Net.Process.0.reapMachine.St/name=LeanIn.Net.Process.reapMachine.St}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted a family name not bound to the private generated name" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/mb-proc|legacy=reap|status=absent/mb-proc|legacy=reap|status=present|name=_private.LeanIn.Net.Process.1.reap|visibility=private|kind=defn}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted a present old CPS reap constant" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/type=LeanIn.Runtime.IntoRaise IO.Error → IO.RealWorld → IO Unit/type=LeanIn.Runtime.IntoRaise IO.Error → LeanIn.Task.Async Unit}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted a runWithAbort typed as a CPS Task.Async value" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/mb-proc-ref|subject=withSpawn|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=0/mb-proc-ref|subject=withSpawn|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=1|reap=0}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted withSpawn referencing Task.Async.«finally»" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/mb-proc-ref|subject=withSpawn|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=0/mb-proc-ref|subject=withSpawn|status=present|finallyWith=0|reapMachineRunWithAbort=1|legacyFinally=0|reap=0}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted withSpawn missing finallyWith" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/mb-proc-ref|subject=withSpawn|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=0/mb-proc-ref|subject=withSpawn|status=present|finallyWith=1|reapMachineRunWithAbort=0|legacyFinally=0|reap=0}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted withSpawn missing reapMachine.runWithAbort" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/mb-proc-ref|subject=withSpawn|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=0/mb-proc-ref|subject=withSpawn|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=1}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted withSpawn referencing a reap constant" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/mb-proc-ref|subject=withSpawnPinned|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=0/mb-proc-ref|subject=withSpawnPinned|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=1|reap=1}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted withSpawnPinned referencing Task.Async.«finally» and reap" \
      "the detector's own control, not the MB17 Then"
  fi
  near="${good/mb-proc-ref|subject=withSpawnPinned|status=present|finallyWith=1|reapMachineRunWithAbort=1|legacyFinally=0|reap=0/mb-proc-ref|subject=withSpawnPinned|status=absent}"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted an absent withSpawnPinned body binding" \
      "the detector's own control, not the MB17 Then"
  fi
  near="$(printf '%s\n' "$good" | grep -v '^mb-proc-type|family=runWithAbort|')"
  if mb17_report_ok "$near"; then
    setup_error "MB17: the report detector accepted a report missing the runWithAbort type" \
      "the detector's own control, not the MB17 Then"
  fi
  printf 'MB17 control: the environment detector accepted a well-formed report and rejected a missing family member, wrong kind, public or non-private family name, present old reap, Task.Async runWithAbort type, and withSpawn/withSpawnPinned using Task.Async.«finally» or reap or missing finallyWith/reapMachine.runWithAbort\n'
}

check_mb17() {
  local report="" status=0
  check_mb17_detector_controls
  build_process MB17
  run_lean_probe "$tmp/MB17.report" tests/machine-bracket/mb-process.lean || status=$?
  if [ "$status" -ne 0 ]; then
    setup_error "MB17: the process probe module did not elaborate" \
      "$(tail -n 60 "$tmp/MB17.report")"
  fi
  report="$(cat "$tmp/MB17.report")"
  if ! mb17_report_ok "$report"; then
    then_failed "MB17 Then: LeanIn.Net.Process does not carry the compiled private reapMachine family wired through Async.finallyWith in withSpawn/withSpawnPinned with the old CPS reap absent" \
      "environment report:" "$report"
  fi
  printf 'MB17 ok: the private reapMachine family St/.step/.run/.runWithAbort is compiled, the old CPS reap is absent, and withSpawn/withSpawnPinned reference Async.finallyWith and reapMachine.runWithAbort with zero Task.Async.«finally» or reap references\n'
}

# --- dispatch ----------------------------------------------------------------

case "$scenario" in
  MB1) check_mb1 ;;
  MB2) check_mb2 ;;
  MB3) check_mb3 ;;
  MB4) check_mb4 ;;
  MB5) check_mb5 ;;
  MB6) check_mb6 ;;
  MB7) check_mb7 ;;
  MB8) check_mb8 ;;
  MB9) check_mb9 ;;
  MB10) check_mb10 ;;
  MB11) check_mb11 ;;
  MB12) check_mb12 ;;
  MB13) check_mb13 ;;
  MB14) check_mb14 ;;
  MB15) check_mb15 ;;
  MB16) check_mb16 ;;
  MB17) check_mb17 ;;
esac

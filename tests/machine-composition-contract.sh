#!/usr/bin/env bash
#
# Behaviour check for completion callbacks compiled as machine entries. A `callback <name> : <R> := do`
# declared inside an `async def` compiles to its own `<parent>.<name>.St/.step/.run` family with captured
# enclosing parameters in state 0 and direct continuation parameters (no `CompletionOf` cell), shares the
# enclosing raise type (a differing raise type is refused), pairs the Process.reap-shaped callback against a
# hand-written reference CPS body through the public `tracePair` executable, and refuses invalid callback
# declarations and invocations with named diagnostics. See tests/machine-composition-contract.md.
#
# The boundary is this invocation from the repository root:
#   nix develop -c bash tests/machine-composition-contract.sh MC1
# (MC1–MC7 likewise). It drives the public `controls` executable (`--machine-composition <case> --side
# <compiled|reference>`), the public `tracePair` record/pair instrument, and `lake env lean` on the tracked
# Lean probe modules under tests/machine-composition/. Scripted effects are purely in-process: no live clock,
# process, socket, network, model or external filesystem; scratch files live under the fixture's `mktemp`
# directory and are removed on exit.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not hold; 2 a
# setup error before the assertion (the library or executable did not build, a probe could not be elaborated
# for a setup cause, the scratch directory could not be created, a bounded invocation did not finish, or a
# detector's own controls do not hold).

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

scenario="${1:-}"
case "$scenario" in
  MC1 | MC2 | MC3 | MC4 | MC5 | MC6 | MC7) ;;
  *)
    printf 'usage: %s MC1|MC2|MC3|MC4|MC5|MC6|MC7\n' "$0" >&2
    exit 2
    ;;
esac

mc_base="93842f38edf1c2c6e8eb16341ee243bf9ac43600"
watchdog_seconds="${MCCOMPOSITION_WATCHDOG:-120}"
build_watchdog_seconds="${MCCOMPOSITION_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mccomposition-contract.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory\n' >&2
  exit 2
}
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

# tokens <record> — the |-separated fields of a record, one per line, newline terminated.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key
# is absent, repeated or empty.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields in
# that order, each nonempty and appearing once.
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

# mc_block <header-regex> <text> — print one top-level declaration block from a `#print` dump, from its
# header line through the line before the next top-level declaration.
mc_block() {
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

# mc_trim <text> — strip leading and trailing whitespace.
mc_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# mc_flat <text> — collapse newlines and runs of spaces to one line with one space between tokens.
mc_flat() {
  printf '%s\n' "$1" | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//'
}

# mc_norm <text> — strip the printed `LeanIn.` root so `#print`'s shortened names compare against the
# fully-qualified type names the contract states.
mc_norm() {
  printf '%s\n' "$1" | sed 's/LeanIn\.//g'
}

# mc_arm <state> <step-block> — print the match arm for state `<state>` of a generated step block.
mc_arm() {
  local state="$1" block="$2"
  printf '%s\n' "$block" | awk -v state="$state" '
    /^  \| / {
      if ($0 ~ ("[.]St[.]" state "([ ]|$)")) { on = 1; print; next }
      on = 0
    }
    on { print }
  '
}

# mc_arrows <flattened-type> — split a flattened arrow type on top-level ` → ` only, one alternative per line.
mc_arrows() {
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

# mc_call_args <flattened-arm> <callee> — print each top-level argument after `<callee> ` one per line.
# Parenthesised arguments are kept as one balanced group; a bare identifier is one argument.
mc_call_args() {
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

# --- builds -----------------------------------------------------------------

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
  [ -x "$repo_root/.lake/build/bin/controls" ] ||
    setup_error "$label: missing built executable: $repo_root/.lake/build/bin/controls"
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
  [ -x "$repo_root/.lake/build/bin/controls" ] ||
    setup_error "$label: missing built executable: $repo_root/.lake/build/bin/controls"
  [ -x "$repo_root/.lake/build/bin/tracePair" ] ||
    setup_error "$label: missing built executable: $repo_root/.lake/build/bin/tracePair"
}

# --- pairing record helpers -------------------------------------------------

mc_header_ok() {
  local header="$1" scenario="$2" bytes_out="$3" rest
  case "$header" in
    "trace-record|"*) rest="${header#trace-record|}" ;;
    *) return 1 ;;
  esac
  record_is "$rest" scenario base exit bytes-out bytes-err || return 1
  [ "$(field scenario "$rest")" = "$scenario" ] || return 1
  [ "$(field base "$rest")" = "$mc_base" ] || return 1
  [ "$(field exit "$rest")" = "0" ] || return 1
  [ "$(field bytes-out "$rest")" = "$bytes_out" ] || return 1
  [ "$(field bytes-err "$rest")" = "0" ]
}

mc_column_ok() {
  local cols="$1" case_name="$2" arms="$3"
  [ "$cols" = "trace-column|label=arms|where=mccomposition-summary|case=${case_name}|:arms|value=${arms}" ]
}

mc_transcript_ok() {
  cmp -s "$1" "$2"
}

mc_verdict_file_ok() {
  local file="$1" scenario="$2" rest
  local -a lines=()
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] || return 1
  case "${lines[0]}" in
    "trace-pair|"*) rest="${lines[0]#trace-pair|}" ;;
    *) return 1 ;;
  esac
  record_is "$rest" verdict scenario base || return 1
  [ "$(field verdict "$rest")" = "match" ] || return 1
  [ "$(field scenario "$rest")" = "$scenario" ] || return 1
  [ "$(field base "$rest")" = "$mc_base" ]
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

mc_pair_common_detector_controls() {
  local id="$1" case_name="$2" arms="$3" expected_file="$4"
  local good_bytes verdict_file near_verdict near_header near_col near_line
  good_bytes="$(wc -c <"$expected_file" | tr -d '[:space:]')"
  verdict_file="$tmp/${id}-control-verdict.out"
  near_verdict="$tmp/${id}-control-verdict-near.out"

  mc_header_ok "trace-record|scenario=${id}|base=${mc_base}|exit=0|bytes-out=${good_bytes}|bytes-err=0" "$id" "$good_bytes" ||
    setup_error "$id: the record header detector rejected a well-formed header" \
      "the detector's own control, not the $id Then"
  for near_header in \
    "trace-record|scenario=${id}|base=${mc_base}|exit=1|bytes-out=${good_bytes}|bytes-err=0" \
    "trace-record|scenario=${id}|base=${mc_base}|exit=0|bytes-out=$((good_bytes + 1))|bytes-err=0" \
    "trace-record|scenario=${id}|base=${mc_base}|exit=0|bytes-out=${good_bytes}|bytes-err=1" \
    "trace-record|scenario=MC0|base=${mc_base}|exit=0|bytes-out=${good_bytes}|bytes-err=0" \
    "trace-record|scenario=${id}|base=other|exit=0|bytes-out=${good_bytes}|bytes-err=0"; do
    if mc_header_ok "$near_header" "$id" "$good_bytes"; then
      setup_error "$id: the record header detector accepted a near miss" \
        "header: [$near_header]" \
        "the detector's own control, not the $id Then"
    fi
  done

  mc_column_ok "trace-column|label=arms|where=mccomposition-summary|case=${case_name}|:arms|value=${arms}" "$case_name" "$arms" ||
    setup_error "$id: the arms column detector rejected a well-formed column" \
      "the detector's own control, not the $id Then"
  for near_col in \
    "trace-column|label=arms|where=mccomposition-summary|case=${case_name}|:arms|value=$((arms + 1))" \
    "trace-column|label=arms|where=mccomposition-summary|case=other|:arms|value=${arms}" \
    "trace-column|label=arms|where=mccomposition-summary|case=${case_name}|:arms|value=${arms}"$'\n'"trace-column|label=arms|where=mccomposition-summary|case=${case_name}|:arms|value=${arms}" \
    ""; do
    if mc_column_ok "$near_col" "$case_name" "$arms"; then
      setup_error "$id: the arms column detector accepted a near miss" \
        "column: [$near_col]" \
        "the detector's own control, not the $id Then"
    fi
  done

  printf '%s\n' "trace-pair|verdict=match|scenario=${id}|base=${mc_base}" >"$verdict_file"
  mc_verdict_file_ok "$verdict_file" "$id" ||
    setup_error "$id: the pair verdict detector rejected a well-formed verdict" \
      "the detector's own control, not the $id Then"
  for near_line in \
    "trace-pair|verdict=diverge|scenario=${id}|base=${mc_base}" \
    "trace-pair|verdict=match|scenario=MC0|base=${mc_base}" \
    "trace-pair|verdict=match|scenario=${id}|base=other" \
    "trace-pair|verdict=match|scenario=${id}|base=${mc_base}"$'\n'"trace-diverge|kind=stdout|line=1"; do
    printf '%s\n' "$near_line" >"$near_verdict"
    if mc_verdict_file_ok "$near_verdict" "$id"; then
      setup_error "$id: the pair verdict detector accepted a near miss" \
        "pair output: [$near_line]" \
        "the detector's own control, not the $id Then"
    fi
  done
  : >"$near_verdict"
  if mc_verdict_file_ok "$near_verdict" "$id"; then
    setup_error "$id: the pair verdict detector accepted empty output" \
      "the detector's own control, not the $id Then"
  fi
}

mc_pair_check() {
  local id="$1" case_name="$2" arms="$3" expected_file="$4"
  local artifact="$tmp/${id}.trace"
  local rec_out="$tmp/${id}-record.out" rec_err="$tmp/${id}-record.err"
  local pair_out="$tmp/${id}-pair.out" pair_err="$tmp/${id}-pair.err"
  local recorded_out="$tmp/${id}-recorded.stdout" recorded_err="$tmp/${id}-recorded.stderr"
  local status=0 expected_bytes=""

  build_pair_tools "$id"

  timeout "$watchdog_seconds" .lake/build/bin/tracePair record \
    --scenario "$id" --base "$mc_base" --out "$artifact" \
    --column "arms=mccomposition-summary|case=${case_name}|:arms" \
    -- .lake/build/bin/controls --machine-composition "$case_name" --side compiled \
    >"$rec_out" 2>"$rec_err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$id: tracePair record did not finish within ${watchdog_seconds}s"
  fi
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

  if ! mc_header_ok "$(head -n 1 "$artifact")" "$id" "$expected_bytes"; then
    then_failed "$id Then: the record artifact header does not bind scenario=$id, base=$mc_base, exit=0, bytes-out=$expected_bytes and bytes-err=0" \
      "header: $(head -n 1 "$artifact")"
  fi
  if ! mc_column_ok "$(grep '^trace-column|' "$artifact" || true)" "$case_name" "$arms"; then
    then_failed "$id Then: the declared arms column does not equal $arms for case $case_name" \
      "column lines: $(grep '^trace-column|' "$artifact" || true)"
  fi
  if ! mc_transcript_ok "$expected_file" "$recorded_out"; then
    then_failed "$id Then: the recorded compiled transcript is not byte-equal to the expected transcript" \
      "expected transcript:" "$(cat "$expected_file")" \
      "recorded transcript:" "$(cat "$recorded_out")"
  fi
  if [ -s "$recorded_err" ]; then
    then_failed "$id Then: the recorded compiled side wrote to stderr" \
      "recorded stderr: $(cat "$recorded_err")"
  fi

  status=0
  timeout "$watchdog_seconds" .lake/build/bin/tracePair pair --record "$artifact" \
    -- .lake/build/bin/controls --machine-composition "$case_name" --side reference \
    >"$pair_out" 2>"$pair_err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$id: tracePair pair did not finish within ${watchdog_seconds}s"
  fi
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
  if ! mc_verdict_file_ok "$pair_out" "$id"; then
    then_failed "$id Then: the pair verdict output does not carry exactly one verdict=match line for scenario=$id and base=$mc_base" \
      "pair stdout: [$(cat "$pair_out")]"
  fi
  if [ -s "$pair_err" ]; then
    then_failed "$id Then: tracePair pair wrote to stderr" \
      "pair stderr: $(cat "$pair_err")"
  fi
  printf '%s tracePair ok: recorded compiled transcript byte-equal to expected (%s bytes) with declared arms=%s and empty stderr; reference side paired verdict=match for scenario=%s base=%s\n' \
    "$id" "$expected_bytes" "$arms" "$id" "$mc_base"
}

# --- MC1 --------------------------------------------------------------------

mc1_detector_controls() {
  local expected_file="$1" near_file="$tmp/mc1-near.expected" good_copy="$tmp/mc1-good-copy.expected"
  cp "$expected_file" "$good_copy"
  mc_transcript_ok "$expected_file" "$good_copy" ||
    setup_error "MC1: the transcript detector rejected the expected transcript" \
      "the detector's own control, not the MC1 Then"

  sed '/step=join-wait|value=published-task/d' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC1: the transcript detector accepted a transcript missing the join-wait step" \
      "the detector's own control, not the MC1 Then"
  fi
  awk 'NR==1 { first=$0; next } NR==2 { print; print first; next } { print }' \
    "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC1: the transcript detector accepted reordered steps" \
      "the detector's own control, not the MC1 Then"
  fi
  sed 's/step=slot-read|value=none/step=slot-read|value=handle/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC1: the transcript detector accepted a wrong slot-read value" \
      "the detector's own control, not the MC1 Then"
  fi
  sed 's/|arms=6$/|arms=5/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC1: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the MC1 Then"
  fi
  sed '/step=host-done|value=completed/d' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC1: the transcript detector accepted a transcript missing host-done" \
      "the detector's own control, not the MC1 Then"
  fi
  sed 's/step=host-done|value=completed/step=host-done|value=completed\nmccomposition-step|case=reap-clean|step=extra|value=x/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC1: the transcript detector accepted an extra step" \
      "the detector's own control, not the MC1 Then"
  fi
  sed '/^mccomposition-summary|/d' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC1: the transcript detector accepted a transcript missing its arm summary" \
      "the detector's own control, not the MC1 Then"
  fi
  printf 'MC1 control: the detector accepted the expected transcript, header, arms column and verdict and rejected a missing or reordered step, a wrong slot value, a wrong arm count, a missing or extra host-done/step and a missing summary\n'
}

check_mc1() {
  local expected_file="$tmp/mc1.expected"
  cat >"$expected_file" <<'EOF'
mccomposition-step|case=reap-clean|step=join-wait|value=published-task
mccomposition-step|case=reap-clean|step=task-cancel|value=requested
mccomposition-step|case=reap-clean|step=task-settled|value=settled
mccomposition-step|case=reap-clean|step=slot-read|value=none
mccomposition-step|case=reap-clean|step=reap-return|value=clean
mccomposition-step|case=reap-clean|step=host-done|value=completed
mccomposition-summary|case=reap-clean|arms=6
EOF
  mc1_detector_controls "$expected_file"
  mc_pair_common_detector_controls MC1 reap-clean 6 "$expected_file"
  mc_pair_check MC1 reap-clean 6 "$expected_file"
  printf 'MC1 ok: the Process.reap-shaped compiled callback and reference CPS traces are byte-equal with arms=6 and verdict=match\n'
}

# --- MC2 --------------------------------------------------------------------

mc2_detector_controls() {
  local expected_file="$1" near_file="$tmp/mc2-near.expected" good_copy="$tmp/mc2-good-copy.expected"
  cp "$expected_file" "$good_copy"
  mc_transcript_ok "$expected_file" "$good_copy" ||
    setup_error "MC2: the transcript detector rejected the expected transcript" \
      "the detector's own control, not the MC2 Then"

  sed 's/step=teardown|value=refused/step=teardown|value=clean/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC2: the transcript detector accepted a wrong teardown value" \
      "the detector's own control, not the MC2 Then"
  fi
  sed 's/step=host-failed|value=teardownRefused/step=host-failed|value=host-done\nmccomposition-step|case=reap-teardown|step=host-done|value=completed/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC2: the transcript detector accepted a near-miss transcript carrying host-done|value=completed" \
      "the detector's own control, not the MC2 Then"
  fi
  sed '/step=host-failed|value=teardownRefused/d' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC2: the transcript detector accepted a transcript missing the host-failed arm" \
      "the detector's own control, not the MC2 Then"
  fi
  sed 's/step=slot-read|value=handle/step=slot-read|value=none/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC2: the transcript detector accepted a wrong slot-read value" \
      "the detector's own control, not the MC2 Then"
  fi
  sed 's/|arms=6$/|arms=7/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC2: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the MC2 Then"
  fi
  sed '/^mccomposition-summary|/d' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC2: the transcript detector accepted a transcript missing its arm summary" \
      "the detector's own control, not the MC2 Then"
  fi
  printf 'MC2 control: the detector accepted the expected transcript, header, arms column and verdict and rejected a wrong teardown value, a host-done near miss, a missing host-failed arm, a wrong slot value, a wrong arm count and a missing summary\n'
}

check_mc2() {
  local expected_file="$tmp/mc2.expected"
  cat >"$expected_file" <<'EOF'
mccomposition-step|case=reap-teardown|step=join-wait|value=published-task
mccomposition-step|case=reap-teardown|step=task-cancel|value=requested
mccomposition-step|case=reap-teardown|step=task-settled|value=settled
mccomposition-step|case=reap-teardown|step=slot-read|value=handle
mccomposition-step|case=reap-teardown|step=teardown|value=refused
mccomposition-step|case=reap-teardown|step=host-failed|value=teardownRefused
mccomposition-summary|case=reap-teardown|arms=6
EOF
  mc2_detector_controls "$expected_file"
  mc_pair_common_detector_controls MC2 reap-teardown 6 "$expected_file"
  mc_pair_check MC2 reap-teardown 6 "$expected_file"
  if grep -q 'step=host-done' "$tmp/MC2-recorded.stdout"; then
    then_failed "MC2 Then: the teardown transcript contains a host-done arm" \
      "recorded transcript: $(cat "$tmp/MC2-recorded.stdout")"
  fi
  if ! grep -q 'step=host-failed|value=teardownRefused' "$tmp/MC2-recorded.stdout"; then
    then_failed "MC2 Then: the teardown transcript is missing the typed host-failed constructor match" \
      "recorded transcript: $(cat "$tmp/MC2-recorded.stdout")"
  fi
  printf 'MC2 ok: the Process.reap-shaped compiled callback and reference CPS teardown traces are byte-equal with arms=6 and verdict=match, with host-failed teardownRefused and no host-done arm\n'
}

# --- MC3 --------------------------------------------------------------------

mc3_dump_ok() {
  local dump="$1" cb_st cb_step cb_run host_st host_step host_run
  local cb_st_flat cb_step_flat cb_run_flat host_st_flat host_step_flat host_run_flat
  local sig flat target

  cb_st="$(mc_block '^(private )?inductive McDump[.]mcHost[.]inspect[.]St([ ]|$)' "$dump")"
  cb_step="$(mc_block '^(private )?(def|partial def) McDump[.]mcHost[.]inspect[.]step([ ]|$)' "$dump")"
  cb_run="$(mc_block '^(private )?def McDump[.]mcHost[.]inspect[.]run([ ]|$)' "$dump")"
  host_st="$(mc_block '^(private )?inductive McDump[.]mcHost[.]St([ ]|$)' "$dump")"
  host_step="$(mc_block '^(private )?(def|partial def) McDump[.]mcHost[.]step([ ]|$)' "$dump")"
  host_run="$(mc_block '^(private )?def McDump[.]mcHost[.]run([ ]|$)' "$dump")"
  [ -n "$cb_st" ] && [ -n "$cb_step" ] && [ -n "$cb_run" ] || return 1
  [ -n "$host_st" ] && [ -n "$host_step" ] && [ -n "$host_run" ] || return 1

  cb_st_flat="$(mc_flat "$(mc_norm "$cb_st")")"
  cb_step_flat="$(mc_flat "$(mc_norm "$cb_step")")"
  cb_run_flat="$(mc_flat "$(mc_norm "$cb_run")")"
  host_st_flat="$(mc_flat "$(mc_norm "$host_st")")"
  host_step_flat="$(mc_flat "$(mc_norm "$host_step")")"
  host_run_flat="$(mc_flat "$(mc_norm "$host_run")")"

  # 1. Callback state 0 constructor: captured enclosing parameters in authored order, then the
  #    direct continuations and abort destination; the connection and unused parameter are absent.
  case "$cb_st_flat" in
    *"McDump.mcHost.inspect.St.s0 : "*" → McDump.mcHost.inspect.St"*) ;;
    *) return 1 ;;
  esac
  sig="${cb_st_flat#*McDump.mcHost.inspect.St.s0 : }"
  sig="${sig% → McDump.mcHost.inspect.St}"
  local -a fields=()
  mapfile -t fields < <(mc_arrows "$sig")
  [ "${#fields[@]}" -eq 7 ] || return 1
  [ "${fields[0]}" = "Nat" ] || return 1
  [ "${fields[1]}" = "Bool" ] || return 1
  [ "${fields[2]}" = "McDump.McRecorder" ] || return 1
  [ "${fields[3]}" = "(Task.Item → BaseIO Unit)" ] || return 1
  [ "${fields[4]}" = "(Nat → IO Unit)" ] || return 1
  [ "${fields[5]}" = "(McDump.McSessionError → IO Unit)" ] || return 1
  [ "${fields[6]}" = "Async.AbortDestination" ] || return 1

  # 2. Callback step: same raise instances and signature, direct `__asyncDone`/`__asyncFail`
  #    applications on the return and throw branches (not `.done`/`.fail` fields).
  case "$cb_step_flat" in
    "def McDump.mcHost.inspect.step : [Runtime.IntoRaise McDump.McSessionError] → [Runtime.OutOfRaise McDump.McSessionError] → Unit → Task.Local → McDump.mcHost.inspect.St → IO Unit :="*) ;;
    *) return 1 ;;
  esac
  case "$cb_step_flat" in
    *"fun [Runtime.IntoRaise McDump.McSessionError] [Runtime.OutOfRaise McDump.McSessionError] c __asyncLocal st =>"*) ;;
    *) return 1 ;;
  esac
  case "$cb_step_flat" in
    *"| McDump.mcHost.inspect.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort =>"*) ;;
    *) return 1 ;;
  esac
  case "$cb_step_flat" in
    *"if beta = true then __asyncDone alpha else __asyncFail McDump.McSessionError.sessionRefused"*) ;;
    *) return 1 ;;
  esac
  if printf '%s\n' "$cb_step_flat" | grep -Eq '__asyncDone[.]|__asyncFail[.]'; then
    return 1
  fi

  # 3. Callback run: direct continuation parameters and the state-0 application in field order.
  case "$cb_run_flat" in
    "def McDump.mcHost.inspect.run : [Runtime.IntoRaise McDump.McSessionError] → [Runtime.OutOfRaise McDump.McSessionError] → Unit → Task.Local → Nat → Bool → McDump.McRecorder → (Task.Item → BaseIO Unit) → (Nat → IO Unit) → (McDump.McSessionError → IO Unit) → Async.AbortDestination → IO Unit :="*) ;;
    *) return 1 ;;
  esac
  case "$cb_run_flat" in
    *"c __asyncLocal alpha beta rec push __asyncDone __asyncFail __asyncAbort =>"*) ;;
    *) return 1 ;;
  esac
  case "$cb_run_flat" in
    *"McDump.mcHost.inspect.step c __asyncLocal (McDump.mcHost.inspect.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort)"*) ;;
    *) return 1 ;;
  esac

  # 4. No callback declaration constructs or names a CompletionOf cell, RawCell or Task.EAsync;
  #    the host declarations retain CompletionOf where the normal async-def form uses it.
  local block
  for block in "$cb_st_flat" "$cb_step_flat" "$cb_run_flat"; do
    if printf '%s\n' "$block" | grep -Eq 'CompletionOf|RawCell|EAsync'; then
      return 1
    fi
  done
  case "$host_st_flat" in
    *"Async.CompletionOf McDump.McSessionError Nat"*) ;;
    *) return 1 ;;
  esac
  case "$host_run_flat" in
    *"Async.CompletionOf McDump.McSessionError Nat"*) ;;
    *) return 1 ;;
  esac

  # 5. Host state 0 invokes the callback run directly with connection, captures in authored order,
  #    a done continuation, a host-fail continuation and the host's __asyncAbort; no cell/spawn/unscoped.
  local arm arm_flat callee tail
  arm="$(mc_arm s0 "$host_step")"
  [ -n "$arm" ] || return 1
  arm_flat="$(mc_flat "$(mc_norm "$arm")")"
  callee="McDump.mcHost.inspect.run"
  local -a args=()
  mapfile -t args < <(mc_call_args "$arm_flat" "$callee" || true)
  [ "${#args[@]}" -eq 9 ] || return 1
  [ "${args[0]}" = "c" ] || return 1
  [ "${args[1]}" = "__asyncLocal" ] || return 1
  [ "${args[2]}" = "alpha" ] || return 1
  [ "${args[3]}" = "beta" ] || return 1
  [ "${args[4]}" = "rec" ] || return 1
  [ "${args[5]}" = "push" ] || return 1
  case "${args[6]}" in
    "(fun "*"=>"*"__asyncDone.done "*) ;;
    *) return 1 ;;
  esac
  case "${args[7]}" in
    "(fun "*"=>"*"__asyncDone.fail "*) ;;
    *) return 1 ;;
  esac
  [ "${args[8]}" = "__asyncAbort" ] || return 1
  case "$arm_flat" in
    *"McDump.mcHost.inspect.run "*) ;;
    *) return 1 ;;
  esac
  tail="${arm_flat#*McDump.mcHost.inspect.run }"
  if printf '%s\n' "$tail" | grep -Eq 'CompletionOf|RawCell|EAsync|[.]spawn|AbortDestination[.]unscoped'; then
    return 1
  fi
  return 0
}

mc3_surface_ok() {
  local out="$1" flat
  flat="$(mc_flat "$(mc_norm "$out")")"
  case "$flat" in
    *"McDump.mcHost.inspect.St : Type"*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"McDump.mcHost.inspect.step [Runtime.IntoRaise McDump.McSessionError] [Runtime.OutOfRaise McDump.McSessionError] (c : Unit) (__asyncLocal : Task.Local) : McDump.mcHost.inspect.St → IO Unit"*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"McDump.mcHost.inspect.run [Runtime.IntoRaise McDump.McSessionError] [Runtime.OutOfRaise McDump.McSessionError] (c : Unit) (__asyncLocal : Task.Local) (alpha : Nat) (beta : Bool) (rec : McDump.McRecorder) (push : Task.Item → BaseIO Unit) (__asyncDone : Nat → IO Unit) (__asyncFail : McDump.McSessionError → IO Unit) (__asyncAbort : Async.AbortDestination) : IO Unit"*) ;;
    *) return 1 ;;
  esac
}

mc3_detector_controls() {
  local good near
  good="$(cat <<'EOF'
inductive McDump.mcHost.inspect.St : Type
number of parameters: 0
constructors:
McDump.mcHost.inspect.St.s0 : Nat → Bool → McDump.McRecorder → (Task.Item → BaseIO Unit) → (Nat → IO Unit) → (McDump.McSessionError → IO Unit) → Async.AbortDestination → McDump.mcHost.inspect.St
def McDump.mcHost.inspect.step : [Runtime.IntoRaise McDump.McSessionError] → [Runtime.OutOfRaise McDump.McSessionError] → Unit → Task.Local → McDump.mcHost.inspect.St → IO Unit :=
fun [Runtime.IntoRaise McDump.McSessionError] [Runtime.OutOfRaise McDump.McSessionError] c __asyncLocal st =>
  match st with
  | McDump.mcHost.inspect.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort =>
    Async.Machine.awaitOp { «local» := __asyncLocal, push := push } (Task.Async.ofIO (rec.note "inspect")) (fun _marked => if beta = true then __asyncDone alpha else __asyncFail McDump.McSessionError.sessionRefused) fun e => __asyncFail (Runtime.IntoRaise.ofIOError e)
def McDump.mcHost.inspect.run : [Runtime.IntoRaise McDump.McSessionError] → [Runtime.OutOfRaise McDump.McSessionError] → Unit → Task.Local → Nat → Bool → McDump.McRecorder → (Task.Item → BaseIO Unit) → (Nat → IO Unit) → (McDump.McSessionError → IO Unit) → Async.AbortDestination → IO Unit :=
fun [Runtime.IntoRaise McDump.McSessionError] [Runtime.OutOfRaise McDump.McSessionError] c __asyncLocal alpha beta rec push __asyncDone __asyncFail __asyncAbort =>
  McDump.mcHost.inspect.step c __asyncLocal (McDump.mcHost.inspect.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort)
inductive McDump.mcHost.St : Type
number of parameters: 0
constructors:
McDump.mcHost.St.s0 : Nat → String → Bool → McDump.McRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf McDump.McSessionError Nat → Async.AbortDestination → McDump.mcHost.St
def McDump.mcHost.step : [Runtime.IntoRaise McDump.McSessionError] → [Runtime.OutOfRaise McDump.McSessionError] → Unit → Task.Local → McDump.mcHost.St → IO Unit :=
fun [Runtime.IntoRaise McDump.McSessionError] [Runtime.OutOfRaise McDump.McSessionError] c __asyncLocal st =>
  match st with
  | McDump.mcHost.St.s0 alpha unused beta rec push __asyncDone __asyncAbort =>
    McDump.mcHost.inspect.run c __asyncLocal alpha beta rec push (fun v => do __asyncDone.done v pure ()) (fun e => __asyncDone.fail e) __asyncAbort
def McDump.mcHost.run : [Runtime.IntoRaise McDump.McSessionError] → [Runtime.OutOfRaise McDump.McSessionError] → Unit → Nat → String → Bool → McDump.McRecorder → (Task.Item → BaseIO Unit) → Async.CompletionOf McDump.McSessionError Nat → IO Unit :=
fun [Runtime.IntoRaise McDump.McSessionError] [Runtime.OutOfRaise McDump.McSessionError] c alpha unused beta rec push __asyncDone =>
  McDump.mcHost.step c { } (McDump.mcHost.St.s0 alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped)
EOF
)"
  mc3_dump_ok "$good" ||
    setup_error "MC3: the dump detector rejected a well-formed generated dump" \
      "the detector's own control, not the MC3 Then"

  near="${good/St.s0 : Nat → Bool →/St.s0 : Bool → Nat →}"
  if mc3_dump_ok "$near"; then
    setup_error "MC3: the dump detector accepted reordered captured fields" \
      "the detector's own control, not the MC3 Then"
  fi
  near="${good/St.s0 : Nat → Bool → McDump.McRecorder → (Task.Item → BaseIO Unit) → (Nat → IO Unit)/St.s0 : Nat → Bool → McDump.McRecorder → (Nat → IO Unit)}"
  if mc3_dump_ok "$near"; then
    setup_error "MC3: the dump detector accepted a callback state missing the push capture" \
      "the detector's own control, not the MC3 Then"
  fi
  near="${good/St.s0 : Nat → Bool →/St.s0 : Unit → Nat → Bool → String →}"
  if mc3_dump_ok "$near"; then
    setup_error "MC3: the dump detector accepted the connection or unused parameter as a state field" \
      "the detector's own control, not the MC3 Then"
  fi
  near="${good/McDump.mcHost.inspect.step c __asyncLocal (McDump/McDump.mcHost.inspect.step CompletionOf c __asyncLocal (McDump}"
  if mc3_dump_ok "$near"; then
    setup_error "MC3: the dump detector accepted CompletionOf in a callback declaration" \
      "the detector's own control, not the MC3 Then"
  fi
  near="${good/then __asyncDone alpha else __asyncFail McDump.McSessionError.sessionRefused/then __asyncDone.done alpha else __asyncFail.fail McDump.McSessionError.sessionRefused}"
  if mc3_dump_ok "$near"; then
    setup_error "MC3: the dump detector accepted .done/.fail fields in the callback step" \
      "the detector's own control, not the MC3 Then"
  fi
  near="${good/→ (McDump.McSessionError → IO Unit) → Async.AbortDestination → IO Unit :=/→ Async.AbortDestination → IO Unit :=}"
  if mc3_dump_ok "$near"; then
    setup_error "MC3: the dump detector accepted a callback run missing the direct fail continuation" \
      "the detector's own control, not the MC3 Then"
  fi
  near="${good/McDump.mcHost.inspect.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort)/McDump.mcHost.inspect.St.s0 beta alpha rec push __asyncDone __asyncFail __asyncAbort)}"
  if mc3_dump_ok "$near"; then
    setup_error "MC3: the dump detector accepted a callback run passing state-0 fields out of order" \
      "the detector's own control, not the MC3 Then"
  fi
  for forbidden in 'CompletionOf.mk' 'RawCell.new' 'foo.spawn' 'Task.EAsync' 'AbortDestination.unscoped'; do
    near="${good/(fun e => __asyncDone.fail e)/(fun e => __asyncDone.fail ($forbidden) e)}"
    if mc3_dump_ok "$near"; then
      setup_error "MC3: the dump detector accepted a host call carrying forbidden construction [$forbidden]" \
        "the detector's own control, not the MC3 Then"
    fi
  done
  near="${good//Async.CompletionOf McDump.McSessionError Nat → /}"
  if mc3_dump_ok "$near"; then
    setup_error "MC3: the dump detector accepted host declarations without CompletionOf" \
      "the detector's own control, not the MC3 Then"
  fi
  printf 'MC3 control: the dump detector accepted a well-formed generated dump and rejected a field reorder, missing capture, connection/unused field, CompletionOf in a callback declaration, .done/.fail in callback step, missing direct continuation, out-of-order state-0 application, host calls carrying CompletionOf/RawCell.new/.spawn/Task.EAsync/AbortDestination.unscoped, and host declarations without CompletionOf\n'
}

check_mc3() {
  local status=0 dump_out="" surface_out=""
  local surface_file="$tmp/McCompositionSurface.lean"

  mc3_detector_controls
  build_library MC3

  dump_out="$(timeout "$build_watchdog_seconds" lake env lean tests/machine-composition/mc-dump.lean 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC3: the dump module elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MC3 Then: the tracked dump module did not elaborate" \
      "$(tail -n 60 <<<"$dump_out")"
  fi
  if ! mc3_dump_ok "$dump_out"; then
    then_failed "MC3 Then: the generated declarations do not carry the captured-parameter, direct-continuation and no-CompletionOf relations" \
      "generated declaration dump:" "$dump_out"
  fi

  {
    printf '%s\n' 'module' '' 'public import LeanIn' 'public import LeanIn.Async' '' 'open LeanIn' ''
    printf '%s\n' 'namespace McDump' '' 'public section' '' \
      'inductive McSessionError where' '  | sessionRefused' '' \
      'instance : LeanIn.Runtime.IntoRaise McSessionError where' '  ofIOError _ := .sessionRefused' '' \
      'instance : LeanIn.Runtime.OutOfRaise McSessionError where' '  toIOError' \
      '    | .sessionRefused => .userError "McSessionError.sessionRefused"' '' \
      'structure McRecorder where' '  label : String' '' \
      'def McRecorder.note (_ : McRecorder) (_ : String) : IO Unit := pure ()' '' \
      'async def mcHost (c : Unit) (alpha : Nat) (unused : String) (beta : Bool)' \
      '    (rec : McRecorder) (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises McSessionError := do' \
      '  callback inspect : Nat := do' \
      '    let _marked : Unit := await (LeanIn.Async.awaitOp push' \
      '      (LeanIn.Task.Async.ofIO (rec.note "inspect")))' \
      '    if beta then' \
      '      return alpha' \
      '    else' \
      '      throw McSessionError.sessionRefused' \
      '  let v : Nat := await (callback inspect)' \
      '  return v' '' \
      'end' '' 'end McDump' '' \
      '#check McDump.mcHost.inspect.St' \
      '#check McDump.mcHost.inspect.step' \
      '#check McDump.mcHost.inspect.run' \
      'example : Type := McDump.mcHost.inspect.St' \
      'example : Unit → LeanIn.Task.Local → McDump.mcHost.inspect.St → IO Unit := McDump.mcHost.inspect.step' \
      'example : Unit → LeanIn.Task.Local → Nat → Bool → McDump.McRecorder → (LeanIn.Task.Item → BaseIO Unit) →' \
      '    (Nat → IO Unit) → (McDump.McSessionError → IO Unit) → LeanIn.Async.AbortDestination → IO Unit :=' \
      '  McDump.mcHost.inspect.run'
  } >"$surface_file"

  status=0
  surface_out="$(timeout "$build_watchdog_seconds" lake env lean "$surface_file" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC3: the surface companion elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MC3 Then: the surface companion did not elaborate the callback family at the public boundary" \
      "$(tail -n 60 <<<"$surface_out")"
  fi
  if ! mc3_surface_ok "$surface_out"; then
    then_failed "MC3 Then: the surface companion output does not ascribe the callback St/step/run signatures" \
      "surface output (tail): $(tail -n 80 <<<"$surface_out")"
  fi
  printf 'MC3 ok: callback state 0 carries captures in authored order then direct continuations and no CompletionOf; step applies __asyncDone/__asyncFail directly; run takes direct continuations and calls state 0 in field order; host invocation calls inspect.run with connection, captures, done, host fail and __asyncAbort; public surface ascribes all three declarations\n'
}

# --- MC4 --------------------------------------------------------------------

mc4_detector_controls() {
  local expected_file="$1" near_file="$tmp/mc4-near.expected" good_copy="$tmp/mc4-good-copy.expected"
  cp "$expected_file" "$good_copy"
  mc_transcript_ok "$expected_file" "$good_copy" ||
    setup_error "MC4: the transcript detector rejected the expected transcript" \
      "the detector's own control, not the MC4 Then"
  for near_cmd in \
    's/step=direct-outcome|value=error:callbackRefused/step=direct-outcome|value=error:sessionRefused/' \
    's/step=direct-outcome|value=error:callbackRefused/step=direct-outcome|value=ok/' \
    's/step=callee-outcome|value=error:calleeRefused/step=callee-outcome|value=ok/' \
    '/step=clean-after-callback|value=returned/d' \
    '/step=clean-outcome|value=ok/d' \
    's/|arms=4$/|arms=3/' \
    's/^mccomposition-summary|case=raise-share|/mccomposition-summary|case=other|/'; do
    sed "$near_cmd" "$expected_file" >"$near_file"
    if mc_transcript_ok "$expected_file" "$near_file"; then
      setup_error "MC4: the transcript detector accepted a near miss" \
        "sed: $near_cmd" \
        "the detector's own control, not the MC4 Then"
    fi
  done
  awk 'NR==1 { print; print "mccomposition-step|case=raise-share|step=direct-after|value=continued"; next } { print }' \
    "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC4: the transcript detector accepted an extra direct-after arm" \
      "the detector's own control, not the MC4 Then"
  fi
  awk 'NR==2 { print; print "mccomposition-step|case=raise-share|step=callee-after|value=continued"; next } { print }' \
    "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC4: the transcript detector accepted an extra callee-after arm" \
      "the detector's own control, not the MC4 Then"
  fi
  printf 'MC4 control: the detector accepted the expected raise-share transcript and rejected a wrong constructor, ok instead of error, extra direct-after/callee-after arms, missing clean control arms, a wrong arm count and a wrong summary case\n'
}

check_mc4() {
  local expected_file="$tmp/mc4.expected"
  local out="$tmp/mc4.stdout" err="$tmp/mc4.stderr" status=0
  cat >"$expected_file" <<'EOF'
mccomposition-step|case=raise-share|step=direct-outcome|value=error:callbackRefused
mccomposition-step|case=raise-share|step=callee-outcome|value=error:calleeRefused
mccomposition-step|case=raise-share|step=clean-after-callback|value=returned
mccomposition-step|case=raise-share|step=clean-outcome|value=ok
mccomposition-summary|case=raise-share|arms=4
EOF
  mc4_detector_controls "$expected_file"
  build_controls MC4

  timeout "$watchdog_seconds" .lake/build/bin/controls --machine-composition raise-share --side compiled \
    >"$out" 2>"$err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC4: the controls invocation did not finish within ${watchdog_seconds}s"
  fi
  if [ "$status" -eq 2 ]; then
    setup_error "MC4: controls reported a setup/usage failure (exit 2)" \
      "stdout: [$(cat "$out")]" "stderr: [$(cat "$err")]"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MC4 Then: controls --machine-composition raise-share --side compiled exited $status, expected 0" \
      "stdout: [$(cat "$out")]" "stderr: [$(cat "$err")]"
  fi
  if [ -s "$err" ]; then
    then_failed "MC4 Then: controls --machine-composition raise-share wrote to stderr" \
      "stderr: [$(cat "$err")]"
  fi
  if ! mc_transcript_ok "$expected_file" "$out"; then
    then_failed "MC4 Then: the raise-share transcript is not byte-equal to the expected transcript" \
      "expected transcript:" "$(cat "$expected_file")" \
      "recorded transcript:" "$(cat "$out")"
  fi
  if grep -Eq 'step=(direct-after|callee-after)' "$out"; then
    then_failed "MC4 Then: an error host recorded a post-callback continuation arm" \
      "recorded transcript: $(cat "$out")"
  fi
  printf 'MC4 ok: direct and same-family callee callback throws reach the enclosing typed fail channel as callbackRefused and calleeRefused with post-callback arms absent, while the clean host records clean-after-callback and clean-outcome ok, arms=4\n'
}

# --- MC5 --------------------------------------------------------------------

mc5_cross_raise_ok() {
  local flat="$1"
  local tick='`'
  local p1='callback `reap` in `async def `mcCrossHost`` awaits machine `'
  case "$flat" in
    *"$p1"*) ;;
    *) return 1 ;;
  esac
  local rest="${flat#*"$p1"}"
  case "$rest" in
    *"$tick"*) ;;
    *) return 1 ;;
  esac
  local callee="${rest%%$tick*}"
  case "$callee" in
    *mcCrossCallee.run*) ;;
    *) return 1 ;;
  esac
  rest="${rest#*$tick}"
  local p_raises=' with a different raise type: the enclosing declaration raises `'
  case "$rest" in
    "$p_raises"*) rest="${rest#"$p_raises"}" ;;
    *) return 1 ;;
  esac
  case "$rest" in
    *"$tick"*) ;;
    *) return 1 ;;
  esac
  local enclosing="${rest%%$tick*}"
  [ "$enclosing" = "McSessionError" ] || return 1
  rest="${rest#*$tick}"
  local p_callee=' while the callee raises `'
  case "$rest" in
    "$p_callee"*) rest="${rest#"$p_callee"}" ;;
    *) return 1 ;;
  esac
  case "$rest" in
    *"$tick"*) ;;
    *) return 1 ;;
  esac
  local callee_raise="${rest%%$tick*}"
  [ "$callee_raise" = "McConverseError" ] || return 1
  rest="${rest#*$tick}"
  local boundary=' — a callback shares the enclosing machine family'\''s raise type and a differing raise type is refused'
  case "$rest" in
    "$boundary"*) return 0 ;;
    *) return 1 ;;
  esac
}

mc5_cross_throw_ok() {
  local flat="$1"
  local p1='error: Application type mismatch: The argument McConverseError.teardownRefused has type '
  case "$flat" in
    *"$p1"*) ;;
    *) return 1 ;;
  esac
  local rest="${flat#*"$p1"}"
  case "$rest" in
    "McConverseError but is expected to have type McSessionError in the application __asyncFail McConverseError.teardownRefused"*) return 0 ;;
    *) return 1 ;;
  esac
}

mc5_detector_controls() {
  local good near
  good='error: async: callback `reap` in `async def `mcCrossHost`` awaits machine `McCm.mcCrossCallee.run` with a different raise type: the enclosing declaration raises `McSessionError` while the callee raises `McConverseError` — a callback shares the enclosing machine family'\''s raise type and a differing raise type is refused'
  mc5_cross_raise_ok "$good" ||
    setup_error "MC5: the cross-raise refusal detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MC5 Then"
  for near in \
    'error: async: callback `reap` in `async def `mcCrossHost`` awaits machine `McCm.mcCrossCallee.run` with a different raise type: the enclosing declaration raises `McConverseError` while the callee raises `McSessionError` — a callback shares the enclosing machine family'\''s raise type and a differing raise type is refused' \
    'error: async: callback `other` in `async def `mcCrossHost`` awaits machine `McCm.mcCrossCallee.run` with a different raise type: the enclosing declaration raises `McSessionError` while the callee raises `McConverseError` — a callback shares the enclosing machine family'\''s raise type and a differing raise type is refused' \
    'error: async: callback `reap` in `async def `mcCrossHost`` awaits machine `McCm.mcCrossOther.run` with a different raise type: the enclosing declaration raises `McSessionError` while the callee raises `McConverseError` — a callback shares the enclosing machine family'\''s raise type and a differing raise type is refused' \
    'error: async: callback `reap` in `async def `mcCrossHost`` awaits machine `McCm.mcCrossCallee.run` with a different raise type: the enclosing declaration raises `McSessionError` while the callee raises `McConverseError`' \
    'callback reap McSessionError McConverseError mcCrossCallee.run'; do
    if mc5_cross_raise_ok "$near"; then
      setup_error "MC5: the cross-raise refusal detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the MC5 Then"
    fi
  done
  good='error: Application type mismatch: The argument McConverseError.teardownRefused has type McConverseError but is expected to have type McSessionError in the application __asyncFail McConverseError.teardownRefused'
  mc5_cross_throw_ok "$good" ||
    setup_error "MC5: the cross-throw refusal detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MC5 Then"
  for near in \
    'error: Application type mismatch: The argument McConverseError.teardownRefused has type McSessionError but is expected to have type McConverseError in the application __asyncFail McConverseError.teardownRefused' \
    'error: Application type mismatch: The argument McConverseError.other has type McConverseError but is expected to have type McSessionError in the application __asyncFail McConverseError.other' \
    'error: Application type mismatch: The argument McConverseError.teardownRefused has type McConverseError in the application __asyncFail McConverseError.teardownRefused' \
    'error: Application type mismatch: The argument McConverseError.teardownRefused has type McConverseError but is expected to have type McSessionError' \
    'McConverseError McSessionError teardownRefused __asyncFail'; do
    if mc5_cross_throw_ok "$near"; then
      setup_error "MC5: the cross-throw refusal detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the MC5 Then"
    fi
  done
  printf 'MC5 control: the cross-raise and cross-throw refusal detectors accepted well-formed diagnostics and rejected swapped raise types, a wrong callback/callee, a missing boundary statement, a wrong or missing constructor/expected type, a missing application context and tokens without the relation\n'
}

check_mc5() {
  local status=0 out="" flat=""
  mc5_detector_controls
  build_library MC5

  status=0
  out="$(timeout "$build_watchdog_seconds" lake env lean tests/machine-composition/mc-cross-raise-await.lean 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC5: the cross-raise-await probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -eq 0 ]; then
    then_failed "MC5 Then: mc-cross-raise-await.lean elaborated; the callback cross-family await must be refused" \
      "output: $out"
  fi
  flat="$(mc_flat "$out")"
  if ! mc5_cross_raise_ok "$flat"; then
    then_failed "MC5 Then: the cross-family callback await diagnostic does not name callback reap, enclosing mcCrossHost, callee mcCrossCallee.run, McSessionError, McConverseError and the one-raise-type-per-family boundary" \
      "diagnostic output: $(tail -n 40 <<<"$out")"
  fi

  status=0
  out="$(timeout "$build_watchdog_seconds" lake env lean tests/machine-composition/mc-cross-throw.lean 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC5: the cross-throw probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -eq 0 ]; then
    then_failed "MC5 Then: mc-cross-throw.lean elaborated; a callback throw of the wrong raise type must be refused" \
      "output: $out"
  fi
  flat="$(mc_flat "$out")"
  if ! mc5_cross_throw_ok "$flat"; then
    then_failed "MC5 Then: the wrong-typed throw diagnostic does not relate McConverseError.teardownRefused to the expected McSessionError fail channel through __asyncFail" \
      "diagnostic output: $(tail -n 40 <<<"$out")"
  fi

  status=0
  out="$(timeout "$build_watchdog_seconds" lake env lean tests/machine-composition/mc-same-raise.lean 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC5: the same-family control elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MC5 Then: the same-family control mc-same-raise.lean did not elaborate" \
      "$(tail -n 40 <<<"$out")"
  fi
  printf 'MC5 ok: the cross-family callback await is refused naming reap, mcCrossHost, mcCrossCallee.run, McSessionError, McConverseError and the raise-sharing boundary; the wrong-typed callback throw is refused relating McConverseError.teardownRefused to McSessionError through __asyncFail; the same-family control elaborates\n'
}

# --- MC6 --------------------------------------------------------------------

mc6_nested_ok() {
  local flat="$1"
  local good='error: async: callback declarations are top-level items of the enclosing `async def` — nested `callback inner` is not allowed'
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mc6_duplicate_ok() {
  local flat="$1"
  local good='error: async: duplicate callback `reap` — callback names must be unique in the enclosing `async def`'
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mc6_unknown_ok() {
  local flat="$1"
  local good='error: async: unknown callback `missing` — no `callback missing` declaration in this `async def`'
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mc6_args_ok() {
  local flat="$1"
  local good='error: async: callback invocation `callback reap extra` takes no arguments — await `(callback <name>)` only; captures are implicit parameters'
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mc6_local_ok() {
  local flat="$1"
  local good="error: async: callback \`useLocal\` captures enclosing local \`localNote\` — this cut captures only the enclosing declaration's authored parameters"
  case "$flat" in *"$good"*) return 0 ;; *) return 1 ;; esac
}

mc6_cycle_ok() {
  local flat="$1"
  local p1='error: async: callback invocation forms a cycle among '
  local boundary=' — a callback cannot invoke itself directly or through another callback'
  local rest names
  case "$flat" in
    *"$p1"*) ;;
    *) return 1 ;;
  esac
  rest="${flat#*"$p1"}"
  case "$rest" in
    *"$boundary"*) ;;
    *) return 1 ;;
  esac
  names="${rest%%"$boundary"*}"
  case "$names" in
    '`first`, `second`' | '`second`, `first`') return 0 ;;
    *) return 1 ;;
  esac
}

mc6_detector_controls() {
  local good near
  mc6_nested_ok 'error: async: callback declarations are top-level items of the enclosing `async def` — nested `callback inner` is not allowed' ||
    setup_error "MC6: the nested-callback detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MC6 Then"
  for near in \
    'error: async: callback declarations are top-level items of the enclosing `async def` — nested `callback other` is not allowed' \
    'error: async: nested `callback inner` is not allowed' \
    'callback inner top-level items async def'; do
    if mc6_nested_ok "$near"; then
      setup_error "MC6: the nested-callback detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the MC6 Then"
    fi
  done
  mc6_duplicate_ok 'error: async: duplicate callback `reap` — callback names must be unique in the enclosing `async def`' ||
    setup_error "MC6: the duplicate-name detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MC6 Then"
  for near in \
    'error: async: duplicate callback `other` — callback names must be unique in the enclosing `async def`' \
    'error: async: duplicate callback `reap`' \
    'duplicate callback reap unique names async def'; do
    if mc6_duplicate_ok "$near"; then
      setup_error "MC6: the duplicate-name detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the MC6 Then"
    fi
  done
  mc6_unknown_ok 'error: async: unknown callback `missing` — no `callback missing` declaration in this `async def`' ||
    setup_error "MC6: the unknown-callback detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MC6 Then"
  for near in \
    'error: async: unknown callback `other` — no `callback other` declaration in this `async def`' \
    'error: async: unknown callback `missing` — no `callback other` declaration in this `async def`' \
    'error: async: unknown callback `missing`' \
    'unknown callback missing declaration async def'; do
    if mc6_unknown_ok "$near"; then
      setup_error "MC6: the unknown-callback detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the MC6 Then"
    fi
  done
  mc6_args_ok 'error: async: callback invocation `callback reap extra` takes no arguments — await `(callback <name>)` only; captures are implicit parameters' ||
    setup_error "MC6: the arguments detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MC6 Then"
  for near in \
    'error: async: callback invocation `callback reap` takes no arguments — await `(callback <name>)` only; captures are implicit parameters' \
    'error: async: callback invocation `callback reap extra` takes no arguments' \
    'error: async: callback invocation `callback reap extra` takes no arguments — await `(callback <name>)` only' \
    'callback reap extra takes no arguments'; do
    if mc6_args_ok "$near"; then
      setup_error "MC6: the arguments detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the MC6 Then"
    fi
  done
  mc6_local_ok "error: async: callback \`useLocal\` captures enclosing local \`localNote\` — this cut captures only the enclosing declaration's authored parameters" ||
    setup_error "MC6: the local-capture detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MC6 Then"
  for near in \
    "error: async: callback \`useOther\` captures enclosing local \`localNote\` — this cut captures only the enclosing declaration's authored parameters" \
    "error: async: callback \`useLocal\` captures enclosing local \`otherLocal\` — this cut captures only the enclosing declaration's authored parameters" \
    "error: async: callback \`useLocal\` captures enclosing local \`localNote\`" \
    "callback useLocal localNote authored parameters"; do
    if mc6_local_ok "$near"; then
      setup_error "MC6: the local-capture detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the MC6 Then"
    fi
  done
  mc6_cycle_ok 'error: async: callback invocation forms a cycle among `first`, `second` — a callback cannot invoke itself directly or through another callback' ||
    setup_error "MC6: the cycle detector rejected a well-formed diagnostic" \
      "the detector's own control, not the MC6 Then"
  for near in \
    'error: async: callback invocation forms a cycle among `first`, `third` — a callback cannot invoke itself directly or through another callback' \
    'error: async: callback invocation forms a cycle among `first` — a callback cannot invoke itself directly or through another callback' \
    'error: async: callback invocation forms a cycle among `first`, `second`' \
    'callback invocation cycle first second'; do
    if mc6_cycle_ok "$near"; then
      setup_error "MC6: the cycle detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the MC6 Then"
    fi
  done
  printf 'MC6 control: all six refusal detectors accepted well-formed diagnostics and rejected wrong construct/name operands, missing boundary statements and tokens without the relation\n'
}

mc6_refusal_check() {
  local label="$1" probe="$2" detector="$3"
  local status=0 out="" flat=""
  status=0
  out="$(timeout "$build_watchdog_seconds" lake env lean "tests/machine-composition/$probe" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC6: the $label probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -eq 0 ]; then
    then_failed "MC6 Then: $probe elaborated; the $label declaration/invocation must be refused" \
      "output: $out"
  fi
  flat="$(mc_flat "$out")"
  if ! "$detector" "$flat"; then
    then_failed "MC6 Then: the $probe diagnostic does not carry the named $label relation" \
      "diagnostic output: $(tail -n 40 <<<"$out")"
  fi
}

check_mc6() {
  local status=0 out=""
  mc6_detector_controls
  build_library MC6

  mc6_refusal_check nested mc-nested.lean mc6_nested_ok
  mc6_refusal_check duplicate mc-duplicate.lean mc6_duplicate_ok
  mc6_refusal_check unknown mc-unknown.lean mc6_unknown_ok
  mc6_refusal_check arguments mc-args.lean mc6_args_ok
  mc6_refusal_check local-capture mc-local-capture.lean mc6_local_ok
  mc6_refusal_check cycle mc-cycle.lean mc6_cycle_ok

  status=0
  out="$(timeout "$build_watchdog_seconds" lake env lean tests/machine-composition/mc-baseline.lean 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC6: the baseline control elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MC6 Then: the baseline positive-control callback module did not elaborate" \
      "$(tail -n 40 <<<"$out")"
  fi
  printf 'MC6 ok: nested declaration, duplicate name, unknown invocation, invocation arguments, enclosing-local capture and callback cycle are refused with their named relations, and the acyclic baseline callback elaborates\n'
}

# --- MC7 --------------------------------------------------------------------

mc7_detector_controls() {
  local expected_file="$1" near_file="$tmp/mc7-near.expected" good_copy="$tmp/mc7-good-copy.expected"
  cp "$expected_file" "$good_copy"
  mc_transcript_ok "$expected_file" "$good_copy" ||
    setup_error "MC7: the transcript detector rejected the expected transcript" \
      "the detector's own control, not the MC7 Then"

  awk 'NR==1 { first=$0; next } NR==2 { print; print first; next } { print }' \
    "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC7: the transcript detector accepted swapped arm order" \
      "the detector's own control, not the MC7 Then"
  fi
  sed 's/step=second-seed|value=7/step=second-seed|value=6/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC7: the transcript detector accepted a wrong seed value" \
      "the detector's own control, not the MC7 Then"
  fi
  sed 's/step=host-done|value=8/step=host-done|value=7/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC7: the transcript detector accepted a wrong result value" \
      "the detector's own control, not the MC7 Then"
  fi
  sed '/step=first-resumed|value=7/d' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC7: the transcript detector accepted a transcript missing the first-resumed arm" \
      "the detector's own control, not the MC7 Then"
  fi
  sed 's/step=host-done|value=8/step=host-done|value=8\nmccomposition-step|case=callback-chain|step=extra|value=x/' \
    "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC7: the transcript detector accepted an extra arm" \
      "the detector's own control, not the MC7 Then"
  fi
  sed 's/|arms=5$/|arms=6/' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC7: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the MC7 Then"
  fi
  sed 's/^mccomposition-summary|case=callback-chain|/mccomposition-summary|case=other|/' \
    "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC7: the transcript detector accepted a wrong summary case" \
      "the detector's own control, not the MC7 Then"
  fi
  sed '/^mccomposition-summary|/d' "$expected_file" >"$near_file"
  if mc_transcript_ok "$expected_file" "$near_file"; then
    setup_error "MC7: the transcript detector accepted a transcript missing its arm summary" \
      "the detector's own control, not the MC7 Then"
  fi
  printf 'MC7 control: the detector accepted the expected transcript, header, arms column and verdict and rejected swapped arm order, a wrong seed value, a wrong result value, a missing arm, an extra arm, a wrong arm count, a wrong summary case and a missing summary\n'
}

check_mc7() {
  local expected_file="$tmp/mc7.expected"
  local probe_out="$tmp/mc7-probe.out" status=0
  cat >"$expected_file" <<'EOF'
mccomposition-step|case=callback-chain|step=first-start|value=outer
mccomposition-step|case=callback-chain|step=second-start|value=inner
mccomposition-step|case=callback-chain|step=second-seed|value=7
mccomposition-step|case=callback-chain|step=first-resumed|value=7
mccomposition-step|case=callback-chain|step=host-done|value=8
mccomposition-summary|case=callback-chain|arms=5
EOF
  mc7_detector_controls "$expected_file"
  mc_pair_common_detector_controls MC7 callback-chain 5 "$expected_file"
  mc_pair_check MC7 callback-chain 5 "$expected_file"

  status=0
  probe_out="$(timeout "$build_watchdog_seconds" lake env lean tests/machine-composition/mc-chain.lean 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MC7: the elaboration probe did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "MC7: the positive elaboration probe tests/machine-composition/mc-chain.lean did not elaborate" \
      "$(tail -n 40 <<<"$probe_out")"
  fi
  printf 'MC7 ok: the acyclic callback-to-callback compiled host and reference CPS traces are byte-equal with arms=5 and verdict=match, and the two-callback probe elaborates\n'
}

case "$scenario" in
  MC1) check_mc1 ;;
  MC2) check_mc2 ;;
  MC3) check_mc3 ;;
  MC4) check_mc4 ;;
  MC5) check_mc5 ;;
  MC6) check_mc6 ;;
  MC7) check_mc7 ;;
esac

#!/usr/bin/env bash
#
# Direct atomic readiness publication: the `controls` modes that drive
# LeanIn.Runtime.AtomicUInt64 without an executor.
#
# Each mode prints one pipe-delimited `atomicu64|` record and exits 0 even when the value it observed is
# wrong, so a wrong value inside a record is a failure of this fixture's own assertion (exit 1). A record
# that is absent, duplicated or malformed is not an observation at all: the mode did not produce the
# reading it was asked for, which is a setup/prerequisite error (exit 2) naming the absent `--<mode>`.
# A binary that predates the mode (a saved pre-change build) therefore cannot pass by falling back to
# some other output, and cannot be mistaken for a red either. A missing or unexecutable binary, a
# non-zero exit, a missing baseline header or a watchdog expiry is likewise a setup error (exit 2),
# before any assertion is reached.
#
#   --pinned-readiness-publication  one fresh cell created at 0, driven by a dedicated reader and a
#                                  dedicated writer. The reader acquire-loads the initial 0; the
#                                  writer then writes an ordinary (non-atomic) payload and
#                                  release-stores 1; the reader acquire-loads until it observes 1 and
#                                  only then reads the payload; the reader acknowledges; the writer
#                                  release-stores 0; the reader acquire-loads and must observe 0. The
#                                  payload reaches that read through the release store and the
#                                  acquire load that observed it and nothing else: the wake gate is
#                                  resolved before the payload is written, the ack gates after it is
#                                  read, and the reader learns the payload is ready by
#                                  acquire-loading the word itself. Both readings come from the same
#                                  cell in the same run, so a constant read and a store that never
#                                  lands fail different readings. No clock or sleep participates; the
#                                  bounded acquire-load wait exists only so a store that never lands
#                                  surfaces as an observed 0 rather than a watchdog setup error.
#   --pinned-readiness-absent   the same cross-thread acquire load on a freshly created cell with no
#                               publisher: it must observe the initial 0. This is the absence control
#                               for the publication half, whose published 1 is the affirmative control
#                               that the same read can report a value other than 0.
#   --atomic-u64-fetch-add      a cell created at 10 and incremented by 1 three times must return the
#                               prior values 10, 11 and 12, and a final acquire load must read 13.
#                               This pins the prior-value return and the monotonic order of the word;
#                               the concurrent no-lost-update argument across carriers is A4's control,
#                               not this fixture's.
#
# The runner builds nothing. It runs the tree's already-built executable by default; CONTROLS_BIN
# selects another binary, so a saved pre-change binary can be run without rebuilding:
#
#   nix develop -c bash tests/pinned-readiness-publication.sh
#   CONTROLS_BIN=/path/to/controls nix develop -c bash tests/pinned-readiness-publication.sh
#
# No clock, sleep, network or mock participates in the controls. The watchdog only bounds a hang; a
# bounded invocation is a setup error, never an observation.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'setup error: cannot resolve the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

controls_bin="${CONTROLS_BIN:-$repo_root/.lake/build/bin/controls}"
watchdog_seconds="${PINNED_READINESS_WATCHDOG_SECONDS:-300}"

fail() {
  printf 'pinned-readiness-publication: %s\n' "$1" >&2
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

[ "$#" -eq 0 ] ||
  setup_error "takes no arguments" "usage: bash tests/pinned-readiness-publication.sh"

case "$controls_bin" in
'')
  setup_error "CONTROLS_BIN is empty"
  ;;
*/*)
  [ -x "$controls_bin" ] ||
    setup_error "the controls binary is missing or not executable" "path: $controls_bin"
  ;;
*)
  command -v "$controls_bin" >/dev/null 2>&1 ||
    setup_error "the controls binary is not on PATH" "name: $controls_bin"
  ;;
esac

# field <key> <record> — the record's single nonempty `key=` field. Exactly one occurrence is
# required, so a value is never bound from a repeated key, a longer key, or a neighbouring field.
field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*) n=$((n + 1)); val="${tok#"$key="}" ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

# record_of <mode> <phase> <stdout> <variable> — bind the single `atomicu64|` record that <mode> must
# print, after checking that it names <phase>. The record's existence and shape are setup facts: no
# record (a binary without the mode, such as a saved pre-change build), more than one record, a record
# with no single phase field, or a record naming another phase is a setup/prerequisite error (exit 2)
# that names the absent mode. Only values inside a well-formed record are asserted, and a wrong value
# there is exit 1.
record_of() {
  local mode="$1" phase="$2" out="$3" var="$4" rec got
  local -a records=()
  while IFS= read -r rec; do records+=("$rec"); done \
    < <(printf '%s\n' "$out" | grep '^atomicu64|' || true)
  [ "${#records[@]}" -eq 1 ] ||
    setup_error "$mode: expected exactly one atomicu64 record, saw ${#records[@]}" \
      "the binary does not provide $mode" "binary: $controls_bin" "output was:" "$out"
  rec="${records[0]}"
  got="$(field phase "$rec")" ||
    setup_error "$mode: the record has no single phase field" "binary: $controls_bin" "[$rec]"
  [ "$got" = "$phase" ] ||
    setup_error "$mode: the record names phase=$got" "binary: $controls_bin" "[$rec]"
  printf -v "$var" '%s' "$rec"
}

# bound <mode> <variable> <key> <record> — bind the record's single nonempty field to the caller's
# variable. A missing, repeated or empty field is a malformed record, so it is a setup error (exit 2)
# rather than a wrong observation.
bound() {
  local mode="$1" var="$2" key="$3" rec="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$mode: the record has no single nonempty $key field" "[$rec]"
  printf -v "$var" '%s' "$val"
}

# bound_nat <mode> <variable> <key> <record> — bind a field that must be a canonical decimal natural,
# so a leading-zero or non-numeric value can never enter a numeric comparison. Such a value is a
# malformed record, hence a setup error (exit 2); only a well-formed but wrong value is exit 1.
bound_nat() {
  local mode="$1" var="$2" key="$3" rec="$4" val
  bound "$mode" "$var" "$key" "$rec"
  val="${!var}"
  case "$val" in
  0) : ;;
  '' | 0* | *[!0-9]*) setup_error "$mode: the $key field is not a canonical decimal natural" "[$val]" ;;
  esac
}

# run_mode <mode> <variable> — run one mode into the caller's variable, or exit 2. The invocation must
# print the baseline header and exit 0; both are setup facts, never observations.
run_mode() {
  local mode="$1" var="$2" out status
  out="$(timeout "$watchdog_seconds" "$controls_bin" "$mode")"
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$mode: the invocation did not finish within ${watchdog_seconds}s" "binary: $controls_bin"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "$mode: the invocation exited $status" "binary: $controls_bin"
  case "$out" in
  *"controls for the bridge axioms"*) : ;;
  *)
    setup_error "$mode: the binary did not print its baseline header" \
      "stdout: $(printf '%s' "$out" | head -c 200)"
    ;;
  esac
  printf -v "$var" '%s' "$out"
}

# --- publication: both a nonzero and a zero reading from one cell, gated across threads ------------
# The initial 0, the published 1 and the cleared 0 are asserted on the same cell, so a reader that
# always reports one value fails a different reading and a store that never lands is caught.

run_mode --pinned-readiness-publication publish_out
record_of --pinned-readiness-publication publication "$publish_out" publish_rec
bound_nat --pinned-readiness-publication publish_initial initial "$publish_rec"
bound_nat --pinned-readiness-publication publish_sentinel sentinel "$publish_rec"
bound_nat --pinned-readiness-publication publish_published published "$publish_rec"
bound_nat --pinned-readiness-publication publish_cleared cleared "$publish_rec"
bound_nat --pinned-readiness-publication publish_payload_expected payload_expected "$publish_rec"
bound_nat --pinned-readiness-publication publish_payload_observed payload_observed "$publish_rec"

[ "$publish_initial" = "0" ] ||
  fail "the publication cell did not start at the initial 0" "initial=$publish_initial"
[ "$publish_sentinel" = "1" ] ||
  fail "the publication sentinel is not the release-stored 1" "sentinel=$publish_sentinel"
[ "$publish_published" = "$publish_sentinel" ] ||
  fail "the gated cross-thread acquire load did not observe the release-stored 1" \
    "published=$publish_published sentinel=$publish_sentinel"
[ "$publish_cleared" = "0" ] ||
  fail "the second gated cross-thread acquire load did not observe the release-stored 0" \
    "cleared=$publish_cleared"
[ "$publish_published" != "$publish_cleared" ] ||
  fail "the same-cell readings do not discriminate: the published and cleared observations are equal" \
    "published=$publish_published cleared=$publish_cleared"
[ "$publish_payload_expected" = "1511506142" ] ||
  fail "the publication mode did not report the payload it was to write" \
    "payload_expected=$publish_payload_expected"
[ "$publish_payload_observed" = "$publish_payload_expected" ] ||
  fail "the acquire load observed the sentinel but the payload read did not see the write sequenced before the release store" \
    "payload_observed=$publish_payload_observed payload_expected=$publish_payload_expected"

# --- absence: the same cross-thread read with no publisher ------------------------------------------
# The publication half above is this detector's affirmative control: the identical binding and
# comparison report the published 1 there, so the 0 here is a reading rather than a constant.

run_mode --pinned-readiness-absent absent_out
record_of --pinned-readiness-absent absence "$absent_out" absent_rec
bound_nat --pinned-readiness-absent absent_initial initial "$absent_rec"
bound_nat --pinned-readiness-absent absent_observed observed "$absent_rec"

[ "$absent_initial" = "0" ] ||
  fail "the absence cell did not start at the initial 0" "initial=$absent_initial"
[ "$absent_observed" = "0" ] ||
  fail "the cross-thread acquire load with no publisher did not observe the initial 0" \
    "observed=$absent_observed"
[ "$publish_published" != "$absent_observed" ] ||
  fail "the two readings do not discriminate: publication's published value equals the no-publisher read" \
    "published=$publish_published in both"

# --- fetch-add: prior-value return and monotonic increments -----------------------------------------
# The exact sequence is the point: each call must return the value before its own addition, so the
# three priors are consecutive and the final acquire load is one past the last one.

run_mode --atomic-u64-fetch-add fetchadd_out
record_of --atomic-u64-fetch-add fetchAdd "$fetchadd_out" fetchadd_rec
bound_nat --atomic-u64-fetch-add fetchadd_initial initial "$fetchadd_rec"
bound_nat --atomic-u64-fetch-add fetchadd_prior1 prior1 "$fetchadd_rec"
bound_nat --atomic-u64-fetch-add fetchadd_prior2 prior2 "$fetchadd_rec"
bound_nat --atomic-u64-fetch-add fetchadd_prior3 prior3 "$fetchadd_rec"
bound_nat --atomic-u64-fetch-add fetchadd_after after "$fetchadd_rec"

[ "$fetchadd_initial" = "10" ] ||
  fail "the fetch-add cell did not start at 10" "initial=$fetchadd_initial"
[ "$fetchadd_prior1" = "10" ] ||
  fail "the first fetchAddRelaxed did not return the initial value" "prior1=$fetchadd_prior1"
[ "$fetchadd_prior2" = "11" ] ||
  fail "the second fetchAddRelaxed did not return the first increment's result" "prior2=$fetchadd_prior2"
[ "$fetchadd_prior3" = "12" ] ||
  fail "the third fetchAddRelaxed did not return the second increment's result" "prior3=$fetchadd_prior3"
[ "$fetchadd_after" = "13" ] ||
  fail "the acquire load after three increments did not read 13" "after=$fetchadd_after"

printf 'pinned-readiness-publication ok: one cell reported initial=%s, release-stored 1 observed as %s, release-stored 0 observed as %s; the ordinary payload observed as %s (expected %s)\n' \
  "$publish_initial" "$publish_published" "$publish_cleared" "$publish_payload_observed" "$publish_payload_expected"
printf 'pinned-readiness-absence ok: the same cross-thread read with no publisher observed %s (initial %s); publication observed %s as the affirmative control\n' \
  "$absent_observed" "$absent_initial" "$publish_published"
printf 'atomic-u64-fetch-add ok: initial=%s, prior values %s, %s, %s, final acquire load %s\n' \
  "$fetchadd_initial" "$fetchadd_prior1" "$fetchadd_prior2" "$fetchadd_prior3" "$fetchadd_after"

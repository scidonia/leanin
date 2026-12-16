#!/usr/bin/env bash
#
# Behaviour check for live-clock cancellation: a cancelled `Clock.live.sleep` retires its timer, so the first
# public `HarnessClock` arm on the same `withCarrierLoop` loop succeeds; a value-winning `Runtime.Time.withTimeout`
# leaves its cancelled deadline inert rather than blocking the first public arm on the loop, while a genuinely
# live deadline on a fresh loop still refuses one.
#
# The boundary is this invocation: it builds the library target, builds and links the standalone caller in
# `tests/clock-live-cancel-contract.lean`, runs that caller, and asserts on the single record it printed. Nothing
# here reads a timer queue, calls an `Io` timer operation, asserts an elapsed time, or claims a fire.
#
# A failure before the scenario's own assertion — the library, the caller or its link did not build, the record is
# absent, repeated or malformed, or the detector's own controls do not hold — is a setup error with exit 2. A
# scenario assertion that does not hold exits 1 with its own text, so the two are never confused. The watchdog
# below only bounds the invocation so that a wait which never returns cannot hang the command forever; it reads no
# clock towards any relation and a bound expiry is a defect of the invocation.
#
# The caller is compiled and linked rather than interpreted: `lake env lean --run` cannot resolve the socket
# shim's native externs (the loop-context entry points), and this check needs a real carrier loop.
#
# Usage, from the repository root:
#   nix develop -c bash tests/clock-live-cancel-contract.sh CL1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

# Seconds one invocation is allowed before it is bounded. Generous: they bound a hang, they do not budget a run.
watchdog_seconds="${LEANIN_WATCHDOG:-120}"
build_watchdog_seconds="${LEANIN_BUILD_WATCHDOG:-900}"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

fail() {
  printf '%s\n' "$1" >&2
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

# bounded <command...> — run the caller under the watchdog.
bounded() {
  timeout "$watchdog_seconds" "$@"
}

# bounded_build <command...> — run one build step under its own, longer bound.
bounded_build() {
  timeout "$build_watchdog_seconds" "$@"
}

# check_status <check> <status> <command...> — a nonzero status is a defect of the invocation, never an
# assertion. 124 is the watchdog bounding it: a wait that never returned produced no record to assert on, so it
# is reported as a defect, naming the check whose invocation was bounded, rather than as that check's result.
check_status() {
  local check="$1" status="$2"
  shift 2
  [ "$status" -eq 0 ] && return 0
  if [ "$status" -eq 124 ]; then
    setup_error "$check: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
      "invocation: $*" \
      "no record was read, so nothing is asserted either way"
  fi
  setup_error "$check: invocation exited $status" "invocation: $*"
}

# tokens <record> — the |-separated fields of a record, one per line, the final line newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field, from a repeat of the key, or
# from the tail of a longer one.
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

# bound_field <variable> <key> <record> <what> — set <variable> to the record's single nonempty `key` value, or
# report a setup error naming <what>. It writes through `printf -v` rather than stdout so that a setup error
# here exits this shell instead of a command-substitution subshell.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. An extra, missing, empty, reordered or duplicated field is rejected,
# so a near miss that keeps the expected tokens cannot pass.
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

# cl1_ok <record> — the live-cancel observations as a detector, so its own controls reuse it rather than a
# lookalike: the record is exactly the five fields, every sequence number is one the recorder handed out, the
# four sites are strictly ordered, and the public harness arm returned. Every value is taken from its own named
# field.
cl1_ok() {
  local rec="$1" arm start finish attempt result
  record_is "$rec" armSeq cancelStartSeq cancelDoneSeq harnessAttemptSeq harnessResult || return 1
  arm="$(field armSeq "$rec")" || return 1
  start="$(field cancelStartSeq "$rec")" || return 1
  finish="$(field cancelDoneSeq "$rec")" || return 1
  attempt="$(field harnessAttemptSeq "$rec")" || return 1
  result="$(field harnessResult "$rec")" || return 1
  for value in "$arm" "$start" "$finish" "$attempt"; do
    case "$value" in '' | *[!0-9]*) return 1 ;; esac
  done
  [ "$arm" -lt "$start" ] && [ "$start" -lt "$finish" ] && [ "$finish" -lt "$attempt" ] || return 1
  [ "$result" = "ok" ]
}

# cl2_ok <record> — the CL2 observations as a detector, so its own controls reuse it rather than a lookalike:
# the record is exactly the two fields, the arm after the computation-winning timeout returned, and the arm
# while the fresh live deadline stayed active was refused.
cl2_ok() {
  local rec="$1" winner control
  record_is "$rec" cancelledWinnerArm liveTimerControl || return 1
  winner="$(field cancelledWinnerArm "$rec")" || return 1
  control="$(field liveTimerControl "$rec")" || return 1
  [ "$winner" = "ok" ] && [ "$control" = "refused" ]
}

# prepare_caller — build the target the caller runs against, then compile and link the caller itself. Every step
# here is a setup failure: a caller that did not build produced no record to assert on.
prepare_caller() {
  local caller_c="$tmp/ClockLiveCancelContract.c" caller_exe="$tmp/clock-live-cancel-contract"
  bounded_build lake build LeanIn.Runtime.Clock >"$tmp/clock-build.log" 2>&1 ||
    setup_error "the Clock library target did not build" "$(tail -n 20 "$tmp/clock-build.log")"
  # The caller is a native program and links the library's own objects, so the static artifact of the library is
  # a build input of this fixture rather than of the scenario.
  bounded_build lake build LeanIn:static >"$tmp/library-build.log" 2>&1 ||
    setup_error "the library's static artifact did not build" "$(tail -n 20 "$tmp/library-build.log")"
  bounded_build lake env lean --stdin -c "$caller_c" <"tests/clock-live-cancel-contract.lean" \
    >"$tmp/caller-build.log" 2>&1 ||
    setup_error "the caller did not compile" "$(tail -n 20 "$tmp/caller-build.log")"
  [ -s "$caller_c" ] || setup_error "the caller produced no C output" "expected a nonempty $caller_c"
  bounded_build lake env leanc -o "$caller_exe" "$caller_c" \
    -L .lake/build/lib -lleanin_LeanIn -lnetuv -luv >"$tmp/caller-link.log" 2>&1 ||
    setup_error "the caller did not link" "$(tail -n 20 "$tmp/caller-link.log")"
  [ -x "$caller_exe" ] || setup_error "the caller executable was not produced" "expected $caller_exe to be executable"
  printf '%s' "$caller_exe"
}

# --- CL1 — a cancelled live sleep retires its timer ————————————————————————————————————————————————————————————
check_cl1() {
  local out status line refusal caller
  local arm start finish attempt result
  local near
  local -a records=()

  caller="$(prepare_caller)" || exit 2
  out="$(bounded "$caller" CL1 2>&1)"
  status=$?
  check_status CL1 "$status" "$caller" CL1

  mapfile -t records < <(grep '^CL1|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    setup_error "CL1: the record is missing or repeated" \
      "expected exactly one CL1| record, saw ${#records[@]}" \
      "output: $(printf '%s' "$out" | head -c 400)"
  line="${records[0]#CL1|}"

  record_is "$line" armSeq cancelStartSeq cancelDoneSeq harnessAttemptSeq harnessResult ||
    setup_error "CL1: the record is not the fixture's shape" \
      "expected exactly armSeq/cancelStartSeq/cancelDoneSeq/harnessAttemptSeq/harnessResult with nonempty values: [$line]"

  # The detector's own controls, from the record syntax and the expectation alone. Its affirmative control is a
  # well-formed record the detector must accept; the near misses are the same syntax with one field changed.
  cl1_ok "armSeq=1|cancelStartSeq=2|cancelDoneSeq=3|harnessAttemptSeq=4|harnessResult=ok" ||
    setup_error "CL1: the detector rejected a well-formed record" \
      "the detector's own control, not the CL1 Then"
  for near in \
    'armSeq=2|cancelStartSeq=1|cancelDoneSeq=3|harnessAttemptSeq=4|harnessResult=ok' \
    'armSeq=1|cancelStartSeq=2|cancelDoneSeq=4|harnessAttemptSeq=3|harnessResult=ok' \
    'armSeq=1|cancelStartSeq=1|cancelDoneSeq=2|harnessAttemptSeq=3|harnessResult=ok' \
    'armSeq=1|cancelStartSeq=2|cancelDoneSeq=3|harnessAttemptSeq=4|harnessResult=refused' \
    'armSeq=1|cancelStartSeq=2|cancelDoneSeq=3|harnessResult=ok' \
    'armSeq=1|cancelStartSeq=2|cancelDoneSeq=3|harnessAttemptSeq=4|harnessAttemptSeq=5|harnessResult=ok' \
    'armSeq=1|cancelStartSeq=2|cancelDoneSeq=3|harnessResult=ok|harnessAttemptSeq=4' \
    'armSeq=|cancelStartSeq=2|cancelDoneSeq=3|harnessAttemptSeq=4|harnessResult=ok' \
    'armSeq=1|cancelStartSeq=2|cancelDoneSeq=3|harnessAttemptSeq=4'; do
    if cl1_ok "$near"; then
      setup_error "CL1: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the CL1 Then"
    fi
  done
  printf 'CL1 control: rejected a cancellation ordered before the arm mark, a harness attempt between the cancellation and its completion, equal sequence numbers, a refused arm, a missing field, a repeated field, a reordered field, an empty sequence number and a missing result\n'

  bound_field arm armSeq "$line" "CL1 Then"
  bound_field start cancelStartSeq "$line" "CL1 Then"
  bound_field finish cancelDoneSeq "$line" "CL1 Then"
  bound_field attempt harnessAttemptSeq "$line" "CL1 Then"
  bound_field result harnessResult "$line" "CL1 Then"

  refusal="$(grep '^CL1refusal|' <<<"$out" | head -n 1 || true)"

  # The detector is the Then: the four sites belong to this run, in this order, and the public harness arm on the
  # same loop returned. The arm's own text is carried into the failure so a refusal names itself.
  cl1_ok "$line" ||
    fail "CL1 Then: the first public HarnessClock arm on the loop did not succeed after the live sleep was cancelled" \
      "armSeq=$arm cancelStartSeq=$start cancelDoneSeq=$finish harnessAttemptSeq=$attempt (expected four distinct numbers with arm < cancellation start < cancellation done < harness attempt)" \
      "harnessResult=$result (expected ok: a cancelled live sleep must retire its timer, leaving no live timer on the loop)" \
      "${refusal:-CL1refusal=<absent>}"

  printf 'CL1 ok: armSeq=%s cancelStartSeq=%s cancelDoneSeq=%s harnessAttemptSeq=%s harnessResult=%s — the harness arm returned on the loop a cancelled live sleep had armed\n' \
    "$arm" "$start" "$finish" "$attempt" "$result"
}

# --- CL2 — a value-winning withTimeout retires its cancelled deadline —————————————————————————————————————————
check_cl2() {
  local out status line caller winner control
  local near
  local -a records=()

  caller="$(prepare_caller)" || exit 2
  out="$(bounded "$caller" CL2 2>&1)"
  status=$?
  check_status CL2 "$status" "$caller" CL2

  mapfile -t records < <(grep '^CL2|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    setup_error "CL2: the record is missing or repeated" \
      "expected exactly one CL2| record, saw ${#records[@]}" \
      "output: $(printf '%s' "$out" | head -c 400)"
  line="${records[0]#CL2|}"

  record_is "$line" cancelledWinnerArm liveTimerControl ||
    setup_error "CL2: the record is not the fixture's shape" \
      "expected exactly cancelledWinnerArm/liveTimerControl with nonempty values: [$line]"

  # The detector's own controls, from the record syntax and the expectation alone: a well-formed record it must
  # accept, and near misses built from the same syntax with one field changed.
  cl2_ok "cancelledWinnerArm=ok|liveTimerControl=refused" ||
    setup_error "CL2: the detector rejected a well-formed record" \
      "the detector's own control, not the CL2 Then"
  for near in \
    'cancelledWinnerArm=refused|liveTimerControl=refused' \
    'cancelledWinnerArm=ok|liveTimerControl=ok' \
    'cancelledWinnerArm=ok' \
    'liveTimerControl=refused' \
    'cancelledWinnerArm=ok|cancelledWinnerArm=ok|liveTimerControl=refused' \
    'liveTimerControl=refused|cancelledWinnerArm=ok' \
    'cancelledWinnerArm=|liveTimerControl=refused'; do
    if cl2_ok "$near"; then
      setup_error "CL2: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the CL2 Then"
    fi
  done
  printf 'CL2 control: rejected a refused arm after the computation-winning timeout, a live-timer control that did not refuse, a missing field, a repeated field, a reordered field and an empty result\n'

  bound_field winner cancelledWinnerArm "$line" "CL2 Then"
  bound_field control liveTimerControl "$line" "CL2 Then"

  # The detector is the Then: the arm after the computation-winning `withTimeout` returned on that loop, and the
  # arm while the fresh live deadline stayed active was refused.
  cl2_ok "$line" ||
    fail "CL2 Then: the first public HarnessClock arm after a value-winning Runtime.Time.withTimeout did not succeed, or the live-deadline control did not refuse" \
      "cancelledWinnerArm=$winner (expected ok: a cancelled deadline left by a computation-winning timeout must not keep the loop's time base occupied)" \
      "liveTimerControl=$control (expected refused: a deadline whose fresh token is still unset is live, so installing a harness clock over it must be refused)"

  printf 'CL2 ok: cancelledWinnerArm=%s liveTimerControl=%s — the harness arm returned on the loop a computation-winning timeout had left a cancelled deadline on, and was refused over a live one\n' \
    "$winner" "$control"
}

case "${1:-}" in
CL1) check_cl1 ;;
CL2) check_cl2 ;;
*)
  printf 'usage: bash tests/clock-live-cancel-contract.sh CL1|CL2\n' >&2
  exit 2
  ;;
esac

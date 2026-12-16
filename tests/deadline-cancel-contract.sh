#!/usr/bin/env bash
#
# Behaviour check for deadline cancellation: Runtime.Time.withDeadline cancels the loser when the deadline wins
# and retires the deadline's wheel entry when the computation wins. See tests/deadline-cancel-contract.md.
#
# The check drives the public boundary — the `controls` executable — and asserts on the single
# `deadlineCancel|scenario=DCn|...` record that boundary produced. Nothing here calls a private function: the
# boundary is the executable's stdout.
#
# A failure before the scenario's own assertion — the executable did not run, the library did not build, the
# record is absent, repeated or malformed, or the detector's own affirmative control does not hold — is a setup
# error with exit 2. A scenario assertion that does not hold exits 1 with its own text, so the two are never
# confused. The watchdog below only bounds the invocation so that a wait which never returns cannot hang the
# command forever; it reads no clock towards any relation and a bound expiry is a defect of the invocation.
#
# Usage, from the repository root:
#   nix develop -c bash tests/deadline-cancel-contract.sh DC1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
DC1 | DC2 | DC3 | DC4 | DC5 | DC6) ;;
*)
  printf 'usage: bash tests/deadline-cancel-contract.sh DC1|DC2|DC3|DC4|DC5|DC6\n' >&2
  exit 2
  ;;
esac

# Seconds the invocation is allowed before it is bounded. Generous: it bounds a hang, it does not budget a run.
watchdog_seconds="${LEANIN_DEADLINE_CANCEL_WATCHDOG:-300}"
build_watchdog_seconds="${LEANIN_DEADLINE_CANCEL_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

out="$tmp/controls.out"
record_body=""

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

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# The control executable prints an affirmative baseline header before any observation.
require_header() {
  grep -q 'controls for the bridge axioms' "$1" ||
    setup_error "$scenario: the control executable did not print its baseline header" \
      "stdout began: $(head -c 200 "$1")"
}

build_and_run() {
  local mode="$1" status
  if ! timeout "$build_watchdog_seconds" lake build controls >"$tmp/build.log" 2>&1; then
    setup_error "$scenario: the controls executable did not build" "$(tail -n 30 "$tmp/build.log")"
  fi
  timeout "$watchdog_seconds" lake exe controls "$mode" >"$out" 2>&1
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
      "invocation: lake exe controls $mode" \
      "output: $(tail -n 20 "$out")"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: controls exited $status under lake exe controls $mode" \
      "output: $(tail -n 20 "$out")"
  fi
  require_header "$out"
}

# load_record <scenario-id> — require exactly one deadlineCancel| record and set record_body to it without the
# tag.
load_record() {
  local want="$1" scene
  local -a recs=()
  mapfile -t recs < <(grep '^deadlineCancel|' "$out" || true)
  [ "${#recs[@]}" -eq 1 ] ||
    setup_error "$scenario: the deadlineCancel record is missing or repeated" \
      "expected exactly one deadlineCancel| record, saw ${#recs[@]}" \
      "output: $(tail -n 20 "$out")"
  record_body="${recs[0]#deadlineCancel|}"
  scene="$(field scenario "$record_body")" ||
    setup_error "$scenario: the record has no single nonempty scenario field" "record: [$record_body]"
  [ "$scene" = "$want" ] ||
    setup_error "$scenario: the record names scenario '$scene', expected '$want'" "record: [$record_body]"
}

# --- DC1 — the deadline wins and the loser's registrations are retired ——————————————————————————————————

dc1_ok() {
  local rec="$1" scene outcome started after detected live win done
  record_is "$rec" scenario outcome start after afterDetectedWhenPresent sizeWhenLive sizeAfterWin done ||
    return 1
  scene="$(field scenario "$rec")" || return 1
  outcome="$(field outcome "$rec")" || return 1
  started="$(field start "$rec")" || return 1
  after="$(field after "$rec")" || return 1
  detected="$(field afterDetectedWhenPresent "$rec")" || return 1
  live="$(field sizeWhenLive "$rec")" || return 1
  win="$(field sizeAfterWin "$rec")" || return 1
  done="$(field done "$rec")" || return 1
  [ "$scene" = "DC1" ] || return 1
  [ "$outcome" = "none" ] || return 1
  [ "$started" = "true" ] || return 1
  [ "$after" = "false" ] || return 1
  [ "$detected" = "true" ] || return 1
  is_nat "$live" && [ "$live" = "1" ] || return 1
  is_nat "$win" && [ "$win" = "0" ] || return 1
  [ "$done" = "true" ]
}

check_dc1() {
  local rec outcome started after detected live win done near
  build_and_run --deadline-cancel-dc1
  load_record DC1
  rec="$record_body"
  record_is "$rec" scenario outcome start after afterDetectedWhenPresent sizeWhenLive sizeAfterWin done ||
    setup_error "DC1: the record is not the fixture's shape" \
      "expected exactly scenario/outcome/start/after/afterDetectedWhenPresent/sizeWhenLive/sizeAfterWin/done with nonempty values: [$rec]"

  dc1_ok "scenario=DC1|outcome=none|start=true|after=false|afterDetectedWhenPresent=true|sizeWhenLive=1|sizeAfterWin=0|done=true" ||
    setup_error "DC1: the deadline-cancellation detector rejected a well-formed record" \
      "the detector's own control, not the DC1 Then"
  for near in \
    'scenario=DC1|outcome=none|start=true|after=false|afterDetectedWhenPresent=true|sizeWhenLive=1|sizeAfterWin=1|done=true' \
    'scenario=DC1|outcome=none|start=true|after=false|afterDetectedWhenPresent=true|sizeWhenLive=1|sizeAfterWin=2|done=true' \
    'scenario=DC1|outcome=none|start=true|after=true|afterDetectedWhenPresent=true|sizeWhenLive=1|sizeAfterWin=0|done=true' \
    'scenario=DC1|outcome=none|start=false|after=false|afterDetectedWhenPresent=true|sizeWhenLive=1|sizeAfterWin=0|done=true' \
    'scenario=DC1|outcome=some|start=true|after=false|afterDetectedWhenPresent=true|sizeWhenLive=1|sizeAfterWin=0|done=true' \
    'scenario=DC1|outcome=none|start=true|after=false|afterDetectedWhenPresent=true|sizeWhenLive=0|sizeAfterWin=0|done=true' \
    'scenario=DC1|outcome=none|start=true|after=false|afterDetectedWhenPresent=false|sizeWhenLive=1|sizeAfterWin=0|done=true' \
    'scenario=DC1|outcome=none|start=true|after=false|afterDetectedWhenPresent=true|sizeWhenLive=1|sizeAfterWin=0|done=false' \
    'scenario=DC1|outcome=none|start=true|after=false|afterDetectedWhenPresent=true|sizeWhenLive=1|sizeAfterWin=0|sizeAfterWin=1|done=true' \
    'scenario=DC1|outcome=none|start=true|after=false|sizeWhenLive=1|sizeAfterWin=0|done=true'; do
    if dc1_ok "$near"; then
      setup_error "DC1: the deadline-cancellation detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the DC1 Then"
    fi
  done
  printf 'DC1 control: rejected a surviving registration, an after-park effect, a missing start, a won race, an unobserved live entry, a false or missing affirmative control, a missing done, a repeated field and a missing field\n'

  bound_field outcome outcome "$rec" "DC1 Then"
  bound_field started start "$rec" "DC1 Then"
  bound_field after after "$rec" "DC1 Then"
  bound_field detected afterDetectedWhenPresent "$rec" "DC1 Then"
  bound_field live sizeWhenLive "$rec" "DC1 Then"
  bound_field win sizeAfterWin "$rec" "DC1 Then"
  bound_field done done "$rec" "DC1 Then"

  [ "$detected" = "true" ] ||
    setup_error "DC1: the affirmative control did not observe the recorder's after marker" \
      "afterDetectedWhenPresent=$detected (expected true: the same action, the same recorder and the same containment test, read while the marker was present)"
  is_nat "$live" && [ "$live" = "1" ] ||
    setup_error "DC1: the live-registration affirmative control did not read one parked registration" \
      "sizeWhenLive=$live (expected 1: the same Hooks.size detector must see the loser's entry while it is parked and live)"

  dc1_ok "$rec" ||
    fail "DC1 Then: the deadline race did not leave the loser's registrations retired and its step stopped" \
      "outcome=$outcome (expected none: this race's own result)" \
      "start=$started (expected true: the same recorder must see the loser start)" \
      "after=$after (expected false: the cancelled loser must not record an effect after its park completes)" \
      "afterDetectedWhenPresent=$detected (expected true: the affirmative control's own reading)" \
      "sizeWhenLive=$live (expected 1: the live affirmative control's reading)" \
      "sizeAfterWin=$win (expected 0: the loser's registration must be retired after the win)" \
      "done=$done (expected true: the root must reach its later instant)"

  printf 'DC1 ok: outcome=%s start=%s after=%s afterDetectedWhenPresent=%s sizeWhenLive=%s sizeAfterWin=%s done=%s — the deadline won, the loser was stopped, and its registration was retired\n' \
    "$outcome" "$started" "$after" "$detected" "$live" "$win" "$done"
}

# --- DC2 — the task wins and the deadline's wheel entry is retired eagerly ————————————————————————————————

dc2_ok() {
  local rec="$1" scene outcome winnerValue armed afterWin done
  record_is "$rec" scenario outcome winnerValue pendingWhenArmed pendingAfterWin done || return 1
  scene="$(field scenario "$rec")" || return 1
  outcome="$(field outcome "$rec")" || return 1
  winnerValue="$(field winnerValue "$rec")" || return 1
  armed="$(field pendingWhenArmed "$rec")" || return 1
  afterWin="$(field pendingAfterWin "$rec")" || return 1
  done="$(field done "$rec")" || return 1
  [ "$scene" = "DC2" ] || return 1
  is_nat "$winnerValue" && [ "$winnerValue" = "41" ] || return 1
  [ "$outcome" = "some:$winnerValue" ] || return 1
  is_nat "$armed" && [ "$armed" = "2" ] || return 1
  is_nat "$afterWin" && [ "$afterWin" = "0" ] || return 1
  [ "$done" = "true" ]
}

check_dc2() {
  local rec outcome winnerValue armed afterWin done near
  build_and_run --deadline-cancel-dc2
  load_record DC2
  rec="$record_body"
  record_is "$rec" scenario outcome winnerValue pendingWhenArmed pendingAfterWin done ||
    setup_error "DC2: the record is not the fixture's shape" \
      "expected exactly scenario/outcome/winnerValue/pendingWhenArmed/pendingAfterWin/done with nonempty values: [$rec]"

  dc2_ok "scenario=DC2|outcome=some:41|winnerValue=41|pendingWhenArmed=2|pendingAfterWin=0|done=true" ||
    setup_error "DC2: the deadline-retirement detector rejected a well-formed record" \
      "the detector's own control, not the DC2 Then"
  for near in \
    'scenario=DC2|outcome=none|winnerValue=41|pendingWhenArmed=2|pendingAfterWin=0|done=true' \
    'scenario=DC2|outcome=some:42|winnerValue=41|pendingWhenArmed=2|pendingAfterWin=0|done=true' \
    'scenario=DC2|outcome=some:41|winnerValue=42|pendingWhenArmed=2|pendingAfterWin=0|done=true' \
    'scenario=DC2|outcome=some:41|winnerValue=41|pendingWhenArmed=1|pendingAfterWin=0|done=true' \
    'scenario=DC2|outcome=some:41|winnerValue=41|pendingWhenArmed=2|pendingAfterWin=1|done=true' \
    'scenario=DC2|outcome=some:41|winnerValue=41|pendingWhenArmed=2|pendingAfterWin=2|done=true' \
    'scenario=DC2|outcome=some:41|winnerValue=41|pendingWhenArmed=2|pendingAfterWin=0|done=false' \
    'scenario=DC2|outcome=some|winnerValue=41|pendingWhenArmed=2|pendingAfterWin=0|done=true' \
    'scenario=DC2|outcome=some:41|winnerValue=41|pendingWhenArmed=2|pendingAfterWin=0|pendingAfterWin=1|done=true' \
    'scenario=DC2|outcome=some:41|pendingWhenArmed=2|pendingAfterWin=0|done=true'; do
    if dc2_ok "$near"; then
      setup_error "DC2: the deadline-retirement detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the DC2 Then"
    fi
  done
  printf 'DC2 control: rejected a lost computation, a detached outcome value, a swapped winner value, an unread armed deadline, a lingering wheel entry, a wrong pending count, a missing done, a malformed outcome, a repeated field and a missing field\n'

  bound_field outcome outcome "$rec" "DC2 Then"
  bound_field winnerValue winnerValue "$rec" "DC2 Then"
  bound_field armed pendingWhenArmed "$rec" "DC2 Then"
  bound_field afterWin pendingAfterWin "$rec" "DC2 Then"
  bound_field done done "$rec" "DC2 Then"

  is_nat "$armed" && [ "$armed" = "2" ] ||
    setup_error "DC2: the armed-deadline affirmative control did not see the deadline and the winner's sleep" \
      "pendingWhenArmed=$armed (expected 2: the same reader must see both markers while armed)"

  dc2_ok "$rec" ||
    fail "DC2 Then: the computation won but the deadline's wheel entry was not eagerly retired" \
      "outcome=$outcome winnerValue=$winnerValue (expected some:<\$winnerValue> bound to the winner's own recorded value)" \
      "pendingWhenArmed=$armed (expected 2: the armed-deadline affirmative control reading)" \
      "pendingAfterWin=$afterWin (expected 0: the deadline's wheel entry must be retired eagerly after the win)" \
      "done=$done (expected true: the root must reach its later instant)"

  printf 'DC2 ok: outcome=%s winnerValue=%s pendingWhenArmed=%s pendingAfterWin=%s done=%s — the computation won and the deadline was retired eagerly\n' \
    "$outcome" "$winnerValue" "$armed" "$afterWin" "$done"
}

# --- DC3 — loser cancellation runs the body's cleanup path exactly once —————————————————————————————————

dc3_ok() {
  local rec="$1" scene outcome finCount beforeFin afterFin
  record_is "$rec" scenario outcome finCount sizeBeforeFin sizeAfterFin || return 1
  scene="$(field scenario "$rec")" || return 1
  outcome="$(field outcome "$rec")" || return 1
  finCount="$(field finCount "$rec")" || return 1
  beforeFin="$(field sizeBeforeFin "$rec")" || return 1
  afterFin="$(field sizeAfterFin "$rec")" || return 1
  [ "$scene" = "DC3" ] || return 1
  [ "$outcome" = "none" ] || return 1
  is_nat "$finCount" && [ "$finCount" = "1" ] || return 1
  is_nat "$beforeFin" && [ "$beforeFin" = "1" ] || return 1
  is_nat "$afterFin" && [ "$afterFin" = "0" ]
}

check_dc3() {
  local rec outcome finCount beforeFin afterFin near
  build_and_run --deadline-cancel-dc3
  load_record DC3
  rec="$record_body"
  record_is "$rec" scenario outcome finCount sizeBeforeFin sizeAfterFin ||
    setup_error "DC3: the record is not the fixture's shape" \
      "expected exactly scenario/outcome/finCount/sizeBeforeFin/sizeAfterFin with nonempty values: [$rec]"

  dc3_ok "scenario=DC3|outcome=none|finCount=1|sizeBeforeFin=1|sizeAfterFin=0" ||
    setup_error "DC3: the cleanup-once detector rejected a well-formed record" \
      "the detector's own control, not the DC3 Then"
  for near in \
    'scenario=DC3|outcome=none|finCount=2|sizeBeforeFin=1|sizeAfterFin=0' \
    'scenario=DC3|outcome=none|finCount=0|sizeBeforeFin=1|sizeAfterFin=0' \
    'scenario=DC3|outcome=none|finCount=1|sizeBeforeFin=1|sizeAfterFin=1' \
    'scenario=DC3|outcome=none|finCount=1|sizeBeforeFin=1|sizeAfterFin=2' \
    'scenario=DC3|outcome=some|finCount=1|sizeBeforeFin=1|sizeAfterFin=0' \
    'scenario=DC3|outcome=none|finCount=1|sizeBeforeFin=0|sizeAfterFin=0' \
    'scenario=DC3|outcome=none|finCount=1|sizeBeforeFin=2|sizeAfterFin=0' \
    'scenario=DC3|outcome=none|finCount=abc|sizeBeforeFin=1|sizeAfterFin=0' \
    'scenario=DC3|outcome=none|finCount=1|sizeBeforeFin=1|sizeAfterFin=0|finCount=1' \
    'scenario=DC3|outcome=none|sizeBeforeFin=1|sizeAfterFin=0'; do
    if dc3_ok "$near"; then
      setup_error "DC3: the cleanup-once detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the DC3 Then"
    fi
  done
  printf 'DC3 control: rejected a double finalizer, a skipped finalizer, a surviving registration, a wrong post-retire count, a won race, wrong before-finalizer counts, a malformed count, a repeated field and a missing field\n'

  bound_field outcome outcome "$rec" "DC3 Then"
  bound_field finCount finCount "$rec" "DC3 Then"
  bound_field beforeFin sizeBeforeFin "$rec" "DC3 Then"
  bound_field afterFin sizeAfterFin "$rec" "DC3 Then"

  dc3_ok "$rec" ||
    fail "DC3 Then: loser cancellation did not run the body's finalizer exactly once with retirement after it" \
      "outcome=$outcome (expected none: this race's own result)" \
      "finCount=$finCount (expected exactly 1: counted cleanup must run the finalizer once)" \
      "sizeBeforeFin=$beforeFin (expected 1: the parked finalizer delays the retire, so the entry is still held)" \
      "sizeAfterFin=$afterFin (expected 0: retirement must remove the registration once the finalizer completes)"

  printf 'DC3 ok: outcome=%s finCount=%s sizeBeforeFin=%s sizeAfterFin=%s — cleanup ran once and retirement followed the finalizer\n' \
    "$outcome" "$finCount" "$beforeFin" "$afterFin"
}

# --- DC4 — a parked loser settles through its own path and nothing is withdrawn —————————————————————————————————

dc4_ok() {
  local rec="$1" scene outcome started channelAfter postRecv
  record_is "$rec" scenario outcome start channelAfter postRecv || return 1
  scene="$(field scenario "$rec")" || return 1
  outcome="$(field outcome "$rec")" || return 1
  started="$(field start "$rec")" || return 1
  channelAfter="$(field channelAfter "$rec")" || return 1
  postRecv="$(field postRecv "$rec")" || return 1
  [ "$scene" = "DC4" ] || return 1
  [ "$outcome" = "none" ] || return 1
  [ "$started" = "true" ] || return 1
  [ "$channelAfter" = "empty" ] || return 1
  [ "$postRecv" = "false" ]
}

check_dc4() {
  local rec outcome started channelAfter postRecv near
  build_and_run --deadline-cancel-dc4
  load_record DC4
  rec="$record_body"
  record_is "$rec" scenario outcome start channelAfter postRecv ||
    setup_error "DC4: the record is not the fixture's shape" \
      "expected exactly scenario/outcome/start/channelAfter/postRecv with nonempty values: [$rec]"

  dc4_ok "scenario=DC4|outcome=none|start=true|channelAfter=empty|postRecv=false" ||
    setup_error "DC4: the parked-loser detector rejected a well-formed record" \
      "the detector's own control, not the DC4 Then"
  for near in \
    'scenario=DC4|outcome=none|start=true|channelAfter=value:41|postRecv=false' \
    'scenario=DC4|outcome=none|start=true|channelAfter=closed|postRecv=false' \
    'scenario=DC4|outcome=none|start=true|channelAfter=value:42|postRecv=false' \
    'scenario=DC4|outcome=some|start=true|channelAfter=empty|postRecv=false' \
    'scenario=DC4|outcome=none|start=false|channelAfter=empty|postRecv=false' \
    'scenario=DC4|outcome=none|start=true|channelAfter=empty|postRecv=true' \
    'scenario=DC4|outcome=none|start=true|channelAfter=empty|postRecv=false|channelAfter=empty' \
    'scenario=DC4|outcome=none|start=true|channelAfter=empty' \
    'scenario=DC4|outcome=none|start=true|channelAfter=empty|postRecv=false|extra=x'; do
    if dc4_ok "$near"; then
      setup_error "DC4: the parked-loser detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the DC4 Then"
    fi
  done
  printf 'DC4 control: rejected a skipped-waiter channel, a closed channel, a wrong payload, a lost composer, a lost loser start, a resumed post-receive step, a repeated field, a missing field and an extra field\n'

  bound_field outcome outcome "$rec" "DC4 Then"
  bound_field started start "$rec" "DC4 Then"
  bound_field channelAfter channelAfter "$rec" "DC4 Then"
  bound_field postRecv postRecv "$rec" "DC4 Then"

  dc4_ok "$rec" ||
    fail "DC4 Then: the parked loser's wait was withdrawn or its stepped continuation resumed after cancellation" \
      "outcome=$outcome (expected none: this race's own result)" \
      "start=$started (expected true: the same recorder must see the loser start)" \
      "channelAfter=$channelAfter (expected empty: the still-parked receive consumes the later message; value:41 is the waiter-skipped shape)" \
      "postRecv=$postRecv (expected false: the cancelled loser's post-receive step must be token-gated)"

  printf 'DC4 ok: outcome=%s start=%s channelAfter=%s postRecv=%s — the parked loser consumed the later message and its step was skipped\n' \
    "$outcome" "$started" "$channelAfter" "$postRecv"
}

# --- DC5 — a mid-leaf loser finishes and its result is discarded ———————————————————————————————————————————————

dc5_ok() {
  local rec="$1" scene outcome started leafRan postLeaf done
  record_is "$rec" scenario outcome start leafRan postLeaf done || return 1
  scene="$(field scenario "$rec")" || return 1
  outcome="$(field outcome "$rec")" || return 1
  started="$(field start "$rec")" || return 1
  leafRan="$(field leafRan "$rec")" || return 1
  postLeaf="$(field postLeaf "$rec")" || return 1
  done="$(field done "$rec")" || return 1
  [ "$scene" = "DC5" ] || return 1
  [ "$outcome" = "none" ] || return 1
  [ "$started" = "true" ] || return 1
  [ "$leafRan" = "true" ] || return 1
  [ "$postLeaf" = "false" ] || return 1
  [ "$done" = "true" ]
}

check_dc5() {
  local rec outcome started leafRan postLeaf done near
  build_and_run --deadline-cancel-dc5
  load_record DC5
  rec="$record_body"
  record_is "$rec" scenario outcome start leafRan postLeaf done ||
    setup_error "DC5: the record is not the fixture's shape" \
      "expected exactly scenario/outcome/start/leafRan/postLeaf/done with nonempty values: [$rec]"

  dc5_ok "scenario=DC5|outcome=none|start=true|leafRan=true|postLeaf=false|done=true" ||
    setup_error "DC5: the mid-leaf detector rejected a well-formed record" \
      "the detector's own control, not the DC5 Then"
  for near in \
    'scenario=DC5|outcome=none|start=true|leafRan=false|postLeaf=false|done=true' \
    'scenario=DC5|outcome=none|start=true|leafRan=true|postLeaf=true|done=true' \
    'scenario=DC5|outcome=some|start=true|leafRan=true|postLeaf=false|done=true' \
    'scenario=DC5|outcome=none|start=false|leafRan=true|postLeaf=false|done=true' \
    'scenario=DC5|outcome=none|start=true|leafRan=true|postLeaf=false|done=false' \
    'scenario=DC5|outcome=none|start=true|leafRan=true|postLeaf=false|postLeaf=true|done=true' \
    'scenario=DC5|outcome=none|start=true|posLeaf=false|done=true' \
    'scenario=DC5|outcome=none|start=true|leafRan=maybe|postLeaf=false|done=true' \
    'scenario=DC5|outcome=none|start=true|leafRan=true|postLeaf=false|done=true|extra=x'; do
    if dc5_ok "$near"; then
      setup_error "DC5: the mid-leaf detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the DC5 Then"
    fi
  done
  printf 'DC5 control: rejected an interrupted leaf, a discarded-result step that resumed, a won race, a missing start, a missing done, a repeated field, a missing field, a malformed flag and an extra field\n'

  bound_field outcome outcome "$rec" "DC5 Then"
  bound_field started start "$rec" "DC5 Then"
  bound_field leafRan leafRan "$rec" "DC5 Then"
  bound_field postLeaf postLeaf "$rec" "DC5 Then"
  bound_field done done "$rec" "DC5 Then"

  dc5_ok "$rec" ||
    fail "DC5 Then: the mid-leaf loser did not finish with its resumed step token-gated" \
      "outcome=$outcome (expected none: this race's own result)" \
      "start=$started (expected true: the same recorder must see the loser start)" \
      "leafRan=$leafRan (expected true: the leaf was not interrupted and ran to completion)" \
      "postLeaf=$postLeaf (expected false: the resumed post-leaf step must be token-gated)" \
      "done=$done (expected true: the delivered completion must not hang)"

  printf 'DC5 ok: outcome=%s start=%s leafRan=%s postLeaf=%s done=%s — the leaf finished and its result was discarded\n' \
    "$outcome" "$started" "$leafRan" "$postLeaf" "$done"
}

# --- DC6 — the deadline race composes inside a spawned body ————————————————————————————————————————————————

dc6_ok() {
  local rec="$1" scene childOutcome childStart rootBefore rootAfter
  record_is "$rec" scenario childOutcome childStart rootBefore rootAfter || return 1
  scene="$(field scenario "$rec")" || return 1
  childOutcome="$(field childOutcome "$rec")" || return 1
  childStart="$(field childStart "$rec")" || return 1
  rootBefore="$(field rootBefore "$rec")" || return 1
  rootAfter="$(field rootAfter "$rec")" || return 1
  [ "$scene" = "DC6" ] || return 1
  [ "$childOutcome" = "none" ] || return 1
  [ "$childStart" = "true" ] || return 1
  [ "$rootBefore" = "true" ] || return 1
  [ "$rootAfter" = "true" ]
}

check_dc6() {
  local rec childOutcome childStart rootBefore rootAfter near
  build_and_run --deadline-cancel-dc6
  load_record DC6
  rec="$record_body"
  record_is "$rec" scenario childOutcome childStart rootBefore rootAfter ||
    setup_error "DC6: the record is not the fixture's shape" \
      "expected exactly scenario/childOutcome/childStart/rootBefore/rootAfter with nonempty values: [$rec]"

  dc6_ok "scenario=DC6|childOutcome=none|childStart=true|rootBefore=true|rootAfter=true" ||
    setup_error "DC6: the composed-race detector rejected a well-formed record" \
      "the detector's own control, not the DC6 Then"
  for near in \
    'scenario=DC6|childOutcome=some:41|childStart=true|rootBefore=true|rootAfter=true' \
    'scenario=DC6|childOutcome=some:42|childStart=true|rootBefore=true|rootAfter=true' \
    'scenario=DC6|childOutcome=error|childStart=true|rootBefore=true|rootAfter=true' \
    'scenario=DC6|childOutcome=none|childStart=false|rootBefore=true|rootAfter=true' \
    'scenario=DC6|childOutcome=none|childStart=true|rootBefore=false|rootAfter=true' \
    'scenario=DC6|childOutcome=none|childStart=true|rootBefore=true|rootAfter=false' \
    'scenario=DC6|childOutcome=none|childStart=true|rootBefore=true|rootAfter=true|rootAfter=false' \
    'scenario=DC6|childOutcome=none|childStart=true|rootBefore=true' \
    'scenario=DC6|childOutcome=none|childStart=true|rootBefore=true|rootAfter=true|extra=x'; do
    if dc6_ok "$near"; then
      setup_error "DC6: the composed-race detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the DC6 Then"
    fi
  done
  printf 'DC6 control: rejected a race outcome from elsewhere, a wrong value, an error outcome, a missing child start, a missing root start, a missing root continuation, a repeated field, a missing field and an extra field\n'

  bound_field childOutcome childOutcome "$rec" "DC6 Then"
  bound_field childStart childStart "$rec" "DC6 Then"
  bound_field rootBefore rootBefore "$rec" "DC6 Then"
  bound_field rootAfter rootAfter "$rec" "DC6 Then"

  dc6_ok "$rec" ||
    fail "DC6 Then: the deadline race did not compose inside the spawned body and deliver its result through the join" \
      "childOutcome=$childOutcome (expected none: the child's own race result delivered through the join)" \
      "childStart=$childStart (expected true: the child must have begun)" \
      "rootBefore=$rootBefore (expected true: the root must have begun before spawning)" \
      "rootAfter=$rootAfter (expected true: the root must continue after joining the child)"

  printf 'DC6 ok: childOutcome=%s childStart=%s rootBefore=%s rootAfter=%s — the race composed inside the spawned body\n' \
    "$childOutcome" "$childStart" "$rootBefore" "$rootAfter"
}

case "$scenario" in
DC1) check_dc1 ;;
DC2) check_dc2 ;;
DC3) check_dc3 ;;
DC4) check_dc4 ;;
DC5) check_dc5 ;;
DC6) check_dc6 ;;
esac

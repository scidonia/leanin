#!/usr/bin/env bash
#
# Per-loop context contract for the socket shim. See tests/per-loop-context-contract.md.
#
# PC1 drives the public boundary — one `lake exe controls --per-loop-context` invocation — and
# asserts on the phase records that invocation prints and on its exit status. The two loopback
# listeners are bound in-process on 127.0.0.1 port 0; there is no external service, mock, live
# clock, signal, or filesystem fixture.
#
# A failure before PC1's own Then — the executable did not build or run, the baseline header is
# absent, or the invocation was bounded — is a setup error with exit 2. The PC1 Then that does not
# hold exits 1, including a missing, repeated or malformed phase record. The watchdog only bounds
# the invocation; it reads no clock towards any relation.
#
# Usage, from the repository root:
#   nix develop -c bash tests/per-loop-context-contract.sh PC1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_WATCHDOG:-300}"

then_text='PC1 Then: two contexts in one process own separate queues and distinct connection ids, and freeing one leaves the other usable'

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

bounded() {
  timeout "$watchdog_seconds" "$@"
}

# tokens <record> — the |-separated fields of a record, one per line, newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when
# the key is absent, repeated or empty, so a value is never bound from a neighbouring field, a
# repeat of the key, or the tail of a longer one.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value`
# fields, in that order, each nonempty and appearing once. An extra, missing, empty, reordered or
# duplicated field is rejected, so a near miss that keeps the expected tokens cannot pass.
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

# require_field <variable> <key> <record> <what> — bind the record's single nonempty key field, or
# report PC1's Then failing. It writes through `printf -v` so the value lands in the caller's local
# variable rather than in a command-substitution subshell.
require_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    fail "$then_text" "$what has no single nonempty $key field: [$rec]"
  printf -v "$var" '%s' "$val"
}

# require_nat <what> <value> — PC1's records name counts and ids in decimal; anything else is the
# Then failing, not a value to compare.
require_nat() {
  local what="$1" value="$2"
  case "$value" in
  '' | *[!0-9]*) fail "$then_text" "$what is not a natural number: [$value]" ;;
  esac
}

# require_positive_id <what> <value> — a live connection id is a positive natural.
require_positive_id() {
  local what="$1" value="$2"
  require_nat "$what" "$value"
  [ "$value" -gt 0 ] ||
    fail "$then_text" "$what=$value, expected a positive connection id"
}

# require_bool <what> <value> <expected> — the mode prints booleans as `true`/`false`.
require_bool() {
  local what="$1" value="$2" expected="$3"
  [ "$value" = "$expected" ] ||
    fail "$then_text" "$what=$value, expected $expected"
}

# require_equal <field> <later value> <earlier value> <earlier record> — bind a repeated field to
# the record it repeats, so a done record cannot disagree with the phase it summarizes.
require_equal() {
  local what="$1" got="$2" want="$3" origin="$4"
  [ "$got" = "$want" ] ||
    fail "$then_text" "$what=$got, but $origin=$want; the repeated field does not bind"
}

# require_distinct_id <what> <value> <other what> <other value> — two ids that name different live
# connections must not be equal. The ids are the operands; a boolean beside them is never trusted.
require_distinct_id() {
  local what="$1" value="$2" other="$3" other_value="$4"
  [ "$value" != "$other_value" ] ||
    fail "$then_text" "$what=$value collides with $other=$other_value"
}

# phase_record <phase> <output> — print the single `perLoopContext` record whose `phase` is
# <phase>, with the `perLoopContext|` prefix removed. Exits nonzero when there is not exactly one.
phase_record() {
  local phase="$1" out="$2" n rec
  n="$(printf '%s\n' "$out" | grep -c "^perLoopContext|phase=$phase|" || true)"
  [ "$n" -eq 1 ] || return 1
  rec="$(printf '%s\n' "$out" | grep "^perLoopContext|phase=$phase|" | head -n 1)"
  printf '%s' "${rec#perLoopContext|}"
}

check_pc1() {
  local out status total count
  local queues_rec context_a context_b distinct_rec teardown_rec done_rec
  local q_a_events q_b_events q_a_accepts q_b_accepts
  local q_a_own q_b_own q_a_foreign q_b_foreign q_isolated
  local a_listener a_accept a_connect a_token
  local b_listener b_accept b_connect b_token
  local d_a_accept d_b_accept d_a_connect d_b_connect d_flag
  local t_freed_a t_second_events t_second_accepts t_second_accept t_second_own t_usable
  local n_a_accept n_b_accept n_a_connect n_b_connect n_distinct
  local n_a_events n_b_events n_a_accepts n_b_accepts
  local n_a_foreign n_b_foreign n_isolated
  local n_freed_a n_second_accept n_second_connect n_usable n_ok
  local unique_initial i
  local -a prior_ids prior_names initial

  out="$(bounded lake exe controls --per-loop-context)"
  status=$?

  case "$out" in
  *"controls for the bridge axioms"*) : ;;
  *)
    setup_error "PC1: the controls executable did not print its baseline header" \
      "invocation: lake exe controls --per-loop-context" \
      "stdout began: $(printf '%s' "$out" | head -c 200)"
    ;;
  esac

  if [ "$status" -eq 124 ]; then
    setup_error "PC1: the invocation did not finish within ${watchdog_seconds}s" \
      "invocation: lake exe controls --per-loop-context" \
      "no record was read, so nothing is asserted either way"
  fi

  [ "$status" -eq 0 ] ||
    fail "$then_text" \
      "lake exe controls --per-loop-context exited $status before the promised run completed" \
      "output tail: $(printf '%s\n' "$out" | tail -n 5)"

  # --- The six phase records, exactly once each ------------------------------------------------
  total="$(printf '%s\n' "$out" | grep -c '^perLoopContext|' || true)"
  [ "$total" -eq 6 ] ||
    fail "$then_text" \
      "expected the six perLoopContext phase records, saw $total" \
      "without them the invocation produced no observable per-loop context behaviour"

  for phase in queues contextA contextB distinct teardown done; do
    count="$(printf '%s\n' "$out" | grep -c "^perLoopContext|phase=$phase|" || true)"
    [ "$count" -eq 1 ] ||
      fail "$then_text" \
        "phase=$phase appeared $count times, expected exactly once"
  done

  queues_rec="$(phase_record queues "$out")" ||
    fail "$then_text" "no single well-formed queues record"
  context_a="$(phase_record contextA "$out")" ||
    fail "$then_text" "no single well-formed contextA record"
  context_b="$(phase_record contextB "$out")" ||
    fail "$then_text" "no single well-formed contextB record"
  distinct_rec="$(phase_record distinct "$out")" ||
    fail "$then_text" "no single well-formed distinct record"
  teardown_rec="$(phase_record teardown "$out")" ||
    fail "$then_text" "no single well-formed teardown record"
  done_rec="$(phase_record done "$out")" ||
    fail "$then_text" "no single well-formed done record"

  record_is "$queues_rec" phase aEvents bEvents aAccepts bAccepts aOwnToken bOwnToken \
    aForeignToken bForeignToken isolated ||
    fail "$then_text" \
      "the queues record is not exactly phase/aEvents/bEvents/aAccepts/bAccepts/aOwnToken/bOwnToken/aForeignToken/bForeignToken/isolated: [$queues_rec]"
  record_is "$context_a" phase listener accept connect token ||
    fail "$then_text" \
      "the contextA record is not exactly phase/listener/accept/connect/token: [$context_a]"
  record_is "$context_b" phase listener accept connect token ||
    fail "$then_text" \
      "the contextB record is not exactly phase/listener/accept/connect/token: [$context_b]"
  record_is "$distinct_rec" phase aAccept bAccept aConnect bConnect distinct ||
    fail "$then_text" \
      "the distinct record is not exactly phase/aAccept/bAccept/aConnect/bConnect/distinct: [$distinct_rec]"
  record_is "$teardown_rec" phase freedA bSecondEvents bSecondAccepts bSecondAccept \
    bSecondOwnToken bUsable ||
    fail "$then_text" \
      "the teardown record is not exactly phase/freedA/bSecondEvents/bSecondAccepts/bSecondAccept/bSecondOwnToken/bUsable: [$teardown_rec]"
  record_is "$done_rec" phase aAccept bAccept aConnect bConnect distinct aEvents bEvents \
    aAccepts bAccepts aForeignToken bForeignToken isolated freedA bSecondAccept bSecondConnect \
    bUsable ok ||
    fail "$then_text" \
      "the done record is not exactly its promised phase/ids/counts/booleans/teardown/ok fields: [$done_rec]"

  # --- Queues: each context's own event set, asserted independently ----------------------------
  require_field q_a_events aEvents "$queues_rec" "the queues record"
  require_field q_b_events bEvents "$queues_rec" "the queues record"
  require_field q_a_accepts aAccepts "$queues_rec" "the queues record"
  require_field q_b_accepts bAccepts "$queues_rec" "the queues record"
  require_field q_a_own aOwnToken "$queues_rec" "the queues record"
  require_field q_b_own bOwnToken "$queues_rec" "the queues record"
  require_field q_a_foreign aForeignToken "$queues_rec" "the queues record"
  require_field q_b_foreign bForeignToken "$queues_rec" "the queues record"
  require_field q_isolated isolated "$queues_rec" "the queues record"

  require_nat aEvents "$q_a_events"
  require_nat bEvents "$q_b_events"
  require_nat aAccepts "$q_a_accepts"
  require_nat bAccepts "$q_b_accepts"
  # Each context queues exactly one connect, so its queue holds exactly two records once the loop has
  # run: the accept and the own-token connect completion. A third record is an extra or mixed event,
  # and a missing one means the queue did not carry the whole set the context produced.
  [ "$q_a_events" -eq 2 ] ||
    fail "$then_text" \
      "aEvents=$q_a_events, expected exactly 2: context A's own queue holds its one accept and its own-token connect completion, and nothing else"
  [ "$q_b_events" -eq 2 ] ||
    fail "$then_text" \
      "bEvents=$q_b_events, expected exactly 2: context B's own queue holds its one accept and its own-token connect completion, and nothing else"
  [ "$q_a_accepts" -eq 1 ] ||
    fail "$then_text" "aAccepts=$q_a_accepts, expected exactly one accepted connection in context A's queue"
  [ "$q_b_accepts" -eq 1 ] ||
    fail "$then_text" "bAccepts=$q_b_accepts, expected exactly one accepted connection in context B's queue"
  require_bool aOwnToken "$q_a_own" true
  require_bool bOwnToken "$q_b_own" true
  require_bool aForeignToken "$q_a_foreign" false
  require_bool bForeignToken "$q_b_foreign" false
  require_bool isolated "$q_isolated" true

  # --- Contexts: ids and listeners -------------------------------------------------------------
  require_field a_listener listener "$context_a" "the contextA record"
  require_field a_accept accept "$context_a" "the contextA record"
  require_field a_connect connect "$context_a" "the contextA record"
  require_field a_token token "$context_a" "the contextA record"
  require_field b_listener listener "$context_b" "the contextB record"
  require_field b_accept accept "$context_b" "the contextB record"
  require_field b_connect connect "$context_b" "the contextB record"
  require_field b_token token "$context_b" "the contextB record"

  require_positive_id aListener "$a_listener"
  require_positive_id bListener "$b_listener"
  [ "$a_listener" != "$b_listener" ] ||
    fail "$then_text" "aListener=$a_listener and bListener=$b_listener are the same listener"
  require_positive_id aToken "$a_token"
  require_positive_id bToken "$b_token"
  [ "$a_token" != "$b_token" ] ||
    fail "$then_text" "aToken=$a_token and bToken=$b_token are not distinct connect tokens"
  require_positive_id aAccept "$a_accept"
  require_positive_id aConnect "$a_connect"
  require_positive_id bAccept "$b_accept"
  require_positive_id bConnect "$b_connect"

  require_distinct_id aAccept "$a_accept" bAccept "$b_accept"
  require_distinct_id aConnect "$a_connect" bConnect "$b_connect"

  initial=("$a_accept" "$a_connect" "$b_accept" "$b_connect")
  prior_ids=("$a_accept" "$a_connect" "$b_accept" "$b_connect")
  prior_names=(aAccept aConnect bAccept bConnect)
  unique_initial="$(printf '%s\n' "${initial[@]}" | sort -u | wc -l)"
  [ "$unique_initial" -eq 4 ] ||
    fail "$then_text" \
      "the four initial live connection ids are not pairwise distinct: aAccept=$a_accept aConnect=$a_connect bAccept=$b_accept bConnect=$b_connect"

  # --- Distinct record repeats and binds the context ids ---------------------------------------
  require_field d_a_accept aAccept "$distinct_rec" "the distinct record"
  require_field d_b_accept bAccept "$distinct_rec" "the distinct record"
  require_field d_a_connect aConnect "$distinct_rec" "the distinct record"
  require_field d_b_connect bConnect "$distinct_rec" "the distinct record"
  require_field d_flag distinct "$distinct_rec" "the distinct record"

  require_equal "distinct.aAccept" "$d_a_accept" "$a_accept" "contextA.accept"
  require_equal "distinct.bAccept" "$d_b_accept" "$b_accept" "contextB.accept"
  require_equal "distinct.aConnect" "$d_a_connect" "$a_connect" "contextA.connect"
  require_equal "distinct.bConnect" "$d_b_connect" "$b_connect" "contextB.connect"
  require_bool "distinct.distinct" "$d_flag" true

  # --- Teardown: context A freed, context B still working --------------------------------------
  require_field t_freed_a freedA "$teardown_rec" "the teardown record"
  require_field t_second_events bSecondEvents "$teardown_rec" "the teardown record"
  require_field t_second_accepts bSecondAccepts "$teardown_rec" "the teardown record"
  require_field t_second_accept bSecondAccept "$teardown_rec" "the teardown record"
  require_field t_second_own bSecondOwnToken "$teardown_rec" "the teardown record"
  require_field t_usable bUsable "$teardown_rec" "the teardown record"

  require_nat freedA "$t_freed_a"
  [ "$t_freed_a" -eq 1 ] ||
    fail "$then_text" "freedA=$t_freed_a, expected 1: context A's teardown did not report released state"
  require_nat bSecondEvents "$t_second_events"
  [ "$t_second_events" -gt 0 ] ||
    fail "$then_text" "bSecondEvents=0: context B's queue held nothing after context A was freed"
  require_nat bSecondAccepts "$t_second_accepts"
  [ "$t_second_accepts" -eq 1 ] ||
    fail "$then_text" "bSecondAccepts=$t_second_accepts, expected exactly one second accept in context B"
  require_positive_id bSecondAccept "$t_second_accept"
  require_bool bSecondOwnToken "$t_second_own" true
  require_bool bUsable "$t_usable" true

  for i in "${!prior_ids[@]}"; do
    require_distinct_id bSecondAccept "$t_second_accept" "${prior_names[$i]}" "${prior_ids[$i]}"
  done

  # --- Done: every repeated field binds to its own earlier record -------------------------------
  require_field n_a_accept aAccept "$done_rec" "the done record"
  require_field n_b_accept bAccept "$done_rec" "the done record"
  require_field n_a_connect aConnect "$done_rec" "the done record"
  require_field n_b_connect bConnect "$done_rec" "the done record"
  require_field n_distinct distinct "$done_rec" "the done record"
  require_field n_a_events aEvents "$done_rec" "the done record"
  require_field n_b_events bEvents "$done_rec" "the done record"
  require_field n_a_accepts aAccepts "$done_rec" "the done record"
  require_field n_b_accepts bAccepts "$done_rec" "the done record"
  require_field n_a_foreign aForeignToken "$done_rec" "the done record"
  require_field n_b_foreign bForeignToken "$done_rec" "the done record"
  require_field n_isolated isolated "$done_rec" "the done record"
  require_field n_freed_a freedA "$done_rec" "the done record"
  require_field n_second_accept bSecondAccept "$done_rec" "the done record"
  require_field n_second_connect bSecondConnect "$done_rec" "the done record"
  require_field n_usable bUsable "$done_rec" "the done record"
  require_field n_ok ok "$done_rec" "the done record"

  require_equal "done.aAccept" "$n_a_accept" "$a_accept" "contextA.accept"
  require_equal "done.bAccept" "$n_b_accept" "$b_accept" "contextB.accept"
  require_equal "done.aConnect" "$n_a_connect" "$a_connect" "contextA.connect"
  require_equal "done.bConnect" "$n_b_connect" "$b_connect" "contextB.connect"
  require_equal "done.distinct" "$n_distinct" "$d_flag" "distinct.distinct"
  require_equal "done.aEvents" "$n_a_events" "$q_a_events" "queues.aEvents"
  require_equal "done.bEvents" "$n_b_events" "$q_b_events" "queues.bEvents"
  require_equal "done.aAccepts" "$n_a_accepts" "$q_a_accepts" "queues.aAccepts"
  require_equal "done.bAccepts" "$n_b_accepts" "$q_b_accepts" "queues.bAccepts"
  require_equal "done.aForeignToken" "$n_a_foreign" "$q_a_foreign" "queues.aForeignToken"
  require_equal "done.bForeignToken" "$n_b_foreign" "$q_b_foreign" "queues.bForeignToken"
  require_equal "done.isolated" "$n_isolated" "$q_isolated" "queues.isolated"
  require_equal "done.freedA" "$n_freed_a" "$t_freed_a" "teardown.freedA"
  require_equal "done.bSecondAccept" "$n_second_accept" "$t_second_accept" "teardown.bSecondAccept"
  require_equal "done.bUsable" "$n_usable" "$t_usable" "teardown.bUsable"

  require_positive_id bSecondConnect "$n_second_connect"
  for i in "${!prior_ids[@]}"; do
    require_distinct_id bSecondAccept "$n_second_accept" "${prior_names[$i]}" "${prior_ids[$i]}"
    require_distinct_id bSecondConnect "$n_second_connect" "${prior_names[$i]}" "${prior_ids[$i]}"
  done
  # B's two second-connection endpoints are different live connections, not one id reported twice.
  require_distinct_id bSecondAccept "$n_second_accept" bSecondConnect "$n_second_connect"

  require_bool "done.ok" "$n_ok" true

  printf 'PC1 ok: aAccept=%s aConnect=%s bAccept=%s bConnect=%s bSecondAccept=%s bSecondConnect=%s ok=%s\n' \
    "$a_accept" "$a_connect" "$b_accept" "$b_connect" "$n_second_accept" "$n_second_connect" "$n_ok"
}

case "${1:-}" in
PC1) check_pc1 ;;
*)
  setup_error "usage: tests/per-loop-context-contract.sh PC1" \
    "unknown or missing check: ${1:-<none>}"
  ;;
esac

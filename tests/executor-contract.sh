#!/usr/bin/env bash
#
# Behaviour checks for the LeanIn single-carrier executor.
#
# Each check drives the public boundary — the `controls` executable and the independent pure-model
# oracle in tests/ModelOracle.lean — and asserts on the records that boundary produced. Nothing here
# calls a private function: the boundary is the executable's stdout and the oracle's records.
#
# A check whose records are absent, repeated, malformed or relational-false exits 1 with the check's
# own assertion text. A failure before the assertion — the executable did not run, the library did
# not build, the oracle produced nothing, an invocation never returned — is a setup error with
# exit 2, so the two are never confused. The watchdog below only bounds an invocation so that a wait
# which never returns cannot hang the command forever; it reads no clock towards any relation and a
# bound expiry is reported as a defect of the invocation, never as an assertion result.
#
# The checks that compare records also exercise the instrument they compare through: a comparator
# asserted to accept a well-formed record pair and to reject plausible near misses cannot quietly
# pass a broken comparison. Such a control that does not hold is a fixture defect and is reported as
# a setup error, separately from the check's assertion.
#
# Usage, from the repository root:
#   nix develop -c bash tests/executor-contract.sh SC1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

# Seconds each invocation is allowed before it is bounded. Generous: it bounds a hang, it does not
# budget a run.
watchdog_seconds=300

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

# bounded <command...> — run the invocation under the watchdog.
bounded() {
  timeout "$watchdog_seconds" "$@"
}

# check_status <check> <status> <command...> — a nonzero status is a defect of the invocation, never
# an assertion. 124 is the watchdog bounding it: a wait that never returned produced no record to
# assert on, so it is reported as a defect, naming the check whose invocation was bounded, rather
# than as a pass or a failure of that check.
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

# tokens <record> — the |-separated fields of a record, one per line, the final line newline
# terminated so a `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the
# key is absent, repeated or empty, so a value is never bound from a neighbouring field, from a
# repeat of the key, or from the tail of a longer one.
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

# bound_field <variable> <key> <record> <what> — set <variable> to the record's single nonempty `key`
# value, or report a setup error naming <what>. The comparator's controls are built out of the
# oracle's own record through this, so a value the oracle did not produce cannot enter them. It
# writes through `printf -v` rather than stdout so that a setup error here exits this shell instead
# of a command-substitution subshell.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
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

# field_may_be_empty <key> <record> — the value of the record's single `key=` field, which may be the empty
# string. `field` and `record_is` reject an empty value deliberately, so this pair is that same binding stated
# for the fields whose *expected* value can be nothing at all — the second response of a connection that closed
# after the first, and the bytes a client reads from a peer that answered nothing. Exactly one occurrence is
# still required, so the value is still bound from its own field and never from a neighbour or a longer key.
field_may_be_empty() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] || return 1
  printf '%s' "$val"
}

# diff_field <variable> <key> <observed> <expected> — append a `key=observed (expected expected)` note to
# <variable> when the two differ. A clause's Then prints the notes it collected, so the conjunct that failed is
# named in the output rather than left for a reader to find by comparing two long lines.
diff_field() {
  local var="$1" key="$2" got="$3" want="$4"
  [ "$got" = "$want" ] ||
    printf -v "$var" '%s  %s=%s (expected %s)\n' "${!var}" "$key" "$got" "$want"
}

# canonical_ok <record> — a canonical operation record is exactly
# `op=<name>|pos=<natural>|task=<identity>|out=<outcome>`: four fields, in that order, each nonempty,
# nothing else.
canonical_ok() {
  local rec="$1" tok n=0
  while IFS= read -r tok; do
    n=$((n + 1))
    case "$n" in
    1) case "$tok" in op=?*) : ;; *) return 1 ;; esac ;;
    2) case "$tok" in
      pos=*) case "${tok#pos=}" in '' | *[!0-9]*) return 1 ;; esac ;;
      *) return 1 ;;
      esac ;;
    3) case "$tok" in task=?*) : ;; *) return 1 ;; esac ;;
    4) case "$tok" in out=?*) : ;; *) return 1 ;; esac ;;
    *) return 1 ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 4 ]
}

# compare_at <index> <left label> <left record> <right label> <right record> — the one parsed-record
# comparator that both the model-versus-implementation comparison and that comparison's own controls
# are built from. It is true when each record is four canonical fields and the `op`, `pos`, `task`
# and `out` values agree pairwise at that input index, every value taken from its own record's named
# field rather than from anywhere the value appears. On a mismatch it names the first disagreeing
# field on stdout and returns nonzero, so a caller reports the mismatch in its own terms — the SC3
# `Then` for the comparison, a fixture defect for a control.
compare_at() {
  local index="$1" llabel="$2" left="$3" rlabel="$4" right="$5" f lv rv
  canonical_ok "$left" ||
    {
      printf 'record %s is not four canonical fields in %s: [%s]' "$index" "$llabel" "$left"
      return 1
    }
  canonical_ok "$right" ||
    {
      printf 'record %s is not four canonical fields in %s: [%s]' "$index" "$rlabel" "$right"
      return 1
    }
  for f in op pos task out; do
    lv="$(field "$f" "$left")" ||
      {
        printf 'record %s has no single nonempty %s field in %s: [%s]' "$index" "$f" "$llabel" "$left"
        return 1
      }
    rv="$(field "$f" "$right")" ||
      {
        printf 'record %s has no single nonempty %s field in %s: [%s]' "$index" "$f" "$rlabel" "$right"
        return 1
      }
    if [ "$lv" != "$rv" ]; then
      printf 'record %s field %s: %s=%s %s=%s' "$index" "$f" "$llabel" "$lv" "$rlabel" "$rv"
      return 1
    fi
  done
  return 0
}

# trace_ok <trace> — true when <trace> is one or more canonical records joined by exactly one `;`
# between neighbours: no leading, trailing or doubled separator. Word splitting on IFS silently
# drops the empty fields those separators leave, so the separator structure is rejected before
# splitting, and every record that remains must still pass canonical_ok.
trace_ok() {
  local trace="$1" rec n=0
  [ -n "$trace" ] || return 1
  case "$trace" in
  ';'* | *';' | *';;'*) return 1 ;;
  esac
  local IFS=';'
  for rec in $trace; do
    canonical_ok "$rec" || return 1
    n=$((n + 1))
  done
  [ "$n" -gt 0 ]
}

# trace_records <trace> — the records of a trace, one per line. The split is exact only once trace_ok
# has rejected empty separators, which is why the detector control checks the shape first.
trace_records() {
  local IFS=';' rec
  for rec in $1; do printf '%s\n' "$rec"; done
}

# record_with <trace> <key> <value> — print the trace's single record whose own `key` field equals
# <value>. Exits nonzero when no record carries it, or when more than one does, so an absent or
# duplicated record fails rather than one of several being silently picked.
record_with() {
  local trace="$1" key="$2" wanted="$3" rec v n=0 found=""
  while IFS= read -r rec; do
    v="$(field "$key" "$rec")" || continue
    if [ "$v" = "$wanted" ]; then
      n=$((n + 1))
      found="$rec"
    fi
  done < <(trace_records "$trace")
  [ "$n" -eq 1 ] || return 1
  printf '%s' "$found"
}

# record_field_count <record> — the number of |-separated fields in a record.
record_field_count() {
  local tok n=0
  while IFS= read -r tok; do n=$((n + 1)); done < <(tokens "$1")
  printf '%s' "$n"
}

# event_index <event> <comma-separated observed events> — the 0-based position of <event>, or
# nonzero when it is absent. The positions of the observed events are the evidence a check reads;
# elapsed time is never consulted.
event_index() {
  local wanted="$1" list="$2" i=0 e
  local IFS=','
  for e in $list; do
    if [ "$e" = "$wanted" ]; then
      printf '%s' "$i"
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

# require_order <observed events> <event>... — true when every named event is present and the events
# appear in the given order.
require_order() {
  local list="$1"
  shift
  local prev=-1 ev idx
  for ev in "$@"; do
    idx="$(event_index "$ev" "$list")" || return 1
    [ "$idx" -gt "$prev" ] || return 1
    prev="$idx"
  done
  return 0
}

# await_order_ok <order> — true when a check's `order` field is exactly the events one nonblocking
# await recorded, each exactly once, in the order the check names: the continuation registered, the
# sibling's progress on the invoking carrier, the gated completion released, the awaiter resumed.
# The separator shape is rejected before splitting, so a dropped or empty event cannot leave a
# shorter list that still matches; and a value is never matched anywhere but in this named field.
await_order_ok() {
  local order="$1" e n=0
  case "$order" in '' | ','* | *',' | *',,'*) return 1 ;; esac
  local IFS=','
  for e in $order; do
    n=$((n + 1))
    case "$e" in
    await-registered | sibling-done | gate-released | await-completed) : ;;
    *) return 1 ;;
    esac
  done
  [ "$n" -eq 4 ] || return 1
  require_order "$order" await-registered sibling-done gate-released await-completed
}

# id_multiset_is <identity list> <id>... — true when a `queued`/`delivered` field parses to exactly
# the named identities, once each. The field is a bracketed comma-separated list of ids, so a
# dropped, empty, doubled, unknown or extra entry is rejected before any count is compared, and the
# ids are read out of that named field rather than matched anywhere the value appears. Order is not
# significant: the field is a multiset of identities, not a sequence.
id_multiset_is() {
  local list="$1"
  shift
  local -a want=("$@")
  local inner e i n=0 slot
  case "$list" in
  '['*']')
    inner="${list#"["}"
    inner="${inner%"]"}"
    ;;
  *) return 1 ;;
  esac
  case "$inner" in '' | ',' | ','* | *',' | *',,'*) return 1 ;; esac
  local IFS=','
  for e in $inner; do
    n=$((n + 1))
    slot=-1
    for i in "${!want[@]}"; do
      if [ "${want[$i]}" = "$e" ]; then
        slot="$i"
        break
      fi
    done
    [ "$slot" -ge 0 ] || return 1
    want[slot]=""
  done
  [ "$n" -eq "${#want[@]}" ]
}

# id_sequence_is <identity list> <id>... — true when a `fifo`/`lifo`/`flush` field parses to exactly
# the named identities, in exactly the named order, once each. The field is read with the same
# bracketed comma-separated syntax id_multiset_is accepts, so a dropped, empty, doubled, unknown or
# extra entry is rejected; unlike id_multiset_is the order *is* the assertion, because these fields
# are receipt sequences, and a token-preserving reordering is exactly the defect they must catch.
id_sequence_is() {
  local list="$1"
  shift
  local -a want=("$@")
  local inner e i=0
  case "$list" in
  '['*']')
    inner="${list#"["}"
    inner="${inner%"]"}"
    ;;
  *) return 1 ;;
  esac
  case "$inner" in '' | ',' | ','* | *',' | *',,'*) return 1 ;; esac
  local IFS=','
  for e in $inner; do
    [ "$i" -lt "${#want[@]}" ] || return 1
    [ "${want[$i]}" = "$e" ] || return 1
    i=$((i + 1))
  done
  [ "$i" -eq "${#want[@]}" ]
}

# event_stream_is <event list> <event>... — true when a `phase` field parses to exactly the named
# events, once each, in exactly the named order. The field is a bare comma-separated event stream
# like `order` and `observed`, so its separator shape is rejected before splitting and every event is
# read out of this named field; the order *is* the assertion, because a stream that recorded the same
# events in another order is exactly the defect this detector must catch.
event_stream_is() {
  local list="$1"
  shift
  local -a want=("$@")
  local e i=0
  case "$list" in '' | ','* | *',' | *',,'*) return 1 ;; esac
  local IFS=','
  for e in $list; do
    [ "$i" -lt "${#want[@]}" ] || return 1
    [ "${want[$i]}" = "$e" ] || return 1
    i=$((i + 1))
  done
  [ "$i" -eq "${#want[@]}" ]
}

# bracketed <id>... — render identities in the field syntax the checks parse, `[a,b,...]`, so a
# detector's control is fed the expectation it was built from rather than a retyped string.
bracketed() {
  local IFS=','
  printf '[%s]' "$*"
}

# comma_list <event>... — render a bare comma-separated list, the field syntax a `phase`/`order`
# stream uses, so a detector's control is fed the expectation it was built from rather than a retyped
# string.
comma_list() {
  local IFS=','
  printf '%s' "$*"
}

# The trace body of an `exec|replay|seed=<seed>|<trace>` record.
replay_trace() {
  local rec="$1" rest
  case "$rec" in
  exec\|replay\|seed=*\|*) : ;;
  *) return 1 ;;
  esac
  rest="${rec#exec|replay|seed=}"
  printf '%s' "${rest#*|}"
}

# First record where two ;-separated canonical traces differ.
first_differing_record() {
  local IFS=';' a b i
  read -r -a a <<<"$1"
  read -r -a b <<<"$2"
  i=0
  while [ "$i" -lt "${#a[@]}" ] || [ "$i" -lt "${#b[@]}" ]; do
    if [ "${a[$i]:-}" != "${b[$i]:-}" ]; then
      printf 'record %d: [%s] vs [%s]' "$i" "${a[$i]:-}" "${b[$i]:-}"
      return
    fi
    i=$((i + 1))
  done
  printf 'records match record-for-record'
}

# The control executable prints an affirmative baseline header before any observation.
require_header() {
  case "$1" in
  *"controls for the bridge axioms"*) : ;;
  *) setup_error "the control executable did not print its baseline header" \
    "stdout began: $(printf '%s' "$1" | head -c 200)" ;;
  esac
}

# --- the await-order detector's own control, run inside the SC1 invocation ————————————————————————
# The sibling-before-release relation is only as strong as await_order_ok: a detector that accepted
# a reversed or sibling-less stream would let a blocking await pass, and one that rejected the
# genuine stream would fail a correct run. Before the executor's record is read, assert the
# detector's contract on the complete stream this check names and on the two near misses it must
# reject: the same events with the gate released before the sibling progressed, and the stream a
# blocking await would leave, in which the sibling never progresses at all. These are checks on the
# detector, so a control that does not hold is a fixture defect reported as a setup error, never as
# the SC1 Then. The streams are written here rather than taken from an invocation because the
# detector's contract is shaped by the record syntax alone, not by any value the executor produced.
check_await_order_detector() {
  local valid='await-registered,sibling-done,gate-released,await-completed'
  local reversed='await-registered,gate-released,sibling-done,await-completed'
  local no_sibling='await-registered,gate-released,await-completed'
  local -a names=(gate-before-sibling no-sibling-progress)
  local -a streams=("$reversed" "$no_sibling")
  local i

  await_order_ok "$valid" ||
    setup_error "the await-order detector rejects the complete stream it must accept" \
      "order: [$valid]" \
      "the detector's own control, not the SC1 Then"
  printf 'SC1 control: accepted the complete await stream [%s]\n' "$valid"

  for i in "${!streams[@]}"; do
    if await_order_ok "${streams[$i]}"; then
      setup_error "the await-order detector accepted a near miss it must reject: ${names[$i]}" \
        "order: [${streams[$i]}]" \
        "the detector's own control, not the SC1 Then"
    fi
    printf 'SC1 control: rejected %s [%s]\n' "${names[$i]}" "${streams[$i]}"
  done
}

# --- SC1 — the awaiter yields to its sibling on the invoking carrier before the gated wake.
check_sc1() {
  local out status line caller body sibling waker result order
  local -a records=()

  check_await_order_detector

  out="$(bounded lake exe controls --executor-single)"
  status=$?
  check_status SC1 "$status" "lake exe controls --executor-single"
  require_header "$out"

  mapfile -t records < <(grep '^exec|single|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "expected exactly one exec|single| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#exec|single|}" caller body sibling waker result order ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "the record is not exactly caller/body/sibling/waker/result/order with nonempty values: [$line]"

  caller="$(field caller "$line")" ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "no single nonempty caller field: [$line]"
  body="$(field body "$line")" ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "no single nonempty body field: [$line]"
  sibling="$(field sibling "$line")" ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "no single nonempty sibling field: [$line]"
  waker="$(field waker "$line")" ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "no single nonempty waker field: [$line]"
  result="$(field result "$line")" ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "no single nonempty result field: [$line]"
  order="$(field order "$line")" ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "no single nonempty order field: [$line]"

  [ "$body" = "$caller" ] ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "caller=$caller body=$body: the body did not run on the invoking caller thread"
  [ "$sibling" = "$caller" ] ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "caller=$caller sibling=$sibling: the sibling did not progress on the invoking carrier"
  [ "$waker" != "$caller" ] ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "caller=$caller waker=$waker: the body ran on the waker thread"
  [ "$result" = "7" ] ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "result=$result: the awaited task did not return 7"
  await_order_ok "$order" ||
    fail "SC1 Then: caller task must yield to sibling before external wake" \
      "order=[$order]: the recorded events do not show the sibling's progress before the gate release"

  printf 'SC1 ok: caller=%s body=%s sibling=%s waker=%s result=%s order=%s\n' \
    "$caller" "$body" "$sibling" "$waker" "$result" "$order"
}

# --- the staged-delivery detector's own control, run inside the SC2 invocation ————————————————————
# The shutdown claim is only as strong as id_multiset_is: a detector that accepted an empty or
# duplicated delivery would let a shutdown that completed nothing pass beside a `remaining=0`, and one
# that bound the staging order would fail a correct run whose bodies finished in another order. Before
# the executor's record is read, assert the detector's contract on the staged identities — it accepts
# them in either delivery order — and on the two near misses it must reject: an empty delivery beside
# `remaining=0`, and a duplicated `31` with `32` missing beside `remaining=0`. These are checks on the
# detector, so a control that does not hold is a fixture defect reported as a setup error, never as
# the SC2 Then, and the near misses never stand in for the executor's own receipts.
check_staged_delivery_detector() {
  local -a staged=(31 32)
  local wellformed='[31,32]' reversed='[32,31]' empty='[]' duplicated='[31,31]'

  id_multiset_is "$wellformed" "${staged[@]}" ||
    setup_error "the staged-delivery detector rejects the identities it must accept" \
      "delivered: [$wellformed]" \
      "the detector's own control, not the SC2 Then"
  printf 'SC2 control: accepted the staged deliveries [%s]\n' "$wellformed"

  id_multiset_is "$reversed" "${staged[@]}" ||
    setup_error "the staged-delivery detector treats the staging order as significant" \
      "delivered: [$reversed]" \
      "the detector's own control, not the SC2 Then"
  printf 'SC2 control: accepted the same identities delivered in the other order [%s]\n' "$reversed"

  if id_multiset_is "$empty" "${staged[@]}"; then
    setup_error "the staged-delivery detector accepted an empty delivery beside remaining=0" \
      "delivered: [$empty] remaining=0" \
      "the detector's own control, not the SC2 Then"
  fi
  printf 'SC2 control: rejected an empty delivery beside remaining=0 [%s]\n' "$empty"

  if id_multiset_is "$duplicated" "${staged[@]}"; then
    setup_error "the staged-delivery detector accepted a duplicated 31 with 32 missing beside remaining=0" \
      "delivered: [$duplicated] remaining=0" \
      "the detector's own control, not the SC2 Then"
  fi
  printf 'SC2 control: rejected a duplicated delivery with an identity missing beside remaining=0 [%s]\n' "$duplicated"
}

# --- SC2 — an injected completion wakes a waiting blockOn in both event orders, and shutdown
# delivers the staged ready work exactly once each.
check_sc2() {
  local out status line before after observed queued delivered remaining
  local -a records=()
  local -a staged=(31 32)

  check_staged_delivery_detector

  out="$(bounded lake exe controls --executor-park)"
  status=$?
  check_status SC2 "$status" "lake exe controls --executor-park"
  require_header "$out"

  mapfile -t records < <(grep '^exec|park|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "expected exactly one exec|park| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#exec|park|}" before after observed queued delivered remaining ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "the record is not exactly before/after/observed/queued/delivered/remaining with nonempty values: [$line]"

  before="$(field before "$line")" ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "no single nonempty before field: [$line]"
  after="$(field after "$line")" ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "no single nonempty after field: [$line]"
  observed="$(field observed "$line")" ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "no single nonempty observed field: [$line]"
  queued="$(field queued "$line")" ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "no single nonempty queued field: [$line]"
  delivered="$(field delivered "$line")" ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "no single nonempty delivered field: [$line]"
  remaining="$(field remaining "$line")" ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "no single nonempty remaining field: [$line]"

  [ "$before" = "1" ] ||
    fail "SC2 Then: both wake results not observed exactly once" \
      "the pre-notification order completed ${before} times, expected exactly once"
  [ "$after" = "1" ] ||
    fail "SC2 Then: both wake results not observed exactly once" \
      "the parked-first order completed ${after} times, expected exactly once"

  require_order "$observed" pre-notify=emitted-before-park pre-notify=completed ||
    fail "SC2 Then: the pre-notification order was not observed to emit before completing" \
      "observed=$observed"
  require_order "$observed" parked-first=parked producer=emitted-after-park parked-first=completed ||
    fail "SC2 Then: the parked-first completion was not observed after the park and the producer's emission" \
      "observed=$observed"
  event_index drain=0 "$observed" >/dev/null ||
    fail "SC2 Then: shutdown did not drain the queued work" \
      "observed=$observed"

  # The staged ready identities, source-bound: the client's pre-shutdown staging receipt and the
  # receipts of the bodies a shutdown actually ran must both be exactly that staged pair, once each.
  id_multiset_is "$queued" "${staged[@]}" ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "queued=$queued: the staged ready identities ${staged[*]} were not the ones the client recorded as staged"
  id_multiset_is "$delivered" "${staged[@]}" ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "delivered=$delivered: the staged ready identities ${staged[*]} were not each completed exactly once"
  [ "$remaining" = "0" ] ||
    fail "SC2 Then: wake and queued shutdown deliveries not observed exactly once" \
      "remaining=$remaining: shutdown left queued work; remaining only corroborates the receipts above"

  printf 'SC2 ok: before=%s after=%s observed=%s queued=%s delivered=%s remaining=%s\n' \
    "$before" "$after" "$observed" "$queued" "$delivered" "$remaining"
}

# --- SC3 — the implementation's operation records match the pure model's records pairwise.
check_sc3() {
  local impl_out model_out status detail i index
  local -a model_records=() impl_records=()

  impl_out="$(bounded lake exe controls --executor-trace)"
  status=$?
  check_status SC3 "$status" "lake exe controls --executor-trace"
  require_header "$impl_out"

  model_out="$(bounded lake env lean --run tests/ModelOracle.lean)"
  status=$?
  check_status SC3 "$status" "lake env lean --run tests/ModelOracle.lean"

  mapfile -t model_records < <(grep '^model|trace|' <<<"$model_out" || true)
  mapfile -t impl_records < <(grep '^exec|trace|' <<<"$impl_out" || true)

  [ "${#model_records[@]}" -gt 0 ] ||
    setup_error "the model oracle produced no records; the comparison control is missing"

  local n="${#model_records[@]}" m="${#impl_records[@]}"

  # The comparator's own controls, in this same invocation and before it is trusted for the
  # comparison. It must accept a genuine oracle record against itself, and reject two near misses
  # built only from the oracle's own values — the first record with its `task` and `out` values
  # exchanged between those named fields, and the same record with its `pos` value replaced by the
  # oracle's next position. Each near miss must itself be a canonical record, so that its rejection
  # is attributable to the field mismatch and not to its shape. These are checks on the instrument;
  # a control that does not hold is a fixture defect, reported as a setup error, never as the SC3
  # Then below, whose own failure is the model-versus-implementation comparison.
  [ "$n" -ge 2 ] ||
    setup_error "the model oracle produced fewer than two records, so the comparator's one-position control cannot be built" \
      "records: $n"

  local mr
  for index in "${!model_records[@]}"; do
    mr="${model_records[$index]#model|trace|}"
    compare_at "$index" model "$mr" model "$mr" >/dev/null ||
      setup_error "the comparator rejects a genuine oracle record compared with itself" \
        "record $index: [$mr]" \
        "the comparator's own control, not the SC3 Then"
  done

  local m0="${model_records[0]#model|trace|}"
  local m1="${model_records[1]#model|trace|}"
  local op0 pos0 task0 out0 pos1
  op0="$(field op "$m0")" ||
    setup_error "the oracle's first record has no single nonempty op field" "record: [$m0]"
  pos0="$(field pos "$m0")" ||
    setup_error "the oracle's first record has no single nonempty pos field" "record: [$m0]"
  task0="$(field task "$m0")" ||
    setup_error "the oracle's first record has no single nonempty task field" "record: [$m0]"
  out0="$(field out "$m0")" ||
    setup_error "the oracle's first record has no single nonempty out field" "record: [$m0]"
  pos1="$(field pos "$m1")" ||
    setup_error "the oracle's second record has no single nonempty pos field" "record: [$m1]"

  [ "$task0" != "$out0" ] ||
    setup_error "the oracle's first record holds the same value in task and out, so the field-swap control would be vacuous" \
      "record 0: [$m0]"
  [ "$pos1" != "$pos0" ] ||
    setup_error "the oracle's first two records share a position, so the one-position control would be vacuous" \
      "record 0: [$m0]" "record 1: [$m1]"

  local swapped="op=$op0|pos=$pos0|task=$out0|out=$task0"
  local shifted="op=$op0|pos=$pos1|task=$task0|out=$out0"
  canonical_ok "$swapped" ||
    setup_error "the field-swap control is not itself a canonical record" "record: [$swapped]"
  canonical_ok "$shifted" ||
    setup_error "the one-position control is not itself a canonical record" "record: [$shifted]"

  if compare_at 0 model "$m0" control "$swapped" >/dev/null; then
    setup_error "the comparator accepted a record with its task and out values exchanged" \
      "swapped record: [$swapped]" \
      "the comparator's own control, not the SC3 Then"
  fi
  if compare_at 0 model "$m0" control "$shifted" >/dev/null; then
    setup_error "the comparator accepted a record shifted by one input position" \
      "shifted record: [$shifted]" \
      "the comparator's own control, not the SC3 Then"
  fi

  printf 'SC3 control: accepted all %d oracle records against themselves; rejected the task/out swap [%s] and the one-position shift [%s]\n' \
    "$n" "$swapped" "$shifted"

  i=0
  while [ "$i" -lt "$n" ] && [ "$i" -lt "$m" ]; do
    local mv="${model_records[$i]#model|trace|}"
    local ev="${impl_records[$i]#exec|trace|}"
    if ! detail="$(compare_at "$i" model "$mv" implementation "$ev")"; then
      fail "SC3 Then: model trace != implementation trace" \
        "$detail" \
        "model[$i]=[$mv] implementation[$i]=[$ev]"
    fi
    i=$((i + 1))
  done

  if [ "$m" -ne "$n" ]; then
    local -a model_join=() impl_join=()
    local r mj ij
    for r in "${model_records[@]}"; do model_join+=("${r#model|trace|}"); done
    for r in "${impl_records[@]}"; do impl_join+=("${r#exec|trace|}"); done
    mj="$(
      IFS=';'
      printf '%s' "${model_join[*]}"
    )"
    ij="$(
      IFS=';'
      printf '%s' "${impl_join[*]}"
    )"
    fail "SC3 Then: model trace != implementation trace" \
      "model records: $n, implementation records: $m" \
      "model trace: [$mj]" \
      "implementation trace: [$ij]"
  fi

  printf 'SC3 ok: %d records match pairwise\n' "$n"
}

# --- the trace detector's own control, run inside the SC4 invocation ————————————————
# The replay comparison is only as strong as trace_ok: a detector that accepted a malformed trace
# would let a broken comparison pass, and one that rejected a well-formed trace would fail a correct
# replay. Before the replay runs, assert the detector's contract on a well-formed two-record trace —
# it accepts it and parses it as exactly two records of four fields each — and on the five near
# misses the separator rule must reject: an empty trace, one with a leading `;`, one with a trailing
# `;`, one with a doubled `;;`, and one that is a lone `;`. The per-record lookup the failure binding
# reads through is exercised here too: it finds the single record carrying a named field value, and
# rejects a value that no record carries or that two records carry. These are checks on the
# instruments, so a control that does not hold is a fixture defect reported as a setup error, never
# as the SC4 Then. The traces are written here rather than taken from an invocation because these
# contracts are shaped by the record syntax alone, not by any value the executor produced.
check_trace_detector() {
  local valid='op=submit|pos=0|task=0|out=inflight1;op=take|pos=1|task=0|out=taken1'
  local empty='' leading=';op=submit|pos=0|task=0|out=inflight1'
  local trailing='op=submit|pos=0|task=0|out=inflight1;'
  local doubled='op=submit|pos=0|task=0|out=inflight1;;op=take|pos=1|task=0|out=taken1'
  local lone=';'
  local rec nfields nrecords=0
  local -a names=(empty leading-semicolon trailing-semicolon doubled-semicolon lone-semicolon)
  local -a traces=("$empty" "$leading" "$trailing" "$doubled" "$lone")
  local i

  trace_ok "$valid" ||
    setup_error "the canonical-trace detector rejects a well-formed two-record trace" \
      "trace: [$valid]" \
      "the detector's own control, not the SC4 Then"

  while IFS= read -r rec; do
    nfields="$(record_field_count "$rec")"
    [ "$nfields" -eq 4 ] ||
      setup_error "the canonical-trace detector parsed a record of the well-formed trace as $nfields fields, not four" \
        "record: [$rec]" \
        "the detector's own control, not the SC4 Then"
    nrecords=$((nrecords + 1))
  done < <(trace_records "$valid")
  [ "$nrecords" -eq 2 ] ||
    setup_error "the canonical-trace detector parsed the well-formed trace as $nrecords records, not two" \
      "trace: [$valid]" \
      "the detector's own control, not the SC4 Then"

  printf 'SC4 control: accepted the well-formed two-record trace as %d records of four fields each\n' "$nrecords"
  for i in "${!traces[@]}"; do
    if trace_ok "${traces[$i]}"; then
      setup_error "the canonical-trace detector accepted a near miss it must reject: ${names[$i]}" \
        "trace: [${traces[$i]}]" \
        "the detector's own control, not the SC4 Then"
    fi
    printf 'SC4 control: rejected %s [%s]\n' "${names[$i]}" "${traces[$i]}"
  done

  # The per-record lookup the failure binding reads through: it must find the one record carrying a
  # named field value, and reject both a value no record carries and a value two records carry.
  local hit
  hit="$(record_with "$valid" pos 1)" ||
    setup_error "the record lookup found no single record carrying a position that is present" \
      "trace: [$valid]" \
      "the detector's own control, not the SC4 Then"
  [ "$(field task "$hit")" = "0" ] ||
    setup_error "the record lookup returned a record whose task field is not the one at that position" \
      "record: [$hit]" \
      "the detector's own control, not the SC4 Then"
  if record_with "$valid" pos 9 >/dev/null; then
    setup_error "the record lookup accepted a position no record carries" \
      "trace: [$valid]" \
      "the detector's own control, not the SC4 Then"
  fi
  local shared='op=submit|pos=0|task=0|out=inflight1;op=take|pos=0|task=0|out=taken1'
  if record_with "$shared" pos 0 >/dev/null; then
    setup_error "the record lookup picked one of two records carrying the same position" \
      "trace: [$shared]" \
      "the detector's own control, not the SC4 Then"
  fi
  printf 'SC4 control: the record lookup bound pos=1 to task=0 and rejected an absent and a shared position\n'
}

# --- SC4 — a staged scripted failure replays to byte-identical traces; an alternate script differs.
check_sc4() {
  local seed="7" status l1 l2 l3 t1 t2 t3 s1 s2 s3
  local out1 out2 out3
  local -a r1=() r2=() r3=()
  # The staged failing script: the main script fails task identity 1 at input position 3 with the
  # outcome `error:seeded-failure`, and the alternate script delivers identity 2 at that position
  # instead, so the two traces differ by construction rather than by chance.
  local fail_pos="3" fail_task="1" fail_out="error:seeded-failure" alternate_task="2"
  local main_trace fr pos_v task_v out_v alt_at alt_slot

  check_trace_detector

  out1="$(bounded lake exe controls --executor-replay --seed="$seed" --script=main)"
  status=$?
  check_status SC4 "$status" "lake exe controls --executor-replay --seed=$seed --script=main (run 1)"
  require_header "$out1"
  mapfile -t r1 < <(grep '^exec|replay|' <<<"$out1" || true)

  out2="$(bounded lake exe controls --executor-replay --seed="$seed" --script=main)"
  status=$?
  check_status SC4 "$status" "lake exe controls --executor-replay --seed=$seed --script=main (run 2)"
  require_header "$out2"
  mapfile -t r2 < <(grep '^exec|replay|' <<<"$out2" || true)

  out3="$(bounded lake exe controls --executor-replay --seed="$seed" --script=alternate)"
  status=$?
  check_status SC4 "$status" "lake exe controls --executor-replay --seed=$seed --script=alternate"
  require_header "$out3"
  mapfile -t r3 < <(grep '^exec|replay|' <<<"$out3" || true)

  [ "${#r1[@]}" -eq 1 ] && [ "${#r2[@]}" -eq 1 ] && [ "${#r3[@]}" -eq 1 ] ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" \
      "expected exactly one exec|replay| record per invocation, saw $((${#r1[@]} + ${#r2[@]} + ${#r3[@]})) over three"

  l1="${r1[0]}"
  l2="${r2[0]}"
  l3="${r3[0]}"

  t1="$(replay_trace "$l1")" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" "main run 1: malformed record [$l1]"
  t2="$(replay_trace "$l2")" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" "main run 2: malformed record [$l2]"
  t3="$(replay_trace "$l3")" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" "alternate: malformed record [$l3]"

  s1="$(field seed "$l1")" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" \
      "main run 1: no single nonempty seed field: [$l1]"
  s2="$(field seed "$l2")" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" \
      "main run 2: no single nonempty seed field: [$l2]"
  s3="$(field seed "$l3")" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" \
      "alternate: no single nonempty seed field: [$l3]"

  [ "$s1" = "$seed" ] && [ "$s2" = "$seed" ] && [ "$s3" = "$seed" ] ||
    fail "SC4 Then: a replay record's seed does not match the seed given on the command line" \
      "command seed=$seed, parsed seeds: run1=$s1 run2=$s2 alternate=$s3"

  trace_ok "$t1" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" \
      "main run 1: not a nonempty run of canonical records [$t1]"
  trace_ok "$t2" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" \
      "main run 2: not a nonempty run of canonical records [$t2]"
  trace_ok "$t3" ||
    fail "SC4 Then: canonical failure trace absent, cannot replay" \
      "alternate: not a nonempty run of canonical records [$t3]"

  [ "$t1" = "$t2" ] ||
    fail "SC4 Then: replay trace differs for the same seed and script" \
      "seed=$seed script=main" \
      "first differing $(first_differing_record "$t1" "$t2")"

  # The staged failure, bound per trace: each same-seed trace of the main script carries exactly one
  # record with `op=fail`, and that record's own `pos`, `task` and `out` fields are the staged
  # position, identity and outcome — not those tokens appearing somewhere in the trace.
  for main_trace in "$t1" "$t2"; do
    fr="$(record_with "$main_trace" op fail)" ||
      fail "SC4 Then: the staged scripted failure is not reproduced at its position, identity and outcome" \
        "trace: [$main_trace]" \
        "expected exactly one record with op=fail"
    pos_v="$(field pos "$fr")" ||
      fail "SC4 Then: the staged scripted failure is not reproduced at its position, identity and outcome" \
        "failure record: [$fr]" "no single nonempty pos field"
    task_v="$(field task "$fr")" ||
      fail "SC4 Then: the staged scripted failure is not reproduced at its position, identity and outcome" \
        "failure record: [$fr]" "no single nonempty task field"
    out_v="$(field out "$fr")" ||
      fail "SC4 Then: the staged scripted failure is not reproduced at its position, identity and outcome" \
        "failure record: [$fr]" "no single nonempty out field"
    [ "$pos_v" = "$fail_pos" ] && [ "$task_v" = "$fail_task" ] && [ "$out_v" = "$fail_out" ] ||
      fail "SC4 Then: the staged scripted failure is not reproduced at its position, identity and outcome" \
        "failure record: [$fr]" \
        "staged: pos=$fail_pos task=$fail_task out=$fail_out"
    printf 'SC4: a main trace carries one failure record at pos=%s task=%s out=%s\n' "$pos_v" "$task_v" "$out_v"
  done

  [ "$t3" != "$t1" ] ||
    fail "SC4 Then: the alternate script produced the same canonical trace" \
      "seed=$seed: the trace comparison cannot distinguish the two scripts"

  # The alternate script's difference is positional and identities, not chance: at the staged position
  # it carries the alternate identity.
  alt_at="$(record_with "$t3" pos "$fail_pos")" ||
    fail "SC4 Then: the alternate script did not change the staged task identity" \
      "alternate trace: [$t3]" \
      "no single record at the staged position pos=$fail_pos"
  alt_slot="$(field task "$alt_at")" ||
    fail "SC4 Then: the alternate script did not change the staged task identity" \
      "alternate record: [$alt_at]" "no single nonempty task field"
  [ "$alt_slot" = "$alternate_task" ] ||
    fail "SC4 Then: the alternate script did not change the staged task identity" \
      "alternate record at pos=$fail_pos: [$alt_at]" \
      "staged alternate identity $alternate_task, main identity $fail_task"
  printf 'SC4: the alternate trace carries task=%s at pos=%s where the main trace carries task=%s\n' \
    "$alt_slot" "$fail_pos" "$fail_task"

  printf 'SC4 ok: seed=%s main trace identical across two fresh invocations, each with one op=fail at pos=%s task=%s out=%s; alternate trace differs\n' \
    "$seed" "$fail_pos" "$fail_task" "$fail_out"
}

# steps_on <bracketed identity list> <carrier> — true when the list is nonempty and every entry is the
# carrier. The syntax is the one id_sequence_is accepts, checked here for the same reasons: a dropped,
# empty, doubled or extra entry is rejected before any entry is compared.
steps_on() {
  local list="$1" carrier="$2" inner e
  case "$list" in
  '['*']')
    inner="${list#"["}"
    inner="${inner%"]"}"
    ;;
  *) return 1 ;;
  esac
  case "$inner" in '' | ',' | ','* | *',' | *',,'*) return 1 ;; esac
  local IFS=','
  for e in $inner; do
    [ "$e" = "$carrier" ] || return 1
  done
  return 0
}

# --- SC6 — real work runs on one carrier, and a pool worker only ever enqueues ————————————————————————
check_sc6() {
  local out status line caller steps external value remaining
  local -a records=()
  # The two numbers the program's own value is the sum of, named here because the contract names them.
  local child_value=11 external_value=5
  local expect_value=$((child_value + external_value))

  # The measurement's own control, before the invocation is read: the detector must accept a list of one
  # thread and reject a list carrying another, or a runtime that quietly handed a body to the pool would pass.
  steps_on '[9,9]' '9' ||
    setup_error "the carrier-only step detector rejects a list of one thread" \
      "steps: [[9,9]]" \
      "the detector's own control, not the SC6 Then"
  if steps_on '[9,8]' '9'; then
    setup_error "the carrier-only step detector accepted a step that ran on another thread" \
      "steps: [[9,8]]" \
      "the detector's own control, not the SC6 Then"
  fi
  printf 'SC6 control: the carrier-only detector accepted two steps on one thread and rejected a foreign one\n'

  out="$(bounded lake exe controls --runtime-threads)"
  status=$?
  check_status SC6 "$status" "lake exe controls --runtime-threads"
  require_header "$out"

  mapfile -t records < <(grep '^exec|runtime|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC6 Then: the runtime did not report where its steps ran" \
      "expected exactly one exec|runtime| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#exec|runtime|}" caller steps external value remaining ||
    fail "SC6 Then: the runtime did not report where its steps ran" \
      "the record is not exactly caller/steps/external/value/remaining with nonempty values: [$line]"

  caller="$(field caller "$line")" ||
    fail "SC6 Then: the runtime did not report where its steps ran" "no single nonempty caller field: [$line]"
  steps="$(field steps "$line")" ||
    fail "SC6 Then: the runtime did not report where its steps ran" "no single nonempty steps field: [$line]"
  external="$(field external "$line")" ||
    fail "SC6 Then: the runtime did not report where its steps ran" "no single nonempty external field: [$line]"
  value="$(field value "$line")" ||
    fail "SC6 Then: the runtime did not report where its steps ran" "no single nonempty value field: [$line]"
  remaining="$(field remaining "$line")" ||
    fail "SC6 Then: the runtime did not report where its steps ran" "no single nonempty remaining field: [$line]"

  # Every step the runtime ran, on the thread the caller started it on.
  steps_on "$steps" "$caller" ||
    fail "SC6 Then: a task step ran off the caller's thread" \
      "steps=$steps caller=$caller" \
      "the single-carrier claim is that the driver, every body and every resumption are one thread"

  # …and the measurement is not vacuous: another thread was in the picture and was observed.
  [ "$external" != "$caller" ] ||
    fail "SC6 Then: no other thread was observable, so the thread identities establish nothing" \
      "external=$external caller=$caller" \
      "the external completion must have run on a pool worker"

  [ "$value" = "$expect_value" ] ||
    fail "SC6 Then: the awaited values did not both arrive" \
      "value=$value" \
      "expected the child's $child_value plus the external completion's $external_value"

  [ "$remaining" = "0" ] ||
    fail "SC6 Then: the runtime held work when the program finished" "remaining=$remaining"

  printf 'SC6 ok: steps=%s all on caller=%s; external=%s is another thread; value=%s; remaining=%s\n' \
    "$steps" "$caller" "$external" "$value" "$remaining"
}

# --- the queue expectation the SC5 checks read, derived from the pool model ————————————————————————
# Every number here is the model's, not an invocation's. The script has two phases. Phase one submits
# 0..256 before taking any, then drains that whole batch. `cap` is 256 (`LeanIn/Model/Pool.lean:52`)
# and the placement rule `Pool.submit` uses keeps the older half of a full ring while moving the
# *newer* half to `inject` (`:119-125`). That direction is Tokio's, and `queue.rs:295` gives the
# reason: intake places work in the first half, so a task found in the second half is provably not one
# just intaken from `inject`. So 257 submissions of 0..256 — split `take (256 / 2)` from
# `drop (256 / 2)` — leave the ring holding 0..127 and the 257th identity 256, and `inject` holding
# 128..255. `Pool.take`'s `takeFromRing` serves the ring before `inject` (`:81-86`), so the batch's
# take receipts are 0..127 and then 256, followed by the spilled 128..255: that is `fifo`. 300 and 301
# are staged only in phase two, after that drain, so neither appears in it.
# Phase two is a fresh tick: the client stages 300,301 as FIFO queue work and local `spawn`s 400
# through the public operation, whose body locally `spawn`s 401, and so on to 403. `lifoCap` is 3
# (`:49`) and `Pool.take` polls the LIFO slot while the tick's allowance lasts and flushes a slot that
# is still occupied once the allowance is spent (`:89-101`), so the slot holds 400, 401, 402 and then
# the still occupied 403 at the fourth decision: the slot receipts are 400,401,402, the pending 403 is
# flushed to `inject`, and the receipts after the flush are the ring's 300,301 followed by that
# flushed 403 — `flush`, a second-phase boundary separate from phase one's `fifo`. The slot
# observations the scheduler records at each decision are therefore 0:400, 1:401, 2:402 and 3:403 —
# the poll count and the identity the slot held before the take or flush.
#
# `fifo`, `lifo`, `flush` and `slotBefore` are receipt *sequences* and are read with id_sequence_is;
# `staged` and `delivered` are identity *multisets* and are read with id_multiset_is, because the
# order the bodies happen to finish in belongs to the client rather than to the claim. `phase` is the
# client's own ordered event stream — the drained first batch, the fresh tick, the two FIFO stagings
# and the root local spawn — and is read with event_stream_is.
queue_expectation() {
  local i
  # The ring's own receipts first — the older half it kept, and the identity that crossed its capacity
  # — then the newer half the placement rule spilled to `inject`.
  expected_fifo=()
  for ((i = 0; i <= 127; i++)); do expected_fifo+=("$i"); done
  expected_fifo+=(256)
  for ((i = 128; i <= 255; i++)); do expected_fifo+=("$i"); done
  expected_lifo=(400 401 402)
  expected_flush=(300 301 403)
  expected_slot=(0:400 1:401 2:402 3:403)
  # The client's own phase events, in the order the decision fixes them: `batch-drained` only once
  # all 257 first-batch takes have returned their receipts, `tick-start` for the fresh tick, then the
  # two FIFO stagings and the root local spawn.
  expected_phase=(batch-drained tick-start stage:300 stage:301 spawn:400)
  expected_staged=()
  for ((i = 0; i <= 256; i++)); do expected_staged+=("$i"); done
  expected_staged+=(300 301)
  for ((i = 400; i <= 403; i++)); do expected_staged+=("$i"); done
}

# --- the queue-receipt detectors' own control, run inside the SC5 invocation ————————————————————————
# The queue claim is only as strong as the three detectors it is read through: id_sequence_is for the
# `fifo`, `lifo`, `flush` and `slotBefore` receipt sequences, id_multiset_is for the `staged` and
# `delivered` identity sets, and event_stream_is for the client's ordered `phase` events. Before the
# executable's record is read, assert their contract on the expectation this check names — the full
# 263-identity receipt set, the modelled receipt order, the modelled slot occupancy
# 0:400,1:401,2:402,3:403, and the ordered phase stream — and on the six near misses they must
# reject: a staged/completed set with one identity duplicated and another missing, a token-preserving
# swap across the capacity crossing that the FIFO order is read through, a LIFO sequence that took a
# fourth poll instead of flushing the pending continuation, an always-empty slot, a phase-one `fifo`
# that carries 300/301 because they were staged before the first batch was drained, and a
# token-preserving `phase` stream that recorded those two stagings before `batch-drained`. These are
# checks on the detectors, so a control that does not hold is a fixture defect reported as a setup
# error, never as the SC5 Then, and every near miss is built from the expectation or the record
# syntax alone, never from the executable's receipts.
check_queue_receipt_detector() {
  local fifo_full lifo_full flush_full slot_full staged_full phase_full duplicated_missing swapped early_staged early_phase fourth_poll empty_slot tmp
  local i e

  queue_expectation

  fifo_full="$(bracketed "${expected_fifo[@]}")"
  lifo_full="$(bracketed "${expected_lifo[@]}")"
  flush_full="$(bracketed "${expected_flush[@]}")"
  slot_full="$(bracketed "${expected_slot[@]}")"
  staged_full="$(bracketed "${expected_staged[@]}")"
  phase_full="$(comma_list "${expected_phase[@]}")"

  id_multiset_is "$staged_full" "${expected_staged[@]}" ||
    setup_error "the staged/completed identity detector rejects the ${#expected_staged[@]}-identity receipt set it must accept" \
      "staged/delivered: [$staged_full]" \
      "the detectors' own control, not the SC5 Then"
  printf 'SC5 control: accepted the %d-identity staged and completed set\n' "${#expected_staged[@]}"

  id_sequence_is "$fifo_full" "${expected_fifo[@]}" ||
    setup_error "the FIFO receipt detector rejects the modelled ring take order it must accept" \
      "fifo: [$fifo_full]" \
      "the detectors' own control, not the SC5 Then"
  id_sequence_is "$lifo_full" "${expected_lifo[@]}" ||
    setup_error "the LIFO receipt detector rejects the modelled slot take order it must accept" \
      "lifo: [$lifo_full]" \
      "the detectors' own control, not the SC5 Then"
  id_sequence_is "$flush_full" "${expected_flush[@]}" ||
    setup_error "the post-flush receipt detector rejects the modelled order it must accept" \
      "flush: [$flush_full]" \
      "the detectors' own control, not the SC5 Then"
  id_sequence_is "$slot_full" "${expected_slot[@]}" ||
    setup_error "the slot-observation detector rejects the modelled slot occupancy it must accept" \
      "slotBefore: [$slot_full]" \
      "the detectors' own control, not the SC5 Then"
  event_stream_is "$phase_full" "${expected_phase[@]}" ||
    setup_error "the phase-stream detector rejects the ordered client action stream it must accept" \
      "phase: [$phase_full]" \
      "the detectors' own control, not the SC5 Then"
  printf 'SC5 control: accepted the modelled FIFO, LIFO, post-flush, slot-observation and phase streams\n'

  # One identity duplicated in place of another that is missing, the same count either way: a
  # detector reading a count, or a set without regard to a repeat, would accept this.
  duplicated_missing=()
  for e in "${expected_staged[@]}"; do
    [ "$e" = "0" ] && continue
    duplicated_missing+=("$e")
  done
  duplicated_missing+=(256)
  if id_multiset_is "$(bracketed "${duplicated_missing[@]}")" "${expected_staged[@]}"; then
    setup_error "the staged/completed identity detector accepted one identity duplicated and another missing" \
      "staged/delivered: [$(bracketed "${duplicated_missing[@]}")]" \
      "the detectors' own control, not the SC5 Then"
  fi
  printf 'SC5 control: rejected a completed set with 0 missing and 256 duplicated\n'

  # The two identities either side of the capacity crossing exchanged — the 256 the ring served last
  # and the 128 the spill to `inject` served first: every token is still present, so only a detector
  # that reads the *order* of the receipts rejects this.
  swapped=("${expected_fifo[@]}")
  i=128
  tmp="${swapped[$i]}"
  swapped[i]="${swapped[i + 1]}"
  swapped[i + 1]="$tmp"
  if id_sequence_is "$(bracketed "${swapped[@]}")" "${expected_fifo[@]}"; then
    setup_error "the FIFO receipt detector accepted a token-preserving swap across the capacity crossing" \
      "fifo: [$(bracketed "${swapped[@]}")]" \
      "the detectors' own control, not the SC5 Then"
  fi
  printf 'SC5 control: rejected the swapped capacity-crossing pair %s and %s\n' \
    "${expected_fifo[128]}" "${expected_fifo[129]}"

  # The phase boundary: a first-phase `fifo` that carries 300 and 301, which is what a client that
  # staged them before the first batch was drained would record. `Pool.take` serves the ring before
  # `inject`, so those later-phase identities land in the batch's own take receipts ahead of the
  # remaining `inject` work — `0..127,256,300,301,128..253` for the batch's 257 receipts — while the same
  # 263 identities are all still delivered once the drain finishes. Only the phase boundary `fifo`
  # binds rejects this, so the drained multiset alone can never carry the phase claim.
  early_staged=("${expected_fifo[@]:0:129}")
  early_staged+=(300 301)
  early_staged+=("${expected_fifo[@]:129:126}")
  if id_sequence_is "$(bracketed "${early_staged[@]}")" "${expected_fifo[@]}"; then
    setup_error "the FIFO receipt detector accepted 300/301 staged before the first batch was drained" \
      "fifo: [$(bracketed "${early_staged[@]}")]" \
      "the detectors' own control, not the SC5 Then"
  fi
  printf 'SC5 control: rejected a phase-one FIFO carrying %s,%s ahead of the drain\n' "300" "301"

  # The ordered phase stream's own near miss: the same five events, once each, with the two stagings
  # recorded before the `batch-drained` event they must follow, which is what a client that staged
  # `300` and `301` before the drain would record. Every token is still present exactly once, so only
  # a detector reading the stream's order rejects it, and the eventual `staged`/`delivered` sets stay
  # right — the `phase` assertion is what the early stage has to fail.
  early_phase="${expected_phase[2]},${expected_phase[3]},${expected_phase[0]},${expected_phase[1]},${expected_phase[4]}"
  if event_stream_is "$early_phase" "${expected_phase[@]}"; then
    setup_error "the phase-stream detector accepted staging before the first batch was drained" \
      "phase: [$early_phase]" \
      "the detectors' own control, not the SC5 Then"
  fi
  printf 'SC5 control: rejected a token-preserving early-stage phase stream [%s]\n' "$early_phase"

  # A fourth poll of the slot, carrying the identity the flush should have moved to `inject`: the
  # tokens are a superset of the correct sequence, so only the sequence length and order reject it.
  fourth_poll=("${expected_lifo[@]}" 403)
  if id_sequence_is "$(bracketed "${fourth_poll[@]}")" "${expected_lifo[@]}"; then
    setup_error "the LIFO receipt detector accepted a fourth poll instead of the allowance flush" \
      "lifo: [$(bracketed "${fourth_poll[@]}")]" \
      "the detectors' own control, not the SC5 Then"
  fi
  printf 'SC5 control: rejected a LIFO sequence that took %s as a fourth poll\n' "403"

  # An always-empty slot: every slot observation is `-`, the shape a client that recorded no
  # scheduler state — or a detector that merely counted entries — would emit. The populated-slot
  # control above is the affirmative half of the same sequence detector; this near miss is the
  # negative half, without which a vacuous allowance test would pass.
  empty_slot='[-,-,-,-]'
  if id_sequence_is "$empty_slot" "${expected_slot[@]}"; then
    setup_error "the slot-observation detector accepted an always-empty slot" \
      "slotBefore: [$empty_slot]" \
      "the detectors' own control, not the SC5 Then"
  fi
  printf 'SC5 control: rejected an always-empty slot [%s]\n' "$empty_slot"
}

# --- SC5 — the bounded FIFO ring, the LIFO allowance and the overflow keep every staged identity.
check_sc5() {
  local out status line staged phase fifo lifo flush slot delivered remaining
  local -a records=()

  queue_expectation
  check_queue_receipt_detector

  out="$(bounded lake exe controls --executor-queue)"
  status=$?
  check_status SC5 "$status" "lake exe controls --executor-queue"
  require_header "$out"

  mapfile -t records < <(grep '^exec|queue|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "expected exactly one exec|queue| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#exec|queue|}" staged phase fifo lifo flush slotBefore delivered remaining ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "the record is not exactly staged/phase/fifo/lifo/flush/slotBefore/delivered/remaining with nonempty values: [$line]"

  staged="$(field staged "$line")" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "no single nonempty staged field: [$line]"
  phase="$(field phase "$line")" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "no single nonempty phase field: [$line]"
  fifo="$(field fifo "$line")" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "no single nonempty fifo field: [$line]"
  lifo="$(field lifo "$line")" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "no single nonempty lifo field: [$line]"
  flush="$(field flush "$line")" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "no single nonempty flush field: [$line]"
  slot="$(field slotBefore "$line")" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "no single nonempty slotBefore field: [$line]"
  delivered="$(field delivered "$line")" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "no single nonempty delivered field: [$line]"
  remaining="$(field remaining "$line")" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "no single nonempty remaining field: [$line]"

  # The staged and completed identities, each read out of its own named field as a multiset: the
  # 263 identities must be staged once each and completed once each, so a duplicate, a missing
  # identity or an unknown one fails here rather than passing on the count.
  id_multiset_is "$staged" "${expected_staged[@]}" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "staged=$staged: the staged identities are not the ${#expected_staged[@]} expected ones, each once"
  id_multiset_is "$delivered" "${expected_staged[@]}" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "delivered=$delivered: the completed identities are not the ${#expected_staged[@]} staged ones, each exactly once"

  # The client's own ordered phase stream, read out of its named field: the first batch drains before
  # the fresh tick, and the two FIFO stagings and the root local spawn follow that drain. A stream
  # that recorded a `stage:300` or `stage:301` before `batch-drained` fails here even though the
  # `staged` and `delivered` sets above still hold all 263 identities and the batch's receipts look
  # right.
  event_stream_is "$phase" "${expected_phase[@]}" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "phase=$phase: the client's phase events are not the ordered batch-drained,tick-start,stage:300,stage:301,spawn:400"

  # The receipt sequences, each read out of its own named field in order: the capacity crossing of
  # phase one, the allowance's three polls and the flush that follows them in phase two. `fifo` binds
  # the first phase's boundary and `flush` the second's, so a 300/301 staged before the drain fails
  # the `fifo` sequence even though `staged` and `delivered` still hold all 263 identities.
  id_sequence_is "$fifo" "${expected_fifo[@]}" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "fifo=$fifo: the phase-one ring receipts are not the modelled 0..127 and 256 then 128..255; a 300/301 staged before the drain would appear here"
  id_sequence_is "$lifo" "${expected_lifo[@]}" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "lifo=$lifo: the slot's take receipts are not the modelled 400,401,402"
  id_sequence_is "$flush" "${expected_flush[@]}" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "flush=$flush: the post-flush receipts are not the modelled 300,301,403"
  id_sequence_is "$slot" "${expected_slot[@]}" ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "slotBefore=$slot: the scheduler's slot observations are not the modelled 0:400,1:401,2:402,3:403"
  [ "$remaining" = "0" ] ||
    fail "SC5 Then: queue capacity, LIFO flush or identities missing" \
      "remaining=$remaining: the drain left queued work; remaining only corroborates the receipts above"

  printf 'SC5 ok: %d staged identities each delivered once; phase=%s; fifo=%d lifo=%d flush=%d slotBefore=%d receipts in the modelled order; remaining=%s\n' \
    "${#expected_staged[@]}" "$phase" "${#expected_fifo[@]}" "${#expected_lifo[@]}" "${#expected_flush[@]}" "${#expected_slot[@]}" "$remaining"
}

# net_ok <record> — the socket observations of one invocation, as a detector so its own control can reuse it
# rather than a lookalike: one server thread, a client that is not on it, every reply exact, and the pool empty
# after every connection was awaited. `heldBefore` is the control for that last reading — it must be non-zero,
# because the reader is the same one and nothing else in the run shows it can see work.
net_ok() {
  local rec="$1" c st cam ec hb ifa
  c="$(field connections "$rec")" || return 1
  st="$(field serverThreads "$rec")" || return 1
  cam="$(field clientAmongServer "$rec")" || return 1
  ec="$(field echoes "$rec")" || return 1
  hb="$(field heldBefore "$rec")" || return 1
  ifa="$(field inFlightAfter "$rec")" || return 1
  [ "$st" = "1" ] || return 1
  [ "$cam" = "false" ] || return 1
  [ "$ec" = "$c" ] || return 1
  [ "$hb" != "0" ] || return 1
  [ "$ifa" = "0" ] || return 1
}

# --- SC7 — sockets on our carriers: one server thread, a client that is not on it, exact replies ————————————
check_sc7() {
  local out status line ctl connections server_threads client_among echoes held_before in_flight_after
  local ctl_threads_two ctl_threads_repeat ctl_perturbed
  local near
  local -a records=()

  out="$(bounded lake exe controls --runtime-net)"
  status=$?
  check_status SC7 "$status" "lake exe controls --runtime-net"
  require_header "$out"

  mapfile -t records < <(grep '^net|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC7 Then: socket work on the carrier not observed exactly once" \
      "expected exactly one net| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#net|}" connections serverThreads clientAmongServer echoes heldBefore inFlightAfter wallUs ||
    fail "SC7 Then: socket work on the carrier not observed exactly once" \
      "the record is not exactly connections/serverThreads/clientAmongServer/echoes/heldBefore/inFlightAfter/wallUs with nonempty values: [$line]"

  # The detector's own control, from the record syntax and the expectation alone: it must accept a
  # well-formed record, and reject the four near misses a runtime that ran socket work on another thread,
  # shared the carrier with the client, lost a task or dropped a connection's reply would produce.
  net_ok 'connections=16|serverThreads=1|clientAmongServer=false|echoes=16|heldBefore=3|inFlightAfter=0|wallUs=1' ||
    setup_error "SC7: the socket-observation detector rejected a well-formed record" \
      "the detectors' own control, not the SC7 Then"
  for near in \
    'connections=16|serverThreads=2|clientAmongServer=false|echoes=16|heldBefore=3|inFlightAfter=0|wallUs=1' \
    'connections=16|serverThreads=1|clientAmongServer=true|echoes=16|heldBefore=3|inFlightAfter=0|wallUs=1' \
    'connections=16|serverThreads=1|clientAmongServer=false|echoes=16|heldBefore=3|inFlightAfter=1|wallUs=1' \
    'connections=16|serverThreads=1|clientAmongServer=false|echoes=15|heldBefore=3|inFlightAfter=0|wallUs=1'; do
    if net_ok "$near"; then
      setup_error "SC7: the socket-observation detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC7 Then"
    fi
  done
  printf 'SC7 control: rejected a second server thread, a carrier shared with the client, a leaked task and a missed reply\n'

  ctl="$(grep '^netctl|' <<<"$out" | head -1)"
  [ -n "$ctl" ] ||
    setup_error "SC7: the detector controls are missing" "no netctl record in the invocation"
  record_is "${ctl#netctl|}" threadsOnTwo threadsOnRepeat perturbed ||
    setup_error "SC7: the detector-control record is not the expected shape" "control: [$ctl]"
  bound_field ctl_threads_two threadsOnTwo "$ctl" "SC7 control"
  bound_field ctl_threads_repeat threadsOnRepeat "$ctl" "SC7 control"
  bound_field ctl_perturbed perturbed "$ctl" "SC7 control"
  [ "$ctl_threads_two" = "2" ] ||
    setup_error "SC7: the distinct-thread detector did not count two on a two-distinct sample" \
      "threadsOnTwo=$ctl_threads_two"
  [ "$ctl_threads_repeat" = "1" ] ||
    setup_error "SC7: the distinct-thread detector did not collapse a repeat" \
      "threadsOnRepeat=$ctl_threads_repeat"
  [ "$ctl_perturbed" = "0" ] ||
    setup_error "SC7: the reply comparison matched a payload with one extra byte" \
      "perturbed=$ctl_perturbed"

  net_ok "${line#net|}" ||
    fail "SC7 Then: socket work was not observed to run on one carrier with every reply exact" \
      "record=[$line]"

  bound_field connections connections "$line" "SC7 Then"
  bound_field server_threads serverThreads "$line" "SC7 Then"
  bound_field client_among clientAmongServer "$line" "SC7 Then"
  bound_field echoes echoes "$line" "SC7 Then"
  bound_field held_before heldBefore "$line" "SC7 Then"
  bound_field in_flight_after inFlightAfter "$line" "SC7 Then"

  printf 'SC7 ok: connections=%s serverThreads=%s clientAmongServer=%s echoes=%s heldBefore=%s inFlightAfter=%s\n' \
    "$connections" "$server_threads" "$client_among" "$echoes" "$held_before" "$in_flight_after"
}

# time_ok <record> — SC8's timer observations as a detector, so its own control can reuse it: the record is
# about the Given's `16` sleepers (`sleepers` is `16`), every sleeper parked rather than occupied the carrier
# (`overlap` and `lateBeforeWake` both true), every one of them woke (`wakes` equals `sleepers`, hence `16`),
# the never-finished inner computation timed out while the immediate one did not, and the first writer's value
# survived both the second write and the late timer. `sleepUs` is a diagnostic and is deliberately not asserted.
time_ok() {
  local rec="$1" sleepers overlap late_before wakes timeout_hit timeout_miss first_wins late_timer
  sleepers="$(field sleepers "$rec")" || return 1
  overlap="$(field overlap "$rec")" || return 1
  late_before="$(field lateBeforeWake "$rec")" || return 1
  wakes="$(field wakes "$rec")" || return 1
  timeout_hit="$(field timeoutHit "$rec")" || return 1
  timeout_miss="$(field timeoutMiss "$rec")" || return 1
  first_wins="$(field firstWins "$rec")" || return 1
  late_timer="$(field lateTimerIgnored "$rec")" || return 1
  case "$sleepers" in '' | *[!0-9]*) return 1 ;; esac
  case "$wakes" in '' | *[!0-9]*) return 1 ;; esac
  [ "$sleepers" -eq 16 ] || return 1
  [ "$overlap" = "true" ] || return 1
  [ "$late_before" = "true" ] || return 1
  [ "$wakes" -eq "$sleepers" ] || return 1
  [ "$timeout_hit" = "none" ] || return 1
  [ "$timeout_miss" = "some:7" ] || return 1
  [ "$first_wins" = "some:1" ] || return 1
  [ "$late_timer" = "some:7" ] || return 1
}

# --- SC8 — timers on our carriers: sleeps that park rather than occupy, and timeouts that fire ————————————
check_sc8() {
  local out status line ctl sleepers overlap late_before_wakes wakes timeout_hit timeout_miss
  local ctl_blocking ctl_missing
  local near
  local -a records=()

  out="$(bounded lake exe controls --runtime-time)"
  status=$?
  check_status SC8 "$status" "lake exe controls --runtime-time"
  require_header "$out"

  mapfile -t records < <(grep '^time|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC8 Then: timer work on the carrier not observed exactly once" \
      "expected exactly one time| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#time|}" sleepers overlap lateBeforeWake wakes timeoutHit timeoutMiss firstWins lateTimerIgnored sleepUs ||
    fail "SC8 Then: timer work on the carrier not observed exactly once" \
      "the record is not exactly sleepers/overlap/lateBeforeWake/wakes/timeoutHit/timeoutMiss/firstWins/lateTimerIgnored/sleepUs with nonempty values: [$line]"

  # The detector's own control, from the record syntax and the expectation alone.
  time_ok 'sleepers=16|overlap=true|lateBeforeWake=true|wakes=16|timeoutHit=none|timeoutMiss=some:7|firstWins=some:1|lateTimerIgnored=some:7|sleepUs=1' ||
    setup_error "SC8: the timer-observation detector rejected a well-formed record" \
      "the detectors' own control, not the SC8 Then"
  for near in \
    'sleepers=16|overlap=false|lateBeforeWake=true|wakes=16|timeoutHit=none|timeoutMiss=some:7|firstWins=some:1|lateTimerIgnored=some:7|sleepUs=1' \
    'sleepers=16|overlap=true|lateBeforeWake=false|wakes=16|timeoutHit=none|timeoutMiss=some:7|firstWins=some:1|lateTimerIgnored=some:7|sleepUs=1' \
    'sleepers=16|overlap=true|lateBeforeWake=true|wakes=15|timeoutHit=none|timeoutMiss=some:7|firstWins=some:1|lateTimerIgnored=some:7|sleepUs=1' \
    'sleepers=15|overlap=true|lateBeforeWake=true|wakes=15|timeoutHit=none|timeoutMiss=some:7|firstWins=some:1|lateTimerIgnored=some:7|sleepUs=1' \
    'sleepers=16|overlap=true|lateBeforeWake=true|wakes=16|timeoutHit=some|timeoutMiss=some:7|firstWins=some:1|lateTimerIgnored=some:7|sleepUs=1' \
    'sleepers=16|overlap=true|lateBeforeWake=true|wakes=16|timeoutHit=none|timeoutMiss=none|firstWins=some:1|lateTimerIgnored=some:7|sleepUs=1' \
    'sleepers=16|overlap=true|lateBeforeWake=true|wakes=16|timeoutHit=none|timeoutMiss=some:7|firstWins=some:2|lateTimerIgnored=some:7|sleepUs=1' \
    'sleepers=16|overlap=true|lateBeforeWake=true|wakes=16|timeoutHit=none|timeoutMiss=some:7|firstWins=some:1|lateTimerIgnored=none|sleepUs=1'; do
    if time_ok "$near"; then
      setup_error "SC8: the timer-observation detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC8 Then"
    fi
  done
  printf 'SC8 control: rejected sleeps that occupied the carrier, a late task that did not run, a missed wake, a count-preserving fifteen sleepers whose wakes matched, either timeout outcome swapped, a second writer overwriting the first and a late timer overwriting the winner\n'

  ctl="$(grep '^timectl|' <<<"$out" | head -1)"
  [ -n "$ctl" ] ||
    setup_error "SC8: the detector controls are missing" "no timectl record in the invocation"
  record_is "${ctl#timectl|}" blockingOrderOverlaps missingWakeWakes ||
    setup_error "SC8: the detector-control record is not the expected shape" "control: [$ctl]"
  bound_field ctl_blocking blockingOrderOverlaps "$ctl" "SC8 control"
  bound_field ctl_missing missingWakeWakes "$ctl" "SC8 control"
  bound_field sleepers sleepers "$line" "SC8 Then"
  [ "$ctl_blocking" = "false" ] ||
    setup_error "SC8: the overlap detector did not reject a blocking-shaped order" \
      "blockingOrderOverlaps=$ctl_blocking"
  [ "$ctl_missing" = "$((sleepers - 1))" ] ||
    setup_error "SC8: the wake counter did not read one fewer when a wake was removed" \
      "missingWakeWakes=$ctl_missing against sleepers=$sleepers"

  time_ok "${line#time|}" ||
    fail "SC8 Then: sleeps were not observed to park on the timer with all sixteen sleepers waking" \
      "record=[$line]"

  bound_field overlap overlap "$line" "SC8 Then"
  bound_field late_before_wakes lateBeforeWake "$line" "SC8 Then"
  bound_field wakes wakes "$line" "SC8 Then"
  bound_field timeout_hit timeoutHit "$line" "SC8 Then"
  bound_field timeout_miss timeoutMiss "$line" "SC8 Then"

  local first_wins late_timer_ignored
  bound_field first_wins firstWins "$line" "SC8 Then"
  bound_field late_timer_ignored lateTimerIgnored "$line" "SC8 Then"

  printf 'SC8 ok: sleepers=%s overlap=%s lateBeforeWake=%s wakes=%s timeoutHit=%s timeoutMiss=%s firstWins=%s lateTimerIgnored=%s\n' \
    "$sleepers" "$overlap" "$late_before_wakes" "$wakes" "$timeout_hit" "$timeout_miss" "$first_wins" "$late_timer_ignored"
}

# connect_ok <record> — the error channel's observations as a detector, so its own control can reuse it: a refused
# connect arrives as the refusal, an accepted one arrives as `ok`, and the listener is still bound when the run
# reports itself — that last one being the lifetime rule this mode exists to demonstrate.
connect_ok() {
  local rec="$1" refused accepted listener
  refused="$(field refused "$rec")" || return 1
  accepted="$(field accepted "$rec")" || return 1
  listener="$(field listener "$rec")" || return 1
  case "$refused" in error:*111*) : ;; *) return 1 ;; esac
  [ "$accepted" = "ok" ] || return 1
  [ -n "$listener" ] || return 1
}

# --- SC9 — a failed socket operation arrives as a value, and a successful one as `ok` ————————————————————————
check_sc9() {
  local out status line refused accepted listener
  local near
  local -a records=()

  out="$(bounded lake exe controls --runtime-connect)"
  status=$?
  check_status SC9 "$status" "lake exe controls --runtime-connect"
  require_header "$out"

  mapfile -t records < <(grep '^connect|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC9 Then: the error channel not observed exactly once" \
      "expected exactly one connect| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#connect|}" refused accepted listener ||
    fail "SC9 Then: the error channel not observed exactly once" \
      "the record is not exactly refused/accepted/listener with nonempty values: [$line]"

  connect_ok 'refused=error:no such thing (error code: 111, connection refused)|accepted=ok|listener=127.0.0.1:1' ||
    setup_error "SC9: the error-channel detector rejected a well-formed record" \
      "the detectors' own control, not the SC9 Then"
  for near in \
    'refused=error:no such thing (error code: 111, connection refused)|accepted=error:connection reset by peer|listener=127.0.0.1:1' \
    'refused=ok|accepted=ok|listener=127.0.0.1:1' \
    'refused=error:no such thing (error code: 111, connection refused)|accepted=ok|listener='; do
    if connect_ok "$near"; then
      setup_error "SC9: the error-channel detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC9 Then"
    fi
  done
  printf 'SC9 control: rejected an accepted connect that also failed, a refusal reported as success and a listener that did not survive\n'

  connect_ok "${line#connect|}" ||
    fail "SC9 Then: a failed socket operation was not observed to arrive as a value" \
      "record=[$line]"

  bound_field refused refused "$line" "SC9 Then"
  bound_field accepted accepted "$line" "SC9 Then"
  bound_field listener listener "$line" "SC9 Then"
  printf 'SC9 ok: refused=%s accepted=%s listener=%s\n' "$refused" "$accepted" "$listener"
}

# cancel_ok <record> — SC11's observations as a detector, so its own control can reuse it: a disconnect was
# observed; a second connection was served after the cancellation; the work had started and was parked, so the run
# is not vacuous; no body step of it ran after the cancellation, while its counted cleanup (an empty batch here) is
# separate and its cell settles only after that cleanup; its registration is no longer counted as in flight; the
# cancelled handle's awaiter woke with the cancellation; and a second cancellation was ignored rather than being a
# defect. Every operand is read from its own named field, so a value is never bound from a neighbour.
cancel_ok() {
  local rec="$1" d s at fin pat paf can dbl ru
  d="$(field disconnect "$rec")" || return 1
  s="$(field second "$rec")" || return 1
  at="$(field counterAtCancel "$rec")" || return 1
  fin="$(field counterFinal "$rec")" || return 1
  pat="$(field pendingAtCancel "$rec")" || return 1
  paf="$(field pendingAfterCancel "$rec")" || return 1
  can="$(field cancelled "$rec")" || return 1
  dbl="$(field doubleCancel "$rec")" || return 1
  ru="$(field runUs "$rec")" || return 1
  [ "$d" = "yes" ] || return 1
  [ "$s" = "yes" ] || return 1
  [ "$at" -ge 1 ] || return 1
  [ "$at" = "$fin" ] || return 1
  [ "$pat" = "1" ] || return 1
  [ "$paf" = "0" ] || return 1
  [ "$can" = "canceled" ] || return 1
  [ "$dbl" = "ok" ] || return 1
}

# --- SC11 — a disconnect cancels the work, and no step of the cancelled body runs afterwards ——————————————————————
check_sc11() {
  local out status line
  local near
  local -a records=()

  out="$(bounded lake exe controls --runtime-cancel)"
  status=$?
  check_status SC11 "$status" "lake exe controls --runtime-cancel"
  require_header "$out"

  mapfile -t records < <(grep '^cancel|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC11 Then: the cancellation not observed exactly once" \
      "expected exactly one cancel| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#cancel|}" disconnect second counterAtCancel counterFinal pendingAtCancel pendingAfterCancel \
    cancelled doubleCancel runUs ||
    fail "SC11 Then: the cancellation not observed exactly once" \
      "the record is not exactly disconnect/second/counterAtCancel/counterFinal/pendingAtCancel/pendingAfterCancel/cancelled/doubleCancel/runUs with nonempty values: [$line]"

  cancel_ok 'disconnect=yes|second=yes|counterAtCancel=1|counterFinal=1|pendingAtCancel=1|pendingAfterCancel=0|cancelled=canceled|doubleCancel=ok|runUs=1' ||
    setup_error "SC11: the cancellation detector rejected a well-formed record" \
      "the detectors' own control, not the SC11 Then"
  # Nine near misses, each built from the record syntax and the expectation rather than from the mode's output.
  # Among them the red's shape — `counterFinal` alone changed, to what production prints when the resumed step runs
  # — and, later in the list, the retired-registration count alone changed.
  for near in \
    'disconnect=no|second=yes|counterAtCancel=1|counterFinal=1|pendingAtCancel=1|pendingAfterCancel=0|cancelled=canceled|doubleCancel=ok|runUs=1' \
    'disconnect=yes|second=no|counterAtCancel=1|counterFinal=1|pendingAtCancel=1|pendingAfterCancel=0|cancelled=canceled|doubleCancel=ok|runUs=1' \
    'disconnect=yes|second=yes|counterAtCancel=0|counterFinal=0|pendingAtCancel=1|pendingAfterCancel=0|cancelled=canceled|doubleCancel=ok|runUs=1' \
    'disconnect=yes|second=yes|counterAtCancel=1|counterFinal=1|pendingAtCancel=0|pendingAfterCancel=0|cancelled=canceled|doubleCancel=ok|runUs=1' \
    'disconnect=yes|second=yes|counterAtCancel=1|counterFinal=2|pendingAtCancel=1|pendingAfterCancel=0|cancelled=canceled|doubleCancel=ok|runUs=1' \
    'disconnect=yes|second=yes|counterAtCancel=1|counterFinal=1|pendingAtCancel=1|pendingAfterCancel=1|cancelled=canceled|doubleCancel=ok|runUs=1' \
    'disconnect=yes|second=yes|counterAtCancel=1|counterFinal=1|pendingAtCancel=1|pendingAfterCancel=0|cancelled=ok|doubleCancel=ok|runUs=1' \
    'disconnect=yes|second=yes|counterAtCancel=1|counterFinal=1|pendingAtCancel=1|pendingAfterCancel=0|cancelled=|doubleCancel=ok|runUs=1' \
    'disconnect=yes|second=yes|counterAtCancel=1|counterFinal=1|pendingAtCancel=1|pendingAfterCancel=0|cancelled=canceled|doubleCancel=raised|runUs=1'; do
    if cancel_ok "$near"; then
      setup_error "SC11: the cancellation detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC11 Then"
    fi
  done
  printf 'SC11 control: rejected no disconnect, no second connection, work that never started, a registration not outstanding before the cancellation, a step that ran after it, a registration still counted as in flight, a cancellation that was not delivered, an empty cancellation outcome and a second cancellation that raised\n'

  cancel_ok "${line#cancel|}" ||
    fail "SC11 Then: a disconnect did not cancel the work" \
      "record=[$line]"

  bound_field d disconnect "$line" "SC11 Then"
  bound_field s second "$line" "SC11 Then"
  bound_field at counterAtCancel "$line" "SC11 Then"
  bound_field fin counterFinal "$line" "SC11 Then"
  bound_field pat pendingAtCancel "$line" "SC11 Then"
  bound_field paf pendingAfterCancel "$line" "SC11 Then"
  bound_field can cancelled "$line" "SC11 Then"
  bound_field dbl doubleCancel "$line" "SC11 Then"
  printf 'SC11 ok: counterAtCancel=%s counterFinal=%s pendingAtCancel=%s pendingAfterCancel=%s cancelled=%s doubleCancel=%s second=%s\n' \
    "$at" "$fin" "$pat" "$paf" "$can" "$dbl" "$s"
}

# drain_ok <record> — the drain's observations as a detector, so its own control can reuse it: one connection was
# served, it *completed* after the stop arrived (its echo came back), the executor holds nothing once the run
# returns, and no leaf registration is left outstanding. That last one is the part a model of pool items cannot
# see, and it is where the first version of this check would have failed.
drain_ok() {
  local rec="$1" served echoed pool pending
  served="$(field served "$rec")" || return 1
  echoed="$(field echoed "$rec")" || return 1
  pool="$(field inFlightAfter "$rec")" || return 1
  pending="$(field pendingHooks "$rec")" || return 1
  [ "$served" = "1" ] || return 1
  [ "$echoed" = "yes" ] || return 1
  [ "$pool" = "0" ] || return 1
  [ "$pending" = "0" ] || return 1
}

# --- SC10 — a stop drains: the connection in flight completes, and nothing is left outstanding ————————————————
check_sc10() {
  local out status line served echoed pool pending listener
  local near
  local -a records=()

  out="$(bounded lake exe controls --runtime-drain)"
  status=$?
  check_status SC10 "$status" "lake exe controls --runtime-drain"
  require_header "$out"

  mapfile -t records < <(grep '^drain|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC10 Then: the drain not observed exactly once" \
      "expected exactly one drain| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#drain|}" served echoed inFlightAfter pendingHooks listener drainUs ||
    fail "SC10 Then: the drain not observed exactly once" \
      "the record is not exactly served/echoed/inFlightAfter/pendingHooks/listener/drainUs with nonempty values: [$line]"

  drain_ok 'served=1|echoed=yes|inFlightAfter=0|pendingHooks=0|listener=127.0.0.1:1|drainUs=1' ||
    setup_error "SC10: the drain detector rejected a well-formed record" \
      "the detectors' own control, not the SC10 Then"
  for near in \
    'served=1|echoed=no|inFlightAfter=0|pendingHooks=0|listener=127.0.0.1:1|drainUs=1' \
    'served=1|echoed=yes|inFlightAfter=1|pendingHooks=0|listener=127.0.0.1:1|drainUs=1' \
    'served=1|echoed=yes|inFlightAfter=0|pendingHooks=1|listener=127.0.0.1:1|drainUs=1' \
    'served=0|echoed=yes|inFlightAfter=0|pendingHooks=0|listener=127.0.0.1:1|drainUs=1'; do
    if drain_ok "$near"; then
      setup_error "SC10: the drain detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC10 Then"
    fi
  done
  printf 'SC10 control: rejected a connection dropped by the stop, a pool that still holds work, a registration left outstanding and a run that served nothing\n'

  drain_ok "${line#drain|}" ||
    fail "SC10 Then: a stop was not observed to drain" \
      "record=[$line]"

  bound_field served served "$line" "SC10 Then"
  bound_field echoed echoed "$line" "SC10 Then"
  bound_field pool inFlightAfter "$line" "SC10 Then"
  bound_field pending pendingHooks "$line" "SC10 Then"
  printf 'SC10 ok: served=%s echoed=%s inFlightAfter=%s pendingHooks=%s\n' "$served" "$echoed" "$pool" "$pending"
}

# bracket_elems <bracketed comma list> — the inner elements, one per line. Exits nonzero when the field
# is not `[...]`, is empty, or carries an empty element, so a dropped, doubled or malformed entry is
# rejected before any entry is compared. This is the syntax id_sequence_is accepts, factored out here
# because SC12 reads the shape of a thread-identity list and then counts it rather than comparing ids.
bracket_elems() {
  local list="$1" inner e
  case "$list" in
  '['*']')
    inner="${list#"["}"
    inner="${inner%"]"}"
    ;;
  *) return 1 ;;
  esac
  case "$inner" in '' | ',' | ','* | *',' | *',,'*) return 1 ;; esac
  local IFS=','
  for e in $inner; do printf '%s\n' "$e"; done
}

# block_ok <record> — the blocking pool's observations as a detector, so its own control can reuse it:
# every job ran on a thread other than the carrier (2), the four jobs shared at most `poolWorkers`
# threads, so it is a pool and not a thread per job (3), the carrier ran a heartbeat step while the first
# job was outstanding (4), every completion resumed on the carrier (5), the stock-priority task finished
# before the jobs did (6), the accounting reader saw every job while they were outstanding (7) and none
# after the run returned (8), and every worker exited (9). Every operand is read through `field` from this
# record, so a value is never bound from a neighbouring field, and `jobTids`/`resumeTids` are parsed as
# bracketed identity lists, so a dropped, empty, doubled or extra entry is rejected before any comparison.
block_ok() {
  local rec="$1"
  local jobs carrier tids workers during rtids stock peak after exited
  jobs="$(field jobs "$rec")" || return 1
  carrier="$(field carrier "$rec")" || return 1
  tids="$(field jobTids "$rec")" || return 1
  workers="$(field poolWorkers "$rec")" || return 1
  during="$(field carrierDuringFirstJob "$rec")" || return 1
  rtids="$(field resumeTids "$rec")" || return 1
  stock="$(field stockBeforeJobs "$rec")" || return 1
  peak="$(field pendingPeak "$rec")" || return 1
  after="$(field pendingAfter "$rec")" || return 1
  exited="$(field workersExited "$rec")" || return 1
  local v
  for v in "$jobs" "$workers" "$peak" "$after" "$exited"; do
    case "$v" in '' | *[!0-9]*) return 1 ;; esac
  done
  # 1: the shape can show reuse at all — a bounded pool smaller than the job count.
  [ "$jobs" -ge 2 ] || return 1
  [ "$workers" -ge 1 ] || return 1
  [ "$workers" -lt "$jobs" ] || return 1

  local jt_str rt_str distinct t
  local -a jt rt
  jt_str="$(bracket_elems "$tids")" || return 1
  mapfile -t jt <<<"$jt_str"
  [ "${#jt[@]}" -eq "$jobs" ] || return 1
  # 2: every blocking job ran off the carrier.
  for t in "${jt[@]}"; do [ "$t" != "$carrier" ] || return 1; done
  # 3: a bounded pool — at most `workers` distinct job threads, whichever worker served which job.
  distinct="$(printf '%s\n' "${jt[@]}" | sort -u | wc -l | tr -d ' ')"
  [ "$distinct" -le "$workers" ] || return 1
  # 4: the carrier was not stalled — it ran a step while the first job was outstanding.
  [ "$during" = "yes" ] || return 1

  rt_str="$(bracket_elems "$rtids")" || return 1
  mapfile -t rt <<<"$rt_str"
  [ "${#rt[@]}" -eq "$jobs" ] || return 1
  # 5: every completion resumed on the carrier.
  for t in "${rt[@]}"; do [ "$t" = "$carrier" ] || return 1; done

  # 6, 7, 8, 9.
  [ "$stock" = "yes" ] || return 1
  [ "$peak" = "$jobs" ] || return 1
  [ "$after" = "0" ] || return 1
  [ "$exited" = "$workers" ] || return 1
}

# --- SC12 — blocking jobs run off the carrier, on a bounded pool, without stalling the executor ————————————————
check_sc12() {
  local out status line round ctl
  local ctl_two ctl_repeat ctl_blocking ctl_interleaved ctl_guard_yes ctl_guard_no
  local near
  local -a records=()

  # The detector's own control, from the record syntax and the expectation alone: it must accept a
  # well-formed record and reject each of the nine near misses a runtime that ran the jobs on the carrier,
  # used a thread per job, stalled the carrier, resumed off it, took the stock pool with the jobs, left the
  # accounting reader blind, left a job outstanding, failed to drain a worker, or had nothing to observe
  # would produce. The near misses are written here rather than taken from the mode, because the detector's
  # contract is shaped by the record syntax and the eleven assertions, not by any value the mode produced.
  block_ok 'jobs=4|carrier=100|jobTids=[200,200,201,201]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[100,100,100,100]|stockBeforeJobs=yes|pendingPeak=4|pendingAfter=0|workersExited=2|runUs=1' ||
    setup_error "SC12: the blocking-pool detector rejected a well-formed record" \
      "the detectors' own control, not the SC12 Then"
  for near in \
    'jobs=4|carrier=100|jobTids=[100,100,100,100]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[100,100,100,100]|stockBeforeJobs=yes|pendingPeak=4|pendingAfter=0|workersExited=2|runUs=1' \
    'jobs=4|carrier=100|jobTids=[200,201,202,203]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[100,100,100,100]|stockBeforeJobs=yes|pendingPeak=4|pendingAfter=0|workersExited=2|runUs=1' \
    'jobs=4|carrier=100|jobTids=[200,200,201,201]|poolWorkers=2|carrierDuringFirstJob=no|resumeTids=[100,100,100,100]|stockBeforeJobs=yes|pendingPeak=4|pendingAfter=0|workersExited=2|runUs=1' \
    'jobs=4|carrier=100|jobTids=[200,200,201,201]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[200,100,100,100]|stockBeforeJobs=yes|pendingPeak=4|pendingAfter=0|workersExited=2|runUs=1' \
    'jobs=4|carrier=100|jobTids=[200,200,201,201]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[100,100,100,100]|stockBeforeJobs=no|pendingPeak=4|pendingAfter=0|workersExited=2|runUs=1' \
    'jobs=4|carrier=100|jobTids=[200,200,201,201]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[100,100,100,100]|stockBeforeJobs=yes|pendingPeak=0|pendingAfter=0|workersExited=2|runUs=1' \
    'jobs=4|carrier=100|jobTids=[200,200,201,201]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[100,100,100,100]|stockBeforeJobs=yes|pendingPeak=4|pendingAfter=1|workersExited=2|runUs=1' \
    'jobs=4|carrier=100|jobTids=[200,200,201,201]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[100,100,100,100]|stockBeforeJobs=yes|pendingPeak=4|pendingAfter=0|workersExited=1|runUs=1' \
    'jobs=1|carrier=100|jobTids=[200]|poolWorkers=2|carrierDuringFirstJob=yes|resumeTids=[100]|stockBeforeJobs=yes|pendingPeak=1|pendingAfter=0|workersExited=2|runUs=1'; do
    if block_ok "$near"; then
      setup_error "SC12: the blocking-pool detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC12 Then"
    fi
  done
  printf 'SC12 control: rejected jobs that ran on the carrier, a thread per job, a stalled carrier, a completion off the carrier, a job that kept the stock pool, a blind accounting reader, a job left outstanding, a worker that did not exit and a run with nothing to observe\n'

  # Three invocations, each of which must satisfy the Then: the accounting reader turns zero only once a job's
  # witness is marked finished, and the record's own note does not rest that ordering on a single sample.
  for round in 1 2 3; do
    out="$(bounded lake exe controls --runtime-blocking)"
    status=$?
    check_status SC12 "$status" "lake exe controls --runtime-blocking"
    require_header "$out"

    mapfile -t records < <(grep '^block|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC12 Then: the blocking pool's behaviour not observed exactly once" \
        "expected exactly one block| record, saw ${#records[@]} in invocation $round"
    line="${records[0]}"

    record_is "${line#block|}" jobs carrier jobTids poolWorkers carrierDuringFirstJob resumeTids stockBeforeJobs pendingPeak pendingAfter workersExited runUs ||
      fail "SC12 Then: the blocking pool's behaviour not observed exactly once" \
        "the record is not exactly jobs/carrier/jobTids/poolWorkers/carrierDuringFirstJob/resumeTids/stockBeforeJobs/pendingPeak/pendingAfter/workersExited/runUs with nonempty values: [$line]"

    # The mode's own detached readings, read as SC7's and SC8's controls are: a fixture defect if they do
    # not hold, strictly separately from the Then.
    ctl="$(grep '^blockctl|' <<<"$out" | head -1)"
    [ -n "$ctl" ] ||
      setup_error "SC12: the detector controls are missing" "no blockctl record in the invocation"
    record_is "${ctl#blockctl|}" distinctTwo distinctRepeat orderBlocking orderInterleaved stockGuardYes stockGuardNo ||
      setup_error "SC12: the detector-control record is not the expected shape" "control: [$ctl]"
    bound_field ctl_two distinctTwo "$ctl" "SC12 control"
    bound_field ctl_repeat distinctRepeat "$ctl" "SC12 control"
    bound_field ctl_blocking orderBlocking "$ctl" "SC12 control"
    bound_field ctl_interleaved orderInterleaved "$ctl" "SC12 control"
    bound_field ctl_guard_yes stockGuardYes "$ctl" "SC12 control"
    bound_field ctl_guard_no stockGuardNo "$ctl" "SC12 control"
    [ "$ctl_two" = "2" ] ||
      setup_error "SC12: the distinct-thread detector did not count two on two distinct tids" \
        "distinctTwo=$ctl_two"
    [ "$ctl_repeat" = "1" ] ||
      setup_error "SC12: the distinct-thread detector did not collapse a repeat" \
        "distinctRepeat=$ctl_repeat"
    [ "$ctl_blocking" = "false" ] ||
      setup_error "SC12: the order detector did not reject a blocking-shaped order" \
        "orderBlocking=$ctl_blocking"
    [ "$ctl_interleaved" = "true" ] ||
      setup_error "SC12: the order detector did not accept an interleaved order" \
        "orderInterleaved=$ctl_interleaved"
    [ "$ctl_guard_yes" = "accepted" ] ||
      setup_error "SC12: the stock-guard detector did not accept the stock pool untouched" \
        "stockGuardYes=$ctl_guard_yes"
    [ "$ctl_guard_no" = "rejected" ] ||
      setup_error "SC12: the stock-guard detector did not reject a stock pool taken" \
        "stockGuardNo=$ctl_guard_no"

    block_ok "${line#block|}" ||
      fail "SC12 Then: a blocking job did not run off the carrier, on a bounded pool, without stalling the executor" \
        "invocation=$round" \
        "record=[$line]"

    bound_field jobs jobs "$line" "SC12 Then"
    bound_field carrier carrier "$line" "SC12 Then"
    bound_field tids jobTids "$line" "SC12 Then"
    bound_field workers poolWorkers "$line" "SC12 Then"
    bound_field during carrierDuringFirstJob "$line" "SC12 Then"
    bound_field peak pendingPeak "$line" "SC12 Then"
    bound_field after pendingAfter "$line" "SC12 Then"
    bound_field exited workersExited "$line" "SC12 Then"
    printf 'SC12 ok (invocation %s): jobs=%s carrier=%s jobTids=%s poolWorkers=%s carrierDuringFirstJob=%s pendingPeak=%s pendingAfter=%s workersExited=%s\n' \
      "$round" "$jobs" "$carrier" "$tids" "$workers" "$during" "$peak" "$after" "$exited"
  done
}

# order_ok <comma-separated event stream> — the six events `a-enter`, `a-exit`, `b-enter`, `b-exit`,
# `u`, `u`, once each; the two sections do not interleave; and a `u` falls strictly inside the first
# section. The relations are read from the events' positions, never from the stream compared to a
# fixed string, and either holder may be the first.
order_ok() {
  local ord="$1" e i
  local -a ev
  IFS=',' read -r -a ev <<<"$ord"
  [ "${#ev[@]}" -eq 6 ] || return 1
  local u=0 ae=0 ax=0 be=0 bx=0
  for e in "${ev[@]}"; do
    case "$e" in
    u) u=$((u + 1)) ;;
    a-enter) ae=$((ae + 1)) ;;
    a-exit) ax=$((ax + 1)) ;;
    b-enter) be=$((be + 1)) ;;
    b-exit) bx=$((bx + 1)) ;;
    *) return 1 ;;
    esac
  done
  [ "$u" -eq 2 ] && [ "$ae" -eq 1 ] && [ "$ax" -eq 1 ] && [ "$be" -eq 1 ] && [ "$bx" -eq 1 ] || return 1
  local ai=-1 axi=-1 bi=-1 bxi=-1 firstEnter firstExit inside=0
  for i in "${!ev[@]}"; do
    case "${ev[$i]}" in
    a-enter) ai=$i ;;
    a-exit) axi=$i ;;
    b-enter) bi=$i ;;
    b-exit) bxi=$i ;;
    esac
  done
  [ "$ai" -lt "$axi" ] && [ "$bi" -lt "$bxi" ] || return 1
  [ "$axi" -lt "$bi" ] || [ "$bxi" -lt "$ai" ] || return 1
  if [ "$ai" -lt "$bi" ]; then firstEnter=$ai; firstExit=$axi; else firstEnter=$bi; firstExit=$bxi; fi
  for i in "${!ev[@]}"; do
    if [ "${ev[$i]}" = "u" ] && [ "$i" -gt "$firstEnter" ] && [ "$i" -lt "$firstExit" ]; then inside=1; fi
  done
  [ "$inside" -eq 1 ]
}

# sync_ok <record> — the synchronisation observations as a detector, so its own control can reuse it.
# Every operand is read through `field` from this record: the two holders returned distinct values, the
# two sections do not overlap and an unrelated step falls inside the first section, the bound holds
# exactly with its affirmative control and every parked send is delivered, the semaphore's count is
# exact, and each cancellation probe reads the expected field. A cancelled lock waiter that was granted
# the lock (`cancelLockAcquired=no`), or a cancelled receiver that consumed a message
# (`cancelRecvValue=lost`), is rejected.
sync_ok() {
  local rec="$1"
  record_is "$rec" cap order aResult bResult sent tryAccepted tryRejected parkedDelivered \
    controlAccepted controlRejected semAccepted semRejected semAfterRelease cancelLockAcquired \
    cancelRecvValue cancelSendGhost cancelSendAccepted runUs || return 1
  local cap ord ares bres sent ta tr pd ca cr sa sre sar cla crv csg csa v
  cap="$(field cap "$rec")" || return 1
  ord="$(field order "$rec")" || return 1
  ares="$(field aResult "$rec")" || return 1
  bres="$(field bResult "$rec")" || return 1
  sent="$(field sent "$rec")" || return 1
  ta="$(field tryAccepted "$rec")" || return 1
  tr="$(field tryRejected "$rec")" || return 1
  pd="$(field parkedDelivered "$rec")" || return 1
  ca="$(field controlAccepted "$rec")" || return 1
  cr="$(field controlRejected "$rec")" || return 1
  sa="$(field semAccepted "$rec")" || return 1
  for v in "$cap" "$sent" "$ta" "$tr" "$pd" "$ca" "$cr" "$sa"; do
    case "$v" in '' | *[!0-9]*) return 1 ;; esac
  done
  [ "$ares" != "$bres" ] || return 1
  order_ok "$ord" || return 1
  [ "$sent" -eq $((cap + 1)) ] || return 1
  [ "$ta" -eq "$cap" ] || return 1
  [ "$tr" -eq 1 ] || return 1
  [ "$pd" -eq "$sent" ] || return 1
  [ "$ca" -eq "$sent" ] || return 1
  [ "$cr" -eq 0 ] || return 1
  [ "$sa" -eq 2 ] || return 1
  sre="$(field semRejected "$rec")" || return 1
  sar="$(field semAfterRelease "$rec")" || return 1
  cla="$(field cancelLockAcquired "$rec")" || return 1
  crv="$(field cancelRecvValue "$rec")" || return 1
  csg="$(field cancelSendGhost "$rec")" || return 1
  csa="$(field cancelSendAccepted "$rec")" || return 1
  [ "$sre" = "no" ] || return 1
  [ "$sar" = "yes" ] || return 1
  [ "$cla" = "yes" ] || return 1
  [ "$crv" = "present" ] || return 1
  [ "$csg" = "absent" ] || return 1
  [ "$csa" = "yes" ] || return 1
}

# --- SC13 — async synchronisation: a mutex, a semaphore and a bounded channel on one carrier ————————————
check_sc13() {
  local out status line ctl round k n g
  local near
  local -a records=()

  # The detector's own control, from the record syntax and the expectation alone: it must accept a
  # well-formed record and reject each near miss a primitive that let two sections overlap, stalled
  # unrelated work, miscounted a bound or a permit, or let a cancelled waiter take what it was
  # cancelled for would produce. The near misses are written here rather than taken from the mode.
  sync_ok 'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' ||
    setup_error "SC13: the synchronisation detector rejected a well-formed record" \
      "the detectors' own control, not the SC13 Then"
  for near in \
    'cap=2|order=a-enter,b-enter,a-exit,b-exit,u,u|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,a-exit,u,u,b-enter,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=7|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=1|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=1|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=1|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=no|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=no|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=lost|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0' \
    'cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=present|cancelSendAccepted=yes|runUs=0' \
    ''; do
    if sync_ok "$near"; then
      setup_error "SC13: the synchronisation detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC13 Then"
    fi
  done
  printf 'SC13 control: rejected overlapping sections, unrelated work outside them, empty or equal holder values, a miscounted bound, a control that accepted nothing, a miscounted permit, a release that admitted no one, a granted cancelled waiter, a message consumed by a cancelled receiver, a slot consumed by a cancelled sender, and a record with nothing to observe\n'

  # Three invocations, each of which must satisfy the Then.
  for round in 1 2 3; do
    out="$(bounded lake exe controls --runtime-sync)"
    status=$?
    check_status SC13 "$status" "lake exe controls --runtime-sync"
    require_header "$out"

    mapfile -t records < <(grep '^sync|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC13 Then: the synchronisation behaviour not observed exactly once" \
        "expected exactly one sync| record, saw ${#records[@]} in invocation $round"
    line="${records[0]}"

    record_is "${line#sync|}" cap order aResult bResult sent tryAccepted tryRejected parkedDelivered \
      controlAccepted controlRejected semAccepted semRejected semAfterRelease cancelLockAcquired \
      cancelRecvValue cancelSendGhost cancelSendAccepted runUs ||
      fail "SC13 Then: the synchronisation behaviour not observed exactly once" \
        "the record is not exactly cap/order/aResult/bResult/sent/tryAccepted/tryRejected/parkedDelivered/controlAccepted/controlRejected/semAccepted/semRejected/semAfterRelease/cancelLockAcquired/cancelRecvValue/cancelSendGhost/cancelSendAccepted/runUs with nonempty values: [$line]"

    # The mode's own checker readings, read as SC7's and SC8's controls are: a fixture defect if they do
    # not hold, strictly separately from the Then.
    ctl="$(grep '^syncctl|' <<<"$out" | head -1)"
    [ -n "$ctl" ] ||
      setup_error "SC13: the checker controls are missing" "no syncctl record in the invocation"
    record_is "${ctl#syncctl|}" orderOverlapNear orderOverlapGood unrelatedInsideNear unrelatedInsideGood \
      countExactNear countExactGood controlShowsNear controlShowsGood semCountNear semCountGood \
      semAfterNear semAfterGood lockProbeNear lockProbeGood recvProbeNear recvProbeGood \
      sendProbeNear sendProbeGood ||
      setup_error "SC13: the checker-control record is not the expected shape" "control: [$ctl]"
    for k in orderOverlap unrelatedInside countExact controlShows semCount semAfter lockProbe recvProbe sendProbe; do
      bound_field n "$k""Near" "$ctl" "SC13 control"
      bound_field g "$k""Good" "$ctl" "SC13 control"
      [ "$n" = "rejected" ] ||
        setup_error "SC13: the $k checker did not reject its near miss" "$k""Near=$n"
      [ "$g" = "accepted" ] ||
        setup_error "SC13: the $k checker did not accept a well-formed record" "$k""Good=$g"
    done
    printf '%s\n' "$ctl"

    sync_ok "${line#sync|}" ||
      fail "SC13 Then: a cancelled waiter took what it was cancelled for, or a primitive's count is not exact" \
        "invocation=$round" \
        "record=[$line]"

    bound_field cap cap "$line" "SC13 Then"
    bound_field ord order "$line" "SC13 Then"
    bound_field ares aResult "$line" "SC13 Then"
    bound_field bres bResult "$line" "SC13 Then"
    bound_field ta tryAccepted "$line" "SC13 Then"
    bound_field tr tryRejected "$line" "SC13 Then"
    bound_field pd parkedDelivered "$line" "SC13 Then"
    bound_field ca controlAccepted "$line" "SC13 Then"
    bound_field sa semAccepted "$line" "SC13 Then"
    bound_field cla cancelLockAcquired "$line" "SC13 Then"
    bound_field crv cancelRecvValue "$line" "SC13 Then"
    printf 'SC13 ok (invocation %s): order=%s aResult=%s bResult=%s tryAccepted=%s tryRejected=%s parkedDelivered=%s controlAccepted=%s semAccepted=%s cancelLockAcquired=%s cancelRecvValue=%s\n' \
      "$round" "$ord" "$ares" "$bres" "$ta" "$tr" "$pd" "$ca" "$sa" "$cla" "$crv"
  done
}

# multiset_union_is <left> <right> <expected> — true when the two bracketed identity lists together
# hold exactly the expected bracketed list's ids, with the same multiplicities. Order is not
# significant; a dropped, doubled, unknown or extra entry changes the combined multiset. Each list is
# parsed by bracket_elems first, so a malformed field is rejected before any entry is compared.
multiset_union_is() {
  local l r e
  l="$(bracket_elems "$1")" || return 1
  r="$(bracket_elems "$2")" || return 1
  e="$(bracket_elems "$3")" || return 1
  [ "$(printf '%s\n%s\n' "$l" "$r" | sort -n)" = "$(printf '%s\n' "$e" | sort -n)" ]
}

# multiset_disjoint <left> <right> — true when no id appears in both bracketed lists. Both are parsed
# by bracket_elems first, so a malformed field is rejected before any membership is compared.
multiset_disjoint() {
  local l r
  l="$(bracket_elems "$1")" || return 1
  r="$(bracket_elems "$2")" || return 1
  [ -z "$(printf '%s\n%s\n' "$l" "$r" | sort -n | uniq -d)" ]
}

# service_noDrop_ok <record> — SC14-O1 as a detector: `completed ∪ closed` is exactly `accepted`, and
# both paths are populated, so the equality is not carried by one path alone (Service.NoDrop).
service_noDrop_ok() {
  local rec="$1" acc comp clo ce cle
  acc="$(field accepted "$rec")" || return 1
  comp="$(field completed "$rec")" || return 1
  clo="$(field closed "$rec")" || return 1
  ce="$(bracket_elems "$comp")" || return 1
  cle="$(bracket_elems "$clo")" || return 1
  [ -n "$ce" ] || return 1
  [ -n "$cle" ] || return 1
  multiset_union_is "$comp" "$clo" "$acc"
}

# service_bounded_ok <record> — SC14-O2 as a detector: the live high-water is within the bound and
# reaches it, and the mode's second reading of the same count reaches it too (Service.Bounded).
service_bounded_ok() {
  local rec="$1" b lhw pap
  b="$(field bound "$rec")" || return 1
  lhw="$(field liveHighWater "$rec")" || return 1
  pap="$(field parkedAtPeak "$rec")" || return 1
  case "$b$lhw$pap" in *[!0-9]*) return 1 ;; esac
  [ "$b" -ge 1 ] || return 1
  [ "$lhw" -le "$b" ] || return 1
  [ "$lhw" -eq "$b" ] || return 1
  [ "$pap" -eq "$b" ] || return 1
  return 0
}

# service_resolved_ok <record> — SC14-O3 as a detector: `responded ∪ errored` is exactly `requests`,
# disjointly, the deadline fired, and both outcome paths are populated (Service.RequestsResolved and
# Service.PendingWithinLive).
service_resolved_ok() {
  local rec="$1" req resp err df re ee
  req="$(field requests "$rec")" || return 1
  resp="$(field responded "$rec")" || return 1
  err="$(field errored "$rec")" || return 1
  df="$(field deadlineFired "$rec")" || return 1
  [ "$df" = "yes" ] || return 1
  re="$(bracket_elems "$resp")" || return 1
  ee="$(bracket_elems "$err")" || return 1
  [ -n "$re" ] || return 1
  [ -n "$ee" ] || return 1
  multiset_disjoint "$resp" "$err" || return 1
  multiset_union_is "$resp" "$err" "$req"
}

# service_ok <record> — the whole record, as the detector the near-miss controls exercise: shaped as
# the named fields, and each of the three obligations read from its own named fields.
service_ok() {
  local rec="$1"
  record_is "$rec" bound offered accepted completed closed liveHighWater parkedAtPeak requests \
    responded errored deadlineFired carrier runUs || return 1
  service_noDrop_ok "$rec" || return 1
  service_bounded_ok "$rec" || return 1
  service_resolved_ok "$rec" || return 1
  return 0
}

# --- SC14 — the service's own obligations on one accept loop: no drop, a bound, resolution ————————————
check_sc14() {
  local out status line ctl round k v
  local bound acc comp clo lhw pap req resp err df
  local near
  local -a records=()

  # The detector's own control, from the record syntax and the expectation alone: it must accept a
  # well-formed record and reject each of the eight near misses a service that dropped a connection,
  # terminated one twice, invented one, held no bound, never saw the populated state, left a request
  # unresolved, resolved a request twice, or never exercised the deadline path would produce. The near
  # misses are written here rather than taken from the mode, because the detector's contract is shaped
  # by the record syntax; each is the shape that reaches the check it is named for, so a rejection is
  # attributable to that check rather than to an earlier field-shape or emptiness test.
  service_ok 'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[1,3]|liveHighWater=2|parkedAtPeak=2|requests=[0,1,2,3,4]|responded=[0,2,4]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1' ||
    setup_error "SC14: the service detector rejected a well-formed record" \
      "the detectors' own control, not the SC14 Then"
  # Row 1 dropped a connection and row 2 terminated one twice: both reach service_noDrop_ok's
  # union-equals-accepted comparison; row 3 invents a connection and reaches it too, from the other
  # side (an id accepted does not hold).
  # Rows 4 and 5 reach service_bounded_ok's liveHighWater <= bound comparison.
  # Row 6 leaves a request unresolved and reaches service_resolved_ok's union-equals-requests
  # comparison; row 7 resolves one twice, once each way, and reaches its disjointness check; row 8
  # keeps errored nonempty so it reaches service_resolved_ok's deadlineFired = yes requirement.
  for near in \
    'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2]|closed=[1,3]|liveHighWater=2|parkedAtPeak=2|requests=[0,1,2,3,4]|responded=[0,2,4]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1' \
    'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[0,1,3]|liveHighWater=2|parkedAtPeak=2|requests=[0,1,2,3,4]|responded=[0,2,4]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1' \
    'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[1,3,5]|liveHighWater=2|parkedAtPeak=2|requests=[0,1,2,3,4]|responded=[0,2,4]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1' \
    'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[1,3]|liveHighWater=3|parkedAtPeak=3|requests=[0,1,2,3,4]|responded=[0,2,4]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1' \
    'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[1,3]|liveHighWater=0|parkedAtPeak=0|requests=[0,1,2,3,4]|responded=[0,2,4]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1' \
    'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[1,3]|liveHighWater=2|parkedAtPeak=2|requests=[0,1,2,3,4,5]|responded=[0,2,4]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1' \
    'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[1,3]|liveHighWater=2|parkedAtPeak=2|requests=[0,1,2,3,4]|responded=[0,2,4,1]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1' \
    'bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[1,3]|liveHighWater=2|parkedAtPeak=2|requests=[0,1,2,3,4]|responded=[0,2,4]|errored=[1,3]|deadlineFired=no|carrier=100|runUs=1'; do
    if service_ok "$near"; then
      setup_error "SC14: the service detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC14 Then"
    fi
  done
  printf 'SC14 control: rejected a connection silently dropped, a connection terminated twice, an invented connection, the bound not held, a reader that never saw the populated state, a request left unresolved, a request resolved twice and a reader that never exercised the deadline path\n'

  # Three invocations, each of which must satisfy the Then.
  for round in 1 2 3; do
    out="$(bounded lake exe controls --runtime-service --bound=2)"
    status=$?
    check_status SC14 "$status" "lake exe controls --runtime-service --bound=2"
    require_header "$out"

    mapfile -t records < <(grep '^service|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC14 Then: the service behaviour not observed exactly once" \
        "expected exactly one service| record, saw ${#records[@]} in invocation $round"
    line="${records[0]}"

    record_is "${line#service|}" bound offered accepted completed closed liveHighWater parkedAtPeak \
      requests responded errored deadlineFired carrier runUs ||
      fail "SC14 Then: the service behaviour not observed exactly once" \
        "the record is not exactly bound/offered/accepted/completed/closed/liveHighWater/parkedAtPeak/requests/responded/errored/deadlineFired/carrier/runUs with nonempty values: [$line]"

    # The mode's own checker readings, read as SC12's and SC13's controls are: a fixture defect if
    # they do not hold, strictly separately from the Then.
    ctl="$(grep '^servicectl|' <<<"$out" | head -1)"
    [ -n "$ctl" ] ||
      setup_error "SC14: the detector controls are missing" "no servicectl record in the invocation"
    record_is "${ctl#servicectl|}" recordGood missingId doubled overBound zeroPeak unresolved noDeadline ||
      setup_error "SC14: the detector-control record is not the expected shape" "control: [$ctl]"
    for k in recordGood missingId doubled overBound zeroPeak unresolved noDeadline; do
      bound_field v "$k" "$ctl" "SC14 control"
      if [ "$k" = "recordGood" ]; then
        [ "$v" = "accepted" ] ||
          setup_error "SC14: the checker did not accept a well-formed record" "$k=$v"
      else
        [ "$v" = "rejected" ] ||
          setup_error "SC14: the checker did not reject its near miss" "$k=$v"
      fi
    done

    bound_field bound bound "$line" "SC14 Then"
    bound_field acc accepted "$line" "SC14 Then"
    bound_field comp completed "$line" "SC14 Then"
    bound_field clo closed "$line" "SC14 Then"
    bound_field lhw liveHighWater "$line" "SC14 Then"
    bound_field pap parkedAtPeak "$line" "SC14 Then"
    bound_field req requests "$line" "SC14 Then"
    bound_field resp responded "$line" "SC14 Then"
    bound_field err errored "$line" "SC14 Then"
    bound_field df deadlineFired "$line" "SC14 Then"

    # Each obligation is read from its own named fields; all three are evaluated so the two that hold
    # are observed to hold, and the first that does not is the one reported.
    local o1bad=0 o2bad=0 o3bad=0
    service_noDrop_ok "${line#service|}" || o1bad=1
    service_bounded_ok "${line#service|}" || o2bad=1
    service_resolved_ok "${line#service|}" || o3bad=1
    [ "$o1bad" -eq 0 ] ||
      fail "SC14 Then: an accepted connection was silently dropped or terminated twice" \
        "obligation: every accepted connection is completed or closed, once each (Service.NoDrop)" \
        "observed: accepted=$acc completed=$comp closed=$clo"
    [ "$o2bad" -eq 0 ] ||
      fail "SC14 Then: the live-connection bound is not held" \
        "obligation: every live connection is within its bound (Service.Bounded)" \
        "expected liveHighWater <= bound=$bound and liveHighWater = bound" \
        "observed: liveHighWater=$lhw parkedAtPeak=$pap accepted=$acc"
    [ "$o3bad" -eq 0 ] ||
      fail "SC14 Then: a request was left without a response or an error" \
        "obligation: every request is resolved within its deadline (Service.RequestsResolved)" \
        "observed: requests=$req responded=$resp errored=$err deadlineFired=$df"

    printf 'SC14 ok (invocation %s): bound=%s accepted=%s completed=%s closed=%s liveHighWater=%s parkedAtPeak=%s responded=%s errored=%s deadlineFired=%s\n' \
      "$round" "$bound" "$acc" "$comp" "$clo" "$lhw" "$pap" "$resp" "$err" "$df"
  done
}

# context_ok <record> — SC15-O1 as a detector, so its own control can reuse it: the record is shaped
# as the named fields, the computation the client task spawned read the installed value, a computation
# the client did not spawn read the default, the install took effect (scope != root), and the read
# happened on the carrier, in the child's resumed step. Every operand is read through `field` from this
# record, so a value is never bound from a neighbouring field.
context_ok() {
  local rec="$1" root scope child unrelated afterPark onCarrier childTid carrier
  record_is "$rec" root scope child unrelated childAfterPark carrierCount carrier childTid \
    childOnCarrier trace runUs || return 1
  root="$(field root "$rec")" || return 1
  scope="$(field scope "$rec")" || return 1
  child="$(field child "$rec")" || return 1
  unrelated="$(field unrelated "$rec")" || return 1
  afterPark="$(field childAfterPark "$rec")" || return 1
  onCarrier="$(field childOnCarrier "$rec")" || return 1
  childTid="$(field childTid "$rec")" || return 1
  carrier="$(field carrier "$rec")" || return 1
  case "$root$scope$child$unrelated" in '' | *[!0-9]*) return 1 ;; esac
  [ "$child" -eq "$scope" ] || return 1
  [ "$unrelated" -eq "$root" ] || return 1
  [ "$scope" -ne "$root" ] || return 1
  [ "$afterPark" = "yes" ] || return 1
  [ "$onCarrier" = "yes" ] || return 1
  [ "$childTid" = "$carrier" ] || return 1
}

# registry_o2_ok <record> — SC15-O2 as a detector: the registry held `k` handles and all of them began,
# every held handler is accounted for, the drain returned only after the completing handlers finished,
# the live count fell to zero by then and nothing was left held — with the affirmative control that the
# live high-water reached the held count. Every operand is read through `field` from this record.
registry_o2_ok() {
  local rec="$1" k hb bg hw cn cp cr ld ha
  k="$(field k "$rec")" || return 1
  hb="$(field heldBefore "$rec")" || return 1
  bg="$(field begins "$rec")" || return 1
  hw="$(field liveHighWater "$rec")" || return 1
  cn="$(field cancelled "$rec")" || return 1
  cp="$(field completions "$rec")" || return 1
  cr="$(field completedAtDrainReturn "$rec")" || return 1
  ld="$(field liveAtDrainReturn "$rec")" || return 1
  ha="$(field heldAfter "$rec")" || return 1
  case "$k$hb$bg$hw$cn$cp$cr$ld$ha" in '' | *[!0-9]*) return 1 ;; esac
  [ "$hb" -eq "$k" ] || return 1
  [ "$bg" -eq "$k" ] || return 1
  [ $((cp + cn)) -eq "$hb" ] || return 1
  [ "$cr" -eq "$cp" ] || return 1
  [ "$ld" -eq 0 ] || return 1
  [ "$ha" -eq 0 ] || return 1
  [ "$hw" -eq "$hb" ] || return 1
  [ "$hb" -ne 0 ] || return 1
}

# registry_o3_ok <record> — SC15-O3 as a detector: a caller still awaiting a handle the drain took gets
# the cancellation, no body step of the cancelled handler ran afterwards (the cancellation settles the
# cell after its counted cleanup, an empty batch here), the cancelled handle was not left behind, and
# the drain terminated. Every operand is read through `field` from this record.
registry_o3_ok() {
  local rec="$1" dr co cb ha
  dr="$(field drainReturned "$rec")" || return 1
  co="$(field cancelOutcome "$rec")" || return 1
  cb="$(field cancelledEndByHandler "$rec")" || return 1
  ha="$(field heldAfter "$rec")" || return 1
  [ "$dr" = "yes" ] || return 1
  [ "$co" = "error" ] || return 1
  [ "$cb" = "no" ] || return 1
  [ "$ha" -eq 0 ] || return 1
}

# registry_ok <record> — the whole record, as the detector the near-miss controls exercise: shaped as
# the named fields, and both registry obligations read from their own named fields.
registry_ok() {
  local rec="$1"
  record_is "$rec" k heldBefore begins liveHighWater cancelled completions completedAtDrainReturn \
    liveAtDrainReturn heldAfter drainReturned cancelOutcome cancelledEndByHandler carrier runUs || return 1
  registry_o2_ok "$rec" || return 1
  registry_o3_ok "$rec" || return 1
}

# --- SC16 — selection, racing and priority ————————————————————————————————————————————————

# select_ok <record> — SC16-O1 as a detector: the handle that became ready first is the one `select`
# returned — `winner` is the first entry of the run's own readiness log — and the two handles are
# distinct. The affirmative control, in the same record, is the concrete expectation `winner=h1` with
# `readyOrder=h1,h0`, so the relation is not `x == x`; `select` left the loser running
# (`loserValue=10`) and `join` collected both values in list order (`joined=10,20`). Every operand is
# read through `field` from its own named field, never from a neighbouring one.
select_ok() {
  local rec="$1" left right winner readyOrder loserValue joined
  record_is "$rec" left right winner readyOrder winnerValue loserValue joined carrier runUs || return 1
  left="$(field left "$rec")" || return 1
  right="$(field right "$rec")" || return 1
  winner="$(field winner "$rec")" || return 1
  readyOrder="$(field readyOrder "$rec")" || return 1
  loserValue="$(field loserValue "$rec")" || return 1
  joined="$(field joined "$rec")" || return 1
  [ "$left" != "$right" ] || return 1
  case "$readyOrder" in
  '' | ',' | ','* | *',' | *',,'*) return 1 ;;
  *,*,*) return 1 ;;
  esac
  [ "${readyOrder%%,*}" = "$winner" ] || return 1
  [ "$winner" = "h1" ] || return 1
  [ "$readyOrder" = "h1,h0" ] || return 1
  [ "$loserValue" = "10" ] || return 1
  [ "$joined" = "10,20" ] || return 1
}

# race_ok <record> — SC16-O2 as a detector: a caller awaiting the cancelled loser gets the race's
# value (`loserOutcome=error`), the loser's cell settles with the race value after its counted cleanup,
# no body step of the loser ran afterwards (`loserRanOn=no`), the loser's cell holds the cancellation
# (`loserFinal=error`), and its registration is already retired
# (`pendingAfter=0`). The control, in the same record, is `winnerRan=yes` and `pendingBefore != 0`:
# the loser was parked with a registration before the race, so a zero `pendingAfter` is a change of
# state, not a reading of zero. Every operand is read through `field` from this record.
race_ok() {
  local rec="$1" lo lr lf pa wr pb
  record_is "$rec" winner loser loserOutcome loserRanOn pendingBefore pendingAfter winnerRan \
    loserFinal runUs || return 1
  lo="$(field loserOutcome "$rec")" || return 1
  lr="$(field loserRanOn "$rec")" || return 1
  lf="$(field loserFinal "$rec")" || return 1
  pa="$(field pendingAfter "$rec")" || return 1
  wr="$(field winnerRan "$rec")" || return 1
  pb="$(field pendingBefore "$rec")" || return 1
  case "$pa$pb" in '' | *[!0-9]*) return 1 ;; esac
  [ "$lo" = "error" ] || return 1
  [ "$lr" = "no" ] || return 1
  [ "$lf" = "error" ] || return 1
  [ "$pa" -eq 0 ] || return 1
  [ "$wr" = "yes" ] || return 1
  [ "$pb" -ne 0 ] || return 1
}

# priority_ok <record> — SC16-O3 as a detector: a `.high` spawn is served before a `.normal` spawn
# regardless of issue order (`normalThenHigh=high,normal` and `highThenNormal=high,normal`), no
# preloaded ring item is served before the high task (`servedBeforeHigh=0`) and every one before the
# normal task (`servedBeforeNormal=k`). The control, in the same record, is `k != 0`, so the last is
# not two zero counts; `highThenNormal` is the issue-order-reversed repeat that would also pass were
# the argument ignored. Every operand is read through `field` from this record.
priority_ok() {
  local rec="$1" k nth htn sbh sbn
  record_is "$rec" k normalThenHigh highThenNormal servedBeforeHigh servedBeforeNormal runUs || return 1
  k="$(field k "$rec")" || return 1
  nth="$(field normalThenHigh "$rec")" || return 1
  htn="$(field highThenNormal "$rec")" || return 1
  sbh="$(field servedBeforeHigh "$rec")" || return 1
  sbn="$(field servedBeforeNormal "$rec")" || return 1
  case "$k$sbh$sbn" in '' | *[!0-9]*) return 1 ;; esac
  [ "$k" -ne 0 ] || return 1
  [ "$nth" = "high,normal" ] || return 1
  [ "$htn" = "high,normal" ] || return 1
  [ "$sbh" -eq 0 ] || return 1
  [ "$sbn" -eq "$k" ] || return 1
}

# --- SC15 — the task-local context is inherited, and the registry drains ————————————————————————————————
check_sc15() {
  local out status ctx reg ctl round v key
  local root scope child unrelated k hb bg hw cn cp cr ld ha dr co cb
  local near
  local -a records=()

  # The detectors' own control, from the record syntax and the expectation alone: they must accept a
  # well-formed context/registry pair and reject each near miss a child that did not inherit, an install
  # that leaked to a non-descendant, a drain that returned before the handlers finished, handles left
  # behind, or a cancelled handler that ran on, would produce.
  context_ok 'root=0|scope=7|child=7|unrelated=0|childAfterPark=yes|carrierCount=1|carrier=100|childTid=100|childOnCarrier=yes|trace=sc15|runUs=1' ||
    setup_error "SC15: the context detector rejected a well-formed record" \
      "the detectors' own control, not the SC15 Then"
  registry_ok 'k=4|heldBefore=4|begins=4|liveHighWater=4|cancelled=1|completions=3|completedAtDrainReturn=3|liveAtDrainReturn=0|heldAfter=0|drainReturned=yes|cancelOutcome=error|cancelledEndByHandler=no|carrier=100|runUs=1' ||
    setup_error "SC15: the registry detector rejected a well-formed record" \
      "the detectors' own control, not the SC15 Then"
  for near in \
    'root=0|scope=7|child=0|unrelated=0|childAfterPark=yes|carrierCount=1|carrier=100|childTid=100|childOnCarrier=yes|trace=sc15|runUs=1' \
    'root=0|scope=7|child=7|unrelated=7|childAfterPark=yes|carrierCount=1|carrier=100|childTid=100|childOnCarrier=yes|trace=sc15|runUs=1'; do
    if context_ok "$near"; then
      setup_error "SC15: the context detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC15 Then"
    fi
  done
  for near in \
    'k=4|heldBefore=4|begins=4|liveHighWater=4|cancelled=1|completions=3|completedAtDrainReturn=0|liveAtDrainReturn=3|heldAfter=0|drainReturned=yes|cancelOutcome=error|cancelledEndByHandler=no|carrier=100|runUs=1' \
    'k=4|heldBefore=4|begins=4|liveHighWater=4|cancelled=1|completions=3|completedAtDrainReturn=3|liveAtDrainReturn=0|heldAfter=1|drainReturned=yes|cancelOutcome=error|cancelledEndByHandler=no|carrier=100|runUs=1' \
    'k=4|heldBefore=4|begins=4|liveHighWater=4|cancelled=1|completions=3|completedAtDrainReturn=3|liveAtDrainReturn=0|heldAfter=0|drainReturned=yes|cancelOutcome=error|cancelledEndByHandler=yes|carrier=100|runUs=1'; do
    if registry_ok "$near"; then
      setup_error "SC15: the registry detector accepted a near miss" \
        "record: [$near]" \
        "the detectors' own control, not the SC15 Then"
    fi
  done
  printf 'SC15 control: rejected a child that did not inherit, a value that leaked to a non-descendant, a drain that returned before the handlers finished, handles left behind and a cancelled handler that ran on\n'

  # Three invocations, each of which must satisfy the Then.
  for round in 1 2 3; do
    out="$(bounded lake exe controls --runtime-registry)"
    status=$?
    check_status SC15 "$status" "lake exe controls --runtime-registry"
    require_header "$out"

    mapfile -t records < <(grep '^context|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC15 Then: the context behaviour not observed exactly once" \
        "expected exactly one context| record, saw ${#records[@]} in invocation $round"
    ctx="${records[0]}"
    mapfile -t records < <(grep '^registry|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC15 Then: the registry behaviour not observed exactly once" \
        "expected exactly one registry| record, saw ${#records[@]} in invocation $round"
    reg="${records[0]}"

    record_is "${ctx#context|}" root scope child unrelated childAfterPark carrierCount carrier \
      childTid childOnCarrier trace runUs ||
      fail "SC15 Then: the context behaviour not observed exactly once" \
        "the record is not exactly root/scope/child/unrelated/childAfterPark/carrierCount/carrier/childTid/childOnCarrier/trace/runUs with nonempty values: [$ctx]"
    record_is "${reg#registry|}" k heldBefore begins liveHighWater cancelled completions \
      completedAtDrainReturn liveAtDrainReturn heldAfter drainReturned cancelOutcome \
      cancelledEndByHandler carrier runUs ||
      fail "SC15 Then: the registry behaviour not observed exactly once" \
        "the record is not exactly k/heldBefore/begins/liveHighWater/cancelled/completions/completedAtDrainReturn/liveAtDrainReturn/heldAfter/drainReturned/cancelOutcome/cancelledEndByHandler/carrier/runUs with nonempty values: [$reg]"

    # The mode's own checker readings, read as SC13's and SC14's controls are: a fixture defect if they
    # do not hold, strictly separately from the Then.
    ctl="$(grep '^registryctl|' <<<"$out" | head -1)"
    [ -n "$ctl" ] ||
      setup_error "SC15: the checker controls are missing" "no registryctl record in the invocation"
    record_is "${ctl#registryctl|}" recordGood childNotInherited siblingLeak drainEarly heldLeft \
      cancelledRanOn ||
      setup_error "SC15: the checker-control record is not the expected shape" "control: [$ctl]"
    bound_field v recordGood "$ctl" "SC15 control"
    [ "$v" = "accepted" ] ||
      setup_error "SC15: the checker did not accept a well-formed pair" "recordGood=$v"
    for key in childNotInherited siblingLeak drainEarly heldLeft cancelledRanOn; do
      bound_field v "$key" "$ctl" "SC15 control"
      [ "$v" = "rejected" ] ||
        setup_error "SC15: the checker did not reject its near miss" "$key=$v"
    done

    bound_field root root "$ctx" "SC15 Then"
    bound_field scope scope "$ctx" "SC15 Then"
    bound_field child child "$ctx" "SC15 Then"
    bound_field unrelated unrelated "$ctx" "SC15 Then"
    bound_field k k "$reg" "SC15 Then"
    bound_field hb heldBefore "$reg" "SC15 Then"
    bound_field bg begins "$reg" "SC15 Then"
    bound_field hw liveHighWater "$reg" "SC15 Then"
    bound_field cn cancelled "$reg" "SC15 Then"
    bound_field cp completions "$reg" "SC15 Then"
    bound_field cr completedAtDrainReturn "$reg" "SC15 Then"
    bound_field ld liveAtDrainReturn "$reg" "SC15 Then"
    bound_field ha heldAfter "$reg" "SC15 Then"
    bound_field dr drainReturned "$reg" "SC15 Then"
    bound_field co cancelOutcome "$reg" "SC15 Then"
    bound_field cb cancelledEndByHandler "$reg" "SC15 Then"

    # Each clause is read from its own named fields; all three are evaluated so the two that hold are
    # observed to hold, and the first that does not is the one reported.
    local o1bad=0 o2bad=0 o3bad=0
    context_ok "${ctx#context|}" || o1bad=1
    registry_o2_ok "${reg#registry|}" || o2bad=1
    registry_o3_ok "${reg#registry|}" || o3bad=1
    [ "$o1bad" -eq 0 ] ||
      fail "SC15 Then: a task spawned from the client does not read the installed local" \
        "observed: scope=$scope child=$child root=$root unrelated=$unrelated"
    [ "$o2bad" -eq 0 ] ||
      fail "SC15 Then: the drain returned before the outstanding handlers finished" \
        "observed: heldBefore=$hb completions=$cp completedAtDrainReturn=$cr liveAtDrainReturn=$ld"
    [ "$o3bad" -eq 0 ] ||
      fail "SC15 Then: a cancelled handle hung the drain, ran on, or was left behind" \
        "observed: drainReturned=$dr cancelOutcome=$co cancelledEndByHandler=$cb heldAfter=$ha"

    printf 'SC15 ok (invocation %s): scope=%s child=%s unrelated=%s heldBefore=%s completions=%s completedAtDrainReturn=%s liveAtDrainReturn=%s heldAfter=%s cancelOutcome=%s\n' \
      "$round" "$scope" "$child" "$unrelated" "$hb" "$cp" "$cr" "$ld" "$ha" "$co"
  done
}

# --- SC16 — selection, racing and priority ————————————————————————————————————————————————
check_sc16() {
  local out status ctl sel rac pri round v
  local left right winner readyOrder winnerValue loserValue joined
  local rwinner rloser rlo rlr rpb rpa rwr rlf
  local k nth htn sbh sbn
  local o1bad o2bad o3bad variant_count=4
  local -a records=()

  # The detectors' own control, from the record syntax and the expectation alone: each must accept a
  # well-formed record and reject the near miss a list-ordered `select`, a race that left its loser
  # running, a race that did not retire the loser's registration, or a placement that ignored the
  # priority argument would produce. The near misses are written here rather than taken from the mode,
  # because the detectors' contract is shaped by the record syntax and the expectation.
  select_ok 'left=h0|right=h1|winner=h1|readyOrder=h1,h0|winnerValue=20|loserValue=10|joined=10,20|carrier=100|runUs=1' ||
    setup_error "SC16: the selection detector rejected a well-formed record" \
      "the detectors' own control, not the SC16 Then"
  race_ok 'winner=w|loser=l|loserOutcome=error|loserRanOn=no|pendingBefore=1|pendingAfter=0|winnerRan=yes|loserFinal=error|runUs=1' ||
    setup_error "SC16: the race detector rejected a well-formed record" \
      "the detectors' own control, not the SC16 Then"
  priority_ok 'k=4|normalThenHigh=high,normal|highThenNormal=high,normal|servedBeforeHigh=0|servedBeforeNormal=4|runUs=1' ||
    setup_error "SC16: the priority detector rejected a well-formed record" \
      "the detectors' own control, not the SC16 Then"
  if select_ok 'left=h0|right=h1|winner=h0|readyOrder=h1,h0|winnerValue=10|loserValue=20|joined=10,20|carrier=100|runUs=1'; then
    setup_error "SC16: the selection detector accepted a near miss" \
      "record: [winner=h0 while readyOrder=h1,h0]" \
      "the detectors' own control, not the SC16 Then"
  fi
  if race_ok 'winner=w|loser=l|loserOutcome=ok|loserRanOn=yes|pendingBefore=1|pendingAfter=0|winnerRan=yes|loserFinal=ok|runUs=1'; then
    setup_error "SC16: the race detector accepted a near miss" \
      "record: [loserRanOn=yes]" \
      "the detectors' own control, not the SC16 Then"
  fi
  if race_ok 'winner=w|loser=l|loserOutcome=error|loserRanOn=no|pendingBefore=1|pendingAfter=1|winnerRan=yes|loserFinal=error|runUs=1'; then
    setup_error "SC16: the race detector accepted a near miss" \
      "record: [pendingAfter=1]" \
      "the detectors' own control, not the SC16 Then"
  fi
  if priority_ok 'k=4|normalThenHigh=normal,high|highThenNormal=high,normal|servedBeforeHigh=4|servedBeforeNormal=4|runUs=1'; then
    setup_error "SC16: the priority detector accepted a near miss" \
      "record: [normalThenHigh=normal,high]" \
      "the detectors' own control, not the SC16 Then"
  fi
  printf 'SC16 control: rejected a list-ordered select whose head won, a race that left its loser running, a race that did not retire the loser registration, and a placement that ignored the priority argument\n'

  # Three invocations, each of which must satisfy the Then.
  for round in 1 2 3; do
    out="$(bounded lake exe controls --runtime-select)"
    status=$?
    check_status SC16 "$status" "lake exe controls --runtime-select"
    require_header "$out"

    mapfile -t records < <(grep '^select|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC16 Then: the selection behaviour not observed exactly once" \
        "expected exactly one select| record, saw ${#records[@]} in invocation $round"
    sel="${records[0]}"
    mapfile -t records < <(grep '^race|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC16 Then: the race behaviour not observed exactly once" \
        "expected exactly one race| record, saw ${#records[@]} in invocation $round"
    rac="${records[0]}"
    mapfile -t records < <(grep '^priority|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC16 Then: the priority behaviour not observed exactly once" \
        "expected exactly one priority| record, saw ${#records[@]} in invocation $round"
    pri="${records[0]}"

    record_is "${sel#select|}" left right winner readyOrder winnerValue loserValue joined carrier runUs ||
      fail "SC16 Then: the selection behaviour not observed exactly once" \
        "the record is not exactly left/right/winner/readyOrder/winnerValue/loserValue/joined/carrier/runUs with nonempty values: [$sel]"
    record_is "${rac#race|}" winner loser loserOutcome loserRanOn pendingBefore pendingAfter winnerRan \
      loserFinal runUs ||
      fail "SC16 Then: the race behaviour not observed exactly once" \
        "the record is not exactly winner/loser/loserOutcome/loserRanOn/pendingBefore/pendingAfter/winnerRan/loserFinal/runUs with nonempty values: [$rac]"
    record_is "${pri#priority|}" k normalThenHigh highThenNormal servedBeforeHigh servedBeforeNormal runUs ||
      fail "SC16 Then: the priority behaviour not observed exactly once" \
        "the record is not exactly k/normalThenHigh/highThenNormal/servedBeforeHigh/servedBeforeNormal/runUs with nonempty values: [$pri]"

    ctl="$(grep '^selectctl|' <<<"$out" | head -1)"
    [ -n "$ctl" ] ||
      setup_error "SC16: the checker controls are missing" "no selectctl record in the invocation"
    record_is "${ctl#selectctl|}" accepted rejected variants ||
      setup_error "SC16: the checker-control record is not the expected shape" "control: [$ctl]"
    bound_field v accepted "$ctl" "SC16 control"
    [ "$v" = "yes" ] ||
      setup_error "SC16: the checker did not accept the well-formed trio" "accepted=$v"
    bound_field v rejected "$ctl" "SC16 control"
    [ "$v" = "yes" ] ||
      setup_error "SC16: the checker did not reject a near miss" "rejected=$v"
    bound_field v variants "$ctl" "SC16 control"
    [ "$v" -eq "$variant_count" ] ||
      setup_error "SC16: the checker did not test every variant" "variants=$v expected=$variant_count"

    bound_field left left "$sel" "SC16 Then"
    bound_field right right "$sel" "SC16 Then"
    bound_field winner winner "$sel" "SC16 Then"
    bound_field readyOrder readyOrder "$sel" "SC16 Then"
    bound_field loserValue loserValue "$sel" "SC16 Then"
    bound_field joined joined "$sel" "SC16 Then"
    bound_field rwinner winner "$rac" "SC16 Then"
    bound_field rloser loser "$rac" "SC16 Then"
    bound_field rlo loserOutcome "$rac" "SC16 Then"
    bound_field rlr loserRanOn "$rac" "SC16 Then"
    bound_field rpb pendingBefore "$rac" "SC16 Then"
    bound_field rpa pendingAfter "$rac" "SC16 Then"
    bound_field rwr winnerRan "$rac" "SC16 Then"
    bound_field rlf loserFinal "$rac" "SC16 Then"
    bound_field k k "$pri" "SC16 Then"
    bound_field nth normalThenHigh "$pri" "SC16 Then"
    bound_field htn highThenNormal "$pri" "SC16 Then"
    bound_field sbh servedBeforeHigh "$pri" "SC16 Then"
    bound_field sbn servedBeforeNormal "$pri" "SC16 Then"

    # Each clause is read from its own named fields; all three are evaluated so the two that hold are
    # observed to hold, and the first that does not is the one reported.
    o1bad=0 o2bad=0 o3bad=0
    select_ok "${sel#select|}" || o1bad=1
    race_ok "${rac#race|}" || o2bad=1
    priority_ok "${pri#priority|}" || o3bad=1
    [ "$o1bad" -eq 0 ] ||
      fail "SC16 Then: the handle that became ready second won" \
        "observed: left=$left right=$right winner=$winner readyOrder=$readyOrder loserValue=$loserValue joined=$joined"
    [ "$o2bad" -eq 0 ] ||
      fail "SC16 Then: race did not cancel its loser, or its registration was not retired" \
        "observed: winner=$rwinner loser=$rloser loserOutcome=$rlo loserRanOn=$rlr loserFinal=$rlf pendingBefore=$rpb pendingAfter=$rpa winnerRan=$rwr"
    [ "$o3bad" -eq 0 ] ||
      fail "SC16 Then: the priority argument did not change the order the queue served" \
        "observed: k=$k normalThenHigh=$nth highThenNormal=$htn servedBeforeHigh=$sbh servedBeforeNormal=$sbn"

    printf 'SC16 ok (invocation %s): winner=%s readyOrder=%s loserValue=%s joined=%s | winner=%s loser=%s loserOutcome=%s loserRanOn=%s pendingBefore=%s pendingAfter=%s | normalThenHigh=%s highThenNormal=%s servedBeforeHigh=%s servedBeforeNormal=%s\n' \
      "$round" "$winner" "$readyOrder" "$loserValue" "$joined" "$rwinner" "$rloser" "$rlo" "$rlr" "$rpb" "$rpa" "$nth" "$htn" "$sbh" "$sbn"
  done
}

# --- SC17 — a handle off-carrier, a signal-driven drain, and a harness clock ————————————————————————

# signal_log_ok <bracketed-log> — the event log's relation: exactly one of each named event,
# `accept:1 < stop-observed < body-echoed < drain-returned` and `stop-observed < offer:2`, and no
# `accept:2`. A missing, doubled, malformed or misordered event is rejected before any position is
# compared, so a log that lost an event cannot satisfy the relation by accident.
signal_log_ok() {
  local v="$1" body e i
  case "$v" in
  '['*']') : ;;
  *) return 1 ;;
  esac
  body="${v#[}"
  body="${body%]}"
  local -a evs=()
  if [ -n "$body" ]; then IFS=',' read -r -a evs <<<"$body"; fi
  local a=0 o=0 s=0 b=0 d=0 x=0 ia=-1 io=-1 is=-1 ib=-1 id=-1
  for i in "${!evs[@]}"; do
    e="${evs[$i]}"
    case "$e" in
    'accept:1') a=$((a + 1)); [ "$ia" -lt 0 ] && ia=$i ;;
    'offer:2') o=$((o + 1)); [ "$io" -lt 0 ] && io=$i ;;
    'stop-observed') s=$((s + 1)); [ "$is" -lt 0 ] && is=$i ;;
    'body-echoed') b=$((b + 1)); [ "$ib" -lt 0 ] && ib=$i ;;
    'drain-returned') d=$((d + 1)); [ "$id" -lt 0 ] && id=$i ;;
    'accept:2') x=$((x + 1)) ;;
    esac
  done
  [ "$a" -eq 1 ] && [ "$o" -eq 1 ] && [ "$s" -eq 1 ] && [ "$b" -eq 1 ] && [ "$d" -eq 1 ] || return 1
  [ "$x" -eq 0 ] || return 1
  [ "$ia" -lt "$is" ] && [ "$is" -lt "$ib" ] && [ "$ib" -lt "$id" ] && [ "$is" -lt "$io" ]
}

# handle_ok <record> — SC17-O1 as a detector: the spawned work ran on a carrier (`ranTid = carrierTid`)
# and not on the thread that spawned it (`ranTid ≠ spawnTid`, `carrierTid ≠ spawnTid`), with the carrier
# parked when the foreign spawn arrived and the run returning with nothing held and nobody parked.
handle_ok() {
  local rec="$1" spawnTid ranTid carrierTid readyBefore parkedBefore readyAfter parkedAfter
  record_is "$rec" spawnTid ranTid carrierTid readyBefore parkedBefore readyAfter parkedAfter runUs || return 1
  spawnTid="$(field spawnTid "$rec")" || return 1
  ranTid="$(field ranTid "$rec")" || return 1
  carrierTid="$(field carrierTid "$rec")" || return 1
  readyBefore="$(field readyBefore "$rec")" || return 1
  parkedBefore="$(field parkedBefore "$rec")" || return 1
  readyAfter="$(field readyAfter "$rec")" || return 1
  parkedAfter="$(field parkedAfter "$rec")" || return 1
  case "$readyBefore$parkedBefore$readyAfter$parkedAfter" in '' | *[!0-9]*) return 1 ;; esac
  [ "$ranTid" = "$carrierTid" ] || return 1
  [ "$ranTid" != "$spawnTid" ] || return 1
  [ "$carrierTid" != "$spawnTid" ] || return 1
  [ "$parkedBefore" -eq 1 ] || return 1
  [ "$readyBefore" -eq 0 ] || return 1
  [ "$readyAfter" -eq 0 ] || return 1
  [ "$parkedAfter" -eq 0 ] || return 1
}

# signal_ok <record> — SC17-O2 as a detector: the delivered signal drove the shutdown (`signal = ok:15`,
# `signalSeen = yes`); the stop was observed before the second offer and no later connection was
# accepted (`acceptedFinal = 1` while `offered = 2`, no `accept:2`); it had accepted the one offered
# before the stop (`acceptedAtStop = 1`, the affirmative control); the connection in flight completed
# (`bodyDone = yes`, `drain-returned` last); the drain returned with nothing held or outstanding; the
# handler step ran on a carrier; and the socket outlived its last use.
signal_ok() {
  local rec="$1" signal signalSeen stopSeen handlerCarrier acceptedAtStop acceptedFinal offered bodyDone
  local inFlightAfter pendingHooks listener log
  record_is "$rec" signal signalSeen stopSeen handlerCarrier acceptedAtStop acceptedFinal offered \
    bodyDone inFlightAfter pendingHooks listener log runUs || return 1
  signal="$(field signal "$rec")" || return 1
  signalSeen="$(field signalSeen "$rec")" || return 1
  stopSeen="$(field stopSeen "$rec")" || return 1
  handlerCarrier="$(field handlerCarrier "$rec")" || return 1
  acceptedAtStop="$(field acceptedAtStop "$rec")" || return 1
  acceptedFinal="$(field acceptedFinal "$rec")" || return 1
  offered="$(field offered "$rec")" || return 1
  bodyDone="$(field bodyDone "$rec")" || return 1
  inFlightAfter="$(field inFlightAfter "$rec")" || return 1
  pendingHooks="$(field pendingHooks "$rec")" || return 1
  listener="$(field listener "$rec")" || return 1
  log="$(field log "$rec")" || return 1
  case "$acceptedAtStop$acceptedFinal$offered$inFlightAfter$pendingHooks" in '' | *[!0-9]*) return 1 ;; esac
  [ "$signal" = "ok:15" ] || return 1
  [ "$signalSeen" = yes ] || return 1
  [ "$stopSeen" = yes ] || return 1
  [ "$handlerCarrier" = yes ] || return 1
  [ "$acceptedAtStop" -eq 1 ] || return 1
  [ "$acceptedFinal" -eq 1 ] || return 1
  [ "$offered" -eq 2 ] || return 1
  [ "$bodyDone" = yes ] || return 1
  [ "$inFlightAfter" -eq 0 ] || return 1
  [ "$pendingHooks" -eq 0 ] || return 1
  [ -n "$listener" ] || return 1
  signal_log_ok "$log"
}

# clock_ok <record> — SC17-O3 as a detector. The recorded and control timing quantities are
# nanoseconds, while the Runtime timeout and sleep offset arguments remain milliseconds (30, 100 and
# 20). The longer deadline did not trip and the harness clock says so (`longOutcome = some:7`,
# `longElapsed = completesAt`); the shorter deadline — proved shorter — tripped (`shortDeadline <
# completesAt`, `shortOutcome = none`, `shortElapsed = shortDeadline`); the run ended without advancing
# to the loser (`pendingAfter = 1`); and a deadline raced against a timer handle is decided at the
# stated instant (`deadlineWinner = timer`, `deadlineAt = completesAt`).
clock_ok() {
  local rec="$1" completesAt longOutcome longElapsed shortDeadline shortOutcome shortElapsed
  local pendingAfter deadlineAt deadlineWinner
  record_is "$rec" completesAt longDeadline longOutcome longElapsed shortDeadline shortOutcome \
    shortElapsed pendingAfter deadlineAt deadlineWinner runUs || return 1
  completesAt="$(field completesAt "$rec")" || return 1
  longOutcome="$(field longOutcome "$rec")" || return 1
  longElapsed="$(field longElapsed "$rec")" || return 1
  shortDeadline="$(field shortDeadline "$rec")" || return 1
  shortOutcome="$(field shortOutcome "$rec")" || return 1
  shortElapsed="$(field shortElapsed "$rec")" || return 1
  pendingAfter="$(field pendingAfter "$rec")" || return 1
  deadlineAt="$(field deadlineAt "$rec")" || return 1
  deadlineWinner="$(field deadlineWinner "$rec")" || return 1
  case "$completesAt$longElapsed$shortDeadline$shortElapsed$pendingAfter$deadlineAt" in '' | *[!0-9]*) return 1 ;; esac
  [ "$longOutcome" = "some:7" ] || return 1
  [ "$longElapsed" -eq "$completesAt" ] || return 1
  [ "$shortDeadline" -lt "$completesAt" ] || return 1
  [ "$shortOutcome" = none ] || return 1
  [ "$shortElapsed" -eq "$shortDeadline" ] || return 1
  [ "$pendingAfter" -eq 1 ] || return 1
  [ "$deadlineWinner" = timer ] || return 1
  [ "$deadlineAt" -eq "$completesAt" ] || return 1
}

# tokens_ok <record> — the token-id control as a detector: the sequential reading is `n` distinct ids
# out of `n` on any correct allocator, and the contended reading is all ids distinct. `n` at least one
# keeps both readings from being a comparison of two zeroes.
tokens_ok() {
  local rec="$1" sequential sequentialDistinct contended contendedDistinct
  record_is "$rec" sequential sequentialDistinct contended contendedDistinct || return 1
  sequential="$(field sequential "$rec")" || return 1
  sequentialDistinct="$(field sequentialDistinct "$rec")" || return 1
  contended="$(field contended "$rec")" || return 1
  contendedDistinct="$(field contendedDistinct "$rec")" || return 1
  case "$sequential$sequentialDistinct$contended$contendedDistinct" in '' | *[!0-9]*) return 1 ;; esac
  [ "$sequential" -ge 1 ] || return 1
  [ "$contended" -ge 1 ] || return 1
  [ "$sequential" -eq "$sequentialDistinct" ] || return 1
  [ "$contended" -eq "$contendedDistinct" ] || return 1
}

# --- SC17 — a handle spawns off-carrier, a signal stops and drains, a harness clock states an instant.
check_sc17() {
  local out status round v ctl handle clock signal tokens
  local spawnTid ranTid carrierTid parkedBefore readyBefore readyAfter parkedAfter
  local signalVal signalSeen stopSeen handlerCarrier acceptedAtStop acceptedFinal offered bodyDone
  local inFlightAfter pendingHooks listener log
  local completesAt longOutcome longElapsed shortDeadline shortOutcome shortElapsed pendingAfter
  local deadlineAt deadlineWinner sequential sequentialDistinct contended contendedDistinct
  local o1bad o2bad o3bad tokenbad
  local outfile readyfile bgpid markerpid waited
  local -a records=()
  local variant_count=4

  # The detectors' own control: each must accept the well-formed record written from the record syntax
  # and the expectation, and reject the near miss its clause would produce on the staged tree.
  handle_ok 'spawnTid=100|ranTid=200|carrierTid=200|readyBefore=0|parkedBefore=1|readyAfter=0|parkedAfter=0|runUs=1' ||
    setup_error "SC17: the handle detector rejected a well-formed record" \
      "the detectors' own control, not the SC17 Then"
  signal_ok 'signal=ok:15|signalSeen=yes|stopSeen=yes|handlerCarrier=yes|acceptedAtStop=1|acceptedFinal=1|offered=2|bodyDone=yes|inFlightAfter=0|pendingHooks=0|listener=127.0.0.1:1|log=[accept:1,stop-observed,body-echoed,drain-returned,offer:2]|runUs=1' ||
    setup_error "SC17: the signal detector rejected a well-formed record" \
      "the detectors' own control, not the SC17 Then"
  clock_ok 'completesAt=30000000|longDeadline=100000000|longOutcome=some:7|longElapsed=30000000|shortDeadline=20000000|shortOutcome=none|shortElapsed=20000000|pendingAfter=1|deadlineAt=30000000|deadlineWinner=timer|runUs=1' ||
    setup_error "SC17: the clock detector rejected a well-formed record" \
      "the detectors' own control, not the SC17 Then"
  tokens_ok 'sequential=8|sequentialDistinct=8|contended=8|contendedDistinct=8' ||
    setup_error "SC17: the token detector rejected a well-formed record" \
      "the detectors' own control, not the SC17 Then"
  if handle_ok 'spawnTid=100|ranTid=100|carrierTid=200|readyBefore=0|parkedBefore=1|readyAfter=0|parkedAfter=0|runUs=1'; then
    setup_error "SC17: the handle detector accepted a near miss" \
      "record: [the work ran on the calling thread]" \
      "the detectors' own control, not the SC17 Then"
  fi
  if signal_ok 'signal=ok:15|signalSeen=yes|stopSeen=yes|handlerCarrier=yes|acceptedAtStop=1|acceptedFinal=2|offered=2|bodyDone=yes|inFlightAfter=0|pendingHooks=0|listener=127.0.0.1:1|log=[accept:1,stop-observed,body-echoed,drain-returned,offer:2]|runUs=1'; then
    setup_error "SC17: the signal detector accepted a near miss" \
      "record: [a connection accepted after the stop]" \
      "the detectors' own control, not the SC17 Then"
  fi
  if clock_ok 'completesAt=30000000|longDeadline=100000000|longOutcome=some:7|longElapsed=0|shortDeadline=20000000|shortOutcome=none|shortElapsed=20000000|pendingAfter=1|deadlineAt=30000000|deadlineWinner=timer|runUs=1'; then
    setup_error "SC17: the clock detector accepted a near miss" \
      "record: [the harness clock never advanced]" \
      "the detectors' own control, not the SC17 Then"
  fi
  if tokens_ok 'sequential=8|sequentialDistinct=7|contended=8|contendedDistinct=8'; then
    setup_error "SC17: the token detector accepted a near miss — the fourth handlectl variant" \
      "record: [a duplicate token id]" \
      "the detectors' own control, not the SC17 Then"
  fi
  printf 'SC17 control: rejected the work running on the calling thread, a connection accepted after the stop, a harness clock that never advanced, and a duplicate token id\n'

  # Three invocations, each of which must satisfy the Then. Each is a background executable, signalled
  # by the fixture after it publishes its ready marker, so the clause's one external event is delivered
  # from outside the process rather than simulated inside it.
  # Build before starting the readiness clock so compilation does not consume its 30-second bound.
  local build_outfile build_status build_tail build_tail_status build_tail_detail
  build_outfile="$(mktemp)"
  if timeout "$watchdog_seconds" lake build controls >"$build_outfile" 2>&1; then
    :
  else
    build_status=$?
    if build_tail="$(tail -c 4096 "$build_outfile" 2>/dev/null)"; then
      build_tail_detail="combined stdout/stderr tail (last 4096 bytes): [${build_tail}]"
    else
      build_tail_status=$?
      build_tail_detail="combined stdout/stderr tail unavailable; tail read failed with status $build_tail_status"
    fi
    rm -f "$build_outfile"
    setup_error "SC17: controls build failed before runtime readiness" \
      "invocation: timeout $watchdog_seconds lake build controls" \
      "status: $build_status" \
      "$build_tail_detail"
  fi
  rm -f "$build_outfile"

  for round in 1 2 3; do
    outfile="$(mktemp)"
    readyfile="$(mktemp)"
    rm -f "$readyfile"
    timeout "$watchdog_seconds" lake exe controls --runtime-handle --ready-file "$readyfile" >"$outfile" 2>&1 &
    bgpid=$!
    waited=0
    while [ ! -f "$readyfile" ] && [ "$waited" -lt 600 ]; do sleep 0.05; waited=$((waited + 1)); done
    if [ ! -f "$readyfile" ]; then
      local inv_wait inv_tail
      kill "$bgpid" 2>/dev/null || true
      inv_wait=0
      wait "$bgpid" 2>/dev/null || inv_wait=$?
      inv_tail="$(tail -c 4096 "$outfile" 2>/dev/null || true)"
      rm -f "$outfile" "$readyfile"
      setup_error "SC17: the executable did not publish its ready marker" \
        "invocation: lake exe controls --runtime-handle --ready-file (round $round)" \
        "marker state: the ready file was absent after 600 polls of 0.05 s (the 30 s bound)" \
        "background invocation/timeout wrapper wait status: $inv_wait" \
        "combined stdout/stderr tail (last 4096 bytes): [${inv_tail}]"
    fi
    markerpid="$(cat "$readyfile")"
    # The signal's delivery is asserted by the scenario, not by the fixture: a pid that has already
    # exited (the staged tree stops the executor before the first connection is accepted) is tolerated.
    kill -TERM "$markerpid" 2>/dev/null || true
    wait "$bgpid"
    status=$?
    out="$(cat "$outfile")"
    rm -f "$outfile" "$readyfile"
    check_status SC17 "$status" "lake exe controls --runtime-handle --ready-file"
    require_header "$out"

    mapfile -t records < <(grep '^handle|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC17 Then: the handle behaviour not observed exactly once" \
        "expected exactly one handle| record, saw ${#records[@]} in invocation $round"
    handle="${records[0]}"
    mapfile -t records < <(grep '^clock|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC17 Then: the clock behaviour not observed exactly once" \
        "expected exactly one clock| record, saw ${#records[@]} in invocation $round"
    clock="${records[0]}"
    mapfile -t records < <(grep '^signal|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC17 Then: the signal behaviour not observed exactly once" \
        "expected exactly one signal| record, saw ${#records[@]} in invocation $round"
    signal="${records[0]}"
    mapfile -t records < <(grep '^tokens|' <<<"$out" || true)
    [ "${#records[@]}" -eq 1 ] ||
      fail "SC17 Then: the token control not observed exactly once" \
        "expected exactly one tokens| record, saw ${#records[@]} in invocation $round"
    tokens="${records[0]}"

    record_is "${handle#handle|}" spawnTid ranTid carrierTid readyBefore parkedBefore readyAfter parkedAfter runUs ||
      fail "SC17 Then: the handle behaviour not observed exactly once" \
        "the record is not exactly spawnTid/ranTid/carrierTid/readyBefore/parkedBefore/readyAfter/parkedAfter/runUs with nonempty values: [$handle]"
    record_is "${clock#clock|}" completesAt longDeadline longOutcome longElapsed shortDeadline shortOutcome \
      shortElapsed pendingAfter deadlineAt deadlineWinner runUs ||
      fail "SC17 Then: the clock behaviour not observed exactly once" \
        "the record is not exactly completesAt/longDeadline/longOutcome/longElapsed/shortDeadline/shortOutcome/shortElapsed/pendingAfter/deadlineAt/deadlineWinner/runUs with nonempty values: [$clock]"
    record_is "${signal#signal|}" signal signalSeen stopSeen handlerCarrier acceptedAtStop acceptedFinal \
      offered bodyDone inFlightAfter pendingHooks listener log runUs ||
      fail "SC17 Then: the signal behaviour not observed exactly once" \
        "the record is not exactly signal/signalSeen/stopSeen/handlerCarrier/acceptedAtStop/acceptedFinal/offered/bodyDone/inFlightAfter/pendingHooks/listener/log/runUs with nonempty values: [$signal]"
    record_is "${tokens#tokens|}" sequential sequentialDistinct contended contendedDistinct ||
      fail "SC17 Then: the token control not observed exactly once" \
        "the record is not exactly sequential/sequentialDistinct/contended/contendedDistinct with nonempty values: [$tokens]"

    # The mode's own checker readings: a fixture defect if they do not hold, strictly separately from the
    # Then. The fourth variant is the token-id control, the one whose failure is interleaving-dependent.
    ctl="$(grep '^handlectl|' <<<"$out" | head -1)"
    [ -n "$ctl" ] ||
      setup_error "SC17: the checker controls are missing" "no handlectl record in the invocation"
    record_is "${ctl#handlectl|}" accepted rejected variants ||
      setup_error "SC17: the checker-control record is not the expected shape" "control: [$ctl]"
    bound_field v accepted "$ctl" "SC17 control"
    [ "$v" = yes ] ||
      setup_error "SC17: the checker did not accept the well-formed set" "accepted=$v"
    bound_field v rejected "$ctl" "SC17 control"
    [ "$v" = yes ] ||
      setup_error "SC17: the checker did not reject a near miss" "rejected=$v"
    bound_field v variants "$ctl" "SC17 control"
    [ "$v" -eq "$variant_count" ] ||
      setup_error "SC17: the checker did not test every variant" "variants=$v expected=$variant_count"

    bound_field spawnTid spawnTid "$handle" "SC17 Then"
    bound_field ranTid ranTid "$handle" "SC17 Then"
    bound_field carrierTid carrierTid "$handle" "SC17 Then"
    bound_field parkedBefore parkedBefore "$handle" "SC17 Then"
    bound_field readyBefore readyBefore "$handle" "SC17 Then"
    bound_field readyAfter readyAfter "$handle" "SC17 Then"
    bound_field parkedAfter parkedAfter "$handle" "SC17 Then"
    bound_field signalVal signal "$signal" "SC17 Then"
    bound_field signalSeen signalSeen "$signal" "SC17 Then"
    bound_field stopSeen stopSeen "$signal" "SC17 Then"
    bound_field handlerCarrier handlerCarrier "$signal" "SC17 Then"
    bound_field acceptedAtStop acceptedAtStop "$signal" "SC17 Then"
    bound_field acceptedFinal acceptedFinal "$signal" "SC17 Then"
    bound_field offered offered "$signal" "SC17 Then"
    bound_field bodyDone bodyDone "$signal" "SC17 Then"
    bound_field inFlightAfter inFlightAfter "$signal" "SC17 Then"
    bound_field pendingHooks pendingHooks "$signal" "SC17 Then"
    bound_field listener listener "$signal" "SC17 Then"
    bound_field log log "$signal" "SC17 Then"
    bound_field completesAt completesAt "$clock" "SC17 Then"
    bound_field longOutcome longOutcome "$clock" "SC17 Then"
    bound_field longElapsed longElapsed "$clock" "SC17 Then"
    bound_field shortDeadline shortDeadline "$clock" "SC17 Then"
    bound_field shortOutcome shortOutcome "$clock" "SC17 Then"
    bound_field shortElapsed shortElapsed "$clock" "SC17 Then"
    bound_field pendingAfter pendingAfter "$clock" "SC17 Then"
    bound_field deadlineAt deadlineAt "$clock" "SC17 Then"
    bound_field deadlineWinner deadlineWinner "$clock" "SC17 Then"
    bound_field sequential sequential "$tokens" "SC17 Then"
    bound_field sequentialDistinct sequentialDistinct "$tokens" "SC17 Then"
    bound_field contended contended "$tokens" "SC17 Then"
    bound_field contendedDistinct contendedDistinct "$tokens" "SC17 Then"

    # O1, O3 and the token control are evaluated and reported before the signal clause, so a failure in
    # one of them terminates as that clause's own named outcome rather than as the signal clause's
    # assertion: the signal clause is evaluated only once the run has reached it with the other clauses
    # intact. Each condition is the one it was; the order and the report they get are what changes.
    o1bad=0 o3bad=0 tokenbad=0
    handle_ok "${handle#handle|}" || o1bad=1
    clock_ok "${clock#clock|}" || o3bad=1
    tokens_ok "${tokens#tokens|}" || tokenbad=1
    [ "$o1bad" -eq 0 ] ||
      fail "SC17: the handle clause failed — the spawned work did not run on a carrier" \
        "observed: spawnTid=$spawnTid ranTid=$ranTid carrierTid=$carrierTid parkedBefore=$parkedBefore" \
        "reported before the signal clause is evaluated, so this is the handle clause's outcome and not the signal assertion"
    [ "$o3bad" -eq 0 ] ||
      fail "SC17: the clock clause failed — the elapsed time read from the harness clock is not the stated instant" \
        "observed: longElapsed=$longElapsed completesAt=$completesAt longOutcome=$longOutcome" \
        "reported before the signal clause is evaluated, so this is the clock clause's outcome and not the signal assertion"
    [ "$tokenbad" -eq 0 ] ||
      fail "SC17: the token control failed — the token allocator handed out a duplicate id" \
        "observed: sequential=$sequential sequentialDistinct=$sequentialDistinct contended=$contended contendedDistinct=$contendedDistinct" \
        "reported before the signal clause is evaluated, so this is the token control's outcome and not the signal assertion"

    # The signal clause's predicate is unchanged. It is evaluated last, after O1, O3 and the token control
    # have passed, and its failure names those passes so a red here is the signal assertion rather than an
    # earlier clause masked into it.
    o2bad=0
    signal_ok "${signal#signal|}" || o2bad=1
    [ "$o2bad" -eq 0 ] ||
      fail "SC17 Then: the signal/shutdown observation did not match" \
        "expected: signal=ok:15 signalSeen=yes" \
        "O1 handle, O3 clock and the token control passed before this clause was evaluated" \
        "observed: signal=$signalVal signalSeen=$signalSeen acceptedAtStop=$acceptedAtStop acceptedFinal=$acceptedFinal offered=$offered stopSeen=$stopSeen bodyDone=$bodyDone log=[$log]"

    printf 'SC17 ok (invocation %s): ranTid=%s carrierTid=%s parkedBefore=%s | acceptedAtStop=%s acceptedFinal=%s offered=%s bodyDone=%s | longElapsed=%s shortElapsed=%s pendingAfter=%s deadlineAt=%s\n' \
      "$round" "$ranTid" "$carrierTid" "$parkedBefore" "$acceptedAtStop" "$acceptedFinal" "$offered" \
      "$bodyDone" "$longElapsed" "$shortElapsed" "$pendingAfter" "$deadlineAt"
  done
}

# --- SC18 — the carriers, the thief, and a wake from a thread that is not a carrier ————————————

# list_ids <bracketed-comma-list> — print each id on its own line, or return nonzero when the field is not a
# bracketed comma-separated list of nonempty ids. A dropped, empty, doubled or unbracketed entry is rejected
# before any id is compared, so a truncated list cannot satisfy a containment by accident.
list_ids() {
  local list="$1" inner e
  case "$list" in
  '['*']')
    inner="${list#[}"
    inner="${inner%]}"
    ;;
  *) return 1 ;;
  esac
  case "$inner" in '' | ',' | ','* | *',' | *',,'*) return 1 ;; esac
  local IFS=','
  for e in $inner; do printf '%s\n' "$e"; done
}

# carriers_ok <record> — SC18-O1 as a detector: the work was spread over more than one of the *started*
# carriers (`distinctCarriers ≥ 2`) and every tid the work recorded is one of the carriers' own
# (`ranTids ⊆ carrierTids`), the same detector's `P = 1` control read exactly one carrier
# (`carrierCount1 = 1`). `chainCarriers` is bound by its own named field — so a record whose shape lost it is
# rejected — and its value is compared in no clause, the same treatment D20 gave the leftover-timer
# reading: after W18's route rebinding the count is a consequence of the scheduler's choice (a chain follows the
# worker that fires each link), so `= 1` would assert the captured route and any other value a particular
# interleaving. Every operand is read from its own named field. The record's `carriers` field (how many
# carriers the entry actually started) is
# shape-checked but is **not** asserted here: O1's red is the relation `ranTids ⊆ carrierTids`, so with the
# staged entry's `carriers = 0` the caller's tid is in `ranTids` and `carrierTids` is empty, and the red stays
# the relation rather than this count.
carriers_ok() {
  local rec="$1" p dc cc1 chain ranTids carrierTids t c found
  record_is "$rec" carriers p carrierTids ranTids distinctCarriers carrierCount1 chainCarriers parkedBefore \
    readyBefore ranTid spawnTid inWorkerTids wokeRounds ran1 ran2 parkedAfter readyAfter inFlightAfter \
    pendingHooks scaleN remaining runUs || return 1
  p="$(field p "$rec")" || return 1
  dc="$(field distinctCarriers "$rec")" || return 1
  cc1="$(field carrierCount1 "$rec")" || return 1
  chain="$(field chainCarriers "$rec")" || return 1
  ranTids="$(field ranTids "$rec")" || return 1
  carrierTids="$(field carrierTids "$rec")" || return 1
  case "$p$dc$cc1$chain" in '' | *[!0-9]*) return 1 ;; esac
  [ "$p" -ge 1 ] || return 1
  [ "$dc" -ge 2 ] || return 1
  [ "$cc1" -eq 1 ] || return 1
  local -a ran=() car=()
  mapfile -t ran < <(list_ids "$ranTids") || return 1
  mapfile -t car < <(list_ids "$carrierTids") || return 1
  [ "${#ran[@]}" -ge 1 ] || return 1
  [ "${#car[@]}" -ge 1 ] || return 1
  for t in "${ran[@]}"; do
    found=0
    for c in "${car[@]}"; do
      if [ "$c" = "$t" ]; then found=1; break; fi
    done
    [ "$found" -eq 1 ] || return 1
  done
}

# steal_ok <record> — SC18-O2 as a detector: the thief took exactly one item for the caller (`stolen = 1`)
# from the victim's ring, so the ring lost exactly one (`victimRingBefore ≥ 1`, `victimRingAfter + 1 =
# victimRingBefore`); the victim's slot read the same either side of the call (`victimSlotAfter =
# victimSlotBefore`); the thief's own slot is where it left things and the design leaves it empty
# (`thiefRingAfter = 0`, `thiefSlotAfter = -`); the same call read zero on the empty victim
# (`stolenFromEmpty = 0`, `emptyVictimRingBefore = 0`); and the slot-only victim's slot was not taken
# (`slotStolen = no`). The slot half is bound to an **occupancy** reading, not assumed: `slotVictimSlotBefore`
# is the slot-only victim's slot as the call read it, asserted `some`, so a `no` cannot pass on an empty slot
# (under a ring-only steal an empty slot yields the same `no`, which is the vacuous gap this closes). Every
# operand is read from its own named field.
steal_ok() {
  local rec="$1" vb vsb stolen va vsa sfe evb tra tsa ss svsb
  record_is "$rec" victimRingBefore victimSlotBefore stolen victimRingAfter victimSlotAfter stolenFromEmpty \
    emptyVictimRingBefore slotStolen slotVictimSlotBefore thiefRingAfter thiefSlotAfter thiefTid victimTid || return 1
  vb="$(field victimRingBefore "$rec")" || return 1
  vsb="$(field victimSlotBefore "$rec")" || return 1
  stolen="$(field stolen "$rec")" || return 1
  va="$(field victimRingAfter "$rec")" || return 1
  vsa="$(field victimSlotAfter "$rec")" || return 1
  sfe="$(field stolenFromEmpty "$rec")" || return 1
  evb="$(field emptyVictimRingBefore "$rec")" || return 1
  tra="$(field thiefRingAfter "$rec")" || return 1
  tsa="$(field thiefSlotAfter "$rec")" || return 1
  ss="$(field slotStolen "$rec")" || return 1
  svsb="$(field slotVictimSlotBefore "$rec")" || return 1
  case "$vb$stolen$va$sfe$evb$tra" in '' | *[!0-9]*) return 1 ;; esac
  [ "$vb" -ge 1 ] || return 1
  [ "$stolen" -eq 1 ] || return 1
  [ "$va" -eq "$((vb - 1))" ] || return 1
  [ "$sfe" -eq 0 ] || return 1
  [ "$evb" -eq 0 ] || return 1
  [ "$tra" -eq 0 ] || return 1
  [ "$vsa" = "$vsb" ] || return 1
  [ "$tsa" = "-" ] || return 1
  [ "$ss" = "no" ] || return 1
  [ "$svsb" = "some" ] || return 1
}

# wake_ok <record> <bound> — SC18-O3 as a detector: every carrier was parked with nothing ready when the
# foreign push arrived (`parkedBefore = p`, `readyBefore = 0`); the pushed work ran on a carrier, not on the
# thread that spawned it (`ranTid ≠ spawnTid`, `inWorkerTids = yes`); the wake arrived inside the bound
# (`wokeRounds < bound`, where `bound` is this detector's second argument — the bound the mode printed, not a
# literal, so a run at another bound does not silently pass) and the same protocol woke twice (`ran1 = yes`,
# `ran2 = yes`); the drain left nothing held or outstanding (`inFlightAfter = 0`, `pendingHooks = 0`); and the
# scale arm completed at `scaleN = 100000` (`remaining = 0`). Every operand is read from its own named field.
wake_ok() {
  local rec="$1" bound="$2" p pb rb ranTid spawnTid iw wr ran1 ran2 ifa pend sn rem
  record_is "$rec" carriers p carrierTids ranTids distinctCarriers carrierCount1 chainCarriers parkedBefore \
    readyBefore ranTid spawnTid inWorkerTids wokeRounds ran1 ran2 parkedAfter readyAfter inFlightAfter \
    pendingHooks scaleN remaining runUs || return 1
  case "$bound" in '' | *[!0-9]*) return 1 ;; esac
  p="$(field p "$rec")" || return 1
  pb="$(field parkedBefore "$rec")" || return 1
  rb="$(field readyBefore "$rec")" || return 1
  ranTid="$(field ranTid "$rec")" || return 1
  spawnTid="$(field spawnTid "$rec")" || return 1
  iw="$(field inWorkerTids "$rec")" || return 1
  wr="$(field wokeRounds "$rec")" || return 1
  ran1="$(field ran1 "$rec")" || return 1
  ran2="$(field ran2 "$rec")" || return 1
  ifa="$(field inFlightAfter "$rec")" || return 1
  pend="$(field pendingHooks "$rec")" || return 1
  sn="$(field scaleN "$rec")" || return 1
  rem="$(field remaining "$rec")" || return 1
  case "$p$pb$rb$wr$ifa$pend$sn$rem" in '' | *[!0-9]*) return 1 ;; esac
  [ "$pb" -eq "$p" ] || return 1
  [ "$rb" -eq 0 ] || return 1
  [ "$ranTid" != "$spawnTid" ] || return 1
  [ "$iw" = "yes" ] || return 1
  [ "$wr" -lt "$bound" ] || return 1
  [ "$ran1" = "yes" ] || return 1
  [ "$ran2" = "yes" ] || return 1
  [ "$ifa" -eq 0 ] || return 1
  [ "$pend" -eq 0 ] || return 1
  [ "$sn" -eq 100000 ] || return 1
  [ "$rem" -eq 0 ] || return 1
}

check_sc18() {
  local out status v ctl carriers steal sendctl round
  local carriersStart p ranTids carrierTids distinctCarriers carrierCount1 chainCarriers parkedBefore readyBefore
  local ranTid spawnTid inWorkerTids wokeRounds ran1 ran2 parkedAfter readyAfter inFlightAfter pendingHooks
  local scaleN remaining
  local victimRingBefore victimSlotBefore stolen victimRingAfter victimSlotAfter stolenFromEmpty
  local emptyVictimRingBefore slotStolen thiefRingAfter thiefSlotAfter thiefTid victimTid
  local marked unmarkedPushes
  local o1bad o2bad o3bad
  local cfg bound
  local -a records=()
  # The mode's own self-check exercises three near-miss variants now that the crossed-chain record is an
  # acceptance: the calling thread, clause two's batch, and the slot-cleared record.
  local variant_count=3

  # The invocation runs first, so the detectors' exercises below read the bound the mode printed rather than a
  # literal: the bound lives in the mode's own configuration line, and a wake detector comparing `wokeRounds`
  # against a constant would silently pass a run made at another bound.
  #
  # The scale arm's cost is the shared cell's contention (record §4.7), so this scenario's watchdog is raised
  # to a stated value rather than left at the default: a bound the requirement itself exceeds is a setup
  # error waiting to happen, and the default 300s does not cover a run whose push stage alone is minutes.
  watchdog_seconds=1200
  out="$(bounded lake exe controls --runtime-carriers)"
  status=$?
  check_status SC18 "$status" "lake exe controls --runtime-carriers"
  require_header "$out"
  cfg="$(grep '^carrierscfg|' <<<"$out" | head -1)"
  [ -n "$cfg" ] ||
    setup_error "SC18: the configuration record is missing" "no carrierscfg record in the invocation"
  bound_field bound bound "${cfg#carrierscfg|}" "SC18 config"

  # The detectors' own control, from the record syntax and the expectation alone: each must accept a
  # well-formed record and reject the near miss its clause would produce on the staged tree — the work on
  # the calling thread, a thief that kept a batch, and a slot-cleared victim. A well-formed record carrying
  # `chainCarriers = 2` is an *acceptance* control rather than a near miss: after W18's route rebinding a
  # chain follows the worker that fires each link, so a crossing is the correct reading, and the field is
  # compared in no clause. The near misses are written here rather than taken from the mode, because the
  # detectors' contract is shaped by the record syntax and the expectation.
  carriers_ok 'carriers=4|p=4|carrierTids=[10,11,12,13]|ranTids=[10,11]|distinctCarriers=2|carrierCount1=1|chainCarriers=1|parkedBefore=4|readyBefore=0|ranTid=10|spawnTid=9|inWorkerTids=yes|wokeRounds=3|ran1=yes|ran2=yes|parkedAfter=0|readyAfter=0|inFlightAfter=0|pendingHooks=0|scaleN=100000|remaining=0|runUs=1' ||
    setup_error "SC18: the carrier detector rejected a well-formed record" \
      "the detectors' own control, not the SC18 Then"
  carriers_ok 'carriers=4|p=4|carrierTids=[10,11,12,13]|ranTids=[10,11]|distinctCarriers=2|carrierCount1=1|chainCarriers=2|parkedBefore=4|readyBefore=0|ranTid=10|spawnTid=9|inWorkerTids=yes|wokeRounds=3|ran1=yes|ran2=yes|parkedAfter=0|readyAfter=0|inFlightAfter=0|pendingHooks=0|scaleN=100000|remaining=0|runUs=1' ||
    setup_error "SC18: the carrier detector rejected a well-formed record carrying chainCarriers = 2" \
      "the detectors' own control, not the SC18 Then"
  steal_ok 'victimRingBefore=200|victimSlotBefore=-|stolen=1|victimRingAfter=199|victimSlotAfter=-|stolenFromEmpty=0|emptyVictimRingBefore=0|slotStolen=no|slotVictimSlotBefore=some|thiefRingAfter=0|thiefSlotAfter=-|thiefTid=9|victimTid=9' ||
    setup_error "SC18: the steal detector rejected a well-formed record" \
      "the detectors' own control, not the SC18 Then"
  wake_ok 'carriers=4|p=4|carrierTids=[10,11,12,13]|ranTids=[10,11]|distinctCarriers=2|carrierCount1=1|chainCarriers=1|parkedBefore=4|readyBefore=0|ranTid=10|spawnTid=9|inWorkerTids=yes|wokeRounds=3|ran1=yes|ran2=yes|parkedAfter=0|readyAfter=0|inFlightAfter=0|pendingHooks=0|scaleN=100000|remaining=0|runUs=1' "$bound" ||
    setup_error "SC18: the wake detector rejected a well-formed record" \
      "the detectors' own control, not the SC18 Then"
  if wake_ok 'carriers=4|p=4|carrierTids=[10,11,12,13]|ranTids=[10,11]|distinctCarriers=2|carrierCount1=1|chainCarriers=1|parkedBefore=4|readyBefore=0|ranTid=9|spawnTid=9|inWorkerTids=yes|wokeRounds=3|ran1=yes|ran2=yes|parkedAfter=0|readyAfter=0|inFlightAfter=0|pendingHooks=0|scaleN=100000|remaining=0|runUs=1' "$bound"; then
    setup_error "SC18: the wake detector accepted a near miss" \
      "record: [the work ran on the thread that spawned it]" \
      "the detectors' own control, not the SC18 Then"
  fi
  if steal_ok 'victimRingBefore=200|victimSlotBefore=-|stolen=1|victimRingAfter=198|victimSlotAfter=-|stolenFromEmpty=0|emptyVictimRingBefore=0|slotStolen=no|slotVictimSlotBefore=some|thiefRingAfter=0|thiefSlotAfter=some|thiefTid=9|victimTid=9'; then
    setup_error "SC18: the steal detector accepted a near miss — the clause-two batch record" \
      "record: [a thief that took two from the ring]" \
      "the detectors' own control, not the SC18 Then"
  fi
  if steal_ok 'victimRingBefore=200|victimSlotBefore=-|stolen=1|victimRingAfter=199|victimSlotAfter=-|stolenFromEmpty=0|emptyVictimRingBefore=0|slotStolen=yes|slotVictimSlotBefore=some|thiefRingAfter=0|thiefSlotAfter=-|thiefTid=9|victimTid=9'; then
    setup_error "SC18: the steal detector accepted a near miss — the slot-cleared record" \
      "record: [the slot-only victim's slot was taken]" \
      "the detectors' own control, not the SC18 Then"
  fi
  printf 'SC18 control: accepted a well-formed record carrying chainCarriers = 2; rejected the work on the calling thread, a thief that kept a batch, and a slot-cleared victim\n'

  mapfile -t records < <(grep '^carriers|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC18 Then: the carrier behaviour not observed exactly once" \
      "expected exactly one carriers| record, saw ${#records[@]}"
  carriers="${records[0]}"
  mapfile -t records < <(grep '^steal|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC18 Then: the steal behaviour not observed exactly once" \
      "expected exactly one steal| record, saw ${#records[@]}"
  steal="${records[0]}"
  sendctl="$(grep '^sendctl|' <<<"$out" | head -1)"
  [ -n "$sendctl" ] ||
    setup_error "SC18: the send-marker record is missing" "no sendctl record in the invocation"
  ctl="$(grep '^carriersctl|' <<<"$out" | head -1)"
  [ -n "$ctl" ] ||
    setup_error "SC18: the checker controls are missing" "no carriersctl record in the invocation"

  record_is "${carriers#carriers|}" carriers p carrierTids ranTids distinctCarriers carrierCount1 chainCarriers \
    parkedBefore readyBefore ranTid spawnTid inWorkerTids wokeRounds ran1 ran2 parkedAfter readyAfter \
    inFlightAfter pendingHooks scaleN remaining runUs ||
    fail "SC18 Then: the carrier behaviour not observed exactly once" \
      "the record is not exactly carriers/p/carrierTids/ranTids/distinctCarriers/carrierCount1/chainCarriers/parkedBefore/readyBefore/ranTid/spawnTid/inWorkerTids/wokeRounds/ran1/ran2/parkedAfter/readyAfter/inFlightAfter/pendingHooks/scaleN/remaining/runUs with nonempty values: [$carriers]"
  record_is "${steal#steal|}" victimRingBefore victimSlotBefore stolen victimRingAfter victimSlotAfter \
    stolenFromEmpty emptyVictimRingBefore slotStolen slotVictimSlotBefore thiefRingAfter thiefSlotAfter thiefTid victimTid ||
    fail "SC18 Then: the steal behaviour not observed exactly once" \
      "the record is not exactly victimRingBefore/victimSlotBefore/stolen/victimRingAfter/victimSlotAfter/stolenFromEmpty/emptyVictimRingBefore/slotStolen/slotVictimSlotBefore/thiefRingAfter/thiefSlotAfter/thiefTid/victimTid with nonempty values: [$steal]"

  # The checker control and the send-marker readings are fixture facts, checked strictly separately from the
  # Then: a near miss a detector accepts, or a nonzero unmarked-push count, is a fixture defect.
  record_is "${ctl#carriersctl|}" accepted rejected variants ||
    setup_error "SC18: the checker-control record is not the expected shape" "control: [$ctl]"
  bound_field v accepted "$ctl" "SC18 control"
  [ "$v" = "yes" ] ||
    setup_error "SC18: the checker did not accept the well-formed records" "accepted=$v"
  bound_field v rejected "$ctl" "SC18 control"
  [ "$v" = "yes" ] ||
    setup_error "SC18: the checker did not reject every near miss" "rejected=$v"
  bound_field v variants "$ctl" "SC18 control"
  [ "$v" -eq "$variant_count" ] ||
    setup_error "SC18: the checker did not test every variant" "variants=$v expected=$variant_count"
  bound_field unmarkedPushes unmarkedPushes "$sendctl" "SC18 control"
  [ "$unmarkedPushes" -eq 0 ] ||
    setup_error "SC18: a queue push did not go through the marker" "unmarkedPushes=$unmarkedPushes"

  bound_field carriersStart carriers "$carriers" "SC18 Then"
  bound_field p p "$carriers" "SC18 Then"
  bound_field ranTids ranTids "$carriers" "SC18 Then"
  bound_field carrierTids carrierTids "$carriers" "SC18 Then"
  bound_field distinctCarriers distinctCarriers "$carriers" "SC18 Then"
  bound_field carrierCount1 carrierCount1 "$carriers" "SC18 Then"
  bound_field chainCarriers chainCarriers "$carriers" "SC18 Then"
  bound_field parkedBefore parkedBefore "$carriers" "SC18 Then"
  bound_field readyBefore readyBefore "$carriers" "SC18 Then"
  bound_field ranTid ranTid "$carriers" "SC18 Then"
  bound_field spawnTid spawnTid "$carriers" "SC18 Then"
  bound_field inWorkerTids inWorkerTids "$carriers" "SC18 Then"
  bound_field wokeRounds wokeRounds "$carriers" "SC18 Then"
  bound_field ran1 ran1 "$carriers" "SC18 Then"
  bound_field ran2 ran2 "$carriers" "SC18 Then"
  bound_field inFlightAfter inFlightAfter "$carriers" "SC18 Then"
  bound_field pendingHooks pendingHooks "$carriers" "SC18 Then"
  bound_field scaleN scaleN "$carriers" "SC18 Then"
  bound_field remaining remaining "$carriers" "SC18 Then"
  bound_field victimRingBefore victimRingBefore "$steal" "SC18 Then"
  bound_field victimSlotBefore victimSlotBefore "$steal" "SC18 Then"
  bound_field stolen stolen "$steal" "SC18 Then"
  bound_field victimRingAfter victimRingAfter "$steal" "SC18 Then"
  bound_field victimSlotAfter victimSlotAfter "$steal" "SC18 Then"
  bound_field stolenFromEmpty stolenFromEmpty "$steal" "SC18 Then"
  bound_field emptyVictimRingBefore emptyVictimRingBefore "$steal" "SC18 Then"
  bound_field slotStolen slotStolen "$steal" "SC18 Then"
  bound_field slotVictimSlotBefore slotVictimSlotBefore "$steal" "SC18 Then"
  bound_field thiefRingAfter thiefRingAfter "$steal" "SC18 Then"
  bound_field thiefSlotAfter thiefSlotAfter "$steal" "SC18 Then"

  # The three clauses are evaluated on their own named fields, in clause order, and every one is evaluated so
  # the ones that hold are observed to hold. The staged tree fails O1 and O2 (record §7) — clause three has no
  # staged red, because the parked-accounting cut is withdrawn and `parkedBefore = p` holds on both trees — so
  # each failing clause's own assertion is printed, in order, before the check exits.
  o1bad=0 o2bad=0 o3bad=0
  carriers_ok "${carriers#carriers|}" || o1bad=1
  steal_ok "${steal#steal|}" || o2bad=1
  wake_ok "${carriers#carriers|}" "$bound" || o3bad=1
  local -a then_lines=()
  [ "$o1bad" -eq 0 ] ||
    then_lines+=("SC18 Then: the work did not run on more than one carrier
  observed: p=$p carriers=$carriersStart carrierCount1=$carrierCount1 distinctCarriers=$distinctCarriers spawnTid=$spawnTid ranTids=$ranTids carrierTids=$carrierTids")
  [ "$o2bad" -eq 0 ] ||
    then_lines+=("SC18 Then: a thief took more than one element from the victim's ring
  observed: victimRingBefore=$victimRingBefore victimRingAfter=$victimRingAfter victimSlotBefore=$victimSlotBefore victimSlotAfter=$victimSlotAfter slotStolen=$slotStolen slotVictimSlotBefore=$slotVictimSlotBefore stolen=$stolen thiefSlotAfter=$thiefSlotAfter stolenFromEmpty=$stolenFromEmpty emptyVictimRingBefore=$emptyVictimRingBefore thiefRingAfter=$thiefRingAfter")
  [ "$o3bad" -eq 0 ] ||
    then_lines+=("SC18 Then: not every carrier was parked when the push arrived
  observed: p=$p parkedBefore=$parkedBefore readyBefore=$readyBefore ranTid=$ranTid inWorkerTids=$inWorkerTids wokeRounds=$wokeRounds ran1=$ran1 ran2=$ran2 inFlightAfter=$inFlightAfter pendingHooks=$pendingHooks spawnTid=$spawnTid bound=$bound scaleN=$scaleN remaining=$remaining")
  if [ "${#then_lines[@]}" -ne 0 ]; then
    local line
    for line in "${then_lines[@]}"; do printf '%s\n' "$line" >&2; done
    exit 1
  fi

  printf 'SC18 ok: carriers=%s distinctCarriers=%s carrierCount1=%s chainCarriers=%s | victimRingBefore=%s victimRingAfter=%s stolen=%s slotStolen=%s thiefSlotAfter=%s | parkedBefore=%s readyBefore=%s ranTid=%s spawnedTid=%s inFlightAfter=%s remaining=%s\n' \
    "$carriersStart" "$distinctCarriers" "$carrierCount1" "$chainCarriers" "$victimRingBefore" "$victimRingAfter" "$stolen" \
    "$slotStolen" "$thiefSlotAfter" "$parkedBefore" "$readyBefore" "$ranTid" "$spawnTid" "$inFlightAfter" "$remaining"
}

# --- the LIFO-turns expectation the SC21 check reads, derived from the pool model ————————————————————————
# Every shape here is the model's, not an invocation's. The mode `--executor-lifo-turns` keeps one chain in
# worker 0's LIFO slot: the root is locally spawned, and every take that returned a chain link is continued
# by locally spawning that link's successor before the next decision, so the slot is re-filled before every
# decision; one marker is submitted to the ring before the chain starts, so the allowance's first flush has
# something of the ring's to serve.
#
# `cap` is `Pool.lifoCap`'s default, 3 (`LeanIn/Model/Pool.lean:63`), and `Model.Pool.take` polls the LIFO
# slot while the allowance lasts and clears a still-occupied slot once it is spent (`:127-149`). The refresh
# the bound's repair folds into the decision — `Model.Pool.tick`, taken whenever the decision was not the
# slot's (`Multi.tick`, `LeanIn/Model/Multi.lean:496`) — is what makes the allowance count *consecutive*
# slot polls. Composed in the order `Multi.takeStep_returns_if_present` names them (`:1193-1204`), the
# decisions are:
#
#   decision 0 .. cap-1     `slot`    — the allowance is unspent: the slot serves the chain's first `cap`
#                                       links
#   decision cap            `flushed` — the allowance is spent with a link in the slot, so the decision
#                                       clears it for the shared list and serves the ring, which holds the
#                                       marker
#   decision cap+1          `queue`   — the shared list serves the link the flush cleared, which is why the
#                                       slot is empty at this decision and `observed` reads `-`
#   then, repeated          `slot` cap times, `flushed`
#
# Every decision serves exactly one item, so the run records `links + 1` decisions: the chain's `links` links
# and the marker, each exactly once. Each `cap + 1` links of the chain past the first block cost one flush,
# so the flush count is `⌈(links - cap) / (cap + 1)⌉`, which for this derivation is the same integer as
# `links / (cap + 1)`: it is computed here from the record's own `cap` and `links`, never typed.
#
# The delivered order is the model's too — the chain's links in order with the marker at index `cap`, where
# the flush served it — and `observed` is the chain's links in order with `-` at index `cap + 1`, the one
# decision that finds the slot emptied by the flush and not yet re-filled, because the mode re-fills the slot
# only with a delivered link's successor and the marker is not a link.
#
# The mode's own identities are its stated chain and its stated submission: `first` 400, `marker` 300 and
# `links` 12, with `pushed = links + 1` because the mode submits the marker and locally spawns the chain's
# root and every successor. `links` is read back from the record and checked against these values by the
# check, so a run with another chain is the clause's own failure rather than a silent pass.
sc21_expectation() {
  local i k
  sc21_cap=3
  sc21_links=12
  sc21_first=400
  sc21_marker=300
  sc21_pushed=$((sc21_links + 1))
  # ⌈(links - cap) / (cap + 1)⌉, an integer ceiling written out: `cap + 1` is one block of `cap` slot serves
  # and the flush that follows them, and the chain's first block is the one the marker is served in.
  sc21_flushes=$(( (sc21_links - sc21_cap + (sc21_cap + 1) - 1) / (sc21_cap + 1) ))
  sc21_served=()
  for ((i = 0; i < sc21_cap; i++)); do sc21_served+=(slot); done
  sc21_served+=(flushed queue)
  for ((k = 1; k < sc21_flushes; k++)); do
    for ((i = 0; i < sc21_cap; i++)); do sc21_served+=(slot); done
    sc21_served+=(flushed)
  done
  sc21_observed=()
  sc21_delivered=()
  for ((i = 0; i < sc21_links; i++)); do
    [ "$i" -eq "$sc21_cap" ] && sc21_delivered+=("$sc21_marker")
    [ "$i" -eq "$((sc21_cap + 1))" ] && sc21_observed+=(-)
    sc21_delivered+=("$((sc21_first + i))")
    sc21_observed+=("$((sc21_first + i))")
  done
  [ "${#sc21_served[@]}" -eq "$((sc21_links + 1))" ] && [ "${#sc21_observed[@]}" -eq "$((sc21_links + 1))" ] ||
    setup_error "the SC21 expectation is not the modelled run's length" \
      "served=${#sc21_served[@]} observed=${#sc21_observed[@]} links=$sc21_links" \
      "a fixture defect, not the SC21 Then"
}

# sc21_list <bracketed field> — the field's entries, one per line. Exits nonzero when the field is not a
# bracketed comma-separated list or carries an empty entry, so a dropped, doubled or edge separator is
# rejected before any entry is compared — the shape `id_sequence_is` and `id_multiset_is` read their own
# fields with.
sc21_list() {
  local list="$1" inner e
  case "$list" in
  '['*']')
    inner="${list#"["}"
    inner="${inner%"]"}"
    ;;
  *) return 1 ;;
  esac
  case "$inner" in '' | ',' | ','* | *',' | *',,'*) return 1 ;; esac
  local IFS=','
  for e in $inner; do printf '%s\n' "$e"; done
}

# sc21_cap_ok <served> <observed> — SC21 clause one: **the cap bites.** Every maximal run of consecutive
# `slot` decisions is exactly the record's `cap` long and is immediately followed by a `flushed`, a `queue`
# never interrupts a run, and the sequence ends on a flush rather than on a run of polls. Every `flushed`
# decision also reports, in `observed`, the occupant it cleared: a chain identity, never `-` (which is the
# record's spelling of an empty slot, and an empty slot is a `queue` decision rather than a flush) and never
# the ring's marker, which lives in the ring and not in the slot.
sc21_cap_ok() {
  local served="$1" observed="$2" sv_out obs_out
  local -a sv obs
  sv_out="$(sc21_list "$served")" || return 1
  mapfile -t sv <<<"$sv_out"
  obs_out="$(sc21_list "$observed")" || return 1
  mapfile -t obs <<<"$obs_out"
  [ "${#sv[@]}" -gt 0 ] || return 1
  [ "${#sv[@]}" -eq "${#obs[@]}" ] || return 1
  local i v run=0
  for ((i = 0; i < ${#sv[@]}; i++)); do
    v="${sv[$i]}"
    case "$v" in
    slot)
      run=$((run + 1))
      continue
      ;;
    flushed)
      [ "$run" -eq "$sc21_cap" ] || return 1
      run=0
      case "${obs[$i]}" in '' | *[!0-9]*) return 1 ;; esac
      [ "${obs[$i]}" -ge "$sc21_first" ] || return 1
      [ "${obs[$i]}" -lt "$((sc21_first + sc21_links))" ] || return 1
      ;;
    queue) [ "$run" -eq 0 ] || return 1 ;;
    *) return 1 ;;
    esac
  done
  [ "$run" -eq 0 ]
}

# sc21_refresh_ok <served> <observed> — SC21 clause two: **the allowance is refreshed by any decision that
# was not a slot serve.** After a `flushed`, the next decision that finds the slot occupied is a `slot`, not
# a second flush of the same spent allowance. The slot's occupancy at each decision is the record's own
# `observed`, so the relation is read from two named fields and not from a schedule the check assumes. This
# is the conjunct that tells the repaired schedule from both spellings production has today: the driver's,
# where the allowance is never refreshed inside the take and the flush repeats, and the carrier's, where it
# is refreshed inside every take and no flush ever happens.
sc21_refresh_ok() {
  local served="$1" observed="$2" sv_out obs_out
  local -a sv obs
  sv_out="$(sc21_list "$served")" || return 1
  mapfile -t sv <<<"$sv_out"
  obs_out="$(sc21_list "$observed")" || return 1
  mapfile -t obs <<<"$obs_out"
  [ "${#sv[@]}" -eq "${#obs[@]}" ] || return 1
  local i j
  for ((i = 0; i < ${#sv[@]}; i++)); do
    [ "${sv[$i]}" = "flushed" ] || continue
    for ((j = i + 1; j < ${#sv[@]}; j++)); do
      [ "${obs[$j]}" = "-" ] && continue
      [ "${sv[$j]}" = "slot" ] || return 1
      break
    done
  done
  return 0
}

# sc21_move_ok <delivered> — SC21 clause three, first half: **the flush is a move, not a loss.** `delivered`
# is read as a multiset, and must be exactly the chain's `links` links and the marker, each once: the link a
# flush cleared is delivered — by that decision or by the shared list's next one — so a flush that dropped it,
# or a run that served one identity twice, fails here.
sc21_move_ok() {
  local delivered="$1" i
  local -a want=()
  for ((i = 0; i < sc21_links; i++)); do want+=("$((sc21_first + i))"); done
  want+=("$sc21_marker")
  id_multiset_is "$delivered" "${want[@]}"
}

# sc21_accounting_ok <flushes> <held> <taken> <pendingAfter> — SC21 clause three, second half: the flush
# count is the derived one, one flush per `cap + 1` links, and the composition's own accounting is intact —
# nothing held and nothing left in the shared list once the chain has run, with the mode's `links + 1`
# submissions held or taken. A run that cleared a spent slot more often than the bound allows, or that left
# the cleared link behind in the shared list, fails here.
sc21_accounting_ok() {
  local flushes="$1" held="$2" taken="$3" pending="$4" v
  for v in "$flushes" "$held" "$taken" "$pending"; do
    case "$v" in '' | *[!0-9]*) return 1 ;; esac
  done
  [ "$flushes" -eq "$sc21_flushes" ] || return 1
  [ "$held" -eq 0 ] || return 1
  [ "$pending" -eq 0 ] || return 1
  [ "$((held + taken))" -eq "$sc21_pushed" ]
}

# sc21_ring_ok <served> <delivered> — SC21 clause four: **the flush serves the ring.** The marker submitted
# before the chain started is served at index `cap` — the first flush — and the decision that reads `flushed`
# there is the one that served it, so it is the allowance's clear that put the ring's own item on the wire
# rather than a decision the chain's own links would have taken anyway.
sc21_ring_ok() {
  local served="$1" delivered="$2" sv_out dl_out
  local -a sv dl
  sv_out="$(sc21_list "$served")" || return 1
  mapfile -t sv <<<"$sv_out"
  dl_out="$(sc21_list "$delivered")" || return 1
  mapfile -t dl <<<"$dl_out"
  [ "${#sv[@]}" -eq "${#dl[@]}" ] || return 1
  [ "${dl[$sc21_cap]:-}" = "$sc21_marker" ] || return 1
  [ "${sv[$sc21_cap]:-}" = "flushed" ]
}

# sc21_ok <record> — SC21's four clauses as one detector, so the near-miss controls below exercise the same
# assertions the check reads rather than lookalikes: the cap bites, the allowance is refreshed, the flush is
# a move and the flush serves the ring. Every operand is read out of this record's own named field.
sc21_ok() {
  local rec="$1" sv obs dl fl hd tk pa
  sv="$(field served "$rec")" || return 1
  obs="$(field observed "$rec")" || return 1
  dl="$(field delivered "$rec")" || return 1
  fl="$(field flushes "$rec")" || return 1
  hd="$(field held "$rec")" || return 1
  tk="$(field taken "$rec")" || return 1
  pa="$(field pendingAfter "$rec")" || return 1
  sc21_cap_ok "$sv" "$obs" || return 1
  sc21_refresh_ok "$sv" "$obs" || return 1
  sc21_move_ok "$dl" || return 1
  sc21_accounting_ok "$fl" "$hd" "$tk" "$pa" || return 1
  sc21_ring_ok "$sv" "$dl"
}

# sc21_record <served> <observed> <delivered> <flushes> <held> <taken> <pendingAfter> — a `lifoturn|` record
# in the mode's own field order, built from the expectation's values (and, for a control, from one field's near
# miss), so every control record is written from the record syntax and the expectation alone.
sc21_record() {
  printf 'lifoturn|cap=%s|links=%s|served=%s|observed=%s|delivered=%s|flushes=%s|held=%s|taken=%s|pendingAfter=%s|runUs=1' \
    "$sc21_cap" "$sc21_links" "$1" "$2" "$3" "$4" "$5" "$6" "$7"
}

# --- the LIFO-turns detectors' own control, run inside the SC21 invocation ————————————————————————————————
# The bound's clause is only as strong as the five detectors it is read through, so they are exercised here
# on the expectation they were built from and on the near misses they must reject. The first two are the two
# schedules production has today, both derived by driving the model with that schedule: the **driver's**
# spelling, whose allowance is never refreshed inside the take, so every decision after the cap clears a slot
# again and the flush repeats; and the **carrier's**, which refreshes inside every take, so the slot serves
# the whole chain and no flush ever happens. Then a fourth poll in place of the flush, a flush that found the
# slot empty, a flush whose cleared link is missing from `delivered`, a marker served by a decision that was
# not the flush's, and one flush more than the chain's length allows. Every near miss is built from the record
# syntax and the expectation alone, never from the executable's receipts, and a control that does not hold is
# a fixture defect reported as a setup error, separately from the SC21 Then.
check_lifo_turns_detector() {
  local expected driver_flushes=0 i v
  local -a names=() near=()
  local -a driver_served=() carrier_served=() carrier_observed=() carrier_delivered=()
  local -a fourth=() empty_slot=() dropped=() reshuffled=()

  expected="$(sc21_record "$(bracketed "${sc21_served[@]}")" "$(bracketed "${sc21_observed[@]}")" \
    "$(bracketed "${sc21_delivered[@]}")" "$sc21_flushes" 0 "$sc21_pushed" 0)"
  sc21_ok "$expected" ||
    setup_error "SC21: the LIFO-turns detector rejected the derived bounded sequence it must accept" \
      "record: [$expected]" \
      "the detectors' own control, not the SC21 Then"
  printf 'SC21 control: accepted the derived %d-decision bounded sequence served=%s\n' \
    "${#sc21_served[@]}" "$(bracketed "${sc21_served[@]}")"

  # The driver's spelling: the first block's decisions are the model's, and every decision after them clears
  # the spent allowance again because nothing refreshed it.
  driver_served=("${sc21_served[@]:0:$((sc21_cap + 2))}")
  for ((i = 0; i < ${#sc21_served[@]} - sc21_cap - 2; i++)); do driver_served+=(flushed); done
  for v in "${driver_served[@]}"; do
    if [ "$v" = "flushed" ]; then driver_flushes=$((driver_flushes + 1)); fi
  done
  names+=("the pre-fix driver spelling, whose flush repeats because the allowance is never refreshed")
  near+=("$(sc21_record "$(bracketed "${driver_served[@]}")" "$(bracketed "${sc21_observed[@]}")" \
    "$(bracketed "${sc21_delivered[@]}")" "$driver_flushes" 0 "$sc21_pushed" 0)")

  # The carrier's spelling: the allowance is refreshed inside every take, so the slot serves the whole chain
  # and the marker is served last, by the shared list, with no flush at all.
  for ((i = 0; i < sc21_links; i++)); do
    carrier_served+=(slot)
    carrier_observed+=("$((sc21_first + i))")
    carrier_delivered+=("$((sc21_first + i))")
  done
  carrier_served+=(queue)
  carrier_observed+=(-)
  carrier_delivered+=("$sc21_marker")
  names+=("the pre-fix carrier spelling, which refreshes inside every take and never flushes")
  near+=("$(sc21_record "$(bracketed "${carrier_served[@]}")" "$(bracketed "${carrier_observed[@]}")" \
    "$(bracketed "${carrier_delivered[@]}")" 0 0 "$sc21_pushed" 0)")

  fourth=("${sc21_served[@]}")
  fourth[sc21_cap]=slot
  names+=("a fourth slot poll in place of the flush")
  near+=("$(sc21_record "$(bracketed "${fourth[@]}")" "$(bracketed "${sc21_observed[@]}")" \
    "$(bracketed "${sc21_delivered[@]}")" "$sc21_flushes" 0 "$sc21_pushed" 0)")

  empty_slot=("${sc21_observed[@]}")
  empty_slot[sc21_cap]='-'
  names+=("a flush that reports an empty slot rather than the occupant it cleared")
  near+=("$(sc21_record "$(bracketed "${sc21_served[@]}")" "$(bracketed "${empty_slot[@]}")" \
    "$(bracketed "${sc21_delivered[@]}")" "$sc21_flushes" 0 "$sc21_pushed" 0)")

  dropped=("${sc21_delivered[@]}")
  dropped[$((sc21_cap + 1))]="$sc21_marker"
  names+=("a flush whose cleared link is missing from delivered, the marker served twice instead")
  near+=("$(sc21_record "$(bracketed "${sc21_served[@]}")" "$(bracketed "${sc21_observed[@]}")" \
    "$(bracketed "${dropped[@]}")" "$sc21_flushes" 0 "$sc21_pushed" 0)")

  reshuffled=("${sc21_delivered[@]}")
  reshuffled[0]="${sc21_delivered[$sc21_cap]}"
  reshuffled[sc21_cap]="${sc21_delivered[0]}"
  names+=("the ring's marker served by a decision that is not the flush's")
  near+=("$(sc21_record "$(bracketed "${sc21_served[@]}")" "$(bracketed "${sc21_observed[@]}")" \
    "$(bracketed "${reshuffled[@]}")" "$sc21_flushes" 0 "$sc21_pushed" 0)")

  names+=("one flush more than the chain's length allows")
  near+=("$(sc21_record "$(bracketed "${sc21_served[@]}")" "$(bracketed "${sc21_observed[@]}")" \
    "$(bracketed "${sc21_delivered[@]}")" "$((sc21_flushes + 1))" 0 "$sc21_pushed" 0)")

  for i in "${!near[@]}"; do
    if sc21_ok "${near[$i]}"; then
      setup_error "SC21: the LIFO-turns detector accepted a near miss it must reject: ${names[$i]}" \
        "record: [${near[$i]}]" \
        "the detectors' own control, not the SC21 Then"
    fi
    printf 'SC21 control: rejected %s\n' "${names[$i]}"
  done
}

# --- SC21 — a chain that keeps the LIFO slot occupied is interrupted at the allowance, and the allowance is
# refreshed by the next decision that is not a slot serve ————————————————————————————————————————————————————
check_sc21() {
  local out status line
  local cap links served observed delivered flushes held taken pending_after run_us l
  local -a records=()
  local -a then_lines=()

  sc21_expectation
  check_lifo_turns_detector

  out="$(bounded lake exe controls --executor-lifo-turns)"
  status=$?
  check_status SC21 "$status" "lake exe controls --executor-lifo-turns"
  require_header "$out"

  mapfile -t records < <(grep '^lifoturn|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC21 Then: the LIFO slot's turns not observed exactly once" \
      "expected exactly one lifoturn| record, saw ${#records[@]}"
  line="${records[0]}"

  record_is "${line#lifoturn|}" cap links served observed delivered flushes held taken pendingAfter runUs ||
    fail "SC21 Then: the LIFO slot's turns not observed exactly once" \
      "the record is not exactly cap/links/served/observed/delivered/flushes/held/taken/pendingAfter/runUs with nonempty values: [$line]"

  bound_field cap cap "$line" "SC21 Then"
  bound_field links links "$line" "SC21 Then"
  bound_field served served "$line" "SC21 Then"
  bound_field observed observed "$line" "SC21 Then"
  bound_field delivered delivered "$line" "SC21 Then"
  bound_field flushes flushes "$line" "SC21 Then"
  bound_field held held "$line" "SC21 Then"
  bound_field taken taken "$line" "SC21 Then"
  bound_field pending_after pendingAfter "$line" "SC21 Then"
  bound_field run_us runUs "$line" "SC21 Then"

  # The mode's own stated reads, and the premise the clause is stated for: another allowance or another chain
  # length is this clause's own failure rather than a silent pass, and a chain shorter than two blocks could
  # not have been interrupted twice.
  [ "$cap" = "$sc21_cap" ] ||
    then_lines+=("SC21 Then: the run's allowance is not the mode's stated $sc21_cap
  observed: cap=$cap")
  [ "$links" = "$sc21_links" ] ||
    then_lines+=("SC21 Then: the run's chain is not the mode's stated $sc21_links links
  observed: links=$links")
  [ "$links" -gt "$((2 * (cap + 1)))" ] ||
    then_lines+=("SC21 Then: the chain is too short for the bound to bite twice
  observed: links=$links cap=$cap")

  # Clause one — the cap bites. Clause two — the allowance is refreshed by a decision that was not a slot
  # serve. Clause three, first half — the flush is a move, not a loss; second half — the flush count is the
  # derived one and the accounting is intact. Clause four — the flush serves the ring. Each is evaluated on
  # its own named fields, in clause order, so the failing clause is named rather than described.
  sc21_cap_ok "$served" "$observed" ||
    then_lines+=("SC21 Then: the cap did not bite — the slot decisions are not runs of exactly cap=$cap followed by a flush
  observed: served=$served observed=$observed
  expected: served=$(bracketed "${sc21_served[@]}")")
  sc21_refresh_ok "$served" "$observed" ||
    then_lines+=("SC21 Then: the allowance was not refreshed by the decisions between — after a flush, the next decision that found the slot occupied flushed it again rather than polling it
  observed: served=$served observed=$observed")
  sc21_move_ok "$delivered" ||
    then_lines+=("SC21 Then: a flush lost the link it cleared, or an identity was served twice
  observed: delivered=$delivered
  expected: $(bracketed "${sc21_delivered[@]}")")
  sc21_accounting_ok "$flushes" "$held" "$taken" "$pending_after" ||
    then_lines+=("SC21 Then: the flush count is not the derived one, or the accounting is not intact
  observed: flushes=$flushes held=$held taken=$taken pendingAfter=$pending_after
  expected: flushes=$sc21_flushes held=0 taken=$sc21_pushed pendingAfter=0")
  [ "$flushes" -ge 2 ] ||
    then_lines+=("SC21 Then: the run flushed fewer than twice, so the bound held vacuously
  observed: flushes=$flushes links=$links cap=$cap")
  sc21_ring_ok "$served" "$delivered" ||
    then_lines+=("SC21 Then: the ring's marker was not served by the flush
  observed: served=$served delivered=$delivered
  expected: the marker $sc21_marker at index cap=$cap, served by a flushed decision
  note: without this clause the allowance's clear would still be a schedule that never serves the ring")

  if [ "${#then_lines[@]}" -ne 0 ]; then
    for l in "${then_lines[@]}"; do printf '%s\n' "$l" >&2; done
    exit 1
  fi

  printf 'SC21 ok: cap=%s links=%s served=%s observed=%s delivered=%s flushes=%s held=%s taken=%s pendingAfter=%s\n' \
    "$cap" "$links" "$served" "$observed" "$delivered" "$flushes" "$held" "$taken" "$pending_after"
}

# --- SC22's identities, derived from the two arms' own construction ————————————————————————————————————————
# The route arm keeps its two roles on two workers: the creator's step is fired on worker 0 with worker 0's
# routes, and the resolving step is fired by worker 1's own carrier thread, so the clause's premise is that the
# two workers are distinct and that the fire which defers comes from a peer thread. `Async.await` leaves one
# continuation on the awaited cell, so exactly one item is deferred, and the clause reads the two workers' own
# pools: both empty before the resolving step, the item in the *firing* worker's pool after it and not in the
# creator's, and nothing on the shared list. The completion arm's chain is one link delivered through the
# shared route plus the creator's continuation, each run exactly once on a carrier, with the creator's carrier
# parked when the completion arrives. The controls below are built from these values rather than from the
# invocation's receipts, so no detector can agree with the mode by construction.
sc22_expectation() {
  sc22_p=2
  sc22_creator=0
  sc22_firer=1
  sc22_deferred=1
  sc22_pool_before=0
  sc22_creator_pool_after=0
  sc22_firer_pool_after=$sc22_deferred
  sc22_pending_after=0
  sc22_chain_links=1
  # the control records' own two thread identities: any two distinct values do, and they are never the
  # invocation's, so no control is built from a receipt
  sc22_tid_creator=9
  sc22_tid_firer=8
}

# sc22_route_record <creator> <firer> <creatorPoolBefore> <creatorPoolAfter> <firerPoolBefore> <firerPoolAfter>
# <pendingAfter> <creatorTid> <firerTid> <continuationTid> <continuationRuns> <resolverRounds> — a `route|`
# record in the mode's own field order, built from the record syntax and the expectation alone.
sc22_route_record() {
  printf 'route|creator=%s|firer=%s|p=%s|creatorPoolBefore=%s|creatorPoolAfter=%s|firerPoolBefore=%s|firerPoolAfter=%s|pendingAfter=%s|creatorTid=%s|firerTid=%s|continuationTid=%s|continuationRuns=%s|resolverRounds=%s|bound=%s|runUs=1' \
    "$1" "$2" "$sc22_p" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" "$sc22_bound"
}

# sc22_route_good — the record the route clause's conjuncts must accept, built from the expectation alone: the
# deferred item on the firing worker's own pool, the firing worker's thread running it, and nothing on the
# shared list.
sc22_route_good() {
  sc22_route_record "$sc22_creator" "$sc22_firer" "$sc22_pool_before" "$sc22_creator_pool_after" \
    "$sc22_pool_before" "$sc22_firer_pool_after" "$sc22_pending_after" "$sc22_tid_creator" "$sc22_tid_firer" \
    "$sc22_tid_firer" 1 3
}

# sc22_route_ok <record> <bound> — SC22-O1 as one detector: the item the firing worker's step deferred arrived
# on that worker's **own** pool, not on the creator's and not on the shared list, and the firing worker's thread
# ran it — with the two roles on distinct workers, the peer's identity the counters' own tid rather than the
# creator's, one run, and the resolve observed inside the mode's own declared round count. Every operand is read
# out of this record's own named field; <bound> is the round count the mode printed in its configuration line,
# so a wait that hit its bound is rejected rather than read as a resolve.
sc22_route_ok() {
  local rec="$1" bound="$2"
  local creator firer p cpb cpa fpb fpa pending ctid ftid ktid kruns rr rbound v
  creator="$(field creator "$rec")" || return 1
  firer="$(field firer "$rec")" || return 1
  p="$(field p "$rec")" || return 1
  cpb="$(field creatorPoolBefore "$rec")" || return 1
  cpa="$(field creatorPoolAfter "$rec")" || return 1
  fpb="$(field firerPoolBefore "$rec")" || return 1
  fpa="$(field firerPoolAfter "$rec")" || return 1
  pending="$(field pendingAfter "$rec")" || return 1
  ctid="$(field creatorTid "$rec")" || return 1
  ftid="$(field firerTid "$rec")" || return 1
  ktid="$(field continuationTid "$rec")" || return 1
  kruns="$(field continuationRuns "$rec")" || return 1
  rr="$(field resolverRounds "$rec")" || return 1
  rbound="$(field bound "$rec")" || return 1
  for v in "$creator" "$firer" "$p" "$cpb" "$cpa" "$fpb" "$fpa" "$pending" "$kruns" "$rr" "$rbound"; do
    case "$v" in '' | *[!0-9]*) return 1 ;; esac
  done
  for v in "$ctid" "$ftid" "$ktid"; do
    case "$v" in '' | *[!0-9]*) return 1 ;; esac
  done
  # the two roles name two distinct workers, and the peer's identity is not the creator's
  [ "$creator" -eq "$sc22_creator" ] || return 1
  [ "$firer" -eq "$sc22_firer" ] || return 1
  [ "$creator" -ne "$firer" ] || return 1
  [ "$ctid" -ne "$ftid" ] || return 1
  # both pools empty before the step that defers, and the arrival itself: the item is in the firing worker's
  # pool and not in the creator's, and not on the shared list
  [ "$cpb" -eq "$sc22_pool_before" ] || return 1
  [ "$fpb" -eq "$sc22_pool_before" ] || return 1
  [ "$cpa" -eq "$sc22_creator_pool_after" ] || return 1
  [ "$fpa" -eq "$sc22_firer_pool_after" ] || return 1
  [ "$pending" -eq "$sc22_pending_after" ] || return 1
  # the firing worker ran it, exactly once, and the creator did not
  [ "$kruns" -eq 1 ] || return 1
  [ "$ktid" -eq "$ftid" ] || return 1
  [ "$ktid" -ne "$ctid" ] || return 1
  [ "$rr" -lt "$bound" ] || return 1
  [ "$rbound" -eq "$bound" ]
}

# sc22_crossing_record <completed> <creatorRuns> <childRuns> <continuationRuns> <crossed> <waiterParked>
# <completionRounds> <heldAfterStop> — a `crossing|` record in the mode's own field order, likewise built from
# the record syntax and the expectation alone.
sc22_crossing_record() {
  printf 'crossing|p=%s|completed=%s|creatorRuns=%s|childRuns=%s|continuationRuns=%s|crossed=%s|waiterParked=%s|creatorTid=%s|childTid=%s|continuationTid=%s|completionRounds=%s|bound=%s|heldAfterStop=%s|runUs=1' \
    "$sc22_p" "$1" "$2" "$3" "$4" "$5" "$6" "$sc22_tid_creator" "$sc22_tid_firer" "$sc22_tid_firer" \
    "$7" "$sc22_bound" "$8"
}

# sc22_crossing_good — the record the completion clause's conjuncts must accept: the chain completed, each of
# its links ran once on a carrier, the crossing is observed, the completion arrived at a parked wait, and the
# drain left nothing behind.
sc22_crossing_good() {
  sc22_crossing_record 1 1 "$sc22_chain_links" 1 1 1 3 0
}

# sc22_completion_ok <record> <bound> — SC22-O2 as one detector: the chain across carriers **completed**, every
# link ran exactly once, the crossing is observed (the link's carrier is not the creator's, so "it completed on
# one carrier" cannot pass as "it completed"), the completion arrived at a wait that was parked, and it arrived
# inside the mode's own declared round count rather than by a drain. Every operand is read from its own named
# field. `continuationTid` names the thread the deferred continuation ran on — the route clause's subject, read
# in the route record above — and is bound by the check's shape so a record that lost it is rejected, but no
# conjunct here compares it: this clause is about the chain's completion, and the route's reading is O1's.
sc22_completion_ok() {
  local rec="$1" bound="$2"
  local p completed cruns chruns kruns crossed wp ctid chid ktid crounds rbound held v
  p="$(field p "$rec")" || return 1
  completed="$(field completed "$rec")" || return 1
  cruns="$(field creatorRuns "$rec")" || return 1
  chruns="$(field childRuns "$rec")" || return 1
  kruns="$(field continuationRuns "$rec")" || return 1
  crossed="$(field crossed "$rec")" || return 1
  wp="$(field waiterParked "$rec")" || return 1
  ctid="$(field creatorTid "$rec")" || return 1
  chid="$(field childTid "$rec")" || return 1
  ktid="$(field continuationTid "$rec")" || return 1
  crounds="$(field completionRounds "$rec")" || return 1
  rbound="$(field bound "$rec")" || return 1
  held="$(field heldAfterStop "$rec")" || return 1
  for v in "$p" "$completed" "$cruns" "$chruns" "$kruns" "$crossed" "$wp" "$crounds" "$rbound" "$held"; do
    case "$v" in '' | *[!0-9]*) return 1 ;; esac
  done
  for v in "$ctid" "$chid" "$ktid"; do
    case "$v" in '' | *[!0-9]*) return 1 ;; esac
  done
  [ "$p" -eq "$sc22_p" ] || return 1
  [ "$completed" -eq 1 ] || return 1
  [ "$cruns" -eq 1 ] || return 1
  [ "$chruns" -eq "$sc22_chain_links" ] || return 1
  [ "$kruns" -eq 1 ] || return 1
  [ "$crossed" -eq 1 ] || return 1
  [ "$ctid" -ne 0 ] || return 1
  [ "$chid" -ne 0 ] || return 1
  [ "$ctid" -ne "$chid" ] || return 1
  [ "$wp" -eq 1 ] || return 1
  [ "$crounds" -lt "$bound" ] || return 1
  [ "$rbound" -eq "$bound" ] || return 1
  [ "$held" -eq 0 ]
}

# --- SC22's detectors' own control, run inside the SC22 invocation ——————————————————————————————————————————
# The two clauses are only as strong as the detectors they are read through, so each is exercised here on the
# record it was built from and on the near misses it must reject. A control that does not hold is a fixture
# defect reported as a setup error, separately from the SC22 Then. `sc22_bound` is the mode's own printed round
# count, read by the check before this runs, so the controls are stated at the mode's own cost.
check_sc22_route_detector() {
  local good i
  local -a names=() near=()
  good="$(sc22_route_good)"
  sc22_route_ok "$good" "$sc22_bound" ||
    setup_error "SC22: the route detector rejected the well-formed record it must accept" \
      "record: [$good]" \
      "the detectors' own control, not the SC22 Then"
  printf 'SC22 control: accepted the deferred item on the firing worker'"'"'s own pool as %s\n' "$good"

  # The route the tree implements today: the continuation holds the creator's route, so the item the peer
  # thread defers lands in the creator's pool and the creator runs it.
  names+=("the pre-fix spelling, where the deferred item lands in the creator's pool and the creator runs it")
  near+=("$(sc22_route_record "$sc22_creator" "$sc22_firer" "$sc22_pool_before" 1 "$sc22_pool_before" 0 \
    "$sc22_pending_after" "$sc22_tid_creator" "$sc22_tid_firer" "$sc22_tid_creator" 1 3)")

  # The rejected alternative: the continuation delivered on the shared list instead of a worker's own queue.
  names+=("the shared route, where the deferred item goes to the shared list rather than a worker's own pool")
  near+=("$(sc22_route_record "$sc22_creator" "$sc22_firer" "$sc22_pool_before" 0 "$sc22_pool_before" 0 \
    1 "$sc22_tid_creator" "$sc22_tid_firer" "$sc22_tid_firer" 1 3)")

  # One enqueue counted in both pools: a record that cannot be one arrival.
  names+=("the same item read in both pools")
  near+=("$(sc22_route_record "$sc22_creator" "$sc22_firer" "$sc22_pool_before" 1 "$sc22_pool_before" 1 \
    "$sc22_pending_after" "$sc22_tid_creator" "$sc22_tid_firer" "$sc22_tid_firer" 1 3)")

  # An item that reached no pool and never ran: the clause must not accept a deferred continuation as
  # delivered because nothing says otherwise.
  names+=("an item that reached no pool and never ran")
  near+=("$(sc22_route_record "$sc22_creator" "$sc22_firer" "$sc22_pool_before" 0 "$sc22_pool_before" 0 \
    "$sc22_pending_after" "$sc22_tid_creator" "$sc22_tid_firer" "$sc22_tid_firer" 0 3)")

  # The continuation run by a thread that is neither role: the fire that deferred and the run are not the same
  # worker's.
  names+=("the deferred continuation run by a thread that is neither the creator nor the firing worker")
  near+=("$(sc22_route_record "$sc22_creator" "$sc22_firer" "$sc22_pool_before" "$sc22_creator_pool_after" \
    "$sc22_pool_before" "$sc22_firer_pool_after" "$sc22_pending_after" "$sc22_tid_creator" "$sc22_tid_firer" \
    7 1 3)")

  # The two roles collapsed onto one worker: nothing defers from a peer, so the clause's premise is gone.
  names+=("the two roles collapsed onto one worker")
  near+=("$(sc22_route_record "$sc22_firer" "$sc22_firer" "$sc22_pool_before" "$sc22_creator_pool_after" \
    "$sc22_pool_before" "$sc22_firer_pool_after" "$sc22_pending_after" "$sc22_tid_creator" "$sc22_tid_firer" \
    "$sc22_tid_firer" 1 3)")

  # A resolve that hit the mode's own round count: the reading is of an enqueue, so a wait that expired is not
  # a resolve that happened.
  names+=("a resolve that hit the mode's own round count")
  near+=("$(sc22_route_record "$sc22_creator" "$sc22_firer" "$sc22_pool_before" "$sc22_creator_pool_after" \
    "$sc22_pool_before" "$sc22_firer_pool_after" "$sc22_pending_after" "$sc22_tid_creator" "$sc22_tid_firer" \
    "$sc22_tid_firer" 1 "$sc22_bound")")

  for i in "${!near[@]}"; do
    if sc22_route_ok "${near[$i]}" "$sc22_bound"; then
      setup_error "SC22: the route detector accepted a near miss it must reject: ${names[$i]}" \
        "record: [${near[$i]}]" \
        "the detectors' own control, not the SC22 Then"
    fi
    printf 'SC22 control: rejected %s\n' "${names[$i]}"
  done
}

check_sc22_completion_detector() {
  local good i
  local -a names=() near=()
  good="$(sc22_crossing_good)"
  sc22_completion_ok "$good" "$sc22_bound" ||
    setup_error "SC22: the completion detector rejected the well-formed record it must accept" \
      "record: [$good]" \
      "the detectors' own control, not the SC22 Then"
  printf 'SC22 control: accepted the completed crossing as %s\n' "$good"

  # The chain that never completed, with its continuation's run count missing: the shape a lost wake leaves.
  names+=("a chain that never completed, its deferred continuation never run")
  near+=("$(sc22_crossing_record 0 1 "$sc22_chain_links" 0 1 1 "$sc22_bound" 0)")

  # Completed-looking, but read from a cell rather than from the work: nothing ran.
  names+=("a completion whose continuation never ran")
  near+=("$(sc22_crossing_record 1 1 "$sc22_chain_links" 0 1 1 3 0)")

  # A link short: the creator ran and the chain claims to have completed.
  names+=("a completed chain with its link short")
  near+=("$(sc22_crossing_record 1 1 0 1 1 1 3 0)")

  # Every link on one carrier: the crossing the clause requires was not observed.
  names+=("a completion on one carrier where a crossing was required")
  near+=("$(sc22_crossing_record 1 1 "$sc22_chain_links" 1 0 1 3 0)")

  # A completion that arrived at nothing parked: the wake the parked count is about never happened.
  names+=("a completion that arrived at no parked wait")
  near+=("$(sc22_crossing_record 1 1 "$sc22_chain_links" 1 1 0 3 0)")

  # A completion read after the mode's own round count expired: a drain, not a completion.
  names+=("a completion read after the mode's own round count expired")
  near+=("$(sc22_crossing_record 1 1 "$sc22_chain_links" 1 1 1 "$sc22_bound" 0)")

  # A link run twice.
  names+=("a link run twice")
  near+=("$(sc22_crossing_record 1 1 "$sc22_chain_links" 2 1 1 3 0)")

  # Work the drain left behind.
  names+=("a drain that left the deferred item behind")
  near+=("$(sc22_crossing_record 1 1 "$sc22_chain_links" 1 1 1 3 1)")

  for i in "${!near[@]}"; do
    if sc22_completion_ok "${near[$i]}" "$sc22_bound"; then
      setup_error "SC22: the completion detector accepted a near miss it must reject: ${names[$i]}" \
        "record: [${near[$i]}]" \
        "the detectors' own control, not the SC22 Then"
    fi
    printf 'SC22 control: rejected %s\n' "${names[$i]}"
  done
}

# --- SC22 — a step's deferred enqueue takes the route of the worker that fires it: the item a peer thread's
# resolving step defers arrives on that worker's own pool, and a chain across carriers completes ——————————————————
check_sc22() {
  local out status cfg bound cfg_p
  local r_creator r_firer r_p r_cpb r_cpa r_fpb r_fpa r_pending r_ctid r_ftid r_ktid r_kruns r_rr r_bound r_runus
  local x_p x_completed x_cruns x_chruns x_kruns x_crossed x_wp x_ctid x_chid x_ktid x_crounds x_bound x_held x_runus
  local line crossing_line l
  local -a records=() crossings=() then_lines=()

  sc22_expectation

  out="$(bounded lake exe controls --executor-route)"
  status=$?
  check_status SC22 "$status" "lake exe controls --executor-route"
  require_header "$out"

  # The mode's own configuration: its round count is read from there rather than typed here, and the detectors'
  # controls are stated at that bound.
  cfg="$(grep '^sc22cfg|' <<<"$out" | head -1)"
  [ -n "$cfg" ] ||
    setup_error "SC22: the configuration record is missing" "no sc22cfg record in the invocation"
  bound_field bound bound "${cfg#sc22cfg|}" "SC22 config"
  bound_field cfg_p p "${cfg#sc22cfg|}" "SC22 config"
  sc22_bound="$bound"
  [ "$bound" -gt 0 ] ||
    setup_error "SC22: the mode declares no round count" "observed: bound=$bound" "a fixture defect, not the SC22 Then"
  [ "$cfg_p" = "$sc22_p" ] ||
    then_lines+=("SC22 Then: the invocation is not the mode's stated $sc22_p carriers
  observed: p=$cfg_p")

  check_sc22_route_detector
  check_sc22_completion_detector

  # The route record: the arrival of the item the firing worker's step deferred.
  mapfile -t records < <(grep '^route|' <<<"$out" || true)
  [ "${#records[@]}" -eq 1 ] ||
    fail "SC22 Then (O1): the deferred item's arrival was not reported exactly once" \
      "expected exactly one route| record, saw ${#records[@]}"
  line="${records[0]}"
  record_is "${line#route|}" creator firer p creatorPoolBefore creatorPoolAfter firerPoolBefore firerPoolAfter \
    pendingAfter creatorTid firerTid continuationTid continuationRuns resolverRounds bound runUs ||
    fail "SC22 Then (O1): the deferred item's arrival was not reported exactly once" \
      "the record is not exactly creator/firer/p/creatorPoolBefore/creatorPoolAfter/firerPoolBefore/firerPoolAfter/pendingAfter/creatorTid/firerTid/continuationTid/continuationRuns/resolverRounds/bound/runUs with nonempty values: [$line]"

  bound_field r_creator creator "$line" "SC22 Then (O1)"
  bound_field r_firer firer "$line" "SC22 Then (O1)"
  bound_field r_p p "$line" "SC22 Then (O1)"
  bound_field r_cpb creatorPoolBefore "$line" "SC22 Then (O1)"
  bound_field r_cpa creatorPoolAfter "$line" "SC22 Then (O1)"
  bound_field r_fpb firerPoolBefore "$line" "SC22 Then (O1)"
  bound_field r_fpa firerPoolAfter "$line" "SC22 Then (O1)"
  bound_field r_pending pendingAfter "$line" "SC22 Then (O1)"
  bound_field r_ctid creatorTid "$line" "SC22 Then (O1)"
  bound_field r_ftid firerTid "$line" "SC22 Then (O1)"
  bound_field r_ktid continuationTid "$line" "SC22 Then (O1)"
  bound_field r_kruns continuationRuns "$line" "SC22 Then (O1)"
  bound_field r_rr resolverRounds "$line" "SC22 Then (O1)"
  bound_field r_bound bound "$line" "SC22 Then (O1)"
  bound_field r_runus runUs "$line" "SC22 Then (O1)"

  # The mode's own stated identities, checked against the derived ones: another pair of roles, or another
  # carrier count, is this clause's own failure rather than a silent pass.
  [ "$r_p" = "$sc22_p" ] ||
    then_lines+=("SC22 Then (O1): the run's carrier count is not the mode's stated $sc22_p
  observed: p=$r_p")
  [ "$r_creator" = "$sc22_creator" ] ||
    then_lines+=("SC22 Then (O1): the creator's worker is not the mode's stated $sc22_creator
  observed: creator=$r_creator")
  [ "$r_firer" = "$sc22_firer" ] ||
    then_lines+=("SC22 Then (O1): the firing worker is not the mode's stated $sc22_firer
  observed: firer=$r_firer")
  [ "$r_bound" = "$bound" ] ||
    then_lines+=("SC22 Then (O1): the record's round count is not the one the mode printed
  observed: bound=$r_bound printed=$bound")

  sc22_route_ok "$line" "$bound" ||
    then_lines+=("SC22 Then (O1): the item the peer thread's step deferred did not arrive on the firing worker's own pool — it landed in the creator's pool, or on the shared list, and the creator ran it rather than the firing worker
  observed: creator=$r_creator firer=$r_firer p=$r_p creatorPoolBefore=$r_cpb creatorPoolAfter=$r_cpa firerPoolBefore=$r_fpb firerPoolAfter=$r_fpa pendingAfter=$r_pending creatorTid=$r_ctid firerTid=$r_ftid continuationTid=$r_ktid continuationRuns=$r_kruns resolverRounds=$r_rr bound=$r_bound
  expected: creatorPoolAfter=$sc22_creator_pool_after firerPoolAfter=$sc22_firer_pool_after pendingAfter=$sc22_pending_after continuationRuns=1 continuationTid=$r_ftid resolverRounds<bound
  note: the fire is the resolving step, fired with the firing worker's own routes, and the continuation it defers holds the route the awaiting step was given")

  # The crossing record: the chain's completion across carriers, read from the work's own run counts.
  mapfile -t crossings < <(grep '^crossing|' <<<"$out" || true)
  [ "${#crossings[@]}" -eq 1 ] ||
    fail "SC22 Then (O2): the chain's completion was not reported exactly once" \
      "expected exactly one crossing| record, saw ${#crossings[@]}"
  crossing_line="${crossings[0]}"
  record_is "${crossing_line#crossing|}" p completed creatorRuns childRuns continuationRuns crossed waiterParked \
    creatorTid childTid continuationTid completionRounds bound heldAfterStop runUs ||
    fail "SC22 Then (O2): the chain's completion was not reported exactly once" \
      "the record is not exactly p/completed/creatorRuns/childRuns/continuationRuns/crossed/waiterParked/creatorTid/childTid/continuationTid/completionRounds/bound/heldAfterStop/runUs with nonempty values: [$crossing_line]"

  bound_field x_p p "$crossing_line" "SC22 Then (O2)"
  bound_field x_completed completed "$crossing_line" "SC22 Then (O2)"
  bound_field x_cruns creatorRuns "$crossing_line" "SC22 Then (O2)"
  bound_field x_chruns childRuns "$crossing_line" "SC22 Then (O2)"
  bound_field x_kruns continuationRuns "$crossing_line" "SC22 Then (O2)"
  bound_field x_crossed crossed "$crossing_line" "SC22 Then (O2)"
  bound_field x_wp waiterParked "$crossing_line" "SC22 Then (O2)"
  bound_field x_ctid creatorTid "$crossing_line" "SC22 Then (O2)"
  bound_field x_chid childTid "$crossing_line" "SC22 Then (O2)"
  bound_field x_ktid continuationTid "$crossing_line" "SC22 Then (O2)"
  bound_field x_crounds completionRounds "$crossing_line" "SC22 Then (O2)"
  bound_field x_bound bound "$crossing_line" "SC22 Then (O2)"
  bound_field x_held heldAfterStop "$crossing_line" "SC22 Then (O2)"
  bound_field x_runus runUs "$crossing_line" "SC22 Then (O2)"

  [ "$x_bound" = "$bound" ] ||
    then_lines+=("SC22 Then (O2): the crossing record's round count is not the one the mode printed
  observed: bound=$x_bound printed=$bound")

  sc22_completion_ok "$crossing_line" "$bound" ||
    then_lines+=("SC22 Then (O2): the chain across carriers did not complete on the work's own reading — a link did not run, the crossing was not observed, or the completion was not the work's
  observed: p=$x_p completed=$x_completed creatorRuns=$x_cruns childRuns=$x_chruns continuationRuns=$x_kruns crossed=$x_crossed waiterParked=$x_wp creatorTid=$x_ctid childTid=$x_chid continuationTid=$x_ktid completionRounds=$x_crounds bound=$x_bound heldAfterStop=$x_held
  expected: completed=1 creatorRuns=1 childRuns=$sc22_chain_links continuationRuns=1 crossed=1 waiterParked=1 creatorTid≠childTid completionRounds<bound heldAfterStop=$sc22_pending_after
  note: 'completed' is resolved by the chain's own last step, so a completion read from a cell the fixture wrote is not this reading; and a drain after the mode's round count is not a completion")

  if [ "${#then_lines[@]}" -ne 0 ]; then
    for l in "${then_lines[@]}"; do printf '%s\n' "$l" >&2; done
    exit 1
  fi

  printf 'SC22 ok: route creator=%s firer=%s p=%s creatorPoolBefore=%s creatorPoolAfter=%s firerPoolBefore=%s firerPoolAfter=%s pendingAfter=%s creatorTid=%s firerTid=%s continuationTid=%s continuationRuns=%s resolverRounds=%s | crossing p=%s completed=%s creatorRuns=%s childRuns=%s continuationRuns=%s crossed=%s waiterParked=%s childTid=%s completionRounds=%s heldAfterStop=%s bound=%s\n' \
    "$r_creator" "$r_firer" "$r_p" "$r_cpb" "$r_cpa" "$r_fpb" "$r_fpa" "$r_pending" "$r_ctid" "$r_ftid" \
    "$r_ktid" "$r_kruns" "$r_rr" "$x_p" "$x_completed" "$x_cruns" "$x_chruns" "$x_kruns" "$x_crossed" \
    "$x_wp" "$x_chid" "$x_crounds" "$x_held" "$bound"
}

# --- SC23 — composition: a parent machine awaits a child machine over a real socket ————————————
# The server is the public `defuncEcho` executable in its `parentT` mode: `amParentT` awaits `amChunkT` twice
# on one connection (a machine awaiting a machine, the child's `onDone` being the parent's own continuation),
# then sends what it was answered, and both machines report thread ids as they run. The client is a shell
# pipeline — deliberately not ours. The records asserted on: the wire's own byte stream with the read's own
# bound (`bounded` is an invocation bound — recorded, and asserted never to have fired), and the server's
# `sc23|` tid records — the resume thread being the child's own completion
# thread (a raw resume, no carrier hop), never the accept loop's.
check_sc23() {
  local stream status bounded pid i accept_tid
  local -a child_tids resume_tids
  lake build defuncEcho >/dev/null 2>&1 ||
    setup_error "SC23: defuncEcho did not build" \
      "invocation: lake build defuncEcho"
  # The port must be this server's: anything already listening would silently answer the readiness poll with
  # stale behavior — a red about nothing. Never kill the owner; refuse instead.
  if (exec 3<>/dev/tcp/127.0.0.1/8390) 2>/dev/null; then
    exec 3>&- 3<&-
    setup_error "SC23: port 8390 is already owned before the server starts" \
      "a leftover or unrelated listener; the check does not kill what it did not start"
  fi
  # Cleanup is owed on every exit path (an assertion failure or setup error exits the script), and targets
  # only this invocation's child. `pid` is initialized for the trap's guard and never cleared before cleanup.
  pid=""
  ./.lake/build/bin/defuncEcho 8390 parentT >/tmp/sc23_server.log 2>&1 &
  pid=$!
  trap '[ -n "${pid:-}" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; }' EXIT
  local ready=0
  for i in $(seq 1 40); do
    if (exec 3<>/dev/tcp/127.0.0.1/8390) 2>/dev/null; then exec 3>&- 3<&-; ready=1; break; fi
    sleep 0.25
  done
  [ "$ready" = 1 ] || {
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
    setup_error "SC23: the server did not listen on 8390 in time" \
      "log: $(tail -2 /tmp/sc23_server.log)"
  }
  { printf 'AAAA'; sleep 0.3; printf 'BBBB'; sleep 0.3; } | timeout 5 nc 127.0.0.1 8390 | head -c 16 > /tmp/sc23_stream
  status=${PIPESTATUS[1]}
  stream="$(cat /tmp/sc23_stream)"
  if [ "$status" = 124 ]; then bounded=yes; else bounded=no; fi
  # The completed-stream conjunct first: a composition that never resumed produces a prefix and this bound.
  [ "$bounded" = no ] ||
    fail "SC23 Then: the composed exchange did not complete (bounded=$bounded)" \
      "the read's own bound fired: the stream never carried the parent's resend, so the child's onDone did not resume the parent" \
      "observed prefix: [$stream]"
  [ "$stream" = "AAAABBBBAAAABBBB" ] ||
    fail "SC23 Then: a parent machine awaiting a child machine was not answered in order" \
      "expected AAAABBBBAAAABBBB (the child's two echoes, then the parent's combined resend — the resend's presence is the child's onDone having resumed the parent with both answers)" \
      "observed: [$stream]"
  mapfile -t child_tids < <(grep -o 'sc23|childStepTid=[0-9]*' /tmp/sc23_server.log | cut -d= -f2)
  mapfile -t resume_tids < <(grep -o 'sc23|resumeTid=[0-9]*' /tmp/sc23_server.log | cut -d= -f2)
  accept_tid="$(grep -o 'sc23|acceptTid=[0-9]*' /tmp/sc23_server.log | head -1 | cut -d= -f2)"
  main_tid="$(grep -o 'sc23|mainTid=[0-9]*' /tmp/sc23_server.log | head -1 | cut -d= -f2)"
  dedicated_tid="$(grep -o 'sc23|dedicatedTid=[0-9]*' /tmp/sc23_server.log | head -1 | cut -d= -f2)"
  [ "${#child_tids[@]}" -eq 2 ] && [ "${#resume_tids[@]}" -eq 2 ] && [ -n "$accept_tid" ] && [ -n "$main_tid" ] && [ -n "$dedicated_tid" ] ||
    setup_error "SC23: the tid records are not two childStepTid, two resumeTid, acceptTid, mainTid and dedicatedTid" \
      "childStepTid: ${#child_tids[@]}, resumeTid: ${#resume_tids[@]}, acceptTid: [${accept_tid:-}], mainTid: [${main_tid:-}], dedicatedTid: [${dedicated_tid:-}]" \
      "a defect of the invocation, not the SC23 Then"
  # The detectors' affirmative controls, in this run: the bound detector must report bounded=yes on a real
  # timeout (a silent connection still open, read under a 1 s bound), and the tid detector must read two
  # thread kinds differently — so the absences and equalities below are readings, not detectors that cannot
  # differ.
  printf '' | timeout 1 nc 127.0.0.1 8390 >/dev/null 2>&1
  [ "$?" = 124 ] ||
    setup_error "SC23: the bound detector did not report a timeout on a silent connection" \
      "expected exit 124 from a 1 s bound on a connection that stays open and silent"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
  # Explicit cleanup done: disarm the trap rather than let it signal a reused pid at exit.
  trap - EXIT
  [ "$dedicated_tid" != "$main_tid" ] ||
    setup_error "SC23: the tid detector cannot distinguish threads in this run" \
      "mainTid=$main_tid dedicatedTid=$dedicated_tid"
  [ "${child_tids[0]}" = "${resume_tids[0]}" ] && [ "${child_tids[1]}" = "${resume_tids[1]}" ] ||
    fail "SC23 Then: the parent did not resume on the child's own completion thread" \
      "childStepTid=${child_tids[*]} resumeTid=${resume_tids[*]} — a resume through a cell or a carrier hop lands elsewhere" \
      "the raw-resume composition promises resume thread == completion thread"
  [ "${child_tids[0]}" = "$main_tid" ] && [ "${child_tids[1]}" = "$main_tid" ] && [ "${resume_tids[0]}" = "$main_tid" ] && [ "${resume_tids[1]}" = "$main_tid" ] && [ "$accept_tid" = "$main_tid" ] ||
    fail "SC23 Then: the composition left the single-carrier driver thread" \
      "childStepTid=${child_tids[*]} resumeTid=${resume_tids[*]} acceptTid=$accept_tid mainTid=$main_tid dedicatedTid=$dedicated_tid" \
      "in the single-carrier driver the accept loop, the connection's effects and every resume are one thread; a hop to another thread is a delivery, not a resume"
  printf 'SC23 ok: stream in order (bounded=no); resume thread == child completion thread (%s) == the single-carrier driver; detector control dedicatedTid=%s differs\n' \
    "${child_tids[0]}" "$dedicated_tid"
}

# --- SC25 — spawn: a machine scheduled as an executor item, joined through its completion cell ————————
# One client for the assertion and the control: connect, optionally send, read to EOF under the given bound.
# It is the detector the bound assertion reads, so a control that uses it exercises the same code.
ec_client() { # <port> <payload-or-empty> <bound-seconds> <body-file> ; exits 124 on its own bound
  python3 - "$1" "$2" "$3" >"$4" 2>"$4.err" <<'PY'
import socket, sys
port, payload, bound = int(sys.argv[1]), sys.argv[2], float(sys.argv[3])
s = socket.create_connection(('127.0.0.1', port), timeout=bound)
s.settimeout(bound)
if payload:
    s.sendall(payload.encode())
buf = b''
try:
    while True:
        d = s.recv(4096)
        if not d:
            break
        buf += d
except socket.timeout:
    s.close()
    sys.exit(124)
s.close()
sys.stdout.buffer.write(buf)
PY
}

check_sc25() {
  local status_a status_b bounded_a bounded_b pid ctl i ready readyc body_a body_b control
  lake build defuncEcho >/dev/null 2>&1 ||
    setup_error "SC25: defuncEcho did not build" "invocation: lake build defuncEcho"
  for prt in 8391 8395; do
    if (exec 3<>/dev/tcp/127.0.0.1/$prt) 2>/dev/null; then
      exec 3>&- 3<&-
      setup_error "SC25: port $prt is already owned before the server starts" \
        "a leftover or unrelated listener; the check does not kill what it did not start"
    fi
  done
  pid=""; ctl=""
  ./.lake/build/bin/defuncEcho 8391 spawn >/tmp/sc25_server.log 2>&1 &
  pid=$!
  ./.lake/build/bin/defuncEcho 8395 cps >/tmp/sc25_ctl.log 2>&1 &
  ctl=$!
  trap '[ -n "${pid:-}" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; }; [ -n "${ctl:-}" ] && { kill "$ctl" 2>/dev/null; wait "$ctl" 2>/dev/null || true; }' EXIT
  ready=0
  for i in $(seq 1 40); do
    if (exec 3<>/dev/tcp/127.0.0.1/8391) 2>/dev/null; then exec 3>&- 3<&-; ready=1; break; fi
    sleep 0.25
  done
  [ "$ready" = 1 ] || {
    kill "$pid" "$ctl" 2>/dev/null; wait "$pid" 2>/dev/null || true; wait "$ctl" 2>/dev/null || true
    setup_error "SC25: the server did not listen on 8391 in time" "log: $(tail -2 /tmp/sc25_server.log)"
  }
  readyc=0
  for i in $(seq 1 40); do
    if (exec 3<>/dev/tcp/127.0.0.1/8395) 2>/dev/null; then exec 3>&- 3<&-; readyc=1; break; fi
    sleep 0.25
  done
  [ "$readyc" = 1 ] || {
    kill "$pid" "$ctl" 2>/dev/null; wait "$pid" 2>/dev/null || true; wait "$ctl" 2>/dev/null || true
    setup_error "SC25: the control server did not listen on 8395 in time" "log: $(tail -2 /tmp/sc25_ctl.log)"
  }
  ec_client 8391 0 5 /tmp/sc25_body0; status_a=$?
  ec_client 8391 1 5 /tmp/sc25_body1; status_b=$?
  # The same client under a 1 s bound against the default echo, which never answers an empty request: the
  # detector must report its own bound, so `bounded=no` above is a reading and not an absence it cannot see.
  ec_client 8395 "" 1 /tmp/sc25_ctl_body; control=$?
  body_a="$(cat /tmp/sc25_body0)"; body_b="$(cat /tmp/sc25_body1)"
  if [ "$status_a" = 124 ]; then bounded_a=yes; else bounded_a=no; fi
  if [ "$status_b" = 124 ]; then bounded_b=yes; else bounded_b=no; fi
  kill "$pid" "$ctl" 2>/dev/null; wait "$pid" 2>/dev/null || true; wait "$ctl" 2>/dev/null || true
  trap - EXIT
  [ "$control" = 124 ] ||
    setup_error "SC25: the client's own bound did not fire on an unanswered connection" \
      "control exit=$control, body=[$(cat /tmp/sc25_ctl_body)]" \
      "the detector the assertion reads must report a timeout somewhere in this invocation"
  [ "$bounded_a" = no ] && [ "$bounded_b" = no ] ||
    fail "SC25 Then (O1): a spawned join never completed (bounded 0=$bounded_a 1=$bounded_b)" \
      "the boot items were pushed but the parked parent was not resumed: a push never reached the executor, or a join never saw its cell" \
      "observed: [0]=[$body_a] [1]=[$body_b]"
  # Identical spawns (BBB spawned first, AAA second) with the join order swapped: a collector that returned
  # completions in completion order would give one order in both clauses, so both assertions cannot hold.
  [ "$body_a" = "BBBAAA" ] ||
    fail "SC25 Then (O2): joining the first-spawned handle first did not yield the spawn order" \
      "expected BBBAAA — the first spawned child's payload (BBB) then the second's (AAA)" \
      "observed: [$body_a]"
  [ "$body_b" = "AAABBB" ] ||
    fail "SC25 Then (O2): joining the second-spawned handle first did not reverse the payloads" \
      "expected AAABBB — the same spawns, the join order swapped; a completion-order collector cannot produce both orders" \
      "observed: [$body_b]"
  printf "SC25 ok: join order governs (0->BBBAAA, 1->AAABBB), both within the 5 s bound; the same client's bound fired on the control (%s)\n" "$control"
}

# --- SC26 — select: first-wins over two cells, with registration order as the tie rule ————————————————
check_sc26() {
  local status_a status_b bounded_a bounded_b pid ctl i ready readyc a b control
  lake build defuncEcho >/dev/null 2>&1 ||
    setup_error "SC26: defuncEcho did not build" "invocation: lake build defuncEcho"
  for prt in 8392 8396; do
    if (exec 3<>/dev/tcp/127.0.0.1/$prt) 2>/dev/null; then
      exec 3>&- 3<&-
      setup_error "SC26: port $prt is already owned before the server starts" \
        "a leftover or unrelated listener; the check does not kill what it did not start"
    fi
  done
  pid=""; ctl=""
  ./.lake/build/bin/defuncEcho 8392 select >/tmp/sc26_server.log 2>&1 &
  pid=$!
  ./.lake/build/bin/defuncEcho 8396 cps >/tmp/sc26_ctl.log 2>&1 &
  ctl=$!
  trap '[ -n "${pid:-}" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; }; [ -n "${ctl:-}" ] && { kill "$ctl" 2>/dev/null; wait "$ctl" 2>/dev/null || true; }' EXIT
  ready=0
  for i in $(seq 1 40); do
    if (exec 3<>/dev/tcp/127.0.0.1/8392) 2>/dev/null; then exec 3>&- 3<&-; ready=1; break; fi
    sleep 0.25
  done
  [ "$ready" = 1 ] || {
    kill "$pid" "$ctl" 2>/dev/null; wait "$pid" 2>/dev/null || true; wait "$ctl" 2>/dev/null || true
    setup_error "SC26: the server did not listen on 8392 in time" "log: $(tail -2 /tmp/sc26_server.log)"
  }
  readyc=0
  for i in $(seq 1 40); do
    if (exec 3<>/dev/tcp/127.0.0.1/8396) 2>/dev/null; then exec 3>&- 3<&-; readyc=1; break; fi
    sleep 0.25
  done
  [ "$readyc" = 1 ] || {
    kill "$pid" "$ctl" 2>/dev/null; wait "$pid" 2>/dev/null || true; wait "$ctl" 2>/dev/null || true
    setup_error "SC26: the control server did not listen on 8396 in time" "log: $(tail -2 /tmp/sc26_ctl.log)"
  }
  ec_client 8392 A 5 /tmp/sc26_a; status_a=$?
  ec_client 8392 B 5 /tmp/sc26_b; status_b=$?
  ec_client 8396 "" 1 /tmp/sc26_ctl_body; control=$?
  a="$(cat /tmp/sc26_a)"; b="$(cat /tmp/sc26_b)"
  if [ "$status_a" = 124 ]; then bounded_a=yes; else bounded_a=no; fi
  if [ "$status_b" = 124 ]; then bounded_b=yes; else bounded_b=no; fi
  kill "$pid" "$ctl" 2>/dev/null; wait "$pid" 2>/dev/null || true; wait "$ctl" 2>/dev/null || true
  trap - EXIT
  [ "$control" = 124 ] ||
    setup_error "SC26: the client's own bound did not fire on an unanswered connection" \
      "control exit=$control" "the detector the assertion reads must report a timeout somewhere in this invocation"
  [ "$bounded_a" = no ] && [ "$bounded_b" = no ] ||
    fail "SC26 Then (O3): a select clause never completed (bounded A=$bounded_a B=$bounded_b)" \
      "A=[$a] B=[$b]"
  # The answer pairs the winner index with the winning cell's own value: A1one is index 1 with `one` (the
  # cell resolved before the select), B0zero is index 0 with `zero` (the tie's registration order).
  [ "$a" = "A1one" ] ||
    fail "SC26 Then (O1): the cell resolved before the select did not win with its value" \
      "expected A1one — index 1 and that cell's payload; the second cell resolved before the select even though it registered second" \
      "observed: [$a]"
  [ "$b" = "B0zero" ] ||
    fail "SC26 Then (O2): registration order is not the tie rule, or the value is not the winner's" \
      "expected B0zero — both cells resolved before the select, so the first registered wins, with that cell's payload" \
      "observed: [$b]"
  printf 'SC26 ok: first-resolved wins with its value (A1one), registration order ties (B0zero), both within the 5 s bound; control bound=%s\n' "$control"
}


# --- SC27 — a compiled raw-TCP server answers each connection byte-exactly and serves the next ————————
# Request and expected bytes live in files so neither passes through command substitution (which strips
# trailing newlines): the comparison is a byte-for-byte `cmp`. The client half-closes after sending, which is
# what ends the connection: the server's compiled handler reads, echoes, and closes on end of stream.
ec_client_file() { # <port> <payload-file|-> <watchdog-seconds> <body-file>
  # The socket read itself carries no bound: the watchdog bounds the invocation, not the assertion.
  timeout "$3" python3 - "$1" "$2" >"$4" 2>"$4.err" <<'PY'
import socket, sys
port, plfile = int(sys.argv[1]), sys.argv[2]
s = socket.create_connection(('127.0.0.1', port), timeout=None)
if plfile != "-":
    s.sendall(open(plfile, 'rb').read())
    s.shutdown(socket.SHUT_WR)
buf = b''
while True:
    d = s.recv(4096)
    if not d:
        break
    buf += d
s.close()
sys.stdout.buffer.write(buf)
PY
}

check_sc27() {
  local status_a status_b pid i ready control
  lake build defuncEcho >/dev/null 2>&1 ||
    setup_error "SC27: defuncEcho did not build" "invocation: lake build defuncEcho"
  if (exec 3<>/dev/tcp/127.0.0.1/8397) 2>/dev/null; then
    exec 3>&- 3<&-
    setup_error "SC27: port 8397 is already owned before the server starts" \
      "a leftover or unrelated listener; the check does not kill what it did not start"
  fi
  pid=""
  ./.lake/build/bin/defuncEcho 8397 async >/tmp/sc27_server.log 2>&1 &
  pid=$!
  trap '[ -n "${pid:-}" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; }' EXIT
  ready=0
  for i in $(seq 1 40); do
    if (exec 3<>/dev/tcp/127.0.0.1/8397) 2>/dev/null; then exec 3>&- 3<&-; ready=1; break; fi
    sleep 0.25
  done
  [ "$ready" = 1 ] || {
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
    setup_error "SC27: the server did not listen on 8397 in time" "log: $(tail -2 /tmp/sc27_server.log)"
  }
  # A raw payload, not an HTTP request: the compiled handler echoes exactly these bytes and closes on the
  # client's half-close.
  printf 'sc27 raw payload' > /tmp/sc27_req
  cp /tmp/sc27_req /tmp/sc27_expected
  ec_client_file 8397 /tmp/sc27_req 20 /tmp/sc27_a; status_a=$?
  ec_client_file 8397 /tmp/sc27_req 20 /tmp/sc27_b; status_b=$?
  ec_client 8397 "" 1 /tmp/sc27_ctl; control=$?
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
  trap - EXIT
  [ "$control" = 124 ] ||
    setup_error "SC27: the client's own bound did not fire on a connection that sends nothing" \
      "control exit=$control" "the handler waits for a request, so a silent connection must time out"
  # The client's socket read carries no bound, so a returned client is the reader reaching end of stream at
  # the server's close. The 20 s outer timeout only bounds the invocation: a 124 means it never returned, so
  # there is no completion to assert on. Bounded and failed invocations are setup, never the Then.
  if [ "$status_a" -eq 124 ] || [ "$status_b" -eq 124 ]; then
    setup_error "SC27: an exchange did not return within 20s — a bounded wait, not a check result" \
      "client statuses: first=$status_a second=$status_b" \
      "the read itself is unbounded; a bounded invocation yields no completion observation"
  fi
  [ "$status_a" -eq 0 ] ||
    setup_error "SC27: the first exchange failed before producing a reply (exit $status_a)" \
      "client stderr: $(tail -n 5 /tmp/sc27_a.err 2>/dev/null)"
  [ "$status_b" -eq 0 ] ||
    setup_error "SC27: the second exchange failed before producing a reply (exit $status_b)" \
      "client stderr: $(tail -n 5 /tmp/sc27_b.err 2>/dev/null)"
  cmp -s /tmp/sc27_a /tmp/sc27_expected ||
    fail "SC27 Then (O1): the first response is not the pinned bytes" \
      "expected: $(od -An -c /tmp/sc27_expected)" "observed: $(od -An -c /tmp/sc27_a)"
  cmp -s /tmp/sc27_b /tmp/sc27_expected ||
    fail "SC27 Then (O2): the accept loop did not answer the second connection byte-exactly" \
      "expected: $(od -An -c /tmp/sc27_expected)" "observed: $(od -An -c /tmp/sc27_b)"
  printf 'SC27 ok: both exchanges returned at the server close (no bound fired) and answered byte-exactly; silent-peer control bound=%s\n' "$control"
}

# --- SC24 — time as an effect: sleeps and deadline races at the harness clock's stated instants ————————
# The server is the public `controls` executable in its `--runtime-machine-time` mode: two clauses, each a
# compiled machine served under `Runtime.runVirtual` with its completion awaited through a Join cell so the run
# holds until the machine's close. Clause one (`dl|`) arms a 30 ms harness-clock sleep between read and answer;
# clause two (`st|`) races a read against the same 30 ms instant and the peer never sends. The client is
# `Std.Async`'s. Those are the API millisecond offsets; the records' `delay`, `stall` and `at` are the harness
# clock's own nanoseconds, so each reads 30000000 and the relation each clause asserts is `at == stated instant`
# between record fields — never a wall-clock measurement and never the millisecond offset compared against the
# clock. Each clause awaits its run's own task with `IO.wait`, a task-completion barrier rather than grace
# polling, and the client's read stays under its own local live-time bound (`bounded`), which is recorded and
# never asserted as elapsed time.
check_sc24() {
  local out status line ctl line2 acc comp clo lhw pap
  local delay at got bounded pending threads held inflight
  local stall at2 cgot bounded2 pending2 threads2 inflight2
  local -a dl=() st=()
  out="$(bounded lake exe controls --runtime-machine-time)"
  status=$?
  check_status SC24 "$status" "lake exe controls --runtime-machine-time"
  require_header "$out"
  mapfile -t dl < <(grep '^dl|' <<<"$out" || true)
  mapfile -t st < <(grep '^st|' <<<"$out" || true)
  [ "${#dl[@]}" -eq 1 ] ||
    fail "SC24 Then: the delayed-answer clause was not observed exactly once" \
      "expected exactly one dl| record, saw ${#dl[@]}"
  [ "${#st[@]}" -eq 1 ] ||
    fail "SC24 Then: the stalled-peer clause was not observed exactly once" \
      "expected exactly one st| record, saw ${#st[@]}"
  line="${dl[0]}"
  record_is "${line#dl|}" delay at got bounded pendingAfter carrierThreads heldBefore inFlightAfter runUs ||
    fail "SC24 Then: the delayed-answer record is not the expected shape" "[$line]"
  bound_field delay delay "$line" "SC24 Then"
  bound_field at at "$line" "SC24 Then"
  bound_field got got "$line" "SC24 Then"
  bound_field bounded bounded "$line" "SC24 Then"
  bound_field pending pendingAfter "$line" "SC24 Then"
  bound_field threads carrierThreads "$line" "SC24 Then"
  bound_field inflight inFlightAfter "$line" "SC24 Then"
  # O1: the answer arrived at the harness clock's own stated instant, and carried the request.
  [ "$at" = "$delay" ] ||
    fail "SC24 Then (O1): the delayed answer did not arrive at the stated instant" \
      "at=$at, delay=$delay — the machine slept d on the harness clock, so the answer is owed at exactly d"
  [ "$got" = "tick tock" ] ||
    fail "SC24 Then (O1): the delayed answer did not carry the request" "got=[$got]"
  [ "$bounded" = "no" ] ||
    fail "SC24 Then (O1): the delayed answer never arrived (bounded=$bounded)" \
      "the client's live-time bound fired: the virtual instant was not reached"
  [ "$pending" = "0" ] && [ "$inflight" = "0" ] && [ "$threads" = "1" ] ||
    fail "SC24 Then (O1): the clause left work behind or ran on more than one server thread" \
      "pendingAfter=$pending inFlightAfter=$inflight carrierThreads=$threads"
  line2="${st[0]}"
  # `clientGot` is allowed to be empty — a clause that reads nothing is one of the outcomes this scenario must
  # be able to observe — so the shape is read field by field, the byte field through `field_may_be_empty`.
  cgot="$(field_may_be_empty clientGot "${line2#st|}")" ||
    fail "SC24 Then: the stalled-peer record is not the expected shape" "[$line2]"
  bound_field stall stall "$line2" "SC24 Then"
  bound_field at2 at "$line2" "SC24 Then"
  bound_field pending2 pendingAfter "$line2" "SC24 Then"
  bound_field threads2 carrierThreads "$line2" "SC24 Then"
  bound_field inflight2 inFlightAfter "$line2" "SC24 Then"
  bound_field bounded2 bounded "$line2" "SC24 Then"
  # O2: the deadline won at its stated instant, with nothing written — and its empty reading is controlled by
  # clause one's non-empty `got` in the same invocation.
  [ "$at2" = "$stall" ] ||
    fail "SC24 Then (O2): the stalled connection did not end at the stated instant" \
      "at=$at2, stall=$stall"
  [ -z "$cgot" ] ||
    fail "SC24 Then (O2): the stalled peer was answered" "clientGot=[$cgot]"
  # O2 asserted `bounded == no` too: an empty read produced by the client's own bound is not the server's
  # close, and must not pass as one.
  [ "$bounded2" = "no" ] ||
    fail "SC24 Then (O2): the empty reading came from the client's bound, not the server's close" \
      "bounded=$bounded2"
  [ "$pending2" = "0" ] && [ "$inflight2" = "0" ] && [ "$threads2" = "1" ] ||
    fail "SC24 Then (O2): the deadline left work behind or the clause ran on more than one server thread" \
      "pendingAfter=$pending2 inFlightAfter=$inflight2 carrierThreads=$threads2"
  [ "$got" = "tick tock" ] ||
    setup_error "SC24: the non-empty reading control is missing" \
      "clause one's got=[$got]; the empty clientGot in clause two proves nothing without it"
  printf 'SC24 ok: delayed answer at at=%s==delay, carrying the request; stall ended at at=%s==stall with nothing written — both at the harness clock'"'"'s stated instants\n' "$at" "$at2"
}

# --- SC28–SC31 — machine effects: spawn-await, multi-carrier spawn-await, machine-form select with the
# first-class timer, and general timeout —————————————————————————————————————————————————————————————————
# New surfaces: tests/executor-contract.md records each scenario's new-surface reachability at base
# adb0b09, so a run against a tree without the effects cannot pass — the fixture documents the boundary,
# it does not fake it. The embedded linked callers follow the tests/clock-seam-contract.sh idiom: the
# fixture writes the Lean source into a scratch directory, compiles it to C with
# `lake env lean --load-dynlib … --stdin -c` (the interpreter loader carries the built AtomicUInt64 object
# and the socket shim's symbols), and links it with the tcpClient link response minus the executable's own
# root object. Every step here is setup: a caller that did not compile or link produced no record to
# assert on — and at a revision without the machine effects the compile fails on the missing surface
# (`spawnAwait` / `timerRaw` / `timeoutRaw`), which is the recorded base observation, a setup error and
# never the Then.
effect_caller_prepare() { # <src> <exe> <scratch-prefix>
  local src="$1" exe="$2" pre="$3"
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
  timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$pre.build.log" 2>&1 ||
    setup_error "$pre: the loader's native dependencies did not build" "$(tail -n 20 "$pre.build.log")"
  [ -f "$atomic_obj" ] ||
    setup_error "$pre: missing interpreter object: $atomic_obj" \
      "run: lake build LeanIn.Runtime.AtomicUInt64"
  [ -f "$netuv_lib" ] ||
    setup_error "$pre: missing socket shim archive: $netuv_lib" "run: lake build netuv"
  timeout 300 ${CC:-cc} -shared -fPIC -o "$pre.loader.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$pre.loader.log" 2>&1 ||
    setup_error "$pre: the fixture's interpreter library did not build" "$(tail -n 20 "$pre.loader.log")"
  timeout 1800 lake build tcpClient >"$pre.exe-build.log" 2>&1 ||
    setup_error "$pre: the tcpClient executable did not build" "$(tail -n 30 "$pre.exe-build.log")"
  [ -f "$rsp" ] ||
    setup_error "$pre: missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$pre.link.rsp" ||
    setup_error "$pre: could not read the link response file: $rsp"
  timeout 1800 lake env lean --load-dynlib="$pre.loader.so" --stdin -c "$pre.c" \
    <"$src" >"$pre.compile.log" 2>&1 ||
    setup_error "$pre: the caller did not compile" "$(tail -n 40 "$pre.compile.log")"
  [ -s "$pre.c" ] ||
    setup_error "$pre: the caller produced no C output" "expected a nonempty $pre.c"
  timeout 600 lake env leanc -o "$exe" "$pre.c" "@$pre.link.rsp" >"$pre.link.log" 2>&1 ||
    setup_error "$pre: the caller did not link" "$(tail -n 30 "$pre.link.log")"
}

# port_owned <port> <scenario> — refuse a port owned before this invocation's server starts; never kill
# the owner.
port_owned() {
  local port="$1" scenario="$2"
  if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
    exec 3>&- 3<&-
    setup_error "$scenario: port $port is already owned before the server starts" \
      "a leftover or unrelated listener; the check does not kill what it did not start"
  fi
}

check_sc28() {
  local tmp=/tmp/sc28 status_a status_b control pid i ready bounded_a bounded_b body_a body_b accept_tid main_tid dedicated_tid k
  local -a child_tids resume_tids
  rm -rf "$tmp"; mkdir -p "$tmp"
  cat >"$tmp/caller.lean" <<'LEAN'
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Net
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Async

open LeanIn

namespace Sc28Caller

-- A spawn-awaited child: report the thread its terminal step runs on, deliver the payload.
async def amChunkSA (c : LeanIn.Runtime.Conn) (payload : ByteArray) : ByteArray := do
  (do
    let tid ← IO.getTID
    IO.println s!"sc28|childStepTid={tid}"
    (← IO.getStdout).flush)
  return payload

-- The served parent: read one selector byte, spawn-await two children (the selector orders the two
-- await calls), echo the joined bytes in await order, close. Each spawn-await suspends the parent
-- until the child's terminal step fires the parent's own continuation as the child's onDone.
async def amSpawnAwait (c : LeanIn.Runtime.Conn) (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let sel := await (LeanIn.Runtime.Io.recvRaw c 65536)
  -- await is recognized only as a do-item, so the selector's two await orders are two branches, each
  -- carrying its own remainder (the amSpawn idiom): selector 0 awaits BBB then AAA, selector 1 the
  -- reverse.
  if sel == "1".toUTF8 then
    let first : ByteArray := await (amChunkSA.spawnAwait push c "AAA".toUTF8)
    (do
      let tid ← IO.getTID
      IO.println s!"sc28|resumeTid={tid}"
      (← IO.getStdout).flush)
    let second : ByteArray := await (amChunkSA.spawnAwait push c "BBB".toUTF8)
    (do
      let tid ← IO.getTID
      IO.println s!"sc28|resumeTid={tid}"
      (← IO.getStdout).flush)
    await (LeanIn.Runtime.Io.sendAllRaw c #[first, second])
    let closed := await (LeanIn.Runtime.Io.closeRaw c)
    if closed then return () else throw (IO.userError "amSpawnAwait: the loop refused the close")
  else
    let first : ByteArray := await (amChunkSA.spawnAwait push c "BBB".toUTF8)
    (do
      let tid ← IO.getTID
      IO.println s!"sc28|resumeTid={tid}"
      (← IO.getStdout).flush)
    let second : ByteArray := await (amChunkSA.spawnAwait push c "AAA".toUTF8)
    (do
      let tid ← IO.getTID
      IO.println s!"sc28|resumeTid={tid}"
      (← IO.getStdout).flush)
    await (LeanIn.Runtime.Io.sendAllRaw c #[first, second])
    let closed := await (LeanIn.Runtime.Io.closeRaw c)
    if closed then return () else throw (IO.userError "amSpawnAwait: the loop refused the close")

def detached : LeanIn.Async.Completion Unit :=
  { done := fun _ => pure (), fail := fun e => IO.eprintln s!"sc28: {e}" }

partial def acceptLoop (e : LeanIn.Sched.Executor LeanIn.Task.Item 256)
    (hooks : Runtime.Hooks) (l : Runtime.Listener) : LeanIn.Task.EAsync IO.Error Unit := do
  let c ← Runtime.Listener.accept l hooks
  monadLift (amSpawnAwait.run c (Runtime.sharedPush e) detached)
  acceptLoop e hooks l

def run : IO UInt32 := do
  let port : UInt16 := 8398
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  IO.println s!"sc28|mainTid={← IO.getTID}"
  let dt ← IO.asTask IO.getTID Task.Priority.dedicated
  IO.println s!"sc28|dedicatedTid={(← IO.wait dt).toOption.getD 0}"
  (← IO.getStdout).flush
  let prog : LeanIn.Task.EAsync IO.Error Unit := do
    let l ← monadLift (Runtime.Listener.bind (Runtime.loopback port))
    let tid ← monadLift IO.getTID
    monadLift do
      IO.println s!"sc28|acceptTid={tid}"
      (← IO.getStdout).flush
    acceptLoop e hooks l
  let _ : Except IO.Error Unit ← Runtime.run e prog
  return 0

end Sc28Caller

def main : IO UInt32 := Sc28Caller.run
LEAN
  effect_caller_prepare "$tmp/caller.lean" "$tmp/sc28caller" "$tmp/caller" || exit 2
  port_owned 8398 SC28
  pid=""
  "$tmp/sc28caller" >"$tmp/server.log" 2>&1 &
  pid=$!
  trap '[ -n "${pid:-}" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; }' EXIT
  ready=0
  for i in $(seq 1 40); do
    if (exec 3<>/dev/tcp/127.0.0.1/8398) 2>/dev/null; then exec 3>&- 3<&-; ready=1; break; fi
    sleep 0.25
  done
  [ "$ready" = 1 ] || {
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
    setup_error "SC28: the caller did not listen on 8398 in time" "log: $(tail -n 5 "$tmp/server.log")"
  }
  ec_client 8398 0 5 "$tmp/body0"; status_a=$?
  ec_client 8398 1 5 "$tmp/body1"; status_b=$?
  ec_client 8398 "" 1 "$tmp/ctl"; control=$?
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
  trap - EXIT
  [ "$control" = 124 ] ||
    setup_error "SC28: the client's own bound did not fire on an unanswered connection" \
      "control exit=$control, body=[$(cat "$tmp/ctl")]" \
      "the detector the assertion reads must report a timeout somewhere in this invocation"
  body_a="$(cat "$tmp/body0")"; body_b="$(cat "$tmp/body1")"
  if [ "$status_a" = 124 ]; then bounded_a=yes; else bounded_a=no; fi
  if [ "$status_b" = 124 ]; then bounded_b=yes; else bounded_b=no; fi
  [ "$bounded_a" = no ] && [ "$bounded_b" = no ] ||
    fail "SC28 Then (O1): a spawn-await never completed (bounded 0=$bounded_a 1=$bounded_b)" \
      "the child boots were pushed but the parked parent was not resumed: a boot never reached the executor, or a completion never resumed the parent" \
      "observed: [0]=[$body_a] [1]=[$body_b]"
  [ "$body_a" = "BBBAAA" ] ||
    fail "SC28 Then (O2): awaiting the BBB child first did not yield the await order" \
      "expected BBBAAA — the first awaited child's payload (BBB) then the second's (AAA)" \
      "observed: [$body_a]"
  [ "$body_b" = "AAABBB" ] ||
    fail "SC28 Then (O2): awaiting the AAA child first did not reverse the payloads" \
      "expected AAABBB — the same payloads, the await order swapped; a completion-order or value-sorting collector cannot produce both orders" \
      "observed: [$body_b]"
  mapfile -t child_tids < <(grep -o 'sc28|childStepTid=[0-9]*' "$tmp/server.log" | cut -d= -f2)
  mapfile -t resume_tids < <(grep -o 'sc28|resumeTid=[0-9]*' "$tmp/server.log" | cut -d= -f2)
  accept_tid="$(grep -o 'sc28|acceptTid=[0-9]*' "$tmp/server.log" | head -1 | cut -d= -f2)"
  main_tid="$(grep -o 'sc28|mainTid=[0-9]*' "$tmp/server.log" | head -1 | cut -d= -f2)"
  dedicated_tid="$(grep -o 'sc28|dedicatedTid=[0-9]*' "$tmp/server.log" | head -1 | cut -d= -f2)"
  [ "${#child_tids[@]}" -eq 4 ] && [ "${#resume_tids[@]}" -eq 4 ] &&
    [ -n "$accept_tid" ] && [ -n "$main_tid" ] && [ -n "$dedicated_tid" ] ||
    setup_error "SC28: the tid records are not four childStepTid, four resumeTid, acceptTid, mainTid and dedicatedTid" \
      "childStepTid: ${#child_tids[@]}, resumeTid: ${#resume_tids[@]}, acceptTid: [${accept_tid:-}], mainTid: [${main_tid:-}], dedicatedTid: [${dedicated_tid:-}]" \
      "a defect of the invocation, not the SC28 Then"
  [ "$dedicated_tid" != "$main_tid" ] ||
    setup_error "SC28: the tid detector cannot distinguish threads in this run" \
      "mainTid=$main_tid dedicatedTid=$dedicated_tid"
  for k in 0 1 2 3; do
    [ "${resume_tids[$k]}" = "${child_tids[$k]}" ] ||
      fail "SC28 Then (O3): the parent did not resume on the awaited child's own completion thread (call $((k + 1)))" \
        "childStepTid=${child_tids[$k]} resumeTid=${resume_tids[$k]} — a resume through a cell or a carrier hop lands elsewhere" \
        "the direct-continuation resume promises resume thread == child completion thread"
  done
  for k in 0 1 2 3; do
    [ "${child_tids[$k]}" = "$main_tid" ] && [ "${resume_tids[$k]}" = "$main_tid" ] ||
      fail "SC28 Then (O4): the composition left the single-carrier driver thread (call $((k + 1)))" \
        "childStepTid=${child_tids[$k]} resumeTid=${resume_tids[$k]} acceptTid=$accept_tid mainTid=$main_tid dedicatedTid=$dedicated_tid" \
        "in the single-carrier driver the accept loop, the child boots and every resume are one thread; a hop to another thread is a delivery, not a resume"
  done
  [ "$accept_tid" = "$main_tid" ] ||
    fail "SC28 Then (O4): the accept loop left the single-carrier driver thread" \
      "acceptTid=$accept_tid mainTid=$main_tid"
  printf 'SC28 ok: stream in await order (0->BBBAAA, 1->AAABBB, bounded=no); resume thread == child completion thread on all four calls == the single-carrier driver; detector control dedicatedTid=%s differs\n' "$dedicated_tid"
}

# sc29_client <port> <out-file> — 8 sequential echo connections, byte-compared; the detector O1 reads.
sc29_client() {
  python3 - "$1" >"$2" 2>"$2.err" <<'PY'
import socket, sys
port = int(sys.argv[1])
n = 8
ok = 0
for i in range(n):
    payload = f"sc29-{i}".encode()
    try:
        s = socket.create_connection(('127.0.0.1', port), timeout=10)
        s.settimeout(10)
        s.sendall(payload)
        buf = b''
        while True:
            d = s.recv(4096)
            if not d:
                break
            buf += d
        s.close()
    except OSError as e:
        sys.stdout.write(f"sc29client|conn={i}|ok=0|err={e}\n")
        continue
    good = 1 if buf == payload else 0
    ok += good
    sys.stdout.write(f"sc29client|conn={i}|ok={good}|got={len(buf)}\n")
sys.stdout.write(f"sc29client|ok={ok}/{n}\n")
sys.exit(0 if ok == n else 1)
PY
}

check_sc29() {
  local tmp=/tmp/sc29 pid i ready cst wst line held outcome tids tids_csv distinct k tid found
  local -a child_tids resume_tids parked_vals tid_arr
  rm -rf "$tmp"; mkdir -p "$tmp"
  cat >"$tmp/caller.lean" <<'LEAN'
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Net
import LeanIn.Runtime.Multi
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Async

open LeanIn

namespace Sc29Caller

-- The spawn-awaited child: sleep past the parent's park on the live clock, then complete while the
-- parent is suspended at the spawn-await await; the completing step reads the executor's parked count
-- and reports it, so the record shows the completion arrived at a parked wait.
async def amSAChild (c : Unit) (clock : LeanIn.Runtime.Clock)
    (e : LeanIn.Sched.Executor LeanIn.Task.Item 256) (payload : ByteArray) : ByteArray := do
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 20)
  (do
    let tid ← IO.getTID
    let (_, parked) ← e.observe
    IO.println s!"sc29|childStepTid={tid}|parentParked={parked}"
    (← IO.getStdout).flush)
  return payload

-- The served machine: read one request, spawn-await the child, report the resume tid, echo, close.
async def amSpawnAwaitServed (c : LeanIn.Runtime.Conn) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) (e : LeanIn.Sched.Executor LeanIn.Task.Item 256) : Unit := do
  let req := await (LeanIn.Runtime.Io.recvRaw c 65536)
  let r : ByteArray := await (amSAChild.spawnAwait push () clock e req)
  (do
    let tid ← IO.getTID
    IO.println s!"sc29|resumeTid={tid}"
    (← IO.getStdout).flush)
  await (LeanIn.Runtime.Io.sendAllRaw c #[r])
  let closed := await (LeanIn.Runtime.Io.closeRaw c)
  if closed then return () else throw (IO.userError "amSpawnAwaitServed: the loop refused the close")

-- args: <port> <workers> — serve 8 sequential connections under runCarriersWait: bind and accept on the
-- listener carrier, the connection bodies spawned on the shared inject (serveNJoinShared), and report
-- the carriers' tid set, the held count and the served outcome after the join.
def run (args : List String) : IO UInt32 := do
  let portNat := ((args.head?).bind (fun a => a.toNat?)).getD 8399
  let port : UInt16 := portNat.toUInt16
  let workers := ((args.getD 1 "3").toNat?).getD 3
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 workers
  let clock : LeanIn.Runtime.Clock := Runtime.Clock.live hooks
  let push := Runtime.sharedPush e
  let prog : LeanIn.Task.EAsync IO.Error Unit := do
    let l ← monadLift (Runtime.Listener.bind (Runtime.loopback port))
    let addr ← monadLift (Runtime.Listener.sockName l)
    monadLift do
      IO.println s!"sc29|listening={addr}"
      (← IO.getStdout).flush
    Runtime.serveNJoinShared hooks e l 8
      (fun c => amSpawnAwaitServed c push clock e)
  let (carriers, outcome) ← Runtime.runCarriersWait e workers prog
  let tids ← carriers.tids
  let (held, _) ← e.observe
  let outcomeText :=
    match outcome with
    | .ok _ => "ok"
    | .error err => s!"error:{err}"
  IO.println s!"sc29|carrierTids={tids}|heldAfter={held}|outcome={outcomeText}"
  (← IO.getStdout).flush
  match outcome with
  | .ok _ => return 0
  | .error _ => return 1

end Sc29Caller

def main (args : List String) : IO UInt32 := Sc29Caller.run args
LEAN
  effect_caller_prepare "$tmp/caller.lean" "$tmp/sc29caller" "$tmp/caller" || exit 2
  # run_sc29_arm <port> <workers> <tag>
  run_sc29_arm() {
    local port="$1" workers="$2" tag="$3"
    port_owned "$port" SC29
    pid=""
    timeout 120 "$tmp/sc29caller" "$port" "$workers" >"$tmp/$tag.log" 2>&1 &
    pid=$!
    trap '[ -n "${pid:-}" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; }' EXIT
    ready=0
    for i in $(seq 1 40); do
      if grep -q 'sc29|listening=' "$tmp/$tag.log" 2>/dev/null; then ready=1; break; fi
      sleep 0.25
    done
    [ "$ready" = 1 ] || {
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; trap - EXIT
      setup_error "SC29 ($tag): the caller did not announce its listener in time" \
        "log: $(tail -n 5 "$tmp/$tag.log")"
    }
    sc29_client "$port" "$tmp/$tag.client"; cst=$?
    wait "$pid"; wst=$?
    trap - EXIT; pid=""
    [ "$wst" = 124 ] &&
      setup_error "SC29 ($tag): the caller did not finish within its bound — a bounded wait, not a check result" \
        "the exchanges never completed, so no record is asserted either way" \
        "log: $(tail -n 5 "$tmp/$tag.log")"
    [ "$wst" -ne 0 ] &&
      setup_error "SC29 ($tag): the caller exited $wst before producing its closing record" \
        "log: $(tail -n 5 "$tmp/$tag.log")"
    [ "$cst" -gt 1 ] &&
      setup_error "SC29 ($tag): the client failed before producing a verdict (exit $cst)" \
        "client stderr: $(tail -n 5 "$tmp/$tag.client.err" 2>/dev/null)"
    # O1: every exchange answered exactly once, byte-for-byte.
    [ "$(tail -1 "$tmp/$tag.client")" = "sc29client|ok=8/8" ] &&
      [ "$(grep -c 'ok=0' "$tmp/$tag.client")" -eq 0 ] ||
      fail "SC29 Then (O1) [$tag]: an exchange lost or doubled its answer" \
        "client: $(tail -n 3 "$tmp/$tag.client")"
    # The records, shape-checked before they are read: eight childStepTid+parentParked, eight resumeTid.
    mapfile -t child_tids < <(grep -o 'sc29|childStepTid=[0-9]*' "$tmp/$tag.log" | cut -d= -f2)
    mapfile -t parked_vals < <(grep -o 'parentParked=[0-9]*' "$tmp/$tag.log" | cut -d= -f2)
    mapfile -t resume_tids < <(grep -o 'sc29|resumeTid=[0-9]*' "$tmp/$tag.log" | cut -d= -f2)
    [ "${#child_tids[@]}" -eq 8 ] && [ "${#parked_vals[@]}" -eq 8 ] && [ "${#resume_tids[@]}" -eq 8 ] ||
      setup_error "SC29 ($tag): the tid records are not eight childStepTid+parentParked and eight resumeTid" \
        "childStepTid: ${#child_tids[@]}, parentParked: ${#parked_vals[@]}, resumeTid: ${#resume_tids[@]}" \
        "a defect of the invocation, not the SC29 Then"
    line="$(grep '^sc29|carrierTids=' "$tmp/$tag.log" | head -1)"
    bound_field held heldAfter "$line" "SC29 ($tag) closing record"
    bound_field outcome outcome "$line" "SC29 ($tag) closing record"
    tids="$(field carrierTids "$line")" ||
      setup_error "SC29 ($tag): the closing record has no single carrierTids field" "record: [$line]"
    tids_csv="$(printf '%s' "$tids" | tr -d '[] ')"
    IFS=',' read -r -a tid_arr <<<"$tids_csv"
    distinct="$(printf '%s\n' "${tid_arr[@]}" | sort -u | grep -c '^')"
    [ "$distinct" -eq "$workers" ] ||
      fail "SC29 Then (O4 control) [$tag]: the carrier-count detector did not read $workers carriers" \
        "carrierTids=$tids distinct=$distinct"
    # O2: resume thread == child completion thread, at a parked wait, inside the carriers' tid set.
    for k in 0 1 2 3 4 5 6 7; do
      [ "${resume_tids[$k]}" = "${child_tids[$k]}" ] ||
        fail "SC29 Then (O2) [$tag]: the parent did not resume on the child's own completion thread (exchange $((k + 1)))" \
          "childStepTid=${child_tids[$k]} resumeTid=${resume_tids[$k]}"
      # The parked reading is a multi-carrier observable: it counts waiters parked in the shared cell's
      # wait, and a suspended spawn-await parent registers nothing there by design (the no-cell resume
      # path), so the P = 1 control arm deterministically reads 0 — the sole carrier is running the
      # child's completing step at the observe instant and the runCarriersWait caller polls instead of
      # parking. That arm proves pairing and exactly-once, not the parked arrival.
      if [ "$workers" -ge 2 ]; then
        [ "${parked_vals[$k]}" -ge 1 ] ||
          fail "SC29 Then (O2) [$tag]: the completion did not arrive at a parked wait (exchange $((k + 1)))" \
            "parentParked=${parked_vals[$k]} — the parent is suspended at the spawn-await await, so a zero reading means it was not parked"
      fi
      found=no
      for tid in "${tid_arr[@]}"; do [ "$tid" = "${resume_tids[$k]}" ] && found=yes; done
      [ "$found" = yes ] ||
        fail "SC29 Then (O2) [$tag]: a resume tid is not one of the carriers' recorded tids (exchange $((k + 1)))" \
          "resumeTid=${resume_tids[$k]} carrierTids=$tids"
    done
    # O3: the run returned with nothing held and the served outcome ok.
    [ "$held" = "0" ] ||
      fail "SC29 Then (O3) [$tag]: the run returned with work held" "heldAfter=$held"
    [ "$outcome" = "ok" ] ||
      fail "SC29 Then (O3) [$tag]: the served outcome was not ok" "outcome=$outcome"
  }
  run_sc29_arm 8399 3 three
  run_sc29_arm 8400 1 one
  printf 'SC29 ok: 8/8 byte-exact exchanges on 3 carriers and on the P=1 control; every resume == its child completion tid, at a parked wait, inside the carriers'"'"' tid set; heldAfter=0, outcome=ok on both arms\n'
}

check_sc30() {
  local tmp=/tmp/sc30 out status line tf mf w
  local -a recs
  rm -rf "$tmp"; mkdir -p "$tmp"
  cat >"$tmp/caller.lean" <<'LEAN'
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Async

open LeanIn

namespace Sc30Caller

private def offset (ms : Nat) : Std.Time.Millisecond.Offset := Std.Time.Millisecond.Offset.ofNat ms

-- The machine-completion arm: a spawned wrapper child that sleeps the stated virtual delay on the
-- harness clock, then resolves the shared first-wins cell with its payload.
async def amSelTimerChild (c : Unit) (clock : LeanIn.Runtime.Clock)
    (resultCell : LeanIn.Runtime.RawCell ByteArray) (payload : ByteArray) : Unit := do
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 20)
  await (LeanIn.Runtime.RawCell.resolve resultCell payload)
  return ()

-- The racing body: one shared first-wins cell; the machine arm is a spawned wrapper child, the timer
-- arm is the first-class timer armed directly (no wrapper machine). The winner is read once, the
-- child's own outcome is joined (the loser's fate), the timer's retirement action is run, and the
-- pending count and instant are read at the record.
async def amSelectTimer (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (cancel : LeanIn.Task.Cancel) (timerMs : Nat) : ByteArray := do
  let resultCell : LeanIn.Runtime.RawCell ByteArray := await (LeanIn.Runtime.RawCell.new)
  let childCell := await (amSelTimerChild.spawn push () clock resultCell "MACHINE".toUTF8)
  let retire := await (LeanIn.Runtime.timerRaw push clock (offset timerMs) cancel resultCell "TIMER".toUTF8)
  let winner : ByteArray := await (LeanIn.Runtime.RawCell.await resultCell)
  let childOutcome : Except IO.Error Unit := await (LeanIn.Runtime.RawCell.await childCell)
  let outcomeText :=
    match childOutcome with
    | .ok _ => "ok:unit"
    | .error e => s!"error:{e}"
  -- the winner is printed as its decoded text form, so the record's winner field reads the arm payload
  -- the Then binds (TIMER/MACHINE), not the ByteArray's bracketed numeric rendering
  let winnerText :=
    if winner == "TIMER".toUTF8 then "TIMER"
    else if winner == "MACHINE".toUTF8 then "MACHINE"
    else "other"
  (do
    let _retired ← retire
    let pending ← Runtime.HarnessClock.pending hc
    let now ← Runtime.HarnessClock.now hc
    IO.println s!"sc30|winner={winnerText}|childOutcome={outcomeText}|pendingAfter={pending}|now={now}|timerMs={timerMs}"
    (← IO.getStdout).flush)
  return winner

-- One clause on its own executor, harness clock and virtual driver.
def runClause (timerMs : Nat) : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let cancel ← LeanIn.Task.Cancel.new
  let push := Runtime.sharedPush e
  let _winner ← Runtime.runVirtual hc e (amSelectTimer () push hc clock cancel timerMs)

def run : IO UInt32 := do
  runClause 5
  runClause 50
  return 0

end Sc30Caller

def main : IO UInt32 := Sc30Caller.run
LEAN
  effect_caller_prepare "$tmp/caller.lean" "$tmp/sc30caller" "$tmp/caller" || exit 2
  out="$(timeout 120 "$tmp/sc30caller")"; status=$?
  if [ "$status" = 124 ]; then
    setup_error "SC30: the caller did not finish within its bound — a bounded wait, not a check result" \
      "the clauses never completed, so no record is asserted either way" \
      "output: $(printf '%s' "$out" | head -c 800)"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "SC30: the caller exited $status before producing both clause records" \
      "output: $(printf '%s' "$out" | head -c 800)"
  mapfile -t recs < <(grep '^sc30|' <<<"$out")
  [ "${#recs[@]}" -eq 2 ] ||
    setup_error "SC30: the clause records are not exactly two sc30| records" \
      "saw ${#recs[@]}" "a defect of the invocation, not the SC30 Then"
  for line in "${recs[@]}"; do
    w="$(field timerMs "$line")" ||
      setup_error "SC30: a clause record has no single timerMs field" "record: [$line]"
    case "$w" in
      5) tf="$line" ;;
      50) mf="$line" ;;
      *) setup_error "SC30: a clause record names an unexpected timerMs" "record: [$line]" ;;
    esac
  done
  [ -n "$tf" ] && [ -n "$mf" ] ||
    setup_error "SC30: the timer-first (timerMs=5) or machine-first (timerMs=50) record is missing" \
      "records: ${recs[*]}"
  # O1: timer-first — the timer wins at its instant; the machine arm is the loser, settling via its own
  # path with its own joined outcome, and the clock is drained at the record.
  [ "$(field winner "$tf")" = "TIMER" ] ||
    fail "SC30 Then (O1): the timer arm did not win the timer-first clause" "record: [$tf]"
  [ "$(field childOutcome "$tf")" = "ok:unit" ] ||
    fail "SC30 Then (O1): the losing machine arm's own outcome is missing or failed" \
      "record: [$tf] — the loser finishes via its own path later and its joined outcome is recorded"
  [ "$(field pendingAfter "$tf")" = "0" ] ||
    fail "SC30 Then (O1): the timer-first clause left a timer pending at the record" "record: [$tf]"
  [ "$(field now "$tf")" = "20000000" ] ||
    fail "SC30 Then (O1): the timer-first clause did not end at the loser's own instant" \
      "record: [$tf] — the run held until the child's 20 ms settle, the harness clock's nanoseconds"
  # O2: machine-first — the machine wins at its own instant; the timer's entry is retired before its due
  # (pendingAfter read at the record, before the 50 ms due), the fire inert.
  [ "$(field winner "$mf")" = "MACHINE" ] ||
    fail "SC30 Then (O2): the machine arm did not win the machine-first clause" "record: [$mf]"
  [ "$(field pendingAfter "$mf")" = "0" ] ||
    fail "SC30 Then (O2): the timer's wheel entry was not retired by the machine win" \
      "record: [$mf] — pendingAfter is read at the record, before the timer's 50 ms due"
  [ "$(field now "$mf")" = "20000000" ] ||
    fail "SC30 Then (O2): the machine-first clause did not end at the machine's own instant" \
      "record: [$mf] — the run returned at 20 ms without reaching the timer's 50 ms due"
  [ "$(field childOutcome "$mf")" = "ok:unit" ] ||
    fail "SC30 Then (O2): the winning machine arm's own outcome is missing or failed" "record: [$mf]"
  # Control: the winner field is a reading — the two clauses must read different winners.
  [ "$(field winner "$tf")" != "$(field winner "$mf")" ] ||
    fail "SC30 Then (control): both clauses read the same winner, so the winner field is not a reading" \
      "timer-first: [$tf] machine-first: [$mf]"
  printf 'SC30 ok: timer-first read winner=TIMER with the machine arm settling ok:unit via its own path (pendingAfter=0, now=20000000); machine-first read winner=MACHINE with the timer retired before its due (pendingAfter=0, now=20000000)\n'
}

check_sc31() {
  local tmp=/tmp/sc31 out status line dw bw sw sdw saw jw chw markers
  local -a recs
  rm -rf "$tmp"; mkdir -p "$tmp"
  cat >"$tmp/caller.lean" <<'LEAN'
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Async
import LeanIn.Task.Sync

open LeanIn
open LeanIn.Task.Sync

namespace Sc31Caller

private def offset (ms : Nat) : Std.Time.Millisecond.Offset := Std.Time.Millisecond.Offset.ofNat ms

-- The bounded suspension: a machine call whose child sleeps the stated delay on the harness clock and
-- completes with its payload, reporting its own terminal step (the loser-path marker).
async def amSlowChild (c : Unit) (clock : LeanIn.Runtime.Clock) (childMs : Nat)
    (payload : ByteArray) : ByteArray := do
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule (offset childMs))
  (do
    let tid ← IO.getTID
    IO.println s!"sc31|childDone={tid}"
    (← IO.getStdout).flush)
  return payload

-- The body: bound the machine-form suspension with `await (LeanIn.Runtime.timeoutRaw push clock d body)`,
-- record the instant the race returned and the pending count at that same point (before the grace,
-- and in the body-wins clause before the timer's due), then continue through a stated grace — the
-- loser's own path is given room — and print the clause record.
async def amTimeoutBody (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (wonAtRef : Std.Mutex (Option Nat)) (pendingRef : Std.Mutex (Option Nat))
    (timeoutMs : Nat) (childMs : Nat) : Option (Except IO.Error ByteArray) := do
  let res : Option (Except IO.Error ByteArray) :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset timeoutMs)
      (amSlowChild.run () clock childMs "PAYLOAD".toUTF8))
  (do
    let wonAt ← Runtime.HarnessClock.now hc
    let pending ← Runtime.HarnessClock.pending hc
    wonAtRef.atomically do set (some wonAt)
    pendingRef.atomically do set (some pending))
  let _grace : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 30)
  let outcomeText :=
    match res with
    | none => "none"
    | some (.ok bs) => if bs == "PAYLOAD".toUTF8 then "some:PAYLOAD" else s!"some:other:{bs.size}"
    | some (.error e) => s!"error:{e}"
  let clause := if childMs > timeoutMs then "deadlineWins" else "bodyWins"
  (do
    let wonAtOpt ← wonAtRef.atomically do get
    let pendingOpt ← pendingRef.atomically do get
    let now ← Runtime.HarnessClock.now hc
    IO.println s!"sc31|clause={clause}|outcome={outcomeText}|wonAt={wonAtOpt.getD 0}|pendingAfter={pendingOpt.getD 0}|now={now}|timeoutMs={timeoutMs}|childMs={childMs}"
    (← IO.getStdout).flush)
  return res

-- One clause on its own executor, harness clock and virtual driver.
def runClause (timeoutMs : Nat) (childMs : Nat) : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let push := Runtime.sharedPush e
  let wonAtRef ← Std.Mutex.new (none : Option Nat)
  let pendingRef ← Std.Mutex.new (none : Option Nat)
  let _res ← Runtime.runVirtual hc e
    (amTimeoutBody () push hc clock wonAtRef pendingRef timeoutMs childMs)

-- The bounded sleep suspension: the body is a `LeanIn.Runtime.Io.sleepRaw` arm — no child, no marker;
-- the record's childMs slot names the sleep's stated offset.
async def amTimeoutSleepBody (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (wonAtRef : Std.Mutex (Option Nat)) (pendingRef : Std.Mutex (Option Nat))
    (timeoutMs : Nat) (sleepMs : Nat) : Option Unit := do
  let res : Option Unit :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset timeoutMs)
      (LeanIn.Runtime.Io.sleepRaw clock.schedule (offset sleepMs)))
  (do
    let wonAt ← Runtime.HarnessClock.now hc
    let pending ← Runtime.HarnessClock.pending hc
    wonAtRef.atomically do set (some wonAt)
    pendingRef.atomically do set (some pending))
  let _grace : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 30)
  let outcomeText :=
    match res with
    | none => "none"
    | some _ => "some:unit"
  let clause := if sleepMs > timeoutMs then "sleepDeadlineWins" else "sleepWins"
  (do
    let wonAtOpt ← wonAtRef.atomically do get
    let pendingOpt ← pendingRef.atomically do get
    let now ← Runtime.HarnessClock.now hc
    IO.println s!"sc31|clause={clause}|outcome={outcomeText}|wonAt={wonAtOpt.getD 0}|pendingAfter={pendingOpt.getD 0}|now={now}|timeoutMs={timeoutMs}|childMs={sleepMs}"
    (← IO.getStdout).flush)
  return res

-- One sleep-body clause on its own executor, harness clock and virtual driver.
def runClauseSleep (timeoutMs : Nat) (sleepMs : Nat) : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let push := Runtime.sharedPush e
  let wonAtRef ← Std.Mutex.new (none : Option Nat)
  let pendingRef ← Std.Mutex.new (none : Option Nat)
  let _res ← Runtime.runVirtual hc e
    (amTimeoutSleepBody () push hc clock wonAtRef pendingRef timeoutMs sleepMs)

-- Clause five's child: sleeps the stated delay, reports its terminal step, returns the payload; the
-- spawn-await body starts it through the executor's inject.
async def sc31SAChild (c : Unit) (clock : LeanIn.Runtime.Clock) (childMs : Nat)
    (payload : ByteArray) : ByteArray := do
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule (offset childMs))
  (do
    let tid ← IO.getTID
    IO.println s!"sc31|childDone={tid}"
    (← IO.getStdout).flush)
  return payload

-- Clause five's body: a spawn-await suspension — the child starts through the executor's inject and the
-- parent parks on its direct-continuation resume.
async def amTimeoutSpawnAwaitBody (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (wonAtRef : Std.Mutex (Option Nat)) (pendingRef : Std.Mutex (Option Nat))
    (timeoutMs : Nat) (childMs : Nat) : Option (Except IO.Error ByteArray) := do
  let res : Option (Except IO.Error ByteArray) :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset timeoutMs)
      (sc31SAChild.spawnAwait push () clock childMs "PAYLOAD".toUTF8))
  (do
    let wonAt ← Runtime.HarnessClock.now hc
    let pending ← Runtime.HarnessClock.pending hc
    wonAtRef.atomically do set (some wonAt)
    pendingRef.atomically do set (some pending))
  let _grace : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 30)
  let outcomeText :=
    match res with
    | none => "none"
    | some (.ok bs) => if bs == "PAYLOAD".toUTF8 then "some:PAYLOAD" else s!"some:other:{bs.size}"
    | some (.error e) => s!"error:{e}"
  (do
    let wonAtOpt ← wonAtRef.atomically do get
    let pendingOpt ← pendingRef.atomically do get
    let now ← Runtime.HarnessClock.now hc
    IO.println s!"sc31|clause=spawnAwaitDeadlineWins|outcome={outcomeText}|wonAt={wonAtOpt.getD 0}|pendingAfter={pendingOpt.getD 0}|now={now}|timeoutMs={timeoutMs}|childMs={childMs}"
    (← IO.getStdout).flush)
  return res

-- Clause six's child: the same shape, started through the typed spawn spelling; its later completion
-- resolves the spawn cell the deadline-won join body had registered on.
async def sc31JoinChild (c : Unit) (clock : LeanIn.Runtime.Clock) (childMs : Nat)
    (payload : ByteArray) : ByteArray := do
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule (offset childMs))
  (do
    let tid ← IO.getTID
    IO.println s!"sc31|childDone={tid}"
    (← IO.getStdout).flush)
  return payload

-- Clause six's body: a join suspension over the spawn cell of a child that sleeps past the deadline.
async def amTimeoutJoinBody (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (wonAtRef : Std.Mutex (Option Nat)) (pendingRef : Std.Mutex (Option Nat))
    (timeoutMs : Nat) (childMs : Nat) : Option (Except IO.Error ByteArray) := do
  let childCell := await (sc31JoinChild.spawn push () clock childMs "PAYLOAD".toUTF8)
  let res : Option (Except IO.Error ByteArray) :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset timeoutMs)
      (LeanIn.Runtime.RawCell.await childCell))
  (do
    let wonAt ← Runtime.HarnessClock.now hc
    let pending ← Runtime.HarnessClock.pending hc
    wonAtRef.atomically do set (some wonAt)
    pendingRef.atomically do set (some pending))
  let _grace : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 30)
  let outcomeText :=
    match res with
    | none => "none"
    | some (.ok bs) => if bs == "PAYLOAD".toUTF8 then "some:PAYLOAD" else s!"some:other:{bs.size}"
    | some (.error e) => s!"error:{e}"
  (do
    let wonAtOpt ← wonAtRef.atomically do get
    let pendingOpt ← pendingRef.atomically do get
    let now ← Runtime.HarnessClock.now hc
    IO.println s!"sc31|clause=joinDeadlineWins|outcome={outcomeText}|wonAt={wonAtOpt.getD 0}|pendingAfter={pendingOpt.getD 0}|now={now}|timeoutMs={timeoutMs}|childMs={childMs}"
    (← IO.getStdout).flush)
  return res

-- Render a receive result and a raced receive result (the channel clause's outcome field).
def recvText (r : LeanIn.Task.Sync.RecvResult Nat) : String :=
  match r with
  | LeanIn.Task.Sync.RecvResult.value v => s!"value:{v}"
  | LeanIn.Task.Sync.RecvResult.empty => "empty"
  | LeanIn.Task.Sync.RecvResult.closed => "closed"

def recvOutcomeText (r : Option (LeanIn.Task.Sync.RecvResult Nat)) : String :=
  match r with
  | none => "none"
  | some v => s!"some:{recvText v}"

-- Clause seven's body: a channel receive suspension with no sender at arm time. After the deadline
-- wins, the still-registered loser waiter consumes a later send (the AR2 idiom): the send enqueues the
-- value and wakes the loser waiter through its recorded no-owner route, and this body's settle sleep
-- lets the driver serve that wake so the loser's retry dequeues inside its own step — the queue probe
-- then reads empty; a value still queued at the probe is the withdrawn-registration red.
async def amTimeoutChannelBody (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (ch : LeanIn.Task.Sync.Channel Nat)
    (wonAtRef : Std.Mutex (Option Nat)) (pendingRef : Std.Mutex (Option Nat))
    (timeoutMs : Nat) : Option (LeanIn.Task.Sync.RecvResult Nat) := do
  let res : Option (LeanIn.Task.Sync.RecvResult Nat) :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset timeoutMs)
      (LeanIn.Async.awaitOp push (Channel.recv ch)))
  (do
    let wonAt ← Runtime.HarnessClock.now hc
    let pending ← Runtime.HarnessClock.pending hc
    wonAtRef.atomically do set (some wonAt)
    pendingRef.atomically do set (some pending))
  let sent1 := await (LeanIn.Async.awaitOp push (Channel.send ch 41))
  let sent1Text :=
    match sent1 with
    | LeanIn.Task.Sync.SendResult.sent => "sent"
    | LeanIn.Task.Sync.SendResult.full => "full"
    | LeanIn.Task.Sync.SendResult.closed => "closed"
  -- a send enqueues and wakes every registered receiver through its recorded route (a receiver dequeues
  -- only inside its own step), so the loser waiter's wake is an executor item: the settle sleep lets the
  -- driver serve it and the loser's retry dequeue the value before this body probes the queue
  let _settle : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 10)
  (do
    let queueProbe ← LeanIn.Task.Sync.Channel.tryRecv ch push
    let wonAtOpt ← wonAtRef.atomically do get
    let pendingOpt ← pendingRef.atomically do get
    let now ← Runtime.HarnessClock.now hc
    IO.println s!"sc31|clause=channelDeadlineWins|outcome={recvOutcomeText res}|wonAt={wonAtOpt.getD 0}|pendingAfter={pendingOpt.getD 0}|now={now}|timeoutMs={timeoutMs}|childMs=0"
    IO.println s!"sc31witness|clause=channelDeadlineWins|send1={sent1Text}|queueProbe={recvText queueProbe}"
    (← IO.getStdout).flush)
  return res

-- One clause on its own executor, harness clock and virtual driver (spawn-await / join bodies).
def runClauseSpawnAwait (timeoutMs : Nat) (childMs : Nat) : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let push := Runtime.sharedPush e
  let wonAtRef ← Std.Mutex.new (none : Option Nat)
  let pendingRef ← Std.Mutex.new (none : Option Nat)
  let _res ← Runtime.runVirtual hc e
    (amTimeoutSpawnAwaitBody () push hc clock wonAtRef pendingRef timeoutMs childMs)

def runClauseJoin (timeoutMs : Nat) (childMs : Nat) : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let push := Runtime.sharedPush e
  let wonAtRef ← Std.Mutex.new (none : Option Nat)
  let pendingRef ← Std.Mutex.new (none : Option Nat)
  let _res ← Runtime.runVirtual hc e
    (amTimeoutJoinBody () push hc clock wonAtRef pendingRef timeoutMs childMs)

def runClauseChannel (timeoutMs : Nat) : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let push := Runtime.sharedPush e
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let wonAtRef ← Std.Mutex.new (none : Option Nat)
  let pendingRef ← Std.Mutex.new (none : Option Nat)
  let _res ← Runtime.runVirtual hc e
    (amTimeoutChannelBody () push hc clock ch wonAtRef pendingRef timeoutMs)

def run : IO UInt32 := do
  runClause 5 20
  runClause 5 2
  runClauseSleep 5 2
  runClauseSleep 5 20
  runClauseSpawnAwait 5 20
  runClauseJoin 5 20
  runClauseChannel 5
  return 0

end Sc31Caller

def main : IO UInt32 := Sc31Caller.run
LEAN
  effect_caller_prepare "$tmp/caller.lean" "$tmp/sc31caller" "$tmp/caller" || exit 2
  out="$(timeout 120 "$tmp/sc31caller")"; status=$?
  if [ "$status" = 124 ]; then
    setup_error "SC31: the caller did not finish within its bound — a bounded wait, not a check result" \
      "the clauses never completed, so no record is asserted either way" \
      "output: $(printf '%s' "$out" | head -c 800)"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "SC31: the caller exited $status before producing the clause records" \
      "output: $(printf '%s' "$out" | head -c 800)"
  # The loser-path markers: one child per completing clause (one, two, five, six), each completing exactly
  # once; the sleep and channel bodies have no child.
  markers="$(grep -c '^sc31|childDone=' <<<"$out")"
  [ "$markers" -eq 4 ] ||
    fail "SC31 Then (O3): the children did not each complete exactly once" \
      "childDone markers: $markers, expected 4 (one child per completing child — clauses one, two, five and six; the sleep and channel bodies have no child)" \
      "a doubled marker is a second settle of a raced child; a missing one is a loser that never settled via its own path"
  mapfile -t recs < <(grep '^sc31|clause=' <<<"$out")
  [ "${#recs[@]}" -eq 7 ] ||
    setup_error "SC31: the clause records are not exactly seven sc31| records" \
      "saw ${#recs[@]}" "a defect of the invocation, not the SC31 Then"
  for line in "${recs[@]}"; do
    w="$(field clause "$line")" ||
      setup_error "SC31: a clause record has no single clause field" "record: [$line]"
    case "$w" in
      deadlineWins) dw="$line" ;;
      bodyWins) bw="$line" ;;
      sleepWins) sw="$line" ;;
      sleepDeadlineWins) sdw="$line" ;;
      spawnAwaitDeadlineWins) saw="$line" ;;
      joinDeadlineWins) jw="$line" ;;
      channelDeadlineWins) chw="$line" ;;
      *) setup_error "SC31: a clause record names an unexpected clause" "record: [$line]" ;;
    esac
  done
  [ -n "$dw" ] && [ -n "$bw" ] && [ -n "$sw" ] && [ -n "$sdw" ] &&
    [ -n "$saw" ] && [ -n "$jw" ] && [ -n "$chw" ] ||
    setup_error "SC31: a clause record is missing" "records: ${recs[*]}"
  # O1: the deadline wins at its instant; the loser is not interrupted (its sleep entry still pending at
  # the deadline instant), nothing withdrawn, and the body continued through the stated grace.
  [ "$(field outcome "$dw")" = "none" ] ||
    fail "SC31 Then (O1): the deadline-wins clause did not read none" "record: [$dw]"
  [ "$(field wonAt "$dw")" = "5000000" ] ||
    fail "SC31 Then (O1): the deadline-wins clause did not return at the deadline's stated instant" \
      "record: [$dw] — the harness clock's nanoseconds for the 5 ms offset"
  [ "$(field pendingAfter "$dw")" = "1" ] ||
    fail "SC31 Then (O1): the loser's own sleep entry was not still pending at the deadline instant" \
      "record: [$dw] — the loser is not interrupted and its registration is not withdrawn"
  [ "$(field now "$dw")" = "35000000" ] ||
    fail "SC31 Then (O1): the body did not continue through the stated grace" \
      "record: [$dw] — the grace ends at 35 ms, the harness clock's nanoseconds"
  # O2: the body wins at the child's own instant, with the timer's entry retired before its due.
  [ "$(field outcome "$bw")" = "some:PAYLOAD" ] ||
    fail "SC31 Then (O2): the body-wins clause did not carry the child's payload" "record: [$bw]"
  [ "$(field wonAt "$bw")" = "2000000" ] ||
    fail "SC31 Then (O2): the body-wins clause did not return at the child's own instant" \
      "record: [$bw] — the harness clock's nanoseconds for the 2 ms child delay"
  [ "$(field pendingAfter "$bw")" = "0" ] ||
    fail "SC31 Then (O2): the timer's wheel entry was not retired eagerly by the body win" \
      "record: [$bw] — pendingAfter is read before the timer's 5 ms due"
  # O4: the sleep-body clauses — the sleep arm wins at its stated instant with the timer retired before
  # its due; the deadline arm wins at its instant with the sleep entry still pending (nothing withdrawn,
  # the sleep firing later inertly).
  [ "$(field outcome "$sw")" = "some:unit" ] ||
    fail "SC31 Then (O4): the sleep-wins clause did not read some:unit" "record: [$sw]"
  [ "$(field wonAt "$sw")" = "2000000" ] ||
    fail "SC31 Then (O4): the sleep-wins clause did not return at the sleep's stated instant" \
      "record: [$sw] — the harness clock's nanoseconds for the 2 ms sleep"
  [ "$(field pendingAfter "$sw")" = "0" ] ||
    fail "SC31 Then (O4): the timer's wheel entry was not retired eagerly by the sleep win" \
      "record: [$sw] — pendingAfter is read before the timer's 5 ms due"
  [ "$(field outcome "$sdw")" = "none" ] ||
    fail "SC31 Then (O4): the deadline-wins sleep clause did not read none" "record: [$sdw]"
  [ "$(field wonAt "$sdw")" = "5000000" ] ||
    fail "SC31 Then (O4): the deadline-wins sleep clause did not return at the deadline's stated instant" \
      "record: [$sdw] — the harness clock's nanoseconds for the 5 ms offset"
  [ "$(field pendingAfter "$sdw")" = "1" ] ||
    fail "SC31 Then (O4): the sleep entry was not still pending at the deadline instant" \
      "record: [$sdw] — the loser sleep is not interrupted and its registration is not withdrawn"
  [ "$(field now "$sdw")" = "35000000" ] ||
    fail "SC31 Then (O4): the body did not continue through the stated grace past the sleep's later inert fire" \
      "record: [$sdw] — the grace ends at 35 ms, the harness clock's nanoseconds"
  # O5: the spawn-await body — the deadline wins at its instant; the child's sleep entry is still pending
  # (nothing withdrawn); the child settles via its own path in the grace with no second resume.
  [ "$(field outcome "$saw")" = "none" ] ||
    fail "SC31 Then (O5): the spawn-await deadline-wins clause did not read none" "record: [$saw]"
  [ "$(field wonAt "$saw")" = "5000000" ] ||
    fail "SC31 Then (O5): the spawn-await deadline-wins clause did not return at the deadline's stated instant" \
      "record: [$saw] — the harness clock's nanoseconds for the 5 ms offset"
  [ "$(field pendingAfter "$saw")" = "1" ] ||
    fail "SC31 Then (O5): the spawn-awaited child's sleep entry was not still pending at the deadline instant" \
      "record: [$saw] — the loser child is not interrupted and its registration is not withdrawn"
  [ "$(field now "$saw")" = "35000000" ] ||
    fail "SC31 Then (O5): the body did not continue through the stated grace past the child's own-path settle" \
      "record: [$saw] — the grace ends at 35 ms, the harness clock's nanoseconds"
  # O6: the join body — the same protocol over the spawn cell of a child that sleeps past the deadline;
  # the child's later completion resolves the cell, but the resolved race makes it a no-op.
  [ "$(field outcome "$jw")" = "none" ] ||
    fail "SC31 Then (O6): the join deadline-wins clause did not read none" "record: [$jw]"
  [ "$(field wonAt "$jw")" = "5000000" ] ||
    fail "SC31 Then (O6): the join deadline-wins clause did not return at the deadline's stated instant" \
      "record: [$jw] — the harness clock's nanoseconds for the 5 ms offset"
  [ "$(field pendingAfter "$jw")" = "1" ] ||
    fail "SC31 Then (O6): the join child's sleep entry was not still pending at the deadline instant" \
      "record: [$jw] — the loser child is not interrupted and its registration is not withdrawn"
  [ "$(field now "$jw")" = "35000000" ] ||
    fail "SC31 Then (O6): the body did not continue through the stated grace past the child's own-path settle" \
      "record: [$jw] — the grace ends at 35 ms, the harness clock's nanoseconds"
  # O7: the channel body — the deadline wins at its instant; the parked receiver stays live and consumes
  # the later send (the AR2 idiom), witnessed by the queue probe reading empty after the settle sleep.
  [ "$(field outcome "$chw")" = "none" ] ||
    fail "SC31 Then (O7): the channel deadline-wins clause did not read none" "record: [$chw]"
  [ "$(field wonAt "$chw")" = "5000000" ] ||
    fail "SC31 Then (O7): the channel deadline-wins clause did not return at the deadline's stated instant" \
      "record: [$chw] — the harness clock's nanoseconds for the 5 ms offset"
  [ "$(field pendingAfter "$chw")" = "0" ] ||
    fail "SC31 Then (O7): the channel clause left a timer pending at the record" \
      "record: [$chw] — the parked receiver is a channel registration, not a clock entry; its liveness is witnessed by the queue probe, not the pending count"
  local -a witness
  mapfile -t witness < <(grep '^sc31witness|clause=channelDeadlineWins' <<<"$out")
  [ "${#witness[@]}" -eq 1 ] ||
    setup_error "SC31: the channel clause's witness record is not exactly one sc31witness| record" \
      "saw ${#witness[@]}" "a defect of the invocation, not the SC31 Then"
  [ "$(field queueProbe "${witness[0]}")" = "empty" ] ||
    fail "SC31 Then (O7): the loser waiter did not consume the later send" \
      "witness: [${witness[0]}] — the queue probe must read empty: the send enqueued the value and woke the loser waiter through its recorded route, and only the loser's own retry could dequeue it while this body was parked on the settle sleep; value:41 would mean the loser's registration was withdrawn and nothing consumed the send"
  [ "$(field send1 "${witness[0]}")" = "sent" ] ||
    fail "SC31 Then (O7): the later send did not commit" "witness: [${witness[0]}]"
  # Control: the outcomes differ, and the two winning outcomes are different payloads — the outcome field
  # reads the body's own result, not a constant.
  [ "$(field outcome "$dw")" != "$(field outcome "$bw")" ] ||
    fail "SC31 Then (control): both machine-call clauses read the same outcome, so the outcome field is not a reading" \
      "deadlineWins: [$dw] bodyWins: [$bw]"
  [ "$(field outcome "$bw")" != "$(field outcome "$sw")" ] ||
    fail "SC31 Then (control): the machine-call and sleep-body wins read the same outcome" \
      "bodyWins: [$bw] sleepWins: [$sw]"
  printf 'SC31 ok: deadline-wins read none at wonAt=5000000 with the loser'"'"'s sleep entry still pending (pendingAfter=1) and the body through the grace to now=35000000; body-wins read some:PAYLOAD at wonAt=2000000 with the timer retired before its due (pendingAfter=0); sleep-wins read some:unit at wonAt=2000000 with the timer retired before its due (pendingAfter=0); sleep deadline-wins read none at wonAt=5000000 with the sleep entry still pending (pendingAfter=1) through the grace to now=35000000; spawn-await and join deadline-wins each read none at wonAt=5000000 with the loser'"'"'s suspension alive (pendingAfter=1) through the grace to now=35000000; channel deadline-wins read none at wonAt=5000000 with pendingAfter=0, the loser waiter'"'"'s consumption of the later send witnessed by the empty queue probe after the settle sleep; childDone markers one per completing child (clauses one, two, five, six)\n'
}

case "${1:-}" in
SC1) check_sc1 ;;
SC2) check_sc2 ;;
SC3) check_sc3 ;;
SC4) check_sc4 ;;
SC5) check_sc5 ;;
SC6) check_sc6 ;;
SC7) check_sc7 ;;
SC8) check_sc8 ;;
SC9) check_sc9 ;;
SC10) check_sc10 ;;
SC11) check_sc11 ;;
SC12) check_sc12 ;;
SC13) check_sc13 ;;
SC14) check_sc14 ;;
SC15) check_sc15 ;;
SC16) check_sc16 ;;
SC17) check_sc17 ;;
SC18) check_sc18 ;;
SC21) check_sc21 ;;
SC22) check_sc22 ;;
SC23) check_sc23 ;;
SC25) check_sc25 ;;
SC26) check_sc26 ;;
SC27) check_sc27 ;;
SC24) check_sc24 ;;
SC28) check_sc28 ;;
SC29) check_sc29 ;;
SC30) check_sc30 ;;
SC31) check_sc31 ;;
*)
  printf 'usage: bash tests/executor-contract.sh SC1|SC2|SC3|SC4|SC5|SC6|SC7|SC8|SC9|SC10|SC11|SC12|SC13|SC14|SC15|SC16|SC17|SC18|SC21|SC22|SC23|SC24|SC25|SC26|SC27|SC28|SC29|SC30|SC31\n' >&2
  exit 2
  ;;
esac

#!/usr/bin/env bash
#
# Focused model/fixture comparison for the lifetime model.
#
# The pure oracle in LeanIn/Test/LifetimeModel.lean computes the records its witness states project through
# the model transitions. This check runs that oracle once and compares its records with the real output of the
# existing fixtures, read-only:
#
#   LM1  NR1  — the raw-registration exact-ticket delivery projection.
#   LM2  PL1  — the owner-push no-wake projection.
#   LM3  PL2  — the foreign-push wake projection.
#   LM4  C4   — the ordinary-listener default-pump / exclusive-bind expectation.
#
# The fixtures keep their own assertions; a fixture that does not complete is a setup error here, because no
# trusted records were produced, and its own failure is reported by that fixture. A comparison mismatch is
# this check's assertion failure (exit 1). A comparator that accepts a changed field is a defect of this
# check (exit 2), never a silent pass: every field of every compared record, and every scalar equality (the
# LM1 exact counts and the LM4 address equality), is followed by its own same-run near-miss control through
# the same comparator that accepted the real pair.
#
# LM1's detector controls: the B-ticket prefix counter must find B's own `delivery|ticket=B|payload=B1`
# record, and the exact-record counter must find a positive exact record (A/A1 and B/B1) before the
# `delivery|ticket=B|payload=A1` count of zero is asserted. The C read control is the fixture's own gate
# control and is not used as the affirmative control for those B-specific detectors.
#
# Build the model modules before this check; the oracle imports their oleans:
#   nix develop -c lake build LeanIn.Model.Cell LeanIn.Model.OwnerLifetime LeanIn.Model.Ordering
#   nix develop -c bash tests/lifetime-model-contract.sh LM1-LM4
#
# The oracle is run directly because LeanIn/Test is outside the Lake library globs; `lake env lean --run` is
# the supported invocation, and `lake build LeanIn.Test.LifetimeModel` is not a Lake target.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_LIFETIME_WATCHDOG:-3600}"

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
cleanup() { rm -rf -- "$tmp"; }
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

# the comparator: the one relation every comparison below, including every mismatch control, uses.
same() { [ "$1" = "$2" ]; }

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — the record's single nonempty `key=` value; nonzero when the key is absent, repeated
# or empty, so a value is never bound from a neighbour or from the tail of a longer key.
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

require_field_var() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

is_nat() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

require_nat() {
  local what="$1" val="$2"
  is_nat "$val" || setup_error "$what is not a decimal count: [$val]"
}

require_nat_field_var() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  is_nat "$val" || setup_error "$what ($key) is not a decimal count: [$val]"
  printf -v "$var" '%s' "$val"
}

# record_same <expected> <actual> <field>... — true when every named field has one nonempty value on both
# sides and the comparator holds pairwise.
record_same() {
  local exp="$1" act="$2"
  shift 2
  local key e a
  for key in "$@"; do
    e="$(field "$key" "$exp")" || return 1
    a="$(field "$key" "$act")" || return 1
    same "$e" "$a" || return 1
  done
  return 0
}

expect_record() {
  local check="$1" exp="$2" act="$3"
  shift 3
  record_same "$exp" "$act" "$@" && return 0
  local detail="" key e a
  for key in "$@"; do
    e="$(field "$key" "$exp" 2>/dev/null || true)"
    a="$(field "$key" "$act" 2>/dev/null || true)"
    detail="$detail $key=[$e]/[$a]"
  done
  fail "$check: the fixture projection does not match the model-projected record" \
    "expected: $exp" \
    "actual:   $act" \
    "fields:$detail"
}

# expect_rejected <check> <expected> <mutated> <field>... — a per-comparison control: the same comparator that
# accepted the real pair must reject the changed field. If it does not, this check is vacuous and that is a
# defect of the check, not a pass.
expect_rejected() {
  local check="$1" exp="$2" act="$3"
  shift 3
  if record_same "$exp" "$act" "$@"; then
    setup_error "$check: the comparator accepted a mutated record; the comparison control is vacuous" \
      "expected: $exp" \
      "mutated:  $act"
  fi
}

# mutate_scalar <value> — a distinct nonempty near miss: the value with a nonempty marker appended.
mutate_scalar() { printf '%s~' "$1"; }

# mutate_field <record> <key> <value> — replace the record's `key=` value, keeping every other token.
mutate_field() {
  local rec="$1" key="$2" val="$3" tok out=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*) tok="$key=$val" ;;
    esac
    if [ -z "$out" ]; then out="$tok"; else out="$out|$tok"; fi
  done < <(tokens "$rec")
  printf '%s' "$out"
}

# expect_record_with_controls <check> <expected> <actual> <field>... — accept the real pair through
# record_same, then mutate every named field in turn and require the same comparator to reject each near miss.
expect_record_with_controls() {
  local check="$1" exp="$2" act="$3" key val mutated
  shift 3
  expect_record "$check" "$exp" "$act" "$@"
  for key in "$@"; do
    val="$(field "$key" "$act")" ||
      setup_error "$check: the real record has no single nonempty $key field to mutate" "record: [$act]"
    mutated="$(mutate_field "$act" "$key" "$(mutate_scalar "$val")")"
    expect_rejected "$check ($key)" "$exp" "$mutated" "$@"
  done
}

# expect_same <check> <what> <expected> <actual> — the scalar equality control: accept the real pair through
# `same`, then mutate the actual value to a distinct nonempty near miss and require `same` to reject it.
expect_same() {
  local check="$1" what="$2" exp="$3" act="$4" mutated
  same "$exp" "$act" ||
    fail "$check: $what does not match" "expected: $exp" "actual:   $act"
  mutated="$(mutate_scalar "$act")"
  same "$exp" "$mutated" &&
    setup_error "$check: the scalar comparator accepted a mutated value; the comparison control is vacuous" \
      "expected: $exp" \
      "mutated:  $mutated"
  return 0
}

# count_exact <file> <whole-line> — occurrences of the exact record line.
count_exact() { grep -cxF -- "$2" "$1" || true; }

# count_prefix <file> <prefix> — lines beginning with the prefix.
count_prefix() {
  awk -v p="$2" 'index($0, p) == 1 { n++ } END { print n + 0 }' "$1"
}

# read_record_at_prefix <var> <file> <prefix> <what> — set <var> to the single line beginning with the
# prefix. It writes through `printf -v` rather than stdout, so a setup error here exits this shell instead of a
# command-substitution subshell.
read_record_at_prefix() {
  local var="$1" file="$2" prefix="$3" what="$4" n line
  n="$(count_prefix "$file" "$prefix")"
  if [ "$n" -ne 1 ]; then
    setup_error "$what: expected exactly one record beginning with [$prefix], found $n" \
      "$(tail -n 20 "$file")"
  fi
  line="$(awk -v p="$prefix" 'index($0, p) == 1 { print; exit }' "$file")"
  printf -v "$var" '%s' "$line"
}

run_oracle() {
  timeout "$watchdog_seconds" lake env lean --run LeanIn/Test/LifetimeModel.lean \
    >"$tmp/oracle.log" 2>"$tmp/oracle.err" ||
    setup_error "the model oracle did not run; build the model modules first (lake build LeanIn.Model.Cell LeanIn.Model.OwnerLifetime LeanIn.Model.Ordering)" \
      "$(tail -n 20 "$tmp/oracle.err")"
  [ -s "$tmp/oracle.log" ] ||
    setup_error "the model oracle produced no records" "$(tail -n 20 "$tmp/oracle.err")"
}

read_oracle_record() {
  read_record_at_prefix "$1" "$tmp/oracle.log" "$2" "the model oracle"
}

run_fixture_nr1() {
  local status kept kept_real tmp_real
  TMPDIR="$tmp" NR_KEEP=1 timeout "$watchdog_seconds" bash tests/native-registration-contract.sh NR1 \
    >"$tmp/nr1.out" 2>"$tmp/nr1.err"
  status=$?
  kept="$(sed -n 's/^kept: //p' "$tmp/nr1.err" | tail -n 1)"
  if [ -n "$kept" ]; then
    # NR1's retained directory is created under the check's TMPDIR. Copy its records only after proving the
    # resolved path is below this invocation's temporary root; the EXIT cleanup removes the whole root, so this
    # check never removes a path the fixture printed and this shell did not constrain.
    tmp_real="$(realpath -m -- "$tmp")" ||
      setup_error "the check's temporary root does not resolve" "temporary root: $tmp"
    kept_real="$(realpath -m -- "$kept")" ||
      setup_error "NR1's retained path does not resolve" "kept: $kept"
    case "$kept_real" in
    "$tmp_real"/*) ;;
    *)
      setup_error "NR1 reported a retained path outside the check's temporary directory; not removing it" \
        "kept: $kept" \
        "resolved: $kept_real" \
        "temporary root: $tmp_real"
      ;;
    esac
    [ -f "$kept_real/records.log" ] && cp -- "$kept_real/records.log" "$tmp/nr1.records"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "the NR1 fixture did not complete, so it produced no trusted comparison records" \
      "exit: $status" \
      "$(tail -n 20 "$tmp/nr1.err")" \
      "$(tail -n 20 "$tmp/nr1.out")"
  fi
  [ -s "$tmp/nr1.records" ] ||
    setup_error "the NR1 fixture kept no records.log" "$(tail -n 20 "$tmp/nr1.err")"
}

run_fixture_pl() {
  local name="$1" status
  timeout "$watchdog_seconds" bash tests/pinned-lane-contract.sh "$name" \
    >"$tmp/$name.out" 2>"$tmp/$name.err"
  status=$?
  if [ "$status" -ne 0 ]; then
    setup_error "the $name fixture did not complete, so it produced no trusted comparison records" \
      "exit: $status" \
      "$(tail -n 20 "$tmp/$name.err")"
  fi
}

run_fixture_c4() {
  local status
  timeout "$watchdog_seconds" bash tests/per-loop-listener-contract.sh C4 \
    >"$tmp/C4.out" 2>"$tmp/C4.err"
  status=$?
  if [ "$status" -ne 0 ]; then
    setup_error "the C4 fixture did not complete, so it produced no trusted comparison records" \
      "exit: $status" \
      "$(tail -n 20 "$tmp/C4.err")"
  fi
}

# tid_role <tid> <owner-tid> — the fixture's reported thread is the owner's or a foreign one.
tid_role() {
  if same "$1" "$2"; then printf 'owner'; else printf 'foreign'; fi
}

run_lm1() {
  local then_exp post_exp a1_exp b1_exp ba_exp
  local then_act post_act
  local a1_model a1_fixture b1_model b1_fixture ba_model ba_fixture b_prefix
  local post_ba

  run_fixture_nr1

  read_oracle_record then_exp 'lm1|event=then|'
  read_oracle_record post_exp 'lm1|event=post|'
  read_oracle_record a1_exp 'lm1|delivery|ticket=A|payload=A1|'
  read_oracle_record b1_exp 'lm1|delivery|ticket=B|payload=B1|'
  read_oracle_record ba_exp 'lm1|delivery|ticket=B|payload=A1|'

  read_record_at_prefix then_act "$tmp/nr1.records" 'NR|NR1|event=then|' 'NR1'
  read_record_at_prefix post_act "$tmp/nr1.records" 'NR|NR1|event=post|' 'NR1'

  expect_record_with_controls "LM1 then" "$then_exp" "$then_act" a-exact b-delivery
  expect_record_with_controls "LM1 post" "$post_exp" "$post_act" b-exact b-a

  require_nat_field_var a1_model count "$a1_exp" 'the model A/A1 count'
  require_nat_field_var b1_model count "$b1_exp" 'the model B/B1 count'
  require_nat_field_var ba_model count "$ba_exp" 'the model B/A1 count'

  a1_fixture="$(count_exact "$tmp/nr1.records" 'NR|NR1|delivery|ticket=A|payload=A1')"
  b1_fixture="$(count_exact "$tmp/nr1.records" 'NR|NR1|delivery|ticket=B|payload=B1')"
  ba_fixture="$(count_exact "$tmp/nr1.records" 'NR|NR1|delivery|ticket=B|payload=A1')"
  b_prefix="$(count_prefix "$tmp/nr1.records" 'NR|NR1|delivery|ticket=B|')"

  expect_same "LM1" "the exact A/A1 delivery count" "$a1_model" "$a1_fixture"
  expect_same "LM1" "the exact B/B1 delivery count" "$b1_model" "$b1_fixture"

  # The detectors are live in this same invocation: the B-prefix counter finds B/B1, and the exact-record
  # counter finds positive exact records. Only after those controls is the B/A1 zero asserted.
  [ "$b_prefix" -ge 1 ] ||
    setup_error "LM1: the B-ticket prefix detector is not live; no delivery|ticket=B| record was found" \
      "records: $tmp/nr1.records"
  [ "$b1_fixture" -ge 1 ] ||
    setup_error "LM1: the exact-record detector is not live; no exact B/B1 record was found" \
      "records: $tmp/nr1.records"
  [ "$a1_fixture" -ge 1 ] ||
    setup_error "LM1: the exact-record detector is not live; no exact A/A1 record was found" \
      "records: $tmp/nr1.records"

  expect_same "LM1" "the exact B/A1 delivery count" "$ba_model" "$ba_fixture"
  require_nat_field_var post_ba b-a "$post_act" 'the NR1 post record'
  expect_same "LM1" "the NR1 b-a field and the B/A1 exact-record count" "$post_ba" "$ba_fixture"

  printf 'LM1: model projection matches the NR1 records\n'
}

run_lm2() {
  local exp act record before after accepted_loop
  local probe_recorded probe_returned control_delta
  local callback_worker owner_worker resume_worker
  local callback_tid_raw resume_tid_raw callback_tid resume_tid

  run_fixture_pl PL1
  read_record_at_prefix record "$tmp/PL1.out" 'pinned-lane-contract|PL1|' 'PL1'
  read_oracle_record exp 'lm2|owner-push|'

  require_nat_field_var before beforeOwner "$record" 'the PL1 summary'
  require_nat_field_var after afterOwner "$record" 'the PL1 summary'
  require_nat_field_var accepted_loop acceptedLoop "$record" 'the PL1 summary'
  require_field_var probe_recorded probeRecorded "$record" 'the PL1 summary'
  require_field_var probe_returned probeReturned "$record" 'the PL1 summary'
  require_nat_field_var control_delta controlDelta "$record" 'the PL1 summary'
  require_field_var callback_worker callbackWorker "$record" 'the PL1 summary'
  require_field_var owner_worker ownerWorker "$record" 'the PL1 summary'
  require_field_var resume_worker resumeWorker "$record" 'the PL1 summary'
  require_field_var callback_tid_raw callbackTid "$record" 'the PL1 summary'
  require_field_var resume_tid_raw resumeTid "$record" 'the PL1 summary'
  callback_tid="$(tid_role "$callback_tid_raw" "$accepted_loop")"
  resume_tid="$(tid_role "$resume_tid_raw" "$accepted_loop")"

  act="lm2|owner-push|broadcastDelta=$((after - before))|probeRecorded=$probe_recorded|probeReturned=$probe_returned|controlDelta=$control_delta|callbackWorker=$callback_worker|ownerWorker=$owner_worker|resumeWorker=$resume_worker|callbackTid=$callback_tid|resumeTid=$resume_tid"

  expect_record_with_controls "LM2" "$exp" "$act" \
    broadcastDelta probeRecorded probeReturned controlDelta \
    callbackWorker ownerWorker resumeWorker callbackTid resumeTid

  printf 'LM2: model projection matches the PL1 summary\n'
}

run_lm3() {
  local exp act record accepted_loop
  local broadcast_delta take_delta source_worker owner_worker resume_worker
  local source_tid_raw resume_tid_raw source_tid resume_tid

  run_fixture_pl PL2
  read_record_at_prefix record "$tmp/PL2.out" 'pinned-lane-contract|PL2|' 'PL2'
  read_oracle_record exp 'lm3|foreign-push|'

  require_nat_field_var accepted_loop acceptedLoop "$record" 'the PL2 summary'
  require_nat_field_var broadcast_delta broadcastDelta "$record" 'the PL2 summary'
  require_nat_field_var take_delta pinnedTakeDelta "$record" 'the PL2 summary'
  require_field_var source_worker sourceWorker "$record" 'the PL2 summary'
  require_field_var owner_worker ownerWorker "$record" 'the PL2 summary'
  require_field_var resume_worker resumeWorker "$record" 'the PL2 summary'
  require_field_var source_tid_raw fireTid "$record" 'the PL2 summary'
  require_field_var resume_tid_raw resumeTid "$record" 'the PL2 summary'
  source_tid="$(tid_role "$source_tid_raw" "$accepted_loop")"
  resume_tid="$(tid_role "$resume_tid_raw" "$accepted_loop")"

  act="lm3|foreign-push|broadcastDelta=$broadcast_delta|pinnedTakeDelta=$take_delta|sourceWorker=$source_worker|ownerWorker=$owner_worker|resumeWorker=$resume_worker|sourceTid=$source_tid|resumeTid=$resume_tid"

  expect_record_with_controls "LM3" "$exp" "$act" \
    broadcastDelta pinnedTakeDelta sourceWorker ownerWorker resumeWorker sourceTid resumeTid

  printf 'LM3: model projection matches the PL2 summary\n'
}

run_lm4() {
  local exp act listener_address bind_address
  local listener_count bind_count control_count
  local pump_field bind_field

  run_fixture_c4

  read_oracle_record exp 'lm4|socket-control|'

  listener_count="$(grep -c '^listener|address=127\.0\.0\.1:[0-9][0-9]*|pumpTid? = some [0-9][0-9]*$' "$tmp/C4.out" || true)"
  [ "$listener_count" -eq 1 ] ||
    setup_error "C4 did not print exactly one default-pump listener line (found $listener_count)" \
      "$(tail -n 20 "$tmp/C4.out")"
  listener_address="$(sed -n 's/^listener|address=\(127\.0\.0\.1:[0-9][0-9]*\)|pumpTid? = some [0-9][0-9]*$/\1/p' "$tmp/C4.out" | head -1)"
  [ -n "$listener_address" ] ||
    setup_error "C4's listener address and pump TID could not be parsed" "$(tail -n 20 "$tmp/C4.out")"

  bind_count="$(grep -c '^C4 exclusive-bind observation: bind failed with EADDRINUSE at 127\.0\.0\.1:[0-9][0-9]*$' "$tmp/C4.out" || true)"
  [ "$bind_count" -eq 1 ] ||
    setup_error "C4 did not print exactly one exclusive-bind EADDRINUSE line (found $bind_count)" \
      "$(tail -n 20 "$tmp/C4.out")"
  bind_address="$(sed -n 's/^C4 exclusive-bind observation: bind failed with EADDRINUSE at \(127\.0\.0\.1:[0-9][0-9]*\)$/\1/p' "$tmp/C4.out" | head -1)"
  [ -n "$bind_address" ] ||
    setup_error "C4's exclusive-bind address could not be parsed" "$(tail -n 20 "$tmp/C4.out")"

  # The fixture's separate reuseport positive control must have run in this invocation; it is what makes the
  # EADDRINUSE reading a control for exclusivity rather than a host without reuseport.
  control_count="$(grep -cF 'controls: both SO_REUSEADDR+SO_REUSEPORT sockets bound/listened' "$tmp/C4.out" || true)"
  [ "$control_count" -ge 1 ] ||
    setup_error "C4's separate reuseport positive control did not run in this invocation" \
      "$(tail -n 20 "$tmp/C4.out")"

  if [ -n "$listener_address" ]; then pump_field=present; else pump_field=absent; fi
  if [ -n "$bind_address" ]; then bind_field=EADDRINUSE; else bind_field=other; fi
  act="lm4|socket-control|defaultPump=$pump_field|exclusiveBind=$bind_field"

  expect_record_with_controls "LM4" "$exp" "$act" defaultPump exclusiveBind
  expect_same "LM4" "the ordinary listener address and the exclusive-bind address" \
    "$listener_address" "$bind_address"

  printf 'LM4: model expectation matches the C4 lines\n'
}

readonly selector="${1:-}"
case "$selector" in
LM1 | LM2 | LM3 | LM4 | LM1-LM4) ;;
*)
  setup_error "usage: $0 LM1|LM2|LM3|LM4|LM1-LM4" \
    "the model modules must be built first: lake build LeanIn.Model.Cell LeanIn.Model.OwnerLifetime LeanIn.Model.Ordering"
  ;;
esac

run_oracle

case "$selector" in
LM1) run_lm1 ;;
LM2) run_lm2 ;;
LM3) run_lm3 ;;
LM4) run_lm4 ;;
LM1-LM4)
  run_lm1
  run_lm2
  run_lm3
  run_lm4
  ;;
esac

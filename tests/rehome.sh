#!/usr/bin/env bash
#
# Rehome contract for accepted connections. See tests/rehome.md.
#
# Build the executable once in a clean checkout, then run one or more scenarios:
#
#   nix develop -c lake build rehomeTest
#   nix develop -c bash tests/rehome.sh RH1 RH2 RH3 RH4 RH5 RH6 RH7 RH8 RH9 RH10 RH10a RH11 RH12 RH13 RH14 RH15 RH16 RH18 RH19 RH20
#   nix develop -c bash tests/rehome.sh RP2
#   nix develop -c bash tests/rehome.sh RP3
#
# RH1: idle-but-live source and target loops; both owners are parked in their executors before the move,
# the move wakes both, and it reports the target as the moved connection's loop.
# RH2: a fresh connection is moved to the caller's own loop; the moved connection reads the peer's request,
# and the original handle refuses further reads and writes.
# RH3: a connection that has already read is refused, and the original connection reads the second payload.
# RH4: a target whose loop is stopped refuses the move.
# RH5: a target whose accept side is stopped refuses the move, and the original connection still carries one
# request/read/reply round trip.
# RH6: a target whose submission queue is filled to the production MAX_SUBMIT refuses the move, and the
# original connection still carries one round trip.
# RH7: under ulimit -n 256, completed public connect/accept pairs are retained until the next public connect
# returns actual EMFILE with no accept pending; the move then fails at descriptor duplication while every pair
# and the source connection are still held, and the explicit close of every pair precedes the source round trip.
# RH8: a move to the connection's own loop is refused, and the independently captured loop owners agree.
# RH9: a connection that has already written is refused, and the peer receives exactly the written bytes.
# RH10: a target whose public listener has accepted and retained MAX_CONN live connections refuses the move
# with the slot-full error, and the original connection still carries one round trip.
# RH10a: the same full table refuses one fresh public accept with the exact Io.noSlot text; this is the
# reachable status-0 EV_NO_SLOT control.
# RH11: with the source owner parked and MAX_SUBMIT - 1 entries pending, the public move is refused before
# the target adopts, and the original connection serves after the queue drains.
# RH12: a retained connection whose source owner has been released refuses the move without hanging.
# RH13: with two fresh connections, the two serialized source-admission orders are exercised: a move
# admitted while the owner is gated makes an explicit close fail ordinarily and then completes; a close
# admitted first completes while the queued move refuses with the exact close-specific error and the peer
# sees EOF.
# RH14: a target loop created through public newUnbound and never bound refuses the move with the exact
# missing-owner error while the source owner is gated, and the source round trip then succeeds.
# RH15/RH16: a listener whose thread-registry entry was replaced refuses a foreign public accept (and the
# raw callback form) with the exact missing-owner error and a completed record; the completed typed error
# carries no Conn, so its outcome is what is asserted.
# RH18: two public accepts admitted in order while the owner is held receive peers A and B in that order.
# RH19: cancellation before source apply settles with the sentinel and leaves the source usable; the
# target is then filled to the C-derived capacity; a move cancelled after the target admitted the source
# commit but before delivery still yields ok with the moved loop and a usable moved Conn; the same ordered
# drive gate followed by the source worker's own stop and exit also yields the single ok outcome with a
# usable moved target Conn; the same gate followed by the target worker's own finish before the source is
# released yields a typed refusal after the target native free closed the adopted handle, the peer then
# seeing end of stream; the caller-cancellation case also reuses the source slot, closing the original Conn
# and letting a later public accept on that fresh source loop take the freed slot while the caller's
# one-worker executor is held, and must still select the same cell's .ok moved and target round trip with an
# accept naming the source loop; a pinned outbound Conn from Io.connectPinnedChecked keeps pinsOwner? true and
# delivers on its original pinned source-owner route after rehome while serving the target round trip; a
# pinned-outbound move held at its delivery reservation accepts the target worker's own finish request, then
# the same continuation selects .ok moved through the preserved route and completes the target round trip
# before the worker join; the in-drive conn=0 path has no deterministic public trigger or phase seam; a
# later cancel of the settled delivered task is ordinary cancellation and leaves the moved Conn
# unchanged; the default-context pump is present before listener close and is retired through the public
# takeover/releaseDriver handoff until pumpTid? reports none, after which the default source restarts and
# serves the exact default operands; a composed move whose post-`.ok moved` continuation acknowledges a
# public parked Join and then waits on a separate public gate must still publish the same cell's .ok moved
# after a public cancellation is issued while the gate holds it, observed by awaiting that same public cell
# for the eventual publication and reading it again afterwards, and the returned Conn must still serve the
# target round trip.
# RH20: a foreign thread invokes the private fixture-local alias in LeanIn/Exe/RehomeTest.lean, which wraps
# the existing public CarrierLoop.stop, to reach the loop's stop path while the loop's owner is a different
# thread; the call returns the typed owner-required refusal before any stop effect, then the owner stops and
# releases the loop normally, and its executor holds no work or parked waiter afterwards.
# RH21: a fresh Conn accepted through public Listener.accept from a plain listener on a distinct source loop is
# rehomed before any read or write to the caller's target loop, then served with Conn.servePinned from that
# target loop's registered owner lane; the moved Conn.acceptedLoopId?, the handler's PinnedConn.acceptedLoopId?
# and its entry thread all name the target owner, and the loopback peer's request/reply round trip returns the
# exact reply.
# RP2: a default-context pump failure staged through the public test seam settles the pending move with the
# typed settlement prefix and leaves the original connection serving its own round trip after the rollback;
# the next move starts a fresh pump, reaches the target loop with its target round trip, and the settled
# second move's cell read by the same Join.value? detector is the affirmative control for the pending-cell
# detector on the first move.
# RP3: a default-context pump failure after a move's target adoption was admitted settles the waiting finish
# registration and a second parked move with the typed settlement prefix; the first connection's peer reads
# end of stream once the fresh pump drains the queued commit and the target drive services the settlement's
# queued close while the target loop stays live, and a restart rehome plus echo round trip on a fresh
# default-source connection is the settled-cell affirmative control.
#
# The shell derives MAX_CONN and MAX_SUBMIT from c/netuv.c and passes them as REHOME_MAX_CONN and
# REHOME_MAX_SUBMIT; no capacity is copied into the fixture. Exit 0 when every selected record holds, 1
# when a selected scenario's own Then fails, and 2 on a setup error (a missing binary, an unreadable
# capacity, a run that does not complete, or an absent, repeated or malformed record).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario_ids=(RH1 RH2 RH3 RH4 RH5 RH6 RH7 RH8 RH9 RH10 RH10a RH11 RH12 RH13 RH14 RH15 RH16 RH18 RH19 RH20 RH21 RP2 RP3)
readonly default_scenario_ids=(RH1 RH2 RH3 RH4 RH5 RH6 RH8 RH9 RH10 RH10a RH11 RH12 RH13 RH14 RH15 RH16 RH18 RH19 RH20)
readonly binary="$repo_root/.lake/build/bin/rehomeTest"
readonly watchdog="${LEANIN_REHOME_WATCHDOG:-600}"
readonly rh7_fd_limit=256

case "${1:-}" in
  -h | --help)
    printf 'usage: %s [SCENARIO ...]\n' "$0"
    printf 'union: %s\n' "${default_scenario_ids[*]}"
    exit 0
    ;;
esac

setup_error() {
  printf 'rehome: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

[[ -f c/netuv.c ]] || setup_error "c/netuv.c is absent"
[[ -f LeanIn/Exe/RehomeTest.lean ]] || setup_error "LeanIn/Exe/RehomeTest.lean is absent"
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -x "$binary" ]] ||
  setup_error "rehomeTest is absent" "run 'nix develop -c lake build rehomeTest' first"

# capacity_value is set by read_capacity in this shell, so a failed lookup exits the script rather than a
# command-substitution subshell.
capacity_value=""
read_capacity() {
  local name="$1" values count
  values="$(awk -v n="$name" '$1 == "#define" && $2 == n { print $3 }' c/netuv.c)"
  count="$(printf '%s\n' "$values" | sed '/^$/d' | wc -l | tr -d ' ')"
  [ "$count" -eq 1 ] || setup_error "c/netuv.c must define $name exactly once (found $count)"
  case "$values" in
    '' | *[!0-9]*) setup_error "c/netuv.c $name is not a decimal capacity: '$values'" ;;
  esac
  [ "$values" -gt 0 ] || setup_error "c/netuv.c $name is not positive: '$values'"
  capacity_value="$values"
}

read_capacity MAX_CONN
readonly max_conn="$capacity_value"
read_capacity MAX_SUBMIT
readonly max_submit="$capacity_value"
export REHOME_MAX_CONN="$max_conn" REHOME_MAX_SUBMIT="$max_submit" REHOME_FD_LIMIT="$rh7_fd_limit"

hex_of() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
byte_len() { printf '%s' "$1" | wc -c | tr -d ' '; }

# The peer protocol literals each record's hex and length fields are bound against.
readonly lit_rh2_request=$'rh2-request\n'
readonly lit_rh3_first=$'rh3-first\n'
readonly lit_rh3_second=$'rh3-second\n'
readonly lit_rh5_request=$'rh5-request\n'
readonly lit_rh5_reply=$'rh5-reply\n'
readonly lit_rh6_request=$'rh6-request\n'
readonly lit_rh6_reply=$'rh6-reply\n'
readonly lit_rh7_request=$'rh7-request\n'
readonly lit_rh7_reply=$'rh7-reply\n'
readonly lit_rh9_written=$'rh9-write\n'
readonly lit_rh10_request=$'rh10-request\n'
readonly lit_rh10_reply=$'rh10-reply\n'
readonly lit_rh13_request=$'rh13-request\n'
readonly lit_rh13_reply=$'rh13-reply\n'
readonly lit_rh14_request=$'rh14-request\n'
readonly lit_rh14_reply=$'rh14-reply\n'
readonly lit_rh19_request=$'rh19-request\n'
readonly lit_rh19_reply=$'rh19-reply\n'
readonly lit_rh19_moved_request=$'rh19-moved-request\n'
readonly lit_rh19_moved_reply=$'rh19-moved-reply\n'
readonly lit_rh19_post_commit_request=$'rh19-post-commit-request\n'
readonly lit_rh19_post_commit_reply=$'rh19-post-commit-reply\n'
readonly lit_rh19_reuse_request=$'rh19-reuse-request\n'
readonly lit_rh19_reuse_reply=$'rh19-reuse-reply\n'
readonly lit_rh19_post_teardown_request=$'rh19-post-teardown-request\n'
readonly lit_rh19_post_teardown_reply=$'rh19-post-teardown-reply\n'
readonly lit_rh19_pinned_request=$'rh19-pinned-request\n'
readonly lit_rh19_pinned_reply=$'rh19-pinned-reply\n'
readonly lit_rh19_composed_request=$'rh19-composed-request\n'
readonly lit_rh19_composed_reply=$'rh19-composed-reply\n'
readonly lit_rh19_default_request=$'rh19-default-request\n'
readonly lit_rh19_default_reply=$'rh19-default-reply\n'
readonly lit_rh21_request=$'rh21-request\n'
readonly lit_rh21_reply=$'rh21-reply\n'
readonly lit_rp2_old_request=$'rp2-old-request\n'
readonly lit_rp2_old_reply=$'rp2-old-reply\n'
readonly lit_rp2_moved_request=$'rp2-moved-request\n'
readonly lit_rp2_moved_reply=$'rp2-moved-reply\n'
readonly lit_rp3_restart_request=$'rp3-restart-request\n'
readonly lit_rp3_restart_reply=$'rp3-restart-reply\n'
readonly lit_tag_a='A'
readonly lit_tag_b='B'

hex_rh2_request="$(hex_of "$lit_rh2_request")"
hex_rh3_first="$(hex_of "$lit_rh3_first")"
hex_rh3_second="$(hex_of "$lit_rh3_second")"
hex_rh5_request="$(hex_of "$lit_rh5_request")"
hex_rh5_reply="$(hex_of "$lit_rh5_reply")"
hex_rh6_request="$(hex_of "$lit_rh6_request")"
hex_rh6_reply="$(hex_of "$lit_rh6_reply")"
hex_rh7_request="$(hex_of "$lit_rh7_request")"
hex_rh7_reply="$(hex_of "$lit_rh7_reply")"
hex_rh9_written="$(hex_of "$lit_rh9_written")"
hex_rh10_request="$(hex_of "$lit_rh10_request")"
hex_rh10_reply="$(hex_of "$lit_rh10_reply")"
hex_rh13_request="$(hex_of "$lit_rh13_request")"
hex_rh13_reply="$(hex_of "$lit_rh13_reply")"
hex_rh14_request="$(hex_of "$lit_rh14_request")"
hex_rh14_reply="$(hex_of "$lit_rh14_reply")"
hex_rh19_request="$(hex_of "$lit_rh19_request")"
hex_rh19_reply="$(hex_of "$lit_rh19_reply")"
hex_rh19_moved_request="$(hex_of "$lit_rh19_moved_request")"
hex_rh19_moved_reply="$(hex_of "$lit_rh19_moved_reply")"
hex_rh19_post_commit_request="$(hex_of "$lit_rh19_post_commit_request")"
hex_rh19_post_commit_reply="$(hex_of "$lit_rh19_post_commit_reply")"
hex_rh19_reuse_request="$(hex_of "$lit_rh19_reuse_request")"
hex_rh19_reuse_reply="$(hex_of "$lit_rh19_reuse_reply")"
hex_rh19_post_teardown_request="$(hex_of "$lit_rh19_post_teardown_request")"
hex_rh19_post_teardown_reply="$(hex_of "$lit_rh19_post_teardown_reply")"
hex_rh19_pinned_request="$(hex_of "$lit_rh19_pinned_request")"
hex_rh19_pinned_reply="$(hex_of "$lit_rh19_pinned_reply")"
hex_rh19_composed_request="$(hex_of "$lit_rh19_composed_request")"
hex_rh19_composed_reply="$(hex_of "$lit_rh19_composed_reply")"
hex_rh19_default_request="$(hex_of "$lit_rh19_default_request")"
hex_rh19_default_reply="$(hex_of "$lit_rh19_default_reply")"
hex_rh21_request="$(hex_of "$lit_rh21_request")"
hex_rh21_reply="$(hex_of "$lit_rh21_reply")"
hex_rp2_old_request="$(hex_of "$lit_rp2_old_request")"
hex_rp2_old_reply="$(hex_of "$lit_rp2_old_reply")"
hex_rp2_moved_request="$(hex_of "$lit_rp2_moved_request")"
hex_rp2_moved_reply="$(hex_of "$lit_rp2_moved_reply")"
hex_rp3_restart_request="$(hex_of "$lit_rp3_restart_request")"
hex_rp3_restart_reply="$(hex_of "$lit_rp3_restart_reply")"
hex_tag_a="$(hex_of "$lit_tag_a")"
hex_tag_b="$(hex_of "$lit_tag_b")"

len_rh2_request="$(byte_len "$lit_rh2_request")"
len_rh3_first="$(byte_len "$lit_rh3_first")"
len_rh3_second="$(byte_len "$lit_rh3_second")"
len_rh5_request="$(byte_len "$lit_rh5_request")"
len_rh5_reply="$(byte_len "$lit_rh5_reply")"
len_rh6_request="$(byte_len "$lit_rh6_request")"
len_rh6_reply="$(byte_len "$lit_rh6_reply")"
len_rh7_request="$(byte_len "$lit_rh7_request")"
len_rh7_reply="$(byte_len "$lit_rh7_reply")"
len_rh9_written="$(byte_len "$lit_rh9_written")"
len_rh10_request="$(byte_len "$lit_rh10_request")"
len_rh10_reply="$(byte_len "$lit_rh10_reply")"
len_rh13_request="$(byte_len "$lit_rh13_request")"
len_rh13_reply="$(byte_len "$lit_rh13_reply")"
len_rh14_request="$(byte_len "$lit_rh14_request")"
len_rh14_reply="$(byte_len "$lit_rh14_reply")"
len_rh19_request="$(byte_len "$lit_rh19_request")"
len_rh19_reply="$(byte_len "$lit_rh19_reply")"
len_rh19_moved_request="$(byte_len "$lit_rh19_moved_request")"
len_rh19_moved_reply="$(byte_len "$lit_rh19_moved_reply")"
len_rh19_post_commit_request="$(byte_len "$lit_rh19_post_commit_request")"
len_rh19_post_commit_reply="$(byte_len "$lit_rh19_post_commit_reply")"
len_rh19_reuse_request="$(byte_len "$lit_rh19_reuse_request")"
len_rh19_reuse_reply="$(byte_len "$lit_rh19_reuse_reply")"
len_rh19_post_teardown_request="$(byte_len "$lit_rh19_post_teardown_request")"
len_rh19_post_teardown_reply="$(byte_len "$lit_rh19_post_teardown_reply")"
len_rh19_pinned_request="$(byte_len "$lit_rh19_pinned_request")"
len_rh19_pinned_reply="$(byte_len "$lit_rh19_pinned_reply")"
len_rh19_composed_request="$(byte_len "$lit_rh19_composed_request")"
len_rh19_composed_reply="$(byte_len "$lit_rh19_composed_reply")"
len_rh19_default_request="$(byte_len "$lit_rh19_default_request")"
len_rh19_default_reply="$(byte_len "$lit_rh19_default_reply")"
len_rh21_request="$(byte_len "$lit_rh21_request")"
len_rh21_reply="$(byte_len "$lit_rh21_reply")"
len_rp2_old_request="$(byte_len "$lit_rp2_old_request")"
len_rp2_old_reply="$(byte_len "$lit_rp2_old_reply")"
len_rp2_moved_request="$(byte_len "$lit_rp2_moved_request")"
len_rp2_moved_reply="$(byte_len "$lit_rp2_moved_reply")"
len_rp3_restart_request="$(byte_len "$lit_rp3_restart_request")"
len_rp3_restart_reply="$(byte_len "$lit_rp3_restart_reply")"

selected=("$@")
if [ "${#selected[@]}" -eq 0 ]; then
  selected=("${default_scenario_ids[@]}")
fi
known=" ${scenario_ids[*]} "
for id in "${selected[@]}"; do
  case "$known" in
    *" $id "*) ;;
    *) setup_error "unknown scenario '$id'" "expected one of: ${scenario_ids[*]}" ;;
  esac
done

# RH7 must reach descriptor exhaustion at 256, and the fixture requires the limit to be settable.
for id in "${selected[@]}"; do
  if [ "$id" = RH7 ]; then
    (ulimit -n "$rh7_fd_limit") 2>/dev/null ||
      setup_error "cannot lower the descriptor limit to $rh7_fd_limit for RH7"
  fi
done

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

# field <record> <key> — the first `key=value` member of a `|`-separated record, or nonzero.
field() {
  local line="$1" key="$2" rest
  case "$line" in
    *"|$key="*)
      rest="${line#*|$key=}"
      printf '%s' "${rest%%|*}"
      ;;
    *) return 1 ;;
  esac
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

problems=()
record_bad=0
scenario_name=""
field_value=""

add_problem() { problems+=("$1"); }

# record_field <record> <key> — sets field_value to the field's value, present exactly once. A missing or
# repeated field is a malformed record: record_bad is set and the caller reports a setup error rather than
# a failed Then. It is called directly, never in a command substitution, so record_bad survives.
record_field() {
  local line="$1" key="$2" count
  field_value=""
  count="$(printf '%s' "$line" | tr '|' '\n' | grep -c "^$key=" || true)"
  if [ "$count" -ne 1 ]; then
    record_bad=1
    printf 'rehome: %s SETUP ERROR: field %s appears %s time(s), expected exactly once\n' \
      "$scenario_name" "$key" "$count" >&2
    return 1
  fi
  field_value="$(field "$line" "$key")"
}

expect_field() {
  local line="$1" key="$2" want="$3"
  record_field "$line" "$key" || return 0
  [ "$field_value" = "$want" ] || add_problem "$key='$field_value' (expected '$want')"
}

expect_same() {
  local line="$1" a="$2" b="$3" va vb
  record_field "$line" "$a" || return 0
  va="$field_value"
  record_field "$line" "$b" || return 0
  vb="$field_value"
  [ "$va" = "$vb" ] || add_problem "$a='$va' differs from $b='$vb'"
}

expect_distinct() {
  local line="$1" a="$2" b="$3" va vb
  record_field "$line" "$a" || return 0
  va="$field_value"
  record_field "$line" "$b" || return 0
  vb="$field_value"
  [ "$va" != "$vb" ] || add_problem "$a='$va' must differ from $b='$vb'"
}

expect_sum() {
  local line="$1" sum="$2" a="$3" b="$4" vs va vb
  record_field "$line" "$sum" || return 0
  vs="$field_value"
  record_field "$line" "$a" || return 0
  va="$field_value"
  record_field "$line" "$b" || return 0
  vb="$field_value"
  if ! is_nat "$vs" || ! is_nat "$va" || ! is_nat "$vb"; then
    record_bad=1
    printf 'rehome: %s SETUP ERROR: %s/%s/%s are not decimal: %s/%s/%s\n' \
      "$scenario_name" "$sum" "$a" "$b" "$vs" "$va" "$vb" >&2
    return 0
  fi
  [ "$((va + vb))" -eq "$vs" ] ||
    add_problem "$sum='$vs' differs from $a+$b=$((va + vb))"
}

expect_nat() {
  local line="$1" key="$2" got
  record_field "$line" "$key" || return 0
  got="$field_value"
  if ! is_nat "$got"; then
    record_bad=1
    printf 'rehome: %s SETUP ERROR: field %s='%s' is not a decimal value\n' \
      "$scenario_name" "$key" "$got" >&2
  fi
}

expect_positive() {
  local line="$1" key="$2" got
  record_field "$line" "$key" || return 0
  got="$field_value"
  if ! is_nat "$got"; then
    record_bad=1
    printf 'rehome: %s SETUP ERROR: field %s='%s' is not a decimal value\n' \
      "$scenario_name" "$key" "$got" >&2
  elif [ "$got" -eq 0 ]; then
    add_problem "$key='$got' is not positive"
  fi
}

expect_clean() {
  local line="$1" key
  shift
  for key in "$@"; do
    expect_field "$line" "$key" none
  done
}

expect_refused() {
  local line="$1"
  expect_field "$line" rehome refused
  expect_field "$line" rehomeKind userError
}

# expect_roundtrip <record> <request hex> <request len> <reply hex> <reply len> — the peer's request is the
# bytes the original connection read, and the connection's reply is exactly the bytes the peer received.
expect_roundtrip() {
  local line="$1" req_hex="$2" req_len="$3" rep_hex="$4" rep_len="$5"
  expect_field "$line" clientSentHex "$req_hex"
  expect_field "$line" clientSentLen "$req_len"
  expect_field "$line" serverReadHex "$req_hex"
  expect_field "$line" serverReadLen "$req_len"
  expect_field "$line" serverSentHex "$rep_hex"
  expect_field "$line" serverSentLen "$rep_len"
  expect_field "$line" clientRecvHex "$rep_hex"
  expect_field "$line" clientRecvLen "$rep_len"
}

check_RH1() {
  local line="$1"
  expect_nat "$line" sourceTid
  expect_nat "$line" targetTid
  expect_distinct "$line" sourceTid targetTid
  expect_field "$line" sourceParked 1
  expect_field "$line" targetParked 1
  expect_positive "$line" sourceWakes
  expect_positive "$line" targetWakes
  expect_field "$line" rehome ok
  expect_nat "$line" movedLoop
  expect_same "$line" movedLoop targetTid
  expect_clean "$line" clientFailure sourceFailure targetFailure failure
  expect_field "$line" done 1
}

check_RH2() {
  local line="$1"
  expect_field "$line" rehome ok
  expect_nat "$line" callerTid
  expect_nat "$line" movedLoop
  expect_same "$line" movedLoop callerTid
  expect_field "$line" movedRecvHex "$hex_rh2_request"
  expect_field "$line" movedRecvLen "$len_rh2_request"
  expect_field "$line" requestLen "$len_rh2_request"
  expect_field "$line" oldRecv refused
  expect_field "$line" oldRecvKind userError
  expect_field "$line" oldSend refused
  expect_field "$line" oldSendKind userError
  expect_clean "$line" closeFailure clientFailure sourceFailure failure
  expect_field "$line" done 1
}

check_RH3() {
  local line="$1"
  expect_field "$line" firstReadHex "$hex_rh3_first"
  expect_field "$line" firstReadLen "$len_rh3_first"
  expect_refused "$line"
  expect_field "$line" secondReadHex "$hex_rh3_second"
  expect_field "$line" secondReadLen "$len_rh3_second"
  expect_clean "$line" closeFailure clientFailure targetFailure failure
  expect_field "$line" done 1
}

check_RH4() {
  local line="$1"
  expect_field "$line" targetStopped 1
  expect_refused "$line"
  expect_clean "$line" closeFailure clientFailure targetFailure failure
  expect_field "$line" done 1
}

check_RH5() {
  local line="$1"
  expect_field "$line" acceptsStopped 1
  expect_refused "$line"
  # Both directions are bound to their literals; the peer's end-of-stream bit is not claimed.
  expect_roundtrip "$line" "$hex_rh5_request" "$len_rh5_request" "$hex_rh5_reply" "$len_rh5_reply"
  expect_clean "$line" closeFailure clientFailure targetFailure failure
  expect_field "$line" done 1
}

check_RH6() {
  local line="$1"
  expect_field "$line" maxSubmitExpected "$max_submit"
  expect_field "$line" fillSubmitted "$max_submit"
  expect_field "$line" targetQueueFull 1
  expect_refused "$line"
  # Both directions are bound to their literals; the peer's end-of-stream bit is not claimed.
  expect_roundtrip "$line" "$hex_rh6_request" "$len_rh6_request" "$hex_rh6_reply" "$len_rh6_reply"
  expect_clean "$line" closeFailure clientFailure targetFailure failure
  expect_field "$line" done 1
}

# RH7 fills the descriptor table with completed public pairs: the final connect must find no descriptor with no
# accept outstanding, every pair stays open through the duplicate-specific refusal, and only then are the
# clients and accepted connections closed before the source round trip.
check_RH7() {
  local line="$1"
  expect_nat "$line" targetTid
  expect_field "$line" fdLimit "$rh7_fd_limit"
  expect_field "$line" finalConnectError EMFILE
  expect_field "$line" pendingAcceptsAtFail 0
  # Every completed connect was accepted and retained.
  expect_same "$line" fillConnected targetAccepted
  expect_same "$line" fillConnected targetRetained
  expect_positive "$line" fillConnected
  # Every pair is still held at the move attempt.
  expect_same "$line" fillersHeldAtRehome fillConnected
  expect_same "$line" targetHeldAtRehome targetRetained
  expect_same "$line" allClientConnected fillConnected
  expect_refused "$line"
  expect_field "$line" rehomeText "Io.rehome: the connection's descriptor could not be duplicated"
  # Only after the refusal are the pairs and the target explicitly released.
  expect_same "$line" fillersClosed fillConnected
  expect_same "$line" targetConnsClosed targetRetained
  expect_field "$line" targetReleased 1
  expect_field "$line" fillResourcesReleased 1
  expect_roundtrip "$line" "$hex_rh7_request" "$len_rh7_request" "$hex_rh7_reply" "$len_rh7_reply"
  expect_clean "$line" closeFailure clientFailure targetFailure failure
  expect_field "$line" done 1
}

check_RH8() {
  local line="$1"
  expect_nat "$line" sourceOwner
  expect_nat "$line" targetArgOwner
  expect_same "$line" sourceOwner targetArgOwner
  expect_refused "$line"
  expect_clean "$line" clientFailure sourceFailure failure
  expect_field "$line" done 1
}

check_RH9() {
  local line="$1"
  expect_field "$line" written 1
  expect_field "$line" writtenLen "$len_rh9_written"
  expect_refused "$line"
  expect_field "$line" clientRecvHex "$hex_rh9_written"
  expect_field "$line" clientRecvLen "$len_rh9_written"
  expect_clean "$line" closeFailure clientFailure targetFailure failure
  expect_field "$line" done 1
}

check_RH10() {
  local line="$1" text
  expect_field "$line" maxConnExpected "$max_conn"
  expect_field "$line" filledSlots "$max_conn"
  expect_same "$line" filledSlots maxConnExpected
  expect_field "$line" targetQueueIdle 1
  expect_refused "$line"
  record_field "$line" rehomeText || return 0
  text="$field_value"
  case "$text" in
    *"connection slot"*) ;;
    *) add_problem "rehomeText='$text' does not identify the target's missing connection slot" ;;
  esac
  case "$text" in
    *"submission queue"*) add_problem "rehomeText='$text' names queue-full rather than slot-full" ;;
  esac
  # Both directions are bound to their literals; the peer's end-of-stream bit is not claimed.
  expect_roundtrip "$line" "$hex_rh10_request" "$len_rh10_request" "$hex_rh10_reply" "$len_rh10_reply"
  expect_clean "$line" closeFailure clientFailure targetFailure failure
  expect_field "$line" done 1
}

# RH10a is the full table's own status-0 EV_NO_SLOT refusal: an extra public peer connects, the fresh
# public accept settles with the exact slot error and no Conn, and the retained table is unchanged. The
# record names the extra peer's completed connect `extraPeerConnected`.
check_RH10a() {
  local line="$1"
  expect_field "$line" maxConnExpected "$max_conn"
  expect_field "$line" filledSlots "$max_conn"
  expect_same "$line" filledSlots maxConnExpected
  expect_field "$line" acceptedAfterSlotReject "$max_conn"
  expect_same "$line" acceptedAfterSlotReject filledSlots
  expect_field "$line" targetQueueIdle 1
  expect_field "$line" extraPeerConnected 1
  expect_field "$line" slotAcceptOutcome refused
  expect_field "$line" slotAcceptKind userError
  expect_field "$line" slotAcceptText "Io: no free connection slot (the shim's slot table is full)"
  expect_field "$line" slotAcceptDone 1
  expect_field "$line" slotAcceptReturnedConn 0
  expect_clean "$line" targetFailure failure
  expect_field "$line" done 1
}

check_RH11() {
  local line="$1" fill max
  expect_field "$line" sourceParked 1
  expect_field "$line" fillAfterParked 1
  expect_field "$line" maxSubmitExpected "$max_submit"
  record_field "$line" fillSubmitted || return 0
  fill="$field_value"
  record_field "$line" maxSubmitExpected || return 0
  max="$field_value"
  if ! is_nat "$fill" || ! is_nat "$max"; then
    record_bad=1
    printf 'rehome: %s SETUP ERROR: fillSubmitted/maxSubmitExpected are not decimal: %s/%s\n' \
      "$scenario_name" "$fill" "$max" >&2
    return 0
  fi
  if [ "$((fill + 1))" -ne "$max" ]; then
    add_problem "fillSubmitted='$fill' leaves more than one slot of maxSubmitExpected='$max'"
  fi
  expect_refused "$line"
  # The original connection reads the peer's payload and the peer reads the reply; the two sides bind each
  # other rather than a retyped literal.
  expect_same "$line" clientSentHex serverReadHex
  expect_same "$line" clientSentLen serverReadLen
  expect_same "$line" serverSentHex clientRecvHex
  expect_same "$line" serverSentLen clientRecvLen
  expect_positive "$line" clientSentLen
  expect_positive "$line" clientRecvLen
  expect_field "$line" clientEof 1
  expect_clean "$line" closeFailure clientFailure sourceFailure targetFailure failure
  expect_field "$line" done 1
}

check_RH12() {
  local line="$1"
  expect_field "$line" sourceGone 1
  expect_refused "$line"
  expect_clean "$line" clientFailure sourceFailure targetFailure failure
  expect_field "$line" done 1
}

# The two serialized orders in one record: the first move is admitted while its source owner is gated, so
# the explicit close is attempted after admission and before handoff and must fail ordinarily; the second
# close is admitted first, so the move queued behind it must fail with the exact close-specific error.
check_RH13() {
  local line="$1"
  expect_nat "$line" sourceTid
  expect_nat "$line" targetTid
  # Rehome admitted first: the public move is suspended after source admission, before the source is released.
  expect_field "$line" admissionPending 1
  expect_field "$line" closeMoveFirst refused
  expect_field "$line" closeMoveFirstKind userError
  expect_field "$line" closeMoveFirstDone 1
  expect_field "$line" rehomeMoveFirst ok
  expect_nat "$line" movedLoop
  expect_same "$line" movedLoop targetTid
  expect_roundtrip "$line" "$hex_rh13_request" "$len_rh13_request" "$hex_rh13_reply" "$len_rh13_reply"
  # Close admitted first: the close completes and the queued move refuses with the exact close-specific text.
  expect_field "$line" closeFirstClose ok
  expect_field "$line" closeFirstRehome refused
  expect_field "$line" closeFirstRehomeKind userError
  expect_field "$line" closeFirstRehomeText "Io.rehome: the connection is already closed or closing"
  expect_field "$line" closeFirstDone 1
  expect_field "$line" closeFirstRehomeDone 1
  expect_field "$line" client2RecvLen 0
  expect_field "$line" client2Eof 1
  expect_clean "$line" closeFailure clientFailure sourceFailure source2Failure failure
  expect_field "$line" done 1
}

# RH14: the target loop was created through public newUnbound and never bound, so its owner is absent. The
# move must refuse with the exact missing-owner text before the gated source owner is released, and the
# original source connection must still carry the round trip afterwards.
check_RH14() {
  local line="$1"
  expect_nat "$line" sourceTid
  # The same public getter reports the bound source loop's owner in this run, so `targetOwner = -` is the
  # absence the getter can report rather than an unexercised detector.
  expect_nat "$line" sourceOwner
  expect_same "$line" sourceOwner sourceTid
  expect_field "$line" targetOwner -
  expect_refused "$line"
  expect_field "$line" rehomeText "Io.rehome: the target carrier loop has no bound owner"
  expect_roundtrip "$line" "$hex_rh14_request" "$len_rh14_request" "$hex_rh14_reply" "$len_rh14_reply"
  expect_clean "$line" closeFailure clientFailure sourceFailure failure
  expect_field "$line" done 1
}

check_RH15() {
  local line="$1"
  expect_nat "$line" ownerTid
  expect_field "$line" acceptOutcome refused
  expect_field "$line" acceptKind userError
  expect_field "$line" acceptText "Io: the listener's carrier loop is no longer registered"
  expect_field "$line" acceptDone 1
  expect_clean "$line" abortFailure sourceFailure failure
  expect_field "$line" done 1
}

check_RH16() {
  local line="$1"
  expect_nat "$line" ownerTid
  expect_field "$line" acceptRawOutcome refused
  expect_field "$line" acceptRawKind userError
  expect_field "$line" acceptRawText "Io: the listener's carrier loop is no longer registered"
  expect_field "$line" acceptRawDone 1
  expect_clean "$line" acceptRawFailure abortFailure sourceFailure failure
  expect_field "$line" done 1
}

# RH18: the two accepts were admitted first and second while the owner was held; after release the first
# must read peer A's tag and the second peer B's, bound to the bytes each peer actually sent.
check_RH18() {
  local line="$1"
  expect_nat "$line" targetTid
  expect_field "$line" firstAcceptPeerTag "$lit_tag_a"
  expect_field "$line" secondAcceptPeerTag "$lit_tag_b"
  expect_field "$line" firstAcceptOutcome ok
  expect_field "$line" secondAcceptOutcome ok
  expect_field "$line" firstAcceptHex "$hex_tag_a"
  expect_field "$line" secondAcceptHex "$hex_tag_b"
  expect_field "$line" peerSentAHex "$hex_tag_a"
  expect_field "$line" peerSentBHex "$hex_tag_b"
  expect_same "$line" firstAcceptHex peerSentAHex
  expect_same "$line" secondAcceptHex peerSentBHex
  expect_clean "$line" clientFailureA clientFailureB targetFailure failure
  expect_field "$line" done 1
}

# RH19: cancellation before source apply settles with the sentinel and leaves the source usable; the
# target is then filled to the C-derived capacity; cancellation after the target admits the source commit
# but before delivery still resolves ok with the moved Conn; the same ordered gate followed by the source
# worker's own stop and exit selects the single ok outcome with the moved Conn on the target loop serving
# teardown operands; after the source commit the source slot is reused by a later public accept on that fresh
# source loop while the caller's one-worker executor is held, and a cancellation issued before release still
# selects the same cell's .ok moved and target round trip with an accept naming the source loop; a pinned
# outbound Conn from Io.connectPinnedChecked keeps pinsOwner? true and delivers on its original pinned
# source-owner route after rehome while serving the target round trip; a pinned-outbound move held at its
# delivery reservation accepts the target worker's own finish request, then the same continuation selects
# .ok moved through the preserved route and completes the target round trip before the worker join; the same
# ordered gate followed by the target worker's own finish before the
# source release selects a typed refusal after the target native free closed the adopted handle, the peer
# then seeing end of stream; a standalone target stop issued while the caller continuation is held before
# the target drive must refuse the same public task before the `.ok moved` handoff and let the peer read end
# of stream, not wait for a later free; the in-drive conn=0 path has no deterministic public trigger or phase seam;
# a later cancellation of the settled delivered task is ordinary cancellation and leaves the moved Conn
# unchanged; the default pump is present before listener close and is retired through the public
# takeover/releaseDriver handoff until pumpTid? reports none, with the default source restarting and
# serving the exact default operands; a composed move whose post-`.ok moved` continuation acknowledges a
# public parked Join and then waits on a separate public gate survives a cancellation issued while the gate
# holds it, still publishes the same cell's .ok moved once that public cell is awaited for the eventual
# publication and read again, and the returned Conn still carries the target round trip.
check_RH19() {
  local line="$1" before tid
  expect_field "$line" preApplyPending 1
  expect_field "$line" preCancelKind userError
  expect_field "$line" preCancelText "RH19 cancellation sentinel"
  expect_field "$line" clientSentHex "$hex_rh19_request"
  expect_field "$line" sourceReadHex "$hex_rh19_request"
  expect_field "$line" sourceSentHex "$hex_rh19_reply"
  expect_field "$line" clientRecvHex "$hex_rh19_reply"
  expect_field "$line" clientSentLen "$len_rh19_request"
  expect_field "$line" sourceReadLen "$len_rh19_request"
  expect_field "$line" sourceSentLen "$len_rh19_reply"
  expect_field "$line" clientRecvLen "$len_rh19_reply"
  expect_field "$line" maxConn "$max_conn"
  expect_field "$line" fillConnected "$max_conn"
  expect_field "$line" targetAccepted "$max_conn"
  expect_field "$line" targetRetained "$max_conn"
  expect_field "$line" postCommitSourceDrove 1
  expect_field "$line" postCommitTargetDrove 1
  expect_field "$line" taskPendingAtCancel 1
  expect_field "$line" postCommitCancelResult ok
  expect_nat "$line" postCommitMovedLoop
  expect_same "$line" postCommitMovedLoop targetTid
  expect_field "$line" postCommitSentHex "$hex_rh19_post_commit_request"
  expect_field "$line" postCommitReadHex "$hex_rh19_post_commit_request"
  expect_field "$line" postCommitReplyHex "$hex_rh19_post_commit_reply"
  expect_field "$line" postCommitRecvHex "$hex_rh19_post_commit_reply"
  expect_field "$line" postCommitSentLen "$len_rh19_post_commit_request"
  expect_field "$line" postCommitReadLen "$len_rh19_post_commit_request"
  expect_field "$line" postCommitReplyLen "$len_rh19_post_commit_reply"
  expect_field "$line" postCommitRecvLen "$len_rh19_post_commit_reply"
  # Source slot reused after commit admission, before delivery: a fresh source loop's only occupied slot
  # holds the moved-from Conn, the commit drive closes it and its close callback frees the slot, a later
  # public accept on the same listener is registered only after the replacement peer connected and takes
  # that freed slot, and the caller's one-worker executor is held at a plain latch item so the queued
  # completion cannot run. Cancellation issued while it is held must still select the same cell's .ok moved,
  # the moved loop and the target round trip; the accept must return a Conn naming the same source loop.
  # The exact slot index is not publicly readable; the record asserts the public outcomes.
  expect_nat "$line" reuseSourceTid
  expect_nat "$line" reuseTargetTid
  expect_distinct "$line" reuseSourceTid reuseTargetTid
  expect_field "$line" reuseSourceDrove 1
  expect_field "$line" reuseTargetDrove 1
  expect_field "$line" reuseCommitDrove 1
  expect_field "$line" reuseAcceptDrove 1
  expect_field "$line" reuseTaskPendingAtCancel 1
  expect_field "$line" reuseAcceptOutcome ok
  # A successful accept needs no typed refusal, but both encoding fields are still part of the record.
  record_field "$line" reuseAcceptKind || return 0
  record_field "$line" reuseAcceptText || return 0
  expect_field "$line" reuseAcceptDone 1
  expect_field "$line" reuseAcceptReturnedConn 1
  expect_nat "$line" reuseAcceptLoop
  expect_same "$line" reuseAcceptLoop reuseSourceTid
  expect_field "$line" reuseCancelResult ok
  expect_nat "$line" reuseMovedLoop
  expect_same "$line" reuseMovedLoop reuseTargetTid
  expect_field "$line" reuseSentHex "$hex_rh19_reuse_request"
  expect_field "$line" reuseReadHex "$hex_rh19_reuse_request"
  expect_field "$line" reuseReplyHex "$hex_rh19_reuse_reply"
  expect_field "$line" reuseRecvHex "$hex_rh19_reuse_reply"
  expect_field "$line" reuseSentLen "$len_rh19_reuse_request"
  expect_field "$line" reuseReadLen "$len_rh19_reuse_request"
  expect_field "$line" reuseReplyLen "$len_rh19_reuse_reply"
  expect_field "$line" reuseRecvLen "$len_rh19_reuse_reply"
  expect_clean "$line" reuseAcceptCloseFailure reuseCloseFailure reuseFailure
  # Source-worker teardown after commit admission, before delivery: the same ordered source-then-target
  # drive gate, then the worker's own stop and exit. The committed move must still be the single ok
  # outcome on the target loop, with its target round trip bound to the teardown literals.
  expect_field "$line" teardownSourceDrove 1
  expect_field "$line" teardownTargetDrove 1
  expect_field "$line" teardownTaskPending 1
  expect_field "$line" teardownSourceFinished 1
  expect_field "$line" teardownResult ok
  expect_nat "$line" teardownMovedLoop
  expect_same "$line" teardownMovedLoop targetTid
  expect_field "$line" teardownSentHex "$hex_rh19_post_teardown_request"
  expect_field "$line" teardownReadHex "$hex_rh19_post_teardown_request"
  expect_field "$line" teardownReplyHex "$hex_rh19_post_teardown_reply"
  expect_field "$line" teardownRecvHex "$hex_rh19_post_teardown_reply"
  expect_field "$line" teardownSentLen "$len_rh19_post_teardown_request"
  expect_field "$line" teardownReadLen "$len_rh19_post_teardown_request"
  expect_field "$line" teardownReplyLen "$len_rh19_post_teardown_reply"
  expect_field "$line" teardownRecvLen "$len_rh19_post_teardown_reply"
  expect_field "$line" teardownWorkerFailure none
  expect_field "$line" teardownCloseFailure none
  # Target-worker teardown after adoption, before delivery: source admits and the target applies and
  # acknowledges while the caller result is still pending on source completion. The target worker is
  # finished and joined before the source is released, and the target native free closes the adopted
  # handle before the typed refusal; the peer's end-of-stream read follows, with no worker, peer or close
  # failure. The in-drive conn=0 target-abortAll path inside one public driveOnce has no deterministic
  # public trigger or phase seam: the adopted id is unavailable there, the caller's join failure resolves
  # without it, and the target native free closes the adopted handle before loop destruction.
  expect_field "$line" targetAbortSourceDrove 1
  expect_field "$line" targetAbortTargetDrove 1
  expect_field "$line" targetAbortTaskPendingAtTeardown 1
  expect_field "$line" targetAbortWorkerFinished 1
  expect_field "$line" targetAbortTaskPendingAfterTargetFinish 1
  expect_field "$line" targetAbortWorkerFinishedBeforeResult 1
  expect_field "$line" targetAbortResult refused
  expect_field "$line" targetAbortKind userError
  expect_field "$line" targetAbortPeerEof 1
  expect_clean "$line" targetAbortWorkerFailure targetAbortPeerFailure targetAbortCloseFailure
  # Pinned outbound route: a fresh Conn from Io.connectPinnedChecked is pinned to the source worker's owner
  # lane and rehomed to a distinct target loop. pinsOwner? stays true, the moved loop names the target, and
  # deliverOnOwner still runs its callback on the original pinned source-owner route while the moved Conn
  # serves the target round trip.
  expect_nat "$line" pinnedSourceTid
  expect_nat "$line" pinnedTargetTid
  expect_distinct "$line" pinnedSourceTid pinnedTargetTid
  expect_field "$line" pinnedPinsBefore 1
  expect_field "$line" pinnedPinsAfter 1
  expect_nat "$line" pinnedRouteBeforeTid
  expect_same "$line" pinnedRouteBeforeTid pinnedSourceTid
  expect_nat "$line" pinnedRouteAfterTid
  expect_same "$line" pinnedRouteAfterTid pinnedSourceTid
  expect_field "$line" pinnedResult ok
  expect_nat "$line" pinnedMovedLoop
  expect_same "$line" pinnedMovedLoop pinnedTargetTid
  expect_field "$line" pinnedSentHex "$hex_rh19_pinned_request"
  expect_field "$line" pinnedReadHex "$hex_rh19_pinned_request"
  expect_field "$line" pinnedReplyHex "$hex_rh19_pinned_reply"
  expect_field "$line" pinnedRecvHex "$hex_rh19_pinned_reply"
  expect_field "$line" pinnedSentLen "$len_rh19_pinned_request"
  expect_field "$line" pinnedReadLen "$len_rh19_pinned_request"
  expect_field "$line" pinnedReplyLen "$len_rh19_pinned_reply"
  expect_field "$line" pinnedRecvLen "$len_rh19_pinned_reply"
  expect_clean "$line" pinnedRouteFailure pinnedCloseFailure pinnedPeerFailure
  # Delivery stop: the caller continuation is held after the .ok handoff reservation and the target worker's
  # finish is requested while it is still held; after release the same continuation selects .ok moved and
  # delivers on the retained source-owner route, then the worker exits. No target round trip is asserted
  # after the stop: public I/O parks while the drain owns the target gate. Entry into the internal delivery
  # gate and the reservation release are not publicly observable and are not claimed here.
  expect_nat "$line" stopSourceTid
  expect_nat "$line" stopTargetTid
  expect_distinct "$line" stopSourceTid stopTargetTid
  expect_field "$line" stopTaskPendingAtRequest 1
  expect_field "$line" stopHeldAtRequest 1
  expect_field "$line" stopRequestIssued 1
  expect_field "$line" stopResult ok
  expect_nat "$line" stopMovedLoop
  expect_same "$line" stopMovedLoop stopTargetTid
  expect_nat "$line" stopRouteTid
  expect_same "$line" stopRouteTid stopSourceTid
  expect_field "$line" stopWorkerFinished 1
  expect_clean "$line" stopRouteFailure stopWorkerFailure
  # Standalone target stop after the delivery reservation: the target owner drives the handoff before the
  # stop is requested, so that drive takes the reservation before publishing `.ok`. The caller continuation
  # is held ahead of the delivery continuation while the stop call starts; the fixture samples the same
  # public stop-completion cell nonblockingly there and must see none. It releases the caller, applies the
  # queued source commit, then the same stop cell must be settled and the same rehome task cell must be
  # `.ok moved` naming the target loop. The post-release settled sample is the affirmative control for the
  # earlier pending one; a stop that completed while held, or a rehome cell that is not `.ok moved`, fails
  # the Then. The peer reads end of stream only after the fixture's later loop teardown, which does not
  # establish which native descriptor closed first; the separate stop-wins/close-before-refusal branch is a
  # source-review requirement, not an assertion here.
  expect_nat "$line" stopBeforeSourceTid
  expect_nat "$line" stopBeforeTargetTid
  expect_distinct "$line" stopBeforeSourceTid stopBeforeTargetTid
  expect_field "$line" stopBeforeSourceDrove 1
  expect_field "$line" stopBeforeTargetDrove 1
  expect_field "$line" stopBeforeTaskPendingAtRequest 1
  expect_field "$line" stopBeforeStopStarted 1
  expect_field "$line" stopBeforeStopPendingBeforeRelease 1
  expect_field "$line" stopBeforeStopSettledAfterRelease 1
  expect_field "$line" stopBeforeResult ok
  expect_same "$line" stopBeforeMovedLoop stopBeforeTargetTid
  record_field "$line" stopBeforeText || return 0
  expect_clean "$line" stopBeforePeerFailure stopBeforeCloseFailure
  expect_field "$line" stopBeforePeerEof 1
  # Composed park-then-cancel: a fresh accepted source Conn is rehomed to a distinct target loop; the
  # post-`.ok moved` continuation acknowledges a public parked Join, then waits on a separate public gate.
  # The controller waits for that acknowledgement on the same one-worker FIFO, samples the same public cell
  # before and after public Task.cancel returns, then releases the gate and awaits that same cell for the
  # eventual publication: cancellation refuses while the continuation is gated, and the cell still
  # publishes `.ok moved` naming the target loop once the await returns and the cell is read again. The
  # Conn returned there then carries the target round trip. `parkMovedLoop` is compared as a parsed value
  # so an absent result fails the asserted relation rather than the record shape.
  expect_nat "$line" parkTargetTid
  expect_field "$line" parkedAck 1
  expect_field "$line" parkTaskPendingAtCancel 1
  expect_field "$line" parkCancelIssued 1
  expect_field "$line" parkPendingAfterCancel 1
  expect_field "$line" parkGateReleased 1
  expect_field "$line" parkTaskSettled 1
  expect_field "$line" parkResult ok
  expect_same "$line" parkMovedLoop parkTargetTid
  expect_field "$line" parkSentHex "$hex_rh19_composed_request"
  expect_field "$line" parkReadHex "$hex_rh19_composed_request"
  expect_field "$line" parkReplyHex "$hex_rh19_composed_reply"
  expect_field "$line" parkRecvHex "$hex_rh19_composed_reply"
  expect_field "$line" parkSentLen "$len_rh19_composed_request"
  expect_field "$line" parkReadLen "$len_rh19_composed_request"
  expect_field "$line" parkReplyLen "$len_rh19_composed_reply"
  expect_field "$line" parkRecvLen "$len_rh19_composed_reply"
  expect_clean "$line" parkCloseFailure parkPeerFailure
  expect_field "$line" postCancelResult ok
  expect_nat "$line" postCancelMovedLoop
  expect_same "$line" postCancelMovedLoop targetTid
  expect_field "$line" movedSentHex "$hex_rh19_moved_request"
  expect_field "$line" movedReadHex "$hex_rh19_moved_request"
  expect_field "$line" movedReplyHex "$hex_rh19_moved_reply"
  expect_field "$line" clientReplyHex "$hex_rh19_moved_reply"
  expect_field "$line" movedSentLen "$len_rh19_moved_request"
  expect_field "$line" movedReadLen "$len_rh19_moved_request"
  expect_field "$line" movedReplyLen "$len_rh19_moved_reply"
  expect_field "$line" clientReplyLen "$len_rh19_moved_reply"
  expect_field "$line" pumpAfterClose none
  record_field "$line" pumpBefore || return 0
  before="$field_value"
  case "$before" in
    "some "*)
      tid="${before#some }"
      if ! is_nat "$tid"; then
        add_problem "pumpBefore='$before' does not carry a decimal thread id"
      fi
      ;;
    *) add_problem "pumpBefore='$before' is not 'some <tid>'" ;;
  esac
  expect_nat "$line" targetTid
  expect_nat "$line" defaultMovedLoop
  expect_same "$line" defaultMovedLoop targetTid
  expect_field "$line" defaultClientSentHex "$hex_rh19_default_request"
  expect_field "$line" defaultMovedReadHex "$hex_rh19_default_request"
  expect_field "$line" defaultMovedSentHex "$hex_rh19_default_reply"
  expect_field "$line" defaultClientRecvHex "$hex_rh19_default_reply"
  expect_field "$line" defaultClientSentLen "$len_rh19_default_request"
  expect_field "$line" defaultMovedReadLen "$len_rh19_default_request"
  expect_field "$line" defaultMovedSentLen "$len_rh19_default_reply"
  expect_field "$line" defaultClientRecvLen "$len_rh19_default_reply"
  expect_field "$line" failure none
  expect_field "$line" done 1
}

# RH20: the owner thread holds a live, bound loop and the driver thread is not the owner. In the same run
# the owner executor first reports held work and then a parked waiter as positive controls; the private
# fixture-local alias in LeanIn/Exe/RehomeTest.lean, which wraps the existing public CarrierLoop.stop, must
# refuse before any stop effect with the typed owner-required error; the owner then stops and releases the
# loop normally, exits, and leaves no held work or parked waiter behind. The scenario creates no connection,
# so no adopted handle is involved.
check_RH20() {
  local line="$1" text owner
  expect_nat "$line" ownerTid
  expect_nat "$line" callerTid
  expect_distinct "$line" ownerTid callerTid
  expect_positive "$line" heldBefore
  expect_positive "$line" parkedBefore
  expect_field "$line" stopOutcome refused
  expect_field "$line" stopKind userError
  record_field "$line" stopText || return 0
  text="$field_value"
  case "$text" in
    "Io.CarrierLoop: a loop is driven only by its owning carrier thread ("*) ;;
    *) add_problem "stopText='$text' is not the typed owner-required refusal" ;;
  esac
  record_field "$line" ownerTid || return 0
  owner="$field_value"
  case "$text" in
    *"($owner)"*) ;;
    *) add_problem "stopText='$text' does not name the owner thread $owner" ;;
  esac
  expect_field "$line" ownerCleanup ok
  expect_field "$line" ownerCleanupKind ok
  expect_field "$line" ownerCleanupText -
  expect_field "$line" ownerFinished 1
  expect_field "$line" heldAfter 0
  expect_field "$line" parkedAfter 0
  expect_clean "$line" failure
  expect_field "$line" done 1
}

# RH21: a fresh Conn accepted through public Listener.accept from a plain listener on a distinct source loop is
# rehomed before any read or write to the caller's target loop, then served with Conn.servePinned from that
# target loop's registered owner lane. The source listener and the pre-move connection both name the source
# loop, and the moved Conn.acceptedLoopId?, the handler's PinnedConn.acceptedLoopId? and the handler's entry
# thread all name the target owner, which is distinct from the source loop's owner. The handler enters once and
# the request and reply cross both directions byte for byte.
check_RH21() {
  local line="$1"
  expect_nat "$line" sourceTid
  expect_nat "$line" targetTid
  expect_distinct "$line" sourceTid targetTid
  expect_nat "$line" listenerLoop
  expect_same "$line" listenerLoop sourceTid
  expect_nat "$line" acceptedBefore
  expect_same "$line" acceptedBefore sourceTid
  expect_field "$line" rehome ok
  expect_nat "$line" movedLoop
  expect_same "$line" movedLoop targetTid
  expect_field "$line" serve ok
  expect_nat "$line" pinnedLoop
  expect_same "$line" pinnedLoop targetTid
  expect_field "$line" bodyEntries 1
  expect_nat "$line" bodyEntryTid
  expect_same "$line" bodyEntryTid targetTid
  expect_roundtrip "$line" "$hex_rh21_request" "$len_rh21_request" \
    "$hex_rh21_reply" "$len_rh21_reply"
  expect_field "$line" clientEof 1
  expect_clean "$line" clientFailure closeFailure sourceFailure failure
  expect_field "$line" done 1
}

# RP2: a plain listener bound on the default context completes one echo round trip, then a staged default-pump
# fault meets move #1 while its registration is parked and its native submission queued, so the move is never
# applied. On the fixed tree the pump failure settles move #1 with the typed prefix and rolls back, and move #2
# starts a fresh pump and succeeds with its target round trip; the original connection then serves its own
# round trip. Move #2's settled cell, read by the same non-blocking Join.value? detector, is the affirmative
# control for move #1's resolved cell.
check_RP2() {
  local line="$1" before tid text
  expect_nat "$line" targetTid
  record_field "$line" pumpBefore || return 0
  before="$field_value"
  case "$before" in
    "some "*)
      tid="${before#some }"
      if ! is_nat "$tid"; then
        add_problem "pumpBefore='$before' does not carry a decimal thread id"
      fi
      ;;
    *) add_problem "pumpBefore='$before' is not 'some <tid>'" ;;
  esac
  expect_field "$line" pumpAfterFault none
  expect_field "$line" echoRound 1
  expect_field "$line" echoFailure none
  expect_field "$line" rehome1Cell resolved
  expect_field "$line" rehome1 refused
  expect_field "$line" rehome1Kind userError
  record_field "$line" rehome1Text || return 0
  text="$field_value"
  case "$text" in
    "Io.rehome: the default loop's pump failed before the move settled: "*) ;;
    *) add_problem "rehome1Text='$text' does not carry the typed default-pump settlement prefix" ;;
  esac
  # The same Join.value?-isSome detector reports move #2's settled cell resolved in this run, so the reading
  # for move #1 is not an unexercised detector.
  expect_field "$line" rehome2Cell resolved
  expect_field "$line" rehome2 ok
  expect_field "$line" rehome2Kind ok
  expect_field "$line" rehome2Text -
  expect_same "$line" movedLoop targetTid
  expect_field "$line" movedReadHex "$hex_rp2_moved_request"
  expect_field "$line" movedReadLen "$len_rp2_moved_request"
  expect_field "$line" movedReplyHex "$hex_rp2_moved_reply"
  expect_field "$line" movedReplyLen "$len_rp2_moved_reply"
  expect_field "$line" movedPeerSentHex "$hex_rp2_moved_request"
  expect_field "$line" movedPeerSentLen "$len_rp2_moved_request"
  expect_field "$line" movedPeerRecvHex "$hex_rp2_moved_reply"
  expect_field "$line" movedPeerRecvLen "$len_rp2_moved_reply"
  expect_same "$line" movedReadHex movedPeerSentHex
  expect_same "$line" movedReplyHex movedPeerRecvHex
  expect_field "$line" oldProbed 1
  expect_field "$line" oldReadHex "$hex_rp2_old_request"
  expect_field "$line" oldReadLen "$len_rp2_old_request"
  expect_field "$line" oldReplyHex "$hex_rp2_old_reply"
  expect_field "$line" oldReplyLen "$len_rp2_old_reply"
  expect_field "$line" oldPeerSentHex "$hex_rp2_old_request"
  expect_field "$line" oldPeerSentLen "$len_rp2_old_request"
  expect_field "$line" oldPeerRecvHex "$hex_rp2_old_reply"
  expect_field "$line" oldPeerRecvLen "$len_rp2_old_reply"
  expect_same "$line" oldReadHex oldPeerSentHex
  expect_same "$line" oldReplyHex oldPeerRecvHex
  expect_clean "$line" movedCloseFailure oldCloseFailure movedPeerFailure oldPeerFailure targetFailure failure
  expect_field "$line" done 1
}

# RP3: a default-context pump failure after move #1's target adoption admitted its commit settles the waiting
# finish registration and a second parked move with the typed prefix; the restart rehome's cell settles on both
# trees (ok on a fresh pump, driver-could-not-be-restarted on the cut tree) as the pending-cell affirmative
# control, its echo round trip binds both directions to the peer's own fields, the first peer reads end of
# stream while the target loop is still live, and the target close drive is what closed the adopted handle.
check_RP3() {
  local line="$1" before tid text
  expect_nat "$line" targetTid
  expect_nat "$line" callerTid
  expect_distinct "$line" targetTid callerTid
  record_field "$line" pumpBefore || return 0
  before="$field_value"
  case "$before" in
    "some "*)
      tid="${before#some }"
      if ! is_nat "$tid"; then
        add_problem "pumpBefore='$before' does not carry a decimal thread id"
      fi
      ;;
    *) add_problem "pumpBefore='$before' is not 'some <tid>'" ;;
  esac
  expect_field "$line" pumpAfterFault none
  expect_field "$line" echoRound 1
  expect_field "$line" echoFailure none
  expect_field "$line" rehome1Cell resolved
  expect_field "$line" rehome1 refused
  expect_field "$line" rehome1Kind userError
  record_field "$line" rehome1Text || return 0
  text="$field_value"
  case "$text" in
    "Io.rehome: the default loop's pump failed before the move settled: "*) ;;
    *) add_problem "rehome1Text='$text' does not carry the typed default-pump settlement prefix" ;;
  esac
  expect_field "$line" rehome2Cell resolved
  expect_field "$line" rehome2 refused
  expect_field "$line" rehome2Kind userError
  record_field "$line" rehome2Text || return 0
  text="$field_value"
  case "$text" in
    "Io.rehome: the default loop's pump failed before the move settled: "*) ;;
    *) add_problem "rehome2Text='$text' does not carry the typed default-pump settlement prefix" ;;
  esac
  # The restart rehome cell settles on both trees: ok with a fresh pump, refused with the recorded failed
  # pump entry's driver-could-not-be-restarted rethrow on the cut tree.
  expect_field "$line" restartCell resolved
  expect_field "$line" restartEcho ok
  expect_field "$line" restartEchoKind ok
  expect_field "$line" restartEchoText -
  expect_same "$line" restartMovedLoop callerTid
  expect_field "$line" restartReadHex "$hex_rp3_restart_request"
  expect_field "$line" restartReadLen "$len_rp3_restart_request"
  expect_field "$line" restartReplyHex "$hex_rp3_restart_reply"
  expect_field "$line" restartReplyLen "$len_rp3_restart_reply"
  expect_field "$line" restartPeerSentHex "$hex_rp3_restart_request"
  expect_field "$line" restartPeerSentLen "$len_rp3_restart_request"
  expect_field "$line" restartPeerRecvHex "$hex_rp3_restart_reply"
  expect_field "$line" restartPeerRecvLen "$len_rp3_restart_reply"
  expect_same "$line" restartReadHex restartPeerSentHex
  expect_same "$line" restartReplyHex restartPeerRecvHex
  expect_field "$line" restartPeerEof 1
  expect_clean "$line" restartPeerFailure restartCloseFailure
  expect_field "$line" targetLive 1
  expect_field "$line" peerCell resolved
  expect_field "$line" peerEof 1
  expect_clean "$line" peerFailure peerCloseFailure targetFailure failure
  expect_field "$line" done 1
}

# scenario_record <name> <log> — exactly one `rh|` record, and it is the selected scenario's.
scenario_record() {
  local name="$1" log="$2" count line
  count="$(grep -c '^rh|' "$log" || true)"
  if [ "$count" -ne 1 ]; then
    printf 'rehome: %s SETUP ERROR: expected exactly one record, found %s\n' "$name" "$count" >&2
    tail -n 20 "$log" >&2
    return 1
  fi
  line="$(grep -m1 '^rh|' "$log")"
  case "$line" in
    "rh|scenario=$name|"*) ;;
    *)
      printf 'rehome: %s SETUP ERROR: the record does not name the scenario\n  record: %s\n' \
        "$name" "$line" >&2
      return 1
      ;;
  esac
  printf '%s' "$line"
}

setup_failures=()
assertion_failures=()

run_selected() {
  local name="$1" log="$tmp/$1.log" line rc
  scenario_name="$name"
  problems=()
  record_bad=0
  if [ "$name" = RH7 ]; then
    (ulimit -n "$rh7_fd_limit" && exec timeout "$watchdog" "$binary" "$name") >"$log" 2>&1
  else
    timeout "$watchdog" "$binary" "$name" >"$log" 2>&1
  fi
  rc=$?
  if [ "$rc" -eq 124 ]; then
    printf 'rehome: %s SETUP ERROR: did not finish within %ss\n' "$name" "$watchdog" >&2
    tail -n 20 "$log" >&2
    setup_failures+=("$name")
    return
  fi
  if [ "$rc" -ne 0 ]; then
    printf 'rehome: %s SETUP ERROR: executable exited %s\n' "$name" "$rc" >&2
    tail -n 20 "$log" >&2
    setup_failures+=("$name")
    return
  fi
  if ! line="$(scenario_record "$name" "$log")"; then
    setup_failures+=("$name")
    return
  fi
  "check_$name" "$line"
  if [ "$record_bad" -ne 0 ]; then
    setup_failures+=("$name")
    printf '  record: %s\n' "$line" >&2
  elif [ "${#problems[@]}" -ne 0 ]; then
    assertion_failures+=("$name")
    printf 'rehome: %s assertion failed:\n' "$name" >&2
    printf '  %s\n' "${problems[@]}" >&2
    printf '  record: %s\n' "$line" >&2
  else
    printf 'rehome|%s|ok\n' "$name"
    printf '  %s\n' "$line"
  fi
}

for id in "${selected[@]}"; do
  run_selected "$id"
done

if [ "${#setup_failures[@]}" -ne 0 ]; then
  printf 'rehome: setup errors: %s\n' "${setup_failures[*]}" >&2
  exit 2
fi
if [ "${#assertion_failures[@]}" -ne 0 ]; then
  printf 'rehome: assertion failures: %s\n' "${assertion_failures[*]}" >&2
  exit 1
fi
printf 'rehome: all %s selected scenario(s) hold\n' "${#selected[@]}"

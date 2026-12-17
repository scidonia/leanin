#!/usr/bin/env bash
#
# Behaviour check for `Runtime.runFresh` with worker 0 reserved to the caller and one live carrier on worker 1.
# See tests/run-fresh-carriers-contract.md.
#
# The boundary is this invocation: it builds the tree it runs in, compiles the standalone caller written below
# into the fixture's own temporary directory, links it against the tree's own link response, starts a
# deterministic loopback peer, and runs the caller once. The caller records the caller TID, the carrier TID it
# waited for, the two exchange replies, the root TID and the active carrier ids, and its post-return attempt;
# the peer records each request and the reply it derived from it. Nothing here reads a loop registry, a client
# field, a private queue or a continuation TID, and nothing here asserts an elapsed time.
#
# A failure before the scenario's own assertion — the build, the caller's compile or link, the peer's startup,
# a carrier id or liveness precondition, the membership positive control not holding, a watchdog expiry, or the
# detector's own controls not holding — is a setup error with exit 2. A scenario assertion that does not hold
# exits 1 with its own text, so the two are never confused. The watchdogs only bound the invocation so a wait
# which never returns cannot hang the command forever; a bound expiry is a defect of the invocation, not an
# outcome.
#
# Usage, from the repository root:
#   nix develop -c bash tests/run-fresh-carriers-contract.sh RFC1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-RFC1}"
build_watchdog="${LEANIN_RFC1_BUILD_WATCHDOG:-1800}"
run_watchdog="${LEANIN_RFC1_RUN_WATCHDOG:-120}"
peer_deadline="${LEANIN_RFC1_PEER_DEADLINE:-60}"
peer_watchdog=$((peer_deadline + 15))

case "$scenario" in
RFC1) ;;
*)
  printf 'setup error: unknown scenario %s (expected RFC1)\n' "$scenario" >&2
  exit 2
  ;;
esac

mkdir -p "$repo_root/.lake" || {
  printf 'setup error: cannot create the package build directory\n' >&2
  exit 2
}
tmp="$(mktemp -d "$repo_root/.lake/run-fresh-carriers.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory under the package root\n' >&2
  exit 2
}
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

setup_error() {
  printf 'run-fresh-carriers-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'run-fresh-carriers-contract: RFC1 Then failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

# bounded_build <command...> — one build, compile or link step under its own bound.
bounded_build() {
  timeout "$build_watchdog" "$@"
}

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
# ordinary target response.
a4_loader_so="$tmp/lp-atomic.so"
a4_atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
a4_netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/a4-loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/a4-loader-build.log")"
fi
[ -f "$a4_atomic_obj" ] ||
  setup_error "missing interpreter object: $a4_atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
[ -f "$a4_netuv_lib" ] ||
  setup_error "missing socket shim archive: $a4_netuv_lib" "run: lake build netuv"
if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" "$a4_atomic_obj" "$a4_netuv_lib" -luv \
    >"$tmp/a4-loader.log" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/a4-loader.log")"
fi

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

# rfc1_request_line <id> — the request line the caller sends for that exchange id. The body is derived from the
# id, so the fixture, the caller and the peer cannot disagree about what a request is.
rfc1_request_line() {
  case "$1" in
  rfc1-1 | rfc1-2) printf 'rfc1 %s payload-%s' "$1" "$1" ;;
  *) return 1 ;;
  esac
}

# rfc1_index <id> — the exchange index that id belongs to.
rfc1_index() {
  case "$1" in
  rfc1-1) printf '1' ;;
  rfc1-2) printf '2' ;;
  *) return 1 ;;
  esac
}

# tid_in_list <tid> <tid>... — the membership detector, the same relation the caller applies to the ids it
# reads from `Carriers.tids`: one id, one list, a plain equality.
tid_in_list() {
  local needle="$1"
  shift
  local t
  for t in "$@"; do
    [ "$t" = "$needle" ] && return 0
  done
  return 1
}

# rfc1_correlate <caller output> <peer log> — 0 when the pair holds RFC1's relation, 1 with a diagnosis
# otherwise. The relation is: the root ran on the caller's thread; the root's thread is not among the active
# carrier ids, which do hold the remembered carrier TID; each exchange's reply is the response derived from
# that exchange's own request; every exchange progressed on the peer; the post-return send was refused while
# the carrier stayed active; and the peer saw no other request. The membership relation is recomputed here from
# the parsed id list, so the reported control values cannot substitute for it.
rfc1_correlate() {
  local out_file="$1" peer_file="$2"
  local record body kind rest index id reply conn expected
  local caller_tid="" caller_n=0
  local carrier_tid="" carrier_control="" carrier_finished="" carrier_n=0
  local root_tid="" root_caller="" root_tids="" root_control="" root_absent="" root_finished="" root_n=0
  local post_result="" post_n=0
  local after_finished="" after_n=0
  local exchange_n=0
  local -A ex_reply=() ex_seen=()
  local -A peer_line=() peer_conn=() peer_bytes=() peer_reply_conn=()
  local -a tids=()
  local tid

  while IFS= read -r record; do
    case "$record" in
    'rfc1|caller|'*)
      caller_n=$((caller_n + 1))
      rest="${record#rfc1|caller|}"
      record_is "$rest" tid ||
        { printf 'the caller record is not caller/tid: [%s]\n' "$record"; return 1; }
      caller_tid="$(field tid "$rest")" ||
        { printf 'the caller record has no single tid field: [%s]\n' "$record"; return 1; }
      ;;
    'rfc1|carrier|'*)
      carrier_n=$((carrier_n + 1))
      rest="${record#rfc1|carrier|}"
      record_is "$rest" tid control anyFinished ||
        { printf 'the carrier record is not carrier/tid/control/anyFinished: [%s]\n' "$record"; return 1; }
      carrier_tid="$(field tid "$rest")" ||
        { printf 'the carrier record has no single tid field: [%s]\n' "$record"; return 1; }
      carrier_control="$(field control "$rest")" ||
        { printf 'the carrier record has no single control field: [%s]\n' "$record"; return 1; }
      carrier_finished="$(field anyFinished "$rest")" ||
        { printf 'the carrier record has no single anyFinished field: [%s]\n' "$record"; return 1; }
      ;;
    'rfc1|root|'*)
      root_n=$((root_n + 1))
      rest="${record#rfc1|root|}"
      record_is "$rest" tid callerTid carrierTids carrierControl rootAbsent anyFinished ||
        { printf 'the root record is not the six expected fields: [%s]\n' "$record"; return 1; }
      root_tid="$(field tid "$rest")" ||
        { printf 'the root record has no single tid field: [%s]\n' "$record"; return 1; }
      root_caller="$(field callerTid "$rest")" ||
        { printf 'the root record has no single callerTid field: [%s]\n' "$record"; return 1; }
      root_tids="$(field carrierTids "$rest")" ||
        { printf 'the root record has no single carrierTids field: [%s]\n' "$record"; return 1; }
      root_control="$(field carrierControl "$rest")" ||
        { printf 'the root record has no single carrierControl field: [%s]\n' "$record"; return 1; }
      root_absent="$(field rootAbsent "$rest")" ||
        { printf 'the root record has no single rootAbsent field: [%s]\n' "$record"; return 1; }
      root_finished="$(field anyFinished "$rest")" ||
        { printf 'the root record has no single anyFinished field: [%s]\n' "$record"; return 1; }
      ;;
    'rfc1|exchange|'*)
      exchange_n=$((exchange_n + 1))
      rest="${record#rfc1|exchange|}"
      record_is "$rest" index id reply ||
        { printf 'an exchange record is not exchange/index/id/reply: [%s]\n' "$record"; return 1; }
      index="$(field index "$rest")" ||
        { printf 'an exchange record has no single index field: [%s]\n' "$record"; return 1; }
      id="$(field id "$rest")" ||
        { printf 'an exchange record has no single id field: [%s]\n' "$record"; return 1; }
      reply="$(field reply "$rest")" ||
        { printf 'an exchange record has no single reply field: [%s]\n' "$record"; return 1; }
      expected="$(rfc1_request_line "$id")" ||
        { printf 'an exchange record names an unknown id: [%s]\n' "$record"; return 1; }
      [ "$index" = "$(rfc1_index "$id")" ] ||
        { printf 'the exchange for id %s carries index %s, not %s: [%s]\n' \
            "$id" "$index" "$(rfc1_index "$id")" "$record"; return 1; }
      [ -z "${ex_seen[$id]+set}" ] ||
        { printf 'the caller recorded the %s exchange more than once\n' "$id"; return 1; }
      ex_seen[$id]=1
      ex_reply[$id]="$reply"
      ;;
    'rfc1|postReturn|'*)
      post_n=$((post_n + 1))
      rest="${record#rfc1|postReturn|}"
      record_is "$rest" result detail ||
        { printf 'the post-return record is not postReturn/result/detail: [%s]\n' "$record"; return 1; }
      post_result="$(field result "$rest")" ||
        { printf 'the post-return record has no single result field: [%s]\n' "$record"; return 1; }
      ;;
    'rfc1|carrierAfter|'*)
      after_n=$((after_n + 1))
      rest="${record#rfc1|carrierAfter|}"
      record_is "$rest" anyFinished ||
        { printf 'the post-attempt record is not carrierAfter/anyFinished: [%s]\n' "$record"; return 1; }
      after_finished="$(field anyFinished "$rest")" ||
        { printf 'the post-attempt record has no single anyFinished field: [%s]\n' "$record"; return 1; }
      ;;
    'rfc1|setupError|'*)
      printf 'the caller reported a setup error instead of an outcome: [%s]\n' "$record"
      return 1
      ;;
    'rfc1|'*)
      printf 'the caller wrote an unrecognized record: [%s]\n' "$record"
      return 1
      ;;
    esac
  done <"$out_file"

  [ "$caller_n" -eq 1 ] || { printf 'the caller wrote %d caller records, not exactly one\n' "$caller_n"; return 1; }
  [ "$carrier_n" -eq 1 ] || { printf 'the caller wrote %d carrier records, not exactly one\n' "$carrier_n"; return 1; }
  [ "$root_n" -eq 1 ] || { printf 'the caller wrote %d root records, not exactly one\n' "$root_n"; return 1; }
  [ "$post_n" -eq 1 ] || { printf 'the caller wrote %d post-return records, not exactly one\n' "$post_n"; return 1; }
  [ "$after_n" -eq 1 ] || { printf 'the caller wrote %d post-attempt records, not exactly one\n' "$after_n"; return 1; }
  [ "$exchange_n" -eq 2 ] ||
    { printf 'the caller wrote %d exchange records, not one per id\n' "$exchange_n"; return 1; }
  for id in rfc1-1 rfc1-2; do
    [ -n "${ex_seen[$id]+set}" ] ||
      { printf 'the caller recorded no %s exchange\n' "$id"; return 1; }
  done

  [ "$carrier_control" = "found" ] ||
    { printf 'the carrier record does not report that the membership detector found the live carrier: [%s]\n' \
        "$carrier_control"; return 1; }
  [ "$carrier_finished" = "false" ] ||
    { printf 'the carrier was already finished before the call: [%s]\n' "$carrier_finished"; return 1; }
  [ "$root_tid" = "$root_caller" ] ||
    { printf 'the root ran on thread %s, but the caller recorded thread %s before the call\n' \
        "$root_tid" "$root_caller"; return 1; }
  [ "$caller_tid" = "$root_caller" ] ||
    { printf 'the caller captured thread %s, but the root record names callerTid %s\n' \
        "$caller_tid" "$root_caller"; return 1; }
  [ "$root_finished" = "false" ] ||
    { printf 'the carrier was already finished when the root returned: [%s]\n' "$root_finished"; return 1; }
  [ "$after_finished" = "false" ] ||
    { printf 'the carrier was not active after the post-return attempt: [%s]\n' "$after_finished"; return 1; }
  [ "$post_result" = "refused" ] ||
    { printf 'the post-return send was expected to be refused, recorded result=[%s]\n' "$post_result"; return 1; }

  # The membership relation, recomputed from the parsed id list: one active carrier id, it is the remembered
  # carrier's own, and the root's thread is not in it. The reported control values must agree with it.
  while IFS= read -r tid; do
    [ -n "$tid" ] ||
      { printf 'the carrier id list holds an empty entry\n'; return 1; }
    case "$tid" in
    *[!0-9]*)
      printf 'the carrier id list holds a non-decimal entry: [%s]\n' "$tid"
      return 1
      ;;
    esac
    tids+=("$tid")
  done < <(printf '%s\n' "$root_tids" | tr ',' '\n')
  [ "${#tids[@]}" -eq 1 ] ||
    { printf 'the root recorded %d active carrier ids, not exactly one\n' "${#tids[@]}"; return 1; }
  tid_in_list "$carrier_tid" "${tids[@]}" ||
    { printf 'the membership control did not find the live carrier id %s in the active carrier ids [%s]\n' \
        "$carrier_tid" "$root_tids"; return 1; }
  tid_in_list "$root_tid" "${tids[@]}" &&
    { printf 'the root thread %s is among the active carrier ids [%s]\n' "$root_tid" "$root_tids"; return 1; }
  [ "$root_control" = "found" ] ||
    { printf 'the root record reports carrierControl=%s, but the detector finds the carrier id\n' \
        "$root_control"; return 1; }
  [ "$root_absent" = "true" ] ||
    { printf 'the root record reports rootAbsent=%s, but the detector finds no root id\n' \
        "$root_absent"; return 1; }

  for id in rfc1-1 rfc1-2; do
    expected="reply:$(rfc1_request_line "$id")"
    [ "${ex_reply[$id]-}" = "$expected" ] ||
      { printf 'the %s exchange did not receive the reply derived from its own request: expected [%s], recorded [%s]\n' \
          "$id" "$expected" "${ex_reply[$id]-}"; return 1; }
  done

  while IFS= read -r record; do
    case "$record" in
    'rfc1Peer|request|'* | 'rfc1Peer|reply|'*)
      body="${record#rfc1Peer|}"
      kind="${body%%|*}"
      rest="${body#*|}"
      case "$kind" in
      request)
        record_is "$rest" conn id line ||
          { printf 'a peer request record is not request/conn/id/line: [%s]\n' "$record"; return 1; }
        conn="$(field conn "$rest")" ||
          { printf 'a peer request record has no single conn field: [%s]\n' "$record"; return 1; }
        id="$(field id "$rest")" ||
          { printf 'a peer request record has no single id field: [%s]\n' "$record"; return 1; }
        if [ -n "${peer_line[$id]+set}" ]; then
          printf 'the peer recorded more than one request for id %s\n' "$id"
          return 1
        fi
        peer_line[$id]="$(field line "$rest")" ||
          { printf 'a peer request record has no single line field: [%s]\n' "$record"; return 1; }
        peer_conn[$id]="$conn"
        expected="$(rfc1_request_line "$id")" ||
          { printf 'the peer recorded a request for an unknown id %s: [%s]\n' "$id" "$record"; return 1; }
        [ "${peer_line[$id]}" = "$expected" ] ||
          { printf 'the peer request for id %s is not the request that id names: expected [%s], recorded [%s]\n' \
              "$id" "$expected" "${peer_line[$id]}"; return 1; }
        ;;
      reply)
        record_is "$rest" conn id bytes ||
          { printf 'a peer reply record is not reply/conn/id/bytes: [%s]\n' "$record"; return 1; }
        conn="$(field conn "$rest")" ||
          { printf 'a peer reply record has no single conn field: [%s]\n' "$record"; return 1; }
        id="$(field id "$rest")" ||
          { printf 'a peer reply record has no single id field: [%s]\n' "$record"; return 1; }
        if [ -n "${peer_bytes[$id]+set}" ]; then
          printf 'the peer recorded more than one reply for id %s\n' "$id"
          return 1
        fi
        peer_bytes[$id]="$(field bytes "$rest")" ||
          { printf 'a peer reply record has no single bytes field: [%s]\n' "$record"; return 1; }
        peer_reply_conn[$id]="$conn"
        expected="$(rfc1_request_line "$id")" ||
          { printf 'the peer recorded a reply for an unknown id %s: [%s]\n' "$id" "$record"; return 1; }
        [ "${peer_bytes[$id]}" = "reply:$expected" ] ||
          { printf 'the peer reply for id %s is not the response derived from its request: expected [%s], recorded [%s]\n' \
              "$id" "reply:$expected" "${peer_bytes[$id]}"; return 1; }
        ;;
      esac
      ;;
    'rfc1Peer|'*)
      printf 'the peer wrote an unrecognized record: [%s]\n' "$record"
      return 1
      ;;
    *)
      printf 'the peer log holds an unrecognized line: [%s]\n' "$record"
      return 1
      ;;
    esac
  done <"$peer_file"

  for id in rfc1-1 rfc1-2; do
    [ -n "${peer_line[$id]+set}" ] ||
      { printf 'the peer recorded no request for id %s\n' "$id"; return 1; }
    [ -n "${peer_bytes[$id]+set}" ] ||
      { printf 'the peer recorded no reply for id %s\n' "$id"; return 1; }
    [ "${peer_reply_conn[$id]-}" = "${peer_conn[$id]-}" ] ||
      { printf 'the peer reply for id %s is on connection %s, but its request arrived on %s\n' \
          "$id" "${peer_reply_conn[$id]-}" "${peer_conn[$id]-}"; return 1; }
  done
  [ "${peer_conn[rfc1-1]-}" = "${peer_conn[rfc1-2]-}" ] ||
    { printf 'the two exchanges arrived on different peer connections (%s, %s); the root used one client\n' \
        "${peer_conn[rfc1-1]-}" "${peer_conn[rfc1-2]-}"; return 1; }

  return 0
}

# --- the detector's own controls, in this invocation ————————————————————————————————————————————————————————
#
# The detector is exercised on a well-formed pair built from the record syntax alone, then on negative controls
# derived from it. A control that does not hold is a fixture defect, reported as a setup error separately from
# the scenario's Then.
cat >"$tmp/control.out" <<'EOF'
rfc1Driver|started
rfc1|caller|tid=4242
rfc1|carrier|tid=5151|control=found|anyFinished=false
rfc1|exchange|index=1|id=rfc1-1|reply=reply:rfc1 rfc1-1 payload-rfc1-1
rfc1|exchange|index=2|id=rfc1-2|reply=reply:rfc1 rfc1-2 payload-rfc1-2
rfc1|root|tid=4242|callerTid=4242|carrierTids=5151|carrierControl=found|rootAbsent=true|anyFinished=false
rfc1|postReturn|result=refused|detail=Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop
rfc1|carrierAfter|anyFinished=false
rfc1Driver|done
EOF
cat >"$tmp/control.peer" <<'EOF'
rfc1Peer|request|conn=1|id=rfc1-1|line=rfc1 rfc1-1 payload-rfc1-1
rfc1Peer|reply|conn=1|id=rfc1-1|bytes=reply:rfc1 rfc1-1 payload-rfc1-1
rfc1Peer|request|conn=1|id=rfc1-2|line=rfc1 rfc1-2 payload-rfc1-2
rfc1Peer|reply|conn=1|id=rfc1-2|bytes=reply:rfc1 rfc1-2 payload-rfc1-2
EOF

if ! control_diag="$(rfc1_correlate "$tmp/control.out" "$tmp/control.peer")"; then
  setup_error "RFC1: the detector rejected a well-formed caller/peer pair" "$control_diag"
fi

reject_pair() {
  local label="$1" out="$2" peer="$3" diag
  if diag="$(rfc1_correlate "$out" "$peer")"; then
    setup_error "RFC1: the detector accepted a near miss" "$label"
  fi
  [ -n "$diag" ] ||
    setup_error "RFC1: the detector rejected a near miss without a diagnosis" "$label"
}

# The root on another thread than the caller.
sed 's/^rfc1|root|tid=4242|callerTid=4242|/rfc1|root|tid=6161|callerTid=4242|/' \
  "$tmp/control.out" >"$tmp/root-elsewhere.out"
reject_pair "a root TID that is not the caller's" "$tmp/root-elsewhere.out" "$tmp/control.peer"

# The root's thread listed as an active carrier id.
sed 's/^rfc1|root|tid=4242|callerTid=4242|carrierTids=5151|/rfc1|root|tid=4242|callerTid=4242|carrierTids=4242|/' \
  "$tmp/control.out" >"$tmp/root-carrier.out"
reject_pair "a carrier id list holding the root TID" "$tmp/root-carrier.out" "$tmp/control.peer"

# The remembered carrier id missing from the list the detector reads.
sed 's/^rfc1|root|tid=4242|callerTid=4242|carrierTids=5151|/rfc1|root|tid=4242|callerTid=4242|carrierTids=6161|/' \
  "$tmp/control.out" >"$tmp/carrier-missing.out"
reject_pair "a carrier id list omitting the remembered carrier" "$tmp/carrier-missing.out" "$tmp/control.peer"

# A reported boolean that contradicts the parsed id list.
sed 's/^rfc1|root|\(.*\)|rootAbsent=true|/rfc1|root|\1|rootAbsent=false|/' \
  "$tmp/control.out" >"$tmp/root-absent-lie.out"
reject_pair "a rootAbsent value contradicting the id list" "$tmp/root-absent-lie.out" "$tmp/control.peer"

# The two exchange replies swapped between ids.
sed 's/^rfc1|exchange|index=1|id=rfc1-1|reply=reply:rfc1 rfc1-1 payload-rfc1-1$/rfc1|exchange|index=1|id=rfc1-1|reply=reply:rfc1 rfc1-2 payload-rfc1-2/' \
  "$tmp/control.out" >"$tmp/swapped.out"
reject_pair "replies swapped between the two exchanges" "$tmp/swapped.out" "$tmp/control.peer"

# An exchange record whose index and id disagree.
sed 's/^rfc1|exchange|index=2|id=rfc1-2|/rfc1|exchange|index=2|id=rfc1-1|/' \
  "$tmp/control.out" >"$tmp/index-mismatch.out"
reject_pair "an exchange index and id that disagree" "$tmp/index-mismatch.out" "$tmp/control.peer"

# One exchange record missing.
grep -v '^rfc1|exchange|index=2|' "$tmp/control.out" >"$tmp/missing.out"
reject_pair "a missing exchange record" "$tmp/missing.out" "$tmp/control.peer"

# The post-return attempt reported as a success.
sed 's/^rfc1|postReturn|result=refused|/rfc1|postReturn|result=ok|/' \
  "$tmp/control.out" >"$tmp/postok.out"
reject_pair "a post-return attempt reported as a success" "$tmp/postok.out" "$tmp/control.peer"

# The carrier reported finished after the attempt.
sed 's/^rfc1|carrierAfter|anyFinished=false$/rfc1|carrierAfter|anyFinished=true/' \
  "$tmp/control.out" >"$tmp/carrier-finished.out"
reject_pair "a carrier finished after the attempt" "$tmp/carrier-finished.out" "$tmp/control.peer"

# A peer reply that is not the response derived from its request line.
sed 's/^rfc1Peer|reply|conn=1|id=rfc1-1|bytes=reply:rfc1 rfc1-1 payload-rfc1-1$/rfc1Peer|reply|conn=1|id=rfc1-1|bytes=reply:rfc1 rfc1-1 payload-rfc1-other/' \
  "$tmp/control.peer" >"$tmp/underived.peer"
reject_pair "a peer reply not derived from its request" "$tmp/control.out" "$tmp/underived.peer"

# The two requests on different peer connections.
sed 's/^rfc1Peer|request|conn=1|id=rfc1-2|/rfc1Peer|request|conn=2|id=rfc1-2|/; s/^rfc1Peer|reply|conn=1|id=rfc1-2|/rfc1Peer|reply|conn=2|id=rfc1-2|/' \
  "$tmp/control.peer" >"$tmp/split.peer"
reject_pair "the two requests on different peer connections" "$tmp/control.out" "$tmp/split.peer"

# An unexpected line delivered to the peer, which is what a successful post-return send would leave behind.
cp "$tmp/control.peer" "$tmp/unexpected.peer"
printf 'rfc1Peer|request|conn=1|id=postreturn|line=rfc1 postreturn payload-postreturn\n' >>"$tmp/unexpected.peer"
reject_pair "a peer request for another id" "$tmp/control.out" "$tmp/unexpected.peer"

printf 'RFC1 control: the detector accepted a well-formed caller/peer pair and rejected a root on another thread, a root among the carrier ids, a carrier id list omitting the carrier, a contradicted rootAbsent, swapped replies, an index/id disagreement, a missing exchange, a post-return success, a finished carrier, a reply not derived from its request, two requests on different connections, and a request for another id\n'

# --- the caller and the peer, under the fixture's temporary directory ——————————————————————————————————————
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"
# A manifest that declares no packages needs no resolved package set: Lake creates `.lake/packages` only when
# it resolves dependencies, so create the empty directory for a fresh checkout.
if [[ ! -d .lake/packages ]] &&
    grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  mkdir -p .lake/packages || setup_error "cannot create the resolved package directory"
fi
[[ -d .lake/packages ]] ||
  setup_error ".lake/packages is absent; resolved local dependencies are required and this fixture does not fetch" \
    "run from a tree whose dependencies are already resolved"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the local loopback peer needs it"

cat >"$tmp/rfc1_peer.py" <<'PY'
import select
import socket
import sys
import time

port_file = sys.argv[1]
deadline = time.monotonic() + float(sys.argv[2])
expected_ids = ("rfc1-1", "rfc1-2")


def emit(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(4)
with open(port_file, "w") as handle:
    handle.write(str(srv.getsockname()[1]) + "\n")
srv.setblocking(False)

conns = []
accepted = 0
served = set()

while time.monotonic() < deadline:
    if all(i in served for i in expected_ids) and conns and all(c["eof"] for c in conns):
        break
    open_conns = [c["sock"] for c in conns if not c["eof"]]
    try:
        readable, _, _ = select.select([srv] + open_conns, [], [], 0.2)
    except OSError:
        break
    for sock in readable:
        if sock is srv:
            try:
                conn, _ = srv.accept()
            except OSError:
                continue
            conn.setblocking(False)
            accepted += 1
            conns.append({"sock": conn, "buf": b"", "conn": accepted, "eof": False})
            continue
        entry = next(e for e in conns if e["sock"] is sock)
        try:
            chunk = sock.recv(4096)
        except OSError:
            chunk = b""
        if not chunk:
            entry["eof"] = True
            continue
        entry["buf"] += chunk
        while b"\n" in entry["buf"]:
            raw, entry["buf"] = entry["buf"].split(b"\n", 1)
            line = raw.decode("utf-8", "replace")
            parts = line.split(" ")
            if len(parts) != 3 or parts[0] != "rfc1":
                emit("rfc1Peer|malformed|conn=%d|line=%s" % (entry["conn"], line))
                continue
            tag = parts[1]
            emit("rfc1Peer|request|conn=%d|id=%s|line=%s" % (entry["conn"], tag, line))
            payload = ("reply:" + line + "\n").encode("utf-8")
            try:
                entry["sock"].sendall(payload)
            except OSError:
                emit("rfc1Peer|refused|conn=%d|id=%s" % (entry["conn"], tag))
                continue
            emit("rfc1Peer|reply|conn=%d|id=%s|bytes=reply:%s" % (entry["conn"], tag, line))
            if tag in expected_ids:
                served.add(tag)

if not all(i in served for i in expected_ids):
    emit("rfc1Peer|incomplete|served=%s" % ",".join(sorted(served)))
for entry in conns:
    try:
        entry["sock"].close()
    except OSError:
        pass
srv.close()
PY

# The standalone caller. It is written here, into the fixture's temporary directory, so the scenario has no
# tracked caller path of its own. Only the public entries and client operations are named; the root's TID is
# read where the root's first step runs.
cat >"$tmp/RFC1Caller.lean" <<'LEAN'
import LeanIn
import LeanIn.Net.Tcp

/-!
# RFC1 — the caller-owned `runFresh` root with a live carrier on worker 1

A standalone caller, run from `tests/run-fresh-carriers-contract.sh`. It starts exactly one carrier for worker
`1` and leaves worker `0` to the calling thread, records its own thread id, then makes one `Runtime.runFresh`
call whose root records its thread, connects one `Tcp.Client`, and performs two sequential exchanges on that
client. After the call returns it attempts one more send on the same client while the carrier is still
active, and then reports the carrier as still active.

Caller-loop ownership covers the client the caller-rooted step creates and the chain stored with it. A later
continuation that resumes on a carrier and creates another client binds that client to the continuation's
current loop; nothing here says otherwise.
-/

open LeanIn

namespace RunFreshCarriersContract

/-- Print one record line and flush, so a caller that ends abruptly still leaves what it reached. -/
private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

/-- A record value is a single `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

/-- A thread id as the fixture reads it: one decimal field. -/
private def tidText (t : UInt64) : String := toString t.toNat

/-- The membership detector the scenario applies to the ids `Carriers.tids` records: one id, one list, plain
equality. The same definition answers both the live-carrier control and the root-absence assertion. -/
private def memberTid (t : UInt64) : List UInt64 → Bool
  | [] => false
  | u :: rest => if u == t then true else memberTid t rest

/-- The recorded ids as one comma-separated field, so the fixture parses the same list the detector read. -/
private def tidsText : List UInt64 → String
  | [] => ""
  | t :: rest => List.foldl (fun acc u => acc ++ "," ++ tidText u) (tidText t) rest

/-- The request line an exchange id and its body make, without a line feed. -/
private def requestLine (id : String) : String := s!"rfc1 {id} payload-{id}"

/-- The bytes a request is sent as: the request text plus the line feed the peer's framing requires. -/
private def wireLine (id : String) : String := (requestLine id) ++ "\n"

/-- Read until one complete reply line has arrived. The peer terminates every reply with a newline and leaves
the connection open, so the first line is this exchange's reply. -/
private partial def recvReply (c : Net.Tcp.Client) (acc : String) :
    LeanIn.Task.EAsync IO.Error String := do
  if (acc.splitOn "\n").length > 1 then
    return (acc.splitOn "\n").headD acc
  match ← Net.Tcp.recv c 4096 none with
  | some bytes => recvReply c (acc ++ String.fromUTF8! bytes)
  | none => throw (.userError s!"rfc1: the peer closed before the reply line ended: [{acc}]")

/-- One request/response exchange on a connected client. -/
private def exchange (c : Net.Tcp.Client) (id : String) :
    LeanIn.Task.EAsync IO.Error String := do
  Net.Tcp.sendAll c #[(wireLine id).toUTF8]
  recvReply c ""

/-- The root's result: its own thread, the one client it connected, and the two replies it read. -/
private structure RootResult where
  rootTid : UInt64
  client  : Net.Tcp.Client
  reply1  : String
  reply2  : String

/-- The `Runtime.runFresh` program: record the running thread, connect one client, and exchange twice on it. -/
private def rootStep (port : UInt16) : LeanIn.Task.EAsync IO.Error RootResult := do
  let rootTid ← monadLift (IO.getTID : IO UInt64)
  let c ← Net.Tcp.connect (Runtime.loopback port)
  let reply1 ← exchange c "rfc1-1"
  let reply2 ← exchange c "rfc1-2"
  return { rootTid := rootTid, client := c, reply1 := reply1, reply2 := reply2 }

/-- The ids the carriers recorded, waited for within a bound: a carrier records its id as it starts, so a read
taken before it has started is a waiting condition rather than an answer. -/
private partial def recordedTids (carriers : Runtime.Carriers 256) (fuel : Nat) :
    IO (List UInt64) := do
  let tids ← carriers.tids
  if tids.length >= 1 then return tids
  if fuel == 0 then
    throw (IO.userError "the worker-1 carrier did not record its thread id within the bound")
  IO.sleep 2
  recordedTids carriers (fuel - 1)

/-- Emit the root record: its thread, the caller's captured thread, the active carrier ids it read, and the
detector's two answers on that same list. -/
private def sayRoot (callerTid carrierTid rootTid : UInt64) (tids : List UInt64)
    (active : Bool) : IO Unit := do
  let control := if memberTid carrierTid tids then "found" else "missing"
  let absent := if memberTid rootTid tids then "false" else "true"
  say s!"rfc1|root|tid={tidText rootTid}|callerTid={tidText callerTid}|carrierTids={tidsText tids}|carrierControl={control}|rootAbsent={absent}|anyFinished={active}"

/-- The caller. `args` holds the peer's loopback port. -/
def RFC1 (args : List String) : IO UInt32 := do
  let port : UInt16 :=
    match args with
    | p :: _ => (p.toNat?.getD 0).toUInt16
    | [] => 0
  if port == 0 then
    IO.eprintln "rfc1Driver: the peer port is absent"
    return 2
  say "rfc1Driver|started"
  let callerTid ← IO.getTID
  say s!"rfc1|caller|tid={tidText callerTid}"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let mut status : UInt32 := 0
  try
    let tids ← recordedTids carriers 6000
    match tids with
    | [carrierTid] =>
      if !memberTid carrierTid tids then
        say "rfc1|setupError|detail=the membership detector did not find the live worker-1 carrier id"
        status := 2
      else
        let activeBefore ← carriers.anyFinished
        if activeBefore then
          say "rfc1|setupError|detail=the worker-1 carrier had already finished before the call"
          status := 2
        else
          say s!"rfc1|carrier|tid={tidText carrierTid}|control=found|anyFinished=false"
          let outcome ←
            (try
              some <$> Runtime.runFresh e (rootStep port)
            catch err => do
              say s!"rfc1|rootError|detail={oneLine (toString err)}"
              pure none)
          match outcome with
          | none => status := 1
          | some (.error err) => do
            say s!"rfc1|rootError|detail={oneLine (toString err)}"
            status := 1
          | some (.ok result) => do
            let tidsAfter ← carriers.tids
            let activeAfter ← carriers.anyFinished
            sayRoot callerTid carrierTid result.rootTid tidsAfter activeAfter
            say s!"rfc1|exchange|index=1|id=rfc1-1|reply={oneLine result.reply1}"
            say s!"rfc1|exchange|index=2|id=rfc1-2|reply={oneLine result.reply2}"
            -- One more public send on that client, after the call that created it returned, while the
            -- worker-1 carrier is still active. A plain `Runtime.run` supplies a live driver, as RF1 does.
            let mut postFailure : Option String := none
            let mut postResult := "refused"
            let mut postDetail := "refused"
            try
              match ← Runtime.run e
                  (Net.Tcp.sendAll result.client #[(wireLine "postreturn").toUTF8]) with
              | .ok () => do
                postResult := "ok"
                postDetail := "accepted"
              | .error err => do
                postResult := "refused"
                postDetail := oneLine (toString err)
            catch err =>
              postFailure := some (oneLine (toString err))
            match postFailure with
            | some detail =>
              -- Only the operation's own `.error` answer is a refusal. A throw from the driver means the
              -- attempt was never reported as refused, so the caller's setup failed instead.
              say s!"rfc1|setupError|detail=the post-return driver threw: {detail}"
              status := 2
            | none => do
              say s!"rfc1|postReturn|result={postResult}|detail={postDetail}"
              let activeFinal ← carriers.anyFinished
              say s!"rfc1|carrierAfter|anyFinished={activeFinal}"
    | _ =>
      say s!"rfc1|setupError|detail=the worker-1 carrier recorded {tids.length} thread ids; expected exactly one"
      status := 2
  finally
    -- Both teardown actions are attempted even when the first one fails, and a failure in either is reported
    -- as a setup failure rather than as the scenario's outcome.
    let stopFailure ←
      try
        carriers.stop
        pure (none : Option IO.Error)
      catch err => pure (some err)
    let joinFailure ←
      try
        carriers.join
        pure (none : Option IO.Error)
      catch err => pure (some err)
    let describe (failure : Option IO.Error) : String :=
      match failure with
      | some err => oneLine (toString err)
      | none => "ok"
    if stopFailure.isSome || joinFailure.isSome then
      say s!"rfc1|setupError|detail=the carriers could not be torn down: stop={describe stopFailure}; join={describe joinFailure}"
      status := 2
  try
    Runtime.Io.stop
  catch err =>
    say s!"rfc1|setupError|detail=the I/O loop could not be stopped: {oneLine (toString err)}"
    status := 2
  say "rfc1Driver|done"
  return status

end RunFreshCarriersContract

def main (args : List String) : IO UInt32 := do
  try
    RunFreshCarriersContract.RFC1 args
  catch err =>
    IO.eprintln s!"rfc1: the caller could not establish its setup: {err}"
    return 2
LEAN

# Build the tree the fixture is run in. `tcpClient` imports the public client and runtime modules the caller
# uses, so its link response carries every object the compiled caller needs.
bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
  setup_error "the tcpClient target did not build" \
    "invocation: lake build tcpClient" \
    "log tail: $(tail -n 20 "$tmp/build.log" | tr '\n' ' ')"
rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
[ -f "$rsp" ] ||
  setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$tmp/link.rsp" ||
  setup_error "could not read the link response file: $rsp"

bounded_build lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/RFC1Caller.c" <"$tmp/RFC1Caller.lean" \
  >"$tmp/lean.log" 2>&1 ||
  setup_error "the scenario caller did not compile" "$(tail -n 30 "$tmp/lean.log")"
[ -s "$tmp/RFC1Caller.c" ] ||
  setup_error "the scenario caller produced no C output" "expected a nonempty $tmp/RFC1Caller.c"

bounded_build lake env leanc -o "$tmp/rfc1Driver" "$tmp/RFC1Caller.c" "@$tmp/link.rsp" \
  >"$tmp/link.log" 2>&1 ||
  setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
[ -x "$tmp/rfc1Driver" ] ||
  setup_error "the scenario caller was not produced" "expected $tmp/rfc1Driver to be executable"

# --- the scenario, once ————————————————————————————————————————————————————————————————————————————————————
timeout "$peer_watchdog" python3 -u "$tmp/rfc1_peer.py" "$tmp/peer.port" "$peer_deadline" \
  >"$tmp/peer.log" 2>"$tmp/peer.err" &
peer_pid=$!

port=""
for _ in $(seq 1 500); do
  if [ -s "$tmp/peer.port" ]; then
    port="$(head -n 1 "$tmp/peer.port")"
    break
  fi
  kill -0 "$peer_pid" 2>/dev/null || break
  sleep 0.02
done
if [ -z "$port" ]; then
  kill "$peer_pid" 2>/dev/null || true
  wait "$peer_pid" 2>/dev/null || true
  peer_pid=""
  setup_error "the local peer did not announce its loopback port" \
    "peer stderr: $(tail -n 5 "$tmp/peer.err" | tr '\n' ' ')"
fi

timeout "$run_watchdog" "$tmp/rfc1Driver" "$port" >"$tmp/caller.out" 2>"$tmp/caller.err"
caller_status=$?

# The caller has exited, so its connection is closed. Give the peer a bounded moment to finish its log, then
# stop it: waiting out its own deadline would only delay a run whose records are already complete.
peer_killed=0
for _ in $(seq 1 100); do
  kill -0 "$peer_pid" 2>/dev/null || break
  sleep 0.02
done
if kill -0 "$peer_pid" 2>/dev/null; then
  peer_killed=1
  kill "$peer_pid" 2>/dev/null || true
fi
wait "$peer_pid" 2>/dev/null
peer_status=$?
peer_pid=""

if [ "$caller_status" -eq 124 ]; then
  setup_error "RFC1: the invocation did not finish within ${run_watchdog}s; a bounded wait is not the assertion" \
    "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
    "peer log: $(tail -n 12 "$tmp/peer.log" | tr '\n' ' ')" \
    "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
fi
if [ "$peer_killed" -eq 0 ] && [ "$peer_status" -eq 124 ]; then
  setup_error "the local peer did not finish within ${peer_watchdog}s" \
    "peer log: $(tail -n 10 "$tmp/peer.log" | tr '\n' ' ')"
fi
if [ "$peer_killed" -eq 0 ] && [ "$peer_status" -ne 0 ]; then
  setup_error "the local peer exited $peer_status" \
    "peer stderr: $(tail -n 10 "$tmp/peer.err" | tr '\n' ' ')"
fi
if ! grep -qx 'rfc1Driver|started' "$tmp/caller.out"; then
  setup_error "the caller did not reach its start line" \
    "caller exit status: $caller_status" \
    "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
    "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
fi
if [ "$caller_status" -eq 2 ]; then
  setup_error "RFC1: the caller reported a setup failure before the scenario outcome" \
    "caller stdout:" "$(sed 's/^/  /' "$tmp/caller.out")" \
    "caller stderr:" "$(sed 's/^/  /' "$tmp/caller.err")"
fi

if ! correlation="$(rfc1_correlate "$tmp/caller.out" "$tmp/peer.log")"; then
  then_failed "RFC1 did not observe the caller-owned root, its two client exchanges bound to their requests, or the post-return refusal" \
    "$correlation" \
    "caller exit status: $caller_status" \
    "caller stdout:" "$(sed 's/^/  /' "$tmp/caller.out")" \
    "peer log:" "$(sed 's/^/  /' "$tmp/peer.log")" \
    "caller stderr tail:" "$(tail -n 8 "$tmp/caller.err" | sed 's/^/  /')"
fi

if [ "$caller_status" -ne 0 ]; then
  then_failed "the caller exited $caller_status after emitting its records" \
    "caller stderr tail:" "$(tail -n 8 "$tmp/caller.err" | sed 's/^/  /')"
fi

root_tid="$(sed -n 's/^rfc1|root|tid=\([0-9]*\)|.*/\1/p' "$tmp/caller.out" | head -n 1)"
carrier_tids="$(sed -n 's/^rfc1|root|.*|carrierTids=\([0-9]*\)|.*/\1/p' "$tmp/caller.out" | head -n 1)"
post_result="$(grep '^rfc1|postReturn|' "$tmp/caller.out" | head -n 1 | sed 's/^rfc1|postReturn|result=//; s/|detail=.*$//')"

printf 'run-fresh-carriers-contract|RFC1|ok|root=caller|rootTid=%s|carrierTids=%s|exchanges=2|postReturn=%s|carrier-active-after=true|caller-exit=0\n' \
  "$root_tid" "$carrier_tids" "$post_result"

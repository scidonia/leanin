#!/usr/bin/env bash
#
# Lean delivery wake contract fixture. See tests/wake-handshake-lean-contract.md.
#
# Usage (from the repository root):
#   nix develop -c bash tests/wake-handshake-lean-contract.sh [WH4|WH5]
#
# The fixture builds tcpClient for its native link response, compiles the observer object
# tests/wake-handshake-lean-observer.c and the standalone caller tests/wake-handshake-lean-contract.lean,
# links the caller with the pass-through wrap observers, and runs the selected mode. WH4 asserts the
# owner-loop delivery wheel-wake elision and the foreign parked-wake control. WH5 applies the source
# proposition to wakeCarrierLoops plus the concurrent lifecycle stress under the watchdog.
#
# Exit statuses:
#   0   WH4's relations hold, or WH5's source proposition and concurrent stress hold
#   1   the selected scenario/focused check failed (a shape-valid record relation or source miss)
#   2   setup only (build, compile, link, usage, missing/malformed/repeated record, setup record,
#       unrecognized output line, or the shell watchdog)
set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'wake-handshake-lean-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WAKE_HANDSHAKE_LEAN_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_WAKE_HANDSHAKE_LEAN_BUILD_WATCHDOG:-1800}"

setup_error() {
  printf 'wake-handshake-lean-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'wake-handshake-lean-contract: %s THEN FAILED: %s\n' "$1" "$2" >&2
  shift 2
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

if [ "$#" -gt 1 ]; then
  setup_error "expected zero or one selector" "usage: nix develop -c bash tests/wake-handshake-lean-contract.sh [WH4|WH5]"
fi
if [ "$#" -eq 0 ]; then
  selectors=(WH4 WH5)
else
  case "$1" in
  WH4 | WH5) selectors=("$1") ;;
  *) setup_error "unknown selector: $1" "usage: nix develop -c bash tests/wake-handshake-lean-contract.sh [WH4|WH5]" ;;
  esac
fi

for tool in lake lean leanc timeout awk; do
  command -v "$tool" >/dev/null 2>&1 ||
    setup_error "$tool is not on PATH; run this script through the dev shell"
done

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wake-handshake-lean.XXXXXX")" ||
  setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

# --- record parsing ------------------------------------------------------------------------------

tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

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

record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k key
  local -A seen=()
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    key="${tok%%=*}"
    [ -z "${seen[$key]:-}" ] || return 1
    seen[$key]=1
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

is_decimal() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

REL_FAILURES=""
rel_note() {
  if [ -z "$REL_FAILURES" ]; then REL_FAILURES="$1"; else REL_FAILURES="$REL_FAILURES; $1"; fi
}
rel_req_eq() { [ "$2" = "$3" ] || rel_note "$1 is [$2], want [$3]"; }
rel_req_ne() { [ "$2" != "$3" ] || rel_note "$1 is [$2], want a value different from [$3]"; }
rel_req_dec() {
  is_decimal "$2" || rel_note "$1 [$2] is not a decimal value"
}
rel_req_pos() {
  if ! is_decimal "$2"; then
    rel_note "$1 [$2] is not a decimal value"
  elif [ "$((10#$2))" -le 0 ]; then
    rel_note "$1 [$2] is not positive"
  fi
}
rel_req_lt() {
  if ! is_decimal "$2" || ! is_decimal "$4"; then
    rel_note "$1: [$2] and [$3]=[$4] must both be decimal"
    return
  fi
  [ "$((10#$2))" -lt "$((10#$4))" ] || rel_note "$1: [$2] must be less than [$3]=[$4]"
}

parser_self_control() {
  local canon="owner_tid=11|done=1"
  record_is "$canon" owner_tid done || setup_error "self-control: record parser rejected the canonical shape"
  record_is "done=1" owner_tid done && setup_error "self-control: record parser accepted a missing field"
  record_is "owner_tid=11|owner_tid=11|done=1" owner_tid done && setup_error "self-control: record parser accepted a duplicated field"
  record_is "owner_tid=|done=1" owner_tid done && setup_error "self-control: record parser accepted an empty value"
  record_is "owner_tid=11|extra=1|done=1" owner_tid done && setup_error "self-control: record parser accepted an extra field"
  record_is "done=1|owner_tid=11" owner_tid done && setup_error "self-control: record parser accepted a reordered field"
  field owner_tid "owner_tid=11|owner_tid=12" >/dev/null 2>&1 && setup_error "self-control: field accepted a repeated key"
  field owner_tid "owner_tid=" >/dev/null 2>&1 && setup_error "self-control: field accepted an empty value"
  field missing "owner_tid=11" >/dev/null 2>&1 && setup_error "self-control: field accepted an absent key"
  is_decimal 42 || setup_error "self-control: decimal predicate rejected a decimal value"
  is_decimal 42x && setup_error "self-control: decimal predicate accepted a non-decimal value"
  is_decimal "" && setup_error "self-control: decimal predicate accepted an empty value"
}

validate_output() {
  local id="$1" file="$2"
  shift 2
  local line prefix matched
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
    "record:wakelean|case=$id|setupError="*)
      setup_error "$id reported a subject setup failure" "${line#record:wakelean|case=$id|setupError=}"
      ;;
    esac
    matched=0
    for prefix in "$@"; do
      case "$line" in
      "$prefix"*) matched=1; break ;;
      esac
    done
    [ "$matched" -eq 1 ] ||
      setup_error "$id wrote an unrecognized output line" "line: [$line]"
  done <"$file"
}

branch_body() {
  local file="$1" prefix="$2" what="$3" line
  local -a matches=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    "$prefix"*) matches+=("$line") ;;
    esac
  done <"$file"
  [ "${#matches[@]}" -eq 1 ] ||
    setup_error "$what: expected exactly one $prefix line, found ${#matches[@]}" \
      "output: $(head -c 400 "$file" 2>/dev/null || true)"
  printf '%s' "${matches[0]#"$prefix"}"
}

# --- WH4 relations -------------------------------------------------------------------------------

owner_keys=(owner_tid loop_handle conn_pinned conn_ctx conn_async accepted_loop owner_push_tid
  owner_resume_tid owner_result owner_wheel_wake_count owner_wheel_wake_other_ctx
  owner_async_send_count owner_async_send_other done)

foreign_keys=(owner_tid foreign_tid owner_conn_ctx owner_conn_async foreign_push_tid
  foreign_deliver_result foreign_parked_entry foreign_parked_mode foreign_wheel_wake_count
  foreign_wheel_wake_ctx foreign_wheel_wake_other_ctx foreign_async_send_count
  foreign_async_send_target foreign_async_send_other foreign_continuation_tid
  foreign_continuation_value foreign_wake_seq foreign_release_seq foreign_continuation_seq done)

owner_ok() {
  local rec="$1"
  record_is "$rec" "${owner_keys[@]}" || { rel_note "owner record shape mismatch"; return 1; }
  local owner_tid loop_handle conn_pinned conn_ctx conn_async accepted_loop owner_push_tid
  local owner_resume_tid owner_result wwc wwoc asc aso done
  owner_tid="$(field owner_tid "$rec")"
  loop_handle="$(field loop_handle "$rec")"
  conn_pinned="$(field conn_pinned "$rec")"
  conn_ctx="$(field conn_ctx "$rec")"
  conn_async="$(field conn_async "$rec")"
  accepted_loop="$(field accepted_loop "$rec")"
  owner_push_tid="$(field owner_push_tid "$rec")"
  owner_resume_tid="$(field owner_resume_tid "$rec")"
  owner_result="$(field owner_result "$rec")"
  wwc="$(field owner_wheel_wake_count "$rec")"
  wwoc="$(field owner_wheel_wake_other_ctx "$rec")"
  asc="$(field owner_async_send_count "$rec")"
  aso="$(field owner_async_send_other "$rec")"
  done="$(field done "$rec")"

  rel_req_pos owner_tid "$owner_tid"
  rel_req_pos loop_handle "$loop_handle"
  rel_req_dec conn_pinned "$conn_pinned"
  rel_req_eq "owner conn_pinned" "$conn_pinned" 1
  rel_req_pos conn_ctx "$conn_ctx"
  rel_req_pos conn_async "$conn_async"
  rel_req_eq "owner conn_ctx equals loop_handle" "$conn_ctx" "$loop_handle"
  rel_req_dec accepted_loop "$accepted_loop"
  rel_req_eq "owner accepted_loop equals owner_tid" "$accepted_loop" "$owner_tid"
  rel_req_dec owner_push_tid "$owner_push_tid"
  rel_req_eq "owner_push_tid equals owner_tid" "$owner_push_tid" "$owner_tid"
  rel_req_dec owner_resume_tid "$owner_resume_tid"
  rel_req_eq "owner_resume_tid equals owner_tid" "$owner_resume_tid" "$owner_tid"
  rel_req_eq "owner_result" "$owner_result" ok
  rel_req_dec owner_wheel_wake_count "$wwc"
  rel_req_eq "owner_wheel_wake_count" "$wwc" 0
  rel_req_dec owner_wheel_wake_other_ctx "$wwoc"
  rel_req_eq "owner_wheel_wake_other_ctx" "$wwoc" 0
  rel_req_dec owner_async_send_count "$asc"
  rel_req_eq "owner_async_send_count" "$asc" 0
  rel_req_dec owner_async_send_other "$aso"
  rel_req_eq "owner_async_send_other" "$aso" 0
  rel_req_dec done "$done"
  rel_req_eq "owner done" "$done" 1
  [ -z "$REL_FAILURES" ]
}

foreign_ok() {
  local rec="$1"
  record_is "$rec" "${foreign_keys[@]}" || { rel_note "foreign record shape mismatch"; return 1; }
  local owner_tid foreign_tid owner_conn_ctx owner_conn_async foreign_push_tid
  local foreign_deliver_result foreign_parked_entry foreign_parked_mode
  local fwc fwctx fwoc fac fact faco cont_tid cont_value wake_seq release_seq cont_seq done
  owner_tid="$(field owner_tid "$rec")"
  foreign_tid="$(field foreign_tid "$rec")"
  owner_conn_ctx="$(field owner_conn_ctx "$rec")"
  owner_conn_async="$(field owner_conn_async "$rec")"
  foreign_push_tid="$(field foreign_push_tid "$rec")"
  foreign_deliver_result="$(field foreign_deliver_result "$rec")"
  foreign_parked_entry="$(field foreign_parked_entry "$rec")"
  foreign_parked_mode="$(field foreign_parked_mode "$rec")"
  fwc="$(field foreign_wheel_wake_count "$rec")"
  fwctx="$(field foreign_wheel_wake_ctx "$rec")"
  fwoc="$(field foreign_wheel_wake_other_ctx "$rec")"
  fac="$(field foreign_async_send_count "$rec")"
  fact="$(field foreign_async_send_target "$rec")"
  faco="$(field foreign_async_send_other "$rec")"
  cont_tid="$(field foreign_continuation_tid "$rec")"
  cont_value="$(field foreign_continuation_value "$rec")"
  wake_seq="$(field foreign_wake_seq "$rec")"
  release_seq="$(field foreign_release_seq "$rec")"
  cont_seq="$(field foreign_continuation_seq "$rec")"
  done="$(field done "$rec")"

  rel_req_pos owner_tid "$owner_tid"
  rel_req_pos foreign_tid "$foreign_tid"
  rel_req_ne "foreign_tid differs from owner_tid" "$foreign_tid" "$owner_tid"
  rel_req_pos owner_conn_ctx "$owner_conn_ctx"
  rel_req_pos owner_conn_async "$owner_conn_async"
  rel_req_dec foreign_push_tid "$foreign_push_tid"
  rel_req_eq "foreign_push_tid equals foreign_tid" "$foreign_push_tid" "$foreign_tid"
  rel_req_eq "foreign_deliver_result" "$foreign_deliver_result" ok
  rel_req_dec foreign_parked_entry "$foreign_parked_entry"
  rel_req_eq "foreign_parked_entry" "$foreign_parked_entry" 1
  rel_req_dec foreign_parked_mode "$foreign_parked_mode"
  rel_req_eq "foreign_parked_mode" "$foreign_parked_mode" 1
  rel_req_dec foreign_wheel_wake_count "$fwc"
  rel_req_eq "foreign_wheel_wake_count" "$fwc" 1
  rel_req_dec foreign_wheel_wake_ctx "$fwctx"
  rel_req_eq "foreign_wheel_wake_ctx equals owner_conn_ctx" "$fwctx" "$owner_conn_ctx"
  rel_req_dec foreign_wheel_wake_other_ctx "$fwoc"
  rel_req_eq "foreign_wheel_wake_other_ctx" "$fwoc" 0
  rel_req_dec foreign_async_send_count "$fac"
  rel_req_eq "foreign_async_send_count" "$fac" 1
  rel_req_dec foreign_async_send_target "$fact"
  rel_req_eq "foreign_async_send_target equals owner_conn_async" "$fact" "$owner_conn_async"
  rel_req_dec foreign_async_send_other "$faco"
  rel_req_eq "foreign_async_send_other" "$faco" 0
  rel_req_dec foreign_continuation_tid "$cont_tid"
  rel_req_eq "foreign_continuation_tid equals owner_tid" "$cont_tid" "$owner_tid"
  rel_req_eq "foreign_continuation_value" "$cont_value" wh4-staged-value
  rel_req_dec foreign_wake_seq "$wake_seq"
  rel_req_dec foreign_release_seq "$release_seq"
  rel_req_dec foreign_continuation_seq "$cont_seq"
  rel_req_pos foreign_wake_seq "$wake_seq"
  rel_req_pos foreign_release_seq "$release_seq"
  rel_req_pos foreign_continuation_seq "$cont_seq"
  rel_req_lt "foreign_wake_seq < foreign_release_seq" "$wake_seq" foreign_release_seq "$release_seq"
  rel_req_lt "foreign_release_seq < foreign_continuation_seq" "$release_seq" foreign_continuation_seq "$cont_seq"
  rel_req_dec done "$done"
  rel_req_eq "foreign done" "$done" 1
  [ -z "$REL_FAILURES" ]
}

pair_ok() {
  local ob="$1" fb="$2"
  REL_FAILURES=""
  if ! owner_ok "$ob"; then return 1; fi
  if ! foreign_ok "$fb"; then return 1; fi
  local o_owner o_ctx o_async f_owner f_ctx f_async
  o_owner="$(field owner_tid "$ob")"
  o_ctx="$(field conn_ctx "$ob")"
  o_async="$(field conn_async "$ob")"
  f_owner="$(field owner_tid "$fb")"
  f_ctx="$(field owner_conn_ctx "$fb")"
  f_async="$(field owner_conn_async "$fb")"
  rel_req_eq "foreign owner_tid equals owner record owner_tid" "$f_owner" "$o_owner"
  rel_req_eq "foreign owner_conn_ctx equals owner record conn_ctx" "$f_ctx" "$o_ctx"
  rel_req_eq "foreign owner_conn_async equals owner record conn_async" "$f_async" "$o_async"
  [ -z "$REL_FAILURES" ]
}

wh4_relation_self_control() {
  local canon_owner='owner_tid=7|loop_handle=101|conn_pinned=1|conn_ctx=101|conn_async=202|accepted_loop=7|owner_push_tid=7|owner_resume_tid=7|owner_result=ok|owner_wheel_wake_count=0|owner_wheel_wake_other_ctx=0|owner_async_send_count=0|owner_async_send_other=0|done=1'
  local canon_foreign='owner_tid=7|foreign_tid=8|owner_conn_ctx=101|owner_conn_async=202|foreign_push_tid=8|foreign_deliver_result=ok|foreign_parked_entry=1|foreign_parked_mode=1|foreign_wheel_wake_count=1|foreign_wheel_wake_ctx=101|foreign_wheel_wake_other_ctx=0|foreign_async_send_count=1|foreign_async_send_target=202|foreign_async_send_other=0|foreign_continuation_tid=7|foreign_continuation_value=wh4-staged-value|foreign_wake_seq=10|foreign_release_seq=20|foreign_continuation_seq=30|done=1'
  pair_ok "$canon_owner" "$canon_foreign" ||
    setup_error "WH4 relation self-control rejected the canonical pair" "$REL_FAILURES"
  local near
  for near in \
    'owner_tid=7|loop_handle=101|conn_pinned=1|conn_ctx=101|conn_async=202|accepted_loop=7|owner_push_tid=7|owner_resume_tid=7|owner_result=ok|owner_wheel_wake_count=1|owner_wheel_wake_other_ctx=0|owner_async_send_count=0|owner_async_send_other=0|done=1' \
    'owner_tid=7|loop_handle=101|conn_pinned=1|conn_ctx=101|conn_async=202|accepted_loop=7|owner_push_tid=7|owner_resume_tid=7|owner_result=ok|owner_wheel_wake_count=0|owner_wheel_wake_other_ctx=0|owner_async_send_count=1|owner_async_send_other=0|done=1' \
    'owner_tid=7|loop_handle=101|conn_pinned=1|conn_ctx=101|conn_async=202|accepted_loop=8|owner_push_tid=7|owner_resume_tid=7|owner_result=ok|owner_wheel_wake_count=0|owner_wheel_wake_other_ctx=0|owner_async_send_count=0|owner_async_send_other=0|done=1' \
    'owner_tid=7|loop_handle=101|conn_pinned=1|conn_ctx=101|conn_async=202|accepted_loop=7|owner_push_tid=8|owner_resume_tid=7|owner_result=ok|owner_wheel_wake_count=0|owner_wheel_wake_other_ctx=0|owner_async_send_count=0|owner_async_send_other=0|done=1'; do
    if pair_ok "$near" "$canon_foreign"; then
      setup_error "WH4 relation self-control accepted a near-miss owner record" "record: [$near]"
    fi
  done
  for near in \
    'owner_tid=7|foreign_tid=7|owner_conn_ctx=101|owner_conn_async=202|foreign_push_tid=7|foreign_deliver_result=ok|foreign_parked_entry=1|foreign_parked_mode=1|foreign_wheel_wake_count=1|foreign_wheel_wake_ctx=101|foreign_wheel_wake_other_ctx=0|foreign_async_send_count=1|foreign_async_send_target=202|foreign_async_send_other=0|foreign_continuation_tid=7|foreign_continuation_value=wh4-staged-value|foreign_wake_seq=10|foreign_release_seq=20|foreign_continuation_seq=30|done=1' \
    'owner_tid=7|foreign_tid=8|owner_conn_ctx=101|owner_conn_async=202|foreign_push_tid=8|foreign_deliver_result=ok|foreign_parked_entry=1|foreign_parked_mode=1|foreign_wheel_wake_count=1|foreign_wheel_wake_ctx=102|foreign_wheel_wake_other_ctx=0|foreign_async_send_count=1|foreign_async_send_target=202|foreign_async_send_other=0|foreign_continuation_tid=7|foreign_continuation_value=wh4-staged-value|foreign_wake_seq=10|foreign_release_seq=20|foreign_continuation_seq=30|done=1' \
    'owner_tid=7|foreign_tid=8|owner_conn_ctx=101|owner_conn_async=202|foreign_push_tid=8|foreign_deliver_result=ok|foreign_parked_entry=1|foreign_parked_mode=1|foreign_wheel_wake_count=1|foreign_wheel_wake_ctx=101|foreign_wheel_wake_other_ctx=0|foreign_async_send_count=1|foreign_async_send_target=203|foreign_async_send_other=0|foreign_continuation_tid=7|foreign_continuation_value=wh4-staged-value|foreign_wake_seq=10|foreign_release_seq=20|foreign_continuation_seq=30|done=1' \
    'owner_tid=7|foreign_tid=8|owner_conn_ctx=101|owner_conn_async=202|foreign_push_tid=8|foreign_deliver_result=ok|foreign_parked_entry=1|foreign_parked_mode=0|foreign_wheel_wake_count=1|foreign_wheel_wake_ctx=101|foreign_wheel_wake_other_ctx=0|foreign_async_send_count=1|foreign_async_send_target=202|foreign_async_send_other=0|foreign_continuation_tid=7|foreign_continuation_value=wh4-staged-value|foreign_wake_seq=10|foreign_release_seq=20|foreign_continuation_seq=30|done=1' \
    'owner_tid=7|foreign_tid=8|owner_conn_ctx=101|owner_conn_async=202|foreign_push_tid=8|foreign_deliver_result=ok|foreign_parked_entry=1|foreign_parked_mode=1|foreign_wheel_wake_count=1|foreign_wheel_wake_ctx=101|foreign_wheel_wake_other_ctx=0|foreign_async_send_count=1|foreign_async_send_target=202|foreign_async_send_other=0|foreign_continuation_tid=7|foreign_continuation_value=wh4-staged-value|foreign_wake_seq=25|foreign_release_seq=20|foreign_continuation_seq=30|done=1' \
    'owner_tid=7|foreign_tid=8|owner_conn_ctx=101|owner_conn_async=202|foreign_push_tid=8|foreign_deliver_result=ok|foreign_parked_entry=1|foreign_parked_mode=1|foreign_wheel_wake_count=1|foreign_wheel_wake_ctx=101|foreign_wheel_wake_other_ctx=0|foreign_async_send_count=1|foreign_async_send_target=202|foreign_async_send_other=0|foreign_continuation_tid=7|foreign_continuation_value=other|foreign_wake_seq=10|foreign_release_seq=20|foreign_continuation_seq=30|done=1' \
    'owner_tid=7|foreign_tid=8|owner_conn_ctx=102|owner_conn_async=202|foreign_push_tid=8|foreign_deliver_result=ok|foreign_parked_entry=1|foreign_parked_mode=1|foreign_wheel_wake_count=1|foreign_wheel_wake_ctx=101|foreign_wheel_wake_other_ctx=0|foreign_async_send_count=1|foreign_async_send_target=202|foreign_async_send_other=0|foreign_continuation_tid=7|foreign_continuation_value=wh4-staged-value|foreign_wake_seq=10|foreign_release_seq=20|foreign_continuation_seq=30|done=1'; do
    if pair_ok "$canon_owner" "$near"; then
      setup_error "WH4 relation self-control accepted a near-miss foreign record" "record: [$near]"
    fi
  done
}

# --- WH5 source proposition and relations --------------------------------------------------------

# A source is accepted only when wakeCarrierLoops snapshots the handle list under exactly one
# carrierLoops.atomically block that contains no wake call or per-loop wake loop, and makes its one
# npUvCtxWheelWake call in a handle loop after that block returns.
wake_source_ok() {
  awk '
    function indent(s,   n) {
      n = 0
      while (n < length(s) && substr(s, n + 1, 1) == " ") n++
      return n
    }
    BEGIN { found = 0; inbody = 0; n = 0 }
    {
      line = $0
      sub(/\r$/, "", line)
      if (!found) {
        if (line ~ /^def wakeCarrierLoops([ \t:]|$)/) { found = 1; inbody = 1; n = 0 }
        next
      }
      if (inbody) {
        if (line ~ /^[ \t]*$/) { n++; lines[n] = line; next }
        if (line ~ /^[^ \t]/) { inbody = 0; next }
        n++; lines[n] = line; next
      }
    }
    END {
      if (!found || n == 0) exit 1
      while (n > 0 && lines[n] ~ /^[ \t]*$/) n--
      if (n == 0) exit 1
      acount = 0; aidx = 0; wcount = 0; widx = 0
      for (i = 1; i <= n; i++) {
        l = lines[i]
        if (index(l, "carrierLoops.atomically") > 0) { acount++; aidx = i }
        c = l
        k = gsub(/npUvCtxWheelWake/, "X", c)
        if (k > 0) { wcount += k; widx = i }
      }
      if (acount != 1 || wcount != 1) exit 1
      aline = lines[aidx]
      if (aline !~ /carrierLoops\.atomically[ \t]+do[ \t]*$/) exit 1
      if (aline !~ /^[ \t]*let[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]*←/) exit 1
      var = aline
      sub(/^[ \t]*let[ \t]+/, "", var)
      sub(/[ \t]*←.*$/, "", var)
      if (var !~ /^[A-Za-z_][A-Za-z0-9_]*$/) exit 1
      ia = indent(aline)
      block_end = aidx
      for (i = aidx + 1; i <= n; i++) {
        if (lines[i] ~ /^[ \t]*$/) continue
        if (indent(lines[i]) <= ia) break
        block_end = i
      }
      if (block_end <= aidx) exit 1
      block = ""
      for (i = aidx + 1; i <= block_end; i++) block = block "\n" lines[i]
      if (block !~ /byHandle/ || block !~ /nativeHandle/ || block !~ /map/) exit 1
      if (index(block, "npUvCtxWheelWake") > 0) exit 1
      if (block ~ /(^|[^A-Za-z0-9_])for[ \t]/) exit 1
      if (block ~ /(^|[^A-Za-z0-9_])while[ \t]/) exit 1
      if (widx <= block_end) exit 1
      wline = lines[widx]
      if (wline !~ /npUvCtxWheelWake[ \t]+/) exit 1
      pidx = widx - 1
      while (pidx > 0 && lines[pidx] ~ /^[ \t]*$/) pidx--
      if (pidx <= block_end) exit 1
      pline = lines[pidx]
      if (pline !~ /^[ \t]*for[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]+in[ \t]+/) exit 1
      if (pline !~ /[ \t]+do[ \t]*$/) exit 1
      lv = pline
      sub(/^[ \t]*for[ \t]+/, "", lv)
      sub(/[ \t].*$/, "", lv)
      tmp = pline
      sub(/^[ \t]*for[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]+in[ \t]+/, "", tmp)
      sub(/[ \t]+do[ \t]*$/, "", tmp)
      if (tmp != var) exit 1
      wtmp = wline
      sub(/.*npUvCtxWheelWake[ \t]+/, "", wtmp)
      sub(/[ \t\r]+$/, "", wtmp)
      if (wtmp != lv) exit 1
      exit 0
    }
  ' "$1"
}

wh5_keys=(owners cycles perTicket expectedCompleted completed expectedWakes wakes taskFailures
  failureCount failureText done)

wh5_record_ok() {
  local rec="$1"
  REL_FAILURES=""
  record_is "$rec" "${wh5_keys[@]}" || { rel_note "WH5 record shape mismatch"; return 1; }
  local owners cycles perTicket expectedCompleted completed expectedWakes wakes
  local taskFailures failureCount failureText done
  owners="$(field owners "$rec")"
  cycles="$(field cycles "$rec")"
  perTicket="$(field perTicket "$rec")"
  expectedCompleted="$(field expectedCompleted "$rec")"
  completed="$(field completed "$rec")"
  expectedWakes="$(field expectedWakes "$rec")"
  wakes="$(field wakes "$rec")"
  taskFailures="$(field taskFailures "$rec")"
  failureCount="$(field failureCount "$rec")"
  failureText="$(field failureText "$rec")"
  done="$(field done "$rec")"
  rel_req_dec owners "$owners"
  rel_req_dec cycles "$cycles"
  rel_req_dec perTicket "$perTicket"
  rel_req_dec expectedCompleted "$expectedCompleted"
  rel_req_dec completed "$completed"
  rel_req_dec expectedWakes "$expectedWakes"
  rel_req_dec wakes "$wakes"
  rel_req_dec taskFailures "$taskFailures"
  rel_req_dec failureCount "$failureCount"
  rel_req_eq owners "$owners" 3
  rel_req_eq cycles "$cycles" 3
  rel_req_eq perTicket "$perTicket" 4
  if is_decimal "$owners" && is_decimal "$cycles" && is_decimal "$perTicket" &&
    is_decimal "$expectedCompleted" && is_decimal "$completed" &&
    is_decimal "$expectedWakes" && is_decimal "$wakes"; then
    rel_req_eq "expectedCompleted equals owners*cycles" "$expectedCompleted" "$((10#$owners * 10#$cycles))"
    rel_req_eq "expectedWakes equals owners*cycles*perTicket" "$expectedWakes" "$((10#$owners * 10#$cycles * 10#$perTicket))"
    rel_req_eq "completed equals expectedCompleted" "$completed" "$expectedCompleted"
    rel_req_eq "wakes equals expectedWakes" "$wakes" "$expectedWakes"
  fi
  rel_req_eq taskFailures "$taskFailures" 0
  rel_req_eq failureCount "$failureCount" 0
  rel_req_eq failureText "$failureText" none
  rel_req_dec done "$done"
  rel_req_eq "WH5 done" "$done" 1
  [ -z "$REL_FAILURES" ]
}

wh5_relation_self_control() {
  local canon='owners=3|cycles=3|perTicket=4|expectedCompleted=9|completed=9|expectedWakes=36|wakes=36|taskFailures=0|failureCount=0|failureText=none|done=1'
  wh5_record_ok "$canon" ||
    setup_error "WH5 relation self-control rejected the canonical record" "$REL_FAILURES"
  local near
  for near in \
    'owners=3|cycles=3|perTicket=4|expectedCompleted=8|completed=8|expectedWakes=36|wakes=36|taskFailures=0|failureCount=0|failureText=none|done=1' \
    'owners=3|cycles=3|perTicket=4|expectedCompleted=9|completed=9|expectedWakes=36|wakes=35|taskFailures=0|failureCount=0|failureText=none|done=1' \
    'owners=4|cycles=3|perTicket=4|expectedCompleted=12|completed=12|expectedWakes=48|wakes=48|taskFailures=0|failureCount=0|failureText=none|done=1' \
    'owners=3|cycles=3|perTicket=4|expectedCompleted=9|completed=9|expectedWakes=36|wakes=36|taskFailures=1|failureCount=1|failureText=boom|done=1' \
    'owners=3|cycles=3|perTicket=4|expectedCompleted=9|completed=9|expectedWakes=36|wakes=36|taskFailures=0|failureCount=0|failureText=none|done=0'; do
    if wh5_record_ok "$near"; then
      setup_error "WH5 relation self-control accepted a near-miss record" "record: [$near]"
    fi
  done
}

wh5_source_self_control() {
  cat >"$tmp/wh5-positive.lean" <<'EOF'
def wakeCarrierLoops : BaseIO Unit := do
  let handles ← carrierLoops.atomically do
    let reg ← get
    return reg.byHandle.map (fun p => p.2.nativeHandle)
  for h in handles do
    npUvCtxWheelWake h
EOF
  cat >"$tmp/wh5-wake-in-lock.lean" <<'EOF'
def wakeCarrierLoops : BaseIO Unit := do
  let handles ← carrierLoops.atomically do
    let reg ← get
    for p in reg.byHandle do
      npUvCtxWheelWake p.2.nativeHandle
    return reg.byHandle.map (fun p => p.2.nativeHandle)
  for h in handles do
    npUvCtxWheelWake h
EOF
  cat >"$tmp/wh5-inline-lock.lean" <<'EOF'
def wakeCarrierLoops : BaseIO Unit := do
  carrierLoops.atomically do for p in (← get).byHandle do npUvCtxWheelWake p.2.nativeHandle
EOF
  wake_source_ok "$tmp/wh5-positive.lean" ||
    setup_error "WH5 source self-control rejected the canonical snapshot-then-wake body"
  if wake_source_ok "$tmp/wh5-wake-in-lock.lean"; then
    setup_error "WH5 source self-control accepted a wake inside the registry lock"
  fi
  if wake_source_ok "$tmp/wh5-inline-lock.lean"; then
    setup_error "WH5 source self-control accepted the inline in-lock wake body"
  fi
}

# --- setup ---------------------------------------------------------------------------------------

build_caller() {
  bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "lake build tcpClient failed" "$(tail -n 30 "$tmp/build.log")"
  local rsp="$repo_root/.lake/build/bin/tcpClient.rsp" link="$tmp/link.rsp"
  [ -f "$rsp" ] || setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  local lean_prefix
  lean_prefix="$(lean --print-prefix)" || setup_error "lean --print-prefix failed"
  bounded_build "${CC:-cc}" -O2 -pthread -I"$lean_prefix/include" -c \
    -o "$tmp/observer.o" tests/wake-handshake-lean-observer.c >"$tmp/observer.log" 2>&1 ||
    setup_error "the wake-handshake observer did not compile" "$(tail -n 40 "$tmp/observer.log")"
  bounded_build lake env lean --stdin -c "$tmp/caller.c" < tests/wake-handshake-lean-contract.lean \
    >"$tmp/lean.log" 2>&1 ||
    setup_error "the contract caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/caller.c" ] || setup_error "the contract caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/caller.c" "$tmp/observer.o" "@$link" \
    -Wl,--wrap=uv_async_init -Wl,--wrap=uv_async_send -Wl,--wrap=uv_run \
    -Wl,--wrap=np_uv_ctx_wheel_wake -Wl,--wrap=np_uv_ctx_run_nowait \
    -Wl,--wrap=np_uv_ctx_run_once_timeout >"$tmp/link.log" 2>&1 ||
    setup_error "the contract caller did not link" "$(tail -n 60 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the contract caller was not produced"
}

run_subject() {
  local id="$1" out="$2" err="$tmp/$1.err" status
  timeout "$WATCHDOG" "$tmp/caller" "$id" >"$out" 2>"$err"
  status=$?
  case "$status" in
  0) return 0 ;;
  124)
    setup_error "$id did not finish within ${WATCHDOG}s (watchdog)" "$(tail -n 20 "$err" 2>/dev/null || true)"
    ;;
  137)
    setup_error "$id was terminated by SIGKILL" "$(tail -n 20 "$err" 2>/dev/null || true)"
    ;;
  125 | 126 | 127)
    setup_error "GNU timeout could not run $id (exit $status)" "$(tail -n 20 "$err" 2>/dev/null || true)"
    ;;
  *)
    setup_error "$id exited $status before a valid record" \
      "stdout: $(head -c 400 "$out" 2>/dev/null || true)" \
      "stderr: $(tail -n 20 "$err" 2>/dev/null || true)"
    ;;
  esac
}

# --- selectors -----------------------------------------------------------------------------------

check_wh4() {
  parser_self_control
  wh4_relation_self_control
  local out="$tmp/WH4.out"
  run_subject WH4 "$out"
  validate_output WH4 "$out" \
    "record:wakelean|case=WH4|branch=owner|" \
    "record:wakelean|case=WH4|branch=foreign|"
  local ob fb
  ob="$(branch_body "$out" "record:wakelean|case=WH4|branch=owner|" "WH4 owner")" || exit 2
  fb="$(branch_body "$out" "record:wakelean|case=WH4|branch=foreign|" "WH4 foreign")" || exit 2
  record_is "$ob" "${owner_keys[@]}" ||
    setup_error "WH4 owner record is structurally malformed" "record: [$ob]"
  record_is "$fb" "${foreign_keys[@]}" ||
    setup_error "WH4 foreign record is structurally malformed" "record: [$fb]"
  if pair_ok "$ob" "$fb"; then
    printf 'wake-handshake-lean WH4: ok\n'
  else
    then_failed WH4 "$REL_FAILURES" "owner record: [$ob]" "foreign record: [$fb]"
  fi
}

check_wh5() {
  parser_self_control
  wh5_relation_self_control
  wh5_source_self_control
  local source_ok=1 source_message=""
  if ! wake_source_ok "$repo_root/LeanIn/Runtime/Io.lean"; then
    source_ok=0
    source_message="wakeCarrierLoops does not snapshot the handle list under carrierLoops.atomically and issue npUvCtxWheelWake only after that block returns"
  fi
  local out="$tmp/WH5.out"
  run_subject WH5 "$out"
  validate_output WH5 "$out" "record:wakelean|case=WH5|"
  local body
  body="$(branch_body "$out" "record:wakelean|case=WH5|" "WH5")" || exit 2
  record_is "$body" "${wh5_keys[@]}" ||
    setup_error "WH5 record is structurally malformed" "record: [$body]"
  local stress_ok=1
  if ! wh5_record_ok "$body"; then stress_ok=0; fi
  if [ "$source_ok" -eq 1 ] && [ "$stress_ok" -eq 1 ]; then
    printf 'wake-handshake-lean WH5: ok\n'
  else
    if [ "$source_ok" -eq 0 ]; then
      printf 'wake-handshake-lean WH5: source proposition failed: %s\n' "$source_message" >&2
    fi
    if [ "$stress_ok" -eq 0 ]; then
      printf 'wake-handshake-lean WH5: concurrent stress failed: %s\n' "$REL_FAILURES" >&2
      printf '  record: [%s]\n' "$body" >&2
    fi
    exit 1
  fi
}

build_caller
for sel in "${selectors[@]}"; do
  case "$sel" in
  WH4) check_wh4 ;;
  WH5) check_wh5 ;;
  esac
done

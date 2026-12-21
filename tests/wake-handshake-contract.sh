#!/usr/bin/env bash
#
# Wake-handshake contract for the socket shim. See tests/wake-handshake-contract.md.
#
# Builds the shim archive, compiles the C fixture against it with pass-through libuv link wrappers,
# runs the selected selector in one process, and parses the emitted WH|<selector>|... records.  A
# setup error (build, compile, link, missing or malformed record, watchdog, driver setup record) is
# exit 2.  A scenario's Then that does not hold is exit 1.  The watchdog only bounds the invocation;
# no Then reads a live clock.
#
# Usage, from the repository root:
#   nix develop -c bash tests/wake-handshake-contract.sh [WH1|WH2|WH3]
#
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || { printf 'setup error: cannot enter %s\n' "$repo_root" >&2; exit 2; }
readonly WATCHDOG="${LEANIN_WAKE_HANDSHAKE_WATCHDOG:-120}"
readonly BUILD_TIMEOUT="${LEANIN_BUILD_TIMEOUT:-1800}"
readonly netuv_lib=".lake/build/lib/libnetuv.a"

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for d in "$@"; do printf '  %s\n' "$d" >&2; done
  exit 2
}

[ "$#" -le 1 ] || setup_error "expected zero or one selector" \
  "usage: nix develop -c bash tests/wake-handshake-contract.sh [WH1|WH2|WH3]"
if [ "$#" -eq 0 ]; then
  selectors=(WH1 WH2 WH3)
else
  case "$1" in WH1|WH2|WH3) selectors=("$1") ;; *) setup_error "unknown selector: $1" ;; esac
fi

command -v lake >/dev/null 2>&1 ||
  setup_error "lake is not on PATH; run this script through the dev shell" \
    "usage: nix develop -c bash tests/wake-handshake-contract.sh [WH1|WH2|WH3]"
command -v leanc >/dev/null 2>&1 ||
  setup_error "leanc is not on PATH; run this script through the dev shell"
command -v lean >/dev/null 2>&1 ||
  setup_error "lean is not on PATH; run this script through the dev shell"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wake-handshake.XXXXXX")" ||
  setup_error "cannot create a temporary directory"
cleanup() { if [ "${WH_KEEP:-0}" = "1" ]; then printf 'kept: %s\n' "$tmp" >&2; else rm -rf "$tmp"; fi; }
trap cleanup EXIT

if ! timeout "$BUILD_TIMEOUT" lake build netuv >"$tmp/build.log" 2>&1; then
  setup_error "lake build netuv failed" "$(tail -n 30 "$tmp/build.log")"
fi
[ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: lake build netuv"

lean_prefix="$(lean --print-prefix)" || setup_error "lean --print-prefix failed"
if ! timeout "$WATCHDOG" "${CC:-cc}" -O2 -pthread -I"$lean_prefix/include" -c \
    -o "$tmp/wake-handshake-driver.o" tests/wake-handshake-driver.c >"$tmp/compile.log" 2>&1; then
  setup_error "the wake-handshake driver did not compile" "$(tail -n 40 "$tmp/compile.log")"
fi
if ! timeout "$WATCHDOG" leanc -O2 -pthread -o "$tmp/wake-handshake-driver" \
    "$tmp/wake-handshake-driver.o" "$netuv_lib" -luv \
    -Wl,--wrap=uv_async_init -Wl,--wrap=uv_async_send -Wl,--wrap=uv_run \
    -Wl,--wrap=uv_loop_init -Wl,--wrap=uv_timer_init -Wl,--wrap=uv_timer_start \
    -Wl,--wrap=uv_timer_stop -Wl,--wrap=uv_close -Wl,--wrap=uv_listen \
    -Wl,--wrap=uv_accept >"$tmp/link.log" 2>&1; then
  setup_error "the wake-handshake driver did not link" "$(tail -n 40 "$tmp/link.log")"
fi
[ -x "$tmp/wake-handshake-driver" ] || setup_error "the driver executable was not produced"

# --- record parsing ------------------------------------------------------------------------------
VAL=""
cur=""
fail_count=0

then_fail() {
  printf 'THEN FAIL [%s]: %s\n' "$cur" "$*" >&2
  fail_count=$((fail_count + 1))
}

declare -A F
parse_branch() {
  local name="$1" lines line count i tok k v
  local -a toks
  mapfile -t lines < <(grep -F "WH|$sel|event=branch|" "$records" | grep -F "|name=$name|")
  count=${#lines[@]}
  [ "$count" -eq 1 ] || setup_error "branch record '$name' occurred $count times (want exactly 1)"
  line="${lines[0]}"
  F=()
  local IFS='|'
  read -r -a toks <<< "$line"
  [ "${#toks[@]}" -ge 4 ] || setup_error "malformed branch record '$name'"
  [ "${toks[0]}" = "WH" ] && [ "${toks[1]}" = "$sel" ] ||
    setup_error "branch record '$name' has the wrong prefix"
  for ((i = 2; i < ${#toks[@]}; i++)); do
    tok="${toks[$i]}"
    case "$tok" in *=*) : ;; *) setup_error "malformed token in branch '$name': [$tok]" ;; esac
    k="${tok%%=*}"
    v="${tok#*=}"
    [ -n "$k" ] || setup_error "empty key in branch '$name'"
    [ -z "${F[$k]+x}" ] || setup_error "duplicate key '$k' in branch '$name'"
    F["$k"]="$v"
  done
  [ "${F[event]}" = "branch" ] || setup_error "branch record '$name' event field is not branch"
  [ "${F[name]}" = "$name" ] || setup_error "branch record '$name' name field mismatch"
  cur="$name"
}

need_field() {
  [ -n "${F[$1]+x}" ] || setup_error "$cur: missing field '$1'"
}

field_num() {
  need_field "$1"
  local v="${F[$1]}"
  case "$v" in '' | *[!0-9]*) setup_error "$cur: field '$1' is not a natural number: [$v]" ;; esac
  VAL="$v"
}

field_hex() {
  need_field "$1"
  local v="${F[$1]}"
  case "$v" in *[!0-9a-f]*) setup_error "$cur: field '$1' is not lowercase hex: [$v]" ;; esac
  VAL="$v"
}

eqf() {
  local want="$2"
  field_num "$1"
  [ "$VAL" = "$want" ] || then_fail "$1=$VAL, want $want"
}

neqf() {
  local bad="$2"
  field_num "$1"
  [ "$VAL" != "$bad" ] || then_fail "$1=$VAL, must differ from $bad"
}

gef() {
  local min="$2"
  field_num "$1"
  [ "$VAL" -ge "$min" ] || then_fail "$1=$VAL, want >= $min"
}

ltf() {
  field_num "$1"
  local a="$VAL"
  field_num "$2"
  [ "$a" -lt "$VAL" ] || then_fail "$1=$a, want < $2=$VAL"
}

eqnumf() {
  field_num "$1"
  local a="$VAL"
  field_num "$2"
  [ "$a" = "$VAL" ] || then_fail "$1=$a, want equal $2=$VAL"
}

eqhexf() {
  field_hex "$1"
  local a="$VAL"
  field_hex "$2"
  [ "$a" = "$VAL" ] || then_fail "$1=$a, want equal $2=$VAL"
}

eqhex_lit() {
  field_hex "$1"
  [ "$VAL" = "$2" ] || then_fail "$1=$VAL, want $2"
}

eqstr() {
  need_field "$1"
  [ "${F[$1]}" = "$2" ] || then_fail "$1=${F[$1]}, want $2"
}

nonempty_hex() {
  field_hex "$1"
  [ -n "$VAL" ] || then_fail "$1 is empty"
}

check_ctx_ids() {
  gef ctx_loop 1
  gef ctx_async 1
  gef wheel 1
}

check_zero_sends() {
  eqf send_targeted 0
  eqf send_other 0
  eqf send_target 0
}

check_one_send_async() {
  field_num ctx_async
  local a="$VAL"
  eqf send_targeted 1
  eqf send_other 0
  eqf send_target "$a"
}

check_foreign_one_async() {
  field_num ctx_async
  local a="$VAL"
  eqf foreign_targeted 1
  eqf foreign_other 0
  eqf foreign_target "$a"
}

validate_records_file() {
  [ -s "$records" ] || setup_error "the driver produced no records"
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || setup_error "empty record line"
    case "$line" in
      "WH|$sel|event=setup|"*) setup_error "driver setup failure" "${line#WH|$sel|event=setup|}" ;;
      "WH|$sel|event=raw|"*)
        case "$line" in
          *"|window="*"|kind="*"|seq="*) : ;;
          *) setup_error "malformed raw record: $line" ;;
        esac
        ;;
      "WH|$sel|event=branch|"*) : ;;
      *) setup_error "malformed record line: $line" ;;
    esac
  done <"$records"
}

check_branch_total() {
  local want="$1" total
  total=$(grep -cF "WH|$sel|event=branch|" "$records" || true)
  [ "$total" -eq "$want" ] || setup_error "expected $want branch records, found $total"
}

run_driver() {
  local out status
  out="$(timeout "$WATCHDOG" "$tmp/wake-handshake-driver" "$sel" 2>"$tmp/$sel.err")"
  status=$?
  printf '%s\n' "$out" >"$records"
  if [ "$status" -eq 124 ]; then
    setup_error "the driver did not finish within ${WATCHDOG}s (watchdog)" "$(tail -n 20 "$tmp/$sel.err")"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "the driver exited $status before completing its records" \
      "$(grep -F "event=setup|" "$records" | tail -n 3 || true)" "$(tail -n 20 "$tmp/$sel.err")"
  fi
}

# --- WH1 -----------------------------------------------------------------------------------------
validate_WH1() {
  parse_branch wh1-queued
  check_ctx_ids
  eqnumf ctx_async_loop ctx_loop
  eqf submit_ret 1
  eqf return 1
  eqf uv_run_once 0
  gef uv_run_nowait 1
  eqf wheel_start_count 1
  eqf wheel_stop_count 1
  eqnumf wheel_start_timer wheel
  eqnumf wheel_stop_timer wheel
  eqf wheel_timeout 100
  eqf wheel_repeat 0
  ltf wheel_start_seq nowait_seq
  ltf nowait_seq wheel_stop_seq
  eqf ev_kind 3
  eqnumf ev_conn submitted
  eqf ev_arg 0
  eqnumf ev_ticket submitted_ticket
  eqhexf peer_hex submitted_hex
  eqhexf submitted_hex expected_hex
  nonempty_hex expected_hex

  parse_branch wh1-idle
  check_ctx_ids
  eqnumf ctx_async_loop ctx_loop
  eqf return 1
  eqf uv_run_once 1
  eqf uv_run_nowait 0
  check_one_send_async
  check_branch_total 2
}

# --- WH2 -----------------------------------------------------------------------------------------
validate_WH2() {
  local tag
  for tag in nonzero default; do
    parse_branch "wh2-$tag-parked"
    check_ctx_ids
    eqf foreign_ret 1
    check_one_send_async
    eqf park_ret 1
    eqf next_ret 1
    eqf ev_kind 2
    eqnumf ev_conn submitted
    eqf ev_arg 1
    eqhexf taken_hex expected_hex
    eqf expected_hex 53

    parse_branch "wh2-$tag-unparked"
    check_ctx_ids
    eqf sub_ret 1
    check_zero_sends
    eqf next_ret 1
    eqf uv_run_once 0
    gef uv_run_nowait 1
    eqf ev_kind 2
    eqnumf ev_conn submitted
    eqf ev_arg 1
    eqhexf taken_hex expected_hex
    eqhex_lit expected_hex 53
  done
  check_branch_total 4
}

# --- WH3 -----------------------------------------------------------------------------------------
validate_WH3() {
  # WH3-a
  parse_branch wh3-a-read
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf next_ret 1
  eqf ev_kind 2
  eqnumf ev_conn submitted
  eqf ev_arg 1
  eqhexf taken_hex expected_hex
  eqhex_lit expected_hex 53

  parse_branch wh3-a-write
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf next_ret 1
  eqf ev_kind 3
  eqnumf ev_conn submitted
  eqf ev_arg 0
  nonempty_hex expected_hex
  eqhexf peer_hex expected_hex

  parse_branch wh3-a-writev
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf next_ret 1
  eqf ev_kind 3
  eqnumf ev_conn submitted
  eqf ev_arg 0
  nonempty_hex expected_hex
  eqhexf peer_hex expected_hex

  parse_branch wh3-a-shutdown
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf next_ret 1
  eqf ev_kind 4
  eqnumf ev_conn submitted
  eqf ev_arg 0
  eqf peer_eof 1

  parse_branch wh3-a-close
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf next_ret 1
  eqf ev_kind 10
  eqnumf ev_conn submitted
  eqf ev_arg 0

  parse_branch wh3-a-stop_listener
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf mode_before 2
  eqf mode_after 0
  field_num next_ret

  parse_branch wh3-a-connect
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf ev_kind 8
  eqnumf ev_arg token
  gef ev_conn 1
  field_num next_ret

  # WH3-b
  parse_branch wh3-b-wheel_wake
  check_ctx_ids
  eqf raw_unit 1
  check_zero_sends
  eqf uv_run_once 0
  gef uv_run_nowait 1
  field_num next_ret

  parse_branch wh3-b-stop_accepts
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf uv_run_once 0
  gef uv_run_nowait 1
  field_num next_ret

  # WH3-c
  parse_branch wh3-c-read
  check_ctx_ids
  eqf foreign_ret 1
  check_foreign_one_async
  eqf park_ret 1
  eqf next_ret 1
  eqf ev_kind 2
  eqnumf ev_conn submitted
  eqf ev_arg 1
  eqhexf taken_hex expected_hex
  eqhex_lit expected_hex 53

  parse_branch wh3-c-write
  check_ctx_ids
  eqf foreign_ret 1
  check_foreign_one_async
  eqf park_ret 1
  eqf next_ret 1
  eqf ev_kind 3
  eqnumf ev_conn submitted
  eqf ev_arg 0
  nonempty_hex expected_hex
  eqhexf peer_hex expected_hex

  parse_branch wh3-c-writev
  check_ctx_ids
  eqf foreign_ret 1
  check_foreign_one_async
  eqf park_ret 1
  eqf next_ret 1
  eqf ev_kind 3
  eqnumf ev_conn submitted
  eqf ev_arg 0
  nonempty_hex expected_hex
  eqhexf peer_hex expected_hex

  parse_branch wh3-c-shutdown
  check_ctx_ids
  eqf foreign_ret 1
  check_foreign_one_async
  eqf park_ret 1
  eqf next_ret 1
  eqf ev_kind 4
  eqnumf ev_conn submitted
  eqf ev_arg 0
  eqf peer_eof 1

  parse_branch wh3-c-close
  check_ctx_ids
  eqf foreign_ret 1
  check_foreign_one_async
  eqf park_ret 1
  eqf next_ret 1
  eqf ev_kind 10
  eqnumf ev_conn submitted
  eqf ev_arg 0

  parse_branch wh3-c-wheel_wake
  check_ctx_ids
  eqf foreign_raw_unit 1
  check_foreign_one_async
  eqf park_ret 1

  parse_branch wh3-c-stop_listener
  check_ctx_ids
  eqf foreign_ret 1
  check_foreign_one_async
  field_num park_ret
  field_num next_ret
  eqf mode_before 2
  eqf mode_after 0

  # WH3-d
  parse_branch wh3-d-stop
  check_ctx_ids
  gef listener 1
  eqf stop_ok 1
  check_foreign_one_async
  eqf first_ret 1
  eqf second_ret 2
  gef async_closed 1
  gef listener_closed 1
  gef async_close_count 1

  # WH3-j
  parse_branch wh3-j-no-send-after-close
  check_ctx_ids
  gef async_closed_before 1
  eqf wheel_raw 1
  eqf stop_ok 1
  eqf stop_accepts_ret 1
  eqf stop_listener_ret 0
  eqf write_ret 0
  check_zero_sends

  # WH3-e
  parse_branch wh3-e-stop
  check_ctx_ids
  eqf stop_ok 1
  check_zero_sends
  eqf next_ret 2

  # WH3-f
  parse_branch wh3-f-stop_accepts-unparked
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf uv_run_once 0
  gef uv_run_nowait 1
  field_num next_ret

  parse_branch wh3-f-stop_accepts-parked
  check_ctx_ids
  eqf foreign_ret 1
  check_foreign_one_async
  eqf park_ret 1

  # WH3-g
  parse_branch wh3-g-stop_listener-unparked
  check_ctx_ids
  eqf sub_ret 1
  check_zero_sends
  eqf mode_before 2
  eqf mode_after 0
  field_num next_ret

  parse_branch wh3-g-stop_listener-parked
  check_ctx_ids
  eqf foreign_ret 1
  check_foreign_one_async
  field_num park_ret
  field_num next_ret
  eqf mode_before 2
  eqf mode_after 0

  # WH3-h
  local h_t_async h_s_async h_src_id h_adopt_conn
  parse_branch wh3-h-source
  gef s_async 1
  field_num s_async; h_s_async="$VAL"
  gef t_async 1
  field_num t_async; h_t_async="$VAL"
  gef s_loop 1
  gef src_id 1
  field_num src_id; h_src_id="$VAL"
  eqf s_sub_ret 1
  eqf s_sub_targeted 0
  eqf s_sub_other 0
  eqf s_sub_target 0
  eqf s_next_ret 1
  eqf s_next_once 0
  gef s_next_nowait 1
  eqf t_parked_targeted 1
  eqf t_parked_other 0
  eqf t_parked_target "$h_t_async"
  eqf t_first_ret 1

  parse_branch wh3-h-adopt
  eqf s_async "$h_s_async"
  eqf t_async "$h_t_async"
  eqf s_park_ret 1
  eqf s_parked_targeted 1
  eqf s_parked_other 0
  eqf s_parked_target "$h_s_async"
  eqf ev_kind 16
  eqf ev_arg 0
  gef ev_conn 1
  neqf ev_conn "$h_src_id"
  field_num ev_conn; h_adopt_conn="$VAL"
  eqnumf ev_ticket expected_ticket
  gef expected_ticket 1
  eqf src_id "$h_src_id"

  parse_branch wh3-h-commit
  eqf s_async "$h_s_async"
  eqf src_id "$h_src_id"
  field_num s_commit_ret
  eqf ev_kind 18
  eqf ev_conn "$h_src_id"
  eqf ev_arg 0
  eqnumf ev_ticket expected_ticket
  gef expected_ticket 1
  gef accepted_handle 1
  gef source_closed 1

  parse_branch wh3-h-roundtrip
  eqf new_id "$h_adopt_conn"
  eqf write_ev_kind 3
  eqf write_ev_conn "$h_adopt_conn"
  eqf write_ev_arg 0
  eqf read_ev_kind 2
  eqf read_ev_conn "$h_adopt_conn"
  gef read_ev_arg 1
  nonempty_hex expected_peer_hex
  eqhexf peer_hex expected_peer_hex
  eqhexf submitted_peer_hex expected_peer_hex
  nonempty_hex expected_reply_hex
  eqhexf taken_hex expected_reply_hex

  parse_branch wh3-h-free
  eqf s_free_ret 1
  eqf t_free_ret 1

  # WH3-i
  parse_branch wh3-i-free-live
  check_ctx_ids
  eqf free_ret 1
  check_zero_sends
  gef async_closed_by_free 1
  eqf post_wheel_raw 1
  eqf post_stop_ok 1
  eqf post_stop_accepts_ret 0
  eqf post_stop_listener_ret 0
  eqf post_write_ret 0
  eqf post_send_targeted 0
  eqf post_send_other 0
  eqf post_send_target 0

  parse_branch wh3-i-free-stopped
  check_ctx_ids
  eqf stop_ret 2
  eqf free_ret 1
  gef async_closed_before 1
  check_zero_sends

  check_branch_total 30
}

records=""
two_failures=0
for sel in "${selectors[@]}"; do
  records="$tmp/$sel.records"
  run_driver
  validate_records_file
  fail_count=0
  "validate_$sel"
  if [ "$fail_count" -gt 0 ]; then
    printf 'wake-handshake %s: %d failed assertion(s)\n' "$sel" "$fail_count" >&2
    two_failures=1
  else
    printf 'wake-handshake %s: ok\n' "$sel"
  fi
done
exit "$two_failures"

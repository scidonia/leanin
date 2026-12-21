#!/usr/bin/env bash
#
# Write-handshake contract for the socket shim. See tests/wake-handshake-write-contract.md.
#
# Builds the shim archive, compiles the C fixture against it with pass-through libuv/allocation
# link wrappers, runs the selected selector (WH6 or WH7) in one process, and parses the emitted
# WH|<selector>|... records strictly.  A setup error (build, compile, link, missing/malformed or
# duplicate record, watchdog, driver setup record) is exit 2.  A scenario or focused-check
# relation that does not hold is exit 1.  The watchdog only bounds the invocation; no relation
# reads a live clock.
#
# Usage, from the repository root:
#   nix develop -c bash tests/wake-handshake-write-contract.sh [WH6|WH7]
#
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || { printf 'setup error: cannot enter %s\n' "$repo_root" >&2; exit 2; }
readonly WATCHDOG="${LEANIN_WAKE_HANDSHAKE_WRITE_WATCHDOG:-120}"
readonly BUILD_TIMEOUT="${LEANIN_BUILD_TIMEOUT:-1800}"
readonly netuv_lib=".lake/build/lib/libnetuv.a"

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for d in "$@"; do printf '  %s\n' "$d" >&2; done
  exit 2
}

[ "$#" -le 1 ] || setup_error "expected zero or one selector" \
  "usage: nix develop -c bash tests/wake-handshake-write-contract.sh [WH6|WH7]"
if [ "$#" -eq 0 ]; then
  selectors=(WH6 WH7)
else
  case "$1" in WH6|WH7) selectors=("$1") ;; *) setup_error "unknown selector: $1" ;; esac
fi

command -v lake >/dev/null 2>&1 ||
  setup_error "lake is not on PATH; run this script through the dev shell" \
    "usage: nix develop -c bash tests/wake-handshake-write-contract.sh [WH6|WH7]"
command -v leanc >/dev/null 2>&1 ||
  setup_error "leanc is not on PATH; run this script through the dev shell"
command -v lean >/dev/null 2>&1 ||
  setup_error "lean is not on PATH; run this script through the dev shell"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wake-handshake-write.XXXXXX")" ||
  setup_error "cannot create a temporary directory"
cleanup() { if [ "${WH_KEEP:-0}" = "1" ]; then printf 'kept: %s\n' "$tmp" >&2; else rm -rf "$tmp"; fi; }
trap cleanup EXIT

if ! timeout "$BUILD_TIMEOUT" lake build netuv >"$tmp/build.log" 2>&1; then
  setup_error "lake build netuv failed" "$(tail -n 30 "$tmp/build.log")"
fi
[ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: lake build netuv"

lean_prefix="$(lean --print-prefix)" || setup_error "lean --print-prefix failed"
if ! timeout "$WATCHDOG" "${CC:-cc}" -O2 -pthread -I"$lean_prefix/include" -c \
    -o "$tmp/wake-handshake-write-driver.o" tests/wake-handshake-write-driver.c \
    >"$tmp/compile.log" 2>&1; then
  setup_error "the write-handshake driver did not compile" "$(tail -n 40 "$tmp/compile.log")"
fi
if ! timeout "$WATCHDOG" leanc -O2 -pthread -o "$tmp/wake-handshake-write-driver" \
    "$tmp/wake-handshake-write-driver.o" "$netuv_lib" -luv \
    -Wl,--wrap=malloc -Wl,--wrap=realloc -Wl,--wrap=calloc -Wl,--wrap=memcpy \
    -Wl,--wrap=__memcpy_chk -Wl,--wrap=uv_try_write -Wl,--wrap=uv_write -Wl,--wrap=uv_run \
    -Wl,--wrap=uv_listen -Wl,--wrap=uv_accept >"$tmp/link.log" 2>&1; then
  setup_error "the write-handshake driver did not link" "$(tail -n 40 "$tmp/link.log")"
fi
[ -x "$tmp/wake-handshake-write-driver" ] || setup_error "the driver executable was not produced"

# --- schemas and strict record loading -----------------------------------------------------------

VAL=""
cur=""
fail_count=0
declare -A F=()

then_fail() {
  printf 'THEN FAIL [%s]: %s\n' "$cur" "$*" >&2
  fail_count=$((fail_count + 1))
}

window_allowed() {
  local selector="$1" w="$2"
  case "$selector:$w" in
    WH6:wh6-full-submit|WH6:wh6-full-apply|WH6:wh6-plain-submit|WH6:wh6-plain-apply|WH6:wh6-partial-submit|WH6:wh6-partial-apply|WH6:wh6-partial-tail-submit|WH6:wh6-partial-tail-apply|WH6:wh6-error-submit|WH6:wh6-error-apply) return 0 ;;
    WH7:wh7-shape-a-submit|WH7:wh7-shape-a-apply|WH7:wh7-shape-b-submit|WH7:wh7-shape-b-apply|WH7:wh7-shape-c-submit|WH7:wh7-shape-c-apply) return 0 ;;
    *) return 1 ;;
  esac
}

branch_keys() {
  local selector="$1" name="$2"
  case "$selector:$name" in
    WH6:wh6-full)
      printf '%s\n' "conn ticket submit_ret apply_ret total block_ptr subm_match_count subm_match_size pre_try_alloc_count pre_try_alloc_ptr pre_try_alloc_size try_write_count try_stream accepted_stream try_base try_len try_ret_negative try_ret_magnitude uv_write_count ev_count ev_kind ev_conn ev_arg ev_ticket expected_hex peer_hex mutated" ;;
    WH6:wh6-plain)
      printf '%s\n' "conn ticket submit_ret apply_ret accepted_stream total block_ptr subm_match_count subm_match_size pre_write_alloc_count pre_write_alloc_ptr pre_write_alloc_size uv_write_count uv_write_req uv_write_req_from_heap uv_write_stream uv_write_base uv_write_len ev_count ev_kind ev_conn ev_arg ev_ticket expected_hex peer_hex" ;;
    WH6:wh6-partial)
      printf '%s\n' "conn ticket1 ticket2 submit1_ret apply1_ret accepted_stream total block_ptr subm_match_count subm_match_size pre_try_alloc_count pre_try_alloc_ptr pre_try_alloc_size try_write_count try_stream try_base try_len try_ret_negative try_ret_magnitude uv_write_count uv_write_req uv_write_req_from_heap uv_write_stream uv_write_base uv_write_len ev_before_tail tail_submit_ret tail_apply_ret tail_total tail_block_ptr tail_subm_match_count tail_subm_match_size tail_pre_write_alloc_count tail_pre_write_alloc_ptr tail_pre_write_alloc_size tail_uv_write_count tail_uv_write_req tail_uv_write_req_from_heap tail_uv_write_stream tail_uv_write_base tail_uv_write_len ev_count ev1_kind ev1_conn ev1_arg ev1_ticket ev2_kind ev2_conn ev2_arg ev2_ticket peer_len expected_len peer_hash expected_hash peer_exact tail_expected_hex tail_peer_hex" ;;
    WH6:wh6-error)
      printf '%s\n' "conn ticket_shutdown ticket_err shutdown_ev_kind shutdown_ev_conn shutdown_ev_arg shutdown_ev_ticket submit_ret apply_ret accepted_stream total try_write_count try_stream try_len try_ret_negative try_ret_is_eagain try_ret_magnitude pre_try_alloc_count pre_try_alloc_ptr pre_try_alloc_size uv_write_count ev_count ev_kind ev_conn ev_arg ev_ticket peer_eof_before peer_eof peer_bytes" ;;
    WH7:wh7-shape-a)
      printf '%s\n' "conn ticket submit_ret apply_ret accepted_stream total block_ptr block_size subm_match_count subm_match_size subm_memcpy_count subm_memcpy_bytes apply_block_memcpy_count try_write_count try_stream try_base try_len try_ret_negative try_ret_magnitude uv_write_count ev_count ev_kind ev_conn ev_arg ev_ticket expected_hex peer_hex peer_len expected_len mutated" ;;
    WH7:wh7-shape-b)
      printf '%s\n' "conn ticket submit_ret apply_ret accepted_stream total block_ptr block_size subm_block_memcpy_count apply_try_write_count apply_uv_write_count ev_count ev_kind ev_conn ev_arg ev_ticket peer_len peer_empty" ;;
    WH7:wh7-shape-c)
      printf '%s\n' "conn ticket submit_ret apply_ret accepted_stream total block_ptr block_size subm_match_count subm_match_size subm_memcpy_count subm_memcpy_bytes apply_block_memcpy_count try_write_count try_stream try_base try_len try_ret_negative try_ret_magnitude uv_write_count uv_write_stream uv_write_base uv_write_len ev_count ev_kind ev_conn ev_arg ev_ticket peer_len expected_len peer_hash expected_hash peer_exact" ;;
    WH7:wh7-decision)
      printf '%s\n' "decision no_timing_threshold shape_a_total shape_b_total shape_c_total" ;;
    *) return 1 ;;
  esac
}

validate_branch_value() {
  local selector="$1" name="$2" key="$3" val="$4"
  local len=${#val}
  if [ "$len" -eq 0 ]; then setup_error "branch '$name' key '$key' has an empty value"; fi
  case "$key" in
    expected_hex|peer_hex|tail_expected_hex|tail_peer_hex|peer_hash|expected_hash)
      case "$val" in *[!0-9a-f]*) setup_error "branch '$name' key '$key' is not lowercase hex: [$val]" ;; esac
      [ $((len % 2)) -eq 0 ] || setup_error "branch '$name' hex key '$key' has odd length"
      ;;
    decision)
      case "$val" in *[!a-z0-9-]*) setup_error "branch '$name' decision has malformed value: [$val]" ;; esac
      ;;
    *)
      case "$val" in ''|*[!0-9]*) setup_error "branch '$name' key '$key' is not a natural number: [$val]" ;; esac
      ;;
  esac
}

key_is() { # token expected_key
  case "$1" in "$2"=*) return 0 ;; *) return 1 ;; esac
}

strict_load() {
  local file="$1" selector="$2"
  [ -s "$file" ] || setup_error "records file is empty or missing: $file"
  local -A BRANCH_SEEN=() RAW_LAST_SEQ=() RAW_CLOSED=()
  local line lineno=0 prev_window=""
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    [ -n "$line" ] || setup_error "empty record line at line $lineno"
    case "$line" in '|'*) setup_error "record line $lineno has an empty field" ;; esac
    case "$line" in *'|') setup_error "record line $lineno has an empty field" ;; esac
    case "$line" in *'||'*) setup_error "record line $lineno has an empty field" ;; esac
    local -a toks
    IFS='|' read -r -a toks <<< "$line"
    [ "${#toks[@]}" -ge 3 ] || setup_error "malformed record line $lineno"
    [ "${toks[0]}" = "WH" ] || setup_error "record line $lineno does not start with WH"
    [ "${toks[1]}" = "$selector" ] || setup_error "record line $lineno selector is not $selector"
    local evtok="${toks[2]}"
    case "$evtok" in
      event=setup)
        setup_error "driver setup failure" "${line#WH|$selector|event=setup|}"
        ;;
      event=raw)
        [ "${#toks[@]}" -ge 6 ] || setup_error "malformed raw record at line $lineno"
        local w="${toks[3]#window=}"
        [ "${toks[3]}" = "window=$w" ] && [ -n "$w" ] ||
          setup_error "raw record at line $lineno lacks a window field"
        window_allowed "$selector" "$w" || setup_error "raw record at line $lineno unknown window: $w"
        local k="${toks[4]#kind=}"
        [ "${toks[4]}" = "kind=$k" ] && [ -n "$k" ] ||
          setup_error "raw record at line $lineno lacks a kind field"
        local seq="${toks[5]#seq=}"
        [ "${toks[5]}" = "seq=$seq" ] && [[ "$seq" =~ ^[0-9]+$ ]] ||
          setup_error "raw record at line $lineno malformed seq"
        local expect_tokens=0 i=6 tok kk vv
        case "$k" in
          alloc)
            expect_tokens=9
            [ "${#toks[@]}" -eq "$expect_tokens" ] || setup_error "raw alloc record line $lineno has wrong field count"
            key_is "${toks[6]}" op || setup_error "raw alloc line $lineno field order: op"
            key_is "${toks[7]}" ptr || setup_error "raw alloc line $lineno field order: ptr"
            key_is "${toks[8]}" size || setup_error "raw alloc line $lineno field order: size"
            vv="${toks[6]#*=}"
            case "$vv" in malloc|realloc|calloc) ;; *) setup_error "raw alloc line $lineno op: $vv" ;; esac
            for i in 8 9; do
              vv="${toks[$((i - 1))]#*=}"
              [[ "$vv" =~ ^[0-9]+$ ]] || setup_error "raw alloc line $lineno numeric field: [$vv]"
            done
            ;;
          memcpy)
            expect_tokens=9
            [ "${#toks[@]}" -eq "$expect_tokens" ] || setup_error "raw memcpy record line $lineno has wrong field count"
            key_is "${toks[6]}" dst || setup_error "raw memcpy line $lineno field order: dst"
            key_is "${toks[7]}" src || setup_error "raw memcpy line $lineno field order: src"
            key_is "${toks[8]}" len || setup_error "raw memcpy line $lineno field order: len"
            for i in 7 8 9; do
              vv="${toks[$((i - 1))]#*=}"
              [[ "$vv" =~ ^[0-9]+$ ]] || setup_error "raw memcpy line $lineno numeric field: [$vv]"
            done
            ;;
          try_write)
            expect_tokens=10
            [ "${#toks[@]}" -eq "$expect_tokens" ] || setup_error "raw try_write record line $lineno has wrong field count"
            key_is "${toks[6]}" stream || setup_error "raw try_write line $lineno field order: stream"
            key_is "${toks[7]}" base || setup_error "raw try_write line $lineno field order: base"
            key_is "${toks[8]}" len || setup_error "raw try_write line $lineno field order: len"
            key_is "${toks[9]}" ret || setup_error "raw try_write line $lineno field order: ret"
            for i in 7 8 9; do
              vv="${toks[$((i - 1))]#*=}"
              [[ "$vv" =~ ^[0-9]+$ ]] || setup_error "raw try_write line $lineno numeric field: [$vv]"
            done
            vv="${toks[9]#*=}"
            [[ "$vv" =~ ^-?[0-9]+$ ]] || setup_error "raw try_write line $lineno signed ret: [$vv]"
            ;;
          uv_write)
            expect_tokens=11
            [ "${#toks[@]}" -eq "$expect_tokens" ] || setup_error "raw uv_write record line $lineno has wrong field count"
            key_is "${toks[6]}" req || setup_error "raw uv_write line $lineno field order: req"
            key_is "${toks[7]}" stream || setup_error "raw uv_write line $lineno field order: stream"
            key_is "${toks[8]}" base || setup_error "raw uv_write line $lineno field order: base"
            key_is "${toks[9]}" len || setup_error "raw uv_write line $lineno field order: len"
            key_is "${toks[10]}" ret || setup_error "raw uv_write line $lineno field order: ret"
            for i in 7 8 9 10; do
              vv="${toks[$((i - 1))]#*=}"
              [[ "$vv" =~ ^[0-9]+$ ]] || setup_error "raw uv_write line $lineno numeric field: [$vv]"
            done
            vv="${toks[10]#*=}"
            [[ "$vv" =~ ^-?[0-9]+$ ]] || setup_error "raw uv_write line $lineno signed ret: [$vv]"
            ;;
          uv_run)
            expect_tokens=8
            [ "${#toks[@]}" -eq "$expect_tokens" ] || setup_error "raw uv_run record line $lineno has wrong field count"
            key_is "${toks[6]}" loop || setup_error "raw uv_run line $lineno field order: loop"
            key_is "${toks[7]}" mode || setup_error "raw uv_run line $lineno field order: mode"
            for i in 7 8; do
              vv="${toks[$((i - 1))]#*=}"
              [[ "$vv" =~ ^[0-9]+$ ]] || setup_error "raw uv_run line $lineno numeric field: [$vv]"
            done
            ;;
          uv_listen)
            expect_tokens=9
            [ "${#toks[@]}" -eq "$expect_tokens" ] || setup_error "raw uv_listen record line $lineno has wrong field count"
            key_is "${toks[6]}" stream || setup_error "raw uv_listen line $lineno field order: stream"
            key_is "${toks[7]}" backlog || setup_error "raw uv_listen line $lineno field order: backlog"
            key_is "${toks[8]}" ret || setup_error "raw uv_listen line $lineno field order: ret"
            for i in 7 8; do
              vv="${toks[$((i - 1))]#*=}"
              [[ "$vv" =~ ^[0-9]+$ ]] || setup_error "raw uv_listen line $lineno numeric field: [$vv]"
            done
            vv="${toks[8]#*=}"
            [[ "$vv" =~ ^-?[0-9]+$ ]] || setup_error "raw uv_listen line $lineno signed ret: [$vv]"
            ;;
          uv_accept)
            expect_tokens=8
            [ "${#toks[@]}" -eq "$expect_tokens" ] || setup_error "raw uv_accept record line $lineno has wrong field count"
            key_is "${toks[6]}" server || setup_error "raw uv_accept line $lineno field order: server"
            key_is "${toks[7]}" client || setup_error "raw uv_accept line $lineno field order: client"
            for i in 7 8; do
              vv="${toks[$((i - 1))]#*=}"
              [[ "$vv" =~ ^[0-9]+$ ]] || setup_error "raw uv_accept line $lineno numeric field: [$vv]"
            done
            ;;
          *)
            setup_error "raw record line $lineno unknown kind: $k"
            ;;
        esac
        local prev="${RAW_LAST_SEQ[$w]:-}"
        if [ -z "$prev" ]; then
          [ "$seq" -eq 1 ] || setup_error "raw window '$w' starts at seq $seq, want 1"
        else
          [ "$seq" -eq $((prev + 1)) ] || setup_error "raw window '$w' seq $seq does not follow $prev"
        fi
        RAW_LAST_SEQ["$w"]="$seq"
        if [ -n "$prev_window" ] && [ "$prev_window" != "$w" ]; then
          RAW_CLOSED["$prev_window"]=1
          prev_window="$w"
        elif [ -z "$prev_window" ]; then
          prev_window="$w"
        fi
        if [ -n "${RAW_CLOSED[$w]+x}" ]; then
          setup_error "raw window '$w' reappears after another window"
        fi
        ;;
      event=branch)
        [ "${#toks[@]}" -ge 4 ] || setup_error "malformed branch record at line $lineno"
        local bname="${toks[3]#name=}"
        [ "${toks[3]}" = "name=$bname" ] && [ -n "$bname" ] ||
          setup_error "branch record at line $lineno lacks a name field"
        local keys
        keys="$(branch_keys "$selector" "$bname")" ||
          setup_error "unknown branch record '$bname' at line $lineno"
        [ -z "${BRANCH_SEEN[$bname]+x}" ] ||
          setup_error "duplicate branch record '$bname' at line $lineno"
        BRANCH_SEEN["$bname"]=1
        local -a exp
        IFS=$' \t\n' read -r -a exp <<< "$keys"
        [ "${#toks[@]}" -eq $((4 + ${#exp[@]})) ] ||
          setup_error "branch '$bname' has wrong field count at line $lineno"
        local idx=4 key val
        for key in "${exp[@]}"; do
          tok="${toks[$idx]}"
          key_is "$tok" "$key" ||
            setup_error "branch '$bname' field $((idx - 3)) is not '$key' (missing, reordered or extra)"
          val="${tok#*=}"
          validate_branch_value "$selector" "$bname" "$key" "$val"
          idx=$((idx + 1))
        done
        ;;
      *)
        setup_error "record line $lineno has unknown event type: $evtok"
        ;;
    esac
  done <"$file"
  local expected
  case "$selector" in
    WH6) expected="wh6-full wh6-plain wh6-partial wh6-error" ;;
    WH7) expected="wh7-shape-a wh7-shape-b wh7-shape-c wh7-decision" ;;
    *) setup_error "unknown selector in strict_load: $selector" ;;
  esac
  local b
  for b in $expected; do
    [ -n "${BRANCH_SEEN[$b]+x}" ] || setup_error "missing branch record '$b'"
  done
}

# --- branch loading and field assertions ---------------------------------------------------------

load_branch() {
  local name="$1" line
  line="$(grep -F "WH|$sel|event=branch|name=$name|" "$records" || true)"
  [ -n "$line" ] || setup_error "missing branch record '$name'"
  F=()
  local -a toks
  IFS='|' read -r -a toks <<< "$line"
  local i tok k v
  for ((i = 3; i < ${#toks[@]}; i++)); do
    tok="${toks[$i]}"
    k="${tok%%=*}"
    v="${tok#*=}"
    F["$k"]="$v"
  done
  cur="$name"
}

need_field() {
  [ -n "${F[$1]+x}" ] || setup_error "$cur: missing field '$1'"
}

field_num() {
  need_field "$1"
  local v="${F[$1]}"
  case "$v" in ''|*[!0-9]*) setup_error "$cur: field '$1' is not a natural number: [$v]" ;; esac
  VAL="$v"
}

field_hex() {
  need_field "$1"
  local v="${F[$1]}"
  case "$v" in ''|*[!0-9a-f]*) setup_error "$cur: field '$1' is not lowercase hex: [$v]" ;; esac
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

eqstr() {
  need_field "$1"
  [ "${F[$1]}" = "$2" ] || then_fail "$1=${F[$1]}, want $2"
}

nonempty_hex() {
  field_hex "$1"
  [ -n "$VAL" ] || then_fail "$1 is empty"
}

hex_len_field() {
  local key="$1" want="$2"
  field_hex "$key"
  [ "${#VAL}" -eq "$want" ] || then_fail "$key hex length ${#VAL}, want $want"
}

# --- raw record query helpers ------------------------------------------------------------------

raw_select() {
  grep -F "WH|$sel|event=raw|window=$1|kind=$2|" "$records" || true
}

raw_count() {
  local c
  c="$(raw_select "$1" "$2" | wc -l)"
  printf '%s' "$((c))"
}

raw_field_n() {
  printf '%s\n' "$1" | awk -F'|' -v n="$2" '{print $n}'
}

RAWV=""
raw_unique_field() {
  local win="$1" kind="$2" pos="$3" lines count tok
  mapfile -t lines < <(raw_select "$win" "$kind")
  count=${#lines[@]}
  [ "$count" -eq 1 ] || setup_error "raw records: expected one '$kind' event in window '$win', found $count"
  tok="$(raw_field_n "${lines[0]}" "$pos")"
  RAWV="${tok#*=}"
}

raw_alloc_sizes() {
  local lines=() line t out=""
  mapfile -t lines < <(raw_select "$1" alloc)
  for line in "${lines[@]}"; do
    t="$(raw_field_n "$line" 9)"
    out+="${t#size=}"$'\n'
  done
  if [ -n "$out" ]; then printf '%s' "$out" | sort -n; fi
}

raw_alloc_ptr_size_count() {
  raw_select "$1" alloc | awk -F'|' -v p="$2" -v sz="$3" '
    BEGIN { n = 0 }
    {
      ptr = substr($8, 5) + 0;
      size = substr($9, 6) + 0;
      if (ptr == p && size == sz) n++;
    }
    END { print n + 0 }'
}

raw_memcpy_in_block_summary() {
  raw_select "$1" memcpy | awk -F'|' -v p="$2" -v n="$3" '
    BEGIN { cnt = 0; bytes = 0; no = 0; out = "" }
    {
      dst = substr($7, 5) + 0;
      len = substr($9, 5) + 0;
      if (len > 0 && dst >= p && dst + len <= p + n) {
        off = dst - p;
        if (no > 0) out = out ",";
        out = sprintf("%s%d:%d", out, off, len);
        no++; cnt++; bytes += len;
      }
    }
    END { printf "%d|%d|%s", cnt, bytes, out }'
}

raw_memcpy_overlap_count() {
  raw_select "$1" memcpy | awk -F'|' -v p="$2" -v n="$3" '
    BEGIN { c = 0 }
    {
      dst = substr($7, 5) + 0;
      src = substr($8, 5) + 0;
      len = substr($9, 5) + 0;
      if (len > 0) {
        if ((dst < p + n && dst + len > p) || (src < p + n && src + len > p)) c++;
      }
    }
    END { print c + 0 }'
}

check_multiset_extra() {
  local base_win="$1" shape_win="$2" extra="$3" label="$4"
  local base_sorted shape_sorted count rest
  base_sorted="$(raw_alloc_sizes "$base_win")"
  shape_sorted="$(raw_alloc_sizes "$shape_win")"
  count="$(printf '%s\n' "$shape_sorted" | awk -v x="$extra" 'NF && $1 == x { n++ } END { print n + 0 }')"
  if [ "$count" -lt 1 ]; then
    then_fail "$label: submission allocation sizes lack the $extra-byte copied block"
    return
  fi
  rest="$(printf '%s\n' "$shape_sorted" | awk -v x="$extra" 'BEGIN { rem = 0 } NF { if (!rem && $1 == x) { rem = 1; next } print }')"
  if [ "$rest" != "$base_sorted" ]; then
    then_fail "$label: submission allocation-size multiset is not the empty-request baseline plus one $extra entry"
  fi
}

# --- WH6 validation ----------------------------------------------------------------------------

validate_WH6() {
  local plain_alloc_size=""

  load_branch wh6-plain
  eqf submit_ret 1
  field_num apply_ret
  local plain_total
  field_num total
  plain_total="$VAL"
  eqf total 9
  field_num block_ptr
  local p_block_ptr="$VAL"
  eqf subm_match_count 1
  eqnumf subm_match_size total
  eqf pre_write_alloc_count 1
  field_num pre_write_alloc_ptr
  local p_alloc_ptr="$VAL"
  gef pre_write_alloc_size 1
  field_num pre_write_alloc_size
  plain_alloc_size="$VAL"
  eqf uv_write_count 1
  field_num uv_write_req
  [ "$VAL" = "$p_alloc_ptr" ] || then_fail "plain: uv_write_req=$VAL differs from pre_write_alloc_ptr=$p_alloc_ptr"
  eqf uv_write_req_from_heap 1
  eqnumf uv_write_stream accepted_stream
  eqnumf uv_write_base block_ptr
  eqnumf uv_write_len total
  eqf ev_count 1
  eqf ev_kind 3
  eqnumf ev_conn conn
  eqf ev_arg 0
  eqnumf ev_ticket ticket
  nonempty_hex expected_hex
  hex_len_field expected_hex $((2 * plain_total))
  eqhexf peer_hex expected_hex

  load_branch wh6-full
  eqf submit_ret 1
  eqf apply_ret 1
  local full_total
  field_num total
  full_total="$VAL"
  eqf total 12
  field_num block_ptr
  local f_block_ptr="$VAL"
  eqf subm_match_count 1
  eqnumf subm_match_size total
  eqf pre_try_alloc_count 0
  field_num pre_try_alloc_ptr
  field_num pre_try_alloc_size
  eqf try_write_count 1
  eqf try_ret_negative 0
  eqnumf try_ret_magnitude total
  eqnumf try_stream accepted_stream
  eqnumf try_base block_ptr
  eqnumf try_len total
  eqf uv_write_count 0
  eqf ev_count 1
  eqf ev_kind 3
  eqnumf ev_conn conn
  eqf ev_arg 0
  eqnumf ev_ticket ticket
  nonempty_hex expected_hex
  hex_len_field expected_hex $((2 * full_total))
  eqhexf peer_hex expected_hex
  eqf mutated 1
  # The copied block pointer named by the submission window's measured match is the one try_write saw.
  field_num try_base
  [ "$VAL" = "$f_block_ptr" ] || then_fail "full: try_base=$VAL differs from block_ptr=$f_block_ptr"
  # Raw records agree with the submission-window match and the try_write call.
  local raw_match raw_base raw_len raw_stream raw_ret
  raw_match="$(raw_alloc_ptr_size_count wh6-full-submit "$f_block_ptr" "$full_total")"
  [ "$raw_match" -eq 1 ] || then_fail "full: submission raw allocations matching ptr $f_block_ptr size $full_total: $raw_match, want 1"
  raw_unique_field wh6-full-apply try_write 8
  raw_base="$RAWV"
  raw_unique_field wh6-full-apply try_write 9
  raw_len="$RAWV"
  raw_unique_field wh6-full-apply try_write 7
  raw_stream="$RAWV"
  raw_unique_field wh6-full-apply try_write 10
  raw_ret="$RAWV"
  [ "$raw_base" = "$f_block_ptr" ] || then_fail "full: raw try_write base=$raw_base, want $f_block_ptr"
  [ "$raw_len" = "$full_total" ] || then_fail "full: raw try_write len=$raw_len, want $full_total"
  field_num accepted_stream
  [ "$raw_stream" = "$VAL" ] || then_fail "full: raw try_write stream=$raw_stream, want accepted $VAL"
  [ "$raw_ret" = "$full_total" ] || then_fail "full: raw try_write ret=$raw_ret, want $full_total"

  load_branch wh6-partial
  local ptotal ptail p_block p_try_base p_ret p_uvw_base p_uvw_len
  eqf submit1_ret 1
  field_num apply1_ret
  field_num total
  ptotal="$VAL"
  field_num tail_total
  ptail="$VAL"
  field_num block_ptr
  p_block="$VAL"
  eqf subm_match_count 1
  eqnumf subm_match_size total
  eqf pre_try_alloc_count 0
  field_num pre_try_alloc_ptr
  field_num pre_try_alloc_size
  eqf try_write_count 1
  field_num try_base
  p_try_base="$VAL"
  eqf try_ret_negative 0
  field_num try_ret_magnitude
  p_ret="$VAL"
  [ "$p_ret" -gt 0 ] || then_fail "partial: try_ret_magnitude=$p_ret, want > 0"
  [ "$p_ret" -lt "$ptotal" ] || then_fail "partial: try_ret_magnitude=$p_ret, want < total $ptotal"
  eqnumf try_stream accepted_stream
  eqnumf try_len total
  eqf uv_write_count 1
  eqf uv_write_req_from_heap 0
  eqnumf uv_write_stream accepted_stream
  field_num uv_write_base
  p_uvw_base="$VAL"
  field_num uv_write_len
  p_uvw_len="$VAL"
  [ "$p_uvw_base" -eq $((p_try_base + p_ret)) ] ||
    then_fail "partial: uv_write_base=$p_uvw_base, want try_base+try_ret=$((p_try_base + p_ret))"
  [ "$p_uvw_len" -eq $((ptotal - p_ret)) ] ||
    then_fail "partial: uv_write_len=$p_uvw_len, want total-try_ret=$((ptotal - p_ret))"
  [ "$p_block" = "$p_try_base" ] || then_fail "partial: block_ptr=$p_block differs from try_base=$p_try_base"
  eqf ev_before_tail 0
  eqf tail_submit_ret 1
  field_num tail_apply_ret
  field_num tail_total
  eqf tail_total 12
  field_num tail_block_ptr
  local p_tail_block="$VAL"
  eqf tail_subm_match_count 1
  eqnumf tail_subm_match_size tail_total
  eqf tail_pre_write_alloc_count 1
  field_num tail_pre_write_alloc_ptr
  local p_tail_ptr="$VAL"
  field_num tail_pre_write_alloc_size
  [ "$VAL" = "$plain_alloc_size" ] ||
    then_fail "partial: tail_pre_write_alloc_size=$VAL differs from plain pre_write_alloc_size=$plain_alloc_size"
  eqf tail_uv_write_count 1
  field_num tail_uv_write_req
  [ "$VAL" = "$p_tail_ptr" ] || then_fail "partial: tail_uv_write_req=$VAL differs from tail_pre_write_alloc_ptr=$p_tail_ptr"
  eqf tail_uv_write_req_from_heap 1
  eqnumf tail_uv_write_stream accepted_stream
  eqnumf tail_uv_write_base tail_block_ptr
  eqnumf tail_uv_write_len tail_total
  eqf ev_count 2
  eqf ev1_kind 3
  eqnumf ev1_conn conn
  eqf ev1_arg 0
  eqnumf ev1_ticket ticket1
  eqf ev2_kind 3
  eqnumf ev2_conn conn
  eqf ev2_arg 0
  eqnumf ev2_ticket ticket2
  neqf ticket1 ticket2
  eqf expected_len $((ptotal + ptail))
  eqnumf peer_len expected_len
  hex_len_field peer_hash 16
  eqhexf peer_hash expected_hash
  eqf peer_exact 1
  hex_len_field tail_expected_hex $((2 * ptail))
  eqhexf tail_peer_hex tail_expected_hex

  load_branch wh6-error
  local etotal emag earg
  field_num total
  etotal="$VAL"
  eqf shutdown_ev_kind 4
  eqnumf shutdown_ev_conn conn
  eqf shutdown_ev_arg 0
  eqnumf shutdown_ev_ticket ticket_shutdown
  eqf submit_ret 1
  field_num apply_ret
  eqf try_write_count 1
  eqnumf try_stream accepted_stream
  eqnumf try_len total
  eqf try_ret_negative 1
  eqf try_ret_is_eagain 0
  field_num try_ret_magnitude
  emag="$VAL"
  [ "$emag" -gt 0 ] || then_fail "error: try_ret_magnitude=$emag, want > 0"
  eqf pre_try_alloc_count 0
  field_num pre_try_alloc_ptr
  field_num pre_try_alloc_size
  eqf uv_write_count 0
  eqf ev_count 1
  eqf ev_kind 3
  eqnumf ev_conn conn
  field_num ev_arg
  earg="$VAL"
  local want_arg=$(((4294967296 - emag) % 4294967296))
  [ "$earg" = "$want_arg" ] || then_fail "error: ev_arg=$earg, want 32-bit pattern of -$emag = $want_arg"
  eqnumf ev_ticket ticket_err
  eqf peer_eof_before 1
  eqf peer_eof 1
  eqf peer_bytes 0

  if [ "$fail_count" -gt 0 ]; then return 1; fi
  return 0
}

# --- WH7 validation ----------------------------------------------------------------------------

validate_WH7() {
  local a_total b_total c_total a_block b_block c_block
  local a_block_size b_block_size c_block_size
  local a_try_base c_try_base a_acc c_acc a_try_len c_try_len a_try_ret c_try_ret
  local c_uvw_base c_uvw_len c_uvw_stream

  load_branch wh7-shape-a
  eqf submit_ret 1
  field_num apply_ret
  field_num total
  a_total="$VAL"
  eqf total 4040
  field_num block_ptr
  a_block="$VAL"
  field_num block_size
  a_block_size="$VAL"
  eqf block_size 4040
  eqf subm_match_count 1
  eqnumf subm_match_size total
  eqf subm_memcpy_count 3
  eqf subm_memcpy_bytes 4040
  eqf apply_block_memcpy_count 0
  eqf try_write_count 1
  field_num try_base
  a_try_base="$VAL"
  field_num try_len
  a_try_len="$VAL"
  eqf try_len 4040
  eqf try_ret_negative 0
  eqf try_ret_magnitude 4040
  eqnumf try_stream accepted_stream
  eqnumf try_base block_ptr
  eqf uv_write_count 0
  eqf ev_count 1
  eqf ev_kind 3
  eqnumf ev_conn conn
  eqf ev_arg 0
  eqnumf ev_ticket ticket
  nonempty_hex expected_hex
  hex_len_field expected_hex 8080
  eqhexf peer_hex expected_hex
  field_hex expected_hex
  local a_exp_hex="$VAL"
  case "$a_exp_hex" in
    *[!0]*) : ;;
    *) then_fail "shape-a: expected_hex is all zeros" ;;
  esac
  eqf peer_len 4040
  eqf expected_len 4040
  eqf mutated 1
  field_num accepted_stream
  a_acc="$VAL"

  load_branch wh7-shape-b
  eqf submit_ret 1
  field_num apply_ret
  field_num total
  b_total="$VAL"
  eqf total 0
  eqf block_ptr 0
  eqf block_size 0
  eqf subm_block_memcpy_count 0
  eqf apply_try_write_count 0
  eqf apply_uv_write_count 0
  eqf ev_count 1
  eqf ev_kind 3
  eqnumf ev_conn conn
  eqf ev_arg 0
  eqnumf ev_ticket ticket
  eqf peer_len 0
  eqf peer_empty 1

  load_branch wh7-shape-c
  eqf submit_ret 1
  field_num apply_ret
  field_num total
  c_total="$VAL"
  eqf total 1048576
  field_num block_ptr
  c_block="$VAL"
  field_num block_size
  c_block_size="$VAL"
  eqf block_size 1048576
  eqf subm_match_count 1
  eqnumf subm_match_size total
  eqf subm_memcpy_count 2
  eqf subm_memcpy_bytes 1048576
  eqf apply_block_memcpy_count 0
  eqf try_write_count 1
  field_num try_base
  c_try_base="$VAL"
  field_num try_len
  c_try_len="$VAL"
  eqf try_len 1048576
  eqf try_ret_negative 0
  field_num try_ret_magnitude
  c_try_ret="$VAL"
  [ "$c_try_ret" -gt 0 ] || then_fail "shape-c: try_ret_magnitude=$c_try_ret, want > 0"
  [ "$c_try_ret" -lt "$c_total" ] || then_fail "shape-c: try_ret_magnitude=$c_try_ret, want < total $c_total"
  eqnumf try_stream accepted_stream
  eqnumf try_base block_ptr
  eqf uv_write_count 1
  eqnumf uv_write_stream accepted_stream
  field_num uv_write_base
  c_uvw_base="$VAL"
  field_num uv_write_len
  c_uvw_len="$VAL"
  [ "$c_uvw_base" -eq $((c_try_base + c_try_ret)) ] ||
    then_fail "shape-c: uv_write_base=$c_uvw_base, want block+try_ret=$((c_try_base + c_try_ret))"
  [ "$c_uvw_len" -eq $((c_total - c_try_ret)) ] ||
    then_fail "shape-c: uv_write_len=$c_uvw_len, want total-try_ret=$((c_total - c_try_ret))"
  eqf ev_count 1
  eqf ev_kind 3
  eqnumf ev_conn conn
  eqf ev_arg 0
  eqnumf ev_ticket ticket
  eqf peer_len 1048576
  eqf expected_len 1048576
  eqnumf peer_len expected_len
  hex_len_field peer_hash 16
  eqhexf peer_hash expected_hash
  eqf peer_exact 1
  field_num accepted_stream
  c_acc="$VAL"

  load_branch wh7-decision
  eqstr decision keep-copy-reject-borrow
  eqstr no_timing_threshold 1
  field_num shape_a_total
  [ "$VAL" = "$a_total" ] || then_fail "decision: shape_a_total=$VAL differs from shape A total $a_total"
  field_num shape_b_total
  [ "$VAL" = "$b_total" ] || then_fail "decision: shape_b_total=$VAL differs from shape B total $b_total"
  field_num shape_c_total
  [ "$VAL" = "$c_total" ] || then_fail "decision: shape_c_total=$VAL differs from shape C total $c_total"
  eqf shape_a_total 4040
  eqf shape_b_total 0
  eqf shape_c_total 1048576

  # Raw submission allocation-size multisets: each non-empty shape is the empty-request baseline
  # plus exactly one copied block entry, and the matched pointer is the apply buffer base.
  check_multiset_extra wh7-shape-b-submit wh7-shape-a-submit 4040 "shape-a"
  check_multiset_extra wh7-shape-b-submit wh7-shape-c-submit 1048576 "shape-c"
  local cnt
  cnt="$(raw_alloc_ptr_size_count wh7-shape-a-submit "$a_block" 4040)"
  [ "$cnt" -eq 1 ] || then_fail "shape-a: raw submission allocations at block ptr $a_block size 4040: $cnt, want 1"
  cnt="$(raw_alloc_ptr_size_count wh7-shape-c-submit "$c_block" 1048576)"
  [ "$cnt" -eq 1 ] || then_fail "shape-c: raw submission allocations at block ptr $c_block size 1048576: $cnt, want 1"

  # Raw memcpy ranges inside each copied block and outside the apply buffer.
  local a_summary c_summary
  a_summary="$(raw_memcpy_in_block_summary wh7-shape-a-submit "$a_block" 4040)"
  [ "$a_summary" = "3|4040|0:17,17:23,40:4000" ] ||
    then_fail "shape-a: submission in-block memcpy summary=$a_summary, want 3|4040|0:17,17:23,40:4000"
  c_summary="$(raw_memcpy_in_block_summary wh7-shape-c-submit "$c_block" 1048576)"
  [ "$c_summary" = "2|1048576|0:524288,524288:524288" ] ||
    then_fail "shape-c: submission in-block memcpy summary=$c_summary, want 2|1048576|0:524288,524288:524288"
  local over
  over="$(raw_memcpy_overlap_count wh7-shape-a-apply "$a_block" 4040)"
  [ "$over" -eq 0 ] || then_fail "shape-a: apply-window block-overlapping memcpy count=$over, want 0"
  over="$(raw_memcpy_overlap_count wh7-shape-c-apply "$c_block" 1048576)"
  [ "$over" -eq 0 ] || then_fail "shape-c: apply-window block-overlapping memcpy count=$over, want 0"

  # Raw apply boundaries agree with the branch summary and the accepted stream identities.
  local rstream rbase rlen rret
  raw_unique_field wh7-shape-a-apply try_write 7
  rstream="$RAWV"
  raw_unique_field wh7-shape-a-apply try_write 8
  rbase="$RAWV"
  raw_unique_field wh7-shape-a-apply try_write 9
  rlen="$RAWV"
  raw_unique_field wh7-shape-a-apply try_write 10
  rret="$RAWV"
  [ "$rstream" = "$a_acc" ] || then_fail "shape-a: raw try_write stream=$rstream, want accepted $a_acc"
  [ "$rbase" = "$a_block" ] || then_fail "shape-a: raw try_write base=$rbase, want block $a_block"
  [ "$rlen" = "4040" ] || then_fail "shape-a: raw try_write len=$rlen, want 4040"
  [ "$rret" = "4040" ] || then_fail "shape-a: raw try_write ret=$rret, want 4040"
  [ "$(raw_count wh7-shape-a-apply uv_write)" -eq 0 ] ||
    then_fail "shape-a: raw apply uv_write count is not 0"
  [ "$(raw_count wh7-shape-b-apply try_write)" -eq 0 ] ||
    then_fail "shape-b: raw apply try_write count is not 0"
  [ "$(raw_count wh7-shape-b-apply uv_write)" -eq 0 ] ||
    then_fail "shape-b: raw apply uv_write count is not 0"

  raw_unique_field wh7-shape-c-apply try_write 7
  rstream="$RAWV"
  raw_unique_field wh7-shape-c-apply try_write 8
  rbase="$RAWV"
  raw_unique_field wh7-shape-c-apply try_write 9
  rlen="$RAWV"
  raw_unique_field wh7-shape-c-apply try_write 10
  rret="$RAWV"
  [ "$rstream" = "$c_acc" ] || then_fail "shape-c: raw try_write stream=$rstream, want accepted $c_acc"
  [ "$rbase" = "$c_block" ] || then_fail "shape-c: raw try_write base=$rbase, want block $c_block"
  [ "$rlen" = "1048576" ] || then_fail "shape-c: raw try_write len=$rlen, want 1048576"
  [ "$rret" -gt 0 ] || then_fail "shape-c: raw try_write ret=$rret, want > 0"
  [ "$rret" -lt 1048576 ] || then_fail "shape-c: raw try_write ret=$rret, want < 1048576"
  raw_unique_field wh7-shape-c-apply uv_write 7
  local rreq="$RAWV"
  raw_unique_field wh7-shape-c-apply uv_write 8
  rstream="$RAWV"
  raw_unique_field wh7-shape-c-apply uv_write 9
  rbase="$RAWV"
  raw_unique_field wh7-shape-c-apply uv_write 10
  rlen="$RAWV"
  [ "$rstream" = "$c_acc" ] || then_fail "shape-c: raw uv_write stream=$rstream, want accepted $c_acc"
  [ "$rbase" -eq $((c_block + rret)) ] ||
    then_fail "shape-c: raw uv_write base=$rbase, want block+ret=$((c_block + rret))"
  [ "$rlen" -eq $((1048576 - rret)) ] ||
    then_fail "shape-c: raw uv_write len=$rlen, want total-ret=$((1048576 - rret))"
  : "$rreq"

  if [ "$fail_count" -gt 0 ]; then return 1; fi
  return 0
}

# --- canonical records and shell relation self-controls ----------------------------------------

write_canonical_WH6() {
  local out="$1"
  cat >"$out" <<'EOF'
WH|WH6|event=raw|window=wh6-full-submit|kind=alloc|seq=1|op=malloc|ptr=1100|size=12
WH|WH6|event=raw|window=wh6-full-submit|kind=alloc|seq=2|op=malloc|ptr=1001|size=32
WH|WH6|event=raw|window=wh6-full-apply|kind=try_write|seq=1|stream=701|base=1100|len=12|ret=12
WH|WH6|event=raw|window=wh6-full-apply|kind=alloc|seq=2|op=malloc|ptr=1002|size=32
WH|WH6|event=raw|window=wh6-plain-submit|kind=alloc|seq=1|op=malloc|ptr=1000|size=9
WH|WH6|event=raw|window=wh6-plain-apply|kind=alloc|seq=1|op=malloc|ptr=2000|size=64
WH|WH6|event=raw|window=wh6-plain-apply|kind=uv_write|seq=2|req=2000|stream=700|base=1000|len=9|ret=0
WH|WH6|event=raw|window=wh6-partial-submit|kind=alloc|seq=1|op=malloc|ptr=1200|size=1048576
WH|WH6|event=raw|window=wh6-partial-apply|kind=try_write|seq=1|stream=702|base=1200|len=1048576|ret=1000
WH|WH6|event=raw|window=wh6-partial-apply|kind=uv_write|seq=2|req=1300|stream=702|base=2200|len=1047576|ret=0
WH|WH6|event=raw|window=wh6-partial-tail-submit|kind=alloc|seq=1|op=malloc|ptr=1400|size=12
WH|WH6|event=raw|window=wh6-partial-tail-apply|kind=alloc|seq=1|op=malloc|ptr=1301|size=64
WH|WH6|event=raw|window=wh6-partial-tail-apply|kind=uv_write|seq=2|req=1301|stream=702|base=1400|len=12|ret=0
WH|WH6|event=raw|window=wh6-error-submit|kind=alloc|seq=1|op=malloc|ptr=1500|size=12
WH|WH6|event=raw|window=wh6-error-apply|kind=try_write|seq=1|stream=703|base=1500|len=12|ret=-4097
WH|WH6|event=branch|name=wh6-full|conn=21|ticket=22|submit_ret=1|apply_ret=1|total=12|block_ptr=1100|subm_match_count=1|subm_match_size=12|pre_try_alloc_count=0|pre_try_alloc_ptr=0|pre_try_alloc_size=0|try_write_count=1|try_stream=701|accepted_stream=701|try_base=1100|try_len=12|try_ret_negative=0|try_ret_magnitude=12|uv_write_count=0|ev_count=1|ev_kind=3|ev_conn=21|ev_arg=0|ev_ticket=22|expected_hex=112233445566778899aabbcc|peer_hex=112233445566778899aabbcc|mutated=1
WH|WH6|event=branch|name=wh6-plain|conn=11|ticket=12|submit_ret=1|apply_ret=1|accepted_stream=700|total=9|block_ptr=1000|subm_match_count=1|subm_match_size=9|pre_write_alloc_count=1|pre_write_alloc_ptr=2000|pre_write_alloc_size=64|uv_write_count=1|uv_write_req=2000|uv_write_req_from_heap=1|uv_write_stream=700|uv_write_base=1000|uv_write_len=9|ev_count=1|ev_kind=3|ev_conn=11|ev_arg=0|ev_ticket=12|expected_hex=010203040506070809|peer_hex=010203040506070809
WH|WH6|event=branch|name=wh6-partial|conn=31|ticket1=32|ticket2=33|submit1_ret=1|apply1_ret=1|accepted_stream=702|total=1048576|block_ptr=1200|subm_match_count=1|subm_match_size=1048576|pre_try_alloc_count=0|pre_try_alloc_ptr=0|pre_try_alloc_size=0|try_write_count=1|try_stream=702|try_base=1200|try_len=1048576|try_ret_negative=0|try_ret_magnitude=1000|uv_write_count=1|uv_write_req=1300|uv_write_req_from_heap=0|uv_write_stream=702|uv_write_base=2200|uv_write_len=1047576|ev_before_tail=0|tail_submit_ret=1|tail_apply_ret=1|tail_total=12|tail_block_ptr=1400|tail_subm_match_count=1|tail_subm_match_size=12|tail_pre_write_alloc_count=1|tail_pre_write_alloc_ptr=1301|tail_pre_write_alloc_size=64|tail_uv_write_count=1|tail_uv_write_req=1301|tail_uv_write_req_from_heap=1|tail_uv_write_stream=702|tail_uv_write_base=1400|tail_uv_write_len=12|ev_count=2|ev1_kind=3|ev1_conn=31|ev1_arg=0|ev1_ticket=32|ev2_kind=3|ev2_conn=31|ev2_arg=0|ev2_ticket=33|peer_len=1048588|expected_len=1048588|peer_hash=0011223344556677|expected_hash=0011223344556677|peer_exact=1|tail_expected_hex=0102030405060708090a0b0c|tail_peer_hex=0102030405060708090a0b0c
WH|WH6|event=branch|name=wh6-error|conn=41|ticket_shutdown=42|ticket_err=43|shutdown_ev_kind=4|shutdown_ev_conn=41|shutdown_ev_arg=0|shutdown_ev_ticket=42|submit_ret=1|apply_ret=1|accepted_stream=703|total=12|try_write_count=1|try_stream=703|try_len=12|try_ret_negative=1|try_ret_is_eagain=0|try_ret_magnitude=4097|pre_try_alloc_count=0|pre_try_alloc_ptr=0|pre_try_alloc_size=0|uv_write_count=0|ev_count=1|ev_kind=3|ev_conn=41|ev_arg=4294963199|ev_ticket=43|peer_eof_before=1|peer_eof=1|peer_bytes=0
EOF
}

write_canonical_WH7() {
  local out="$1" a_hex="" i
  for ((i = 0; i < 4040; i++)); do a_hex+="ab"; done
  cat >"$out" <<EOF
WH|WH7|event=raw|window=wh7-shape-a-submit|kind=alloc|seq=1|op=malloc|ptr=1000|size=32
WH|WH7|event=raw|window=wh7-shape-a-submit|kind=alloc|seq=2|op=malloc|ptr=2000|size=4040
WH|WH7|event=raw|window=wh7-shape-a-submit|kind=memcpy|seq=3|dst=2000|src=9000|len=17
WH|WH7|event=raw|window=wh7-shape-a-submit|kind=memcpy|seq=4|dst=2017|src=9100|len=23
WH|WH7|event=raw|window=wh7-shape-a-submit|kind=memcpy|seq=5|dst=2040|src=9200|len=4000
WH|WH7|event=raw|window=wh7-shape-a-apply|kind=try_write|seq=1|stream=7000|base=2000|len=4040|ret=4040
WH|WH7|event=raw|window=wh7-shape-b-submit|kind=alloc|seq=1|op=malloc|ptr=3000|size=32
WH|WH7|event=raw|window=wh7-shape-b-apply|kind=uv_run|seq=1|loop=9001|mode=2
WH|WH7|event=raw|window=wh7-shape-c-submit|kind=alloc|seq=1|op=malloc|ptr=5000|size=1048576
WH|WH7|event=raw|window=wh7-shape-c-submit|kind=memcpy|seq=2|dst=5000|src=9300|len=524288
WH|WH7|event=raw|window=wh7-shape-c-submit|kind=memcpy|seq=3|dst=529288|src=9400|len=524288
WH|WH7|event=raw|window=wh7-shape-c-submit|kind=alloc|seq=4|op=malloc|ptr=1001|size=32
WH|WH7|event=raw|window=wh7-shape-c-apply|kind=try_write|seq=1|stream=7002|base=5000|len=1048576|ret=1000
WH|WH7|event=raw|window=wh7-shape-c-apply|kind=uv_write|seq=2|req=8888|stream=7002|base=6000|len=1047576|ret=0
WH|WH7|event=branch|name=wh7-shape-a|conn=101|ticket=201|submit_ret=1|apply_ret=1|accepted_stream=7000|total=4040|block_ptr=2000|block_size=4040|subm_match_count=1|subm_match_size=4040|subm_memcpy_count=3|subm_memcpy_bytes=4040|apply_block_memcpy_count=0|try_write_count=1|try_stream=7000|try_base=2000|try_len=4040|try_ret_negative=0|try_ret_magnitude=4040|uv_write_count=0|ev_count=1|ev_kind=3|ev_conn=101|ev_arg=0|ev_ticket=201|expected_hex=${a_hex}|peer_hex=${a_hex}|peer_len=4040|expected_len=4040|mutated=1
WH|WH7|event=branch|name=wh7-shape-b|conn=102|ticket=202|submit_ret=1|apply_ret=1|accepted_stream=7001|total=0|block_ptr=0|block_size=0|subm_block_memcpy_count=0|apply_try_write_count=0|apply_uv_write_count=0|ev_count=1|ev_kind=3|ev_conn=102|ev_arg=0|ev_ticket=202|peer_len=0|peer_empty=1
WH|WH7|event=branch|name=wh7-shape-c|conn=103|ticket=203|submit_ret=1|apply_ret=1|accepted_stream=7002|total=1048576|block_ptr=5000|block_size=1048576|subm_match_count=1|subm_match_size=1048576|subm_memcpy_count=2|subm_memcpy_bytes=1048576|apply_block_memcpy_count=0|try_write_count=1|try_stream=7002|try_base=5000|try_len=1048576|try_ret_negative=0|try_ret_magnitude=1000|uv_write_count=1|uv_write_stream=7002|uv_write_base=6000|uv_write_len=1047576|ev_count=1|ev_kind=3|ev_conn=103|ev_arg=0|ev_ticket=203|peer_len=1048576|expected_len=1048576|peer_hash=0123456789abcdef|expected_hash=0123456789abcdef|peer_exact=1
WH|WH7|event=branch|name=wh7-decision|decision=keep-copy-reject-borrow|no_timing_threshold=1|shape_a_total=4040|shape_b_total=0|shape_c_total=1048576
EOF
}

run_check() {
  local file="$1" selector="$2"
  (
    records="$file"
    sel="$selector"
    fail_count=0
    strict_load "$file" "$selector"
    "validate_$selector"
  ) >/dev/null 2>"$tmp/self.err"
}

expect_accept() {
  local file="$1" selector="$2" label="$3" status
  run_check "$file" "$selector"
  status=$?
  if [ "$status" -ne 0 ]; then
    setup_error "self-control broken: canonical $label records rejected (exit $status)" \
      "$(tail -n 6 "$tmp/self.err")"
  fi
}

expect_reject() {
  local file="$1" selector="$2" label="$3" status
  run_check "$file" "$selector"
  status=$?
  if [ "$status" -eq 0 ]; then
    setup_error "self-control broken: near-miss $label was accepted"
  fi
}

near_miss() {
  local selector="$1"
  local label="$2"
  local expr="$3"
  local canonical="$4"
  local mutated
  mutated="$tmp/self-$selector-$label.records"
  sed -e "$expr" "$canonical" >"$mutated"
  if cmp -s "$canonical" "$mutated"; then
    setup_error "self-control broken: near-miss $label did not change the canonical records"
  fi
  expect_reject "$mutated" "$selector" "$label"
}

self_control_WH6() {
  local canonical="$tmp/canonical-WH6.records"
  write_canonical_WH6 "$canonical"
  expect_accept "$canonical" WH6 canonical
  near_miss WH6 full-pre-try '/name=wh6-full/ s#pre_try_alloc_count=0#pre_try_alloc_count=1#' "$canonical"
  near_miss WH6 partial-pre-try '/name=wh6-partial/ s#pre_try_alloc_count=0#pre_try_alloc_count=1#' "$canonical"
  near_miss WH6 partial-req-attribution '/name=wh6-partial/ s#uv_write_req_from_heap=0#uv_write_req_from_heap=1#' "$canonical"
  near_miss WH6 partial-write-base '/name=wh6-partial/ s#uv_write_base=2200#uv_write_base=2201#' "$canonical"
  near_miss WH6 partial-write-len '/name=wh6-partial/ s#uv_write_len=1047576#uv_write_len=1047575#' "$canonical"
  near_miss WH6 partial-tail-alloc-size '/name=wh6-partial/ s#tail_pre_write_alloc_size=64#tail_pre_write_alloc_size=65#' "$canonical"
  near_miss WH6 partial-tail-req-heap '/name=wh6-partial/ s#tail_uv_write_req_from_heap=1#tail_uv_write_req_from_heap=0#' "$canonical"
  near_miss WH6 full-event-conn '/name=wh6-full/ s#ev_conn=21#ev_conn=22#' "$canonical"
  near_miss WH6 full-event-kind '/name=wh6-full/ s#ev_kind=3#ev_kind=4#' "$canonical"
  near_miss WH6 full-event-arg '/name=wh6-full/ s#ev_arg=0#ev_arg=1#' "$canonical"
  near_miss WH6 full-event-ticket '/name=wh6-full/ s#ev_ticket=22#ev_ticket=23#' "$canonical"
  near_miss WH6 full-peer-content '/name=wh6-full/ s#peer_hex=112233#peer_hex=002233#' "$canonical"
  near_miss WH6 full-peer-length '/name=wh6-full/ s#peer_hex=112233445566778899aabbcc#peer_hex=112233445566778899aabb#' "$canonical"
  near_miss WH6 full-buffer-pointer '/name=wh6-full/ s#block_ptr=1100#block_ptr=1199#' "$canonical"
  near_miss WH6 full-mutation-marker '/name=wh6-full/ s#mutated=1#mutated=0#' "$canonical"
  near_miss WH6 full-mutation-marker-absent '/name=wh6-full/ s#|mutated=1##' "$canonical"
  near_miss WH6 full-reordered-field '/name=wh6-full/ s#|conn=21|ticket=22|#|ticket=22|conn=21|#' "$canonical"
  local dup="$tmp/self-WH6-duplicate.records"
  cp "$canonical" "$dup"
  grep -F 'WH|WH6|event=branch|name=wh6-full|' "$canonical" >>"$dup"
  expect_reject "$dup" WH6 duplicate-branch
}

self_control_WH7() {
  local canonical="$tmp/canonical-WH7.records"
  write_canonical_WH7 "$canonical"
  expect_accept "$canonical" WH7 canonical
  near_miss WH7 multiset-size '/window=wh7-shape-a-submit/ s#size=4040#size=4041#' "$canonical"
  near_miss WH7 copy-length '/window=wh7-shape-a-submit/ s#len=4000#len=4001#' "$canonical"
  near_miss WH7 copy-offset '/window=wh7-shape-a-submit/ s#dst=2017#dst=2018#' "$canonical"
  near_miss WH7 copy-count-outside '/window=wh7-shape-a-submit/ s#dst=2040#dst=9999#' "$canonical"
  near_miss WH7 block-pointer-identity '/window=wh7-shape-a-apply/ s#base=2000#base=2001#' "$canonical"
  near_miss WH7 peer-hex '/name=wh7-shape-a/ s#peer_hex=ab#peer_hex=cd#' "$canonical"
  near_miss WH7 mutation-marker '/name=wh7-shape-a/ s#mutated=1#mutated=0#' "$canonical"
  near_miss WH7 mutation-marker-absent '/name=wh7-shape-a/ s#|mutated=1##' "$canonical"
  near_miss WH7 shape-c-remainder '/window=wh7-shape-c-apply/ s#base=6000#base=6001#' "$canonical"
  near_miss WH7 shape-c-ret '/name=wh7-shape-c/ s#try_ret_magnitude=1000#try_ret_magnitude=1048576#' "$canonical"
  near_miss WH7 shape-b-try '/name=wh7-shape-b/ s#apply_try_write_count=0#apply_try_write_count=1#' "$canonical"
  near_miss WH7 decision-value '/name=wh7-decision/ s#decision=keep-copy-reject-borrow#decision=borrow#' "$canonical"
  near_miss WH7 no-timing-flag '/name=wh7-decision/ s#no_timing_threshold=1#no_timing_threshold=0#' "$canonical"
  near_miss WH7 duplicate-key '/name=wh7-decision/ s#decision=keep-copy-reject-borrow#decision=keep-copy-reject-borrow|decision=keep-copy-reject-borrow#' "$canonical"
  local dup="$tmp/self-WH7-duplicate.records"
  cp "$canonical" "$dup"
  grep -F 'WH|WH7|event=branch|name=wh7-shape-a|' "$canonical" >>"$dup"
  expect_reject "$dup" WH7 duplicate-branch
}

# --- run -----------------------------------------------------------------------------------------

run_driver() {
  local selector="$1" out status
  out="$(timeout "$WATCHDOG" "$tmp/wake-handshake-write-driver" "$selector" 2>"$tmp/$selector.err")"
  status=$?
  printf '%s\n' "$out" >"$records"
  if [ "$status" -eq 124 ]; then
    setup_error "the driver did not finish within ${WATCHDOG}s (watchdog)" "$(tail -n 20 "$tmp/$selector.err")"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "the driver exited $status before completing its records" \
      "$(grep -F "event=setup|" "$records" | tail -n 3 || true)" "$(tail -n 20 "$tmp/$selector.err")"
  fi
}

records=""
overall_fail=0
for sel in "${selectors[@]}"; do
  records="$tmp/$sel.records"
  run_driver "$sel"
  strict_load "$records" "$sel"
  "self_control_$sel"
  fail_count=0
  "validate_$sel"
  if [ "$fail_count" -gt 0 ]; then
    printf 'wake-handshake-write %s: %d failed assertion(s)\n' "$sel" "$fail_count" >&2
    overall_fail=1
  else
    printf 'wake-handshake-write %s: ok\n' "$sel"
  fi
done
exit "$overall_fail"

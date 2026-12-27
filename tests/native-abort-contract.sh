#!/usr/bin/env bash
#
# Behaviour check for the native compiled abort source, observer and acceptance case. See
# tests/native-abort-contract.md.
#
# NA1 elaborates a temporary Lean dump module from the fixture's scratch directory and asserts the
# emitted-lowering structure: an Op read/send/sendAll transport failure invokes the state's
# __asyncAbort instead of __asyncDone.fail or a catch jump; the typed throw still jumps to catch and
# an uncaught typed throw fails through __asyncDone.fail; compiled spawn/spawnAwait call the
# generated with-abort runners with the caller's __asyncAbort; public run/spawn/spawnAwait keep their
# signatures and seed AbortDestination.unscoped.
#
# NA2 and NA3 stage a temporary Lean probe module under the fixture's scratch directory and run it
# in-process through the repository's static-archive interpreter loader idiom, once for the ready
# path and once for the parked path. The generated parent registers a Scope cleanup, catches a typed
# failure from its spawned child, and an observer records done/fail/aborted. Each scenario reads one
# nativeabort|case=NA<n>|... record line, binds each value to its named field, and rejects near misses
# through its own detector controls in the same invocation. No socket, clock, model or external
# system is reached; the watchdog bounds setup only.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not
# hold; 2 a setup error before the assertion (the library or interpreter loader did not build, the
# scratch directory could not be created, the bounded invocation did not finish, or a detector's
# controls do not hold).
#
# Usage, from the repository root:
#   nix develop -c bash tests/native-abort-contract.sh NA1
#   nix develop -c bash tests/native-abort-contract.sh NA2
#   nix develop -c bash tests/native-abort-contract.sh NA3

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

scenario="${1:-}"
case "$scenario" in
  NA1 | NA2 | NA3) ;;
  *)
    printf 'usage: %s NA1|NA2|NA3\n' "$0" >&2
    exit 2
    ;;
esac

watchdog_seconds="${NATIVEABORT_WATCHDOG:-120}"
build_watchdog_seconds="${NATIVEABORT_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/nativeabort-contract.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory\n' >&2
  exit 2
}
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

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

build_library() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build LeanIn >"$tmp/leanin-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the library build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: the LeanIn library did not build" \
      "$(tail -n 20 "$tmp/leanin-build.log")"
  fi
}

build_loader() {
  local label="$1" status=0
  local leanin_lib="$repo_root/.lake/build/lib/libleanin_LeanIn.a"
  local core_lib="$repo_root/leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export"
  local sync_lib="$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
  local file_core_lib="$repo_root/leanin-core/.lake/build/lib/libfile_core.a"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local pinned_lib="$repo_root/.lake/build/lib/libpinned_cell.a"
  local lane_common_lib="$repo_root/.lake/build/lib/liblane_handoff_common.a"
  local lane_mpsc_lib="$repo_root/.lake/build/lib/liblane_handoff_mpsc.a"
  local lane_spsc_lib="$repo_root/.lake/build/lib/liblane_handoff_spsc.a"
  local stream_job_lib="$repo_root/.lake/build/lib/libstream_job.a"
  timeout "$build_watchdog_seconds" lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc stream_job sync_core file_core @leanin-core/LeanInCore:static.export \
    >"$tmp/loader-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the loader's native dependencies did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: the loader's native dependencies did not build" \
      "$(tail -n 20 "$tmp/loader-build.log")"
  fi
  [ -f "$leanin_lib" ] ||
    setup_error "$label: missing library archive: $leanin_lib" "run: lake build LeanIn:static"
  [ -f "$core_lib" ] ||
    setup_error "$label: missing core exported archive: $core_lib" "run: lake build @leanin-core/LeanInCore:static.export"
  [ -f "$sync_lib" ] ||
    setup_error "$label: missing core sync archive: $sync_lib" "run: lake build sync_core"
  [ -f "$file_core_lib" ] ||
    setup_error "$label: missing core file archive: $file_core_lib" "run: lake build file_core"
  [ -f "$netuv_lib" ] ||
    setup_error "$label: missing socket shim archive: $netuv_lib" "run: lake build netuv"
  [ -f "$pinned_lib" ] ||
    setup_error "$label: missing pinned-cell shim archive: $pinned_lib" "run: lake build pinned_cell"
  [ -f "$stream_job_lib" ] ||
    setup_error "$label: missing stream-job shim archive: $stream_job_lib" "run: lake build stream_job"
  # The interpreter loader does not run compiled private initialize globals; Scope.new
  # mints a Task.Cancel token whose atomically counted id allocator lives in a private
  # initialize in LeanIn.Task.Basic. Run that module's runtime initializer when the
  # loader is loaded, so the public Scope API operates on its real allocator cell.
  cat >"$tmp/loader-init.c" <<'EOF'
#include <stdint.h>
typedef struct lean_object lean_object;
extern lean_object* runtime_initialize_leanin_LeanIn_Task_Basic(uint8_t builtin);
__attribute__((constructor)) static void nativeabort_loader_init(void) {
  (void)runtime_initialize_leanin_LeanIn_Task_Basic(0);
}
EOF
  loader_so="$tmp/lp-loader.so"
  status=0
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader_so" \
    -Wl,--whole-archive "$leanin_lib" "$core_lib" -Wl,--no-whole-archive "$netuv_lib" "$pinned_lib" \
    "$stream_job_lib" "$lane_common_lib" "$lane_mpsc_lib" "$lane_spsc_lib" "$sync_lib" "$file_core_lib" "$tmp/loader-init.c" -luv \
    >"$tmp/loader-cc.log" 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    setup_error "$label: the interpreter loader did not build" \
      "$(tail -n 20 "$tmp/loader-cc.log")"
  fi
  [ -f "$loader_so" ] ||
    setup_error "$label: the interpreter loader was not produced" "expected $loader_so"
}

# ============================================================================
# NA1: emitted-lowering structural detector
# ============================================================================

# na_block <header-regex> <text> — print one top-level declaration block from a '#print' dump,
# from its header line through the line before the next top-level declaration.
na_block() {
  local pat="$1" text="$2"
  printf '%s\n' "$text" | awk -v pat="$pat" '
    function is_header(l) {
      return l ~ /^(private )?(structure|inductive|def|partial def|opaque|theorem) / ||
        l ~ /^@\[[^]]*\][ ]+def /
    }
    {
      if (is_header($0)) {
        if (on) exit
        if ($0 ~ pat) { on = 1; print; next }
      }
      if (on) print
    }
  '
}

na_flat() {
  printf '%s\n' "$1" | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//'
}

na_st_block() {
  na_block "^(private )?inductive ${1}[.]St([ ]|\$)" "$2"
}

na_step_block() {
  local m="$1" dump="$2" b=""
  b="$(na_block "^partial def ${m}[.]step[.]_unsafe_rec([ ]|\$)" "$dump")"
  if [ -z "$b" ]; then
    b="$(na_block "^(private )?def ${m}[.]step([ ]|\$)" "$dump")"
  fi
  printf '%s' "$b"
}

na_decl_block() {
  na_block "$1" "$2"
}

# na_after_target <target> <flat> — print the text immediately after the first whole-token
# occurrence of <target> in <flat>.
na_after_target() {
  local target="$1" flat="$2"
  printf '%s' "$flat" | awk -v t="$target" '
    {
      s = $0; n = length(s); tl = length(t); search = 1; found = 0; pos = 0
      while (search <= n) {
        idx = index(substr(s, search), t)
        if (idx == 0) break
        cand = search + idx - 1
        before = (cand > 1) ? substr(s, cand - 1, 1) : ""
        after = substr(s, cand + tl, 1)
        if (before !~ /[A-Za-z0-9_.]/ && after !~ /[A-Za-z0-9_]/) {
          pos = cand + tl
          found = 1
          break
        }
        search = cand + tl
      }
      if (!found) exit 1
      print substr(s, pos)
    }
  '
}

# na_take_group <text> — print the leading balanced parenthesized/braced/bracketed group, trimmed;
# fails when the first non-space character is not an opening delimiter.
na_take_group() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  local first="${s:0:1}" open close depth=0 i=0 c
  case "$first" in
    "(") open="("; close=")" ;;
    "{") open="{"; close="}" ;;
    "[") open="["; close="]" ;;
    *) return 1 ;;
  esac
  local n=${#s}
  while [ "$i" -lt "$n" ]; do
    c="${s:$i:1}"
    if [ "$c" = "$open" ]; then
      depth=$((depth + 1))
    elif [ "$c" = "$close" ]; then
      depth=$((depth - 1))
      if [ "$depth" -eq 0 ]; then
        printf '%s' "${s:0:$((i + 1))}"
        return 0
      fi
    fi
    i=$((i + 1))
  done
  return 1
}

# na_arm_entry <target> <step-block> <arm-header-regex> — from the first outer match following the
# call to <target>, print the matching arm's header line, a tab, and its flattened body. The outer
# match is the one whose `match ... with` line follows the call; arms at that match's indentation
# are split, while nested arms at deeper indentation stay inside the arm body.
na_arm_entry() {
  local target="$1" block="$2" arm_re="$3"
  printf '%s\n' "$block" | awk -v target="$target" -v armre="$arm_re" '
    function indent(s) { match(s, /^ */); return RLENGTH }
    { lines[NR] = $0 }
    END {
      call = 0
      for (i = 1; i <= NR; i++) {
        if (index(lines[i], target) > 0) { call = i; break }
      }
      if (!call) exit 1
      m = 0
      for (i = call + 1; i <= NR; i++) {
        if (lines[i] ~ /^[ ]*match .* with[ ]*$/) { m = i; break }
      }
      if (!m) exit 1
      mi = indent(lines[m])
      n = 0; cur = 0
      delete start; delete stop
      for (i = m + 1; i <= NR; i++) {
        if (lines[i] ~ /^[ ]*$/) continue
        ind = indent(lines[i])
        if (ind == mi && lines[i] ~ /^[ ]*[|] /) {
          if (cur > 0) stop[cur] = i - 1
          n++; start[n] = i; cur = n
          continue
        }
        if (ind <= mi && cur > 0) {
          stop[cur] = i - 1
          cur = 0
        }
      }
      if (cur > 0) stop[cur] = NR
      for (k = 1; k <= n; k++) {
        hdr = lines[start[k]]
        if (hdr !~ armre) continue
        body = hdr
        p = index(body, "=>")
        if (p == 0) exit 1
        body = substr(body, p + 2)
        for (j = start[k] + 1; j <= stop[k]; j++) body = body " " lines[j]
        gsub(/[ \t]+/, " ", body)
        sub(/^ /, "", body)
        sub(/ $/, "", body)
        print hdr "\t" body
        exit 0
      }
      exit 1
    }
  '
}

# na_op_formals_ok <op-call-target> <step-block> <arm-shape> — bind the outer Op callback arms:
# the error arm applies the state's __asyncAbort to its own binder and neither calls
# __asyncDone.fail nor jumps to a catch/state; the success/stall arm continues through the
# generated continuation with the result value preserved and never applies __asyncAbort.
na_op_formals_ok() {
  local target="$1" step="$2" shape="$3" entry hdr body ok_entry ok_body err_entry err_hdr err_body err_var
  case "$shape" in
    send)
      ok_entry="$(na_arm_entry "$target" "$step" '^[ ]*[|] Except[.]ok PUnit[.]unit =>')" || return 1
      err_entry="$(na_arm_entry "$target" "$step" '^[ ]*[|] Except[.]error [A-Za-z_][A-Za-z0-9_]* =>')" || return 1
      err_var="$(printf '%s' "${err_entry%%$'\t'*}" | sed -E 's/.*\| Except[.]error ([A-Za-z_][A-Za-z0-9_]*) =>.*/\1/')"
      ;;
    read)
      ok_entry="$(na_arm_entry "$target" "$step" '^[ ]*[|] some [(]Except[.]ok [A-Za-z_][A-Za-z0-9_]*[)] =>')" || return 1
      err_entry="$(na_arm_entry "$target" "$step" '^[ ]*[|] some [(]Except[.]error [A-Za-z_][A-Za-z0-9_]*[)] =>')" || return 1
      err_var="$(printf '%s' "${err_entry%%$'\t'*}" | sed -E 's/.*some \(Except[.]error ([A-Za-z_][A-Za-z0-9_]*)\) =>.*/\1/')"
      ;;
    *) return 1 ;;
  esac
  ok_body="${ok_entry#*$'\t'}"
  err_body="${err_entry#*$'\t'}"
  # The error arm is exactly __asyncAbort applied to the arm's own binder, with no fail call or
  # catch/state jump.
  [ "$err_body" = "__asyncAbort $err_var" ] || return 1
  case "$err_body" in
    *__asyncDone.fail* | *.St.* | *step._unsafe_rec* | *step\ *) return 1 ;;
  esac
  case "$ok_body" in
    *__asyncAbort*) return 1 ;;
  esac
  case "$ok_body" in
    *"fun r => match r with"*) ;;
    *) return 1 ;;
  esac
  if [ "$shape" = "send" ]; then
    case "$ok_body" in
      *") (Except.ok ())") ;;
      *) return 1 ;;
    esac
  else
    case "$ok_body" in
      *") (some (Except.ok data))") ;;
      *) return 1 ;;
    esac
  fi
}

na_read_none_ok() {
  local step="$1" entry body
  entry="$(na_arm_entry LeanIn.Async.Op.read "$step" '^[ ]*[|] none =>')" || return 1
  body="${entry#*$'\t'}"
  case "$body" in *__asyncAbort*) return 1 ;; esac
  case "$body" in
    *"fun r => match r with"*") none") ;;
    *) return 1 ;;
  esac
}

na_formals_ok() {
  local flat="$1" step="$2" target="$3"
  na_op_formals_ok "$target" "$step" send
}

# na_op_call_callback <target> <step-block> — print the flattened callback argument of the Op call.
na_op_call_callback() {
  local target="$1" block="$2" flat after arg
  flat="$(na_flat "$block")"
  after="$(na_after_target "$target" "$flat")" || return 1
  # The callback is the final argument; skip the preceding balanced groups / atomic arguments.
  after="$(printf '%s' "$after" | sed 's/^[[:space:]]*//')"
  while [ -n "$after" ]; do
    case "${after:0:1}" in
      "("|"{"|"[")
        arg="$(na_take_group "$after")" || return 1
        after="${after:${#arg}}"
        after="$(printf '%s' "$after" | sed 's/^[[:space:]]*//')"
        if [ -z "$after" ]; then
          printf '%s' "$arg"
          return 0
        fi
        ;;
      *)
        arg="${after%% *}"
        after="${after:${#arg}}"
        after="$(printf '%s' "$after" | sed 's/^[[:space:]]*//')"
        if [ -z "$after" ]; then
          printf '%s' "$arg"
          return 0
        fi
        ;;
    esac
  done
  return 1
}

na_step_contains_target() {
  local target="$1" block="$2" flat
  flat="$(na_flat "$block")"
  case "$flat" in
    *"$target"*) return 0 ;;
    *) return 1 ;;
  esac
}

# na_call_args_block <target> <declaration-block> — print each top-level argument of the
# application whose line contains <target>, one per line. Continuation lines indented deeper than
# the call line belong to the application; a leading unmatched closing delimiter ends the
# argument list.
na_call_args_block() {
  local target="$1" block="$2" rest arg
  rest="$(printf '%s\n' "$block" | awk -v target="$target" '
    function indent(s) { match(s, /^ */); return RLENGTH }
    { lines[NR] = $0 }
    END {
      call = 0
      for (i = 1; i <= NR; i++) {
        if (index(lines[i], target) > 0) { call = i; break }
      }
      if (!call) exit 1
      ci = indent(lines[call])
      p = index(lines[call], target)
      out = substr(lines[call], p + length(target))
      for (i = call + 1; i <= NR; i++) {
        if (lines[i] ~ /^[ ]*$/) continue
        if (indent(lines[i]) <= ci) break
        out = out " " lines[i]
      }
      print out
    }
  ')" || return 1
  rest="$(printf '%s' "$rest" | sed 's/^[[:space:]]*//')"
  while [ -n "$rest" ]; do
    case "${rest:0:1}" in
      ")"|"}"|"]"|","|";"|"|") break ;;
      "("|"{"|"[")
        arg="$(na_take_group "$rest")" || return 1
        printf '%s\n' "$arg"
        rest="${rest:${#arg}}"
        ;;
      *)
        arg="$(printf '%s' "$rest" | sed 's/[[:space:])},;].*//')"
        [ -n "$arg" ] || return 1
        printf '%s\n' "$arg"
        rest="${rest:${#arg}}"
        ;;
    esac
    rest="$(printf '%s' "$rest" | sed 's/^[[:space:]]*//')"
  done
}

# na_arg_count_after_target <target> <flat> — the number of top-level arguments after <target>.
na_arg_count_after_target() {
  local n=0
  while IFS= read -r _; do n=$((n + 1)); done < <(na_call_args_flat "$1" "$2" 2>/dev/null || true)
  printf '%s' "$n"
}

# na_sig_parts <block> — flattened declaration block split into signature and body, printing the
# flattened signature on line 1 and body on line 2.
na_sig_body() {
  local flat
  flat="$(na_flat "$1")"
  case "$flat" in
    *" := "*) ;;
    *) return 1 ;;
  esac
  printf '%s\n%s\n' "${flat%% := *}" "${flat#* := }"
}

# na_spawn_with_abort_ok <machine> <dump> — generated spawnWithAbort takes a final AbortDestination
# parameter and starts the child through <machine>.runWithAbort with it.
na_spawn_with_abort_ok() {
  local m="$1" dump="$2" block flat args n last
  block="$(na_decl_block "^(private )?def ${m}[.]spawnWithAbort([ ]|\$)" "$dump")"
  [ -n "$block" ] || return 1
  flat="$(na_flat "$block")"
  case "$flat" in
    *"→ LeanIn.Task.Local → LeanIn.Async.AbortDestination → IO (LeanIn.Runtime.RawCell (Except IO.Error Unit))"*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"__asyncLocal __asyncAbort =>"*) ;;
    *) return 1 ;;
  esac
  mapfile -t args < <(na_call_args_block "${m}.runWithAbort" "$block") || return 1
  n="${#args[@]}"
  [ "$n" -eq 4 ] || return 1
  [ "${args[1]}" = "__asyncLocal" ] || return 1
  last="${args[$((n - 1))]}"
  [ "$last" = "__asyncAbort" ] || return 1
}

# na_spawn_await_with_abort_ok <machine> <dump> — generated spawnAwaitWithAbort takes the completion
# and a final AbortDestination parameter and starts the child through <machine>.runWithAbort with it.
na_spawn_await_with_abort_ok() {
  local m="$1" dump="$2" block flat args n last
  block="$(na_decl_block "^(private )?def ${m}[.]spawnAwaitWithAbort([ ]|\$)" "$dump")"
  [ -n "$block" ] || return 1
  flat="$(na_flat "$block")"
  case "$flat" in
    *"→ LeanIn.Task.Local → LeanIn.Async.CompletionOf IO.Error Unit → LeanIn.Async.AbortDestination → IO Unit"*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"__asyncLocal __asyncDone __asyncAbort =>"*) ;;
    *) return 1 ;;
  esac
  mapfile -t args < <(na_call_args_block "${m}.runWithAbort" "$block") || return 1
  n="${#args[@]}"
  [ "$n" -eq 4 ] || return 1
  [ "${args[1]}" = "__asyncLocal" ] && [ "${args[2]}" = "__asyncDone" ] && [ "${args[3]}" = "__asyncAbort" ] || return 1
}

na_public_spawn_ok() {
  local m="$1" dump="$2" block flat sig args n
  block="$(na_decl_block "^(private )?def ${m}[.]spawn([ ]|\$)" "$dump")"
  [ -n "$block" ] || return 1
  flat="$(na_flat "$block")"
  sig="$(printf '%s\n' "$flat" | sed 's/ := .*//')"
  case "$sig" in
    *AbortDestination*) return 1 ;;
  esac
  case "$sig" in
    *"IO (LeanIn.Runtime.RawCell (Except IO.Error Unit))"*) ;;
    *) return 1 ;;
  esac
  mapfile -t args < <(na_call_args_block "${m}.spawnWithAbort" "$block") || return 1
  n="${#args[@]}"
  [ "$n" -eq 4 ] || return 1
  [ "${args[2]}" = "{" ] || [ "${args[2]}" = "{ }" ] || return 1
  [ "${args[3]}" = "LeanIn.Async.AbortDestination.unscoped" ] || return 1
}

na_public_spawn_await_ok() {
  local m="$1" dump="$2" block flat sig args n
  block="$(na_decl_block "^(private )?def ${m}[.]spawnAwait([ ]|\$)" "$dump")"
  [ -n "$block" ] || return 1
  flat="$(na_flat "$block")"
  sig="$(printf '%s\n' "$flat" | sed 's/ := .*//')"
  case "$sig" in
    *AbortDestination*) return 1 ;;
  esac
  case "$sig" in
    *"→ LeanIn.Async.CompletionOf IO.Error Unit → IO Unit"*) ;;
    *) return 1 ;;
  esac
  mapfile -t args < <(na_call_args_block "${m}.spawnAwaitWithAbort" "$block") || return 1
  n="${#args[@]}"
  [ "$n" -eq 5 ] || return 1
  [ "${args[2]}" = "{" ] || [ "${args[2]}" = "{ }" ] || return 1
  [ "${args[3]}" = "__asyncDone" ] && [ "${args[4]}" = "LeanIn.Async.AbortDestination.unscoped" ] || return 1
}

na_run_with_abort_ok() {
  local m="$1" dump="$2" block flat sig st
  block="$(na_decl_block "^(private )?def ${m}[.]runWithAbort([ ]|\$)" "$dump")"
  [ -n "$block" ] || return 1
  flat="$(na_flat "$block")"
  sig="$(printf '%s\n' "$flat" | sed 's/ := .*//')"
  case "$sig" in
    *"→ LeanIn.Task.Local → LeanIn.Async.CompletionOf IO.Error Unit → LeanIn.Async.AbortDestination → IO Unit"*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"${m}.St.s0 __asyncDone __asyncAbort)"*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"${m}.St.s0 "*"AbortDestination.unscoped"*) return 1 ;;
  esac
}

na1_dump_ok() {
  local dump="$1" step flat block parent_flat spawn_flat args n last ok_entry ok_body catch_flat run_flat
  # Requirement 1: Op.send / Op.sendAll / Op.read transport failure routes to __asyncAbort.
  step="$(na_step_block nbOpSend "$dump")"
  [ -n "$step" ] || return 1
  flat="$(na_flat "$step")"
  case "$flat" in *LeanIn.Async.Op.send*) ;; *) return 1 ;; esac
  na_op_formals_ok LeanIn.Async.Op.send "$step" send || return 1

  step="$(na_step_block nbOpSendAll "$dump")"
  [ -n "$step" ] || return 1
  flat="$(na_flat "$step")"
  case "$flat" in *LeanIn.Async.Op.sendAll*) ;; *) return 1 ;; esac
  na_op_formals_ok LeanIn.Async.Op.sendAll "$step" send || return 1

  step="$(na_step_block nbOpRead "$dump")"
  [ -n "$step" ] || return 1
  flat="$(na_flat "$step")"
  case "$flat" in *LeanIn.Async.Op.read*) ;; *) return 1 ;; esac
  na_op_formals_ok LeanIn.Async.Op.read "$step" read || return 1
  na_read_none_ok "$step" || return 1

  # Requirement 2: typed throw jumps to the catch entry state carrying the error and does not apply
  # __asyncAbort; an uncaught typed throw state fails through __asyncDone.fail, not __asyncAbort.
  step="$(na_step_block nbTypedThrow "$dump")"
  [ -n "$step" ] || return 1
  flat="$(na_flat "$step")"
  case "$flat" in *"St.s1 (IO.userError \"typed\")"*) ;; *) return 1 ;; esac
  if printf '%s\n' "$flat" | grep -Eq '__asyncAbort[[:space:]]+[A-Za-z_(]'; then return 1; fi
  case "$flat" in *"__asyncDone.fail"*) return 1 ;; esac

  step="$(na_step_block nbChild "$dump")"
  [ -n "$step" ] || return 1
  na_op_formals_ok LeanIn.Async.Op.send "$step" send || return 1
  ok_entry="$(na_arm_entry LeanIn.Async.Op.send "$step" '^[ ]*[|] Except[.]ok PUnit[.]unit =>')" || return 1
  ok_body="${ok_entry#*$'\t'}"
  case "$ok_body" in
    *'__asyncDone.fail (IO.userError "child-raise")'*) ;;
    *) return 1 ;;
  esac
  case "$ok_body" in
    *__asyncAbort*) return 1 ;;
  esac

  # Requirement 3: compiled spawnAwait/spawn target the with-abort variants with the caller's
  # __asyncAbort as the final argument.
  step="$(na_step_block nbParent "$dump")"
  [ -n "$step" ] || return 1
  parent_flat="$(na_flat "$step")"
  if printf '%s\n' "$parent_flat" | grep -Eq 'nbChild[.]spawnAwait([^A-Za-z0-9_]|$)'; then return 1; fi
  mapfile -t args < <(na_call_args_block "nbChild.spawnAwaitWithAbort" "$step") || return 1
  n="${#args[@]}"
  [ "$n" -eq 5 ] || return 1
  [ "${args[2]}" = "__asyncLocal" ] || return 1
  last="${args[$((n - 1))]}"
  [ "$last" = "__asyncAbort" ] || return 1
  case "$parent_flat" in
    *AbortDestination.unscoped*) return 1 ;;
  esac

  # Adjacent single-use spawn+join collapses to nbChild.spawnAwaitWithAbort (four call arguments,
  # final argument the caller's __asyncAbort) with no spawnWithAbort, bare spawn or unscoped.
  step="$(na_step_block nbSpawnParent "$dump")"
  [ -n "$step" ] || return 1
  spawn_flat="$(na_flat "$step")"
  if printf '%s\n' "$spawn_flat" | grep -Eq 'nbChild[.]spawnWithAbort'; then return 1; fi
  if printf '%s\n' "$spawn_flat" | grep -Eq 'nbChild[.]spawn([^A-Za-z0-9_]|$)'; then return 1; fi
  mapfile -t args < <(na_call_args_block "nbChild.spawnAwaitWithAbort" "$step") || return 1
  n="${#args[@]}"
  [ "$n" -eq 5 ] || return 1
  [ "${args[2]}" = "__asyncLocal" ] || return 1
  last="${args[$((n - 1))]}"
  [ "$last" = "__asyncAbort" ] || return 1
  case "$spawn_flat" in
    *AbortDestination.unscoped*) return 1 ;;
  esac

  # Non-adjacent spawn+join keeps the cell path: spawnWithAbort with three arguments whose last is
  # the caller's __asyncAbort, no spawnAwaitWithAbort/bare spawn/unscoped, and a later cell await.
  step="$(na_step_block nbSpawnDelayedParent "$dump")"
  [ -n "$step" ] || return 1
  spawn_flat="$(na_flat "$step")"
  if printf '%s\n' "$spawn_flat" | grep -Eq 'nbChild[.]spawn([^A-Za-z0-9_]|$)'; then return 1; fi
  if printf '%s\n' "$spawn_flat" | grep -Eq 'nbChild[.]spawnAwaitWithAbort'; then return 1; fi
  mapfile -t args < <(na_call_args_block "nbChild.spawnWithAbort" "$step") || return 1
  n="${#args[@]}"
  [ "$n" -eq 4 ] || return 1
  [ "${args[2]}" = "__asyncLocal" ] || return 1
  last="${args[$((n - 1))]}"
  [ "$last" = "__asyncAbort" ] || return 1
  case "$spawn_flat" in
    *AbortDestination.unscoped*) return 1 ;;
  esac
  case "$spawn_flat" in
    *'cell.await'* | *'RawCell.await'*) : ;;
    *) return 1 ;;
  esac

  # Requirement 4: generated with-abort runners, their public counterparts and runWithAbort.
  block="$(na_decl_block '^structure LeanIn[.]Async[.]CompletionOf([ ]|$)' "$dump")"
  [ -n "$block" ] || block="$(na_decl_block '^def LeanIn[.]Async[.]CompletionOf([ ]|$)' "$dump")"
  [ -n "$block" ] || return 1
  flat="$(na_flat "$block")"
  case "$flat" in
    *"LeanIn.Async.CompletionOf.done : α → IO Unit"*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"LeanIn.Async.CompletionOf.fail : ε → IO Unit"*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"LeanIn.Async.CompletionOf.abort"*) return 1 ;;
  esac
  na_spawn_with_abort_ok nbChild "$dump" || return 1
  na_spawn_await_with_abort_ok nbChild "$dump" || return 1
  na_public_spawn_ok nbChild "$dump" || return 1
  na_public_spawn_await_ok nbChild "$dump" || return 1
  na_run_with_abort_ok nbChild "$dump" || return 1
  block="$(na_decl_block "^(private )?def nbChild[.]run([ ]|\$)" "$dump")"
  [ -n "$block" ] || return 1
  run_flat="$(na_flat "$block")"
  case "$run_flat" in
    *"nbChild.St.s0 __asyncDone LeanIn.Async.AbortDestination.unscoped"*) ;;
    *) return 1 ;;
  esac
  case "$run_flat" in
    *"__asyncAbort"*) return 1 ;;
  esac
}

na1_diagnose() {
  local dump="$1" flat step
  step="$(na_step_block nbOpSend "$dump")"
  flat="$(na_flat "$step")"
  if printf '%s\n' "$flat" | grep -q 'LeanIn.Async.Op.send'; then
    if na_op_formals_ok LeanIn.Async.Op.send "$step" send; then :; else
      printf '%s\n' "Op.send continuation error arm does not route transport errors to __asyncAbort while the success arm continues"
    fi
  fi
  flat="$(na_flat "$(na_step_block nbParent "$dump")")"
  if printf '%s\n' "$flat" | grep -q 'nbChild.spawnAwaitWithAbort'; then :; else
    printf '%s\n' "nbParent.step does not invoke nbChild.spawnAwaitWithAbort with the caller's __asyncAbort"
  fi
  flat="$(na_flat "$(na_step_block nbSpawnParent "$dump")")"
  if printf '%s\n' "$flat" | grep -q 'nbChild.spawnAwaitWithAbort'; then :; else
    printf '%s\n' "nbSpawnParent.step does not invoke nbChild.spawnAwaitWithAbort with the caller's __asyncAbort"
  fi
  if printf '%s\n' "$flat" | grep -Eq 'nbChild[.]spawnWithAbort'; then
    printf '%s\n' "nbSpawnParent.step still invokes nbChild.spawnWithAbort instead of the collapsed spawnAwaitWithAbort"
  fi
  flat="$(na_flat "$(na_step_block nbSpawnDelayedParent "$dump")")"
  if printf '%s\n' "$flat" | grep -q 'nbChild.spawnWithAbort'; then :; else
    printf '%s\n' "nbSpawnDelayedParent.step does not invoke nbChild.spawnWithAbort with the caller's __asyncAbort"
  fi
  if printf '%s\n' "$flat" | grep -q 'nbChild.spawnAwaitWithAbort'; then
    printf '%s\n' "nbSpawnDelayedParent.step collapsed instead of keeping the cell spawnWithAbort path"
  fi
  if [ -z "$(na_decl_block '^def nbChild[.]spawnWithAbort([ ]|$)' "$dump")" ]; then
    printf '%s\n' "generated nbChild.spawnWithAbort declaration is absent"
  fi
  if [ -z "$(na_decl_block '^def nbChild[.]spawnAwaitWithAbort([ ]|$)' "$dump")" ]; then
    printf '%s\n' "generated nbChild.spawnAwaitWithAbort declaration is absent"
  fi
}

na1_detector_controls() {
  local good near
  mutate_block() { # <header-regex> <old-line> <new-line>
    awk -v hdr="$1" -v old="$2" -v new="$3" '
      function is_header(l) {
        return l ~ /^(private )?(structure|inductive|def|partial def|opaque|theorem) / ||
          l ~ /^@\[[^]]*\][ ]+def /
      }
      {
        if (is_header($0)) {
          if ($0 ~ hdr) inblock = 1
          else if (inblock) inblock = 0
        }
        if (inblock && $0 == old) print new
        else print $0
      }
    '
  }
  good="$(cat <<'EOF'
def nbOpSend.step : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] → LeanIn.Async.Op.Interface → LeanIn.Task.Local → nbOpSend.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncLocal st =>
  match st with
  | nbOpSend.St.s0 __asyncDone __asyncAbort =>
    LeanIn.Async.Op.send c "send".toUTF8 fun r =>
      match r with
      | Except.ok PUnit.unit =>
        (fun r =>
            match r with
            | Except.ok PUnit.unit => do
              __asyncDone.done ()
              pure ()
            | Except.error e => do
              __asyncDone.fail e
              pure ())
          (Except.ok ())
      | Except.error e => __asyncAbort e
def nbOpRead.step : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] → LeanIn.Async.Op.Interface → LeanIn.Task.Local → nbOpRead.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncLocal st =>
  match st with
  | nbOpRead.St.s0 __asyncDone __asyncAbort =>
    LeanIn.Async.Op.read c 0 1 fun r =>
      match r with
      | none =>
        (fun r =>
            match r with
            | none => do
              __asyncDone.done ()
              pure ()
            | some (Except.ok a) => do
              __asyncDone.done ()
              pure ()
            | some (Except.error e) => do
              __asyncDone.fail e
              pure ())
          none
      | some (Except.ok data) =>
        (fun r =>
            match r with
            | none => do
              __asyncDone.done ()
              pure ()
            | some (Except.ok a) => do
              __asyncDone.done ()
              pure ()
            | some (Except.error e) => do
              __asyncDone.fail e
              pure ())
          (some (Except.ok data))
      | some (Except.error e) => __asyncAbort e
def nbOpSendAll.step : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] → LeanIn.Async.Op.Interface → LeanIn.Task.Local → nbOpSendAll.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncLocal st =>
  match st with
  | nbOpSendAll.St.s0 __asyncDone __asyncAbort =>
    LeanIn.Async.Op.sendAll c #["a".toUTF8] fun r =>
      match r with
      | Except.ok PUnit.unit =>
        (fun r =>
            match r with
            | Except.ok PUnit.unit => do
              __asyncDone.done ()
              pure ()
            | Except.error e => do
              __asyncDone.fail e
              pure ())
          (Except.ok ())
      | Except.error e => __asyncAbort e
partial def nbTypedThrow.step._unsafe_rec : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] → Unit → LeanIn.Task.Local → nbTypedThrow.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] u __asyncLocal st =>
  match st with
  | nbTypedThrow.St.s1 __asyncErr1 __asyncDone __asyncAbort =>
    let _observed := __asyncErr1;
    do
    __asyncDone.done ()
    pure ()
  | nbTypedThrow.St.s0 __asyncDone __asyncAbort =>
    nbTypedThrow.step._unsafe_rec u __asyncLocal (nbTypedThrow.St.s1 (IO.userError "typed") __asyncDone __asyncAbort)
def nbChild.step : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] → LeanIn.Async.Op.Interface → LeanIn.Task.Local → nbChild.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncLocal st =>
  match st with
  | nbChild.St.s0 __asyncDone __asyncAbort =>
    LeanIn.Async.Op.send c "child".toUTF8 fun r =>
      match r with
      | Except.ok PUnit.unit =>
        (fun r =>
            match r with
            | Except.ok PUnit.unit => do
              __asyncDone.fail (IO.userError "child-raise")
              pure ()
            | Except.error e => do
              __asyncDone.fail e
              pure ())
          (Except.ok ())
      | Except.error e => __asyncAbort e
partial def nbParent.step._unsafe_rec : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] → LeanIn.Async.Op.Interface → LeanIn.Task.Local → nbParent.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncLocal st =>
  match st with
  | nbParent.St.s1 __asyncErr1 push __asyncDone __asyncAbort => do
    __asyncDone.done "recovered"
    pure ()
  | nbParent.St.s0 push __asyncDone __asyncAbort =>
    nbChild.spawnAwaitWithAbort push c __asyncLocal
      {
        done := fun x => do
          __asyncDone.done "recovered"
          pure (),
        fail := fun __asyncFail1 =>
          nbParent.step._unsafe_rec c __asyncLocal (nbParent.St.s1 __asyncFail1 push __asyncDone __asyncAbort) }
      __asyncAbort
def nbSpawnParent.step : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] → LeanIn.Async.Op.Interface → LeanIn.Task.Local → nbSpawnParent.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncLocal st =>
  match st with
  | nbSpawnParent.St.s0 push __asyncDone __asyncAbort =>
    nbChild.spawnAwaitWithAbort push c __asyncLocal
      {
        done := fun __leanInAsyncInl0 =>
          (fun _r => do
              __asyncDone.done ()
              pure ())
            (Except.ok __leanInAsyncInl0),
        fail := fun __leanInAsyncInl1 =>
          (fun _r => do
              __asyncDone.done ()
              pure ())
            (Except.error __leanInAsyncInl1) }
      __asyncAbort
partial def nbSpawnDelayedParent.step._unsafe_rec : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] → LeanIn.Async.Op.Interface → LeanIn.Task.Local → nbSpawnDelayedParent.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncLocal st =>
  match st with
  | nbSpawnDelayedParent.St.s1 push __asyncDone __asyncAbort cell =>
    let _marker := 0;
    cell.await fun _r => do
      __asyncDone.done ()
      pure ()
  | nbSpawnDelayedParent.St.s0 push __asyncDone __asyncAbort => do
    let cell ← nbChild.spawnWithAbort push c __asyncLocal __asyncAbort
    nbSpawnDelayedParent.step._unsafe_rec c __asyncLocal (nbSpawnDelayedParent.St.s1 push __asyncDone __asyncAbort cell)
structure LeanIn.Async.CompletionOf (ε α : Type) : Type
number of parameters: 2
fields:
  LeanIn.Async.CompletionOf.done : α → IO Unit
  LeanIn.Async.CompletionOf.fail : ε → IO Unit
constructor:
  LeanIn.Async.CompletionOf.mk {ε α : Type} (done : α → IO Unit) (fail : ε → IO Unit) : LeanIn.Async.CompletionOf ε α
def nbChild.runWithAbort : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] →
    LeanIn.Async.Op.Interface → LeanIn.Task.Local → LeanIn.Async.CompletionOf IO.Error Unit → LeanIn.Async.AbortDestination → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncLocal __asyncDone __asyncAbort =>
  nbChild.step c __asyncLocal (nbChild.St.s0 __asyncDone __asyncAbort)
def nbChild.spawn : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] →
    (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Async.Op.Interface → IO (LeanIn.Runtime.RawCell (Except IO.Error Unit)) :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] push c =>
  nbChild.spawnWithAbort push c { } LeanIn.Async.AbortDestination.unscoped
def nbChild.spawnAwait : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] →
    (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Async.Op.Interface → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] push c __asyncDone =>
  nbChild.spawnAwaitWithAbort push c { } __asyncDone LeanIn.Async.AbortDestination.unscoped
def nbChild.spawnWithAbort : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] →
    (LeanIn.Task.Item → BaseIO Unit) →
      LeanIn.Async.Op.Interface → LeanIn.Task.Local → LeanIn.Async.AbortDestination → IO (LeanIn.Runtime.RawCell (Except IO.Error Unit)) :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] push c __asyncLocal __asyncAbort => do
  let cell ← LeanIn.Runtime.RawCell.new
  liftM
      (push
        (LeanIn.Task.Item.ofAction
          (nbChild.runWithAbort c __asyncLocal
            { done := fun v => cell.resolve (Except.ok v), fail := fun e => cell.resolve (Except.error e) }
            __asyncAbort)))
  pure cell
def nbChild.spawnAwaitWithAbort : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] →
    (LeanIn.Task.Item → BaseIO Unit) →
      LeanIn.Async.Op.Interface → LeanIn.Task.Local → LeanIn.Async.CompletionOf IO.Error Unit → LeanIn.Async.AbortDestination → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] push c __asyncLocal __asyncDone __asyncAbort =>
  liftM (push (LeanIn.Task.Item.ofAction (nbChild.runWithAbort c __asyncLocal __asyncDone __asyncAbort)))
def nbChild.run : [LeanIn.Runtime.IntoRaise IO.Error] →
  [LeanIn.Runtime.OutOfRaise IO.Error] →
    LeanIn.Async.Op.Interface → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise IO.Error] [LeanIn.Runtime.OutOfRaise IO.Error] c __asyncDone =>
  nbChild.step c { } (nbChild.St.s0 __asyncDone LeanIn.Async.AbortDestination.unscoped)
EOF
)"
  if ! na1_dump_ok "$good"; then
    setup_error "NA1: the detector rejected a well-formed generated dump" \
      "the detector's own control, not the NA1 Then"
  fi

  near="$(printf '%s\n' "$good" | sed 's/| Except\.error e => __asyncAbort e/| Except.error e => __asyncDone.fail e/')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted an Op error arm failing through __asyncDone.fail" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | sed '0,/^      | Except\.error e => __asyncAbort e$/s//      | Except.error e => __asyncAbort x/')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted an Op error arm applying __asyncAbort to a different binder" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | sed '0,/^      | Except\.error e => __asyncAbort e$/s//      | Except.error e => pure ()/')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted an Op error arm with no __asyncAbort application" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | sed '0,/^      | Except\.error e => __asyncAbort e$/s//      | Except.error e => nbOpSend.step c (nbOpSend.St.s1 e __asyncDone __asyncAbort)/')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted an Op error arm jumping instead of aborting" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^partial def nbParent[.]step[.]_unsafe_rec([ ]|$)' '    nbChild.spawnAwaitWithAbort push c __asyncLocal' '    nbChild.spawnAwait push c __asyncLocal')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted spawnAwait instead of spawnAwaitWithAbort" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^def nbSpawnParent[.]step([ ]|$)' '    nbChild.spawnAwaitWithAbort push c __asyncLocal' '    nbChild.spawnAwait push c __asyncLocal')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted adjacent spawnAwait instead of the collapsed spawnAwaitWithAbort" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^def nbSpawnParent[.]step([ ]|$)' '    nbChild.spawnAwaitWithAbort push c __asyncLocal' '    nbChild.spawnWithAbort push c __asyncLocal')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted the old adjacent nbChild.spawnWithAbort lowering" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^partial def nbParent[.]step[.]_unsafe_rec([ ]|$)' '      __asyncAbort' '')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted a spawnAwaitWithAbort call without the caller's __asyncAbort" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^def nbSpawnParent[.]step([ ]|$)' '      __asyncAbort' '')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted an adjacent spawnAwaitWithAbort call without the caller's __asyncAbort" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^partial def nbParent[.]step[.]_unsafe_rec([ ]|$)' '      __asyncAbort' '      LeanIn.Async.AbortDestination.unscoped')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted an unscoped destination instead of the state __asyncAbort" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^def nbSpawnParent[.]step([ ]|$)' '      __asyncAbort' '      LeanIn.Async.AbortDestination.unscoped')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted an adjacent unscoped destination" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^partial def nbSpawnDelayedParent[.]step[.]_unsafe_rec([ ]|$)' '    let cell ← nbChild.spawnWithAbort push c __asyncLocal __asyncAbort' '    let cell ← nbChild.spawnAwaitWithAbort push c __asyncLocal __asyncAbort')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted a non-adjacent wrong runner instead of spawnWithAbort" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^partial def nbSpawnDelayedParent[.]step[.]_unsafe_rec([ ]|$)' '    let cell ← nbChild.spawnWithAbort push c __asyncLocal __asyncAbort' '    let cell ← nbChild.spawnWithAbort push c')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted a non-adjacent spawnWithAbort call without the caller's __asyncAbort" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^partial def nbSpawnDelayedParent[.]step[.]_unsafe_rec([ ]|$)' '    let cell ← nbChild.spawnWithAbort push c __asyncLocal __asyncAbort' '    let cell ← nbChild.spawnWithAbort push c __asyncLocal LeanIn.Async.AbortDestination.unscoped')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted a non-adjacent unscoped destination" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | mutate_block '^partial def nbSpawnDelayedParent[.]step[.]_unsafe_rec([ ]|$)' '    cell.await fun _r => do' '    pure ()')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted a non-adjacent shape without a later cell await" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | sed 's/LeanIn\.Async\.Op\.Interface → IO (LeanIn\.Runtime\.RawCell/LeanIn.Async.Op.Interface → LeanIn.Async.AbortDestination → IO (LeanIn.Runtime.RawCell/')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted a public spawn signature carrying AbortDestination" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | sed -E 's/(\(LeanIn\.Task\.Item → BaseIO Unit\) → LeanIn\.Async\.Op\.Interface → LeanIn\.Async\.CompletionOf IO\.Error Unit) → IO Unit :=/\1 → LeanIn.Async.AbortDestination → IO Unit :=/')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted a public spawnAwait signature carrying AbortDestination" \
      "the detector's own control, not the NA1 Then"
  fi
  near="$(printf '%s\n' "$good" | sed '0,/^          (nbChild\.runWithAbort c __asyncLocal$/s//          (nbChild.run c __asyncLocal/')"
  if na1_dump_ok "$near"; then
    setup_error "NA1: the detector accepted a with-abort runner not starting through runWithAbort" \
      "the detector's own control, not the NA1 Then"
  fi
  printf 'NA1 control: the dump detector accepted a well-formed generated dump with adjacent spawnAwaitWithAbort and non-adjacent spawnWithAbort shapes and rejected an Op error arm calling __asyncDone.fail, applying __asyncAbort to a different binder, lacking __asyncAbort or jumping to a state, public or adjacent spawnAwait instead of spawnAwaitWithAbort, the old adjacent spawnWithAbort lowering, missing adjacent or non-adjacent caller abort arguments, unscoped destinations, a non-adjacent wrong runner or missing later cell await, a public spawn or spawnAwait signature carrying AbortDestination, and a with-abort runner not starting through runWithAbort\n'
}

write_na1_dump_module() {
  local file="$1"
  cat >"$file" <<'LEAN'
module

public meta import Lean
public import LeanIn
public import LeanIn.Async

open Lean Elab Command in
elab "#print_if_exists " id:ident : command => do
  if (← getEnv).contains id.getId then
    let stx ← `(#print $id)
    elabCommand stx

public section

async def nbOpSend (c : LeanIn.Async.Op.Interface) : Unit := do
  let r : Except IO.Error Unit := await (LeanIn.Async.Op.send c "send".toUTF8)
  match r with
  | .ok () => return ()
  | .error e => throw e

async def nbOpRead (c : LeanIn.Async.Op.Interface) : Unit := do
  let r : LeanIn.Async.Op.ReadResult := await (LeanIn.Async.Op.read c (0 : Std.Time.Millisecond.Offset) (1 : UInt64))
  match r with
  | none => return ()
  | some (.ok _) => return ()
  | some (.error e) => throw e

async def nbOpSendAll (c : LeanIn.Async.Op.Interface) : Unit := do
  let r : Except IO.Error Unit := await (LeanIn.Async.Op.sendAll c #["a".toUTF8])
  match r with
  | .ok () => return ()
  | .error e => throw e

async def nbTypedThrow (u : Unit) : Unit := do
  try
    throw (IO.userError "typed")
  catch e =>
    let _observed := e
    return ()

async def nbChild (c : LeanIn.Async.Op.Interface) : Unit := do
  let r : Except IO.Error Unit := await (LeanIn.Async.Op.send c "child".toUTF8)
  match r with
  | .ok () => throw (IO.userError "child-raise")
  | .error e => throw e

async def nbParent (c : LeanIn.Async.Op.Interface)
    (push : LeanIn.Task.Item → BaseIO Unit) : String := do
  try
    let x : Unit := await (nbChild.spawnAwait push c)
    return "recovered"
  catch _ =>
    return "recovered"

async def nbSpawnParent (c : LeanIn.Async.Op.Interface)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let cell := await (nbChild.spawn push c)
  let _r := await (LeanIn.Runtime.RawCell.await cell)
  return ()

async def nbSpawnDelayedParent (c : LeanIn.Async.Op.Interface)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let cell := await (nbChild.spawn push c)
  let _marker := 0
  let _r := await (LeanIn.Runtime.RawCell.await cell)
  return ()

end

#print_if_exists LeanIn.Async.CompletionOf
LEAN
  local m
  for m in nbOpSend nbOpRead nbOpSendAll nbTypedThrow nbChild nbParent nbSpawnParent nbSpawnDelayedParent; do
    printf '%s\n' \
      "#print_if_exists ${m}.St" \
      "#print_if_exists ${m}.step" \
      "#print_if_exists ${m}.step._unsafe_rec" \
      "#print_if_exists ${m}.run" \
      "#print_if_exists ${m}.runWithAbort" \
      "#print_if_exists ${m}.spawn" \
      "#print_if_exists ${m}.spawnAwait" >>"$file"
  done
  printf '%s\n' \
    '#print_if_exists nbChild.spawnWithAbort' \
    '#print_if_exists nbChild.spawnAwaitWithAbort' >>"$file"
}

check_na1() {
  local dump_file="$tmp/NativeAbortDump.lean" status=0 dump_out=""
  na1_detector_controls
  build_library NA1
  write_na1_dump_module "$dump_file"
  dump_out="$(timeout "$build_watchdog_seconds" lake env lean "$dump_file" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "NA1: the temporary dump module elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "NA1 Then: the temporary dump module did not elaborate against the public async def surface" \
      "$(tail -n 60 <<<"$dump_out")"
  fi
  if ! na1_dump_ok "$dump_out"; then
    local -a diag=()
    mapfile -t diag < <(na1_diagnose "$dump_out")
    if [ "${#diag[@]}" -eq 0 ]; then
      diag=("the generated declaration structure does not satisfy the NA1 relations")
    fi
    then_failed "NA1 Then: the emitted lowering does not route Op transport failures to __asyncAbort or wire inherited spawn destinations" \
      "${diag[@]}" \
      "generated declaration dump (tail):" \
      "$(tail -n 80 <<<"$dump_out")"
  fi
  printf 'NA1 ok: Op send/read/sendAll transport errors invoke __asyncAbort directly; typed throws keep the catch route and uncaught typed throws fail through __asyncDone.fail; compiled spawn/spawnAwait call the generated with-abort runners with the caller __asyncAbort; with-abort runners start through runWithAbort; public run/spawn/spawnAwait keep their signatures and seed AbortDestination.unscoped\n'
}

# ============================================================================
# NA2 / NA3: ready and parked acceptance probe
# ============================================================================

write_probe_module() {
  local file="$1"
  cat >"$file" <<'LEAN'
module

public import LeanIn
public import LeanIn.Async

namespace NativeAbortProbe

private def errorText : IO.Error → String
  | .userError msg => s!"userError:{msg}"
  | _ => "other"

private def payload : IO.Error := IO.userError "native-abort-payload"

private def payloadBytes : ByteArray := "native-abort-child".toUTF8

private structure Rec where
  handler : IO.Ref Nat
  caught : IO.Ref String
  doneCalls : IO.Ref Nat
  failCalls : IO.Ref Nat
  abortCalls : IO.Ref Nat
  outcomeTag : IO.Ref String
  outcomeValue : IO.Ref String
  cleanup : IO.Ref Nat
  settlement : IO.Ref Nat
  events : IO.Ref (List String)
  thrown : IO.Ref String

private def Rec.new : IO Rec := do
  return {
    handler := ← IO.mkRef (0 : Nat),
    caught := ← IO.mkRef "none",
    doneCalls := ← IO.mkRef (0 : Nat),
    failCalls := ← IO.mkRef (0 : Nat),
    abortCalls := ← IO.mkRef (0 : Nat),
    outcomeTag := ← IO.mkRef "none",
    outcomeValue := ← IO.mkRef "none",
    cleanup := ← IO.mkRef (0 : Nat),
    settlement := ← IO.mkRef (0 : Nat),
    events := ← IO.mkRef ([] : List String),
    thrown := ← IO.mkRef "none"
  }

private def recordCleanup (rec : Rec) : IO Unit := do
  rec.cleanup.modify (· + 1)
  rec.events.modify (· ++ ["cleanup"])

private def recordHandler (rec : Rec) (e : IO.Error) : IO Unit := do
  rec.handler.modify (· + 1)
  rec.caught.set (errorText e)

private def settle (rec : Rec) (scope : LeanIn.Runtime.Scope) (tag value : String) : IO Unit := do
  LeanIn.Runtime.Scope.exit scope
  rec.events.modify (· ++ ["settlement"])
  rec.settlement.modify (· + 1)
  match tag with
  | "done" => rec.doneCalls.modify (· + 1)
  | "failed" => rec.failCalls.modify (· + 1)
  | "aborted" => rec.abortCalls.modify (· + 1)
  | _ => pure ()
  if (← rec.outcomeTag.get) == "none" then
    rec.outcomeTag.set tag
    rec.outcomeValue.set value

private structure ParkState where
  resume : Option (Except IO.Error Unit → IO Unit) := none
  stores : Nat := 0

private structure Slot where
  state : Std.Mutex ParkState

private def Slot.new : IO Slot := do
  return { state := ← Std.Mutex.new ({} : ParkState) }

private def Slot.store (s : Slot) (resume : Except IO.Error Unit → IO Unit) : IO Unit :=
  s.state.atomically do
    let st ← get
    set { st with resume := some resume, stores := st.stores + 1 }

private def Slot.take (s : Slot) : IO (Option (Except IO.Error Unit → IO Unit)) :=
  s.state.atomically do
    let st ← get
    set { st with resume := none }
    return st.resume

private def Slot.present (s : Slot) : IO Bool :=
  s.state.atomically do
    let st ← get
    return st.resume.isSome

private def Slot.stores (s : Slot) : IO Nat :=
  s.state.atomically do
    let st ← get
    return st.stores

private inductive Script where
  | ready (result : Except IO.Error Unit)
  | parked

private def makeOps (script : Script) (slot : Slot) : LeanIn.Async.Op.Interface :=
  {
    readFn := fun _ _ _ => pure (),
    sendFn := fun _ resume =>
      match script with
      | .ready result => resume result
      | .parked => slot.store resume,
    sendAllFn := fun _ _ => pure (),
    closeFn := fun _ => pure ()
  }

async def nbChild (c : LeanIn.Async.Op.Interface) : Unit := do
  let r : Except IO.Error Unit := await (LeanIn.Async.Op.send c payloadBytes)
  match r with
  | .ok () => throw payload
  | .error e => throw e

async def nbParent (c : LeanIn.Async.Op.Interface) (scope : LeanIn.Runtime.Scope)
    (rec : Rec) (push : LeanIn.Task.Item → BaseIO Unit) : String := do
  LeanIn.Runtime.Scope.onExit scope (recordCleanup rec)
  try
    let x : Unit := await (nbChild.spawnAwait push c)
    return "recovered"
  catch e =>
    recordHandler rec e
    return "scripted-recovery"

private def runArm (arm : String) (isRaise : Bool) (parked : Bool) :
    IO (List (String × String)) := do
  let rec ← Rec.new
  let scope ← LeanIn.Runtime.Scope.new
  let items ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  let slot ← Slot.new
  let push : LeanIn.Task.Item → BaseIO Unit := fun it =>
    items.atomically do
      let xs ← get
      set (xs ++ [it])
  let script :=
    if parked then Script.parked
    else Script.ready (if isRaise then .ok () else .error payload)
  let ops := makeOps script slot
  let doneCb : String → IO Unit := fun v => settle rec scope "done" v
  let failCb : IO.Error → IO Unit := fun e => settle rec scope "failed" (errorText e)
  let abortCb : LeanIn.Async.AbortDestination := fun e => settle rec scope "aborted" (errorText e)
  let mut queuedCount := 0
  let mut slotBefore := "absent"
  let mut slotAfter := "absent"
  let mut slotStores := "0"
  let mut reads := "0"
  let mut release := "none"
  try
    nbParent.runWithAbort ops ({} : LeanIn.Task.Local) scope rec push
      ({ done := doneCb, fail := failCb } : LeanIn.Async.CompletionOf IO.Error String)
      abortCb
    let queued ← items.atomically do
      let xs ← get
      set ([] : List LeanIn.Task.Item)
      return xs
    queuedCount := queued.length
    for it in queued do
      LeanIn.Task.Item.fire it
    if parked then
      let before ← slot.present
      slotBefore := if before then "present" else "absent"
      release := "after-fire"
      if before then
        let maybe ← slot.take
        reads := "1"
        match maybe with
        | some resume =>
            resume (if isRaise then .ok () else .error payload)
        | none => pure ()
      else
        reads := "0"
      let after ← slot.present
      slotAfter := if after then "present" else "absent"
      slotStores := toString (← slot.stores)
    else
      slotBefore := if (← slot.present) then "present" else "absent"
  catch e =>
    rec.thrown.set (errorText e)
  let evs ← rec.events.get
  let eventsText := if evs.isEmpty then "none" else String.intercalate "," evs
  let common : List (String × String) := [
    (s!"{arm}-handler", toString (← rec.handler.get)),
    (s!"{arm}-outcome", ← rec.outcomeTag.get),
    (s!"{arm}-value", ← rec.outcomeValue.get),
    (s!"{arm}-caught", ← rec.caught.get),
    (s!"{arm}-done", toString (← rec.doneCalls.get)),
    (s!"{arm}-fail", toString (← rec.failCalls.get)),
    (s!"{arm}-abort", toString (← rec.abortCalls.get)),
    (s!"{arm}-cleanup", toString (← rec.cleanup.get)),
    (s!"{arm}-settlement", toString (← rec.settlement.get)),
    (s!"{arm}-events", eventsText)
  ]
  let pathFields : List (String × String) :=
    if parked then
      [ (s!"{arm}-slot-before", slotBefore),
        (s!"{arm}-slot-after", slotAfter),
        (s!"{arm}-slot-stores", slotStores),
        (s!"{arm}-reads", reads),
        (s!"{arm}-release", release) ]
    else
      [ (s!"{arm}-parked", if slotBefore == "absent" then "no" else "yes") ]
  let tail : List (String × String) := [
    (s!"{arm}-queued", toString queuedCount),
    (s!"{arm}-exception", ← rec.thrown.get)
  ]
  return common ++ pathFields ++ tail

private def runScenario (scenario : String) (parked : Bool) : IO UInt32 := do
  let raiseFields ← runArm "raise" true parked
  let abortFields ← runArm "abort" false parked
  let fields := [("case", scenario), ("path", if parked then "parked" else "ready")] ++
    raiseFields ++ abortFields ++ [("payload", errorText payload), ("ok", "yes")]
  let line := String.intercalate "|" (fields.map fun (k, v) => s!"{k}={v}")
  IO.println s!"nativeabort|{line}"
  return 0

end NativeAbortProbe

open NativeAbortProbe

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["NA2"] => runScenario "NA2" false
  | ["NA3"] => runScenario "NA3" true
  | _ =>
      IO.eprintln s!"usage: NativeAbortProbe NA2|NA3"
      return 2
LEAN
}

na2_ok() {
  local rec="$1" path r_handler r_outcome r_value r_caught r_done r_fail r_abort r_cleanup r_settle r_events r_parked r_queued r_exc
  local a_handler a_outcome a_value a_caught a_done a_fail a_abort a_cleanup a_settle a_events a_parked a_queued a_exc
  local payload ok
  record_is "$rec" path \
    raise-handler raise-outcome raise-value raise-caught raise-done raise-fail raise-abort \
    raise-cleanup raise-settlement raise-events raise-parked raise-queued raise-exception \
    abort-handler abort-outcome abort-value abort-caught abort-done abort-fail abort-abort \
    abort-cleanup abort-settlement abort-events abort-parked abort-queued abort-exception \
    payload ok || return 1
  path="$(field path "$rec")" || return 1
  r_handler="$(field raise-handler "$rec")" || return 1
  r_outcome="$(field raise-outcome "$rec")" || return 1
  r_value="$(field raise-value "$rec")" || return 1
  r_caught="$(field raise-caught "$rec")" || return 1
  r_done="$(field raise-done "$rec")" || return 1
  r_fail="$(field raise-fail "$rec")" || return 1
  r_abort="$(field raise-abort "$rec")" || return 1
  r_cleanup="$(field raise-cleanup "$rec")" || return 1
  r_settle="$(field raise-settlement "$rec")" || return 1
  r_events="$(field raise-events "$rec")" || return 1
  r_parked="$(field raise-parked "$rec")" || return 1
  r_queued="$(field raise-queued "$rec")" || return 1
  r_exc="$(field raise-exception "$rec")" || return 1
  a_handler="$(field abort-handler "$rec")" || return 1
  a_outcome="$(field abort-outcome "$rec")" || return 1
  a_value="$(field abort-value "$rec")" || return 1
  a_caught="$(field abort-caught "$rec")" || return 1
  a_done="$(field abort-done "$rec")" || return 1
  a_fail="$(field abort-fail "$rec")" || return 1
  a_abort="$(field abort-abort "$rec")" || return 1
  a_cleanup="$(field abort-cleanup "$rec")" || return 1
  a_settle="$(field abort-settlement "$rec")" || return 1
  a_events="$(field abort-events "$rec")" || return 1
  a_parked="$(field abort-parked "$rec")" || return 1
  a_queued="$(field abort-queued "$rec")" || return 1
  a_exc="$(field abort-exception "$rec")" || return 1
  payload="$(field payload "$rec")" || return 1
  ok="$(field ok "$rec")" || return 1
  [ "$path" = "ready" ] || return 1
  [ "$payload" = "userError:native-abort-payload" ] || return 1
  [ "$r_handler" = "1" ] || return 1
  [ "$r_outcome" = "done" ] || return 1
  [ "$r_value" = "scripted-recovery" ] || return 1
  [ "$r_caught" = "$payload" ] || return 1
  [ "$r_done" = "1" ] && [ "$r_fail" = "0" ] && [ "$r_abort" = "0" ] || return 1
  [ "$r_cleanup" = "1" ] && [ "$r_settle" = "1" ] || return 1
  [ "$r_events" = "cleanup,settlement" ] || return 1
  [ "$r_parked" = "no" ] && [ "$r_queued" = "1" ] && [ "$r_exc" = "none" ] || return 1
  [ "$a_handler" = "0" ] || return 1
  [ "$a_outcome" = "aborted" ] || return 1
  [ "$a_value" = "$payload" ] || return 1
  [ "$a_caught" = "none" ] || return 1
  [ "$a_done" = "0" ] && [ "$a_fail" = "0" ] && [ "$a_abort" = "1" ] || return 1
  [ "$a_cleanup" = "1" ] && [ "$a_settle" = "1" ] || return 1
  [ "$a_events" = "cleanup,settlement" ] || return 1
  [ "$a_parked" = "no" ] && [ "$a_queued" = "1" ] && [ "$a_exc" = "none" ] || return 1
  [ "$ok" = "yes" ]
}

na2_good_record() {
  printf '%s' 'path=ready|raise-handler=1|raise-outcome=done|raise-value=scripted-recovery|raise-caught=userError:native-abort-payload|raise-done=1|raise-fail=0|raise-abort=0|raise-cleanup=1|raise-settlement=1|raise-events=cleanup,settlement|raise-parked=no|raise-queued=1|raise-exception=none|abort-handler=0|abort-outcome=aborted|abort-value=userError:native-abort-payload|abort-caught=none|abort-done=0|abort-fail=0|abort-abort=1|abort-cleanup=1|abort-settlement=1|abort-events=cleanup,settlement|abort-parked=no|abort-queued=1|abort-exception=none|payload=userError:native-abort-payload|ok=yes'
}

na2_detector_controls() {
  local good near
  good="$(na2_good_record)"
  na2_ok "$good" ||
    setup_error "NA2: the detector rejected a well-formed record" \
      "the detector's own control, not the NA2 Then"
  # Affirmative control: the same accepted record carries both expected outcome tags in one run.
  [ "$(field raise-outcome "$good")" = "done" ] && [ "$(field abort-outcome "$good")" = "aborted" ] ||
    setup_error "NA2: the affirmative control did not carry both expected outcome tags" \
      "the detector's own control, not the NA2 Then"
  for near in \
    "$(printf '%s' "$good" | sed 's/^path=ready/path=parked/')" \
    "$(printf '%s' "$good" | sed 's/raise-handler=1/raise-handler=0/')" \
    "$(printf '%s' "$good" | sed 's/raise-handler=1/raise-handler=2/')" \
    "$(printf '%s' "$good" | sed 's/abort-handler=0/abort-handler=1/')" \
    "$(printf '%s' "$good" | sed 's/raise-outcome=done/raise-outcome=aborted/')" \
    "$(printf '%s' "$good" | sed 's/raise-outcome=done/raise-outcome=failed/')" \
    "$(printf '%s' "$good" | sed 's/abort-outcome=aborted/abort-outcome=done/')" \
    "$(printf '%s' "$good" | sed 's/abort-outcome=aborted/abort-outcome=failed/')" \
    "$(printf '%s' "$good" | sed 's/raise-value=scripted-recovery/raise-value=userError:native-abort-payload/')" \
    "$(printf '%s' "$good" | sed 's/abort-value=userError:native-abort-payload/abort-value=scripted-recovery/')" \
    "$(printf '%s' "$good" | sed 's/raise-caught=userError:native-abort-payload/raise-caught=userError:other/')" \
    "$(printf '%s' "$good" | sed 's/abort-caught=none/abort-caught=userError:native-abort-payload/')" \
    "$(printf '%s' "$good" | sed 's/raise-done=1/raise-done=0/')" \
    "$(printf '%s' "$good" | sed 's/raise-abort=0/raise-abort=1/')" \
    "$(printf '%s' "$good" | sed 's/abort-done=0/abort-done=1/')" \
    "$(printf '%s' "$good" | sed 's/abort-fail=0/abort-fail=1/')" \
    "$(printf '%s' "$good" | sed 's/abort-abort=1/abort-abort=0/')" \
    "$(printf '%s' "$good" | sed 's/raise-cleanup=1/raise-cleanup=0/')" \
    "$(printf '%s' "$good" | sed 's/raise-cleanup=1/raise-cleanup=2/')" \
    "$(printf '%s' "$good" | sed 's/abort-cleanup=1/abort-cleanup=0/')" \
    "$(printf '%s' "$good" | sed 's/abort-cleanup=1/abort-cleanup=2/')" \
    "$(printf '%s' "$good" | sed 's/raise-events=cleanup,settlement/raise-events=settlement,cleanup/')" \
    "$(printf '%s' "$good" | sed 's/abort-events=cleanup,settlement/abort-events=settlement,cleanup/')" \
    "$(printf '%s' "$good" | sed 's/raise-settlement=1/raise-settlement=2/')" \
    "$(printf '%s' "$good" | sed 's/raise-parked=no/raise-parked=yes/')" \
    "$(printf '%s' "$good" | sed 's/abort-parked=no/abort-parked=yes/')" \
    "$(printf '%s' "$good" | sed 's/raise-queued=1/raise-queued=0/')" \
    "$(printf '%s' "$good" | sed 's/raise-exception=none/raise-exception=userError:thrown/')" \
    "$(printf '%s' "$good" | sed 's/payload=userError:native-abort-payload/payload=userError:other/')" \
    "$(printf '%s' "$good" | sed 's/ok=yes/ok=no/')" \
    "${good%|ok=yes}" \
    "$good|extra=x" \
    "$(printf '%s' "$good" | sed 's/^path=ready|raise-handler=1/path=ready|raise-handler=1|raise-handler=1/')" \
    "$(printf '%s' "$good" | sed 's/^path=ready|raise-handler=1/raise-handler=1|path=ready/')" \
    "$(printf '%s' "$good" | sed 's/^path=ready|/path=|/')" \
    "${good/raise-caught=userError:native-abort-payload/raise-caught=userError:native-abort-payload|dup=x}"; do
    if na2_ok "$near"; then
      setup_error "NA2: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the NA2 Then"
    fi
  done
  printf 'NA2 control: the detector accepted a well-formed record carrying both expected outcome tags (done on raise and aborted on abort) and rejected a wrong path, wrong handler counts, recovery/abort reason swaps, wrong caught payload, wrong channel call counts, cleanup 0/2 or after settlement, repeated settlement, parked resume on ready, wrong queued/exception/payload/ok, missing/extra/reordered/duplicated fields and an empty value\n'
}

na3_ok() {
  local rec="$1" path r_handler r_outcome r_value r_caught r_done r_fail r_abort r_cleanup r_settle r_events
  local r_slot_before r_slot_after r_stores r_reads r_release r_queued r_exc
  local a_handler a_outcome a_value a_caught a_done a_fail a_abort a_cleanup a_settle a_events
  local a_slot_before a_slot_after a_stores a_reads a_release a_queued a_exc
  local payload ok
  record_is "$rec" path \
    raise-handler raise-outcome raise-value raise-caught raise-done raise-fail raise-abort \
    raise-cleanup raise-settlement raise-events raise-slot-before raise-slot-after \
    raise-slot-stores raise-reads raise-release raise-queued raise-exception \
    abort-handler abort-outcome abort-value abort-caught abort-done abort-fail abort-abort \
    abort-cleanup abort-settlement abort-events abort-slot-before abort-slot-after \
    abort-slot-stores abort-reads abort-release abort-queued abort-exception \
    payload ok || return 1
  path="$(field path "$rec")" || return 1
  r_handler="$(field raise-handler "$rec")" || return 1
  r_outcome="$(field raise-outcome "$rec")" || return 1
  r_value="$(field raise-value "$rec")" || return 1
  r_caught="$(field raise-caught "$rec")" || return 1
  r_done="$(field raise-done "$rec")" || return 1
  r_fail="$(field raise-fail "$rec")" || return 1
  r_abort="$(field raise-abort "$rec")" || return 1
  r_cleanup="$(field raise-cleanup "$rec")" || return 1
  r_settle="$(field raise-settlement "$rec")" || return 1
  r_events="$(field raise-events "$rec")" || return 1
  r_slot_before="$(field raise-slot-before "$rec")" || return 1
  r_slot_after="$(field raise-slot-after "$rec")" || return 1
  r_stores="$(field raise-slot-stores "$rec")" || return 1
  r_reads="$(field raise-reads "$rec")" || return 1
  r_release="$(field raise-release "$rec")" || return 1
  r_queued="$(field raise-queued "$rec")" || return 1
  r_exc="$(field raise-exception "$rec")" || return 1
  a_handler="$(field abort-handler "$rec")" || return 1
  a_outcome="$(field abort-outcome "$rec")" || return 1
  a_value="$(field abort-value "$rec")" || return 1
  a_caught="$(field abort-caught "$rec")" || return 1
  a_done="$(field abort-done "$rec")" || return 1
  a_fail="$(field abort-fail "$rec")" || return 1
  a_abort="$(field abort-abort "$rec")" || return 1
  a_cleanup="$(field abort-cleanup "$rec")" || return 1
  a_settle="$(field abort-settlement "$rec")" || return 1
  a_events="$(field abort-events "$rec")" || return 1
  a_slot_before="$(field abort-slot-before "$rec")" || return 1
  a_slot_after="$(field abort-slot-after "$rec")" || return 1
  a_stores="$(field abort-slot-stores "$rec")" || return 1
  a_reads="$(field abort-reads "$rec")" || return 1
  a_release="$(field abort-release "$rec")" || return 1
  a_queued="$(field abort-queued "$rec")" || return 1
  a_exc="$(field abort-exception "$rec")" || return 1
  payload="$(field payload "$rec")" || return 1
  ok="$(field ok "$rec")" || return 1
  [ "$path" = "parked" ] || return 1
  [ "$payload" = "userError:native-abort-payload" ] || return 1
  [ "$r_handler" = "1" ] || return 1
  [ "$r_outcome" = "done" ] || return 1
  [ "$r_value" = "scripted-recovery" ] || return 1
  [ "$r_caught" = "$payload" ] || return 1
  [ "$r_done" = "1" ] && [ "$r_fail" = "0" ] && [ "$r_abort" = "0" ] || return 1
  [ "$r_cleanup" = "1" ] && [ "$r_settle" = "1" ] || return 1
  [ "$r_events" = "cleanup,settlement" ] || return 1
  [ "$r_slot_before" = "present" ] && [ "$r_slot_after" = "absent" ] || return 1
  [ "$r_stores" = "1" ] && [ "$r_reads" = "1" ] && [ "$r_release" = "after-fire" ] || return 1
  [ "$r_queued" = "1" ] && [ "$r_exc" = "none" ] || return 1
  [ "$a_handler" = "0" ] || return 1
  [ "$a_outcome" = "aborted" ] || return 1
  [ "$a_value" = "$payload" ] || return 1
  [ "$a_caught" = "none" ] || return 1
  [ "$a_done" = "0" ] && [ "$a_fail" = "0" ] && [ "$a_abort" = "1" ] || return 1
  [ "$a_cleanup" = "1" ] && [ "$a_settle" = "1" ] || return 1
  [ "$a_events" = "cleanup,settlement" ] || return 1
  [ "$a_slot_before" = "present" ] && [ "$a_slot_after" = "absent" ] || return 1
  [ "$a_stores" = "1" ] && [ "$a_reads" = "1" ] && [ "$a_release" = "after-fire" ] || return 1
  [ "$a_queued" = "1" ] && [ "$a_exc" = "none" ] || return 1
  [ "$ok" = "yes" ]
}

na3_good_record() {
  printf '%s' 'path=parked|raise-handler=1|raise-outcome=done|raise-value=scripted-recovery|raise-caught=userError:native-abort-payload|raise-done=1|raise-fail=0|raise-abort=0|raise-cleanup=1|raise-settlement=1|raise-events=cleanup,settlement|raise-slot-before=present|raise-slot-after=absent|raise-slot-stores=1|raise-reads=1|raise-release=after-fire|raise-queued=1|raise-exception=none|abort-handler=0|abort-outcome=aborted|abort-value=userError:native-abort-payload|abort-caught=none|abort-done=0|abort-fail=0|abort-abort=1|abort-cleanup=1|abort-settlement=1|abort-events=cleanup,settlement|abort-slot-before=present|abort-slot-after=absent|abort-slot-stores=1|abort-reads=1|abort-release=after-fire|abort-queued=1|abort-exception=none|payload=userError:native-abort-payload|ok=yes'
}

na3_detector_controls() {
  local good near
  good="$(na3_good_record)"
  na3_ok "$good" ||
    setup_error "NA3: the detector rejected a well-formed record" \
      "the detector's own control, not the NA3 Then"
  [ "$(field raise-outcome "$good")" = "done" ] && [ "$(field abort-outcome "$good")" = "aborted" ] ||
    setup_error "NA3: the affirmative control did not carry both expected outcome tags" \
      "the detector's own control, not the NA3 Then"
  for near in \
    "$(printf '%s' "$good" | sed 's/^path=parked/path=ready/')" \
    "$(printf '%s' "$good" | sed 's/raise-handler=1/raise-handler=0/')" \
    "$(printf '%s' "$good" | sed 's/abort-handler=0/abort-handler=1/')" \
    "$(printf '%s' "$good" | sed 's/raise-outcome=done/raise-outcome=aborted/')" \
    "$(printf '%s' "$good" | sed 's/abort-outcome=aborted/abort-outcome=done/')" \
    "$(printf '%s' "$good" | sed 's/raise-value=scripted-recovery/raise-value=userError:native-abort-payload/')" \
    "$(printf '%s' "$good" | sed 's/abort-value=userError:native-abort-payload/abort-value=scripted-recovery/')" \
    "$(printf '%s' "$good" | sed 's/abort-caught=none/abort-caught=userError:native-abort-payload/')" \
    "$(printf '%s' "$good" | sed 's/abort-done=0/abort-done=1/')" \
    "$(printf '%s' "$good" | sed 's/abort-fail=0/abort-fail=1/')" \
    "$(printf '%s' "$good" | sed 's/raise-cleanup=1/raise-cleanup=0/')" \
    "$(printf '%s' "$good" | sed 's/abort-cleanup=1/abort-cleanup=2/')" \
    "$(printf '%s' "$good" | sed 's/raise-events=cleanup,settlement/raise-events=settlement,cleanup/')" \
    "$(printf '%s' "$good" | sed 's/abort-events=cleanup,settlement/abort-events=settlement,cleanup/')" \
    "$(printf '%s' "$good" | sed 's/raise-slot-before=present/raise-slot-before=absent/')" \
    "$(printf '%s' "$good" | sed 's/abort-slot-before=present/abort-slot-before=absent/')" \
    "$(printf '%s' "$good" | sed 's/raise-slot-after=absent/raise-slot-after=present/')" \
    "$(printf '%s' "$good" | sed 's/abort-slot-after=absent/abort-slot-after=present/')" \
    "$(printf '%s' "$good" | sed 's/raise-slot-stores=1/raise-slot-stores=0/')" \
    "$(printf '%s' "$good" | sed 's/raise-slot-stores=1/raise-slot-stores=2/')" \
    "$(printf '%s' "$good" | sed 's/abort-slot-stores=1/abort-slot-stores=2/')" \
    "$(printf '%s' "$good" | sed 's/raise-reads=1/raise-reads=0/')" \
    "$(printf '%s' "$good" | sed 's/raise-reads=1/raise-reads=2/')" \
    "$(printf '%s' "$good" | sed 's/abort-reads=1/abort-reads=2/')" \
    "$(printf '%s' "$good" | sed 's/raise-release=after-fire/raise-release=before-fire/')" \
    "$(printf '%s' "$good" | sed 's/abort-release=after-fire/abort-release=before-fire/')" \
    "$(printf '%s' "$good" | sed 's/raise-queued=1/raise-queued=0/')" \
    "$(printf '%s' "$good" | sed 's/raise-exception=none/raise-exception=userError:thrown/')" \
    "$(printf '%s' "$good" | sed 's/payload=userError:native-abort-payload/payload=userError:other/')" \
    "$(printf '%s' "$good" | sed 's/ok=yes/ok=no/')" \
    "${good%|ok=yes}" \
    "$good|extra=x" \
    "$(printf '%s' "$good" | sed 's/^path=parked|raise-handler=1/path=parked|raise-handler=1|raise-handler=1/')" \
    "$(printf '%s' "$good" | sed 's/^path=parked|raise-handler=1/raise-handler=1|path=parked/')" \
    "$(printf '%s' "$good" | sed 's/^path=parked|/path=|/')" \
    "${good/raise-caught=userError:native-abort-payload/raise-caught=userError:native-abort-payload|dup=x}"; do
    if na3_ok "$near"; then
      setup_error "NA3: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the NA3 Then"
    fi
  done
  printf 'NA3 control: the detector accepted a well-formed parked record carrying both expected outcome tags and rejected a wrong path, wrong handler counts, recovery/abort reason swaps, wrong caught payload, wrong channel call counts, cleanup 0/2 or after settlement, missing/absent-before/present-after/repeated-store/repeated-read parked slot fields, release before child fire, wrong queued/exception/payload/ok, missing/extra/reordered/duplicated fields and an empty value\n'
}

check_na2_or_na3() {
  local scenario="$1" parked="$2" probe_file="$tmp/NativeAbortProbe.lean"
  local status=0 probe_out="" record_line="" prefix record_count
  if [ "$parked" = "true" ]; then
    na3_detector_controls
  else
    na2_detector_controls
  fi
  build_library "$scenario"
  build_loader "$scenario"
  write_probe_module "$probe_file"
  status=0
  probe_out="$(timeout "$watchdog_seconds" lake env lean --load-dynlib="$loader_so" \
    --run "$probe_file" "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the probe did not finish within ${watchdog_seconds}s" \
      "the bounded invocation produced no record, so nothing is asserted"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: the probe did not complete after its elaboration succeeded (exit ${status})" "$probe_out"
  fi
  prefix="nativeabort|case=${scenario}|"
  mapfile -t records < <(grep "^${prefix}" <<<"$probe_out" || true)
  record_count="${#records[@]}"
  if [ "$record_count" -ne 1 ]; then
    then_failed "${scenario} Then: the record line is missing or repeated" \
      "expected exactly one ${prefix} record, saw ${record_count}" \
      "output: $(printf '%s' "$probe_out" | head -c 800)"
  fi
  record_line="${records[0]#$prefix}"
  if [ "$parked" = "true" ]; then
    if ! na3_ok "$record_line"; then
      then_failed "NA3 Then: the parked-path abort arm did not bypass the typed handler and reach the inherited abort destination with the original reason, or the raise/cleanup/observer relations do not hold" \
        "record: nativeabort|case=NA3|$record_line" \
        "expected abort-handler=0, abort-outcome=aborted with the shared payload, cleanup=1 before settlement, and parked slot present before release then absent after release/read once; raise arm handler=1, outcome=done/scripted-recovery, cleanup=1 before settlement"
    fi
    printf 'NA3 ok: nativeabort|case=NA3|%s — parked raise ran the typed handler once and the observer saw scripted-recovery with cleanup once before settlement; parked transport abort ran the handler zero times and the observer saw aborted with the original payload, cleanup once before settlement, parked slot stored and read once\n' "$record_line"
  else
    if ! na2_ok "$record_line"; then
      then_failed "NA2 Then: the ready-path abort arm did not bypass the typed handler and reach the inherited abort destination with the original reason, or the raise/cleanup/observer relations do not hold" \
        "record: nativeabort|case=NA2|$record_line" \
        "expected abort-handler=0, abort-outcome=aborted with the shared payload, no done/fail call, cleanup=1 before settlement; raise arm handler=1, outcome=done/scripted-recovery, cleanup=1 before settlement"
    fi
    printf 'NA2 ok: nativeabort|case=NA2|%s — ready raise ran the typed handler once and the observer saw scripted-recovery with cleanup once before settlement; ready transport abort ran the handler zero times and the observer saw aborted with the original payload, cleanup once before settlement, no parked resume\n' "$record_line"
  fi
}

case "$scenario" in
  NA1) check_na1 ;;
  NA2) check_na2_or_na3 NA2 false ;;
  NA3) check_na2_or_na3 NA3 true ;;
esac

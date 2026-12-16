#!/usr/bin/env bash
#
# Behaviour checks for computed inlining of local completion callbacks. An unexported, single-use,
# non-recursing callback inlines into its caller's machine family with no separate callback family or
# `.run` call, while exported and multi-use callbacks keep their separate families; the analysis graph and
# policy predictions are reported as deterministic `async-inlining|...` lines when
# `LeanIn.Async.reportInlining` is true; and the Process.reap-shaped two-wrapper control pairs
# byte-identically with its reference CPS body while the shared-helper control keeps its family. See
# tests/machine-inlining-contract.md.
#
# The boundary is this invocation from the repository root:
#   nix develop -c bash tests/machine-inlining-contract.sh MI1
# (MI2 and MI5 likewise). Scripted effects are purely in-process: no live clock, process, socket, network,
# model or external filesystem; scratch files live under the fixture's `mktemp` directory and are removed
# on exit. Structural probes are written into that scratch directory and elaborated with `lake env lean`.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not hold (or a
# recorded new-surface absence observation); 2 a setup error before the assertion (the library or
# executable did not build, the scratch directory could not be created, a bounded invocation did not
# finish, or a detector's own controls do not hold).

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

scenario="${1:-}"
case "$scenario" in
  MI1 | MI2 | MI3 | MI4 | MI5 | MI6) ;;
  *)
    printf 'usage: %s MI1|MI2|MI3|MI4|MI5|MI6\n' "$0" >&2
    exit 2
    ;;
esac

mi_base="facf304dd455f583f7281aa921250d06cad8df0d"
mi_captures="pubCell,slot,push,rec"
watchdog_seconds="${MIINLINING_WATCHDOG:-120}"
build_watchdog_seconds="${MIINLINING_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/miinlining-contract.XXXXXX")" || {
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

# tokens <record> — the |-separated fields of a record, one per line, newline terminated.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key
# is absent, repeated or empty.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields in
# that order, each nonempty and appearing once.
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

# --- declaration-dump helpers -----------------------------------------------

# mi_re <text> — escape dots for an awk regular expression fragment.
mi_re() {
  printf '%s' "$1" | sed 's/[.]/[.]/g'
}

# mi_block <header-regex> <text> — print one top-level declaration block from a `#print` dump, from its
# header line through the line before the next top-level declaration.
mi_block() {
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

# mi_flat <text> — collapse newlines and runs of spaces to one line with one space between tokens.
mi_flat() {
  printf '%s\n' "$1" | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//'
}

# mi_count_substr <needle> <text> — number of non-overlapping literal occurrences of needle in text.
mi_count_substr() {
  local needle="$1" text="$2" n=0
  if [ -n "$needle" ] && [ -n "$text" ]; then
    n="$(printf '%s\n' "$text" | grep -o -F -- "$needle" | wc -l | tr -d '[:space:]')" || n=0
  fi
  printf '%s' "$n"
}

# mi_decl_status <dump> <name> — the unique `mi-decl|name=<name>|status=<present|absent>` status, or fail
# when absent, repeated or malformed.
mi_decl_status() {
  local dump="$1" name="$2" line rest n=0 found="" st
  while IFS= read -r line; do
    case "$line" in
      'mi-decl|'*) rest="${line#mi-decl|}" ;;
      *) continue ;;
    esac
    st="$(field status "$rest" 2>/dev/null || true)"
    if [ "$(field name "$rest" 2>/dev/null || true)" = "$name" ]; then
      n=$((n + 1))
      found="$st"
    fi
  done <<<"$dump"
  [ "$n" -eq 1 ] || return 1
  [ -n "$found" ] || return 1
  printf '%s' "$found"
}

mi_cb_st_block() {
  local dump="$1" host="$2" cb="$3"
  mi_block "^(private )?inductive $(mi_re "$host.$cb")[.]St([ ]|\$)" "$dump" || true
}

mi_cb_step_block() {
  local dump="$1" host="$2" cb="$3"
  mi_block "^(private )?(partial def|def|opaque) $(mi_re "$host.$cb")[.]step([ ]|\$)" "$dump" || true
}

mi_cb_run_block() {
  local dump="$1" host="$2" cb="$3"
  mi_block "^(private )?def $(mi_re "$host.$cb")[.]run([ ]|\$)" "$dump" || true
}

mi_host_st_block() {
  local dump="$1" host="$2"
  mi_block "^(private )?inductive $(mi_re "$host")[.]St([ ]|\$)" "$dump" || true
}

mi_host_step_block() {
  local dump="$1" host="$2"
  mi_block "^(private )?(partial def|def|opaque) $(mi_re "$host")[.]step([ ]|\$)" "$dump" || true
}

mi_host_run_block() {
  local dump="$1" host="$2"
  mi_block "^(private )?def $(mi_re "$host")[.]run([ ]|\$)" "$dump" || true
}

# mi_state_count <dump> <host> — number of parsed state constructors in the host `St` declaration.
mi_state_count() {
  local dump="$1" host="$2" st_block n=""
  st_block="$(mi_host_st_block "$dump" "$host")"
  [ -n "$st_block" ] || return 1
  n="$(printf '%s\n' "$st_block" | grep -Eo 'St[.]s[0-9]+ :' | wc -l | tr -d '[:space:]')" || true
  case "$n" in
    '' | 0) return 1 ;;
  esac
  printf '%s' "$n"
}

mi_family_blocks_absent() {
  local dump="$1" host="$2" cb="$3"
  local st_status step_status run_status st_block step_block run_block
  st_status="$(mi_decl_status "$dump" "$host.$cb.St" || true)"
  step_status="$(mi_decl_status "$dump" "$host.$cb.step" || true)"
  run_status="$(mi_decl_status "$dump" "$host.$cb.run" || true)"
  [ "$st_status" = absent ] || return 1
  [ "$step_status" = absent ] || return 1
  [ "$run_status" = absent ] || return 1
  st_block="$(mi_cb_st_block "$dump" "$host" "$cb")"
  step_block="$(mi_cb_step_block "$dump" "$host" "$cb")"
  run_block="$(mi_cb_run_block "$dump" "$host" "$cb")"
  [ -z "$st_block" ] && [ -z "$step_block" ] && [ -z "$run_block" ]
}

mi_family_blocks_present() {
  local dump="$1" host="$2" cb="$3"
  local st_status step_status run_status st_block step_block run_block run_flat
  st_status="$(mi_decl_status "$dump" "$host.$cb.St" || true)"
  step_status="$(mi_decl_status "$dump" "$host.$cb.step" || true)"
  run_status="$(mi_decl_status "$dump" "$host.$cb.run" || true)"
  [ "$st_status" = present ] || return 1
  [ "$step_status" = present ] || return 1
  [ "$run_status" = present ] || return 1
  st_block="$(mi_cb_st_block "$dump" "$host" "$cb")"
  step_block="$(mi_cb_step_block "$dump" "$host" "$cb")"
  run_block="$(mi_cb_run_block "$dump" "$host" "$cb")"
  [ -n "$st_block" ] && [ -n "$step_block" ] && [ -n "$run_block" ] || return 1
  printf '%s\n' "$st_block" | grep -Eq 'St[.]s[0-9]+ :' || return 1
  run_flat="$(mi_flat "$run_block")"
  printf '%s' "$run_flat" | grep -Fq "$host.$cb.step" || return 1
  return 0
}

mi_host_blocks_present() {
  local dump="$1" host="$2"
  local st_block step_block run_block
  st_block="$(mi_host_st_block "$dump" "$host")"
  step_block="$(mi_host_step_block "$dump" "$host")"
  run_block="$(mi_host_run_block "$dump" "$host")"
  [ -n "$st_block" ] && [ -n "$step_block" ] && [ -n "$run_block" ] || return 1
  printf '%s\n' "$st_block" | grep -Eq 'St[.]s[0-9]+ :' || return 1
  return 0
}

# mi_inlined_effect <dump> <host> <cb> <effect> — the callback family is absent, the host family carries
# the states, and the host step block invokes the callback's effect directly with no `<host>.<cb>.run` call.
mi_inlined_effect() {
  local dump="$1" host="$2" cb="$3" effect="$4" host_step flat
  mi_host_blocks_present "$dump" "$host" || return 1
  mi_family_blocks_absent "$dump" "$host" "$cb" || return 1
  host_step="$(mi_host_step_block "$dump" "$host")"
  [ -n "$host_step" ] || return 1
  flat="$(mi_flat "$host_step")"
  if printf '%s' "$flat" | grep -Fq "$host.$cb.run"; then return 1; fi
  printf '%s' "$flat" | grep -Fq 'Task.Async.ofIO' || return 1
  printf '%s' "$flat" | grep -Fq 'awaitOp' || return 1
  printf '%s' "$flat" | grep -Fq "note \"$effect\"" || return 1
  return 0
}

# mi_kept_effect <dump> <host> <cb> <effect> <calls> — the callback family is present, the host step block
# calls `<host>.<cb>.run` exactly <calls> times without the callback effect inline, and the callback step
# block carries the effect expression.
mi_kept_effect() {
  local dump="$1" host="$2" cb="$3" effect="$4" calls="$5"
  local host_step host_flat cb_step cb_flat count
  mi_host_blocks_present "$dump" "$host" || return 1
  mi_family_blocks_present "$dump" "$host" "$cb" || return 1
  host_step="$(mi_host_step_block "$dump" "$host")"
  [ -n "$host_step" ] || return 1
  host_flat="$(mi_flat "$host_step")"
  count="$(mi_count_substr "$host.$cb.run" "$host_flat")"
  [ "$count" = "$calls" ] || return 1
  if printf '%s' "$host_flat" | grep -Fq "note \"$effect\""; then return 1; fi
  cb_step="$(mi_cb_step_block "$dump" "$host" "$cb")"
  [ -n "$cb_step" ] || return 1
  cb_flat="$(mi_flat "$cb_step")"
  printf '%s' "$cb_flat" | grep -Fq 'awaitOp' || return 1
  printf '%s' "$cb_flat" | grep -Fq "note \"$effect\"" || return 1
  return 0
}

mi_inlined_failure_detail() {
  local dump="$1" host="$2" cb="$3" host_step flat
  if [ "$(mi_decl_status "$dump" "$host.$cb.St" || true)" = present ] ||
    [ -n "$(mi_cb_st_block "$dump" "$host" "$cb")" ]; then
    printf 'callback family %s.%s.St/.step/.run is present\n' "$host" "$cb"
  fi
  host_step="$(mi_host_step_block "$dump" "$host")"
  flat="$(mi_flat "$host_step")"
  if printf '%s' "$flat" | grep -Fq "$host.$cb.run"; then
    printf 'host step calls %s.%s.run\n' "$host" "$cb"
  fi
}

# --- structural detector self-controls --------------------------------------

mi_structural_detector_controls() {
  local label="$1" template="$tmp/mi-structural.template" canonical="$tmp/mi-structural.dump"
  local near="$tmp/mi-structural-near.dump" canonical_text="" near_text=""

  cat >"$template" <<'EOF'
mi-decl|name=MiInlining.privHost.work.St|status=absent
mi-decl|name=MiInlining.privHost.work.@STEP@|status=absent
mi-decl|name=MiInlining.privHost.work.run|status=absent
private inductive MiInlining.privHost.St : Type
number of parameters: 0
constructors:
_private._stdin.0.MiInlining.privHost.St.s0 : Nat → MiInlining.privHost.St
private def MiInlining.privHost.@STEP@ : Unit → MiInlining.privHost.St → IO Unit :=
fun c st =>
  match st with
  | MiInlining.privHost.St.s0 alpha rec push __asyncDone __asyncAbort =>
    Async.Machine.awaitOp push (Task.Async.ofIO (rec.note "work-effect")) (fun _ => pure ()) fun e => __asyncDone.fail e
private def MiInlining.privHost.run : Unit → MiInlining.privHost.St → IO Unit :=
fun c alpha rec push => MiInlining.privHost.@STEP@ c (MiInlining.privHost.St.s0 alpha rec push)
mi-decl|name=MiInlining.pubHost.work.St|status=present
mi-decl|name=MiInlining.pubHost.work.@STEP@|status=present
mi-decl|name=MiInlining.pubHost.work.run|status=present
inductive MiInlining.pubHost.work.St : Type
number of parameters: 0
constructors:
MiInlining.pubHost.work.St.s0 : Nat → MiInlining.pubHost.work.St
def MiInlining.pubHost.work.@STEP@ : Unit → MiInlining.pubHost.work.St → IO Unit :=
fun c st =>
  match st with
  | MiInlining.pubHost.work.St.s0 alpha rec push __asyncDone __asyncFail __asyncAbort =>
    Async.Machine.awaitOp push (Task.Async.ofIO (rec.note "pub-effect")) (fun _r => __asyncDone alpha) fun e => __asyncFail e
def MiInlining.pubHost.work.run : Unit → IO Unit :=
fun c alpha rec push => MiInlining.pubHost.work.@STEP@ c (MiInlining.pubHost.work.St.s0 alpha rec push)
inductive MiInlining.pubHost.St : Type
number of parameters: 0
constructors:
MiInlining.pubHost.St.s0 : Nat → MiInlining.pubHost.St
def MiInlining.pubHost.@STEP@ : Unit → MiInlining.pubHost.St → IO Unit :=
fun c st =>
  match st with
  | MiInlining.pubHost.St.s0 alpha rec push __asyncDone __asyncAbort =>
    MiInlining.pubHost.work.run c alpha rec push (fun v => pure ()) (fun e => __asyncDone.fail e) __asyncAbort
def MiInlining.pubHost.run : Unit → IO Unit :=
fun c alpha rec push => MiInlining.pubHost.@STEP@ c (MiInlining.pubHost.St.s0 alpha rec push)
mi-decl|name=MiInlining.twoUseHost.work.St|status=present
mi-decl|name=MiInlining.twoUseHost.work.@STEP@|status=present
mi-decl|name=MiInlining.twoUseHost.work.run|status=present
inductive MiInlining.twoUseHost.work.St : Type
number of parameters: 0
constructors:
MiInlining.twoUseHost.work.St.s0 : Nat → MiInlining.twoUseHost.work.St
def MiInlining.twoUseHost.work.@STEP@ : Unit → MiInlining.twoUseHost.work.St → IO Unit :=
fun c st =>
  match st with
  | MiInlining.twoUseHost.work.St.s0 alpha rec push __asyncDone __asyncFail __asyncAbort =>
    Async.Machine.awaitOp push (Task.Async.ofIO (rec.note "two-effect")) (fun _r => __asyncDone alpha) fun e => __asyncFail e
def MiInlining.twoUseHost.work.run : Unit → IO Unit :=
fun c alpha rec push => MiInlining.twoUseHost.work.@STEP@ c (MiInlining.twoUseHost.work.St.s0 alpha rec push)
inductive MiInlining.twoUseHost.St : Type
number of parameters: 0
constructors:
MiInlining.twoUseHost.St.s0 : Nat → MiInlining.twoUseHost.St
def MiInlining.twoUseHost.@STEP@ : Unit → MiInlining.twoUseHost.St → IO Unit :=
fun c st =>
  match st with
  | MiInlining.twoUseHost.St.s0 alpha rec push __asyncDone __asyncAbort =>
    if (alpha == 0) = true then
      MiInlining.twoUseHost.work.run c alpha rec push (fun a => pure ()) (fun e => __asyncDone.fail e) __asyncAbort
    else
      MiInlining.twoUseHost.work.run c alpha rec push (fun b => pure ()) (fun e => __asyncDone.fail e) __asyncAbort
def MiInlining.twoUseHost.run : Unit → IO Unit :=
fun c alpha rec push => MiInlining.twoUseHost.@STEP@ c (MiInlining.twoUseHost.St.s0 alpha rec push)
mi-decl|name=MiInliningPair.twoWrapperProbe.reapA.St|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapA.@STEP@|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapA.run|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapB.St|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapB.@STEP@|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapB.run|status=absent
private inductive MiInliningPair.twoWrapperProbe.St : Type
number of parameters: 0
constructors:
_private._stdin.0.MiInliningPair.twoWrapperProbe.St.s0 : Nat → MiInliningPair.twoWrapperProbe.St
private def MiInliningPair.twoWrapperProbe.@STEP@ : Unit → MiInliningPair.twoWrapperProbe.St → IO Unit :=
fun c st =>
  match st with
  | MiInliningPair.twoWrapperProbe.St.s0 alpha rec push __asyncDone __asyncAbort =>
    if (alpha == 0) = true then
      Async.Machine.awaitOp push (Task.Async.ofIO (rec.note "reap-a-effect")) (fun _ => pure ()) fun e => __asyncDone.fail e
    else
      Async.Machine.awaitOp push (Task.Async.ofIO (rec.note "reap-b-effect")) (fun _ => pure ()) fun e => __asyncDone.fail e
private def MiInliningPair.twoWrapperProbe.run : Unit → IO Unit :=
fun c alpha rec push => MiInliningPair.twoWrapperProbe.@STEP@ c (MiInliningPair.twoWrapperProbe.St.s0 alpha rec push)
mi-decl|name=MiInliningPair.sharedHelperProbe.reap.St|status=present
mi-decl|name=MiInliningPair.sharedHelperProbe.reap.@STEP@|status=present
mi-decl|name=MiInliningPair.sharedHelperProbe.reap.run|status=present
private inductive MiInliningPair.sharedHelperProbe.reap.St : Type
number of parameters: 0
constructors:
_private._stdin.0.MiInliningPair.sharedHelperProbe.reap.St.s0 : Nat → MiInliningPair.sharedHelperProbe.reap.St
private def MiInliningPair.sharedHelperProbe.reap.@STEP@ : Unit → MiInliningPair.sharedHelperProbe.reap.St → IO Unit :=
fun c st =>
  match st with
  | MiInliningPair.sharedHelperProbe.reap.St.s0 alpha rec push __asyncDone __asyncFail __asyncAbort =>
    Async.Machine.awaitOp push (Task.Async.ofIO (rec.note "shared-reap-effect")) (fun _r => __asyncDone alpha) fun e => __asyncFail e
private def MiInliningPair.sharedHelperProbe.reap.run : Unit → IO Unit :=
fun c alpha rec push => MiInliningPair.sharedHelperProbe.reap.@STEP@ c (MiInliningPair.sharedHelperProbe.reap.St.s0 alpha rec push)
private inductive MiInliningPair.sharedHelperProbe.St : Type
number of parameters: 0
constructors:
_private._stdin.0.MiInliningPair.sharedHelperProbe.St.s0 : Nat → MiInliningPair.sharedHelperProbe.St
private def MiInliningPair.sharedHelperProbe.@STEP@ : Unit → MiInliningPair.sharedHelperProbe.St → IO Unit :=
fun c st =>
  match st with
  | MiInliningPair.sharedHelperProbe.St.s0 alpha rec push __asyncDone __asyncAbort =>
    if (alpha == 0) = true then
      MiInliningPair.sharedHelperProbe.reap.run c alpha rec push (fun a => pure ()) (fun e => __asyncDone.fail e) __asyncAbort
    else
      MiInliningPair.sharedHelperProbe.reap.run c alpha rec push (fun b => pure ()) (fun e => __asyncDone.fail e) __asyncAbort
private def MiInliningPair.sharedHelperProbe.run : Unit → IO Unit :=
fun c alpha rec push => MiInliningPair.sharedHelperProbe.@STEP@ c (MiInliningPair.sharedHelperProbe.St.s0 alpha rec push)
EOF
  sed 's/@STEP@/step/g' "$template" >"$canonical"
  canonical_text="$(cat "$canonical")"

  mi_host_blocks_present "$canonical_text" MiInlining.privHost ||
    setup_error "$label: the host-block detector rejected a well-formed dump" \
      "the detector's own control, not the $label Then"
  mi_inlined_effect "$canonical_text" MiInlining.privHost work work-effect ||
    setup_error "$label: the inlined detector rejected a well-formed dump" \
      "the detector's own control, not the $label Then"
  mi_kept_effect "$canonical_text" MiInlining.pubHost work pub-effect 1 ||
    setup_error "$label: the kept detector rejected a well-formed single-use dump" \
      "the detector's own control, not the $label Then"
  mi_kept_effect "$canonical_text" MiInlining.twoUseHost work two-effect 2 ||
    setup_error "$label: the kept detector rejected a well-formed two-use dump" \
      "the detector's own control, not the $label Then"
  mi_inlined_effect "$canonical_text" MiInliningPair.twoWrapperProbe reapA reap-a-effect ||
    setup_error "$label: the inlined detector rejected a well-formed two-wrapper dump" \
      "the detector's own control, not the $label Then"
  mi_inlined_effect "$canonical_text" MiInliningPair.twoWrapperProbe reapB reap-b-effect ||
    setup_error "$label: the inlined detector rejected a well-formed two-wrapper dump" \
      "the detector's own control, not the $label Then"
  mi_kept_effect "$canonical_text" MiInliningPair.sharedHelperProbe reap shared-reap-effect 2 ||
    setup_error "$label: the kept detector rejected a well-formed shared-helper dump" \
      "the detector's own control, not the $label Then"

  if mi_family_blocks_absent "$canonical_text" MiInlining.pubHost work; then
    setup_error "$label: the absence detector accepted a present callback family as absent" \
      "the detector's own control, not the $label Then"
  fi
  awk '/work-effect/ { print; print "    MiInlining.privHost.work.run c alpha rec push __asyncDone __asyncDone.fail __asyncAbort"; next } { print }' \
    "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi_inlined_effect "$near_text" MiInlining.privHost work work-effect; then
    setup_error "$label: the inlined detector accepted a host step carrying a callback .run call" \
      "the detector's own control, not the $label Then"
  fi
  sed 's/note "work-effect"/note "wrong-effect"/' "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi_inlined_effect "$near_text" MiInlining.privHost work work-effect; then
    setup_error "$label: the inlined detector accepted a wrong effect string" \
      "the detector's own control, not the $label Then"
  fi
  sed '/MiInlining.pubHost.work.run c alpha rec push/d' "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi_kept_effect "$near_text" MiInlining.pubHost work pub-effect 1; then
    setup_error "$label: the kept detector accepted a host step without the callback .run call" \
      "the detector's own control, not the $label Then"
  fi
  awk '/MiInlining.pubHost.work.run c alpha rec push/ { print; print; next } { print }' \
    "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi_kept_effect "$near_text" MiInlining.pubHost work pub-effect 1; then
    setup_error "$label: the kept detector accepted a wrong callback .run call count" \
      "the detector's own control, not the $label Then"
  fi
  sed 's/note "pub-effect"/note "wrong-effect"/' "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi_kept_effect "$near_text" MiInlining.pubHost work pub-effect 1; then
    setup_error "$label: the kept detector accepted a callback step without its effect expression" \
      "the detector's own control, not the $label Then"
  fi
  printf '%s structural control: the declaration detectors accepted the canonical dump and rejected a present family as absent, an inlined host step carrying a .run call, a wrong effect, a kept host step without the expected .run call count and a kept callback step missing its effect\n' "$label"
}

# --- MI5 structural detector and MI2 report detector ------------------------

# mi5_merged_structural_ok <dump> — the two-wrapper callbacks are absent from the dump, the shared-helper
# callback family is present, both host St declarations are present, and the two-wrapper host St carries
# more merged state constructors than the shared-helper host St.
mi5_merged_structural_ok() {
  local dump="$1" two_n="" shared_n=""
  mi_family_blocks_absent "$dump" MiInliningPair.twoWrapperProbe reapA || return 1
  mi_family_blocks_absent "$dump" MiInliningPair.twoWrapperProbe reapB || return 1
  mi_family_blocks_present "$dump" MiInliningPair.sharedHelperProbe reap || return 1
  mi_host_blocks_present "$dump" MiInliningPair.twoWrapperProbe || return 1
  mi_host_blocks_present "$dump" MiInliningPair.sharedHelperProbe || return 1
  two_n="$(mi_state_count "$dump" MiInliningPair.twoWrapperProbe || true)"
  shared_n="$(mi_state_count "$dump" MiInliningPair.sharedHelperProbe || true)"
  [ -n "$two_n" ] && [ -n "$shared_n" ] || return 1
  [ "$two_n" -gt "$shared_n" ]
}

mi5_structural_detector_controls() {
  local label="$1" template="$tmp/mi5-structural.template" canonical="$tmp/mi5-structural.dump"
  local near="$tmp/mi5-structural-near.dump" canonical_text="" near_text=""

  cat >"$template" <<'EOF'
mi-decl|name=MiInliningPair.twoWrapperProbe.reapA.St|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapA.@STEP@|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapA.run|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapB.St|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapB.@STEP@|status=absent
mi-decl|name=MiInliningPair.twoWrapperProbe.reapB.run|status=absent
private inductive MiInliningPair.twoWrapperProbe.St : Type
number of parameters: 0
constructors:
_private._stdin.0.MiInliningPair.twoWrapperProbe.St.s0 : String → MiInliningPair.twoWrapperProbe.St
_private._stdin.0.MiInliningPair.twoWrapperProbe.St.s1 : String → MiInliningPair.twoWrapperProbe.St
_private._stdin.0.MiInliningPair.twoWrapperProbe.St.s2 : String → MiInliningPair.twoWrapperProbe.St
private opaque MiInliningPair.twoWrapperProbe.@STEP@ : Unit → MiInliningPair.twoWrapperProbe.St → IO Unit
private def MiInliningPair.twoWrapperProbe.run : Unit → IO Unit :=
fun c => MiInliningPair.twoWrapperProbe.@STEP@ c (MiInliningPair.twoWrapperProbe.St.s0 "x")
mi-decl|name=MiInliningPair.sharedHelperProbe.reap.St|status=present
mi-decl|name=MiInliningPair.sharedHelperProbe.reap.@STEP@|status=present
mi-decl|name=MiInliningPair.sharedHelperProbe.reap.run|status=present
private inductive MiInliningPair.sharedHelperProbe.reap.St : Type
number of parameters: 0
constructors:
_private._stdin.0.MiInliningPair.sharedHelperProbe.reap.St.s0 : String → MiInliningPair.sharedHelperProbe.reap.St
private opaque MiInliningPair.sharedHelperProbe.reap.@STEP@ : Unit → MiInliningPair.sharedHelperProbe.reap.St → IO Unit
private def MiInliningPair.sharedHelperProbe.reap.run : Unit → IO Unit :=
fun c => MiInliningPair.sharedHelperProbe.reap.@STEP@ c (MiInliningPair.sharedHelperProbe.reap.St.s0 "x")
private inductive MiInliningPair.sharedHelperProbe.St : Type
number of parameters: 0
constructors:
_private._stdin.0.MiInliningPair.sharedHelperProbe.St.s0 : String → MiInliningPair.sharedHelperProbe.St
_private._stdin.0.MiInliningPair.sharedHelperProbe.St.s1 : String → MiInliningPair.sharedHelperProbe.St
private opaque MiInliningPair.sharedHelperProbe.@STEP@ : Unit → MiInliningPair.sharedHelperProbe.St → IO Unit
private def MiInliningPair.sharedHelperProbe.run : Unit → IO Unit :=
fun c => MiInliningPair.sharedHelperProbe.@STEP@ c (MiInliningPair.sharedHelperProbe.St.s0 "x")
EOF
  sed 's/@STEP@/step/g' "$template" >"$canonical"
  canonical_text="$(cat "$canonical")"

  mi5_merged_structural_ok "$canonical_text" ||
    setup_error "$label: the merged-state structural detector rejected a well-formed dump" \
      "the detector's own control, not the $label Then"

  sed 's/name=MiInliningPair.twoWrapperProbe.reapA.St|status=absent/name=MiInliningPair.twoWrapperProbe.reapA.St|status=present/' \
    "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi5_merged_structural_ok "$near_text"; then
    setup_error "$label: the merged-state detector accepted a present two-wrapper callback family" \
      "the detector's own control, not the $label Then"
  fi
  sed 's/name=MiInliningPair.sharedHelperProbe.reap.St|status=present/name=MiInliningPair.sharedHelperProbe.reap.St|status=absent/' \
    "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi5_merged_structural_ok "$near_text"; then
    setup_error "$label: the merged-state detector accepted a missing shared-helper callback family" \
      "the detector's own control, not the $label Then"
  fi
  sed '/twoWrapperProbe.St.s2 : String/d' "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi5_merged_structural_ok "$near_text"; then
    setup_error "$label: the merged-state detector accepted equal host St constructor counts" \
      "the detector's own control, not the $label Then"
  fi
  sed -e '/twoWrapperProbe.St.s1 : String/d' -e '/twoWrapperProbe.St.s2 : String/d' "$canonical" >"$near"
  near_text="$(cat "$near")"
  if mi5_merged_structural_ok "$near_text"; then
    setup_error "$label: the merged-state detector accepted fewer two-wrapper states than shared-helper states" \
      "the detector's own control, not the $label Then"
  fi
  printf '%s structural control: the merged-state detector accepted the canonical dump and rejected a present two-wrapper callback family, a missing shared-helper callback family, equal host St constructor counts and fewer two-wrapper states\n' "$label"
}

# mi2_report_ok <file> — validate the eleven selected async-inlining records emitted by the actual
# LeanIn/Test/Control.lean controls in source order (mcReapHost, miTwoWrapperHost, miSharedHelperHost),
# binding node uses/exported/states/captures to policy decision/reason/merge and ignoring other mc* records.
mi2_report_ok() {
  local file="$1"
  local -a raw=() recs=()
  local -A node_states=()
  local line rest kind decl node states i
  mapfile -t raw < <(grep -o 'async-inlining|.*' "$file" || true)
  for line in "${raw[@]}"; do
    case "$line" in
      'async-inlining|'*) rest="${line#async-inlining|}" ;;
      *) return 1 ;;
    esac
    decl="$(field decl "$rest" 2>/dev/null || true)"
    [ -n "$decl" ] || return 1
    case "$decl" in
      LeanIn.Test.mcReapHost | LeanIn.Test.miTwoWrapperHost | LeanIn.Test.miSharedHelperHost)
        recs+=("$rest")
        ;;
    esac
  done
  [ "${#recs[@]}" -eq 11 ] || return 1

  for i in "${!recs[@]}"; do
    rest="${recs[$i]}"
    kind="$(field kind "$rest" 2>/dev/null || true)"
    decl="$(field decl "$rest" 2>/dev/null || true)"
    case "$i" in
      0)
        [ "$kind" = graph ] && [ "$decl" = LeanIn.Test.mcReapHost ] || return 1
        record_is "$rest" kind decl unit roots nodes || return 1
        [ "$(field unit "$rest")" = callback-declaration ] || return 1
        [ "$(field roots "$rest")" = LeanIn.Test.mcReapHost.reap ] || return 1
        [ "$(field nodes "$rest")" = 1 ] || return 1
        ;;
      1)
        [ "$kind" = node ] && [ "$decl" = LeanIn.Test.mcReapHost ] || return 1
        record_is "$rest" kind decl node uses exported states captures || return 1
        [ "$(field node "$rest")" = LeanIn.Test.mcReapHost.reap ] || return 1
        [ "$(field uses "$rest")" = 1 ] || return 1
        [ "$(field exported "$rest")" = true ] || return 1
        states="$(field states "$rest" 2>/dev/null || true)"
        [ -n "$states" ] || return 1
        case "$states" in 0* | *[!0-9]*) return 1 ;; esac
        [ "$(field captures "$rest")" = "$mi_captures" ] || return 1
        node_states["LeanIn.Test.mcReapHost.reap"]="$states"
        ;;
      2)
        [ "$kind" = policy ] && [ "$decl" = LeanIn.Test.mcReapHost ] || return 1
        record_is "$rest" kind decl node decision reason bound merge || return 1
        node="$(field node "$rest")"
        [ "$node" = LeanIn.Test.mcReapHost.reap ] || return 1
        [ "$(field decision "$rest")" = keep ] || return 1
        [ "$(field reason "$rest")" = exported-root ] || return 1
        [ "$(field bound "$rest")" = unbounded ] || return 1
        [ "$(field merge "$rest")" = "${node_states[$node]:-}" ] || return 1
        ;;
      3)
        [ "$kind" = graph ] && [ "$decl" = LeanIn.Test.miTwoWrapperHost ] || return 1
        record_is "$rest" kind decl unit roots nodes || return 1
        [ "$(field unit "$rest")" = callback-declaration ] || return 1
        [ "$(field roots "$rest")" = "-" ] || return 1
        [ "$(field nodes "$rest")" = 2 ] || return 1
        ;;
      4 | 5)
        [ "$kind" = node ] && [ "$decl" = LeanIn.Test.miTwoWrapperHost ] || return 1
        record_is "$rest" kind decl node uses exported states captures || return 1
        node="$(field node "$rest")"
        if [ "$i" -eq 4 ]; then
          [ "$node" = LeanIn.Test.miTwoWrapperHost.reapA ] || return 1
        else
          [ "$node" = LeanIn.Test.miTwoWrapperHost.reapB ] || return 1
        fi
        [ "$(field uses "$rest")" = 1 ] || return 1
        [ "$(field exported "$rest")" = false ] || return 1
        states="$(field states "$rest" 2>/dev/null || true)"
        [ -n "$states" ] || return 1
        case "$states" in 0* | *[!0-9]*) return 1 ;; esac
        [ "$(field captures "$rest")" = "$mi_captures" ] || return 1
        node_states["$node"]="$states"
        ;;
      6 | 7)
        [ "$kind" = policy ] && [ "$decl" = LeanIn.Test.miTwoWrapperHost ] || return 1
        record_is "$rest" kind decl node decision reason bound merge || return 1
        node="$(field node "$rest")"
        if [ "$i" -eq 6 ]; then
          [ "$node" = LeanIn.Test.miTwoWrapperHost.reapA ] || return 1
        else
          [ "$node" = LeanIn.Test.miTwoWrapperHost.reapB ] || return 1
        fi
        [ "$(field decision "$rest")" = inline ] || return 1
        [ "$(field reason "$rest")" = single-use-local ] || return 1
        [ "$(field bound "$rest")" = unbounded ] || return 1
        [ "$(field merge "$rest")" = "${node_states[$node]:-}" ] || return 1
        ;;
      8)
        [ "$kind" = graph ] && [ "$decl" = LeanIn.Test.miSharedHelperHost ] || return 1
        record_is "$rest" kind decl unit roots nodes || return 1
        [ "$(field unit "$rest")" = callback-declaration ] || return 1
        [ "$(field roots "$rest")" = "-" ] || return 1
        [ "$(field nodes "$rest")" = 1 ] || return 1
        ;;
      9)
        [ "$kind" = node ] && [ "$decl" = LeanIn.Test.miSharedHelperHost ] || return 1
        record_is "$rest" kind decl node uses exported states captures || return 1
        node="$(field node "$rest")"
        [ "$node" = LeanIn.Test.miSharedHelperHost.reap ] || return 1
        [ "$(field uses "$rest")" = 2 ] || return 1
        [ "$(field exported "$rest")" = false ] || return 1
        states="$(field states "$rest" 2>/dev/null || true)"
        [ -n "$states" ] || return 1
        case "$states" in 0* | *[!0-9]*) return 1 ;; esac
        [ "$(field captures "$rest")" = "$mi_captures" ] || return 1
        node_states["$node"]="$states"
        ;;
      10)
        [ "$kind" = policy ] && [ "$decl" = LeanIn.Test.miSharedHelperHost ] || return 1
        record_is "$rest" kind decl node decision reason bound merge || return 1
        node="$(field node "$rest")"
        [ "$node" = LeanIn.Test.miSharedHelperHost.reap ] || return 1
        [ "$(field decision "$rest")" = keep ] || return 1
        [ "$(field reason "$rest")" = multi-use ] || return 1
        [ "$(field bound "$rest")" = unbounded ] || return 1
        [ "$(field merge "$rest")" = "${node_states[$node]:-}" ] || return 1
        ;;
      *) return 1 ;;
    esac
  done
  return 0
}

mi2_detector_controls() {
  local canonical="$tmp/mi2-report.dump" near="$tmp/mi2-report-near.dump"
  cat >"$canonical" <<EOF
async-inlining|kind=graph|decl=LeanIn.Test.mcReapHost|unit=callback-declaration|roots=LeanIn.Test.mcReapHost.reap|nodes=1
async-inlining|kind=node|decl=LeanIn.Test.mcReapHost|node=LeanIn.Test.mcReapHost.reap|uses=1|exported=true|states=7|captures=${mi_captures}
async-inlining|kind=policy|decl=LeanIn.Test.mcReapHost|node=LeanIn.Test.mcReapHost.reap|decision=keep|reason=exported-root|bound=unbounded|merge=7
async-inlining|kind=graph|decl=LeanIn.Test.miTwoWrapperHost|unit=callback-declaration|roots=-|nodes=2
async-inlining|kind=node|decl=LeanIn.Test.miTwoWrapperHost|node=LeanIn.Test.miTwoWrapperHost.reapA|uses=1|exported=false|states=7|captures=${mi_captures}
async-inlining|kind=node|decl=LeanIn.Test.miTwoWrapperHost|node=LeanIn.Test.miTwoWrapperHost.reapB|uses=1|exported=false|states=7|captures=${mi_captures}
async-inlining|kind=policy|decl=LeanIn.Test.miTwoWrapperHost|node=LeanIn.Test.miTwoWrapperHost.reapA|decision=inline|reason=single-use-local|bound=unbounded|merge=7
async-inlining|kind=policy|decl=LeanIn.Test.miTwoWrapperHost|node=LeanIn.Test.miTwoWrapperHost.reapB|decision=inline|reason=single-use-local|bound=unbounded|merge=7
async-inlining|kind=graph|decl=LeanIn.Test.miSharedHelperHost|unit=callback-declaration|roots=-|nodes=1
async-inlining|kind=node|decl=LeanIn.Test.miSharedHelperHost|node=LeanIn.Test.miSharedHelperHost.reap|uses=2|exported=false|states=7|captures=${mi_captures}
async-inlining|kind=policy|decl=LeanIn.Test.miSharedHelperHost|node=LeanIn.Test.miSharedHelperHost.reap|decision=keep|reason=multi-use|bound=unbounded|merge=7
async-inlining|kind=graph|decl=LeanIn.Test.mcRaiseDirectHost|unit=callback-declaration|roots=LeanIn.Test.mcRaiseDirectHost.failDirect|nodes=1
EOF
  mi2_report_ok "$canonical" ||
    setup_error "MI2: the report detector rejected a well-formed canonical report" \
      "the detector's own control, not the MI2 Then"

  sed 's/miTwoWrapperHost.reapA|uses=1/miTwoWrapperHost.reapA|uses=2/' "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a wrong use count on reapA" \
      "the detector's own control, not the MI2 Then"
  fi
  sed -e 's/miTwoWrapperHost.reapA|uses=1/miTwoWrapperHost.reapA|uses=2/' \
    -e 's/miSharedHelperHost.reap|uses=2/miSharedHelperHost.reap|uses=1/' "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted swapped use counts between two-wrapper and shared-helper nodes" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/mcReapHost.reap|uses=1/mcReapHost.reap|uses=2/' "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a wrong use count on the exported-root node" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/node=LeanIn.Test.miTwoWrapperHost.reapA|decision=inline/node=LeanIn.Test.miTwoWrapperHost.reapB|decision=inline/' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a policy line bound to another callback node" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/miTwoWrapperHost|unit=callback-declaration|roots=-|nodes=2/miTwoWrapperHost|unit=callback-declaration|roots=-|nodes=3/' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted nodes counting the enclosing root" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/mcReapHost|unit=callback-declaration|roots=LeanIn.Test.mcReapHost.reap|nodes=1/mcReapHost|unit=callback-declaration|roots=-|nodes=1/' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a missing exported root" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/miTwoWrapperHost|unit=callback-declaration|roots=-|nodes=2/miTwoWrapperHost|unit=callback-declaration|roots=LeanIn.Test.miTwoWrapperHost.reapA|nodes=2/' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a private host advertising an exported root" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/miTwoWrapperHost.reapA|decision=inline|reason=single-use-local|bound=unbounded|merge=7/miTwoWrapperHost.reapA|decision=inline|reason=single-use-local|bound=unbounded|merge=8/' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a policy merge different from its node states" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/unit=callback-declaration/unit=callback-node/' "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a wrong counted unit" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/mcReapHost.reap|uses=1|exported=true|states=7|captures=pubCell,slot,push,rec/mcReapHost.reap|uses=1|exported=true|states=7|captures=slot,pubCell,push,rec/' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted reordered captures" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/mcReapHost.reap|uses=1|exported=true|states=7|captures=pubCell,slot,push,rec/mcReapHost.reap|uses=1|exported=true|states=7|captures=alpha,rec,push/' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a wrong captures list" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/mcReapHost.reap|uses=1|exported=true|states=7/mcReapHost.reap|uses=1|exported=true|states=0/' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted states=0" \
      "the detector's own control, not the MI2 Then"
  fi
  sed '/^async-inlining|kind=policy|decl=LeanIn.Test.miSharedHelperHost|/d' "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a missing selected policy record" \
      "the detector's own control, not the MI2 Then"
  fi
  sed '/^async-inlining|kind=node|decl=LeanIn.Test.miSharedHelperHost|/p' "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a duplicated selected node record" \
      "the detector's own control, not the MI2 Then"
  fi
  awk 'NR <= 3 { keep[NR] = $0; next } { print } END { for (i = 1; i <= 3; i++) print keep[i] }' \
    "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted swapped declaration order" \
      "the detector's own control, not the MI2 Then"
  fi
  sed 's/LeanIn\.Test\./MiInliningReport./g' "$canonical" >"$near"
  if mi2_report_ok "$near"; then
    setup_error "MI2: the report detector accepted a simple-effect scratch report substituted for the actual controls" \
      "the detector's own control, not the MI2 Then"
  fi
  printf 'MI2 control: the report detector accepted the canonical actual-control report (ignoring other mc* records) and rejected wrong or swapped use counts, a policy node bound to another callback, nodes counting the root, missing or wrong roots, a policy merge different from node states, a wrong unit, reordered or wrong captures, states=0, missing or duplicated records, swapped declaration order and a substituted scratch report\n'
}

# --- builds -----------------------------------------------------------------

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

build_controls() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build controls >"$tmp/controls-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the controls build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: controls did not build" \
      "$(tail -n 20 "$tmp/controls-build.log")"
  fi
  [ -x "$repo_root/.lake/build/bin/controls" ] ||
    setup_error "$label: missing built executable: $repo_root/.lake/build/bin/controls"
}

build_pair_tools() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build controls tracePair >"$tmp/pair-tools-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the controls/tracePair build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: controls and tracePair did not build" \
      "$(tail -n 20 "$tmp/pair-tools-build.log")"
  fi
  [ -x "$repo_root/.lake/build/bin/controls" ] ||
    setup_error "$label: missing built executable: $repo_root/.lake/build/bin/controls"
  [ -x "$repo_root/.lake/build/bin/tracePair" ] ||
    setup_error "$label: missing built executable: $repo_root/.lake/build/bin/tracePair"
}

# --- MI1 --------------------------------------------------------------------

check_mi1() {
  local probe="$tmp/mi1-probe.lean" out="$tmp/mi1.out" dump="" status=0
  mi_structural_detector_controls MI1
  build_library MI1

  cat >"$probe" <<'EOF'
module

public import LeanIn
public import LeanIn.Async

open LeanIn

namespace MiInlining

public section

inductive MiErr where
  | refused

instance : LeanIn.Runtime.IntoRaise MiErr where
  ofIOError _ := .refused

instance : LeanIn.Runtime.OutOfRaise MiErr where
  toIOError
    | .refused => .userError "MiErr.refused"

structure Recorder where
  label : String

def Recorder.note (_ : Recorder) (_ : String) : IO Unit := pure ()

end

private async def privHost (c : Unit) (alpha : Nat) (rec : Recorder)
    (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises MiErr := do
  let _u := c
  callback work : Nat := do
    let _r : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "work-effect")))
    return alpha
  let v : Nat := await (callback work)
  return v

public async def pubHost (c : Unit) (alpha : Nat) (rec : Recorder)
    (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises MiErr := do
  let _u := c
  callback work : Nat := do
    let _r : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "pub-effect")))
    return alpha
  let v : Nat := await (callback work)
  return v

private async def twoUseHost (c : Unit) (alpha : Nat) (rec : Recorder)
    (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises MiErr := do
  let _u := c
  callback work : Nat := do
    let _r : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "two-effect")))
    return alpha
  if alpha == 0 then
    let a : Nat := await (callback work)
    return a
  else
    let b : Nat := await (callback work)
    return b

end MiInlining

open Lean Elab Command in
#eval show CommandElabM Unit from do
  for wanted in [
      `MiInlining.privHost.work.St,
      `MiInlining.privHost.work.step,
      `MiInlining.privHost.work.run,
      `MiInlining.privHost.St,
      `MiInlining.privHost.step,
      `MiInlining.privHost.run,
      `MiInlining.pubHost.work.St,
      `MiInlining.pubHost.work.step,
      `MiInlining.pubHost.work.run,
      `MiInlining.pubHost.St,
      `MiInlining.pubHost.step,
      `MiInlining.pubHost.run,
      `MiInlining.twoUseHost.work.St,
      `MiInlining.twoUseHost.work.step,
      `MiInlining.twoUseHost.work.run,
      `MiInlining.twoUseHost.St,
      `MiInlining.twoUseHost.step,
      `MiInlining.twoUseHost.run] do
    let s := wanted.toString
    let id := mkIdent wanted
    let resolved? ← try
        let n ← Lean.resolveGlobalConstNoOverload id
        pure (some n)
      catch _ => pure none
    match resolved? with
    | some n =>
        logInfo m!"mi-decl|name={s}|status=present"
        let stx ← `(#print $(mkIdent n))
        elabCommand stx
    | none =>
        logInfo m!"mi-decl|name={s}|status=absent"
EOF

  timeout "$build_watchdog_seconds" lake env lean "$probe" >"$out" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI1: the probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI1 Then: the probe module did not elaborate (exit $status)" \
      "$(tail -n 60 "$out")"
  fi
  dump="$(cat "$out")"

  if ! mi_inlined_effect "$dump" MiInlining.privHost work work-effect; then
    then_failed "MI1 Then: the private single-use callback must inline into its caller with no callback St/.step/.run family and no .run call, carrying the callback effect in the host step" \
      "$(mi_inlined_failure_detail "$dump" MiInlining.privHost work)" \
      "generated declaration dump:" "$dump"
  fi
  if ! mi_kept_effect "$dump" MiInlining.pubHost work pub-effect 1; then
    then_failed "MI1 Then: the exported single-use callback must keep its St/.step/.run family and the host step must call MiInlining.pubHost.work.run once" \
      "generated declaration dump:" "$dump"
  fi
  if ! mi_kept_effect "$dump" MiInlining.twoUseHost work two-effect 2; then
    then_failed "MI1 Then: the two-use callback must keep its St/.step/.run family and the host step must call MiInlining.twoUseHost.work.run twice" \
      "generated declaration dump:" "$dump"
  fi
  printf 'MI1 ok: the private single-use callback inlined into its caller with no separate family and the effect directly in the host step; the exported single-use and two-use callbacks kept their families and host .run calls\n'
}

# --- MI2 --------------------------------------------------------------------

check_mi2() {
  local out="$tmp/mi2.out" status=0
  mi2_detector_controls
  build_library MI2
  build_controls MI2

  timeout "$watchdog_seconds" nix develop -c lake env lean \
    -D LeanIn.Async.reportInlining=true LeanIn/Test/Control.lean >"$out" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI2: the Control.lean elaboration did not finish within ${watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI2 Then: the LeanIn.Async.reportInlining option and async-inlining report lines are absent at this revision (Control.lean elaboration exited $status)" \
      "$(tail -n 60 "$out")"
  fi
  if [ "$(grep -c '^.*async-inlining|' "$out" || true)" -eq 0 ]; then
    then_failed "MI2 Then: Control.lean elaborated but emitted zero async-inlining| report lines" \
      "$(tail -n 60 "$out")"
  fi
  if ! mi2_report_ok "$out"; then
    then_failed "MI2 Then: the emitted async-inlining report does not bind the counted unit, declared nodes, use counts, exported roots, policy decisions and merge=states relation for the actual LeanIn.Test.mcReapHost, LeanIn.Test.miTwoWrapperHost and LeanIn.Test.miSharedHelperHost controls in source order" \
      "selected report lines:" "$(grep -o 'async-inlining|.*' "$out" | grep -E 'decl=LeanIn\.Test\.(mcReapHost|miTwoWrapperHost|miSharedHelperHost)\|' || true)"
  fi
  printf 'MI2 ok: the actual Control.lean report binds LeanIn.Test.mcReapHost (reap uses=1 exported=true keep exported-root), LeanIn.Test.miTwoWrapperHost (reapA/reapB uses=1 exported=false inline single-use-local) and LeanIn.Test.miSharedHelperHost (reap uses=2 exported=false keep multi-use), captures=pubCell,slot,push,rec, with merge equal to each node states\n'
}

# --- MI5 --------------------------------------------------------------------

mi_header_ok() {
  local header="$1" scenario="$2" bytes_out="$3" rest
  case "$header" in
    'trace-record|'*) rest="${header#trace-record|}" ;;
    *) return 1 ;;
  esac
  record_is "$rest" scenario base exit bytes-out bytes-err || return 1
  [ "$(field scenario "$rest")" = "$scenario" ] || return 1
  [ "$(field base "$rest")" = "$mi_base" ] || return 1
  [ "$(field exit "$rest")" = 0 ] || return 1
  [ "$(field bytes-out "$rest")" = "$bytes_out" ] || return 1
  [ "$(field bytes-err "$rest")" = 0 ]
}

mi_column_ok() {
  local cols="$1" case_name="$2" arms="$3"
  [ "$cols" = "trace-column|label=arms|where=mcinlining-summary|case=${case_name}|:arms|value=${arms}" ]
}

mi_verdict_file_ok() {
  local file="$1" scenario="$2" rest
  local -a lines=()
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] || return 1
  case "${lines[0]}" in
    'trace-pair|'*) rest="${lines[0]#trace-pair|}" ;;
    *) return 1 ;;
  esac
  record_is "$rest" verdict scenario base || return 1
  [ "$(field verdict "$rest")" = match ] || return 1
  [ "$(field scenario "$rest")" = "$scenario" ] || return 1
  [ "$(field base "$rest")" = "$mi_base" ]
}

artifact_stdout_to() {
  awk '
    $0 == "trace-stdout" && !started { started = 1; next }
    $0 == "trace-stderr" && started { exit }
    started { print }
  ' "$1" >"$2"
}

artifact_stderr_to() {
  awk '
    $0 == "trace-stderr" { started = 1; next }
    started { print }
  ' "$1" >"$2"
}

mi_transcript_ok() {
  cmp -s "$1" "$2"
}

mi5_transcript_detector_controls() {
  local clean="$1" teardown="$2" shared="$3"
  local near="$tmp/mi5-transcript-near.expected" good="$tmp/mi5-transcript-good.expected"

  cp "$clean" "$good"
  mi_transcript_ok "$clean" "$good" ||
    setup_error "MI5: the transcript detector rejected the expected clean transcript" \
      "the detector's own control, not the MI5 Then"
  awk 'NR==1 { first=$0; next } NR==2 { print; print first; next } { print }' "$clean" >"$near"
  if mi_transcript_ok "$clean" "$near"; then
    setup_error "MI5: the transcript detector accepted swapped clean steps" \
      "the detector's own control, not the MI5 Then"
  fi
  sed '/step=join-wait|value=published-task/d' "$clean" >"$near"
  if mi_transcript_ok "$clean" "$near"; then
    setup_error "MI5: the transcript detector accepted a clean transcript missing join-wait" \
      "the detector's own control, not the MI5 Then"
  fi
  sed 's/step=slot-read|value=none/step=slot-read|value=handle/' "$clean" >"$near"
  if mi_transcript_ok "$clean" "$near"; then
    setup_error "MI5: the transcript detector accepted a wrong clean slot-read value" \
      "the detector's own control, not the MI5 Then"
  fi
  awk 'NR==1 { print; print "mcinlining-step|case=two-wrapper-clean|step=extra|value=x"; next } { print }' "$clean" >"$near"
  if mi_transcript_ok "$clean" "$near"; then
    setup_error "MI5: the transcript detector accepted an extra clean step" \
      "the detector's own control, not the MI5 Then"
  fi
  sed 's/|arms=12$/|arms=11/' "$clean" >"$near"
  if mi_transcript_ok "$clean" "$near"; then
    setup_error "MI5: the transcript detector accepted a wrong clean arm count" \
      "the detector's own control, not the MI5 Then"
  fi
  sed '/^mcinlining-summary|/d' "$clean" >"$near"
  if mi_transcript_ok "$clean" "$near"; then
    setup_error "MI5: the transcript detector accepted a clean transcript missing its summary" \
      "the detector's own control, not the MI5 Then"
  fi

  cp "$teardown" "$good"
  mi_transcript_ok "$teardown" "$good" ||
    setup_error "MI5: the transcript detector rejected the expected teardown transcript" \
      "the detector's own control, not the MI5 Then"
  awk '/^mcinlining-summary/ { print "mcinlining-step|case=two-wrapper-teardown|step=host-done|value=completed" } { print }' \
    "$teardown" >"$near"
  if mi_transcript_ok "$teardown" "$near"; then
    setup_error "MI5: the transcript detector accepted a teardown transcript carrying host-done" \
      "the detector's own control, not the MI5 Then"
  fi
  sed 's/step=slot-read|value=handle/step=slot-read|value=none/' "$teardown" >"$near"
  if mi_transcript_ok "$teardown" "$near"; then
    setup_error "MI5: the transcript detector accepted a wrong teardown slot-read value" \
      "the detector's own control, not the MI5 Then"
  fi
  sed '/step=host-failed|value=teardownRefused/d' "$teardown" >"$near"
  if mi_transcript_ok "$teardown" "$near"; then
    setup_error "MI5: the transcript detector accepted a teardown transcript missing host-failed" \
      "the detector's own control, not the MI5 Then"
  fi
  sed 's/|arms=6$/|arms=7/' "$teardown" >"$near"
  if mi_transcript_ok "$teardown" "$near"; then
    setup_error "MI5: the transcript detector accepted a wrong teardown arm count" \
      "the detector's own control, not the MI5 Then"
  fi

  cp "$shared" "$good"
  mi_transcript_ok "$shared" "$good" ||
    setup_error "MI5: the transcript detector rejected the expected shared-helper transcript" \
      "the detector's own control, not the MI5 Then"
  sed '/step=shared-between|value=returned/d' "$shared" >"$near"
  if mi_transcript_ok "$shared" "$near"; then
    setup_error "MI5: the transcript detector accepted a shared-helper transcript missing shared-between" \
      "the detector's own control, not the MI5 Then"
  fi
  sed 's/|arms=12$/|arms=13/' "$shared" >"$near"
  if mi_transcript_ok "$shared" "$near"; then
    setup_error "MI5: the transcript detector accepted a wrong shared-helper arm count" \
      "the detector's own control, not the MI5 Then"
  fi
  printf 'MI5 control: the transcript detector accepted the expected clean, teardown and shared-helper transcripts and rejected swapped, missing, extra or wrong-value steps, wrong arm counts, a missing summary and a teardown transcript carrying host-done\n'
}

mi5_pair_common_detector_controls() {
  local id="MI5" case_name arms expected_file
  local good_bytes verdict_file near_verdict near_header near_col near_line
  for pair in "two-wrapper-clean 12" "two-wrapper-teardown 6"; do
    case_name="${pair% *}"
    arms="${pair#* }"
    expected_file="$tmp/mi5-${case_name}.expected"
    good_bytes="$(wc -c <"$expected_file" | tr -d '[:space:]')"
    verdict_file="$tmp/${id}-control-verdict.out"
    near_verdict="$tmp/${id}-control-verdict-near.out"

    mi_header_ok "trace-record|scenario=${id}|base=${mi_base}|exit=0|bytes-out=${good_bytes}|bytes-err=0" "$id" "$good_bytes" ||
      setup_error "MI5: the record header detector rejected a well-formed header for $case_name" \
        "the detector's own control, not the MI5 Then"
    for near_header in \
      "trace-record|scenario=${id}|base=${mi_base}|exit=1|bytes-out=${good_bytes}|bytes-err=0" \
      "trace-record|scenario=${id}|base=${mi_base}|exit=0|bytes-out=$((good_bytes + 1))|bytes-err=0" \
      "trace-record|scenario=${id}|base=${mi_base}|exit=0|bytes-out=${good_bytes}|bytes-err=1" \
      "trace-record|scenario=MI0|base=${mi_base}|exit=0|bytes-out=${good_bytes}|bytes-err=0" \
      "trace-record|scenario=${id}|base=other|exit=0|bytes-out=${good_bytes}|bytes-err=0"; do
      if mi_header_ok "$near_header" "$id" "$good_bytes"; then
        setup_error "MI5: the record header detector accepted a near miss for $case_name" \
          "header: [$near_header]" \
          "the detector's own control, not the MI5 Then"
      fi
    done

    mi_column_ok "trace-column|label=arms|where=mcinlining-summary|case=${case_name}|:arms|value=${arms}" "$case_name" "$arms" ||
      setup_error "MI5: the arms column detector rejected a well-formed column for $case_name" \
        "the detector's own control, not the MI5 Then"
    for near_col in \
      "trace-column|label=arms|where=mcinlining-summary|case=${case_name}|:arms|value=$((arms + 1))" \
      "trace-column|label=arms|where=mcinlining-summary|case=other|:arms|value=${arms}" \
      "trace-column|label=arms|where=mcinlining-summary|case=${case_name}|:arms|value=${arms}"$'\n'"trace-column|label=arms|where=mcinlining-summary|case=${case_name}|:arms|value=${arms}" \
      ""; do
      if mi_column_ok "$near_col" "$case_name" "$arms"; then
        setup_error "MI5: the arms column detector accepted a near miss for $case_name" \
          "column: [$near_col]" \
          "the detector's own control, not the MI5 Then"
      fi
    done
  done

  printf '%s\n' "trace-pair|verdict=match|scenario=${id}|base=${mi_base}" >"$verdict_file"
  mi_verdict_file_ok "$verdict_file" "$id" ||
    setup_error "MI5: the pair verdict detector rejected a well-formed verdict" \
      "the detector's own control, not the MI5 Then"
  for near_line in \
    "trace-pair|verdict=diverge|scenario=${id}|base=${mi_base}" \
    "trace-pair|verdict=match|scenario=MI0|base=${mi_base}" \
    "trace-pair|verdict=match|scenario=${id}|base=other" \
    "trace-pair|verdict=match|scenario=${id}|base=${mi_base}"$'\n'"trace-diverge|kind=stdout|line=1"; do
    printf '%s\n' "$near_line" >"$near_verdict"
    if mi_verdict_file_ok "$near_verdict" "$id"; then
      setup_error "MI5: the pair verdict detector accepted a near miss" \
        "pair output: [$near_line]" \
        "the detector's own control, not the MI5 Then"
    fi
  done
  : >"$near_verdict"
  if mi_verdict_file_ok "$near_verdict" "$id"; then
    setup_error "MI5: the pair verdict detector accepted empty output" \
      "the detector's own control, not the MI5 Then"
  fi
  printf 'MI5 control: the record header, arms column and pair verdict detectors accepted well-formed records and rejected wrong exit/bytes/scenario/base fields, wrong or duplicated column values and wrong or extra verdict lines\n'
}

mi_pair_check() {
  local case_name="$1" arms="$2" expected_file="$3"
  local artifact="$tmp/MI5-${case_name}.trace"
  local rec_out="$tmp/MI5-${case_name}-record.out" rec_err="$tmp/MI5-${case_name}-record.err"
  local pair_out="$tmp/MI5-${case_name}-pair.out" pair_err="$tmp/MI5-${case_name}-pair.err"
  local recorded_out="$tmp/MI5-${case_name}-recorded.stdout" recorded_err="$tmp/MI5-${case_name}-recorded.stderr"
  local status=0 expected_bytes=""

  timeout "$watchdog_seconds" .lake/build/bin/tracePair record \
    --scenario MI5 --base "$mi_base" --out "$artifact" \
    --column "arms=mcinlining-summary|case=${case_name}|:arms" \
    -- .lake/build/bin/controls --machine-inlining "$case_name" --side compiled \
    >"$rec_out" 2>"$rec_err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI5: tracePair record did not finish within ${watchdog_seconds}s for $case_name"
  fi
  if [ "$status" -eq 2 ]; then
    setup_error "MI5: tracePair record reported a setup failure (exit 2) for $case_name" \
      "stdout: [$(cat "$rec_out")]" "stderr: [$(cat "$rec_err")]"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI5 Then: tracePair record exited $status for $case_name, expected 0" \
      "stdout: [$(cat "$rec_out")]" "stderr: [$(cat "$rec_err")]"
  fi
  if [ -s "$rec_out" ]; then
    then_failed "MI5 Then: tracePair record was not quiet on stdout for $case_name" \
      "stdout: [$(cat "$rec_out")]"
  fi
  if [ ! -f "$artifact" ]; then
    then_failed "MI5 Then: tracePair record exited 0 but did not write the record artifact for $case_name" \
      "expected artifact at $artifact"
  fi

  artifact_stdout_to "$artifact" "$recorded_out"
  artifact_stderr_to "$artifact" "$recorded_err"
  expected_bytes="$(wc -c <"$expected_file" | tr -d '[:space:]')"

  if ! mi_header_ok "$(head -n 1 "$artifact")" MI5 "$expected_bytes"; then
    then_failed "MI5 Then: the $case_name record artifact header does not bind scenario=MI5, base=$mi_base, exit=0, bytes-out=$expected_bytes and bytes-err=0" \
      "header: $(head -n 1 "$artifact")"
  fi
  if ! mi_column_ok "$(grep '^trace-column|' "$artifact" || true)" "$case_name" "$arms"; then
    then_failed "MI5 Then: the declared arms column does not equal $arms for $case_name" \
      "column lines: $(grep '^trace-column|' "$artifact" || true)"
  fi
  if ! mi_transcript_ok "$expected_file" "$recorded_out"; then
    then_failed "MI5 Then: the $case_name compiled transcript is not byte-equal to the expected transcript" \
      "expected transcript:" "$(cat "$expected_file")" \
      "recorded transcript:" "$(cat "$recorded_out")"
  fi
  if [ -s "$recorded_err" ]; then
    then_failed "MI5 Then: the $case_name compiled side wrote to stderr" \
      "recorded stderr: $(cat "$recorded_err")"
  fi

  status=0
  timeout "$watchdog_seconds" .lake/build/bin/tracePair pair --record "$artifact" \
    -- .lake/build/bin/controls --machine-inlining "$case_name" --side reference \
    >"$pair_out" 2>"$pair_err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI5: tracePair pair did not finish within ${watchdog_seconds}s for $case_name"
  fi
  if [ "$status" -eq 2 ]; then
    setup_error "MI5: tracePair pair reported a setup failure (exit 2) for $case_name" \
      "stdout: [$(cat "$pair_out")]" "stderr: [$(cat "$pair_err")]"
  fi
  if [ "$status" -eq 1 ]; then
    then_failed "MI5 Then: tracePair pair reported divergence between the $case_name compiled record and the reference side" \
      "pair stdout: $(cat "$pair_out")" "pair stderr: $(cat "$pair_err")"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI5 Then: tracePair pair exited $status for $case_name, expected 0" \
      "stdout: [$(cat "$pair_out")]" "stderr: [$(cat "$pair_err")]"
  fi
  if ! mi_verdict_file_ok "$pair_out" MI5; then
    then_failed "MI5 Then: the $case_name pair verdict output does not carry exactly one verdict=match line for scenario=MI5 and base=$mi_base" \
      "pair stdout: [$(cat "$pair_out")]"
  fi
  if [ -s "$pair_err" ]; then
    then_failed "MI5 Then: tracePair pair wrote to stderr for $case_name" \
      "pair stderr: $(cat "$pair_err")"
  fi
  printf 'MI5 tracePair ok (%s): recorded compiled transcript byte-equal to expected (%s bytes) with declared arms=%s and empty stderr; reference side paired verdict=match\n' \
    "$case_name" "$expected_bytes" "$arms"
}

mi_expect_usage_error() {
  local label="$1"
  shift
  local out="$tmp/mi5-usage-${label}.out" err="$tmp/mi5-usage-${label}.err" status=0
  timeout "$watchdog_seconds" .lake/build/bin/controls "$@" >"$out" 2>"$err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI5: the controls $label invocation did not finish within ${watchdog_seconds}s"
  fi
  if [ "$status" -ne 2 ]; then
    then_failed "MI5 Then: controls $* exited $status, expected 2 for an unsupported/unknown invocation" \
      "stdout: [$(cat "$out")]" "stderr: [$(cat "$err")]"
  fi
  if [ -s "$out" ]; then
    then_failed "MI5 Then: controls $* printed a trace on stdout for an unsupported invocation" \
      "stdout: [$(cat "$out")]"
  fi
  if [ ! -s "$err" ]; then
    then_failed "MI5 Then: controls $* exited 2 without a stderr diagnostic"
  fi
}

check_mi5() {
  local probe="$tmp/mi5-probe.lean" out="$tmp/mi5-structural.out" dump="" status=0
  local clean="$tmp/mi5-two-wrapper-clean.expected"
  local teardown="$tmp/mi5-two-wrapper-teardown.expected"
  local shared="$tmp/mi5-shared-helper.expected"

  cat >"$clean" <<'EOF'
mcinlining-step|case=two-wrapper-clean|step=join-wait|value=published-task
mcinlining-step|case=two-wrapper-clean|step=task-cancel|value=requested
mcinlining-step|case=two-wrapper-clean|step=task-settled|value=settled
mcinlining-step|case=two-wrapper-clean|step=slot-read|value=none
mcinlining-step|case=two-wrapper-clean|step=reap-return|value=clean
mcinlining-step|case=two-wrapper-clean|step=wrapper-a-done|value=returned
mcinlining-step|case=two-wrapper-clean|step=join-wait|value=published-task
mcinlining-step|case=two-wrapper-clean|step=task-cancel|value=requested
mcinlining-step|case=two-wrapper-clean|step=task-settled|value=settled
mcinlining-step|case=two-wrapper-clean|step=slot-read|value=none
mcinlining-step|case=two-wrapper-clean|step=reap-return|value=clean
mcinlining-step|case=two-wrapper-clean|step=host-done|value=completed
mcinlining-summary|case=two-wrapper-clean|arms=12
EOF
  cat >"$teardown" <<'EOF'
mcinlining-step|case=two-wrapper-teardown|step=join-wait|value=published-task
mcinlining-step|case=two-wrapper-teardown|step=task-cancel|value=requested
mcinlining-step|case=two-wrapper-teardown|step=task-settled|value=settled
mcinlining-step|case=two-wrapper-teardown|step=slot-read|value=handle
mcinlining-step|case=two-wrapper-teardown|step=teardown|value=refused
mcinlining-step|case=two-wrapper-teardown|step=host-failed|value=teardownRefused
mcinlining-summary|case=two-wrapper-teardown|arms=6
EOF
  cat >"$shared" <<'EOF'
mcinlining-step|case=shared-helper|step=join-wait|value=published-task
mcinlining-step|case=shared-helper|step=task-cancel|value=requested
mcinlining-step|case=shared-helper|step=task-settled|value=settled
mcinlining-step|case=shared-helper|step=slot-read|value=none
mcinlining-step|case=shared-helper|step=reap-return|value=clean
mcinlining-step|case=shared-helper|step=shared-between|value=returned
mcinlining-step|case=shared-helper|step=join-wait|value=published-task
mcinlining-step|case=shared-helper|step=task-cancel|value=requested
mcinlining-step|case=shared-helper|step=task-settled|value=settled
mcinlining-step|case=shared-helper|step=slot-read|value=none
mcinlining-step|case=shared-helper|step=reap-return|value=clean
mcinlining-step|case=shared-helper|step=host-done|value=completed
mcinlining-summary|case=shared-helper|arms=12
EOF

  mi5_structural_detector_controls MI5
  mi5_transcript_detector_controls "$clean" "$teardown" "$shared"
  mi5_pair_common_detector_controls
  build_library MI5
  build_pair_tools MI5

  cat >"$probe" <<'EOF'
module

public import LeanIn
public import LeanIn.Async

open LeanIn

namespace MiInliningPair

public section

inductive MiErr where
  | refused
  | teardownRefused

instance : LeanIn.Runtime.IntoRaise MiErr where
  ofIOError _ := .refused

instance : LeanIn.Runtime.OutOfRaise MiErr where
  toIOError
    | .refused => .userError "MiErr.refused"
    | .teardownRefused => .userError "MiErr.teardownRefused"

structure Recorder where
  label : String

def Recorder.effect (_ : Recorder) (label : String) : IO String := pure label

end

private async def twoWrapperProbe (c : Unit) (pubCell : String) (slot : String)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Recorder) : Unit raises MiErr := do
  let _u := c
  callback reapA : Unit := do
    let published : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect pubCell)))
    let _join : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "join-wait")))
    let _cancel : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "task-cancel")))
    let _settled : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "task-settled")))
    let held : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect slot)))
    if held == published then
      let _teardown : String := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO (rec.effect "teardown")))
      throw MiErr.teardownRefused
    else
      let _returned : String := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO (rec.effect "reap-return")))
      return ()
  callback reapB : Unit := do
    let published : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect pubCell)))
    let _join : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "join-wait")))
    let _cancel : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "task-cancel")))
    let _settled : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "task-settled")))
    let held : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect slot)))
    if held == published then
      let _teardown : String := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO (rec.effect "teardown")))
      throw MiErr.teardownRefused
    else
      let _returned : String := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO (rec.effect "reap-return")))
      return ()
  await (callback reapA)
  let _wrapper : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (rec.effect "wrapper-a-done")))
  await (callback reapB)
  let _host : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (rec.effect "host-done")))
  return ()

private async def sharedHelperProbe (c : Unit) (pubCell : String) (slot : String)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Recorder) : Unit raises MiErr := do
  let _u := c
  callback reap : Unit := do
    let published : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect pubCell)))
    let _join : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "join-wait")))
    let _cancel : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "task-cancel")))
    let _settled : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect "task-settled")))
    let held : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.effect slot)))
    if held == published then
      let _teardown : String := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO (rec.effect "teardown")))
      throw MiErr.teardownRefused
    else
      let _returned : String := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO (rec.effect "reap-return")))
      return ()
  await (callback reap)
  let _between : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (rec.effect "shared-between")))
  await (callback reap)
  let _host : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (rec.effect "host-done")))
  return ()

end MiInliningPair

open Lean Elab Command in
#eval show CommandElabM Unit from do
  for wanted in [
      `MiInliningPair.twoWrapperProbe.reapA.St,
      `MiInliningPair.twoWrapperProbe.reapA.step,
      `MiInliningPair.twoWrapperProbe.reapA.run,
      `MiInliningPair.twoWrapperProbe.reapB.St,
      `MiInliningPair.twoWrapperProbe.reapB.step,
      `MiInliningPair.twoWrapperProbe.reapB.run,
      `MiInliningPair.twoWrapperProbe.St,
      `MiInliningPair.twoWrapperProbe.step,
      `MiInliningPair.twoWrapperProbe.run,
      `MiInliningPair.sharedHelperProbe.reap.St,
      `MiInliningPair.sharedHelperProbe.reap.step,
      `MiInliningPair.sharedHelperProbe.reap.run,
      `MiInliningPair.sharedHelperProbe.St,
      `MiInliningPair.sharedHelperProbe.step,
      `MiInliningPair.sharedHelperProbe.run] do
    let s := wanted.toString
    let id := mkIdent wanted
    let resolved? ← try
        let n ← Lean.resolveGlobalConstNoOverload id
        pure (some n)
      catch _ => pure none
    match resolved? with
    | some n =>
        logInfo m!"mi-decl|name={s}|status=present"
        let stx ← `(#print $(mkIdent n))
        elabCommand stx
    | none =>
        logInfo m!"mi-decl|name={s}|status=absent"
EOF

  timeout "$build_watchdog_seconds" lake env lean "$probe" >"$out" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI5: the structural probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI5 Then: the structural probe module did not elaborate (exit $status)" \
      "$(tail -n 60 "$out")"
  fi
  dump="$(cat "$out")"

  if ! mi_family_blocks_absent "$dump" MiInliningPair.twoWrapperProbe reapA; then
    then_failed "MI5 Then: the Process.reap-shaped two-wrapper control's reapA callback must inline into its host with no callback St/.step/.run family" \
      "$(mi_inlined_failure_detail "$dump" MiInliningPair.twoWrapperProbe reapA)" \
      "generated declaration dump:" "$dump"
  fi
  if ! mi_family_blocks_absent "$dump" MiInliningPair.twoWrapperProbe reapB; then
    then_failed "MI5 Then: the Process.reap-shaped two-wrapper control's reapB callback must inline into its host with no callback St/.step/.run family" \
      "$(mi_inlined_failure_detail "$dump" MiInliningPair.twoWrapperProbe reapB)" \
      "generated declaration dump:" "$dump"
  fi
  if ! mi_family_blocks_present "$dump" MiInliningPair.sharedHelperProbe reap; then
    then_failed "MI5 Then: the shared-helper control's Process.reap-shaped reap callback must keep its St/.step/.run family" \
      "generated declaration dump:" "$dump"
  fi
  if ! mi_host_blocks_present "$dump" MiInliningPair.twoWrapperProbe; then
    then_failed "MI5 Then: the two-wrapper host St/step/run declarations must be present" \
      "generated declaration dump:" "$dump"
  fi
  if ! mi_host_blocks_present "$dump" MiInliningPair.sharedHelperProbe; then
    then_failed "MI5 Then: the shared-helper host St/step/run declarations must be present" \
      "generated declaration dump:" "$dump"
  fi
  local two_states="" shared_states=""
  two_states="$(mi_state_count "$dump" MiInliningPair.twoWrapperProbe || true)"
  shared_states="$(mi_state_count "$dump" MiInliningPair.sharedHelperProbe || true)"
  if [ -z "$two_states" ] || [ -z "$shared_states" ] || [ "$two_states" -le "$shared_states" ]; then
    then_failed "MI5 Then: the two-wrapper host St must carry more merged state constructors than the shared-helper host St" \
      "two-wrapper St constructors: ${two_states:-unparsed}" \
      "shared-helper St constructors: ${shared_states:-unparsed}" \
      "generated declaration dump:" "$dump"
  fi

  mi_pair_check two-wrapper-clean 12 "$clean"
  mi_pair_check two-wrapper-teardown 6 "$teardown"
  if grep -q 'step=host-done' "$tmp/MI5-two-wrapper-teardown-recorded.stdout"; then
    then_failed "MI5 Then: the two-wrapper teardown transcript contains a host-done arm" \
      "recorded transcript: $(cat "$tmp/MI5-two-wrapper-teardown-recorded.stdout")"
  fi
  if grep -q 'step=wrapper-a-done' "$tmp/MI5-two-wrapper-teardown-recorded.stdout"; then
    then_failed "MI5 Then: the two-wrapper teardown transcript contains a wrapper-a-done arm" \
      "recorded transcript: $(cat "$tmp/MI5-two-wrapper-teardown-recorded.stdout")"
  fi

  local shared_out="$tmp/mi5-shared.out" shared_err="$tmp/mi5-shared.err"
  status=0
  timeout "$watchdog_seconds" .lake/build/bin/controls --machine-inlining shared-helper --side compiled \
    >"$shared_out" 2>"$shared_err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI5: the shared-helper compiled invocation did not finish within ${watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI5 Then: controls --machine-inlining shared-helper --side compiled exited $status, expected 0" \
      "stdout: [$(cat "$shared_out")]" "stderr: [$(cat "$shared_err")]"
  fi
  if [ -s "$shared_err" ]; then
    then_failed "MI5 Then: controls --machine-inlining shared-helper --side compiled wrote to stderr" \
      "stderr: [$(cat "$shared_err")]"
  fi
  if ! mi_transcript_ok "$shared" "$shared_out"; then
    then_failed "MI5 Then: the shared-helper compiled transcript is not byte-equal to the expected 12-arm sequence" \
      "expected transcript:" "$(cat "$shared")" \
      "recorded transcript:" "$(cat "$shared_out")"
  fi

  mi_expect_usage_error shared-ref --machine-inlining shared-helper --side reference
  mi_expect_usage_error unknown-case --machine-inlining unknown-case --side compiled
  mi_expect_usage_error missing-args --machine-inlining

  printf 'MI5 ok: both two-wrapper callbacks inlined with no separate families and paired byte-identically with the reference CPS traces on the clean (12 arms) and teardown (6 arms, no host-done) paths; the shared-helper callback kept its family and ran its 12-arm compiled transcript; unsupported invocations exit 2 with stderr and empty stdout\n'
}

# --- MI3/MI4 shared helpers ------------------------------------------------

# mi_arrows <flattened-type> — split a flattened arrow type on top-level ` → ` only, one alternative per line.
mi_arrows() {
  printf '%s\n' "$1" | awk '{
    s = $0
    n = length(s)
    depth = 0
    start = 1
    i = 1
    while (i <= n) {
      c = substr(s, i, 1)
      if (c == "(") { depth = depth + 1; i = i + 1; continue }
      if (c == ")") { depth = depth - 1; i = i + 1; continue }
      if (depth == 0 && substr(s, i, 3) == " → ") {
        print substr(s, start, i - start)
        i = i + 3
        start = i
        continue
      }
      i = i + 1
    }
    print substr(s, start)
  }'
}

# mi_fields_equal <actual-newlines> <expected>... — true when the field list has exactly the expected entries.
mi_fields_equal() {
  local actual="$1"
  shift
  local -a want=("$@") got=()
  mapfile -t got <<<"$actual"
  [ "${#got[@]}" -eq "${#want[@]}" ] || return 1
  local i
  for i in "${!want[@]}"; do
    [ "${got[$i]}" = "${want[$i]}" ] || return 1
  done
  return 0
}

# mi_ctor_field_types <st-block> <constructor-name> — print the parsed field types of one constructor,
# one per line, excluding the constructor's result type.
mi_ctor_field_types() {
  local st_block="$1" ctor="$2" raw flat
  raw="$(printf '%s\n' "$st_block" | awk -v ctor="$ctor" '
    index($0, ctor " : ") == 1 { on = 1; print; next }
    on && $0 !~ /^ / { exit }
    on { print }
  ')"
  [ -n "$raw" ] || return 1
  flat="$(mi_flat "$raw")"
  case "$flat" in
    "$ctor : "*)
      flat="${flat#"$ctor : "}"
      ;;
    *) return 1 ;;
  esac
  local -a parts=()
  mapfile -t parts < <(mi_arrows "$flat")
  [ "${#parts[@]}" -ge 1 ] || return 1
  local i
  for ((i = 0; i < ${#parts[@]} - 1; i++)); do
    printf '%s\n' "${parts[$i]}"
  done
}

# mi_write_size_probe <file> <spec-lines> — write a scratch module importing the actual Control module
# whose meta env probe emits one deterministic `mi-size|...` record per (shape, arm, host) entry.
mi_write_size_probe() {
  local file="$1" specs="$2"
  cat >"$file" <<EOF
module
public import LeanIn
public import LeanIn.Test.Control
open Lean Elab Command in
#eval show CommandElabM Unit from do
  let env ← getEnv
  let specs : List (String × String × String) := [
$specs
  ]
  for (shape, arm, host) in specs do
    let mut decls : Nat := 0
    let mut states : Nat := 0
    let mut fields : Nat := 0
    let mut typeBytes : Nat := 0
    for (n, ci) in env.constants.toList do
      if (n.toString.splitOn host).length > 1 then
        decls := decls + 1
        typeBytes := typeBytes + (toString ci.type).toUTF8.size
        match ci with
        | .ctorInfo _ =>
            let rec countForalls (e : Expr) (acc : Nat) : Nat :=
              match e with
              | .forallE _ _ b _ => countForalls b (acc + 1)
              | _ => acc
            states := states + 1
            fields := fields + countForalls ci.type 0
        | _ => pure ()
    logInfo m!"mi-size|shape={shape}|arm={arm}|decls={decls}|states={states}|fields={fields}|typeBytes={typeBytes}"
EOF
}

# --- MI3 --------------------------------------------------------------------

mi3_probe_ok() {
  local file="$1"
  local -a raw=() recs=()
  local -A node_states=()
  local line rest kind decl node states i
  mapfile -t raw < <(grep -o 'async-inlining|.*' "$file" || true)
  for line in "${raw[@]}"; do
    case "$line" in
      'async-inlining|'*) rest="${line#async-inlining|}" ;;
      *) return 1 ;;
    esac
    decl="$(field decl "$rest" 2>/dev/null || true)"
    [ -n "$decl" ] || return 1
    case "$decl" in
      MiBound.overBoundHost | MiBound.underBoundHost | MiBound.defaultHost) recs+=("$rest") ;;
    esac
  done
  [ "${#recs[@]}" -eq 9 ] || return 1
  local -a want_decl=(MiBound.overBoundHost MiBound.overBoundHost MiBound.overBoundHost MiBound.underBoundHost MiBound.underBoundHost MiBound.underBoundHost MiBound.defaultHost MiBound.defaultHost MiBound.defaultHost)
  local -a want_kind=(graph node policy graph node policy graph node policy)
  for i in "${!recs[@]}"; do
    rest="${recs[$i]}"
    kind="$(field kind "$rest" 2>/dev/null || true)"
    decl="$(field decl "$rest" 2>/dev/null || true)"
    [ "$kind" = "${want_kind[$i]}" ] || return 1
    [ "$decl" = "${want_decl[$i]}" ] || return 1
    node="${decl}.work"
    case "$kind" in
      graph)
        record_is "$rest" kind decl unit roots nodes || return 1
        [ "$(field unit "$rest")" = callback-declaration ] || return 1
        [ "$(field roots "$rest")" = "-" ] || return 1
        [ "$(field nodes "$rest")" = 1 ] || return 1
        ;;
      node)
        record_is "$rest" kind decl node uses exported states captures || return 1
        [ "$(field node "$rest")" = "$node" ] || return 1
        [ "$(field uses "$rest")" = 1 ] || return 1
        [ "$(field exported "$rest")" = false ] || return 1
        states="$(field states "$rest" 2>/dev/null || true)"
        [ -n "$states" ] || return 1
        case "$states" in 0* | *[!0-9]*) return 1 ;; esac
        [ "$(field captures "$rest")" = "rec,push" ] || return 1
        node_states["$node"]="$states"
        ;;
      policy)
        record_is "$rest" kind decl node decision reason bound merge || return 1
        [ "$(field node "$rest")" = "$node" ] || return 1
        [ "$(field merge "$rest")" = "${node_states[$node]:-}" ] || return 1
        case "$i" in
          2)
            [ "$(field decision "$rest")" = keep ] || return 1
            [ "$(field reason "$rest")" = merge-bound-exceeded ] || return 1
            [ "$(field bound "$rest")" = 1 ] || return 1
            [ "${node_states[$node]:-0}" -gt 1 ] || return 1
            ;;
          5)
            [ "$(field decision "$rest")" = inline ] || return 1
            [ "$(field reason "$rest")" = single-use-local ] || return 1
            [ "$(field bound "$rest")" = 1 ] || return 1
            [ "${node_states[$node]:-}" = 1 ] || return 1
            ;;
          8)
            [ "$(field decision "$rest")" = inline ] || return 1
            [ "$(field reason "$rest")" = single-use-local ] || return 1
            [ "$(field bound "$rest")" = unbounded ] || return 1
            [ "${node_states[$node]:-0}" -gt 1 ] || return 1
            ;;
        esac
        ;;
      *) return 1 ;;
    esac
  done
  local dump
  dump="$(cat "$file")"
  mi_family_blocks_present "$dump" MiBound.overBoundHost work || return 1
  mi_family_blocks_absent "$dump" MiBound.underBoundHost work || return 1
  mi_family_blocks_absent "$dump" MiBound.defaultHost work || return 1
  mi_host_blocks_present "$dump" MiBound.overBoundHost || return 1
  mi_host_blocks_present "$dump" MiBound.underBoundHost || return 1
  mi_host_blocks_present "$dump" MiBound.defaultHost || return 1
  return 0
}

mi3_size_ok() {
  local file="$1"
  local -a lines=()
  local -A d=() s=() f=()
  local i rest shape arm k val
  mapfile -t lines < <(grep -o 'mi-size|.*' "$file" || true)
  [ "${#lines[@]}" -eq 8 ] || return 1
  local -a want_shape=(two-wrapper two-wrapper merge-small merge-small merge-medium merge-medium merge-large merge-large)
  local -a want_arm=(inline kept inline bound inline bound inline bound)
  for i in "${!lines[@]}"; do
    case "${lines[$i]}" in
      'mi-size|'*) rest="${lines[$i]#mi-size|}" ;;
      *) return 1 ;;
    esac
    record_is "$rest" shape arm decls states fields typeBytes || return 1
    shape="$(field shape "$rest")"
    arm="$(field arm "$rest")"
    [ "$shape" = "${want_shape[$i]}" ] || return 1
    [ "$arm" = "${want_arm[$i]}" ] || return 1
    for k in decls states fields typeBytes; do
      val="$(field "$k" "$rest")"
      case "$val" in 0* | *[!0-9]*) return 1 ;; esac
    done
    d["$shape:$arm"]="$(field decls "$rest")"
    s["$shape:$arm"]="$(field states "$rest")"
    f["$shape:$arm"]="$(field fields "$rest")"
  done
  local shape a b
  for shape in two-wrapper merge-small merge-medium merge-large; do
    case "$shape" in
      two-wrapper) a=inline; b=kept ;;
      *) a=inline; b=bound ;;
    esac
    [ "${d[$shape:$a]}" -lt "${d[$shape:$b]}" ] || return 1
    [ "${s[$shape:$a]}" -lt "${s[$shape:$b]}" ] || return 1
    [ "${f[$shape:$a]}" -lt "${f[$shape:$b]}" ] || return 1
  done
  return 0
}

mi3_detector_controls() {
  local template="$tmp/mi3.template" canonical="$tmp/mi3.dump" near="$tmp/mi3-near.dump"
  local size_canonical="$tmp/mi3-size.dump" size_near="$tmp/mi3-size-near.dump"

  cat >"$template" <<'EOF'
async-inlining|kind=graph|decl=MiBound.overBoundHost|unit=callback-declaration|roots=-|nodes=1
async-inlining|kind=node|decl=MiBound.overBoundHost|node=MiBound.overBoundHost.work|uses=1|exported=false|states=2|captures=rec,push
async-inlining|kind=policy|decl=MiBound.overBoundHost|node=MiBound.overBoundHost.work|decision=keep|reason=merge-bound-exceeded|bound=1|merge=2
async-inlining|kind=graph|decl=MiBound.underBoundHost|unit=callback-declaration|roots=-|nodes=1
async-inlining|kind=node|decl=MiBound.underBoundHost|node=MiBound.underBoundHost.work|uses=1|exported=false|states=1|captures=rec,push
async-inlining|kind=policy|decl=MiBound.underBoundHost|node=MiBound.underBoundHost.work|decision=inline|reason=single-use-local|bound=1|merge=1
async-inlining|kind=graph|decl=MiBound.defaultHost|unit=callback-declaration|roots=-|nodes=1
async-inlining|kind=node|decl=MiBound.defaultHost|node=MiBound.defaultHost.work|uses=1|exported=false|states=2|captures=rec,push
async-inlining|kind=policy|decl=MiBound.defaultHost|node=MiBound.defaultHost.work|decision=inline|reason=single-use-local|bound=unbounded|merge=2
mi-decl|name=MiBound.overBoundHost.work.St|status=present
mi-decl|name=MiBound.overBoundHost.work.@STEP@|status=present
mi-decl|name=MiBound.overBoundHost.work.run|status=present
private inductive MiBound.overBoundHost.work.St : Type
number of parameters: 0
constructors:
MiBound.overBoundHost.work.St.s0 : String → MiBound.overBoundHost.work.St
private def MiBound.overBoundHost.work.@STEP@ : Unit → MiBound.overBoundHost.work.St → IO Unit :=
fun c x => x
private def MiBound.overBoundHost.work.run : Unit → IO Unit :=
fun c => MiBound.overBoundHost.work.@STEP@ c (MiBound.overBoundHost.work.St.s0 "x")
mi-decl|name=MiBound.underBoundHost.work.St|status=absent
mi-decl|name=MiBound.underBoundHost.work.@STEP@|status=absent
mi-decl|name=MiBound.underBoundHost.work.run|status=absent
mi-decl|name=MiBound.defaultHost.work.St|status=absent
mi-decl|name=MiBound.defaultHost.work.@STEP@|status=absent
mi-decl|name=MiBound.defaultHost.work.run|status=absent
private inductive MiBound.overBoundHost.St : Type
number of parameters: 0
constructors:
MiBound.overBoundHost.St.s0 : String → MiBound.overBoundHost.St
private def MiBound.overBoundHost.@STEP@ : Unit → MiBound.overBoundHost.St → IO Unit :=
fun c x => x
private def MiBound.overBoundHost.run : Unit → IO Unit :=
fun c => MiBound.overBoundHost.@STEP@ c (MiBound.overBoundHost.St.s0 "x")
private inductive MiBound.underBoundHost.St : Type
number of parameters: 0
constructors:
MiBound.underBoundHost.St.s0 : String → MiBound.underBoundHost.St
private def MiBound.underBoundHost.@STEP@ : Unit → MiBound.underBoundHost.St → IO Unit :=
fun c x => x
private def MiBound.underBoundHost.run : Unit → IO Unit :=
fun c => MiBound.underBoundHost.@STEP@ c (MiBound.underBoundHost.St.s0 "x")
private inductive MiBound.defaultHost.St : Type
number of parameters: 0
constructors:
MiBound.defaultHost.St.s0 : String → MiBound.defaultHost.St
private def MiBound.defaultHost.@STEP@ : Unit → MiBound.defaultHost.St → IO Unit :=
fun c x => x
private def MiBound.defaultHost.run : Unit → IO Unit :=
fun c => MiBound.defaultHost.@STEP@ c (MiBound.defaultHost.St.s0 "x")
EOF
  sed 's/@STEP@/step/g' "$template" >"$canonical"
  mi3_probe_ok "$canonical" ||
    setup_error "MI3: the probe detector rejected a well-formed canonical dump" \
      "the detector's own control, not the MI3 Then"

  sed 's/MiBound.defaultHost.work|decision=inline|reason=single-use-local|bound=unbounded/MiBound.defaultHost.work|decision=inline|reason=single-use-local|bound=1/' \
    "$canonical" >"$near"
  if mi3_probe_ok "$near"; then
    setup_error "MI3: the probe detector accepted a swapped default bound value" \
      "the detector's own control, not the MI3 Then"
  fi
  sed 's/MiBound.underBoundHost.work|decision=inline/MiBound.underBoundHost.work|decision=keep/' "$canonical" >"$near"
  if mi3_probe_ok "$near"; then
    setup_error "MI3: the probe detector accepted a wrong decision on the under-bound host" \
      "the detector's own control, not the MI3 Then"
  fi
  sed 's/MiBound.overBoundHost.work|decision=keep|reason=merge-bound-exceeded|bound=1|merge=2/MiBound.overBoundHost.work|decision=keep|reason=merge-bound-exceeded|bound=1|merge=3/' \
    "$canonical" >"$near"
  if mi3_probe_ok "$near"; then
    setup_error "MI3: the probe detector accepted a policy merge differing from its node states" \
      "the detector's own control, not the MI3 Then"
  fi
  sed 's/name=MiBound.underBoundHost.work.St|status=absent/name=MiBound.underBoundHost.work.St|status=present/' \
    "$canonical" >"$near"
  if mi3_probe_ok "$near"; then
    setup_error "MI3: the probe detector accepted a callback family present for an inlined arm" \
      "the detector's own control, not the MI3 Then"
  fi
  sed 's/name=MiBound.overBoundHost.work.St|status=present/name=MiBound.overBoundHost.work.St|status=absent/' \
    "$canonical" >"$near"
  if mi3_probe_ok "$near"; then
    setup_error "MI3: the probe detector accepted a callback family absent for a kept arm" \
      "the detector's own control, not the MI3 Then"
  fi
  sed 's/MiBound\./MiScratch./g' "$canonical" >"$near"
  if mi3_probe_ok "$near"; then
    setup_error "MI3: the probe detector accepted a substituted scratch report" \
      "the detector's own control, not the MI3 Then"
  fi

  cat >"$size_canonical" <<'EOF'
mi-size|shape=two-wrapper|arm=inline|decls=18|states=16|fields=116|typeBytes=19046
mi-size|shape=two-wrapper|arm=kept|decls=24|states=18|fields=130|typeBytes=18878
mi-size|shape=merge-small|arm=inline|decls=6|states=4|fields=15|typeBytes=2462
mi-size|shape=merge-small|arm=bound|decls=9|states=5|fields=19|typeBytes=2917
mi-size|shape=merge-medium|arm=inline|decls=10|states=8|fields=31|typeBytes=5096
mi-size|shape=merge-medium|arm=bound|decls=13|states=9|fields=35|typeBytes=5383
mi-size|shape=merge-large|arm=inline|decls=18|states=16|fields=63|typeBytes=11318
mi-size|shape=merge-large|arm=bound|decls=21|states=17|fields=67|typeBytes=11097
EOF
  mi3_size_ok "$size_canonical" ||
    setup_error "MI3: the size detector rejected well-formed canonical size records" \
      "the detector's own control, not the MI3 Then"
  sed 's/arm=inline|decls=18|states=16|fields=116|typeBytes=19046/arm=inline|decls=24|states=16|fields=116|typeBytes=19046/' \
    "$size_canonical" >"$size_near"
  if mi3_size_ok "$size_near"; then
    setup_error "MI3: the size detector accepted a non-strict declaration count" \
      "the detector's own control, not the MI3 Then"
  fi
  sed 's/shape=merge-small|arm=inline|decls=6|states=4|fields=15/shape=merge-small|arm=inline|decls=6|states=5|fields=15/' \
    "$size_canonical" >"$size_near"
  if mi3_size_ok "$size_near"; then
    setup_error "MI3: the size detector accepted a non-strict state count" \
      "the detector's own control, not the MI3 Then"
  fi
  sed 's/shape=merge-large|arm=inline|decls=18|states=16|fields=63/shape=merge-large|arm=inline|decls=18|states=16|fields=67/' \
    "$size_canonical" >"$size_near"
  if mi3_size_ok "$size_near"; then
    setup_error "MI3: the size detector accepted a non-strict field count" \
      "the detector's own control, not the MI3 Then"
  fi
  sed -e '1s/arm=inline/arm=TMP/' -e '2s/arm=kept/arm=inline/' -e '1s/arm=TMP/arm=kept/' \
    "$size_canonical" >"$size_near"
  if mi3_size_ok "$size_near"; then
    setup_error "MI3: the size detector accepted swapped inline/kept arm names" \
      "the detector's own control, not the MI3 Then"
  fi
  sed 's/typeBytes=19046/typeBytes=notanumber/' "$size_canonical" >"$size_near"
  if mi3_size_ok "$size_near"; then
    setup_error "MI3: the size detector accepted a nonnumeric typeBytes field" \
      "the detector's own control, not the MI3 Then"
  fi
  sed '1d' "$size_canonical" >"$size_near"
  if mi3_size_ok "$size_near"; then
    setup_error "MI3: the size detector accepted a missing size record" \
      "the detector's own control, not the MI3 Then"
  fi
  printf 'MI3 control: the probe detector accepted the canonical report/declaration dump and rejected swapped bound values, a wrong decision, a policy merge mismatch, a family present for an inlined arm, a family absent for a kept arm and a substituted report; the size detector accepted canonical records and rejected non-strict declaration/state/field counts, swapped arms, a nonnumeric typeBytes field and a missing record\n'
}

check_mi3() {
  local probe="$tmp/mi3-probe.lean" out="$tmp/mi3.out"
  local size_probe="$tmp/mi3-size.lean" size_out="$tmp/mi3-size.out" status=0
  mi3_detector_controls
  build_controls MI3

  cat >"$probe" <<'EOF'
module

public import LeanIn
public import LeanIn.Async

open LeanIn

namespace MiBound

public section

inductive MiErr where
  | refused

instance : LeanIn.Runtime.IntoRaise MiErr where
  ofIOError _ := .refused

instance : LeanIn.Runtime.OutOfRaise MiErr where
  toIOError
    | .refused => .userError "MiErr.refused"

structure Recorder where
  label : String

def Recorder.note (_ : Recorder) (_ : String) : IO Unit := pure ()

end

set_option LeanIn.Async.mergeBound 1 in
set_option LeanIn.Async.reportInlining true in
private async def overBoundHost (c : Unit) (rec : Recorder)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises MiErr := do
  let _u := c
  callback work : Unit := do
    let _a : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "first")))
    let _b : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "second")))
    return ()
  await (callback work)
  return ()

set_option LeanIn.Async.mergeBound 1 in
set_option LeanIn.Async.reportInlining true in
private async def underBoundHost (c : Unit) (rec : Recorder)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises MiErr := do
  let _u := c
  callback work : Unit := do
    let _a : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "only")))
    return ()
  await (callback work)
  return ()

set_option LeanIn.Async.reportInlining true in
private async def defaultHost (c : Unit) (rec : Recorder)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises MiErr := do
  let _u := c
  callback work : Unit := do
    let _a : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "one")))
    let _b : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "two")))
    return ()
  await (callback work)
  return ()

end MiBound

open Lean Elab Command in
#eval show CommandElabM Unit from do
  for wanted in [
      `MiBound.overBoundHost.work.St,
      `MiBound.overBoundHost.work.step,
      `MiBound.overBoundHost.work.run,
      `MiBound.overBoundHost.St,
      `MiBound.overBoundHost.step,
      `MiBound.overBoundHost.run,
      `MiBound.underBoundHost.work.St,
      `MiBound.underBoundHost.work.step,
      `MiBound.underBoundHost.work.run,
      `MiBound.underBoundHost.St,
      `MiBound.underBoundHost.step,
      `MiBound.underBoundHost.run,
      `MiBound.defaultHost.work.St,
      `MiBound.defaultHost.work.step,
      `MiBound.defaultHost.work.run,
      `MiBound.defaultHost.St,
      `MiBound.defaultHost.step,
      `MiBound.defaultHost.run] do
    let s := wanted.toString
    let id := mkIdent wanted
    let resolved? ← try
        let n ← Lean.resolveGlobalConstNoOverload id
        pure (some n)
      catch _ => pure none
    match resolved? with
    | some n =>
        logInfo m!"mi-decl|name={s}|status=present"
        let stx ← `(#print $(mkIdent n))
        elabCommand stx
    | none =>
        logInfo m!"mi-decl|name={s}|status=absent"
EOF

  timeout "$build_watchdog_seconds" lake env lean "$probe" >"$out" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI3: the merge-bound probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI3 Then: the LeanIn.Async.mergeBound option and async-inlining report lines are absent at this revision (probe elaboration exited $status)" \
      "probe errors:" "$(grep -E 'error|Unknown option' "$out" | head -20 || true)" \
      "$(tail -n 20 "$out")"
  fi
  if [ "$(grep -c '^.*async-inlining|' "$out" || true)" -eq 0 ]; then
    then_failed "MI3 Then: the merge-bound probe elaborated but emitted zero async-inlining| report lines" \
      "$(tail -n 60 "$out")"
  fi
  if ! mi3_probe_ok "$out"; then
    then_failed "MI3 Then: the report and generated declarations do not bind default bound=unbounded inline, bound=1 over-bound keep merge-bound-exceeded and bound=1 under-bound inline single-use-local with matching merge states" \
      "report lines:" "$(grep -o 'async-inlining|.*' "$out" || true)" \
      "declaration status lines:" "$(grep '^mi-decl|' "$out" || true)"
  fi

  mi_write_size_probe "$size_probe" '    ("two-wrapper", "inline", "miTwoWrapperHost"),
    ("two-wrapper", "kept", "miTwoWrapperKeptHost"),
    ("merge-small", "inline", "miSweepSmallInlineHost"),
    ("merge-small", "bound", "miSweepSmallBoundHost"),
    ("merge-medium", "inline", "miSweepMediumInlineHost"),
    ("merge-medium", "bound", "miSweepMediumBoundHost"),
    ("merge-large", "inline", "miSweepLargeInlineHost"),
    ("merge-large", "bound", "miSweepLargeBoundHost")'
  status=0
  timeout "$build_watchdog_seconds" lake env lean "$size_probe" >"$size_out" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI3: the generated-size probe did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI3 Then: the generated-size probe did not elaborate (exit $status)" \
      "$(tail -n 60 "$size_out")"
  fi
  if ! mi3_size_ok "$size_out"; then
    then_failed "MI3 Then: the mi-size records do not pair every inline arm with strictly fewer declarations, states and fields than its kept/bound arm" \
      "$(grep -o 'mi-size|.*' "$size_out" || true)"
  fi
  printf 'MI3 ok: default bound is unbounded and inlines; mergeBound 1 keeps the over-bound multi-suspension callback with merge-bound-exceeded and inlines the one-state callback; all four inline arms have strictly fewer declarations, states and fields than their kept/bound arms\n'
  grep -o 'mi-size|.*' "$size_out" || true
}

# --- MI4 --------------------------------------------------------------------

mi4_dump_ok() {
  local file="$1" dump="" st_block s0 s1
  dump="$(cat "$file")"
  local -a base_fields=("Array Nat" "(LeanIn.Task.Item → BaseIO Unit)" "IO.Ref Nat" "(Unit → IO Unit)" "(LeanIn.Test.McSessionError → IO Unit)" "LeanIn.Async.AbortDestination")
  local -a small_fields=("Nat" "(LeanIn.Task.Item → BaseIO Unit)" "IO.Ref Nat" "(Unit → IO Unit)" "(LeanIn.Test.McSessionError → IO Unit)" "LeanIn.Async.AbortDestination")
  local -a pruned_s1_fields=("(LeanIn.Task.Item → BaseIO Unit)" "IO.Ref Nat" "(Unit → IO Unit)" "(LeanIn.Test.McSessionError → IO Unit)" "LeanIn.Async.AbortDestination")
  local -a recurse_s1_fields=("Array Nat" "(LeanIn.Task.Item → BaseIO Unit)" "IO.Ref Nat" "(Unit → IO Unit)" "(LeanIn.Test.McSessionError → IO Unit)" "LeanIn.Async.AbortDestination" "Nat")

  st_block="$(mi_cb_st_block "$dump" LeanIn.Test.miCaptureHost work)"
  [ -n "$st_block" ] || return 1
  s0="$(mi_ctor_field_types "$st_block" LeanIn.Test.miCaptureHost.work.St.s0 || true)"
  s1="$(mi_ctor_field_types "$st_block" LeanIn.Test.miCaptureHost.work.St.s1 || true)"
  mi_fields_equal "$s0" "${base_fields[@]}" || return 1
  mi_fields_equal "$s1" "${base_fields[@]}" || return 1

  st_block="$(mi_cb_st_block "$dump" LeanIn.Test.miCaptureSmallHost work)"
  [ -n "$st_block" ] || return 1
  s0="$(mi_ctor_field_types "$st_block" LeanIn.Test.miCaptureSmallHost.work.St.s0 || true)"
  s1="$(mi_ctor_field_types "$st_block" LeanIn.Test.miCaptureSmallHost.work.St.s1 || true)"
  mi_fields_equal "$s0" "${small_fields[@]}" || return 1
  mi_fields_equal "$s1" "${small_fields[@]}" || return 1

  st_block="$(mi_cb_st_block "$dump" LeanIn.Test.miCapturePrunedHost work)"
  [ -n "$st_block" ] || return 1
  s0="$(mi_ctor_field_types "$st_block" LeanIn.Test.miCapturePrunedHost.work.St.s0 || true)"
  s1="$(mi_ctor_field_types "$st_block" LeanIn.Test.miCapturePrunedHost.work.St.s1 || true)"
  mi_fields_equal "$s0" "${base_fields[@]}" || return 1
  mi_fields_equal "$s1" "${pruned_s1_fields[@]}" || return 1

  st_block="$(mi_cb_st_block "$dump" LeanIn.Test.miCaptureRecurseHost poll)"
  [ -n "$st_block" ] || return 1
  s0="$(mi_ctor_field_types "$st_block" LeanIn.Test.miCaptureRecurseHost.poll.St.s0 || true)"
  s1="$(mi_ctor_field_types "$st_block" LeanIn.Test.miCaptureRecurseHost.poll.St.s1 || true)"
  mi_fields_equal "$s0" "${base_fields[@]}" || return 1
  mi_fields_equal "$s1" "${recurse_s1_fields[@]}" || return 1
  return 0
}

mi4_size_ok() {
  local file="$1"
  local -a lines=()
  local -A d=() s=() f=()
  local i rest shape arm k val
  mapfile -t lines < <(grep -o 'mi-size|.*' "$file" || true)
  [ "${#lines[@]}" -eq 4 ] || return 1
  local -a want_arm=(retained small pruned recurse)
  for i in "${!lines[@]}"; do
    case "${lines[$i]}" in
      'mi-size|'*) rest="${lines[$i]#mi-size|}" ;;
      *) return 1 ;;
    esac
    record_is "$rest" shape arm decls states fields typeBytes || return 1
    [ "$(field shape "$rest")" = capture ] || return 1
    arm="$(field arm "$rest")"
    [ "$arm" = "${want_arm[$i]}" ] || return 1
    for k in decls states fields typeBytes; do
      val="$(field "$k" "$rest")"
      case "$val" in 0* | *[!0-9]*) return 1 ;; esac
    done
    d["$arm"]="$(field decls "$rest")"
    s["$arm"]="$(field states "$rest")"
    f["$arm"]="$(field fields "$rest")"
  done
  [ "${d[retained]}" = "${d[small]}" ] && [ "${d[retained]}" = "${d[pruned]}" ] && [ "${d[retained]}" = "${d[recurse]}" ] || return 1
  [ "${s[retained]}" = "${s[small]}" ] && [ "${s[retained]}" = "${s[pruned]}" ] && [ "${s[retained]}" = "${s[recurse]}" ] || return 1
  [ "${f[small]}" = "${f[retained]}" ] || return 1
  [ "${f[retained]}" = "$((${f[pruned]} + 1))" ] || return 1
  [ "${f[recurse]}" = "$((${f[retained]} + 1))" ] || return 1
  return 0
}

mi4_capture_ok() {
  local file="$1"
  local -a lines=()
  local i rest
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 4 ] || return 1
  local -a want_case=(capture-retained capture-small capture-pruned capture-recurse)
  local -a want_arm=(retained small pruned recurse)
  local -a want_steps=(1025 5 1025 1025)
  for i in "${!lines[@]}"; do
    case "${lines[$i]}" in
      'mcinlining-capture|'*) rest="${lines[$i]#mcinlining-capture|}" ;;
      *) return 1 ;;
    esac
    record_is "$rest" case arm steps outcome || return 1
    [ "$(field case "$rest")" = "${want_case[$i]}" ] || return 1
    [ "$(field arm "$rest")" = "${want_arm[$i]}" ] || return 1
    [ "$(field steps "$rest")" = "${want_steps[$i]}" ] || return 1
    [ "$(field outcome "$rest")" = ok ] || return 1
  done
  return 0
}

mi4_detector_controls() {
  local canonical="$tmp/mi4-dump.dump" near="$tmp/mi4-dump-near.dump"
  local size_canonical="$tmp/mi4-size.dump" size_near="$tmp/mi4-size-near.dump"
  local cap_canonical="$tmp/mi4-capture.dump" cap_near="$tmp/mi4-capture-near.dump"
  local cap_base="Array Nat → (LeanIn.Task.Item → BaseIO Unit) → IO.Ref Nat → (Unit → IO Unit) → (LeanIn.Test.McSessionError → IO Unit) → LeanIn.Async.AbortDestination → "
  local small_base="Nat → (LeanIn.Task.Item → BaseIO Unit) → IO.Ref Nat → (Unit → IO Unit) → (LeanIn.Test.McSessionError → IO Unit) → LeanIn.Async.AbortDestination → "

  cat >"$canonical" <<EOF
inductive LeanIn.Test.miCaptureHost.work.St : Type
number of parameters: 0
constructors:
LeanIn.Test.miCaptureHost.work.St.s1 : ${cap_base}LeanIn.Test.miCaptureHost.work.St
LeanIn.Test.miCaptureHost.work.St.s0 : ${cap_base}LeanIn.Test.miCaptureHost.work.St
inductive LeanIn.Test.miCaptureSmallHost.work.St : Type
number of parameters: 0
constructors:
LeanIn.Test.miCaptureSmallHost.work.St.s1 : ${small_base}LeanIn.Test.miCaptureSmallHost.work.St
LeanIn.Test.miCaptureSmallHost.work.St.s0 : ${small_base}LeanIn.Test.miCaptureSmallHost.work.St
inductive LeanIn.Test.miCapturePrunedHost.work.St : Type
number of parameters: 0
constructors:
LeanIn.Test.miCapturePrunedHost.work.St.s1 : (LeanIn.Task.Item → BaseIO Unit) → IO.Ref Nat → (Unit → IO Unit) → (LeanIn.Test.McSessionError → IO Unit) → LeanIn.Async.AbortDestination → LeanIn.Test.miCapturePrunedHost.work.St
LeanIn.Test.miCapturePrunedHost.work.St.s0 : ${cap_base}LeanIn.Test.miCapturePrunedHost.work.St
inductive LeanIn.Test.miCaptureRecurseHost.poll.St : Type
number of parameters: 0
constructors:
LeanIn.Test.miCaptureRecurseHost.poll.St.s1 : ${cap_base}Nat → LeanIn.Test.miCaptureRecurseHost.poll.St
LeanIn.Test.miCaptureRecurseHost.poll.St.s0 : ${cap_base}LeanIn.Test.miCaptureRecurseHost.poll.St
EOF
  mi4_dump_ok "$canonical" ||
    setup_error "MI4: the state-dump detector rejected a well-formed canonical dump" \
      "the detector's own control, not the MI4 Then"
  sed 's/LeanIn.Test.miCaptureHost.work.St.s0 : Array Nat →/LeanIn.Test.miCaptureHost.work.St.s0 : Bool →/' \
    "$canonical" >"$near"
  if mi4_dump_ok "$near"; then
    setup_error "MI4: the state-dump detector accepted a default host state 0 missing Array Nat" \
      "the detector's own control, not the MI4 Then"
  fi
  sed 's/LeanIn.Test.miCaptureHost.work.St.s1 : Array Nat →/LeanIn.Test.miCaptureHost.work.St.s1 : Bool →/' \
    "$canonical" >"$near"
  if mi4_dump_ok "$near"; then
    setup_error "MI4: the state-dump detector accepted a default host state 1 missing Array Nat" \
      "the detector's own control, not the MI4 Then"
  fi
  sed 's/LeanIn.Test.miCapturePrunedHost.work.St.s1 : (LeanIn.Task.Item/LeanIn.Test.miCapturePrunedHost.work.St.s1 : Array Nat → (LeanIn.Task.Item/' \
    "$canonical" >"$near"
  if mi4_dump_ok "$near"; then
    setup_error "MI4: the state-dump detector accepted a pruned host state 1 still carrying Array Nat" \
      "the detector's own control, not the MI4 Then"
  fi
  sed 's/LeanIn.Test.miCaptureRecurseHost.poll.St.s1 : Array Nat →/LeanIn.Test.miCaptureRecurseHost.poll.St.s1 : Bool →/' \
    "$canonical" >"$near"
  if mi4_dump_ok "$near"; then
    setup_error "MI4: the state-dump detector accepted a recursion control state 1 dropping Array Nat" \
      "the detector's own control, not the MI4 Then"
  fi

  cat >"$size_canonical" <<'EOF'
mi-size|shape=capture|arm=retained|decls=48|states=3|fields=17|typeBytes=19771
mi-size|shape=capture|arm=small|decls=48|states=3|fields=17|typeBytes=19700
mi-size|shape=capture|arm=pruned|decls=48|states=3|fields=16|typeBytes=19833
mi-size|shape=capture|arm=recurse|decls=48|states=3|fields=18|typeBytes=20700
EOF
  mi4_size_ok "$size_canonical" ||
    setup_error "MI4: the capture size detector rejected well-formed canonical size records" \
      "the detector's own control, not the MI4 Then"
  sed 's/arm=pruned|decls=48|states=3|fields=16/arm=pruned|decls=48|states=3|fields=17/' "$size_canonical" >"$size_near"
  if mi4_size_ok "$size_near"; then
    setup_error "MI4: the capture size detector accepted retained and pruned with equal field counts" \
      "the detector's own control, not the MI4 Then"
  fi
  sed 's/arm=pruned|decls=48|states=3|fields=16/arm=pruned|decls=48|states=3|fields=18/' "$size_canonical" >"$size_near"
  if mi4_size_ok "$size_near"; then
    setup_error "MI4: the capture size detector accepted a pruned field count greater than retained" \
      "the detector's own control, not the MI4 Then"
  fi
  sed -e '1s/arm=retained/arm=TMP/' -e '3s/arm=pruned/arm=retained/' -e '1s/arm=TMP/arm=pruned/' \
    "$size_canonical" >"$size_near"
  if mi4_size_ok "$size_near"; then
    setup_error "MI4: the capture size detector accepted swapped retained/pruned arms" \
      "the detector's own control, not the MI4 Then"
  fi
  sed '3d' "$size_canonical" >"$size_near"
  if mi4_size_ok "$size_near"; then
    setup_error "MI4: the capture size detector accepted a missing pruned record" \
      "the detector's own control, not the MI4 Then"
  fi

  cat >"$cap_canonical" <<'EOF'
mcinlining-capture|case=capture-retained|arm=retained|steps=1025|outcome=ok
mcinlining-capture|case=capture-small|arm=small|steps=5|outcome=ok
mcinlining-capture|case=capture-pruned|arm=pruned|steps=1025|outcome=ok
mcinlining-capture|case=capture-recurse|arm=recurse|steps=1025|outcome=ok
EOF
  mi4_capture_ok "$cap_canonical" ||
    setup_error "MI4: the capture-record detector rejected canonical capture records" \
      "the detector's own control, not the MI4 Then"
  sed 's/steps=5|/steps=6|/' "$cap_canonical" >"$cap_near"
  if mi4_capture_ok "$cap_near"; then
    setup_error "MI4: the capture-record detector accepted a wrong small step count" \
      "the detector's own control, not the MI4 Then"
  fi
  sed 's/case=capture-pruned|arm=pruned/case=capture-pruned|arm=retained/' "$cap_canonical" >"$cap_near"
  if mi4_capture_ok "$cap_near"; then
    setup_error "MI4: the capture-record detector accepted a swapped capture arm" \
      "the detector's own control, not the MI4 Then"
  fi
  sed 's/outcome=ok/outcome=failed/' "$cap_canonical" >"$cap_near"
  if mi4_capture_ok "$cap_near"; then
    setup_error "MI4: the capture-record detector accepted a non-ok outcome" \
      "the detector's own control, not the MI4 Then"
  fi
  sed '1d' "$cap_canonical" >"$cap_near"
  if mi4_capture_ok "$cap_near"; then
    setup_error "MI4: the capture-record detector accepted a missing capture record" \
      "the detector's own control, not the MI4 Then"
  fi
  sed '1p' "$cap_canonical" >"$cap_near"
  if mi4_capture_ok "$cap_near"; then
    setup_error "MI4: the capture-record detector accepted a duplicated capture record" \
      "the detector's own control, not the MI4 Then"
  fi
  printf 'MI4 control: the state-dump detector accepted the canonical dump and rejected missing Array Nat in default state 0/1, Array Nat retained in pruned state 1 and a recursion state dropping Array Nat; the size detector accepted canonical records and rejected equal/greater pruned fields, swapped arms and a missing record; the capture-record detector accepted the canonical records and rejected wrong steps, swapped arms, a bad outcome, a missing record and a duplicated record\n'
}

check_mi4() {
  local probe="$tmp/mi4-dump.lean" dump_out="$tmp/mi4-dump.out"
  local size_probe="$tmp/mi4-size.lean" size_out="$tmp/mi4-size.out"
  local cap_out="$tmp/mi4-capture.out" cap_err="$tmp/mi4-capture.err" status=0
  mi4_detector_controls
  build_controls MI4

  cat >"$probe" <<'EOF'
module

public import LeanIn
public import LeanIn.Test.Control

set_option LeanIn.Async.pruneDeadCaptures true in
private def miPruneOptionProbe : Nat := 1

#print LeanIn.Test.miCaptureHost.work.St
#print LeanIn.Test.miCaptureSmallHost.work.St
#print LeanIn.Test.miCapturePrunedHost.work.St
#print LeanIn.Test.miCaptureRecurseHost.poll.St
EOF
  timeout "$build_watchdog_seconds" lake env lean "$probe" >"$dump_out" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI4: the capture state-dump elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI4 Then: the LeanIn.Async.pruneDeadCaptures option and capture-lifetime state dumps are absent at this revision (probe elaboration exited $status)" \
      "probe errors:" "$(grep -E 'error|Unknown option' "$dump_out" | head -20 || true)" \
      "$(tail -n 20 "$dump_out")"
  fi
  if ! mi4_dump_ok "$dump_out"; then
    then_failed "MI4 Then: the capture state dumps do not bind retained s0/s1 Array Nat, scalar small shape, pruned s1 dropping Array Nat with s0 retaining it, and recursion s1 retaining Array Nat and Nat" \
      "$(cat "$dump_out")"
  fi

  mi_write_size_probe "$size_probe" '    ("capture", "retained", "miCaptureHost"),
    ("capture", "small", "miCaptureSmallHost"),
    ("capture", "pruned", "miCapturePrunedHost"),
    ("capture", "recurse", "miCaptureRecurseHost")'
  status=0
  timeout "$build_watchdog_seconds" lake env lean "$size_probe" >"$size_out" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI4: the capture generated-size probe did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI4 Then: the capture generated-size probe did not elaborate (exit $status)" \
      "$(tail -n 60 "$size_out")"
  fi
  if ! mi4_size_ok "$size_out"; then
    then_failed "MI4 Then: the capture mi-size records do not bind retained and pruned differing by exactly one field with the recursion control retaining its extra state field" \
      "$(grep -o 'mi-size|.*' "$size_out" || true)"
  fi

  status=0
  timeout "$watchdog_seconds" .lake/build/bin/controls --machine-inlining capture \
    >"$cap_out" 2>"$cap_err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "MI4: controls --machine-inlining capture did not finish within ${watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "MI4 Then: controls --machine-inlining capture exited $status, expected 0" \
      "stdout: [$(cat "$cap_out")]" "stderr: [$(cat "$cap_err")]"
  fi
  if [ -s "$cap_err" ]; then
    then_failed "MI4 Then: controls --machine-inlining capture wrote to stderr" \
      "stderr: [$(cat "$cap_err")]"
  fi
  if ! mi4_capture_ok "$cap_out"; then
    then_failed "MI4 Then: controls --machine-inlining capture output does not bind retained/small/pruned/recurse steps 1025/5/1025/1025 with outcome=ok" \
      "stdout: [$(cat "$cap_out")]"
  fi
  printf 'MI4 ok: default retains Array Nat in callback s1, small is scalar Nat, opt-in pruning drops Array Nat from s1 while s0 retains it, and the recursion control retains Array Nat plus Nat in s1; retained and pruned sizes differ by one field; capture steps are 1025/5/1025/1025 with outcome=ok\n'
  grep -o 'mi-size|.*' "$size_out" || true
  printf '%s\n' "$(cat "$cap_out")"
}

# --- MI6 --------------------------------------------------------------------

mi6_stale_hits() {
  local pat='M3C implements callback-body compilation only|Computed inlining and dead-capture elimination \(the next section\) are not implemented|It is not implemented in M3C|no pass merges a callback into its invoker or removes a dead capture|The planned transform sees the whole machine graph|Capture lifetime is a planned M3 callback test|computed inlining, dead-capture elimination, compiled bracket/finalizer integration and cleanup policy are not implemented|does not implement computed inlining or dead-capture elimination|No computed inlining or dead-capture elimination runs'
  local f
  for f in "$@"; do
    grep -nEi -- "$pat" "$f" 2>/dev/null || true
  done
}

mi6_need_file_fixed() {
  local file="$1" needle="$2" label="$3"
  if ! grep -qF -- "$needle" "$file"; then
    MI6_REASON="$label: missing [$needle] in $(basename "$file")"
    return 1
  fi
  return 0
}

mi6_need_text_fixed() {
  local text="$1" needle="$2" label="$3"
  if ! grep -qF -- "$needle" <<<"$text"; then
    MI6_REASON="$label: missing [$needle]"
    return 1
  fi
  return 0
}

mi6_range() {
  local file="$1" start="$2" end="$3"
  awk -v s="$start" -v e="$end" 'NR >= s && (e == 0 || NR < e)' "$file"
}

mi6_docs_ok() {
  local perf="$1" spec12="$2" spec07="$3" iface="$4" guide="$5" agents="$6"
  local -a docs=("$perf" "$spec12" "$spec07" "$iface" "$guide")
  local -a labels=(PERFORMANCE.md 12-machine-spec.md 07-compiled-machines.md interface.md async-guide.md)
  local i f label needle opt n stale
  MI6_REASON=""

  for i in "${!docs[@]}"; do
    f="${docs[$i]}"
    label="${labels[$i]}"
    for needle in 'inlining' 'inline' 'kept' 'mergeBound' 'pruneDeadCaptures' 'no bound applied' 'threaded-parameter' 'opt-in' '§11'; do
      mi6_need_file_fixed "$f" "$needle" "$label policy/decision/reference" || return 1
    done
    if [ "$i" -eq 0 ]; then
      if ! grep -qE 'tests/machine-inlining-contract\.(md|sh)' "$f"; then
        MI6_REASON="$label policy/decision/reference: missing tests/machine-inlining-contract.md or .sh"
        return 1
      fi
    else
      mi6_need_file_fixed "$f" 'tests/machine-inlining-contract.md' "$label policy/decision/reference" || return 1
    fi
    if ! grep -qE 'unexported|single-use' "$f"; then
      MI6_REASON="$label policy: missing unexported/single-use eligibility"
      return 1
    fi
    if ! grep -qF -- 'exported' "$f" || ! grep -qE 'multi-use|unsafe|over-bound' "$f"; then
      MI6_REASON="$label policy: missing kept-family reasons"
      return 1
    fi
    if ! grep -qE 'computedInlining|reportInlining' "$f"; then
      MI6_REASON="$label options: missing reportInlining/computedInlining"
      return 1
    fi
  done
  for i in 1 2 3 4; do
    mi6_need_file_fixed "${docs[$i]}" 'PERFORMANCE.md' "${labels[$i]} reference" || return 1
  done
  for needle in 'not effect verbs or attributes'; do
    n=0
    for f in "${docs[@]}"; do
      if grep -qiF -- "$needle" "$f"; then n=$((n + 1)); fi
    done
    if [ "$n" -lt 3 ]; then
      MI6_REASON="option classification: [$needle] appears in only $n documentation surfaces (need >= 3)"
      return 1
    fi
  done
  for opt in reportInlining computedInlining mergeBound pruneDeadCaptures; do
    n=0
    for f in "${docs[@]}"; do
      if grep -qF -- "$opt" "$f"; then n=$((n + 1)); fi
    done
    if [ "$n" -lt 3 ]; then
      MI6_REASON="option documentation: [$opt] appears in only $n documentation surfaces (need >= 3)"
      return 1
    fi
  done
  for needle in 'tests/machine-inlining-contract.md' 'tests/machine-inlining-contract.sh' 'nix develop -c bash tests/machine-inlining-contract.sh MI1' 'controls --machine-inlining bench' 'controls --machine-inlining capture' 'mi-size' 'reportInlining' 'mergeBound' 'pruneDeadCaptures' 'no bound' 'threaded-parameter' 'opt-in'; do
    mi6_need_file_fixed "$agents" "$needle" 'AGENTS.md contract/command/modes' || return 1
  done

  stale="$(mi6_stale_hits "$perf" "$spec12" "$spec07" "$iface" "$guide" "$agents")"
  if [ -n "$stale" ]; then
    MI6_REASON="stale inlining/dead-capture claim present: $(printf '%s\n' "$stale" | head -1)"
    return 1
  fi

  mi6_need_file_fixed "$perf" '## 11. Computed inlining: graph, merge bound and capture lifetime (M3)' 'PERFORMANCE §11 heading' || return 1
  local sec11 h111 h112 h113 h114 h115 sec_end
  sec11="$(grep -m1 -nF '## 11. Computed inlining: graph, merge bound and capture lifetime (M3)' "$perf" | cut -d: -f1 || true)"
  h111="$(grep -m1 -nE '^### 11\.1 ' "$perf" | cut -d: -f1 || true)"
  h112="$(grep -m1 -nE '^### 11\.2 ' "$perf" | cut -d: -f1 || true)"
  h113="$(grep -m1 -nE '^### 11\.3 ' "$perf" | cut -d: -f1 || true)"
  h114="$(grep -m1 -nE '^### 11\.4 ' "$perf" | cut -d: -f1 || true)"
  h115="$(grep -m1 -nE '^### 11\.5 ' "$perf" | cut -d: -f1 || true)"
  for needle in "$sec11" "$h111" "$h112" "$h113" "$h114" "$h115"; do
    if [ -z "$needle" ]; then
      MI6_REASON='PERFORMANCE §11 heading or one of the 11.1-11.5 subsections is missing'
      return 1
    fi
  done
  if ! { [ "$sec11" -lt "$h111" ] && [ "$h111" -lt "$h112" ] && [ "$h112" -lt "$h113" ] && [ "$h113" -lt "$h114" ] && [ "$h114" -lt "$h115" ]; }; then
    MI6_REASON='PERFORMANCE §11 subsection order is wrong (11.1 prediction must precede 11.2 size, 11.3 runtime, 11.4 decision and 11.5 capture)'
    return 1
  fi
  sec_end="$(awk -v s="$sec11" 'NR > s && /^## / { print NR; exit }' "$perf")"
  sec_end="${sec_end:-0}"
  if [ "$sec_end" -ne 0 ] && [ "$sec_end" -le "$h115" ]; then
    MI6_REASON='PERFORMANCE §11.5 lies outside the §11 section'
    return 1
  fi

  local preamble sec111 sec112 sec113 sec114 sec115 line
  preamble="$(mi6_range "$perf" "$sec11" "$h111")"
  sec111="$(mi6_range "$perf" "$h111" "$h112")"
  sec112="$(mi6_range "$perf" "$h112" "$h113")"
  sec113="$(mi6_range "$perf" "$h113" "$h114")"
  sec114="$(mi6_range "$perf" "$h114" "$h115")"
  sec115="$(mi6_range "$perf" "$h115" "$sec_end")"

  for needle in 'd329801f0fff2005e4a0a130dd9618b4fb915053' '2026-12-16T22:56:42Z' 'host load average 2.01' 'reportInlining' 'computedInlining' 'mergeBound' 'pruneDeadCaptures' 'not effect verbs or attributes' 'no awaitability table row changes'; do
    mi6_need_text_fixed "$preamble" "$needle" 'PERFORMANCE §11 preamble' || return 1
  done
  for needle in 'prediction' 'before measurement' 'counted unit is one callback declaration' 'syntactic' 'invocation sites' 'exported callback families are roots kept' 'LeanIn.Test.miTwoWrapperHost' 'LeanIn.Test.miSharedHelperHost' 'LeanIn.Test.mcReapHost' 'reapA' 'reapB' 'single-use-local' 'multi-use' 'exported-root' 'Prediction, recorded before the measurements below' 'nix develop -c lake env lean -D LeanIn.Async.reportInlining=true LeanIn/Test/Control.lean' 'd329801' 'nodes=2' 'nodes=1' 'roots=LeanIn.Test.mcReapHost.reap' 'pubCell,slot,push,rec'; do
    mi6_need_text_fixed "$sec111" "$needle" 'PERFORMANCE §11.1 prediction' || return 1
  done
  for needle in 'Generated code-size records' 'tests/machine-inlining-contract.sh MI3' 'measured on `d329801`' 'mi-size|shape=<shape>|arm=<arm>|decls=<n>|states=<n>|fields=<n>|typeBytes=<n>' 'strictly fewer declarations, states and fields' 'recorded and not asserted' '| two-wrapper | inline | 18 | 16 | 116 | 15735 |' '| two-wrapper | kept | 24 | 18 | 130 | 17101 |' '| merge-small | inline | 6 | 4 | 15 | 2500 |' '| merge-small | bound | 9 | 5 | 19 | 3017 |' '| merge-medium | inline | 10 | 8 | 31 | 4934 |' '| merge-medium | bound | 13 | 9 | 35 | 5167 |' '| merge-large | inline | 18 | 16 | 63 | 9754 |' '| merge-large | bound | 21 | 17 | 67 | 9407 |' 'd329801'; do
    mi6_need_text_fixed "$sec112" "$needle" 'PERFORMANCE §11.2 code size' || return 1
  done
  for needle in 'Paired runtime cost' 'controls --machine-inlining bench --iterations 50 --pairs 7' 'measured on `d329801`' '2026-12-16T22:56:42Z' 'host load 2.01' 'inside the ±30% drift band' 'Withdrawn preliminary readings' 'uncommitted work on top of `5d98e06`' 'Signs flipped' 'uncommitted' 'withdrawn' 'superseded by the committed `d329801` rows' 'two-wrapper' 'merge-small' 'merge-medium' 'merge-large' 'capture-prune'; do
    mi6_need_text_fixed "$sec113" "$needle" 'PERFORMANCE §11.3 runtime/withdrawn' || return 1
  done
  for needle in 'Merge-bound decision' 'default at `0`' 'no bound applied' 'did not support a positive bound' 'inside the ±30% drift band' 'merge-bound-exceeded' 'MI3' 'd329801'; do
    mi6_need_text_fixed "$sec114" "$needle" 'PERFORMANCE §11.4 merge-bound decision' || return 1
  done
  for needle in 'Capture lifetime: state dumps, measurement and decision' 'tests/machine-inlining-contract.sh MI4' 'controls --machine-inlining capture' 'measured on `d329801`' 'default at `false`' 'documented threaded-parameter cost' 'opt-in pruning' 'inside the ±30% drift band' 'one field' 'MI4' '| capture | retained | 48 | 3 | 17 | 22513 |' '| capture | small | 48 | 3 | 17 | 22470 |' '| capture | pruned | 48 | 3 | 16 | 22492 |' '| capture | recurse | 48 | 3 | 18 | 23640 |' '| capture-retained | retained | 1025 | ok |' '| capture-small | small | 5 | ok |' '| capture-pruned | pruned | 1025 | ok |' '| capture-recurse | recurse | 1025 | ok |' 'd329801'; do
    mi6_need_text_fixed "$sec115" "$needle" 'PERFORMANCE §11.5 capture' || return 1
  done
  line="$(grep -m1 -F -- 'LeanIn.Test.miCaptureHost.work.St' <<<"$sec115" || true)"
  for needle in 's0' 's1' 'Array Nat' 'pruneDeadCaptures false' 'threaded-parameter cost'; do
    mi6_need_text_fixed "$line" "$needle" 'PERFORMANCE §11.5 miCaptureHost relation' || return 1
  done
  line="$(grep -m1 -F -- 'LeanIn.Test.miCaptureSmallHost.work.St' <<<"$sec115" || true)"
  for needle in 'scalar' 'instead of `Array Nat`'; do
    mi6_need_text_fixed "$line" "$needle" 'PERFORMANCE §11.5 miCaptureSmallHost relation' || return 1
  done
  line="$(grep -m1 -F -- 'LeanIn.Test.miCapturePrunedHost.work.St' <<<"$sec115" || true)"
  for needle in 's0' 's1' 'Array Nat' 'drops `Array Nat`' 'pruneDeadCaptures true'; do
    mi6_need_text_fixed "$line" "$needle" 'PERFORMANCE §11.5 miCapturePrunedHost relation' || return 1
  done
  line="$(grep -m1 -F -- 'LeanIn.Test.miCaptureRecurseHost.poll.St' <<<"$sec115" || true)"
  for needle in 's1' 'Array Nat' 'Nat before' 'recurse'; do
    mi6_need_text_fixed "$line" "$needle" 'PERFORMANCE §11.5 miCaptureRecurseHost relation' || return 1
  done
  return 0
}

mi6_docs_dir_ok() {
  local dir="$1"
  mi6_docs_ok "$dir/perf.md" "$dir/spec12.md" "$dir/spec07.md" "$dir/interface.md" "$dir/guide.md" "$dir/agents.md"
}

mi6_detector_controls() {
  local canonical_dir="$tmp/mi6-canonical" near_dir="$tmp/mi6-near"
  local stale_file="$tmp/mi6-stale.md" limits_file="$tmp/mi6-limits.md"
  mkdir -p "$canonical_dir"

  cat >"$canonical_dir/perf.md" <<'EOF'
# Performance
The compiler options `LeanIn.Async.reportInlining`, `computedInlining`, `mergeBound` and `pruneDeadCaptures` are diagnostic and policy options, not effect verbs or attributes, and no awaitability table row changes. Inlining compiles eligible unexported single-use callbacks into the caller while kept exported, multi-use, unsafe and over-bound callbacks keep separate families. mergeBound defaults to 0 with no bound applied and pruneDeadCaptures defaults to false with the documented threaded-parameter cost and opt-in pruning. See §11 and `tests/machine-inlining-contract.md`.
compiled bracket/finalizer integration and cleanup policy are not implemented; `Process.withSpawn`/`Process.withSpawnPinned` keep their CPS `reap`; state layout remains internal and is not promised.

## 11. Computed inlining: graph, merge bound and capture lifetime (M3)

All rows in this section were measured on commit `d329801` (`d329801f0fff2005e4a0a130dd9618b4fb915053`) at 2026-12-16T22:56:42Z, host load average 2.01. `typeBytes` is a text proxy; `decls`, `states` and `fields` are generated-declaration, state-constructor and constructor-field counts; state layout remains internal and is not promised. The compiler options `LeanIn.Async.reportInlining`, `computedInlining`, `mergeBound` and `pruneDeadCaptures` are diagnostic and policy options, not effect verbs or attributes, and no awaitability table row changes.

### 11.1 Analysis graph definition and prediction (before measurement)

The computed inlining graph is defined before any policy decision. The counted unit is one callback declaration, not an invocation site and not a specialized instance. A node's uses are the syntactic `await (callback <name>)` invocation sites across the enclosing body and every callback body, and exported callback families are roots kept. `LeanIn.Test.miTwoWrapperHost`, `LeanIn.Test.miSharedHelperHost`, `LeanIn.Test.mcReapHost`; `roots=-`, `nodes=2`, `nodes=1`, `roots=LeanIn.Test.mcReapHost.reap`; `reapA` 1, `reapB` 1; `pubCell,slot,push,rec`; `inline` / `single-use-local`, `keep` / `multi-use`, `keep` / `exported-root`.

Report measured on `d329801` with command `nix develop -c lake env lean -D LeanIn.Async.reportInlining=true LeanIn/Test/Control.lean`:

**Prediction, recorded before the measurements below (scenario MI2, measured on `d329801`).** Both independently declared single-use callbacks of the two-wrapper control are predicted `inline`/`single-use-local`; the shared helper invoked twice is predicted `keep`/`multi-use`; the exported root is predicted `keep`/`exported-root`.

### 11.2 Generated code-size records

Command `nix develop -c bash tests/machine-inlining-contract.sh MI3`, measured on `d329801`. The scrub meta probe prints one `mi-size|shape=<shape>|arm=<arm>|decls=<n>|states=<n>|fields=<n>|typeBytes=<n>` record per arm:

| shape | arm | decls | states | fields | typeBytes |
| --- | --- | --- | --- | --- | --- |
| two-wrapper | inline | 18 | 16 | 116 | 15735 |
| two-wrapper | kept | 24 | 18 | 130 | 17101 |
| merge-small | inline | 6 | 4 | 15 | 2500 |
| merge-small | bound | 9 | 5 | 19 | 3017 |
| merge-medium | inline | 10 | 8 | 31 | 4934 |
| merge-medium | bound | 13 | 9 | 35 | 5167 |
| merge-large | inline | 18 | 16 | 63 | 9754 |
| merge-large | bound | 21 | 17 | 67 | 9407 |

All eight rows were measured on `d329801`. Every inline arm has strictly fewer declarations, states and fields than its paired kept/bound arm; `typeBytes` is recorded and not asserted.

### 11.3 Paired runtime cost

Command `.lake/build/bin/controls --machine-inlining bench --iterations 50 --pairs 7`, measured on `d329801` on 2026-12-16T22:56:42Z at host load 2.01.

| shape | arm A (min ns/op) | arm B (min ns/op) | ratio B/A (paired minima) |
| --- | --- | --- | --- |
| two-wrapper | inlined 166728 | kept 161178 | 0.966 |
| merge-small | inlined 192942 | bound-kept 193679 | 1.003 |
| merge-medium | inlined 189843 | bound-kept 222747 | 1.173 |
| merge-large | inlined 206520 | bound-kept 206792 | 1.001 |
| capture-prune | retained 217934 | pruned 223866 | 1.027 |

All five rows were measured on `d329801`. All five ratios lie inside the ±30% drift band; no runtime difference outside the band is observed.

**Withdrawn preliminary readings, measured on uncommitted work on top of `5d98e06`.** Signs flipped between the two runs and the tree was uncommitted, so these are withdrawn as final rows and superseded by the committed `d329801` rows above.

### 11.4 Merge-bound decision

**Decision: keep `LeanIn.Async.mergeBound` default at `0` (no bound applied); the measured evidence did not support a positive bound.** On `d329801`, every paired runtime ratio stayed inside the ±30% drift band; a positive `set_option LeanIn.Async.mergeBound N` keeps callbacks with reason `merge-bound-exceeded`, pinned by scenario MI3.

### 11.5 Capture lifetime: state dumps, measurement and decision

Command `nix develop -c bash tests/machine-inlining-contract.sh MI4`, measured on `d329801`; runs `.lake/build/bin/controls --machine-inlining capture`.

State-type dumps measured on `d329801` (scenario MI4):
- `LeanIn.Test.miCaptureHost.work.St`: state `s0` and post-first-suspension state `s1` both retain `Array Nat` under the default `LeanIn.Async.pruneDeadCaptures false` (the documented threaded-parameter cost).
- `LeanIn.Test.miCaptureSmallHost.work.St`: same state shape with a scalar `Nat` field instead of `Array Nat`.
- `LeanIn.Test.miCapturePrunedHost.work.St`: state `s0` retains `Array Nat`; state `s1` drops `Array Nat` under opt-in `set_option LeanIn.Async.pruneDeadCaptures true`.
- `LeanIn.Test.miCaptureRecurseHost.poll.St`: state `s1` retains `Array Nat` and the trailing `Nat before` under opt-in pruning because `recurse` jumps to state 0 and genuinely needs the capture.

| shape | arm | decls | states | fields | typeBytes |
| --- | --- | --- | --- | --- | --- |
| capture | retained | 48 | 3 | 17 | 22513 |
| capture | small | 48 | 3 | 17 | 22470 |
| capture | pruned | 48 | 3 | 16 | 22492 |
| capture | recurse | 48 | 3 | 18 | 23640 |

| case | arm | steps | outcome |
| --- | --- | --- | --- |
| capture-retained | retained | 1025 | ok |
| capture-small | small | 5 | ok |
| capture-pruned | pruned | 1025 | ok |
| capture-recurse | recurse | 1025 | ok |

**Decision: keep `LeanIn.Async.pruneDeadCaptures` default at `false` (documented threaded-parameter cost); opt-in pruning is available.** The default retains the large capture, opt-in pruning drops it, the ratio is inside the ±30% drift band, pruning saves one field, and the decision is pinned by scenario MI4; all measured on `d329801`.
EOF

  cat >"$canonical_dir/spec12.md" <<'EOF'
Inlining is implemented as a computed inlining policy: an unexported single-use callback without `recurse`/`halt` within the merge bound is inlined, while kept callbacks (exported, multi-use, unsafe terminator, over-bound, or `computedInlining` false) keep separate families. The compiler options `LeanIn.Async.reportInlining`, `computedInlining`, `mergeBound` and `pruneDeadCaptures` are diagnostic and policy options, not effect verbs or attributes; no awaitability table row changes. `LeanIn.Async.mergeBound` defaults to `0` with no bound applied; `LeanIn.Async.pruneDeadCaptures` defaults to `false` with the documented threaded-parameter cost and opt-in pruning. The measured decisions are recorded in `docs/PERFORMANCE.md` §11 and pinned by `tests/machine-inlining-contract.md`. compiled bracket/finalizer integration and cleanup policy are not implemented; `Process.withSpawn`/`Process.withSpawnPinned` keep their CPS `reap`; state layout remains internal and is not promised.
EOF

  cat >"$canonical_dir/spec07.md" <<'EOF'
Eligible unexported single-use callbacks inline into the enclosing machine under the computed inlining policy, while kept exported, multi-use, unsafe or over-bound callbacks keep separate families; `LeanIn.Async.computedInlining` false keeps every callback. `LeanIn.Async.mergeBound` defaults to `0` (no bound applied; positive bounds are opt-in) and `LeanIn.Async.pruneDeadCaptures` defaults to `false` (threaded captures are retained in every state as the documented threaded-parameter cost; opt-in pruning drops a dead capture from states of a non-recursing family), both recorded in `docs/PERFORMANCE.md` §11 and pinned by `tests/machine-inlining-contract.md`. compiled bracket/finalizer integration and cleanup policy are not implemented; `Process.withSpawn`/`Process.withSpawnPinned` keep their CPS `reap`; state layout remains internal and is not promised.
EOF

  cat >"$canonical_dir/interface.md" <<'EOF'
A completion callback is compiled by the computed inlining policy: an unexported, single-use callback inline into its caller, while a kept callback emits its separate family and kept exported or multi-use callbacks are kept. The options `LeanIn.Async.reportInlining`, `LeanIn.Async.computedInlining`, `LeanIn.Async.mergeBound` and `LeanIn.Async.pruneDeadCaptures` are compiler diagnostic and policy options, not effect verbs or attributes: no awaitability table row changes and no `@[inline_machine]` attribute exists. mergeBound default 0 = no bound applied; pruneDeadCaptures default false with documented threaded-parameter cost and opt-in pruning. The measurements and decisions are recorded in [docs/PERFORMANCE.md](PERFORMANCE.md) §11 and pinned by `tests/machine-inlining-contract.md`.
EOF

  cat >"$canonical_dir/guide.md" <<'EOF'
A completion callback compiles according to the computed inlining policy: an unexported single-use callback inline into its caller, and a kept callback keeps its separate family; exported and multi-use callbacks are kept. The compiler options `LeanIn.Async.reportInlining`, `computedInlining`, `mergeBound` and `pruneDeadCaptures` are diagnostic and policy options, not effect verbs or attributes; no awaitability table row changes. mergeBound default 0 = no bound applied; pruneDeadCaptures default false retains threaded captures as the documented threaded-parameter cost with opt-in pruning. The measured decisions and records are in `docs/PERFORMANCE.md` §11 and pinned by `tests/machine-inlining-contract.md`.
EOF

  cat >"$canonical_dir/agents.md" <<'EOF'
- The machine-inlining contract is `tests/machine-inlining-contract.md` with `tests/machine-inlining-contract.sh`: run one scenario with `nix develop -c bash tests/machine-inlining-contract.sh MI1`. It pins `LeanIn.Async.reportInlining`, merge-bound policy (`LeanIn.Async.mergeBound` default 0 = no bound) and capture lifetime (`LeanIn.Async.pruneDeadCaptures` default false documented threaded-parameter retention, opt-in pruning), plus the Process.reap-shaped two-wrapper control; measurement-only modes `controls --machine-inlining bench [--iterations N] [--pairs P]` and `controls --machine-inlining capture`; `mi-size|...` records are generated-declaration counts, not machine code.
EOF

  mi6_docs_dir_ok "$canonical_dir" ||
    setup_error "MI6: the documentation detector rejected well-formed canonical docs" \
      "$MI6_REASON" \
      "the detector's own control, not the MI6 Then"

  cat >"$stale_file" <<'EOF'
M3C implements callback-body compilation only. Computed inlining and dead-capture elimination (the next section) are not implemented.
EOF
  if [ -z "$(mi6_stale_hits "$stale_file")" ]; then
    setup_error "MI6: the stale-phrase detector accepted a canonical stale snippet" \
      "the detector's own control, not the MI6 Then"
  fi
  cat >"$limits_file" <<'EOF'
compiled bracket/finalizer integration and cleanup policy are not implemented, and `Process.withSpawn`/`Process.withSpawnPinned` keep their CPS `reap`; state layout and constructor names are internal and not promised.
EOF
  if [ -n "$(mi6_stale_hits "$limits_file")" ]; then
    setup_error "MI6: the stale-phrase detector flagged legitimate remaining limits" \
      "the detector's own control, not the MI6 Then"
  fi

  mi6_reset_near() {
    rm -rf "$near_dir"
    cp -R "$canonical_dir" "$near_dir"
  }
  mi6_expect_reject() {
    if mi6_docs_dir_ok "$near_dir"; then
      setup_error "MI6: the documentation detector accepted a near miss: $1" \
        "the detector's own control, not the MI6 Then"
    fi
  }

  mi6_reset_near
  sed -i -e 's/^### 11\.1 /### 11\.X /' -e 's/^### 11\.2 /### 11\.1 /' -e 's/^### 11\.X /### 11\.2 /' "$near_dir/perf.md"
  mi6_expect_reject "swapped prediction and measurement section order"

  mi6_reset_near
  sed -i -e 's/d329801f0fff2005e4a0a130dd9618b4fb915053/deadbeef/g' -e 's/d329801/deadbeef/g' "$near_dir/perf.md"
  mi6_expect_reject "missing measured commit"

  mi6_reset_near
  sed -i 's/tests\/machine-inlining-contract.sh MI3/tests\/other.sh MI3/' "$near_dir/perf.md"
  mi6_expect_reject "missing size-measurement command"

  mi6_reset_near
  sed -i 's/default at `0`/setting/' "$near_dir/perf.md"
  mi6_expect_reject "missing merge-bound decision default"

  mi6_reset_near
  sed -i -e 's/Signs flipped between the two runs and the tree was uncommitted, so these are withdrawn/These are old/' -e 's/withdrawn//g' -e 's/uncommitted//g' "$near_dir/perf.md"
  mi6_expect_reject "missing withdrawn-row reason"

  mi6_reset_near
  sed -i '1i Computed inlining and dead-capture elimination (the next section) are not implemented.' "$near_dir/guide.md"
  mi6_expect_reject "stale phrase reintroduced"

  mi6_reset_near
  sed -i 's/§11//g' "$near_dir/spec07.md"
  mi6_expect_reject "missing surface reference to §11"

  mi6_reset_near
  sed -i '/LeanIn\.Test\.miCapture/d' "$near_dir/perf.md"
  mi6_expect_reject "fake §11 missing the four capture relations"

  printf 'MI6 control: the documentation detector accepted the canonical six-surface set and rejected a swapped prediction/measurement section order, a missing measured commit, a missing size command, a missing merge-bound decision default, a missing withdrawn-row reason, a stale phrase reintroduced, a missing surface reference and a §11 record missing the capture relations; the stale detector accepted a stale snippet and did not flag legitimate remaining limits\n'
}

check_mi6() {
  local perf="$repo_root/docs/PERFORMANCE.md"
  local spec12="$repo_root/docs/design/12-machine-spec.md"
  local spec07="$repo_root/docs/design/07-compiled-machines.md"
  local iface="$repo_root/docs/interface.md"
  local guide="$repo_root/docs/async-guide.md"
  local agents="$repo_root/AGENTS.md"
  mi6_detector_controls
  if ! mi6_docs_ok "$perf" "$spec12" "$spec07" "$iface" "$guide" "$agents"; then
    local heading_line=""
    heading_line="$(grep -nF '## 11. Computed inlining: graph, merge bound and capture lifetime (M3)' "$perf" || true)"
    then_failed "MI6 Then: the documentation surfaces and PERFORMANCE §11 measurement record do not bind the implemented policy, options, decisions, stale-phrase absence, prediction-before-measurement ordering and capture relations" \
      "failure: $MI6_REASON" \
      "stale hits:" "$(mi6_stale_hits "$perf" "$spec12" "$spec07" "$iface" "$guide" "$agents")" \
      "§11 heading: ${heading_line:-missing}"
  fi
  printf 'MI6 ok: the six documentation surfaces state the implemented policy, options and measured decisions; stale inlining/dead-capture claims are absent while the legitimate remaining limits are not flagged; PERFORMANCE §11 records the prediction before the code-size and runtime measurements, measured commit d329801/full OID, date, load, commands, merge-bound and capture decisions and withdrawn 5d98e06 rows\n'
}

case "$scenario" in
  MI1) check_mi1 ;;
  MI2) check_mi2 ;;
  MI3) check_mi3 ;;
  MI4) check_mi4 ;;
  MI5) check_mi5 ;;
  MI6) check_mi6 ;;
esac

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
  MI1 | MI2 | MI5) ;;
  *)
    printf 'usage: %s MI1|MI2|MI5\n' "$0" >&2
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

case "$scenario" in
  MI1) check_mi1 ;;
  MI2) check_mi2 ;;
  MI5) check_mi5 ;;
esac

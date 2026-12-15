#!/usr/bin/env bash
#
# Behaviour check for the VM raise and abort channels: a client's typed raise travels `throwE` /
# `tryE` / `attempt` and exits an uncaught runner through `OutOfRaise`; the abort channel stays
# `IO.Error` at every raise type, bypasses `tryE`/`attempt`, is handled only by `tryAbort` /
# `requestScope`, is tagged `OutcomeOf.aborted` with its `IO.Error` reason, and fails loudly
# unscoped. See tests/vm-errors-contract.md.
#
# The boundary is this invocation: it elaborates `tests/vm-errors-probe.lean` through
# `lake env lean` (no loader), then runs that probe through the repository's static-archive
# interpreter loader idiom (`tests/pinned-api-contract.sh`), and asserts on the single record line
# the selected case printed. The generated loader `.so` lives in a scratch directory outside the
# tracked tree and is removed on exit. Nothing here reaches a network service, a model or a live
# clock.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not
# hold (including a probe that does not elaborate and so prints no record line); 2 a setup error
# before the assertion (the library or loader did not build, the scratch directory could not be
# created, the bounded invocation did not finish, or the detector's own controls do not hold).
#
# Usage, from the repository root:
#   nix develop -c bash tests/vm-errors-contract.sh VE1
#   nix develop -c bash tests/vm-errors-contract.sh VE3

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

scenario="${1:-}"
case "$scenario" in
  VE1 | VE3) ;;
  *)
    printf 'usage: %s VE1|VE3\n' "$0" >&2
    exit 2
    ;;
esac

watchdog_seconds="${VMERRORS_WATCHDOG:-120}"
build_watchdog_seconds="${VMERRORS_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/vmerrors-contract.XXXXXX")" || {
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

# ve1_ok <record> — the VE1 observations as a detector, so its own controls reuse it rather than a
# lookalike: the record is exactly the five fields, the raised value and the handler's match both
# carry the typed constructor, the attempt returned an `Except` error carrying it, the uncaught
# runner exit names the `IO.Error` channel with the typed constructor as payload, and ok is yes.
# Every value is taken from its own named field.
ve1_ok() {
  local rec="$1" raised caught attempt uncaught ok payload
  record_is "$rec" raised caught attempt uncaught ok || return 1
  raised="$(field raised "$rec")" || return 1
  caught="$(field caught "$rec")" || return 1
  attempt="$(field attempt "$rec")" || return 1
  uncaught="$(field uncaught "$rec")" || return 1
  ok="$(field ok "$rec")" || return 1
  [ "$raised" = "typed" ] || return 1
  [ "$caught" = "typed" ] || return 1
  [ "$attempt" = "typed" ] || return 1
  [ "$ok" = "yes" ] || return 1
  case "$uncaught" in
    IO.Error:?*) payload="${uncaught#IO.Error:}" ;;
    *) return 1 ;;
  esac
  [ "$payload" = "ConverseError.teardownWithOpenStretch" ]
}

# ve3_ok <record> — the VE3 observations as a detector: the record is exactly the five fields, the
# abort bypassed `tryE` and `attempt` (with `tryAbort` handling it), the transport wrapper aborted
# and a later typed raise stayed in the raise channel, the scoped outcome was tagged `aborted` with
# an `IO.Error` reason, and the unscoped abort was loud. Every value is taken from its own named
# field.
ve3_ok() {
  local rec="$1" bypass_try bypass_attempt transport scoped unscoped
  record_is "$rec" abort-bypasses-tryE abort-bypasses-attempt transport-aborts scoped-outcome unscoped-loud || return 1
  bypass_try="$(field abort-bypasses-tryE "$rec")" || return 1
  bypass_attempt="$(field abort-bypasses-attempt "$rec")" || return 1
  transport="$(field transport-aborts "$rec")" || return 1
  scoped="$(field scoped-outcome "$rec")" || return 1
  unscoped="$(field unscoped-loud "$rec")" || return 1
  [ "$bypass_try" = "yes" ] || return 1
  [ "$bypass_attempt" = "yes" ] || return 1
  [ "$transport" = "yes" ] || return 1
  [ "$scoped" = "aborted:IO.Error" ] || return 1
  [ "$unscoped" = "yes" ]
}

ve1_detector_controls() {
  local near
  ve1_ok "raised=typed|caught=typed|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=yes" ||
    setup_error "VE1: the detector rejected a well-formed record" \
      "the detector's own control, not the VE1 Then"
  for near in \
    'raised=other|caught=typed|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=yes' \
    'raised=typed|caught=other|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=yes' \
    'raised=typed|caught=typed|attempt=other|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=yes' \
    'raised=typed|caught=typed|attempt=typed|uncaught=ConverseError.teardownWithOpenStretch|ok=yes' \
    'raised=typed|caught=typed|attempt=typed|uncaught=ConverseError:ConverseError.teardownWithOpenStretch|ok=yes' \
    'raised=typed|caught=typed|attempt=typed|uncaught=IO.Error:|ok=yes' \
    'raised=typed|caught=typed|attempt=typed|uncaught=IO.Error:some.OtherError|ok=yes' \
    'raised=typed|caught=typed|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=no' \
    'raised=typed|caught=typed|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch' \
    'raised=typed|caught=typed|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=yes|extra=x' \
    'caught=typed|raised=typed|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=yes' \
    'raised=typed|raised=typed|caught=typed|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=yes' \
    'raised=|caught=typed|attempt=typed|uncaught=IO.Error:ConverseError.teardownWithOpenStretch|ok=yes'; do
    if ve1_ok "$near"; then
      setup_error "VE1: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the VE1 Then"
    fi
  done
  printf 'VE1 control: the detector accepted a well-formed record and rejected a wrong raised/caught/attempt value, a missing or wrong uncaught channel, an empty or wrong payload, ok=no, a missing ok field, an extra field, a reordered field, a duplicated field and an empty value\n'
}

ve3_detector_controls() {
  local near
  ve3_ok "abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:IO.Error|unscoped-loud=yes" ||
    setup_error "VE3: the detector rejected a well-formed record" \
      "the detector's own control, not the VE3 Then"
  for near in \
    'abort-bypasses-tryE=no|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:IO.Error|unscoped-loud=yes' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=no|transport-aborts=yes|scoped-outcome=aborted:IO.Error|unscoped-loud=yes' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=no|scoped-outcome=aborted:IO.Error|unscoped-loud=yes' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:ConverseError|unscoped-loud=yes' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=error:ConverseError|unscoped-loud=yes' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:|unscoped-loud=yes' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:IO.Error|unscoped-loud=no' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:IO.Error' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:IO.Error|unscoped-loud=yes|extra=x' \
    'abort-bypasses-attempt=yes|abort-bypasses-tryE=yes|transport-aborts=yes|scoped-outcome=aborted:IO.Error|unscoped-loud=yes' \
    'abort-bypasses-tryE=yes|abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:IO.Error|unscoped-loud=yes' \
    'abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=|unscoped-loud=yes'; do
    if ve3_ok "$near"; then
      setup_error "VE3: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the VE3 Then"
    fi
  done
  printf 'VE3 control: the detector accepted a well-formed record and rejected each no/absent field, an aborted reason tagged with the raise type, an error tag instead of aborted, an empty outcome tag, a missing field, an extra field, a reordered field, a duplicated field and an empty value\n'
}

probe_out=""
record_line=""
loader_so=""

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
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local pinned_lib="$repo_root/.lake/build/lib/libpinned_cell.a"
  timeout "$build_watchdog_seconds" lake build LeanIn:static netuv pinned_cell \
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
  [ -f "$netuv_lib" ] ||
    setup_error "$label: missing socket shim archive: $netuv_lib" "run: lake build netuv"
  [ -f "$pinned_lib" ] ||
    setup_error "$label: missing pinned-cell shim archive: $pinned_lib" "run: lake build pinned_cell"
  loader_so="$tmp/lp-loader.so"
  status=0
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader_so" \
    -Wl,--whole-archive "$leanin_lib" -Wl,--no-whole-archive "$netuv_lib" "$pinned_lib" -luv \
    >"$tmp/loader-cc.log" 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    setup_error "$label: the interpreter loader did not build" \
      "$(tail -n 20 "$tmp/loader-cc.log")"
  fi
  [ -f "$loader_so" ] ||
    setup_error "$label: the interpreter loader was not produced" "expected $loader_so"
}

elaborate_probe() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake env lean tests/vm-errors-probe.lean \
    >"$tmp/elaborate.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "$label Then: the probe did not elaborate against the public VMOf surface" \
      "$(tail -n 40 "$tmp/elaborate.log")"
  fi
}

run_probe_case() {
  local label="$1" case_id="$2" status=0
  probe_out="$(timeout "$watchdog_seconds" lake env lean --load-dynlib="$loader_so" \
    --run tests/vm-errors-probe.lean "$case_id" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$label: the probe did not finish within ${watchdog_seconds}s" \
      "the bounded invocation produced no record, so nothing is asserted"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$label: the probe did not complete after its elaboration succeeded" "$probe_out"
  fi
}

extract_record() {
  local label="$1" case_id="$2"
  local prefix="vmerrors|case=${case_id}|"
  local -a records=()
  mapfile -t records < <(grep "^${prefix}" <<<"$probe_out" || true)
  if [ "${#records[@]}" -ne 1 ]; then
    then_failed "$label Then: the record line is missing or repeated" \
      "expected exactly one ${prefix} record, saw ${#records[@]}" \
      "output: $(printf '%s' "$probe_out" | head -c 600)"
  fi
  record_line="${records[0]#$prefix}"
}

check_ve1() {
  build_library VE1
  elaborate_probe VE1
  build_loader VE1
  run_probe_case VE1 VE1
  extract_record VE1 VE1
  ve1_detector_controls
  if ! ve1_ok "$record_line"; then
    then_failed "VE1 Then: the typed raise/catch/attempt/uncaught record does not hold" \
      "record: vmerrors|case=VE1|$record_line" \
      "expected raised=typed, caught=typed, attempt=typed, uncaught=IO.Error:ConverseError.teardownWithOpenStretch and ok=yes, each in its own named field"
  fi
  printf 'VE1 ok: vmerrors|case=VE1|%s — the typed raise is caught, attempt returns Except.error with the typed constructor, and the uncaught VM.run exit throws the OutOfRaise IO.Error\n' "$record_line"
}

check_ve3() {
  build_library VE3
  elaborate_probe VE3
  build_loader VE3
  run_probe_case VE3 VE3
  extract_record VE3 VE3
  ve3_detector_controls
  if ! ve3_ok "$record_line"; then
    then_failed "VE3 Then: the VMOf-typed abort-channel record does not hold" \
      "record: vmerrors|case=VE3|$record_line" \
      "expected abort-bypasses-tryE=yes, abort-bypasses-attempt=yes, transport-aborts=yes, scoped-outcome=aborted:IO.Error and unscoped-loud=yes, each in its own named field"
  fi
  printf 'VE3 ok: vmerrors|case=VE3|%s — aborts bypass tryE/attempt, are handled by tryAbort/requestScope, are tagged aborted with an IO.Error reason, and fail loudly unscoped\n' "$record_line"
}

case "$scenario" in
  VE1) check_ve1 ;;
  VE3) check_ve3 ;;
esac

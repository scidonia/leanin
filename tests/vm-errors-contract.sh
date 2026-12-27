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
# before the assertion (the library, controls, tracePair or loader did not build, the scratch
# directory could not be created, the bounded invocation did not finish, or the detectors do not hold).
#
# Usage, from the repository root (VE1–VE11):
#   nix develop -c bash tests/vm-errors-contract.sh VE1
#   nix develop -c bash tests/vm-errors-contract.sh VE2
#   nix develop -c bash tests/vm-errors-contract.sh VE3
#   nix develop -c bash tests/vm-errors-contract.sh VE4
#   nix develop -c bash tests/vm-errors-contract.sh VE5
#   nix develop -c bash tests/vm-errors-contract.sh VE6
#   nix develop -c bash tests/vm-errors-contract.sh VE7   (VE8, VE9, VE10 and VE11 likewise)

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

scenario="${1:-}"
case "$scenario" in
  VE1 | VE2 | VE3 | VE4 | VE5 | VE6 | VE7 | VE8 | VE9 | VE10 | VE11) ;;
  *)
    printf 'usage: %s VE1|VE2|VE3|VE4|VE5|VE6|VE7|VE8|VE9|VE10|VE11\n' "$0" >&2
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

# ve4_ok <record> — the VE4 observations as a detector: the record is exactly the six fields, the
# caller's raise type and entry shape are SessionError and EAsync, the callee's typed constructor
# crosses the same-ε machine-call await unchanged, the awaited leaf IO.Error maps once through
# IntoRaise into the fail slot, the legacy no-raises machine keeps IO.Error, and ok is yes. Every
# value is taken from its own named field.
ve4_ok() {
  local rec="$1" raises entry callee op legacy ok
  record_is "$rec" raises entry callee-raise-crosses op-fail-mapped legacy-machine ok || return 1
  raises="$(field raises "$rec")" || return 1
  entry="$(field entry "$rec")" || return 1
  callee="$(field callee-raise-crosses "$rec")" || return 1
  op="$(field op-fail-mapped "$rec")" || return 1
  legacy="$(field legacy-machine "$rec")" || return 1
  ok="$(field ok "$rec")" || return 1
  [ "$raises" = "SessionError" ] || return 1
  [ "$entry" = "EAsync" ] || return 1
  [ "$callee" = "yes" ] || return 1
  [ "$op" = "yes" ] || return 1
  [ "$legacy" = "IO.Error" ] || return 1
  [ "$ok" = "yes" ]
}

ve4_detector_controls() {
  local near
  ve4_ok "raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes" ||
    setup_error "VE4: the detector rejected a well-formed record" \
      "the detector's own control, not the VE4 Then"
  for near in \
    'raises=ConverseError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes' \
    'raises=IO.Error|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes' \
    'raises=SessionError|entry=EIO|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes' \
    'raises=SessionError|entry=EAsync|callee-raise-crosses=no|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes' \
    'raises=SessionError|entry=EAsync|callee-raise-crosses=SessionError.opFailureMapped|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes' \
    'raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=no|legacy-machine=IO.Error|ok=yes' \
    'raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=IO.Error|legacy-machine=IO.Error|ok=yes' \
    'raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=SessionError|ok=yes' \
    'raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=no' \
    'raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error' \
    'raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes|extra=x' \
    'entry=EAsync|raises=SessionError|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes' \
    'raises=SessionError|raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes' \
    'raises=|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes'; do
    if ve4_ok "$near"; then
      setup_error "VE4: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the VE4 Then"
    fi
  done
  printf 'VE4 control: the detector accepted a well-formed record and rejected a wrong raise type, a wrong entry tag, a wrong crossed-raise constructor, an unmapped IO.Error or no mapping in the fail slot, a wrong legacy tag, ok=no, a missing or extra field, a reordered field, a duplicated field and an empty value\n'
}

# ve4_cross_ok <flat output> — the cross-raise refusal's detector: the diagnostic balances the
# caller's SessionError against the callee's ConverseError in the raise-type relation and states the
# one-raise-type-per-family boundary. Token presence without the relation or the boundary is rejected.
ve4_cross_ok() {
  local flat="$1"
  case "$flat" in
    *'async: machine-call await'*'crosses raise types:'*'raises `SessionError` while the callee raises `ConverseError`'*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"a machine-call await shares the caller's completion and so requires one raise type per machine family"*) ;;
    *) return 1 ;;
  esac
}

ve4_cross_detector_controls() {
  local good near
  good="error: async: machine-call await \`x\` crosses raise types: \`crossCaller\` raises \`SessionError\` while the callee raises \`ConverseError\` — a machine-call await shares the caller's completion and so requires one raise type per machine family; cross families through the value channel (\`Task.EAsync\` / \`attempt\`) instead"
  ve4_cross_ok "$good" ||
    setup_error "VE4: the cross-refusal detector rejected a well-formed diagnostic" \
      "the detector's own control, not the VE4 Then"
  for near in \
    "error: async: machine-call await \`x\` crosses raise types: \`crossCaller\` raises \`ConverseError\` while the callee raises \`SessionError\` — a machine-call await shares the caller's completion and so requires one raise type per machine family" \
    "error: async: machine-call await \`x\` crosses raise types: \`crossCaller\` raises \`SessionError\` — a machine-call await shares the caller's completion and so requires one raise type per machine family" \
    "error: async: machine-call await \`x\` crosses raise types: \`crossCaller\` raises \`SessionError\` while the callee raises \`ConverseError\`" \
    "error: \`SessionError\` and \`ConverseError\` crossed; cross families through the value channel"; do
    if ve4_cross_ok "$near"; then
      setup_error "VE4: the cross-refusal detector accepted a near miss" \
        "diagnostic: [$near]" \
        "the detector's own control, not the VE4 Then"
    fi
  done
  printf 'VE4 cross control: the cross-refusal detector accepted a well-formed diagnostic and rejected swapped raise types, a missing raise type, a missing boundary statement and tokens without the relation\n'
}

# ve5_ok <record> — the VE5 observations as a detector: the record is exactly the nine fields, the
# typed throw was caught with its constructor observed, the post-try continuation ran on both the
# caught and the success path (and the wildcard spelling), a handler throw reached the outer fail
# channel, the nested inner catch shadowed the outer while the outer caught its re-raise and an
# outer variable sharing the caught binder's name survived, a handler-only-live variable under a
# try with a throwing and an awaiting loop compiled with the handler receiving the right payload
# and the post-try continuation running, the post-loop rest under the same route carried the
# handler-only-live variable, and the four contrast shapes held. Every value is taken from its own
# named field.
ve5_ok() {
  local rec="$1" caught cont reraise nested wp wt wl wc ok
  record_is "$rec" caught handler-continues reraise-to-outer nested-shadow \
    while-payload while-post-try while-post-loop while-controls ok || return 1
  caught="$(field caught "$rec")" || return 1
  cont="$(field handler-continues "$rec")" || return 1
  reraise="$(field reraise-to-outer "$rec")" || return 1
  nested="$(field nested-shadow "$rec")" || return 1
  wp="$(field while-payload "$rec")" || return 1
  wt="$(field while-post-try "$rec")" || return 1
  wl="$(field while-post-loop "$rec")" || return 1
  wc="$(field while-controls "$rec")" || return 1
  ok="$(field ok "$rec")" || return 1
  [ "$caught" = "SessionError" ] || return 1
  [ "$cont" = "yes" ] || return 1
  [ "$reraise" = "yes" ] || return 1
  [ "$nested" = "yes" ] || return 1
  [ "$wp" = "SessionError" ] || return 1
  [ "$wt" = "yes" ] || return 1
  [ "$wl" = "SessionError" ] || return 1
  [ "$wc" = "yes" ] || return 1
  [ "$ok" = "yes" ]
}

ve5_detector_controls() {
  local near
  ve5_ok 'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' ||
    setup_error "VE5: the detector rejected a well-formed record" \
      "the detector's own control, not the VE5 Then"
  for near in \
    'caught=ConverseError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=other|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=no|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=no|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=no|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=clobbered|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=no' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes|extra=x' \
    'handler-continues=yes|caught=SessionError|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=ConverseError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=other|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=no|while-post-loop=SessionError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=no|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=ConverseError|while-controls=yes|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=no|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|ok=yes' \
    'caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes'; do
    if ve5_ok "$near"; then
      setup_error "VE5: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the VE5 Then"
    fi
  done
  printf 'VE5 control: the detector accepted a well-formed record and rejected a wrong caught constructor, a skipped continuation, a swallowed re-raise, flattened nesting, a clobbered shadow, ok=no, a missing or extra field, a reordered field, a duplicated field, an empty value, a wrong while payload, a skipped or failed while post-try continuation, a wrong or missing while post-loop payload and a failed while control\n'
}

# ve6_ok <record> — the VE6 execution-half observations as a detector: the record is exactly the
# four fields, the close-tail throw reached the machine's failure terminal, the enclosing catch did
# not fire, the affirmative control's ordinary try around a typed throw did fire its catch, and ok
# is yes. Every value is taken from its own named field.
ve6_ok() {
  local rec="$1" close catch_not control ok
  record_is "$rec" close-tail-throw catch-did-not-fire control-catch-fired ok || return 1
  close="$(field close-tail-throw "$rec")" || return 1
  catch_not="$(field catch-did-not-fire "$rec")" || return 1
  control="$(field control-catch-fired "$rec")" || return 1
  ok="$(field ok "$rec")" || return 1
  [ "$close" = "terminal" ] || return 1
  [ "$catch_not" = "yes" ] || return 1
  [ "$control" = "yes" ] || return 1
  [ "$ok" = "yes" ]
}

ve6_detector_controls() {
  local near
  ve6_ok "close-tail-throw=terminal|catch-did-not-fire=yes|control-catch-fired=yes|ok=yes" ||
    setup_error "VE6: the detector rejected a well-formed record" \
      "the detector's own control, not the VE6 Then"
  for near in \
    'close-tail-throw=caught|catch-did-not-fire=yes|control-catch-fired=yes|ok=yes' \
    'close-tail-throw=not-terminal|catch-did-not-fire=yes|control-catch-fired=yes|ok=yes' \
    'close-tail-throw=terminal|catch-did-not-fire=no|control-catch-fired=yes|ok=yes' \
    'close-tail-throw=terminal|catch-did-not-fire=yes|control-catch-fired=no|ok=yes' \
    'close-tail-throw=terminal|catch-did-not-fire=yes|control-catch-fired=yes|ok=no' \
    'close-tail-throw=terminal|catch-did-not-fire=yes|control-catch-fired=yes' \
    'close-tail-throw=terminal|catch-did-not-fire=yes|control-catch-fired=yes|ok=yes|extra=x' \
    'catch-did-not-fire=yes|close-tail-throw=terminal|control-catch-fired=yes|ok=yes' \
    'close-tail-throw=terminal|close-tail-throw=terminal|catch-did-not-fire=yes|control-catch-fired=yes|ok=yes' \
    'close-tail-throw=|catch-did-not-fire=yes|control-catch-fired=yes|ok=yes'; do
    if ve6_ok "$near"; then
      setup_error "VE6: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the VE6 Then"
    fi
  done
  printf 'VE6 control: the detector accepted a well-formed record and rejected a non-terminal close-tail value, a fired catch, a silent control, ok=no, a missing or extra field, a reordered field, a duplicated field and an empty value\n'
}

# ve6_dump_block <machine> <dump> — print one generated `step` body block from the dump probe's
# elaboration output, from its header line to the next top-level declaration.
ve6_dump_block() {
  local machine="$1" dump="$2"
  printf '%s\n' "$dump" | awk -v machine="$machine" '
    function is_header(l) {
      return l ~ /^(partial )?def |^opaque |^inductive |^structure |^theorem /
    }
    {
      if (is_header($0)) {
        if ($0 ~ ("^(partial )?def VmErrorsProbeCloseTail\\." machine "\\.step")) { on = 1; print; next }
        if (on) exit
      }
      if (on) print
    }
  '
}

# ve6_state_arm <state> <block> — print one match arm of a generated `step` body, from the line
# carrying `.state` to the next arm or the end of the block.
ve6_state_arm() {
  local state="$1" block="$2"
  printf '%s\n' "$block" | awk -v state="$state" '
    /^  \| / {
      if ($0 ~ ("\\| .*\\." state "([ ]|$)")) { on = 1; print; next }
      on = 0
    }
    on { print }
  '
}

# ve6_dump_ok <dump> — the generated-declaration dump detector: from the two machines' generated
# `step` bodies, the close-tail branch delivers `__asyncDone.fail <typed error>` directly on both
# tail branches while the catch entry state is present in the match but unreached from that branch,
# and the ordinary-throw control's branch jumps to the catch entry state carrying the typed error
# rather than failing directly. Token presence without the relation is rejected.
ve6_dump_ok() {
  local dump="$1" close_block ord_block close_s0 ord_s0 close_flat ord_flat
  close_block="$(ve6_dump_block ve6DumpCloseTail "$dump")" || return 1
  ord_block="$(ve6_dump_block ve6DumpOrdinary "$dump")" || return 1
  [ -n "$close_block" ] || return 1
  [ -n "$ord_block" ] || return 1

  if ! printf '%s\n' "$close_block" | grep -q 'VmErrorsProbeCloseTail\.ve6DumpCloseTail\.St\.s1 '; then
    return 1
  fi
  if ! printf '%s\n' "$ord_block" | grep -q 'VmErrorsProbeCloseTail\.ve6DumpOrdinary\.St\.s1 '; then
    return 1
  fi

  close_s0="$(ve6_state_arm s0 "$close_block" || true)"
  [ -n "$close_s0" ] || return 1
  close_flat="$(printf '%s' "$close_s0" | tr '\n' ' ' | tr -s ' ')"
  if ! printf '%s\n' "$close_flat" | grep -q '__asyncDone\.fail VmErrorsProbeCloseTail\.SessionError\.settlementRefused'; then
    return 1
  fi
  if ! printf '%s\n' "$close_flat" | grep -q '__asyncDone\.fail VmErrorsProbeCloseTail\.SessionError\.opFailureMapped'; then
    return 1
  fi
  if printf '%s\n' "$close_flat" | grep -Eq 've6DumpCloseTail\.St\.s1|ve6DumpCloseTail\.step(\._unsafe_rec)? '; then
    return 1
  fi

  ord_s0="$(ve6_state_arm s0 "$ord_block" || true)"
  [ -n "$ord_s0" ] || return 1
  ord_flat="$(printf '%s' "$ord_s0" | tr '\n' ' ' | tr -s ' ')"
  if ! printf '%s\n' "$ord_flat" | grep -Eq 've6DumpOrdinary\.step(\._unsafe_rec)? .*\.St\.s1 VmErrorsProbeCloseTail\.SessionError\.settlementRefused'; then
    return 1
  fi
  if printf '%s\n' "$ord_flat" | grep -q '__asyncDone\.fail'; then
    return 1
  fi
}

ve6_dump_detector_controls() {
  local good near
  good='def VmErrorsProbeCloseTail.ve6DumpCloseTail.step : T :=
  match st with
  | VmErrorsProbeCloseTail.ve6DumpCloseTail.St.s1 __asyncErr1 __asyncDone =>
    __asyncDone.done ()
  | VmErrorsProbeCloseTail.ve6DumpCloseTail.St.s0 __asyncDone => do
    let accepted ← Runtime.Io.closeRaw c
    if accepted = true then do
      __asyncDone.fail VmErrorsProbeCloseTail.SessionError.settlementRefused
      pure ()
    else do
      __asyncDone.fail VmErrorsProbeCloseTail.SessionError.opFailureMapped
      pure ()
partial def VmErrorsProbeCloseTail.ve6DumpOrdinary.step._unsafe_rec : T :=
  match st with
  | VmErrorsProbeCloseTail.ve6DumpOrdinary.St.s1 __asyncErr1 __asyncDone =>
    __asyncDone.done ()
  | VmErrorsProbeCloseTail.ve6DumpOrdinary.St.s0 __asyncDone =>
    VmErrorsProbeCloseTail.ve6DumpOrdinary.step._unsafe_rec u
      (VmErrorsProbeCloseTail.ve6DumpOrdinary.St.s1 VmErrorsProbeCloseTail.SessionError.settlementRefused __asyncDone)'
  ve6_dump_ok "$good" ||
    setup_error "VE6: the dump detector rejected a well-formed generated dump" \
      "the detector's own control, not the VE6 Then"

  near="${good/      __asyncDone.fail VmErrorsProbeCloseTail.SessionError.opFailureMapped/      VmErrorsProbeCloseTail.ve6DumpCloseTail.step c (VmErrorsProbeCloseTail.ve6DumpCloseTail.St.s1 VmErrorsProbeCloseTail.SessionError.opFailureMapped __asyncDone)}"
  if ve6_dump_ok "$near"; then
    setup_error "VE6: the dump detector accepted a close-tail branch that also jumps to the catch state" \
      "the detector's own control, not the VE6 Then"
  fi
  near="${good/  | VmErrorsProbeCloseTail.ve6DumpCloseTail.St.s1 __asyncErr1 __asyncDone =>/  | VmErrorsProbeCloseTail.ve6DumpCloseTail.St.s9 __asyncErr1 __asyncDone =>}"
  if ve6_dump_ok "$near"; then
    setup_error "VE6: the dump detector accepted a close-tail step with no catch entry state present" \
      "the detector's own control, not the VE6 Then"
  fi
  near="${good/      __asyncDone.fail VmErrorsProbeCloseTail.SessionError.settlementRefused/      VmErrorsProbeCloseTail.ve6DumpCloseTail.step c (VmErrorsProbeCloseTail.ve6DumpCloseTail.St.s1 VmErrorsProbeCloseTail.SessionError.settlementRefused __asyncDone)}"
  if ve6_dump_ok "$near"; then
    setup_error "VE6: the dump detector accepted a close-tail branch that jumps instead of failing directly" \
      "the detector's own control, not the VE6 Then"
  fi
  near="${good/VmErrorsProbeCloseTail.ve6DumpOrdinary.step._unsafe_rec u
      (VmErrorsProbeCloseTail.ve6DumpOrdinary.St.s1 VmErrorsProbeCloseTail.SessionError.settlementRefused __asyncDone)/__asyncDone.fail VmErrorsProbeCloseTail.SessionError.settlementRefused}"
  if ve6_dump_ok "$near"; then
    setup_error "VE6: the dump detector accepted an ordinary-throw control that fails directly instead of jumping" \
      "the detector's own control, not the VE6 Then"
  fi
  near="${good/(VmErrorsProbeCloseTail.ve6DumpOrdinary.St.s1 VmErrorsProbeCloseTail.SessionError.settlementRefused __asyncDone)/(VmErrorsProbeCloseTail.ve6DumpOrdinary.St.s1 __asyncDone)}"
  if ve6_dump_ok "$near"; then
    setup_error "VE6: the dump detector accepted an ordinary-throw jump that does not carry the typed error" \
      "the detector's own control, not the VE6 Then"
  fi
  printf 'VE6 dump control: the dump detector accepted a well-formed generated dump and rejected a close-tail branch that also jumps to the catch state, a close-tail step with no catch entry state, a close-tail branch that jumps instead of failing directly, an ordinary-throw control that fails directly instead of jumping, and a jump that does not carry the typed error\n'
}

# ve7_ok <record> — the VE7 observations as a detector: the record is exactly the seven fields, the
# probe's own executed `.ok`/`.error` match-arm counts are positive and the raise form's count is
# strictly below the value-Except form's, both forms' semantic traces are equal, both typed
# refusals were caught with their constructors, one recovery was handled, the transport abort is
# tagged aborted with its IO.Error reason, and ok is yes. Every value is taken from its own named
# field.
ve7_ok() {
  local rec="$1" value raise traces refusals recovery abort ok
  record_is "$rec" value raise traces-equal refusals-caught recovery abort ok || return 1
  value="$(field value "$rec")" || return 1
  raise="$(field raise "$rec")" || return 1
  traces="$(field traces-equal "$rec")" || return 1
  refusals="$(field refusals-caught "$rec")" || return 1
  recovery="$(field recovery "$rec")" || return 1
  abort="$(field abort "$rec")" || return 1
  ok="$(field ok "$rec")" || return 1
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || return 1
  [[ "$raise" =~ ^[1-9][0-9]*$ ]] || return 1
  [ "$raise" -lt "$value" ] || return 1
  [ "$traces" = "yes" ] || return 1
  [ "$refusals" = "2" ] || return 1
  [ "$recovery" = "1" ] || return 1
  [ "$abort" = "aborted:IO.Error" ] || return 1
  [ "$ok" = "yes" ]
}

ve7_detector_controls() {
  local near
  ve7_ok "value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes" ||
    setup_error "VE7: the detector rejected a well-formed record" \
      "the detector's own control, not the VE7 Then"
  for near in \
    'value=5|raise=5|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=3|raise=11|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=3|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=0|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=0|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=eleven|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=three|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=no|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=maybe|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=1|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=3|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=0|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=0|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=2|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:SessionError|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error:extra|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=IO.Error|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=error:SessionError|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=ok|ok=yes' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=no' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error' \
    'value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes|extra=x' \
    'raise=3|value=11|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|value=11|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=|raise=3|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes' \
    'value=11|raise=|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes'; do
    if ve7_ok "$near"; then
      setup_error "VE7: the detector accepted a near miss" \
        "record: [$near]" \
        "the detector's own control, not the VE7 Then"
    fi
  done
  printf 'VE7 control: the detector accepted a well-formed record and rejected equal counts, reversed counts, zero or non-numeric counts, unequal traces, a refusal count other than 2, a recovery count other than 1, an abort tagged with the raise type or wrong channel or missing reason, ok=no, a missing or extra field, a reordered field, a duplicated field and an empty count\n'
}

# vm_ctor_pattern — every fully-qualified VM constructor name the compat sweep removes outside
# LeanIn/Runtime/VM.lean (plan Part 3).
vm_ctor_pattern='Runtime\.VM\.(pure|recvE|recvTimeoutE|sendE|sendAllE|closeE|sleepE|ioLeaf|throwE|tryE|abortE|tryAbortE|scopeE|empty)\b'

# vm_ctor_census_lines — the constructor-census detector over "<path>:<line>:<content>" records on
# stdin: print each record naming a fully-qualified VM constructor outside
# LeanIn/Runtime/VM.lean, one hit per line. No matches is the empty output with status 0; callers
# count the result rather than leaving grep's no-match status to `set -euo pipefail`.
vm_ctor_census_lines() {
  local rec
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    case "$rec" in
      LeanIn/Runtime/VM.lean:*) continue ;;
    esac
    if printf '%s\n' "$rec" | grep -Eq "$vm_ctor_pattern"; then
      printf '%s\n' "$rec"
    fi
  done
}

# ve2_detector_controls — the VE2 constructor-census detector's own controls: the known
# Control.lean:5517 hit is accepted and printed, and near misses — the repaired dot form, VMOf
# instead of VM, a longer name sharing a constructor prefix, a non-constructor combinator, an
# empty-prefixed name, and a match inside Runtime/VM.lean — are rejected. A control that does not
# hold is a fixture defect, never the VE2 Then.
ve2_detector_controls() {
  local hit got near
  hit='LeanIn/Test/Control.lean:5517:    (LeanIn.Runtime.VM.tryE (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit) fun _ => return ())'
  got="$(printf '%s\n' "$hit" | vm_ctor_census_lines)"
  if [ "$got" != "$hit" ]; then
    setup_error "VE2: the constructor census detector missed the known Control.lean:5517 hit" \
      "expected: $hit" \
      "observed: ${got:-<none>}" \
      "the detector's own control, not the VE2 Then"
  fi
  for near in \
    'LeanIn/Test/Control.lean:5517:    (.tryE (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit) fun _ => return ())' \
    'LeanIn/Test/Control.lean:100:    LeanIn.Runtime.VMOf.tryE x' \
    'LeanIn/Test/Control.lean:100:    LeanIn.Runtime.VM.tryExt x' \
    'LeanIn/Test/Control.lean:100:    LeanIn.Runtime.VM.tryAbort x' \
    'LeanIn/Test/Control.lean:100:    LeanIn.Runtime.VM.run x' \
    'LeanIn/Test/Control.lean:100:    LeanIn.Runtime.VM.emptyValue x' \
    'LeanIn/Runtime/VM.lean:50:    LeanIn.Runtime.VM.throwE x'; do
    got="$(printf '%s\n' "$near" | vm_ctor_census_lines)"
    if [ -n "$got" ]; then
      setup_error "VE2: the constructor census detector accepted a near miss" \
        "record: [$near]" \
        "reported: [$got]" \
        "the detector's own control, not the VE2 Then"
    fi
  done
  printf 'VE2 control: the constructor census detector accepted the known Control.lean:5517 hit and rejected the repaired dot form, VMOf, a longer constructor prefix, a non-constructor combinator, an empty-prefixed name and a match inside Runtime/VM.lean\n'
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
  local lane_handoff_lib="$repo_root/.lake/build/lib/liblane_handoff_common.a"
  local spsc_handoff_lib="$repo_root/.lake/build/lib/liblane_handoff_spsc.a"
  local sync_core_lib="$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
  local file_core_lib="$repo_root/leanin-core/.lake/build/lib/libfile_core.a"
  local core_export_lib="$repo_root/leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export"
  local mpsc_handoff_lib="$repo_root/.lake/build/lib/liblane_handoff_mpsc.a"
  local stream_job_lib="$repo_root/.lake/build/lib/libstream_job.a"
  timeout "$build_watchdog_seconds" lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_spsc sync_core file_core lane_handoff_mpsc stream_job @leanin-core/LeanInCore:static.export \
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
  [ -f "$lane_handoff_lib" ] ||
    setup_error "$label: missing lane-handoff shim archive: $lane_handoff_lib" "run: lake build lane_handoff_common"
  [ -f "$spsc_handoff_lib" ] ||
    setup_error "$label: missing SPSC handoff shim archive: $spsc_handoff_lib" "run: lake build lane_handoff_spsc"
  [ -f "$sync_core_lib" ] ||
    setup_error "$label: missing native sync core archive: $sync_core_lib" "run: lake build sync_core"
  [ -f "$file_core_lib" ] ||
    setup_error "$label: missing native file core archive: $file_core_lib" "run: lake build file_core"
  [ -f "$core_export_lib" ] ||
    setup_error "$label: missing core exported Lean archive: $core_export_lib" "run: lake build LeanIn:static"
  [ -f "$mpsc_handoff_lib" ] ||
    setup_error "$label: missing MPSC handoff shim archive: $mpsc_handoff_lib" "run: lake build lane_handoff_mpsc"
  [ -f "$stream_job_lib" ] ||
    setup_error "$label: missing stream-job shim archive: $stream_job_lib" "run: lake build stream_job"
  loader_so="$tmp/lp-loader.so"
  status=0
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader_so" \
    -Wl,--whole-archive "$leanin_lib" "$core_export_lib" -Wl,--no-whole-archive "$netuv_lib" "$pinned_lib" "$stream_job_lib" "$lane_handoff_lib" "$spsc_handoff_lib" "$sync_core_lib" "$file_core_lib" "$mpsc_handoff_lib" -luv -pthread \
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

check_ve4() {
  local status=0 cross_out="" cross_flat=""
  build_library VE4
  elaborate_probe VE4
  build_loader VE4
  run_probe_case VE4 VE4
  extract_record VE4 VE4
  ve4_detector_controls
  if ! ve4_ok "$record_line"; then
    then_failed "VE4 Then: the completion-ε record does not hold" \
      "record: vmerrors|case=VE4|$record_line" \
      "expected raises=SessionError, entry=EAsync, callee-raise-crosses=yes, op-fail-mapped=yes, legacy-machine=IO.Error and ok=yes, each in its own named field"
  fi

  ve4_cross_detector_controls
  status=0
  cross_out="$(timeout "$build_watchdog_seconds" lake env lean tests/vm-errors-probe-crossE.lean 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "VE4: the cross-raise probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -eq 0 ]; then
    then_failed "VE4 Then: the cross-raise machine-call await elaborated instead of being refused" \
      "expected a nonzero elaboration refusal from tests/vm-errors-probe-crossE.lean" \
      "output: $(printf '%s' "$cross_out" | head -c 600)"
  fi
  cross_flat="$(tr '\n' ' ' <<<"$cross_out" | tr -s ' ')"
  if ! ve4_cross_ok "$cross_flat"; then
    then_failed "VE4 Then: the cross-raise refusal does not name both raise types and the one-raise-type-per-family boundary" \
      "expected: the diagnostic binds raises SessionError against callee raises ConverseError and states the boundary" \
      "output: $(printf '%s' "$cross_out" | head -c 800)"
  fi
  printf 'VE4 ok: vmerrors|case=VE4|%s — the typed raise crosses a same-ε machine-call await unchanged, the awaited leaf IO.Error maps once through IntoRaise at the fail slot, the legacy machine keeps Task.EAsync IO.Error, and a cross-ε machine-call await is refused naming both raise types and the boundary\n' "$record_line"
}

check_ve5() {
  build_library VE5
  elaborate_probe VE5
  build_loader VE5
  run_probe_case VE5 VE5
  extract_record VE5 VE5
  ve5_detector_controls
  if ! ve5_ok "$record_line"; then
    then_failed "VE5 Then: the doTry catch/continuation/re-raise/nesting/shadow/while record does not hold" \
      "record: vmerrors|case=VE5|$record_line" \
      "expected caught=SessionError, handler-continues=yes, reraise-to-outer=yes, nested-shadow=yes, while-payload=SessionError, while-post-try=yes, while-post-loop=SessionError, while-controls=yes and ok=yes, each in its own named field"
  fi
  printf 'VE5 ok: vmerrors|case=VE5|%s — a typed throw is caught with its constructor observed, the post-try continuation runs on both paths, a handler throw reaches the outer fail channel, nested trys shadow with the outer catching the inner handler re-raise, an outer same-named variable survives the caught binder, a handler-only-live variable under a throwing and an awaiting loop compiles and routes to the handler with the post-try continuation running, the post-loop rest carries it under the same route, and the four contrast shapes are affirmative controls\n' "$record_line"
}

check_ve6() {
  local status=0 dump_out="" dump_status=0
  build_library VE6

  dump_status=0
  dump_out="$(timeout "$build_watchdog_seconds" lake env lean tests/vm-errors-probe-closeTail.lean 2>&1)" || dump_status=$?
  if [ "$dump_status" -eq 124 ]; then
    setup_error "VE6: the generated-declaration dump probe elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$dump_status" -ne 0 ]; then
    then_failed "VE6 Then: the generated-declaration dump probe did not elaborate (the close-tail dump or the unchanged try-inside-close-tail refusal assertion failed)" \
      "$(tail -n 40 <<<"$dump_out")"
  fi
  ve6_dump_detector_controls
  if ! ve6_dump_ok "$dump_out"; then
    then_failed "VE6 Then: the generated step bodies do not show the close-tail throw failing directly with the catch state unreached while the ordinary-throw control jumps to the catch state" \
      "dump output (tail): $(tail -n 60 <<<"$dump_out")"
  fi
  printf 'VE6 dump ok: close-tail branch delivers __asyncDone.fail directly with the catch entry state present but unreached; ordinary-throw control jumps to the catch state; try inside a close tail is refused\n'

  # The execution half needs a real carrier loop: `lake env lean --run` does not run the
  # compiled `private initialize` globals behind `CarrierLoop` (`carrierLoops` is null and
  # `withCarrierLoop` faults before starting the loop), so the same probe file is compiled and
  # linked as a native caller, the repository's established route for `withCarrierLoop`
  # (`tests/clock-live-cancel-contract.sh`).
  local probe_c="$tmp/vm-errors-probe.c" probe_exe="$tmp/vm-errors-probe"
  local probe_status=0
  timeout "$build_watchdog_seconds" lake build LeanIn:static netuv pinned_cell \
    >"$tmp/ve6-static.log" 2>&1 || probe_status=$?
  if [ "$probe_status" -eq 124 ]; then
    setup_error "VE6: the native probe's link inputs did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$probe_status" -ne 0 ]; then
    setup_error "VE6: the native probe's link inputs did not build" \
      "$(tail -n 20 "$tmp/ve6-static.log")"
  fi
  probe_status=0
  timeout "$build_watchdog_seconds" lake env lean -c "$probe_c" tests/vm-errors-probe.lean \
    >"$tmp/ve6-probe-compile.log" 2>&1 || probe_status=$?
  if [ "$probe_status" -eq 124 ]; then
    setup_error "VE6: the native probe compile did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$probe_status" -ne 0 ]; then
    then_failed "VE6 Then: the probe did not elaborate against the public surfaces" \
      "$(tail -n 40 "$tmp/ve6-probe-compile.log")"
  fi
  [ -s "$probe_c" ] || setup_error "VE6: the compiled probe produced no C output"
  probe_status=0
  timeout 300 lake env leanc -o "$probe_exe" "$probe_c" \
    -L .lake/build/lib -lleanin_LeanIn -lnetuv -lpinned_cell -luv \
    >"$tmp/ve6-probe-link.log" 2>&1 || probe_status=$?
  if [ "$probe_status" -eq 124 ]; then
    setup_error "VE6: the native probe link did not finish within 300s"
  fi
  if [ "$probe_status" -ne 0 ]; then
    setup_error "VE6: the native probe did not link" \
      "$(tail -n 20 "$tmp/ve6-probe-link.log")"
  fi
  [ -x "$probe_exe" ] || setup_error "VE6: the native probe executable was not produced"
  probe_status=0
  probe_out="$(timeout "$watchdog_seconds" "$probe_exe" VE6 2>&1)" || probe_status=$?
  if [ "$probe_status" -eq 124 ]; then
    setup_error "VE6: the native probe did not finish within ${watchdog_seconds}s" \
      "the bounded invocation produced no record, so nothing is asserted"
  fi
  if [ "$probe_status" -ne 0 ]; then
    setup_error "VE6: the native probe did not complete after it compiled and linked" "$probe_out"
  fi
  extract_record VE6 VE6
  ve6_detector_controls
  if ! ve6_ok "$record_line"; then
    then_failed "VE6 Then: the close-tail terminality record does not hold" \
      "record: vmerrors|case=VE6|$record_line" \
      "expected close-tail-throw=terminal, catch-did-not-fire=yes, control-catch-fired=yes and ok=yes, each in its own named field"
  fi
  printf 'VE6 ok: vmerrors|case=VE6|%s — a close-tail throw reaches the machine fail slot while the enclosing catch does not fire, and the ordinary-throw control catches\n' "$record_line"
}

check_ve7() {
  local value_n raise_n value_count raise_count value_boundaries raise_boundaries value_trace raise_trace b
  build_library VE7
  elaborate_probe VE7
  build_loader VE7
  run_probe_case VE7 VE7
  extract_record VE7 VE7
  ve7_detector_controls
  if ! ve7_ok "$record_line"; then
    then_failed "VE7 Then: the match-count collapse record does not hold" \
      "record: vmerrors|case=VE7|$record_line" \
      "expected positive value/raise counts with raise < value, traces-equal=yes, refusals-caught=2, recovery=1, abort=aborted:IO.Error and ok=yes, each in its own named field"
  fi
  value_n="$(field value "$record_line")" ||
    then_failed "VE7 Then: the record has no value count" "record: $record_line"
  raise_n="$(field raise "$record_line")" ||
    then_failed "VE7 Then: the record has no raise count" "record: $record_line"
  value_count="$(grep -c '^vmerrors-detail|case=VE7|form=value|boundary=' <<<"$probe_out" || true)"
  raise_count="$(grep -c '^vmerrors-detail|case=VE7|form=raise|boundary=' <<<"$probe_out" || true)"
  if [ "$value_count" -ne "$value_n" ] || [ "$raise_count" -ne "$raise_n" ]; then
    then_failed "VE7 Then: the probe's executed boundary list does not match its own counted match arms" \
      "record counts: value=$value_n raise=$raise_n" \
      "detail boundary lines: value=$value_count raise=$raise_count"
  fi
  value_boundaries="$(grep '^vmerrors-detail|case=VE7|form=value|boundary=' <<<"$probe_out" |
    sed 's/^.*boundary=//' | paste -sd, -)"
  raise_boundaries="$(grep '^vmerrors-detail|case=VE7|form=raise|boundary=' <<<"$probe_out" |
    sed 's/^.*boundary=//' | paste -sd, -)"
  for b in submit-effect-decode submit-step-dispatch settle-effect-decode settle-step-dispatch \
    parse-effect-decode parse-step-dispatch drain-effect-decode drain-step-dispatch \
    teardown-effect-decode teardown-step-dispatch top-cell-decode; do
    case ",$value_boundaries," in
      *",$b,"*) ;;
      *) then_failed "VE7 Then: the value-form boundary list omits $b" "value boundaries: $value_boundaries" ;;
    esac
  done
  for b in drain-attempt-outcome-decode teardown-attempt-outcome-decode session-spawn-cell-decode; do
    case ",$raise_boundaries," in
      *",$b,"*) ;;
      *) then_failed "VE7 Then: the raise-form boundary list omits $b" "raise boundaries: $raise_boundaries" ;;
    esac
  done
  value_trace="$(grep '^VE7 value-trace=' <<<"$probe_out" | sed 's/^VE7 value-trace=//')"
  raise_trace="$(grep '^VE7 raise-trace=' <<<"$probe_out" | sed 's/^VE7 raise-trace=//')"
  expected_trace='submit:submitted|settle:refused:SessionError.settlementRefused:recovered|parse:parsed|drain:aborted:IO.Error|teardown:refused:ConverseError.teardownWithOpenStretch'
  if [ -z "$value_trace" ] || [ "$value_trace" != "$raise_trace" ]; then
    then_failed "VE7 Then: the probe's printed semantic traces differ or are absent" \
      "value trace: [$value_trace]" \
      "raise trace: [$raise_trace]"
  fi
  if [ "$value_trace" != "$expected_trace" ]; then
    then_failed "VE7 Then: the probe's semantic trace is not the scripted session's trace" \
      "expected trace: [$expected_trace]" \
      "observed trace: [$value_trace]"
  fi
  printf 'VE7 ok: vmerrors|case=VE7|%s — value-form executed %s boundaries [%s]; raise-form executed %s boundaries [%s]; identical trace [%s]\n' \
    "$record_line" "$value_n" "$value_boundaries" "$raise_n" "$raise_boundaries" "$value_trace"
}

check_ve2() {
  local status=0 census_raw hit_text dual_raw old_raw old_count line vmof_line="" vmb_line=""
  local -a hit_lines=() dual_lines=()

  ve2_detector_controls

  # Constructor-name census: grep exits 1 on zero raw matches, so the status is counted
  # explicitly rather than left to `set -euo pipefail`.
  status=0
  census_raw="$(grep -rnE "$vm_ctor_pattern" LeanIn --include='*.lean' || status=$?)"
  case "$status" in
    0 | 1) ;;
    *) setup_error "VE2: the constructor census could not run" "grep exit status $status" ;;
  esac
  hit_text=""
  if [ -n "$census_raw" ]; then
    hit_text="$(printf '%s\n' "$census_raw" | vm_ctor_census_lines)"
  fi
  if [ -n "$hit_text" ]; then
    mapfile -t hit_lines <<<"$hit_text"
  fi
  if [ "${#hit_lines[@]}" -ne 0 ]; then
    then_failed "VE2 Then: fully-qualified VM constructor names remain outside LeanIn/Runtime/VM.lean" \
      "hits: ${#hit_lines[@]} (expected 0)" \
      "${hit_lines[@]}"
  fi

  # Dual-path census: the VMOf inductive and the VM abbrev, exactly two lines.
  status=0
  dual_raw="$(grep -rn "inductive VMOf\|abbrev VM\b" LeanIn/Runtime/VM.lean || status=$?)"
  case "$status" in
    0 | 1) ;;
    *) setup_error "VE2: the dual-path census could not run" "grep exit status $status" ;;
  esac
  if [ -n "$dual_raw" ]; then
    mapfile -t dual_lines <<<"$dual_raw"
  fi
  if [ "${#dual_lines[@]}" -ne 2 ]; then
    then_failed "VE2 Then: the dual-path census does not show exactly two lines (the VMOf inductive and the VM abbrev)" \
      "hits: ${#dual_lines[@]} (expected 2)" \
      "${dual_lines[@]}"
  fi
  for line in "${dual_lines[@]}"; do
    case "$line" in
      *":inductive VMOf "*) vmof_line="$line" ;;
      *":abbrev VM "*) vmb_line="$line" ;;
    esac
  done
  if [ -z "$vmof_line" ] || [ -z "$vmb_line" ]; then
    then_failed "VE2 Then: the dual-path census does not pin both the VMOf inductive and the VM abbrev" \
      "expected: one 'inductive VMOf' line and one 'abbrev VM' line" \
      "${dual_lines[@]}"
  fi

  # Old inductive count: grep -c exits 1 when the count is zero; the count is read explicitly.
  status=0
  old_raw="$(grep -rc "^inductive VM " LeanIn/Runtime/VM.lean || status=$?)"
  case "$status" in
    0 | 1) ;;
    *) setup_error "VE2: the old-inductive census could not run" "grep exit status $status" ;;
  esac
  old_count="${old_raw##*:}"
  if ! [[ "$old_count" =~ ^[0-9]+$ ]]; then
    setup_error "VE2: the old-inductive census did not return a count" "observed: [$old_raw]"
  fi
  if [ "$old_count" -ne 0 ]; then
    then_failed "VE2 Then: an old-named inductive 'VM' survives in LeanIn/Runtime/VM.lean" \
      "count: $old_count (expected 0)" \
      "$old_raw"
  fi

  # Build-evidence half: the sweep-touched exes elaborate and link.
  status=0
  timeout "$build_watchdog_seconds" lake build vmScope controls defuncEcho drainDeadline scopeCancel stopDeadline \
    >"$tmp/ve2-build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "VE2: the sweep-touched exe build did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "VE2: the sweep-touched exes did not build" \
      "$(tail -n 20 "$tmp/ve2-build.log")"
  fi

  printf 'VE2 ok: constructor census 0 hits outside LeanIn/Runtime/VM.lean; dual-path hits: %s | %s; ^inductive VM  count 0; built vmScope controls defuncEcho drainDeadline scopeCancel stopDeadline\n' \
    "$vmof_line" "$vmb_line"
}

# --- VE11 helpers ----------------------------------------------------------

# ve11_block <header-regex> <text> — print one top-level declaration block from a '#print' dump,
# from its header line through the line before the next top-level declaration.
ve11_block() {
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

# ve11_trim <text> — strip leading and trailing whitespace.
ve11_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# ve11_flat <text> — collapse newlines and runs of spaces to one line with one space between tokens.
ve11_flat() {
  printf '%s\n' "$1" | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//'
}

# ve11_parts <type-text> — print the trimmed alternatives of an arrow type, one per line.
ve11_parts() {
  printf '%s\n' "$1" | sed 's/ → /\n/g' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# ve11_ctor_line <flattened-constructor-signature> — print one constructor as state<TAB>type...
ve11_ctor_line() {
  local sig="$1" name state rest t
  local -a types=()
  name="${sig%% : *}"
  state="${name##*.St.}"
  rest="${sig#* : }"
  mapfile -t types < <(ve11_parts "$rest")
  printf '%s' "$state"
  for t in "${types[@]}"; do printf '\t%s' "$(ve11_trim "$t")"; done
  printf '\n'
}

# ve11_ctors <st-block> — print each constructor signature as state<TAB>type..., joining a wrapped
# constructor line back onto one line.
ve11_ctors() {
  local st="$1" cur="" line
  while IFS= read -r line || [ -n "$line" ]; do
    line="$(ve11_trim "$line")"
    if [[ "$line" =~ [.]St[.]s([0-9]+)[[:space:]]*: ]]; then
      if [ -n "$cur" ]; then ve11_ctor_line "$cur"; fi
      cur="$line"
    elif [ -n "$cur" ] && [ -n "$line" ]; then
      cur="$cur $line"
    fi
  done < <(printf '%s\n' "$st")
  if [ -n "$cur" ]; then ve11_ctor_line "$cur"; fi
}

ve11_st_block() { # <machine> <dump>
  ve11_block "^(private )?inductive VmErrorsProbeVE11[.]$1[.]St([ ]|\$)" "$2"
}

ve11_step_block() { # <machine> <dump>
  local m="$1" dump="$2" b=""
  b="$(ve11_block "^partial def VmErrorsProbeVE11[.]${m}[.]step[.]_unsafe_rec([ ]|\$)" "$dump")"
  if [ -z "$b" ]; then
    b="$(ve11_block "^(private )?def VmErrorsProbeVE11[.]${m}[.]step([ ]|\$)" "$dump")"
  fi
  printf '%s' "$b"
}

ve11_run_block() { # <machine> <dump>
  ve11_block "^(private )?def VmErrorsProbeVE11[.]$1[.]run([ ]|\$)" "$2"
}

ve11_arm() { # <state> <step-block>
  local state="$1" block="$2"
  printf '%s\n' "$block" | awk -v state="$state" '
    /^  \| / {
      if ($0 ~ ("[.]St[.]" state "([ ]|$)")) { on = 1; print; next }
      on = 0
    }
    on { print }
  '
}

ve11_arm_vars() { # <state> <arm>
  local state="$1" arm="$2" line rest vars
  line="${arm%%$'\n'*}"
  rest="${line#*| }"
  case "$rest" in
    *".St.${state} "*) vars="${rest#*.St.$state }" ;;
    *) return 1 ;;
  esac
  case "$vars" in
    *"=>"*) ;;
    *) return 1 ;;
  esac
  vars="${vars%%=>*}"
  vars="$(ve11_flat "$vars")"
  [ -n "$vars" ] || return 1
  printf '%s' "$vars"
}

ve11_arm_body() { # <arm>
  local flat
  flat="$(ve11_flat "$1")" || return 1
  case "$flat" in
    *" => "*) printf '%s' "${flat#* => }" ;;
    *) return 1 ;;
  esac
}

# ve11_completion_ok <block> — CompletionOf has exactly the done and fail fields, in that order.
ve11_completion_ok() {
  local block="$1"
  local -a fields=()
  local -a want=(
    "LeanIn.Async.CompletionOf.done : α → IO Unit"
    "LeanIn.Async.CompletionOf.fail : ε → IO Unit"
  )
  mapfile -t fields < <(printf '%s\n' "$block" | awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    { line = trim($0) }
    line == "fields:" { on = 1; next }
    on && line == "constructor:" { on = 0; next }
    on && line != "" { print line }
  ')
  [ "${#fields[@]}" -eq 2 ] || return 1
  [ "${fields[0]}" = "${want[0]}" ] || return 1
  [ "${fields[1]}" = "${want[1]}" ] || return 1
}

# ve11_state0_args_ok <machine> <flattened-body> <arg1> <arg2> — the St.s0 construction passes
# exactly the two named arguments in field order.
ve11_state0_args_ok() {
  local m="$1" body="$2" a1="$3" a2="$4" target after argstr
  local -a args=()
  target="VmErrorsProbeVE11.$m.St.s0"
  case "$body" in
    *"$target "*) ;;
    *) return 1 ;;
  esac
  after="${body#*"$target "}"
  case "$after" in
    *")"*) argstr="$(printf '%s' "$after" | cut -d')' -f1)" ;;
    *) return 1 ;;
  esac
  read -r -a args <<<"$(ve11_trim "$argstr")"
  [ "${#args[@]}" -eq 2 ] || return 1
  [ "${args[0]}" = "$a1" ] && [ "${args[1]}" = "$a2" ] || return 1
}

# ve11_call_args <target> <flattened-text> — print each argument of the target application on its
# own line, respecting balanced brace/paren groups.
ve11_call_args() {
  local target="$1" flat="$2"
  printf '%s\n' "$flat" | awk -v target="$target" '
    function skip_ws(s, i, n) { while (i <= n && substr(s, i, 1) == " ") i++; return i }
    function skip_group(s, i, n, op, cl, depth, c) {
      depth = 0
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == op) depth++
        else if (c == cl) {
          depth--
          if (depth == 0) return i + 1
        }
        i++
      }
      return 0
    }
    {
      s = $0; n = length(s); pos = 0; search = 1
      while (search <= n) {
        idx = index(substr(s, search), target)
        if (idx == 0) break
        cand = search + idx - 1
        before = (cand > 1) ? substr(s, cand - 1, 1) : ""
        after = substr(s, cand + length(target), 1)
        if (before !~ /[A-Za-z0-9_.]/ && after !~ /[A-Za-z0-9_]/) { pos = cand; break }
        search = cand + length(target)
      }
      if (pos == 0) exit 1
      i = skip_ws(s, pos + length(target), n)
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == "{" || c == "(" || c == "[") {
          cl = (c == "{") ? "}" : (c == "(") ? ")" : "]"
          j = skip_group(s, i, n, c, cl)
          if (j == 0) exit 2
          print substr(s, i, j - i)
          i = j
        } else {
          start = i
          while (i <= n && substr(s, i, 1) != " ") i++
          print substr(s, start, i - start)
        }
        i = skip_ws(s, i, n)
      }
    }
  '
}

# ve11_run_ok <machine> <run-block> <conn-type> — the public runner keeps the completion parameter
# with no AbortDestination parameter and seeds state 0 with __asyncDone and the unscoped destination.
ve11_run_ok() {
  local m="$1" block="$2" conn_ty="$3" flat prefix sigbody sig body
  local -a parts=()
  local done_ty="LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit"
  flat="$(ve11_flat "$block")"
  [ -n "$flat" ] || return 1
  prefix="${flat%% : *}"
  case "$prefix" in
    "def VmErrorsProbeVE11.$m.run" | "private def VmErrorsProbeVE11.$m.run") ;;
    *) return 1 ;;
  esac
  sigbody="${flat#* : }"
  case "$sigbody" in
    *" := "*) ;;
    *) return 1 ;;
  esac
  sig="${sigbody%% := *}"
  body="${sigbody#* := }"
  mapfile -t parts < <(ve11_parts "$sig")
  [ "${#parts[@]}" -eq 5 ] || return 1
  [ "${parts[0]}" = "[LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError]" ] || return 1
  [ "${parts[1]}" = "[LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]" ] || return 1
  [ "${parts[2]}" = "$conn_ty" ] || return 1
  [ "${parts[3]}" = "$done_ty" ] || return 1
  [ "${parts[4]}" = "IO Unit" ] || return 1
  case "$body" in
    *"__asyncAbort"*) return 1 ;;
    *"__asyncDone =>"*) ;;
    *) return 1 ;;
  esac
  case "$body" in
    *".step "*" { } "*) ;;
    *) return 1 ;;
  esac
  ve11_state0_args_ok "$m" "$body" "__asyncDone" "LeanIn.Async.AbortDestination.unscoped"
}

# ve11_abort_usage_ok <declaration-block> — __asyncAbort is never applied as a function and never
# delivered to the typed fail channel or a directly failing completion record.
ve11_abort_usage_ok() {
  local block="$1"
  if printf '%s\n' "$block" | grep -Eq '__asyncAbort[[:space:]]+[A-Za-z_(]'; then return 1; fi
  if printf '%s\n' "$block" | grep -Eq '__asyncAbort[.]'; then return 1; fi
  if printf '%s\n' "$block" | grep -Eq '__asyncDone[.]fail.*__asyncAbort'; then return 1; fi
  if printf '%s\n' "$block" | grep -Eq 'fail := __asyncAbort|fail := fun [A-Za-z_][A-Za-z0-9_]* => __asyncAbort'; then return 1; fi
}

# ve11_st_step_ok <machine> <st-block> <step-block> — every generated state constructor carries
# exactly one completion field and one abort-destination field in order; every step arm binds them
# in field order; every in-step constructor jump passes both in field order.
ve11_st_step_ok() {
  local m="$1" st="$2" step="$3" ctline state ret done_ty abort_ty nparts nfields idx f arm_count
  local -a parts=()
  local -A counts=()
  done_ty="LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit"
  abort_ty="LeanIn.Async.AbortDestination"
  while IFS= read -r ctline; do
    [ -n "$ctline" ] || continue
    IFS=$'\t' read -r -a parts <<<"$ctline"
    state="${parts[0]}"
    [ -n "$state" ] || return 1
    [ -z "${counts[$state]+x}" ] || return 1
    nparts=${#parts[@]}
    [ "$nparts" -ge 4 ] || return 1
    ret="${parts[$((nparts - 1))]}"
    [ "$ret" = "VmErrorsProbeVE11.$m.St" ] || return 1
    nfields=$((nparts - 2))
    [ "$nfields" -ge 2 ] && [ "$nfields" -le 3 ] || return 1
    [ "${parts[$((nparts - 3))]}" = "$done_ty" ] || return 1
    [ "${parts[$((nparts - 2))]}" = "$abort_ty" ] || return 1
    for ((idx = 1; idx <= nparts - 4; idx++)); do
      f="${parts[$idx]}"
      [ "$f" != "$done_ty" ] && [ "$f" != "$abort_ty" ] || return 1
      [ "$f" = "VmErrorsProbeVE11.SessionError" ] || return 1
    done
    counts["$state"]="$nfields"
  done < <(ve11_ctors "$st")
  [ "${#counts[@]}" -ge 1 ] || return 1
  case "$m" in
    ve11Caller | ve11ThrowInTry | ve11CloseTail)
      [ -n "${counts[s1]+x}" ] || return 1
      ;;
  esac
  arm_count="$(printf '%s\n' "$step" | grep -Ec '^  \| .*[.]St[.]s[0-9]+ ' || true)"
  [ "$arm_count" -eq "${#counts[@]}" ] || return 1
  local arm vars body rest jstate jafter jargstr
  local -a varr=() jargs=()
  for state in "${!counts[@]}"; do
    arm="$(ve11_arm "$state" "$step")"
    [ -n "$arm" ] || return 1
    vars="$(ve11_arm_vars "$state" "$arm")" || return 1
    read -r -a varr <<<"$vars"
    [ "${#varr[@]}" -eq "${counts[$state]}" ] || return 1
    [ "${varr[${#varr[@]}-2]}" = "__asyncDone" ] || return 1
    [ "${varr[${#varr[@]}-1]}" = "__asyncAbort" ] || return 1
    if [ "${counts[$state]}" -eq 3 ]; then
      [ "${varr[0]}" != "__asyncDone" ] && [ "${varr[0]}" != "__asyncAbort" ] || return 1
    fi
    body="$(ve11_arm_body "$arm")" || return 1
    rest="$body"
    while [[ "$rest" == *".St."* ]]; do
      rest="${rest#*".St."}"
      jstate="${rest%% *}"
      [[ "$jstate" =~ ^s[0-9]+$ ]] || return 1
      [ -n "${counts[$jstate]+x}" ] || return 1
      jafter="${rest#"$jstate"}"
      case "$jafter" in
        *")"*) jargstr="$(printf '%s' "$jafter" | cut -d')' -f1)" ;;
        *) return 1 ;;
      esac
      read -r -a jargs <<<"$(ve11_trim "$jargstr")"
      [ "${#jargs[@]}" -eq "${counts[$jstate]}" ] || return 1
      [ "${jargs[${#jargs[@]}-2]}" = "__asyncDone" ] || return 1
      [ "${jargs[${#jargs[@]}-1]}" = "__asyncAbort" ] || return 1
      rest="${jafter#*")"}"
    done
  done
}

# ve11_caller_step_ok <step-block> — ve11Caller state 0 invokes ve11Callee.runWithAbort, passes a
# typed completion record whose fail slot jumps to the catch state carrying the typed error and the
# caller's completion and abort fields, and passes the caller's __asyncAbort as the final argument.
ve11_caller_step_ok() {
  local step="$1" arm body target rec done_part fail_part err expr c local_arg
  local -a args=()
  arm="$(ve11_arm s0 "$step")"
  [ -n "$arm" ] || return 1
  body="$(ve11_arm_body "$arm")" || return 1
  if printf '%s\n' "$body" | grep -Eq 'VmErrorsProbeVE11[.]ve11Callee[.]run([^A-Za-z0-9_]|$)'; then
    return 1
  fi
  target="VmErrorsProbeVE11.ve11Callee.runWithAbort"
  case "$body" in
    *"$target "*) ;;
    *) return 1 ;;
  esac
  mapfile -t args < <(ve11_call_args "$target" "$body") || return 1
  [ "${#args[@]}" -eq 4 ] || return 1
  c="${args[0]}"
  [[ "$c" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  [ "$c" != "__asyncAbort" ] && [ "$c" != "__asyncDone" ] || return 1
  local_arg="${args[1]}"
  [ "$local_arg" = "__asyncLocal" ] || return 1
  [ "${args[3]}" = "__asyncAbort" ] || return 1
  rec="${args[2]}"
  case "$rec" in
    "{ done := "*" }"*) ;;
    *) return 1 ;;
  esac
  case "$rec" in
    *", fail := fun "*) ;;
    *) return 1 ;;
  esac
  done_part="${rec%%", fail := fun "*}"
  fail_part="${rec#*", fail := fun "}"
  case "$done_part" in
    "{ done := "*) ;;
    *) return 1 ;;
  esac
  case "$fail_part" in
    *" }") fail_part="${fail_part%" }"}" ;;
    *) return 1 ;;
  esac
  case "$fail_part" in
    *" => "*) ;;
    *) return 1 ;;
  esac
  err="${fail_part%% => *}"
  expr="${fail_part#* => }"
  [[ "$err" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  [ "$err" != "__asyncDone" ] && [ "$err" != "__asyncAbort" ] || return 1
  if printf '%s\n' "$expr" | grep -Eq '__asyncDone[.]fail'; then return 1; fi
  printf '%s\n' "$expr" | grep -Eq "^VmErrorsProbeVE11[.]ve11Caller[.]step([.]_unsafe_rec)? [A-Za-z_][A-Za-z0-9_]* __asyncLocal \(VmErrorsProbeVE11[.]ve11Caller[.]St[.]s1 ${err} __asyncDone __asyncAbort\)\$"
}

# ve11_throw_step_ok <step-block> — ve11ThrowInTry state 0 jumps to its catch state carrying
# SessionError.failed instead of emitting __asyncDone.fail directly.
ve11_throw_step_ok() {
  local step="$1" arm body
  arm="$(ve11_arm s0 "$step")"
  [ -n "$arm" ] || return 1
  body="$(ve11_arm_body "$arm")" || return 1
  if printf '%s\n' "$body" | grep -Eq '__asyncDone[.]fail'; then return 1; fi
  printf '%s\n' "$body" | grep -Eq "^VmErrorsProbeVE11[.]ve11ThrowInTry[.]step([.]_unsafe_rec)? [A-Za-z_][A-Za-z0-9_]* __asyncLocal \(VmErrorsProbeVE11[.]ve11ThrowInTry[.]St[.]s1 VmErrorsProbeVE11[.]SessionError[.]failed __asyncDone __asyncAbort\)\$"
}

# ve11_close_step_ok <step-block> — both close-tail branches fail directly with the typed
# constructors while the catch state is present but unreached from state 0.
ve11_close_step_ok() {
  local step="$1" arm catch_arm body count
  arm="$(ve11_arm s0 "$step")"
  catch_arm="$(ve11_arm s1 "$step")"
  [ -n "$arm" ] && [ -n "$catch_arm" ] || return 1
  body="$(ve11_arm_body "$arm")" || return 1
  case "$body" in
    *"__asyncDone.fail VmErrorsProbeVE11.SessionError.failed"*) ;;
    *) return 1 ;;
  esac
  case "$body" in
    *"__asyncDone.fail VmErrorsProbeVE11.SessionError.other"*) ;;
    *) return 1 ;;
  esac
  count="$(printf '%s\n' "$body" | grep -o '__asyncDone[.]fail' | wc -l | tr -d ' ')"
  [ "$count" -eq 2 ] || return 1
  case "$body" in
    *".St.s1"* | *"__asyncAbort"* | *"ve11CloseTail.step"*) return 1 ;;
  esac
}

ve11_step_local_ok() { # <machine> <step-block> <conn-type>
  local m="$1" block="$2" conn_ty="$3" flat
  flat="$(ve11_flat "$block")"
  [ -n "$flat" ] || return 1
  case "$flat" in
    *"→ $conn_ty → LeanIn.Task.Local → VmErrorsProbeVE11.$m.St → IO Unit :="*) ;;
    *) return 1 ;;
  esac
  case "$flat" in
    *"__asyncLocal"*) ;;
    *) return 1 ;;
  esac
}

# ve11_dump_ok <dump> — the generated-declaration detector for the VE11 relations.
ve11_dump_ok() {
  local dump="$1" comp st step run m
  local -a machines=(ve11Callee ve11Caller ve11ThrowInTry ve11CloseTail ve11Private)
  local -A conn=(
    [ve11Callee]=Unit
    [ve11Caller]=Unit
    [ve11ThrowInTry]=Unit
    [ve11CloseTail]=LeanIn.Runtime.Conn
    [ve11Private]=Unit
  )
  comp="$(ve11_block '^structure LeanIn[.]Async[.]CompletionOf([ ]|$)' "$dump")"
  [ -n "$comp" ] || return 1
  ve11_completion_ok "$comp" || return 1
  for m in "${machines[@]}"; do
    st="$(ve11_st_block "$m" "$dump")"
    step="$(ve11_step_block "$m" "$dump")"
    run="$(ve11_run_block "$m" "$dump")"
    [ -n "$st" ] && [ -n "$step" ] && [ -n "$run" ] || return 1
    ve11_st_step_ok "$m" "$st" "$step" || return 1
    ve11_step_local_ok "$m" "$step" "${conn[$m]}" || return 1
    ve11_run_ok "$m" "$run" "${conn[$m]}" || return 1
    ve11_abort_usage_ok "$step" || return 1
    ve11_abort_usage_ok "$run" || return 1
  done
  ve11_caller_step_ok "$(ve11_step_block ve11Caller "$dump")" || return 1
  ve11_throw_step_ok "$(ve11_step_block ve11ThrowInTry "$dump")" || return 1
  ve11_close_step_ok "$(ve11_step_block ve11CloseTail "$dump")" || return 1
}

# ve11_dump_diagnose <dump> — name the missing relations observed in a failing generated dump.
ve11_dump_diagnose() {
  local dump="$1"
  if ! printf '%s\n' "$dump" | grep -q '__asyncAbort'; then
    printf '%s\n' "missing __asyncAbort : LeanIn.Async.AbortDestination state field"
  fi
  if printf '%s\n' "$dump" | grep -Eq 'VmErrorsProbeVE11[.]ve11Callee[.]run([^A-Za-z0-9_]|$)' &&
    ! printf '%s\n' "$dump" | grep -q 've11Callee.runWithAbort'; then
    printf '%s\n' "direct call to ve11Callee.run instead of ve11Callee.runWithAbort"
  fi
  if ! printf '%s\n' "$dump" | grep -q 'AbortDestination.unscoped'; then
    printf '%s\n' "absent AbortDestination.unscoped seed in public run"
  fi
}

# ve11_check_record <name> <surface-output> — print the flattened '#check <name>' record.
ve11_check_record() {
  local name="$1" out="$2"
  printf '%s\n' "$out" | awk -v name="$name" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function flush() { if (on) { print buf; on = 0; buf = "" } }
    {
      raw = $0; line = trim(raw)
      if (on) {
        if (raw ~ /^[ \t]/) { buf = buf " " line; next }
        else flush()
      }
      if (index(raw, name " ") == 1) { on = 1; buf = line; next }
    }
    END { flush() }
  '
}

# ve11_run_with_abort_ok <machine> <block> <conn-type> <visibility> — a generated runWithAbort has
# the two raise instances, the completion parameter, the abort-destination parameter, the expected
# visibility, and seeds state 0 with __asyncDone then __asyncAbort.
ve11_run_with_abort_ok() {
  local m="$1" block="$2" conn_ty="$3" vis="$4" flat prefix sigbody sig body flat_sig
  local -a parts=()
  local done_ty="LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit"
  flat="$(ve11_flat "$block")"
  [ -n "$flat" ] || return 1
  prefix="${flat%% : *}"
  case "$vis:$prefix" in
    "public:def VmErrorsProbeVE11.$m.runWithAbort") ;;
    "private:private def VmErrorsProbeVE11.$m.runWithAbort") ;;
    *) return 1 ;;
  esac
  sigbody="${flat#* : }"
  case "$sigbody" in
    *" := "*) ;;
    *) return 1 ;;
  esac
  sig="${sigbody%% := *}"
  body="${sigbody#* := }"
  mapfile -t parts < <(ve11_parts "$sig")
  [ "${#parts[@]}" -eq 7 ] || return 1
  [ "${parts[0]}" = "[LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError]" ] || return 1
  [ "${parts[1]}" = "[LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]" ] || return 1
  [ "${parts[2]}" = "$conn_ty" ] || return 1
  [ "${parts[3]}" = "LeanIn.Task.Local" ] || return 1
  [ "${parts[4]}" = "$done_ty" ] || return 1
  [ "${parts[5]}" = "LeanIn.Async.AbortDestination" ] || return 1
  [ "${parts[6]}" = "IO Unit" ] || return 1
  case "$body" in
    *"__asyncLocal __asyncDone __asyncAbort =>"*) ;;
    *) return 1 ;;
  esac
  case "$body" in
    *".step "*"__asyncLocal "*) ;;
    *) return 1 ;;
  esac
  case "$body" in
    *"AbortDestination.unscoped"*) return 1 ;;
  esac
  ve11_abort_usage_ok "$block" || return 1
  ve11_state0_args_ok "$m" "$body" "__asyncDone" "__asyncAbort"
}

# ve11_surface_ok <surface-output> — the surface module's #print/#check output establishes the
# AbortDestination abbrev, the unscoped destination's type, the runner signatures, and each
# machine's runWithAbort signature and state-0 construction.
ve11_surface_ok() {
  local out="$1" block flat m check rec conn_binder
  local -a machines=(ve11Caller ve11Callee ve11ThrowInTry ve11CloseTail)
  block="$(ve11_block '^@.*def LeanIn[.]Async[.]AbortDestination([ ]|$)' "$out")"
  [ -n "$block" ] || return 1
  flat="$(ve11_flat "$block")"
  case "$flat" in
    *"[reducible"*"def LeanIn.Async.AbortDestination : Type := IO.Error → IO Unit"*) ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$out" | grep -Fxq 'LeanIn.Async.AbortDestination.unscoped : LeanIn.Async.AbortDestination' ||
    return 1
  rec="$(ve11_check_record "VmErrorsProbeVE11.ve11Caller.run" "$out")"
  [ "$rec" = "VmErrorsProbeVE11.ve11Caller.run [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] (c : Unit) (__asyncDone : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit) : IO Unit" ] ||
    return 1
  for m in "${machines[@]}"; do
    case "$m" in
      ve11CloseTail) conn_binder="(c : LeanIn.Runtime.Conn)" ;;
      ve11ThrowInTry) conn_binder="(u : Unit)" ;;
      *) conn_binder="(c : Unit)" ;;
    esac
    check="VmErrorsProbeVE11.$m.runWithAbort [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] $conn_binder (__asyncLocal : LeanIn.Task.Local) (__asyncDone : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit) (__asyncAbort : LeanIn.Async.AbortDestination) : IO Unit"
    rec="$(ve11_check_record "VmErrorsProbeVE11.$m.runWithAbort" "$out")"
    [ "$rec" = "$check" ] || return 1
    block="$(ve11_block "^(private )?def VmErrorsProbeVE11[.]${m}[.]runWithAbort([ ]|\$)" "$out")"
    [ -n "$block" ] || return 1
    case "$m" in
      ve11CloseTail) conn="LeanIn.Runtime.Conn" ;;
      *) conn="Unit" ;;
    esac
    ve11_run_with_abort_ok "$m" "$block" "$conn" "public" || return 1
  done
  block="$(ve11_block '^(private )?def VmErrorsProbeVE11[.]ve11Private[.]runWithAbort([ ]|$)' "$out")"
  [ -n "$block" ] || return 1
  ve11_run_with_abort_ok ve11Private "$block" Unit private || return 1
}

ve11_detector_controls() {
  local good near checks=0
  good="$(sed 's/@STEP@/step/g' <<'EOF'
structure LeanIn.Async.CompletionOf (ε α : Type) : Type
number of parameters: 2
fields:
  LeanIn.Async.CompletionOf.done : α → IO Unit
  LeanIn.Async.CompletionOf.fail : ε → IO Unit
constructor:
  LeanIn.Async.CompletionOf.mk {ε α : Type} (done : α → IO Unit) (fail : ε → IO Unit) : LeanIn.Async.CompletionOf ε α
inductive VmErrorsProbeVE11.ve11Callee.St : Type
number of parameters: 0
constructors:
VmErrorsProbeVE11.ve11Callee.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → LeanIn.Async.AbortDestination → VmErrorsProbeVE11.ve11Callee.St
def VmErrorsProbeVE11.ve11Callee.@STEP@ : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → LeanIn.Task.Local → VmErrorsProbeVE11.ve11Callee.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncLocal st =>
  match st with
  | VmErrorsProbeVE11.ve11Callee.St.s0 __asyncDone __asyncAbort => do
    __asyncDone.fail VmErrorsProbeVE11.SessionError.failed
    pure ()
def VmErrorsProbeVE11.ve11Callee.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    Unit → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncDone =>
  VmErrorsProbeVE11.ve11Callee.@STEP@ c { }
    (VmErrorsProbeVE11.ve11Callee.St.s0 __asyncDone LeanIn.Async.AbortDestination.unscoped)
inductive VmErrorsProbeVE11.ve11Caller.St : Type
number of parameters: 0
constructors:
VmErrorsProbeVE11.ve11Caller.St.s1 : VmErrorsProbeVE11.SessionError → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → LeanIn.Async.AbortDestination → VmErrorsProbeVE11.ve11Caller.St
VmErrorsProbeVE11.ve11Caller.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → LeanIn.Async.AbortDestination → VmErrorsProbeVE11.ve11Caller.St
partial def VmErrorsProbeVE11.ve11Caller.@STEP@._unsafe_rec : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → LeanIn.Task.Local → VmErrorsProbeVE11.ve11Caller.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncLocal st =>
  match st with
  | VmErrorsProbeVE11.ve11Caller.St.s1 __asyncErr1 __asyncDone __asyncAbort =>
    let _observed := __asyncErr1;
    do
    __asyncDone.done ()
    pure ()
  | VmErrorsProbeVE11.ve11Caller.St.s0 __asyncDone __asyncAbort =>
    VmErrorsProbeVE11.ve11Callee.runWithAbort c __asyncLocal
      {
        done := fun v => do
          __asyncDone.done ()
          pure (),
        fail := fun __asyncFail1 =>
          VmErrorsProbeVE11.ve11Caller.@STEP@._unsafe_rec c __asyncLocal
            (VmErrorsProbeVE11.ve11Caller.St.s1 __asyncFail1 __asyncDone __asyncAbort) }
      __asyncAbort
def VmErrorsProbeVE11.ve11Caller.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    Unit → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncDone =>
  VmErrorsProbeVE11.ve11Caller.@STEP@ c { }
    (VmErrorsProbeVE11.ve11Caller.St.s0 __asyncDone LeanIn.Async.AbortDestination.unscoped)
inductive VmErrorsProbeVE11.ve11ThrowInTry.St : Type
number of parameters: 0
constructors:
VmErrorsProbeVE11.ve11ThrowInTry.St.s1 : VmErrorsProbeVE11.SessionError → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → LeanIn.Async.AbortDestination → VmErrorsProbeVE11.ve11ThrowInTry.St
VmErrorsProbeVE11.ve11ThrowInTry.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → LeanIn.Async.AbortDestination → VmErrorsProbeVE11.ve11ThrowInTry.St
partial def VmErrorsProbeVE11.ve11ThrowInTry.@STEP@._unsafe_rec : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → LeanIn.Task.Local → VmErrorsProbeVE11.ve11ThrowInTry.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    u __asyncLocal st =>
  match st with
  | VmErrorsProbeVE11.ve11ThrowInTry.St.s1 __asyncErr1 __asyncDone __asyncAbort =>
    let _observed := __asyncErr1;
    do
    __asyncDone.done ()
    pure ()
  | VmErrorsProbeVE11.ve11ThrowInTry.St.s0 __asyncDone __asyncAbort =>
    VmErrorsProbeVE11.ve11ThrowInTry.@STEP@._unsafe_rec u __asyncLocal
      (VmErrorsProbeVE11.ve11ThrowInTry.St.s1 VmErrorsProbeVE11.SessionError.failed __asyncDone __asyncAbort)
def VmErrorsProbeVE11.ve11ThrowInTry.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    Unit → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    u __asyncDone =>
  VmErrorsProbeVE11.ve11ThrowInTry.@STEP@ u { }
    (VmErrorsProbeVE11.ve11ThrowInTry.St.s0 __asyncDone LeanIn.Async.AbortDestination.unscoped)
inductive VmErrorsProbeVE11.ve11CloseTail.St : Type
number of parameters: 0
constructors:
VmErrorsProbeVE11.ve11CloseTail.St.s1 : VmErrorsProbeVE11.SessionError → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → LeanIn.Async.AbortDestination → VmErrorsProbeVE11.ve11CloseTail.St
VmErrorsProbeVE11.ve11CloseTail.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → LeanIn.Async.AbortDestination → VmErrorsProbeVE11.ve11CloseTail.St
def VmErrorsProbeVE11.ve11CloseTail.@STEP@ : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    LeanIn.Runtime.Conn → LeanIn.Task.Local → VmErrorsProbeVE11.ve11CloseTail.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncLocal st =>
  match st with
  | VmErrorsProbeVE11.ve11CloseTail.St.s1 __asyncErr1 __asyncDone __asyncAbort =>
    have _observed := __asyncErr1;
    do
    __asyncDone.done ()
    pure ()
  | VmErrorsProbeVE11.ve11CloseTail.St.s0 __asyncDone __asyncAbort => do
    let accepted ← LeanIn.Runtime.Io.closeRaw c
    if accepted = true then do
        __asyncDone.fail VmErrorsProbeVE11.SessionError.failed
        pure ()
      else do
        __asyncDone.fail VmErrorsProbeVE11.SessionError.other
        pure ()
def VmErrorsProbeVE11.ve11CloseTail.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    LeanIn.Runtime.Conn → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncDone =>
  VmErrorsProbeVE11.ve11CloseTail.@STEP@ c { }
    (VmErrorsProbeVE11.ve11CloseTail.St.s0 __asyncDone LeanIn.Async.AbortDestination.unscoped)
private inductive VmErrorsProbeVE11.ve11Private.St : Type
number of parameters: 0
constructors:
_private.VmErrorsProbeVE11.0.VmErrorsProbeVE11.ve11Private.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → LeanIn.Async.AbortDestination → VmErrorsProbeVE11.ve11Private.St
private def VmErrorsProbeVE11.ve11Private.@STEP@ : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → LeanIn.Task.Local → VmErrorsProbeVE11.ve11Private.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncLocal st =>
  match st with
  | VmErrorsProbeVE11.ve11Private.St.s0 __asyncDone __asyncAbort => do
    __asyncDone.fail VmErrorsProbeVE11.SessionError.failed
    pure ()
private def VmErrorsProbeVE11.ve11Private.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    Unit → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncDone =>
  VmErrorsProbeVE11.ve11Private.@STEP@ c { }
    (VmErrorsProbeVE11.ve11Private.St.s0 __asyncDone LeanIn.Async.AbortDestination.unscoped)
EOF
)"
  ve11_dump_ok "$good" ||
    setup_error "VE11: the detector rejected a well-formed generated dump" \
      "the detector's own control, not the VE11 Then"

  # Missing __asyncAbort field on a state constructor.
  near="$(printf '%s\n' "$good" | sed '/^VmErrorsProbeVE11\.ve11Callee\.St\.s0 : /s/ → LeanIn\.Async\.AbortDestination//')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a state constructor missing the abort-destination field" \
      "the detector's own control, not the VE11 Then"
  fi
  # Wrong __asyncAbort field type.
  near="$(printf '%s\n' "$good" | sed '/^VmErrorsProbeVE11\.ve11Callee\.St\.s0 : /s/LeanIn\.Async\.AbortDestination/VmErrorsProbeVE11.SessionError/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a state constructor with the abort-destination field mistyped" \
      "the detector's own control, not the VE11 Then"
  fi
  # Wrong field order in a state constructor.
  near="$(printf '%s\n' "$good" | sed 's/^\(VmErrorsProbeVE11\.ve11Callee\.St\.s0 : \)LeanIn\.Async\.CompletionOf VmErrorsProbeVE11\.SessionError Unit → LeanIn\.Async\.AbortDestination/\1LeanIn.Async.AbortDestination → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a state constructor with the completion and abort fields reordered" \
      "the detector's own control, not the VE11 Then"
  fi
  # State pattern binding the two fields in the wrong order.
  near="$(printf '%s\n' "$good" | sed 's/^  | VmErrorsProbeVE11\.ve11Caller\.St\.s0 __asyncDone __asyncAbort =>/  | VmErrorsProbeVE11.ve11Caller.St.s0 __asyncAbort __asyncDone =>/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a state pattern binding the completion and abort fields out of order" \
      "the detector's own control, not the VE11 Then"
  fi
  # CompletionOf with a third field.
  near="$(printf '%s\n' "$good" | sed '/^  LeanIn\.Async\.CompletionOf\.fail : /a\  LeanIn.Async.CompletionOf.abort : ε → IO Unit')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a CompletionOf with a third field" \
      "the detector's own control, not the VE11 Then"
  fi
  # CompletionOf with the done and fail fields swapped.
  near="$(printf '%s\n' "$good" | awk '/^  LeanIn\.Async\.CompletionOf\.done : /{d=$0; next} /^  LeanIn\.Async\.CompletionOf\.fail : /{print $0; print d; next} {print}')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a CompletionOf with the done and fail fields swapped" \
      "the detector's own control, not the VE11 Then"
  fi
  # Callee invoked through run instead of runWithAbort.
  near="$(printf '%s\n' "$good" | sed 's/VmErrorsProbeVE11\.ve11Callee\.runWithAbort/VmErrorsProbeVE11.ve11Callee.run/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a callee call through run instead of runWithAbort" \
      "the detector's own control, not the VE11 Then"
  fi
  # runWithAbort call with no caller's __asyncAbort argument.
  near="$(printf '%s\n' "$good" | sed '/^      __asyncAbort$/d')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a runWithAbort call with no abort-destination argument" \
      "the detector's own control, not the VE11 Then"
  fi
  # runWithAbort call with no hidden local argument.
  near="$(printf '%s\n' "$good" | sed 's/^    VmErrorsProbeVE11\.ve11Callee\.runWithAbort c __asyncLocal$/    VmErrorsProbeVE11.ve11Callee.runWithAbort c/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a runWithAbort call with no hidden-local argument" \
      "the detector's own control, not the VE11 Then"
  fi
  # step declaration with no hidden local parameter.
  near="$(printf '%s\n' "$good" | sed 's/Unit → LeanIn\.Task\.Local → VmErrorsProbeVE11\.ve11Callee\.St → IO Unit/Unit → VmErrorsProbeVE11.ve11Callee.St → IO Unit/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a step declaration with no hidden-local parameter" \
      "the detector's own control, not the VE11 Then"
  fi
  # runWithAbort call substituting the unscoped destination for the caller's __asyncAbort.
  near="$(printf '%s\n' "$good" | sed 's/^      __asyncAbort$/      LeanIn.Async.AbortDestination.unscoped/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a runWithAbort call substituting the unscoped destination" \
      "the detector's own control, not the VE11 Then"
  fi
  # Public run without the unscoped seed.
  near="$(printf '%s\n' "$good" | sed 's/VmErrorsProbeVE11\.ve11Callee\.St\.s0 __asyncDone LeanIn\.Async\.AbortDestination\.unscoped/VmErrorsProbeVE11.ve11Callee.St.s0 __asyncDone __asyncAbort/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a public run without the unscoped seed" \
      "the detector's own control, not the VE11 Then"
  fi
  # __asyncAbort applied as a function in a step.
  near="$(printf '%s\n' "$good" | sed '0,/^    __asyncDone\.fail VmErrorsProbeVE11\.SessionError\.failed$/s//    __asyncAbort VmErrorsProbeVE11.SessionError.failed/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted an __asyncAbort applied as a function in a step" \
      "the detector's own control, not the VE11 Then"
  fi
  # Close-tail branch jumping to the catch state.
  near="$(printf '%s\n' "$good" | sed 's/^        __asyncDone\.fail VmErrorsProbeVE11\.SessionError\.other$/        VmErrorsProbeVE11.ve11CloseTail.step._unsafe_rec c (VmErrorsProbeVE11.ve11CloseTail.St.s1 VmErrorsProbeVE11.SessionError.other __asyncDone __asyncAbort)/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a close-tail branch jumping to the catch state" \
      "the detector's own control, not the VE11 Then"
  fi
  # Close-tail branch failing without the typed error.
  near="$(printf '%s\n' "$good" | sed 's/^        __asyncDone\.fail VmErrorsProbeVE11\.SessionError\.other$/        __asyncDone.fail ()/')"
  if ve11_dump_ok "$near"; then
    setup_error "VE11: the detector accepted a close-tail branch failing without the typed error" \
      "the detector's own control, not the VE11 Then"
  fi
  checks=15
  printf 'VE11 control: the detector accepted a well-formed generated dump and rejected %s near misses: missing, mistyped or reordered abort-destination field, out-of-order state pattern bind, a third or swapped CompletionOf field, ve11Callee.run instead of runWithAbort, a runWithAbort call omitting the hidden local or substituting the caller abort, a step declaration omitting the hidden local, a public run without the unscoped seed, an applied __asyncAbort in a step, and close-tail branches jumping to catch or failing without the typed error\n' "$checks"
}

ve11_emit_decls() {
  cat <<'LEAN'
public section

namespace VmErrorsProbeVE11

inductive SessionError where
  | failed
  | other

instance : LeanIn.Runtime.IntoRaise SessionError where
  ofIOError _ := .other

instance : LeanIn.Runtime.OutOfRaise SessionError where
  toIOError
    | .failed => .userError "SessionError.failed"
    | .other => .userError "SessionError.other"

async def ve11Callee (c : Unit) : Unit raises SessionError := do
  throw SessionError.failed

async def ve11Caller (c : Unit) : Unit raises SessionError := do
  try
    await (ve11Callee.run c)
    return ()
  catch e =>
    let _observed := e
    return ()

async def ve11ThrowInTry (u : Unit) : Unit raises SessionError := do
  try
    throw SessionError.failed
  catch e =>
    let _observed := e
    return ()

async def ve11CloseTail (c : LeanIn.Runtime.Conn) : Unit raises SessionError := do
  try
    let accepted : Bool := await (LeanIn.Runtime.Io.closeRaw c)
    if accepted then
      throw SessionError.failed
    else
      throw SessionError.other
  catch e =>
    let _observed := e
    return ()

private async def ve11Private (c : Unit) : Unit raises SessionError := do
  throw SessionError.failed

end VmErrorsProbeVE11

end
LEAN
}

check_ve11() {
  local status=0 dump_out="" surface_out="" vis_out="" m
  local dump_file="$tmp/VmErrorsProbeVE11.lean"
  local surface_file="$tmp/VmErrorsProbeVE11Surface.lean"
  local vis_file="$tmp/VmErrorsProbeVE11Visibility.lean"

  ve11_detector_controls
  build_library VE11

  {
    printf '%s\n' 'module' '' 'public import LeanIn' 'public import LeanIn.Async' ''
    ve11_emit_decls
    printf '%s\n' \
      '#print LeanIn.Async.CompletionOf' \
      '#print VmErrorsProbeVE11.ve11Callee.St' \
      '#print VmErrorsProbeVE11.ve11Callee.step' \
      '#print VmErrorsProbeVE11.ve11Callee.run' \
      '#print VmErrorsProbeVE11.ve11Caller.St' \
      '#print VmErrorsProbeVE11.ve11Caller.step' \
      '#print VmErrorsProbeVE11.ve11Caller.step._unsafe_rec' \
      '#print VmErrorsProbeVE11.ve11Caller.run' \
      '#print VmErrorsProbeVE11.ve11ThrowInTry.St' \
      '#print VmErrorsProbeVE11.ve11ThrowInTry.step' \
      '#print VmErrorsProbeVE11.ve11ThrowInTry.step._unsafe_rec' \
      '#print VmErrorsProbeVE11.ve11ThrowInTry.run' \
      '#print VmErrorsProbeVE11.ve11CloseTail.St' \
      '#print VmErrorsProbeVE11.ve11CloseTail.step' \
      '#print VmErrorsProbeVE11.ve11CloseTail.run' \
      '#print VmErrorsProbeVE11.ve11Private.St' \
      '#print VmErrorsProbeVE11.ve11Private.step' \
      '#print VmErrorsProbeVE11.ve11Private.run'
  } >"$dump_file"

  status=0
  dump_out="$(timeout "$build_watchdog_seconds" lake env lean -R "$tmp" \
    -o "$tmp/VmErrorsProbeVE11.olean" "$dump_file" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "VE11: the temporary dump module elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "VE11 Then: the temporary dump module did not elaborate against the public async def surface" \
      "$(tail -n 60 <<<"$dump_out")"
  fi
  if ! ve11_dump_ok "$dump_out"; then
    local -a diag=()
    mapfile -t diag < <(ve11_dump_diagnose "$dump_out")
    if [ "${#diag[@]}" -eq 0 ]; then
      diag=("the generated declaration structure does not satisfy the VE11 relations")
    fi
    then_failed "VE11 Then: the generated declarations do not carry the distinct abort-destination relations" \
      "${diag[@]}" \
      "generated declaration dump:" \
      "$dump_out"
  fi
  printf 'VE11 dump ok: every generated state constructor carries __asyncDone and __asyncAbort; state patterns and jumps bind and pass them in field order; the direct call invokes ve11Callee.runWithAbort with the caller abort and catch-state fail route; the typed throw jumps to catch; the close-tail branches fail directly with the typed errors; public run keeps one CompletionOf parameter and seeds the unscoped destination; CompletionOf keeps done and fail\n'

  {
    printf '%s\n' 'module' '' 'public import LeanIn' 'public import LeanIn.Async' ''
    ve11_emit_decls
    printf '%s\n' \
      '#print LeanIn.Async.AbortDestination' \
      '#check (LeanIn.Async.AbortDestination.unscoped : LeanIn.Async.AbortDestination)' \
      'example : LeanIn.Async.AbortDestination = (IO.Error → IO Unit) := rfl' \
      '#check VmErrorsProbeVE11.ve11Caller.run' \
      'example : (c : Unit) → (__asyncDone : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit) → IO Unit := VmErrorsProbeVE11.ve11Caller.run' \
      'example : (c : Unit) → (__asyncLocal : LeanIn.Task.Local) → (__asyncDone : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit) → (__asyncAbort : LeanIn.Async.AbortDestination) → IO Unit := VmErrorsProbeVE11.ve11Caller.runWithAbort' \
      '#check VmErrorsProbeVE11.ve11Callee.runWithAbort' \
      '#check VmErrorsProbeVE11.ve11Caller.runWithAbort' \
      '#check VmErrorsProbeVE11.ve11ThrowInTry.runWithAbort' \
      '#check VmErrorsProbeVE11.ve11CloseTail.runWithAbort' \
      '#print VmErrorsProbeVE11.ve11Callee.runWithAbort' \
      '#print VmErrorsProbeVE11.ve11Caller.runWithAbort' \
      '#print VmErrorsProbeVE11.ve11ThrowInTry.runWithAbort' \
      '#print VmErrorsProbeVE11.ve11CloseTail.runWithAbort' \
      '#print VmErrorsProbeVE11.ve11Private.runWithAbort'
  } >"$surface_file"

  status=0
  surface_out="$(timeout "$build_watchdog_seconds" lake env lean "$surface_file" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "VE11: the surface module elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "VE11 Then: the surface module did not elaborate the AbortDestination and runWithAbort surface" \
      "$(tail -n 60 <<<"$surface_out")"
  fi
  if ! ve11_surface_ok "$surface_out"; then
    then_failed "VE11 Then: the surface declarations do not carry the AbortDestination abbrev, the unscoped destination, or the runWithAbort signatures and state-0 seeds" \
      "surface output (tail): $(tail -n 80 <<<"$surface_out")"
  fi
  printf 'VE11 surface ok: AbortDestination is the abbrev IO.Error → IO Unit, AbortDestination.unscoped has type AbortDestination, and each runWithAbort carries both raise instances, the completion and abort parameters, and passes __asyncDone then __asyncAbort to state 0\n'

  {
    printf '%s\n' 'module' '' 'public import VmErrorsProbeVE11' '' 'public section' ''
    printf '%s\n' \
      '#check VmErrorsProbeVE11.ve11Caller.runWithAbort' \
      '#check VmErrorsProbeVE11.ve11Callee.runWithAbort' \
      '#check VmErrorsProbeVE11.ve11ThrowInTry.runWithAbort' \
      '#check VmErrorsProbeVE11.ve11CloseTail.runWithAbort' \
      '' \
      '/--' \
      'error: Unknown identifier `VmErrorsProbeVE11.ve11Private.runWithAbort`' \
      '-/' \
      '#guard_msgs in' \
      '#check VmErrorsProbeVE11.ve11Private.runWithAbort' \
      '' \
      'end'
  } >"$vis_file"

  status=0
  vis_out="$(LEAN_PATH="$tmp${LEAN_PATH:+:$LEAN_PATH}" timeout "$build_watchdog_seconds" \
    lake env lean "$vis_file" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "VE11: the visibility module elaboration did not finish within ${build_watchdog_seconds}s"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "VE11 Then: the importing visibility module did not elaborate with the expected unknown-identifier refusal for the private runWithAbort" \
      "$(tail -n 40 <<<"$vis_out")"
  fi
  for m in ve11Callee ve11Caller ve11ThrowInTry ve11CloseTail; do
    if ! printf '%s\n' "$vis_out" | grep -Eq "^VmErrorsProbeVE11[.]${m}[.]runWithAbort \["; then
      then_failed "VE11 Then: the importing module did not see the public runWithAbort of $m" \
        "visibility output: $(tail -n 40 <<<"$vis_out")"
    fi
  done
  printf 'VE11 ok: every generated state threads __asyncDone and __asyncAbort; the direct call inherits the caller abort through runWithAbort; typed raises jump to catch; close-tail throws stay direct; public run seeds the unscoped destination; CompletionOf keeps done and fail; public runWithAbort is accessible from an importing module and the private one is refused as an unknown identifier\n'
}

# --- VE8–VE10 helpers ------------------------------------------------------

pair_base="c121fa5926b935b466d2160f9a281941951feb81"

# build_pair_tools <label> — build the public `controls` and `tracePair` executables as setup. A
# missing tool, a build failure or a build watchdog expiry is a setup error (exit 2).
build_pair_tools() {
  local label="$1" status=0
  timeout "$build_watchdog_seconds" lake build controls tracePair \
    >"$tmp/pair-tools-build.log" 2>&1 || status=$?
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

# vpair_header_ok <header-line> <scenario> <bytes-out> — the record artifact header carries the
# scenario, base, exit 0, the exact recorded stdout byte count and empty stderr in declared field
# order. A wrong scenario/base/exit/bytes-out/bytes-err or missing/reordered field is rejected.
vpair_header_ok() {
  local header="$1" scenario="$2" bytes_out="$3" rest
  case "$header" in
    "trace-record|"*) rest="${header#trace-record|}" ;;
    *) return 1 ;;
  esac
  record_is "$rest" scenario base exit bytes-out bytes-err || return 1
  [ "$(field scenario "$rest")" = "$scenario" ] || return 1
  [ "$(field base "$rest")" = "$pair_base" ] || return 1
  [ "$(field exit "$rest")" = "0" ] || return 1
  [ "$(field bytes-out "$rest")" = "$bytes_out" ] || return 1
  [ "$(field bytes-err "$rest")" = "0" ]
}

# vpair_column_ok <column-lines> <case> <arms> — exactly one declared `arms` column line for the
# case whose value equals the expected arm count.
vpair_column_ok() {
  local cols="$1" case_name="$2" arms="$3"
  [ "$cols" = "trace-column|label=arms|where=vmerrorpair-summary|case=${case_name}|:arms|value=${arms}" ]
}

# vpair_transcript_ok <expected-file> <recorded-file> — the recorded transcript is byte-equal to
# the expected transcript, including line order, values, arm summary and trailing newline.
vpair_transcript_ok() {
  cmp -s "$1" "$2"
}

# vpair_verdict_file_ok <pair-stdout-file> <scenario> — pair output is exactly one line binding
# verdict=match, the scenario and the base in named fields, with no divergence or other line.
vpair_verdict_file_ok() {
  local file="$1" scenario="$2" rest
  local -a lines=()
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] || return 1
  case "${lines[0]}" in
    "trace-pair|"*) rest="${lines[0]#trace-pair|}" ;;
    *) return 1 ;;
  esac
  record_is "$rest" verdict scenario base || return 1
  [ "$(field verdict "$rest")" = "match" ] || return 1
  [ "$(field scenario "$rest")" = "$scenario" ] || return 1
  [ "$(field base "$rest")" = "$pair_base" ]
}

# artifact_stdout_to <artifact> <out-file> — copy the recorded stdout bytes from the record
# artifact's trace-stdout section into <out-file>.
artifact_stdout_to() {
  awk '
    $0 == "trace-stdout" && !started { started = 1; next }
    $0 == "trace-stderr" && started { exit }
    started { print }
  ' "$1" >"$2"
}

# artifact_stderr_to <artifact> <out-file> — copy the recorded stderr bytes from the record
# artifact's trace-stderr section into <out-file>.
artifact_stderr_to() {
  awk '
    $0 == "trace-stderr" { started = 1; next }
    started { print }
  ' "$1" >"$2"
}

# vpair_common_detector_controls <id> <case> <arms> <expected-file> — exercise the record-header,
# arms-column and pair-verdict detectors: the expected header/column/verdict are accepted and
# near misses are rejected. A control failure is a setup error (exit 2), never the Then.
vpair_common_detector_controls() {
  local id="$1" case_name="$2" arms="$3" expected_file="$4"
  local good_bytes verdict_file near_verdict near_header near_col near_line
  good_bytes="$(wc -c <"$expected_file" | tr -d '[:space:]')"
  verdict_file="$tmp/${id}-control-verdict.out"
  near_verdict="$tmp/${id}-control-verdict-near.out"

  vpair_header_ok "trace-record|scenario=${id}|base=${pair_base}|exit=0|bytes-out=${good_bytes}|bytes-err=0" "$id" "$good_bytes" ||
    setup_error "$id: the record header detector rejected a well-formed header" \
      "the detector's own control, not the $id Then"
  for near_header in \
    "trace-record|scenario=${id}|base=${pair_base}|exit=1|bytes-out=${good_bytes}|bytes-err=0" \
    "trace-record|scenario=${id}|base=${pair_base}|exit=0|bytes-out=$((good_bytes + 1))|bytes-err=0" \
    "trace-record|scenario=${id}|base=${pair_base}|exit=0|bytes-out=${good_bytes}|bytes-err=1" \
    "trace-record|scenario=VE0|base=${pair_base}|exit=0|bytes-out=${good_bytes}|bytes-err=0" \
    "trace-record|scenario=${id}|base=other|exit=0|bytes-out=${good_bytes}|bytes-err=0"; do
    if vpair_header_ok "$near_header" "$id" "$good_bytes"; then
      setup_error "$id: the record header detector accepted a near miss" \
        "header: [$near_header]" \
        "the detector's own control, not the $id Then"
    fi
  done

  vpair_column_ok "trace-column|label=arms|where=vmerrorpair-summary|case=${case_name}|:arms|value=${arms}" "$case_name" "$arms" ||
    setup_error "$id: the arms column detector rejected a well-formed column" \
      "the detector's own control, not the $id Then"
  for near_col in \
    "trace-column|label=arms|where=vmerrorpair-summary|case=${case_name}|:arms|value=$((arms + 1))" \
    "trace-column|label=arms|where=vmerrorpair-summary|case=other|:arms|value=${arms}" \
    "trace-column|label=arms|where=vmerrorpair-summary|case=${case_name}|:arms|value=${arms}"$'\n'"trace-column|label=arms|where=vmerrorpair-summary|case=${case_name}|:arms|value=${arms}" \
    ""; do
    if vpair_column_ok "$near_col" "$case_name" "$arms"; then
      setup_error "$id: the arms column detector accepted a near miss" \
        "column: [$near_col]" \
        "the detector's own control, not the $id Then"
    fi
  done

  printf '%s\n' "trace-pair|verdict=match|scenario=${id}|base=${pair_base}" >"$verdict_file"
  vpair_verdict_file_ok "$verdict_file" "$id" ||
    setup_error "$id: the pair verdict detector rejected a well-formed verdict" \
      "the detector's own control, not the $id Then"
  for near_line in \
    "trace-pair|verdict=diverge|scenario=${id}|base=${pair_base}" \
    "trace-pair|verdict=match|scenario=VE0|base=${pair_base}" \
    "trace-pair|verdict=match|scenario=${id}|base=other" \
    "trace-pair|verdict=match|scenario=${id}|base=${pair_base}"$'\n'"trace-diverge|kind=stdout|line=1"; do
    printf '%s\n' "$near_line" >"$near_verdict"
    if vpair_verdict_file_ok "$near_verdict" "$id"; then
      setup_error "$id: the pair verdict detector accepted a near miss" \
        "pair output: [$near_line]" \
        "the detector's own control, not the $id Then"
    fi
  done
  : >"$near_verdict"
  if vpair_verdict_file_ok "$near_verdict" "$id"; then
    setup_error "$id: the pair verdict detector accepted empty output" \
      "the detector's own control, not the $id Then"
  fi
}

# vpair_check <id> <case-name> <expected-arms> <expected-file> — build controls and tracePair, record
# the compiled side through tracePair record with the declared arms column, assert the record exit
# and header/column/transcript/stderr relations, then pair the reference side and assert the single
# verdict=match line. Setup failures exit 2; an assertion or divergence exits 1.
vpair_check() {
  local id="$1" case_name="$2" arms="$3" expected_file="$4"
  local artifact="$tmp/${id}.trace"
  local rec_out="$tmp/${id}-record.out" rec_err="$tmp/${id}-record.err"
  local pair_out="$tmp/${id}-pair.out" pair_err="$tmp/${id}-pair.err"
  local recorded_out="$tmp/${id}-recorded.stdout" recorded_err="$tmp/${id}-recorded.stderr"
  local status=0 expected_bytes=""

  build_pair_tools "$id"

  timeout "$watchdog_seconds" .lake/build/bin/tracePair record \
    --scenario "$id" --base "$pair_base" --out "$artifact" \
    --column "arms=vmerrorpair-summary|case=${case_name}|:arms" \
    -- .lake/build/bin/controls --vm-errors-raise-pair "$case_name" --side compiled \
    >"$rec_out" 2>"$rec_err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$id: tracePair record did not finish within ${watchdog_seconds}s"
  fi
  if [ "$status" -eq 2 ]; then
    setup_error "$id: tracePair record reported a setup failure (exit 2)" \
      "stdout: [$(cat "$rec_out")]" "stderr: [$(cat "$rec_err")]"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "$id Then: tracePair record exited $status, expected 0" \
      "stdout: [$(cat "$rec_out")]" "stderr: [$(cat "$rec_err")]"
  fi
  if [ -s "$rec_out" ]; then
    then_failed "$id Then: tracePair record was not quiet on stdout" \
      "stdout: [$(cat "$rec_out")]"
  fi
  if [ ! -f "$artifact" ]; then
    then_failed "$id Then: tracePair record exited 0 but did not write the record artifact" \
      "expected artifact at $artifact"
  fi

  artifact_stdout_to "$artifact" "$recorded_out"
  artifact_stderr_to "$artifact" "$recorded_err"
  expected_bytes="$(wc -c <"$expected_file" | tr -d '[:space:]')"

  if ! vpair_header_ok "$(head -n 1 "$artifact")" "$id" "$expected_bytes"; then
    then_failed "$id Then: the record artifact header does not bind scenario=$id, base=$pair_base, exit=0, bytes-out=$expected_bytes and bytes-err=0" \
      "header: $(head -n 1 "$artifact")"
  fi
  if ! vpair_column_ok "$(grep '^trace-column|' "$artifact" || true)" "$case_name" "$arms"; then
    then_failed "$id Then: the declared arms column does not equal $arms for case $case_name" \
      "column lines: $(grep '^trace-column|' "$artifact" || true)"
  fi
  if ! vpair_transcript_ok "$expected_file" "$recorded_out"; then
    then_failed "$id Then: the recorded compiled transcript is not byte-equal to the expected transcript" \
      "expected transcript:" "$(cat "$expected_file")" \
      "recorded transcript:" "$(cat "$recorded_out")"
  fi
  if [ -s "$recorded_err" ]; then
    then_failed "$id Then: the recorded compiled side wrote to stderr" \
      "recorded stderr: $(cat "$recorded_err")"
  fi

  status=0
  timeout "$watchdog_seconds" .lake/build/bin/tracePair pair --record "$artifact" \
    -- .lake/build/bin/controls --vm-errors-raise-pair "$case_name" --side reference \
    >"$pair_out" 2>"$pair_err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$id: tracePair pair did not finish within ${watchdog_seconds}s"
  fi
  if [ "$status" -eq 2 ]; then
    setup_error "$id: tracePair pair reported a setup failure (exit 2)" \
      "stdout: [$(cat "$pair_out")]" "stderr: [$(cat "$pair_err")]"
  fi
  if [ "$status" -eq 1 ]; then
    then_failed "$id Then: tracePair pair reported divergence between the compiled record and the reference side" \
      "pair stdout: $(cat "$pair_out")" "pair stderr: $(cat "$pair_err")"
  fi
  if [ "$status" -ne 0 ]; then
    then_failed "$id Then: tracePair pair exited $status, expected 0" \
      "stdout: [$(cat "$pair_out")]" "stderr: [$(cat "$pair_err")]"
  fi
  if ! vpair_verdict_file_ok "$pair_out" "$id"; then
    then_failed "$id Then: the pair verdict output does not carry exactly one verdict=match line for scenario=$id and base=$pair_base" \
      "pair stdout: [$(cat "$pair_out")]"
  fi
  if [ -s "$pair_err" ]; then
    then_failed "$id Then: tracePair pair wrote to stderr" \
      "pair stderr: [$(cat "$pair_err")]"
  fi
  printf '%s tracePair ok: recorded compiled transcript byte-equal to expected (%s bytes) with declared arms=%s and empty stderr; reference side paired verdict=match for scenario=%s base=%s\n' \
    "$id" "$expected_bytes" "$arms" "$id" "$pair_base"
}

ve8_detector_controls() {
  local expected_file="$1" near_file="$tmp/ve8-near.expected" good_copy="$tmp/ve8-good-copy.expected"
  cp "$expected_file" "$good_copy"
  vpair_transcript_ok "$expected_file" "$good_copy" ||
    setup_error "VE8: the transcript detector rejected the expected transcript" \
      "the detector's own control, not the VE8 Then"

  sed 's/|arms=5$/|arms=4/' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE8: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the VE8 Then"
  fi
  awk '{ if ($0 ~ /step=after-outer/) print "vmerrorpair-step|case=handler-selection|step=outer-catch|value=unexpected"; print }' \
    "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE8: the transcript detector accepted an extra outer-catch unexpected line" \
      "the detector's own control, not the VE8 Then"
  fi
  sed '/step=inner-catch|value=handlerSelection/d' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE8: the transcript detector accepted a transcript missing the inner-catch line" \
      "the detector's own control, not the VE8 Then"
  fi
  sed '/^vmerrorpair-summary|/d' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE8: the transcript detector accepted a transcript missing its arm summary" \
      "the detector's own control, not the VE8 Then"
  fi
  sed 's/|value=handlerSelection$/|value=wrongConstructor/' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE8: the transcript detector accepted a wrong caught constructor value" \
      "the detector's own control, not the VE8 Then"
  fi
  printf 'VE8 control: the detector accepted the expected transcript, header, arms column and verdict and rejected wrong arms, an extra outer-catch unexpected line, a missing inner-catch line, a missing summary, a wrong caught constructor value and header/column/verdict near misses\n'
}

ve9_detector_controls() {
  local expected_file="$1" near_file="$tmp/ve9-near.expected" good_copy="$tmp/ve9-good-copy.expected"
  cp "$expected_file" "$good_copy"
  vpair_transcript_ok "$expected_file" "$good_copy" ||
    setup_error "VE9: the transcript detector rejected the expected transcript" \
      "the detector's own control, not the VE9 Then"

  sed '/step=outer-catch|value=rethrowOuter/d' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE9: the transcript detector accepted a transcript missing the outer-catch line" \
      "the detector's own control, not the VE9 Then"
  fi
  sed 's/|arms=5$/|arms=4/' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE9: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the VE9 Then"
  fi
  sed 's/|value=rethrowOuter$/|value=rethrowInner/' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE9: the transcript detector accepted a wrong outer-catch constructor value" \
      "the detector's own control, not the VE9 Then"
  fi
  sed '/step=after-try|value=continued/d' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE9: the transcript detector accepted a transcript missing the post-try continuation" \
      "the detector's own control, not the VE9 Then"
  fi
  printf 'VE9 control: the detector accepted the expected transcript, header, arms column and verdict and rejected a missing outer-catch line, a wrong arm count, a wrong outer-catch constructor value, a missing post-try continuation and header/column/verdict near misses\n'
}

ve10_detector_controls() {
  local expected_file="$1" near_file="$tmp/ve10-near.expected" good_copy="$tmp/ve10-good-copy.expected"
  cp "$expected_file" "$good_copy"
  vpair_transcript_ok "$expected_file" "$good_copy" ||
    setup_error "VE10: the transcript detector rejected the expected transcript" \
      "the detector's own control, not the VE10 Then"

  awk '{ if ($0 ~ /step=terminal/) print "vmerrorpair-step|case=close-tail|step=catch-fired|value=unexpected"; print }' \
    "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE10: the transcript detector accepted a catch-fired branch" \
      "the detector's own control, not the VE10 Then"
  fi
  sed '/step=control-catch|value=ordinaryCatch/d' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE10: the transcript detector accepted a transcript missing the ordinary control-catch" \
      "the detector's own control, not the VE10 Then"
  fi
  sed '/step=terminal|value=closeTail/d' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE10: the transcript detector accepted a transcript missing the terminal close-tail line" \
      "the detector's own control, not the VE10 Then"
  fi
  sed 's/|arms=4$/|arms=3/' "$expected_file" >"$near_file"
  if vpair_transcript_ok "$expected_file" "$near_file"; then
    setup_error "VE10: the transcript detector accepted a wrong arm count" \
      "the detector's own control, not the VE10 Then"
  fi
  printf 'VE10 control: the detector accepted the expected transcript, header, arms column and verdict and rejected a catch-fired branch, a missing control-catch affirmative control, a missing terminal line, a wrong arm count and header/column/verdict near misses\n'
}

check_ve8() {
  local expected_file="$tmp/ve8.expected"
  cat >"$expected_file" <<'EOF'
vmerrorpair-step|case=handler-selection|step=outer-start|value=begin
vmerrorpair-step|case=handler-selection|step=inner-body|value=before-throw
vmerrorpair-step|case=handler-selection|step=inner-catch|value=handlerSelection
vmerrorpair-step|case=handler-selection|step=after-inner|value=continued
vmerrorpair-step|case=handler-selection|step=after-outer|value=done
vmerrorpair-summary|case=handler-selection|arms=5
EOF
  ve8_detector_controls "$expected_file"
  vpair_common_detector_controls VE8 handler-selection 5 "$expected_file"
  vpair_check VE8 handler-selection 5 "$expected_file"
  printf 'VE8 ok: handler selection compiled and reference sides trace the inner typed handler matching handlerSelection, the post-try continuation continuing and the outer handler not firing, byte-equal with arms=5 and verdict=match\n'
}

check_ve9() {
  local expected_file="$tmp/ve9.expected"
  cat >"$expected_file" <<'EOF'
vmerrorpair-step|case=rethrow|step=outer-start|value=begin
vmerrorpair-step|case=rethrow|step=inner-body|value=before-rethrow
vmerrorpair-step|case=rethrow|step=inner-catch|value=rethrowInner
vmerrorpair-step|case=rethrow|step=outer-catch|value=rethrowOuter
vmerrorpair-step|case=rethrow|step=after-try|value=continued
vmerrorpair-summary|case=rethrow|arms=5
EOF
  ve9_detector_controls "$expected_file"
  vpair_common_detector_controls VE9 rethrow 5 "$expected_file"
  vpair_check VE9 rethrow 5 "$expected_file"
  printf 'VE9 ok: rethrow compiled and reference sides trace the inner handler rethrowing rethrowOuter to the outer typed handler, then the post-try continuation continuing, byte-equal with arms=5 and verdict=match\n'
}

check_ve10() {
  local expected_file="$tmp/ve10.expected"
  cat >"$expected_file" <<'EOF'
vmerrorpair-step|case=close-tail|step=control-body|value=before-throw
vmerrorpair-step|case=close-tail|step=control-catch|value=ordinaryCatch
vmerrorpair-step|case=close-tail|step=close-start|value=begin
vmerrorpair-step|case=close-tail|step=terminal|value=closeTail
vmerrorpair-summary|case=close-tail|arms=4
EOF
  ve10_detector_controls "$expected_file"
  vpair_common_detector_controls VE10 close-tail 4 "$expected_file"
  vpair_check VE10 close-tail 4 "$expected_file"
  if grep -q 'step=catch-fired' "$tmp/VE10-recorded.stdout"; then
    then_failed "VE10 Then: the close-tail transcript contains a catch-fired step" \
      "recorded transcript: $(cat "$tmp/VE10-recorded.stdout")"
  fi
  if ! grep -q 'step=control-catch|value=ordinaryCatch' "$tmp/VE10-recorded.stdout"; then
    then_failed "VE10 Then: the close-tail transcript is missing the ordinary control-catch affirmative control" \
      "recorded transcript: $(cat "$tmp/VE10-recorded.stdout")"
  fi
  printf 'VE10 ok: close-tail compiled and reference sides trace the ordinary catch control firing and the post-close tail throw reaching terminal closeTail without catch-fired, byte-equal with arms=4 and verdict=match\n'
}

case "$scenario" in
  VE1) check_ve1 ;;
  VE2) check_ve2 ;;
  VE3) check_ve3 ;;
  VE4) check_ve4 ;;
  VE5) check_ve5 ;;
  VE6) check_ve6 ;;
  VE7) check_ve7 ;;
  VE8) check_ve8 ;;
  VE9) check_ve9 ;;
  VE10) check_ve10 ;;
  VE11) check_ve11 ;;
esac

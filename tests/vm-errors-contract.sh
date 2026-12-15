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
#   nix develop -c bash tests/vm-errors-contract.sh VE2
#   nix develop -c bash tests/vm-errors-contract.sh VE3
#   nix develop -c bash tests/vm-errors-contract.sh VE4
#   nix develop -c bash tests/vm-errors-contract.sh VE5
#   nix develop -c bash tests/vm-errors-contract.sh VE6
#   nix develop -c bash tests/vm-errors-contract.sh VE7

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

scenario="${1:-}"
case "$scenario" in
  VE1 | VE2 | VE3 | VE4 | VE5 | VE6 | VE7) ;;
  *)
    printf 'usage: %s VE1|VE2|VE3|VE4|VE5|VE6|VE7\n' "$0" >&2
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

case "$scenario" in
  VE1) check_ve1 ;;
  VE2) check_ve2 ;;
  VE3) check_ve3 ;;
  VE4) check_ve4 ;;
  VE5) check_ve5 ;;
  VE6) check_ve6 ;;
  VE7) check_ve7 ;;
esac

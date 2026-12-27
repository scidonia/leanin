#!/usr/bin/env bash
#
# The pinned-body route and owner-lane delivery contract. See tests/machine-await-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/machine-await-contract.sh MA1
#
# MA1: a served pinned handler on worker 0 of a two-worker metered executor calls
# `(PinnedConn.route pc).run body`. The body records its thread, firing lane, the bound context built through
# the route's `newOpCtx` on the `PinnedConn` handed to it (worker, token match, wake, stop capability, owner
# match), routes stop registration and retirement, and its fixed value; the handler records the unbound
# contrast from `PinnedConn.route pc` before the run, the returned channel/value and its continuation thread.
#
# MA2: two one-carrier metered executors e0 and e1 each serve a public group route. Handler A on e0 stores its
# `PinnedConn` in a shared slot and runs its own route control; handler B on e1 calls
# `(PinnedConn.route pcA).run` on handler A's connection (different executor token, same worker index 0) and
# then runs the same route on its own connection as the same-run affirmative control. The foreign call throws
# a typed pinned error with the body unrun; the control body runs once on e1 worker 0 with its recorded value.
#
# MA8-MA11: the refused-delivery, focused-stop and scope-cancellation outcome scenarios. MA8 stops a pinned
# handler's executor while the compiled machine waits on an op-route operation; MA9 cancels a scope whose wait
# action completes the operation on worker 1 with a typed error, beside a same-run direct-call control; MA10
# and MA11 stop the first executor while the parent machine is parked on a spawn join or spawn-await whose
# child runs on a separate one-carrier executor, then release the child after stop to observe the refused
# late completion.
#
# MA12-MA13: spawned scripted bracket-task settlement awaited by a compiled machine. MA12 awaits a bracket task
# built with the public optional ordinary-completion failure sink over a fresh two-worker executor, observing
# success, body-channel error, ordinary finalizer failure over body value/error, and cancellation with a
# successful or failing finalizer. MA13 awaits a bracket task spawned on worker 1 from a PinnedConn-carried
# compiled machine, observing owner-lane resume and cleanup delivery, the failure-sink finalizer-failure arm,
# and cancellation preservation.
#
# MA14-MA16: machine-awaitable pinned sends. MA14 awaits `PinnedConn.sendAsync`/`PinnedConn.sendAllAsync` from a
# compiled PinnedConn-carried machine, direct `.step` calls and retained `PinnedConn.send`/`sendAll` controls,
# checking full-write bytes, array order, empty no-op settlement and owner-lane resume over loopback peers. MA15
# checks typed `.io`/`.closed` outcomes for absent/foreign-lane refusals, an owner executor stop, an explicit
# `PinnedConn.close` on a live owner (`.io`) and an owner executor stop while a large write is parked. MA16
# checks direct cancellation, compiled route stop/abort and a parked direct-path owner executor stop with
# exact-once withdrawal, owner-lane settlement and inert late completion.
#
# MA17 is a pure-text documentation and awaitability-surface detector over the owned reader pages. It runs no
# Lean build, caller, loopback peer, network or clock; it checks the same-run affirmative control anchors before
# the required machine-awaitable pinned send rows, notes, claims and the implemented owner-origin commit state
# with its retained registration and limits, then the retained anchors.
#
# Exit: 0 when the selected scenario's record and same-run controls hold; 1 when the scenario's own Then fails;
# 2 on a setup error (build, compile, link, run, watchdog, connection, missing/repeated/malformed record, or a
# detector self-control that did not reject its near miss).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_MACHINE_AWAIT_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_MACHINE_AWAIT_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  MA1 | MA2 | MA3 | MA4 | MA5 | MA6 | MA7 | MA8 | MA9 | MA10 | MA11 | MA12 | MA13 | MA14 | MA15 | MA16 | MA17) ;;
  *)
    printf 'setup error: usage: %s MA1|MA2|MA3|MA4|MA5|MA6|MA7|MA8|MA9|MA10|MA11|MA12|MA13|MA14|MA15|MA16|MA17\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'machine-await-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'machine-await-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# --- MA17: pure-text documentation and awaitability-surface detector (no Lean build) ---
ma17_bit() {
  if grep -Fq -- "$2" "$1"; then printf 1; else printf 0; fi
}

ma17_exact_bit() {
  if grep -Fxq -- "$2" "$1"; then printf 1; else printf 0; fi
}

ma17_in_note_bit() {
  if awk -v pfx="$2" -v phrase="$3" '
    BEGIN { inblock = 0; buf = ""; found = 0 }
    {
      if (!inblock && index($0, pfx) == 1) {
        inblock = 1
        buf = $0
      } else if (inblock) {
        if ($0 == "") {
          if (index(buf, phrase) > 0) found = 1
          inblock = 0
          buf = ""
        } else {
          buf = buf " " $0
        }
      }
    }
    END {
      if (inblock && index(buf, phrase) > 0) found = 1
      exit(found ? 0 : 1)
    }
  ' "$1"; then
    printf 1
  else
    printf 0
  fi
}

ma17_in_row_bit() {
  if awk -v pfx="$2" -v phrase="$3" '
    index($0, pfx) == 1 && index($0, phrase) > 0 { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$1"; then
    printf 1
  else
    printf 0
  fi
}

ma17_spec_row_bit() {
  if awk -v pfx="$2" '
    index($0, pfx) == 1 {
      line = $0
      n = gsub(/\|/, "|", line)
      if (n == 7 && substr($0, length($0), 1) == "|") found = 1
    }
    END { exit(found ? 0 : 1) }
  ' "$1"; then
    printf 1
  else
    printf 0
  fi
}

ma17_text_bit() {
  if grep -Fq -- "$2" <<< "$1"; then printf 1; else printf 0; fi
}

ma17_text_both_bit() {
  if grep -Fq -- "$2" <<< "$1" && grep -Fq -- "$3" <<< "$1"; then printf 1; else printf 0; fi
}

ma17_status_bit() {
  if "$@"; then printf 1; else printf 0; fi
}

ma17_in_note_both_bit() {
  local first second
  first="$(ma17_in_note_bit "$1" "$2" "$3")"
  second="$(ma17_in_note_bit "$1" "$2" "$4")"
  if [ "$first" = 1 ] && [ "$second" = 1 ]; then printf 1; else printf 0; fi
}

ma17_not_in_note_bit() {
  if [ "$(ma17_in_note_bit "$1" "$2" "$3")" = 0 ]; then printf 1; else printf 0; fi
}

ma17_not_in_notes_bit() {
  if [ "$(ma17_in_note_bit "$1" "$2" "$4")" = 0 ] &&
    [ "$(ma17_in_note_bit "$1" "$3" "$4")" = 0 ]; then
    printf 1
  else
    printf 0
  fi
}

ma17_old_deferral_phrases=(
  'The owner-origin commit fast path (S2) is deferred:'
  '**S2 deferral:** the owner-origin commit fast path is not implemented;'
  '**S2 deferral.**'
  'The owner-origin commit fast path is deferred:'
  '**Owner-origin commit fast-path deferral (S2).**'
  'the owner-origin commit fast path (S2) is deferred'
)

ma17_old_deferral_in_text() {
  local phrase
  for phrase in "${ma17_old_deferral_phrases[@]}"; do
    if grep -Fq -- "$phrase" <<< "$1"; then return 0; fi
  done
  return 1
}

ma17_old_deferral_in_file() {
  local phrase
  for phrase in "${ma17_old_deferral_phrases[@]}"; do
    if grep -Fq -- "$phrase" "$1"; then return 0; fi
  done
  return 1
}

ma17_old_deferral_in_docs() {
  local file
  for file in "$@"; do
    if ma17_old_deferral_in_file "$file"; then return 0; fi
  done
  return 1
}

ma17_old_no_fast_path_phrases=(
  'The per-await stop registration is retained, and no no-controls fast path is implemented or claimed.'
  'retained per-await stop registration with no no-controls fast path'
  'no no-controls fast path is implemented or claimed'
)

ma17_old_no_fast_path_in_text() {
  local phrase
  for phrase in "${ma17_old_no_fast_path_phrases[@]}"; do
    if grep -Fq -- "$phrase" <<< "$1"; then return 0; fi
  done
  return 1
}

ma17_old_no_fast_path_in_file() {
  local phrase
  for phrase in "${ma17_old_no_fast_path_phrases[@]}"; do
    if grep -Fq -- "$phrase" "$1"; then return 0; fi
  done
  return 1
}

ma17_old_no_fast_path_in_docs() {
  local file
  for file in "$@"; do
    if ma17_old_no_fast_path_in_file "$file"; then return 0; fi
  done
  return 1
}

ma17_keys=(
  ctlIfaceRecvAsyncRow ctlIfaceRecvWithRow ctlIfaceSendRow ctlIfaceSendAllRow
  ctlAsyncControlledHeading ctlAsyncPlainHeading ctlAsyncPinnedBody ctlSpecOpRouteRow
  ctlSpecControlledRow ctlSpecPlainRow ctlSpecChannelMatrixExclusion ctlPinnedIntro
  ctlDesign04StreamNote ctlDesign06ControlledReceive ctlDecisionsD39 ctlDecisionsLastEntry
  ctlOwnerCommitSample ctlRetainedRegistrationSample ctlPostR228Sample ctlScopeSample
  ctlMeasurementSample ctlOldDeferralSample oldDeferralPresent
  ifaceSendAsyncRow ifaceSendAllAsyncRow ifaceSendNoteHeading ifaceSendAsyncSig
  ifaceSendAllAsyncSig ifaceNoClock ifaceFullWrite ifaceEmptyNoop ifaceTypedIo
  ifaceTypedClosedOwnerStop ifaceExplicitCloseIo ifaceTypedCancelled ifaceNoDeadlineBusy
  ifaceOwnerLane ifaceRouteLoweringAbort ifaceOrderNoCoalesce ifaceExistingUnchanged
  ifaceWithdrawalLimit ifaceOwnerCommit ifacePerAwaitRetained ifacePostR228 ifaceScope
  ifaceMeasurement ifaceContractCitation
  asyncSendHeading asyncSendAsyncSig asyncSendAllAsyncSig asyncRouteLowering asyncNoClock
  asyncFullWriteEmpty asyncTypedIo asyncTypedClosedOwnerStop asyncExplicitCloseIo
  asyncTypedCancelled asyncNoDeadlineBusy asyncOwnerLane asyncRouteAbort asyncOrderNoCoalesce
  asyncExistingUnchanged asyncWithdrawalLimit asyncOwnerCommit asyncPerAwaitRetained
  asyncPostR228 asyncScope asyncMeasurement
  connSendSectionHeading connSendAsyncSig connSendAllAsyncSig connNoClock connFullWrite connEmptyNoop
  connTypedClosedOwnerStop connExplicitCloseIo connNoDeadlineBusy connOwnerLane connWithdrawalLimit
  connOrderNoCoalesce connExistingUnchanged connOwnerCommitHeading connOwnerCommit
  connPerAwaitRetained connPostR228 connScope connMeasurement connLimitsBullet
  connLimitsOwnerStopClosed connLimitsOwnerCommit connIntroSend
  pinningSendHeading pinningRouteLowering pinningOwnerStopClosed pinningExplicitCloseIo
  pinningOwnerLane pinningOrderNoCoalesce pinningWithdrawal pinningOwnerCommit
  pinningPerAwaitRetained pinningPostR228 pinningScope pinningMeasurement
  ioTimersSendHeading ioTimersRouteLowering ioTimersEmptyNoop ioTimersOwnerLane ioTimersWithdrawal
  ioTimersOwnerCommit ioTimersPerAwaitRetained ioTimersPostR228 ioTimersScope ioTimersMeasurement
  specSendAsyncRow specSendAsyncRowStructure specSendAllAsyncRow specSendAllAsyncRowStructure
  specSendAsyncRowRoute specSendAsyncRowOwnerLane specSendAsyncRowExplicitCloseIo
  specSendAsyncRowLimit specSendAllAsyncRowOrder specSendAllAsyncRowLimit specSendStatusHeading
  specStatusNoNewForm specStatusLoweringUnchanged specStatusNoClock specStatusFullEmpty
  specStatusExplicitCloseIo specStatusOwnerStop specStatusCancelled specStatusOrderNoCoalesce
  specStatusOwnerLane specStatusWithdrawal specStatusRouteAbort specStatusExistingUnchanged
  specOwnerCommitHeading specOwnerCommit specPerAwaitRetained specPostR228 specScope
  specMeasurement
  readmeContractRange readmeContractSend readmeDocIndexSend agentsRange agentsSend agentsMa17
  agentsDocsDetector
  retainedIfaceStreamNote retainedIfaceControlledNote retainedIfacePlainNote
  retainedIfaceRecvWithRow retainedIfaceRecvAsyncRow retainedIfaceSendRow retainedIfaceSendAllRow
  retainedIfaceRefusalTable retainedAsyncControlledHeading retainedAsyncPlainHeading
  retainedAsyncPinnedBody retainedAsyncPinnedOnly retainedSpecOpRouteRow retainedSpecControlledRow
  retainedSpecPlainRow retainedSpecControlledStatus retainedSpecPlainStatus retainedSpecChannelMatrix
  retainedSpecChannelMatrixExclusion retainedConnControlledSection retainedConnPlainSection
  retainedDesign04StreamNote retainedDesign06Controlled retainedDecisionsLastEntry
  ctlOldNoFastPathSample oldNoFastPathPresent
  ifaceRecvWithEager ifaceRecvWithHelper ifaceRecvAsyncEager ifaceRecvAsyncHelper ifaceRecvOldLoweringAbsent
  asyncRecvControlledInternal asyncRecvPlainInternal asyncRecvClassifierUnchanged asyncRecvOldLoweringAbsent
  connRecvWithInternal connRecvAsyncInternal connRecvEagerPath connRecvEagerLimit connRecvOldLoweringAbsent
  pinningRecvEager pinningRecvOldLoweringAbsent
  ioTimersRecvEager ioTimersRecvOldLoweringAbsent
  specRecvWithRowEager specRecvAsyncRowEager specRecvWithStatusEager specRecvAsyncStatusEager
  specRecvOldLoweringAbsent decisionsP300Note done
)

ma17_value() {
  local iface="docs/interface.md"
  local async="docs/async-guide.md"
  local conn="docs/pinned-conn.md"
  local pinning="docs/design/04-pinning.md"
  local iotimers="docs/design/06-io-and-timers.md"
  local spec="docs/design/12-machine-spec.md"
  local readme="README.md"
  local agents="AGENTS.md"
  local decisions="docs/decisions.md"
  local ifaceNote='**A pinned connection exposes machine-awaitable pinned sends.**'
  local asyncNote='**Pinned send through the op route.**'
  local connResult='The result is typed directly on `LeanIn.Net.Error`:'
  local connSettle='Settlement is single and committed on the connection owner lane through the connection owner-stop registration'
  local pinningNote='**The machine-awaitable pinned sends are `PinnedConn.sendAsync` and `PinnedConn.sendAllAsync`.**'
  local ioTimersNote="$pinningNote"
  local specStatus='**Machine-awaitable pinned send status.**'
  local specOwnerCommitHeading='**Owner-origin commit fast path status.**'
  local connOwnerCommitHeading='**Owner-origin commit fast path and limits.**'
  local ownerCommitState='The owner-origin commit fast path is implemented: a commit from a registered owner lane takes the lane-only owner append with no readiness store, broadcast or wake, and a foreign or off-lane commit takes the foreign commit with readiness, broadcast and the installed wake of the target lane.'
  local retainedRegistration='The per-await stop registration is retained for awaited, parked and fallback operations; a no-controls owner-lane eager buffered receive fast path is implemented for direct pinned receives and carried compiled pinned-body `recvWith?`/`recvAsync` awaits, while the machine-awaitable pinned sends take no such path.'
  local postR228Conditions='The post-R228 stop-versus-commit arbitration, owner-affinity, accepted-prefix/remaining-suffix across short writes, in-flight buffer lifetime after a losing select arm, no-resend from a refused resume and readiness-versus-completion conditions remain preserved and contract-tested rather than newly proved.'
  local scopeStatement='D39 supplies no socket refinement proof, and these conditions remain with the #185/#188 scope decision.'
  local measurementClaim='A bounded paired measurement record with its stated limits is kept in'
  local measurementLimit='no throughput ratio or threshold is claimed outside that record, and downstream writer-bridge and h2-serve-4 paired measurement remains owned by sc-http-lean #123/#232.'
  local sendAsyncSig='PinnedConn.sendAsync (pc : PinnedConn) (data : ByteArray) : Task.EAsync LeanIn.Net.Error Unit'
  local sendAllAsyncSig='PinnedConn.sendAllAsync (pc : PinnedConn) (chunks : Array ByteArray) : Task.EAsync LeanIn.Net.Error Unit'
  case "$1" in
    ctlIfaceRecvAsyncRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' ;;
    ctlIfaceRecvWithRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' ;;
    ctlIfaceSendRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.send` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |' ;;
    ctlIfaceSendAllRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.sendAll` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |' ;;
    ctlAsyncControlledHeading) ma17_bit "$async" '**Controlled pinned receive through the op route.**' ;;
    ctlAsyncPlainHeading) ma17_bit "$async" '**Plain pinned receive through the op route.**' ;;
    ctlAsyncPinnedBody) ma17_bit "$async" '**Pinned-body machines.**' ;;
    ctlSpecOpRouteRow) ma17_bit "$spec" '| Op-route await |' ;;
    ctlSpecControlledRow) ma17_bit "$spec" '| Controlled pinned receive (`PinnedConn.recvWith?`) |' ;;
    ctlSpecPlainRow) ma17_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' ;;
    ctlSpecChannelMatrixExclusion) ma17_bit "$spec" '| Raw IO step throws | **documented exclusion retained (not covered)**' ;;
    ctlPinnedIntro) ma17_bit "$conn" 'A downstream Lean server engine hands `Runtime.serveGroupCarriers`' ;;
    ctlDesign04StreamNote) ma17_bit "$pinning" '**A pinned connection exposes a `Pinned`-typed stream record, with a buffered-reader twin.**' ;;
    ctlDesign06ControlledReceive) ma17_bit "$iotimers" '**The controlled pinned receive is `PinnedConn.recvWith?`.**' ;;
    ctlDecisionsD39) ma17_bit "$decisions" '### D39 —' ;;
    ctlDecisionsLastEntry) ma17_bit "$decisions" "and D43 is this register's last entry" ;;
    ctlOwnerCommitSample) ma17_text_bit "sample implemented wording: $ownerCommitState" "$ownerCommitState" ;;
    ctlRetainedRegistrationSample) ma17_text_bit "sample retained registration: $retainedRegistration" "$retainedRegistration" ;;
    ctlPostR228Sample) ma17_text_bit "sample post-R228 limits: $postR228Conditions" "$postR228Conditions" ;;
    ctlScopeSample) ma17_text_bit "sample scope limit: $scopeStatement" "$scopeStatement" ;;
    ctlMeasurementSample) ma17_text_both_bit "sample measurement wording: $measurementClaim [docs/PERFORMANCE.md](PERFORMANCE.md); $measurementLimit" "$measurementClaim" "$measurementLimit" ;;
    ctlOldDeferralSample) ma17_status_bit ma17_old_deferral_in_text 'sample text: **S2 deferral.** The owner-origin commit fast path is deferred:' ;;
    oldDeferralPresent) ma17_status_bit ma17_old_deferral_in_docs "$iface" "$async" "$conn" "$pinning" "$iotimers" "$spec" ;;
    ctlOldNoFastPathSample) ma17_status_bit ma17_old_no_fast_path_in_text 'sample text: The per-await stop registration is retained, and no no-controls fast path is implemented or claimed.' ;;
    oldNoFastPathPresent) ma17_status_bit ma17_old_no_fast_path_in_docs "$iface" "$async" "$conn" "$pinning" "$iotimers" "$spec" ;;
    ifaceSendAsyncRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.sendAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' ;;
    ifaceSendAllAsyncRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.sendAllAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' ;;
    ifaceSendNoteHeading) ma17_bit "$iface" "$ifaceNote" ;;
    ifaceSendAsyncSig) ma17_in_note_bit "$iface" "$ifaceNote" "$sendAsyncSig" ;;
    ifaceSendAllAsyncSig) ma17_in_note_bit "$iface" "$ifaceNote" "$sendAllAsyncSig" ;;
    ifaceNoClock) ma17_in_note_bit "$iface" "$ifaceNote" 'They take no `Clock`, no deadline, no timer, no controls and no per-call stop handle.' ;;
    ifaceFullWrite) ma17_in_note_bit "$iface" "$ifaceNote" 'Success is `.ok ()` only when every byte or every chunk was written in array order, with no short-write count in success' ;;
    ifaceEmptyNoop) ma17_in_note_bit "$iface" "$ifaceNote" 'an empty `ByteArray` or empty chunks array settles `.ok ()` once on the calling owner-lane step as an explicit no-op after the connection owner check, without a socket submission or stop registration' ;;
    ifaceTypedIo) ma17_in_note_bit "$iface" "$ifaceNote" '`.error (.io ...)` for a raw write or loop failure (including registration-ticket exhaustion, a refused submission, or an absent or foreign-lane refusal before any socket writes)' ;;
    ifaceTypedClosedOwnerStop) ma17_in_note_bit "$iface" "$ifaceNote" '`.error .closed` for the owner-stop settlement — the owner executor stopped, the owner stop registration was refused before submission, or the registered closed settlement was published' ;;
    ifaceExplicitCloseIo) ma17_in_note_bit "$iface" "$ifaceNote" 'An explicit `PinnedConn.close` on a live owner executor closes the handle, so a following send submits against the closed handle and reports `.error (.io detail)` with non-empty carrier detail rather than `.closed`.' ;;
    ifaceTypedCancelled) ma17_in_note_bit "$iface" "$ifaceNote" '`.error .cancelled` for operation-context cancellation through `Task.Task.cancel`/`Runtime.Leaf.cancel`, whose pre-settlement drain runs the operation' ;;
    ifaceNoDeadlineBusy) ma17_in_note_bit "$iface" "$ifaceNote" 'no `.deadline` or `.busy` is produced' ;;
    ifaceOwnerLane) ma17_in_note_bit "$iface" "$ifaceNote" 'commits one first-wins settlement through the connection owner-stop registration onto the connection owner lane, so the first resumed caller or continuation runs there' ;;
    ifaceRouteLoweringAbort) ma17_in_note_bit "$iface" "$ifaceNote" 'A compiled pinned-body await lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change; the compiled pinned-body `PinnedConnRoute.awaitOp` closed abort (MA8, MA10, MA11) is preserved unchanged.' ;;
    ifaceOrderNoCoalesce) ma17_in_note_bit "$iface" "$ifaceNote" 'Each call is one write submission in program order: no hidden coalescing, reordering, retry or resend; callers coalesce explicitly with `sendAllAsync`.' ;;
    ifaceExistingUnchanged) ma17_in_note_bit "$iface" "$ifaceNote" 'Existing pinned `PinnedConn.send`/`sendAll` keep their `Pinned Unit` signatures, `IO.Error` channel and behavior unchanged.' ;;
    ifaceWithdrawalLimit) ma17_in_note_bit "$iface" "$ifaceNote" '**Withdrawal limit:** an accepted native libuv write request cannot be recalled; withdrawal removes this operation' ;;
    ifaceOwnerCommit) ma17_in_note_bit "$iface" "$ifaceNote" "$ownerCommitState" ;;
    ifacePerAwaitRetained) ma17_in_note_bit "$iface" "$ifaceNote" "$retainedRegistration" ;;
    ifacePostR228) ma17_in_note_bit "$iface" "$ifaceNote" "$postR228Conditions" ;;
    ifaceScope) ma17_in_note_bit "$iface" "$ifaceNote" "$scopeStatement" ;;
    ifaceMeasurement) ma17_in_note_both_bit "$iface" "$ifaceNote" "$measurementClaim" "$measurementLimit" ;;
    ifaceContractCitation) ma17_in_note_bit "$iface" "$ifaceNote" '(MA14–MA17)' ;;
    asyncSendHeading) ma17_bit "$async" "$asyncNote" ;;
    asyncSendAsyncSig) ma17_in_note_bit "$async" "$asyncNote" "$sendAsyncSig" ;;
    asyncSendAllAsyncSig) ma17_in_note_bit "$async" "$asyncNote" "$sendAllAsyncSig" ;;
    asyncRouteLowering) ma17_in_note_bit "$async" "$asyncNote" 'lower through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    asyncNoClock) ma17_in_note_bit "$async" "$asyncNote" 'They take no `Clock`, no deadline, no timer, no controls and no per-call stop handle.' ;;
    asyncFullWriteEmpty) ma17_in_note_bit "$async" "$asyncNote" '`.ok ()` means every byte or every chunk was written in array order with no short-write count; an empty `ByteArray` or empty chunks array settles `.ok ()` once on the owner lane as an explicit no-op after the owner-lane check without a socket submission or stop registration' ;;
    asyncTypedIo) ma17_in_note_bit "$async" "$asyncNote" '`.error (.io ...)` for a raw write or loop failure, registration-ticket exhaustion, a refused submission, or an absent or foreign-lane refusal before any socket writes' ;;
    asyncTypedClosedOwnerStop) ma17_in_note_bit "$async" "$asyncNote" '`.error .closed` for the owner-stop settlement (the owner executor stopped, the owner stop registration was refused before submission, or the registered closed settlement was published)' ;;
    asyncExplicitCloseIo) ma17_in_note_bit "$async" "$asyncNote" 'An explicit `PinnedConn.close` on a live owner executor yields `.error (.io detail)` with non-empty carrier detail on a later send, not `.closed`.' ;;
    asyncTypedCancelled) ma17_in_note_bit "$async" "$asyncNote" '`.error .cancelled` for operation-context cancellation through `Task.Task.cancel`/`Runtime.Leaf.cancel`, whose pre-settlement drain runs the operation' ;;
    asyncNoDeadlineBusy) ma17_in_note_bit "$async" "$asyncNote" '`.deadline` and `.busy` are not produced' ;;
    asyncOwnerLane) ma17_in_note_bit "$async" "$asyncNote" 'Owner-lane delivery holds: the connection owner-stop registration commits the single settlement item onto the connection owner lane' ;;
    asyncRouteAbort) ma17_in_note_bit "$async" "$asyncNote" 'a compiled pinned-body `route.awaitOp` stop preserves its existing closed abort (MA8, MA10, MA11)' ;;
    asyncOrderNoCoalesce) ma17_in_note_bit "$async" "$asyncNote" 'Each call is one write submission in program order with no hidden coalescing, reordering, retry or resend; callers coalesce explicitly with `sendAllAsync`.' ;;
    asyncExistingUnchanged) ma17_in_note_bit "$async" "$asyncNote" 'Existing pinned `PinnedConn.send`/`sendAll` keep their signatures and behavior unchanged.' ;;
    asyncWithdrawalLimit) ma17_in_note_bit "$async" "$asyncNote" '**Withdrawal limit:** a native libuv write request already accepted by a loop cannot be recalled; withdrawal removes this operation' ;;
    asyncOwnerCommit) ma17_in_note_bit "$async" "$asyncNote" "$ownerCommitState" ;;
    asyncPerAwaitRetained) ma17_in_note_bit "$async" "$asyncNote" "$retainedRegistration" ;;
    asyncPostR228) ma17_in_note_bit "$async" "$asyncNote" "$postR228Conditions" ;;
    asyncScope) ma17_in_note_bit "$async" "$asyncNote" "$scopeStatement" ;;
    asyncMeasurement) ma17_in_note_both_bit "$async" "$asyncNote" "$measurementClaim" "$measurementLimit" ;;
    connSendSectionHeading) ma17_bit "$conn" '## The machine-awaitable pinned sends (PinnedConn.sendAsync, PinnedConn.sendAllAsync)' ;;
    connSendAsyncSig) ma17_bit "$conn" "$sendAsyncSig" ;;
    connSendAllAsyncSig) ma17_bit "$conn" "$sendAllAsyncSig" ;;
    connNoClock) ma17_in_note_bit "$conn" 'Their declarations and contract are in `LeanIn/Runtime/Net.lean`' 'They take no `Clock`, no deadline, no timer, no controls and no per-call stop handle.' ;;
    connFullWrite) ma17_in_note_bit "$conn" "$connResult" '`.ok ()` means every byte or every chunk was written in array order, with no short-write count in success.' ;;
    connEmptyNoop) ma17_in_note_bit "$conn" "$connResult" 'An empty `ByteArray` (`data.size = 0`) or empty chunks array (`chunks.size = 0`) settles `.ok ()` once on the calling owner-lane step as an explicit no-op after the connection owner-lane check, without a socket submission or stop registration' ;;
    connTypedClosedOwnerStop) ma17_in_note_bit "$conn" "$connResult" '`.error .closed` is the owner-stop settlement — the owner executor stopped, the owner stop registration was refused before submission, or the registered closed settlement was published' ;;
    connExplicitCloseIo) ma17_in_note_bit "$conn" "$connResult" 'an explicit `PinnedConn.close` on a live owner executor closes the handle, so a following send submits against that closed handle and reports `.error (.io detail)` with non-empty carrier detail rather than `.closed`' ;;
    connNoDeadlineBusy) ma17_in_note_bit "$conn" "$connResult" '`.deadline` and `.busy` are not produced' ;;
    connOwnerLane) ma17_in_note_bit "$conn" "$connSettle" 'so the first resumed caller or continuation runs there' ;;
    connWithdrawalLimit) ma17_in_note_bit "$conn" "$connSettle" '**Limit:** withdrawing this operation' ;;
    connOrderNoCoalesce) ma17_in_note_bit "$conn" "$connSettle" 'Each call is one write submission in program order with no hidden coalescing, reordering, retry or resend; callers coalesce explicitly with `sendAllAsync`.' ;;
    connExistingUnchanged) ma17_in_note_bit "$conn" "$connSettle" 'Existing pinned `PinnedConn.send`/`sendAll` keep their `Pinned Unit` signatures, `IO.Error` channel and behavior unchanged.' ;;
    connOwnerCommitHeading) ma17_bit "$conn" "$connOwnerCommitHeading" ;;
    connOwnerCommit) ma17_in_note_bit "$conn" "$connOwnerCommitHeading" "$ownerCommitState" ;;
    connPerAwaitRetained) ma17_in_note_bit "$conn" "$connOwnerCommitHeading" "$retainedRegistration" ;;
    connPostR228) ma17_in_note_bit "$conn" "$connOwnerCommitHeading" "$postR228Conditions" ;;
    connScope) ma17_in_note_bit "$conn" "$connOwnerCommitHeading" "$scopeStatement" ;;
    connMeasurement) ma17_in_note_both_bit "$conn" "$connOwnerCommitHeading" "$measurementClaim" "$measurementLimit" ;;
    connLimitsBullet) ma17_in_note_bit "$conn" '- `PinnedConn.sendAsync`' 'write every byte or chunk in program order with no hidden coalescing, reordering, retry or resend' ;;
    connLimitsOwnerStopClosed) ma17_in_note_bit "$conn" '- `PinnedConn.sendAsync`' 'Their owner-stop settlement is `.error .closed`, while an explicit `PinnedConn.close` on a live owner executor reports `.error (.io detail)`' ;;
    connLimitsOwnerCommit) ma17_in_note_bit "$conn" '- `PinnedConn.sendAsync`' "$ownerCommitState" ;;
    connIntroSend) ma17_bit "$conn" 'that a machine-awaitable send writes every byte or chunk in order and settles an empty payload as an explicit no-op' ;;
    pinningSendHeading) ma17_bit "$pinning" "$pinningNote" ;;
    pinningRouteLowering) ma17_in_note_bit "$pinning" "$pinningNote" 'lowered through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    pinningOwnerStopClosed) ma17_in_note_bit "$pinning" "$pinningNote" '`.error .closed` is the owner-stop settlement (owner executor stopped, stop registration refused or registered closed settlement published)' ;;
    pinningExplicitCloseIo) ma17_in_note_bit "$pinning" "$pinningNote" 'an explicit `PinnedConn.close` on a live owner reports `.error (.io detail)` with non-empty carrier detail rather than `.closed`' ;;
    pinningOwnerLane) ma17_in_note_bit "$pinning" "$pinningNote" 'commits the single first-wins settlement on the connection owner lane' ;;
    pinningOrderNoCoalesce) ma17_in_note_bit "$pinning" "$pinningNote" 'one write submission in program order with no hidden coalescing, reordering, retry or resend' ;;
    pinningWithdrawal) ma17_in_note_bit "$pinning" "$pinningNote" 'Withdrawing the Lean registration makes completion inert, but an accepted native libuv write request cannot be recalled' ;;
    pinningOwnerCommit) ma17_in_note_bit "$pinning" "$pinningNote" "$ownerCommitState" ;;
    pinningPerAwaitRetained) ma17_in_note_bit "$pinning" "$pinningNote" "$retainedRegistration" ;;
    pinningPostR228) ma17_in_note_bit "$pinning" "$pinningNote" "$postR228Conditions" ;;
    pinningScope) ma17_in_note_bit "$pinning" "$pinningNote" "$scopeStatement" ;;
    pinningMeasurement) ma17_in_note_both_bit "$pinning" "$pinningNote" "$measurementClaim" "$measurementLimit" ;;
    ioTimersSendHeading) ma17_bit "$iotimers" "$ioTimersNote" ;;
    ioTimersRouteLowering) ma17_in_note_bit "$iotimers" "$ioTimersNote" 'lowered in a `PinnedConn`-carried compiled machine through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    ioTimersEmptyNoop) ma17_in_note_bit "$iotimers" "$ioTimersNote" 'an empty `ByteArray` or empty chunks array settles `.ok ()` once on the calling owner-lane step as an explicit no-op after the connection owner-lane check without a socket submission' ;;
    ioTimersOwnerLane) ma17_in_note_bit "$iotimers" "$ioTimersNote" 'Settlement is single and committed on the connection owner lane through the connection owner-stop registration' ;;
    ioTimersWithdrawal) ma17_in_note_bit "$iotimers" "$ioTimersNote" '**Withdrawal limit:** a native libuv write request already accepted by a loop cannot be recalled' ;;
    ioTimersOwnerCommit) ma17_in_note_bit "$iotimers" "$ioTimersNote" "$ownerCommitState" ;;
    ioTimersPerAwaitRetained) ma17_in_note_bit "$iotimers" "$ioTimersNote" "$retainedRegistration" ;;
    ioTimersPostR228) ma17_in_note_bit "$iotimers" "$ioTimersNote" "$postR228Conditions" ;;
    ioTimersScope) ma17_in_note_bit "$iotimers" "$ioTimersNote" "$scopeStatement" ;;
    ioTimersMeasurement) ma17_in_note_both_bit "$iotimers" "$ioTimersNote" "$measurementClaim" "$measurementLimit" ;;
    specSendAsyncRow) ma17_bit "$spec" '| Plain pinned send (`PinnedConn.sendAsync`) |' ;;
    specSendAsyncRowStructure) ma17_spec_row_bit "$spec" '| Plain pinned send (`PinnedConn.sendAsync`) |' ;;
    specSendAllAsyncRow) ma17_bit "$spec" '| Vectored pinned send (`PinnedConn.sendAllAsync`) |' ;;
    specSendAllAsyncRowStructure) ma17_spec_row_bit "$spec" '| Vectored pinned send (`PinnedConn.sendAllAsync`) |' ;;
    specSendAsyncRowRoute) ma17_in_row_bit "$spec" '| Plain pinned send (`PinnedConn.sendAsync`) |' 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    specSendAsyncRowOwnerLane) ma17_in_row_bit "$spec" '| Plain pinned send (`PinnedConn.sendAsync`) |' 'runs on the connection owner lane via the owner-stop commit' ;;
    specSendAsyncRowExplicitCloseIo) ma17_in_row_bit "$spec" '| Plain pinned send (`PinnedConn.sendAsync`) |' 'an explicit `PinnedConn.close` on a live owner yields `.error (.io detail)` with non-empty carrier detail' ;;
    specSendAsyncRowLimit) ma17_in_row_bit "$spec" '| Plain pinned send (`PinnedConn.sendAsync`) |' 'Limit: an accepted native libuv write request cannot be recalled; withdrawal removes this operation' ;;
    specSendAllAsyncRowOrder) ma17_in_row_bit "$spec" '| Vectored pinned send (`PinnedConn.sendAllAsync`) |' 'every chunk was written in array order as one submission with no short-write count in success' ;;
    specSendAllAsyncRowLimit) ma17_in_row_bit "$spec" '| Vectored pinned send (`PinnedConn.sendAllAsync`) |' 'shim owns a copy of the chunks and a peer may still receive bytes submitted before close or cancellation' ;;
    specSendStatusHeading) ma17_bit "$spec" "$specStatus" ;;
    specStatusNoNewForm) ma17_in_note_bit "$spec" "$specStatus" 'add no channel or compiler form' ;;
    specStatusLoweringUnchanged) ma17_in_note_bit "$spec" "$specStatus" 'with the pinned-body `route.awaitOp` lowering unchanged and no compiler or classifier change' ;;
    specStatusNoClock) ma17_in_note_bit "$spec" "$specStatus" 'They take no `Clock`, no deadline, no timer, no controls and no per-call stop handle.' ;;
    specStatusFullEmpty) ma17_in_note_bit "$spec" "$specStatus" '`.ok ()` is a full write with every byte or chunk written in array order and no short-write count in success; an empty `ByteArray` or empty chunks array settles `.ok ()` once on the owner lane as an explicit no-op after the owner-lane check without a socket submission or stop registration' ;;
    specStatusExplicitCloseIo) ma17_in_note_bit "$spec" "$specStatus" 'an explicit `PinnedConn.close` on a live owner executor yields `.error (.io detail)` with non-empty carrier detail' ;;
    specStatusOwnerStop) ma17_in_note_bit "$spec" "$specStatus" '`.error .closed` is the owner-stop settlement (owner executor stopped, stop registration refused or registered closed settlement published)' ;;
    specStatusCancelled) ma17_in_note_bit "$spec" "$specStatus" '`.error .cancelled` is operation-context cancellation through `Task.Task.cancel`/`Runtime.Leaf.cancel`' ;;
    specStatusOrderNoCoalesce) ma17_in_note_bit "$spec" "$specStatus" 'Each call is one write submission in program order with no hidden coalescing, reordering, retry or resend; callers coalesce explicitly with `sendAllAsync`.' ;;
    specStatusOwnerLane) ma17_in_note_bit "$spec" "$specStatus" 'Owner-lane delivery commits the single first-wins settlement through the connection owner-stop registration' ;;
    specStatusWithdrawal) ma17_in_note_bit "$spec" "$specStatus" 'Limit: an accepted native libuv write request cannot be recalled' ;;
    specStatusRouteAbort) ma17_in_note_bit "$spec" "$specStatus" 'a compiled pinned-body `route.awaitOp` closed abort (MA8, MA10, MA11) is preserved' ;;
    specStatusExistingUnchanged) ma17_in_note_bit "$spec" "$specStatus" 'Existing pinned `PinnedConn.send`/`sendAll` keep their `Pinned Unit` signatures, `IO.Error` channel and behavior unchanged.' ;;
    specOwnerCommitHeading) ma17_bit "$spec" "$specOwnerCommitHeading" ;;
    specOwnerCommit) ma17_in_note_bit "$spec" "$specOwnerCommitHeading" "$ownerCommitState" ;;
    specPerAwaitRetained) ma17_in_note_bit "$spec" "$specOwnerCommitHeading" "$retainedRegistration" ;;
    specPostR228) ma17_in_note_bit "$spec" "$specOwnerCommitHeading" "$postR228Conditions" ;;
    specScope) ma17_in_note_bit "$spec" "$specOwnerCommitHeading" "$scopeStatement" ;;
    specMeasurement) ma17_in_note_both_bit "$spec" "$specOwnerCommitHeading" "$measurementClaim" "$measurementLimit" ;;
    readmeContractRange) ma17_bit "$readme" '(MA1–MA17)' ;;
    readmeContractSend) ma17_bit "$readme" 'machine-awaitable pinned sends' ;;
    readmeDocIndexSend) ma17_bit "$readme" 'the controlled and plain machine-awaitable receives, the machine-awaitable pinned sends and the owner-lane readiness observation' ;;
    agentsRange) ma17_bit "$agents" '(also MA2–MA17)' ;;
    agentsSend) ma17_bit "$agents" 'machine-awaitable pinned sends' ;;
    agentsMa17) ma17_bit "$agents" 'MA17' ;;
    agentsDocsDetector) ma17_bit "$agents" 'documentation and awaitability detector' ;;
    retainedIfaceStreamNote) ma17_bit "$iface" '**A pinned connection exposes a stream record that generic readers compose over.**' ;;
    retainedIfaceControlledNote) ma17_bit "$iface" '**A pinned connection exposes a controlled machine-awaitable receive.**' ;;
    retainedIfacePlainNote) ma17_bit "$iface" '**A pinned connection exposes a plain machine-awaitable receive.**' ;;
    retainedIfaceRecvWithRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' ;;
    retainedIfaceRecvAsyncRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |' ;;
    retainedIfaceSendRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.send` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |' ;;
    retainedIfaceSendAllRow) ma17_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.sendAll` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |' ;;
    retainedIfaceRefusalTable) ma17_bit "$iface" '82 concrete rows over MT01–MT48' ;;
    retainedAsyncControlledHeading) ma17_bit "$async" '**Controlled pinned receive through the op route.**' ;;
    retainedAsyncPlainHeading) ma17_bit "$async" '**Plain pinned receive through the op route.**' ;;
    retainedAsyncPinnedBody) ma17_bit "$async" '**Pinned-body machines.**' ;;
    retainedAsyncPinnedOnly) ma17_bit "$async" 'its lowering is pinned-only' ;;
    retainedSpecOpRouteRow) ma17_bit "$spec" '| Op-route await |' ;;
    retainedSpecControlledRow) ma17_bit "$spec" '| Controlled pinned receive (`PinnedConn.recvWith?`) |' ;;
    retainedSpecPlainRow) ma17_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' ;;
    retainedSpecControlledStatus) ma17_bit "$spec" '**Controlled pinned receive machine-op status.**' ;;
    retainedSpecPlainStatus) ma17_bit "$spec" '**Plain pinned receive machine-op status.**' ;;
    retainedSpecChannelMatrix) ma17_bit "$spec" '**Channel matrix — status of the seven cases.**' ;;
    retainedSpecChannelMatrixExclusion) ma17_bit "$spec" '| Raw IO step throws | **documented exclusion retained (not covered)**' ;;
    retainedConnControlledSection) ma17_bit "$conn" '## The controlled, machine-awaitable receive (PinnedConn.recvWith?)' ;;
    retainedConnPlainSection) ma17_bit "$conn" '## The plain, machine-awaitable receive (PinnedConn.recvAsync)' ;;
    retainedDesign04StreamNote) ma17_bit "$pinning" '**A pinned connection exposes a `Pinned`-typed stream record, with a buffered-reader twin.**' ;;
    retainedDesign06Controlled) ma17_bit "$iotimers" '**The controlled pinned receive is `PinnedConn.recvWith?`.**' ;;
    retainedDecisionsLastEntry) ma17_bit "$decisions" "and D43 is this register's last entry" ;;
    ifaceRecvWithEager) ma17_in_note_bit "$iface" '**A pinned connection exposes a controlled machine-awaitable receive.**' 'On the no-controls owner-lane direct path and the carried compiled pinned-body awaited shape, already-buffered bytes or observed EOF settle inline through the internal `np_ctx_owner_read_buffered` export with no per-request `OwnerStop` registration/commit, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item, or native read registration' ;;
    ifaceRecvWithHelper) ma17_in_note_bit "$iface" '**A pinned connection exposes a controlled machine-awaitable receive.**' 'The internal compiler-lowering helper for the carried no-controls awaited shape falls back to `(PinnedConn.route c).awaitOp`; no existing public API, signature, awaitability row, typed outcome, field or consumer semantics changes, while the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability row or effect verb and is excluded by EN1, with classifier groups and awaitability rows unchanged' ;;
    ifaceRecvAsyncEager) ma17_in_note_bit "$iface" '**A pinned connection exposes a plain machine-awaitable receive.**' 'On the no-controls owner-lane direct path and the carried compiled pinned-body awaited shape, already-buffered bytes or observed EOF settle inline through the internal `np_ctx_owner_read_buffered` export with no per-request `OwnerStop` registration/commit, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item, or native read registration' ;;
    ifaceRecvAsyncHelper) ma17_in_note_bit "$iface" '**A pinned connection exposes a plain machine-awaitable receive.**' 'The internal compiler-lowering helper for the carried awaited shape falls back to `(PinnedConn.route c).awaitOp`; no existing public API, signature, awaitability row, typed outcome, field or consumer semantics changes, while the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability row or effect verb and is excluded by EN1, with classifier groups and awaitability rows unchanged' ;;
    ifaceRecvOldLoweringAbsent) ma17_not_in_notes_bit "$iface" '**A pinned connection exposes a controlled machine-awaitable receive.**' '**A pinned connection exposes a plain machine-awaitable receive.**' 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    asyncRecvControlledInternal) ma17_in_note_bit "$async" '**Controlled pinned receive through the op route.**' 'on the carried connection with default controls (no deadline, no stop) is recognized by an internal compiler-lowering helper that first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the owner-lane eager buffered receive and falls back to `(PinnedConn.route c).awaitOp`' ;;
    asyncRecvPlainInternal) ma17_in_note_bit "$async" '**Plain pinned receive through the op route.**' 'on the carried connection is recognized by an internal compiler-lowering helper that first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the owner-lane eager buffered receive and falls back to `(PinnedConn.route c).awaitOp`' ;;
    asyncRecvClassifierUnchanged) ma17_in_note_bit "$async" '**Controlled pinned receive through the op route.**' 'the classifier groups, awaitability rows and public signatures are unchanged (the internal lowering exception)' ;;
    asyncRecvOldLoweringAbsent) ma17_not_in_notes_bit "$async" '**Controlled pinned receive through the op route.**' '**Plain pinned receive through the op route.**' 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    connRecvWithInternal) ma17_in_note_bit "$conn" 'Its signature and controls are in `LeanIn/Runtime/Net.lean`' 'on the carried connection with default controls (no deadline, no stop) is recognized by an internal compiler-lowering helper that first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the owner-lane eager buffered receive and falls back to `(PinnedConn.route c).awaitOp`' ;;
    connRecvAsyncInternal) ma17_in_note_bit "$conn" 'Its declaration and contract are in `LeanIn/Runtime/Net.lean`' 'on the carried connection is recognized by an internal compiler-lowering helper that first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the owner-lane eager buffered receive and falls back to `(PinnedConn.route c).awaitOp`' ;;
    connRecvEagerPath) ma17_in_note_bit "$conn" '`PinnedConn.recvOnDeliverRoute` and `PinnedConn.recv?` first drain any pending connection-private lookahead (`takeLookahead`) in stream order and then attempt the owner-lane eager buffered receive path' 'On an eager buffered success, already-buffered bytes are copied out or an observed EOF is reported inline on the owner thread and settled through the existing typed outcome with no per-request `OwnerStop` registration/commit, `Leaf.watchCancel` observer, `Task.Cancel.new`, `Task.Join`/pinned-lane `Task.Item`, or native read registration' ;;
    connRecvEagerLimit) ma17_in_note_bit "$conn" '**Limit:**' 'The first EOF before the native EOF flag is observed falls back to the existing typed path, while repeated EOF after EOF observation is eager.' ;;
    connRecvOldLoweringAbsent) ma17_not_in_notes_bit "$conn" 'Its signature and controls are in `LeanIn/Runtime/Net.lean`' 'Its declaration and contract are in `LeanIn/Runtime/Net.lean`' 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    pinningRecvEager) ma17_in_note_bit "$pinning" '**A pinned connection exposes a `Pinned`-typed stream record, with a buffered-reader twin.**' 'On the no-controls owner-lane direct path and the carried compiled awaited shape, already-buffered bytes or observed EOF settle inline through `np_ctx_owner_read_buffered` with no per-request `OwnerStop` registration/commit, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item, or native read registration' ;;
    pinningRecvOldLoweringAbsent) ma17_not_in_note_bit "$pinning" '**A pinned connection exposes a `Pinned`-typed stream record, with a buffered-reader twin.**' 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    ioTimersRecvEager) ma17_in_note_bit "$iotimers" '**The controlled pinned receive is `PinnedConn.recvWith?`.**' 'On the no-controls owner-lane direct path and the carried compiled awaited shape, already-buffered bytes or observed EOF settle inline through `np_ctx_owner_read_buffered`' ;;
    ioTimersRecvOldLoweringAbsent) ma17_not_in_note_bit "$iotimers" '**The controlled pinned receive is `PinnedConn.recvWith?`.**' 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change' ;;
    specRecvWithRowEager) ma17_in_row_bit "$spec" '| Controlled pinned receive (`PinnedConn.recvWith?`) |' 'is recognized on the carried connection with default controls by an internal compiler-lowering helper that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`)' ;;
    specRecvAsyncRowEager) ma17_in_row_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' 'is recognized on the carried connection by an internal compiler-lowering helper that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`)' ;;
    specRecvWithStatusEager) ma17_in_note_bit "$spec" '**Controlled pinned receive machine-op status.**' 'with an internal compiler-lowering helper for the carried no-controls awaited shape that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`)' ;;
    specRecvAsyncStatusEager) ma17_in_note_bit "$spec" '**Plain pinned receive machine-op status.**' 'with an internal compiler-lowering helper for the carried awaited shape that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`)' ;;
    specRecvOldLoweringAbsent)
      if [ "$(ma17_in_row_bit "$spec" '| Controlled pinned receive (`PinnedConn.recvWith?`) |' 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change')" = 0 ] &&
        [ "$(ma17_in_row_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change')" = 0 ] &&
        [ "$(ma17_in_note_bit "$spec" '**Controlled pinned receive machine-op status.**' 'with the pinned-body `route.awaitOp` lowering unchanged and no compiler or classifier change')" = 0 ] &&
        [ "$(ma17_in_note_bit "$spec" '**Plain pinned receive machine-op status.**' 'with the pinned-body `route.awaitOp` lowering unchanged and no compiler or classifier change')" = 0 ]; then
        printf 1
      else
        printf 0
      fi ;;
    decisionsP300Note) ma17_in_note_both_bit "$decisions" '**Later state — pinned receive eager/fallback lowering exception (P300).**' 'private lowering-time helpers recognize a carried no-controls operand of either `awaitOp` spelling and emit the internal pure-headed `PinnedConnEagerAwaitPlan` helpers' 'No existing public API/signature/typed-outcome/field or consumer semantic change is made; the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) adds no type attribute, effect verb, awaitability table row, classifier-recognized top-level name or generated declaration and is excluded by EN1, with classifier groups and awaitability rows unchanged' ;;
    done) printf 1 ;;
    *) printf 0 ;;
  esac
}

ma17_detect() {
  local key out="record:ma17"
  for key in "${ma17_keys[@]}"; do
    out="$out|$key=$(ma17_value "$key")"
  done
  printf '%s\n' "$out"
}

load_ma17_record() {
  local tokens=() i key tok
  IFS='|' read -r -a tokens <<<"$record"
  [ "${tokens[0]:-}" = "record:ma17" ] ||
    setup_error "MA17 record does not begin with record:ma17" "record=[$record]"
  [ "${#tokens[@]}" -eq "$((1 + ${#ma17_keys[@]}))" ] ||
    setup_error "MA17 record has ${#tokens[@]} members, expected $((1 + ${#ma17_keys[@]}))" "record=[$record]"
  for i in "${!ma17_keys[@]}"; do
    key="${ma17_keys[$i]}"
    tok="${tokens[$((i + 1))]}"
    case "$tok" in
      "$key=0" | "$key=1") ;;
      *) setup_error "MA17 record member $((i + 1)) is not a $key field carrying 0 or 1" "record=[$record]" ;;
    esac
  done
}

ma17_assert() { # <key> <want> <what>
  local key="$1" want="$2" what="$3" got
  got="$(field "$record" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)" "record=[$record]"
}

run_ma17() {
  local f
  for f in docs/interface.md docs/async-guide.md docs/pinned-conn.md \
    docs/design/04-pinning.md docs/design/06-io-and-timers.md \
    docs/design/12-machine-spec.md README.md AGENTS.md docs/decisions.md; do
    [ -f "$f" ] || setup_error "$f is absent"
  done
  record="$(ma17_detect)" || setup_error "MA17 detector did not produce a record"
  load_ma17_record

  # Pass 1: same-detector affirmative controls over existing anchors.
  ma17_assert ctlIfaceRecvAsyncRow 1 "docs/interface.md does not contain the existing exact PinnedConn.recvAsync machine-op row"
  ma17_assert ctlIfaceRecvWithRow 1 "docs/interface.md does not contain the existing exact PinnedConn.recvWith? machine-op row"
  ma17_assert ctlIfaceSendRow 1 "docs/interface.md does not contain the existing exact PinnedConn.send pinned row"
  ma17_assert ctlIfaceSendAllRow 1 "docs/interface.md does not contain the existing exact PinnedConn.sendAll pinned row"
  ma17_assert ctlAsyncControlledHeading 1 "docs/async-guide.md does not contain the existing controlled pinned receive note"
  ma17_assert ctlAsyncPlainHeading 1 "docs/async-guide.md does not contain the existing plain pinned receive note"
  ma17_assert ctlAsyncPinnedBody 1 "docs/async-guide.md does not contain the existing pinned-body machines note"
  ma17_assert ctlSpecOpRouteRow 1 "docs/design/12-machine-spec.md does not contain the existing | Op-route await | row"
  ma17_assert ctlSpecControlledRow 1 "docs/design/12-machine-spec.md does not contain the existing controlled pinned receive row"
  ma17_assert ctlSpecPlainRow 1 "docs/design/12-machine-spec.md does not contain the existing plain pinned receive row"
  ma17_assert ctlSpecChannelMatrixExclusion 1 "docs/design/12-machine-spec.md does not contain the existing channel matrix raw-IO exclusion row"
  ma17_assert ctlPinnedIntro 1 "docs/pinned-conn.md does not contain the existing accepted-connection intro anchor"
  ma17_assert ctlDesign04StreamNote 1 "docs/design/04-pinning.md does not contain the existing pinned stream record note"
  ma17_assert ctlDesign06ControlledReceive 1 "docs/design/06-io-and-timers.md does not contain the existing controlled pinned receive note"
  ma17_assert ctlDecisionsD39 1 "docs/decisions.md does not contain the retained D39 heading"
  ma17_assert ctlDecisionsLastEntry 1 "docs/decisions.md does not retain the D43 last-entry sentence"
  ma17_assert ctlOwnerCommitSample 1 "the owner-origin commit literal detector did not find its present sample"
  ma17_assert ctlRetainedRegistrationSample 1 "the retained-registration literal detector did not find its present sample"
  ma17_assert ctlPostR228Sample 1 "the post-R228 literal detector did not find its present sample"
  ma17_assert ctlScopeSample 1 "the scope literal detector did not find its present sample"
  ma17_assert ctlMeasurementSample 1 "the measurement literal detector did not find its present sample"
  ma17_assert ctlOldDeferralSample 1 "the old-deferral detector did not find its present sample"
  ma17_assert ctlOldNoFastPathSample 1 "the old no-no-controls-fast-path detector did not find its present sample"

  # Pass 2: required new rows, notes, claims and the implemented owner-origin commit state.
  ma17_assert ifaceSendAsyncRow 1 "docs/interface.md is missing the exact PinnedConn.sendAsync machine-op row"
  ma17_assert ifaceSendAllAsyncRow 1 "docs/interface.md is missing the exact PinnedConn.sendAllAsync machine-op row"
  ma17_assert ifaceSendNoteHeading 1 "docs/interface.md is missing the machine-awaitable pinned sends note heading"
  ma17_assert ifaceSendAsyncSig 1 "docs/interface.md note does not record the sendAsync signature"
  ma17_assert ifaceSendAllAsyncSig 1 "docs/interface.md note does not record the sendAllAsync signature"
  ma17_assert ifaceNoClock 1 "docs/interface.md note does not record the absence of Clock, deadline, timer, controls and stop handle"
  ma17_assert ifaceFullWrite 1 "docs/interface.md note does not record full-write semantics without a short-write count"
  ma17_assert ifaceEmptyNoop 1 "docs/interface.md note does not record the empty payload explicit no-op after the owner check"
  ma17_assert ifaceTypedIo 1 "docs/interface.md note does not record the typed .io outcomes and pre-submission lane refusal"
  ma17_assert ifaceTypedClosedOwnerStop 1 "docs/interface.md note does not record the owner-stop .closed settlement"
  ma17_assert ifaceExplicitCloseIo 1 "docs/interface.md note does not distinguish explicit PinnedConn.close on a live owner as .io detail"
  ma17_assert ifaceTypedCancelled 1 "docs/interface.md note does not record the typed .cancelled cancellation outcome"
  ma17_assert ifaceNoDeadlineBusy 1 "docs/interface.md note does not record that .deadline and .busy are not produced"
  ma17_assert ifaceOwnerLane 1 "docs/interface.md note does not record owner-lane settlement delivery"
  ma17_assert ifaceRouteLoweringAbort 1 "docs/interface.md note does not record route.awaitOp lowering and preserved closed abort"
  ma17_assert ifaceOrderNoCoalesce 1 "docs/interface.md note does not record program order and no hidden coalescing or retry"
  ma17_assert ifaceExistingUnchanged 1 "docs/interface.md note does not record unchanged existing send/sendAll"
  ma17_assert ifaceWithdrawalLimit 1 "docs/interface.md note does not record the withdrawal and native-write limit"
  ma17_assert ifaceOwnerCommit 1 "docs/interface.md note does not record the implemented owner-origin commit state"
  ma17_assert ifacePerAwaitRetained 1 "docs/interface.md note does not record the retained per-await stop registration for awaited/parked/fallback operations and the implemented no-controls eager receive fast path"
  ma17_assert ifaceRecvWithEager 1 "docs/interface.md controlled receive note does not record the implemented no-controls eager buffered receive"
  ma17_assert ifaceRecvWithHelper 1 "docs/interface.md controlled receive note does not record the internal compiler-lowering helper and preserved public/classifier surface"
  ma17_assert ifaceRecvAsyncEager 1 "docs/interface.md plain receive note does not record the implemented no-controls eager buffered receive"
  ma17_assert ifaceRecvAsyncHelper 1 "docs/interface.md plain receive note does not record the internal compiler-lowering helper and preserved public/classifier surface"
  ma17_assert ifaceRecvOldLoweringAbsent 1 "docs/interface.md receive notes still claim route.awaitOp lowering with no compiler or classifier change"
  ma17_assert ifacePostR228 1 "docs/interface.md note does not record the preserved post-R228 conditions"
  ma17_assert ifaceScope 1 "docs/interface.md note does not record the D39 socket-refinement limit and #185/#188 scope"
  ma17_assert ifaceMeasurement 1 "docs/interface.md note does not record the bounded measurement record, its limits and downstream ownership"
  ma17_assert ifaceContractCitation 1 "docs/interface.md note does not cite MA14–MA17"
  ma17_assert asyncSendHeading 1 "docs/async-guide.md is missing the Pinned send through the op route. note"
  ma17_assert asyncSendAsyncSig 1 "docs/async-guide.md note does not record the sendAsync signature"
  ma17_assert asyncSendAllAsyncSig 1 "docs/async-guide.md note does not record the sendAllAsync signature"
  ma17_assert asyncRouteLowering 1 "docs/async-guide.md note does not record the route.awaitOp lowering with no compiler or classifier change"
  ma17_assert asyncNoClock 1 "docs/async-guide.md note does not record the absence of Clock, deadline, timer, controls and stop handle"
  ma17_assert asyncFullWriteEmpty 1 "docs/async-guide.md note does not record full-write, empty no-op and order semantics"
  ma17_assert asyncTypedIo 1 "docs/async-guide.md note does not record the typed .io outcomes"
  ma17_assert asyncTypedClosedOwnerStop 1 "docs/async-guide.md note does not record the owner-stop .closed outcome"
  ma17_assert asyncExplicitCloseIo 1 "docs/async-guide.md note does not distinguish explicit PinnedConn.close on a live owner as .io"
  ma17_assert asyncTypedCancelled 1 "docs/async-guide.md note does not record the typed .cancelled outcome"
  ma17_assert asyncNoDeadlineBusy 1 "docs/async-guide.md note does not record that .deadline and .busy are not produced"
  ma17_assert asyncOwnerLane 1 "docs/async-guide.md note does not record owner-lane settlement delivery"
  ma17_assert asyncRouteAbort 1 "docs/async-guide.md note does not record the preserved compiled route closed abort"
  ma17_assert asyncOrderNoCoalesce 1 "docs/async-guide.md note does not record order and no hidden coalescing or retry"
  ma17_assert asyncExistingUnchanged 1 "docs/async-guide.md note does not record unchanged existing send/sendAll"
  ma17_assert asyncWithdrawalLimit 1 "docs/async-guide.md note does not record the withdrawal and native-write limit"
  ma17_assert asyncOwnerCommit 1 "docs/async-guide.md note does not record the implemented owner-origin commit state"
  ma17_assert asyncPerAwaitRetained 1 "docs/async-guide.md note does not record the retained per-await stop registration for awaited/parked/fallback operations and the implemented no-controls eager receive fast path"
  ma17_assert asyncPostR228 1 "docs/async-guide.md note does not record the preserved post-R228 conditions"
  ma17_assert asyncScope 1 "docs/async-guide.md note does not record the D39 socket-refinement limit and #185/#188 scope"
  ma17_assert asyncMeasurement 1 "docs/async-guide.md note does not record the bounded measurement record, its limits and downstream ownership"
  ma17_assert asyncRecvControlledInternal 1 "docs/async-guide.md controlled receive note does not record the internal compiler-lowering helper and route.awaitOp fallback"
  ma17_assert asyncRecvPlainInternal 1 "docs/async-guide.md plain receive note does not record the internal compiler-lowering helper and route.awaitOp fallback"
  ma17_assert asyncRecvClassifierUnchanged 1 "docs/async-guide.md receive note does not record the unchanged classifier/awaitability/public surface exception"
  ma17_assert asyncRecvOldLoweringAbsent 1 "docs/async-guide.md receive notes still claim route.awaitOp lowering with no compiler or classifier change"
  ma17_assert connSendSectionHeading 1 "docs/pinned-conn.md is missing the machine-awaitable pinned sends section"
  ma17_assert connSendAsyncSig 1 "docs/pinned-conn.md section does not record the sendAsync signature"
  ma17_assert connSendAllAsyncSig 1 "docs/pinned-conn.md section does not record the sendAllAsync signature"
  ma17_assert connNoClock 1 "docs/pinned-conn.md section does not record the absence of Clock, deadline, timer, controls and stop handle"
  ma17_assert connFullWrite 1 "docs/pinned-conn.md section does not record full-write semantics"
  ma17_assert connEmptyNoop 1 "docs/pinned-conn.md section does not record the empty payload explicit no-op"
  ma17_assert connTypedClosedOwnerStop 1 "docs/pinned-conn.md section does not record the owner-stop .closed settlement"
  ma17_assert connExplicitCloseIo 1 "docs/pinned-conn.md section does not distinguish explicit PinnedConn.close as .io detail"
  ma17_assert connNoDeadlineBusy 1 "docs/pinned-conn.md section does not record that .deadline and .busy are not produced"
  ma17_assert connOwnerLane 1 "docs/pinned-conn.md section does not record owner-lane settlement delivery"
  ma17_assert connWithdrawalLimit 1 "docs/pinned-conn.md section does not record the withdrawal and native-write limit"
  ma17_assert connOrderNoCoalesce 1 "docs/pinned-conn.md section does not record order and no hidden coalescing or retry"
  ma17_assert connExistingUnchanged 1 "docs/pinned-conn.md section does not record unchanged existing send/sendAll"
  ma17_assert connOwnerCommitHeading 1 "docs/pinned-conn.md is missing the owner-origin commit fast-path note"
  ma17_assert connOwnerCommit 1 "docs/pinned-conn.md note does not record the implemented owner-origin commit state"
  ma17_assert connPerAwaitRetained 1 "docs/pinned-conn.md note does not record the retained per-await stop registration for awaited/parked/fallback operations and the implemented no-controls eager receive fast path"
  ma17_assert connPostR228 1 "docs/pinned-conn.md note does not record the preserved post-R228 conditions"
  ma17_assert connScope 1 "docs/pinned-conn.md note does not record the D39 socket-refinement limit and #185/#188 scope"
  ma17_assert connMeasurement 1 "docs/pinned-conn.md note does not record the bounded measurement record, its limits and downstream ownership"
  ma17_assert connLimitsBullet 1 "docs/pinned-conn.md limits does not record the pinned send no-coalescing/order contract"
  ma17_assert connLimitsOwnerStopClosed 1 "docs/pinned-conn.md limits does not record owner-stop .closed versus explicit close .io"
  ma17_assert connLimitsOwnerCommit 1 "docs/pinned-conn.md limits bullet does not record the implemented owner-origin commit state"
  ma17_assert connIntroSend 1 "docs/pinned-conn.md intro does not record the machine-awaitable pinned send contract"
  ma17_assert connRecvWithInternal 1 "docs/pinned-conn.md controlled receive note does not record the internal compiler-lowering helper and route.awaitOp fallback"
  ma17_assert connRecvAsyncInternal 1 "docs/pinned-conn.md plain receive note does not record the internal compiler-lowering helper and route.awaitOp fallback"
  ma17_assert connRecvEagerPath 1 "docs/pinned-conn.md receive fast path does not record the eager buffered inline settlement"
  ma17_assert connRecvEagerLimit 1 "docs/pinned-conn.md receive limits do not record first-EOF fallback and repeated-EOF eager behavior"
  ma17_assert connRecvOldLoweringAbsent 1 "docs/pinned-conn.md receive notes still claim route.awaitOp lowering with no compiler or classifier change"
  ma17_assert pinningSendHeading 1 "docs/design/04-pinning.md is missing the machine-awaitable pinned sends note"
  ma17_assert pinningRouteLowering 1 "docs/design/04-pinning.md note does not record route.awaitOp lowering"
  ma17_assert pinningOwnerStopClosed 1 "docs/design/04-pinning.md note does not record owner-stop .closed"
  ma17_assert pinningExplicitCloseIo 1 "docs/design/04-pinning.md note does not record explicit close .io detail"
  ma17_assert pinningOwnerLane 1 "docs/design/04-pinning.md note does not record owner-lane settlement"
  ma17_assert pinningOrderNoCoalesce 1 "docs/design/04-pinning.md note does not record order and no coalescing or retry"
  ma17_assert pinningWithdrawal 1 "docs/design/04-pinning.md note does not record the native-write withdrawal limit"
  ma17_assert pinningOwnerCommit 1 "docs/design/04-pinning.md note does not record the implemented owner-origin commit state"
  ma17_assert pinningPerAwaitRetained 1 "docs/design/04-pinning.md note does not record the retained per-await stop registration for awaited/parked/fallback operations and the implemented no-controls eager receive fast path"
  ma17_assert pinningPostR228 1 "docs/design/04-pinning.md note does not record the preserved post-R228 conditions"
  ma17_assert pinningScope 1 "docs/design/04-pinning.md note does not record the D39 socket-refinement limit and #185/#188 scope"
  ma17_assert pinningMeasurement 1 "docs/design/04-pinning.md note does not record the bounded measurement record, its limits and downstream ownership"
  ma17_assert pinningRecvEager 1 "docs/design/04-pinning.md stream note does not record the eager buffered receive path and typed fallback"
  ma17_assert pinningRecvOldLoweringAbsent 1 "docs/design/04-pinning.md receive note still claims route.awaitOp lowering with no compiler or classifier change"
  ma17_assert ioTimersSendHeading 1 "docs/design/06-io-and-timers.md is missing the machine-awaitable pinned sends note"
  ma17_assert ioTimersRouteLowering 1 "docs/design/06-io-and-timers.md note does not record route.awaitOp lowering"
  ma17_assert ioTimersEmptyNoop 1 "docs/design/06-io-and-timers.md note does not record the empty payload explicit no-op"
  ma17_assert ioTimersOwnerLane 1 "docs/design/06-io-and-timers.md note does not record owner-lane settlement"
  ma17_assert ioTimersWithdrawal 1 "docs/design/06-io-and-timers.md note does not record the withdrawal and native-write limit"
  ma17_assert ioTimersOwnerCommit 1 "docs/design/06-io-and-timers.md note does not record the implemented owner-origin commit state"
  ma17_assert ioTimersPerAwaitRetained 1 "docs/design/06-io-and-timers.md note does not record the retained per-await stop registration for awaited/parked/fallback operations and the implemented no-controls eager receive fast path"
  ma17_assert ioTimersPostR228 1 "docs/design/06-io-and-timers.md note does not record the preserved post-R228 conditions"
  ma17_assert ioTimersScope 1 "docs/design/06-io-and-timers.md note does not record the D39 socket-refinement limit and #185/#188 scope"
  ma17_assert ioTimersMeasurement 1 "docs/design/06-io-and-timers.md note does not record the bounded measurement record, its limits and downstream ownership"
  ma17_assert ioTimersRecvEager 1 "docs/design/06-io-and-timers.md controlled receive note does not record the eager buffered receive path"
  ma17_assert ioTimersRecvOldLoweringAbsent 1 "docs/design/06-io-and-timers.md controlled receive note still claims route.awaitOp lowering with no compiler or classifier change"
  ma17_assert specSendAsyncRow 1 "docs/design/12-machine-spec.md is missing the Plain pinned send (PinnedConn.sendAsync) row"
  ma17_assert specSendAsyncRowStructure 1 "docs/design/12-machine-spec.md sendAsync row is not a structured six-column table row"
  ma17_assert specSendAllAsyncRow 1 "docs/design/12-machine-spec.md is missing the Vectored pinned send (PinnedConn.sendAllAsync) row"
  ma17_assert specSendAllAsyncRowStructure 1 "docs/design/12-machine-spec.md sendAllAsync row is not a structured six-column table row"
  ma17_assert specSendAsyncRowRoute 1 "docs/design/12-machine-spec.md sendAsync row does not record route.awaitOp lowering"
  ma17_assert specSendAsyncRowOwnerLane 1 "docs/design/12-machine-spec.md sendAsync row does not record owner-lane delivery"
  ma17_assert specSendAsyncRowExplicitCloseIo 1 "docs/design/12-machine-spec.md sendAsync row does not record explicit close .io detail"
  ma17_assert specSendAsyncRowLimit 1 "docs/design/12-machine-spec.md sendAsync row does not record the withdrawal limit"
  ma17_assert specSendAllAsyncRowOrder 1 "docs/design/12-machine-spec.md sendAllAsync row does not record array-order full write"
  ma17_assert specSendAllAsyncRowLimit 1 "docs/design/12-machine-spec.md sendAllAsync row does not record the chunk-copy native-write limit"
  ma17_assert specSendStatusHeading 1 "docs/design/12-machine-spec.md is missing the Machine-awaitable pinned send status note"
  ma17_assert specStatusNoNewForm 1 "docs/design/12-machine-spec.md status does not record that no channel or compiler form is added"
  ma17_assert specStatusLoweringUnchanged 1 "docs/design/12-machine-spec.md status does not record the pinned-body route.awaitOp lowering unchanged"
  ma17_assert specStatusNoClock 1 "docs/design/12-machine-spec.md status does not record the absence of Clock, deadline, timer, controls and stop handle"
  ma17_assert specStatusFullEmpty 1 "docs/design/12-machine-spec.md status does not record full-write, empty no-op and order semantics"
  ma17_assert specStatusExplicitCloseIo 1 "docs/design/12-machine-spec.md status does not record explicit close .io detail"
  ma17_assert specStatusOwnerStop 1 "docs/design/12-machine-spec.md status does not record the owner-stop .closed settlement"
  ma17_assert specStatusCancelled 1 "docs/design/12-machine-spec.md status does not record the typed .cancelled outcome"
  ma17_assert specStatusOrderNoCoalesce 1 "docs/design/12-machine-spec.md status does not record order and no hidden coalescing or retry"
  ma17_assert specStatusOwnerLane 1 "docs/design/12-machine-spec.md status does not record owner-lane single settlement"
  ma17_assert specStatusWithdrawal 1 "docs/design/12-machine-spec.md status does not record the withdrawal and native-write limit"
  ma17_assert specStatusRouteAbort 1 "docs/design/12-machine-spec.md status does not record the preserved compiled route closed abort"
  ma17_assert specStatusExistingUnchanged 1 "docs/design/12-machine-spec.md status does not record unchanged existing send/sendAll"
  ma17_assert specOwnerCommitHeading 1 "docs/design/12-machine-spec.md is missing the owner-origin commit fast-path status note"
  ma17_assert specOwnerCommit 1 "docs/design/12-machine-spec.md status note does not record the implemented owner-origin commit state"
  ma17_assert specPerAwaitRetained 1 "docs/design/12-machine-spec.md status note does not record the retained per-await stop registration for awaited/parked/fallback operations and the implemented no-controls eager receive fast path"
  ma17_assert specPostR228 1 "docs/design/12-machine-spec.md status note does not record the preserved post-R228 conditions"
  ma17_assert specScope 1 "docs/design/12-machine-spec.md status note does not record the #185/#188 scope and D39 limit"
  ma17_assert specMeasurement 1 "docs/design/12-machine-spec.md status note does not record the bounded measurement record, its limits and downstream ownership"
  ma17_assert specRecvWithRowEager 1 "docs/design/12-machine-spec.md controlled receive row does not record the internal compiler-lowering helper and eager receive"
  ma17_assert specRecvAsyncRowEager 1 "docs/design/12-machine-spec.md plain receive row does not record the internal compiler-lowering helper and eager receive"
  ma17_assert specRecvWithStatusEager 1 "docs/design/12-machine-spec.md controlled receive status does not record the internal compiler-lowering helper and eager receive"
  ma17_assert specRecvAsyncStatusEager 1 "docs/design/12-machine-spec.md plain receive status does not record the internal compiler-lowering helper and eager receive"
  ma17_assert specRecvOldLoweringAbsent 1 "docs/design/12-machine-spec.md controlled receive row/status still claim route.awaitOp lowering with no compiler or classifier change"
  ma17_assert decisionsP300Note 1 "docs/decisions.md does not record the P300 pinned receive eager/fallback lowering exception while preserving D43 last"
  ma17_assert oldDeferralPresent 0 "an old owner-origin commit deferral statement remains in a reader page"
  ma17_assert oldNoFastPathPresent 0 "an old no-no-controls fast-path statement remains in a reader page"
  ma17_assert readmeContractRange 1 "README.md contract command does not name MA1–MA17"
  ma17_assert readmeContractSend 1 "README.md contract command does not name machine-awaitable pinned sends"
  ma17_assert readmeDocIndexSend 1 "README.md pinned-conn index row does not name machine-awaitable pinned sends"
  ma17_assert agentsRange 1 "AGENTS.md machine-await paragraph does not name MA2–MA17"
  ma17_assert agentsSend 1 "AGENTS.md machine-await paragraph does not name machine-awaitable pinned sends"
  ma17_assert agentsMa17 1 "AGENTS.md machine-await paragraph does not describe MA17"
  ma17_assert agentsDocsDetector 1 "AGENTS.md machine-await paragraph does not describe the documentation and awaitability detector"

  # Pass 3: retained anchors.
  ma17_assert retainedIfaceStreamNote 1 "docs/interface.md lost the retained PinnedConn stream note"
  ma17_assert retainedIfaceControlledNote 1 "docs/interface.md lost the retained controlled machine-awaitable receive note"
  ma17_assert retainedIfacePlainNote 1 "docs/interface.md lost the retained plain machine-awaitable receive note"
  ma17_assert retainedIfaceRecvWithRow 1 "docs/interface.md changed or lost the retained PinnedConn.recvWith? row"
  ma17_assert retainedIfaceRecvAsyncRow 1 "docs/interface.md changed or lost the retained PinnedConn.recvAsync row"
  ma17_assert retainedIfaceSendRow 1 "docs/interface.md changed or lost the retained PinnedConn.send pinned row"
  ma17_assert retainedIfaceSendAllRow 1 "docs/interface.md changed or lost the retained PinnedConn.sendAll pinned row"
  ma17_assert retainedIfaceRefusalTable 1 "docs/interface.md lost the retained 82-row refusal table statement"
  ma17_assert retainedAsyncControlledHeading 1 "docs/async-guide.md lost the retained controlled pinned receive note"
  ma17_assert retainedAsyncPlainHeading 1 "docs/async-guide.md lost the retained plain pinned receive note"
  ma17_assert retainedAsyncPinnedBody 1 "docs/async-guide.md lost the retained pinned-body machines note"
  ma17_assert retainedAsyncPinnedOnly 1 "docs/async-guide.md lost the retained pinned-only lowering text"
  ma17_assert retainedSpecOpRouteRow 1 "docs/design/12-machine-spec.md lost the retained | Op-route await | row"
  ma17_assert retainedSpecControlledRow 1 "docs/design/12-machine-spec.md lost the retained controlled pinned receive row"
  ma17_assert retainedSpecPlainRow 1 "docs/design/12-machine-spec.md lost the retained plain pinned receive row"
  ma17_assert retainedSpecControlledStatus 1 "docs/design/12-machine-spec.md lost the retained controlled pinned receive status note"
  ma17_assert retainedSpecPlainStatus 1 "docs/design/12-machine-spec.md lost the retained plain pinned receive status note"
  ma17_assert retainedSpecChannelMatrix 1 "docs/design/12-machine-spec.md lost the retained channel matrix heading"
  ma17_assert retainedSpecChannelMatrixExclusion 1 "docs/design/12-machine-spec.md lost the retained raw IO step exclusion row"
  ma17_assert retainedConnControlledSection 1 "docs/pinned-conn.md lost the retained controlled pinned receive section"
  ma17_assert retainedConnPlainSection 1 "docs/pinned-conn.md lost the retained plain pinned receive section"
  ma17_assert retainedDesign04StreamNote 1 "docs/design/04-pinning.md lost the retained pinned stream record note"
  ma17_assert retainedDesign06Controlled 1 "docs/design/06-io-and-timers.md lost the retained controlled pinned receive note"
  ma17_assert retainedDecisionsLastEntry 1 "docs/decisions.md lost the retained D43 last-entry sentence"
  ma17_assert done 1 "the MA17 detector record did not complete"
  printf 'machine-await-contract|MA17|ok=1\n'
}

if [ "$scenario" = "MA17" ]; then
  run_ma17
  exit 0
fi

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Net.lean ]] || setup_error "LeanIn/Runtime/Net.lean is absent"
if grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "a built checkout is required (no fetch, no lake update, no manifest mutation)"
else
  [[ -d .lake/packages ]] ||
    setup_error ".lake/packages is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
driver=""
helper_pid=""
client_pids=()

cleanup_helper() {
  if [ -n "$helper_pid" ] && kill -0 "$helper_pid" 2>/dev/null; then
    kill "$helper_pid" 2>/dev/null || true
    wait "$helper_pid" 2>/dev/null || true
  fi
  helper_pid=""
  local pid
  for pid in "${client_pids[@]:-}"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  client_pids=()
}
trap 'cleanup_helper; rm -rf "$tmp"' EXIT

write_client_script() {
  cat >"$tmp/client.py" <<'PY'
import socket
import sys

port = int(sys.argv[1])
mode = sys.argv[2]

if mode == "stall":
    drain_path = sys.argv[3]
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    sock.settimeout(60)
    sock.connect(("127.0.0.1", port))
    print("client|mode=stall|connected", flush=True)
    sock.settimeout(None)
    with open(drain_path, "r") as f:
        f.read(1)
    head = b""
    total = 0
    eof = 0
    while True:
        try:
            chunk = sock.recv(65536)
        except OSError:
            break
        if not chunk:
            eof = 1
            break
        if len(head) < 64:
            head += chunk[:64 - len(head)]
        total += len(chunk)
    print("client|mode=stall|sentHex=|sentLen=0|replyHex=%s|replyLen=%d|eof=%d|drained=yes"
          % (head.hex(), total, eof))
    sock.close()
    sys.exit(0)

sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    sock.settimeout(None)
    payload = b""
    if mode == "sent":
        payload = b"ma-probe\n"
        sock.sendall(payload)
    reply = b""
    eof = 0
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            eof = 1
            break
        reply += chunk
    print("client|mode=%s|sentHex=%s|sentLen=%d|replyHex=%s|replyLen=%d|eof=%d"
          % (mode, payload.hex(), len(payload), reply.hex(), len(reply), eof))
finally:
    sock.close()
PY
}

helper_source() {
  cat >"$tmp/MachineAwaitContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
LEAN
  case "$scenario" in
    MA1 | MA2) ;;
    MA3 | MA4 | MA5 | MA6 | MA7 | MA8 | MA9 | MA10 | MA11 | MA12 | MA13 | MA14 | MA15 | MA16)
      cat >>"$tmp/MachineAwaitContract.lean" <<'LEAN'
import LeanIn.Async
import LeanIn.Async.Op
LEAN
      ;;
  esac
  cat >>"$tmp/MachineAwaitContract.lean" <<'LEAN'
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

namespace MachineAwaitContract

/-- A one-shot event: a flag under a lock and a condition variable to park on. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

/-- A first-wins tagged event: the handler side and the route's completion both signal it, so a waiter wakes on
either signal instead of hanging when the handler step cannot run. -/
private structure Gate where
  state : Std.Mutex (Option String)
  cv    : Std.Condvar

private def Gate.new : IO Gate := do
  return { state := ← Std.Mutex.new (none : Option String), cv := ← Std.Condvar.new }

private def Gate.signal (g : Gate) (tag : String) : IO Unit := do
  g.state.atomically do
    if (← get).isNone then set (some tag)
    g.cv.notifyAll

private def Gate.wait (g : Gate) : IO String := do
  g.state.atomicallyOnce g.cv (pred := do return (← get).isSome) (k := pure ())
  g.state.atomically do return ((← get).getD "none")

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def actorTid (e : Sched.Executor LeanIn.Task.Item 256) (i : Nat) : IO String := do
  let tids ← metricTids e
  match listAt? tids i with
  | some t => pure (toString t)
  | none   => pure "none"

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit :=
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def rowLine (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def readNat (cell : Std.Mutex Nat) : IO Nat := do
  cell.atomically do pure (← get)

/-- The public owner escape: run one IO action on the connection's owner through `PinnedConn.awaitLeaf`. -/
private def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- Run one handler owner-only IO observation, catching a pinned refusal as `none`. -/
private def ownerTry {α : Type} (pc : Runtime.PinnedConn) (act : IO α) :
    Runtime.Pinned (Option α) :=
  Runtime.Pinned.handle
    (do
      let v ← ownerIO pc act
      pure (some v))
    (fun _ => pure none)

/-- Start the public group route on an ephemeral loopback port, publish `ma|ready<tag>=...`, and leave the
route running on its own task. The route prints `ma|group<tag>=...` when it returns and signals every done gate. -/
private def startRoute (e : Sched.Executor LeanIn.Task.Item 256) (carriers : Nat) (tag : String)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) (doneGates : List Gate) :
    IO (Task (Except IO.Error Unit)) := do
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) carriers
        (Runtime.loopback 0) (some 1) true announce body
      for g in doneGates do Gate.signal g "done"
      match outcome with
      | .ok () => say s!"ma|group{tag}=ok"
      | .error err =>
          say s!"ma|group{tag}=error|errorKind={errorKind err}|errorText={errorText err}") _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError "machine-await-contract: the route published no address")
  say s!"ma|ready{tag}={addr}"
  pure server

/-- Call the route and keep the outer throw structurally apart from the returned body outcome. -/
private def attemptRun {α : Type}
    (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

private def printActorsMA1 (e : Sched.Executor LeanIn.Task.Item 256) : IO Unit := do
  let w0 ← actorTid e 0
  let w1 ← actorTid e 1
  let caller ← tidNow
  say s!"ma|actors|worker0Tid={w0}|worker1Tid={w1}|callerTid={caller}"

private def printActorsMA2 (e0 e1 : Sched.Executor LeanIn.Task.Item 256) : IO Unit := do
  let t0 ← actorTid e0 0
  let t1 ← actorTid e1 0
  let caller ← tidNow
  say s!"ma|actors|e0Worker0Tid={t0}|e1Worker0Tid={t1}|callerTid={caller}"

private def slotStore (m : Std.Mutex (Option Runtime.PinnedConn)) (pc : Runtime.PinnedConn) : IO Unit :=
  m.atomically do set (some pc : Option Runtime.PinnedConn)

private def slotTake (m : Std.Mutex (Option Runtime.PinnedConn)) : IO (Option Runtime.PinnedConn) :=
  m.atomically do pure (← get)
LEAN
  case "$scenario" in
    MA1 | MA2)
      cat >>"$tmp/MachineAwaitContract.lean" <<'LEAN'
private def runMA1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let bodyRuns ← Std.Mutex.new 0
  let rec ← Rec.new [
    ("bodyRuns", "0"), ("bodyTid", "none"), ("bodyValue", "none"),
    ("firingLane", "none"), ("firingWorker", "none"), ("firingTokenPresent", "no"),
    ("boundLane", "none"), ("boundLaneWorker", "none"), ("boundLaneTokenSame", "no"),
    ("boundWorker", "none"), ("boundWorkerKnown", "false"), ("boundTokenMatches", "no"),
    ("boundWake", "no"), ("boundStop", "no"), ("boundMatch", "none"),
    ("unboundLane", "none"), ("unboundStop", "none"),
    ("stopRegister", "none"), ("stopCancel", "none"), ("closedErrorKind", "none"),
    ("resultChannel", "none"), ("resultValue", "none"), ("error", "none"),
    ("errorMessage", ""), ("closed", "none"), ("resumeTid", "none")]
  let body : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String := fun pc' =>
    ⟨fun k ctx => do
      let tid ← tidNow
      let n ← bodyRuns.atomically do
        let n ← get
        set (n + 1)
        pure (n + 1)
      let route := Runtime.PinnedConn.route pc'
      let opc ← route.newOpCtx (Runtime.sharedPush e)
      let lane? := LeanIn.Task.Ctx.currentOwnerLane? ctx
      let tok? := ctx.executorToken
      let firingLane := match lane? with
        | some _ => "some"
        | none   => "none"
      let firingWorker := match lane? with
        | some (_, w) => toString w
        | none        => "none"
      let firingTokenPresent := match tok? with
        | some _ => "yes"
        | none   => "no"
      let bLane? := LeanIn.Task.Ctx.currentOwnerLane? opc
      let boundLane := match bLane? with
        | some _ => "some"
        | none   => "none"
      let boundLaneWorker := match bLane? with
        | some (_, w) => toString w
        | none        => "none"
      let boundLaneTokenSame :=
        match bLane?, tok? with
        | some (lt, _), some ft =>
            if Sched.Executor.OwnerToken.same lt ft then "yes" else "no"
        | _, _ => "no"
      let boundTokenMatches :=
        match opc.executorToken, tok? with
        | some a, some b =>
            if Sched.Executor.OwnerToken.same a b then "yes" else "no"
        | _, _ => "no"
      let boundWake := match LeanIn.Task.Ctx.ownerWake? opc with
        | some _ => "yes"
        | none   => "no"
      let boundStop := match opc.ownerStop with
        | some _ => "yes"
        | none   => "no"
      let boundMatch ←
        match opc.ownerStop with
        | some cap =>
            match ← LeanIn.Task.Ctx.matchesCurrentOwnerStop opc cap with
            | some true  => pure "some-true"
            | some false => pure "some-false"
            | none       => pure "none"
        | none => pure "no-cap"
      let closedItem : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (pure ())
      let reg ← route.onStopItem closedItem
      let stopRegister := match reg with
        | some _ => "some"
        | none   => "none"
      let stopCancel ←
        match reg with
        | some id =>
            try
              route.cancelStop id
              pure "ok"
            catch _ => pure "error"
        | none => pure "none"
      let v := "ma1-body-value"
      rec.put "bodyRuns" (toString n)
      rec.put "bodyTid" (toString tid)
      rec.put "bodyValue" v
      rec.put "firingLane" firingLane
      rec.put "firingWorker" firingWorker
      rec.put "firingTokenPresent" firingTokenPresent
      rec.put "boundLane" boundLane
      rec.put "boundLaneWorker" boundLaneWorker
      rec.put "boundLaneTokenSame" boundLaneTokenSame
      rec.put "boundWorker" (toString opc.worker)
      rec.put "boundWorkerKnown" (if opc.workerKnown then "true" else "false")
      rec.put "boundTokenMatches" boundTokenMatches
      rec.put "boundWake" boundWake
      rec.put "boundStop" boundStop
      rec.put "boundMatch" boundMatch
      rec.put "stopRegister" stopRegister
      rec.put "stopCancel" stopCancel
      rec.put "closedErrorKind" (errorKind route.closedError)
      k (.ok v) ctx⟩
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do
      let r0 := Runtime.PinnedConn.route pc
      let opc0 ← r0.newOpCtx (Runtime.sharedPush e)
      rec.put "unboundLane"
        (match LeanIn.Task.Ctx.currentOwnerLane? opc0 with
          | some _ => "some"
          | none   => "none")
      rec.put "unboundStop"
        (match opc0.ownerStop with
          | some _ => "some"
          | none   => "none"))
    let res ← attemptRun ((Runtime.PinnedConn.route pc).run body)
    let _ ← ownerTry pc (do
      let tid ← tidNow
      rec.put "resumeTid" (toString tid)
      match res with
      | .error err =>
          rec.put "error" (errorKind err)
          rec.put "resultChannel" "thrown"
          rec.put "errorMessage" (errorText err)
      | .ok (.ok v) =>
          rec.put "error" "none"
          rec.put "resultChannel" "ok"
          rec.put "resultValue" v
      | .ok (.error err) =>
          rec.put "error" "none"
          rec.put "resultChannel" "exceptValue"
          rec.put "closed" "yes"
          rec.put "errorMessage" (errorText err))
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← IO.wait server
  printActorsMA1 e
  let line ← rowLine rec "ma1" [
    "bodyRuns", "bodyTid", "bodyValue", "firingLane", "firingWorker",
    "firingTokenPresent", "boundLane", "boundLaneWorker", "boundLaneTokenSame",
    "boundWorker", "boundWorkerKnown", "boundTokenMatches", "boundWake",
    "boundStop", "boundMatch", "unboundLane", "unboundStop", "stopRegister",
    "stopCancel", "closedErrorKind", "resultChannel", "resultValue", "error",
    "errorMessage", "closed", "resumeTid"]
  say line
  return 0

private def runMA2 : IO UInt32 := do
  let e0 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let slot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let gateStored ← Gate.new
  let releaseGate ← Gate.new
  let foreignBodyRuns ← Std.Mutex.new 0
  let controlBodyRuns ← Std.Mutex.new 0
  let aControlRuns ← Std.Mutex.new 0
  let rec ← Rec.new [
    ("foreignChannel", "none"), ("foreignKind", "none"), ("foreignMessage", ""),
    ("foreignValue", "none"), ("foreignBodyRuns", "0"), ("foreignBodyTid", "none"),
    ("controlChannel", "none"), ("controlError", "none"), ("controlErrorMessage", ""),
    ("controlValue", "none"), ("controlBodyValue", "none"), ("controlBodyTid", "none"),
    ("controlBodyRuns", "0"), ("controlResumeTid", "none"),
    ("aControlChannel", "none"), ("aControlError", "none"), ("aControlValue", "none"),
    ("aControlBodyValue", "none"), ("aControlBodyTid", "none"), ("aControlRuns", "0"),
    ("aControlResumeTid", "none")]
  let foreignBody : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String := fun _ =>
    ⟨fun k ctx => do
      let tid ← tidNow
      foreignBodyRuns.atomically do modify (fun n => n + 1)
      rec.put "foreignBodyTid" (toString tid)
      k (.ok "ma2-foreign-value") ctx⟩
  let controlBody : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String := fun _ =>
    ⟨fun k ctx => do
      let tid ← tidNow
      controlBodyRuns.atomically do modify (fun n => n + 1)
      let v := "ma2-control-value"
      rec.put "controlBodyTid" (toString tid)
      rec.put "controlBodyValue" v
      k (.ok v) ctx⟩
  let aControlBody : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String := fun _ =>
    ⟨fun k ctx => do
      let tid ← tidNow
      aControlRuns.atomically do modify (fun n => n + 1)
      let v := "ma2-a-control-value"
      rec.put "aControlBodyTid" (toString tid)
      rec.put "aControlBodyValue" v
      k (.ok v) ctx⟩
  let handlerA : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do
      slotStore slot pc
      Gate.signal gateStored "stored")
    let resA ← attemptRun ((Runtime.PinnedConn.route pc).run aControlBody)
    let _ ← ownerTry pc (do
      let tid ← tidNow
      rec.put "aControlResumeTid" (toString tid)
      match resA with
      | .error err =>
          rec.put "aControlChannel" "thrown"
          rec.put "aControlError" (errorKind err)
      | .ok (.ok v) =>
          rec.put "aControlChannel" "ok"
          rec.put "aControlError" "none"
          rec.put "aControlValue" v
      | .ok (.error err) =>
          rec.put "aControlChannel" "exceptValue"
          rec.put "aControlError" (errorKind err)
      let ar ← readNat aControlRuns
      rec.put "aControlRuns" (toString ar))
    let _ ← ownerTry pc (Gate.wait releaseGate)
    pure ()
  let handlerB : Runtime.PinnedConn → Runtime.Pinned Unit := fun pcB => do
    let _ ← ownerTry pcB (Gate.wait gateStored)
    let pcA_opt ← ownerTry pcB (slotTake slot)
    match pcA_opt with
    | some (some pcA) =>
        let fres ← attemptRun ((Runtime.PinnedConn.route pcA).run foreignBody)
        let _ ← ownerTry pcB (do
          match fres with
          | .error err =>
              rec.put "foreignChannel" "thrown"
              rec.put "foreignKind" (errorKind err)
              rec.put "foreignMessage" (errorText err)
          | .ok (.ok v) =>
              rec.put "foreignChannel" "ok"
              rec.put "foreignValue" v
          | .ok (.error err) =>
              rec.put "foreignChannel" "exceptValue"
              rec.put "foreignKind" (errorKind err)
              rec.put "foreignMessage" (errorText err)
          let fr ← readNat foreignBodyRuns
          rec.put "foreignBodyRuns" (toString fr))
        pure ()
    | _ => pure ()
    let cres ← attemptRun ((Runtime.PinnedConn.route pcB).run controlBody)
    let _ ← ownerTry pcB (do
      let tid ← tidNow
      rec.put "controlResumeTid" (toString tid)
      match cres with
      | .error err =>
          rec.put "controlChannel" "thrown"
          rec.put "controlError" (errorKind err)
          rec.put "controlErrorMessage" (errorText err)
      | .ok (.ok v) =>
          rec.put "controlChannel" "ok"
          rec.put "controlError" "none"
          rec.put "controlValue" v
      | .ok (.error err) =>
          rec.put "controlChannel" "exceptValue"
          rec.put "controlError" (errorKind err)
          rec.put "controlErrorMessage" (errorText err)
      let cr ← readNat controlBodyRuns
      rec.put "controlBodyRuns" (toString cr))
    let _ ← ownerTry pcB (Gate.signal releaseGate "released")
    pure ()
  let server0 ← startRoute e0 1 "0" handlerA [gateStored]
  let server1 ← startRoute e1 1 "1" handlerB [releaseGate]
  let _ ← IO.wait server0
  let _ ← IO.wait server1
  printActorsMA2 e0 e1
  let line ← rowLine rec "ma2" [
    "foreignChannel", "foreignKind", "foreignMessage", "foreignValue",
    "foreignBodyRuns", "foreignBodyTid", "controlChannel", "controlError",
    "controlErrorMessage", "controlValue", "controlBodyValue", "controlBodyTid",
    "controlBodyRuns", "controlResumeTid", "aControlChannel", "aControlError",
    "aControlValue", "aControlBodyValue", "aControlBodyTid", "aControlRuns",
    "aControlResumeTid"]
  say line
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MA1" :: _ => runMA1
  | "MA2" :: _ => runMA2
  | _ =>
      say "ma|usage=MA1|MA2"
      return 2

end MachineAwaitContract

public def main (args : List String) : IO UInt32 :=
  try
    MachineAwaitContract.main args
  catch err =>
    IO.eprintln s!"machine-await-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
      ;;
    MA3 | MA4 | MA5 | MA6 | MA7)
      cat >>"$tmp/MachineAwaitContract.lean" <<'LEAN'
private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256

/-- Increment a numeric observation stored in the record. -/
private def bump (r : Rec) (k : String) (delta : Nat := 1) : IO Nat :=
  r.m.atomically do
    let lst ← get
    let cur := match lst.find? (fun kv => kv.1 == k) with
      | some (_, v) => (v.toNat?).getD 0
      | none        => 0
    let n := cur + delta
    set ((k, toString n) :: lst.filter (fun kv => kv.1 != k))
    return n

/-- Count one caller-visible action on the owner lane, or on another carrier. The owner identity is the metered
executor's recorded worker-0 thread, stored in `ownerTid` before the machine runs. -/
private def bumpAction (r : Rec) (ownerKey : String) : IO Unit := do
  let tid := toString (← tidNow)
  let owner ← r.finding "ownerTid"
  if tid == owner then
    let _ ← bump r ownerKey 1
    pure ()
  else
    let _ ← bump r "nonOwnerActionCount" 1
    pure ()

/-- Record the public fields of the context an awaited operation's step received. -/
private def recordOpCtx (r : Rec) (ctx : LeanIn.Task.Ctx) : IO Unit := do
  let lane? := LeanIn.Task.Ctx.currentOwnerLane? ctx
  r.put "opLane" (match lane? with | some _ => "some" | none => "none")
  r.put "opWorker" (match lane? with | some (_, w) => toString w | none => "none")
  r.put "opWake" (match LeanIn.Task.Ctx.ownerWake? ctx with | some _ => "yes" | none => "no")
  r.put "opStop" (match ctx.ownerStop with | some _ => "yes" | none => "no")

private abbrev OpSlot :=
  Std.Mutex (Option ((Except IO.Error Unit → LeanIn.Task.Ctx → IO Unit) × LeanIn.Task.Ctx))

/-- A scripted public `Task.Async` operation: its step stores the resume continuation and its context, records
the operation context's public fields, and signals the coordinator through a one-shot gate. -/
private def scriptedOp (slot : OpSlot)
    (rec : Rec) (armed : Gate) : LeanIn.Task.Async (Except IO.Error Unit) :=
  ⟨fun resume ctx => do
    recordOpCtx rec ctx
    slot.atomically do set (some (resume, ctx))
    Gate.signal armed "armed"⟩

/-- Place one `Pinned.placeOn` result into its two-channel record shape. -/
private def attemptPlace {α : Type} (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

/-- Record a `Pinned.placeOn` outcome, keeping the outer pinned error apart from the body's own `Except`. -/
private def recordPlaceResult {α : Type} [ToString α] (rec : Rec)
    (res : Except IO.Error (Except IO.Error α)) : IO Unit := do
  match res with
  | .error err =>
      rec.put "error" (errorKind err)
      rec.put "resultChannel" "thrown"
      rec.put "errorMessage" (errorText err)
  | .ok (.ok v) =>
      rec.put "error" "none"
      rec.put "resultChannel" "ok"
      rec.put "resultValue" (toString v)
  | .ok (.error err) =>
      rec.put "error" "none"
      rec.put "resultChannel" "exceptValue"
      rec.put "closed" "yes"
      rec.put "errorMessage" (errorText err)

/-- The off-carrier coordinator for MA3/MA4: waits for the operation to be armed, then invokes its stored
continuation from a worker-1 pinned item with the scripted result. -/
private def startOpCoordinator (e : Ex)
    (slot : OpSlot)
    (rec : Rec) (armed : Gate) (result : Except IO.Error Unit) :
    IO (Task (Except IO.Error Unit)) :=
  IO.asTask (do
      let _ ← Gate.wait armed
      let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (do
        let tid ← tidNow
        rec.put "opCallbackTid" (toString tid)
        let _ ← bump rec "opCallbackCount" 1
        let stored? ← slot.atomically do pure (← get)
        match stored? with
        | some (resume, ctx) => resume result ctx
        | none => pure ())
      let _ ← e.tryPushPinnedRaw 1 (LeanIn.Task.Item.sendable item).val
      pure ()) _root_.Task.Priority.dedicated

async def ma3Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (op : LeanIn.Task.Async (Except IO.Error Unit)) : String := do
  let r : Except IO.Error Unit := await (LeanIn.Async.awaitOp push op)
  let out : String := "ma3-body-value"
  (do
    let tid ← tidNow
    rec.put "resumeTid" (toString tid)
    rec.put "logTid" (toString tid)
    let _ ← bump rec "resumeCount" 1
    let _ ← bump rec "logCount" 1
    bumpAction rec "ownerActionCount"
    rec.put "bodyValue" out
    match r with
    | .ok () => pure ()
    | .error _ => pure ())
  return out

private def runMA3 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("opCallbackTid", "none"), ("opCallbackCount", "0"),
    ("opLane", "none"), ("opWorker", "none"), ("opWake", "no"), ("opStop", "no"),
    ("resumeTid", "none"), ("logTid", "none"), ("resumeCount", "0"), ("logCount", "0"),
    ("ownerActionCount", "0"), ("nonOwnerActionCount", "0"),
    ("resultChannel", "none"), ("resultValue", "none"), ("bodyValue", "none"),
    ("error", "none"), ("errorMessage", ""), ("closed", "none"), ("ownerTid", "none")]
  let slot ← Std.Mutex.new (none : Option ((Except IO.Error Unit → LeanIn.Task.Ctx → IO Unit) × LeanIn.Task.Ctx))
  let armed ← Gate.new
  let op := scriptedOp slot rec armed
  let coord ← startOpCoordinator e slot rec armed (.ok ())
  let push := Runtime.sharedPush e
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let res ← attemptPlace (Runtime.Pinned.placeOn 0 .strict (ma3Parent pc push rec op))
    let _ ← ownerTry pc (recordPlaceResult rec res)
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← IO.wait server
  let _ ← IO.wait coord
  printActorsMA1 e
  let line ← rowLine rec "ma3" [
    "opCallbackTid", "opCallbackCount", "opLane", "opWorker", "opWake", "opStop",
    "resumeTid", "logTid", "resumeCount", "logCount", "ownerActionCount",
    "nonOwnerActionCount", "resultChannel", "resultValue", "bodyValue", "error",
    "errorMessage"]
  say line
  return 0

async def ma4Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (op : LeanIn.Task.Async (Except IO.Error Unit))
    (scope : LeanIn.Runtime.Scope) : String := do
  try
    let r : Except IO.Error Unit := await (LeanIn.Async.awaitOp push op)
    match r with
    | .ok () => return "ma4-ok"
    | .error err => throw err
  catch e =>
    let handled : String := "ma4-handled"
    (do
      let tid ← tidNow
      rec.put "handlerTid" (toString tid)
      rec.put "caughtKind" (errorKind e)
      let _ ← bump rec "handlerCount" 1
      bumpAction rec "ownerActionCount"
      let regTid ← tidNow
      rec.put "cleanupRegisterTid" (toString regTid)
      let _ ← bump rec "cleanupRegisterCount" 1
      bumpAction rec "ownerActionCount"
      LeanIn.Runtime.Scope.onExit scope (do
        let runTid ← tidNow
        rec.put "cleanupRunTid" (toString runTid)
        let _ ← bump rec "cleanupRunCount" 1
        bumpAction rec "ownerActionCount")
      LeanIn.Runtime.Scope.exit scope
      rec.put "bodyValue" handled)
    return handled

private def runMA4 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("opCallbackTid", "none"), ("opCallbackCount", "0"), ("handlerTid", "none"),
    ("handlerCount", "0"), ("cleanupRegisterTid", "none"), ("cleanupRegisterCount", "0"),
    ("cleanupRunTid", "none"), ("cleanupRunCount", "0"), ("ownerActionCount", "0"),
    ("nonOwnerActionCount", "0"), ("caughtKind", "none"), ("resultChannel", "none"),
    ("resultValue", "none"), ("bodyValue", "none"), ("error", "none"),
    ("errorMessage", ""), ("closed", "none"), ("ownerTid", "none")]
  let slot ← Std.Mutex.new (none : Option ((Except IO.Error Unit → LeanIn.Task.Ctx → IO Unit) × LeanIn.Task.Ctx))
  let armed ← Gate.new
  let op := scriptedOp slot rec armed
  let scope ← LeanIn.Runtime.Scope.new
  let coord ← startOpCoordinator e slot rec armed
    (.error (IO.Error.userError "ma2-ma4-op-error"))
  let push := Runtime.sharedPush e
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let res ← attemptPlace (Runtime.Pinned.placeOn 0 .strict (ma4Parent pc push rec op scope))
    let _ ← ownerTry pc (recordPlaceResult rec res)
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← IO.wait server
  let _ ← IO.wait coord
  printActorsMA1 e
  let line ← rowLine rec "ma4" [
    "opCallbackTid", "opCallbackCount", "handlerTid", "handlerCount",
    "cleanupRegisterTid", "cleanupRegisterCount", "cleanupRunTid", "cleanupRunCount",
    "ownerActionCount", "nonOwnerActionCount", "caughtKind", "resultChannel",
    "resultValue", "bodyValue", "error", "errorMessage"]
  say line
  return 0

async def ma5ReadyChild (u : Unit) (rec : Rec) : String := do
  (do
    let tid ← tidNow
    rec.put "readyChildTid" (toString tid)
    let _ ← bump rec "readyChildCount" 1)
  return "ma5-ready-value"

async def ma5ParkedChild (u : Unit) (rec : Rec) (release : Gate) : String := do
  (do
    let tid ← tidNow
    rec.put "parkedChildTid" (toString tid)
    let _ ← bump rec "parkedChildCount" 1)
  (do
    let _ ← Gate.wait release
    pure ())
  (do rec.put "parkedChildDoneTid" (toString (← tidNow)))
  return "ma5-parked-value"

async def ma5Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (readyMarker : Event) (nearJoin : Event) (childRelease : Gate) : String := do
  let hReady : LeanIn.Runtime.RawCell (Except IO.Error String) :=
    await (ma5ReadyChild.spawn push () rec)
  (do
    let _ ← Event.wait readyMarker
    pure ())
  let vReady : Except IO.Error String := await (LeanIn.Runtime.RawCell.await hReady)
  (do
    let tid ← tidNow
    rec.put "readyJoinTid" (toString tid)
    rec.put "readyJoinValue" (match vReady with | .ok s => s | .error _ => "error")
    let _ ← bump rec "readyJoinCount" 1
    bumpAction rec "readyOwnerActionCount")
  let hParked : LeanIn.Runtime.RawCell (Except IO.Error String) :=
    await (ma5ParkedChild.spawn push () rec childRelease)
  (do Event.signal nearJoin)
  let vParked : Except IO.Error String := await (LeanIn.Runtime.RawCell.await hParked)
  let out : String := "ma5-body-value"
  (do
    let tid ← tidNow
    rec.put "parkedResumeTid" (toString tid)
    rec.put "parkedResumeValue" (match vParked with | .ok s => s | .error _ => "error")
    let _ ← bump rec "parkedResumeCount" 1
    bumpAction rec "parkedOwnerActionCount"
    rec.put "bodyValue" out)
  return out

private def runMA5 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("readyChildTid", "none"), ("readyChildCount", "0"), ("readyJoinTid", "none"),
    ("readyJoinCount", "0"), ("readyJoinValue", "none"), ("readyOwnerActionCount", "0"),
    ("parkedChildTid", "none"), ("parkedChildCount", "0"), ("parkedChildDoneTid", "none"),
    ("parkedResumeTid", "none"), ("parkedResumeCount", "0"), ("parkedResumeValue", "none"),
    ("parkedOwnerActionCount", "0"), ("nonOwnerActionCount", "0"),
    ("resultChannel", "none"), ("resultValue", "none"), ("bodyValue", "none"),
    ("error", "none"), ("errorMessage", ""), ("closed", "none"), ("ownerTid", "none")]
  let readyMarker ← Event.new
  let nearJoin ← Event.new
  let childRelease ← Gate.new
  let push : LeanIn.Task.Item → BaseIO Unit := fun it => do
    e.pushPinnedRaw 1 (LeanIn.Task.Item.sendable it).val
    let marker : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Event.signal readyMarker)
    e.pushPinnedRaw 1 (LeanIn.Task.Item.sendable marker).val
  let coord ← IO.asTask (do
      let _ ← Event.wait nearJoin
      let fence : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Gate.signal childRelease "release")
      let _ ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable fence).val
      pure ()) _root_.Task.Priority.dedicated
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let res ← attemptPlace
      (Runtime.Pinned.placeOn 0 .strict
        (ma5Parent pc push rec readyMarker nearJoin childRelease))
    let _ ← ownerTry pc (recordPlaceResult rec res)
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← IO.wait server
  let _ ← IO.wait coord
  printActorsMA1 e
  let line ← rowLine rec "ma5" [
    "readyChildTid", "readyChildCount", "readyJoinTid", "readyJoinCount",
    "readyJoinValue", "readyOwnerActionCount", "parkedChildTid", "parkedChildCount",
    "parkedChildDoneTid", "parkedResumeTid", "parkedResumeCount", "parkedResumeValue",
    "parkedOwnerActionCount", "nonOwnerActionCount", "resultChannel", "resultValue",
    "bodyValue", "error", "errorMessage"]
  say line
  return 0

async def ma6Child (u : Unit) (rec : Rec) (gate : Gate) : String := do
  (do
    let tid ← tidNow
    rec.put "childTid" (toString tid)
    let _ ← bump rec "childCount" 1)
  (do
    let _ ← Gate.wait gate
    pure ())
  let out : String := "ma6-child-value"
  (do
    rec.put "childDoneTid" (toString (← tidNow))
    rec.put "childValue" out)
  return out

async def ma6Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec) (gate : Gate) : String := do
  let v : String := await (ma6Child.spawnAwait push () rec gate)
  (do
    let tid ← tidNow
    rec.put "resumeTid" (toString tid)
    let _ ← bump rec "resumeCount" 1
    bumpAction rec "ownerActionCount"
    rec.put "bodyValue" v)
  return v

private def runMA6 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("childTid", "none"), ("childCount", "0"), ("childDoneTid", "none"),
    ("childValue", "none"), ("resumeTid", "none"), ("resumeCount", "0"),
    ("ownerActionCount", "0"), ("nonOwnerActionCount", "0"),
    ("resultChannel", "none"), ("resultValue", "none"), ("bodyValue", "none"),
    ("error", "none"), ("errorMessage", ""), ("closed", "none"), ("ownerTid", "none")]
  let releaseGate ← Gate.new
  let childStarted ← Event.new
  let push : LeanIn.Task.Item → BaseIO Unit := fun it => do
    let wrapped : LeanIn.Task.Item :=
      { it with act := fun i => do
        Event.signal childStarted
        it.act i }
    e.pushPinnedRaw 1 (LeanIn.Task.Item.sendable wrapped).val
  let coord ← IO.asTask (do
      let _ ← Event.wait childStarted
      let fence : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Gate.signal releaseGate "release")
      let _ ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable fence).val
      pure ()) _root_.Task.Priority.dedicated
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let res ← attemptPlace
      (Runtime.Pinned.placeOn 0 .strict (ma6Parent pc push rec releaseGate))
    let _ ← ownerTry pc (recordPlaceResult rec res)
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← IO.wait server
  let _ ← IO.wait coord
  printActorsMA1 e
  let line ← rowLine rec "ma6" [
    "childTid", "childCount", "childDoneTid", "childValue", "resumeTid",
    "resumeCount", "ownerActionCount", "nonOwnerActionCount", "resultChannel",
    "resultValue", "bodyValue", "error", "errorMessage"]
  say line
  return 0

async def ma7Child (u : Unit) (rec : Rec) (gate : Gate) : Unit := do
  (do
    let tid ← tidNow
    rec.put "childTid" (toString tid)
    let _ ← bump rec "childCount" 1)
  (do
    let _ ← Gate.wait gate
    pure ())
  (do rec.put "childDoneTid" (toString (← tidNow)))
  throw (IO.Error.userError "ma7-child-fail")

async def ma7Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec) (gate : Gate)
    (scope : LeanIn.Runtime.Scope) : String := do
  try
    let childResult : Unit := await (ma7Child.spawnAwait push () rec gate)
    return "ma7-unexpected"
  catch e =>
    let handled : String := "ma7-handled"
    (do
      let tid ← tidNow
      rec.put "handlerTid" (toString tid)
      rec.put "caughtKind" (errorKind e)
      let _ ← bump rec "handlerCount" 1
      bumpAction rec "ownerActionCount"
      let regTid ← tidNow
      rec.put "cleanupRegisterTid" (toString regTid)
      let _ ← bump rec "cleanupRegisterCount" 1
      bumpAction rec "ownerActionCount"
      LeanIn.Runtime.Scope.onExit scope (do
        let runTid ← tidNow
        rec.put "cleanupRunTid" (toString runTid)
        let _ ← bump rec "cleanupRunCount" 1
        bumpAction rec "ownerActionCount")
      LeanIn.Runtime.Scope.exit scope
      rec.put "bodyValue" handled)
    return handled

async def ma7AbortChild (c : LeanIn.Async.Op.Interface) (rec : Rec) : Unit := do
  let r : Except IO.Error Unit := await (LeanIn.Async.Op.send c "abort".toUTF8)
  match r with
  | .ok () => return ()
  | .error e => throw e

async def ma7AbortParent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (op : LeanIn.Async.Op.Interface) (rec : Rec) : Unit := do
  try
    let abortChildResult : Unit := await (ma7AbortChild.spawnAwait push op rec)
    return ()
  catch _ =>
    (do
      let _ ← bump rec "abortTypedHandlerCount" 1
      pure ())
    return ()

private def runMA7 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("childTid", "none"), ("childCount", "0"), ("childDoneTid", "none"),
    ("handlerTid", "none"), ("handlerCount", "0"), ("cleanupRegisterTid", "none"),
    ("cleanupRegisterCount", "0"), ("cleanupRunTid", "none"), ("cleanupRunCount", "0"),
    ("ownerActionCount", "0"), ("nonOwnerActionCount", "0"), ("caughtKind", "none"),
    ("resultChannel", "none"), ("resultValue", "none"), ("bodyValue", "none"),
    ("error", "none"), ("errorMessage", ""), ("closed", "none"), ("ownerTid", "none"),
    ("scriptedAbortPayload", "none"), ("abortSendTid", "none"), ("abortSendCount", "0"),
    ("abortObserverTid", "none"), ("abortReason", "none"), ("abortReasonMatches", "none"),
    ("abortObserverCount", "0"), ("abortTypedHandlerCount", "0")]
  let subjectGate ← Gate.new
  let subjectStarted ← Event.new
  let scope ← LeanIn.Runtime.Scope.new
  let abortPayload := "ma7-abort-payload"
  let subjectPush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    let wrapped : LeanIn.Task.Item :=
      { it with act := fun i => do
        Event.signal subjectStarted
        it.act i }
    e.pushPinnedRaw 1 (LeanIn.Task.Item.sendable wrapped).val
  let abortPush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    e.pushPinnedRaw 1 (LeanIn.Task.Item.sendable it).val
  let op : LeanIn.Async.Op.Interface :=
    { readFn := fun _ _ _ => pure ()
      sendFn := fun _ resume => do
        rec.put "scriptedAbortPayload" abortPayload
        rec.put "abortSendTid" (toString (← tidNow))
        let _ ← bump rec "abortSendCount" 1
        resume (.error (IO.userError abortPayload))
      sendAllFn := fun _ _ => pure ()
      closeFn := fun _ => pure () }
  let coord ← IO.asTask (do
      let _ ← Event.wait subjectStarted
      let fence : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Gate.signal subjectGate "release")
      let _ ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable fence).val
      pure ()) _root_.Task.Priority.dedicated
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let subjRes ← attemptPlace
      (Runtime.Pinned.placeOn 0 .strict
        (ma7Parent pc subjectPush rec subjectGate scope))
    let _ ← ownerTry pc (recordPlaceResult rec subjRes)
    let abortBody : LeanIn.Task.EAsync IO.Error Unit := ⟨fun k ctx => do
      let once ← Std.Mutex.new (false : Bool)
      let observerAbort : LeanIn.Async.AbortDestination := fun reason => do
        let first ← once.atomically do
          let f : Bool ← get
          if f then return false
          set true
          return true
        if first then
          rec.put "abortObserverTid" (toString (← tidNow))
          rec.put "abortReason" (errorText reason)
          let payload ← rec.finding "scriptedAbortPayload"
          rec.put "abortReasonMatches" (if errorText reason == payload then "yes" else "no")
          let _ ← bump rec "abortObserverCount" 1
          k (.error reason) ctx
        else
          pure ()
      ma7AbortParent.runWithAbort pc ({} : LeanIn.Task.Local) abortPush op rec
        { done := fun _ => k (.ok ()) ctx
          fail := fun err => k (.error err) ctx }
        observerAbort⟩
    let _ ← attemptPlace (Runtime.Pinned.placeOn 0 .strict abortBody)
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← IO.wait server
  let _ ← IO.wait coord
  printActorsMA1 e
  let line ← rowLine rec "ma7" [
    "childTid", "childCount", "childDoneTid", "handlerTid", "handlerCount",
    "cleanupRegisterTid", "cleanupRegisterCount", "cleanupRunTid", "cleanupRunCount",
    "ownerActionCount", "nonOwnerActionCount", "caughtKind", "resultChannel",
    "resultValue", "bodyValue", "error", "errorMessage", "scriptedAbortPayload",
    "abortSendTid", "abortSendCount", "abortObserverTid", "abortReason",
    "abortReasonMatches", "abortObserverCount", "abortTypedHandlerCount"]
  say line
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MA3" :: _ => runMA3
  | "MA4" :: _ => runMA4
  | "MA5" :: _ => runMA5
  | "MA6" :: _ => runMA6
  | "MA7" :: _ => runMA7
  | _ =>
      say "ma|usage=MA3|MA4|MA5|MA6|MA7"
      return 2

end MachineAwaitContract

public def main (args : List String) : IO UInt32 :=
  try
    MachineAwaitContract.main args
  catch err =>
    IO.eprintln s!"machine-await-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
      ;;
    MA8 | MA9 | MA10 | MA11)
      cat >>"$tmp/MachineAwaitContract.lean" <<'LEAN'
private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256

/-- Increment a numeric observation stored in the record. -/
private def bump (r : Rec) (k : String) (delta : Nat := 1) : IO Nat :=
  r.m.atomically do
    let lst ← get
    let cur := match lst.find? (fun kv => kv.1 == k) with
      | some (_, v) => (v.toNat?).getD 0
      | none        => 0
    let n := cur + delta
    set ((k, toString n) :: lst.filter (fun kv => kv.1 != k))
    return n

/-- Read a numeric observation stored in the record. -/
private def natField (r : Rec) (k : String) : IO Nat := do
  let v ← r.finding k
  pure ((v.toNat?).getD 0)

/-- Take the next observation sequence number from the record. -/
private def nextSeq (r : Rec) : IO Nat := bump r "seq" 1

/-- Count one caller-visible action on the owner lane, or on another carrier. The owner identity is the metered
executor's recorded worker-0 thread, stored in `ownerTid` before the machine runs. -/
private def bumpAction (r : Rec) (ownerKey : String) : IO Unit := do
  let tid := toString (← tidNow)
  let owner ← r.finding "ownerTid"
  if tid == owner then
    let _ ← bump r ownerKey 1
    pure ()
  else
    let _ ← bump r "nonOwnerActionCount" 1
    pure ()

private abbrev OpSlot :=
  Std.Mutex (Option ((Except IO.Error Unit → LeanIn.Task.Ctx → IO Unit) × LeanIn.Task.Ctx))

/-- A scripted public `Task.Async` operation: its step stores the resume continuation and its context, and
signals the coordinator through a one-shot gate. -/
private def scriptedOp (slot : OpSlot) (armed : Gate) : LeanIn.Task.Async (Except IO.Error Unit) :=
  ⟨fun resume ctx => do
    slot.atomically do set (some (resume, ctx))
    Gate.signal armed "armed"⟩

/-- Place one `Pinned.placeOn` result into its two-channel record shape. -/
private def attemptPlace {α : Type} (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

/-- Record a `Pinned.placeOn` outcome, keeping the outer pinned error apart from the body's own `Except`. -/
private def recordPlaceResult {α : Type} [ToString α] (rec : Rec)
    (res : Except IO.Error (Except IO.Error α)) : IO Unit := do
  match res with
  | .error err =>
      rec.put "error" (errorKind err)
      rec.put "resultChannel" "thrown"
      rec.put "errorMessage" (errorText err)
  | .ok (.ok v) =>
      rec.put "error" "none"
      rec.put "resultChannel" "ok"
      rec.put "resultValue" (toString v)
  | .ok (.error err) =>
      rec.put "error" "none"
      rec.put "resultChannel" "exceptValue"
      rec.put "closed" "yes"
      rec.put "errorMessage" (errorText err)

/-- Actors record for the spawn stop scenarios: the first executor's two carrier threads, the second
executor's worker-0 carrier thread, and the off-carrier driver thread. -/
private def printActorsMA10 (e1 e2 : Ex) : IO Unit := do
  let w0 ← actorTid e1 0
  let w1 ← actorTid e1 1
  let s0 ← actorTid e2 0
  let caller ← tidNow
  say s!"ma|actors|worker0Tid={w0}|worker1Tid={w1}|e2Worker0Tid={s0}|callerTid={caller}"

async def ma8Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (op : LeanIn.Task.Async (Except IO.Error Unit))
    (scope : LeanIn.Runtime.Scope) (lateFlag : Std.Mutex Bool) : String := do
  (do
    let tid ← tidNow
    rec.put "cleanupRegisterTid" (toString tid)
    let _ ← bump rec "cleanupRegisterCount" 1
    LeanIn.Runtime.Scope.onExit scope (do
      let runTid ← tidNow
      rec.put "cleanupRunTid" (toString runTid)
      let seq ← nextSeq rec
      rec.put "cleanupSeq" (toString seq)
      let _ ← bump rec "cleanupRunCount" 1))
  let r : Except IO.Error Unit := await (LeanIn.Async.awaitOp push op)
  let out : String := "ma8-body-value"
  (do
    let tid ← tidNow
    rec.put "callerActionTid" (toString tid)
    let _ ← bump rec "callerActionCount" 1
    let late ← lateFlag.atomically do pure (← get)
    if late then
      let _ ← bump rec "lateCallerActionCount" 1
      rec.put "lateCallerActionTid" (toString tid)
    rec.put "bodyValue" out
    match r with
    | .ok () => pure ()
    | .error _ => pure ())
  return out

private def runMA8 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("cleanupRegisterCount", "0"), ("cleanupRegisterTid", "none"),
    ("cleanupRunCount", "0"), ("cleanupRunTid", "none"), ("cleanupSeq", "0"),
    ("abortCount", "0"), ("abortTid", "none"), ("abortReasonKind", "none"),
    ("abortReason", ""), ("abortSettleSeq", "0"),
    ("handlerClosedCount", "0"), ("handlerClosedKind", "none"),
    ("routeSettledCount", "0"), ("callerActionCount", "0"),
    ("callerActionTid", "none"), ("lateResumeAttempts", "0"),
    ("lateCallerActionCount", "0"), ("lateCallerActionTid", "none"),
    ("abortCountAfterLate", "0"), ("cleanupRunCountAfterLate", "0"),
    ("resultChannel", "none"), ("resultValue", "none"), ("bodyValue", "none"),
    ("error", "none"), ("errorMessage", ""), ("closed", "none"), ("seq", "0")]
  let slot ← Std.Mutex.new
    (none : Option ((Except IO.Error Unit → LeanIn.Task.Ctx → IO Unit) × LeanIn.Task.Ctx))
  let armed ← Gate.new
  let parkedFence ← Gate.new
  let lateFlag ← Std.Mutex.new (false : Bool)
  let scope ← LeanIn.Runtime.Scope.new
  let op := scriptedOp slot armed
  let push := Runtime.sharedPush e
  let abortCb : LeanIn.Async.AbortDestination := fun reason => do
    rec.put "abortTid" (toString (← tidNow))
    rec.put "abortReasonKind" (errorKind reason)
    rec.put "abortReason" (errorText reason)
    LeanIn.Runtime.Scope.exit scope
    let seq ← nextSeq rec
    rec.put "abortSettleSeq" (toString seq)
    let _ ← bump rec "abortCount" 1
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let res ← attemptPlace
      (Runtime.Pinned.placeOn 0 .strict
        (⟨fun k ctx =>
            ma8Parent.runWithAbort pc ({} : LeanIn.Task.Local) push rec op scope lateFlag
              ({ done := fun v => k (.ok v) ctx,
                 fail := fun err => k (.error err) ctx } :
                LeanIn.Async.CompletionOf IO.Error String)
              abortCb⟩ : LeanIn.Task.EAsync IO.Error String))
    let _ ← ownerTry pc (do
      recordPlaceResult rec res
      match res with
      | .ok (.error err) =>
          rec.put "handlerClosedKind" (errorKind err)
          let _ ← bump rec "handlerClosedCount" 1
      | _ => pure ())
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← Gate.wait armed
  let fence : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Gate.signal parkedFence "parked")
  let _ ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable fence).val
  let _ ← Gate.wait parkedFence
  let _ ← LeanIn.Runtime.Scope.addWait scope (Sched.Executor.stop e)
  LeanIn.Runtime.Scope.cancelNow scope
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  let stored? ← slot.atomically do pure (← get)
  match stored? with
  | some (resume, ctx) =>
      let _ ← bump rec "lateResumeAttempts" 1
      lateFlag.atomically do set true
      resume (.ok ()) ctx
  | none => pure ()
  let ac ← natField rec "abortCount"
  rec.put "abortCountAfterLate" (toString ac)
  let cc ← natField rec "cleanupRunCount"
  rec.put "cleanupRunCountAfterLate" (toString cc)
  printActorsMA1 e
  let line ← rowLine rec "ma8" [
    "abortCount", "abortTid", "abortReasonKind", "abortReason", "abortSettleSeq",
    "cleanupRegisterCount", "cleanupRegisterTid", "cleanupRunCount", "cleanupRunTid",
    "cleanupSeq", "handlerClosedCount", "handlerClosedKind", "routeSettledCount",
    "callerActionCount", "callerActionTid", "lateResumeAttempts",
    "lateCallerActionCount", "lateCallerActionTid", "abortCountAfterLate",
    "cleanupRunCountAfterLate", "resultChannel", "resultValue", "bodyValue",
    "error", "errorMessage", "closed"]
  say line
  return 0

async def ma9Direct (u : Unit) (rec : Rec) : String := do
  let out : String := "ma9-direct-value"
  (do
    let tid ← tidNow
    rec.put "directChildTid" (toString tid)
    let _ ← bump rec "directCount" 1
    rec.put "directChildValue" out)
  return out

async def ma9Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (op : LeanIn.Task.Async (Except IO.Error Unit))
    (scope : LeanIn.Runtime.Scope) : String := do
  let dv : String := await (ma9Direct.run () rec)
  (do
    let tid ← tidNow
    rec.put "directParentTid" (toString tid)
    rec.put "directValue" dv)
  try
    let r : Except IO.Error Unit := await (LeanIn.Async.awaitOp push op)
    match r with
    | .ok () => return "ma9-ok"
    | .error err => throw err
  catch e =>
    let handled : String := "ma9-handled"
    (do
      let tid ← tidNow
      rec.put "handlerTid" (toString tid)
      rec.put "caughtKind" (errorKind e)
      let _ ← bump rec "handlerCount" 1
      bumpAction rec "ownerActionCount"
      let regTid ← tidNow
      rec.put "cleanupRegisterTid" (toString regTid)
      let _ ← bump rec "cleanupRegisterCount" 1
      bumpAction rec "ownerActionCount"
      LeanIn.Runtime.Scope.onExit scope (do
        let runTid ← tidNow
        rec.put "cleanupRunTid" (toString runTid)
        let _ ← bump rec "cleanupRunCount" 1
        bumpAction rec "ownerActionCount"
        let seq ← nextSeq rec
        rec.put "cleanupSeq" (toString seq))
      LeanIn.Runtime.Scope.exit scope
      let settleSeq ← nextSeq rec
      rec.put "settleSeq" (toString settleSeq)
      rec.put "bodyValue" handled)
    return handled

private def runMA9 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("directChildTid", "none"), ("directParentTid", "none"), ("directCount", "0"),
    ("directChildValue", "none"), ("directValue", "none"),
    ("opCallbackTid", "none"), ("opCallbackCount", "0"),
    ("handlerTid", "none"), ("handlerCount", "0"), ("caughtKind", "none"),
    ("cleanupRegisterTid", "none"), ("cleanupRegisterCount", "0"),
    ("cleanupRunTid", "none"), ("cleanupRunCount", "0"),
    ("cleanupSeq", "0"), ("settleSeq", "0"), ("abortCount", "0"),
    ("ownerActionCount", "0"), ("nonOwnerActionCount", "0"),
    ("resultChannel", "none"), ("resultValue", "none"), ("bodyValue", "none"),
    ("error", "none"), ("errorMessage", ""), ("closed", "none"),
    ("ownerTid", "none"), ("seq", "0")]
  let slot ← Std.Mutex.new
    (none : Option ((Except IO.Error Unit → LeanIn.Task.Ctx → IO Unit) × LeanIn.Task.Ctx))
  let armed ← Gate.new
  let scope ← LeanIn.Runtime.Scope.new
  let op := scriptedOp slot armed
  let push := Runtime.sharedPush e
  let abortCb : LeanIn.Async.AbortDestination := fun _ => do
    let _ ← bump rec "abortCount" 1
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let res ← attemptPlace
      (Runtime.Pinned.placeOn 0 .strict
        (⟨fun k ctx =>
            ma9Parent.runWithAbort pc ({} : LeanIn.Task.Local) push rec op scope
              ({ done := fun v => k (.ok v) ctx,
                 fail := fun err => k (.error err) ctx } :
                LeanIn.Async.CompletionOf IO.Error String)
              abortCb⟩ : LeanIn.Task.EAsync IO.Error String))
    let _ ← ownerTry pc (recordPlaceResult rec res)
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← Gate.wait armed
  let _ ← LeanIn.Runtime.Scope.addWait scope (do
    let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (do
      let tid ← tidNow
      rec.put "opCallbackTid" (toString tid)
      let _ ← bump rec "opCallbackCount" 1
      let stored? ← slot.atomically do pure (← get)
      match stored? with
      | some (resume, ctx) => resume (.error (IO.userError "ma9-op-error")) ctx
      | none => pure ())
    let _ ← e.tryPushPinnedRaw 1 (LeanIn.Task.Item.sendable item).val
    pure ())
  LeanIn.Runtime.Scope.cancelNow scope
  let _ ← IO.wait server
  printActorsMA1 e
  let line ← rowLine rec "ma9" [
    "directChildTid", "directParentTid", "directCount", "directChildValue",
    "directValue", "opCallbackTid", "opCallbackCount", "handlerTid",
    "handlerCount", "caughtKind", "cleanupRegisterTid", "cleanupRegisterCount",
    "cleanupRunTid", "cleanupRunCount", "cleanupSeq", "settleSeq", "abortCount",
    "ownerActionCount", "nonOwnerActionCount", "resultChannel", "resultValue",
    "bodyValue", "error", "errorMessage", "closed"]
  say line
  return 0

async def ma10Child (u : Unit) (rec : Rec) (gate : Gate) : String := do
  (do
    let tid ← tidNow
    rec.put "childTid" (toString tid)
    let _ ← bump rec "childCount" 1)
  (do
    let _ ← Gate.wait gate
    pure ())
  let out : String := "ma10-child-value"
  (do
    rec.put "childDoneTid" (toString (← tidNow))
    rec.put "childValue" out)
  return out

async def ma10Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (childGate : Gate) (nearJoin : Event)
    (scope : LeanIn.Runtime.Scope) (lateFlag : Std.Mutex Bool) : String := do
  (do
    let tid ← tidNow
    rec.put "cleanupRegisterTid" (toString tid)
    let _ ← bump rec "cleanupRegisterCount" 1
    LeanIn.Runtime.Scope.onExit scope (do
      let runTid ← tidNow
      rec.put "cleanupRunTid" (toString runTid)
      let seq ← nextSeq rec
      rec.put "cleanupSeq" (toString seq)
      let _ ← bump rec "cleanupRunCount" 1))
  let cell : LeanIn.Runtime.RawCell (Except IO.Error String) :=
    await (ma10Child.spawn push () rec childGate)
  (do Event.signal nearJoin)
  let v : Except IO.Error String := await (LeanIn.Runtime.RawCell.await cell)
  let out : String := "ma10-body-value"
  (do
    let tid ← tidNow
    rec.put "callerActionTid" (toString tid)
    rec.put "joinResumeTid" (toString tid)
    rec.put "joinResumeValue" (match v with | .ok s => s | .error _ => "error")
    let _ ← bump rec "callerActionCount" 1
    let late ← lateFlag.atomically do pure (← get)
    if late then
      let _ ← bump rec "lateCallerActionCount" 1
      rec.put "lateCallerActionTid" (toString tid)
    rec.put "bodyValue" out)
  return out

private def runMA10 : IO UInt32 := do
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let c2 ← Runtime.startCarriers e2 1
  let rec ← Rec.new [
    ("cleanupRegisterCount", "0"), ("cleanupRegisterTid", "none"),
    ("cleanupRunCount", "0"), ("cleanupRunTid", "none"), ("cleanupSeq", "0"),
    ("abortCount", "0"), ("abortTid", "none"), ("abortReasonKind", "none"),
    ("abortReason", ""), ("abortSettleSeq", "0"),
    ("childCount", "0"), ("childTid", "none"), ("childDoneTid", "none"),
    ("childValue", "none"), ("handlerClosedCount", "0"),
    ("handlerClosedKind", "none"), ("routeSettledCount", "0"),
    ("callerActionCount", "0"), ("callerActionTid", "none"),
    ("joinResumeTid", "none"), ("joinResumeValue", "none"),
    ("lateChildCompletionCount", "0"), ("lateCallerActionCount", "0"),
    ("lateCallerActionTid", "none"), ("abortCountAfterChild", "0"),
    ("cleanupRunCountAfterChild", "0"), ("resultChannel", "none"),
    ("resultValue", "none"), ("bodyValue", "none"), ("error", "none"),
    ("errorMessage", ""), ("closed", "none"), ("seq", "0")]
  let nearJoin ← Event.new
  let parkedFence ← Gate.new
  let childGate ← Gate.new
  let childDone ← Event.new
  let lateFlag ← Std.Mutex.new (false : Bool)
  let scope ← LeanIn.Runtime.Scope.new
  let push : LeanIn.Task.Item → BaseIO Unit := fun it => do
    e2.pushPinnedRaw 0 (LeanIn.Task.Item.sendable it).val
  let abortCb : LeanIn.Async.AbortDestination := fun reason => do
    rec.put "abortTid" (toString (← tidNow))
    rec.put "abortReasonKind" (errorKind reason)
    rec.put "abortReason" (errorText reason)
    LeanIn.Runtime.Scope.exit scope
    let seq ← nextSeq rec
    rec.put "abortSettleSeq" (toString seq)
    let _ ← bump rec "abortCount" 1
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let res ← attemptPlace
      (Runtime.Pinned.placeOn 0 .strict
        (⟨fun k ctx =>
            ma10Parent.runWithAbort pc ({} : LeanIn.Task.Local) push rec childGate nearJoin scope lateFlag
              ({ done := fun v => k (.ok v) ctx,
                 fail := fun err => k (.error err) ctx } :
                LeanIn.Async.CompletionOf IO.Error String)
              abortCb⟩ : LeanIn.Task.EAsync IO.Error String))
    let _ ← ownerTry pc (do
      recordPlaceResult rec res
      match res with
      | .ok (.error err) =>
          rec.put "handlerClosedKind" (errorKind err)
          let _ ← bump rec "handlerClosedCount" 1
      | _ => pure ())
    pure ()
  let server ← startRoute e1 2 "0" handler []
  let _ ← Event.wait nearJoin
  let fence : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Gate.signal parkedFence "parked")
  let _ ← e1.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable fence).val
  let _ ← Gate.wait parkedFence
  let _ ← LeanIn.Runtime.Scope.addWait scope (Sched.Executor.stop e1)
  LeanIn.Runtime.Scope.cancelNow scope
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  lateFlag.atomically do set true
  Gate.signal childGate "release"
  let marker : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Event.signal childDone)
  e2.pushPinnedRaw 0 (LeanIn.Task.Item.sendable marker).val
  let _ ← Event.wait childDone
  let _ ← bump rec "lateChildCompletionCount" 1
  Runtime.Carriers.stop c2
  Runtime.Carriers.join c2
  let ac ← natField rec "abortCount"
  rec.put "abortCountAfterChild" (toString ac)
  let cc ← natField rec "cleanupRunCount"
  rec.put "cleanupRunCountAfterChild" (toString cc)
  printActorsMA10 e1 e2
  let line ← rowLine rec "ma10" [
    "cleanupRegisterCount", "cleanupRegisterTid", "cleanupRunCount",
    "cleanupRunTid", "cleanupSeq", "abortSettleSeq", "abortCount", "abortTid",
    "abortReasonKind", "abortReason", "childCount", "childTid", "childDoneTid",
    "childValue", "handlerClosedCount", "handlerClosedKind", "routeSettledCount",
    "callerActionCount", "callerActionTid", "joinResumeTid", "joinResumeValue",
    "lateChildCompletionCount", "lateCallerActionCount", "lateCallerActionTid",
    "abortCountAfterChild", "cleanupRunCountAfterChild", "resultChannel",
    "resultValue", "bodyValue", "error", "errorMessage", "closed"]
  say line
  return 0

async def ma11Child (u : Unit) (rec : Rec) (gate : Gate) : String := do
  (do
    let tid ← tidNow
    rec.put "childTid" (toString tid)
    let _ ← bump rec "childCount" 1)
  (do
    let _ ← Gate.wait gate
    pure ())
  let out : String := "ma11-child-value"
  (do
    rec.put "childDoneTid" (toString (← tidNow))
    rec.put "childValue" out)
  return out

async def ma11Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (childGate : Gate) (nearSpawnAwait : Event)
    (scope : LeanIn.Runtime.Scope) (lateFlag : Std.Mutex Bool) : String := do
  (do
    let tid ← tidNow
    rec.put "cleanupRegisterTid" (toString tid)
    let _ ← bump rec "cleanupRegisterCount" 1
    LeanIn.Runtime.Scope.onExit scope (do
      let runTid ← tidNow
      rec.put "cleanupRunTid" (toString runTid)
      let seq ← nextSeq rec
      rec.put "cleanupSeq" (toString seq)
      let _ ← bump rec "cleanupRunCount" 1)
    Event.signal nearSpawnAwait)
  let v : String := await (ma11Child.spawnAwait push () rec childGate)
  (do
    let tid ← tidNow
    rec.put "callerActionTid" (toString tid)
    rec.put "joinResumeTid" (toString tid)
    rec.put "joinResumeValue" v
    let _ ← bump rec "callerActionCount" 1
    let late ← lateFlag.atomically do pure (← get)
    if late then
      let _ ← bump rec "lateCallerActionCount" 1
      rec.put "lateCallerActionTid" (toString tid)
    rec.put "bodyValue" v)
  return v

private def runMA11 : IO UInt32 := do
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let c2 ← Runtime.startCarriers e2 1
  let rec ← Rec.new [
    ("cleanupRegisterCount", "0"), ("cleanupRegisterTid", "none"),
    ("cleanupRunCount", "0"), ("cleanupRunTid", "none"), ("cleanupSeq", "0"),
    ("abortCount", "0"), ("abortTid", "none"), ("abortReasonKind", "none"),
    ("abortReason", ""), ("abortSettleSeq", "0"),
    ("childCount", "0"), ("childTid", "none"), ("childDoneTid", "none"),
    ("childValue", "none"), ("handlerClosedCount", "0"),
    ("handlerClosedKind", "none"), ("routeSettledCount", "0"),
    ("callerActionCount", "0"), ("callerActionTid", "none"),
    ("joinResumeTid", "none"), ("joinResumeValue", "none"),
    ("lateChildCompletionCount", "0"), ("lateCallerActionCount", "0"),
    ("lateCallerActionTid", "none"), ("abortCountAfterChild", "0"),
    ("cleanupRunCountAfterChild", "0"), ("resultChannel", "none"),
    ("resultValue", "none"), ("bodyValue", "none"), ("error", "none"),
    ("errorMessage", ""), ("closed", "none"), ("seq", "0")]
  let nearSpawnAwait ← Event.new
  let parkedFence ← Gate.new
  let childGate ← Gate.new
  let childDone ← Event.new
  let lateFlag ← Std.Mutex.new (false : Bool)
  let scope ← LeanIn.Runtime.Scope.new
  let push : LeanIn.Task.Item → BaseIO Unit := fun it => do
    e2.pushPinnedRaw 0 (LeanIn.Task.Item.sendable it).val
  let abortCb : LeanIn.Async.AbortDestination := fun reason => do
    rec.put "abortTid" (toString (← tidNow))
    rec.put "abortReasonKind" (errorKind reason)
    rec.put "abortReason" (errorText reason)
    LeanIn.Runtime.Scope.exit scope
    let seq ← nextSeq rec
    rec.put "abortSettleSeq" (toString seq)
    let _ ← bump rec "abortCount" 1
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let res ← attemptPlace
      (Runtime.Pinned.placeOn 0 .strict
        (⟨fun k ctx =>
            ma11Parent.runWithAbort pc ({} : LeanIn.Task.Local) push rec childGate nearSpawnAwait scope lateFlag
              ({ done := fun v => k (.ok v) ctx,
                 fail := fun err => k (.error err) ctx } :
                LeanIn.Async.CompletionOf IO.Error String)
              abortCb⟩ : LeanIn.Task.EAsync IO.Error String))
    let _ ← ownerTry pc (do
      recordPlaceResult rec res
      match res with
      | .ok (.error err) =>
          rec.put "handlerClosedKind" (errorKind err)
          let _ ← bump rec "handlerClosedCount" 1
      | _ => pure ())
    pure ()
  let server ← startRoute e1 2 "0" handler []
  let _ ← Event.wait nearSpawnAwait
  let fence : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Gate.signal parkedFence "parked")
  let _ ← e1.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable fence).val
  let _ ← Gate.wait parkedFence
  let _ ← LeanIn.Runtime.Scope.addWait scope (Sched.Executor.stop e1)
  LeanIn.Runtime.Scope.cancelNow scope
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  lateFlag.atomically do set true
  Gate.signal childGate "release"
  let marker : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Event.signal childDone)
  e2.pushPinnedRaw 0 (LeanIn.Task.Item.sendable marker).val
  let _ ← Event.wait childDone
  let _ ← bump rec "lateChildCompletionCount" 1
  Runtime.Carriers.stop c2
  Runtime.Carriers.join c2
  let ac ← natField rec "abortCount"
  rec.put "abortCountAfterChild" (toString ac)
  let cc ← natField rec "cleanupRunCount"
  rec.put "cleanupRunCountAfterChild" (toString cc)
  printActorsMA10 e1 e2
  let line ← rowLine rec "ma11" [
    "cleanupRegisterCount", "cleanupRegisterTid", "cleanupRunCount",
    "cleanupRunTid", "cleanupSeq", "abortSettleSeq", "abortCount", "abortTid",
    "abortReasonKind", "abortReason", "childCount", "childTid", "childDoneTid",
    "childValue", "handlerClosedCount", "handlerClosedKind", "routeSettledCount",
    "callerActionCount", "callerActionTid", "joinResumeTid", "joinResumeValue",
    "lateChildCompletionCount", "lateCallerActionCount", "lateCallerActionTid",
    "abortCountAfterChild", "cleanupRunCountAfterChild", "resultChannel",
    "resultValue", "bodyValue", "error", "errorMessage", "closed"]
  say line
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MA8" :: _ => runMA8
  | "MA9" :: _ => runMA9
  | "MA10" :: _ => runMA10
  | "MA11" :: _ => runMA11
  | _ =>
      say "ma|usage=MA8|MA9|MA10|MA11"
      return 2

end MachineAwaitContract

public def main (args : List String) : IO UInt32 :=
  try
    MachineAwaitContract.main args
  catch err =>
    IO.eprintln s!"machine-await-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
      ;;
    MA12 | MA13)
      cat >>"$tmp/MachineAwaitContract.lean" <<'LEAN'
private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256

private def maBump (r : Rec) (k : String) (delta : Nat := 1) : IO Nat :=
  r.m.atomically do
    let lst ← get
    let cur := match lst.find? (fun kv => kv.1 == k) with
      | some (_, v) => (v.toNat?).getD 0
      | none        => 0
    let n := cur + delta
    set ((k, toString n) :: lst.filter (fun kv => kv.1 != k))
    return n

private def maNextSeq (r : Rec) : IO Nat := maBump r "seq" 1

private def maBumpAction (r : Rec) (ownerKey : String) : IO Unit := do
  let tid := toString (← tidNow)
  let owner ← r.finding "ownerTid"
  if tid == owner then
    let _ ← maBump r ownerKey 1
    pure ()
  else
    let _ ← maBump r "nonOwnerActionCount" 1
    pure ()

private def maAwaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
      match ← LeanIn.Task.Join.value? j with
      | some v => k v ctx
      | none   => LeanIn.Task.Join.onReady j ctx k⟩

private def printActorsArm (arm : String) (e : Sched.Executor LeanIn.Task.Item 256) : IO Unit := do
  let w0 ← actorTid e 0
  let w1 ← actorTid e 1
  let caller ← tidNow
  say s!"ma|actors|arm={arm}|worker0Tid={w0}|worker1Tid={w1}|callerTid={caller}"

private def ma12IsCancel (arm : String) : Bool :=
  arm == "cancelClean" || arm == "cancelFail"

private def ma12BracketBody (arm : String) (rec : Rec)
    (parkCell : LeanIn.Task.Join Unit) (parkedGate : Gate) :
    LeanIn.Task.Async (Except IO.Error Unit) :=
  ⟨fun k ctx => do
      let tid ← tidNow
      rec.put "bodyTid" (toString tid)
      let seq ← maNextSeq rec
      rec.put "bodySeq" (toString seq)
      let _ ← maBump rec "bodyCount" 1
      let bodyResult : Except IO.Error Unit :=
        match arm with
        | "bodyError" | "finOverBodyError" =>
            .error (IO.Error.userError "ma12-body-error")
        | _ => .ok ()
      if ma12IsCancel arm then
        (maAwaitJoin parkCell).step
          (fun () ctx' => do
            let lateTid ← tidNow
            rec.put "lateBodyTid" (toString lateTid)
            let _ ← maBump rec "lateBodyActionCount" 1
            k bodyResult ctx') ctx
        Gate.signal parkedGate "parked"
      else
        k bodyResult ctx⟩

private def ma12Finalizer (arm : String) (rec : Rec) :
    (Except IO.Error Unit → IO Unit) → LeanIn.Task.Ctx → LeanIn.Task.Cancel → IO Unit :=
  fun handoff _ctx _fresh => do
    let tid ← tidNow
    rec.put "finalizerTid" (toString tid)
    let seq ← maNextSeq rec
    rec.put "finalizerSeq" (toString seq)
    let _ ← maBump rec "finalizerCount" 1
    if arm == "finOverValue" || arm == "finOverBodyError" || arm == "cancelFail" then
      rec.put "finalizerHandoff" "error"
      handoff (.error (IO.Error.userError "ma12-finalizer-error"))
    else
      rec.put "finalizerHandoff" "ok"
      handoff (.ok ())

private def ma12BracketTask (arm : String) (rec : Rec)
    (parkCell : LeanIn.Task.Join Unit) (parkedGate : Gate) :
    LeanIn.Task.Async (Except IO.Error Unit) :=
  LeanIn.Task.Async.finallyWith
    (ma12BracketBody arm rec parkCell parkedGate)
    (ma12Finalizer arm rec)
    (some (fun (_ : Except IO.Error Unit) (e : IO.Error) => Except.error e))

async def ma12Parent (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (h : LeanIn.Task.Task (Except IO.Error Unit)) : String := do
  let r : Except IO.Error Unit :=
    await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.await h))
  let cleanup : Except IO.Error Unit :=
    await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Task.awaitCleanup h))
  let out : String := "ma12-parent-value"
  (do
    let tid ← tidNow
    rec.put "resumeTid" (toString tid)
    let seq ← maNextSeq rec
    rec.put "resumeSeq" (toString seq)
    let _ ← maBump rec "resumeCount" 1
    match r with
    | .ok () =>
        rec.put "bracketChannel" "ok"
        rec.put "bracketErrorKind" "none"
        rec.put "bracketValue" "ok"
    | .error e =>
        rec.put "bracketChannel" "exceptValue"
        rec.put "bracketErrorKind" (errorKind e)
        rec.put "bracketValue" (errorText e)
    match cleanup with
    | .ok () =>
        rec.put "cleanupChannel" "ok"
        rec.put "cleanupErrorKind" "none"
        rec.put "cleanupError" ""
    | .error e =>
        rec.put "cleanupChannel" "exceptValue"
        rec.put "cleanupErrorKind" (errorKind e)
        rec.put "cleanupError" (errorText e)
    rec.put "bodyValue" out)
  return out

private def runMA12Arm (arm : String) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let ch ← Runtime.startCarriers e 2
  let rec ← Rec.new [
    ("bodyCount", "0"), ("bodyTid", "none"), ("bodySeq", "0"),
    ("lateBodyActionCount", "0"), ("lateBodyTid", "none"),
    ("lateReleaseCount", "0"), ("lateDeliveryAttemptCount", "0"),
    ("finalizerCount", "0"), ("finalizerTid", "none"), ("finalizerSeq", "0"),
    ("finalizerHandoff", "none"),
    ("resumeCount", "0"), ("resumeTid", "none"), ("resumeSeq", "0"),
    ("bracketChannel", "none"), ("bracketErrorKind", "none"), ("bracketValue", "none"),
    ("cleanupChannel", "none"), ("cleanupErrorKind", "none"), ("cleanupError", ""),
    ("bodyValue", "none"), ("ownerTid", "none"), ("seq", "0")]
  let spawnedGate ← Gate.new
  let parkedGate ← Gate.new
  let isCancel := ma12IsCancel arm
  let parkCell ←
    if isCancel then (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    else LeanIn.Task.Join.resolved ()
  let handleSlot ← Std.Mutex.new (none : Option (LeanIn.Task.Task (Except IO.Error Unit)))
  let doneEv ← Event.new
  let bracket := ma12BracketTask arm rec parkCell parkedGate
  let push := Runtime.sharedPush e
  let lateDelivery ← Runtime.AtomicUInt64.new 0
  let latePush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    let _ ← Runtime.AtomicUInt64.fetchAddRelaxed lateDelivery 1
    push it
  let program : LeanIn.Task.Async Unit := do
    let h ← LeanIn.Task.Async.spawn bracket
    LeanIn.Task.Async.ofIO (handleSlot.atomically do set (some h))
    LeanIn.Task.Async.ofIO (Gate.signal spawnedGate "spawned")
    let _ ← ma12Parent push rec h
    LeanIn.Task.Async.ofIO (Event.signal doneEv)
  let coord? ←
    if isCancel then
      some <$> IO.asTask (do
        let _ ← Gate.wait spawnedGate
        let h? ← handleSlot.atomically do pure (← get)
        let some h := h? | throw (IO.userError "ma12: spawned handle was not stored")
        let _ ← Gate.wait parkedGate
        LeanIn.Task.Task.cancel h push (.error (IO.userError "ma12-cancel-sentinel"))
        let _ ← LeanIn.Task.Join.resolveFirst? parkCell latePush ()
        let _ ← maBump rec "lateReleaseCount" 1
        pure ()) _root_.Task.Priority.dedicated
    else pure none
  let _ ← Runtime.Spawn.spawn e .normal program
  Event.wait doneEv
  match coord? with
  | some c => let _ ← IO.wait c; pure ()
  | none => pure ()
  Runtime.Carriers.stop ch
  Runtime.Carriers.join ch
  let lateAttempts ← Runtime.AtomicUInt64.loadAcquire lateDelivery
  rec.put "lateDeliveryAttemptCount" (toString lateAttempts.toNat)
  printActorsArm arm e
  let line ← rowLine rec s!"ma12|arm={arm}" [
    "bodyCount", "bodyTid", "bodySeq", "lateBodyActionCount", "lateBodyTid",
    "lateReleaseCount", "lateDeliveryAttemptCount",
    "finalizerCount", "finalizerTid", "finalizerSeq", "finalizerHandoff",
    "resumeCount", "resumeTid", "resumeSeq", "bracketChannel",
    "bracketErrorKind", "bracketValue", "cleanupChannel", "cleanupErrorKind",
    "cleanupError", "bodyValue"]
  say line
  pure ()

private def runMA12 : IO UInt32 := do
  for arm in ["success", "bodyError", "finOverValue", "finOverBodyError", "cancelClean", "cancelFail"] do
    runMA12Arm arm
  return 0

private def ma13IsCancel (arm : String) : Bool := arm == "cancel"

private def ma13BracketBody (arm : String) (rec : Rec)
    (parkCell : LeanIn.Task.Join Unit) (parkedGate : Gate) :
    LeanIn.Task.Async (Except IO.Error Unit) :=
  ⟨fun k ctx => do
      let tid ← tidNow
      rec.put "bodyTid" (toString tid)
      let seq ← maNextSeq rec
      rec.put "bodySeq" (toString seq)
      let _ ← maBump rec "bodyCount" 1
      if ma13IsCancel arm then
        (maAwaitJoin parkCell).step
          (fun () ctx' => do
            let lateTid ← tidNow
            rec.put "lateBodyTid" (toString lateTid)
            let _ ← maBump rec "lateBodyActionCount" 1
            k (.ok ()) ctx') ctx
        Gate.signal parkedGate "parked"
      else
        k (.ok ()) ctx⟩

private def ma13Finalizer (arm : String) (rec : Rec) :
    (Except IO.Error Unit → IO Unit) → LeanIn.Task.Ctx → LeanIn.Task.Cancel → IO Unit :=
  fun handoff _ctx _fresh => do
    let tid ← tidNow
    rec.put "finalizerTid" (toString tid)
    let seq ← maNextSeq rec
    rec.put "finalizerSeq" (toString seq)
    let _ ← maBump rec "finalizerCount" 1
    if arm == "finFail" then
      rec.put "finalizerHandoff" "error"
      handoff (.error (IO.Error.userError "ma13-finalizer-error"))
    else
      rec.put "finalizerHandoff" "ok"
      handoff (.ok ())

/-- Place one `Pinned.placeOn` result into its two-channel record shape. -/
private def attemptPlace {α : Type} (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

/-- Record a `Pinned.placeOn` outcome, keeping the outer pinned error apart from the body's own `Except`. -/
private def recordPlaceResult {α : Type} [ToString α] (rec : Rec)
    (res : Except IO.Error (Except IO.Error α)) : IO Unit := do
  match res with
  | .error err =>
      rec.put "error" (errorKind err)
      rec.put "resultChannel" "thrown"
      rec.put "errorMessage" (errorText err)
  | .ok (.ok v) =>
      rec.put "error" "none"
      rec.put "resultChannel" "ok"
      rec.put "resultValue" (toString v)
  | .ok (.error err) =>
      rec.put "error" "none"
      rec.put "resultChannel" "exceptValue"
      rec.put "closed" "yes"
      rec.put "errorMessage" (errorText err)

private def ma13BracketTask (arm : String) (rec : Rec)
    (parkCell : LeanIn.Task.Join Unit) (parkedGate : Gate) :
    LeanIn.Task.Async (Except IO.Error Unit) :=
  LeanIn.Task.Async.finallyWith
    (ma13BracketBody arm rec parkCell parkedGate)
    (ma13Finalizer arm rec)
    (some (fun (_ : Except IO.Error Unit) (e : IO.Error) => Except.error e))

async def ma13Parent (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (scope : LeanIn.Runtime.Scope)
    (handleSlot : Std.Mutex (Option (LeanIn.Task.Task (Except IO.Error Unit))))
    (spawnedGate : Gate) (arm : String)
    (bracket : LeanIn.Task.Async (Except IO.Error Unit)) : String := do
  let h : LeanIn.Task.Task (Except IO.Error Unit) :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.spawn bracket))
  (do
    handleSlot.atomically do set (some h)
    Gate.signal spawnedGate "spawned")
  let r : Except IO.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await h))
  let out : String := "ma13-parent-value"
  (do
    let tid ← tidNow
    rec.put "resumeTid" (toString tid)
    let seq ← maNextSeq rec
    rec.put "resumeSeq" (toString seq)
    let _ ← maBump rec "resumeCount" 1
    maBumpAction rec "ownerActionCount"
    match r with
    | .ok () =>
        rec.put "bracketChannel" "ok"
        rec.put "bracketErrorKind" "none"
        rec.put "bracketValue" "ok"
    | .error e =>
        rec.put "bracketChannel" "exceptValue"
        rec.put "bracketErrorKind" (errorKind e)
        rec.put "bracketValue" (errorText e)
    let regTid ← tidNow
    rec.put "cleanupRegisterTid" (toString regTid)
    let _ ← maBump rec "cleanupRegisterCount" 1
    maBumpAction rec "ownerActionCount"
    LeanIn.Runtime.Scope.onExit scope (do
      let runTid ← tidNow
      rec.put "cleanupRunTid" (toString runTid)
      let cseq ← maNextSeq rec
      rec.put "cleanupSeq" (toString cseq)
      let _ ← maBump rec "cleanupRunCount" 1
      maBumpAction rec "ownerActionCount")
    LeanIn.Runtime.Scope.exit scope
    rec.put "bodyValue" out)
  return out

private def runMA13Arm (arm : String) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("bodyCount", "0"), ("bodyTid", "none"), ("bodySeq", "0"),
    ("lateBodyActionCount", "0"), ("lateBodyTid", "none"),
    ("lateReleaseCount", "0"), ("lateDeliveryAttemptCount", "0"),
    ("finalizerCount", "0"), ("finalizerTid", "none"), ("finalizerSeq", "0"),
    ("finalizerHandoff", "none"),
    ("resumeCount", "0"), ("resumeTid", "none"), ("resumeSeq", "0"),
    ("cleanupRegisterCount", "0"), ("cleanupRegisterTid", "none"),
    ("cleanupRunCount", "0"), ("cleanupRunTid", "none"), ("cleanupSeq", "0"),
    ("ownerActionCount", "0"), ("nonOwnerActionCount", "0"),
    ("bracketChannel", "none"), ("bracketErrorKind", "none"), ("bracketValue", "none"),
    ("resultChannel", "none"), ("resultValue", "none"),
    ("error", "none"), ("errorMessage", ""), ("closed", "none"),
    ("bodyValue", "none"), ("ownerTid", "none"), ("seq", "0")]
  let spawnedGate ← Gate.new
  let parkedGate ← Gate.new
  let isCancel := ma13IsCancel arm
  let parkCell ←
    if isCancel then (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    else LeanIn.Task.Join.resolved ()
  let handleSlot ← Std.Mutex.new (none : Option (LeanIn.Task.Task (Except IO.Error Unit)))
  let scope ← LeanIn.Runtime.Scope.new
  let bracket := ma13BracketTask arm rec parkCell parkedGate
  let testPush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    let _ ← e.pushPinnedRaw 1 (LeanIn.Task.Item.sendable it).val
  let sharedPush := Runtime.sharedPush e
  let lateDelivery ← Runtime.AtomicUInt64.new 0
  let latePush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    let _ ← Runtime.AtomicUInt64.fetchAddRelaxed lateDelivery 1
    sharedPush it
  let coord? ←
    if isCancel then
      some <$> IO.asTask (do
        let _ ← Gate.wait spawnedGate
        let h? ← handleSlot.atomically do pure (← get)
        let some h := h? | throw (IO.userError "ma13: spawned handle was not stored")
        let _ ← Gate.wait parkedGate
        LeanIn.Task.Task.cancel h sharedPush (.error (IO.userError "ma13-cancel-sentinel"))
        let _ ← LeanIn.Task.Join.resolveFirst? parkCell latePush ()
        let _ ← maBump rec "lateReleaseCount" 1
        pure ()) _root_.Task.Priority.dedicated
    else pure none
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let res ← attemptPlace
      (Runtime.Pinned.placeOn 0 .strict
        (ma13Parent pc testPush rec scope handleSlot spawnedGate arm bracket))
    let _ ← ownerTry pc (recordPlaceResult rec res)
    pure ()
  let server ← startRoute e 2 arm handler []
  let _ ← IO.wait server
  match coord? with
  | some c => let _ ← IO.wait c; pure ()
  | none => pure ()
  let lateAttempts ← Runtime.AtomicUInt64.loadAcquire lateDelivery
  rec.put "lateDeliveryAttemptCount" (toString lateAttempts.toNat)
  printActorsArm arm e
  let line ← rowLine rec s!"ma13|arm={arm}" [
    "bodyCount", "bodyTid", "bodySeq", "lateBodyActionCount", "lateBodyTid",
    "lateReleaseCount", "lateDeliveryAttemptCount",
    "finalizerCount", "finalizerTid", "finalizerSeq", "finalizerHandoff",
    "resumeCount", "resumeTid", "resumeSeq",
    "cleanupRegisterCount", "cleanupRegisterTid", "cleanupRunCount",
    "cleanupRunTid", "cleanupSeq", "ownerActionCount", "nonOwnerActionCount",
    "bracketChannel", "bracketErrorKind", "bracketValue",
    "resultChannel", "resultValue", "bodyValue", "error", "errorMessage", "closed"]
  say line
  pure ()

private def runMA13 : IO UInt32 := do
  for arm in ["success", "finFail", "cancel"] do
    runMA13Arm arm
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MA12" :: _ => runMA12
  | "MA13" :: _ => runMA13
  | _ =>
      say "ma|usage=MA12|MA13"
      return 2

end MachineAwaitContract

public def main (args : List String) : IO UInt32 :=
  try
    MachineAwaitContract.main args
  catch err =>
    IO.eprintln s!"machine-await-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
      ;;
    MA14 | MA15 | MA16)
      cat >>"$tmp/MachineAwaitContract.lean" <<'LEAN'
private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256

private def bump (r : Rec) (k : String) (delta : Nat := 1) : IO Nat :=
  r.m.atomically do
    let lst ← get
    let cur := match lst.find? (fun kv => kv.1 == k) with
      | some (_, v) => (v.toNat?).getD 0
      | none        => 0
    let n := cur + delta
    set ((k, toString n) :: lst.filter (fun kv => kv.1 != k))
    return n

private def readNatKey (r : Rec) (k : String) : IO Nat := do
  let v ← r.finding k
  pure ((v.toNat?).getD 0)

private def netTag : LeanIn.Net.Error → String
  | .closed     => "closed"
  | .cancelled  => "cancelled"
  | .deadline   => "deadline"
  | .busy       => "busy"
  | .connect _  => "connect"
  | .dns _      => "dns"
  | .io _       => "io"

private def netDetail : LeanIn.Net.Error → String
  | .io m      => m
  | .connect m => m
  | .dns m     => m
  | _          => ""

private def recordNet (rec : Rec) (pfx : String) (r : Except LeanIn.Net.Error Unit) : IO Unit := do
  match r with
  | .ok () =>
      rec.put (pfx ++ "Class") "ok"
      rec.put (pfx ++ "Kind") "none"
      rec.put (pfx ++ "DetailLen") "0"
  | .error e =>
      rec.put (pfx ++ "Class") "error"
      rec.put (pfx ++ "Kind") (netTag e)
      rec.put (pfx ++ "DetailLen") (toString (netDetail e).toUTF8.size)

private def bumpAction (r : Rec) (ownerKey : String) : IO Unit := do
  let tid := toString (← tidNow)
  let owner ← r.finding "ownerTid"
  if tid == owner then
    let _ ← bump r ownerKey 1
    pure ()
  else
    let _ ← bump r "nonOwnerActionCount" 1
    pure ()

private def maAction (r : Rec) : IO Unit := do
  r.put "resumeTid" (toString (← tidNow))
  let _ ← bump r "resumeCount" 1
  bumpAction r "ownerActionCount"

private def printActorsArm (arm : String) (e : Ex) : IO Unit := do
  let w0 ← actorTid e 0
  let w1 ← actorTid e 1
  let caller ← tidNow
  say s!"ma|actors|arm={arm}|worker0Tid={w0}|worker1Tid={w1}|callerTid={caller}"

private def ownerCtxWith (e : Ex) (cancel : LeanIn.Task.Cancel) : IO LeanIn.Task.Ctx := do
  let shared := Runtime.sharedPush e
  let ownerWake : Nat → LeanIn.Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
    fun n it => Sched.Executor.tryPushPinnedRaw e n it
  let cap := Sched.Executor.ownerStop e (Sched.Executor.workerId e 0)
  pure (LeanIn.Task.Ctx.at cancel (fun _ it => shared it) shared ownerWake
    (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 0 none (some cap)
    (Runtime.ownerIdentities e))

private def foreignCtxWith (e2 : Ex) (worker : Nat) (cancel : LeanIn.Task.Cancel) :
    IO LeanIn.Task.Ctx := do
  let shared2 := Runtime.sharedPush e2
  let wake2 : Nat → LeanIn.Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
    fun n it => Sched.Executor.tryPushPinnedRaw e2 n it
  pure (LeanIn.Task.Ctx.at cancel (fun _ it => shared2 it) shared2 wake2
    (Sched.Executor.ownerToken e2) ({} : LeanIn.Task.Local) worker none
    (some (Sched.Executor.ownerStop e2 (Sched.Executor.workerId e2 worker)))
    (Runtime.ownerIdentities e2))

private def ownerFence (e : Ex) : IO Event := do
  let ev ← Event.new
  let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Event.signal ev)
  match ← Sched.Executor.tryPushPinnedRaw e 0 item with
  | .accepted => pure ev
  | .refused => throw (IO.userError "MA14-MA16: owner-lane fence push was refused")

private def parkHandler (e : Ex) (rec : Rec) (entered : Event)
    (pcSlot : Std.Mutex (Option Runtime.PinnedConn))
    (resumeSlot : Std.Mutex (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))) :
    Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
    rec.put "ownerTid" (toString (← actorTid e 0))
    pcSlot.atomically do set (some pc : Option Runtime.PinnedConn)
    resumeSlot.atomically do set (some (resume : Runtime.PinnedConn.LeafResult Unit → IO Unit))
    Event.signal entered)
  pure ()

private def takePc (pcSlot : Std.Mutex (Option Runtime.PinnedConn)) : IO Runtime.PinnedConn := do
  let some pc ← pcSlot.atomically do pure (← get)
    | throw (IO.userError "MA14-MA16: the connection slot was not recorded")
  pure pc

private def releaseHandler
    (resumeSlot : Std.Mutex (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))) : IO Unit := do
  match ← resumeSlot.atomically do pure (← get) with
  | some resume => resume (.value ())
  | none => throw (IO.userError "MA14-MA16: the handler resume slot was not recorded")

private def directCallback (rec : Rec) (pfx : String) (ev : Event)
    (r : Except LeanIn.Net.Error Unit) (_ : LeanIn.Task.Ctx) : IO Unit := do
  rec.put (pfx ++ "ResumeTid") (toString (← tidNow))
  let _ ← bump rec (pfx ++ "Count") 1
  recordNet rec pfx r
  Event.signal ev

private def bigPayload : ByteArray :=
  ByteArray.mk (Array.replicate (8 * 1024 * 1024) (0x5A : UInt8))

private def bigChunks : Array ByteArray :=
  let chunk : ByteArray := ByteArray.mk (Array.replicate (1024 * 1024) (0x5A : UInt8))
  Array.replicate 16 chunk

async def ma14Machine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec) : String := do
  let r1 : Except LeanIn.Net.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.sendAsync c "ma14-one\n".toUTF8))
  (do
    maAction rec
    recordNet rec "sendOne" r1)
  let r2 : Except LeanIn.Net.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.sendAsync c "ma14-two\n".toUTF8))
  (do
    maAction rec
    recordNet rec "sendTwo" r2)
  let r3 : Except LeanIn.Net.Error Unit :=
    await (LeanIn.Async.awaitOp push
      (LeanIn.Runtime.PinnedConn.sendAllAsync c #["ma14-a\n".toUTF8, "ma14-b\n".toUTF8, "ma14-c\n".toUTF8]))
  (do
    maAction rec
    recordNet rec "sendAll" r3)
  let r4 : Except LeanIn.Net.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.sendAsync c ByteArray.empty))
  (do
    maAction rec
    recordNet rec "emptySend" r4)
  let r5 : Except LeanIn.Net.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.sendAllAsync c #[]))
  (do
    maAction rec
    recordNet rec "emptyAll" r5)
  let r6 : Except LeanIn.Net.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.sendAsync c "ma14-after-empty\n".toUTF8))
  (do
    maAction rec
    recordNet rec "afterEmpty" r6)
  let out : String := "ma14-compiled-value"
  (do rec.put "bodyValue" out)
  return out

async def ma16StopMachine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec)
    (big : ByteArray) (nearSend : Event) : String := do
  (do Event.signal nearSend)
  let r : Except LeanIn.Net.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.sendAsync c big))
  let out : String := "ma16-stop-value"
  (do
    rec.put "bodyResumeTid" (toString (← tidNow))
    let _ ← bump rec "bodyResumeCount" 1
    recordNet rec "body" r)
  return out

private def runMA14Compiled : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"), ("resumeTid", "none"), ("resumeCount", "0"),
    ("ownerActionCount", "0"), ("nonOwnerActionCount", "0"),
    ("sendOneClass", "none"), ("sendOneKind", "none"), ("sendOneDetailLen", "0"),
    ("sendTwoClass", "none"), ("sendTwoKind", "none"), ("sendTwoDetailLen", "0"),
    ("sendAllClass", "none"), ("sendAllKind", "none"), ("sendAllDetailLen", "0"),
    ("emptySendClass", "none"), ("emptySendKind", "none"), ("emptySendDetailLen", "0"),
    ("emptyAllClass", "none"), ("emptyAllKind", "none"), ("emptyAllDetailLen", "0"),
    ("afterEmptyClass", "none"), ("afterEmptyKind", "none"), ("afterEmptyDetailLen", "0"),
    ("resultChannel", "none"), ("resultValue", "none"), ("bodyValue", "none"),
    ("error", "none"), ("errorMessage", ""), ("closed", "none")]
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let res ← (Runtime.PinnedConn.route pc).run
      (fun pc' => ma14Machine pc' (Runtime.sharedPush e) rec)
    let _ ← ownerTry pc (do
      match res with
      | .error err =>
          rec.put "error" (errorKind err)
          rec.put "resultChannel" "thrown"
          rec.put "errorMessage" (errorText err)
      | .ok v =>
          rec.put "error" "none"
          rec.put "resultChannel" "ok"
          rec.put "resultValue" v)
    pure ()
  let server ← startRoute e 2 "compiled" handler []
  let _ ← IO.wait server
  printActorsArm "compiled" e
  let line ← rowLine rec "ma14|arm=compiled" [
    "ownerTid", "resumeTid", "resumeCount", "ownerActionCount", "nonOwnerActionCount",
    "sendOneClass", "sendOneKind", "sendOneDetailLen",
    "sendTwoClass", "sendTwoKind", "sendTwoDetailLen",
    "sendAllClass", "sendAllKind", "sendAllDetailLen",
    "emptySendClass", "emptySendKind", "emptySendDetailLen",
    "emptyAllClass", "emptyAllKind", "emptyAllDetailLen",
    "afterEmptyClass", "afterEmptyKind", "afterEmptyDetailLen",
    "resultChannel", "resultValue", "bodyValue", "error", "errorMessage", "closed"]
  say line
  pure ()

private def runMA14Direct : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"),
    ("directSendResumeTid", "none"), ("directSendCount", "0"),
    ("directSendClass", "none"), ("directSendKind", "none"), ("directSendDetailLen", "0"),
    ("directAllResumeTid", "none"), ("directAllCount", "0"),
    ("directAllClass", "none"), ("directAllKind", "none"), ("directAllDetailLen", "0")]
  let entered ← Event.new
  let pcSlot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let resumeSlot ← Std.Mutex.new
    (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let server ← startRoute e 2 "direct" (parkHandler e rec entered pcSlot resumeSlot) []
  let _ ← Event.wait entered
  let pc ← takePc pcSlot
  let token ← LeanIn.Task.Cancel.new
  let ctx ← ownerCtxWith e token
  let doneSend ← Event.new
  let doneAll ← Event.new
  (Runtime.PinnedConn.sendAsync pc "ma14-direct-one\n".toUTF8).step
    (directCallback rec "directSend" doneSend) ctx
  (Runtime.PinnedConn.sendAllAsync pc
      #["ma14-direct-a\n".toUTF8, "ma14-direct-b\n".toUTF8]).step
    (directCallback rec "directAll" doneAll) ctx
  let _ ← Event.wait doneSend
  let _ ← Event.wait doneAll
  releaseHandler resumeSlot
  let _ ← IO.wait server
  printActorsArm "direct" e
  let line ← rowLine rec "ma14|arm=direct" [
    "ownerTid",
    "directSendResumeTid", "directSendCount", "directSendClass", "directSendKind",
    "directSendDetailLen", "directAllResumeTid", "directAllCount",
    "directAllClass", "directAllKind", "directAllDetailLen"]
  say line
  pure ()

private def runMA14Control : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"), ("controlTid", "none"), ("controlCount", "0")]
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do
      rec.put "ownerTid" (← actorTid e 0)
      rec.put "controlTid" (toString (← tidNow))
      let _ ← bump rec "controlCount" 1)
    let _ ← Runtime.PinnedConn.send pc "ma14-control-send\n".toUTF8
    let _ ← Runtime.PinnedConn.sendAll pc
      #["ma14-control-a\n".toUTF8, "ma14-control-b\n".toUTF8]
    pure ()
  let server ← startRoute e 2 "control" handler []
  let _ ← IO.wait server
  printActorsArm "control" e
  let line ← rowLine rec "ma14|arm=control" ["ownerTid", "controlTid", "controlCount"]
  say line
  pure ()

private def runMA14 : IO UInt32 := do
  runMA14Compiled
  runMA14Direct
  runMA14Control
  return 0

private def runMA15Refuse : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"),
    ("absentSendResumeTid", "none"), ("absentSendCount", "0"),
    ("absentSendClass", "none"), ("absentSendKind", "none"), ("absentSendDetailLen", "0"),
    ("absentAllResumeTid", "none"), ("absentAllCount", "0"),
    ("absentAllClass", "none"), ("absentAllKind", "none"), ("absentAllDetailLen", "0"),
    ("foreignSendResumeTid", "none"), ("foreignSendCount", "0"),
    ("foreignSendClass", "none"), ("foreignSendKind", "none"), ("foreignSendDetailLen", "0"),
    ("foreignAllResumeTid", "none"), ("foreignAllCount", "0"),
    ("foreignAllClass", "none"), ("foreignAllKind", "none"), ("foreignAllDetailLen", "0"),
    ("refuseControlResumeTid", "none"), ("refuseControlCount", "0"),
    ("refuseControlClass", "none"), ("refuseControlKind", "none"),
    ("refuseControlDetailLen", "0")]
  let entered ← Event.new
  let pcSlot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let resumeSlot ← Std.Mutex.new
    (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let server ← startRoute e 2 "refuse" (parkHandler e rec entered pcSlot resumeSlot) []
  let _ ← Event.wait entered
  let pc ← takePc pcSlot
  let tokenA ← LeanIn.Task.Cancel.new
  let ctxA := LeanIn.Task.Ctx.unbound tokenA (Runtime.sharedPush e)
  let evAS ← Event.new
  (Runtime.PinnedConn.sendAsync pc "ma15-refused-absent\n".toUTF8).step
    (directCallback rec "absentSend" evAS) ctxA
  let _ ← Event.wait evAS
  let evAA ← Event.new
  (Runtime.PinnedConn.sendAllAsync pc #["ma15-refused-absent-all\n".toUTF8]).step
    (directCallback rec "absentAll" evAA) ctxA
  let _ ← Event.wait evAA
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let tokenF ← LeanIn.Task.Cancel.new
  let ctxF ← foreignCtxWith e2 1 tokenF
  let evFS ← Event.new
  (Runtime.PinnedConn.sendAsync pc "ma15-refused-foreign\n".toUTF8).step
    (directCallback rec "foreignSend" evFS) ctxF
  let _ ← Event.wait evFS
  let evFA ← Event.new
  (Runtime.PinnedConn.sendAllAsync pc #["ma15-refused-foreign-all\n".toUTF8]).step
    (directCallback rec "foreignAll" evFA) ctxF
  let _ ← Event.wait evFA
  let tokenL ← LeanIn.Task.Cancel.new
  let ctxL ← ownerCtxWith e tokenL
  let evLC ← Event.new
  (Runtime.PinnedConn.sendAsync pc "ma15-refuse-control\n".toUTF8).step
    (directCallback rec "refuseControl" evLC) ctxL
  let _ ← Event.wait evLC
  releaseHandler resumeSlot
  let _ ← IO.wait server
  printActorsArm "refuse" e
  let line ← rowLine rec "ma15|arm=refuse" [
    "ownerTid",
    "absentSendResumeTid", "absentSendCount", "absentSendClass", "absentSendKind",
    "absentSendDetailLen", "absentAllResumeTid", "absentAllCount", "absentAllClass",
    "absentAllKind", "absentAllDetailLen", "foreignSendResumeTid",
    "foreignSendCount", "foreignSendClass", "foreignSendKind", "foreignSendDetailLen",
    "foreignAllResumeTid", "foreignAllCount", "foreignAllClass", "foreignAllKind",
    "foreignAllDetailLen", "refuseControlResumeTid", "refuseControlCount",
    "refuseControlClass", "refuseControlKind", "refuseControlDetailLen"]
  say line
  pure ()

private def runMA15Stopped : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"), ("routeSettledCount", "0"),
    ("stoppedSendResumeTid", "none"), ("stoppedSendCount", "0"),
    ("stoppedSendClass", "none"), ("stoppedSendKind", "none"), ("stoppedSendDetailLen", "0"),
    ("stoppedAllResumeTid", "none"), ("stoppedAllCount", "0"),
    ("stoppedAllClass", "none"), ("stoppedAllKind", "none"), ("stoppedAllDetailLen", "0")]
  let entered ← Event.new
  let pcSlot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let resumeSlot ← Std.Mutex.new
    (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let server ← startRoute e 2 "stopped" (parkHandler e rec entered pcSlot resumeSlot) []
  let _ ← Event.wait entered
  let pc ← takePc pcSlot
  let tokenS ← LeanIn.Task.Cancel.new
  let ctxS ← ownerCtxWith e tokenS
  let tokenA ← LeanIn.Task.Cancel.new
  let ctxA ← ownerCtxWith e tokenA
  Sched.Executor.stop e
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  let evS ← Event.new
  (Runtime.PinnedConn.sendAsync pc "ma15-stopped\n".toUTF8).step
    (directCallback rec "stoppedSend" evS) ctxS
  let _ ← Event.wait evS
  let evA ← Event.new
  (Runtime.PinnedConn.sendAllAsync pc #["ma15-stopped-all\n".toUTF8]).step
    (directCallback rec "stoppedAll" evA) ctxA
  let _ ← Event.wait evA
  printActorsArm "stopped" e
  let line ← rowLine rec "ma15|arm=stopped" [
    "ownerTid", "routeSettledCount",
    "stoppedSendResumeTid", "stoppedSendCount", "stoppedSendClass",
    "stoppedSendKind", "stoppedSendDetailLen", "stoppedAllResumeTid",
    "stoppedAllCount", "stoppedAllClass", "stoppedAllKind", "stoppedAllDetailLen"]
  say line
  pure ()

private def runMA15Close : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"), ("routeSettledCount", "0"),
    ("afterCloseSendResumeTid", "none"), ("afterCloseSendCount", "0"),
    ("afterCloseSendClass", "none"), ("afterCloseSendKind", "none"),
    ("afterCloseSendDetailLen", "0"),
    ("afterCloseAllResumeTid", "none"), ("afterCloseAllCount", "0"),
    ("afterCloseAllClass", "none"), ("afterCloseAllKind", "none"),
    ("afterCloseAllDetailLen", "0")]
  let closedEv ← Event.new
  let pcSlot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let resumeSlot ← Std.Mutex.new
    (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do
      rec.put "ownerTid" (toString (← actorTid e 0))
      pcSlot.atomically do set (some pc : Option Runtime.PinnedConn))
    let _ ← Runtime.PinnedConn.close pc
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      resumeSlot.atomically do
        set (some (resume : Runtime.PinnedConn.LeafResult Unit → IO Unit))
      Event.signal closedEv)
    pure ()
  let server ← startRoute e 2 "close" handler []
  let _ ← Event.wait closedEv
  let pc ← takePc pcSlot
  let tokenS ← LeanIn.Task.Cancel.new
  let ctxS ← ownerCtxWith e tokenS
  let tokenA ← LeanIn.Task.Cancel.new
  let ctxA ← ownerCtxWith e tokenA
  let evS ← Event.new
  (Runtime.PinnedConn.sendAsync pc "ma15-after-close\n".toUTF8).step
    (directCallback rec "afterCloseSend" evS) ctxS
  let _ ← Event.wait evS
  let evA ← Event.new
  (Runtime.PinnedConn.sendAllAsync pc #["ma15-after-close-all\n".toUTF8]).step
    (directCallback rec "afterCloseAll" evA) ctxA
  let _ ← Event.wait evA
  releaseHandler resumeSlot
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  printActorsArm "close" e
  let line ← rowLine rec "ma15|arm=close" [
    "ownerTid", "routeSettledCount",
    "afterCloseSendResumeTid", "afterCloseSendCount", "afterCloseSendClass",
    "afterCloseSendKind", "afterCloseSendDetailLen", "afterCloseAllResumeTid",
    "afterCloseAllCount", "afterCloseAllClass", "afterCloseAllKind",
    "afterCloseAllDetailLen"]
  say line
  pure ()

private def runMA15ParkedClose : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"), ("parkedBeforeStop", "0"), ("routeSettledCount", "0"),
    ("closedResumeTid", "none"), ("closedCount", "0"),
    ("closedClass", "none"), ("closedKind", "none"), ("closedDetailLen", "0"),
    ("afterLateCount", "0")]
  let entered ← Event.new
  let pcSlot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let resumeSlot ← Std.Mutex.new
    (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let server ← startRoute e 2 "parkedclose"
    (parkHandler e rec entered pcSlot resumeSlot) []
  let _ ← Event.wait entered
  let pc ← takePc pcSlot
  let token ← LeanIn.Task.Cancel.new
  let ctx ← ownerCtxWith e token
  let doneEv ← Event.new
  (Runtime.PinnedConn.sendAsync pc bigPayload).step
    (directCallback rec "closed" doneEv) ctx
  let fenceEv ← ownerFence e
  let _ ← Event.wait fenceEv
  rec.put "parkedBeforeStop" (toString (← readNatKey rec "closedCount"))
  Sched.Executor.stop e
  let _ ← Event.wait doneEv
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  rec.put "afterLateCount" (toString (← readNatKey rec "closedCount"))
  say "ma|drainparkedclose=ready"
  printActorsArm "parkedclose" e
  let line ← rowLine rec "ma15|arm=parkedclose" [
    "ownerTid", "parkedBeforeStop", "routeSettledCount", "closedResumeTid",
    "closedCount", "closedClass", "closedKind", "closedDetailLen", "afterLateCount"]
  say line
  pure ()

private def runMA15 : IO UInt32 := do
  runMA15Refuse
  runMA15Stopped
  runMA15Close
  runMA15ParkedClose
  return 0

private def runMA16CancelArm (arm : String) (useAll : Bool) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"), ("parkedBeforeCancel", "0"), ("routeSettledCount", "0"),
    ("cancelResumeTid", "none"), ("cancelCount", "0"),
    ("cancelClass", "none"), ("cancelKind", "none"), ("cancelDetailLen", "0"),
    ("afterLateCount", "0")]
  let entered ← Event.new
  let pcSlot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let resumeSlot ← Std.Mutex.new
    (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let server ← startRoute e 2 arm (parkHandler e rec entered pcSlot resumeSlot) []
  let _ ← Event.wait entered
  let pc ← takePc pcSlot
  let token ← LeanIn.Task.Cancel.new
  let ctx ← ownerCtxWith e token
  let doneEv ← Event.new
  if useAll then
    (Runtime.PinnedConn.sendAllAsync pc bigChunks).step
      (directCallback rec "cancel" doneEv) ctx
  else
    (Runtime.PinnedConn.sendAsync pc bigPayload).step
      (directCallback rec "cancel" doneEv) ctx
  let fenceEv ← ownerFence e
  let _ ← Event.wait fenceEv
  rec.put "parkedBeforeCancel" (toString (← readNatKey rec "cancelCount"))
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let task : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk cell token
  LeanIn.Task.Task.cancel task (Runtime.sharedPush e) ()
  let _ ← Event.wait doneEv
  say s!"ma|drain{arm}=ready"
  releaseHandler resumeSlot
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  rec.put "afterLateCount" (toString (← readNatKey rec "cancelCount"))
  printActorsArm arm e
  let line ← rowLine rec s!"ma16|arm={arm}" [
    "ownerTid", "parkedBeforeCancel", "routeSettledCount", "cancelResumeTid",
    "cancelCount", "cancelClass", "cancelKind", "cancelDetailLen", "afterLateCount"]
  say line
  pure ()

private def runMA16CompiledStop : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"), ("parkedBeforeStop", "0"),
    ("bodyResumeTid", "none"), ("bodyResumeCount", "0"),
    ("bodyClass", "none"), ("bodyKind", "none"), ("bodyDetailLen", "0"),
    ("abortTid", "none"), ("abortCount", "0"), ("abortReasonKind", "none"),
    ("abortReasonMatchesClosed", "none"),
    ("handlerClosedCount", "0"), ("handlerClosedKind", "none"),
    ("routeSettledCount", "0"), ("resultChannel", "none"), ("resultValue", "none"),
    ("routeOuterMatchesClosed", "none"),
    ("bodyValue", "none"), ("error", "none"), ("errorMessage", ""), ("closed", "none")]
  let nearSend ← Event.new
  let parkedFence ← Event.new
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "ownerTid" (← actorTid e 0))
    let route := Runtime.PinnedConn.route pc
    let closedText := errorText route.closedError
    let abortCb : LeanIn.Async.AbortDestination := fun reason => do
      rec.put "abortTid" (toString (← tidNow))
      rec.put "abortReasonKind" (errorKind reason)
      rec.put "abortReasonMatchesClosed"
        (if errorText reason == closedText then "yes" else "no")
      let _ ← bump rec "abortCount" 1
    let routeVal ← route.run
      (fun pc' => ⟨fun k ctx =>
        ma16StopMachine.runWithAbort pc' ({} : LeanIn.Task.Local) (Runtime.sharedPush e) rec bigPayload nearSend
          ({ done := fun v => k (.ok v) ctx,
             fail := fun err => k (.error err) ctx } :
            LeanIn.Async.CompletionOf IO.Error String)
          abortCb⟩)
    let _ ← ownerTry pc (do
      match routeVal with
      | .ok v =>
          rec.put "resultChannel" "ok"
          rec.put "resultValue" v
          rec.put "error" "none"
          rec.put "closed" "none"
      | .error err =>
          rec.put "resultChannel" "error"
          rec.put "error" (errorKind err)
          rec.put "errorMessage" (errorText err)
          rec.put "closed" "yes"
          rec.put "routeOuterMatchesClosed"
            (if errorText err == closedText then "yes" else "no")
          rec.put "handlerClosedKind" (errorKind err)
          let _ ← bump rec "handlerClosedCount" 1)
    pure ()
  let server ← startRoute e 2 "compiledStop" handler []
  let _ ← Event.wait nearSend
  let fence : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Event.signal parkedFence)
  let _ ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable fence).val
  let _ ← Event.wait parkedFence
  rec.put "parkedBeforeStop" (toString (← readNatKey rec "bodyResumeCount"))
  Sched.Executor.stop e
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  say "ma|draincompiledStop=ready"
  printActorsArm "compiledStop" e
  let line ← rowLine rec "ma16|arm=compiledStop" [
    "ownerTid", "parkedBeforeStop",
    "bodyResumeTid", "bodyResumeCount", "bodyClass", "bodyKind", "bodyDetailLen",
    "abortTid", "abortCount", "abortReasonKind", "abortReasonMatchesClosed",
    "handlerClosedCount", "handlerClosedKind", "routeSettledCount",
    "resultChannel", "resultValue", "routeOuterMatchesClosed",
    "bodyValue", "error", "errorMessage", "closed"]
  say line
  pure ()

private def runMA16DirectClose : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let rec ← Rec.new [
    ("ownerTid", "none"), ("parkedBeforeStop", "0"), ("routeSettledCount", "0"),
    ("closedResumeTid", "none"), ("closedCount", "0"),
    ("closedClass", "none"), ("closedKind", "none"), ("closedDetailLen", "0"),
    ("afterLateCount", "0")]
  let entered ← Event.new
  let pcSlot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let resumeSlot ← Std.Mutex.new
    (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let server ← startRoute e 2 "directClose"
    (parkHandler e rec entered pcSlot resumeSlot) []
  let _ ← Event.wait entered
  let pc ← takePc pcSlot
  let token ← LeanIn.Task.Cancel.new
  let ctx ← ownerCtxWith e token
  let doneEv ← Event.new
  (Runtime.PinnedConn.sendAsync pc bigPayload).step
    (directCallback rec "closed" doneEv) ctx
  let fenceEv ← ownerFence e
  let _ ← Event.wait fenceEv
  rec.put "parkedBeforeStop" (toString (← readNatKey rec "closedCount"))
  Sched.Executor.stop e
  let _ ← Event.wait doneEv
  let _ ← IO.wait server
  let _ ← bump rec "routeSettledCount" 1
  rec.put "afterLateCount" (toString (← readNatKey rec "closedCount"))
  say "ma|draindirectClose=ready"
  printActorsArm "directClose" e
  let line ← rowLine rec "ma16|arm=directClose" [
    "ownerTid", "parkedBeforeStop", "routeSettledCount", "closedResumeTid",
    "closedCount", "closedClass", "closedKind", "closedDetailLen", "afterLateCount"]
  say line
  pure ()

private def runMA16 : IO UInt32 := do
  runMA16CancelArm "cancelSend" false
  runMA16CancelArm "cancelAll" true
  runMA16CompiledStop
  runMA16DirectClose
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MA14" :: _ => runMA14
  | "MA15" :: _ => runMA15
  | "MA16" :: _ => runMA16
  | _ =>
      say "ma|usage=MA14|MA15|MA16"
      return 2

end MachineAwaitContract

public def main (args : List String) : IO UInt32 :=
  try
    MachineAwaitContract.main args
  catch err =>
    IO.eprintln s!"machine-await-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
      ;;
  esac
}

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  helper_source
  bounded_build lake env lean --stdin -c "$tmp/MachineAwaitContract.c" \
    <"$tmp/MachineAwaitContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/MachineAwaitContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/machineAwait" "$tmp/MachineAwaitContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/machineAwait" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/machineAwait"
}

wait_for_line() {
  local file="$1" pattern="$2" pid="$3" attempt
  for attempt in $(seq 1 1200); do
    if grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

client_run() {
  local port="$1" mode="$2" out="$3"
  if ! timeout "$((watchdog + 60))" python3 "$tmp/client.py" "$port" "$mode" >"$out" 2>&1; then
    setup_error "the loopback client did not run" "$(tail -n 20 "$out")"
  fi
}

start_client() {
  local port="$1" mode="$2" out="$3" extra="${4:-}"
  if [ -n "$extra" ]; then
    timeout "$((watchdog + 60))" python3 "$tmp/client.py" "$port" "$mode" "$extra" >"$out" 2>&1 &
  else
    timeout "$((watchdog + 60))" python3 "$tmp/client.py" "$port" "$mode" >"$out" 2>&1 &
  fi
  client_pids+=("$!")
}

wait_client() {
  local pid="$1" out="$2" rc
  wait "$pid"
  rc=$?
  [ "$rc" -eq 0 ] || setup_error "the loopback client did not run" "$(tail -n 20 "$out")"
}

start_scenario() {
  local name="$1" log="$2"
  : >"$log"
  timeout "$watchdog" "$driver" "$name" >"$log" 2>&1 &
  helper_pid=$!
}

ready_port() {
  local log="$1" tag="$2" wrc port
  wait_for_line "$log" "^ma\|ready${tag}=127\.0\.0\.1:[0-9]+$" "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address for route $tag" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address for route $tag" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n "s/^ma|ready${tag}=127\\.0\\.0\\.1:\\([0-9][0-9]*\\)\$/\\1/p" "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address for route $tag could not be read" "$(tail -n 20 "$log")"
  printf '%s' "$port"
}

finish_scenario() {
  local log="$1" rc
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
}

one_row() {
  local file="$1" pattern="$2" what="$3" count line
  count="$(grep -Ec "$pattern" "$file" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$what: expected exactly one record (found $count)" "output: $(tail -n 30 "$file")"
  line="$(grep -E "$pattern" "$file" | head -1)"
  printf '%s' "$line"
}

require_nat() {
  local line="$1" name="$2"
  shift 2
  local key
  for key in "$@"; do
    is_nat "$(field "$line" "$key")" ||
      setup_error "$name: field '$key' is not a decimal observation" "record: $line"
  done
}

require_group_ok() {
  local log="$1" tag="$2" n
  n="$(grep -c "^ma|group${tag}=ok\$" "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "route $tag did not report one clean completion (found $n)" \
      "$(grep "^ma|group${tag}=" "$log" || true)" "$(tail -n 20 "$log")"
}

actors_row_ma1() {
  local line
  line="$(one_row "$1" '^ma\|actors\|worker0Tid=' 'the actors record')"
  require_nat "$line" "the actors record" worker0Tid worker1Tid callerTid
  printf '%s' "$line"
}

actors_row_ma2() {
  local line
  line="$(one_row "$1" '^ma\|actors\|e0Worker0Tid=' 'the actors record')"
  require_nat "$line" "the actors record" e0Worker0Tid e1Worker0Tid callerTid
  printf '%s' "$line"
}

check_actors_distinct_ma1() {
  local actors="$1"
  [ "$(field "$actors" worker0Tid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "the two workers recorded one thread id; the scenario was not staged" "actors: $actors"
  [ "$(field "$actors" callerTid)" != "$(field "$actors" worker0Tid)" ] &&
    [ "$(field "$actors" callerTid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "the caller thread is a carrier thread; the off-carrier caller was not staged" \
      "actors: $actors"
}

check_actors_distinct_ma2() {
  local actors="$1"
  [ "$(field "$actors" e0Worker0Tid)" != "$(field "$actors" e1Worker0Tid)" ] ||
    setup_error "the two executors recorded one worker-0 thread id; the scenario was not staged" \
      "actors: $actors"
  [ "$(field "$actors" callerTid)" != "$(field "$actors" e0Worker0Tid)" ] &&
    [ "$(field "$actors" callerTid)" != "$(field "$actors" e1Worker0Tid)" ] ||
    setup_error "the caller thread is a carrier thread; the off-carrier caller was not staged" \
      "actors: $actors"
}

# ma1_core <record> <actors> — the scenario's own relational assertions; exits 1 at a failed Then, 2 at a
# malformed observation. Called directly for the selected run and in a subshell on near-miss mutants.
ma1_core() {
  local line="$1" actors="$2" body_runs body_value
  require_nat "$line" "MA1's record" bodyRuns
  body_runs="$(field "$line" bodyRuns)"
  [ "$body_runs" = "1" ] ||
    assertion_failed "the body ran $body_runs time(s), not exactly once" "record: $line"
  [ "$(field "$line" bodyTid)" = "$(field "$actors" worker0Tid)" ] ||
    assertion_failed "the body's first step did not run on worker 0's carrier thread" \
      "bodyTid=$(field "$line" bodyTid)" "worker0Tid=$(field "$actors" worker0Tid)" "record: $line"
  [ "$(field "$line" firingLane)" = "some" ] ||
    assertion_failed "the body's firing lane was not present" \
      "firingLane=$(field "$line" firingLane)" "record: $line"
  [ "$(field "$line" firingTokenPresent)" = "yes" ] ||
    assertion_failed "the body's firing context carried no executor token" \
      "firingTokenPresent=$(field "$line" firingTokenPresent)" "record: $line"
  [ "$(field "$line" firingWorker)" = "0" ] ||
    assertion_failed "the body's firing lane worker did not equal worker 0's index" \
      "firingWorker=$(field "$line" firingWorker)" "worker0Tid=$(field "$actors" worker0Tid)" \
      "record: $line"
  [ "$(field "$line" boundLane)" = "some" ] ||
    assertion_failed "the bound route context carried no current owner lane" \
      "boundLane=$(field "$line" boundLane)" "record: $line"
  [ "$(field "$line" boundLaneWorker)" = "$(field "$line" firingWorker)" ] ||
    assertion_failed "the bound lane worker did not equal the firing lane worker" \
      "boundLaneWorker=$(field "$line" boundLaneWorker)" \
      "firingWorker=$(field "$line" firingWorker)" "record: $line"
  [ "$(field "$line" boundLaneTokenSame)" = "yes" ] ||
    assertion_failed "the bound lane token did not equal the firing context's executor token" \
      "boundLaneTokenSame=$(field "$line" boundLaneTokenSame)" "record: $line"
  [ "$(field "$line" boundWorker)" = "$(field "$line" firingWorker)" ] ||
    assertion_failed "the bound operation context worker did not equal the firing lane worker" \
      "boundWorker=$(field "$line" boundWorker)" "firingWorker=$(field "$line" firingWorker)" \
      "record: $line"
  [ "$(field "$line" boundWorkerKnown)" = "true" ] ||
    assertion_failed "the bound operation context did not claim a known worker" \
      "boundWorkerKnown=$(field "$line" boundWorkerKnown)" "record: $line"
  [ "$(field "$line" boundTokenMatches)" = "yes" ] ||
    assertion_failed "the bound operation context token did not match the firing context token" \
      "boundTokenMatches=$(field "$line" boundTokenMatches)" "record: $line"
  [ "$(field "$line" boundWake)" = "yes" ] ||
    assertion_failed "the bound operation context carried no owner-wake route" \
      "boundWake=$(field "$line" boundWake)" "record: $line"
  [ "$(field "$line" boundStop)" = "yes" ] ||
    assertion_failed "the bound operation context carried no owner stop capability" \
      "boundStop=$(field "$line" boundStop)" "record: $line"
  [ "$(field "$line" boundMatch)" = "some-true" ] ||
    assertion_failed "the bound operation context did not match its own owner stop on the owner lane" \
      "boundMatch=$(field "$line" boundMatch)" "record: $line"
  [ "$(field "$line" unboundLane)" = "none" ] ||
    assertion_failed "the unbound contrast already carried a current owner lane" \
      "unboundLane=$(field "$line" unboundLane)" "record: $line"
  [ "$(field "$line" unboundStop)" = "none" ] ||
    assertion_failed "the unbound contrast already carried an owner stop capability" \
      "unboundStop=$(field "$line" unboundStop)" "record: $line"
  [ "$(field "$line" stopRegister)" = "some" ] ||
    assertion_failed "the route's stop verb did not register a closed item" \
      "stopRegister=$(field "$line" stopRegister)" "record: $line"
  [ "$(field "$line" stopCancel)" = "ok" ] ||
    assertion_failed "the route's stop retirement did not report ok" \
      "stopCancel=$(field "$line" stopCancel)" "record: $line"
  [ "$(field "$line" closedErrorKind)" = "userError" ] ||
    assertion_failed "the route's closed error was not a typed userError" \
      "closedErrorKind=$(field "$line" closedErrorKind)" "record: $line"
  [ "$(field "$line" resultChannel)" = "ok" ] ||
    assertion_failed "the route's value channel arrived as '$(field "$line" resultChannel)', not ok" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the body recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" resultValue)" = "$body_value" ] ||
    assertion_failed "the body's value did not cross unchanged" \
      "resultValue=$(field "$line" resultValue)" "bodyValue=$body_value" "record: $line"
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "the route run recorded an outer error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  [ "$(field "$line" closed)" = "none" ] ||
    assertion_failed "the route reported a closed settlement" \
      "closed=$(field "$line" closed)" "record: $line"
  [ "$(field "$line" resumeTid)" = "$(field "$actors" worker0Tid)" ] ||
    assertion_failed "the handler's continuation did not run on the connection owner thread" \
      "resumeTid=$(field "$line" resumeTid)" "worker0Tid=$(field "$actors" worker0Tid)" \
      "record: $line"
  return 0
}

expect_ma1_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma1_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA1 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma1_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|bodyTid=[^|]*/|bodyTid=999999/')"
  expect_ma1_rejected "$mutant" "$actors" "bodyTid"
  mutant="$(printf '%s' "$line" | sed 's/|boundStop=[^|]*/|boundStop=no/')"
  expect_ma1_rejected "$mutant" "$actors" "boundStop"
  mutant="$(printf '%s' "$line" | sed 's/|boundMatch=[^|]*/|boundMatch=some-false/')"
  expect_ma1_rejected "$mutant" "$actors" "boundMatch"
  mutant="$(printf '%s' "$line" | sed 's/|unboundLane=[^|]*/|unboundLane=some/')"
  expect_ma1_rejected "$mutant" "$actors" "unboundLane"
  mutant="$(printf '%s' "$line" | sed 's/|stopCancel=[^|]*/|stopCancel=error/')"
  expect_ma1_rejected "$mutant" "$actors" "stopCancel"
  mutant="$(printf '%s' "$line" | sed 's/|resultChannel=[^|]*/|resultChannel=exceptValue/')"
  expect_ma1_rejected "$mutant" "$actors" "resultChannel"
  mutant="$(printf '%s' "$line" | sed 's/|closed=[^|]*/|closed=yes/')"
  expect_ma1_rejected "$mutant" "$actors" "closed"
}

check_ma1() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma1\|' "MA1's record")"
  actors="$(actors_row_ma1 "$log")"
  ma1_self_controls "$line" "$actors"
  ma1_core "$line" "$actors"
  printf 'machine-await-contract|MA1|bodyTid=%s|firingWorker=%s|boundMatch=%s|stopCancel=%s|resultValue=%s|resumeTid=%s\n' \
    "$(field "$line" bodyTid)" "$(field "$line" firingWorker)" "$(field "$line" boundMatch)" \
    "$(field "$line" stopCancel)" "$(field "$line" resultValue)" "$(field "$line" resumeTid)"
}

# ma2_core <record> <actors> — the scenario's own relational assertions; exits 1 at a failed Then, 2 at a
# malformed observation. Called directly for the selected run and in a subshell on near-miss mutants.
ma2_core() {
  local line="$1" actors="$2" control_body_value
  require_nat "$line" "MA2's record" foreignBodyRuns controlBodyRuns
  [ "$(field "$line" foreignChannel)" = "thrown" ] ||
    assertion_failed "the foreign route run arrived as '$(field "$line" foreignChannel)', not a thrown error" \
      "foreignMessage=$(field "$line" foreignMessage)" "record: $line"
  [ "$(field "$line" foreignKind)" = "userError" ] ||
    assertion_failed "the foreign route run's thrown error was '$(field "$line" foreignKind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" foreignBodyRuns)" = "0" ] ||
    assertion_failed "the refused foreign body ran $(field "$line" foreignBodyRuns) time(s), expected 0" \
      "foreignBodyTid=$(field "$line" foreignBodyTid)" "record: $line"
  [ "$(field "$line" controlBodyRuns)" = "1" ] ||
    assertion_failed "the control body ran $(field "$line" controlBodyRuns) time(s), not exactly once" \
      "record: $line"
  [ "$(field "$line" controlBodyTid)" = "$(field "$actors" e1Worker0Tid)" ] ||
    assertion_failed "the control body did not run on e1's worker-0 carrier thread" \
      "controlBodyTid=$(field "$line" controlBodyTid)" \
      "e1Worker0Tid=$(field "$actors" e1Worker0Tid)" "record: $line"
  [ "$(field "$line" controlChannel)" = "ok" ] ||
    assertion_failed "the control route run arrived as '$(field "$line" controlChannel)', not ok" \
      "controlErrorMessage=$(field "$line" controlErrorMessage)" "record: $line"
  [ "$(field "$line" controlError)" = "none" ] ||
    assertion_failed "the control route run recorded an outer error '$(field "$line" controlError)'" \
      "controlErrorMessage=$(field "$line" controlErrorMessage)" "record: $line"
  control_body_value="$(field "$line" controlBodyValue)"
  [ "$control_body_value" != "none" ] && [ -n "$control_body_value" ] ||
    setup_error "the control body recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" controlValue)" = "$control_body_value" ] ||
    assertion_failed "the control body's value did not cross unchanged" \
      "controlValue=$(field "$line" controlValue)" \
      "controlBodyValue=$control_body_value" "record: $line"
  return 0
}

expect_ma2_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma2_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA2 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma2_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|foreignChannel=[^|]*/|foreignChannel=exceptValue/')"
  expect_ma2_rejected "$mutant" "$actors" "foreignChannel"
  mutant="$(printf '%s' "$line" | sed 's/|foreignKind=[^|]*/|foreignKind=other/')"
  expect_ma2_rejected "$mutant" "$actors" "foreignKind"
  mutant="$(printf '%s' "$line" | sed 's/|foreignBodyRuns=[^|]*/|foreignBodyRuns=1/')"
  expect_ma2_rejected "$mutant" "$actors" "foreignBodyRuns"
  mutant="$(printf '%s' "$line" | sed 's/|controlBodyTid=[^|]*/|controlBodyTid=999999/')"
  expect_ma2_rejected "$mutant" "$actors" "controlBodyTid"
  mutant="$(printf '%s' "$line" | sed 's/|controlValue=[^|]*/|controlValue=mutated-value/')"
  expect_ma2_rejected "$mutant" "$actors" "controlValue"
  mutant="$(printf '%s' "$line" | sed 's/|controlChannel=[^|]*/|controlChannel=thrown/')"
  expect_ma2_rejected "$mutant" "$actors" "controlChannel"
  mutant="$(printf '%s' "$line" | sed 's/|controlError=[^|]*/|controlError=userError/')"
  expect_ma2_rejected "$mutant" "$actors" "controlError"
}

check_ma2() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma2\|' "MA2's record")"
  actors="$(actors_row_ma2 "$log")"
  ma2_self_controls "$line" "$actors"
  ma2_core "$line" "$actors"
  printf 'machine-await-contract|MA2|foreignChannel=%s|foreignBodyRuns=%s|controlBodyTid=%s|controlChannel=%s|controlValue=%s\n' \
    "$(field "$line" foreignChannel)" "$(field "$line" foreignBodyRuns)" \
    "$(field "$line" controlBodyTid)" "$(field "$line" controlChannel)" \
    "$(field "$line" controlValue)"
}

run_ma1() {
  local log="$tmp/ma1.log" port
  out="$log"
  start_scenario MA1 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma1-client.log"
  finish_scenario "$log"
  require_group_ok "$log" 0
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma1 "$log"
}

run_ma2() {
  local log="$tmp/ma2.log" port0 port1 pid0 pid1
  out="$log"
  start_scenario MA2 "$log"
  port0="$(ready_port "$log" 0)"
  port1="$(ready_port "$log" 1)"
  start_client "$port0" hold "$tmp/ma2-client0.log"
  pid0="${client_pids[${#client_pids[@]}-1]}"
  start_client "$port1" hold "$tmp/ma2-client1.log"
  pid1="${client_pids[${#client_pids[@]}-1]}"
  finish_scenario "$log"
  wait_client "$pid0" "$tmp/ma2-client0.log"
  wait_client "$pid1" "$tmp/ma2-client1.log"
  require_group_ok "$log" 0
  require_group_ok "$log" 1
  check_actors_distinct_ma2 "$(actors_row_ma2 "$log")"
  check_ma2 "$log"
}

# ma3_core <record> <actors> — MA3's own relational assertions; exits 1 at a failed Then, 2 at a malformed
# observation. Called directly for the selected run and in a subshell on near-miss mutants.
ma3_core() {
  local line="$1" actors="$2" body_value w0 w1
  w0="$(field "$actors" worker0Tid)"
  w1="$(field "$actors" worker1Tid)"
  require_nat "$line" "MA3's record" opCallbackCount resumeCount logCount ownerActionCount nonOwnerActionCount
  [ "$(field "$line" opCallbackTid)" = "$w1" ] ||
    assertion_failed "the scripted operation's callback did not run on worker 1's carrier thread" \
      "opCallbackTid=$(field "$line" opCallbackTid)" "worker1Tid=$w1" "record: $line"
  [ "$(field "$line" opCallbackCount)" = "1" ] ||
    assertion_failed "the scripted operation's callback ran $(field "$line" opCallbackCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" opWake)" = "yes" ] ||
    assertion_failed "the operation context carried no owner-wake route" \
      "opWake=$(field "$line" opWake)" "record: $line"
  [ "$(field "$line" resumeTid)" = "$w0" ] ||
    assertion_failed "the post-await continuation did not run on the connection owner thread" \
      "resumeTid=$(field "$line" resumeTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" logTid)" = "$w0" ] ||
    assertion_failed "the post-await trace/log action did not run on the connection owner thread" \
      "logTid=$(field "$line" logTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" resumeCount)" = "1" ] ||
    assertion_failed "the post-await continuation ran $(field "$line" resumeCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" logCount)" = "1" ] ||
    assertion_failed "the post-await trace/log action ran $(field "$line" logCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" ownerActionCount)" = "1" ] ||
    assertion_failed "the resumed caller action count on the owner lane was $(field "$line" ownerActionCount), not 1" \
      "record: $line"
  [ "$(field "$line" nonOwnerActionCount)" = "0" ] ||
    assertion_failed "the resumed caller action ran off the owner lane $(field "$line" nonOwnerActionCount) time(s)" \
      "record: $line"
  [ "$(field "$line" resultChannel)" = "ok" ] ||
    assertion_failed "the placed machine arrived as '$(field "$line" resultChannel)', not ok" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the machine recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" resultValue)" = "$body_value" ] ||
    assertion_failed "the machine's value did not cross unchanged" \
      "resultValue=$(field "$line" resultValue)" "bodyValue=$body_value" "record: $line"
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "the placed machine recorded an outer error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  return 0
}

expect_ma3_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma3_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA3 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma3_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|opCallbackTid=[^|]*/|opCallbackTid=999999/')"
  expect_ma3_rejected "$mutant" "$actors" "opCallbackTid"
  mutant="$(printf '%s' "$line" | sed 's/|opWake=[^|]*/|opWake=no/')"
  expect_ma3_rejected "$mutant" "$actors" "opWake"
  mutant="$(printf '%s' "$line" | sed 's/|resumeTid=[^|]*/|resumeTid=999999/')"
  expect_ma3_rejected "$mutant" "$actors" "resumeTid"
  mutant="$(printf '%s' "$line" | sed 's/|logTid=[^|]*/|logTid=999999/')"
  expect_ma3_rejected "$mutant" "$actors" "logTid"
  mutant="$(printf '%s' "$line" | sed 's/|ownerActionCount=[^|]*/|ownerActionCount=0/')"
  expect_ma3_rejected "$mutant" "$actors" "ownerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|nonOwnerActionCount=[^|]*/|nonOwnerActionCount=1/')"
  expect_ma3_rejected "$mutant" "$actors" "nonOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|resultChannel=[^|]*/|resultChannel=exceptValue/')"
  expect_ma3_rejected "$mutant" "$actors" "resultChannel"
  mutant="$(printf '%s' "$line" | sed 's/|resultValue=[^|]*/|resultValue=mutated-value/')"
  expect_ma3_rejected "$mutant" "$actors" "resultValue"
}

check_ma3() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma3\|' "MA3's record")"
  actors="$(actors_row_ma1 "$log")"
  ma3_self_controls "$line" "$actors"
  ma3_core "$line" "$actors"
  printf 'machine-await-contract|MA3|opCallbackTid=%s|opWake=%s|resumeTid=%s|logTid=%s|ownerActionCount=%s|nonOwnerActionCount=%s|resultValue=%s\n' \
    "$(field "$line" opCallbackTid)" "$(field "$line" opWake)" "$(field "$line" resumeTid)" \
    "$(field "$line" logTid)" "$(field "$line" ownerActionCount)" \
    "$(field "$line" nonOwnerActionCount)" "$(field "$line" resultValue)"
}

# ma4_core <record> <actors> — MA4's own relational assertions.
ma4_core() {
  local line="$1" actors="$2" body_value w0 w1
  w0="$(field "$actors" worker0Tid)"
  w1="$(field "$actors" worker1Tid)"
  require_nat "$line" "MA4's record" opCallbackCount handlerCount cleanupRegisterCount \
    cleanupRunCount ownerActionCount nonOwnerActionCount
  [ "$(field "$line" opCallbackTid)" = "$w1" ] ||
    assertion_failed "the scripted operation's callback did not run on worker 1's carrier thread" \
      "opCallbackTid=$(field "$line" opCallbackTid)" "worker1Tid=$w1" "record: $line"
  [ "$(field "$line" opCallbackCount)" = "1" ] ||
    assertion_failed "the scripted operation's callback ran $(field "$line" opCallbackCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" handlerTid)" = "$w0" ] ||
    assertion_failed "the typed catch-handler entry did not run on the connection owner thread" \
      "handlerTid=$(field "$line" handlerTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" cleanupRegisterTid)" = "$w0" ] ||
    assertion_failed "the cleanup registration did not run on the connection owner thread" \
      "cleanupRegisterTid=$(field "$line" cleanupRegisterTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" cleanupRunTid)" = "$w0" ] ||
    assertion_failed "the cleanup execution did not run on the connection owner thread" \
      "cleanupRunTid=$(field "$line" cleanupRunTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" handlerCount)" = "1" ] ||
    assertion_failed "the typed catch handler ran $(field "$line" handlerCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterCount)" = "1" ] ||
    assertion_failed "the cleanup was registered $(field "$line" cleanupRegisterCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRunCount)" = "1" ] ||
    assertion_failed "the cleanup ran $(field "$line" cleanupRunCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" ownerActionCount)" = "3" ] ||
    assertion_failed "the three typed-handler caller actions counted $(field "$line" ownerActionCount) on the owner lane, not 3" \
      "record: $line"
  [ "$(field "$line" nonOwnerActionCount)" = "0" ] ||
    assertion_failed "typed-handler actions ran off the owner lane $(field "$line" nonOwnerActionCount) time(s)" \
      "record: $line"
  [ "$(field "$line" caughtKind)" = "userError" ] ||
    assertion_failed "the catch handler saw caught error kind '$(field "$line" caughtKind)', not userError" \
      "record: $line"
  [ "$(field "$line" resultChannel)" = "ok" ] ||
    assertion_failed "the placed machine arrived as '$(field "$line" resultChannel)', not ok" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the machine recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" resultValue)" = "$body_value" ] ||
    assertion_failed "the handled machine value did not cross unchanged" \
      "resultValue=$(field "$line" resultValue)" "bodyValue=$body_value" "record: $line"
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "the placed machine recorded an outer error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  return 0
}

expect_ma4_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma4_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA4 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma4_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|handlerTid=[^|]*/|handlerTid=999999/')"
  expect_ma4_rejected "$mutant" "$actors" "handlerTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRegisterTid=[^|]*/|cleanupRegisterTid=999999/')"
  expect_ma4_rejected "$mutant" "$actors" "cleanupRegisterTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunTid=[^|]*/|cleanupRunTid=999999/')"
  expect_ma4_rejected "$mutant" "$actors" "cleanupRunTid"
  mutant="$(printf '%s' "$line" | sed 's/|handlerCount=[^|]*/|handlerCount=2/')"
  expect_ma4_rejected "$mutant" "$actors" "handlerCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRegisterCount=[^|]*/|cleanupRegisterCount=2/')"
  expect_ma4_rejected "$mutant" "$actors" "cleanupRegisterCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCount=[^|]*/|cleanupRunCount=2/')"
  expect_ma4_rejected "$mutant" "$actors" "cleanupRunCount"
  mutant="$(printf '%s' "$line" | sed 's/|ownerActionCount=[^|]*/|ownerActionCount=2/')"
  expect_ma4_rejected "$mutant" "$actors" "ownerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|nonOwnerActionCount=[^|]*/|nonOwnerActionCount=1/')"
  expect_ma4_rejected "$mutant" "$actors" "nonOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|caughtKind=[^|]*/|caughtKind=other/')"
  expect_ma4_rejected "$mutant" "$actors" "caughtKind"
  mutant="$(printf '%s' "$line" | sed 's/|resultValue=[^|]*/|resultValue=mutated-value/')"
  expect_ma4_rejected "$mutant" "$actors" "resultValue"
}

check_ma4() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma4\|' "MA4's record")"
  actors="$(actors_row_ma1 "$log")"
  ma4_self_controls "$line" "$actors"
  ma4_core "$line" "$actors"
  printf 'machine-await-contract|MA4|opCallbackTid=%s|handlerTid=%s|cleanupRunTid=%s|ownerActionCount=%s|nonOwnerActionCount=%s|caughtKind=%s|resultValue=%s\n' \
    "$(field "$line" opCallbackTid)" "$(field "$line" handlerTid)" \
    "$(field "$line" cleanupRunTid)" "$(field "$line" ownerActionCount)" \
    "$(field "$line" nonOwnerActionCount)" "$(field "$line" caughtKind)" \
    "$(field "$line" resultValue)"
}

# ma5_core <record> <actors> — MA5's own relational assertions.
ma5_core() {
  local line="$1" actors="$2" body_value w0 w1
  w0="$(field "$actors" worker0Tid)"
  w1="$(field "$actors" worker1Tid)"
  require_nat "$line" "MA5's record" readyChildCount readyJoinCount readyOwnerActionCount \
    parkedChildCount parkedResumeCount parkedOwnerActionCount nonOwnerActionCount
  [ "$(field "$line" readyChildTid)" = "$w1" ] ||
    assertion_failed "the ready-cell child did not run on worker 1's carrier thread" \
      "readyChildTid=$(field "$line" readyChildTid)" "worker1Tid=$w1" "record: $line"
  [ "$(field "$line" readyJoinTid)" = "$w0" ] ||
    assertion_failed "the ready-cell join continuation did not run on the connection owner thread" \
      "readyJoinTid=$(field "$line" readyJoinTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" readyJoinCount)" = "1" ] ||
    assertion_failed "the ready-cell join continuation ran $(field "$line" readyJoinCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" readyOwnerActionCount)" = "1" ] ||
    assertion_failed "the ready-cell control counted $(field "$line" readyOwnerActionCount) owner action(s), not 1" \
      "record: $line"
  [ "$(field "$line" parkedChildTid)" = "$w1" ] ||
    assertion_failed "the parked child did not run on worker 1's carrier thread" \
      "parkedChildTid=$(field "$line" parkedChildTid)" "worker1Tid=$w1" "record: $line"
  [ "$(field "$line" parkedResumeTid)" = "$w0" ] ||
    assertion_failed "the parked join continuation did not run on the connection owner thread" \
      "parkedResumeTid=$(field "$line" parkedResumeTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" parkedResumeCount)" = "1" ] ||
    assertion_failed "the parked join continuation ran $(field "$line" parkedResumeCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" parkedOwnerActionCount)" = "1" ] ||
    assertion_failed "the parked join counted $(field "$line" parkedOwnerActionCount) owner action(s), not 1" \
      "record: $line"
  [ "$(field "$line" nonOwnerActionCount)" = "0" ] ||
    assertion_failed "join caller actions ran off the owner lane $(field "$line" nonOwnerActionCount) time(s)" \
      "record: $line"
  [ "$(field "$line" resultChannel)" = "ok" ] ||
    assertion_failed "the placed parent machine arrived as '$(field "$line" resultChannel)', not ok" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the parent machine recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" resultValue)" = "$body_value" ] ||
    assertion_failed "the parent machine's value did not cross unchanged" \
      "resultValue=$(field "$line" resultValue)" "bodyValue=$body_value" "record: $line"
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "the placed parent machine recorded an outer error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  return 0
}

expect_ma5_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma5_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA5 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma5_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|readyChildTid=[^|]*/|readyChildTid=999999/')"
  expect_ma5_rejected "$mutant" "$actors" "readyChildTid"
  mutant="$(printf '%s' "$line" | sed 's/|readyJoinTid=[^|]*/|readyJoinTid=999999/')"
  expect_ma5_rejected "$mutant" "$actors" "readyJoinTid"
  mutant="$(printf '%s' "$line" | sed 's/|readyJoinCount=[^|]*/|readyJoinCount=2/')"
  expect_ma5_rejected "$mutant" "$actors" "readyJoinCount"
  mutant="$(printf '%s' "$line" | sed 's/|readyOwnerActionCount=[^|]*/|readyOwnerActionCount=0/')"
  expect_ma5_rejected "$mutant" "$actors" "readyOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|parkedChildTid=[^|]*/|parkedChildTid=999999/')"
  expect_ma5_rejected "$mutant" "$actors" "parkedChildTid"
  mutant="$(printf '%s' "$line" | sed 's/|parkedResumeTid=[^|]*/|parkedResumeTid=999999/')"
  expect_ma5_rejected "$mutant" "$actors" "parkedResumeTid"
  mutant="$(printf '%s' "$line" | sed 's/|parkedResumeCount=[^|]*/|parkedResumeCount=2/')"
  expect_ma5_rejected "$mutant" "$actors" "parkedResumeCount"
  mutant="$(printf '%s' "$line" | sed 's/|parkedOwnerActionCount=[^|]*/|parkedOwnerActionCount=0/')"
  expect_ma5_rejected "$mutant" "$actors" "parkedOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|nonOwnerActionCount=[^|]*/|nonOwnerActionCount=1/')"
  expect_ma5_rejected "$mutant" "$actors" "nonOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|resultValue=[^|]*/|resultValue=mutated-value/')"
  expect_ma5_rejected "$mutant" "$actors" "resultValue"
}

check_ma5() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma5\|' "MA5's record")"
  actors="$(actors_row_ma1 "$log")"
  ma5_self_controls "$line" "$actors"
  ma5_core "$line" "$actors"
  printf 'machine-await-contract|MA5|readyChildTid=%s|readyJoinTid=%s|parkedChildTid=%s|parkedResumeTid=%s|parkedOwnerActionCount=%s|nonOwnerActionCount=%s|resultValue=%s\n' \
    "$(field "$line" readyChildTid)" "$(field "$line" readyJoinTid)" \
    "$(field "$line" parkedChildTid)" "$(field "$line" parkedResumeTid)" \
    "$(field "$line" parkedOwnerActionCount)" "$(field "$line" nonOwnerActionCount)" \
    "$(field "$line" resultValue)"
}

# ma6_core <record> <actors> — MA6's own relational assertions.
ma6_core() {
  local line="$1" actors="$2" body_value w0 w1
  w0="$(field "$actors" worker0Tid)"
  w1="$(field "$actors" worker1Tid)"
  require_nat "$line" "MA6's record" childCount resumeCount ownerActionCount nonOwnerActionCount
  [ "$(field "$line" childTid)" = "$w1" ] ||
    assertion_failed "the spawn-awaited child did not run on worker 1's carrier thread" \
      "childTid=$(field "$line" childTid)" "worker1Tid=$w1" "record: $line"
  [ "$(field "$line" childCount)" = "1" ] ||
    assertion_failed "the spawn-awaited child ran $(field "$line" childCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" childDoneTid)" = "$w1" ] ||
    assertion_failed "the child's terminal step did not run on worker 1's carrier thread" \
      "childDoneTid=$(field "$line" childDoneTid)" "worker1Tid=$w1" "record: $line"
  [ "$(field "$line" resumeTid)" = "$w0" ] ||
    assertion_failed "the spawn-await continuation did not run on the connection owner thread" \
      "resumeTid=$(field "$line" resumeTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" resumeCount)" = "1" ] ||
    assertion_failed "the spawn-await continuation ran $(field "$line" resumeCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" ownerActionCount)" = "1" ] ||
    assertion_failed "the spawn-await continuation counted $(field "$line" ownerActionCount) owner action(s), not 1" \
      "record: $line"
  [ "$(field "$line" nonOwnerActionCount)" = "0" ] ||
    assertion_failed "the spawn-await continuation ran off the owner lane $(field "$line" nonOwnerActionCount) time(s)" \
      "record: $line"
  [ "$(field "$line" resultChannel)" = "ok" ] ||
    assertion_failed "the placed parent machine arrived as '$(field "$line" resultChannel)', not ok" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the parent machine recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" resultValue)" = "$body_value" ] ||
    assertion_failed "the spawn-await value did not cross unchanged" \
      "resultValue=$(field "$line" resultValue)" "bodyValue=$body_value" "record: $line"
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "the placed parent machine recorded an outer error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  return 0
}

expect_ma6_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma6_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA6 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma6_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|childTid=[^|]*/|childTid=999999/')"
  expect_ma6_rejected "$mutant" "$actors" "childTid"
  mutant="$(printf '%s' "$line" | sed 's/|childDoneTid=[^|]*/|childDoneTid=999999/')"
  expect_ma6_rejected "$mutant" "$actors" "childDoneTid"
  mutant="$(printf '%s' "$line" | sed 's/|resumeTid=[^|]*/|resumeTid=999999/')"
  expect_ma6_rejected "$mutant" "$actors" "resumeTid"
  mutant="$(printf '%s' "$line" | sed 's/|resumeCount=[^|]*/|resumeCount=2/')"
  expect_ma6_rejected "$mutant" "$actors" "resumeCount"
  mutant="$(printf '%s' "$line" | sed 's/|ownerActionCount=[^|]*/|ownerActionCount=0/')"
  expect_ma6_rejected "$mutant" "$actors" "ownerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|nonOwnerActionCount=[^|]*/|nonOwnerActionCount=1/')"
  expect_ma6_rejected "$mutant" "$actors" "nonOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|resultValue=[^|]*/|resultValue=mutated-value/')"
  expect_ma6_rejected "$mutant" "$actors" "resultValue"
}

check_ma6() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma6\|' "MA6's record")"
  actors="$(actors_row_ma1 "$log")"
  ma6_self_controls "$line" "$actors"
  ma6_core "$line" "$actors"
  printf 'machine-await-contract|MA6|childTid=%s|childDoneTid=%s|resumeTid=%s|ownerActionCount=%s|nonOwnerActionCount=%s|resultValue=%s\n' \
    "$(field "$line" childTid)" "$(field "$line" childDoneTid)" \
    "$(field "$line" resumeTid)" "$(field "$line" ownerActionCount)" \
    "$(field "$line" nonOwnerActionCount)" "$(field "$line" resultValue)"
}

# ma7_core <record> <actors> — MA7's own relational assertions.
ma7_core() {
  local line="$1" actors="$2" body_value abort_payload w0 w1
  w0="$(field "$actors" worker0Tid)"
  w1="$(field "$actors" worker1Tid)"
  require_nat "$line" "MA7's record" childCount handlerCount cleanupRegisterCount \
    cleanupRunCount ownerActionCount nonOwnerActionCount abortSendCount abortObserverCount \
    abortTypedHandlerCount
  [ "$(field "$line" childTid)" = "$w1" ] ||
    assertion_failed "the spawn-awaited child did not run on worker 1's carrier thread" \
      "childTid=$(field "$line" childTid)" "worker1Tid=$w1" "record: $line"
  [ "$(field "$line" childCount)" = "1" ] ||
    assertion_failed "the spawn-awaited child ran $(field "$line" childCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" abortObserverCount)" = "1" ] ||
    assertion_failed "the inherited abort destination ran $(field "$line" abortObserverCount) time(s), not once" \
      "record: $line"
  abort_payload="$(field "$line" scriptedAbortPayload)"
  [ "$abort_payload" != "none" ] && [ -n "$abort_payload" ] ||
    setup_error "the scripted operation recorded no abort payload; the reason relation was not staged" \
      "record: $line"
  [ "$(field "$line" abortReason)" = "$abort_payload" ] ||
    assertion_failed "the inherited abort reason did not equal the scripted payload" \
      "abortReason=$(field "$line" abortReason)" "scriptedAbortPayload=$abort_payload" "record: $line"
  [ "$(field "$line" abortReasonMatches)" = "yes" ] ||
    assertion_failed "the inherited abort observer did not see its reason match the scripted payload" \
      "abortReasonMatches=$(field "$line" abortReasonMatches)" "record: $line"
  [ "$(field "$line" abortTypedHandlerCount)" = "0" ] ||
    assertion_failed "the child transport abort entered the typed catch handler $(field "$line" abortTypedHandlerCount) time(s)" \
      "record: $line"
  [ "$(field "$line" handlerTid)" = "$w0" ] ||
    assertion_failed "the typed catch-handler entry did not run on the connection owner thread" \
      "handlerTid=$(field "$line" handlerTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" cleanupRegisterTid)" = "$w0" ] ||
    assertion_failed "the cleanup registration did not run on the connection owner thread" \
      "cleanupRegisterTid=$(field "$line" cleanupRegisterTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" cleanupRunTid)" = "$w0" ] ||
    assertion_failed "the cleanup execution did not run on the connection owner thread" \
      "cleanupRunTid=$(field "$line" cleanupRunTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" handlerCount)" = "1" ] ||
    assertion_failed "the typed catch handler ran $(field "$line" handlerCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterCount)" = "1" ] ||
    assertion_failed "the cleanup was registered $(field "$line" cleanupRegisterCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRunCount)" = "1" ] ||
    assertion_failed "the cleanup ran $(field "$line" cleanupRunCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" ownerActionCount)" = "3" ] ||
    assertion_failed "the three typed-handler caller actions counted $(field "$line" ownerActionCount) on the owner lane, not 3" \
      "record: $line"
  [ "$(field "$line" nonOwnerActionCount)" = "0" ] ||
    assertion_failed "typed-handler actions ran off the owner lane $(field "$line" nonOwnerActionCount) time(s)" \
      "record: $line"
  [ "$(field "$line" caughtKind)" = "userError" ] ||
    assertion_failed "the catch handler saw caught error kind '$(field "$line" caughtKind)', not userError" \
      "record: $line"
  [ "$(field "$line" resultChannel)" = "ok" ] ||
    assertion_failed "the placed parent machine arrived as '$(field "$line" resultChannel)', not ok" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the parent machine recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" resultValue)" = "$body_value" ] ||
    assertion_failed "the handled spawn-await value did not cross unchanged" \
      "resultValue=$(field "$line" resultValue)" "bodyValue=$body_value" "record: $line"
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "the placed parent machine recorded an outer error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  return 0
}

expect_ma7_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma7_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA7 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma7_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|childTid=[^|]*/|childTid=999999/')"
  expect_ma7_rejected "$mutant" "$actors" "childTid"
  mutant="$(printf '%s' "$line" | sed 's/|handlerTid=[^|]*/|handlerTid=999999/')"
  expect_ma7_rejected "$mutant" "$actors" "handlerTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRegisterTid=[^|]*/|cleanupRegisterTid=999999/')"
  expect_ma7_rejected "$mutant" "$actors" "cleanupRegisterTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunTid=[^|]*/|cleanupRunTid=999999/')"
  expect_ma7_rejected "$mutant" "$actors" "cleanupRunTid"
  mutant="$(printf '%s' "$line" | sed 's/|handlerCount=[^|]*/|handlerCount=2/')"
  expect_ma7_rejected "$mutant" "$actors" "handlerCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCount=[^|]*/|cleanupRunCount=2/')"
  expect_ma7_rejected "$mutant" "$actors" "cleanupRunCount"
  mutant="$(printf '%s' "$line" | sed 's/|ownerActionCount=[^|]*/|ownerActionCount=2/')"
  expect_ma7_rejected "$mutant" "$actors" "ownerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|nonOwnerActionCount=[^|]*/|nonOwnerActionCount=1/')"
  expect_ma7_rejected "$mutant" "$actors" "nonOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|caughtKind=[^|]*/|caughtKind=other/')"
  expect_ma7_rejected "$mutant" "$actors" "caughtKind"
  mutant="$(printf '%s' "$line" | sed 's/|abortObserverCount=[^|]*/|abortObserverCount=0/')"
  expect_ma7_rejected "$mutant" "$actors" "abortObserverCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortReasonMatches=[^|]*/|abortReasonMatches=no/')"
  expect_ma7_rejected "$mutant" "$actors" "abortReasonMatches"
  mutant="$(printf '%s' "$line" | sed 's/|abortTypedHandlerCount=[^|]*/|abortTypedHandlerCount=1/')"
  expect_ma7_rejected "$mutant" "$actors" "abortTypedHandlerCount"
  mutant="$(printf '%s' "$line" | sed 's/|resultValue=[^|]*/|resultValue=mutated-value/')"
  expect_ma7_rejected "$mutant" "$actors" "resultValue"
}

check_ma7() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma7\|' "MA7's record")"
  actors="$(actors_row_ma1 "$log")"
  ma7_self_controls "$line" "$actors"
  ma7_core "$line" "$actors"
  printf 'machine-await-contract|MA7|childTid=%s|handlerTid=%s|cleanupRunTid=%s|ownerActionCount=%s|nonOwnerActionCount=%s|abortObserverCount=%s|abortReasonMatches=%s|abortTypedHandlerCount=%s|resultValue=%s\n' \
    "$(field "$line" childTid)" "$(field "$line" handlerTid)" \
    "$(field "$line" cleanupRunTid)" "$(field "$line" ownerActionCount)" \
    "$(field "$line" nonOwnerActionCount)" "$(field "$line" abortObserverCount)" \
    "$(field "$line" abortReasonMatches)" "$(field "$line" abortTypedHandlerCount)" \
    "$(field "$line" resultValue)"
}

run_ma3() {
  local log="$tmp/ma3.log" port
  out="$log"
  start_scenario MA3 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma3-client.log"
  finish_scenario "$log"
  require_group_ok "$log" 0
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma3 "$log"
}

run_ma4() {
  local log="$tmp/ma4.log" port
  out="$log"
  start_scenario MA4 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma4-client.log"
  finish_scenario "$log"
  require_group_ok "$log" 0
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma4 "$log"
}

run_ma5() {
  local log="$tmp/ma5.log" port
  out="$log"
  start_scenario MA5 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma5-client.log"
  finish_scenario "$log"
  require_group_ok "$log" 0
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma5 "$log"
}

run_ma6() {
  local log="$tmp/ma6.log" port
  out="$log"
  start_scenario MA6 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma6-client.log"
  finish_scenario "$log"
  require_group_ok "$log" 0
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma6 "$log"
}

run_ma7() {
  local log="$tmp/ma7.log" port
  out="$log"
  start_scenario MA7 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma7-client.log"
  finish_scenario "$log"
  require_group_ok "$log" 0
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma7 "$log"
}

actors_row_ma10() {
  local line
  line="$(one_row "$1" '^ma\|actors\|worker0Tid=[^|]*\|worker1Tid=[^|]*\|e2Worker0Tid=' 'the actors record')"
  require_nat "$line" "the actors record" worker0Tid worker1Tid e2Worker0Tid callerTid
  printf '%s' "$line"
}

check_actors_distinct_ma10() {
  local actors="$1"
  [ "$(field "$actors" worker0Tid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "the two workers recorded one thread id; the scenario was not staged" "actors: $actors"
  [ "$(field "$actors" e2Worker0Tid)" != "$(field "$actors" worker0Tid)" ] &&
    [ "$(field "$actors" e2Worker0Tid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "the second executor's carrier is a first-executor carrier thread; the two-executor staging failed" \
      "actors: $actors"
  [ "$(field "$actors" callerTid)" != "$(field "$actors" worker0Tid)" ] &&
    [ "$(field "$actors" callerTid)" != "$(field "$actors" worker1Tid)" ] &&
    [ "$(field "$actors" callerTid)" != "$(field "$actors" e2Worker0Tid)" ] ||
    setup_error "the caller thread is a carrier thread; the off-carrier caller was not staged" \
      "actors: $actors"
}

# ma8_core <record> <actors> — MA8's own relational assertions; exits 1 at a failed Then, 2 at a malformed
# observation. Called directly for the selected run and in a subshell on near-miss mutants.
ma8_core() {
  local line="$1" actors="$2" w0 cleanup_seq abort_seq
  w0="$(field "$actors" worker0Tid)"
  require_nat "$line" "MA8's record" cleanupRegisterCount cleanupRunCount cleanupSeq \
    abortSettleSeq abortCount handlerClosedCount routeSettledCount callerActionCount \
    lateResumeAttempts lateCallerActionCount abortCountAfterLate cleanupRunCountAfterLate
  [ "$(field "$line" handlerClosedCount)" = "1" ] ||
    assertion_failed "the handler's placeOn settlement recorded $(field "$line" handlerClosedCount) closed settlement(s), not 1" \
      "record: $line"
  [ "$(field "$line" handlerClosedKind)" = "userError" ] ||
    assertion_failed "the handler's closed settlement error was '$(field "$line" handlerClosedKind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" routeSettledCount)" = "1" ] ||
    assertion_failed "the serving route completed $(field "$line" routeSettledCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" lateResumeAttempts)" = "1" ] ||
    assertion_failed "the late resume was attempted $(field "$line" lateResumeAttempts) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterCount)" = "1" ] ||
    assertion_failed "the cleanup was registered $(field "$line" cleanupRegisterCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterTid)" = "$w0" ] ||
    assertion_failed "the cleanup registration did not run on the connection owner thread" \
      "cleanupRegisterTid=$(field "$line" cleanupRegisterTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" abortCount)" = "1" ] ||
    assertion_failed "the stopped machine's abort destination ran $(field "$line" abortCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" abortTid)" = "$w0" ] ||
    assertion_failed "the machine abort did not run on the connection owner thread" \
      "abortTid=$(field "$line" abortTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" abortReasonKind)" = "userError" ] ||
    assertion_failed "the machine abort reason was '$(field "$line" abortReasonKind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" cleanupRunCount)" = "1" ] ||
    assertion_failed "the cleanup ran $(field "$line" cleanupRunCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRunTid)" = "$w0" ] ||
    assertion_failed "the cleanup execution did not run on the connection owner thread" \
      "cleanupRunTid=$(field "$line" cleanupRunTid)" "worker0Tid=$w0" "record: $line"
  cleanup_seq="$(field "$line" cleanupSeq)"
  abort_seq="$(field "$line" abortSettleSeq)"
  [ "$cleanup_seq" -lt "$abort_seq" ] ||
    assertion_failed "the cleanup did not run before the machine's abort settlement observation" \
      "cleanupSeq=$cleanup_seq" "abortSettleSeq=$abort_seq" "record: $line"
  [ "$(field "$line" callerActionCount)" = "0" ] ||
    assertion_failed "post-await caller code ran $(field "$line" callerActionCount) time(s), not 0" \
      "callerActionTid=$(field "$line" callerActionTid)" "record: $line"
  [ "$(field "$line" lateCallerActionCount)" = "0" ] ||
    assertion_failed "the late resume ran caller code $(field "$line" lateCallerActionCount) time(s), not 0" \
      "lateCallerActionTid=$(field "$line" lateCallerActionTid)" "record: $line"
  [ "$(field "$line" abortCountAfterLate)" = "1" ] ||
    assertion_failed "the abort count after the late resume was $(field "$line" abortCountAfterLate), not 1" \
      "record: $line"
  [ "$(field "$line" cleanupRunCountAfterLate)" = "1" ] ||
    assertion_failed "the cleanup count after the late resume was $(field "$line" cleanupRunCountAfterLate), not 1" \
      "record: $line"
  return 0
}

expect_ma8_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma8_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA8 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma8_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|handlerClosedCount=[^|]*/|handlerClosedCount=0/')"
  expect_ma8_rejected "$mutant" "$actors" "handlerClosedCount"
  mutant="$(printf '%s' "$line" | sed 's/|handlerClosedKind=[^|]*/|handlerClosedKind=other/')"
  expect_ma8_rejected "$mutant" "$actors" "handlerClosedKind"
  mutant="$(printf '%s' "$line" | sed 's/|routeSettledCount=[^|]*/|routeSettledCount=0/')"
  expect_ma8_rejected "$mutant" "$actors" "routeSettledCount"
  mutant="$(printf '%s' "$line" | sed 's/|lateResumeAttempts=[^|]*/|lateResumeAttempts=0/')"
  expect_ma8_rejected "$mutant" "$actors" "lateResumeAttempts"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRegisterTid=[^|]*/|cleanupRegisterTid=999999/')"
  expect_ma8_rejected "$mutant" "$actors" "cleanupRegisterTid"
  mutant="$(printf '%s' "$line" | sed 's/|abortCount=[^|]*/|abortCount=0/')"
  expect_ma8_rejected "$mutant" "$actors" "abortCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortTid=[^|]*/|abortTid=999999/')"
  expect_ma8_rejected "$mutant" "$actors" "abortTid"
  mutant="$(printf '%s' "$line" | sed 's/|abortReasonKind=[^|]*/|abortReasonKind=other/')"
  expect_ma8_rejected "$mutant" "$actors" "abortReasonKind"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCount=[^|]*/|cleanupRunCount=0/')"
  expect_ma8_rejected "$mutant" "$actors" "cleanupRunCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunTid=[^|]*/|cleanupRunTid=999999/')"
  expect_ma8_rejected "$mutant" "$actors" "cleanupRunTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupSeq=[^|]*/|cleanupSeq=999999/')"
  expect_ma8_rejected "$mutant" "$actors" "cleanupSeq"
  mutant="$(printf '%s' "$line" | sed 's/|callerActionCount=[^|]*/|callerActionCount=1/')"
  expect_ma8_rejected "$mutant" "$actors" "callerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|lateCallerActionCount=[^|]*/|lateCallerActionCount=1/')"
  expect_ma8_rejected "$mutant" "$actors" "lateCallerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortCountAfterLate=[^|]*/|abortCountAfterLate=0/')"
  expect_ma8_rejected "$mutant" "$actors" "abortCountAfterLate"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCountAfterLate=[^|]*/|cleanupRunCountAfterLate=0/')"
  expect_ma8_rejected "$mutant" "$actors" "cleanupRunCountAfterLate"
}

check_ma8() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma8\|' "MA8's record")"
  actors="$(actors_row_ma1 "$log")"
  ma8_self_controls "$line" "$actors"
  ma8_core "$line" "$actors"
  printf 'machine-await-contract|MA8|abortTid=%s|cleanupRunTid=%s|cleanupSeq=%s|abortSettleSeq=%s|handlerClosedCount=%s|lateCallerActionCount=%s\n' \
    "$(field "$line" abortTid)" "$(field "$line" cleanupRunTid)" \
    "$(field "$line" cleanupSeq)" "$(field "$line" abortSettleSeq)" \
    "$(field "$line" handlerClosedCount)" "$(field "$line" lateCallerActionCount)"
}

# ma9_core <record> <actors> — MA9's own relational assertions.
ma9_core() {
  local line="$1" actors="$2" w0 w1 body_value direct_value cleanup_seq settle_seq
  w0="$(field "$actors" worker0Tid)"
  w1="$(field "$actors" worker1Tid)"
  require_nat "$line" "MA9's record" directCount opCallbackCount handlerCount \
    cleanupRegisterCount cleanupRunCount cleanupSeq settleSeq abortCount \
    ownerActionCount nonOwnerActionCount
  [ "$(field "$line" directChildTid)" = "$w0" ] ||
    assertion_failed "the direct-called child machine did not run on the connection owner thread" \
      "directChildTid=$(field "$line" directChildTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" directParentTid)" = "$w0" ] ||
    assertion_failed "the direct-call continuation did not run on the connection owner thread" \
      "directParentTid=$(field "$line" directParentTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" directCount)" = "1" ] ||
    assertion_failed "the direct-called child ran $(field "$line" directCount) time(s), not once" \
      "record: $line"
  direct_value="$(field "$line" directChildValue)"
  [ "$direct_value" != "none" ] && [ -n "$direct_value" ] ||
    setup_error "the direct child recorded no value; the direct value relation was not staged" "record: $line"
  [ "$(field "$line" directValue)" = "$direct_value" ] ||
    assertion_failed "the direct-called machine's value did not cross unchanged" \
      "directValue=$(field "$line" directValue)" "directChildValue=$direct_value" "record: $line"
  [ "$(field "$line" opCallbackTid)" = "$w1" ] ||
    assertion_failed "the scripted operation's completion did not run on worker 1's carrier thread" \
      "opCallbackTid=$(field "$line" opCallbackTid)" "worker1Tid=$w1" "record: $line"
  [ "$(field "$line" opCallbackCount)" = "1" ] ||
    assertion_failed "the scripted operation's completion ran $(field "$line" opCallbackCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" caughtKind)" = "userError" ] ||
    assertion_failed "the catch handler saw caught error kind '$(field "$line" caughtKind)', not userError" \
      "record: $line"
  [ "$(field "$line" handlerTid)" = "$w0" ] ||
    assertion_failed "the typed catch-handler entry did not run on the connection owner thread" \
      "handlerTid=$(field "$line" handlerTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" handlerCount)" = "1" ] ||
    assertion_failed "the typed catch handler ran $(field "$line" handlerCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterTid)" = "$w0" ] ||
    assertion_failed "the cleanup registration did not run on the connection owner thread" \
      "cleanupRegisterTid=$(field "$line" cleanupRegisterTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" cleanupRegisterCount)" = "1" ] ||
    assertion_failed "the cleanup was registered $(field "$line" cleanupRegisterCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRunTid)" = "$w0" ] ||
    assertion_failed "the cleanup execution did not run on the connection owner thread" \
      "cleanupRunTid=$(field "$line" cleanupRunTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" cleanupRunCount)" = "1" ] ||
    assertion_failed "the cleanup ran $(field "$line" cleanupRunCount) time(s), not once" \
      "record: $line"
  cleanup_seq="$(field "$line" cleanupSeq)"
  settle_seq="$(field "$line" settleSeq)"
  [ "$cleanup_seq" -lt "$settle_seq" ] ||
    assertion_failed "the cleanup did not run before the machine settlement observation" \
      "cleanupSeq=$cleanup_seq" "settleSeq=$settle_seq" "record: $line"
  [ "$(field "$line" abortCount)" = "0" ] ||
    assertion_failed "the scope-cancelled machine's abort destination ran $(field "$line" abortCount) time(s), not 0" \
      "record: $line"
  [ "$(field "$line" ownerActionCount)" = "3" ] ||
    assertion_failed "the three typed-handler caller actions counted $(field "$line" ownerActionCount) on the owner lane, not 3" \
      "record: $line"
  [ "$(field "$line" nonOwnerActionCount)" = "0" ] ||
    assertion_failed "typed-handler actions ran off the owner lane $(field "$line" nonOwnerActionCount) time(s)" \
      "record: $line"
  [ "$(field "$line" resultChannel)" = "ok" ] ||
    assertion_failed "the placed machine arrived as '$(field "$line" resultChannel)', not ok" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the machine recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" resultValue)" = "$body_value" ] ||
    assertion_failed "the handled machine value did not cross unchanged" \
      "resultValue=$(field "$line" resultValue)" "bodyValue=$body_value" "record: $line"
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "the placed machine recorded an outer error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  return 0
}

expect_ma9_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma9_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA9 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma9_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|directChildTid=[^|]*/|directChildTid=999999/')"
  expect_ma9_rejected "$mutant" "$actors" "directChildTid"
  mutant="$(printf '%s' "$line" | sed 's/|directParentTid=[^|]*/|directParentTid=999999/')"
  expect_ma9_rejected "$mutant" "$actors" "directParentTid"
  mutant="$(printf '%s' "$line" | sed 's/|directCount=[^|]*/|directCount=2/')"
  expect_ma9_rejected "$mutant" "$actors" "directCount"
  mutant="$(printf '%s' "$line" | sed 's/|directValue=[^|]*/|directValue=mutated-value/')"
  expect_ma9_rejected "$mutant" "$actors" "directValue"
  mutant="$(printf '%s' "$line" | sed 's/|opCallbackTid=[^|]*/|opCallbackTid=999999/')"
  expect_ma9_rejected "$mutant" "$actors" "opCallbackTid"
  mutant="$(printf '%s' "$line" | sed 's/|opCallbackCount=[^|]*/|opCallbackCount=0/')"
  expect_ma9_rejected "$mutant" "$actors" "opCallbackCount"
  mutant="$(printf '%s' "$line" | sed 's/|handlerTid=[^|]*/|handlerTid=999999/')"
  expect_ma9_rejected "$mutant" "$actors" "handlerTid"
  mutant="$(printf '%s' "$line" | sed 's/|handlerCount=[^|]*/|handlerCount=2/')"
  expect_ma9_rejected "$mutant" "$actors" "handlerCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRegisterTid=[^|]*/|cleanupRegisterTid=999999/')"
  expect_ma9_rejected "$mutant" "$actors" "cleanupRegisterTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunTid=[^|]*/|cleanupRunTid=999999/')"
  expect_ma9_rejected "$mutant" "$actors" "cleanupRunTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCount=[^|]*/|cleanupRunCount=2/')"
  expect_ma9_rejected "$mutant" "$actors" "cleanupRunCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupSeq=[^|]*/|cleanupSeq=999999/')"
  expect_ma9_rejected "$mutant" "$actors" "cleanupSeq"
  mutant="$(printf '%s' "$line" | sed 's/|caughtKind=[^|]*/|caughtKind=other/')"
  expect_ma9_rejected "$mutant" "$actors" "caughtKind"
  mutant="$(printf '%s' "$line" | sed 's/|abortCount=[^|]*/|abortCount=1/')"
  expect_ma9_rejected "$mutant" "$actors" "abortCount"
  mutant="$(printf '%s' "$line" | sed 's/|ownerActionCount=[^|]*/|ownerActionCount=2/')"
  expect_ma9_rejected "$mutant" "$actors" "ownerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|nonOwnerActionCount=[^|]*/|nonOwnerActionCount=1/')"
  expect_ma9_rejected "$mutant" "$actors" "nonOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|resultChannel=[^|]*/|resultChannel=exceptValue/')"
  expect_ma9_rejected "$mutant" "$actors" "resultChannel"
  mutant="$(printf '%s' "$line" | sed 's/|resultValue=[^|]*/|resultValue=mutated-value/')"
  expect_ma9_rejected "$mutant" "$actors" "resultValue"
}

check_ma9() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma9\|' "MA9's record")"
  actors="$(actors_row_ma1 "$log")"
  ma9_self_controls "$line" "$actors"
  ma9_core "$line" "$actors"
  printf 'machine-await-contract|MA9|directChildTid=%s|directParentTid=%s|handlerTid=%s|cleanupRunTid=%s|ownerActionCount=%s|nonOwnerActionCount=%s|caughtKind=%s|resultValue=%s\n' \
    "$(field "$line" directChildTid)" "$(field "$line" directParentTid)" \
    "$(field "$line" handlerTid)" "$(field "$line" cleanupRunTid)" \
    "$(field "$line" ownerActionCount)" "$(field "$line" nonOwnerActionCount)" \
    "$(field "$line" caughtKind)" "$(field "$line" resultValue)"
}

# ma10_core <record> <actors> — MA10's own relational assertions.
ma10_core() {
  local line="$1" actors="$2" w0 s0 cleanup_seq abort_seq
  w0="$(field "$actors" worker0Tid)"
  s0="$(field "$actors" e2Worker0Tid)"
  require_nat "$line" "MA10's record" cleanupRegisterCount cleanupRunCount \
    cleanupSeq abortSettleSeq abortCount childCount handlerClosedCount \
    routeSettledCount callerActionCount lateChildCompletionCount \
    lateCallerActionCount abortCountAfterChild cleanupRunCountAfterChild
  [ "$(field "$line" childCount)" = "1" ] ||
    assertion_failed "the spawned child ran $(field "$line" childCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" childTid)" = "$s0" ] ||
    assertion_failed "the spawned child did not run on the second executor's carrier thread" \
      "childTid=$(field "$line" childTid)" "e2Worker0Tid=$s0" "record: $line"
  [ "$(field "$line" handlerClosedCount)" = "1" ] ||
    assertion_failed "the handler's placeOn settlement recorded $(field "$line" handlerClosedCount) closed settlement(s), not 1" \
      "record: $line"
  [ "$(field "$line" handlerClosedKind)" = "userError" ] ||
    assertion_failed "the handler's closed settlement error was '$(field "$line" handlerClosedKind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" routeSettledCount)" = "1" ] ||
    assertion_failed "the serving route completed $(field "$line" routeSettledCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterCount)" = "1" ] ||
    assertion_failed "the cleanup was registered $(field "$line" cleanupRegisterCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterTid)" = "$w0" ] ||
    assertion_failed "the cleanup registration did not run on the first executor's owner thread" \
      "cleanupRegisterTid=$(field "$line" cleanupRegisterTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" lateChildCompletionCount)" = "1" ] ||
    assertion_failed "the late child completion was released $(field "$line" lateChildCompletionCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" abortCount)" = "1" ] ||
    assertion_failed "the stopped parent's abort destination ran $(field "$line" abortCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" abortTid)" = "$w0" ] ||
    assertion_failed "the parent abort did not run on the first executor's owner thread" \
      "abortTid=$(field "$line" abortTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" abortReasonKind)" = "userError" ] ||
    assertion_failed "the parent abort reason was '$(field "$line" abortReasonKind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" cleanupRunCount)" = "1" ] ||
    assertion_failed "the cleanup ran $(field "$line" cleanupRunCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRunTid)" = "$w0" ] ||
    assertion_failed "the cleanup execution did not run on the first executor's owner thread" \
      "cleanupRunTid=$(field "$line" cleanupRunTid)" "worker0Tid=$w0" "record: $line"
  cleanup_seq="$(field "$line" cleanupSeq)"
  abort_seq="$(field "$line" abortSettleSeq)"
  [ "$cleanup_seq" -lt "$abort_seq" ] ||
    assertion_failed "the cleanup did not run before the parent's abort settlement observation" \
      "cleanupSeq=$cleanup_seq" "abortSettleSeq=$abort_seq" "record: $line"
  [ "$(field "$line" callerActionCount)" = "0" ] ||
    assertion_failed "join caller code ran $(field "$line" callerActionCount) time(s), not 0" \
      "joinResumeTid=$(field "$line" joinResumeTid)" "record: $line"
  [ "$(field "$line" lateCallerActionCount)" = "0" ] ||
    assertion_failed "the late child completion ran join caller code $(field "$line" lateCallerActionCount) time(s), not 0" \
      "lateCallerActionTid=$(field "$line" lateCallerActionTid)" "record: $line"
  [ "$(field "$line" abortCountAfterChild)" = "1" ] ||
    assertion_failed "the abort count after the child completed was $(field "$line" abortCountAfterChild), not 1" \
      "record: $line"
  [ "$(field "$line" cleanupRunCountAfterChild)" = "1" ] ||
    assertion_failed "the cleanup count after the child completed was $(field "$line" cleanupRunCountAfterChild), not 1" \
      "record: $line"
  return 0
}

expect_ma10_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma10_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA10 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma10_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|childTid=[^|]*/|childTid=999999/')"
  expect_ma10_rejected "$mutant" "$actors" "childTid"
  mutant="$(printf '%s' "$line" | sed 's/|childCount=[^|]*/|childCount=2/')"
  expect_ma10_rejected "$mutant" "$actors" "childCount"
  mutant="$(printf '%s' "$line" | sed 's/|handlerClosedCount=[^|]*/|handlerClosedCount=0/')"
  expect_ma10_rejected "$mutant" "$actors" "handlerClosedCount"
  mutant="$(printf '%s' "$line" | sed 's/|routeSettledCount=[^|]*/|routeSettledCount=0/')"
  expect_ma10_rejected "$mutant" "$actors" "routeSettledCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRegisterTid=[^|]*/|cleanupRegisterTid=999999/')"
  expect_ma10_rejected "$mutant" "$actors" "cleanupRegisterTid"
  mutant="$(printf '%s' "$line" | sed 's/|lateChildCompletionCount=[^|]*/|lateChildCompletionCount=0/')"
  expect_ma10_rejected "$mutant" "$actors" "lateChildCompletionCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortCount=[^|]*/|abortCount=0/')"
  expect_ma10_rejected "$mutant" "$actors" "abortCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortTid=[^|]*/|abortTid=999999/')"
  expect_ma10_rejected "$mutant" "$actors" "abortTid"
  mutant="$(printf '%s' "$line" | sed 's/|abortReasonKind=[^|]*/|abortReasonKind=other/')"
  expect_ma10_rejected "$mutant" "$actors" "abortReasonKind"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCount=[^|]*/|cleanupRunCount=0/')"
  expect_ma10_rejected "$mutant" "$actors" "cleanupRunCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunTid=[^|]*/|cleanupRunTid=999999/')"
  expect_ma10_rejected "$mutant" "$actors" "cleanupRunTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupSeq=[^|]*/|cleanupSeq=999999/')"
  expect_ma10_rejected "$mutant" "$actors" "cleanupSeq"
  mutant="$(printf '%s' "$line" | sed 's/|callerActionCount=[^|]*/|callerActionCount=1/')"
  expect_ma10_rejected "$mutant" "$actors" "callerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|lateCallerActionCount=[^|]*/|lateCallerActionCount=1/')"
  expect_ma10_rejected "$mutant" "$actors" "lateCallerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortCountAfterChild=[^|]*/|abortCountAfterChild=0/')"
  expect_ma10_rejected "$mutant" "$actors" "abortCountAfterChild"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCountAfterChild=[^|]*/|cleanupRunCountAfterChild=0/')"
  expect_ma10_rejected "$mutant" "$actors" "cleanupRunCountAfterChild"
}

check_ma10() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma10\|' "MA10's record")"
  actors="$(actors_row_ma10 "$log")"
  ma10_self_controls "$line" "$actors"
  ma10_core "$line" "$actors"
  printf 'machine-await-contract|MA10|childTid=%s|abortTid=%s|cleanupRunTid=%s|abortCount=%s|cleanupRunCount=%s|lateCallerActionCount=%s|abortCountAfterChild=%s\n' \
    "$(field "$line" childTid)" "$(field "$line" abortTid)" \
    "$(field "$line" cleanupRunTid)" "$(field "$line" abortCount)" \
    "$(field "$line" cleanupRunCount)" "$(field "$line" lateCallerActionCount)" \
    "$(field "$line" abortCountAfterChild)"
}

# ma11_core <record> <actors> — MA11's own relational assertions.
ma11_core() {
  local line="$1" actors="$2" w0 s0 cleanup_seq abort_seq
  w0="$(field "$actors" worker0Tid)"
  s0="$(field "$actors" e2Worker0Tid)"
  require_nat "$line" "MA11's record" cleanupRegisterCount cleanupRunCount \
    cleanupSeq abortSettleSeq abortCount childCount handlerClosedCount \
    routeSettledCount callerActionCount lateChildCompletionCount \
    lateCallerActionCount abortCountAfterChild cleanupRunCountAfterChild
  [ "$(field "$line" childCount)" = "1" ] ||
    assertion_failed "the spawn-awaited child ran $(field "$line" childCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" childTid)" = "$s0" ] ||
    assertion_failed "the spawn-awaited child did not run on the second executor's carrier thread" \
      "childTid=$(field "$line" childTid)" "e2Worker0Tid=$s0" "record: $line"
  [ "$(field "$line" handlerClosedCount)" = "1" ] ||
    assertion_failed "the handler's placeOn settlement recorded $(field "$line" handlerClosedCount) closed settlement(s), not 1" \
      "record: $line"
  [ "$(field "$line" handlerClosedKind)" = "userError" ] ||
    assertion_failed "the handler's closed settlement error was '$(field "$line" handlerClosedKind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" routeSettledCount)" = "1" ] ||
    assertion_failed "the serving route completed $(field "$line" routeSettledCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterCount)" = "1" ] ||
    assertion_failed "the cleanup was registered $(field "$line" cleanupRegisterCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRegisterTid)" = "$w0" ] ||
    assertion_failed "the cleanup registration did not run on the first executor's owner thread" \
      "cleanupRegisterTid=$(field "$line" cleanupRegisterTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" lateChildCompletionCount)" = "1" ] ||
    assertion_failed "the late child completion was released $(field "$line" lateChildCompletionCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" abortCount)" = "1" ] ||
    assertion_failed "the stopped parent's abort destination ran $(field "$line" abortCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" abortTid)" = "$w0" ] ||
    assertion_failed "the parent abort did not run on the first executor's owner thread" \
      "abortTid=$(field "$line" abortTid)" "worker0Tid=$w0" "record: $line"
  [ "$(field "$line" abortReasonKind)" = "userError" ] ||
    assertion_failed "the parent abort reason was '$(field "$line" abortReasonKind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" cleanupRunCount)" = "1" ] ||
    assertion_failed "the cleanup ran $(field "$line" cleanupRunCount) time(s), not once" \
      "record: $line"
  [ "$(field "$line" cleanupRunTid)" = "$w0" ] ||
    assertion_failed "the cleanup execution did not run on the first executor's owner thread" \
      "cleanupRunTid=$(field "$line" cleanupRunTid)" "worker0Tid=$w0" "record: $line"
  cleanup_seq="$(field "$line" cleanupSeq)"
  abort_seq="$(field "$line" abortSettleSeq)"
  [ "$cleanup_seq" -lt "$abort_seq" ] ||
    assertion_failed "the cleanup did not run before the parent's abort settlement observation" \
      "cleanupSeq=$cleanup_seq" "abortSettleSeq=$abort_seq" "record: $line"
  [ "$(field "$line" callerActionCount)" = "0" ] ||
    assertion_failed "spawn-await caller code ran $(field "$line" callerActionCount) time(s), not 0" \
      "joinResumeTid=$(field "$line" joinResumeTid)" "record: $line"
  [ "$(field "$line" lateCallerActionCount)" = "0" ] ||
    assertion_failed "the late child completion ran spawn-await caller code $(field "$line" lateCallerActionCount) time(s), not 0" \
      "lateCallerActionTid=$(field "$line" lateCallerActionTid)" "record: $line"
  [ "$(field "$line" abortCountAfterChild)" = "1" ] ||
    assertion_failed "the abort count after the child completed was $(field "$line" abortCountAfterChild), not 1" \
      "record: $line"
  [ "$(field "$line" cleanupRunCountAfterChild)" = "1" ] ||
    assertion_failed "the cleanup count after the child completed was $(field "$line" cleanupRunCountAfterChild), not 1" \
      "record: $line"
  return 0
}

expect_ma11_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma11_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA11 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma11_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|childTid=[^|]*/|childTid=999999/')"
  expect_ma11_rejected "$mutant" "$actors" "childTid"
  mutant="$(printf '%s' "$line" | sed 's/|childCount=[^|]*/|childCount=2/')"
  expect_ma11_rejected "$mutant" "$actors" "childCount"
  mutant="$(printf '%s' "$line" | sed 's/|handlerClosedCount=[^|]*/|handlerClosedCount=0/')"
  expect_ma11_rejected "$mutant" "$actors" "handlerClosedCount"
  mutant="$(printf '%s' "$line" | sed 's/|routeSettledCount=[^|]*/|routeSettledCount=0/')"
  expect_ma11_rejected "$mutant" "$actors" "routeSettledCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRegisterTid=[^|]*/|cleanupRegisterTid=999999/')"
  expect_ma11_rejected "$mutant" "$actors" "cleanupRegisterTid"
  mutant="$(printf '%s' "$line" | sed 's/|lateChildCompletionCount=[^|]*/|lateChildCompletionCount=0/')"
  expect_ma11_rejected "$mutant" "$actors" "lateChildCompletionCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortCount=[^|]*/|abortCount=0/')"
  expect_ma11_rejected "$mutant" "$actors" "abortCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortTid=[^|]*/|abortTid=999999/')"
  expect_ma11_rejected "$mutant" "$actors" "abortTid"
  mutant="$(printf '%s' "$line" | sed 's/|abortReasonKind=[^|]*/|abortReasonKind=other/')"
  expect_ma11_rejected "$mutant" "$actors" "abortReasonKind"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCount=[^|]*/|cleanupRunCount=0/')"
  expect_ma11_rejected "$mutant" "$actors" "cleanupRunCount"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunTid=[^|]*/|cleanupRunTid=999999/')"
  expect_ma11_rejected "$mutant" "$actors" "cleanupRunTid"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupSeq=[^|]*/|cleanupSeq=999999/')"
  expect_ma11_rejected "$mutant" "$actors" "cleanupSeq"
  mutant="$(printf '%s' "$line" | sed 's/|callerActionCount=[^|]*/|callerActionCount=1/')"
  expect_ma11_rejected "$mutant" "$actors" "callerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|lateCallerActionCount=[^|]*/|lateCallerActionCount=1/')"
  expect_ma11_rejected "$mutant" "$actors" "lateCallerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|abortCountAfterChild=[^|]*/|abortCountAfterChild=0/')"
  expect_ma11_rejected "$mutant" "$actors" "abortCountAfterChild"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunCountAfterChild=[^|]*/|cleanupRunCountAfterChild=0/')"
  expect_ma11_rejected "$mutant" "$actors" "cleanupRunCountAfterChild"
}

check_ma11() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma11\|' "MA11's record")"
  actors="$(actors_row_ma10 "$log")"
  ma11_self_controls "$line" "$actors"
  ma11_core "$line" "$actors"
  printf 'machine-await-contract|MA11|childTid=%s|abortTid=%s|cleanupRunTid=%s|abortCount=%s|cleanupRunCount=%s|lateCallerActionCount=%s|abortCountAfterChild=%s\n' \
    "$(field "$line" childTid)" "$(field "$line" abortTid)" \
    "$(field "$line" cleanupRunTid)" "$(field "$line" abortCount)" \
    "$(field "$line" cleanupRunCount)" "$(field "$line" lateCallerActionCount)" \
    "$(field "$line" abortCountAfterChild)"
}

run_ma8() {
  local log="$tmp/ma8.log" port
  out="$log"
  start_scenario MA8 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma8-client.log"
  finish_scenario "$log"
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma8 "$log"
}

run_ma9() {
  local log="$tmp/ma9.log" port
  out="$log"
  start_scenario MA9 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma9-client.log"
  finish_scenario "$log"
  require_group_ok "$log" 0
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma9 "$log"
}

run_ma10() {
  local log="$tmp/ma10.log" port
  out="$log"
  start_scenario MA10 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma10-client.log"
  finish_scenario "$log"
  check_actors_distinct_ma10 "$(actors_row_ma10 "$log")"
  check_ma10 "$log"
}

run_ma11() {
  local log="$tmp/ma11.log" port
  out="$log"
  start_scenario MA11 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma11-client.log"
  finish_scenario "$log"
  check_actors_distinct_ma10 "$(actors_row_ma10 "$log")"
  check_ma11 "$log"
}

# ma_expect <record> <key> <expected> <what> — assert one field equals its expected record relation.
ma_expect() {
  local line="$1" key="$2" want="$3" what="$4"
  [ "$(field "$line" "$key")" = "$want" ] ||
    assertion_failed "$what: $key was '$(field "$line" "$key")', expected '$want'" "record: $line"
}

# actors_row_arm <log> <arm> — the actors record for one MA12/MA13 arm.
actors_row_arm() {
  local file="$1" arm="$2" line
  line="$(one_row "$file" "^ma\\|actors\\|arm=${arm}\\|" "the actors record for arm $arm")"
  require_nat "$line" "the actors record for arm $arm" worker0Tid worker1Tid callerTid
  printf '%s' "$line"
}

check_actors_distinct_arm() {
  local actors="$1" arm="$2"
  [ "$(field "$actors" worker0Tid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "$arm: the two workers recorded one thread id; the scenario was not staged" \
      "actors: $actors"
  [ "$(field "$actors" callerTid)" != "$(field "$actors" worker0Tid)" ] &&
    [ "$(field "$actors" callerTid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "$arm: the caller thread is a carrier thread; the off-carrier caller was not staged" \
      "actors: $actors"
}

# ma12_core <record> <arm> <actors> — MA12's own relational assertions per arm; exits 1 at a failed Then,
# 2 at a malformed observation. Called directly for the selected run and in a subshell on near-miss mutants.
ma12_core() {
  local line="$1" arm="$2" actors="$3" body_value body_seq finalizer_seq resume_seq late_release
  require_nat "$line" "MA12's $arm record" bodyCount bodySeq lateBodyActionCount lateReleaseCount \
    lateDeliveryAttemptCount finalizerCount finalizerSeq resumeCount resumeSeq
  ma_expect "$line" bodyCount 1 "the scripted bracket body run count"
  ma_expect "$line" finalizerCount 1 "the scripted bracket finalizer run count"
  ma_expect "$line" resumeCount 1 "the resumed parent machine action run count"
  ma_expect "$line" lateBodyActionCount 0 "the late bracket-body action count after cancellation"
  ma_expect "$line" lateDeliveryAttemptCount 0 "the late bracket-body delivery attempt count after cancellation"
  body_seq="$(field "$line" bodySeq)"
  finalizer_seq="$(field "$line" finalizerSeq)"
  resume_seq="$(field "$line" resumeSeq)"
  [ "$body_seq" -lt "$finalizer_seq" ] ||
    assertion_failed "the scripted bracket body did not run before its finalizer" \
      "bodySeq=$body_seq" "finalizerSeq=$finalizer_seq" "record: $line"
  [ "$finalizer_seq" -lt "$resume_seq" ] ||
    assertion_failed "the scripted bracket finalizer did not complete before the resumed parent machine action" \
      "finalizerSeq=$finalizer_seq" "resumeSeq=$resume_seq" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the compiled parent machine recorded no value; the scenario was not staged" "record: $line"
  case "$arm" in
    success)
      ma_expect "$line" bracketChannel ok "the bracket result channel"
      ma_expect "$line" bracketErrorKind none "the bracket result error kind"
      ma_expect "$line" bracketValue ok "the bracket result value"
      ma_expect "$line" cleanupChannel ok "the awaitCleanup channel"
      ma_expect "$line" cleanupErrorKind none "the awaitCleanup error kind"
      ma_expect "$line" finalizerHandoff ok "the finalizer handoff"
      ma_expect "$line" lateReleaseCount 0 "the late release count"
      ;;
    bodyError)
      ma_expect "$line" bracketChannel exceptValue "the bracket result channel"
      ma_expect "$line" bracketErrorKind userError "the bracket result error kind"
      ma_expect "$line" bracketValue ma12-body-error "the preserved body channel error value"
      ma_expect "$line" cleanupChannel ok "the awaitCleanup channel"
      ma_expect "$line" cleanupErrorKind none "the awaitCleanup error kind"
      ma_expect "$line" finalizerHandoff ok "the finalizer handoff"
      ma_expect "$line" lateReleaseCount 0 "the late release count"
      ;;
    finOverValue | finOverBodyError)
      ma_expect "$line" bracketChannel exceptValue "the bracket result channel"
      ma_expect "$line" bracketErrorKind userError "the bracket result error kind"
      ma_expect "$line" bracketValue ma12-finalizer-error "the finalizer failure value winning over the body outcome"
      ma_expect "$line" cleanupChannel ok "the awaitCleanup channel"
      ma_expect "$line" cleanupErrorKind none "the awaitCleanup error kind"
      ma_expect "$line" finalizerHandoff error "the finalizer handoff"
      ma_expect "$line" lateReleaseCount 0 "the late release count"
      ;;
    cancelClean)
      ma_expect "$line" bracketChannel exceptValue "the bracket result channel"
      ma_expect "$line" bracketErrorKind userError "the bracket result error kind"
      ma_expect "$line" bracketValue ma12-cancel-sentinel "the preserved cancellation sentinel value"
      ma_expect "$line" cleanupChannel ok "the awaitCleanup channel"
      ma_expect "$line" cleanupErrorKind none "the awaitCleanup error kind"
      ma_expect "$line" finalizerHandoff ok "the finalizer handoff"
      ma_expect "$line" lateReleaseCount 1 "the late release count"
      ;;
    cancelFail)
      ma_expect "$line" bracketChannel exceptValue "the bracket result channel"
      ma_expect "$line" bracketErrorKind userError "the bracket result error kind"
      ma_expect "$line" bracketValue ma12-cancel-sentinel "the preserved cancellation sentinel value"
      ma_expect "$line" cleanupChannel exceptValue "the awaitCleanup channel"
      ma_expect "$line" cleanupErrorKind userError "the awaitCleanup error kind"
      ma_expect "$line" cleanupError ma12-finalizer-error "the awaitCleanup finalizer failure value"
      ma_expect "$line" finalizerHandoff error "the finalizer handoff"
      ma_expect "$line" lateReleaseCount 1 "the late release count"
      ;;
    *) setup_error "unknown MA12 arm: $arm" ;;
  esac
  return 0
}

expect_ma12_rejected() {
  local mutant="$1" arm="$2" actors="$3" what="$4" rc
  ( ma12_core "$mutant" "$arm" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA12 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma12_self_controls() {
  local line="$1" arm="$2" actors="$3" mutant
  mutant="$(printf '%s' "$line" | sed 's/|bodyCount=[^|]*/|bodyCount=2/')"
  expect_ma12_rejected "$mutant" "$arm" "$actors" "bodyCount"
  mutant="$(printf '%s' "$line" | sed 's/|finalizerCount=[^|]*/|finalizerCount=2/')"
  expect_ma12_rejected "$mutant" "$arm" "$actors" "finalizerCount"
  mutant="$(printf '%s' "$line" | sed 's/|resumeCount=[^|]*/|resumeCount=2/')"
  expect_ma12_rejected "$mutant" "$arm" "$actors" "resumeCount"
  mutant="$(printf '%s' "$line" | sed 's/|finalizerSeq=[^|]*/|finalizerSeq=999999/')"
  expect_ma12_rejected "$mutant" "$arm" "$actors" "finalizerSeq"
  mutant="$(printf '%s' "$line" | sed 's/|bracketValue=[^|]*/|bracketValue=mutated-value/')"
  expect_ma12_rejected "$mutant" "$arm" "$actors" "bracketValue"
  mutant="$(printf '%s' "$line" | sed 's/|lateDeliveryAttemptCount=[^|]*/|lateDeliveryAttemptCount=1/')"
  expect_ma12_rejected "$mutant" "$arm" "$actors" "lateDeliveryAttemptCount"
  case "$arm" in
    success)
      mutant="$(printf '%s' "$line" | sed 's/|bracketChannel=[^|]*/|bracketChannel=exceptValue/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "bracketChannel"
      ;;
    bodyError)
      mutant="$(printf '%s' "$line" | sed 's/|bracketErrorKind=[^|]*/|bracketErrorKind=other/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "bracketErrorKind"
      ;;
    finOverValue | finOverBodyError)
      mutant="$(printf '%s' "$line" | sed 's/|finalizerHandoff=[^|]*/|finalizerHandoff=ok/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "finalizerHandoff"
      ;;
    cancelClean)
      mutant="$(printf '%s' "$line" | sed 's/|lateBodyActionCount=[^|]*/|lateBodyActionCount=1/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "lateBodyActionCount"
      mutant="$(printf '%s' "$line" | sed 's/|lateReleaseCount=[^|]*/|lateReleaseCount=0/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "lateReleaseCount"
      ;;
    cancelFail)
      mutant="$(printf '%s' "$line" | sed 's/|cleanupChannel=[^|]*/|cleanupChannel=ok/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "cleanupChannel"
      mutant="$(printf '%s' "$line" | sed 's/|cleanupError=[^|]*/|cleanupError=mutated-value/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "cleanupError"
      mutant="$(printf '%s' "$line" | sed 's/|lateBodyActionCount=[^|]*/|lateBodyActionCount=1/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "lateBodyActionCount"
      mutant="$(printf '%s' "$line" | sed 's/|lateReleaseCount=[^|]*/|lateReleaseCount=0/')"
      expect_ma12_rejected "$mutant" "$arm" "$actors" "lateReleaseCount"
      ;;
  esac
}

check_ma12() {
  local log="$1" arm line actors
  for arm in success bodyError finOverValue finOverBodyError cancelClean cancelFail; do
    line="$(one_row "$log" "^ma12\\|arm=${arm}\\|" "MA12's $arm record")"
    actors="$(actors_row_arm "$log" "$arm")"
    check_actors_distinct_arm "$actors" "$arm"
    ma12_self_controls "$line" "$arm" "$actors"
    ma12_core "$line" "$arm" "$actors"
    printf 'machine-await-contract|MA12|arm=%s|finalizerSeq=%s|resumeSeq=%s|bracketChannel=%s|bracketValue=%s|cleanupChannel=%s|cleanupErrorKind=%s\n' \
      "$arm" "$(field "$line" finalizerSeq)" "$(field "$line" resumeSeq)" \
      "$(field "$line" bracketChannel)" "$(field "$line" bracketValue)" \
      "$(field "$line" cleanupChannel)" "$(field "$line" cleanupErrorKind)"
  done
}

# ma13_core <record> <arm> <actors> — MA13's own relational assertions per arm.
ma13_core() {
  local line="$1" arm="$2" actors="$3" w0 w1 body_value body_seq finalizer_seq resume_seq cleanup_seq
  w0="$(field "$actors" worker0Tid)"
  w1="$(field "$actors" worker1Tid)"
  require_nat "$line" "MA13's $arm record" bodyCount bodySeq lateBodyActionCount lateReleaseCount \
    lateDeliveryAttemptCount finalizerCount finalizerSeq resumeCount resumeSeq \
    cleanupRegisterCount cleanupRunCount cleanupSeq ownerActionCount nonOwnerActionCount
  ma_expect "$line" bodyCount 1 "the scripted bracket body run count"
  ma_expect "$line" finalizerCount 1 "the scripted bracket finalizer run count"
  ma_expect "$line" resumeCount 1 "the resumed pinned parent action run count"
  ma_expect "$line" cleanupRegisterCount 1 "the scope cleanup registration count"
  ma_expect "$line" cleanupRunCount 1 "the scope cleanup execution count"
  ma_expect "$line" bodyTid "$w1" "the scripted bracket body firing thread"
  ma_expect "$line" resumeTid "$w0" "the resumed pinned parent action firing thread"
  ma_expect "$line" cleanupRegisterTid "$w0" "the scope cleanup registration firing thread"
  ma_expect "$line" cleanupRunTid "$w0" "the scope cleanup execution firing thread"
  ma_expect "$line" ownerActionCount 3 "the owner-lane resumed action count"
  ma_expect "$line" nonOwnerActionCount 0 "the off-owner resumed action count"
  case "$(field "$line" finalizerTid)" in
    "$w0" | "$w1") ;;
    *) assertion_failed "the scripted bracket finalizer did not run on a carrier thread" \
         "finalizerTid=$(field "$line" finalizerTid)" "worker0Tid=$w0" "worker1Tid=$w1" "record: $line" ;;
  esac
  body_seq="$(field "$line" bodySeq)"
  finalizer_seq="$(field "$line" finalizerSeq)"
  resume_seq="$(field "$line" resumeSeq)"
  cleanup_seq="$(field "$line" cleanupSeq)"
  [ "$body_seq" -lt "$finalizer_seq" ] ||
    assertion_failed "the scripted bracket body did not run before its finalizer" \
      "bodySeq=$body_seq" "finalizerSeq=$finalizer_seq" "record: $line"
  [ "$finalizer_seq" -lt "$resume_seq" ] ||
    assertion_failed "the scripted bracket finalizer did not complete before the resumed pinned caller action" \
      "finalizerSeq=$finalizer_seq" "resumeSeq=$resume_seq" "record: $line"
  [ "$resume_seq" -lt "$cleanup_seq" ] ||
    assertion_failed "the scope cleanup did not run after the resumed pinned caller registration" \
      "resumeSeq=$resume_seq" "cleanupSeq=$cleanup_seq" "record: $line"
  ma_expect "$line" resultChannel ok "the placed pinned machine result channel"
  ma_expect "$line" error none "the placed pinned machine outer error"
  ma_expect "$line" closed none "the placed pinned machine closed settlement"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the compiled pinned parent machine recorded no value; the scenario was not staged" "record: $line"
  ma_expect "$line" resultValue "$body_value" "the placed pinned machine result value relation"
  ma_expect "$line" lateBodyActionCount 0 "the late bracket-body action count after cancellation"
  ma_expect "$line" lateDeliveryAttemptCount 0 "the late bracket-body delivery attempt count after cancellation"
  case "$arm" in
    success)
      ma_expect "$line" bracketChannel ok "the bracket result channel"
      ma_expect "$line" bracketErrorKind none "the bracket result error kind"
      ma_expect "$line" bracketValue ok "the bracket result value"
      ma_expect "$line" finalizerHandoff ok "the finalizer handoff"
      ma_expect "$line" lateReleaseCount 0 "the late release count"
      ;;
    finFail)
      ma_expect "$line" bracketChannel exceptValue "the bracket result channel"
      ma_expect "$line" bracketErrorKind userError "the bracket result error kind"
      ma_expect "$line" bracketValue ma13-finalizer-error "the finalizer failure value"
      ma_expect "$line" finalizerHandoff error "the finalizer handoff"
      ma_expect "$line" lateReleaseCount 0 "the late release count"
      ;;
    cancel)
      ma_expect "$line" bracketChannel exceptValue "the bracket result channel"
      ma_expect "$line" bracketErrorKind userError "the bracket result error kind"
      ma_expect "$line" bracketValue ma13-cancel-sentinel "the preserved cancellation sentinel value"
      ma_expect "$line" finalizerHandoff ok "the finalizer handoff"
      ma_expect "$line" lateReleaseCount 1 "the late release count"
      ;;
    *) setup_error "unknown MA13 arm: $arm" ;;
  esac
  return 0
}

expect_ma13_rejected() {
  local mutant="$1" arm="$2" actors="$3" what="$4" rc
  ( ma13_core "$mutant" "$arm" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA13 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma13_self_controls() {
  local line="$1" arm="$2" actors="$3" mutant
  mutant="$(printf '%s' "$line" | sed 's/|bodyCount=[^|]*/|bodyCount=2/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "bodyCount"
  mutant="$(printf '%s' "$line" | sed 's/|finalizerCount=[^|]*/|finalizerCount=2/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "finalizerCount"
  mutant="$(printf '%s' "$line" | sed 's/|bodyTid=[^|]*/|bodyTid=999999/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "bodyTid"
  mutant="$(printf '%s' "$line" | sed 's/|resumeTid=[^|]*/|resumeTid=999999/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "resumeTid"
  mutant="$(printf '%s' "$line" | sed 's/|ownerActionCount=[^|]*/|ownerActionCount=2/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "ownerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|nonOwnerActionCount=[^|]*/|nonOwnerActionCount=1/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "nonOwnerActionCount"
  mutant="$(printf '%s' "$line" | sed 's/|finalizerSeq=[^|]*/|finalizerSeq=999999/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "finalizerSeq"
  mutant="$(printf '%s' "$line" | sed 's/|cleanupRunTid=[^|]*/|cleanupRunTid=999999/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "cleanupRunTid"
  mutant="$(printf '%s' "$line" | sed 's/|resultValue=[^|]*/|resultValue=mutated-value/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "resultValue"
  mutant="$(printf '%s' "$line" | sed 's/|bracketValue=[^|]*/|bracketValue=mutated-value/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "bracketValue"
  mutant="$(printf '%s' "$line" | sed 's/|lateDeliveryAttemptCount=[^|]*/|lateDeliveryAttemptCount=1/')"
  expect_ma13_rejected "$mutant" "$arm" "$actors" "lateDeliveryAttemptCount"
  case "$arm" in
    success)
      mutant="$(printf '%s' "$line" | sed 's/|lateReleaseCount=[^|]*/|lateReleaseCount=1/')"
      expect_ma13_rejected "$mutant" "$arm" "$actors" "lateReleaseCount"
      ;;
    finFail)
      mutant="$(printf '%s' "$line" | sed 's/|finalizerHandoff=[^|]*/|finalizerHandoff=ok/')"
      expect_ma13_rejected "$mutant" "$arm" "$actors" "finalizerHandoff"
      ;;
    cancel)
      mutant="$(printf '%s' "$line" | sed 's/|lateBodyActionCount=[^|]*/|lateBodyActionCount=1/')"
      expect_ma13_rejected "$mutant" "$arm" "$actors" "lateBodyActionCount"
      mutant="$(printf '%s' "$line" | sed 's/|lateReleaseCount=[^|]*/|lateReleaseCount=0/')"
      expect_ma13_rejected "$mutant" "$arm" "$actors" "lateReleaseCount"
      ;;
  esac
}

check_ma13() {
  local log="$1" arm line actors
  for arm in success finFail cancel; do
    line="$(one_row "$log" "^ma13\\|arm=${arm}\\|" "MA13's $arm record")"
    actors="$(actors_row_arm "$log" "$arm")"
    check_actors_distinct_arm "$actors" "$arm"
    ma13_self_controls "$line" "$arm" "$actors"
    ma13_core "$line" "$arm" "$actors"
    printf 'machine-await-contract|MA13|arm=%s|bodyTid=%s|finalizerSeq=%s|resumeTid=%s|resumeSeq=%s|cleanupRunTid=%s|ownerActionCount=%s|bracketValue=%s\n' \
      "$arm" "$(field "$line" bodyTid)" "$(field "$line" finalizerSeq)" \
      "$(field "$line" resumeTid)" "$(field "$line" resumeSeq)" \
      "$(field "$line" cleanupRunTid)" "$(field "$line" ownerActionCount)" \
      "$(field "$line" bracketValue)"
  done
}

run_ma12() {
  local log="$tmp/ma12.log"
  out="$log"
  start_scenario MA12 "$log"
  finish_scenario "$log"
  check_ma12 "$log"
}

run_ma13() {
  local log="$tmp/ma13.log" arm port
  out="$log"
  start_scenario MA13 "$log"
  for arm in success finFail cancel; do
    port="$(ready_port "$log" "$arm")"
    client_run "$port" hold "$tmp/ma13-${arm}-client.log"
  done
  finish_scenario "$log"
  for arm in success finFail cancel; do
    require_group_ok "$log" "$arm"
  done
  check_ma13 "$log"
}

# hex_of <text> — the lowercase hex encoding of the text's bytes.
hex_of() {
  printf '%s' "$1" | od -An -tx1 | tr -d '[:space:]'
}

check_hold_client_hex() { # <file> <expected-text> <arm> <what>
  local file="$1" expected="$2" arm="$3" what="$4" row want len
  row="$(one_row "$file" '^client\|mode=hold\|' "the loopback client row for $arm $what")"
  want="$(hex_of "$expected")"
  len="$(printf '%s' "$expected" | wc -c | tr -d ' ')"
  ma_expect "$row" replyHex "$want" "$arm $what peer bytes"
  ma_expect "$row" replyLen "$len" "$arm $what peer length"
  ma_expect "$row" eof 1 "$arm $what peer eof"
}

check_stall_client() { # <file> <arm>
  local file="$1" arm="$2" row
  row="$(one_row "$file" '^client\|mode=stall\|sentHex=' "the stalled loopback peer row for $arm")"
  ma_expect "$row" drained yes "$arm stalled peer drain"
}

run_stall_arm() { # <log> <scenario> <tag>
  local log="$1" name="$2" tag="$3" port cout fifo cpid wrc
  port="$(ready_port "$log" "$tag")"
  cout="$tmp/${name}-${tag}-client.log"
  fifo="$tmp/${name}-${tag}-drain.fifo"
  rm -f "$fifo"
  mkfifo "$fifo" || setup_error "$name $tag: cannot create the stalled-peer drain fifo"
  start_client "$port" stall "$cout" "$fifo"
  cpid="${client_pids[${#client_pids[@]}-1]}"
  wait_for_line "$log" "^ma\\|drain${tag}=ready\$" "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "$name $tag: the caller did not reach the drain point" "$(tail -n 20 "$log")"
    fi
    setup_error "$name $tag: the caller exited before reaching the drain point" "$(tail -n 20 "$log")"
  fi
  exec 3<>"$fifo" || setup_error "$name $tag: cannot open the stalled-peer drain fifo"
  printf 'd' >&3 || setup_error "$name $tag: cannot release the stalled peer"
  exec 3>&-
  exec 3<&-
  wait_client "$cpid" "$cout"
  check_stall_client "$cout" "$name-$tag"
}

# ma14_core <record> <arm> <actors> — MA14's own relational assertions.
ma14_core() {
  local line="$1" arm="$2" actors="$3" w0 p detail body_value
  w0="$(field "$actors" worker0Tid)"
  case "$arm" in
    compiled)
      require_nat "$line" "MA14 compiled record" resumeCount ownerActionCount nonOwnerActionCount
      ma_expect "$line" ownerTid "$w0" "compiled ownerTid vs worker0Tid"
      ma_expect "$line" resumeTid "$w0" "compiled resume thread"
      ma_expect "$line" resumeCount 6 "compiled settlement count"
      ma_expect "$line" ownerActionCount 6 "compiled owner-lane continuation count"
      ma_expect "$line" nonOwnerActionCount 0 "compiled off-owner continuation count"
      for p in sendOne sendTwo sendAll emptySend emptyAll afterEmpty; do
        ma_expect "$line" "${p}Class" ok "$arm ${p} channel"
        ma_expect "$line" "${p}Kind" none "$arm ${p} error kind"
        ma_expect "$line" "${p}DetailLen" 0 "$arm ${p} detail length"
      done
      ma_expect "$line" resultChannel ok "compiled placement channel"
      ma_expect "$line" error none "compiled placement outer error"
      ma_expect "$line" closed none "compiled closed settlement"
      body_value="$(field "$line" bodyValue)"
      [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
        setup_error "MA14 compiled: the machine recorded no body value" "record: $line"
      ma_expect "$line" resultValue "$body_value" "compiled result value relation"
      ;;
    direct)
      require_nat "$line" "MA14 direct record" directSendCount directAllCount
      ma_expect "$line" ownerTid "$w0" "direct ownerTid vs worker0Tid"
      for p in directSend directAll; do
        ma_expect "$line" "${p}Class" ok "$arm ${p} channel"
        ma_expect "$line" "${p}Kind" none "$arm ${p} error kind"
        ma_expect "$line" "${p}DetailLen" 0 "$arm ${p} detail length"
        ma_expect "$line" "${p}Count" 1 "$arm ${p} settlement count"
        ma_expect "$line" "${p}ResumeTid" "$w0" "$arm ${p} resume thread"
      done
      ;;
    control)
      require_nat "$line" "MA14 control record" controlCount
      ma_expect "$line" ownerTid "$w0" "control ownerTid vs worker0Tid"
      ma_expect "$line" controlTid "$w0" "control send thread"
      ma_expect "$line" controlCount 1 "control sendAll count"
      ;;
    *) setup_error "unknown MA14 arm: $arm" ;;
  esac
}

expect_ma14_rejected() {
  local mutant="$1" arm="$2" actors="$3" what="$4" rc
  ( ma14_core "$mutant" "$arm" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA14 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma14_self_controls() {
  local line="$1" arm="$2" actors="$3" mutant
  case "$arm" in
    compiled)
      mutant="$(printf '%s' "$line" | sed 's/|resumeCount=[^|]*/|resumeCount=5/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "resumeCount"
      mutant="$(printf '%s' "$line" | sed 's/|ownerActionCount=[^|]*/|ownerActionCount=5/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "ownerActionCount"
      mutant="$(printf '%s' "$line" | sed 's/|nonOwnerActionCount=[^|]*/|nonOwnerActionCount=1/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "nonOwnerActionCount"
      mutant="$(printf '%s' "$line" | sed 's/|sendOneClass=[^|]*/|sendOneClass=error/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "sendOneClass"
      mutant="$(printf '%s' "$line" | sed 's/|sendOneKind=[^|]*/|sendOneKind=io/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "sendOneKind"
      mutant="$(printf '%s' "$line" | sed 's/|emptySendKind=[^|]*/|emptySendKind=closed/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "emptySendKind"
      mutant="$(printf '%s' "$line" | sed 's/|resumeTid=[^|]*/|resumeTid=999999/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "resumeTid"
      mutant="$(printf '%s' "$line" | sed 's/|resultValue=[^|]*/|resultValue=mutated-value/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "resultValue"
      ;;
    direct)
      mutant="$(printf '%s' "$line" | sed 's/|directSendCount=[^|]*/|directSendCount=2/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "directSendCount"
      mutant="$(printf '%s' "$line" | sed 's/|directAllClass=[^|]*/|directAllClass=error/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "directAllClass"
      mutant="$(printf '%s' "$line" | sed 's/|directSendResumeTid=[^|]*/|directSendResumeTid=999999/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "directSendResumeTid"
      mutant="$(printf '%s' "$line" | sed 's/|directAllKind=[^|]*/|directAllKind=io/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "directAllKind"
      ;;
    control)
      mutant="$(printf '%s' "$line" | sed 's/|controlCount=[^|]*/|controlCount=0/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "controlCount"
      mutant="$(printf '%s' "$line" | sed 's/|controlTid=[^|]*/|controlTid=999999/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "controlTid"
      mutant="$(printf '%s' "$line" | sed 's/|ownerTid=[^|]*/|ownerTid=999999/')"
      expect_ma14_rejected "$mutant" "$arm" "$actors" "ownerTid"
      ;;
  esac
}

check_ma14() {
  local log="$1" arm line actors want
  for arm in compiled direct control; do
    line="$(one_row "$log" "^ma14\\|arm=${arm}\\|" "MA14's $arm record")"
    actors="$(actors_row_arm "$log" "$arm")"
    check_actors_distinct_arm "$actors" "$arm"
    ma14_self_controls "$line" "$arm" "$actors"
    ma14_core "$line" "$arm" "$actors"
    case "$arm" in
      compiled)
        want=$'ma14-one\nma14-two\nma14-a\nma14-b\nma14-c\nma14-after-empty\n'
        check_hold_client_hex "$tmp/ma14-compiled-client.log" "$want" "$arm" "compiled payload"
        ;;
      direct)
        want=$'ma14-direct-one\nma14-direct-a\nma14-direct-b\n'
        check_hold_client_hex "$tmp/ma14-direct-client.log" "$want" "$arm" "direct payload"
        ;;
      control)
        want=$'ma14-control-send\nma14-control-a\nma14-control-b\n'
        check_hold_client_hex "$tmp/ma14-control-client.log" "$want" "$arm" "control payload"
        ;;
    esac
    printf 'machine-await-contract|MA14|arm=%s|ownerTid=%s\n' \
      "$arm" "$(field "$line" ownerTid)"
  done
}

# ma15_core <record> <arm> <actors> — MA15's own relational assertions.
ma15_core() {
  local line="$1" arm="$2" actors="$3" w0 p detail
  w0="$(field "$actors" worker0Tid)"
  case "$arm" in
    refuse)
      require_nat "$line" "MA15 refuse record" absentSendCount absentAllCount \
        foreignSendCount foreignAllCount refuseControlCount
      ma_expect "$line" ownerTid "$w0" "refuse ownerTid vs worker0Tid"
      ma_expect "$line" refuseControlClass ok "refuse valid owner-lane control channel"
      ma_expect "$line" refuseControlKind none "refuse valid owner-lane control error kind"
      ma_expect "$line" refuseControlDetailLen 0 "refuse valid owner-lane control detail length"
      ma_expect "$line" refuseControlCount 1 "refuse valid owner-lane control settlement count"
      ma_expect "$line" refuseControlResumeTid "$w0" "refuse valid control resume thread"
      for p in absentSend absentAll foreignSend foreignAll; do
        ma_expect "$line" "${p}Class" error "refuse ${p} channel"
        ma_expect "$line" "${p}Kind" io "refuse ${p} error kind"
        ma_expect "$line" "${p}Count" 1 "refuse ${p} settlement count"
        detail="$(field "$line" "${p}DetailLen")"
        is_nat "$detail" && [ "$detail" -gt 0 ] ||
          assertion_failed "refuse ${p} detail length was '${detail}', not a positive decimal" \
            "record: $line"
      done
      ;;
    stopped)
      require_nat "$line" "MA15 stopped record" routeSettledCount stoppedSendCount stoppedAllCount
      ma_expect "$line" ownerTid "$w0" "stopped ownerTid vs worker0Tid"
      ma_expect "$line" routeSettledCount 1 "stopped route settled count"
      for p in stoppedSend stoppedAll; do
        ma_expect "$line" "${p}Class" error "stopped ${p} channel"
        ma_expect "$line" "${p}Kind" closed "stopped ${p} error kind"
        ma_expect "$line" "${p}DetailLen" 0 "stopped ${p} detail length"
        ma_expect "$line" "${p}Count" 1 "stopped ${p} settlement count"
      done
      ;;
    close)
      require_nat "$line" "MA15 close record" routeSettledCount afterCloseSendCount afterCloseAllCount
      ma_expect "$line" ownerTid "$w0" "close ownerTid vs worker0Tid"
      ma_expect "$line" routeSettledCount 1 "close route settled count"
      for p in afterCloseSend afterCloseAll; do
        ma_expect "$line" "${p}Class" error "close ${p} channel"
        ma_expect "$line" "${p}Kind" io "close ${p} error kind"
        ma_expect "$line" "${p}Count" 1 "close ${p} settlement count"
        detail="$(field "$line" "${p}DetailLen")"
        is_nat "$detail" && [ "$detail" -gt 0 ] ||
          assertion_failed "close ${p} detail length was '${detail}', not a positive decimal" \
            "record: $line"
      done
      ;;
    parkedclose)
      require_nat "$line" "MA15 parkedclose record" parkedBeforeStop closedCount \
        afterLateCount routeSettledCount
      ma_expect "$line" ownerTid "$w0" "parkedclose ownerTid vs worker0Tid"
      ma_expect "$line" parkedBeforeStop 0 "parkedclose premature settlement count"
      ma_expect "$line" routeSettledCount 1 "parkedclose route settled count"
      ma_expect "$line" closedClass error "parkedclose channel"
      ma_expect "$line" closedKind closed "parkedclose error kind"
      ma_expect "$line" closedDetailLen 0 "parkedclose detail length"
      ma_expect "$line" closedCount 1 "parkedclose settlement count"
      ma_expect "$line" closedResumeTid "$w0" "parkedclose resume thread"
      ma_expect "$line" afterLateCount 1 "parkedclose count after late completion"
      ;;
    *) setup_error "unknown MA15 arm: $arm" ;;
  esac
}

expect_ma15_rejected() {
  local mutant="$1" arm="$2" actors="$3" what="$4" rc
  ( ma15_core "$mutant" "$arm" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA15 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma15_self_controls() {
  local line="$1" arm="$2" actors="$3" mutant
  case "$arm" in
    refuse)
      mutant="$(printf '%s' "$line" | sed 's/|refuseControlClass=[^|]*/|refuseControlClass=error/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "refuseControlClass"
      mutant="$(printf '%s' "$line" | sed 's/|refuseControlCount=[^|]*/|refuseControlCount=0/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "refuseControlCount"
      mutant="$(printf '%s' "$line" | sed 's/|absentSendClass=[^|]*/|absentSendClass=ok/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "absentSendClass"
      mutant="$(printf '%s' "$line" | sed 's/|absentSendKind=[^|]*/|absentSendKind=closed/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "absentSendKind"
      mutant="$(printf '%s' "$line" | sed 's/|absentSendDetailLen=[^|]*/|absentSendDetailLen=0/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "absentSendDetailLen"
      mutant="$(printf '%s' "$line" | sed 's/|foreignAllCount=[^|]*/|foreignAllCount=2/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "foreignAllCount"
      mutant="$(printf '%s' "$line" | sed 's/|foreignSendKind=[^|]*/|foreignSendKind=closed/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "foreignSendKind"
      ;;
    stopped)
      mutant="$(printf '%s' "$line" | sed 's/|routeSettledCount=[^|]*/|routeSettledCount=0/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "routeSettledCount"
      mutant="$(printf '%s' "$line" | sed 's/|stoppedSendClass=[^|]*/|stoppedSendClass=ok/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "stoppedSendClass"
      mutant="$(printf '%s' "$line" | sed 's/|stoppedSendKind=[^|]*/|stoppedSendKind=io/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "stoppedSendKind"
      mutant="$(printf '%s' "$line" | sed 's/|stoppedAllDetailLen=[^|]*/|stoppedAllDetailLen=1/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "stoppedAllDetailLen"
      mutant="$(printf '%s' "$line" | sed 's/|stoppedAllCount=[^|]*/|stoppedAllCount=0/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "stoppedAllCount"
      ;;
    close)
      mutant="$(printf '%s' "$line" | sed 's/|afterCloseSendClass=[^|]*/|afterCloseSendClass=ok/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "afterCloseSendClass"
      mutant="$(printf '%s' "$line" | sed 's/|afterCloseSendKind=[^|]*/|afterCloseSendKind=closed/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "afterCloseSendKind"
      mutant="$(printf '%s' "$line" | sed 's/|afterCloseSendDetailLen=[^|]*/|afterCloseSendDetailLen=0/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "afterCloseSendDetailLen"
      mutant="$(printf '%s' "$line" | sed 's/|afterCloseAllCount=[^|]*/|afterCloseAllCount=2/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "afterCloseAllCount"
      mutant="$(printf '%s' "$line" | sed 's/|routeSettledCount=[^|]*/|routeSettledCount=0/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "routeSettledCount"
      ;;
    parkedclose)
      mutant="$(printf '%s' "$line" | sed 's/|parkedBeforeStop=[^|]*/|parkedBeforeStop=1/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "parkedBeforeStop"
      mutant="$(printf '%s' "$line" | sed 's/|closedClass=[^|]*/|closedClass=ok/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "closedClass"
      mutant="$(printf '%s' "$line" | sed 's/|closedKind=[^|]*/|closedKind=io/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "closedKind"
      mutant="$(printf '%s' "$line" | sed 's/|closedDetailLen=[^|]*/|closedDetailLen=1/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "closedDetailLen"
      mutant="$(printf '%s' "$line" | sed 's/|closedCount=[^|]*/|closedCount=2/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "closedCount"
      mutant="$(printf '%s' "$line" | sed 's/|closedResumeTid=[^|]*/|closedResumeTid=999999/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "closedResumeTid"
      mutant="$(printf '%s' "$line" | sed 's/|afterLateCount=[^|]*/|afterLateCount=0/')"
      expect_ma15_rejected "$mutant" "$arm" "$actors" "afterLateCount"
      ;;
  esac
}

check_ma15() {
  local log="$1" arm line actors
  for arm in refuse stopped close parkedclose; do
    line="$(one_row "$log" "^ma15\\|arm=${arm}\\|" "MA15's $arm record")"
    actors="$(actors_row_arm "$log" "$arm")"
    check_actors_distinct_arm "$actors" "$arm"
    ma15_self_controls "$line" "$arm" "$actors"
    ma15_core "$line" "$arm" "$actors"
    case "$arm" in
      refuse)
        check_hold_client_hex "$tmp/ma15-refuse-client.log" \
          $'ma15-refuse-control\n' "$arm" "owner-lane control payload"
        ;;
      stopped)
        check_hold_client_hex "$tmp/ma15-stopped-client.log" '' "$arm" "stopped peer payload"
        ;;
      close)
        check_hold_client_hex "$tmp/ma15-close-client.log" '' "$arm" "closed peer payload"
        ;;
    esac
    printf 'machine-await-contract|MA15|arm=%s|ownerTid=%s\n' "$arm" "$(field "$line" ownerTid)"
  done
}

# ma16_core <record> <arm> <actors> — MA16's own relational assertions.
ma16_core() {
  local line="$1" arm="$2" actors="$3" w0
  w0="$(field "$actors" worker0Tid)"
  case "$arm" in
    cancelSend | cancelAll)
      require_nat "$line" "MA16 $arm record" parkedBeforeCancel cancelCount \
        afterLateCount routeSettledCount
      ma_expect "$line" ownerTid "$w0" "$arm ownerTid vs worker0Tid"
      ma_expect "$line" parkedBeforeCancel 0 "$arm premature settlement count"
      ma_expect "$line" routeSettledCount 1 "$arm route settled count"
      ma_expect "$line" cancelClass error "$arm channel"
      ma_expect "$line" cancelKind cancelled "$arm error kind"
      ma_expect "$line" cancelDetailLen 0 "$arm detail length"
      ma_expect "$line" cancelCount 1 "$arm settlement count"
      ma_expect "$line" cancelResumeTid "$w0" "$arm resume thread"
      ma_expect "$line" afterLateCount 1 "$arm count after late completion"
      ;;
    compiledStop)
      require_nat "$line" "MA16 compiledStop record" parkedBeforeStop bodyResumeCount \
        abortCount handlerClosedCount routeSettledCount
      ma_expect "$line" ownerTid "$w0" "compiledStop ownerTid vs worker0Tid"
      ma_expect "$line" parkedBeforeStop 0 "compiledStop premature resume count"
      ma_expect "$line" bodyResumeTid none "compiledStop body resume thread"
      ma_expect "$line" bodyResumeCount 0 "compiledStop body resume count"
      ma_expect "$line" abortTid "$w0" "compiledStop abort thread"
      ma_expect "$line" abortCount 1 "compiledStop abort count"
      ma_expect "$line" abortReasonKind userError "compiledStop abort reason kind"
      ma_expect "$line" abortReasonMatchesClosed yes "compiledStop abort reason vs closedError"
      ma_expect "$line" handlerClosedCount 1 "compiledStop handler closed count"
      ma_expect "$line" handlerClosedKind userError "compiledStop handler closed kind"
      ma_expect "$line" routeSettledCount 1 "compiledStop route settled count"
      ma_expect "$line" resultChannel error "compiledStop route outer settlement channel"
      ma_expect "$line" error userError "compiledStop outer error kind"
      ma_expect "$line" routeOuterMatchesClosed yes "compiledStop route outer closedError match"
      ma_expect "$line" closed yes "compiledStop closed settlement"
      ;;
    directClose)
      require_nat "$line" "MA16 directClose record" parkedBeforeStop closedCount \
        afterLateCount routeSettledCount
      ma_expect "$line" ownerTid "$w0" "directClose ownerTid vs worker0Tid"
      ma_expect "$line" parkedBeforeStop 0 "directClose premature settlement count"
      ma_expect "$line" routeSettledCount 1 "directClose route settled count"
      ma_expect "$line" closedClass error "directClose channel"
      ma_expect "$line" closedKind closed "directClose error kind"
      ma_expect "$line" closedDetailLen 0 "directClose detail length"
      ma_expect "$line" closedCount 1 "directClose settlement count"
      ma_expect "$line" closedResumeTid "$w0" "directClose resume thread"
      ma_expect "$line" afterLateCount 1 "directClose count after late completion"
      ;;
    *) setup_error "unknown MA16 arm: $arm" ;;
  esac
}

expect_ma16_rejected() {
  local mutant="$1" arm="$2" actors="$3" what="$4" rc
  ( ma16_core "$mutant" "$arm" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA16 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma16_self_controls() {
  local line="$1" arm="$2" actors="$3" mutant
  case "$arm" in
    cancelSend | cancelAll)
      mutant="$(printf '%s' "$line" | sed 's/|parkedBeforeCancel=[^|]*/|parkedBeforeCancel=1/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "parkedBeforeCancel"
      mutant="$(printf '%s' "$line" | sed 's/|cancelClass=[^|]*/|cancelClass=ok/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "cancelClass"
      mutant="$(printf '%s' "$line" | sed 's/|cancelKind=[^|]*/|cancelKind=closed/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "cancelKind"
      mutant="$(printf '%s' "$line" | sed 's/|cancelDetailLen=[^|]*/|cancelDetailLen=1/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "cancelDetailLen"
      mutant="$(printf '%s' "$line" | sed 's/|cancelCount=[^|]*/|cancelCount=2/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "cancelCount"
      mutant="$(printf '%s' "$line" | sed 's/|cancelResumeTid=[^|]*/|cancelResumeTid=999999/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "cancelResumeTid"
      mutant="$(printf '%s' "$line" | sed 's/|afterLateCount=[^|]*/|afterLateCount=0/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "afterLateCount"
      ;;
    compiledStop)
      mutant="$(printf '%s' "$line" | sed 's/|parkedBeforeStop=[^|]*/|parkedBeforeStop=1/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "parkedBeforeStop"
      mutant="$(printf '%s' "$line" | sed 's/|bodyResumeCount=[^|]*/|bodyResumeCount=1/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "bodyResumeCount"
      mutant="$(printf '%s' "$line" | sed 's/|abortCount=[^|]*/|abortCount=0/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "abortCount"
      mutant="$(printf '%s' "$line" | sed 's/|abortTid=[^|]*/|abortTid=999999/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "abortTid"
      mutant="$(printf '%s' "$line" | sed 's/|abortReasonKind=[^|]*/|abortReasonKind=other/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "abortReasonKind"
      mutant="$(printf '%s' "$line" | sed 's/|abortReasonMatchesClosed=[^|]*/|abortReasonMatchesClosed=no/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "abortReasonMatchesClosed"
      mutant="$(printf '%s' "$line" | sed 's/|handlerClosedCount=[^|]*/|handlerClosedCount=0/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "handlerClosedCount"
      mutant="$(printf '%s' "$line" | sed 's/|handlerClosedKind=[^|]*/|handlerClosedKind=other/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "handlerClosedKind"
      mutant="$(printf '%s' "$line" | sed 's/|routeSettledCount=[^|]*/|routeSettledCount=0/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "routeSettledCount"
      mutant="$(printf '%s' "$line" | sed 's/|resultChannel=[^|]*/|resultChannel=ok/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "resultChannel"
      mutant="$(printf '%s' "$line" | sed 's/|routeOuterMatchesClosed=[^|]*/|routeOuterMatchesClosed=no/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "routeOuterMatchesClosed"
      mutant="$(printf '%s' "$line" | sed 's/|error=[^|]*/|error=none/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "error"
      mutant="$(printf '%s' "$line" | sed 's/|closed=[^|]*/|closed=none/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "closed"
      ;;
    directClose)
      mutant="$(printf '%s' "$line" | sed 's/|parkedBeforeStop=[^|]*/|parkedBeforeStop=1/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "parkedBeforeStop"
      mutant="$(printf '%s' "$line" | sed 's/|closedClass=[^|]*/|closedClass=ok/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "closedClass"
      mutant="$(printf '%s' "$line" | sed 's/|closedKind=[^|]*/|closedKind=io/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "closedKind"
      mutant="$(printf '%s' "$line" | sed 's/|closedDetailLen=[^|]*/|closedDetailLen=1/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "closedDetailLen"
      mutant="$(printf '%s' "$line" | sed 's/|closedCount=[^|]*/|closedCount=2/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "closedCount"
      mutant="$(printf '%s' "$line" | sed 's/|closedResumeTid=[^|]*/|closedResumeTid=999999/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "closedResumeTid"
      mutant="$(printf '%s' "$line" | sed 's/|afterLateCount=[^|]*/|afterLateCount=0/')"
      expect_ma16_rejected "$mutant" "$arm" "$actors" "afterLateCount"
      ;;
  esac
}

check_ma16() {
  local log="$1" arm line actors
  for arm in cancelSend cancelAll compiledStop directClose; do
    line="$(one_row "$log" "^ma16\\|arm=${arm}\\|" "MA16's $arm record")"
    actors="$(actors_row_arm "$log" "$arm")"
    check_actors_distinct_arm "$actors" "$arm"
    ma16_self_controls "$line" "$arm" "$actors"
    ma16_core "$line" "$arm" "$actors"
    printf 'machine-await-contract|MA16|arm=%s|ownerTid=%s\n' "$arm" "$(field "$line" ownerTid)"
  done
}

run_ma14() {
  local log="$tmp/ma14.log" arm port
  out="$log"
  start_scenario MA14 "$log"
  for arm in compiled direct control; do
    port="$(ready_port "$log" "$arm")"
    client_run "$port" hold "$tmp/ma14-${arm}-client.log"
  done
  finish_scenario "$log"
  for arm in compiled direct control; do
    require_group_ok "$log" "$arm"
  done
  check_ma14 "$log"
}

run_ma15() {
  local log="$tmp/ma15.log" port
  out="$log"
  start_scenario MA15 "$log"
  port="$(ready_port "$log" refuse)"
  client_run "$port" hold "$tmp/ma15-refuse-client.log"
  port="$(ready_port "$log" stopped)"
  client_run "$port" hold "$tmp/ma15-stopped-client.log"
  port="$(ready_port "$log" close)"
  client_run "$port" hold "$tmp/ma15-close-client.log"
  run_stall_arm "$log" ma15 parkedclose
  finish_scenario "$log"
  require_group_ok "$log" refuse
  require_group_ok "$log" close
  check_ma15 "$log"
}

run_ma16() {
  local log="$tmp/ma16.log"
  out="$log"
  start_scenario MA16 "$log"
  run_stall_arm "$log" ma16 cancelSend
  run_stall_arm "$log" ma16 cancelAll
  run_stall_arm "$log" ma16 compiledStop
  run_stall_arm "$log" ma16 directClose
  finish_scenario "$log"
  require_group_ok "$log" cancelSend
  require_group_ok "$log" cancelAll
  check_ma16 "$log"
}

write_client_script
build_driver

case "$scenario" in
  MA1) run_ma1 ;;
  MA2) run_ma2 ;;
  MA3) run_ma3 ;;
  MA4) run_ma4 ;;
  MA5) run_ma5 ;;
  MA6) run_ma6 ;;
  MA7) run_ma7 ;;
  MA8) run_ma8 ;;
  MA9) run_ma9 ;;
  MA10) run_ma10 ;;
  MA11) run_ma11 ;;
  MA12) run_ma12 ;;
  MA13) run_ma13 ;;
  MA14) run_ma14 ;;
  MA15) run_ma15 ;;
  MA16) run_ma16 ;;
esac

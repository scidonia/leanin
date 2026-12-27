#!/usr/bin/env bash
#
# Contract for the withdrawable swept read seam, see tests/pinned-recv-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run the scenario:
#
#   nix develop -c bash tests/pinned-recv-contract.sh PR-a
#
# PR-a drives the public `Runtime.Io.recvStallWithdrawable` over one owner carrier loop, one harness clock
# installed on that loop's wheel, and one in-process local loopback peer. The shell parses the caller's
# single structured record and owns the assertions.
#
# PR-g is a literal docs detector over docs/interface.md, docs/async-guide.md and
# docs/design/12-machine-spec.md; it needs no Lean build or driver and checks the affirmative control
# anchors before the required new rows/notes and retained anchors.
#
# PR-h drives the public `LeanIn.Runtime.PinnedConn.recvAsync` over compiled pinned-body machine awaits and
# direct/monadic steps with public task cancellation and owner close, plus a local loopback peer; the shell
# parses the caller's single structured record and owns the assertions.
#
# PR-i is a read-only literal docs detector over the same three reader-facing pages; it needs no Lean build
# or driver, checks the affirmative control anchors before the required plain-receive rows/notes and
# retained anchors, and rejects a missing, repeated, extra or malformed record or field.
#
# Exit: 0 when the scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup error (build,
# compile, link, run, watchdog, missing/repeated/malformed record or field).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_RECV_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_RECV_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  PR-a | PR-b | PR-c | PR-d | PR-e | PR-f | PR-g | PR-h | PR-i) ;;
  *)
    printf 'setup error: usage: %s PR-a|PR-b|PR-c|PR-d|PR-e|PR-f|PR-g|PR-h|PR-i\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-recv-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-recv-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

assert_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(field "$record" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)" "record=[$record]"
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# --- PR-g: literal docs detector over the three tracked reader-facing pages ---
pr_g_bit() {
  if grep -Fq -- "$2" "$1"; then printf 1; else printf 0; fi
}

pr_g_exact_bit() {
  if grep -Fxq -- "$2" "$1"; then printf 1; else printf 0; fi
}

pr_g_spec_row_bit() {
  if awk '
    index($0, "| Controlled pinned receive (`PinnedConn.recvWith?`) |") == 1 {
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

pr_g_detect() {
  local iface="docs/interface.md"
  local async="docs/async-guide.md"
  local spec="docs/design/12-machine-spec.md"
  local ctlIfacePinnedRow ctlAsyncPinnedBody ctlSpecOpRouteRow
  # Pass 1: affirmative controls over existing anchors, evaluated before any new literal.
  ctlIfacePinnedRow="$(pr_g_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recv?` | pinned |')"
  ctlAsyncPinnedBody="$(pr_g_bit "$async" '**Pinned-body machines.**')"
  ctlSpecOpRouteRow="$(pr_g_bit "$spec" '| Op-route await |')"
  # Pass 2: required new rows/notes and retained anchors.
  local ifaceRecvWithRow ifaceStallWithdrawableRow ifaceNoteHeading ifaceNoteMachineOp \
    ifaceNoteControls ifaceNoteResultShape ifaceNoteCancelled ifaceNoteClosed ifaceNoteIo \
    ifaceNoteWithdrawalLimit ifaceNoteNativeLimit ifaceRetainedReceiveOps \
    ifaceRetainedRecvRow ifaceRetainedTimeoutRow ifaceRetainedAfterRow \
    ifaceRetainedRecvOtherRow ifaceRetainedStreamNote
  ifaceRecvWithRow="$(pr_g_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |')"
  ifaceStallWithdrawableRow="$(pr_g_exact_bit "$iface" '| `LeanIn.Runtime.Io.recvStallWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |')"
  ifaceNoteHeading="$(pr_g_bit "$iface" '**A pinned connection exposes a controlled machine-awaitable receive.**')"
  ifaceNoteMachineOp="$(pr_g_bit "$iface" 'is a machine-op through `Machine.awaitOp push`/`Task.Async.await`')"
  ifaceNoteControls="$(pr_g_bit "$iface" 'Its per-call controls are `size : UInt64` (default 65536), an optional `deadline : Option Std.Time.Millisecond.Offset` and an optional caller-owned `stop : Option (Task.Task Unit)`.')"
  ifaceNoteResultShape="$(pr_g_bit "$iface" 'The result value is Option-shaped directly: `some (some bytes)` is data, including a short read (one read per call, no hidden retry or accumulation); `some none` is clean end of stream; outer `none` is per-call deadline or stall expiry.')"
  ifaceNoteCancelled="$(pr_g_bit "$iface" 'The typed `LeanIn.Net.Error` channel preserves `.cancelled` when the caller stop fires')"
  ifaceNoteClosed="$(pr_g_bit "$iface" '`.closed` when this operation arbitrates')"
  ifaceNoteIo="$(pr_g_bit "$iface" '`.io` for a raw read or loop failure with its carrier description')"
  ifaceNoteWithdrawalLimit="$(pr_g_bit "$iface" '**Withdrawal limit:** an accepted native libuv read cannot be recalled')"
  ifaceNoteNativeLimit="$(pr_g_bit "$iface" 'the later native completion is consumed into a discarded outcome.')"
  ifaceRetainedReceiveOps="$(pr_g_bit "$iface" 'Existing pinned receive operations — `PinnedConn.recv?`, `recvTimeout`, `recvTimeoutAfterSubmit` and the other pinned monad receives — remain pinned monad APIs with their signatures unchanged.')"
  ifaceRetainedRecvRow="$(pr_g_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recv?` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ifaceRetainedTimeoutRow="$(pr_g_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvTimeout` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ifaceRetainedAfterRow="$(pr_g_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvTimeoutAfterSubmit` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ifaceRetainedRecvOtherRow="$(pr_g_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recv` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ifaceRetainedStreamNote="$(pr_g_bit "$iface" '**A pinned connection exposes a stream record that generic readers compose over.**')"
  local asyncControlledHeading asyncRecvWithName asyncRouteLowering asyncControls \
    asyncOptionResult asyncTypedCancelled asyncTypedClosed asyncTypedClosedOwner asyncTypedIo \
    asyncWithdrawalLimit asyncRetainedPinnedBody asyncRetainedLowering asyncRetainedCloseText
  asyncControlledHeading="$(pr_g_bit "$async" '**Controlled pinned receive through the op route.**')"
  asyncRecvWithName="$(pr_g_bit "$async" 'PinnedConn.recvWith?')"
  asyncRouteLowering="$(pr_g_bit "$async" 'is recognized by an internal compiler-lowering helper that first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the owner-lane eager buffered receive and falls back to `(PinnedConn.route c).awaitOp` for controls-present, parked or empty buffer, closed/cancelled/error state, first EOF before EOF observation, or aliased/stored/ascribed/different-`PinnedConn` operands; the classifier groups, awaitability rows and public signatures are unchanged (the internal lowering exception).')"
  asyncControls="$(pr_g_bit "$async" '`controls : PinnedRecvControls` carries the request `size`, an optional per-call `deadline` and an optional caller-owned `Task.Task Unit` stop handle.')"
  asyncOptionResult="$(pr_g_bit "$async" '`some (some bytes)` is data (short reads included, one read per call), `some none` is clean EOF')"
  asyncTypedCancelled="$(pr_g_bit "$async" 'the typed channel preserves `.error .cancelled`')"
  asyncTypedClosed="$(pr_g_bit "$async" '`.error .closed`')"
  asyncTypedClosedOwner="$(pr_g_bit "$async" 'own owner-close arbitration')"
  asyncTypedIo="$(pr_g_bit "$async" '`.error (.io ...)` (raw read/loop failure or foreign-lane refusal)')"
  asyncWithdrawalLimit="$(pr_g_bit "$async" 'a native libuv read already accepted by a loop cannot be recalled, so a later native completion is consumed into a discarded outcome and is inert.')"
  asyncRetainedPinnedBody="$(pr_g_bit "$async" '**Pinned-body machines.**')"
  asyncRetainedLowering="$(pr_g_bit "$async" 'its lowering is pinned-only')"
  asyncRetainedCloseText="$(pr_g_bit "$async" 'A refused registration settles the awaiting body once inline through its abort destination with the stable closed error')"
  local specControlledRow specControlledRowStructure specStatusHeading specNoNewChannel \
    specPinnedLoweringUnchanged specDeadlineMapping specStopClose specRouteAbort \
    specRetainedOpRouteRow specChannelMatrix specChannelMatrixRow specChannelMatrixExclusion
  specControlledRow="$(pr_g_bit "$spec" '| Controlled pinned receive (`PinnedConn.recvWith?`) |')"
  specControlledRowStructure="$(pr_g_spec_row_bit "$spec")"
  specStatusHeading="$(pr_g_bit "$spec" '**Controlled pinned receive machine-op status.**')"
  specNoNewChannel="$(pr_g_bit "$spec" 'adds no channel or compiler form')"
  specPinnedLoweringUnchanged="$(pr_g_bit "$spec" 'with an internal compiler-lowering helper for the carried no-controls awaited shape that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`) and falls back to `(PinnedConn.route c).awaitOp` for controls-present, parked or empty buffer, closed/cancelled/error state, first EOF before EOF observation, or aliased/stored/ascribed/different-`PinnedConn` operands; the classifier groups, awaitability rows and public signatures are unchanged')"
  specDeadlineMapping="$(pr_g_bit "$spec" 'maps to outer `none` on both the swept (`clock.swept = true`, `Io.recvStallWithdrawable`) and scheduled (`clock.swept = false`) branches with `deadline = none` arming no timer')"
  specStopClose="$(pr_g_bit "$spec" '`Task.Task.cancel`/`Task.Cancel.cancel` token drain or direct stop-cell `Join.resolveFirst`) maps to `.cancelled`, its own owner-close arbitration to `.closed`')"
  specRouteAbort="$(pr_g_bit "$spec" 'a direct or monadic owner close yields `.closed` while the compiled pinned-body `route.awaitOp` closed abort (MA8, MA10, MA11) is preserved')"
  specRetainedOpRouteRow="$(pr_g_bit "$spec" '| Op-route await |')"
  specChannelMatrix="$(pr_g_bit "$spec" '**Channel matrix — status of the seven cases.**')"
  specChannelMatrixRow="$(pr_g_bit "$spec" '| Ordinary raise | pinned')"
  specChannelMatrixExclusion="$(pr_g_bit "$spec" '| Raw IO step throws | **documented exclusion retained (not covered)**')"
  printf 'record:pinnedRecv|case=PR-g|ctlIfacePinnedRow=%s|ctlAsyncPinnedBody=%s|ctlSpecOpRouteRow=%s|ifaceRecvWithRow=%s|ifaceStallWithdrawableRow=%s|ifaceNoteHeading=%s|ifaceNoteMachineOp=%s|ifaceNoteControls=%s|ifaceNoteResultShape=%s|ifaceNoteCancelled=%s|ifaceNoteClosed=%s|ifaceNoteIo=%s|ifaceNoteWithdrawalLimit=%s|ifaceNoteNativeLimit=%s|ifaceRetainedReceiveOps=%s|ifaceRetainedRecvRow=%s|ifaceRetainedTimeoutRow=%s|ifaceRetainedAfterRow=%s|ifaceRetainedRecvOtherRow=%s|ifaceRetainedStreamNote=%s|asyncControlledHeading=%s|asyncRecvWithName=%s|asyncRouteLowering=%s|asyncControls=%s|asyncOptionResult=%s|asyncTypedCancelled=%s|asyncTypedClosed=%s|asyncTypedClosedOwner=%s|asyncTypedIo=%s|asyncWithdrawalLimit=%s|asyncRetainedPinnedBody=%s|asyncRetainedLowering=%s|asyncRetainedCloseText=%s|specControlledRow=%s|specControlledRowStructure=%s|specStatusHeading=%s|specNoNewChannel=%s|specPinnedLoweringUnchanged=%s|specDeadlineMapping=%s|specStopClose=%s|specRouteAbort=%s|specRetainedOpRouteRow=%s|specChannelMatrix=%s|specChannelMatrixRow=%s|specChannelMatrixExclusion=%s|done=1\n' \
    "$ctlIfacePinnedRow" "$ctlAsyncPinnedBody" "$ctlSpecOpRouteRow" \
    "$ifaceRecvWithRow" "$ifaceStallWithdrawableRow" "$ifaceNoteHeading" "$ifaceNoteMachineOp" \
    "$ifaceNoteControls" "$ifaceNoteResultShape" "$ifaceNoteCancelled" "$ifaceNoteClosed" \
    "$ifaceNoteIo" "$ifaceNoteWithdrawalLimit" "$ifaceNoteNativeLimit" \
    "$ifaceRetainedReceiveOps" "$ifaceRetainedRecvRow" "$ifaceRetainedTimeoutRow" \
    "$ifaceRetainedAfterRow" "$ifaceRetainedRecvOtherRow" "$ifaceRetainedStreamNote" \
    "$asyncControlledHeading" "$asyncRecvWithName" "$asyncRouteLowering" "$asyncControls" \
    "$asyncOptionResult" "$asyncTypedCancelled" "$asyncTypedClosed" "$asyncTypedClosedOwner" \
    "$asyncTypedIo" "$asyncWithdrawalLimit" "$asyncRetainedPinnedBody" "$asyncRetainedLowering" \
    "$asyncRetainedCloseText" "$specControlledRow" "$specControlledRowStructure" \
    "$specStatusHeading" "$specNoNewChannel" "$specPinnedLoweringUnchanged" \
    "$specDeadlineMapping" "$specStopClose" "$specRouteAbort" "$specRetainedOpRouteRow" \
    "$specChannelMatrix" "$specChannelMatrixRow" "$specChannelMatrixExclusion"
}

load_pr_g_record() {
  local expected_keys=(
    ctlIfacePinnedRow ctlAsyncPinnedBody ctlSpecOpRouteRow
    ifaceRecvWithRow ifaceStallWithdrawableRow ifaceNoteHeading ifaceNoteMachineOp
    ifaceNoteControls ifaceNoteResultShape ifaceNoteCancelled ifaceNoteClosed ifaceNoteIo
    ifaceNoteWithdrawalLimit ifaceNoteNativeLimit ifaceRetainedReceiveOps
    ifaceRetainedRecvRow ifaceRetainedTimeoutRow ifaceRetainedAfterRow
    ifaceRetainedRecvOtherRow ifaceRetainedStreamNote
    asyncControlledHeading asyncRecvWithName asyncRouteLowering asyncControls
    asyncOptionResult asyncTypedCancelled asyncTypedClosed asyncTypedClosedOwner asyncTypedIo
    asyncWithdrawalLimit asyncRetainedPinnedBody asyncRetainedLowering asyncRetainedCloseText
    specControlledRow specControlledRowStructure specStatusHeading specNoNewChannel
    specPinnedLoweringUnchanged specDeadlineMapping specStopClose specRouteAbort
    specRetainedOpRouteRow specChannelMatrix specChannelMatrixRow specChannelMatrixExclusion
    done
  )
  local tokens=() i key tok
  IFS='|' read -r -a tokens <<<"$record"
  [ "${tokens[0]:-}" = "record:pinnedRecv" ] ||
    setup_error "PR-g record does not begin with record:pinnedRecv" "record=[$record]"
  [ "${tokens[1]:-}" = "case=PR-g" ] ||
    setup_error "PR-g record does not carry case=PR-g" "record=[$record]"
  [ "${#tokens[@]}" -eq "$((2 + ${#expected_keys[@]}))" ] ||
    setup_error "PR-g record has ${#tokens[@]} members, expected $((2 + ${#expected_keys[@]}))" "record=[$record]"
  for i in "${!expected_keys[@]}"; do
    key="${expected_keys[$i]}"
    tok="${tokens[$((i + 2))]}"
    case "$tok" in
      "$key=0" | "$key=1") ;;
      *) setup_error "PR-g record member $((i + 2)) is not a $key field carrying 0 or 1" "record=[$record]" ;;
    esac
  done
}

assert_pr_g() {
  local iface="docs/interface.md"
  local async="docs/async-guide.md"
  local spec="docs/design/12-machine-spec.md"
  [ -f "$iface" ] || setup_error "docs/interface.md is absent"
  [ -f "$async" ] || setup_error "docs/async-guide.md is absent"
  [ -f "$spec" ] || setup_error "docs/design/12-machine-spec.md is absent"
  record="$(pr_g_detect)"
  load_pr_g_record
  # Affirmative control fields first; the same literal detector must find the existing anchors.
  assert_eq ctlIfacePinnedRow 1 "docs/interface.md does not contain the existing | LeanIn.Runtime.PinnedConn.recv? | pinned | row"
  assert_eq ctlAsyncPinnedBody 1 "docs/async-guide.md does not contain the existing **Pinned-body machines.** note"
  assert_eq ctlSpecOpRouteRow 1 "docs/design/12-machine-spec.md does not contain the existing | Op-route await | row"
  # docs/interface.md required rows, localized note and retained rows.
  assert_eq ifaceRecvWithRow 1 "docs/interface.md is missing the exact PinnedConn.recvWith? machine-op row"
  assert_eq ifaceStallWithdrawableRow 1 "docs/interface.md is missing the exact Io.recvStallWithdrawable cps-only row"
  assert_eq ifaceNoteHeading 1 "docs/interface.md is missing the localized pinned-connection note heading"
  assert_eq ifaceNoteMachineOp 1 "docs/interface.md note does not record the machine-op awaitability"
  assert_eq ifaceNoteControls 1 "docs/interface.md note does not record the size/deadline/stop controls"
  assert_eq ifaceNoteResultShape 1 "docs/interface.md note does not record the Option-shaped result typing"
  assert_eq ifaceNoteCancelled 1 "docs/interface.md note does not record the typed .cancelled error"
  assert_eq ifaceNoteClosed 1 "docs/interface.md note does not record the typed .closed error"
  assert_eq ifaceNoteIo 1 "docs/interface.md note does not record the typed .io error with its carrier description"
  assert_eq ifaceNoteWithdrawalLimit 1 "docs/interface.md note does not record the withdrawal native-read limit"
  assert_eq ifaceNoteNativeLimit 1 "docs/interface.md note does not record the discarded-outcome limit"
  assert_eq ifaceRetainedReceiveOps 1 "docs/interface.md does not retain the existing pinned receive operations statement"
  assert_eq ifaceRetainedRecvRow 1 "docs/interface.md changed or lost the retained PinnedConn.recv? pinned row"
  assert_eq ifaceRetainedTimeoutRow 1 "docs/interface.md changed or lost the retained PinnedConn.recvTimeout pinned row"
  assert_eq ifaceRetainedAfterRow 1 "docs/interface.md changed or lost the retained PinnedConn.recvTimeoutAfterSubmit pinned row"
  assert_eq ifaceRetainedRecvOtherRow 1 "docs/interface.md changed or lost another retained pinned operation row (PinnedConn.recv)"
  assert_eq ifaceRetainedStreamNote 1 "docs/interface.md lost the retained PinnedConn stream note"
  # docs/async-guide.md required note and retained pinned-body text.
  assert_eq asyncControlledHeading 1 "docs/async-guide.md is missing the Controlled pinned receive through the op route. note"
  assert_eq asyncRecvWithName 1 "docs/async-guide.md note does not name PinnedConn.recvWith?"
  assert_eq asyncRouteLowering 1 "docs/async-guide.md note does not record the internal helper eager-buffered receive and route.awaitOp fallback with classifier groups, awaitability rows and public signatures unchanged"
  assert_eq asyncControls 1 "docs/async-guide.md note does not record PinnedRecvControls size/deadline/stop"
  assert_eq asyncOptionResult 1 "docs/async-guide.md note does not record the Option-shaped data/EOF result"
  assert_eq asyncTypedCancelled 1 "docs/async-guide.md note does not record the typed .cancelled error"
  assert_eq asyncTypedClosed 1 "docs/async-guide.md note does not record the typed .closed error"
  assert_eq asyncTypedClosedOwner 1 "docs/async-guide.md note does not record the operation's owner-close arbitration"
  assert_eq asyncTypedIo 1 "docs/async-guide.md note does not record the typed .io error"
  assert_eq asyncWithdrawalLimit 1 "docs/async-guide.md note does not record the withdrawal/native-read limit"
  assert_eq asyncRetainedPinnedBody 1 "docs/async-guide.md lost the retained **Pinned-body machines.** note"
  assert_eq asyncRetainedLowering 1 "docs/async-guide.md lost the retained pinned-only lowering text"
  assert_eq asyncRetainedCloseText 1 "docs/async-guide.md lost the retained refused-registration closed-error text"
  # docs/design/12-machine-spec.md required row/status and retained matrix.
  assert_eq specControlledRow 1 "docs/design/12-machine-spec.md is missing the controlled pinned receive await-entry row"
  assert_eq specControlledRowStructure 1 "docs/design/12-machine-spec.md controlled pinned receive row is not a structured six-column table row"
  assert_eq specStatusHeading 1 "docs/design/12-machine-spec.md is missing the controlled pinned receive machine-op status note"
  assert_eq specNoNewChannel 1 "docs/design/12-machine-spec.md status does not record that no channel or compiler form is added"
  assert_eq specPinnedLoweringUnchanged 1 "docs/design/12-machine-spec.md status does not record the internal helper eager-buffered receive and route.awaitOp fallback with classifier groups, awaitability rows and public signatures unchanged"
  assert_eq specDeadlineMapping 1 "docs/design/12-machine-spec.md status does not record the swept/scheduled outer-none mapping and no-timer deadline=none"
  assert_eq specStopClose 1 "docs/design/12-machine-spec.md status does not record caller stop and owner-close mapping"
  assert_eq specRouteAbort 1 "docs/design/12-machine-spec.md status does not record the preserved compiled route closed abort"
  assert_eq specRetainedOpRouteRow 1 "docs/design/12-machine-spec.md lost the retained | Op-route await | row"
  assert_eq specChannelMatrix 1 "docs/design/12-machine-spec.md lost the retained channel matrix heading"
  assert_eq specChannelMatrixRow 1 "docs/design/12-machine-spec.md lost a retained channel matrix row"
  assert_eq specChannelMatrixExclusion 1 "docs/design/12-machine-spec.md lost the retained raw IO step exclusion row"
  assert_eq done 1 "the PR-g detector record did not complete"
  printf 'pinned-recv-contract|PR-g|controls=%s,%s,%s|interface=%s,%s|async=%s|machine-spec=%s,%s|ok=1\n' \
    "$(field "$record" ctlIfacePinnedRow)" "$(field "$record" ctlAsyncPinnedBody)" \
    "$(field "$record" ctlSpecOpRouteRow)" "$(field "$record" ifaceRecvWithRow)" \
    "$(field "$record" ifaceStallWithdrawableRow)" "$(field "$record" asyncControlledHeading)" \
    "$(field "$record" specControlledRow)" "$(field "$record" specStatusHeading)"
}

if [ "$scenario" = "PR-g" ]; then
  assert_pr_g
  exit $?
fi

# --- PR-i: literal docs detector for the plain machine-awaitable pinned receive ---
pr_i_bit() {
  if grep -Fq -- "$2" "$1"; then printf 1; else printf 0; fi
}

pr_i_exact_bit() {
  if grep -Fxq -- "$2" "$1"; then printf 1; else printf 0; fi
}

pr_i_in_row_bit() {
  if awk -v pfx="$2" -v phrase="$3" '
    index($0, pfx) == 1 && index($0, phrase) > 0 { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$1"; then
    printf 1
  else
    printf 0
  fi
}

pr_i_in_note_bit() {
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

pr_i_spec_row_bit() {
  if awk '
    index($0, "| Plain pinned receive (`PinnedConn.recvAsync`) |") == 1 {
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

pr_i_detect() {
  local iface="docs/interface.md"
  local async="docs/async-guide.md"
  local spec="docs/design/12-machine-spec.md"
  local ctlIfaceRecvWithRow ctlIfaceRecvRow ctlAsyncControlledHeading ctlAsyncPinnedBody \
    ctlSpecOpRouteRow ctlSpecControlledRow ctlSpecControlledStatus ctlSpecChannelMatrixExclusion
  # Pass 1: affirmative controls over existing anchors, evaluated before any required new literal.
  ctlIfaceRecvWithRow="$(pr_i_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |')"
  ctlIfaceRecvRow="$(pr_i_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recv?` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ctlAsyncControlledHeading="$(pr_i_bit "$async" '**Controlled pinned receive through the op route.**')"
  ctlAsyncPinnedBody="$(pr_i_bit "$async" '**Pinned-body machines.**')"
  ctlSpecOpRouteRow="$(pr_i_bit "$spec" '| Op-route await |')"
  ctlSpecControlledRow="$(pr_i_bit "$spec" '| Controlled pinned receive (`PinnedConn.recvWith?`) |')"
  ctlSpecControlledStatus="$(pr_i_bit "$spec" '**Controlled pinned receive machine-op status.**')"
  ctlSpecChannelMatrixExclusion="$(pr_i_bit "$spec" '| Raw IO step throws | **documented exclusion retained (not covered)**')"
  # Pass 2: required new rows/notes and their claims, plus retained anchors.
  local ifaceRecvAsyncRow ifacePlainNoteHeading ifaceNoClock ifaceOptionData ifaceOptionEof \
    ifaceTypedIo ifaceTypedClosed ifaceTypedCancelled ifaceNoDeadline ifaceOwnerLane \
    ifaceCompiledRouteAbort ifaceWithdrawalHeading ifaceWithdrawalCleanup ifaceWithdrawalNative \
    ifaceRetainedRecvWithRow ifaceRetainedRecvRow ifaceRetainedTimeoutRow ifaceRetainedAfterRow \
    ifaceRetainedRecvOtherRow ifaceRetainedControlledNote ifaceRetainedStreamNote
  local ifacePlainNote="**A pinned connection exposes a plain machine-awaitable receive.**"
  ifaceRecvAsyncRow="$(pr_i_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |')"
  ifacePlainNoteHeading="$(pr_i_bit "$iface" "$ifacePlainNote")"
  ifaceNoClock="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" 'It takes no `Clock`, no `PinnedRecvControls`, no deadline, no timer and no per-call stop handle.')"
  ifaceOptionData="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" 'The result value is Option-shaped directly: `.ok (some bytes)` is data from one read (short reads returned as-is, one read per call, no hidden retry or accumulation)')"
  ifaceOptionEof="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" '`.ok none` is clean end of stream')"
  ifaceTypedIo="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" '`.error (.io ...)` for a raw read or loop failure (including registration-ticket exhaustion) and for an absent or foreign-lane refusal with its carrier description before the socket is touched')"
  ifaceTypedClosed="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" '`.error .closed` for a connection-owner close')"
  ifaceTypedCancelled="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" '`.error .cancelled` for operation-context cancellation through `Task.Task.cancel`/`Runtime.Leaf.cancel`, whose pre-settlement drain runs the operation'"'"'s cancellation observer')"
  ifaceNoDeadline="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" 'no `.deadline` is produced and no timer is armed')"
  ifaceOwnerLane="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" 'the connection owner-stop registration commits the single settlement item onto the connection owner lane, so the first resumed caller or continuation runs there')"
  ifaceCompiledRouteAbort="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" 'The internal compiler-lowering helper for the carried awaited shape falls back to `(PinnedConn.route c).awaitOp`; no existing public API, signature, awaitability row, typed outcome, field or consumer semantics changes, while the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability row or effect verb and is excluded by EN1, with classifier groups and awaitability rows unchanged; a direct or monadic owner close yields `.error .closed`, while the compiled pinned-body `PinnedConnRoute.awaitOp` closed abort (MA8, MA10, MA11) is preserved unchanged')"
  ifaceWithdrawalHeading="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" '**Withdrawal limit:** an accepted native libuv read cannot be recalled')"
  ifaceWithdrawalCleanup="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" 'withdrawal removes this operation'"'"'s Lean registration/ticket and detaches its cancellation observer')"
  ifaceWithdrawalNative="$(pr_i_in_note_bit "$iface" "$ifacePlainNote" 'while the later native completion is consumed into a discarded outcome.')"
  ifaceRetainedRecvWithRow="$(pr_i_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |')"
  ifaceRetainedRecvRow="$(pr_i_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recv?` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ifaceRetainedTimeoutRow="$(pr_i_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvTimeout` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ifaceRetainedAfterRow="$(pr_i_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recvTimeoutAfterSubmit` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ifaceRetainedRecvOtherRow="$(pr_i_exact_bit "$iface" '| `LeanIn.Runtime.PinnedConn.recv` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |')"
  ifaceRetainedControlledNote="$(pr_i_bit "$iface" '**A pinned connection exposes a controlled machine-awaitable receive.**')"
  ifaceRetainedStreamNote="$(pr_i_bit "$iface" '**A pinned connection exposes a stream record that generic readers compose over.**')"
  local asyncPlainHeading asyncRecvAsyncName asyncRouteLowering asyncNoClock asyncOptionData \
    asyncOptionEof asyncTypedIo asyncTypedClosed asyncTypedCancelled asyncNoDeadline \
    asyncOwnerLane asyncCompiledRouteAbort asyncWithdrawalHeading asyncWithdrawalCleanup \
    asyncWithdrawalInert asyncRetainedControlledHeading asyncRetainedPinnedBody \
    asyncRetainedLowering asyncRetainedCloseText
  local asyncPlainNote="**Plain pinned receive through the op route.**"
  asyncPlainHeading="$(pr_i_bit "$async" "$asyncPlainNote")"
  asyncRecvAsyncName="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'PinnedConn.recvAsync (pc : PinnedConn) (size : UInt64 := 65536) : Task.EAsync LeanIn.Net.Error (Option ByteArray)')"
  asyncRouteLowering="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'is recognized by an internal compiler-lowering helper that first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the owner-lane eager buffered receive and falls back to `(PinnedConn.route c).awaitOp` for a decline, parked or empty buffer, first EOF before EOF observation, closed/cancelled/error state, or aliased/stored/ascribed/different-`PinnedConn` operand; the classifier groups, awaitability rows and public signatures are unchanged (the internal lowering exception).')"
  asyncNoClock="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'It takes no `Clock`, no deadline, no timer and no per-call control handle.')"
  asyncOptionData="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'The result is Option-shaped directly: `.ok (some bytes)` is data from one read (short reads returned as-is, one read per call, no hidden retry or accumulation)')"
  asyncOptionEof="$(pr_i_in_note_bit "$async" "$asyncPlainNote" '`.ok none` is clean end of stream')"
  asyncTypedIo="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'the typed channel preserves `.error (.io ...)` (raw read/loop failure, registration-ticket exhaustion, or an absent or foreign-lane refusal with its carrier description)')"
  asyncTypedClosed="$(pr_i_in_note_bit "$async" "$asyncPlainNote" '`.error .closed` (connection-owner close)')"
  asyncTypedCancelled="$(pr_i_in_note_bit "$async" "$asyncPlainNote" '`.error .cancelled` (operation-context cancellation through `Task.Task.cancel`/`Runtime.Leaf.cancel`, whose pre-settlement drain runs the operation'"'"'s cancellation observer)')"
  asyncNoDeadline="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'no `.deadline` is produced and no timer is armed')"
  asyncOwnerLane="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'Owner-lane delivery holds: the connection owner-stop registration commits the single settlement item onto the connection owner lane, so the first resumed caller or continuation runs there')"
  asyncCompiledRouteAbort="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'One first-wins settlement and cleanup arbitrate read completion, owner close and cancellation once, and late operations are inert. A direct or monadic owner close yields `.error .closed`, while a compiled pinned-body `route.awaitOp` preserves its existing closed abort (MA8, MA10, MA11).')"
  asyncWithdrawalHeading="$(pr_i_in_note_bit "$async" "$asyncPlainNote" '**Withdrawal limit:** a native libuv read already accepted by a loop cannot be recalled')"
  asyncWithdrawalCleanup="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'so withdrawal removes this operation'"'"'s Lean registration/ticket and detaches its cancellation observer')"
  asyncWithdrawalInert="$(pr_i_in_note_bit "$async" "$asyncPlainNote" 'while a later native completion is consumed into a discarded outcome and is inert.')"
  asyncRetainedControlledHeading="$(pr_i_bit "$async" '**Controlled pinned receive through the op route.**')"
  asyncRetainedPinnedBody="$(pr_i_bit "$async" '**Pinned-body machines.**')"
  asyncRetainedLowering="$(pr_i_bit "$async" 'its lowering is pinned-only')"
  asyncRetainedCloseText="$(pr_i_bit "$async" 'A refused registration settles the awaiting body once inline through its abort destination with the stable closed error')"
  local specPlainRow specPlainRowStructure specPlainRowRoute specPlainRowOwnerLane \
    specPlainRowOption specPlainRowTyped specPlainRowLimit specPlainStatusHeading \
    specNoNewChannel specPinnedLoweringUnchanged specNoClock specOptionDataEof \
    specTypedIo specTypedClosedCancelled specOwnerLane specRouteAbort specWithdrawalLimit \
    specRetainedOpRouteRow specRetainedControlledRow specRetainedControlledStatus \
    specRetainedChannelMatrix specRetainedChannelMatrixRow specRetainedChannelMatrixExclusion
  specPlainRow="$(pr_i_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |')"
  specPlainRowStructure="$(pr_i_spec_row_bit "$spec")"
  specPlainRowRoute="$(pr_i_in_row_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' 'is recognized on the carried connection by an internal compiler-lowering helper that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`) and falls back to `(PinnedConn.route c).awaitOp` for a decline, parked or empty buffer, first EOF before EOF observation, closed/cancelled/error state, or aliased/stored/ascribed/different-`PinnedConn` operand; the classifier groups, awaitability rows and public signatures are unchanged (internal lowering exception).')"
  specPlainRowOwnerLane="$(pr_i_in_row_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' 'runs on the connection owner lane via the owner-stop commit')"
  specPlainRowOption="$(pr_i_in_row_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' '`.ok (some bytes)` for data including short reads (one read per call, no hidden retry or accumulation), `.ok none` for clean EOF')"
  specPlainRowTyped="$(pr_i_in_row_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' 'No per-call stop handle; operation-context cancellation through `Task.Task.cancel`/`Runtime.Leaf.cancel`, whose pre-settlement drain runs the operation'"'"'s cancellation observer, settles `.error .cancelled` once on the owner lane; owner close settles `.error .closed`')"
  specPlainRowLimit="$(pr_i_in_row_bit "$spec" '| Plain pinned receive (`PinnedConn.recvAsync`) |' 'Limit: an accepted native libuv read cannot be recalled; withdrawal removes this operation'"'"'s Lean registration/ticket and makes a late completion inert while the native completion is consumed into a discarded outcome.')"
  local specPlainStatus="**Plain pinned receive machine-op status.**"
  specPlainStatusHeading="$(pr_i_bit "$spec" "$specPlainStatus")"
  specNoNewChannel="$(pr_i_in_note_bit "$spec" "$specPlainStatus" 'adds no channel or compiler form')"
  specPinnedLoweringUnchanged="$(pr_i_in_note_bit "$spec" "$specPlainStatus" 'with an internal compiler-lowering helper for the carried awaited shape that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`) and falls back to `(PinnedConn.route c).awaitOp` for a decline, parked or empty buffer, first EOF before EOF observation, closed/cancelled/error state, or aliased/stored/ascribed/different-`PinnedConn` operand; the classifier groups, awaitability rows and public signatures are unchanged')"
  specNoClock="$(pr_i_in_note_bit "$spec" "$specPlainStatus" 'It takes no `Clock`, no deadline, no timer and no per-call control handle.')"
  specOptionDataEof="$(pr_i_in_note_bit "$spec" "$specPlainStatus" '`.ok (some bytes)` is data from one read including short reads, `.ok none` is clean EOF')"
  specTypedIo="$(pr_i_in_note_bit "$spec" "$specPlainStatus" '`.error (.io ...)` covers raw read/loop failure and registration/foreign-lane refusal')"
  specTypedClosedCancelled="$(pr_i_in_note_bit "$spec" "$specPlainStatus" '`.error .closed` is the connection owner'"'"'s close, and `.error .cancelled` is operation-context cancellation through `Task.Task.cancel`/`Runtime.Leaf.cancel`, whose pre-settlement drain runs the operation'"'"'s cancellation observer.')"
  specOwnerLane="$(pr_i_in_note_bit "$spec" "$specPlainStatus" 'Owner-lane delivery commits the single settlement through the connection owner-stop registration; first-wins settlement and cleanup run once, and late completions are inert.')"
  specRouteAbort="$(pr_i_in_note_bit "$spec" "$specPlainStatus" 'first-wins settlement and cleanup run once, and late completions are inert. A direct or monadic owner close yields `.error .closed` while the compiled pinned-body `route.awaitOp` closed abort (MA8, MA10, MA11) is preserved.')"
  specWithdrawalLimit="$(pr_i_in_note_bit "$spec" "$specPlainStatus" 'Limit: an accepted native libuv read cannot be recalled — withdrawal removes the Lean registration/ticket and makes a late completion inert while the native completion is consumed into a discarded outcome.')"
  specRetainedOpRouteRow="$(pr_i_bit "$spec" '| Op-route await |')"
  specRetainedControlledRow="$(pr_i_bit "$spec" '| Controlled pinned receive (`PinnedConn.recvWith?`) |')"
  specRetainedControlledStatus="$(pr_i_bit "$spec" '**Controlled pinned receive machine-op status.**')"
  specRetainedChannelMatrix="$(pr_i_bit "$spec" '**Channel matrix — status of the seven cases.**')"
  specRetainedChannelMatrixRow="$(pr_i_bit "$spec" '| Ordinary raise | pinned')"
  specRetainedChannelMatrixExclusion="$(pr_i_bit "$spec" '| Raw IO step throws | **documented exclusion retained (not covered)**')"
  printf '%s\n' \
    "record:pinnedRecv|case=PR-i|ctlIfaceRecvWithRow=$ctlIfaceRecvWithRow|ctlIfaceRecvRow=$ctlIfaceRecvRow|ctlAsyncControlledHeading=$ctlAsyncControlledHeading|ctlAsyncPinnedBody=$ctlAsyncPinnedBody|ctlSpecOpRouteRow=$ctlSpecOpRouteRow|ctlSpecControlledRow=$ctlSpecControlledRow|ctlSpecControlledStatus=$ctlSpecControlledStatus|ctlSpecChannelMatrixExclusion=$ctlSpecChannelMatrixExclusion|ifaceRecvAsyncRow=$ifaceRecvAsyncRow|ifacePlainNoteHeading=$ifacePlainNoteHeading|ifaceNoClock=$ifaceNoClock|ifaceOptionData=$ifaceOptionData|ifaceOptionEof=$ifaceOptionEof|ifaceTypedIo=$ifaceTypedIo|ifaceTypedClosed=$ifaceTypedClosed|ifaceTypedCancelled=$ifaceTypedCancelled|ifaceNoDeadline=$ifaceNoDeadline|ifaceOwnerLane=$ifaceOwnerLane|ifaceCompiledRouteAbort=$ifaceCompiledRouteAbort|ifaceWithdrawalHeading=$ifaceWithdrawalHeading|ifaceWithdrawalCleanup=$ifaceWithdrawalCleanup|ifaceWithdrawalNative=$ifaceWithdrawalNative|ifaceRetainedRecvWithRow=$ifaceRetainedRecvWithRow|ifaceRetainedRecvRow=$ifaceRetainedRecvRow|ifaceRetainedTimeoutRow=$ifaceRetainedTimeoutRow|ifaceRetainedAfterRow=$ifaceRetainedAfterRow|ifaceRetainedRecvOtherRow=$ifaceRetainedRecvOtherRow|ifaceRetainedControlledNote=$ifaceRetainedControlledNote|ifaceRetainedStreamNote=$ifaceRetainedStreamNote|asyncPlainHeading=$asyncPlainHeading|asyncRecvAsyncName=$asyncRecvAsyncName|asyncRouteLowering=$asyncRouteLowering|asyncNoClock=$asyncNoClock|asyncOptionData=$asyncOptionData|asyncOptionEof=$asyncOptionEof|asyncTypedIo=$asyncTypedIo|asyncTypedClosed=$asyncTypedClosed|asyncTypedCancelled=$asyncTypedCancelled|asyncNoDeadline=$asyncNoDeadline|asyncOwnerLane=$asyncOwnerLane|asyncCompiledRouteAbort=$asyncCompiledRouteAbort|asyncWithdrawalHeading=$asyncWithdrawalHeading|asyncWithdrawalCleanup=$asyncWithdrawalCleanup|asyncWithdrawalInert=$asyncWithdrawalInert|asyncRetainedControlledHeading=$asyncRetainedControlledHeading|asyncRetainedPinnedBody=$asyncRetainedPinnedBody|asyncRetainedLowering=$asyncRetainedLowering|asyncRetainedCloseText=$asyncRetainedCloseText|specPlainRow=$specPlainRow|specPlainRowStructure=$specPlainRowStructure|specPlainRowRoute=$specPlainRowRoute|specPlainRowOwnerLane=$specPlainRowOwnerLane|specPlainRowOption=$specPlainRowOption|specPlainRowTyped=$specPlainRowTyped|specPlainRowLimit=$specPlainRowLimit|specPlainStatusHeading=$specPlainStatusHeading|specNoNewChannel=$specNoNewChannel|specPinnedLoweringUnchanged=$specPinnedLoweringUnchanged|specNoClock=$specNoClock|specOptionDataEof=$specOptionDataEof|specTypedIo=$specTypedIo|specTypedClosedCancelled=$specTypedClosedCancelled|specOwnerLane=$specOwnerLane|specRouteAbort=$specRouteAbort|specWithdrawalLimit=$specWithdrawalLimit|specRetainedOpRouteRow=$specRetainedOpRouteRow|specRetainedControlledRow=$specRetainedControlledRow|specRetainedControlledStatus=$specRetainedControlledStatus|specRetainedChannelMatrix=$specRetainedChannelMatrix|specRetainedChannelMatrixRow=$specRetainedChannelMatrixRow|specRetainedChannelMatrixExclusion=$specRetainedChannelMatrixExclusion|done=1"
}

load_pr_i_record() {
  local expected_keys=(
    ctlIfaceRecvWithRow ctlIfaceRecvRow ctlAsyncControlledHeading ctlAsyncPinnedBody
    ctlSpecOpRouteRow ctlSpecControlledRow ctlSpecControlledStatus ctlSpecChannelMatrixExclusion
    ifaceRecvAsyncRow ifacePlainNoteHeading ifaceNoClock ifaceOptionData ifaceOptionEof
    ifaceTypedIo ifaceTypedClosed ifaceTypedCancelled ifaceNoDeadline ifaceOwnerLane
    ifaceCompiledRouteAbort ifaceWithdrawalHeading ifaceWithdrawalCleanup ifaceWithdrawalNative
    ifaceRetainedRecvWithRow ifaceRetainedRecvRow ifaceRetainedTimeoutRow ifaceRetainedAfterRow
    ifaceRetainedRecvOtherRow ifaceRetainedControlledNote ifaceRetainedStreamNote
    asyncPlainHeading asyncRecvAsyncName asyncRouteLowering asyncNoClock asyncOptionData
    asyncOptionEof asyncTypedIo asyncTypedClosed asyncTypedCancelled asyncNoDeadline
    asyncOwnerLane asyncCompiledRouteAbort asyncWithdrawalHeading asyncWithdrawalCleanup
    asyncWithdrawalInert asyncRetainedControlledHeading asyncRetainedPinnedBody
    asyncRetainedLowering asyncRetainedCloseText
    specPlainRow specPlainRowStructure specPlainRowRoute specPlainRowOwnerLane specPlainRowOption
    specPlainRowTyped specPlainRowLimit specPlainStatusHeading specNoNewChannel
    specPinnedLoweringUnchanged specNoClock specOptionDataEof specTypedIo specTypedClosedCancelled
    specOwnerLane specRouteAbort specWithdrawalLimit
    specRetainedOpRouteRow specRetainedControlledRow specRetainedControlledStatus
    specRetainedChannelMatrix specRetainedChannelMatrixRow specRetainedChannelMatrixExclusion
    done
  )
  local tokens=() i key tok
  IFS='|' read -r -a tokens <<<"$record"
  [ "${tokens[0]:-}" = "record:pinnedRecv" ] ||
    setup_error "PR-i record does not begin with record:pinnedRecv" "record=[$record]"
  [ "${tokens[1]:-}" = "case=PR-i" ] ||
    setup_error "PR-i record does not carry case=PR-i" "record=[$record]"
  [ "${#tokens[@]}" -eq "$((2 + ${#expected_keys[@]}))" ] ||
    setup_error "PR-i record has ${#tokens[@]} members, expected $((2 + ${#expected_keys[@]}))" "record=[$record]"
  for i in "${!expected_keys[@]}"; do
    key="${expected_keys[$i]}"
    tok="${tokens[$((i + 2))]}"
    case "$tok" in
      "$key=0" | "$key=1") ;;
      *) setup_error "PR-i record member $((i + 2)) is not a $key field carrying 0 or 1" "record=[$record]" ;;
    esac
  done
}

assert_pr_i() {
  local iface="docs/interface.md"
  local async="docs/async-guide.md"
  local spec="docs/design/12-machine-spec.md"
  [ -f "$iface" ] || setup_error "docs/interface.md is absent"
  [ -f "$async" ] || setup_error "docs/async-guide.md is absent"
  [ -f "$spec" ] || setup_error "docs/design/12-machine-spec.md is absent"
  record="$(pr_i_detect)"
  load_pr_i_record
  # Affirmative control fields first; the same literal detector must find the existing anchors.
  assert_eq ctlIfaceRecvWithRow 1 "docs/interface.md does not contain the existing exact PinnedConn.recvWith? machine-op row"
  assert_eq ctlIfaceRecvRow 1 "docs/interface.md does not contain the existing exact PinnedConn.recv? pinned row"
  assert_eq ctlAsyncControlledHeading 1 "docs/async-guide.md does not contain the existing **Controlled pinned receive through the op route.** note"
  assert_eq ctlAsyncPinnedBody 1 "docs/async-guide.md does not contain the existing **Pinned-body machines.** note"
  assert_eq ctlSpecOpRouteRow 1 "docs/design/12-machine-spec.md does not contain the existing | Op-route await | row"
  assert_eq ctlSpecControlledRow 1 "docs/design/12-machine-spec.md does not contain the existing controlled pinned receive row"
  assert_eq ctlSpecControlledStatus 1 "docs/design/12-machine-spec.md does not contain the existing controlled pinned receive status note"
  assert_eq ctlSpecChannelMatrixExclusion 1 "docs/design/12-machine-spec.md does not contain the existing channel matrix raw-IO exclusion row"
  # docs/interface.md required new row, localized note and retained rows.
  assert_eq ifaceRecvAsyncRow 1 "docs/interface.md is missing the exact PinnedConn.recvAsync machine-op row"
  assert_eq ifacePlainNoteHeading 1 "docs/interface.md is missing the localized plain machine-awaitable receive note heading"
  assert_eq ifaceNoClock 1 "docs/interface.md note does not record the absence of Clock, controls, deadline, timer and stop handle"
  assert_eq ifaceOptionData 1 "docs/interface.md note does not record the Option-typed data result from one read"
  assert_eq ifaceOptionEof 1 "docs/interface.md note does not record the Option-typed clean EOF result"
  assert_eq ifaceTypedIo 1 "docs/interface.md note does not record the typed .io error and lane refusal"
  assert_eq ifaceTypedClosed 1 "docs/interface.md note does not record the typed .closed error"
  assert_eq ifaceTypedCancelled 1 "docs/interface.md note does not record the typed .cancelled error"
  assert_eq ifaceNoDeadline 1 "docs/interface.md note does not record that no .deadline is produced and no timer is armed"
  assert_eq ifaceOwnerLane 1 "docs/interface.md note does not record owner-lane settlement delivery"
  assert_eq ifaceCompiledRouteAbort 1 "docs/interface.md note does not record the internal helper fallback with classifier/public signatures unchanged and preserved closed abort"
  assert_eq ifaceWithdrawalHeading 1 "docs/interface.md note does not record the withdrawal native-read limit heading"
  assert_eq ifaceWithdrawalCleanup 1 "docs/interface.md note does not record withdrawal registration/ticket cleanup"
  assert_eq ifaceWithdrawalNative 1 "docs/interface.md note does not record the discarded native completion outcome"
  assert_eq ifaceRetainedRecvWithRow 1 "docs/interface.md changed or lost the retained PinnedConn.recvWith? machine-op row"
  assert_eq ifaceRetainedRecvRow 1 "docs/interface.md changed or lost the retained PinnedConn.recv? pinned row"
  assert_eq ifaceRetainedTimeoutRow 1 "docs/interface.md changed or lost the retained PinnedConn.recvTimeout pinned row"
  assert_eq ifaceRetainedAfterRow 1 "docs/interface.md changed or lost the retained PinnedConn.recvTimeoutAfterSubmit pinned row"
  assert_eq ifaceRetainedRecvOtherRow 1 "docs/interface.md changed or lost another retained pinned operation row (PinnedConn.recv)"
  assert_eq ifaceRetainedControlledNote 1 "docs/interface.md lost the retained controlled machine-awaitable receive note"
  assert_eq ifaceRetainedStreamNote 1 "docs/interface.md lost the retained PinnedConn stream note"
  # docs/async-guide.md required plain note and retained pinned-body text.
  assert_eq asyncPlainHeading 1 "docs/async-guide.md is missing the **Plain pinned receive through the op route.** note"
  assert_eq asyncRecvAsyncName 1 "docs/async-guide.md note does not name the PinnedConn.recvAsync signature"
  assert_eq asyncRouteLowering 1 "docs/async-guide.md note does not record the internal helper eager-buffered receive and route.awaitOp fallback with classifier groups, awaitability rows and public signatures unchanged"
  assert_eq asyncNoClock 1 "docs/async-guide.md note does not record the absence of Clock, deadline, timer and control handle"
  assert_eq asyncOptionData 1 "docs/async-guide.md note does not record the Option-typed data result from one read"
  assert_eq asyncOptionEof 1 "docs/async-guide.md note does not record the Option-typed clean EOF result"
  assert_eq asyncTypedIo 1 "docs/async-guide.md note does not record the typed .io error"
  assert_eq asyncTypedClosed 1 "docs/async-guide.md note does not record the typed .closed error"
  assert_eq asyncTypedCancelled 1 "docs/async-guide.md note does not record the typed .cancelled error"
  assert_eq asyncNoDeadline 1 "docs/async-guide.md note does not record that no .deadline is produced and no timer is armed"
  assert_eq asyncOwnerLane 1 "docs/async-guide.md note does not record owner-lane delivery"
  assert_eq asyncCompiledRouteAbort 1 "docs/async-guide.md note does not record the compiled route preserved closed abort"
  assert_eq asyncWithdrawalHeading 1 "docs/async-guide.md note does not record the withdrawal native-read limit heading"
  assert_eq asyncWithdrawalCleanup 1 "docs/async-guide.md note does not record withdrawal registration/ticket cleanup"
  assert_eq asyncWithdrawalInert 1 "docs/async-guide.md note does not record the inert late native completion"
  assert_eq asyncRetainedControlledHeading 1 "docs/async-guide.md lost the retained **Controlled pinned receive through the op route.** note"
  assert_eq asyncRetainedPinnedBody 1 "docs/async-guide.md lost the retained **Pinned-body machines.** note"
  assert_eq asyncRetainedLowering 1 "docs/async-guide.md lost the retained pinned-only lowering text"
  assert_eq asyncRetainedCloseText 1 "docs/async-guide.md lost the retained refused-registration closed-error text"
  # docs/design/12-machine-spec.md required row/status and retained anchors.
  assert_eq specPlainRow 1 "docs/design/12-machine-spec.md is missing the Plain pinned receive await-entry row"
  assert_eq specPlainRowStructure 1 "docs/design/12-machine-spec.md Plain pinned receive row is not a structured six-column table row"
  assert_eq specPlainRowRoute 1 "docs/design/12-machine-spec.md Plain pinned receive row does not record the internal helper eager-buffered receive and route.awaitOp fallback with classifier groups, awaitability rows and public signatures unchanged"
  assert_eq specPlainRowOwnerLane 1 "docs/design/12-machine-spec.md Plain pinned receive row does not record owner-lane delivery"
  assert_eq specPlainRowOption 1 "docs/design/12-machine-spec.md Plain pinned receive row does not record the Option-typed data/EOF result"
  assert_eq specPlainRowTyped 1 "docs/design/12-machine-spec.md Plain pinned receive row does not record the typed .io/.closed/.cancelled errors"
  assert_eq specPlainRowLimit 1 "docs/design/12-machine-spec.md Plain pinned receive row does not record the withdrawal/native-read limit"
  assert_eq specPlainStatusHeading 1 "docs/design/12-machine-spec.md is missing the Plain pinned receive machine-op status note"
  assert_eq specNoNewChannel 1 "docs/design/12-machine-spec.md status does not record that no channel or compiler form is added"
  assert_eq specPinnedLoweringUnchanged 1 "docs/design/12-machine-spec.md status does not record the internal helper eager-buffered receive and route.awaitOp fallback with classifier groups, awaitability rows and public signatures unchanged"
  assert_eq specNoClock 1 "docs/design/12-machine-spec.md status does not record the absence of Clock, deadline, timer and control handle"
  assert_eq specOptionDataEof 1 "docs/design/12-machine-spec.md status does not record the Option-typed data/EOF result"
  assert_eq specTypedIo 1 "docs/design/12-machine-spec.md status does not record the typed .io error"
  assert_eq specTypedClosedCancelled 1 "docs/design/12-machine-spec.md status does not record the typed .closed and .cancelled errors"
  assert_eq specOwnerLane 1 "docs/design/12-machine-spec.md status does not record owner-lane delivery and single settlement"
  assert_eq specRouteAbort 1 "docs/design/12-machine-spec.md status does not record the preserved compiled route closed abort"
  assert_eq specWithdrawalLimit 1 "docs/design/12-machine-spec.md status does not record the withdrawal/native-read limit"
  assert_eq specRetainedOpRouteRow 1 "docs/design/12-machine-spec.md lost the retained | Op-route await | row"
  assert_eq specRetainedControlledRow 1 "docs/design/12-machine-spec.md lost the retained controlled pinned receive row"
  assert_eq specRetainedControlledStatus 1 "docs/design/12-machine-spec.md lost the retained controlled pinned receive status note"
  assert_eq specRetainedChannelMatrix 1 "docs/design/12-machine-spec.md lost the retained channel matrix heading"
  assert_eq specRetainedChannelMatrixRow 1 "docs/design/12-machine-spec.md lost a retained channel matrix row"
  assert_eq specRetainedChannelMatrixExclusion 1 "docs/design/12-machine-spec.md lost the retained raw IO step exclusion row"
  assert_eq done 1 "the PR-i detector record did not complete"
  printf 'pinned-recv-contract|PR-i|controls=%s,%s,%s,%s|interface=%s,%s|async=%s|machine-spec=%s,%s|ok=1\n' \
    "$(field "$record" ctlIfaceRecvWithRow)" "$(field "$record" ctlIfaceRecvRow)" \
    "$(field "$record" ctlAsyncControlledHeading)" "$(field "$record" ctlSpecOpRouteRow)" \
    "$(field "$record" ifaceRecvAsyncRow)" "$(field "$record" ifacePlainNoteHeading)" \
    "$(field "$record" asyncPlainHeading)" "$(field "$record" specPlainRow)" \
    "$(field "$record" specPlainStatusHeading)"
}

if [ "$scenario" = "PR-i" ]; then
  assert_pr_i
  exit $?
fi

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Io.lean ]] || setup_error "LeanIn/Runtime/Io.lean is absent"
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
trap 'rm -rf "$tmp"' EXIT

readonly loader_so="$tmp/lp-atomic.so"
readonly atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
readonly netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"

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

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/peer.o" \
    tests/pinned-recv/PR-a-peer.c >"$tmp/peer.log" 2>&1 ||
    setup_error "the loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer.log")"

  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/PR-a-caller.c" \
    <tests/pinned-recv/PR-a-caller.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the PR-a caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/PR-a-caller.c" ] || setup_error "the PR-a caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/PR-a-caller.c" "$tmp/peer.o" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the PR-a caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the PR-a caller was not produced"
}

build_prbf_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"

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

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/peer.o" \
    tests/pinned-recv/PR-bf-peer.c >"$tmp/peer.log" 2>&1 ||
    setup_error "the PR-bf loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer.log")"

  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/PR-bf-caller.c" \
    <tests/pinned-recv/PR-bf-caller.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the PR-bf caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/PR-bf-caller.c" ] || setup_error "the PR-bf caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/PR-bf-caller.c" "$tmp/peer.o" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the PR-bf caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the PR-bf caller was not produced"
}

build_prh_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"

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

  cat >"$tmp/PR-h-peer.c" <<'PRH_PEER_C'
/* In-process outbound loopback TCP peer fixture for the PR-h contract,
 * tests/pinned-recv-contract.md.
 *
 * The Lean caller connects to the route listener on 127.0.0.1 and drives each held outbound slot directly:
 * write bytes, shut the write side down for a clean EOF, abort with SO_LINGER reset, or close. The fixture
 * never reaches a non-loopback address and uses no elapsed sleep.
 */
#include <lean/lean.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define PR_H_MAX_SLOTS 64

static int g_slot_fd[PR_H_MAX_SLOTS];
static int g_slot_count = 0;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static int slot_fd(uint32_t slot) {
  pthread_mutex_lock(&g_lock);
  int fd = ((int)slot < g_slot_count) ? g_slot_fd[slot] : -1;
  pthread_mutex_unlock(&g_lock);
  return fd;
}

static int reserve_slot(void) {
  int idx = -1;
  pthread_mutex_lock(&g_lock);
  if (g_slot_count < PR_H_MAX_SLOTS) {
    idx = g_slot_count;
    g_slot_fd[idx] = -1;
    g_slot_count++;
  }
  pthread_mutex_unlock(&g_lock);
  return idx;
}

LEAN_EXPORT lean_object *pr_h_peer_connect(uint32_t port) {
  int idx = reserve_slot();
  if (idx < 0) return lean_io_result_mk_ok(lean_box_uint32(0xffffffffu));
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    pthread_mutex_lock(&g_lock);
    g_slot_fd[idx] = -1;
    pthread_mutex_unlock(&g_lock);
    return lean_io_result_mk_ok(lean_box_uint32(0xffffffffu));
  }
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons((uint16_t)port);
  if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    close(fd);
    pthread_mutex_lock(&g_lock);
    g_slot_fd[idx] = -1;
    pthread_mutex_unlock(&g_lock);
    return lean_io_result_mk_ok(lean_box_uint32(0xffffffffu));
  }
  pthread_mutex_lock(&g_lock);
  g_slot_fd[idx] = fd;
  pthread_mutex_unlock(&g_lock);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)idx));
}

LEAN_EXPORT lean_object *pr_h_peer_write(uint32_t slot, lean_object *text) {
  const char *p = lean_string_cstr(text);
  size_t n = strlen(p);
  int fd = slot_fd(slot);
  int ok = 0;
  if (fd >= 0) {
    size_t sent = 0;
    while (sent < n) {
      ssize_t k = send(fd, p + sent, n - sent, MSG_NOSIGNAL);
      if (k <= 0) break;
      sent += (size_t)k;
    }
    ok = (sent == n) ? 1 : 0;
  }
  lean_dec(text);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

LEAN_EXPORT lean_object *pr_h_peer_shutdown(uint32_t slot) {
  int fd = slot_fd(slot);
  int ok = (fd >= 0 && shutdown(fd, SHUT_WR) == 0) ? 1 : 0;
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

LEAN_EXPORT lean_object *pr_h_peer_abort(uint32_t slot) {
  int fd = slot_fd(slot);
  int ok = 0;
  if (fd >= 0) {
    struct linger lg;
    lg.l_onoff = 1;
    lg.l_linger = 0;
    setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, sizeof(lg));
    ok = (close(fd) == 0) ? 1 : 0;
    pthread_mutex_lock(&g_lock);
    if ((int)slot < g_slot_count) g_slot_fd[slot] = -1;
    pthread_mutex_unlock(&g_lock);
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

LEAN_EXPORT lean_object *pr_h_peer_close(uint32_t slot) {
  int fd = slot_fd(slot);
  int ok = 0;
  if (fd >= 0) {
    ok = (close(fd) == 0) ? 1 : 0;
    pthread_mutex_lock(&g_lock);
    if ((int)slot < g_slot_count) g_slot_fd[slot] = -1;
    pthread_mutex_unlock(&g_lock);
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}
PRH_PEER_C

  cat >"$tmp/PR-h-caller.lean" <<'PRH_CALLER_LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Async
import LeanIn.Async.Op
import LeanIn.Sched.Executor
import LeanIn.Net.Error

open LeanIn

@[extern "pr_h_peer_connect"] opaque peerConnect (port : UInt32) : IO UInt32
@[extern "pr_h_peer_write"] opaque peerWrite (slot : UInt32) (text : String) : IO UInt32
@[extern "pr_h_peer_shutdown"] opaque peerShutdown (slot : UInt32) : IO UInt32
@[extern "pr_h_peer_abort"] opaque peerAbort (slot : UInt32) : IO UInt32
@[extern "pr_h_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private def prhRecvSize : UInt64 := 64

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def errorDetail (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def ioKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def netTag : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def netDetail : LeanIn.Net.Error → String
  | .connect m => m
  | .dns m     => m
  | .io m      => m
  | _          => ""

private def tidNow : IO Nat := do return (← IO.getTID).toNat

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

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def Rec.rowLine (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← Rec.finding r k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def bump (r : Rec) (k : String) (n : Nat) : IO Nat := do
  let cur ← r.m.atomically do
    match (← get).find? (fun kv => kv.1 == k) with
    | some (_, v) => pure (v.toNat!)
    | none        => pure 0
  let next := cur + n
  Rec.put r k (toString next)
  pure next

-- An IO action lifted into Pinned without registering an extra stop settlement.
private def pinnedIO {α : Type} (act : IO α) : Runtime.Pinned α :=
  Runtime.Pinned.awaitShared
    (Runtime.Shared.ofEAsync
      (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)))

private abbrev RecvAsyncResult := Except LeanIn.Net.Error (Option ByteArray)

private def recordAsyncOutcome (rec : Rec) (pfx : String) (r : RecvAsyncResult) : IO Unit := do
  match r with
  | .ok (some bytes) =>
      Rec.put rec (pfx ++ "Class") "data"
      Rec.put rec (pfx ++ "Hex") (hexBytes bytes)
      Rec.put rec (pfx ++ "Len") (toString bytes.size)
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "ErrDetailLen") "0"
  | .ok none =>
      Rec.put rec (pfx ++ "Class") "eof"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "ErrDetailLen") "0"
  | .error e =>
      Rec.put rec (pfx ++ "Class") "error"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "ErrKind") (netTag e)
      Rec.put rec (pfx ++ "ErrDetailLen") (toString (netDetail e).toUTF8.size)

private def metric0Tid (e : Sched.Executor LeanIn.Task.Item 256) : IO Nat := do
  match ← e.metrics with
  | some ms =>
      match listAt? (ms.map (fun c => c.tid.toNat)) 0 with
      | some t => pure t
      | none => pure 0
  | none => pure 0

private def ownerCtxWith (e : Sched.Executor LeanIn.Task.Item 256)
    (cancel : LeanIn.Task.Cancel) : IO LeanIn.Task.Ctx := do
  let shared := Runtime.sharedPush e
  let ownerWake : Nat → LeanIn.Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
    fun n it => Sched.Executor.tryPushPinnedRaw e n it
  let cap := Sched.Executor.ownerStop e (Sched.Executor.workerId e 0)
  pure (LeanIn.Task.Ctx.at cancel (fun _ it => shared it) shared ownerWake
    (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 0 none (some cap)
    (Runtime.ownerIdentities e))

private def ownerFence (e : Sched.Executor LeanIn.Task.Item 256) : IO Event := do
  let ev ← Event.new
  let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Event.signal ev)
  match ← Sched.Executor.tryPushPinnedRaw e 0 item with
  | .accepted => pure ev
  | .refused => throw (IO.userError "PR-h: owner-lane fence push was refused")

-- Start the public group route on an ephemeral loopback port and publish the bound port.
private structure Route where
  portCell : Std.Mutex (Option UInt16)
  arrived  : Event
  task     : _root_.Task (Except IO.Error (Except IO.Error Unit))

private def startRoute (e : Sched.Executor LeanIn.Task.Item 256) (carriers : Nat)
    (count? : Option Nat) (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO Route := do
  let portCell ← Std.Mutex.new (none : Option UInt16)
  let arrived ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    match addr with
    | .v4 a =>
        portCell.atomically do set (some a.port)
        Event.signal arrived
    | .v6 _ =>
        throw (IO.userError "PR-h: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) carriers
        (Runtime.loopback 0) count? true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "PR-h: route published no port")
  pure { portCell := portCell, arrived := arrived, task := task }

private def Route.port (r : Route) : IO UInt16 := do
  let some p ← r.portCell.atomically do pure (← get)
    | throw (IO.userError "PR-h: missing route port")
  pure p

private def eventAt (evs : List Event) (i : Nat) : IO Event := do
  match listAt? evs i with
  | some ev => pure ev
  | none => throw (IO.userError s!"PR-h: missing event {i}")

-- A compiled pinned-body machine awaiting the plain receive through the public op route.
async def prhRecvMachine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Rec) (pfx : String) : String := do
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.recvAsync c prhRecvSize))
  (do
    let tid ← tidNow
    rec.put (pfx ++ "ResumeTid") (toString tid)
    let _ ← bump rec (pfx ++ "Count") 1
    recordAsyncOutcome rec pfx r)
  return "done"

-- A compiled pinned-body machine that is parked on the plain receive when the owner is closed.
async def prhStopMachine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Rec) (started : Event) : String := do
  Event.signal started
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.recvAsync c prhRecvSize))
  (do
    let _ ← bump rec "stopBodyResumeCount" 1
    recordAsyncOutcome rec "stopBody" r)
  return "done"

private def parkedBody (pfx : String) (rec : Rec) (entered armed : Event)
    (pcCell : Std.Mutex (Option Runtime.PinnedConn)) :
    Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  let ownerTid ← pinnedIO tidNow
  let _ ← pinnedIO (do
    pcCell.atomically do set (some pc)
    Rec.put rec (pfx ++ "OwnerTid") (toString ownerTid)
    Event.signal entered)
  let _ ← Runtime.Pinned.handle
    (do
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _ => Event.signal armed)
      pure ())
    (fun _ => pure ())
  pure ()

private def parkedSetup (pfx : String) (rec : Rec) :
    IO (Sched.Executor LeanIn.Task.Item 256 × Route × UInt32 × Runtime.PinnedConn) := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let entered ← Event.new
  let armed ← Event.new
  let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let route ← startRoute e 1 (some 1) (parkedBody pfx rec entered armed pcCell)
  let mtid ← metric0Tid e
  Rec.put rec (pfx ++ "MetricTid") (toString mtid)
  let port ← route.port
  let slot ← peerConnect port.toUInt32
  if slot == 0xffffffff then throw (IO.userError s!"PR-h {pfx}: peer connect failed")
  Event.wait entered
  Event.wait armed
  let some pc ← pcCell.atomically do pure (← get)
    | throw (IO.userError s!"PR-h {pfx}: no PinnedConn recorded")
  pure (e, route, slot, pc)

private def runMain (rec : Rec) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let n := 3
  let entered ← (List.range n).mapM (fun _ => Event.new)
  let doneEv ← (List.range n).mapM (fun _ => Event.new)
  let dataFirstDone ← Event.new
  let lateReady ← Event.new
  let idxCell ← Std.Mutex.new (0 : Nat)
  let push := Runtime.sharedPush e
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let idx ← pinnedIO (idxCell.atomically do
        let i ← get
        set (i + 1)
        pure i)
    if idx >= n then
      pure ()
    else do
      let ownerTid ← pinnedIO tidNow
      let _ ← pinnedIO (do
        if idx == 0 then Rec.put rec "ownerTid" (toString ownerTid) else pure ()
        Event.signal (← eventAt entered idx))
      let pfx := match idx with
        | 0 => "data"
        | 1 => "eof"
        | _ => "reset"
      if idx == 0 then
        let res0 ← (Runtime.PinnedConn.route pc).run
          (fun pc' => prhRecvMachine pc' push rec "data")
        let _ ← pinnedIO (do
          match res0 with
          | .ok _ => Rec.put rec "dataOuter" "ok"
          | .error _ => Rec.put rec "dataOuter" "error"
          Event.signal dataFirstDone)
        let _ ← pinnedIO (Event.wait lateReady)
        let resLate ← (Runtime.PinnedConn.route pc).run
          (fun pc' => prhRecvMachine pc' push rec "late")
        let _ ← pinnedIO (do
          match resLate with
          | .ok _ => Rec.put rec "lateOuter" "ok"
          | .error _ => Rec.put rec "lateOuter" "error"
          Rec.put rec "dataLateCount" (← Rec.finding rec "dataCount")
          Event.signal (← eventAt doneEv 0))
        pure ()
      else do
        let res ← (Runtime.PinnedConn.route pc).run
          (fun pc' => prhRecvMachine pc' push rec pfx)
        let _ ← pinnedIO (do
          match res with
          | .ok _ => Rec.put rec (pfx ++ "Outer") "ok"
          | .error _ => Rec.put rec (pfx ++ "Outer") "error"
          Event.signal (← eventAt doneEv idx))
        pure ()
  let route ← startRoute e 1 (some n) body
  let mtid ← metric0Tid e
  Rec.put rec "metric0Tid" (toString mtid)
  Rec.put rec "dataSize" (toString prhRecvSize.toNat)
  let port ← route.port
  let s0 ← peerConnect port.toUInt32
  if s0 == 0xffffffff then throw (IO.userError "PR-h main: peer connect 0 failed")
  Event.wait (← eventAt entered 0)
  if (← peerWrite s0 "prh-short") != 1 then
    throw (IO.userError "PR-h main: short write failed")
  Event.wait dataFirstDone
  if (← peerWrite s0 "prh-late") != 1 then
    throw (IO.userError "PR-h main: late write failed")
  Event.signal lateReady
  Event.wait (← eventAt doneEv 0)
  let _ ← peerClose s0
  let s1 ← peerConnect port.toUInt32
  if s1 == 0xffffffff then throw (IO.userError "PR-h main: peer connect 1 failed")
  Event.wait (← eventAt entered 1)
  if (← peerShutdown s1) != 1 then
    throw (IO.userError "PR-h main: EOF shutdown failed")
  Event.wait (← eventAt doneEv 1)
  let _ ← peerClose s1
  let s2 ← peerConnect port.toUInt32
  if s2 == 0xffffffff then throw (IO.userError "PR-h main: peer connect 2 failed")
  Event.wait (← eventAt entered 2)
  if (← peerAbort s2) != 1 then
    throw (IO.userError "PR-h main: reset abort failed")
  Event.wait (← eventAt doneEv 2)
  Sched.Executor.stop e
  let _ ← IO.wait route.task

private def runCompiledStop (rec : Rec) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let started ← Event.new
  let abortEv ← Event.new
  let doneEv ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let ownerTid ← pinnedIO tidNow
    let _ ← pinnedIO (Rec.put rec "stopOwnerTid" (toString ownerTid))
    let routeVal ← (Runtime.PinnedConn.route pc).run
      (fun pc' => ⟨fun k ctx =>
        prhStopMachine.runWithAbort pc' ctx.«local» (Runtime.sharedPush e) rec started
          ({ done := fun v => k (.ok v) ctx,
             fail := fun err => k (.error err) ctx } : LeanIn.Async.CompletionOf IO.Error String)
          (fun reason => do
            let _ ← bump rec "stopAbortCount" 1
            Rec.put rec "stopAbortKind" (ioKind reason)
            Rec.put rec "stopAbortDetailLen" (toString (errorDetail reason).toUTF8.size)
            let tid ← tidNow
            Rec.put rec "stopAbortTid" (toString tid)
            Event.signal abortEv)⟩)
    let _ ← pinnedIO (do
      match routeVal with
      | .ok _ => Rec.put rec "stopRouteOuter" "none"
      | .error _ => Rec.put rec "stopRouteOuter" "closedError"
      Event.signal doneEv)
    pure ()
  let route ← startRoute e 1 (some 1) body
  Rec.put rec "stopMetricTid" (toString (← metric0Tid e))
  let port ← route.port
  let slot ← peerConnect port.toUInt32
  if slot == 0xffffffff then throw (IO.userError "PR-h stop: peer connect failed")
  Event.wait started
  let fenceDone ← ownerFence e
  Event.wait fenceDone
  Sched.Executor.stop e
  let _ ← peerWrite slot "prh-late"
  let _ ← peerClose slot
  let _ ← IO.wait route.task
  Event.wait doneEv
  Event.wait abortEv
  Rec.put rec "stopAfterLateAbortCount" (← Rec.finding rec "stopAbortCount")
  Rec.put rec "stopAfterLateBodyResume" (← Rec.finding rec "stopBodyResumeCount")

private def runDirectCancel (rec : Rec) : IO Unit := do
  let (e, route, slot, pc) ← parkedSetup "cancel" rec
  let token ← LeanIn.Task.Cancel.new
  let ctx ← ownerCtxWith e token
  let doneEv ← Event.new
  (Runtime.PinnedConn.recvAsync pc prhRecvSize).step
    (fun (r : RecvAsyncResult) (_ : LeanIn.Task.Ctx) => do
      let _ ← bump rec "cancelCount" 1
      recordAsyncOutcome rec "cancel" r
      let tid ← tidNow
      Rec.put rec "cancelResumeTid" (toString tid)
      Event.signal doneEv)
    ctx
  let taskCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let task : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk taskCell token
  LeanIn.Task.Task.cancel task (Runtime.sharedPush e) ()
  let set ← LeanIn.Task.Cancel.isSet token
  Rec.put rec "cancelTokenSet" (if set then "1" else "0")
  Event.wait doneEv
  let _ ← peerWrite slot "prh-late"
  let fenceDone ← ownerFence e
  Event.wait fenceDone
  Sched.Executor.stop e
  let _ ← peerClose slot
  let _ ← IO.wait route.task
  Rec.put rec "cancelAfterLateClass" (← Rec.finding rec "cancelClass")
  Rec.put rec "cancelAfterLateErrKind" (← Rec.finding rec "cancelErrKind")
  Rec.put rec "cancelAfterLateCount" (← Rec.finding rec "cancelCount")

private def runDirectClose (rec : Rec) : IO Unit := do
  let (e, route, slot, pc) ← parkedSetup "closed" rec
  let token ← LeanIn.Task.Cancel.new
  let ctx ← ownerCtxWith e token
  let doneEv ← Event.new
  (Runtime.PinnedConn.recvAsync pc prhRecvSize).step
    (fun (r : RecvAsyncResult) (_ : LeanIn.Task.Ctx) => do
      let _ ← bump rec "closedCount" 1
      recordAsyncOutcome rec "closed" r
      let tid ← tidNow
      Rec.put rec "closedResumeTid" (toString tid)
      Event.signal doneEv)
    ctx
  Sched.Executor.stop e
  Event.wait doneEv
  let _ ← peerWrite slot "prh-late"
  let _ ← peerClose slot
  let _ ← IO.wait route.task
  Rec.put rec "closedAfterLateClass" (← Rec.finding rec "closedClass")
  Rec.put rec "closedAfterLateErrKind" (← Rec.finding rec "closedErrKind")
  Rec.put rec "closedAfterLateCount" (← Rec.finding rec "closedCount")

private def runRouteRun (rec : Rec) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let entered ← Event.new
  let armed ← Event.new
  let resultEv ← Event.new
  let doneEv ← Event.new
  let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let ownerTid ← pinnedIO tidNow
    let _ ← pinnedIO (do
      pcCell.atomically do set (some pc)
      Rec.put rec "rrOwnerTid" (toString ownerTid)
      Event.signal entered)
    let routeVal ← (Runtime.PinnedConn.route pc).run
      (fun pc' => ⟨fun k ctx => do
        (Runtime.PinnedConn.recvAsync pc' prhRecvSize).step
          (fun (r : RecvAsyncResult) (_ : LeanIn.Task.Ctx) => do
            let _ ← bump rec "rrCount" 1
            recordAsyncOutcome rec "rr" r
            let tid ← tidNow
            Rec.put rec "rrResumeTid" (toString tid)
            Event.signal resultEv
            k (.ok r) ctx)
          ctx
        Event.signal armed
        pure ()⟩)
    let _ ← pinnedIO (do
      match routeVal with
      | .ok _ => Rec.put rec "rrOuterKind" "none"
      | .error e =>
          Rec.put rec "rrOuterKind" (ioKind e)
          Rec.put rec "rrOuterDetailLen" (toString (errorDetail e).toUTF8.size)
      Event.signal doneEv)
    pure ()
  let route ← startRoute e 1 (some 1) body
  Rec.put rec "rrMetricTid" (toString (← metric0Tid e))
  let port ← route.port
  let slot ← peerConnect port.toUInt32
  if slot == 0xffffffff then throw (IO.userError "PR-h rr: peer connect failed")
  Event.wait entered
  Event.wait armed
  Sched.Executor.stop e
  let _ ← peerWrite slot "prh-late"
  let _ ← peerClose slot
  let _ ← IO.wait route.task
  Event.wait resultEv
  Event.wait doneEv
  Rec.put rec "rrAfterLateCount" (← Rec.finding rec "rrCount")

private def runRefusal (rec : Rec) : IO Unit := do
  let (e, route, slot, pc) ← parkedSetup "ref" rec
  if (← peerWrite slot "prh-keep") != 1 then
    throw (IO.userError "PR-h ref: keep write failed")
  let tokenA ← LeanIn.Task.Cancel.new
  let ctxA := LeanIn.Task.Ctx.unbound tokenA (Runtime.sharedPush e)
  (Runtime.PinnedConn.recvAsync pc prhRecvSize).step
    (fun (r : RecvAsyncResult) (_ : LeanIn.Task.Ctx) => do
      let _ ← bump rec "refAbsentCount" 1
      recordAsyncOutcome rec "refAbsent" r)
    ctxA
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let shared2 := Runtime.sharedPush e2
  let wake2 : Nat → LeanIn.Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
    fun n it => Sched.Executor.tryPushPinnedRaw e2 n it
  let tokenF ← LeanIn.Task.Cancel.new
  let ctxF := LeanIn.Task.Ctx.at tokenF (fun _ it => shared2 it) shared2 wake2
    (Sched.Executor.ownerToken e2) ({} : LeanIn.Task.Local) 1 none
    (some (Sched.Executor.ownerStop e2 (Sched.Executor.workerId e2 1)))
    (Runtime.ownerIdentities e2)
  (Runtime.PinnedConn.recvAsync pc prhRecvSize).step
    (fun (r : RecvAsyncResult) (_ : LeanIn.Task.Ctx) => do
      let _ ← bump rec "refForeignCount" 1
      recordAsyncOutcome rec "refForeign" r)
    ctxF
  let laneDone ← Event.new
  let tokenL ← LeanIn.Task.Cancel.new
  let ctxL ← ownerCtxWith e tokenL
  (Runtime.PinnedConn.recvAsync pc prhRecvSize).step
    (fun (r : RecvAsyncResult) (_ : LeanIn.Task.Ctx) => do
      let _ ← bump rec "laneCount" 1
      recordAsyncOutcome rec "lane" r
      let tid ← tidNow
      Rec.put rec "laneResumeTid" (toString tid)
      Event.signal laneDone)
    ctxL
  Event.wait laneDone
  Sched.Executor.stop e
  let _ ← peerClose slot
  let _ ← IO.wait route.task

private def prhKeys : List String := [
  "ownerTid", "metric0Tid",
  "dataClass", "dataHex", "dataLen", "dataSize", "dataCount", "dataResumeTid", "dataOuter",
  "dataLateCount",
  "lateClass", "lateHex", "lateLen", "lateCount", "lateResumeTid",
  "eofClass", "eofCount", "eofResumeTid", "eofOuter",
  "resetClass", "resetErrKind", "resetErrDetailLen", "resetCount", "resetResumeTid", "resetOuter",
  "stopOwnerTid", "stopMetricTid", "stopAbortTid", "stopAbortCount", "stopAbortKind",
  "stopAbortDetailLen", "stopBodyResumeCount", "stopRouteOuter",
  "stopAfterLateAbortCount", "stopAfterLateBodyResume",
  "cancelOwnerTid", "cancelMetricTid", "cancelResumeTid", "cancelClass", "cancelErrKind",
  "cancelErrDetailLen", "cancelCount", "cancelTokenSet", "cancelAfterLateCount",
  "cancelAfterLateClass", "cancelAfterLateErrKind",
  "closedOwnerTid", "closedMetricTid", "closedResumeTid", "closedClass", "closedErrKind",
  "closedErrDetailLen", "closedCount", "closedAfterLateCount", "closedAfterLateClass",
  "closedAfterLateErrKind",
  "rrOwnerTid", "rrMetricTid", "rrResumeTid", "rrClass", "rrErrKind", "rrErrDetailLen", "rrCount",
  "rrOuterKind", "rrOuterDetailLen", "rrAfterLateCount",
  "refOwnerTid", "refMetricTid",
  "refAbsentClass", "refAbsentErrKind", "refAbsentErrDetailLen", "refAbsentCount",
  "refForeignClass", "refForeignErrKind", "refForeignErrDetailLen", "refForeignCount",
  "laneClass", "laneHex", "laneLen", "laneCount", "laneResumeTid",
  "done"]

private def prhDefaultFor (k : String) : String :=
  if k.endsWith "Hex" then "0"
  else if k.endsWith "Class" then "none"
  else if k.endsWith "ErrKind" then "none"
  else if k.endsWith "AbortKind" then "none"
  else if k.endsWith "Outer" then "none"
  else if k == "rrOuterKind" then "none"
  else "0"

private def runPRh : IO UInt32 := do
  let rec ← Rec.new (prhKeys.map (fun k => (k, prhDefaultFor k)))
  runMain rec
  runCompiledStop rec
  runDirectCancel rec
  runDirectClose rec
  runRouteRun rec
  runRefusal rec
  Rec.put rec "done" "1"
  let line ← Rec.rowLine rec "record:pinnedRecv|case=PR-h" prhKeys
  IO.println line
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["PR-h"] =>
      try runPRh
      catch e =>
        IO.eprintln s!"setup: {e}"
        return 2
  | _ =>
      IO.eprintln "usage: PR-h"
      return 2
PRH_CALLER_LEAN

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/peer.o" \
    "$tmp/PR-h-peer.c" >"$tmp/peer.log" 2>&1 ||
    setup_error "the PR-h loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer.log")"

  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/PR-h-caller.c" \
    <"$tmp/PR-h-caller.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the PR-h caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/PR-h-caller.c" ] || setup_error "the PR-h caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/PR-h-caller.c" "$tmp/peer.o" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the PR-h caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the PR-h caller was not produced"
}

run_prbf_scenario() {
  timeout "$watchdog" "$tmp/caller" "$scenario" >"$tmp/run.log" 2>"$tmp/run.err"
  local rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "the $scenario caller did not finish within ${watchdog}s" "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/run.err")"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "the $scenario caller exited $rc before the scenario's assertion" \
      "$(tail -n 30 "$tmp/run.log")" "$(tail -n 30 "$tmp/run.err")"
  fi
}

# load_prbf_record <case-id> <expected-key>...: exactly one structured record for the case with the exact
# expected keys in order; a missing, repeated, extra or malformed record or key is a setup error.
load_prbf_record() {
  local case_id="$1"
  shift
  local expected_keys=("$@")
  local count token i key tok
  count="$(grep -c "^record:pinnedRecv|case=$case_id|" "$tmp/run.log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "expected exactly one record:pinnedRecv|case=$case_id record, found $count" "$(cat "$tmp/run.log")"
  record="$(grep "^record:pinnedRecv|case=$case_id|" "$tmp/run.log" | head -1)"
  IFS='|' read -r -a tokens <<<"$record"
  [ "${tokens[0]:-}" = "record:pinnedRecv" ] ||
    setup_error "record does not begin with record:pinnedRecv" "record=[$record]"
  [ "${tokens[1]:-}" = "case=$case_id" ] ||
    setup_error "record does not carry case=$case_id" "record=[$record]"
  [ "${#tokens[@]}" -eq "$((2 + ${#expected_keys[@]}))" ] ||
    setup_error "record has ${#tokens[@]} members, expected $((2 + ${#expected_keys[@]}))" "record=[$record]"
  for i in "${!expected_keys[@]}"; do
    key="${expected_keys[$i]}"
    tok="${tokens[$((i + 2))]}"
    case "$tok" in
      "$key="?*) ;;
      *) setup_error "record member $((i + 2)) is not a nonempty $key field" "record=[$record]" ;;
    esac
  done
}

assert_key_nat() {
  local key="$1"
  is_nat "$(field "$record" "$key")" ||
    setup_error "record field '$key' is not decimal" "record=[$record]"
}

assert_pr_b() {
  local case_id="PR-b"
  load_prbf_record "$case_id" ownerTid metric0Tid \
    class0 hex0 len0 resumeCount0 resumeTid0 \
    class1 resumeCount1 resumeTid1 \
    class2 errKind2 errDetailLen2 resumeCount2 resumeTid2 \
    dataSize done
  local key
  for key in ownerTid metric0Tid len0 resumeCount0 resumeTid0 resumeCount1 resumeTid1 \
    errDetailLen2 resumeCount2 resumeTid2 dataSize done; do
    assert_key_nat "$key"
  done
  local payload="prb-short" expected_hex expected_len
  expected_hex="$(printf '%s' "$payload" | od -An -v -tx1 | tr -d ' \n')"
  expected_len="${#payload}"
  # Affirmative data and EOF fields first.
  assert_eq class0 data "the short-read episode did not complete as data"
  assert_eq dataSize 64 "the request size field is not the requested 64"
  assert_eq len0 "$expected_len" "the data completion did not carry the peer's payload length"
  assert_eq hex0 "$expected_hex" "the data completion did not carry the peer's payload bytes"
  [ "$(field "$record" len0)" -lt "$(field "$record" dataSize)" ] ||
    assertion_failed "the data completion was not a short read (len $(field "$record" len0), size $(field "$record" dataSize))" "record=[$record]"
  assert_eq resumeCount0 1 "the data receive did not resume the caller exactly once"
  assert_eq class1 eof "the clean EOF episode did not complete as EOF"
  assert_eq resumeCount1 1 "the EOF receive did not resume the caller exactly once"
  # Negative/transport episode.
  assert_eq class2 error "the reset episode did not complete as an error"
  assert_eq errKind2 io "the reset episode did not report the typed io error constructor"
  [ "$(field "$record" errDetailLen2)" -gt 0 ] ||
    assertion_failed "the transport error carried an empty carrier description (errDetailLen2=0)" "record=[$record]"
  assert_eq resumeCount2 1 "the reset receive did not resume the caller exactly once"
  # Owner-lane delivery identity in every episode.
  assert_eq ownerTid "$(field "$record" metric0Tid)" "the handler did not run on the executor's worker 0 carrier"
  assert_eq resumeTid0 "$(field "$record" ownerTid)" "the data continuation did not run on the connection owner lane"
  assert_eq resumeTid1 "$(field "$record" ownerTid)" "the EOF continuation did not run on the connection owner lane"
  assert_eq resumeTid2 "$(field "$record" ownerTid)" "the error continuation did not run on the connection owner lane"
  assert_eq done 1 "the record did not complete"
  printf 'pinned-recv-contract|PR-b|dataClass=%s|dataLen=%s|eofClass=%s|errKind=%s|resumeCounts=%s,%s,%s|ok=1\n' \
    "$(field "$record" class0)" "$(field "$record" len0)" "$(field "$record" class1)" \
    "$(field "$record" errKind2)" "$(field "$record" resumeCount0)" \
    "$(field "$record" resumeCount1)" "$(field "$record" resumeCount2)"
}

assert_pr_c() {
  local case_id="PR-c"
  load_prbf_record "$case_id" \
    swDataClass swDataHex swDataLen swDataCount swDataPendArmed swDataPendAfter \
    swEofClass swEofCount swEofPendArmed swEofPendAfter \
    swStallClass swStallCount swStallPendArmed swStallPendAfter swStallAfterLate \
    scDataClass scDataHex scDataLen scDataCount scDataPendArmed scDataPendAfter \
    scEofClass scEofCount scEofPendArmed scEofPendAfter \
    scStallClass scStallCount scStallPendArmed scStallPendAfter scStallAfterLate \
    ndDataClass ndDataHex ndDataLen ndDataCount ndDataPendArmed ndDataPendAfter \
    done
  local key
  for key in swDataLen swDataCount swDataPendArmed swDataPendAfter \
    swEofCount swEofPendArmed swEofPendAfter \
    swStallCount swStallPendArmed swStallPendAfter swStallAfterLate \
    scDataLen scDataCount scDataPendArmed scDataPendAfter \
    scEofCount scEofPendArmed scEofPendAfter \
    scStallCount scStallPendArmed scStallPendAfter scStallAfterLate \
    ndDataLen ndDataCount ndDataPendArmed ndDataPendAfter done; do
    assert_key_nat "$key"
  done
  local payload="prc-payload" expected_hex expected_len
  expected_hex="$(printf '%s' "$payload" | od -An -v -tx1 | tr -d ' \n')"
  expected_len="${#payload}"
  # Affirmative completions first, on both branches and the no-deadline arm.
  assert_eq swDataClass data "the swept data receive did not complete as data"
  assert_eq swDataLen "$expected_len" "the swept data receive did not carry the peer payload length"
  assert_eq swDataHex "$expected_hex" "the swept data receive did not carry the peer payload bytes"
  assert_eq swDataCount 1 "the swept data receive did not settle exactly once"
  assert_eq swEofClass eof "the swept EOF receive did not complete as EOF"
  assert_eq swEofCount 1 "the swept EOF receive did not settle exactly once"
  assert_eq swStallClass none "the swept stall expiry did not map to outer none"
  assert_eq swStallCount 1 "the swept stall expiry did not settle exactly once"
  assert_eq swStallAfterLate 1 "the swept stall receive settled again after late data and a later advance"
  assert_eq scDataClass data "the scheduled data receive did not complete as data"
  assert_eq scDataLen "$expected_len" "the scheduled data receive did not carry the peer payload length"
  assert_eq scDataHex "$expected_hex" "the scheduled data receive did not carry the peer payload bytes"
  assert_eq scDataCount 1 "the scheduled data receive did not settle exactly once"
  assert_eq scEofClass eof "the scheduled EOF receive did not complete as EOF"
  assert_eq scEofCount 1 "the scheduled EOF receive did not settle exactly once"
  assert_eq scStallClass none "the scheduled stall expiry did not map to outer none"
  assert_eq scStallCount 1 "the scheduled stall expiry did not settle exactly once"
  assert_eq scStallAfterLate 1 "the scheduled stall receive settled again after late data and a later advance"
  # Identical observable branch relation.
  assert_eq swDataClass "$(field "$record" scDataClass)" "the swept and scheduled data classifications differ"
  assert_eq swDataHex "$(field "$record" scDataHex)" "the swept and scheduled data bytes differ"
  assert_eq swDataLen "$(field "$record" scDataLen)" "the swept and scheduled data lengths differ"
  assert_eq swDataCount "$(field "$record" scDataCount)" "the swept and scheduled data settlement counts differ"
  assert_eq swEofClass "$(field "$record" scEofClass)" "the swept and scheduled EOF classifications differ"
  assert_eq swEofCount "$(field "$record" scEofCount)" "the swept and scheduled EOF settlement counts differ"
  assert_eq swStallClass "$(field "$record" scStallClass)" "the swept and scheduled stall classifications differ"
  assert_eq swStallCount "$(field "$record" scStallCount)" "the swept and scheduled stall settlement counts differ"
  assert_eq swStallAfterLate "$(field "$record" scStallAfterLate)" "the swept and scheduled post-late settlement counts differ"
  # Both branches retire the losing timer/stall slot on a normal completion: pending returns to zero.
  for key in swDataPendAfter swEofPendAfter swStallPendAfter \
    scDataPendAfter scEofPendAfter scStallPendAfter; do
    assert_eq "$key" 0 "a receive left a timer/stall marker pending after completion"
  done
  # Same-run affirmative control for the pending detector: the scheduled arm shows an armed deadline.
  [ "$(field "$record" scDataPendArmed)" -gt 0 ] ||
    assertion_failed "the pending detector did not see the armed scheduled deadline (scDataPendArmed=0)" "record=[$record]"
  [ "$(field "$record" scStallPendArmed)" -gt 0 ] ||
    assertion_failed "the pending detector did not see the armed scheduled stall deadline (scStallPendArmed=0)" "record=[$record]"
  # No-deadline arm: data completion affirmative, then no timer armed.
  assert_eq ndDataClass data "the no-deadline receive did not complete as data"
  assert_eq ndDataLen "$expected_len" "the no-deadline receive did not carry the peer payload length"
  assert_eq ndDataHex "$expected_hex" "the no-deadline receive did not carry the peer payload bytes"
  assert_eq ndDataCount 1 "the no-deadline receive did not settle exactly once"
  assert_eq ndDataPendArmed 0 "the no-deadline receive armed a timer while parked"
  assert_eq ndDataPendAfter 0 "the no-deadline receive left a timer pending"
  assert_eq done 1 "the record did not complete"
  printf 'pinned-recv-contract|PR-c|swData=%s|scData=%s|swEof=%s|scEof=%s|swStall=%s|scStall=%s|ndPending=%s|ok=1\n' \
    "$(field "$record" swDataClass)" "$(field "$record" scDataClass)" \
    "$(field "$record" swEofClass)" "$(field "$record" scEofClass)" \
    "$(field "$record" swStallClass)" "$(field "$record" scStallClass)" \
    "$(field "$record" ndDataPendArmed)"
}

assert_pr_d() {
  local case_id="PR-d"
  load_prbf_record "$case_id" \
    tokClass tokCount tokErrKind tokErrDetailLen tokPendArmed tokWaiterArmed \
    tokWaiterBefore tokPendBefore tokWaiterAfterCancel tokPendAfterCancel \
    tokPendAfter tokWaiterAfter tokAfterLate \
    cellClass cellCount cellErrKind cellErrDetailLen cellPendArmed cellWaiterArmed cellWaiterBefore \
    cellTokenUnset cellPendAfter cellWaiterAfter cellAfterLate \
    readyClass readyCount readyErrKind readyErrDetailLen readyPendArmed readyWaiterArmed \
    readyTokenSet readyWaiterDone readyPendDone \
    rwClass rwHex rwLen rwCount rwPendArmed rwWaiterArmed \
    rwPendAfter rwWaiterAfterResult rwWaiterAfterStop rwPendDone rwAfterLate \
    done
  local key
  for key in tokCount tokErrDetailLen tokPendArmed tokWaiterArmed tokWaiterBefore tokPendBefore \
    tokWaiterAfterCancel tokPendAfterCancel tokPendAfter tokWaiterAfter tokAfterLate \
    cellCount cellErrDetailLen cellPendArmed cellWaiterArmed cellWaiterBefore cellTokenUnset \
    cellPendAfter cellWaiterAfter cellAfterLate \
    readyCount readyErrDetailLen readyPendArmed readyWaiterArmed readyTokenSet readyWaiterDone readyPendDone \
    rwLen rwCount rwPendArmed rwWaiterArmed rwPendAfter rwWaiterAfterResult \
    rwWaiterAfterStop rwPendDone rwAfterLate done; do
    assert_key_nat "$key"
  done
  # Same-run affirmative controls: the stop-cell waiter observer is populated and the deadline timer is
  # armed before firing on the parked episodes.
  [ "$(field "$record" tokWaiterArmed)" -ge 1 ] ||
    assertion_failed "the stop-cell waiter was not registered before the token firing (tokWaiterArmed=$(field "$record" tokWaiterArmed))" "record=[$record]"
  [ "$(field "$record" tokPendArmed)" -gt 0 ] ||
    assertion_failed "the receive timer was not armed before the token firing (tokPendArmed=$(field "$record" tokPendArmed))" "record=[$record]"
  [ "$(field "$record" tokWaiterBefore)" -ge 1 ] ||
    assertion_failed "the stop-cell waiter was not present before Task.cancel (tokWaiterBefore=$(field "$record" tokWaiterBefore))" "record=[$record]"
  [ "$(field "$record" tokPendBefore)" -gt 0 ] ||
    assertion_failed "the receive timer was not pending before Task.cancel (tokPendBefore=$(field "$record" tokPendBefore))" "record=[$record]"
  # Episode 0: token firing returns only after cleanup and the single settlement is committed/queued.
  assert_eq tokClass error "the token-firing receive did not settle on the error channel"
  assert_eq tokErrKind cancelled "the token-firing receive did not settle with the typed cancelled constructor"
  assert_eq tokCount 1 "the token-firing receive did not settle exactly once"
  assert_eq tokWaiterAfterCancel 0 "the stop cell still had a waiter immediately after Task.cancel returned"
  assert_eq tokPendAfterCancel 0 "a receive timer was still pending immediately after Task.cancel returned"
  assert_eq tokWaiterAfter 0 "the stop-cell waiter remained after the token winner"
  assert_eq tokPendAfter 0 "a receive timer remained pending after the token winner"
  assert_eq tokAfterLate 1 "the token-firing receive settled again after late data and a later advance"
  # Episode 1: direct cell firing without setting the token.
  [ "$(field "$record" cellWaiterArmed)" -ge 1 ] ||
    assertion_failed "the stop-cell waiter was not registered before the direct cell resolution (cellWaiterArmed=$(field "$record" cellWaiterArmed))" "record=[$record]"
  assert_eq cellClass error "the direct-cell receive did not settle on the error channel"
  assert_eq cellErrKind cancelled "the direct-cell receive did not settle with the typed cancelled constructor"
  assert_eq cellCount 1 "the direct-cell receive did not settle exactly once"
  assert_eq cellTokenUnset 1 "the direct-cell firing set the stop token"
  assert_eq cellWaiterAfter 0 "the stop-cell waiter remained after the direct-cell winner"
  assert_eq cellPendAfter 0 "a receive timer remained pending after the direct-cell winner"
  assert_eq cellAfterLate 1 "the direct-cell receive settled again after late data and a later advance"
  # Episode 2: ready firing submits no read and leaves no observer.
  assert_eq readyClass error "the ready-fired receive did not settle on the error channel"
  assert_eq readyErrKind cancelled "the ready-fired receive did not settle with the typed cancelled constructor"
  assert_eq readyCount 1 "the ready-fired receive did not settle exactly once"
  assert_eq readyPendArmed 0 "the ready-fired receive armed a timer"
  assert_eq readyWaiterArmed 0 "the ready-fired receive left a stop-cell waiter"
  assert_eq readyTokenSet 1 "the ready stop handle did not carry the pre-fired token"
  assert_eq readyWaiterDone 0 "the ready-fired receive left a stop-cell waiter after completion"
  assert_eq readyPendDone 0 "the ready-fired receive left a timer pending after completion"
  # Episode 3: read win detaches the stop observers; later token+cell firing produces no second result.
  local payload="prd-win" expected_hex expected_len
  expected_hex="$(printf '%s' "$payload" | od -An -v -tx1 | tr -d ' \n')"
  expected_len="${#payload}"
  assert_eq rwClass data "the read-win episode did not complete as data"
  assert_eq rwHex "$expected_hex" "the read-win episode did not carry the peer payload bytes"
  assert_eq rwLen "$expected_len" "the read-win episode did not carry the peer payload length"
  assert_eq rwCount 1 "the read-win receive did not settle exactly once"
  [ "$(field "$record" rwPendArmed)" -gt 0 ] ||
    assertion_failed "the read-win episode had no armed timer before the read won (rwPendArmed=0)" "record=[$record]"
  assert_eq rwPendAfter 0 "the read win did not retire the losing receive timer"
  assert_eq rwWaiterAfterResult 0 "the read win left the stop-cell waiter attached"
  assert_eq rwWaiterAfterStop 0 "firing the stop after the read win left a stop-cell waiter"
  assert_eq rwPendDone 0 "the read-win episode left a timer pending"
  assert_eq rwAfterLate 1 "firing the stop after the read win produced a second settlement"
  assert_eq done 1 "the record did not complete"
  printf 'pinned-recv-contract|PR-d|tok=%s|cell=%s|ready=%s|readwin=%s|ok=1\n' \
    "$(field "$record" tokClass)" "$(field "$record" cellClass)" \
    "$(field "$record" readyClass)" "$(field "$record" rwClass)"
}

assert_pr_e() {
  local case_id="PR-e"
  load_prbf_record "$case_id" \
    readyClass readyErrKind readyErrDetailLen readyCount readyWaiter readyPending \
    parkedClass parkedErrKind parkedErrDetailLen parkedCount \
    parkedPendArmed parkedWaiterArmed parkedPendAfter parkedWaiterAfter \
    parkedAdvanceMoved parkedCountAfterLate parkedWaiterAfterLate \
    rrClass rrErrKind rrErrDetailLen rrCount rrOuterKind rrOuterDetailLen \
    abortCount abortKind abortDetailLen abortResumeCount abortOuterKind \
    done
  local key
  for key in readyErrDetailLen readyCount readyWaiter readyPending \
    parkedErrDetailLen parkedCount parkedPendArmed parkedWaiterArmed parkedPendAfter \
    parkedWaiterAfter parkedAdvanceMoved parkedCountAfterLate parkedWaiterAfterLate \
    rrErrDetailLen rrCount rrOuterDetailLen \
    abortCount abortDetailLen abortResumeCount done; do
    assert_key_nat "$key"
  done
  # Ready path: the owner close was taken before registration; the operation returns .closed inline.
  assert_eq readyClass error "the ready-close receive did not settle on the error channel"
  assert_eq readyErrKind closed "the ready-close receive did not settle with the typed closed constructor"
  assert_eq readyCount 1 "the ready-close receive did not settle exactly once"
  assert_eq readyWaiter 0 "the ready-close receive left a stop waiter"
  assert_eq readyPending 0 "the ready-close receive left a timer pending"
  # Parked path: affirmative armed controls before the close, then .closed once with every loser cleaned.
  [ "$(field "$record" parkedPendArmed)" -gt 0 ] ||
    assertion_failed "the parked receive had no armed deadline before the owner close (parkedPendArmed=0)" "record=[$record]"
  [ "$(field "$record" parkedWaiterArmed)" -ge 1 ] ||
    assertion_failed "the parked receive had no stop-cell waiter before the owner close (parkedWaiterArmed=$(field "$record" parkedWaiterArmed))" "record=[$record]"
  assert_eq parkedClass error "the parked-close receive did not settle on the error channel"
  assert_eq parkedErrKind closed "the parked-close receive did not settle with the typed closed constructor"
  assert_eq parkedCount 1 "the parked-close receive did not settle exactly once"
  assert_eq parkedPendAfter 0 "the parked-close receive left a timer pending"
  assert_eq parkedWaiterAfter 0 "the parked-close receive left a stop-cell waiter"
  assert_eq parkedCountAfterLate 1 "a later stop or late peer completion produced a second settlement"
  assert_eq parkedWaiterAfterLate 0 "a later stop or late peer completion left a stop-cell waiter"
  # Owner-lane route-run step: the operation's own .closed is observed while the route settlement is closedError.
  assert_eq rrClass error "the route-run receive did not settle on the error channel"
  assert_eq rrErrKind closed "the route-run receive did not settle with the typed closed constructor"
  assert_eq rrCount 1 "the route-run receive did not settle exactly once"
  assert_eq rrOuterKind userError "the route-run closed settlement was not the typed closed error"
  [ "$(field "$record" rrOuterDetailLen)" -gt 0 ] ||
    assertion_failed "the route-run closed error carried an empty detail (rrOuterDetailLen=0)" "record=[$record]"
  # Compiled pinned-body route control: the existing route closed abort runs, the caller body is not resumed.
  assert_eq abortCount 1 "the compiled route closed abort did not run exactly once"
  assert_eq abortKind userError "the compiled route closed abort was not the typed route closed error"
  [ "$(field "$record" abortDetailLen)" -gt 0 ] ||
    assertion_failed "the compiled route closed abort carried an empty detail (abortDetailLen=0)" "record=[$record]"
  assert_eq abortResumeCount 0 "the compiled route control resumed the machine body after the route abort"
  assert_eq abortOuterKind closedError "the compiled route body did not report the route closed settlement"
  assert_eq done 1 "the record did not complete"
  printf 'pinned-recv-contract|PR-e|ready=%s/%s|parked=%s/%s|rr=%s/%s|abort=%s|resume=%s|ok=1\n' \
    "$(field "$record" readyClass)" "$(field "$record" readyErrKind)" \
    "$(field "$record" parkedClass)" "$(field "$record" parkedErrKind)" \
    "$(field "$record" rrClass)" "$(field "$record" rrErrKind)" \
    "$(field "$record" abortKind)" "$(field "$record" abortResumeCount)"
}

assert_pr_f() {
  local case_id="PR-f"
  load_prbf_record "$case_id" \
    typedClass typedErrKind typedErrDetailLen \
    newDeadlineClass newDeadlineErrKind newDeadlineCount \
    newDataClass newDataHex newDataLen newDataCount \
    newEofClass newEofCount \
    newErrClass newErrErrKind newErrErrDetailLen newErrCount \
    newCancelledClass newCancelledErrKind newCancelledCount \
    newClosedClass newClosedErrKind newClosedCount \
    retainedDataClass retainedDataHex retainedDataLen \
    retainedTimeoutClass retainedTimeoutErrKind \
    retainedAfterClass retainedAfterErrKind \
    done
  local key
  for key in typedErrDetailLen newDeadlineCount newDataLen newDataCount newEofCount \
    newErrErrDetailLen newErrCount newCancelledCount newClosedCount retainedDataLen done; do
    assert_key_nat "$key"
  done
  # Existing typed path reports the typed deadline constructor while the new receive maps its per-call
  # deadline to outer none on the same silent peer/clock.
  assert_eq typedClass error "the existing typed deadline path did not settle on the error channel"
  assert_eq typedErrKind deadline "the existing typed path did not report the typed deadline constructor"
  assert_eq newDeadlineClass none "the new receive per-call deadline did not map to outer none"
  assert_eq newDeadlineErrKind none "the new receive per-call deadline produced an error classification"
  assert_eq newDeadlineCount 1 "the new receive deadline episode did not settle exactly once"
  # Option shapes and typed constructors.
  local payload="prf-data" expected_hex expected_len
  expected_hex="$(printf '%s' "$payload" | od -An -v -tx1 | tr -d ' \n')"
  expected_len="${#payload}"
  assert_eq newDataClass data "the data receive did not complete as data"
  assert_eq newDataLen "$expected_len" "the data completion did not carry the peer payload length"
  assert_eq newDataHex "$expected_hex" "the data completion did not carry the peer payload bytes"
  assert_eq newDataCount 1 "the data receive did not settle exactly once"
  assert_eq newEofClass eof "the clean EOF receive did not complete as EOF"
  assert_eq newEofCount 1 "the EOF receive did not settle exactly once"
  assert_eq newErrClass error "the transport-failure receive did not settle on the error channel"
  assert_eq newErrErrKind io "the transport failure did not keep the typed io constructor"
  [ "$(field "$record" newErrErrDetailLen)" -gt 0 ] ||
    assertion_failed "the transport failure carried an empty io description (newErrErrDetailLen=0)" "record=[$record]"
  assert_eq newErrCount 1 "the transport-failure receive did not settle exactly once"
  assert_eq newCancelledClass error "the stopped receive did not settle on the error channel"
  assert_eq newCancelledErrKind cancelled "the stopped receive did not keep the typed cancelled constructor"
  assert_eq newCancelledCount 1 "the stopped receive did not settle exactly once"
  assert_eq newClosedClass error "the closed receive did not settle on the error channel"
  assert_eq newClosedErrKind closed "the closed receive did not keep the typed closed constructor"
  assert_eq newClosedCount 1 "the closed receive did not settle exactly once"
  # Retained PinnedConn operations keep their shapes and outcomes.
  assert_eq retainedDataClass data "the retained PinnedConn.recv? did not complete as data"
  assert_eq retainedDataLen "$expected_len" "the retained recv? did not carry the peer payload length"
  assert_eq retainedDataHex "$expected_hex" "the retained recv? did not carry the peer payload bytes"
  assert_eq retainedTimeoutClass none "the retained PinnedConn.recvTimeout expiry did not map to none"
  assert_eq retainedTimeoutErrKind none "the retained PinnedConn.recvTimeout produced an error classification"
  assert_eq retainedAfterClass none "the retained PinnedConn.recvTimeoutAfterSubmit expiry did not map to none"
  assert_eq retainedAfterErrKind none "the retained recvTimeoutAfterSubmit produced an error classification"
  assert_eq done 1 "the record did not complete"
  printf 'pinned-recv-contract|PR-f|typed=%s/%s|newDeadline=%s|data=%s|eof=%s|err=%s|closed=%s|retained=%s/%s/%s|ok=1\n' \
    "$(field "$record" typedClass)" "$(field "$record" typedErrKind)" \
    "$(field "$record" newDeadlineClass)" "$(field "$record" newDataClass)" \
    "$(field "$record" newEofClass)" "$(field "$record" newErrErrKind)" \
    "$(field "$record" newClosedErrKind)" "$(field "$record" retainedDataClass)" \
    "$(field "$record" retainedTimeoutClass)" "$(field "$record" retainedAfterClass)"
}

is_hex_field() {
  case "$1" in
    '' | *[!0-9a-f]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_class_field() {
  case "$1" in
    data | eof | error | none) return 0 ;;
    *) return 1 ;;
  esac
}

is_errkind_field() {
  case "$1" in
    io | closed | cancelled | deadline | busy | connect | dns | none) return 0 ;;
    *) return 1 ;;
  esac
}

assert_pr_h() {
  local case_id="PR-h"
  load_prbf_record "$case_id" \
    ownerTid metric0Tid \
    dataClass dataHex dataLen dataSize dataCount dataResumeTid dataOuter dataLateCount \
    lateClass lateHex lateLen lateCount lateResumeTid \
    eofClass eofCount eofResumeTid eofOuter \
    resetClass resetErrKind resetErrDetailLen resetCount resetResumeTid resetOuter \
    stopOwnerTid stopMetricTid stopAbortTid stopAbortCount stopAbortKind stopAbortDetailLen \
    stopBodyResumeCount stopRouteOuter stopAfterLateAbortCount stopAfterLateBodyResume \
    cancelOwnerTid cancelMetricTid cancelResumeTid cancelClass cancelErrKind cancelErrDetailLen \
    cancelCount cancelTokenSet cancelAfterLateCount cancelAfterLateClass cancelAfterLateErrKind \
    closedOwnerTid closedMetricTid closedResumeTid closedClass closedErrKind closedErrDetailLen \
    closedCount closedAfterLateCount closedAfterLateClass closedAfterLateErrKind \
    rrOwnerTid rrMetricTid rrResumeTid rrClass rrErrKind rrErrDetailLen rrCount \
    rrOuterKind rrOuterDetailLen rrAfterLateCount \
    refOwnerTid refMetricTid \
    refAbsentClass refAbsentErrKind refAbsentErrDetailLen refAbsentCount \
    refForeignClass refForeignErrKind refForeignErrDetailLen refForeignCount \
    laneClass laneHex laneLen laneCount laneResumeTid \
    done
  local key
  for key in ownerTid metric0Tid dataLen dataSize dataCount dataResumeTid dataLateCount \
    lateLen lateCount lateResumeTid eofCount eofResumeTid \
    resetErrDetailLen resetCount resetResumeTid \
    stopOwnerTid stopMetricTid stopAbortTid stopAbortCount stopAbortDetailLen \
    stopBodyResumeCount stopAfterLateAbortCount stopAfterLateBodyResume \
    cancelOwnerTid cancelMetricTid cancelResumeTid cancelErrDetailLen cancelCount cancelTokenSet \
    cancelAfterLateCount \
    closedOwnerTid closedMetricTid closedResumeTid closedErrDetailLen closedCount closedAfterLateCount \
    rrOwnerTid rrMetricTid rrResumeTid rrErrDetailLen rrCount rrOuterDetailLen rrAfterLateCount \
    refOwnerTid refMetricTid refAbsentErrDetailLen refAbsentCount refForeignErrDetailLen refForeignCount \
    laneLen laneCount laneResumeTid done; do
    assert_key_nat "$key"
  done
  for key in dataClass lateClass eofClass resetClass cancelClass cancelAfterLateClass closedClass \
    closedAfterLateClass rrClass refAbsentClass refForeignClass laneClass; do
    is_class_field "$(field "$record" "$key")" ||
      setup_error "record field '$key' is not a class in data|eof|error|none" "record=[$record]"
  done
  for key in resetErrKind cancelErrKind cancelAfterLateErrKind closedErrKind closedAfterLateErrKind \
    rrErrKind refAbsentErrKind refForeignErrKind; do
    is_errkind_field "$(field "$record" "$key")" ||
      setup_error "record field '$key' is not a typed Net.Error constructor name" "record=[$record]"
  done
  for key in dataHex lateHex laneHex; do
    is_hex_field "$(field "$record" "$key")" ||
      setup_error "record field '$key' is not lower-case hexadecimal" "record=[$record]"
  done

  local payload="prh-short" expected_hex expected_len
  local late_payload="prh-late" late_hex late_len
  local keep_payload="prh-keep" keep_hex keep_len
  expected_hex="$(printf '%s' "$payload" | od -An -v -tx1 | tr -d ' \n')"
  expected_len="${#payload}"
  late_hex="$(printf '%s' "$late_payload" | od -An -v -tx1 | tr -d ' \n')"
  late_len="${#late_payload}"
  keep_hex="$(printf '%s' "$keep_payload" | od -An -v -tx1 | tr -d ' \n')"
  keep_len="${#keep_payload}"

  # Main compiled route: affirmative data, late fence, EOF and transport-reset episodes first.
  assert_eq ownerTid "$(field "$record" metric0Tid)" \
    "the compiled handler did not run on the executor's worker 0 carrier"
  assert_eq dataClass data "the compiled short-read episode did not complete as data"
  assert_eq dataSize 64 "the request size field is not the requested 64"
  assert_eq dataLen "$expected_len" "the data completion did not carry the peer's payload length"
  assert_eq dataHex "$expected_hex" "the data completion did not carry the peer's payload bytes"
  [ "$(field "$record" dataLen)" -lt "$(field "$record" dataSize)" ] ||
    assertion_failed "the data completion was not a short read (len $(field "$record" dataLen), size $(field "$record" dataSize))" \
      "record=[$record]"
  assert_eq dataCount 1 "the data receive did not settle exactly once"
  assert_eq dataResumeTid "$(field "$record" ownerTid)" \
    "the data continuation did not run on the connection owner lane"
  assert_eq dataOuter ok "the compiled data route body did not return normally"
  assert_eq lateClass data "the late-data fence read did not complete as data"
  assert_eq lateLen "$late_len" "the late-data fence read did not carry the late payload length"
  assert_eq lateHex "$late_hex" "the late-data fence read did not carry the late payload bytes"
  assert_eq lateCount 1 "the late-data fence read did not settle exactly once"
  assert_eq lateResumeTid "$(field "$record" ownerTid)" \
    "the late-data fence continuation did not run on the connection owner lane"
  assert_eq dataLateCount 1 "late peer data produced a second settlement for the first receive"
  assert_eq eofClass eof "the clean EOF episode did not complete as EOF"
  assert_eq eofCount 1 "the clean EOF receive did not settle exactly once"
  assert_eq eofResumeTid "$(field "$record" ownerTid)" \
    "the EOF continuation did not run on the connection owner lane"
  assert_eq eofOuter ok "the compiled EOF route body did not return normally"
  assert_eq resetClass error "the transport reset episode did not settle on the error channel"
  assert_eq resetErrKind io "the transport reset did not report the typed io constructor"
  [ "$(field "$record" resetErrDetailLen)" -gt 0 ] ||
    assertion_failed "the transport reset carried an empty detail (resetErrDetailLen=0)" "record=[$record]"
  assert_eq resetCount 1 "the transport reset receive did not settle exactly once"
  assert_eq resetResumeTid "$(field "$record" ownerTid)" \
    "the transport reset continuation did not run on the connection owner lane"
  assert_eq resetOuter ok "the compiled reset route body did not return normally"

  # Compiled stop while parked: affirmative abort first, then body-not-resumed and late-inert fields.
  assert_eq stopOwnerTid "$(field "$record" stopMetricTid)" \
    "the compiled stop handler did not run on the executor's worker 0 carrier"
  assert_eq stopAbortCount 1 "the compiled stop route closed abort did not run exactly once"
  assert_eq stopAbortKind userError "the compiled stop route closed abort was not the typed closed error"
  [ "$(field "$record" stopAbortDetailLen)" -gt 0 ] ||
    assertion_failed "the compiled stop route closed abort carried an empty detail (stopAbortDetailLen=0)" \
      "record=[$record]"
  assert_eq stopAbortTid "$(field "$record" stopOwnerTid)" \
    "the compiled stop route closed abort did not run on the connection owner lane"
  assert_eq stopBodyResumeCount 0 "the compiled stop route resumed the machine body after the closed abort"
  assert_eq stopRouteOuter closedError "the compiled stop body did not report the route closed settlement"
  assert_eq stopAfterLateAbortCount 1 "late peer data produced a second compiled stop abort"
  assert_eq stopAfterLateBodyResume 0 "late peer data resumed the stopped compiled body"

  # Direct/monadic cancellation through the public task protocol.
  assert_eq cancelOwnerTid "$(field "$record" cancelMetricTid)" \
    "the direct cancellation handler did not run on the executor's worker 0 carrier"
  assert_eq cancelClass error "the cancelled receive did not settle on the error channel"
  assert_eq cancelErrKind cancelled "the cancelled receive did not report the typed cancelled constructor"
  assert_eq cancelErrDetailLen 0 "the cancelled receive carried an unexpected error detail"
  assert_eq cancelCount 1 "the cancelled receive did not settle exactly once"
  assert_eq cancelResumeTid "$(field "$record" cancelOwnerTid)" \
    "the cancelled continuation did not run on the connection owner lane"
  assert_eq cancelTokenSet 1 "the direct cancellation token was not set"
  assert_eq cancelAfterLateClass error "late peer data changed the cancelled receive classification"
  assert_eq cancelAfterLateErrKind cancelled "late peer data changed the cancelled receive error kind"
  assert_eq cancelAfterLateCount 1 "late peer data produced a second settlement for the cancelled receive"

  # Direct/monadic owner close: affirmative closed settlement first, then late-inert fields.
  assert_eq closedOwnerTid "$(field "$record" closedMetricTid)" \
    "the direct owner-close handler did not run on the executor's worker 0 carrier"
  assert_eq closedClass error "the owner-closed receive did not settle on the error channel"
  assert_eq closedErrKind closed "the owner-closed receive did not report the typed closed constructor"
  assert_eq closedErrDetailLen 0 "the owner-closed receive carried an unexpected error detail"
  assert_eq closedCount 1 "the owner-closed receive did not settle exactly once"
  assert_eq closedResumeTid "$(field "$record" closedOwnerTid)" \
    "the owner-closed continuation did not run on the connection owner lane"
  assert_eq closedAfterLateClass error "late peer data changed the owner-closed receive classification"
  assert_eq closedAfterLateErrKind closed "late peer data changed the owner-closed receive error kind"
  assert_eq closedAfterLateCount 1 "late peer data produced a second settlement for the owner-closed receive"

  # Owner-lane route-run owner close.
  assert_eq rrOwnerTid "$(field "$record" rrMetricTid)" \
    "the route-run owner-close handler did not run on the executor's worker 0 carrier"
  assert_eq rrClass error "the route-run owner-close receive did not settle on the error channel"
  assert_eq rrErrKind closed "the route-run owner-close receive did not report the typed closed constructor"
  assert_eq rrErrDetailLen 0 "the route-run owner-close receive carried an unexpected error detail"
  assert_eq rrCount 1 "the route-run owner-close receive did not settle exactly once"
  assert_eq rrResumeTid "$(field "$record" rrOwnerTid)" \
    "the route-run owner-close continuation did not run on the connection owner lane"
  assert_eq rrOuterKind userError "the route-run closed settlement was not the typed closed error"
  [ "$(field "$record" rrOuterDetailLen)" -gt 0 ] ||
    assertion_failed "the route-run closed error carried an empty detail (rrOuterDetailLen=0)" "record=[$record]"
  assert_eq rrAfterLateCount 1 "late peer data produced a second settlement for the route-run closed receive"

  # Foreign/absent-lane refusal and the same-connection valid read control.
  assert_eq refOwnerTid "$(field "$record" refMetricTid)" \
    "the refusal handler did not run on the executor's worker 0 carrier"
  assert_eq refAbsentClass error "the absent-lane receive did not settle on the error channel"
  assert_eq refAbsentErrKind io "the absent-lane refusal did not report the typed io constructor"
  [ "$(field "$record" refAbsentErrDetailLen)" -gt 0 ] ||
    assertion_failed "the absent-lane refusal carried an empty detail (refAbsentErrDetailLen=0)" "record=[$record]"
  assert_eq refAbsentCount 1 "the absent-lane refusal did not settle exactly once"
  assert_eq refForeignClass error "the foreign-lane receive did not settle on the error channel"
  assert_eq refForeignErrKind io "the foreign-lane refusal did not report the typed io constructor"
  [ "$(field "$record" refForeignErrDetailLen)" -gt 0 ] ||
    assertion_failed "the foreign-lane refusal carried an empty detail (refForeignErrDetailLen=0)" "record=[$record]"
  assert_eq refForeignCount 1 "the foreign-lane refusal did not settle exactly once"
  assert_eq laneClass data "the valid owner-lane receive did not complete as data after the refusals"
  assert_eq laneLen "$keep_len" "the valid owner-lane receive did not carry the preserved payload length"
  assert_eq laneHex "$keep_hex" "the valid owner-lane receive did not carry the preserved payload bytes"
  assert_eq laneCount 1 "the valid owner-lane receive did not settle exactly once"
  assert_eq laneResumeTid "$(field "$record" refOwnerTid)" \
    "the valid owner-lane continuation did not run on the connection owner lane"

  assert_eq done 1 "the record did not complete"
  printf 'pinned-recv-contract|PR-h|data=%s/%s|late=%s|eof=%s|reset=%s/%s|stop=%s/%s|cancel=%s/%s|closed=%s/%s|rr=%s/%s|refuse=%s,%s|ok=1\n' \
    "$(field "$record" dataClass)" "$(field "$record" dataLen)" \
    "$(field "$record" lateClass)" "$(field "$record" eofClass)" \
    "$(field "$record" resetClass)" "$(field "$record" resetErrKind)" \
    "$(field "$record" stopAbortCount)" "$(field "$record" stopBodyResumeCount)" \
    "$(field "$record" cancelClass)" "$(field "$record" cancelErrKind)" \
    "$(field "$record" closedClass)" "$(field "$record" closedErrKind)" \
    "$(field "$record" rrClass)" "$(field "$record" rrErrKind)" \
    "$(field "$record" refAbsentErrKind)" "$(field "$record" refForeignErrKind)"
}

if [ "$scenario" = "PR-a" ]; then
build_driver

timeout "$watchdog" "$tmp/caller" PR-a >"$tmp/run.log" 2>"$tmp/run.err"
rc=$?
if [ "$rc" -eq 124 ]; then
  setup_error "the PR-a caller did not finish within ${watchdog}s" "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/run.err")"
fi
if [ "$rc" -ne 0 ]; then
  setup_error "the PR-a caller exited $rc before the scenario's assertion" \
    "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/run.err")"
fi

count="$(grep -c '^record:pinnedRecv|case=PR-a|' "$tmp/run.log" || true)"
[ "$count" -eq 1 ] ||
  setup_error "expected exactly one record:pinnedRecv|case=PR-a record, found $count" "$(cat "$tmp/run.log")"
record="$(grep '^record:pinnedRecv|case=PR-a|' "$tmp/run.log" | head -1)"

expected_keys=(
  dataCount dataClass dataHex dataLen dataSize
  eofCount eofClass
  sweepCount sweepClass sweepAfterAdvanceCount sweepAfterLateCount
  withdrawImmediateCount withdrawRepeatCount withdrawSweepCount withdrawLateCount withdrawLaterSweepCount
  slotACount slotAAfterFirstAdvance slotBAfterFirstAdvance slotBCount slotBClass slotALater
  refusalRoute refusalCount refusalClass refusalDetailLen refusalRepeatCount done
)

IFS='|' read -r -a tokens <<<"$record"
[ "${tokens[0]:-}" = "record:pinnedRecv" ] ||
  setup_error "record does not begin with record:pinnedRecv" "record=[$record]"
[ "${tokens[1]:-}" = "case=PR-a" ] ||
  setup_error "record does not carry case=PR-a" "record=[$record]"
[ "${#tokens[@]}" -eq "$((2 + ${#expected_keys[@]}))" ] ||
  setup_error "record has ${#tokens[@]} members, expected $((2 + ${#expected_keys[@]}))" "record=[$record]"
for i in "${!expected_keys[@]}"; do
  key="${expected_keys[$i]}"
  tok="${tokens[$((i + 2))]}"
  case "$tok" in
    "$key="?*) ;;
    *) setup_error "record member $((i + 2)) is not a nonempty $key field" "record=[$record]" ;;
  esac
done

for key in dataCount dataLen dataSize eofCount sweepCount sweepAfterAdvanceCount sweepAfterLateCount \
  withdrawImmediateCount withdrawRepeatCount withdrawSweepCount withdrawLateCount withdrawLaterSweepCount \
  slotACount slotAAfterFirstAdvance slotBAfterFirstAdvance slotBCount slotALater \
  refusalCount refusalDetailLen refusalRepeatCount done; do
  is_nat "$(field "$record" "$key")" ||
    setup_error "record field '$key' is not decimal" "record=[$record]"
done

assert_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(field "$record" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)" "record=[$record]"
}

payload="pr-a-short"
expected_hex="$(printf '%s' "$payload" | od -An -v -tx1 | tr -d ' \n')"
expected_len="${#payload}"

# Same-run affirmative controls first: the same record detector must see a present normal completion, a
# present EOF and present sweep expiries before any absence assertion is trusted.
assert_eq dataCount 1 "the data read did not resume exactly once"
assert_eq dataClass data "the data read did not complete as data"
assert_eq dataSize 64 "the request size field is not the requested 64"
assert_eq dataLen "$expected_len" "the data read did not carry the peer's payload length"
assert_eq dataHex "$expected_hex" "the data read did not carry the peer's payload bytes"
[ "$(field "$record" dataLen)" -lt "$(field "$record" dataSize)" ] ||
  assertion_failed "the data completion was not a short read (len $(field "$record" dataLen), size $(field "$record" dataSize))" \
    "record=[$record]"
assert_eq eofCount 1 "the clean EOF read did not resume exactly once"
assert_eq eofClass eof "the clean EOF read did not complete as EOF"

assert_eq sweepCount 1 "the swept expiry did not resume exactly once"
assert_eq sweepClass none "the swept expiry did not map to none"
assert_eq sweepAfterAdvanceCount 1 "a later wheel advance resumed the expired read a second time"
assert_eq sweepAfterLateCount 1 "a late native completion resumed the expired read a second time"

assert_eq slotBAfterFirstAdvance 0 "the 20 ms control read expired at the 10 ms advance"
assert_eq slotBCount 1 "the 20 ms control read did not sweep exactly once at its own instant"
assert_eq slotBClass none "the 20 ms control read did not map its sweep to none"

# Exact-slot withdrawal relation: A was withdrawn at 10 ms, B at 20 ms on the same connection.
assert_eq slotACount 0 "withdrawing the 10 ms read invoked resume"
assert_eq slotAAfterFirstAdvance 0 "the withdrawn 10 ms read resumed at the first wheel advance"
assert_eq slotALater 0 "the withdrawn 10 ms read resumed after the separate 20 ms slot swept"

# Absence assertions after the affirmative controls: withdraw never resumes and the withdrawn slot is gone.
assert_eq withdrawImmediateCount 0 "the first withdraw invoked resume"
assert_eq withdrawRepeatCount 0 "a repeated withdraw invoked resume"
assert_eq withdrawSweepCount 0 "a wheel sweep after withdrawal invoked resume"
assert_eq withdrawLateCount 0 "a late native completion after withdrawal invoked resume"
assert_eq withdrawLaterSweepCount 0 "a later wheel sweep after withdrawal invoked resume"

# Public refusal route: resume once with a nonempty error detail, inert idempotent withdraw.
assert_eq refusalRoute retired-loop "the refusal episode did not record the retired-loop refusal route"
assert_eq refusalCount 1 "the refusal route did not resume exactly once"
assert_eq refusalClass error "the refusal route did not report an error"
[ "$(field "$record" refusalDetailLen)" -gt 0 ] ||
  assertion_failed "the refusal error carried an empty detail (refusalDetailLen=0)" "record=[$record]"
assert_eq refusalRepeatCount 1 "the inert refusal withdraw invoked resume again"

assert_eq done 1 "the record did not complete"

printf 'pinned-recv-contract|PR-a|dataClass=%s|dataLen=%s|eofClass=%s|sweepClass=%s|withdrawLate=%s|refusalRoute=%s|ok=1\n' \
  "$(field "$record" dataClass)" "$(field "$record" dataLen)" "$(field "$record" eofClass)" \
  "$(field "$record" sweepClass)" "$(field "$record" withdrawLateCount)" "$(field "$record" refusalRoute)"
elif [ "$scenario" = "PR-h" ]; then
  build_prh_driver
  run_prbf_scenario
  assert_pr_h
else
  build_prbf_driver
  run_prbf_scenario
  case "$scenario" in
    PR-b) assert_pr_b ;;
    PR-c) assert_pr_c ;;
    PR-d) assert_pr_d ;;
    PR-e) assert_pr_e ;;
    PR-f) assert_pr_f ;;
  esac
fi

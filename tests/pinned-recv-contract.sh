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
  PR-a | PR-b | PR-c | PR-d | PR-e | PR-f | PR-g) ;;
  *)
    printf 'setup error: usage: %s PR-a|PR-b|PR-c|PR-d|PR-e|PR-f|PR-g\n' "$0" >&2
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
  asyncRouteLowering="$(pr_g_bit "$async" 'lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change')"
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
  specPinnedLoweringUnchanged="$(pr_g_bit "$spec" 'with the pinned-body `route.awaitOp` lowering unchanged')"
  specDeadlineMapping="$(pr_g_bit "$spec" 'maps to outer `none` on both the swept (`clock.swept = true`, `Io.recvStallWithdrawable`) and scheduled (`clock.swept = false`) branches with `deadline = none` arming no timer')"
  specStopClose="$(pr_g_bit "$spec" '`Task.Task.cancel`/`Task.Cancel.cancel` token drain or direct stop-cell `Join.resolveFirst`) maps to `.cancelled`, its own owner-close arbitration to `.closed`')"
  specRouteAbort="$(pr_g_bit "$spec" 'the compiled pinned-body `route.awaitOp` closed abort (MA8, MA10, MA11) is preserved')"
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
  assert_eq asyncRouteLowering 1 "docs/async-guide.md note does not record the route.awaitOp lowering with no compiler/classifier change"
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
  assert_eq specPinnedLoweringUnchanged 1 "docs/design/12-machine-spec.md status does not record the pinned-body route.awaitOp lowering unchanged"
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

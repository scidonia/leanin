#!/usr/bin/env bash
#
# Behavior contract for the owner-lane synchronous IO lift on pinned computations,
# see tests/pinned-owner-lane-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake`/`.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1a
#
# OWN1a-OWN1f drive the public `Runtime.PinnedConn.liftIO`, `Runtime.PinnedConn.awaitLeaf`,
# `Runtime.PinnedConn.acceptedLoopId?`, `Runtime.PinnedConn.close`, `Runtime.PinnedConn.send`,
# `Runtime.Pinned.handle`, `Runtime.Pinned.start`/`startOn`, `Runtime.PinnedEntry.await`, and
# `Runtime.serveGroupCarriers` from a temporary public-API-only caller compiled into mktemp scratch and
# linked with the in-process loopback peer. The shell parses the caller's single structured record and owns
# the assertions.
#
# OWN5-OWN7 drive the public `Runtime.PinnedConn.sendOnDeliverRoute` and
# `Runtime.PinnedConn.sendAllOnDeliverRoute` from a temporary public-API-only caller compiled into mktemp
# scratch and linked with the unchanged in-process loopback peer; the shell parses the caller's single
# structured record and owns the assertions.
#
# OWN9 and OWN10 drive the public `Runtime.PinnedConn.sendOnDeliverRoute`,
# `sendAllOnDeliverRoute`, `send`, `sendAll`, `close`, `liftIO`, `awaitLeaf`, `Pinned.start`/`spawn`/
# `cancel` from temporary public-API-only callers linked with the same peer fixture, and run the
# public-API-only `OWN9-measure` executable in fresh processes under Valgrind callgrind for deterministic
# lock/allocation/symbol assertions and the same-run eager fast-path probe.
#
# OWN12 drives the public `Runtime.PinnedConn.recvOnDeliverRoute`, `recv?`, `recvWith?`, `recvWithPinned`,
# `recvAsync`, `close`, `liftIO`, `route.run`, `Pinned.start`, `PinnedEntry.await`, `serveGroupCarriers` and
# `connectPinned` from a temporary public-API-only caller linked with the same peer fixture (exact/short/no-loss
# bytes, EOF, close/stop/cancel first-wins typed outcomes and foreign-lane refusal), and runs the
# `OWN9-measure` receive modes (`recv-fast`, `recv-q-fast`, `recv-with-fast`, `recv-with-query-fast`,
# `recv-async-fast`, `recv-compiled-with-fast`, `recv-compiled-async-fast`, `recv-fallback`) under Valgrind
# callgrind for deterministic eager-path symbol and slope evidence.
#
# OWN13 drives the public `Runtime.PinnedConn.recvOnDeliverRoute`, `recv?`, `recvWithPinned` default controls,
# `recvWith?`, `recvAsync`, `close`, `liftIO`, `route.run`, `PinnedConn.route`, `Pinned.start`,
# `PinnedEntry.await`, `serveGroupCarriers`, `Sched.Executor.snapshot` and `Snapshot.pinnedTaken` from a
# temporary public-API-only caller linked with the same peer fixture (eager buffered reads with zero pinned-lane
# take delta, parked/controls/closed fallback controls with positive delta and retained bytes, and foreign-lane
# refusal), and compiles the `OWN13-compiled-probe.lean` lowering probe for carried and generic pinned receive
# forms. Compiled pinned-body `recvWith?`/`recvAsync` episodes cover N=1/N=4 eager deltas, controls/parked
# fallbacks and stored/aliased/ascribed/different-connection controls.
#
# OWN14 is the measurement-only callgrind/lock/registration/wake selector over the seven eager receive modes
# and the recv-fallback control (N=0/N=1/N=1000 eager runs and N=0/N=1 fallback runs), validating record lines,
# increments and slopes and printing the strict OWN14 record.
#
# OWN8 and OWN11 are pure-text reader-facing documentation detectors: OWN8 pins the existing direct
# receive/send and P292 documentation claims, and OWN11 pins the final eager fast-path limits, README/AGENTS
# updates, Net.lean doc comments, the historical P295/P297 records and the P300 paired callgrind
# record/campaign and docs section. Neither reads a build tree or runs a compiler, peer, clock or network.
#
# Exit: 0 when the scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup error (usage,
# missing repository file or built tree, build/compile/link failure, peer/route startup failure, watchdog
# timeout, caller nonzero exit, missing/repeated/extra/malformed record or field, or record-loader self-test
# failure).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
if [ "$scenario" = "OWN8" ]; then
  own8_setup_error() {
    printf 'pinned-owner-lane-contract: SETUP ERROR: %s\n' "$1" >&2
    shift
    for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
    exit 2
  }

  own8_assertion_failed() {
    printf 'pinned-owner-lane-contract: OWN8 assertion failed: %s\n' "$1" >&2
    shift
    for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
    exit 1
  }

  readonly -a OWN8_KEYS=(
    ctlIfaceRecvWithRow ctlIfaceRecvRow ctlAsyncPinnedBody ctlAsyncControlledHeading
    ctlSpecOpRouteRow ctlSpecControlledRow ctlSpecPlainRow ctlSpecChannelMatrixExclusion
    ctlPconnLimitsHeading ctlPconnRecvWithHeading ctlPconnRecvAsyncHeading
    ctlPerfP280Heading ctlPerfA255Heading ctlPerfSection20
    ifaceLiftIORow ifaceRecvWithPinnedRow ifaceSendAllOnDeliverRouteRow ifaceSendOnDeliverRouteRow
    ifaceRetainedRecvAsyncRow ifaceRetainedSendRow ifaceRetainedSendAllRow ifaceRetainedTimeoutRow
    ifaceRetainedAfterSubmitRow ifaceRetainedReceiveOps ifaceRetainedStreamNote
    ifaceLiftIOHeading ifaceLiftIONoReg ifaceLiftIOPrecedence ifaceRecvWithPinnedHeading
    ifaceRecvWithPinnedDefault ifaceRecvWithPinnedLate ifaceRecvWithPinnedLimit
    ifaceDirectSendsHeading ifaceDirectSendsLimit ifaceInliningHeading ifaceInliningNoAttribute
    ifaceInliningEvaluated ifaceInliningNotRetained ifaceInliningResidual ifaceInliningNoRepChange
    pconnLiftIOSectionHeading pconnLiftIOLimit pconnRecvWithPinnedHeading pconnRecvWithPinnedLimit
    pconnDirectSendsHeading pconnDirectSendsLimit pconnDirectSendsBullet
    pconnRetainedRecvWithLimit pconnRetainedRecvAsyncLimit pconnRetainedSendAsyncHeading
    pconnRetainedSendAsyncLimit
    asyncDirectOpsHeading asyncDirectOpsLiftIO asyncDirectOpsNoReg asyncDirectOpsRecv
    asyncDirectOpsRecvDefault asyncDirectOpsSend asyncDirectOpsSendAll asyncDirectOpsLimit
    asyncInliningHeading asyncInliningNoAttribute asyncInliningResidual asyncRetainedLowering
    asyncRetainedCloseText
    specDirectOpsHeading specDirectOpsNoCompiler specDirectOpsRows specDirectOpsRecvLimit
    specDirectOpsSendLimit specDirectOpsNoWeak specInliningHeading specInliningEvaluated
    specInliningNoAttribute specInliningResidual specRetainedControlledStatus specRetainedPlainStatus
    perfP292Heading perfP280BeforeP292 perfP292BeforeA255 perfCommit perfBaseS1 perfBaseS2 perfDate
    perfHost perfLoad perfCleanArchive perfCommandShape perfCommandChunk perfCallgrind perfPaired
    perfAlternating perfOrdered perfReversed perfSlopes perfPairedSlopes perfProgramTotalsSlopes
    perfS1Decision perfS2Decision perfS3Decision perfS4Decision perfSliceLimits
    perfCommonLimitsHeading perfCommonSharedHost perfCommonInstrument perfCommonPinnedNoWeak
    perfCommonPinnedNoLossless perfCommonPinnedNativeCopy perfCommonPinnedPeer perfCommonCellLimits
    perfCommonPairedThreshold perfNoThresholdS1 perfNoThresholdS2 perfNoThresholdS3 perfNoThresholdS4
    perfNoThresholdCommon
    agentsLaneEntry agentsCellEntry
    perfA255BeforeSec21 perfSec22Last
  )

  own8_tmp=""

  own8_require_file() {
    [ -f "$1" ] || own8_setup_error "required documentation file is absent: $1"
  }

  own8_load_record() {
    local file="$1" case_id="$2"
    local -a lines=() tokens=()
    local line i key tok val
    [ -f "$file" ] || own8_setup_error "stdout capture is absent: $file"
    mapfile -t lines <"$file" || own8_setup_error "cannot read stdout capture: $file"
    [ "${#lines[@]}" -eq 1 ] ||
      own8_setup_error "expected exactly one stdout line, found ${#lines[@]}" \
        "$(head -n 5 "$file" 2>/dev/null)"
    line="${lines[0]}"
    [ -n "$line" ] || own8_setup_error "record line is empty"
    case "$line" in
      '|'* | *'|' | *'||'*) own8_setup_error "record has an empty member" "record=[$line]" ;;
    esac
    IFS='|' read -r -a tokens <<<"$line"
    [ "${tokens[0]:-}" = "record:pinnedOwnerLane" ] ||
      own8_setup_error "record does not begin with record:pinnedOwnerLane" "record=[$line]"
    [ "${tokens[1]:-}" = "case=$case_id" ] ||
      own8_setup_error "record does not carry case=$case_id" "record=[$line]"
    [ "${#tokens[@]}" -eq "$((2 + ${#OWN8_KEYS[@]} + 1))" ] ||
      own8_setup_error "record has ${#tokens[@]} members, expected $((2 + ${#OWN8_KEYS[@]} + 1))" \
        "record=[$line]"
    [ "${tokens[${#tokens[@]}-1]:-}" = "done=1" ] ||
      own8_setup_error "record does not end with done=1" "record=[$line]"
    for i in "${!OWN8_KEYS[@]}"; do
      key="${OWN8_KEYS[$i]}"
      tok="${tokens[$((i + 2))]}"
      case "$tok" in
        "$key="*) val="${tok#"$key="}" ;;
        *) own8_setup_error "record member $((i + 2)) is not a $key field" "record=[$line]" ;;
      esac
      case "$val" in
        0 | 1) ;;
        *) own8_setup_error "record field '$key' is '$val', not 0 or 1" "record=[$line]" ;;
      esac
    done
    own8_record="$line"
  }

  own8_record_loader_selftest() {
    local dir="$own8_tmp/selftest" valid key
    mkdir -p "$dir" || own8_setup_error "cannot create the record-loader self-test directory"
    valid='record:pinnedOwnerLane|case=OWN8'
    for key in "${OWN8_KEYS[@]}"; do valid="$valid|$key=1"; done
    valid="$valid|done=1"

    own8_selftest_case() {
      local file="$1" desc="$2" expect="$3" rc
      ( own8_load_record "$file" OWN8 ) >/dev/null 2>&1
      rc=$?
      if [ "$expect" = "reject" ]; then
        [ "$rc" -eq 2 ] ||
          own8_setup_error "record-loader self-test: $desc was not rejected with exit 2 (got $rc)"
      else
        [ "$rc" -eq 0 ] ||
          own8_setup_error "record-loader self-test: $desc was rejected with exit $rc"
      fi
    }

    printf '%s\n' "$valid" >"$dir/valid"
    own8_selftest_case "$dir/valid" "a well-formed record" accept

    own8_selftest_case "$dir/absent_record" "a missing record file" reject
    : >"$dir/empty_record"
    own8_selftest_case "$dir/empty_record" "an empty record file" reject

    printf '%s\n%s\n' "$valid" "$valid" >"$dir/repeated_record"
    own8_selftest_case "$dir/repeated_record" "a repeated record" reject
    printf '%s\nextra\n' "$valid" >"$dir/extra_line"
    own8_selftest_case "$dir/extra_line" "an extra stdout line" reject

    printf '%s\n' "${valid/record:pinnedOwnerLane/record:pinnedOwnerLaneX}" >"$dir/wrong_prefix"
    own8_selftest_case "$dir/wrong_prefix" "a wrong record prefix" reject
    printf '%s\n' "${valid/case=OWN8/case=OWN9}" >"$dir/wrong_case"
    own8_selftest_case "$dir/wrong_case" "a wrong case id" reject

    printf '%s\n' "${valid/|ctlIfaceRecvWithRow=1/}" >"$dir/missing_key"
    own8_selftest_case "$dir/missing_key" "a missing key" reject
    printf '%s\n' "${valid/|ctlIfaceRecvWithRow=1/|ctlIfaceRecvWithRow=1|ctlIfaceRecvWithRow=1}" \
      >"$dir/repeated_key"
    own8_selftest_case "$dir/repeated_key" "a repeated key" reject
    printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/extra_key"
    own8_selftest_case "$dir/extra_key" "an extra key" reject
    printf '%s\n' "${valid/|ctlIfaceRecvWithRow=1|ctlIfaceRecvRow=1/|ctlIfaceRecvRow=1|ctlIfaceRecvWithRow=1}" \
      >"$dir/out_of_order"
    own8_selftest_case "$dir/out_of_order" "keys out of order" reject

    printf '%s\n' "${valid/|ctlIfaceRecvWithRow=1/|ctlIfaceRecvWithRow=1|}" >"$dir/empty_member"
    own8_selftest_case "$dir/empty_member" "an empty member" reject
    printf '%s\n' "${valid/|ctlIfaceRecvWithRow=1/|ctlIfaceRecvWithRow=2}" >"$dir/non_bit_2"
    own8_selftest_case "$dir/non_bit_2" "a non-bit value 2" reject
    printf '%s\n' "${valid/|ctlIfaceRecvWithRow=1/|ctlIfaceRecvWithRow=yes}" >"$dir/non_bit_yes"
    own8_selftest_case "$dir/non_bit_yes" "a non-bit value yes" reject
    printf '%s\n' "${valid/|ctlIfaceRecvWithRow=1/|ctlIfaceRecvWithRow=}" >"$dir/empty_value"
    own8_selftest_case "$dir/empty_value" "an empty field value" reject

    printf '%s\n' "${valid/|done=1/|done=0}" >"$dir/wrong_done"
    own8_selftest_case "$dir/wrong_done" "done=0" reject
    printf '%s\n' "${valid/|done=1/}" >"$dir/missing_done"
    own8_selftest_case "$dir/missing_done" "a missing done member" reject
  }

  own8_check_field() {
    local file="$1" mode="$2" literal="$3"
    case "$mode" in
      fq) grep -Fq -- "$literal" "$file" ;;
      fxq) grep -Fxq -- "$literal" "$file" ;;
      p292)
        OWN8_LIT="$literal" awk '
          BEGIN { insec = 0; found = 0 }
          /^## P292:/ { insec = 1; next }
          insec && /^## / { exit }
          insec && index($0, ENVIRON["OWN8_LIT"]) > 0 { found = 1 }
          END { exit found ? 0 : 1 }
        ' "$file"
        ;;
      p292count)
        OWN8_LIT="$literal" awk '
          BEGIN { insec = 0; n = 0 }
          /^## P292:/ { insec = 1; next }
          insec && /^## / { exit }
          insec && index($0, ENVIRON["OWN8_LIT"]) > 0 { n++ }
          END { exit (n >= 4) ? 0 : 1 }
        ' "$file"
        ;;
      p280p292)
        awk '
          BEGIN { fence = 0; n = 0; p280 = 0; p292 = 0 }
          /^```/ { fence = !fence; next }
          fence { next }
          /^## / {
            n++
            if (substr($0, 1, 8) == "## P280:") p280 = n
            if (substr($0, 1, 8) == "## P292:") p292 = n
          }
          END { exit (p280 > 0 && p292 > 0 && p280 < p292) ? 0 : 1 }
        ' "$file"
        ;;
      p292a255)
        awk '
          BEGIN { fence = 0; n = 0; p292 = 0; a255 = 0 }
          /^```/ { fence = !fence; next }
          fence { next }
          /^## / {
            n++
            if (substr($0, 1, 8) == "## P292:") p292 = n
            if (substr($0, 1, 8) == "## A255:") a255 = n
          }
          END { exit (p292 > 0 && a255 > 0 && p292 < a255) ? 0 : 1 }
        ' "$file"
        ;;
      a255sec21)
        awk '
          BEGIN { fence = 0; n = 0; a255 = 0; sec21 = 0 }
          /^```/ { fence = !fence; next }
          fence { next }
          /^## / {
            n++
            if (substr($0, 1, 8) == "## A255:") a255 = n
            if ($0 == "## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)") sec21 = n
          }
          END { exit (a255 > 0 && sec21 > 0 && a255 < sec21) ? 0 : 1 }
        ' "$file"
        ;;
      sec22last)
        awk '
          BEGIN { fence = 0; last = "" }
          /^```/ { fence = !fence; next }
          fence { next }
          /^## / { last = $0 }
          END { exit (last == "## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)") ? 0 : 1 }
        ' "$file"
        ;;
      *) own8_setup_error "unknown detector mode: $mode" ;;
    esac
  }

  own8_main() {
    [ "$#" -eq 1 ] || own8_setup_error "unexpected argument: ${2:-}" "usage: $0 OWN8"
    own8_require_file "docs/interface.md"
    own8_require_file "docs/pinned-conn.md"
    own8_require_file "docs/async-guide.md"
    own8_require_file "docs/design/12-machine-spec.md"
    own8_require_file "docs/PERFORMANCE.md"
    own8_require_file "AGENTS.md"

    own8_tmp="$(mktemp -d)" || own8_setup_error "cannot create a temporary directory"
    trap 'rm -rf "$own8_tmp"' EXIT
    own8_record_loader_selftest

    local rec="record:pinnedOwnerLane|case=OWN8"
    local -a own8_values=()
    local key file mode literal val i=0
    while IFS=$'\t' read -r key file mode literal; do
      [ -n "$key" ] || continue
      if own8_check_field "$file" "$mode" "$literal"; then val=1; else val=0; fi
      own8_values+=("$val")
      rec="$rec|$key=$val"
    done <<'OWN8_FIELDS_EOF'
ctlIfaceRecvWithRow	docs/interface.md	fq	| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
ctlIfaceRecvRow	docs/interface.md	fq	| `LeanIn.Runtime.PinnedConn.recv?` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ctlAsyncPinnedBody	docs/async-guide.md	fq	**Pinned-body machines.**
ctlAsyncControlledHeading	docs/async-guide.md	fq	**Controlled pinned receive through the op route.**
ctlSpecOpRouteRow	docs/design/12-machine-spec.md	fq	| Op-route await |
ctlSpecControlledRow	docs/design/12-machine-spec.md	fq	| Controlled pinned receive (`PinnedConn.recvWith?`) |
ctlSpecPlainRow	docs/design/12-machine-spec.md	fq	| Plain pinned receive (`PinnedConn.recvAsync`) |
ctlSpecChannelMatrixExclusion	docs/design/12-machine-spec.md	fq	| Raw IO step throws | **documented exclusion retained (not covered)**
ctlPconnLimitsHeading	docs/pinned-conn.md	fxq	## Limits
ctlPconnRecvWithHeading	docs/pinned-conn.md	fxq	## The controlled, machine-awaitable receive (PinnedConn.recvWith?)
ctlPconnRecvAsyncHeading	docs/pinned-conn.md	fxq	## The plain, machine-awaitable receive (PinnedConn.recvAsync)
ctlPerfP280Heading	docs/PERFORMANCE.md	fxq	## P280: shared-executor inject-cell hot/cold split (measured on `f6d09da` and `de2c552`)
ctlPerfA255Heading	docs/PERFORMANCE.md	fxq	## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)
ctlPerfSection20	docs/PERFORMANCE.md	fxq	## 20. 64-connection and multi-worker saturation profile (measured on 3bd6967)
ifaceLiftIORow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.liftIO` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRecvWithPinnedRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.recvWithPinned` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceSendAllOnDeliverRouteRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.sendAllOnDeliverRoute` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceSendOnDeliverRouteRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.sendOnDeliverRoute` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedRecvAsyncRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.recvAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
ifaceRetainedSendRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.send` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedSendAllRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.sendAll` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedTimeoutRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.recvTimeout` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedAfterSubmitRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.recvTimeoutAfterSubmit` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedReceiveOps	docs/interface.md	fq	remain pinned monad APIs with their signatures unchanged.
ifaceRetainedStreamNote	docs/interface.md	fq	**A pinned connection exposes a stream record that generic readers compose over.**
ifaceLiftIOHeading	docs/interface.md	fq	**A pinned connection lifts synchronous `IO` on its owner lane.**
ifaceLiftIONoReg	docs/interface.md	fq	It performs no stop registration, no `Task.Item`, no fresh mutex or condition variable, no commit and no await, and it neither cancels nor preempts a running action, so a blocking action stalls its owner carrier.
ifaceLiftIOPrecedence	docs/interface.md	fq	the public precedence evidence pins route-stopped before explicit-connection-close
ifaceRecvWithPinnedHeading	docs/interface.md	fq	**A pinned connection exposes a direct controlled receive.**
ifaceRecvWithPinnedDefault	docs/interface.md	fq	With default controls (`deadline = none`, `stop = none`) the receive takes a lightweight owner-lane path: one close registration and one one-shot read/close/context-cancel winner with cleanup, no fresh mutex, condition variable, timer or stop observer and no timer arming
ifaceRecvWithPinnedLate	docs/interface.md	fq	with late completions and late stop or cancel signals inert
ifaceRecvWithPinnedLimit	docs/interface.md	fq	**Limits:** withdrawing the Lean registration makes this operation's completion inert and retires any timer or stall slot, but a native libuv read already accepted by a loop cannot be recalled and a later native completion is consumed into a discarded outcome; there is no lossless-cancelable receive promise and no general weak-memory proof.
ifaceDirectSendsHeading	docs/interface.md	fq	**A pinned connection exposes direct `Pinned` sends.**
ifaceDirectSendsLimit	docs/interface.md	fq	**Limits:** withdrawing the Lean registration cannot recall a native libuv write or eager prefix already accepted by a loop; an eager attempt borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive bytes submitted before close or cancellation; there is no lossless-cancelable write promise and no general weak-memory proof.
ifaceInliningHeading	docs/interface.md	fq	**Pinned combinators are not inlined.**
ifaceInliningNoAttribute	docs/interface.md	fq	carry no `@[inline]` attribute
ifaceInliningEvaluated	docs/interface.md	fq	inlining them was evaluated with the paired recursive
ifaceInliningNotRetained	docs/interface.md	fq	and not retained because it increased instructions per step
ifaceInliningResidual	docs/interface.md	fq	the residual per-bind closure and allocation cost remains a documented limit with no promise.
ifaceInliningNoRepChange	docs/interface.md	fq	No compiled or CPS pinned-body representation change is taken
pconnLiftIOSectionHeading	docs/pinned-conn.md	fxq	## The direct `Pinned` synchronous IO lift (`PinnedConn.liftIO`)
pconnLiftIOLimit	docs/pinned-conn.md	fq	`PinnedConn.liftIO` is synchronous and inline on the owner lane: it performs no stop registration, `Task.Item`, fresh mutex or condition variable, commit or await, and a running action cannot be cancelled or preempted, so a blocking action stalls its owner carrier.
pconnRecvWithPinnedHeading	docs/pinned-conn.md	fxq	## The direct, controlled pinned receive (`PinnedConn.recvWithPinned`)
pconnRecvWithPinnedLimit	docs/pinned-conn.md	fq	**Limit:** withdrawing this operation's Lean registration makes its completion inert and retires any timer or stall slot, but a native libuv read request already accepted by a loop cannot be recalled; a later native completion is consumed into a discarded outcome. There is no lossless-cancelable receive promise and no general weak-memory proof.
pconnDirectSendsHeading	docs/pinned-conn.md	fxq	## The direct pinned sends (`PinnedConn.sendOnDeliverRoute`, `PinnedConn.sendAllOnDeliverRoute`)
pconnDirectSendsLimit	docs/pinned-conn.md	fq	**Limits:** withdrawing the Lean registration cannot recall a native libuv write request or eager prefix already accepted by a loop; an eager attempt borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive bytes submitted before close or cancellation; there is no lossless-cancelable write promise and no general weak-memory proof. A write failure on the eager path reports `.error (.io ...)` with the same carrier voice and close/connection-mark cleanup as the existing write path.
pconnDirectSendsBullet	docs/pinned-conn.md	fq	Withdrawing the Lean write registration makes completion inert, but an accepted native libuv write or eager prefix cannot be recalled; the eager path borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive bytes submitted before close or cancellation; there is no lossless-cancelable write promise and no general weak-memory proof.
pconnRetainedRecvWithLimit	docs/pinned-conn.md	fq	`PinnedConn.recvWith?` makes one read per call with no hidden retry or accumulation; withdrawing its Lean registration retires its timer or stall slot and makes completion inert, but cannot recall an already accepted native read, whose later completion is consumed into a discarded outcome.
pconnRetainedRecvAsyncLimit	docs/pinned-conn.md	fq	`PinnedConn.recvAsync` makes one read per call with no hidden retry or accumulation and arms no timer; withdrawing its Lean registration detaches its cancellation observer and makes completion inert, but cannot recall an already accepted native read, whose later completion is consumed into a discarded outcome.
pconnRetainedSendAsyncHeading	docs/pinned-conn.md	fxq	## The machine-awaitable pinned sends (PinnedConn.sendAsync, PinnedConn.sendAllAsync)
pconnRetainedSendAsyncLimit	docs/pinned-conn.md	fq	`PinnedConn.sendAsync` and `PinnedConn.sendAllAsync` write every byte or chunk in program order with no hidden coalescing, reordering, retry or resend; withdrawing the Lean write registration makes completion inert, but an accepted native libuv write cannot be recalled and a peer may still receive bytes submitted before close or cancellation.
asyncDirectOpsHeading	docs/async-guide.md	fq	**Direct pinned owner-lane operations.**
asyncDirectOpsLiftIO	docs/async-guide.md	fq	PinnedConn.liftIO {α : Type} (act : IO α) : Pinned α
asyncDirectOpsNoReg	docs/async-guide.md	fq	performs no stop registration, `Task.Item`, mutex, commit or await, and cannot cancel or preempt a running action
asyncDirectOpsRecv	docs/async-guide.md	fq	PinnedConn.recvWithPinned (pc : PinnedConn) (clock : Clock) (controls : PinnedRecvControls := {}) : Pinned (Except LeanIn.Net.Error (Option (Option ByteArray)))
asyncDirectOpsRecvDefault	docs/async-guide.md	fq	default controls take the lightweight path with no fresh mutex, condition variable, timer or stop observer and no timer arming
asyncDirectOpsSend	docs/async-guide.md	fq	PinnedConn.sendOnDeliverRoute (pc : PinnedConn) (data : ByteArray) : Pinned (Except LeanIn.Net.Error Unit)
asyncDirectOpsSendAll	docs/async-guide.md	fq	PinnedConn.sendAllOnDeliverRoute (pc : PinnedConn) (chunks : Array ByteArray) : Pinned (Except LeanIn.Net.Error Unit)
asyncDirectOpsLimit	docs/async-guide.md	fq	**Limits:** withdrawn Lean registrations make completion inert but cannot recall an accepted native libuv read, write or eager prefix; the eager path borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive submitted bytes before close or cancellation; `recvWithPinned` makes no lossless-cancelable receive promise, the direct sends make no lossless-cancelable write promise, and none makes a general weak-memory proof.
asyncInliningHeading	docs/async-guide.md	fq	**Pinned combinator inlining (evaluated, not retained).**
asyncInliningNoAttribute	docs/async-guide.md	fq	The `Pinned` helpers carry no `@[inline]` attribute
asyncInliningResidual	docs/async-guide.md	fq	The residual per-bind closure and allocation cost remains a documented limit with no promise
asyncRetainedLowering	docs/async-guide.md	fq	its lowering is pinned-only
asyncRetainedCloseText	docs/async-guide.md	fq	A refused registration settles the awaiting body once inline through its abort destination with the stable closed error
specDirectOpsHeading	docs/design/12-machine-spec.md	fq	**Direct pinned owner-lane primitives add no compiler form.**
specDirectOpsNoCompiler	docs/design/12-machine-spec.md	fq	they add no classifier-recognized name, `Awaitable` instance, generated declaration, compiler rewrite or `machine-direct` row, and the direct receive and send spellings use no `placeOn`, compiled machine or `awaitOp`
specDirectOpsRows	docs/design/12-machine-spec.md	fq	Their awaitability rows are `pinned` (not machine-awaitable).
specDirectOpsRecvLimit	docs/design/12-machine-spec.md	fq	the withdrawal/no-recall and no-lossless-cancelable-receive limits
specDirectOpsSendLimit	docs/design/12-machine-spec.md	fq	Its limits are the borrowed-call/kernel-copy and fallback-copy, no-recall of an accepted native write or prefix, the retained WH7 queued-copy decision for asynchronous queued writes, no lossless-cancelable write promise and no general weak-memory proof
specDirectOpsNoWeak	docs/design/12-machine-spec.md	fq	None adds a general weak-memory proof
specInliningHeading	docs/design/12-machine-spec.md	fq	Pinned combinator inlining status
specInliningEvaluated	docs/design/12-machine-spec.md	fq	evaluated and not retained
specInliningNoAttribute	docs/design/12-machine-spec.md	fq	The `Pinned` helpers carry no `@[inline]` attribute
specInliningResidual	docs/design/12-machine-spec.md	fq	The residual per-bind closure and allocation cost remains a documented limit with no promise
specRetainedControlledStatus	docs/design/12-machine-spec.md	fq	**Controlled pinned receive machine-op status.**
specRetainedPlainStatus	docs/design/12-machine-spec.md	fq	**Plain pinned receive machine-op status.**
perfP292Heading	docs/PERFORMANCE.md	fxq	## P292: pinned owner-lane measurement campaign (measured on `2119db6`, bases `260dfda` and `d90ca0e`)
perfP280BeforeP292	docs/PERFORMANCE.md	p280p292	top-level heading "## P280:" precedes top-level heading "## P292:"
perfP292BeforeA255	docs/PERFORMANCE.md	p292a255	top-level heading "## P292:" precedes top-level heading "## A255:"
perfCommit	docs/PERFORMANCE.md	p292	The measured code commit is `2119db604f0b520f0bc17d962f4838e32d46fd28` (`2119db6`).
perfBaseS1	docs/PERFORMANCE.md	p292	The S1/C2 base is `260dfda1988fcfa342b0ff178bab494389675663` (`260dfda`)
perfBaseS2	docs/PERFORMANCE.md	p292	S2/C4 base is `d90ca0e3f1e9e9a5de3e66c8f8b666367389c473` (`d90ca0e`).
perfDate	docs/PERFORMANCE.md	p292	measurements were taken on 2026-12-21 UTC
perfHost	docs/PERFORMANCE.md	p292	on shared host x86_64 Linux, 32 CPUs, valgrind 3.27.1
perfLoad	docs/PERFORMANCE.md	p292	Host load average ranges were S1
perfCleanArchive	docs/PERFORMANCE.md	p292	Clean base and head archives were extracted with `git archive`
perfCommandShape	docs/PERFORMANCE.md	p292	Command shape per pair
perfCommandChunk	docs/PERFORMANCE.md	p292	Command chunk per pair
perfCallgrind	docs/PERFORMANCE.md	p292	valgrind --tool=callgrind --quiet --callgrind-out-file=
perfPaired	docs/PERFORMANCE.md	p292	the paired measurement observed an increase
perfAlternating	docs/PERFORMANCE.md	p292	alternating base/head direct runs at N=10000 in one host chunk
perfOrdered	docs/PERFORMANCE.md	p292	N=0/N=10000 runs in the ordered sequence below; the wall measurement was five
perfReversed	docs/PERFORMANCE.md	p292	reversed order
perfSlopes	docs/PERFORMANCE.md	p292	Raw callgrind totals and slopes
perfPairedSlopes	docs/PERFORMANCE.md	p292	Default paired slopes:
perfProgramTotalsSlopes	docs/PERFORMANCE.md	p292	Raw `PROGRAM TOTALS` Ir and slopes
perfS1Decision	docs/PERFORMANCE.md	p292	**Decision (reject; removed):**
perfS2Decision	docs/PERFORMANCE.md	p292	**Decision (keep):** the no-controls fast path
perfS3Decision	docs/PERFORMANCE.md	p292	**Decision (reject as an Ir improvement; inconclusive):**
perfS4Decision	docs/PERFORMANCE.md	p292	**Decision (keep):** keep the unpublished owner-lane cell
perfSliceLimits	docs/PERFORMANCE.md	p292count	- **Limits:** shared-host load
perfCommonLimitsHeading	docs/PERFORMANCE.md	p292	### P292.6 Common limits
perfCommonSharedHost	docs/PERFORMANCE.md	p292	- **Shared host and load:** all measurements ran on a shared host
perfCommonInstrument	docs/PERFORMANCE.md	p292	- **Instrument:** callgrind serializes execution and models no cache hierarchy;
perfCommonPinnedNoWeak	docs/PERFORMANCE.md	p292	- **Pinned send and receive limits:** no general weak-memory proof is taken
perfCommonPinnedNoLossless	docs/PERFORMANCE.md	p292	lossless-cancelable receive or write promise is made because a native request
perfCommonPinnedNativeCopy	docs/PERFORMANCE.md	p292	already accepted by libuv cannot be recalled; the native shim owns a copy of
perfCommonPinnedPeer	docs/PERFORMANCE.md	p292	bytes submitted before close or cancellation.
perfCommonCellLimits	docs/PERFORMANCE.md	p292	- **Owner-lane cell limits:** `OwnerLaneCell` is owner-thread-only with no
perfCommonPairedThreshold	docs/PERFORMANCE.md	p292	wall samples are paired in one host chunk only. No threshold, ratio or
perfNoThresholdS1	docs/PERFORMANCE.md	p292	or ratio claim is asserted beyond the observed paired samples.
perfNoThresholdS2	docs/PERFORMANCE.md	p292	No threshold asserted.
perfNoThresholdS3	docs/PERFORMANCE.md	p292	threshold or ratio asserted.
perfNoThresholdS4	docs/PERFORMANCE.md	p292	No threshold or
perfNoThresholdCommon	docs/PERFORMANCE.md	p292	No threshold, ratio or
agentsLaneEntry	AGENTS.md	fq	The pinned owner-lane primitive contract is `tests/pinned-owner-lane-contract.md` with `tests/pinned-owner-lane-contract.sh`
agentsCellEntry	AGENTS.md	fq	The owner-lane mutable-cell contract is `tests/pinned-owner-cell-contract.md` with `tests/pinned-owner-cell-contract.sh`
perfA255BeforeSec21	docs/PERFORMANCE.md	a255sec21	top-level heading "## A255:" precedes the exact top-level heading "## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)"
perfSec22Last	docs/PERFORMANCE.md	sec22last	the exact top-level heading "## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)" is the last top-level "## " heading
OWN8_FIELDS_EOF
    rec="$rec|done=1"
    printf '%s\n' "$rec" >"$own8_tmp/record"
    own8_load_record "$own8_tmp/record" OWN8

    i=0
    while IFS=$'\t' read -r key file mode literal; do
      [ -n "$key" ] || continue
      val="${own8_values[$i]}"
      if [ "$val" -ne 1 ]; then
        own8_assertion_failed "$key=0: documentation claim does not hold" \
          "claim: $literal" "file: $file" "mode: $mode"
      fi
      i=$((i + 1))
    done <<'OWN8_FIELDS_EOF'
ctlIfaceRecvWithRow	docs/interface.md	fq	| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
ctlIfaceRecvRow	docs/interface.md	fq	| `LeanIn.Runtime.PinnedConn.recv?` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ctlAsyncPinnedBody	docs/async-guide.md	fq	**Pinned-body machines.**
ctlAsyncControlledHeading	docs/async-guide.md	fq	**Controlled pinned receive through the op route.**
ctlSpecOpRouteRow	docs/design/12-machine-spec.md	fq	| Op-route await |
ctlSpecControlledRow	docs/design/12-machine-spec.md	fq	| Controlled pinned receive (`PinnedConn.recvWith?`) |
ctlSpecPlainRow	docs/design/12-machine-spec.md	fq	| Plain pinned receive (`PinnedConn.recvAsync`) |
ctlSpecChannelMatrixExclusion	docs/design/12-machine-spec.md	fq	| Raw IO step throws | **documented exclusion retained (not covered)**
ctlPconnLimitsHeading	docs/pinned-conn.md	fxq	## Limits
ctlPconnRecvWithHeading	docs/pinned-conn.md	fxq	## The controlled, machine-awaitable receive (PinnedConn.recvWith?)
ctlPconnRecvAsyncHeading	docs/pinned-conn.md	fxq	## The plain, machine-awaitable receive (PinnedConn.recvAsync)
ctlPerfP280Heading	docs/PERFORMANCE.md	fxq	## P280: shared-executor inject-cell hot/cold split (measured on `f6d09da` and `de2c552`)
ctlPerfA255Heading	docs/PERFORMANCE.md	fxq	## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)
ctlPerfSection20	docs/PERFORMANCE.md	fxq	## 20. 64-connection and multi-worker saturation profile (measured on 3bd6967)
ifaceLiftIORow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.liftIO` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRecvWithPinnedRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.recvWithPinned` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceSendAllOnDeliverRouteRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.sendAllOnDeliverRoute` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceSendOnDeliverRouteRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.sendOnDeliverRoute` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedRecvAsyncRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.recvAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
ifaceRetainedSendRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.send` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedSendAllRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.sendAll` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedTimeoutRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.recvTimeout` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedAfterSubmitRow	docs/interface.md	fxq	| `LeanIn.Runtime.PinnedConn.recvTimeoutAfterSubmit` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
ifaceRetainedReceiveOps	docs/interface.md	fq	remain pinned monad APIs with their signatures unchanged.
ifaceRetainedStreamNote	docs/interface.md	fq	**A pinned connection exposes a stream record that generic readers compose over.**
ifaceLiftIOHeading	docs/interface.md	fq	**A pinned connection lifts synchronous `IO` on its owner lane.**
ifaceLiftIONoReg	docs/interface.md	fq	It performs no stop registration, no `Task.Item`, no fresh mutex or condition variable, no commit and no await, and it neither cancels nor preempts a running action, so a blocking action stalls its owner carrier.
ifaceLiftIOPrecedence	docs/interface.md	fq	the public precedence evidence pins route-stopped before explicit-connection-close
ifaceRecvWithPinnedHeading	docs/interface.md	fq	**A pinned connection exposes a direct controlled receive.**
ifaceRecvWithPinnedDefault	docs/interface.md	fq	With default controls (`deadline = none`, `stop = none`) the receive takes a lightweight owner-lane path: one close registration and one one-shot read/close/context-cancel winner with cleanup, no fresh mutex, condition variable, timer or stop observer and no timer arming
ifaceRecvWithPinnedLate	docs/interface.md	fq	with late completions and late stop or cancel signals inert
ifaceRecvWithPinnedLimit	docs/interface.md	fq	**Limits:** withdrawing the Lean registration makes this operation's completion inert and retires any timer or stall slot, but a native libuv read already accepted by a loop cannot be recalled and a later native completion is consumed into a discarded outcome; there is no lossless-cancelable receive promise and no general weak-memory proof.
ifaceDirectSendsHeading	docs/interface.md	fq	**A pinned connection exposes direct `Pinned` sends.**
ifaceDirectSendsLimit	docs/interface.md	fq	**Limits:** withdrawing the Lean registration cannot recall a native libuv write or eager prefix already accepted by a loop; an eager attempt borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive bytes submitted before close or cancellation; there is no lossless-cancelable write promise and no general weak-memory proof.
ifaceInliningHeading	docs/interface.md	fq	**Pinned combinators are not inlined.**
ifaceInliningNoAttribute	docs/interface.md	fq	carry no `@[inline]` attribute
ifaceInliningEvaluated	docs/interface.md	fq	inlining them was evaluated with the paired recursive
ifaceInliningNotRetained	docs/interface.md	fq	and not retained because it increased instructions per step
ifaceInliningResidual	docs/interface.md	fq	the residual per-bind closure and allocation cost remains a documented limit with no promise.
ifaceInliningNoRepChange	docs/interface.md	fq	No compiled or CPS pinned-body representation change is taken
pconnLiftIOSectionHeading	docs/pinned-conn.md	fxq	## The direct `Pinned` synchronous IO lift (`PinnedConn.liftIO`)
pconnLiftIOLimit	docs/pinned-conn.md	fq	`PinnedConn.liftIO` is synchronous and inline on the owner lane: it performs no stop registration, `Task.Item`, fresh mutex or condition variable, commit or await, and a running action cannot be cancelled or preempted, so a blocking action stalls its owner carrier.
pconnRecvWithPinnedHeading	docs/pinned-conn.md	fxq	## The direct, controlled pinned receive (`PinnedConn.recvWithPinned`)
pconnRecvWithPinnedLimit	docs/pinned-conn.md	fq	**Limit:** withdrawing this operation's Lean registration makes its completion inert and retires any timer or stall slot, but a native libuv read request already accepted by a loop cannot be recalled; a later native completion is consumed into a discarded outcome. There is no lossless-cancelable receive promise and no general weak-memory proof.
pconnDirectSendsHeading	docs/pinned-conn.md	fxq	## The direct pinned sends (`PinnedConn.sendOnDeliverRoute`, `PinnedConn.sendAllOnDeliverRoute`)
pconnDirectSendsLimit	docs/pinned-conn.md	fq	**Limits:** withdrawing the Lean registration cannot recall a native libuv write request or eager prefix already accepted by a loop; an eager attempt borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive bytes submitted before close or cancellation; there is no lossless-cancelable write promise and no general weak-memory proof. A write failure on the eager path reports `.error (.io ...)` with the same carrier voice and close/connection-mark cleanup as the existing write path.
pconnDirectSendsBullet	docs/pinned-conn.md	fq	Withdrawing the Lean write registration makes completion inert, but an accepted native libuv write or eager prefix cannot be recalled; the eager path borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive bytes submitted before close or cancellation; there is no lossless-cancelable write promise and no general weak-memory proof.
pconnRetainedRecvWithLimit	docs/pinned-conn.md	fq	`PinnedConn.recvWith?` makes one read per call with no hidden retry or accumulation; withdrawing its Lean registration retires its timer or stall slot and makes completion inert, but cannot recall an already accepted native read, whose later completion is consumed into a discarded outcome.
pconnRetainedRecvAsyncLimit	docs/pinned-conn.md	fq	`PinnedConn.recvAsync` makes one read per call with no hidden retry or accumulation and arms no timer; withdrawing its Lean registration detaches its cancellation observer and makes completion inert, but cannot recall an already accepted native read, whose later completion is consumed into a discarded outcome.
pconnRetainedSendAsyncHeading	docs/pinned-conn.md	fxq	## The machine-awaitable pinned sends (PinnedConn.sendAsync, PinnedConn.sendAllAsync)
pconnRetainedSendAsyncLimit	docs/pinned-conn.md	fq	`PinnedConn.sendAsync` and `PinnedConn.sendAllAsync` write every byte or chunk in program order with no hidden coalescing, reordering, retry or resend; withdrawing the Lean write registration makes completion inert, but an accepted native libuv write cannot be recalled and a peer may still receive bytes submitted before close or cancellation.
asyncDirectOpsHeading	docs/async-guide.md	fq	**Direct pinned owner-lane operations.**
asyncDirectOpsLiftIO	docs/async-guide.md	fq	PinnedConn.liftIO {α : Type} (act : IO α) : Pinned α
asyncDirectOpsNoReg	docs/async-guide.md	fq	performs no stop registration, `Task.Item`, mutex, commit or await, and cannot cancel or preempt a running action
asyncDirectOpsRecv	docs/async-guide.md	fq	PinnedConn.recvWithPinned (pc : PinnedConn) (clock : Clock) (controls : PinnedRecvControls := {}) : Pinned (Except LeanIn.Net.Error (Option (Option ByteArray)))
asyncDirectOpsRecvDefault	docs/async-guide.md	fq	default controls take the lightweight path with no fresh mutex, condition variable, timer or stop observer and no timer arming
asyncDirectOpsSend	docs/async-guide.md	fq	PinnedConn.sendOnDeliverRoute (pc : PinnedConn) (data : ByteArray) : Pinned (Except LeanIn.Net.Error Unit)
asyncDirectOpsSendAll	docs/async-guide.md	fq	PinnedConn.sendAllOnDeliverRoute (pc : PinnedConn) (chunks : Array ByteArray) : Pinned (Except LeanIn.Net.Error Unit)
asyncDirectOpsLimit	docs/async-guide.md	fq	**Limits:** withdrawn Lean registrations make completion inert but cannot recall an accepted native libuv read, write or eager prefix; the eager path borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive submitted bytes before close or cancellation; `recvWithPinned` makes no lossless-cancelable receive promise, the direct sends make no lossless-cancelable write promise, and none makes a general weak-memory proof.
asyncInliningHeading	docs/async-guide.md	fq	**Pinned combinator inlining (evaluated, not retained).**
asyncInliningNoAttribute	docs/async-guide.md	fq	The `Pinned` helpers carry no `@[inline]` attribute
asyncInliningResidual	docs/async-guide.md	fq	The residual per-bind closure and allocation cost remains a documented limit with no promise
asyncRetainedLowering	docs/async-guide.md	fq	its lowering is pinned-only
asyncRetainedCloseText	docs/async-guide.md	fq	A refused registration settles the awaiting body once inline through its abort destination with the stable closed error
specDirectOpsHeading	docs/design/12-machine-spec.md	fq	**Direct pinned owner-lane primitives add no compiler form.**
specDirectOpsNoCompiler	docs/design/12-machine-spec.md	fq	they add no classifier-recognized name, `Awaitable` instance, generated declaration, compiler rewrite or `machine-direct` row, and the direct receive and send spellings use no `placeOn`, compiled machine or `awaitOp`
specDirectOpsRows	docs/design/12-machine-spec.md	fq	Their awaitability rows are `pinned` (not machine-awaitable).
specDirectOpsRecvLimit	docs/design/12-machine-spec.md	fq	the withdrawal/no-recall and no-lossless-cancelable-receive limits
specDirectOpsSendLimit	docs/design/12-machine-spec.md	fq	Its limits are the borrowed-call/kernel-copy and fallback-copy, no-recall of an accepted native write or prefix, the retained WH7 queued-copy decision for asynchronous queued writes, no lossless-cancelable write promise and no general weak-memory proof
specDirectOpsNoWeak	docs/design/12-machine-spec.md	fq	None adds a general weak-memory proof
specInliningHeading	docs/design/12-machine-spec.md	fq	Pinned combinator inlining status
specInliningEvaluated	docs/design/12-machine-spec.md	fq	evaluated and not retained
specInliningNoAttribute	docs/design/12-machine-spec.md	fq	The `Pinned` helpers carry no `@[inline]` attribute
specInliningResidual	docs/design/12-machine-spec.md	fq	The residual per-bind closure and allocation cost remains a documented limit with no promise
specRetainedControlledStatus	docs/design/12-machine-spec.md	fq	**Controlled pinned receive machine-op status.**
specRetainedPlainStatus	docs/design/12-machine-spec.md	fq	**Plain pinned receive machine-op status.**
perfP292Heading	docs/PERFORMANCE.md	fxq	## P292: pinned owner-lane measurement campaign (measured on `2119db6`, bases `260dfda` and `d90ca0e`)
perfP280BeforeP292	docs/PERFORMANCE.md	p280p292	top-level heading "## P280:" precedes top-level heading "## P292:"
perfP292BeforeA255	docs/PERFORMANCE.md	p292a255	top-level heading "## P292:" precedes top-level heading "## A255:"
perfCommit	docs/PERFORMANCE.md	p292	The measured code commit is `2119db604f0b520f0bc17d962f4838e32d46fd28` (`2119db6`).
perfBaseS1	docs/PERFORMANCE.md	p292	The S1/C2 base is `260dfda1988fcfa342b0ff178bab494389675663` (`260dfda`)
perfBaseS2	docs/PERFORMANCE.md	p292	S2/C4 base is `d90ca0e3f1e9e9a5de3e66c8f8b666367389c473` (`d90ca0e`).
perfDate	docs/PERFORMANCE.md	p292	measurements were taken on 2026-12-21 UTC
perfHost	docs/PERFORMANCE.md	p292	on shared host x86_64 Linux, 32 CPUs, valgrind 3.27.1
perfLoad	docs/PERFORMANCE.md	p292	Host load average ranges were S1
perfCleanArchive	docs/PERFORMANCE.md	p292	Clean base and head archives were extracted with `git archive`
perfCommandShape	docs/PERFORMANCE.md	p292	Command shape per pair
perfCommandChunk	docs/PERFORMANCE.md	p292	Command chunk per pair
perfCallgrind	docs/PERFORMANCE.md	p292	valgrind --tool=callgrind --quiet --callgrind-out-file=
perfPaired	docs/PERFORMANCE.md	p292	the paired measurement observed an increase
perfAlternating	docs/PERFORMANCE.md	p292	alternating base/head direct runs at N=10000 in one host chunk
perfOrdered	docs/PERFORMANCE.md	p292	N=0/N=10000 runs in the ordered sequence below; the wall measurement was five
perfReversed	docs/PERFORMANCE.md	p292	reversed order
perfSlopes	docs/PERFORMANCE.md	p292	Raw callgrind totals and slopes
perfPairedSlopes	docs/PERFORMANCE.md	p292	Default paired slopes:
perfProgramTotalsSlopes	docs/PERFORMANCE.md	p292	Raw `PROGRAM TOTALS` Ir and slopes
perfS1Decision	docs/PERFORMANCE.md	p292	**Decision (reject; removed):**
perfS2Decision	docs/PERFORMANCE.md	p292	**Decision (keep):** the no-controls fast path
perfS3Decision	docs/PERFORMANCE.md	p292	**Decision (reject as an Ir improvement; inconclusive):**
perfS4Decision	docs/PERFORMANCE.md	p292	**Decision (keep):** keep the unpublished owner-lane cell
perfSliceLimits	docs/PERFORMANCE.md	p292count	- **Limits:** shared-host load
perfCommonLimitsHeading	docs/PERFORMANCE.md	p292	### P292.6 Common limits
perfCommonSharedHost	docs/PERFORMANCE.md	p292	- **Shared host and load:** all measurements ran on a shared host
perfCommonInstrument	docs/PERFORMANCE.md	p292	- **Instrument:** callgrind serializes execution and models no cache hierarchy;
perfCommonPinnedNoWeak	docs/PERFORMANCE.md	p292	- **Pinned send and receive limits:** no general weak-memory proof is taken
perfCommonPinnedNoLossless	docs/PERFORMANCE.md	p292	lossless-cancelable receive or write promise is made because a native request
perfCommonPinnedNativeCopy	docs/PERFORMANCE.md	p292	already accepted by libuv cannot be recalled; the native shim owns a copy of
perfCommonPinnedPeer	docs/PERFORMANCE.md	p292	bytes submitted before close or cancellation.
perfCommonCellLimits	docs/PERFORMANCE.md	p292	- **Owner-lane cell limits:** `OwnerLaneCell` is owner-thread-only with no
perfCommonPairedThreshold	docs/PERFORMANCE.md	p292	wall samples are paired in one host chunk only. No threshold, ratio or
perfNoThresholdS1	docs/PERFORMANCE.md	p292	or ratio claim is asserted beyond the observed paired samples.
perfNoThresholdS2	docs/PERFORMANCE.md	p292	No threshold asserted.
perfNoThresholdS3	docs/PERFORMANCE.md	p292	threshold or ratio asserted.
perfNoThresholdS4	docs/PERFORMANCE.md	p292	No threshold or
perfNoThresholdCommon	docs/PERFORMANCE.md	p292	No threshold, ratio or
agentsLaneEntry	AGENTS.md	fq	The pinned owner-lane primitive contract is `tests/pinned-owner-lane-contract.md` with `tests/pinned-owner-lane-contract.sh`
agentsCellEntry	AGENTS.md	fq	The owner-lane mutable-cell contract is `tests/pinned-owner-cell-contract.md` with `tests/pinned-owner-cell-contract.sh`
perfA255BeforeSec21	docs/PERFORMANCE.md	a255sec21	top-level heading "## A255:" precedes the exact top-level heading "## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)"
perfSec22Last	docs/PERFORMANCE.md	sec22last	the exact top-level heading "## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)" is the last top-level "## " heading
OWN8_FIELDS_EOF

    [ "${own8_record##*|}" = "done=1" ] ||
      own8_assertion_failed "done=1 is not set" "record: [$own8_record]"
    printf '%s\n' "$own8_record"
    exit 0
  }

  own8_main "$@"
  exit 0
fi

if [ "$scenario" = "OWN11" ]; then
  own11_setup_error() {
    printf 'pinned-owner-lane-contract: SETUP ERROR: %s\n' "$1" >&2
    shift
    for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
    exit 2
  }

  own11_assertion_failed() {
    printf 'pinned-owner-lane-contract: OWN11 assertion failed: %s\n' "$1" >&2
    shift
    for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
    exit 1
  }

  readonly OWN11_P295_HEADING='## P295: owner-lane eager pinned send fast path (measured on 02a6d90 against 494592a)'
  readonly OWN11_P297_HEADING='## P297: owner-lane eager pinned receive fast path (measured on 2ecbab4 against 1141cf43)'
  readonly OWN11_P300_HEADING='## P300: owner-lane no-controls eager receive/settlement fast path (measured on df0a20b against f9f2456)'
  readonly OWN11_P302_HEADING='## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)'
  readonly OWN11_P300_RUNTIME_COMMIT='df0a20b826bbed3242a86c0f5bbd783fe651447f'
  readonly OWN11_P300_BASE_COMMIT='f9f2456d9c563628c08cf2b2bd275c703e232d55'
  readonly OWN11_P300_HEADER='P300-CALGRIND|schema=1|runtimeCommit=df0a20b826bbed3242a86c0f5bbd783fe651447f|baseCommit=f9f2456d9c563628c08cf2b2bd275c703e232d55|date=2026-12-22|host=guanyin|kernel=Linux 6.18.68|cpu=AMD Ryzen 9 7950X3D 16-Core Processor|cpus=32|baseLoadBefore=3.24/3.48/3.34|baseLoadAfter=3.45/3.31/3.29|headLoadBefore=3.45/3.31/3.29|headLoadAfter=3.15/3.19/3.24|noWallTimeClaim=1|noThresholdRatio=1|done=1'
  readonly OWN11_SEC21='## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)'
  readonly OWN11_SEC22='## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)'

  readonly -a OWN11_KEYS=(
    ctlIfaceDirectSendsHeading ctlPconnDirectSendsHeading ctlAsyncDirectOpsHeading ctlSpecDirectOpsHeading
    ctlPerfP280Heading ctlPerfP292Heading ctlPerfA255Heading ctlAgentsLaneEntry ctlReadmeOwnerLaneCommand
    ctlNetSendDefs
    ifaceEagerHeading ifaceEagerGate ifaceEagerNoPerSend ifaceEagerBorrowFallbackLimit ifaceEagerOwnRefs
    ifaceStaleAbsent
    pconnEagerHeading pconnEagerGate pconnEagerNoPerSend pconnEagerBorrowFallbackBullet
    pconnEagerBorrowFallbackLimit pconnEagerFailureVoice pconnStaleAbsent
    pconnRecvEagerHeading pconnRecvEagerPath pconnRecvEagerFallback pconnRecvEagerRemaining pconnRecvEagerH1P
    pconnRecvEagerLimit pconnRecvEagerNoApiChange
    asyncEagerHeading asyncEagerGate asyncEagerNoPerSend asyncEagerBorrowFallbackLimit asyncEagerOwnRefs
    asyncStaleAbsent
    specEagerHeading specEagerGate specEagerNoPerSend specEagerLimits specEagerOwnRefs specStaleAbsent
    design06EagerHeading design06EagerGate design06EagerNoPerSend design06EagerBorrowFallbackLimit
    agentsOwnRange agentsOwn11Detector agentsEagerSummary agentsOwn9Pin agentsOwn10Pin agentsOwn11Pin
    agentsOwn12Pin agentsRecvEagerSummary
    readmeOwnRange readmeEagerSummary readmeRecvEagerSummary readmeIndexOwnRange readmeIndexEagerSummary
    readmeIndexRecvEagerSummary
    netSendLimitBorrowed netSendAllLimitBorrowed netEagerNoPerSend netFallbackWh7 netNoZeroCopyAsyncBorrow
    netStaleAbsent netLineCount
    perfP295Heading perfP295HeadingUnique perfP295Order perfNumberedOrder perfA255BeforeSec21 perfSec22Last
    perfP295MeasuredCommit perfP295BaseCommit perfP295Provenance perfP295Slopes perfP295Symbols
    perfP295FallbackControl perfP295WallInconclusive perfP295DecisionKeep perfP295P292Historical
    perfP295CommentOnlyProof perfP295NoThreshold perfP295Limits perfP292Retained
    perfP297Heading perfP297HeadingUnique perfP297Order
    perfP297MeasuredCommit perfP297BaseCommit perfP297Provenance perfP297Slopes perfP297Symbols
    perfP297BaseRed perfP297Probes perfP297RemainingLocks perfP297H1PResiduals perfP297Metered
    perfP297NoLossless perfP297DecisionKeep perfP297NoThreshold perfP297Limits
    perfP300Heading perfP300HeadingUnique perfP300Order
    perfP300MeasuredCommit perfP300BaseCommit perfP300Provenance perfP300Slopes perfP300Limits
    perfP300Supersession perfP300RecordHeader perfP300RecordSchema
    campaignP300Heading campaignP300Provenance campaignP300Commands campaignP300LimitsSupersession
    ifaceRecvEager ifaceRecvInternal interfaceSocketOwnershipP300
    asyncRecvInternal asyncRecvEager
    design04RecvEager design06RecvEager
    specRecvWithRowEager specRecvAsyncRowEager specRecvStatusEager
    decisionsP300Note agentsP300Record readmeP300Summary
    perfP302Heading perfP302HeadingUnique perfP302Order perfP302MeasuredCommit perfP302BaseCommit
    perfP302Provenance perfP302Slopes perfP302Limits perfP302Decision
    ifaceP302Heading ifaceP302Send ifaceP302Recv ifaceP302Occupied ifaceP302Limits
    pconnP302Heading pconnP302Mutex asyncP302Heading asyncP302Limits
    transportP302Heading transportP302Limits design06P302Heading design13P302Heading
    decisionsP302Note readmeP302Summary agentsP302Record
  )

  own11_tmp=""

  own11_require_file() {
    [ -f "$1" ] || own11_setup_error "required documentation file is absent: $1"
  }

  own11_load_record() {
    local file="$1" case_id="$2"
    local -a lines=() tokens=()
    local line i key tok val
    [ -f "$file" ] || own11_setup_error "stdout capture is absent: $file"
    mapfile -t lines <"$file" || own11_setup_error "cannot read stdout capture: $file"
    [ "${#lines[@]}" -eq 1 ] ||
      own11_setup_error "expected exactly one stdout line, found ${#lines[@]}" \
        "$(head -n 5 "$file" 2>/dev/null)"
    line="${lines[0]}"
    [ -n "$line" ] || own11_setup_error "record line is empty"
    case "$line" in
      '|'* | *'|' | *'||'*) own11_setup_error "record has an empty member" "record=[$line]" ;;
    esac
    IFS='|' read -r -a tokens <<<"$line"
    [ "${tokens[0]:-}" = "record:pinnedOwnerLane" ] ||
      own11_setup_error "record does not begin with record:pinnedOwnerLane" "record=[$line]"
    [ "${tokens[1]:-}" = "case=$case_id" ] ||
      own11_setup_error "record does not carry case=$case_id" "record=[$line]"
    [ "${#tokens[@]}" -eq "$((2 + ${#OWN11_KEYS[@]} + 1))" ] ||
      own11_setup_error "record has ${#tokens[@]} members, expected $((2 + ${#OWN11_KEYS[@]} + 1))" \
        "record=[$line]"
    [ "${tokens[${#tokens[@]}-1]:-}" = "done=1" ] ||
      own11_setup_error "record does not end with done=1" "record=[$line]"
    for i in "${!OWN11_KEYS[@]}"; do
      key="${OWN11_KEYS[$i]}"
      tok="${tokens[$((i + 2))]}"
      case "$tok" in
        "$key="*) val="${tok#"$key="}" ;;
        *) own11_setup_error "record member $((i + 2)) is not a $key field" "record=[$line]" ;;
      esac
      case "$val" in
        0 | 1) ;;
        *) own11_setup_error "record field '$key' is '$val', not 0 or 1" "record=[$line]" ;;
      esac
    done
    own11_record="$line"
  }

  own11_record_loader_selftest() {
    local dir="$own11_tmp/selftest-loader" valid key
    mkdir -p "$dir" || own11_setup_error "cannot create the OWN11 record-loader self-test directory"
    valid='record:pinnedOwnerLane|case=OWN11'
    for key in "${OWN11_KEYS[@]}"; do valid="$valid|$key=1"; done
    valid="$valid|done=1"

    own11_selftest_case() {
      local file="$1" desc="$2" expect="$3" rc
      ( own11_load_record "$file" OWN11 ) >/dev/null 2>&1
      rc=$?
      if [ "$expect" = "reject" ]; then
        [ "$rc" -eq 2 ] ||
          own11_setup_error "record-loader self-test: $desc was not rejected with exit 2 (got $rc)"
      else
        [ "$rc" -eq 0 ] ||
          own11_setup_error "record-loader self-test: $desc was rejected with exit $rc"
      fi
    }

    printf '%s\n' "$valid" >"$dir/valid"
    own11_selftest_case "$dir/valid" "a well-formed record" accept
    own11_selftest_case "$dir/absent_record" "a missing record file" reject
    : >"$dir/empty_record"
    own11_selftest_case "$dir/empty_record" "an empty record file" reject
    printf '%s\n%s\n' "$valid" "$valid" >"$dir/repeated_record"
    own11_selftest_case "$dir/repeated_record" "a repeated record" reject
    printf '%s\nextra\n' "$valid" >"$dir/extra_line"
    own11_selftest_case "$dir/extra_line" "an extra stdout line" reject
    printf '%s\n' "${valid/record:pinnedOwnerLane/record:pinnedOwnerLaneX}" >"$dir/wrong_prefix"
    own11_selftest_case "$dir/wrong_prefix" "a wrong record prefix" reject
    printf '%s\n' "${valid/case=OWN11/case=OWN10}" >"$dir/wrong_case"
    own11_selftest_case "$dir/wrong_case" "a wrong case id" reject
    printf '%s\n' "${valid/|ctlIfaceDirectSendsHeading=1/}" >"$dir/missing_key"
    own11_selftest_case "$dir/missing_key" "a missing key" reject
    printf '%s\n' "${valid/|ctlIfaceDirectSendsHeading=1/|ctlIfaceDirectSendsHeading=1|ctlIfaceDirectSendsHeading=1}" \
      >"$dir/repeated_key"
    own11_selftest_case "$dir/repeated_key" "a repeated key" reject
    printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/extra_key"
    own11_selftest_case "$dir/extra_key" "an extra key" reject
    printf '%s\n' "${valid/|ctlIfaceDirectSendsHeading=1|ctlPconnDirectSendsHeading=1/|ctlPconnDirectSendsHeading=1|ctlIfaceDirectSendsHeading=1}" \
      >"$dir/out_of_order"
    own11_selftest_case "$dir/out_of_order" "keys out of order" reject
    printf '%s\n' "${valid/|ctlIfaceDirectSendsHeading=1/|ctlIfaceDirectSendsHeading=1|}" >"$dir/empty_member"
    own11_selftest_case "$dir/empty_member" "an empty member" reject
    printf '%s\n' "${valid/|ctlIfaceDirectSendsHeading=1/|ctlIfaceDirectSendsHeading=2}" >"$dir/non_bit_2"
    own11_selftest_case "$dir/non_bit_2" "a non-bit value 2" reject
    printf '%s\n' "${valid/|ctlIfaceDirectSendsHeading=1/|ctlIfaceDirectSendsHeading=yes}" >"$dir/non_bit_yes"
    own11_selftest_case "$dir/non_bit_yes" "a non-bit value yes" reject
    printf '%s\n' "${valid/|ctlIfaceDirectSendsHeading=1/|ctlIfaceDirectSendsHeading=}" >"$dir/empty_value"
    own11_selftest_case "$dir/empty_value" "an empty field value" reject
    printf '%s\n' "${valid/|done=1/|done=0}" >"$dir/wrong_done"
    own11_selftest_case "$dir/wrong_done" "done=0" reject
    printf '%s\n' "${valid/|done=1/}" >"$dir/missing_done"
    own11_selftest_case "$dir/missing_done" "a missing done member" reject
  }

  own11_match_literal() {
    local file="$1" literal="$2"
    if grep -Fq -- "$literal" "$file"; then return 0; fi
    OWN11_LIT="$literal" awk '
      function norm(s) {
        gsub(/[ \t]*\n[ \t]*/, " ", s)
        gsub(/[ \t]+/, " ", s)
        return s
      }
      BEGIN { RS = ""; found = 0; lit = ENVIRON["OWN11_LIT"] }
      index(norm($0), lit) > 0 { found = 1; exit }
      END { exit found ? 0 : 1 }
    ' "$file"
  }

  own11_check_perf_order() {
    local file="$1"
    awk -v sec21str="$OWN11_SEC21" -v sec22str="$OWN11_SEC22" '
      BEGIN {
        fence = 0; n = 0; p280 = 0; p292 = 0; o290 = 0; p295 = 0; p295n = 0
        p297 = 0; p297n = 0; p300 = 0; p300n = 0; p302 = 0; p302n = 0
        a255 = 0; sec21 = 0; sec22 = 0; last = ""
      }
      /^```/ { fence = !fence; next }
      fence { next }
      /^## / {
        n++
        if (substr($0, 1, 8) == "## P280:") p280 = n
        if (substr($0, 1, 8) == "## P292:") p292 = n
        if (substr($0, 1, 8) == "## O290:") o290 = n
        if (substr($0, 1, 8) == "## P295:") { p295 = n; p295n++ }
        if (substr($0, 1, 8) == "## P297:") { p297 = n; p297n++ }
        if (substr($0, 1, 8) == "## P300:") { p300 = n; p300n++ }
        if (substr($0, 1, 8) == "## P302:") { p302 = n; p302n++ }
        if (substr($0, 1, 8) == "## A255:") a255 = n
        if ($0 == sec21str) sec21 = n
        if ($0 == sec22str) sec22 = n
        last = $0
      }
      END {
        ok = (p280 > 0 && p292 > 0 && o290 > 0 && p295 > 0 && p297 > 0 && p300 > 0 && p302 > 0 && a255 > 0 && sec21 > 0 && sec22 > 0)
        ok = ok && p280 < p292 && p292 < o290 && o290 < p295 && p295 < p297 && p297 < p300 && p300 < p302 && p302 < a255 && a255 < sec21 && sec21 < sec22
        ok = ok && p295n == 1 && p297n == 1 && p300n == 1 && p302n == 1 && last == sec22str
        exit ok ? 0 : 1
      }
    ' "$file"
  }

  own11_check_numbered_order() {
    local file="$1"
    awk '
      BEGIN { fence = 0; count = 0; want = 1; ok = 1 }
      /^```/ { fence = !fence; next }
      fence { next }
      /^## [0-9]+\./ {
        line = $0
        sub(/^## /, "", line)
        num = line
        sub(/\..*$/, "", num)
        count++
        if (num + 0 != want) ok = 0
        want++
      }
      END { exit (ok && count == 22 && want == 23) ? 0 : 1 }
    ' "$file"
  }

  own11_check_a255sec21() {
    local file="$1"
    awk -v sec21str="$OWN11_SEC21" '
      BEGIN { fence = 0; n = 0; a255 = 0; sec21 = 0 }
      /^```/ { fence = !fence; next }
      fence { next }
      /^## / {
        n++
        if (substr($0, 1, 8) == "## A255:") a255 = n
        if ($0 == sec21str) sec21 = n
      }
      END { exit (a255 > 0 && sec21 > 0 && a255 < sec21) ? 0 : 1 }
    ' "$file"
  }

  own11_check_sec22last() {
    local file="$1"
    awk -v sec22str="$OWN11_SEC22" '
      BEGIN { fence = 0; last = "" }
      /^```/ { fence = !fence; next }
      fence { next }
      /^## / { last = $0 }
      END { exit (last == sec22str) ? 0 : 1 }
    ' "$file"
  }

  own11_check_p300_record() {
    local file="$1"
    awk -v rcommit="$OWN11_P300_RUNTIME_COMMIT" -v bcommit="$OWN11_P300_BASE_COMMIT" -v header="$OWN11_P300_HEADER" '
      BEGIN {
        header_n = 0; runs = 0; syms = 0; deltas = 0; combos = 0; bad = 0
      }
      function fail() { bad = 1 }
      function is_eager(m) {
        return m == "recv-fast" || m == "recv-q-fast" || m == "recv-with-fast" ||
          m == "recv-with-query-fast" || m == "recv-async-fast" ||
          m == "recv-compiled-with-fast" || m == "recv-compiled-async-fast"
      }
      function side_ok(side, commit) {
        if (side == "base") return commit == "commit=" bcommit
        if (side == "head") return commit == "commit=" rcommit
        return 0
      }
      {
        line = $0
        if (substr(line, 1, 13) == "P300-CALGRIND") {
          header_n++
          if (line != header) fail()
          next
        }
        if (substr(line, 1, 9) == "P300-RUN|") {
          runs++
          nf = split(line, f, "|")
          if (nf != 13) { fail(); next }
          if (f[1] != "P300-RUN" || f[7] != "record=pinnedSendMeasure" ||
              f[11] != "done=1" || f[13] != "done=1") { fail(); next }
          if (substr(f[2], 1, 5) != "side=" || substr(f[3], 1, 7) != "commit=" ||
              substr(f[4], 1, 5) != "mode=" || substr(f[5], 1, 2) != "n=" ||
              substr(f[6], 1, 5) != "sent=" || substr(f[8], 1, 2) != "n=" ||
              substr(f[9], 1, 5) != "mode=" || substr(f[10], 1, 5) != "sent=" ||
              substr(f[12], 1, 8) != "totalIr=") { fail(); next }
          side = substr(f[2], 6)
          commit = f[3]
          mode = substr(f[4], 6)
          nn = substr(f[5], 3)
          sent = substr(f[6], 6)
          if (!side_ok(side, commit)) { fail(); next }
          if (substr(f[8], 3) != nn || substr(f[9], 6) != mode || substr(f[10], 6) != sent) { fail(); next }
          if (f[12] !~ /^totalIr=[0-9]+$/) { fail(); next }
          if (is_eager(mode)) {
            if (!(nn == "0" || nn == "1" || nn == "1000") || sent != nn) { fail(); next }
          } else if (mode == "recv-fallback") {
            if (!(nn == "0" || nn == "1") || sent != "0") { fail(); next }
          } else { fail(); next }
          key = side "|" mode "|" nn
          if (seen[key]++) fail(); else combos++
          next
        }
        if (substr(line, 1, 12) == "P300-SYMBOL|") {
          syms++
          nf = split(line, f, "|")
          if (nf != 9) { fail(); next }
          if (f[1] != "P300-SYMBOL" || substr(f[2], 1, 5) != "side=" ||
              substr(f[3], 1, 7) != "commit=" || substr(f[4], 1, 5) != "mode=" ||
              substr(f[5], 1, 2) != "n=" || substr(f[6], 1, 7) != "symbol=" ||
              substr(f[7], 1, 6) != "calls=" || substr(f[8], 1, 3) != "Ir=" ||
              f[9] != "done=1") { fail(); next }
          if (!side_ok(substr(f[2], 6), f[3])) { fail(); next }
          if (!is_eager(substr(f[4], 6)) && substr(f[4], 6) != "recv-fallback") { fail(); next }
          if (f[5] !~ /^n=[0-9]+$/ || length(f[6]) <= 7 || f[7] !~ /^calls=[0-9]+$/ ||
              f[8] !~ /^Ir=[0-9]+$/) { fail(); next }
          next
        }
        if (substr(line, 1, 11) == "P300-DELTA|") {
          deltas++
          nf = split(line, f, "|")
          if (nf != 9) { fail(); next }
          if (f[1] != "P300-DELTA" || substr(f[2], 1, 5) != "side=" ||
              substr(f[3], 1, 5) != "mode=" || substr(f[4], 1, 7) != "symbol=" ||
              f[5] != "fromN=0" || (f[6] != "toN=1" && f[6] != "toN=1000") ||
              f[7] !~ /^callsDelta=-?[0-9]+$/ || f[8] != "unit=calls" ||
              f[9] != "done=1") { fail(); next }
          if (substr(f[2], 6) != "base" && substr(f[2], 6) != "head") { fail(); next }
          if (!is_eager(substr(f[3], 6)) && substr(f[3], 6) != "recv-fallback") { fail(); next }
          if (length(f[4]) <= 7) { fail(); next }
          next
        }
        fail()
      }
      END {
        ok = !bad && header_n == 1 && runs == 46 && combos == 46 && syms > 0 && deltas > 0
        exit ok ? 0 : 1
      }
    ' "$file"
  }

  own11_check_field() {
    local file="$1" mode="$2" literal="$3" extra="${4:-}"
    case "$mode" in
      fq) own11_match_literal "$file" "$literal" ;;
      fxq) grep -Fxq -- "$literal" "$file" ;;
      absent_control)
        if own11_match_literal "$file" "$literal"; then
          return 1
        fi
        own11_match_literal "$file" "$extra"
        ;;
      count1)
        OWN11_LIT="$literal" awk '
          BEGIN { n = 0 }
          index($0, ENVIRON["OWN11_LIT"]) > 0 { n++ }
          END { exit (n == 1) ? 0 : 1 }
        ' "$file"
        ;;
      linecount)
        awk -v want="$literal" 'END { exit (NR == want) ? 0 : 1 }' "$file"
        ;;
      perforder) own11_check_perf_order "$file" ;;
      numbered) own11_check_numbered_order "$file" ;;
      a255sec21) own11_check_a255sec21 "$file" ;;
      sec22last) own11_check_sec22last "$file" ;;
      p300record) own11_check_p300_record "$file" ;;
      *) own11_setup_error "unknown OWN11 detector mode: $mode" ;;
    esac
  }

  own11_expect_rc() {
    local desc="$1" want="$2" got="$3"
    [ "$got" -eq "$want" ] ||
      own11_setup_error "OWN11 self-control failed: $desc (expected exit $want, got $got)"
  }

  own11_swap_lines() {
    local in="$1" out="$2" a="$3" b="$4"
    awk -v a="$a" -v b="$b" '
      { lines[NR] = $0; if ($0 == a) aidx = NR; if ($0 == b) bidx = NR }
      END {
        for (i = 1; i <= NR; i++) {
          if (i == aidx) print lines[bidx]
          else if (i == bidx) print lines[aidx]
          else print lines[i]
        }
      }
    ' "$in" >"$out"
  }

  own11_detector_selftest() {
    local dir="$own11_tmp/selftest-detectors" perf lc rc
    mkdir -p "$dir" || own11_setup_error "cannot create the OWN11 detector self-control directory"

    perf="$dir/perf_valid"
    {
      local i
      for i in $(seq 1 20); do printf '## %d. synthetic heading\n' "$i"; done
      printf '%s\n' '## P280: synthetic heading'
      printf '%s\n' '## P292: synthetic heading'
      printf '%s\n' '## O290: synthetic heading'
      printf '%s\n' "$OWN11_P295_HEADING"
      printf '%s\n' "$OWN11_P297_HEADING"
      printf '%s\n' "$OWN11_P300_HEADING"
      printf '%s\n' "$OWN11_P302_HEADING"
      printf '%s\n' '## A255: synthetic heading'
      printf '%s\n' "$OWN11_SEC21"
      printf '%s\n' "$OWN11_SEC22"
    } >"$perf" || own11_setup_error "cannot write the synthetic PERFORMANCE control"

    own11_perf_ok() {
      own11_check_field "$1" perforder "ordering P280<P292<O290<P295<P297<P300<P302<A255<sec21<sec22" &&
        own11_check_field "$1" numbered "numbered headings 1..22 in order" &&
        own11_check_field "$1" a255sec21 "A255 before exact §21" &&
        own11_check_field "$1" sec22last "exact §22 is last top-level heading" &&
        own11_check_field "$1" count1 "$OWN11_P295_HEADING" &&
        own11_check_field "$1" count1 "$OWN11_P297_HEADING" &&
        own11_check_field "$1" count1 "$OWN11_P300_HEADING" &&
        own11_check_field "$1" count1 "$OWN11_P302_HEADING"
    }

    own11_perf_ok "$perf"
    own11_expect_rc "valid synthetic PERFORMANCE accepted" 0 "$?"

    awk -v p="$OWN11_P295_HEADING" -v a='## A255: synthetic heading' '
      { lines[NR] = $0; if ($0 == p) pidx = NR; if ($0 == a) aidx = NR }
      END {
        for (i = 1; i <= NR; i++) {
          if (i == pidx) { print lines[aidx]; print lines[pidx] }
          else if (i == aidx) continue
          else print lines[i]
        }
      }' "$perf" >"$dir/perf_p295_after_a255" ||
      own11_setup_error "cannot write the P295-after-A255 mutation"
    own11_perf_ok "$dir/perf_p295_after_a255"
    own11_expect_rc "P295 after A255 mutation rejected" 1 "$?"

    awk -v p="$OWN11_P297_HEADING" -v a='## A255: synthetic heading' '
      { lines[NR] = $0; if ($0 == p) pidx = NR; if ($0 == a) aidx = NR }
      END {
        for (i = 1; i <= NR; i++) {
          if (i == pidx) { print lines[aidx]; print lines[pidx] }
          else if (i == aidx) continue
          else print lines[i]
        }
      }' "$perf" >"$dir/perf_p297_after_a255" ||
      own11_setup_error "cannot write the P297-after-A255 mutation"
    own11_perf_ok "$dir/perf_p297_after_a255"
    own11_expect_rc "P297 after A255 mutation rejected" 1 "$?"

    awk -v p="$OWN11_P300_HEADING" -v a='## A255: synthetic heading' '
      { lines[NR] = $0; if ($0 == p) pidx = NR; if ($0 == a) aidx = NR }
      END {
        for (i = 1; i <= NR; i++) {
          if (i == pidx) { print lines[aidx]; print lines[pidx] }
          else if (i == aidx) continue
          else print lines[i]
        }
      }' "$perf" >"$dir/perf_p300_after_a255" ||
      own11_setup_error "cannot write the P300-after-A255 mutation"
    own11_perf_ok "$dir/perf_p300_after_a255"
    own11_expect_rc "P300 after A255 mutation rejected" 1 "$?"

    awk -v p="$OWN11_P302_HEADING" -v a='## A255: synthetic heading' '
      { lines[NR] = $0; if ($0 == p) pidx = NR; if ($0 == a) aidx = NR }
      END {
        for (i = 1; i <= NR; i++) {
          if (i == pidx) { print lines[aidx]; print lines[pidx] }
          else if (i == aidx) continue
          else print lines[i]
        }
      }' "$perf" >"$dir/perf_p302_after_a255" ||
      own11_setup_error "cannot write the P302-after-A255 mutation"
    own11_perf_ok "$dir/perf_p302_after_a255"
    own11_expect_rc "P302 after A255 mutation rejected" 1 "$?"

    own11_swap_lines "$perf" "$dir/perf_a255_after_sec21" '## A255: synthetic heading' "$OWN11_SEC21"
    own11_perf_ok "$dir/perf_a255_after_sec21"
    own11_expect_rc "A255 after §21 mutation rejected" 1 "$?"

    own11_swap_lines "$perf" "$dir/perf_sec22_before_sec21" "$OWN11_SEC22" "$OWN11_SEC21"
    own11_perf_ok "$dir/perf_sec22_before_sec21"
    own11_expect_rc "§22 before §21 mutation rejected" 1 "$?"

    cp "$perf" "$dir/perf_extra_after_sec22"
    printf '## Extra heading\n' >>"$dir/perf_extra_after_sec22"
    own11_perf_ok "$dir/perf_extra_after_sec22"
    own11_expect_rc "extra heading after §22 mutation rejected" 1 "$?"

    awk -v p="$OWN11_P295_HEADING" '{ print; if ($0 == p) print }' "$perf" \
      >"$dir/perf_duplicate_p295" ||
      own11_setup_error "cannot write the duplicate-P295 mutation"
    own11_perf_ok "$dir/perf_duplicate_p295"
    own11_expect_rc "duplicate P295 mutation rejected" 1 "$?"

    awk -v p="$OWN11_P297_HEADING" '{ print; if ($0 == p) print }' "$perf" \
      >"$dir/perf_duplicate_p297" ||
      own11_setup_error "cannot write the duplicate-P297 mutation"
    own11_perf_ok "$dir/perf_duplicate_p297"
    own11_expect_rc "duplicate P297 mutation rejected" 1 "$?"

    awk -v p="$OWN11_P300_HEADING" '{ print; if ($0 == p) print }' "$perf" \
      >"$dir/perf_duplicate_p300" ||
      own11_setup_error "cannot write the duplicate-P300 mutation"
    own11_perf_ok "$dir/perf_duplicate_p300"
    own11_expect_rc "duplicate P300 mutation rejected" 1 "$?"

    awk -v p="$OWN11_P302_HEADING" '{ print; if ($0 == p) print }' "$perf" \
      >"$dir/perf_duplicate_p302" ||
      own11_setup_error "cannot write the duplicate-P302 mutation"
    own11_perf_ok "$dir/perf_duplicate_p302"
    own11_expect_rc "duplicate P302 mutation rejected" 1 "$?"

    own11_swap_lines "$perf" "$dir/perf_wrong_numbered" \
      '## 1. synthetic heading' '## 2. synthetic heading'
    own11_perf_ok "$dir/perf_wrong_numbered"
    own11_expect_rc "wrong numbered-heading order mutation rejected" 1 "$?"

    local lit="$dir/literals"
    printf 'alpha phrase\nbeta phrase\n' >"$lit"
    own11_match_literal "$lit" 'alpha phrase'
    own11_expect_rc "literal checker accepts first required phrase" 0 "$?"
    own11_match_literal "$lit" 'beta phrase'
    own11_expect_rc "literal checker accepts second required phrase" 0 "$?"
    printf 'alpha phrase\n' >"$lit"
    own11_match_literal "$lit" 'beta phrase'
    own11_expect_rc "literal checker rejects a removed phrase" 1 "$?"

    local stale="$dir/stale"
    printf 'control phrase present\n' >"$stale"
    own11_check_field "$stale" absent_control 'old stale phrase' 'control phrase present'
    own11_expect_rc "stale-absence control accepts absent stale phrase" 0 "$?"
    printf 'old stale phrase\ncontrol phrase present\n' >"$stale"
    own11_check_field "$stale" absent_control 'old stale phrase' 'control phrase present'
    own11_expect_rc "stale-absence control rejects a present stale phrase" 1 "$?"

    lc="$dir/lines10042"
    awk 'BEGIN { for (i = 1; i <= 10042; i++) print i }' >"$lc"
    own11_check_field "$lc" linecount 10042
    own11_expect_rc "line-count control accepts 10042 lines" 0 "$?"
    awk 'BEGIN { for (i = 1; i <= 10041; i++) print i }' >"$dir/lines10041"
    own11_check_field "$dir/lines10041" linecount 10042
    own11_expect_rc "line-count control rejects 10041 lines" 1 "$?"

    local netctl="$dir/netctl"
    printf 'def sendOnDeliverRoute\n' >"$netctl"
    own11_check_field "$netctl" absent_control \
      'no native zero-copy or borrowed-writev malloc avoidance in this change' \
      'def sendOnDeliverRoute'
    own11_expect_rc "Net.lean stale-absence control accepts the clean file" 0 "$?"
    printf 'def sendOnDeliverRoute\nno native zero-copy or borrowed-writev malloc avoidance in this change\n' \
      >"$netctl"
    own11_check_field "$netctl" absent_control \
      'no native zero-copy or borrowed-writev malloc avoidance in this change' \
      'def sendOnDeliverRoute'
    own11_expect_rc "Net.lean stale-absence control finds an injected old phrase" 1 "$?"

    local p300rec="$dir/p300rec" p300mode i
    {
      printf '%s\n' "$OWN11_P300_HEADER"
      local -a p300modes=(recv-fast recv-q-fast recv-with-fast recv-with-query-fast recv-async-fast recv-compiled-with-fast recv-compiled-async-fast)
      local side commit mode nn sent
      for side in base head; do
        if [ "$side" = base ]; then commit="$OWN11_P300_BASE_COMMIT"; else commit="$OWN11_P300_RUNTIME_COMMIT"; fi
        for mode in "${p300modes[@]}"; do
          for nn in 0 1 1000; do
            printf 'P300-RUN|side=%s|commit=%s|mode=%s|n=%s|sent=%s|record=pinnedSendMeasure|n=%s|mode=%s|sent=%s|done=1|totalIr=100|done=1\n' \
              "$side" "$commit" "$mode" "$nn" "$nn" "$nn" "$mode" "$nn"
          done
        done
        for nn in 0 1; do
          printf 'P300-RUN|side=%s|commit=%s|mode=recv-fallback|n=%s|sent=0|record=pinnedSendMeasure|n=%s|mode=recv-fallback|sent=0|done=1|totalIr=100|done=1\n' \
            "$side" "$commit" "$nn" "$nn"
        done
      done
      printf 'P300-SYMBOL|side=base|commit=%s|mode=recv-fast|n=0|symbol=np_ctx_owner_read|calls=1|Ir=1|done=1\n' "$OWN11_P300_BASE_COMMIT"
      printf 'P300-DELTA|side=base|mode=recv-fast|symbol=np_ctx_owner_read|fromN=0|toN=1|callsDelta=1|unit=calls|done=1\n'
    } >"$p300rec" || own11_setup_error "cannot write the synthetic P300 record"
    own11_check_field "$p300rec" p300record "P300 record schema"
    own11_expect_rc "valid synthetic P300 record accepted" 0 "$?"
    grep -v 'mode=recv-fast|n=1|' "$p300rec" >"$dir/p300rec_missing" ||
      own11_setup_error "cannot write the missing-run P300 mutation"
    own11_check_field "$dir/p300rec_missing" p300record "P300 record schema missing run"
    own11_expect_rc "P300 record missing one run rejected" 1 "$?"
    sed 's/|side=head|commit=df0a20b/|side=head|commit=0000000/' "$p300rec" >"$dir/p300rec_badcommit" ||
      own11_setup_error "cannot write the bad-commit P300 mutation"
    own11_check_field "$dir/p300rec_badcommit" p300record "P300 record schema bad commit"
    own11_expect_rc "P300 record mismatched commit rejected" 1 "$?"
  }

  own11_main() {
    [ "$#" -eq 1 ] || own11_setup_error "unexpected argument: ${2:-}" "usage: $0 OWN11"
    own11_require_file "docs/interface.md"
    own11_require_file "docs/pinned-conn.md"
    own11_require_file "docs/async-guide.md"
    own11_require_file "docs/design/12-machine-spec.md"
    own11_require_file "docs/design/06-io-and-timers.md"
    own11_require_file "docs/design/14-direct-machine-fast-path.md"
    own11_require_file "docs/PERFORMANCE.md"
    own11_require_file "AGENTS.md"
    own11_require_file "README.md"
    own11_require_file "LeanIn/Runtime/Net.lean"
    own11_require_file "bench/results/callgrind-p300-df0a20b.txt"
    own11_require_file "bench/results/campaign-p300-df0a20b.md"

    own11_tmp="$(mktemp -d)" || own11_setup_error "cannot create a temporary directory"
    trap 'rm -rf "$own11_tmp"' EXIT
    own11_record_loader_selftest
    own11_detector_selftest

    declare -A own11_val=() own11_fail=()
    local key
    for key in "${OWN11_KEYS[@]}"; do
      own11_val["$key"]=1
      own11_fail["$key"]=""
    done
    local file mode literal extra detail
    while IFS=$'\t' read -r key file mode literal extra; do
      [ -n "$key" ] || continue
      if ! own11_check_field "$file" "$mode" "$literal" "$extra"; then
        own11_val["$key"]=0
        detail="$file :: $mode :: $literal"
        if [ -n "$extra" ]; then detail="$detail :: control: $extra"; fi
        if [ -z "${own11_fail[$key]}" ]; then
          own11_fail["$key"]="$detail"
        else
          own11_fail["$key"]="${own11_fail[$key]}; $detail"
        fi
      fi
    done <<'OWN11_FIELDS_EOF'
ctlIfaceDirectSendsHeading	docs/interface.md	fq	**A pinned connection exposes direct `Pinned` sends.**
ctlPconnDirectSendsHeading	docs/pinned-conn.md	fxq	## The direct pinned sends (`PinnedConn.sendOnDeliverRoute`, `PinnedConn.sendAllOnDeliverRoute`)
ctlAsyncDirectOpsHeading	docs/async-guide.md	fq	**Direct pinned owner-lane operations.**
ctlSpecDirectOpsHeading	docs/design/12-machine-spec.md	fq	**Direct pinned owner-lane primitives add no compiler form.**
ctlPerfP280Heading	docs/PERFORMANCE.md	fxq	## P280: shared-executor inject-cell hot/cold split (measured on `f6d09da` and `de2c552`)
ctlPerfP292Heading	docs/PERFORMANCE.md	fxq	## P292: pinned owner-lane measurement campaign (measured on `2119db6`, bases `260dfda` and `d90ca0e`)
ctlPerfA255Heading	docs/PERFORMANCE.md	fxq	## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)
ctlAgentsLaneEntry	AGENTS.md	fq	The pinned owner-lane primitive contract is `tests/pinned-owner-lane-contract.md` with `tests/pinned-owner-lane-contract.sh`
ctlReadmeOwnerLaneCommand	README.md	fq	tests/pinned-owner-lane-contract.sh OWN1a
ctlNetSendDefs	LeanIn/Runtime/Net.lean	fq	def sendOnDeliverRoute
ctlNetSendDefs	LeanIn/Runtime/Net.lean	fq	def sendAllOnDeliverRoute
ifaceEagerHeading	docs/interface.md	fq	**Owner-lane eager fast path.**
ifaceEagerGate	docs/interface.md	fq	The eager gate is strictly lock-free: it reads only the atomic close flag, route liveness, `ctx.cancel` and the native guard, never the connection lifecycle mutex or a stop/raw registration lock
ifaceEagerNoPerSend	docs/interface.md	fq	no per-send `Std.Mutex`/`Std.Condvar`, stop registration, raw/direct-slot registry, `Leaf.watchCancel` observer lock, `sub_lock`/submission wake/`uv_async_send`/wake-all, or payload malloc or copy
ifaceEagerBorrowFallbackLimit	docs/interface.md	fq	an eager attempt borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes
ifaceEagerOwnRefs	docs/interface.md	fq	OWN5–OWN7 and OWN9–OWN10
ifaceStaleAbsent	docs/interface.md	absent_control	no native zero-copy or borrowed-writev malloc avoidance in this change	WH7 queued-copy decision
pconnEagerHeading	docs/pinned-conn.md	fq	**Owner-lane eager fast path.**
pconnEagerGate	docs/pinned-conn.md	fq	The eager gate is strictly lock-free: it reads only the atomic close flag, route liveness, `ctx.cancel` and the native guard, never the connection lifecycle mutex or a stop/raw registration lock
pconnEagerNoPerSend	docs/pinned-conn.md	fq	no per-send `Std.Mutex`/`Std.Condvar`, stop registration, raw/direct-slot registry, `Leaf.watchCancel` observer lock, `sub_lock`/submission wake/`uv_async_send`/wake-all, or payload malloc or copy
pconnEagerBorrowFallbackBullet	docs/pinned-conn.md	fq	Withdrawing the Lean write registration makes completion inert, but an accepted native libuv write or eager prefix cannot be recalled; the eager path borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive bytes submitted before close or cancellation; there is no lossless-cancelable write promise and no general weak-memory proof.
pconnEagerBorrowFallbackLimit	docs/pinned-conn.md	fq	**Limits:** withdrawing the Lean registration cannot recall a native libuv write request or eager prefix already accepted by a loop; an eager attempt borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes; a peer may still receive bytes submitted before close or cancellation; there is no lossless-cancelable write promise and no general weak-memory proof. A write failure on the eager path reports `.error (.io ...)` with the same carrier voice and close/connection-mark cleanup as the existing write path.
pconnEagerFailureVoice	docs/pinned-conn.md	fq	A write failure on the eager path reports `.error (.io ...)` with the same carrier voice and close/connection-mark cleanup as the existing write path.
pconnStaleAbsent	docs/pinned-conn.md	absent_control	no native zero-copy or borrowed-writev malloc avoidance in this change	WH7 queued-copy decision
pconnStaleAbsent	docs/pinned-conn.md	absent_control	the native shim owns a copy of the submitted bytes, so the caller's buffer may be dropped after submission	WH7 queued-copy decision
pconnStaleAbsent	docs/pinned-conn.md	absent_control	the native shim copies the submitted bytes so caller buffers may be dropped after submission	WH7 queued-copy decision
asyncEagerHeading	docs/async-guide.md	fq	**Owner-lane eager fast path.**
asyncEagerGate	docs/async-guide.md	fq	The strictly lock-free gate reads only the atomic close flag, route liveness, `ctx.cancel` and the native guard, never the connection lifecycle mutex or a stop/raw registration lock
asyncEagerNoPerSend	docs/async-guide.md	fq	no per-send `Std.Mutex`/`Std.Condvar`, stop registration, raw/direct-slot registry, `Leaf.watchCancel` observer lock, `sub_lock`/submission wake/`uv_async_send`/wake-all, or payload malloc or copy
asyncEagerBorrowFallbackLimit	docs/async-guide.md	fq	the eager path borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes
asyncEagerOwnRefs	docs/async-guide.md	fq	OWN1a–OWN7 and OWN9–OWN10
asyncStaleAbsent	docs/async-guide.md	absent_control	no native zero-copy or borrowed-writev malloc avoidance in this change	WH7 queued-copy decision
specEagerHeading	docs/design/12-machine-spec.md	fq	**Owner-lane eager fast path.**
specEagerGate	docs/design/12-machine-spec.md	fq	the eager gate is strictly lock-free, reading only the atomic close flag, route liveness, `ctx.cancel` and the native guard and never the connection lifecycle mutex or a stop/raw registration lock
specEagerNoPerSend	docs/design/12-machine-spec.md	fq	no per-send `Std.Mutex`/`Std.Condvar`, stop registration, raw/direct-slot registry, `Leaf.watchCancel` observer lock, `sub_lock`/submission wake/`uv_async_send`/wake-all, or payload malloc or copy
specEagerLimits	docs/design/12-machine-spec.md	fq	Its limits are the borrowed-call/kernel-copy and fallback-copy, no-recall of an accepted native write or prefix, the retained WH7 queued-copy decision for asynchronous queued writes, no lossless-cancelable write promise and no general weak-memory proof
specEagerOwnRefs	docs/design/12-machine-spec.md	fq	OWN1a–OWN7 and OWN9–OWN10
specStaleAbsent	docs/design/12-machine-spec.md	absent_control	the shim-copy/no-recall/no-lossless-cancelable-write/no-zero-copy limits	WH7 queued-copy decision
design06EagerHeading	docs/design/06-io-and-timers.md	fq	**Owner-lane eager fast path.**
design06EagerGate	docs/design/06-io-and-timers.md	fq	The strictly lock-free gate reads only the atomic close flag, route liveness, `ctx.cancel` and the native guard, never the connection lifecycle mutex or a stop/raw registration lock
design06EagerNoPerSend	docs/design/06-io-and-timers.md	fq	no per-send `Std.Mutex`/`Std.Condvar`, stop registration, raw/direct-slot registry, `Leaf.watchCancel` observer lock, `sub_lock`/submission wake/`uv_async_send`/wake-all, or payload malloc or copy
design06EagerBorrowFallbackLimit	docs/design/06-io-and-timers.md	fq	the eager path borrows the payload only for its synchronous call and the kernel copies accepted bytes, the fallback engine copies the remaining bytes into shim-owned memory, and the WH7 queued-copy decision is retained for asynchronous queued writes
design06EagerBorrowFallbackLimit	docs/design/06-io-and-timers.md	fq	no lossless-cancelable write promise and no general weak-memory proof
agentsOwnRange	AGENTS.md	fq	OWN5–OWN7, OWN8, OWN9, OWN10, OWN11, OWN12, OWN13, OWN14
agentsOwn11Detector	AGENTS.md	fq	OWN11 is the reader-facing documentation detector
agentsOwn11Detector	AGENTS.md	fq	OWN8 is a pure-text documentation detector and OWN11 is the reader-facing documentation detector, and both run without a build, while OWN14 is the deterministic callgrind/lock/registration/wake measurement selector and requires the measurement build/setup.
agentsEagerSummary	AGENTS.md	fq	owner-lane eager fast path shared by `PinnedConn.sendOnDeliverRoute`/`sendAllOnDeliverRoute`/`send`/`sendAll`
agentsEagerSummary	AGENTS.md	fq	strictly lock-free gate, fixed per-connection native atomic write-order guard
agentsOwn9Pin	AGENTS.md	fq	`OWN9` pins the deterministic callgrind/lock/alloc fast-path relations
agentsOwn10Pin	AGENTS.md	fq	`OWN10` pins concurrent close/stop/cancel, refused-lane, no-resend and accepted-write-residual semantics with a same-run eager probe
agentsOwn11Pin	AGENTS.md	fq	`OWN11` pins the reader-facing documentation
readmeOwnRange	README.md	fq	OWN5–OWN7, OWN8, OWN9, OWN10, OWN11, OWN12, OWN13, OWN14
readmeEagerSummary	README.md	fq	owner-lane eager single/vector send fast path
readmeIndexOwnRange	README.md	fq	(OWN1a–OWN1f, OWN2a–OWN2c, OWN3a–OWN3c, OWN4a–OWN4b, OWN5–OWN7, OWN8, OWN9, OWN10, OWN11, OWN12, OWN13, OWN14)
readmeIndexEagerSummary	README.md	fq	owner-lane eager single/vector send fast path with lock-free gate and fallback/no-recall limits
netSendLimitBorrowed	LeanIn/Runtime/Net.lean	fq	the owner-lane eager path uses one synchronous owner-thread borrowed `uv_try_write` with no copy
netSendAllLimitBorrowed	LeanIn/Runtime/Net.lean	fq	the owner-lane eager path uses one synchronous owner-thread borrowed `uv_try_writev` with no copy
netEagerNoPerSend	LeanIn/Runtime/Net.lean	fq	no per-send stop registration/mutex/wake
netFallbackWh7	LeanIn/Runtime/Net.lean	fq	falls back to the existing shim-owned copy path (WH7 unchanged)
netNoZeroCopyAsyncBorrow	LeanIn/Runtime/Net.lean	fq	no general zero-copy or async-borrow promise
netStaleAbsent	LeanIn/Runtime/Net.lean	absent_control	no native zero-copy or borrowed-writev malloc avoidance in this change	def sendOnDeliverRoute
netLineCount	LeanIn/Runtime/Net.lean	linecount	10042
perfP295Heading	docs/PERFORMANCE.md	fxq	## P295: owner-lane eager pinned send fast path (measured on 02a6d90 against 494592a)
perfP295HeadingUnique	docs/PERFORMANCE.md	count1	## P295: owner-lane eager pinned send fast path (measured on 02a6d90 against 494592a)
perfP295Order	docs/PERFORMANCE.md	perforder	ordering P280<P292<O290<P295<P297<A255<sec21<sec22
perfNumberedOrder	docs/PERFORMANCE.md	numbered	numbered headings 1..22 in order
perfA255BeforeSec21	docs/PERFORMANCE.md	a255sec21	A255 before exact §21
perfSec22Last	docs/PERFORMANCE.md	sec22last	exact §22 is last top-level heading
perfP295MeasuredCommit	docs/PERFORMANCE.md	fq	02a6d90b0e4389238d728316c33d6890be3d507b
perfP295BaseCommit	docs/PERFORMANCE.md	fq	494592a7937e45527a676d200f78b5e298e671c5
perfP295Provenance	docs/PERFORMANCE.md	fq	### P295.1 Provenance, sources, instruments and build shape
perfP295Provenance	docs/PERFORMANCE.md	fq	15:07:00Z–15:18:36Z
perfP295Provenance	docs/PERFORMANCE.md	fq	0.86–1.95
perfP295Provenance	docs/PERFORMANCE.md	fq	Clean base and head archives were extracted with `git archive`
perfP295Provenance	docs/PERFORMANCE.md	fq	valgrind --tool=callgrind --quiet
perfP295Provenance	docs/PERFORMANCE.md	fq	OWN9-measure measure
perfP295Slopes	docs/PERFORMANCE.md	fq	### P295.2 Callgrind campaign — command shape, raw Ir and slopes
perfP295Slopes	docs/PERFORMANCE.md	fq	Raw callgrind totals and slopes
perfP295Symbols	docs/PERFORMANCE.md	fq	### P295.3 Symbol increments, fast-export arcs and deterministic assertions
perfP295Symbols	docs/PERFORMANCE.md	fq	np_ctx_owner_try_write
perfP295Symbols	docs/PERFORMANCE.md	fq	np_ctx_owner_try_writev
perfP295Symbols	docs/PERFORMANCE.md	fq	uv_try_write
perfP295Symbols	docs/PERFORMANCE.md	fq	l_Std_Mutex_new___redArg
perfP295Symbols	docs/PERFORMANCE.md	fq	np_ctx_raw_register_t
perfP295Symbols	docs/PERFORMANCE.md	fq	pthread_mutex_unlock@@GLIBC_2.2.5
perfP295Symbols	docs/PERFORMANCE.md	fq	OwnerStop_register
perfP295Symbols	docs/PERFORMANCE.md	fq	are `0` in all 52 `.cg` files
perfP295Symbols	docs/PERFORMANCE.md	fq	except the paired raw pthread setup-floor variance for `pthread_mutex_lock@@GLIBC_2.2.5` and `pthread_mutex_unlock@@GLIBC_2.2.5`
perfP295Symbols	docs/PERFORMANCE.md	fq	the deterministic `OWN9` assertion on its fresh controlled `N=0`/`N=1000` probes observes the exact zero increment for every pinned forbidden symbol except the paired raw pthread setup-floor symbols `pthread_mutex_lock@@GLIBC_2.2.5` and `pthread_mutex_unlock@@GLIBC_2.2.5`, each asserted within the bounded setup-floor band `-1 <= increment <= 1` (no per-send lock growth; a per-send regression is rejected).
perfP295FallbackControl	docs/PERFORMANCE.md	fq	### P295.4 Fallback-control affirmative control
perfP295FallbackControl	docs/PERFORMANCE.md	fq	This affirmative control shows the detector symbols are observable on the non-fast
perfP295FallbackControl	docs/PERFORMANCE.md	fq	Symbol increments N=1−N=0 on
perfP295WallInconclusive	docs/PERFORMANCE.md	fq	### P295.5 Wall-time campaign (inconclusive)
perfP295WallInconclusive	docs/PERFORMANCE.md	fq	Wall time is dominated by process startup and loopback setup
perfP295WallInconclusive	docs/PERFORMANCE.md	fq	no threshold, ratio or cross-invocation speedup claim is made
perfP295DecisionKeep	docs/PERFORMANCE.md	fq	### P295.6 Decision, limits, P292 supersession and comment-only provenance
perfP295DecisionKeep	docs/PERFORMANCE.md	fq	**Decision:** keep the owner-lane eager send fast path
perfP295P292Historical	docs/PERFORMANCE.md	fq	**P292 supersession (historical record retained):** P292 remains historical and its tables and decisions are not rewritten.
perfP295CommentOnlyProof	docs/PERFORMANCE.md	fq	the measured runtime commit remains `02a6d90b0e4389238d728316c33d6890be3d507b`
perfP295CommentOnlyProof	docs/PERFORMANCE.md	fq	changes only those two 5-line doc-comment hunks
perfP295CommentOnlyProof	docs/PERFORMANCE.md	fq	stripping `/- ... -/` and `--` comments yields byte-identical files
perfP295CommentOnlyProof	docs/PERFORMANCE.md	fq	No re-measure of changed runtime code was taken and the final docs commit is not claimed as a new measured runtime commit.
perfP295NoThreshold	docs/PERFORMANCE.md	fq	no threshold, ratio or cross-invocation guarantee is asserted
perfP295Limits	docs/PERFORMANCE.md	fq	no general weak-memory proof
perfP295Limits	docs/PERFORMANCE.md	fq	no general zero-copy/async-borrow promise
perfP295Limits	docs/PERFORMANCE.md	fq	WH7 queued-copy decision is unchanged for asynchronous queued writes
perfP295Limits	docs/PERFORMANCE.md	fq	no lossless-cancelable write promise
perfP295Limits	docs/PERFORMANCE.md	fq	accepted native bytes or an eager prefix cannot be recalled
perfP292Retained	docs/PERFORMANCE.md	fxq	## P292: pinned owner-lane measurement campaign (measured on `2119db6`, bases `260dfda` and `d90ca0e`)
perfP292Retained	docs/PERFORMANCE.md	fq	The measured code commit is `2119db604f0b520f0bc17d962f4838e32d46fd28` (`2119db6`).
perfP292Retained	docs/PERFORMANCE.md	fq	**Decision (reject as an Ir improvement; inconclusive):**
pconnRecvEagerHeading	docs/pinned-conn.md	fxq	## The owner-lane direct raw receive fast path
pconnRecvEagerPath	docs/pinned-conn.md	fq	`PinnedConn.recvOnDeliverRoute` and `PinnedConn.recv?` first drain any pending connection-private lookahead (`takeLookahead`) in stream order and then attempt the owner-lane eager buffered receive path through the internal `np_ctx_owner_read_buffered` export (via the pure-headed `OwnerBufferedReadPlan`/`ownerBufferedRead` bridge) when the connection's owner route is live and open, then fall back to the existing owner-lane direct raw receive fast path through `Io.recvRaw` on decline. Default no-controls `PinnedConn.recvWithPinned` and `PinnedConn.recvWith?` first drain any pending connection-private lookahead (`takeLookahead`) in stream order and then attempt the same owner-lane eager buffered receive on the direct path (and the compiled carried await on `recvWith?` uses the internal compiler-lowering helper) and otherwise take the matching owner-lane admission through `fastControlledRecv -> Io.recvWithdrawable`; `PinnedConn.recvAsync` first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the same eager buffered receive before `Io.recvWithdrawable` and its own mutex/condvar arbiter, and its underlying read can take that same owner-lane admission.
pconnRecvEagerFallback	docs/pinned-conn.md	fq	A decline, no buffered bytes or first EOF before the native EOF flag is observed, timed or stall receive (`recvTimeoutWithdrawable`/`recvStallWithdrawable`), controls present (deadline or stop), closed/cancelled/error state, direct-view connection, or an awaited Join receive (`Conn.recv`/`PinnedConn.recv`) keeps the existing ticketed/general path. A stop-only no-deadline controlled receive goes through `generalControlledRecv`, whose `deadline = none` arm calls `Io.recvWithdrawable` and can still take the owner-read fast path; `recvAsync`'s own withdrawal uses `np_ctx_owner_read_take` for an admitted read. All receive surfaces keep the same ticket and error voices; no existing public API, signature, awaitability row, typed outcome, field or consumer semantics changes, while the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability row or effect verb and is excluded by EN1, with classifier groups and awaitability rows unchanged, and aliased/stored/ascribed/different-`PinnedConn` operands keep generic `PinnedConnRoute.awaitOp` lowering.
pconnRecvEagerRemaining	docs/pinned-conn.md	fq	What remains on the eager receive submit/complete path is owner-thread TLS admission and the direct-gate atomics, the lazy per-entry atomic spin bit for exact-ticket cross-thread withdrawal versus owner completion, the lock-free global atomic `np_ticket_next`, the native loop `sub_lock` park/wake/application handshake (+2 `uv_mutex_lock` per read), foreign withdrawal's existing context-registry lock, and the direct gate/drain and timed/stalled/direct-view/general controlled-receive paths on fallback.
pconnRecvEagerH1P	docs/pinned-conn.md	fq	Once the native `c->len > 0` or observed `c->eof` eager buffered path settles, per-read stop registration (`onStopItem`/`commitStopItemCore`, H1P 3.0/request), the `Leaf.watchCancel`/context-cancel observer (H1P 8.0/request), `Task.Cancel.new` (inline 1/request, mailbox 2/request) and the pinned-lane `pinnedTaken`/`PinnedCell` take families are absent; those residuals and the folded ICF generic `ProcessWaits.register` `Std_Mutex.atomically` family remain on fallback, awaited/parked and controlled paths. Constant `route.run`/`Pinned.placeOn`/compiled-entry wrapper floors at `N=0` are `N`-independent and routed to #298 option 2+1; mailbox handoff/locks, `Task.Join`/`Drain`, and native `sub_lock`/TLS/direct-gate costs are untouched and routed to #298 option 2+1.
pconnRecvEagerLimit	docs/pinned-conn.md	fq	**Limit:** withdrawing the Lean registration clears the exact owner-read callback and makes completion inert, but an accepted native libuv read cannot be recalled; bytes from a delivery with no consumer remain in the shim buffer for the next read, preserving the original data-loss rules, and there is no lossless-cancelable receive promise. Eager inline continuation loops are bounded by buffered volume and `MAX_BUF`; no fairness or stack-depth guarantee is claimed. The first EOF before the native EOF flag is observed falls back to the existing typed path, while repeated EOF after EOF observation is eager.
pconnRecvEagerNoApiChange	docs/pinned-conn.md	fq	The receive fast path makes no existing public API or signature change (its additive internal non-consumer plumbing is excluded by EN1 above) and makes no threshold, ratio or wall-time speedup claim; the bounded shared-host callgrind record in [docs/PERFORMANCE.md](PERFORMANCE.md) states instruction and call counts only.
agentsOwn12Pin	AGENTS.md	fq	`OWN12` pins the caller-visible eager-receive behavior, revised deterministic callgrind evidence and receive-fast-path limits
agentsRecvEagerSummary	AGENTS.md	fq	The owner-lane eager receive path covers every `PinnedConn` receive surface, which first drains any pending connection-private lookahead (`takeLookahead`) in stream order when the eager gate admits the path: the no-controls owner-buffered take through the internal `np_ctx_owner_read_buffered` export on buffered bytes or observed EOF is attempted by `PinnedConn.recvOnDeliverRoute`/`recv?`/`recvWith?`/`recvWithPinned` default no-deadline direct path/`recvAsync`/`recvTimeout`/`recvTimeoutAfterSubmit` and the compiled eager await helpers, settling inline on the owner lane with no per-request stop registration, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item or native read registration, then falling back to the existing direct raw owner-read slot (`Io.recvRaw` for `recvOnDeliverRoute`/`recv?`) or default no-controls `fastControlledRecv -> Io.recvWithdrawable` and the existing ticketed/general path with the same ticket and error voices, while `PinnedConn.recv` and `PinnedConn.recvOnRegistered` drain lookahead and settle it inline without the owner-buffered take
readmeRecvEagerSummary	README.md	fq	eager single/vector send fast path, no-controls eager buffered receive fast path (direct and carried compiled awaits) and documentation/measurement checks
readmeIndexRecvEagerSummary	README.md	fq	owner-lane no-controls eager buffered receive fast path (direct APIs and carried compiled pinned-body `recvWith?`/`recvAsync` awaits, with first-EOF/controls/parked/alias fallback), deterministic callgrind/lock/registration/wake measurement selector (OWN14)
perfP297Heading	docs/PERFORMANCE.md	fxq	## P297: owner-lane eager pinned receive fast path (measured on 2ecbab4 against 1141cf43)
perfP297HeadingUnique	docs/PERFORMANCE.md	count1	## P297: owner-lane eager pinned receive fast path (measured on 2ecbab4 against 1141cf43)
perfP297Order	docs/PERFORMANCE.md	perforder	ordering P280<P292<O290<P295<P297<P300<A255<sec21<sec22
perfP297MeasuredCommit	docs/PERFORMANCE.md	fq	2ecbab4af5491b26519e597522b139350da65455
perfP297BaseCommit	docs/PERFORMANCE.md	fq	1141cf43eb44188f6f35176e4cd71dced090b129
perfP297Provenance	docs/PERFORMANCE.md	fq	Measurements were taken on 2026-12-21 UTC on shared host `guanyin`, Linux `6.18.68` x86_64, 32 CPUs, valgrind 3.27.1 and Lean 4.35.0.
perfP297Provenance	docs/PERFORMANCE.md	fq	head run start `2.13/2.83/2.64` and end `1.61/2.57/2.56`; base run start `1.56/2.55/2.55` and end `1.49/2.31/2.47`
perfP297Provenance	docs/PERFORMANCE.md	fq	base controls built with `nix develop -c lake build controls`
perfP297Provenance	docs/PERFORMANCE.md	fq	Runner scratch was `/tmp/p297-measure-head` and `/tmp/p297-measure-base`
perfP297Provenance	docs/PERFORMANCE.md	fq	LEANIN_PINNED_OWNER_LANE_SCRATCH=/tmp/p297-measure-head
perfP297Provenance	docs/PERFORMANCE.md	fq	LEANIN_PINNED_OWNER_LANE_WATCHDOG=600
perfP297Provenance	docs/PERFORMANCE.md	fq	nix develop -c bash tests/pinned-owner-lane-contract.sh OWN12
perfP297Slopes	docs/PERFORMANCE.md	fq	| recv-fast | 0/1000 | head `2ecbab4` | 171,331,824 | 195,707,581 | 24,375.757 |
perfP297Slopes	docs/PERFORMANCE.md	fq	| recv-with-fast | 0/200 | base `1141cf43` | 171,341,558 | 181,031,843 | 48,451.425 |
perfP297Slopes	docs/PERFORMANCE.md	fq	| recv-fallback | 0/1 | head `2ecbab4` | 170,042,946 | 170,010,074 | -32,872.0 |
perfP297Symbols	docs/PERFORMANCE.md	fq	np_ctx_owner_read
perfP297Symbols	docs/PERFORMANCE.md	fq	np_ctx_owner_read_take
perfP297Symbols	docs/PERFORMANCE.md	fq	np_ctx_raw_register_t
perfP297Symbols	docs/PERFORMANCE.md	fq	np_ctx_raw_take_t
perfP297Symbols	docs/PERFORMANCE.md	fq	np_uv_ctx_read_t
perfP297Symbols	docs/PERFORMANCE.md	fq	OwnerStop.register
perfP297Symbols	docs/PERFORMANCE.md	fq	pthread_mutex_lock@@GLIBC_2.2.5
perfP297Symbols	docs/PERFORMANCE.md	fq	uv_mutex_lock
perfP297BaseRed	docs/PERFORMANCE.md	fq	pinned-owner-lane-contract: OWN12 assertion failed: OWN12 eager probe recv-fast ownerReadCalls (value 0, want 1)
perfP297BaseRed	docs/PERFORMANCE.md	fq	Base red observation: base exited 1 after its behavior record completed and parsed
perfP297BaseRed	docs/PERFORMANCE.md	fq	Head exited 0 with one validated OWN12 record.
perfP297Probes	docs/PERFORMANCE.md	fq	pinnedSendMeasure|n=1|mode=recv-fast|sent=1|done=1
perfP297Probes	docs/PERFORMANCE.md	fq	np_ctx_owner_read=1
perfP297Probes	docs/PERFORMANCE.md	fq	stop-registration is positive on recv-with-fast (1) and recv-with-query-fast (2)
perfP297RemainingLocks	docs/PERFORMANCE.md	fq	What remains on the eager submit/complete path and why: owner-thread TLS context admission (`np_ctx_owner_read` via `direct_admit_ctx`/`direct_gate` atomics), the tiny per-entry atomic spin bit for exact-ticket cross-thread withdrawal versus owner completion in the lazy owner-read slot array (no pthread/Lean mutex), the global atomic ticket mint (`np_ticket_next`, lock-free), and the native loop `ctx->sub_lock` park/wake/application handshake in `np_uv_ctx_run_once_timeout`/`apply_submits` (+2 `uv_mutex_lock`/read; raw pthread setup floor plus that).
perfP297RemainingLocks	docs/PERFORMANCE.md	fq	Foreign withdrawal (`np_ctx_owner_read_take` from a cancel observer off the owner thread) uses `ctx_acquire`'s existing context-registry lock
perfP297RemainingLocks	docs/PERFORMANCE.md	fq	direct gate/drain and fallback paths remain: timed/stalled controlled receives (`recvTimeoutWithdrawable`/`recvStallWithdrawable`), awaited Join receives (`Conn.recv`/`PinnedConn.recv`), and direct-view connections keep the existing ticketed/general paths.
perfP297RemainingLocks	docs/PERFORMANCE.md	fq	`recvAsync` calls `Io.recvWithdrawable` directly with its own mutex/condvar arbiter and its underlying read can take the owner-read fast path
perfP297RemainingLocks	docs/PERFORMANCE.md	fq	A stop-only no-deadline controlled receive uses `generalControlledRecv`, whose `deadline = none` arm calls `Io.recvWithdrawable` and may still take the fast path.
perfP297H1PResiduals	docs/PERFORMANCE.md	fq	H1P path accounting: `PinnedConn.recvWithPinned -> fastControlledRecv -> Io.recvWithdrawable` gets the owner-read fast path
perfP297H1PResiduals	docs/PERFORMANCE.md	fq	retained first-wins residuals are stop registration (`onStopItem`/`commitStopItemCore`, H1P 3.0/request), `Leaf.watchCancel`/context-cancel observer (H1P 8.0/request), and `Task.Cancel.new` (inline 1/request, mailbox 2/request)
perfP297H1PResiduals	docs/PERFORMANCE.md	fq	out of scope for this raw read/ticket fast path and routed to #298
perfP297Metered	docs/PERFORMANCE.md	fq	Metered executor limit: `Sched.Executor.newMetered` adds its own per-fired-item `Executor.fireMetered` Lean basemutex counter lock
perfP297Metered	docs/PERFORMANCE.md	fq	the receive callgrind fixture uses unmetered `Sched.Executor.new` to isolate the runtime receive path, so that metering lock is not attributed to the receive fast path.
perfP297Metered	docs/PERFORMANCE.md	fq	`recv-fallback` retains the metered `connectPinned` harness and its positive general-path raw registry increments.
perfP297NoLossless	docs/PERFORMANCE.md	fq	No lossless-cancelable receive promise: withdrawing the Lean registration clears the exact owner-read callback, and bytes from a delivery with no consumer remain in the shim buffer for the next read; an accepted native read cannot be recalled, and the original data-loss rules are preserved.
perfP297NoLossless	docs/PERFORMANCE.md	fq	There is no public API, signature or semantic change.
perfP297DecisionKeep	docs/PERFORMANCE.md	fq	**Decision:** keep the owner-lane eager pinned receive fast path on the deterministic callgrind/lock/registry evidence and OWN12 contracts; no public API/signature/semantic change is made, no wall time was measured, and no throughput claim is made.
perfP297NoThreshold	docs/PERFORMANCE.md	fq	no threshold, ratio, wall-time speedup or cross-invocation guarantee is claimed.
perfP297Limits	docs/PERFORMANCE.md	fq	Callgrind serializes execution and models no cache hierarchy
perfP297Limits	docs/PERFORMANCE.md	fq	Whole-process Ir includes about 169.7
perfP297Limits	docs/PERFORMANCE.md	fq	fixed startup/executor/loopback scaffolding and constant peer loopback setup/write
perfP297Limits	docs/PERFORMANCE.md	fq	the single head/base callgrind run per side is deterministic symbol evidence, not a timing threshold or ratio claim.
perfP297Limits	docs/PERFORMANCE.md	fq	an accepted native read cannot be recalled
perfP300Heading	docs/PERFORMANCE.md	fxq	## P300: owner-lane no-controls eager receive/settlement fast path (measured on df0a20b against f9f2456)
perfP300HeadingUnique	docs/PERFORMANCE.md	count1	## P300: owner-lane no-controls eager receive/settlement fast path (measured on df0a20b against f9f2456)
perfP300Order	docs/PERFORMANCE.md	perforder	ordering P280<P292<O290<P295<P297<P300<A255<sec21<sec22
perfP300MeasuredCommit	docs/PERFORMANCE.md	fq	df0a20b826bbed3242a86c0f5bbd783fe651447f
perfP300BaseCommit	docs/PERFORMANCE.md	fq	f9f2456d9c563628c08cf2b2bd275c703e232d55
perfP300Provenance	docs/PERFORMANCE.md	fq	The measured runtime commit is `df0a20b826bbed3242a86c0f5bbd783fe651447f` (`df0a20b`), on the measured head tree; the measured base commit is `f9f2456d9c563628c08cf2b2bd275c703e232d55` (`f9f2456`), on an isolated base tree.
perfP300Provenance	docs/PERFORMANCE.md	fq	Measurements were taken on 2026-12-22 UTC on shared host `guanyin`, Linux `6.18.68` x86_64, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs, Lean 4.35.0 and valgrind 3.27.1
perfP300Provenance	docs/PERFORMANCE.md	fq	Recorded 1/5/15-minute load averages were base before `3.24/3.48/3.34` and after `3.45/3.31/3.29`; head before `3.45/3.31/3.29` and after `3.15/3.19/3.24`.
perfP300Provenance	docs/PERFORMANCE.md	fq	[`bench/results/callgrind-p300-df0a20b.txt`](../bench/results/callgrind-p300-df0a20b.txt)
perfP300Provenance	docs/PERFORMANCE.md	fq	[`bench/results/campaign-p300-df0a20b.md`](../bench/results/campaign-p300-df0a20b.md)
perfP300Provenance	docs/PERFORMANCE.md	fq	`LeanIn/Runtime/Net.lean` has `8681` lines at the runtime commit
perfP300Provenance	docs/PERFORMANCE.md	fq	Each of the 46 measurements ran in a fresh process:
perfP300Provenance	docs/PERFORMANCE.md	fq	timeout 600 valgrind --tool=callgrind --quiet
perfP300Provenance	docs/PERFORMANCE.md	fq	Seven eager modes (`recv-fast`, `recv-q-fast`, `recv-with-fast`, `recv-with-query-fast`, `recv-async-fast`, `recv-compiled-with-fast`, `recv-compiled-async-fast`) ran at `N=0`, `N=1` and `N=1000`; the closed-connection `recv-fallback` control ran at `N=0` and `N=1`, on both sides.
perfP300Slopes	docs/PERFORMANCE.md	fq	| `recv-fast` | 171198474 | 171220169 | 196326803 | 171265508 | 171282351 | 186285177 |
perfP300Slopes	docs/PERFORMANCE.md	fq	| `Leaf.watchCancel` | `0/0` on base `recv-fast`, `recv-q-fast`, `recv-with-query-fast` and `recv-compiled-with-fast`; `1/1000` on base `recv-with-fast`, `recv-async-fast` and `recv-compiled-async-fast` | `0/0` on every eager mode |
perfP300Slopes	docs/PERFORMANCE.md	fq	| `Leaf.unwatchCancel` | `1/1000` on base `recv-with-fast` only; `0/0` on every other base eager mode | `0/0` on every eager mode |
perfP300Limits	docs/PERFORMANCE.md	fq	Compiled eager modes carry constant positive `OwnerStop`/`Task.Cancel.new`/`Task.Join.new`/pinned-cell take floors at `N=0` with zero per-read slope; `recv-compiled-async-fast` additionally records one constant `Leaf.watchCancel` call at `N=0` (zero per-read slope), while `recv-compiled-with-fast` records no `Leaf.watchCancel`/`Leaf.unwatchCancel` calls at `N=0` (`Leaf.unwatchCancel` is `0` at `N=0` for both compiled modes).
perfP300Slopes	docs/PERFORMANCE.md	fq	| `recv-fallback` | 169999806 | 169968869 | — | 169935971 | 169969204 | — |
perfP300Slopes	docs/PERFORMANCE.md	fq	pinnedSendMeasure|n=1|mode=recv-fast|sent=1|done=1
perfP300Slopes	docs/PERFORMANCE.md	fq	np_ctx_owner_read_buffered
perfP300Slopes	docs/PERFORMANCE.md	fq	Head absolute `np_ctx_owner_read_buffered` calls are `1→2→1001` for the direct eager modes and `2→3→1002` for the compiled eager modes
perfP300Slopes	docs/PERFORMANCE.md	fq	Fallback control `recv-fallback` (closed connection, `N=0→N=1`)
perfP300Limits	docs/PERFORMANCE.md	fq	Limits: no wall-time, throughput, ratio, threshold or direct downstream H1P measurement was run or claimed; callgrind serializes execution and models no cache hierarchy on a shared host with the loads recorded above; the raw record carries `noWallTimeClaim=1` and `noThresholdRatio=1`.
perfP300Limits	docs/PERFORMANCE.md	fq	There is no lossless-cancelable receive promise; stop/deadline/cancel/close/first-wins and no-loss behavior remain owned by the existing fallback and behavior contracts, and an accepted native read cannot be recalled.
perfP300Limits	docs/PERFORMANCE.md	fq	Mailbox handoff/locks, `Task.Join`/`Drain`, and native owner-read `sub_lock`/TLS/direct-gate costs are untouched and routed to #298 option 2+1.
perfP300Limits	docs/PERFORMANCE.md	fq	Constant `route.run`/`Pinned.placeOn`/compiled-entry wrapper floors at `N=0` are recorded separately and routed to #298 option 2+1.
perfP300Limits	docs/PERFORMANCE.md	fq	Eager inline continuation is bounded by buffered volume and `MAX_BUF`; no fairness or stack-depth guarantee is claimed.
perfP300Limits	docs/PERFORMANCE.md	fq	No existing public API/signature/awaitability row/typed-outcome/field or consumer semantic change is made; the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability row or effect verb and is excluded by EN1, with classifier groups and awaitability rows unchanged; `sendAsync` and the awaited/parked/fallback send paths retain their per-await stop registration.
perfP300Supersession	docs/PERFORMANCE.md	fq	baseAsyncSha256=83940ece261ab8e2f7ccd0d01479be69112d91cd6ff8ae6d371d9ee03de95660
perfP300Supersession	docs/PERFORMANCE.md	fq	runtimeAsyncSha256=ed0fe693e3b969e3f90ac4c9e5ba332d7d04a6adf431810de41504518167637b
perfP300Supersession	docs/PERFORMANCE.md	fq	The P297 current-tree `recv-fast`/`recv-with-fast`/`recv-with-query-fast` readings and the §18.5 statement that `LeanIn/Async.lean` is unchanged are retained as historical measured records only; P300 supersedes the current-tree receive readings and changes `LeanIn/Async.lean` through the authorized internal lowering exception while A255 metadata `asyncSha256` remains the historical base hash `83940...`.
perfP300Supersession	docs/PERFORMANCE.md	fq	The EL8 baseline check reports the same pre-existing changed-path list on the isolated base tree and the head tree (no P300, `bench/results/`, or `tests/` path appears in that list); it is a pre-existing base failure recorded for handoff, neither green nor waived.
perfP300Supersession	docs/PERFORMANCE.md	fq	**Decision:** keep the owner-lane no-controls eager receive/settlement fast path on the deterministic callgrind and OWN13/OWN14 contract evidence; no existing public API/signature/semantic change is made, no wall time was measured, and no throughput, ratio or threshold claim is made.
perfP300RecordHeader	bench/results/callgrind-p300-df0a20b.txt	fxq	P300-CALGRIND|schema=1|runtimeCommit=df0a20b826bbed3242a86c0f5bbd783fe651447f|baseCommit=f9f2456d9c563628c08cf2b2bd275c703e232d55|date=2026-12-22|host=guanyin|kernel=Linux 6.18.68|cpu=AMD Ryzen 9 7950X3D 16-Core Processor|cpus=32|baseLoadBefore=3.24/3.48/3.34|baseLoadAfter=3.45/3.31/3.29|headLoadBefore=3.45/3.31/3.29|headLoadAfter=3.15/3.19/3.24|noWallTimeClaim=1|noThresholdRatio=1|done=1
perfP300RecordSchema	bench/results/callgrind-p300-df0a20b.txt	p300record	P300 paired record schema
campaignP300Heading	bench/results/campaign-p300-df0a20b.md	fxq	# P300 paired callgrind campaign — `f9f2456` (base) against `df0a20b` (runtime)
campaignP300Provenance	bench/results/campaign-p300-df0a20b.md	fq	**Measured runtime commit:** `df0a20b826bbed3242a86c0f5bbd783fe651447f`
campaignP300Provenance	bench/results/campaign-p300-df0a20b.md	fq	**Measured base commit:** `f9f2456d9c563628c08cf2b2bd275c703e232d55`
campaignP300Provenance	bench/results/campaign-p300-df0a20b.md	fq	**Date (UTC):** 2026-12-22.
campaignP300Provenance	bench/results/campaign-p300-df0a20b.md	fq	sha256 1b5b386b64e7829defb5b4d182c384bfb30f47c8697003ed7f4b86d48be4b72b58
campaignP300Provenance	bench/results/campaign-p300-df0a20b.md	fq	baseAsyncSha256=83940ece261ab8e2f7ccd0d01479be69112d91cd6ff8ae6d371d9ee03de95660
campaignP300Provenance	bench/results/campaign-p300-df0a20b.md	fq	runtimeAsyncSha256=ed0fe693e3b969e3f90ac4c9e5ba332d7d04a6adf431810de41504518167637b
campaignP300Provenance	bench/results/campaign-p300-df0a20b.md	fq	`LeanIn/Runtime/Net.lean` line count at the runtime commit is `8681`.
campaignP300Commands	bench/results/campaign-p300-df0a20b.md	fq	## Exact commands and staging
campaignP300Commands	bench/results/campaign-p300-df0a20b.md	fq	cd <repo>
campaignP300Commands	bench/results/campaign-p300-df0a20b.md	fq	nix develop -c lake build controls
campaignP300Commands	bench/results/campaign-p300-df0a20b.md	fq	## Paired total Ir
campaignP300Commands	bench/results/campaign-p300-df0a20b.md	fq	## Paired symbol slopes and probe increments
campaignP300Commands	bench/results/campaign-p300-df0a20b.md	fq	| `recv-fast` | 171198474 | 171220169 | 196326803 | 171265508 | 171282351 | 186285177 |
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	## Limits and supersession
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	| `Leaf.watchCancel` | `0/0` on base `recv-fast`, `recv-q-fast`, `recv-with-query-fast` and `recv-compiled-with-fast`; `1/1000` on base `recv-with-fast`, `recv-async-fast` and `recv-compiled-async-fast` | `0/0` on every eager mode |
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	| `Leaf.unwatchCancel` | `1/1000` on base `recv-with-fast` only; `0/0` on every other base eager mode | `0/0` on every eager mode |
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	Compiled eager modes carry constant positive `OwnerStop`/`Task.Cancel.new`/`Task.Join.new`/pinned-cell take floors at `N=0` with zero per-read slope; `recv-compiled-async-fast` additionally records one constant `Leaf.watchCancel` call at `N=0` (zero per-read slope), while `recv-compiled-with-fast` records no `Leaf.watchCancel`/`Leaf.unwatchCancel` calls at `N=0` (`Leaf.unwatchCancel` is `0` at `N=0` for both compiled modes).
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	No wall-time, throughput, ratio or threshold claim; the raw record carries
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	and `MAX_BUF`; no fairness or stack-depth guarantee is claimed.
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	routed to #298 option 2+1
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	**P297/§18.5 historical supersession:** the P297 current-tree
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	P300 supersedes the current-tree receive readings and changes
campaignP300LimitsSupersession	bench/results/campaign-p300-df0a20b.md	fq	**EL8 baseline note:** EL8 reports the same pre-existing changed-path list on the
ifaceRecvEager	docs/interface.md	fq	On the no-controls owner-lane direct path and the carried compiled pinned-body awaited shape, already-buffered bytes or observed EOF settle inline through the internal `np_ctx_owner_read_buffered` export with no per-request `OwnerStop` registration/commit, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item, or native read registration
ifaceRecvInternal	docs/interface.md	fq	The internal compiler-lowering helper for the carried no-controls awaited shape falls back to `(PinnedConn.route c).awaitOp`; no existing public API, signature, awaitability row, typed outcome, field or consumer semantics changes, while the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability row or effect verb and is excluded by EN1, with classifier groups and awaitability rows unchanged
ifaceRecvInternal	docs/interface.md	fq	The internal compiler-lowering helper for the carried awaited shape falls back to `(PinnedConn.route c).awaitOp`; no existing public API, signature, awaitability row, typed outcome, field or consumer semantics changes, while the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability row or effect verb and is excluded by EN1, with classifier groups and awaitability rows unchanged
interfaceSocketOwnershipP300	docs/interface.md	fq	for a carried no-controls awaited receive, the internal eager-buffered helper described above first drains any pending connection-private lookahead (`takeLookahead`) in stream order, then attempts the owner-lane eager buffered take and falls back to `(PinnedConn.route c).awaitOp`
asyncRecvInternal	docs/async-guide.md	fq	and on the carried connection with default controls (no deadline, no stop) is recognized by an internal compiler-lowering helper that first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the owner-lane eager buffered receive and falls back to `(PinnedConn.route c).awaitOp`
asyncRecvInternal	docs/async-guide.md	fq	and on the carried connection is recognized by an internal compiler-lowering helper that first drains any pending connection-private lookahead (`takeLookahead`) in stream order and then attempts the owner-lane eager buffered receive and falls back to `(PinnedConn.route c).awaitOp`
asyncRecvEager	docs/async-guide.md	fq	On the eager buffered path, already-buffered bytes or observed EOF settle inline on the owner lane through `np_ctx_owner_read_buffered` with no per-request `OwnerStop` registration/commit, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item, or native read registration, and first EOF before EOF observation falls back while repeated EOF is eager.
design04RecvEager	docs/design/04-pinning.md	fq	On the no-controls owner-lane direct path and the carried compiled awaited shape, already-buffered bytes or observed EOF settle inline through `np_ctx_owner_read_buffered`
design06RecvEager	docs/design/06-io-and-timers.md	fq	On the no-controls owner-lane direct path and the carried compiled awaited shape, already-buffered bytes or observed EOF settle inline through `np_ctx_owner_read_buffered`
specRecvWithRowEager	docs/design/12-machine-spec.md	fq	is recognized on the carried connection with default controls by an internal compiler-lowering helper that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`) and falls back to `(PinnedConn.route c).awaitOp`
specRecvAsyncRowEager	docs/design/12-machine-spec.md	fq	is recognized on the carried connection by an internal compiler-lowering helper that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`) and falls back to `(PinnedConn.route c).awaitOp`
specRecvStatusEager	docs/design/12-machine-spec.md	fq	with an internal compiler-lowering helper for the carried no-controls awaited shape that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`)
specRecvStatusEager	docs/design/12-machine-spec.md	fq	with an internal compiler-lowering helper for the carried awaited shape that first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive (`np_ctx_owner_read_buffered`)
decisionsP300Note	docs/decisions.md	fq	**Later state — pinned receive eager/fallback lowering exception (P300).**
decisionsP300Note	docs/decisions.md	fq	private lowering-time helpers recognize a carried no-controls operand of either `awaitOp` spelling and emit the internal pure-headed `PinnedConnEagerAwaitPlan` helpers
decisionsP300Note	docs/decisions.md	fq	No existing public API/signature/typed-outcome/field or consumer semantic change is made; the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) adds no type attribute, effect verb, awaitability table row, classifier-recognized top-level name or generated declaration and is excluded by EN1, with classifier groups and awaitability rows unchanged
decisionsP300Note	docs/design/14-direct-machine-fast-path.md	fq	No existing public API/signature/typed-outcome/field or consumer semantic change is made; the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability table row or effect verb and is excluded by EN1, and no classifier-recognized top-level name or generated declaration name is added; classifier groups stay the existing 15 `Runtime` and 6 `Async` names, and `docs/interface.md` awaitability rows are unchanged.
decisionsP300Note	docs/design/14-direct-machine-fast-path.md	fq	This exception changes no authoring syntax, awaitability table row, classifier group, generated declaration family or public API; CPS/reference semantics, the VM interpreter, `LeanIn/Task/Sync.lean` and the native sync core are unchanged.
agentsP300Record	AGENTS.md	fq	The P300 paired callgrind measurement record is `bench/results/callgrind-p300-df0a20b.txt` with sidecar `bench/results/campaign-p300-df0a20b.md`
agentsP300Record	AGENTS.md	fq	produced on measured runtime `df0a20b826bbed3242a86c0f5bbd783fe651447f` against measured base `f9f2456d9c563628c08cf2b2bd275c703e232d55` by standalone per-side build/compile staging plus 46 direct `valgrind --tool=callgrind --quiet` runs in fresh processes under external `<scratch>` (the sidecar carries the exact commands, load snapshots and staging).
agentsP300Record	AGENTS.md	fq	The `OWN14` deterministic callgrind selector (`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN14`) separately recomputes the same slope/probe assertions on the tree with its own fresh runs.
agentsP300Record	AGENTS.md	fq	46 `P300-RUN` rows
agentsP300Record	AGENTS.md	fq	noWallTimeClaim=1` and `noThresholdRatio=1
readmeP300Summary	README.md	fq	The owner-lane no-controls eager receive/settlement fast path is implemented on the existing direct pinned receive APIs (`PinnedConn.recvOnDeliverRoute`, `recv?`, `recvWithPinned` default controls, `recvWith?` default controls, `recvAsync`, `recvTimeout`, `recvTimeoutAfterSubmit`) and the compiled pinned-body awaited `PinnedConn.recvWith?`/`PinnedConn.recvAsync` shape on the carried connection: every `PinnedConn` receive surface first drains any pending connection-private lookahead (`takeLookahead`) in stream order when the eager gate admits the path; the owner-lane eager buffered take (`Io.ownerBufferedRead`, the internal `np_ctx_owner_read_buffered` export) is then attempted only by the surfaces that use it (`recv?`, `recvOnDeliverRoute`, `recvAsync`, `recvTimeout`, `recvTimeoutAfterSubmit`, the default no-deadline direct `recvWithPinned`/`recvWith?` path, and the compiled eager await helpers), while `recv` and `recvOnRegistered` drain lookahead and settle it inline without the owner-buffered take
readmeP300Summary	README.md	fq	[`bench/results/callgrind-p300-df0a20b.txt`](bench/results/callgrind-p300-df0a20b.txt) with sidecar [`bench/results/campaign-p300-df0a20b.md`](bench/results/campaign-p300-df0a20b.md)
readmeP300Summary	README.md	fq	no wall-time, throughput, ratio or threshold claim
perfP302Heading	docs/PERFORMANCE.md	fxq	## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)
perfP302HeadingUnique	docs/PERFORMANCE.md	count1	## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)
perfP302Order	docs/PERFORMANCE.md	perforder	ordering P280<P292<O290<P295<P297<P300<P302<A255<sec21<sec22
perfP302MeasuredCommit	docs/PERFORMANCE.md	fq	04014d249e25f75430a60b20ac71ec0012ad2f0a
perfP302BaseCommit	docs/PERFORMANCE.md	fq	13f76e660bbb507f457554f43a2f143ff64610a5
perfP302Provenance	docs/PERFORMANCE.md	fq	Host snapshot collected on 2026-12-23T00:15:34Z UTC
perfP302Slopes	docs/PERFORMANCE.md	fq	normalized wrapper-symbol slope sums are `0` at head
perfP302Slopes	docs/PERFORMANCE.md	fq	np_owner_lane_cell_mark_on_publish
perfP302Limits	docs/PERFORMANCE.md	fq	No zero-allocation arbitrary `Pinned` do-sequence or representation/compiler lowering
perfP302Decision	docs/PERFORMANCE.md	fq	**Decision:** keep the bounded internal fast paths
ifaceP302Heading	docs/interface.md	fq	**Bounded client-Pinned internal fast paths (issue #302).**
ifaceP302Send	docs/interface.md	fq	attempt one owner-lane eager write through the existing `Io.ownerWritePlan`
ifaceP302Recv	docs/interface.md	fq	allocating one `Task.Join` and one spawned read when a read must start
ifaceP302Occupied	docs/interface.md	fq	an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
ifaceP302Limits	docs/interface.md	fq	no fully ticket/route/stop/`Join`/`Cancel`-free pinned client read/write
pconnP302Heading	docs/pinned-conn.md	fxq	## Bounded client-Pinned internal fast paths (issue #302)
pconnP302Mutex	docs/pinned-conn.md	fq	the `PinnedClient` lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
asyncP302Heading	docs/async-guide.md	fq	### Bounded client-Pinned internal fast paths (issue #302)
asyncP302Limits	docs/async-guide.md	fq	No zero-allocation arbitrary `Pinned` do-sequence
transportP302Heading	docs/transport.md	fq	**The owner-pinned client's bounded fast paths (issue #302).**
transportP302Limits	docs/transport.md	fq	no fully ticket/route/stop/`Join`/`Cancel`-free pinned client read/write
design06P302Heading	docs/design/06-io-and-timers.md	fq	**Bounded client-Pinned fast paths (issue #302).**
design13P302Heading	docs/design/13-runtime-contract.md	fq	**Bounded client-Pinned internal fast paths (issue #302).**
decisionsP302Note	docs/decisions.md	fq	**Later additive note — bounded client-Pinned internal fast paths (issue #302).**
readmeP302Summary	README.md	fq	The bounded client-Pinned internal fast-path slice (issue #302) is implemented
agentsP302Record	AGENTS.md	fq	The P302 bounded client-Pinned fast-path record is in `docs/PERFORMANCE.md`
OWN11_FIELDS_EOF

    local rec="record:pinnedOwnerLane|case=OWN11"
    for key in "${OWN11_KEYS[@]}"; do
      rec="$rec|$key=${own11_val[$key]}"
    done
    rec="$rec|done=1"
    printf '%s\n' "$rec" >"$own11_tmp/record"
    own11_load_record "$own11_tmp/record" OWN11

    for key in "${OWN11_KEYS[@]}"; do
      if [ "${own11_val[$key]}" -ne 1 ]; then
        own11_assertion_failed "$key=0: documentation claim does not hold" \
          "claim: ${own11_fail[$key]}"
      fi
    done

    [ "${own11_record##*|}" = "done=1" ] ||
      own11_assertion_failed "done=1 is not set" "record: [$own11_record]"
    printf '%s\n' "$own11_record"
    exit 0
  }

  own11_main "$@"
  exit 0
fi
readonly watchdog="${LEANIN_PINNED_OWNER_LANE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_OWNER_LANE_BUILD_WATCHDOG:-1800}"
readonly measure_watchdog="${LEANIN_PINNED_OWNER_LANE_MEASURE_WATCHDOG:-600}"

case "$scenario" in
  OWN1a | OWN1b | OWN1c | OWN1d | OWN1e | OWN1f | OWN2a | OWN2b | OWN2c | OWN3a | OWN3b | OWN3c | OWN4a | OWN4b | OWN5 | OWN6 | OWN7 | OWN9 | OWN10 | OWN12 | OWN13 | OWN14) ;;
  *)
    printf 'setup error: usage: %s OWN1a|OWN1b|OWN1c|OWN1d|OWN1e|OWN1f|OWN2a|OWN2b|OWN2c|OWN3a|OWN3b|OWN3c|OWN4a|OWN4b|OWN5|OWN6|OWN7|OWN8|OWN9|OWN10|OWN11|OWN12|OWN13|OWN14\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-owner-lane-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-owner-lane-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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

readonly -a OWN1A_KEYS=(
  acceptedLoop metric0Tid ownerTid liftTid continuationTid value
  cellBefore cellAfter continuationCell actRuns sentHex sentLen peerHex peerLen peerEof done
)
readonly -a OWN1B_KEYS=(
  ownerTid metric0Tid actRuns caught caughtKind caughtText postLiftRuns
  sentHex sentLen peerHex peerLen peerEof done
)
readonly -a OWN1C_KEYS=(
  ownerTid metric0Tid preRuns preValue closed postResult postErrKind
  postErrIsConnClosed postErrText postActRuns done
)
readonly -a OWN1D_KEYS=(
  callerTid worker1Tid
  startSettlement startLiftTid startContTid startValue startCell startActRuns startThrowRuns
  startCaughtKind startCaughtText
  startOnSettlement startOnLiftTid startOnContTid startOnValue startOnCell startOnActRuns startOnThrowRuns
  startOnCaughtKind startOnCaughtText done
)
readonly -a OWN1E_KEYS=(
  ownerTid metric0Tid preActRuns stopActRuns refusedActRuns routeKind routeText done
)
readonly -a OWN1F_KEYS=(
  ownerTid metric0Tid closed preActRuns postActRuns routeKind routeText done
)
readonly -a OWN2A_KEYS=(
  ownerTid callerTid resumeTid1 resumeTid2 dataClass dataHex dataLen dataSize dataCount lateClass
  lateHex lateLen lateCount firstCountAfterLate exit done
)
readonly -a OWN2B_KEYS=(
  callerTid eofOwnerTid eofResumeTid eofClass eofErrKind eofCount eofExit resetOwnerTid
  resetResumeTid resetClass resetErrKind resetErrDetailLen resetCount resetExit done
)
readonly -a OWN2C_KEYS=(
  ownerTid metric0Tid foreignCallerTid foreignBodyTid foreignSettlement foreignClass foreignErrKind
  foreignErrDetailLen foreignCount peerSlotClosed ownerResumeTid ownerClass ownerHex ownerLen
  ownerSize ownerCount done
)
readonly -a OWN3A_KEYS=(
  swDataClass swDataHex swDataLen swDataCount swDataPendArmed swDataPendAfter swEofClass swEofCount
  swEofPendArmed swEofPendAfter swStallClass swStallErrKind swStallCount swStallPendArmed
  swStallPendAfter swStallAfterLate scDataClass scDataHex scDataLen scDataCount scDataPendArmed
  scDataPendAfter scEofClass scEofCount scEofPendArmed scEofPendAfter scStallClass scStallErrKind
  scStallCount scStallPendArmed scStallPendAfter scStallAfterLate ndDataClass ndDataHex ndDataLen
  ndDataCount ndDataPendArmed ndDataPendAfter done
)
readonly -a OWN3B_KEYS=(
  tokPendArmed tokWaiterArmed tokClass tokErrKind tokErrDetailLen tokCount tokWaiterAfterCancel
  tokPendAfterCancel tokPendAfter tokWaiterAfter tokAfterLate cellPendArmed cellWaiterArmed
  cellWaiterBefore cellClass cellErrKind cellErrDetailLen cellCount cellTokenUnset cellPendAfter
  cellWaiterAfter cellAfterLate readyPendArmed readyWaiterArmed readyClass readyErrKind
  readyErrDetailLen readyCount readyTokenSet readyWaiterDone readyPendDone rwPendArmed
  rwWaiterArmed rwClass rwHex rwLen rwSize rwCount rwPendAfter rwWaiterAfterResult
  rwWaiterAfterStop rwPendDone rwAfterStop done
)
readonly -a OWN3C_KEYS=(
  readyClass readyErrKind readyErrDetailLen readyCount readyPendArmed readyWaiterArmed
  readyPendAfter readyWaiterAfter readyAdvanceMoved stopPendArmed stopWaiterArmed stopClass
  stopErrKind stopErrDetailLen stopCount stopPendAfterCancel stopWaiterAfterCancel stopAdvanceAfter
  stopAfterLate deadlinePendArmed deadlineWaiterArmed deadlineClass deadlineErrKind
  deadlineErrDetailLen deadlineCount deadlinePendAfter deadlineWaiterAfter deadlineAdvanceMoved
  deadlineAfterLate deadlineAdvanceAfterLate deadlineWaiterAfterStop deadlineStopCount done
)
readonly -a OWN4A_KEYS=(
  ownerTid callerTid fastResumeTid1 fastResumeTid2 fastParkedClass fastParkedErrKind
  fastParkedErrDetailLen fastParkedCount fastReadyClass fastReadyErrKind fastReadyErrDetailLen
  fastReadyCount fastReadyPend fastAfterLate fastExit genResumeTid1 genResumeTid2 genPendArmed
  genWaiterArmed genPendAfterCancel genWaiterAfterCancel genStopTokenUnset genAdvanceAfterCancel
  genParkedClass genParkedErrKind genParkedErrDetailLen genParkedCount genPendAfter genWaiterAfter
  genAfterLate genReadyClass genReadyErrKind genReadyErrDetailLen genReadyCount genReadyPend
  genExit rwResumeTid rwClass rwHex rwLen rwSize rwCount rwTokenSet rwCountAfterCancel rwExit done
)
readonly -a OWN4B_KEYS=(
  ownerTid callerTid parkedResumeTid parkedClass parkedErrKind parkedErrDetailLen parkedCount
  parkedPendAfter parkedLateWrite parkedExit readyResumeTid readyClass readyErrKind
  readyErrDetailLen readyCount readyPendArmed readyWaiterArmed readyExit takePendArmed
  takeWaiterArmed takeResumeTid takeClass takeErrKind takeErrDetailLen takeCount
  takePendAfterCancel takeWaiterAfterCancel takeStopTokenSet takeCtxTokenSet takePendAfter
  takeWaiterAfter takeAdvanceAfter takeLateWrite takeExit explResumeTid explClass explErrKind
  explErrDetailLen explCount explPendAfter explExit rwResumeTid rwClass rwHex rwLen rwSize rwCount
  rwAfterClose rwExit done
)
readonly -a OWN5_KEYS=(
  emptyCallerTid emptyOwnerTid emptyByteResult emptyByteCount emptyByteContTid
  emptyVecResult emptyVecCount emptyVecContTid emptyPeerHex emptyPeerLen
  emptyPeerEof emptyExit ownerTid metric0Tid foreignSettlement
  foreignCallerTid foreignBodyTid foreignContTid foreignCount foreignNonEmptyResult
  foreignNonEmptyErrKind foreignNonEmptyDetailLen foreignEmptyByteResult
  foreignEmptyByteErrKind foreignEmptyByteDetailLen foreignVectoredResult
  foreignVectoredErrKind foreignVectoredDetailLen foreignEmptyChunksResult
  foreignEmptyChunksErrKind foreignEmptyChunksDetailLen zeroChunkResult
  zeroChunkCount zeroChunkContTid send1Result send1Count send1ContTid send1Hex
  send1Len sendAllResult sendAllCount sendAllContTid sendAllHex sendAllLen
  ownerByteEmptyResult ownerByteEmptyCount ownerByteEmptyContTid ownerVecEmptyResult
  ownerVecEmptyCount ownerVecEmptyContTid send1CountAfterLater sendAllCountAfterLater
  peerHex peerLen peerEof done
)
readonly -a OWN6_KEYS=(
  closeCallerTid closeOwnerTid closeExit closeByteResult closeByteErrKind
  closeByteDetailLen closeAllResult closeAllErrKind closeAllDetailLen
  closeEmptyByteResult closeEmptyChunksResult closePeerHex closePeerLen closePeerEof
  stopOwnerTid stopMetricTid stopSendStarted stopFence stopRouteKind stopRouteText
  cancelOwnerTid cancelMetricTid cancelParkedResult cancelParkedErrKind
  cancelParkedDetailLen cancelParkedCount cancelParkedContTid cancelReadyResult
  cancelReadyErrKind cancelReadyDetailLen cancelReadyCount cancelReadyContTid
  cancelParentResume cancelParentResumeTid cancelParkedCountAfterReady
  cancelParkedCountFinal cancelReadyCountFinal cancelDone done
)
readonly -a OWN7_KEYS=(
  vecCallerTid vecOwnerTid vecSentHex vecSentLen vecResult vecCount vecContTid
  vecPeerHex vecPeerLen vecPeerEof vecExit dropOwnerTid dropMetricTid dropSentLen
  dropSentHeadHex dropSentTailHex dropSentUniform dropResult dropCount dropContTid
  dropAllocRuns dropPeerLen dropPeerHeadHex dropPeerTailHex dropPeerUniform
  dropParentResume dropParentResumeTid dropCountFinal dropDone nativeOwnerTid
  nativeMetricTid nativeSentLen nativeSentHeadHex nativeSentTailHex nativeSentUniform
  nativeResult nativeErrKind nativeDetailLen nativeCount nativeContTid
  nativeParentResume nativeParentResumeTid nativePeerLen nativePeerHeadHex
  nativePeerTailHex nativePeerUniform nativeLateFence nativeCountFinal nativeDone done
)
readonly -a OWN9_KEYS=(
  ownerTid metric0Tid foreignSettlement foreignCallerTid foreignBodyTid foreignCount
  foreignNonEmptyResult foreignNonEmptyErrKind foreignNonEmptyDetailLen
  foreignEmptyByteResult foreignEmptyByteErrKind foreignEmptyByteDetailLen
  foreignVectoredResult foreignVectoredErrKind foreignVectoredDetailLen
  foreignEmptyChunksResult foreignEmptyChunksErrKind foreignEmptyChunksDetailLen
  zeroChunkResult zeroChunkCount zeroChunkContTid
  emptyByteResult emptyByteCount emptyByteContTid
  directSendResult directSendCount directSendContTid directSendHex directSendLen
  directSendAllResult directSendAllCount directSendAllContTid directSendAllHex
  directSendAllLen pinnedSendResult pinnedSendCount pinnedSendContTid pinnedSendHex
  pinnedSendLen pinnedSendAllResult pinnedSendAllCount pinnedSendAllContTid
  pinnedSendAllHex pinnedSendAllLen peerHex peerLen peerEof
  directSendCountAfterLater directSendAllCountAfterLater
  pinnedSendCountAfterLater pinnedSendAllCountAfterLater done
)
readonly -a OWN10_KEYS=(
  ownerTid metric0Tid foreignSettlement foreignCallerTid foreignBodyTid foreignCount
  foreignNonEmptyResult foreignNonEmptyErrKind foreignNonEmptyDetailLen
  foreignEmptyByteResult foreignEmptyByteErrKind foreignEmptyByteDetailLen
  foreignVectoredResult foreignVectoredErrKind foreignVectoredDetailLen
  foreignEmptyChunksResult foreignEmptyChunksErrKind foreignEmptyChunksDetailLen
  zeroChunkResult zeroChunkCount zeroChunkContTid
  emptyByteResult emptyByteCount emptyByteContTid
  vecResult vecCount vecContTid vecSentHex vecSentLen vecPeerHex vecPeerLen
  vecPeerEof vecCountAfterLater
  closeCallerTid closeOwnerTid
  closeResult closeErrKind closeDetailLen
  closeAllResult closeAllErrKind closeAllDetailLen
  closeEmptyByteResult closeEmptyChunksResult closePeerHex closePeerLen closePeerEof
  stopOwnerTid stopMetricTid stopSendStarted stopFence stopRouteKind stopRouteText
  cancelOwnerTid cancelMetricTid
  cancelResult cancelErrKind cancelDetailLen cancelCount cancelContTid
  cancelSentLen cancelSentHeadHex cancelSentTailHex cancelSentUniform
  cancelPeerLen cancelPeerHeadHex cancelPeerTailHex cancelPeerUniform
  cancelParentResume cancelParentResumeTid cancelLateFence cancelCountFinal
  cancelDone done
)
readonly -a OWN12_KEYS=(
  routeOwnerTid routeExactTid routeShortTid routeEofTid
  routeExactClass routeExactHex routeExactLen routeExactSize routeExactCount
  routeShortClass routeShortHex routeShortLen routeShortSize routeShortCount
  routeEofClass routeEofCount
  recvQOwnerTid recvQData1Tid recvQData2Tid recvQEofTid
  recvQData1Class recvQData1Hex recvQData1Len recvQData1Size recvQData1Count
  recvQData2Class recvQData2Hex recvQData2Len recvQData2Size recvQData2Count
  recvQEofClass recvQEofCount
  withPOwnerTid withPData1Tid withPData2Tid withPEofTid
  withPData1Class withPData1Hex withPData1Len withPData1Size withPData1Count
  withPLateStopTokenSet withPData1CountAfterStop
  withPData2Class withPData2Hex withPData2Len withPData2Size withPData2Count
  withPEofClass withPEofCount
  withQOwnerTid withQData1Tid withQData2Tid withQEofTid
  withQData1Class withQData1Hex withQData1Len withQData1Size withQData1Count
  withQData2Class withQData2Hex withQData2Len withQData2Size withQData2Count
  withQEofClass withQEofCount
  asyncOwnerTid asyncData1Tid asyncData2Tid asyncEofTid
  asyncData1Class asyncData1Hex asyncData1Len asyncData1Size asyncData1Count
  asyncData2Class asyncData2Hex asyncData2Len asyncData2Size asyncData2Count
  asyncEofClass asyncEofCount
  closeOwnerTid closeClass closeErrKind closeDetailLen closeCount
  stopOwnerTid stopClass stopErrKind stopDetailLen stopCount
  cancelOwnerTid cancelClass cancelErrKind cancelDetailLen cancelCount cancelTokenSet
  keepClass keepHex keepLen keepSize keepCount keepTid
  withQCancelClass withQCancelErrKind withQCancelDetailLen withQCancelCount
  foreignOwnerTid foreignCallerTid foreignBodyTid foreignSettlement foreignClass
  foreignErrKind foreignDetailLen foreignCount done
)
readonly -a OWN13_KEYS=(
  routeOwnerTid routeWarmClass routeExactTid routeExactClass routeExactHex routeExactLen
  routeExactSize routeExactDelta routeShortTid routeShortClass routeShortHex routeShortLen
  routeShortSize routeShortDelta routeEofTid routeEofClass routeEofDelta
  recvQOwnerTid recvQWarmClass recvQData1Tid recvQData1Class recvQData1Hex recvQData1Len
  recvQData1Size recvQData1Delta recvQData2Tid recvQData2Class recvQData2Hex recvQData2Len
  recvQData2Size recvQData2Delta recvQEofTid recvQEofClass recvQEofDelta
  withPOwnerTid withPWarmClass withPData1Tid withPData1Class withPData1Hex withPData1Len
  withPData1Size withPData1Delta withPData2Tid withPData2Class withPData2Hex withPData2Len
  withPData2Size withPData2Delta withPEofTid withPEofClass withPEofDelta withPEofAgainClass
  withPEofAgainDelta
  withQOwnerTid withQData1Tid withQData1Class withQData1Hex withQData1Len withQData1Size
  withQData2Tid withQData2Class withQData2Hex withQData2Len withQData2Size withQEofTid
  withQEofClass
  asyncOwnerTid asyncData1Tid asyncData1Class asyncData1Hex asyncData1Len asyncData1Size
  asyncData2Tid asyncData2Class asyncData2Hex asyncData2Len asyncData2Size asyncEofTid
  asyncEofClass
  fallbackOwnerTid fallbackClass fallbackHex fallbackLen fallbackSize fallbackDelta
  fallbackFence
  controlsOwnerTid controlsClass controlsErrKind controlsDetailLen controlsDelta
  controlsRetainTid controlsRetainClass controlsRetainHex controlsRetainLen controlsRetainSize
  controlsRetainDelta
  closedOwnerTid closedClass closedErrKind closedDetailLen closedDelta
  foreignOwnerTid foreignCallerTid foreignBodyTid foreignSettlement foreignClass foreignErrKind
  foreignDetailLen
  compiledWithN1OwnerTid compiledWithN1WarmClass compiledWithN1Tid compiledWithN1Class
  compiledWithN1Hex compiledWithN1Len compiledWithN1Size compiledWithN1Delta
  compiledWithN1EofClass compiledWithN1EofDelta compiledWithN1EofAgainClass
  compiledWithN1EofAgainDelta
  compiledWithN4OwnerTid compiledWithN4WarmClass compiledWithN4Tid compiledWithN4Class
  compiledWithN4Hex compiledWithN4Len compiledWithN4Size compiledWithN4Delta
  compiledWithN4EofClass compiledWithN4EofDelta compiledWithN4EofAgainClass
  compiledWithN4EofAgainDelta
  compiledAsyncN1OwnerTid compiledAsyncN1WarmClass compiledAsyncN1Tid compiledAsyncN1Class
  compiledAsyncN1Hex compiledAsyncN1Len compiledAsyncN1Size compiledAsyncN1Delta
  compiledAsyncN1EofClass compiledAsyncN1EofDelta compiledAsyncN1EofAgainClass
  compiledAsyncN1EofAgainDelta
  compiledAsyncN4OwnerTid compiledAsyncN4WarmClass compiledAsyncN4Tid compiledAsyncN4Class
  compiledAsyncN4Hex compiledAsyncN4Len compiledAsyncN4Size compiledAsyncN4Delta
  compiledAsyncN4EofClass compiledAsyncN4EofDelta compiledAsyncN4EofAgainClass
  compiledAsyncN4EofAgainDelta
  compiledCtrlOwnerTid compiledCtrlWarmClass compiledCtrlClass compiledCtrlErrKind
  compiledCtrlDetailLen compiledCtrlDelta compiledCtrlTid compiledCtrlRetainClass
  compiledCtrlRetainHex compiledCtrlRetainLen compiledCtrlRetainSize compiledCtrlRetainDelta
  compiledFbOwnerTid compiledFbTid compiledFbClass compiledFbHex compiledFbLen
  compiledFbSize compiledFbDelta compiledFbFence
  lowerOwnerTid lowerWarmClass lowerStoredTid lowerStoredClass lowerStoredHex
  lowerStoredLen lowerStoredSize lowerStoredDelta lowerAliasedTid lowerAliasedClass
  lowerAliasedHex lowerAliasedLen lowerAliasedSize lowerAliasedDelta lowerAscribedTid
  lowerAscribedClass lowerAscribedHex lowerAscribedLen lowerAscribedSize lowerAscribedDelta
  lowerDiffPcTid lowerDiffPcClass lowerDiffPcHex lowerDiffPcLen lowerDiffPcSize
  lowerDiffPcDelta
  done
)
readonly -a OWN14_KEYS=(
  eagerModes probeRecords slopePairs fallbackControls helperPositive ownerReadZero
  forbiddenZero wrapperFloorRecorded done
)

case "$scenario" in
  OWN1a) scenario_keys=("${OWN1A_KEYS[@]}") ;;
  OWN1b) scenario_keys=("${OWN1B_KEYS[@]}") ;;
  OWN1c) scenario_keys=("${OWN1C_KEYS[@]}") ;;
  OWN1d) scenario_keys=("${OWN1D_KEYS[@]}") ;;
  OWN1e) scenario_keys=("${OWN1E_KEYS[@]}") ;;
  OWN1f) scenario_keys=("${OWN1F_KEYS[@]}") ;;
  OWN2a) scenario_keys=("${OWN2A_KEYS[@]}") ;;
  OWN2b) scenario_keys=("${OWN2B_KEYS[@]}") ;;
  OWN2c) scenario_keys=("${OWN2C_KEYS[@]}") ;;
  OWN3a) scenario_keys=("${OWN3A_KEYS[@]}") ;;
  OWN3b) scenario_keys=("${OWN3B_KEYS[@]}") ;;
  OWN3c) scenario_keys=("${OWN3C_KEYS[@]}") ;;
  OWN4a) scenario_keys=("${OWN4A_KEYS[@]}") ;;
  OWN4b) scenario_keys=("${OWN4B_KEYS[@]}") ;;
  OWN5) scenario_keys=("${OWN5_KEYS[@]}") ;;
  OWN6) scenario_keys=("${OWN6_KEYS[@]}") ;;
  OWN7) scenario_keys=("${OWN7_KEYS[@]}") ;;
  OWN9) scenario_keys=("${OWN9_KEYS[@]}") ;;
  OWN10) scenario_keys=("${OWN10_KEYS[@]}") ;;
  OWN12) scenario_keys=("${OWN12_KEYS[@]}") ;;
  OWN13) scenario_keys=("${OWN13_KEYS[@]}") ;;
  OWN14) scenario_keys=("${OWN14_KEYS[@]}") ;;
esac

check_nat() {
  local key="$1" v
  v="$(field "$record" "$key")"
  is_nat "$v" || setup_error "record field '$key' is not decimal: [$v]" "record=[$record]"
}

check_nat_or_none() {
  local key="$1" v
  v="$(field "$record" "$key")"
  if [ "$v" != "none" ]; then
    is_nat "$v" || setup_error "record field '$key' is neither none nor decimal: [$v]" "record=[$record]"
  fi
}

check_hex() {
  local key="$1" v
  v="$(field "$record" "$key")"
  case "$v" in
    *[!0-9a-f]*) setup_error "record field '$key' is not lower-case hexadecimal: [$v]" "record=[$record]" ;;
  esac
}

check_text() {
  local key="$1" v
  v="$(field "$record" "$key")"
  case "$v" in
    *'|'* | *$'\n'*) setup_error "record field '$key' contains a pipe or newline" "record=[$record]" ;;
  esac
}

check_kind() {
  local key="$1"
  case "$(field "$record" "$key")" in
    none | userError | other) ;;
    *) setup_error "record field '$key' is not none|userError|other" "record=[$record]" ;;
  esac
}

check_class() {
  local key="$1"
  case "$(field "$record" "$key")" in
    data | eof | none | error) ;;
    *) setup_error "record field '$key' is not data|eof|none|error" "record=[$record]" ;;
  esac
}

check_err_kind() {
  local key="$1"
  case "$(field "$record" "$key")" in
    none | connect | dns | deadline | cancelled | busy | closed | io) ;;
    *) setup_error "record field '$key' is not a receive error kind" "record=[$record]" ;;
  esac
}

check_exit() {
  local key="$1"
  case "$(field "$record" "$key")" in
    done | lost | refused) ;;
    *) setup_error "record field '$key' is not done|lost|refused" "record=[$record]" ;;
  esac
}

check_settlement() {
  local key="$1"
  case "$(field "$record" "$key")" in
    none | refused | completed | failed | cancelled | laneStopped) ;;
    *) setup_error "record field '$key' is not a pinned-entry settlement" "record=[$record]" ;;
  esac
}

check_post_result() {
  local key="$1"
  case "$(field "$record" "$key")" in
    value | error | none) ;;
    *) setup_error "record field '$key' is not value|error|none" "record=[$record]" ;;
  esac
}

check_result() {
  local key="$1"
  case "$(field "$record" "$key")" in
    ok | error | none) ;;
    *) setup_error "record field '$key' is not ok|error|none" "record=[$record]" ;;
  esac
}

check_bit() {
  local key="$1"
  case "$(field "$record" "$key")" in
    0 | 1) ;;
    *) setup_error "record field '$key' is not 0|1" "record=[$record]" ;;
  esac
}

check_done() {
  [ "$(field "$record" done)" = "1" ] ||
    setup_error "record field 'done' is not 1" "record=[$record]"
}

validate_fields() {
  local case_id="$1" key
  case "$case_id" in
    OWN1a)
      for key in acceptedLoop metric0Tid ownerTid liftTid continuationTid value \
          cellBefore cellAfter continuationCell; do
        check_nat_or_none "$key"
      done
      for key in actRuns sentLen peerLen; do check_nat "$key"; done
      for key in sentHex peerHex; do check_hex "$key"; done
      check_bit peerEof
      check_done
      ;;
    OWN1b)
      for key in ownerTid metric0Tid; do check_nat_or_none "$key"; done
      for key in actRuns postLiftRuns sentLen peerLen; do check_nat "$key"; done
      check_bit caught
      check_kind caughtKind
      check_text caughtText
      for key in sentHex peerHex; do check_hex "$key"; done
      check_bit peerEof
      check_done
      ;;
    OWN1c)
      for key in ownerTid metric0Tid preValue; do check_nat_or_none "$key"; done
      for key in preRuns postActRuns; do check_nat "$key"; done
      check_bit closed
      check_post_result postResult
      check_kind postErrKind
      check_bit postErrIsConnClosed
      check_text postErrText
      check_done
      ;;
    OWN1d)
      for key in callerTid worker1Tid; do check_nat "$key"; done
      for key in startSettlement startOnSettlement; do check_settlement "$key"; done
      for key in startLiftTid startContTid startValue startCell \
          startOnLiftTid startOnContTid startOnValue startOnCell; do
        check_nat_or_none "$key"
      done
      for key in startActRuns startThrowRuns startOnActRuns startOnThrowRuns; do check_nat "$key"; done
      for key in startCaughtKind startOnCaughtKind; do check_kind "$key"; done
      for key in startCaughtText startOnCaughtText; do check_text "$key"; done
      check_done
      ;;
    OWN1e)
      for key in ownerTid metric0Tid; do check_nat_or_none "$key"; done
      for key in preActRuns stopActRuns refusedActRuns; do check_nat "$key"; done
      check_kind routeKind
      check_text routeText
      check_done
      ;;
    OWN1f)
      for key in ownerTid metric0Tid; do check_nat_or_none "$key"; done
      check_bit closed
      for key in preActRuns postActRuns; do check_nat "$key"; done
      check_kind routeKind
      check_text routeText
      check_done
      ;;
    OWN2a)
      for key in ownerTid callerTid resumeTid1 resumeTid2; do check_nat_or_none "$key"; done
      for key in dataClass lateClass; do check_class "$key"; done
      for key in dataHex lateHex; do check_hex "$key"; done
      for key in dataLen dataSize dataCount lateLen lateCount firstCountAfterLate; do
        check_nat "$key"
      done
      check_exit exit
      check_done
      ;;
    OWN2b)
      for key in callerTid eofOwnerTid eofResumeTid resetOwnerTid resetResumeTid; do
        check_nat_or_none "$key"
      done
      for key in eofClass resetClass; do check_class "$key"; done
      for key in eofErrKind resetErrKind; do check_err_kind "$key"; done
      for key in eofCount resetErrDetailLen resetCount; do check_nat "$key"; done
      for key in eofExit resetExit; do check_exit "$key"; done
      check_done
      ;;
    OWN2c)
      for key in ownerTid metric0Tid foreignCallerTid foreignBodyTid ownerResumeTid; do
        check_nat_or_none "$key"
      done
      check_settlement foreignSettlement
      for key in foreignClass ownerClass; do check_class "$key"; done
      check_err_kind foreignErrKind
      for key in foreignErrDetailLen foreignCount ownerLen ownerSize ownerCount; do
        check_nat "$key"
      done
      check_bit peerSlotClosed
      check_hex ownerHex
      check_done
      ;;
    OWN3a)
      for key in swDataClass swEofClass swStallClass scDataClass scEofClass scStallClass \
          ndDataClass; do
        check_class "$key"
      done
      for key in swDataHex scDataHex ndDataHex; do check_hex "$key"; done
      for key in swStallErrKind scStallErrKind; do check_err_kind "$key"; done
      for key in swDataLen swDataCount swDataPendArmed swDataPendAfter \
          swEofCount swEofPendArmed swEofPendAfter \
          swStallCount swStallPendArmed swStallPendAfter swStallAfterLate \
          scDataLen scDataCount scDataPendArmed scDataPendAfter \
          scEofCount scEofPendArmed scEofPendAfter \
          scStallCount scStallPendArmed scStallPendAfter scStallAfterLate \
          ndDataLen ndDataCount ndDataPendArmed ndDataPendAfter; do
        check_nat "$key"
      done
      check_done
      ;;
    OWN3b)
      for key in tokClass cellClass readyClass rwClass; do check_class "$key"; done
      for key in tokErrKind cellErrKind readyErrKind; do check_err_kind "$key"; done
      check_hex rwHex
      for key in cellTokenUnset readyTokenSet; do check_bit "$key"; done
      for key in tokPendArmed tokWaiterArmed tokErrDetailLen tokCount \
          tokWaiterAfterCancel tokPendAfterCancel tokPendAfter tokWaiterAfter tokAfterLate \
          cellPendArmed cellWaiterArmed cellWaiterBefore cellErrDetailLen cellCount \
          cellPendAfter cellWaiterAfter cellAfterLate \
          readyPendArmed readyWaiterArmed readyErrDetailLen readyCount \
          readyWaiterDone readyPendDone \
          rwPendArmed rwWaiterArmed rwLen rwSize rwCount rwPendAfter \
          rwWaiterAfterResult rwWaiterAfterStop rwPendDone rwAfterStop; do
        check_nat "$key"
      done
      check_done
      ;;
    OWN3c)
      for key in readyClass stopClass deadlineClass; do check_class "$key"; done
      for key in readyErrKind stopErrKind deadlineErrKind; do check_err_kind "$key"; done
      for key in readyAdvanceMoved stopAdvanceAfter deadlineAdvanceMoved \
          deadlineAdvanceAfterLate; do
        check_bit "$key"
      done
      for key in readyErrDetailLen readyCount readyPendArmed readyWaiterArmed \
          readyPendAfter readyWaiterAfter \
          stopPendArmed stopWaiterArmed stopErrDetailLen stopCount \
          stopPendAfterCancel stopWaiterAfterCancel stopAfterLate \
          deadlinePendArmed deadlineWaiterArmed deadlineErrDetailLen deadlineCount \
          deadlinePendAfter deadlineWaiterAfter deadlineAfterLate \
          deadlineWaiterAfterStop deadlineStopCount; do
        check_nat "$key"
      done
      check_done
      ;;
    OWN4a)
      for key in ownerTid callerTid fastResumeTid1 fastResumeTid2 genResumeTid1 genResumeTid2 \
          rwResumeTid; do
        check_nat_or_none "$key"
      done
      for key in fastParkedClass fastReadyClass genParkedClass genReadyClass rwClass; do
        check_class "$key"
      done
      for key in fastParkedErrKind fastReadyErrKind genParkedErrKind genReadyErrKind; do
        check_err_kind "$key"
      done
      check_hex rwHex
      for key in fastExit genExit rwExit; do check_exit "$key"; done
      for key in genStopTokenUnset genAdvanceAfterCancel rwTokenSet; do check_bit "$key"; done
      for key in fastParkedErrDetailLen fastParkedCount fastReadyErrDetailLen fastReadyCount \
          fastReadyPend fastAfterLate genPendArmed genWaiterArmed genPendAfterCancel \
          genWaiterAfterCancel genParkedErrDetailLen genParkedCount genPendAfter genWaiterAfter \
          genAfterLate genReadyErrDetailLen genReadyCount genReadyPend rwLen rwSize rwCount \
          rwCountAfterCancel; do
        check_nat "$key"
      done
      check_done
      ;;
    OWN4b)
      for key in ownerTid callerTid parkedResumeTid readyResumeTid takeResumeTid explResumeTid \
          rwResumeTid; do
        check_nat_or_none "$key"
      done
      for key in parkedClass readyClass takeClass explClass rwClass; do check_class "$key"; done
      for key in parkedErrKind readyErrKind takeErrKind explErrKind; do check_err_kind "$key"; done
      check_hex rwHex
      for key in parkedExit readyExit takeExit explExit rwExit; do check_exit "$key"; done
      for key in parkedLateWrite takeStopTokenSet takeCtxTokenSet takeAdvanceAfter \
          takeLateWrite; do
        check_bit "$key"
      done
      for key in parkedErrDetailLen parkedCount parkedPendAfter readyErrDetailLen readyCount \
          readyPendArmed readyWaiterArmed takePendArmed takeWaiterArmed takeErrDetailLen \
          takeCount takePendAfterCancel takeWaiterAfterCancel takePendAfter takeWaiterAfter \
          explErrDetailLen explCount explPendAfter rwLen rwSize rwCount rwAfterClose; do
        check_nat "$key"
      done
      check_done
      ;;
    OWN5)
      for key in emptyCallerTid emptyOwnerTid emptyByteContTid emptyVecContTid ownerTid \
          metric0Tid foreignCallerTid foreignBodyTid foreignContTid zeroChunkContTid \
          send1ContTid sendAllContTid ownerByteEmptyContTid ownerVecEmptyContTid; do
        check_nat_or_none "$key"
      done
      for key in emptyByteResult emptyVecResult foreignNonEmptyResult foreignEmptyByteResult \
          foreignVectoredResult foreignEmptyChunksResult zeroChunkResult send1Result \
          sendAllResult ownerByteEmptyResult ownerVecEmptyResult; do
        check_result "$key"
      done
      for key in foreignNonEmptyErrKind foreignEmptyByteErrKind foreignVectoredErrKind \
          foreignEmptyChunksErrKind; do
        check_err_kind "$key"
      done
      for key in emptyByteCount emptyVecCount foreignCount foreignNonEmptyDetailLen \
          foreignEmptyByteDetailLen foreignVectoredDetailLen foreignEmptyChunksDetailLen \
          zeroChunkCount send1Count sendAllCount ownerByteEmptyCount ownerVecEmptyCount \
          send1CountAfterLater sendAllCountAfterLater emptyPeerLen send1Len sendAllLen \
          peerLen; do
        check_nat "$key"
      done
      for key in emptyPeerHex send1Hex sendAllHex peerHex; do check_hex "$key"; done
      for key in emptyPeerEof peerEof; do check_bit "$key"; done
      check_exit emptyExit
      check_settlement foreignSettlement
      check_done
      ;;
    OWN6)
      for key in closeCallerTid closeOwnerTid stopOwnerTid stopMetricTid cancelOwnerTid \
          cancelMetricTid cancelParkedContTid cancelReadyContTid cancelParentResumeTid; do
        check_nat_or_none "$key"
      done
      for key in closeByteResult closeAllResult closeEmptyByteResult closeEmptyChunksResult \
          cancelParkedResult cancelReadyResult; do
        check_result "$key"
      done
      for key in closeByteErrKind closeAllErrKind cancelParkedErrKind cancelReadyErrKind; do
        check_err_kind "$key"
      done
      for key in closeByteDetailLen closeAllDetailLen closePeerLen cancelParkedDetailLen \
          cancelParkedCount cancelReadyDetailLen cancelReadyCount \
          cancelParkedCountAfterReady cancelParkedCountFinal cancelReadyCountFinal; do
        check_nat "$key"
      done
      for key in stopSendStarted stopFence cancelParentResume cancelDone closePeerEof; do
        check_bit "$key"
      done
      check_kind stopRouteKind
      check_text stopRouteText
      check_exit closeExit
      check_hex closePeerHex
      check_done
      ;;
    OWN9)
      for key in ownerTid metric0Tid foreignCallerTid foreignBodyTid zeroChunkContTid \
          emptyByteContTid directSendContTid directSendAllContTid pinnedSendContTid \
          pinnedSendAllContTid; do
        check_nat_or_none "$key"
      done
      check_settlement foreignSettlement
      for key in foreignNonEmptyResult foreignEmptyByteResult foreignVectoredResult \
          foreignEmptyChunksResult zeroChunkResult emptyByteResult directSendResult \
          directSendAllResult pinnedSendResult pinnedSendAllResult; do
        check_result "$key"
      done
      for key in foreignNonEmptyErrKind foreignEmptyByteErrKind foreignVectoredErrKind \
          foreignEmptyChunksErrKind; do
        check_err_kind "$key"
      done
      for key in foreignCount foreignNonEmptyDetailLen foreignEmptyByteDetailLen \
          foreignVectoredDetailLen foreignEmptyChunksDetailLen zeroChunkCount \
          emptyByteCount directSendCount directSendAllCount pinnedSendCount \
          pinnedSendAllCount directSendLen directSendAllLen pinnedSendLen \
          pinnedSendAllLen peerLen directSendCountAfterLater \
          directSendAllCountAfterLater pinnedSendCountAfterLater \
          pinnedSendAllCountAfterLater; do
        check_nat "$key"
      done
      for key in directSendHex directSendAllHex pinnedSendHex pinnedSendAllHex peerHex; do
        check_hex "$key"
      done
      check_bit peerEof
      check_done
      ;;
    OWN10)
      for key in ownerTid metric0Tid foreignCallerTid foreignBodyTid zeroChunkContTid \
          emptyByteContTid vecContTid closeCallerTid closeOwnerTid stopOwnerTid \
          stopMetricTid cancelOwnerTid cancelMetricTid cancelContTid \
          cancelParentResumeTid; do
        check_nat_or_none "$key"
      done
      check_settlement foreignSettlement
      for key in foreignNonEmptyResult foreignEmptyByteResult foreignVectoredResult \
          foreignEmptyChunksResult zeroChunkResult emptyByteResult vecResult \
          closeResult closeAllResult closeEmptyByteResult closeEmptyChunksResult \
          cancelResult; do
        check_result "$key"
      done
      for key in foreignNonEmptyErrKind foreignEmptyByteErrKind foreignVectoredErrKind \
          foreignEmptyChunksErrKind closeErrKind closeAllErrKind cancelErrKind; do
        check_err_kind "$key"
      done
      for key in foreignCount foreignNonEmptyDetailLen foreignEmptyByteDetailLen \
          foreignVectoredDetailLen foreignEmptyChunksDetailLen zeroChunkCount \
          emptyByteCount vecCount vecSentLen vecPeerLen vecCountAfterLater \
          closeDetailLen closeAllDetailLen closePeerLen cancelDetailLen \
          cancelCount cancelSentLen cancelPeerLen cancelCountFinal; do
        check_nat "$key"
      done
      for key in vecSentHex vecPeerHex closePeerHex cancelSentHeadHex \
          cancelSentTailHex cancelPeerHeadHex cancelPeerTailHex; do
        check_hex "$key"
      done
      for key in vecPeerEof stopSendStarted stopFence cancelSentUniform \
          cancelPeerUniform cancelParentResume cancelLateFence cancelDone; do
        check_bit "$key"
      done
      check_kind stopRouteKind
      check_text stopRouteText
      check_done
      ;;
    OWN12)
      for key in routeOwnerTid routeExactTid routeShortTid routeEofTid \
          recvQOwnerTid recvQData1Tid recvQData2Tid recvQEofTid \
          withPOwnerTid withPData1Tid withPData2Tid withPEofTid \
          withQOwnerTid withQData1Tid withQData2Tid withQEofTid \
          asyncOwnerTid asyncData1Tid asyncData2Tid asyncEofTid \
          closeOwnerTid stopOwnerTid cancelOwnerTid keepTid \
          foreignOwnerTid foreignCallerTid foreignBodyTid; do
        check_nat_or_none "$key"
      done
      for key in routeExactClass routeShortClass routeEofClass \
          recvQData1Class recvQData2Class recvQEofClass \
          withPData1Class withPData2Class withPEofClass \
          withQData1Class withQData2Class withQEofClass \
          asyncData1Class asyncData2Class asyncEofClass \
          closeClass stopClass cancelClass keepClass withQCancelClass foreignClass; do
        check_class "$key"
      done
      for key in closeErrKind stopErrKind cancelErrKind foreignErrKind withQCancelErrKind; do
        check_err_kind "$key"
      done
      for key in routeExactHex routeShortHex recvQData1Hex recvQData2Hex \
          withPData1Hex withPData2Hex withQData1Hex withQData2Hex \
          asyncData1Hex asyncData2Hex keepHex; do
        check_hex "$key"
      done
      for key in routeExactLen routeExactSize routeExactCount \
          routeShortLen routeShortSize routeShortCount routeEofCount \
          recvQData1Len recvQData1Size recvQData1Count \
          recvQData2Len recvQData2Size recvQData2Count recvQEofCount \
          withPData1Len withPData1Size withPData1Count withPData1CountAfterStop \
          withPData2Len withPData2Size withPData2Count withPEofCount \
          withQData1Len withQData1Size withQData1Count \
          withQData2Len withQData2Size withQData2Count withQEofCount \
          asyncData1Len asyncData1Size asyncData1Count \
          asyncData2Len asyncData2Size asyncData2Count asyncEofCount \
          closeDetailLen closeCount stopDetailLen stopCount \
          cancelDetailLen cancelCount keepLen keepSize keepCount \
          withQCancelDetailLen withQCancelCount foreignDetailLen foreignCount; do
        check_nat "$key"
      done
      check_bit withPLateStopTokenSet
      check_bit cancelTokenSet
      check_settlement foreignSettlement
      check_done
      ;;
    OWN13)
      for key in routeOwnerTid routeExactTid routeShortTid routeEofTid \
          recvQOwnerTid recvQData1Tid recvQData2Tid recvQEofTid \
          withPOwnerTid withPData1Tid withPData2Tid withPEofTid \
          withQOwnerTid withQData1Tid withQData2Tid withQEofTid \
          asyncOwnerTid asyncData1Tid asyncData2Tid asyncEofTid \
          fallbackOwnerTid controlsOwnerTid controlsRetainTid closedOwnerTid \
          foreignOwnerTid foreignCallerTid foreignBodyTid \
          compiledWithN1OwnerTid compiledWithN1Tid compiledWithN4OwnerTid compiledWithN4Tid \
          compiledAsyncN1OwnerTid compiledAsyncN1Tid compiledAsyncN4OwnerTid compiledAsyncN4Tid \
          compiledCtrlOwnerTid compiledCtrlTid compiledFbOwnerTid compiledFbTid \
          lowerOwnerTid lowerStoredTid lowerAliasedTid lowerAscribedTid lowerDiffPcTid; do
        check_nat_or_none "$key"
      done
      for key in routeWarmClass routeExactClass routeShortClass routeEofClass \
          recvQWarmClass recvQData1Class recvQData2Class recvQEofClass \
          withPWarmClass withPData1Class withPData2Class withPEofClass withPEofAgainClass \
          withQData1Class withQData2Class withQEofClass \
          asyncData1Class asyncData2Class asyncEofClass \
          fallbackClass controlsClass controlsRetainClass closedClass foreignClass \
          compiledWithN1WarmClass compiledWithN1Class compiledWithN1EofClass \
          compiledWithN1EofAgainClass compiledWithN4WarmClass compiledWithN4Class \
          compiledWithN4EofClass compiledWithN4EofAgainClass \
          compiledAsyncN1WarmClass compiledAsyncN1Class compiledAsyncN1EofClass \
          compiledAsyncN1EofAgainClass compiledAsyncN4WarmClass compiledAsyncN4Class \
          compiledAsyncN4EofClass compiledAsyncN4EofAgainClass \
          compiledCtrlWarmClass compiledCtrlClass compiledCtrlRetainClass compiledFbClass \
          lowerWarmClass lowerStoredClass lowerAliasedClass lowerAscribedClass \
          lowerDiffPcClass; do
        check_class "$key"
      done
      for key in controlsErrKind closedErrKind foreignErrKind compiledCtrlErrKind; do
        check_err_kind "$key"
      done
      for key in routeExactHex routeShortHex recvQData1Hex recvQData2Hex \
          withPData1Hex withPData2Hex withQData1Hex withQData2Hex \
          asyncData1Hex asyncData2Hex fallbackHex controlsRetainHex \
          compiledWithN1Hex compiledWithN4Hex compiledAsyncN1Hex compiledAsyncN4Hex \
          compiledCtrlRetainHex compiledFbHex lowerStoredHex lowerAliasedHex \
          lowerAscribedHex lowerDiffPcHex; do
        check_hex "$key"
      done
      for key in routeExactLen routeExactSize routeExactDelta \
          routeShortLen routeShortSize routeShortDelta routeEofDelta \
          recvQData1Len recvQData1Size recvQData1Delta \
          recvQData2Len recvQData2Size recvQData2Delta recvQEofDelta \
          withPData1Len withPData1Size withPData1Delta \
          withPData2Len withPData2Size withPData2Delta withPEofDelta withPEofAgainDelta \
          withQData1Len withQData1Size withQData2Len withQData2Size \
          asyncData1Len asyncData1Size asyncData2Len asyncData2Size \
          fallbackLen fallbackSize fallbackDelta controlsDetailLen controlsDelta \
          controlsRetainLen controlsRetainSize controlsRetainDelta \
          closedDetailLen closedDelta foreignDetailLen \
          compiledWithN1Len compiledWithN1Size compiledWithN1Delta compiledWithN1EofDelta \
          compiledWithN1EofAgainDelta compiledWithN4Len compiledWithN4Size compiledWithN4Delta \
          compiledWithN4EofDelta compiledWithN4EofAgainDelta \
          compiledAsyncN1Len compiledAsyncN1Size compiledAsyncN1Delta \
          compiledAsyncN1EofDelta compiledAsyncN1EofAgainDelta compiledAsyncN4Len \
          compiledAsyncN4Size compiledAsyncN4Delta compiledAsyncN4EofDelta \
          compiledAsyncN4EofAgainDelta compiledCtrlDetailLen compiledCtrlDelta \
          compiledCtrlRetainLen compiledCtrlRetainSize compiledCtrlRetainDelta \
          compiledFbLen compiledFbSize compiledFbDelta \
          lowerStoredLen lowerStoredSize lowerStoredDelta lowerAliasedLen lowerAliasedSize \
          lowerAliasedDelta lowerAscribedLen lowerAscribedSize lowerAscribedDelta \
          lowerDiffPcLen lowerDiffPcSize lowerDiffPcDelta; do
        check_nat "$key"
      done
      check_bit fallbackFence
      check_bit compiledFbFence
      check_settlement foreignSettlement
      check_done
      ;;
    OWN14)
      for key in eagerModes probeRecords slopePairs fallbackControls; do
        check_nat "$key"
      done
      for key in helperPositive ownerReadZero forbiddenZero wrapperFloorRecorded; do
        check_bit "$key"
      done
      check_done
      ;;
    OWN7)
      for key in vecCallerTid vecOwnerTid vecContTid dropOwnerTid dropMetricTid \
          dropContTid dropParentResumeTid nativeOwnerTid nativeMetricTid nativeContTid \
          nativeParentResumeTid; do
        check_nat_or_none "$key"
      done
      for key in vecResult dropResult nativeResult; do check_result "$key"; done
      check_err_kind nativeErrKind
      for key in vecCount vecSentLen vecPeerLen dropSentLen dropCount dropAllocRuns \
          dropPeerLen dropCountFinal nativeSentLen nativeDetailLen nativeCount \
          nativePeerLen nativeCountFinal; do
        check_nat "$key"
      done
      for key in vecSentHex vecPeerHex dropSentHeadHex dropSentTailHex dropPeerHeadHex \
          dropPeerTailHex nativeSentHeadHex nativeSentTailHex nativePeerHeadHex \
          nativePeerTailHex; do
        check_hex "$key"
      done
      for key in vecPeerEof dropSentUniform dropParentResume dropPeerUniform dropDone \
          nativeSentUniform nativeParentResume nativePeerUniform nativeLateFence \
          nativeDone; do
        check_bit "$key"
      done
      check_exit vecExit
      check_done
      ;;
    *)
      setup_error "unknown scenario id: $case_id"
      ;;
  esac
}

# load_record_file <file> <case-id> <expected-key>...: exactly one stdout line carrying exactly one
# record:pinnedOwnerLane record for the case with the exact expected keys in order, a final done=1, and
# well-formed fields. A missing, repeated, extra or malformed record or field is a setup error.
load_record_file() {
  local file="$1" case_id="$2"
  shift 2
  local expected_keys=("$@")
  local -a lines tokens
  local i key tok
  [ -f "$file" ] || setup_error "stdout capture is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one stdout line, found ${#lines[@]}" "$(cat "$file")"
  local line="${lines[0]}"
  IFS='|' read -r -a tokens <<<"$line"
  [ "${tokens[0]:-}" = "record:pinnedOwnerLane" ] ||
    setup_error "record does not begin with record:pinnedOwnerLane" "record=[$line]"
  [ "${tokens[1]:-}" = "case=$case_id" ] ||
    setup_error "record does not carry case=$case_id" "record=[$line]"
  [ "${#tokens[@]}" -eq "$((2 + ${#expected_keys[@]}))" ] ||
    setup_error "record has ${#tokens[@]} members, expected $((2 + ${#expected_keys[@]}))" "record=[$line]"
  [ "${tokens[${#tokens[@]}-1]:-}" = "done=1" ] ||
    setup_error "record does not end with done=1" "record=[$line]"
  for i in "${!expected_keys[@]}"; do
    key="${expected_keys[$i]}"
    tok="${tokens[$((i + 2))]}"
    case "$tok" in
      "$key="*) ;;
      *) setup_error "record member $((i + 2)) is not a $key field" "record=[$line]" ;;
    esac
  done
  record="$line"
  validate_fields "$case_id"
}

record_loader_selftest() {
  local dir="$tmp/selftest" valid rc
  mkdir -p "$dir" || setup_error "cannot create the record-loader self-test directory"
  valid='record:pinnedOwnerLane|case=OWN1a|acceptedLoop=1|metric0Tid=1|ownerTid=1|liftTid=1|continuationTid=1|value=7|cellBefore=0|cellAfter=1|continuationCell=1|actRuns=1|sentHex=4142|sentLen=2|peerHex=4142|peerLen=2|peerEof=1|done=1'

  local expect
  selftest_case() {
    local file="$1" desc="$2" expect="$3" rc
    ( load_record_file "$file" OWN1a "${OWN1A_KEYS[@]}" ) >/dev/null 2>&1
    rc=$?
    if [ "$expect" = "reject" ]; then
      [ "$rc" -eq 2 ] ||
        setup_error "record-loader self-test: $desc was not rejected with exit 2 (got $rc)"
    else
      [ "$rc" -eq 0 ] ||
        setup_error "record-loader self-test: $desc was rejected with exit $rc"
    fi
  }

  printf '%s\n' "$valid" >"$dir/valid"
  selftest_case "$dir/valid" "a well-formed record" accept

  : >"$dir/missing_record"
  selftest_case "$dir/missing_record" "a missing record" reject

  printf '%s\n%s\n' "$valid" "$valid" >"$dir/repeated_record"
  selftest_case "$dir/repeated_record" "a repeated record" reject

  printf '%s\nextra\n' "$valid" >"$dir/extra_line"
  selftest_case "$dir/extra_line" "an extra stdout line" reject

  printf '%s\n' "${valid/|value=7/}" >"$dir/missing_key"
  selftest_case "$dir/missing_key" "a missing key" reject

  printf '%s\n' "$valid|extra=1" >"$dir/extra_key"
  selftest_case "$dir/extra_key" "an extra key" reject

  printf '%s\n' "${valid/value=7/value=7|value=7}" >"$dir/repeated_key"
  selftest_case "$dir/repeated_key" "a repeated key" reject

  printf '%s\n' "${valid/acceptedLoop=1|metric0Tid=1/metric0Tid=1|acceptedLoop=1}" >"$dir/out_of_order"
  selftest_case "$dir/out_of_order" "keys out of order" reject

  printf '%s\n' "${valid/actRuns=1/actRuns=abc}" >"$dir/malformed_nat"
  selftest_case "$dir/malformed_nat" "a non-decimal counter" reject

  printf '%s\n' "${valid/actRuns=1/actRuns=none}" >"$dir/malformed_counter_none"
  selftest_case "$dir/malformed_counter_none" "none for a required counter" reject

  printf '%s\n' "${valid/sentHex=4142/sentHex=4A}" >"$dir/malformed_hex_upper"
  selftest_case "$dir/malformed_hex_upper" "upper-case hex" reject

  printf '%s\n' "${valid/sentHex=4142/sentHex=41zz}" >"$dir/malformed_hex_digits"
  selftest_case "$dir/malformed_hex_digits" "non-hex digits" reject

  printf '%s\n' "${valid/peerEof=1/peerEof=2}" >"$dir/malformed_bit"
  selftest_case "$dir/malformed_bit" "a bit outside 0|1" reject

  printf '%s\n' "${valid/done=1/done=0}" >"$dir/malformed_done"
  selftest_case "$dir/malformed_done" "done other than 1" reject

  printf '%s\n' "${valid/|done=1/}" >"$dir/missing_done"
  selftest_case "$dir/missing_done" "a missing done member" reject

  printf '%s\n' "${valid/case=OWN1a/case=OWN1b}" >"$dir/wrong_case"
  selftest_case "$dir/wrong_case" "a wrong case id" reject

  printf '%s\n' "${valid/record:pinnedOwnerLane/record:pinnedOwnerLaneX}" >"$dir/bad_prefix"
  selftest_case "$dir/bad_prefix" "a wrong prefix" reject

  printf '%s\n' "${valid/value=7/value=7$'\n'extra}" >"$dir/embedded_newline"
  selftest_case "$dir/embedded_newline" "an embedded newline" reject

  printf '%s\n' "${valid/|value=7/|value=7|}" >"$dir/empty_member"
  selftest_case "$dir/empty_member" "an extra empty member" reject

  own2_mk_record() {
    local case_id="$1"
    shift
    local out="record:pinnedOwnerLane|case=$case_id" key val
    for key in "$@"; do
      case "$key" in
        *Class) val=data ;;
        *ErrKind) val=none ;;
        exit | *Exit) val=done ;;
        *Settlement) val=completed ;;
        *Hex) val=4142 ;;
        rwWaiterAfterResult) val=1 ;;
        *Result) val=ok ;;
        *Kind) val=userError ;;
        peerSlotClosed | cellTokenUnset | readyTokenSet | genStopTokenUnset | \
          genAdvanceAfterCancel | readyAdvanceMoved | stopAdvanceAfter | deadlineAdvanceMoved | \
          deadlineAdvanceAfterLate | rwTokenSet | parkedLateWrite | takeStopTokenSet | \
          takeCtxTokenSet | takeAdvanceAfter | takeLateWrite) val=1 ;;
        *) val=1 ;;
      esac
      out="$out|$key=$val"
    done
    printf '%s\n' "$out"
  }

  selftest_new_case() {
    local case_id="$1" file="$2" desc="$3" expect="$4" rc
    local -a keys
    case "$case_id" in
      OWN2a) keys=("${OWN2A_KEYS[@]}") ;;
      OWN2b) keys=("${OWN2B_KEYS[@]}") ;;
      OWN2c) keys=("${OWN2C_KEYS[@]}") ;;
      OWN3a) keys=("${OWN3A_KEYS[@]}") ;;
      OWN3b) keys=("${OWN3B_KEYS[@]}") ;;
      OWN3c) keys=("${OWN3C_KEYS[@]}") ;;
      OWN4a) keys=("${OWN4A_KEYS[@]}") ;;
      OWN4b) keys=("${OWN4B_KEYS[@]}") ;;
      OWN5) keys=("${OWN5_KEYS[@]}") ;;
      OWN6) keys=("${OWN6_KEYS[@]}") ;;
      OWN7) keys=("${OWN7_KEYS[@]}") ;;
      OWN9) keys=("${OWN9_KEYS[@]}") ;;
      OWN10) keys=("${OWN10_KEYS[@]}") ;;
      OWN12) keys=("${OWN12_KEYS[@]}") ;;
      OWN13) keys=("${OWN13_KEYS[@]}") ;;
      OWN14) keys=("${OWN14_KEYS[@]}") ;;
    esac
    ( load_record_file "$file" "$case_id" "${keys[@]}" ) >/dev/null 2>&1
    rc=$?
    if [ "$expect" = "reject" ]; then
      [ "$rc" -eq 2 ] ||
        setup_error "record-loader self-test: $desc was not rejected with exit 2 (got $rc)"
    else
      [ "$rc" -eq 0 ] ||
        setup_error "record-loader self-test: $desc was rejected with exit $rc"
    fi
  }

  local nid nkeys nvalid valid2 valid3 valid4
  for nid in OWN2a OWN2b OWN2c OWN3a OWN3b OWN3c OWN4a OWN4b; do
    case "$nid" in
      OWN2a) nkeys=("${OWN2A_KEYS[@]}") ;;
      OWN2b) nkeys=("${OWN2B_KEYS[@]}") ;;
      OWN2c) nkeys=("${OWN2C_KEYS[@]}") ;;
      OWN3a) nkeys=("${OWN3A_KEYS[@]}") ;;
      OWN3b) nkeys=("${OWN3B_KEYS[@]}") ;;
      OWN3c) nkeys=("${OWN3C_KEYS[@]}") ;;
      OWN4a) nkeys=("${OWN4A_KEYS[@]}") ;;
      OWN4b) nkeys=("${OWN4B_KEYS[@]}") ;;
    esac
    own2_mk_record "$nid" "${nkeys[@]}" >"$dir/valid_$nid"
    selftest_new_case "$nid" "$dir/valid_$nid" "a well-formed $nid record" accept
  done

  valid2="$(cat "$dir/valid_OWN2a")"
  valid3="$(cat "$dir/valid_OWN2b")"
  valid4="$(cat "$dir/valid_OWN2c")"

  printf '%s\n' "${valid2/dataClass=data/dataClass=bogus}" >"$dir/new_bad_class"
  selftest_new_case OWN2a "$dir/new_bad_class" "a wrong Class on a new case" reject

  printf '%s\n' "${valid3/eofErrKind=none/eofErrKind=bogus}" >"$dir/new_bad_err_kind"
  selftest_new_case OWN2b "$dir/new_bad_err_kind" "a wrong ErrKind on a new case" reject

  printf '%s\n' "${valid2/exit=done/exit=bogus}" >"$dir/new_bad_exit"
  selftest_new_case OWN2a "$dir/new_bad_exit" "a wrong Exit on a new case" reject

  printf '%s\n' "${valid3/case=OWN2b/case=OWN2a}" >"$dir/new_wrong_case"
  selftest_new_case OWN2b "$dir/new_wrong_case" "a wrong case id on a new case" reject

  printf '%s\n' "$valid2|extra=1" >"$dir/new_extra_key"
  selftest_new_case OWN2a "$dir/new_extra_key" "an extra key on a new case" reject

  printf '%s\n' "${valid2/|dataHex=4142/}" >"$dir/new_missing_key"
  selftest_new_case OWN2a "$dir/new_missing_key" "a missing key on a new case" reject

  printf '%s\n' "${valid2/|lateCount=1/|lateCount=1|lateCount=1}" >"$dir/new_repeated_key"
  selftest_new_case OWN2a "$dir/new_repeated_key" "a repeated key on a new case" reject

  printf '%s\n' "${valid4/peerSlotClosed=1/peerSlotClosed=2}" >"$dir/new_bad_bit"
  selftest_new_case OWN2c "$dir/new_bad_bit" "an out-of-domain bit on a new case" reject

  local nid newkeys valid5 valid6 valid7 valid9 valid10 valid12 valid13 valid14
  local -a newkeys
  for nid in OWN5 OWN6 OWN7 OWN9 OWN10 OWN12 OWN13 OWN14; do
    case "$nid" in
      OWN5) newkeys=("${OWN5_KEYS[@]}") ;;
      OWN6) newkeys=("${OWN6_KEYS[@]}") ;;
      OWN7) newkeys=("${OWN7_KEYS[@]}") ;;
      OWN9) newkeys=("${OWN9_KEYS[@]}") ;;
      OWN10) newkeys=("${OWN10_KEYS[@]}") ;;
      OWN12) newkeys=("${OWN12_KEYS[@]}") ;;
      OWN13) newkeys=("${OWN13_KEYS[@]}") ;;
      OWN14) newkeys=("${OWN14_KEYS[@]}") ;;
    esac
    own2_mk_record "$nid" "${newkeys[@]}" >"$dir/valid_$nid"
    selftest_new_case "$nid" "$dir/valid_$nid" "a well-formed $nid record" accept
  done
  valid5="$(cat "$dir/valid_OWN5")"
  valid6="$(cat "$dir/valid_OWN6")"
  valid7="$(cat "$dir/valid_OWN7")"
  valid9="$(cat "$dir/valid_OWN9")"
  valid10="$(cat "$dir/valid_OWN10")"
  valid12="$(cat "$dir/valid_OWN12")"
  valid13="$(cat "$dir/valid_OWN13")"
  valid14="$(cat "$dir/valid_OWN14")"

  printf '%s\n' "${valid5/emptyByteResult=ok/emptyByteResult=bogus}" >"$dir/own5_bad_result"
  selftest_new_case OWN5 "$dir/own5_bad_result" "a wrong Result on OWN5" reject
  printf '%s\n' "${valid5/foreignNonEmptyErrKind=none/foreignNonEmptyErrKind=bogus}" >"$dir/own5_bad_err_kind"
  selftest_new_case OWN5 "$dir/own5_bad_err_kind" "a wrong ErrKind on OWN5" reject
  printf '%s\n' "${valid5/emptyExit=done/emptyExit=bogus}" >"$dir/own5_bad_exit"
  selftest_new_case OWN5 "$dir/own5_bad_exit" "a wrong Exit on OWN5" reject
  printf '%s\n' "${valid5/case=OWN5/case=OWN6}" >"$dir/own5_wrong_case"
  selftest_new_case OWN5 "$dir/own5_wrong_case" "a wrong case id on OWN5" reject
  printf '%s\n' "$valid5|extra=1" >"$dir/own5_extra_key"
  selftest_new_case OWN5 "$dir/own5_extra_key" "an extra key on OWN5" reject
  printf '%s\n' "${valid5/|emptyVecCount=1/}" >"$dir/own5_missing_key"
  selftest_new_case OWN5 "$dir/own5_missing_key" "a missing key on OWN5" reject
  printf '%s\n' "${valid5/|send1Count=1/|send1Count=1|send1Count=1}" >"$dir/own5_repeated_key"
  selftest_new_case OWN5 "$dir/own5_repeated_key" "a repeated key on OWN5" reject
  printf '%s\n' "${valid5/emptyPeerEof=1/emptyPeerEof=2}" >"$dir/own5_bad_bit"
  selftest_new_case OWN5 "$dir/own5_bad_bit" "an out-of-domain bit on OWN5" reject

  printf '%s\n' "${valid6/closeByteResult=ok/closeByteResult=bogus}" >"$dir/own6_bad_result"
  selftest_new_case OWN6 "$dir/own6_bad_result" "a wrong Result on OWN6" reject
  printf '%s\n' "${valid6/closeByteErrKind=none/closeByteErrKind=bogus}" >"$dir/own6_bad_err_kind"
  selftest_new_case OWN6 "$dir/own6_bad_err_kind" "a wrong ErrKind on OWN6" reject
  printf '%s\n' "${valid6/closeExit=done/closeExit=bogus}" >"$dir/own6_bad_exit"
  selftest_new_case OWN6 "$dir/own6_bad_exit" "a wrong Exit on OWN6" reject
  printf '%s\n' "${valid6/case=OWN6/case=OWN5}" >"$dir/own6_wrong_case"
  selftest_new_case OWN6 "$dir/own6_wrong_case" "a wrong case id on OWN6" reject
  printf '%s\n' "$valid6|extra=1" >"$dir/own6_extra_key"
  selftest_new_case OWN6 "$dir/own6_extra_key" "an extra key on OWN6" reject
  printf '%s\n' "${valid6/|cancelParkedCount=1/}" >"$dir/own6_missing_key"
  selftest_new_case OWN6 "$dir/own6_missing_key" "a missing key on OWN6" reject
  printf '%s\n' "${valid6/|stopFence=1/|stopFence=1|stopFence=1}" >"$dir/own6_repeated_key"
  selftest_new_case OWN6 "$dir/own6_repeated_key" "a repeated key on OWN6" reject
  printf '%s\n' "${valid6/stopFence=1/stopFence=2}" >"$dir/own6_bad_bit"
  selftest_new_case OWN6 "$dir/own6_bad_bit" "an out-of-domain bit on OWN6" reject

  printf '%s\n' "${valid7/vecResult=ok/vecResult=bogus}" >"$dir/own7_bad_result"
  selftest_new_case OWN7 "$dir/own7_bad_result" "a wrong Result on OWN7" reject
  printf '%s\n' "${valid7/nativeErrKind=none/nativeErrKind=bogus}" >"$dir/own7_bad_err_kind"
  selftest_new_case OWN7 "$dir/own7_bad_err_kind" "a wrong ErrKind on OWN7" reject
  printf '%s\n' "${valid7/vecExit=done/vecExit=bogus}" >"$dir/own7_bad_exit"
  selftest_new_case OWN7 "$dir/own7_bad_exit" "a wrong Exit on OWN7" reject
  printf '%s\n' "${valid7/case=OWN7/case=OWN6}" >"$dir/own7_wrong_case"
  selftest_new_case OWN7 "$dir/own7_wrong_case" "a wrong case id on OWN7" reject
  printf '%s\n' "$valid7|extra=1" >"$dir/own7_extra_key"
  selftest_new_case OWN7 "$dir/own7_extra_key" "an extra key on OWN7" reject
  printf '%s\n' "${valid7/|dropCount=1/}" >"$dir/own7_missing_key"
  selftest_new_case OWN7 "$dir/own7_missing_key" "a missing key on OWN7" reject
  printf '%s\n' "${valid7/|dropAllocRuns=1/|dropAllocRuns=1|dropAllocRuns=1}" >"$dir/own7_repeated_key"
  selftest_new_case OWN7 "$dir/own7_repeated_key" "a repeated key on OWN7" reject
  printf '%s\n' "${valid7/vecPeerEof=1/vecPeerEof=2}" >"$dir/own7_bad_bit"
  selftest_new_case OWN7 "$dir/own7_bad_bit" "an out-of-domain bit on OWN7" reject

  printf '%s\n' "${valid9/foreignNonEmptyResult=ok/foreignNonEmptyResult=bogus}" >"$dir/own9_bad_result"
  selftest_new_case OWN9 "$dir/own9_bad_result" "a wrong Result on OWN9" reject
  printf '%s\n' "${valid9/foreignNonEmptyErrKind=none/foreignNonEmptyErrKind=bogus}" >"$dir/own9_bad_err_kind"
  selftest_new_case OWN9 "$dir/own9_bad_err_kind" "a wrong ErrKind on OWN9" reject
  printf '%s\n' "${valid9/case=OWN9/case=OWN8}" >"$dir/own9_wrong_case"
  selftest_new_case OWN9 "$dir/own9_wrong_case" "a wrong case id on OWN9" reject
  printf '%s\n' "$valid9|extra=1" >"$dir/own9_extra_key"
  selftest_new_case OWN9 "$dir/own9_extra_key" "an extra key on OWN9" reject
  printf '%s\n' "${valid9/|directSendHex=4142/}" >"$dir/own9_missing_key"
  selftest_new_case OWN9 "$dir/own9_missing_key" "a missing key on OWN9" reject
  printf '%s\n' "${valid9/|directSendResult=ok/|directSendResult=ok|directSendResult=ok}" >"$dir/own9_repeated_key"
  selftest_new_case OWN9 "$dir/own9_repeated_key" "a repeated key on OWN9" reject
  printf '%s\n' "${valid9/|ownerTid=1|metric0Tid=1/|metric0Tid=1|ownerTid=1}" >"$dir/own9_reordered_key"
  selftest_new_case OWN9 "$dir/own9_reordered_key" "out-of-order keys on OWN9" reject
  printf '%s\n' "${valid9/peerEof=1/peerEof=2}" >"$dir/own9_bad_bit"
  selftest_new_case OWN9 "$dir/own9_bad_bit" "an out-of-domain bit on OWN9" reject
  printf '%s\n' "${valid9/directSendHex=4142/directSendHex=41zz}" >"$dir/own9_bad_hex"
  selftest_new_case OWN9 "$dir/own9_bad_hex" "a non-hex digit on OWN9" reject

  printf '%s\n' "${valid10/vecResult=ok/vecResult=bogus}" >"$dir/own10_bad_result"
  selftest_new_case OWN10 "$dir/own10_bad_result" "a wrong Result on OWN10" reject
  printf '%s\n' "${valid10/closeErrKind=none/closeErrKind=bogus}" >"$dir/own10_bad_err_kind"
  selftest_new_case OWN10 "$dir/own10_bad_err_kind" "a wrong ErrKind on OWN10" reject
  printf '%s\n' "${valid10/case=OWN10/case=OWN9}" >"$dir/own10_wrong_case"
  selftest_new_case OWN10 "$dir/own10_wrong_case" "a wrong case id on OWN10" reject
  printf '%s\n' "$valid10|extra=1" >"$dir/own10_extra_key"
  selftest_new_case OWN10 "$dir/own10_extra_key" "an extra key on OWN10" reject
  printf '%s\n' "${valid10/|cancelCount=1/}" >"$dir/own10_missing_key"
  selftest_new_case OWN10 "$dir/own10_missing_key" "a missing key on OWN10" reject
  printf '%s\n' "${valid10/|vecContTid=1/|vecContTid=1|vecContTid=1}" >"$dir/own10_repeated_key"
  selftest_new_case OWN10 "$dir/own10_repeated_key" "a repeated key on OWN10" reject
  printf '%s\n' "${valid10/|ownerTid=1|metric0Tid=1/|metric0Tid=1|ownerTid=1}" >"$dir/own10_reordered_key"
  selftest_new_case OWN10 "$dir/own10_reordered_key" "out-of-order keys on OWN10" reject
  printf '%s\n' "${valid10/cancelSentUniform=1/cancelSentUniform=2}" >"$dir/own10_bad_bit"
  selftest_new_case OWN10 "$dir/own10_bad_bit" "an out-of-domain bit on OWN10" reject
  printf '%s\n' "${valid10/foreignNonEmptyResult=ok/foreignNonEmptyResult=error}" >"$dir/own10_valid_error"
  selftest_new_case OWN10 "$dir/own10_valid_error" "a valid error Result on OWN10" accept

  printf '%s\n' "${valid12/routeExactClass=data/routeExactClass=bogus}" >"$dir/own12_bad_class"
  selftest_new_case OWN12 "$dir/own12_bad_class" "a wrong Class on OWN12" reject
  printf '%s\n' "${valid12/closeErrKind=none/closeErrKind=bogus}" >"$dir/own12_bad_err_kind"
  selftest_new_case OWN12 "$dir/own12_bad_err_kind" "a wrong ErrKind on OWN12" reject
  printf '%s\n' "${valid12/foreignSettlement=completed/foreignSettlement=bogus}" >"$dir/own12_bad_settlement"
  selftest_new_case OWN12 "$dir/own12_bad_settlement" "a wrong Settlement on OWN12" reject
  printf '%s\n' "${valid12/case=OWN12/case=OWN9}" >"$dir/own12_wrong_case"
  selftest_new_case OWN12 "$dir/own12_wrong_case" "a wrong case id on OWN12" reject
  printf '%s\n' "$valid12|extra=1" >"$dir/own12_extra_key"
  selftest_new_case OWN12 "$dir/own12_extra_key" "an extra key on OWN12" reject
  printf '%s\n' "${valid12/|routeExactCount=1/}" >"$dir/own12_missing_key"
  selftest_new_case OWN12 "$dir/own12_missing_key" "a missing key on OWN12" reject
  printf '%s\n' "${valid12/|routeExactCount=1/|routeExactCount=1|routeExactCount=1}" >"$dir/own12_repeated_key"
  selftest_new_case OWN12 "$dir/own12_repeated_key" "a repeated key on OWN12" reject
  printf '%s\n' "${valid12/|routeOwnerTid=1|routeExactTid=1/|routeExactTid=1|routeOwnerTid=1}" >"$dir/own12_reordered_key"
  selftest_new_case OWN12 "$dir/own12_reordered_key" "out-of-order keys on OWN12" reject
  printf '%s\n' "${valid12/withPLateStopTokenSet=1/withPLateStopTokenSet=2}" >"$dir/own12_bad_bit"
  selftest_new_case OWN12 "$dir/own12_bad_bit" "an out-of-domain bit on OWN12" reject
  printf '%s\n' "${valid12/routeExactHex=4142/routeExactHex=41zz}" >"$dir/own12_bad_hex"
  selftest_new_case OWN12 "$dir/own12_bad_hex" "a non-hex digit on OWN12" reject

  printf '%s\n' "${valid13/routeExactClass=data/routeExactClass=bogus}" >"$dir/own13_bad_class"
  selftest_new_case OWN13 "$dir/own13_bad_class" "a wrong Class on OWN13" reject
  printf '%s\n' "${valid13/closedErrKind=none/closedErrKind=bogus}" >"$dir/own13_bad_err_kind"
  selftest_new_case OWN13 "$dir/own13_bad_err_kind" "a wrong ErrKind on OWN13" reject
  printf '%s\n' "${valid13/fallbackFence=1/fallbackFence=2}" >"$dir/own13_bad_bit"
  selftest_new_case OWN13 "$dir/own13_bad_bit" "an out-of-domain bit on OWN13" reject
  printf '%s\n' "${valid13/routeExactHex=4142/routeExactHex=41zz}" >"$dir/own13_bad_hex"
  selftest_new_case OWN13 "$dir/own13_bad_hex" "a non-hex digit on OWN13" reject
  printf '%s\n' "${valid13/routeExactLen=1/routeExactLen=abc}" >"$dir/own13_bad_nat"
  selftest_new_case OWN13 "$dir/own13_bad_nat" "a non-decimal counter on OWN13" reject
  printf '%s\n' "${valid13/case=OWN13/case=OWN12}" >"$dir/own13_wrong_case"
  selftest_new_case OWN13 "$dir/own13_wrong_case" "a wrong case id on OWN13" reject
  printf '%s\n' "$valid13|extra=1" >"$dir/own13_extra_key"
  selftest_new_case OWN13 "$dir/own13_extra_key" "an extra key on OWN13" reject
  printf '%s\n' "${valid13/|routeExactLen=1/}" >"$dir/own13_missing_key"
  selftest_new_case OWN13 "$dir/own13_missing_key" "a missing key on OWN13" reject
  printf '%s\n' "${valid13/|fallbackFence=1/|fallbackFence=1|fallbackFence=1}" >"$dir/own13_repeated_key"
  selftest_new_case OWN13 "$dir/own13_repeated_key" "a repeated key on OWN13" reject
  printf '%s\n' "${valid13/|routeOwnerTid=1|routeWarmClass=data/|routeWarmClass=data|routeOwnerTid=1}" >"$dir/own13_reordered_key"
  selftest_new_case OWN13 "$dir/own13_reordered_key" "out-of-order keys on OWN13" reject
  printf '%s\n' "${valid13/done=1/done=0}" >"$dir/own13_bad_done"
  selftest_new_case OWN13 "$dir/own13_bad_done" "done other than 1 on OWN13" reject
  printf '%s\n' "${valid13/compiledWithN1Class=data/compiledWithN1Class=bogus}" >"$dir/own13_bad_compiled_class"
  selftest_new_case OWN13 "$dir/own13_bad_compiled_class" "a wrong compiled Class on OWN13" reject
  printf '%s\n' "${valid13/compiledFbHex=4142/compiledFbHex=41zz}" >"$dir/own13_bad_compiled_hex"
  selftest_new_case OWN13 "$dir/own13_bad_compiled_hex" "a non-hex compiled hex on OWN13" reject
  printf '%s\n' "${valid13/compiledWithN1Delta=1/compiledWithN1Delta=abc}" >"$dir/own13_bad_compiled_nat"
  selftest_new_case OWN13 "$dir/own13_bad_compiled_nat" "a non-decimal compiled counter on OWN13" reject
  printf '%s\n' "${valid13/compiledFbFence=1/compiledFbFence=2}" >"$dir/own13_bad_compiled_bit"
  selftest_new_case OWN13 "$dir/own13_bad_compiled_bit" "an out-of-domain compiled bit on OWN13" reject
  printf '%s\n' "${valid13/|compiledWithN1Delta=1/}" >"$dir/own13_missing_compiled_key"
  selftest_new_case OWN13 "$dir/own13_missing_compiled_key" "a missing compiled key on OWN13" reject

  printf '%s\n' "${valid14/helperPositive=1/helperPositive=2}" >"$dir/own14_bad_bit"
  selftest_new_case OWN14 "$dir/own14_bad_bit" "an out-of-domain bit on OWN14" reject
  printf '%s\n' "${valid14/eagerModes=1/eagerModes=abc}" >"$dir/own14_bad_nat"
  selftest_new_case OWN14 "$dir/own14_bad_nat" "a non-decimal counter on OWN14" reject
  printf '%s\n' "${valid14/case=OWN14/case=OWN13}" >"$dir/own14_wrong_case"
  selftest_new_case OWN14 "$dir/own14_wrong_case" "a wrong case id on OWN14" reject
  printf '%s\n' "$valid14|extra=1" >"$dir/own14_extra_key"
  selftest_new_case OWN14 "$dir/own14_extra_key" "an extra key on OWN14" reject
  printf '%s\n' "${valid14/|slopePairs=1/}" >"$dir/own14_missing_key"
  selftest_new_case OWN14 "$dir/own14_missing_key" "a missing key on OWN14" reject
  printf '%s\n' "${valid14/|probeRecords=1/|probeRecords=1|probeRecords=1}" >"$dir/own14_repeated_key"
  selftest_new_case OWN14 "$dir/own14_repeated_key" "a repeated key on OWN14" reject
  printf '%s\n' "${valid14/|eagerModes=1|probeRecords=1/|probeRecords=1|eagerModes=1}" >"$dir/own14_reordered_key"
  selftest_new_case OWN14 "$dir/own14_reordered_key" "out-of-order keys on OWN14" reject
  printf '%s\n' "${valid14/done=1/done=0}" >"$dir/own14_bad_done"
  selftest_new_case OWN14 "$dir/own14_bad_done" "done other than 1 on OWN14" reject
}

assert_present() {
  local key="$1" what="$2" got
  got="$(field "$record" "$key")"
  [ "$got" != "none" ] ||
    assertion_failed "$what (field $key is none)" "record=[$record]"
}

assert_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(field "$record" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)" "record=[$record]"
}

assert_num_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(field "$record" "$key")"
  if [ "$got" = "none" ] || ! is_nat "$got"; then
    assertion_failed "$what (field $key=$got is not a present decimal)" "record=[$record]"
  fi
  [ "$got" -eq "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)" "record=[$record]"
}

assert_num_gt() {
  local key="$1" bound="$2" what="$3" got
  got="$(field "$record" "$key")"
  if [ "$got" = "none" ] || ! is_nat "$got"; then
    assertion_failed "$what (field $key=$got is not a present decimal)" "record=[$record]"
  fi
  [ "$got" -gt "$bound" ] ||
    assertion_failed "$what (field $key=$got, want > $bound)" "record=[$record]"
}

assert_num_lt() {
  local key="$1" bound="$2" what="$3" got
  got="$(field "$record" "$key")"
  if [ "$got" = "none" ] || ! is_nat "$got"; then
    assertion_failed "$what (field $key=$got is not a present decimal)" "record=[$record]"
  fi
  [ "$got" -lt "$bound" ] ||
    assertion_failed "$what (field $key=$got, want < $bound)" "record=[$record]"
}

assert_num_ne() {
  local k1="$1" k2="$2" what="$3" a b
  a="$(field "$record" "$k1")"
  b="$(field "$record" "$k2")"
  if [ "$a" = "none" ] || [ "$b" = "none" ] || ! is_nat "$a" || ! is_nat "$b"; then
    assertion_failed "$what (fields $k1=$a and $k2=$b are not both present decimals)" "record=[$record]"
  fi
  [ "$a" -ne "$b" ] ||
    assertion_failed "$what (field $k1=$a == $k2=$b)" "record=[$record]"
}

assert_same_num() {
  local k1="$1" k2="$2" what="$3" a b
  a="$(field "$record" "$k1")"
  b="$(field "$record" "$k2")"
  if [ "$a" = "none" ] || [ "$b" = "none" ] || ! is_nat "$a" || ! is_nat "$b"; then
    assertion_failed "$what (fields $k1=$a and $k2=$b are not both present decimals)" "record=[$record]"
  fi
  [ "$a" -eq "$b" ] ||
    assertion_failed "$what (field $k1=$a != $k2=$b)" "record=[$record]"
}

assert_field_eq() {
  local k1="$1" k2="$2" what="$3" a b
  a="$(field "$record" "$k1")"
  b="$(field "$record" "$k2")"
  [ "$a" = "$b" ] ||
    assertion_failed "$what (field $k1=$a != $k2=$b)" "record=[$record]"
}

assert_hex_len() {
  local hexkey="$1" lenkey="$2" what="$3" hex len
  hex="$(field "$record" "$hexkey")"
  len="$(field "$record" "$lenkey")"
  [ "${#hex}" -eq "$((2 * len))" ] ||
    assertion_failed "$what (${#hex} hex digits for $lenkey=$len)" "record=[$record]"
}

expected_hex_of() {
  printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'
}

expected_len_of() {
  printf '%s' "$1" | wc -c | tr -d ' '
}

assert_num_val_eq() {
  local what="$1" got="$2" want="$3"
  if [ "$got" = "" ] || ! is_nat "$got"; then
    assertion_failed "$what (value [$got] is not a present decimal)"
  fi
  [ "$got" -eq "$want" ] ||
    assertion_failed "$what (value $got, want $want)"
}

assert_str_val_eq() {
  local what="$1" got="$2" want="$3"
  [ "$got" = "$want" ] ||
    assertion_failed "$what (value [$got], want [$want])"
}

# Exact callgrind symbol-family queries used by OWN9/OWN10. A symbol or arc absent from a well-formed .cg
# file is the observed value 0, never a setup error; a missing, empty or malformed .cg file or an
# unresolved callgrind function id is a setup error (exit 2).
readonly -a CG_MUTEX_SYMBOLS=(
  l_Std_Mutex_new___redArg lean_io_basemutex_new lean_io_basemutex_lock
  lean_io_basemutex_unlock
)
readonly -a CG_CONDVAR_SYMBOLS=(
  lean_io_condvar_new lean_io_condvar_wait lean_io_condvar_notify_all
)
readonly -a CG_LOCK_EXTRA_SYMBOLS=(
  pthread_mutex_lock@@GLIBC_2.2.5 pthread_mutex_unlock@@GLIBC_2.2.5
  uv_mutex_lock
)
readonly -a CG_RAW_REG_SYMBOLS=(
  np_ctx_raw_register_t np_ctx_raw_register np_ctx_raw_take_t np_raw_take_t
)
readonly -a CG_DIRECT_SYMBOLS=(
  np_uv_ctx_write_t np_uv_ctx_writev_t np_ctx_direct_write np_ctx_direct_writev
  np_ctx_direct_register
)
readonly -a CG_STOP_SYMBOLS=(
  lp_leanin_LeanIn_Sched_Executor_OwnerStop_register___boxed
  lp_leanin_LeanIn_Sched_Executor_OwnerStop_commitOwner___boxed
  lp_leanin_LeanIn_Sched_Executor_OwnerStop_identifies___redArg
)
readonly -a CG_JOIN_SYMBOLS=(
  lp_leanin_LeanIn_Task_Join_new___redArg
  lp_leanin_LeanIn_Task_Join_resolveFirst___redArg
  lp_leanin___private_LeanIn_Task_Basic_0__LeanIn_Task_Join_deliverWaiters___redArg
)
readonly -a CG_RECV_DIRECT_SYMBOLS=(
  np_ctx_direct_read np_ctx_direct_take np_ctx_direct_register np_uv_ctx_read_t
  np_uv_ctx_write_t np_uv_ctx_writev_t np_ctx_direct_write np_ctx_direct_writev
)
readonly -a CG_FAST_WRITE_EXPORTS=(
  np_ctx_owner_try_write np_ctx_owner_try_writev uv_try_write
)
readonly -a CG_FAST_READ_EXPORTS=(
  np_ctx_owner_read_buffered np_ctx_owner_read np_ctx_owner_read_take np_uv_ctx_take_t
)
readonly -a CG_STOP_EXTRA_SYMBOLS=(
  lp_leanin_LeanIn_Sched_Executor_OwnerStop_register___redArg
  lp_leanin_LeanIn_Sched_Executor_OwnerStop_commitOwner___redArg
  lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_commitStopItemCore___redArg
  lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_onStopItem___redArg
)
readonly -a CG_LEAF_SYMBOLS=(
  lp_leanin_LeanIn_Runtime_Leaf_watchCancel
  lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel
)
readonly -a CG_CANCEL_SYMBOLS=(
  lp_leanin_LeanIn_Task_Cancel_new
  lp_leanin___private_LeanIn_Task_Basic_0__LeanIn_Task_Cancel_mint
)
readonly -a CG_JOIN_EXTRA_SYMBOLS=(
  lp_leanin_LeanIn_Task_Join_onReady___redArg
  lp_leanin_LeanIn_Task_Join_resolveFirst_x3f___redArg
  lp_leanin___private_LeanIn_Task_Basic_0__LeanIn_Task_Join_deliver___redArg
  lp_leanin___private_LeanIn_Task_Basic_0__LeanIn_Task_Join_retireEntries___redArg
  lp_leanin___private_LeanIn_Task_Basic_0__LeanIn_Task_Join_takeWaiters___redArg
)
readonly -a CG_PINNED_CELL_SYMBOLS=(
  np_pinned_cell_take
  np_pinned_cell_push_owner
  lp_leanin_LeanIn_Sched_Executor_pushPinnedOwnerRaw___redArg
  lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_popPinnedRaw___redArg
  lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_attemptPinned___redArg
)
readonly -a CG_ICF_MUTEX_SYMBOLS=(
  lp_leanin_Std_Mutex_atomically___at___00__private_LeanIn_Runtime_Io_0__LeanIn_Runtime_ProcessWaits_register_spec__0___redArg
  "lp_leanin_Std_Mutex_atomically___at___00__private_LeanIn_Runtime_Io_0__LeanIn_Runtime_ProcessWaits_register_spec__0___redArg'2"
  lp_leanin_Std_Mutex_atomically___at___00__private_LeanIn_Runtime_Io_0__LeanIn_Runtime_ProcessWaits_register_spec__0___boxed
)
readonly -a CG_DIRECT_EXTRA_SYMBOLS=(
  np_ctx_direct_take_all np_ctx_raw_take_all np_uv_ctx_events_ticketed
  np_uv_ctx_run_once_timeout np_uv_ctx_poll_status
)
readonly -a CG_WRAPPER_FLOOR_SYMBOLS=(
  lp_leanin_LeanIn_Runtime_PinnedConn_route
  lp_leanin_LeanIn_Runtime_Pinned_placeOn___redArg___lam__3
  lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_route___lam__6
  lp_leanin_LeanIn_Sched_Executor_OwnerStop_register___boxed
  lp_leanin_LeanIn_Sched_Executor_OwnerStop_commitOwner___boxed
  lp_leanin_LeanIn_Task_Cancel_new
  lp_leanin_LeanIn_Task_Join_new___redArg
)

cg_build_queries() {
  local qfile="$1" sym caller callee
  : >"$qfile" || setup_error "cannot create the callgrind query file: $qfile"
  for sym in "${CG_MUTEX_SYMBOLS[@]}" "${CG_CONDVAR_SYMBOLS[@]}" \
      "${CG_LOCK_EXTRA_SYMBOLS[@]}" "${CG_RAW_REG_SYMBOLS[@]}" \
      "${CG_DIRECT_SYMBOLS[@]}" "${CG_STOP_SYMBOLS[@]}" "${CG_STOP_EXTRA_SYMBOLS[@]}" \
      "${CG_JOIN_SYMBOLS[@]}" "${CG_JOIN_EXTRA_SYMBOLS[@]}" "${CG_LEAF_SYMBOLS[@]}" \
      "${CG_CANCEL_SYMBOLS[@]}" "${CG_PINNED_CELL_SYMBOLS[@]}" "${CG_ICF_MUTEX_SYMBOLS[@]}" \
      "${CG_DIRECT_EXTRA_SYMBOLS[@]}" "${CG_WRAPPER_FLOOR_SYMBOLS[@]}" \
      "${CG_RECV_DIRECT_SYMBOLS[@]}" "${CG_FAST_READ_EXPORTS[@]}" \
      np_ctx_owner_try_write np_ctx_owner_try_writev uv_try_write; do
    printf 'total\t%s\n' "$sym" >>"$qfile"
  done
  for caller in np_ctx_owner_try_write np_ctx_owner_try_writev; do
    for callee in malloc calloc realloc memcpy __memcpy_chk uv_mutex_lock uv_async_send; do
      printf 'arc\t%s\t%s\n' "$caller" "$callee" >>"$qfile"
    done
  done
}

cg_parse_file() {
  local cg="$1" qfile="$2" out="$3" rc
  [ -f "$cg" ] || setup_error "callgrind output is absent: $cg"
  [ -s "$cg" ] || setup_error "callgrind output is empty: $cg"
  awk '
    function parse_name(rest, id, rparen, tail) {
      if (rest ~ /^\(/) {
        rparen = index(rest, ")")
        if (rparen == 0) { bad = 1; return "" }
        id = substr(rest, 2, rparen - 2)
        if (id !~ /^[0-9]+$/) { bad = 1; return "" }
        tail = substr(rest, rparen + 1)
        sub(/^[ \t]+/, "", tail)
        if (tail != "") { name_by_id[id] = tail; return tail }
        if (!(id in name_by_id)) { bad = 1; return "" }
        return name_by_id[id]
      }
      return rest
    }
    FNR == NR {
      if ($0 == "") next
      nq++
      split($0, q, "\t")
      qk[nq] = q[1]; qa[nq] = q[2]; qb[nq] = q[3]
      next
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^version:/) saw_version = 1
      else if (line ~ /^events:/) saw_events = 1
      else if (line ~ /^fn=/) {
        name = parse_name(substr(line, 4))
        if (bad) {
          if (!bad_reported) print "malformed callgrind fn line: " line > "/dev/stderr"
          bad_reported = 1
          next
        }
        cur_fn = name; saw_fn = 1
      } else if (line ~ /^cfn=/) {
        name = parse_name(substr(line, 5))
        if (bad) {
          if (!bad_reported) print "malformed callgrind cfn line: " line > "/dev/stderr"
          bad_reported = 1
          next
        }
        cur_cfn = name
      } else if (line ~ /^calls=/) {
        val = substr(line, 7)
        sub(/^[ \t]+/, "", val)
        sub(/[ \t].*$/, "", val)
        if (val !~ /^[0-9]+$/ || cur_fn == "" || cur_cfn == "") {
          if (!bad_reported) print "malformed callgrind calls line: " line > "/dev/stderr"
          bad = 1
          bad_reported = 1
          next
        }
        total[cur_cfn] += val
        arc[cur_fn SUBSEP cur_cfn] += val
      }
    }
    END {
      if (bad) exit 2
      if (!saw_version || !saw_events || !saw_fn) {
        print "malformed callgrind file: missing version/events/fn header" > "/dev/stderr"
        exit 2
      }
      for (i = 1; i <= nq; i++) {
        if (qk[i] == "total") {
          printf "total\t%s\t%.0f\n", qa[i], (qa[i] in total ? total[qa[i]] : 0)
        } else if (qk[i] == "arc") {
          key = qa[i] SUBSEP qb[i]
          printf "arc\t%s\t%s\t%.0f\n", qa[i], qb[i], (key in arc ? arc[key] : 0)
        }
      }
    }
  ' "$qfile" "$cg" >"$out" 2>"$out.err"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "malformed callgrind output: $cg" "$(cat "$out.err" 2>/dev/null)"
  fi
  [ -s "$out" ] || setup_error "callgrind parser produced no query output for: $cg"
}

# cg_get <parsed-file> <total|arc> <a> [b] — sets CG_VALUE to the parsed count (0 when absent).
cg_get() {
  local out="$1" kind="$2" a="$3" b="${4:-}" val rc
  val="$(awk -F '\t' -v k="$kind" -v a="$a" -v b="$b" '
    $1 == k && $2 == a && (k != "arc" || $3 == b) { print $NF; found = 1; exit }
    END { if (!found) exit 2 }
  ' "$out")"
  rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$val" ]; then
    setup_error "callgrind query result missing in $out: $kind $a $b"
  fi
  CG_VALUE="$val"
}

measure_load_record() {
  local file="$1"
  local -a lines tokens
  local line
  [ -f "$file" ] || setup_error "measurement record capture is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "measurement expected exactly one stdout line, found ${#lines[@]}" \
      "$(head -n 5 "$file" 2>/dev/null)"
  line="${lines[0]}"
  case "$line" in
    '|'* | *'|' | *'||'*) setup_error "measurement record has an empty member" "record=[$line]" ;;
  esac
  IFS='|' read -r -a tokens <<<"$line"
  [ "${#tokens[@]}" -eq 5 ] ||
    setup_error "measurement record has ${#tokens[@]} members, expected 5" "record=[$line]"
  [ "${tokens[0]}" = "pinnedSendMeasure" ] ||
    setup_error "measurement record does not begin with pinnedSendMeasure" "record=[$line]"
  case "${tokens[1]}" in
    n=*) measure_n="${tokens[1]#n=}" ;;
    *) setup_error "measurement member 1 is not n=<N>" "record=[$line]" ;;
  esac
  case "${tokens[2]}" in
    mode=*) measure_mode="${tokens[2]#mode=}" ;;
    *) setup_error "measurement member 2 is not mode=<mode>" "record=[$line]" ;;
  esac
  case "${tokens[3]}" in
    sent=*) measure_sent="${tokens[3]#sent=}" ;;
    *) setup_error "measurement member 3 is not sent=<N>" "record=[$line]" ;;
  esac
  [ "${tokens[4]}" = "done=1" ] ||
    setup_error "measurement record does not end with done=1" "record=[$line]"
  is_nat "$measure_n" || setup_error "measurement n is not decimal: [$measure_n]" "record=[$line]"
  is_nat "$measure_sent" || setup_error "measurement sent is not decimal: [$measure_sent]" "record=[$line]"
  case "$measure_mode" in
    direct-byte | direct-vector | pinned-byte | pinned-vector | fallback-control | \
      recv-fast | recv-q-fast | recv-with-fast | recv-with-query-fast | recv-async-fast | \
      recv-compiled-with-fast | recv-compiled-async-fast | recv-fallback) ;;
    *) setup_error "measurement mode is not a known mode: [$measure_mode]" "record=[$line]" ;;
  esac
  measure_line="$line"
}

cg_parser_selftest() {
  local dir="$tmp/cgselftest" q="$tmp/cgselftest/queries" rc
  mkdir -p "$dir" || setup_error "cannot create the callgrind parser self-test directory"
  cat >"$q" <<'CGQ_EOF'
total	main
total	callee
total	absent_symbol
arc	main	callee
arc	main	absent_symbol
CGQ_EOF
  cat >"$dir/valid.cg" <<'CGV_EOF'
version: 1
creator: selftest
positions: instr
events: Ir
summary: 10
fl=(1) test.c
fn=(1) main
1 1
cfn=(2) callee
calls=3 5
5 2
fn=(2) callee
2 1
cfn=(1) main
calls=1 7
7 3
CGV_EOF
  cg_parse_file "$dir/valid.cg" "$q" "$dir/valid.out"
  cg_get "$dir/valid.out" total main
  [ "$CG_VALUE" = "1" ] ||
    setup_error "callgrind parser self-test: main total is $CG_VALUE, want 1"
  cg_get "$dir/valid.out" total callee
  [ "$CG_VALUE" = "3" ] ||
    setup_error "callgrind parser self-test: callee total is $CG_VALUE, want 3"
  cg_get "$dir/valid.out" total absent_symbol
  [ "$CG_VALUE" = "0" ] ||
    setup_error "callgrind parser self-test: absent symbol parsed as $CG_VALUE, want 0"
  cg_get "$dir/valid.out" arc main callee
  [ "$CG_VALUE" = "3" ] ||
    setup_error "callgrind parser self-test: main->callee arc is $CG_VALUE, want 3"
  cg_get "$dir/valid.out" arc main absent_symbol
  [ "$CG_VALUE" = "0" ] ||
    setup_error "callgrind parser self-test: absent arc parsed as $CG_VALUE, want 0"

  : >"$dir/empty.cg"
  printf 'fn=main\n' >"$dir/no_header.cg"
  sed 's/calls=3/calls=abc/' "$dir/valid.cg" >"$dir/bad_calls.cg"
  sed 's/^cfn=(2) callee$/cfn=(9)/' "$dir/valid.cg" >"$dir/unresolved_id.cg"
  local bad
  for bad in empty no_header bad_calls unresolved_id; do
    ( cg_parse_file "$dir/$bad.cg" "$q" "$dir/$bad.out" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "callgrind parser self-test: malformed $bad.cg was not rejected with exit 2 (got $rc)"
  done
  ( assert_num_val_eq "callgrind parser self-test wrong count" 0 1 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "callgrind parser self-test: a wrong count relation did not fail with exit 1 (got $rc)"

  printf 'pinnedSendMeasure|n=1|mode=direct-byte|sent=1|done=1\n' >"$dir/m_valid"
  ( measure_load_record "$dir/m_valid" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "measurement loader self-test: a well-formed record was rejected with exit $rc"
  local rmode
  for rmode in recv-fast recv-q-fast recv-with-fast recv-with-query-fast recv-async-fast \
      recv-compiled-with-fast recv-compiled-async-fast recv-fallback; do
    printf 'pinnedSendMeasure|n=1|mode=%s|sent=1|done=1\n' "$rmode" >"$dir/m_valid_recv"
    ( measure_load_record "$dir/m_valid_recv" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] ||
      setup_error "measurement loader self-test: a well-formed $rmode record was rejected with exit $rc"
  done
  printf 'pinnedSendMeasure|n=1|mode=recv-unknown|sent=1|done=1\n' >"$dir/m_unknown_mode"
  ( measure_load_record "$dir/m_unknown_mode" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement loader self-test: an unknown mode was not rejected with exit 2 (got $rc)"
  : >"$dir/m_missing"
  ( measure_load_record "$dir/m_missing" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement loader self-test: an empty record was not rejected with exit 2 (got $rc)"
  printf 'pinnedSendMeasure|n=1|mode=direct-byte|sent=1|done=1\npinnedSendMeasure|n=1|mode=direct-byte|sent=1|done=1\n' >"$dir/m_repeated"
  ( measure_load_record "$dir/m_repeated" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement loader self-test: a repeated record was not rejected with exit 2 (got $rc)"
  printf 'pinnedSendMeasure|n=1|mode=direct-byte|sent=1|done=1|extra=1\n' >"$dir/m_extra"
  ( measure_load_record "$dir/m_extra" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement loader self-test: an extra field was not rejected with exit 2 (got $rc)"
  printf 'pinnedSendMeasure|mode=direct-byte|n=1|sent=1|done=1\n' >"$dir/m_reordered"
  ( measure_load_record "$dir/m_reordered" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement loader self-test: reordered fields were not rejected with exit 2 (got $rc)"
  printf 'pinnedSendMeasure|n=1|mode=direct-byte|sent=abc|done=1\n' >"$dir/m_bad_nat"
  ( measure_load_record "$dir/m_bad_nat" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "measurement loader self-test: a non-decimal sent was not rejected with exit 2 (got $rc)"
  ( measure_load_record "$dir/m_valid"; assert_num_val_eq "measurement self-test sent" "$measure_sent" 0 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "measurement loader self-test: a wrong sent relation did not fail with exit 1 (got $rc)"
}

assert_own1a() {
  local expected_payload expected_hex key
  for key in acceptedLoop metric0Tid ownerTid liftTid continuationTid value \
      cellBefore cellAfter continuationCell; do
    assert_present "$key" "the $key observation is absent"
  done
  assert_num_gt sentLen 0 "the sent reply length is zero"
  assert_same_num acceptedLoop metric0Tid "the accepted loop identity differs from worker 0's carrier identity"
  assert_same_num acceptedLoop ownerTid "the handler owner identity differs from the accepted loop identity"
  assert_same_num acceptedLoop liftTid "the lifted action's identity differs from the accepted loop identity"
  assert_same_num acceptedLoop continuationTid "the continuation identity differs from the accepted loop identity"
  assert_num_eq value 7 "the lifted action did not return its value"
  assert_num_eq cellBefore 0 "the mutable cell did not start at 0"
  assert_num_eq cellAfter 1 "the lifted action did not update the mutable cell"
  assert_num_eq continuationCell 1 "the continuation did not observe the lifted action's cell update"
  assert_num_eq actRuns 1 "the lifted action did not run exactly once"
  expected_payload=$'OWN1a-v7-c1\n'
  expected_hex="$(expected_hex_of "$expected_payload")"
  assert_eq sentHex "$expected_hex" "the handler did not send the expected reply bytes"
  assert_num_eq sentLen 12 "the sent reply length is not 12"
  assert_hex_len sentHex sentLen "the sent hex length does not match sentLen"
  assert_num_eq peerLen 12 "the peer did not receive 12 bytes"
  assert_hex_len peerHex peerLen "the peer hex length does not match peerLen"
  assert_same_num peerLen sentLen "the peer's byte count differs from the sent byte count"
  assert_eq peerHex "$expected_hex" "the peer's received bytes differ from the sent reply bytes"
  assert_eq peerEof 1 "the peer did not observe end of stream after the route closed the connection"
}

assert_own1b() {
  local expected_payload expected_hex
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_num_eq actRuns 1 "the thrown lifted action did not run exactly once"
  assert_eq caught 1 "the lifted action's thrown error was not caught"
  assert_eq caughtKind userError "the caught error is not a userError"
  assert_eq caughtText ol-lift-boom "the caught userError message differs"
  assert_num_eq postLiftRuns 1 "the handler did not continue on the owner lane after catching"
  assert_num_gt sentLen 0 "the sent reply length is zero"
  expected_payload=$'OWN1b-caught-userError\n'
  expected_hex="$(expected_hex_of "$expected_payload")"
  assert_eq sentHex "$expected_hex" "the handler did not send the expected reply bytes"
  assert_num_eq sentLen 23 "the sent reply length is not 23"
  assert_hex_len sentHex sentLen "the sent hex length does not match sentLen"
  assert_num_eq peerLen 23 "the peer did not receive 23 bytes"
  assert_hex_len peerHex peerLen "the peer hex length does not match peerLen"
  assert_same_num peerLen sentLen "the peer's byte count differs from the sent byte count"
  assert_eq peerHex "$expected_hex" "the peer's received bytes differ from the sent reply bytes"
  assert_eq peerEof 1 "the peer did not observe end of stream after the route closed the connection"
}

assert_own1c() {
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_num_eq preRuns 1 "the pre-close lifted action did not run exactly once"
  assert_present preValue "the pre-close lifted value is absent"
  assert_num_eq preValue 33 "the pre-close lifted action did not return 33"
  assert_eq closed 1 "the post-close await-leaf registration did not record completion"
  assert_eq postResult error "the post-close liftIO did not fail"
  assert_eq postErrKind userError "the post-close liftIO error is not a userError"
  assert_eq postErrIsConnClosed 1 "the post-close liftIO error is not Io.isConnClosed"
  assert_num_eq postActRuns 0 "the post-close liftIO ran its action after the connection was closed"
}

assert_own1d() {
  assert_num_gt callerTid 0 "the caller thread identity is absent"
  assert_num_gt worker1Tid 0 "worker 1's carrier identity is absent"
  assert_present startLiftTid "the start body's lifted identity is absent"
  assert_present startContTid "the start body's continuation identity is absent"
  assert_present startValue "the start body's lifted value is absent"
  assert_present startCell "the start body's cell observation is absent"
  assert_present startOnLiftTid "the startOn body's lifted identity is absent"
  assert_present startOnContTid "the startOn body's continuation identity is absent"
  assert_present startOnValue "the startOn body's lifted value is absent"
  assert_present startOnCell "the startOn body's cell observation is absent"
  assert_num_eq startActRuns 1 "the start body's lifted action did not run exactly once"
  assert_num_eq startThrowRuns 1 "the start body's throwing action did not run exactly once"
  assert_num_eq startOnActRuns 1 "the startOn body's lifted action did not run exactly once"
  assert_num_eq startOnThrowRuns 1 "the startOn body's throwing action did not run exactly once"
  assert_eq startSettlement completed "the start body did not settle completed"
  assert_eq startOnSettlement completed "the startOn body did not settle completed"
  assert_same_num startLiftTid startContTid "the start body's continuation ran on a different identity than its lift"
  assert_same_num startLiftTid callerTid "the start body's lift did not run on the caller's worker 0 lane"
  assert_same_num startContTid callerTid "the start body's continuation did not run on the caller's worker 0 lane"
  assert_num_eq startValue 41 "the start body's lifted action did not return 41"
  assert_num_eq startCell 1 "the start body's cell was not updated"
  assert_eq startCaughtKind userError "the start body's caught error is not a userError"
  assert_eq startCaughtText ol-start-boom "the start body's caught userError message differs"
  assert_same_num startOnLiftTid startOnContTid "the startOn body's continuation ran on a different identity than its lift"
  assert_same_num startOnLiftTid worker1Tid "the startOn body's lift did not run on worker 1's lane"
  assert_same_num startOnContTid worker1Tid "the startOn body's continuation did not run on worker 1's lane"
  assert_num_eq startOnValue 42 "the startOn body's lifted action did not return 42"
  assert_num_eq startOnCell 1 "the startOn body's cell was not updated"
  assert_eq startOnCaughtKind userError "the startOn body's caught error is not a userError"
  assert_eq startOnCaughtText ol-start-on-boom "the startOn body's caught userError message differs"
}

assert_own1e() {
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_num_eq preActRuns 1 "the pre-stop lifted action did not run exactly once"
  assert_num_eq stopActRuns 1 "the stop calling lifted action did not run exactly once"
  assert_num_eq refusedActRuns 0 "the refused lifted action ran after the route stopped"
  assert_eq routeKind userError "the route outcome is not a userError"
  assert_eq routeText "OL1E:err:userError:closed:0:matchesPinned:1" "the route outcome does not carry the pinned closed error classification"
}

assert_own1f() {
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_eq closed 1 "the post-close await-leaf registration did not record completion"
  assert_num_eq preActRuns 1 "the pre-close lifted action did not run exactly once"
  assert_num_eq postActRuns 0 "the refused lifted action ran after the close and route stop"
  assert_eq routeKind userError "the route outcome is not a userError"
  assert_eq routeText "OL1F:err:userError:closed:0:matchesPinned:1" "the route-live refusal did not precede the connection-close refusal"
}

assert_own2a() {
  local expected_hex
  for key in ownerTid callerTid resumeTid1 resumeTid2 dataClass dataHex dataLen dataSize \
      dataCount lateClass lateHex lateLen lateCount firstCountAfterLate exit; do
    assert_present "$key" "the $key observation is absent"
  done
  assert_same_num ownerTid callerTid "the body owner identity differs from the caller identity"
  assert_same_num resumeTid1 ownerTid "the first receive continuation ran on a different identity"
  assert_same_num resumeTid2 ownerTid "the second receive continuation ran on a different identity"
  assert_eq exit done "the connect episode did not exit done"
  assert_num_eq dataSize 64 "the requested receive size is not 64"
  assert_eq dataClass data "the first receive did not return data"
  assert_num_eq dataLen 11 "the short read length is not 11"
  assert_num_lt dataLen 64 "the short read length is not below the requested size"
  expected_hex="$(expected_hex_of 'own2a-short')"
  assert_eq dataHex "$expected_hex" "the first receive returned unexpected bytes"
  assert_hex_len dataHex dataLen "the first data hex length does not match dataLen"
  assert_num_eq dataCount 1 "the first receive did not settle exactly once"
  assert_eq lateClass data "the fence receive did not return data"
  assert_num_eq lateLen 10 "the fence read length is not 10"
  expected_hex="$(expected_hex_of 'own2a-late')"
  assert_eq lateHex "$expected_hex" "the fence receive returned unexpected bytes"
  assert_hex_len lateHex lateLen "the fence hex length does not match lateLen"
  assert_num_eq lateCount 1 "the fence receive did not settle exactly once"
  assert_num_eq firstCountAfterLate 1 "the first receive settled again or accumulated late data"
}

assert_own2b() {
  local key
  for key in callerTid eofOwnerTid eofResumeTid resetOwnerTid resetResumeTid; do
    assert_present "$key" "the $key observation is absent"
    assert_same_num "$key" callerTid "the $key identity differs from the caller identity"
  done
  assert_eq eofExit done "the EOF episode did not exit done"
  assert_eq resetExit done "the reset episode did not exit done"
  assert_eq eofClass eof "the EOF receive did not report clean end of stream"
  assert_eq eofErrKind none "the EOF receive carried an error kind"
  assert_num_eq eofCount 1 "the EOF receive did not settle exactly once"
  assert_eq resetClass error "the reset receive did not report an error"
  assert_eq resetErrKind io "the reset receive error is not io"
  assert_num_gt resetErrDetailLen 0 "the reset receive error detail is empty"
  assert_num_eq resetCount 1 "the reset receive did not settle exactly once"
}

assert_own2c() {
  local expected_hex
  for key in ownerTid metric0Tid foreignCallerTid foreignBodyTid ownerResumeTid \
      foreignSettlement foreignClass foreignErrKind foreignErrDetailLen foreignCount \
      peerSlotClosed ownerClass ownerHex ownerLen ownerSize ownerCount; do
    assert_present "$key" "the $key observation is absent"
  done
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_same_num ownerResumeTid ownerTid "the owner receive continuation ran on a different identity"
  assert_same_num foreignBodyTid foreignCallerTid "the foreign body ran on a different identity than the foreign caller"
  assert_num_ne ownerTid foreignBodyTid "the owner and foreign body identities are not distinct"
  assert_eq foreignSettlement completed "the foreign pinned entry did not settle completed"
  assert_num_eq foreignCount 1 "the foreign receive did not record one settlement"
  assert_eq peerSlotClosed 1 "the peer slot did not close"
  assert_eq ownerClass data "the owner receive did not return data"
  assert_num_eq ownerLen 10 "the owner read length is not 10"
  expected_hex="$(expected_hex_of 'own2c-keep')"
  assert_eq ownerHex "$expected_hex" "the owner receive returned unexpected bytes"
  assert_hex_len ownerHex ownerLen "the owner hex length does not match ownerLen"
  assert_num_eq ownerSize 64 "the owner receive size is not 64"
  assert_num_eq ownerCount 1 "the owner receive did not settle exactly once"
  assert_eq foreignClass error "the foreign-lane receive did not report an error"
  assert_eq foreignErrKind io "the foreign-lane refusal error is not io"
  assert_num_gt foreignErrDetailLen 0 "the foreign-lane refusal detail is empty"
}

assert_own3a() {
  local dhex key
  dhex="$(expected_hex_of 'own3a-data')"
  assert_eq swDataClass data "the swept data receive did not return data"
  assert_eq scDataClass data "the scheduled data receive did not return data"
  assert_eq ndDataClass data "the no-deadline data receive did not return data"
  assert_eq swDataHex "$dhex" "the swept data receive returned unexpected bytes"
  assert_eq scDataHex "$dhex" "the scheduled data receive returned unexpected bytes"
  assert_eq ndDataHex "$dhex" "the no-deadline data receive returned unexpected bytes"
  assert_num_eq swDataLen 10 "the swept data length is not 10"
  assert_num_eq scDataLen 10 "the scheduled data length is not 10"
  assert_num_eq ndDataLen 10 "the no-deadline data length is not 10"
  assert_hex_len swDataHex swDataLen "the swept data hex length does not match swDataLen"
  assert_hex_len scDataHex scDataLen "the scheduled data hex length does not match scDataLen"
  assert_hex_len ndDataHex ndDataLen "the no-deadline data hex length does not match ndDataLen"
  assert_same_num swDataLen scDataLen "the swept and scheduled data lengths differ"
  assert_num_eq swDataCount 1 "the swept data receive did not settle exactly once"
  assert_num_eq scDataCount 1 "the scheduled data receive did not settle exactly once"
  assert_num_eq ndDataCount 1 "the no-deadline data receive did not settle exactly once"
  assert_eq swEofClass eof "the swept EOF receive did not report clean end of stream"
  assert_eq scEofClass eof "the scheduled EOF receive did not report clean end of stream"
  assert_num_eq swEofCount 1 "the swept EOF receive did not settle exactly once"
  assert_num_eq scEofCount 1 "the scheduled EOF receive did not settle exactly once"
  assert_eq swStallClass none "the swept stall receive did not report outer none"
  assert_eq scStallClass none "the scheduled stall receive did not report outer none"
  assert_eq swStallErrKind none "the swept stall receive carried an error kind"
  assert_eq scStallErrKind none "the scheduled stall receive carried an error kind"
  assert_num_eq swStallCount 1 "the swept stall receive did not settle exactly once"
  assert_num_eq scStallCount 1 "the scheduled stall receive did not settle exactly once"
  assert_num_eq swStallAfterLate 1 "the swept stall receive settled again after late data"
  assert_num_eq scStallAfterLate 1 "the scheduled stall receive settled again after late data"
  assert_num_gt scDataPendArmed 0 "the scheduled data receive armed no pending deadline"
  assert_num_gt scStallPendArmed 0 "the scheduled stall receive armed no pending deadline"
  for key in swDataPendAfter swEofPendAfter swStallPendAfter \
      scDataPendAfter scEofPendAfter scStallPendAfter; do
    assert_num_eq "$key" 0 "the pending deadline was not retired ($key)"
  done
  assert_num_eq ndDataPendArmed 0 "the no-deadline receive armed a timer while parked"
  assert_num_eq ndDataPendAfter 0 "the no-deadline receive left a timer after completion"
}

assert_own3b() {
  local expected_hex
  assert_num_gt tokPendArmed 0 "the parked token episode armed no pending deadline"
  assert_num_gt tokWaiterArmed 0 "the parked token episode installed no stop cell waiter"
  assert_eq tokClass error "the parked token receive did not report an error"
  assert_eq tokErrKind cancelled "the parked token receive error is not cancelled"
  assert_num_eq tokErrDetailLen 0 "the parked token cancellation carried an error detail"
  assert_num_eq tokCount 1 "the parked token receive did not settle exactly once"
  assert_num_eq tokWaiterAfterCancel 0 "the stop cell waiter remained after token cancel"
  assert_num_eq tokPendAfterCancel 0 "the deadline timer remained after token cancel"
  assert_num_eq tokPendAfter 0 "the token episode left a pending deadline"
  assert_num_eq tokWaiterAfter 0 "the token episode left a stop cell waiter"
  assert_num_eq tokAfterLate 1 "the token receive settled again after late events"
  assert_num_gt cellPendArmed 0 "the parked cell episode armed no pending deadline"
  assert_num_gt cellWaiterArmed 0 "the parked cell episode installed no stop cell waiter"
  assert_num_gt cellWaiterBefore 0 "the parked cell episode had no waiter before resolution"
  assert_eq cellClass error "the parked cell receive did not report an error"
  assert_eq cellErrKind cancelled "the parked cell receive error is not cancelled"
  assert_num_eq cellErrDetailLen 0 "the parked cell cancellation carried an error detail"
  assert_num_eq cellCount 1 "the parked cell receive did not settle exactly once"
  assert_eq cellTokenUnset 1 "the direct cell resolution also set the stop token"
  assert_num_eq cellPendAfter 0 "the cell episode left a pending deadline"
  assert_num_eq cellWaiterAfter 0 "the cell episode left a stop cell waiter"
  assert_num_eq cellAfterLate 1 "the cell receive settled again after late events"
  assert_eq readyClass error "the ready stop receive did not report an error"
  assert_eq readyErrKind cancelled "the ready stop receive error is not cancelled"
  assert_num_eq readyErrDetailLen 0 "the ready stop cancellation carried an error detail"
  assert_num_eq readyCount 1 "the ready stop receive did not settle exactly once"
  assert_eq readyTokenSet 1 "the ready stop token was not set"
  assert_num_eq readyPendArmed 0 "the ready stop receive armed a timer"
  assert_num_eq readyWaiterArmed 0 "the ready stop receive installed a stop cell waiter"
  assert_num_eq readyWaiterDone 0 "the ready stop receive left a stop cell waiter"
  assert_num_eq readyPendDone 0 "the ready stop receive left a pending deadline"
  assert_num_gt rwPendArmed 0 "the read-win episode armed no pending deadline"
  assert_num_gt rwWaiterArmed 0 "the read-win episode installed no stop cell waiter"
  assert_eq rwClass data "the read-win receive did not return data"
  assert_num_eq rwLen 9 "the read-win length is not 9"
  assert_num_eq rwSize 64 "the read-win requested size is not 64"
  expected_hex="$(expected_hex_of 'own3b-win')"
  assert_eq rwHex "$expected_hex" "the read-win receive returned unexpected bytes"
  assert_hex_len rwHex rwLen "the read-win hex length does not match rwLen"
  assert_num_eq rwCount 1 "the read-win receive did not settle exactly once"
  assert_num_eq rwPendAfter 0 "the read-win episode left a pending deadline"
  assert_num_eq rwWaiterAfterResult 0 "the read-win episode left a stop cell waiter after the result"
  assert_num_eq rwWaiterAfterStop 0 "the late stop left a stop cell waiter"
  assert_num_eq rwPendDone 0 "the late stop left a pending deadline"
  assert_num_eq rwAfterStop 1 "the late stop replaced or re-settled the read-win result"
}

assert_own3c() {
  assert_eq readyClass error "the ready stop receive did not report an error"
  assert_eq readyErrKind cancelled "the ready stop receive error is not cancelled"
  assert_num_eq readyErrDetailLen 0 "the ready stop cancellation carried an error detail"
  assert_num_eq readyCount 1 "the ready stop receive did not settle exactly once"
  assert_num_eq readyPendArmed 0 "the ready stop receive armed a timer"
  assert_num_eq readyWaiterArmed 0 "the ready stop receive installed a stop cell waiter"
  assert_num_eq readyPendAfter 0 "the ready stop episode left a pending deadline"
  assert_num_eq readyWaiterAfter 0 "the ready stop episode left a stop cell waiter"
  assert_eq readyAdvanceMoved 0 "the ready stop episode had a harness deadline to advance to"
  assert_num_gt stopPendArmed 0 "the stop-first episode armed no pending deadline"
  assert_num_gt stopWaiterArmed 0 "the stop-first episode installed no stop cell waiter"
  assert_eq stopClass error "the stop-first receive did not report an error"
  assert_eq stopErrKind cancelled "the stop-first receive error is not cancelled"
  assert_num_eq stopErrDetailLen 0 "the stop-first cancellation carried an error detail"
  assert_num_eq stopCount 1 "the stop-first receive did not settle exactly once"
  assert_num_eq stopPendAfterCancel 0 "the stop-first episode left a pending deadline after cancel"
  assert_num_eq stopWaiterAfterCancel 0 "the stop-first episode left a stop cell waiter after cancel"
  assert_eq stopAdvanceAfter 0 "the stop-first episode left a harness deadline to advance to"
  assert_num_eq stopAfterLate 1 "the stop-first receive settled again after late events"
  assert_num_gt deadlinePendArmed 0 "the deadline-first episode armed no pending deadline"
  assert_num_gt deadlineWaiterArmed 0 "the deadline-first episode installed no stop cell waiter"
  assert_eq deadlineAdvanceMoved 1 "the deadline-first harness clock did not advance to expiry"
  assert_eq deadlineClass none "the deadline-first receive did not report outer none"
  assert_eq deadlineErrKind none "the deadline-first receive carried an error kind"
  assert_num_eq deadlineErrDetailLen 0 "the deadline-first expiry carried an error detail"
  assert_num_eq deadlineCount 1 "the deadline-first receive did not settle exactly once"
  assert_num_eq deadlineAfterLate 1 "the deadline-first receive settled again after late events"
  assert_num_eq deadlineStopCount 1 "the late stop re-settled the deadline-first receive"
  assert_num_eq deadlinePendAfter 0 "the deadline-first episode left a pending deadline"
  assert_num_eq deadlineWaiterAfter 0 "the deadline-first episode left a stop cell waiter"
  assert_eq deadlineAdvanceAfterLate 0 "the late advance moved a harness deadline after expiry"
  assert_num_eq deadlineWaiterAfterStop 0 "the late stop left a stop cell waiter"
}

assert_own4a() {
  local key expected_hex
  for key in ownerTid callerTid fastResumeTid1 fastResumeTid2 genResumeTid1 genResumeTid2 \
      rwResumeTid; do
    assert_present "$key" "the $key observation is absent"
    assert_same_num "$key" ownerTid "the $key identity differs from the owner identity"
  done
  assert_same_num callerTid ownerTid "the caller identity differs from the owner identity"
  assert_eq fastParkedClass error "the fast parked receive did not report an error"
  assert_eq fastParkedErrKind cancelled "the fast parked receive error is not cancelled"
  assert_num_eq fastParkedErrDetailLen 0 "the fast parked cancellation carried an error detail"
  assert_num_eq fastParkedCount 1 "the fast parked receive did not settle exactly once"
  assert_eq fastReadyClass error "the fast ready receive did not report an error"
  assert_eq fastReadyErrKind cancelled "the fast ready receive error is not cancelled"
  assert_num_eq fastReadyErrDetailLen 0 "the fast ready cancellation carried an error detail"
  assert_num_eq fastReadyCount 1 "the fast ready receive did not settle exactly once"
  assert_eq fastExit done "the fast episode did not exit done"
  assert_num_gt genPendArmed 0 "the general parked receive armed no pending deadline"
  assert_num_gt genWaiterArmed 0 "the general parked receive installed no stop cell waiter"
  assert_eq genParkedClass error "the general parked receive did not report an error"
  assert_eq genParkedErrKind cancelled "the general parked receive error is not cancelled"
  assert_num_eq genParkedErrDetailLen 0 "the general parked cancellation carried an error detail"
  assert_num_eq genParkedCount 1 "the general parked receive did not settle exactly once"
  assert_eq genReadyClass error "the general ready receive did not report an error"
  assert_eq genReadyErrKind cancelled "the general ready receive error is not cancelled"
  assert_num_eq genReadyErrDetailLen 0 "the general ready cancellation carried an error detail"
  assert_num_eq genReadyCount 1 "the general ready receive did not settle exactly once"
  assert_eq genStopTokenUnset 1 "the context cancel also set the stop token"
  assert_eq genExit done "the general episode did not exit done"
  assert_eq rwClass data "the read-win receive did not return data"
  assert_num_eq rwLen 9 "the read-win length is not 9"
  assert_num_eq rwSize 64 "the read-win requested size is not 64"
  expected_hex="$(expected_hex_of 'own4a-win')"
  assert_eq rwHex "$expected_hex" "the read-win receive returned unexpected bytes"
  assert_hex_len rwHex rwLen "the read-win hex length does not match rwLen"
  assert_num_eq rwCount 1 "the read-win receive did not settle exactly once"
  assert_eq rwTokenSet 1 "the late context cancel did not set the token"
  assert_eq rwExit done "the read-win episode did not exit done"
  assert_num_eq fastReadyPend 0 "the fast ready call left a pending deadline"
  assert_num_eq genReadyPend 0 "the general ready call left a pending deadline"
  assert_num_eq genPendAfterCancel 0 "the general parked episode left a pending deadline after cancel"
  assert_num_eq genWaiterAfterCancel 0 "the general parked episode left a stop cell waiter after cancel"
  assert_eq genAdvanceAfterCancel 0 "the general parked episode left a harness deadline to advance to"
  assert_num_eq genPendAfter 0 "the general episode left a pending deadline"
  assert_num_eq genWaiterAfter 0 "the general episode left a stop cell waiter"
  assert_num_eq fastAfterLate 1 "the fast parked receive settled again after late data"
  assert_num_eq genAfterLate 1 "the general parked receive settled again after late data"
  assert_num_eq rwCountAfterCancel 1 "the late context cancel re-settled the read-win receive"
}

assert_own4b() {
  local key expected_hex
  for key in ownerTid callerTid parkedResumeTid readyResumeTid takeResumeTid explResumeTid \
      rwResumeTid; do
    assert_present "$key" "the $key observation is absent"
    assert_same_num "$key" ownerTid "the $key identity differs from the owner identity"
  done
  assert_same_num callerTid ownerTid "the caller identity differs from the owner identity"
  for key in parkedExit readyExit takeExit explExit rwExit; do
    assert_eq "$key" done "the $key episode did not exit done"
  done
  assert_eq parkedClass error "the parked close receive did not report an error"
  assert_eq parkedErrKind closed "the parked close receive error is not closed"
  assert_num_eq parkedErrDetailLen 0 "the parked close settlement carried an error detail"
  assert_num_eq parkedCount 1 "the parked close receive did not settle exactly once"
  assert_eq parkedLateWrite 1 "the parked episode late peer write failed"
  assert_eq readyClass error "the ready close-and-stop receive did not report an error"
  assert_eq readyErrKind cancelled "the ready close-and-stop receive error is not cancelled"
  assert_num_eq readyErrDetailLen 0 "the ready close-and-stop cancellation carried an error detail"
  assert_num_eq readyCount 1 "the ready close-and-stop receive did not settle exactly once"
  assert_num_gt takePendArmed 0 "the take episode armed no pending deadline"
  assert_num_gt takeWaiterArmed 0 "the take episode installed no stop cell waiter"
  assert_eq takeClass error "the take receive did not report an error"
  assert_eq takeErrKind closed "the take receive error is not closed"
  assert_num_eq takeErrDetailLen 0 "the take close settlement carried an error detail"
  assert_num_eq takeCount 1 "the take receive did not settle exactly once"
  assert_eq takeStopTokenSet 1 "the take episode stop token was not set"
  assert_eq takeCtxTokenSet 1 "the take episode context token was not set"
  assert_eq takeLateWrite 1 "the take episode late peer write failed"
  assert_eq explClass error "the explicit-close receive did not report an error"
  assert_eq explErrKind io "the explicit-close receive error is not io"
  assert_num_gt explErrDetailLen 0 "the explicit-close receive error detail is empty"
  assert_num_eq explCount 1 "the explicit-close receive did not settle exactly once"
  assert_eq rwClass data "the read-win receive did not return data"
  assert_num_eq rwLen 8 "the read-win length is not 8"
  assert_num_eq rwSize 64 "the read-win requested size is not 64"
  expected_hex="$(expected_hex_of 'own4b-rw')"
  assert_eq rwHex "$expected_hex" "the read-win receive returned unexpected bytes"
  assert_hex_len rwHex rwLen "the read-win hex length does not match rwLen"
  assert_num_eq rwCount 1 "the read-win receive did not settle exactly once"
  assert_num_eq parkedPendAfter 0 "the parked episode left a pending deadline"
  assert_num_eq readyPendArmed 0 "the ready close-and-stop receive armed a timer"
  assert_num_eq readyWaiterArmed 0 "the ready close-and-stop receive installed a stop cell waiter"
  assert_num_eq takePendAfterCancel 0 "the take episode left a pending deadline after cancel"
  assert_num_eq takeWaiterAfterCancel 0 "the take episode left a stop cell waiter after cancel"
  assert_num_eq takePendAfter 0 "the take episode left a pending deadline"
  assert_num_eq takeWaiterAfter 0 "the take episode left a stop cell waiter"
  assert_eq takeAdvanceAfter 0 "the take episode left a harness deadline to advance to"
  assert_num_eq explPendAfter 0 "the explicit-close episode left a pending deadline"
  assert_num_eq rwAfterClose 1 "the late owner close re-settled the read-win receive"
}

assert_own5() {
  local key expected_hex
  for key in emptyCallerTid emptyOwnerTid emptyByteContTid emptyVecContTid; do
    assert_present "$key" "the $key observation is absent"
    assert_same_num "$key" emptyCallerTid "the $key identity differs from the empty caller identity"
  done
  assert_eq emptyByteResult ok "the empty ByteArray send did not return ok"
  assert_eq emptyVecResult ok "the empty chunks send did not return ok"
  assert_num_eq emptyByteCount 1 "the empty ByteArray send did not settle exactly once"
  assert_num_eq emptyVecCount 1 "the empty chunks send did not settle exactly once"
  assert_eq emptyExit done "the empty-only connect episode did not exit done"
  assert_hex_len emptyPeerHex emptyPeerLen "the empty episode peer hex length does not match emptyPeerLen"
  assert_num_eq emptyPeerLen 0 "the empty-only episode sent bytes to the peer"
  assert_eq emptyPeerHex "" "the empty-only episode delivered peer bytes"
  assert_eq emptyPeerEof 1 "the peer did not observe end of stream after the empty-only episode"

  for key in ownerTid metric0Tid foreignCallerTid foreignBodyTid foreignContTid; do
    assert_present "$key" "the $key observation is absent"
  done
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_same_num foreignBodyTid foreignCallerTid "the foreign body ran on a different identity than the foreign caller"
  assert_same_num foreignContTid foreignCallerTid "the foreign continuation ran on a different identity than the foreign caller"
  assert_num_ne ownerTid foreignBodyTid "the owner and foreign body identities are not distinct"
  assert_eq foreignSettlement completed "the foreign pinned entry did not settle completed"
  assert_num_eq foreignCount 4 "the foreign body did not record four operation outcomes"

  for key in foreignNonEmpty foreignEmptyByte foreignVectored foreignEmptyChunks; do
    assert_eq "${key}Result" error "the foreign $key call did not fail"
    assert_eq "${key}ErrKind" io "the foreign $key refusal error is not io"
    assert_num_gt "${key}DetailLen" 0 "the foreign $key refusal detail is empty"
  done

  for key in zeroChunk send1 sendAll ownerByteEmpty ownerVecEmpty; do
    assert_eq "${key}Result" ok "the owner-lane $key call did not return ok"
    assert_num_eq "${key}Count" 1 "the owner-lane $key call did not settle exactly once"
    assert_same_num "${key}ContTid" ownerTid "the owner-lane $key continuation ran on a different identity"
  done

  expected_hex="$(expected_hex_of 'own5-a-')"
  assert_eq send1Hex "$expected_hex" "the single send recorded unexpected bytes"
  assert_num_eq send1Len 7 "the single send length is not 7"
  assert_hex_len send1Hex send1Len "the single send hex length does not match send1Len"
  expected_hex="$(expected_hex_of 'own5-b-own5-c')"
  assert_eq sendAllHex "$expected_hex" "the vectored send recorded unexpected bytes"
  assert_num_eq sendAllLen 13 "the vectored send length is not 13"
  assert_hex_len sendAllHex sendAllLen "the vectored send hex length does not match sendAllLen"
  expected_hex="$(expected_hex_of 'own5-a-own5-b-own5-c')"
  assert_eq peerHex "$expected_hex" "the peer received unexpected bytes"
  assert_num_eq peerLen 20 "the peer did not receive 20 bytes"
  assert_hex_len peerHex peerLen "the peer hex length does not match peerLen"
  assert_eq peerEof 1 "the peer did not observe end of stream after the route closed the connection"
  assert_num_eq send1CountAfterLater 1 "the single send settled again or resent after later calls"
  assert_num_eq sendAllCountAfterLater 1 "the vectored send settled again or resent after later calls"
}

assert_own6() {
  assert_present closeCallerTid "the close caller identity is absent"
  assert_present closeOwnerTid "the close owner identity is absent"
  assert_same_num closeCallerTid closeOwnerTid "the close body owner identity differs from the caller identity"
  assert_eq closeExit done "the explicit-close connect episode did not exit done"
  assert_eq closeByteResult error "the post-close single send did not fail"
  assert_eq closeByteErrKind io "the post-close single send error is not io"
  assert_num_gt closeByteDetailLen 0 "the post-close single send error detail is empty"
  assert_eq closeAllResult error "the post-close vectored send did not fail"
  assert_eq closeAllErrKind io "the post-close vectored send error is not io"
  assert_num_gt closeAllDetailLen 0 "the post-close vectored send error detail is empty"
  assert_eq closeEmptyByteResult ok "the post-close empty ByteArray send did not return ok"
  assert_eq closeEmptyChunksResult ok "the post-close empty chunks send did not return ok"
  assert_hex_len closePeerHex closePeerLen "the close episode peer hex length does not match closePeerLen"
  assert_num_eq closePeerLen 0 "the explicit-close episode delivered bytes to the peer"
  assert_eq closePeerHex "" "the explicit-close episode delivered peer bytes"
  assert_eq closePeerEof 1 "the peer did not observe end of stream after explicit close"

  assert_present stopOwnerTid "the stop owner identity is absent"
  assert_present stopMetricTid "the stop worker 0 identity is absent"
  assert_same_num stopOwnerTid stopMetricTid "the stop handler owner identity differs from worker 0's carrier identity"
  assert_eq stopSendStarted 1 "the parked stop handler did not record that its send started"
  assert_eq stopFence 1 "the parked stop owner-lane fence did not run"
  assert_eq stopRouteKind userError "the owner-stop route outcome is not a userError"
  assert_eq stopRouteText "OWN6-stop:err:closed" "the parked owner-stop send did not settle .error .closed"

  assert_present cancelOwnerTid "the cancel owner identity is absent"
  assert_present cancelMetricTid "the cancel worker 0 identity is absent"
  assert_same_num cancelOwnerTid cancelMetricTid "the cancel handler owner identity differs from worker 0's carrier identity"
  assert_eq cancelParkedResult error "the parked child send did not fail"
  assert_eq cancelParkedErrKind cancelled "the parked child send error is not cancelled"
  assert_num_eq cancelParkedDetailLen 0 "the parked child cancellation carried an error detail"
  assert_num_eq cancelParkedCount 1 "the parked child send did not settle exactly once"
  assert_same_num cancelParkedContTid cancelOwnerTid "the parked child send continuation ran on a different identity"
  assert_eq cancelReadyResult error "the ready cancelled send did not fail"
  assert_eq cancelReadyErrKind cancelled "the ready cancelled send error is not cancelled"
  assert_num_eq cancelReadyDetailLen 0 "the ready cancellation carried an error detail"
  assert_num_eq cancelReadyCount 1 "the ready cancelled send did not settle exactly once"
  assert_same_num cancelReadyContTid cancelOwnerTid "the ready cancelled send continuation ran on a different identity"
  assert_eq cancelParentResume 1 "the parent awaitLeaf was not resumed"
  assert_same_num cancelParentResumeTid cancelOwnerTid "the parent resume ran on a different identity"
  assert_num_eq cancelParkedCountAfterReady 1 "the parked child send settled again or resent after the ready call"
  assert_num_eq cancelParkedCountFinal 1 "the parked child send settled again or resent"
  assert_num_eq cancelReadyCountFinal 1 "the ready cancelled send settled again"
  assert_eq cancelDone 1 "the cancellation episode did not complete"
}

assert_own7() {
  local expected_hex
  local expected_drop_head expected_drop_tail expected_native_head expected_native_tail
  for key in vecCallerTid vecOwnerTid vecContTid; do
    assert_present "$key" "the $key observation is absent"
    assert_same_num "$key" vecCallerTid "the $key identity differs from the vectored caller identity"
  done
  assert_eq vecResult ok "the vectored send did not return ok"
  assert_num_eq vecCount 1 "the vectored send did not settle exactly once"
  expected_hex="$(expected_hex_of 'OWN7-a-OWN7-b-OWN7-c')"
  assert_eq vecSentHex "$expected_hex" "the vectored send recorded unexpected bytes"
  assert_num_eq vecSentLen 20 "the vectored send length is not 20"
  assert_hex_len vecSentHex vecSentLen "the vectored send hex length does not match vecSentLen"
  assert_eq vecPeerHex "$expected_hex" "the vectored peer received unexpected bytes"
  assert_num_eq vecPeerLen 20 "the vectored peer did not receive 20 bytes"
  assert_hex_len vecPeerHex vecPeerLen "the vectored peer hex length does not match vecPeerLen"
  assert_same_num vecPeerLen vecSentLen "the vectored peer byte count differs from the sent byte count"
  assert_field_eq vecPeerHex vecSentHex "the vectored peer bytes differ from the sent bytes"
  assert_eq vecPeerEof 1 "the vectored peer did not observe end of stream"
  assert_eq vecExit done "the vectored connect episode did not exit done"

  expected_drop_head="$(expected_hex_of 'OWN7-drop-head-')"
  expected_drop_tail="$(expected_hex_of '-OWN7-drop-tail')"
  assert_present dropOwnerTid "the drop owner identity is absent"
  assert_present dropMetricTid "the drop worker 0 identity is absent"
  assert_same_num dropOwnerTid dropMetricTid "the drop handler owner identity differs from worker 0's carrier identity"
  assert_num_eq dropSentLen 16777246 "the drop payload length is not 16777246"
  assert_eq dropSentHeadHex "$expected_drop_head" "the drop payload head hex differs"
  assert_eq dropSentTailHex "$expected_drop_tail" "the drop payload tail hex differs"
  assert_eq dropSentUniform 1 "the drop payload middle region is not uniform"
  assert_num_gt dropAllocRuns 0 "the owner-lane allocation fence ran no allocation round"
  assert_eq dropResult ok "the drop vectored send did not return ok"
  assert_num_eq dropCount 1 "the drop vectored send did not settle exactly once"
  assert_same_num dropContTid dropOwnerTid "the drop send continuation ran on a different identity"
  assert_same_num dropPeerLen dropSentLen "the drop peer byte count differs from the sent byte count"
  assert_eq dropPeerHeadHex "$expected_drop_head" "the drop peer head hex differs"
  assert_field_eq dropPeerHeadHex dropSentHeadHex "the drop peer head differs from the sent head"
  assert_eq dropPeerTailHex "$expected_drop_tail" "the drop peer tail hex differs"
  assert_field_eq dropPeerTailHex dropSentTailHex "the drop peer tail differs from the sent tail"
  assert_eq dropPeerUniform 1 "the drop peer middle region is not uniform"
  assert_eq dropParentResume 1 "the drop parent awaitLeaf was not resumed"
  assert_same_num dropParentResumeTid dropOwnerTid "the drop parent resume ran on a different identity"
  assert_num_eq dropCountFinal 1 "the drop send settled again after resuming"
  assert_eq dropDone 1 "the drop episode did not complete"

  expected_native_head="$(expected_hex_of 'OWN7-cancel-head-')"
  expected_native_tail="$(expected_hex_of '-OWN7-cancel-tail')"
  assert_present nativeOwnerTid "the native owner identity is absent"
  assert_present nativeMetricTid "the native worker 0 identity is absent"
  assert_same_num nativeOwnerTid nativeMetricTid "the native handler owner identity differs from worker 0's carrier identity"
  assert_num_eq nativeSentLen 16777250 "the native payload length is not 16777250"
  assert_eq nativeSentHeadHex "$expected_native_head" "the native payload head hex differs"
  assert_eq nativeSentTailHex "$expected_native_tail" "the native payload tail hex differs"
  assert_eq nativeSentUniform 1 "the native payload middle region is not uniform"
  assert_eq nativeResult error "the cancelled native send did not fail"
  assert_eq nativeErrKind cancelled "the cancelled native send error is not cancelled"
  assert_num_eq nativeDetailLen 0 "the cancelled native send carried an error detail"
  assert_num_eq nativeCount 1 "the cancelled native send did not settle exactly once"
  assert_same_num nativeContTid nativeOwnerTid "the cancelled native send continuation ran on a different identity"
  assert_same_num nativePeerLen nativeSentLen "the native peer byte count differs from the sent byte count"
  assert_eq nativePeerHeadHex "$expected_native_head" "the native peer head hex differs"
  assert_field_eq nativePeerHeadHex nativeSentHeadHex "the native peer head differs from the sent head"
  assert_eq nativePeerTailHex "$expected_native_tail" "the native peer tail hex differs"
  assert_field_eq nativePeerTailHex nativeSentTailHex "the native peer tail differs from the sent tail"
  assert_eq nativePeerUniform 1 "the native peer middle region is not uniform"
  assert_eq nativeParentResume 1 "the native parent awaitLeaf was not resumed"
  assert_same_num nativeParentResumeTid nativeOwnerTid "the native parent resume ran on a different identity"
  assert_eq nativeLateFence 1 "the native late owner-lane fence did not run"
  assert_num_eq nativeCountFinal 1 "the cancelled native send settled again or resent"
  assert_eq nativeDone 1 "the native episode did not complete"
}

assert_own9() {
  local key expected_hex
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_present foreignCallerTid "the foreign caller identity is absent"
  assert_present foreignBodyTid "the foreign body identity is absent"
  assert_same_num foreignBodyTid foreignCallerTid "the foreign body ran on a different identity than the foreign caller"
  assert_num_ne ownerTid foreignBodyTid "the owner and foreign body identities are not distinct"
  assert_eq foreignSettlement completed "the foreign pinned entry did not settle completed"
  assert_num_eq foreignCount 4 "the foreign body did not record four operation outcomes"
  for key in foreignNonEmpty foreignEmptyByte foreignVectored foreignEmptyChunks; do
    assert_eq "${key}Result" error "the foreign $key call did not fail"
    assert_eq "${key}ErrKind" io "the foreign $key refusal error is not io"
    assert_num_gt "${key}DetailLen" 0 "the foreign $key refusal detail is empty"
  done
  assert_eq zeroChunkResult ok "the zero-length non-empty vector send did not return ok"
  assert_num_eq zeroChunkCount 1 "the zero-length non-empty vector send did not settle exactly once"
  assert_same_num zeroChunkContTid ownerTid "the zero-length vector continuation ran on a different identity"
  assert_eq emptyByteResult ok "the empty ByteArray send did not return ok"
  assert_num_eq emptyByteCount 1 "the empty ByteArray send did not settle exactly once"
  assert_same_num emptyByteContTid ownerTid "the empty ByteArray continuation ran on a different identity"
  for key in directSend directSendAll pinnedSend pinnedSendAll; do
    assert_eq "${key}Result" ok "the owner-lane $key send did not return ok"
    assert_num_eq "${key}Count" 1 "the owner-lane $key send did not settle exactly once"
    assert_same_num "${key}ContTid" ownerTid "the owner-lane $key continuation ran on a different identity"
  done
  expected_hex="$(expected_hex_of $'owner9-direct\n')"
  assert_eq directSendHex "$expected_hex" "the direct single send recorded unexpected bytes"
  assert_num_eq directSendLen 14 "the direct single send length is not 14"
  assert_hex_len directSendHex directSendLen "the direct single send hex length does not match directSendLen"
  expected_hex="$(expected_hex_of $'owner9-da\nowner9-db\n')"
  assert_eq directSendAllHex "$expected_hex" "the direct vector send recorded unexpected bytes"
  assert_num_eq directSendAllLen 20 "the direct vector send length is not 20"
  assert_hex_len directSendAllHex directSendAllLen "the direct vector send hex length does not match directSendAllLen"
  expected_hex="$(expected_hex_of $'owner9-pinned\n')"
  assert_eq pinnedSendHex "$expected_hex" "the pinned single send recorded unexpected bytes"
  assert_num_eq pinnedSendLen 14 "the pinned single send length is not 14"
  assert_hex_len pinnedSendHex pinnedSendLen "the pinned single send hex length does not match pinnedSendLen"
  expected_hex="$(expected_hex_of $'owner9-pa\nowner9-pb\n')"
  assert_eq pinnedSendAllHex "$expected_hex" "the pinned vector send recorded unexpected bytes"
  assert_num_eq pinnedSendAllLen 20 "the pinned vector send length is not 20"
  assert_hex_len pinnedSendAllHex pinnedSendAllLen "the pinned vector send hex length does not match pinnedSendAllLen"
  expected_hex="$(expected_hex_of $'owner9-direct\nowner9-da\nowner9-db\nowner9-pinned\nowner9-pa\nowner9-pb\n')"
  assert_eq peerHex "$expected_hex" "the peer received unexpected bytes"
  assert_num_eq peerLen 68 "the peer did not receive 68 bytes"
  assert_hex_len peerHex peerLen "the peer hex length does not match peerLen"
  assert_eq peerEof 1 "the peer did not observe end of stream after the route closed the connection"
  for key in directSendCountAfterLater directSendAllCountAfterLater \
      pinnedSendCountAfterLater pinnedSendAllCountAfterLater; do
    assert_num_eq "$key" 1 "the owner-lane send settled again or resent after later calls ($key)"
  done
}

assert_own10() {
  local key expected_hex head tail head_len tail_len expected_len
  assert_present ownerTid "the handler owner identity is absent"
  assert_present metric0Tid "worker 0's carrier identity is absent"
  assert_same_num ownerTid metric0Tid "the handler owner identity differs from worker 0's carrier identity"
  assert_present foreignCallerTid "the foreign caller identity is absent"
  assert_present foreignBodyTid "the foreign body identity is absent"
  assert_same_num foreignBodyTid foreignCallerTid "the foreign body ran on a different identity than the foreign caller"
  assert_num_ne ownerTid foreignBodyTid "the owner and foreign body identities are not distinct"
  assert_eq foreignSettlement completed "the foreign pinned entry did not settle completed"
  assert_num_eq foreignCount 4 "the foreign body did not record four operation outcomes"
  for key in foreignNonEmpty foreignEmptyByte foreignVectored foreignEmptyChunks; do
    assert_eq "${key}Result" error "the foreign $key call did not fail"
    assert_eq "${key}ErrKind" io "the foreign $key refusal error is not io"
    assert_num_gt "${key}DetailLen" 0 "the foreign $key refusal detail is empty"
  done
  assert_eq zeroChunkResult ok "the zero-length non-empty vector send did not return ok"
  assert_num_eq zeroChunkCount 1 "the zero-length non-empty vector send did not settle exactly once"
  assert_same_num zeroChunkContTid ownerTid "the zero-length vector continuation ran on a different identity"
  assert_eq emptyByteResult ok "the empty ByteArray send did not return ok"
  assert_num_eq emptyByteCount 1 "the empty ByteArray send did not settle exactly once"
  assert_same_num emptyByteContTid ownerTid "the empty ByteArray continuation ran on a different identity"
  assert_eq vecResult ok "the owner-lane vector send did not return ok"
  assert_num_eq vecCount 1 "the owner-lane vector send did not settle exactly once"
  assert_same_num vecContTid ownerTid "the owner-lane vector continuation ran on a different identity"
  expected_hex="$(expected_hex_of $'OWN10-zero\nOWN10-va\nOWN10-vb\n')"
  assert_eq vecSentHex "$expected_hex" "the owner episode recorded unexpected sent bytes"
  assert_num_eq vecSentLen 29 "the owner episode sent length is not 29"
  assert_hex_len vecSentHex vecSentLen "the owner episode sent hex length does not match vecSentLen"
  assert_eq vecPeerHex "$expected_hex" "the peer received unexpected bytes"
  assert_num_eq vecPeerLen 29 "the peer did not receive 29 bytes"
  assert_hex_len vecPeerHex vecPeerLen "the peer hex length does not match vecPeerLen"
  assert_field_eq vecPeerHex vecSentHex "the peer bytes differ from the recorded owner episode bytes"
  assert_eq vecPeerEof 1 "the peer did not observe end of stream after episode A"
  assert_num_eq vecCountAfterLater 1 "the owner-lane vector send settled again or resent after later calls"

  assert_present closeCallerTid "the close caller identity is absent"
  assert_present closeOwnerTid "the close owner identity is absent"
  assert_same_num closeCallerTid closeOwnerTid "the close body owner identity differs from the caller identity"
  assert_eq closeResult error "the post-close single send did not fail"
  assert_eq closeErrKind io "the post-close single send error is not io"
  assert_num_gt closeDetailLen 0 "the post-close single send error detail is empty"
  assert_eq closeAllResult error "the post-close vectored send did not fail"
  assert_eq closeAllErrKind io "the post-close vectored send error is not io"
  assert_num_gt closeAllDetailLen 0 "the post-close vectored send error detail is empty"
  assert_eq closeEmptyByteResult ok "the post-close empty ByteArray send did not return ok"
  assert_eq closeEmptyChunksResult ok "the post-close empty chunks send did not return ok"
  assert_hex_len closePeerHex closePeerLen "the close episode peer hex length does not match closePeerLen"
  assert_num_eq closePeerLen 0 "the explicit-close episode delivered bytes to the peer"
  assert_eq closePeerHex "" "the explicit-close episode delivered peer bytes"
  assert_eq closePeerEof 1 "the peer did not observe end of stream after explicit close"

  assert_present stopOwnerTid "the stop owner identity is absent"
  assert_present stopMetricTid "the stop worker 0 identity is absent"
  assert_same_num stopOwnerTid stopMetricTid "the stop handler owner identity differs from worker 0's carrier identity"
  assert_eq stopSendStarted 1 "the parked stop handler did not record that its send started"
  assert_eq stopFence 1 "the parked stop owner-lane fence did not run"
  assert_eq stopRouteKind userError "the owner-stop route outcome is not a userError"
  assert_eq stopRouteText "OWN10-stop:err:closed" "the parked owner-stop send did not settle .error .closed"

  assert_present cancelOwnerTid "the cancel owner identity is absent"
  assert_present cancelMetricTid "the cancel worker 0 identity is absent"
  assert_same_num cancelOwnerTid cancelMetricTid "the cancel handler owner identity differs from worker 0's carrier identity"
  assert_eq cancelResult error "the cancelled child send did not fail"
  assert_eq cancelErrKind cancelled "the cancelled child send error is not cancelled"
  assert_num_eq cancelDetailLen 0 "the cancelled child send carried an error detail"
  assert_num_eq cancelCount 1 "the cancelled child send did not settle exactly once"
  assert_same_num cancelContTid cancelOwnerTid "the cancelled child send continuation ran on a different identity"
  head="OWN10-cancel-head-"
  tail="-OWN10-cancel-tail"
  head_len="$(expected_len_of "$head")"
  tail_len="$(expected_len_of "$tail")"
  expected_len=$((head_len + 16 * 1024 * 1024 + tail_len))
  assert_num_eq cancelSentLen "$expected_len" "the fixed chunk set sent length differs from its exact total"
  expected_hex="$(expected_hex_of "$head")"
  assert_eq cancelSentHeadHex "$expected_hex" "the cancelled send head hex differs"
  expected_hex="$(expected_hex_of "$tail")"
  assert_eq cancelSentTailHex "$expected_hex" "the cancelled send tail hex differs"
  assert_eq cancelSentUniform 1 "the cancelled send middle region is not uniform"
  assert_same_num cancelPeerLen cancelSentLen "the cancelled peer byte count differs from the sent byte count"
  expected_hex="$(expected_hex_of "$head")"
  assert_eq cancelPeerHeadHex "$expected_hex" "the cancelled peer head hex differs"
  assert_field_eq cancelPeerHeadHex cancelSentHeadHex "the cancelled peer head differs from the sent head"
  expected_hex="$(expected_hex_of "$tail")"
  assert_eq cancelPeerTailHex "$expected_hex" "the cancelled peer tail hex differs"
  assert_field_eq cancelPeerTailHex cancelSentTailHex "the cancelled peer tail differs from the sent tail"
  assert_eq cancelPeerUniform 1 "the cancelled peer middle region is not uniform"
  assert_eq cancelParentResume 1 "the cancel parent awaitLeaf was not resumed"
  assert_same_num cancelParentResumeTid cancelOwnerTid "the cancel parent resume ran on a different identity"
  assert_eq cancelLateFence 1 "the cancel late owner-lane fence did not run"
  assert_num_eq cancelCountFinal 1 "the cancelled send settled again or resent"
  assert_eq cancelDone 1 "the cancel episode did not complete"
}

own13_probe_check() {
  local out="$1" case_id="$2" ew="$3" ea="$4" ra="$5" rt="$6" ma="$7" aa="$8"
  local file="$tmp/own13-probe.out" n line got
  [ -f "$file" ] || assertion_failed "OWN13 lowering probe output is absent: $file"
  n="$(grep -Ec "^own13probe\\|case=${case_id}\\|" "$file" || true)"
  [ "$n" -eq 1 ] ||
    assertion_failed "OWN13 lowering probe expected one record for $case_id, found $n" "file=$file"
  line="$(grep -E "^own13probe\\|case=${case_id}\\|" "$file" | head -n 1)"
  for pair in "eagerWith:$ew" "eagerAsync:$ea" "routeAwait:$ra" "route:$rt" \
      "machineAwait:$ma" "asyncAwait:$aa"; do
    key="${pair%%:*}"
    want="${pair#*:}"
    got="$(printf '%s\n' "$line" | tr '|' '\n' | sed -n "s/^${key}=//p" | head -n 1)"
    [ "$got" = "$want" ] ||
      assertion_failed "OWN13 lowering probe $case_id $key=$got, want $want" "record=[$line]"
  done
}

assert_own13_lowering_probe() {
  local file="$tmp/own13-probe.out" total
  [ -f "$file" ] || assertion_failed "OWN13 lowering probe output is absent: $file"
  total="$(grep -Ec '^own13probe\\|' "$file" || true)"
  [ "$total" -eq 13 ] ||
    assertion_failed "OWN13 lowering probe emitted $total case records, expected 13" "file=$file"
  own13_probe_check "$file" carriedWith 1 0 0 0 0 0
  own13_probe_check "$file" carriedAsync 0 1 0 0 0 0
  own13_probe_check "$file" carriedWithMachine 1 0 0 0 0 0
  own13_probe_check "$file" storedWith 0 0 1 1 0 0
  own13_probe_check "$file" storedAsync 0 0 1 1 0 0
  own13_probe_check "$file" aliasedWith 0 0 1 1 0 0
  own13_probe_check "$file" aliasedAsync 0 0 1 1 0 0
  own13_probe_check "$file" ascribedWith 0 0 1 1 0 0
  own13_probe_check "$file" ascribedAsync 0 0 1 1 0 0
  own13_probe_check "$file" differentPcWith 0 0 1 1 0 0
  own13_probe_check "$file" differentPcAsync 0 0 1 1 0 0
  own13_probe_check "$file" nonPinnedWith 0 0 0 0 1 0
  own13_probe_check "$file" nonPinnedAsync 0 0 0 0 1 0
}

assert_own13() {
  local key expected_hex
  # Episode 1: eager recvOnDeliverRoute.
  for key in routeOwnerTid routeExactTid routeShortTid routeEofTid; do
    assert_present "$key" "the OWN13 route $key observation is absent"
  done
  assert_eq routeWarmClass data "OWN13 route warm-up did not return data"
  assert_same_num routeOwnerTid routeExactTid "OWN13 routeExactTid differs from routeOwnerTid"
  assert_same_num routeOwnerTid routeShortTid "OWN13 routeShortTid differs from routeOwnerTid"
  assert_same_num routeOwnerTid routeEofTid "OWN13 routeEofTid differs from routeOwnerTid"
  assert_eq routeExactClass data "OWN13 routeExact did not complete as data"
  expected_hex="$(expected_hex_of 'OWN1')"
  assert_eq routeExactHex "$expected_hex" "OWN13 routeExact hex differs"
  assert_num_eq routeExactLen 4 "OWN13 routeExact length is not 4"
  assert_num_eq routeExactSize 4 "OWN13 routeExact requested size is not 4"
  assert_hex_len routeExactHex routeExactLen "OWN13 routeExact hex length differs from routeExactLen"
  assert_num_eq routeExactDelta 0 "OWN13 routeExact pinnedTaken delta is not zero"
  assert_eq routeShortClass data "OWN13 routeShort did not complete as data"
  expected_hex="$(expected_hex_of '3-route')"
  assert_eq routeShortHex "$expected_hex" "OWN13 routeShort hex differs"
  assert_num_eq routeShortLen 7 "OWN13 routeShort length is not 7"
  assert_num_eq routeShortSize 64 "OWN13 routeShort requested size is not 64"
  assert_hex_len routeShortHex routeShortLen "OWN13 routeShort hex length differs from routeShortLen"
  assert_num_eq routeShortDelta 0 "OWN13 routeShort pinnedTaken delta is not zero"
  assert_eq routeEofClass eof "OWN13 routeEof did not complete as eof"
  assert_num_gt routeEofDelta 0 "OWN13 routeEof pinnedTaken delta is not positive"

  # Episode 2: eager recv?.
  for key in recvQOwnerTid recvQData1Tid recvQData2Tid recvQEofTid; do
    assert_present "$key" "the OWN13 recvQ $key observation is absent"
  done
  assert_eq recvQWarmClass data "OWN13 recvQ warm-up did not return data"
  assert_same_num recvQOwnerTid recvQData1Tid "OWN13 recvQData1Tid differs from recvQOwnerTid"
  assert_same_num recvQOwnerTid recvQData2Tid "OWN13 recvQData2Tid differs from recvQOwnerTid"
  assert_same_num recvQOwnerTid recvQEofTid "OWN13 recvQEofTid differs from recvQOwnerTid"
  assert_eq recvQData1Class data "OWN13 recvQData1 did not complete as data"
  expected_hex="$(expected_hex_of 'OWN1')"
  assert_eq recvQData1Hex "$expected_hex" "OWN13 recvQData1 hex differs"
  assert_num_eq recvQData1Len 4 "OWN13 recvQData1 length is not 4"
  assert_num_eq recvQData1Size 4 "OWN13 recvQData1 requested size is not 4"
  assert_hex_len recvQData1Hex recvQData1Len "OWN13 recvQData1 hex length differs from recvQData1Len"
  assert_num_eq recvQData1Delta 0 "OWN13 recvQData1 pinnedTaken delta is not zero"
  assert_eq recvQData2Class data "OWN13 recvQData2 did not complete as data"
  expected_hex="$(expected_hex_of '3-recvq')"
  assert_eq recvQData2Hex "$expected_hex" "OWN13 recvQData2 hex differs"
  assert_num_eq recvQData2Len 7 "OWN13 recvQData2 length is not 7"
  assert_num_eq recvQData2Size 64 "OWN13 recvQData2 requested size is not 64"
  assert_hex_len recvQData2Hex recvQData2Len "OWN13 recvQData2 hex length differs from recvQData2Len"
  assert_num_eq recvQData2Delta 0 "OWN13 recvQData2 pinnedTaken delta is not zero"
  assert_eq recvQEofClass eof "OWN13 recvQEof did not complete as eof"
  assert_num_gt recvQEofDelta 0 "OWN13 recvQEof pinnedTaken delta is not positive"

  # Episode 3: eager recvWithPinned default controls, repeated EOF.
  for key in withPOwnerTid withPData1Tid withPData2Tid withPEofTid; do
    assert_present "$key" "the OWN13 withP $key observation is absent"
  done
  assert_eq withPWarmClass data "OWN13 withP warm-up did not return data"
  assert_same_num withPOwnerTid withPData1Tid "OWN13 withPData1Tid differs from withPOwnerTid"
  assert_same_num withPOwnerTid withPData2Tid "OWN13 withPData2Tid differs from withPOwnerTid"
  assert_same_num withPOwnerTid withPEofTid "OWN13 withPEofTid differs from withPOwnerTid"
  assert_eq withPData1Class data "OWN13 withPData1 did not complete as data"
  expected_hex="$(expected_hex_of 'OWN1')"
  assert_eq withPData1Hex "$expected_hex" "OWN13 withPData1 hex differs"
  assert_num_eq withPData1Len 4 "OWN13 withPData1 length is not 4"
  assert_num_eq withPData1Size 4 "OWN13 withPData1 requested size is not 4"
  assert_hex_len withPData1Hex withPData1Len "OWN13 withPData1 hex length differs from withPData1Len"
  assert_num_eq withPData1Delta 0 "OWN13 withPData1 pinnedTaken delta is not zero"
  assert_eq withPData2Class data "OWN13 withPData2 did not complete as data"
  expected_hex="$(expected_hex_of '3-withp')"
  assert_eq withPData2Hex "$expected_hex" "OWN13 withPData2 hex differs"
  assert_num_eq withPData2Len 7 "OWN13 withPData2 length is not 7"
  assert_num_eq withPData2Size 64 "OWN13 withPData2 requested size is not 64"
  assert_hex_len withPData2Hex withPData2Len "OWN13 withPData2 hex length differs from withPData2Len"
  assert_num_eq withPData2Delta 0 "OWN13 withPData2 pinnedTaken delta is not zero"
  assert_eq withPEofClass eof "OWN13 withPEof did not complete as eof"
  assert_num_gt withPEofDelta 0 "OWN13 withPEof pinnedTaken delta is not positive"
  assert_eq withPEofAgainClass eof "OWN13 withPEofAgain did not complete as eof"
  assert_num_eq withPEofAgainDelta 0 "OWN13 withPEofAgain pinnedTaken delta is not zero"

  # Episode 4: behavior-only recvWith? through route.run.
  for key in withQOwnerTid withQData1Tid withQData2Tid withQEofTid; do
    assert_present "$key" "the OWN13 withQ $key observation is absent"
  done
  assert_same_num withQOwnerTid withQData1Tid "OWN13 withQData1Tid differs from withQOwnerTid"
  assert_same_num withQOwnerTid withQData2Tid "OWN13 withQData2Tid differs from withQOwnerTid"
  assert_same_num withQOwnerTid withQEofTid "OWN13 withQEofTid differs from withQOwnerTid"
  assert_eq withQData1Class data "OWN13 withQData1 did not complete as data"
  expected_hex="$(expected_hex_of 'with')"
  assert_eq withQData1Hex "$expected_hex" "OWN13 withQData1 hex differs"
  assert_num_eq withQData1Len 4 "OWN13 withQData1 length is not 4"
  assert_num_eq withQData1Size 4 "OWN13 withQData1 requested size is not 4"
  assert_hex_len withQData1Hex withQData1Len "OWN13 withQData1 hex length differs from withQData1Len"
  assert_eq withQData2Class data "OWN13 withQData2 did not complete as data"
  expected_hex="$(expected_hex_of 'q')"
  assert_eq withQData2Hex "$expected_hex" "OWN13 withQData2 hex differs"
  assert_num_eq withQData2Len 1 "OWN13 withQData2 length is not 1"
  assert_num_eq withQData2Size 64 "OWN13 withQData2 requested size is not 64"
  assert_hex_len withQData2Hex withQData2Len "OWN13 withQData2 hex length differs from withQData2Len"
  assert_eq withQEofClass eof "OWN13 withQEof did not complete as eof"

  # Episode 5: behavior-only recvAsync through route.run.
  for key in asyncOwnerTid asyncData1Tid asyncData2Tid asyncEofTid; do
    assert_present "$key" "the OWN13 async $key observation is absent"
  done
  assert_same_num asyncOwnerTid asyncData1Tid "OWN13 asyncData1Tid differs from asyncOwnerTid"
  assert_same_num asyncOwnerTid asyncData2Tid "OWN13 asyncData2Tid differs from asyncOwnerTid"
  assert_same_num asyncOwnerTid asyncEofTid "OWN13 asyncEofTid differs from asyncOwnerTid"
  assert_eq asyncData1Class data "OWN13 asyncData1 did not complete as data"
  expected_hex="$(expected_hex_of 'asyn')"
  assert_eq asyncData1Hex "$expected_hex" "OWN13 asyncData1 hex differs"
  assert_num_eq asyncData1Len 4 "OWN13 asyncData1 length is not 4"
  assert_num_eq asyncData1Size 4 "OWN13 asyncData1 requested size is not 4"
  assert_hex_len asyncData1Hex asyncData1Len "OWN13 asyncData1 hex length differs from asyncData1Len"
  assert_eq asyncData2Class data "OWN13 asyncData2 did not complete as data"
  expected_hex="$(expected_hex_of 'c-ok')"
  assert_eq asyncData2Hex "$expected_hex" "OWN13 asyncData2 hex differs"
  assert_num_eq asyncData2Len 4 "OWN13 asyncData2 length is not 4"
  assert_num_eq asyncData2Size 64 "OWN13 asyncData2 requested size is not 64"
  assert_hex_len asyncData2Hex asyncData2Len "OWN13 asyncData2 hex length differs from asyncData2Len"
  assert_eq asyncEofClass eof "OWN13 asyncEof did not complete as eof"

  # Episode 6: parked no-bytes fallback control.
  assert_present fallbackOwnerTid "the OWN13 fallbackOwnerTid observation is absent"
  assert_eq fallbackFence 1 "OWN13 fallback owner-lane fence did not run"
  assert_eq fallbackClass data "OWN13 fallback did not complete as data"
  expected_hex="$(expected_hex_of 'OWN13-fallback')"
  assert_eq fallbackHex "$expected_hex" "OWN13 fallback hex differs"
  assert_num_eq fallbackLen 14 "OWN13 fallback length is not 14"
  assert_num_eq fallbackSize 64 "OWN13 fallback requested size is not 64"
  assert_hex_len fallbackHex fallbackLen "OWN13 fallback hex length differs from fallbackLen"
  assert_num_gt fallbackDelta 0 "OWN13 fallback pinnedTaken delta is not positive"

  # Episode 7: ready caller-stop fallback with buffered remainder, then retained bytes.
  assert_present controlsOwnerTid "the OWN13 controlsOwnerTid observation is absent"
  assert_eq controlsClass error "OWN13 controls receive did not fail"
  assert_eq controlsErrKind cancelled "OWN13 controls receive error is not cancelled"
  assert_num_eq controlsDetailLen 0 "OWN13 controls cancellation carried a detail"
  assert_num_gt controlsDelta 0 "OWN13 controls pinnedTaken delta is not positive"
  assert_present controlsRetainTid "the OWN13 controlsRetainTid observation is absent"
  assert_same_num controlsRetainTid controlsOwnerTid "OWN13 controlsRetainTid differs from controlsOwnerTid"
  assert_eq controlsRetainClass data "OWN13 controls retain did not complete as data"
  expected_hex="$(expected_hex_of 'OWN13-keep')"
  assert_eq controlsRetainHex "$expected_hex" "OWN13 controls retain hex differs"
  assert_num_eq controlsRetainLen 10 "OWN13 controls retain length is not 10"
  assert_num_eq controlsRetainSize 64 "OWN13 controls retain requested size is not 64"
  assert_hex_len controlsRetainHex controlsRetainLen "OWN13 controls retain hex length differs from controlsRetainLen"
  assert_num_eq controlsRetainDelta 0 "OWN13 controls retain pinnedTaken delta is not zero"

  # Episode 8: explicit close then default receive.
  assert_present closedOwnerTid "the OWN13 closedOwnerTid observation is absent"
  assert_eq closedClass error "OWN13 closed receive did not fail"
  assert_eq closedErrKind io "OWN13 closed receive error is not io"
  assert_num_gt closedDetailLen 0 "OWN13 closed receive error detail is empty"
  assert_num_gt closedDelta 0 "OWN13 closed pinnedTaken delta is not positive"

  # Episode 9: foreign-lane refusal control.
  assert_present foreignOwnerTid "the OWN13 foreignOwnerTid observation is absent"
  assert_present foreignCallerTid "the OWN13 foreignCallerTid observation is absent"
  assert_present foreignBodyTid "the OWN13 foreignBodyTid observation is absent"
  assert_eq foreignSettlement completed "OWN13 foreign entry did not settle completed"
  assert_same_num foreignBodyTid foreignCallerTid "OWN13 foreignBodyTid differs from foreignCallerTid"
  assert_num_ne foreignOwnerTid foreignBodyTid "OWN13 foreign body ran on the owner identity"
  assert_eq foreignClass error "OWN13 foreign receive did not fail"
  assert_eq foreignErrKind io "OWN13 foreign refusal is not io"
  assert_num_gt foreignDetailLen 0 "OWN13 foreign refusal detail is empty"

  # Compiled pinned-body carried recvWith? and recvAsync episodes.
  assert_present compiledWithN1OwnerTid "OWN13 compiledWithN1OwnerTid is absent"
  assert_same_num compiledWithN1OwnerTid compiledWithN1Tid "OWN13 compiledWithN1Tid differs from owner"
  assert_eq compiledWithN1WarmClass data "OWN13 compiledWithN1 warm-up did not return data"
  assert_eq compiledWithN1Class data "OWN13 compiledWithN1 did not return data"
  expected_hex="$(expected_hex_of 'ABCDEFGH')"
  assert_eq compiledWithN1Hex "$expected_hex" "OWN13 compiledWithN1 hex differs"
  assert_num_eq compiledWithN1Len 8 "OWN13 compiledWithN1 length is not 8"
  assert_num_eq compiledWithN1Size 8 "OWN13 compiledWithN1 requested size is not 8"
  assert_hex_len compiledWithN1Hex compiledWithN1Len "OWN13 compiledWithN1 hex length differs"
  assert_num_eq compiledWithN1Delta 0 "OWN13 compiledWithN1 eager pinnedTaken delta is not zero"
  assert_eq compiledWithN1EofClass eof "OWN13 compiledWithN1 first EOF class differs"
  assert_num_gt compiledWithN1EofDelta 0 "OWN13 compiledWithN1 first EOF delta is not positive"
  assert_eq compiledWithN1EofAgainClass eof "OWN13 compiledWithN1 repeated EOF class differs"
  assert_num_eq compiledWithN1EofAgainDelta 0 "OWN13 compiledWithN1 repeated EOF delta is not zero"

  assert_present compiledWithN4OwnerTid "OWN13 compiledWithN4OwnerTid is absent"
  assert_same_num compiledWithN4OwnerTid compiledWithN4Tid "OWN13 compiledWithN4Tid differs from owner"
  assert_eq compiledWithN4WarmClass data "OWN13 compiledWithN4 warm-up did not return data"
  assert_eq compiledWithN4Class data "OWN13 compiledWithN4 did not return data"
  expected_hex="$(expected_hex_of 'ABCDEFGHIJKLMNOPQRSTUVWXYZ012345')"
  assert_eq compiledWithN4Hex "$expected_hex" "OWN13 compiledWithN4 hex differs"
  assert_num_eq compiledWithN4Len 32 "OWN13 compiledWithN4 length is not 32"
  assert_num_eq compiledWithN4Size 8 "OWN13 compiledWithN4 requested size is not 8"
  assert_hex_len compiledWithN4Hex compiledWithN4Len "OWN13 compiledWithN4 hex length differs"
  assert_num_eq compiledWithN4Delta 0 "OWN13 compiledWithN4 eager pinnedTaken delta is not zero"
  assert_same_num compiledWithN4Delta compiledWithN1Delta "OWN13 compiledWithN4 growth differs from N=1"
  assert_eq compiledWithN4EofClass eof "OWN13 compiledWithN4 first EOF class differs"
  assert_num_gt compiledWithN4EofDelta 0 "OWN13 compiledWithN4 first EOF delta is not positive"
  assert_eq compiledWithN4EofAgainClass eof "OWN13 compiledWithN4 repeated EOF class differs"
  assert_num_eq compiledWithN4EofAgainDelta 0 "OWN13 compiledWithN4 repeated EOF delta is not zero"

  assert_present compiledAsyncN1OwnerTid "OWN13 compiledAsyncN1OwnerTid is absent"
  assert_same_num compiledAsyncN1OwnerTid compiledAsyncN1Tid "OWN13 compiledAsyncN1Tid differs from owner"
  assert_eq compiledAsyncN1WarmClass data "OWN13 compiledAsyncN1 warm-up did not return data"
  assert_eq compiledAsyncN1Class data "OWN13 compiledAsyncN1 did not return data"
  expected_hex="$(expected_hex_of 'abcdefgh')"
  assert_eq compiledAsyncN1Hex "$expected_hex" "OWN13 compiledAsyncN1 hex differs"
  assert_num_eq compiledAsyncN1Len 8 "OWN13 compiledAsyncN1 length is not 8"
  assert_num_eq compiledAsyncN1Size 8 "OWN13 compiledAsyncN1 requested size is not 8"
  assert_hex_len compiledAsyncN1Hex compiledAsyncN1Len "OWN13 compiledAsyncN1 hex length differs"
  assert_num_eq compiledAsyncN1Delta 0 "OWN13 compiledAsyncN1 eager pinnedTaken delta is not zero"
  assert_eq compiledAsyncN1EofClass eof "OWN13 compiledAsyncN1 first EOF class differs"
  assert_num_gt compiledAsyncN1EofDelta 0 "OWN13 compiledAsyncN1 first EOF delta is not positive"
  assert_eq compiledAsyncN1EofAgainClass eof "OWN13 compiledAsyncN1 repeated EOF class differs"
  assert_num_eq compiledAsyncN1EofAgainDelta 0 "OWN13 compiledAsyncN1 repeated EOF delta is not zero"

  assert_present compiledAsyncN4OwnerTid "OWN13 compiledAsyncN4OwnerTid is absent"
  assert_same_num compiledAsyncN4OwnerTid compiledAsyncN4Tid "OWN13 compiledAsyncN4Tid differs from owner"
  assert_eq compiledAsyncN4WarmClass data "OWN13 compiledAsyncN4 warm-up did not return data"
  assert_eq compiledAsyncN4Class data "OWN13 compiledAsyncN4 did not return data"
  expected_hex="$(expected_hex_of 'abcdefghijklmnopqrstuvwxyz012345')"
  assert_eq compiledAsyncN4Hex "$expected_hex" "OWN13 compiledAsyncN4 hex differs"
  assert_num_eq compiledAsyncN4Len 32 "OWN13 compiledAsyncN4 length is not 32"
  assert_num_eq compiledAsyncN4Size 8 "OWN13 compiledAsyncN4 requested size is not 8"
  assert_hex_len compiledAsyncN4Hex compiledAsyncN4Len "OWN13 compiledAsyncN4 hex length differs"
  assert_num_eq compiledAsyncN4Delta 0 "OWN13 compiledAsyncN4 eager pinnedTaken delta is not zero"
  assert_same_num compiledAsyncN4Delta compiledAsyncN1Delta "OWN13 compiledAsyncN4 growth differs from N=1"
  assert_eq compiledAsyncN4EofClass eof "OWN13 compiledAsyncN4 first EOF class differs"
  assert_num_gt compiledAsyncN4EofDelta 0 "OWN13 compiledAsyncN4 first EOF delta is not positive"
  assert_eq compiledAsyncN4EofAgainClass eof "OWN13 compiledAsyncN4 repeated EOF class differs"
  assert_num_eq compiledAsyncN4EofAgainDelta 0 "OWN13 compiledAsyncN4 repeated EOF delta is not zero"

  # Compiled controls-present ready-stop fallback and retained eager bytes.
  assert_present compiledCtrlOwnerTid "OWN13 compiledCtrlOwnerTid is absent"
  assert_eq compiledCtrlWarmClass data "OWN13 compiledCtrl warm-up did not return data"
  assert_eq compiledCtrlClass error "OWN13 compiledCtrl did not fail"
  assert_eq compiledCtrlErrKind cancelled "OWN13 compiledCtrl error is not cancelled"
  assert_num_eq compiledCtrlDetailLen 0 "OWN13 compiledCtrl cancellation carried a detail"
  assert_num_gt compiledCtrlDelta 0 "OWN13 compiledCtrl pinnedTaken delta is not positive"
  assert_same_num compiledCtrlOwnerTid compiledCtrlTid "OWN13 compiledCtrlTid differs from owner"
  assert_eq compiledCtrlRetainClass data "OWN13 compiledCtrlRetain did not return data"
  expected_hex="$(expected_hex_of 'COWN13-c13keep')"
  assert_eq compiledCtrlRetainHex "$expected_hex" "OWN13 compiledCtrlRetain hex differs"
  assert_num_eq compiledCtrlRetainLen 14 "OWN13 compiledCtrlRetain length is not 14"
  assert_num_eq compiledCtrlRetainSize 64 "OWN13 compiledCtrlRetain requested size is not 64"
  assert_hex_len compiledCtrlRetainHex compiledCtrlRetainLen "OWN13 compiledCtrlRetain hex length differs"
  assert_num_eq compiledCtrlRetainDelta 0 "OWN13 compiledCtrlRetain eager delta is not zero"

  # Compiled parked fallback with owner-lane fence.
  assert_present compiledFbOwnerTid "OWN13 compiledFbOwnerTid is absent"
  assert_same_num compiledFbOwnerTid compiledFbTid "OWN13 compiledFbTid differs from owner"
  assert_eq compiledFbFence 1 "OWN13 compiledFb owner-lane fence did not run"
  assert_eq compiledFbClass data "OWN13 compiledFb did not return data"
  expected_hex="$(expected_hex_of 'OWN13-cwf')"
  assert_eq compiledFbHex "$expected_hex" "OWN13 compiledFb hex differs"
  assert_num_eq compiledFbLen 9 "OWN13 compiledFb length is not 9"
  assert_num_eq compiledFbSize 64 "OWN13 compiledFb requested size is not 64"
  assert_hex_len compiledFbHex compiledFbLen "OWN13 compiledFb hex length differs"
  assert_num_gt compiledFbDelta 0 "OWN13 compiledFb pinnedTaken delta is not positive"

  # Stored/aliased/ascribed/different-pc operand lowering controls.
  assert_present lowerOwnerTid "OWN13 lowerOwnerTid is absent"
  assert_eq lowerWarmClass data "OWN13 lower warm-up did not return data"
  for key in lowerStoredTid lowerAliasedTid lowerAscribedTid lowerDiffPcTid; do
    assert_same_num "$key" lowerOwnerTid "OWN13 $key differs from lowerOwnerTid"
  done
  expected_hex="$(expected_hex_of 'STOR')"
  assert_eq lowerStoredClass data "OWN13 lowerStored did not return data"
  assert_eq lowerStoredHex "$expected_hex" "OWN13 lowerStored hex differs"
  assert_num_eq lowerStoredLen 4 "OWN13 lowerStored length is not 4"
  assert_num_eq lowerStoredSize 4 "OWN13 lowerStored requested size is not 4"
  assert_hex_len lowerStoredHex lowerStoredLen "OWN13 lowerStored hex length differs"
  assert_num_gt lowerStoredDelta 0 "OWN13 lowerStored generic pinnedTaken delta is not positive"
  expected_hex="$(expected_hex_of 'ALIA')"
  assert_eq lowerAliasedClass data "OWN13 lowerAliased did not return data"
  assert_eq lowerAliasedHex "$expected_hex" "OWN13 lowerAliased hex differs"
  assert_num_eq lowerAliasedLen 4 "OWN13 lowerAliased length is not 4"
  assert_num_eq lowerAliasedSize 4 "OWN13 lowerAliased requested size is not 4"
  assert_hex_len lowerAliasedHex lowerAliasedLen "OWN13 lowerAliased hex length differs"
  assert_num_gt lowerAliasedDelta 0 "OWN13 lowerAliased generic pinnedTaken delta is not positive"
  expected_hex="$(expected_hex_of 'ASCR')"
  assert_eq lowerAscribedClass data "OWN13 lowerAscribed did not return data"
  assert_eq lowerAscribedHex "$expected_hex" "OWN13 lowerAscribed hex differs"
  assert_num_eq lowerAscribedLen 4 "OWN13 lowerAscribed length is not 4"
  assert_num_eq lowerAscribedSize 4 "OWN13 lowerAscribed requested size is not 4"
  assert_hex_len lowerAscribedHex lowerAscribedLen "OWN13 lowerAscribed hex length differs"
  assert_num_gt lowerAscribedDelta 0 "OWN13 lowerAscribed generic pinnedTaken delta is not positive"
  expected_hex="$(expected_hex_of 'DIFF')"
  assert_eq lowerDiffPcClass data "OWN13 lowerDiffPc did not return data"
  assert_eq lowerDiffPcHex "$expected_hex" "OWN13 lowerDiffPc hex differs"
  assert_num_eq lowerDiffPcLen 4 "OWN13 lowerDiffPc length is not 4"
  assert_num_eq lowerDiffPcSize 4 "OWN13 lowerDiffPc requested size is not 4"
  assert_hex_len lowerDiffPcHex lowerDiffPcLen "OWN13 lowerDiffPc hex length differs"
  assert_num_gt lowerDiffPcDelta 0 "OWN13 lowerDiffPc generic pinnedTaken delta is not positive"

  assert_own13_lowering_probe
}

assert_own12() {
  local key expected_hex
  # Episode A: recvOnDeliverRoute exact/short/no-loss/EOF (eager route).
  for key in routeOwnerTid routeExactTid routeShortTid routeEofTid; do
    assert_present "$key" "the OWN12 route $key observation is absent"
  done
  assert_same_num routeOwnerTid routeExactTid "OWN12 routeExactTid differs from routeOwnerTid"
  assert_same_num routeOwnerTid routeShortTid "OWN12 routeShortTid differs from routeOwnerTid"
  assert_same_num routeOwnerTid routeEofTid "OWN12 routeEofTid differs from routeOwnerTid"
  assert_eq routeExactClass data "OWN12 routeExact did not complete as data"
  expected_hex="$(expected_hex_of 'OWN12-ab')"
  assert_eq routeExactHex "$expected_hex" "OWN12 routeExact hex differs"
  assert_num_eq routeExactLen 8 "OWN12 routeExact length is not 8"
  assert_num_eq routeExactSize 8 "OWN12 routeExact requested size is not 8"
  assert_num_eq routeExactCount 1 "OWN12 routeExact did not settle exactly once"
  assert_hex_len routeExactHex routeExactLen "OWN12 routeExact hex length differs from routeExactLen"
  assert_eq routeShortClass data "OWN12 routeShort did not complete as data"
  expected_hex="$(expected_hex_of 'cd-efgh')"
  assert_eq routeShortHex "$expected_hex" "OWN12 routeShort hex differs"
  assert_num_eq routeShortLen 7 "OWN12 routeShort length is not 7"
  assert_num_eq routeShortSize 64 "OWN12 routeShort requested size is not 64"
  assert_num_eq routeShortCount 1 "OWN12 routeShort did not settle exactly once"
  assert_hex_len routeShortHex routeShortLen "OWN12 routeShort hex length differs from routeShortLen"
  assert_eq routeEofClass eof "OWN12 routeEof did not complete as eof"
  assert_num_eq routeEofCount 1 "OWN12 routeEof did not settle exactly once"

  # Episode B: recv? data/short/no-loss/EOF (eager route).
  for key in recvQOwnerTid recvQData1Tid recvQData2Tid recvQEofTid; do
    assert_present "$key" "the OWN12 recvQ $key observation is absent"
  done
  assert_same_num recvQOwnerTid recvQData1Tid "OWN12 recvQData1Tid differs from recvQOwnerTid"
  assert_same_num recvQOwnerTid recvQData2Tid "OWN12 recvQData2Tid differs from recvQOwnerTid"
  assert_same_num recvQOwnerTid recvQEofTid "OWN12 recvQEofTid differs from recvQOwnerTid"
  assert_eq recvQData1Class data "OWN12 recvQData1 did not complete as data"
  expected_hex="$(expected_hex_of 'recv')"
  assert_eq recvQData1Hex "$expected_hex" "OWN12 recvQData1 hex differs"
  assert_num_eq recvQData1Len 4 "OWN12 recvQData1 length is not 4"
  assert_num_eq recvQData1Size 4 "OWN12 recvQData1 requested size is not 4"
  assert_num_eq recvQData1Count 1 "OWN12 recvQData1 did not settle exactly once"
  assert_hex_len recvQData1Hex recvQData1Len "OWN12 recvQData1 hex length differs from recvQData1Len"
  assert_eq recvQData2Class data "OWN12 recvQData2 did not complete as data"
  expected_hex="$(expected_hex_of '?-ok')"
  assert_eq recvQData2Hex "$expected_hex" "OWN12 recvQData2 hex differs"
  assert_num_eq recvQData2Len 4 "OWN12 recvQData2 length is not 4"
  assert_num_eq recvQData2Size 64 "OWN12 recvQData2 requested size is not 64"
  assert_num_eq recvQData2Count 1 "OWN12 recvQData2 did not settle exactly once"
  assert_hex_len recvQData2Hex recvQData2Len "OWN12 recvQData2 hex length differs from recvQData2Len"
  assert_eq recvQEofClass eof "OWN12 recvQEof did not complete as eof"
  assert_num_eq recvQEofCount 1 "OWN12 recvQEof did not settle exactly once"

  # Episode C: recvWithPinned default no-controls data, short, EOF, read-win vs late stop.
  for key in withPOwnerTid withPData1Tid withPData2Tid withPEofTid; do
    assert_present "$key" "the OWN12 withP $key observation is absent"
  done
  assert_same_num withPOwnerTid withPData1Tid "OWN12 withPData1Tid differs from withPOwnerTid"
  assert_same_num withPOwnerTid withPData2Tid "OWN12 withPData2Tid differs from withPOwnerTid"
  assert_same_num withPOwnerTid withPEofTid "OWN12 withPEofTid differs from withPOwnerTid"
  assert_eq withPData1Class data "OWN12 withPData1 did not complete as data"
  expected_hex="$(expected_hex_of 'with')"
  assert_eq withPData1Hex "$expected_hex" "OWN12 withPData1 hex differs"
  assert_num_eq withPData1Len 4 "OWN12 withPData1 length is not 4"
  assert_num_eq withPData1Size 4 "OWN12 withPData1 requested size is not 4"
  assert_num_eq withPData1Count 1 "OWN12 withPData1 did not settle exactly once"
  assert_hex_len withPData1Hex withPData1Len "OWN12 withPData1 hex length differs from withPData1Len"
  assert_eq withPLateStopTokenSet 1 "OWN12 late stop did not set its token"
  assert_num_eq withPData1CountAfterStop 1 "OWN12 late stop resettled or replaced the data winner"
  assert_eq withPData2Class data "OWN12 withPData2 did not complete as data"
  expected_hex="$(expected_hex_of 'p-a')"
  assert_eq withPData2Hex "$expected_hex" "OWN12 withPData2 hex differs"
  assert_num_eq withPData2Len 3 "OWN12 withPData2 length is not 3"
  assert_num_eq withPData2Size 64 "OWN12 withPData2 requested size is not 64"
  assert_num_eq withPData2Count 1 "OWN12 withPData2 did not settle exactly once"
  assert_hex_len withPData2Hex withPData2Len "OWN12 withPData2 hex length differs from withPData2Len"
  assert_eq withPEofClass eof "OWN12 withPEof did not complete as eof"
  assert_num_eq withPEofCount 1 "OWN12 withPEof did not settle exactly once"

  # Episode D: recvWith? through route.run default no-controls.
  for key in withQOwnerTid withQData1Tid withQData2Tid withQEofTid; do
    assert_present "$key" "the OWN12 withQ $key observation is absent"
  done
  assert_same_num withQOwnerTid withQData1Tid "OWN12 withQData1Tid differs from withQOwnerTid"
  assert_same_num withQOwnerTid withQData2Tid "OWN12 withQData2Tid differs from withQOwnerTid"
  assert_same_num withQOwnerTid withQEofTid "OWN12 withQEofTid differs from withQOwnerTid"
  assert_eq withQData1Class data "OWN12 withQData1 did not complete as data"
  expected_hex="$(expected_hex_of 'with')"
  assert_eq withQData1Hex "$expected_hex" "OWN12 withQData1 hex differs"
  assert_num_eq withQData1Len 4 "OWN12 withQData1 length is not 4"
  assert_num_eq withQData1Size 4 "OWN12 withQData1 requested size is not 4"
  assert_num_eq withQData1Count 1 "OWN12 withQData1 did not settle exactly once"
  assert_hex_len withQData1Hex withQData1Len "OWN12 withQData1 hex length differs from withQData1Len"
  assert_eq withQData2Class data "OWN12 withQData2 did not complete as data"
  expected_hex="$(expected_hex_of 'q')"
  assert_eq withQData2Hex "$expected_hex" "OWN12 withQData2 hex differs"
  assert_num_eq withQData2Len 1 "OWN12 withQData2 length is not 1"
  assert_num_eq withQData2Size 64 "OWN12 withQData2 requested size is not 64"
  assert_num_eq withQData2Count 1 "OWN12 withQData2 did not settle exactly once"
  assert_hex_len withQData2Hex withQData2Len "OWN12 withQData2 hex length differs from withQData2Len"
  assert_eq withQEofClass eof "OWN12 withQEof did not complete as eof"
  assert_num_eq withQEofCount 1 "OWN12 withQEof did not settle exactly once"

  # Episode F: recvAsync through route.run.
  for key in asyncOwnerTid asyncData1Tid asyncData2Tid asyncEofTid; do
    assert_present "$key" "the OWN12 async $key observation is absent"
  done
  assert_same_num asyncOwnerTid asyncData1Tid "OWN12 asyncData1Tid differs from asyncOwnerTid"
  assert_same_num asyncOwnerTid asyncData2Tid "OWN12 asyncData2Tid differs from asyncOwnerTid"
  assert_same_num asyncOwnerTid asyncEofTid "OWN12 asyncEofTid differs from asyncOwnerTid"
  assert_eq asyncData1Class data "OWN12 asyncData1 did not complete as data"
  expected_hex="$(expected_hex_of 'asyn')"
  assert_eq asyncData1Hex "$expected_hex" "OWN12 asyncData1 hex differs"
  assert_num_eq asyncData1Len 4 "OWN12 asyncData1 length is not 4"
  assert_num_eq asyncData1Size 4 "OWN12 asyncData1 requested size is not 4"
  assert_num_eq asyncData1Count 1 "OWN12 asyncData1 did not settle exactly once"
  assert_hex_len asyncData1Hex asyncData1Len "OWN12 asyncData1 hex length differs from asyncData1Len"
  assert_eq asyncData2Class data "OWN12 asyncData2 did not complete as data"
  expected_hex="$(expected_hex_of 'c-ok')"
  assert_eq asyncData2Hex "$expected_hex" "OWN12 asyncData2 hex differs"
  assert_num_eq asyncData2Len 4 "OWN12 asyncData2 length is not 4"
  assert_num_eq asyncData2Size 64 "OWN12 asyncData2 requested size is not 64"
  assert_num_eq asyncData2Count 1 "OWN12 asyncData2 did not settle exactly once"
  assert_hex_len asyncData2Hex asyncData2Len "OWN12 asyncData2 hex length differs from asyncData2Len"
  assert_eq asyncEofClass eof "OWN12 asyncEof did not complete as eof"
  assert_num_eq asyncEofCount 1 "OWN12 asyncEof did not settle exactly once"

  # Episode E1: explicit close then recvWithPinned typed error.
  assert_present closeOwnerTid "the OWN12 closeOwnerTid observation is absent"
  assert_eq closeClass error "OWN12 close did not complete as error"
  assert_eq closeErrKind io "OWN12 close error is not io"
  assert_num_gt closeDetailLen 0 "OWN12 close error detail is empty"
  assert_num_eq closeCount 1 "OWN12 close did not settle exactly once"

  # Episode E2: parked recvWithPinned settled by coordinator stop with typed .closed.
  assert_present stopOwnerTid "the OWN12 stopOwnerTid observation is absent"
  assert_eq stopClass error "OWN12 stop did not complete as error"
  assert_eq stopErrKind closed "OWN12 stop error is not closed"
  assert_num_eq stopDetailLen 0 "OWN12 stop error carried a detail"
  assert_num_eq stopCount 1 "OWN12 stop did not settle exactly once"

  # Episode E3: cancel ready first-wins, recvWith? cancel, no-loss bytes after canceled consumer.
  assert_present cancelOwnerTid "the OWN12 cancelOwnerTid observation is absent"
  assert_eq cancelClass error "OWN12 cancel did not complete as error"
  assert_eq cancelErrKind cancelled "OWN12 cancel error is not cancelled"
  assert_num_eq cancelDetailLen 0 "OWN12 cancel error carried a detail"
  assert_num_eq cancelCount 1 "OWN12 cancel did not settle exactly once"
  assert_eq cancelTokenSet 1 "OWN12 cancel did not set its token"
  assert_eq withQCancelClass error "OWN12 withQCancel did not complete as error"
  assert_eq withQCancelErrKind cancelled "OWN12 withQCancel error is not cancelled"
  assert_num_eq withQCancelDetailLen 0 "OWN12 withQCancel error carried a detail"
  assert_num_eq withQCancelCount 1 "OWN12 withQCancel did not settle exactly once"
  assert_eq keepClass data "OWN12 keep did not complete as data"
  expected_hex="$(expected_hex_of 'OWN12-keep')"
  assert_eq keepHex "$expected_hex" "OWN12 keep hex differs"
  assert_num_eq keepLen 10 "OWN12 keep length is not 10"
  assert_num_eq keepSize 64 "OWN12 keep requested size is not 64"
  assert_num_eq keepCount 1 "OWN12 keep did not settle exactly once"
  assert_hex_len keepHex keepLen "OWN12 keep hex length differs from keepLen"
  assert_present keepTid "the OWN12 keepTid observation is absent"
  assert_same_num keepTid cancelOwnerTid "OWN12 keepTid differs from cancelOwnerTid"

  # Episode E4: foreign-lane refusal typed .io.
  assert_present foreignOwnerTid "the OWN12 foreignOwnerTid observation is absent"
  assert_present foreignCallerTid "the OWN12 foreignCallerTid observation is absent"
  assert_present foreignBodyTid "the OWN12 foreignBodyTid observation is absent"
  assert_same_num foreignBodyTid foreignCallerTid "OWN12 foreignBodyTid differs from foreignCallerTid"
  assert_num_ne foreignOwnerTid foreignBodyTid "OWN12 foreign body ran on the owner identity"
  assert_eq foreignSettlement completed "OWN12 foreign entry did not settle completed"
  assert_eq foreignClass error "OWN12 foreign receive did not fail"
  assert_eq foreignErrKind io "OWN12 foreign refusal is not io"
  assert_num_gt foreignDetailLen 0 "OWN12 foreign refusal detail is empty"
  assert_num_eq foreignCount 1 "OWN12 foreign receive did not settle exactly once"
}

declare -A MEASURE_N=() MEASURE_MODE=() MEASURE_SENT=() MEASURE_LINE=() CG_OUT=()

run_callgrind_measure() {
  local tag="$1" mode="$2" n="$3"
  local cg="$tmp/cg-$tag.cg" log="$tmp/cg-$tag.log" err="$tmp/cg-$tag.err"
  local parsed="$tmp/cg-$tag.parsed" rc
  timeout "$measure_watchdog" valgrind --tool=callgrind --quiet \
    --callgrind-out-file="$cg" "$tmp/OWN9-measure" measure "$n" "$mode" \
    >"$log" 2>"$err"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "callgrind measurement $tag did not finish within ${measure_watchdog}s" \
      "$(tail -n 20 "$log" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "callgrind measurement $tag exited $rc" \
      "$(tail -n 20 "$log" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  [ -s "$cg" ] || setup_error "callgrind produced no dump for $tag: $cg"
  measure_load_record "$log"
  MEASURE_N["$tag"]="$measure_n"
  MEASURE_MODE["$tag"]="$measure_mode"
  MEASURE_SENT["$tag"]="$measure_sent"
  MEASURE_LINE["$tag"]="$measure_line"
  cg_parse_file "$cg" "$cg_queries" "$parsed"
  CG_OUT["$tag"]="$parsed"
  if [ -n "$scratch_dir" ]; then
    mkdir -p "$scratch_dir" || setup_error "cannot create scratch retention directory: $scratch_dir"
    cp "$cg" "$log" "$err" "$parsed" "$scratch_dir/" ||
      setup_error "cannot retain scratch files for $tag"
  fi
}

assert_measure_record() {
  local tag="$1" mode="$2" n="$3" sent="$4"
  assert_str_val_eq "measurement mode for $tag" "${MEASURE_MODE[$tag]}" "$mode"
  assert_num_val_eq "measurement n for $tag" "${MEASURE_N[$tag]}" "$n"
  assert_num_val_eq "measurement sent for $tag" "${MEASURE_SENT[$tag]}" "$sent"
}

cg_any_positive_increment() {
  local out0="$1" out1="$2" what="$3"
  shift 3
  local sym v0 v1 inc
  for sym in "$@"; do
    cg_get "$out0" total "$sym"; v0="$CG_VALUE"
    cg_get "$out1" total "$sym"; v1="$CG_VALUE"
    inc=$((v1 - v0))
    if [ "$inc" -gt 0 ]; then return 0; fi
  done
  assertion_failed "$what has no positive N=1 minus N=0 increment (detector saw no non-fast path)"
}

assert_slope_zero() {
  local out0="$1" out1="$2" what="$3" sym="$4" v0 v1 inc
  cg_get "$out0" total "$sym"; v0="$CG_VALUE"
  cg_get "$out1" total "$sym"; v1="$CG_VALUE"
  inc=$((v1 - v0))
  [ "$inc" -eq 0 ] ||
    assertion_failed "$what per-send increment for $sym is nonzero (N=0=$v0, N=1000=$v1, delta=$inc)"
}

assert_slope_eq() {
  local out0="$1" out1="$2" what="$3" sym="$4" want="$5" v0 v1 inc
  cg_get "$out0" total "$sym"; v0="$CG_VALUE"
  cg_get "$out1" total "$sym"; v1="$CG_VALUE"
  inc=$((v1 - v0))
  [ "$inc" -eq "$want" ] ||
    assertion_failed "$what per-send increment for $sym is $inc, want $want (N=0=$v0, N=1000=$v1)"
}

assert_slope_between() {
  local out0="$1" out1="$2" what="$3" sym="$4" lo="$5" hi="$6" v0 v1 inc
  cg_get "$out0" total "$sym"; v0="$CG_VALUE"
  cg_get "$out1" total "$sym"; v1="$CG_VALUE"
  inc=$((v1 - v0))
  [ "$inc" -ge "$lo" ] && [ "$inc" -le "$hi" ] ||
    assertion_failed "$what per-send increment for $sym is outside bounded setup-floor band [$lo,$hi] (N=0=$v0, N=1000=$v1, delta=$inc)"
}

assert_count_delta_eq() {
  local out0="$1" out1="$2" what="$3" sym="$4" want="$5" v0 v1 d
  cg_get "$out0" total "$sym"; v0="$CG_VALUE"
  cg_get "$out1" total "$sym"; v1="$CG_VALUE"
  d=$((v1 - v0))
  [ "$d" -eq "$want" ] ||
    assertion_failed "$what increment for $sym is $d, want $want (base=$v0, target=$v1)"
}

assert_count_delta_between() {
  local out0="$1" out1="$2" what="$3" sym="$4" lo="$5" hi="$6" v0 v1 d
  cg_get "$out0" total "$sym"; v0="$CG_VALUE"
  cg_get "$out1" total "$sym"; v1="$CG_VALUE"
  d=$((v1 - v0))
  [ "$d" -ge "$lo" ] && [ "$d" -le "$hi" ] ||
    assertion_failed "$what increment for $sym is $d outside bounded setup-floor band [$lo,$hi] (base=$v0, target=$v1)"
}

assert_any_positive_total() {
  local out="$1" what="$2"
  shift 2
  local sym v
  for sym in "$@"; do
    cg_get "$out" total "$sym"; v="$CG_VALUE"
    if [ "$v" -gt 0 ]; then return 0; fi
  done
  assertion_failed "$what has no positive total on the same detector"
}

assert_symbol_positive_total() {
  local out="$1" what="$2" sym="$3" v
  cg_get "$out" total "$sym"; v="$CG_VALUE"
  [ "$v" -gt 0 ] ||
    assertion_failed "$what has zero total for $sym"
}

assert_owner_zero_delta() {
  local out0="$1" out1="$2" what="$3" sym
  for sym in np_ctx_owner_read np_ctx_owner_read_take np_uv_ctx_take_t; do
    assert_count_delta_eq "$out0" "$out1" "$what owner-read zero" "$sym" 0
  done
}

assert_forbidden_delta_zero() {
  local out0="$1" out1="$2" what="$3" sym v0 v1 d
  for sym in "${CG_MUTEX_SYMBOLS[@]}" "${CG_CONDVAR_SYMBOLS[@]}" \
      "${CG_LOCK_EXTRA_SYMBOLS[@]}" "${CG_RAW_REG_SYMBOLS[@]}" \
      "${CG_DIRECT_SYMBOLS[@]}" "${CG_DIRECT_EXTRA_SYMBOLS[@]}" \
      "${CG_RECV_DIRECT_SYMBOLS[@]}" "${CG_FAST_WRITE_EXPORTS[@]}" \
      "${CG_STOP_SYMBOLS[@]}" "${CG_STOP_EXTRA_SYMBOLS[@]}" \
      "${CG_LEAF_SYMBOLS[@]}" "${CG_CANCEL_SYMBOLS[@]}" \
      "${CG_JOIN_SYMBOLS[@]}" "${CG_JOIN_EXTRA_SYMBOLS[@]}" \
      "${CG_PINNED_CELL_SYMBOLS[@]}" "${CG_ICF_MUTEX_SYMBOLS[@]}"; do
    cg_get "$out0" total "$sym"; v0="$CG_VALUE"
    cg_get "$out1" total "$sym"; v1="$CG_VALUE"
    d=$((v1 - v0))
    case "$sym" in
      pthread_mutex_lock@@GLIBC_2.2.5 | pthread_mutex_unlock@@GLIBC_2.2.5 | \
        lean_io_condvar_wait | lean_io_condvar_notify_all)
        [ "$d" -ge -1 ] && [ "$d" -le 1 ] ||
          assertion_failed "$what setup-floor increment for $sym is $d outside [-1,1] (base=$v0, target=$v1)"
        ;;
      *)
        [ "$d" -eq 0 ] ||
          assertion_failed "$what forbidden increment for $sym is $d, want 0 (base=$v0, target=$v1)"
        ;;
    esac
  done
}

assert_positive_family_controls() {
  local out="$1" what="$2"
  assert_any_positive_total "$out" "$what mutex family" "${CG_MUTEX_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what condvar family" "${CG_CONDVAR_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what lock-extra family" "${CG_LOCK_EXTRA_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what raw-registry family" "${CG_RAW_REG_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what direct/read/write/direct-slot family" \
    "${CG_DIRECT_EXTRA_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what receive-read family" "${CG_RECV_DIRECT_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what stop family" "${CG_STOP_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what stop-extra family" "${CG_STOP_EXTRA_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what leaf-cancel family" "${CG_LEAF_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what task-cancel family" "${CG_CANCEL_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what join family" "${CG_JOIN_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what join-extra family" "${CG_JOIN_EXTRA_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what pinned-cell family" "${CG_PINNED_CELL_SYMBOLS[@]}"
  assert_any_positive_total "$out" "$what ICF-mutex family" "${CG_ICF_MUTEX_SYMBOLS[@]}"
}

assert_wrapper_floor_positive() {
  local out="$1" what="$2"
  assert_any_positive_total "$out" "$what wrapper floor" "${CG_WRAPPER_FLOOR_SYMBOLS[@]}"
  assert_symbol_positive_total "$out" "$what wrapper route" \
    lp_leanin_LeanIn_Runtime_PinnedConn_route
  assert_symbol_positive_total "$out" "$what wrapper placeOn" \
    lp_leanin_LeanIn_Runtime_Pinned_placeOn___redArg___lam__3
}

assert_arcs_zero() {
  local out="$1" what="$2" fast="$3" callee v
  for callee in malloc calloc realloc memcpy __memcpy_chk uv_mutex_lock uv_async_send; do
    cg_get "$out" arc "$fast" "$callee"; v="$CG_VALUE"
    [ "$v" -eq 0 ] ||
      assertion_failed "$what has nonzero call arc $fast -> $callee ($v)"
  done
}

fast_forbidden_sum() {
  local out="$1" fast="$2" callee sum=0
  for callee in malloc calloc realloc memcpy __memcpy_chk uv_mutex_lock uv_async_send; do
    cg_get "$out" arc "$fast" "$callee"
    sum=$((sum + CG_VALUE))
  done
  FAST_FORBIDDEN_SUM="$sum"
}

assert_mode_slopes() {
  local tag0="$1" tag1000="$2" mode="$3" fast="$4" other="$5"
  local out0 out1 sym
  assert_measure_record "$tag0" "$mode" 0 0
  assert_measure_record "$tag1000" "$mode" 1000 1000
  out0="${CG_OUT[$tag0]}"
  out1="${CG_OUT[$tag1000]}"
  for sym in "${CG_MUTEX_SYMBOLS[@]}" "${CG_CONDVAR_SYMBOLS[@]}" "${CG_LOCK_EXTRA_SYMBOLS[@]}"; do
    if [ "$sym" = "pthread_mutex_lock@@GLIBC_2.2.5" ] || [ "$sym" = "pthread_mutex_unlock@@GLIBC_2.2.5" ]; then
      assert_slope_between "$out0" "$out1" "$mode forbidden lock setup-floor band" "$sym" -1 1
    else
      assert_slope_zero "$out0" "$out1" "$mode forbidden lock" "$sym"
    fi
  done
  for sym in "${CG_RAW_REG_SYMBOLS[@]}" "${CG_DIRECT_SYMBOLS[@]}" \
      "${CG_STOP_SYMBOLS[@]}" "${CG_JOIN_SYMBOLS[@]}"; do
    assert_slope_zero "$out0" "$out1" "$mode forbidden raw/direct/stop/join" "$sym"
  done
  assert_slope_eq "$out0" "$out1" "$mode fast export" "$fast" 1000
  assert_slope_eq "$out0" "$out1" "$mode other fast export" "$other" 0
  assert_slope_eq "$out0" "$out1" "$mode uv_try_write" uv_try_write 1000
  assert_arcs_zero "$out0" "$mode N=0" "$fast"
  assert_arcs_zero "$out1" "$mode N=1000" "$fast"
}

collect_own9_measurements() {
  cg_build_queries "$cg_queries"
  run_callgrind_measure fb0 fallback-control 0
  run_callgrind_measure fb1 fallback-control 1
  run_callgrind_measure probe_db direct-byte 1
  run_callgrind_measure probe_dv direct-vector 1
  run_callgrind_measure db0 direct-byte 0
  run_callgrind_measure db1000 direct-byte 1000
  run_callgrind_measure dv0 direct-vector 0
  run_callgrind_measure dv1000 direct-vector 1000
  run_callgrind_measure pb0 pinned-byte 0
  run_callgrind_measure pb1000 pinned-byte 1000
  run_callgrind_measure pv0 pinned-vector 0
  run_callgrind_measure pv1000 pinned-vector 1000
}

assert_own9_measure() {
  local out0 out1 v
  assert_measure_record fb0 fallback-control 0 0
  assert_measure_record fb1 fallback-control 1 0
  out0="${CG_OUT[fb0]}"
  out1="${CG_OUT[fb1]}"
  cg_any_positive_increment "$out0" "$out1" "fallback-control mutex family" "${CG_MUTEX_SYMBOLS[@]}"
  cg_any_positive_increment "$out0" "$out1" "fallback-control condvar family" "${CG_CONDVAR_SYMBOLS[@]}"
  cg_any_positive_increment "$out0" "$out1" "fallback-control raw registry family" "${CG_RAW_REG_SYMBOLS[@]}"
  cg_any_positive_increment "$out0" "$out1" "fallback-control stop registration family" "${CG_STOP_SYMBOLS[@]}"
  assert_slope_eq "$out0" "$out1" "fallback-control fast single export" np_ctx_owner_try_write 0
  assert_slope_eq "$out0" "$out1" "fallback-control fast vector export" np_ctx_owner_try_writev 0

  assert_measure_record probe_db direct-byte 1 1
  out1="${CG_OUT[probe_db]}"
  cg_get "$out1" total np_ctx_owner_try_write
  assert_num_val_eq "fast single probe fastWriteCalls" "$CG_VALUE" 1
  cg_get "$out1" total uv_try_write
  assert_num_val_eq "fast single probe uvTryWriteCalls" "$CG_VALUE" 1
  cg_get "$out1" total np_ctx_owner_try_writev
  assert_num_val_eq "fast single probe fastWritevCalls" "$CG_VALUE" 0
  assert_arcs_zero "$out1" "fast single probe" np_ctx_owner_try_write

  assert_measure_record probe_dv direct-vector 1 1
  out1="${CG_OUT[probe_dv]}"
  cg_get "$out1" total np_ctx_owner_try_writev
  assert_num_val_eq "fast vector probe fastWritevCalls" "$CG_VALUE" 1
  cg_get "$out1" total uv_try_write
  assert_num_val_eq "fast vector probe uvTryWriteCalls" "$CG_VALUE" 1
  cg_get "$out1" total np_ctx_owner_try_write
  assert_num_val_eq "fast vector probe fastWriteCalls" "$CG_VALUE" 0
  assert_arcs_zero "$out1" "fast vector probe" np_ctx_owner_try_writev

  assert_mode_slopes db0 db1000 direct-byte np_ctx_owner_try_write np_ctx_owner_try_writev
  assert_mode_slopes dv0 dv1000 direct-vector np_ctx_owner_try_writev np_ctx_owner_try_write
  assert_mode_slopes pb0 pb1000 pinned-byte np_ctx_owner_try_write np_ctx_owner_try_writev
  assert_mode_slopes pv0 pv1000 pinned-vector np_ctx_owner_try_writev np_ctx_owner_try_write
}

collect_own10_probe() {
  cg_build_queries "$cg_queries"
  run_callgrind_measure own10probe direct-byte 1
}

assert_own10_probe() {
  local out probe_exact=0
  out="${CG_OUT[own10probe]}"
  if [ "${MEASURE_LINE[own10probe]:-}" = "pinnedSendMeasure|n=1|mode=direct-byte|sent=1|done=1" ]; then
    probe_exact=1
  fi
  assert_num_val_eq "probeRecordExact" "$probe_exact" 1
  cg_get "$out" total np_ctx_owner_try_write
  assert_num_val_eq "OWN10 eager probe fastWriteCalls" "$CG_VALUE" 1
  cg_get "$out" total uv_try_write
  assert_num_val_eq "OWN10 eager probe uvTryWriteCalls" "$CG_VALUE" 1
  fast_forbidden_sum "$out" np_ctx_owner_try_write
  assert_num_val_eq "OWN10 eager probe fastToForbiddenArcs" "$FAST_FORBIDDEN_SUM" 0
}

cg_probe_positive() {
  local out="$1" what="$2"
  shift 2
  local sym v
  for sym in "$@"; do
    cg_get "$out" total "$sym"; v="$CG_VALUE"
    if [ "$v" -gt 0 ]; then return 0; fi
  done
  assertion_failed "$what has no positive total"
}

collect_own14_measurements() {
  cg_build_queries "$cg_queries"
  local mode tag
  for mode in recv-fast recv-q-fast recv-with-fast recv-with-query-fast recv-async-fast \
      recv-compiled-with-fast recv-compiled-async-fast; do
    case "$mode" in
      recv-fast) tag=o14rf ;;
      recv-q-fast) tag=o14rq ;;
      recv-with-fast) tag=o14rwf ;;
      recv-with-query-fast) tag=o14rwq ;;
      recv-async-fast) tag=o14ra ;;
      recv-compiled-with-fast) tag=o14rcw ;;
      recv-compiled-async-fast) tag=o14rca ;;
    esac
    run_callgrind_measure "${tag}0" "$mode" 0
    run_callgrind_measure "${tag}1" "$mode" 1
    run_callgrind_measure "${tag}1000" "$mode" 1000
  done
  run_callgrind_measure o14rfb0 recv-fallback 0
  run_callgrind_measure o14rfb1 recv-fallback 1
}

collect_own12_measurements() {
  cg_build_queries "$cg_queries"
  run_callgrind_measure own12_rf0 recv-fast 0
  run_callgrind_measure own12_rf1 recv-fast 1
  run_callgrind_measure own12_rf1000 recv-fast 1000
  run_callgrind_measure own12_rwf0 recv-with-fast 0
  run_callgrind_measure own12_rwf1 recv-with-fast 1
  run_callgrind_measure own12_rwf1000 recv-with-fast 1000
  run_callgrind_measure own12_rwq0 recv-with-query-fast 0
  run_callgrind_measure own12_rwq1 recv-with-query-fast 1
  run_callgrind_measure own12_rwq1000 recv-with-query-fast 1000
  run_callgrind_measure own12_rfb0 recv-fallback 0
  run_callgrind_measure own12_rfb1 recv-fallback 1
}

assert_own12_eager_mode() {
  local mode="$1" key="$2"
  local tag="own12_${key}" out0 out1 outm probe_exact
  assert_measure_record "${tag}1" "$mode" 1 1
  probe_exact=0
  if [ "${MEASURE_LINE[${tag}1]:-}" = "pinnedSendMeasure|n=1|mode=${mode}|sent=1|done=1" ]; then
    probe_exact=1
  fi
  assert_num_val_eq "OWN12 eager probe $mode recordExact" "$probe_exact" 1
  assert_measure_record "${tag}0" "$mode" 0 0
  assert_measure_record "${tag}1000" "$mode" 1000 1000
  out0="${CG_OUT[${tag}0]}"
  out1="${CG_OUT[${tag}1]}"
  outm="${CG_OUT[${tag}1000]}"
  assert_count_delta_eq "$out0" "$out1" "OWN12 $mode N=0->N=1 fast export" \
    np_ctx_owner_read_buffered 1
  assert_count_delta_eq "$out0" "$outm" "OWN12 $mode N=0->N=1000 fast export" \
    np_ctx_owner_read_buffered 1000
  assert_owner_zero_delta "$out0" "$out1" "OWN12 $mode N=0->N=1"
  assert_owner_zero_delta "$out0" "$outm" "OWN12 $mode N=0->N=1000"
  assert_forbidden_delta_zero "$out0" "$out1" "OWN12 $mode N=0->N=1"
  assert_forbidden_delta_zero "$out0" "$outm" "OWN12 $mode N=0->N=1000"
  if [ "$mode" = "recv-with-query-fast" ]; then
    assert_wrapper_floor_positive "$out0" "OWN12 $mode N=0"
    assert_any_positive_total "$out0" "OWN12 $mode N=0 stop floor" "${CG_STOP_SYMBOLS[@]}"
    assert_any_positive_total "$out0" "OWN12 $mode N=0 join floor" "${CG_JOIN_SYMBOLS[@]}"
  fi
}

assert_own12_measurements() {
  local out0 out1
  assert_own12_eager_mode recv-fast rf
  assert_own12_eager_mode recv-with-fast rwf
  assert_own12_eager_mode recv-with-query-fast rwq
  # recv-fallback N=0 vs N=1 general-path affirmative control and zero fast-export slope.
  assert_measure_record own12_rfb0 recv-fallback 0 0
  assert_measure_record own12_rfb1 recv-fallback 1 0
  out0="${CG_OUT[own12_rfb0]}"
  out1="${CG_OUT[own12_rfb1]}"
  assert_count_delta_eq "$out0" "$out1" "OWN12 recv-fallback fast export" \
    np_ctx_owner_read_buffered 0
  assert_count_delta_eq "$out0" "$out1" "OWN12 recv-fallback ownerReadCalls" \
    np_ctx_owner_read 1
  assert_count_delta_eq "$out0" "$out1" "OWN12 recv-fallback ownerReadTakeCalls" \
    np_ctx_owner_read_take 0
  assert_count_delta_eq "$out0" "$out1" "OWN12 recv-fallback ctxTakeBytes" \
    np_uv_ctx_take_t 0
  assert_count_delta_eq "$out0" "$out1" "OWN12 recv-fallback general read submission" \
    np_uv_ctx_read_t 1
  cg_any_positive_increment "$out0" "$out1" \
    "OWN12 recv-fallback raw registry family" "${CG_RAW_REG_SYMBOLS[@]}"
}

assert_own14_eager_mode() {
  local mode="$1" tag="$2"
  local out0 out1 outm probe_exact
  assert_measure_record "${tag}0" "$mode" 0 0
  assert_measure_record "${tag}1" "$mode" 1 1
  assert_measure_record "${tag}1000" "$mode" 1000 1000
  probe_exact=0
  if [ "${MEASURE_LINE[${tag}1]:-}" = "pinnedSendMeasure|n=1|mode=${mode}|sent=1|done=1" ]; then
    probe_exact=1
  fi
  assert_num_val_eq "OWN14 eager probe $mode recordExact" "$probe_exact" 1
  out0="${CG_OUT[${tag}0]}"
  out1="${CG_OUT[${tag}1]}"
  outm="${CG_OUT[${tag}1000]}"
  assert_count_delta_eq "$out0" "$out1" "OWN14 $mode N=0->N=1 fast export" \
    np_ctx_owner_read_buffered 1
  assert_count_delta_eq "$out0" "$outm" "OWN14 $mode N=0->N=1000 fast export" \
    np_ctx_owner_read_buffered 1000
  assert_owner_zero_delta "$out0" "$out1" "OWN14 $mode N=0->N=1"
  assert_owner_zero_delta "$out0" "$outm" "OWN14 $mode N=0->N=1000"
  assert_count_delta_eq "$out0" "$out1" "OWN14 $mode N=0->N=1 route accessor" \
    lp_leanin_LeanIn_Runtime_PinnedConn_route 0
  assert_count_delta_eq "$out0" "$outm" "OWN14 $mode N=0->N=1000 route accessor" \
    lp_leanin_LeanIn_Runtime_PinnedConn_route 0
  assert_forbidden_delta_zero "$out0" "$out1" "OWN14 $mode N=0->N=1"
  assert_forbidden_delta_zero "$out0" "$outm" "OWN14 $mode N=0->N=1000"
  case "$mode" in
    recv-with-query-fast | recv-async-fast | recv-compiled-with-fast | \
      recv-compiled-async-fast)
      assert_wrapper_floor_positive "$out0" "OWN14 $mode N=0"
      assert_any_positive_total "$out0" "OWN14 $mode N=0 stop floor" "${CG_STOP_SYMBOLS[@]}"
      ;;
  esac
}

assert_own14_measurements() {
  local out0 out1
  assert_own14_eager_mode recv-fast o14rf
  assert_own14_eager_mode recv-q-fast o14rq
  assert_own14_eager_mode recv-with-fast o14rwf
  assert_own14_eager_mode recv-with-query-fast o14rwq
  assert_own14_eager_mode recv-async-fast o14ra
  assert_own14_eager_mode recv-compiled-with-fast o14rcw
  assert_own14_eager_mode recv-compiled-async-fast o14rca
  assert_measure_record o14rfb0 recv-fallback 0 0
  assert_measure_record o14rfb1 recv-fallback 1 0
  out0="${CG_OUT[o14rfb0]}"
  out1="${CG_OUT[o14rfb1]}"
  assert_count_delta_eq "$out0" "$out1" "OWN14 recv-fallback fast export" \
    np_ctx_owner_read_buffered 0
  assert_count_delta_eq "$out0" "$out1" "OWN14 recv-fallback owner-read decline" \
    np_ctx_owner_read 1
  assert_count_delta_eq "$out0" "$out1" "OWN14 recv-fallback owner-read take" \
    np_ctx_owner_read_take 0
  assert_count_delta_eq "$out0" "$out1" "OWN14 recv-fallback ctx take" \
    np_uv_ctx_take_t 0
  assert_count_delta_eq "$out0" "$out1" "OWN14 recv-fallback general read submission" \
    np_uv_ctx_read_t 1
  cg_any_positive_increment "$out0" "$out1" \
    "OWN14 recv-fallback raw registry family" "${CG_RAW_REG_SYMBOLS[@]}"
  assert_positive_family_controls "$out0" "OWN14 recv-fallback N=0"
}

emit_own14_record() {
  local rec="record:pinnedOwnerLane|case=OWN14|eagerModes=7|probeRecords=8|slopePairs=8|fallbackControls=1|helperPositive=1|ownerReadZero=1|forbiddenZero=1|wrapperFloorRecorded=1|done=1"
  printf '%s\n' "$rec" >"$tmp/own14-record"
  load_record_file "$tmp/own14-record" OWN14 "${OWN14_KEYS[@]}"
  printf '%s\n' "$record"
}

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
trap 'rm -rf "$tmp"' EXIT
scratch_dir="${LEANIN_PINNED_OWNER_LANE_SCRATCH:-}"
cg_queries="$tmp/cg-queries"

record_loader_selftest
case "$scenario" in
  OWN9 | OWN10 | OWN12 | OWN14) cg_parser_selftest ;;
esac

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

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/OWN1-peer.o" \
    tests/pinned-owner-lane/OWN1-peer.c >"$tmp/peer.log" 2>&1 ||
    setup_error "the loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer.log")"

  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN1-caller.c" \
    <tests/pinned-owner-lane/OWN1-caller.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the OWN1 caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/OWN1-caller.c" ] || setup_error "the OWN1 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/OWN1-caller.c" "$tmp/OWN1-peer.o" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the OWN1 caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the OWN1 caller was not produced"
}

build_own2_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link2.rsp" obj name
  bounded_build lake build controls >"$tmp/build2.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build2.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader2.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader2.log")"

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

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/OWN2-peer.o" \
    tests/pinned-owner-lane/OWN1-peer.c >"$tmp/peer2.log" 2>&1 ||
    setup_error "the loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer2.log")"

  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN2-caller.c" \
    <tests/pinned-owner-lane/OWN2-caller.lean >"$tmp/lean2.log" 2>&1 ||
    setup_error "the OWN2 caller did not compile" "$(tail -n 60 "$tmp/lean2.log")"
  [ -s "$tmp/OWN2-caller.c" ] || setup_error "the OWN2 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/OWN2-caller.c" "$tmp/OWN2-peer.o" "@$link" \
    >"$tmp/link2.log" 2>&1 ||
    setup_error "the OWN2 caller did not link" "$(tail -n 40 "$tmp/link2.log")"
  [ -x "$tmp/caller" ] || setup_error "the OWN2 caller was not produced"
}

build_own5_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link5.rsp" obj name
  bounded_build lake build controls >"$tmp/build5.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build5.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader5.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader5.log")"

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

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/OWN5-peer.o" \
    tests/pinned-owner-lane/OWN1-peer.c >"$tmp/peer5.log" 2>&1 ||
    setup_error "the loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer5.log")"

  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN5-caller.c" \
    <tests/pinned-owner-lane/OWN5-caller.lean >"$tmp/lean5.log" 2>&1 ||
    setup_error "the OWN5 caller did not compile" "$(tail -n 60 "$tmp/lean5.log")"
  [ -s "$tmp/OWN5-caller.c" ] || setup_error "the OWN5 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/OWN5-caller.c" "$tmp/OWN5-peer.o" "@$link" \
    >"$tmp/link5.log" 2>&1 ||
    setup_error "the OWN5 caller did not link" "$(tail -n 40 "$tmp/link5.log")"
  [ -x "$tmp/caller" ] || setup_error "the OWN5 caller was not produced"
}

prepare_own9_common() {
  local tag="$1" rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/${tag}-link.rsp" obj name
  bounded_build lake build controls >"$tmp/${tag}-build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/${tag}-build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/${tag}-loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/${tag}-loader.log")"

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

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/${tag}-peer.o" \
    tests/pinned-owner-lane/OWN1-peer.c >"$tmp/${tag}-peer.log" 2>&1 ||
    setup_error "the loopback peer fixture did not compile" "$(tail -n 30 "$tmp/${tag}-peer.log")"
}

build_own9_driver() {
  prepare_own9_common own9-caller
  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN9-caller.c" \
    <tests/pinned-owner-lane/OWN9-caller.lean >"$tmp/own9-caller-lean.log" 2>&1 ||
    setup_error "the OWN9 caller did not compile" "$(tail -n 60 "$tmp/own9-caller-lean.log")"
  [ -s "$tmp/OWN9-caller.c" ] || setup_error "the OWN9 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/OWN9-caller.c" \
    "$tmp/own9-caller-peer.o" "@$tmp/own9-caller-link.rsp" >"$tmp/own9-caller-link.log" 2>&1 ||
    setup_error "the OWN9 caller did not link" "$(tail -n 40 "$tmp/own9-caller-link.log")"
  [ -x "$tmp/caller" ] || setup_error "the OWN9 caller was not produced"
}

build_own10_driver() {
  prepare_own9_common own10-caller
  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN10-caller.c" \
    <tests/pinned-owner-lane/OWN10-caller.lean >"$tmp/own10-caller-lean.log" 2>&1 ||
    setup_error "the OWN10 caller did not compile" "$(tail -n 60 "$tmp/own10-caller-lean.log")"
  [ -s "$tmp/OWN10-caller.c" ] || setup_error "the OWN10 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/OWN10-caller.c" \
    "$tmp/own10-caller-peer.o" "@$tmp/own10-caller-link.rsp" >"$tmp/own10-caller-link.log" 2>&1 ||
    setup_error "the OWN10 caller did not link" "$(tail -n 40 "$tmp/own10-caller-link.log")"
  [ -x "$tmp/caller" ] || setup_error "the OWN10 caller was not produced"
}

build_own12_driver() {
  prepare_own9_common own12-caller
  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN12-caller.c" \
    <tests/pinned-owner-lane/OWN12-caller.lean >"$tmp/own12-caller-lean.log" 2>&1 ||
    setup_error "the OWN12 caller did not compile" "$(tail -n 60 "$tmp/own12-caller-lean.log")"
  [ -s "$tmp/OWN12-caller.c" ] || setup_error "the OWN12 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/OWN12-caller.c" \
    "$tmp/own12-caller-peer.o" "@$tmp/own12-caller-link.rsp" >"$tmp/own12-caller-link.log" 2>&1 ||
    setup_error "the OWN12 caller did not link" "$(tail -n 40 "$tmp/own12-caller-link.log")"
  [ -x "$tmp/caller" ] || setup_error "the OWN12 caller was not produced"
}

build_own13_probe() {
  bounded_build lake env lean --stdin -c "$tmp/OWN13-compiled-probe.c" \
    <tests/pinned-owner-lane/OWN13-compiled-probe.lean \
    >"$tmp/own13-probe.out" 2>"$tmp/own13-probe.err" ||
    setup_error "the OWN13 lowering probe did not elaborate" \
      "$(tail -n 30 "$tmp/own13-probe.err")" "$(tail -n 10 "$tmp/own13-probe.out")"
}

build_own13_driver() {
  prepare_own9_common own13-caller
  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN13-caller.c" \
    <tests/pinned-owner-lane/OWN13-caller.lean >"$tmp/own13-caller-lean.log" 2>&1 ||
    setup_error "the OWN13 caller did not compile" "$(tail -n 60 "$tmp/own13-caller-lean.log")"
  [ -s "$tmp/OWN13-caller.c" ] || setup_error "the OWN13 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/OWN13-caller.c" \
    "$tmp/own13-caller-peer.o" "@$tmp/own13-caller-link.rsp" >"$tmp/own13-caller-link.log" 2>&1 ||
    setup_error "the OWN13 caller did not link" "$(tail -n 40 "$tmp/own13-caller-link.log")"
  [ -x "$tmp/caller" ] || setup_error "the OWN13 caller was not produced"
}

build_own9_measure() {
  prepare_own9_common own9-measure
  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/OWN9-measure.c" \
    <tests/pinned-owner-lane/OWN9-measure.lean >"$tmp/own9-measure-lean.log" 2>&1 ||
    setup_error "the OWN9 measurement executable did not compile" "$(tail -n 60 "$tmp/own9-measure-lean.log")"
  [ -s "$tmp/OWN9-measure.c" ] || setup_error "the OWN9 measurement executable produced no C output"
  bounded_build lake env leanc -o "$tmp/OWN9-measure" "$tmp/OWN9-measure.c" \
    "$tmp/own9-measure-peer.o" "@$tmp/own9-measure-link.rsp" >"$tmp/own9-measure-link.log" 2>&1 ||
    setup_error "the OWN9 measurement executable did not link" "$(tail -n 40 "$tmp/own9-measure-link.log")"
  [ -x "$tmp/OWN9-measure" ] || setup_error "the OWN9 measurement executable was not produced"
}

case "$scenario" in
  OWN1a | OWN1b | OWN1c | OWN1d | OWN1e | OWN1f) build_driver ;;
  OWN2a | OWN2b | OWN2c | OWN3a | OWN3b | OWN3c | OWN4a | OWN4b) build_own2_driver ;;
  OWN5 | OWN6 | OWN7) build_own5_driver ;;
  OWN9) build_own9_driver; build_own9_measure ;;
  OWN10) build_own10_driver; build_own9_measure ;;
  OWN12) build_own12_driver; build_own9_measure ;;
  OWN13) build_own13_probe; build_own13_driver ;;
  OWN14) build_own9_measure ;;
esac

if [ "$scenario" = "OWN14" ]; then
  collect_own14_measurements
  assert_own14_measurements
  emit_own14_record
  exit 0
fi

timeout "$watchdog" "$tmp/caller" "$scenario" >"$tmp/run.log" 2>"$tmp/run.err"
rc=$?
if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
  setup_error "the $scenario caller did not finish within ${watchdog}s" \
    "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/run.err")"
fi
if [ "$rc" -ne 0 ]; then
  setup_error "the $scenario caller exited $rc" \
    "$(tail -n 30 "$tmp/run.log")" "$(tail -n 30 "$tmp/run.err")"
fi

load_record_file "$tmp/run.log" "$scenario" "${scenario_keys[@]}"

case "$scenario" in
  OWN1a) assert_own1a ;;
  OWN1b) assert_own1b ;;
  OWN1c) assert_own1c ;;
  OWN1d) assert_own1d ;;
  OWN1e) assert_own1e ;;
  OWN1f) assert_own1f ;;
  OWN2a) assert_own2a ;;
  OWN2b) assert_own2b ;;
  OWN2c) assert_own2c ;;
  OWN3a) assert_own3a ;;
  OWN3b) assert_own3b ;;
  OWN3c) assert_own3c ;;
  OWN4a) assert_own4a ;;
  OWN4b) assert_own4b ;;
  OWN5) assert_own5 ;;
  OWN6) assert_own6 ;;
  OWN7) assert_own7 ;;
  OWN9) assert_own9; collect_own9_measurements; assert_own9_measure ;;
  OWN10) assert_own10; collect_own10_probe; assert_own10_probe ;;
  OWN12) assert_own12; collect_own12_measurements; assert_own12_measurements ;;
  OWN13) assert_own13 ;;
esac

printf '%s\n' "$record"

#!/usr/bin/env bash
#
# Event-loop capability seam conformance checks. See tests/event-loop-seam-contract.md.
#
# EL1 builds LeanIn.Model.EventLoopSeam and audits declarations, stripped source tokens and
# docstring limits. EL2 audits the twelve-entry assumption register. EL3 evaluates reachable
# witnesses, refusals and mutation controls. EL4 evaluates iteration/callback, capability mapping
# and projection. EL5 audits kernel axiom dependencies. EL6/EL7 are pure-text design-page checks.
# EL8 is the package and baseline-preservation check. `base` reports the absence observation on
# an isolated archive of 56fa1406853bf388fa41d2b491af3c15d4578075.
#
# Every scratch file lives under `mktemp -d` outside the repository and is removed on exit. No
# tracked file is written; no network service, language model, live clock or entropy is reached.
# Exit 0: every relation of the selected scenario holds; exit 1: the selected scenario's own
# relation failed on real files or the model; exit 2: setup, build, compile, malformed/missing/
# repeated record, watchdog or same-invocation control failure; exit 3: base absence observation
# complete with the three named role records.

set -uo pipefail

setup_error() {
  printf 'event-loop-seam-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'event-loop-seam-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

script_abs="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")" ||
  setup_error "cannot resolve the script path"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  setup_error "cannot locate the repository root"
cd "$repo_root" || setup_error "cannot enter $repo_root"

readonly base_commit="56fa1406853bf388fa41d2b491af3c15d4578075"
readonly watchdog="${LEANIN_EVENT_LOOP_SEAM_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_EVENT_LOOP_SEAM_BUILD_WATCHDOG:-1800}"

readonly model_rel="LeanIn/Model/EventLoopSeam.lean"
readonly design_rel="docs/design/20-event-loop-seam.md"
readonly contract_md_rel="tests/event-loop-seam-contract.md"
readonly contract_sh_rel="tests/event-loop-seam-contract.sh"

readonly -a owned_paths=(
  "$model_rel"
  "$contract_md_rel"
  "$contract_sh_rel"
  "$design_rel"
  README.md
  AGENTS.md
  docs/introduction.md
  docs/design/00-glossary.md
  docs/decisions.md
  docs/proof-strategy.md
  docs/primitive-theory.md
  docs/interface.md
  tests/formal-impact-contract.md
  tests/formal-impact-contract.sh
  tests/dogfood-census-contract.md
  tests/dogfood-census-contract.sh
)

readonly -a merged_collector_paths=(
  LeanIn/Async.lean
  LeanIn/Exe/Controls.lean
  LeanIn/Model/LaneHandoffSpsc.lean
  LeanIn/Model/PinnedCellCore.lean
  LeanIn/Model/RuntimeBoundary.lean
  LeanIn/Model/RuntimeContract.lean
  LeanIn/Net/BufReader.lean
  LeanIn/Net/BufWriter.lean
  LeanIn/Net/Pipe.lean
  LeanIn/Net/SelfStdio.lean
  LeanIn/Net/Tcp.lean
  LeanIn/Net/Transport.lean
  LeanIn/Runtime/Io.lean
  LeanIn/Runtime/Net.lean
  LeanIn/Runtime/VM.lean
  LeanIn/Sched/Executor.lean
  LeanIn/Test/Control.lean
  ROADMAP.md
  bench/results/callgrind-p280-f6d09da.txt
  bench/results/campaign-p280-f6d09da.md
  bench/results/cpu-p280-f6d09da.txt
  bench/results/echo-p280-paired.txt
  bench/results/p280-clean-verify.txt
  bench/results/p280-formal-impact.md
  bench/results/profile-p280-base-async-w1.txt
  bench/results/profile-p280-base-async-w2.txt
  bench/results/profile-p280-base-async-w4.txt
  bench/results/profile-p280-base-async-w8.txt
  bench/results/profile-p280-head-async-w1.txt
  bench/results/profile-p280-head-async-w2.txt
  bench/results/profile-p280-head-async-w4.txt
  bench/results/profile-p280-head-async-w8.txt
  # P300 paired measurement record and campaign sidecar paths.
  bench/results/callgrind-p300-df0a20b.txt
  bench/results/campaign-p300-df0a20b.md
  c/lane_handoff_spsc.c
  c/pinned_cell.c
  docs/PERFORMANCE.md
  docs/async-guide.md
  docs/design/02-sharing.md
  docs/design/03-synchronization.md
  docs/design/04-pinning.md
  docs/design/05-cancellation.md
  docs/design/06-io-and-timers.md
  docs/design/07-compiled-machines.md
  docs/design/10-using.md
  docs/design/12-machine-spec.md
  docs/design/13-runtime-contract.md
  docs/design/14-direct-machine-fast-path.md
  docs/design/16-machine-entry-spike.md
  docs/design/17-spsc-refinement.md
  docs/design/18-pinned-cell-refinement.md
  docs/design/19-runtime-boundary.md
  docs/releases/0.27.1.md
  # Exists at base 9c87618 and absent at EL8 base_commit 56fa140 (pre-existing EL8 changed-path difference).
  docs/releases/0.28.0.md
  docs/transport.md
  lakefile.lean
  tests/compiled-item-guard-contract.md
  tests/compiled-item-guard-contract.sh
  tests/connected-stream-finish-contract.lean
  tests/connected-stream-finish-contract.md
  tests/connected-stream-finish-contract.sh
  tests/direct-machine-fast-path-contract.md
  tests/direct-machine-fast-path-contract.sh
  tests/interpreter-loader-contract.md
  tests/interpreter-loader-contract.sh
  tests/lock-executor-hotpath-contract.md
  tests/lock-executor-hotpath-contract.sh
  tests/lower-layer-contract.md
  tests/lower-layer-contract.sh
  tests/machine-direct-connection-contract.md
  tests/machine-direct-connection-contract.sh
  tests/owner-lane-arms-contract.lean
  tests/owner-lane-arms-contract.md
  tests/owner-lane-arms-contract.sh
  tests/owner-lane-readiness-contract.lean
  tests/owner-lane-readiness-contract.md
  tests/owner-lane-readiness-contract.sh
  tests/submitted-cancel-contract.lean
  tests/submitted-cancel-contract.md
  tests/submitted-cancel-contract.sh
  tests/pinned-cell-core-refinement-contract.md
  tests/pinned-cell-core-refinement-contract.sh
  tests/pinned-cell-core-refinement-driver.c
  tests/runtime-boundary-contract.md
  tests/runtime-boundary-contract.sh
  tests/spsc-core-refinement-contract.md
  tests/spsc-core-refinement-contract.sh
  tests/spsc-core-refinement-driver.c
  tests/stream-contract.md
  tests/sync-core-channel-trace-contract.md
  tests/sync-core-channel-trace-contract.sh
  tests/sync-core-channel-trace-driver.c
  tests/sync-core-semaphore-waiter-trace-contract.md
  tests/sync-core-semaphore-waiter-trace-contract.sh
  tests/sync-core-semaphore-waiter-trace-driver.c
  lake-manifest.json
  leanin-core/LeanInCore.lean
  leanin-core/LeanInCore/Model/RuntimeContract.lean
  leanin-core/lake-manifest.json
  leanin-core/lakefile.lean
  leanin-core/lean-toolchain
  leanin-core-proofs/LeanInCoreProofs.lean
  leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean
  leanin-core-proofs/C/sync-core-channel-trace-driver.c
  leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c
  leanin-core-proofs/lake-manifest.json
  leanin-core-proofs/lakefile.lean
  leanin-core-proofs/lean-toolchain
  # Exact package-boundary documentation and sync_core package paths added after the package documentation update.
  LeanIn/Task/Sync.lean
  bench/PROTOCOL.md
  bench/dispatch.sh
  docs/channels.md
  docs/design/15-native-verification-spike.md
  leanin-core/LeanInCore/Native/SyncCore.lean
  leanin-core/LeanInCore/Sync/Ops.lean
  leanin-core/c/sync_core.c
  tests/channel-mailbox-contract.md
  tests/channel-mailbox-contract.sh
  tests/channel-owner-route-contract.md
  tests/channel-owner-route-contract.sh
  tests/core-package-contract.md
  tests/core-package-contract.sh
  tests/effect-naming-contract.sh
  tests/lane-benchmark-contract.md
  tests/lane-benchmark-contract.sh
  tests/lane-integration-contract.md
  tests/lane-integration-contract.sh
  tests/machine-await-contract.md
  tests/machine-await-contract.sh
  tests/mpsc-handoff-contract.md
  tests/mpsc-handoff-contract.sh
  tests/mpsc-control-contract.sh
  tests/mpsc-handoff/bench.sh
  tests/native-sync-contract.md
  tests/native-sync-contract.sh
  tests/native-sync/fixture.lean
  tests/vm-errors-contract.sh
  c/netuv.c
  docs/notes/LeanIn_RawRegistry_Theory.md
  docs/releases/0.28.1.md
  tests/native-registration-contract.md
  tests/native-registration-contract.sh
  tests/native-registration-driver.c
  tests/raw-vm-multi-carrier-contract.md
  tests/raw-vm-multi-carrier-contract.sh
  tests/stop-drain-contract.md
  tests/stop-drain-contract.sh
  # P292 pinned owner-lane and owner-cell contract and measurement paths.
  docs/pinned-conn.md
  LeanIn.lean
  LeanIn/Runtime/OwnerLaneCell.lean
  tests/pinned-owner-cell-contract.md
  tests/pinned-owner-cell-contract.sh
  tests/pinned-owner-cell/OC-base-control.lean
  tests/pinned-owner-cell/OC-base-module-probe.lean
  tests/pinned-owner-cell/OC-base-probe.lean
  tests/pinned-owner-cell/OC-caller.lean
  tests/pinned-owner-cell/OC-driver.c
  tests/pinned-owner-cell/OC-measure.lean
  tests/pinned-owner-lane-contract.md
  tests/pinned-owner-lane-contract.sh
  tests/pinned-owner-lane/OWN1-base-control.lean
  tests/pinned-owner-lane/OWN1-base-probe.lean
  tests/pinned-owner-lane/OWN1-caller.lean
  tests/pinned-owner-lane/OWN1-measure.lean
  tests/pinned-owner-lane/OWN1-peer.c
  tests/pinned-owner-lane/OWN2-base-control.lean
  tests/pinned-owner-lane/OWN2-base-probe.lean
  tests/pinned-owner-lane/OWN2-caller.lean
  tests/pinned-owner-lane/OWN2-measure.lean
  tests/pinned-owner-lane/OWN5-base-control.lean
  tests/pinned-owner-lane/OWN5-base-probe.lean
  tests/pinned-owner-lane/OWN5-caller.lean
  tests/pinned-owner-lane/OWN5-measure.lean
  tests/pinned-owner-lane/OWN13-caller.lean
  tests/pinned-owner-lane/OWN13-compiled-probe.lean
  tests/pinned-private-lane.sh
  # W291 wake-handshake contract and formal-impact paths.
  bench/results/w291-formal-impact.md
  tests/wake-handshake-contract.md
  tests/wake-handshake-contract.sh
  tests/wake-handshake-driver.c
  tests/wake-handshake-lean-contract.lean
  tests/wake-handshake-lean-contract.md
  tests/wake-handshake-lean-contract.sh
  tests/wake-handshake-lean-observer.c
  tests/wake-handshake-write-contract.md
  tests/wake-handshake-write-contract.sh
  tests/wake-handshake-write-driver.c
  bench/wake-handshake.c
  bench/wake-handshake.sh
  bench/results/wake-handshake-02b4c9c.txt
  bench/results/campaign-wake-handshake-02b4c9c.md
  # L293 chosen-worker placement, rehomed serve and placement measurement paths.
  LeanIn/Runtime/AwaitSlot.lean
  LeanIn/Runtime/Basic.lean
  LeanIn/Runtime/Blocking.lean
  LeanIn/Runtime/Driver.lean
  LeanIn/Runtime/InlineStart.lean
  LeanIn/Runtime/Scope.lean
  LeanIn/Runtime/StreamMailbox.lean
  LeanIn/Sched/LaneProvenance.lean
  LeanIn/Sched/PoolStep.lean
  LeanIn/Task/Slot.lean
  bench/async-primitives.sh
  bench/async-primitives/ExistingBench.lean
  bench/async-primitives/NewPrimitivesBench.lean
  bench/placement.lean
  bench/placement.sh
  bench/results/async-primitives-0a295a9c66317cc1e21aa9dcf69091522dad7075.txt
  bench/results/campaign-0a295a9c66317cc1e21aa9dcf69091522dad7075.md
  bench/results/campaign-owner-origin-d86e73c.md
  bench/results/campaign-placement-b8d9251.md
  bench/results/owner-origin-paired-d86e73c.txt
  bench/results/owner-origin-paired-harness.sh
  bench/results/placement-b8d9251.txt
  docs/design/21-async-executor-primitives.md
  tests/async-primitives-doc-contract.md
  tests/async-primitives-doc-contract.sh
  tests/async-wait-contract.md
  tests/async-wait-contract.sh
  tests/await-slot-contract.lean
  tests/await-slot-contract.md
  tests/await-slot-contract.sh
  tests/chosen-worker-placement-contract.md
  tests/chosen-worker-placement-contract.sh
  tests/direct-blocking-contract.lean
  tests/direct-blocking-contract.md
  tests/direct-blocking-contract.sh
  tests/echo-allocation-contract.md
  tests/echo-allocation-contract.sh
  tests/inline-start-contract.lean
  tests/inline-start-contract.md
  tests/inline-start-contract.sh
  tests/owner-origin-commit-contract.md
  tests/owner-origin-commit-contract.sh
  tests/rehomed-serve-contract.md
  tests/rehomed-serve-contract.sh
  tests/stream-mailbox-contract.lean
  tests/stream-mailbox-contract.md
  tests/stream-mailbox-contract.sh
  # Combined release/0.30.0 (P300/P303/P304) and bounded stream-job queue paths over base_commit.
  LeanIn/Runtime/StreamJob.lean
  LeanIn/Runtime/LaneHandoff/Mpsc.lean
  c/stream_job.c
  docs/releases/0.29.0.md
  docs/releases/0.29.1.md
  docs/releases/0.29.2.md
  docs/releases/0.29.3.md
  examples/handler-package/lake-manifest.json
  examples/handler-package/lakefile.lean
  tests/async-diagnostics.sh
  tests/handler-package.sh
  tests/native-abort-contract.sh
  tests/pinned-api-contract.sh
  tests/pinned-client-streaming-contract.lean
  tests/pinned-client-streaming-contract.md
  tests/pinned-client-streaming-contract.sh
  tests/pinned-owner-lane/OWN10-caller.lean
  tests/pinned-owner-lane/OWN12-caller.lean
  tests/pinned-owner-lane/OWN9-caller.lean
  tests/pinned-owner-lane/OWN9-measure.lean
  tests/pinned-recv-contract.md
  tests/pinned-recv-contract.sh
  tests/pinned-recv-fastpath-contract.lean
  tests/pinned-recv-fastpath-contract.md
  tests/pinned-recv-fastpath-contract.sh
  # P311 cooperative blocking cancellation token contract paths.
  tests/blocking-cancel-contract.lean
  tests/blocking-cancel-contract.md
  tests/blocking-cancel-contract.sh
  # P311 authorized documentation anchor re-anchor paths.
  docs/design/09-proofs.md
  docs/tokio-workplan.md
  tests/proxy-owner-readiness-contract.lean
  tests/proxy-owner-readiness-contract.md
  tests/proxy-owner-readiness-contract.sh
  tests/stream-job-queue-contract.lean
  tests/stream-job-queue-contract.md
  tests/stream-job-queue-contract.sh
  tests/stream-job-ownership-contract.lean
  tests/stream-job-ownership-contract.md
  tests/stream-job-ownership-contract.sh
  tests/pinned-placement-entry-contract.md
  docs/releases/0.31.0.md
  docs/releases/0.32.0.md
  docs/releases/0.32.1.md
  tests/pinned-conn-contract.sh
  tests/pinned-conn-contract.md
  docs/releases/0.30.0.md
  tests/visibility-modifier-contract.sh
  # P302 bounded client-Pinned internal fast-path contract paths.
  tests/pinned-client-fastpath-contract.lean
  tests/pinned-client-fastpath-contract.md
  tests/pinned-client-fastpath-contract.sh
  # P308 pollable descriptor source contract paths.
  tests/pollable-fd-contract.lean
  tests/pollable-fd-contract.md
  tests/pollable-fd-contract.sh
  # P332 cross-carrier IoSource wake contract paths.
  tests/iowake-multicarrier-contract.lean
  tests/iowake-multicarrier-contract.md
  tests/iowake-multicarrier-contract.sh
  # P322 asynchronous filesystem bridge contract paths.
  LeanIn/FS/Error.lean
  LeanIn/FS/File.lean
  LeanIn/FS/Bridge.lean
  leanin-core/c/file_core.c
  leanin-core/LeanInCore/Native/FileCore.lean
  tests/filesystem-file-contract.lean
  tests/filesystem-file-contract.md
  tests/filesystem-file-contract.sh
  # P323 asynchronous filesystem namespace contract paths.
  LeanIn/FS/Namespace.lean
  tests/filesystem-namespace-contract.lean
  tests/filesystem-namespace-contract.md
  tests/filesystem-namespace-contract.sh
  # P325 pinned-spawn first-step contract and pin-update paths.
  tests/pinned-spawn-first-step-contract.lean
  tests/pinned-spawn-first-step-contract.md
  tests/pinned-spawn-first-step-contract.sh
  # P329 opt-in metered task-lifecycle counters contract and protected path.
  LeanIn/Task/Basic.lean
  tests/task-lifecycle-counters-contract.lean
  tests/task-lifecycle-counters-contract.md
  tests/task-lifecycle-counters-contract.sh
  # P319 owner-wait slice and v0.34.2 release-note paths.
  LeanIn/Runtime/PinnedCell.lean
  tests/pinned-owner-lane/OWN15-slot-probe.c
  docs/releases/0.34.2.md
  docs/releases/0.35.0.md
  docs/releases/0.36.0.md
  docs/releases/0.37.0.md
  # Unix socket peer credentials, long-lived serve, connection decision and PipeTest paths.
  LeanIn/Exe/PipeTest.lean
  LeanIn/Net/Unix.lean
  docs/notes/LeanIn_Unix_Connection_Abstraction.md
  tests/unix-long-lived-serve-contract.lean
  tests/unix-long-lived-serve-contract.md
  tests/unix-long-lived-serve-contract.sh
  tests/unix-peer-credentials-contract.lean
  tests/unix-peer-credentials-contract.md
  tests/unix-peer-credentials-contract.sh
  # P322 base-diff documentation paths already present at the item base dcc0bdc (absent at EL8 base 56fa140).
  docs/notes/LeanIn_AsyncFilesystem_Design.md
  docs/notes/LeanIn_OwnerWait_Lockfree_Design.md
  docs/releases/0.33.0.md
  docs/releases/0.34.0.md
  docs/releases/0.34.1.md
  # P327 hidden Local propagation, ContextRoute, TraceContext and Service local-aware handler paths.
  LeanIn/Async/Machine.lean
  LeanIn/Async/Service.lean
  LeanIn/Async/StdAsync.lean
  LeanIn/Net/Process.lean
  LeanIn/Task/Basic.lean
  LeanIn/TraceContext.lean
  docs/design/08-service.md
  tests/local-propagation-contract.lean
  tests/local-propagation-contract.md
  tests/local-propagation-contract.sh
  tests/trace-context-contract.lean
  tests/trace-context-contract.md
  tests/trace-context-contract.sh
  tests/machine-bracket-contract.sh
  tests/machine-bracket-contract.md
  tests/machine-composition-contract.sh
  tests/machine-composition-contract.md
  tests/native-abort-contract.md
  tests/vm-errors-contract.md
  tests/async-diagnostics/unthreaded-param.lean
  tests/pinned-recv/PR-bf-caller.lean
)

scenario="${1:-}"
shift || true
base_root=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --base-root)
    shift
    [ "$#" -gt 0 ] || setup_error "--base-root requires an absolute archive path"
    base_root="$1"
    ;;
  *)
    setup_error "unexpected argument: $1"
    ;;
  esac
  shift
done

case "$scenario" in
EL1 | EL2 | EL3 | EL4 | EL5 | EL6 | EL7 | EL8 | base) ;;
*) setup_error "usage: nix develop -c bash tests/event-loop-seam-contract.sh EL1|EL2|EL3|EL4|EL5|EL6|EL7|EL8|base [--base-root <absolute path>]" ;;
esac

if [ "$scenario" != "base" ] && [ -n "$base_root" ]; then
  setup_error "--base-root is accepted only with the base selector"
fi

# EL6, EL7, EL8 and base run their whole scenario path under the watchdog; EL1-EL5 build with
# their own larger build watchdog and bound each checker/control compilation separately.
if [ "${LEANIN_EVENT_LOOP_SEAM_WATCHDOG_INNER:-0}" != "1" ]; then
  watchdog_path=0
  if [ "$scenario" = "EL6" ] || [ "$scenario" = "EL7" ] || [ "$scenario" = "EL8" ] ||
    [ "$scenario" = "base" ]; then
    watchdog_path=1
  fi
  if [ "$watchdog_path" -eq 1 ]; then
    if [ "$scenario" = "base" ] && [ -n "$base_root" ]; then
      LEANIN_EVENT_LOOP_SEAM_WATCHDOG_INNER=1 timeout "$watchdog" bash "$script_abs" \
        "$scenario" --base-root "$base_root"
    else
      LEANIN_EVENT_LOOP_SEAM_WATCHDOG_INNER=1 timeout "$watchdog" bash "$script_abs" "$scenario"
    fi
    wd_rc=$?
    if [ "$wd_rc" -eq 124 ]; then
      setup_error "$scenario exceeded its watchdog ($watchdog s)"
    fi
    exit "$wd_rc"
  fi
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
tmp_real="$(cd "$tmp" && pwd -P)" || setup_error "cannot resolve the temporary directory"
repo_real="$(cd "$repo_root" && pwd -P)" || setup_error "cannot resolve the repository root"
case "$tmp_real" in
"$repo_real" | "$repo_real"/*) setup_error "temporary directory lies inside the repository: $tmp" ;;
esac
trap 'rm -rf "$tmp"' EXIT

# =====================================================================================================
# Record parsing, field binding and shared helpers
# =====================================================================================================

field() {
  # field <record> <key> — the single nonempty `key=value` member of a `|`-separated record.
  local rec="$1" key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

validate_record_line() {
  # validate_record_line <line> <tag> <outlog> — 0 well formed; 1 malformed.
  local line="$1" tag="$2" log="$3"
  local -a parts=()
  local tok key val last
  local -A seen=()
  IFS='|' read -r -a parts <<<"$line"
  [ "${#parts[@]}" -ge 2 ] || {
    printf 'record has fewer than two members: [%s]\n' "$line" >>"$log"
    return 1
  }
  [ "${parts[0]}" = "$tag" ] || {
    printf 'record tag %s expected %s\n' "${parts[0]}" "$tag" >>"$log"
    return 1
  }
  last="${parts[${#parts[@]}-1]}"
  [ "$last" = "done=1" ] || {
    printf 'record does not end |done=1: [%s]\n' "$line" >>"$log"
    return 1
  }
  local i=1
  while [ "$i" -lt "${#parts[@]}" ]; do
    tok="${parts[$i]}"
    case "$tok" in
    *=*) ;;
    *)
      printf 'record member lacks key=value: %s\n' "$tok" >>"$log"
      return 1
      ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    case "$key" in
    "" | *[!A-Za-z0-9_]*)
      printf 'record key is malformed: %s\n' "$key" >>"$log"
      return 1
      ;;
    esac
    if [ -n "${seen[$key]+x}" ]; then
      printf 'record key is repeated: %s\n' "$key" >>"$log"
      return 1
    fi
    seen["$key"]=1
    [ -n "$val" ] || {
      printf 'record value is empty for key: %s\n' "$key" >>"$log"
      return 1
    }
    i=$((i + 1))
  done
  [ "${seen[done]+x}" = "x" ] || {
    printf 'record lacks done=1\n' >>"$log"
    return 1
  }
  return 0
}

extract_tagged_record() {
  # extract_tagged_record <file> <tag> <outfile> <log> — 0 exactly one well-formed; 1 otherwise.
  local file="$1" tag="$2" out="$3" log="$4"
  local count line
  count="$(grep -c "^${tag}|" "$file" 2>/dev/null || true)"
  [ "$count" = "1" ] || {
    printf 'expected one %s record, found %s\n' "$tag" "$count" >>"$log"
    return 1
  }
  line="$(grep "^${tag}|" "$file" | head -n 1)"
  printf '%s\n' "$line" >"$out"
  validate_record_line "$line" "$tag" "$log" || return 1
  return 0
}

checker_field_eq() {
  # checker_field_eq <record> <key> <want> <log> — 0 equal; 2 setup on missing field; 1 mismatch.
  local rec="$1" key="$2" want="$3" log="$4" got
  got="$(field "$rec" "$key")" || return 2
  if [ "$got" != "$want" ]; then
    printf '%s=%s expected %s\n' "$key" "$got" "$want" >>"$log"
    return 1
  fi
  return 0
}

require_scenario_checker_record() {
  # require_scenario_checker_record <checker-log> <tag> <out-record> <log>
  extract_tagged_record "$1" "$2" "$3" "$4" ||
    setup_error "$scenario checker record is missing, malformed or repeated" "$(cat "$4" 2>/dev/null || true)"
}

emit_scenario_record() {
  # emit_scenario_record <tag> <record-line> — validate and print one scenario record.
  local tag="$1" line="$2" log="$tmp/emit-$1.log"
  : >"$log"
  validate_record_line "$line" "$tag" "$log" ||
    setup_error "$scenario record is malformed" "$(cat "$log")"
  printf '%s\n' "$line"
}

strip_lean_code() {
  # strip_lean_code <in> <out> — remove nested comments, line comments and string contents while
  # preserving line structure.
  local in="$1" out="$2"
  perl -0777 -e '
    local $/;
    my $s = <STDIN>;
    my $out = "";
    my $i = 0;
    my $n = length($s);
    my $depth = 0;
    while ($i < $n) {
      my $c = substr($s, $i, 1);
      my $c2 = substr($s, $i, 2);
      if ($depth > 0) {
        if ($c2 eq "/-") { $depth++; $i += 2; next; }
        if ($c2 eq "-/") { $depth--; $i += 2; next; }
        if ($c eq "\n") { $out .= "\n"; }
        $i++; next;
      }
      if ($c2 eq "--") {
        while ($i < $n && substr($s, $i, 1) ne "\n") { $i++; }
        next;
      }
      if ($c2 eq "/-") {
        $depth++;
        $out .= " ";
        $i += 2;
        next;
      }
      if ($c eq "\"") {
        $out .= "\"";
        $i++;
        while ($i < $n) {
          my $ch = substr($s, $i, 1);
          $i++;
          if ($ch eq "\\") {
            if ($i < $n) {
              my $esc = substr($s, $i, 1);
              $out .= "\n" if $esc eq "\n";
              $i++;
            }
            next;
          }
          if ($ch eq "\"") { $out .= "\""; last; }
          $out .= "\n" if $ch eq "\n";
        }
        next;
      }
      $out .= $c;
      $i++;
    }
    print $out;
  ' <"$in" >"$out"
}

extract_first_docstring() {
  # extract_first_docstring <in> <out>
  local in="$1" out="$2"
  perl -0777 -ne '
    if (m{/\-!.*?\-/}s) { print $&; exit 0; }
    exit 1;
  ' <"$in" >"$out"
}

scan_forbidden_code() {
  # scan_forbidden_code <stripped-file> <out-log> — 0 clean; 1 forbidden token or attribute found.
  local file="$1" log="$2"
  : >"$log"
  perl -ne '
    my $line = $_;
    my $found = 0;
    while ($line =~ /(?<![A-Za-z0-9_])(sorry|admit|axiom|extern|unsafe|opaque|partial|IO)(?![A-Za-z0-9_])/g) {
      print "$.: token=$1\n";
      $found = 1;
    }
    if ($line =~ /\@\[extern/) {
      print "$.: token=\@[extern\n";
      $found = 1;
    }
    $main::bad ||= $found;
  END { exit($main::bad ? 1 : 0); }
  ' "$file" >>"$log"
}

check_doc_limits() {
  # check_doc_limits <model-file> <workdir> <log> — 0 limits hold; 1 missing limit or positive claim.
  local model="$1" work="$2" log="$3"
  : >"$log"
  mkdir -p "$work" || return 2
  local doc="$work/docstring.txt"
  extract_first_docstring "$model" "$doc" || {
    printf 'module docstring is absent\n' >>"$log"
    return 1
  }
  norm_ci_plain "$doc" "$work/docstring.ci"
  local failed=0
  local phrase
  while IFS= read -r phrase; do
    grep -Fiq -- "$phrase" "$work/docstring.ci" || {
      printf 'module docstring missing limit phrase: %s\n' "$phrase" >>"$log"
      failed=1
    }
  done <<'PHRASES'
abstract concrete model under the twelve named assumptions
no assumption or shared obligation marked discharged
no libuv, os, c-source, native abi, compiler/ffi, refinement, weak-memory, linearizability, progress, liveness or timing claim
PHRASES
  if grep -Eiq -- 'proves[[:space:]]+(libuv|the[[:space:]]+os|os|c/netuv)|(libuv|the[[:space:]]+os|os|c/netuv)[[:space:]]+is[[:space:]]+proved|discharges[[:space:]]+(the[[:space:]]+)?assumptions|all[[:space:]]+assumptions[[:space:]]+discharged' "$work/docstring.ci"; then
    printf 'module docstring makes a positive proof or discharge claim\n' >>"$log"
    failed=1
  fi
  return "$failed"
}

norm_ci_plain() {
  # norm_ci_plain <in> <out> — collapse whitespace, strip markdown emphasis/backticks, lowercase.
  local in="$1" out="$2"
  tr '\n\t' '  ' <"$in" | tr -s ' ' | sed 's/\*//g; s/`//g' | tr '[:upper:]' '[:lower:]' >"$out"
}

norm_ws() {
  local in="$1" out="$2"
  tr '\n\t' '  ' <"$in" | tr -s ' ' | sed 's/^ //; s/ $//' >"$out"
}

has_token() {
  # has_token <file> <token> — 0 when token appears as an identifier-like whole token.
  local file="$1" token="$2"
  perl -0777 -e '
    my ($file, $t) = @ARGV;
    open my $fh, "<", $file or exit 2;
    local $/;
    my $s = <$fh>;
    my $q = quotemeta($t);
    my $re = qr/(?<![A-Za-z0-9_?])$q(?![A-Za-z0-9_?])/;
    exit($s =~ $re ? 0 : 1);
  ' "$file" "$token"
}

has_token_in_text() {
  # has_token_in_text <file> <token> with plain word class (no ? suffix boundary)
  has_token "$1" "$2"
}

has_ci_phrase() {
  local file="$1" phrase="$2"
  grep -Fiq -- "$phrase" "$file"
}

section_body_exact() {
  # section_body_exact <file> <heading> <out> — 0 captured; 2 heading absent.
  local file="$1" heading="$2" out="$3"
  awk -v h="$heading" '
    $0 == h { captured = 1; next }
    captured && /^## / { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$file" >"$out"
}

parse_el_assumption_ids() {
  # parse_el_assumption_ids <stripped-model> <out>
  local model="$1" out="$2"
  awk '
    /^inductive EventLoopAssumptionId where$/ { inb = 1; next }
    inb && /^[[:space:]]*\|/ {
      line = $0
      sub(/^[[:space:]]*\|[[:space:]]*/, "", line)
      sub(/[[:space:]].*/, "", line)
      print line
      next
    }
    inb && /^[^[:space:]]/ { exit }
  ' "$model" >"$out"
}

parse_el_class_map() {
  # parse_el_class_map <stripped-model> <out> — one `id class` pair per line.
  local model="$1" out="$2"
  awk '
    /def seamAssumptionClass[[:space:]]*:/ { inb = 1; next }
    inb && /^[[:space:]]*\|/ {
      line = $0
      sub(/^[[:space:]]*\|[[:space:]]*/, "", line)
      if (line !~ /^[.]/) next
      sub(/^[.]/, "", line)
      if (match(line, /^[A-Za-z0-9_]+/)) {
        id = substr(line, RSTART, RLENGTH)
        rest = substr(line, RSTART + RLENGTH)
        if (match(rest, /=>[[:space:]]*[.]([A-Za-z0-9_]+)/)) {
          seg = substr(rest, RSTART, RLENGTH)
          sub(/.*[.]/, "", seg)
          print id " " seg
        }
      }
      next
    }
    inb && /^[^[:space:]]/ { exit }
  ' "$model" >"$out"
}

parse_el_register_ids() {
  # parse_el_register_ids <stripped-model> <out>
  local model="$1" out="$2"
  awk '
    /def seamAssumptionRegister[[:space:]]*:/ { inb = 1; next }
    inb && /^(@\[|def |theorem |structure |inductive |end )/ { exit }
    inb && /id := [.]/ {
      line = $0
      while (match(line, /id := [.][A-Za-z0-9_]+/)) {
        seg = substr(line, RSTART, RLENGTH)
        sub(/id := [.]/, "", seg)
        print seg
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' "$model" >"$out"
}

extract_register_block() {
  # extract_register_block <stripped-model> <out>
  local model="$1" out="$2"
  awk '
    /def seamAssumptionRegister[[:space:]]*:/ { inb = 1; print; next }
    inb && /^(@\[|def |theorem |structure |inductive |end )/ { exit }
    inb { print }
  ' "$model" >"$out"
}

build_module() {
  local log="$tmp/build.log" rc=0
  timeout "$build_watchdog" lake build LeanIn.Model.EventLoopSeam >"$log" 2>&1
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "lake build LeanIn.Model.EventLoopSeam exceeded its watchdog ($build_watchdog s)"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "lake build LeanIn.Model.EventLoopSeam failed (exit $rc)" "$(tail -n 40 "$log")"
}

run_checker() {
  # run_checker <source> <log> <label>
  local source="$1" log="$2" label="$3" rc=0
  timeout "$watchdog" lake env lean "$source" >"$log" 2>&1
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "$label exceeded its watchdog ($watchdog s)"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "$label did not compile or run (exit $rc)" \
      "$(grep -n -m 30 -E 'error:|unknown identifier|type mismatch|failed' "$log" || true)" \
      "$(tail -n 20 "$log")"
}

# =====================================================================================================
# EL1 — build, declaration inventory, forbidden-token and non-claim audit
# =====================================================================================================

required_decls=(
  LoopPhase LoopHandle TimerStatus TimerEntry ReadinessEntry RequestEntry CallbackRecord LoopState
  loopInitial LoopOp LoopStep LoopReachable LoopInv loopInvB loopInvB_sound loop_initial_inv
  loop_step_inv loop_reachable_inv callback_record_only_under_lock
  callback_drain_requires_released_lock timer_arm_due_equation
  timer_fire_requires_armed_due_generation readiness_observe_non_consuming
  wake_cross_thread_coalesces close_handle_no_pending_when_closed mapped_capability_member
  projectLoopState_fields seamAssumptionRegister_nodup seamAssumptionRegister_complete
  seamAssumptionClass_counts no_seam_assumption_discharged
  iteration_callback_reachable_witness callback_settlement_reachable_witness
  timer_arm_fire_cancel_rearm_reachable_witness readiness_observe_withdraw_reachable_witness
  wake_coalesce_drain_reachable_witness close_settlement_reuse_reachable_witness
  projection_reachable_witness leanCallbackUnderLockMutant leanCallbackUnderLockMutant_breaks
  consumingReadinessBefore consumingReadinessMutant consumingReadinessMutant_breaks
  doubleSettlementMutant doubleSettlementMutant_breaks silentDropCloseMutant
  silentDropCloseMutant_breaks uncoalescedWakeMutant uncoalescedWakeMutant_breaks
  timer_fire_stale_generation_refused timer_cancel_stale_refused
  timer_fire_before_due_refused close_handle_active_readiness_refused
  close_handle_closed_refused handle_reuse_invalidates_readiness
  drain_callback_stale_generation_refused drain_callback_duplicate_settlement_refused
  LoopOp.capabilityKind? opCapability? projectLoopState projectLoopState_handles_agree
  projectLoopState_requests_agree projectLoopState_readiness_agree
  projectLoopState_timers_agree projectLoopStateNearMiss
  projectLoopStateNearMiss_rejected clock_advance_monotone clock_now_state_unchanged
  SeamAssumptionClass EventLoopAssumptionId SeamAssumptionEntry seamAssumptionRegister
  seamAssumptionClass seamAssumptionVerified seamAssumptionRegister_all_unverified
  seamAssumptionPremises seamAssumptionPremises_subset
)

run_el1() {
  local work="$tmp/el1"
  mkdir -p "$work" || setup_error "cannot create EL1 scratch directory"
  [ -f "$model_rel" ] || setup_error "required model file is absent: $model_rel"
  build_module

  local stripped="$work/model.stripped"
  strip_lean_code "$model_rel" "$stripped" ||
    setup_error "could not strip Lean comments and strings from $model_rel"

  # Parse declared names from stripped source.
  perl -ne '
    if (/^\s*(?:\@\[[^\]]*\]\s*)*(?:(?:private|protected|noncomputable)\s+)*(?:inductive|structure|def|theorem|abbrev|class)\s+([A-Za-z0-9_.?\x27]+)/) {
      print "$1\n";
    }
  ' "$stripped" | sort -u >"$work/decls.parsed" || setup_error "declaration parser failed"

  local -a missing=()
  local found=0 name
  for name in "${required_decls[@]}"; do
    if grep -Fxq -- "$name" "$work/decls.parsed"; then
      found=$((found + 1))
    else
      missing+=("$name")
    fi
  done
  local required="${#required_decls[@]}"
  if [ "$found" -ne "$required" ]; then
    assertion_failed "required declarations found $found/$required in stripped module source" \
      "missing: ${missing[*]}" \
      "declarations=0/0 expected $found/$required"
  fi

  # Generate a compiled checker referencing every required declaration.
  {
    printf 'import LeanIn.Model.EventLoopSeam\n'
    for name in "${required_decls[@]}"; do
      printf '#check LeanIn.Model.EventLoopSeam.%s\n' "$name"
    done
    printf '#eval IO.println "el1check|refs=%s|done=1"\n' "$required"
  } >"$work/El1Checker.lean"
  run_checker "$work/El1Checker.lean" "$work/checker.log" "EL1 temporary Lean checker"

  local rec_log="$work/record.log" check_rec
  : >"$rec_log"
  extract_tagged_record "$work/checker.log" "el1check" "$work/checker.rec" "$rec_log" ||
    setup_error "EL1 checker record is missing, malformed or repeated" "$(cat "$rec_log")"
  check_rec="$(cat "$work/checker.rec")"
  local rc=0
  checker_field_eq "$check_rec" refs "$required" "$rec_log" || rc=$?
  if [ "$rc" -eq 2 ]; then
    setup_error "EL1 checker record lacks refs field" "record: [$check_rec]"
  elif [ "$rc" -eq 1 ]; then
    assertion_failed "compiled checker declaration references disagree with required count" "$(cat "$rec_log")"
  fi

  # Forbidden-token scan over stripped source.
  local scan_log="$work/scan.log"
  local scan_rc=0
  scan_forbidden_code "$stripped" "$scan_log" || scan_rc=$?
  if [ "$scan_rc" -eq 1 ]; then
    assertion_failed "module source contains a forbidden token in stripped code" "$(cat "$scan_log")"
  elif [ "$scan_rc" -ne 0 ]; then
    setup_error "forbidden-token scanner failed on the real module source"
  fi

  # Docstring limits.
  local doc_log="$work/docstring.log"
  local doc_rc=0
  check_doc_limits "$model_rel" "$work/doc" "$doc_log" || doc_rc=$?
  if [ "$doc_rc" -eq 1 ]; then
    assertion_failed "module docstring limits/claim relation failed" "$(cat "$doc_log")"
  elif [ "$doc_rc" -ne 0 ]; then
    setup_error "docstring limit detector failed on the real module source"
  fi

  # Controls: comment-only copy accepted; forbidden-token near misses rejected; doc claim rejected.
  local ctrl_work="$work/controls"
  mkdir -p "$ctrl_work" || setup_error "cannot create EL1 control directory"
  cat >"$ctrl_work/comment-only.lean" <<'LEAN'
-- sorry axiom IO in a line comment
/- axiom sorry IO in a block comment -/
def controlOk : Nat := 0
LEAN
  strip_lean_code "$ctrl_work/comment-only.lean" "$ctrl_work/comment-only.stripped"
  if ! scan_forbidden_code "$ctrl_work/comment-only.stripped" "$ctrl_work/comment-only.log"; then
    setup_error "EL1 comment-only control was rejected after comment stripping" "$(cat "$ctrl_work/comment-only.log")"
  fi

  local -A near_miss=(
    [sorry]='def controlSorry : Nat := sorry
'
    [axiom]='axiom controlBad : False
'
    [extern]='@[extern "control"] def controlExtern : Nat := 0
'
    [io]='def controlIo : IO Nat := pure 0
'
  )
  local label content file rc_ctl
  for label in sorry axiom extern io; do
    file="$ctrl_work/near-$label.lean"
    printf '%s' "${near_miss[$label]}" >"$file"
    strip_lean_code "$file" "$file.stripped"
    rc_ctl=0
    scan_forbidden_code "$file.stripped" "$file.log" || rc_ctl=$?
    if [ "$rc_ctl" -eq 0 ]; then
      setup_error "EL1 forbidden-token scanner accepted near-miss control: $label"
    elif [ "$rc_ctl" -ne 1 ]; then
      setup_error "EL1 forbidden-token scanner failed on control: $label"
    fi
  done

  # Docstring positive-claim control: inject "proves libuv" into the module docstring copy.
  local claim_file="$ctrl_work/docstring-claim.lean"
  awk '
    BEGIN { inserted = 0 }
    { if (!inserted && $0 == "-/") { print "This proves libuv."; inserted = 1 } print }
    END { if (!inserted) exit 2 }
  ' "$model_rel" >"$claim_file" || setup_error "could not stage EL1 docstring claim control"
  cmp -s "$model_rel" "$claim_file" &&
    setup_error "EL1 docstring claim control did not change the module copy"
  doc_rc=0
  check_doc_limits "$claim_file" "$ctrl_work/doc" "$ctrl_work/docclaim.log" || doc_rc=$?
  if [ "$doc_rc" -eq 0 ]; then
    setup_error "EL1 docstring limit detector accepted near-miss claiming 'proves libuv'"
  elif [ "$doc_rc" -ne 1 ]; then
    setup_error "EL1 docstring limit detector failed on its control"
  fi

  emit_scenario_record "el1" "el1|build=ok|declarations=${found}/${required}|source_scan=ok|proof_claim=none|controls=ok|done=1"
  printf 'event-loop-seam-contract: EL1 relations hold\n' >&2
}

# =====================================================================================================
# EL2 — assumption register completeness, classes, unverified and no-discharge
# =====================================================================================================

expected_ids=(
  loopOwnerSerialization callbackRecordOnlyNoLeanUnderLock completionIterationOrdering
  timerDueAndGeneration readinessNonConsuming wakeCoalescing closeSettlementNoSilentDrop
  monotoneClockA7 carrierThreadA6 crossThreadWakeTransport eventLoopTransportProfile
  libuvAdapterObservedBehavior
)
expected_classes=(
  implementationDuty implementationDuty implementationDuty implementationDuty
  implementationDuty implementationDuty implementationDuty platformGuarantee
  platformGuarantee adapterAssumption adapterAssumption empiricalAdaptationCue
)

write_expected_register_files() {
  # write_expected_register_files <dir>
  local dir="$1" i
  : >"$dir/expected.ids"
  : >"$dir/expected.classes"
  : >"$dir/expected.map"
  for i in "${!expected_ids[@]}"; do
    printf '%s\n' "${expected_ids[$i]}" >>"$dir/expected.ids"
    printf '%s\n' "${expected_classes[$i]}" >>"$dir/expected.classes"
    printf '%s %s\n' "${expected_ids[$i]}" "${expected_classes[$i]}" >>"$dir/expected.map"
  done
}

class_counts_from_pairs() {
  # class_counts_from_pairs <file of `id class` or `id:class`> <mode> <out>
  local file="$1" mode="$2" out="$3"
  awk -v mode="$mode" '
    {
      line = $0
      if (mode == "colon") { if (match(line, /:[^:]*$/)) { c = substr(line, RSTART + 1); } else next }
      else { n = split(line, a, " "); if (n < 2) next; c = a[2] }
      counts[c]++
    }
    END {
      printf "%d/%d/%d/%d\n", counts["platformGuarantee"] + 0, counts["implementationDuty"] + 0,
        counts["adapterAssumption"] + 0, counts["empiricalAdaptationCue"] + 0
    }
  ' "$file" >"$out"
}

run_el2() {
  local work="$tmp/el2"
  mkdir -p "$work" || setup_error "cannot create EL2 scratch directory"
  [ -f "$model_rel" ] || setup_error "required model file is absent: $model_rel"
  build_module

  local stripped="$work/model.stripped"
  strip_lean_code "$model_rel" "$stripped" ||
    setup_error "could not strip Lean comments and strings from $model_rel"

  local expected_dir="$work/expected"
  mkdir -p "$expected_dir"
  write_expected_register_files "$expected_dir"

  parse_el_assumption_ids "$stripped" "$work/ctor.ids"
  parse_el_register_ids "$stripped" "$work/reg.ids"
  parse_el_class_map "$stripped" "$work/class.map"
  extract_register_block "$stripped" "$work/register.block"

  local log="$work/relations.log"
  : >"$log"
  local failed=0

  sort "$expected_dir/expected.ids" >"$work/expected.ids.sorted"
  sort "$work/ctor.ids" >"$work/ctor.ids.sorted"
  sort "$work/reg.ids" >"$work/reg.ids.sorted"
  if ! cmp -s "$work/expected.ids.sorted" "$work/ctor.ids.sorted"; then
    printf 'EventLoopAssumptionId constructors differ from expected id set\n' >>"$log"
    diff -u "$work/expected.ids.sorted" "$work/ctor.ids.sorted" >>"$log" || true
    failed=1
  fi
  if ! cmp -s "$expected_dir/expected.ids" "$work/reg.ids"; then
    printf 'seamAssumptionRegister ordered ids differ from expected id order\n' >>"$log"
    diff -u "$expected_dir/expected.ids" "$work/reg.ids" >>"$log" || true
    failed=1
  fi
  sort "$work/class.map" >"$work/class.map.sorted"
  sort "$expected_dir/expected.map" >"$work/expected.map.sorted"
  if ! cmp -s "$work/class.map.sorted" "$work/expected.map.sorted"; then
    printf 'seamAssumptionClass mapping differs from expected class map\n' >>"$log"
    diff -u "$work/expected.map.sorted" "$work/class.map.sorted" >>"$log" || true
    failed=1
  fi
  class_counts_from_pairs "$work/class.map" space "$work/src.counts"
  [ "$(cat "$work/src.counts")" = "2/7/2/1" ] || {
    printf 'source class counts=%s expected 2/7/2/1\n' "$(cat "$work/src.counts")" >>"$log"
    failed=1
  }
  if grep -Eq 'verified[[:space:]]*:=[[:space:]]*true' "$work/register.block"; then
    printf 'seamAssumptionRegister marks an entry verified := true\n' >>"$log"
    failed=1
  fi
  grep -Eq 'verified[[:space:]]*:[[:space:]]*Bool[[:space:]]*:=[[:space:]]*false' "$stripped" || {
    printf 'SeamAssumptionEntry does not declare verified : Bool := false\n' >>"$log"
    failed=1
  }
  if [ "$failed" -ne 0 ]; then
    assertion_failed "assumption register source relations failed" "$(cat "$log")"
  fi

  # Temporary compiled checker: instantiate register theorems and evaluate register values.
  cat >"$work/El2Checker.lean" <<'LEAN'
import LeanIn.Model.EventLoopSeam

open LeanInCore.Model.RuntimeContract
open LeanIn.Model.EventLoopSeam

namespace El2Check

def btoString (b : Bool) : String := if b then "true" else "false"

def idName : EventLoopAssumptionId → String
  | .loopOwnerSerialization => "loopOwnerSerialization"
  | .callbackRecordOnlyNoLeanUnderLock => "callbackRecordOnlyNoLeanUnderLock"
  | .completionIterationOrdering => "completionIterationOrdering"
  | .timerDueAndGeneration => "timerDueAndGeneration"
  | .readinessNonConsuming => "readinessNonConsuming"
  | .wakeCoalescing => "wakeCoalescing"
  | .closeSettlementNoSilentDrop => "closeSettlementNoSilentDrop"
  | .monotoneClockA7 => "monotoneClockA7"
  | .carrierThreadA6 => "carrierThreadA6"
  | .crossThreadWakeTransport => "crossThreadWakeTransport"
  | .eventLoopTransportProfile => "eventLoopTransportProfile"
  | .libuvAdapterObservedBehavior => "libuvAdapterObservedBehavior"

def className : SeamAssumptionClass → String
  | .platformGuarantee => "platformGuarantee"
  | .implementationDuty => "implementationDuty"
  | .adapterAssumption => "adapterAssumption"
  | .empiricalAdaptationCue => "empiricalAdaptationCue"

def realIds : List EventLoopAssumptionId := seamAssumptionRegister.map (fun e => e.id)
def idsStr : String := String.intercalate "," (realIds.map idName)
def classesStr : String :=
  String.intercalate "," (seamAssumptionRegister.map (fun e =>
    s!"{idName e.id}:{className (seamAssumptionClass e.id)}"))
def verifiedStr : String :=
  String.intercalate "," (seamAssumptionRegister.map (fun e =>
    s!"{idName e.id}:{btoString (seamAssumptionVerified e.id)}"))
def allUnverified : Bool := seamAssumptionRegister.all (fun e => !e.verified)
def syntheticDupIds : List EventLoopAssumptionId := realIds ++ [.loopOwnerSerialization]
def syntheticIncompleteIds : List EventLoopAssumptionId :=
  realIds.filter (fun a => a != .libuvAdapterObservedBehavior)
def realNodup : Bool := decide realIds.Nodup
def syntheticDupNodup : Bool := decide syntheticDupIds.Nodup
def realCompleteSample : Bool := decide (EventLoopAssumptionId.libuvAdapterObservedBehavior ∈ realIds)
def syntheticIncompleteComplete : Bool :=
  decide (EventLoopAssumptionId.libuvAdapterObservedBehavior ∈ syntheticIncompleteIds)

example : True := by
  have _ := seamAssumptionRegister_nodup
  have _ := seamAssumptionRegister_complete .loopOwnerSerialization
  have _ := seamAssumptionClass_counts
  have _ := no_seam_assumption_discharged .loopOwnerSerialization
  have _ := seamAssumptionRegister_all_unverified
  trivial

#eval IO.println s!"el2check|length={seamAssumptionRegister.length}|ids={idsStr}|classes={classesStr}|verified={verifiedStr}|allUnverified={btoString allUnverified}|realNodup={btoString realNodup}|realComplete={btoString realCompleteSample}|syntheticDupNodup={btoString syntheticDupNodup}|syntheticIncompleteComplete={btoString syntheticIncompleteComplete}|done=1"

end El2Check
LEAN
  run_checker "$work/El2Checker.lean" "$work/checker.log" "EL2 temporary Lean checker"

  local rec_out="$work/checker.rec"
  : >"$log"
  extract_tagged_record "$work/checker.log" "el2check" "$rec_out" "$log" ||
    setup_error "EL2 checker record is missing, malformed or repeated" "$(cat "$log")"
  local rec
  rec="$(cat "$rec_out")"

  local expected_ids_str expected_classes_str expected_verified_str
  expected_ids_str="$(paste -sd, "$expected_dir/expected.ids")"
  expected_classes_str="$(paste -sd, "$expected_dir/expected.map" | sed 's/ /:/g')"
  expected_verified_str="$(awk '{ printf "%s%s:false", (NR > 1 ? "," : ""), $1 }' "$expected_dir/expected.ids")"

  local rc=0
  checker_field_eq "$rec" length 12 "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "EL2 checker record lacks length field"; fi
  if [ "$rc" -eq 1 ]; then failed=1; fi
  rc=0
  checker_field_eq "$rec" ids "$expected_ids_str" "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "EL2 checker record lacks ids field"; fi
  if [ "$rc" -eq 1 ]; then failed=1; fi
  rc=0
  checker_field_eq "$rec" classes "$expected_classes_str" "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "EL2 checker record lacks classes field"; fi
  if [ "$rc" -eq 1 ]; then failed=1; fi
  rc=0
  checker_field_eq "$rec" verified "$expected_verified_str" "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "EL2 checker record lacks verified field"; fi
  if [ "$rc" -eq 1 ]; then failed=1; fi
  rc=0
  checker_field_eq "$rec" allUnverified true "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "EL2 checker record lacks allUnverified field"; fi
  if [ "$rc" -eq 1 ]; then failed=1; fi
  rc=0
  checker_field_eq "$rec" realNodup true "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "EL2 checker record lacks realNodup field"; fi
  if [ "$rc" -eq 1 ]; then failed=1; fi
  rc=0
  checker_field_eq "$rec" realComplete true "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "EL2 checker record lacks realComplete field"; fi
  if [ "$rc" -eq 1 ]; then failed=1; fi
  if [ "$failed" -ne 0 ]; then
    assertion_failed "assumption register compiled relations failed" "$(cat "$log")"
  fi

  # Same-run negative controls evaluated in the same temporary checker.
  local dup synthetic_incomplete
  dup="$(field "$rec" syntheticDupNodup)" || setup_error "EL2 checker record lacks syntheticDupNodup field"
  synthetic_incomplete="$(field "$rec" syntheticIncompleteComplete)" || setup_error "EL2 checker record lacks syntheticIncompleteComplete field"
  [ "$dup" = "false" ] ||
    setup_error "EL2 duplicate-id synthetic register was not rejected by Nodup"
  [ "$synthetic_incomplete" = "false" ] ||
    setup_error "EL2 incomplete synthetic register was not rejected by completeness membership"

  emit_scenario_record "el2" "el2|register=ok|ids=12|counts=2/7/2/1|nodup=ok|complete=ok|unverified=ok|undischarged=ok|negative=rejected|done=1"
  printf 'event-loop-seam-contract: EL2 relations hold\n' >&2
}

# =====================================================================================================
# EL3 — evaluated reachable witnesses, refusals and mutation controls
# =====================================================================================================

run_el3() {
  local work="$tmp/el3"
  mkdir -p "$work" || setup_error "cannot create EL3 scratch directory"
  [ -f "$model_rel" ] || setup_error "required model file is absent: $model_rel"
  build_module

  cat >"$work/El3Checker.lean" <<'LEAN'
import LeanIn.Model.EventLoopSeam

open LeanInCore.Model.RuntimeContract
open LeanIn.Model.EventLoopSeam

namespace El3Check

def btoString (b : Bool) : String := if b then "true" else "false"

def timerStatusName : TimerStatus → String
  | .armed => "armed"
  | .fired => "fired"
  | .cancelled => "cancelled"

def phaseName : LoopPhase → String
  | .idle => "idle"
  | .applying => "applying"
  | .polling => "polling"
  | .draining => "draining"

def findTimer? (s : LoopState) (tid : TimerId) : Option TimerEntry :=
  s.timers.find? (fun e => e.id == tid)

/- Timer trace: arm(5, gen1), advance 5, fire gen1, rearm(3, gen2), cancel gen2. -/
def tEntry1 : TimerEntry :=
  { id := witnessTimerId, generation := witnessGeneration1, tokenId := witnessTokenId,
    due := 5, armedAt := 0, duration := 5, status := .armed }
def tState1 : LoopState :=
  { loopInitial with timers := [tEntry1] }
theorem tStep1 : LoopStep (.timerArm witnessTimerId witnessGeneration1 witnessTokenId 5)
    loopInitial tState1 := by
  apply LoopStep.timerArm
  intro e he
  simp [loopInitial] at he

def tState2 : LoopState := { tState1 with clock := tState1.clock + 5 }
theorem tStep2 : LoopStep (.clockAdvance 5) tState1 tState2 :=
  LoopStep.clockAdvance 5

def tState3 : LoopState :=
  { tState2 with timers := tState2.timers.map (timerFireEntry witnessTimerId witnessGeneration1) }
theorem tStep3 : LoopStep (.timerFire witnessTimerId witnessGeneration1) tState2 tState3 := by
  apply LoopStep.timerFire
  refine ⟨tEntry1, ?_, rfl, rfl, rfl, ?_⟩
  · simp [tState2, tState1]
  · simp [tEntry1, tState2, tState1, loopInitial]

def tEntry2 : TimerEntry :=
  { id := witnessTimerId, generation := witnessGeneration2, tokenId := witnessTokenId,
    due := 8, armedAt := 5, duration := 3, status := .armed }
def tState4 : LoopState :=
  { tState3 with timers := tState3.timers.filter (keepTimerExcept witnessTimerId) ++ [tEntry2] }
theorem tStep4 : LoopStep (.timerArm witnessTimerId witnessGeneration2 witnessTokenId 3)
    tState3 tState4 := by
  apply LoopStep.timerArm
  intro e he hid
  have he' : e ∈ tState1.timers.map (timerFireEntry witnessTimerId witnessGeneration1) := by
    simpa [tState3, tState2] using he
  rw [List.mem_map] at he'
  rcases he' with ⟨e0, he0, rfl⟩
  have he0eq : e0 = tEntry1 := by simpa [tState1] using he0
  subst he0eq
  rw [timerFireEntry_generation]
  simp [tEntry1, witnessGeneration1, witnessGeneration2]

def tState5 : LoopState :=
  { tState4 with timers := tState4.timers.map (timerCancelEntry witnessTimerId witnessGeneration2 witnessTokenId) }
theorem tStep5 : LoopStep (.timerCancel witnessTimerId witnessGeneration2 witnessTokenId)
    tState4 tState5 := by
  apply LoopStep.timerCancel
  refine ⟨tEntry2, ?_, rfl, rfl, rfl, rfl⟩
  simp [tState4, tEntry2]

/- Readiness trace: register handle, register readiness, observe, cancel. -/
def rH : LoopHandle :=
  { id := witnessHandleId, generation := witnessGeneration0, phase := .open }
def rR : ReadinessEntry :=
  { handleId := witnessHandleId, generation := witnessGeneration0, tokenId := witnessTokenId,
    active := true }
def rState0 : LoopState := loopInitial
def rState1 : LoopState := { rState0 with handles := rState0.handles ++ [rH] }
def rState2 : LoopState := { rState1 with readiness := rState1.readiness ++ [rR] }
def rState3 : LoopState := { rState2 with readinessObservations := rState2.readinessObservations + 1 }
def rState4 : LoopState := { rState3 with readiness := rState3.readiness.map (cancelReadinessEntry witnessHandleId witnessGeneration0 witnessTokenId) }
theorem rStep1 : LoopStep (.handleRegister witnessHandleId witnessGeneration0) rState0 rState1 := by
  apply LoopStep.handleRegister
  intro h hm
  simp [rState0, loopInitial] at hm
theorem rStep2 : LoopStep (.readinessRegister witnessHandleId witnessGeneration0 witnessTokenId)
    rState1 rState2 := by
  apply LoopStep.readinessRegister
  · refine ⟨rH, ?_, rfl, rfl, rfl⟩
    simp [rState1, rState0, loopInitial]
  · intro r hr
    simp [rState1, rState0, loopInitial] at hr
theorem rStep3 : LoopStep (.readinessObserve witnessHandleId witnessGeneration0 witnessTokenId)
    rState2 rState3 := by
  apply LoopStep.readinessObserve
  · refine ⟨rR, ?_, rfl, rfl, rfl, rfl⟩
    simp [rState2, rState1]
  · refine ⟨rH, ?_, rfl, rfl, rfl⟩
    simp [rState2, rState1]
theorem rStep4 : LoopStep (.readinessCancel witnessHandleId witnessGeneration0 witnessTokenId)
    rState3 rState4 := by
  apply LoopStep.readinessCancel
  · refine ⟨rR, ?_, rfl, rfl, rfl, rfl⟩
    simp [rState3, rState2]

/- Wake trace: two cross-thread wakes coalesce, beginIteration, wakeDrain. -/
def wState1 : LoopState :=
  { loopInitial with
    wakePending := true
    wakeNotifications := 1
    wakeCoalesced := 0 }
theorem wStep1 : LoopStep (.wakeCrossThread witnessTokenId) loopInitial wState1 := by
  apply LoopStep.wakeCrossThread
def wState2 : LoopState :=
  { wState1 with
    wakePending := true
    wakeNotifications := 2
    wakeCoalesced := 1 }
theorem wStep2 : LoopStep (.wakeCrossThread witnessTokenId) wState1 wState2 := by
  apply LoopStep.wakeCrossThread
def wState3 : LoopState :=
  { wState2 with phase := .applying, backendLockHeld := true, iteration := 1 }
theorem wStep3 : LoopStep .beginIteration wState2 wState3 := by
  apply LoopStep.beginIteration
  · simp [wState2, wState1, loopInitial]
  · simp [wState2, wState1, loopInitial]
def wState4 : LoopState :=
  { wState3 with wakePending := false, wakeDrains := wState3.wakeDrains + 1 }
theorem wStep4 : LoopStep .wakeDrain wState3 wState4 := by
  apply LoopStep.wakeDrain
  · simp [wState3]
  · simp [wState3, wState2]

/- Refusal states and no-step instantiations. -/
def closeReadinessState : LoopState :=
  { loopInitial with
    handles := [{ id := witnessHandleId, generation := witnessGeneration0, phase := .open }]
    readiness := [{ handleId := witnessHandleId, generation := witnessGeneration0,
                    tokenId := witnessTokenId, active := true }] }
theorem closeActiveReadinessNoStep :
    ∀ t, ¬ LoopStep (.closeHandle witnessHandleId witnessGeneration0) closeReadinessState t := by
  apply close_handle_active_readiness_refused
  exact ⟨{ handleId := witnessHandleId, generation := witnessGeneration0,
           tokenId := witnessTokenId, active := true }, by simp [closeReadinessState], rfl, rfl⟩

def cbRecord : CallbackRecord :=
  { key := witnessRequestKey, kind := witnessTerminalKind, iteration := 1 }
def dupDrainState : LoopState :=
  { loopInitial with
    callbacks := [cbRecord]
    terminalEvents := [(witnessRequestKey, witnessTerminalKind)] }
theorem dupDrainNoStep : ∀ t, ¬ LoopStep .drainCallback dupDrainState t := by
  apply drain_callback_duplicate_settlement_refused (c := cbRecord) (rest := [])
  · simp [dupDrainState, cbRecord, witnessRequestKey, witnessTerminalKind]
  · simp [dupDrainState, cbRecord, witnessRequestKey, witnessTerminalKind]

def staleDrainState : LoopState :=
  { loopInitial with
    handles := [{ id := witnessHandleId, generation := witnessGeneration1, phase := .open }]
    callbacks := [cbRecord] }
theorem staleDrainNoStep : ∀ t, ¬ LoopStep .drainCallback staleDrainState t := by
  apply drain_callback_stale_generation_refused (c := cbRecord) (rest := [])
  · simp [staleDrainState, cbRecord, witnessRequestKey, witnessTerminalKind]
  · intro h hm hid
    simp [staleDrainState] at hm
    subst hm
    simp [cbRecord, witnessRequestKey, witnessGeneration0, witnessGeneration1]

theorem staleFireNoStep :
    ∀ t, ¬ LoopStep (.timerFire witnessTimerId witnessGeneration1) tState4 t := by
  apply timer_fire_stale_generation_refused
  intro e he hid
  simp [tState4, tState3, tState2, tState1, keepTimerExcept, timerFireEntry,
    tEntry1, tEntry2, witnessTimerId] at he
  subst he
  simp [tEntry2, witnessGeneration1, witnessGeneration2]

theorem staleCancelNoStep :
    ∀ t, ¬ LoopStep (.timerCancel witnessTimerId witnessGeneration1 witnessTokenId) tState4 t := by
  apply timer_cancel_stale_refused
  intro e he hid hgen htok
  simp [tState4, tState3, tState2, tState1, keepTimerExcept, timerFireEntry,
    tEntry1, tEntry2, witnessTimerId] at he
  subst he
  simp [tEntry2, witnessGeneration1, witnessGeneration2] at hgen

theorem earlyFireNoStep :
    ∀ t, ¬ LoopStep (.timerFire witnessTimerId witnessGeneration1) tState1 t := by
  apply timer_fire_before_due_refused
  intro e he hid hgen
  simp [tState1, tEntry1] at he
  subst he
  simp [tEntry1, tState1, loopInitial]

/- Witness unpacks. -/
example : ∃ s : LoopState, LoopReachable s ∧ s.clock = 5 ∧
    ∃ e ∈ s.timers, e.id = witnessTimerId ∧ e.generation = witnessGeneration2 ∧
      e.status = .cancelled := by
  rcases timer_arm_fire_cancel_rearm_reachable_witness with ⟨s, hr, hc, e, hm, hi, hg, hs⟩
  exact ⟨s, hr, hc, e, hm, hi, hg, hs⟩
example : ∃ s : LoopState, LoopReachable s ∧ s.readiness.length = 1 ∧
    s.readinessObservations = 1 ∧ ∀ r ∈ s.readiness, r.active = false := by
  rcases readiness_observe_withdraw_reachable_witness with ⟨s, hr, hl, ho, ha⟩
  exact ⟨s, hr, hl, ho, ha⟩
example : ∃ s : LoopState, LoopReachable s ∧ s.wakePending = false ∧
    s.wakeNotifications = 2 ∧ s.wakeCoalesced = 1 ∧ s.wakeDrains = 1 ∧
      s.phase = .applying := by
  rcases wake_coalesce_drain_reachable_witness with ⟨s, hr, hp, hn, hc, hd, hph⟩
  exact ⟨s, hr, hp, hn, hc, hd, hph⟩
example : ∃ s : LoopState, LoopReachable s ∧ s.phase = .idle ∧
    (∃ r ∈ s.readiness, r.handleId = witnessHandleId ∧
      r.generation = witnessGeneration0 ∧ r.active = false) ∧
    (∃ h ∈ s.handles, h.id = witnessHandleId ∧ h.generation = witnessGeneration1 ∧
      h.phase = .open) := by
  rcases close_settlement_reuse_reachable_witness with ⟨s, hr, hp, rw, hh⟩
  exact ⟨s, hr, hp, rw, hh⟩

/- Concrete handle close/reuse trace from loopInitial with real LoopStep proofs. -/
def cH : LoopHandle :=
  { id := witnessHandleId, generation := witnessGeneration0, phase := .open }
theorem cH_id : cH.id = witnessHandleId := by simp [cH]
theorem cH_gen : cH.generation = witnessGeneration0 := by simp [cH]
def cR : ReadinessEntry :=
  { handleId := witnessHandleId, generation := witnessGeneration0,
    tokenId := witnessTokenId, active := true }
def cReq : RequestEntry :=
  { key := witnessRequestKey, kind := .streamRead, bound := 4, status := .pending }
def cState0 : LoopState := loopInitial
def cState1 : LoopState := { cState0 with handles := cState0.handles ++ [cH] }
def cState2 : LoopState := { cState1 with readiness := cState1.readiness ++ [cR] }
def cState3 : LoopState :=
  { cState2 with readiness := cState2.readiness.map (cancelReadinessEntry witnessHandleId
      witnessGeneration0 witnessTokenId) }
def cState4 : LoopState := { cState3 with requests := cState3.requests ++ [cReq] }
def cState5 : LoopState :=
  { cState4 with handles := cState4.handles.map (closeHandlePhase witnessHandleId .closing) }
def cState6 : LoopState :=
  { cState5 with
    phase := .applying
    backendLockHeld := true
    iteration := cState5.iteration + 1 }
def cState7 : LoopState := { cState6 with phase := .polling }
def cCb : CallbackRecord :=
  { key := witnessRequestKey, kind := witnessTerminalKind, iteration := cState7.iteration }
def cState8 : LoopState :=
  { cState7 with
    callbacks := cState7.callbacks ++ [cCb]
    callbackExecutionsInLock := 0 }
def cState9 : LoopState := { cState8 with phase := .draining, backendLockHeld := false }
def cState10 : LoopState :=
  { cState9 with
    callbacks := []
    requests := cState9.requests.map (updateRequestTerminal cCb.key cCb.kind)
    terminalEvents := cState9.terminalEvents ++ [(cCb.key, cCb.kind)]
    settledCount := cState9.settledCount + 1 }
def cState11 : LoopState := { cState10 with phase := .idle }
def cState12 : LoopState :=
  { cState11 with handles := cState11.handles.map (closeHandlePhase witnessHandleId .closed) }
def cState13 : LoopState :=
  { cState12 with
    handles := cState12.handles.map (reuseHandleEntry witnessHandleId witnessGeneration1)
    readiness := cState12.readiness.map (invalidateReadinessEntry witnessHandleId) }

theorem cStep1 : LoopStep (.handleRegister witnessHandleId witnessGeneration0) cState0 cState1 := by
  apply LoopStep.handleRegister
  intro h hm
  simp [cState0, loopInitial] at hm
theorem cStep2 : LoopStep (.readinessRegister witnessHandleId witnessGeneration0 witnessTokenId)
    cState1 cState2 := by
  apply LoopStep.readinessRegister
  · refine ⟨cH, ?_, rfl, rfl, rfl⟩
    simp [cState1, cState0, loopInitial]
  · intro r hr
    simp [cState1, cState0, loopInitial] at hr
theorem cStep3 : LoopStep (.readinessCancel witnessHandleId witnessGeneration0 witnessTokenId)
    cState2 cState3 := by
  apply LoopStep.readinessCancel
  refine ⟨cR, ?_, rfl, rfl, rfl, rfl⟩
  simp [cState2, cState1]
theorem cStep4 : LoopStep (.submitRequest witnessRequestKey .streamRead 4) cState3 cState4 := by
  apply LoopStep.submitRequest
  · refine ⟨cH, ?_, rfl, rfl, rfl⟩
    simp [cState3, cState2, cState1]
  · intro e he
    simp [cState3, cState2, cState1, cState0, loopInitial] at he
  · decide
theorem cStep5 : LoopStep (.closeHandle witnessHandleId witnessGeneration0) cState4 cState5 := by
  apply LoopStep.closeHandleToClosing
  · refine ⟨cH, ?_, rfl, rfl, rfl⟩
    simp [cState4, cState3, cState2, cState1, cState0, loopInitial]
  · intro r hr hhid
    have hr3 : r = cancelReadinessEntry witnessHandleId witnessGeneration0
        witnessTokenId cR := by
      have hmem : r ∈ [cancelReadinessEntry witnessHandleId witnessGeneration0
          witnessTokenId cR] := by
        simpa [cState4, cState3, cState2, cState1, cState0, loopInitial] using hr
      simpa using hmem
    rw [hr3]
    simp [cancelReadinessEntry, cR, witnessHandleId, witnessGeneration0, witnessTokenId]
  · refine ⟨cReq, ?_, rfl, rfl⟩
    simp [cState4, cState3, cState2, cState1, cState0, loopInitial]
theorem cStep6 : LoopStep .beginIteration cState5 cState6 := by
  apply LoopStep.beginIteration
  · simp [cState5, cState4, cState3, cState2, cState1, cState0, loopInitial]
  · simp [cState5, cState4, cState3, cState2, cState1, cState0, loopInitial]
theorem cStep7 : LoopStep .beginPoll cState6 cState7 := by
  apply LoopStep.beginPoll
  · simp [cState6]
  · simp [cState6]
theorem cStep8 : LoopStep (.recordCallback witnessRequestKey witnessTerminalKind) cState7 cState8 := by
  apply LoopStep.recordCallback
  · simp [cState7]
  · simp [cState7, cState6]
  · refine ⟨closeHandlePhase witnessHandleId .closing cH, ?_, ?_, ?_, ?_⟩
    · simp [cState7, cState6, cState5, cState4, cState3, cState2, cState1, cState0,
        loopInitial, cH]
    · rw [closeHandlePhase_id]
      simp [cH, witnessRequestKey]
    · rw [closeHandlePhase_generation]
      simp [cH, witnessRequestKey]
    · intro hph
      have hph' : (closeHandlePhase witnessHandleId .closing cH).phase = .closing := by
        rw [closeHandlePhase_of_eq (hid := witnessHandleId) (phase := .closing)
          (h := cH) cH_id]
      rw [hph'] at hph
      cases hph
theorem cStep9 : LoopStep .releaseBackendLock cState8 cState9 := by
  apply LoopStep.releaseBackendLock
  · simp [cState8, cState7]
  · simp [cState8, cState7, cState6]
theorem cStep10 : LoopStep .drainCallback cState9 cState10 := by
  refine LoopStep.drainCallback cCb [] ?_ ?_ ?_ ?_ ?_ ?_
  · simp [cState9]
  · simp [cState9]
  · simp [cState9, cState8, cState7, cState6, cState5, cState4, cState3, cState2,
      cState1, cState0, loopInitial]
  · refine ⟨cReq, ?_, rfl, rfl⟩
    simp [cState9, cState8, cState7, cState6, cState5, cState4, cState3, cState2,
      cState1, cState0, loopInitial]
  · let hClose : LoopHandle := closeHandlePhase witnessHandleId .closing cH
    have hCloseId : hClose.id = witnessHandleId := by
      unfold hClose
      rw [closeHandlePhase_id]
      exact cH_id
    have hCloseGen : hClose.generation = witnessGeneration0 := by
      unfold hClose
      rw [closeHandlePhase_generation]
      exact cH_gen
    have hClosePhase : hClose.phase = .closing := by
      unfold hClose
      rw [closeHandlePhase_of_eq (hid := witnessHandleId) (phase := .closing)
        (h := cH) cH_id]
    refine ⟨hClose, ?_, ?_, ?_, ?_⟩
    · simp [cState9, cState8, cState7, cState6, cState5, cState4, cState3, cState2,
        cState1, cState0, loopInitial, hClose, cH]
    · rw [hCloseId]
      simp [cCb, witnessRequestKey]
    · rw [hCloseGen]
      simp [cCb, witnessRequestKey]
    · exact Or.inr hClosePhase
  · intro te hte
    simp [cState9, cState8, cState7, cState6, cState5, cState4, cState3, cState2,
      cState1, cState0, loopInitial] at hte
theorem cStep11 : LoopStep .endIteration cState10 cState11 := by
  apply LoopStep.endIteration
  · simp [cState10, cState9]
  · simp [cState10, cState9]
  · rfl
theorem cStep12 : LoopStep (.closeHandle witnessHandleId witnessGeneration0) cState11 cState12 := by
  apply LoopStep.closeHandleClosed
  let hClose : LoopHandle := closeHandlePhase witnessHandleId .closing cH
  have hCloseId : hClose.id = witnessHandleId := by
    unfold hClose
    rw [closeHandlePhase_id]
    exact cH_id
  have hCloseGen : hClose.generation = witnessGeneration0 := by
    unfold hClose
    rw [closeHandlePhase_generation]
    exact cH_gen
  have hClosePhase : hClose.phase = .closing := by
    unfold hClose
    rw [closeHandlePhase_of_eq (hid := witnessHandleId) (phase := .closing)
      (h := cH) cH_id]
  · refine ⟨hClose, ?_, ?_, ?_, ?_⟩
    · simp [cState11, cState10, cState9, cState8, cState7, cState6, cState5, cState4,
        cState3, cState2, cState1, cState0, loopInitial, hClose, cH]
    · rw [hCloseId]
    · rw [hCloseGen]
    · exact Or.inr hClosePhase
  · intro r hr hhid
    have hr11 : r ∈ cState11.readiness := by simpa [cState12] using hr
    have hr3 : r = cancelReadinessEntry witnessHandleId witnessGeneration0
        witnessTokenId cR := by
      have hmem : r ∈ [cancelReadinessEntry witnessHandleId witnessGeneration0
          witnessTokenId cR] := by
        simpa [cState11, cState10, cState9, cState8, cState7, cState6, cState5,
          cState4, cState3, cState2, cState1, cState0, loopInitial] using hr11
      simpa using hmem
    rw [hr3]
    simp [cancelReadinessEntry, cR, witnessHandleId, witnessGeneration0, witnessTokenId]
  · intro e he hehid
    have he' : e ∈ cState4.requests.map (updateRequestTerminal cCb.key cCb.kind) := by
      simpa [cState11, cState10, cState9, cState8, cState7, cState6, cState5,
        cState4] using he
    rw [List.mem_map] at he'
    rcases he' with ⟨e0, he0, rfl⟩
    have heq : e0 = cReq := by
      simpa [cState4, cState3, cState2, cState1, cState0, loopInitial] using he0
    subst heq
    have hkey : cReq.key = cCb.key := by simp [cReq, cCb, witnessRequestKey]
    rw [updateRequestTerminal_of_eq hkey]
    simp [IoRequestStatus.isPending]
  · intro c hc
    simp [cState11, cState10] at hc
theorem cStep13 : LoopStep (.handleReuse witnessHandleId witnessGeneration1) cState12 cState13 := by
  apply LoopStep.handleReuse
  let hClose : LoopHandle := closeHandlePhase witnessHandleId .closing cH
  have hCloseId : hClose.id = witnessHandleId := by
    unfold hClose
    rw [closeHandlePhase_id]
    exact cH_id
  have hCloseGen : hClose.generation = witnessGeneration0 := by
    unfold hClose
    rw [closeHandlePhase_generation]
    exact cH_gen
  refine ⟨closeHandlePhase witnessHandleId .closed hClose, ?_, ?_, ?_, ?_⟩
  · simp [cState12, cState11, cState10, cState9, cState8, cState7, cState6, cState5,
      cState4, cState3, cState2, cState1, cState0, loopInitial, hClose, cH]
  · rw [closeHandlePhase_id, hCloseId]
  · rw [closeHandlePhase_of_eq (hid := witnessHandleId) (phase := .closed)
      (h := hClose) hCloseId]
  · rw [closeHandlePhase_generation, hCloseGen]
    simp [witnessGeneration0, witnessGeneration1]

theorem cReuseInvalidates :
    ∀ r ∈ cState13.readiness, r.handleId = witnessHandleId → r.active = false :=
  handle_reuse_invalidates_readiness cStep13

/- Synthetic non-reachable closed-handle state with active readiness and a legal handleReuse
step; evaluated as a transition control only, with no reachability or LoopInv claim. -/
def synthClosedActiveState : LoopState :=
  { loopInitial with
    handles := [{ id := witnessHandleId, generation := witnessGeneration0, phase := .closed }]
    readiness := [{ handleId := witnessHandleId, generation := witnessGeneration0,
                    tokenId := witnessTokenId, active := true }] }
def synthAfterReuse : LoopState :=
  { synthClosedActiveState with
    handles := synthClosedActiveState.handles.map
      (reuseHandleEntry witnessHandleId witnessGeneration1)
    readiness := synthClosedActiveState.readiness.map
      (invalidateReadinessEntry witnessHandleId) }
theorem synthReuseStep :
    LoopStep (.handleReuse witnessHandleId witnessGeneration1)
      synthClosedActiveState synthAfterReuse := by
  apply LoopStep.handleReuse
  refine ⟨{ id := witnessHandleId, generation := witnessGeneration0, phase := .closed },
    ?_, rfl, rfl, ?_⟩
  · simp [synthClosedActiveState, loopInitial]
  · simp [witnessGeneration0, witnessGeneration1]
theorem synthReuseInvalidates :
    ∀ r ∈ synthAfterReuse.readiness, r.handleId = witnessHandleId → r.active = false :=
  handle_reuse_invalidates_readiness synthReuseStep

/- Reachable closed-handle refusal: close_handle_closed_refused on cState12. -/
theorem map_closed_all_closed (l : List LoopHandle) :
    ∀ h ∈ l.map (closeHandlePhase witnessHandleId .closed),
      h.id = witnessHandleId → h.phase = .closed := by
  intro h hm hid
  rw [List.mem_map] at hm
  rcases hm with ⟨h0, _hm0, rfl⟩
  have h0id : h0.id = witnessHandleId :=
    (closeHandlePhase_id witnessHandleId .closed h0).symm.trans hid
  rw [closeHandlePhase_phase]
  exact ite_eq_left h0id
def cState12AllClosed : Prop :=
  ∀ h ∈ cState12.handles, h.id = witnessHandleId → h.phase = .closed
theorem cState12ClosedGuard : cState12AllClosed := by
  intro h hm hid
  have hm' : h ∈ cState11.handles.map (closeHandlePhase witnessHandleId .closed) := by
    simpa [cState12] using hm
  exact map_closed_all_closed cState11.handles h hm' hid
theorem cClosedCloseNoStep :
    ∀ t, ¬ LoopStep (.closeHandle witnessHandleId witnessGeneration0) cState12 t :=
  close_handle_closed_refused (s := cState12) (hid := witnessHandleId)
    (gen := witnessGeneration0) cState12ClosedGuard

def handlePhaseNameFor (s : LoopState) (hid : HandleId) : String :=
  match s.handles.find? (fun h => h.id == hid) with
  | some h =>
      match h.phase with
      | .open => "open"
      | .closing => "closing"
      | .closed => "closed"
  | none => "none"
def handleGenerationFor (s : LoopState) (hid : HandleId) : Nat :=
  match s.handles.find? (fun h => h.id == hid) with
  | some h => h.generation.val
  | none => 0
def closePrePhase : String := handlePhaseNameFor cState12 witnessHandleId
def closePreAllClosed : Bool :=
  cState12.handles.all (fun h => h.id != witnessHandleId || h.phase == .closed)
def closePreClosedCount : Nat :=
  (cState12.handles.filter (fun h => h.id == witnessHandleId && h.phase == .closed)).length
def closeReuseGen : Nat := handleGenerationFor cState13 witnessHandleId
def closeReusePhase : String := handlePhaseNameFor cState13 witnessHandleId
def closeReuseReadinessCount : Nat :=
  (cState13.readiness.filter (fun r => r.handleId == witnessHandleId)).length
def closeReuseReadinessInactive : Bool :=
  cState13.readiness.any (fun r => r.handleId == witnessHandleId &&
    r.generation == witnessGeneration0 && !r.active)
def closeReuseAllInactive : Bool :=
  cState13.readiness.all (fun r => r.handleId != witnessHandleId || !r.active)
def synthActiveBefore : Bool :=
  synthClosedActiveState.readiness.any (fun r => r.handleId == witnessHandleId && r.active)
def synthActiveAfter : Bool :=
  synthAfterReuse.readiness.any (fun r => r.handleId == witnessHandleId && r.active)

/- Mutation controls and breaks instantiations. -/
example : ¬ LoopInv leanCallbackUnderLockMutant := leanCallbackUnderLockMutant_breaks
example : ¬ LoopInv doubleSettlementMutant := doubleSettlementMutant_breaks
example : ¬ LoopInv silentDropCloseMutant := silentDropCloseMutant_breaks
example : ¬ LoopInv uncoalescedWakeMutant := uncoalescedWakeMutant_breaks
example : consumingReadinessMutant.readiness ≠ consumingReadinessBefore.readiness :=
  consumingReadinessMutant_breaks

def beforeActive : String :=
  match consumingReadinessBefore.readiness.head? with
  | some r => btoString r.active
  | none => "none"
def mutantActive : String :=
  match consumingReadinessMutant.readiness.head? with
  | some r => btoString r.active
  | none => "none"

def timerFinalStatus : String :=
  match findTimer? tState5 witnessTimerId with
  | some e => timerStatusName e.status
  | none => "none"
def timerFinalGeneration : Nat :=
  match findTimer? tState5 witnessTimerId with
  | some e => e.generation.val
  | none => 0
def timerRearmDue : Nat :=
  match findTimer? tState4 witnessTimerId with
  | some e => e.due
  | none => 0
def timerRearmGeneration : Nat :=
  match findTimer? tState4 witnessTimerId with
  | some e => e.generation.val
  | none => 0
def timerArmDue : Nat := tEntry1.due
def timerCount : Nat := tState5.timers.length
def timerAfterFireStatus : String :=
  match findTimer? tState3 witnessTimerId with
  | some e => timerStatusName e.status
  | none => "none"

def staleGenerationPresent (s : LoopState) (gen : Generation) : Bool :=
  s.timers.any (fun e => e.id == witnessTimerId && e.generation == gen)
def beforeDueReady : Bool :=
  tState1.timers.any (fun e => e.id == witnessTimerId &&
    e.generation == witnessGeneration1 && e.due ≤ tState1.clock)
def closeActiveReadinessPresent : Bool :=
  closeReadinessState.readiness.any (fun r => r.handleId == witnessHandleId && r.active)
def duplicateTerminalPresent : Bool :=
  dupDrainState.terminalEvents.any (fun te => te.1 == witnessRequestKey)
def staleDrainMismatch : Bool :=
  staleDrainState.handles.all (fun h => h.id == witnessHandleId →
    h.generation ≠ witnessRequestKey.generation)
def wakeAccountingOK : Bool :=
  tState5.clock = 5 && wState4.wakeNotifications = wState4.wakeCoalesced + wState4.wakeDrains +
    (if wState4.wakePending then 1 else 0)
def readinessObserveUnchanged : Bool := rState2.readiness == rState3.readiness
def readinessObserveActive : Bool := rState3.readiness.all (fun r => r.active)
def readinessWithdrawnInactive : Bool := rState4.readiness.all (fun r => !r.active)

#eval IO.println s!"el3check|timerClock={tState5.clock}|timerArmDue={timerArmDue}|timerArmStatus={timerStatusName tEntry1.status}|timerAfterFire={timerAfterFireStatus}|timerRearmGen={timerRearmGeneration}|timerRearmDue={timerRearmDue}|timerFinalGen={timerFinalGeneration}|timerFinalStatus={timerFinalStatus}|timerCount={timerCount}|readinessLen={rState4.readiness.length}|readinessObs={rState4.readinessObservations}|readinessObserveUnchanged={btoString readinessObserveUnchanged}|readinessObserveActive={btoString readinessObserveActive}|readinessWithdrawnInactive={btoString readinessWithdrawnInactive}|wakePending={btoString wState4.wakePending}|wakeNotifications={wState4.wakeNotifications}|wakeCoalesced={wState4.wakeCoalesced}|wakeDrains={wState4.wakeDrains}|wakePhase={phaseName wState4.phase}|wakeAccounting={btoString wakeAccountingOK}|staleGenPresent={btoString (staleGenerationPresent tState4 witnessGeneration1)}|beforeDueReady={btoString beforeDueReady}|closeReadiness={btoString closeActiveReadinessPresent}|duplicateTerminal={btoString duplicateTerminalPresent}|staleDrainMismatch={btoString staleDrainMismatch}|invLeanCallback={btoString (loopInvB leanCallbackUnderLockMutant)}|invDoubleSettlement={btoString (loopInvB doubleSettlementMutant)}|invSilentDropClose={btoString (loopInvB silentDropCloseMutant)}|invUncoalescedWake={btoString (loopInvB uncoalescedWakeMutant)}|beforeActive={beforeActive}|mutantActive={mutantActive}|mutantObs={consumingReadinessMutant.readinessObservations}|mutantDiffers={btoString (consumingReadinessMutant.readiness != consumingReadinessBefore.readiness)}|closePrePhase={closePrePhase}|closePreAllClosed={btoString closePreAllClosed}|closePreClosedCount={closePreClosedCount}|closeReuseGen={closeReuseGen}|closeReusePhase={closeReusePhase}|closeReuseReadinessCount={closeReuseReadinessCount}|closeReuseReadinessInactive={btoString closeReuseReadinessInactive}|closeReuseAllInactive={btoString closeReuseAllInactive}|synthActiveBefore={btoString synthActiveBefore}|synthActiveAfter={btoString synthActiveAfter}|done=1"

end El3Check
LEAN
  run_checker "$work/El3Checker.lean" "$work/checker.log" "EL3 temporary Lean checker"

  local rec_out="$work/checker.rec" log="$work/relations.log"
  : >"$log"
  extract_tagged_record "$work/checker.log" "el3check" "$rec_out" "$log" ||
    setup_error "EL3 checker record is missing, malformed or repeated" "$(cat "$log")"
  local rec
  rec="$(cat "$rec_out")"

  el3_validate() {
    # el3_validate <record> <log> — 0 all real evaluated fields match; 1 mismatch; missing field 2.
    local r="$1" l="$2" rc=0 failed=0
    : >"$l"
    local pair key want
    local -a expected=(
      "timerClock=5" "timerArmDue=5" "timerArmStatus=armed" "timerAfterFire=fired"
      "timerRearmGen=2" "timerRearmDue=8" "timerFinalGen=2" "timerFinalStatus=cancelled"
      "timerCount=1" "readinessLen=1" "readinessObs=1" "readinessObserveUnchanged=true"
      "readinessObserveActive=true" "readinessWithdrawnInactive=true"
      "wakePending=false" "wakeNotifications=2" "wakeCoalesced=1" "wakeDrains=1"
      "wakePhase=applying" "wakeAccounting=true" "staleGenPresent=false"
      "beforeDueReady=false" "closeReadiness=true" "duplicateTerminal=true"
      "staleDrainMismatch=true" "invLeanCallback=false" "invDoubleSettlement=false"
      "invSilentDropClose=false" "invUncoalescedWake=false" "beforeActive=true"
      "mutantActive=false" "mutantObs=1" "mutantDiffers=true"
      "closePrePhase=closed" "closePreAllClosed=true" "closePreClosedCount=1"
      "closeReuseGen=1" "closeReusePhase=open" "closeReuseReadinessCount=1"
      "closeReuseReadinessInactive=true" "closeReuseAllInactive=true"
      "synthActiveBefore=true" "synthActiveAfter=false"
    )
    for pair in "${expected[@]}"; do
      key="${pair%%=*}"
      want="${pair#*=}"
      got="$(field "$r" "$key")" || return 2
      if [ "$got" != "$want" ]; then
        printf '%s=%s expected %s\n' "$key" "$got" "$want" >>"$l"
        failed=1
      fi
    done
    return "$failed"
  }

  local rc=0
  el3_validate "$rec" "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then
    setup_error "EL3 checker record is malformed: missing evaluated field" "record: [$rec]"
  elif [ "$rc" -eq 1 ]; then
    assertion_failed "EL3 evaluated witness/refusal/mutant relations failed" "$(cat "$log")"
  fi

  # Same-invocation self-control: a synthetic record with a mutant invariant expected true must
  # be rejected by the same field validator.
  local bad_rec
  bad_rec="$(printf '%s' "$rec" | sed 's/|invLeanCallback=false|/|invLeanCallback=true|/')"
  [ "$bad_rec" != "$rec" ] ||
    setup_error "EL3 synthetic mutant-invariant control did not change the record"
  local ctl_rc=0
  el3_validate "$bad_rec" "$work/control.log" || ctl_rc=$?
  [ "$ctl_rc" -eq 1 ] ||
    setup_error "EL3 field validator accepted synthetic record with mutant invariant wrongly true"
  # Synthetic record flipping one new close/reuse field must be rejected by the same validator.
  bad_rec="$(printf '%s' "$rec" | sed 's/|closeReuseReadinessInactive=true|/|closeReuseReadinessInactive=false|/')"
  [ "$bad_rec" != "$rec" ] ||
    setup_error "EL3 synthetic reuse-readiness control did not change the record"
  ctl_rc=0
  el3_validate "$bad_rec" "$work/control-reuse.log" || ctl_rc=$?
  [ "$ctl_rc" -eq 1 ] ||
    setup_error "EL3 field validator accepted synthetic record with reuse readiness invalidation wrongly false"
  # Malformed record control.
  local malformed_rc=0
  validate_record_line "el3check|timerClock=5|done=1|extra=bad" "el3check" "$work/malformed.log" || malformed_rc=$?
  [ "$malformed_rc" -eq 1 ] ||
    setup_error "EL3 record validator accepted a malformed checker record"

  emit_scenario_record "el3" "el3|timer=ok|readiness=ok|wake=ok|close=ok|refusals=ok|mutants=rejected|done=1"
  printf 'event-loop-seam-contract: EL3 relations hold\n' >&2
}

# =====================================================================================================
# EL4 — iteration/callback record-only, settlement, mapping and projection
# =====================================================================================================

run_el4() {
  local work="$tmp/el4"
  mkdir -p "$work" || setup_error "cannot create EL4 scratch directory"
  [ -f "$model_rel" ] || setup_error "required model file is absent: $model_rel"
  build_module

  cat >"$work/El4Checker.lean" <<'LEAN'
import LeanIn.Model.EventLoopSeam

open LeanInCore.Model.RuntimeContract
open LeanIn.Model.EventLoopSeam

namespace El4Check

def btoString (b : Bool) : String := if b then "true" else "false"

def phaseName : LoopPhase → String
  | .idle => "idle"
  | .applying => "applying"
  | .polling => "polling"
  | .draining => "draining"

def statusName : IoRequestStatus → String
  | .pending => "pending"
  | .cancelRequested => "cancelRequested"
  | .terminal _ => "terminal"

def termName : IoTerminalKind → String
  | .readCompleted n eof => s!"readCompleted:{n}:{eof}"
  | .writeCompleted w t => s!"writeCompleted:{w}:{t}"
  | .acceptCompleted _ => "acceptCompleted"
  | .connectCompleted => "connectCompleted"
  | .cancelled => "cancelled"
  | .failed _ => "failed"

def capName : Option CapabilityKind → String
  | some .readinessRegister => "readinessRegister"
  | some .readinessCancel => "readinessCancel"
  | some .cancel => "cancel"
  | some .closeHandle => "closeHandle"
  | some .timerArm => "timerArm"
  | some .timerCancel => "timerCancel"
  | some .clockNow => "clockNow"
  | some .wakeCrossThread => "wakeCrossThread"
  | some .listenerBind => "listenerBind"
  | some .listenerAccept => "listenerAccept"
  | some .streamConnect => "streamConnect"
  | some .streamRead => "streamRead"
  | some .streamWrite => "streamWrite"
  | some .streamClose => "streamClose"
  | none => "none"

/- Iteration/callback trace. -/
def sH : LoopHandle :=
  { id := witnessHandleId, generation := witnessGeneration0, phase := .open }
def sReq : RequestEntry :=
  { key := witnessRequestKey, kind := .streamRead, bound := 4, status := .pending }
def sCb : CallbackRecord :=
  { key := witnessRequestKey, kind := witnessTerminalKind, iteration := 1 }
def iState0 : LoopState := loopInitial
def iState1 : LoopState := { iState0 with handles := iState0.handles ++ [sH] }
def iState2 : LoopState := { iState1 with requests := iState1.requests ++ [sReq] }
def iState3 : LoopState :=
  { iState2 with phase := .applying, backendLockHeld := true, iteration := 1 }
def iState4 : LoopState := { iState3 with phase := .polling }
def iState5 : LoopState :=
  { iState4 with callbacks := iState4.callbacks ++ [sCb], callbackExecutionsInLock := 0 }
def iState6 : LoopState := { iState5 with phase := .draining, backendLockHeld := false }
def iState7 : LoopState :=
  { iState6 with
    callbacks := []
    requests := iState6.requests.map (updateRequestTerminal sCb.key sCb.kind)
    terminalEvents := iState6.terminalEvents ++ [(sCb.key, sCb.kind)]
    settledCount := iState6.settledCount + 1 }
def iState8 : LoopState := { iState7 with phase := .idle }

theorem iStep1 : LoopStep (.handleRegister witnessHandleId witnessGeneration0) iState0 iState1 := by
  apply LoopStep.handleRegister
  intro h hm
  simp [iState0, loopInitial] at hm
theorem iStep2 : LoopStep (.submitRequest witnessRequestKey .streamRead 4) iState1 iState2 := by
  apply LoopStep.submitRequest
  · refine ⟨sH, ?_, rfl, rfl, rfl⟩
    simp [iState1, iState0, loopInitial]
  · intro e he
    simp [iState1, iState0, loopInitial] at he
  · decide
theorem iStep3 : LoopStep .beginIteration iState2 iState3 := by
  apply LoopStep.beginIteration
  · simp [iState2, iState1, iState0, loopInitial]
  · simp [iState2, iState1, iState0, loopInitial]
theorem iStep4 : LoopStep .beginPoll iState3 iState4 := by
  apply LoopStep.beginPoll
  · simp [iState3]
  · simp [iState3]
theorem iStep5 : LoopStep (.recordCallback witnessRequestKey witnessTerminalKind) iState4 iState5 := by
  apply LoopStep.recordCallback
  · simp [iState4]
  · simp [iState4, iState3]
  · refine ⟨sH, ?_, rfl, rfl, ?_⟩
    · simp [iState4, iState3, iState2, iState1]
    · decide
theorem iStep6 : LoopStep .releaseBackendLock iState5 iState6 := by
  apply LoopStep.releaseBackendLock
  · simp [iState5, iState4]
  · simp [iState5, iState4, iState3]
theorem iStep7 : LoopStep .drainCallback iState6 iState7 := by
  refine LoopStep.drainCallback sCb [] ?_ ?_ ?_ ?_ ?_ ?_
  · simp [iState6]
  · simp [iState6]
  · simp [iState6, iState5, iState4, iState3, iState2, iState1, iState0, loopInitial]
  · refine ⟨sReq, ?_, rfl, rfl⟩
    simp [iState6, iState5, iState4, iState3, iState2, iState1, iState0, loopInitial]
  · refine ⟨sH, ?_, rfl, rfl, Or.inl rfl⟩
    simp [iState6, iState5, iState4, iState3, iState2, iState1, iState0, loopInitial]
  · intro te hte
    simp [iState6, iState5, iState4, iState3, iState2, iState1, iState0, loopInitial] at hte
theorem iStep8 : LoopStep .endIteration iState7 iState8 := by
  apply LoopStep.endIteration
  · simp [iState7, iState6]
  · simp [iState7, iState6]
  · rfl

example : True := by
  have _ := callback_record_only_under_lock iStep5
  have _ := callback_drain_requires_released_lock iStep7
  trivial

/- Refusals and wrong-phase no-step instantiations. -/
theorem wrongPhaseRecordNoStep (t : LoopState) :
    ¬ LoopStep (.recordCallback witnessRequestKey witnessTerminalKind) loopInitial t := by
  intro h
  cases h with
  | recordCallback hp _ _ => simp [loopInitial] at hp
theorem wrongPhaseDrainNoStep (t : LoopState) :
    ¬ LoopStep .drainCallback loopInitial t := by
  intro h
  cases h with
  | drainCallback _ _ hp _ _ _ _ _ => simp [loopInitial] at hp

def dupState : LoopState :=
  { loopInitial with
    callbacks := [sCb]
    terminalEvents := [(sCb.key, sCb.kind)] }
theorem dupNoStep : ∀ t, ¬ LoopStep .drainCallback dupState t := by
  apply drain_callback_duplicate_settlement_refused (c := sCb) (rest := [])
  · simp [dupState]
  · simp [dupState]

def staleState : LoopState :=
  { loopInitial with
    handles := [{ id := witnessHandleId, generation := witnessGeneration1, phase := .open }]
    callbacks := [sCb] }
theorem staleNoStep : ∀ t, ¬ LoopStep .drainCallback staleState t := by
  apply drain_callback_stale_generation_refused (c := sCb) (rest := [])
  · simp [staleState]
  · intro h hm hid
    simp [staleState] at hm
    subst hm
    simp [sCb, witnessRequestKey, witnessGeneration0, witnessGeneration1]

/- Witness unpack and mutant break. -/
example : ∃ s : LoopState, LoopReachable s ∧ s.phase = .polling ∧
    s.backendLockHeld = true ∧ s.callbackExecutionsInLock = 0 ∧ s.requests.length = 1 ∧
    (∀ e ∈ s.requests, e.status.isPending = true) ∧ s.callbacks.length = 1 ∧
    (∀ c ∈ s.callbacks, c.key = witnessRequestKey ∧ c.kind = witnessTerminalKind ∧
      c.iteration = s.iteration) := by
  rcases iteration_callback_reachable_witness with ⟨s, hr, hp, hl, hc, hrq, hpend, hcb, hcbf⟩
  exact ⟨s, hr, hp, hl, hc, hrq, hpend, hcb, hcbf⟩
example : ∃ s : LoopState, LoopReachable s ∧ s.phase = .idle ∧ s.callbacks = [] ∧
    s.settledCount = 1 ∧ s.terminalEvents = [(witnessRequestKey, witnessTerminalKind)] ∧
    s.requests.length = 1 := by
  rcases callback_settlement_reachable_witness with ⟨s, hr, hp, hcb, hsc, hte, hrq⟩
  exact ⟨s, hr, hp, hcb, hsc, hte, hrq⟩
example : ¬ LoopInv leanCallbackUnderLockMutant := leanCallbackUnderLockMutant_breaks

/- Capability mapping. -/
def mappedOps : List (String × LoopOp × Option CapabilityKind) :=
  [ ("readinessRegister", .readinessRegister witnessHandleId witnessGeneration0 witnessTokenId,
      opCapability? (.readinessRegister witnessHandleId witnessGeneration0 witnessTokenId)),
    ("readinessCancel", .readinessCancel witnessHandleId witnessGeneration0 witnessTokenId,
      opCapability? (.readinessCancel witnessHandleId witnessGeneration0 witnessTokenId)),
    ("requestCancel", .requestCancel witnessRequestKey,
      opCapability? (.requestCancel witnessRequestKey)),
    ("closeHandle", .closeHandle witnessHandleId witnessGeneration0,
      opCapability? (.closeHandle witnessHandleId witnessGeneration0)),
    ("timerArm", .timerArm witnessTimerId witnessGeneration0 witnessTokenId 1,
      opCapability? (.timerArm witnessTimerId witnessGeneration0 witnessTokenId 1)),
    ("timerCancel", .timerCancel witnessTimerId witnessGeneration0 witnessTokenId,
      opCapability? (.timerCancel witnessTimerId witnessGeneration0 witnessTokenId)),
    ("clockNow", .clockNow, opCapability? .clockNow),
    ("wakeCrossThread", .wakeCrossThread witnessTokenId,
      opCapability? (.wakeCrossThread witnessTokenId)) ]

def unmappedOps : List (String × Option CapabilityKind) :=
  [ ("beginIteration", opCapability? .beginIteration),
    ("beginPoll", opCapability? .beginPoll),
    ("releaseBackendLock", opCapability? .releaseBackendLock),
    ("wakeDrain", opCapability? .wakeDrain),
    ("handleRegister", opCapability? (.handleRegister witnessHandleId witnessGeneration0)),
    ("handleReuse", opCapability? (.handleReuse witnessHandleId witnessGeneration1)),
    ("submitRequest", opCapability? (.submitRequest witnessRequestKey .streamRead 4)),
    ("readinessObserve", opCapability? (.readinessObserve witnessHandleId witnessGeneration0 witnessTokenId)),
    ("recordCallback", opCapability? (.recordCallback witnessRequestKey witnessTerminalKind)),
    ("timerFire", opCapability? (.timerFire witnessTimerId witnessGeneration0)),
    ("drainCallback", opCapability? .drainCallback),
    ("endIteration", opCapability? .endIteration),
    ("clockAdvance", opCapability? (.clockAdvance 1)) ]

def mappedStr : String :=
  String.intercalate "," (mappedOps.map (fun t => s!"{t.1}:{capName t.2.2}"))
def unmappedStr : String :=
  String.intercalate "," (unmappedOps.map (fun t => s!"{t.1}:{capName t.2}"))
def mappedKinds : List CapabilityKind :=
  mappedOps.filterMap (fun t => t.2.2)
def mappedMembers : Nat :=
  (mappedKinds.filter (fun k => decide (k ∈ capabilityRegister))).length
def mappedOutside : Nat :=
  (mappedKinds.filter (fun k => !decide (k ∈ capabilityRegister))).length
example : CapabilityKind.readinessRegister ∈ capabilityRegister :=
  mapped_capability_member (op := .readinessRegister witnessHandleId witnessGeneration0 witnessTokenId)
    (k := .readinessRegister) rfl

/- Projection over a non-empty concrete state. -/
def projTimer : TimerEntry :=
  { id := witnessTimerId, generation := witnessGeneration0, tokenId := witnessTokenId,
    due := 7, armedAt := 0, duration := 7, status := .armed }
def projReadiness : ReadinessEntry :=
  { handleId := witnessHandleId, generation := witnessGeneration0, tokenId := witnessTokenId,
    active := true }
def projState : LoopState :=
  { loopInitial with
    clock := 7
    wakePending := true
    wakeCoalesced := 1
    readinessObservations := 2
    handles := [{ id := witnessHandleId, generation := witnessGeneration0, phase := .open }]
    requests := [{ key := witnessRequestKey, kind := .streamRead, bound := 4, status := .terminal witnessTerminalKind }]
    readiness := [projReadiness]
    timers := [projTimer]
    terminalEvents := [(witnessRequestKey, witnessTerminalKind)]
    settledCount := 1 }

def proj := projectLoopState projState

def projClockAgree : Bool := proj.clock == projState.clock
def projWakeAgree : Bool := proj.loopWakePending == projState.wakePending
def projCoalescedAgree : Bool := proj.loopWakeCoalesced == projState.wakeCoalesced
def projHandlesAgree : Bool :=
  proj.handles.map (fun h => (h.id, h.generation, h.phase)) ==
    projState.handles.map (fun h => (h.id, h.generation, h.phase))
def projRequestsAgree : Bool :=
  proj.requests.map (fun e => (e.key, e.kind, e.bound, e.status)) ==
    projState.requests.map (fun e => (e.key, e.kind, e.bound, e.status))
def projReadinessAgree : Bool :=
  proj.readiness.map (fun r => (r.handleId, r.generation, r.tokenId, r.active)) ==
    projState.readiness.map (fun r => (r.handleId, r.generation, r.tokenId, r.active))
def projTimersAgree : Bool :=
  proj.timers.map (fun e => (e.id, e.generation, e.tokenId, e.due, e.armed, e.fired)) ==
    projState.timers.map (fun e => (e.id, e.generation, e.tokenId, e.due,
      decide (e.status = .armed), decide (e.status = .fired)))
def projObservationsAgree : Bool := proj.readinessObservations == projState.readinessObservations
def projChildrenEmpty : Bool := proj.reservedChildren.isEmpty && proj.claimedChildren.isEmpty
def nearMissDisagrees : Bool :=
  (projectLoopStateNearMiss projState).loopWakePending != projState.wakePending

example : True := by
  have _ := projectLoopState_fields projState
  have _ := projectLoopState_handles_agree projState
  have _ := projectLoopState_requests_agree projState
  have _ := projectLoopState_readiness_agree projState
  have _ := projectLoopState_timers_agree projState
  have _ := projectLoopStateNearMiss_rejected projState
  have _ := projection_reachable_witness
  trivial

#eval IO.println s!"el4check|iterPhase={phaseName iState3.phase}|iterLock={btoString iState3.backendLockHeld}|iterCount={iState3.iteration}|pollPhase={phaseName iState4.phase}|pollLock={btoString iState4.backendLockHeld}|recordPhase={phaseName iState5.phase}|recordLock={btoString iState5.backendLockHeld}|recordCbLen={iState5.callbacks.length}|recordCbIter={iState5.callbacks.head?.map (fun c => c.iteration)}|recordRequestsPending={btoString (iState5.requests.all (fun e => e.status.isPending))}|recordExecInLock={iState5.callbackExecutionsInLock}|releasePhase={phaseName iState6.phase}|releaseLock={btoString iState6.backendLockHeld}|drainPhase={phaseName iState7.phase}|drainLock={btoString iState7.backendLockHeld}|drainCbLen={iState7.callbacks.length}|drainStatus={statusName (iState7.requests.head?.map (fun e => e.status) |>.getD .pending)}|drainTermLen={iState7.terminalEvents.length}|drainSettled={iState7.settledCount}|endPhase={phaseName iState8.phase}|endLock={btoString iState8.backendLockHeld}|endCbLen={iState8.callbacks.length}|invLeanCallback={btoString (loopInvB leanCallbackUnderLockMutant)}|mapped={mappedStr}|unmapped={unmappedStr}|mappedMembers={mappedMembers}/{mappedKinds.length}|mappedOutside={mappedOutside}|projClock={btoString projClockAgree}|projWake={btoString projWakeAgree}|projCoalesced={btoString projCoalescedAgree}|projHandles={btoString projHandlesAgree}|projRequests={btoString projRequestsAgree}|projReadiness={btoString projReadinessAgree}|projTimers={btoString projTimersAgree}|projObservations={btoString projObservationsAgree}|projChildrenEmpty={btoString projChildrenEmpty}|nearMissDisagrees={btoString nearMissDisagrees}|done=1"

end El4Check
LEAN
  run_checker "$work/El4Checker.lean" "$work/checker.log" "EL4 temporary Lean checker"

  local rec_out="$work/checker.rec" log="$work/relations.log"
  : >"$log"
  extract_tagged_record "$work/checker.log" "el4check" "$rec_out" "$log" ||
    setup_error "EL4 checker record is missing, malformed or repeated" "$(cat "$log")"
  local rec
  rec="$(cat "$rec_out")"

  el4_validate() {
    local r="$1" l="$2" rc=0 failed=0
    : >"$l"
    local pair key want
    local -a mapped_expected=(
      "readinessRegister:readinessRegister" "readinessCancel:readinessCancel"
      "requestCancel:cancel" "closeHandle:closeHandle" "timerArm:timerArm"
      "timerCancel:timerCancel" "clockNow:clockNow" "wakeCrossThread:wakeCrossThread"
    )
    local -a unmapped_expected=(
      "beginIteration:none" "beginPoll:none" "releaseBackendLock:none" "wakeDrain:none"
      "handleRegister:none" "handleReuse:none" "submitRequest:none" "readinessObserve:none"
      "recordCallback:none" "timerFire:none" "drainCallback:none" "endIteration:none"
      "clockAdvance:none"
    )
    local mapped_want unmapped_want
    mapped_want="$(IFS=,; printf '%s' "${mapped_expected[*]}")"
    unmapped_want="$(IFS=,; printf '%s' "${unmapped_expected[*]}")"
    local -a expected=(
      "iterPhase=applying" "iterLock=true" "iterCount=1" "pollPhase=polling"
      "pollLock=true" "recordPhase=polling" "recordLock=true" "recordCbLen=1"
      "recordCbIter=(some 1)" "recordRequestsPending=true" "recordExecInLock=0"
      "releasePhase=draining" "releaseLock=false" "drainPhase=draining"
      "drainLock=false" "drainCbLen=0" "drainStatus=terminal" "drainTermLen=1"
      "drainSettled=1" "endPhase=idle" "endLock=false" "endCbLen=0"
      "invLeanCallback=false" "mapped=$mapped_want" "unmapped=$unmapped_want"
      "mappedMembers=8/8" "mappedOutside=0" "projClock=true" "projWake=true"
      "projCoalesced=true" "projHandles=true" "projRequests=true"
      "projReadiness=true" "projTimers=true" "projObservations=true"
      "projChildrenEmpty=true" "nearMissDisagrees=true"
    )
    for pair in "${expected[@]}"; do
      key="${pair%%=*}"
      want="${pair#*=}"
      got="$(field "$r" "$key")" || return 2
      if [ "$got" != "$want" ]; then
        printf '%s=%s expected %s\n' "$key" "$got" "$want" >>"$l"
        failed=1
      fi
    done
    return "$failed"
  }

  local rc=0
  el4_validate "$rec" "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then
    setup_error "EL4 checker record is malformed: missing evaluated field" "record: [$rec]"
  elif [ "$rc" -eq 1 ]; then
    assertion_failed "EL4 iteration/callback/mapping/projection relations failed" "$(cat "$log")"
  fi

  # Same-invocation self-controls: a synthetic record with the near-miss wake bit asserted
  # agreeing, or an unmapped operation asserted to belong to the register, must be rejected.
  local bad_rec ctl_rc=0
  bad_rec="$(printf '%s' "$rec" | sed 's/|nearMissDisagrees=true|/|nearMissDisagrees=false|/')"
  [ "$bad_rec" != "$rec" ] ||
    setup_error "EL4 near-miss projection control did not change the record"
  el4_validate "$bad_rec" "$work/control1.log" || ctl_rc=$?
  [ "$ctl_rc" -eq 1 ] ||
    setup_error "EL4 field validator accepted synthetic near-miss projection agreement"
  ctl_rc=0
  bad_rec="$(printf '%s' "$rec" | sed 's/|mappedOutside=0|/|mappedOutside=1|/')"
  [ "$bad_rec" != "$rec" ] ||
    setup_error "EL4 unmapped-operation control did not change the record"
  el4_validate "$bad_rec" "$work/control2.log" || ctl_rc=$?
  [ "$ctl_rc" -eq 1 ] ||
    setup_error "EL4 field validator accepted synthetic out-of-register mapped operation"

  emit_scenario_record "el4" "el4|iteration=ok|callback=ok|mapping=ok|projection=ok|mutants=rejected|done=1"
  printf 'event-loop-seam-contract: EL4 relations hold\n' >&2
}

# =====================================================================================================
# EL5 — kernel axiom dependency audit and no-sorry control
# =====================================================================================================

audited_theorems=(
  loopInvB_sound loop_initial_inv loop_step_inv loop_reachable_inv
  callback_record_only_under_lock callback_drain_requires_released_lock
  timer_arm_due_equation timer_fire_requires_armed_due_generation
  readiness_observe_non_consuming wake_cross_thread_coalesces
  close_handle_no_pending_when_closed mapped_capability_member projectLoopState_fields
  seamAssumptionRegister_nodup seamAssumptionRegister_complete seamAssumptionClass_counts
  no_seam_assumption_discharged iteration_callback_reachable_witness
  callback_settlement_reachable_witness timer_arm_fire_cancel_rearm_reachable_witness
  readiness_observe_withdraw_reachable_witness wake_coalesce_drain_reachable_witness
  close_settlement_reuse_reachable_witness projection_reachable_witness
  leanCallbackUnderLockMutant_breaks consumingReadinessMutant_breaks
  doubleSettlementMutant_breaks silentDropCloseMutant_breaks uncoalescedWakeMutant_breaks
  timer_fire_stale_generation_refused timer_cancel_stale_refused
  timer_fire_before_due_refused close_handle_active_readiness_refused
  close_handle_closed_refused handle_reuse_invalidates_readiness
  drain_callback_stale_generation_refused drain_callback_duplicate_settlement_refused
  projectLoopState_handles_agree projectLoopState_requests_agree
  projectLoopState_readiness_agree projectLoopState_timers_agree
  projectLoopStateNearMiss_rejected clock_advance_monotone clock_now_state_unchanged
  seamAssumptionRegister_all_unverified seamAssumptionPremises_subset
)

audit_record() {
  # audit_record <log> <qualified-name> <out-axioms> — 0 parsed; 2 absent/malformed.
  local log="$1" name="$2" out="$3"
  local matches count chunk inner
  matches="$(grep -F -- "'$name'" "$log" || true)"
  [ -n "$matches" ] || return 2
  count="$(printf '%s\n' "$matches" | grep -F -c -- "'$name'" || true)"
  [ "$count" -eq 1 ] || return 2
  chunk="$(awk -v pat="'$name'" '
    index($0, pat) { show = 1 }
    show { print }
    show && (/\]/ || /does not depend on any axioms/) { exit }
  ' "$log")"
  chunk="$(printf '%s' "$chunk" | tr '\n' ' ' | tr -s ' ')"
  if [[ "$chunk" == *"does not depend on any axioms"* ]]; then
    : >"$out"
    return 0
  fi
  if [[ "$chunk" =~ depends\ on\ axioms:\ \[([^]]*)\] ]]; then
    inner="${BASH_REMATCH[1]}"
    printf '%s' "$inner" >"$out"
    return 0
  fi
  return 2
}

audit_allowed() {
  # audit_allowed <axioms-file> <bad-out> — 0 all allowed; 1 a disallowed or sorryAx appears.
  local file="$1" bad="$2" content raw ax
  : >"$bad"
  content="$(cat "$file")"
  [ -n "$content" ] || return 0
  local -a axs=()
  IFS=',' read -r -a axs <<<"$content"
  for raw in "${axs[@]}"; do
    ax="$(printf '%s' "$raw" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    [ -n "$ax" ] || continue
    case "$ax" in
    propext | Classical.choice | Quot.sound) ;;
    *) printf '%s\n' "$ax" >>"$bad" ;;
    esac
  done
  [ ! -s "$bad" ]
}

run_el5() {
  local work="$tmp/el5"
  mkdir -p "$work" || setup_error "cannot create EL5 scratch directory"
  [ -f "$model_rel" ] || setup_error "required model file is absent: $model_rel"
  build_module

  {
    printf 'import LeanIn.Model.EventLoopSeam\n'
    local name
    for name in "${audited_theorems[@]}"; do
      printf '#print axioms LeanIn.Model.EventLoopSeam.%s\n' "$name"
    done
  } >"$work/El5Checker.lean"
  run_checker "$work/El5Checker.lean" "$work/checker.log" "EL5 temporary Lean checker"

  local log="$work/audit.log"
  : >"$log"
  local failed=0 name printed axi_file bad_file audit_rc
  for name in "${audited_theorems[@]}"; do
    printed="LeanIn.Model.EventLoopSeam.$name"
    axi_file="$work/ax-${name}.txt"
    bad_file="$work/bad-${name}.txt"
    audit_rc=0
    audit_record "$work/checker.log" "$printed" "$axi_file" || audit_rc=$?
    if [ "$audit_rc" -eq 2 ]; then
      setup_error "EL5 axiom record is missing, malformed or repeated for $printed" "$(tail -n 20 "$work/checker.log")"
    fi
    if ! audit_allowed "$axi_file" "$bad_file"; then
      printf 'theorem %s depends on disallowed axiom(s): %s\n' "$printed" "$(tr '\n' ',' <"$bad_file")" >>"$log"
      failed=1
    fi
    if grep -Fq -- 'sorryAx' "$axi_file"; then
      printf 'theorem %s depends on sorryAx\n' "$printed" >>"$log"
      failed=1
    fi
  done
  if [ "$failed" -ne 0 ]; then
    assertion_failed "kernel axiom audit found disallowed axioms or sorryAx" "$(cat "$log")"
  fi

  # Same-run controls: unauthorized axiom module and synthetic sorry module.
  cat >"$work/unauthorized-axiom.lean" <<'LEAN'
axiom unauthorizedV272Axiom : False
theorem unauthorizedV272Theorem : False := unauthorizedV272Axiom
#print axioms unauthorizedV272Theorem
LEAN
  local rc=0
  timeout "$watchdog" lake env lean "$work/unauthorized-axiom.lean" >"$work/unauthorized.log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && setup_error "EL5 unauthorized-axiom control exceeded its watchdog"
  [ "$rc" -eq 0 ] || setup_error "EL5 unauthorized-axiom control did not compile" "$(tail -n 20 "$work/unauthorized.log")"
  audit_rc=0
  audit_record "$work/unauthorized.log" "unauthorizedV272Theorem" "$work/unauthorized.ax" || audit_rc=$?
  [ "$audit_rc" -eq 0 ] || setup_error "EL5 unauthorized-axiom control produced no parseable record"
  if audit_allowed "$work/unauthorized.ax" "$work/unauthorized.bad"; then
    setup_error "EL5 axiom auditor accepted the synthetic unauthorizedV272Axiom control"
  fi
  grep -Fq -- 'unauthorizedV272Axiom' "$work/unauthorized.ax" ||
    setup_error "EL5 unauthorized-axiom control did not report unauthorizedV272Axiom"

  cat >"$work/sorry-axiom.lean" <<'LEAN'
theorem syntheticEventLoopSorry : True := by sorry
#print axioms syntheticEventLoopSorry
LEAN
  rc=0
  timeout "$watchdog" lake env lean "$work/sorry-axiom.lean" >"$work/sorry.log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && setup_error "EL5 sorry control exceeded its watchdog"
  [ "$rc" -eq 0 ] || setup_error "EL5 sorry control did not compile" "$(tail -n 20 "$work/sorry.log")"
  audit_rc=0
  audit_record "$work/sorry.log" "syntheticEventLoopSorry" "$work/sorry.ax" || audit_rc=$?
  [ "$audit_rc" -eq 0 ] || setup_error "EL5 sorry control produced no parseable record"
  if audit_allowed "$work/sorry.ax" "$work/sorry.bad"; then
    setup_error "EL5 axiom auditor accepted the synthetic sorryAx control"
  fi
  grep -Fq -- 'sorryAx' "$work/sorry.ax" ||
    setup_error "EL5 sorry control did not report sorryAx"

  emit_scenario_record "el5" "el5|axioms=allowed_only|sorries=0|theorems=${#audited_theorems[@]}|negative_control=rejected|done=1"
  printf 'event-loop-seam-contract: EL5 relations hold\n' >&2
}

# =====================================================================================================
# EL6 — design-page sections, assumption-table cross-binding, links and limits
# =====================================================================================================

el6_headings=(
  "## Scope and boundary"
  "## Concrete loop, iteration and callback model"
  "## Timers, readiness, wake and handle lifecycle"
  "## Capability seam mapping and projection"
  "## Named platform assumption register"
  "## Kernel-checked invariants, witnesses and mutation controls"
  "## Focused conformance controls"
  "## Bounded own-backend/replace decision note"
  "## What is not claimed"
)

extract_markdown_links() {
  # extract_markdown_links <file> <out>
  local file="$1" out="$2"
  perl -ne 'while (/\]\(([^)]+)\)/g) { print "$1\n" }' "$file" >"$out"
}

resolve_links_from_dir() {
  # resolve_links_from_dir <link-file> <base-dir> <root> <outlog> — 0 all resolve inside root.
  local links="$1" base="$2" root="$3" log="$4"
  local target clean resolved failed=0
  while IFS= read -r target; do
    [ -n "$target" ] || continue
    clean="${target%%#*}"
    clean="${clean%% *}"
    case "$clean" in
    http://* | https://* | mailto:*)
      printf 'non-relative link target: %s\n' "$target" >>"$log"
      failed=1
      continue
      ;;
    /*)
      printf 'absolute link target: %s\n' "$target" >>"$log"
      failed=1
      continue
      ;;
    esac
    resolved="$(realpath -m "$base/$clean")" || {
      printf 'cannot resolve link target: %s\n' "$target" >>"$log"
      failed=1
      continue
    }
    case "$resolved" in
    "$root"/*) ;;
    *)
      printf 'link escapes repository root: %s -> %s\n' "$target" "$resolved" >>"$log"
      failed=1
      continue
      ;;
    esac
    [ -f "$resolved" ] || {
      printf 'link target is not an existing file: %s -> %s\n' "$target" "$resolved" >>"$log"
      failed=1
    }
  done <"$links"
  return "$failed"
}

design_claim_pattern='proves[[:space:]]+(libuv|the[[:space:]]+os|os|backend|c/netuv)|(libuv|the[[:space:]]+os|os|backend)[[:space:]]+is[[:space:]]+proved|discharges[[:space:]]+(the[[:space:]]+)?assumptions|all[[:space:]]+assumptions[[:space:]]+discharged'

el6_has_blanket_public_api_claim() {
  # el6_has_blanket_public_api_claim <normalized-file> — 0 when a blanket "no public API"
  # claim appears without the accurate route qualifier ("no public API route").
  local file="$1"
  perl -0777 -ne 'exit(/\bno public api\b(?!\s+route\b)/i ? 0 : 1)' "$file"
}

el6_require_bound_sentence() {
  # el6_require_bound_sentence <ci-normalized-section> <exact-sentence> <label> <log>
  local file="$1" sentence="$2" label="$3" log="$4"
  if ! grep -Fq -- "$sentence" "$file"; then
    printf '%s lacks bound sentence: %s\n' "$label" "$sentence" >>"$log"
    return 1
  fi
  return 0
}

el6_detect() {
  # el6_detect <design-file> <model-file> <root> <workdir> <log> — 0 accept; 1 relation failure.
  local design="$1" model="$2" root="$3" work="$4" log="$5"
  : >"$log"
  mkdir -p "$work" || return 2
  local failed=0
  [ -f "$design" ] || { printf 'design page is absent: %s\n' "$design" >>"$log"; return 1; }
  [ -f "$model" ] || { printf 'model module is absent: %s\n' "$model" >>"$log"; return 1; }

  local stripped="$work/model.stripped"
  strip_lean_code "$model" "$stripped" || return 1

  local title='# 20 — Event-loop capability seam: mechanized assumptions and conformance'
  local title_count title_line
  title_count="$(grep -Fxc -- "$title" "$design" || true)"
  if [ "$title_count" -ne 1 ]; then
    printf 'title count=%s expected 1: %s\n' "$title_count" "$title" >>"$log"
    failed=1
  fi
  title_line="$(grep -nFx -- "$title" "$design" | head -n 1 | cut -d: -f1)"
  [ -n "$title_line" ] || title_line=0

  local idx=0 heading line prev=0 body
  for heading in "${el6_headings[@]}"; do
    idx=$((idx + 1))
    count="$(grep -Fxc -- "$heading" "$design" || true)"
    if [ "$count" -ne 1 ]; then
      printf 'section heading count=%s expected 1: %s\n' "$count" "$heading" >>"$log"
      failed=1
    fi
    line="$(grep -nFx -- "$heading" "$design" | head -n 1 | cut -d: -f1)"
    [ -n "$line" ] || line=0
    if [ "$line" -le "$prev" ] || [ "$line" -eq 0 ]; then
      printf 'section heading out of order at line=%s (previous %s): %s\n' "$line" "$prev" "$heading" >>"$log"
      failed=1
    else
      prev="$line"
    fi
    if [ "$idx" -eq 1 ] && [ "$title_line" -eq 0 -o "$title_line" -ge "$line" ]; then
      printf 'title does not precede the first section heading\n' >>"$log"
      failed=1
    fi
    section_body_exact "$design" "$heading" "$work/sec$idx" || {
      : >"$work/sec$idx"
      printf 'section body is absent: %s\n' "$heading" >>"$log"
      failed=1
    }
    norm_ci_plain "$work/sec$idx" "$work/sec$idx.ci"
  done

  # Assumption table cross-binding.
  local table="$work/assumptions.md"
  section_body_exact "$design" "## Named platform assumption register" "$table" || : >"$table"
  local header='| Id | Class | Statement | Status |'
  if [ "$(grep -Fxc -- "$header" "$table" || true)" -ne 1 ]; then
    printf 'assumption table header absent or repeated\n' >>"$log"
    failed=1
  fi
  awk -v h="$header" '
    $0 == h { found = 1; next }
    found && !skip { skip = 1; next }
    found && /^\|/ {
      line = $0
      sub(/^\|/, "", line); sub(/\|$/, "", line)
      n = split(line, a, "|")
      if (n != 4) next
      for (i = 1; i <= 4; i++) {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", a[i])
        gsub(/`/, "", a[i])
      }
      if (a[1] == "Id" || a[1] ~ /^-+$/) next
      printf "%s\t%s\t%s\t%s\n", a[1], a[2], a[3], a[4]
      next
    }
    found && !/^\|/ { exit }
  ' "$table" >"$work/doc.rows"
  local doc_rows
  doc_rows="$(wc -l <"$work/doc.rows" | tr -d ' ')"
  if [ "$doc_rows" -ne 12 ]; then
    printf 'assumption table row count=%s expected 12\n' "$doc_rows" >>"$log"
    failed=1
  fi
  cut -f1 "$work/doc.rows" >"$work/doc.ids"
  local unique_ids
  unique_ids="$(sort -u "$work/doc.ids" | wc -l | tr -d ' ')"
  if [ "$unique_ids" -ne 12 ]; then
    printf 'assumption table unique ids=%s expected 12\n' "$unique_ids" >>"$log"
    failed=1
  fi
  awk -F'\t' '$3 == "" { print "row has empty statement: " $1 }' "$work/doc.rows" >>"$log" || true
  if awk -F'\t' '$3 == "" { bad = 1 } END { exit(bad ? 1 : 0) }' "$work/doc.rows"; then :; else
    printf 'assumption table has an empty statement cell\n' >>"$log"
    failed=1
  fi
  awk -F'\t' '$4 != "unverified" { print "row status is not unverified: " $1 " status=" $4 }' "$work/doc.rows" >>"$log" || true
  if awk -F'\t' '$4 != "unverified" { bad = 1 } END { exit(bad ? 1 : 0) }' "$work/doc.rows"; then :; else
    printf 'assumption table has a non-unverified status\n' >>"$log"
    failed=1
  fi
  awk -F'\t' '{ print $1 " " $2 }' "$work/doc.rows" >"$work/doc.map"

  local expected_dir="$work/expected"
  mkdir -p "$expected_dir"
  write_expected_register_files "$expected_dir"
  parse_el_assumption_ids "$stripped" "$work/ctor.ids"
  parse_el_register_ids "$stripped" "$work/reg.ids"
  parse_el_class_map "$stripped" "$work/class.map"
  extract_register_block "$stripped" "$work/register.block"

  sort "$work/doc.ids" >"$work/doc.ids.sorted"
  sort "$work/ctor.ids" >"$work/ctor.ids.sorted"
  sort "$work/reg.ids" >"$work/reg.ids.sorted"
  sort "$expected_dir/expected.ids" >"$work/expected.ids.sorted"
  cmp -s "$work/doc.ids.sorted" "$work/ctor.ids.sorted" || {
    printf 'design table ids differ from parsed EventLoopAssumptionId constructors\n' >>"$log"
    failed=1
  }
  cmp -s "$work/doc.ids.sorted" "$work/reg.ids.sorted" || {
    printf 'design table ids differ from parsed seamAssumptionRegister ids\n' >>"$log"
    failed=1
  }
  cmp -s "$work/doc.ids.sorted" "$work/expected.ids.sorted" || {
    printf 'design table ids differ from expected twelve ids\n' >>"$log"
    failed=1
  }
  sort "$work/class.map" >"$work/class.map.sorted"
  sort "$expected_dir/expected.map" >"$work/expected.map.sorted"
  cmp -s "$work/class.map.sorted" "$work/expected.map.sorted" || {
    printf 'module seamAssumptionClass mapping differs from expected class map\n' >>"$log"
    failed=1
  }
  awk '
    NR == FNR { src[$1] = $2; next }
    {
      if (!($1 in src)) { print "doc id absent from source class map: " $1; bad = 1; next }
      if (src[$1] != $2) { print "doc class mismatch for " $1 ": doc=" $2 " source=" src[$1]; bad = 1 }
    }
    END { exit(bad ? 1 : 0) }
  ' "$work/class.map" "$work/doc.map" >>"$log" || {
    printf 'design table classes do not match parsed source class map\n' >>"$log"
    failed=1
  }
  class_counts_from_pairs "$work/class.map" space "$work/src.counts"
  class_counts_from_pairs "$work/doc.map" space "$work/doc.counts"
  [ "$(cat "$work/src.counts")" = "2/7/2/1" ] || {
    printf 'source class counts=%s expected 2/7/2/1\n' "$(cat "$work/src.counts")" >>"$log"
    failed=1
  }
  [ "$(cat "$work/doc.counts")" = "2/7/2/1" ] || {
    printf 'doc class counts=%s expected 2/7/2/1\n' "$(cat "$work/doc.counts")" >>"$log"
    failed=1
  }
  if grep -Eq 'verified[[:space:]]*:=[[:space:]]*true' "$work/register.block"; then
    printf 'source register marks an entry verified := true\n' >>"$log"
    failed=1
  fi
  grep -Eq 'verified[[:space:]]*:[[:space:]]*Bool[[:space:]]*:=[[:space:]]*false' "$stripped" || {
    printf 'source SeamAssumptionEntry does not default verified to false\n' >>"$log"
    failed=1
  }
  has_token "$work/sec5" "no_seam_assumption_discharged" || {
    printf 'assumption section lacks no_seam_assumption_discharged\n' >>"$log"
    failed=1
  }

  # Section-scoped content bindings.
  local phrase tok
  while IFS= read -r phrase; do
    grep -Fiq -- "$phrase" "$work/sec1.ci" || {
      printf 'scope section missing limit/scope phrase: %s\n' "$phrase" >>"$log"
      failed=1
    }
  done <<'PHRASES'
pure lean concrete state/transition model
twelve-entry named assumption register
not a proof of libuv
c/netuv.c
the lean wrappers
PHRASES
  local scope_bound='the module is a new public lean model surface under the existing leanin.model library glob, and no runtime behavior, public runtime api route, build target, lakefile rule, adapter implementation or shared contract file changes here.'
  el6_require_bound_sentence "$work/sec1.ci" "$scope_bound" "scope section" "$log" || failed=1
  for tok in LoopState LoopPhase loopInitial recordCallback drainCallback projectLoopState \
    projectLoopState_fields projectLoopState_handles_agree projectLoopState_requests_agree \
    projectLoopState_readiness_agree projectLoopState_timers_agree; do
    has_token "$work/sec2" "$tok" || { printf 'concrete-model section missing token: %s\n' "$tok" >>"$log"; failed=1; }
  done
  for tok in timerArm timerFire timerCancel readinessObserve readinessCancel wakeCrossThread wakeDrain closeHandle handleReuse; do
    has_token "$work/sec3" "$tok" || { printf 'lifecycle section missing token: %s\n' "$tok" >>"$log"; failed=1; }
  done
  for tok in 'capabilityKind?' 'opCapability?' mapped_capability_member; do
    has_token "$work/sec4" "$tok" || { printf 'mapping section missing token: %s\n' "$tok" >>"$log"; failed=1; }
  done
  grep -Fiq -- 'not re-modeled' "$work/sec4.ci" || { printf 'mapping section lacks listener/stream not-remodeled limit\n' >>"$log"; failed=1; }
  grep -Fiq -- 'listener' "$work/sec4.ci" || { printf 'mapping section lacks listener limit\n' >>"$log"; failed=1; }
  grep -Fiq -- 'stream' "$work/sec4.ci" || { printf 'mapping section lacks stream limit\n' >>"$log"; failed=1; }

  local kernel_tokens=(
    loopInvB_sound loop_initial_inv loop_step_inv loop_reachable_inv
    callback_record_only_under_lock callback_drain_requires_released_lock
    timer_arm_due_equation timer_fire_requires_armed_due_generation
    readiness_observe_non_consuming wake_cross_thread_coalesces
    close_handle_no_pending_when_closed mapped_capability_member
    projectLoopState_fields projectLoopStateNearMiss_rejected
    iteration_callback_reachable_witness
    callback_settlement_reachable_witness timer_arm_fire_cancel_rearm_reachable_witness
    readiness_observe_withdraw_reachable_witness wake_coalesce_drain_reachable_witness
    close_settlement_reuse_reachable_witness projection_reachable_witness
    leanCallbackUnderLockMutant_breaks doubleSettlementMutant_breaks
    silentDropCloseMutant_breaks uncoalescedWakeMutant_breaks
    consumingReadinessMutant_breaks consumingReadinessBefore
    timer_fire_stale_generation_refused timer_cancel_stale_refused
    timer_fire_before_due_refused close_handle_active_readiness_refused
    close_handle_closed_refused handle_reuse_invalidates_readiness
    drain_callback_stale_generation_refused
    drain_callback_duplicate_settlement_refused clock_advance_monotone
    clock_now_state_unchanged seamAssumptionRegister_nodup
    seamAssumptionRegister_complete seamAssumptionClass_counts
    no_seam_assumption_discharged seamAssumptionRegister_all_unverified
    seamAssumptionPremises_subset
  )
  for tok in "${kernel_tokens[@]}"; do
    has_token "$work/sec6" "$tok" || { printf 'kernel-checked section missing token: %s\n' "$tok" >>"$log"; failed=1; }
  done

  local el
  for el in 1 2 3 4 5 6 7 8; do
    grep -Fiq -- "tests/event-loop-seam-contract.sh el${el}" "$work/sec7.ci" || {
      printf 'focused-conformance section lacks EL%s command\n' "$el" >>"$log"
      failed=1
    }
  done
  grep -Fiq -- 'tests/event-loop-seam-contract.sh base' "$work/sec7.ci" || { printf 'focused-conformance section lacks base command\n' >>"$log"; failed=1; }
  grep -Fq -- "$base_commit" "$work/sec7" || { printf 'focused-conformance section lacks base revision\n' >>"$log"; failed=1; }
  while IFS= read -r phrase; do
    grep -Fiq -- "$phrase" "$work/sec7.ci" || {
      printf 'focused-conformance section missing phrase: %s\n' "$phrase" >>"$log"
      failed=1
    }
  done <<'PHRASES'
exit statuses are: 0 every relation holds
1 the selected scenario
2 a setup
3 base absence observation
mktemp -d
outside the repository
network service
live clock
PHRASES

  while IFS= read -r phrase; do
    grep -Fiq -- "$phrase" "$work/sec9.ci" || {
      printf 'what-is-not-claimed section missing phrase: %s\n' "$phrase" >>"$log"
      failed=1
    }
  done <<'PHRASES'
no libuv/os proof claim
no libuv, os, backend
c-source proof
lean/native abi
compiler/ffi
native refinement
weak-memory, linearizability, progress, liveness
timing proof
no seam assumption
obligation is marked discharged
performance
PHRASES
  local limits_bound='no public runtime api route, runtime behavior, executable, build target, lakefile rule or benchmark claim is added or changed; the module adds public lean model declarations (leanin.model.eventloopseam) under the existing library glob, not a runtime api route.'
  el6_require_bound_sentence "$work/sec9.ci" "$limits_bound" "limits section" "$log" || failed=1

  if grep -Eiq -- "$design_claim_pattern" "$work/sec1.ci"; then
    printf 'scope section contains a positive proof or discharge claim\n' >>"$log"
    failed=1
  fi
  if grep -Eiq -- "$design_claim_pattern" "$work/sec9.ci"; then
    printf 'limits section contains a positive proof or discharge claim\n' >>"$log"
    failed=1
  fi
  if el6_has_blanket_public_api_claim "$work/sec1.ci"; then
    printf 'scope section contains a blanket no-public-API claim\n' >>"$log"
    failed=1
  fi
  if el6_has_blanket_public_api_claim "$work/sec9.ci"; then
    printf 'limits section contains a blanket no-public-API claim\n' >>"$log"
    failed=1
  fi

  # Link resolution from the owning page directory docs/design/ within the repository root.
  local links="$work/links"
  extract_markdown_links "$design" "$links"
  resolve_links_from_dir "$links" "$root/docs/design" "$root" "$log" || failed=1
  local dest
  while IFS= read -r dest; do
    grep -Fxq -- "$dest" "$links" || {
      printf 'required link destination absent: %s\n' "$dest" >>"$log"
      failed=1
    }
  done <<'LINKS'
../../LeanIn/Model/EventLoopSeam.lean
../../leanin-core/LeanInCore/Model/RuntimeContract.lean
../../tests/event-loop-seam-contract.md
../../c/netuv.c
../../LeanIn/Runtime/Io.lean
13-runtime-contract.md
LINKS

  return "$failed"
}

run_el6() {
  local work="$tmp/el6"
  mkdir -p "$work" || setup_error "cannot create EL6 scratch directory"
  local log="$work/relations.log"
  local rc=0
  el6_detect "$design_rel" "$model_rel" "$repo_root" "$work/detect" "$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "design page section/assumption/link/limit relations failed" "$(cat "$log")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "EL6 design-page detector failed"
  fi

  # Positive control: unmodified copy accepted by the same detector.
  local copy="$work/copy-design.md"
  cp "$design_rel" "$copy" || setup_error "cannot copy design page for EL6 control"
  rc=0
  el6_detect "$copy" "$model_rel" "$repo_root" "$work/pos" "$work/pos.log" || rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "EL6 detector rejected an unmodified design-page copy" "$(cat "$work/pos.log")"

  # Negative near-miss controls.
  run_el6_negative() {
    local label="$1" mutated="$2"
    local logfile="$work/neg-$label.log"
    cmp -s "$design_rel" "$mutated" &&
      setup_error "EL6 negative control did not change the design copy: $label"
    local crc=0
    el6_detect "$mutated" "$model_rel" "$repo_root" "$work/neg-$label" "$logfile" || crc=$?
    [ "$crc" -eq 1 ] ||
      setup_error "EL6 detector did not reject near-miss control: $label (exit $crc)" \
        "$(cat "$logfile" 2>/dev/null || true)"
  }

  local mut
  # (a) removed assumption table row
  mut="$work/neg-row.md"
  awk '!/^\| `libuvAdapterObservedBehavior` /' "$design_rel" >"$mut"
  run_el6_negative "removed-row" "$mut"
  # (b) changed class in one row
  mut="$work/neg-class.md"
  perl -pe 'if (/^\| `loopOwnerSerialization` /) { s/`implementationDuty`/`platformGuarantee`/ }' "$design_rel" >"$mut"
  run_el6_negative "changed-class" "$mut"
  # (c) changed status unverified -> verified
  mut="$work/neg-status.md"
  perl -pe 'if (/^\| `wakeCoalescing` /) { s/`unverified`/`verified`/ }' "$design_rel" >"$mut"
  run_el6_negative "changed-status" "$mut"
  # (d) broken required relative link destination
  mut="$work/neg-link.md"
  perl -pe 's{\.\./\.\./c/netuv\.c}{../../c/netuv-missing.c}g' "$design_rel" >"$mut"
  run_el6_negative "broken-link" "$mut"
  # (e) required limit phrase removed/altered
  mut="$work/neg-limit.md"
  perl -pe 's/libuv\/OS proof claim/libuv\/OS proof statement/g; s/No libuv\/OS proof claim\./No libuv\/OS proof statement./g' "$design_rel" >"$mut"
  run_el6_negative "removed-limit-phrase" "$mut"
  # (f) positive claim inserted in the scope section
  mut="$work/neg-claim.md"
  perl -0777 -pe 's/(## Scope and boundary\n)/$1\nThis check shows libuv is proved.\n/' "$design_rel" >"$mut"
  run_el6_negative "positive-claim" "$mut"
  # (g) required theorem name removed from the kernel-checked section
  mut="$work/neg-theorem.md"
  perl -pe 's/wake_cross_thread_coalesces/wake_cross_thread_removed/g' "$design_rel" >"$mut"
  run_el6_negative "removed-theorem" "$mut"
  # (g2) concrete-model projection agreement name removed from its section
  mut="$work/neg-projection-name.md"
  perl -pe 's/projectLoopState_timers_agree/projectLoopState_timers_removed/g' "$design_rel" >"$mut"
  run_el6_negative "removed-projection-name" "$mut"
  # (h) blanket no-public-API claim inserted in the limits section
  mut="$work/neg-blanket-public-api.md"
  perl -0777 -pe 's/(## What is not claimed\n)/$1\n- **No public API change.** No public API is added or changed in this module.\n/' "$design_rel" >"$mut"
  run_el6_negative "blanket-public-api-claim" "$mut"
  # (i) scope model claim negated while preserving "public lean model" and
  # "no runtime behavior, public runtime API" tokens.
  mut="$work/neg-scope-model-negated.md"
  perl -0777 -pe 's/The module is a new public Lean model\s+surface/The module is not a new public Lean model surface/' "$design_rel" >"$mut"
  run_el6_negative "negated-scope-model-claim" "$mut"
  # (j) limits model declaration claim negated while preserving "public lean model" tokens.
  mut="$work/neg-limits-model-negated.md"
  perl -0777 -pe 's/the module adds public Lean model declarations/the module does not add public Lean model declarations/' "$design_rel" >"$mut"
  run_el6_negative "negated-limits-model-claim" "$mut"
  # (k) limits route claim changed from "not a runtime API route" to "a runtime API route".
  mut="$work/neg-limits-route-changed.md"
  perl -pe 's/not a runtime API route\./a runtime API route./' "$design_rel" >"$mut"
  run_el6_negative "changed-limits-route-claim" "$mut"
  # (l) limits no-public-route claim negated while preserving "public runtime API route" tokens.
  mut="$work/neg-limits-no-route.md"
  perl -pe 's/no public runtime API route, runtime behavior/public runtime API route, runtime behavior/' "$design_rel" >"$mut"
  run_el6_negative "negated-limits-public-route-claim" "$mut"

  emit_scenario_record "el6" "el6|sections=ok|assumptions_match=ok|links=ok|limits=ok|near_miss=rejected|done=1"
  printf 'event-loop-seam-contract: EL6 relations hold\n' >&2
}

# =====================================================================================================
# EL7 — bounded own-backend/replace decision note
# =====================================================================================================

el7_check_decision_recommendation() {
  # el7_check_recommendation <ci-normalized-section> <log> — 0 ok; 1 bad recommendation.
  local ci="$1" log="$2" failed=0
  grep -Fiq -- 'retain libuv as one adapter behind the backend-neutral capability seam; no own-backend replacement is required now' "$ci" || {
    printf 'decision section lacks the exact retain-libuv recommendation sentence\n' >>"$log"
    failed=1
  }
  grep -Fiq -- 'retain libuv as one adapter' "$ci" || { printf 'decision section lacks retain-libuv-as-one-adapter operand\n' >>"$log"; failed=1; }
  grep -Fiq -- 'behind the backend-neutral capability seam' "$ci" || { printf 'decision section lacks backend-neutral capability seam operand\n' >>"$log"; failed=1; }
  grep -Fiq -- 'no own-backend replacement is required now' "$ci" || { printf 'decision section lacks no-own-backend-replacement-now operand\n' >>"$log"; failed=1; }
  if perl -0777 -e '
    my $s = do { local $/; <STDIN> };
    exit($s =~ /(?<!no )own-backend replacement is required now|replace libuv now|replace libuv with an own backend now|implement an own backend now/i ? 0 : 1);
  ' <"$ci"; then
    printf 'decision section makes a positive replacement recommendation\n' >>"$log"
    failed=1
  fi
  return "$failed"
}

el7_check_anchors() {
  # el7_check_anchors <section> <root> <work> <log>
  local section="$1" root="$2" work="$3" log="$4"
  local failed=0
  mkdir -p "$work" || return 2
  # Parse all path:start-end citations in the section body.
  perl -ne 'while (m{([A-Za-z0-9_./-]+):([0-9]+)-([0-9]+)}g) { print "$1\t$2\t$3\n" }' "$section" >"$work/anchors"
  local path start end lines
  while IFS=$'\t' read -r path start end; do
    [ -n "$path" ] || continue
    [ -f "$root/$path" ] || { printf 'anchor path absent: %s\n' "$path" >>"$log"; failed=1; continue; }
    lines="$(wc -l <"$root/$path" | tr -d ' ')"
    if [ "$start" -gt "$end" ] || [ "$end" -gt "$lines" ] || [ "$start" -lt 1 ]; then
      printf 'anchor range out of bounds: %s:%s-%s (lines=%s)\n' "$path" "$start" "$end" "$lines" >>"$log"
      failed=1
    fi
  done <"$work/anchors"

  check_anchor_slice() {
    # check_anchor_slice <path> <start> <end> <out>
    local p="$1" s="$2" e="$3" out="$4"
    grep -Fq -- "${p}:${s}-${e}" "$section" || {
      printf 'required anchor citation absent: %s:%s-%s\n' "$p" "$s" "$e" >>"$log"
      return 1
    }
    sed -n "${s},${e}p" "$root/$p" >"$out"
    return 0
  }
  local slice="$work/slice"
  check_anchor_slice "c/netuv.c" 1 10 "$slice" || failed=1
  for phrase in libuv "epoll on Linux" "POSIX C" "Windows is unsupported"; do
    grep -Fiq -- "$phrase" "$slice" || { printf 'c/netuv.c:1-10 slice missing: %s\n' "$phrase" >>"$log"; failed=1; }
  done
  check_anchor_slice "c/netuv.c" 9 14 "$slice" || failed=1
  for phrase in "one iteration at a time" "libuv callback" "lean_apply_*" "never calls"; do
    if [ "$phrase" = "lean_apply_*" ]; then
      grep -Fq -- "$phrase" "$slice" || { printf 'c/netuv.c:9-14 slice missing: %s\n' "$phrase" >>"$log"; failed=1; }
    else
      grep -Fiq -- "$phrase" "$slice" || { printf 'c/netuv.c:9-14 slice missing: %s\n' "$phrase" >>"$log"; failed=1; }
    fi
  done
  check_anchor_slice "c/netuv.c" 92 94 "$slice" || failed=1
  for phrase in sub_lock uv_async_send np_uv_run_once uv_run; do
    grep -Fq -- "$phrase" "$slice" || { printf 'c/netuv.c:92-94 slice missing: %s\n' "$phrase" >>"$log"; failed=1; }
  done
  check_anchor_slice "c/netuv.c" 108 112 "$slice" || failed=1
  for phrase in on_close UV_ECANCELED before "close callback" "one loop iteration"; do
    if [ "$phrase" = "on_close" ] || [ "$phrase" = "UV_ECANCELED" ]; then
      grep -Fq -- "$phrase" "$slice" || { printf 'c/netuv.c:108-112 slice missing: %s\n' "$phrase" >>"$log"; failed=1; }
    else
      grep -Fiq -- "$phrase" "$slice" || { printf 'c/netuv.c:108-112 slice missing: %s\n' "$phrase" >>"$log"; failed=1; }
    fi
  done
  check_anchor_slice "LeanIn/Runtime/Io.lean" 27 34 "$slice" || failed=1
  for phrase in npUvEvents npUvTake "No libuv callback" CarrierLoop "carrier thread" "idle step" "frees it"; do
    if [ "$phrase" = "npUvEvents" ] || [ "$phrase" = "npUvTake" ] || [ "$phrase" = "CarrierLoop" ]; then
      grep -Fq -- "$phrase" "$slice" || { printf 'LeanIn/Runtime/Io.lean:27-34 slice missing: %s\n' "$phrase" >>"$log"; failed=1; }
    else
      grep -Fiq -- "$phrase" "$slice" || { printf 'LeanIn/Runtime/Io.lean:27-34 slice missing: %s\n' "$phrase" >>"$log"; failed=1; }
    fi
  done

  # Chapter 13 link with §8 and §10.
  grep -Fq -- '[Chapter 13](13-runtime-contract.md)' "$section" || {
    printf 'decision section lacks [Chapter 13](13-runtime-contract.md) link\n' >>"$log"
    failed=1
  }
  grep -Fq -- '§8' "$section" && grep -Fq -- '§10' "$section" || {
    printf 'decision section lacks §8 and §10 chapter references\n' >>"$log"
    failed=1
  }
  local chapter="$root/docs/design/13-runtime-contract.md"
  if [ ! -f "$chapter" ]; then
    printf 'chapter 13 target is absent\n' >>"$log"
    failed=1
  else
    section_body_exact "$chapter" "## 8. Backend-neutral event-loop/I/O capability seam" "$work/ch8" || : >"$work/ch8"
    section_body_exact "$chapter" "## 10. Non-goals and boundary" "$work/ch10" || : >"$work/ch10"
    norm_ci_plain "$work/ch8" "$work/ch8.ci"
    norm_ci_plain "$work/ch10" "$work/ch10.ci"
    grep -Fiq -- 'No adapter type appears in the seam' "$work/ch8.ci" || {
      printf 'chapter 13 §8 lacks No adapter type appears in the seam\n' >>"$log"
      failed=1
    }
    for phrase in 'Libuv is one adapter' 'No libuv replacement' 'Epoll/io_uring/kqueue' 'No obligation is marked discharged'; do
      grep -Fiq -- "$phrase" "$work/ch10.ci" || {
        printf 'chapter 13 §10 lacks: %s\n' "$phrase" >>"$log"
        failed=1
      }
    done
  fi
  return "$failed"
}

el7_check_triggers() {
  # el7_check_triggers <section> <workdir> <log>
  local section="$1" work="$2" log="$3"
  mkdir -p "$work" || return 2
  awk '
    /^Revisit triggers:/ { active = 1; next }
    active && !started && /^[[:space:]]*$/ { next }
    active && /^[0-9]+\. / {
      started = 1
      n++
      items[n] = $0
      next
    }
    active && started && /^[[:space:]]*$/ { exit }
    active && started { items[n] = items[n] " " $0 }
    END {
      for (i = 1; i <= n; i++) print items[i]
    }
  ' "$section" >"$work/triggers.txt"
  local count
  count="$(wc -l <"$work/triggers.txt" | tr -d ' ')"
  [ "$count" -eq 5 ] || {
    printf 'revisit trigger count=%s expected 5\n' "$count" >>"$log"
    return 1
  }
  local failed=0 idx=0 item ci_item
  while IFS= read -r item; do
    idx=$((idx + 1))
    ci_item="$(printf '%s' "$item" | sed 's/[*`]//g' | tr '[:upper:]' '[:lower:]' | tr -s ' ')"
    case "$idx" in
    1) printf '%s\n' "$ci_item" | grep -Fiq 'outside' && printf '%s\n' "$ci_item" | grep -Fiq 'assumptions' && printf '%s\n' "$ci_item" | grep -Fiq 'profile' || { printf 'trigger 1 does not bind behavior outside assumptions/profile\n' >>"$log"; failed=1; } ;;
    2) printf '%s\n' "$ci_item" | grep -Fiq 'platform' && printf '%s\n' "$ci_item" | grep -Fiq 'dependency' && printf '%s\n' "$ci_item" | grep -Fiq 'latency' && printf '%s\n' "$ci_item" | grep -Fiq 'libuv' || { printf 'trigger 2 does not bind platform/dependency/latency vs libuv adapter\n' >>"$log"; failed=1; } ;;
    3) printf '%s\n' "$ci_item" | grep -Fiq 'capability-seam feature' && printf '%s\n' "$ci_item" | grep -Fiq 'libuv cannot express' || { printf 'trigger 3 does not bind capability feature libuv cannot express\n' >>"$log"; failed=1; } ;;
    4) printf '%s\n' "$ci_item" | grep -Fiq 'unfixable' && printf '%s\n' "$ci_item" | grep -Fiq 'lifetime' && printf '%s\n' "$ci_item" | grep -Fiq 'security' || { printf 'trigger 4 does not bind unfixable lifetime/security defect\n' >>"$log"; failed=1; } ;;
    5) printf '%s\n' "$ci_item" | grep -Fiq 'backend' && printf '%s\n' "$ci_item" | grep -Fiq 'outside' && printf '%s\n' "$ci_item" | grep -Fiq 'supported scope' && printf '%s\n' "$ci_item" | grep -Fiq 'windows' || { printf 'trigger 5 does not bind required backend outside supported scope/Windows\n' >>"$log"; failed=1; } ;;
    esac
  done <"$work/triggers.txt"
  return "$failed"
}

el7_detect() {
  # el7_detect <design-file> <root> <workdir> <log> — 0 accept; 1 relation failure.
  local design="$1" root="$2" work="$3" log="$4"
  : >"$log"
  mkdir -p "$work" || return 2
  local failed=0
  [ -f "$design" ] || { printf 'design page is absent: %s\n' "$design" >>"$log"; return 1; }
  local section="$work/decision.md"
  section_body_exact "$design" "## Bounded own-backend/replace decision note" "$section" || {
    printf 'decision-note section is absent\n' >>"$log"
    return 1
  }
  norm_ci_plain "$section" "$work/decision.ci"

  el7_check_decision_recommendation "$work/decision.ci" "$log" || failed=1
  el7_check_anchors "$section" "$root" "$work/anchors" "$log" || failed=1
  el7_check_triggers "$section" "$work/triggers" "$log" || failed=1

  grep -Fiq -- 'no libuv/os proof claim' "$work/decision.ci" || {
    printf 'decision section lacks explicit no libuv/OS proof claim\n' >>"$log"
    failed=1
  }
  grep -Fiq -- 'no own-backend replacement' "$work/decision.ci" || {
    printf 'decision section lacks explicit no own-backend replacement limit\n' >>"$log"
    failed=1
  }
  if grep -Eiq -- "$design_claim_pattern" "$work/decision.ci"; then
    printf 'decision section contains a positive proof or discharge claim\n' >>"$log"
    failed=1
  fi
  return "$failed"
}

run_el7() {
  local work="$tmp/el7"
  mkdir -p "$work" || setup_error "cannot create EL7 scratch directory"
  local log="$work/relations.log"
  local rc=0
  el7_detect "$design_rel" "$repo_root" "$work/detect" "$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "decision-note recommendation/anchor/trigger/limit relations failed" "$(cat "$log")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "EL7 decision-note detector failed"
  fi

  # Positive control: unmodified copy accepted by same detector.
  local copy="$work/copy-design.md"
  cp "$design_rel" "$copy" || setup_error "cannot copy design page for EL7 control"
  rc=0
  el7_detect "$copy" "$repo_root" "$work/pos" "$work/pos.log" || rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "EL7 detector rejected an unmodified design-page copy" "$(cat "$work/pos.log")"

  run_el7_negative() {
    local label="$1" mutated="$2"
    local logfile="$work/neg-$label.log"
    cmp -s "$design_rel" "$mutated" &&
      setup_error "EL7 negative control did not change the design copy: $label"
    local crc=0
    el7_detect "$mutated" "$repo_root" "$work/neg-$label" "$logfile" || crc=$?
    [ "$crc" -eq 1 ] ||
      setup_error "EL7 detector did not reject near-miss control: $label (exit $crc)" \
        "$(cat "$logfile" 2>/dev/null || true)"
  }

  local mut
  # (a) positive replacement recommendation
  mut="$work/neg-replace.md"
  perl -0777 -pe 's/retain libuv as one adapter behind the backend-neutral capability seam; no\s+own-backend replacement is required now/replace libuv with an own backend now/s' "$design_rel" >"$mut"
  run_el7_negative "replace-recommendation" "$mut"
  # (b1) one revisit trigger removed
  mut="$work/neg-trigger.md"
  awk '!/^4\. The shim has an unfixable lifetime or security defect\.$/' "$design_rel" >"$mut"
  run_el7_negative "removed-trigger" "$mut"
  # (b2) limit sentence removed
  mut="$work/neg-limit.md"
  perl -0777 -pe 's/This bounded decision makes no libuv\/OS proof claim and no own-backend replacement now\.//s' "$design_rel" >"$mut"
  run_el7_negative "removed-limit-sentence" "$mut"
  # (c) anchor range changed to content-mismatched range
  mut="$work/neg-anchor-content.md"
  perl -pe 's/c\/netuv\.c:92-94/c\/netuv.c:1-2/g' "$design_rel" >"$mut"
  run_el7_negative "anchor-content-mismatch" "$mut"
  # (c2) anchor range out of bounds
  mut="$work/neg-anchor-range.md"
  perl -pe 's/c\/netuv\.c:92-94/c\/netuv.c:92-99999/g' "$design_rel" >"$mut"
  run_el7_negative "anchor-out-of-range" "$mut"
  # (d) positive "proves libuv" claim inserted
  mut="$work/neg-claim.md"
  perl -0777 -pe 's/(## Bounded own-backend\/replace decision note\n)/$1\nThis decision proves libuv.\n/' "$design_rel" >"$mut"
  run_el7_negative "positive-proof-claim" "$mut"
  # (d2) "no libuv/OS proof" limit altered
  mut="$work/neg-limit-altered.md"
  perl -pe 's/makes no libuv\/OS proof claim/makes a libuv\/OS proof claim/g' "$design_rel" >"$mut"
  run_el7_negative "altered-limit-claim" "$mut"

  emit_scenario_record "el7" "el7|decision=retain_adapter|triggers=ok|anchors=ok|limits=ok|near_miss=rejected|done=1"
  printf 'event-loop-seam-contract: EL7 relations hold\n' >&2
}

# =====================================================================================================
# EL8 — package consistency, baseline preservation and owned-path boundary
# =====================================================================================================

hash_of_file() {
  sha256sum "$1" | awk '{ print $1 }'
}

hash_equal() {
  # hash_equal <hash-a> <hash-b> — 0 equal, 1 different.
  [ "$1" = "$2" ]
}

is_allowed_path() {
  # is_allowed_path <path> — 0 when path is one of the sixteen owned paths or the merged collector allowlist.
  local p="$1" o
  for o in "${owned_paths[@]}"; do
    [ "$p" = "$o" ] && return 0
  done
  for o in "${merged_collector_paths[@]}"; do
    [ "$p" = "$o" ] && return 0
  done
  return 1
}

foreign_paths_filter() {
  # foreign_paths_filter <in-list> <out-list> — retain paths outside the owned and merged collector paths.
  local in="$1" out="$2" p
  : >"$out"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if ! is_allowed_path "$p"; then
      printf '%s\n' "$p" >>"$out"
    fi
  done <"$in"
}

run_el8() {
  local work="$tmp/el8"
  mkdir -p "$work" || setup_error "cannot create EL8 scratch directory"
  command -v git >/dev/null 2>&1 || setup_error "git is unavailable"
  command -v sha256sum >/dev/null 2>&1 || setup_error "sha256sum is unavailable"
  local log="$work/relations.log"
  : >"$log"
  local failed=0 p

  # All four package paths present.
  for p in "$model_rel" "$design_rel" "$contract_md_rel" "$contract_sh_rel"; do
    if [ ! -f "$p" ]; then
      printf 'owned package path absent: %s\n' "$p" >>"$log"
      failed=1
    fi
  done
  if [ "$failed" -ne 0 ]; then
    assertion_failed "owned package paths are incomplete" "$(cat "$log")"
  fi

  # Contract page selector headings and fixture selector dispatch must agree exactly.
  grep -E '^## (EL[1-8]|base)([[:space:]]|$)' "$contract_md_rel" |
    sed -E 's/^## (EL[1-8]|base).*/\1/' | sort -u >"$work/contract.selectors"
  awk '
    /^case "\$scenario" in$/ { inb = 1; next }
    inb && /^esac$/ { exit }
    inb { print }
  ' "$contract_sh_rel" >"$work/case.block"
  perl -ne '
    if (/^(\s*)([^)]*)\)\s*/) {
      my $pat = $2;
      $pat =~ s/^\s+|\s+$//g;
      next if $pat eq "*" || $pat eq "";
      for my $tok (split /\|/, $pat) {
        $tok =~ s/^\s+|\s+$//g;
        print "$tok\n" if length($tok) && $tok ne "*";
      }
    }
  ' "$work/case.block" | sort -u >"$work/fixture.selectors"
  printf '%s\n' EL1 EL2 EL3 EL4 EL5 EL6 EL7 EL8 base | sort -u >"$work/expected.selectors"
  cmp -s "$work/contract.selectors" "$work/expected.selectors" || {
    printf 'contract page scenario selector headings differ from EL1-EL8/base\n' >>"$log"
    diff -u "$work/expected.selectors" "$work/contract.selectors" >>"$log" || true
    failed=1
  }
  cmp -s "$work/fixture.selectors" "$work/expected.selectors" || {
    printf 'fixture dispatch selector set differs from EL1-EL8/base\n' >>"$log"
    diff -u "$work/expected.selectors" "$work/fixture.selectors" >>"$log" || true
    failed=1
  }

  # Contract page names adjacent fixture path and required links resolve.
  grep -Fq -- 'tests/event-loop-seam-contract.sh' "$contract_md_rel" || {
    printf 'contract page does not name the adjacent fixture path\n' >>"$log"
    failed=1
  }
  local links="$work/contract.links"
  extract_markdown_links "$contract_md_rel" "$links"
  resolve_links_from_dir "$links" "$repo_root/tests" "$repo_root" "$log" || failed=1
  local resolved
  resolved="$(realpath -m "$repo_root/tests/../docs/design/20-event-loop-seam.md")"
  if [ ! -f "$resolved" ]; then
    printf 'contract page design link does not resolve\n' >>"$log"
    failed=1
  fi
  resolved="$(realpath -m "$repo_root/tests/../LeanIn/Model/EventLoopSeam.lean")"
  if [ ! -f "$resolved" ]; then
    printf 'contract page model link does not resolve\n' >>"$log"
    failed=1
  fi
  grep -Fq -- '](../docs/design/20-event-loop-seam.md)' "$contract_md_rel" || {
    printf 'contract page lacks ../docs/design/20-event-loop-seam.md link\n' >>"$log"
    failed=1
  }
  grep -Fq -- '](../LeanIn/Model/EventLoopSeam.lean)' "$contract_md_rel" || {
    printf 'contract page lacks ../LeanIn/Model/EventLoopSeam.lean link\n' >>"$log"
    failed=1
  }
  # Design page contract link resolves.
  local design_links="$work/design.links"
  extract_markdown_links "$design_rel" "$design_links"
  grep -Fxq -- '../../tests/event-loop-seam-contract.md' "$design_links" || {
    printf 'design page lacks contract-page link\n' >>"$log"
    failed=1
  }
  resolved="$(realpath -m "$repo_root/docs/design/../../tests/event-loop-seam-contract.md")"
  [ -f "$resolved" ] || {
    printf 'design page contract link does not resolve\n' >>"$log"
    failed=1
  }
  # Module namespace/import declaration.
  grep -Fxq -- 'namespace LeanIn.Model.EventLoopSeam' "$model_rel" || {
    printf 'model module lacks namespace LeanIn.Model.EventLoopSeam\n' >>"$log"
    failed=1
  }
  grep -Fxq -- 'public import LeanInCore.Model.RuntimeContract' "$model_rel" || {
    printf 'model module lacks public import LeanInCore.Model.RuntimeContract\n' >>"$log"
    failed=1
  }

  # Baseline hashes against the merged 0.28 collector baseline.
  local rt_rel="leanin-core/LeanInCore/Model/RuntimeContract.lean"
  local d13_rel="docs/design/13-runtime-contract.md"
  local rt_work rt_base d13_work d13_base
  rt_base="c149e88ced86aa7b2b095c30f7862c426cb63cffc27fd15816e926a36a5662e6"
  # docs/design/13-runtime-contract.md is re-pinned after the P329 opt-in metered task-lifecycle counters documentation update (following the P323 minimal asynchronous filesystem namespace documentation update, the P322 minimal asynchronous filesystem bridge, combined 0.32.0 S316 submitted cancel/drain, issue #317 owner-lane readiness, P302 bounded client-Pinned fast-path and issue #311 cooperative blocking cancellation token documentation updates); hash comparator controls are unchanged.
  d13_base="ec9cc15ca3e13ce3c2a4a3d6df361f1e9e456ff452bba2d2e01fc2a60a4de7e8"
  rt_work="$(hash_of_file "$rt_rel")"
  d13_work="$(hash_of_file "$d13_rel")"
  printf 'event-loop-seam-contract: EL8 diagnostic baselineRuntimeContractHash=%s expected=%s\n' "$rt_work" "$rt_base" >&2
  printf 'event-loop-seam-contract: EL8 diagnostic baselineDesign13Hash=%s expected=%s\n' "$d13_work" "$d13_base" >&2
  hash_equal "$rt_work" "$rt_base" || {
    printf '%s differs from merged collector baseline\n' "$rt_rel" >>"$log"
    failed=1
  }
  hash_equal "$d13_work" "$d13_base" || {
    printf '%s differs from merged collector baseline\n' "$d13_rel" >>"$log"
    failed=1
  }

  # Changed-path set outside the owned paths and merged collector allowlist.
  {
    git diff --name-only "$base_commit" --
    git ls-files --others --exclude-standard
  } | sort -u >"$work/changed.paths"
  foreign_paths_filter "$work/changed.paths" "$work/foreign.paths"
  if [ -s "$work/foreign.paths" ]; then
    printf 'changed paths outside owned paths:\n' >>"$log"
    sed 's/^/  /' "$work/foreign.paths" >>"$log"
    failed=1
  fi
  if [ "$failed" -ne 0 ]; then
    assertion_failed "package consistency, baseline preservation or owned-path boundary failed" "$(cat "$log")"
  fi

  # Same-run controls for the hash comparator and path filter.
  cp "$rt_rel" "$work/rt.unmodified" || setup_error "cannot copy baseline for EL8 positive control"
  local work_hash copy_hash
  work_hash="$(hash_of_file "$rt_rel")"
  copy_hash="$(hash_of_file "$work/rt.unmodified")"
  hash_equal "$work_hash" "$copy_hash" ||
    setup_error "EL8 hash comparator rejected an unmodified baseline copy"
  cp "$rt_rel" "$work/rt.appended" || setup_error "cannot copy baseline for EL8 negative control"
  printf 'x' >>"$work/rt.appended"
  copy_hash="$(hash_of_file "$work/rt.appended")"
  if hash_equal "$work_hash" "$copy_hash"; then
    setup_error "EL8 hash comparator accepted a baseline copy with one byte appended"
  fi
  printf '%s\n' "${owned_paths[@]}" >"$work/owned.paths"
  foreign_paths_filter "$work/owned.paths" "$work/owned.filtered"
  [ ! -s "$work/owned.filtered" ] ||
    setup_error "EL8 foreign-path filter rejected an owned path"
  local foreign_rel="LeanIn/Runtime/ForeignPathControl.lean"
  printf '%s\n' "$foreign_rel" >>"$work/owned.paths"
  foreign_paths_filter "$work/owned.paths" "$work/owned.filtered"
  [ "$(cat "$work/owned.filtered" 2>/dev/null || true)" = "$foreign_rel" ] ||
    setup_error "EL8 foreign-path filter did not reject $foreign_rel as foreign"

  emit_scenario_record "el8" "el8|package=ok|baseline_preserved=ok|foreign_changes=0|done=1"
  printf 'event-loop-seam-contract: EL8 relations hold\n' >&2
}

# =====================================================================================================
# base — absence observation on an isolated base archive with three named roles
# =====================================================================================================

file_present() {
  [ -e "$1" ] && printf '1' || printf '0'
}

scoped_literal_count() {
  local root="$1" literal="$2"
  grep -rIF -- "$literal" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null | wc -l | tr -d ' '
}

scoped_multi_count() {
  # scoped_multi_count <root> <literal>... — sum of scoped literal matches.
  local root="$1"
  shift
  local total=0 lit n
  for lit in "$@"; do
    n="$(scoped_literal_count "$root" "$lit")"
    total=$((total + n))
  done
  printf '%s' "$total"
}

path_type_listing() {
  # path_type_listing <dir> <out> — sorted `type<TAB>relative-path` entries below the directory.
  local dir="$1" out="$2"
  (cd "$dir" && find . -mindepth 1 -printf '%y\t%P\n' | LC_ALL=C sort) >"$out" || return 1
}

concrete_surface_absent() {
  # concrete_surface_absent <root> — sets four concrete-surface match counters; returns 0 when
  # every counter is zero (the concrete event-loop seam surface is absent), 1 otherwise.
  local r="$1"
  local model_present design_present contract_md_present contract_sh_present title_matches
  model_present="$(file_present "$r/$model_rel")"
  design_present="$(file_present "$r/$design_rel")"
  contract_md_present="$(file_present "$r/$contract_md_rel")"
  contract_sh_present="$(file_present "$r/$contract_sh_rel")"
  title_matches="$(scoped_literal_count "$r" 'Event-loop capability seam: mechanized assumptions and conformance')"
  cs_concrete_loop_model_matches="$(scoped_multi_count "$r" 'LeanIn.Model.EventLoopSeam' 'LoopPhase' 'LoopStep' 'LoopReachable' 'LoopInv' 'projectLoopState' 'opCapability?')"
  cs_assumption_register_matches="$(scoped_multi_count "$r" 'EventLoopAssumptionId' 'SeamAssumptionClass' 'seamAssumptionRegister')"
  cs_design_page_matches=$((design_present + title_matches + $(scoped_literal_count "$r" '20-event-loop-seam.md')))
  cs_contract_fixture_matches=$((contract_md_present + contract_sh_present + $(scoped_literal_count "$r" 'event-loop-seam-contract.md') + $(scoped_literal_count "$r" 'event-loop-seam-contract.sh')))
  [ "$cs_concrete_loop_model_matches" -eq 0 ] &&
    [ "$cs_assumption_register_matches" -eq 0 ] &&
    [ "$cs_design_page_matches" -eq 0 ] &&
    [ "$cs_contract_fixture_matches" -eq 0 ]
}

verify_base_root() {
  # verify_base_root <candidate> <reference> <workdir> — 0 identical; 1 with the differing path on stdout.
  local cand="$1" ref="$2" work="$3"
  mkdir -p "$work" || return 1
  local cand_list="$work/candidate.types" ref_list="$work/reference.types"
  path_type_listing "$cand" "$cand_list" || {
    printf 'cannot list candidate paths\n'
    return 1
  }
  path_type_listing "$ref" "$ref_list" || {
    printf 'cannot list reference paths\n'
    return 1
  }
  if ! cmp -s "$cand_list" "$ref_list"; then
    local bad
    bad="$({ comm -23 "$cand_list" "$ref_list"; comm -13 "$cand_list" "$ref_list"; } |
      head -n 1 | cut -f2-)"
    printf 'path/type set differs at: %s\n' "${bad:-<unlisted>}"
    return 1
  fi
  local typ rel tgt_c tgt_r
  while IFS=$'\t' read -r typ rel; do
    case "$typ" in
    f)
      if ! cmp -s "$cand/$rel" "$ref/$rel"; then
        printf 'regular file bytes differ at: %s\n' "$rel"
        return 1
      fi
      ;;
    l)
      tgt_c="$(readlink -- "$cand/$rel")"
      tgt_r="$(readlink -- "$ref/$rel")"
      if [ "$tgt_c" != "$tgt_r" ]; then
        printf 'symlink target differs at: %s\n' "$rel"
        return 1
      fi
      ;;
    d) ;;
    *)
      printf 'unsupported path type %s at: %s\n' "$typ" "$rel"
      return 1
      ;;
    esac
  done <"$ref_list"
  return 0
}

run_base() {
  command -v git >/dev/null 2>&1 ||
    setup_error "git is unavailable; base mode requires git and tar for the pinned reference extraction"
  command -v tar >/dev/null 2>&1 ||
    setup_error "tar is unavailable; base mode requires git and tar for the pinned reference extraction"

  local root
  if [ -z "$base_root" ]; then
    root="$tmp/base-archive"
    mkdir -p "$root" || setup_error "cannot create the isolated base archive directory"
    if ! git archive "$base_commit" 2>"$tmp/base-archive.err" | tar -x -C "$root"; then
      setup_error "could not extract the isolated base archive for $base_commit" "$(cat "$tmp/base-archive.err")"
    fi
  else
    root="$base_root"
    case "$root" in
    /*) ;;
    *) setup_error "--base-root must be an absolute path: $root" ;;
    esac
    [ -d "$root" ] || setup_error "base archive directory is missing: $root"
  fi
  root="$(cd "$root" && pwd -P)" || setup_error "cannot resolve the base archive directory"
  case "$root" in
  "$repo_real" | "$repo_real"/*) setup_error "base archive directory lies inside the repository: $root" ;;
  esac

  # Fresh isolated reference extraction of the pinned base commit for root verification.
  local reference="$tmp/base-reference"
  mkdir -p "$reference" || setup_error "cannot create the isolated reference archive directory"
  if ! git archive "$base_commit" 2>"$tmp/base-reference.err" | tar -x -C "$reference"; then
    setup_error "could not extract the pinned reference archive for $base_commit" "$(cat "$tmp/base-reference.err")"
  fi
  reference="$(cd "$reference" && pwd -P)" || setup_error "cannot resolve the reference archive directory"

  local root_diff
  if ! root_diff="$(verify_base_root "$root" "$reference" "$tmp/verify-root")"; then
    setup_error "base root differs from the pinned archive of $base_commit: $root" "$root_diff"
  fi

  # Same-invocation controls for the base-root verification predicate.
  local clean="$tmp/root-control-clean"
  cp -a "$reference" "$clean" || setup_error "cannot copy reference archive for base-root clean control"
  if ! verify_base_root "$clean" "$reference" "$tmp/verify-clean" >"$tmp/verify-clean.log" 2>&1; then
    setup_error "base-root verification control rejected a clean archive copy" "$(cat "$tmp/verify-clean.log")"
  fi

  local mutated="$tmp/root-control-mutated-readme"
  cp -a "$reference" "$mutated" || setup_error "cannot copy reference archive for base-root mutated control"
  [ -f "$mutated/README.md" ] || setup_error "base reference archive lacks README.md for the mutated control"
  printf 'x' >>"$mutated/README.md" || setup_error "cannot mutate README.md control copy"
  if verify_base_root "$mutated" "$reference" "$tmp/verify-mutated" >"$tmp/verify-mutated.log" 2>&1; then
    setup_error "base-root verification control accepted a copy with mutated README.md"
  fi

  local added="$tmp/root-control-added"
  cp -a "$reference" "$added" || setup_error "cannot copy reference archive for base-root added-file control"
  printf 'x\n' >"$added/added-control-file.txt" || setup_error "cannot create added-file control copy"
  if verify_base_root "$added" "$reference" "$tmp/verify-added" >"$tmp/verify-added.log" 2>&1; then
    setup_error "base-root verification control accepted a copy with an added file"
  fi

  [ -d "$root/docs" ] || setup_error "base archive has no docs directory: $root"
  [ -d "$root/LeanIn" ] || setup_error "base archive has no LeanIn directory: $root"
  [ -d "$root/c" ] || setup_error "base archive has no c directory: $root"
  [ -d "$root/tests" ] || setup_error "base archive has no tests directory: $root"
  [ -f "$root/lakefile.lean" ] || setup_error "base archive has no lakefile.lean: $root"

  # Role 1: absence-evidence.
  local model_present design_present contract_md_present contract_sh_present
  model_present="$(file_present "$root/$model_rel")"
  design_present="$(file_present "$root/$design_rel")"
  contract_md_present="$(file_present "$root/$contract_md_rel")"
  contract_sh_present="$(file_present "$root/$contract_sh_rel")"
  [ "$model_present" -eq 0 ] || setup_error "base archive contains $model_rel; it is not the absent base"
  [ "$design_present" -eq 0 ] || setup_error "base archive contains $design_rel; it is not the absent base"
  [ "$contract_md_present" -eq 0 ] || setup_error "base archive contains $contract_md_rel; it is not the absent base"
  [ "$contract_sh_present" -eq 0 ] || setup_error "base archive contains $contract_sh_rel; it is not the absent base"

  local title_matches namespace_matches assumption_id_matches seam_class_matches
  local register_matches loop_phase_matches loop_step_matches loop_reachable_matches
  local loop_inv_matches projection_matches capability_op_matches source_path_matches
  title_matches="$(scoped_literal_count "$root" 'Event-loop capability seam: mechanized assumptions and conformance')"
  namespace_matches="$(scoped_literal_count "$root" 'LeanIn.Model.EventLoopSeam')"
  assumption_id_matches="$(scoped_literal_count "$root" 'EventLoopAssumptionId')"
  seam_class_matches="$(scoped_literal_count "$root" 'SeamAssumptionClass')"
  register_matches="$(scoped_literal_count "$root" 'seamAssumptionRegister')"
  loop_phase_matches="$(scoped_literal_count "$root" 'LoopPhase')"
  loop_step_matches="$(scoped_literal_count "$root" 'LoopStep')"
  loop_reachable_matches="$(scoped_literal_count "$root" 'LoopReachable')"
  loop_inv_matches="$(scoped_literal_count "$root" 'LoopInv')"
  projection_matches="$(scoped_literal_count "$root" 'projectLoopState')"
  capability_op_matches="$(scoped_literal_count "$root" 'opCapability?')"
  source_path_matches="$(scoped_multi_count "$root" 'event-loop-seam-contract.md' 'event-loop-seam-contract.sh' '20-event-loop-seam.md')"

  local roadmap_owned_path_matches=0 line
  while IFS= read -r line; do
    case "$line" in
    *"LeanIn/Model/EventLoopSeam.lean"* | *"tests/event-loop-seam-contract.md"* | *"tests/event-loop-seam-contract.sh"* | *"docs/design/20-event-loop-seam.md"*)
      roadmap_owned_path_matches=$((roadmap_owned_path_matches + 1))
      ;;
    esac
  done <"$root/ROADMAP.md"
  local roadmap_id_matches=0 rid
  for rid in 'Event-loop capability seam: mechanized assumptions and conformance' 'LeanIn.Model.EventLoopSeam' 'EventLoopAssumptionId' 'SeamAssumptionClass' 'seamAssumptionRegister' 'LoopPhase' 'LoopStep' 'LoopReachable' 'LoopInv' 'projectLoopState' 'opCapability?'; do
    local rn
    rn="$(grep -rIF -- "$rid" "$root/ROADMAP.md" 2>/dev/null | wc -l | tr -d ' ')"
    roadmap_id_matches=$((roadmap_id_matches + rn))
  done

  local pair
  for pair in \
    "modelPresent=$model_present" "designPresent=$design_present" \
    "contractMdPresent=$contract_md_present" "contractShPresent=$contract_sh_present" \
    "titleMatches=$title_matches" "namespaceMatches=$namespace_matches" \
    "assumptionIdMatches=$assumption_id_matches" "seamClassMatches=$seam_class_matches" \
    "registerMatches=$register_matches" "loopPhaseMatches=$loop_phase_matches" \
    "loopStepMatches=$loop_step_matches" "loopReachableMatches=$loop_reachable_matches" \
    "loopInvMatches=$loop_inv_matches" "projectionMatches=$projection_matches" \
    "capabilityOpMatches=$capability_op_matches" "sourcePathMatches=$source_path_matches"; do
    if [ "${pair#*=}" -ne 0 ]; then
      setup_error "base absence detector did not find zero: ${pair} ($root)"
    fi
  done
  [ "$roadmap_owned_path_matches" -eq 4 ] ||
    setup_error "base ROADMAP.md owned path metadata lines=$roadmap_owned_path_matches expected 4"
  [ "$roadmap_id_matches" -eq 0 ] ||
    setup_error "base ROADMAP.md metadata exposes an event-loop identifier or heading (matches=$roadmap_id_matches)"

  # Role 2: detector-validity-control.
  local runtime_contract_present design13_present baseline_test_md_present
  local baseline_test_sh_present netuv_present runtime_io_present
  runtime_contract_present="$(file_present "$root/LeanIn/Model/RuntimeContract.lean")"
  design13_present="$(file_present "$root/docs/design/13-runtime-contract.md")"
  baseline_test_md_present="$(file_present "$root/tests/lower-layer-contract.md")"
  baseline_test_sh_present="$(file_present "$root/tests/lower-layer-contract.sh")"
  netuv_present="$(file_present "$root/c/netuv.c")"
  runtime_io_present="$(file_present "$root/LeanIn/Runtime/Io.lean")"
  [ "$runtime_contract_present" -eq 1 ] || setup_error "base detector-validity control lacks LeanIn/Model/RuntimeContract.lean"
  [ "$design13_present" -eq 1 ] || setup_error "base detector-validity control lacks docs/design/13-runtime-contract.md"
  [ "$baseline_test_md_present" -eq 1 ] || setup_error "base detector-validity control lacks tests/lower-layer-contract.md"
  [ "$baseline_test_sh_present" -eq 1 ] || setup_error "base detector-validity control lacks tests/lower-layer-contract.sh"
  [ "$netuv_present" -eq 1 ] || setup_error "base detector-validity control lacks c/netuv.c"
  [ "$runtime_io_present" -eq 1 ] || setup_error "base detector-validity control lacks LeanIn/Runtime/Io.lean"

  local section8_heading_matches section10_heading_matches
  section8_heading_matches="$(grep -Fxc -- '## 8. Backend-neutral event-loop/I/O capability seam' "$root/docs/design/13-runtime-contract.md" || true)"
  section10_heading_matches="$(grep -Fxc -- '## 10. Non-goals and boundary' "$root/docs/design/13-runtime-contract.md" || true)"
  [ "$section8_heading_matches" -eq 1 ] || setup_error "base section 8 heading matches=$section8_heading_matches expected 1"
  [ "$section10_heading_matches" -eq 1 ] || setup_error "base section 10 heading matches=$section10_heading_matches expected 1"

  local runtime_contract_ns_matches capability_seam_matches io_seam_state_matches
  local reference_seam_lawful_matches capability_register_matches
  runtime_contract_ns_matches="$(grep -Fc -- 'LeanIn.Model.RuntimeContract' "$root/LeanIn/Model/RuntimeContract.lean" || true)"
  capability_seam_matches="$(grep -Fc -- 'CapabilitySeam' "$root/LeanIn/Model/RuntimeContract.lean" || true)"
  io_seam_state_matches="$(grep -Fc -- 'IoSeamState' "$root/LeanIn/Model/RuntimeContract.lean" || true)"
  reference_seam_lawful_matches="$(grep -Fc -- 'referenceSeam_lawful' "$root/LeanIn/Model/RuntimeContract.lean" || true)"
  capability_register_matches="$(grep -Fc -- 'capabilityRegister' "$root/LeanIn/Model/RuntimeContract.lean" || true)"
  local netuv_uv_async_send_matches netuv_uv_loop_t_matches
  netuv_uv_async_send_matches="$(grep -Fc -- 'uv_async_send' "$root/c/netuv.c" || true)"
  netuv_uv_loop_t_matches="$(grep -Fc -- 'uv_loop_t' "$root/c/netuv.c" || true)"
  local runtime_io_carrier_loop_matches runtime_io_np_uv_events_matches
  runtime_io_carrier_loop_matches="$(grep -Fc -- 'CarrierLoop' "$root/LeanIn/Runtime/Io.lean" || true)"
  runtime_io_np_uv_events_matches="$(grep -Fc -- 'npUvEvents' "$root/LeanIn/Runtime/Io.lean" || true)"
  [ "$runtime_contract_ns_matches" -gt 0 ] || setup_error "base detector control did not resolve LeanIn.Model.RuntimeContract"
  [ "$capability_seam_matches" -gt 0 ] || setup_error "base detector control did not resolve CapabilitySeam"
  [ "$io_seam_state_matches" -gt 0 ] || setup_error "base detector control did not resolve IoSeamState"
  [ "$reference_seam_lawful_matches" -gt 0 ] || setup_error "base detector control did not resolve referenceSeam_lawful"
  [ "$capability_register_matches" -gt 0 ] || setup_error "base detector control did not resolve capabilityRegister"
  [ "$netuv_uv_async_send_matches" -gt 0 ] || setup_error "base detector control did not resolve uv_async_send in c/netuv.c"
  [ "$netuv_uv_loop_t_matches" -gt 0 ] || setup_error "base detector control did not resolve uv_loop_t in c/netuv.c"
  [ "$runtime_io_carrier_loop_matches" -gt 0 ] || setup_error "base detector control did not resolve CarrierLoop in LeanIn/Runtime/Io.lean"
  [ "$runtime_io_np_uv_events_matches" -gt 0 ] || setup_error "base detector control did not resolve npUvEvents in LeanIn/Runtime/Io.lean"

  # Role 3: equivalent-exposure.
  local capability_seam_present io_seam_state_present capability_register_present
  local shared_assumption_register_present shared_assumption_id_present shared_assumption_id_matches
  capability_seam_present=$([ "$capability_seam_matches" -gt 0 ] && printf '1' || printf '0')
  io_seam_state_present=$([ "$io_seam_state_matches" -gt 0 ] && printf '1' || printf '0')
  capability_register_present=$([ "$capability_register_matches" -gt 0 ] && printf '1' || printf '0')
  shared_assumption_register_present="$(grep -Fc -- 'assumptionRegister' "$root/LeanIn/Model/RuntimeContract.lean" || true)"
  shared_assumption_id_matches="$(grep -Fc -- 'AssumptionId' "$root/LeanIn/Model/RuntimeContract.lean" || true)"
  shared_assumption_register_present=$([ "$shared_assumption_register_present" -gt 0 ] && printf '1' || printf '0')
  shared_assumption_id_present=$([ "$shared_assumption_id_matches" -gt 0 ] && printf '1' || printf '0')
  local netuv_loop_present runtime_io_loop_present
  netuv_loop_present=$([ "$netuv_present" -eq 1 ] && [ "$netuv_uv_loop_t_matches" -gt 0 ] && [ "$netuv_uv_async_send_matches" -gt 0 ] && printf '1' || printf '0')
  runtime_io_loop_present=$([ "$runtime_io_present" -eq 1 ] && [ "$runtime_io_carrier_loop_matches" -gt 0 ] && [ "$runtime_io_np_uv_events_matches" -gt 0 ] && printf '1' || printf '0')

  # Pre-existing abstract seam overlap in base RuntimeContract.lean.
  local runtime_contract_file="$root/LeanIn/Model/RuntimeContract.lean"
  local io_seam_step_matches io_seam_reachable_inv_matches
  local io_seam_readiness_witness_matches io_seam_readiness_non_consuming_matches
  local io_seam_timer_witness_matches io_seam_timer_rearm_witness_matches
  local io_seam_wake_witness_matches io_seam_handle_reuse_witness_matches
  local io_seam_reuse_invalidates_readiness_matches io_seam_closing_refusal_matches
  local io_seam_closed_pending_matches
  io_seam_step_matches="$(grep -Fc -- 'IoSeamStep' "$runtime_contract_file" || true)"
  io_seam_reachable_inv_matches="$(grep -Fc -- 'ioSeam_reachable_inv' "$runtime_contract_file" || true)"
  io_seam_readiness_witness_matches="$(grep -Fc -- 'io_readiness_interest_witness' "$runtime_contract_file" || true)"
  io_seam_readiness_non_consuming_matches="$(grep -Fc -- 'io_readiness_observation_non_consuming' "$runtime_contract_file" || true)"
  io_seam_timer_witness_matches="$(grep -Fc -- 'io_timer_stale_generation_witness' "$runtime_contract_file" || true)"
  io_seam_timer_rearm_witness_matches="$(grep -Fc -- 'io_timer_rearm_new_generation_witness' "$runtime_contract_file" || true)"
  io_seam_wake_witness_matches="$(grep -Fc -- 'io_loop_wake_coalesced_witness' "$runtime_contract_file" || true)"
  io_seam_handle_reuse_witness_matches="$(grep -Fc -- 'io_handle_reuse_generation_witness' "$runtime_contract_file" || true)"
  io_seam_reuse_invalidates_readiness_matches="$(grep -Fc -- 'io_reuse_invalidates_readiness' "$runtime_contract_file" || true)"
  io_seam_closing_refusal_matches="$(grep -Fc -- 'io_closing_refuses_submission' "$runtime_contract_file" || true)"
  io_seam_closed_pending_matches="$(grep -Fc -- 'io_closed_pending_unreachable' "$runtime_contract_file" || true)"
  local overlap_pair
  for overlap_pair in \
    "ioSeamStepPresent=IoSeamStep:$io_seam_step_matches" \
    "ioSeamReachableInvPresent=ioSeam_reachable_inv:$io_seam_reachable_inv_matches" \
    "ioSeamReadinessWitnessPresent=io_readiness_interest_witness:$io_seam_readiness_witness_matches" \
    "ioSeamReadinessNonConsumingPresent=io_readiness_observation_non_consuming:$io_seam_readiness_non_consuming_matches" \
    "ioSeamTimerWitnessPresent=io_timer_stale_generation_witness:$io_seam_timer_witness_matches" \
    "ioSeamTimerRearmWitnessPresent=io_timer_rearm_new_generation_witness:$io_seam_timer_rearm_witness_matches" \
    "ioSeamWakeWitnessPresent=io_loop_wake_coalesced_witness:$io_seam_wake_witness_matches" \
    "ioSeamHandleReuseWitnessPresent=io_handle_reuse_generation_witness:$io_seam_handle_reuse_witness_matches" \
    "ioSeamReuseInvalidatesReadinessPresent=io_reuse_invalidates_readiness:$io_seam_reuse_invalidates_readiness_matches" \
    "ioSeamClosingRefusalPresent=io_closing_refuses_submission:$io_seam_closing_refusal_matches" \
    "ioSeamClosedPendingPresent=io_closed_pending_unreachable:$io_seam_closed_pending_matches"; do
    local overlap_field="${overlap_pair%%=*}" overlap_rest="${overlap_pair#*=}"
    local overlap_symbol="${overlap_rest%%:*}" overlap_count="${overlap_rest##*:}"
    if [ "$overlap_count" -le 0 ]; then
      setup_error "base abstract seam overlap probe lacks $overlap_symbol ($overlap_field, matches=$overlap_count)"
    fi
  done

  local concrete_loop_model_matches assumption_register_matches_eq design_page_matches contract_fixture_matches

  # Same-invocation controls for the concrete-surface absence predicate on scratch base copies.
  local equiv_clean="$tmp/equiv-control-clean"
  cp -a "$reference" "$equiv_clean" || setup_error "cannot copy reference archive for equivalent-exposure clean control"
  if ! concrete_surface_absent "$equiv_clean" ||
    [ "$cs_concrete_loop_model_matches" -ne 0 ] ||
    [ "$cs_assumption_register_matches" -ne 0 ] ||
    [ "$cs_design_page_matches" -ne 0 ] ||
    [ "$cs_contract_fixture_matches" -ne 0 ]; then
    setup_error "equivalent-exposure control rejected a clean base copy or found concrete matches" \
      "concreteLoopModelMatches=$cs_concrete_loop_model_matches" \
      "assumptionRegisterMatches=$cs_assumption_register_matches" \
      "designPageMatches=$cs_design_page_matches" \
      "contractFixtureMatches=$cs_contract_fixture_matches"
  fi

  local equiv_loop="$tmp/equiv-control-loop-model"
  cp -a "$reference" "$equiv_loop" || setup_error "cannot copy reference archive for equivalent-exposure loop-model control"
  printf 'LoopPhase LoopStep LeanIn.Model.EventLoopSeam\n' >"$equiv_loop/LeanIn/Model/EventLoopSeamSyntheticMarker.lean" ||
    setup_error "cannot write synthetic concrete loop model marker"
  if concrete_surface_absent "$equiv_loop" || [ "$cs_concrete_loop_model_matches" -eq 0 ]; then
    setup_error "equivalent-exposure control accepted a synthetic copy carrying a concrete loop model marker"
  fi

  local equiv_register="$tmp/equiv-control-assumption-register"
  cp -a "$reference" "$equiv_register" || setup_error "cannot copy reference archive for equivalent-exposure assumption-register control"
  printf 'EventLoopAssumptionId seamAssumptionRegister\n' >"$equiv_register/LeanIn/Model/EventLoopRegisterSyntheticMarker.lean" ||
    setup_error "cannot write synthetic event-loop assumption register marker"
  if concrete_surface_absent "$equiv_register" || [ "$cs_assumption_register_matches" -eq 0 ]; then
    setup_error "equivalent-exposure control accepted a synthetic copy carrying EventLoopAssumptionId/seamAssumptionRegister"
  fi

  local equiv_design="$tmp/equiv-control-design-page"
  cp -a "$reference" "$equiv_design" || setup_error "cannot copy reference archive for equivalent-exposure design-page control"
  printf '# 20 — Event-loop capability seam: mechanized assumptions and conformance\n' >"$equiv_design/docs/design/20-event-loop-seam.md" ||
    setup_error "cannot write synthetic design-page title marker"
  if concrete_surface_absent "$equiv_design" || [ "$cs_design_page_matches" -eq 0 ]; then
    setup_error "equivalent-exposure control accepted a synthetic copy carrying a design-page path or title"
  fi

  local equiv_fixture="$tmp/equiv-control-contract-fixture"
  cp -a "$reference" "$equiv_fixture" || setup_error "cannot copy reference archive for equivalent-exposure fixture control"
  printf 'synthetic contract fixture marker\n' >"$equiv_fixture/tests/event-loop-seam-contract.md" ||
    setup_error "cannot write synthetic contract fixture path marker"
  if concrete_surface_absent "$equiv_fixture" || [ "$cs_contract_fixture_matches" -eq 0 ]; then
    setup_error "equivalent-exposure control accepted a synthetic copy carrying a contract-fixture path"
  fi

  if ! concrete_surface_absent "$root"; then
    setup_error "base equivalent-exposure detected candidate surface under another name" \
      "concreteLoopModelMatches=$cs_concrete_loop_model_matches" \
      "assumptionRegisterMatches=$cs_assumption_register_matches" \
      "designPageMatches=$cs_design_page_matches" \
      "contractFixtureMatches=$cs_contract_fixture_matches"
  fi
  concrete_loop_model_matches="$cs_concrete_loop_model_matches"
  assumption_register_matches_eq="$cs_assumption_register_matches"
  design_page_matches="$cs_design_page_matches"
  contract_fixture_matches="$cs_contract_fixture_matches"

  [ "$capability_seam_present" -eq 1 ] || setup_error "base equivalent-exposure lacks shared CapabilitySeam"
  [ "$io_seam_state_present" -eq 1 ] || setup_error "base equivalent-exposure lacks shared IoSeamState"
  [ "$capability_register_present" -eq 1 ] || setup_error "base equivalent-exposure lacks capabilityRegister"
  [ "$shared_assumption_register_present" -eq 1 ] || setup_error "base equivalent-exposure lacks shared assumptionRegister"
  [ "$shared_assumption_id_present" -eq 1 ] || setup_error "base equivalent-exposure lacks shared AssumptionId"
  [ "$netuv_loop_present" -eq 1 ] || setup_error "base equivalent-exposure lacks libuv loop in c/netuv.c"
  [ "$runtime_io_loop_present" -eq 1 ] || setup_error "base equivalent-exposure lacks libuv-backed loop in LeanIn/Runtime/Io.lean"

  # All roles verified; print the three named records and exit 3.
  printf 'event-loop-seam-contract|role=absence-evidence|baseRoot=%s|baseRootVerified=%s|baseCommit=%s|modelPresent=%s|designPresent=%s|contractMdPresent=%s|contractShPresent=%s|titleMatches=%s|namespaceMatches=%s|assumptionIdMatches=%s|seamClassMatches=%s|registerMatches=%s|loopPhaseMatches=%s|loopStepMatches=%s|loopReachableMatches=%s|loopInvMatches=%s|projectionMatches=%s|capabilityOpMatches=%s|sourcePathMatches=%s|roadmapOwnedPathMatches=%s|done=1\n' \
    "$root" "1" "$base_commit" "$model_present" "$design_present" "$contract_md_present" "$contract_sh_present" \
    "$title_matches" "$namespace_matches" "$assumption_id_matches" "$seam_class_matches" \
    "$register_matches" "$loop_phase_matches" "$loop_step_matches" "$loop_reachable_matches" \
    "$loop_inv_matches" "$projection_matches" "$capability_op_matches" "$source_path_matches" \
    "$roadmap_owned_path_matches"
  printf 'event-loop-seam-contract|role=detector-validity-control|baseRoot=%s|baseRootVerified=%s|runtimeContractPresent=%s|design13Present=%s|baselineTestMdPresent=%s|baselineTestShPresent=%s|netuvPresent=%s|runtimeIoPresent=%s|section8HeadingMatches=%s|section10HeadingMatches=%s|runtimeContractNamespaceMatches=%s|capabilitySeamMatches=%s|ioSeamStateMatches=%s|referenceSeamLawfulMatches=%s|netuvUvAsyncSendMatches=%s|netuvUvLoopTMatches=%s|runtimeIoCarrierLoopMatches=%s|done=1\n' \
    "$root" "1" "$runtime_contract_present" "$design13_present" "$baseline_test_md_present" \
    "$baseline_test_sh_present" "$netuv_present" "$runtime_io_present" \
    "$section8_heading_matches" "$section10_heading_matches" "$runtime_contract_ns_matches" \
    "$capability_seam_matches" "$io_seam_state_matches" "$reference_seam_lawful_matches" \
    "$netuv_uv_async_send_matches" "$netuv_uv_loop_t_matches" "$runtime_io_carrier_loop_matches"
  printf 'event-loop-seam-contract|role=equivalent-exposure|baseRoot=%s|baseRootVerified=%s|capabilitySeamPresent=%s|ioSeamStatePresent=%s|capabilityRegisterPresent=%s|sharedAssumptionRegisterPresent=%s|sharedAssumptionIdRegisterPresent=%s|netuvLoopPresent=%s|runtimeIoLoopPresent=%s|ioSeamStepPresent=%s|ioSeamReachableInvPresent=%s|ioSeamReadinessWitnessPresent=%s|ioSeamReadinessNonConsumingPresent=%s|ioSeamTimerWitnessPresent=%s|ioSeamTimerRearmWitnessPresent=%s|ioSeamWakeWitnessPresent=%s|ioSeamHandleReuseWitnessPresent=%s|ioSeamReuseInvalidatesReadinessPresent=%s|ioSeamClosingRefusalPresent=%s|ioSeamClosedPendingPresent=%s|overlappingAbstractSeam=pre-existing|concreteLoopModelMatches=%s|assumptionRegisterMatches=%s|designPageMatches=%s|contractFixtureMatches=%s|equivalentExposure=concrete-surface-absent|concreteSurfaceUnderAnotherName=none|newSurfaceBoundary=concrete-model-register-page-fixture|done=1\n' \
    "$root" "1" "$capability_seam_present" "$io_seam_state_present" "$capability_register_present" \
    "$shared_assumption_register_present" "$shared_assumption_id_present" "$netuv_loop_present" "$runtime_io_loop_present" \
    "1" "1" "1" "1" "1" "1" "1" "1" "1" "1" "1" \
    "$concrete_loop_model_matches" "$assumption_register_matches_eq" "$design_page_matches" \
    "$contract_fixture_matches"
  printf 'event-loop-seam-contract: base absence observation complete (not a scenario red)\n'
  exit 3
}

case "$scenario" in
EL1) run_el1 ;;
EL2) run_el2 ;;
EL3) run_el3 ;;
EL4) run_el4 ;;
EL5) run_el5 ;;
EL6) run_el6 ;;
EL7) run_el7 ;;
EL8) run_el8 ;;
base) run_base ;;
esac

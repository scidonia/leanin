#!/usr/bin/env bash
# Pinned client fast-path contract fixture: see tests/pinned-client-fastpath-contract.md.
#
#   nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP1
#   nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP2
#   nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP3
#   nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP4
#   nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP5
#
# The caller under test is tests/pinned-client-fastpath-contract.lean, compiled as a temporary downstream caller
# against the built `tcpClient` tree, with a separately compiled temporary provider module (`Pfp3Provider`) for
# the Pinned/OwnerToken cross-module boundary controls. Peers are local loopback Python processes.
# Exit statuses: 0 every named field, relation, record parser self-test, detector control and callgrind
# wrapper-symbol slope assertion holds; 1 the scenario's own Then failed; 2 setup only (build, compile, link, peer
# staging, malformed or absent subject record shape, a callgrind parser failure, or a bounded watchdog expiry).
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'pinned-client-fastpath-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_FASTPATH_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_FASTPATH_BUILD_WATCHDOG:-1800}"
readonly MEASURE_WATCHDOG="${LEANIN_FASTPATH_MEASURE_WATCHDOG:-600}"
readonly scenario="${1:-}"

case "$scenario" in
PFP1 | PFP2 | PFP3 | PFP4 | PFP5) ;;
*)
  printf 'pinned-client-fastpath-contract: SETUP ERROR: usage: %s <PFP1|PFP2|PFP3|PFP4|PFP5>\n' "$0" >&2
  exit 2
  ;;
esac
ACTIVE_CASE="$scenario"

setup_error() {
  printf 'pinned-client-fastpath-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s|Then failed|%s\n' "$ACTIVE_CASE" "$1"
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

pfp5_run() {
  local file literal id present count=0
  local -a files=(
    "docs/interface.md"
    "docs/async-guide.md"
    "docs/pinned-conn.md"
    "docs/transport.md"
    "docs/design/06-io-and-timers.md"
    "docs/design/13-runtime-contract.md"
    "docs/decisions.md"
    "docs/PERFORMANCE.md"
    "README.md"
    "AGENTS.md"
    "tests/pinned-owner-lane-contract.sh"
    "tests/dogfood-census-contract.md"
    "tests/lock-executor-hotpath-contract.sh"
  )
  local -a missing=()
  local -a limit_files=(
    "docs/interface.md"
    "docs/async-guide.md"
    "docs/pinned-conn.md"
    "docs/transport.md"
    "docs/design/06-io-and-timers.md"
    "docs/design/13-runtime-contract.md"
    "docs/decisions.md"
    "docs/PERFORMANCE.md"
    "README.md"
  )
  for file in "${files[@]}"; do
    [ -f "$file" ] || setup_error "PFP5 required file absent: $file"
  done
  if grep -qF -- '## P300: owner-lane no-controls eager receive/settlement fast path (measured on df0a20b against f9f2456)' docs/PERFORMANCE.md; then
    printf 'PFP5-control|file=docs/PERFORMANCE.md|id=existing-p300-heading|present=1|done=1\n'
  else
    setup_error "detector-validity control existing-p300-heading absent"
  fi
  while IFS='|' read -r file id literal; do
    [ -n "$file" ] || continue
    count=$((count + 1))
    if grep -qF -- "$literal" "$file"; then
      present=1
    else
      present=0
      missing+=("$file:$id")
    fi
    printf 'PFP5-marker|file=%s|id=%s|present=%d\n' "$file" "$id" "$present"
  done <<'PFP5_SPECS'
docs/interface.md|interface-302-bounded-heading|**Bounded client-Pinned internal fast paths (issue #302).**
docs/interface.md|interface-eager-send-recv-gates-heading|**PinnedClient eager send, no-controls recv and folded gates.**
docs/async-guide.md|async-302-bounded-heading|### Bounded client-Pinned internal fast paths (issue #302)
docs/pinned-conn.md|pinned-conn-302-bounded-heading|## Bounded client-Pinned internal fast paths (issue #302)
docs/transport.md|transport-302-bounded-heading|**The owner-pinned client's bounded fast paths (issue #302).**
docs/design/06-io-and-timers.md|design06-302-bounded-heading|**Bounded client-Pinned fast paths (issue #302).**
docs/design/13-runtime-contract.md|design13-302-bounded-heading|**Bounded client-Pinned internal fast paths (issue #302).**
docs/decisions.md|decisions-302-additive-heading|**Later additive note — bounded client-Pinned internal fast paths (issue #302).**
README.md|readme-302-slice-heading|The bounded client-Pinned internal fast-path slice (issue #302) is implemented
AGENTS.md|agents-302-record-pointer|The P302 bounded client-Pinned fast-path record is in `docs/PERFORMANCE.md`
docs/PERFORMANCE.md|performance-302-heading|## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)
docs/PERFORMANCE.md|performance-302-1-heading|### P302.1 Provenance, sources, commands and host snapshots
docs/PERFORMANCE.md|performance-302-2-heading|### P302.2 Callgrind symbol slopes and counts
docs/PERFORMANCE.md|performance-302-3-heading|### P302.3 Behavior controls, base red, decision and deferred limits
docs/interface.md|interface-no-public-change|no public signature, typed outcome, awaitability-row, opacity or refusal-text change
docs/interface.md|interface-liftio-direct-step|run as one direct `Task.EAsync` step that reads the firing context's owner identity inline
docs/interface.md|interface-connectionless-closedflag|a connectionless `Pinned.start`/`Pinned.startOn` environment carries `closedFlag := none` and checks only route liveness
docs/interface.md|interface-private-identity-lowering|Private `Pinned.ofRun`/`run` and `OwnerToken.ofImpl`/`toImpl` use `@[implemented_by ..., inline]` identity lowering
docs/interface.md|interface-pa1-probes|PA1's no-public-eliminator probes stay green
docs/interface.md|interface-eager-write-plan|attempt one owner-lane eager write through the existing `Io.ownerWritePlan`
docs/interface.md|interface-remainder-fallback|falls back with exactly the unwritten remainder
docs/interface.md|interface-writefallback-bit|sets the private `writeFallback` bit so later writes take the queued path
docs/interface.md|interface-buffered-read-inline|attempts the owner-lane buffered/EOF take through `Io.ownerBufferedRead` inline
docs/interface.md|interface-recv-decline-start|a decline or an already-cancelled operation starts one in-flight read
docs/interface.md|interface-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/interface.md|interface-recv-when-start|when a read must start
docs/interface.md|interface-no-fresh-cancel|no fresh `Task.Cancel`, watcher task or `Leaf.race` per call
docs/interface.md|interface-folded-owner-gates|Owner and direction checks are folded into direct private helpers with the same refusal text/order and `ctx.ownerStop` fallback
docs/interface.md|interface-owner-lane-cell|Session and stream owner-only state lives in `OwnerLaneCell` cells published at creation with `markOnPublish` and never destroyed
docs/interface.md|interface-awaittask-remains|`Pinned.awaitTask` remains for `responseNext` construction and actual client I/O/settlement
docs/interface.md|interface-std-mutex|`PinnedClient`'s lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/async-guide.md|async-liftio-direct-order|run as one direct `Task.EAsync` step with the same lane → route-live → connection-close → action order
docs/async-guide.md|async-eager-write-plan|attempt one owner-lane eager write through the existing `Io.ownerWritePlan`
docs/async-guide.md|async-declined-whole-input|a `.declined` attempt falls back to the existing queued `Io.send`/`Io.sendAll` with the whole input
docs/async-guide.md|async-remainder-fallback|falls back with exactly the unwritten remainder
docs/async-guide.md|async-buffered-read-inline|attempts the owner-lane buffered/EOF take through `Io.ownerBufferedRead` inline
docs/async-guide.md|async-recv-decline-start|a decline or an already-cancelled operation starts one in-flight read
docs/async-guide.md|async-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/async-guide.md|async-recv-when-start|when a read must start
docs/async-guide.md|async-no-fresh-cancel|no fresh `Task.Cancel`, watcher task or `Leaf.race` per call
docs/async-guide.md|async-awaittask-remains|`Pinned.awaitTask` remains for `responseNext` construction and actual client I/O/settlement
docs/async-guide.md|async-std-mutex|`PinnedClient`'s lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/pinned-conn.md|pinned-conn-liftio-direct|`PinnedConn.liftIO` and `Pinned.liftIO` run as one direct `Task.EAsync` step
docs/pinned-conn.md|pinned-conn-eager-write-plan|attempt one owner-lane eager write through the existing `Io.ownerWritePlan`
docs/pinned-conn.md|pinned-conn-remainder-fallback|falls back with exactly the unwritten remainder
docs/pinned-conn.md|pinned-conn-buffered-read-inline|attempts the owner-lane buffered/EOF take through `Io.ownerBufferedRead` inline
docs/pinned-conn.md|pinned-conn-recv-decline-start|a decline or an already-cancelled operation starts one in-flight read
docs/pinned-conn.md|pinned-conn-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/pinned-conn.md|pinned-conn-recv-when-start|when a read must start
docs/pinned-conn.md|pinned-conn-awaittask-remains|`Pinned.awaitTask` remains for `responseNext` construction and actual client I/O/settlement
docs/pinned-conn.md|pinned-conn-owner-lane-cell|Session and stream owner-only state lives in `OwnerLaneCell` cells published at creation with `markOnPublish` and never destroyed
docs/pinned-conn.md|pinned-conn-std-mutex|the `PinnedClient` lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/transport.md|transport-eager-write-plan|attempt one owner-lane eager write through `Io.ownerWritePlan`
docs/transport.md|transport-remainder-fallback|falls back with exactly the unwritten remainder
docs/transport.md|transport-buffered-read-inline|attempts `Io.ownerBufferedRead` inline
docs/transport.md|transport-recv-decline-start|a decline or an already-cancelled operation starts one read
docs/transport.md|transport-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/transport.md|transport-recv-when-start|when a read must start
docs/transport.md|transport-awaittask-remains|with `Pinned.awaitTask` retained for `responseNext` construction and actual client I/O/settlement
docs/transport.md|transport-owner-lane-cell|owner-only session/stream state lives in `OwnerLaneCell` cells published at creation with `markOnPublish` and never destroyed
docs/transport.md|transport-std-mutex|`PinnedClient`'s lifecycle `State`, `suffix` and `PinnedSlot` remain `Std.Mutex`-guarded
docs/design/06-io-and-timers.md|design06-eager-write-plan|attempt one owner-lane eager write through `Io.ownerWritePlan`
docs/design/06-io-and-timers.md|design06-remainder-fallback|falls back with exactly the unwritten remainder
docs/design/06-io-and-timers.md|design06-buffered-read-inline|attempts `Io.ownerBufferedRead` inline
docs/design/06-io-and-timers.md|design06-recv-decline-start|a decline or an already-cancelled operation starts one read
docs/design/06-io-and-timers.md|design06-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/design/06-io-and-timers.md|design06-recv-when-start|when a read must start
docs/design/06-io-and-timers.md|design06-awaittask-remains|`Pinned.awaitTask` retained for `responseNext` construction and actual client I/O/settlement
docs/design/06-io-and-timers.md|design06-std-mutex|`PinnedClient`'s lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/design/13-runtime-contract.md|design13-policy-only|stay Lean policy over existing primitives and change no public signature, typed outcome, awaitability row, opacity rule, refusal text or native primitive
docs/design/13-runtime-contract.md|design13-buffered-read-inline|attempts `Io.ownerBufferedRead` inline and waits through a private `PinnedSlot` plain readiness waiter
docs/design/13-runtime-contract.md|design13-recv-when-start|when a read must start
docs/design/13-runtime-contract.md|design13-no-fresh-cancel|no per-call fresh `Task.Cancel`, watcher task or `Leaf.race`
docs/design/13-runtime-contract.md|design13-raw-exception|raw `IO` exceptions from the eager read/write plan release the admitted direction and are rethrown
docs/design/13-runtime-contract.md|design13-no-new-primitives|These paths add no seam assumption, obligation discharge, primitive, extern, native call or refinement claim; the eight obligations remain undischarged
docs/decisions.md|decisions-eager-write-plan|attempt one owner-lane eager write through `Io.ownerWritePlan`
docs/decisions.md|decisions-remainder-fallback|falls back with exactly the unwritten remainder
docs/decisions.md|decisions-buffered-read-inline|attempts `Io.ownerBufferedRead` inline
docs/decisions.md|decisions-recv-decline-start|a decline or an already-cancelled operation starts one read
docs/decisions.md|decisions-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/decisions.md|decisions-recv-when-start|when a read must start
docs/decisions.md|decisions-session-gates-direct|Session and stream synchronous owner gates use direct `Pinned.liftIO` steps with the exact owner refusal
docs/decisions.md|decisions-owner-lane-cell|session and stream owner-only state lives in `OwnerLaneCell` cells published at creation with `markOnPublish` and never destroyed
docs/decisions.md|decisions-std-mutex|the `PinnedClient` lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/decisions.md|decisions-d42-last-entry|and D42 is this register's last entry
README.md|readme-no-public-change|no public signature, typed outcome, awaitability-row, opacity or refusal-text change
README.md|readme-eager-write-plan|attempt one owner-lane eager write through `Io.ownerWritePlan`
README.md|readme-partial-prefix|exact partial-prefix remainder fallback
README.md|readme-buffered-read-inline|attempts `Io.ownerBufferedRead` inline
README.md|readme-recv-when-start|when a read must start
README.md|readme-no-fresh-cancel|no per-call fresh `Task.Cancel`, watcher task or `Leaf.race`
README.md|readme-awaittask-remains|`Pinned.awaitTask` retained for `responseNext` construction and actual client I/O/settlement
README.md|readme-owner-lane-cell|`OwnerLaneCell` cells published at creation and never destroyed
README.md|readme-std-mutex|`PinnedClient` `State`/`suffix`/`PinnedSlot` remain `Std.Mutex`-guarded
AGENTS.md|agents-pfp1-pfp4-commands|exact PFP1–PFP4 commands and callgrind symbol slopes/counts
AGENTS.md|agents-deferred-limits-no-walltime|explicit deferred limits and no wall-time/throughput/ratio/threshold claim
AGENTS.md|agents-no-bench-results|no new `bench/results` record is committed
docs/PERFORMANCE.md|performance-head-sha|04014d249e25f75430a60b20ac71ec0012ad2f0a
docs/PERFORMANCE.md|performance-base-sha|13f76e660bbb507f457554f43a2f143ff64610a5
docs/PERFORMANCE.md|performance-command-pfp1|nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP1
docs/PERFORMANCE.md|performance-command-pfp2|nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP2
docs/PERFORMANCE.md|performance-command-pfp3|nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP3
docs/PERFORMANCE.md|performance-command-pfp4|nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP4
docs/PERFORMANCE.md|performance-no-walltime|no wall time was measured, and no throughput, ratio or threshold claim is made
docs/PERFORMANCE.md|performance-fresh-wait-join|a fresh wait that starts a read still allocates one `Task.Join` and one spawned read
docs/PERFORMANCE.md|performance-pfp3-symbol-classification|The connectionless-environment modes add `noConnectionClosed___boxed` `100`; the `PinnedConn.liftIO` modes add `PinnedConn_liftIO___redArg___lam__7___boxed` `100`; and the connection-backed-environment modes add `PinnedConn_isClosed` and `PinnedConn_isClosed___boxed` `100` each and `PinnedConn_specImpl___lam__0___boxed` `100`.
tests/pinned-owner-lane-contract.sh|pinned-owner-lane-own11-p302-heading|OWN11_P302_HEADING='## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)'
tests/dogfood-census-contract.md|dogfood-census-p302-entry|P302 bounded client-Pinned fast-path contract fixtures census
tests/lock-executor-hotpath-contract.sh|lock-scope-fastpath-md|scope_allow[tests/pinned-client-fastpath-contract.md]=1
tests/lock-executor-hotpath-contract.sh|lock-scope-fastpath-sh|scope_allow[tests/pinned-client-fastpath-contract.sh]=1
tests/lock-executor-hotpath-contract.sh|lock-scope-fastpath-lean|scope_allow[tests/pinned-client-fastpath-contract.lean]=1
PFP5_SPECS
  local limit_file n=0
  while IFS= read -r literal; do
    for limit_file in "${limit_files[@]}"; do
      count=$((count + 1))
      if grep -qF -- "$literal" "$limit_file"; then
        present=1
      else
        present=0
        missing+=("$limit_file:limit-$n")
      fi
      printf 'PFP5-marker|file=%s|id=limit-%02d|present=%d\n' "$limit_file" "$n" "$present"
    done
    n=$((n + 1))
  done <<'PFP5_LIMIT_SPECS'
No zero-allocation arbitrary `Pinned` do-sequence or representation/compiler lowering is implemented or claimed
no public `Pinned` eliminator or representation change is added
`PinnedCell`/`mark_mt` is not removed
no `Join`/`Cancel`/native/`c/netuv.c` change is made
no fully ticket/route/stop/`Join`/`Cancel`-free pinned client read/write is implemented
requires a new direct API or a native ticketless path
`recv?`'s arbitrary stop/deadline arbitration is retained
`Pinned.awaitTask`'s contract is unchanged for arbitrary awaited tasks
`IO.getTID` arming-path work is deferred
downstream C3 adoption and remeasurement is deferred
no throughput or wall-time claim is made
PFP5_LIMIT_SPECS
  if [ "${#missing[@]}" -ne 0 ]; then
    local msg="${missing[0]}" i
    for ((i = 1; i < ${#missing[@]}; i++)); do
      msg="$msg,${missing[$i]}"
    done
    then_failed "${#missing[@]} required markers absent: $msg"
  fi
  printf 'PFP5|ok|files=13|markers=%d|limitsClauses=11|positiveControl=existing-p300-heading|done=1\n' "$count"
  exit 0
}

if [ "$scenario" = "PFP5" ]; then
  pfp5_run
fi

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/pinned-fastpath.XXXXXX")" || setup_error "cannot create a temporary directory"
pids=()
cleanup() {
  local pid
  for pid in "${pids[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record and callgrind parsers ----------------------------------------------------------------

readonly -a PFP3_ARMS=(lift close stop-closed stop-open foreign connless)
declare -A CG_OUT=() CG_PARSED=() NEW_PARSED=()

arm_keys() {
  case "$1" in
  lift)
    printf '%s' "routeKind routeText done ownerTid metricTid gVal gActRuns gTid gCaught gThrowRuns gCaughtKind gCaughtMsg gPostVal gPostRuns gPostTid cVal cActRuns cTid cCaught cThrowRuns cCaughtKind cCaughtMsg cPostVal cPostRuns cPostTid xmBuilt xmThroughLift xmCaught xmCross"
    ;;
  close)
    printf '%s' "routeKind routeText done ownerTid metricTid preRuns preVal pcResult pcKind pcIsConnClosed pcMatchesConn pcMatchesPinned pcActRuns pnResult pnKind pnIsConnClosed pnMatchesConn pnMatchesPinned pnActRuns"
    ;;
  stop-closed)
    printf '%s' "routeKind routeText done ownerTid metricTid preRuns preVal closed pcActRuns pnActRuns"
    ;;
  stop-open)
    printf '%s' "routeKind routeText done ownerTid metricTid preRuns preVal stopped pcActRuns pnActRuns"
    ;;
  foreign)
    printf '%s' "routeKind routeText done ownerTid metric0Tid worker1Tid foreignSettlement foreignCallerTid foreignBodyTid foreignSendKind foreignSendMsg foreignSendMatch foreignRecvKind foreignRecvMsg foreignRecvMatch ownerRecvResult ownerRecvHex ownerRecvLen ownerSendResult ownerSendKind ownerSendMsg"
    ;;
  connless)
    printf '%s' "done callerTid worker1Tid startSettlement startLTid startLVal startLActRuns startLThrowRuns startLCaught startLCaughtKind startLCaughtMsg startLCell startLContTid startCTid startCVal startCActRuns startCThrowRuns startCCaught startCCaughtKind startCCaughtMsg startCCell startCContTid startOnSettlement startOnLTid startOnLVal startOnLActRuns startOnLThrowRuns startOnLCaught startOnLCaughtKind startOnLCaughtMsg startOnLCell startOnLContTid startOnCTid startOnCVal startOnCActRuns startOnCThrowRuns startOnCCaught startOnCCaughtKind startOnCCaughtMsg startOnCCell startOnCContTid tokSelf tokFresh xmTokSelf xmTokFresh"
    ;;
  *) return 1 ;;
  esac
}

rec_field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && printf '%s' "$val"
}

load_record_file() {
  local file="$1" arm="$2" line prefix body tok key k n=0
  local -a lines expected_keys=()
  local -A seen=()
  [ -f "$file" ] || setup_error "subject record file is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one subject record line, found ${#lines[@]}" \
      "file: $file" "content: [$(head -n 3 "$file" 2>/dev/null)]"
  line="${lines[0]}"
  prefix="record:pinnedFastpath|case=PFP3|arm=$arm|"
  case "$line" in
  "$prefix"*) : ;;
  *) setup_error "missing or malformed subject record prefix for arm $arm" "record: [$line]" ;;
  esac
  body="${line#"$prefix"}"
  case "$body" in
  '' | *'|' | *'||'*) setup_error "subject record has an empty field token" "record: [$line]" ;;
  esac
  IFS=' ' read -r -a expected_keys <<<"$(arm_keys "$arm")"
  while IFS= read -r tok; do
    [ -n "$tok" ] || setup_error "subject record has an empty token" "record: [$line]"
    key="${expected_keys[$n]:-}"
    [ -n "$key" ] || setup_error "subject record has an extra field [$tok]" "record: [$line]"
    case "$tok" in
    "$key="?*) : ;;
    *) setup_error "subject record field [$tok] is not nonempty $key=<value> in the declared order" "record: [$line]" ;;
    esac
    k="${tok%%=*}"
    [ -z "${seen[$k]:-}" ] || setup_error "subject record repeats field $k" "record: [$line]"
    seen[$k]=1
    n=$((n + 1))
  done < <(printf '%s\n' "$body" | tr '|' '\n')
  [ "$n" -eq "${#expected_keys[@]}" ] ||
    setup_error "subject record has $n fields, expected ${#expected_keys[@]}" "record: [$line]"
  [ "$(rec_field done "$line")" = "1" ] ||
    setup_error "subject record done field is not 1" "record: [$line]"
  PFP3_RECORD="$line"
}

arm_keys_case() {
  case "$1:$2" in
  PFP1:send-eager)
    printf '%s' "done connect send1 sendAll1 sendEmpty sendAllEmpty sendAllMixed close"
    ;;
  PFP1:send-partial)
    printf '%s' "done connect entered finishedBefore busySend firstSendAll afterSend close"
    ;;
  PFP1:send-controls)
    printf '%s' "done connect1 busyEntered busyFinishedBefore busySend firstBusyWrite close1 connect2 close2 duringClose afterRelease connect3 releasedClose releasedSend releasedSendAll connect4 finish1 finish2 writeShutSend writeShutSendAll recvAfterFinish close4 connect5 resetAck resetSend1 resetSend2 resetSame connect6 controlSend controlClose"
    ;;
  PFP2:recv-suffix-eof)
    printf '%s' "done connectBarrier firstNone recv1 recv2 recv3 recv4 recv5 recv6 closeBarrier controlConnect control1 control2 controlClose"
    ;;
  PFP2:recv-busy-release)
    printf '%s' "done connect entered second send first second2 close"
    ;;
  PFP2:recv-close)
    printf '%s' "done connect entered closeRole first after closeAgain"
    ;;
  PFP2:recv-error)
    printf '%s' "done connectReset resetAck first second same controlConnect control1 control2 controlClose"
    ;;
  PFP2:recv-controlled)
    printf '%s' "done stopConnect preStopNone stopRecv stopClose deadlineConnect deadlineResult deadlineAdvanced deadlineRecv deadlineClose sizedConnect sizedResult sizedNext sizedClose foundConnect foundResult foundNext foundClose cappedConnect cappedResult cappedNext cappedClose eofConnect eofResult eofClose emptyConnect emptyResult maxZeroResult emptyClose"
    ;;
  PFP4:exchange)
    printf '%s' "done ownerTid metric0Tid connect openSession openStream requestBody pump1 pump2 pump3 sourceCloseCount responseBody resp1 resp2 resp3 closeStream closeStream2 closeSession closeSession2"
    ;;
  PFP4:teardown)
    printf '%s' "done cleanConnect cleanOpenSession cleanOpenStream cleanPump1 cleanPump2 cleanResponseBody cleanResp1 cleanResp2 cleanCloseStream1 cleanOpenStream2 cleanCloseStream2 cleanCloseStream2Again cleanCloseStream1Again cleanCloseSession cleanCloseSessionAgain cleanClosedClientSend dirtyConnect dirtyOpenSession dirtyOpenStream dirtyPumpEntered dirtyPumpBusy dirtyPump1 dirtyResponseBody dirtyRespEntered dirtyRespBusy dirtyRespCloseBusy dirtyCancel1 dirtyRespAfterCancel dirtyCancel2 dirtyCloseStream dirtyCancelAfterClose dirtyCloseStreamAgain dirtyOpenStreamClosed dirtySessionClose dirtySessionCloseAgain dirtyClosedClientSend dirtySourceCloseCount dirtySourceNextCount"
    ;;
  PFP4:owner-refusal)
    printf '%s' "done ownerTid metric0Tid connect openSession openStream requestBody responseBody foreignSettlement foreignBodyTid worker1Tid fSend fSendAll fRecv fRecvQ fRecvUntilQ fRecvSizedQ fClose fFinish fOpenSession fOpenStream fSessionClose fRequestBody fResponseBody fRequestNext fRequestClose fResponseNext fResponseClose fPumpRequest fFinishRequest fCancel fCloseStream foreignSourceNextCount foreignSourceCloseCount ownerPump1 ownerPump2 ownerResp1 ownerResp2 ownerCloseStream ownerCloseSession ownerSourceCloseCount unboundConnect unboundMatch"
    ;;
  *) return 1 ;;
  esac
}

FLAT_RECORD=""
load_flat_record() {
  local file="$1" prefix="$2" keys="$3" line body tok key k n=0
  local -a lines want=()
  local -A seen=()
  [ -f "$file" ] || setup_error "record file is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one record line, found ${#lines[@]}" \
      "file: $file" "content: [$(head -n 3 "$file" 2>/dev/null)]"
  line="${lines[0]}"
  case "$line" in
  "$prefix"*) : ;;
  *) setup_error "missing or malformed record prefix" "prefix: [$prefix]" "record: [$line]" ;;
  esac
  body="${line#"$prefix"}"
  case "$body" in
  '' | *'|' | *'||'*) setup_error "record has an empty field token" "record: [$line]" ;;
  esac
  IFS=' ' read -r -a want <<<"$keys"
  while IFS= read -r tok; do
    [ -n "$tok" ] || setup_error "record has an empty token" "record: [$line]"
    key="${want[$n]:-}"
    [ -n "$key" ] || setup_error "record has an extra field [$tok]" "record: [$line]"
    case "$tok" in
    "$key="?*) : ;;
    *) setup_error "record field [$tok] is not nonempty $key=<value> in the declared order" "record: [$line]" ;;
    esac
    k="${tok%%=*}"
    [ -z "${seen[$k]:-}" ] || setup_error "record repeats field $k" "record: [$line]"
    seen[$k]=1
    n=$((n + 1))
  done < <(printf '%s\n' "$body" | tr '|' '\n')
  [ "$n" -eq "${#want[@]}" ] ||
    setup_error "record has $n fields, expected ${#want[@]}" "record: [$line]"
  FLAT_RECORD="$line"
}

load_pfp_measure_record() {
  local file="$1" expected_mode="$2" expected_n="$3" line n_mode n_val m_mode sent done_tok
  local -a lines tokens
  [ -f "$file" ] || setup_error "measurement record file is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one measurement record line, found ${#lines[@]}" \
      "file: $file" "content: [$(head -n 3 "$file" 2>/dev/null)]"
  line="${lines[0]}"
  case "$line" in
  '|'* | *'|' | *'||'*) setup_error "measurement record has an empty member" "record: [$line]" ;;
  esac
  IFS='|' read -r -a tokens <<<"$line"
  [ "${#tokens[@]}" -eq 5 ] ||
    setup_error "measurement record has ${#tokens[@]} members, expected 5" "record: [$line]"
  [ "${tokens[0]}" = "pinnedFastpathMeasure" ] ||
    setup_error "measurement record does not begin with pinnedFastpathMeasure" "record: [$line]"
  case "${tokens[1]}" in n=*) n_val="${tokens[1]#n=}" ;; *) setup_error "measurement member 1 is not n=<N>" "record: [$line]" ;; esac
  case "${tokens[2]}" in mode=*) m_mode="${tokens[2]#mode=}" ;; *) setup_error "measurement member 2 is not mode=<mode>" "record: [$line]" ;; esac
  case "${tokens[3]}" in lifts=*) sent="${tokens[3]#lifts=}" ;; *) setup_error "measurement member 3 is not lifts=<N>" "record: [$line]" ;; esac
  done_tok="${tokens[4]}"
  [ "$done_tok" = "done=1" ] || setup_error "measurement record does not end with done=1" "record: [$line]"
  [ "$n_val" = "$expected_n" ] || setup_error "measurement n is $n_val, expected $expected_n" "record: [$line]"
  [ "$m_mode" = "$expected_mode" ] || setup_error "measurement mode is $m_mode, expected $expected_mode" "record: [$line]"
  [ "$sent" = "$expected_n" ] || setup_error "measurement lifts is $sent, expected $expected_n" "record: [$line]"
  PFP_MEASURE_LINE="$line"
}

bind_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(rec_field "$key" "$rec")" ||
    setup_error "$what has no single $key field" "record: [$rec]"
  [ -n "$val" ] || setup_error "$what has an empty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

require_decimal() {
  local value="$1" what="$2" rec="${3:-}"
  case "$value" in
  '' | *[!0-9]*) then_failed "$what is not decimal: [$value]" "record: [$rec]" ;;
  esac
}

expect_eq() {
  local actual="$1" expected="$2" what="$3" rec="${4:-}"
  [ "$actual" = "$expected" ] ||
    then_failed "$what is [$actual], expected [$expected]" "record: [$rec]"
}

expect_num_eq() {
  local actual="$1" expected="$2" what="$3" rec="${4:-}"
  require_decimal "$actual" "$what" "$rec"
  [ "$actual" -eq "$expected" ] ||
    then_failed "$what is [$actual], expected number [$expected]" "record: [$rec]"
}

expect_num_ne() {
  local a="$1" b="$2" what="$3" rec="${4:-}"
  require_decimal "$a" "$what" "$rec"
  require_decimal "$b" "$what" "$rec"
  [ "$a" -ne "$b" ] || then_failed "$what are equal [$a]" "record: [$rec]"
}

readonly PFP3_MEASURE_MODES="lift-connless-generic lift-connless-conn lift-conn-generic lift-conn-conn control-retbind"

readonly PFP3_POS_SYMBOL="lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed"
readonly -a PFP3_COMMON_WRAPPER_SYMBOLS=(
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_specImpl___redArg___lam__0___boxed"
  "lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_OwnerToken_specImpl___lam__0___boxed"
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_laneOwns"
  "lp_leanin_LeanIn_Sched_Executor_OwnerToken_same"
  "lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__0___boxed"
  "lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__1"
  "lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0"
  "lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0___boxed"
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_stepOwnerLane_x3f___lam__0___boxed"
)
readonly PFP3_PINNED_LIFTIO_HELPER="lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_liftIOError___redArg___lam__0"
readonly PFP3_NO_CONNECTION_CLOSED="lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_noConnectionClosed___boxed"
readonly PFP3_PINNEDCONN_LIFTIO_HELPER="lp_leanin_LeanIn_Runtime_PinnedConn_liftIO___redArg___lam__7___boxed"
readonly -a PFP3_CONN_BACKED_HELPERS=(
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed"
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed___boxed"
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_specImpl___lam__0___boxed"
)

mode_wrapper_symbols() {
  local mode="$1"
  printf '%s\n' "${PFP3_COMMON_WRAPPER_SYMBOLS[@]}"
  case "$mode" in
  lift-connless-generic)
    printf '%s\n' "$PFP3_PINNED_LIFTIO_HELPER" "$PFP3_NO_CONNECTION_CLOSED"
    ;;
  lift-connless-conn)
    printf '%s\n' "$PFP3_PINNED_LIFTIO_HELPER" "$PFP3_NO_CONNECTION_CLOSED" \
      "$PFP3_PINNEDCONN_LIFTIO_HELPER"
    ;;
  lift-conn-generic)
    printf '%s\n' "$PFP3_PINNED_LIFTIO_HELPER" "${PFP3_CONN_BACKED_HELPERS[@]}"
    ;;
  lift-conn-conn)
    printf '%s\n' "$PFP3_PINNED_LIFTIO_HELPER" "$PFP3_PINNEDCONN_LIFTIO_HELPER" \
      "${PFP3_CONN_BACKED_HELPERS[@]}"
    ;;
  *) return 1 ;;
  esac
}

load_measure_record() {
  local file="$1" line n_mode n_val m_mode sent done_tok
  local -a lines tokens
  [ -f "$file" ] || setup_error "measurement record file is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one measurement record line, found ${#lines[@]}" \
      "file: $file" "content: [$(head -n 3 "$file" 2>/dev/null)]"
  line="${lines[0]}"
  case "$line" in
  '|'* | *'|' | *'||'*) setup_error "measurement record has an empty member" "record: [$line]" ;;
  esac
  IFS='|' read -r -a tokens <<<"$line"
  [ "${#tokens[@]}" -eq 5 ] ||
    setup_error "measurement record has ${#tokens[@]} members, expected 5" "record: [$line]"
  [ "${tokens[0]}" = "pinnedFastpathMeasure" ] ||
    setup_error "measurement record does not begin with pinnedFastpathMeasure" "record: [$line]"
  case "${tokens[1]}" in n=*) n_val="${tokens[1]#n=}" ;; *) setup_error "measurement member 1 is not n=<N>" "record: [$line]" ;; esac
  case "${tokens[2]}" in mode=*) m_mode="${tokens[2]#mode=}" ;; *) setup_error "measurement member 2 is not mode=<mode>" "record: [$line]" ;; esac
  case "${tokens[3]}" in lifts=*) sent="${tokens[3]#lifts=}" ;; *) setup_error "measurement member 3 is not lifts=<N>" "record: [$line]" ;; esac
  done_tok="${tokens[4]}"
  [ "$done_tok" = "done=1" ] || setup_error "measurement record does not end with done=1" "record: [$line]"
  case "$n_val" in '' | *[!0-9]*) setup_error "measurement n is not decimal: [$n_val]" "record: [$line]" ;; esac
  case "$sent" in '' | *[!0-9]*) setup_error "measurement lifts is not decimal: [$sent]" "record: [$line]" ;; esac
  case " $PFP3_MEASURE_MODES " in
  *" $m_mode "*) : ;;
  *) setup_error "measurement mode is not known: [$m_mode]" "record: [$line]" ;;
  esac
  PFP3_MEASURE_N="$n_val"
  PFP3_MEASURE_MODE="$m_mode"
  PFP3_MEASURE_LIFTS="$sent"
  PFP3_MEASURE_LINE="$line"
}

count_errors() {
  local file="$1" n
  n="$(grep -cE 'error(\([a-zA-Z0-9._-]+\))?:' "$file" 2>/dev/null)" || n=0
  printf '%s' "${n:-0}"
}

cg_parse_file() {
  local cg="$1" qfile="$2" out="$3" rc
  [ -f "$cg" ] || setup_error "callgrind output is absent: $cg"
  [ -s "$cg" ] || setup_error "callgrind output is empty: $cg"
  awk '
    function normalize_name(s) {
      sub(/\047[0-9]+$/, "", s)
      return s
    }
    function parse_name(rest, id, rparen, tail, nm) {
      if (rest ~ /^\(/) {
        rparen = index(rest, ")")
        if (rparen == 0) { bad = 1; return "" }
        id = substr(rest, 2, rparen - 2)
        if (id !~ /^[0-9]+$/) { bad = 1; return "" }
        tail = substr(rest, rparen + 1)
        sub(/^[ \t]+/, "", tail)
        if (tail != "") { nm = normalize_name(tail); name_by_id[id] = nm; return nm }
        if (!(id in name_by_id)) { bad = 1; return "" }
        return name_by_id[id]
      }
      return normalize_name(rest)
    }
    FNR == NR {
      if ($0 == "") next
      nq++
      split($0, q, "\t")
      qk[nq] = q[1]; qa[nq] = q[2]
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

cg_get() {
  local out="$1" sym="$2" val rc
  val="$(awk -F '\t' -v a="$sym" '$1 == "total" && $2 == a { print $NF; found = 1; exit } END { if (!found) exit 2 }' "$out")"
  rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$val" ]; then
    setup_error "callgrind query result missing in $out: total $sym"
  fi
  CG_VALUE="$val"
}

# --- parser and detector self-tests --------------------------------------------------------------

record_parser_selftest() {
  local dir="$tmp/selftest-records" arm line key v file rc
  mkdir -p "$dir" || setup_error "cannot create the record parser self-test directory"
  for arm in "${PFP3_ARMS[@]}"; do
    line="record:pinnedFastpath|case=PFP3|arm=$arm"
    for key in $(arm_keys "$arm"); do
      v="0"
      [ "$key" = done ] && v="1"
      line="$line|$key=$v"
    done
    printf '%s\n' "$line" >"$dir/valid-$arm"
    ( load_record_file "$dir/valid-$arm" "$arm" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || setup_error "record parser self-test: valid $arm record rejected (exit $rc)"
  done
  local valid_lift
  valid_lift="$(cat "$dir/valid-lift")"
  local -a bad=()
  bad+=("wrong_case:$(printf '%s\n' "${valid_lift/case=PFP3/case=PFP2}")")
  bad+=("wrong_arm:$(printf '%s\n' "${valid_lift/arm=lift/arm=close}")")
  bad+=("extra_field:$(printf '%s\n' "$valid_lift|extra=1")")
  bad+=("missing_field:$(printf '%s\n' "${valid_lift/|gVal=0/}")")
  bad+=("repeated_field:$(printf '%s\n' "${valid_lift/|gVal=0/|gVal=0|gVal=0}")")
  bad+=("empty_value:$(printf '%s\n' "${valid_lift/|gVal=0/|gVal=}")")
  bad+=("bad_done:$(printf '%s\n' "${valid_lift/|done=1/|done=0}")")
  bad+=("two_lines:$(printf '%s\n%s\n' "$valid_lift" "$valid_lift")")
  bad+=("empty_file:")
  for file in "${bad[@]}"; do
    local name="${file%%:*}" content="${file#*:}"
    printf '%s' "$content" >"$dir/$name"
    ( load_record_file "$dir/$name" lift ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "record parser self-test: malformed $name was not rejected with exit 2 (got $rc)"
  done
  # Field-order swap must also be rejected.
  line="${valid_lift/|gVal=0|gActRuns=0/|gActRuns=0|gVal=0}"
  printf '%s\n' "$line" >"$dir/reordered"
  ( load_record_file "$dir/reordered" lift ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "record parser self-test: reordered fields were not rejected with exit 2 (got $rc)"
  ( expect_eq 0 1 "record assertion self-test" "synthetic" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "record parser self-test: a wrong relation did not fail with exit 1 (got $rc)"
}

measure_parser_selftest() {
  local dir="$tmp/selftest-measure" mode file rc
  mkdir -p "$dir" || setup_error "cannot create the measure parser self-test directory"
  for mode in $PFP3_MEASURE_MODES; do
    printf 'pinnedFastpathMeasure|n=0|mode=%s|lifts=0|done=1\n' "$mode" >"$dir/valid-$mode"
    ( load_measure_record "$dir/valid-$mode" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || setup_error "measure parser self-test: valid $mode record rejected (exit $rc)"
  done
  printf 'pinnedFastpathMeasure|n=100|mode=lift-connless-generic|lifts=100|done=1\n' >"$dir/valid"
  local -a bad=()
  bad+=("wrong_prefix:pinnedSendMeasure|n=0|mode=lift-connless-generic|lifts=0|done=1")
  bad+=("wrong_mode:pinnedFastpathMeasure|n=0|mode=unknown-mode|lifts=0|done=1")
  bad+=("bad_nat:pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=abc|done=1")
  bad+=("extra_field:pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=0|done=1|extra=1")
  bad+=("reordered:pinnedFastpathMeasure|mode=lift-connless-generic|n=0|lifts=0|done=1")
  bad+=("empty_member:pinnedFastpathMeasure|n=0|mode=lift-connless-generic||done=1")
  bad+=("bad_done:pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=0|done=0")
  bad+=("two_lines:pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=0|done=1
pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=0|done=1")
  bad+=("empty_file:")
  for file in "${bad[@]}"; do
    local name="${file%%:*}" content="${file#*:}"
    printf '%s\n' "$content" >"$dir/$name"
    ( load_measure_record "$dir/$name" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "measure parser self-test: malformed $name was not rejected with exit 2 (got $rc)"
  done
  ( expect_num_eq 0 1 "measure assertion self-test" "synthetic" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "measure parser self-test: a wrong relation did not fail with exit 1 (got $rc)"
}

cg_parser_selftest() {
  local dir="$tmp/selftest-cg" q="$tmp/selftest-cg/queries" rc bad
  mkdir -p "$dir" || setup_error "cannot create the callgrind parser self-test directory"
  printf 'total\tlean_alloc_closure\ntotal\tpfp3_absent_symbol\n' >"$q"
  cat >"$dir/valid.cg" <<'CGV_EOF'
version: 1
creator: selftest
positions: instr
events: Ir
summary: 10
fl=(1) test.c
fn=(1) main
1 1
cfn=(2) lean_alloc_closure
calls=3 5
5 2
fn=(2) lean_alloc_closure
2 1
cfn=(1) main
calls=1 7
7 3
CGV_EOF
  cg_parse_file "$dir/valid.cg" "$q" "$dir/valid.out"
  cg_get "$dir/valid.out" lean_alloc_closure
  [ "$CG_VALUE" = "3" ] ||
    setup_error "callgrind parser self-test: lean_alloc_closure total is $CG_VALUE, want 3"
  cg_get "$dir/valid.out" pfp3_absent_symbol
  [ "$CG_VALUE" = "0" ] ||
    setup_error "callgrind parser self-test: absent symbol parsed as $CG_VALUE, want 0"
  printf 'total\tfoo\n' >"$dir/clone.queries"
  cat >"$dir/clone.cg" <<'CGC_EOF'
version: 1
creator: selftest
positions: instr
events: Ir
summary: 18
fl=(1) test.c
fn=(1) main
1 1
cfn=(2) foo
calls=3 5
5 2
fn=(2) foo
2 1
cfn=(3) foo'2
calls=4 6
6 2
fn=(3) foo'2
2 1
cfn=(2)
calls=5 7
7 2
cfn=(3)
calls=6 8
8 2
CGC_EOF
  cg_parse_file "$dir/clone.cg" "$dir/clone.queries" "$dir/clone.out"
  cg_get "$dir/clone.out" foo
  [ "$CG_VALUE" = "18" ] ||
    setup_error "callgrind parser self-test: clone-split foo total is $CG_VALUE, want 18"
  : >"$dir/empty.cg"
  printf 'fn=main\n' >"$dir/no_header.cg"
  sed 's/calls=3/calls=abc/' "$dir/valid.cg" >"$dir/bad_calls.cg"
  sed 's/^cfn=(2) lean_alloc_closure$/cfn=(9)/' "$dir/valid.cg" >"$dir/unresolved_id.cg"
  for bad in empty no_header bad_calls unresolved_id; do
    ( cg_parse_file "$dir/$bad.cg" "$q" "$dir/$bad.out" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "callgrind parser self-test: malformed $bad.cg was not rejected with exit 2 (got $rc)"
  done
  ( expect_num_eq 0 1 "callgrind assertion self-test" "synthetic" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "callgrind parser self-test: a wrong relation did not fail with exit 1 (got $rc)"
}

private_new_record_selftest() {
  local dir="$tmp/selftest-new-records" spec case_id arm line key v file rc mode
  local -a bad=()
  mkdir -p "$dir" || setup_error "cannot create the new-record parser self-test directory"
  for spec in \
    "PFP1:send-eager" "PFP1:send-partial" "PFP1:send-controls" \
    "PFP2:recv-suffix-eof" "PFP2:recv-busy-release" "PFP2:recv-close" \
    "PFP2:recv-error" "PFP2:recv-controlled" \
    "PFP4:exchange" "PFP4:teardown" "PFP4:owner-refusal"; do
    case_id="${spec%%:*}"
    arm="${spec#*:}"
    line="record:pinnedFastpath|case=$case_id|arm=$arm"
    for key in $(arm_keys_case "$case_id" "$arm"); do
      v="0"
      [ "$key" = done ] && v="1"
      line="$line|$key=$v"
    done
    printf '%s\n' "$line" >"$dir/$case_id-$arm.valid"
    ( load_flat_record "$dir/$case_id-$arm.valid" \
        "record:pinnedFastpath|case=$case_id|arm=$arm|" "$(arm_keys_case "$case_id" "$arm")" ) \
      >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] ||
      setup_error "new-record parser self-test: valid $case_id/$arm rejected (exit $rc)"
  done
  local valid
  valid="$(cat "$dir/PFP1-send-eager.valid")"
  bad+=("wrong_case:$(printf '%s\n' "${valid/case=PFP1/case=PFP2}")")
  bad+=("wrong_arm:$(printf '%s\n' "${valid/arm=send-eager/arm=send-partial}")")
  bad+=("extra_field:$(printf '%s\n' "$valid|extra=1")")
  bad+=("missing_field:$(printf '%s\n' "${valid/|send1=0/}")")
  bad+=("repeated_field:$(printf '%s\n' "${valid/|send1=0/|send1=0|send1=0}")")
  bad+=("empty_value:$(printf '%s\n' "${valid/|send1=0/|send1=}")")
  bad+=("reordered:$(printf '%s\n' "${valid/|connect=0|send1=0/|send1=0|connect=0}")")
  bad+=("two_lines:$(printf '%s\n%s\n' "$valid" "$valid")")
  bad+=("empty_file:")
  for file in "${bad[@]}"; do
    local name="${file%%:*}" content="${file#*:}"
    printf '%s' "$content" >"$dir/$name"
    ( load_flat_record "$dir/$name" "record:pinnedFastpath|case=PFP1|arm=send-eager|" \
        "$(arm_keys_case PFP1 send-eager)" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "new-record parser self-test: malformed $name was not rejected with exit 2 (got $rc)"
  done
  for mode in send-full sendall-full recv-eof recv-suffix recv-wait pure-gates; do
    printf 'pinnedFastpathMeasure|n=0|mode=%s|lifts=0|done=1\n' "$mode" >"$dir/measure-$mode"
    ( load_pfp_measure_record "$dir/measure-$mode" "$mode" 0 ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] ||
      setup_error "new-measure parser self-test: valid $mode rejected (exit $rc)"
  done
  printf 'pinnedFastpathMeasure|n=100|mode=send-full|lifts=99|done=1\n' >"$dir/measure-bad-lifts"
  ( load_pfp_measure_record "$dir/measure-bad-lifts" send-full 100 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "new-measure parser self-test: wrong lifts not rejected (got $rc)"
  printf 'pinnedFastpathMeasure|n=100|mode=recv-eof|lifts=100|done=1\n' >"$dir/measure-bad-mode"
  ( load_pfp_measure_record "$dir/measure-bad-mode" send-full 100 ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "new-measure parser self-test: wrong mode not rejected (got $rc)"
}

record_parser_selftest
measure_parser_selftest
cg_parser_selftest

# --- fixtures and build --------------------------------------------------------------------------

write_support_files() {
  cat >"$tmp/Pfp3Provider.lean" <<'LEAN'
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor

open LeanIn

def Pfp3Provider.built : Runtime.Pinned Nat :=
  Runtime.Pinned.bind (Runtime.Pinned.ret (40 : Nat)) (fun n => Runtime.Pinned.ret (n + 2))

def Pfp3Provider.throughLift (base : Nat) : Runtime.Pinned Nat :=
  Runtime.Pinned.handle
    (Runtime.Pinned.bind (Runtime.Pinned.liftIO (α := Nat) (pure base))
      (fun v => Runtime.Pinned.ret (v + 3)))
    (fun _ => Runtime.Pinned.ret 0)

def Pfp3Provider.throughThrow (act : IO Unit) : Runtime.Pinned Nat :=
  Runtime.Pinned.handle
    (Runtime.Pinned.bind (Runtime.Pinned.liftIO (α := Unit) act) (fun _ => Runtime.Pinned.ret 1))
    (fun e =>
      match e with
      | .userError msg => Runtime.Pinned.ret (if msg == "pfp3-xm-boom" then 8 else 0)
      | _ => Runtime.Pinned.ret 0)

def Pfp3Provider.viaCaller (p : Runtime.Pinned Nat) : Runtime.Pinned Nat :=
  Runtime.Pinned.handle
    (Runtime.Pinned.bind p (fun v => Runtime.Pinned.ret (v * 2)))
    (fun _ => Runtime.Pinned.ret 0)

def Pfp3Provider.tokenSame (a b : LeanIn.Sched.Executor.OwnerToken) : Bool :=
  LeanIn.Sched.Executor.OwnerToken.same a b
LEAN

  cat >"$tmp/trigger.py" <<'PY'
import socket, sys, time
port = int(sys.argv[1])
c = None
for _ in range(500):
    try:
        c = socket.create_connection(("127.0.0.1", port), timeout=5)
        break
    except OSError:
        time.sleep(0.02)
if c is None:
    sys.exit(1)
c.settimeout(90)
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
except OSError:
    pass
c.close()
PY

  cat >"$tmp/foreign_peer.py" <<'PY'
import socket, sys, time
portf, recf, donef = sys.argv[1:4]
c = None
for _ in range(500):
    try:
        c = socket.create_connection(("127.0.0.1", int(open(portf).read().strip())), timeout=5)
        break
    except OSError:
        time.sleep(0.02)
if c is None:
    sys.exit(1)
c.settimeout(90)
initial = b"pfp3-peer"
c.sendall(initial)
buf = b""
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
c.close()
open(recf, "w").write("PFP3|peer|bytesHex=%s|bytesLen=%d|done=1\n" % (buf.hex() if buf else "-", len(buf)))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp_simple_peer.py" <<'PY'
import socket, sys
portf, recf, donef, mode = sys.argv[1:5]
n = int(sys.argv[5]) if len(sys.argv) > 5 else 0
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
c.settimeout(180)
if mode == "halfclose":
    try:
        c.shutdown(socket.SHUT_WR)
    except OSError:
        pass
elif mode == "suffix":
    c.sendall(bytes([(i % 251) for i in range(n + 1)]))
elif mode == "wait":
    if n > 0:
        c.sendall(b"z")
buf = b""
try:
    while True:
        d = c.recv(65536)
        if not d:
            break
        buf += d
except OSError:
    pass
c.close()
s.close()
hexs = buf.hex() if buf else "-"
open(recf, "w").write("PFP_simple|peer|mode=%s|bytesHex=%s|bytesLen=%d|eof=1|done=1\n" %
                      (mode, hexs, len(buf)))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp1_partial_peer.py" <<'PY'
import socket, sys
portf, gatef, recf, donef = sys.argv[1:5]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
with open(gatef) as g:
    g.readline()
c.settimeout(180)
buf = b""
try:
    while True:
        d = c.recv(65536)
        if not d:
            break
        buf += d
except OSError:
    pass
c.close()
s.close()
plen = 16 * 1024 * 1024
prefix = buf[:plen]
suffix = buf[plen:]
prefixOk = 1 if (len(prefix) == plen and prefix.count(b"\x5a") == plen) else 0
busySeen = 1 if b"busy-probe" in buf else 0
open(recf, "w").write(
    "PFP1|peer|arm=send-partial|bytesLen=%d|prefixOk=%d|suffixHex=%s|busySeen=%d|done=1\n" %
    (len(buf), prefixOk, suffix.hex() if suffix else "-", busySeen))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp1_controls_peer.py" <<'PY'
import socket, struct, sys
portf, gate1f, ackf, recf, donef = sys.argv[1:6]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(8)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")

def drain(c):
    buf = b""
    c.settimeout(180)
    try:
        while True:
            d = c.recv(65536)
            if not d:
                break
            buf += d
    except OSError:
        pass
    return buf

c1, _ = s.accept()
with open(gate1f) as g:
    g.readline()
buf1 = drain(c1)
c1.close()

c2, _ = s.accept()
buf2 = drain(c2)
c2.close()

c3, _ = s.accept()
buf3 = drain(c3)
c3.close()

c4, _ = s.accept()
try:
    c4.sendall(b"F")
except OSError:
    pass
buf4 = drain(c4)
c4.close()

c5, _ = s.accept()
c5.settimeout(180)
buf5 = b""
try:
    while b"\n" not in buf5:
        d = c5.recv(4096)
        if not d:
            break
        buf5 += d
except OSError:
    pass
try:
    c5.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
except OSError:
    pass
c5.close()
with open(ackf, "w") as a:
    a.write("reset\n")

c6, _ = s.accept()
buf6 = drain(c6)
c6.close()
s.close()

plen = 16 * 1024 * 1024
busyOk = 1 if (len(buf1) == plen and buf1.count(b"\x5a") == plen) else 0
open(recf, "w").write(
    "PFP1|peer|arm=send-controls|busyLen=%d|busyOk=%d|closeHex=%s|releasedHex=%s|"
    "writeShutRecvHex=%s|resetHex=%s|controlHex=%s|done=1\n" %
    (len(buf1), busyOk, buf2.hex() if buf2 else "-", buf3.hex() if buf3 else "-",
     buf4.hex() if buf4 else "-", buf5.hex() if buf5 else "-",
     buf6.hex() if buf6 else "-"))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp2_suffix_peer.py" <<'PY'
import socket, sys
portf, g1, g2, recf, donef = sys.argv[1:6]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c1, _ = s.accept()
with open(g1) as g:
    g.readline()
c1.sendall(b"abcde")
with open(g2) as g:
    g.readline()
try:
    c1.shutdown(socket.SHUT_WR)
except OSError:
    pass
c1.settimeout(180)
try:
    while c1.recv(4096):
        pass
except OSError:
    pass
c1.close()
c2, _ = s.accept()
c2.sendall(b"z")
try:
    c2.shutdown(socket.SHUT_WR)
except OSError:
    pass
c2.settimeout(180)
try:
    while c2.recv(4096):
        pass
except OSError:
    pass
c2.close()
s.close()
open(recf, "w").write("PFP2|peer|arm=recv-suffix-eof|conn1Sent=6162636465|conn2Sent=7a|done=1\n")
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp2_busy_peer.py" <<'PY'
import socket, sys
portf, g1, g2, recf, donef = sys.argv[1:6]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
with open(g1) as g:
    g.readline()
c.sendall(b"reply")
with open(g2) as g:
    g.readline()
c.sendall(b"next")
c.settimeout(180)
buf = b""
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("PFP2|peer|arm=recv-busy-release|recvHex=%s|recvLen=%d|done=1\n" %
                      (buf.hex() if buf else "-", len(buf)))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp2_close_peer.py" <<'PY'
import socket, sys
portf, recf, donef = sys.argv[1:4]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
c.settimeout(180)
buf = b""
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("PFP2|peer|arm=recv-close|bytesHex=%s|bytesLen=%d|eof=1|done=1\n" %
                      (buf.hex() if buf else "-", len(buf)))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp2_error_peer.py" <<'PY'
import socket, struct, sys
portf, ackf, recf, donef = sys.argv[1:5]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c1, _ = s.accept()
try:
    c1.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
except OSError:
    pass
c1.close()
with open(ackf, "w") as a:
    a.write("reset\n")
c2, _ = s.accept()
c2.sendall(b"ok")
try:
    c2.shutdown(socket.SHUT_WR)
except OSError:
    pass
c2.settimeout(180)
try:
    while c2.recv(4096):
        pass
except OSError:
    pass
c2.close()
s.close()
open(recf, "w").write("PFP2|peer|arm=recv-error|resetSent=1|controlHex=6f6b|done=1\n")
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp2_controlled_peer.py" <<'PY'
import socket, sys
portf = sys.argv[1]
gates = sys.argv[2:8]
recf, donef = sys.argv[8:10]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(8)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")

def drain(c):
    c.settimeout(180)
    try:
        while c.recv(4096):
            pass
    except OSError:
        pass
    c.close()

def gated_conn(gate, data, half=False):
    c, _ = s.accept()
    with open(gate) as g:
        g.readline()
    c.sendall(data)
    if half:
        try:
            c.shutdown(socket.SHUT_WR)
        except OSError:
            pass
    drain(c)

gated_conn(gates[0], b"Z")
gated_conn(gates[1], b"Y")
gated_conn(gates[2], b"abcdef")
gated_conn(gates[3], b"hello\r\nrest")
gated_conn(gates[4], b"abcdef")
gated_conn(gates[5], b"tail", True)
c, _ = s.accept()
drain(c)
s.close()
open(recf, "w").write("PFP2|peer|arm=recv-controlled|conns=7|done=1\n")
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp4_exchange_peer.py" <<'PY'
import socket, sys
portf, recf, donef, arm, respText = sys.argv[1:6]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
c.settimeout(180)
buf = b""
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
c.sendall(respText.encode())
try:
    c.shutdown(socket.SHUT_WR)
except OSError:
    pass
try:
    while c.recv(4096):
        pass
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("PFP4|peer|arm=%s|reqHex=%s|reqLen=%d|done=1\n" %
                      (arm, buf.hex() if buf else "-", len(buf)))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pfp4_dirty_peer.py" <<'PY'
import socket, sys
portf, recf, donef = sys.argv[1:4]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
c.settimeout(180)
buf = b""
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("PFP4|peer|arm=teardown-dirty|recvHex=%s|recvLen=%d|eof=1|done=1\n" %
                      (buf.hex() if buf else "-", len(buf)))
open(donef, "w").write("done\n")
PY
}

readonly loader_so="$tmp/loader.so"
readonly atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
readonly netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
readonly rsp="$repo_root/.lake/build/bin/tcpClient.rsp"

build_artifacts() {
  local base_lp
  write_support_files
  bounded_build lake build tcpClient >"$tmp/tcpClient-build.log" 2>&1 ||
    setup_error "tcpClient did not build; PFP3 never reached its assertion" \
      "$(tail -n 30 "$tmp/tcpClient-build.log")"
  bounded_build lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/loader-build.log" 2>&1 ||
    setup_error "the loader's native dependencies did not build" \
      "$(tail -n 20 "$tmp/loader-build.log")"
  [ -f "$rsp" ] || setup_error "missing link response file: $rsp"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib"
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"
  base_lp="$(lake env printenv LEAN_PATH 2>/dev/null)" ||
    setup_error "could not read LEAN_PATH from lake env"
  [ -n "$base_lp" ] || setup_error "lake env reported an empty LEAN_PATH"

  bounded_build lake env env LEAN_PATH="$tmp:$base_lp" lean --load-dynlib="$loader_so" \
    --root="$tmp" -o "$tmp/Pfp3Provider.olean" "$tmp/Pfp3Provider.lean" \
    >"$tmp/provider-olean.log" 2>&1 ||
    setup_error "the provider module did not elaborate" "$(tail -n 40 "$tmp/provider-olean.log")"
  bounded_build lake env env LEAN_PATH="$tmp:$base_lp" lean --load-dynlib="$loader_so" \
    --root="$tmp" -c "$tmp/Pfp3Provider.c" "$tmp/Pfp3Provider.lean" \
    >"$tmp/provider-c.log" 2>&1 ||
    setup_error "the provider module did not emit C" "$(tail -n 40 "$tmp/provider-c.log")"
  [ -s "$tmp/Pfp3Provider.c" ] || setup_error "the provider module produced no C output"

  bounded_build lake env env LEAN_PATH="$tmp:$base_lp" lean --load-dynlib="$loader_so" \
    --stdin -c "$tmp/caller.c" <"$repo_root/tests/pinned-client-fastpath-contract.lean" \
    >"$tmp/caller-lean.log" 2>&1 ||
    setup_error "the contract caller did not compile" "$(tail -n 60 "$tmp/caller-lean.log")"
  [ -s "$tmp/caller.c" ] || setup_error "the contract caller produced no C output"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $rsp"
  bounded_build lake env leanc -o "$tmp/driver" "$tmp/caller.c" "$tmp/Pfp3Provider.c" \
    "@$tmp/link.rsp" >"$tmp/link.log" 2>&1 ||
    setup_error "the contract caller did not link" "$(tail -n 60 "$tmp/link.log")"
  [ -x "$tmp/driver" ] || setup_error "the contract caller was not produced"
}

# --- PA1-style public-surface negative probes ----------------------------------------------------

run_surface_probes() {
  local dir="$tmp/probes" rc
  mkdir -p "$dir" || setup_error "cannot create the probe directory"
  cat >"$dir/surface.lean" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn

def sigRet : {α : Type} → α → Runtime.Pinned α := @Runtime.Pinned.ret
def sigBind : {α β : Type} → Runtime.Pinned α → (α → Runtime.Pinned β) → Runtime.Pinned β :=
  @Runtime.Pinned.bind
def sigHandle : {α : Type} → Runtime.Pinned α → (IO.Error → Runtime.Pinned α) → Runtime.Pinned α :=
  @Runtime.Pinned.handle
def sigLiftIO : {α : Type} → IO α → Runtime.Pinned α := @Runtime.Pinned.liftIO
def sigConnLiftIO : {α : Type} → IO α → Runtime.Pinned α := @Runtime.PinnedConn.liftIO
def sigConnClose : Runtime.PinnedConn → Runtime.Pinned Unit := @Runtime.PinnedConn.close
def sigConnSend : Runtime.PinnedConn → ByteArray → Runtime.Pinned Unit := @Runtime.PinnedConn.send
def sigConnRecv : Runtime.PinnedConn → UInt64 → Runtime.Pinned (Option ByteArray) :=
  fun pc size => Runtime.PinnedConn.recv pc size
def sigAwaitLeaf : {α : Type} → Runtime.PinnedConn →
    ((Runtime.PinnedConn.LeafResult α → IO Unit) → IO Unit) →
    Runtime.Pinned (Runtime.PinnedConn.LeafResult α) := @Runtime.PinnedConn.awaitLeaf
def sigStart : {cap : Nat} → {α : Type} → Runtime.Executor cap → Runtime.Pinned α →
    LeanIn.Task.EAsync Runtime.PinnedEntryRefusal (Runtime.PinnedEntry α) := @Runtime.Pinned.start
def sigStartOn : {cap : Nat} → {α : Type} → Runtime.Executor cap → Nat → Runtime.Pinned α →
    LeanIn.Task.EAsync Runtime.PinnedEntryRefusal (Runtime.PinnedEntry α) := @Runtime.Pinned.startOn
def sigEntryAwait : {α : Type} → Runtime.PinnedEntry α →
    LeanIn.Task.Async (Runtime.PinnedEntrySettlement α) := @Runtime.PinnedEntry.await
def sigTokenSame : LeanIn.Sched.Executor.OwnerToken → LeanIn.Sched.Executor.OwnerToken → Bool :=
  LeanIn.Sched.Executor.OwnerToken.same
def sigMonadPinned : Monad Runtime.Pinned := inferInstance
def sigMonadExceptPinned : MonadExcept IO.Error Runtime.Pinned := inferInstance
LEAN
  bounded lake env lean --load-dynlib="$loader_so" "$dir/surface.lean" \
    >"$dir/surface.out" 2>"$dir/surface.err" ||
    setup_error "the public signature probe did not compile" "$(cat "$dir/surface.out" "$dir/surface.err")"

  local name target control rendered
  while IFS=$'\t' read -r name target control rendered; do
    [ -n "$name" ] || continue
    cat >"$dir/neg-$name.lean" <<LEAN
import LeanIn.Runtime.Net

open LeanIn.Runtime

#check ${control}
#check ${target}
LEAN
    bounded lake env lean --load-dynlib="$loader_so" "$dir/neg-$name.lean" \
      >"$dir/neg-$name.out" 2>"$dir/neg-$name.err"
    rc=$?
    cat "$dir/neg-$name.out" "$dir/neg-$name.err" >"$dir/neg-$name.all"
    if [ "$rc" -eq 0 ]; then
      then_failed "public surface negative probe $name resolved $target from an external consumer module"
    fi
    if ! grep -qF "$rendered" "$dir/neg-$name.out"; then
      setup_error "the $name negative probe's positive control did not resolve" "$(cat "$dir/neg-$name.all")"
    fi
    if [ "$(count_errors "$dir/neg-$name.all")" -ne 1 ]; then
      setup_error "the $name negative probe failed with $(count_errors "$dir/neg-$name.all") errors, not one" \
        "$(cat "$dir/neg-$name.all")"
    fi
    if ! grep -qiE 'unknown constant|unknown identifier' "$dir/neg-$name.all" ||
       ! grep -qF "$target" "$dir/neg-$name.all"; then
      setup_error "the $name negative probe failed for a reason other than name resolution" \
        "$(cat "$dir/neg-$name.all")"
    fi
  done <<'PROBES_EOF'
no-run	Pinned.run	@Pinned.ret	@Pinned.ret
no-ofio	Pinned.ofIO	@Pinned.ret	@Pinned.ret
no-mk	Pinned.mk	@Pinned.ret	@Pinned.ret
no-ofrun	Pinned.ofRun	@Pinned.ret	@Pinned.ret
no-pinnedenv	LeanIn.Runtime.PinnedEnv	@Pinned.ret	@Pinned.ret
no-conn-mk	LeanIn.Runtime.PinnedConn.mk	@LeanIn.Runtime.PinnedConn.awaitLeaf	@PinnedConn.awaitLeaf
no-conn-adopt	PinnedConn.adopt	@LeanIn.Runtime.PinnedConn.awaitLeaf	@PinnedConn.awaitLeaf
no-token-toimpl	LeanIn.Sched.Executor.OwnerToken.toImpl	@LeanIn.Sched.Executor.OwnerToken.same	OwnerToken.same
no-token-serial	LeanIn.Sched.Executor.OwnerToken.serial	@LeanIn.Sched.Executor.OwnerToken.same	OwnerToken.same
PROBES_EOF

  cat >"$dir/raw-pinned.lean" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn.Runtime

#check @Pinned.ret

def leakPinned (p : Pinned Unit) : LeanIn.Task.EAsync IO.Error Unit := p
LEAN
  bounded lake env lean --load-dynlib="$loader_so" "$dir/raw-pinned.lean" \
    >"$dir/raw-pinned.out" 2>"$dir/raw-pinned.err"
  rc=$?
  cat "$dir/raw-pinned.out" "$dir/raw-pinned.err" >"$dir/raw-pinned.all"
  local flat
  flat="$(tr '\n' ' ' <"$dir/raw-pinned.all" | tr -s ' ')"
  if [ "$rc" -eq 0 ]; then
    then_failed "the Pinned token lowers to its raw runtime type"
  fi
  grep -qF '@Pinned.ret' "$dir/raw-pinned.out" ||
    setup_error "the Pinned raw probe's positive control did not resolve" "$(cat "$dir/raw-pinned.all")"
  [ "$(count_errors "$dir/raw-pinned.all")" -eq 1 ] ||
    setup_error "the Pinned raw probe failed with $(count_errors "$dir/raw-pinned.all") errors, not one" \
      "$(cat "$dir/raw-pinned.all")"
  if ! grep -qi 'type mismatch' "$dir/raw-pinned.all" ||
     ! grep -qF 'has type Pinned Unit but is expected to have type LeanIn.Task.EAsync IO.Error Unit' <<<"$flat"; then
    setup_error "the Pinned raw probe did not report the full type relation" "$(cat "$dir/raw-pinned.all")"
  fi

  cat >"$dir/raw-token.lean" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn

#check @LeanIn.Sched.Executor.OwnerToken.same

def leakToken (t : LeanIn.Sched.Executor.OwnerToken) : Nat := t
LEAN
  bounded lake env lean --load-dynlib="$loader_so" "$dir/raw-token.lean" \
    >"$dir/raw-token.out" 2>"$dir/raw-token.err"
  rc=$?
  cat "$dir/raw-token.out" "$dir/raw-token.err" >"$dir/raw-token.all"
  flat="$(tr '\n' ' ' <"$dir/raw-token.all" | tr -s ' ')"
  if [ "$rc" -eq 0 ]; then
    then_failed "the OwnerToken token lowers to its raw runtime type"
  fi
  grep -qF 'OwnerToken.same' "$dir/raw-token.out" ||
    setup_error "the OwnerToken raw probe's positive control did not resolve" "$(cat "$dir/raw-token.all")"
  [ "$(count_errors "$dir/raw-token.all")" -eq 1 ] ||
    setup_error "the OwnerToken raw probe failed with $(count_errors "$dir/raw-token.all") errors, not one" \
      "$(cat "$dir/raw-token.all")"
  if ! grep -qi 'type mismatch' "$dir/raw-token.all" ||
     ! grep -qF 'has type Sched.Executor.OwnerToken but is expected to have type Nat' <<<"$flat"; then
    setup_error "the OwnerToken raw probe did not report the full type relation" "$(cat "$dir/raw-token.all")"
  fi
}

# --- arm execution -------------------------------------------------------------------------------

wait_file() {
  local file="$1" what="$2" i
  for i in $(seq 1 1200); do
    [ -s "$file" ] && return 0
    sleep 0.025
  done
  setup_error "$what: did not appear within the bounded wait" "file: $file"
}

wait_pid() {
  local pid="$1" what="$2" rc
  wait "$pid"
  rc=$?
  case "$rc" in
  0) return 0 ;;
  124 | 137) setup_error "$what: process outlived or was killed by the watchdog" ;;
  *) setup_error "$what: process exited $rc" ;;
  esac
}

run_conn_driver() {
  local tag="$1" portf="$2"
  shift 2
  rm -f "$portf"
  bounded "$tmp/driver" "$@" >"$tmp/$tag.out" 2>"$tmp/$tag.err" &
  driver_pid=$!
  wait_file "$portf" "$tag listener port"
  local port
  port="$(head -n 1 "$portf")"
  [ -n "$port" ] || setup_error "$tag announced an empty port"
  if ! timeout "$WATCHDOG" python3 "$tmp/trigger.py" "$port" >"$tmp/$tag.trigger.log" 2>&1; then
    setup_error "$tag loopback trigger failed" "$(cat "$tmp/$tag.trigger.log" 2>/dev/null || true)"
  fi
  wait_pid "$driver_pid" "$tag caller"
  driver_pid=""
}

run_connless_driver() {
  local tag="$1"
  shift
  bounded "$tmp/driver" "$@" >"$tmp/$tag.out" 2>"$tmp/$tag.err"
  local rc=$?
  case "$rc" in
  0) : ;;
  124 | 137) setup_error "$tag caller outlived the watchdog" "$(tail -n 20 "$tmp/$tag.err" 2>/dev/null || true)" ;;
  *) setup_error "$tag caller exited $rc" "$(tail -n 20 "$tmp/$tag.err" 2>/dev/null || true)" ;;
  esac
}

assert_common_route_ok() {
  local rec="$1" what="$2" routeKind routeText
  bind_field routeKind routeKind "$rec" "$what"
  bind_field routeText routeText "$rec" "$what"
  expect_eq "$routeKind" none "$what routeKind" "$rec"
  expect_eq "$routeText" none "$what routeText" "$rec"
}

check_lift_arm() {
  local rec="$1" ownerTid metricTid v
  assert_common_route_ok "$rec" "PFP3 lift"
  bind_field ownerTid ownerTid "$rec" "PFP3 lift"
  bind_field metricTid metricTid "$rec" "PFP3 lift"
  expect_num_eq "$ownerTid" "$metricTid" "PFP3 lift ownerTid vs metricTid" "$rec"
  local gVal gActRuns gTid gCaught gThrowRuns gCaughtKind gCaughtMsg gPostVal gPostRuns gPostTid
  local cVal cActRuns cTid cCaught cThrowRuns cCaughtKind cCaughtMsg cPostVal cPostRuns cPostTid
  bind_field gVal gVal "$rec" "PFP3 lift"
  bind_field gActRuns gActRuns "$rec" "PFP3 lift"
  bind_field gTid gTid "$rec" "PFP3 lift"
  bind_field gCaught gCaught "$rec" "PFP3 lift"
  bind_field gThrowRuns gThrowRuns "$rec" "PFP3 lift"
  bind_field gCaughtKind gCaughtKind "$rec" "PFP3 lift"
  bind_field gCaughtMsg gCaughtMsg "$rec" "PFP3 lift"
  bind_field gPostVal gPostVal "$rec" "PFP3 lift"
  bind_field gPostRuns gPostRuns "$rec" "PFP3 lift"
  bind_field gPostTid gPostTid "$rec" "PFP3 lift"
  expect_eq "$gVal" 7 "PFP3 generic lift value" "$rec"
  expect_eq "$gActRuns" 1 "PFP3 generic lift action runs" "$rec"
  expect_eq "$gTid" "$ownerTid" "PFP3 generic lift continuation tid" "$rec"
  expect_eq "$gCaught" caught "PFP3 generic lift caught outcome" "$rec"
  expect_eq "$gThrowRuns" 1 "PFP3 generic lift throw runs" "$rec"
  expect_eq "$gCaughtKind" userError "PFP3 generic lift caught kind" "$rec"
  expect_eq "$gCaughtMsg" pfp3-lift-boom "PFP3 generic lift caught message" "$rec"
  expect_eq "$gPostVal" 11 "PFP3 generic lift post-catch value" "$rec"
  expect_eq "$gPostRuns" 1 "PFP3 generic lift post-catch runs" "$rec"
  expect_eq "$gPostTid" "$ownerTid" "PFP3 generic lift post-catch tid" "$rec"
  bind_field cVal cVal "$rec" "PFP3 lift"
  bind_field cActRuns cActRuns "$rec" "PFP3 lift"
  bind_field cTid cTid "$rec" "PFP3 lift"
  bind_field cCaught cCaught "$rec" "PFP3 lift"
  bind_field cThrowRuns cThrowRuns "$rec" "PFP3 lift"
  bind_field cCaughtKind cCaughtKind "$rec" "PFP3 lift"
  bind_field cCaughtMsg cCaughtMsg "$rec" "PFP3 lift"
  bind_field cPostVal cPostVal "$rec" "PFP3 lift"
  bind_field cPostRuns cPostRuns "$rec" "PFP3 lift"
  bind_field cPostTid cPostTid "$rec" "PFP3 lift"
  expect_eq "$cVal" 7 "PFP3 PinnedConn lift value" "$rec"
  expect_eq "$cActRuns" 1 "PFP3 PinnedConn lift action runs" "$rec"
  expect_eq "$cTid" "$ownerTid" "PFP3 PinnedConn lift continuation tid" "$rec"
  expect_eq "$cCaught" caught "PFP3 PinnedConn lift caught outcome" "$rec"
  expect_eq "$cThrowRuns" 1 "PFP3 PinnedConn lift throw runs" "$rec"
  expect_eq "$cCaughtKind" userError "PFP3 PinnedConn lift caught kind" "$rec"
  expect_eq "$cCaughtMsg" pfp3-lift-boom "PFP3 PinnedConn lift caught message" "$rec"
  expect_eq "$cPostVal" 11 "PFP3 PinnedConn lift post-catch value" "$rec"
  expect_eq "$cPostRuns" 1 "PFP3 PinnedConn lift post-catch runs" "$rec"
  expect_eq "$cPostTid" "$ownerTid" "PFP3 PinnedConn lift post-catch tid" "$rec"
  local xmBuilt xmThroughLift xmCaught xmCross
  bind_field xmBuilt xmBuilt "$rec" "PFP3 lift"
  bind_field xmThroughLift xmThroughLift "$rec" "PFP3 lift"
  bind_field xmCaught xmCaught "$rec" "PFP3 lift"
  bind_field xmCross xmCross "$rec" "PFP3 lift"
  expect_eq "$xmBuilt" 42 "PFP3 cross-module built value" "$rec"
  expect_eq "$xmThroughLift" 7 "PFP3 cross-module lift value" "$rec"
  expect_eq "$xmCaught" 8 "PFP3 cross-module caught value" "$rec"
  expect_eq "$xmCross" 42 "PFP3 cross-module caller value" "$rec"
}

check_close_arm() {
  local rec="$1" ownerTid metricTid preRuns preVal
  assert_common_route_ok "$rec" "PFP3 close"
  bind_field ownerTid ownerTid "$rec" "PFP3 close"
  bind_field metricTid metricTid "$rec" "PFP3 close"
  expect_num_eq "$ownerTid" "$metricTid" "PFP3 close ownerTid vs metricTid" "$rec"
  bind_field preRuns preRuns "$rec" "PFP3 close"
  bind_field preVal preVal "$rec" "PFP3 close"
  expect_eq "$preRuns" 1 "PFP3 close pre-close lift runs" "$rec"
  expect_eq "$preVal" 33 "PFP3 close pre-close lift value" "$rec"
  local key prefix
  for prefix in pc pn; do
    local result kind isConn matchesConn matchesPinned actRuns
    bind_field result "${prefix}Result" "$rec" "PFP3 close"
    bind_field kind "${prefix}Kind" "$rec" "PFP3 close"
    bind_field isConn "${prefix}IsConnClosed" "$rec" "PFP3 close"
    bind_field matchesConn "${prefix}MatchesConn" "$rec" "PFP3 close"
    bind_field matchesPinned "${prefix}MatchesPinned" "$rec" "PFP3 close"
    bind_field actRuns "${prefix}ActRuns" "$rec" "PFP3 close"
    expect_eq "$result" error "PFP3 close $prefix result" "$rec"
    expect_eq "$kind" userError "PFP3 close $prefix kind" "$rec"
    expect_eq "$isConn" 1 "PFP3 close $prefix isConnClosed" "$rec"
    expect_eq "$matchesConn" 1 "PFP3 close $prefix matches connClosedMessage" "$rec"
    expect_eq "$matchesPinned" 0 "PFP3 close $prefix matches pinnedClosedMessage" "$rec"
    expect_eq "$actRuns" 0 "PFP3 close $prefix refused action runs" "$rec"
  done
}

check_stop_arm() {
  local rec="$1" arm="$2" markerKey="$3" preValExpected="$4" ownerTid metricTid preRuns preVal marker pcRuns pnRuns routeKind routeText
  bind_field routeKind routeKind "$rec" "PFP3 $arm"
  bind_field routeText routeText "$rec" "PFP3 $arm"
  expect_eq "$routeKind" userError "PFP3 $arm routeKind" "$rec"
  expect_eq "$routeText" "pc=userError:0:1:0;pn=userError:0:1:0" "PFP3 $arm routeText" "$rec"
  bind_field ownerTid ownerTid "$rec" "PFP3 $arm"
  bind_field metricTid metricTid "$rec" "PFP3 $arm"
  expect_num_eq "$ownerTid" "$metricTid" "PFP3 $arm ownerTid vs metricTid" "$rec"
  bind_field preRuns preRuns "$rec" "PFP3 $arm"
  bind_field preVal preVal "$rec" "PFP3 $arm"
  bind_field marker "$markerKey" "$rec" "PFP3 $arm"
  bind_field pcRuns pcActRuns "$rec" "PFP3 $arm"
  bind_field pnRuns pnActRuns "$rec" "PFP3 $arm"
  expect_eq "$preRuns" 1 "PFP3 $arm pre-stop lift runs" "$rec"
  expect_eq "$preVal" "$preValExpected" "PFP3 $arm pre-stop lift value" "$rec"
  expect_eq "$marker" 1 "PFP3 $arm marker" "$rec"
  expect_eq "$pcRuns" 0 "PFP3 $arm PinnedConn refused action runs" "$rec"
  expect_eq "$pnRuns" 0 "PFP3 $arm Pinned refused action runs" "$rec"
}

check_foreign_arm() {
  local rec="$1" ownerTid metric0Tid worker1Tid foreignSettlement foreignCallerTid foreignBodyTid
  local foreignSendKind foreignSendMatch foreignRecvKind foreignRecvMatch ownerRecvResult ownerRecvHex ownerRecvLen
  local ownerSendResult ownerSendKind ownerSendMsg
  assert_common_route_ok "$rec" "PFP3 foreign"
  bind_field ownerTid ownerTid "$rec" "PFP3 foreign"
  bind_field metric0Tid metric0Tid "$rec" "PFP3 foreign"
  bind_field worker1Tid worker1Tid "$rec" "PFP3 foreign"
  expect_num_eq "$ownerTid" "$metric0Tid" "PFP3 foreign ownerTid vs metric0Tid" "$rec"
  require_decimal "$worker1Tid" "PFP3 foreign worker1Tid" "$rec"
  expect_num_ne "$worker1Tid" "$ownerTid" "PFP3 foreign worker1Tid vs ownerTid" "$rec"
  bind_field foreignSettlement foreignSettlement "$rec" "PFP3 foreign"
  bind_field foreignCallerTid foreignCallerTid "$rec" "PFP3 foreign"
  bind_field foreignBodyTid foreignBodyTid "$rec" "PFP3 foreign"
  expect_eq "$foreignSettlement" completed "PFP3 foreign settlement" "$rec"
  require_decimal "$foreignCallerTid" "PFP3 foreign foreignCallerTid" "$rec"
  expect_eq "$foreignBodyTid" "$worker1Tid" "PFP3 foreign body tid vs worker1Tid" "$rec"
  expect_num_ne "$foreignBodyTid" "$ownerTid" "PFP3 foreign body tid vs ownerTid" "$rec"
  bind_field foreignSendKind foreignSendKind "$rec" "PFP3 foreign"
  bind_field foreignSendMatch foreignSendMatch "$rec" "PFP3 foreign"
  bind_field foreignRecvKind foreignRecvKind "$rec" "PFP3 foreign"
  bind_field foreignRecvMatch foreignRecvMatch "$rec" "PFP3 foreign"
  expect_eq "$foreignSendKind" userError "PFP3 foreign send refusal kind" "$rec"
  expect_eq "$foreignSendMatch" 1 "PFP3 foreign send refusal exact message" "$rec"
  expect_eq "$foreignRecvKind" userError "PFP3 foreign recv refusal kind" "$rec"
  expect_eq "$foreignRecvMatch" 1 "PFP3 foreign recv refusal exact message" "$rec"
  bind_field ownerRecvResult ownerRecvResult "$rec" "PFP3 foreign"
  bind_field ownerRecvHex ownerRecvHex "$rec" "PFP3 foreign"
  bind_field ownerRecvLen ownerRecvLen "$rec" "PFP3 foreign"
  expect_eq "$ownerRecvResult" ok "PFP3 foreign owner recv result" "$rec"
  expect_eq "$ownerRecvHex" 706670332d70656572 "PFP3 foreign owner recv hex" "$rec"
  expect_eq "$ownerRecvLen" 9 "PFP3 foreign owner recv len" "$rec"
  bind_field ownerSendResult ownerSendResult "$rec" "PFP3 foreign"
  bind_field ownerSendKind ownerSendKind "$rec" "PFP3 foreign"
  bind_field ownerSendMsg ownerSendMsg "$rec" "PFP3 foreign"
  expect_eq "$ownerSendResult" ok "PFP3 foreign owner send result" "$rec"
  expect_eq "$ownerSendKind" none "PFP3 foreign owner send kind" "$rec"
  expect_eq "$ownerSendMsg" none "PFP3 foreign owner send msg" "$rec"
}

check_peer_record() {
  local file="$1" line tokens n
  local -a lines
  [ -f "$file" ] || setup_error "foreign peer wrote no record"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] || setup_error "foreign peer wrote ${#lines[@]} lines, expected one"
  line="${lines[0]}"
  [ "$line" = "PFP3|peer|bytesHex=6f776e65722d6f6b|bytesLen=8|done=1" ] ||
    then_failed "PFP3 foreign peer received [$line], expected only the owner's affirmative send bytes"
}

check_connless_arm() {
  local rec="$1" callerTid worker1Tid
  bind_field callerTid callerTid "$rec" "PFP3 connless"
  bind_field worker1Tid worker1Tid "$rec" "PFP3 connless"
  require_decimal "$callerTid" "PFP3 connless callerTid" "$rec"
  require_decimal "$worker1Tid" "PFP3 connless worker1Tid" "$rec"
  expect_num_ne "$callerTid" "$worker1Tid" "PFP3 connless callerTid vs worker1Tid" "$rec"
  local prefix tidExpected valExpected throwMsg
  for spec in \
    "startL:$callerTid:41:pfp3-start-lift-boom" \
    "startC:$callerTid:43:pfp3-start-conn-boom" \
    "startOnL:$worker1Tid:42:pfp3-start-on-lift-boom" \
    "startOnC:$worker1Tid:44:pfp3-start-on-conn-boom"; do
    IFS=: read -r prefix tidExpected valExpected throwMsg <<<"$spec"
    local settlement tid valText actRuns throwRuns caught caughtKind caughtMsg cell contTid
    local setKey="${prefix}Settlement"
    if [ "$prefix" = startL ]; then setKey="startSettlement"; fi
    if [ "$prefix" = startC ]; then setKey="—"; fi
    if [ "$prefix" = startOnL ]; then setKey="startOnSettlement"; fi
    if [ "$prefix" = startOnC ]; then setKey="—"; fi
    if [ "$setKey" != "—" ]; then
      bind_field settlement "$setKey" "$rec" "PFP3 connless"
      expect_eq "$settlement" completed "PFP3 connless $setKey" "$rec"
    fi
    bind_field tid "${prefix}Tid" "$rec" "PFP3 connless"
    bind_field valText "${prefix}Val" "$rec" "PFP3 connless"
    bind_field actRuns "${prefix}ActRuns" "$rec" "PFP3 connless"
    bind_field throwRuns "${prefix}ThrowRuns" "$rec" "PFP3 connless"
    bind_field caught "${prefix}Caught" "$rec" "PFP3 connless"
    bind_field caughtKind "${prefix}CaughtKind" "$rec" "PFP3 connless"
    bind_field caughtMsg "${prefix}CaughtMsg" "$rec" "PFP3 connless"
    bind_field cell "${prefix}Cell" "$rec" "PFP3 connless"
    bind_field contTid "${prefix}ContTid" "$rec" "PFP3 connless"
    expect_eq "$tid" "$tidExpected" "PFP3 connless $prefix tid" "$rec"
    expect_eq "$valText" "$valExpected" "PFP3 connless $prefix value" "$rec"
    expect_eq "$actRuns" 1 "PFP3 connless $prefix action runs" "$rec"
    expect_eq "$throwRuns" 1 "PFP3 connless $prefix throw runs" "$rec"
    expect_eq "$caught" caught "PFP3 connless $prefix caught outcome" "$rec"
    expect_eq "$caughtKind" userError "PFP3 connless $prefix caught kind" "$rec"
    expect_eq "$caughtMsg" "$throwMsg" "PFP3 connless $prefix caught message" "$rec"
    expect_eq "$cell" 1 "PFP3 connless $prefix cell" "$rec"
    expect_eq "$contTid" "$tidExpected" "PFP3 connless $prefix continuation tid" "$rec"
  done
  local tokSelf tokFresh xmTokSelf xmTokFresh
  bind_field tokSelf tokSelf "$rec" "PFP3 connless"
  bind_field tokFresh tokFresh "$rec" "PFP3 connless"
  bind_field xmTokSelf xmTokSelf "$rec" "PFP3 connless"
  bind_field xmTokFresh xmTokFresh "$rec" "PFP3 connless"
  expect_eq "$tokSelf" 1 "PFP3 OwnerToken same-executor" "$rec"
  expect_eq "$tokFresh" 0 "PFP3 OwnerToken fresh-executor" "$rec"
  expect_eq "$xmTokSelf" 1 "PFP3 cross-module OwnerToken same-executor" "$rec"
  expect_eq "$xmTokFresh" 0 "PFP3 cross-module OwnerToken fresh-executor" "$rec"
}

run_behavior_arms() {
  local portf rec

  portf="$tmp/lift.port"
  run_conn_driver lift "$portf" arm lift "$portf"
  load_record_file "$tmp/lift.out" lift
  rec="$PFP3_RECORD"
  check_lift_arm "$rec"
  printf 'PFP3 arm lift ok\n'

  portf="$tmp/close.port"
  run_conn_driver close "$portf" arm close "$portf"
  load_record_file "$tmp/close.out" close
  rec="$PFP3_RECORD"
  check_close_arm "$rec"
  printf 'PFP3 arm close ok\n'

  portf="$tmp/stop-closed.port"
  run_conn_driver stop-closed "$portf" arm stop-closed "$portf"
  load_record_file "$tmp/stop-closed.out" stop-closed
  rec="$PFP3_RECORD"
  check_stop_arm "$rec" "stop-closed" closed 7
  printf 'PFP3 arm stop-closed ok\n'

  portf="$tmp/stop-open.port"
  run_conn_driver stop-open "$portf" arm stop-open "$portf"
  load_record_file "$tmp/stop-open.out" stop-open
  rec="$PFP3_RECORD"
  check_stop_arm "$rec" "stop-open" stopped 9
  printf 'PFP3 arm stop-open ok\n'

  portf="$tmp/foreign.port"
  rm -f "$portf" "$tmp/foreign.rec" "$tmp/foreign.done"
  bounded "$tmp/driver" arm foreign "$portf" >"$tmp/foreign.out" 2>"$tmp/foreign.err" &
  driver_pid=$!
  wait_file "$portf" "foreign listener port"
  timeout "$WATCHDOG" python3 "$tmp/foreign_peer.py" "$portf" "$tmp/foreign.rec" "$tmp/foreign.done" \
    >"$tmp/foreign.peer.log" 2>&1 &
  local peer_pid=$!
  wait_pid "$driver_pid" "foreign caller"
  driver_pid=""
  wait_pid "$peer_pid" "foreign peer"
  wait_file "$tmp/foreign.done" "foreign peer done"
  load_record_file "$tmp/foreign.out" foreign
  rec="$PFP3_RECORD"
  check_foreign_arm "$rec"
  check_peer_record "$tmp/foreign.rec"
  printf 'PFP3 arm foreign ok\n'

  run_connless_driver connless arm connless
  load_record_file "$tmp/connless.out" connless
  rec="$PFP3_RECORD"
  check_connless_arm "$rec"
  printf 'PFP3 arm connless ok\n'
}

# --- deterministic callgrind measurements --------------------------------------------------------

run_measure() {
  local tag="$1" mode="$2" n="$3"
  local portf="" cg="$tmp/cg-$tag.out" out="$tmp/measure-$tag.out"
  local log="$tmp/measure-$tag.log" err="$tmp/measure-$tag.err" rc parsed="$tmp/cg-$tag.parsed"
  case "$mode" in
  lift-conn-generic | lift-conn-conn)
    portf="$tmp/measure-$tag.port"
    rm -f "$portf"
    timeout "$MEASURE_WATCHDOG" valgrind --tool=callgrind --quiet --callgrind-out-file="$cg" \
      "$tmp/driver" measure "$mode" "$n" "$portf" >"$out" 2>"$err" &
    driver_pid=$!
    wait_file "$portf" "measurement $tag listener port"
    local port
    port="$(head -n 1 "$portf")"
    [ -n "$port" ] || setup_error "measurement $tag announced an empty port"
    if ! timeout "$WATCHDOG" python3 "$tmp/trigger.py" "$port" >"$tmp/measure-$tag.trigger.log" 2>&1; then
      setup_error "measurement $tag loopback trigger failed" "$(cat "$tmp/measure-$tag.trigger.log" 2>/dev/null || true)"
    fi
    wait "$driver_pid"
    rc=$?
    driver_pid=""
    ;;
  *)
    timeout "$MEASURE_WATCHDOG" valgrind --tool=callgrind --quiet --callgrind-out-file="$cg" \
      "$tmp/driver" measure "$mode" "$n" >"$out" 2>"$err"
    rc=$?
    ;;
  esac
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "callgrind measurement $tag did not finish within ${MEASURE_WATCHDOG}s" \
      "$(tail -n 20 "$out" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "callgrind measurement $tag exited $rc" \
      "$(tail -n 20 "$out" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  [ -s "$cg" ] || setup_error "callgrind produced no dump for $tag: $cg"
  load_measure_record "$out"
  [ "$PFP3_MEASURE_MODE" = "$mode" ] ||
    setup_error "measurement $tag reported mode $PFP3_MEASURE_MODE, expected $mode"
  [ "$PFP3_MEASURE_N" = "$n" ] ||
    setup_error "measurement $tag reported n=$PFP3_MEASURE_N, expected $n"
  [ "$PFP3_MEASURE_LIFTS" = "$n" ] ||
    setup_error "measurement $tag reported lifts=$PFP3_MEASURE_LIFTS, expected $n"
  cg_parse_file "$cg" "$tmp/cg-queries" "$parsed"
  cg_get "$parsed" lean_alloc_closure
  CG_OUT["$tag"]="$CG_VALUE"
  cg_get "$parsed" pfp3_absent_symbol
  [ "$CG_VALUE" = "0" ] ||
    setup_error "callgrind absent-symbol control $tag read $CG_VALUE, expected 0"
  CG_PARSED["$tag"]="$parsed"
}

assert_measurements() {
  local -A c0 c100 slope
  local mode tag0 tag100 s sym sym0 sym100 d sum
  local -a lift_modes=(lift-connless-generic lift-connless-conn lift-conn-generic lift-conn-conn)
  {
    printf 'total\tlean_alloc_closure\n'
    printf 'total\tpfp3_absent_symbol\n'
    printf 'total\t%s\n' "$PFP3_POS_SYMBOL"
    for sym in "${PFP3_COMMON_WRAPPER_SYMBOLS[@]}" "$PFP3_PINNED_LIFTIO_HELPER" \
        "$PFP3_NO_CONNECTION_CLOSED" "$PFP3_PINNEDCONN_LIFTIO_HELPER" \
        "${PFP3_CONN_BACKED_HELPERS[@]}"; do
      printf 'total\t%s\n' "$sym"
    done
  } >"$tmp/cg-queries"
  for mode in "${lift_modes[@]}" control-retbind; do
    local base="${mode//-/_}"
    tag0="${base}_0"
    tag100="${base}_100"
    run_measure "$tag0" "$mode" 0
    c0["$mode"]="${CG_OUT[$tag0]}"
    run_measure "$tag100" "$mode" 100
    c100["$mode"]="${CG_OUT[$tag100]}"
    require_decimal "${c0[$mode]}" "callgrind $mode lean_alloc_closure N=0 count"
    require_decimal "${c100[$mode]}" "callgrind $mode lean_alloc_closure N=100 count"
    slope["$mode"]=$(( c100[$mode] - c0[$mode] ))
  done
  printf 'PFP3-control|mode=control-retbind|n0=%s|n100=%s|slope=%s\n' \
    "${c0[control-retbind]}" "${c100[control-retbind]}" "${slope[control-retbind]}"
  for s in "${c100[control-retbind]}" "${c0[control-retbind]}" "${slope[control-retbind]}"; do
    require_decimal "$s" "callgrind control-retbind relation"
  done
  if [ "${slope[control-retbind]}" -le 0 ]; then
    setup_error "PFP3 positive lean_alloc_closure detector control (control-retbind) read a non-positive slope" \
      "N=0 ${c0[control-retbind]}, N=100 ${c100[control-retbind]}, slope ${slope[control-retbind]}"
  fi
  for mode in "${lift_modes[@]}"; do
    printf 'PFP3-alloc|mode=%s|n0=%s|n100=%s|slope=%s\n' \
      "$mode" "${c0[$mode]}" "${c100[$mode]}" "${slope[$mode]}"
  done
  local -a wrapper_failures=()
  for mode in "${lift_modes[@]}"; do
    local mode_base="${mode//-/_}"
    local parsed0="${CG_PARSED[${mode_base}_0]}"
    local parsed100="${CG_PARSED[${mode_base}_100]}"
    local -a syms=()
    mapfile -t syms < <(mode_wrapper_symbols "$mode")
    [ "${#syms[@]}" -gt 0 ] ||
      setup_error "PFP3 mode $mode has no assigned wrapper/helper symbols"
    sum=0
    for sym in "${syms[@]}"; do
      cg_get "$parsed0" "$sym"
      sym0="$CG_VALUE"
      require_decimal "$sym0" "callgrind $mode $sym N=0 count"
      cg_get "$parsed100" "$sym"
      sym100="$CG_VALUE"
      require_decimal "$sym100" "callgrind $mode $sym N=100 count"
      d=$(( sym100 - sym0 ))
      printf 'PFP3-slope|mode=%s|symbol=%s|n0=%s|n100=%s|slope=%s\n' \
        "$mode" "$sym" "$sym0" "$sym100" "$d"
      sum=$(( sum + d ))
    done
    printf 'PFP3-wrapper|mode=%s|symbols=%s|sumSlope=%s\n' "$mode" "${#syms[@]}" "$sum"
    if [ "$sum" -ne 0 ]; then
      wrapper_failures+=("$mode wrapper slope sum $sum != 0")
    fi
    cg_get "$parsed0" "$PFP3_POS_SYMBOL"
    sym0="$CG_VALUE"
    require_decimal "$sym0" "callgrind $mode positive symbol N=0 count"
    cg_get "$parsed100" "$PFP3_POS_SYMBOL"
    sym100="$CG_VALUE"
    require_decimal "$sym100" "callgrind $mode positive symbol N=100 count"
    d=$(( sym100 - sym0 ))
    printf 'PFP3-symctl|mode=%s|symbol=%s|n0=%s|n100=%s|slope=%s|expected=100\n' \
      "$mode" "$PFP3_POS_SYMBOL" "$sym0" "$sym100" "$d"
    if [ "$d" -ne 100 ]; then
      setup_error "PFP3 positive symbol-detector control $PFP3_POS_SYMBOL in $mode read slope $d, expected 100" \
        "N=0 $sym0, N=100 $sym100"
    fi
  done
  if [ "${#wrapper_failures[@]}" -ne 0 ]; then
    local msg="${wrapper_failures[0]}"
    local i
    for ((i = 1; i < ${#wrapper_failures[@]}; i++)); do
      msg="$msg; ${wrapper_failures[$i]}"
    done
    then_failed "PFP3 normalized wrapper-symbol slope sum is nonzero: $msg"
  fi
}

# --- new scenario (PFP1/PFP2/PFP4) behavior helpers ----------------------------------------------

load_subject_record() {
  local file="$1" case_id="$2" arm="$3"
  load_flat_record "$file" "record:pinnedFastpath|case=$case_id|arm=$arm|" \
    "$(arm_keys_case "$case_id" "$arm")"
  SUBJECT_RECORD="$FLAT_RECORD"
}

load_peer_record() {
  local file="$1" prefix="$2" keys="$3"
  load_flat_record "$file" "$prefix" "$keys"
  PEER_RECORD="$FLAT_RECORD"
}

check_field() {
  local rec="$1" key="$2" expected="$3" what="$4" v
  bind_field v "$key" "$rec" "$what"
  expect_eq "$v" "$expected" "$what $key" "$rec"
}

hex_of_text() {
  if [ -z "$1" ]; then printf '%s' "-"; return 0; fi
  printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n'
}

start_peer_bg() {
  local name="$1"
  shift
  python3 -u "$tmp/$name" "$@" >"$tmp/$name.log" 2>&1 &
  last_peer_pid=$!
  pids+=("$last_peer_pid")
}

read_port_file() {
  local file="$1" port
  port="$(head -n 1 "$file")"
  [ -n "$port" ] || setup_error "peer announced an empty port" "file: $file"
  printf '%s' "$port"
}

check_drain_peer_file() {
  local file="$1" expected_text="$2" what="$3"
  local hex len eof expHex expLen
  load_flat_record "$file" "PFP_simple|peer|mode=drain|" "bytesHex bytesLen eof done"
  local rec="$FLAT_RECORD"
  bind_field hex bytesHex "$rec" "$what"
  bind_field len bytesLen "$rec" "$what"
  bind_field eof eof "$rec" "$what"
  expect_eq "$eof" 1 "$what eof" "$rec"
  expHex="$(hex_of_text "$expected_text")"
  expLen="${#expected_text}"
  expect_num_eq "$len" "$expLen" "$what peer byte length" "$rec"
  expect_eq "$hex" "$expHex" "$what peer byte identity" "$rec"
}

check_byte_detector_selftest() {
  local dir="$tmp/selftest-bytes" rc
  mkdir -p "$dir" || setup_error "cannot create the byte-detector self-test directory"
  printf 'PFP_simple|peer|mode=drain|bytesHex=%s|bytesLen=3|eof=1|done=1\n' \
    "$(hex_of_text abc)" >"$dir/valid"
  ( check_drain_peer_file "$dir/valid" abc "selftest valid" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] || setup_error "byte-record detector self-test: valid record rejected (exit $rc)"
  printf 'PFP_simple|peer|mode=drain|bytesHex=%s|bytesLen=6|eof=1|done=1\n' \
    "$(hex_of_text abcabc)" >"$dir/dup"
  ( check_drain_peer_file "$dir/dup" abc "selftest dup" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] || setup_error "byte-record detector self-test: duplicated prefix accepted (exit $rc)"
  printf 'PFP_simple|peer|mode=drain|bytesHex=%s|bytesLen=2|eof=1|done=1\n' \
    "$(hex_of_text ab)" >"$dir/omit"
  ( check_drain_peer_file "$dir/omit" abc "selftest omit" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] || setup_error "byte-record detector self-test: omitted tail accepted (exit $rc)"
}

owner_refusal_msg() {
  printf "%s: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane" "$1"
}

connect_no_owner_msg() {
  printf '%s' "PinnedClient.connect: the calling step carried no owner-stop capability (Ctx.ownerStop); connect requires a carrier-lane step with an owner capability; call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop"
}

owner_refusal_expect() {
  local field="$1" op="$2"
  [ "$field" = "error:io:$(owner_refusal_msg "$op")" ]
}

owner_refusal_detector_selftest() {
  local good bad
  good="error:io:$(owner_refusal_msg PinnedClient.send)"
  owner_refusal_expect "$good" PinnedClient.send ||
    setup_error "owner-refusal detector self-test: affirmative literal rejected"
  owner_refusal_expect "error:io:$(owner_refusal_msg PinnedClient.sendAll)" PinnedClient.send &&
    setup_error "owner-refusal detector self-test: wrong op accepted"
  bad="${good/the step is not firing on/step is not firing on}"
  owner_refusal_expect "$bad" PinnedClient.send &&
    setup_error "owner-refusal detector self-test: missing carrier phrase accepted"
  bad="error:io:$(connect_no_owner_msg)"
  owner_refusal_expect "$bad" PinnedClient.send &&
    setup_error "owner-refusal detector self-test: unbound connect message accepted"
  return 0
}

run_pfp1_behavior() {
  local port portf recf donef gate ack rec peer_rec v first second
  check_byte_detector_selftest

  # send-eager
  portf="$tmp/pfp1-eager.port"; recf="$tmp/pfp1-eager.rec"; donef="$tmp/pfp1-eager.done"
  rm -f "$portf" "$recf" "$donef"
  start_peer_bg pfp_simple_peer.py "$portf" "$recf" "$donef" drain 0
  wait_file "$portf" "PFP1 send-eager peer"
  port="$(read_port_file "$portf")"
  run_connless_driver pfp1-eager pfp1 send-eager "$port"
  wait_file "$donef" "PFP1 send-eager peer done"
  wait_pid "$last_peer_pid" "PFP1 send-eager peer"
  load_subject_record "$tmp/pfp1-eager.out" PFP1 send-eager
  rec="$SUBJECT_RECORD"
  check_field "$rec" connect ok "PFP1 send-eager"
  check_field "$rec" send1 ok "PFP1 send-eager"
  check_field "$rec" sendAll1 ok "PFP1 send-eager"
  check_field "$rec" sendEmpty ok "PFP1 send-eager"
  check_field "$rec" sendAllEmpty ok "PFP1 send-eager"
  check_field "$rec" sendAllMixed ok "PFP1 send-eager"
  check_field "$rec" close ok "PFP1 send-eager"
  check_drain_peer_file "$recf" "pfp1-alphapfp1-betapfp1-x" "PFP1 send-eager peer"
  printf 'PFP1 arm send-eager ok\n'

  # send-partial
  portf="$tmp/pfp1-partial.port"; recf="$tmp/pfp1-partial.rec"; donef="$tmp/pfp1-partial.done"
  gate="$tmp/pfp1-partial.gate"
  rm -f "$portf" "$recf" "$donef" "$gate"
  mkfifo "$gate" || setup_error "PFP1 send-partial: could not create the peer gate"
  start_peer_bg pfp1_partial_peer.py "$portf" "$gate" "$recf" "$donef"
  wait_file "$portf" "PFP1 send-partial peer"
  port="$(read_port_file "$portf")"
  run_connless_driver pfp1-partial pfp1 send-partial "$port" "$gate"
  wait_file "$donef" "PFP1 send-partial peer done"
  wait_pid "$last_peer_pid" "PFP1 send-partial peer"
  load_subject_record "$tmp/pfp1-partial.out" PFP1 send-partial
  rec="$SUBJECT_RECORD"
  check_field "$rec" connect ok "PFP1 send-partial"
  check_field "$rec" entered 1 "PFP1 send-partial"
  bind_field v finishedBefore "$rec" "PFP1 send-partial"
  [ "$v" = 0 ] ||
    setup_error "PFP1 send-partial: the first write completed before the second call" "record: [$rec]"
  check_field "$rec" busySend "error:busy" "PFP1 send-partial"
  check_field "$rec" firstSendAll ok "PFP1 send-partial"
  check_field "$rec" afterSend ok "PFP1 send-partial"
  check_field "$rec" close ok "PFP1 send-partial"
  load_peer_record "$recf" "PFP1|peer|arm=send-partial|" "bytesLen prefixOk suffixHex busySeen done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" bytesLen 16777229 "PFP1 send-partial peer"
  check_field "$peer_rec" prefixOk 1 "PFP1 send-partial peer"
  check_field "$peer_rec" suffixHex "$(hex_of_text after-partial)" "PFP1 send-partial peer"
  check_field "$peer_rec" busySeen 0 "PFP1 send-partial peer"
  check_field "$peer_rec" done 1 "PFP1 send-partial peer"
  printf 'PFP1 arm send-partial ok\n'

  # send-controls
  portf="$tmp/pfp1-controls.port"; recf="$tmp/pfp1-controls.rec"; donef="$tmp/pfp1-controls.done"
  gate="$tmp/pfp1-controls.gate"; ack="$tmp/pfp1-controls.ack"
  rm -f "$portf" "$recf" "$donef" "$gate" "$ack"
  mkfifo "$gate" "$ack" || setup_error "PFP1 send-controls: could not create peer fifos"
  start_peer_bg pfp1_controls_peer.py "$portf" "$gate" "$ack" "$recf" "$donef"
  wait_file "$portf" "PFP1 send-controls peer"
  port="$(read_port_file "$portf")"
  run_connless_driver pfp1-controls pfp1 send-controls "$port" "$gate" "$ack"
  wait_file "$donef" "PFP1 send-controls peer done"
  wait_pid "$last_peer_pid" "PFP1 send-controls peer"
  load_subject_record "$tmp/pfp1-controls.out" PFP1 send-controls
  rec="$SUBJECT_RECORD"
  check_field "$rec" connect1 ok "PFP1 send-controls"
  check_field "$rec" busyEntered 1 "PFP1 send-controls"
  bind_field v busyFinishedBefore "$rec" "PFP1 send-controls"
  [ "$v" = 0 ] ||
    setup_error "PFP1 send-controls: the first write completed before the busy probe" "record: [$rec]"
  check_field "$rec" busySend "error:busy" "PFP1 send-controls"
  check_field "$rec" firstBusyWrite ok "PFP1 send-controls"
  check_field "$rec" close1 ok "PFP1 send-controls"
  check_field "$rec" connect2 ok "PFP1 send-controls"
  check_field "$rec" close2 ok "PFP1 send-controls"
  check_field "$rec" duringClose "error:busy" "PFP1 send-controls"
  check_field "$rec" afterRelease "error:closed" "PFP1 send-controls"
  check_field "$rec" connect3 ok "PFP1 send-controls"
  check_field "$rec" releasedClose ok "PFP1 send-controls"
  check_field "$rec" releasedSend "error:closed" "PFP1 send-controls"
  check_field "$rec" releasedSendAll "error:closed" "PFP1 send-controls"
  check_field "$rec" connect4 ok "PFP1 send-controls"
  check_field "$rec" finish1 ok "PFP1 send-controls"
  check_field "$rec" finish2 ok "PFP1 send-controls"
  check_field "$rec" writeShutSend "error:io:PinnedClient: the write side is shut down" "PFP1 send-controls"
  check_field "$rec" writeShutSendAll "error:io:PinnedClient: the write side is shut down" "PFP1 send-controls"
  check_field "$rec" recvAfterFinish "ok:some:46" "PFP1 send-controls"
  check_field "$rec" close4 ok "PFP1 send-controls"
  check_field "$rec" connect5 ok "PFP1 send-controls"
  check_field "$rec" resetAck reset "PFP1 send-controls"
  bind_field first resetSend1 "$rec" "PFP1 send-controls"
  bind_field second resetSend2 "$rec" "PFP1 send-controls"
  case "$first" in error:io:*) : ;; *) then_failed "PFP1 send-controls resetSend1 is [$first], expected a typed io error" ;; esac
  case "$second" in error:io:*) : ;; *) then_failed "PFP1 send-controls resetSend2 is [$second], expected a typed io error" ;; esac
  check_field "$rec" resetSame 1 "PFP1 send-controls"
  check_field "$rec" connect6 ok "PFP1 send-controls"
  check_field "$rec" controlSend ok "PFP1 send-controls"
  check_field "$rec" controlClose ok "PFP1 send-controls"
  load_peer_record "$recf" "PFP1|peer|arm=send-controls|" \
    "busyLen busyOk closeHex releasedHex writeShutRecvHex resetHex controlHex done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" busyLen 16777216 "PFP1 send-controls peer"
  check_field "$peer_rec" busyOk 1 "PFP1 send-controls peer"
  check_field "$peer_rec" closeHex - "PFP1 send-controls peer"
  check_field "$peer_rec" releasedHex - "PFP1 send-controls peer"
  check_field "$peer_rec" writeShutRecvHex - "PFP1 send-controls peer"
  check_field "$peer_rec" resetHex "$(hex_of_text $'sync-marker\n')" "PFP1 send-controls peer"
  check_field "$peer_rec" controlHex "$(hex_of_text control-ok)" "PFP1 send-controls peer"
  check_field "$peer_rec" done 1 "PFP1 send-controls peer"
  printf 'PFP1 arm send-controls ok\n'
}

run_pfp2_behavior() {
  local port portf recf donef ack g1 g2 g3 g4 g5 g6 rec peer_rec first second
  # recv-suffix-eof
  portf="$tmp/pfp2-suffix.port"; recf="$tmp/pfp2-suffix.rec"; donef="$tmp/pfp2-suffix.done"
  g1="$tmp/pfp2-suffix.g1"; g2="$tmp/pfp2-suffix.g2"
  rm -f "$portf" "$recf" "$donef" "$g1" "$g2"
  mkfifo "$g1" "$g2" || setup_error "PFP2 recv-suffix-eof: could not create peer gates"
  start_peer_bg pfp2_suffix_peer.py "$portf" "$g1" "$g2" "$recf" "$donef"
  wait_file "$portf" "PFP2 recv-suffix-eof peer"
  port="$(read_port_file "$portf")"
  run_connless_driver pfp2-suffix pfp2 recv-suffix-eof "$port" "$g1" "$g2"
  wait_file "$donef" "PFP2 recv-suffix-eof peer done"
  wait_pid "$last_peer_pid" "PFP2 recv-suffix-eof peer"
  load_subject_record "$tmp/pfp2-suffix.out" PFP2 recv-suffix-eof
  rec="$SUBJECT_RECORD"
  check_field "$rec" connectBarrier ok "PFP2 recv-suffix-eof"
  check_field "$rec" firstNone none "PFP2 recv-suffix-eof"
  check_field "$rec" recv1 ok:some:6162 "PFP2 recv-suffix-eof"
  check_field "$rec" recv2 ok:some:6364 "PFP2 recv-suffix-eof"
  check_field "$rec" recv3 ok:some:65 "PFP2 recv-suffix-eof"
  check_field "$rec" recv4 ok:none "PFP2 recv-suffix-eof"
  check_field "$rec" recv5 ok:none "PFP2 recv-suffix-eof"
  check_field "$rec" recv6 ok:none "PFP2 recv-suffix-eof"
  check_field "$rec" closeBarrier ok "PFP2 recv-suffix-eof"
  check_field "$rec" controlConnect ok "PFP2 recv-suffix-eof"
  check_field "$rec" control1 ok:some:7a "PFP2 recv-suffix-eof"
  check_field "$rec" control2 ok:none "PFP2 recv-suffix-eof"
  check_field "$rec" controlClose ok "PFP2 recv-suffix-eof"
  load_peer_record "$recf" "PFP2|peer|arm=recv-suffix-eof|" "conn1Sent conn2Sent done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" conn1Sent 6162636465 "PFP2 recv-suffix-eof peer"
  check_field "$peer_rec" conn2Sent 7a "PFP2 recv-suffix-eof peer"
  check_field "$peer_rec" done 1 "PFP2 recv-suffix-eof peer"
  printf 'PFP2 arm recv-suffix-eof ok\n'

  # recv-busy-release
  portf="$tmp/pfp2-busy.port"; recf="$tmp/pfp2-busy.rec"; donef="$tmp/pfp2-busy.done"
  g1="$tmp/pfp2-busy.g1"; g2="$tmp/pfp2-busy.g2"
  rm -f "$portf" "$recf" "$donef" "$g1" "$g2"
  mkfifo "$g1" "$g2" || setup_error "PFP2 recv-busy-release: could not create peer gates"
  start_peer_bg pfp2_busy_peer.py "$portf" "$g1" "$g2" "$recf" "$donef"
  wait_file "$portf" "PFP2 recv-busy-release peer"
  port="$(read_port_file "$portf")"
  run_connless_driver pfp2-busy pfp2 recv-busy-release "$port" "$g1" "$g2"
  wait_file "$donef" "PFP2 recv-busy-release peer done"
  wait_pid "$last_peer_pid" "PFP2 recv-busy-release peer"
  load_subject_record "$tmp/pfp2-busy.out" PFP2 recv-busy-release
  rec="$SUBJECT_RECORD"
  check_field "$rec" connect ok "PFP2 recv-busy-release"
  check_field "$rec" entered 1 "PFP2 recv-busy-release"
  check_field "$rec" second "error:busy" "PFP2 recv-busy-release"
  check_field "$rec" send ok "PFP2 recv-busy-release"
  check_field "$rec" first ok:some:7265706c79 "PFP2 recv-busy-release"
  check_field "$rec" second2 ok:some:6e657874 "PFP2 recv-busy-release"
  check_field "$rec" close ok "PFP2 recv-busy-release"
  load_peer_record "$recf" "PFP2|peer|arm=recv-busy-release|" "recvHex recvLen done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" recvHex "$(hex_of_text duplex)" "PFP2 recv-busy-release peer"
  check_field "$peer_rec" recvLen 6 "PFP2 recv-busy-release peer"
  check_field "$peer_rec" done 1 "PFP2 recv-busy-release peer"
  printf 'PFP2 arm recv-busy-release ok\n'

  # recv-close
  portf="$tmp/pfp2-close.port"; recf="$tmp/pfp2-close.rec"; donef="$tmp/pfp2-close.done"
  rm -f "$portf" "$recf" "$donef"
  start_peer_bg pfp2_close_peer.py "$portf" "$recf" "$donef"
  wait_file "$portf" "PFP2 recv-close peer"
  port="$(read_port_file "$portf")"
  run_connless_driver pfp2-close pfp2 recv-close "$port"
  wait_file "$donef" "PFP2 recv-close peer done"
  wait_pid "$last_peer_pid" "PFP2 recv-close peer"
  load_subject_record "$tmp/pfp2-close.out" PFP2 recv-close
  rec="$SUBJECT_RECORD"
  check_field "$rec" connect ok "PFP2 recv-close"
  check_field "$rec" entered 1 "PFP2 recv-close"
  check_field "$rec" closeRole ok "PFP2 recv-close"
  check_field "$rec" first "error:closed" "PFP2 recv-close"
  check_field "$rec" after "error:closed" "PFP2 recv-close"
  check_field "$rec" closeAgain ok "PFP2 recv-close"
  load_peer_record "$recf" "PFP2|peer|arm=recv-close|" "bytesHex bytesLen eof done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" bytesHex - "PFP2 recv-close peer"
  check_field "$peer_rec" bytesLen 0 "PFP2 recv-close peer"
  check_field "$peer_rec" eof 1 "PFP2 recv-close peer"
  check_field "$peer_rec" done 1 "PFP2 recv-close peer"
  printf 'PFP2 arm recv-close ok\n'

  # recv-error
  portf="$tmp/pfp2-error.port"; recf="$tmp/pfp2-error.rec"; donef="$tmp/pfp2-error.done"
  ack="$tmp/pfp2-error.ack"
  rm -f "$portf" "$recf" "$donef" "$ack"
  mkfifo "$ack" || setup_error "PFP2 recv-error: could not create the reset ack fifo"
  start_peer_bg pfp2_error_peer.py "$portf" "$ack" "$recf" "$donef"
  wait_file "$portf" "PFP2 recv-error peer"
  port="$(read_port_file "$portf")"
  run_connless_driver pfp2-error pfp2 recv-error "$port" "$ack"
  wait_file "$donef" "PFP2 recv-error peer done"
  wait_pid "$last_peer_pid" "PFP2 recv-error peer"
  load_subject_record "$tmp/pfp2-error.out" PFP2 recv-error
  rec="$SUBJECT_RECORD"
  check_field "$rec" connectReset ok "PFP2 recv-error"
  check_field "$rec" resetAck reset "PFP2 recv-error"
  bind_field first first "$rec" "PFP2 recv-error"
  bind_field second second "$rec" "PFP2 recv-error"
  case "$first" in error:io:* | error:closed) : ;; *) then_failed "PFP2 recv-error first is [$first], expected a typed io or closed error" ;; esac
  case "$second" in error:io:* | error:closed) : ;; *) then_failed "PFP2 recv-error second is [$second], expected a typed io or closed error" ;; esac
  check_field "$rec" same 1 "PFP2 recv-error"
  check_field "$rec" controlConnect ok "PFP2 recv-error"
  check_field "$rec" control1 ok:some:6f6b "PFP2 recv-error"
  check_field "$rec" control2 ok:none "PFP2 recv-error"
  check_field "$rec" controlClose ok "PFP2 recv-error"
  load_peer_record "$recf" "PFP2|peer|arm=recv-error|" "resetSent controlHex done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" resetSent 1 "PFP2 recv-error peer"
  check_field "$peer_rec" controlHex 6f6b "PFP2 recv-error peer"
  check_field "$peer_rec" done 1 "PFP2 recv-error peer"
  printf 'PFP2 arm recv-error ok\n'

  # recv-controlled
  portf="$tmp/pfp2-ctl.port"; recf="$tmp/pfp2-ctl.rec"; donef="$tmp/pfp2-ctl.done"
  g1="$tmp/pfp2-ctl.g1"; g2="$tmp/pfp2-ctl.g2"; g3="$tmp/pfp2-ctl.g3"
  g4="$tmp/pfp2-ctl.g4"; g5="$tmp/pfp2-ctl.g5"; g6="$tmp/pfp2-ctl.g6"
  rm -f "$portf" "$recf" "$donef" "$g1" "$g2" "$g3" "$g4" "$g5" "$g6"
  mkfifo "$g1" "$g2" "$g3" "$g4" "$g5" "$g6" ||
    setup_error "PFP2 recv-controlled: could not create peer gates"
  start_peer_bg pfp2_controlled_peer.py "$portf" "$g1" "$g2" "$g3" "$g4" "$g5" "$g6" "$recf" "$donef"
  wait_file "$portf" "PFP2 recv-controlled peer"
  port="$(read_port_file "$portf")"
  run_connless_driver pfp2-ctl pfp2 recv-controlled "$port" "$g1" "$g2" "$g3" "$g4" "$g5" "$g6"
  wait_file "$donef" "PFP2 recv-controlled peer done"
  wait_pid "$last_peer_pid" "PFP2 recv-controlled peer"
  load_subject_record "$tmp/pfp2-ctl.out" PFP2 recv-controlled
  rec="$SUBJECT_RECORD"
  check_field "$rec" stopConnect ok "PFP2 recv-controlled"
  check_field "$rec" preStopNone none "PFP2 recv-controlled"
  check_field "$rec" stopRecv ok:some:5a "PFP2 recv-controlled"
  check_field "$rec" stopClose ok "PFP2 recv-controlled"
  check_field "$rec" deadlineConnect ok "PFP2 recv-controlled"
  check_field "$rec" deadlineResult "error:deadline" "PFP2 recv-controlled"
  check_field "$rec" deadlineAdvanced 1 "PFP2 recv-controlled"
  check_field "$rec" deadlineRecv ok:some:59 "PFP2 recv-controlled"
  check_field "$rec" deadlineClose ok "PFP2 recv-controlled"
  check_field "$rec" sizedConnect ok "PFP2 recv-controlled"
  check_field "$rec" sizedResult "some:some:6162" "PFP2 recv-controlled"
  check_field "$rec" sizedNext ok:some:6364 "PFP2 recv-controlled"
  check_field "$rec" sizedClose ok "PFP2 recv-controlled"
  check_field "$rec" foundConnect ok "PFP2 recv-controlled"
  check_field "$rec" foundResult "found:68656c6c6f0d0a" "PFP2 recv-controlled"
  check_field "$rec" foundNext ok:some:72657374 "PFP2 recv-controlled"
  check_field "$rec" foundClose ok "PFP2 recv-controlled"
  check_field "$rec" cappedConnect ok "PFP2 recv-controlled"
  check_field "$rec" cappedResult capped "PFP2 recv-controlled"
  check_field "$rec" cappedNext ok:some:616263646566 "PFP2 recv-controlled"
  check_field "$rec" cappedClose ok "PFP2 recv-controlled"
  check_field "$rec" eofConnect ok "PFP2 recv-controlled"
  check_field "$rec" eofResult "eof:7461696c" "PFP2 recv-controlled"
  check_field "$rec" eofClose ok "PFP2 recv-controlled"
  check_field "$rec" emptyConnect ok "PFP2 recv-controlled"
  check_field "$rec" emptyResult "found:-" "PFP2 recv-controlled"
  check_field "$rec" maxZeroResult capped "PFP2 recv-controlled"
  check_field "$rec" emptyClose ok "PFP2 recv-controlled"
  load_peer_record "$recf" "PFP2|peer|arm=recv-controlled|" "conns done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" conns 7 "PFP2 recv-controlled peer"
  check_field "$peer_rec" done 1 "PFP2 recv-controlled peer"
  printf 'PFP2 arm recv-controlled ok\n'
}

run_pfp4_behavior() {
  local port1 port2 portf recf donef rec peer_rec v f1 v1 v2
  owner_refusal_detector_selftest

  # exchange
  portf="$tmp/pfp4-exchange.port"; recf="$tmp/pfp4-exchange.rec"; donef="$tmp/pfp4-exchange.done"
  rm -f "$portf" "$recf" "$donef"
  start_peer_bg pfp4_exchange_peer.py "$portf" "$recf" "$donef" exchange resp2
  wait_file "$portf" "PFP4 exchange peer"
  port1="$(read_port_file "$portf")"
  local routef="$tmp/pfp4-exchange.route"
  rm -f "$routef"
  run_conn_driver pfp4-exchange "$routef" pfp4 exchange "$routef" "$port1"
  wait_file "$donef" "PFP4 exchange peer done"
  wait_pid "$last_peer_pid" "PFP4 exchange peer"
  load_subject_record "$tmp/pfp4-exchange.out" PFP4 exchange
  rec="$SUBJECT_RECORD"
  bind_field v ownerTid "$rec" "PFP4 exchange"
  bind_field v1 metric0Tid "$rec" "PFP4 exchange"
  expect_num_eq "$v" "$v1" "PFP4 exchange ownerTid vs metric0Tid" "$rec"
  check_field "$rec" connect ok "PFP4 exchange"
  check_field "$rec" openSession ok "PFP4 exchange"
  check_field "$rec" openStream ok "PFP4 exchange"
  check_field "$rec" requestBody ok "PFP4 exchange"
  check_field "$rec" pump1 ok:some:6162 "PFP4 exchange"
  check_field "$rec" pump2 ok:some:6364 "PFP4 exchange"
  check_field "$rec" pump3 ok:none "PFP4 exchange"
  check_field "$rec" sourceCloseCount 1 "PFP4 exchange"
  check_field "$rec" responseBody ok "PFP4 exchange"
  check_field "$rec" resp1 ok:some:7265737032 "PFP4 exchange"
  check_field "$rec" resp2 ok:none "PFP4 exchange"
  check_field "$rec" resp3 ok:none "PFP4 exchange"
  check_field "$rec" closeStream ok "PFP4 exchange"
  check_field "$rec" closeStream2 ok "PFP4 exchange"
  check_field "$rec" closeSession ok "PFP4 exchange"
  check_field "$rec" closeSession2 ok "PFP4 exchange"
  load_peer_record "$recf" "PFP4|peer|arm=exchange|" "reqHex reqLen done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" reqHex 61626364 "PFP4 exchange peer"
  check_field "$peer_rec" reqLen 4 "PFP4 exchange peer"
  check_field "$peer_rec" done 1 "PFP4 exchange peer"
  printf 'PFP4 arm exchange ok\n'

  # teardown
  local cp="$tmp/pfp4-clean.port" cr="$tmp/pfp4-clean.rec" cd="$tmp/pfp4-clean.done"
  local dp="$tmp/pfp4-dirty.port" dr="$tmp/pfp4-dirty.rec" dd="$tmp/pfp4-dirty.done"
  rm -f "$cp" "$cr" "$cd" "$dp" "$dr" "$dd"
  start_peer_bg pfp4_exchange_peer.py "$cp" "$cr" "$cd" teardown-clean resp
  local clean_pid=$last_peer_pid
  start_peer_bg pfp4_dirty_peer.py "$dp" "$dr" "$dd"
  local dirty_pid=$last_peer_pid
  wait_file "$cp" "PFP4 teardown clean peer"
  wait_file "$dp" "PFP4 teardown dirty peer"
  port1="$(read_port_file "$cp")"
  port2="$(read_port_file "$dp")"
  run_connless_driver pfp4-teardown pfp4 teardown "$port1" "$port2"
  wait_file "$cd" "PFP4 teardown clean peer done"
  wait_file "$dd" "PFP4 teardown dirty peer done"
  wait_pid "$clean_pid" "PFP4 teardown clean peer"
  wait_pid "$dirty_pid" "PFP4 teardown dirty peer"
  load_subject_record "$tmp/pfp4-teardown.out" PFP4 teardown
  rec="$SUBJECT_RECORD"
  check_field "$rec" cleanConnect ok "PFP4 teardown"
  check_field "$rec" cleanOpenSession ok "PFP4 teardown"
  check_field "$rec" cleanOpenStream ok "PFP4 teardown"
  check_field "$rec" cleanPump1 ok:some:726571 "PFP4 teardown"
  check_field "$rec" cleanPump2 ok:none "PFP4 teardown"
  check_field "$rec" cleanResponseBody ok "PFP4 teardown"
  check_field "$rec" cleanResp1 ok:some:72657370 "PFP4 teardown"
  check_field "$rec" cleanResp2 ok:none "PFP4 teardown"
  check_field "$rec" cleanCloseStream1 ok "PFP4 teardown"
  check_field "$rec" cleanOpenStream2 ok "PFP4 teardown"
  check_field "$rec" cleanCloseStream2 ok "PFP4 teardown"
  check_field "$rec" cleanCloseStream2Again ok "PFP4 teardown"
  check_field "$rec" cleanCloseStream1Again ok "PFP4 teardown"
  check_field "$rec" cleanCloseSession ok "PFP4 teardown"
  check_field "$rec" cleanCloseSessionAgain ok "PFP4 teardown"
  check_field "$rec" cleanClosedClientSend "error:closed" "PFP4 teardown"
  check_field "$rec" dirtyConnect ok "PFP4 teardown"
  check_field "$rec" dirtyOpenSession ok "PFP4 teardown"
  check_field "$rec" dirtyOpenStream ok "PFP4 teardown"
  check_field "$rec" dirtyPumpEntered 1 "PFP4 teardown"
  check_field "$rec" dirtyPumpBusy "error:busy" "PFP4 teardown"
  check_field "$rec" dirtyPump1 ok:some:6368756e6b "PFP4 teardown"
  check_field "$rec" dirtyResponseBody ok "PFP4 teardown"
  check_field "$rec" dirtyRespEntered 1 "PFP4 teardown"
  check_field "$rec" dirtyRespBusy "error:busy" "PFP4 teardown"
  check_field "$rec" dirtyRespCloseBusy "error:busy" "PFP4 teardown"
  check_field "$rec" dirtyCancel1 ok "PFP4 teardown"
  check_field "$rec" dirtyRespAfterCancel "error:closed" "PFP4 teardown"
  check_field "$rec" dirtyCancel2 ok "PFP4 teardown"
  check_field "$rec" dirtyCloseStream ok "PFP4 teardown"
  check_field "$rec" dirtyCancelAfterClose "error:closed" "PFP4 teardown"
  check_field "$rec" dirtyCloseStreamAgain ok "PFP4 teardown"
  check_field "$rec" dirtyOpenStreamClosed "error:closed" "PFP4 teardown"
  check_field "$rec" dirtySessionClose ok "PFP4 teardown"
  check_field "$rec" dirtySessionCloseAgain ok "PFP4 teardown"
  check_field "$rec" dirtyClosedClientSend "error:closed" "PFP4 teardown"
  check_field "$rec" dirtySourceCloseCount 1 "PFP4 teardown"
  check_field "$rec" dirtySourceNextCount 1 "PFP4 teardown"
  load_peer_record "$cr" "PFP4|peer|arm=teardown-clean|" "reqHex reqLen done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" reqHex 726571 "PFP4 teardown clean peer"
  check_field "$peer_rec" reqLen 3 "PFP4 teardown clean peer"
  check_field "$peer_rec" done 1 "PFP4 teardown clean peer"
  load_peer_record "$dr" "PFP4|peer|arm=teardown-dirty|" "recvHex recvLen eof done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" recvHex 6368756e6b "PFP4 teardown dirty peer"
  check_field "$peer_rec" recvLen 5 "PFP4 teardown dirty peer"
  check_field "$peer_rec" eof 1 "PFP4 teardown dirty peer"
  check_field "$peer_rec" done 1 "PFP4 teardown dirty peer"
  printf 'PFP4 arm teardown ok\n'

  # owner-refusal
  portf="$tmp/pfp4-refusal.port"; recf="$tmp/pfp4-refusal.rec"; donef="$tmp/pfp4-refusal.done"
  rm -f "$portf" "$recf" "$donef"
  start_peer_bg pfp4_exchange_peer.py "$portf" "$recf" "$donef" owner-refusal owner-resp
  wait_file "$portf" "PFP4 owner-refusal peer"
  port1="$(read_port_file "$portf")"
  run_connless_driver pfp4-refusal pfp4 owner-refusal "$port1"
  wait_file "$donef" "PFP4 owner-refusal peer done"
  wait_pid "$last_peer_pid" "PFP4 owner-refusal peer"
  load_subject_record "$tmp/pfp4-refusal.out" PFP4 owner-refusal
  rec="$SUBJECT_RECORD"
  bind_field v ownerTid "$rec" "PFP4 owner-refusal"
  bind_field v1 metric0Tid "$rec" "PFP4 owner-refusal"
  local worker1 foreignTid
  bind_field worker1 worker1Tid "$rec" "PFP4 owner-refusal"
  bind_field foreignTid foreignBodyTid "$rec" "PFP4 owner-refusal"
  require_decimal "$worker1" "PFP4 owner-refusal worker1Tid" "$rec"
  require_decimal "$foreignTid" "PFP4 owner-refusal foreignBodyTid" "$rec"
  expect_num_eq "$foreignTid" "$worker1" "PFP4 owner-refusal foreign body tid vs worker1" "$rec"
  expect_num_ne "$foreignTid" "$v" "PFP4 owner-refusal foreign body tid vs owner" "$rec"
  check_field "$rec" connect ok "PFP4 owner-refusal"
  check_field "$rec" openSession ok "PFP4 owner-refusal"
  check_field "$rec" openStream ok "PFP4 owner-refusal"
  check_field "$rec" requestBody ok "PFP4 owner-refusal"
  check_field "$rec" responseBody ok "PFP4 owner-refusal"
  check_field "$rec" foreignSettlement completed "PFP4 owner-refusal"
  check_field "$rec" foreignSourceNextCount 0 "PFP4 owner-refusal"
  check_field "$rec" foreignSourceCloseCount 0 "PFP4 owner-refusal"
  local op field
  while IFS='|' read -r field op; do
    [ -n "$field" ] || continue
    bind_field f1 "$field" "$rec" "PFP4 owner-refusal"
    owner_refusal_expect "$f1" "$op" ||
      then_failed "PFP4 owner-refusal $field is [$f1], expected exact refusal for $op" "record: [$rec]"
  done <<'REFUSAL_FIELDS'
fSend|PinnedClient.send
fSendAll|PinnedClient.sendAll
fRecv|PinnedClient.recv
fRecvQ|PinnedClient.recv?
fRecvUntilQ|PinnedClient.recvUntil?
fRecvSizedQ|PinnedClient.recvSized?
fClose|PinnedClient.close
fOpenSession|PinnedClient.openSession
fOpenStream|ClientSession.openStream
fSessionClose|ClientSession.close
fRequestBody|StreamHandle.requestBody
fResponseBody|StreamHandle.responseBody
fRequestNext|StreamHandle.requestBody.next
fRequestClose|StreamHandle.requestBody.close
fResponseNext|StreamHandle.responseBody.next
fResponseClose|StreamHandle.responseBody.close
fPumpRequest|StreamHandle.pumpRequest
fFinishRequest|StreamHandle.finishRequest
fCancel|StreamHandle.cancel
fCloseStream|StreamHandle.close
REFUSAL_FIELDS
  bind_field f1 fFinish "$rec" "PFP4 owner-refusal"
  expect_eq "$f1" "error:stream:io:$(owner_refusal_msg PinnedClient.finish)" \
    "PFP4 owner-refusal fFinish" "$rec"
  check_field "$rec" ownerPump1 ok:some:6f776e65722d726571 "PFP4 owner-refusal"
  check_field "$rec" ownerPump2 ok:none "PFP4 owner-refusal"
  check_field "$rec" ownerResp1 ok:some:6f776e65722d72657370 "PFP4 owner-refusal"
  check_field "$rec" ownerResp2 ok:none "PFP4 owner-refusal"
  check_field "$rec" ownerCloseStream ok "PFP4 owner-refusal"
  check_field "$rec" ownerCloseSession ok "PFP4 owner-refusal"
  check_field "$rec" ownerSourceCloseCount 1 "PFP4 owner-refusal"
  check_field "$rec" unboundConnect "error:io:$(connect_no_owner_msg)" "PFP4 owner-refusal"
  check_field "$rec" unboundMatch 1 "PFP4 owner-refusal"
  load_peer_record "$recf" "PFP4|peer|arm=owner-refusal|" "reqHex reqLen done"
  peer_rec="$PEER_RECORD"
  check_field "$peer_rec" reqHex "$(hex_of_text owner-req)" "PFP4 owner-refusal peer"
  check_field "$peer_rec" reqLen 9 "PFP4 owner-refusal peer"
  check_field "$peer_rec" done 1 "PFP4 owner-refusal peer"
  printf 'PFP4 arm owner-refusal ok\n'
}

# --- new scenario callgrind measurements ---------------------------------------------------------

write_queries() {
  printf 'total\tlean_alloc_closure\n'
  printf 'total\tpfp3_absent_symbol\n'
  local s
  for s in "$@"; do printf 'total\t%s\n' "$s"; done
}

run_new_measure() {
  local tag="$1" mode="$2" n0="$3" n100="$4" peer_mode="$5"
  local portf="$tmp/$tag.port" recf="$tmp/$tag.peer.rec" donef="$tmp/$tag.peer.done"
  local cg0="$tmp/cg-$tag-$n0.out" cg1="$tmp/cg-$tag-$n100.out"
  local out0="$tmp/measure-$tag-$n0.out" out1="$tmp/measure-$tag-$n100.out"
  local err0="$tmp/measure-$tag-$n0.err" err1="$tmp/measure-$tag-$n100.err"
  local parsed0="$tmp/cg-$tag-$n0.parsed" parsed1="$tmp/cg-$tag-$n100.parsed"
  local port rc peer_pid
  rm -f "$portf" "$recf" "$donef" "$cg0" "$cg1" "$out0" "$out1" "$parsed0" "$parsed1"
  start_peer_bg pfp_simple_peer.py "$portf" "$recf" "$donef" "$peer_mode" "$n0"
  peer_pid="$last_peer_pid"
  wait_file "$portf" "measurement $tag peer"
  port="$(read_port_file "$portf")"
  timeout "$MEASURE_WATCHDOG" valgrind --tool=callgrind --quiet --callgrind-out-file="$cg0" \
    "$tmp/driver" measure-pfp "$mode" "$n0" "$port" >"$out0" 2>"$err0"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "callgrind measurement $tag N=$n0 exited $rc" \
      "$(tail -n 20 "$out0" 2>/dev/null)" "$(tail -n 20 "$err0" 2>/dev/null)"
  fi
  [ -s "$cg0" ] || setup_error "callgrind produced no dump for $tag N=$n0"
  load_pfp_measure_record "$out0" "$mode" "$n0"
  cg_parse_file "$cg0" "$tmp/cg-queries" "$parsed0"
  cg_get "$parsed0" pfp3_absent_symbol
  [ "$CG_VALUE" = "0" ] || setup_error "callgrind absent-symbol control $tag N=$n0 read $CG_VALUE, expected 0"
  NEW_PARSED["$tag:$n0"]="$parsed0"
  wait_file "$donef" "measurement $tag peer done"
  wait_pid "$peer_pid" "measurement $tag peer"

  rm -f "$portf" "$recf" "$donef" "$cg1" "$out1" "$parsed1"
  start_peer_bg pfp_simple_peer.py "$portf" "$recf" "$donef" "$peer_mode" "$n100"
  peer_pid="$last_peer_pid"
  wait_file "$portf" "measurement $tag peer $n100"
  port="$(read_port_file "$portf")"
  timeout "$MEASURE_WATCHDOG" valgrind --tool=callgrind --quiet --callgrind-out-file="$cg1" \
    "$tmp/driver" measure-pfp "$mode" "$n100" "$port" >"$out1" 2>"$err1"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "callgrind measurement $tag N=$n100 exited $rc" \
      "$(tail -n 20 "$out1" 2>/dev/null)" "$(tail -n 20 "$err1" 2>/dev/null)"
  fi
  [ -s "$cg1" ] || setup_error "callgrind produced no dump for $tag N=$n100"
  load_pfp_measure_record "$out1" "$mode" "$n100"
  cg_parse_file "$cg1" "$tmp/cg-queries" "$parsed1"
  cg_get "$parsed1" pfp3_absent_symbol
  [ "$CG_VALUE" = "0" ] || setup_error "callgrind absent-symbol control $tag N=$n100 read $CG_VALUE, expected 0"
  NEW_PARSED["$tag:$n100"]="$parsed1"
  wait_file "$donef" "measurement $tag peer done"
  wait_pid "$peer_pid" "measurement $tag peer"
}

get_slope() {
  local tag="$1" n0="$2" n100="$3" sym="$4" p0 p1 a b
  p0="${NEW_PARSED[$tag:$n0]}"
  p1="${NEW_PARSED[$tag:$n100]}"
  [ -n "$p0" ] || setup_error "missing parsed callgrind dump for $tag N=$n0"
  [ -n "$p1" ] || setup_error "missing parsed callgrind dump for $tag N=$n100"
  cg_get "$p0" "$sym"; a="$CG_VALUE"
  cg_get "$p1" "$sym"; b="$CG_VALUE"
  require_decimal "$a" "callgrind $tag $sym N=$n0 count"
  require_decimal "$b" "callgrind $tag $sym N=$n100 count"
  SLOPE_N0="$a"
  SLOPE_N100="$b"
  SLOPE=$(( b - a ))
}

sum_slopes() {
  local tag="$1" n0="$2" n100="$3"
  shift 3
  local total=0 sym
  for sym in "$@"; do
    get_slope "$tag" "$n0" "$n100" "$sym"
    total=$(( total + SLOPE ))
  done
  SLOPE="$total"
}

slope_row() {
  local pfx="$1" tag="$2" n0="$3" n100="$4" sym="$5"
  get_slope "$tag" "$n0" "$n100" "$sym"
  printf '%s-slope|tag=%s|symbol=%s|n0=%s|n100=%s|slope=%s\n' \
    "$pfx" "$tag" "$sym" "$SLOPE_N0" "$SLOPE_N100" "$SLOPE"
}

CHECK_FAILURES=()
check_slope_eq() {
  local what="$1" actual="$2" expected="$3"
  if [ "$actual" -ne "$expected" ]; then
    CHECK_FAILURES+=("$what slope $actual != $expected")
  fi
}

check_slope_between() {
  local what="$1" actual="$2" lo="$3" hi="$4"
  if [ "$actual" -lt "$lo" ] || [ "$actual" -gt "$hi" ]; then
    CHECK_FAILURES+=("$what slope $actual outside [$lo, $hi]")
  fi
}

finish_checks() {
  local pfx="$1" what="$2"
  if [ "${#CHECK_FAILURES[@]}" -ne 0 ]; then
    local msg="${CHECK_FAILURES[0]}" i
    for ((i = 1; i < ${#CHECK_FAILURES[@]}; i++)); do
      msg="$msg; ${CHECK_FAILURES[$i]}"
    done
    then_failed "$pfx $what: $msg"
  fi
}

print_control_symbol() {
  local pfx="$1" mode="$2"
  local p0="${CG_PARSED[control_retbind_0]}" p1="${CG_PARSED[control_retbind_100]}"
  local a b d
  cg_get "$p0" "$PFP3_POS_SYMBOL"; a="$CG_VALUE"
  cg_get "$p1" "$PFP3_POS_SYMBOL"; b="$CG_VALUE"
  require_decimal "$a" "$pfx control-retbind positive symbol N=0"
  require_decimal "$b" "$pfx control-retbind positive symbol N=100"
  d=$(( b - a ))
  printf '%s-symctl|tag=control-retbind|symbol=%s|n0=%s|n100=%s|slope=%s|expected=100\n' \
    "$pfx" "$PFP3_POS_SYMBOL" "$a" "$b" "$d"
  if [ "$d" -ne 100 ]; then
    setup_error "$pfx positive symbol-detector control $PFP3_POS_SYMBOL read slope $d, expected 100" \
      "N=0 $a, N=100 $b"
  fi
}

readonly -a PFP1_QUERY_SYMBOLS=(
  "np_ctx_owner_try_write"
  "np_ctx_owner_try_writev"
  "np_uv_ctx_write_t"
  "np_uv_ctx_writev_t"
  "lp_leanin_LeanIn_Runtime_Io_send"
  "lp_leanin_LeanIn_Runtime_Io_sendAll"
  "lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal"
  "lp_leanin_LeanIn_Runtime_Io_send___lam__0"
  "lp_leanin_LeanIn_Runtime_Io_send___lam__1"
  "lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal___lam__0"
  "lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal___lam__1"
  "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_freshTicket"
  "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_freshTicket___boxed"
  "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_withdrawRawTicket"
  "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_tryRegisterRawCtx"
  "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_register"
  "lp_leanin_LeanIn_Task_Join_new___redArg"
  "lp_leanin_LeanIn_Task_Join_new___boxed"
  "lp_leanin_LeanIn_Task_Cancel_new"
  "lp_leanin_LeanIn_Task_Cancel_new___boxed"
  "l_Std_Mutex_new___redArg"
  "lean_io_basemutex_new"
  "$PFP3_POS_SYMBOL"
)

readonly -a PFP2_QUERY_SYMBOLS=(
  "np_ctx_owner_read_buffered"
  "lp_leanin_LeanIn_Task_Join_new___redArg"
  "lp_leanin_LeanIn_Task_Join_new___boxed"
  "lp_leanin_LeanIn_Task_Cancel_new"
  "lp_leanin_LeanIn_Task_Cancel_new___boxed"
  "lp_leanin_LeanIn_Task_Async_spawn"
  "lp_leanin_LeanIn_Task_Async_spawn___redArg"
  "lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2"
  "lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2___boxed"
  "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_recvCore"
  "lp_leanin_LeanIn_Runtime_Io_recv"
  "lp_leanin_LeanIn_Runtime_Leaf_race"
  "lp_leanin_LeanIn_Runtime_Leaf_race___redArg"
  "lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3"
  "lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3___boxed"
  "$PFP3_POS_SYMBOL"
)

readonly -a PFP4_QUERY_SYMBOLS=(
  "lp_leanin_LeanIn_Runtime_Pinned_awaitTask"
  "lp_leanin_LeanIn_Runtime_Pinned_awaitTask___redArg"
  "l_Std_Mutex_new___redArg"
  "lean_io_basemutex_new"
  "np_owner_lane_cell_new"
  "np_owner_lane_cell_mark_on_publish"
  "np_owner_lane_cell_get"
  "np_owner_lane_cell_set"
  "np_owner_lane_cell_swap"
  "np_owner_lane_cell_destroy"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx___redArg"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx___redArg___lam__0"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx___redArg___lam__0___boxed"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__0"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__0___boxed"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__1"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__1___boxed"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__2"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__2___boxed"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_requireOwnerP"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_ownerHere_x3f"
  "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_ownerHere_x3f___boxed"
  "lp_leanin_LeanIn_Sched_Executor_OwnerStop_firesOnRegisteredLane_x3f"
  "lp_leanin_LeanIn_Sched_Executor_OwnerStop_firesOnRegisteredLane_x3f___redArg"
  "lp_leanin_LeanIn_Sched_Executor_OwnerStop_firesOnRegisteredLane_x3f___boxed"
  "lp_leanin_LeanIn_Sched_LaneProvenance_classify"
  "$PFP3_POS_SYMBOL"
)

assert_pfp1_measurements() {
  local sym
  write_queries "${PFP1_QUERY_SYMBOLS[@]}" >"$tmp/cg-queries"
  run_new_measure pfp1-send-full send-full 0 100 drain
  run_new_measure pfp1-sendall-full sendall-full 0 100 drain
  run_measure control_retbind_0 control-retbind 0
  run_measure control_retbind_100 control-retbind 100
  print_control_symbol PFP1 control-retbind
  for sym in "${PFP1_QUERY_SYMBOLS[@]}"; do
    slope_row PFP1 pfp1-send-full 0 100 "$sym"
  done
  for sym in "${PFP1_QUERY_SYMBOLS[@]}"; do
    slope_row PFP1 pfp1-sendall-full 0 100 "$sym"
  done
  CHECK_FAILURES=()
  get_slope pfp1-send-full 0 100 np_ctx_owner_try_write
  check_slope_eq "send-full owner_try_write" "$SLOPE" 100
  get_slope pfp1-send-full 0 100 np_ctx_owner_try_writev
  check_slope_eq "send-full owner_try_writev" "$SLOPE" 0
  get_slope pfp1-sendall-full 0 100 np_ctx_owner_try_writev
  check_slope_eq "sendall-full owner_try_writev" "$SLOPE" 100
  get_slope pfp1-sendall-full 0 100 np_ctx_owner_try_write
  check_slope_eq "sendall-full owner_try_write" "$SLOPE" 0
  for mode in pfp1-send-full pfp1-sendall-full; do
    for sym in \
      "lp_leanin_LeanIn_Task_Join_new___redArg" \
      "lp_leanin_LeanIn_Task_Join_new___boxed" \
      "np_uv_ctx_write_t" \
      "np_uv_ctx_writev_t" \
      "lp_leanin_LeanIn_Runtime_Io_send" \
      "lp_leanin_LeanIn_Runtime_Io_sendAll" \
      "lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal" \
      "lp_leanin_LeanIn_Runtime_Io_send___lam__0" \
      "lp_leanin_LeanIn_Runtime_Io_send___lam__1" \
      "lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal___lam__0" \
      "lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal___lam__1" \
      "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_freshTicket" \
      "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_freshTicket___boxed" \
      "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_withdrawRawTicket" \
      "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_tryRegisterRawCtx" \
      "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_register"; do
      get_slope "$mode" 0 100 "$sym"
      check_slope_eq "$mode $sym" "$SLOPE" 0
    done
  done
  finish_checks PFP1 "callgrind assertion"
}

assert_pfp2_measurements() {
  local sym
  write_queries "${PFP2_QUERY_SYMBOLS[@]}" >"$tmp/cg-queries"
  run_new_measure pfp2-recv-eof recv-eof 0 100 halfclose
  run_new_measure pfp2-recv-suffix recv-suffix 0 100 suffix
  run_new_measure pfp2-recv-wait recv-wait 0 1 wait
  run_measure control_retbind_0 control-retbind 0
  run_measure control_retbind_100 control-retbind 100
  print_control_symbol PFP2 control-retbind
  for sym in "${PFP2_QUERY_SYMBOLS[@]}"; do
    slope_row PFP2 pfp2-recv-eof 0 100 "$sym"
  done
  for sym in "${PFP2_QUERY_SYMBOLS[@]}"; do
    slope_row PFP2 pfp2-recv-suffix 0 100 "$sym"
  done
  for sym in "${PFP2_QUERY_SYMBOLS[@]}"; do
    slope_row PFP2 pfp2-recv-wait 0 1 "$sym"
  done
  CHECK_FAILURES=()
  get_slope pfp2-recv-eof 0 100 np_ctx_owner_read_buffered
  check_slope_eq "recv-eof owner_read_buffered" "$SLOPE" 100
  for sym in \
    "lp_leanin_LeanIn_Task_Join_new___redArg" \
    "lp_leanin_LeanIn_Task_Join_new___boxed" \
    "lp_leanin_LeanIn_Task_Cancel_new" \
    "lp_leanin_LeanIn_Task_Cancel_new___boxed" \
    "lp_leanin_LeanIn_Task_Async_spawn" \
    "lp_leanin_LeanIn_Task_Async_spawn___redArg" \
    "lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2" \
    "lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2___boxed" \
    "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_recvCore" \
    "lp_leanin_LeanIn_Runtime_Io_recv" \
    "lp_leanin_LeanIn_Runtime_Leaf_race" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3___boxed"; do
    get_slope pfp2-recv-eof 0 100 "$sym"
    check_slope_eq "recv-eof $sym" "$SLOPE" 0
  done
  get_slope pfp2-recv-suffix 0 100 np_ctx_owner_read_buffered
  check_slope_eq "recv-suffix owner_read_buffered" "$SLOPE" 0
  sum_slopes pfp2-recv-suffix 0 100 \
    "lp_leanin_LeanIn_Task_Join_new___redArg" "lp_leanin_LeanIn_Task_Join_new___boxed"
  check_slope_between "recv-suffix join family" "$SLOPE" -1 1
  for sym in \
    "lp_leanin_LeanIn_Task_Cancel_new" \
    "lp_leanin_LeanIn_Task_Cancel_new___boxed" \
    "lp_leanin_LeanIn_Task_Async_spawn" \
    "lp_leanin_LeanIn_Task_Async_spawn___redArg" \
    "lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2" \
    "lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2___boxed" \
    "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_recvCore" \
    "lp_leanin_LeanIn_Runtime_Io_recv" \
    "lp_leanin_LeanIn_Runtime_Leaf_race" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3___boxed"; do
    get_slope pfp2-recv-suffix 0 100 "$sym"
    check_slope_eq "recv-suffix $sym" "$SLOPE" 0
  done
  get_slope pfp2-recv-wait 0 1 np_ctx_owner_read_buffered
  check_slope_eq "recv-wait owner_read_buffered" "$SLOPE" 1
  sum_slopes pfp2-recv-wait 0 1 \
    "lp_leanin_LeanIn_Task_Join_new___redArg" "lp_leanin_LeanIn_Task_Join_new___boxed"
  check_slope_eq "recv-wait join family" "$SLOPE" 3
  sum_slopes pfp2-recv-wait 0 1 \
    "lp_leanin_LeanIn_Task_Cancel_new" "lp_leanin_LeanIn_Task_Cancel_new___boxed"
  check_slope_eq "recv-wait cancel family" "$SLOPE" 0
  sum_slopes pfp2-recv-wait 0 1 \
    "lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2" \
    "lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2___boxed"
  check_slope_eq "recv-wait spawn invoked family" "$SLOPE" 1
  get_slope pfp2-recv-wait 0 1 "lp_leanin_LeanIn_Task_Async_spawn"
  check_slope_eq "recv-wait spawn top" "$SLOPE" 0
  get_slope pfp2-recv-wait 0 1 "lp_leanin_LeanIn_Task_Async_spawn___redArg"
  check_slope_eq "recv-wait spawn redArg" "$SLOPE" 0
  for sym in \
    "lp_leanin_LeanIn_Runtime_Leaf_race" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3" \
    "lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3___boxed"; do
    get_slope pfp2-recv-wait 0 1 "$sym"
    check_slope_eq "recv-wait $sym" "$SLOPE" 0
  done
  get_slope pfp2-recv-wait 0 1 "lp_leanin_LeanIn_Runtime_Io_recv"
  check_slope_eq "recv-wait Io_recv" "$SLOPE" 1
  get_slope pfp2-recv-wait 0 1 "lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_recvCore"
  check_slope_eq "recv-wait Io_recvCore" "$SLOPE" 0
  finish_checks PFP2 "callgrind assertion"
}

assert_pfp4_measurements() {
  local sym
  write_queries "${PFP4_QUERY_SYMBOLS[@]}" >"$tmp/cg-queries"
  run_new_measure pfp4-pure-gates pure-gates 0 100 drain
  run_measure control_retbind_0 control-retbind 0
  run_measure control_retbind_100 control-retbind 100
  print_control_symbol PFP4 control-retbind
  for sym in "${PFP4_QUERY_SYMBOLS[@]}"; do
    slope_row PFP4 pfp4-pure-gates 0 100 "$sym"
  done
  CHECK_FAILURES=()
  get_slope pfp4-pure-gates 0 100 "lp_leanin_LeanIn_Runtime_Pinned_awaitTask"
  check_slope_eq "pure-gates awaitTask top" "$SLOPE" 0
  get_slope pfp4-pure-gates 0 100 "lp_leanin_LeanIn_Runtime_Pinned_awaitTask___redArg"
  check_slope_eq "pure-gates awaitTask redArg" "$SLOPE" 100
  for sym in \
    "l_Std_Mutex_new___redArg" \
    "lean_io_basemutex_new" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx___redArg" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx___redArg___lam__0" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx___redArg___lam__0___boxed" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__0" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__0___boxed" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__1" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__1___boxed" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__2" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__2___boxed" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_requireOwnerP" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_ownerHere_x3f" \
    "lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_ownerHere_x3f___boxed"; do
    get_slope pfp4-pure-gates 0 100 "$sym"
    check_slope_eq "pure-gates $sym" "$SLOPE" 0
  done
  get_slope pfp4-pure-gates 0 100 np_owner_lane_cell_new
  check_slope_eq "pure-gates owner_lane_cell_new" "$SLOPE" 200
  get_slope pfp4-pure-gates 0 100 np_owner_lane_cell_mark_on_publish
  check_slope_eq "pure-gates owner_lane_cell_mark_on_publish" "$SLOPE" 200
  get_slope pfp4-pure-gates 0 100 np_owner_lane_cell_get
  check_slope_eq "pure-gates owner_lane_cell_get" "$SLOPE" 900
  get_slope pfp4-pure-gates 0 100 np_owner_lane_cell_set
  check_slope_eq "pure-gates owner_lane_cell_set" "$SLOPE" 200
  get_slope pfp4-pure-gates 0 100 np_owner_lane_cell_swap
  check_slope_eq "pure-gates owner_lane_cell_swap" "$SLOPE" 0
  get_slope pfp4-pure-gates 0 100 np_owner_lane_cell_destroy
  check_slope_eq "pure-gates owner_lane_cell_destroy" "$SLOPE" 0
  get_slope pfp4-pure-gates 0 100 "lp_leanin_LeanIn_Sched_Executor_OwnerStop_firesOnRegisteredLane_x3f"
  local owner_top="$SLOPE"
  get_slope pfp4-pure-gates 0 100 "lp_leanin_LeanIn_Sched_Executor_OwnerStop_firesOnRegisteredLane_x3f___redArg"
  local owner_red="$SLOPE"
  check_slope_eq "pure-gates owner-check family" "$((owner_top + owner_red))" 600
  printf 'PFP4-ownercheck|tag=pfp4-pure-gates|symbol=OwnerStop_firesOnRegisteredLane|top=%s|redArg=%s|slope=%s\n' \
    "$owner_top" "$owner_red" "$((owner_top + owner_red))"
  finish_checks PFP4 "callgrind assertion"
}

build_artifacts
case "$scenario" in
PFP3)
  run_surface_probes
  run_behavior_arms
  assert_measurements
  printf 'PFP3|ok|arms=6|probes=11|wrapperModes=4|positiveControl=control-retbind|positiveSymbolControl=Pinned_bind|done=1\n'
  exit 0
  ;;
PFP1)
  private_new_record_selftest
  run_pfp1_behavior
  assert_pfp1_measurements
  printf 'PFP1|ok|arms=3|positiveSymbolControl=Pinned_bind|done=1\n'
  exit 0
  ;;
PFP2)
  private_new_record_selftest
  run_pfp2_behavior
  assert_pfp2_measurements
  printf 'PFP2|ok|arms=5|positiveSymbolControl=Pinned_bind|done=1\n'
  exit 0
  ;;
PFP4)
  private_new_record_selftest
  run_pfp4_behavior
  assert_pfp4_measurements
  printf 'PFP4|ok|arms=3|positiveSymbolControl=Pinned_bind|done=1\n'
  exit 0
  ;;
esac

# Formal-impact coverage map and primitive registry

This page pins a machine-checked coverage map and native primitive registry for the
in-scope native-seam and runtime subsystems. The map links six required surface ids to
C and Lean source paths, C218 refinement obligations declared in
`leanin-core/LeanInCore/Model/RuntimeContract.lean`, existing model declarations and relations from
`leanin-core/LeanInCore/Model/RuntimeContract.lean`, `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` and `LeanIn/Model/EventLoopSeam.lean`, and existing
behavior-contract scenarios. The registry enumerates every production native
primitive exported from the eight C seam files and every Lean `@[extern "..."]` name in
the production Lean seam files, including a closure scan of non-`Test` and non-`Exe`
`LeanIn` and `leanin-core/LeanInCore` extern files so a new extern file cannot escape
the registry. The thin libc-only filesystem wrappers
`leanin-core/c/file_core.c` and `leanin-core/LeanInCore/Native/FileCore.lean` are
covered under the existing `loop-ffi` surface; the seam adds no formal obligation,
trusted-base row, axiom or refinement claim.

The check is structural: it validates that the map, paths, declarations, obligation
coverage, contract anchors and primitive registry agree with the tracked sources. It
does not prove semantic coverage, discharge any obligation, change trusted-base or
proof claims, or observe runtime behavior.

## Commands

From the repository root, through the development shell:

```bash
nix develop -c bash tests/formal-impact-contract.sh FI1
nix develop -c bash tests/formal-impact-contract.sh FI2
nix develop -c bash tests/formal-impact-contract.sh dispose --changed <repo-relative path> [--changed <repo-relative path> ...] [--changed-list <file>] [--disposition <file>]
nix develop -c bash tests/formal-impact-contract.sh base
nix develop -c bash tests/formal-impact-contract.sh base --base-root /absolute/path/to/isolated/base/archive
```

The base selector either creates an isolated archive with
`git archive f381966217d3c62fa86855e107cc12007a1401f6 | tar -x -C <mktemp -d outside repository>`
or reads the absolute directory supplied by `--base-root`. It never mutates the
repository and stages no cut.

## Exit status

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds |
| `1` | the selected scenario's own `Then` relation failed |
| `2` | a setup failure before the `Then`: a required path or table is missing or malformed; a disposition invocation has a malformed argument or missing file; or the fixture's own affirmative or negative detector control did not behave as required |
| `3` | the base absence observation ran on an isolated archive whose candidate fixture paths and surface ids are absent: the three separately named role records are printed and no scenario assertion is reported |

Exit `2` is never a check result. Exit `3` is the base absence observation, not a
scenario red and not a setup failure.

## Records and parsing

The fixture prints one `fi1|...`, `fi2|...` or `dispose|...` record per control or
relation group, each ending `|done=1`, and one `formal-impact-contract|role=...` line
per base role. Records are `|`-separated `key=value` fields.

The coverage map is the table under the `## Coverage map` heading. Its rows are split
by `|` into six cells: surface, scope and operations, source and Lean paths,
obligations, model declarations and relations, and behavior contracts. Tokens inside a
cell are backtick-quoted and comma-separated. The surface cell names one of the six
required surface ids exactly: `raw-registry-withdraw`, `wake-waiter`,
`owner-stop-close-drain`, `ownership`, `handoff`, `loop-ffi`. Paths resolve to files in
the repository. Obligation tokens resolve against the constructors of `ObligationId`
and agree with `obligationRegister`, and every declared constructor appears at least
once. Model declaration tokens resolve against top-level declarations in
`leanin-core/LeanInCore/Model/RuntimeContract.lean`, `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` and `LeanIn/Model/EventLoopSeam.lean`. Behavior-contract
tokens use the form
`tests/<file>.md#<anchor>`, where the file exists and the anchor equals the GitHub-style
heading slug of an ATX heading in that page: lowercase ASCII letters, digits, hyphens
and underscores, with spaces converted to hyphens and other punctuation removed.
Relative Markdown links in this page resolve from this page's directory.

The primitive registry is the table under the `## Primitive registry` heading with
columns `Primitive`, `C source`, `Lean source` and `Surface`. Each row names one
primitive exactly once and maps it to exactly one surface id. A source cell holds either
`none` or comma-separated backtick-quoted paths. The fixture extracts production
`LEAN_EXPORT` symbols from `c/netuv.c`, `leanin-core/c/sync_core.c`, `c/lane_handoff_common.c`,
`c/lane_handoff_spsc.c`, `c/lane_handoff_mpsc.c`, `c/pinned_cell.c`, `c/stream_job.c` and
`leanin-core/c/file_core.c` with a
guard-aware preprocessor pass that joins backslash-continued logical lines and evaluates
`#ifdef`, `#ifndef`, `#if`, `#elif`, `#else` and `#endif` with `defined(X)`, tracked
numeric `#define` constants, `!`, `&&`, `||`, comparisons and parentheses.
The production macros `NATIVE_SYNC_TEST`, `PINNED_CELL_TEST` and
`PINNED_CELL_BENCH_ONLY` evaluate as undefined, so guarded test and benchmark exports
such as `np_sync_test_*`, `np_pinned_probe_*` and the benchmark `NP_CELL(is_destroyed)`
are not production primitives; active function-like `#define`s are tracked and
`NP_CELL(name)` resolves from the active production `NP_CELL_NAME_` definition with
argument substitution and `##` concatenation, verified against `np_[A-Za-z0-9_]+`.
Only the known target platform guard `defined(__linux__)` (defined, value 1) is modeled
alongside the undefined test/benchmark macros and numeric `#define` constants tracked
from the active file; unmodeled predefined platform/compiler macros such as `__GNUC__`
or `__clang__` are not accepted around an export. A `LEAN_EXPORT` declaration enclosed
by a guard with an unrecognized condition identifier is an `unknown preprocessor guard`
setup failure.
The unguarded test-driver export `np_uv_pipe_test_configure_next_pair` in `c/netuv.c`
is explicitly registered under `loop-ffi`; the platform-guarded
`np_uv_affinity_set` and `np_uv_affinity_get` are extracted from their active branch,
and the fixture pins that `np_pinned_cell_is_destroyed`, `np_sync_test_*` and
`np_pinned_probe_*` are not extracted. The fixture extracts `@[extern "..."]` names
from every `.lean` file under `LeanIn` and `leanin-core/LeanInCore` outside `Test` and `Exe` after stripping Lean
comments, so an unregistered extern in a new file is detected. Set equality is required
for the C-sourced primitives against extracted C exports, for the Lean-sourced
primitives against extracted Lean externs, for the union against all registry rows, and
for each primitive's source-file sets; duplicate rows, unregistered exports or externs,
vanished primitives and wrong source files are all rejected.

The disposition table is the table under the `## Disposition table` heading with
columns `Changed path`, `Surface`, `Disposition` and `Evidence`. The fixture reads its
rows from this page by default or from the file named by `--disposition <file>` (same
heading and table format); a missing or malformed file or table is a setup failure.
Each row holds one backticked repository-relative changed path, one backticked surface
id, one backticked disposition token exactly equal to
`semantics preserved + matching controls`, `model updated` or `new seam operation`, and
comma-separated backticked evidence tokens. Evidence tokens have the forms
`scenario:tests/<file>.md#<anchor>` (resolving to a contract ref mapped to that
surface), `model:<decl>` (a top-level model declaration mapped to that surface),
`obligation:<id>` (an `ObligationId` constructor mapped to that surface) and
`primitive:<name>` (a registered primitive assigned to that surface). A row must name
a mapped path/surface pair, duplicates are rejected, and the disposition requires at
least one mapped scenario (`semantics preserved + matching controls`), a mapped model
declaration and scenario (`model updated`), or a registered primitive assigned to the
surface, a mapped obligation and a mapped scenario (`new seam operation`). The same
detector parses the map, model, contracts, C exports, Lean externs and registry for
both `FI1` and `dispose`, so an unregistered C export or Lean extern cannot be excused
by any disposition. `dispose` accepts each changed path with no mapped surface as
`unrelated`, requires one valid disposition row per mapped (path, surface) pair, prints
one accepted `dispose|...|done=1` record per accepted path or pair and a summary record,
and treats malformed arguments, a missing or unreadable changed-list file, and a missing
disposition file as setup failures.

Related pages include the [lower-layer runtime contract](lower-layer-contract.md), the
[native sync contract](native-sync-contract.md), the [lane-handoff core
contract](lane-handoff-core-contract.md) and the [pinned receive contract](pinned-recv-contract.md).

## Coverage map

| Surface | Scope and operations | Source and Lean paths | Obligations | Model declarations and relations | Behavior contracts |
| --- | --- | --- | --- | --- | --- |
| `raw-registry-withdraw` | raw registration, withdrawal, live-count, take and direct slot sweep operations on the native loop context | `c/netuv.c`, `LeanIn/Runtime/Io.lean`, `LeanIn/Task/Basic.lean` | `atomicPublication`, `closeDrainVocabulary`, `ioCapabilitySeam` | `SlotState`, `SlotTable`, `SlotOp`, `SlotStep`, `SlotInv`, `SlotReachable`, `SlotCreditBound`, `HandoffStep` | `tests/native-registration-contract.md#nr2--distinct-raw-keys-remain-distinct`, `tests/native-registration-contract.md#nr3--context-identities-are-nonzero-monotone-and-never-reused`, `tests/raw-vm-multi-carrier-contract.md#rv1--a-raw-cell-a-fake-clock-sleep-and-a-cancellation-token-cross-two-carriers` |
| `wake-waiter` | waiter park and unpark, targeted owner wake, no-lost-wake arm projection and cross-thread wake delivery | `c/netuv.c`, `leanin-core/c/sync_core.c`, `c/lane_handoff_spsc.c`, `c/lane_handoff_mpsc.c`, `c/stream_job.c`, `LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Net.lean`, `LeanIn/Sched/Executor.lean`, `LeanIn/Runtime/Driver.lean`, `LeanIn/Sched/LaneProvenance.lean`, `LeanIn/Runtime/LaneHandoff/Core.lean`, `LeanIn/Runtime/LaneHandoff/Spsc.lean`, `LeanIn/Runtime/LaneHandoff/Mpsc.lean`, `LeanIn/Runtime/StreamJob.lean`, `LeanIn/Task/Sync.lean`, `leanin-core/LeanInCore/Native/SyncCore.lean` | `waiterProtocol`, `atomicPublication` | `WaiterPhase`, `WakeState`, `WakeOp`, `WakeStep`, `WakeInv`, `WakeReachable`, `WakeState.NoLostWake`, `WakeState.StrictNoFallback`, `WakeProtoState`, `WakeProtoOp`, `WakeProtoStep`, `WakeProtoInv`, `WakeProtoReachable`, `SpscArmState`, `SpscArmState.WakeProjection` | `tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal`, `tests/spsc-handoff-contract.md#h5--wake-target-owner-routing-without-shared-fallback`, `tests/native-sync-contract.md#ns2--native-waiter-node-lifecycle-and-public-channel-route-settlement`, `tests/channel-owner-route-contract.md#co2--close-wakes-both-waiter-kinds-on-their-owner-an-ownerless-waiter-keeps-the-shared-route`, `tests/pinned-owner-lane-contract.md#own1c--explicit-pinnedconnclose-then-liftio-refuses-with-ioisconnclosed-act-unrun-pre-close-control`, `tests/pinned-owner-lane-contract.md#own3b--caller-stop-arm-ready-and-parked-token-and-direct-cell-read-win-late-stop-inert`, `tests/pinned-owner-lane-contract.md#own4a--context-cancellation-ctxcancel-parked-and-ready-fast-and-general-paths-read-win-late-cancel`, `tests/pinned-owner-lane-contract.md#own4b--owner-close-parked-and-taken-post-close-admitted-ready-call-explicit-close-read-win-close`, `tests/wake-handshake-contract.md#wh1--queued-apply-event-ready-return`, `tests/wake-handshake-contract.md#wh2--owner-thread-zero-send-versus-foreign-parked-wake-nonzero-and-default-contexts`, `tests/wake-handshake-contract.md#wh3--lifecycle-wake-handshake-across-submitwritewritevshutdownclosewheelstopabortrehomefree`, `tests/wake-handshake-lean-contract.md#wh4--owner-loop-delivery-wheel-wake-elision-with-foreign-parked-wake`, `tests/owner-origin-commit-contract.md#oo1--an-owner-lane-leaf-settlement-issues-no-wake-a-foreign-leaf-fallback-issues-one`, `tests/owner-origin-commit-contract.md#oo3--owner-lane-pushes-issue-no-wake-foreign-sibling-post-stop-and-raw-delivery-controls`, `tests/owner-origin-commit-contract.md#oo4--per-worker-wake-seam-routes-targeted-wakes-and-preserves-the-public-carrier-wake-fallback`, `tests/chosen-worker-placement-contract.md#cw3--home-lane-targeted-wake-counters-single-waiter-semantics-and-released-loop-lifecycle`, `tests/async-wait-contract.md#ap1--the-seven-targeted-wait-function-blocks-contain-no-iosleep-call`, `tests/stream-job-queue-contract.md#sj7--join-free-owner-parkwake-strict-route-and-deterministic-call-counts`, `tests/mpsc-handoff-contract.md#mh8--two-owner-waiters-strict-route-wake-refusal-and-join-free-deterministic-counts` |
| `owner-stop-close-drain` | owner stop, close, cancel, shutdown, teardown, drain settlement and post-close refusal | `c/netuv.c`, `leanin-core/c/sync_core.c`, `c/lane_handoff_common.c`, `c/lane_handoff_spsc.c`, `c/lane_handoff_mpsc.c`, `c/stream_job.c`, `c/pinned_cell.c`, `LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Net.lean`, `LeanIn/Sched/Executor.lean`, `LeanIn/Runtime/Leaf.lean`, `LeanIn/Runtime/Driver.lean`, `LeanIn/Task/Sync.lean`, `leanin-core/LeanInCore/Native/SyncCore.lean`, `LeanIn/Runtime/LaneHandoff/Core.lean`, `LeanIn/Runtime/LaneHandoff/Spsc.lean`, `LeanIn/Runtime/LaneHandoff/Mpsc.lean`, `LeanIn/Runtime/StreamJob.lean`, `LeanIn/Runtime/PinnedCell.lean` | `closeDrainVocabulary`, `boundedPrimitives`, `leanPolicyBoundary`, `objectOwnership` | `ClosePhase`, `MailboxState`, `MailboxOp`, `MailboxStep`, `MailboxInv`, `MailboxReachable`, `ResourceState`, `ResourceReachable`, `RefusalClass`, `Outcome`, `PolicyBoundaryState`, `PolicyBoundaryInv`, `PolicyBoundaryReachable` | `tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration`, `tests/stop-drain-contract.md#sd9--the-drain-owned-sink-stays-open-after-the-close`, `tests/lane-handoff-core-contract.md#c4--close-and-destroy-tombstones-refuse-publication-drain-ready-slots-and-drop-residual-references-once-at-quiescence`, `tests/mpsc-control-contract.md#mc3--drain-settled-predicate-and-control-priority-shutdown-arbitration`, `tests/pinned-owner-cell-contract.md#oc3--production-test-and-bench-symbol-boundary-and-existing-pinned-cell-preservation`, `tests/pinned-owner-lane-contract.md#own1a--liftio-owner-lane-value-synchronous-bookkeeping-continuation-loopback-reply`, `tests/pinned-owner-lane-contract.md#own1b--liftio-thrown-iousererror-caught-by-pinnedhandle-act-ran-once-handler-continues`, `tests/pinned-owner-lane-contract.md#own1c--explicit-pinnedconnclose-then-liftio-refuses-with-ioisconnclosed-act-unrun-pre-close-control`, `tests/pinned-owner-lane-contract.md#own1d--connectionless-pinnedstart--pinnedstarton-body-lifts-io-and-catches-thrown-error`, `tests/pinned-owner-lane-contract.md#own1e--route-stopped-refusal-via-public-schedexecutorstop-inside-a-lifted-action-connection-backed`, `tests/pinned-owner-lane-contract.md#own1f--route-live-refusal-precedes-explicit-connection-close-refusal-when-both-are-true`, `tests/pinned-owner-lane-contract.md#own3b--caller-stop-arm-ready-and-parked-token-and-direct-cell-read-win-late-stop-inert`, `tests/pinned-owner-lane-contract.md#own3c--deadline-vs-stop-precedence-ready-no-timer-stop-wins-before-deadline-deadline-wins-before-stop`, `tests/pinned-owner-lane-contract.md#own4a--context-cancellation-ctxcancel-parked-and-ready-fast-and-general-paths-read-win-late-cancel`, `tests/pinned-owner-lane-contract.md#own4b--owner-close-parked-and-taken-post-close-admitted-ready-call-explicit-close-read-win-close`, `tests/pinned-owner-lane-contract.md#own6--error-precedence-and-settlement-explicit-close-parked-owner-stop-child-cancellation-parked-and-ready`, `tests/wake-handshake-contract.md#wh3--lifecycle-wake-handshake-across-submitwritewritevshutdownclosewheelstopabortrehomefree`, `tests/owner-origin-commit-contract.md#oo3--owner-lane-pushes-issue-no-wake-foreign-sibling-post-stop-and-raw-delivery-controls`, `tests/chosen-worker-placement-contract.md#cw4--invalid-and-stopped-worker-refusals-and-body-unrun-controls`, `tests/chosen-worker-placement-contract.md#cw5--spawnon-cancellation-no-loss-and-stop-drain`, `tests/rehomed-serve-contract.md#rr6--stopped-lane-stop-during-accept-and-no-loss-drain-through-the-worker-0-session`, `tests/await-slot-contract.md#ap3--awaitslot-stop-settlement-refused-completion-caller-token-cancellation-and-sync-throw-cleanup`, `tests/stream-mailbox-contract.md#ap8--sealclose-drain-canceldestroy-settlement-parked-submit-and-wake-refusal-controls`, `tests/async-wait-contract.md#ap1--the-seven-targeted-wait-function-blocks-contain-no-iosleep-call` |
| `ownership` | reference ownership, marking, retain and release, cell publication, atomic counters and owner binding | `c/netuv.c`, `c/pinned_cell.c`, `LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/PinnedCell.lean`, `LeanIn/Runtime/OwnerLaneCell.lean`, `LeanIn/Runtime/AtomicUInt64.lean`, `LeanIn/Runtime/VM.lean`, `LeanIn/Task/Basic.lean` | `objectOwnership`, `callbackBoundary` | `ObjState`, `ObjOp`, `ObjStep`, `ObjInv`, `ObjReachable`, `HandoffOutcome`, `HandoffResult`, `HandoffStep`, `HandoffInv`, `ComposedOwnership`, `ComposedOp`, `ComposedStep`, `ComposedInv`, `ComposedReachable`, `CreditLedger`, `CreditLedgerInv`, `SlotCreditBound` | `tests/lane-handoff-core-contract.md#c3--native-slot-publication-retains-and-marks-before-publication-moves-on-take-and-hands-back-owned-refusals`, `tests/mpsc-handoff-contract.md#mh5--native-ownership-mt-marking-refusal-take-tombstone-and-finalizer`, `tests/native-sync-contract.md#ns1--native-channel-abi-ownership-marking-capacity-growth-and-teardown`, `tests/pinned-recv-contract.md#pr-a--swept-stall-read-withdrawal-and-refusal-on-an-owner-carrier-loop`, `tests/spsc-handoff-contract.md#h3--borrowed-publication-marking-reference-ownership-take-movement-and-capacity-one-reuse`, `tests/pinned-owner-cell-contract.md#oc1--owner-roundtrip-exact-values-ownership-and-idempotent-destroy`, `tests/pinned-owner-cell-contract.md#oc2--unpublished-marking-rule-ioref-control-mark-on-publish-published-writes-and-worker-release` |
| `handoff` | lane handoff slot publication and take, bounded SPSC and MPSC FIFO queues, bounded channel, semaphore and mutex accounting | `c/lane_handoff_common.c`, `c/lane_handoff_spsc.c`, `c/lane_handoff_mpsc.c`, `c/stream_job.c`, `leanin-core/c/sync_core.c`, `LeanIn/Runtime/Net.lean`, `LeanIn/Sched/Executor.lean`, `LeanIn/Runtime/LaneHandoff/Core.lean`, `LeanIn/Runtime/LaneHandoff/Spsc.lean`, `LeanIn/Runtime/LaneHandoff/Mpsc.lean`, `LeanIn/Runtime/LaneHandoff/MpscControl.lean`, `LeanIn/Runtime/StreamJob.lean`, `LeanIn/Task/Sync.lean`, `leanin-core/LeanInCore/Native/SyncCore.lean` | `boundedPrimitives`, `atomicPublication`, `waiterProtocol`, `objectOwnership` | `SlotState`, `SlotTable`, `SlotOp`, `SlotStep`, `SlotInv`, `SlotReachable`, `QueueState`, `QueueInv`, `QueueReachable`, `SemState`, `SemInv`, `MutexState`, `MutexInv`, `SpscArmState`, `ChannelState`, `ChannelOp`, `ChannelStep`, `ChannelInv`, `ChannelReachable` | `tests/spsc-handoff-contract.md#h1--endpoint-ownership-and-misuse-refusal-on-every-endpoint-operation`, `tests/spsc-handoff-contract.md#h2--capacity-validation-bounded-fullness-and-refill-preservation`, `tests/mpsc-handoff-contract.md#mh1--multi-producer-per-producer-fifo-and-ticketless-hot-path`, `tests/lane-handoff-core-contract.md#c2--common-offertakeclosebackpressure-conventions-classify-every-value-as-stated`, `tests/mpsc-control-contract.md#mc1--independent-capacities-bounded-control-prefix-before-data-fifo-and-flood-resistance`, `tests/pinned-owner-lane-contract.md#own2a--direct-default-control-short-data-late-data-fence-one-settlement-owner-lane-continuation`, `tests/pinned-owner-lane-contract.md#own2b--direct-default-control-clean-eof-and-resetio-error-owner-lane-continuation`, `tests/pinned-owner-lane-contract.md#own2c--foreign-owner-lane-refusal-at-the-public-boundary-owner-bytes-preserved`, `tests/pinned-owner-lane-contract.md#own3a--per-call-deadline-swept-and-scheduled-branches-identical-no-timer-with-deadline-none`, `tests/pinned-owner-lane-contract.md#own3b--caller-stop-arm-ready-and-parked-token-and-direct-cell-read-win-late-stop-inert`, `tests/pinned-owner-lane-contract.md#own3c--deadline-vs-stop-precedence-ready-no-timer-stop-wins-before-deadline-deadline-wins-before-stop`, `tests/pinned-owner-lane-contract.md#own4a--context-cancellation-ctxcancel-parked-and-ready-fast-and-general-paths-read-win-late-cancel`, `tests/pinned-owner-lane-contract.md#own4b--owner-close-parked-and-taken-post-close-admitted-ready-call-explicit-close-read-win-close`, `tests/pinned-owner-lane-contract.md#own5--owner-lane-direct-send-and-vectored-sendall-affinity-empty-no-op-foreign-refusal-exact-bytes-and-order`, `tests/pinned-owner-lane-contract.md#own6--error-precedence-and-settlement-explicit-close-parked-owner-stop-child-cancellation-parked-and-ready`, `tests/pinned-owner-lane-contract.md#own7--vectored-chunks-exact-orderbytes-chunk-lifetime-withdrawn-native-write-survival-and-late-completion-inertness`, `tests/chosen-worker-placement-contract.md#cw2--chosen-worker-root-placement-lane-identity-firing-index-and-owner-fifo-home-lane`, `tests/rehomed-serve-contract.md#rr1--accept-on-the-acceptor-rehome-to-the-chosen-worker-buffered-body-on-the-target-owner`, `tests/rehomed-serve-contract.md#rr9--multi-target-round-robin-placement-across-workers-1-and-2-with-single-target-control`, `tests/stream-mailbox-contract.md#ap7--capacityfifo-trysubmit-takebatch-max-jobcomplete-ticket-awaitvalue-and-owner-wake` |
| `loop-ffi` | event-loop context lifecycle, sockets, listeners, resolver, processes, UDP, pipes, signals, timers and FFI completion cells; libc-only regular-file and namespace filesystem wrappers (open/pread/pwrite/write/sync/truncate/fstat/close, stat/lstat and directory snapshots, mkdir/unlink/rmdir/rename/link/symlink/readlink/realpath/chmod/sync_dir, errno constants and bounded error message) | `c/netuv.c`, `LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Leaf.lean`, `LeanIn/Runtime/Driver.lean`, `LeanIn/Runtime/VM.lean`, `LeanIn/Runtime/AtomicUInt64.lean`, `LeanIn/Task/Basic.lean`, `LeanIn/Model/EventLoopSeam.lean`, `leanin-core/c/file_core.c`, `leanin-core/LeanInCore/Native/FileCore.lean` | `ioCapabilitySeam`, `callbackBoundary`, `leanPolicyBoundary`, `closeDrainVocabulary` | `IoSeamState`, `IoSeamStep`, `IoSeamInv`, `IoSeamReachable`, `CapabilityKind`, `CapabilitySeam`, `CapabilityLaw`, `IoHandleState`, `IoOp`, `IoStep`, `IoInv`, `IoReachable`, `ThreadingState`, `ThreadOp`, `ThreadStep`, `ThreadingInv`, `ThreadReachable`, `HistoryState`, `HistoryStep`, `HistoryMatches`, `HistoryAccepted`, `Implementation`, `ImplementationRefines`, `RefusalCauseValid`, `OutcomeAgrees`, `PolicyBoundaryState`, `PolicyBoundaryInv`, `PolicyBoundaryReachable`, `LoopPhase`, `LoopState`, `LoopOp`, `LoopStep`, `LoopReachable`, `LoopInv`, `loopInvB`, `loopInitial`, `loop_step_inv`, `loop_reachable_inv`, `projectLoopState`, `projectLoopState_fields`, `mapped_capability_member`, `SeamAssumptionClass`, `EventLoopAssumptionId`, `SeamAssumptionEntry`, `seamAssumptionRegister`, `seamAssumptionClass_counts`, `no_seam_assumption_discharged`, `handle_reuse_invalidates_readiness`, `LoopHandle`, `TimerEntry`, `ReadinessEntry`, `RequestEntry`, `CallbackRecord`, `seamAssumptionClass` | `tests/awaitable-contract.md#aa1--a-foreign-threads-serve-completes-a-parked-awaited-receive-on-the-carrier-thread`, `tests/resolver-contract.md#r1--an-injected-resolver-replaces-the-native-lookup-and-supplies-the-connected-address`, `tests/signal-contract.md#sg1--a-delivery-resolves-a-parked-watcher-exactly-once`, `tests/udp-contract.md#ud1--a-datagram-submitted-by-a-bound-client-arrives-at-its-loopback-peer-intact-and-with-the-senders-endpoint`, `tests/raw-vm-multi-carrier-contract.md#rv1--a-raw-cell-a-fake-clock-sleep-and-a-cancellation-token-cross-two-carriers`, `tests/caller-loop-serve-contract.md#cl4--an-accepted-foreign-pinned-push-runs-the-installed-carrier-wake`, `tests/wake-handshake-contract.md#wh1--queued-apply-event-ready-return`, `tests/wake-handshake-contract.md#wh3--lifecycle-wake-handshake-across-submitwritewritevshutdownclosewheelstopabortrehomefree`, `tests/direct-blocking-contract.md#ap6--blocking-direct-continuation-with-no-promise-task-join-stop-handle-or-hooks-witness`, `tests/async-wait-contract.md#ap1--the-seven-targeted-wait-function-blocks-contain-no-iosleep-call`, `tests/unix-peer-credentials-contract.md#upc1--accepted-af_unix-connection-reports-its-peers-credentials`, `tests/filesystem-file-contract.md#fs1--open-options-createtruncatecreatenew-mode-non-regular-refusal-nul-path-fd-leak`, `tests/filesystem-file-contract.md#fs4--sync-close-once-post-close-concurrent-close-reopen-read-back-fd-counts`, `tests/filesystem-file-contract.md#fs8--ten-parallel-disjoint-range-writers-and-a-partial-writer`, `tests/filesystem-namespace-contract.md#ns5--rename-link-symlink-readlink-canonicalize-chmod-syncdir`, `tests/filesystem-namespace-contract.md#ns9--fd-hygiene-concurrent-operations-per-call-pool-ownership`, `tests/filesystem-namespace-contract.md#ns10--error-mapping-message-context-errno-accessor-binding` |

## Primitive registry

Every production `LEAN_EXPORT` primitive extracted from the eight C seam files and every
Lean extern in the production seam files has exactly one row and one surface. The
production extraction has 321 C primitives and 313 Lean externs in 321 registry rows.
All 34 `np_file_*` rows have both C and Lean sources; no existing row moves.
Guarded test and benchmark probe exports do not appear. The unguarded test-driver
export `np_uv_pipe_test_configure_next_pair` in `c/netuv.c` is registered under
`loop-ffi` with no Lean production source; the other C-only primitives
`np_ctx_raw_count`, `np_ctx_raw_live_t`, `np_raw_count_t`, `np_raw_live_t`,
`np_uv_ctx_free`, `np_uv_peer_family` and `np_uv_peer_ipv6` also carry `none`.
`np_atomic_u64_increment_checked` is externed from `LeanIn/Task/Basic.lean`; its C export
remains in `c/netuv.c`.

| Primitive | C source | Lean source | Surface |
| --- | --- | --- | --- |
| `np_atomic_u64_fetch_add_relaxed` | `c/netuv.c` | `LeanIn/Runtime/AtomicUInt64.lean` | `ownership` |
| `np_atomic_u64_increment_checked` | `c/netuv.c` | `LeanIn/Task/Basic.lean` | `ownership` |
| `np_atomic_u64_load_acquire` | `c/netuv.c` | `LeanIn/Runtime/AtomicUInt64.lean` | `ownership` |
| `np_atomic_u64_new` | `c/netuv.c` | `LeanIn/Runtime/AtomicUInt64.lean` | `ownership` |
| `np_atomic_u64_store_release` | `c/netuv.c` | `LeanIn/Runtime/AtomicUInt64.lean` | `ownership` |
| `np_ctx_direct_clear` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_counts` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_live` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_next_deadline` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_note_fallback` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_poll` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_read` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_register` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_stamp` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_sweep` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_take` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_take_all` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_write` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_direct_writev` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_owner_read` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_owner_read_buffered` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_ctx_owner_read_take` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_owner_try_write` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_ctx_owner_try_writev` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_ctx_raw_count` | `c/netuv.c` | none | `raw-registry-withdraw` |
| `np_ctx_raw_count_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_raw_live` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_raw_live_t` | `c/netuv.c` | none | `raw-registry-withdraw` |
| `np_ctx_raw_register` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_raw_register_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_raw_take` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_raw_take0` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_raw_take_all` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_ctx_raw_take_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_file_chmod` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_close` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_dir_close` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_dir_next` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_dir_open` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_ebadf` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_einval` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_eio` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_eisdir` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_eexist` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_eloop` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_enametoolong` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_enoent` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_enotdir` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_errno_enotempty` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_error_message` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_fdatasync` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_fstat` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_fsync` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_ftruncate` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_link` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_mkdir` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_open` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_pread` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_pwrite` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_readlink` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_realpath` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_rename` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_rmdir` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_stat` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_symlink` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_sync_dir` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_unlink` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_file_write` | `leanin-core/c/file_core.c` | `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` |
| `np_join_value_acquire` | `c/netuv.c` | `LeanIn/Task/Basic.lean` | `ownership` |
| `np_join_value_cell_new` | `c/netuv.c` | `LeanIn/Task/Basic.lean` | `ownership` |
| `np_join_value_publish` | `c/netuv.c` | `LeanIn/Task/Basic.lean` | `ownership` |
| `np_lane_bound` | `c/netuv.c` | `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` |
| `np_lane_classify` | `c/netuv.c` | `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` |
| `np_lane_clear` | `c/netuv.c` | `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` |
| `np_lane_index` | `c/netuv.c` | `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` |
| `np_lane_inst` | `c/netuv.c` | `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` |
| `np_lane_is` | `c/netuv.c` | `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` |
| `np_lane_is_instance` | `c/netuv.c` | `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` |
| `np_lane_mpsc_arm` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `wake-waiter` |
| `np_lane_mpsc_armed` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `wake-waiter` |
| `np_lane_mpsc_control_count` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_control_offer_probe` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_data_count` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_data_offer_probe` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_destroy` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `owner-stop-close-drain` |
| `np_lane_mpsc_destroyed` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_disarm` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `wake-waiter` |
| `np_lane_mpsc_drain_settled` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `owner-stop-close-drain` |
| `np_lane_mpsc_finish` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `owner-stop-close-drain` |
| `np_lane_mpsc_in_flight` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_new` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_offer_control` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_offer_data` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_phase` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_seal_control` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `owner-stop-close-drain` |
| `np_lane_mpsc_seal_data` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `owner-stop-close-drain` |
| `np_lane_mpsc_settle_in_flight` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_take_control` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_mpsc_take_data_batch` | `c/lane_handoff_mpsc.c` | `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` |
| `np_lane_set` | `c/netuv.c` | `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` |
| `np_lane_slot_capacity` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_clear` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_close` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `owner-stop-close-drain` |
| `np_lane_slot_closed` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_destroy` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `owner-stop-close-drain` |
| `np_lane_slot_destroyed` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_empty` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_new` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_publish` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_publish_owned` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_ready` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_lane_slot_take` | `c/lane_handoff_common.c` | `LeanIn/Runtime/LaneHandoff/Core.lean` | `handoff` |
| `np_owner_lane_cell_destroy` | `c/pinned_cell.c` | `LeanIn/Runtime/OwnerLaneCell.lean` | `ownership` |
| `np_owner_lane_cell_get` | `c/pinned_cell.c` | `LeanIn/Runtime/OwnerLaneCell.lean` | `ownership` |
| `np_owner_lane_cell_mark_on_publish` | `c/pinned_cell.c` | `LeanIn/Runtime/OwnerLaneCell.lean` | `ownership` |
| `np_owner_lane_cell_new` | `c/pinned_cell.c` | `LeanIn/Runtime/OwnerLaneCell.lean` | `ownership` |
| `np_owner_lane_cell_set` | `c/pinned_cell.c` | `LeanIn/Runtime/OwnerLaneCell.lean` | `ownership` |
| `np_owner_lane_cell_swap` | `c/pinned_cell.c` | `LeanIn/Runtime/OwnerLaneCell.lean` | `ownership` |
| `np_owner_wait_cancel` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `owner-stop-close-drain` |
| `np_owner_wait_commit` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `owner-stop-close-drain` |
| `np_owner_wait_register` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `owner-stop-close-drain` |
| `np_owner_wait_seal` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `owner-stop-close-drain` |
| `np_pinned_cell_close` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `owner-stop-close-drain` |
| `np_pinned_cell_depth` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_pinned_cell_destroy` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `owner-stop-close-drain` |
| `np_pinned_cell_new` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_pinned_cell_prefer` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_pinned_cell_push_after_close` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `owner-stop-close-drain` |
| `np_pinned_cell_push_owner` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_pinned_cell_ready` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_pinned_cell_set_prefer` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_pinned_cell_take` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_pinned_cell_taken` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_pinned_cell_try_push_foreign` | `c/pinned_cell.c` | `LeanIn/Runtime/PinnedCell.lean` | `ownership` |
| `np_raw_count` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_raw_count_t` | `c/netuv.c` | none | `raw-registry-withdraw` |
| `np_raw_live` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_raw_live_t` | `c/netuv.c` | none | `raw-registry-withdraw` |
| `np_raw_register` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_raw_register_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_raw_take` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_raw_take_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` |
| `np_route_cell_acquire` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `ownership` |
| `np_route_cell_new` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `ownership` |
| `np_route_cell_publish` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `ownership` |
| `np_spsc_arm` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `wake-waiter` |
| `np_spsc_attach_consumer` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `handoff` |
| `np_spsc_attach_producer` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `handoff` |
| `np_spsc_cancel` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `owner-stop-close-drain` |
| `np_spsc_cancelled` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `handoff` |
| `np_spsc_close` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `owner-stop-close-drain` |
| `np_spsc_new` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `handoff` |
| `np_spsc_phase` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `handoff` |
| `np_spsc_queued` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `handoff` |
| `np_spsc_try_drain_wake` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `wake-waiter` |
| `np_spsc_try_offer` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `handoff` |
| `np_spsc_try_take` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `handoff` |
| `np_spsc_wake_failed` | `c/lane_handoff_spsc.c` | `LeanIn/Runtime/LaneHandoff/Spsc.lean` | `wake-waiter` |
| `np_stream_job_arm` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `wake-waiter` |
| `np_stream_job_count` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `handoff` |
| `np_stream_job_destroy` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `owner-stop-close-drain` |
| `np_stream_job_disarm` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `wake-waiter` |
| `np_stream_job_new` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `handoff` |
| `np_stream_job_offer` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `handoff` |
| `np_stream_job_phase` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `handoff` |
| `np_stream_job_producer_arm` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `wake-waiter` |
| `np_stream_job_producer_disarm` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `wake-waiter` |
| `np_stream_job_seal` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `owner-stop-close-drain` |
| `np_stream_job_settle` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `handoff` |
| `np_stream_job_take_batch` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `handoff` |
| `np_stream_job_take_producer_wake` | `c/stream_job.c` | `LeanIn/Runtime/StreamJob.lean` | `wake-waiter` |
| `np_sync_chan_attach_node` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_chan_cancel_node` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_chan_close` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `owner-stop-close-drain` |
| `np_sync_chan_destroy` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `owner-stop-close-drain` |
| `np_sync_chan_lock` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_chan_new` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_chan_park_recv_locked` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_chan_park_send_locked` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_chan_recv_ready_locked` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_chan_send_ready_locked` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_chan_try_recv` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_chan_try_send` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_chan_unlock` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_node_destroy` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_node_new` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_sem_attach_node` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_sem_cancel_node` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_sem_destroy` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `owner-stop-close-drain` |
| `np_sync_sem_lock` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_sem_new` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_sem_park_locked` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` |
| `np_sync_sem_release` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_sem_try_acquire` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_sem_try_acquire_locked` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_sync_sem_unlock` | `leanin-core/c/sync_core.c` | `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` |
| `np_ticket_next` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `ownership` |
| `np_uv_affinity_get` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_affinity_set` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_close` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_close_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_conn_context_owner` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `ownership` |
| `np_uv_connect` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_connect6` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_connect6_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_connect_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_add_accept_target` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_arm_accept` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_bind_owner` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `ownership` |
| `np_uv_ctx_close` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_close_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_connect` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_connect6` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_connect6_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_connect_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_events` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_events_ticketed` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_free` | `c/netuv.c` | none | `owner-stop-close-drain` |
| `np_uv_ctx_free_counted` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_io_cancel` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_io_close` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_io_fd` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_io_open` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_io_read` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_io_take` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_io_wait` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_io_write` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_listener_mode` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_new` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_peer_credentials` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_peer_family` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_peer_ipv4` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_peer_ipv6` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_peer_port` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_peer_snapshot` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_pipe_connect` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_pipe_open` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_poll_status` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_process_kill_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_process_result` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_process_spawn_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_read` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_read_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_rehome` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_rehome_release` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_resolve` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_resolve_cancel` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_resolve_late` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_resolve_live` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_resolve_started` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_resolve_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_resolved` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_run_nowait` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_run_once_timeout` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_shutdown` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_shutdown_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_signal_watch` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_signal_watcher_free` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_signal_watcher_new` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_signal_watcher_start` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_signal_watcher_stop` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_start` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_start_addr` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_start_group` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_start_pipe` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_stop` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_stop_accepts` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_stop_listener` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_ctx_take` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_take_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_wheel_wake` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `wake-waiter` |
| `np_uv_ctx_write` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_write_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_writev` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_ctx_writev_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_err_name` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_events` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_peer_family` | `c/netuv.c` | none | `loop-ffi` |
| `np_uv_peer_ipv4` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_peer_ipv6` | `c/netuv.c` | none | `loop-ffi` |
| `np_uv_peer_port` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_pipe_fd_close` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_pipe_pair` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_pipe_test_configure_next_pair` | `c/netuv.c` | none | `loop-ffi` |
| `np_uv_raise` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_read` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_read_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_resolve` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_resolve_cancel` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_resolve_late` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_resolve_live` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_resolve_started` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_resolve_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_resolved` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_run_nowait` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_run_once_timeout` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_shutdown` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_shutdown_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_signal_watch` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_start` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_stdio_dup` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_stop` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_take` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_udp_bind` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_udp_bind_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_udp_bound` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_udp_close` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_udp_close_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` |
| `np_uv_udp_recv` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_udp_recv_result` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_udp_recv_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_udp_send` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_udp_send_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_wheel_wake` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `wake-waiter` |
| `np_uv_write` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_write_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_writev` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_uv_writev_t` | `c/netuv.c` | `LeanIn/Runtime/Io.lean` | `loop-ffi` |
| `np_vm_cell_await` | `c/netuv.c` | `LeanIn/Runtime/VM.lean` | `ownership` |
| `np_vm_cell_new` | `c/netuv.c` | `LeanIn/Runtime/VM.lean` | `ownership` |
| `np_vm_cell_resolve` | `c/netuv.c` | `LeanIn/Runtime/VM.lean` | `ownership` |

## Disposition table

Each row records one changed repository-relative path, one surface id from the coverage map,
one disposition token, and comma-separated backticked evidence tokens. A disposition row is
valid only when its path/surface pair is mapped by the coverage map, no duplicate
(path, surface) row appears, and every evidence token resolves and is mapped to that
surface:

- `scenario:tests/<file>.md#<anchor>` names a behavior-contract anchor mapped to the surface.
- `model:<decl>` names a top-level model declaration mapped to the surface.
- `obligation:<id>` names an `ObligationId` constructor mapped to the surface.
- `primitive:<name>` names a registered primitive assigned to the surface.

The disposition token is exactly one of `semantics preserved + matching controls`
(requires at least one mapped scenario), `model updated` (requires at least one mapped
model declaration and scenario), or `new seam operation` (requires at least one registered
primitive assigned to the surface, a mapped obligation and a mapped scenario). The fixture
reads rows from this table by default or from the file named by `--disposition <file>`,
which uses the same heading and table format.

| Changed path | Surface | Disposition | Evidence |
| --- | --- | --- | --- |
| `LeanIn/Model/EventLoopSeam.lean` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/raw-vm-multi-carrier-contract.md#rv1--a-raw-cell-a-fake-clock-sleep-and-a-cancellation-token-cross-two-carriers` |
| `c/netuv.c` | `raw-registry-withdraw` | `semantics preserved + matching controls` | `scenario:tests/native-registration-contract.md#nr2--distinct-raw-keys-remain-distinct` |
| `c/netuv.c` | `wake-waiter` | `new seam operation` | `primitive:np_lane_set`, `obligation:waiterProtocol`, `scenario:tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal`, `scenario:tests/owner-origin-commit-contract.md#oo3--owner-lane-pushes-issue-no-wake-foreign-sibling-post-stop-and-raw-delivery-controls` |
| `c/netuv.c` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `c/netuv.c` | `ownership` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c3--native-slot-publication-retains-and-marks-before-publication-moves-on-take-and-hands-back-owned-refusals` |
| `c/netuv.c` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/caller-loop-serve-contract.md#cl4--an-accepted-foreign-pinned-push-runs-the-installed-carrier-wake` |
| `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` | `semantics preserved + matching controls` | `scenario:tests/native-registration-contract.md#nr2--distinct-raw-keys-remain-distinct` |
| `LeanIn/Runtime/Io.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal`, `scenario:tests/wake-handshake-lean-contract.md#wh4--owner-loop-delivery-wheel-wake-elision-with-foreign-parked-wake` |
| `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `LeanIn/Runtime/Io.lean` | `ownership` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c3--native-slot-publication-retains-and-marks-before-publication-moves-on-take-and-hands-back-owned-refusals` |
| `LeanIn/Runtime/Io.lean` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/caller-loop-serve-contract.md#cl4--an-accepted-foreign-pinned-push-runs-the-installed-carrier-wake` |
| `LeanIn/Runtime/Driver.lean` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/async-wait-contract.md#ap1--the-seven-targeted-wait-function-blocks-contain-no-iosleep-call` |
| `LeanIn/Runtime/Driver.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/async-wait-contract.md#ap1--the-seven-targeted-wait-function-blocks-contain-no-iosleep-call` |
| `LeanIn/Runtime/Driver.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/async-wait-contract.md#ap1--the-seven-targeted-wait-function-blocks-contain-no-iosleep-call` |
| `LeanIn/Sched/Executor.lean` | `handoff` | `semantics preserved + matching controls` | `scenario:tests/chosen-worker-placement-contract.md#cw2--chosen-worker-root-placement-lane-identity-firing-index-and-owner-fifo-home-lane` |
| `LeanIn/Sched/Executor.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/chosen-worker-placement-contract.md#cw5--spawnon-cancellation-no-loss-and-stop-drain` |
| `LeanIn/Sched/Executor.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/chosen-worker-placement-contract.md#cw3--home-lane-targeted-wake-counters-single-waiter-semantics-and-released-loop-lifecycle` |
| `LeanIn/Sched/LaneProvenance.lean` | `wake-waiter` | `new seam operation` | `primitive:np_lane_set`, `obligation:waiterProtocol`, `scenario:tests/owner-origin-commit-contract.md#oo3--owner-lane-pushes-issue-no-wake-foreign-sibling-post-stop-and-raw-delivery-controls` |
| `leanin-core/c/sync_core.c` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/native-sync-contract.md#ns2--native-waiter-node-lifecycle-and-public-channel-route-settlement` |
| `leanin-core/c/sync_core.c` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `leanin-core/c/sync_core.c` | `handoff` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c2--common-offertakeclosebackpressure-conventions-classify-every-value-as-stated` |
| `leanin-core/LeanInCore/Native/SyncCore.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/native-sync-contract.md#ns2--native-waiter-node-lifecycle-and-public-channel-route-settlement` |
| `leanin-core/LeanInCore/Native/SyncCore.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `leanin-core/LeanInCore/Native/SyncCore.lean` | `handoff` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c2--common-offertakeclosebackpressure-conventions-classify-every-value-as-stated` |
| `leanin-core/c/file_core.c` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/filesystem-file-contract.md#fs1--open-options-createtruncatecreatenew-mode-non-regular-refusal-nul-path-fd-leak` |
| `leanin-core/LeanInCore/Native/FileCore.lean` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/filesystem-namespace-contract.md#ns5--rename-link-symlink-readlink-canonicalize-chmod-syncdir` |
| `LeanIn/Task/Sync.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/native-sync-contract.md#ns2--native-waiter-node-lifecycle-and-public-channel-route-settlement` |
| `LeanIn/Task/Sync.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `LeanIn/Task/Sync.lean` | `handoff` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c2--common-offertakeclosebackpressure-conventions-classify-every-value-as-stated` |
| `LeanIn/Runtime/OwnerLaneCell.lean` | `ownership` | `new seam operation` | `primitive:np_owner_lane_cell_new`, `obligation:objectOwnership`, `scenario:tests/pinned-owner-cell-contract.md#oc1--owner-roundtrip-exact-values-ownership-and-idempotent-destroy` |
| `c/pinned_cell.c` | `ownership` | `new seam operation` | `primitive:np_owner_lane_cell_new`, `obligation:objectOwnership`, `scenario:tests/pinned-owner-cell-contract.md#oc1--owner-roundtrip-exact-values-ownership-and-idempotent-destroy` |
| `c/pinned_cell.c` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/pinned-owner-cell-contract.md#oc3--production-test-and-bench-symbol-boundary-and-existing-pinned-cell-preservation` |
| `LeanIn/Runtime/Net.lean` | `handoff` | `semantics preserved + matching controls` | `scenario:tests/pinned-owner-lane-contract.md#own2a--direct-default-control-short-data-late-data-fence-one-settlement-owner-lane-continuation`, `scenario:tests/pinned-owner-lane-contract.md#own2b--direct-default-control-clean-eof-and-resetio-error-owner-lane-continuation`, `scenario:tests/pinned-owner-lane-contract.md#own2c--foreign-owner-lane-refusal-at-the-public-boundary-owner-bytes-preserved`, `scenario:tests/pinned-owner-lane-contract.md#own3a--per-call-deadline-swept-and-scheduled-branches-identical-no-timer-with-deadline-none`, `scenario:tests/pinned-owner-lane-contract.md#own3b--caller-stop-arm-ready-and-parked-token-and-direct-cell-read-win-late-stop-inert`, `scenario:tests/pinned-owner-lane-contract.md#own3c--deadline-vs-stop-precedence-ready-no-timer-stop-wins-before-deadline-deadline-wins-before-stop`, `scenario:tests/pinned-owner-lane-contract.md#own4a--context-cancellation-ctxcancel-parked-and-ready-fast-and-general-paths-read-win-late-cancel`, `scenario:tests/pinned-owner-lane-contract.md#own4b--owner-close-parked-and-taken-post-close-admitted-ready-call-explicit-close-read-win-close`, `scenario:tests/pinned-owner-lane-contract.md#own5--owner-lane-direct-send-and-vectored-sendall-affinity-empty-no-op-foreign-refusal-exact-bytes-and-order`, `scenario:tests/pinned-owner-lane-contract.md#own6--error-precedence-and-settlement-explicit-close-parked-owner-stop-child-cancellation-parked-and-ready`, `scenario:tests/pinned-owner-lane-contract.md#own7--vectored-chunks-exact-orderbytes-chunk-lifetime-withdrawn-native-write-survival-and-late-completion-inertness` |
| `LeanIn/Runtime/Net.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/pinned-owner-lane-contract.md#own1a--liftio-owner-lane-value-synchronous-bookkeeping-continuation-loopback-reply`, `scenario:tests/pinned-owner-lane-contract.md#own1b--liftio-thrown-iousererror-caught-by-pinnedhandle-act-ran-once-handler-continues`, `scenario:tests/pinned-owner-lane-contract.md#own1c--explicit-pinnedconnclose-then-liftio-refuses-with-ioisconnclosed-act-unrun-pre-close-control`, `scenario:tests/pinned-owner-lane-contract.md#own1d--connectionless-pinnedstart--pinnedstarton-body-lifts-io-and-catches-thrown-error`, `scenario:tests/pinned-owner-lane-contract.md#own1e--route-stopped-refusal-via-public-schedexecutorstop-inside-a-lifted-action-connection-backed`, `scenario:tests/pinned-owner-lane-contract.md#own1f--route-live-refusal-precedes-explicit-connection-close-refusal-when-both-are-true`, `scenario:tests/pinned-owner-lane-contract.md#own3b--caller-stop-arm-ready-and-parked-token-and-direct-cell-read-win-late-stop-inert`, `scenario:tests/pinned-owner-lane-contract.md#own3c--deadline-vs-stop-precedence-ready-no-timer-stop-wins-before-deadline-deadline-wins-before-stop`, `scenario:tests/pinned-owner-lane-contract.md#own4a--context-cancellation-ctxcancel-parked-and-ready-fast-and-general-paths-read-win-late-cancel`, `scenario:tests/pinned-owner-lane-contract.md#own4b--owner-close-parked-and-taken-post-close-admitted-ready-call-explicit-close-read-win-close`, `scenario:tests/pinned-owner-lane-contract.md#own6--error-precedence-and-settlement-explicit-close-parked-owner-stop-child-cancellation-parked-and-ready` |
| `LeanIn/Runtime/Net.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/pinned-owner-lane-contract.md#own1c--explicit-pinnedconnclose-then-liftio-refuses-with-ioisconnclosed-act-unrun-pre-close-control`, `scenario:tests/pinned-owner-lane-contract.md#own3b--caller-stop-arm-ready-and-parked-token-and-direct-cell-read-win-late-stop-inert`, `scenario:tests/pinned-owner-lane-contract.md#own4a--context-cancellation-ctxcancel-parked-and-ready-fast-and-general-paths-read-win-late-cancel`, `scenario:tests/pinned-owner-lane-contract.md#own4b--owner-close-parked-and-taken-post-close-admitted-ready-call-explicit-close-read-win-close` |
| `LeanIn/Runtime/StreamJob.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/stream-job-queue-contract.md#sj7--join-free-owner-parkwake-strict-route-and-deterministic-call-counts`, `scenario:tests/mpsc-handoff-contract.md#mh8--two-owner-waiters-strict-route-wake-refusal-and-join-free-deterministic-counts` |
| `LeanIn/Runtime/StreamJob.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `LeanIn/Runtime/StreamJob.lean` | `handoff` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c2--common-offertakeclosebackpressure-conventions-classify-every-value-as-stated` |
| `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/stream-job-queue-contract.md#sj7--join-free-owner-parkwake-strict-route-and-deterministic-call-counts`, `scenario:tests/mpsc-handoff-contract.md#mh8--two-owner-waiters-strict-route-wake-refusal-and-join-free-deterministic-counts` |
| `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `LeanIn/Runtime/LaneHandoff/Mpsc.lean` | `handoff` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c2--common-offertakeclosebackpressure-conventions-classify-every-value-as-stated` |

## FI1 — coverage map, contracts and primitive registry closure

**Actor.** A LeanIn maintainer or tooling invocation of
`tests/formal-impact-contract.sh FI1` reading the tracked Markdown, Lean, C and
behavior-contract files.

**Boundary.** The tracked files on disk: `tests/formal-impact-contract.md`,
`leanin-core/LeanInCore/Model/RuntimeContract.lean`, `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`, `LeanIn/Model/EventLoopSeam.lean`, the eight C seam
files, the production Lean seam files, and the referenced behavior-contract pages. No
network service, model call or live clock is reached.

**Given.** The six surface ids and primitive registry are present; the fixture parses
the `## Coverage map`, `## Primitive registry` and `## Disposition table` tables, the
`ObligationId` constructors and `obligationRegister` from
`leanin-core/LeanInCore/Model/RuntimeContract.lean`, requires `LeanIn/Model/EventLoopSeam.lean` present
and parses top-level declarations from the abstract, concrete and event-loop model files, heading slugs of contract
pages, guard-aware production C `LEAN_EXPORT` symbols, and Lean externs from the
closure scan.

**When.** The fixture executes `FI1`: it evaluates the coverage-map, obligation,
declaration, path, link, contract-anchor and primitive-registry closure relations;
executes an affirmative control on the real tree that finds byte-pinned existing
primitives (`np_uv_read`, `np_ctx_raw_register`, `np_pinned_cell_new`,
`np_file_open`, `np_file_error_message`), the
platform-guarded `np_uv_affinity_set` and `np_uv_affinity_get`, the unguarded
`np_uv_pipe_test_configure_next_pair`, pins that the test and benchmark exports
(`np_pinned_cell_is_destroyed`, `np_sync_test_*`, `np_pinned_probe_*`) are not
extracted, and checks model declarations and scenario headings; executes a same-detector
acceptance control on an isolated copy injecting a test-guarded export under
`#ifdef NATIVE_SYNC_TEST` into copied `leanin-core/c/sync_core.c` (accepted, not registered); and
executes same-detector negative self-controls on isolated copies under `mktemp -d`: an
unregistered synthetic C export injected into copied `c/netuv.c`, an unregistered
synthetic Lean extern injected into a copied production Lean file, an unregistered
synthetic C export injected into copied `leanin-core/c/file_core.c`, an unregistered
synthetic Lean extern injected into copied
`leanin-core/LeanInCore/Native/FileCore.lean`, an obligation removed
from the copied map, a mapped model declaration (`SlotInv`) removed from the copied
`leanin-core/LeanInCore/Model/RuntimeContract.lean`, a mapped model declaration (`LoopStep`) removed
from the copied `LeanIn/Model/EventLoopSeam.lean`, a referenced contract scenario
heading removed from its copied page, an export under
`#ifdef F274_UNKNOWN_GUARD` injected into copied `c/netuv.c`, and an export under the
unmodeled platform/compiler guard `#if defined(__GNUC__)` injected into copied
`c/netuv.c` (both setup failures exit 2 with an unknown-preprocessor-guard message).

**Then.** The six required surfaces appear exactly once in the coverage map; every row
has a nonempty scope, resolving paths, one or more declared obligations, resolving model
declarations and one or more resolving contract anchors; the union of mapped obligations
equals the eight declared `ObligationId` constructors and agrees with
`obligationRegister`; every relative link resolves from this page; the registry has one
row per primitive with exactly one surface id and its C source (or `none`), Lean source
(or `none`) matching the extracted source sets; the guard-aware extraction yields 321
production C primitives, 313 Lean externs and 321 registry rows and agrees exactly side by side and as a union; the closure scan over `LeanIn` and `leanin-core/LeanInCore`
finds no extern outside the production seam files; the affirmative control holds; the test-guarded acceptance control is accepted
without registering its export; each negative self-control is rejected by the same
detector with its intended relation failure while the real tree is accepted; and both
unknown-guard setup controls fail closed with exit 2 and the unknown-preprocessor-guard
record.

## FI2 — disposition checker and change-surface controls

**Actor.** A LeanIn maintainer or tooling invocation of
`tests/formal-impact-contract.sh FI2` or
`tests/formal-impact-contract.sh dispose` reading the tracked map, model,
behavior-contract, C and Lean files.

**Boundary.** The tracked files on disk and isolated `mktemp -d` copies of them, plus
temporary disposition and changed-list files supplied through `--disposition` and
`--changed-list`. No network service, model call or live clock is reached.

**Given.** The coverage map maps each surface to source and Lean paths, obligations,
model declarations and behavior-contract anchors; the primitive registry assigns every
production primitive to one surface; the `## Disposition table` has the required header
and separator; and the changed path list names repository-relative paths.

**When.** The fixture executes `FI2`: it runs the same detector and disposition parser
on the real tree and on isolated copies, issuing affirmative controls for an unrelated
changed path (`docs/proof-strategy.md`), each of the three disposition tokens with mapped
evidence on `LeanIn/Runtime/LaneHandoff/MpscControl.lean` on surface `handoff`, and a
synthetic mapped path in a copied tree; invokes the public `dispose` CLI on the mapped
path `LeanIn/Runtime/LaneHandoff/MpscControl.lean` on surface `handoff` for valid-row
acceptance and for rejection of an empty disposition table, an invalid disposition token,
and a `new seam operation` naming an unregistered primitive; and issues negative controls
for a missing disposition, an invalid disposition token, missing required scenario
evidence, unmapped and unknown scenario/model/obligation/primitive evidence tokens, a
`new seam operation` naming an unregistered primitive, an unmapped path/surface pair,
duplicate rows, a missing synthetic disposition row, an injected unguarded C export with
complete dispositions (rejected by the shared closure check, which covers the
`file_core` seam wherever it parses the map, registry, C and Lean files), a missing disposition file
and a malformed disposition table.

**Then.** The public `dispose` CLI accepts an unrelated path with `surfaces=none`; on the
mapped path `LeanIn/Runtime/LaneHandoff/MpscControl.lean` it accepts a valid
`semantics preserved + matching controls` row (exit 0) with a
`dispose|role=disposition|...|surface=handoff|disposition=semantics preserved + matching controls|status=accepted|done=1`
record and a summary record with `mappedPairs=1`, and rejects an empty disposition table,
an invalid disposition token and a `new seam operation` naming an unregistered primitive
at its own assertion (exit 1) with `missing disposition for ... on surface handoff`,
`invalid disposition token` and `unregistered primitive evidence` on standard error;
`dispose` accepts every valid mapped disposition table with one accepted record per
`(path, surface)` pair and a summary record; rejects missing, malformed, duplicate,
unmapped or evidence-incomplete dispositions at its own assertion (exit 1) with the
identifying relation; rejects a changed path whose dispositions are supplied but whose
seam sources carry an unregistered C export at the same closure assertion; treats
missing disposition files and malformed tables as setup failures (exit 2); and prints
`fi2|role=cli-control|...|done=1` and `fi2|...|done=1` records for each control group.
The real tree and isolated copies are never mutated.

## Base-observation roles

At the nominated base revision `f381966217d3c62fa86855e107cc12007a1401f6`, read from an
isolated archive outside the repository, the formal-impact coverage map and primitive
registry surface is absent:

- **Absence evidence (`role=absence-evidence`).** The file-presence detector finds no
  `tests/formal-impact-contract.md` and no `tests/formal-impact-contract.sh`, so no
  registry parser or `FI1`/`FI2`/`dispose`/`base` mode exists. The string and heading
  detectors find no `raw-registry-withdraw`, `wake-waiter`, `owner-stop-close-drain` or
  `loop-ffi` token, no `Coverage map`, `Primitive registry` or `Disposition table`
  heading, no `FI1` or `FI2` mode token, no `dispose --changed` command and no
  `formal-impact-contract` name in the docs, Lean, C, tests and lakefile surfaces. The
  roadmap and spike notes mention the planned issue name only as roadmap metadata; both
  counts are reported separately. No formal-impact coverage map, disposition table or
  disposition checker exists under any name.
- **Detector-validity control (`role=detector-validity-control`).** The same
  file-presence detector resolves base `tests/lower-layer-contract.md` and
  `tests/lower-layer-contract.sh`. The same export and extern detectors resolve
  `LEAN_EXPORT` in base `c/netuv.c` (160 occurrences) and `@[extern` in base
  `LeanIn/Task/Sync.lean` (25 occurrences). The same obligation parser resolves the
  eight `ObligationId` constructors in base `LeanIn/Model/RuntimeContract.lean`. The
  same heading detector resolves `### C1` in base
  `tests/lane-handoff-core-contract.md`. This establishes that the detectors distinguish
  absent formal-impact paths from present contract, model and implementation surfaces.
- **Equivalent exposure (`role=equivalent-exposure`).** The base surfaces that mention
  adjacent concepts are inspected with the same detectors: base
  `tests/lower-layer-contract.md` names `ObligationId` and `obligationRegister` and
  checks the contract model; base `tests/native-sync-contract.md` and
  `tests/lane-handoff-core-contract.md` exercise current native operations; and the base
  model register enumerates eight obligations. None enumerates the native primitives or
  maps operations to obligations and behavior contracts; the surface ids, coverage-map
  heading, primitive-registry table, disposition table and disposition checker are
  absent, and no equivalent map exists under another name.

The base selector prints the three records and exits `3`; it does not stage a cut or
assert a scenario failure. The same contract bytes pass on the final worktree files.

## Limits

- FI1, FI2 and `dispose` are deterministic text and structure checks over tracked
  files. They show that the required surface map, obligation coverage, linked
  declarations, paths, contract anchors, guard-aware primitive registry and per-change
  dispositions agree with the extracted C exports, Lean externs and changed-path list;
  they cannot establish semantic coverage, prove the prose sufficient, discharge an
  obligation, change trusted-base or proof claims, or observe runtime behavior.
- No scenario reaches a network service, a language model or a live clock. All temporary
  copies live under a `mktemp -d` directory outside the repository and are removed on
  exit; no tracked file is written outside this fixture and its Markdown page.
- The base observation reads an isolated archive of
  `f381966217d3c62fa86855e107cc12007a1401f6`; it does not build or execute base code.
  The roadmap and spike mentions of the issue name are metadata, not a map, and are
  reported separately from the absence counts.

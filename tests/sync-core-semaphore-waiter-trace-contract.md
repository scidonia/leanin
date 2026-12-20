# Sync core semaphore, mutex-slice and waiter C trace conformance contract

`leanin-core/c/sync_core.c` implements the native `sync_core` concrete semaphore: a full-width Lean `Nat`
permit count held as one 64-bit fast word plus little-endian base-2^32 cold limbs above it, a
`destroyed` flag, a `.waiters` list and the shared waiter-node shells. The pure-Lean concrete
semaphore state machine in `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` (`CSemState`, `CSemInv`,
`cSemNew`, `cSemTryAcquire`, `cSemTryAcquireLocked`, `cSemRelease`, `cSemPark`, `cSemAttach`,
`cSemCancel`, `cSemNodeNew`, `cSemNodeDestroy`, `cSemDestroy`, `cSemPermitRepr`, `cSemGood*`,
`cSemMutexSlice`) models the same operation family under a single-mutex serialization premise.
The one-permit native mutex slice uses the same concrete semaphore with one initial permit and no
owner check.

This page fixes the empirical conformance boundary between those two implementations for issue
#266: a test-only C driver over the real exported `np_sync_sem_*` / `np_sync_node_*` operations
and a temporary Lean differential harness that executes the concrete semaphore model on the same
script and compares canonical observable trace fields. This contract records **empirical
C-to-concrete-model trace conformance evidence only under the stated assumptions**. It is not a
C-source proof, not a refinement from C semantics or Lean ABI/compiler correspondence, not a
weak-memory proof, not a linearizability, progress or fairness proof, not a concurrent or
interleaved-schedule proof, and it discharges none of the eight obligations (all eight obligations
remain undischarged). A mismatch falsifies conformance on that trace word; success on bounded
traces does not establish universal conformance. No production runtime behavior changes.

## Actor and boundary

**Actor.** A maintainer or developer invokes
`tests/sync-core-semaphore-waiter-trace-contract.sh <scenario>` from the repository root through
the pinned development shell.

**External boundary.** The shell fixture invocation, its exit status and its `|`-separated
`key=value` records. The fixture creates a temporary directory outside tracked paths and removes it
on exit; compiles `leanin-core/c/sync_core.c` with `-DNATIVE_SYNC_TEST` into a temporary object; compiles the
test-only driver (`leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c`) and a temporary Lean harness
importing `LeanInCoreProofs.Model.SyncCoreConcrete`; links the driver, test-native `sync_core.o`, Lean harness
and Lean runtime/toolchain objects into a temporary executable; runs one selected scenario under
bounded watchdog/memory/timeout controls; and compares parsed C and model trace fields. The C
driver executes the real exported `np_sync_sem_*` / `np_sync_node_*` operations in-process and
observes state only through existing read-only `NATIVE_SYNC_TEST` probes; the Lean harness executes
the real concrete Lean model in-process from the built module. No assertion reads a private C
structure or Lean field, a network service, a language model, a live clock, system entropy or
subprocess fan-out beyond the fixture's bounded executable invocation. No tracked file is written
outside the three fixture paths.

**Commands.**

```sh
nix develop -c bash tests/sync-core-semaphore-waiter-trace-contract.sh SWT1
nix develop -c bash tests/sync-core-semaphore-waiter-trace-contract.sh SWT2
nix develop -c bash tests/sync-core-semaphore-waiter-trace-contract.sh SWT3
nix develop -c bash tests/sync-core-semaphore-waiter-trace-contract.sh SWT4
nix develop -c bash tests/sync-core-semaphore-waiter-trace-contract.sh SWT5
nix develop -c bash tests/sync-core-semaphore-waiter-trace-contract.sh SWT6
```

**Exit status.** `0` means every relation of the selected scenario holds. `1` means the scenario's
own assertion, a comparator mismatch or a rejected mutation/negative control fails, including a
mutation/control whose diagnostic lacks the named step, field or relation. `2` is a setup, build,
compile, link, watchdog, memory/precondition failure, malformed script or trace, or a same-run
affirmative/negative control that does not behave as required; exit `2` is never a scenario pass.

## Scenarios

- **SWT1 — scripted semaphore core transitions.** Eight scripted schedules exercise zero-permit
  refusal and idempotent destroy (`zero-refusal`, 6 steps), small count acquire/refuse/release
  (`small-count`, 10), fast-word carry to one cold limb at `2^64` (`max-u64`, 5), one-limb input
  `2^64` (`one-limb`, 5), three-cold-limb input `2^128` with limbs `[0,0,1]` (`multi-limb`, 5),
  six-cold-limb representation at `2^256-1` with a fast-word decrement and increment
  (`max-256bit`, 5), zero-then-full releases
  (`zero-then-full`, 6), and a 512-step `max-width-bounds` schedule (`new 2^256-2`; sixteen nodes;
  sixteen attaches at the maximum scalar waiter id `9223372036854775807`; sixteen served parks;
  sixteen preparing cancels; sixteen destroys; 256 releases to `2^256+238` with seven cold limbs;
  and 175 acquired tryAcquires). Each emits
  `trace|role=differential|case=<name>|steps=<n>|mismatches=0|done=1`; the batch record is
  `batch|role=differential|scripts=8|steps=554|mismatches=0|done=1` and the summary is
  `swt1|role=summary|scripts=8|steps=554|mismatches=0|done=1`.
- **SWT2 — waiter-node lifecycle and wake batches.** Eight scripted schedules exercise
  unsorted node-id creation and sorted node output (`node-ordering`, 10), attach storage and
  duplicate/parked drop (`attach-rules`, 7), served park, refusal and parked linking
  (`park-serve-refuse`, 14), release detaching parked waiters to taken with a sorted multiset
  wake batch (`parked-waiter-release`, 11), parked cancel and destroy (`parked-cancel-destroy`,
  12), semaphore destroy detaching waiters (`destroy-detaches-waiters`, 13), served park then node
  destroy and idempotent node destroy (`serve-then-destroy`, 10), and three waiters parked in id
  order with a sorted `[60,61,62]` wake multiset (`multiple-waiters-order`, 12). Each emits its
  differential trace record; the batch and summary records are
  `batch|role=differential|scripts=8|steps=89|mismatches=0|done=1` and
  `swt2|role=summary|scripts=8|steps=89|mismatches=0|done=1`.
- **SWT3 — bounded deterministic exhaustive and seeded schedules.** Three fixed batches run with
  no clock or entropy dependence in one process:
  - `exhaustive-core`: initial permits `{0,1,2}`, all sequences of length 1 through 3 over
    `tryAcquire`, `tryAcquireLocked`, `release`, `destroySem` after `new <permits>` — **252
    schedules, 936 steps**;
  - `exhaustive-waiter`: initial permits `{0,1}`, one pre-created node (`new <permits>` +
    `newNode 0` setup), all sequences of length 1 through 2 over `attachNode 0 <id>`,
    `parkNode 0`, `cancelNode 0`, `destroyNode 0` with a fresh waiter id per attach step —
    **40 schedules, 152 steps**;
  - `generated-seeded`: fixed seeds `1`, `266`, `4242`, 32 schedules per seed, length
    `1 + (i mod 12)`, node count `i mod 3`, initial permits drawn from
    `{0,1,2,5,18446744073709551616}`, and a fixed 64-bit wrapping LCG
    (`state * 6364136223846793005 + 1442695040888963407`) choosing among the core and node
    operations — **96 schedules, 765 steps**.
  The batch record is `batch|role=differential|schedules=388|steps=1853|mismatches=0|done=1` and
  the summary is `swt3|role=summary|batches=3|schedules=388|steps=1853|mismatches=0|done=1`.
- **SWT4 — comparator mutation, trace parser and driver parser controls.** Two valid positive
  base scripts (`waiter-wake-base`, 15 steps; `full-width-permit-base`, 6 steps) are accepted by
  the same comparator (`ctl|role=positive-control|case=<base>|accepted=1|steps=<15|6>|done=1`).
  Fifteen single-field mutations are rejected with `ctl|role=mutation-control|case=<name>|rejected=1|step=<n>|field=<f>|done=1`:
  `outcome` (step 11), `permit-low` (step 5 `sem.low`), `permit-zero` (step 5 `sem.zero`),
  `permit-limbs-count` (step 1 `sem.limbs`), `permit-limb-value` (step 1 `sem.limb0`),
  `destroyed` (step 6 `sem.destroyed`), `waiters-count` (step 6 `sem.waiters`), `node-state`
  (step 6 `node.0.state`), `node-waiter` (step 4 `node.0.waiter`), `node-linked` (step 6
  `node.0.linked`), `node-list-kind` (step 6 `node.0.listKind`), `wake-id` (step 9 `wakes`),
  `wake-multiplicity` (step 9 `wakes`), `wake-removed` (step 9 `wakes`), and `returned-waiter`
  (step 8 `value`). A `swapped-traces` control swaps the two traces and is rejected with a named
  `step=1 field=sem.zero` diagnostic. Three trace parser controls (`truncated-steps`,
  `truncated-line`, `malformed-line`) are rejected by the parser/comparator, with `truncated-steps`
  naming `step=15 field=steps`. Twelve driver parser negative controls (`unknown-op`,
  `missing-node`, `duplicate-node`, `duplicate-new`, `first-op-not-new`, `permit-overflow`,
  `id-overflow`, `malformed-line`, `malformed-permit`, `step-overflow`, `node-overflow`,
  `token-overflow`) each exit `2` with `parse|role=driver-parser|case=<name>|accepted=0|status=2|diagnostic=<...>|done=1`,
  while a valid script through the same parser exits `0` with
  `parse|role=driver-parser|case=valid|accepted=1|steps=3|done=1`. The summary is
  `swt4|role=summary|positive=2|fieldMutations=15|swapped=1|traceParserControls=3|driverNegativeControls=12|driverPositiveControl=1|done=1`.
- **SWT5 — documentation, assumptions and limits detector.** A structural text detector accepts
  this page and eight documentation pages (`docs/design/13-runtime-contract.md`,
  `docs/proof-strategy.md`, `docs/primitive-theory.md`, `docs/decisions.md`,
  `docs/design/00-glossary.md`, `docs/interface.md`, `docs/design/03-synchronization.md`,
  `tests/lower-layer-contract.md`) when the 18 common issue #266 semaphore/waiter terms and the
  15 contract-specific terms are present and the retired absent-harness, discharged-obligation
  and universal-conformance claims are absent. In the same invocation it accepts a valid isolated
  copy and rejects six isolated-copy negative controls: `c-source-proof`, `weak-memory-proof`,
  `abi-ffi-proof`, `discharged-obligations`, `removed-limits`, and `stale-claim-present`, which
  appends the retired issue-#266 absent-harness claim to an isolated copy of `docs/interface.md`
  and requires the exact `stale-term: docs/interface.md: ...` log line. The
  summary is `swt5|role=summary|pages=9|commonTerms=18|contractTerms=15|negativeControls=6|done=1`.
- **SWT6 — test-only probe and production-archive boundary.** The test-native object compiled
  with `-DNATIVE_SYNC_TEST` exposes the 11 trace probes `np_sync_test_sem_destroyed`,
  `np_sync_test_sem_waiters`, `np_sync_test_sem_permits_low`, `np_sync_test_sem_permits_zero`,
  `np_sync_test_sem_permits_limbs`, `np_sync_test_sem_permits_limb`,
  `np_sync_test_node_state`, `np_sync_test_node_has_waiter`, `np_sync_test_node_waiter`,
  `np_sync_test_node_list_kind`, `np_sync_test_node_linked`. The production object and the
  production `leanin-core/.lake/build/lib/libsync_core.a` from `lake build sync_core` expose all 25 production symbols as
  defined text (`T`) with `missing=0` and carry zero `np_sync_test_*` symbols. Preprocessor counts
  show the 11 probes occur only with `NATIVE_SYNC_TEST` while the production control
  `np_sync_sem_new` appears in both; the same symbol detector resolves production
  `np_sync_sem_new` and the test probes as affirmative controls. The summary is
  `swt6|role=summary|object=sync_core.o|requiredSymbols=25|missing=0|productionTestSymbols=0|productionObjectTestSymbols=0|testProbes=11|preprocessorProdTestSymbols=0|preprocessorTestProbeMatches=11|preprocessorControl=1|done=1`.

## Script grammar

One operation per non-empty line; blank lines and lines whose first non-whitespace character is `#`
are ignored. Whitespace is ASCII space, tab or carriage return. One semaphore per script; the first
operation must be `new`, and exactly one `new` is allowed per script. Zero permits are accepted.

```text
new <permits:decimal Nat>
destroySem
tryAcquire
tryAcquireLocked
release
newNode <nodeId:u64>
destroyNode <nodeId:u64>
attachNode <nodeId:u64> <waiterId:scalar Nat>
parkNode <nodeId:u64>
cancelNode <nodeId:u64>
```

- `permits` is 1 through 78 decimal digits, bounded by `2^256 - 1`, with no narrowing. Observed cold
  limbs after operations are bounded to at most 7 (input at most `2^256-1` plus at most 512
  releases); a limb count above 7 is a setup error, never truncation.
- `nodeId` is a decimal `u64` of 1 through 20 digits, unique per script, created by `newNode` before
  any operation refers to it; handles remain addressable after node destruction and idempotent
  destroy.
- `waiterId` is a decimal scalar Lean `Nat` of 1 through 19 digits, bounded by
  `LEAN_MAX_SMALL_NAT` (`9223372036854775807`).
- Script limits: at most 512 steps, 16 nodes, 8 tokens per line, 80 bytes per token, NUL-free
  tokens; one trace record at most 8192 bytes; total trace at most `512 * 8192 = 4,194,304` bytes
  (4 MiB). Per-record formatter truncation or total trace overflow is a setup failure (exit `2`),
  never a partial record, comparator mismatch or pass.
- Validation failures (exit `2`): unknown op, wrong argument count, malformed/overflowing decimal,
  permit overflow, scalar waiter-id overflow, duplicate/absent `new`, first op not `new`, duplicate
  node id, missing node handle, node-table overflow, step overflow, NUL byte, token/line shape
  overflow.
- Driver call pairing under the single-mutex premise: `tryAcquireLocked` is wrapped in
  `np_sync_sem_lock`/`np_sync_sem_unlock`; `parkNode` is wrapped in
  `np_sync_sem_lock`/`np_sync_sem_unlock` around `np_sync_sem_park_locked`; `tryAcquire`,
  `release`, `destroySem`, `attachNode`, `cancelNode` take the core lock internally; `newNode` and
  `destroyNode` call the shared node exports (node destroy locks the node's owner lock if set).
  Script order is the sole transition order; the model maps script steps to atomic concrete-model
  operations under the documented single-mutex serialization premise.

## Canonical trace grammar

One line per executed script step, 1-based:

```text
trace|step=<n>|op=<name>|outcome=<canonical>|value=<waiterId|->|wakes=<sorted ids or ->|sem=<destroyed>:<waiters>:<permitsLow>:<permitsZero>:<permitsLimbs>:<limb0,...>|nodes=<id@state:waiter:linked:listKind,...>
```

- `outcome` canonical values: `new=ok`; `destroySem=ok`; `tryAcquire`/`tryAcquireLocked` =
  `acquired` or `none`; `release=ok`; `newNode=ok`; `destroyNode=ok`;
  `attachNode=stored|dropped`; `parkNode=parked|refused|served`;
  `cancelNode=none|<waiterId>`.
- `value` is the returned waiter id for `cancelNode` when `some`, else `-`.
- `wakes` is the sorted multiset (multiplicity preserved) of returned waiter descriptor ids for
  `release`, comma-separated, or `-` when empty; other operations emit `-`. C builds wake lists in
  reverse chain order; normalization compares sorted multisets.
- `sem` is `destroyed` (0/1), waiter-list length, permit low word
  (`np_sync_test_sem_permits_low`), zero flag (`np_sync_test_sem_permits_zero`), cold limb count
  (`np_sync_test_sem_permits_limbs`), and comma-separated limbs
  `np_sync_test_sem_permits_limb(0..limbs-1)` or `-` when no limbs. The model computes the same low
  word, zero flag, normalized base-2^32 cold limbs and limb list from the concrete model's
  full-width `permits : Nat` (`cSemPermitRepr`).
- `nodes` is `-` when no node exists, otherwise created nodes sorted ascending by node id, each as
  `<id>@<state>:<waiter|none>:<linked 0|1>:<listKind 0|1|2|3>`, where state is
  `preparing|parked|taken|cancelled|done`; semaphore waiter list kind is 3 and channel kinds 1/2 do
  not occur on this path. `np_sync_test_node_waiter` carries the scalar waiter id when attached.
- Excluded from trace and comparison: wake order (normalized to sorted multiset), ghost counters,
  `ownerLockHeld`, node sequence number, class readiness/finalizer counters, descriptor fields
  beyond the scalar waiter id (`owner=none`, `generation=0`, `policy=.strict` fixed defaults),
  thread/interleaving identity, error text and allocation/limb-growth failure paths.

## Operation-to-model and probe mapping

| C operation / probe | Concrete model | Normalization and comparison |
| --- | --- | --- |
| `np_sync_sem_new(permits)` | `cSemNew(permits)` | full-width permit count preserved; zero accepted; low word and cold limbs compared |
| `np_sync_sem_destroy` | `cSemDestroy` | idempotent; destroyed flag, waiters, permits and node states compared; ghost state not compared |
| `np_sync_sem_try_acquire` | `cSemTryAcquire` | `1` → `acquired`, `0` → `none` |
| `np_sync_sem_try_acquire_locked` | `cSemTryAcquireLocked` | `1` → `acquired`, `0` → `none`; driver holds the core lock |
| `np_sync_sem_release` | `cSemRelease` | `ok`; returned waiter descriptors compared as a sorted multiset; permits and node states after detach |
| `np_sync_sem_park_locked` | `cSemPark` | `0` → `parked`, `1` → `refused`, `2` → `served`; driver holds the core lock |
| `np_sync_sem_attach_node` | `cSemAttach` | `1` → `stored`, `0` → `dropped`; scalar waiter identity/presence compared |
| `np_sync_sem_cancel_node` | `cSemCancel` | `none` or returned waiter id in outcome and value; node state/waiter/linked/listKind |
| `np_sync_node_new` / `destroy` | `cSemNodeNew` / `cSemNodeDestroy` | node state, waiter, linked and list kind; node sequence excluded |
| `np_sync_test_sem_*` probes | observable projection of `CSemState` | destroyed, waiters, low word, zero flag, cold limb count and limbs; ghost fields excluded |
| `np_sync_test_node_*` probes | node/list projection | state, has-waiter, borrowed waiter id, linked and list kind |

`CWaitDesc` uses the fixed script defaults through `cSemDesc`: `waiter = WaiterId(waiterId)`,
`owner = none`, `generation = 0`, `policy = .strict`, because the native semaphore waiter path
carries no owner/route/generation/policy metadata.

## Platform, threading, ABI and build assumptions

- **Single-threaded serialized driver.** Scripts run on one thread in script order; there are no
  concurrent operations, racing destroy/cancel, asynchronous wakes, or interleaved ready-check/park
  slow paths. The scripted operation order is the sole transition order.
- **Mutex premise.** Core state is protected by the one `pthread_mutex_t` in `sync_sem_t` (and a
  node's owner lock); exported fast/attach/cancel calls take it themselves and locked calls are
  wrapped by the driver. The concrete model's single-mutex serialization premise is therefore the
  observed sequential execution model, not a concurrency or weak-memory theorem. Mutex memory
  ordering beyond mutual exclusion and serial execution is not tested.
- **Lean C ABI and scalar values.** The temporary test-native object is compiled
  `-DNATIVE_SYNC_TEST` against the pinned Lean toolchain headers and linked with a temporary Lean
  harness importing the built `LeanInCoreProofs.Model.SyncCoreConcrete`. Waiter descriptors are scalar Lean
  `Nat` values bounded by `LEAN_MAX_SMALL_NAT`; permit counts are full-width Lean `Nat` values
  constructed through the pinned Lean C API and observed through existing permit probes.
  Ownership, marking, refcount, finalizer and GC behavior is covered by existing native-sync
  controls, not by this scalar driver. Tested platform: Linux x86_64 with the repository's pinned
  Lean toolchain; no other platform, compiler, ABI or FFI compatibility claim is made.
- **No Lake target and no tracked writes.** The fixture compiles into a temporary directory and
  removes it on exit; the temporary Lean harness is generated there, and the production archive is
  inspected read-only.

## Test-only probes and production boundary

The eleven probes read by the differential trace are existing read-only probes inside
`#ifdef NATIVE_SYNC_TEST` in `leanin-core/c/sync_core.c`: `np_sync_test_sem_destroyed`,
`np_sync_test_sem_waiters`, `np_sync_test_sem_permits_low`, `np_sync_test_sem_permits_zero`,
`np_sync_test_sem_permits_limbs`, `np_sync_test_sem_permits_limb`,
`np_sync_test_node_state`, `np_sync_test_node_has_waiter`, `np_sync_test_node_waiter`,
`np_sync_test_node_list_kind`, `np_sync_test_node_linked`. They allocate nothing, mutate nothing,
take no lock (single-threaded test use) and are absent from a production compile and the production
`leanin-core/.lake/build/lib/libsync_core.a` archive. The production object and archive expose the 25 production
`np_sync_chan_*`, `np_sync_node_*` and `np_sync_sem_*` entries as defined text and carry zero
`np_sync_test_*` symbols.

## Base observation

At the nominated pre-item base revision `f6d09dae536d347972850f9231f586212bb702a4` (`f6d09da`),
observed in an isolated archive outside the repository, the intended external boundary is a
**new surface**: a test-only semaphore/waiter C trace driver plus a temporary Lean differential
harness comparing real `c/sync_core.c` exports against the pure concrete semaphore/waiter model is
genuinely absent under any name. No reconstructed cut or staged cut was made for this boundary.

The same detector was run in three separately named roles on the base:

- **absence-evidence.** File-presence detection found none of the three new paths
  `tests/sync-core-semaphore-waiter-trace-contract.md`,
  `tests/sync-core-semaphore-waiter-trace-contract.sh`,
  `tests/sync-core-semaphore-waiter-trace-driver.c` (`0/3`). Whole-archive fixed-string detection
  had `0` matches for `SWT1`, `SWT2`, `SWT3`, `SWT4`, `SWT5`, `SWT6`, `swt1|role=summary`,
  `swt5|role=summary`, `c266_sem_trace_script` and `sync-core-semaphore-waiter-trace-contract`.
  No semaphore/waiter model-differential trace harness exists in the base paths checked.
- **detector-validity-control.** The same file-presence and fixed-string/symbol detectors on the
  same archive resolve existing channel trace paths and strings (`tests/sync-core-channel-trace-contract.*`,
  `CCT1`-`CCT6`, `c265_trace_script`, `Script grammar`, `Canonical trace grammar`), existing
  `tests/native-sync-contract.*` and `tests/native-sync/fixture.lean` with probe extern names, and
  base `c/sync_core.c` production symbols (`np_sync_chan_new`, `np_sync_sem_new`,
  `np_sync_sem_release`, `np_sync_node_new`/`destroy`) and read-only probes including
  `np_sync_test_sem_permits_low` at `c/sync_core.c:1031`, `np_sync_test_sem_permits_zero`,
  `np_sync_test_sem_permits_limbs`, `np_sync_test_sem_permits_limb`,
  `np_sync_test_chan_buffer_at`, `np_sync_test_node_waiter` and the node probes. The zero counts
  are therefore absence, not a dead detector.
- **equivalent-exposure.** `tests/sync-core-channel-trace-contract.*` covers only channel
  ring/close/node operations and channel wake lists, contains no `CSem*`/`cSem*` names and states
  its scope excludes semaphore or mutex model coverage. `tests/native-sync-contract.*` and its
  fixtures exercise native exports directly with boxed sentinels and scalar probes, mention
  neither `LeanIn.Model.RuntimeContract` nor concrete `CSem*`/`cSem*` operations and emit no
  operation-trace differential record. `tests/lower-layer-contract.*` LL4 checks model
  declarations and proofs with no C driver or trace comparator, and
  `tests/formal-impact-contract.*` is a structural map and primitive inventory. No equivalent
  semaphore/waiter C-to-concrete-model trace driver, script grammar, comparative trace harness or
  model-differential record exists under another name at base.

## Negative and mutation controls

- **Comparator affirmative controls.** The same comparator accepts both unmodified valid C/model
  pairs in the same invocation as the mutation controls.
- **Single-field mutations.** Outcome, permit low word, zero flag, limb count, limb value,
  destroyed flag, waiter count, node state, node waiter, node linked flag, node list kind, wake id,
  wake multiplicity, wake removal and returned waiter value are each rejected with a named
  `step=<n> field=<f>` diagnostic; swapped traces are rejected at `step=1 field=sem.zero`.
  Truncated step lists, truncated lines and malformed lines are rejected by the same
  comparator/parser with a named diagnostic. A control accepted or reporting an unexpected
  diagnostic fails the scenario.
- **Driver/parser negative controls.** Unknown op, missing node handle, duplicate node id,
  duplicate `new`, first op not `new`, permit overflow, waiter-id overflow, malformed argument
  count, malformed permit, step overflow, node-table overflow and token overflow each exit `2`
  through the same parser with a named diagnostic; a valid script through that parser exits `0`
  with `accepted=1`.
- **Documentation detector.** The nine real pages and a valid isolated copy are accepted, and six
  isolated-copy negative controls are rejected by the same detector in the same invocation:
  `c-source-proof`, `weak-memory-proof`, `abi-ffi-proof`, `discharged-obligations`,
  `removed-limits`, and `stale-claim-present`, which inserts the retired issue-#266
  absent-harness claim into `docs/interface.md` and requires the exact
  `stale-term: docs/interface.md: ...` log line.
- **Probe/archive detector.** The test-native object exposes all eleven trace probes while the
  production object and archive expose the production symbols and zero test probe symbols; the
  same symbol detector resolves the production affirmative controls.

## Limits

This contract records **empirical C-to-concrete-model trace conformance only** on the listed
bounded scripted and deterministic generated schedules under the single-threaded, serialized
`pthread_mutex_t` and pinned Lean C ABI assumptions. It is **not** a C-source proof, not a
refinement from C semantics or Lean wrappers, not a compiler/FFI/ABI correspondence proof, not a
weak-memory or atomic-ordering proof, not a linearizability, progress or fairness proof, not a
concurrent or interleaved-schedule proof, and not a universal conformance claim. A mismatch
falsifies conformance on that trace word; success on bounded traces does not establish universal
conformance. The native mutex is a one-permit semaphore with no owner check; this fixture does not
claim matched-right mutex exclusion, owner identity or linearizability. Allocation failure,
limb-growth panic paths, GC/finalizer interleavings, boxed payload ownership and production runtime
behavior are not exercised. All eight refinement obligations remain undischarged and no runtime/API
route changes.

Wake order is normalized as a sorted multiset because C builds its `List Waiter` in reverse chain
order while the model returns waiter-list order; cold permit limbs are the normalized little-endian
base-2^32 limbs above the 64-bit fast word; node sequence, class readiness, finalizer counters and
model ghost/shell fields are not observed; descriptor fields beyond the scalar waiter id use the
fixed defaults. The driver uses scalar Lean Nat waiter descriptors and full-width Lean Nat permits
under the pinned Lean C ABI, a `-DNATIVE_SYNC_TEST` probe-only build, single-threaded serialized
execution behind the semaphore's `pthread_mutex_t`, and a bounded fixed-array footprint: 512
steps, 16 nodes, 8 tokens per line, 80-byte tokens, 19-digit scalar ids (`LEAN_MAX_SMALL_NAT`),
20-digit `u64` node ids, 78-digit permits bounded by `2^256-1`, at most 7 cold limbs and an
8192-byte worst-case record with a 4,194,304-byte total trace buffer. Per-record formatter
truncation or total trace overflow is a setup failure (exit `2`), never a partial record or pass.

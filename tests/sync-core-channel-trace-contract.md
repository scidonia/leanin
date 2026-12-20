# Sync core channel C trace driver and differential conformance contract

`leanin-core/c/sync_core.c` implements the native `sync_core` channel ring, closed/destroyed flags, parked
waiter-node lists and wake batch construction. The pure-Lean concrete channel state machine in
`leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` (`CChanState`, `CChanInv`, `cChanNew`, `cChanTrySend`,
`cChanTryRecv`, `cChanClose`, `cChanDestroy`, `cChanNodeNew`, `cChanNodeDestroy`, `cChanParkSend`,
`cChanParkRecv`, `cChanAttach`, `cChanCancel`, `cChanFinishWake`, `cChanProject`) models the same
operation family under a single-mutex serialization premise.

This page fixes the empirical conformance boundary between those two implementations: a test-only C
driver over the real exported `np_sync_chan_*` / `np_sync_node_*` operations and a temporary Lean
differential harness that executes the concrete model on the same script and compares canonical
observable trace fields.

**This is empirical C-to-concrete-model trace conformance evidence only under the stated
assumptions.** It is not a C-source proof, not a refinement from C semantics or Lean ABI/compiler
correspondence, not a weak-memory proof, not a linearizability, progress or fairness proof, not a
concurrent or interleaved-schedule proof. The issue #265 channel trace evidence is
channel-scoped and is not semaphore or mutex model coverage; the issue #266 concrete
semaphore/mutex/waiter model and SWT trace evidence
(`tests/sync-core-semaphore-waiter-trace-contract.md`) are separate, and it discharges none of
the eight obligations. A mismatch falsifies conformance on that trace word; success on bounded traces
does not establish universal conformance. No production runtime behavior changes.

## Actor and boundary

**Actor.** A maintainer or developer invokes
`tests/sync-core-channel-trace-contract.sh <scenario>` from the repository root through the pinned
development shell.

**External boundary.** The shell fixture invocation, its exit status and its `|`-separated
`key=value` records. The fixture builds a temporary `-DNATIVE_SYNC_TEST` object of `leanin-core/c/sync_core.c`,
compiles the test-only driver (`leanin-core-proofs/C/sync-core-channel-trace-driver.c`) and a temporary Lean harness
importing `LeanInCoreProofs.Model.SyncCoreConcrete`, links them with the Lean toolchain, and runs the harness.
The driver executes the real exported C operations in-process; the harness executes the concrete
model in-process from the built module. No assertion reads a private Lean field, a private C
structure, a network service, a language model, a live clock or system entropy.

**Commands.**

```sh
nix develop -c bash tests/sync-core-channel-trace-contract.sh CCT1
nix develop -c bash tests/sync-core-channel-trace-contract.sh CCT2
nix develop -c bash tests/sync-core-channel-trace-contract.sh CCT3
nix develop -c bash tests/sync-core-channel-trace-contract.sh CCT4
nix develop -c bash tests/sync-core-channel-trace-contract.sh CCT5
nix develop -c bash tests/sync-core-channel-trace-contract.sh CCT6
```

**Exit status.** `0` means every relation of the selected scenario holds. `1` means a scenario
assertion or comparator mismatch failed, including a rejected mutation control whose diagnostic did
not name the expected step and field. `2` is a setup, build, compile, link, watchdog, precondition or
script-parser failure and is never a scenario pass.

## Scenarios

- **CCT1 — scripted trace and transition conformance.** Eight scripted schedules exercise
  capacity-0 refusal (`new=err`), capacities `1`, `2`, `5`, `12` and `unbounded`, FIFO ordering,
  ring wrap, ring growth from `8` to `12` and from `8` to `16`, full/empty/closed refusals, ready
  codes, close drain and sticky close, idempotent `destroyChan`, and a maximum-width bounds
  schedule `max-width-bounds` (512 steps: `new 128`; 16 `newNode` steps; 16 `attachNode` steps
  storing the 19-digit maximum scalar waiter id `9223372036854775807` on each node; 128 `send`
  steps with the 19-digit maximum scalar payload id `9223372036854775807` filling the 128-entry
  buffer; and 351 further full-capacity `send` steps) as scripted. Each scripted schedule must
  produce a `trace|role=differential|...` record with the expected step count (`[1, 18, 14, 17,
  30, 22, 9, 512]`, total `623` across `8` scripts) and `mismatches=0`.
- **CCT2 — waiter-node lifecycle and wake-batch conformance.** Scripted schedules cover node
  creation in unsorted id order, attach stored/dropped, parked sender/receiver linking and list
  kind, repeated park refusal, cancel preparing/parked/taken/done, destroy in preparing, cancelled,
  parked and done phases, idempotent destroy, multiple parked receivers woken by one send, multiple
  parked senders woken by one receive, and close waking both lists (with wake descriptors sorted as
  a multiset). Each schedule has the expected step count and `mismatches=0`.
- **CCT3 — bounded deterministic exhaustive and seeded schedules.** The same differential oracle
  runs three fixed batches with no clock or entropy dependence:
  - `exhaustive-channel`: capacities `1` and `2`, all sequences of length 1 through 3 over the
    alphabet `send`, `recv`, `close`, `readySend`, `readyRecv` with fresh payload/credit/notice/
    waiter ids per step — **310 schedules, 1170 steps**;
  - `exhaustive-node`: capacities `1` and `2`, node counts `1` and `2` (nodes created in ascending
    id order), all sequences of length 1 through 2 over `attachNode 0`, `parkSend 0`,
    `parkRecv 0`, `cancelNode 0`, `destroyNode 0` — **120 schedules, 520 steps**;
  - `generated-seeded`: fixed seeds `1`, `265` and `4242`, 32 schedules per seed, lengths `1`
    through `12`, capacities drawn from `{1, 2, 5, 12}` and node counts from `{0, 1, 2}` using
    a fixed 64-bit wrapping LCG (`state * 6364136223846793005 + 1442695040888963407`). Each
    schedule's initial PRNG state is derived from both seed and schedule index as
    `g0.s = seed * 6364136223846793005 + UInt64.ofNat (idx + 1)` (wrapping `UInt64`) before the
    first `Gen.next` draw; fresh monotonic ids are used — **96 schedules, 810 steps**.
  Total **526 schedules, 2500 steps** in one harness process with no subprocess fan-out. Every
  schedule's C and model traces must match; a trace mismatch fails the scenario.
- **CCT4 — comparator mutation and negative controls.** On one valid 15-step mutation base script,
  the same comparator accepts the unmodified C/model pair (`positive-control|accepted=1`) and
  rejects each single-field mutation with a named `step=<n> field=<f>` diagnostic: send outcome,
  wake id changed, wake multiplicity duplicated, wake removed, received value, buffer payload
  order, buffer payload count, ring geometry (`size`, `head`, `tail`, `ringCap`), `closed`,
  `destroyed`, node `state`, node `waiter`, node `linked`, node `listKind`, and swapped traces
  between two schedules. Truncated step lists and truncated/malformed trace lines are rejected by
  the same comparator/parser with a named diagnostic. Separately, the script parser/driver control
  mode must reject unknown op, missing node handle, duplicate node creation, capacity overflow,
  scalar-id overflow and malformed argument count with exit `2` and a named diagnostic, while a
  valid script through the same parser exits `0` with `accepted=1`.
- **CCT5 — documentation, assumptions and limits detector.** A structural text detector accepts
  this page and the owned P264/#265 documentation pages (`docs/design/13-runtime-contract.md`,
  `docs/proof-strategy.md`, `docs/design/00-glossary.md`, `docs/interface.md`,
  `tests/lower-layer-contract.md`) when the issue #265 empirical harness statements, assumptions,
  and non-proof/non-discharge limits are present and the retired issue-#265 absent-harness
  claim is absent. In the same invocation it runs five negative controls on isolated copies:
  four near-miss copies claiming a C-source proof, a weak-memory proof, discharged obligations or
  the limits removed, and one `stale-claim-present` control that inserts the retired
  absent-harness claim into an isolated copy of `docs/interface.md` and requires rejection with
  the exact `stale-term: docs/interface.md: ...` log line. Its summary record is
  `cct5|role=summary|pages=6|commonTerms=15|contractTerms=13|negativeControls=5|done=1`.
- **CCT6 — test-only probe and production-archive boundary.** The test-native object compiled with
  `-DNATIVE_SYNC_TEST` defines `np_sync_test_chan_buffer_at`, `np_sync_test_node_waiter` and the
  existing `np_sync_test_chan_size` control; a production `-DNATIVE_SYNC_TEST`-less compile and the
  production `leanin-core/.lake/build/lib/libsync_core.a` expose all 25 required production symbols as defined text (`T`) and
  carry zero `np_sync_test_*` symbols: the 13 channel entries `np_sync_chan_new`,
  `np_sync_chan_destroy`, `np_sync_chan_try_send`, `np_sync_chan_try_recv`, `np_sync_chan_close`,
  `np_sync_chan_lock`, `np_sync_chan_unlock`, `np_sync_chan_send_ready_locked`,
  `np_sync_chan_recv_ready_locked`, `np_sync_chan_park_send_locked`,
  `np_sync_chan_park_recv_locked`, `np_sync_chan_attach_node`, `np_sync_chan_cancel_node`; the two
  node entries `np_sync_node_new`, `np_sync_node_destroy`; and the 10 semaphore entries
  `np_sync_sem_new`, `np_sync_sem_destroy`, `np_sync_sem_try_acquire`, `np_sync_sem_release`,
  `np_sync_sem_lock`, `np_sync_sem_unlock`, `np_sync_sem_try_acquire_locked`,
  `np_sync_sem_park_locked`, `np_sync_sem_attach_node`, `np_sync_sem_cancel_node`. Preprocessor
  counts show the two new probes present only with the test define while the production control
  `np_sync_chan_new` appears in both. The same symbol detector resolves production
  `np_sync_chan_new` and the existing `np_sync_test_chan_size` probe as its affirmative controls.

## Script grammar

One operation per non-empty line; blank lines and lines whose first non-whitespace character is `#`
are ignored. Whitespace is ASCII space, tab or carriage return. One channel per script; the first
operation must be `new`, and a `new` that fails (`capacity 0`) may be the only operation.

```
new <capacity:u64|unbounded|0>
newNode <nodeId>
destroyNode <nodeId>
destroyChan
send <payloadId> <creditId> <noticeId>
recv <waiterId>
close <noticeId>
readySend
readyRecv
parkSend <nodeId>
parkRecv <nodeId>
attachNode <nodeId> <waiterId>
cancelNode <nodeId>
```

`capacity` is a decimal `u64` of at most 20 digits or the symbolic token `unbounded` mapped to
`2^64` (`cMaxU64 + 1`) in both driver and model. `creditId` and `noticeId` are model-only ghost
identifiers validated for schedule correspondence; the native calls do not take them. `payloadId`,
`waiterId`, `creditId` and `noticeId` are scalar Lean `Nat` identities of at most 19 decimal digits
bounded by `LEAN_MAX_SMALL_NAT` (`9223372036854775807`; the driver constructs and decodes scalar
values through the pinned Lean C API). `nodeId` is a unique logical `u64` id of at most 20 decimal
digits created by `newNode` before any operation refers to it; channel geometry and node ids are
emitted as 20-digit-bounded `u64` fields, and node ids are emitted sorted ascending. Script
limits: at most `512` steps, at most `16` nodes, tokens at most 63 bytes and at most 8 tokens per
line.

Script validation failures are setup failures (exit `2`), never a trace step and never a pass:
unknown op, wrong argument count, malformed/overflowing decimal, capacity or scalar-id overflow,
duplicate `new`, first op not `new`, operation after failed `new 0`, duplicate node id, missing
node handle, node-table overflow, step overflow, NUL byte, token or line shape overflow.

## Canonical trace grammar

One line per executed script step, 1-based:

```
trace|step=<n>|op=<name>|outcome=<canonical>|value=<pid|->|wakes=<sorted ids or ->|chan=<capLow>:<capUnbounded>:<ringCap>:<size>:<head>:<tail>:<closed>:<destroyed>:<senders>:<receivers>:<buffer ids>|nodes=<id@state:waiter:linked:listKind,...>
```

- `outcome` canonical values: `new=ok|err`; `newNode=ok`; `destroyNode=ok`; `destroyChan=ok`;
  `send=closed|full|sent`; `recv=value|empty|closed`; `close=ok`; `readySend=0|1|2`;
  `readyRecv=0|1|2`; `parkSend`/`parkRecv=parked|refused|closed`; `attachNode=stored|dropped`;
  `cancelNode=none|<waiterId>`.
- `value` is the received payload id for a `recv` value outcome and `-` otherwise.
- `wakes` is the returned waiter descriptor id multiset for `send`, `recv` and `close`, rendered
  ascending with multiplicity preserved, comma-separated, or `-` when empty. Other operations emit
  `-`.
- `chan` is `-` when `new` failed and the channel was never created; otherwise the observable
  geometry and flags from the probes, sender and receiver list lengths, and the buffered payload
  ids in logical head-to-tail order (comma-separated, or `-` when empty).
- `nodes` is `-` when no node exists; otherwise created nodes sorted by ascending node id, each as
  `<id>@<state>:<waiter|none>:<linked 0|1>:<listKind 0|1|2|3>`, where state is
  `preparing|parked|taken|cancelled|done`, listKind is `0` none, `1` senders, `2` receivers, `3`
  waiters. Channel nodes use kinds `1` and `2`; `3` is reserved for semaphore waiters and does not
  occur on the channel path.
- Excluded from the trace and comparison: wake list order (normalized to sorted multiset), model
  ghost fields (`CChanGhost`), `shellRefs`, `descriptorDrops`, `ownerLockHeld`, `wakeChain`,
  `wakeKind`, node sequence number, class-readiness/finalizer counters, error message text, and
  thread/interleaving identity.
- Trace bounds: one channel observation carries at most `128` wake descriptor ids and `128`
  buffered payload entries; a canonical record is at most `8192` bytes and the whole trace is at
  most `512 × 8192 = 4,194,304` bytes (4 MiB). Per-record formatter truncation or total trace
  overflow is a setup failure (exit `2`), never a partial record, comparator mismatch or pass.

## Operation-to-model mapping and normalization

| C operation / probe | Concrete model | Normalization and comparison |
| --- | --- | --- |
| `np_sync_chan_new(cap)` | `cChanNew(cap)` | capacity `0`: model `none` vs C typed `IO.Error.userError` (`new=err`); finite/unbounded compare `capLow`, `capUnbounded`, `ringCap`, geometry; `unbounded` is `2^64` in both |
| `np_sync_chan_destroy` | `cChanDestroy` | idempotent; compare destroyed/closed/ring/list/node observable state; ghost state not compared |
| `np_sync_node_new` | `cChanNodeNew` | unique script node id maps to driver handle; model node `preparing`, waiter none, linked false; sequence number excluded |
| `np_sync_node_destroy` | `cChanNodeDestroy` | compare node state/waiter/linked/listKind and sender/receiver counts |
| `np_sync_chan_try_send` | `cChanTrySend` then `cChanFinishWake` if `wakeKind` is set | outcome `closed/full/sent`; wakes sorted multiset; post-step state after finish; buffer payload order compared |
| `np_sync_chan_try_recv` | `cChanTryRecv` then `cChanFinishWake` if `wakeKind` is set | outcome `value/empty/closed`; returned payload id; wakes sorted multiset; post-step state after finish |
| `np_sync_chan_close` | `cChanClose` then `cChanFinishWake` if `wakeKind` is set | close wake batch sorted multiset; closed sticky; buffered payloads preserved until drained; nodes taken |
| `np_sync_chan_send_ready_locked` | `closed` → 1; full → 0; else 2 | driver locks around the call; no state transition |
| `np_sync_chan_recv_ready_locked` | `size > 0` → 2; closed → 1; else 0 | same lock pairing; no state transition |
| `np_sync_chan_park_send_locked` | `cChanParkSend` | driver lock/park/unlock; `.parked` → 0, `.closed` → 2, `.destroyed`/`.badNode` → 1 (observable refusal); node/list state compared |
| `np_sync_chan_park_recv_locked` | `cChanParkRecv` | same mapping and lock pairing |
| `np_sync_chan_attach_node` | `cChanAttach` | `stored`/`dropped`; node waiter identity/presence; scalar descriptor means descriptor-drop count is not observed |
| `np_sync_chan_cancel_node` | `cChanCancel` | returned descriptor id or `none`; node state/waiter/linked/listKind |
| `np_sync_test_chan_*` probes | observable projection of `CChanState` | `capLow`, `capUnbounded`, `ringCap`, `size`, `head`, `tail`, `closed`, `destroyed`, sender/receiver lengths, buffer payload ids; ghost fields excluded |
| `np_sync_test_node_*` probes and `np_sync_test_chan_buffer_at` / `np_sync_test_node_waiter` | node/list and payload/waiter projection | node state/waiter/linked/listKind; buffer payload order read through the borrowed pointer probe; node waiter identity read through the borrowed pointer probe |

Model `CWaitDesc` uses `waiter = WaiterId(waiterId)`, `owner = none`, `generation = 0`,
`policy = .strict` (the fixed script defaults) because the native channel node path carries no
owner/route/generation/policy metadata. Model `cChanFinishWake` is applied immediately after any
send/receive/close transition that sets `wakeKind`, before the step's post-state is projected and
before the next script step, corresponding to the native call's internal post-unlock wake-list
construction.

### Test-only probes

Two read-only probes are added inside `#ifdef NATIVE_SYNC_TEST` in `leanin-core/c/sync_core.c`, after the
existing probe block:

- `np_sync_test_chan_buffer_at(chan, logical_index)` returns the borrowed ring payload pointer at
  logical head-to-tail index, or `NULL` when the ring is null/empty or the index is out of range.
- `np_sync_test_node_waiter(node)` returns the borrowed stored waiter pointer, or `NULL` when none
  is attached.

They allocate nothing, mutate nothing, take no lock (single-threaded test use) and are absent from
a production compile and the production `leanin-core/.lake/build/lib/libsync_core.a` archive. They remain excluded from
formal-impact C-export extraction by the existing `np_sync_test_` rule.

## Platform, threading, ABI and build assumptions

- **Single-threaded serialized driver.** Scripts run on one thread in script order; there are no
  concurrent operations, racing close/destroy/cancel, asynchronous wakes, or interleaved
  ready-check/park slow paths. The scripted operation order is the sole transition order.
- **Mutex premise.** Channel state is protected by the single `pthread_mutex_t` in `sync_chan_t`;
  exported fast/cancel/attach calls take it themselves and locked calls are wrapped by driver
  `np_sync_chan_lock` / `np_sync_chan_unlock`. The model's single-mutex serialization premise is
  therefore the observed sequential execution model, not a concurrency theorem. Mutex memory
  ordering beyond mutual exclusion and serial execution is not tested.
- **Lean C ABI and scalar values.** The temporary test-native object is compiled
  `-DNATIVE_SYNC_TEST` against the pinned Lean toolchain headers and linked with a temporary Lean
  harness importing the built `LeanInCoreProofs.Model.SyncCoreConcrete`. Payloads and waiter descriptors are
  scalar Lean `Nat` values bounded by `LEAN_MAX_SMALL_NAT`; IO error class checking reads the
  pinned `IO.Error.userError` constructor tag. Ownership/marking/refcount/finalizer/GC behavior is
  covered by existing NS1/NS2 boxed-sentinel checks, not by this scalar driver. Tested platform:
  Linux x86_64 with the repository's pinned Lean toolchain; no other platform or ABI compatibility
  claim is made.
- **No Lake target and no tracked writes.** The fixture compiles into a `mktemp -d` directory and
  removes it on exit; the temporary Lean harness is generated there, and the production archive is
  inspected read-only.

## Negative and mutation controls

- **Comparator affirmative control:** the same comparator accepts an unmodified valid C/model pair
  in the same invocation as the mutation controls.
- **Single-field mutations:** outcome, wake id/multiplicity/missing, received value, buffer
  order/count, channel geometry (`size`, `head`, `tail`, `ringCap`), closed/destroyed, node
  state/waiter/linked/listKind, swapped traces, truncated step list, truncated line and malformed
  line are each rejected with a named step/field or parser diagnostic. A control that is accepted
  or reports an unexpected diagnostic fails the scenario.
- **Driver/parser negative controls:** unknown op, missing node handle, duplicate node creation,
  capacity overflow, scalar-id overflow and malformed line each exit `2` through the same parser;
  a valid script through that parser exits `0` with `accepted=1`.
- **Documentation detector:** the real owning pages are accepted and five isolated-copy negative
  controls are rejected by the same detector in the same invocation: four near-miss copies claiming
  a C-source proof, a weak-memory proof, discharged obligations or removed empirical limits, plus
  `stale-claim-present`, which inserts the retired issue-#265 absent-harness claim into
  `docs/interface.md` and requires the exact `stale-term: docs/interface.md: ...` log line.
- **Probe/archive detector:** the test-native object exposes both probes while the production
  object/archive exposes the production symbols and zero test probe symbols; the same detector
  resolves the production affirmative control.

## Limits

This contract records **empirical C-to-concrete-model trace conformance** on the listed bounded
scripted and deterministic generated schedules under the single-threaded, serialized
`pthread_mutex_t` and pinned Lean C ABI assumptions. It is not a C-source proof, not a
refinement from C semantics, Lean wrappers or compiler/FFI correspondence, not a weak-memory
proof, not an atomic-ordering proof, not a linearizability, progress or fairness proof, not a
concurrent or interleaved-schedule proof. The issue #265 channel trace evidence is channel-scoped
and is not semaphore or mutex model coverage; the issue #266 concrete semaphore/mutex/waiter
model and SWT trace evidence (`tests/sync-core-semaphore-waiter-trace-contract.md`) are
separate. Wake order is normalized as
a sorted multiset because C builds its `List Waiter` in reverse chain order while the model returns
forward list order; park result `1` collapses the model's destroyed and bad-node outcomes because
the C ABI does not distinguish them; model ghost/shell fields, node sequence and finalizer counters
are not observed; descriptor fields beyond the scalar waiter id are fixed defaults. The driver
uses scalar Lean Nat payloads and waiter descriptors under the pinned Lean C ABI, a
`-DNATIVE_SYNC_TEST` probe-only build, single-threaded serialized execution behind the channel's
`pthread_mutex_t`, and a bounded fixed-array footprint: `512` steps, `16` nodes, `63`-byte tokens,
`8` tokens per line, 19-digit scalar ids (`LEAN_MAX_SMALL_NAT`), 20-digit `u64` geometry and node
ids, `128` wake descriptors and `128` buffered payload entries per observation, an `8192`-byte
worst-case record, and a `4,194,304`-byte (4 MiB) total trace buffer (`512 × 8192`). Per-record
formatter truncation or total trace overflow is a setup failure (exit `2`), never a partial record
or pass. A mismatch falsifies conformance on that trace word only; success on these bounded traces
does not establish universal conformance. No production behavior changes and **all eight
obligations remain undischarged**.

## Base boundary

The base observation was taken on an isolated archive of revision
`eece6363d6dd409ccc8e9bb8f1b3285662d9a9ea`, extracted outside the repository with
`git archive eece6363d6dd409ccc8e9bb8f1b3285662d9a9ea | tar -x -C <fresh directory>`. The same
file-presence and fixed-string detector (`grep -RIF`, whole-archive line counts) was run in three
separate roles in that base run:

- **absence-evidence (`role=absence-evidence`).** The three new paths
  `tests/sync-core-channel-trace-contract.md`, `tests/sync-core-channel-trace-contract.sh` and
  `tests/sync-core-channel-trace-driver.c` are absent (`0/3` present) at the base. The whole
  archive has `0` matching lines for `c265_trace_script`, `trace|step=`, `CCT1`-`CCT6`,
  `max-width-bounds`, `stale-claim-present`, `np_sync_test_chan_buffer_at`,
  `np_sync_test_node_waiter`, `exhaustive-channel`, `exhaustive-node`, `generated-seeded`,
  `ctl|role=mutation-control|`, `parse|role=driver-parser`, `cct1|role=summary` and
  `cct6|role=summary`; the refreshed base search on the same isolated archive returned `0` matches
  for the added `max-width-bounds` and `stale-claim-present` tokens. Base `c/sync_core.c` has `0`
  occurrences of either new probe symbol. In the owned doc pages, `empirical C-to-concrete-model`, `single-threaded`,
  `Lean C ABI`, `scalar Lean Nat` and `Linux x86_64` each have `0` matches, while base
  `docs/design/13-runtime-contract.md` and `docs/proof-strategy.md` (and two unowned pages) still
  described the C trace harness as absent for issue #265, consistent with the harness being absent
  at the base.
- **detector-validity-control (`role=detector-validity-control`).** The same detector resolves the
  existing base native fixture `tests/native-sync-contract.sh` (present), exactly two matches for
  `np_sync_test_chan_size` at `tests/native-sync/fixture.lean:90` (`@[extern
  "np_sync_test_chan_size"] opaque testChanSize ...`) and base `c/sync_core.c:1075`
  (`LEAN_EXPORT uint64_t np_sync_test_chan_size(...)`), all existing owned document pages, and
  `8` matches for the existing lower-layer literal `all eight obligations remain undischarged` in
  `tests/lower-layer-contract.sh`. The zero counts above are therefore absence, not a dead
  detector.
- **equivalent-exposure (`role=equivalent-exposure`).** The same whole-archive detector has `0`
  matches for `buffer_at` and `node_waiter` and for the new probe names; the base
  `#ifdef NATIVE_SYNC_TEST` block exposes only scalar probes (geometry, flags, list lengths, node
  state/has-waiter/list-kind/linked/seq, class/finalizer and semaphore-permit probes), none
  returning a borrowed ring payload pointer at logical index or a borrowed stored waiter pointer.
  The existing native-sync fixtures exercise native operations directly with boxed sentinels and
  scalar probes, mention neither `RuntimeContract` nor `cChan*` and emit no operation trace or
  C-versus-concrete-model comparison. The base trace-pairing harness
  (`tests/trace-harness-contract.*`) and executor pure-model oracle (`tests/ModelOracle.lean`)
  target other subjects and do not cover the sync_core channel. No equivalent channel trace
  driver, differential harness or borrowed payload/waiter probe exists under another name.

For each of CCT1-CCT6 the boundary is thus a new test-only surface at the nominated base revision,
not a pre-fix behavior red; no cut was staged and no timeout is used as red evidence. The contract
bytes are pinned green on the final tree.

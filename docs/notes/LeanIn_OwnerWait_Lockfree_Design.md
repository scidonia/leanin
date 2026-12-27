# Native lock-free sequential owner-close/context-cancel wait primitive

Scope: a design and feasibility note for a native lock-free primitive covering the remaining #319
fallback locks in the sequential empty-buffer pinned receive path (`LeanIn/Runtime/Net.lean`,
`LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Leaf.lean`, `LeanIn/Sched/Executor.lean`, `c/netuv.c`,
`c/pinned_cell.c`). This is a source-grounded engineering argument tied to the code, not a proof;
the Stage 0 native owner-close wait-slot state machine and the Stage 1 stop-registration-only
partial are now implemented (see **Implemented slice status** below), while the full primitive is
not implemented.

## Implemented slice status (2026-12-27)

The implemented portion is Stage 0 (the native owner-close wait-slot state machine in
`c/pinned_cell.c` / `LeanIn/Runtime/PinnedCell.lean`: a bounded `16`-slot generation/phase table
with register/cancel/commit/seal and sequentially consistent arbitration) and the Stage 1
stop-registration-only partial wired into `fastControlledRecv` (`LeanIn/Runtime/Net.lean` and
`LeanIn/Sched/Executor.lean`): the no-controls receive registers its close settlement on the owner
lane's native wait slot and commits its single settlement through the owner FIFO append, and
`Executor.stop` seals every worker cell's wait slots before publishing `stopping`. The normal
owner-origin path removes the two Executor inject-cell locks on the live fallback scaffold
(`8 -> 6`, fallback-only `5 -> 3`) and on the closed-connection arm (`12 -> 10`). The `Leaf`
cancel observer is retained (`Leaf.watchCancel`/`Leaf.unwatchCancel` still `1/1`): the Stage 2
native cancel-observer table is not implemented. A foreign-origin close-slot commit still uses the
inject cell (`pinnedBroadcasts`/`cv.notifyAll`) plus `runWorkerWake`, which remains the measured
foreign commit wake residual; the native table-full path falls back to the inject registration and
is covered by the native probe rather than a public-boundary scenario. The historical `5` live and
`12` closed rows in sections 2–9 are the pre-implementation design baseline; the current measured
record and residuals are in `docs/PERFORMANCE.md` under the P319 continuation section. No full
primitive is implemented, no strict lock-free sequential receive claim is made, and no lossless
cancel, recall, or wall-time/ratio/threshold claim is made.

## 1. Goal, scope and non-goals

Issue #319 tracks the locks left on the sequential empty-buffer `PinnedConn` receive fallback after
the eager/ready owner-lane fast paths. The recorded scope ruling in issue #319 (comment `7985556209`)
is that eager/ready owner-lane paths are the lock-free guarantee, and the sequential empty-buffer
fallback is a documented, measured, tracked residual. That ruling settled H1P strict acceptance; it
did not close the primitive question. The goal here is to state what a native lock-free sequential
owner-close/context-cancel wait primitive would look like, what it must preserve, how much it would
cost, and what remains unanswered.

"Sequential owner-close/context-cancel wait" means the wait a pinned receive enters when no
synchronous buffered bytes or repeatable end of stream are available: the operation must arbitrate
a native read completion, the owner executor's close (`Executor.stop`), the operation context's
cancellation token, and any caller stop or deadline, and settle exactly one typed outcome on the
connection's owner lane. Before this slice, the no-controls fallback took two Executor inject-cell
locks (`onStopItem` and `commitStopItemCore`); the implemented stop-registration partial removes
those two locks on the normal owner-origin fallback path and retains them only on the
table-full/untagged/refusal fallback route. It still takes three Leaf observer-table locks
(`Leaf.watchCancel` two sections and `Leaf.unwatchCancel` one), and the closed-connection arm
additionally takes raw submission/registry locks.

Repository scope: this note adds only `docs/notes/LeanIn_OwnerWait_Lockfree_Design.md`. No
production Lean or C file, test, pin, manifest, toolchain file, existing design page, performance
record, decision record or interface page is changed, and nothing here proposes changing them in
this item. The note is a design record, not an implemented route; no public surface is advertised
as changed.

Evidence base: every quoted lock, cell and symbol count below is copied from the recorded P300 and
P319 callgrind records in `docs/PERFORMANCE.md` (P300 measured `df0a20b` against `f9f2456`; P319
measured `ad4c04d` against `ef137cc`, lines `docs/PERFORMANCE.md:6927-6963` and
`docs/PERFORMANCE.md:6868`). No new measurement was run for this note. Any proposed future
measurement is labelled unrun. Callgrind serializes execution and models no cache hierarchy; no
wall-time, throughput, ratio or threshold claim is made.

Non-goals:

- No production code, public API, signature, awaitability, refusal text, typed outcome or consumer
  semantic change.
- No claim of strict lock-free sequential receive until a separate implementation item verifies it.
- No claim of a lossless-cancelable receive or recall of an accepted native read.
- No job, issue or pull-request state change from this note; the issue text in section 11 is a
  draft marked not posted.
- No weak-memory, linearizability, progress or fairness proof.

## 2. Reconciled #319 evidence and residual sites

**Historical baseline (pre-implementation).** The inline lock and cell counts in sections 2–9 are
the design-note snapshot recorded before the Stage 0 / Stage 1 stop-registration partial landed.
The implemented slice's measurements are in `docs/PERFORMANCE.md` under the P319 continuation
section: the closed-connection arm is `12 -> 10`, the live scaffold is `8 -> 6` with the
fallback-only derivation `5 -> 3`, and the `3` Leaf observer-table locks plus the foreign commit
wake inject residual remain. The `5` live and `12` closed rows below are retained as the historical
baseline, not the current measured result.

### 2.1 Live open-route sequential empty-buffer fallback

On an open connection with a live owner route, no controls (`PinnedRecvControls.deadline = none`,
`.stop = none`), an empty connection buffer and a declined or closed or cancelled gate, the
no-controls receive fallback takes **5** `lean_io_basemutex_lock` per request, recorded in P319.2
as the live open-route fast path residual, stated separately from the closed-connection arm:

| Residual | Count | Source |
| --- | ---: | --- |
| Executor inject cell, stop registration (`onStopItem`) | 1 | `LeanIn/Sched/Executor.lean:1506-1524` |
| Executor inject cell, settlement commit (`commitStopItemCore`) | 1 | `LeanIn/Sched/Executor.lean:1611-1661` |
| Leaf global observer table, `watchCancel` first section (register entry, gate + token read) | 1 | `LeanIn/Runtime/Leaf.lean:322-342` |
| Leaf global observer table, `watchCancel` recheck section (token recheck + remove/own) | 1 | `LeanIn/Runtime/Leaf.lean:344-356` |
| Leaf global observer table, `unwatchCancel` removal on a non-cancel winner | 1 | `LeanIn/Runtime/Leaf.lean:361-370` |

That accounts for the recorded `2` Executor inject locks (`onStopItem` registration plus
`commitStopItemCore`) and `3` Leaf global observer table locks (`watchCancel` two critical sections
plus `unwatchCancel` one). The observer table is process-global (`cancelObservers`, guarded by a
`Std.Mutex`; `cancelObserverGate` at `LeanIn/Runtime/Leaf.lean:301`), so an unrelated context's
cancel observer contends on the same lock.

`FastRecvState` in `fastControlledRecv` (`LeanIn/Runtime/Net.lean:2443-2500`) is the recorded
allocation trim. At base the cross-thread state (`watchContextCancel = true`) allocated four cells;
at head it allocates two: one packed `doneBit`-tagged `AtomicUInt64` claim/done word
(`FastRecvClaim.shared`) plus one `cleanup` `IO.Ref`. On the closed-connection no-controls fallback
arm, P319.2 records `np_atomic_u64_new` `3 -> 2`, `lean_st_mk_ref` `2 -> 1`, and combined cell
delta `5 -> 3`, including `Io.recvWithdrawable`'s own `settled` atomic
(`LeanIn/Runtime/Io.lean:9655-9695`). The owner-lane `watchContextCancel = false` branch keeps two
`IO.Ref` cells (`laneClaim` and `cleanup`). After the trim, the recorded P319 row still shows
`Leaf.watchCancel` / `Leaf.unwatchCancel` at `1 / 1`, `Task.Cancel.watch` at `0`, `Std.Mutex.new` /
`lean_io_basemutex_new` at `0`, and the fallback locks at `5` live / `12` closed. The cross-thread
path makes no strict lock-free sequential receive claim; it keeps the Leaf observer and the
basemutex locks that observer takes (`docs/PERFORMANCE.md:6956-6960`).

### 2.2 Closed-connection arm

On the closed-connection no-controls fallback arm, the historical P319.2 baseline records **12**
`lean_io_basemutex_lock` on both base and head of that record, with the observed breakdown (this
table is the historical base P319.2 attribution, before the P319 continuation):

| Residual | Count | Note |
| --- | ---: | --- |
| `Leaf.watchCancel` table | 3 | Context-cancellation observer registration and cleanup |
| `publishSubmitted` | 3 | Closed socket still takes `Io.recvWithdrawable -> recvRawTicket`, adding submission locks |
| `ProcessWaits.register` / folded generic mutex family | 4 | Recorded folded ICF generic family on the closed arm |
| `tryPushPinnedRaw` | 2 | Base attribution: foreign pin-cell admission/readiness and shared-cell notification (the two Executor inject-cell locks, `onStopItem` registration and `commitStopItemCore` commit, removed by the P319 continuation) |

The P319 continuation removes the two Executor inject-cell locks from this path. In the base `12`
breakdown those are the `tryPushPinnedRaw` `2` entries — `onStopItem` registration and
`commitStopItemCore` commit — so the head closed arm is **10** = `Leaf.watchCancel` `3` +
`publishSubmitted` `3` + `ProcessWaits.register` `4`. The `tryPushPinnedRaw` `2` row is the
historical base P319.2 attribution (not separately tracked by FP6's symbol list), so head
attribution is given only as the recorded closed-arm slope `10` = `Leaf.watchCancel` `3` +
`publishSubmitted` `3` + `ProcessWaits.register` `4`; no head `tryPushPinnedRaw` caller claim is
made here.

The closed arm therefore includes `Io.recvWithdrawable`'s fallback into `recvRawTicket`
(`LeanIn/Runtime/Io.lean:9583-9610`, `:9655-9695`), which is where the `publishSubmitted` and
submission/registry locks come from. P300's earlier `recv-fallback` control (a different mode and
revision, `docs/PERFORMANCE.md:6868`) recorded `lean_io_basemutex_lock` delta `7` with positive
`OwnerStop.register`, `Leaf.watchCancel` and `Task.Cancel.new` counts at `N=0` and `N=1`, and
positive general declined-read increments (`np_ctx_owner_read` delta `1`, `np_uv_ctx_read_t` delta
`1`, raw registry `1 / 1`). That control is recorded here as P300's own number for its own shape; it
is not conflated with P319's closed-arm `12` or P319's live-route `5`.

### 2.3 Receive surfaces and their fallback shapes

The receive surfaces do not share one fallback. `controlledRecv`
(`LeanIn/Runtime/Net.lean:2853-2897`) is the shared owner-lane check and dispatch for `recvWith?`
(`:2937`) and `recvWithPinned` (`:2980`). Default controls (`deadline = none`, `stop = none`) first
take the eager gate (`eagerRecvGateOpen`, `:2272-2284`), drain lookahead, then attempt
`Io.ownerBufferedRead` (`LeanIn/Runtime/Io.lean:9549-9561`, `np_ctx_owner_read_buffered`). A
declined/closed/stopped/cancelled gate runs `fastControlledRecv` (`Net.lean:2502-2580`): one
owner-close registration, one one-shot read/close state, optional `Leaf.watchCancel` when the
calling context's token is observed (`watchContextCancel = true` for `recvWithPinned`; `false` for
`recvWith?`, which keeps its caller-stop-only contract), and one `Io.recvWithdrawable` read.
`fastControlledRecv` has no mutex, condition variable, timer or stop observer.

By contrast:

- `recvAsync` (`Net.lean:3053`) observes the calling context token. It first takes the same eager
  gate/lookahead/`ownerBufferedRead` path, but on a declined or closed or cancelled gate it always
  runs its existing `Std.Mutex`/`Std.Condvar` arbitration (`RecvAsyncArbState`, `:2998-3051`), with
  `Leaf.watchCancel`, stop registration/commit and `Io.recvWithdrawable` even with no controls. It
  does not use `fastControlledRecv`.
- `generalControlledRecv` (`Net.lean:2625-2851`) handles controls-present receive
  (`PinnedRecvControls`: deadline, caller stop token/cell). It allocates a `Std.Mutex` state
  (`RecvArbState`, `:2582-2623`), a `Std.Condvar`, a private `armCancel` token, timer/stall slot
  retirement, stop-token and `Join.onReady` observers, and one `Io.recvWithdrawable` or
  timed/stalled withdrawable seam. Its first-wins arbitration is mutex-guarded.
- `recv?` (`Net.lean:2373-2433`) drains lookahead and attempts `ownerBufferedRead` on the eager
  gate, then creates a `Task.Join` cell, registers a stop hook through `env.onStopItem`, submits
  `Io.recvRaw`, and awaits. Its recorded caveat is that a stop winner leaves the underlying read in
  flight; the raw registration is not withdrawn on stop (the abandoned-read caveat at
  `Net.lean:2408-2428`).
- `recv` (`Net.lean:2286-2319`) only drains pending lookahead (`takeLookahead`) and does not call
  `Io.ownerBufferedRead`; it then runs `Io.recv` directly. `recvOnDeliverRoute` (`Net.lean:3863-3907`),
  `recvTimeout` (`:3910-3943`), `recvTimeoutAfterSubmit` (`:3945-3975`) and `recvOnRegistered`
  (`:3977-4003`) attempt `ownerBufferedRead` on the eager gate and then fall back to the raw, timed,
  or `Join` path as applicable.
- `Io.recvStallRaw` / `recvStallWithdrawable` (`LeanIn/Runtime/Io.lean:9697`, `:9773`) and
  `Io.recvTimeoutRaw` / `recvTimeoutWithdrawable` (`:10003`, `:10037`) keep the ticketed/timed
  registration paths; a stalled or timed fallback is not part of the no-controls wait primitive
  unless a later item explicitly extends scope.

### 2.4 Native owner-read slot, admission and teardown

The existing eager owner-read slot is the closest native precedent. `owner_read_entry_t` carries a
callback `k`, connection identity `id`, private `ticket` and an `int lock` used as a tiny atomic
spin lock (`c/netuv.c:621-637`). Only exact-ticket foreign withdrawal and owner completion contend
on that entry; an uncontended acquire is one compare-exchange and no blocking mutex is involved.
`np_ctx_owner_read` stores the callback in the per-context slot after `direct_admit_ctx` and
connection checks (`c/netuv.c:7100-7173`); `np_ctx_owner_read_take` clears it by exact identity and
ticket under the same spin lock (`:7175-7211`); `np_ctx_owner_read_buffered` performs the
synchronous buffered take (`:7213-7250`). The slot array is lazily allocated by `owner_reads_ensure`
under a release/acquire publication (`:1735-1746`), and the array itself is retained until final
context storage release in `ctx_free_impl` so an already-admitted foreign take never observes a
freed array (`c/netuv.c:1185-1196`, `:8312-8316`). `direct_drain` clears the slots under each entry
lock and releases callbacks outside the lock (`:2418-2458`).

Admission has a lock-free owner fast path but not a lock-free teardown/cold path. The context
registry publishes an immutable owner record; a per-thread TLS cache proves the calling thread is
the published owner on a cache hit (`c/netuv.c:1380-1410`). A cold TLS miss and a foreign caller
resolve through `ctx_acquire` under `g_ctx_lock` (`:1476-1500`); the sealed teardown release path
takes `ctx_release` under `g_ctx_lock` (`:1537-1545`).
`direct_admit_ctx` admits a nonzero carrier context owned by the caller (`:2802-2822`), and the
direct gate (`direct_closing` / `direct_active`) is described as sequentially consistent and
lock-free (`c/netuv.c:1202-1211`, `:2232-2247`). The owner-read array is retained to context
teardown; it is not a per-request wait table.

### 2.5 Owner stop versus explicit close, and the wake path

`Executor.stop` (`LeanIn/Sched/Executor.lean:1766-1804`) is the owner close that receives register
against. It first closes every worker's `PinnedCell` foreign admission under that cell's submission
mutex, then in one `inject.atomicallyBoth` section pushes every registered stop hook via
`PinnedCell.pushAfterClose`, sets `stopping`, clears the hook list, release-stores `stoppingMirror`,
and calls `cv.notifyAll`; after the shared cell it wakes every installed per-worker wake and the
compatibility carrier wake. By contrast, explicit `PinnedConn.close` (`LeanIn/Runtime/Net.lean:4069-4075`)
calls `Io.close`, sets the closed flag and the connection-private explicit-close flag; it does not
set `stopping` or run the stop-hook section. Owner stop and explicit close are different arbiters
and must not be merged in the primitive.

On the lane side, `Executor.park` (`Executor.lean:1984-2038`) and `waitForWork` (`:2040-2105`) read
`PinnedCell.ready` and local-ready words only inside the inject lock and wait on the executor
condition variable. A foreign push or foreign commit must either set the pinned-cell readiness word
and notify the shared cell/installed wake, or a parked owner will not see it. `PinnedCell` itself
keeps the owner FIFO and the owner-only foreign backlog lock-free; only foreign admission/append,
owner detach of the inbound list, close and teardown take the submission mutex
(`c/pinned_cell.c:33-95`, `:270-414`). `tryPushPinnedRaw` (`Executor.lean:1326-1357`) takes the
owner FIFO append with no wake on the registered owner lane and the foreign cell submission path
plus broadcast/wake otherwise. Therefore owner-origin completion is the lock-free normal path; a
foreign cancellation, stop delivery, or foreign completion still needs the existing wake path
unless a separate scheduler wake handshake is designed.

### 2.6 Source anchor index

- Stop and owner-stop APIs: `LeanIn/Sched/Executor.lean:1506-1679` (`onStopItem`,
  `onStopItemStrict`, `removeStopHook`, `cancelStop`, `commitStopItemCore`, `commitStopItemOwner`,
  `commitStopItem`), `:2246-2312` (`OwnerStop`), `:2359-2363` (`Executor.ownerStop`).
- Leaf observer table: `LeanIn/Runtime/Leaf.lean:301-412` (`cancelObserverGate`, `watchCancel`,
  `unwatchCancel`, `drainCancelObservers`, `cancelPreSettlement`, installed as
  `Task.Cancel.preSettlement` at `:412`).
- Receive surfaces: `LeanIn/Runtime/Net.lean:2272-2319` (`recv`), `:2373-2433` (`recv?`),
  `:2443-2580` (`FastRecvState`, `fastControlledRecv`), `:2582-2851` (`RecvArbState`,
  `generalControlledRecv`), `:2853-2897` (`controlledRecv`), `:2937-2996` (`recvWith?`,
  `recvWithPinned`), `:2998-3120` (`recvAsync`), `:3863-4003` (`recvOnDeliverRoute`,
  `recvTimeout`, `recvTimeoutAfterSubmit`, `recvOnRegistered`), `:426-470` (`PinnedEnv`),
  `:2435-2442` (`FastRecvClaim.doneBit`).
- IO read seams: `LeanIn/Runtime/Io.lean:784-790` (`npCtxOwnerRead` extern), `:9540-9561`
  (`npCtxOwnerReadBuffered`, `ownerBufferedRead`), `:9583-9682` (`recvRawTicket`, `recvRaw`,
  `recvWithdrawable`).
- Task cancellation: `LeanIn/Task/Basic.lean:228-260` (`CancelImpl`), `:301-355` (`mint`, `new`),
  `:374-390` (`preSettlement` hook), `:911-1017` (`set`, `isSet`, `watch`, `unwatch`,
  `drainWaitActions`, `cancel`), `:1846-1872` (`Task.cancelCore`).
- Native: `c/netuv.c:621-637`, `:1185-1207`, `:1380-1410`, `:1476-1500`, `:1735-1756`,
  `:2232-2247`, `:2418-2458`, `:2802-2822`, `:7100-7250`, `:8312-8316`; `c/pinned_cell.c:12-95`,
  `:149-190`,
  `:270-414`; `leanin-core/c/sync_core.c:194-219`.

## 3. Candidate native/Lean primitive and alternatives

### Recommended candidate

The recommended shape is three small native pieces behind an internal Lean wrapper, with no public
API change:

1. **Native cancellation-observer slot table** (`CancelObserverTable`) replacing the
   `Leaf.cancelObservers` `Std.Mutex` table. It preserves the same `Leaf.watchCancel` /
   `unwatchCancel` API and the same `Task.Cancel.preSettlement` drain point
   (`Leaf.cancelPreSettlement`), including newest-first observer order, exactly-once `act`,
   first-failure precedence, and the registration/drain overlap rules already documented at
   `Leaf.lean:311-359`. Entries key token identity with slot generation/ABA discipline; growth can
   be chunked; drain claims matching observer slots with atomic transitions (no blocking table
   lock) and returns the actions to Lean, which runs them outside any table synchronization, so no
   Lean callback runs while a lock is held. `Task.Cancel.watch` and bare `Cancel.cancel` waits
   remain untouched, so the FP3 property (bare cancel leaves a parked receive parked) remains true
   (P319.3, `docs/PERFORMANCE.md:6956-6958`). `Task.Cancel.new` token mint and its `Std.Mutex`
   allocations are not in this table.
2. **Native one-shot owner-close wait slots** in `PinnedCell` / an `OwnerCloseTable` plus a fast
   `Executor.OwnerStop` registration/commit path. Each wait slot carries a generation and phase
   state updated by CAS: register, commit, cancel/withdraw, and stop-seal. A stop seal sets the
   table closing with a sequentially consistent handshake, scans slots, claims closed settlements,
   and pushes them through the existing owner lane; it waits for in-flight foreign commits to finish
   their push before `stopping` is published. Read completion and cancel commit first-win against
   the stop claim; a registered item pushes on the owner FIFO lock-free when the origin is the owner
   lane (`pushOwner`), and a foreign commit or accepted delivery uses the existing `pushAfterClose`
   + pin readiness + cv/wake path. Registration observing closing or a full table falls back to the
   existing `OwnerStop` inject path, preserving ordered settlement-before-stopping and admitted-lane
   post-stop behavior (`Executor.lean:1575-1661`); an already-registered fast slot resolves
   commit-versus-stop by the slot CAS/seal protocol, not by mixing fast and inject ids. Slot references
   are marked MT and released exactly once; a tombstone drops a late push with one decrement.
3. **Per-wait atomic state for the no-controls fallback**: one native wait cell (or the existing
   packed word plus the two tables) for `fastControlledRecv` and the `recvAsync` no-controls fallback,
   preserving the typed outcomes, cleanup, withdraw, no-recall and no-loss rules. Optionally, the
   existing owner-read slot spin lock (`c/netuv.c:623-637`) can be replaced by a single atomic
   pointer/ticket claim, though that is a separate optimization and not required for the
   cancellation/close primitive.

The Lean wrapper would be internal (an opaque handle plus extern operations, owned references
moved exactly once), used by `controlledRecv`/`fastControlledRecv`, `recvAsync` and
`Leaf.watchCancel`/`unwatchCancel` internals. It would not add a public route or promise.

### Alternatives evaluated

- **Extend the existing `c/netuv.c` owner-read slot.** Rejected as the general primitive. It orders
  one exact-ticket withdrawal against owner completion for one `(connection, direction)` slot; it
  is not a context-cancel observer table or an owner-close registry, and it is retained to context
  teardown with no slot generation beyond the ticket check. Reopen only if the goal is narrowed to
  replacing that single spin bit.
- **Slice A: replace `Leaf.watchCancel` with per-token `Task.Cancel.watch`.** Rejected, recorded in
  P319.3 (`docs/PERFORMANCE.md:6956-6958`). Bare `Task.Cancel.cancel` would drain waits and wake a
  parked receive, and `Task.cancelCore` ordering/failure precedence
  (`LeanIn/Task/Basic.lean:1846-1872`) would change. FP3 pins that a bare cancel leaves the parked
  receive parked. Reopen only if an additive, non-waking observer field or API is designed and the
  same cancellation semantics are preserved.
- **Per-token observer slot on `Task.Cancel` versus the global/Leaf slot table.** Per-token slots
  avoid token-id global keys but add a field to `Task.Cancel` and a lifetime/ABA problem across
  token mint and settlement; an external token-id registry keeps the task layer unchanged but
  needs token identity that does not wrap (`mint` refuses exhaustion at `LeanIn/Task/Basic.lean:341-347`).
  This is an open decision, not settled here.
- **Global lock-free observer list instead of a slot table.** A list would need safe reclamation
  (hazard/epoch/RCU) for callbacks while a drain removes arbitrary same-token entries; a slot table
  with generation/ABA and bounded chunks is simpler to reason about. Reopen only if observers
  become sparse and unbounded enough that a table's footprint dominates.
- **Move only the stop registration native (partial).** Rejected as incomplete: it leaves the
  three Leaf observer-table locks on the live path (`5` locks -> still `3`), though it is the
  narrowest useful partial and is costed below as a `2-4` engineer-day option.
- **Per-connection fixed wait array / epoch reclamation versus retained slot table.** A fixed array
  per connection bounds memory but complicates concurrent operations and teardown; retaining slots
  to owner/executor teardown with generation reuse matches the existing owner-read array precedent
  (`c/netuv.c:1735-1756`) and avoids freeing storage a foreign cancellation may still touch. Reopen
  if long-lived executors accumulate unbounded slot generations.
- **Extend `leanin-core/c/sync_core.c`.** Rejected for this primitive. Its channel/semaphore cores
  are serialized by a `pthread_mutex_t` per core (`leanin-core/c/sync_core.c:1-20`), not lock-free;
  its waiter-node protocol is useful precedent for state/ABA and batch detach (`:194-219`) but its
  package boundary and policy differ. Reopen only if the project decides to reuse that core rather
  than a new native table.
- **Downstream inline `Task.Cancel.new` two `Std.Mutex` allocations.** Out of scope. Those
  allocations belong to the downstream H1P token mint, not the LeanIn receive site; lazy or reused
  tokens change cancellation semantics (P319.3 limits). Reopen only with a cancellation-semantics
  change approved separately.
- **Scope-ruling-only (eager/ready lock-free plus documented fallback).** Already recorded for
  H1P/H2A (`docs/releases/0.32.0.md:17`, `0.32.1.md:15`); #319 remains open for this primitive, so
  this note does not treat the ruling as closing it.

### Open decisions

These are reported, not silently settled:

1. Native/Lean API custody: an internal Lean wrapper over native handles versus a `leanin-core`
   seam; no public API either way.
2. Context-cancel integration without `Task.Cancel.watch`: an additive internal `Cancel` field
   versus an external token-id observer registry, including token lifetime/ABA and which thread
   runs the action.
3. Native callback versus a settled-event/owner-lane item for invoking Lean continuations
   (GC/refcount/thread safety; no Lean call under a C lock).
4. Slot/table reclamation: retain arrays to Executor/context teardown versus epoch/hazard
   reclamation.
5. Exact first-wins precedence and failure reporting across read, deadline/stall, caller stop,
   context cancel, owner stop, explicit close and registration refusal.
6. Receive-surface scope and whether the closed-arm `publishSubmitted` / `recvRawTicket` submission
   locks belong to this primitive.
7. Whether strict lock-free sequential receive is achievable at all without moving more Lean-side
   state native, or whether the realistic outcome is a bounded reduction with an explicit residual
   ruling.

## 4. Touchpoints and producer/consumer protocol

No file edits are proposed in this item. The future touchpoints divide into native and Lean sides:

| Piece | Existing touchpoint | Owner-thread action | Foreign-thread action |
| --- | --- | --- | --- |
| Stop registration | `Executor.onStopItem` / `OwnerStop.register` (`Executor.lean:1506-1524`, `:2273-2286`) | Register a wait slot on the owner lane, or fall back to inject path | None; foreign registration goes through existing path or slot CAS |
| Settlement commit | `Executor.commitStopItemCore` / `commitStopOwner` (`:1611-1675`) | Owner-origin claim + `PinnedCell.pushOwner` (lock-free FIFO) | Foreign-origin claim + `PinnedCell.pushAfterClose` + cv/wake |
| Owner close | `Executor.stop` (`:1766-1804`) | Seal slots, claim closed items, push settlements, publish `stopping` | None; foreign stop delivery uses existing wake/hook path |
| Context cancel observer | `Leaf.watchCancel` / `unwatchCancel` (`Leaf.lean:322-370`), drained at `Task.Cancel.preSettlement` (`:401-412`; `Task/Basic.lean:387`) | Register/remove observer for a token | Cancellation thread drains observers after token set and reservation |
| Receive wait | `controlledRecv` -> `fastControlledRecv` (`Net.lean:2502-2580`), `recvAsync` (`:3053-3120`) | Arm close slot, attempt buffered read, submit withdrawable read, settle | Read completion or cancel runs winner; close runs on stop scan |
| Read registration | `Io.recvWithdrawable` -> `np_ctx_owner_read` / `recvRawTicket` (`Io.lean:9655-9695`, `:9583-9610`; `c/netuv.c:7100-7211`) | Exact-ticket owner slot or fallback raw ticket | Foreign withdrawal takes exact ticket under entry spin lock / context registry |
| Pinned lane | `PinnedCell` (`c/pinned_cell.c:270-414`; `LeanIn/Runtime/PinnedCell.lean:54-160`) | `pushOwner` / owner `take` lock-free | `tryPushForeign` / `pushAfterClose` submission mutex; readiness store |

Allocation/arming order in a future fast path: the wait slot (or two table entries) is allocated or
claimed and armed on the owner lane; the close registration is published before the read is
submitted so no close can fire without taking the registration; the context observer is registered
at the token's observer table on the same owner lane before/while the read is submitted; the read
is submitted through `Io.recvWithdrawable` or the selected seam. Settlement claims the slot once,
withdraws the read registration, removes the observer, commits the single settlement item to the
owner lane, and finishes. Withdrawal is idempotent and never invokes the resume; a native completion
already accepted by the loop still delivers into a discarded outcome if the Lean registration was
withdrawn (no recall).

`PinnedEnv` (`Net.lean:426-470`) supplies `onStopItem`, `commitStopOwner`, `routeLive`, the explicit
close flag and admission push; a future primitive would sit behind these operations or add an
internal capability alongside them, not replace the environment's public checks.
`Io.ownerBufferedRead` is the eager path and is unchanged. `FastRecvState`'s cleanup cell remains
the Lean-side record of the withdrawal action and cancel observer; replacing it with a native wait
cell is a later wiring choice.

## 5. Ownership, lifetime, cancellation, stop, close and first-wins races

### Ownership and lifetime

Every Lean object moved into a native slot (a `Task.Item`, an action closure, a continuation) must
be marked multi-threaded before publication, transfer exactly one owned reference, and be decremented
exactly once on refusal, cancellation, overwrite or teardown. The precedent is `PinnedCell`: an
external class with a non-null empty `foreach` so marking does not walk queued payloads, every
payload marked `lean_mark_mt` before C takes the reference, and no `lean_dec` or finalizer under the
mutex (`c/pinned_cell.c:12-95`, `LeanIn/Runtime/PinnedCell.lean:54-91`). A cell/slot teardown leaves
a tombstone; a late push consumes its owned reference once and appends nothing; the shell finalizer
is the fallback for teardown a carrier never reaches (`c/pinned_cell.c:173-190`, `:270-286`). The
owner-read array's retention to `ctx_free_impl` is the precedent for keeping a slot array alive
while an admitted foreign take may still touch it (`c/netuv.c:1185-1196`, `:1735-1756`). Token ids
are monotone and refusal on exhaustion prevents wrap (`LeanIn/Task/Basic.lean:341-347`), so a
token-id-keyed slot cannot alias a later token; slot generations must still guard same-token reuse
or stale-entry ABA.

`Task.Cancel.watch` and `Cancel.cancel` stay as they are. `Leaf.watchCancel` returns an id and the
caller cleans up with `unwatchCancel`; the drain and overlap rules are part of the contract. A future
native table must preserve the `preSettlement` drain point (`Task/Basic.lean:1846-1872`), the
newest-first observer order (`Leaf.lean:322-399`), exactly-once execution, and first-failure
precedence (observer failure yielded to refusal precedence in `cancelPreSettlement`, `Leaf.lean:401-410`).
`Task.Cancel.watch` remains in use for caller stop tokens and other waiters; it is not replaced by
the context observer table.

### Worked interleavings

- **Owner-lane read completion vs owner stop scan.** The completion claims the wait slot via CAS (or
  the existing registration id). If the completion wins, it pushes its result item on the owner FIFO
  lock-free and clears the registration; the later stop scan sees no claimable slot and leaves the
  item alone. If the stop scan wins the seal/claim first, the completion's claim fails; the stop has
  queued the closed item, and the completion's late result is inert. `Executor.stop` publishes
  `stopping` only after queued settlements, so the owner can observe the close only after its
  settlement is queued (`Executor.lean:1776-1804`).
- **Owner stop scan vs owner commit.** An owner-origin commit (`commitStopItemOwner`, `:1663-1675`)
  is a no-wake `pushOwner` delivery because the owner carrier is running. The stop scan and owner
  commit must agree on one winner: the slot CAS plus the stop seal orders them; a commit that wins
  before the seal retires its registration and pushes the item; a scan that wins refuses the commit
  and pushes the closed item. The scan must not hold the inject lock while waiting on a cell
  submission mutex; the established order is inject then queue (`Executor.lean:1621-1660`), and the
  fast path should claim/seal slots without creating a reverse order.
- **Owner stop scan vs foreign completion.** A foreign completion may be inside `pushAfterClose`
  (under the cell submission mutex) when stop seals. The scan must wait for in-flight foreign
  commits to finish their push before publishing `stopping`, otherwise a woken owner could drain
  and leave before the foreign append lands. `Executor.stop`'s existing model handles an admitted
  pre-close push by closing admission under the same cell mutex and pushing hooked items in one
  inject section; the fast path needs an equivalent handshake (short submission mutex, not a
  per-request lock).
- **Context cancel preSettlement vs read completion.** Cancellation sets the token flag, reserves
  its settlement, drains wait actions, then runs `preSettlement`, where `drainCancelObservers`
  removes the observer entries and `Io.cancelResolves` withdraws loop registrations
  (`Leaf.lean:371-412`; `Task/Basic.lean:1846-1872`). If the completion claimed first, the observer
  is removed by `unwatchCancel`/cleanup and cancellation does not run `act`; if cancellation drained
  first, it detaches the observer and runs `act` exactly once, which may withdraw the read and
  commit cancelled. The current overlap rule is that a registration overlapping cancellation is not
  ordered against the settlement: its `act` runs exactly once, in the drain or on the registering
  thread (`Leaf.lean:311-359`). A native table must keep that rule and never run `act` under the
  table lock.
- **Stop token arm vs registration.** A ready caller stop token or `Join` stop cell is checked
  before arming; if it became ready during arming, the winner has to withdraw the read and observer
  and commit once. The close registration must be refused (`none`) once the stop section has taken
  registrations, and an admitted lane's post-stop chain may retain a hook only through the existing
  `onStopItem` rule (`Executor.lean:1506-1543`).
- **Explicit `PinnedConn.close` vs owner stop.** Explicit close runs as a pinned owner-lane
  operation, calls `Io.close`, and sets the explicit and closed flags (`Net.lean:4069-4075`); it is
  not `Executor.stop` and does not drain stop hooks. A race between explicit close and owner stop
  therefore has two independent arbiters: the native close/read path decides the read result, and
  the owner stop section decides registered closed settlements. Existing behavior must be preserved:
  an explicit close followed by an operation reports the typed `.io`/`.closed` outcome the existing
  contract pins, while owner stop settles `.closed` through the hook. A future wait slot must not
  conflate the two.
- **Teardown/array lifetime note.** The owner-read array is retained to `ctx_free_impl` and freed
  there (`c/netuv.c:8312-8316`); a new wait table must choose the same retained-to-teardown or an
  explicit epoch/hazard alternative, and must never free storage a foreign cancellation can reach.
- **Late native read completion after withdrawal.** Withdrawing the Lean registration makes its
  completion inert and retires any timer/stall slot, but an accepted libuv read cannot be recalled;
  a late completion is consumed into a discarded outcome, and bytes remain in the shim buffer for
  the next read (`Net.lean:2937-2945`, `:2980-2990`; `docs/pinned-conn.md:267-297`). No recall, no
  lossless cancellation, and buffer lifetime rules are unchanged.
- **Repeated settlement / duplicate cleanup.** The wait slot/registration is one-shot; a second
  commit or cancel is refused without queueing. Cleanup (withdraw, observer unwatch) runs under the
  winner's cleanup claim, and `finish`/`doneBit` is published after the cleanup actions so a loser
  that waits on `waitDone` observes the finished state (`Net.lean:2458-2478`). The owner-side item
  is published once; late close or cancel signals find no claimable work.
- **Cancellation during registration.** The gate/token read ordering in `Leaf.watchCancel` (publish
  gate before token read, recheck after publishing) prevents an entry from being stranded between
  the cancellation and the table; a native table must keep an equivalent publish-before-token-read
  handshake and a post-publish recheck, or use a table-side drain flag plus token recheck. A refused
  registration runs `act` once on the registering thread.

### Slice A rejection and preservation requirements

Slice A (replacing the Leaf observer with per-token `Task.Cancel.watch`) is rejected for the reasons
in P319.3 and section 3: it changes bare-cancel wake behavior and `Task.cancelCore` ordering/failure
precedence, and the FP3 contract pins that bare cancel leaves the parked receive parked. The
preservation requirements for any replacement are: the `Task.Cancel.preSettlement` drain point;
newest-first observer order; `Task.Cancel.watch` untouched; exactly-once settlement and first-wins
across read/deadline/stop/context-cancel/owner-close/registration refusal; no-loss and no-recall
limits; and retained buffer lifetime rules.

## 6. Atomic state and memory-ordering/wake protocol

Each wait state can be a 64-bit word packing a generation tag, a phase tag and a small counter, with
a separate generation/state check on slot reuse. The phases are at least: empty/free, registered
(waiting for a close or read), claimed by read/completion, claimed by cancel, claimed by stop seal,
settled, and tombstoned. A slot is reusable only after its generation advances; a stale claimant
carrying the old generation fails its CAS or tag check.

Ordering: cross-location handshakes use sequentially consistent operations, honoring D6's
"`seq_cst` only" posture (`docs/decisions.md:72-74`): stop-table closing vs slot publication, token
flag vs observer-slot publication, and commit claim vs stop seal. Same-location pairs follow the
existing release/acquire assumptions of the native code and `AtomicUInt64` (release store of the
ready word / done bit; acquire load by the consumer; declared at `c/pinned_cell.c:77-81`,
release-stored at `:302` and `:326`, acquire-loaded at `:343` and `:376-378`), while the direct
gate (`c/netuv.c:1202-1211`, `:2232-2247`) is sequentially consistent. Payload precedes the
state/ready release store; the claimant acquires state before reading it. A C11 `_Atomic`
implementation may rely on N1570 synchronization for the release/acquire pairs it declares, but no
general weak-memory proof is claimed. The existing owner-read slot lock is acquire/release on its
spin bit (`c/netuv.c:627-637`); `leanin-core/c/sync_core.c:194-219` shows mutex-based wait nodes.

Wake protocol:

- **Owner-lane completion:** a slot/registration claimed by the owner lane pushes onto the owner FIFO
  with no mutex and no wake (as `PinnedCell.pushOwner` / owner-origin commit does,
  `Executor.lean:1242-1254`, `:1634-1650`). The owner loop takes the lane before it can park, so no
  readiness/cv wake is owed.
- **Foreign completion, cancellation, or stop delivery:** must publish the item/closed outcome on
  the lane and notify both the shared executor cell (set readiness under the submission mutex, count
  broadcast, `cv.notifyAll`) and any installed native loop wake, because a carrier may be parked in
  a native poll (`Executor.lean:1326-1357`, `:2040-2100`; `PinnedCell.ready`, `c/pinned_cell.c:376-379`).
  `Executor.park`/`waitForWork` read readiness only inside the inject lock and wait on the condition
  variable; a push that neither sets readiness nor enters the shared cell cannot release the wait.
  A separate scheduler wake handshake is a future design item if owner-park waits are to avoid that
  path.
- **Stop scan:** the scan seals the table (seq_cst), claims slots, and pushes closed settlements.
  For an in-flight foreign commit, the scan waits at the cell's submission mutex for the append/push
  to finish before it publishes the final stopping state, keeping the lock order (inject -> cell
  submission mutex) and avoiding a per-request lock. Wakes run outside the shared cell after
  publication, matching `Executor.stop`.
- **Context cancel:** the cancellation thread sets the token, reserves settlement, drains observers,
  and runs `act` outside the table lock. The `act` withdraws the read registration and commits the
  cancelled outcome on the owner lane; if it is off-owner it takes the foreign delivery/wake path.
  Late read completions find no registration and are inert.
- **Late events and teardown:** a late completion or stop candidate fails its generation/phase check
  and does nothing; teardown drops any remaining slots once after quiescence, decrements payload
  references once outside locks, and leaves tombstones. A destroyed/tombstoned cell never serves
  again.

Why no general proof is claimed: the design relies on documented platform atomics and the repo's
existing release/acquire and seq_cst conventions; it does not claim linearizability, progress,
starvation freedom, fairness, or weak-memory correctness beyond those pairs. `direct_admit_ctx` and
`ctx_acquire` also mean cold/foreign/teardown context admission still takes `g_ctx_lock`, and a
closed arm still takes the raw submission/registry locks.

## 7. Fallback compatibility and public-surface preservation

| Surface | Eager/ready status | Sequential fallback path | Proposed future fast path | Preserved typed outcomes / limits |
| --- | --- | --- | --- | --- |
| `PinnedConn.recv` | Drains lookahead; no `ownerBufferedRead` | `Io.recv` / `Join` path | Not in this primitive | `Option ByteArray`; half-close/reset flags; no API change |
| `PinnedConn.recv?` | Eager gate + lookahead + `ownerBufferedRead` | `Task.Join` + `onStopItem` + `Io.recvRaw` + await | Could use owner-wait slots for stop/read first-wins | `.ok none`/`.ok (some ...)`/`.error`; abandoned-read caveat unchanged |
| `PinnedConn.recvWith?` | Eager gate + lookahead + `ownerBufferedRead` | `fastControlledRecv` (no context observer) | Native close wait slot + read state | Caller-stop-only; same outcomes; lossless-cancel not promised |
| `PinnedConn.recvWithPinned` | Same, observes `ctx.cancel` | `fastControlledRecv` with `Leaf.watchCancel` | Native close slot + cancel observer table + read state | Same outcomes; newest-first observer / preSettlement preserved |
| `PinnedConn.recvAsync` | Eager gate + lookahead + `ownerBufferedRead` | `Std.Mutex`/`Std.Condvar` arbitration + `Leaf.watchCancel` + stop hook | Native wait cell/table (same arbitration) | Same `.error .closed`/`.cancelled`/`.io` outcomes; no deadline |
| `recvOnDeliverRoute` | Eager gate + lookahead + `ownerBufferedRead` | `Io.recvRaw` callback | Native wait slot optional | Same `Option ByteArray`; no owner placement promise wider than route |
| `recvTimeout` / `recvTimeoutAfterSubmit` | Eager gate + lookahead + `ownerBufferedRead` | Timed read seam (`recvTimeoutRaw` / after-submit) | Retained as fallback; deadline arbitration not in first slice | `Option (Option ByteArray)`; timer on caller clock |
| `recvOnRegistered` | Eager gate + lookahead + `ownerBufferedRead` | `Io.recvOnRegistered` + `Join` path | Not in this primitive | Callback acknowledgement ordering preserved |
| Controls-present `recvWithPinned`/`recvWith?` (`generalControlledRecv`) | Eager gate only if stop/deadline not ready | `Std.Mutex`/`Std.Condvar` + `armCancel` + timers | Retained; controls/deadline/general stay on existing fallback | All first-wins outcomes, waiterCount cleanup, stop/cancel outcomes preserved |

Hard preservation: no public signature, awaitability row, refusal text, typed outcome or consumer
semantic changes. Controls-present, deadline, general arbitration, closed-arm submission
(`publishSubmitted`/`recvRawTicket`), direct-view, legacy default context, cold TLS/ctx-admission
miss, full slot table, and closing fallback all retain their existing paths. Lossless-cancel and
no-recall/buffer-lifetime limits are unchanged; exactly-once settlement and late-event inertness
remain contracts.

## 8. Staged implementation plan and cost estimate

The ranges below are engineering estimates, not measured speedups or commitments.

### Stage 0

**Native state-machine feasibility and probe** - `0.5-1` engineer-day. Likely files: a new
native test-only probe or C harness under the existing native build (no production wiring yet).
Observables/contracts to add in a future item: a C-level state-transition test for
register/commit/cancel/seal, generation/ABA and teardown under repeated threads; no Lean receive
change. Stop/go gate: state machine passes a bounded concurrent stress probe and the
teardown/ownership model is agreed; stop if slot CAS/ABA cannot be made unambiguous without
excessive complexity. Main risk: subtle seal/commit ordering and use-after-free around slot reuse.

### Stage 1

**Native owner-close wait slots + `PinnedCell`/`OwnerStop` wiring** - `2-4` engineer-days. Likely
files: `c/netuv.c` or a new native source, `c/pinned_cell.c`, `LeanIn/Runtime/PinnedCell.lean`,
`LeanIn/Sched/Executor.lean`. Observables/contracts to add in a future item: first-wins
read/close/stop, admitted-lane post-stop, registration refusal, ordered settlement-before-stopping,
no lost wake, teardown/tombstone; callgrind `lean_io_basemutex_lock` on the live open route should
drop by the two Executor inject locks on the normal owner-lane success path, with residual paths
stated. Stop/go gate: existing `OwnerStop` behavior contracts pass unchanged; the fast path never
reorders close publication and settlement; stop if lock ordering or foreign append visibility
cannot be preserved. Main risk: stop scan waiting for in-flight foreign commits without deadlock or
a long critical section.

### Stage 2

**Native cancel observer table + `Leaf` wiring** - `1.5-3` engineer-days. Likely files:
`LeanIn/Runtime/Leaf.lean`, `LeanIn/Task/Basic.lean` (only if an internal field is chosen), native
table source. Observables/contracts to add in a future item: newest-first drain, exactly-once
`act`, first-failure precedence, registration/drain overlap, `preSettlement` drain point,
`Task.Cancel.watch` unchanged, FP3 bare-cancel-leaves-parked-receive-parked preserved, closed-arm
Leaf lock count reduced. Stop/go gate: all existing cancellation/Leaf contracts pass and no Lean
call runs under the table lock; stop if token-id/ABA or task-layer integration cannot preserve
semantics. Main risk: token lifetime and ABA across token reuse; running observer actions outside
the lock.

### Stage 3

**Receive fallback rewiring and optional closed-arm scope** - `2-4` engineer-days; optional
closed-arm `publishSubmitted`/`recvRawTicket` submission-lock scope `+2-4` engineer-days. Likely
files: `LeanIn/Runtime/Net.lean`, `LeanIn/Runtime/Io.lean`, `c/netuv.c`, internal wrapper module.
Observables/contracts to add in a future item: `fastControlledRecv` and `recvAsync` no-controls
fallback use the native wait cell/tables; cell-count and lock-count callgrind slopes; all typed
outcomes and cleanup paths; deadline/controls/general fallback unchanged; optional owner-read spin
replacement only if scoped. Stop/go gate: no public behavior change, no regression in closed/controls
paths, and callgrind symbol-count deltas match the proposed targets; stop if a fallback outcome or
cleanup path cannot be expressed without per-request locks. Main risk: fallback ordering between
native read completion, withdrawal, and Lean cleanup; mixing fast/native and legacy paths.

### Stage 4

**Deterministic contracts, callgrind lock/cell evidence, stress, docs and issue report** - `1-2`
engineer-days. Likely files: contract files/scripts and documentation/pin records in a future item.
Observables: behavior contracts for first-wins, FP3, late completion, no lost wake/teardown;
callgrind symbol-count comparison with P300/P319 symbols; stress runs; documentation and issue #319
report. Stop/go gate: all selected contracts green on the final bytes and evidence recorded;
otherwise return to implementation or narrow the scope ruling. Main risk: callgrind fixtures
absorbing unrelated symbols or the closed arm retaining locks not covered by the primitive.

Core total estimate: `7-14` engineer-days (Stage 0 through Stage 4). Stop-registration-only partial:
`2-4` engineer-days and still leaves the three Leaf table locks. Closed-arm
`publishSubmitted`/`recvRawTicket` optional scope: `+2-4` engineer-days. No stage is a promise or a
measured speedup.

## 9. Verification plan and acceptance gates for a future implementation

A future implementation item would verify on its final bytes:

1. **Deterministic behavior contracts** for read/close/stop/cancel/deadline first-wins;
   bare-cancel FP3 preservation (`Task.Cancel.cancel` leaves a parked receive parked); late
   completion inertness and no recall; duplicate settlement/cleanup; admitted-lane post-stop;
   registration refusal; no lost wake on park; teardown/tombstone; and unchanged typed
   outcomes/refusal text for every receive surface. These are proposed future contracts; none is
   added or run by this note, and their measurements are unrun.
2. **Callgrind symbol-count targets** (proposed, unrun): on the live open-route no-controls
   fallback, the recorded `5` locks should become `0` new primitive locks on the normal owner-lane
   success path (with explicitly stated residual paths such as foreign cancellation wake, closed-arm
   submission, cold TLS admission, direct-view/legacy/general fallback); on the closed-connection
   arm, the recorded `12` breakdown (`Leaf.watchCancel` table `3`, `publishSubmitted` `3`,
   `ProcessWaits.register` family `4`, `tryPushPinnedRaw` `2`) should be re-measured and each
   reduction tied to the stage that removes it; combine with the P319 cell counts
   (`np_atomic_u64_new` `3 -> 2`, `lean_st_mk_ref` `2 -> 1`, combined `5 -> 3`) and compare symbols
   with P300/P319. No wall-time threshold or speedup ratio is a gate.
3. **Stress/wake tests** for concurrent completion, cancellation, owner stop, explicit close and
   teardown, with no lost wake and exactly-once ownership; and controls/deadline/general fallback
   contracts unchanged.
4. **Current item verification**: only documentation checks (note structure, line count, source
   anchors, scope diff and no production/test/pin diff). No runtime, callgrind or contract
   measurement is run for this note.

## 10. Explicit non-claims and open decisions

Non-claims:

- No production behavior, public API, signature, awaitability, refusal-text, typed-outcome, test,
  pin, manifest or toolchain change in this item; no production code is edited by this note.
- No strict lock-free sequential receive claim until a separate implementation item verifies it.
- No lossless-cancelable receive claim; withdrawing Lean registration cannot recall a native read
  already accepted by a loop.
- No recall of an accepted native read and no change to bytes-left-in-shim/buffer lifetime rules.
- No weak-memory, linearizability, progress or fairness proof; no general proof over the runtime's
  atomics is claimed.
- No wall-time, throughput, ratio or threshold claim; no new measurement is claimed. Quoted counts
  are recorded P300/P319 values; proposed targets are unrun.
- No claim that this design note is an implemented route or that existing documentation pages were
  updated.
- Foreign cancellation/stop wake, stop/teardown, cold TLS/context-admission misses and closed-arm
  submission locks remain residual or fallback depending on the chosen stage scope; downstream
  inline `Task.Cancel.new` remains downstream and deferred.

Open decisions (also listed in section 3): native/Lean API custody; internal `Cancel` field versus
external token-id registry and token lifetime/ABA; native callback versus settled-event/owner-lane
item for Lean continuations; retain-to-teardown versus epoch/hazard reclamation; exact first-wins
precedence and failure reporting across read/deadline/stop/cancel/close/registration; receive-surface
scope and closed-arm `publishSubmitted`/`recvRawTicket` scope; and whether strict lock-free
sequential receive is achievable without moving more Lean-side state native or whether the outcome
is a bounded reduction with an explicit residual ruling.

## 11. Issue #319 report draft (unposted)

**NOT POSTED - draft only.** Issue: #319 (`issues/319`).

Draft text:

> A design note for the native lock-free sequential owner-close/context-cancel wait primitive is at
> `docs/notes/LeanIn_OwnerWait_Lockfree_Design.md`.
>
> Scope ruling retained: eager/ready owner-lane paths remain the lock-free guarantee; the sequential
> empty-buffer fallback is a documented, measured, tracked residual. The note recommends a native
> owner-close wait slot/table with a fast `OwnerStop` path, a native cancellation-observer slot table
> replacing `Leaf.cancelObservers` under the existing `Leaf.watchCancel`/`unwatchCancel` API and
> `Task.Cancel.preSettlement` drain point (leaving `Task.Cancel.watch` and bare-cancel FP3 behavior
> untouched), and an internal Lean wrapper over per-wait atomic state for the no-controls fallback.
> It evaluates and rejects extending the existing `c/netuv.c` owner-read slot, Slice A per-token
> `Task.Cancel.watch`, a global lock-free observer list, stop-registration-only partials,
> `sync_core.c` reuse, and downstream inline `Task.Cancel.new` reuse with the premises each
> rejection depends on.
>
> Evidence reconciliation uses the recorded P300/P319 callgrind values without new runs: `5` locks
> on the live open-route fallback (2 Executor inject + 3 Leaf observer table), `12` on the
> closed-connection arm (Leaf table 3, `publishSubmitted` 3, `ProcessWaits.register` family 4,
> `tryPushPinnedRaw` 2), and `FastRecvState` cells `5 -> 3` (`np_atomic_u64_new` `3 -> 2`,
> `lean_st_mk_ref` `2 -> 1`). P300's earlier `recv-fallback` delta `7` is recorded as that control's
> own mode/revision, not conflated with P319's values. No strict lock-free sequential receive claim
> is made until a separate implementation item verifies it; no lossless-cancel, recall, or wall-time
> claim is made.
>
> Staged estimate: Stage 0 native state-machine probe `0.5-1` engineer-day; Stage 1 owner-close slots
> + `PinnedCell`/`OwnerStop` `2-4`; Stage 2 cancel observer table + `Leaf` `1.5-3`; Stage 3 receive
> fallback rewiring `2-4` (optional closed-arm submission-lock scope `+2-4`); Stage 4
> contracts/callgrind/stress/docs `1-2`. Core total `7-14` engineer-days; stop-registration-only
> partial `2-4` engineer-days. Estimates only, not promises or measured speedup.
>
> Open decisions to resolve before a future implementation: native/Lean API custody; internal
> `Cancel` field versus external token-id observer registry and token lifetime/ABA; native callback
> versus settled event/owner-lane item; retain-to-teardown versus epoch/hazard reclamation; exact
> first-wins precedence and failure reporting; receive-surface and closed-arm submission-lock scope;
> and whether strict lock-free sequential receive needs more Lean state native or a bounded-reduction
> ruling.
>
> No production code, public API, test, pin, manifest or toolchain change is made or proposed by
> this note.

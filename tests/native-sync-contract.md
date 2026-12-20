# Native sync channel, semaphore, mutex and waiter-node contracts

`leanin-core/c/sync_core.c` holds the native channel ring, its closed bit, its parked waiter lists and the native waiter
nodes, along with the native semaphore and mutex cores and their shared waiter-node machinery, behind the native
extern bindings in `leanin-core/LeanInCore/Native/SyncCore.lean` with route and lifecycle policy in
`LeanIn/Task/Sync.lean`. This page fixes the behavior of that exported C ABI and of the
public `Task.Sync.Channel`, `Task.Sync.Semaphore` and `Task.Sync.Mutex` routes that use it.

The checks drive two kinds of fixtures:

- the native fixture (`tests/native-sync/fixture.lean`, `tests/native-sync/ns1.lean`,
  `tests/native-sync/ns2.lean`) re-declares the exported `np_sync_*` C externs and the read-only
  `np_sync_test_*` observation functions compiled only with `-DNATIVE_SYNC_TEST`. It links a temporary
  test-native build of `leanin-core/c/sync_core.c` from a scratch directory and never imports a private Lean binding or
  reads a private Lean field;
- a public `Task.Sync.Channel` caller (inside `ns2.lean`) drives public channel operations on in-process
  executor, owner-stop and recording-route fixtures. Every action is a public operation; no waiter record,
  channel representation or route field is read.

Synthetic boxed Lean `Sentinel` objects own a native external class whose finalizer increments a counter.
Their tag, multi-thread mark and reference count are observed through the fixture shim, so ownership changes
are measured at the ABI rather than inferred from internal fields. No fixture reaches a network service, a
model or a live clock; capacity, ownership and lifecycle cases are deterministic, and synchronized gates
order the public route and stop cases. Watchdogs bound hangs only and never stand in for an assertion.

The production archive `leanin-core/.lake/build/lib/libsync_core.a` is inspected separately with `ar` and `nm`: the
`sync_core.o` member must export the production `np_sync_*` entry points, and no `np_sync_test_*` probe symbol
may be present. The script adds no lake target.

## Commands

From the repository root:

```sh
nix develop -c bash tests/native-sync-contract.sh NS1
nix develop -c bash tests/native-sync-contract.sh NS2
nix develop -c bash tests/native-sync-contract.sh NS3
nix develop -c bash tests/native-sync-contract.sh NS4
nix develop -c bash tests/native-sync-contract.sh NS6
nix develop -c bash tests/native-sync-contract.sh stress
nix develop -c bash tests/native-sync-contract.sh NS1 --base-root /absolute/path/to/base/archive
nix develop -c bash tests/native-sync-contract.sh NS2 --base-root /absolute/path/to/base/archive
nix develop -c bash tests/native-sync-contract.sh NS3 --base-root /absolute/path/to/base/archive
nix develop -c bash tests/native-sync-contract.sh NS4 --base-root /absolute/path/to/base/archive
nix develop -c bash tests/native-sync-contract.sh NS6 --base-root /absolute/path/to/base/archive
```

The `--base-root` form reads an isolated source archive of the nominated base outside the repository and
reports the absent native sync boundary with its same-detector control. For NS4 it compiles a base-Sync build
in a temporary output directory isolated from the current build and runs the surface probes against it. For
NS6 it scans the same three documentation pages in the isolated base archive.

## Base absence and detector roles

At the nominated base revision `76c03401d3a23fbdd7e5362e92b99404c48e8bb9`, read from an isolated source
archive outside the repository, the native sync boundary is absent:

- **Absence evidence.** The source symbol detector searches `c/`, `LeanIn/` and `lakefile.lean` and finds no
  `c/sync_core.c`, no `np_sync_chan_new`, `np_sync_node_new`, `np_sync_chan_park_send_locked`,
  `np_sync_chan_park_recv_locked`, `np_sync_chan_cancel_node`, `np_sync_chan_attach_node` or
  `np_sync_test_*` symbol, and no native channel/waiter core under another name (`SyncCore`, `sync_core.c`,
  `ChanCore`). Compiling the base `c/*.c` sources into an archive yields no `np_sync_*` defined symbol, and
  the fixture extern link probe against that archive fails on undefined `np_sync_*` symbols.
- **Equivalent exposure check.** The base `LeanIn/Task/Sync.lean` keeps its channel over Lean `Std.Mutex`
  and `ChanState` (`Std.Mutex` and `ChanState` occurrences are present), so the channel boundary is a Lean
  representation there rather than a native core exposed under another name.
- **Detector-validity control.** The same source/archive symbol detector and the same link-probe form
  resolve existing `np_pinned_cell_new` (`c/pinned_cell.c`) and `np_lane_slot_new`
  (`c/lane_handoff_common.c`) in the base archive, and the compiled control probe links against it. The
  absence evidence and this control are separate named roles on the same detectors.

The public route and owner-stop assertions in NS2 are preservation controls exercised with the public API on
this tree; they are not claimed as pre-fix failures because the public boundary exists at the base. NS1 and NS2's native node and channel ABI
assertions observe the absent boundary only through the base observation above.

## NS1 — native channel ABI ownership, marking, capacity growth and teardown

**Actor.** The native fixture driver in `tests/native-sync/ns1.lean`, linked with the temporary test-native
build of `leanin-core/c/sync_core.c`.

**Boundary.** The exported C ABI (`np_sync_chan_new`, `np_sync_chan_try_send`, `np_sync_chan_try_recv`,
`np_sync_chan_close`, `np_sync_chan_destroy`, `np_sync_node_new`, `np_sync_node_destroy`,
`np_sync_chan_attach_node`, `np_sync_chan_park_send_locked`) and the read-only `np_sync_test_*` probes.

**Given.** Fresh native channels with zero, enormous (`> UINT64_MAX`), small finite (`1`, `5`, `12`) and
cyclic capacities; boxed sentinel values and a boxed sentinel waiter descriptor with finalizer counters.

**When.** The fixture calls `np_sync_chan_new` for each bound, sends and receives finite-capacity values
through wrap and growth, exercises borrowed acceptance and full/closed refusal, closes and repeatedly
destroys channels, and lets channel, node and payload shells reach their finalizers.

**Then.**

- `np_sync_chan_new 0` returns a typed `IO.Error` (`userError`) naming capacity 0, while an enormous `Nat`
  capacity is accepted with `cap_unbounded=1`, `cap_low=0`, an initial physical ring of 8, and no stored
  values (`size=head=tail=0`) before any send.
- A finite capacity of 5 and 1 keeps `cap_low` and the initial ring equal to the bound; a full channel refuses
  a further send; empty and closed sends and receives report their typed result values.
- For capacity 12 the ring starts at 8, never exceeds 12, preserves FIFO values across wrap, a non-zero head
  and a growth at the ninth value (ring 8 to 12, head reset to 0, tail 9), and observes `size/head/tail` at
  each staged point; after 12 values both further sends report `full` and all 12 values drain in order before
  `empty`.
- A borrowed send on acceptance marks a non-scalar payload (`is_mt=1`) and retains it once (`rc` 1 to 2);
  a full or closed refusal leaves the borrow unmarked (`is_mt=0`) and unretained (`rc` unchanged) and the
  refused sentinel finalizes once when the caller drops it. Receive moves the owned reference out
  (`rc=1`, `is_mt=1`) with no extra retain and its drop finalizes once.
- Close leaves buffered values readable until drained and then reports closed; a second close returns no
  waiters and repeated destroy drops nothing new. `np_sync_chan_destroy` drains residual buffered payloads
  and a parked waiter descriptor exactly once (`sentinel` finalizer count 3), sets
  `destroyed=closed=1`, clears ring and waiter counts and leaves linked nodes in `DONE` with no waiter; the
  repeated destroy adds no finalizer count.
- The channel and node shell finalizers each increment their probe count once and release residual references
  exactly once; a channel shell finalized without an explicit destroy releases two buffered sentinel values
  once (`sentinel` finalizer count 2).
- Class registration is observed through the class-ready probes, each shell through `is_mt=1`, and the
  empty-class publication path through the marked payload and waiter observations.
- The production `leanin-core/.lake/build/lib/libsync_core.a` carries `sync_core.o`, every production `np_sync_*` entry point and no
  `np_sync_test_*` symbol.

## NS2 — native waiter node lifecycle and public channel route settlement

**Actor.** The native fixture driver (`tests/native-sync/ns2.lean`) at the `np_sync_node_*`/
`np_sync_chan_*` ABI and probes, plus a public `Task.Sync.Channel` caller on synchronized executor,
owner-stop and recording-route fixtures.

**Boundary.** Exported native node/channel calls and read-only `np_sync_test_node_*`/list probes; public
`Channel.new/send/recv/trySend/tryRecv/close` under public `Task.Ctx`/`Task.Item` contexts and public
`Sched.Executor`/`OwnerStop` stop behavior.

**Given.** Fresh native channels and nodes with boxed sentinel waiter descriptors; public channels with
`Ctx.unbound` recording push routes, a fresh executor with one carrier on worker 1, one-shot events as
ordering gates, and public `Cancel` tokens and `OwnerStop` capabilities.

**When.** The native phases create, attach, park, cancel, detach, close and destroy nodes and channels in each
phase; the public phases park and wake unowned waiters through each route, park a receiver under a
cancellable token, and stage one accepted retry beside two stop-settled waiters on a held worker before
calling `Executor.stop`.

**Then.**

- `np_sync_node_new` returns an empty `PREPARING` node (`state=0`, `has_waiter=linked=list_kind=0`) and its
  shell is multi-threaded. `np_sync_chan_attach_node` stores a marked waiter (`is_mt` 0 to 1, returns 1,
  `has_waiter=1`, state stays `PREPARING`); on an already `CANCELLED` node it returns 0, leaves the node
  cancelled and does not mark, and finalizes the owned waiter descriptor exactly once.
- Parking under the core lock links a sender node in the sender list (`state=PARKED=1`, `linked=1`,
  `list_kind=1`, sender count with `has_waiter=1`) and a receiver node in the receiver list (`list_kind=2`,
  receiver count); a linked node holds one counted shell reference, so the node shell does not finalize
  after its local handle drops and does finalize once when close releases the link.
- Cancelling a `PREPARING` node sets `CANCELLED=3` without linking; a later send or receive park returns
  refusal (1) and leaves the node unlinked with zero list counts. Cancelling a `PARKED` node unlinks it
  once, returns `Some waiter` once with the marked descriptor, leaves the node `CANCELLED` with
  `linked=has_waiter=0`, and drops no descriptor while the returned value is held; a second cancel returns
  none and the descriptor finalizes once only when released.
- Cancelling a detached node in `TAKEN=2` is a no-op: the returned batch still carries its marked descriptor,
  `node_destroy` on it does nothing, and the descriptor finalizes once only when the batch is released.
  Cancelling `DONE=4` is also a no-op.
- `np_sync_node_destroy` is idempotent in each phase: on a `PREPARING` node it drops an attached waiter
  once and reaches `DONE=4`; on a `CANCELLED` node it drops nothing; on a `PARKED` node it unlinks, clears
  the node's waiter and list fields, leaves list counts zero and drops the waiter once; on `DONE` it changes
  nothing. A second destroy adds no finalizer count.
- `np_sync_chan_close` detaches all sender and receiver nodes into one caller-owned `List Waiter` batch:
  both nodes become `TAKEN=2` with `linked=has_waiter=list_kind=0`, senders and receivers become zero,
  the batch holds both marked descriptors, and a second close returns an empty list. Buffered values drain
  in order before `closed`; a later send reports closed.
- `np_sync_chan_destroy` with linked nodes unlinks and releases every waiter once: buffered sentinel value
  and both waiter descriptors finalize exactly once (count 3), nodes become `DONE=4` with no waiter and no
  link, channel is destroyed/closed and drained, and a repeated destroy adds no finalizer count.
- A send detaches the whole receiver list into its own returned batch and a receive detaches the whole
  sender list into its own returned batch; each operation's returned batch holds its descriptors while
  held and finalizes them once on release, with node states `TAKEN`, counts zero and no waiter on any node.
- Locked readiness reports room/value on open channels, full/empty checks, and closed on a closed channel
  after buffered values drain. Parking a fresh node on a closed channel returns 2 without linking and on a
  destroyed channel returns 1 without linking, leaving the node `PREPARING`.
- On the public boundary, `trySend` and `tryRecv` wake an unowned waiter on the supplied push route; `send`
  and `recv` wake an unowned waiter on the waking step's `ctx.resume`; `close` wakes a parked receiver on
  its captured `resumeShared`. In each case the other recorded route stays empty, the retry does not run
  until its recorded item is fired, and the operation results match the paired value. Two staged operations
  on separate carriers, `trySend` on one parked receiver's channel and `tryRecv` on one parked sender's
  channel, each wake only their own channel's waiter on their own supplied push route, record their own
  result, and fire their own retry.
- Token cancellation on a parked receiver produces no settlement (`done` count stays 0 after the watcher
  and later barriers), leaves the channel usable, and a later send/receive returns its own value. On a held
  worker, one receiver woken by `trySend` before `Executor.stop` yields exactly one accepted retry with
  `value:accepted` on the owner lane, while a parked receiver and a parked sender settle exactly once each
  with `.closed` on the owner lane; each completion thread id equals its registration thread id and each
  owner-lane index is 1.

## NS3 — native semaphore/mutex ABI, arbitrary-precision permits and public Semaphore/Mutex/Cancel

**Actor.** The native fixture driver in `tests/native-sync/ns3.lean` re-declaring the exported
`np_sync_sem_*` and `np_sync_node_*` C externs and the read-only `np_sync_test_sem_*` probes, importing the
shared sentinel declarations from `tests/native-sync/fixture.lean`, plus a public `Task.Sync.Semaphore`,
`Task.Sync.Mutex` and `Cancel` caller on synchronized gates.

**Boundary.** The exported SemCore C ABI (`np_sync_sem_new`, `np_sync_sem_destroy`,
`np_sync_sem_try_acquire`, `np_sync_sem_release`, `np_sync_sem_lock`, `np_sync_sem_unlock`,
`np_sync_sem_try_acquire_locked`, `np_sync_sem_park_locked`, `np_sync_sem_attach_node`,
`np_sync_sem_cancel_node`), the node shell calls, the read-only `np_sync_test_sem_*` probes, and public
`Semaphore.new/acquire/tryAcquire/release`, `Mutex.new/lock/unlock/tryLock` and `Cancel` watcher behavior.

**Given.** Fresh semaphore cores over arbitrary-width permit counts (`0`, small values, `UINT64_MAX`,
`2^64`, `2^64+5`, `2^128`, `2^128-1`), boxed sentinel waiter descriptors with finalizer counters, fresh
nodes, and a fresh executor, carrier gate and recording push routes for the public checks.

**When.** The native phases create, acquire, release, attach, park, cancel, destroy and finalize semaphore
cores and nodes across every phase; the public phases park an acquirer and cancel it, release while a held
worker blocks retry execution and then cancel, and exercise a mutex through public `tryLock`/`lock`/`unlock`.

**Then.**

- `np_sync_sem_new` preserves the full width of the Lean `Nat`: zero has `permits_low=0`, `permits_limbs=0`,
  `permits_zero=1` and refuses `try_acquire` and locked acquire; small counts hold their low word; a zero
  semaphore's release returns an empty batch and makes one permit available; `UINT64_MAX` acquires to
  `UINT64_MAX-1`, releases back to `UINT64_MAX`, releases again carrying to low `0` with limb 0 equal to 1,
  and acquires back borrowing to low `UINT64_MAX` with no limbs; `2^64` and `2^64+5` exhibit both carry and
  borrow across the fast word and limb 0; and `2^128-1` carries through two cold limbs on release
  (`limbs=3`, limb 0 and 1 zero, limb 2 one) and borrows back to low `UINT64_MAX` with two limbs
  (`0xFFFFFFFF`, `0xFFFFFFFF`) on acquire.
- `np_sync_sem_release` returns its own detached `List Waiter` batch: with two parked waiters it carries both
  marked descriptors (`9001:1`, `9002:1`), clears their lists, sets both nodes `TAKEN=2` with no waiter, link
  or list kind, makes one permit available, and returns nothing on a second release; a second semaphore's
  parked waiter stays parked and untouched until its own release returns that one descriptor. Descriptors
  finalize only when the batch is released, once each.
- `np_sync_sem_attach_node` stores a marked waiter on a live `PREPARING` node and returns 1; on a cancelled
  node it returns 0, drops the owned descriptor once and leaves the node cancelled; on a destroyed semaphore
  it returns 0 and drops the descriptor once; a later park on that cancelled or destroyed node returns 1 with
  the node unlinked.
- `np_sync_sem_park_locked` links a node on a zero semaphore (`0`, `PARKED=1`, list kind 3, waiter count 1)
  and refuses a second park; a parked cancel unlinks once, returns `Some waiter` with the marked descriptor,
  sets `CANCELLED=3`, and a second cancel returns none; on an available permit it returns 2 without linking
  and decrements the count to zero; a destroyed semaphore returns 1 with the node still `PREPARING`; a
  cancelled node returns 1; cancel on a `TAKEN` or `DONE` node is a no-op and leaves its state unchanged.
- `np_sync_sem_destroy` is idempotent: it detaches two parked waiters once (descriptor finalizer count 2),
  sets `destroyed=1`, clears waiters and permit storage (`low=0`, `limbs=0`, `zero=1`), marks both nodes
  `DONE=4` with no waiter, link or list kind, and a repeated destroy adds no finalizer. The semaphore shell
  finalizer increments its probe count once and releases its residual parked waiter once (descriptor count 1,
  node shell count 1); the semaphore class registers and every shell is multi-threaded.
- On the public boundary, cancelling a parked acquirer consumes no permit: the later release makes one
  permit available, the first fresh `tryAcquire` takes it and the second sees none; a release executed while
  a held worker blocks the woken retry and a subsequent token cancellation leaves no settlement and one
  available permit; a mutex accepts one `tryLock`, refuses a second, parks a lock waiter that acquires on
  the supplied unlock push route with no item on the waiter route, and while that holder holds the mutex a
  further `tryLock` is false and after unlock it is true.
- The production `leanin-core/.lake/build/lib/libsync_core.a` carries `sync_core.o`, all channel/node/semaphore production entry points
  (25 required symbols) and no `np_sync_test_*` symbol.

### NS3 base observation

At the base revision `76c03401d3a23fbdd7e5362e92b99404c48e8bb9`, read from an isolated source archive outside
the repository, `nix develop -c bash tests/native-sync-contract.sh NS3 --base-root <archive>` exits 0 and
records three named roles:

- **Absence evidence.** No `c/sync_core.c`, no `np_sync_sem_new`, `np_sync_sem_release`,
  `np_sync_sem_park_locked`, `np_sync_sem_cancel_node`, `np_sync_sem_attach_node`,
  `np_sync_sem_try_acquire` or `np_sync_test_sem_*` source match, no defined `np_sync_sem_*` archive symbol,
  no `SemCore` name, and the semaphore/node extern link probe resolves no `np_sync_*` symbol in the base
  archive.
- **Equivalent exposure check.** The base `LeanIn/Task/Sync.lean` keeps its semaphore over Lean
  `Std.Mutex SemState` (`Std.Mutex SemState` and `SemState` occurrences are present), so no native permit
  core is exposed under another name.
- **Detector-validity control.** The same source/archive symbol detector and link probe resolve
  `np_pinned_cell_new` (`c/pinned_cell.c`) and `np_lane_slot_new` (`c/lane_handoff_common.c`) in the base
  archive and the control probe links against it.

The public cancellation and mutex assertions are preservation controls exercised with the public API on
this tree; their public boundary exists at the base and they are not claimed as base failures.

## NS4 — public surface preservation and representation narrowing

**Actor.** A downstream Lean consumer at the public module surface of `LeanIn.Task.Sync`: the positive
consumer in `tests/native-sync/ns4.lean` imports only `LeanIn.Task.Sync`, and the negative probes are
generated into a scratch directory by `tests/native-sync-contract.sh`.

**Boundary.** The public declarations and operation signatures of `LeanIn.Task.Sync` and the compile-time
visibility of representation internals.

**Given.** The built `LeanIn.Task.Sync` module from the repository (or, with `--base-root`, a base-Sync
build compiled into a temporary output directory from the isolated base archive).

**When.** The script compiles the positive consumer and then compiles one small probe for each narrowed name:
`Semaphore.state`, `SemState`, `Semaphore.mk`, `Mutex.sem`, `Mutex.mk`, `Semaphore.core`, `Mutex.core`,
`Channel.mk`, `Channel.state`, `Channel.cap`, `ChanState`.

**Then.**

- The positive consumer compiles all preserved public declarations and operations with their exact
  signatures: `Channel` and `Channel.new`, `send`, `trySend`, `recv`, `tryRecv`, `drain`, `close`;
  `SendResult` (constructors, `BEq`, `DecidableEq`, `Repr`); `RecvResult` (constructors, `BEq`, `Repr`);
  `Semaphore.new`, `acquire`, `tryAcquire`, `release`; `Mutex.new`, `lock`, `unlock`, `tryLock`;
  `WaitGroup.new`, `add` with and without its default count, `done`, `wait`, `pending`; and `Channel` stays
  opaque as a type.
- Every negative probe is refused with an unknown identifier, unknown constant or invalid field error naming
  that probe; any probe that compiles is reported as resolved and the run ends at status 1 naming the
  resolved probes. A probe failure for any other reason is a setup error (status 2), never a refusal.

### NS4 base observation

At the base revision `76c03401d3a23fbdd7e5362e92b99404c48e8bb9`, read from an isolated source archive outside
the repository, `nix develop -c bash tests/native-sync-contract.sh NS4 --base-root <archive>` compiles the
base `LeanIn/Task/Sync.lean` in a temporary output directory without reusing the current build's Sync module,
compiles the positive consumer successfully, and compiles the five base representation probes
`Semaphore.state`, `SemState`, `Semaphore.mk`, `Mutex.sem` and `Mutex.mk`; the run ends at status 1 with the
unavailable-name assertion naming those five resolved probes. The six remaining probes (`Semaphore.core`,
`Mutex.core`, `Channel.mk`, `Channel.state`, `Channel.cap`, `ChanState`) are refused at the base as well.

## Stress — public Task.Sync contention, cancellation, close and owner stop

**Actor.** The public-boundary driver in `tests/native-sync/stress.lean` using only the public `Task.Sync`
API and public executor/carrier, context, cancellation and item entry points.

**Boundary.** Public `Channel`, `Semaphore`, `Mutex`, `Cancel`, executor and carrier operations under
concurrent carriers and off-carrier synchronized gates.

**Given.** Fresh executors with four carriers, bounded channels of capacity 4 and 1, semaphores with zero,
two or one permits, mutexes, boxed public route logs, counters and one-shot gates; no external service,
clock or network.

**When.** Four carriers run two producers and two receivers over a bounded channel; four carriers contend on
a two-permit semaphore and on a mutex; off-carrier steps park and release or cancel acquirers before parking,
while parked, and after a release wake; channels close twice with buffered values and parked senders and
receivers; and a held worker parks five channel waiters before an accepted retry and an owner stop.

**Then.**

- Channel pressure delivers all 120 values exactly once with no failure, no extra value and no missing value
  across concurrent producers and receivers; semaphore contention keeps at most two holders active, accounts
  for all 160 acquisitions, ends with zero in-flight holders and leaves exactly two permits available
  (true, true, false); mutex contention keeps at most one holder active, accounts for all 160 acquisitions,
  and leaves the mutex free (first `tryLock` true, second false).
- Over eight rounds each of before-park, parked and release-then-cancel wake-race, a cancelled acquirer
  settles zero times, the released permit is available to a fresh acquire (8 of 8), no second acquire succeeds
  and no cancelled retry runs; the wake-race rounds each record one detached woken item.
- Closing a channel twice is idempotent, later sends report `closed`, and buffered values drain in order
  before `closed`; parked senders and receivers wake once on their captured route, settle `closed` after
  their retry item fires, and receive nothing before it fires; a buffered value stays readable after close
  before `closed`.
- One injected accepted send and two parked receivers and two parked senders on a held worker settle
  exactly once each: the accepted receiver completes with `value:accepted`, the four remaining waiters
  complete with `closed`, and no waiter has a duplicate settlement.

The stress selector is a public-boundary regression check on this tree; its command is
`nix develop -c bash tests/native-sync-contract.sh stress` and its expected result is status 0.

## NS6 — native sync trusted-base documentation records

**Actor.** The documentation check in `tests/native-sync-contract.sh NS6`, reading `docs/decisions.md`,
`docs/primitive-theory.md` and `docs/proof-strategy.md`; with `--base-root` it reads the same three pages
from the isolated base archive.

**Boundary.** Literal content of the three documentation pages and the same-run affirmative
detector control; no runtime code, fixture, external service or clock is exercised.

**Given.** The three documentation pages of the current tree (or, with `--base-root`, the same three pages
from the isolated base archive).

**When.** The script runs the literal detector over existing `D14` and `c/pinned_cell.c` text in those pages
as its affirmative control, then scans each page for the required native-sync records, emitting one
`ns6|role=...` record per control and required marker and one missing-marker assertion record.

**Then.**

- The detector control matches existing `D14` text in all three pages (`### D14 — The sync primitives are the
  task layer` in `docs/decisions.md`, `No change from the sync primitives (W6, D14).` in
  `docs/primitive-theory.md`, and `sync primitives change the TCB in no way (D14).` in
  `docs/proof-strategy.md`) and `c/pinned_cell.c` in `docs/proof-strategy.md`. A control that does not match
  is status 2.
- `docs/decisions.md` carries the `### D36` heading, `leanin-core/c/sync_core.c`, the `np_sync_chan_*`,
  `np_sync_sem_*` and `np_sync_node_*` family names, `pthread_mutex_t`, C11 `_Atomic`, `lean_mark_mt`, the
  `Historical note, superseded for the native core (D36).` D14/W6 history-preserving supersession, the
  NS1/NS4/`stress` controls and `**Limits.**`.
- `docs/primitive-theory.md` carries the `## Native sync core` section with `leanin-core/c/sync_core.c`, the three
  family names, `pthread_mutex_t`, `C11 atomics`, `lean_mark_mt`, the
  `Superseded for the native core (D36).` note retaining the W6 historical record, NS1–NS3, NS4, `stress`,
  `No new Lean axiom or theorem is added` and `**Limits.**`.
- `docs/proof-strategy.md` carries the bounded trusted row `(D36)` with `leanin-core/c/sync_core.c`, the three family
  names, `pthread_mutex_t`, C11 `_Atomic`, `lean_mark_mt`, `NS1–NS4 and \`stress\`` and
  `not proved or refined`.
- When any required literal is absent the missing-marker assertion ends at status 1 naming the missing
  `file:marker` entries; the pages are not required to contain the literal `NS6`.

### NS6 base observation

At the base revision `76c03401d3a23fbdd7e5362e92b99404c48e8bb9`, read from an isolated source archive outside
the repository, `nix develop -c bash tests/native-sync-contract.sh NS6 --base-root <archive>` returns status
1: all four detector-control markers match and the required-marker records show 38 of 39 required markers
missing (`**Limits.**` in `docs/decisions.md` is the one present at the base), with the missing-marker
assertion naming the absent entries. On the current documentation pages the same command returns status 0
with 4 of 4 controls and 39 of 39 required markers matched.

## Fixed-worker benchmark record

The fixed-worker `channel`, `mutex` and `semaphore` rows were measured with paired baseline and candidate
`perfBench` binaries on one host in three interleaved rounds, baseline then candidate per scenario in each
round.

- Candidate commit: `2d81fcf7e62416548c4af35c6ac64aea95c660fd`.
- Baseline: `perfBench` built from an external source archive of
  `b4c4a0a4b369ee7bf27545e5ef30a5092698b1f4`; the raw lines report `commit=unknown` because that archive
  carries no `.git`, so the baseline commit is recorded from the archive itself.
- Host: `guanyin`, AMD Ryzen 9 7950X3D 16-Core Processor (32 CPUs), kernel `6.18.67`, load
  `3.18/5.16/5.10`.
- Commands (run through `nix develop -c bash` for each binary):
  - `bench/runtime.sh --scenario channel --mode all --iterations 1000 --repeats 3 --pin-cpus 2,3`
  - `bench/runtime.sh --scenario mutex --mode all --iterations 1000 --repeats 3 --pin-cpus 2,3`
  - `bench/runtime.sh --scenario semaphore --mode all --iterations 1000 --repeats 3 --pin-cpus 2,3`
- Samples: three interleaved baseline/candidate rounds with three repeats per mode per round, n=9 per cell.
- Observed median/min ns per op:

  | scenario | mode | baseline median/min | candidate median/min |
  | -------- | ---- | ------------------- | -------------------- |
  | channel | async | 1182/992 | 968/914 |
  | channel | cps | 881/836 | 609/563 |
  | mutex | async | 494/468 | 447/379 |
  | mutex | cps | 538/518 | 501/465 |
  | semaphore | async | 492/471 | 441/358 |
  | semaphore | cps | 544/503 | 486/467 |

- Decision: keep. All six rows improve in median and minimum, and the lifecycle and cancellation contracts
  remain green.

Raw benchmark records (round/arm markers followed by the raw `bench|...` lines; baseline `commit=unknown`
because the baseline archive has no `.git`):

```text
=== round=1 arm=baseline scenario=channel ===
bench|protocol=1|repeat=1|scenario=channel|mode=async|iterations=1000|wallNs=1156886|nsPerOp=1156|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=async|iterations=1000|wallNs=1155182|nsPerOp=1155|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=async|iterations=1000|wallNs=1182644|nsPerOp=1182|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=1|scenario=channel|mode=cps|iterations=1000|wallNs=903683|nsPerOp=903|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=cps|iterations=1000|wallNs=859639|nsPerOp=859|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=cps|iterations=1000|wallNs=853757|nsPerOp=853|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
=== round=1 arm=candidate scenario=channel ===
bench|protocol=1|repeat=1|scenario=channel|mode=async|iterations=1000|wallNs=945773|nsPerOp=945|processWallMs=5|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=async|iterations=1000|wallNs=968506|nsPerOp=968|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=async|iterations=1000|wallNs=1001589|nsPerOp=1001|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=1|scenario=channel|mode=cps|iterations=1000|wallNs=754157|nsPerOp=754|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=cps|iterations=1000|wallNs=625673|nsPerOp=625|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=cps|iterations=1000|wallNs=563704|nsPerOp=563|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
=== round=1 arm=baseline scenario=mutex ===
bench|protocol=1|repeat=1|scenario=mutex|mode=async|iterations=1000|wallNs=494533|nsPerOp=494|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=async|iterations=1000|wallNs=497127|nsPerOp=497|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=async|iterations=1000|wallNs=479794|nsPerOp=479|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=1|scenario=mutex|mode=cps|iterations=1000|wallNs=529559|nsPerOp=529|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.18/5.16/5.10|loadAfter=3.18/5.16/5.10|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=cps|iterations=1000|wallNs=524350|nsPerOp=524|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=cps|iterations=1000|wallNs=549598|nsPerOp=549|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
=== round=1 arm=candidate scenario=mutex ===
bench|protocol=1|repeat=1|scenario=mutex|mode=async|iterations=1000|wallNs=379072|nsPerOp=379|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=async|iterations=1000|wallNs=432054|nsPerOp=432|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=async|iterations=1000|wallNs=447262|nsPerOp=447|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=1|scenario=mutex|mode=cps|iterations=1000|wallNs=475056|nsPerOp=475|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=cps|iterations=1000|wallNs=477891|nsPerOp=477|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=cps|iterations=1000|wallNs=536112|nsPerOp=536|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
=== round=1 arm=baseline scenario=semaphore ===
bench|protocol=1|repeat=1|scenario=semaphore|mode=async|iterations=1000|wallNs=478702|nsPerOp=478|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=async|iterations=1000|wallNs=546031|nsPerOp=546|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=async|iterations=1000|wallNs=478262|nsPerOp=478|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=1|scenario=semaphore|mode=cps|iterations=1000|wallNs=531574|nsPerOp=531|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=cps|iterations=1000|wallNs=550359|nsPerOp=550|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=cps|iterations=1000|wallNs=513669|nsPerOp=513|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
=== round=1 arm=candidate scenario=semaphore ===
bench|protocol=1|repeat=1|scenario=semaphore|mode=async|iterations=1000|wallNs=435119|nsPerOp=435|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=async|iterations=1000|wallNs=463614|nsPerOp=463|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=async|iterations=1000|wallNs=430882|nsPerOp=430|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=1|scenario=semaphore|mode=cps|iterations=1000|wallNs=496176|nsPerOp=496|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=cps|iterations=1000|wallNs=501607|nsPerOp=501|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=cps|iterations=1000|wallNs=585186|nsPerOp=585|processWallMs=5|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
=== round=2 arm=baseline scenario=channel ===
bench|protocol=1|repeat=1|scenario=channel|mode=async|iterations=1000|wallNs=1322972|nsPerOp=1322|processWallMs=56|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=async|iterations=1000|wallNs=1235636|nsPerOp=1235|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=async|iterations=1000|wallNs=1220326|nsPerOp=1220|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=1|scenario=channel|mode=cps|iterations=1000|wallNs=891579|nsPerOp=891|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=cps|iterations=1000|wallNs=881039|nsPerOp=881|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=cps|iterations=1000|wallNs=836875|nsPerOp=836|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=3.17/5.12/5.09|loadAfter=3.17/5.12/5.09|carriers=1
=== round=2 arm=candidate scenario=channel ===
bench|protocol=1|repeat=1|scenario=channel|mode=async|iterations=1000|wallNs=976571|nsPerOp=976|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=async|iterations=1000|wallNs=914323|nsPerOp=914|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=async|iterations=1000|wallNs=920685|nsPerOp=920|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=1|scenario=channel|mode=cps|iterations=1000|wallNs=657503|nsPerOp=657|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=cps|iterations=1000|wallNs=577962|nsPerOp=577|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=cps|iterations=1000|wallNs=609162|nsPerOp=609|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
=== round=2 arm=baseline scenario=mutex ===
bench|protocol=1|repeat=1|scenario=mutex|mode=async|iterations=1000|wallNs=471329|nsPerOp=471|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=async|iterations=1000|wallNs=468243|nsPerOp=468|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=async|iterations=1000|wallNs=493491|nsPerOp=493|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=1|scenario=mutex|mode=cps|iterations=1000|wallNs=522326|nsPerOp=522|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=cps|iterations=1000|wallNs=545500|nsPerOp=545|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=cps|iterations=1000|wallNs=518028|nsPerOp=518|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
=== round=2 arm=candidate scenario=mutex ===
bench|protocol=1|repeat=1|scenario=mutex|mode=async|iterations=1000|wallNs=582590|nsPerOp=582|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=async|iterations=1000|wallNs=439959|nsPerOp=439|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=async|iterations=1000|wallNs=429418|nsPerOp=429|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=1|scenario=mutex|mode=cps|iterations=1000|wallNs=552724|nsPerOp=552|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=cps|iterations=1000|wallNs=501606|nsPerOp=501|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=cps|iterations=1000|wallNs=525833|nsPerOp=525|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
=== round=2 arm=baseline scenario=semaphore ===
bench|protocol=1|repeat=1|scenario=semaphore|mode=async|iterations=1000|wallNs=531493|nsPerOp=531|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=async|iterations=1000|wallNs=481969|nsPerOp=481|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=async|iterations=1000|wallNs=471169|nsPerOp=471|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=1|scenario=semaphore|mode=cps|iterations=1000|wallNs=503190|nsPerOp=503|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=cps|iterations=1000|wallNs=552623|nsPerOp=552|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=cps|iterations=1000|wallNs=544457|nsPerOp=544|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
=== round=2 arm=candidate scenario=semaphore ===
bench|protocol=1|repeat=1|scenario=semaphore|mode=async|iterations=1000|wallNs=427775|nsPerOp=427|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=async|iterations=1000|wallNs=445990|nsPerOp=445|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=async|iterations=1000|wallNs=441632|nsPerOp=441|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=1|scenario=semaphore|mode=cps|iterations=1000|wallNs=480406|nsPerOp=480|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=cps|iterations=1000|wallNs=486909|nsPerOp=486|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=cps|iterations=1000|wallNs=472341|nsPerOp=472|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.92/5.45/5.20|loadAfter=4.92/5.45/5.20|carriers=1
=== round=3 arm=baseline scenario=channel ===
bench|protocol=1|repeat=1|scenario=channel|mode=async|iterations=1000|wallNs=992012|nsPerOp=992|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=async|iterations=1000|wallNs=1193736|nsPerOp=1193|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=async|iterations=1000|wallNs=1097612|nsPerOp=1097|processWallMs=4|processCpuUserMs=10|processCpuSysMs=0|processCpuMs=10|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=1|scenario=channel|mode=cps|iterations=1000|wallNs=944020|nsPerOp=944|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=cps|iterations=1000|wallNs=1074238|nsPerOp=1074|processWallMs=4|processCpuUserMs=10|processCpuSysMs=0|processCpuMs=10|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=cps|iterations=1000|wallNs=874828|nsPerOp=874|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
=== round=3 arm=candidate scenario=channel ===
bench|protocol=1|repeat=1|scenario=channel|mode=async|iterations=1000|wallNs=995056|nsPerOp=995|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=async|iterations=1000|wallNs=946855|nsPerOp=946|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=async|iterations=1000|wallNs=973586|nsPerOp=973|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=1|scenario=channel|mode=cps|iterations=1000|wallNs=581167|nsPerOp=581|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=channel|mode=cps|iterations=1000|wallNs=573072|nsPerOp=573|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=channel|mode=cps|iterations=1000|wallNs=638136|nsPerOp=638|processWallMs=49|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.31/5.31/5.15|loadAfter=4.31/5.31/5.15|carriers=1
=== round=3 arm=baseline scenario=mutex ===
bench|protocol=1|repeat=1|scenario=mutex|mode=async|iterations=1000|wallNs=522005|nsPerOp=522|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=async|iterations=1000|wallNs=509822|nsPerOp=509|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=async|iterations=1000|wallNs=584414|nsPerOp=584|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=1|scenario=mutex|mode=cps|iterations=1000|wallNs=571018|nsPerOp=571|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=cps|iterations=1000|wallNs=538176|nsPerOp=538|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=cps|iterations=1000|wallNs=559356|nsPerOp=559|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
=== round=3 arm=candidate scenario=mutex ===
bench|protocol=1|repeat=1|scenario=mutex|mode=async|iterations=1000|wallNs=466088|nsPerOp=466|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=async|iterations=1000|wallNs=471358|nsPerOp=471|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=async|iterations=1000|wallNs=460378|nsPerOp=460|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=1|scenario=mutex|mode=cps|iterations=1000|wallNs=535180|nsPerOp=535|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=mutex|mode=cps|iterations=1000|wallNs=465017|nsPerOp=465|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=mutex|mode=cps|iterations=1000|wallNs=479303|nsPerOp=479|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
=== round=3 arm=baseline scenario=semaphore ===
bench|protocol=1|repeat=1|scenario=semaphore|mode=async|iterations=1000|wallNs=511484|nsPerOp=511|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=async|iterations=1000|wallNs=492900|nsPerOp=492|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=async|iterations=1000|wallNs=505663|nsPerOp=505|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=1|scenario=semaphore|mode=cps|iterations=1000|wallNs=541913|nsPerOp=541|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=cps|iterations=1000|wallNs=545640|nsPerOp=545|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=cps|iterations=1000|wallNs=593201|nsPerOp=593|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=unknown|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
=== round=3 arm=candidate scenario=semaphore ===
bench|protocol=1|repeat=1|scenario=semaphore|mode=async|iterations=1000|wallNs=449737|nsPerOp=449|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=async|iterations=1000|wallNs=492719|nsPerOp=492|processWallMs=4|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=async|iterations=1000|wallNs=358413|nsPerOp=358|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=1|scenario=semaphore|mode=cps|iterations=1000|wallNs=530522|nsPerOp=530|processWallMs=4|processCpuUserMs=10|processCpuSysMs=0|processCpuMs=10|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=2|scenario=semaphore|mode=cps|iterations=1000|wallNs=484293|nsPerOp=484|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
bench|protocol=1|repeat=3|scenario=semaphore|mode=cps|iterations=1000|wallNs=467021|nsPerOp=467|processWallMs=3|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=32|pinning=2-3|commit=2d81fcf7e62416548c4af35c6ac64aea95c660fd|kernel=6.18.67|cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor|loadBefore=4.29/5.28/5.15|loadAfter=4.29/5.28/5.15|carriers=1
```

## Exit status

| status | meaning |
| ------ | ------- |
| 0 | every assertion of the selected scenario holds |
| 1 | the selected scenario's own assertion failed: a record field differs from the required value or relation, a production archive symbol is missing or a `np_sync_test_*` symbol is present, a base-absence assertion found the boundary present, or an NS6 required native-sync marker is missing |
| 2 | setup failure before the assertion: a build, compile, link, archive or detector-validity control failed, the fixture exited nonzero or produced no single record for a case, the base archive is missing or malformed, an NS6 documentation page is absent, or the invocation is malformed |

Exit 2 is never a scenario result: the run did not reach the assertion. The NS4 base observation is an
expected status 1 result naming the representation probes that still resolve at the base, not a setup error.

## Limits

- The native fixture observes finalizer counts only when Lean reference counting releases a shell or value;
  the channel and node class probes count executed finalizers, not pending garbage, and promise no prompt
  reclamation.
- The public route and owner-stop checks run in-process on fresh executors, carriers and one-shot gates;
  they observe settlement counts, result values, owner thread/lane identity and no settlement for a cancelled
  waiter, not elapsed timing, fairness or ordering between independent waiters.
- Batch descriptor lists are compared as sets where their order is not a public guarantee.
- The base archive detector covers the native sync implementation surface (`c/`, `LeanIn/`, `lakefile.lean`)
  and its compiled native archive; documentation mentions are not implementation exposure.
- These checks cover the native channel, semaphore and mutex cores and their shared waiter nodes, the
  arbitrary-width permit counts, and public route/owner-stop/cancellation preservation for `Channel`,
  `Semaphore` and `Mutex`.
- The NS3 and stress sections extend this page to native Semaphore/Mutex bindings, permit-count width,
  cancellation across parked and woken acquirers, public contention, close/drain and owner-stop settlement.
  The fixed-worker benchmark record is the measurement section on this page.
- NS4 is compile-only: it observes the module surface and representation visibility, not runtime behavior.
  Its base observation compiles only the base Sync module into the temporary build root and resolves all
  other imports from the same shared module build, so the Sync module measured is the base archive's.
- NS6 checks only literal records in the three documentation pages with a same-run affirmative control; it
  does not exercise runtime code or prove the native state machine.
- The benchmark record is a single same-host paired measurement with pinned CPUs; it records observed
  medians and minima for six rows, not a general performance guarantee, and the baseline raw lines carry
  `commit=unknown` because the baseline archive has no `.git`.

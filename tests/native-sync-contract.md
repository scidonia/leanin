# Native sync channel and waiter-node contracts

`c/sync_core.c` holds the native channel ring, its closed bit, its parked waiter lists and the native waiter
nodes, behind private extern bindings in `LeanIn/Task/Sync.lean`. This page fixes the behavior of that exported
C ABI and of the public `Task.Sync.Channel` routes that use it.

The checks drive two kinds of fixtures:

- the native fixture (`tests/native-sync/fixture.lean`, `tests/native-sync/ns1.lean`,
  `tests/native-sync/ns2.lean`) re-declares the exported `np_sync_*` C externs and the read-only
  `np_sync_test_*` observation functions compiled only with `-DNATIVE_SYNC_TEST`. It links a temporary
  test-native build of `c/sync_core.c` from a scratch directory and never imports a private Lean binding or
  reads a private Lean field;
- a public `Task.Sync.Channel` caller (inside `ns2.lean`) drives public channel operations on in-process
  executor, owner-stop and recording-route fixtures. Every action is a public operation; no waiter record,
  channel representation or route field is read.

Synthetic boxed Lean `Sentinel` objects own a native external class whose finalizer increments a counter.
Their tag, multi-thread mark and reference count are observed through the fixture shim, so ownership changes
are measured at the ABI rather than inferred from internal fields. No fixture reaches a network service, a
model or a live clock; capacity, ownership and lifecycle cases are deterministic, and synchronized gates
order the public route and stop cases. Watchdogs bound hangs only and never stand in for an assertion.

The production archive `.lake/build/lib/libsync_core.a` is inspected separately with `ar` and `nm`: the
`sync_core.o` member must export the production `np_sync_*` entry points, and no `np_sync_test_*` probe symbol
may be present. The script adds no lake target.

## Commands

From the repository root:

```sh
nix develop -c bash tests/native-sync-contract.sh NS1
nix develop -c bash tests/native-sync-contract.sh NS2
nix develop -c bash tests/native-sync-contract.sh NS1 --base-root /absolute/path/to/base/archive
nix develop -c bash tests/native-sync-contract.sh NS2 --base-root /absolute/path/to/base/archive
```

The `--base-root` form reads an isolated source archive of the nominated base outside the repository and
reports the absent native sync boundary with its same-detector control.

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
build of `c/sync_core.c`.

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
- The production `libsync_core.a` carries `sync_core.o`, every production `np_sync_*` entry point and no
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

## Exit status

| status | meaning |
| ------ | ------- |
| 0 | every assertion of the selected scenario holds |
| 1 | the selected scenario's own assertion failed: a record field differs from the required value or relation, a production archive symbol is missing or a `np_sync_test_*` symbol is present, or a base-absence assertion found the boundary present |
| 2 | setup failure before the assertion: a build, compile, link, archive or detector-validity control failed, the fixture exited nonzero or produced no single record for a case, the base archive is missing or malformed, or the invocation is malformed |

Exit 2 is never a scenario result: the run did not reach the assertion.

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
- These checks cover the native channel core, waiter nodes and public Channel route/owner-stop preservation.
  They do not cover native Semaphore/Mutex bindings, the stress driver or the benchmark record.

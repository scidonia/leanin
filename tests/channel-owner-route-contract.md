# The public Channel waker's recorded-owner route

A runtime step that registers a `Task.Sync.Channel` waiter records the owner it runs for, and whichever public operation wakes that waiter delivers its retry to that owner before the retry runs. This contract pins that behaviour at the public Channel boundary, across two runtime carriers, together with the fallback a waiter registered outside the runtime keeps, and the cancellation gate the retry re-enters through.

Every action in the scenarios is a public operation: `Channel.new`, `Channel.send`, `Channel.recv`, `Channel.trySend`, `Channel.tryRecv`, `Channel.close`, `Task.Async.step`, `Task.Async.push`, `Task.Ctx.unbound`, `Task.Item.ofIndexed`, `Task.Item.ofAction`, `Runtime.startCarriers`, `Carriers.tids`, `Runtime.sharedPush`, `Runtime.fired` and `Sched.Executor.pushPinnedRaw`. No scenario reads the channel's representation, a waiter record, or a context's route fields. No scenario performs network I/O or depends on a live runtime clock or model.

Command: `nix develop -c bash tests/channel-owner-route-contract.sh CO1` (likewise `CO2`, `CO3`), from the repository root.

## The fixture

The script compiles one temporary Lean caller against the tree under test. It builds the `tcpClient` executable, compiles the caller with `lake env lean --stdin -c`, and links it with that build's response file after removing the executable's own root object and the `-lnetuv` flag already covered by the response file's explicit `libnetuv.a` archive, so the caller runs against the library built from this tree's source. A path-only or no-package manifest needs only a built `.lake`; `.lake/packages` is required only when the manifest declares non-path packages. The caller creates an executor of two workers, starts two carriers, and prints one `actors|worker0Tid=...|worker1Tid=...|callerTid=...` record naming the two carrier threads in worker order and the calling thread.

Work is placed on a named carrier with `Sched.Executor.pushPinnedRaw`, and each computation is a `Task.Item.ofIndexed` root whose action calls `Runtime.fired`, which builds the contexts the runtime builds at fire time. A computation that has to park returns after registering, and a scenario's gate is queued behind every registration it needs complete. Ordering is carried by one-shot mutex/condition-variable gates the caller opens at the prescribed point and by fences queued on a named route, never by an elapsed time. Every observation is a thread id, an operation result, or a sequence number the caller's own gates bound.

## CO1 — each step-driven Channel wake retries on its owner

**Actor.** A consumer of the public Channel operations running on two runtime carriers, and an off-carrier caller that gates them.

**Boundary.** The four public Channel operations that wake a waiter from a step: `send`, `recv`, `trySend` and `tryRecv`.

**Given.** Four capacity-one channels. Two are empty with a parked receiver; two hold a seed value and have a parked sender. All four registrations run on worker 0 and record the thread they registered on, and worker 0 then holds its carrier at a gate.

**When.** Worker 1 performs, in order, `send` with `by-send` on the first empty channel, `recv` on the first seeded channel, `trySend` with `by-trySend` on the second empty channel, and `tryRecv` on the second seeded channel. The two `try` operations are passed worker 1's own route. Worker 1 then reports its own completion. The caller queues one fence on the runtime's shared route — where a wake delivered with the local verb has already spilled — waits for the fence, releases worker 0, and waits for all four parked operations to finish.

**Then.** Exactly one `co1` record exists for each operation, shaped `co1|operation=...|ownerTid=...|wakerTid=...|retryTid=...|waitResult=...|wakeResult=...`. For every record:

- the waiting operation returned the paired value — `send` returns `value:by-send` and the waking send returns `sent`; `recv` returns `sent` and the waking receive returns `value:seed-recv`; `trySend` returns `value:by-trySend` and the waking try-send returns `sent`; `tryRecv` returns `sent` and the waking try-recv returns `value:seed-tryRecv`;
- `ownerTid` is the carrier thread the registration ran on, and it is the actors record's worker 0;
- `wakerTid` is the one unheld carrier's thread, and it is the actors record's worker 1, distinct from `ownerTid`;
- `retryTid`, the thread that ran the retry body, equals `ownerTid`.

**Why.** A wake is a hint and the retry is the operation's own step; if that step runs on the waker instead of on the waiter's owner, a cross-worker wake moves a computation off the carrier that owns it and the route a waiter records means nothing.

## CO2 — close wakes both waiter kinds on their owner; an ownerless waiter keeps the shared route

**Actor.** The same consumer, plus the off-carrier caller as a closer.

**Boundary.** `Channel.close` on a full capacity-one channel with a parked sender and on an empty capacity-one channel with a parked receiver, and `Channel.close` on a third channel whose receiver was registered by a thread that owns no carrier.

**Given.** Worker 0 registers a blocked sender on the full channel and a blocked receiver on the empty one and records the thread it registered on, then holds its carrier at a gate. The caller registers a receiver on the third channel by stepping `Channel.recv` under `Task.Ctx.unbound`: a context that records no owner, so the operation keeps the shared route.

**When.** While worker 0 is held, the caller closes the third channel and queues one fence on the shared route; the ownerless receiver completes on the one carrier that is not held. Then a worker-1 step closes the two waiter channels, and the caller queues another fence on the shared route after that step's own completion marker, waits for the fence, releases worker 0, and waits for both parked operations.

**Then.** Exactly one record exists for each of `close-send`, `close-recv` and `unbound-close`.

- `close-send` and `close-recv` are shaped `co2|operation=...|ownerTid=...|closerTid=...|retryTid=...|result=closed`: `ownerTid` is the registration thread and the actors record's worker 0, `closerTid` is worker 1, `retryTid` equals `ownerTid`, and the retried operation returned `closed`.
- `unbound-close` is shaped `co2|operation=unbound-close|closeTid=...|retryTid=...|result=closed`: `closeTid` is the caller's thread, `retryTid` is the one carrier that was free, distinct from `closeTid`, and the retried receive returned `closed`.

**Why.** `close` is a plain `IO` operation with no step context, so it is the one wake producer that must choose a route before it runs; a waiter that recorded an owner must be woken on that owner, and a waiter that recorded none must still ride the global shared route, which this scenario's positive control shows has not been replaced.

## CO3 — a cancellation between the enqueue and the retry leaves its value readable

**Actor.** The same consumer, plus the off-carrier caller as the canceller.

**Boundary.** `Channel.recv` under a cancellation token, `Channel.trySend`, and `Channel.tryRecv` on the same channel.

**Given.** Worker 0 registers a receiver under a fresh token on an empty capacity-one channel, records the thread it registered on, and holds its carrier at a gate.

**When.** While worker 0 is held, worker 1 `trySend`s the unique `cancel-marker`, records the enqueue order, tells the caller the wake is queued, and then holds its own carrier at a second gate so neither a local-route retry nor an owner-lane retry can dequeue. The caller sets the token, records the cancellation order, then records `wakerReleaseSeq` immediately before releasing the second gate. Worker 1 then queues a fence on the runtime's shared route and one on worker 0's pinned lane. The caller waits for the shared-route fence, records the owner-release order, releases worker 0, and waits for the lane fence. Only then does it read the value through `Channel.tryRecv`.

Then, in a second phase, a separate receiver registers on worker 0 under a fresh token and holds the same carrier; worker 1 `trySend`s `live-marker` and queues the same pair of fences, and the caller waits for the shared-route fence before releasing worker 0 and for the lane fence after.

Both receiver continuations increment one shared retry-body counter.

**Then.**

- Exactly one `co3|phase=cancel|...` record, with `enqueueSeq < cancelSeq < wakerReleaseSeq < localFenceSeq < ownerGateReleaseSeq < ownerFenceSeq`, `trySendResult=sent`, `retryBodyCount=0`, `markerRead=value:cancel-marker`, `cancelTid` the caller's thread, and `wakeTid` worker 1. The cancelled receiver's body did not run, and the value it never took is still obtainable through a separate public operation.
- Exactly one `co3|phase=live|ownerTid=...|wakerTid=...|retryTid=...|retryBodyCount=...|trySendResult=...|recvResult=...` record with `ownerTid` worker 0, `wakerTid` worker 1, the two distinct, `retryTid` equal to `ownerTid`, `retryBodyCount=1`, `trySendResult=sent`, and `recvResult=value:live-marker`.

**Why.** The cancel gate re-enters the waiter's own step, so a wake that arrives before the cancellation is checked must still reach the owner and must still transfer nothing; the live receiver is the same counter moving once, which is what makes the zero above an observation rather than a counter that cannot move.

## Exit codes

| status | meaning                                                                                                                                                                                                     |
| ------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 0      | every assertion of the selected scenario holds                                                                                                                                                              |
| 1      | the selected scenario's own Then failed: a retry ran away from its recorded owner, a result value differs from its pair, an ordering relation does not hold, or a cancellation body ran                     |
| 2      | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a gate or fence did not arrive, or the watchdog expired |

Exit 2 is never a check result: the run did not reach the assertion.

## Limits

- Each record is read from exactly one record line, and token presence alone is never taken as a relation: the owner, waker, closer and cancel identities are thread ids observed by the work itself, and the cancellation order is read from sequence numbers the caller's gates bound.
- The scenarios cover Channel step-driven wakes, `close`, an ownerless waiter, and cancellation at one chosen point. They say nothing about Semaphore, `WaitGroup`, `Mutex`, `drain`, fairness, arrival order, or timing.
- The retry-body counter is per scenario run; the cancellation record reads it before the live phase starts.
- The two carrier thread ids are read after both carriers have recorded themselves, using a fixed startup wait bound; expiry is a setup failure. No assertion depends on elapsed time.
- The shell's build and invocation watchdogs bound setup and waits the fixture cannot force. Their expiry reports a setup failure, not the scenario's own Then.

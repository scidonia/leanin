# A theory of the primitives

What the externs `leanin` stands on actually guarantee, stated precisely enough to be used as hypotheses. This is the piece that closes the semantics gap: without it there is no term for a theorem to be *about*.

______________________________________________________________________

## 1. What a theory has to be

Not a pile of axioms in the void. The shape is an **interpretation**:

- an abstract machine `M` — a state type and a transition relation, ordinary Lean;
- an interpretation `⟦·⟧` from the fragment of Lean `IO` we use into `M`'s transitions;
- one axiom per primitive, of the form "`⟦op⟧` is *this* transition relation".

Then every theorem is about `M`, stated in plain Lean, and the trusted base is the claim "the C++ behaves as `⟦·⟧` says".

This is not smuggled assumption. `BaseMutex.lock`, `Condvar.wait` and the rest are `opaque` with `@[extern]` (`Mutex.lean:28,38,51,96,100,104`) — they are **genuinely uninterpreted constants**. Giving them a meaning is a precondition for proving anything at all, not an extra leap. The leap is the one already stated: that the implementation matches the interpretation.

**Why not Iris or `Std.WP`.** Both reason about a *modelled language*, and our code is Lean `IO`. Either choice forces us to model our own code *and* still bridge to Lean — two gaps instead of one. What our code actually needs is far less: every critical section is a transaction, and mutual exclusion gives serializability (§5).

______________________________________________________________________

## 2. The machine

`M` is deliberately small, and it is sized to the code we actually write:

| Component                             | Kind      | Why it is there                                                          |
| ------------------------------------- | --------- | ------------------------------------------------------------------------ |
| `engine`                              | Lean data | the run queue, the inject queue, per-task bookkeeping, the stopping flag |
| `locks : LockId → LockState`          | abstract  | one per `Mutex`                                                          |
| `condvars : CondvarId → set ThreadId` | abstract  | waiters only — **no payload** (A5)                                       |
| `threads`                             | set       | holders and waiters                                                      |
| `clock : Nat`                         | monotone  | `monoNanosNow`                                                           |

A **step** is one of: a local engine transition (pure, no axiom needed); a lock operation; a condvar operation; or — in v2 — a spawn.

The point of this shape: *the engine is Lean data*, so anything the scheduler computes is sequential Lean reasoning. The axioms exist only at the four boundaries where the engine touches a primitive.

______________________________________________________________________

## 3. The axioms

`needed` says which milestone consumes it: **v1** = single-carrier core (D2), **v2** = multi-carrier.

| #   | Primitive                         | Guarantee                                                                                                               | `needed`    |
| --- | --------------------------------- | ----------------------------------------------------------------------------------------------------------------------- | ----------- |
| A1  | `BaseMutex.lock` / `unlock`       | mutual exclusion; release *synchronizes-with* the next acquire, so a holder observes every write of the previous holder | v1, v2      |
| A2  | `BaseMutex.tryLock`               | non-blocking; returns `true` iff it acquired                                                                            | v1          |
| A3  | `BaseMutex.unlock`                | requires ownership; releasing without holding is undefined                                                              | v1, v2      |
| A4  | `Condvar.wait`                    | **atomically** releases the mutex and blocks; reacquires before returning                                               | v1, v2      |
| A5  | `Condvar.notifyOne` / `notifyAll` | unblocks ≥1 / all *current* waiters                                                                                     | v1, v2      |
| A6  | dedicated task ⇒ `pthread_create` | a new OS thread runs the closure; creation *happens-before* its first instruction; joinable                             | v1 (W4), v2 |
| A7  | `IO.monoNanosNow`                 | non-decreasing                                                                                                          | v1          |

Sources: A1–A3 `mutex.cpp:27–39` → `std::mutex`, ISO C++ `[thread.mutex.requirements]`; A4–A5 `mutex.cpp:55–69` → `std::condition_variable`, `[thread.condition.condvar]`; A6 `object.cpp:792` → `thread.cpp:120–137`; A7 `object.cpp:421`.

### Which of these turned out to be theorems

Building the model (`LeanIn/Theory/World.lean`) changed the accounting, and for the better. A1's mutual exclusion, A3's precondition impossibility, A4's permission for spurious wakeups, and A5's absence of memory are all **proved as theorems about the model** — none of them is assumed. `#print axioms` confirms it, so the claim is mechanical rather than a promise:

```
'LeanIn.notifyOne_no_waiters' depends on axioms: [propext]
'LeanIn.reacquisition_while_others_wait' depends on axioms: [propext, Quot.sound]
```

Lean's built-in axioms only — no bridge axioms. What remains axiomatic is the connection between the model and the running program (`LeanIn/Theory/Bridge.lean`, one bridge axiom per native operation), each citing the C++ or the standard clause it claims the runtime honours. **The TCB is therefore smaller than this document originally claimed**, and the audit is a build step rather than an intention.

### The absences

These are the load-bearing half, because each one *forces* a design constraint rather than being a caveat we note and move past.

**A1 — no fairness, no order.** `std::mutex` is explicitly unspecified-order. So: no starvation-freedom, no FIFO *across threads*, no bounded acquisition latency. Our own FIFO discipline governs the **scheduler's queue order, not dispatch order**, and the docs must not conflate them. It says nothing about the public `Channel` surface: that API promises no FIFO/arrival order for buffered delivery and no waiter order at all ([`interface.md`](interface.md) §5, [`channels.md`](channels.md)). This is exactly mCertiKOS's position — their lock starvation-freedom holds only under an explicit fairness assumption on the hardware/OS scheduler.

**A4 — spurious wakeups are permitted.** A bare `wait` is not a condition. Therefore `Condvar.waitUntil` / `Mutex.atomicallyOnce` (`Mutex.lean:107,164`) is the *only* admissible shape, and a bare `wait` should be unrepresentable in `leanin`'s API.

**A5 — notifications are not queued.** A condvar has no memory: `notify` with no waiter is lost, and notifying outside the lock can lose the wakeup. So every park/wake protocol carries its own state — the `stopping`/`jobs` flags are *forced*, not defensive. Park/unpark correctness is a protocol obligation we discharge, never something a primitive gives us.

**A6 — no scheduling guarantee.** Spawn says a thread exists and what happens-before it; nothing about when it runs, on which core, or in what order relative to its siblings. Any *progress* claim in v2 therefore needs either a fairness assumption or a proof obligation about our own protocol plus that assumption.

**A7 — no resolution guarantee.** A clock is not a scheduler; it cannot bound latency.

______________________________________________________________________

## 4. What the axioms are consumed by

Exactly one place: a **serializability lemma**, which this document states but does not prove.

> If the interpretation of each critical section is a transaction on the guarded state, and A1–A3 hold, then every observable behaviour of the concurrent program is the behaviour of *some* sequential execution of those transactions.

**The lemma is not proved in this tree.** It is the load-bearing missing link behind every argued-not-proved refinement here: the executor composition `Impl.op ⊑ Model.op` is recorded as an explicit assumption in [`decisions.md`](decisions.md) D30, with its proof tracked as [`scidonia/leanin#114`](https://github.com/scidonia/leanin/issues/114), and the service-level correspondence is D15's separate unproved argument. "Once that is proved" below is therefore a conditional, not a description of the current state.

Once that is proved, all scheduler correctness is **sequential reasoning about transactions** — which is why the axioms stay out of the way instead of threading through every proof. Concretely:

- the abstract invariant is over `engine` state, untouched by concurrency;
- each critical section is one transaction, proved to preserve it;
- A4/A5 appear only in the park/wake protocol, whose obligation is "no lost wakeup", stated against the condvar's waiter set and discharged by the protocol's shape (state checked and notification issued under the same lock).

**Derived, not decreed.** Two property-ladder consequences fall out of the axioms rather than being editorial choices:

- **P2 (completion)** must be stated *conditional on a fairness hypothesis* about the OS/thread layer, because A1 gives no fairness and A6 gives no scheduling guarantee. The hypothesis belongs in the theorem statement.
- **P9 (fairness)** is not attainable from these primitives at all. It can only be a property of our own discipline under that hypothesis.

**What the lemma would also have to reach, for O2's convention half.** The marker that bounds what crosses a carrier boundary (`LeanIn/Task/Send.lean`, D19) narrows a *type*, not a closure's captured environment: a caller can still hand a task a value it shares with a thread, and no private constructor reaches that. Closing that half — a *proved* non-interference property for a restricted subset of the API — needs this lemma extended to reason about a task's captured environment against the transactions that touch it, which is why D19 records the capture as a documented convention rather than a promise.

______________________________________________________________________

## 5. Discharge

An axiom nobody checks is a liability, so each is discharged three ways.

**1. The model is published.** A1–A5 are the ISO C++ specifications of `std::mutex` and `std::condition_variable`; A6 is POSIX `pthread_create`. The axiom cites a clause, not our optimism.

**2. The wrapper adds nothing.** `mutex.cpp` is 158 lines of boxing and `static_cast` — there is no caching, no bookkeeping, no state. `lean_io_basemutex_lock` is literally `get(mtx)->lock()` (`:27–29`); `lean_io_condvar_wait` is `std::condition_variable::wait` under `adopt_lock_t` (`:55–60`). So "the wrapper preserves the spec" is a *reading*, not a leap. `thread.cpp:120` is `pthread_create` with a 1 GiB reserved stack.

**3. A control per axiom** — a test that would fail if the axiom were false, because a marker that never fires passes forever:

| Axiom | Control                                                                                                                                                                                                                                                                                                                                                                                           |
| ----- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| A1    | an unguarded shared counter loses updates under contention; the same counter under a `Mutex` does not. Shows mutual exclusion is doing work.                                                                                                                                                                                                                                                      |
| A2    | `tryLock` returns `false` exactly while another thread holds the lock, and never blocks.                                                                                                                                                                                                                                                                                                          |
| A4    | a bare `wait` without a predicate returns even though nobody notified — demonstrating why `waitUntil` is mandatory.                                                                                                                                                                                                                                                                               |
| A5    | `notify` with no waiter, then `wait`, blocks: the notification is lost. Then the same shape with state+lock held does not.                                                                                                                                                                                                                                                                        |
| A6    | `controlDedicated` (default `controls` mode): a dedicated `Task` reads a value written before its spawn (happens-before), reports a tid distinct from the caller's (a new OS thread), and `IO.wait` returns its result (joinable). SC12's off-carrier detector reads the same fact where the work ran, and the standing `dedicat` row prices a thread per job, the price the bounded pool avoids. |
| A7    | `monoNanosNow` is non-decreasing across samples in several threads.                                                                                                                                                                                                                                                                                                                               |

______________________________________________________________________

## 6. What is deliberately *not* in the theory

- **Atomics.** Not exposed by Lean (grepped `Std.Sync`, `Init/System`: no load/store/CAS). Lock-per-queue (D4) means v1 does not need them; adding them later means adding a primitive *and* weak-memory reasoning, which is a separate decision.
- **`IO.Ref`.** Open as O1 in [`decisions.md`](decisions.md); the leaning is to keep it invisible behind `Mutex α` so that reasoning outside a lock is unrepresentable.
- **Fairness and real time.** Not provable from A1–A7 and not claimed. See §3 absences.
- **The VM's abort channel.** Not a primitive and not a proof obligation. `abortE`/`tryAbortE`/`Outcome` are Lean constructors, and the transport wrapper reaches only socket effects the driver already had (`recvTimeoutRaw`, `sendRaw`, `sendAllRaw`), so nothing is added to the register. What it does add is a **semantic trust**: that an abort raised at a transport operation is preserved through the interpreter's continuations, through `bind`, `tryE`/`attempt` and the compiled driver's await, so the connection closes as a transport error rather than being answered. That uniformity is a tested correspondence — HC1 at the public socket and the focused `vmabort` controls — argued in [`proof-strategy.md`](proof-strategy.md) §2 (D23), not proved.
- **The compiler and FFI.** Lean's code generator, the C++ compiler, and the ABI are trusted and unmodelled. They are part of the TCB and belong in the same table as the axioms, not in a footnote.

The direct `IO.Promise` operations remain on D7's register. `LeanIn/Runtime/Blocking.lean:163-183` uses `IO.Promise.new`, `Promise.resolve` and `Promise.result?` for its liveness witness, controlled by `controlWitness`. `LeanIn/Async/StdAsync.lean:114-127` uses those same Promise operations and `Task.map` (`sync := true`) to bridge machine completion to `Std.Async.Async`; STD1 in `tests/std-async-contract.md` drives a task-backed awaiting machine through that result path. Both direct call sites use D7's existing operations and citations; no new primitive is added. `Mutex`+`Condvar` cover the queue, not either Promise result path. Anything outside D7's list is not used.

**No change from the multi-carrier work (W8, D19).** The queue discipline at P carriers and its park protocol add no direct external operation: one `Std.Mutex` per worker's pool, one for the shared cell — `Std.Mutex.new`/`atomically`, which is **A1** — and `Std.Condvar`'s `notifyOne`/`notifyAll` (**A4/A5**), over pure list and `Array` code (the inject's growable deque is pure Lean over `Array`, already `Ring`'s container). `IO.asTask … Task.Priority.dedicated` (**A6**) is called by `Runtime.startCarriers` in library code and is already controlled by `controlDedicated`. No atomics (the absence above still holds), no new syscall or `IO.Promise` construction in this multi-carrier change. At that revision, `Blocking.lean`'s direct Promise reach was the only one; the `Std.Async` driver is a later user of the same registered operations (current note above), so D7's operation set remains unchanged. `#print axioms` for the new model theorems names no bridge axioms: dependencies are the Lean built-ins `propext`, `Quot.sound` and `Classical.choice` where a proof uses `by_cases`, `simp` or `split`. The finding is again D13's.

**No change from the sync primitives (W6, D14).** `LeanIn/Task/Sync.lean` adds no primitive above and no citation. Its whole mechanism is one `Std.Mutex` critical section per operation — `Std.Mutex.new` and `atomically`, which is **A1**, already on the list — over pure list and natural-number code: no atomics (the absence above still holds), no new syscall or `IO.Promise` reach in this sync-primitives change. At that revision, `Blocking.lean`'s direct Promise reach was the only one; the `Std.Async` driver is a later user of the same registered operations (current note above), so D7's operation set remains unchanged. `#print axioms` is unchanged too, because W6 adds no theorem — the semaphore's invariant is stated and deferred in D14, not proved here. The finding is the same one D13 made of the blocking pool: a new mechanism over already-registered primitives adds a design, not a primitive.

**No change from the bounded accept loop (W14, D15).** `LeanIn/Runtime/Net.lean`'s `serveBounded` adds no direct external operation: its whole mechanism is `Task.Sync.Semaphore` — the W6 primitive, itself one `Std.Mutex` critical section over pure list and natural-number code, which is **A1**, already on the list — over `Listener.accept`, `Conn.recv` and `Conn.send`, which are W1's socket seam, and `Runtime.withTimeout`, which is W3's timer leaf (`Std.Async.sleep`). No atomics (the absence above still holds), no new syscall or `IO.Promise` reach in this accept-loop change. At that revision, `Blocking.lean`'s direct Promise reach was the only one; the `Std.Async` driver is a later user of the same registered operations (current note above), so the register remains unchanged. `#print axioms` for the new theorems names nothing beyond `propext`, `Classical.choice` and `Quot.sound`, and the service model itself is pure (no `IO`). The finding is again D13's: a new mechanism over already-registered primitives adds a design, not a primitive.

**No change from the task-local context and the handle registry (W12, D16).** `LeanIn/Task/Basic.lean`'s `Local` and `Ctx.local` and `LeanIn/Task/Registry.lean` add no direct external operation: the context is pure structure whose operations are a field read and a record update, and the registry's whole mechanism is `Std.Mutex.new`/`atomically` — **A1**, already on the list — over pure list code. No atomics (the absence above still holds), no new syscall, and no `IO.Promise` reach in this context/registry change. At that revision, `Blocking.lean`'s direct Promise reach was the only one; the `Std.Async` driver is a later user of the same registered operations (current note above), so D7's operation set remains unchanged. `#print axioms` is unchanged too, because W12 adds no theorem — the registry's and the local's invariants are stated and argued in D16, not proved here. The finding is again D13's: a new mechanism over already-registered primitives adds a design, not a primitive.

**No change from the runtime handle, the counters and the clock (W13, D18).** `LeanIn/Runtime/Basic.lean`, `Clock.lean` and `Time.lean` add no direct external operation beyond those already listed: their whole mechanism is `Std.Mutex`/`Std.Condvar` (`BaseMutex`/`Condvar`, **A1/A4/A5**), pure list and natural-number code, and `IO.monoNanosNow` (**A7**) for the clock's reading — all on D7's list — and `HarnessClock` calls no clock at all. The one import edge into `Std.Async` that is new is `Std.Async.Signal` in `LeanIn/Runtime/Leaf.lean`, and it supplies only the signum enumeration: the watcher is the shim's own (`np_uv_signal_watch`/ `np_uv_ctx_signal_watch` → `uv_signal_start`, `c/netuv.c`), reached through `Runtime.awaitSignal` → `Io.signalWatch` and delivered to the loop as an `EV_SIGNAL` event. That is D3's wholesale leaf reuse — the sockets and timers already stand on the same shim seam — so it is a leaf the register already names ("external events"; timers, sockets, signals, processes) rather than a new primitive. No atomics (the absence above still holds), no new syscall or `IO.Promise` construction in this runtime change. At that revision, `Blocking.lean`'s direct Promise reach was the only one; the `Std.Async` driver is a later user of the same D7 operations, noted above, so D7's register is unchanged. `#print axioms` is unchanged too, because W13 adds no theorem — the handle's critical-section claim is argued in D18, not proved here; the counter-to-model relation is not established there either — D30's pool→executor composition is argued, not proved, and `Snapshot.toModel` is a diagnostic projection rather than a claimed reachable state. The finding is again D13's: a new mechanism over already-registered primitives adds a design, not a primitive.

## Socket bind and peer address lookup

`np_uv_ctx_start_addr` binds an explicit address on a shim loop, passing `UV_TCP_IPV6ONLY` when the caller requires an IPv6-only socket and leaving it unset for the v4-mapped loopback bind and the opt-in `::` dual-stack bind, whose IPv4 mapping the kernel must be able to accept. It cites libuv's `uv_tcp_bind`, `uv_listen` and `uv_tcp_getsockname`, the last because the bound address it returns is the one the OS reports rather than the one requested. **Control:** the IPv6 listener contract in `tests/ipv6-listener-contract.*`; the unchanged IPv4 loopback bind remains TC1 and SC10.

`np_uv_ctx_peer_family`/`np_uv_ctx_peer_ipv4`/`np_uv_ctx_peer_ipv6`/`np_uv_ctx_peer_port` call `uv_tcp_getpeername` on the shim's connection handle, synchronously on the caller's thread; they allocate only the returned address bytes and touch no Lean state, and a refused lookup is family 0 and port 0, which the backend reports as an unavailable remote address. They are the only primitives `Request.RemoteAddr` uses. A peer the kernel reports as `AF_INET6` is returned as IPv6 rather than normalized to IPv4, so an IPv4 client accepted on a dual-stack listener is reported with its v4-mapped address `::ffff:127.0.0.1`. **Control:** the IPv6 and v4-mapped peer readings in the same contract; the unchanged IPv4 path remains SH1.

## TCP client connect and name resolution

Three shim calls carry the TCP client's IPv6 connect and DNS resolution (D25). None is a scheduler primitive; they belong to the socket seam's C shim.

- `np_uv_connect6(addr, port, token, timeout)` cites libuv's `uv_tcp_connect` and `uv_tcp_init`. It copies the 16 address bytes into the shim's submission queue; the loop thread allocates the connection slot and reports the result as the same `EV_CONNECT`/`EV_CONNECT_FAIL` events the IPv4 export uses. **Control:** TC4, an IPv6 loopback echo; the unchanged IPv4 path remains TC1 and SC9.
- `np_uv_resolve(host, token)` cites `uv_getaddrinfo` with `AF_UNSPEC`/`SOCK_STREAM` and `uv_freeaddrinfo`. It copies the host and submits the request on the shim's loop; libuv executes `getaddrinfo` on its **threadpool** and delivers the callback on the loop thread. The callback records each `AF_INET`/`AF_INET6` result as a family byte plus its address bytes in a loop-thread-only table. **Control:** TC5, an A-only and an AAAA-only `localhost` exchange.
- `np_uv_resolved(token)` is not a libuv call. It copies that table into a `ByteArray` and releases the slot; a token with no slot yields an empty array, which Lean treats as a mismatched completion. **Control:** TC5.

**The trusted assumption.** The DNS path assumes libuv's pool makes progress and that its callback is delivered on the shim's loop. No Lean carrier executes `getaddrinfo`, so a stalled resolver occupies a pool thread and its request, not a carrier. `Tcp.connectHost` races the resolution against the same total connect deadline with `Clock.live`, so the caller's wait is bounded even when the resolver is slow; the request itself stays until the callback or until `close_all` attempts to cancel it with `uv_cancel`; one already running in the pool completes and frees itself. The DNS-deadline race has no local stalled-resolver fixture, so it is source-level; the connect timer is TC6. Address order and the resolver's own OS timeout are not claimed.

These calls add no Lean axiom, reach no `IO.Promise` and no atomics, and do not change `#print axioms`; D7's scheduler register is unchanged.

## Pipe pair creation, adoption and close

A pipe pair is one local byte stream whose ends are adopted one at a time onto carrier loops. The public route is `LeanIn.Net.Pipe` (`LeanIn/Runtime/Io.lean:5084-5090,5096-5102,5107-5110`); the native bindings below are private, and none is a public raw-descriptor operation.

- `npUvPipePair` (`Io.lean:353`) → `np_uv_pipe_pair` (`c/netuv.c:3689-3710`) creates the pair with POSIX `socketpair(AF_UNIX, SOCK_STREAM, 0, fds)` and returns the two descriptors unadopted, in host order; an empty array reports a refusal (`Io.lean:5084-5090`). POSIX.1-2024's [socketpair specification](https://pubs.opengroup.org/onlinepubs/9799919799/functions/socketpair.html) defines an unbound pair of identical connected sockets and specifies `SOCK_STREAM` as a sequenced, reliable, bidirectional byte-stream type. The libuv 1.52.1 `uv_pipe()` API is a separate constructor, equivalent to `pipe(2)` with `O_CLOEXEC` (`docs/src/pipe.rst:162-174`), and is not used here.
- `npUvCtxPipeOpen` (`Io.lean:364-365`) → `np_uv_ctx_pipe_open` (`c/netuv.c:3750-3776`) queues the adoption; the selected loop's thread initializes a `uv_pipe_t` and calls `uv_pipe_open` (`c/netuv.c:2266-2269`). A successful open transfers ownership to libuv (libuv 1.52.1 `test/test-close-fd.c:58-62`); the descriptor enters the handle's close path, subject to the standard-descriptor exception below. A failed open has not adopted the descriptor (libuv 1.52.1 `src/unix/pipe.c:195-227`, `src/unix/stream.c:402-435`), and the shim closes it once and closes the initialized handle (`c/netuv.c:2270-2275`). `Io.adoptPipe` (`Io.lean:3547-3611`) is the private caller: it closes an end on every pre-submission refusal and treats the shim as owner from the submission call on.
- `npUvPipeCloseFd` (`Io.lean:358`) → `np_uv_pipe_fd_close` (`c/netuv.c:3733-3740`) closes an end that will never be adopted. It reaches a raw `close(2)` through `close_owned_fd` (`c/netuv.c:193-196`), whose failure status is translated and returned as `IO.Error` (`c/netuv.c:3714-3718,3733-3740`); it does not retry. Its two production callers are `Io.adoptPipe`'s refusal path and `End.dispose` (`Io.lean:3554-3563,5107-5110`).
- **The bounded-pair setting is a test-only control.** `np_uv_pipe_test_configure_next_pair` (`c/netuv.c:3520-3524,3675-3682`) arms a one-shot `SO_SNDBUF`/`SO_RCVBUF` request implemented by the arm/take helpers (`c/netuv.c:3545-3571`) and consumed by `np_uv_pipe_pair` (`c/netuv.c:3689-3710`): both descriptors are set in both directions, every effective value is read back and compared with the armed maximum (`c/netuv.c:3587-3619`), and a pair is refused for an inapplicable request, a failed set or query, or a nonpositive or over-maximum effective value (`c/netuv.c:3587-3619`). Each descriptor receives one close attempt, and any failed close is identified in the returned error (`c/netuv.c:3629-3673,3689-3710`). Its only caller is C6's private alias (`LeanIn/Exe/PipeTest.lean:854-861,944`; `c/netuv.c:3520-3524`), a pair without an armed setting keeps the host's own buffer sizes, and the seam supports C6's test premise rather than being a library operation. No contract proves the native FFI setup itself: C6 describes it as a `Given`, but its records do not independently report the set/query results (`tests/pipe.md:381-386,398-405,437-448`).

**The adopted-end close path.** The connection close is submitted through `Runtime.Io.closeWait` (`Io.lean:4839-4840,4824`). The shim's `SUB_CLOSE` path calls `uv_close` directly, or drains an already-shut-down connection first and then closes it from `on_drain` (`c/netuv.c:1444-1450,2624-2649`). The libuv 1.52.1 API says `uv_close` immediately closes wrapped descriptors and defers the callback (`docs/src/handle.rst:142-150`); in the Unix implementation, `uv_close` dispatches named pipes through `uv__pipe_close` and queues the close callback (`src/unix/core.c:159-168,232`), while `uv__stream_close` closes descriptors greater than `STDERR_FILENO` and deliberately leaves 0, 1 and 2 open (`src/unix/stream.c:1509-1512`). The shim frees the `uv_pipe_t` in its close callback (`c/netuv.c:1480-1501`). The raw close above has no libuv handle and no standard-descriptor guard.

**The adoption-control read.** `npUvConnContextOwner` (`Io.lean:462`) → `np_uv_conn_context_owner` (`c/netuv.c:3320-3353`) answers the opaque context id whose registered connection table holds the live slot with the given public identity, or 0 when no live slot matches or the slot is in the unregistered default context. If allocating the context snapshot fails, it returns an I/O error (`c/netuv.c:3320-3353`). It is not a libuv call and names no owner thread; `Io.Conn.nativeContext?` (`Io.lean:4114-4116`) exposes it as `Option UInt64`. C1 and C5 read it to check that an adopted end's live slot is in the selected loop's context. The extern is private, and the read neither adopts, closes nor transfers a descriptor.

The started/late counts are trusted native evidence, not a Lean proof of resolver progress. On the loop-backed path, `ctx_free_impl` seals the entry and drains admitted uses, calls `close_all`, runs up to 64 nonblocking event-loop iterations, requires loop destruction to succeed, removes the entry, and reads the counts; when `ctx->loop == NULL`, it runs `raw_drain` and `drain_submissions` instead (`c/netuv.c:4171-4203,4217-4230`). `res_counts_read` uses the shim's `uv_mutex_t res_lock` (`c/netuv.c:682,1986-1991`); this is not D7's A1 `BaseMutex`/`std::mutex` scheduler primitive (`docs/decisions.md:78-80`). Refusal, partial teardown, and fail-closed retention leave the initially zero outputs unchanged (`c/netuv.c:4146-4148,4193-4199,4211-4215`).

The counted `np_uv_ctx_free_counted` C export shares `ctx_free_impl` with the status-only `np_uv_ctx_free`; only the Lean binding `npUvCtxFreeNative` is private. The status-only export remains in use by the existing callers (`c/netuv.c:4126-4140,4244-4258`; `LeanIn/Runtime/Io.lean:241-259`; `LeanIn/Test/Control.lean:2201,2297,2325`; `tests/native-registration-driver.c:71,374,1129,3161`). `releaseCarrierLoop` folds totals only on status 1 with successful registry removal (`LeanIn/Runtime/Io.lean:1671-1680`); the no-registered-loop route invokes the counted binding directly (`LeanIn/Runtime/Io.lean:2852-2856`).

During loop-backed teardown, `close_all` records cancellation intent and calls `uv_cancel` (`c/netuv.c:2767-2780`), and `on_resolve` increments `res_late` when it consumes that intent (`c/netuv.c:1993-2013`). These are native diagnostics protected by `uv_mutex_t`, not D7 A1, and do not add a Lean axiom or theorem.

**The trusted assumptions, and their limits.** The seam relies on POSIX.1-2024 [socketpair semantics](https://pubs.opengroup.org/onlinepubs/9799919799/functions/socketpair.html), a successful `uv_pipe_open` transferring ownership and a failed one leaving the descriptor unadopted, and libuv 1.52.1's `uv_close` deferring its callback while the Unix stream close releases wrapped descriptors greater than `STDERR_FILENO` and leaves 0, 1 and 2 open (`test/test-close-fd.c:58-62`, `src/unix/pipe.c:195-227`, `src/unix/stream.c:402-435,1509-1512`, `docs/src/handle.rst:142-150`). It assumes nothing about provenance: only descriptors from `np_uv_pipe_pair` are intended, yet the native close validates only that a descriptor is nonnegative (`c/netuv.c:3733-3740`), so a different nonnegative descriptor would be closed. The close paths differ on standard descriptors because libuv's stream close leaves 0, 1 and 2 open while the raw close has no guard. A close error is never retried (`c/netuv.c:193-196`), because POSIX.1-2024 leaves the outcome of an interrupted `close` unspecified ([close specification](https://pubs.opengroup.org/onlinepubs/9799919799/functions/close.html)). A stale-epoch queued adoption discards its secondary close status because its registration already failed and no waiter remains (`c/netuv.c:2716-2727`).

**Controls.** C1 covers pair creation, adoption on the selected loops and the live-slot context read. C5 covers per-end close isolation and the close and release records. C7 covers repeated adoption of a spent end. C8 covers disposal of an unused end and the peer's end of stream. C8's close-error record comes from a private test-only alias (`LeanIn/Exe/PipeTest.lean:1230-1232,1234-1236,1245,1333-1334`); it exercises lower-level invalid-descriptor mapping only, is never given a pair end, and says nothing about a failed public `End.dispose` (`tests/pipe.md`, C8 Limits). The native refusal, queue-full and failed-`uv_pipe_open` paths remain source-level only; the scenarios in `tests/pipe.md` do not exercise them. None proves descriptor ownership or transfer mechanics (`tests/pipe.md`, C1, C5, C7 and C8 Limits).

These bindings leave the proof base unchanged: they add no Lean axiom, reach no `IO.Promise` or atomics, and add no theorem, so `#print axioms` is unchanged; D7's scheduler register is unchanged.

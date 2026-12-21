# Lean delivery wake contract

A pinned connection's completion delivered by its owning loop does not need a native wheel wake: the
owning loop thread is already running the loop and takes the completion on its own lane. A
completion delivered from another thread to a pinned connection whose loop is parked in its native
poll must issue one wheel wake and one native async send targeting that loop's async handle, so the
parked poll returns and the owner runs the continuation.

The fixture is `tests/wake-handshake-lean-contract.sh`, which compiles and links the standalone caller
`tests/wake-handshake-lean-contract.lean` together with the pass-through observer
`tests/wake-handshake-lean-observer.c`. The observer wraps `uv_async_init`, `uv_async_send`,
`uv_run`, `np_uv_ctx_wheel_wake`, `np_uv_ctx_run_nowait` and `np_uv_ctx_run_once_timeout` and
forwards every call to the real implementation; it records the async handle created for the loop
context, each wheel-wake call with its context argument, each async send with its target pointer,
and the `UV_RUN_ONCE` parked entry and mode. No observer substitutes a mode, invents an event or
suppresses a real call. Observation windows and the parked gate use mutex-guarded counters and a
Condvar handshake only: no Then reads a live clock or uses a sleep. The shell watchdog bounds a hang
or crash only and reports it as a setup error.

Command: `nix develop -c bash tests/wake-handshake-lean-contract.sh WH4`.

Records: the caller prints one `record:wakelean|case=WH4|branch=owner|...` line and one
`record:wakelean|case=WH4|branch=foreign|...` line, each carrying its named fields in a fixed order
and `done=1`. The shell parses named fields strictly; an absent, repeated, reordered, empty or
malformed record, a setup record, a build/compile/link failure or a watchdog expiry exits `2`. A
scenario Then that does not hold exits `1` and names the failed relation. No assertion rests on the
presence of raw tokens in concatenated text.

## WH4 — owner-loop delivery wheel-wake elision with foreign parked wake

**Actor.** Owner thread T of a real carrier loop (its thread id recorded with `IO.getTID` and its
native context handle read with `CarrierLoop.nativeHandle`), and a distinct foreign thread F (its
thread id recorded with `IO.getTID` and asserted unequal to T's).

**Boundary.** Public runtime and connection APIs: `Io.startGroupListener`, `Io.connect`,
`Io.accept`, `Connection` observations `Conn.pinsOwner?`/`Conn.acceptedLoopId?`/`Conn.nativeContext?`,
`Conn.setDelivery` with a test-owned owner/foreign route, `Io.sendRaw` (owner raw completion reaching
`Conn.deliver` and `Conn.deliverOn` with `foreign = false`), public `Conn.deliverOnOwner` (foreign
delivery reaching the same helper with foreign origin), and a real `CarrierLoop.driveOnce` loop.
Observations are taken at the link-wrapped native boundary (`np_uv_ctx_wheel_wake(ctx)` count and
context argument, `uv_async_send(async)` count and target handle, and the wrapped `uv_run` parked
entry and mode) and in the public route callbacks and continuation records. No private Lean field,
registry or route cell is read.

**Given.** Inside `Runtime.withCarrierLoop` on T, the caller creates one executor and a public group
listener on an ephemeral loopback port on T's loop, arms the handoff acceptor when that route needs
it, connects one local peer on the same loop through `Io.connect`, and accepts one connection
through `Io.accept`. Both connections remain open and the listener stays bound. The accepted
connection records `conn_pinned = 1`, a nonzero `conn_ctx` equal to `loop_handle`, a nonzero
`conn_async` recorded by the wrapped `uv_async_init` for that context, and
`accepted_loop` equal to T's thread id. T installs its route once through
`Conn.setDelivery accepted ownerPush foreignPush`: `ownerPush` records its calling thread and fires
the item inline on that thread with public `Task.Item.fire`; `foreignPush` records its calling
thread and enqueues the item on a mutex-guarded owner queue. Setup events and wakes are drained
before each observation window.

**When — owner branch.** T submits one public `Io.sendRaw accepted_conn payload resume` with a
fixture-chosen payload and a resume callback that records its thread and result and sets a one-shot
latch. T opens the first observation window with the accepted connection's context and async handle
immediately before driving the loop, and keeps driving `CarrierLoop.driveOnce` until the resume
latch is set, then closes the window. The native write completion is dispatched on T's loop thread
and reaches `Conn.deliver`/`Conn.deliverOn` with `foreign = false`.

**Then — owner branch.**

1. Connection identity: `conn_pinned == 1`, `conn_ctx != 0`, `conn_ctx == loop_handle`,
   `conn_async != 0`, and `accepted_loop == owner_tid`; both operands are the recorded public
   values.
2. Continuation: `owner_push_tid == owner_tid`, `owner_resume_tid == owner_tid`, and
   `owner_result == ok`.
3. Wheel-wake elision: `owner_wheel_wake_count == 0` and
   `owner_wheel_wake_other_ctx == 0`; `owner_async_send_count == 0` and
   `owner_async_send_other == 0`. Both the Lean-facing `np_uv_ctx_wheel_wake` call count and the
   native `uv_async_send` count are asserted, because an unparked owner-thread wake can suppress the
   native send while retaining the wake call.

**When — foreign branch (same-run affirmative control).** After the owner window closes, T arms the
observer's parked gate for T's loop and drives `CarrierLoop.driveOnce` repeatedly while the gate is
still armed, so an already-ready iteration cannot leave the gate unarmed. The armed gate holds
`uv_run(loop, UV_RUN_ONCE)` at wrapper entry and signals its entry Condvar. A dedicated foreign
thread F waits for that entry, records the parked entry and mode, opens the second observation
window, and calls public `Conn.deliverOnOwner accepted_conn k staged_value`. The route's
`foreignPush` runs on F and enqueues the item; the delivery wakes the parked owner loop. F reads and
closes the window, records the release sequence, and releases the gate. T's `uv_run` returns, T's
`driveOnce` returns, T waits for F, then T drains the owner queue and fires the item, recording the
continuation thread, value and sequence.

**Then — foreign branch.**

1. Actor: `foreign_tid != owner_tid`, `foreign_push_tid == foreign_tid`, and
   `foreign_deliver_result == ok`.
2. Parked gate: `foreign_parked_entry == 1` and `foreign_parked_mode == 1` (`UV_RUN_ONCE`),
   recorded before F's delivery call while the gate is held.
3. Wake: `foreign_wheel_wake_count == 1`, `foreign_wheel_wake_ctx == owner_conn_ctx`,
   `foreign_wheel_wake_other_ctx == 0`, `foreign_async_send_count == 1`,
   `foreign_async_send_target == owner_conn_async`, and `foreign_async_send_other == 0`. Across the
   two branch records, `owner_conn_ctx == conn_ctx` and `owner_conn_async == conn_async`.
4. Delivery and order: `foreign_continuation_tid == owner_tid`,
   `foreign_continuation_value == wh4-staged-value`, and the observer sequence numbers satisfy
   `foreign_wake_seq < foreign_release_seq < foreign_continuation_seq`: the wake was recorded while
   the gate was held, the gate was then released, and the continuation ran on the owner after that.

The foreign branch holds on a tree with or without the owner-loop elision and is the same-run
affirmative control proving that the wheel-wake, async-send and parked-gate detectors observe real
events and a real owner-loop delivery.

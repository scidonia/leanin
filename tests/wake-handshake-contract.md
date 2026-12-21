# Wake-handshake contract

A loop must not send an async wake for work submitted while its owner is the running thread and the
loop is not parked in a blocking poll. The owner records pending work under the loop's submission
lock and sees it before any blocking poll; a foreign wake or submission while the loop is parked
sends one async wake targeting that loop's async handle so the poll returns and applies the work.
The same handshake governs stop, listener retirement, accept-side retirement and teardown, and a
queued submission that records events returns through the wheel-armed non-blocking path instead of
entering a blocking `UV_RUN_ONCE` poll.

Command: `nix develop -c bash tests/wake-handshake-contract.sh [WH1|WH2|WH3]`. With no selector
all three run in sequence. The C fixture `tests/wake-handshake-driver.c` links the shim archive
`libnetuv.a` and libuv with pass-through `-Wl,--wrap` observers for `uv_async_init`,
`uv_async_send`, `uv_run`, `uv_loop_init`, `uv_timer_init`, `uv_timer_start`, `uv_timer_stop`,
`uv_close`, `uv_listen` and `uv_accept`. Every observer forwards the real call; it only records
the loop pointer, run mode, timer handle and timeout/repeat, send target, close handle and the
listener/accepted handle identities. No observer substitutes a mode, invents an event or suppresses
a real call. Parked windows hold the owner's real `uv_run(UV_RUN_ONCE)` at wrapper entry with a
Condvar gate after the shim has published its parked state, let a foreign thread act, record the
send count while the gate is held, and only then release the gate. No Then reads a live clock or
uses a sleep; the shell watchdog bounds a hang or crash only and reports it as a setup error.

## Records and verdicts

The driver prints `WH|<selector>|...` lines: one `event=raw` line per observer event inside a window
(`window`, `kind`, `seq`, and the observer's fields) and one `event=branch` line per scenario branch
with `key=value` fields. The shell parses named fields strictly; a missing, duplicate or malformed
record, a driver setup record, a build/compile/link failure or a watchdog expiry exits `2`. A
scenario Then that does not hold exits `1` and names the branch and assertion. No raw token's
presence in concatenated text is used as a relation.

## WH1 — queued-apply event-ready return

**Actor.** Owner thread T of a bound nonzero shim context and a distinct foreign thread F. T binds
the context (`np_uv_ctx_bind_owner` returns 1), starts a listener with `np_uv_ctx_start`, connects
one local loopback peer and drains the setup `EV_ACCEPT`.

**Boundary.** `np_uv_ctx_run_once_timeout(handle, 100)` observed at the wrapped libuv boundary
(`uv_run` mode for the context's loop, `uv_timer_start`/`uv_timer_stop` on the context's wheel
timer, `uv_async_send` target) and at `np_uv_ctx_events_ticketed` plus the peer socket.

**Given.** F submits one `np_uv_ctx_writev_t(handle, full_id, chunks, ticket)` of two small chunks
on the established connection while T is not driving. T opens the observation window immediately
before calling `np_uv_ctx_run_once_timeout(handle, 100)`.

**When.** T performs that timeout iteration and then drains events and reads the peer.

**Then.**
1. For the recorded iteration on the context's loop L (matching the loop recorded for this
   context's `uv_async_init`), there are zero `UV_RUN_ONCE` records and at least one
   `UV_RUN_NOWAIT` record, and the call returns `1`.
2. The wheel-timer records bind the same timer handle H recorded by `uv_timer_init(L, H)`:
   `uv_timer_start(H, timeout=100, repeat=0)` precedes the `UV_RUN_NOWAIT` record and
   `uv_timer_stop(H)` follows it, all in one ordered sequence.
3. The drained event has kind `3` (`EV_WRITE`), connection `full_id` of the submitted connection,
   argument `0` and the submission's ticket; the peer receives exactly the concatenated submitted
   chunk bytes.
4. **Same-run affirmative control:** in a second window with no queued submission or event, T calls
   `np_uv_ctx_run_once_timeout(handle, 0)`. The gate holds `uv_run(L, UV_RUN_ONCE)` at entry, F calls
   `np_uv_ctx_wheel_wake(handle)`, the wrapper records one send whose target equals the context's
   recorded async handle while the gate is held, and releases it. The branch records exactly one
   `UV_RUN_ONCE`, no `UV_RUN_NOWAIT`, one targeted send and no send to another handle. This proves
   in the same run that the mode detector records `UV_RUN_ONCE` when it truly occurs and that the
   target-pointer send detector observes a real wake.

## WH2 — owner-thread zero-send versus foreign parked wake (nonzero and default contexts)

**Actor.** Owner thread T and distinct foreign thread F, for a bound nonzero context and for the
static default context handle `0` (never bound).

**Boundary.** `np_uv_ctx_read_t`/`np_uv_ctx_write_t`/`np_uv_ctx_writev_t` and read delivery on the
real shim context, observed at wrapped `uv_async_send` (target equal to that context's
`uv_async_init` handle) and `uv_run`, and at `np_uv_ctx_events_ticketed`, `np_uv_ctx_take_t` and
the loopback peer.

**Given.** Each context has an active listener and one accepted loopback connection. The peer
writes one byte `S`; a first read is driven to `EV_READ`, `np_uv_ctx_take_t(handle, full_id, 0, 0)`
leaves the byte buffered, and the scenario's second read submission is what delivers it without a
kernel wait. For each context the loop is initialised and its async and wheel handles are recorded;
pending setup wakes are consumed before the parked window.

**When (for each of `ctx=nonzero` then `ctx=default`).**
1. T drives `np_uv_ctx_run_once_timeout(handle, 100)` into the parked gate. F waits for the parked
   entry Condvar and submits `np_uv_ctx_read_t(handle, full_id, 1, 0)`. The send count targeting
   this context's async handle is recorded while the gate is held; F releases the gate. T's
   iteration returns; T drives once more and drains `EV_READ`, then takes one byte.
2. After a fresh buffered sentinel is prepared, T (unparked, alone) submits
   `np_uv_ctx_read_t(handle, full_id, 1, 0)` and the send count is observed immediately; T then
   drives `np_uv_ctx_run_once_timeout(handle, 100)` and drains the read and takes the byte.

**Then.**
1. **Parked foreign affirmative control:** F's read returns `1`; exactly one send targets the
   context's async handle (`send_targeted=1`), none targets another handle (`send_other=0`), and
   the recorded send target equals that handle; the parked iteration returns `1`; the next drive
   returns `1` and yields `EV_READ` with kind `2`, the connection's full id, argument `1`, and the
   taken byte equals `S` (`0x53`).
2. **Unparked owner submission:** the submission returns `1`; zero sends target the context's async
   handle and zero target any other handle; the next drive returns `1` and yields `EV_READ` kind
   `2`, connection `full_id`, argument `1` and the taken byte `S`; its mode list has zero
   `UV_RUN_ONCE` records and at least one `UV_RUN_NOWAIT` record.

## WH3 — lifecycle wake handshake across submit/write/writev/shutdown/close/wheel/stop/abort/rehome/free

**Actor.** Bound nonzero shim contexts with owner thread T, distinct foreign thread F, and for the
rehome branch two owner threads (source S and target T) with a TCP loopback peer.

**Boundary.** Public shim exports `np_uv_ctx_read_t`, `np_uv_ctx_write_t`, `np_uv_ctx_writev_t`,
`np_uv_ctx_shutdown_t`, `np_uv_ctx_close_t`, `np_uv_ctx_stop_listener`, `np_uv_ctx_stop_accepts`,
`np_uv_ctx_wheel_wake`, `np_uv_ctx_stop`, `np_uv_ctx_rehome`, `np_uv_ctx_listener_mode`,
`np_uv_ctx_start`, `np_uv_ctx_start_group`, `np_uv_ctx_connect` and `np_uv_ctx_free`, observed at
the wrapped libuv boundary and at `np_uv_ctx_events_ticketed`, `np_uv_ctx_take_t` and the loopback
peer. Every context/connection branch uses a fresh context bound on its owner thread with its loop,
async and wheel handles recorded; every parked window consumes pending wakes first and records the
send count while the gate is held.

**Then (branch relations).**

- **WH3-a — unparked submissions.** On a fresh bound context with a live listener/connection, T
  submits each of read (buffered sentinel), write, writev, shutdown, close, stop_listener (bound
  through `np_uv_ctx_start_group(..., force_handoff=1)`, listener mode `2`) and outbound connect
  while unparked. Each submission returns `1` and records zero targeted sends and zero sends to any
  other handle. The next `np_uv_ctx_run_once_timeout(handle, 100)` applies it and yields: read ->
  `EV_READ` kind `2`, connection `full_id`, argument `1`, taken byte `S`; write and writev ->
  `EV_WRITE` kind `3`, connection `full_id`, argument `0`, peer receives exact concatenated bytes;
  shutdown -> `EV_SHUTDOWN` kind `4`, connection `full_id`, argument `0`, peer sees EOF; close ->
  `EV_CLOSE` kind `10`, connection `full_id`, argument `0`; stop_listener -> listener mode `0`
  after starting at `2`; connect -> `EV_CONNECT` kind `8` with the requested token and a nonzero
  connection id.
- **WH3-b — pending-before-park.** On a fresh bound listener context, T calls
  `np_uv_ctx_wheel_wake` (raw Lean `Unit` object) or `np_uv_ctx_stop_accepts` (returns `1`) while
  unparked: zero targeted sends and zero other sends. T's next
  `np_uv_ctx_run_once_timeout(handle, 100)` records zero `UV_RUN_ONCE` and at least one
  `UV_RUN_NOWAIT`.
- **WH3-c — parked foreign submissions.** With T held at the parked `UV_RUN_ONCE` gate, F performs
  each of read (buffered sentinel), write, writev, shutdown, close, wheel_wake or stop_listener on
  that context. Each records the submission result (`1`, or raw Unit for wheel_wake), exactly one
  send targeting the context's async handle and no other send while the gate is held; the parked
  iteration returns and the next drive applies the submission with the same event/effect as WH3-a
  (or, for wheel_wake, the parked poll returns without queued work). The stop_listener branch
  starts with listener mode `2` and ends at `0`.
- **WH3-d — parked stop wake.** With T parked on a live bound context with a listener and
  connection, F calls `np_uv_ctx_stop`; while held, exactly one send targets the async handle and
  none another handle. After release the parked iteration returns `1`; the next
  `np_uv_ctx_run_once_timeout(handle, 100)` returns `2` and the window records `uv_close` for the
  context's async handle and its listener handle. The live context handle remains usable for WH3-j.
- **WH3-e — unparked stop.** On a fresh bound context with a listener, T calls `np_uv_ctx_stop`
  while unparked: zero targeted sends and zero other sends; the next
  `np_uv_ctx_run_once_timeout(handle, 100)` returns `2`.
- **WH3-f — stop_accepts.** Unparked: `np_uv_ctx_stop_accepts` returns `1`, sends zero wakes, and
  the next timeout iteration has zero `UV_RUN_ONCE` and at least one `UV_RUN_NOWAIT`. Parked
  foreign control: returns `1`, exactly one targeted send while the gate is held and none other,
  and the parked iteration returns `1`.
- **WH3-g — stop_listener.** On a fresh bound context at listener mode `2`, `np_uv_ctx_stop_listener`
  returns `1`. Unparked: zero sends; the next drive applies the stop and listener mode becomes `0`.
  Parked foreign control: one targeted send while the gate is held and none other; after release
  the next drive applies the stop and listener mode becomes `0`.
- **WH3-h — rehome source/target/commit wake.**
  1. Source S and target T are bound on their own threads and hold live listeners; S has one fresh
     accepted loopback connection `src_id`. T is parked at its `UV_RUN_ONCE` gate. On unparked S,
     `np_uv_ctx_rehome(s_handle, src_id, t_handle, ticket, ticket2, ticket3)` returns `1` and
     records zero sends targeting S's async handle. S's next timeout iteration applies the move,
     queues the descriptor to T and records zero `UV_RUN_ONCE` with at least one `UV_RUN_NOWAIT`.
     While T's gate is held, S's apply sends exactly one wake targeting T's async handle and no
     other; T's parked iteration returns `1`.
  2. Before T's next drive, S is held at its parked gate. T's drive applies the adopted descriptor,
     records `EV_REHOME` kind `16` with a nonzero connection id different from `src_id`, argument
     `0`, and ticket `ticket2`; its commit send wakes parked S with exactly one targeted send and
     no other while S's gate is held. S's parked iteration returns `1`.
  3. S's next non-blocking drive applies the commit, closes the old source handle (observed through
     `uv_close` on the exact handle recorded by `uv_accept`), and records `EV_REHOME_FINISHED` kind
     `18` with connection `src_id`, argument `0` and ticket `ticket3`.
  4. On the moved connection T writes a payload, the peer receives those exact bytes and replies;
     T's read yields `EV_READ` on the moved connection and takes exactly the reply bytes.
  5. Both contexts free with return `1`.
- **WH3-i — free/teardown.** A fresh bound listener context unparked with no queued submissions has
  T call `np_uv_ctx_free`: the return is `1`, zero targeted sends and zero other sends, and
  `uv_close` for the async handle is observed in the window before the free returns. Subsequent
  calls on the freed handle (`wheel_wake` raw Unit, `stop` IO Unit success, `stop_accepts`,
  `stop_listener`, `write`) record zero sends targeting the freed async handle and zero other
  sends and return the existing refusals (`0` for the push-submission exports). A fresh bound
  context stopped and driven to loop gone (`2`) before `np_uv_ctx_free` is the same-run control:
  its async handle was already closed before the window, the free returns `1`, and it records zero
  targeted and zero other sends.
- **WH3-j — no send after async close.** Using the live context whose loop was destroyed by the
  WH3-d stop (`np_uv_ctx_run_once_timeout` returned `2`), the async handle was already observed
  closed. Calling `np_uv_ctx_wheel_wake`, `np_uv_ctx_stop`, `np_uv_ctx_stop_accepts`,
  `np_uv_ctx_stop_listener` and `np_uv_ctx_write_t` records zero targeted sends and zero other
  sends; `stop_accepts` returns `1` under its existing post-loop behavior, while `stop_listener`
  and `write` return `0`.

## Scope and limits

The contract covers one in-process scheduler interleaving per parked window and branch; each
parked state is entered deterministically through the wrapped `UV_RUN_ONCE` gate and the parked
publish performed by the shim before the call. It does not enumerate arbitrary concurrent
submitters, multiple simultaneous parked windows on one loop, or general resolver/signal/UDP
wake paths; those remain pinned by the existing timer-wheel, stop-drain, rehome, per-loop-context
and public-wake contracts. Every absence assertion (zero targeted sends, no send after close, stale
handle inertness) is paired in the same run with an affirmative control: a parked foreign wake in
WH2/WH3-c/d/f/g/h and the WH1 idle control, a send observed by the same target-pointer wrapper, and
the listener/connection events delivered by the same decoded event stream.

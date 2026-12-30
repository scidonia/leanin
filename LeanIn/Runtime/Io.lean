module

public import Std
public import LeanIn.Task.Basic
public import LeanIn.Task.Error
public import LeanIn.Task.Sync
public import LeanIn.Runtime.AtomicUInt64


public import Std.Net.Addr
public import Std.Time.Time.Unit.Millisecond
public section
/-!
# The I/O path on our own libuv loop

This is the server-side socket layer: a listener and Conn use our own libuv loop. In the default context, raw socket
completions resume inline on the loop thread. Carrier-bound Conn bodies on the ordinary exclusive route capture
shared delivery in their first step, so raw socket completions enqueue their continuation through the runtime's
inject; a connection a group listener accepted has the accepting worker's two pinned verbs installed as its
route, so its raw and awaited completions are enqueued for that carrier and resume there, whichever thread
delivered them — the owner's lane alone on the owning loop, the woken foreign path from a timer or another
carrier. This replaces the leaf seam on
this path — `Runtime.Leaf.awaitAsyncE` and the `Std.Async` leaf behind it — so completions here come from our own
loop, not the promise bridge.

**C never enters Lean.** `c/netuv.c` records events and leaves read bytes in the connection's own buffer; the
loop thread drains that queue with `npUvEvents` and `npUvTake` and delivers what it finds. No libuv callback
calls back into Lean, and no Lean code runs on a thread Lean did not create.

**A loop per carrier.** `CarrierLoop` pairs one of the shim's contexts with the Lean state its events need — the
connection table, stalled-read slots, the timer queue and wheel, the signal waiter, and the connect-token
counter — and records the carrier thread that owns it. Carrier startup creates one per carrier; the carrier
adopts it, drives it on its idle step and frees it. The default context keeps the singleton path below for
callers outside a carrier loop.

**The default context's loop thread is a stock task, not a carrier.** `uv_run` blocks, so a carrier driving the
default loop would stall the executor it belongs to. The thread is `IO.asTask … .dedicated`, and it runs
`npUvRunOnce` until the shim reports the loop drained. A carrier's own loop uses bounded polls in its idle step
instead, so it never blocks the executor it belongs to.
Carrier-owned loop completions are delivered as shared executor work on the ordinary route: resolving a cell calls
the registering step's `ctx.resumeShared`, and a carrier-bound connection body publishes the serving root's shared
route through `Conn.serveBody` in its first step, so raw socket completions enqueue the body's continuation
through it instead of running it on the loop's callback thread. On a non-pinned carrier-context connection
whose published provider route carries no stop capability, any awaited completion context — including one
carrying `ctx.ownerStop` — follows that route's foreign push non-deferred with no stop hook, while a token-less
no-capability context keeps that route and a token-bearing no-capability context refuses before parking. A group listener's
connection is the scoped exception: its route records the accepting worker and its two pinned verbs, installed
before the body starts. A raw completion the owning loop drains is owner-made and takes the lane alone; an
awaited completion with a settlement capability selects its commit origin from the current firing identity
against the route's stop capability (`Ctx.matchesCurrentOwnerStop`, owner `commitOwner` versus foreign
`commit`); and a timeout that fires on another thread is delivered foreign, taking the lane, the readiness bit
and the broadcast so the owning loop is woken. That installation belongs to the group
wrapper (`Runtime.serveGroupCarriers`), not to the listener: `Io.accept`, `Io.acceptRaw` and `Io.tryAccept` do
not perform it, so calling them directly on a group listener does not give a connection's body the owner
placement described here. In the default context, `Conn` has no shared route and a raw completion runs inline on
the loop thread.

**Where the executor comes from, and why it is not a parameter.** A step's `Ctx` carries `resumeShared`, and
`Runtime.Ctx.at` builds it as `sharedPush e` — the same function for every worker of a given executor. So the
operations take the shared route from the step that submits them, which is where every other delivery in this
runtime takes it (`Runtime/Leaf.lean`'s leaf continuations, `Runtime/Blocking.lean`'s completions, the harness
clock's fire), and the loop thread never needs the executor itself: what it holds is the (cell, push) pair the
submitting step parked. Threading an `Executor` through these signatures would be a second way of reading one
function.

**One listener at a time per shim context, and that is the shim's shape rather than a preference.** A shim
context owns one loop and one listening handle, so the default context's `startListener` retires a running loop
before it binds its own: the previous loop's thread is asked to stop, drained, and joined. A carrier that binds a
listener uses that carrier's own context instead, and that context is retired when the carrier leaves. A
listener whose loop has been retired fails its parked operations loudly rather than hanging — a connection or an
accept from it is a caller error, and it is reported as one.

**The loop thread outlives the work, so a program that bound a listener stops it before returning.** `stop` is
that call. Lean's task manager waits for every dedicated task when the runtime shuts down, and the loop thread is
one: left running it is parked in `uv_run` for as long as its listener exists, so the process finishes its work
and then waits in the runtime's own shutdown for a thread that has nothing to do. There is no exit hook in this
toolchain to register instead, and a process-level signal cannot be used here — Lean's signal machinery owns
those dispositions (see `c/netuv.c`'s header and `stop`'s docstring).

**What a stop does to what is parked.** Every parked operation is a cell in one mutex-guarded table, and both
the loop thread and `stop` take entries from it under that same lock, so a completion and a stop can never
both deliver — and a `Join.resolveFirst` would absorb the second writer anyway. `stop` marks the table
stopped and fails everything parked *before* it asks the shim to stop, so an operation submitted afterwards is
refused at registration instead of parking until the process ends.

**The `hooks` registry is not on this path.** `Runtime.Hooks` counts registrations on `Std.Async` leaves, which
is what a driver reads as "in flight". A socket operation here registers no leaf: it parks on a cell the loop
thread resolves. `Runtime.pending` therefore does not count a parked read any more, which is why the callers'
`hooks` parameter is carried but not read — the accept loops pass it, and their signatures are
the callers'.
-/

namespace LeanIn.Runtime

namespace Io

/-- **How a pollable descriptor source treats the descriptor it was given.** `owned` transfers the descriptor to
the runtime, which closes it exactly once on explicit close or loop teardown; `borrowed` leaves it with the
caller, and the runtime never closes it. -/
inductive FdOwnership where
  /-- The runtime closes the descriptor exactly once on close or loop teardown. -/
  | owned
  /-- The runtime never closes the descriptor; the caller keeps it open until close completes. -/
  | borrowed
  deriving DecidableEq, Repr

/-- **One observed readiness snapshot** from a one-shot poll wait. Each field mirrors one observed poll flag. -/
structure IoReady where
  /-- The descriptor is readable. -/
  readable : Bool := false
  /-- The descriptor is writable. -/
  writable : Bool := false
  /-- The peer disconnected or the descriptor reported a hang-up. -/
  disconnect : Bool := false
  /-- The descriptor reported priority input. -/
  prioritized : Bool := false
  deriving Repr, DecidableEq

end Io

/-- Begin one read on connection `idx`, held to at most `size` bytes. Returns 1 when the read was submitted and 0
when the loop is gone or its submission queue is full, in which case no completion will come. -/
@[extern "np_uv_read"] opaque npUvRead (idx : UInt32) (size : UInt64) : IO UInt32

/-- Begin one read on connection `id`, held to at most `size` bytes and owned by the private registration
`ticket`. 1 submitted, 0 refused. -/
@[extern "np_uv_read_t"] private opaque npUvReadT (id : UInt32) (size : UInt64) (ticket : UInt64) : IO UInt32

/-- Write one buffer on connection `idx`, copying it into memory the write request owns. 1 submitted, 0 refused.
-/
@[extern "np_uv_write"] opaque npUvWrite (idx : UInt32) (bytes : @& ByteArray) : IO UInt32

/-- Write one buffer on connection `id`, owned by the private registration `ticket`. 1 submitted, 0 refused. -/
@[extern "np_uv_write_t"] private opaque npUvWriteT (id : UInt32) (bytes : @& ByteArray) (ticket : UInt64) :
  IO UInt32

/-- Write every buffer of `chunks` on connection `idx` as **one** write, in order: the shim copies them into one
block so the peer reads one segment. 1 submitted, 0 refused. -/
@[extern "np_uv_writev"] opaque npUvWritev (idx : UInt32) (chunks : @& Array ByteArray) : IO UInt32

/-- Write every buffer of `chunks` on connection `id`, owned by the private registration `ticket`. 1 submitted,
0 refused. -/
@[extern "np_uv_writev_t"] private opaque npUvWritevT (id : UInt32) (chunks : @& Array ByteArray)
  (ticket : UInt64) : IO UInt32

/-- Shut down connection `idx`'s write side and report that completion. Closing the handle is `npUvClose`'s
separate operation. 1 submitted, 0 refused. -/
@[extern "np_uv_shutdown"] opaque npUvShutdown (idx : UInt32) : IO UInt32

/-- Shut down connection `id`'s write side, owned by the private registration `ticket`. 1 submitted, 0 refused. -/
@[extern "np_uv_shutdown_t"] private opaque npUvShutdownT (id : UInt32) (ticket : UInt64) : IO UInt32

/-- Close connection `idx`'s handle. 1 submitted, 0 refused. -/
@[extern "np_uv_close"] opaque npUvClose (idx : UInt32) : IO UInt32

/-- Close connection `id`'s handle, owned by the private registration `ticket` (0 for a close nobody awaits). 1
submitted, 0 refused. -/
@[extern "np_uv_close_t"] private opaque npUvCloseT (id : UInt32) (ticket : UInt64) : IO UInt32

/-- Submit an outbound IPv4 connect on the **default context**. `addr` is four host-order octets packed in the
low 32 bits and `port` is host order; `token` identifies the Lean waiter. Returns 1 when the submission was
accepted, 0 when the loop is gone or its submission queue is full. `LeanIn.Runtime.npUvConnect` is the public
entry, which sends a caller that owns a carrier loop to that loop's context instead. -/
@[extern "np_uv_connect"] private opaque npUvConnectDefault (addr port token timeout : UInt32) : IO UInt32

/-- Submit an outbound IPv4 connect on the **default context**, owned by the private registration `ticket`. 1
accepted, 0 refused. -/
@[extern "np_uv_connect_t"] private opaque npUvConnectDefaultT (addr port token timeout : UInt32)
  (ticket : UInt64) : IO UInt32

/-- Submit an outbound IPv6 connect. `addr` is the 16 address bytes in network order; `port` is host order and
`token` identifies the Lean waiter. Returns 1 when the submission was accepted, 0 when the loop is gone, its
submission queue is full, or the byte array is not 16 bytes. -/
@[extern "np_uv_connect6"] opaque npUvConnect6 (addr : @& ByteArray) (port token timeout : UInt32) : IO UInt32

/-- Submit an outbound IPv6 connect, owned by the private registration `ticket`. 1 accepted, 0 refused. -/
@[extern "np_uv_connect6_t"] private opaque npUvConnect6T (addr : @& ByteArray) (port token timeout : UInt32)
  (ticket : UInt64) : IO UInt32

/-- Submit a name resolution (`AF_UNSPEC`, `SOCK_STREAM`) for `host`, completed on the loop thread. Returns 1
when queued, 0 when the loop is gone, the submission queue or the request table is full. -/
@[extern "np_uv_resolve"] opaque npUvResolve (host : @& String) (token : UInt32) : IO UInt32

/-- Submit a name resolution, owned by the private registration `ticket`. 1 queued, 0 refused. -/
@[extern "np_uv_resolve_t"] private opaque npUvResolveT (host : @& String) (token : UInt32)
  (ticket : UInt64) : IO UInt32

/-- The `count * 17` bytes of one completed resolution, releasing its slot: family in the first byte of each
record, then the address bytes. -/
@[extern "np_uv_resolved"] opaque npUvResolved (token : UInt32) : IO ByteArray

/-- Withdraw the resolution submitted under `token`. The statuses are distinct: `1` a queued submission was
removed before the loop could apply it; `2` a cancellation was accepted for a submission the loop had claimed or
already started; `3` nothing outstanding (no queued, claimed, or active request — including a loop that has
already gone, whose closed state is empty); `4` a genuine refusal (a claimed or active request survived a loop
that could not close, or the reserved cancellation path could not take the token). The reserved path is token-coalesced
and sized for every active request plus the one claimed submission, so ordinary submission traffic filling the
shared queue cannot turn an outstanding cancellation into a refusal. -/
@[extern "np_uv_resolve_cancel"] opaque npUvResolveCancel (token : UInt32) : IO UInt32

/-- Monotone count of every `uv_getaddrinfo` invocation, an immediate error included. A control reads it before
and after an operation, so a delta of zero proves no lookup was started. -/
@[extern "np_uv_resolve_started"] opaque npUvResolveStarted : IO UInt32

/-- Resolutions libuv currently holds: handed to `uv_getaddrinfo` and not yet called back. -/
@[extern "np_uv_resolve_live"] opaque npUvResolveLive : IO UInt32

/-- Callbacks that ran after a cancellation was requested for their request — the late completion, counted once
per request. -/
@[extern "np_uv_resolve_late"] opaque npUvResolveLate : IO UInt32

/-- Create the shim's loop, bind `127.0.0.1:port` and listen; returns the port actually bound, or 0 on failure.
The backlog is the shim's own (`511`, libuv's listen argument); the caller's backlog does not reach it. -/
@[extern "np_uv_start"] opaque npUvStart (port : UInt32) : IO UInt32

/-- Apply the queued submissions, then run one loop iteration, arming the wheel timer to wake after
`timeoutMs` so a deadline ends the park exactly as a socket or a submission does; `0` arms no timer, which is
the listener's shape. Returns 1 while the loop has anything left to do and 0 once it has been stopped and
drained — the loop thread's exit condition. -/
@[extern "np_uv_run_once_timeout"] opaque npUvRunOnceTimeout (timeoutMs : UInt32) : IO UInt32

/-- End the poll the loop is parked in so it re-reads the wheel: a timer scheduled with a deadline earlier than
the current park is picked up at once rather than when the old park would have ended. Fires only when the loop
is genuinely parked, so a busy driver's own pushes are not woken spuriously. -/
@[extern "np_uv_wheel_wake"] opaque npUvWheelWake : BaseIO Unit

/-- Watch a signal, as a submission the loop applies on its own thread: `signum` is the signal number,
`repeating` 0 for one-shot or 1 to stay armed. Returns 1 on a successful submission. -/
@[extern "np_uv_signal_watch"] opaque npUvSignalWatch (signum : UInt32) (repeating : UInt32) : IO UInt32

/-- Drain submissions and run one **non-blocking** poll on the default context. Used when the driver has just
produced work itself (a fired timer's continuation is in the executor's inject) and must harvest socket events
without parking. `Io.npUvRunNowait` is the public entry that routes a caller's own loop here or to its context. -/
@[extern "np_uv_run_nowait"] private opaque npUvRunNowaitDefault : IO UInt32

/-- Drain the shim's event queue: `(kind, conn, arg)` triples, flat in one array. -/
@[extern "np_uv_events"] opaque npUvEvents : IO (Array UInt32)

/-- The bytes accumulated on connection `idx`, clearing them. The loop thread's alone: it is called where a
completion's bytes are still that connection's, before the next read on it can start. -/
@[extern "np_uv_take"] opaque npUvTake (idx n : UInt32) : IO ByteArray

/-- Ask the loop to stop and drain. Callable from any thread; the loop thread does the closing. -/
@[extern "np_uv_stop"] opaque npUvStop : IO Unit

/-- The libuv name of an error code — `ECONNRESET`, `ECANCELED` — for a failure a caller can read. -/
@[extern "np_uv_err_name"] opaque npUvErrName (code : UInt32) : IO String

/-- Set the calling thread's CPU affinity to the indices in `cpus`. Returns 0 on success, 1 when the platform
has no `sched_setaffinity`, and `1000 + errno` when the syscall fails; an empty set reaches the syscall and fails
with `EINVAL` rather than being handled specially here. -/
@[extern "np_uv_affinity_set"] opaque npUvAffinitySet (cpus : @& Array UInt32) : IO UInt32

/-- The calling thread's applied CPU affinity, as ascending CPU indices, or the empty array when the platform
cannot report it. A live mask is never empty, so the empty array is the unavailable marker. -/
@[extern "np_uv_affinity_get"] opaque npUvAffinityGet : IO (Array UInt32)

/-! **Per-context exports.** Each binding below drives the loop context named by `ctx`; a handle of `0` names the
default context and is therefore what each legacy binding above calls. A context made by `npUvCtxNew` carries its
own loop, handles, submission and event queues, connection slots and resolver and signal state
(`c/netuv.c:26-34`). A nonzero context is bound to one owner thread by `npUvCtxBindOwner` alone: no loop-affine
call claims it, and once bound only that owner may drive or release it, so a wrong-owner loop-affine call or free
is refused. The native owner record is immutable, is published once, and carries a context reference, so once a
call has resolved the identity and taken its use reference, the owner check and affine admission acquire-load it
without `g_ctx_lock` while its storage stays alive under the reader. Identity and use admission still take that
lock, as do bind, free and retirement, so the registry and lifecycle are serialized rather than lock-free.
Handle `0` keeps the default context's multi-thread `DriverLease` path. -/

/-- Create a loop context of its own. Never returns the default context's `0` handle. -/
@[extern "np_uv_ctx_new"] opaque npUvCtxNew : IO UInt64

/-- The native release behind the public `npUvCtxFree`: free a context made by `npUvCtxNew` — its handles,
requests, event buffer, raw registrations and locks — at the shim layer. The result is the counted release
payload: the shim's own 1 on a complete teardown, or 0 when the loop still owns a close or the caller is not the
context's owner, followed by the context's final resolution `started` and `late` counts, read after its teardown
close callbacks have run and before its storage is released. A refusal or a partial teardown retires nothing, so
its counters are zero and the owner can retry with the live registration intact. The release discards whatever
the loop still holds without producing a completion, so the registered-loop path settles the loop's Lean waiters
first: `releaseCarrierLoop` — shared by the public wrapper and `CarrierLoop.shutdownAndFree` — reaches this
binding only after the loop's `stop` already aborted them. An unregistered context reaches it directly, with no
Lean state to settle. -/
@[extern "np_uv_ctx_free_counted"] private opaque npUvCtxFreeNative (ctx : UInt64) : IO ByteArray

/-- The shim's counted release result: the release status and the context's final resolution counters, read
after the teardown's close callbacks and before the context's storage is released. -/
private structure CtxFreeResult where
  /-- 1 when the teardown completed and retired the context, 0 when it was refused or left for a retry. -/
  status : UInt32
  /-- Resolutions the context started, as read after its teardown close callbacks ran. -/
  started : UInt64
  /-- Callbacks it ran after their cancellation was requested, under the same final reading. -/
  late : UInt64

/-- Decode the counted release payload: three little-endian 64-bit words, status first. -/
private def decodeCtxFree (payload : ByteArray) : CtxFreeResult :=
  let word (off : Nat) : UInt64 :=
    let b (i : Nat) : UInt64 := (payload[off + i]!).toNat.toUInt64
    b 0 ||| (b 1 <<< 8) ||| (b 2 <<< 16) ||| (b 3 <<< 24) |||
      (b 4 <<< 32) ||| (b 5 <<< 40) ||| (b 6 <<< 48) ||| (b 7 <<< 56)
  { status := (word 0).toNat.toUInt32, started := word 8, late := word 16 }

/-- Bind `ctx`'s immutable loop ownership to the calling thread, publishing the native owner record exactly
once. Called only by `CarrierLoop.bindOwner` while it holds the loop's Lean owner lock. Returns 1 when this
thread now owns the context and 0 when the context is stale or sealed, already owned by another thread, or the
record could not be allocated; a failed bind publishes no Lean ownership. The published record is immutable and
carries a native context reference, so a reader that finds it cannot observe a half-published owner or free the
context under itself. After identity resolution and use admission, the owner check acquire-loads the record
without a lock; binding, freeing and retirement stay serialized under `g_ctx_lock`. -/
@[extern "np_uv_ctx_bind_owner"] private opaque npUvCtxBindOwner (ctx : UInt64) : IO UInt32

/-- Bind `127.0.0.1:port` on `ctx` and listen; the port actually bound, or 0. This is the ordinary
exclusive bind, used by `Listener.bind`. -/
@[extern "np_uv_ctx_start"] opaque npUvCtxStart (ctx : UInt64) (port : UInt32) : IO UInt32

/-- Bind an explicit address on `ctx` and listen. `family` is 4 or 6 and `addr` carries that many address
bytes; `clearIpv6Only` passes no IPv6-only flag for IPv6 so the socket's IPv4 mapping works, and 0 keeps
`UV_TCP_IPV6ONLY`. Returns the bound address packed as `[family][address bytes][port, big endian]`, or the
empty array on failure. -/
@[extern "np_uv_ctx_start_addr"] opaque npUvCtxStartAddr (ctx : UInt64) (family : UInt32)
  (addr : ByteArray) (port : UInt32) (clearIpv6Only : UInt32) : IO ByteArray

/-- Bind `path` as a filesystem-namespace listening path on `ctx` and install the pipe accept callback. The
name is a NUL-free path of at most 107 bytes; a name outside that shape is refused here rather than truncated
at the native boundary. Returns 1 when `ctx` now owns a listening pipe, 0 on refusal or bind failure. The shim
creates and binds the socket itself (`socket`/`bind`/`listen`) and records the bound entry's identity with
`stat` after the bind; the descriptor is adopted with `uv_pipe_open`, so libuv performs no pathname unlink on
close, and the applied close unlinks the bound path only when it still resolves to that recorded identity.
Nothing is unlinked on a failed bind, so a path already occupied by a caller's file is left byte-for-byte
intact. -/
@[extern "np_uv_ctx_start_pipe"] private opaque npUvCtxStartPipe (ctx : UInt64) (path : @& ByteArray) :
  IO UInt32

/-- Submit a filesystem-path connect on `ctx`, reported under `token` and owned by the private registration
`ticket`. The path is copied and validated before it is queued. 1 queued, 0 refused. -/
@[extern "np_uv_ctx_pipe_connect"] private opaque npUvCtxPipeConnect (ctx : UInt64) (path : @& ByteArray)
  (token timeout : UInt32) (ticket : UInt64) : IO UInt32

/-- Bind one loop's listener for the explicit group route. `forceHandoff = 0` first attempts an owned
SO_REUSEPORT listener; when the platform or kernel refuses reuseport it binds a plain socket for the
single-acceptor fallback. `1` skips the reuseport attempt so that fallback can be exercised on a platform
that supports reuseport. The fallback duplicates the accepted POSIX descriptor, so it is a load-balancing
route rather than a Windows fallback; Windows is unsupported (`scidonia/leanin#60`). The fallback's
listening callback is installed later by `npUvCtxArmAccept`. Returns the bound port, or 0. -/
@[extern "np_uv_ctx_start_group"] opaque npUvCtxStartGroup (ctx : UInt64) (port : UInt32)
  (forceHandoff : UInt32) : IO UInt32

/-- The route `ctx`'s listening handle was obtained by: 0 none, 1 SO_REUSEPORT, 2 single-acceptor
fallback. -/
@[extern "np_uv_ctx_listener_mode"] opaque npUvCtxListenerMode (ctx : UInt64) : IO UInt32

/-- Register `target` as a destination for the fallback acceptor's accepted sockets. Registration happens
before the acceptor is armed; 1 registered, 0 refused. -/
@[extern "np_uv_ctx_add_accept_target"] opaque npUvCtxAddAcceptTarget (acceptor target : UInt64) : IO UInt32

/-- Install the fallback acceptor's listening callback after every target registered. Runs on the
acceptor's owner loop thread; 1 armed, 0 refused. -/
@[extern "np_uv_ctx_arm_accept"] opaque npUvCtxArmAccept (acceptor : UInt64) : IO UInt32

/-- Stop `target` from adopting a queued accepted socket; 1 acknowledged, 0 when the loop is gone. -/
@[extern "np_uv_ctx_stop_accepts"] opaque npUvCtxStopAccepts (target : UInt64) : IO UInt32

/-- Queue the close of `ctx`'s own listening handle, applied by that loop's owner. A sibling listener
keeps the port; 1 queued, 0 when the loop is gone. -/
@[extern "np_uv_ctx_stop_listener"] opaque npUvCtxStopListener (ctx : UInt64) : IO UInt32

/-- One read on connection `idx` of `ctx`, held to at most `size` bytes. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_read"] opaque npUvCtxRead (ctx : UInt64) (idx : UInt32) (size : UInt64) : IO UInt32

/-- One read on connection `id` of `ctx`, held to at most `size` bytes and owned by the private registration
`ticket`. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_read_t"] private opaque npUvCtxReadT (ctx : UInt64) (id : UInt32) (size : UInt64)
  (ticket : UInt64) : IO UInt32

/-- One write on connection `idx` of `ctx`, copying the buffer into memory the request owns. 1 submitted. -/
@[extern "np_uv_ctx_write"] opaque npUvCtxWrite (ctx : UInt64) (idx : UInt32)
  (bytes : @& ByteArray) : IO UInt32

/-- One write on connection `id` of `ctx`, owned by the private registration `ticket`. 1 submitted. -/
@[extern "np_uv_ctx_write_t"] private opaque npUvCtxWriteT (ctx : UInt64) (id : UInt32)
  (bytes : @& ByteArray) (ticket : UInt64) : IO UInt32

/-- One vectored write on connection `idx` of `ctx`. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_writev"] opaque npUvCtxWritev (ctx : UInt64) (idx : UInt32)
  (chunks : @& Array ByteArray) : IO UInt32

/-- One vectored write on connection `id` of `ctx`, owned by the private registration `ticket`. 1 submitted, 0
refused. -/
@[extern "np_uv_ctx_writev_t"] private opaque npUvCtxWritevT (ctx : UInt64) (id : UInt32)
  (chunks : @& Array ByteArray) (ticket : UInt64) : IO UInt32

/-- Borrowed owner-thread eager single-buffer write on connection `id` of `ctx`. One synchronous `uv_try_write`
with no request allocation, copy, submission or wake. The status word is `0xffffffffffffffff` for no attempt
(declined), the written byte count in the low 32 bits for a full or partial prefix, or `1 <<< 32` tagged with
the signed libuv status in the low 32 bits for a failure. The native export admits only a nonzero context
owned by the calling thread. -/
@[extern "np_ctx_owner_try_write"] private opaque npCtxOwnerTryWrite (ctx : UInt64) (id : UInt32)
  (bytes : @& ByteArray) : IO UInt64

/-- Borrowed owner-thread eager vectored write on connection `id` of `ctx`. Builds a bounded stack array of
the nonzero chunks in order and issues one synchronous `uv_try_write` with that array; zero-length chunks are
skipped and a non-empty all-zero-length vector succeeds coherently with zero bytes. The status word uses the
same encoding as `npCtxOwnerTryWrite`. -/
@[extern "np_ctx_owner_try_writev"] private opaque npCtxOwnerTryWritev (ctx : UInt64) (id : UInt32)
  (chunks : @& Array ByteArray) : IO UInt64

/-- Shut down connection `idx` of `ctx`'s write side. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_shutdown"] opaque npUvCtxShutdown (ctx : UInt64) (idx : UInt32) : IO UInt32

/-- Shut down connection `id` of `ctx`'s write side, owned by the private registration `ticket`. 1 submitted, 0
refused. -/
@[extern "np_uv_ctx_shutdown_t"] private opaque npUvCtxShutdownT (ctx : UInt64) (id : UInt32)
  (ticket : UInt64) : IO UInt32

/-- Close connection `idx`'s handle in `ctx`. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_close"] opaque npUvCtxClose (ctx : UInt64) (idx : UInt32) : IO UInt32

/-- Close connection `id`'s handle in `ctx`, owned by the private registration `ticket` (0 for a close nobody
awaits). 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_close_t"] private opaque npUvCtxCloseT (ctx : UInt64) (id : UInt32)
  (ticket : UInt64) : IO UInt32

/-- Create one local `AF_UNIX`/`SOCK_STREAM` socket pair. The two host-order descriptors are returned unadopted:
each end is opened on the loop selected for it by `npUvCtxPipeOpen`. An empty array reports a refused
`socketpair`. Private: `LeanIn.Net.Pipe.pair` is its only caller. -/
@[extern "np_uv_pipe_pair"] private opaque npUvPipePair : IO (Array UInt32)

/-- Close a pipe-pair descriptor that will not be adopted. A failed close raises the native close failure rather
than reporting success. Private: `Io.adoptPipe`'s pre-submission refusal and `LeanIn.Net.Pipe.End.dispose` are
its callers. -/
@[extern "np_uv_pipe_fd_close"] private opaque npUvPipeCloseFd (fd : UInt32) : IO Unit

/-- Adopt pipe-pair descriptor `fd` into `ctx`'s loop as a connection slot, reported under `token` and owned by
the private registration `ticket`. 1 queued, 0 refused. The shim owns `fd` in every case: a queued record's
descriptor is closed by the loop that drains it, and a refused call closes it here -- raising that close's
failure instead of returning 0 when the release itself fails. Private: `Io.adoptPipe` is its only caller. -/
@[extern "np_uv_ctx_pipe_open"] private opaque npUvCtxPipeOpen (ctx : UInt64) (fd : UInt32) (token : UInt32)
  (ticket : UInt64) : IO UInt32

/-- Move fresh connection `id` of `ctx` to the context `target`. `ticket` names the source-side registration
whose refusal event this loop emits; `ticket2` names the target-side registration the adoption acknowledges;
`ticket3` is the source-finish registration the committed move is keyed by. 1 queued, 0 refused, and 2 when the
fixed move-record table is exhausted (nothing is reserved or queued then, so the caller must report the distinct
exhaustion failure). The export only enqueues: the source loop's owner applies the move, so a caller does not
touch connection state or the handle. -/
@[extern "np_uv_ctx_rehome"] private opaque npUvCtxRehome (ctx : UInt64) (id : UInt32) (target : UInt64)
    (ticket ticket2 ticket3 : UInt64) : IO UInt32

/-- Ask whether a move can still be rolled back, and roll it back when it can, by the tickets it was admitted
with. The answer is decided under the same source `sub_lock` that admits the target's commit and is carried by
the move's durable record, so it is exact across the source handle's close, the slot's reuse and the source
context's removal: `2` means the commit is already admitted and the move is irreversible (the adopted target and
the old handle's closing stay with completion); `1` means no commit was admitted and the in-flight mark plus the
reserved commit slot are cleared here, so the original connection is usable and a queued-but-unapplied move
duplicates nothing; `0` means the move is genuinely absent (never admitted, or already retired by its terminal
handoff). `terminal` retires a pending record on the rollback and a committed record at the delivery/refusal
handoff; a teardown query passes `0`, so a committed move's record survives for the result that still owns it. -/
@[extern "np_uv_ctx_rehome_release"] private opaque npUvCtxRehomeRelease (ctx : UInt64) (sourceTicket : UInt64)
    (terminal : UInt32) : IO UInt32

/-- Queue a child spawn on `ctx`'s loop. `file` is the executable, `args` the arguments after the program name,
`cwd` the working directory, or the empty string to inherit, and `env` the `KEY=VALUE` entries of a
replacement environment when `hasEnv` is 1 (an empty array is the empty environment) or the inherited one when it
is 0. `stdinFd`/`stdoutFd`/`stderrFd` carry the caller-owned descriptor for that standard channel, or the none
sentinel `0xFFFFFFFF` for the shim pipe; an inherited slot creates no shim connection and its result identity is
0. The loop's own thread performs `uv_spawn`; the outcome is carried by `token` in the shim's result slot and
announced as a spawn event. 1 queued, 0 refused. Private: `LeanIn.Net.Process.spawn` is its only caller. -/
@[extern "np_uv_ctx_process_spawn_t"] private opaque npUvCtxProcessSpawnT (ctx : UInt64) (file : @& String)
  (args : @& Array String) (cwd : @& String) (env : @& Array String)
  (stdinFd stdoutFd stderrFd : UInt32) (hasEnv : UInt32) (token : UInt32)
  (ticket : UInt64) : IO UInt32

/-- One spawn submission's result by token as the private seven-word ABI: the spawn status, process identity,
pid, stdin, stdout and stderr connection identities, and the direct post-fork cleanup kill status; or the empty
array when no result is reserved for that token. An inherited standard channel reports connection identity 0.
The take clears the slot. -/
@[extern "np_uv_ctx_process_result"] private opaque npUvCtxProcessResult (ctx : UInt64) (token : UInt32) :
  IO (Array UInt32)

/-- Signal the child process with identity `id` on `ctx`'s loop. 1 queued, 0 refused. The loop's own thread
touches the process handle and refuses an exited or closing child rather than signalling a reused pid. -/
@[extern "np_uv_ctx_process_kill_t"] private opaque npUvCtxProcessKillT (ctx : UInt64) (id : UInt32)
  (signal : UInt32) (ticket : UInt64) : IO UInt32

/-- Submit an outbound IPv4 connect on `ctx`. 1 accepted, 0 refused. -/
@[extern "np_uv_ctx_connect"] opaque npUvCtxConnect (ctx : UInt64)
  (addr port token timeout : UInt32) : IO UInt32

/-- Submit an outbound IPv4 connect on `ctx`, owned by the private registration `ticket`. 1 accepted, 0 refused. -/
@[extern "np_uv_ctx_connect_t"] private opaque npUvCtxConnectT (ctx : UInt64)
  (addr port token timeout : UInt32) (ticket : UInt64) : IO UInt32

/-- Submit an outbound IPv6 connect on `ctx`. 1 accepted, 0 refused. -/
@[extern "np_uv_ctx_connect6"] opaque npUvCtxConnect6 (ctx : UInt64)
  (addr : @& ByteArray) (port token timeout : UInt32) : IO UInt32

/-- Submit an outbound IPv6 connect on `ctx`, owned by the private registration `ticket`. 1 accepted, 0 refused. -/
@[extern "np_uv_ctx_connect6_t"] private opaque npUvCtxConnect6T (ctx : UInt64)
  (addr : @& ByteArray) (port token timeout : UInt32) (ticket : UInt64) : IO UInt32

/-- Submit a name resolution on `ctx`. 1 queued, 0 refused. -/
@[extern "np_uv_ctx_resolve"] opaque npUvCtxResolve (ctx : UInt64) (host : @& String)
  (token : UInt32) : IO UInt32

/-- Submit a name resolution on `ctx`, owned by the private registration `ticket`. 1 queued, 0 refused. -/
@[extern "np_uv_ctx_resolve_t"] private opaque npUvCtxResolveT (ctx : UInt64) (host : @& String)
  (token : UInt32) (ticket : UInt64) : IO UInt32

/-- The `count * 17` bytes of one resolution completed on `ctx`, releasing its slot. -/
@[extern "np_uv_ctx_resolved"] opaque npUvCtxResolved (ctx : UInt64) (token : UInt32) : IO ByteArray

/-- Withdraw a resolution submitted on `ctx`; the statuses are the legacy binding's. -/
@[extern "np_uv_ctx_resolve_cancel"] opaque npUvCtxResolveCancel (ctx : UInt64) (token : UInt32) : IO UInt32

/-- Resolutions `ctx` currently holds. -/
@[extern "np_uv_ctx_resolve_live"] opaque npUvCtxResolveLive (ctx : UInt64) : IO UInt32

/-- Combined per-poll status of `ctx`, read under one context admission: the low 32 bits are the live
resolution count `np_uv_ctx_resolve_live` reports, bit 32 says a ticketed raw registration is outstanding, and
bit 33 says a legacy raw registration is outstanding. -/
@[extern "np_uv_ctx_poll_status"] private opaque npUvCtxPollStatus (ctx : UInt64) : IO UInt64

/-- Resolutions `ctx` has started since it was created. -/
@[extern "np_uv_ctx_resolve_started"] opaque npUvCtxResolveStarted (ctx : UInt64) : IO UInt32

/-- Callbacks `ctx` ran after their cancellation was requested. -/
@[extern "np_uv_ctx_resolve_late"] opaque npUvCtxResolveLate (ctx : UInt64) : IO UInt32

/-- Apply `ctx`'s queued submissions and run one iteration, parking at most `timeoutMs`; 0 arms no timer. A
nonzero context's wrong-owner call raises the owner-affinity `IO.Error` before touching loop state. -/
@[extern "np_uv_ctx_run_once_timeout"] opaque npUvCtxRunOnceTimeout (ctx : UInt64)
  (timeoutMs : UInt32) : IO UInt32

/-- Drain `ctx`'s submissions and run one non-blocking poll. A nonzero context's wrong-owner call raises the
owner-affinity `IO.Error`; a successful drained owner run still reports `0`. -/
@[extern "np_uv_ctx_run_nowait"] opaque npUvCtxRunNowait (ctx : UInt64) : IO UInt32

/-- End the poll `ctx` is parked in so it re-reads its wheel. -/
@[extern "np_uv_ctx_wheel_wake"] opaque npUvCtxWheelWake (ctx : UInt64) : BaseIO Unit

/-- Watch a signal on `ctx`. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_signal_watch"] opaque npUvCtxSignalWatch (ctx : UInt64)
  (signum repeating : UInt32) : IO UInt32

/-- Drain `ctx`'s event queue: `(kind, conn, arg)` triples, flat in one array. This is the public three-field
shape; the runtime's own driver uses the private ticketed drain below. -/
@[extern "np_uv_ctx_events"] opaque npUvCtxEvents (ctx : UInt64) : IO (Array UInt32)

/-- Drain `ctx`'s event queue as five fields per record: the established `(kind, conn, arg)` prefix followed by
a fifth 64-bit word, low then high: the private registration ticket, or the child's exit status on a
process-exit record. Records from a previous loop epoch are dropped by the shim before they reach this array. -/
@[extern "np_uv_ctx_events_ticketed"] private opaque npUvCtxEventsTicketed (ctx : UInt64) :
  IO (Array UInt32)

/-- The bytes accumulated on connection `idx` of `ctx`, clearing them. -/
@[extern "np_uv_ctx_take"] opaque npUvCtxTake (ctx : UInt64) (idx : UInt32) (n : UInt64) : IO ByteArray

/-- The bytes accumulated on connection `id` of `ctx`, clearing them only when the read registration `ticket`
and the connection identity match the completion being consumed. -/
@[extern "np_uv_ctx_take_t"] private opaque npUvCtxTakeT (ctx : UInt64) (id : UInt32) (n : UInt64)
  (ticket : UInt64) : IO ByteArray

/-- Ask `ctx`'s loop to stop and drain. Callable from any thread. -/
@[extern "np_uv_ctx_stop"] opaque npUvCtxStop (ctx : UInt64) : IO Unit

/-- The peer's address family for connection `idx` of `ctx`: 4 or 6, or 0 when unavailable. -/
@[extern "np_uv_ctx_peer_family"] opaque npUvCtxPeerFamily (ctx : UInt64) (idx : UInt32) : IO UInt32

/-- The peer's IPv4 address for connection `idx` of `ctx`, packed into the low 32 bits. -/
@[extern "np_uv_ctx_peer_ipv4"] opaque npUvCtxPeerIpv4 (ctx : UInt64) (idx : UInt32) : IO UInt32

/-- The peer's sixteen IPv6 address bytes for connection `idx` of `ctx`, or an empty array when the peer is
not IPv6. -/
@[extern "np_uv_ctx_peer_ipv6"] opaque npUvCtxPeerIpv6 (ctx : UInt64) (idx : UInt32) : IO ByteArray

/-- The peer's port for connection `idx` of `ctx`, for either address family. -/
@[extern "np_uv_ctx_peer_port"] opaque npUvCtxPeerPort (ctx : UInt64) (idx : UInt32) : IO UInt32

/-- The peer's packed socket address for the connection whose full identity is `id` on `ctx`, or an empty array
when the shim holds no matching captured snapshot. -/
@[extern "np_uv_ctx_peer_snapshot"] private opaque npUvCtxPeerSnapshot (ctx : UInt64) (id : UInt32) : IO ByteArray

/-- The shim's encoded peer-credential record for the connection whose full identity is `id` on `ctx`: captured
once on the owning loop thread when the connection was established. The record is decoded strictly in this file;
a retained identity whose slot was released or reused answers unavailable rather than a successor's identity. -/
@[extern "np_uv_ctx_peer_credentials"]
private opaque npUvCtxPeerCredentials (ctx : UInt64) (id : UInt32) : IO ByteArray

/-- The shim's opaque identity of the context whose connection table actually holds the live slot with public
identity `id`, or 0 when no live slot carries it. -/
@[extern "np_uv_conn_context_owner"] private opaque npUvConnContextOwner (id : UInt32) : IO UInt64

/-- Which operation parked on the loop. Used to match an event to the operation that asked for it: one
connection's read completion must never resolve that connection's write. -/
inductive Op where
  | accept
  | connect
  | read
  | write
  | shutdown
  | close
  | resolve
  /-- A pipe-pair end being adopted onto the loop; `Parked.conn` carries the adoption token. -/
  | adopt
  /-- A connection move: parked on both the source loop (for a refusal before the target adopts) and the
  target loop (for the adoption acknowledgement). It never reaches the raw completion registry. -/
  | rehome
  /-- A move's source-finish registration: the source loop answers it only after it applied the commit and
  closed the old descriptor. Distinct from `rehome` so a teardown can refuse the finish while leaving a
  commit-owned source refusal to the target's adoption acknowledgement. -/
  | rehomeFinish
  /-- A spawn submission's result is being read; `Parked.conn` carries the spawn token. -/
  | spawn
  /-- A child's exit is being awaited; `Parked.conn` carries the process identity. -/
  | process
  /-- A kill submission is being acknowledged; `Parked.conn` carries the process identity. -/
  | kill
  /-- A datagram bind submission is being completed; `Parked.conn` carries the bind token. -/
  | udpBind
  /-- A datagram send submission is being completed; `Parked.conn` carries the datagram handle id. -/
  | udpSend
  /-- A datagram receive submission is being completed; `Parked.conn` carries the datagram handle id. -/
  | udpRecv
  /-- A datagram close submission is being acknowledged; `Parked.conn` carries the datagram handle id. -/
  | udpClose
  /-- A descriptor source is being registered; `Parked.conn` carries the open token. -/
  | ioOpen
  /-- A descriptor source readiness wait is outstanding; `Parked.conn` carries the source id. -/
  | ioWait
  /-- A descriptor source read is outstanding; `Parked.conn` carries the source id. -/
  | ioRead
  /-- A descriptor source write is outstanding; `Parked.conn` carries the source id. -/
  | ioWrite
  /-- A descriptor source close is being acknowledged; `Parked.conn` carries the source id. -/
  | ioClose
  deriving DecidableEq, BEq, Hashable

/-- **How a child process ended.** A normal exit and a signal termination are distinct variants so a caller
never has to read one result as the other: `exited` carries the child's own exit status, `signalled` the signal
number that terminated it. -/
inductive ProcessTermination where
  /-- The child exited normally with `status`. -/
  | exited (status : UInt32)
  /-- The child terminated because `signal` was delivered. -/
  | signalled (signal : UInt32)

/-- **Why no public `Process` handle was produced.** `spawnFailed` is a `uv_spawn` error: the status is
libuv's (negative), and `name` is the executable the caller requested. `refused` is a local refusal decided
before any native submission, so no child exists. A rare post-fork failure can leave a child that the runtime
attempts to `SIGKILL` and tracks cleanup-only until reaped; neither variant is a termination result. -/
inductive ProcessSpawnError where
  /-- The native launch produced no handle; the status is libuv's and `name` is the requested executable; a partial child is internally cleanup-tracked. -/
  | spawnFailed (status : Int) (name : String)
  /-- The launch was refused locally, before any child could exist. -/
  | refused (message : String)

/-- What the loop delivers to a parked operation. -/
inductive Result where
  /-- A connection libuv accepted, by its generation-bearing public id. -/
  | accepted (id : UInt32)
  /-- A read's outcome: the bytes it returned, or `none` for end of stream. A *failed* read is delivered as an
  `IO.Error` instead, because a broken socket is not a value this layer has an encoding for. -/
  | read (data : Option ByteArray)
  /-- A write or a shutdown completed. -/
  | done
  /-- A connect failed at the libuv layer; the shim carries the negated status, so the caller classifies the
  cause rather than parsing a message. -/
  | connectFailure (status : Int)
  /-- A name resolution completed. The addresses carry port `0`; `resolveHost` supplies the caller's port. -/
  | resolved (addrs : Array Std.Net.SocketAddress)
  /-- A name resolution failed at the resolver layer; the status is libuv's, so the caller classifies the
  cause rather than parsing a message. -/
  | resolveFailure (status : Int)
  /-- The stall bound expired before the read completed. Delivered by the driver's sweep as *data*, so the
  stall slot need not publish the read's continuation into a global table. -/
  | timedOut
  /-- A child was started: its process identity, its pid, and the connection identities of its stdin, stdout
  and stderr parent ends; `0` for a caller-owned inherited channel with no shim connection. -/
  | spawned (id pid stdinId stdoutId stderrId : UInt32)
  /-- The shim refused to start the child. The status is libuv's (negative); the requested executable's name is
  supplied by the submission, because it is the caller's input rather than a native result. A spawn failure is
  never a termination result: no child exists to have exited or been signalled. -/
  | spawnFailed (status : Int)
  /-- A datagram arrived: the payload bytes bounded by the requested `maxSize`, the sender's source address,
  the sender's actual datagram size, and whether bytes were dropped. -/
  | datagram (payload : ByteArray) (source : Std.Net.SocketAddress) (datagramSize : Nat) (truncated : Bool)
  /-- The open socket's armed receive was settled as `none` by a close. -/
  | recvClosed
  /-- A datagram operation failed at the libuv or shim layer; the status is the native negated error code. -/
  | udpFailure (status : Int)
  /-- A descriptor source was registered: its generation-bearing public id. -/
  | sourceOpened (id : UInt32)
  /-- A one-shot readiness wait completed with the observed flags. -/
  | sourceReady (ready : Io.IoReady)
  /-- A one-shot read returned bytes, or `none` at end of stream. -/
  | sourceRead (data : Option ByteArray)
  /-- A one-shot write was accepted with the reported count. -/
  | sourceWrote (count : Nat)
  /-- A descriptor source close was acknowledged. -/
  | sourceClosed

/-- Take every ticketed raw registration a context still holds, so teardown can settle the operations behind
them; the legacy key-only registry is separate. -/
@[extern "np_ctx_raw_take_all"] private opaque npRawCtxTakeAll (ctx : UInt64) :
  IO (Array (Except IO.Error Result → IO Unit))

/-- Record one teardown step's failure without letting it skip the steps after it. Failures stay in the order
they occurred, so the first one is the one reported. -/
private def recordTeardownFailure (failures : IO.Ref (List IO.Error)) (step : IO Unit) : IO Unit := do
  try
    step
  catch e =>
    let seen ← failures.get
    failures.set (seen ++ [e])

/-- Report what a teardown's steps recorded: the first failure unchanged when it was the only one, and
otherwise one message that carries it and the later ones. -/
private def throwTeardownFailures (what : String) (failures : IO.Ref (List IO.Error)) : IO Unit := do
  match ← failures.get with
  | [] => pure ()
  | [e] => throw e
  | e :: rest =>
      throw (.userError
        s!"{what}: {e}; later teardown steps also failed: {String.intercalate "; " (rest.map toString)}")

/-- Take every raw registration a context still holds and settle it as a failed operation. Teardown uses this so
a raw continuation — and any `Task.Join` behind it — is refused rather than stranded when the registry is
discarded. Every settlement is attempted even if an earlier one throws; the first failure is raised once all
settlements have been tried. -/
private def drainRawOn (ctx : UInt64) : IO Unit := do
  let failures ← IO.mkRef ([] : List IO.Error)
  for resume in ← npRawCtxTakeAll ctx do
    recordTeardownFailure failures
      (resume (.error (.userError "Io: the loop was stopped while a raw operation was outstanding")))
  throwTeardownFailures "Io: raw drain" failures

/-! ### Direct single-owner slot table

The native owner-only table used by a direct-view `Conn`: high-bit stamps are minted per loop, slots are keyed
by `(connection, direction)` (0 read, 1 write), and no lock or raw-registry registration is taken for an owner
operation. The exports are private: only this module's raw leaves and dispatch use them. -/

/-- High bit of a direct stamp; general registration tickets stay in the low half. -/
private def directStampMask : UInt64 := 0x8000000000000000

/-- The direct deadline sentinel: an unbounded direct read. -/
private def directNoDeadline : UInt64 := 0xFFFFFFFFFFFFFFFF

/-- Whether `ticket` belongs to the direct stamp namespace. -/
private def isDirectTicket (ticket : UInt64) : Bool := (ticket &&& directStampMask) != 0

/-- Direction keys of the native direct slot table: 0 for read, 1 for write. -/
private def directOpRead : UInt32 := 0
private def directOpWrite : UInt32 := 1

@[extern "np_ctx_direct_stamp"] private opaque npCtxDirectStamp (ctx : UInt64) : IO UInt64

@[extern "np_ctx_direct_register"] private opaque npCtxDirectRegister (ctx : UInt64) (id : UInt32)
  (op : UInt32) (stamp : UInt64) (deadline : UInt64) (k : Except IO.Error Result → IO Unit) : IO UInt32

@[extern "np_ctx_direct_take"] private opaque npCtxDirectTake (ctx : UInt64) (id : UInt32) (op : UInt32)
  (stamp : UInt64) : IO (Option (Except IO.Error Result → IO Unit))

@[extern "np_ctx_direct_clear"] private opaque npCtxDirectClear (ctx : UInt64) (id : UInt32) (op : UInt32)
  (stamp : UInt64) : IO Bool

@[extern "np_ctx_direct_take_all"] private opaque npCtxDirectTakeAll (ctx : UInt64) :
  IO (Array (Except IO.Error Result → IO Unit))

@[extern "np_ctx_direct_live"] private opaque npCtxDirectLive (ctx : UInt64) : IO Bool

@[extern "np_ctx_direct_next_deadline"] private opaque npCtxDirectNextDeadline (ctx : UInt64) : IO UInt64

@[extern "np_ctx_direct_sweep"] private opaque npCtxDirectSweep (ctx : UInt64) (now : UInt64) :
  IO (Array (Except IO.Error Result → IO Unit))

@[extern "np_ctx_direct_counts"] private opaque npCtxDirectCounts (ctx : UInt64) : IO ByteArray

@[extern "np_ctx_direct_note_fallback"] private opaque npCtxDirectNoteFallback (ctx : UInt64) : IO Unit

/-- **One combined direct poll result**: the due callbacks removed by the sweep as an optional array (absent
without allocation on a quiet poll), the earliest remaining deadline and whether any direct slot is live. -/
private structure DirectPoll where
  due : Option (Array (Except IO.Error Result → IO Unit))
  nextDeadline : UInt64
  live : Bool

/-- Combined direct read: mint stamp, register the read slot and submit the native read under one context
admission. Status 1 admitted; 0 occupied (fallback); 2 registration refused; 3 submission refused. The native
side owns the callback on every path. -/
@[extern "np_ctx_owner_read"] private opaque npCtxOwnerRead (ctx : UInt64) (id : UInt32)
  (size : UInt64) (ticket : UInt64) (k : Except IO.Error Result → IO Unit) : IO UInt32

@[extern "np_ctx_owner_read_take"] private opaque npCtxOwnerReadTake (ctx : UInt64) (id : UInt32)
  (ticket : UInt64) : IO (Option (Except IO.Error Result → IO Unit))

@[extern "np_ctx_direct_read"] private opaque npCtxDirectRead (ctx : UInt64) (id : UInt32)
  (size : UInt64) (deadline : UInt64) (k : Except IO.Error Result → IO Unit) : IO UInt32

/-- Combined direct write for one buffer under one context admission; same status contract as
`npCtxDirectRead`. -/
@[extern "np_ctx_direct_write"] private opaque npCtxDirectWrite (ctx : UInt64) (id : UInt32)
  (bytes : @& ByteArray) (k : Except IO.Error Result → IO Unit) : IO UInt32

/-- Combined direct vectored write under one context admission; same status contract as
`npCtxDirectRead`. -/
@[extern "np_ctx_direct_writev"] private opaque npCtxDirectWritev (ctx : UInt64) (id : UInt32)
  (chunks : @& Array ByteArray) (k : Except IO.Error Result → IO Unit) : IO UInt32

/-- Combined direct poll under one context admission: `none` without allocation when the context has no live
direct slot; otherwise sweep due direct read deadlines and report due callbacks, earliest remaining deadline and
direct liveness. -/
@[extern "np_ctx_direct_poll"] private opaque npCtxDirectPoll (ctx : UInt64) (now : UInt64) :
  IO (Option DirectPoll)

/-- Take every direct callback a context still holds and settle it with the same teardown error the raw
registry's drain uses, so a pending direct read or write settles instead of stranding. Teardown only. Every
settlement is attempted even if an earlier one throws; the first failure is raised once all are tried. -/
private def drainDirectOn (ctx : UInt64) : IO Unit := do
  let failures ← IO.mkRef ([] : List IO.Error)
  for resume in ← npCtxDirectTakeAll ctx do
    recordTeardownFailure failures
      (resume (.error (.userError "Io: the loop was stopped while a raw operation was outstanding")))
  throwTeardownFailures "Io: direct drain" failures

/-- One operation parked for the loop to complete: the connection it is on, what it is, the private
registration ticket that owns it, the cell its result lands in, and the route the loop thread delivers on —
the submitting step's own shared route. A completion claims an entry only when its ticket is exactly this one. -/
private structure Parked where
  conn : UInt32
  op   : Op
  ticket : UInt64
  cell : Task.Join (Except IO.Error Result)
  push : Task.Item → BaseIO Unit
  /-- The computation that parked this operation, when it is attributable. `Runtime.Leaf.cancel` withdraws the
  registrations of the computation it cancels, so a resolution it abandoned cannot leave a cell for a later
  completion to resolve. Operations whose owner is not recorded carry `none`. -/
  owner : Option Task.Cancel := none
  /-- Publish the cell inside the delivery item, on the carrier that fires it, instead of on the thread the
  completion arrives on. Set for an owner-keyed route, whose commit is the settlement's arbitration. -/
  deferred : Bool := false
  /-- The route a deferred resolution item hands the cell's waiters to. For an ordinary connection, or a
  pinned connection whose `ConnImpl.awaitedRoute` falls back to the firing worker's route table, it is that
  worker's own queue at the index the owner's carrier fires it with; on a gated pinned connection (born
  pinned, non-default context, published route capability, and absent or same-lane owner-stop) it is the
  connection route's owner-pinned push, which ignores the index. Unused by an ordinary (non-deferred)
  entry. -/
  route : Nat → Task.Item → BaseIO Unit
  /-- Whether this parked operation arrived through a route that pins its completion to the owning carrier
  loop's own thread. Set for a parked accept from a group listener (`.reuseport`/`.handoff`), whose abort
  would push through the owner-only pinned verb; `Runtime.Io.stop` refuses that abort while the owning
  executor has not begun stopping. -/
  pinnedRoute : Bool := false

/-- One waiter for a child process's termination: the registering computation's context, the route its
completion delivers through, and the continuation to run with the terminal result. On an unpinned child the
route is the registering step's own shared route, so a cross-executor wait resumes on the waiting computation's
executor rather than on the loop's or the spawner's; on a born-pinned child it is the owner lane's pinned route
recorded at launch, so the wake lands on the owner lane and wheel-wakes the child's native context. -/
private structure ProcessWaiter where
  ctx  : Task.Ctx
  push : Task.Item → BaseIO Unit
  run  : Except IO.Error ProcessTermination → Task.Ctx → IO Unit

/-- The waiters registered for one child's termination and the retained terminal result once its exit arrives.
-/
private structure ProcessWaitState where
  waiters : List ProcessWaiter := []
  terminal : Option (Except IO.Error ProcessTermination) := none

/-- The one-lock termination state for a child process. One lock makes registration against exit a single
critical section, so a waiter that registers before the exit is in the drained list and one that registers
after it observes the retained result. -/
private structure ProcessWaits where
  state : Std.Mutex ProcessWaitState
  /-- A born-pinned process's termination wake route: the owner lane's admission-reporting pinned push,
  captured when the child was launched. `none` for an unpinned launch, whose waiters keep the registering
  step's shared route. -/
  ownerWake : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none

private def ProcessWaits.new : IO ProcessWaits := do
  pure { state := ← Std.Mutex.new ({} : ProcessWaitState) }

private def ProcessWaits.newPinned (wake : Task.Item → BaseIO Sched.Executor.PinnedAdmission) :
    IO ProcessWaits := do
  pure { state := ← Std.Mutex.new ({} : ProcessWaitState), ownerWake := some wake }

/-- **Register a waiter or deliver the retained result.** The terminal check and the registration are one
critical section, so an exit cannot land between them and strand the waiter. When the result is already
retained, the continuation runs now on the registering step, as an already-resolved `Join` cell does.

A born-pinned process (its handle carries the owner record) delivers its waiter through the owner lane's
admission-reporting pinned push recorded at launch, wheel-waking the child's native context after an accepted
enqueue exactly as a pinned connection delivery does. A refused admission falls back to the registering step's
own shared route, so the item is enqueued exactly once — on the owner lane when admitted, on the shared route
otherwise, never neither; the termination state has already drained the waiter, so dropping it would lose the
wake permanently. An unpinned process keeps the registering step's shared route unchanged. -/
private def ProcessWaits.register (waits : ProcessWaits) (loopCtx : UInt64)
    (owner : Option (Sched.Executor.OwnerToken × Nat)) (ctx : Task.Ctx)
    (run : Except IO.Error ProcessTermination → Task.Ctx → IO Unit) : IO Unit := do
  let push : Task.Item → BaseIO Unit :=
    match owner, waits.ownerWake with
    | some _, some wake =>
        fun it => do
          match ← wake it with
          | .accepted =>
              if loopCtx != 0 then npUvCtxWheelWake loopCtx
          | .refused =>
              -- The waiter has already been removed from the termination state, so it must be enqueued on
              -- one route: fall back to the registering step's shared route when the lane refuses admission.
              ctx.resumeShared it
    | _, _ => ctx.resumeShared
  let now? ← waits.state.atomically do
    let s ← get
    match s.terminal with
    | some v => pure (some v)
    | none =>
        set { s with waiters := { ctx := ctx, push := push, run := run } :: s.waiters }
        pure none
  match now? with
  | some v => run v ctx
  | none => pure ()

/-- **Retain the terminal result and settle every registered waiter on its own route.** Waiters leave the list
under the lock and are delivered outside it, each through the route it registered with, so one waiter's
scheduling never runs under the state lock and a later wait observes the retained result. -/
private def ProcessWaits.settle (waits : ProcessWaits)
    (value : Except IO.Error ProcessTermination) : IO Unit := do
  let ws ← waits.state.atomically do
    let s ← get
    match s.terminal with
    | some _ => pure []
    | none =>
        set { s with waiters := [], terminal := some value }
        pure s.waiters
  for w in ws do
    w.push (Task.Item.ofDeferred w.ctx (fun ctx => w.run value ctx))

/-- **A spawn submission whose result has not been read yet.** Its owner-keyed `.spawn` entry, this pending
record and the native submission are registered in one table critical section; this record carries the
termination state the submission created. The loop thread takes it by token when the spawn event arrives and
moves that state into the live-process entry below, so a child that exits immediately cannot outrun the launch's
own result. -/
private structure PendingSpawn where
  token : UInt32
  waits : ProcessWaits
  /-- Retire the owner-stop settlement registration made for a pinned launch, once the loop has read the
  spawn result. A normal completion's commit has already retired it, and a cancelled launch that withdrew its
  parked entry retires it here; `none` for an unpinned launch. -/
  retire : Option (IO Unit) := none

/-- The runtime's ownership of a live child process. A native-success launch becomes `awaitingDelivery` after
the spawn result is read and only becomes `callerOwned` when its continuation atomically claims and delivers the
`Process` handle under the table lock; cancellation before that point, a failed post-fork launch and a
construction failure all place the child in `cleanupOnly`, where the runtime owns its bounded `SIGKILL`
cleanup until libuv reaps it. The `.callerOwned` flip is committed by the delivery claim's completed-settlement
reservation, so a claim that loses its reservation revokes back to `.cleanupOnly`. -/
private inductive ProcessOwnership where
  | awaitingDelivery (owner : Task.Cancel)
  | callerOwned
  | cleanupOnly

/-- The result of one cleanup `SIGKILL` attempt that did not report success. -/
private inductive CleanupKillFailure where
  /-- The loop refused to queue the cleanup kill submission. -/
  | queueRefused
  /-- `uv_process_kill` reported a libuv status; `name` is libuv's spelling of its magnitude. -/
  | native (status : Int) (name : String)

private def CleanupKillFailure.describe : CleanupKillFailure → String
  | .queueRefused => "the loop refused the cleanup kill submission"
  | .native status name => s!"{name} ({status})"

/-- The bounded number of cleanup kill attempts, including a direct post-fork `SIGKILL` attempt. -/
private def cleanupKillMaxAttempts : Nat := 3

/-- One cleanup-only child's retained attempt state. One kill may be in flight at a time; the last queue
refusal or native status is retained for the release refusal, and `retryWanted` records whether another attempt
is permitted after that failure. -/
private structure ProcessCleanup where
  attempts : Nat := 0
  inFlight : Bool := false
  failure : Option CleanupKillFailure := none
  retryWanted : Bool := false

/-- **A child process a loop still owns.** Its public identity, its pid, its ownership state and, while
cleanup-only, its retained cleanup attempt state. The entry lives in the loop's table from the spawn result
until the exit event (libuv has reaped the child by then), and it is what makes releasing a loop with a live
child a loud, retryable refusal instead of a teardown that would either strand the child or close a handle libuv
still needs. -/
private structure LiveProcess where
  id : UInt32
  pid : UInt32
  waits : ProcessWaits
  ownership : ProcessOwnership
  cleanup : ProcessCleanup := {}

private def LiveProcess.isCallerOwned (p : LiveProcess) : Bool :=
  match p.ownership with
  | .callerOwned => true
  | _ => false

private def LiveProcess.isAwaitingDelivery (p : LiveProcess) : Bool :=
  match p.ownership with
  | .awaitingDelivery _ => true
  | _ => false

private def LiveProcess.needsCleanupKill (p : LiveProcess) : Bool :=
  match p.ownership with
  | .cleanupOnly =>
      !p.cleanup.inFlight && p.cleanup.attempts < cleanupKillMaxAttempts &&
        (p.cleanup.attempts == 0 || p.cleanup.retryWanted)
  | _ => false

/-- The write-side shutdown state of one connection's lifecycle: no shutdown has been submitted, one shared
completion cell is pending or retained for its attempt generation, or a native shutdown failure is stored for
later callers. -/
private inductive ShutdownPhase where
  /-- No shutdown has been submitted yet; a caller may submit one. -/
  | open
  /-- A shutdown submission is in flight, or already completed and retained on its shared cell; `gen` is the
  attempt generation whose completion or refusal may change this phase. -/
  | inFlight (gen : Nat) (cell : Task.Join (Except IO.Error Result))
  /-- A shutdown failed natively; later callers report the stored failure. -/
  | failed (error : IO.Error)

/-- One connection's lifecycle state, shared by every view of that connection. -/
private structure ConnLifeState where
  /-- A close submission has been accepted for this connection. -/
  closed : Bool := false
  /-- The write-side shutdown phase. -/
  shutdown : ShutdownPhase := .open
  /-- The last shutdown attempt generation; monotone so a stale waiter cannot match a later attempt. -/
  shutdownGen : Nat := 0

/-- **The per-connection lifecycle cell.** A connection allocates one in `connOf`; a rehomed connection and
every view of the same connection share it, so all of them observe the same closed bit and the same retained
shutdown outcome. -/
private structure ConnLife where
  state : Std.Mutex ConnLifeState

/-- The loop's table: the operations parked for it, and the connections it accepted with no accept parked to
receive them. One lock, because the loop thread and the carriers both touch it — and the `stopped` flag lives
here rather than in a second `IO.Ref` so that the check a registration makes and the sweep a stop makes cannot
happen under two different locks. -/
private structure Table where
  parked  : List Parked := []
  arrived : List UInt32 := []
  stopped : Bool := false
  /-- No new accept may park on this loop's listener. Distinct from `stopped`, which retires every
  operation on the loop: a group closes its acceptors while the connections they already accepted keep
  using the same table. -/
  acceptStopped : Bool := false
  /-- A non-exclusive group listener (`.reuseport` or `.handoff`) is bound on this table. The listener
  pins its accepted connections' completions to the owning carrier loop's thread, so `Runtime.Io.stop`
  refuses to stop this table while the owning executor has not begun stopping. -/
  pinnedListener : Bool := false
  /-- An operational accept failure that arrived with no accept parked to fail. It is held here until the
  next accept claims it, so a failure is never dropped just because the acceptor was between calls. A
  deliberate stop is not retained: `acceptStopped` is a shutdown, not a failure. -/
  acceptError : Option IO.Error := none
  /-- Child processes this loop started and has not yet seen exit for, in awaiting-delivery, caller-owned or
  cleanup-only state. Loop release refuses while this is non-empty: a caller-owned child keeps its kill and wait
  routes until it is reaped, while an awaiting-delivery or cleanup-only child is refused until its completion or
  reap. -/
  liveProcs : List LiveProcess := []
  /-- Spawn submissions whose result has not arrived yet. Release refuses while one is in flight for the same
  reason it refuses a live child: the submission may already have started a child on the loop thread. -/
  pendingSpawns : List PendingSpawn := []
  /-- Lifecycle cells of the connections registered on this loop, keyed by full connection id. A completion's
  cleanup close marks the connection closed through this table, and a rehome moves its entry to the target. -/
  connLives : List (UInt32 × ConnLife) := []

/-- **A loop table and the lock-free activity mirror over it.** The authoritative table stays under its mutex;
the mirror word is rewritten from the authoritative state at the end of every locked transaction. Bit 0 says
the table holds a parked operation, a live process or a pending spawn; bit 1 says a live process still needs a
cleanup kill; bit 2 says a read entry is parked; bit 3 says a write or shutdown entry is parked. A driver or a
completion handler tests the word with an acquire load to skip the table lock when the state it needs is absent;
any present bit takes the lock and reads the authoritative state, and a stale present bit only costs a scan. -/
private structure TableRef where
  lock : Std.Mutex Table
  activity : LeanIn.Runtime.AtomicUInt64

private def TableRef.new : IO TableRef := do
  let lock ← Std.Mutex.new ({} : Table)
  let activity ← LeanIn.Runtime.AtomicUInt64.new 0
  return ⟨lock, activity⟩

private def TableRef.atomically {β : Type} (t : TableRef) (k : Std.AtomicT Table IO β) : IO β :=
  t.lock.atomically fun ref => do
    let r ← try
      k ref
    finally
      let st ← ref.get
      let busy := !st.parked.isEmpty || !st.liveProcs.isEmpty || !st.pendingSpawns.isEmpty
      let cleanup := st.liveProcs.any (fun p => p.needsCleanupKill)
      let reads := st.parked.any (fun p => p.op == .read)
      let writes := st.parked.any (fun p => p.op == .write || p.op == .shutdown)
      let word : UInt64 := (if busy then (1 : UInt64) else 0) + (if cleanup then (2 : UInt64) else 0) +
        (if reads then (4 : UInt64) else 0) + (if writes then (8 : UInt64) else 0)
      LeanIn.Runtime.AtomicUInt64.storeRelease t.activity word
    pure r

private def TableRef.isBusy (t : TableRef) : BaseIO Bool := do
  pure (((← LeanIn.Runtime.AtomicUInt64.loadAcquire t.activity) &&& (1 : UInt64)) != 0)

private def TableRef.hasCleanupWork (t : TableRef) : BaseIO Bool := do
  pure (((← LeanIn.Runtime.AtomicUInt64.loadAcquire t.activity) &&& (2 : UInt64)) != 0)

private def TableRef.hasReadParked (t : TableRef) : BaseIO Bool := do
  pure (((← LeanIn.Runtime.AtomicUInt64.loadAcquire t.activity) &&& (4 : UInt64)) != 0)

private def TableRef.hasWriteOrShutdownParked (t : TableRef) : BaseIO Bool := do
  pure (((← LeanIn.Runtime.AtomicUInt64.loadAcquire t.activity) &&& (8 : UInt64)) != 0)

/-- The oldest entry matching `p`, and the table without it. -/
private def Table.takeWhere (t : Table) (p : Parked → Bool) : Option Parked × Table :=
  let rec go : List Parked → List Parked → Option Parked × List Parked
    | [], acc => (none, acc.reverse)
    | x :: xs, acc => if p x then (some x, acc.reverse ++ xs) else go xs (x :: acc)
  let (found, rest) := go t.parked []
  (found, { t with parked := rest })

/-- Every entry matching `p`, in table order, and the table without them. The scan is bounded by the list's
initial length, so it terminates after taking at most every parked entry. -/
private def Table.takeAllWhere (t : Table) (p : Parked → Bool) : List Parked × Table :=
  let rec go : Nat → Table → List Parked → List Parked × Table
    | 0, ts, acc => (acc, ts)
    | k + 1, ts, acc =>
        let (found, ts') := ts.takeWhere p
        match found with
        | none => (acc, ts')
        | some x => go k ts' (acc ++ [x])
  go t.parked.length t []

/-- Whether this table still owes a child process the loop's attention: a live child not yet reaped, or a spawn
submission whose result the loop has not delivered. A driver consults it so a loop with a child keeps being
driven even when no operation is parked on it, which is what delivers an exit to a `wait` that is awaiting the
child's termination cell. -/
private def Table.processLive (t : Table) : Bool :=
  !t.liveProcs.isEmpty || !t.pendingSpawns.isEmpty ||
    t.parked.any (fun p => p.op == .spawn)

/-- The retryable refusal a release with a live child reports, naming the actionable pid. A caller-owned child
keeps the kill-and-await wording; an awaiting-delivery child asks for its spawn completion; a cleanup-only entry
reports that its cleanup is in progress, asks for a retry after reap and includes any retained kill failure.
`none` when the loop owns no child and no spawn submission, so the release may proceed. -/
private def Table.liveChildRefusal (t : Table) : Option IO.Error :=
  match t.liveProcs.find? (fun p => p.isCallerOwned) with
  | some p =>
      some (.userError
        s!"Io: the loop still owns live child process {p.pid}; kill it and await its termination (reaping) before releasing the loop")
  | none =>
      match t.liveProcs.find? (fun p => p.isAwaitingDelivery) with
      | some p =>
          some (.userError
            s!"Io: child process {p.pid} has not been delivered to its spawn caller yet; await its spawn completion before releasing the loop")
      | none =>
          match t.liveProcs with
          | p :: _ =>
              let base :=
                s!"Io: child process cleanup for pid {p.pid} is in progress; retry after reap"
              let message :=
                match p.cleanup.failure with
                | some failure =>
                    s!"{base}; retained cleanup kill failure: {failure.describe} after {p.cleanup.attempts} of {cleanupKillMaxAttempts} attempts"
                | none => base
              some (.userError message)
          | [] =>
              if t.parked.any (fun p => p.op == .spawn) then
                some (.userError "Io: a child spawn is still in flight; await its completion before releasing the loop")
              else if !t.pendingSpawns.isEmpty then
                some (.userError "Io: a child spawn completion is pending; retry releasing the loop after it is processed")
              else none

/-- Refuse a stop or abort while the table it names still owns a pending spawn or a live child, or publish it
stopped when no child exists — both under the table's one lock, so a spawn submission admitted on that same
lock cannot land between the check and the stop. A refusal leaves the table unstopped and every other loop,
timer and native state untouched, so a caller-owned child can be killed and awaited on the same loop and the
stop or abort retried; a cleanup-only child has no public handle and is retried after its reap. -/
private def guardAndStopTable (table : TableRef) : IO Unit := do
  let refusal? ← table.atomically do
    let t ← get
    match t.liveChildRefusal with
    | some e => pure (some e)
    | none =>
        set { t with stopped := true }
        pure none
  if let some e := refusal? then throw e

/-- How a listener obtained its port: the ordinary exclusive bind, an independent SO_REUSEPORT bind, or
the single-acceptor fallback in which one loop accepts and dispatches each socket to a sibling loop. -/
inductive ListenerRoute where
  /-- The ordinary `Listener.bind`: one listener, no port sharing. -/
  | exclusive
  /-- A group member that bound the port itself with SO_REUSEPORT. -/
  | reuseport
  /-- A group member on a platform without TCP SO_REUSEPORT: one loop owns the plain listening socket and
  dispatches each accepted socket to a sibling loop by duplicating its POSIX descriptor, and that loop's
  owner opens it as its own connection. This is not a Windows fallback, since that descriptor handoff has
  no Windows form; Windows is unsupported (`scidonia/leanin#60`). -/
  | handoff
  deriving DecidableEq, Repr

/-- Whether this route pins an accepted connection's raw completions to the accepting loop's own thread. The
explicit group routes do — their loop owner is the connection's carrier — while an ordinary bind keeps the
shared delivery so a handler can be placed on another carrier. -/
private def ListenerRoute.pinsOwner : ListenerRoute → Bool
  | .exclusive => false
  | .reuseport => true
  | .handoff   => true

/-- A listener bound by the shim in this file: the address libuv bound it to, and the loop its connections
belong to. Private: the public `Listener` below is the only type a caller sees. -/
private structure ListenerImpl where
  /-- The address bound. -/
  addr : Std.Net.SocketAddress
  /-- The loop this listener's connections belong to. -/
  loop : TableRef
  /-- The native shim context the listener and its connections belong to: `0` is the default context, and any
  other value is the loop context a carrier owns. Every submit on this listener's connections names it, so a
  connection stays on the context that accepted it even when a handler runs on another worker. -/
  ctx : UInt64
  /-- How this listener obtained its port. Ordinary `bind` is `.exclusive`; only the explicit group route
  reaches `.reuseport` or `.handoff`. -/
  route : ListenerRoute
  /-- The carrier thread owning the loop that accepted on this listener, when that loop is a carrier's own
  context. A connection copies it from the listener that accepted it, so a body can report the loop a
  connection belongs to without consulting a process-global driver reading. -/
  loopId : Option Nat
  /-- The executor worker assigned to this listener by the group wrapper. It is listener metadata only; a
  connection's awaited-delivery origin is checked by comparing full `OwnerStop` capabilities, not this index.
  `0` for a listener with no carrier group bound. -/
  ownerWorker : Nat := 0

/-- **Where a connection's asynchronous completions go.** `Delivery` carries the owner-only and foreign-safe
pushes plus the route's stop capability when available. Raw completions state their origin at the call site.
For an awaited completion, the context's current firing identity is compared with the route's `stopCap` via
`Ctx.matchesCurrentOwnerStop`: only the same lane, on a thread the runtime registered as that lane, may use
`commitOwner`, while a known different lane, a thread the runtime did not register as that lane, or an absent
identity takes the foreign `commit`. On the ordinary exclusive path `Conn.serveBody` publishes the serving root's
shared route in both verbs, and a capability-less awaited completion follows its foreign push. No bare worker
index establishes owner identity; the runtime's registration for the calling thread is the only thread fact
consulted. -/
private structure Delivery where

  /-- The owner's pinned verb: the lane only. -/
  ownerPush   : Task.Item → BaseIO Unit
  /-- The foreign verb: the lane, the readiness bit and the broadcast. -/
  foreignPush : Task.Item → BaseIO Unit
  /-- The foreign verb in its reporting form, when the installing route can supply it. It is what tells a
  delivery that the owner's executor refused the enqueue: the item was not admitted, so the owning loop is not
  woken for it. `none` for a route whose producers carry only the outcome-discarding verb. -/
  admissionPush : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none
  /-- The owner-keyed close hook for a refused completion, in its reporting form. While the executor admits, the
  item is registered by the owner's identity and the stop section places it on that owner's lane (`accepted`);
  once the close is published the route answers `refused`, so the producer settles the closed outcome and
  nothing is appended after the final drain. `none` when no route capability is available; selected callers
  settle through their operation's error path before parking or submitting. -/
  stopPush : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none
  /-- The capability behind `stopPush`, when the installer had one: an awaited completion registers its closed
  settlement and commits its result through the same registry, so the route needs no late registration and no
  raw lane append for a refused admission. -/
  stopCap : Option (Sched.Executor.OwnerStop Task.Item) := none

/-- Adapt a route that reports the executor's admission decision to the `Unit` shape a delivery cell carries.
The refusal is not claimed as a delivery: nothing was appended, and the executor that refused is stopping. -/
private def discardAdmission (route : Task.Item → BaseIO Sched.Executor.PinnedAdmission) :
    Task.Item → BaseIO Unit :=
  fun it => do
    let _ ← route it

/-- The owner leg of a born-pinned outbound route: the admission-gated pinned push while the executor admits,
and the captured owner route once admission has closed, so a resolution item already running on the owner
lane after a stop still reaches that lane's drain. The foreign leg keeps `discardAdmission`'s gated shape. -/
private def ownerLegRoute (wake : Task.Item → BaseIO Sched.Executor.PinnedAdmission)
    (fallback : Task.Item → BaseIO Unit) : Task.Item → BaseIO Unit :=
  fun it => do
    match ← wake it with
    | .accepted => pure ()
    | .refused  => fallback it

/-- **The cell a connection's delivery route is published into.** It holds at most one `Delivery`: empty
until the writer that installs the route fills it, and that value never changes afterwards. A reader takes its
own reference to what it finds, and an empty cell is the unset state `Conn.deliverOn`,
`ConnImpl.joinPush` and `Conn.deliverOnOwner` already handle.

The cell is a private native value holding one atomic pointer, so a delivery reads the route without taking a
lock. It keeps its own reference to the published descriptor, released once when the last value naming the
cell is gone: a retained `Conn`, or work already parked against one, can read the route after the
connection's socket is closed, so the cell cannot be tied to the socket's lifetime. -/
private opaque RouteCell : Type

/-- A cell with nothing published yet. -/
@[extern "np_route_cell_new"] private opaque routeCellNew : IO RouteCell

/-- Publish `d` into an empty cell. The cell keeps the reference it is given and drops it only when the cell
itself is gone. A cell that already holds a route refuses the second publication as an invariant failure
rather than replacing what is there: a connection installs its route exactly once. -/
@[extern "np_route_cell_publish"] private opaque routeCellPublish (cell : @& RouteCell) (d : Delivery) :
  IO Unit

/-- The published route, with the caller's own reference to it, or `none` while the cell is empty. -/
@[extern "np_route_cell_acquire"] private opaque routeCellAcquire (cell : @& RouteCell) :
  IO (Option Delivery)

/-- **The stable message a closed connection reports.** Connections closed through an accepted close
submission refuse later finish and awaited send operations with this voice. -/
def connClosedMessage : String := "Io: the connection is closed"

/-- **The stable closed-connection refusal.** A `userError` carrying `connClosedMessage`, so callers can
match the stable voice with `isConnClosed`. -/
def connClosedError : IO.Error := .userError connClosedMessage

/-- Whether `error` is the stable closed-connection refusal reported by `connClosedError`. -/
def isConnClosed (error : IO.Error) : Bool :=
  match error with
  | .userError message => message == connClosedMessage
  | _ => false

/-- **The stable message a connection with a shut-down write side reports.** A public awaited send refuses
after shutdown with this voice when no stored native failure is known. -/
def connWriteClosedMessage : String := "Io: the connection's write side is shut down"

/-- **The stable write-shut-down refusal.** A `userError` carrying `connWriteClosedMessage`, so callers can
match the stable voice with `isConnWriteClosed`. -/
def connWriteClosedError : IO.Error := .userError connWriteClosedMessage

/-- Whether `error` is the stable write-shut-down refusal reported by `connWriteClosedError`. -/
def isConnWriteClosed (error : IO.Error) : Bool :=
  match error with
  | .userError message => message == connWriteClosedMessage
  | _ => false

/-- **The stable message a finish-incapable connection reports.** `Io.shutdown` refuses with this voice for ends
withheld by explicit capability policy — managed process stdio ends and all adopted self-stdio ends, any kind —
before native shutdown: close-after-finish on write-only/non-socket ends can hang in `c/netuv.c` SUB_CLOSE, so early refusal keeps close full release. -/
def connFinishUnsupportedMessage : String :=
  "Io: the connection does not support a write-side finish"

/-- **The stable finish-incapable refusal.** A `userError` carrying `connFinishUnsupportedMessage`, so callers
can match the stable voice with `isConnFinishUnsupported`. -/
def connFinishUnsupportedError : IO.Error := .userError connFinishUnsupportedMessage

/-- Whether `error` is the stable finish-incapable refusal reported by `connFinishUnsupportedError`. -/
def isConnFinishUnsupported (error : IO.Error) : Bool :=
  match error with
  | .userError message => message == connFinishUnsupportedMessage
  | _ => false

private def ConnLife.new : IO ConnLife := do
  pure { state := ← Std.Mutex.new ({} : ConnLifeState) }

/-- Record that a close submission was accepted for this connection. -/
private def ConnLife.noteClosed (life : ConnLife) : IO Unit :=
  life.state.atomically do
    let s ← get
    if s.closed then pure () else set { s with closed := true }

/-- Record the terminal native shutdown failure for later callers. The first failure is kept, and only the
in-flight attempt with the matching generation can transition to failed. -/
private def ConnLife.noteShutdownFailed (life : ConnLife) (gen : Nat) (error : IO.Error) : IO Unit :=
  life.state.atomically do
    let s ← get
    match s.shutdown with
    | .inFlight current _ =>
        if current == gen then set { s with shutdown := .failed error } else pure ()
    | _ => pure ()

/-- Withdraw the in-flight shutdown entry after a pre-submission refusal, restoring the open phase so a
retry can submit. Only the attempt with the matching generation is withdrawn. -/
private def ConnLife.clearShutdown (life : ConnLife) (gen : Nat) : IO Unit :=
  life.state.atomically do
    let s ← get
    match s.shutdown with
    | .inFlight current _ =>
        if current == gen then set { s with shutdown := .open } else pure ()
    | _ => pure ()

/-- The refusal a public awaited send reports before submitting: a closed connection refuses with the stable
closed error; a connection whose write side is shut down reports a stored native failure when one is known and
otherwise the stable write-closed error. -/
private def ConnLife.writeRefusal (life : ConnLife) : IO (Option IO.Error) :=
  life.state.atomically do
    let s ← get
    if s.closed then return some connClosedError
    else
      match s.shutdown with
      | .open => return none
      | .failed error => return some error
      | .inFlight _ cell =>
          match ← liftM (Task.Join.value? cell) with
          | some (.error error) => return some error
          | _ => return some connWriteClosedError

/-- Register `life` for the full connection `id` under the loop table lock, replacing any entry for that id. -/
private def TableRef.registerConnLife (loop : TableRef) (id : UInt32) (life : ConnLife) : IO Unit :=
  loop.atomically do
    let t ← get
    set { t with connLives := (id, life) :: t.connLives.filter (fun p => p.1 != id) }

/-- Take the lifecycle registered for connection `id` from the loop table, if any. -/
private def TableRef.takeConnLife (loop : TableRef) (id : UInt32) : IO (Option ConnLife) :=
  loop.atomically do
    let t ← get
    match t.connLives.find? (fun p => p.1 == id) with
    | none => return none
    | some (_, life) =>
        set { t with connLives := t.connLives.filter (fun p => p.1 != id) }
        return some life

/-- Note a cleanup close accepted for connection `id`: take its registered lifecycle under the loop table lock,
then mark it closed after the lock is released. -/
private def markConnClosedById (loop : TableRef) (id : UInt32) : IO Unit := do
  match ← loop.takeConnLife id with
  | some life => life.noteClosed
  | none => pure ()

/-- A connection from this file's listener. Private: the public `Conn` below is the only type a caller
sees. -/
private structure ConnImpl where
  /-- The shim's slot index, which is what the C submission names. -/
  idx : UInt32
  /-- The generation-bearing identity carried by every event. It is what a parked operation matches on, so an
  event naming a previous occupant of this slot cannot resolve this connection. -/
  id : UInt32
  /-- The loop that owns it. An operation on a connection whose loop has been stopped is refused rather than
  parked: a retired listener's connection is a caller's error, and a hang would report it as a wait. -/
  loop : TableRef
  /-- The native shim context that owns the connection's slot. Every socket submission names it, so an
  operation submitted from a handler on another worker still reaches the loop that currently owns the
  connection: the context that accepted or connected it until a move, the target context after `Io.rehome`. -/
  ctx : UInt64
  /-- Shared marker for an installed owner delivery route: stored to 1 by `Conn.setDelivery` when the
  installed route carries a stop capability, and shared by a rehomed connection and a direct view. A raw
  read takes the owner-lane direct fast path only when this marker is set, the context is nonzero and the
  connection is not a direct view. -/
  ownerRoute : LeanIn.Runtime.AtomicUInt64
  /-- The route an asynchronous completion resumes its suspended body through, published once. `Conn.serveBody`
  publishes the serving root's shared-route verb for both pushes from the body's first step on the ordinary
  exclusive path, so a completion the loop delivers is enqueued for a carrier instead of running the body's
  continuation on the loop thread; a capability-less awaited completion follows that published route's foreign
  push, preserving any caller-owned lane the serving root published. A group listener's connection has the
  accepting worker's two pinned verbs published here before its body starts, so an owner-made raw delivery
  runs on the loop thread and takes the lane alone with no native wake, and a foreign delivery wakes the
  owning loop through its own context unless the current thread provably owns that loop (compared against
  `acceptedLoop` when it names one); an empty cell keeps the inline delivery for a connection served outside
  that wrapper and for every default-context connection. -/
  route : RouteCell
  /-- The carrier thread of the loop that currently owns this connection. An accepted connection that has not
  been moved names the accepting listener's thread (when that listener has one), a connection produced by
  `connect` has none until it is moved, and a connection moved by `Io.rehome` names the target loop's carrier
  thread; the value is the connection's own loop id, not a process-global reading. -/
  acceptedLoop : Option Nat
  /-- Whether this connection's completions belong to a recorded owner. Set for a connection a group listener
  accepted (`reuseport`/`handoff`): its route is that worker's pinned verbs, so a raw or awaited completion is
  taken by that carrier and resumes there — the lane alone when the owner delivers, with the readiness bit and
  broadcast otherwise — and a foreign delivery wakes the owning loop through its own context after the
  enqueue, while an owner-made raw delivery runs on the loop thread and takes the lane alone without a native
  wake; a foreign delivery made on the owning loop's own thread issues no wake — compared against
  `acceptedLoop` when it names one — and a connection with no recorded owner thread keeps the wake. An
  exclusive listener leaves it `false`; so does an ordinary `connect`, while a connect pinned to its
  registering step's owner (`connectPinnedChecked`) and the three stdio ends of a pinned spawn
  (`processSpawnPinned`) set it and publish that owner's route before returning. -/
  pinned : Bool
  /-- The owner lane of a born-pinned connection (an executor token and the normalized worker index): awaited
  operations on the connection compare the step's current firing identity against it and refuse off-owner. Set
  only by the pinned spawn path on the three stdio ends; `none` for every other connection, whose behavior is
  unchanged. -/
  owner : Option (Sched.Executor.OwnerToken × Nat) := none
  /-- The lifecycle shared by every view of this connection: accepted closes and the write-side shutdown state. -/
  life : ConnLife
  /-- Whether this connection is a direct single-owner view: its raw reads and writes on the owning loop thread
  use the owner-only native direct slot table instead of ticketed general registrations. Private to the view
  `Runtime.serveSingleOwner` hands its body and to `Runtime.serveShared`'s qualified ordinary body; `connOfRehomed`
  never copies it. -/
  direct : Bool := false
  /-- The owning loop thread's id captured when the direct view was admitted; a raw operation re-checks this
  thread id (together with the loop's own owner tid) before taking the direct path. -/
  directOwnerTid : Option Nat := none
  /-- The body's pre/post-terminal throw hook for a direct callback: a raw `IO.Error` thrown by the body's
  resume before its terminal becomes the body's `.error` terminal, and one thrown after the terminal is
  rethrown unchanged. -/
  directOnThrow : Option (IO.Error → IO Unit) := none
  /-- The owner-only action that arms the owning loop's direct-slot poll after a successful direct
  registration/submission. Set only on a qualified direct view; every other connection leaves the loop unarmed
  so `driveOnce` skips the direct poll entirely. -/
  directArm : Option (BaseIO Unit) := none
  /-- Whether this connection supports write-side finish (`Io.shutdown`). Managed process stdio ends and all
  adopted self-stdio ends are withheld by explicit capability policy regardless of descriptor kind; refusing
  with `connFinishUnsupportedError` before native shutdown keeps close full release where `c/netuv.c` SUB_CLOSE can hang. -/
  finishCapable : Bool := true

/-- The route an awaited connection completion uses to resume its waiter. The connection-shape condition: only
a born-pinned carrier-context connection with a published route cell carrying a stop capability takes the
connection route's owner push, and only when the step's settlement target is absent or names the same lane as
the route's capability; every other connection — non-pinned, default-context, or without a published stop
capability — uses the step's own `routeAt`. -/
private def ConnImpl.awaitedRoute (c : ConnImpl) (ctx : Task.Ctx) :
    IO (Nat → Task.Item → BaseIO Unit) := do
  if c.pinned && c.ctx != 0 then
    match ← routeCellAcquire c.route with
    | some d =>
        match d.stopCap with
        | some routeCap =>
            let sameLane := match ctx.ownerStop with
              | none => true
              | some cap => Sched.Executor.OwnerStop.same cap routeCap
            if sameLane then return fun _ it => d.ownerPush it
            else return ctx.routeAt
        | none => return ctx.routeAt
    | none => return ctx.routeAt
  else return ctx.routeAt

namespace Listener

/-- The operations behind a listener, kept in a private spec so the public type has no public eliminator:
no `cases` can reach the loop, context or route behind a listener. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : ListenerImpl → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → ListenerImpl

private def specImpl : Spec where
  ty := ListenerImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end Listener

namespace Conn

/-- The operations behind a connection, kept in a private spec so the public type has no public eliminator:
no `cases` can reach the slot, generation or delivery route behind a connection. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : ConnImpl → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → ConnImpl

private def specImpl : Spec where
  ty := ConnImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end Conn

/-- **A listener bound by this shim.** A token rather than a record: its representation is the private spec
above, so a caller can hold one and hand it back to the operations in this file but cannot construct one,
read its fields, or pattern-match it. -/
def Listener : Type := (Listener.spec).ty

/-- **A connection from a listener or a connect.** Like `Listener`, its representation is private; the
operations in this file are the only way to use it, and `Conn.acceptedLoopId?` is the read-only observation
it offers. -/
def Conn : Type := (Conn.spec).ty

private def Listener.ofImpl (l : ListenerImpl) : Listener := (Listener.spec).ofImpl l
private def Listener.toImpl (l : Listener) : ListenerImpl := (Listener.spec).toImpl l
private def Conn.ofImpl (c : ConnImpl) : Conn := (Conn.spec).ofImpl c
private def Conn.toImpl (c : Conn) : ConnImpl := (Conn.spec).toImpl c

/-- **Whether a step's opaque firing-lane identity names a connection's recorded owner.** Both halves are
compared: the same worker index on another executor is not ownership, and an absent lane is not ownership. -/
private def connLaneOwns (lane? : Option (Sched.Executor.OwnerToken × Nat))
    (owner : Sched.Executor.OwnerToken × Nat) : Bool :=
  match lane? with
  | some (token, worker) =>
      Sched.Executor.OwnerToken.same token owner.1 && worker == owner.2
  | none => false

/-- The owner-check refusal when the calling step carries no current firing identity: the connection's owner
lane cannot be checked, and the operation is directed to the connection's owner lane. -/
def connOwnerNoIdentityMessage (what : String) : String :=
  s!"{what}: the step carries no current firing identity, so the connection's owner lane cannot be checked; run the operation on the connection's owner lane"

/-- The owner-check refusal when the calling step fires on a worker other than the connection's owner worker (or
another executor): the operation is directed to the connection's owner lane. -/
def connOwnerWrongWorkerMessage (what : String) (firing owner : Nat) : String :=
  s!"{what}: the step is firing on worker {firing}, not the connection's owner worker {owner} (or it is on another executor); run the operation on the connection's owner lane"

/-- The refusal a born-pinned connection's owner guard reports when the step's firing lane is absent or names
another lane. The opaque token is not printed; the message distinguishes an absent identity from a different
worker, and names the operation being attempted. -/
private def connOwnerRefusal (what : String) (lane? : Option (Sched.Executor.OwnerToken × Nat))
    (owner : Nat) : IO.Error :=
  match lane? with
  | none => .userError (connOwnerNoIdentityMessage what)
  | some (_, w) => .userError (connOwnerWrongWorkerMessage what w owner)

/-- **Guard an awaited operation on a born-pinned connection.** The step's current firing identity
(`Ctx.currentOwnerLane?`) must name the connection's recorded owner lane, both executor token and normalized
worker index. A connection with no owner record keeps the established ungated behavior: every ordinary,
accepted, connected and unpinned-spawn connection answers `none`. -/
private def checkConnOwner (ci : ConnImpl) (ctx : Task.Ctx) (what : String) :
    IO (Option IO.Error) := do
  match ci.owner with
  | none => pure none
  | some owner =>
      let lane? := ctx.currentOwnerLane?
      if connLaneOwns lane? owner then pure none
      else pure (some (connOwnerRefusal what lane? owner.2))

/-- **A child process the runtime launched.** Its native identity on the loop that owns it, its pid, the loop
table it belongs to, the termination state its `wait` registers with, and the three stdio ends: `some` is an
adopted pipe connection, `none` a caller-owned inherited descriptor with no shim connection.
Everything here is private to this file: callers see an opaque handle and reach it through `LeanIn.Net.Process`.
-/
private structure ProcessHandleImpl where
  /-- The shim's generation-bearing process identity, which is what a kill names. -/
  id : UInt32
  /-- The child's pid, reported by the launch and used in the release refusal's message. -/
  pid : UInt32
  /-- The native shim context owning the handle (`0` is the default context). -/
  ctx : UInt64
  /-- The loop table the child is registered in, which is also where a release looks for it. -/
  table : TableRef
  /-- The termination state the loop's exit event settles; a wait registers its own route and a later wait
  sees the retained terminal result. -/
  waits : ProcessWaits
  /-- The child's stdin (the parent's write end), or `none` for a caller-owned inherited descriptor. -/
  stdinC : Option Conn
  /-- The child's stdout (the parent's read end), or `none` for a caller-owned inherited descriptor. -/
  stdoutC : Option Conn
  /-- The child's stderr (the parent's read end), or `none` for a caller-owned inherited descriptor. -/
  stderrC : Option Conn
  /-- The owner lane of a born-pinned process: its stdio ends carry the same owner record and its termination
  wake lands on that lane. `none` for an unpinned launch. -/
  owner : Option (Sched.Executor.OwnerToken × Nat) := none

namespace ProcessHandle

/-- The operations behind a process handle, kept in a private spec so the public type has no public eliminator:
no `cases` can reach the native identity, loop table or stdio connections behind a handle. -/
private structure Spec where
  ty : Type
  ofImpl : ProcessHandleImpl → ty
  toImpl : ty → ProcessHandleImpl

private def specImpl : Spec where
  ty := ProcessHandleImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end ProcessHandle

/-- **A child process the shim launched.** Like `Conn`, its representation is private; `LeanIn.Net.Process`
exposes the pid, the stdio ends (`some` managed pipe connection or `none` for a caller-owned inherited
descriptor), the termination wait, and the kill operation. -/
def ProcessHandle : Type := (ProcessHandle.spec).ty

private def ProcessHandle.ofImpl (h : ProcessHandleImpl) : ProcessHandle := (ProcessHandle.spec).ofImpl h
private def ProcessHandle.toImpl (h : ProcessHandle) : ProcessHandleImpl := (ProcessHandle.spec).toImpl h

/-- The child's pid. -/
def processPid (h : ProcessHandle) : UInt32 := (ProcessHandle.toImpl h).pid

/-- The child's stdin connection (the parent's write end), or `none` for a caller-owned inherited descriptor. -/
def processStdin (h : ProcessHandle) : Option Conn := (ProcessHandle.toImpl h).stdinC

/-- The child's stdout connection (the parent's read end), or `none` for a caller-owned inherited descriptor. -/
def processStdout (h : ProcessHandle) : Option Conn := (ProcessHandle.toImpl h).stdoutC

/-- The child's stderr connection (the parent's read end), or `none` for a caller-owned inherited descriptor. -/
def processStderr (h : ProcessHandle) : Option Conn := (ProcessHandle.toImpl h).stderrC

/-- Build a connection from a public id. The low 12 bits are the shallow slot index; the rest is the generation.
`ctx` is the native shim context that owns the slot (`0` for the default context), `acceptedLoop` the loop that
accepted it, and `pinned` whether its completions follow a recorded owner route (a group listener's accepted
connection, or a pinned outbound connect). -/
private def connOf (id : UInt32) (loop : TableRef) (ctx : UInt64 := 0)
    (acceptedLoop : Option Nat := none) (pinned : Bool := false)
    (owner : Option (Sched.Executor.OwnerToken × Nat) := none)
    (finishCapable : Bool := true) : IO Conn := do
  let route ← routeCellNew
  let life ← ConnLife.new
  let ownerRoute ← LeanIn.Runtime.AtomicUInt64.new 0
  loop.registerConnLife id life
  return Conn.ofImpl ⟨id &&& 0xFFF, id, loop, ctx, ownerRoute, route, acceptedLoop, pinned, owner, life,
    false, none, none, none, finishCapable⟩

/-- Build a stdio slot's connection from its spawn result word. `0` is the shim's no-connection sentinel for a
caller-owned inherited descriptor, so no `Conn` is built for that slot. -/
private def connOfSlot (id : UInt32) (loop : TableRef) (ctx : UInt64 := 0)
    (acceptedLoop : Option Nat := none) (finishCapable : Bool := true) : IO (Option Conn) := do
  if id == 0 then pure none else pure (some (← connOf id loop ctx acceptedLoop (finishCapable := finishCapable)))

/-- Build the connection a completed move hands back: it keeps the source connection's published delivery
route and pinned marker (the original acceptor's owner route), while its slot, loop and accepted-loop owner id
become the target's. Sharing the route cell is the point: `Conn.deliverOnOwner` on the moved connection must
still reach the owner that registered the route, not the retargeted loop. -/
private def connOfRehomed (source : ConnImpl) (id : UInt32) (loop : TableRef)
    (ctx : UInt64) (acceptedLoop : Option Nat) : IO Conn := do
  -- A moved connection is never a direct view: it carries the source's published route and pinned marker only,
  -- while the new slot gets a plain non-direct connection for the general path.
  let _ ← source.loop.takeConnLife source.id
  loop.registerConnLife id source.life
  pure (Conn.ofImpl ⟨id &&& 0xFFF, id, loop, ctx, source.ownerRoute, source.route, acceptedLoop, source.pinned,
    source.owner, source.life, false, none, none, none, source.finishCapable⟩)

/-- **Build a direct single-owner view of an accepted connection.** Private: the view shares the accepted
connection's slot, identity, loop, context and route cell, and adds the loop owner's thread id and the body's
throw hook. Both `Runtime.serveSingleOwner` and `Runtime.serveShared`'s qualified ordinary body reach this
through `directViewPlan`. -/
private def connDirectView (source : ConnImpl) (ownerTid : Option Nat)
    (onThrow : IO.Error → IO Unit) (arm : BaseIO Unit) : Conn :=
  Conn.ofImpl { source with direct := true, directOwnerTid := ownerTid, directOnThrow := some onThrow, directArm := some arm }

/-- Record an accepted close for this view's connection: mark its shared lifecycle closed and drop the
connection's id entry from its loop's table. -/
private def ConnImpl.noteClosed (ci : ConnImpl) : IO Unit := do
  ci.life.noteClosed
  let _ ← ci.loop.takeConnLife ci.id

/-- Wake a pinned connection's owning loop after a foreign delivery enqueued its continuation. The wake reaches
a carrier parked in its native loop poll; it is skipped when the current thread is provably that loop's own
thread — `acceptedLoop` names the carrier thread of the loop that currently owns the connection — because that
thread is already running the loop. A connection with no recorded owner thread keeps the wake, as does a
non-pinned or default-context connection, which issues none. -/
private def ConnImpl.wakeForeignOwnerLoop (ci : ConnImpl) : IO Unit := do
  if ci.pinned && ci.ctx != 0 then
    match ci.acceptedLoop with
    | some tid =>
        unless (← IO.getTID).toNat == tid do
          npUvCtxWheelWake ci.ctx
    | none => npUvCtxWheelWake ci.ctx

/-- **Deliver an asynchronous completion to the connection.** When a route is installed, the continuation is
enqueued through it; otherwise it runs inline on the delivering thread.

The caller states the origin of a raw completion. One the owning loop drains is owner-made (`Conn.deliver`) and
uses the lane-only push; one delivered off-loop uses typed foreign admission (`Conn.deliverForeign`) and reports
refusal. An awaited completion selects owner origin only when the caller's full `OwnerStop` capability matches
the route's `stopCap` through `Ctx.matchesCurrentOwnerStop`; otherwise it uses the foreign commit. No writable
worker index decides the origin: the runtime's lane registration for the calling thread is the only thread fact
the match reads.

The enqueue alone reaches a carrier parked on the executor's condition variable, but not one parked in its
native loop poll. An owner-made raw completion runs on the owning loop thread, which returns to its take loop
after the callback, so its owner push owes no native wake: that thread is already running the loop and sees the
enqueue on its next drain. A foreign delivery enqueues for a pinned connection and then wakes the owning loop
through its own context; it skips the wake when the current thread is provably the owning loop's own thread —
compared against `acceptedLoop` when it names one — because that loop is again already running, while a
connection with no recorded owner thread keeps the wake. An ordinary route is the shared push, which already
wakes every carrier loop. `closeRaw` is a synchronous submission and does not use this. -/
private def Conn.deliverOn (c : Conn) (foreign : Bool) (act : IO Unit) : IO Unit := do
  let ci := c.toImpl
  match ← routeCellAcquire ci.route with
  | some d =>
      let item := Task.Item.ofAction act
      if foreign then
        match d.admissionPush with
        | some admission =>
            match ← admission item with
            | .accepted =>
                ci.wakeForeignOwnerLoop
            | .refused  =>
                -- The owner's executor has closed admission, so the completion cannot be enqueued through the
                -- gated verb. The owner-keyed close hook settles it on the owner's lane while registration is
                -- still open; once the close is published the hook answers `refused`, and the refusal is
                -- surfaced here rather than appended to a lane no drain will reach. A route with no hook leaves
                -- the completion dropped; its published cell stays readable.
                match d.stopPush with
                | some push =>
                    match ← push item with
                    | .accepted => pure ()
                    | .refused  => throw Sched.Executor.closedSharedError
                | none => pure ()
        | none =>
            d.foreignPush item
            ci.wakeForeignOwnerLoop
      else
        -- The owning loop thread is running the callback and returns to its take loop, so the owner push
        -- needs no native wake.
        d.ownerPush item
  | none => act

/-- Deliver a completion made by the connection's own loop. -/
private def Conn.deliver (c : Conn) (act : IO Unit) : IO Unit := c.deliverOn false act

/-- Deliver a completion made off the owning loop — a timer callback is the standing case. -/
private def Conn.deliverForeign (c : Conn) (act : IO Unit) : IO Unit := c.deliverOn true act

/-- **Install the route a connection's raw and awaited completions are delivered through.** The route carries
the owner-only and foreign-safe pushes, plus the route's `OwnerStop` capability when available. A raw completion
states its origin at the call site; an awaited completion compares the context's current firing identity with
this route capability through `Ctx.matchesCurrentOwnerStop`, so owner origin requires the identity's full
executor token and worker index *and* the calling thread to be registered by the runtime as that lane.
No bare worker number is stored in `Delivery`. The three born-pinned outbound route installations
(`connectPinnedAttempt`, `connectPipePinnedAttempt` and `processSpawnPinned`) pass `ownerLegRoute wake
(ctx.routeAt owner)` as the owner push — gated while admission is open, falling back to the captured owner
route after a refusal — and `discardAdmission wake` as the foreign push. A non-pinned route published by
`Conn.serveBody` carries the serving root's shared route in both pushes: on a carrier-context route with no
stop capability, any awaited completion context follows the provider foreign push non-deferred with no stop
hook, not only a capability-less one; a token-less no-capability context keeps the route and a token-bearing
no-capability context refuses before parking.

A connection installs its route exactly once: a second call is an invariant failure reported as an I/O error
rather than a replacement, because a route that changed under a parked delivery would deliver it to the wrong
carrier.

On a direct single-owner view (the view `Runtime.serveSingleOwner` hands its body, and the view
`Runtime.serveShared`'s qualified ordinary body receives) this call is refused before publishing: its raw
completions on the owning loop thread run inline through the owner-only direct slot table, and it has no
installable delivery route (the direct view shares the accepted connection's route cell, whose serving-root route
the ordinary `serveShared` launch publishes on the accepted connection before handing out the view). The refusal
is the `userError`
`Conn.setDelivery: this connection is a direct single-owner view; its completions run inline on its owning loop
thread and it has no installable delivery route`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Conn.setDelivery (c : Conn)
    (ownerPush foreignPush : Task.Item → BaseIO Unit)
    (admissionPush : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none)
    (stopPush : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none)
    (stopCap : Option (Sched.Executor.OwnerStop Task.Item) := none) : IO Unit := do
  let ci := c.toImpl
  if ci.direct then
    throw (.userError
      "Conn.setDelivery: this connection is a direct single-owner view; its completions run inline on its owning loop thread and it has no installable delivery route")
  routeCellPublish ci.route
    { ownerPush := ownerPush, foreignPush := foreignPush,
      admissionPush := admissionPush, stopPush := stopPush, stopCap := stopCap }
  if stopCap.isSome then
    LeanIn.Runtime.AtomicUInt64.storeRelease ci.ownerRoute 1

/-- **The item that publishes a parked cell's outcome and hands its waiters to the owner's route.**

One step, on the owner's lane: the value is published and each registered waiter is enqueued through `route i`,
so the continuation runs on that route's carrier exactly as an ordinary delivery does. `route i` is worker `i`'s
own queue for an ordinary connection and for a pinned connection whose `ConnImpl.awaitedRoute` falls back to
it, or the connection route's owner-pinned push on a gated pinned connection (which ignores `i`), so the
waiter resumes on that route's owner lane. A stop's registered closed item resolves the same cell through the
same shape, so the cell's one-shot publication — not the foreign thread's timing — decides which settlement
reaches the parked caller. `route` is `BaseIO` because a wait is scheduling: the waiter still runs as an item,
with its own cancellation token, not inline here. -/
private def resolveItem {α : Type} (route : Nat → Task.Item → BaseIO Unit)
    (cell : Task.Join α) (value : α) : Task.Item :=
  Task.Item.ofIndexed none (fun i => do
    let _ ← Task.Join.resolveFirst? cell (route i) value
    pure ())

/-- **Deliver one parked operation's outcome through its push.** The ordinary route publishes the cell where
the completion arrived and hands the waiters to that route, exactly as before. An owner-keyed route instead
hands the resolution item to the push, whose `OwnerStop.commit` (the origin the registration selected) is the
sole arbitration: the cell is not written until the owner's lane wins the registration, and its waiters go to
`route`. -/
private def deliverResult {α : Type} (push : Task.Item → BaseIO Unit) (deferred : Bool)
    (route : Nat → Task.Item → BaseIO Unit) (cell : Task.Join α) (value : α) : IO Unit :=
  if deferred then push (resolveItem route cell value)
  else Task.Join.resolveFirst cell push value

/-- **Where an awaited completion of a connection is delivered, and whether its cell is published there.**

`push` is the verb the loop's completion hands the delivery item to. `deferred` says the item publishes the
parked cell and resumes its waiter on the carrier that fires it, which is what lets the owner-keyed stop
settlement be the only other settlement. A non-capability provider route uses its non-deferred `foreignPush`,
while the fallback keeps the shared Unit route's non-deferred shape. `cancel` retires the close registration this
delivery made, when the operation's setup fails before it can park; it is a no-op for a delivery that
registered none. -/
private structure JoinDelivery where
  push : Task.Item → BaseIO Unit
  deferred : Bool := false
  cancel : IO Unit

/-- **The commit a parked awaited completion uses for this capability.** An owner-made delivery — one the
connection's native owner loop makes — may take the lane alone, because its carrier is running and takes the
lane itself; any other delivery can reach a carrier that is parking, so it makes the lane ready and wakes one.

The origin comes from the context's **current firing identity**, not from a worker number:
`Ctx.matchesCurrentOwnerStop` compares the opaque identity the step is firing on with `d.stopCap`, the
capability the accepting or connecting carrier installed with `Conn.setDelivery` for the loop it owns. `some
true` is that same lane and takes the owner origin; `some false` names a different lane and takes the foreign
one, and a calling thread that is not the capability's registered lane — another lane's, or none at all —
answers `some false` for the same reason even when the context's identity names the capability's lane. A context
with no current identity at all (`none`) is foreign as well: the comparison is the only origin rule, and the
settlement capability is never an origin
reference. The registration and the commit always go through the caller's settlement capability — the current
identity exposes no register or commit — and neither the route's bare owner index nor the writable
`Ctx.worker`/`workerKnown` pair takes part: the match's other operand is the runtime's registration for the
calling thread, not a bare thread id.

This helper is only for a caller that carries its own capability. A caller with none cannot compare anything
meaningful with the route's capability — the two operands would be the same value — so that path commits foreign
directly instead of asking here; a connection with no carrier-owned pinned route also takes the foreign commit. -/
private def ConnImpl.settlementCommit (c : ConnImpl) (ctx : Task.Ctx)
    (cap : Sched.Executor.OwnerStop Task.Item) :
    IO (Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission) := do
  let ownerOrigin ←
    if c.ctx == 0 || !c.pinned then pure false
    else
      match ← routeCellAcquire c.route with
      | some d =>
          match d.stopCap with
          | some routeCap =>
              match ← ctx.matchesCurrentOwnerStop routeCap with
              | some laneOwned => pure laneOwned
              | none =>
                  -- No current firing identity is foreign, like a known different lane. The settlement
                  -- capability remains the registration target; it is never an origin reference.
                  pure false
          | none => pure false
      | none => pure false
  if ownerOrigin then
    return fun id it => Sched.Executor.OwnerStop.commitOwner cap id it
  else
    return fun id it => Sched.Executor.OwnerStop.commit cap id it

/-- **How an awaited connection completion is settled.** When the caller carries an `OwnerStop` capability, the
origin is read from the context's current firing identity (`Ctx.matchesCurrentOwnerStop`) against the route's
installed capability: the same lane uses `commitOwner`, a different lane uses the foreign `commit`, and a context
with no current identity is foreign too. The registration itself stays on that settlement capability. A caller
without a settlement capability registers and commits through the route's capability, and its origin still comes
from the current firing identity compared with that capability the same way — no self-comparison as a fallback.
A pinned connect with neither capability is refused before parking or native submission. With `c.ctx != 0`, any
context on a non-pinned connection whose published provider route carries no stop capability follows that
route's non-deferred `foreignPush` with no owner stop hook — including a context carrying `Ctx.ownerStop`, so an
admitted operation stays live through the stop — while a runtime-built token-bearing context with no step
capability answers `none` and settles through its pre-park error, and a token-less synthetic context keeps the
provider route. A default-context connection (`c.ctx == 0`), a missing route, or a non-pinned connection whose
published route carries a stop capability keeps the shared Unit route fallback, which is available only for a
synthetic context with no executor token and answers `none` for a runtime-built token-bearing context so the
operation settles through its pre-park error. A pinned connection with a published stop capability uses
owner-keyed settlement, while a pinned connection whose published route carries no stop capability answers
`none`. This is what keeps a multi-step handler on its carrier across awaited reads, sends, shutdowns and
closes, not only across raw callbacks.

With an owner-stop capability — every runtime-built context carries one — the waiter's closed settlement is
registered **before the operation can park** (`closedItem`, built from the operation's own cell by the caller).
The returned push then commits the resolution item: it retires the registration and queues the item on the
owner's lane, or — once the stop section has published the close — refuses, in which case that section has
already placed the registered closed item. Exactly one of the two items reaches the cell, and the connection's
own delivery route is not consulted while that capability is live. A registration refused by an already
published close answers `none`, so the caller settles closed instead of parking on a lane no drain will reach.
A caller whose operation then fails its own setup — a refused table entry, an absent carrier loop, or a refused
native submission — retires that registration through `cancel` before it reports the failure, because no push
will commit for an operation that never parked; a stop section that already took the registration makes that
retirement a no-op and its closed item stays the one settlement.

**The commit's origin follows the delivery.** When the waited-on completion is delivered by the connection's
native owner loop, the push commits with `OwnerStop.commitOwner`: the lane alone, with no readiness word,
broadcast or wake, because the owning carrier is the thread making the delivery and will take its own lane. The
test is the context's current firing identity against the capability the connection's route installed for its
loop owner (`d.stopCap`), through `Ctx.matchesCurrentOwnerStop`: the opaque identity carries the executor token
and the normalized worker index, so a same-numbered worker of another executor is foreign, and a context with no
current identity at all is foreign as well. The registration and the commit still go through the settlement
capability, never the identity; no bare OS thread id and neither writable `Ctx.worker`/`workerKnown` field is
read — the runtime's registration for the calling thread is the only thread fact the match consults. Any other
delivery commits with the foreign `OwnerStop.commit`, which
makes the lane ready and counts one broadcast only when it wakes a parked carrier; that is the shape for a
completion that can arrive off the loop, including a timer fire and a teardown's abort.

A context with no capability on a pinned connection whose published route carries a stop capability uses the
capability the connection installed on its route: the closed item is registered before the operation parks and
the resolution item is committed through the same registry as the sole arbitration, so a refused wake never
loses a waiter a published cell has already taken. That path applies only when the connection is pinned; a
non-pinned connection whose route carries a stop capability keeps the shared fallback. The caller records no
step capability, so the route's capability is the settlement target; its origin still
comes from the context's current firing identity compared with that capability through
`Ctx.matchesCurrentOwnerStop` — the same lane, on a thread the runtime registered as it, takes `commitOwner`,
while a known different lane, a thread not registered as the waiter's lane, or no identity takes the foreign
`commit`, and nothing is compared with itself as a fallback. On a non-pinned connection with `c.ctx != 0` whose
published route carries no stop capability, every context follows the provider route's non-deferred `foreignPush`,
registering no capability and no close registration; a step capability installs no owner hook on that route, and
this route is what `Conn.serveBody` publishes with the serving root's shared route. A runtime-built
(token-bearing) context without a step capability that reaches the shared fallback — on the default context
(`c.ctx == 0`) or a missing route — is answered `none`, so the operation settles through its own error path
before anything is registered or submitted rather than appending to a lane after the close; only a token-less
synthetic context keeps the shared route. A pinned connection whose published route carries no stop capability
is also answered `none`. -/
private def ConnImpl.joinPush (c : ConnImpl) (ctx : Task.Ctx) (closedItem : Task.Item) :
    IO (Option JoinDelivery) := do
  if !c.pinned && c.ctx != 0 then
    match ← routeCellAcquire c.route with
    | some d =>
        match d.stopCap with
        | none =>
            if ctx.ownerStop.isNone && ctx.executorToken.isSome then
              return none
            else
              return some { push := d.foreignPush, deferred := false, cancel := pure () }
        | some _ => pure ()
    | none => pure ()
  match ctx.ownerStop with
  | some cap =>
      let commit ← c.settlementCommit ctx cap
      match ← Sched.Executor.OwnerStop.register cap closedItem with
      | some id =>
          return some
            { deferred := true
              cancel := Sched.Executor.OwnerStop.cancel cap id
              push := fun it => do
                match ← commit id it with
                | .accepted =>
                    -- The accepted commit issues the wake a foreign delivery needs and the owner origin issues
                    -- none, so this producer adds nothing after it.
                    pure ()
                | .refused  =>
                    -- The stop section took the registration and has placed the closed item; this delivery
                    -- appended nothing, so there is no completion for a wake to release.
                    pure () }
      | none => return none
  | none =>
      -- A context without its own settlement capability follows the connection's published route when it
      -- provides one: a pinned connection with a stop capability registers through it, while a non-pinned
      -- connection with `c.ctx != 0` and no route stop capability takes the provider route's foreign push.
      -- Otherwise the shared fallback is available only to a synthetic context with no executor token; a
      -- runtime-built (token-bearing) context answers `none` so the operation settles through its pre-park
      -- error.
      let sharedOnly : Option JoinDelivery :=
        if ctx.executorToken.isSome then none
        else some { push := ctx.resumeShared, deferred := false, cancel := pure () }
      if c.ctx == 0 then
        return sharedOnly
      match ← routeCellAcquire c.route with
      | none => return sharedOnly
      | some d =>
          match d.stopCap with
          | some cap => do
              if !c.pinned then
                -- A non-pinned connection whose published route carries a stop capability keeps the shared
                -- fallback.
                return sharedOnly
              -- The connection installed the owner-keyed close capability on this route: register the closed
              -- settlement before the operation parks and commit the result item through the same registry.
              -- A refused registration means the close already took its registrations, so the caller settles
              -- closed instead of parking; no late registration and no raw lane append is used anywhere. The
              -- caller carries no step capability, so the route's capability is the settlement target; the
              -- origin still comes from the current firing identity compared with it — same lane owner, known
              -- different lane or no identity foreign.
              let laneOwned ← ctx.matchesCurrentOwnerStop cap
              let commit : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
                match laneOwned with
                | some true  => fun id it => Sched.Executor.OwnerStop.commitOwner cap id it
                | some false => fun id it => Sched.Executor.OwnerStop.commit cap id it
                | none       => fun id it => Sched.Executor.OwnerStop.commit cap id it
              match ← Sched.Executor.OwnerStop.register cap closedItem with
              | some id =>
                  return some
                    { deferred := true
                      cancel := Sched.Executor.OwnerStop.cancel cap id
                      push := fun it => do
                        -- An accepted owner-origin commit takes the lane alone; an accepted foreign commit
                        -- issues its own carrier wake. Either way nothing is added here.
                        let _ ← commit id it
                        pure () }
              | none => return none
          | none =>
              -- No pre-registered owner settlement on this route: the operation settles through its own
              -- error path before it registers or submits any work.
              return none

/-- **Settle one parked operation.** A deferred entry hands the resolution item to its push; an ordinary one
publishes here, as before. The deferred item's own publication is what makes the owner-keyed arbitration
decide the parked caller's outcome. -/
private def Parked.settle (p : Parked) (value : Except IO.Error Result) : IO Unit :=
  deliverResult p.push p.deferred p.route p.cell value


/-- The pump thread for the default-context loop, when no driver owns it. A single-carrier driver (`Runtime.run`)
drives its own loop and starts no pump; a listener bound in a carrier program uses that carrier's own loop. -/
private initialize pumpRef : IO.Ref (Option (_root_.Task (Except IO.Error Unit))) ← IO.mkRef none

/-- One staged failure for the default-context pump's next iteration. It is a mutex-guarded single slot because a
test thread stages the fault while the pump thread takes it, so a plain `IO.Ref` would be a data race. The pump
takes the value and leaves the slot empty, so a staged fault is single-shot. -/
private initialize defaultPumpFault : Std.Mutex (Option IO.Error) ← Std.Mutex.new none

/-- Take the staged default-pump fault, if any, in one critical section: the value is returned and the slot
is cleared. -/
private def takeDefaultPumpFault : IO (Option IO.Error) :=
  defaultPumpFault.atomically do
    let fault ← get
    set (none : Option IO.Error)
    pure fault

/-- One staged park of the unpinned spawn-delivery continuation. `armed` is consumed by the delivery hook when
it fires, `reached` records that the hook actually consumed it, and `«open»` releases a parked continuation. A
mutex-guarded single-shot gate beside `defaultPumpFault`; it is a test-support state, not consumer surface. -/
private structure SpawnDeliveryGate where
  armed   : Bool := false
  reached : Bool := false
  «open»  : Bool := false
deriving Inhabited

private initialize spawnDeliveryGateState : Std.Mutex SpawnDeliveryGate ←
  Std.Mutex.new ({} : SpawnDeliveryGate)

private initialize spawnDeliveryGateCv : Std.Condvar ← Std.Condvar.new

/-- The running pump thread's OS thread id, and `none` when no pump is running — before the task's body has
begun, and again once it has exited. The pump task writes it and a carrier reads it through `Io.pumpTid?`, so it
is cross-thread state like the driver lease: a plain `IO.Ref` would be a data race, with the reading thread not
guaranteed to see the write. -/
private initialize pumpTidRef : Std.Mutex (Option Nat) ← Std.Mutex.new none

/-- Default-context moves whose completion still needs the pump. A move's source registration and native
submission are not part of `defaultPendingWork`'s native tests, so without this marker the pump's exit recheck
could drop the loop between the submission and the restart that applies it — a move queued into a loop no driver
will touch again. The move raises the count before it calls `ensurePump`, and the finish cell's settlement (the
finish event, a refusal, a rollback, or teardown) lowers it. -/
private initialize defaultMovesPending : Std.Mutex Nat ← Std.Mutex.new 0

/-- Lock-free occupancy mirrors for the default context's four work sources: the timer hand-off queue, the timing
wheel, the stall registry and the pending-move count. Each mirror word is written with a release store under its
authoritative mutex after the mutation and read with an acquire load; a zero word lets a reader skip that mutex,
while a stale nonzero only takes the existing locked path conservatively. Held in an `Option` cell because
`AtomicUInt64` has no `Inhabited` instance for an `initialize`-bound constant. -/
private structure DefaultLoopMirrors where
  timerPending        : LeanIn.Runtime.AtomicUInt64
  wheelRef            : LeanIn.Runtime.AtomicUInt64
  stallRef            : LeanIn.Runtime.AtomicUInt64
  defaultMovesPending : LeanIn.Runtime.AtomicUInt64

private initialize defaultLoopMirrorsCell : IO.Ref (Option DefaultLoopMirrors) ← do
  let timerPending ← LeanIn.Runtime.AtomicUInt64.new 0
  let wheelRef ← LeanIn.Runtime.AtomicUInt64.new 0
  let stallRef ← LeanIn.Runtime.AtomicUInt64.new 0
  let defaultMovesPending ← LeanIn.Runtime.AtomicUInt64.new 0
  IO.mkRef (some { timerPending, wheelRef, stallRef, defaultMovesPending })

private def defaultLoopMirrors : IO DefaultLoopMirrors := do
  match ← defaultLoopMirrorsCell.get with
  | some m => pure m
  | none => throw (.userError "Io.defaultLoopMirrors: the default-loop mirror cell was not initialised")

private def noteDefaultMove (delta : Int) : IO Unit := do
  let mirrors ← defaultLoopMirrors
  defaultMovesPending.atomically do
    let n ← get
    let next :=
      if delta >= 0 then n + delta.toNat
      else n - (min n (-delta).toNat)
    set next
    LeanIn.Runtime.AtomicUInt64.storeRelease mirrors.defaultMovesPending
      (if next > 0 then (1 : UInt64) else 0)

/-- The carrier loop a listener was bound on, when the bind ran inside a carrier program: its native context
handle and the OS thread id that owns it. A connection's loop is driven by that owner, so `pumpTid?` reports it
as the thread driving the socket loop. `none` means the listener belongs to the default context, whose driver is
the pump thread and is reported through `pumpTidRef` instead. -/
private initialize listenerLoopRef : Std.Mutex (Option (UInt64 × Nat)) ← Std.Mutex.new none

/-- The next connect token. A token, not the slot index, is what the waiter is registered under: the shim
allocates the slot on the loop thread after the submission, so the carrier cannot know it in advance. -/
private initialize connectNext : IO.Ref UInt32 ← IO.mkRef 1

/-- The pipe-adoption token source. `Io.adoptPipe` is callable from any thread, so the counter is mutex-guarded
rather than an `IO.Ref`. A token is never reused: reaching `UInt32.max` refuses further adoptions instead of
wrapping into the zero sentinel or a token handed out before. -/
private initialize adoptNext : Std.Mutex Nat ← Std.Mutex.new 1

/-- The spawn-token source. A spawn is callable from any thread, so the counter is mutex-guarded rather than an
`IO.Ref`; a token names the one registration its result belongs to and is never reused. -/
private initialize processNext : Std.Mutex Nat ← Std.Mutex.new 1

/-- A fresh spawn token, or `none` once the `UInt32` space is exhausted. Nothing is registered or submitted when
this returns `none`. -/
private def freshProcessToken : IO (Option UInt32) :=
  processNext.atomically do
    let n ← get
    if n > 0xFFFFFFFF then
      return none
    else
      set (n + 1)
      return (some n.toUInt32)

/-- A fresh adoption token, or `none` once the `UInt32` space is exhausted. Nothing is registered or submitted
when this returns `none`. -/
private def freshAdoptToken : IO (Option UInt32) :=
  adoptNext.atomically do
    let n ← get
    if n > 0xFFFFFFFF then
      return none
    else
      set (n + 1)
      return (some n.toUInt32)

/-- A timer the loop thread fires when it comes due: a monotone-nanosecond deadline, the token a winning read
sets to disarm the loser, and the fire — the parked waiter's own continuation, enqueued on the shared route so
it runs on a carrier rather than here. -/
private structure WheelTimer where
  id       : Nat
  deadline : Nat
  cancel   : Task.Cancel
  fire     : IO Unit
  /-- Run when the timer is retired without firing (a stop/deadline), so a parked sleeper is
  aborted rather than left waiting for a fire that will never come. -/
  onCancel : IO Unit := pure ()

/-- The scheduling hand-off: timers carriers asked for (`liveSchedule`) and the driver has not yet taken into
the wheel, newest first. Carriers touch only this queue, and the driver takes it and moves it into `wheelRef`
under this same lock, so a retirement holding this lock sees a timer in exactly one of the two halves. A list
and not an `Array`: this cell is global, so everything stored in it is marked, and a marked array is copied by
every push — and a single-carrier driver only drains here once its queues are empty, so a burst of arms is a
deep queue. -/
private initialize timerPending : Std.Mutex (List WheelTimer) ← Std.Mutex.new []

/-- The timing wheel, ordered on the deadline. The loop's *driver* drains `timerPending` into it and takes the
due timers out, and a retirement scan takes one timer out; both hold `timerPending` as well, in the order
`timerPending` then `wheelRef`, so the hand-off and a retirement cannot miss each other. The driver also reads
the earliest deadline from it, `O(log n)`. -/
private initialize wheelRef : Std.Mutex (Std.TreeMap Nat (Array WheelTimer)) ← Std.Mutex.new Std.TreeMap.empty

/-- The next wheel entry's identity, for retiring one timer without touching its neighbours. -/
private initialize timerNextId : IO.Ref Nat ← IO.mkRef 0

/-- **One registered signal waiter.** `cell` is resolved with the watcher's typed result (`.ok signum` when it
fires, `.ok 0` at teardown, `.error` for an accepted setup failure), and `deliver` is the route a settlement
hands its resolution item to.

`deliver` is the `push` route the registering entry supplied when that step carries no executor close
capability — the step's shared route for `signalWatchWith`, and the released caller's own argument for the
`signalWatch` compatibility entry — or the owner-keyed commit when it does. With a capability `deferred` is set:
the settlement item is committed to the owner's lane and publishes the cell there, while a stop that took the
registration settles through the closed item it placed. `route` is the registering step's route table, read at
the firing index by that deferred item, and `cancel` retires the close registration once a settlement has used it
(a no-op on the route with none).

**One watcher per loop, and the caller serializes it.** A loop holds a single waiter: the next wait is submitted
after the previous one has resolved, and a submission that overlaps a still-armed watch replaces the recorded
waiter without settling the earlier one. Overlapping submissions are not supported and carry no concurrency or
reclamation claim; the registering watch, the signal-driven drain and the teardown resolver are the only writers. -/
private structure SignalWaiter where
  signum   : Nat
  cell     : Task.Join (Except IO.Error Int)
  deliver  : Task.Item → BaseIO Unit
  deferred : Bool
  route    : Nat → Task.Item → BaseIO Unit
  cancel   : IO Unit

private initialize signalWaiterRef : Std.Mutex (Option SignalWaiter) ←
  Std.Mutex.new none

/-- **The default context's driver lease.** The default context's loop state — its `uv_run` iteration, its
event queue, its final flush — is not synchronized for two drivers. Two callers that both reach this path
therefore must never be inside a native drive at the same time, and a pump thread must not drive while a
single-carrier driver or a one-off iteration is driving. This lease is that exclusion; it is held from
`takeover` to `releaseDriver` for a driver session, and only around one native operation for a pump iteration
or a one-off (`withDefaultLease`).

The lease is re-entrant for the thread that owns it: a driver's own nested operations — the finish flush, an
explicit `driveOnce` — are the same session, not a second one, so they join it instead of waiting on
themselves. `pumpQuit` asks a pump to stop taking iterations; it is set under this same lock before a session
is acquired, so a pump either sees the request or is already waiting on the lock when it arrives (a condition
variable's wake cannot fall between a predicate check and its wait when both are under this lock). -/
private structure DriverLease where
  /-- The thread that holds the lease, if any. -/
  ownerTid : Option Nat := none
  /-- A single-carrier driver session owns the loop (`takeover` to `releaseDriver`). -/
  session  : Bool := false
  /-- No pump may take another iteration. -/
  pumpQuit : Bool := false
  /-- Foreground operations waiting for the lease. A pump does not reacquire while this is nonzero, so a
  foreground driver whose idle step needs the lease is not starved by the pump's next iteration. -/
  foregroundWaiters : Nat := 0
deriving Inhabited

private initialize driverLease : Std.Mutex DriverLease ← Std.Mutex.new {}
private initialize driverLeaseCv : Std.Condvar ← Std.Condvar.new

/-- Lock-free mirror of the lease's owner and acquisition depth. The owner word is `tid + 1` while that thread
holds the lease and `0` when it is free; the depth word is the authoritative acquisition depth for the owner, so
a re-entrant acquisition or a release that leaves the lease held can skip `driverLease`. Both words are written
with release stores under `driverLease` (depth first, then owner) and read with acquire loads; the fast depth
updates are relaxed RMWs because the count carries no data. The owner word names an OS thread id, inheriting the
lease's existing thread-id reuse limit. Held in an `Option` cell because `AtomicUInt64` has no `Inhabited`
instance for an `initialize`-bound constant. -/
private structure DriverLeaseMirror where
  owner : LeanIn.Runtime.AtomicUInt64
  depth : LeanIn.Runtime.AtomicUInt64

private initialize driverLeaseMirrorCell : IO.Ref (Option DriverLeaseMirror) ← do
  let owner ← LeanIn.Runtime.AtomicUInt64.new 0
  let depth ← LeanIn.Runtime.AtomicUInt64.new 0
  IO.mkRef (some { owner, depth })

private def driverLeaseMirror : IO DriverLeaseMirror := do
  match ← driverLeaseMirrorCell.get with
  | some m => pure m
  | none => throw (.userError "Io.driverLeaseMirror: the driver-lease mirror cell was not initialised")

/-- The all-ones 64-bit word: the largest thread id, which has no `tid + 1` word, and the two's-complement
decrement `-1`. -/
private def maxUInt64 : UInt64 := 0xFFFFFFFFFFFFFFFF

/-- The owner mirror's word for `rawTid`: `rawTid + 1`, or `0` when no nonzero successor exists. A thread id of
`maxUInt64` would otherwise wrap onto the free word `0`; such a thread never matches the fast path and always
takes the locked one. -/
@[inline] private def driverOwnerWord (rawTid : UInt64) : UInt64 :=
  if rawTid == maxUInt64 then 0 else rawTid + 1

/-- Serializes the pump's registry: its start, its exit handoff and its own exit, and a takeover's wait, so two
carriers cannot start two pumps, a takeover cannot clear a pump entry that another thread has just recorded, and
a pump cannot commit to leaving behind work a producer has already recorded. -/
private initialize pumpStartRef : Std.Mutex Unit ← Std.Mutex.new ()

/-- Whether `tid` may take the lease: it is free, or the calling thread already holds it (re-entry). -/
private def DriverLease.freeFor (st : DriverLease) (tid : Nat) : Bool :=
  st.ownerTid.isNone || st.ownerTid == some tid

/-- Take the default loop's lease for one native drive operation. Re-enters when the calling thread already
holds it; blocks while another thread is driving the default context. A non-owner acquisition is recorded as a
queued foreground waiter for as long as it waits, so the pump yields the lease instead of reacquiring it ahead
of the foreground driver. -/
private def acquireDefaultLease : IO Unit := do
  let rawTid ← IO.getTID
  let tid := rawTid.toNat
  let mirror ← driverLeaseMirror
  -- Fast re-entry: the acquire load names this thread as owner, so only the authoritative depth changes. A
  -- thread id of `maxUInt64` has no `tid + 1` word and always takes the locked path.
  if rawTid != maxUInt64 then
    let owner ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.owner
    if owner == rawTid + 1 then
      let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed mirror.depth 1
      return
  -- Take a free lease or re-enter the caller's own lease without becoming a waiter; only an acquisition
  -- blocked behind another owner's thread is counted, so the pump yields the next release to it.
  let waited ← driverLease.atomically do
    let st ← get
    match st.ownerTid with
    | none =>
        set { st with ownerTid := some tid }
        -- Publish depth before the owner word: a fast re-entry that observes the owner name then sees depth ≥ 1.
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth 1
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.owner (driverOwnerWord rawTid)
        return false
    | some owner =>
        if owner == tid then
          let depth ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.depth
          LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth (depth + 1)
          return false
        else
          set { st with foregroundWaiters := st.foregroundWaiters + 1 }
          return true
  if waited then
    try
      driverLease.atomicallyOnce driverLeaseCv
        (pred := do return (← get).freeFor tid)
        (k := do
          let st ← get
          let st' := { st with foregroundWaiters := st.foregroundWaiters - 1 }
          match st'.ownerTid with
          | none =>
              set { st' with ownerTid := some tid }
              LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth 1
              LeanIn.Runtime.AtomicUInt64.storeRelease mirror.owner (driverOwnerWord rawTid)
          | some _ =>
              set st'
              let depth ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.depth
              LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth (depth + 1))
    catch e =>
      driverLease.atomically do
        let st ← get
        if st.ownerTid != some tid then
          set { st with foregroundWaiters := st.foregroundWaiters - 1 }
          driverLeaseCv.notifyAll
      throw e

/-- Drop one lease acquisition. The last one notifies every waiter on this lease: a pump waiting for its next
iteration and the next driver session both wait here. A release that leaves the lease held and names this thread
in the owner mirror only decrements the depth word, without taking the mutex. -/
private def releaseDefaultLease : IO Unit := do
  let rawTid ← IO.getTID
  let tid := rawTid.toNat
  let mirror ← driverLeaseMirror
  if rawTid != maxUInt64 then
    let owner ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.owner
    if owner == rawTid + 1 then
      let depth ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.depth
      if depth > 1 then
        let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed mirror.depth maxUInt64
        return
  driverLease.atomically do
    let st ← get
    if st.ownerTid == some tid then
      let depth ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.depth
      if depth ≤ 1 then
        set { st with ownerTid := none }
        -- Clear depth before the owner word so the mirror never looks owned with depth zero.
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth 0
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.owner 0
        driverLeaseCv.notifyAll
      else
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth (depth - 1)

/-- Run one operation on the default context under its driver lease, re-entering when the calling thread
already holds it. -/
private def withDefaultLease {α : Type} (act : IO α) : IO α := do
  acquireDefaultLease
  try act finally releaseDefaultLease

/-- Is a single-carrier driver session driving the default context? `liveSchedule`, `startListener`,
`clientLoop` and `Io.stop` read this to decide whether starting a pump or draining the loop is theirs to do. -/
private def driverActive? : IO Bool := driverLease.atomically do return (← get).session

/-- Whether the calling thread already owns the default-context driver lease. -/
private def defaultLeaseOwnedHere : IO Bool := do
  let tid := (← IO.getTID).toNat
  driverLease.atomically do return (← get).ownerTid == some tid

/-- Wait for a running pump task to leave, and raise the failure that ended it. Called while the caller already
owns the lease (the pump's next iteration cannot start, because `pumpQuit` is set) or with no driver session
active.

The wait runs outside `pumpStartRef`: the pump's last act under that lock is the exit handoff that decides
whether it keeps driving, so a reaper holding the lock while waiting would wait for a task that is itself
waiting for the lock. A pump that ends normally has already dropped its own entry, so a recorded task here is
either a pump that is still leaving, or one that ended on a failure — and the failure is raised rather than
read as a finished pump, because a driver that takes the loop over must not treat a loop whose last driver died
inside a native operation as a loop it knows the state of. -/
private def reapPump : IO Unit := do
  match ← pumpStartRef.atomically do pure (← pumpRef.get) with
  | some t =>
      match ← IO.wait t with
      | .ok () => pure ()
      | .error e => throw e
  | none => pure ()

/-- The peer's IPv4 address, packed into the low 32 bits; 0 when unavailable. -/
@[extern "np_uv_peer_ipv4"] opaque npUvPeerIpv4 (idx : UInt32) : IO UInt32
/-- The peer's port; 0 when unavailable. -/
@[extern "np_uv_peer_port"] opaque npUvPeerPort (idx : UInt32) : IO UInt32

/-- Decode the shim's packed socket address: family 4 with four address bytes, or family 6 with sixteen, then
the port in big-endian order. -/
private def unpackSockAddr (raw : ByteArray) : Option Std.Net.SocketAddress :=
  if raw.size == 7 && raw[0]! == 4 then
    let port := (raw[5]!.toUInt16 <<< 8) ||| raw[6]!.toUInt16
    some (.v4 ⟨⟨#v[raw[1]!, raw[2]!, raw[3]!, raw[4]!]⟩, port⟩)
  else if raw.size == 19 && raw[0]! == 6 then
    let port := (raw[17]!.toUInt16 <<< 8) ||| raw[18]!.toUInt16
    let seg (k : Nat) : UInt16 := (raw[1 + 2 * k]!.toUInt16 <<< 8) ||| raw[2 + 2 * k]!.toUInt16
    some (.v6 ⟨⟨#v[seg 0, seg 1, seg 2, seg 3, seg 4, seg 5, seg 6, seg 7]⟩, port⟩)
  else
    none

/-- The peer's socket address, when the shim can read it. An IPv4 client accepted on a dual-stack socket is
reported as its v4-mapped IPv6 address, because the kernel's peer address is `AF_INET6` there and is not
normalized back to IPv4.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def peerAddr (c : Conn) : IO (Option Std.Net.SocketAddress) := do
  let ci := c.toImpl
  let raw ← npUvCtxPeerSnapshot ci.ctx ci.id
  return unpackSockAddr raw

/-- A connection's recorded close state, native context and full identity, read for the peer-credential query
in this file. -/
private def connPeerCredentialInputs (c : Conn) : IO (Bool × UInt64 × UInt32) := do
  let ci := c.toImpl
  let closed ← ci.life.state.atomically do return (← get).closed
  return (closed, ci.ctx, ci.id)

namespace Io

/-- The running loop's connection table, if a listener is bound: `startListener` replaces it, and `Io.stop`
retires it. The table is what operations park on and what `dispatch` resolves; it is *not* the loop's driver. -/
private initialize loopRef : IO.Ref (Option (TableRef)) ← IO.mkRef none

/-- Completed ctx-0 dispatch passes: one increment per dispatch that drained a ctx-0 event batch. The
default-context foreign-stopper retirement window waits for one completed pass before retiring its
remaining watchers, so a delivery already fired before the stop is dispatched first. -/
private initialize defaultDispatchPasses : Std.Mutex Nat ← Std.Mutex.new (0 : Nat)

/-- Count one completed ctx-0 dispatch pass. -/
private def noteDefaultDispatchPass : IO Unit :=
  defaultDispatchPasses.atomically do modify (fun n => n + 1)

/-- **What a cancellation did to parked resolutions.** The counters are read from a control on the calling
thread while the loop may deliver on another, so they live under a lock. They count the withdrawal's own steps:
registrations removed, native submissions removed before they could be applied, native cancellations submitted
to the loop, and requests the queue refused to carry. The late-completion count is the shim's alone
(`npUvResolveLate`), so it is not mirrored here. -/
private structure ResolveTelemetry where
  withdrawn       : Nat := 0
  queuedRemoved   : Nat := 0
  cancelRequested : Nat := 0
  noOutstanding   : Nat := 0
  cancelRefused   : Nat := 0
  /-- The parked-resolution count at the last cancellation's outer-handle resolution point. -/
  outerResolveParked : Nat := 0
deriving Inhabited

private initialize resolveTelemetry : Std.Mutex ResolveTelemetry ← Std.Mutex.new {}

private def resolveTelemetryModify (f : ResolveTelemetry → ResolveTelemetry) : IO Unit :=
  resolveTelemetry.atomically do modify f

/-- **A bounded read's stall slot**: one outstanding read and the instant it must be answered by. The request
path writes one entry and the completion erases it; nothing is scheduled, so there is no timer registration on
the hot path at all. The driver sweeps expired slots on its own poll timeout (see `driveOnce`), which is where
the stall bound is enforced. A loop keeps the slots of the connections it currently owns: a connection's slots
are kept by whichever loop owns it, and that is the target loop after a move. -/
private structure StallSlot where
  /-- The instant this registration's bound expires, on the registry's own clock. -/
  deadline : Nat
  /-- The slot index of the connection this stall bounds, kept for the resume and for the sweep's ordering. -/
  idx      : UInt32
  /-- The full generation-bearing identity of the connection this slot bounds, so a slot left from a previous
  occupant can never resume the successor sharing its slot. -/
  id       : UInt32
  /-- The private ticket of the read registration this slot bounds, so a stale sweep can only resume that
  exact registration and never a successor parked on the same connection. -/
  ticket   : UInt64

/-- **A loop's stall registry**: one slot per bounded registration, keyed by that registration's globally
unique ticket rather than by the connection's slot index. Two bounded reads on one connection therefore keep
independent deadlines, and inserting, sweeping or erasing one can never reach the other. The default context
and every carrier loop hold a registry of this shape, and both routes go through these helpers. -/
private abbrev StallRegistry := Std.TreeMap UInt64 StallSlot

/-- Add one bounded registration, named by its own ticket. -/
private def stallInsertSlot (reg : StallRegistry) (slot : StallSlot) : StallRegistry :=
  reg.insert slot.ticket slot

/-- Erase exactly the registration `ticket` names. A ticket that is no longer there is a no-op, which is what
lets a completion, a refused submission and a teardown race for one slot. -/
private def stallEraseSlot (reg : StallRegistry) (ticket : UInt64) : StallRegistry :=
  reg.erase ticket

/-- The earliest pending deadline of a wheel or stall source: absent without a wrapper when nothing is pending. -/
private inductive NextDue where
  | none
  | at (deadline : Nat)

private def NextDue.merge : NextDue → NextDue → NextDue
  | .none, x => x
  | x, .none => x
  | .at a, .at b => .at (if a ≤ b then a else b)

private def NextDue.isNone : NextDue → Bool
  | .none => true
  | .at _ => false

/-- The earliest deadline in the registry, if any: the driver folds it into its poll timeout. -/
private def stallNextDue (reg : StallRegistry) : NextDue :=
  reg.toList.foldl (fun acc (_, s) => match acc with
    | .none => .at s.deadline
    | .at d => .at (if s.deadline < d then s.deadline else d)) .none

/-- The registry after a sweep with its due slots, or the registry unchanged when nothing was due. -/
private inductive StallDue where
  | none (reg : StallRegistry)
  | some (reg : StallRegistry) (slots : Array StallSlot)

/-- Take every slot whose deadline has passed out of the registry, leaving the future ones in place. The due
slots come back in the order the old per-index map produced — by the connection's slot index, with the unique
ticket breaking a same-index tie — so a sweep still resumes connections in the order it always did. No due
array is allocated when no slot has passed. -/
private def stallTakeDue (reg : StallRegistry) (now : Nat) : StallDue :=
  let due? := reg.toList.foldl (fun (acc : Option (Array StallSlot)) (_, s) =>
    if s.deadline ≤ now then
      match acc with
      | none => some #[s]
      | some a => some (a.push s)
    else acc) none
  match due? with
  | none => .none reg
  | some due =>
      let sorted := due.qsort
        (fun a b => decide (a.idx < b.idx) || (a.idx == b.idx && decide (a.ticket < b.ticket)))
      .some (sorted.foldl (fun reg slot => stallEraseSlot reg slot.ticket) reg) sorted

/-- The signed reading of an event argument. libuv reports a failure as the negated error code; the shim carries
the argument as a `UInt32` (an immediate scalar, where a boxed `UInt64` allocated one object per field), so the
sign comes back here from two's complement. -/
private def signed (arg : UInt32) : Int :=
  let n := arg.toNat
  if n ≥ 2 ^ 31 then (n : Int) - 2 ^ 32 else (n : Int)

/-- The signed reading of an event field carried whole in the 64-bit ticket. A child's exit status is an `int64_t`
in libuv, and the ticketed event record carries it in the ticket's eight bytes rather than truncating it to the
`UInt32` argument. -/
private def signed64 (word : UInt64) : Int :=
  let n := word.toNat
  if n ≥ 2 ^ 63 then (n : Int) - 2 ^ 64 else (n : Int)

/-- The failure a libuv status names, spelled the way libuv spells it. -/
private def libuvError (what : String) (status : Int) : IO IO.Error := do
  let name ← npUvErrName status.natAbs.toUInt32
  return .userError s!"{what}: {name} ({status})"

/-- The next identity handed to a harness clock. A counter rather than a pointer: two clocks must be told apart
by something a carrier loop can store and compare without holding either clock's state, and a token is what a
wheel's domain record holds. Only the token's `fresh` operation reads it. -/
private initialize wheelClockNextId : IO.Ref Nat ← IO.mkRef 1

namespace WheelClockId

/-- The operations behind an identity token, kept in a private spec so the token type has no public eliminator:
nothing outside this module can reach the representation or compare two tokens. -/
private structure Spec where
  /-- The token type itself. -/
  ty : Type
  /-- Mint a token no other caller holds. -/
  fresh : IO ty
  /-- Whether two tokens name the same harness clock. -/
  eq : ty → ty → Bool

private def specImpl : Spec where
  ty := Nat
  fresh := wheelClockNextId.modifyGet fun n => (n, n + 1)
  eq := (· == ·)

private opaque spec : Spec := specImpl

end WheelClockId

/-- **A harness clock's identity as a carrier loop sees it.** A token rather than a number: its representation
and its comparison are private, so a caller can hold one and hand it back to this module but cannot read it,
forge one, compare two, or reuse another clock's. `WheelClockId.fresh` is the only way to obtain one, and every
call returns a token no other clock holds. -/
def WheelClockId : Type := (WheelClockId.spec).ty

/-- A fresh harness-clock identity, distinct from every token handed out before it. The token is opaque: its
representation stays in this module, so a caller cannot pair an identity already in use with a state of its
own.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def WheelClockId.fresh : IO WheelClockId := (WheelClockId.spec).fresh

/-- Whether two tokens name the same harness clock. Private: this is how a loop recognises the clock already
driving it, not an operation callers may use, so no `BEq` instance is public. -/
private def WheelClockId.eq (a b : WheelClockId) : Bool := (WheelClockId.spec).eq a b

/-- Which clock one carrier loop's wheel reads. `none` is the live clock (`IO.monoNanosNow`), which is what a
loop no harness clock has armed reads and what keeps the production path unchanged. `some (clockId, now)` is a
harness clock's domain: `clockId` is that clock's opaque identity token, so a repeat arm from the same clock is
accepted and an arm from a different one is refused, and `now` is its virtual reading, which the wheel's due
test and poll timeout use instead of the live one. -/
private structure WheelDomain where
  /-- The harness clock driving this loop, if any: its identity token and its reading. -/
  harness : Option (WheelClockId × IO Nat) := none
  /-- Whether this loop is between detaching a nonempty batch of cancelled timers and finishing the last
  continuation of that batch. Set under this domain's lock in the same critical section that detaches the batch
  and cleared under it once every continuation has been attempted, while the continuations themselves run
  outside every lock. A harness domain check that reaches this loop while it is set is refused, because the
  callbacks are arbitrary code that may reenter and a decision taken over them would be made while their own
  retirement is still in flight. -/
  retiring : Bool := false

/-- How one signal waiter's `Task.Join (Except IO.Error Int)` ended. `resolved` is the watcher delivering the
waiter's terminal typed result — the signal it asked for, or the accepted setup error that ended the watch;
`refused` is teardown settling a waiter that was still armed when the loop stopped, with `.ok 0`, so its value
was never going to arrive. -/
inductive SignalWaitDisposition where
  | resolved
  | refused
deriving Repr

/-- **The last terminal signal-waiter resolution on one loop.** `signum` is the signal that waiter asked for,
`disposition` says whether the watcher or teardown ended it, and `resolutionCount` counts the terminal
`Task.Join` resolution attempts this loop recorded for it: one when the attempt won the cell, and nothing when a
later writer had already settled it. The awaited result is deliberately absent — this record states the
lifecycle, not the value. -/
structure SignalWaiterObservation where
  signum          : Nat
  disposition     : SignalWaitDisposition
  resolutionCount : Nat
deriving Repr

/-- Record the terminal observation of one winning settlement. -/
private def recordSignalWaiter (outcome? : Option (Std.Mutex (Option SignalWaiterObservation)))
    (signum : Nat) (disposition : SignalWaitDisposition) : IO Unit := do
  match outcome? with
  | some outcome =>
      outcome.atomically do
        set (some ({ signum := signum, disposition := disposition, resolutionCount := 1 } :
          SignalWaiterObservation))
  | none => pure ()

/-- **Publish one signal waiter's terminal outcome on the lane its settlement item fires on.** The one-shot
join cell is the arbitration: this call reports whether it won, and only the winner retires the close
registration it consumed and records the observation. The route is read at the firing index, because the item
runs on the owner's carrier and its own queue is where the parked awaiter must resume. -/
private def publishSignalWaiter (signum : Nat) (cell : Task.Join (Except IO.Error Int))
    (route : Nat → Task.Item → BaseIO Unit) (retire : IO Unit)
    (outcome? : Option (Std.Mutex (Option SignalWaiterObservation)))
    (disposition : SignalWaitDisposition) (value : Except IO.Error Int) (i : Nat) : IO Unit := do
  if ← Task.Join.resolveFirst? cell (route i) value then
    retire
    recordSignalWaiter outcome? signum disposition

/-- **Settle the signal waiter of one route with a typed outcome.** Both the default context
(`signalWaiterRef`) and a carrier loop (`l.signalWaiter`) register exactly one waiter, so one resolver serves
both routes: it takes the waiter out of its slot under that slot's lock and settles the join exactly once
outside every loop lock. Taking it out is the one-shot point — the slot no longer reports an armed waiter, so
a one-shot native watch that has delivered cannot keep the loop polling for one it will never receive again.

With an owner-keyed registration the settlement is *deferred*: the item this call commits — or, when that close
refuses the commit, the closed item the close has already placed — publishes the cell on the owner's lane, so
clearing the slot at the take strands nothing: the cell's settlement is already committed to a lane the drain
reaches. Without a capability the join is published here, as the single completing thread always did, and its
attempt records the observation only when it wins. `value` is the watcher's terminal typed result — `.ok signum`
when it fired, `.error` for an accepted setup failure — or `.ok 0` for teardown; `disposition` says which. -/
private def resolveSignalWaiterOf
    (waiter : Std.Mutex (Option SignalWaiter))
    (outcome? : Option (Std.Mutex (Option SignalWaiterObservation)))
    (disposition : SignalWaitDisposition)
    (value : Except IO.Error Int) (armed? : Option LeanIn.Runtime.AtomicUInt64 := none) : IO Unit := do
  let taken ← waiter.atomically do
    let cur ← get
    set (none : Option SignalWaiter)
    match armed? with
    | some armed => LeanIn.Runtime.AtomicUInt64.storeRelease armed 0
    | none => pure ()
    pure cur
  match taken with
  | none => pure ()
  | some w =>
      if w.deferred then
        let item := Task.Item.ofIndexed none (fun i =>
          publishSignalWaiter w.signum w.cell w.route w.cancel outcome? disposition value i)
        w.deliver item
      else
        if ← Task.Join.resolveFirst? w.cell w.deliver value then
          w.cancel
          recordSignalWaiter outcome? w.signum disposition

/-- Decode one `EV_SIGNAL` record into the waiter's typed outcome. The established `(kind, conn, arg)` prefix
carries the result: `arg = 0` is a fired signal with the signum in `conn` (positive), `arg = 1` a failed
`uv_signal_init` and `arg = 2` a failed `uv_signal_start`, each with the signed status in `conn` (negative).
A signal watch never assigns a ticket, so any nonzero ticket, a non-positive signum, a non-negative failure
status or an unknown discriminator is a shim/Lean contract violation: the loop thread throws instead of
inventing a value. -/
private def decodeSignalEvent (conn arg : UInt32) (ticket : UInt64) : IO (Except IO.Error Int) := do
  if ticket != 0 then
    throw (IO.userError s!"Io: a signal event carried ticket {ticket}, which the watcher never assigns")
  match arg.toNat with
  | 0 =>
      let signum := signed conn
      if signum ≤ 0 then
        throw (IO.userError s!"Io: a signal event reported the non-positive signum {signum}")
      return .ok signum
  | 1 =>
      let status := signed conn
      if status ≥ 0 then
        throw (IO.userError s!"Io: a signal init failure carried the non-negative status {status}")
      return .error (← libuvError "uv_signal_init" status)
  | 2 =>
      let status := signed conn
      if status ≥ 0 then
        throw (IO.userError s!"Io: a signal start failure carried the non-negative status {status}")
      return .error (← libuvError "uv_signal_start" status)
  | op =>
      throw (IO.userError s!"Io: unknown signal event operation {op}")

/-- A foreign accept's registration request, drained on the owning carrier before its drive's idle test. The
request carries the accept's own completion cell and the push its continuation runs on, so the owner performs
the claim (registering the parked accept in the table it is about to inspect) and settles an immediate
outcome into that same cell. -/
private structure AcceptReg where
  listener : Listener
  cell : Task.Join (Except IO.Error Result)
  push : Task.Item → BaseIO Unit

/-- **The target-delivery gate.** A committed move reserves one slot before its result is handed to the caller;
`stopping` closes the gate to new reservations, and the stop path keeps the owner driving until every
outstanding reservation has been released. This is the lifecycle marker a delivery consults: a reserved
delivery is proof the target must stay live until it hands its result over. -/
private structure RehomeDeliveryGateState where
  /-- The loop has begun stopping: new deliveries are refused and the stop path drains the outstanding ones. -/
  stopping : Bool := false
  /-- Committed moves whose result is still being handed to the caller on this target. -/
  reservations : Nat := 0

/-- **One carrier's loop, both halves.** The native half is a shim context created by `npUvCtxNew`; the Lean
half is every piece of loop-scoped state that context's events need — the connection and operation table, the
stalled-read slots, the pending timers and the wheel that orders them, the signal waiter, and the token counter
a connection submitted on this loop is identified by. A loop belongs to one carrier thread: startup creates it
for that carrier, the carrier records itself with `bindOwner`, and then only that thread drives it (`driveOnce`),
schedules its timers, and tears it down (`shutdownAndFree`). Nothing here is shared with another carrier's loop,
and the default context's legacy state is untouched while the single-loop entry still uses it. -/
structure CarrierLoop where
  private mk ::
  /-- The shim context this loop drives (`0` is the default context). -/
  private handle : UInt64
  /-- The OS thread id of the carrier that bound the loop with `bindOwner`, and so the only thread that may
  drive it or free it. -/
  private owner : Std.Mutex (Option Nat)
  /-- The connection table this loop's events land in. A fresh loop starts with an empty one, so a signal
  completion has a dispatch route before any listener or client operation asks for a table. -/
  private tableRef : IO.Ref (Option (TableRef))
  /-- Stalled read slots, this loop's own, keyed by registration ticket. -/
  private stallRef : Std.Mutex StallRegistry
  /-- Timers carriers handed the loop, newest first, not yet taken into the wheel. The driver moves it into
  `wheel` under this same lock, and a retirement scans both under it. -/
  private timerPending : Std.Mutex (List WheelTimer)
  /-- The timing wheel, ordered on the deadline. The driver moves `timerPending` into it and takes due timers
  out; a retirement scan takes one timer out. Both hold `timerPending` first, so the move and the scan cannot
  miss each other. -/
  private wheel : Std.Mutex (Std.TreeMap Nat (Array WheelTimer))
  /-- The next wheel entry's identity. -/
  private timerNextId : IO.Ref Nat
  /-- The signal waiter registered on this loop's watcher. One watcher per loop; the caller serializes
  submissions. -/
  private signalWaiter : Std.Mutex (Option SignalWaiter)
  /-- The last terminal resolution/refusal of a signal waiter on this loop, read by the read-only observation
  after teardown. -/
  private signalWaiterOutcome : Std.Mutex (Option SignalWaiterObservation)
  /-- The next connect token submitted on this loop. -/
  private connectNext : IO.Ref UInt32
  /-- Completed bounded poll-and-dispatch passes the owner has run on this context. The monotone count is a
  lock-free atomic: the owner advance and the foreign-stopper retirement window read it without the loop's
  Lean mutex. It is also reported by the per-loop observation. -/
  private polls : LeanIn.Runtime.AtomicUInt64
  /-- The clock this loop's wheel reads: the live one until the first harness arm installs that clock's
  identity token and reading, after which the loop accepts deadlines only from that clock. A loop's wheel has
  one time base at a time, and a loop that has never been handed a harness deadline reads the live clock
  exactly as it always did. -/
  private wheelDomain : Std.Mutex WheelDomain
  /-- Whether new reads may still be admitted on this loop. `stop` clears it before it aborts or stops the
  context, so a read admission that holds it either finishes its native submission before teardown starts or is
  refused without submitting. -/
  private readGate : Std.Mutex Bool
  /-- The callback that ends this loop owner's executor park, or `none` before the runtime installs one. A
  native wake only ends the loop's own poll; an owner parked in the executor's condition variable needs this
  second wake. -/
  private ownerWake : Std.Mutex (Option (BaseIO Unit))
  /-- The owning executor's stop read, or `none` before the runtime installs one. `Runtime.Io.stop`
  consults it before retiring a carrier loop's table: a loop whose owner reports it is not stopping and
  whose table still carries an active pinned-group listener or a parked pinned-group accept is refused,
  because aborting that accept would push through the owner-only pinned route from a foreign thread. Loops
  created outside the carrier-start path (`runFresh`/`runOn`/`withCarrierLoop`) install no read. -/
  private ownerStopping : Std.Mutex (Option (IO Bool))
  /-- Foreign accept registrations posted to this loop. The owner drains it before its drive's idle test, so
  the claim and the owner's obligation to poll the listener are one ordered step on the owner's thread.
  Newest first: a registration is a prepend, and both the drive's drain and teardown's cleanup reverse once,
  so registration order is admission order. -/
  private acceptQueue : Std.Mutex (Option (List AcceptReg))
  /-- The outcome of this loop's native free, `none` until it settles: `some (.ok ())` when `npUvCtxFree`
  reported success, and `some (.error e)` when it was refused or threw. The registry entry is dropped before
  that free, so a step that saw this loop's entry disappear waits here for both the closure and its outcome; a
  refused free is not proof that the handles closed, so the failure stays recorded instead of being masked. -/
  private nativeFreeGate : Std.Mutex (Option (Except IO.Error Unit))
  /-- The condition `nativeFreeGate` notifies, so a waiter blocks instead of polling. -/
  private nativeFreeCv : Std.Condvar
  /-- The target-delivery gate: whether the loop has begun stopping, and how many committed moves still hold a
  delivery reservation on it. A delivery that still sees this loop registered but stopping decides liveness
  from the reservation it holds; only the free outcome then proves the loop gone. -/
  private rehomeDeliveryGate : Std.Mutex RehomeDeliveryGateState
  /-- The condition notified when a delivery reservation is released, so a stop path waiting on the gate can
  observe the last release. -/
  private rehomeDeliveryCv : Std.Condvar
  /-- Lock-free mirrors of per-loop state, each updated under the mutex of the state it mirrors and read
  with acquire loads: the bound owner tid (`0` while unbound), whether a foreign accept is queued, the
  number of live stall slots, whether a harness clock has been installed, whether `timerPending` is nonempty,
  whether `wheel` is nonempty, and whether a signal waiter is armed. -/
  private boundOwner        : LeanIn.Runtime.AtomicUInt64
  private acceptPending     : LeanIn.Runtime.AtomicUInt64
  private stallArmed        : LeanIn.Runtime.AtomicUInt64
  private harnessArmed      : LeanIn.Runtime.AtomicUInt64
  private timerPendingArmed : LeanIn.Runtime.AtomicUInt64
  private wheelArmed        : LeanIn.Runtime.AtomicUInt64
  private signalWaiterArmed : LeanIn.Runtime.AtomicUInt64
  /-- Whether a direct-view connection has ever armed the native direct slot table on this loop. `driveOnce`
  skips the direct poll admission entirely while this is zero; an owner direct registration stores one release,
  and the poll clears it before invoking due callbacks when no direct slot remains live. -/
  private directArmed       : LeanIn.Runtime.AtomicUInt64

/-- Build a loop record around a native context handle, owned by `owner`. -/
private def CarrierLoop.create (handle : UInt64) (owner : Option Nat) : IO CarrierLoop := do
  let ownerRef ← Std.Mutex.new owner
  let table ← TableRef.new
  let tableRef ← IO.mkRef (some table : Option (TableRef))
  let stallRef ← Std.Mutex.new (Std.TreeMap.empty : StallRegistry)
  let timerPending ← Std.Mutex.new ([] : List WheelTimer)
  let wheel ← Std.Mutex.new (Std.TreeMap.empty : Std.TreeMap Nat (Array WheelTimer))
  let timerNextId ← IO.mkRef (0 : Nat)
  let signalWaiter ← Std.Mutex.new (none : Option SignalWaiter)
  let signalWaiterOutcome ← Std.Mutex.new (none : Option SignalWaiterObservation)
  let connectNext ← IO.mkRef (1 : UInt32)
  let polls ← LeanIn.Runtime.AtomicUInt64.new 0
  let wheelDomain ← Std.Mutex.new ({} : WheelDomain)
  let readGate ← Std.Mutex.new true
  let ownerWake ← Std.Mutex.new (none : Option (BaseIO Unit))
  let ownerStopping ← Std.Mutex.new (none : Option (IO Bool))
  let acceptQueue ← Std.Mutex.new (some [] : Option (List AcceptReg))
  let nativeFreeGate ← Std.Mutex.new (none : Option (Except IO.Error Unit))
  let nativeFreeCv ← Std.Condvar.new
  let rehomeDeliveryGate ← Std.Mutex.new ({} : RehomeDeliveryGateState)
  let rehomeDeliveryCv ← Std.Condvar.new
  let boundOwner ← LeanIn.Runtime.AtomicUInt64.new ((owner.getD 0).toUInt64)
  let acceptPending ← LeanIn.Runtime.AtomicUInt64.new 0
  let stallArmed ← LeanIn.Runtime.AtomicUInt64.new 0
  let harnessArmed ← LeanIn.Runtime.AtomicUInt64.new 0
  let timerPendingArmed ← LeanIn.Runtime.AtomicUInt64.new 0
  let wheelArmed ← LeanIn.Runtime.AtomicUInt64.new 0
  let signalWaiterArmed ← LeanIn.Runtime.AtomicUInt64.new 0
  let directArmed ← LeanIn.Runtime.AtomicUInt64.new 0
  return { handle := handle, owner := ownerRef, tableRef := tableRef, stallRef := stallRef
           timerPending := timerPending, wheel := wheel, timerNextId := timerNextId
           signalWaiter := signalWaiter, signalWaiterOutcome := signalWaiterOutcome
           connectNext := connectNext, polls := polls, wheelDomain := wheelDomain, readGate := readGate
           ownerWake := ownerWake, ownerStopping := ownerStopping, acceptQueue := acceptQueue
           nativeFreeGate := nativeFreeGate, nativeFreeCv := nativeFreeCv
           rehomeDeliveryGate := rehomeDeliveryGate, rehomeDeliveryCv := rehomeDeliveryCv
           boundOwner := boundOwner, acceptPending := acceptPending, stallArmed := stallArmed
           harnessArmed := harnessArmed, timerPendingArmed := timerPendingArmed
           wheelArmed := wheelArmed, signalWaiterArmed := signalWaiterArmed
           directArmed := directArmed }

/-- **A loop with no owner yet**, for the carrier startup path: startup creates one per carrier before the
carrier thread runs; that thread runs its start hook, records its own id, and only then records itself with
`bindOwner`. Nothing drives the loop before that call.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.newUnbound : IO CarrierLoop := do
  let handle ← npUvCtxNew
  if handle == 0 then
    throw (.userError "Io.CarrierLoop.newUnbound: the shim refused to create a loop context")
  return (← CarrierLoop.create handle none)

/-- Record the calling carrier as `l`'s owner. A loop has one owner; a second carrier claiming it is an error
rather than a quiet takeover. The native owner record is published by the bind, and the Lean owner only after
that succeeds; a failed bind (a freed or sealed context, one already bound to another thread, or a record that
could not be allocated) leaves both unpublished.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.bindOwner (l : CarrierLoop) : IO Unit := do
  let tid := (← IO.getTID).toNat
  l.owner.atomically do
    let cur ← get
    match cur with
    | some other =>
        unless other == tid do
          throw (.userError
            s!"Io.CarrierLoop.bindOwner: the loop already belongs to carrier thread {other}, not {tid}")
    | none =>
        let bound ← liftM (npUvCtxBindOwner l.handle)
        unless bound == 1 do
          throw (.userError
            s!"Io.CarrierLoop.bindOwner: the shim refused to bind the loop to carrier thread {tid}")
        set (some tid)
        LeanIn.Runtime.AtomicUInt64.storeRelease l.boundOwner tid.toUInt64

/-- **A loop of the calling thread's own**: a fresh shim context, owned by this carrier, with empty Lean state.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.new : IO CarrierLoop := do
  let l ← CarrierLoop.newUnbound
  l.bindOwner
  return l

/-- The native context handle this loop drives, for a caller that must name it. -/
def CarrierLoop.nativeHandle (l : CarrierLoop) : UInt64 := l.handle

/-- The carrier thread that owns this loop, when it has one.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def CarrierLoop.ownerTid? (l : CarrierLoop) : IO (Option Nat) := l.owner.atomically do pure (← get)

/-- **Read-only observation of this loop's direct single-owner raw path.** Returns `(directHits, fallbacks)`.
`directHits` counts each raw operation that registered in the loop's owner-only direct slot table: a call to
`recvRaw`, `recvStallRaw`, `sendRaw` or `sendAllRaw` on a direct-view `Conn` from its owning loop thread with a
free direction slot whose direct registration was accepted. `fallbacks` counts each raw leaf invocation on a
direct-view `Conn` that instead took the general ticketed path: a cross-thread call, an occupied direction slot,
a withdrawable or timeout/control form kept on the general path, or a call that could not resolve the owning
loop (a call whose loop native context is already gone has no counter left to update). A direct registration or
submission refusal handled inline is not a fallback. Both counters are per-loop relaxed atomics, never change a
decision, and are read-only; `closeRaw` is already synchronous and does not register or count.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def CarrierLoop.directOpCounts (l : CarrierLoop) : IO (Nat × Nat) := do
  let payload ← npCtxDirectCounts l.handle
  if payload.size != 16 then
    throw (IO.userError
      s!"Io.CarrierLoop.directOpCounts: the shim returned {payload.size} bytes, expected 16")
  let word (off : Nat) : UInt64 :=
    let b (i : Nat) : UInt64 := (payload[off + i]!).toNat.toUInt64
    b 0 ||| (b 1 <<< 8) ||| (b 2 <<< 16) ||| (b 3 <<< 24) |||
      (b 4 <<< 32) ||| (b 5 <<< 40) ||| (b 6 <<< 48) ||| (b 7 <<< 56)
  return ((word 0).toNat, (word 8).toNat)

/-- The reading this loop's wheel compares deadlines against: the harness clock's virtual instant when one
has been installed here, and the live monotone reading otherwise. -/
private def CarrierLoop.wheelNow (l : CarrierLoop) : IO Nat := do
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.harnessArmed) == 0 then
    IO.monoNanosNow
  else
    let d ← l.wheelDomain.atomically do pure (← get)
    match d.harness with
    | some (_, now) => now
    | none          => IO.monoNanosNow

/-- How many completed bounded poll-and-dispatch passes this loop's owner has run on its context
(`np_uv_ctx_run_nowait` or `np_uv_ctx_run_once_timeout`, each counted after its dispatch pass). The
foreign-stopper retirement window reads this completed count, so one advance means the wake's dispatch
pass has finished; it is also reported by the per-loop observation.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def CarrierLoop.pollCount (l : CarrierLoop) : IO Nat := do
  pure (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.polls).toNat

/-- The last terminal signal-waiter resolution or refusal this loop recorded, for the read-only per-loop
observation. Read-only: it changes no loop state and no decision reads it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def CarrierLoop.signalWaiterObservation (l : CarrierLoop) : IO (Option SignalWaiterObservation) :=
  l.signalWaiterOutcome.atomically do pure (← get)

/-- Count one completed poll-and-dispatch pass of the owner: the increment happens after the native poll
and the dispatch of the events it recorded, so the completed count the foreign-stopper retirement
window reads cannot precede that dispatch. The loop owner is the single writer of `polls`, and the
acquire-load/release-store pair publishes the completed poll/dispatch state to the acquire readers
(the foreign-stopper retirement window and `pollCount`); that pair is valid only under this
single-writer invariant. -/
private def CarrierLoop.notePoll (l : CarrierLoop) : IO Unit := do
  let cur ← LeanIn.Runtime.AtomicUInt64.loadAcquire l.polls
  LeanIn.Runtime.AtomicUInt64.storeRelease l.polls (cur + 1)

/-- The carrier-loop registry, in two views kept under one lock. `byThread` holds each carrier thread's current
loop: a step that schedules a timer or watches a signal looks its own loop up there, and a thread with no entry
uses the default context, which is what keeps the single-loop entry's behavior unchanged. `byHandle` holds every
live loop keyed by its native context handle, so a loop stays discoverable by the handle other work names — a
connection's owning loop, or a context the public free is asked to settle — until its own native teardown
succeeds. A thread's second loop replaces its `byThread` entry, while both loops stay in `byHandle`. -/
private structure CarrierLoopRegistry where
  /-- Each carrier thread's current loop. A thread has at most one. -/
  byThread : List (Nat × CarrierLoop) := []
  /-- Every live carrier loop, keyed by its native context handle. -/
  byHandle : List (UInt64 × CarrierLoop) := []
  deriving Inhabited, Nonempty

private initialize carrierLoops : Std.Mutex CarrierLoopRegistry ←
  Std.Mutex.new ({} : CarrierLoopRegistry)

/-- **Install the callback that ends this loop owner's executor park.** The runtime installs it where it creates
the loop for a known executor; re-installing replaces it. A loop with no installed wake can still be woken out
of its own native poll, but an owner parked in the executor's condition variable is reached only through this
callback.

This is an internal runtime implementation helper — the owner-wake bridge `Runtime.Basic` installs into — not
supported consumer-facing API; its shape carries no downstream stability guarantee.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.installOwnerWake (l : CarrierLoop) (wake : BaseIO Unit) : IO Unit :=
  l.ownerWake.atomically do set (some wake)

/-- **Install the owning executor's stop read for this loop.** The carrier-start path installs it where it
creates the loop for a known executor; re-installing replaces it. `Runtime.Io.stop` evaluates it before
retiring a carrier loop's table, so a loop whose owning executor has not begun stopping refuses the stop when
its table still carries an active pinned-group listener or parked pinned accept — the supported order stops
the executor first. A loop with no installed read is not treated as executor-owned by that preflight.

This is an internal runtime implementation helper — the owner-stopping bridge `Runtime.Basic` installs into —
not supported consumer-facing API; its shape carries no downstream stability guarantee.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.installOwnerStopping (l : CarrierLoop) (stopping : IO Bool) : IO Unit :=
  l.ownerStopping.atomically do set (some stopping)

/-- **End both polls an idle owner of this loop can be sitting in**: the loop's own native poll and, when the
runtime installed it, the executor park that the native wake does not reach. This is deliberately separate from
`wakeCarrierLoops`: that wake runs from the executor's own carrier-wake hook, and calling an installed executor
push from there would recurse through the same hook.

This is an internal helper local to `Runtime.Io` — this module's targeted owner wake — not supported
consumer-facing API; its shape carries no downstream stability guarantee.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def wakeCarrierLoop (l : CarrierLoop) : BaseIO Unit := do
  npUvCtxWheelWake l.handle
  let wake ← l.ownerWake.atomically do pure (← get)
  match wake with
  | some w => w
  | none   => pure ()

/-- **Record the outcome of this loop's native context free.** Idempotent and error-aware: `shutdownAndFree`
runs it in a `finally` around the synchronous `npUvCtxFree`, so a refused or throwing free still releases every
waiter, and the recorded outcome carries the failure instead of being masked by the release. The first outcome
wins; a repeated settlement leaves it unchanged. -/
private def CarrierLoop.markNativeFree (l : CarrierLoop) (outcome : Except IO.Error Unit) : IO Unit :=
  l.nativeFreeGate.atomically do
    match ← get with
    | none =>
        set (some outcome)
        l.nativeFreeCv.notifyAll
    | some _ => pure ()

/-- **Wait for this loop's native context free and report its outcome.** Only a loop whose registry entry is
gone waits here, and `forgetCarrierLoop` — which alone drops that entry — is called only by
`CarrierLoop.shutdownAndFree`, which always reaches `markNativeFree` in a `finally`; the wait therefore cannot
hang on a loop that was never torn down. `.error` means the free was refused or failed, so the loop's handles are
not proven closed and the caller must report that failure rather than a closure. -/
private def CarrierLoop.awaitNativeFree (l : CarrierLoop) : IO (Except IO.Error Unit) :=
  l.nativeFreeGate.atomicallyOnce l.nativeFreeCv
    (pred := do return (← get).isSome)
    (k := do return (← get).getD (.ok ()))

/-- **Reserve one committed move's delivery on this target.** Atomic reject-or-increment: once the loop has
begun stopping the reservation is refused, and the caller follows close-before-refusal instead of delivering. -/
private def CarrierLoop.reserveRehomeDelivery (l : CarrierLoop) : IO Bool := do
  l.rehomeDeliveryGate.atomically do
    let s ← get
    if s.stopping then
      return false
    set { s with reservations := s.reservations + 1 }
    return true

/-- Release one delivery reservation and notify the gate's condition so a stop drain can observe the last
release. -/
private def CarrierLoop.releaseRehomeDelivery (l : CarrierLoop) : IO Unit := do
  l.rehomeDeliveryGate.atomically do
    let s ← get
    if s.reservations > 0 then
      set { s with reservations := s.reservations - 1 }
    l.rehomeDeliveryCv.notifyAll

/-- Resolution counts of loop contexts that have been released: `(started, late)`. A context's counters live in
the context and disappear with it, so the native release returns its final counts — read after the teardown's
close callbacks and before the context's storage is released — and a successful release folds them in here, in
the same critical section that removes the loop from the handle view — the lock `resolveStats` reads both halves
under. A before/after delta then still sees a lookup that started and completed before its loop was released,
and a callback the teardown itself ran is counted rather than lost with the context. -/
private initialize retiredResolve : Std.Mutex (Nat × Nat) ← Std.Mutex.new (0, 0)

/-- Record `l` as the calling carrier's loop and as a live loop keyed by its native handle. A thread has at
most one current loop; registering a second replaces the first in the thread view, while the first stays live in
the handle view until its own release succeeds.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def registerCarrierLoop (l : CarrierLoop) : IO Unit := do
  let tid := (← IO.getTID).toNat
  carrierLoops.atomically do
    let reg ← get
    set ({ byThread := reg.byThread.filter (fun p => p.1 != tid) ++ [(tid, l)],
           byHandle := reg.byHandle.filter (fun p => p.1 != l.nativeHandle) ++
             [(l.nativeHandle, l)] } : CarrierLoopRegistry)

/-- Remove `l` from a registry snapshot: always from the handle view, and from the thread view only where that
entry still names `l` — a newer loop registered on the same thread stays. Reports whether the handle entry was
present; only a present entry's counters were part of the active reading and so belong in the retired totals. -/
private def forgetCarrierLoop (reg : CarrierLoopRegistry) (l : CarrierLoop) :
    CarrierLoopRegistry × Bool :=
  let (removed, rest) := reg.byHandle.partition (fun p => p.1 == l.nativeHandle)
  ({ byThread := reg.byThread.filter (fun p => p.2.nativeHandle != l.nativeHandle),
     byHandle := rest }, !removed.isEmpty)

/-- **Release `l`'s native context and update the registry.** The native release runs while the registry lock is
held, so no reader — `resolveStats`' native counter reads, a wheel wake, or a handle lookup — can observe the
loop as registered after its context is gone. The release returns the context's final resolution counters, read
after the teardown's close callbacks have run and before its storage is released, so a callback the free itself
ran is not lost. A release that returns 1 removes `l` from the handle view (and from the thread view only where
that entry still names it) and folds those counters into the retired totals; a release that returns 0 — a
wrong-owner refusal or a partial teardown — retires nothing, keeps both views and the active counters in place,
and contributes no counters, so the context stays findable and retryable and a later complete release counts the
whole final total exactly once. -/
private def releaseCarrierLoop (l : CarrierLoop) : IO UInt32 := do
  let result ← carrierLoops.atomically do
    let payload ← liftM (npUvCtxFreeNative l.handle)
    let released := decodeCtxFree payload
    if released.status == 1 then
      let (reg, removed) := forgetCarrierLoop (← get) l
      set reg
      if removed then
        liftM (retiredResolve.atomically (m := IO) do
          let (s, la) ← get
          set (s + released.started.toNat, la + released.late.toNat))
    return released.status
  if result == 1 then
    listenerLoopRef.atomically do
      let cur : Option (UInt64 × Nat) ← get
      match cur with
      | some (handle, _) => if handle == l.nativeHandle then set (none : Option (UInt64 × Nat))
      | none => pure ()
  return result

/-- The calling thread's carrier loop, or `none` on a thread with no loop of its own. -/
private def currentCarrierLoop? : IO (Option CarrierLoop) := do
  let tid := (← IO.getTID).toNat
  let reg ← carrierLoops.atomically do pure (← get)
  return (reg.byThread.find? (fun p => p.1 == tid)).map (fun p => p.2)

/-- The registered carrier loop whose native context is `ctx`, if any. The handle view covers every live loop,
including one whose owner thread has since registered a newer loop, so a context named by a connection — or by
the public free — always resolves to its own Lean state (stall slots, wheel domain) instead of being mistaken
for one that has already been released. -/
private def carrierLoopForCtx? (ctx : UInt64) : IO (Option CarrierLoop) := do
  let reg ← carrierLoops.atomically do pure (← get)
  return (reg.byHandle.find? (fun p => p.1 == ctx)).map (fun p => p.2)

/-- **Internal plan bridge for the direct-view construction.** Internal runtime plumbing, not consumer API: a
pure thunk whose `run` privately computes every qualification from the connection's implementation and the
current loop state, returning `some` direct view only when the connection is carrier-context-bound, not pinned,
has no owner lane, has an empty delivery route, belongs to the calling thread's current loop, and that loop is
not stopping. -/
structure DirectViewPlan where
  /-- Execute the qualification check and build the direct view, or `none` to keep an ordinary connection. -/
  run : IO (Option Conn)

/-- Build the qualification-and-view thunk for the connection `c`. Internal plumbing for
`Runtime.serveSingleOwner` and for `Runtime.serveShared` qualification; not a consumer effect verb, and
callers cannot supply qualification or obtain a direct `Conn` unchecked. -/
def directViewPlan (c : Conn) (onThrow : IO.Error → IO Unit) : DirectViewPlan :=
  ⟨do
    let ci := c.toImpl
    if ci.ctx == 0 || ci.pinned || ci.owner.isSome then
      pure none
    else
      match ← routeCellAcquire ci.route with
      | some _ => pure none
      | none =>
          match ← currentCarrierLoop? with
          | none => pure none
          | some l =>
              if l.nativeHandle != ci.ctx then
                pure none
              else
                match ← l.ownerTid? with
                | none => pure none
                | some tid =>
                    let here := (← IO.getTID).toNat
                    if here != tid then
                      pure none
                    else
                      if ← l.readGate.atomically do pure (← get) then
                        let arm : BaseIO Unit := LeanIn.Runtime.AtomicUInt64.storeRelease l.directArmed 1
                        pure (some (connDirectView ci (some tid) onThrow arm))
                      else
                        pure none⟩

/-- Whether a loop is still the current loop of some carrier thread's registry entry - the entry that names the
owner which would drive it. A loop displaced from the thread registry (a second loop registered from the same
thread) has no resolvable owner even when `byHandle` still finds it, which is the state a displaced listener's
foreign accept must refuse. -/
private def carrierLoopCurrentForOwner (ctx : UInt64) : IO Bool := do
  if ctx == 0 then return true
  let reg ← carrierLoops.atomically do pure (← get)
  return reg.byThread.any (fun p => p.2.nativeHandle == ctx)

/-- **The failure a connection operation reports when the loop that owns it has been released.** A connection
records the native context that accepted it; the registry is what maps that handle to the loop's Lean state. Once
`CarrierLoop.shutdownAndFree` has forgotten the entry and freed the context, a later operation has no loop to
submit on. The runtime's `IO.Error` channel has no closed constructor, so this is one fixed `userError` message:
`isLoopGone` recognises it, and a transport maps it to its own closed outcome, because a handle whose loop is gone
behaves as a closed handle. -/
def loopGoneMessage : String := "Io: the connection's carrier loop is no longer registered"

/-- The `IO.Error` form of `loopGoneMessage`, so every refusal site reports the same failure. -/
def loopGoneError : IO.Error := .userError loopGoneMessage

/-- The listener's form of the loop-gone refusal: an accept whose listener's carrier loop is displaced from the
thread registry has no owner that would drive it, and it names the listener rather than a connection. -/
def listenerLoopGoneMessage : String := "Io: the listener's carrier loop is no longer registered"

/-- The `IO.Error` form of `listenerLoopGoneMessage`. -/
def listenerLoopGoneError : IO.Error := .userError listenerLoopGoneMessage

/-- **The failure an operation reports when its carrier loop has been released or stopped before it can
submit.** A released carrier loop reports `loopGoneError` instead; a close attempt records that canonical refusal
and each caller maps it to its own contract, while an ordinary close keeps reporting this stopped-loop refusal. -/
def stoppedLoopMessage : String :=
  "Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop"

/-- The `IO.Error` form of `stoppedLoopMessage`, so every stopped-loop refusal site reports the same failure. -/
def stoppedLoopError : IO.Error := .userError stoppedLoopMessage

/-- **The refusal `Runtime.Io.stop` reports for a wrong pinned-group teardown order.** An executor-owned
carrier loop that still has an active pinned-group listener or parked pinned-group accept reports the
attempted operation, the observed state, and the supported order: stop the owning executor first, then the
I/O loop. -/
def stopPinnedGroupOrderMessage : String := "Runtime.Io.stop: an executor-owned carrier loop still has an active pinned-group listener or parked pinned-group accept and its owning executor has not stopped; stop the owning executor first with Sched.Executor.stop (or Carriers.stop), then call Runtime.Io.stop; pinned-group teardown order: executor.stop then Io.stop"

/-- The `IO.Error` form of `stopPinnedGroupOrderMessage`, so every wrong-order refusal reports the same
catchable failure. -/
def stopPinnedGroupOrderError : IO.Error := .userError stopPinnedGroupOrderMessage

/-- Whether `e` is the dead-loop refusal. The runtime has no closed constructor on `IO.Error`, so the fixed
message above is the identity a transport classifies on. -/
def isLoopGone (e : IO.Error) : Bool :=
  match e with
  | .userError m => m == loopGoneMessage
  | _ => false

/-- Whether `e` is the stopped-loop refusal. -/
def isStoppedLoop (e : IO.Error) : Bool :=
  match e with
  | .userError m => m == stoppedLoopMessage
  | _ => false

/-- **End a native park on every live carrier's loop.** An executor push from a thread that owns no carrier loop
notifies the executor's own park but cannot reach a carrier that is parked in its loop's bounded poll, and that
carrier may be the one that will run the pushed item one loop-iteration earlier. The handle view names every live
loop — a displaced one included, so it cannot be stranded. The handles are snapshotted under the registry lock
and the lock is released before any native wake runs, so a wake holds no registry lock while it waits on a loop's
own lock. A loop released after the snapshot has already left the registry; its stale handle is refused inertly
by the shim's native handle admission, which sends nothing after the async handle closes, and every other
snapshotted loop is still woken. The default context is not in this registry: a caller that must reach it too
composes this with `npUvWheelWake` (`Runtime.wakeOwnerLoops`).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def wakeCarrierLoops : BaseIO Unit := do
  let handles ← carrierLoops.atomically do
    let reg ← get
    return reg.byHandle.map (fun p => p.2.nativeHandle)
  for h in handles do
    npUvCtxWheelWake h

/-- **Wake one carrier loop if its native context is still registered.** Unlike `wakeCarrierLoops`, which
snapshots handles under the registry lock and releases it before native wakes, this targeted helper keeps the
lookup and native wake in one critical section with `releaseCarrierLoop`'s removal: a loop whose context has
been released is never passed to the native wheel wake, and a loop still present is woken before any later free
can start. Only this loop is woken; other registered loops are untouched.
This is an internal helper local to `Runtime.Io` — the registry-guarded targeted wake — not supported
consumer-facing API; its shape carries no downstream stability guarantee.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def _root_.LeanIn.Runtime.wakeCarrierLoopIfRegistered (l : CarrierLoop) : BaseIO Unit :=
  carrierLoops.atomically do
    match (← get).byHandle.find? (fun p => p.1 == l.nativeHandle) with
    | some _ => npUvCtxWheelWake l.nativeHandle
    | none   => pure ()

/-- The owner refusal `CarrierLoop` operations report on a thread other than the loop's bound owner. -/
def carrierLoopOwnerRefusedMessage (owner here : Nat) : String :=
  s!"Io.CarrierLoop: a loop is driven only by its owning carrier thread ({owner}), not {here}; drive it on its owner thread inside Runtime.withCarrierLoop with Runtime.runOn"

/-- Refuse a drive from a thread other than the loop's owner. A shim context is driven on one thread
(`c/netuv.c:26-34`), so a second driver would race the owner rather than widen it. -/
private def CarrierLoop.requireOwner (l : CarrierLoop) : IO Unit := do
  let cached := (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.boundOwner).toNat
  if cached != 0 then
    let here := (← IO.getTID).toNat
    unless here == cached do
      throw (.userError (carrierLoopOwnerRefusedMessage cached here))
  else
    let owner ← l.owner.atomically do pure (← get)
    match owner with
    | none => pure ()
    | some tid =>
        let here := (← IO.getTID).toNat
        unless here == tid do
          throw (.userError (carrierLoopOwnerRefusedMessage tid here))

/-- Allocate the next connect token on this loop. A token names the waiter of one connect submitted on the
loop, so two loops cannot consume each other's token space.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def CarrierLoop.nextToken (l : CarrierLoop) : IO UInt32 := do
  l.connectNext.modifyGet fun n => (n, n + 1)

/-- **Watch a signal on this loop**, resolving `cell` through the loop's own waiter when the watcher reports its
result. One watcher per loop: the caller submits the next watch after the earlier one has resolved, and an
overlapping submission is not supported. A submission the shim refuses is a setup error here, and the recorded
waiter is withdrawn so a later teardown cannot settle a cell whose watch was never queued.

A step that carries an owner-keyed close capability registers that settlement before the watch can park: the
stop section places the closed item on the owner's lane, so a waiter still armed when the executor closes keeps
its typed teardown result and its continuation instead of losing it to a push the close refuses. A close that
already took its registrations settles this wait immediately, on the registering step, rather than parking on a
lane no drain will reach. A step without that capability resolves through `push`, the route the calling entry
supplied. -/
private def CarrierLoop.signalWatch (l : CarrierLoop) (ctx : Task.Ctx) (signum : Nat)
    (repeating : Bool) (cell : Task.Join (Except IO.Error Int))
    (push : Task.Item → BaseIO Unit) : IO Unit := do
  let outcome? := some l.signalWaiterOutcome
  match ctx.ownerStop with
  | some cap =>
      let closedItem : Task.Item :=
        Task.Item.ofIndexed none (fun i =>
          publishSignalWaiter signum cell ctx.routeAt (pure ()) outcome? .refused (.ok 0) i)
      match ← Sched.Executor.OwnerStop.register cap closedItem with
      | some id =>
          let entry : SignalWaiter :=
            { signum := signum, cell := cell, deferred := true, route := ctx.routeAt
              deliver := fun it => do
                let _ ← Sched.Executor.OwnerStop.commit cap id it
                pure ()
              cancel := Sched.Executor.OwnerStop.cancel cap id }
          l.signalWaiter.atomically do
            set (some entry)
            LeanIn.Runtime.AtomicUInt64.storeRelease l.signalWaiterArmed 1
          let ok ← npUvCtxSignalWatch l.handle signum.toUInt32 (if repeating then 1 else 0)
          unless ok == 1 do
            l.signalWaiter.atomically do
              set (none : Option SignalWaiter)
              LeanIn.Runtime.AtomicUInt64.storeRelease l.signalWaiterArmed 0
            Sched.Executor.OwnerStop.cancel cap id
            throw (.userError "Io.CarrierLoop.signalWatch: the shim refused the signal watch")
      | none =>
          if ← Task.Join.resolveFirst? cell ctx.resumeShared (.ok 0) then
            recordSignalWaiter outcome? signum .refused
  | none =>
      let entry : SignalWaiter :=
        { signum := signum, cell := cell, deferred := false, route := ctx.routeAt
          deliver := push, cancel := pure () }
      l.signalWaiter.atomically do
        set (some entry)
        LeanIn.Runtime.AtomicUInt64.storeRelease l.signalWaiterArmed 1
      let ok ← npUvCtxSignalWatch l.handle signum.toUInt32 (if repeating then 1 else 0)
      unless ok == 1 do
        l.signalWaiter.atomically do
          set (none : Option SignalWaiter)
          LeanIn.Runtime.AtomicUInt64.storeRelease l.signalWaiterArmed 0
        throw (.userError "Io.CarrierLoop.signalWatch: the shim refused the signal watch")

/-- Retire one timer of this loop by identity. Used by the scheduler that armed it.

The timer moves from `timerPending` into the wheel under the driver's hand-off, and this scan holds the same
`timerPending` lock across both halves, so it cannot miss a timer the driver is moving. A timer still queued or
wheeled is removed here before its `onCancel` runs — a throwing continuation therefore cannot leave the timer
behind for a later sweep — and a timer the driver has already taken as due is the driver's to fire or cancel by
its token.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def CarrierLoop.liveCancelTimer (l : CarrierLoop) (id : Nat) : IO Unit := do
  let (takenPending, takenWheel) ← l.timerPending.atomically do
    let ts ← get
    let (pending, rest) := ts.partition (·.id == id)
    set rest
    LeanIn.Runtime.AtomicUInt64.storeRelease l.timerPendingArmed
      (if rest.isEmpty then (0 : UInt64) else 1)
    let scan : IO (Array WheelTimer) := l.wheel.atomically do
      let w ← get
      let mut hit : Array WheelTimer := #[]
      let mut w' : Std.TreeMap Nat (Array WheelTimer) := Std.TreeMap.empty
      for (d, ts) in w.toList do
        let (mine, rest) := ts.partition (·.id == id)
        hit := hit ++ mine
        unless rest.isEmpty do w' := w'.insert d rest
      set w'
      LeanIn.Runtime.AtomicUInt64.storeRelease l.wheelArmed
        (if w'.size == 0 then (0 : UInt64) else 1)
      return hit
    let wheeled ← liftM scan
    return (pending, wheeled)
  for t in takenPending ++ takenWheel.toList do t.onCancel

/-- **Arm one live timer on this loop and return the call that retires it.** The returned call names this loop
and this timer's identity, so retirement reaches the same pending/wheel pair and never reselects a loop by the
calling thread. A loop a harness clock drives orders every deadline in its wheel against that clock's virtual
reading, so a live deadline here would be compared against a number it was never measured on. The arm is
refused loudly, before anything is queued; a loop with no harness clock keeps its ordinary live path.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def CarrierLoop.liveScheduleCancel (l : CarrierLoop) (deadline : Nat) (cancel : Task.Cancel)
    (fire onCancel : IO Unit) : IO (IO Unit) := do
  let id ← l.timerNextId.modifyGet fun n => (n, n + 1)
  l.wheelDomain.atomically do
    let d ← get
    match d.harness with
    | some _ =>
        throw (.userError
          "Io.CarrierLoop.liveScheduleCancel: this loop's wheel is driven by a harness clock; a live deadline cannot be armed on it")
    | none =>
        l.timerPending.atomically do
          modify ({ id, deadline, cancel, fire, onCancel } :: ·)
          LeanIn.Runtime.AtomicUInt64.storeRelease l.timerPendingArmed 1
  npUvCtxWheelWake l.handle
  return (l.liveCancelTimer id : IO Unit)

/-! ### Per-delivery signal watchers

The parallel per-delivery watcher family sits beside the legacy single-waiter path and shares none of its
state. Each arm allocates a fresh shim slot for exactly one delivery; the loop's dispatch settles the
slot's one-shot cell and releases the slot. Watchers are placed on the calling thread's carrier loop, or
on the default context for a thread with no loop, and the registry is keyed by the native context handle
so each loop's events serve only the watchers armed on that loop (N watchers on one signal all observe
the same delivery). A re-arm is simply a new arm. -/

/-- Create one per-delivery signal watcher slot on `ctx` (`0` is the default context) for `signum` and
return its nonzero token, or `0` when the context cannot accept it or its slot table is full. The slot
holds no native handle until `npUvCtxSignalWatcherStart`. -/
@[extern "np_uv_ctx_signal_watcher_new"] private opaque npUvCtxSignalWatcherNew (ctx : UInt64)
  (signum : UInt32) : IO UInt64

/-- Queue the start of the per-delivery watcher `token` on `ctx`; `1` queued, `0` refused (an unknown token
on this context, or the loop refused the submission). The native outcome arrives as event kind 22 under
`token`: `arg = 0` delivered with the signum in `conn`, `arg = 1` failed `uv_signal_init`, `arg = 2` failed
`uv_signal_start`; a failure carries its signed negative status in `conn`. -/
@[extern "np_uv_ctx_signal_watcher_start"] private opaque npUvCtxSignalWatcherStart (ctx : UInt64)
  (token : UInt64) : IO UInt32

/-- Queue the retirement of `token`'s native watcher before a delivery; `1` queued, `0` refused. -/
@[extern "np_uv_ctx_signal_watcher_stop"] private opaque npUvCtxSignalWatcherStop (ctx : UInt64)
  (token : UInt64) : IO UInt32

/-- Queue the release of `token`'s shim slot and the close of its stopped handle; `1` queued, `0` refused. -/
@[extern "np_uv_ctx_signal_watcher_free"] private opaque npUvCtxSignalWatcherFree (ctx : UInt64)
  (token : UInt64) : IO UInt32

/-- **Raise `signum` on the calling thread** through C `raise()`. The return follows `raise()`'s own
convention: **`0` means success** and a nonzero value means the raise failed — the OPPOSITE of the watcher
family's `1` = queued/ok, so a caller must test `== 0` for success and never `== 1`. -/
@[extern "np_uv_raise"] opaque npUvRaise (signum : UInt32) : IO UInt32

/-- One armed per-delivery watcher's registry entry: its signal, the one-shot cell its delivery or typed
setup failure settles, and the shared route that resolves a parked awaiter onto its carrier. -/
private structure SignalWatcherEntry where
  signum : Nat
  cell : Task.Join (Except IO.Error Int)
  route : Task.Item → BaseIO Unit

/-- The per-context watcher registries: each native context handle — a carrier loop's handle, or `0` for
the default context — names one token-keyed table. Guarded by one mutex; arming inserts an entry before
the start submission is queued, the loop thread's dispatch takes the matching token out, and no
settlement runs while the lock is held. -/
private structure SignalWatcherRegistryState where
  registries : List (UInt64 × List (UInt64 × SignalWatcherEntry)) := []
  /-- Total armed entries across every context; kept under the registry mutex and mirrored by release store. -/
  count : Nat := 0
  deriving Inhabited, Nonempty

private initialize signalWatcherRegistry : Std.Mutex SignalWatcherRegistryState ←
  Std.Mutex.new {}

/-- Total armed per-delivery watcher entries across every context, updated under `signalWatcherRegistry`
so the driver skips that mutex when no watcher exists anywhere. Stored in an option cell so the
module-level reference has an inhabited type. -/
private initialize signalWatcherCountRef : IO.Ref (Option LeanIn.Runtime.AtomicUInt64) ← do
  let cell ← LeanIn.Runtime.AtomicUInt64.new 0
  IO.mkRef (some cell)

private def signalWatcherCountCell : IO LeanIn.Runtime.AtomicUInt64 := do
  match ← signalWatcherCountRef.get with
  | some c => pure c
  | none => throw (.userError "Io.signalWatcherCountCell: the watcher count cell was not initialised")

/-- Insert one armed watcher entry under `(ctx, token)`. -/
private def signalWatcherInsert (ctx token : UInt64) (entry : SignalWatcherEntry) : IO Unit := do
  let count ← signalWatcherCountCell
  signalWatcherRegistry.atomically do
    let st ← get
    let rec go (rs : List (UInt64 × List (UInt64 × SignalWatcherEntry))) :
        List (UInt64 × List (UInt64 × SignalWatcherEntry)) :=
      match rs with
      | [] => [(ctx, [(token, entry)])]
      | (c, es) :: rest =>
          if c == ctx then (c, (token, entry) :: es) :: rest
          else (c, es) :: go rest
    let total := st.count + 1
    set { st with registries := go st.registries, count := total }
    LeanIn.Runtime.AtomicUInt64.storeRelease count total.toUInt64

/-- Take the entry registered under `(ctx, token)`, removing it and its empty table. -/
private def signalWatcherTake (ctx token : UInt64) : IO (Option SignalWatcherEntry) := do
  let count ← signalWatcherCountCell
  signalWatcherRegistry.atomically do
    let st ← get
    let rec takeEntry (xs : List (UInt64 × SignalWatcherEntry)) :
        List (UInt64 × SignalWatcherEntry) × Option SignalWatcherEntry :=
      match xs with
      | [] => ([], none)
      | (t, e) :: more =>
          if t == token then (more, some e)
          else
            let (more', hit) := takeEntry more
            ((t, e) :: more', hit)
    let rec go (rs : List (UInt64 × List (UInt64 × SignalWatcherEntry))) :
        List (UInt64 × List (UInt64 × SignalWatcherEntry)) × Option SignalWatcherEntry :=
      match rs with
      | [] => ([], none)
      | (c, es) :: rest =>
          if c != ctx then
            let (rest', hit) := go rest
            ((c, es) :: rest', hit)
          else
            let (es', hit) := takeEntry es
            (if es'.isEmpty then rest else (c, es') :: rest, hit)
    let (rs', hit) := go st.registries
    match hit with
    | some _ =>
        let total := if 0 < st.count then st.count - 1 else 0
        set { st with registries := rs', count := total }
        LeanIn.Runtime.AtomicUInt64.storeRelease count total.toUInt64
        pure hit
    | none =>
        set { st with registries := rs' }
        pure hit

/-- Whether `ctx`'s per-delivery watcher registry holds any armed watcher entry. The idle step reads it
so an armed watcher keeps the carrier loop's bounded poll running until its delivery arrives, as
`signalArmed` does for the legacy waiter. -/
private def signalWatcherArmed (ctx : UInt64) : IO Bool := do
  let count ← signalWatcherCountCell
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire count) == 0 then
    return false
  signalWatcherRegistry.atomically do
    let st ← get
    match st.registries.find? (fun p => p.1 == ctx) with
    | some (_, es) => pure (!es.isEmpty)
    | none => pure false

/-- Take every registered watcher entry for `ctx`, removing the context's table. Retirement owns the
taken entries: a later delivery event for a taken token finds no entry and is dropped benignly. -/
private def signalWatcherTakeAll (ctx : UInt64) : IO (List (UInt64 × SignalWatcherEntry)) := do
  let count ← signalWatcherCountCell
  signalWatcherRegistry.atomically do
    let st ← get
    let (mine, rest) := st.registries.partition (fun p => p.1 == ctx)
    let taken := mine.flatMap (fun p => p.2)
    let total := if taken.length ≤ st.count then st.count - taken.length else 0
    set { st with registries := rest, count := total }
    if taken.isEmpty then pure taken
    else
      LeanIn.Runtime.AtomicUInt64.storeRelease count total.toUInt64
      pure taken

/-- Decode one kind-22 watcher record into the awaited typed outcome: `arg = 0` delivered with the
signum in `conn`, `arg = 1` a failed `uv_signal_init`, `arg = 2` a failed `uv_signal_start`, each failure
carrying its signed negative status in `conn`. A malformed record is a shim/Lean contract violation and
throws rather than inventing a result. -/
private def decodeSignalWatcherEvent (conn arg : UInt32) : IO (Except IO.Error Int) := do
  match arg.toNat with
  | 0 =>
      let signum := signed conn
      if signum ≤ 0 then
        throw (IO.userError s!"Io: a signal watcher delivery reported the non-positive signum {signum}")
      return .ok signum
  | 1 =>
      let status := signed conn
      if status ≥ 0 then
        throw (IO.userError s!"Io: a signal watcher init failure carried the non-negative status {status}")
      return .error (← libuvError "uv_signal_init" status)
  | 2 =>
      let status := signed conn
      if status ≥ 0 then
        throw (IO.userError s!"Io: a signal watcher start failure carried the non-negative status {status}")
      return .error (← libuvError "uv_signal_start" status)
  | op =>
      throw (IO.userError s!"Io: unknown signal watcher event operation {op}")

/-- **Settle one per-delivery signal watcher event** on `ctx`. The ticket names the registry entry: an
unknown token is dropped benignly, because a stopped, retired or already-settled watcher's late event
must never fail the loop's dispatch. A known token is taken out, its shim slot is released, and its cell
resolves first-wins on the stored route so a delivery racing a retirement settles exactly once. -/
private def signalWatcherEvent (ctx : UInt64) (conn arg : UInt32) (ticket : UInt64) : IO Unit := do
  match ← signalWatcherTake ctx ticket with
  | none => pure ()
  | some entry =>
      let _ ← npUvCtxSignalWatcherFree ctx ticket
      let value ← decodeSignalWatcherEvent conn arg
      let _ ← Task.Join.resolveFirst? entry.cell entry.route value
      pure ()

/-- Settle every per-delivery watcher delivery or setup failure already queued in `ctx`'s shim event
queue. Called by the stop path before retirement cancels the context's remaining watchers, so a delivery
that fired before the stop wins and resolves its watcher's awaitable with the delivered signum. Only
kind-22 records belong to the watcher family; the stop path has already settled or is tearing down the
loop's other outstanding work, so the other records in the drained queue are dropped here as they would
otherwise be dropped at teardown. -/
private def signalWatcherDrainPending (ctx : UInt64) : IO Unit := do
  let evs ← npUvCtxEventsTicketed ctx
  let mut i := 0
  while i + 4 < evs.size do
    let kind := evs[i]!
    let conn := evs[i + 1]!
    let arg  := evs[i + 2]!
    let ticket : UInt64 := evs[i + 3]!.toUInt64 ||| (evs[i + 4]!.toUInt64 <<< 32)
    i := i + 5
    if kind.toNat == 22 then
      signalWatcherEvent ctx conn arg ticket
  if ctx == 0 then
    noteDefaultDispatchPass

/-- **Retire the per-delivery watchers armed on `ctx` at loop stop.** When `drainPending` is set the
queued watcher deliveries are settled first, so a delivery that fired before retirement resolves the
watcher's awaitable with the delivered signum; retirement then cancels each remaining watcher's one-shot
cell with the established teardown result `.ok 0` and queues the native watcher's stop and slot free, so
its shim slot and uv handle close. Delivery and retirement arbitrate on the same one-shot cell through
`Task.Join.resolveFirst?`, and the registry take is the single owner of an entry: each watcher settles
exactly once whichever wins, never both and never neither while its entry is armed. A context with no
registered watcher does nothing, so a stop with no watcher touches neither the event queue nor any native
slot. -/
private def retireSignalWatchersOn (ctx : UInt64) (drainPending : Bool) : IO Unit := do
  if !(← signalWatcherArmed ctx) then return
  if drainPending then
    signalWatcherDrainPending ctx
  let entries ← signalWatcherTakeAll ctx
  for (token, entry) in entries do
    let _ ← npUvCtxSignalWatcherStop ctx token
    let _ ← npUvCtxSignalWatcherFree ctx token
    let _ ← Task.Join.resolveFirst? entry.cell entry.route (.ok 0)
    pure ()

/-- Whether the calling thread is this loop's published owner, the only thread that may drain its native
event queue. -/
private def CarrierLoop.ownsCurrentThread (l : CarrierLoop) : IO Bool := do
  let here := (← IO.getTID).toNat
  l.owner.atomically do
    match ← get with
    | some tid => pure (here == tid)
    | none => pure false

/-- **Retire this loop's per-delivery watchers at stop or abort.** The owner thread drains the loop's
queued watcher deliveries and then retires the remaining registry entries. A foreign stopper cannot call
the owner-checked event drain: it wakes the loop (the native poll and the executor park) and gives the
owner one bounded completed-poll dispatch window before taking the remaining entries, so a delivery that
fires after that window is the documented cancel race rather than an invented cross-thread drain. -/
private def CarrierLoop.retireSignalWatchers (l : CarrierLoop) : IO Unit := do
  if !(← signalWatcherArmed l.handle) then return
  if ← l.ownsCurrentThread then
    retireSignalWatchersOn l.handle true
  else
    let before ← LeanIn.Runtime.AtomicUInt64.loadAcquire l.polls
    wakeCarrierLoop l
    let mut seen := before
    let mut spins := 0
    while seen == before && spins < 5000000 do
      seen ← LeanIn.Runtime.AtomicUInt64.loadAcquire l.polls
      spins := spins + 1
    retireSignalWatchersOn l.handle false

/-- **One armed per-delivery signal watcher.** A handle names the loop context it armed on, the shim
slot token this arm allocated, its signal and the one-shot task cell its delivery or typed setup failure
settles. The handle is one-shot: a re-arm is a new arm with its own handle and slot. -/
structure SignalWatcher where
  private mk ::
  /-- The native context handle the watcher was armed on (`0` is the default context). -/
  private ctxHandle : UInt64
  /-- The shim watcher slot token this arm allocated. -/
  private token : UInt64
  /-- The signal number this watcher is armed for. -/
  private signum : Nat
  /-- The one-shot cell the delivery or typed setup failure resolves. -/
  private task : Task.Task (Except IO.Error Int)

/-- **Await the watcher's one delivery.** Resolves exactly once with `.ok signum` when the signal is
delivered, or with `.error` naming the failing operation (`uv_signal_init` or `uv_signal_start`) and
carrying its signed status when the native setup failed. A refusal at creation or submission time
resolves the arm entry itself with `.error` and yields no watcher handle. If the watcher is still armed
when its loop stops, retirement resolves it with the typed teardown result `.ok 0`; delivery and
retirement settle the cell first-wins, so it resolves exactly once.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def SignalWatcher.await (w : SignalWatcher) : Task.Async (Except IO.Error Int) :=
  Task.Async.await w.task

/-- **Arm one delivery of `signum`** on the calling thread's carrier loop, or on the default context when
the thread owns no loop — the carrier-local placement of `currentCarrierLoop?`, like the legacy signal
watch. Each arm allocates a fresh one-shot shim slot and starts it, so N watchers of one signal on one
loop each observe the same delivery and re-arming is a new arm. The start is a submission the loop
applies on its own thread, like the legacy watch: a delivery arriving before that application is a
kernel-semantics miss in the unarmed window.

A shim refusal at creation or submission resolves this step with `.error` instead of yielding a handle;
init/start failures reported by the loop resolve the handled watcher's `await` with the established
`.error` shape. **Entry-form classification:** plain-run-safe — the hypothesis that native-handle adoption requires a carrier loop fails here: arming falls back to the default context (context handle `0`) when the calling thread owns no loop; see `docs/interface.md` §8.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def armSignalWatcher (signum : Nat) : Task.Async (Except IO.Error SignalWatcher) :=
  ⟨fun k ctx => do
    let ctxHandle : UInt64 :=
      match ← currentCarrierLoop? with
      | some l => l.nativeHandle
      | none => 0
    let token ← npUvCtxSignalWatcherNew ctxHandle signum.toUInt32
    if token == 0 then
      k (.error (.userError "Io.armSignalWatcher: the shim refused to create the signal watcher")) ctx
      return
    let cell ← Task.Join.new
    let cancel ← Task.Cancel.new
    let entry : SignalWatcherEntry :=
      { signum := signum, cell := cell, route := ctx.resumeShared }
    signalWatcherInsert ctxHandle token entry
    let queued ← npUvCtxSignalWatcherStart ctxHandle token
    if queued != 1 then
      let _ ← signalWatcherTake ctxHandle token
      let _ ← npUvCtxSignalWatcherFree ctxHandle token
      k (.error (.userError "Io.armSignalWatcher: the shim refused to start the signal watcher")) ctx
      return
    let task : Task.Task (Except IO.Error Int) := ⟨cell, cancel⟩
    k (.ok (⟨ctxHandle, token, signum, task⟩ : SignalWatcher)) ctx⟩

/-- **Await one delivery of `signum`**: arm a fresh one-shot watcher on the calling step's carrier loop
(or the default context) and await its result. Re-arming is another call, and a signal delivered while
no call is armed is not retroactively delivered.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitSignalOnce (signum : Nat) : Task.Async (Except IO.Error Int) := do
  match ← armSignalWatcher signum with
  | .ok w => SignalWatcher.await w
  | .error e => pure (.error e)

/-- **A bounded-channel signal stream** fed by an armed loop over the per-delivery watcher: an armed
loop re-arms after each delivery and offers the delivery to a bounded `Task.Sync.Channel`, and
subscribers await deliveries through the channel with `SignalChannel.recv`.

**The two documented lies** — this is not a lossless stream of every signal:

1. **The re-arm gap is lossy regardless of capacity.** A signal delivered between one delivery's
   settlement and the next arm is lost by the kernel and is never queued, even when the channel is
   empty and has room to spare.
2. **Overflow policy is drop-with-counter.** A delivery arriving while the bounded channel is full is
   dropped and the drop counter increments (`SignalChannel.dropCount`); the counter is observable and
   nothing errors. The drop counter counts wrapper-overflow drops only: a raise landing in the re-arm
   gap never reached the wrapper and is **not** counted in it.

Each delivery that lands while the stream is armed is counted once in `receivedCount`, whatever the
loop does with it: accepted into the channel, dropped because the channel was full (also counted in
`dropCount`), or refused because the stream was closing. The accounting is therefore accepted +
dropped-because-full + refused-because-closing = raises that landed while armed; on an open stream
this reduces to delivered + wrapperDrops = armed raises, and a raise lost in the re-arm gap never
reached the wrapper and is counted in neither. -/
structure SignalChannel where
  private mk ::
  /-- The bounded delivery channel subscribers receive through. -/
  private channel : Task.Sync.Channel Nat
  /-- Each delivery that lands while the stream is armed is counted once in `receivedCount`, whatever
  the loop does with it: accepted into the channel, dropped because the channel was full (also counted
  in `dropCount`), or refused because the stream was closing. The accounting is therefore accepted +
  dropped-because-full + refused-because-closing = raises that landed while armed; on an open stream
  this reduces to delivered + wrapperDrops = armed raises, and a raise lost in the re-arm gap never
  reached the wrapper and is counted in neither. -/
  private received : Std.Mutex Nat
  /-- Deliveries dropped because the bounded channel was full (wrapper-overflow drops only). -/
  private dropped : Std.Mutex Nat

/-- Increment one stream counter. -/
private def signalChannelBump (cell : Std.Mutex Nat) : IO Unit :=
  cell.atomically do modify (· + 1)

/-- **The armed re-arm loop**: await one delivery of the stream's signum, offer it to the bounded
channel (a full channel drops it and increments only the drop counter, raising no error), and re-arm
a fresh per-delivery watcher for the next delivery. A teardown sentinel (`.ok 0`, the watcher
retirement result) or a watcher setup error ends the stream by closing the channel, so a parked or
later `SignalChannel.recv` observes `.closed`. -/
private partial def signalChannelLoop (signum : Nat) (s : SignalChannel)
    (w : SignalWatcher) : Task.Async Unit := do
  match ← SignalWatcher.await w with
  | .ok n =>
      if n == 0 then
        Task.Async.ofIO (Task.Sync.Channel.close s.channel)
      else
        let push ← Task.Async.push
        let offered : Nat := n.toNat
        let res ← Task.Async.ofIO (Task.Sync.Channel.trySend s.channel offered push)
        let _ ← Task.Async.ofIO (signalChannelBump s.received)
        match res with
        | .closed =>
            Task.Async.ofIO (Task.Sync.Channel.close s.channel)
        | .sent | .full =>
            let _ ← if res == .full then
                Task.Async.ofIO (signalChannelBump s.dropped)
              else pure ()
            match ← armSignalWatcher signum with
            | .ok w' =>
                signalChannelLoop signum s w'
            | .error _ =>
                Task.Async.ofIO (Task.Sync.Channel.close s.channel)
  | .error _ =>
      Task.Async.ofIO (Task.Sync.Channel.close s.channel)

/-- **Start a bounded-channel signal stream for `signum`.** Creates a bounded channel of capacity
`capacity` (zero is refused by the bounded channel and resolves this step with `.error`), arms one
per-delivery watcher on the calling thread's carrier loop (or the default context when the thread
owns no loop), and spawns the armed re-arm loop as a task on that same carrier. The loop re-arms a
fresh per-delivery watcher after every delivery and offers each delivery to the bounded channel;
subscribers await deliveries through `SignalChannel.recv`. A refusal at creation or submission
resolves this step with `.error` and starts no loop.

**The two documented lies**, written on `SignalChannel` and binding here:

1. **The re-arm gap is lossy regardless of capacity.** A signal delivered between one delivery's
   settlement and the next arm is lost by the kernel and is never queued, even when the channel is
   empty and has room to spare. It never reached the wrapper and is not counted in the drop counter.
2. **Overflow policy is drop-with-counter.** A delivery arriving while the bounded channel is full is
   dropped and the drop counter increments (`SignalChannel.dropCount`); the counter is observable and
   nothing errors. The drop counter counts wrapper-overflow drops only: a raise landing in the re-arm
   gap never reached the wrapper and is not counted in it.

Each delivery that lands while the stream is armed is counted once in `receivedCount`, whatever the
loop does with it: accepted into the channel, dropped because the channel was full (also counted in
`dropCount`), or refused because the stream was closing. The accounting is therefore accepted +
dropped-because-full + refused-because-closing = raises that landed while armed; on an open stream
this reduces to delivered + wrapperDrops = armed raises, and a raise lost in the re-arm gap never
reached the wrapper and is counted in neither.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def signalChannel (signum capacity : Nat) : Task.Async (Except IO.Error SignalChannel) := do
  let channelResult : Except IO.Error (Task.Sync.Channel Nat) ←
    Task.Async.ofIO (try
        pure (.ok (← Task.Sync.Channel.new Nat capacity))
      catch e => pure (.error e))
  match channelResult with
  | .error e => pure (.error e)
  | .ok channel =>
      match ← armSignalWatcher signum with
      | .error e => pure (.error e)
      | .ok w =>
          let received ← Task.Async.ofIO (Std.Mutex.new (0 : Nat))
          let dropped ← Task.Async.ofIO (Std.Mutex.new (0 : Nat))
          let stream : SignalChannel :=
            { channel := channel, received := received, dropped := dropped }
          let _ ← Task.Async.spawn (signalChannelLoop signum stream w)
          pure (.ok stream)

/-- **Await the next delivery from a bounded-channel signal stream.** Queued deliveries are taken
first; once the stream ends (its watcher retired on loop stop or a watcher setup error closed the
channel) the result is `.closed`. A blocking receive parks the subscriber computation while the
channel is empty and open.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def SignalChannel.recv (s : SignalChannel) : Task.Async (Task.Sync.RecvResult Nat) :=
  Task.Sync.Channel.recv s.channel

/-- **The stream's drop counter**: how many deliveries arrived while the bounded channel was full and
were dropped by the drop-with-counter overflow policy. It is readable from any thread at any time
and increments once per wrapper-overflow drop; a raise lost in the re-arm gap is not counted because
it never reached the wrapper.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def SignalChannel.dropCount (s : SignalChannel) : IO Nat :=
  s.dropped.atomically do pure (← get)

/-- **How many deliveries the armed loop observed.** Each delivery that lands while the stream is
armed is counted once in `receivedCount`, whatever the loop does with it: accepted into the channel,
dropped because the channel was full (also counted in `dropCount`), or refused because the stream was
closing. The accounting is therefore accepted + dropped-because-full + refused-because-closing = raises
that landed while armed; on an open stream this reduces to delivered + wrapperDrops = armed raises,
and a raise lost in the re-arm gap never reached the wrapper and is counted in neither.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def SignalChannel.receivedCount (s : SignalChannel) : IO Nat :=
  s.received.atomically do pure (← get)

/-- **Refuse every queued foreign accept and close the queue.** Called before the loop's table is cleared, so
no registration posted to a stopping loop can leave its public accept waiter parked: the queue is atomically
emptied and closed under its lock, and each request's own completion cell is failed. A concurrent enqueue sees
the closed state and fails its accept instead of appending. -/
private def CarrierLoop.failQueuedAccepts (l : CarrierLoop) (e : IO.Error) : IO Unit := do
  let failures ← IO.mkRef ([] : List IO.Error)
  let regs ← l.acceptQueue.atomically do
    let r ← get
    set (none : Option (List AcceptReg))
    LeanIn.Runtime.AtomicUInt64.storeRelease l.acceptPending 0
    pure (r.getD [])
  -- Every queued waiter is attempted even if an earlier settlement fails; the first failure is raised once
  -- all of them have been tried, exactly as `abortAll` treats its parked operations.
  for reg in regs.reverse do
    recordTeardownFailure failures (Task.Join.resolve reg.cell reg.push (.error e))
  throwTeardownFailures "Io.CarrierLoop.failQueuedAccepts" failures

/-- Retire this loop's timers, parked operations and still-armed signal waiter after its table has been guarded
and published stopped. Every continuation and resolution is attempted even when an earlier one throws, and the
first such failure is raised once the cleanup is done. The loop stays usable for cleanup, which is what a
teardown needs before its final drain. -/
private def CarrierLoop.abortAllAfterGuard (l : CarrierLoop)
    (table? : Option (TableRef)) : IO Unit := do
  let failures ← IO.mkRef ([] : List IO.Error)
  -- Close the foreign-accept queue before the parked table is cleared: a queued registration was never
  -- claimed, so the parked abort below cannot settle it, and its public accept waiter would otherwise remain.
  recordTeardownFailure failures
    (l.failQueuedAccepts (.userError "Io: the loop was stopped before the accept registered"))
  let pending ← l.timerPending.atomically do
    let ts ← get; set ([] : List WheelTimer)
    LeanIn.Runtime.AtomicUInt64.storeRelease l.timerPendingArmed 0
    return ts.reverse
  let wheeled ← l.wheel.atomically do
    let w ← get; set (Std.TreeMap.empty : Std.TreeMap Nat (Array WheelTimer))
    LeanIn.Runtime.AtomicUInt64.storeRelease l.wheelArmed 0
    return w.toList.flatMap (fun (_, ts) => ts.toList)
  for t in pending ++ wheeled do
    recordTeardownFailure failures t.onCancel
  match table? with
  | none => pure ()
  | some table =>
      let parked ← table.atomically do
        let t ← get
        let ps := t.parked
        set { t with parked := [], arrived := [] }
        return ps
      for p in parked do
        -- A source-side rehome refusal whose native commit is already admitted must not be settled here: the
        -- target's adoption acknowledgement owns the shared cell and the finish registration owns the delivery,
        -- so a source teardown cannot turn an irreversible move into a refusal. The answer comes from the
        -- move's durable record, keyed by the accepted tickets rather than by the reusable connection slot, so
        -- it still names the commit after the slot was reused or the source context was torn down. This is a
        -- query (`terminal = 0`): a committed record survives for the delivery that still owns the result, and a
        -- pre-commit answer clears the mark as a rollback.
        -- A target-side entry (`conn = 0`) is the adoption acknowledgement and carries no adopted id: the
        -- adopted connection's new id exists only in the acknowledgement event, which normally removes this
        -- entry in the same drive. A still-parked target entry is therefore either pre-adoption (no adopted
        -- handle exists, so the generic refusal is right) or the abandoned-event case, where the id is lost
        -- with the event; that in-drive case has no public seam and stays a source-review invariant, and no
        -- adopted-id-by-ticket native state is added to address it. The reachable close-before-refusal is the
        -- target teardown's own `npUvCtxFree`: its `close_all` closes the adopted handle, and the delivery in
        -- `Io.rehome` waits for that free's recorded outcome, reporting a typed refusal on success and the
        -- teardown error on a refused or failed free, never a `Conn`.
        let mut commitOwned := false
        if p.op == .rehome && p.conn != 0 then
          commitOwned := (← npUvCtxRehomeRelease l.handle p.ticket 0) == 2
        if commitOwned then
          pure ()
        else
          recordTeardownFailure failures
            (p.settle (.error (.userError "Io: the loop aborted an operation that was parked")))
  -- A signal waiter still armed at teardown was never delivered, so its `Task.Join` would otherwise be left
  -- stranded. The shared resolver takes it out under its lock and settles it outside every loop lock with the
  -- typed teardown result `.ok 0`, recording the refusal on this loop when its attempt wins the cell.
  recordTeardownFailure failures
    (resolveSignalWaiterOf l.signalWaiter (some l.signalWaiterOutcome) .refused (.ok 0)
      (some l.signalWaiterArmed))
  -- The per-delivery watchers armed on this loop are retired too: pending deliveries are settled first
  -- when the owner drains (a foreign stopper gives the owner one bounded dispatch window), then each
  -- remaining watcher is cancelled with `.ok 0` and its native slot is stopped and freed.
  recordTeardownFailure failures (l.retireSignalWatchers)
  -- Raw and direct registrations live outside the parked table; drain both so a pending operation settles with
  -- the teardown error instead of being stranded, and close native admission so a racing registration is
  -- refused rather than published after the drain.
  recordTeardownFailure failures (drainRawOn l.handle)
  recordTeardownFailure failures (drainDirectOn l.handle)
  throwTeardownFailures "Io.CarrierLoop.abortAll: teardown" failures

/-- **Abort everything waiting on this loop without freeing it**: guard the table against pending spawns or
live children under the spawn admission lock and publish it stopped, then fail queued foreign accepts, retire
its timers (running each cancellation continuation), fail its parked operations (leaving a commit-owned rehome
refusal to the target's adoption acknowledgement), and refuse a still-armed signal waiter. A pending spawn or
live child refuses before any timer, parked-operation or native mutation, so the caller can kill or await it and
retry. Every continuation and resolution is attempted even when an earlier one throws, and the first such
failure is raised once the cleanup is done. The loop stays usable for cleanup, which is what a teardown needs
before its final drain.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.abortAll (l : CarrierLoop) : IO Unit := do
  let table? ← l.tableRef.get
  if let some table := table? then guardAndStopTable table
  l.abortAllAfterGuard table?

/-- **Admit one read submission on this loop.** The stopped check, the registration (table entry, raw
registration or stall slot) and the native read submission all run while the loop's read gate is held.
`CarrierLoop.stop` clears that gate before it aborts or stops the context, so an admission either completes its
submission before teardown closes the gate or is refused without a native submission. `rollback` undoes the
registration when the native submission itself is refused, before the gate is released. -/
private def CarrierLoop.admitRead (l : CarrierLoop) (admit : IO (Except IO.Error Unit))
    (submit : IO UInt32) (rollback : IO Unit) : IO (Except IO.Error Unit) :=
  l.readGate.atomically do
    if ← get then
      match ← admit with
      | .error e => return .error e
      | .ok () =>
          if (← submit) == 0 then
            rollback
            return .error (.userError "Io: the carrier loop refused a read submission")
          else
            return .ok ()
    else
      return .error (.userError "Io: the carrier loop is stopping; a read cannot be admitted")

/-- **Park an operation for the loop to complete**, or refuse it with `refusal` when the loop has been stopped.
The refusal is what keeps a retired listener's operation from parking until the process ends. -/
private def parkUnlessStopped (refusal : IO.Error) (loop : TableRef) (conn : UInt32) (op : Op)
    (ticket : UInt64) (cell : Task.Join (Except IO.Error Result)) (push : Task.Item → BaseIO Unit)
    (deferred : Bool := false)
    (route : Nat → Task.Item → BaseIO Unit := fun _ it => push it) : IO (Except IO.Error Unit) :=
  loop.atomically do
    let t : Table ← get
    if t.stopped then return .error refusal
    let entry : Parked :=
      { conn := conn, op := op, ticket := ticket, cell := cell, push := push, deferred := deferred,
        route := route }
    set { t with parked := t.parked ++ [entry] }
    return .ok ()

/-- **Park an operation for the loop to complete**, or refuse it because the loop has been stopped. -/
private def register (loop : TableRef) (conn : UInt32) (op : Op) (ticket : UInt64)
    (cell : Task.Join (Except IO.Error Result)) (push : Task.Item → BaseIO Unit)
    (deferred : Bool := false) (route : Nat → Task.Item → BaseIO Unit := fun _ it => push it) :
    IO (Except IO.Error Unit) :=
  parkUnlessStopped stoppedLoopError loop conn op ticket cell push
    deferred route

/-- **Park a connection operation on the loop the handle names, or refuse it with `refusal`.** A connection with
no owning context parks on the default loop's table exactly as before and keeps that table's established
refusal; the default context is never released, so there is nothing for `refusal` to name. A connection that
records a context is usable only while the loop that accepted it is registered: once that loop has been released
the handle behaves as a closed one, so an operation that finds no registered loop, or that the loop's table
refuses because that loop has stopped, reports `refusal`. A refusal of the native submission itself is the
caller's to report; this decides only whether the operation can be parked at all. -/
private def registerOwned (refusal : IO.Error) (ci : ConnImpl) (op : Op) (ticket : UInt64)
    (cell : Task.Join (Except IO.Error Result)) (push : Task.Item → BaseIO Unit)
    (deferred : Bool := false) (route : Nat → Task.Item → BaseIO Unit := fun _ it => push it) :
    IO (Except IO.Error Unit) := do
  if ci.ctx == 0 then
    register ci.loop ci.id op ticket cell push deferred route
  else
    let registered? ← carrierLoopForCtx? ci.ctx
    match registered? with
    | none => pure (.error refusal)
    | some _ => parkUnlessStopped refusal ci.loop ci.id op ticket cell push deferred route

/-- Drop the entry a refused submission left behind, so a later event cannot resolve a cell nothing owns.
Only the exact ticket may be withdrawn. -/
private def withdraw (loop : TableRef) (conn : UInt32) (op : Op) (ticket : UInt64) : IO Unit :=
  loop.atomically do
    let (_, t') := (← get).takeWhere
      (fun p => p.op == op && p.conn == conn && p.ticket == ticket)
    set t'

/-- **A raw completion** (defunctionalization experiment): a continuation the shim's completion takes. When the
connection's body recorded a shared executor route, the continuation is enqueued there and runs on a carrier;
a connection that recorded none runs it inline on the loop thread, the legacy shape.

Each completion is a registration of its own **in the shim**, identified by the connection's full public identity,
the operation and a private ticket, and it owns one Lean closure pointer. Several registrations for the same
`(connection, op)` may be live at once — overlapping writes are the standing case — and each is taken only by
its exact identity and ticket. A Lean `Std.Mutex` table publishes each closure into a persistent reference, which
marks the closure and everything it captures multi-threaded and disables exclusive updates; a C slot does not
participate in that classification and the shim still never calls Lean. The shim's own lock keeps the compound
read/modify/write safe. -/
private def opIdx : Op → UInt32
  | .accept   => 0
  | .connect  => 4
  | .read     => 1
  | .write    => 2
  | .shutdown => 3
  | .close    => 5
  -- A resolution, an adoption a rehome and a process registration have no raw registration; the index is
  -- unreachable because only `register` parks them.
  | .resolve      => 0xFF
  | .adopt        => 0xFF
  | .rehome       => 0xFF
  | .rehomeFinish => 0xFF
  | .spawn        => 0xFF
  | .process      => 0xFF
  | .kill         => 0xFF
  | .udpBind      => 0xFF
  | .udpSend      => 0xFF
  | .udpRecv      => 0xFF
  | .udpClose     => 0xFF
  | .ioOpen       => 0xFF
  | .ioWait       => 0xFF
  | .ioRead       => 0xFF
  | .ioWrite      => 0xFF
  | .ioClose      => 0xFF

/-- **Park a raw completion** for the loop to run on completion (the original key-only registry). -/
@[extern "np_raw_register"] opaque npRawRegister (conn : UInt32) (op : UInt32)
  (k : Except IO.Error Result → IO Unit) : IO UInt32

/-- Park a raw completion owned by the exact registration `ticket`. -/
@[extern "np_raw_register_t"] private opaque npRawRegisterT (conn : UInt32) (op : UInt32) (ticket : UInt64)
  (k : Except IO.Error Result → IO Unit) : IO UInt32

@[extern "np_raw_count"] opaque npRawCount : IO UInt32

/-- Take a raw completion from the original key-only registry. -/
@[extern "np_raw_take"] opaque npRawTake (conn : UInt32) (op : UInt32) :
  IO (Option (Except IO.Error Result → IO Unit))

/-- Take a raw completion only when its registration ticket is exactly `ticket`. -/
@[extern "np_raw_take_t"] private opaque npRawTakeT (conn : UInt32) (op : UInt32) (ticket : UInt64) :
  IO (Option (Except IO.Error Result → IO Unit))

@[extern "np_raw_live"] opaque npRawLive : IO Bool

/-- A context's raw registration: the original key-only registry, named by its context handle. -/
@[extern "np_ctx_raw_take"] opaque npRawCtxTake (ctx : UInt64) (conn : UInt32) (op : UInt32) :
  IO (Option (Except IO.Error Result → IO Unit))

/-- The private ticket-0 event take: the key-only entry is taken only while the event's full identity still
names the live slot, so a stale legacy event cannot consume a successor's registration. -/
@[extern "np_ctx_raw_take0"] private opaque npRawCtxTake0 (ctx : UInt64) (id : UInt32) (op : UInt32) :
  IO (Option (Except IO.Error Result → IO Unit))

/-- A context's ticketed raw registration. Only the exact connection identity, operation and `ticket` may take
it. -/
@[extern "np_ctx_raw_take_t"] private opaque npRawCtxTakeT (ctx : UInt64) (conn : UInt32) (op : UInt32)
  (ticket : UInt64) : IO (Option (Except IO.Error Result → IO Unit))

/-- Park a raw completion on a context's own key-only registry. 1 accepted, 0 refused. -/
@[extern "np_ctx_raw_register"] opaque npRawCtxRegister (ctx : UInt64) (conn : UInt32) (op : UInt32)
  (k : Except IO.Error Result → IO Unit) : IO UInt32

/-- Park a ticketed raw completion on a context's own registry. 1 accepted, 0 refused. -/
@[extern "np_ctx_raw_register_t"] private opaque npRawCtxRegisterT (ctx : UInt64) (conn : UInt32)
  (op : UInt32) (ticket : UInt64) (k : Except IO.Error Result → IO Unit) : IO UInt32

/-- Whether a context has any raw registration outstanding. -/
@[extern "np_ctx_raw_live"] opaque npRawCtxLive (ctx : UInt64) : IO Bool

/-- The ticketed raw registration count of a context. -/
@[extern "np_ctx_raw_count_t"] private opaque npRawCtxCountT (ctx : UInt64) : IO UInt32

/-- The private per-registration ticket source. Tickets are unique, nonzero and monotone, are never exposed by
an API, and are never reused: a completion or withdrawal therefore matches only the registration it was issued
for. General tickets occupy only the low half of the 64-bit word (`0x0000000000000001` through
`0x7FFFFFFFFFFFFFFF`); the high bit belongs to the direct single-owner stamps minted per loop, so an event in
one namespace can never match a registration in the other. The counter is a process-wide static word in
`c/netuv.c` advanced by a relaxed compare-exchange loop in `np_ticket_next`, which returns the next ticket, or
0 when the low half's ticket space is exhausted: each success moves the word by one, so two carriers can never
obtain the same ticket. The low-half cap `0x7FFFFFFFFFFFFFFF` is never issued past: once the counter reaches it
every later call refuses instead of wrapping, with the same exhaustion voices as before. The exchange is
relaxed: tickets are counters only and publish no data. Lock-free and allocation-free. -/
@[extern "np_ticket_next"]
private opaque npTicketNext : BaseIO UInt64

/-- A fresh registration ticket, or `none` once the low half's ticket space is exhausted. Nothing is published
or submitted when this returns `none`. The native word holds the last ticket issued, so the next ticket is
refused once it reaches the low-half cap `0x7FFFFFFFFFFFFFFF`; the high bit is reserved for the direct
stamps. -/
private def freshTicket : IO (Option UInt64) := do
  let ticket ← npTicketNext
  if ticket == 0 then
    pure none
  else
    pure (some ticket)

/-- A fresh ticket for a caller that must fail loudly before publishing anything. -/
private def requireTicket (what : String) : IO UInt64 := do
  match ← freshTicket with
  | some t => pure t
  | none   => throw (.userError s!"{what}: the registration-ticket space is exhausted")

/-- **Park a raw completion** for the loop to run on completion (experiment path).
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def registerWithCompletion (conn : UInt32) (op : Op) (resume : Except IO.Error Result → IO Unit) : IO Unit := do
  unless (← npRawRegister conn (opIdx op) resume) != 0 do
    throw (IO.userError s!"Io: raw registration refused for connection {conn} (registry uninitialised or index out of range)")

/-- Park a raw completion and return the ticket that owns it. -/
private def registerRawTicket (conn : UInt32) (op : Op)
    (resume : Except IO.Error Result → IO Unit) : IO UInt64 := do
  let ticket ← requireTicket "Io.registerWithCompletion"
  unless (← npRawRegisterT conn (opIdx op) ticket resume) != 0 do
    throw (IO.userError s!"Io: raw registration refused for connection {conn} (registry uninitialised or index out of range)")
  return ticket

/-- Try to park a raw completion on a connection's own context without raising, so a caller that must roll the
registration back can report the refusal as a value. The exact `ticket` owns the entry. -/
private def tryRegisterRawCtx (ctx : UInt64) (conn : UInt32) (op : Op) (ticket : UInt64)
    (resume : Except IO.Error Result → IO Unit) : IO (Except IO.Error Unit) := do
  if (← npRawCtxRegisterT ctx conn (opIdx op) ticket resume) != 0 then
    return .ok ()
  else
    return .error (.userError
      s!"Io: raw registration refused for connection {conn} on context {ctx} (registry uninitialised or index out of range)")

/-- **Park a raw completion on a connection's own context**, so its loop drains it alongside every other event
of that loop. A refused registration is raised rather than leaving the operation to a completion nobody owns. -/
private def registerRawCtx (ctx : UInt64) (conn : UInt32) (op : Op) (ticket : UInt64)
    (resume : Except IO.Error Result → IO Unit) : IO Unit := do
  match ← tryRegisterRawCtx ctx conn op ticket resume with
  | .ok () => pure ()
  | .error e => throw e

/-- Take and run the raw completion for `conn`/`op` of `ctx`. A nonzero ticket takes only the registration with
that exact identity and ticket; the legacy ticket-zero route is the original key-only registry, consulted only
while the event's full identity still names the live slot. -/
private def rawResume (ctx : UInt64) (conn : UInt32) (op : Op) (ticket : UInt64)
    (res : Except IO.Error Result) : IO Unit := do
  if ticket == 0 then
    match ← npRawCtxTake0 ctx conn (opIdx op) with
    | some resume => resume res
    | none        => pure ()
  else
    match ← npRawCtxTakeT ctx conn (opIdx op) ticket with
    | some resume => resume res
    | none        => pure ()

/-- **Drop a legacy key-only raw registration** without completing it.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def withdrawTicket (conn : UInt32) (op : Op) : IO Unit := do
  match ← npRawTake conn (opIdx op) with
  | some _ => pure ()
  | none   => pure ()

/-- **Drop one ticketed raw registration** without completing it — the loser of a `recvTimeout` race, so a
fired deadline does not leave a read parked that nobody will resume. Only the exact ticket is withdrawn. -/
private def withdrawRawTicket (conn : UInt32) (op : Op) (ticket : UInt64) : IO Unit := do
  match ← npRawTakeT conn (opIdx op) ticket with
  | some _ => pure ()
  | none   => pure ()

/-- Drop a raw registration on a connection's own context, without completing it. Only the exact ticket is
withdrawn. -/
private def withdrawRawCtx (ctx : UInt64) (conn : UInt32) (op : Op) (ticket : UInt64) : IO Unit := do
  match ← npRawCtxTakeT ctx conn (opIdx op) ticket with
  | some _ => pure ()
  | none   => pure ()

/-- Executable checks of the raw registry's ownership protocol: take-once, no take-twice, coexisting same-key
registrations, withdraw leaves none, and the live count returns to zero. Fails loudly on the first violation.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def rawRegistrySelfTest : IO Unit := do
  let _ ← withDefaultLease (npUvRunOnceTimeout 0)   -- create the loop, which initialises the registry's lock
  let k : Except IO.Error Result → IO Unit := fun _ => pure ()
  let tr ← registerRawTicket 4000 .read k
  unless (← npRawTakeT 4000 (opIdx .read) tr).isSome do
    throw (IO.userError "raw registry: take after register returned none")
  unless (← npRawTakeT 4000 (opIdx .read) tr).isNone do
    throw (IO.userError "raw registry: an entry was taken twice")
  let tw1 ← registerRawTicket 4000 .write k
  let tw2 ← registerRawTicket 4000 .write k
  unless (← npRawTakeT 4000 (opIdx .write) tw2).isSome do
    throw (IO.userError "raw registry: a same-key registration was lost")
  unless (← npRawTakeT 4000 (opIdx .write) tw1).isSome do
    throw (IO.userError "raw registry: an earlier same-key registration was replaced")
  let ts ← registerRawTicket 4001 .shutdown k
  withdrawRawTicket 4001 .shutdown ts
  unless (← npRawTakeT 4001 (opIdx .shutdown) ts).isNone do
    throw (IO.userError "raw registry: withdraw left an entry")
  let n ← npRawCtxCountT 0
  unless n == 0 do
    throw (IO.userError s!"raw registry: {n} entries survive the protocol")
  -- Direct table protocol: high-bit stamp, exact take-once, occupied refusal, stale-stamp drop, clear,
  -- deadline next/sweep, and drain to empty.
  let dk : Except IO.Error Result → IO Unit := fun _ => pure ()
  let ds1 ← npCtxDirectStamp 0
  unless isDirectTicket ds1 do
    throw (IO.userError "raw registry: direct stamp did not set the high bit")
  unless (← npCtxDirectRegister 0 4002 directOpRead ds1 directNoDeadline dk) == 1 do
    throw (IO.userError "raw registry: direct register was refused")
  let ds2 ← npCtxDirectStamp 0
  unless (← npCtxDirectRegister 0 4002 directOpRead ds2 directNoDeadline dk) == 0 do
    throw (IO.userError "raw registry: occupied direct direction was not reported as occupied")
  unless (← npCtxDirectTake 0 4002 directOpRead ds2).isNone do
    throw (IO.userError "raw registry: a direct slot matched a different stamp")
  unless (← npCtxDirectTake 0 4002 directOpRead ds1).isSome do
    throw (IO.userError "raw registry: direct take after register returned none")
  unless (← npCtxDirectTake 0 4002 directOpRead ds1).isNone do
    throw (IO.userError "raw registry: a direct entry was taken twice")
  let ds3 ← npCtxDirectStamp 0
  unless (← npCtxDirectRegister 0 4003 directOpWrite ds3 directNoDeadline dk) == 1 do
    throw (IO.userError "raw registry: direct write register was refused")
  unless (← npCtxDirectClear 0 4003 directOpWrite ds3) do
    throw (IO.userError "raw registry: direct clear did not clear the entry")
  unless !(← npCtxDirectClear 0 4003 directOpWrite ds3) do
    throw (IO.userError "raw registry: direct clear cleared an absent entry")
  let ds4 ← npCtxDirectStamp 0
  unless (← npCtxDirectRegister 0 4004 directOpRead ds4 42 dk) == 1 do
    throw (IO.userError "raw registry: direct deadline register was refused")
  unless (← npCtxDirectNextDeadline 0) == 42 do
    throw (IO.userError "raw registry: direct next deadline did not report the armed deadline")
  unless (← npCtxDirectSweep 0 41).isEmpty do
    throw (IO.userError "raw registry: direct sweep fired a future deadline")
  unless (← npCtxDirectSweep 0 42).size == 1 do
    throw (IO.userError "raw registry: direct sweep did not fire the due deadline")
  unless (← npCtxDirectTake 0 4004 directOpRead ds4).isNone do
    throw (IO.userError "raw registry: a swept direct entry survived")
  let ds5 ← npCtxDirectStamp 0
  unless (← npCtxDirectRegister 0 4005 directOpRead ds5 directNoDeadline dk) == 1 do
    throw (IO.userError "raw registry: direct drain register was refused")
  let drained ← npCtxDirectTakeAll 0
  unless drained.size == 1 do
    throw (IO.userError s!"raw registry: direct drain took {drained.size} entries, expected 1")
  unless !(← npCtxDirectLive 0) do
    throw (IO.userError "raw registry: direct table still live after drain")
  let counts ← npCtxDirectCounts 0
  unless counts.size == 16 do
    throw (IO.userError s!"raw registry: direct counts payload had {counts.size} bytes, expected 16")
  npUvStop

/-- Hand an accepted connection to the oldest parked accept, or hold it until one registers. -/
private def arrive (ctx : UInt64) (loop : TableRef) (id : UInt32) : IO Unit := do
  let (stopped, taken?) ← loop.atomically do
    let t : Table ← get
    if t.acceptStopped then pure (true, (none : Option Parked))
    else
      let (found, t') := t.takeWhere (fun p => p.op == .accept)
      set (if found.isSome then t' else { t' with arrived := t'.arrived ++ [id] })
      pure (false, found)
  if stopped then
    -- The listener no longer takes connections. Close the socket instead of holding it in `arrived` until
    -- teardown with no body to serve it.
    let _ ← npUvCtxCloseT ctx id 0
    pure ()
  else
    match taken? with
    | some p => p.settle (.ok (.accepted id))
    | none   => pure ()

/-- Fail the oldest parked accept: there is no free connection slot for the connection that arrived. With no
accept parked the failure is retained, so the next accept observes it rather than waiting on a group that
already lost a connection. A stopped accept side drops it: that is a shutdown, not an operational failure. -/
private def noSlot (loop : TableRef) : IO Unit := do
  let slotError : IO.Error :=
    .userError "Io: no free connection slot (the shim's slot table is full)"
  let taken? ← loop.atomically do
    let t : Table ← get
    let (found, t') := t.takeWhere (fun p => p.op == .accept)
    if found.isSome then
      set t'
      pure found
    else if t.acceptStopped then
      pure none
    else
      set { t' with acceptError := some slotError }
      pure none
  match taken? with
  | some p => p.settle (.error slotError)
  | none => pure ()

/-- Fail the oldest parked accept: an accepted socket could not be handed to this loop's context. With no
accept parked the failure is retained for the next accept, so an operational failure is not mistaken for the
group finishing; a stopped accept side drops it. -/
private def acceptFailed (loop : TableRef) (status : Int) : IO Unit := do
  let e ← libuvError "an accept dispatch failed" status
  let taken? ← loop.atomically do
    let t : Table ← get
    let (found, t') := t.takeWhere (fun p => p.op == .accept)
    if found.isSome then
      set t'
      pure found
    else if t.acceptStopped then
      pure none
    else
      set { t' with acceptError := some e }
      pure none
  match taken? with
  | some p => p.settle (.error e)
  | none => pure ()

/-- The failure a rehome's native refusal reason names. The shim reports a small fixed code rather than a libuv
status, so every reason gets one message and an unknown code is still a loud failure rather than a silently
misread one. -/
private def rehomeReasonError (reason : Int) : IO.Error :=
  match reason with
  | 1 => .userError "Io.rehome: the connection's slot no longer holds this connection"
  | 2 => .userError "Io.rehome: the connection has already performed a read or write"
  | 3 => .userError "Io.rehome: the connection's descriptor could not be duplicated"
  | 4 => .userError "Io.rehome: the target loop is no longer available"
  | 5 => .userError "Io.rehome: the target loop's submission queue is full"
  | 6 => .userError "Io.rehome: the target loop is not accepting connections"
  | 7 => .userError "Io.rehome: the target loop has no free connection slot"
  | 8 => .userError "Io.rehome: the target loop could not open the connection's descriptor"
  | 9 => .userError "Io.rehome: the connection already belongs to the target loop"
  | 10 => .userError "Io.rehome: the target loop could not finish the move on the source loop"
  | 11 => .userError "Io.rehome: the connection is already closed or closing"
  | 12 => .userError "Io.rehome: a pipe or Unix-domain connection has no TCP handle to move"
  | n => .userError s!"Io.rehome: the loop reported an unknown refusal {n}"

/-- The typed refusal a move reports when its target loop is torn down before the move is delivered, whether or
not it adopted the connection. A target whose stop already owned the delivery gate when the adoption was
dispatched answers with this refusal at that handoff instead of publishing `.ok`, and its later free owns and
closes the adopted handle; the free-owned path reports this refusal once that free has succeeded. A refused or
failed free is reported as that error instead, so closure is never claimed. -/
private def rehomeTargetTornDownError : IO.Error :=
  .userError "Io.rehome: the target loop was torn down before the move was delivered"

/-- The marker a move's source-finish registration carries when the source loop was torn down after the commit
was admitted and its free closed the old handle. Only this marker proves the source closure on the free-owned
path; an ordinary abort or standalone stop carries its own error instead. -/
private def rehomeSourceTornDownClosedMessage : String :=
  "Io.rehome: the source loop was torn down after the commit was admitted; its free closed the old handle"

private def rehomeSourceTornDownClosedError : IO.Error :=
  .userError rehomeSourceTornDownClosedMessage

/-- Whether `e` is the source-teardown closure marker. -/
private def isRehomeSourceTornDownClosed (e : IO.Error) : Bool :=
  match e with
  | .userError m => m == rehomeSourceTornDownClosedMessage
  | _ => false

/-- Whether a parked entry belongs to a connection move: its source refusal, its target adoption
acknowledgement, or its source-finish registration. Tickets are unique per move, so the helpers below may match
either op and still select exactly one entry. -/
private def isRehome (p : Parked) : Bool := p.op == .rehome || p.op == .rehomeFinish

/-- **The target loop adopted a rehomed connection.** The parked entry is matched by its private ticket; the
connection's new public id goes to the waiting step, which builds the moved `Conn` around the target's table.

The delivery reservation is taken here, atomically with this `.ok` decision and before the waiting step can run:
once it is held, the target's stop keeps the owner driving until the caller's terminal release, so a stop that
arrives after the adoption cannot see an unreserved delivery and finish a native free this handoff would then
wait on. A target that has already begun stopping refuses the reservation, and the handoff answers with the
typed teardown refusal without publishing `.ok`. -/
private def rehomed (ctx : UInt64) (loop : TableRef) (newId : UInt32) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => isRehome p && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | some p =>
      let target? ← carrierLoopForCtx? ctx
      let reserved ← match target? with
        | some target => target.reserveRehomeDelivery
        | none        => pure false
      if reserved then
        -- A target-side registration is ordinary (never deferred), so its publication is this cell's
        -- first-wins write. Losing it means a source-side settlement took the shared cell, and this `.ok`
        -- was not published, so the reservation must not outlive a delivery that will not run.
        if !(← Task.Join.resolveFirst? p.cell p.push (.ok (.accepted newId))) then
          match target? with
          | some target => target.releaseRehomeDelivery
          | none        => pure ()
      else
        -- The target already began stopping and refused the reservation, but the shim adopted the descriptor
        -- before emitting this acknowledgement. The target loop owns the adopted handle from that adoption until
        -- its `CarrierLoop.shutdownAndFree` native free closes it (`close_all`); this window settles only from
        -- the reclaiming free's recorded outcome. A close submission is attempted first where the target's drive
        -- can still service it: its acknowledgement proves closure, and a refused or thrown close submission
        -- falls back to the free as the reclaimer. The typed teardown refusal is published only once that free
        -- reports `.ok` (closure proven by `close_all`); a refused or failed free is surfaced as that free error
        -- instead, distinct from the refusal. The owner thread is never blocked: the target's existing drive
        -- services the close acknowledgement, and the free wait runs on a dedicated task so the stop path can
        -- still reach its free.
        match target? with
        | none =>
            -- Unreachable: `Io.rehome` admitted the target only while its registry entry existed, and the
            -- owner that dispenses this event cannot forget its own entry until `shutdownAndFree` has already
            -- cleared the table and stopped driving. If that invariant is ever broken, settle the handoff with
            -- an explicit failure instead of stranding it or claiming a refusal without closure.
            p.settle (.error (.userError
              s!"Io.rehome: the adopting target loop {ctx} is not registered, so its adopted handle's closure cannot be proven"))
        | some target =>
            -- The target loop owns the adopted handle until its free closes it, so the free's recorded outcome
            -- is the reclaimer's answer: a successful free closed the handle and reports the typed teardown
            -- refusal, while a failed free is surfaced as that free error rather than masked by the refusal.
            let settleAfterNativeFree : IO Unit := do
              match ← target.awaitNativeFree with
              | .ok () => p.settle (.error rehomeTargetTornDownError)
              | .error e => p.settle (.error e)
            let spawnFreeWait : IO Unit := do
              let _ ← IO.asTask settleAfterNativeFree _root_.Task.Priority.dedicated
              pure ()
            match ← freshTicket with
            | none => spawnFreeWait
            | some closeTicket =>
                let closeResult : Except IO.Error UInt32 ←
                  try
                    pure (.ok (← npUvCtxCloseT ctx newId closeTicket))
                  catch e =>
                    pure (.error e)
                match closeResult with
                | .error e =>
                    -- The close threw, which neither proves closure nor names the reclaimer. The thrown close
                    -- error is reported as a secondary diagnostic and never replaces the free's recorded
                    -- outcome, which remains the settlement: the target's free owns the adopted handle, so wait
                    -- for its recorded outcome on a dedicated task.
                    try
                      IO.eprintln s!"Io.rehome: the adopted target's close submission failed before its free owned the handle: {e}"
                    catch _error => pure ()
                    spawnFreeWait
                | .ok status =>
                    if status != 1 then
                      -- The close submission was refused; the target is tearing down and its free owns the
                      -- adopted handle, so settle from that free's recorded outcome instead of this refusal.
                      spawnFreeWait
                    else
                      let closeCell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
                      let ackState ← Std.Mutex.new (none : Option Task.Item)
                      let ackCv ← Std.Condvar.new
                      let signalPush : Task.Item → BaseIO Unit := fun it => do
                        ackState.atomically do set (some it)
                        ackCv.notifyAll
                      match ← register loop newId .close closeTicket closeCell signalPush (deferred := true) with
                      | .error _ => spawnFreeWait
                      | .ok () =>
                          let _ ← IO.asTask (do
                            let item? ← ackState.atomicallyOnce ackCv
                              (pred := do return (← get).isSome)
                              (k := do return (← get))
                            match item? with
                            | some item =>
                                item.fire
                                match ← closeCell.value? with
                                | some (.ok .done) =>
                                    p.settle (.error rehomeTargetTornDownError)
                                | _ => settleAfterNativeFree
                            | none => settleAfterNativeFree) _root_.Task.Priority.dedicated
                          pure ()
  | none => pure ()

/-- **A rehome was refused.** The event lands on whichever loop owns the refusing side, so the same handler
serves a source refusal (before the target was asked) and a target admission refusal. The reason code is the
shim's, mapped to one fixed failure per reason. -/
private def rehomeFailed (loop : TableRef) (reason : Int) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => isRehome p && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | some p => p.settle (.error (rehomeReasonError reason))
  | none => pure ()

/-- Withdraw a parked rehome entry by its private ticket. A successful settle has already taken its own entry;
this is what removes the side that will never settle, so a moved connection leaves no parked work behind. -/
private def withdrawRehome (loop : TableRef) (ticket : UInt64) : IO Unit :=
  loop.atomically do
    let (_, t') := (← get).takeWhere (fun p => isRehome p && p.ticket == ticket)
    set t'

/-- **The source loop applied a move's commit.** It closes the old descriptor before this event is dispatched,
so the waiting step resumes only after the source handle is really consumed. -/
private def rehomeFinished (loop : TableRef) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => isRehome p && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | some p => p.settle (.ok .done)
  | none => pure ()

/-- **Register an accept**, taking a connection the loop has already accepted if there is one. Three outcomes:
a connection to hand back in this step (`some` of an `ok` index), a parked operation (`ok none`), or a refusal
because the loop has been stopped. -/
private def claim (l : Listener) (cell : Task.Join (Except IO.Error Result))
    (push : Task.Item → BaseIO Unit) : IO (Except IO.Error (Option UInt32)) := do
  let ticket ← match ← freshTicket with
    | some t => pure t
    | none => return .error (.userError "Io: the registration-ticket space is exhausted")
  let li := l.toImpl
  -- A displaced registry has no owner to drive a parked accept, so the canonical loop-gone refusal takes
  -- priority over the deliberate-stop message the table also carries after an abort.
  let registryGone := !(← carrierLoopCurrentForOwner li.ctx)
  li.loop.atomically do
    let t : Table ← get
    if registryGone then return .error listenerLoopGoneError
    if t.stopped then return .error stoppedLoopError
    if t.acceptStopped then return .error (.userError "Io: the listener's accept loop was stopped")
    match t.acceptError with
    | some e => set { t with acceptError := none }; return .error e
    | none =>
      match t.arrived with
      | idx :: rest => set { t with arrived := rest }; return .ok (some idx)
      | [] =>
        let entry : Parked :=
          { conn := 0, op := .accept, ticket := ticket, cell := cell, push := push,
            route := fun _ it => push it, pinnedRoute := li.route.pinsOwner }
        set { t with parked := t.parked ++ [entry] }
        return .ok none

/-- **Drain the foreign accept registrations posted to this loop.** Runs on the owning carrier before the
drive's idle test: the claim either parks the accept in the table the owner is about to inspect (so the
owner polls the listener) or settles an immediate outcome (an arrived connection or a recorded accept error)
into the accept's own cell, pushing the shared continuation. A registration and the owner's drive obligation
are therefore one ordered step on the owner's thread, not a table write followed by a wake that can race the
owner's park. Returns `true` when any registration resolved an immediate `.error` or `.ok (some id)` outcome,
so `driveOnce` yields to the carrier loop for a `takeFor` recheck before any native poll; `false` when nothing
was pending or every claimed registration parked its accept (`.ok none`). -/
private def CarrierLoop.drainAcceptRegs (l : CarrierLoop) : IO Bool := do
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.acceptPending) == 0 then return false
  let regs ← l.acceptQueue.atomically do
    let r ← get
    match r with
    | some _ => set (some [] : Option (List AcceptReg))
    | none => pure ()
    LeanIn.Runtime.AtomicUInt64.storeRelease l.acceptPending 0
    pure (r.getD [])
  let mut resolved := false
  for reg in regs.reverse do
    match ← claim reg.listener reg.cell reg.push with
    | .error e =>
        Task.Join.resolve reg.cell reg.push (.error e)
        resolved := true
    | .ok (some id) =>
        Task.Join.resolve reg.cell reg.push (.ok (.accepted id))
        resolved := true
    | .ok none => pure ()
  return resolved

/-- **A direct read completed.** The high-bit stamp never enters the general raw registry: the exact direct slot
is taken here, its bytes are taken with the same read ticket, and the callback runs inline on the loop owner
thread. A failed read closes the connection exactly as the general path does; a stale completion with no matching
slot is dropped, leaving any bytes in the shim buffer for the next read. -/
private def directReadDone (ctx : UInt64) (id : UInt32) (stamp : UInt64) (n : Int) : IO Unit := do
  let callback? ← npCtxDirectTake ctx id directOpRead stamp
  if n < 0 then
    let e ← libuvError "a socket read failed" n
    match callback? with
    | some k => k (.error e)
    | none   => pure ()
    if (← npUvCtxCloseT ctx id 0) == 0 then
      throw (IO.userError "Io: the shim refused to close a read-broken connection")
  else
    match callback? with
    | none => pure ()
    | some k =>
        if n == 0 then
          k (.ok (.read none))
        else
          let bytes ← npUvCtxTakeT ctx id (UInt64.ofNat n.toNat) stamp
          if bytes.size != n.toNat then
            k (.error (.userError
              "Io: a read completion's bytes were not available for its registration ticket"))
          else
            k (.ok (.read (some bytes)))

/-- **A direct write completed.** Exact high-bit stamp take, inline callback on the loop owner thread; a failed
write closes the connection exactly as the general write completion does. -/
private def directWriteDone (ctx : UInt64) (id : UInt32) (stamp : UInt64) (status : Int) : IO Unit := do
  let callback? ← npCtxDirectTake ctx id directOpWrite stamp
  if status == 0 then
    match callback? with
    | some k => k (.ok .done)
    | none   => pure ()
  else
    let e ← libuvError "a socket write failed" status
    match callback? with
    | some k => k (.error e)
    | none   => pure ()
    unless (← npUvCtxCloseT ctx id 0) == 1 do
      throw (IO.userError "Io: the shim refused to close a write-broken connection")

/-- **An owner-lane direct read completed.** The callback is exact-taken from the context's owner-read slot array
by identity and ticket; a failed read closes the connection exactly as the general path does, a completion with
no callback leaves bytes in the shim buffer, end of stream yields `none`, and data is taken with the same read
ticket. A stale completion with no matching slot is dropped. -/
private def ownerReadDone (ctx : UInt64) (loop : TableRef) (id : UInt32) (ticket : UInt64)
    (n : Int) : IO Unit := do
  let callback? ← npCtxOwnerReadTake ctx id ticket
  if n < 0 then
    let e ← libuvError "a socket read failed" n
    match callback? with
    | some k => k (.error e)
    | none   => pure ()
    if (← npUvCtxCloseT ctx id 0) == 0 then
      throw (IO.userError "Io: the shim refused to close a read-broken connection")
    markConnClosedById loop id
  else
    match callback? with
    | none => pure ()
    | some k =>
        if n == 0 then
          k (.ok (.read none))
        else
          let bytes ← npUvCtxTakeT ctx id (UInt64.ofNat n.toNat) ticket
          if bytes.size != n.toNat then
            k (.error (.userError
              "Io: a read completion's bytes were not available for its registration ticket"))
          else
            k (.ok (.read (some bytes)))

/-- **A read completed.** The bytes are taken here, on the loop thread, so they are still this connection's; a
failed read closes the connection, because a socket that reported one is not coming back and its slot must be
retired.

A completion can arrive with no consumer: a stall sweep or a withdraw takes the read's registration while the
shim keeps the read armed, so the bytes it was parked on still turn up here. What happens to them depends on
the registration: a ticketed delivery is exact-taken and discarded, so it cannot be inherited by a successor
read, while a ticket-0 legacy delivery leaves its bytes and delivered record in the shim for a later legacy
submission, as the base read-ahead behavior did. End of stream carries no bytes and is marked on the connection
instead, so leaving it is the same state a parked read would have found. -/
private def readDone (ctx : UInt64) (loop : TableRef) (id : UInt32) (ticket : UInt64)
    (n : Int) : IO Unit := do
  if isDirectTicket ticket then
    directReadDone ctx id ticket n
    if n < 0 then
      markConnClosedById loop id
    return
  let taken? ←
    if !(← TableRef.hasReadParked loop) then
      pure none
    else
      loop.atomically do
        let (found, t') := (← get).takeWhere
          (fun p => p.op == .read && p.conn == id && p.ticket == ticket)
        set t'
        return found
  if n < 0 then
    let e ← libuvError "a socket read failed" n
    match taken? with
    | some p => p.settle (.error e)
    | none   => rawResume ctx id .read ticket (.error e)
    if (← npUvCtxCloseT ctx id 0) == 0 then
      throw (IO.userError "Io: the shim refused to close a read-broken connection")
    markConnClosedById loop id
  else
    -- A delivery with no consumer leaves its bytes in the shim's buffer for the next read, whatever the ticket:
    -- the stream owns the bytes, not the registration that timed out or was withdrawn. Take only when a consumer
    -- is bound (a parked table entry, or a raw registration for this ticket); a mismatched take consumes nothing.
    let payloadOf (t : UInt64) : IO (Except IO.Error (Option ByteArray)) := do
      if n == 0 then pure (.ok none)
      else do
        let bytes ← npUvCtxTakeT ctx id (UInt64.ofNat n.toNat) t
        if bytes.size != n.toNat then
          pure (.error (.userError
            "Io: a read completion's bytes were not available for its registration ticket"))
        else
          pure (.ok (some bytes))
    match taken? with
    | some p =>
      match ← payloadOf ticket with
      | .error e    => p.settle (.error e)
      | .ok payload => p.settle (.ok (.read payload))
    | none =>
      if ticket == 0 then
        match ← npRawCtxTake0 ctx id (opIdx .read) with
        | some resume =>
          match ← payloadOf 0 with
          | .error e    => resume (.error e)
          | .ok payload => resume (.ok (.read payload))
        | none => pure ()
      else
        match ← npRawCtxTakeT ctx id (opIdx .read) ticket with
        | some resume =>
          match ← payloadOf ticket with
          | .error e    => resume (.error e)
          | .ok payload => resume (.ok (.read payload))
        | none => pure ()

/-- **A name resolution completed.** The records are exactly `count * 17` bytes; a shorter or longer payload is a
contract defect, reported to the parked caller instead of parsed partially. The slot is released by the shim's
`np_uv_resolved`, which the dispatch thread calls here. -/
private def resolveDone (ctx : UInt64) (loop : TableRef) (token count : UInt32)
    (ticket : UInt64) : IO Unit := do
  let bytes ← npUvCtxResolved ctx token
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == .resolve && p.conn == token && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | none =>
    -- The registration was withdrawn by a cancellation or an abort. The slot has been released above; a
    -- callback that ran after a cancellation is counted by the shim's own late counter, which is the one
    -- authoritative reading for it.
    pure ()
  | some p =>
    if bytes.size != count.toNat * 17 then
      p.settle
        (.error (.userError s!"Io.resolveHost: resolution payload had {bytes.size} bytes, expected {count.toNat * 17}"))
    else
      let addrs := Id.run do
        let mut out : Array Std.Net.SocketAddress := #[]
        for i in [:count.toNat] do
          let off := i * 17
          match bytes[off]! with
          | 4 =>
            out := out.push (.v4 ⟨⟨#v[bytes[off + 1]!, bytes[off + 2]!, bytes[off + 3]!, bytes[off + 4]!]⟩, 0⟩)
          | 6 =>
            let seg (k : Nat) : UInt16 :=
              ((bytes[off + 1 + 2 * k]!.toUInt16 <<< 8) ||| bytes[off + 2 + 2 * k]!.toUInt16)
            out := out.push (.v6 ⟨⟨#v[seg 0, seg 1, seg 2, seg 3, seg 4, seg 5, seg 6, seg 7]⟩, 0⟩)
          | _ => pure ()
        return out
      p.settle (.ok (.resolved addrs))

/-- **A name resolution failed**, with the libuv status that caused it. -/
private def resolveFailed (loop : TableRef) (status token : UInt32) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == .resolve && p.conn == token && p.ticket == ticket)
    set t'
    return found
  if let some p := taken? then
    p.settle (.ok (.resolveFailure (signed status)))
  -- With no registration left, the failure is dropped; a post-cancellation callback is counted by the shim's
  -- late counter, not here.

/-- **An outbound connect succeeded.** The slot is published under the token the carrier registered, so two
connects completing out of order cannot swap their results. -/
private def connectDone (loop : TableRef) (id token : UInt32) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == .connect && p.conn == token && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | some p => p.settle (.ok (.accepted id))
  | none   => pure ()

/-- **An outbound connect failed.** The shim has already closed the slot; the waiter is resolved with the
libuv failure that caused it. -/
private def connectFailed (loop : TableRef) (status token : UInt32) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == .connect && p.conn == token && p.ticket == ticket)
    set t'
    return found
  if let some p := taken? then
    p.settle (.ok (.connectFailure (signed status)))

/-- **A pipe-pair end was adopted.** The loop that received the submission allocated the slot and opened the
descriptor, and the adoption's public identity arrives under the token the adopting step registered. -/
private def pipeAdoptDone (loop : TableRef) (id token : UInt32) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == .adopt && p.conn == token && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | some p => p.settle (.ok (.accepted id))
  | none   => pure ()

/-- **A pipe-pair end could not be adopted.** The shim already closed the descriptor or the initialized handle;
the waiting step settles with libuv's status, carried under the adoption token. -/
private def pipeAdoptFailed (loop : TableRef) (status token : UInt32) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == .adopt && p.conn == token && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | some p => p.settle (.error (← libuvError "a pipe-pair end could not be adopted" (signed status)))
  | none   => pure ()

/-- The pending spawn registered under `token`, and the list without it. -/
private def takePendingSpawn (ps : List PendingSpawn) (token : UInt32) :
    Option PendingSpawn × List PendingSpawn :=
  match ps with
  | [] => (none, [])
  | p :: rest =>
      if p.token == token then (some p, rest)
      else
        let (found, rest') := takePendingSpawn rest token
        (found, p :: rest')

/-- The live-process entry carrying `id`, and the list without it. -/
private def takeLiveProcess (ps : List LiveProcess) (id : UInt32) :
    Option LiveProcess × List LiveProcess :=
  match ps with
  | [] => (none, [])
  | p :: rest =>
      if p.id == id then (some p, rest)
      else
        let (found, rest') := takeLiveProcess rest id
        (found, p :: rest')

/-- Classify a cleanup kill's native status: `none` and `false` on success; otherwise the retained failure and
whether another attempt is permitted (all failures except `ESRCH`). -/
private def classifyCleanupStatus (status : Int) : IO (Option CleanupKillFailure × Bool) := do
  if status == 0 then
    pure (none, false)
  else
    let name ← npUvErrName status.natAbs.toUInt32
    pure (some (.native status name), name != "ESRCH")

/-- Claim and submit one cleanup `SIGKILL` for the cleanup-only entry `id`, outside every table lock. At most
one kill is in flight per process, every submission attempt counts toward `cleanupKillMaxAttempts`, and a queue
refusal is retained in the entry and returned so the cancellation phase can surface it. -/
private def tryCleanupKill (ctx : UInt64) (table : TableRef) (id : UInt32) :
    IO (Option IO.Error) := do
  let claimed? ← table.atomically do
    let t ← get
    let (found, rest) := takeLiveProcess t.liveProcs id
    match found with
    | none => pure (none : Option LiveProcess)
    | some p =>
        if p.needsCleanupKill then
          let p' := { p with cleanup := { p.cleanup with
            attempts := p.cleanup.attempts + 1, inFlight := true, retryWanted := false } }
          set { t with liveProcs := rest ++ [p'] }
          pure (some p)
        else
          set { t with liveProcs := rest ++ [p] }
          pure none
  match claimed? with
  | none => pure none
  | some claimed =>
      let queued ← npUvCtxProcessKillT ctx id 9 0
      if queued == 1 then
        pure none
      else
        table.atomically do
          let t ← get
          let (found, rest) := takeLiveProcess t.liveProcs id
          match found with
          | some p =>
              if p.cleanup.inFlight then
                let p' := { p with cleanup := { p.cleanup with
                  inFlight := false,
                  failure := some .queueRefused,
                  retryWanted := p.cleanup.attempts < cleanupKillMaxAttempts } }
                set { t with liveProcs := rest ++ [p'] }
              else
                set { t with liveProcs := rest ++ [p] }
          | none => pure ()
        pure (some (.userError
          s!"Io.Process cleanup: the loop refused the cleanup kill submission for child process {claimed.pid}"))

/-- Retry any cleanup kill this loop's table still needs, once per driver pass. The retried submissions and
completions are delivered by the loop's ordinary iteration and kill/exit events. -/
private def retryCleanupKills (ctx : UInt64) (table : TableRef) : IO Unit := do
  if !(← table.hasCleanupWork) then return
  let ids ← table.atomically do
    let t ← get
    pure ((t.liveProcs.filter (fun p => p.needsCleanupKill)).map (fun p => p.id))
  for id in ids do
    -- A queue refusal is retained in the entry and surfaces through the release refusal; a retry is bounded.
    let _ ← tryCleanupKill ctx table id
    pure ()

/-- Check whether the continuation may construct a `Process` handle for `id`, and mark a cancelled or
cleanup-only entry before doing so. The entry remains `awaitingDelivery` while construction runs so a concurrent
cancellation still turns it cleanup-only. -/
private def preClaimSpawnDelivery (table : TableRef) (id : UInt32)
    (owner : Task.Cancel) : IO Bool :=
  table.atomically do
    let t ← get
    let (found, rest) := takeLiveProcess t.liveProcs id
    match found with
    | some p =>
        match p.ownership with
        | .awaitingDelivery powner =>
            if ← powner.isSet then
              let p' := { p with ownership := .cleanupOnly }
              set { t with liveProcs := rest ++ [p'] }
              pure false
            else
              set { t with liveProcs := rest ++ [p] }
              pure true
        | .callerOwned =>
            set { t with liveProcs := rest ++ [p] }
            pure true
        | .cleanupOnly =>
            set { t with liveProcs := rest ++ [p] }
            pure false
    | none =>
        pure (!(← owner.isSet))

/-- Turn a live child cleanup-only after its continuation failed before delivery, or after the delivery claim's
completed-settlement reservation lost to a finalized cancellation. -/
private def markSpawnCleanup (table : TableRef) (id : UInt32) : IO Unit :=
  table.atomically do
    let t ← get
    let (found, rest) := takeLiveProcess t.liveProcs id
    match found with
    | some p =>
        let p' := match p.ownership with
          | .cleanupOnly => p
          | _ => { p with ownership := .cleanupOnly }
        set { t with liveProcs := rest ++ [p'] }
    | none => pure ()

/-- Best-effort report of a secondary terminal failure taken over by a commit-point reservation, never
replacing the spawn's primary outcome. -/
private def reportSpawnSecondaryFailure (failure : IO.Error) : IO Unit :=
  -- Best-effort: a failing stderr must never escape and replace the spawn's primary outcome.
  try
    IO.eprintln s!"Io.Process.spawn: terminal completion action failed: {failure}"
  catch _error => pure ()

/-- Atomically claim `id`'s child for delivery under the table lock, returning the delivery decision together
with whether that claim needs a completed-settlement reservation. `true` delivery is caller ownership; `false`
leaves the entry cleanup-only (or the child already reaped while the owner was canceled), so the continuation
calls no `k` and attempts cleanup. A fresh `.callerOwned` flip is committed by reserving the task's completed
settlement outside the table lock; a reservation that loses the settlement (a cancellation finalized between
the flip and the reservation) revokes the entry back to `.cleanupOnly` and returns `false`. From the instant
this function returns `true` with the reservation held, a later cancellation loses and the caller receives the
handle; a cancellation that finalizes before the claim returns `true` leaves any live child cleanup-owned and
the caller sees cancellation. -/
private def claimSpawnDelivery (table : TableRef) (id : UInt32)
    (owner : Task.Cancel) : IO Bool := do
  let (deliver, needsReservation) ← table.atomically do
    let t ← get
    let (found, rest) := takeLiveProcess t.liveProcs id
    match found with
    | some p =>
        match p.ownership with
        | .awaitingDelivery powner =>
            if ← powner.isSet then
              let p' := { p with ownership := .cleanupOnly }
              set { t with liveProcs := rest ++ [p'] }
              pure (false, false)
            else
              let p' := { p with ownership := .callerOwned }
              set { t with liveProcs := rest ++ [p'] }
              pure (true, true)
        | .callerOwned =>
            set { t with liveProcs := rest ++ [p] }
            pure (true, false)
        | .cleanupOnly =>
            set { t with liveProcs := rest ++ [p] }
            pure (false, false)
    | none =>
        pure (!(← owner.isSet), false)
  if !needsReservation then
    return deliver
  let (won, afterFailure, deferredFailure) ← Task.Cancel.reserveCompleted owner none
  match afterFailure with
  | some e => reportSpawnSecondaryFailure e
  | none => pure ()
  match deferredFailure with
  | some e => reportSpawnSecondaryFailure e
  | none => pure ()
  if won then
    return deliver
  else
    markSpawnCleanup table id
    return false

/-- **A spawn submission's result.** The shim stores the seven-word outcome by token because the spawn status,
process identity, pid, three connection identities and direct cleanup kill status do not fit the event record;
the loop thread reads and clears that slot here. A successful launch moves the submission's termination state
into the loop's live-process registry before the parked caller is resumed, so the child can exit immediately
without outrunning its own launch. A successful child with a valid parked owner becomes `awaitingDelivery`; the
continuation claims caller ownership under this same lock only when it delivers the `Process` handle. A
successful child with no valid parked owner, and a post-fork failure that carries a pid/id, become cleanup-only:
the post-fork result's direct kill status is retained with that entry while the typed spawn failure is still
returned, and a cleanup-only child is killed within the bounded attempt budget and reaped by libuv. -/
private def spawnDone (ctx : UInt64) (loop : TableRef) (token : UInt32)
    (ticket : UInt64) : IO Unit := do
  let words ← npUvCtxProcessResult ctx token
  let valid := words.size == 7
  let status := if valid then signed words[0]! else 0
  let id := if valid then words[1]! else 0
  let pid := if valid then words[2]! else 0
  let stdinId := if valid then words[3]! else 0
  let stdoutId := if valid then words[4]! else 0
  let stderrId := if valid then words[5]! else 0
  let cleanupStatus := if valid then signed words[6]! else 0
  let directCleanup ←
    if valid && status != 0 && id != 0 && pid != 0 then
      classifyCleanupStatus cleanupStatus
    else
      pure (none, false)
  -- Removing the pending spawn and installing its live entry are one critical section, so a concurrent
  -- release check sees either the pending spawn or the live child and never a gap between them.
  let (pending?, parked?, entry?) ← loop.atomically do
    let t ← get
    let (pending?, restPending) := takePendingSpawn t.pendingSpawns token
    let (parked?, t1) := t.takeWhere
      (fun p => p.op == .spawn && p.conn == token && p.ticket == ticket)
    let waits ← match pending? with
      | some pending => pure pending.waits
      | none => liftM ProcessWaits.new
    let entry? ←
      if !valid || id == 0 || pid == 0 then
        pure (none : Option LiveProcess)
      else if status != 0 then
        let retryWanted := directCleanup.2 && 1 < cleanupKillMaxAttempts
        pure (some ({ id := id, pid := pid, waits := waits,
                      ownership := .cleanupOnly,
                      cleanup := { attempts := 1, inFlight := false,
                                   failure := directCleanup.1,
                                   retryWanted := retryWanted } } : LiveProcess))
      else
        match pending?, parked? with
        | some _, some p =>
            match p.owner with
            | some owner =>
                if ← owner.isSet then
                  pure (some ({ id := id, pid := pid, waits := waits,
                                ownership := .cleanupOnly } : LiveProcess))
                else
                  pure (some ({ id := id, pid := pid, waits := waits,
                                ownership := .awaitingDelivery owner } : LiveProcess))
            | none =>
                pure (some ({ id := id, pid := pid, waits := waits,
                              ownership := .cleanupOnly } : LiveProcess))
        | _, _ =>
            pure (some ({ id := id, pid := pid, waits := waits,
                          ownership := .cleanupOnly } : LiveProcess))
    let live := match entry? with
      | some e => t1.liveProcs ++ [e]
      | none => t1.liveProcs
    set { t1 with pendingSpawns := restPending, liveProcs := live }
    pure (pending?, parked?, entry?)
  -- A pinned launch's owner-stop registration is one-shot: a settled completion's commit has retired it
  -- already, while a cancelled launch that withdrew its parked entry has not, so retiring is idempotent and
  -- runs on every path out of this result.
  let retirePending : IO Unit :=
    match pending? with
    | some p =>
        match p.retire with
        | some retire => retire
        | none => pure ()
    | none => pure ()
  if !valid then
    match parked? with
    | some p =>
        p.settle (.error (.userError
          s!"Io.Process.spawn: the shim returned {words.size} result words, expected 7"))
    | none => pure ()
    retirePending
    return
  if status != 0 then
    -- A post-fork launch failure can leave a live child whose handle libuv still owns. The live entry
    -- registered above is cleanup-only and retains the direct `SIGKILL` status in `cleanupStatus`; release
    -- names its pid until the exit callback reaps it, while the caller receives the typed spawn failure.
    match parked? with
    | some p => p.settle (.ok (.spawnFailed status))
    | none => pure ()
    let _ ← tryCleanupKill ctx loop id
    retirePending
    return
  match entry? with
  | none =>
      match parked? with
      | some p =>
          p.settle (.error (.userError
            "Io.Process.spawn: the spawn result arrived without a usable child identity"))
      | none => pure ()
  | some e =>
      match e.ownership with
      | .awaitingDelivery _ =>
          match parked? with
          | some p => p.settle (.ok (.spawned id pid stdinId stdoutId stderrId))
          | none =>
              markSpawnCleanup loop id
              let _ ← tryCleanupKill ctx loop id
              pure ()
      | _ =>
          -- No caller owns this child, so it must not be left running and unreaped on the loop.
          if pending?.isNone then
            match parked? with
            | some p =>
                match p.owner with
                | some owner =>
                    if !(← owner.isSet) then
                      p.settle (.error (.userError
                        "Io.Process.spawn: the spawn result arrived without its pending registration"))
                    else pure ()
                | none =>
                    p.settle (.error (.userError
                      "Io.Process.spawn: the spawn result arrived without its pending registration"))
            | none => pure ()
          let _ ← tryCleanupKill ctx loop id
          pure ()
  retirePending

/-- **A child process ended, and libuv has reaped it.** The termination state the launch created is settled
with the typed outcome, so a `wait` that registered before or after this event sees the same result, each
registered waiter through its own route. The live-process entry is removed first: from this point the loop no
longer blocks a release, and the child's handle is already closing. -/
private def processExit (loop : TableRef) (id : UInt32) (term : UInt32)
    (statusWord : UInt64) : IO Unit := do
  let outcome :=
    if term == 0 then ProcessTermination.exited statusWord.toUInt32
    else ProcessTermination.signalled term
  let entry? ← loop.atomically do
    let t ← get
    let (found, rest) := takeLiveProcess t.liveProcs id
    set { t with liveProcs := rest }
    pure found
  match entry? with
  | some lp => lp.waits.settle (.ok outcome)
  | none => pure ()

/-- **A kill submission completed.** Ticket `0` names an internal cleanup kill and updates the cleanup-only
live-process entry's in-flight flag, retained status and retry permission; a nonzero ticket is a public kill,
where zero status means libuv signalled the live child and a refusal names the process by its
generation-bearing identity and reports `ESRCH` when the child had already exited. -/
private def killDone (ctx : UInt64) (loop : TableRef) (id : UInt32) (ticket : UInt64)
    (status : Int) : IO Unit := do
  if ticket == 0 then
    let (failure?, retryable) ← classifyCleanupStatus status
    let updated ← loop.atomically do
      let t ← get
      let (found, rest) := takeLiveProcess t.liveProcs id
      match found with
      | some p =>
          match p.ownership with
          | .cleanupOnly =>
              let p' := { p with cleanup := { p.cleanup with
                inFlight := false,
                failure := failure?,
                retryWanted := retryable && p.cleanup.attempts < cleanupKillMaxAttempts } }
              set { t with liveProcs := rest ++ [p'] }
              pure true
          | _ =>
              set { t with liveProcs := rest ++ [p] }
              pure false
      | none =>
          -- The child was already reaped; there is no cleanup-only entry left to update.
          pure false
    if updated then
      let _ ← tryCleanupKill ctx loop id
      pure ()
    else
      pure ()
  else
    let taken? ← loop.atomically do
      let (found, t') := (← get).takeWhere
        (fun p => p.op == .kill && p.conn == id && p.ticket == ticket)
      set t'
      pure found
    match taken? with
    | some p =>
        if status == 0 then p.settle (.ok .done)
        else p.settle (.error (← libuvError "signalling a child process failed" status))
    | none => pure ()

/-- **A close completed.** The close callback is the only acknowledgement that the native slot has been
released, so a caller that reports a close has to await this event. -/
private def closeDone (loop : TableRef) (id : UInt32) (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == .close && p.conn == id && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | some p => p.settle (.ok .done)
  | none   => pure ()

/-- **A write or a shutdown completed.** A failed write closes the connection for the same reason a failed read
does; a failed shutdown does not, because a shutdown's completion leaves the handle open and a separate close
owns its release. -/
private def opDone (ctx : UInt64) (loop : TableRef) (id : UInt32) (ticket : UInt64)
    (status : Int) (op : Op) : IO Unit := do
  if isDirectTicket ticket then
    -- Direct stamps are used only for writes; a high-bit shutdown completion has no direct slot and is dropped
    -- rather than consulted against the general raw registry.
    if op == .write then
      directWriteDone ctx id ticket status
      if status != 0 then
        markConnClosedById loop id
    return
  let taken? ←
    if (op == .write || op == .shutdown) && !(← TableRef.hasWriteOrShutdownParked loop) then
      pure none
    else
      loop.atomically do
        let (found, t') := (← get).takeWhere
          (fun p => p.op == op && p.conn == id && p.ticket == ticket)
        set t'
        return found
  if status == 0 then
    match taken? with
    | some p => p.settle (.ok .done)
    | none   => rawResume ctx id op ticket (.ok .done)
  else
    let e ← libuvError
      (if op == .write then "a socket write failed" else "shutting a socket's write side down failed") status
    match taken? with
    | some p => p.settle (.error e)
    | none   => rawResume ctx id op ticket (.error e)
    if op == .write then
      unless (← npUvCtxCloseT ctx id 0) == 1 do
        throw (IO.userError "Io: the shim refused to close a write-broken connection")
      markConnClosedById loop id

/-- A signal watch's result: decode the `EV_SIGNAL` record and settle the waiter registered on `waiter` with the
typed outcome. The waiter's route was stored when it was registered, so the resumed step takes it exactly as a
socket completion's would. The cell is a parameter because each loop keeps its own; the default context's is
`signalWaiterRef`. A malformed record throws from `decodeSignalEvent` rather than inventing a result, and the
waiter then stays armed for teardown to refuse. -/
private def signalEventOf
    (waiter : Std.Mutex (Option SignalWaiter))
    (outcome? : Option (Std.Mutex (Option SignalWaiterObservation)))
    (conn arg : UInt32) (ticket : UInt64)
    (armed? : Option LeanIn.Runtime.AtomicUInt64 := none) : IO Unit := do
  let value ← decodeSignalEvent conn arg ticket
  resolveSignalWaiterOf waiter outcome? .resolved value armed?

/-- **Watch a signal on the default context** from a thread that owns no carrier loop. The same one-watcher
serialization applies as on a carrier loop, and a submission the shim refuses withdraws the recorded waiter. -/
private def signalWatchDefault (ctx : Task.Ctx) (signum : Nat) (repeating : Bool)
    (cell : Task.Join (Except IO.Error Int)) (push : Task.Item → BaseIO Unit) : IO Unit := do
  let entry : SignalWaiter :=
    { signum := signum, cell := cell, deferred := false, route := ctx.routeAt
      deliver := push, cancel := pure () }
  signalWaiterRef.atomically do set (some entry)
  let ok ← npUvSignalWatch signum.toUInt32 (if repeating then 1 else 0)
  unless ok == 1 do
    signalWaiterRef.atomically do set (none : Option SignalWaiter)
    throw (IO.userError "Io.signalWatch: the shim refused the signal watch")

/-- **Watch a signal with the awaiting step's context**: submit a one-shot or repeating watch to the loop and
register the cell the shim's `EV_SIGNAL` resolves with the typed result. This is the entry `Runtime.Leaf.awaitSignal`
uses; the released `signalWatch` name below keeps the 0.12 signature. The watch is a submission the loop applies
on its own thread, like every other operation on it; the signal itself ends the loop's park, so no separate wake
is needed. The watch goes to the loop of the carrier the step runs on, so its completion is delivered by that
loop's own driver.

`repeating` false stops the native watcher after the first delivery; true leaves it armed. Either way this call
registers exactly one waiter for the next delivery, so a caller that wants a second wait submits it after the
first has resolved — one watcher per loop, caller-serialized, with no support for overlapping submissions.

An accepted setup failure arrives as the waiter's typed `.error`, carrying the exact failing operation and
signed status: a failed `uv_signal_init` publishes no initialized watcher and closes nothing, while a failed
`uv_signal_start` closes the initialized handle once and balances its reference. A submission the shim refuses
at the queue is thrown here instead, because no watcher was queued. After a start failure the same context must
not be asked to watch again; it is torn down and a fresh loop used instead, because the failed handle is
closing rather than reusable.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def signalWatchWith (ctx : Task.Ctx) (signum : Nat) (repeating : Bool)
    (cell : Task.Join (Except IO.Error Int)) : IO Unit := do
  match ← currentCarrierLoop? with
  | some l => l.signalWatch ctx signum repeating cell ctx.resumeShared
  | none   => signalWatchDefault ctx signum repeating cell ctx.resumeShared

/-- **Watch a signal (the released 0.12 entry).** The released signature names no step context, so the caller's
`push` is installed as the shared route of an unbound context — one carrying no owner-stop capability — and the
ownered form registers the waiter through it. The settlement is therefore exactly the released no-capability
publish; no stop registration is made, because the released caller had no step context to settle on. The
reported type and the route behaviour are the released ones; `Runtime.Leaf.awaitSignal` uses `signalWatchWith`
directly.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def signalWatch (signum : Nat) (repeating : Bool) (cell : Task.Join (Except IO.Error Int))
    (push : Task.Item → BaseIO Unit) : IO Unit := do
  let ctx := Task.Ctx.unbound (← Task.Cancel.new) push
  match ← currentCarrierLoop? with
  | some l => l.signalWatch ctx signum repeating cell push
  | none   => signalWatchDefault ctx signum repeating cell push

/-! ## UDP datagram bindings

The native `np_uv_udp_*` family carries datagram handles: bind, send, recv with an allocation sized to the
caller's `maxSize`, close, and the two result readers (the bound address and a completed receive's
payload, source address, sender's actual datagram size and truncation flag). The receive path arms exactly one
datagram per submitted receive and the kernel reports truncation honestly; the bindings route a new handle's
submission to the calling thread's own carrier loop where it has one and to the default context otherwise,
mirroring `npUvConnect`/`npUvRunNowait`. An established handle's operations name the context that owns it, as
`ConnImpl.ctx` does. -/

@[extern "np_uv_udp_bind"] private opaque npUvUdpBindPlain (ctx : UInt64) (family : UInt32)
  (addr : @& ByteArray) (port token : UInt32) : IO UInt32

@[extern "np_uv_udp_bind_t"] private opaque npUvUdpBindT (ctx : UInt64) (family : UInt32)
  (addr : @& ByteArray) (port token : UInt32) (ticket : UInt64) : IO UInt32

@[extern "np_uv_udp_send"] private opaque npUvUdpSendPlain (ctx : UInt64) (id : UInt32)
  (bytes : @& ByteArray) (family : UInt32) (addr : @& ByteArray) (port : UInt32) : IO UInt32

@[extern "np_uv_udp_send_t"] private opaque npUvUdpSendT (ctx : UInt64) (id : UInt32)
  (bytes : @& ByteArray) (family : UInt32) (addr : @& ByteArray) (port : UInt32) (ticket : UInt64) :
  IO UInt32

@[extern "np_uv_udp_recv"] private opaque npUvUdpRecvPlain (ctx : UInt64) (id : UInt32)
  (maxSize : UInt64) : IO UInt32

@[extern "np_uv_udp_recv_t"] private opaque npUvUdpRecvT (ctx : UInt64) (id : UInt32)
  (maxSize : UInt64) (ticket : UInt64) : IO UInt32

@[extern "np_uv_udp_close"] private opaque npUvUdpClosePlain (ctx : UInt64) (id : UInt32) : IO UInt32

@[extern "np_uv_udp_close_t"] private opaque npUvUdpCloseT (ctx : UInt64) (id : UInt32)
  (ticket : UInt64) : IO UInt32

/-- The bound address the shim recorded for datagram handle `id`, packed as the listener bind result is
(`[family][address bytes][port big endian]`), or the empty array when the handle is gone. -/
@[extern "np_uv_udp_bound"] private opaque npUvUdpBound (ctx : UInt64) (id : UInt32) : IO ByteArray

/-- Take the completed receive for `(id, ticket)` as packed bytes: an 8-byte little-endian sender datagram
size, one truncation byte, one source-address-length byte, the packed source address, then the copied payload.
An absent result is the empty array. -/
@[extern "np_uv_udp_recv_result"] private opaque npUvUdpRecvResult (ctx : UInt64) (id : UInt32)
  (ticket : UInt64) : IO ByteArray

/-- **The stable message a closed descriptor source reports.** Operations on a source after close refuse with
this voice. -/
def ioSourceClosedMessage : String := "IoSource: the source is closed"

/-- **The stable closed-source refusal.** A `userError` carrying `ioSourceClosedMessage`. -/
def ioSourceClosedError : IO.Error := .userError ioSourceClosedMessage

/-- Whether `error` is the stable closed-source refusal reported by `ioSourceClosedError`. -/
def isIoSourceClosed (error : IO.Error) : Bool :=
  match error with
  | .userError message => message == ioSourceClosedMessage
  | _ => false

/-- **The stable message a busy descriptor source reports.** A second outstanding wait, read or write refuses
with this voice. -/
def ioSourceBusyMessage : String := "IoSource: an operation is already outstanding"

/-- **The stable busy-source refusal.** A `userError` carrying `ioSourceBusyMessage`. -/
def ioSourceBusyError : IO.Error := .userError ioSourceBusyMessage

/-- Whether `error` is the stable busy-source refusal reported by `ioSourceBusyError`. -/
def isIoSourceBusy (error : IO.Error) : Bool :=
  match error with
  | .userError message => message == ioSourceBusyMessage
  | _ => false

/-- **The stable message for an operation settled by a close before it executed.** -/
def ioSourceClosedBeforeCompletionMessage : String :=
  "IoSource: the source was closed before the operation completed"

/-- **The closed-before-completion refusal.** A `userError` carrying
`ioSourceClosedBeforeCompletionMessage`. -/
def ioSourceClosedBeforeCompletionError : IO.Error :=
  .userError ioSourceClosedBeforeCompletionMessage

/-- Whether `error` is the closed-before-completion refusal reported by
`ioSourceClosedBeforeCompletionError`. -/
def isIoSourceClosedBeforeCompletion (error : IO.Error) : Bool :=
  match error with
  | .userError message => message == ioSourceClosedBeforeCompletionMessage
  | _ => false

@[extern "np_uv_ctx_io_open"] private opaque npUvCtxIoOpen (ctx : UInt64) (fd : UInt32)
  (owned : UInt32) (token : UInt32) (ticket : UInt64) : IO UInt32

@[extern "np_uv_ctx_io_wait"] private opaque npUvCtxIoWait (ctx : UInt64) (id : UInt32)
  (mask : UInt32) (ticket : UInt64) : IO UInt32

@[extern "np_uv_ctx_io_read"] private opaque npUvCtxIoRead (ctx : UInt64) (id : UInt32)
  (size : UInt64) (ticket : UInt64) : IO UInt32

@[extern "np_uv_ctx_io_write"] private opaque npUvCtxIoWrite (ctx : UInt64) (id : UInt32)
  (bytes : @& ByteArray) (ticket : UInt64) : IO UInt32

@[extern "np_uv_ctx_io_cancel"] private opaque npUvCtxIoCancel (ctx : UInt64) (id : UInt32)
  (ticket : UInt64) : IO UInt32

@[extern "np_uv_ctx_io_close"] private opaque npUvCtxIoClose (ctx : UInt64) (id : UInt32)
  (ticket : UInt64) : IO UInt32

@[extern "np_uv_ctx_io_take"] private opaque npUvCtxIOTake (ctx : UInt64) (id : UInt32)
  (ticket : UInt64) : IO ByteArray

@[extern "np_uv_ctx_io_fd"] private opaque npUvCtxIoFd (ctx : UInt64) (id : UInt32) : IO UInt32

/-- The loop context a new datagram handle's submission belongs on: the calling carrier's own context when it
has one, and the default context otherwise. -/
private def udpRouteCtx : IO UInt64 := do
  match ← currentCarrierLoop? with
  | some l => pure l.nativeHandle
  | none => pure 0

/-- **Submit a datagram bind** on the calling thread's own loop when it has one and on the default context
otherwise. `ticket` is the private registration that awaits it (0 for no waiter).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvUdpBind (family : UInt32) (addr : ByteArray) (port token : UInt32) (ticket : UInt64) : IO UInt32 := do
  let ctx ← udpRouteCtx
  if ticket == 0 then npUvUdpBindPlain ctx family addr port token
  else npUvUdpBindT ctx family addr port token ticket

/-- **Submit a datagram send** on the calling thread's own loop when it has one and on the default context
otherwise.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvUdpSend (id : UInt32) (payload : ByteArray) (family : UInt32) (addr : ByteArray) (port : UInt32)
    (ticket : UInt64) : IO UInt32 := do
  let ctx ← udpRouteCtx
  if ticket == 0 then npUvUdpSendPlain ctx id payload family addr port
  else npUvUdpSendT ctx id payload family addr port ticket

/-- **Submit a datagram receive** on the calling thread's own loop when it has one and on the default context
otherwise.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvUdpRecv (id : UInt32) (maxSize : UInt64) (ticket : UInt64) : IO UInt32 := do
  let ctx ← udpRouteCtx
  if ticket == 0 then npUvUdpRecvPlain ctx id maxSize
  else npUvUdpRecvT ctx id maxSize ticket

/-- **Submit a datagram close** on the calling thread's own loop when it has one and on the default context
otherwise.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvUdpClose (id : UInt32) (ticket : UInt64) : IO UInt32 := do
  let ctx ← udpRouteCtx
  if ticket == 0 then npUvUdpClosePlain ctx id
  else npUvUdpCloseT ctx id ticket

/-- Take the parked datagram operation matching `(op, conn, ticket)` out of its loop's table. -/
private def udpTakeParked (loop : TableRef) (op : Op) (conn : UInt32) (ticket : UInt64) :
    IO (Option Parked) :=
  loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == op && p.conn == conn && p.ticket == ticket)
    set t'
    return found

/-- Decode a packed completed receive: sender datagram size, truncation flag, packed source address and the
copied payload bytes. -/
private def decodeUdpRecv (raw : ByteArray) :
    Except String (ByteArray × Std.Net.SocketAddress × Nat × Bool) :=
  if raw.size < 10 then
    .error "the receive completion carried no result"
  else
    let byte (i : Nat) : UInt64 := raw[i]!.toUInt64
    let size : UInt64 := byte 0 ||| (byte 1 <<< 8) ||| (byte 2 <<< 16) ||| (byte 3 <<< 24) |||
      (byte 4 <<< 32) ||| (byte 5 <<< 40) ||| (byte 6 <<< 48) ||| (byte 7 <<< 56)
    let truncated := raw[8]! != 0
    let srcLen := raw[9]!.toNat
    if raw.size < 10 + srcLen then
      .error "the receive completion's source address is truncated"
    else
      match unpackSockAddr (raw.extract 10 (10 + srcLen)) with
      | none => .error "the receive completion carried an unreadable source address"
      | some source =>
          .ok (raw.extract (10 + srcLen) raw.size, source, size.toNat, truncated)

private def udpBindDone (loop : TableRef) (id token : UInt32) (ticket : UInt64) : IO Unit := do
  match ← udpTakeParked loop .udpBind token ticket with
  | some p => p.settle (.ok (.accepted id))
  | none => pure ()

private def udpBindFailed (loop : TableRef) (token : UInt32) (status : Int)
    (ticket : UInt64) : IO Unit := do
  match ← udpTakeParked loop .udpBind token ticket with
  | some p => p.settle (.ok (.udpFailure status))
  | none => pure ()

private def udpSendDone (loop : TableRef) (id : UInt32) (status : Int)
    (ticket : UInt64) : IO Unit := do
  match ← udpTakeParked loop .udpSend id ticket with
  | some p =>
      if status == 0 then p.settle (.ok .done)
      else p.settle (.error (← libuvError "Io.udpSend: a datagram send failed" status))
  | none => pure ()

private def udpRecvDone (ctx : UInt64) (loop : TableRef) (id : UInt32) (status : Int)
    (ticket : UInt64) : IO Unit := do
  let taken? ← udpTakeParked loop .udpRecv id ticket
  if status < 0 then
    let e ← libuvError "Io.udpRecv: a datagram receive failed" status
    match taken? with
    | some p => p.settle (.error e)
    | none => pure ()
  else
    let raw ← npUvUdpRecvResult ctx id ticket
    match taken? with
    | some p =>
        match decodeUdpRecv raw with
        | .ok (payload, source, datagramSize, truncated) =>
            p.settle (.ok (.datagram payload source datagramSize truncated))
        | .error msg => p.settle (.error (.userError s!"Io.udpRecv: {msg}"))
    | none => pure ()

private def udpRecvClosed (loop : TableRef) (id : UInt32) (ticket : UInt64) : IO Unit := do
  match ← udpTakeParked loop .udpRecv id ticket with
  | some p => p.settle (.ok .recvClosed)
  | none => pure ()

private def udpCloseDone (loop : TableRef) (id : UInt32) (ticket : UInt64) : IO Unit := do
  match ← udpTakeParked loop .udpClose id ticket with
  | some p => p.settle (.ok .done)
  | none => pure ()

/-- Take the parked descriptor source operation matching `(op, conn, ticket)` out of its loop's table. -/
private def sourceTakeParked (loop : TableRef) (op : Op) (conn : UInt32) (ticket : UInt64) :
    IO (Option Parked) :=
  loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.op == op && p.conn == conn && p.ticket == ticket)
    set t'
    return found

private def sourceOpenDone (loop : TableRef) (id token : UInt32) (ticket : UInt64) : IO Unit := do
  match ← sourceTakeParked loop .ioOpen token ticket with
  | some p => p.settle (.ok (.sourceOpened id))
  | none => pure ()

private def sourceOpenFailed (loop : TableRef) (token : UInt32) (status : Int)
    (ticket : UInt64) : IO Unit := do
  let e ← libuvError "IoSource.adopt/register: registering the source failed" status
  match ← sourceTakeParked loop .ioOpen token ticket with
  | some p => p.settle (.error e)
  | none => pure ()

private def sourceReadyDone (loop : TableRef) (id : UInt32) (flags : UInt32)
    (ticket : UInt64) : IO Unit := do
  let ready : IoReady :=
    { readable := (flags &&& 1) != 0
      writable := (flags &&& 2) != 0
      disconnect := (flags &&& 4) != 0
      prioritized := (flags &&& 8) != 0 }
  match ← sourceTakeParked loop .ioWait id ticket with
  | some p => p.settle (.ok (.sourceReady ready))
  | none => pure ()

private def sourceReadDone (ctx : UInt64) (loop : TableRef) (id : UInt32) (arg : UInt32)
    (ticket : UInt64) : IO Unit := do
  let taken? ← sourceTakeParked loop .ioRead id ticket
  if arg == 0xFFFFFFFF then
    match taken? with
    | some p => p.settle (.ok (.sourceRead none))
    | none => pure ()
  else
    let bytes ← npUvCtxIOTake ctx id ticket
    match taken? with
    | some p => p.settle (.ok (.sourceRead (some bytes)))
    | none => pure ()

private def sourceWriteDone (loop : TableRef) (id : UInt32) (count : UInt32)
    (ticket : UInt64) : IO Unit := do
  match ← sourceTakeParked loop .ioWrite id ticket with
  | some p => p.settle (.ok (.sourceWrote count.toNat))
  | none => pure ()

private def sourceOpName : Op → String
  | .ioOpen => "IoSource.adopt/register: registering the source failed"
  | .ioWait => "IoSource.waitReady: waiting for readiness failed"
  | .ioRead => "IoSource.read: a read failed"
  | .ioWrite => "IoSource.write: a write failed"
  | _ => "IoSource: an operation failed"

private def sourceFailDone (loop : TableRef) (id : UInt32) (status : Int)
    (ticket : UInt64) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere
      (fun p => p.conn == id && p.ticket == ticket &&
        (p.op == .ioOpen || p.op == .ioWait || p.op == .ioRead || p.op == .ioWrite))
    set t'
    return found
  match taken? with
  | none => pure ()
  | some p =>
      if status == -16 then
        p.settle (.error ioSourceBusyError)
      else if status == -4096 then
        p.settle (.error ioSourceClosedBeforeCompletionError)
      else do
        let e ← libuvError (sourceOpName p.op) status
        p.settle (.error e)

private def sourceCloseDone (loop : TableRef) (id : UInt32) (status : Int)
    (ticket : UInt64) : IO Unit := do
  if ticket == 0 then pure ()
  else
    match ← sourceTakeParked loop .ioClose id ticket with
    | some p =>
        if status == 0 then p.settle (.ok .sourceClosed)
        else p.settle (.error (← libuvError "IoSource.close: closing the source failed" status))
    | none => pure ()

/-- **Deliver one batch of shim events**, in the order the shim recorded them. Each record is the established
`(kind, conn, arg)` prefix followed by a fifth 64-bit word, low then high: the private registration ticket, or
the child's exit status on a process-exit record. An unrecognised kind, or an overflowed queue, is a defect in
this file's contract with `c/netuv.c` rather than a connection's behaviour, so it throws and the loop thread
dies loudly instead of continuing with a queue it cannot read. `ctx` names the context the events came from, and `signal` the waiter its watcher registered. -/
private def dispatch (ctx : UInt64) (loop : TableRef)
    (signal : Std.Mutex (Option SignalWaiter))
    (outcome? : Option (Std.Mutex (Option SignalWaiterObservation)))
    (evs : Array UInt32)
    (armed? : Option LeanIn.Runtime.AtomicUInt64 := none) : IO Unit := do
  let mut i := 0
  while i + 4 < evs.size do
    let kind := evs[i]!
    let conn := evs[i + 1]!
    let arg  := evs[i + 2]!
    let ticket : UInt64 := evs[i + 3]!.toUInt64 ||| (evs[i + 4]!.toUInt64 <<< 32)
    i := i + 5
    match kind.toNat with
    | 1 => arrive ctx loop conn                                         -- accepted
    | 2 => readDone ctx loop conn ticket (signed arg)                   -- read completed
    | 3 => opDone ctx loop conn ticket (signed arg) .write              -- write completed
    | 4 => opDone ctx loop conn ticket (signed arg) .shutdown           -- shutdown completed
    | 5 => throw (IO.userError "Io: the shim's event queue overflowed; the loop was not being drained")
    | 6 => noSlot loop                                                  -- no free connection slot
    | 7 => signalEventOf signal outcome? conn arg ticket armed?          -- a signal watch's result (discriminator in arg)
    | 8 => connectDone loop conn arg ticket                             -- outbound connect succeeded
    | 9 => connectFailed loop conn arg ticket                           -- outbound connect failed
    | 10 => closeDone loop conn ticket                                  -- native close acknowledged
    | 11 => resolveDone ctx loop conn arg ticket                        -- a name resolution completed
    | 12 => resolveFailed loop arg conn ticket                          -- a name resolution failed (token in conn)
    | 13 => acceptFailed loop (signed arg)                              -- an accept failed (the cause is `arg`)
    | 14 => pipeAdoptDone loop conn arg ticket                          -- a pipe end was adopted (token in arg)
    | 15 => pipeAdoptFailed loop conn arg ticket                        -- a pipe end could not be adopted
    | 16 => rehomed ctx loop conn ticket                                -- the target adopted a rehomed connection
    | 17 => rehomeFailed loop (signed arg) ticket                       -- a rehome was refused on this loop
    | 18 => rehomeFinished loop ticket                                  -- the source loop applied a move's commit
    | 19 => spawnDone ctx loop conn ticket                              -- a spawn submission's result (token in conn)
    | 20 => processExit loop conn arg ticket                            -- a child exited (signal in arg, status in ticket)
    | 21 => killDone ctx loop conn ticket (signed arg)                  -- a kill submission completed (ticket 0 cleanup)
    | 22 => signalWatcherEvent ctx conn arg ticket                      -- a per-delivery signal watcher's result (token in ticket)
    | 23 => udpBindDone loop conn arg ticket                            -- a datagram bind completed (id in conn, token in arg)
    | 24 => udpBindFailed loop conn (signed arg) ticket                 -- a datagram bind failed (token in conn)
    | 25 => udpSendDone loop conn (signed arg) ticket                   -- a datagram send completed (id in conn)
    | 26 => udpRecvDone ctx loop conn (signed arg) ticket               -- a datagram receive completed (id in conn)
    | 27 => udpRecvClosed loop conn ticket                              -- an armed receive settled as none by close
    | 28 => udpCloseDone loop conn ticket                               -- a datagram close was acknowledged
    | 29 => ownerReadDone ctx loop conn ticket (signed arg)             -- an owner-lane direct read completed
    | 30 => sourceOpenDone loop conn arg ticket                         -- a source was registered (id in conn, token in arg)
    | 31 => sourceOpenFailed loop arg (signed conn) ticket              -- a source registration failed (token in arg, status in conn)
    | 32 => sourceReadyDone loop conn arg ticket                        -- a source readiness wait completed (id in conn, flags in arg)
    | 33 => sourceReadDone ctx loop conn arg ticket                     -- a source read completed (id in conn, count or EOF sentinel in arg)
    | 34 => sourceWriteDone loop conn arg ticket                        -- a source write completed (id in conn, accepted count in arg)
    | 35 => sourceFailDone loop conn (signed arg) ticket                -- a source operation failed (id in conn, status in arg)
    | 36 => sourceCloseDone loop conn (signed arg) ticket               -- a source close was acknowledged (id in conn, status in arg)
    | k => throw (IO.userError s!"Io: unknown libuv event kind {k}")

/-- A due pop: the remaining wheel with no due entry, or the remaining wheel with the due timers removed. -/
private inductive PopDue where
  | none (wheel : Std.TreeMap Nat (Array WheelTimer))
  | some (wheel : Std.TreeMap Nat (Array WheelTimer)) (timers : Array WheelTimer)

private instance : Nonempty PopDue :=
  ⟨PopDue.none Std.TreeMap.empty⟩

/-- Pop every wheel entry whose deadline has passed, earliest first, leaving only future timers. The map is
keyed on the deadline, so this is one `minEntry?`/`erase` per *due* deadline — `O(k log n)` for `k` due, and a
single `O(log n)` peek when nothing is due — never a scan of the timers still waiting. -/
private partial def popDue (wheel : Std.TreeMap Nat (Array WheelTimer)) (now : Nat) : PopDue :=
  match wheel.minEntry? with
  | some (d, ts) =>
    if d ≤ now then
      match popDue (wheel.erase d) now with
      | PopDue.none w => PopDue.some w ts
      | PopDue.some w rest => PopDue.some w (ts ++ rest)
    else PopDue.none wheel
  | none => PopDue.none wheel

/-- What a wheel hand-off found: nothing pending, the earliest remaining deadline, or the due timers. -/
private inductive WheelPop where
  | empty
  | pending (next : Nat)
  | due (timers : Array WheelTimer)

/-- Publish whether the default wheel still holds a live timer. -/
@[inline] private def defaultWheelPublish (m : DefaultLoopMirrors)
    (w : Std.TreeMap Nat (Array WheelTimer)) : BaseIO Unit :=
  LeanIn.Runtime.AtomicUInt64.storeRelease m.wheelRef
    (if w.size == 0 then (0 : UInt64) else 1)

/-- Publish whether the default hand-off queue still holds a queued timer. -/
@[inline] private def defaultTimerPublish (m : DefaultLoopMirrors) (ts : List WheelTimer) : BaseIO Unit :=
  LeanIn.Runtime.AtomicUInt64.storeRelease m.timerPending
    (if ts.isEmpty then (0 : UInt64) else 1)

/-- Move `fresh` timers into the default wheel and pop every due timer in the one wheel lock, also returning
the earliest remaining deadline when nothing was due. -/
private def defaultMoveAndPopDue (m : DefaultLoopMirrors) (now : Nat) (fresh : List WheelTimer) :
    IO WheelPop :=
  wheelRef.atomically do
    let w ← get
    let w1 := fresh.foldl (fun acc t =>
      match acc.get? t.deadline with
      | some ts => acc.insert t.deadline (ts.push t)
      | none    => acc.insert t.deadline #[t]) w
    match popDue w1 now with
    | PopDue.none w2 =>
        set w2
        defaultWheelPublish m w2
        match w2.minKey? with
        | some next => return WheelPop.pending next
        | none => return WheelPop.empty
    | PopDue.some w2 due =>
        set w2
        defaultWheelPublish m w2
        return WheelPop.due due

/-- Hand the default `timerPending` into the wheel and pop due timers, skipping both locks when the mirrors
report both halves empty; when only the wheel holds work, its due pop and earliest-deadline peek share one
lock. The lock order is `timerPending` then `wheelRef`, the order retirement scans take. -/
private def defaultPopWheelDue (m : DefaultLoopMirrors) (now : Nat) : IO WheelPop := do
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire m.timerPending) != 0 then
    timerPending.atomically do
      let ps ← get
      if ps.isEmpty then
        LeanIn.Runtime.AtomicUInt64.storeRelease m.timerPending 0
        if (← LeanIn.Runtime.AtomicUInt64.loadAcquire m.wheelRef) == 0 then
          return .empty
        else
          let move : IO WheelPop := defaultMoveAndPopDue m now []
          liftM move
      else
        set ([] : List WheelTimer)
        LeanIn.Runtime.AtomicUInt64.storeRelease m.timerPending 0
        let fresh := ps.reverse
        let move : IO WheelPop := defaultMoveAndPopDue m now fresh
        liftM move
  else if (← LeanIn.Runtime.AtomicUInt64.loadAcquire m.wheelRef) == 0 then
    return .empty
  else
    defaultMoveAndPopDue m now []

/-- **Is a listener bound?** Whether the loop has accepted connections whose final bytes it owes — the exit
flush's condition.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def hasListener : IO Bool := return (← loopRef.get).isSome

private initialize stallRef : Std.Mutex StallRegistry ← Std.Mutex.new Std.TreeMap.empty

/-- Publish whether the default stall registry still holds a live slot. -/
@[inline] private def defaultStallPublish (m : DefaultLoopMirrors) (reg : StallRegistry) : BaseIO Unit :=
  LeanIn.Runtime.AtomicUInt64.storeRelease m.stallRef
    (if reg.size == 0 then (0 : UInt64) else 1)

private def defaultStallInsert (m : DefaultLoopMirrors) (slot : StallSlot) : IO Unit :=
  stallRef.atomically do
    let reg' := stallInsertSlot (← get) slot
    set reg'
    defaultStallPublish m reg'

private def defaultStallErase (m : DefaultLoopMirrors) (ticket : UInt64) : IO Unit :=
  stallRef.atomically do
    let reg' := stallEraseSlot (← get) ticket
    set reg'
    defaultStallPublish m reg'

/-- The earliest slot deadline, if any: the driver folds it into its poll timeout. -/
private def stallNext : IO NextDue := do
  let m ← defaultLoopMirrors
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire m.stallRef) == 0 then return .none
  stallRef.atomically do pure (stallNextDue (← get))

/-- Whether any raw operation is outstanding (temporary diagnostic). -/
private def stallLive : IO Bool := do
  let m ← defaultLoopMirrors
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire m.stallRef) == 0 then return false
  stallRef.atomically do pure ((← get).size != 0)

/-- Close the expired slots: take them out under the lock, then withdraw their reads and resume them outside it,
so a late completion is dropped rather than resuming a machine that has moved on. -/
private def sweepDue : IO Bool := do
  let m ← defaultLoopMirrors
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire m.stallRef) == 0 then return false
  let now ← IO.monoNanosNow
  let due? ← stallRef.atomically do
    let reg ← get
    match stallTakeDue reg now with
    | .none reg' =>
        defaultStallPublish m reg'
        pure (none : Option (Array StallSlot))
    | .some reg' due =>
        set reg'
        defaultStallPublish m reg'
        pure (some due)
  match due? with
  | none => return false
  | some due =>
      for slot in due do
        rawResume 0 slot.id .read slot.ticket (.ok .timedOut)
      pure true

/-- How one drive of the default context's loop ended. `drove` means it did something for the loop and may be
driven again; `idle` means there was nothing to drive, which is a decision a pump takes only after rechecking
for work a producer recorded behind its last drain; `stopped` means the shim reported its loop stopped, so no
later iteration can find anything to drive. -/
private inductive DefaultDriveOutcome where
  | drove
  | idle
  | stopped

/-- **One pump of the default context**, its only driver. Drain the timers carriers scheduled into the default
wheel, fire every one that has come due, run one shim iteration parked on the earliest remaining deadline, and
dispatch what it records to the bound listener's table if there is one. The single-carrier fallback driver
(`blockOnIo`) calls this on its idle step; the pump thread the multi-carrier and virtual-clock entries start
loops on it — never both at once. `Io.driveOnce` is the public entry that sends a caller-owned loop to
`CarrierLoop.driveOnce` and everything else here.

`ownedWorkOnly` selects the nothing-to-drive test (see below): `blockOnIo`, which has taken the loop over,
passes `true` so it parks unless its *own* executor has loop work; the pump passes `false` so it keeps serving a
bound listener.

The outcome keeps a loop the shim has stopped apart from one with nothing to drive. Both end a driver's turn,
but the pump's exit handoff must recheck for work behind an idle loop and must not recheck behind a stopped one,
which no later iteration could drive. -/
private def driveOnceDefaultOutcome (ownedWorkOnly : Bool) (idleWaitMs : Option Nat := none) :
    IO DefaultDriveOutcome := do
  let now ← IO.monoNanosNow
  match ← loopRef.get with
  | some table => retryCleanupKills 0 table
  | none => pure ()
  -- A slot whose deadline has passed is closed here, on the driver: its resume enqueues work (or ends the
  -- connection), so the driver returns rather than parking with that work pending.
  if ← sweepDue then return .drove
  let mirrors ← defaultLoopMirrors
  -- Same critical section and lock order as the carrier hand-off: the move into the wheel and a retirement
  -- scan cannot observe a timer that sits in neither half. Both mirrors zero skips both locks, and the returned
  -- wheel deadline is the earliest remaining one from the same lock.
  let wheel ← defaultPopWheelDue mirrors now
  match wheel with
  | .due due =>
      for t in due do
        if ← Task.Cancel.isSet t.cancel then t.onCancel else t.fire
      -- Firing a timer enqueued its continuation on the executor's inject. If any fired, that work is ready now,
      -- so harvest socket events *without* parking and return: the driver runs those continuations before it
      -- would block again. Parking here instead is the hang — the poll cannot see the executor's queue.
      --
      -- The table this drive started with. The shim drops every record from an earlier loop epoch, so a restart
      -- cannot make an event from the retired loop land in a table installed after the native call.
      let table? ← loopRef.get
      let active ← npUvRunNowaitDefault
      match table? with
      | some table => dispatch 0 table signalWaiterRef none (← npUvCtxEventsTicketed 0)
      | none => pure ()
      noteDefaultDispatchPass
      return (if active == 2 then .stopped else .drove)
  | .empty | .pending _ =>
      let wheelNext : NextDue := match wheel with
        | .pending next => .at next
        | _ => .none
      let stallDue ← stallNext
      let nextDue := NextDue.merge wheelNext stallDue
      -- What counts as "nothing to drive" depends on the driver. The **pump** exists to serve a *bound* listener
      -- for a driver that never takes the loop over (`blockOnWith`, the virtual-clock entries): it must keep
      -- pumping while a listener is bound, because the accept that gives it work is registered by a task the pump
      -- itself has not yet run — parking on an empty `parked` table here would strand that accept forever. The
      -- **single-carrier driver** (`blockOnIo`) *has* taken the loop over, so a bound listener it does not own —
      -- one a drained executor left behind — is not work for it: it must condvar-park on its own executor's empty
      -- queues (a bare `Join` wait, like the handlebench's), not loop-park on another executor's listener, or a
      -- reader of the parked count spins on it.
      -- A child the loop owns is work for it even when no operation is parked: the exit is delivered by a loop
      -- iteration, and a `wait` is awaiting the child's termination cell rather than a parked entry.
      let watchersArmed ← signalWatcherArmed 0
      let table? ← loopRef.get
      let nothingOne ← if ownedWorkOnly then
          match table? with
          | none => pure (!watchersArmed)
          | some table => pure (!(← table.isBusy) && !watchersArmed)
        else do
          let processLive ← match table? with
            | some table =>
                if !(← table.isBusy) then pure false
                else table.atomically do pure (← get).processLive
            | none => pure false
          pure (!table?.isSome && !processLive && !watchersArmed)
      -- A raw operation is loop work even though it is not in the Join-based parked table. So is a native
      -- resolution libuv still holds: its callback is delivered only by a loop iteration, and a driver that
      -- claimed there was nothing to drive would strand it until the executor happened to wake again.
      let status ← npUvCtxPollStatus 0
      let rawLive := ((status >>> 32) &&& 1) != 0 || ((status >>> 33) &&& 1) != 0 ||
        ((status >>> 34) &&& 1) != 0
      let resolveLive := (status &&& 0xFFFFFFFF).toUInt32
      let nothing := nothingOne && !rawLive && resolveLive == 0
      if nothing && nextDue.isNone then
        match idleWaitMs with
        | none => return .idle
        | some ms =>
            -- One bounded native poll so a raw submission's async wake can end a stopping driver's wait;
            -- the timeout bounds executor-only completion latency.
            let timeoutMs : UInt32 := (max 1 ms).toUInt32
            let table? ← loopRef.get
            let active ← npUvRunOnceTimeout timeoutMs
            match table? with
            | some table => dispatch 0 table signalWaiterRef none (← npUvCtxEventsTicketed 0)
            | none => pure ()
            noteDefaultDispatchPass
            return (if active == 2 then .stopped else .drove)
      -- A single-carrier driver must return to its executor: its program can finish on another carrier,
      -- and a stop arrives from another thread, neither of which a poll blocked until a far timer would
      -- observe. Bound its park; socket events and the wheel wake still cut it short.
      let capMs : Nat := match idleWaitMs with
        | some ms => min (if ownedWorkOnly then 100 else 60000) (max 1 ms)
        | none => if ownedWorkOnly then 100 else 60000
      let timeoutMs : UInt32 := match nextDue with
        | .at d => if d > now then (min capMs (max 1 ((d - now) / 1000000))).toUInt32 else 1
        -- With no deadline but raw work outstanding, block until an event: a raw completion is delivered by the
        -- loop, so an event is what ends the wait. Polling at 1 ms here cost one extra syscall per request — the
        -- write wait, which carries no stall slot — and measured 10 % of C=1 throughput; spinning at zero burns
        -- the core instead.
        | .none => if nothing then 0 else (min capMs 1000).toUInt32
      let table? ← loopRef.get
      let active ← npUvRunOnceTimeout timeoutMs
      match table? with
      | some table => dispatch 0 table signalWaiterRef none (← npUvCtxEventsTicketed 0)
      | none => pure ()
      noteDefaultDispatchPass
      return (if active == 2 then .stopped else .drove)

/-- `driveOnceDefaultOutcome` as the `Bool` `Io.driveOnce` returns: `true` after a drive that did something,
`false` when there was nothing to drive or the shim reported the loop stopped, so a driver with its own park
falls back to it in either case. -/
private def driveOnceDefault (ownedWorkOnly : Bool) (idleWaitMs : Option Nat := none) : IO Bool := do
  match ← driveOnceDefaultOutcome ownedWorkOnly idleWaitMs with
  | .drove => pure true
  | .idle | .stopped => pure false

/-- What a carrier stall sweep found: not armed or nothing due with no remaining deadline, nothing due with the
earliest remaining deadline, or slots that were due and resumed. -/
private inductive StallSweep where
  | idle
  | pending (next : Nat)
  | due

/-- The stall sweep's inner outcome, carrying the due slots to resume outside the registry lock. -/
private inductive StallSweepState where
  | idle
  | pending (next : Nat)
  | due (slots : Array StallSlot)

/-- Direct-poll handling for one drive: no direct slot was armed (or the native call returned none), or a poll
ran with whether it had due callbacks, direct liveness, and the earliest remaining direct deadline. -/
private inductive DirectDue where
  | absent
  | present (due : Bool) (live : Bool) (next : NextDue)

/-- Close the expired stalled-read slots of `l`, resuming each on this loop's own raw registry, and answer
whether any slot was due or the earliest deadline remaining (computed in the same lock). `now` is the reading
the driver already took — the loop's own when a harness clock drives it — so the whole owner step reads one
clock, and a harness run never falls back to the live one here. -/
private def CarrierLoop.sweepDue (l : CarrierLoop) (now : Nat) : IO StallSweep := do
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.stallArmed) == 0 then
    return .idle
  let state ← l.stallRef.atomically do
    let reg ← get
    match stallTakeDue reg now with
    | .none reg' =>
        LeanIn.Runtime.AtomicUInt64.storeRelease l.stallArmed reg'.size.toUInt64
        match stallNextDue reg' with
        | .at d => pure (StallSweepState.pending d)
        | .none => pure StallSweepState.idle
    | .some reg' slots =>
        set reg'
        LeanIn.Runtime.AtomicUInt64.storeRelease l.stallArmed reg'.size.toUInt64
        pure (StallSweepState.due slots)
  match state with
  | .idle => return .idle
  | .pending d => return .pending d
  | .due slots =>
      for slot in slots do
        rawResume l.handle slot.id .read slot.ticket (.ok .timedOut)
      return .due

/-- Move `fresh` timers into the wheel and pop every due timer in the one wheel lock, also returning the
earliest remaining deadline when nothing was due. -/
private def CarrierLoop.moveAndPopDue (l : CarrierLoop) (now : Nat) (fresh : List WheelTimer) :
    IO WheelPop :=
  l.wheel.atomically do
    let w ← get
    let w1 := fresh.foldl (fun acc t =>
      match acc.get? t.deadline with
      | some ts => acc.insert t.deadline (ts.push t)
      | none    => acc.insert t.deadline #[t]) w
    match popDue w1 now with
    | PopDue.none w2 =>
        set w2
        LeanIn.Runtime.AtomicUInt64.storeRelease l.wheelArmed
          (if w2.size == 0 then (0 : UInt64) else 1)
        match w2.minKey? with
        | some next => return WheelPop.pending next
        | none => return WheelPop.empty
    | PopDue.some w2 due =>
        set w2
        LeanIn.Runtime.AtomicUInt64.storeRelease l.wheelArmed
          (if w2.size == 0 then (0 : UInt64) else 1)
        return WheelPop.due due

/-- Hand `timerPending` into the wheel and pop due timers, skipping both locks when the mirrors report both
halves empty; when only the wheel holds work, its due pop and earliest-deadline peek share one lock. -/
private def CarrierLoop.popWheelDue (l : CarrierLoop) (now : Nat) : IO WheelPop := do
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.timerPendingArmed) != 0 then
    l.timerPending.atomically do
      let ps ← get
      if ps.isEmpty then
        LeanIn.Runtime.AtomicUInt64.storeRelease l.timerPendingArmed 0
        if (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.wheelArmed) == 0 then
          return .empty
        else
          let move : IO WheelPop := l.moveAndPopDue now []
          liftM move
      else
        set ([] : List WheelTimer)
        LeanIn.Runtime.AtomicUInt64.storeRelease l.timerPendingArmed 0
        let fresh := ps.reverse
        let move : IO WheelPop := l.moveAndPopDue now fresh
        liftM move
  else if (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.wheelArmed) == 0 then
    return .empty
  else
    l.moveAndPopDue now []

/-- **One pump of this carrier's loop.** Drain the timers its carriers handed it, fire every one that has come
due, sweep the stall slots, run one iteration of its native context parked at most on the earliest remaining
deadline, and dispatch what it records into its own table. Only the owning carrier calls this; the shim states
that a context is driven on one thread (`c/netuv.c:26-34`).

`ownedWorkOnly` is the carrier's shape: with no parked operation the loop has nothing to serve, so the call
returns instead of parking. `false` is the pump shape, which keeps serving while a listener is bound. Returns
`true` when it drove the loop and `false` when there is nothing to drive, so the carrier can fall back to its
executor's own park. With `idleWaitMs = some ms`, the idle branch runs one bounded native poll for at least one
millisecond instead of returning immediately, so a raw submission's async wake can end a stopping driver's wait
while the timeout bounds executor-only completion latency.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.driveOnce (l : CarrierLoop) (ownedWorkOnly : Bool) (idleWaitMs : Option Nat := none) :
    IO Bool := do
  l.requireOwner
  -- Foreign accept registrations are claimed here, on the owner, before every drive path (including the
  -- due-timer early returns and the no-wait poll branch below). The claim either parks the accept in the
  -- table the idle test inspects or settles the accept's own cell directly; an immediate resolution pushed a
  -- shared continuation, so return before any native poll setup and let the carrier loop's `takeFor` drain it.
  let resolved ← l.drainAcceptRegs
  if resolved then return true
  -- The reading the wheel's due test uses, and the base of the poll timeout below. A live loop reads the
  -- monotone clock as before; a loop a harness clock has armed reads that clock's virtual instant, so an
  -- advance moves every harness deadline on this loop without any wall time passing.
  let now ← l.wheelNow
  match ← l.tableRef.get with
  | some table => retryCleanupKills l.handle table
  | none => pure ()
  -- The next stall deadline comes from the sweep's own lock. A concurrent stall insert submits a native read,
  -- whose async wake ends any poll using this reading, so the fresh deadline is seen on the next drive; an
  -- erase can only make the cached deadline earlier, which just shortens the poll.
  let stall ← l.sweepDue now
  let stallDueNow := match stall with
    | .due => true
    | .idle | .pending _ => false
  -- Direct read deadlines use the same owner reading as the loop's wheel; one combined native poll returns
  -- `none` without allocating when no direct slot is live, otherwise sweeps due callbacks and reports the
  -- earliest remaining deadline and direct liveness. A due callback is invoked with the timeout result on this
  -- owner thread, and its own mutations are seen on the next drive.
  let directArmed ← LeanIn.Runtime.AtomicUInt64.loadAcquire l.directArmed
  let direct ←
    if directArmed == 0 then pure DirectDue.absent
    else do
      match ← npCtxDirectPoll l.handle now.toUInt64 with
      | none =>
          LeanIn.Runtime.AtomicUInt64.storeRelease l.directArmed 0
          pure DirectDue.absent
      | some p =>
          if !p.live then
            LeanIn.Runtime.AtomicUInt64.storeRelease l.directArmed 0
          let hasDue ← match p.due with
            | some arr =>
                for k in arr do
                  k (.ok .timedOut)
                pure (!arr.isEmpty)
            | none => pure false
          let next : NextDue :=
            if p.nextDeadline == 0 then .none else .at p.nextDeadline.toNat
          pure (DirectDue.present hasDue p.live next)
  let directDueNow := match direct with
    | .present true _ _ => true
    | _ => false
  if stallDueNow || directDueNow then return true
  -- The hand-off from `timerPending` into the wheel is one critical section, in the same lock order a
  -- retirement takes (`timerPending` then `wheel`), so every timer sits in one of the two halves while a
  -- cancellation scans them.
  let wheel ← l.popWheelDue now
  match wheel with
  | .due due =>
      for t in due do
        if ← Task.Cancel.isSet t.cancel then t.onCancel else t.fire
      let active ← npUvCtxRunNowait l.handle
      match ← l.tableRef.get with
      | some table => dispatch l.handle table l.signalWaiter (some l.signalWaiterOutcome) (← npUvCtxEventsTicketed l.handle) (some l.signalWaiterArmed)
      | none => pure ()
      l.notePoll
      return active != 2
  | .empty | .pending _ =>
      let wheelNext : NextDue := match wheel with
        | .pending next => .at next
        | _ => .none
      let stallNext : NextDue := match stall with
        | .pending next => .at next
        | _ => .none
      let directNext : NextDue := match direct with
        | .present _ _ next => next
        | .absent => .none
      let nextDue := NextDue.merge (NextDue.merge wheelNext stallNext) directNext
      let directLive := match direct with
        | .present _ live _ => live
        | .absent => false
      let signalArmed := (← LeanIn.Runtime.AtomicUInt64.loadAcquire l.signalWaiterArmed) != 0
      let watchersArmed ← signalWatcherArmed l.handle
      let table? ← l.tableRef.get
      -- A live child keeps the owner driving even when nothing is parked: its exit event is what resolves the
      -- termination cell a `wait` is awaiting.
      let nothingOne ← if ownedWorkOnly then
          match table? with
          | none => pure true
          | some table => pure (!(← table.isBusy) && !signalArmed && !watchersArmed)
        else
          pure (table?.isNone && !signalArmed && !watchersArmed)
      let status ← npUvCtxPollStatus l.handle
      let rawLive := ((status >>> 32) &&& 1) != 0 || ((status >>> 33) &&& 1) != 0 ||
        ((status >>> 34) &&& 1) != 0
      let resolveLive := (status &&& 0xFFFFFFFF).toUInt32
      let nothing := nothingOne && !rawLive && resolveLive == 0 && !directLive
      if nothing && nextDue.isNone then
        match idleWaitMs with
        | none => return false
        | some ms =>
            -- One bounded native poll so a raw submission's async wake can end a stopping driver's wait;
            -- the timeout bounds executor-only completion latency.
            let timeoutMs : UInt32 := (max 1 ms).toUInt32
            let table? ← l.tableRef.get
            let active ← npUvCtxRunOnceTimeout l.handle timeoutMs
            match table? with
            | some table => dispatch l.handle table l.signalWaiter (some l.signalWaiterOutcome) (← npUvCtxEventsTicketed l.handle) (some l.signalWaiterArmed)
            | none => pure ()
            l.notePoll
            return active != 2
      let capMs : Nat := match idleWaitMs with
        | some ms => min (if ownedWorkOnly then 100 else 60000) (max 1 ms)
        | none => if ownedWorkOnly then 100 else 60000
      let timeoutMs : UInt32 := match nextDue with
        | .at d => if d > now then (min capMs (max 1 ((d - now) / 1000000))).toUInt32 else 1
        | .none => if nothing then 0 else (min capMs 1000).toUInt32
      let active ← npUvCtxRunOnceTimeout l.handle timeoutMs
      -- Dispatch into the table this drive already read for its idle test: only the owner drives the loop, and
      -- the one writer of `tableRef` (`shutdownAndFree`) runs on the owner's way out, so the reference cannot
      -- change between that read and this dispatch. The table's contents are read under their own lock inside
      -- `dispatch`.
      match table? with
      | some table => dispatch l.handle table l.signalWaiter (some l.signalWaiterOutcome) (← npUvCtxEventsTicketed l.handle) (some l.signalWaiterArmed)
      | none => pure ()
      l.notePoll
      return active != 2

/-- **Begin stopping this loop and drain the committed deliveries still reserved on it.** Marking `stopping`
refuses new reservations; the owner then keeps driving its loop, with read admission still open, until every
reservation taken before the stop has been released. The reserved delivery's continuation runs elsewhere, and
only this owner thread may service the target work its handoff still needs, so the drain drives rather than
parks. Idempotent: a second call sees `stopping` already set and an empty reservation count. -/
private partial def CarrierLoop.beginStopAndDrainRehomeDeliveries (l : CarrierLoop) : IO Unit := do
  l.rehomeDeliveryGate.atomically do
    let s ← get
    unless s.stopping do
      set { s with stopping := true }
  let remaining ← l.rehomeDeliveryGate.atomically do pure (← get).reservations
  if remaining == 0 then
    return
  let drove ← l.driveOnce true
  unless drove do IO.sleep 1
  l.beginStopAndDrainRehomeDeliveries

/-- **Retire timers, parked operations and the signal waiter after the guard, then stop and wake.** The owner
first drains committed rehome deliveries still reserved on this loop while read admission is still open, then
closes read admission, runs the abort and the native stop in the requested order, retires the raw
registrations, the wake and the stall slots. A failure in one phase does not skip the others; the first failure
is raised after every phase has been attempted. `nativeStopFirst` is what `CarrierLoop.shutdownAndFree` uses:
the native stop publishes the context's stopping flag under the same native `sub_lock` that a move's admission
and its commit take, so taking it before the abort closes move admission and settles the abort lookup's record
query in one order. A standalone stop keeps the abort first, because it must settle everything the loop already
admitted. -/
private def CarrierLoop.stopAfterGuard (l : CarrierLoop) (nativeStopFirst : Bool)
    (table? : Option (TableRef)) : IO Unit := do
  l.requireOwner
  let failures ← IO.mkRef ([] : List IO.Error)
  recordTeardownFailure failures l.beginStopAndDrainRehomeDeliveries
  recordTeardownFailure failures (l.readGate.atomically do set false)
  -- Drain and retire the per-delivery watchers before the native stop publishes stopping: a delivery
  -- that fired during the drain resolves its watcher first, and a remaining watcher's stop/free
  -- submissions still reach the loop. The abort below repeats the retirement to catch a late arm.
  recordTeardownFailure failures (l.retireSignalWatchers)
  if nativeStopFirst then
    recordTeardownFailure failures (npUvCtxStop l.handle)
    recordTeardownFailure failures (l.abortAllAfterGuard table?)
  else
    recordTeardownFailure failures (l.abortAllAfterGuard table?)
    recordTeardownFailure failures (npUvCtxStop l.handle)
  recordTeardownFailure failures (drainRawOn l.handle)
  recordTeardownFailure failures (drainDirectOn l.handle)
  npUvCtxWheelWake l.handle
  recordTeardownFailure failures
    (l.stallRef.atomically do
      set (Std.TreeMap.empty : StallRegistry)
      LeanIn.Runtime.AtomicUInt64.storeRelease l.stallArmed 0)
  throwTeardownFailures "Io.CarrierLoop.stop: teardown" failures

/-- **Ask this loop to stop**: guard its table against pending spawns or live children under the spawn
admission lock, publish it stopped, retire timers, parked operations and a still-armed signal waiter, then
raise the native stop and wake. On refusal the loop is left untouched so the caller can kill or await the child
and retry.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.stop (l : CarrierLoop) : IO Unit := do
  l.requireOwner
  let table? ← l.tableRef.get
  if let some table := table? then guardAndStopTable table
  l.stopAfterGuard false table?

/-- **Pump the calling thread's I/O loop once.** A thread that owns a carrier loop — the caller of a
single-carrier `Runtime.run` — drives that loop, so an explicit driver inside the program and the sockets it
uses share one context. A thread with no loop drives the default context, the pump thread's and the legacy
shape; that path takes the default context's driver lease for the call, re-entering when the calling thread
already holds it (a `blockOnIo` driver does, from `takeover` to `releaseDriver`). The signature and the default
fallback are unchanged.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def driveOnce (ownedWorkOnly : Bool) (idleWaitMs : Option Nat := none) : IO Bool := do
  match ← currentCarrierLoop? with
  | some l => l.driveOnce ownedWorkOnly idleWaitMs
  | none   => withDefaultLease (driveOnceDefault ownedWorkOnly idleWaitMs)

/-- **Bring the loop's native context up before any work can use it.** A fresh shim context has no uv loop until
something drives it, and a signal watch submitted before then is refused. The owner runs one non-blocking
iteration here — before the carrier takes any queued task — counts it as a completed poll, and dispatches
whatever it recorded into the loop's own table.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.bootstrap (l : CarrierLoop) : IO Unit := do
  l.requireOwner
  let _ ← npUvCtxRunNowait l.handle
  match ← l.tableRef.get with
  | some table => dispatch l.handle table l.signalWaiter (some l.signalWaiterOutcome) (← npUvCtxEventsTicketed l.handle) (some l.signalWaiterArmed)
  | none => pure ()
  l.notePoll

/-- **Stop and release this carrier's loop.** A bound loop refuses an off-owner call before the stop, any Lean
bookkeeping or the native free, so the owner can retry. The owner aborts what is parked, asks the context to
stop, then frees it: the shim's native release closes and drains the loop and refuses (0) when a close still owns
it, so this never drives an unbounded drain on the carrier's way out. The settlement is `stop`'s alone: the
release below calls the raw binding, so no waiter is settled twice. Every phase is attempted even after an
earlier one throws — the table is cleared, and the free is still tried — and then the first failure is raised.
The registry entry is dropped only when the free returns 1 (`releaseCarrierLoop`), and dropping it folds the
loop's resolution counters into the retired totals, so they remain visible to a process-wide reading after the
context is gone; a refusal leaves the context registered for a retry. A refusal or failure of the free is never
hidden behind that earlier failure: both are reported, the first one first. A refusal is raised rather than
dropped, because the context still holds native state and the carrier that owned it is exiting. The
free-completion cell is settled in a `finally` even when the free is refused or throws: the recorded outcome is
the failure itself, so a step waiting for the closure sees an unproven close instead of a bare release, and the
teardown error is still raised here. A target-side rehome registration is taken out of the table before the stop
and settled from that recorded outcome after the free: the parked entry carries no adopted id, and only the
free's `close_all` closes any adopted handle. The owned stop path takes the native stop before the abort, so a
move cannot be admitted between the abort's durable-record lookup and the loop's admission gate closing.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def CarrierLoop.shutdownAndFree (l : CarrierLoop) : IO Unit := do
  l.requireOwner
  -- A live child is refused and a childless table is published stopped before any of the release's mutations,
  -- under the table lock that admits a spawn: the handle of a live child needs this loop, so the caller keeps
  -- the kill and wait routes and retries once the child has been reaped.
  let table? ← l.tableRef.get
  if let some table := table? then guardAndStopTable table
  let failures ← IO.mkRef ([] : List IO.Error)
  -- Drain committed rehome deliveries while read admission is still open; only then partition out the rehome
  -- entries the free owns, under the table lock (the table was already published stopped above).
  recordTeardownFailure failures l.beginStopAndDrainRehomeDeliveries
  let deferredRef ← IO.mkRef ([] : List Parked)
  recordTeardownFailure failures (do
    match table? with
    | none => pure ()
    | some table =>
        let taken ← table.atomically do
          let t ← get
          let (targets, rest) := t.parked.partition
            (fun p => (p.op == .rehome && p.conn == 0) || p.op == .rehomeFinish)
          set { t with parked := rest }
          pure targets
        deferredRef.set taken)
  let outcomeRef ← IO.mkRef
    (Except.error (.userError "Io.CarrierLoop.shutdownAndFree: the free did not run") : Except IO.Error Unit)
  recordTeardownFailure failures (l.stopAfterGuard true table?)
  recordTeardownFailure failures (l.tableRef.set none)
  recordTeardownFailure failures (do
    let freeAndRecord : IO Unit := do
      try
        unless (← releaseCarrierLoop l) == 1 do
          throw (.userError "Io.CarrierLoop.shutdownAndFree: the shim refused to release the loop context")
        outcomeRef.set (.ok ())
      catch e =>
        outcomeRef.set (.error e)
        throw e
    try
      freeAndRecord
    finally
      l.markNativeFree (← outcomeRef.get)
    match ← outcomeRef.get with
    | .ok ()   => pure ()
    | .error e => throw e)
  -- Settle each deferred move registration from the free's outcome: a successful free is the teardown's own
  -- close-before-refusal (the source-finish entry gets its closure marker), while a refused or failed free is
  -- surfaced as that error so closure is never claimed.
  recordTeardownFailure failures (do
    let deferred ← deferredRef.get
    match ← outcomeRef.get with
    | .ok () =>
        for p in deferred do
          if p.op == .rehomeFinish then
            recordTeardownFailure failures
              (p.settle (.error rehomeSourceTornDownClosedError))
          else
            recordTeardownFailure failures (p.settle (.error rehomeTargetTornDownError))
    | .error e =>
        for p in deferred do
          recordTeardownFailure failures (p.settle (.error e)))
  throwTeardownFailures "Io.CarrierLoop.shutdownAndFree: teardown" failures

/-- **Settle a registered carrier loop and release its native context**, the implementation behind the public
`LeanIn.Runtime.npUvCtxFree`. When `ctx` names a registered loop, the call runs the loop's own `stop` — the
abort its `shutdownAndFree` runs — before the raw native release, so every parked operation (a queued pipe
adoption included) and every raw registration is settled before the context can go. A bound loop's owner is
published once and immutable, so the decision taken under the owner lock stands after it is released and the
settlement runs outside that lock, exactly as `shutdownAndFree`'s does. A still-unbound loop may be released
by any thread, so its settlement and release stay under the owner lock — the same lock `bindOwner` publishes
under — and a racing first bind either wins first, which makes this call an off-owner release the shim refuses
before mutating anything, or loses and later observes the context released only if that release returned 1; a
native refusal or a partial teardown returns 0 and leaves the context and its Lean entry reachable, so a later
bind still finds it unbound or refused. A context no loop is registered for is answered by the raw release
alone. A teardown step that throws is raised before the release is attempted, leaving the context reachable for
a retry. -/
private def freeContextSettled (ctx : UInt64) : IO UInt32 := do
  match ← carrierLoopForCtx? ctx with
  | none => do
      let released := decodeCtxFree (← npUvCtxFreeNative ctx)
      return released.status
  | some l =>
      let here := (← IO.getTID).toNat
      let bound ← l.owner.atomically do
        let owner ← get
        pure (owner.map (fun tid => here == tid))
      match bound with
      | some mine =>
          -- The owner is published and immutable: an off-owner call is answered by the native refusal alone.
          if mine then CarrierLoop.stop l else pure ()
          releaseCarrierLoop l
      | none =>
          -- Still unbound. Keep the owner lock across the settlement and the release, so a first bind either
          -- wins before this and is answered as off-owner above, or comes after and refuses.
          l.owner.atomically do
            let owner ← get
            let maySettle := match owner with
              | some tid => here == tid
              | none     => true
            if maySettle then liftM (CarrierLoop.stop l) else pure ()
            liftM (releaseCarrierLoop l)

/-- How one pump iteration ended. -/
private inductive PumpStep where
  /-- The iteration drove the loop; the pump may drive it again. -/
  | drove
  /-- There was nothing to drive, so the pump must hand its exit off before it stops being the loop's driver. -/
  | idle
  /-- The shim reported the loop stopped: no later iteration can find anything to drive. -/
  | stopped
  /-- A driver session or a takeover request holds the lease, so the pump is no longer the loop's driver. -/
  | relinquished

/-- **One pump iteration under the lease.** The iteration is the lease's unit of exclusion: a pump can never be
inside a native drive while a driver session or another pump iteration is. Reports `relinquished` when the pump
must stop taking iterations — a session owns the loop or `pumpQuit` is set — and otherwise what the drive found:
work done, nothing to drive, or the shim's stopped loop. -/
private def pumpStepOnce : IO PumpStep := do
  let rawTid ← IO.getTID
  let tid := rawTid.toNat
  let mirror ← driverLeaseMirror
  let acquired ← driverLease.atomicallyOnce driverLeaseCv
    (pred := do
      let st ← get
      -- A pump yields to any queued foreground waiter: it may re-enter a lease it already owns, but a free
      -- lease is taken only when no foreground acquisition is waiting.
      let pumpMayTake := st.ownerTid == some tid || (st.freeFor tid && st.foregroundWaiters == 0)
      return st.pumpQuit || st.session || pumpMayTake)
    (k := do
      let st ← get
      if st.pumpQuit || st.session then return false
      else
        if st.ownerTid == some tid then
          let depth ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.depth
          LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth (depth + 1)
        else
          set { st with ownerTid := some tid }
          LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth 1
          LeanIn.Runtime.AtomicUInt64.storeRelease mirror.owner (driverOwnerWord rawTid)
        return true)
  if !acquired then return .relinquished
  let out ← try driveOnceDefaultOutcome false
             finally releaseDefaultLease
  return match out with
    | .drove => .drove
    | .idle => .idle
    | .stopped => .stopped

/-- Whether anything is outstanding for the default context's loop: the driver's hand-off queue, the wheel, the
stall slots, a raw completion, a native resolution, and a bound listener. These are the sources
`driveOnceDefaultOutcome` tests before it parks, read here by the pump's exit handoff. -/
private def defaultPendingWork : IO Bool := do
  -- Each mirror word is an acquire load published under its source's mutex: a stale nonzero only keeps the
  -- pump alive conservatively, and a zero cannot miss work a producer already recorded.
  let mirrors ← defaultLoopMirrors
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire mirrors.defaultMovesPending) != 0 then return true
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire mirrors.timerPending) != 0 then return true
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire mirrors.wheelRef) != 0 then return true
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire mirrors.stallRef) != 0 then return true
  let status ← npUvCtxPollStatus 0
  if ((status >>> 32) &&& 1) != 0 || ((status >>> 33) &&& 1) != 0 ||
      (status &&& 0xFFFFFFFF) != 0 then
    return true
  if ← signalWatcherArmed 0 then return true
  let processLive ← match ← loopRef.get with
    | some table =>
        if !(← table.isBusy) then pure false
        else table.atomically do pure (← get).processLive
    | none => pure false
  if processLive then return true
  return ← hasListener

/-- **The pump's exit handoff.** Run under the registry lock a producer that starts a pump takes, after an
iteration found nothing to drive: recheck the work such a producer records before it asks for a pump. If any of
it is there the pump keeps the loop; otherwise it drops its entry in the same critical section.

The order is what makes the recheck exhaustive. A producer records its work — a timer in the hand-off queue, a
bound listener — *before* it calls `ensurePump`, and both this recheck and that call hold `pumpStartRef`, so
either the producer's `ensurePump` came first (its record precedes this recheck, which then finds it) or this
section came first (its `ensurePump` finds no entry and starts a pump). A pump therefore never commits to
leaving behind work that is already recorded, and a recorded timer is never left without a driver. -/
private def pumpHandoffIdle : IO Bool := pumpStartRef.atomically do
  if ← defaultPendingWork then return true
  pumpRef.set none
  return false

/-- Drop the pump's registry entry as it leaves. Every exit — normal or failed — runs this before the task ends,
so a producer finds no entry rather than a finished or failed one. A failed pump first settles the default
loop's parked move entries (`settleDefaultPumpFailure`), so dropping its entry leaves the failure with the
settled waiters and lets a later `ensurePump` start a fresh pump over the default loop. -/
private def pumpDropEntry : IO Unit := pumpStartRef.atomically do pumpRef.set none

/-- **Settle the default loop's parked move entries after its pump fails.** Every parked `.rehome` or
`.rehomeFinish` entry is taken from the default context's table. A source-side `.rehome` registration whose
move record reports an admitted commit (`npUvCtxRehomeRelease 0 ticket 0` returns 2) is left unsettled: the
healthy target loop's adoption acknowledgement still owns the shared cell and completes the move normally. Every
other taken entry is settled with the typed failure `Io.rehome: the default loop's pump failed before the move
settled: {e}`, so the waiting step's error branch runs its existing cleanup rollback (or closes the adopted
handle for a finish entry). Settlement happens outside the table lock, with the same first-wins cell delivery
the event handlers use. -/
private def settleDefaultPumpFailure (e : IO.Error) : IO Unit := do
  let failure : IO.Error :=
    .userError s!"Io.rehome: the default loop's pump failed before the move settled: {e}"
  let taken ← match ← loopRef.get with
    | none => pure []
    | some table =>
        table.atomically do
          let t ← get
          let (ps, t') := t.takeAllWhere isRehome
          set t'
          pure ps
  for p in taken do
    let mut committed := false
    if p.op == .rehome && p.conn != 0 then
      committed := (← npUvCtxRehomeRelease 0 p.ticket 0) == 2
    unless committed do
      p.settle (.error failure)

/-- The pump thread's loop body: one iteration at a time, each under the default context's driver lease, until
the loop is stopped, there is nothing left to drive, or a single-carrier driver takes the loop over. Each
iteration first takes any staged fault, before `pumpStepOnce`'s native run, and throws it as the pump's own
failure.

An iteration that finds nothing to drive does not stop the pump on its own: work a producer records behind that
iteration's drain would be left with a pump that has already stopped. The exit is `pumpHandoffIdle`, which
rechecks as part of the same critical section a producer's `ensurePump` takes. -/
private partial def pumpLoopBody : IO Unit := do
  match ← takeDefaultPumpFault with
  | some e => throw e
  | none =>
      match ← pumpStepOnce with
      | .drove => pumpLoopBody
      | .idle => if ← pumpHandoffIdle then pumpLoopBody else pure ()
      | .stopped | .relinquished => pumpDropEntry

/-- The pump thread's loop: wrap the iteration loop so every failure — a staged fault or an organic throw from
a drive — settles the default loop's parked move entries once, drops the pump's entry, and rethrows the error
so the task still ends with it. Dropping the entry makes the pump restartable: a later `ensurePump` starts a
fresh pump while the failed waiters carry its typed errors and `pumpTid?` reports no driver. Normal exits
(`.stopped`/`.relinquished`, or the `.idle` handoff) are unchanged. -/
private def pumpLoop : IO Unit := do
  try
    pumpLoopBody
  catch e =>
    try
      settleDefaultPumpFailure e
    finally
      pumpDropEntry
    throw e

/-- **Release the loop** when a single-carrier driver finishes: the session ends, so a later listener or timer
can start a pump again, and a session waiting for the lease is woken. A nested session only drops one level.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def releaseDriver : IO Unit := do
  let rawTid ← IO.getTID
  let tid := rawTid.toNat
  let mirror ← driverLeaseMirror
  driverLease.atomically do
    let st ← get
    if st.ownerTid == some tid && st.session then
      let depth ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.depth
      if depth ≤ 1 then
        set { st with ownerTid := none, session := false, pumpQuit := false }
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth 0
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.owner 0
        driverLeaseCv.notifyAll
      else
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth (depth - 1)

/-- **Take the loop over for a single-carrier driver.** The lease is acquired exclusively, so a second caller
that reaches this path waits — its work is still on the shared executor, and the current driver runs it — rather
than driving the same context. A pump thread started before the driver began — by the listener bind or a
scheduled timer — is asked to yield and is reaped. The request is made under the lease's own lock, so a pump
either observes it before waiting or is already waiting there, and the wheel wake ends a pump iteration parked
in a poll.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def takeover : IO Unit := do
  let rawTid ← IO.getTID
  let tid := rawTid.toNat
  let mirror ← driverLeaseMirror
  npUvWheelWake
  driverLease.atomicallyOnce driverLeaseCv
    (pred := do
      let st ← get
      -- A nested `takeover` on the thread that already owns the session joins it.
      if st.ownerTid == some tid && st.session then
        return true
      -- Ask a pump to leave, then decide on the state that request leaves behind. A session released
      -- before this point leaves the lease free with no pump left to send a wake, so a free lease is
      -- taken in this same locked evaluation rather than after another wait; only a lease another
      -- thread still owns waits for that owner's release notification.
      if !st.pumpQuit then
        set { st with pumpQuit := true }
        driverLeaseCv.notifyAll
      let st' ← get
      return st'.freeFor tid)
    (k := do
      let st ← get
      -- A nested `takeover` on the thread that already owns the session joins it; a fresh one presses it.
      if st.ownerTid == some tid && st.session then
        let depth ← LeanIn.Runtime.AtomicUInt64.loadAcquire mirror.depth
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth (depth + 1)
      else
        set { st with ownerTid := some tid, session := true }
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.depth 1
        LeanIn.Runtime.AtomicUInt64.storeRelease mirror.owner (driverOwnerWord rawTid))
  -- A pump that ended on a failure is raised here, and the session is given back first: the caller has not
  -- reached its own `releaseDriver`, so leaving the lease held would wedge every later driver behind this one.
  try
    reapPump
  catch e =>
    releaseDriver
    throw e

/-- Record the pump thread's id under the lock that makes it safe to read from a carrier. -/
private def pumpTidSet (v : Option Nat) : IO Unit := pumpTidRef.atomically do set v

/-- **The OS thread id driving the bound socket loop**, or `none` when no driver is running. Diagnostic only: a
handler reads it to report the thread on the socket loop beside the carrier running the handler. When the
listener was bound inside a carrier program, its loop is a carrier's own context and this reports that carrier;
otherwise the default context's driver is the pump task, which records its id *inside* its own body (`IO.asTask`
returns before that body runs) and clears it on exit, so a value here names a live thread.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def pumpTid? : IO (Option Nat) := do
  let listener : Option (UInt64 × Nat) ← listenerLoopRef.atomically do pure (← get)
  match listener with
  | some (_, tid) => return some tid
  | none => pumpTidRef.atomically do pure (← get)

/-- Start the default pump task and record it. Called while `pumpStartRef` is held and no live pump is recorded:
a pump drops its own entry on every exit, normal or failed, so a fresh pump may be started after a failure whose
parked move entries the barrier has settled. -/
private def startDefaultPump : IO Unit := do
  let t ← IO.asTask (do
    pumpTidSet (some (← IO.getTID).toNat)
    try
      pumpLoop
    finally
      pumpTidSet none) _root_.Task.Priority.dedicated
  pumpRef.set (some t)

/-- **Start a pump thread for the default-context loop** when no driver owns it. A listener bound inside a carrier
program uses its owning carrier's loop instead. No-op while a single-carrier driver is active or a pump is
already running. A pump that has finished is inspected first: every exiting pump drops its own entry, so a
recorded finished task is a pump that ended on a failure in the pre-drop window before its barrier finished;
that failure is raised as a backstop rather than replaced by a fresh pump while it still owns the entry. A
settled failure has already dropped its entry and settled its waiters with their typed errors, so the next
call starts a fresh pump. The check, the outcome, and the start are serialized so two carriers cannot start two
pumps.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def ensurePump : IO Unit := do
  if ← driverActive? then pure ()
  else
    pumpStartRef.atomically do
      match ← pumpRef.get with
      | some t =>
          if ← IO.hasFinished t then
            -- `hasFinished` just said the task is done, so this wait returns at once and the lock covers only
            -- the decision. A recorded finished task has not dropped its entry yet: only a failure reaches
            -- this window before `pumpLoop`'s barrier drops it, so its failure is raised as the backstop.
            match ← IO.wait t with
            | .ok () => startDefaultPump
            | .error e => throw e
          else pure ()
      | none   => startDefaultPump

/-- **Test-support seam: stage a failure for the default pump's next iteration.** Stores `e` in the
single-slot fault state (replacing any prior staged value); the default pump takes it once at the top of its
next iteration, before the native run, and throws it as its own failure. This is a test-support surface for
deterministic coverage of the default pump's failure settlement, not a consumer contract.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def stageDefaultPumpFault (e : IO.Error) : IO Unit :=
  defaultPumpFault.atomically do set (some e)

/-- **Test-support seam: clear a staged default-pump failure.** Empties the single-slot fault state so a fault
staged for a run that did not take it is not thrown by a later pump. This is a test-support surface for
deterministic coverage of the default pump's failure settlement, not a consumer contract.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def clearDefaultPumpFault : IO Unit :=
  defaultPumpFault.atomically do set (none : Option IO.Error)

/-- **Test-support seam: arm the spawn-delivery gate.** Resets the reached and open state and arms the gate so
the next unpinned `Process.spawn` continuation that reaches the delivery hook parks after the delivery claim
and before the handle is delivered. Single-shot: the hook consumes the armed state when it fires. This is a
test-support surface for deterministic coverage of the post-claim delivery window, not a consumer contract.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def stageSpawnDeliveryGate : IO Unit :=
  spawnDeliveryGateState.atomically do
    set ({ armed := true, reached := false, «open» := false } : SpawnDeliveryGate)

/-- **Test-support seam: release a parked spawn-delivery hook.** Sets the gate open and wakes any parked
continuation so it delivers its already-claimed handle. This is a test-support surface for deterministic
coverage of the post-claim delivery window, not a consumer contract.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def releaseSpawnDeliveryGate : IO Unit :=
  spawnDeliveryGateState.atomically do
    let s ← get
    set { s with «open» := true }
    spawnDeliveryGateCv.notifyAll

/-- **Test-support seam: read whether the spawn-delivery hook has fired.** Reports whether the current staged
gate was consumed by a parked continuation. This is a test-support surface for deterministic coverage of the
post-claim delivery window, not a consumer contract.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def spawnDeliveryGateReached : IO Bool :=
  spawnDeliveryGateState.atomically do pure (← get).reached

/-- **Test-support seam: disarm and reset the spawn-delivery gate.** Clears armed, reached and open so a stage
left by a failed run cannot park a later run. This is a test-support surface for deterministic coverage of the
post-claim delivery window, not a consumer contract.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def clearSpawnDeliveryGate : IO Unit :=
  spawnDeliveryGateState.atomically do
    set ({} : SpawnDeliveryGate)

/-- Consume an armed spawn-delivery gate in one critical section and wait until it opens, if it was armed. An
unstaged gate returns immediately, so every existing spawn route is unaffected. -/
private def spawnDeliveryGatePark : IO Unit := do
  let parked ← spawnDeliveryGateState.atomically do
    let s ← get
    if s.armed then
      set { s with armed := false, reached := true }
      spawnDeliveryGateCv.notifyAll
      pure true
    else
      pure false
  if parked then
    spawnDeliveryGateState.atomicallyOnce spawnDeliveryGateCv
      (pred := do return (← get).«open»)
      (k := pure ())

/-- **Retire one timer by identity.** If it is still queued or wheeled it is removed and its cancellation
continuation runs; if the driver has already taken it as due, the caller has set the token, so the driver runs
the cancellation continuation there instead. Callers that set the token before this call (a scope cancel does)
therefore get exactly one of fire and onCancel. The scan holds `timerPending` across both halves — the same
lock order the driver's hand-off takes — and removes the entry before the continuation runs, so a throwing
`onCancel` cannot leave a queued or wheeled timer behind. -/
private def liveCancelTimerDefault (id : Nat) : IO Unit := do
  let mirrors ← defaultLoopMirrors
  let (takenPending, takenWheel) ← timerPending.atomically do
    let ts ← get
    let (pending, rest) := ts.partition (·.id == id)
    set rest
    defaultTimerPublish mirrors rest
    let scan : IO (Array WheelTimer) := wheelRef.atomically do
      let w ← get
      let mut hit : Array WheelTimer := #[]
      let mut w' : Std.TreeMap Nat (Array WheelTimer) := Std.TreeMap.empty
      for (d, ts) in w.toList do
        let (mine, rest) := ts.partition (·.id == id)
        hit := hit ++ mine
        unless rest.isEmpty do w' := w'.insert d rest
      set w'
      defaultWheelPublish mirrors w'
      return hit
    let wheeled ← liftM scan
    return (pending, wheeled)
  for t in takenPending ++ takenWheel.toList do t.onCancel

private def liveScheduleCancelDefault (deadline : Nat) (cancel : Task.Cancel) (fire onCancel : IO Unit) :
    IO (IO Unit) := do
  let mirrors ← defaultLoopMirrors
  let id ← timerNextId.modifyGet fun n => (n, n + 1)
  timerPending.atomically do
    modify ({ id, deadline, cancel, fire, onCancel } :: ·)
    LeanIn.Runtime.AtomicUInt64.storeRelease mirrors.timerPending 1
  unless ← driverActive? do ensurePump
  npUvWheelWake
  return (liveCancelTimerDefault id : IO Unit)

/-- **Retire one timer by identity** on the calling carrier's loop, or on the default context's wheel from a
thread that owns no loop.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def liveCancelTimer (id : Nat) : IO Unit := do
  match ← currentCarrierLoop? with
  | some l => l.liveCancelTimer id
  | none   => liveCancelTimerDefault id

/-- Arm a timer on the calling carrier's loop, returning its retirement call.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def liveScheduleCancel (deadline : Nat) (cancel : Task.Cancel) (fire onCancel : IO Unit) : IO (IO Unit) := do
  match ← currentCarrierLoop? with
  | some l => l.liveScheduleCancel deadline cancel fire onCancel
  | none   => liveScheduleCancelDefault deadline cancel fire onCancel

/-- Arm a timer on the calling carrier's loop, or on the default context's wheel from a thread that owns no
loop. The owning carrier's idle step drains and fires it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def liveSchedule (deadline : Nat) (cancel : Task.Cancel) (fire : IO Unit) : IO Unit := do
  let _ ← liveScheduleCancel deadline cancel fire (pure ())

/-- Whether the calling thread owns a carrier loop, so a caller can choose its route before it arms.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def ownsCarrierLoop : IO Bool := return (← currentCarrierLoop?).isSome

/-- Split wheel entries into the ones whose cancellation is already set — they can only fire inert or run
their cancellation continuation — and the genuinely live ones. Retirement is idempotent, so an entry taken here
and later reached by its own retirement scan ends in the same single outcome. -/
private def retireCancelledTimers (ts : List WheelTimer) : IO (List WheelTimer × List WheelTimer) := do
  let mut retired : List WheelTimer := []
  let mut live : List WheelTimer := []
  for t in ts do
    if ← t.cancel.isSet then retired := retired ++ [t] else live := live ++ [t]
  return (retired, live)

/-- The cancelled timers one retirement pass detached, kept split by the collection they were taken from so a
report can name them: a `timerPending` entry had not yet been handed to the wheel by the driver, a `wheel`
entry had. -/
private structure RetiredBatch where
  pending : List WheelTimer
  wheel   : List WheelTimer

private def RetiredBatch.empty : RetiredBatch := { pending := [], wheel := [] }

/-- The batch's entries in the order they are retired: the queued half first, then the wheeled one. -/
private def RetiredBatch.entries (b : RetiredBatch) : List WheelTimer := b.pending ++ b.wheel

/-- Whether the batch detached nothing. -/
private def RetiredBatch.isEmpty (b : RetiredBatch) : Bool := b.pending.isEmpty && b.wheel.isEmpty

/-- The numeric identities of a timer list, comma-separated: a `WheelTimer` carries no name, so the number it
was armed under is its whole identity. -/
private def timerIds (ts : List WheelTimer) : String :=
  String.intercalate ", " (ts.map (fun t => toString t.id))

/-- The batch's identities, labelled with the collection each timer was taken from. -/
private def RetiredBatch.describeIds (b : RetiredBatch) : String :=
  s!"timerPending ids [{timerIds b.pending}] and wheel ids [{timerIds b.wheel}]"

/-- Detach every queued or wheeled timer whose token is already set, returning the detached entries — kept
split by the collection each came from — and the number of still-live timers left in either half. The caller
holds `wheelDomain`, so a live arm — which takes that lock before it queues — cannot slip in. The snapshot
and both rewrites are one `timerPending` critical section with the wheel scan nested inside it, the same lock
pair the driver's hand-off and a retirement scan take, so the driver cannot move a timer between the read and
the write. Nothing runs here: the detached entries' cancellation continuations belong outside every lock. -/
private def CarrierLoop.cullCancelledTimers (l : CarrierLoop) : IO (RetiredBatch × Nat) :=
  l.timerPending.atomically do
    let pending ← get
    let wheeled ← l.wheel.atomically do pure (← get)
    let (pendingRetired, pendingLive) ← retireCancelledTimers pending
    let (wheelRetired, wheelLive) ← retireCancelledTimers (wheeled.toList.flatMap fun (_, ts) => ts.toList)
    set pendingLive
    LeanIn.Runtime.AtomicUInt64.storeRelease l.timerPendingArmed
      (if pendingLive.isEmpty then (0 : UInt64) else 1)
    l.wheel.atomically do
      let fresh : Std.TreeMap Nat (Array WheelTimer) :=
        wheelLive.foldl (fun acc t =>
          match acc.get? t.deadline with
          | some ts => acc.insert t.deadline (ts.push t)
          | none    => acc.insert t.deadline #[t]) Std.TreeMap.empty
      set fresh
      LeanIn.Runtime.AtomicUInt64.storeRelease l.wheelArmed
        (if fresh.size == 0 then (0 : UInt64) else 1)
    return (({ pending := pendingRetired, wheel := wheelRetired } : RetiredBatch),
      pendingLive.length + wheelLive.length)

/-- Attempt every cancellation continuation of a detached batch outside every lock, raise the failures it
recorded, and count the batch once it is done. The count is of batches actually detached, not of decision
rounds — one round detaches at most two — so a clean pass that detaches nothing may still decide the state
after the eighth batch, while a ninth batch is reported rather than letting the loop gain cancelled timers
forever. The report names the completed count and that batch's numeric identities, split by the collection each
timer was taken from.

A nonempty batch clears the loop's in-flight retirement flag under `wheelDomain` once every continuation has
been attempted, and before the failures it recorded are raised: the flag covers exactly the interval in which
this batch's `onCancel` callbacks are running, so a failure in one of them still leaves the loop free for the
next decision instead of refusing every later arm. -/
private def retireDetachedBatch (l : CarrierLoop) (b : RetiredBatch)
    (completed : IO.Ref Nat) : IO Unit := do
  let failures ← IO.mkRef ([] : List IO.Error)
  for t in b.entries do recordTeardownFailure failures t.onCancel
  let mut count := 0
  unless b.isEmpty do
    count ← completed.modifyGet fun n => (n + 1, n + 1)
    l.wheelDomain.atomically do modify (fun d => { d with retiring := false })
  throwTeardownFailures "Io.armOnOwnCarrierLoop?: retiring a cancelled timer" failures
  if count > 8 then
    throw (.userError
      s!"Io.armOnOwnCarrierLoop?: the loop kept gaining cancelled timers while the harness domain was being checked: {count} retirement batch(es) completed and the last detached batch came from {b.describeIds}")

/-- **Put this loop's wheel on `clockId`'s time base**, recording `now` as its reading the first time. The
install decision is one locked step with the live arm's check (`CarrierLoop.liveScheduleCancel`), so either the
install sees a live timer already queued and refuses, or the live arm sees the installed clock and refuses —
never both. A repeat from the same clock leaves the reading already recorded in place; a different clock is
refused. The loop's own `timerPending` and `wheel` are read under that same lock, so a live deadline cannot
slip in between the check and the record.

**A cancelled deadline is retired rather than refused.** Its fire is inert, so it would sit on a wheel whose
reading it was never measured on and would never limit this loop's park; a caller that wins a race and cancels
its deadline leaves exactly that entry behind. Every entry whose token is set is therefore detached before the
decision, whatever else the loop carries, and its cancellation continuation runs with every lock released. A
timer cancelled while those continuations run is detached by the decision's own step, so the sequence repeats
until a pass detaches nothing — bounded by the number of batches actually detached, because a loop that keeps
gaining such timers is reported instead of spun on — and only then does a refusal or an install follow. A
refusal therefore leaves only live entries behind and never a partial install. Every continuation of a detached
batch is attempted, and a failure is raised once the batch is done, before the following decision: a broken
cancellation path is never read as a clean arm. The non-convergence report names how many batches completed and
the numeric identities in the last batch, split by the collection each timer was taken from, so a loop that
keeps gaining cancelled timers is diagnosable from the refusal alone.

Cancellation continuations are arbitrary user code and may reenter. A check that reaches this loop while a
nonempty batch's continuations are still running is therefore refused with a dedicated error, before it culls
anything or makes an install or live/stall decision: the loop's in-flight retirement flag is set under
`wheelDomain` in the same critical section that detaches the batch, and cleared under it once every continuation
of that batch has been attempted, with the continuations themselves running outside every lock. A nested arm
thus fails loudly instead of deciding the loop's time base out from under the retirement that is running it,
while an arm after the batch is done behaves exactly as it always did. -/
private def CarrierLoop.checkHarnessDomain (l : CarrierLoop) (clockId : WheelClockId) (now : IO Nat) : IO Unit := do
  let completed ← IO.mkRef 0
  let mut done := false
  while !done do
    let retired ← l.wheelDomain.atomically do
      let d ← get
      if d.retiring then
        throw (.userError
          "Io.armOnOwnCarrierLoop?: this carrier loop is still running the cancellation continuations of a detached retirement batch; a nested harness domain check on it is refused while those callbacks are in flight")
      match d.harness with
      | some _ => return RetiredBatch.empty
      | none =>
          let (retired, _) ← l.cullCancelledTimers
          unless retired.isEmpty do set { d with retiring := true }
          return retired
    retireDetachedBatch l retired completed
    let (arrived, refusal) ← l.wheelDomain.atomically do
      let d ← get
      if d.retiring then
        throw (.userError
          "Io.armOnOwnCarrierLoop?: this carrier loop is still running the cancellation continuations of a detached retirement batch; a nested harness domain check on it is refused while those callbacks are in flight")
      match d.harness with
      | some (installed, _) =>
          unless WheelClockId.eq installed clockId do
            throw (.userError
              "Io.armOnOwnCarrierLoop?: this carrier loop is driven by another harness clock; a deadline from a different clock cannot be armed on it")
          return (RetiredBatch.empty, (none : Option String))
      | none =>
          let (arrived, liveTimers) ← l.cullCancelledTimers
          unless arrived.isEmpty do
            set { d with retiring := true }
            return (arrived, none)
          let stalled ← l.stallRef.atomically do pure (← get).size
          if liveTimers == 0 && stalled == 0 then
            set { d with harness := some (clockId, now) }
            LeanIn.Runtime.AtomicUInt64.storeRelease l.harnessArmed 1
            return (RetiredBatch.empty, none)
          else
            return (RetiredBatch.empty,
              some s!"Io.armOnOwnCarrierLoop?: this carrier loop still has {liveTimers} live timer(s) and {stalled} live stall slot(s); installing a harness clock over them would compare them against the wrong reading")
    retireDetachedBatch l arrived completed
    if let some message := refusal then throw (.userError message)
    if arrived.isEmpty then done := true

/-- **Install a bounded read's stall slot on this loop**, under the same `wheelDomain` lock the first harness
arm takes. The deadline is measured on the loop's own time base: the installed harness clock's virtual instant
when one drives this wheel, and `IO.monoNanosNow` otherwise. Choosing the clock and writing the slot in one
`wheelDomain` critical section is what keeps a harness install from landing between them, so a slot is never
ordered against a reading it was not measured on. The lock order is `wheelDomain` then `stallRef`, the order the
harness install's check takes. -/
private def CarrierLoop.insertStall (l : CarrierLoop) (idx id : UInt32) (offsetNanos : Nat)
    (ticket : UInt64) : IO Unit := do
  l.wheelDomain.atomically do
    let d ← get
    let now ← match d.harness with
      | some (_, now) => now
      | none          => IO.monoNanosNow
    l.stallRef.atomically do
      let reg' := stallInsertSlot (← get)
        { deadline := now + offsetNanos, idx := idx, id := id, ticket := ticket }
      set reg'
      LeanIn.Runtime.AtomicUInt64.storeRelease l.stallArmed reg'.size.toUInt64

/-- Erase exactly the stall slot `ticket` names. Idempotent: a completion, a refused submission and a teardown
may all run this for the same registration, and a different bounded read on the same connection is untouched. -/
private def CarrierLoop.eraseStallSlot (l : CarrierLoop) (ticket : UInt64) : IO Unit :=
  l.stallRef.atomically do
    let reg' := stallEraseSlot (← get) ticket
    set reg'
    LeanIn.Runtime.AtomicUInt64.storeRelease l.stallArmed reg'.size.toUInt64

/-- **Install this loop's harness clock and arm one deadline on it.** The domain is accepted first, which is
where a live deadline or another harness clock is refused, so a rejected arm neither records a marker nor
queues a timer. `recordMarker` records the instant the advancing driver must move to, and runs before the
deadline is queued so the wheel's due test and the advance see the same arm; the deadline then joins
`timerPending` under its own lock. Returns the marker identity and the retirement call. -/
private def CarrierLoop.armHarness (l : CarrierLoop) (clockId : WheelClockId) (now : IO Nat) (instant : Nat)
    (cancel : Task.Cancel) (fire onCancel : IO Unit) (recordMarker : IO Nat) : IO (Nat × IO Unit) := do
  let id ← l.timerNextId.modifyGet fun n => (n, n + 1)
  l.checkHarnessDomain clockId now
  let marker ← recordMarker
  l.timerPending.atomically do
    modify ({ id := id, deadline := instant, cancel := cancel, fire := fire, onCancel := onCancel } :: ·)
    LeanIn.Runtime.AtomicUInt64.storeRelease l.timerPendingArmed 1
  npUvCtxWheelWake l.handle
  return (marker, l.liveCancelTimer id)

/-- **Arm a timer on the calling thread's own carrier loop under `clockId`'s domain.** The loop's time base
is installed (or confirmed from a repeat arm) before the deadline is queued, so the timer's deadline and the
wheel's due test share one reading; the arm then takes the loop's ordinary path — queued in its
`timerPending`, woken through its own native context, drained by its owner into its own wheel. A loop driven
by a different harness clock, or one still carrying a live deadline, is refused loudly. `recordMarker` runs
once the domain is accepted and before the deadline is queued, so the harness's advance list and the loop's
timer stay in step. `none` when the calling thread owns no loop, which is the default-context and
`runVirtual` shape; the caller keeps its own route there.

This is the seam a harness clock arms through: the owner fires an expiry inside `CarrierLoop.driveOnce`. If a
timer is retired before expiry, `onCancel` runs on the thread invoking retirement, not necessarily the owner.
An advance of the clock only has to move the instant and end the owner's native park.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def armOnOwnCarrierLoop? (clockId : WheelClockId) (now : IO Nat) (instant : Nat) (cancel : Task.Cancel)
    (fire onCancel : IO Unit) (recordMarker : IO Nat) : IO (Option (Nat × IO Unit)) := do
  match ← currentCarrierLoop? with
  | none => return none
  | some l => return some (← l.armHarness clockId now instant cancel fire onCancel recordMarker)

/-- Retire queued and wheeled timers (running each cancellation continuation) and fail parked operations
after the default loop's table has been guarded and published stopped. The loop stays usable for the cleanup
that follows, which is what a deadline needs: a body's close is an ordinary submission and must not be
refused. -/
private def abortAllAfterGuard (table? : Option (TableRef)) : IO Unit := do
  let failures ← IO.mkRef ([] : List IO.Error)
  let mirrors ← defaultLoopMirrors
  -- A timer retired here will never fire. Run its cancellation continuation so a sleeper parked
  -- on it is aborted rather than left for a deadline that cannot arrive. This holds even when no
  -- listener bound a loop table: timers are queued independently of one.
  let pending ← timerPending.atomically do
    let ts ← get; set ([] : List WheelTimer)
    LeanIn.Runtime.AtomicUInt64.storeRelease mirrors.timerPending 0
    return ts.reverse
  let wheeled ← wheelRef.atomically do
    let w ← get; set (Std.TreeMap.empty : Std.TreeMap Nat (Array WheelTimer))
    LeanIn.Runtime.AtomicUInt64.storeRelease mirrors.wheelRef 0
    return w.toList.flatMap (fun (_, ts) => ts.toList)
  for t in pending ++ wheeled do
    recordTeardownFailure failures t.onCancel
  match table? with
  | none => pure ()
  | some table =>
      let parked ← table.atomically do
        let t ← get
        let ps := t.parked
        set { t with parked := [], arrived := [] }
        return ps
      for p in parked do
        recordTeardownFailure failures (do
          -- The default context can be a move's source: a commit-owned source refusal is left to the target's
          -- adoption acknowledgement, while a pre-commit answer settles the abort error and clears the mark. The
          -- answer is the durable record's, so a reused slot cannot turn a committed move into an abort.
          let mut commitOwned := false
          if p.op == .rehome && p.conn != 0 then
            commitOwned := (← npUvCtxRehomeRelease 0 p.ticket 0) == 2
          if commitOwned then
            pure ()
          else
            p.settle (.error (.userError "Io: the loop aborted an operation that was parked")))
  throwTeardownFailures "Io.abortAll: teardown" failures

/-- **Refuse a pinned-group teardown taken in the wrong order.** Snapshots the registered carrier loops under
the registry lock, then for each loop whose installed owning-executor read is `false` checks its table under
the table lock for an active pinned-group listener or a parked pinned accept (`!stopped && !acceptStopped`);
the executor predicate is evaluated outside the table lock. Any match throws `stopPinnedGroupOrderError`
before `Runtime.Io.stop` mutates anything. A loop with no installed read is not treated as executor-owned. -/
private def guardStopTeardownOrder : IO Unit := do
  let loops ← carrierLoops.atomically do
    return (← get).byHandle.map (fun p => p.2)
  for l in loops do
    let stopping? ← l.ownerStopping.atomically do pure (← get)
    match stopping? with
    | none => pure ()
    | some stopping =>
        if ← stopping then
          pure ()
        else
          match ← l.tableRef.get with
          | none => pure ()
          | some table =>
              let active ← table.atomically do
                let t ← get
                pure (!t.stopped && !t.acceptStopped &&
                  (t.pinnedListener || t.parked.any (fun x => x.op == .accept && x.pinnedRoute)))
              if active then
                throw stopPinnedGroupOrderError

/-- **Abort everything waiting, without stopping the loop**: guard the default loop's table against pending
spawns or live children under the same lock a spawn submission checks before insertion, publish it stopped,
fail parked operations, and retire queued and wheeled timers (running each cancellation continuation). A
pending spawn or live child refuses before any timer, parked-operation, table or native mutation, leaving the
caller able to kill or await it and retry. The loop stays usable for the cleanup that follows, which is what a
deadline needs: a body's close is an ordinary submission and must not be refused.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def abortAll : IO Unit := do
  let table? ← loopRef.get
  if let some table := table? then guardAndStopTable table
  abortAllAfterGuard table?

/-- **Stop the running loop**: preflight the pinned-group teardown order, then guard the default loop's table
against pending spawns or live children under the same lock a spawn submission checks before insertion, publish
it stopped, abort parked work and timers (`abortAll`), abort what is waiting on every registered carrier loop
(`CarrierLoop.abortAll`), ask the shim to stop, and drain the loop. Each table's guard refuses on its own table
alone: a refused table is left unstopped so the caller can kill or await the child and retry, while a stage
that already ran — the default context's guard and abort before a carrier loop's guard refuses — has already
taken effect. The abort is separate so a deadline can settle waiters while the loop is still usable by the
cleanup that follows: a connection body's close is an ordinary submission. Each carrier loop is aborted, not
stopped: its timers live on its own wheel, and the loop stays registered and usable for cleanup after the
abort.

Before any mutation, the preflight refuses with `stopPinnedGroupOrderError` when an executor-owned carrier
loop whose installed owner-stopping read is `false` still has an active pinned-group listener or a parked
pinned-group accept: aborting that accept from a foreign thread would push through the owner-only pinned
route, so the supported order is `Sched.Executor.stop` (or `Carriers.stop`) first, then `Runtime.Io.stop`.
A refusal mutates nothing — no table guard or abort, no timer or parked settlement, no carrier abort, no
native stop — so the caller can stop the executor and retry. A live carrier loop with no pinned-group
listener or parked pinned accept is unaffected.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def stop : IO Unit := do
  guardStopTeardownOrder
  -- The default context keeps the same live-child rule as a carrier loop: refuse before `abortAll` or the
  -- native stop, with the child's pid visible in the error, and leave kill and wait usable for the retry; a
  -- childless table is published stopped under the same lock that admits a spawn.
  let table? ← loopRef.get
  if let some table := table? then guardAndStopTable table
  -- Every teardown phase is attempted even if an earlier one throws; the first failure is raised once every
  -- phase, every carrier loop and every drain callback has been tried.
  let failures ← IO.mkRef ([] : List IO.Error)
  recordTeardownFailure failures (abortAllAfterGuard table?)
  -- A carrier loop's timers live on its own wheel, not the default context, so a stop that retired only the
  -- default context would leave a scoped sleep parked on a carrier. Take the registry snapshot under its lock,
  -- as `parkedResolves` does, and abort each loop outside it.
  let loops ← carrierLoops.atomically do
    return (← get).byHandle.map (fun p => p.2)
  for l in loops do
    recordTeardownFailure failures l.abortAll
  -- Retire the default context's per-delivery watchers before the native stop: their table is keyed by
  -- the static default context pointer and would otherwise survive a loop restart, where the epoch
  -- filter silently drops a stale armed watcher's delivery. The queue is drained under the default
  -- driver lease, which excludes the pump; a foreign session keeps the concurrent drain off and only
  -- retires the entries.
  recordTeardownFailure failures (do
    if ← signalWatcherArmed 0 then
      if (← driverActive?) && !(← defaultLeaseOwnedHere) then
        -- A foreign driver session owns the default loop: wake it and wait boundedly for one completed
        -- ctx-0 dispatch pass, so a delivery already fired is dispatched before retirement cancels the
        -- remaining entries. A delivery firing after that pass is the documented cancel race.
        let before ← defaultDispatchPasses.atomically do pure (← get)
        npUvWheelWake
        let mut seen := before
        let mut spins := 0
        while seen == before && spins < 5000000 do
          seen ← defaultDispatchPasses.atomically do pure (← get)
          spins := spins + 1
        retireSignalWatchersOn 0 false
      else
        withDefaultLease (retireSignalWatchersOn 0 true))
  -- Publish the stop before the drain: a ticketed registration racing this stop is then refused, while every
  -- registration admitted earlier is in the registry this drain takes.
  recordTeardownFailure failures npUvStop
  -- Raw and direct registrations are not in the parked table, and a stalled slot or an armed signal waiter
  -- would outlive the loop being retired. Settle every one before teardown discards the old epoch's state; a
  -- still-armed signal waiter gets the typed teardown result `.ok 0`.
  recordTeardownFailure failures (drainRawOn 0)
  recordTeardownFailure failures (drainDirectOn 0)
  recordTeardownFailure failures (do
    let stallMirrors ← defaultLoopMirrors
    stallRef.atomically do
      set (Std.TreeMap.empty : StallRegistry)
      LeanIn.Runtime.AtomicUInt64.storeRelease stallMirrors.stallRef 0)
  recordTeardownFailure failures (resolveSignalWaiterOf signalWaiterRef none .refused (.ok 0))
  recordTeardownFailure failures (do
    match ← loopRef.get with
    | none => pure ()
    | some _table => do
        npUvWheelWake
        -- An active single-carrier driver owns the loop and will drain it; the stopper must not
        -- drive a second pass on the same loop. Any recorded failures are still raised below.
        unless ← driverActive? do
          reapPump
          withDefaultLease do
            let mut active ← npUvRunOnceTimeout 0
            while active == 1 do
              active ← npUvRunOnceTimeout 0
          loopRef.set none)
  throwTeardownFailures "Io.stop: teardown" failures

/-- The eight IPv6 segments of `::1`, `::`, and the v4-mapped loopback `::ffff:127.0.0.1`. -/
private def ipv6LoopbackSegments : Array UInt16 := #[0, 0, 0, 0, 0, 0, 0, 1]
private def ipv6UnspecifiedSegments : Array UInt16 := #[0, 0, 0, 0, 0, 0, 0, 0]
private def ipv6MappedLoopbackSegments : Array UInt16 := #[0, 0, 0, 0, 0, 0xffff, 0x7f00, 1]

/-- The sixteen address bytes of an IPv6 address, in wire order. -/
private def ipv6Wire (a : Std.Net.IPv6Addr) : ByteArray := Id.run do
  let segs := a.segments.toArray
  let mut bytes := ByteArray.empty
  for i in [:8] do
    let seg := segs[i]!
    bytes := (bytes.push (seg >>> 8).toUInt8).push (seg &&& 0xFF).toUInt8
  return bytes

/-- **Bind a listener.** A default bind accepts the IPv4 loopback `127.0.0.1`, the IPv6 loopback `::1` with
`UV_TCP_IPV6ONLY`, and the v4-mapped loopback `::ffff:127.0.0.1` with its IPv4 mapping preserved. Any other
address is refused loudly rather than silently binding a different one than the caller asked for.

`dualStack` is off by default and is the only way to bind the IPv6 wildcard `::`: with it enabled the socket
is bound dual-stack, accepting IPv4 peers on the same handle. It is refused for an IPv4 address rather than
silently ignored; the explicit option is the only route that exposes the wildcard.

When the calling thread owns a carrier loop — the server's bind runs inside the program passed to
`Runtime.runCarriersWait` — the listener is bound on that carrier's own shim context, its connection table is the
loop's table, and that carrier drives the accept and socket completions. No pump thread is started: the carrier
is the driver. On a thread with no loop the default context is used as before, a running loop is stopped first
(`stop`), and a pump thread is started unless a single-carrier driver is active.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def startListener (addr : Std.Net.SocketAddress) (_backlog : UInt32) (dualStack : Bool := false) :
    IO Listener := do
  let (family, wire, port, clearIpv6Only) ← match addr with
    | .v4 a =>
      if dualStack then
        throw (IO.userError "Io.startListener: dualStack is an IPv6 option and the address is IPv4")
      unless a.addr.octets == #v[127, 0, 0, 1] do
        throw (IO.userError "Io.startListener: the shim binds 127.0.0.1 and no other IPv4 address")
      pure ((4 : UInt32), ByteArray.mk a.addr.octets.toArray, a.port, (0 : UInt32))
    | .v6 a =>
      let segs := a.addr.segments.toArray
      let mappedLoopback := segs == ipv6MappedLoopbackSegments
      if dualStack then
        unless segs == ipv6UnspecifiedSegments do
          throw (IO.userError "Io.startListener: dualStack binds the IPv6 wildcard :: and no other address")
      else
        unless segs == ipv6LoopbackSegments || mappedLoopback do
          throw (IO.userError "Io.startListener: the shim binds the IPv6 loopback ::1 or the v4-mapped loopback ::ffff:127.0.0.1; dualStack binds ::")
      -- A v4-mapped loopback socket must leave IPV6ONLY unset for its IPv4 mapping to work.
      pure ((6 : UInt32), ipv6Wire a.addr, a.port, if dualStack || mappedLoopback then (1 : UInt32) else 0)
  let actual (packed : ByteArray) : IO Std.Net.SocketAddress :=
    match unpackSockAddr packed with
    | some a => pure a
    | none => throw (IO.userError "Io.startListener: the shim returned an unreadable bound address")
  match ← currentCarrierLoop? with
  | some l =>
      let packed ← npUvCtxStartAddr l.handle family wire port.toUInt32 clearIpv6Only
      if packed.size == 0 then
        throw (IO.userError "Io.startListener: the shim could not bind the requested address on the carrier loop")
      let boundAddr ← actual packed
      let table ← match ← l.tableRef.get with
        | some table => pure table
        | none =>
            throw (IO.userError "Io.startListener: the carrier loop is shutting down and has no table")
      let owner ← l.ownerTid?
      match owner with
      | some tid =>
          listenerLoopRef.atomically do set (some (l.nativeHandle, tid) : Option (UInt64 × Nat))
      | none =>
          throw (IO.userError "Io.startListener: the carrier loop has no owner to drive the listener")
      return Listener.ofImpl ⟨boundAddr, table, l.nativeHandle, .exclusive, owner, 0⟩
  | none =>
      stop
      let packed ← npUvCtxStartAddr 0 family wire port.toUInt32 clearIpv6Only
      if packed.size == 0 then
        throw (IO.userError "Io.startListener: the shim could not bind the requested address")
      let boundAddr ← actual packed
      let table ← TableRef.new
      loopRef.set (some table)
      listenerLoopRef.atomically do set (none : Option (UInt64 × Nat))
      unless ← driverActive? do ensurePump
      return Listener.ofImpl ⟨boundAddr, table, 0, .exclusive, none, 0⟩

/-- `ListenerImpl.addr` is a `Std.Net.SocketAddress`, so a listener with no IP address needs a value there. A
path listener's endpoint is the path the caller supplied, which `LeanIn.Net.Unix` reports itself; this private
placeholder is therefore never the endpoint of a route, and it is the only thing stored in the field. A route
that bound an IP address keeps reporting it through `sockName` unchanged. -/
private def pipeListenerPlaceholder : Std.Net.SocketAddress := .v4 ⟨⟨#v[0, 0, 0, 0]⟩, 0⟩

/-- **Refuse path bytes a filesystem-namespace Unix-domain socket cannot name.** The kernel's `sun_path` holds
108 bytes including the terminating NUL, so a path of 107 bytes is the longest that names the entry the caller
asked for; a longer one would be truncated to a different name. An empty path has no filesystem meaning, and an
embedded NUL would make the native call see only the prefix. The checks run before any native submission. -/
private def validatePipePath (what : String) (path : ByteArray) : IO Unit := do
  if path.size == 0 then
    throw (.userError s!"{what}: a Unix-domain path must not be empty")
  if 107 < path.size then
    throw (.userError
      s!"{what}: a Unix-domain path is limited to 107 bytes and this one is {path.size} bytes")
  if path.toList.any (fun b => b == (0 : UInt8)) then
    throw (.userError s!"{what}: a Unix-domain path must not contain a NUL byte")

/-- Run one runtime `IO` action as this layer's failing computation. `Task.Async.ofIO` propagates an
`IO.Error` as a thrown exception, which a caller's `try` on the failing computation cannot observe; catching it
here delivers the refusal as the computation's error value instead. -/
private def ofIOError {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    let r ← try
        pure (Except.ok (← act))
      catch e => pure (Except.error e)
    k r ctx⟩

/-- Internal runtime plumbing used by `LeanIn.Net.Unix.listener`; not a supported consumer entry and has no
stability promise. `LeanIn.Net.Unix.listener` is the only supported public filesystem-path listener surface.
The path is validated, then bound on the calling thread's carrier loop when it owns one, so the listener's
accepts and connections stay on that loop exactly as an IP bind's do; on a thread with no loop the default
context is used, a running loop is stopped first, and a pump thread is started unless a single-carrier driver is
active. The returned listener is the existing runtime listener, so `accept` and `close` are the established
operations; `LeanIn.Net.Unix` pairs it with the path it reports as its endpoint.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def startPipeListener (path : ByteArray) : IO Listener := do
  validatePipePath "Io.startPipeListener" path
  match ← currentCarrierLoop? with
  | some l =>
      if (← npUvCtxStartPipe l.handle path) == 0 then
        throw (.userError "Io.startPipeListener: the shim could not bind the requested path on the carrier loop")
      let table ← match ← l.tableRef.get with
        | some table => pure table
        | none =>
            throw (.userError "Io.startPipeListener: the carrier loop is shutting down and has no table")
      let owner ← l.ownerTid?
      match owner with
      | some tid =>
          listenerLoopRef.atomically do set (some (l.nativeHandle, tid) : Option (UInt64 × Nat))
      | none =>
          throw (.userError "Io.startPipeListener: the carrier loop has no owner to drive the listener")
      return Listener.ofImpl ⟨pipeListenerPlaceholder, table, l.nativeHandle, .exclusive, owner, 0⟩
  | none =>
      stop
      if (← npUvCtxStartPipe 0 path) == 0 then
        throw (.userError "Io.startPipeListener: the shim could not bind the requested path")
      let table ← TableRef.new
      loopRef.set (some table)
      listenerLoopRef.atomically do set (none : Option (UInt64 × Nat))
      unless ← driverActive? do ensurePump
      return Listener.ofImpl ⟨pipeListenerPlaceholder, table, 0, .exclusive, none, 0⟩

/-- **A loop with no listener**, for a client-only program outside a carrier loop. The shim creates its loop
on demand; this installs the coordination table `connect` parks in and starts the pump unless a single-carrier
driver owns the loop. A caller that owns a carrier loop uses `clientLoopForCaller` instead. -/
private def clientLoop : IO (TableRef) := do
  match ← loopRef.get with
  | some table => return table
  | none =>
    let _ ← withDefaultLease (npUvRunOnceTimeout 0)
    let table ← TableRef.new
    loopRef.set (some table)
    unless ← driverActive? do ensurePump
    return table

/-- **The loop an outbound client operation runs on.** A calling carrier thread supplies its own loop: its
table and native context handle travel together, because the completion is dispatched on the context that
received the submission and parks in that context's table. A thread with no carrier loop keeps the default
context and the client loop the single-threaded entry installs. -/
private def clientLoopForCaller : IO (TableRef × UInt64) := do
  match ← currentCarrierLoop? with
  | some l =>
      match ← l.tableRef.get with
      | some table => return (table, l.nativeHandle)
      | none =>
          throw (.userError "Io: the carrier loop is shutting down and has no table")
  | none => return (← clientLoop, 0)

/-- **One outbound connect attempt on either address family.** The shim allocates the slot on its own thread
and reports it under this call's token, so the carrier never sees a slot before it exists. The context and
table the submission names are the calling carrier's when the thread owns one, and the default context
otherwise; a completion is delivered by the loop that received the submission, and the returned connection
carries that same context. The libuv connect status is returned as a value (`Except Int Conn`) rather than
folded into prose, so the typed wrapper below can classify a deadline and a resolution wrapper can try the next
address. Submission failures stay on `IO.Error`. -/
private def connectAttempt (addr : Std.Net.SocketAddress) (timeoutMs : UInt32) :
    Task.EAsync IO.Error (Except Int Conn) :=
  ⟨fun k ctx => do
    let (table, loopCtx) ← clientLoopForCaller
    let token ← connectNext.modifyGet fun n => (n, n + 1)
    if token == 0 then
      k (.error (.userError "Io.connect: the connect-token space is exhausted")) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.connect: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← register table token .connect ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
      let submitted ← match addr with
        | .v4 a =>
          let o := a.addr.octets
          let bits : UInt32 :=
            (o[0]!.toUInt32 <<< 24) ||| (o[1]!.toUInt32 <<< 16) ||| (o[2]!.toUInt32 <<< 8) ||| o[3]!.toUInt32
          if loopCtx == 0 then npUvConnectDefaultT bits a.port.toUInt32 token timeoutMs ticket
          else npUvCtxConnectT loopCtx bits a.port.toUInt32 token timeoutMs ticket
        | .v6 a =>
          let bytes := ipv6Wire a.addr
          if loopCtx == 0 then npUvConnect6T bytes a.port.toUInt32 token timeoutMs ticket
          else npUvCtxConnect6T loopCtx bytes a.port.toUInt32 token timeoutMs ticket
      if submitted == 0 then
        withdraw table token .connect ticket
        k (.error (.userError "Io.connect: the loop refused a connect submission")) ctx
      else
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => do
            let out ← match r with
              | .ok (.accepted id)        => do
                  let c ← connOf id table loopCtx
                  pure (.ok (.ok c))
              | .ok (.connectFailure st)  => pure (.ok (.error st))
              | .ok _                     => pure (.error (.userError "Io.connect: the loop delivered a mismatched completion"))
              | .error e                  => pure (.error e)
            k out ctx') ctx⟩

/-- **Connect to a peer**, IPv4 or IPv6, awaited as one of ours. A refused or otherwise failed connect is an
`IO.Error`; the message is libuv's name and status.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connect (addr : Std.Net.SocketAddress) (timeoutMs : UInt32 := 10000) : Task.EAsync IO.Error Conn := do
  match ← connectAttempt addr timeoutMs with
  | .ok c => return c
  | .error status =>
      let e ← Task.EAsync.ofAsync (Task.Async.ofIO (libuvError "a socket connect failed" status))
      throw e

/-- **One filesystem-path connect attempt.** The shim allocates the slot and starts the pipe on its own thread
and reports it under this call's token, so the carrier never sees a slot before it exists. The context and
table the submission names are the calling carrier's when the thread owns one and the default context
otherwise, exactly as an IP connect's are, so the completion is delivered on — and the returned connection
lives in — the loop that received the submission. The libuv status is returned as a value so the public wrapper
can report the native cause. Submission failures stay on `IO.Error`. -/
private def pipeConnectAttempt (path : ByteArray) (timeoutMs : UInt32) :
    Task.EAsync IO.Error (Except Int Conn) :=
  ⟨fun k ctx => do
    let (table, loopCtx) ← clientLoopForCaller
    let token ← connectNext.modifyGet fun n => (n, n + 1)
    if token == 0 then
      k (.error (.userError "Io.connectPipe: the connect-token space is exhausted")) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.connectPipe: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← register table token .connect ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
      let submitted ← if loopCtx == 0 then npUvCtxPipeConnect 0 path token timeoutMs ticket
        else npUvCtxPipeConnect loopCtx path token timeoutMs ticket
      if submitted == 0 then
        withdraw table token .connect ticket
        k (.error (.userError "Io.connectPipe: the loop refused a path connect submission")) ctx
      else
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => do
            let out ← match r with
              | .ok (.accepted id)       => do
                  let c ← connOf id table loopCtx
                  pure (.ok (.ok c))
              | .ok (.connectFailure st) => pure (.ok (.error st))
              | .ok _                    =>
                  pure (.error (.userError "Io.connectPipe: the loop delivered a mismatched completion"))
              | .error e                 => pure (.error e)
            k out ctx') ctx⟩

/-- Internal runtime plumbing used by `LeanIn.Net.Unix.connector`; not a supported consumer entry and has no
stability promise. `LeanIn.Net.Unix.connector` is the only supported public filesystem-path client surface.
The path is validated before submission; a refused or otherwise failed connect is an `IO.Error` naming libuv's
status, so a caller can report the cause rather than parse a message. The returned connection is the existing
`Runtime.Conn`, usable through `LeanIn.Net.Pipe.connectedStream`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectPipe (path : ByteArray) (timeoutMs : UInt32 := 10000) : Task.EAsync IO.Error Conn := do
  let _ ← ofIOError (validatePipePath "Io.connectPipe" path)
  match ← pipeConnectAttempt path timeoutMs with
  | .ok c => return c
  | .error status =>
      let e ← Task.EAsync.ofAsync (Task.Async.ofIO (libuvError "a path connect failed" status))
      throw e

/-- The pinned-connect refusal for a step missing the owner-wake or owner-stop capability. `{op}` is the
public connect operation (`Io.connect` or `Io.connectPipePinned`). -/
def connectPinnedNoOwnerMessage (op : String) : String :=
  s!"{op}: pinned connect requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"

/-- The pinned-connect refusal when the recorded firing identity names a different lane than `Ctx.ownerStop`. -/
def connectPinnedLaneMismatchMessage (op : String) : String :=
  s!"{op}: pinned connect requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane; run the connect on the lane whose Ctx.ownerStop the step carries"

/-- The pinned-connect refusal when the step carries no recorded current lane identity. -/
def connectPinnedNoLaneIdentityMessage (op : String) : String :=
  s!"{op}: pinned connect requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none; call it from a runtime step on an executor lane instead of a synthetic context"

/-- The pinned-connect refusal when the calling thread owns no registered carrier loop. -/
def connectPinnedNoLoopMessage (op : String) : String :=
  s!"{op}: pinned connect requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn"

/-- The pinned-connect refusal when the 32-bit connect-token space is exhausted. -/
def connectPinnedNoTokenMessage (op : String) : String :=
  s!"{op}: no connect token could be minted because the 32-bit connect-token space is exhausted; wait for an in-flight connect to settle before retrying"

/-- The pinned-connect refusal when the 64-bit registration-ticket space is exhausted. -/
def connectPinnedNoTicketMessage (op : String) : String :=
  s!"{op}: no registration ticket could be minted because the 64-bit registration-ticket space is exhausted; wait for in-flight operations to settle before retrying"

/-- The pinned-connect refusal when the loop refuses a connect submission. -/
def connectSubmissionRefusedMessage : String :=
  "Io.connect: the carrier loop refused the connect submission because its submission queue is full or it stopped; retry the connect on a live loop"

/-- The pinned-connect refusal when the loop refuses a path connect submission. -/
def connectPipeSubmissionRefusedMessage : String :=
  "Io.connectPipePinned: the carrier loop refused the path connect submission because its submission queue is full or it stopped; retry the path connect on a live loop"

/-- The pinned-connect refusal when the loop delivered a mismatched completion. -/
def connectPinnedMismatchedCompletionMessage (op : String) : String :=
  s!"{op}: the loop delivered a mismatched completion for the connect; no connection was produced; retry the connect on a live loop"

/-- **One pinned filesystem-path connect attempt.**

With an owner-stop capability the caller's continuation is settled through one registration made before the
operation can park: the closed/error item is registered before the parked entry and the native submission, the
completion commits the result item through that same registration as the sole arbitration, and the stop section
places the closed item if the close wins first. A registration refused at that point means the close already
took its registrations, so the attempt settles closed on its own (owner) thread. A local submission refusal also
settles on the owner thread and retires the registration; no await has registered a waiter yet, so the closed
item cannot call the continuation a second time.

The capability is part of the preflight: a step without `Ctx.ownerStop` is refused with the
missing-owner-capability error before any loop, ticket or native submission, and no fallback route is consulted. The loop
is the calling thread's own carrier loop; a thread with no loop is refused and the default context is never used
for a pinned path connect.

The returned connection records the native context, has its delivery route published before this returns, and
travels beside the owner identity its handle's operations compare against — the executor's opaque token and the
normalized worker index, taken from the context's **current firing identity** (`Ctx.currentOwnerLane?`) rather
than from the writable worker field. A step that records no settlement capability, no resolvable current lane
identity, a recorded identity on a different lane than the settlement capability, or no carrier loop, is refused
rather than falling back; the writable token and worker fields are never consulted for a pinned connect. The
libuv status is a value (`Except Int (Conn × Sched.Executor.OwnerToken × Nat)`) so the typed wrapper can
classify it. -/
private def connectPipePinnedAttempt (path : ByteArray) (timeoutMs : UInt32) :
    Task.EAsync IO.Error (Except Int (Conn × Sched.Executor.OwnerToken × Nat)) :=
  ⟨fun k ctx => do
    -- The lane comes from the opaque current identity: its token and normalized worker index authorize the
    -- attempt, and become the recorded owner of the connection and of its delivery route. A step that records
    -- no resolvable current identity, or whose identity names a different lane than the settlement capability,
    -- is refused; the writable worker index is never read. The settlement capability stays the caller's
    -- `ctx.ownerStop` and is both the registration target and the lane the committed item lands on.
    let (execToken, owner, wake, stopCap) ←
      match ctx.ownerWake?, ctx.ownerStop with
      | some wake, some stopCap =>
          -- The identity compared with the settlement capability decides the case; `currentOwnerLane?` is read
          -- only to obtain the token/index of a lane the identity has already confirmed.
          let laneMatch ← ctx.matchesCurrentOwnerStop stopCap
          match laneMatch, ctx.currentOwnerLane? with
          | some true, some (token, index) => pure (token, index, wake, stopCap)
          | some false, _ =>
              -- A recorded identity names a lane other than the settlement capability: refuse.
              k (.error (.userError (connectPinnedLaneMismatchMessage "Io.connectPipePinned"))) ctx
              return
          | _, _ =>
              -- No recorded current identity (or an identity/lane pair that cannot both be true): a pinned
              -- connect requires the identity to name its lane, and the writable worker index is never read as
              -- a substitute.
              k (.error (.userError (connectPinnedNoLaneIdentityMessage "Io.connectPipePinned"))) ctx
              return
      | _, _ =>
          -- A pinned connect is settled and delivered through the connecting step's owner lane. A step without
          -- that capability (synthetic or unbound) is refused here, before any loop, ticket or native
          -- submission, rather than falling back to a route that cannot settle the attempt.
          k (.error (.userError (connectPinnedNoOwnerMessage "Io.connectPipePinned"))) ctx
          return
    -- The native loop is the calling thread's own carrier loop, so with an identity present that thread is the
    -- lane the identity names and the selector itself reads no writable worker index; a thread with no loop is
    -- refused below and the default context is never used for a pinned connect.
    let (table, loopCtx) ← clientLoopForCaller
    if loopCtx == 0 then
      k (.error (.userError (connectPinnedNoLoopMessage "Io.connectPipePinned"))) ctx
      return
    let token ← connectNext.modifyGet fun n => (n, n + 1)
    if token == 0 then
      k (.error (.userError (connectPinnedNoTokenMessage "Io.connectPipePinned"))) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError (connectPinnedNoTicketMessage "Io.connectPipePinned"))) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    -- The one-shot owner settlement is registered before the parked entry or the native submission exists:
    -- the stop section places the closed item on the owner's lane, and the completion commits the result
    -- through the same registration. A refused registration means the close already took its registrations,
    -- so this attempt settles closed now, on its own (owner) thread.
    let some stopId ← Sched.Executor.OwnerStop.register stopCap
        (resolveItem ctx.routeAt cell (.error loopGoneError)) | k (.error loopGoneError) ctx
    -- The completion's origin is the current firing identity's comparison: the same lane as the settlement
    -- capability, on a thread the runtime registered as that lane, commits owner-origin and needs no wake, while
    -- a known different lane, a thread the runtime registered as another lane or did not register at all, or no
    -- recorded identity at all commits foreign, whose accepted branch issues the executor's carrier wake itself.
    -- The writable worker index takes no part, and the settlement capability stays both the registration target
    -- and the lane the item lands on.

    let laneOwned ← ctx.matchesCurrentOwnerStop stopCap

    let commit : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
      match laneOwned with
      | some false => fun id it => Sched.Executor.OwnerStop.commit stopCap id it
      | some true  => fun id it => Sched.Executor.OwnerStop.commitOwner stopCap id it
      | none       => fun id it => Sched.Executor.OwnerStop.commit stopCap id it

    -- A refused commit means the stop section has already placed the closed item, so this delivery appends
    -- nothing; the accepted foreign branch issues its own carrier wake, so this push adds none.
    let push : Task.Item → BaseIO Unit := fun it => do
      let _ ← commit stopId it
      pure ()
    match ← register table token .connect ticket cell push (deferred := true) (route := ctx.routeAt) with
    | .error e =>
        Sched.Executor.OwnerStop.cancel stopCap stopId
        k (.error e) ctx
    | .ok () =>
      let submitted ← npUvCtxPipeConnect loopCtx path token timeoutMs ticket
      if submitted == 0 then
        withdraw table token .connect ticket
        -- A local submission refusal is this step's own (owner) thread. No await has registered a waiter
        -- yet, so the closed item can never call the continuation; retiring the registration and reporting
        -- here settles it exactly once.
        Sched.Executor.OwnerStop.cancel stopCap stopId
        k (.error (.userError connectPipeSubmissionRefusedMessage)) ctx
      else
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => do
            let out ← match r with
              | .ok (.accepted id)        => do
                  let c ← connOf id table loopCtx (pinned := true)
                  let route := discardAdmission wake
                  let ownerRoute := ownerLegRoute wake (ctx.routeAt owner)
                  Conn.setDelivery c ownerRoute route (some wake)
                    (match ctx.ownerStop with
                     | some cap =>
                         some fun it => do
                           match ← Sched.Executor.OwnerStop.register cap it with
                           | some _ => return .accepted
                           | none   => return .refused
                     | none => none)
                    (some stopCap)
                  pure (.ok (.ok (c, execToken, owner)))
              | .ok (.connectFailure st)  => pure (.ok (.error st))
              | .ok _                     => pure (.error (.userError (connectPinnedMismatchedCompletionMessage "Io.connectPipePinned")))
              | .error e                  => pure (.error e)
            k out ctx') ctx⟩

/-- **Adopt one end of a pipe pair onto `loop`**, returning it as a connection. This is the native submission
behind `LeanIn.Net.Pipe.End.adopt`. The selected loop's own thread allocates the slot and opens the descriptor as
a `uv_pipe_t`, so the adopted end lives in that loop's native context and every operation it takes through
`Conn` is submitted there. The submission is queue-based, so the selected loop need not be the caller's own: a
loop registered by another carrier is woken and applies the adoption itself. A loop with no registered
carrier-state is refused before any native work, because nothing would apply the submission; a refused native
submission is reported, and the shim has released the descriptor by then, raising that release's own failure
when it could not. Private: `LeanIn.Net.Pipe.End.adopt` is its only caller. -/
private def adoptPipe (fd : UInt32) (loop : CarrierLoop) (finishCapable : Bool := true) :
    Task.EAsync IO.Error Conn :=
  ⟨fun k ctx => do
    -- Until the native submission below, the descriptor is still this caller's, so every pre-submit refusal
    -- closes it exactly once. Closing is itself fallible and the wait must still be settled, so a failed close
    -- is reported with the refusal instead of escaping past the settlement and leaving the caller parked. From
    -- the `npUvCtxPipeOpen` call on, the shim owns the descriptor: it adopts it or releases it itself when it
    -- refuses the submission, so nothing here may close it again.
    let refuse : IO.Error → IO Unit := fun e => do
      let closeErr? ← try
          npUvPipeCloseFd fd
          pure (none : Option IO.Error)
        catch closeErr =>
          pure (some closeErr)
      match closeErr? with
      | none => k (.error e) ctx
      | some closeErr =>
          k (.error (.userError s!"{e}; closing the unadopted pipe descriptor also failed: {closeErr}")) ctx
    let table ← match ← loop.tableRef.get with
      | some t => pure t
      | none   =>
          refuse (.userError "Io.adoptPipe: the selected loop is shutting down and has no table")
          return
    match ← carrierLoopForCtx? loop.nativeHandle with
    | none =>
        refuse loopGoneError
        return
    | some _ => pure ()
    let token ← match ← freshAdoptToken with
      | some t => pure t
      | none =>
          refuse (.userError "Io.adoptPipe: the adoption-token space is exhausted")
          return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          refuse (.userError "Io.adoptPipe: the registration-ticket space is exhausted")
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← register table token .adopt ticket cell ctx.resumeShared with
    | .error e => refuse e
    | .ok () =>
      -- The native submission owns the descriptor even when it refuses the record. A refusal whose own release
      -- of the descriptor fails raises that close failure: the registration is withdrawn and the waiter settled
      -- with it, rather than left parked while a descriptor the shim could not release goes unaccounted for.
      let queued? ← try
          pure (some (← npUvCtxPipeOpen loop.nativeHandle fd token ticket))
        catch e =>
          withdraw table token .adopt ticket
          k (.error e) ctx
          pure (none : Option UInt32)
      match queued? with
      | none => pure ()
      | some queued =>
        if queued == 0 then
          withdraw table token .adopt ticket
          k (.error (.userError "Io.adoptPipe: the selected loop refused the adoption submission")) ctx
        else
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => do
              let out ← match r with
                | .ok (.accepted id) =>
                    pure (.ok (← connOf id table loop.nativeHandle (finishCapable := finishCapable)))
                | .ok _              =>
                    pure (.error (.userError "Io.adoptPipe: the loop delivered a mismatched completion"))
                | .error e           => pure (.error e)
              k out ctx') ctx⟩

/-- **Why a connect did not produce a connection**, when the cause is the peer or the deadline rather than the
local loop. `failed` carries libuv's name and status, which a caller can report without parsing. -/
inductive ConnectFailure where
  /-- The shim's connect timer expired. -/
  | timedOut
  /-- The connect failed at libuv; the message is its name and status. -/
  | failed (message : String)
  /-- The local loop could not accept or complete the connect. -/
  | local (message : String)

private def liftIOFail {α : Type} (act : IO α) : Task.EAsync ConnectFailure α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def captureConnect {α : Type} (a : Task.EAsync IO.Error α) :
    Task.EAsync ConnectFailure (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok (.ok v)
    | .error e => .ok (.error e)) ctx') ctx⟩

/-- **One pinned outbound connect attempt on either address family.**

With an owner-stop capability the caller's continuation is settled through one registration made before the
operation can park: the closed/error item is registered before the parked entry and the native submission, the
completion commits the result item through that same registration as the sole arbitration, and the stop section
places the closed item if the close wins first. A registration refused at that point means the close already
took its registrations, so the attempt settles closed on its own (owner) thread. A local submission refusal also
settles on the owner thread and retires the registration; no await has registered a waiter yet, so the closed
item cannot call the continuation a second time.

The capability is part of the preflight: a step without `Ctx.ownerStop` is refused with the
missing-owner-capability error before any loop, ticket or native submission, and no fallback route is consulted.

The returned connection records the native context, has its delivery route published before this returns, and
travels beside the owner identity its handle's operations compare against — the executor's opaque token and the
normalized worker index, taken from the context's **current firing identity** (`Ctx.currentOwnerLane?`) rather
than from the writable worker field. A step that records no settlement capability, no resolvable current lane
identity, a recorded identity on a different lane than the settlement capability, or no carrier loop, is refused
rather than falling back; the writable token and worker fields are never consulted for a pinned connect. The
libuv status is a value
(`Except Int (Conn × Sched.Executor.OwnerToken × Nat)`) so the typed wrapper can classify it. -/
private def connectPinnedAttempt (addr : Std.Net.SocketAddress) (timeoutMs : UInt32) :
    Task.EAsync IO.Error (Except Int (Conn × Sched.Executor.OwnerToken × Nat)) :=
  ⟨fun k ctx => do
    -- The lane comes from the opaque current identity: its token and normalized worker index authorize the
    -- attempt, and become the recorded owner of the connection and of its delivery route. A step that records
    -- no resolvable current identity, or whose identity names a different lane than the settlement capability,
    -- is refused; the writable worker index is never read. The settlement capability stays the caller's
    -- `ctx.ownerStop` and is both the registration target and the lane the committed item lands on.
    let (execToken, owner, wake, stopCap) ←
      match ctx.ownerWake?, ctx.ownerStop with
      | some wake, some stopCap =>
          -- The identity compared with the settlement capability decides the case; `currentOwnerLane?` is read
          -- only to obtain the token/index of a lane the identity has already confirmed.
          let laneMatch ← ctx.matchesCurrentOwnerStop stopCap
          match laneMatch, ctx.currentOwnerLane? with
          | some true, some (token, index) => pure (token, index, wake, stopCap)
          | some false, _ =>
              -- A recorded identity names a lane other than the settlement capability: refuse.
              k (.error (.userError (connectPinnedLaneMismatchMessage "Io.connect"))) ctx
              return
          | _, _ =>
              -- No recorded current identity (or an identity/lane pair that cannot both be true): a pinned
              -- connect requires the identity to name its lane, and the writable worker index is never read as
              -- a substitute.
              k (.error (.userError (connectPinnedNoLaneIdentityMessage "Io.connect"))) ctx
              return
      | _, _ =>
          -- A pinned connect is settled and delivered through the connecting step's owner lane. A step without
          -- that capability (synthetic or unbound) is refused here, before any loop, ticket or native
          -- submission, rather than falling back to a route that cannot settle the attempt.
          k (.error (.userError (connectPinnedNoOwnerMessage "Io.connect"))) ctx
          return
    -- The native loop is the calling thread's own carrier loop, so with an identity present that thread is the
    -- lane the identity names and the selector itself reads no writable worker index; a thread with no loop is
    -- refused below and the default context is never used for a pinned connect.
    let (table, loopCtx) ← clientLoopForCaller
    if loopCtx == 0 then
      k (.error (.userError (connectPinnedNoLoopMessage "Io.connect"))) ctx
      return
    let token ← connectNext.modifyGet fun n => (n, n + 1)
    if token == 0 then
      k (.error (.userError (connectPinnedNoTokenMessage "Io.connect"))) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError (connectPinnedNoTicketMessage "Io.connect"))) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    -- The one-shot owner settlement is registered before the parked entry or the native submission exists:
    -- the stop section places the closed item on the owner's lane, and the completion commits the result
    -- through the same registration. A refused registration means the close already took its registrations,
    -- so this attempt settles closed now, on its own (owner) thread.
    let some stopId ← Sched.Executor.OwnerStop.register stopCap
        (resolveItem ctx.routeAt cell (.error loopGoneError)) | k (.error loopGoneError) ctx
    -- The completion's origin is the current firing identity's comparison: the same lane as the settlement
    -- capability, on a thread the runtime registered as that lane, commits owner-origin and needs no wake, while
    -- a known different lane, a thread the runtime registered as another lane or did not register at all, or no
    -- recorded identity at all commits foreign, whose accepted branch issues the executor's carrier wake itself.
    -- The writable worker index takes no part, and the settlement capability stays both the registration target
    -- and the lane the item lands on.

    let laneOwned ← ctx.matchesCurrentOwnerStop stopCap

    let commit : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
      match laneOwned with
      | some false => fun id it => Sched.Executor.OwnerStop.commit stopCap id it
      | some true  => fun id it => Sched.Executor.OwnerStop.commitOwner stopCap id it
      | none       => fun id it => Sched.Executor.OwnerStop.commit stopCap id it

    -- A refused commit means the stop section has already placed the closed item, so this delivery appends
    -- nothing; the accepted foreign branch issues its own carrier wake, so this push adds none.
    let push : Task.Item → BaseIO Unit := fun it => do
      let _ ← commit stopId it
      pure ()
    match ← register table token .connect ticket cell push (deferred := true) (route := ctx.routeAt) with
    | .error e =>
        Sched.Executor.OwnerStop.cancel stopCap stopId
        k (.error e) ctx
    | .ok () =>
      let submitted ← match addr with
        | .v4 a =>
          let o := a.addr.octets
          let bits : UInt32 :=
            (o[0]!.toUInt32 <<< 24) ||| (o[1]!.toUInt32 <<< 16) ||| (o[2]!.toUInt32 <<< 8) ||| o[3]!.toUInt32
          npUvCtxConnectT loopCtx bits a.port.toUInt32 token timeoutMs ticket
        | .v6 a =>
          let bytes := ipv6Wire a.addr
          npUvCtxConnect6T loopCtx bytes a.port.toUInt32 token timeoutMs ticket
      if submitted == 0 then
        withdraw table token .connect ticket
        -- A local submission refusal is this step's own (owner) thread. No await has registered a waiter
        -- yet, so the closed item can never call the continuation; retiring the registration and reporting
        -- here settles it exactly once.
        Sched.Executor.OwnerStop.cancel stopCap stopId
        k (.error (.userError connectSubmissionRefusedMessage)) ctx
      else
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => do
            let out ← match r with
              | .ok (.accepted id)        => do
                  let c ← connOf id table loopCtx (pinned := true)
                  let route := discardAdmission wake
                  let ownerRoute := ownerLegRoute wake (ctx.routeAt owner)
                  Conn.setDelivery c ownerRoute route (some wake)
                    (match ctx.ownerStop with
                     | some cap =>
                         some fun it => do
                           match ← Sched.Executor.OwnerStop.register cap it with
                           | some _ => return .accepted
                           | none   => return .refused
                     | none => none)
                    (some stopCap)
                  pure (.ok (.ok (c, execToken, owner)))
              | .ok (.connectFailure st)  => pure (.ok (.error st))
              | .ok _                     => pure (.error (.userError (connectPinnedMismatchedCompletionMessage "Io.connect")))
              | .error e                  => pure (.error e)
            k out ctx') ctx⟩

/-- **Classify a pinned connect attempt's outcome.** A connect deadline is `.timedOut`; a local registration or
submission failure is `.local`; every libuv cause is `.failed` with its name and status. -/
private def classifyPinnedConnect {α : Type} (a : Task.EAsync IO.Error (Except Int α)) :
    Task.EAsync ConnectFailure α := do
  match ← captureConnect a with
  | .error e        => throw (.local (toString e))
  | .ok (.ok v)     => return v
  | .ok (.error st) =>
      let name ← liftIOFail (npUvErrName st.natAbs.toUInt32)
      if name == "ETIMEDOUT" then throw .timedOut
      else throw (.failed s!"{name} ({st})")

/-- **Connect with a typed failure.** A connect deadline is `.timedOut`; every other failure is `.failed` with
libuv's name and status. The deadline is the shim's connect timer, so a stalled peer is the case this reports
without waiting for the OS's own timeout.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectChecked (addr : Std.Net.SocketAddress) (timeoutMs : UInt32 := 10000) :
    Task.EAsync ConnectFailure Conn := do
  match ← captureConnect (connectAttempt addr timeoutMs) with
  | .error e        => throw (.local (toString e))
  | .ok (.ok c)     => return c
  | .ok (.error st) =>
      let name ← liftIOFail (npUvErrName st.natAbs.toUInt32)
      if name == "ETIMEDOUT" then throw .timedOut
      else throw (.failed s!"{name} ({st})")

/-- **Connect with a typed failure, pinned to the registering step's owner.** The failure classification is
`connectChecked`'s. The connection is the one a pinned registration produced, and the executor token and owner
index beside it are the identity its handle's operations compare against. **Entry-form classification:** loop-required — the registering step must carry its owner-lane identity and the calling thread must own a registered carrier loop; see `docs/interface.md` §8. The executor token and owner index beside it are the identity its handle's operations compare against.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectPinnedChecked (addr : Std.Net.SocketAddress) (timeoutMs : UInt32 := 10000) :
    Task.EAsync ConnectFailure (Conn × Sched.Executor.OwnerToken × Nat) :=
  classifyPinnedConnect (connectPinnedAttempt addr timeoutMs)

/-- **Connect to a filesystem-path socket with a typed failure, pinned to the registering step's owner.** The
path is validated before submission, with the same empty-path, NUL-byte and 107-byte-cap refusals as
`connectPipe`; the failure classification is `connectPinnedChecked`'s, so a connect deadline is `.timedOut`, a
local validation, registration or submission failure is `.local`, and every libuv cause is `.failed` with its
name and status. The connection is the one a pinned registration produced, born pinned on the registering step's
owner route, and the executor token and owner index beside it are the identity its handle's operations compare
against. Internal runtime plumbing: `LeanIn.Net.Unix` is the supported path-endpoint client surface.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectPipePinnedChecked (path : ByteArray) (timeoutMs : UInt32 := 10000) :
    Task.EAsync ConnectFailure (Conn × Sched.Executor.OwnerToken × Nat) :=
  classifyPinnedConnect (do
    let _ ← ofIOError (validatePipePath "Io.connectPipePinned" path)
    connectPipePinnedAttempt path timeoutMs)

/-- **Why a name resolution did not produce addresses.** `failed` is the resolver's own refusal (libuv status);
`local` is this runtime's loop, submission or registration failing, which a caller reports on its I/O channel. -/
inductive ResolveFailure where
  /-- The resolver failed; the message is libuv's name and status. -/
  | failed (message : String)
  /-- The local loop could not accept or complete the resolution. -/
  | local (message : String)

private def liftIOResolve {α : Type} (act : IO α) : Task.EAsync ResolveFailure α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def captureResolve {α : Type} (a : Task.EAsync IO.Error α) :
    Task.EAsync ResolveFailure (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok (.ok v)
    | .error e => .ok (.error e)) ctx') ctx⟩

/-- The ambient computation's token, read at the step that is running. A resolution parks under it, which is
what lets `Runtime.Leaf.cancel` attribute and withdraw the registration (and the native submission) of the
computation it cancels. -/
private def currentCancel : Task.Async Task.Cancel := ⟨fun k ctx => k ctx.cancel ctx⟩

/-- The outcome of publishing a resolution: registered and queued, refused because the loop will not take it, or
stopped before either because the owning computation's token is already set. -/
private inductive ResolveSubmit where
  | submitted
  | cancelled
  | refused (e : IO.Error)

/-- **Register and submit a resolution as one step.** Both happen under the loop table's lock — the same lock
`cancelResolves` takes to withdraw them — so a cancellation either finds the registration and withdraws it, or
is seen by the token check here, which then neither registers nor submits. `ctx` is the native context that
owns `loop`: `0` for the default context, or the calling carrier's own handle, and the submission names it so
the completion is dispatched there. The native submission is only queued here; the loop applies it on its own
thread. A refused submission takes its own registration back under the same lock, so no completion can later be
delivered to a cell nothing owns. -/
private def submitResolve (ctx : UInt64) (loop : TableRef) (token : UInt32) (ticket : UInt64)
    (host : String) (cell : Task.Join (Except IO.Error Result)) (push : Task.Item → BaseIO Unit)
    (owner : Task.Cancel) : IO ResolveSubmit :=
  loop.atomically do
    let t : Table ← get
    if t.stopped then return .refused stoppedLoopError
    if ← owner.isSet then return .cancelled
    let entry : Parked :=
      { conn := token, op := .resolve, ticket := ticket, cell := cell, push := push, owner := some owner,
        route := fun _ it => push it }
    set { t with parked := t.parked ++ [entry] }
    let submitted ← if ctx == 0 then npUvResolveT host token ticket
                    else npUvCtxResolveT ctx host token ticket
    if submitted == 0 then
      let (_, t') := (← get).takeWhere
        (fun p => p.op == .resolve && p.conn == token && p.ticket == ticket)
      set t'
      return .refused (.userError "Io.resolveHost: the loop refused a resolve submission")
    else
      return .submitted

/-- A step that never resumes. It is what a resolution does when its owning computation's token is already set
at publication: the cancellation has already resolved the computation's handle, so returning normally would
complete it a second time. Nothing of the step runs after this. -/
private def abandoned {α : Type} : Task.EAsync ResolveFailure α := ⟨fun _ _ => pure ()⟩

/-- Resolve `host`, registering under the running computation's token, and run `onRegistered` on the submitting
carrier once the native submission is queued and before the operation parks. -/
private def resolveCore (host : String) (port : UInt16) (onRegistered : IO Unit) :
    Task.EAsync ResolveFailure (Array Std.Net.SocketAddress) := do
  let (table, loopCtx) ← liftIOResolve clientLoopForCaller
  let token ← liftIOResolve (connectNext.modifyGet fun n => (n, n + 1))
  if token == 0 then
    throw (.local "Io.resolveHost: the resolve-token space is exhausted")
  let maybeTicket ← liftIOResolve freshTicket
  let ticket ← match maybeTicket with
    | some t => pure t
    | none => throw (.local "Io.resolveHost: the registration-ticket space is exhausted")
  let owner ← Task.EAsync.ofAsync currentCancel
  let cell ← liftIOResolve (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
  let push ← Task.EAsync.ofAsync Task.Async.resumeShared
  match ← liftIOResolve (submitResolve loopCtx table token ticket host cell push owner) with
  | .cancelled => abandoned
  | .refused e => throw (.local (toString e))
  | .submitted =>
      liftIOResolve onRegistered
      let handle : Task.Task (Except IO.Error Result) := ⟨cell, owner⟩
      match ← captureResolve (Task.Async.await handle) with
      | .error e => throw (.local (toString e))
      | .ok (.resolved addrs) =>
          return addrs.map fun a => match a with
            | .v4 v => .v4 { v with port := port }
            | .v6 v => .v6 { v with port := port }
      | .ok (.resolveFailure st) =>
          let name ← liftIOResolve (npUvErrName st.natAbs.toUInt32)
          throw (.failed s!"{name} ({st})")
      | .ok _ => throw (.local "Io.resolveHost: the loop delivered a mismatched completion")

/-- **Resolve `host` to its A and AAAA addresses** (`AF_UNSPEC`, stream sockets), in the resolver's order. The
resolution runs on the loop, through libuv's threadpool, so no carrier blocks on `getaddrinfo`; the returned
addresses carry `port`. A resolver refusal is `.failed`; a loop or submission refusal is `.local`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def resolveChecked (host : String) (port : UInt16) :
    Task.EAsync ResolveFailure (Array Std.Net.SocketAddress) :=
  resolveCore host port (pure ())

/-- **Resolve with a registration acknowledgement.** `onRegistered` runs on the submitting carrier after
`uv_getaddrinfo`'s submission is queued and before the operation parks, so a caller that must synchronise on the
registration — a cancellation that has to arrive before the loop applies it, or a control that reads the parked
state — waits on this rather than on a delay.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def resolveCheckedOnRegistered (host : String) (port : UInt16) (onRegistered : IO Unit) :
    Task.EAsync ResolveFailure (Array Std.Net.SocketAddress) :=
  resolveCore host port onRegistered

/-- The resolution registrations in one loop's table. -/
private def parkedResolvesIn (table : TableRef) : IO Nat :=
  table.atomically do
    let t ← get
    return t.parked.foldl (fun n p => if p.op == .resolve then n + 1 else n) 0

/-- **How many resolutions are parked right now.** A reading of every live loop's Lean-side table — the default
context's and each registered carrier loop's, a displaced one included — separate from the native requests libuv
holds; `resolveStats` reports both.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def parkedResolves : IO Nat := do
  -- The registry snapshot is taken under the lock, then each loop's table is read in IO. The reading is a
  -- diagnostic, not a transaction: a loop that retires between the snapshot and its read contributes its
  -- last-known table (or none), and no native context is touched here.
  let loops ← carrierLoops.atomically do
    return (← get).byHandle.map (fun p => p.2)
  let mut total := 0
  if let some table ← loopRef.get then total := total + (← parkedResolvesIn table)
  for l in loops do
    match ← l.tableRef.get with
    | some table => total := total + (← parkedResolvesIn table)
    | none => pure ()
  return total

/-- **Record the parked-resolution count at the cancelling computation's outer-handle resolution point.**
`Runtime.Leaf.cancel` calls this immediately before `Join.resolveFirst`, after the loop withdrawal, so a reading of
`0` states that the cancelled resolution's registration was already gone at the moment its handle was settled.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def observeOuterResolve : IO Unit := do
  let n ← parkedResolves
  resolveTelemetryModify fun s => { s with outerResolveParked := n }

/-- The shim's cancellation statuses, kept named so the distinction between "nothing outstanding" and a
genuine refusal is visible at every match. -/
private def cancelStatusQueued   : UInt32 := 1
private def cancelStatusAccepted : UInt32 := 2
private def cancelStatusNothing  : UInt32 := 3

/-- **Withdraw every parked operation owned by `c` and begin cleanup for its undelivered spawns.** `Runtime.Leaf.cancel`
calls this after it sets the token, so a cancelled computation's registrations leave the tables at the
cancellation rather than at whatever completion arrives later. The scan covers the default context's table and
a snapshot of every carrier loop in `carrierLoops.byHandle`; the registry lock is released before any table
lock is taken, and no two table locks are held at once. Each withdrawn resolution asks the shim to withdraw the
submission on the context that received it: one still in the queue is removed before the loop can apply it; one
the loop has claimed is withdrawn in `apply_submit` if the claim is consumed before `uv_getaddrinfo`, so no
request is started and no libuv cancellation applies; and one already submitted gets a reserved-path cancellation
that the loop thread turns into `uv_cancel`, with the request retained through its callback.

For spawns, the table lock removes the matching owner-keyed `.spawn` parked entry and marks each matching
`awaitingDelivery` live entry `cleanupOnly`; outside that lock the bounded cleanup kill is submitted for every
entry that needs one. A queue refusal is retained in the entry and returned here through the existing
cancellation refusal channel; all other cleanup failures surface through the loop's release refusal and are
retried by driver passes and cleanup events.

The registration's cell is not settled here. The cancelled computation's own token stops its continuation from
running, and its handle is resolved by the caller's cancellation; settling the inner cell as well could deliver
a second completion to a step whose outer handle is already resolved.

A "nothing outstanding" answer is not a failure: the native request may have completed or may never have been
applied. A genuine refusal is returned, not swallowed, so `Runtime.Leaf.cancel` can finish the outer handle and the
registry cleanup before surfacing it.

A lookup that has already been applied to libuv cannot be guaranteed never to have started. That case is
reported by the shim's monotone started count and its late-completion count, not asserted away: only the queued
(not-yet-applied) cancellation is deterministic. -/
private def withdrawCancelledOn (loopCtx : UInt64) (table : TableRef) (c : Task.Cancel) :
    IO (Option IO.Error) := do
  let (takenResolves, cleanupIds) ← table.atomically do
    let t ← get
    let (mine, rest) := t.parked.partition fun p =>
      match p.owner with
      | some o => o.id == c.id && (p.op == .resolve || p.op == .spawn)
      | none => false
    let resolves := mine.filter fun p => p.op == .resolve
    let mut live : List LiveProcess := []
    let mut cleanupIds : List UInt32 := []
    for p in t.liveProcs do
      let p' ← match p.ownership with
        | .awaitingDelivery owner =>
            if owner.id == c.id then
              let p' := { p with ownership := .cleanupOnly }
              if p'.needsCleanupKill then cleanupIds := p'.id :: cleanupIds
              pure p'
            else pure p
        | _ => pure p
      live := live ++ [p']
    set { t with parked := rest, liveProcs := live }
    pure (resolves, cleanupIds.reverse)
  let mut refusal : Option IO.Error := none
  for p in takenResolves do
    let status ←
      if loopCtx == 0 then npUvResolveCancel p.conn
      else npUvCtxResolveCancel loopCtx p.conn
    if status == cancelStatusQueued then
      resolveTelemetryModify fun s =>
        { s with withdrawn := s.withdrawn + 1, queuedRemoved := s.queuedRemoved + 1 }
    else if status == cancelStatusAccepted then
      resolveTelemetryModify fun s =>
        { s with withdrawn := s.withdrawn + 1, cancelRequested := s.cancelRequested + 1 }
    else if status == cancelStatusNothing then
      -- The registration is gone, but no native request needed withdrawing. This is not a refusal.
      resolveTelemetryModify fun s =>
        { s with withdrawn := s.withdrawn + 1, noOutstanding := s.noOutstanding + 1 }
    else
      resolveTelemetryModify fun s =>
        { s with withdrawn := s.withdrawn + 1, cancelRefused := s.cancelRefused + 1 }
      if refusal.isNone then
        refusal := some (.userError
          s!"Io.cancelResolves: the shim refused to cancel resolution {p.conn} (status {status})")
  for id in cleanupIds do
    match ← tryCleanupKill loopCtx table id with
    | some e =>
        if refusal.isNone then refusal := some e
    | none => pure ()
  return refusal

/-- **Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def cancelResolves (c : Task.Cancel) : IO (Option IO.Error) := do
  let mut routes : List (UInt64 × TableRef) := []
  if let some table ← loopRef.get then routes := (0, table) :: routes
  let loops ← carrierLoops.atomically do
    return (← get).byHandle.map (fun p => p.2)
  for l in loops do
    match ← l.tableRef.get with
    | some table => routes := routes ++ [(l.nativeHandle, table)]
    | none => pure ()
  let mut refusal : Option IO.Error := none
  for (loopCtx, table) in routes do
    match ← withdrawCancelledOn loopCtx table c with
    | some e => if refusal.isNone then refusal := some e
    | none => pure ()
  return refusal

/-- **The resolution counts, in one reading.** `parked` is the Lean registrations across the default context and
every live carrier loop; `native` is the requests those live loops hold; `started` is the monotone count of
`uv_getaddrinfo` invocations, so a per-run delta proves whether any lookup began, and it includes the counters of
loops released earlier; `late` counts callbacks after a cancellation was requested, the one authoritative late
reading, likewise across released loops; the telemetry fields count the withdrawal's own steps. -/
structure ResolveStats where
  parked                : Nat
  native                : Nat
  started               : Nat
  late                  : Nat
  withdrawn             : Nat
  queuedRemoved         : Nat
  cancelRequested       : Nat
  noOutstanding         : Nat
  cancelRefused         : Nat
  /-- The parked count sampled at the last cancellation's outer-handle resolution point. -/
  parkedAtOuterResolve  : Nat
deriving Repr

/-- Read the resolution counts. The native counters are the default context's plus each live carrier loop's,
with loops released earlier folded in for the two monotone readings; the registry lock is held while the live
handle view's counters and the retired totals are read, and a successful release receives its loop's final
counters from the native release itself — read after the teardown's close callbacks have run and before the
context's storage is released — then folds them under that same lock in the critical section that performs the
native release and removes the loop, so a loop is counted either as active or as retired and `started`/`late`
cannot step back across a release. The lock order is registry before retired totals. Diagnostics only: the
readings are taken under their own locks, not as one transaction with each other.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def resolveStats : IO ResolveStats := do
  let parked ← parkedResolves
  let (activeStarted, activeNative, activeLate, retiredStarted, retiredLate) ←
    carrierLoops.atomically do
      let mut s := 0
      let mut n := 0
      let mut la := 0
      for (_, l) in (← get).byHandle do
        s := s + (← liftM (npUvCtxResolveStarted l.nativeHandle)).toNat
        n := n + (← liftM (npUvCtxResolveLive l.nativeHandle)).toNat
        la := la + (← liftM (npUvCtxResolveLate l.nativeHandle)).toNat
      let (rs, rl) ← liftM (retiredResolve.atomically (m := IO) do pure (← get))
      return (s, n, la, rs, rl)
  let native := (← npUvResolveLive).toNat + activeNative
  let started := (← npUvResolveStarted).toNat + activeStarted + retiredStarted
  let late := (← npUvResolveLate).toNat + activeLate + retiredLate
  let t ← resolveTelemetry.atomically do pure (← get)
  return { parked := parked, native := native, started := started, late := late,
           withdrawn := t.withdrawn, queuedRemoved := t.queuedRemoved,
           cancelRequested := t.cancelRequested, noOutstanding := t.noOutstanding,
           cancelRefused := t.cancelRefused, parkedAtOuterResolve := t.outerResolveParked }

private def captureResolveResult {α : Type} (a : Task.EAsync ResolveFailure α) :
    Task.EAsync IO.Error (Except ResolveFailure α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- **Resolve with the established `IO.Error` surface.** The resolver's refusal and the local failure both become
a descriptive error; a caller that needs the distinction uses `resolveChecked`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def resolveHost (host : String) (port : UInt16) :
    Task.EAsync IO.Error (Array Std.Net.SocketAddress) := do
  match ← captureResolveResult (resolveChecked host port) with
  | .ok addrs => return addrs
  | .error (.failed m) => throw (.userError m)
  | .error (.local m) => throw (.userError m)

/-- **Fail a parked read on a connection**, for a teardown whose native close could not be submitted: the shim's
close callback is what would otherwise wake the read, and a refused close leaves it parked. The read is taken
from the parked table and resolved with a loud closed error; the reader that owned it then retires. Returns
`true` when a registration was taken, so a teardown can distinguish a rescued read from one that had already
ended.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def abortRead (c : Conn) : IO Bool := do
  let ci := c.toImpl
  let taken? ← ci.loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .read && p.conn == ci.id)
    set t'
    return found
  match taken? with
  | some p =>
      p.settle
        (.error (.userError "Io: the connection was closed while a read was parked"))
      return true
  | none => return false

/-- The address this listener is bound to — the one libuv reported at bind time, so an ephemeral port is the one
the OS chose rather than the zero that asked for it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def sockName (l : Listener) : IO Std.Net.SocketAddress := return (l.toImpl).addr

/-- How this listener obtained its port. Ordinary `Listener.bind` reports `.exclusive`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.routeOf (l : Listener) : IO ListenerRoute := return (l.toImpl).route

/-- **The carrier thread of the loop that currently owns this connection.** It names the accepting listener's
thread before a move (when that listener has one) and the target loop's carrier thread after `Io.rehome`; a
connection produced by `connect` has none until it is moved. The value is the connection's own loop id, not a
process-global driver reading.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Conn.acceptedLoopId? (c : Conn) : IO (Option Nat) := return (c.toImpl).acceptedLoop

/-- **The shim context this connection's slot actually lives in.** The connection contributes only its public
identity; the shim answers by locating that identity's live slot and naming the context that owns the slot. The
value therefore reflects where the connection was opened, not a context a caller stored beside it. `none` means
no live slot carries the identity, or that it lives in the unregistered default context.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Conn.nativeContext? (c : Conn) : IO (Option UInt64) := do
  let handle ← npUvConnContextOwner (c.toImpl).id
  return if handle == 0 then none else some handle

/-- **Whether this connection was constructed on a pinned owner route.** The construction-time marker only:
`true` for a connection a group listener accepted, for a pinned outbound connect and for the three stdio ends
of a pinned spawn, `false` for an ordinary/exclusive accepted connection and a plain `connect`. It does not
report whether a delivery route has been published; a caller that needs that observes `Conn.setDelivery`'s
one-shot refusal.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Conn.pinsOwner? (c : Conn) : IO Bool := return (c.toImpl).pinned

/-- **Deliver a continuation on the connection's owner.** The value is handed to `k` by the connection's
installed delivery route — the foreign verb, which enqueues on the owner's lane, sets its readiness and wakes
the owning loop unless the calling thread is provably that loop's own thread (compared against the
connection's recorded owner thread `acceptedLoop`) — so a completion that arrives on a timer thread or another
carrier resumes its step on the carrier that owns the connection. The continuation and its value are the whole
interface: no task item, context, queue or route is exposed.

The route is required. A connection with none is a caller's error, reported rather than served inline: running
the continuation where it arrived would put an owner-pinned step on a carrier that does not own it, which is
exactly the placement this wrapper exists to keep.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Conn.deliverOnOwner {α : Type} (c : Conn) (k : α → IO Unit) (v : α) : IO Unit := do
  let ci := c.toImpl
  match ← routeCellAcquire ci.route with
  | some d =>
      d.foreignPush (Task.Item.ofAction (k v))
      ci.wakeForeignOwnerLoop
  | none =>
      throw (.userError "Io.Conn.deliverOnOwner: the connection has no installed delivery route")

/-- **The loop this listener's accepts belong to.** A group listener is bound on a carrier's own loop, so this
is the owner every connection it accepts records; a caller that assigns work by carrier can compare it with
`Conn.acceptedLoopId?` instead of trusting the assignment implicitly.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.acceptedLoopId? (l : Listener) : IO (Option Nat) := return (l.toImpl).loopId

private def routeOfMode (mode : UInt32) : ListenerRoute :=
  if mode == 1 then .reuseport else .handoff

private def carrierLoopbackPort (addr : Std.Net.SocketAddress) : IO UInt16 :=
  match addr with
    | .v4 a => do
      unless a.addr.octets == #v[127, 0, 0, 1] do
        throw (IO.userError "Io: the shim binds 127.0.0.1 and no other address")
      pure a.port
    | .v6 _ =>
      throw (IO.userError "Io: the shim binds the IPv4 loopback address only")

private def listenerAddress (port : UInt16) : Std.Net.SocketAddress :=
  .v4 ⟨⟨#v[127, 0, 0, 1]⟩, port⟩

/-- **The explicit group-compatible single bind** used by the multi-carrier server. It must run on a carrier
loop; the address must be IPv4 loopback. The bind attempts an owned SO_REUSEPORT listener and, when the
platform or kernel refuses reuseport, binds one plain socket whose single acceptor dispatches each accepted
client to a registered sibling loop. That fallback hands over a duplicated POSIX descriptor, not a Windows
socket, and Windows is unsupported (`scidonia/leanin#60`). Ordinary `Listener.bind` is unchanged and never
takes this path.

The scoped consequence of the reuseport route: on platforms that support TCP reuseport, a socket or process
of the same user may join this port while the group is listening. Only this explicit route opts into that;
an ordinary `Listener.bind` remains exclusive.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def startGroupListener (addr : Std.Net.SocketAddress) (forceHandoff : Bool := false)
    (worker : Nat := 0) : IO Listener := do
  let port ← carrierLoopbackPort addr
  match ← currentCarrierLoop? with
  | none =>
      throw (.userError "Io.startGroupListener: a group listener must be bound on a carrier loop")
  | some l =>
      let bound ← npUvCtxStartGroup l.handle port.toUInt32 (if forceHandoff then 1 else 0)
      if bound == 0 then
        throw (IO.userError s!"Io.startGroupListener: could not bind 127.0.0.1:{port} on the carrier loop")
      let route := routeOfMode (← npUvCtxListenerMode l.handle)
      if route == .handoff then
        unless (← npUvCtxAddAcceptTarget l.handle l.handle) == 1 do
          throw (IO.userError "Io.startGroupListener: the fallback acceptor refused its own loop as a target")
      let table ← match ← l.tableRef.get with
        | some table => pure table
        | none => throw (IO.userError "Io.startGroupListener: the carrier loop is shutting down and has no table")
      let owner ← l.ownerTid?
      match owner with
      | none => throw (IO.userError "Io.startGroupListener: the carrier loop has no owner to drive the listener")
      | some tid =>
          table.atomically do
            let t ← get
            set { t with pinnedListener := true }
          listenerLoopRef.atomically do set (some (l.nativeHandle, tid) : Option (UInt64 × Nat))
          return Listener.ofImpl
            ⟨listenerAddress bound.toUInt16, table, l.nativeHandle, route, some tid, worker⟩

/-- **Join a sibling loop to a group listener.** On the reuseport route the sibling binds the same port for
itself with SO_REUSEPORT. On the fallback route it registers its context as a target of the acceptor and
returns a listener with no native handle, so its accepts park on its own table and resolve when the acceptor
dispatches a socket to it. Either way the returned listener belongs to the calling carrier's own loop, so its
connections and their submissions stay on that loop. Must run on the target carrier's owner thread.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Listener.joinGroup (source : Listener) (worker : Nat := 0) : IO Listener := do
  let src := source.toImpl
  let port ← match src.addr with
    | .v4 a => pure a.port
    | .v6 _ => throw (IO.userError "Io.Listener.joinGroup: only the IPv4 loopback listener can be joined")
  match ← currentCarrierLoop? with
  | none =>
      throw (.userError "Io.Listener.joinGroup: a group listener must be bound on a carrier loop")
  | some l =>
      let route ← match src.route with
        | .reuseport =>
            let joined ← npUvCtxStartGroup l.handle port.toUInt32 0
            if joined == 0 then
              throw (IO.userError
                s!"Io.Listener.joinGroup: could not bind 127.0.0.1:{port} with SO_REUSEPORT on the carrier loop")
            pure (routeOfMode (← npUvCtxListenerMode l.handle))
        | .handoff =>
            unless (← npUvCtxAddAcceptTarget src.ctx l.handle) == 1 do
              throw (IO.userError
                "Io.Listener.joinGroup: the fallback acceptor refused this loop as an accept target")
            pure .handoff
        | .exclusive =>
            throw (IO.userError
              "Io.Listener.joinGroup: an exclusive listener cannot be joined; only a group listener can")
      if src.route == .reuseport && route != .reuseport then
        let _ ← npUvCtxStopListener l.handle
        throw (IO.userError "Io.Listener.joinGroup: the loop could not bind the group port with SO_REUSEPORT")
      let table ← match ← l.tableRef.get with
        | some table => pure table
        | none => throw (IO.userError "Io.Listener.joinGroup: the carrier loop is shutting down and has no table")
      let owner ← l.ownerTid?
      match owner with
      | none => throw (IO.userError "Io.Listener.joinGroup: the carrier loop has no owner to drive the listener")
      | some tid =>
          table.atomically do
            let t ← get
            set { t with pinnedListener := true }
          return Listener.ofImpl
            ⟨listenerAddress port, table, l.nativeHandle, route, some tid, worker⟩

/-- **Arm the fallback acceptor.** Called on the acceptor's owner after every target registered; the
listening callback is installed only then, so no accepted client can arrive before the dispatch set is
complete. The reuseport route installs its own callback during the bind and never calls this.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Listener.armAccept (l : Listener) : IO Unit := do
  let li := l.toImpl
  unless (← npUvCtxArmAccept li.ctx) == 1 do
    throw (IO.userError "Io.Listener.armAccept: the group listener could not start its acceptor")

/-- **Queue this loop's listener close.** The loop's owner applies it, so a caller on another carrier does not
touch a native handle it does not own. A fallback target holds no listening handle and a reuseport sibling owns
its own socket, so this retires only the caller's accept side.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.close (l : Listener) : IO Unit := do
  let li := l.toImpl
  -- Stop the accept side first so a descriptor already queued for a fallback target is rejected rather than
  -- adopted into a connection the group is retiring.
  let _ ← npUvCtxStopAccepts li.ctx
  -- A raw registration is loop work even with no accept parked, so the owner keeps driving until it has
  -- applied the queued close. The registration is released with the context at teardown; there is no
  -- completion to deliver.
  let ticket ← requireTicket "Io.Listener.close"
  let _ ← npRawCtxRegisterT li.ctx 0 (opIdx .accept) ticket (fun _ => pure ())
  -- Close retires the accept side's registration like the abort path — the oldest parked accept is
  -- resolved with the terminal stop refusal through the route it registered, and the table's accept
  -- side is marked stopped so a later claim refuses instead of parking on a loop this close is
  -- retiring. Both happen in one atomic step, before the queued stop is applied, so an accept
  -- claimed in between sees the refusal rather than parking behind a stop the owner is about to apply.
  let taken? ← li.loop.atomically do
    let t : Table ← get
    let (found, t') := t.takeWhere (fun p => p.op == .accept)
    set { t' with acceptStopped := true }
    return found
  -- A displaced registry has no owner that will drive the parked accept, so its refusal is the
  -- canonical loop-gone error rather than the deliberate-stop message; the same rule the abort path
  -- applies.
  let registryGone := !(← carrierLoopCurrentForOwner li.ctx)
  match taken? with
  | some p =>
      deliverResult p.push p.deferred p.route p.cell
        (.error (if registryGone then listenerLoopGoneError
                 else .userError "Io: the listener's accept loop was stopped"))
  | none => pure ()
  unless (← npUvCtxStopListener li.ctx) == 1 do
    throw (.userError "Io.Listener.close: the listener's loop is gone or the close could not be queued")

/-- **The owner worker this listener was bound for**, when the group wrapper named one. The accept loop's
sibling abort compares this with the aborting carrier, so a delivery to another worker's lane takes the
foreign verb. -/
def Listener.ownerWorker (l : Listener) : Nat := (l.toImpl).ownerWorker

/-- Stop this listener's accept side and fail its parked accept, delivering through `push?` when given and
through the route the accept registered otherwise. A stopped accept is terminal for the accepting loop; the
registered route is the owner's, so a caller off the owning carrier must pass the foreign verb — except
the group-teardown cleanup, which delivers through the owner's route from the leaving carrier's thread
and relies on the tombstone's refused-by-drop to absorb a push onto an already-destroyed cell. Native status
`0` is a completed stop only for a released nonzero carrier-loop context; a live or registered context's
refusal, and the default context's, still throws. -/
private def Listener.abortAcceptUsing (l : Listener)
    (push? : Option (Task.Item → BaseIO Unit)) : IO Unit := do
  let li := l.toImpl
  -- The native stop reports `1` when the accept side was stopped and `0` when the context refused it. A
  -- live or registered context's refusal is an operational failure of this abort, not a completed stop: it
  -- is reported after the parked accept is resolved, so the loop still ends while the caller learns the
  -- stop was not issued. A released nonzero carrier-loop context has no accept side left to stop, so
  -- status `0` there is a completed stop. The status call comes first: `releaseCarrierLoop` holds the
  -- registry lock across the native free, so the handle-view read after the status linearizes with an
  -- in-progress release — a completed release leaves no entry, while a refused release keeps it.
  let status ← npUvCtxStopAccepts li.ctx
  let taken? ← li.loop.atomically do
    let t : Table ← get
    let (found, t') := t.takeWhere (fun p => p.op == .accept)
    set { t' with acceptStopped := true }
    return found
  -- A displaced registry has no owner that will drive the parked accept, so its refusal is the canonical
  -- loop-gone error rather than the deliberate-stop message; the same rule RH15/RH16 pin for the foreign form.
  let registryGone := !(← carrierLoopCurrentForOwner li.ctx)
  -- The handle view, not the thread view: a displaced-but-live loop still has an entry in `byHandle`, so a
  -- genuine refusal there still throws, while only a released nonzero carrier-loop context is forgiven.
  let loopReleased := li.ctx != 0 && (← carrierLoopForCtx? li.ctx).isNone
  match taken? with
  | some p =>
      let push : Task.Item → BaseIO Unit := match push? with
        | none => p.push
        | some foreignPush => fun it => do
            foreignPush it
            if li.route != .exclusive && li.ctx != 0 then npUvCtxWheelWake li.ctx
      deliverResult push p.deferred p.route p.cell
        (.error (if registryGone then listenerLoopGoneError
                 else .userError "Io: the listener's accept loop was stopped"))
  | none => pure ()
  unless status == 1 || (status == 0 && loopReleased) do
    throw (.userError
      s!"Io.Listener.abortAccept: the listener's accept side was not stopped (native status {status.toNat})")

/-- **Stop accepting from this listener without retiring its loop**, for a caller that *is* the owning
carrier. It marks the table's accept side stopped and fails the accept parked there through the route that
accept registered, which is the owner's pinned verb. Connections already accepted keep using the same table,
and reads, writes and closes on them are unaffected.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Listener.abortAccept (l : Listener) : IO Unit := Listener.abortAcceptUsing l none

/-- **Stop accepting from this listener on behalf of another carrier.** The parked accept is resolved through
`foreignPush` — the accepting worker's lane, readiness bit and broadcast — because the registered route is the
owner's lane-only verb and this delivery comes from somewhere else; the delivery also wakes the listener's own
loop so the owner cannot be left parked in its native poll.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Listener.abortAcceptForeign (l : Listener) (foreignPush : Task.Item → BaseIO Unit) : IO Unit :=
  Listener.abortAcceptUsing l (some foreignPush)

/-- **Whether this listener's accept side was deliberately stopped.** A failed accept is a normal end of the
group only when this is `true`; otherwise it is an operational failure that the group must report.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.acceptWasStopped (l : Listener) : IO Bool :=
  (l.toImpl).loop.atomically do return (← get).acceptStopped

/-- **Accept, awaited as one of ours.** A connection libuv has already accepted but that no accept has claimed
is returned in this step; otherwise the operation parks on a cell the loop thread resolves when a connection
arrives. An accept that the loop can no longer complete is a failure rather than a wait.

The completion takes the registering step's shared route, so an accept loop is free to run the continuation on
any carrier; a group route that needs the continuation on the accepting loop's owner uses `acceptRaw` with that
owner's pinned lane as its `push` instead.

A direct call on a group listener does not install the connection's delivery route: none of `accept`, `acceptRaw`
or `tryAccept` does. Owner placement for the accepted body is supported only through the group wrapper
`Runtime.serveGroupCarriers`, which installs the accepting worker and both pinned verbs with `Conn.setDelivery`
before the body's first step. Serving a group listener directly through these APIs is unsupported when the body's
continuations must stay on that loop's owner; an ordinary `.exclusive` listener keeps the shared route.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def accept (l : Listener) : Task.EAsync IO.Error Conn :=
  ⟨fun k ctx => do
    let li := l.toImpl
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    -- A foreign-loop accept is claimed by the owning carrier itself (drained at the top of its drive), so
    -- the parked registration and the owner's drive obligation are one ordered step. Same-owner and default
    -- context calls keep the direct claim below.
    let current ← currentCarrierLoop?
    let foreign := li.ctx != 0 &&
      (match current with
        | some c => c.handle != li.ctx
        | none => true)
    let registered : Except IO.Error (Option UInt32) ←
      if foreign then
        -- A nonzero listener context whose loop is no longer registered has no owner to drive the claim:
        -- refuse instead of direct-claiming work that only an abort could settle.
        match ← carrierLoopForCtx? li.ctx with
        | some owner =>
            let reg : AcceptReg := ⟨l, cell, ctx.resumeShared⟩
            let queued ← owner.acceptQueue.atomically do
              match ← get with
              | some qs =>
                  set (some (reg :: qs))
                  LeanIn.Runtime.AtomicUInt64.storeRelease owner.acceptPending 1
                  pure true
              | none => pure false
            if queued then
              wakeCarrierLoop owner
              pure (.ok none)
            else
              pure (.error (.userError "Io: the libuv loop was stopped before the accept registered"))
        | none =>
            pure (.error (.userError "Io: the listener's carrier loop is no longer registered"))
      else
        claim l cell ctx.resumeShared
    match registered with
    | .error e      => k (.error e) ctx
    | .ok (some id) => do
        let c ← connOf id li.loop li.ctx li.loopId li.route.pinsOwner
        k (.ok c) ctx
    | .ok none =>
      (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
        (fun r ctx' => do
          let out ← match r with
            | .ok (.accepted id) => do
                let c ← connOf id li.loop li.ctx li.loopId li.route.pinsOwner
                pure (.ok c)
            | .ok _               => pure (.error (.userError "Io.accept: the loop delivered a mismatched completion"))
            | .error e            => pure (.error e)
          k out ctx') ctx⟩

/-- **Accept, raw**: the callback form of `accept`, for compiled machines. An already-arrived connection is
handed over in this step; otherwise the accept parks and the loop delivers the resume through `push` — the
app's inject — when a connection arrives. A resume therefore runs as an executor item on a carrier, never on
the loop thread.

For a group listener the caller passes its owner's lane-only pinned verb, which this call wraps so the
listener's own loop is also woken after the enqueue. A delivery from another thread does not go through this
registration: a sibling acceptor's abort resolves the parked accept through `Listener.abortAcceptForeign` with
the foreign verb, so it both marks the target lane ready and broadcasts. An ordinary listener keeps its push
untouched.

Passing the owner's pinned verb here routes this accept's own continuation only; it does not install the
accepted connection's delivery route. Owner placement for the connection and its body is supported only through
`Runtime.serveGroupCarriers`, whose wrapper installs that route with `Conn.setDelivery` before the body's first
step, so a direct call on a group listener is unsupported when the body's continuations must stay on the
accepting loop's owner. An ordinary `.exclusive` listener keeps the shared route.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def acceptRaw (l : Listener) (push : Task.Item → BaseIO Unit)
    (resume : Except IO.Error Conn → IO Unit) : IO Unit := do
  let li := l.toImpl
  let push' : Task.Item → BaseIO Unit := fun it => do
    push it
    if li.route != .exclusive && li.ctx != 0 then npUvCtxWheelWake li.ctx
  let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
  -- Foreign-loop accepts are claimed on the owning carrier (queue drained in its drive); the completion
  -- cell is resolved on that owner and delivered through `push'`, so the resume still runs as an executor
  -- item on a carrier and not on the loop thread. Same-owner/default calls claim directly.
  let current ← currentCarrierLoop?
  let foreign := li.ctx != 0 &&
    (match current with
      | some c => c.handle != li.ctx
      | none => true)
  let registered : Except IO.Error (Option UInt32) ←
    if foreign then
      -- Same admission decision as `accept`: a nonzero listener context with no registered owner refuses
      -- here rather than parking a callback no owner will settle.
      match ← carrierLoopForCtx? li.ctx with
      | some owner =>
          let reg : AcceptReg := ⟨l, cell, push'⟩
          let queued ← owner.acceptQueue.atomically do
            match ← get with
            | some qs =>
                set (some (reg :: qs))
                LeanIn.Runtime.AtomicUInt64.storeRelease owner.acceptPending 1
                pure true
            | none => pure false
          if queued then
            wakeCarrierLoop owner
            pure (.ok none)
          else
            pure (.error (.userError "Io: the libuv loop was stopped before the accept registered"))
      | none =>
          pure (.error (.userError "Io: the listener's carrier loop is no longer registered"))
    else
      claim l cell push'
  match registered with
  | .error e       => resume (.error e)
  | .ok (some id) => do
      let c ← connOf id li.loop li.ctx li.loopId li.route.pinsOwner
      resume (.ok c)
  | .ok none =>
    let ctx := Task.Ctx.unbound (← Task.Cancel.new) push'
    Task.Join.onReady cell ctx (fun r _ => do
      let out ← match r with
        | .ok (.accepted id) => do
            let c ← connOf id li.loop li.ctx li.loopId li.route.pinsOwner
            pure (.ok c)
        | .ok _               => pure (.error (.userError "Io.acceptRaw: the loop delivered a mismatched completion"))
        | .error e            => pure (.error e)
      resume out)

/-- **Accept without waiting**: a connection the loop has already accepted and no accept has claimed, or `none`.
This is the non-blocking attempt `Runtime.serveUntilStopped` polls with, so its cost is the table's lock and not
a scheduling round; a connection still in the kernel's backlog is `none` until the loop reports it, which is the
same interval the polling driver already lives with.

The connection this returns carries whatever delivery route its accept left on it; this call installs none.
Owner placement for the body is supported only through `Runtime.serveGroupCarriers`, whose wrapper installs that
route with `Conn.setDelivery` before the body's first step, so polling a group listener with `tryAccept`
directly is unsupported when the body's continuations must stay on the accepting loop's owner. An ordinary
`.exclusive` listener keeps the shared route.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def tryAccept (l : Listener) : IO (Option Conn) := do
  let li := l.toImpl
  let id? ← li.loop.atomically do
    let t ← get
    match t.arrived with
    | id :: rest => do
        set { t with arrived := rest }
        return (some id)
    | []          => return none
  match id? with
  | some id => pure (some (← connOf id li.loop li.ctx li.loopId li.route.pinsOwner))
  | none    => pure none

/-- A one-shot gate used by the move's cancellation cleanup: the cleanup must not ask the source for the
rollback/commit answer until the native submission exists (or is known refused), and registration necessarily
precedes that submission. Instead of waiting, the registration hands the gate one continuation; the submitting
step's `finally` signals the gate, which drains it. A registration that arrives after the signal runs its
continuation immediately, because the gate stays singularly signalled. -/
private structure SubmitGateState where
  signaled : Bool := false
  continuation? : Option (IO Unit) := none

private structure SubmitGate where
  state : Std.Mutex SubmitGateState

private def SubmitGate.new : IO SubmitGate := do
  return { state := ← Std.Mutex.new {} }

/-- Hand the gate its one continuation: store it under the lock, or run it immediately when the submission has
already signalled. The continuation is always run outside the lock. -/
private def SubmitGate.onSignal (g : SubmitGate) (continuation : IO Unit) : IO Unit := do
  let runNow ← g.state.atomically do
    let s ← get
    if s.signaled then
      return true
    else
      set { s with continuation? := some continuation }
      return false
  if runNow then
    try continuation catch _ => pure ()

/-- Signal the gate once: publish the signal and take the stored continuation, then drain it outside the lock. A
second signal finds nothing to drain. A continuation that throws has already accounted its slot exactly once
through the completion it carries, so the drain does not replace the submitting step's outcome with it. -/
private def SubmitGate.signal (g : SubmitGate) : IO Unit := do
  let continuation? ← g.state.atomically do
    let s ← get
    if s.signaled then
      return (none : Option (IO Unit))
    else
      set { s with signaled := true, continuation? := none }
      return s.continuation?
  match continuation? with
  | some continuation => (try continuation catch _ => pure ())
  | none              => pure ()

/-- Settle one parked rehome registration with `e`, removing it from the table. A registration the refusing
event already took is not found; an entry whose waiter has been cancelled is still removed here so the move
leaves no parked work behind. -/
private def settleRehome (loop : TableRef) (ticket : UInt64) (e : IO.Error) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => isRehome p && p.ticket == ticket)
    set t'
    return found
  match taken? with
  | some p => p.settle (.error e)
  | none => pure ()

/-- Account the cancellation cleanup a move registered before it parks, then deliver `outcome`. On the ordinary
path the cleanup is claimed and awaited, so a refused move's source release (and the adopted target's rollback)
has happened before the caller sees the refusal. After a cancellation claimed the slot, `beginOrdinaryCleanup`
answers `none`: the cancellation's own dispatch runs the same body, so nothing is run twice and the caller's
outcome is reported as is. -/
private def accountRehomeCleanup {α : Type} (cleanupId : Nat) (outcome : Except IO.Error α)
    (ctx : Task.Ctx) (k : Except IO.Error α → Task.Ctx → IO Unit) : IO Unit := do
  match ← Task.Cancel.beginOrdinaryCleanup ctx.cancel cleanupId ctx.resume with
  | none => k outcome ctx
  | some h =>
      (Task.Async.await h).step
        (fun cl ctx' => k (match cl with
          | .ok () => outcome
          | .error e => .error e) ctx') ctx

/-- **Move a fresh connection to `target`.** This is the internal implementation entry that
`Runtime.Net.Conn.rehome` delegates to, not the supported downstream entry: `Conn.rehome` is the sole supported
public route for moving a connection, and reaching the move through this operation directly is not a supported
consumer route. `Io.rehome` itself carries no consumer-facing support or downstream-stability promise. The supported
inputs are those of public `Conn.rehome`: a `Conn` a listener accepted and a fresh pinned outbound `Conn` from
`Io.connectPinnedChecked`, either before it has performed a read or write. The
connection's descriptor is duplicated on the loop that owns it and adopted by the target's loop, which then
owns and services the socket; the returned `Conn` names the target. The source handle is closed as part of a
successful move, so the old `Conn` cannot keep performing I/O as a second live connection. The move is refused
(as the step's `IO.Error`) when the connection has already performed a read or write, when either loop is
stopped or gone, when the target refuses the descriptor (its accept side stopped, its slot table full, its
submission queue full, or `uv_tcp_open` failed), and when the descriptor cannot be duplicated.

Nothing is reported until the target's own loop has applied the adoption: the step parks a registration on the
source loop (for a refusal before the target is asked) and on the target loop (for the adoption acknowledgement)
before it submits, then wakes both owners. The wake reaches an owner parked in its executor's condition variable
as well as one in the loop's own poll, so an idle-but-live loop applies the transfer instead of sleeping through
it.

A default-context source may have lost its pump: the move records itself as pending work, submits, and only then
serializes with the pump's exit recheck through `ensurePump` and wakes the loop. A pump that exited normally is
started again. A pump that fails settles the move through the default loop's settlement barrier and drops its
entry, so a later `ensurePump` starts a fresh pump. A parked move observes the typed pump-failure error and runs
its cleanup rollback before commit; a move whose source commit was already admitted is left unsettled and still
completes on its healthy target.

Cancellation is a rollback exactly once, and only before the source commit is admitted. The move registers a
cleanup after its native submission; that cleanup asks the shim which side won the serialization. Before commit
admission it clears the in-flight mark and the reserved commit slot, and settles every registration, so the
original connection is usable again and a queued-but-unapplied move duplicates nothing. After commit admission
the move is irreversible: the cleanup leaves the mark, the registrations and the adopted target alone, the
source-finish closes the old descriptor, and completion delivers the moved connection.

The outcome is carried by a process-wide durable record keyed by the move's own source and finish tickets,
never by the reusable connection slot. It therefore survives the source handle's close, a later accept reusing
the freed slot, and the source context's teardown: a cancellation or teardown that arrives after the target
admitted the commit still observes the committed move and cannot settle its pending result as a refusal. The
record is retired at the move's terminal handoff, and `abortAll`'s query does not retire it. The fixed table
admits at most `MAX_MOVE_RECS` concurrent in-flight moves; an exhausted table refuses the move with a typed
`userError` before anything is reserved or queued, rather than reporting a pre-commit cancellation.

The target's delivery reservation is taken atomically with its admission acknowledgement, before that `.ok` can
reach this step. A stop that begins after the adoption therefore keeps the target's owner driving until the
delivery releases the reservation, and only then proceeds to its native free. A stop that already owned the
delivery gate when the adoption was dispatched publishes the typed teardown refusal instead of `.ok` and does
not wait for that free, whose `close_all` owns the adopted handle. In the free-owned path the step waits for the
free's recorded outcome: a successful free is the teardown's own close-before-refusal, reported as the same
typed refusal, while a refused or failed free is reported as that teardown error instead of the refusal so the
failure is never masked. A stopped target never yields a `Conn` naming a loop that no longer exists.

A close and a move are serialised by the source loop's submission lock. A close admitted first makes the move
refuse with the close-specific error and the descriptor is never duplicated or adopted. A move admitted first
makes a close of the original connection an ordinary `IO.Error` (the close is not queued, so it cannot retire the
source behind the move); the moved connection is unaffected, and the original handle is consumed by the move.

The moved connection keeps the source connection's delivery route and pinned-owner marker, while its loop and
accepted-loop owner id name the target, so a pinned completion still resumes on the owner that registered the
route. The route is empty only when the source connection's route was empty.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def rehome (c : Conn) (target : CarrierLoop) : Task.EAsync IO.Error Conn :=
  ⟨fun k ctx => do
    let ci := c.toImpl
    let taskCancel := ctx.cancel
    -- The commit reservation is not released by this step. `k` hands the outcome to the continuation, and a
    -- continuation may return after parking, so releasing here would clear the reservation before the task's cell
    -- is published; a later completion would then find no reservation, take the ordinary path, and lose without
    -- writing a cell. Only `Task.settleCompleted` clears it, after `Join.resolveFirst?` has written the cell —
    -- immediately when no counted cleanup slot remains, or from the deferred publisher the last slot's accounting
    -- drains. A spawned task settles in `k` itself; a composed caller settles when its own computation finishes,
    -- and the reservation survives until then.
    -- A secondary terminal failure is reported as its own diagnostic and never replaces the failure already
    -- being propagated: the primary error keeps its identity, and the secondary failure is not silent.
    let reportSecondaryFailure (failure : IO.Error) : IO Unit :=
      -- Best-effort: a failing stderr must never escape and replace the captured continuation error. The
      -- original error is always rethrown unchanged at every call site.
      try
        IO.eprintln s!"Io.rehome: terminal completion action failed: {failure}"
      catch _error => pure ()
    -- The durable move record is keyed by the source-side ticket, which this step only mints after the early
    -- refusals. `none` therefore makes the terminal release below a no-op for a move that was never admitted.
    let sourceTicketRef ← IO.mkRef (none : Option UInt64)
    -- A commit point can take over a cancellation's terminal `after` action and a deferred completed-cell
    -- publisher; `reserveCompleted` runs both and returns their failures rather than throwing. They are
    -- recorded here and reported, or raised only when the continuation itself did not fail.
    let afterFailures ← Std.Mutex.new ([] : List IO.Error)
    let recordCaptured (afterFailure deferredFailure : Option IO.Error) : IO Unit := do
      -- Report at capture. A second `reserveCompleted` can return before this append while its delivery
      -- reaches `finalK`, so retaining the values alone would let a late append be lost; logging here makes
      -- that impossible. The values are retained for the no-primary surfacing policy.
      match afterFailure with
      | some e => reportSecondaryFailure e
      | none => pure ()
      match deferredFailure with
      | some e => reportSecondaryFailure e
      | none => pure ()
      afterFailures.atomically do
        modify fun xs =>
          xs ++ (match afterFailure with | some e => [e] | none => [])
             ++ (match deferredFailure with | some e => [e] | none => [])
    -- One atomic take for the surfacing policy; the entries were already logged at capture, so a consumer
    -- must not report them again.
    let takeCaptured : IO (List IO.Error) := afterFailures.atomically do
      let xs : List IO.Error ← get
      set ([] : List IO.Error)
      pure xs
    -- Whether this move holds the target's delivery reservation. The target takes it atomically with its
    -- `.ok` decision, before this step can resume, so an `.ok` result always carries one; a target that had
    -- already begun stopping delivered the typed teardown refusal instead, and this stays false.
    let deliveryReservedRef ← IO.mkRef false
    let releaseDeliveryReservation : IO Unit := do
      if ← deliveryReservedRef.get then
        deliveryReservedRef.set false
        target.releaseRehomeDelivery
    -- The continuation runs first, with the completion reservation, the move's durable record and the target's
    -- delivery reservation still held: the resumed continuation may hand the moved connection to its owner, and
    -- none of them may be released before it has run. The move's record and the target's delivery reservation
    -- are then released exactly once and independently, so a throwing first release does not skip the other; the
    -- completion reservation is not released here, because `k` returning is not publication. The continuation's
    -- own error keeps its identity; a release failure or a captured terminal-action failure that is not the
    -- raised error is reported through the private diagnostic.
    let finalK (v : Except IO.Error Conn) (ctx' : Task.Ctx) : IO Unit := do
      let delivery? ←
        try
          k v ctx'
          pure (none : Option IO.Error)
        catch e => pure (some e)
      let retireRecord? ←
        try
          match ← sourceTicketRef.get with
          | some st => let _ ← npUvCtxRehomeRelease ci.ctx st 1
                       pure (none : Option IO.Error)
          | none    => pure none
        catch e => pure (some e)
      let deliveryRelease? ←
        try
          releaseDeliveryReservation
          pure (none : Option IO.Error)
        catch e => pure (some e)
      let captured ← takeCaptured
      let reportReleases : IO Unit := do
        match retireRecord? with | some r => reportSecondaryFailure r | none => pure ()
        match deliveryRelease? with | some r => reportSecondaryFailure r | none => pure ()
      let reportIfSome : Option IO.Error -> IO Unit
        | some e => reportSecondaryFailure e
        | none => pure ()
      match delivery? with
      | some e =>
          -- The continuation's error is primary; every release failure is secondary. Captured failures were
          -- already reported at capture, so they are not reported again.
          reportReleases
          throw e
      | none =>
          -- Captured failures were already reported at capture. A move-record or delivery-release failure is the
          -- raised error when one exists (the other is secondary); otherwise the first captured failure is
          -- surfaced when it exists, and nothing else is raised.
          match retireRecord?, deliveryRelease? with
          | some r, b =>
              reportIfSome b
              throw r
          | none, some r =>
              throw r
          | none, none =>
              match captured with
              | first :: _ => throw first
              | [] => pure ()
    -- A reservation taken just before the step parks must survive the parking `await`: `Async.step` returns
    -- after registering its continuation when the cell is pending, so only a synchronous throw is guarded here.
    -- The finish continuation below runs under its own guard, and `finalK` releases after delivery or refusal.
    -- A release failure on this path is reported separately and the synchronous throw is rethrown unchanged.
    -- A throw skips `finalK`, so this guard releases the move's durable record and the target's delivery
    -- reservation exactly once as well. It does not release the completion reservation: a throw may be caught by
    -- the caller's own continuation, which is not publication, so only the task's `Task.settleCompleted` clears
    -- it, after the cell is written.
    let guardedDelivery (act : IO Unit) : IO Unit := do
      try
        act
      catch e => do
        let retire? ←
          try
            match ← sourceTicketRef.get with
            | some st => let _ ← npUvCtxRehomeRelease ci.ctx st 1
                         pure (none : Option IO.Error)
            | none    => pure none
          catch r => pure (some r)
        let deliveryRelease? ←
          try releaseDeliveryReservation; pure (none : Option IO.Error)
          catch r => pure (some r)
        match retire? with
        | some r => reportSecondaryFailure r
        | none   => pure ()
        match deliveryRelease? with
        | some r => reportSecondaryFailure r
        | none   => pure ()
        -- Captured failures were already reported at capture; the guard only preserves and rethrows its own
        -- primary error, so it reports no captured entry a second time.
        throw e
    match ← checkConnOwner ci ctx "Io.rehome" with
    | some e =>
        finalK (.error e) ctx
        return
    | none => pure ()
    if ci.ctx == target.handle then
      finalK (.error (.userError "Io.rehome: the connection already belongs to the target loop")) ctx
      return
    -- An unbound or unregistered target has no owner that will apply the adoption, so refuse from the
    -- step's own check rather than registering work no thread will drive and waiting for it.
    if (← target.ownerTid?).isNone || (← carrierLoopForCtx? target.handle).isNone then
      finalK (.error (.userError "Io.rehome: the target carrier loop has no bound owner")) ctx
      return
    if ci.ctx != 0 && (← carrierLoopForCtx? ci.ctx).isNone then
      finalK (.error loopGoneError) ctx
      return
    let sourceLoop? ← carrierLoopForCtx? ci.ctx
    let isDefault := ci.ctx == 0
    match ← target.tableRef.get with
    | none =>
        finalK (.error loopGoneError) ctx
    | some ttable =>
      let tickets ←
        match ← freshTicket, ← freshTicket, ← freshTicket with
        | some source, some targetTicket, some finishTicket =>
            pure (some (source, targetTicket, finishTicket))
        | _, _, _ => pure none
      match tickets with
      | none =>
          finalK (.error (.userError "Io.rehome: the registration-ticket space is exhausted")) ctx
      | some (sourceTicket, targetTicket, finishTicket) =>
        sourceTicketRef.set (some sourceTicket)
        let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
        let finishCell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
        match ← register ci.loop ci.id .rehome sourceTicket cell ctx.resumeShared with
        | .error e => finalK (.error e) ctx
        | .ok () =>
          -- The commit's acknowledgement is registered before the move is submitted: its parked entry keeps the
          -- source polling when the commit lands, and the source answers it only after the commit closed the old
          -- descriptor. Without it a source that parked before the commit was enqueued would sleep through the
          -- commit, leaving the original descriptor (and the peer's clean end of stream) open forever.
          match ← register ci.loop ci.id .rehomeFinish finishTicket finishCell ctx.resumeShared with
          | .error e =>
              withdrawRehome ci.loop sourceTicket
              finalK (.error e) ctx
          | .ok () =>
            match ← register ttable 0 .rehome targetTicket cell ctx.resumeShared with
            | .error e =>
                withdrawRehome ci.loop sourceTicket
                withdrawRehome ci.loop finishTicket
                finalK (.error e) ctx
            | .ok () =>
              -- Wake both owners after their registrations and before the submission: each parked entry keeps a
              -- loop that is inside `driveOnce` polling, and the owner wake reaches an owner parked in its
              -- executor's condition variable, which a native wake alone does not. This is what makes an
              -- idle-but-live loop apply the transfer instead of sleeping through it.
              (match sourceLoop? with
                | some sourceLoop => wakeCarrierLoop sourceLoop
                | none => pure ())
              wakeCarrierLoop target
              -- A default-context source's pump may have exited normally. Its exit recheck does not see the
              -- native submission queue, so the move must be pending work there before `ensurePump` serializes
              -- with it. The finish cell's settlement retires the marker on every terminal path.
              if isDefault then
                noteDefaultMove 1
                let observerCancel ← Task.Cancel.new
                Task.Join.onReady finishCell { ctx with cancel := observerCancel }
                  (fun _ _ => noteDefaultMove (-1))
              let gate ← SubmitGate.new
              -- The cleanup is the gate's continuation, not a waiter: registration must return without waiting
              -- for the native submission (a cancellation that already claimed the slot dispatches the cleanup
              -- during registration, before this step submits), and the submit's `finally` below drains it once
              -- the submission exists. The wrapper accounts the slot exactly once even when the drained work
              -- throws, so a counted cleanup can never be left open.
              let cleanupIdRef ← IO.mkRef (none : Option Nat)
              let cleanup : (Except IO.Error Unit → IO Unit) → IO Unit := fun complete =>
                SubmitGate.onSignal gate do
                  try
                    -- Query only: a committed record must stay until the delivery that owns the result, because
                    -- a source teardown arriving meanwhile would otherwise see the move as absent and settle a
                    -- pending result as a refusal.
                    let released ← npUvCtxRehomeRelease ci.ctx sourceTicket 0
                    if released == 2 then
                      -- The commit is admitted: the move is irreversible. Reserve completion and retire this
                      -- move's own cleanup slot so a cancellation that is already in progress cannot write its
                      -- value into the task cell, and do not clear the in-flight mark, settle the finish
                      -- registration, or touch the adopted target connection. A throw here still releases the
                      -- reservation.
                      guardedDelivery do
                        let (_, afterFailure, deferredFailure) ←
                          Task.Cancel.reserveCompleted taskCancel (← cleanupIdRef.get)
                        recordCaptured afterFailure deferredFailure
                        complete (.ok ())
                    else
                      -- No commit was admitted: this is the move's last record query, and the rollback has
                      -- already cleared the in-flight mark and the reserved commit slot. Retire the pending
                      -- record now.
                      let _ ← npUvCtxRehomeRelease ci.ctx sourceTicket 1
                      let cancelled : IO.Error :=
                        .userError "Io.rehome: the move was cancelled before the source commit"
                      settleRehome ci.loop sourceTicket cancelled
                      settleRehome ci.loop finishTicket cancelled
                      settleRehome ttable targetTicket cancelled
                      complete (.ok ())
                  catch e =>
                    -- The slot is accounted exactly once even when the drained work throws before its own
                    -- completion: the guarded `complete` ignores this second call.
                    complete (.error e)
              -- Register the cleanup before the native submission: a cancellation that claims the token first
              -- would otherwise publish its value before any rollback/commit answer exists.
              match ← Task.Cancel.registerCleanup taskCancel cleanup with
              | none =>
                  -- The task settled before the cleanup could be registered: no native submission is made, and
                  -- every registration and the default-context marker are retired here. Settling the finish
                  -- cell also releases the marker observer so the default pump is not kept alive by a move that
                  -- never started.
                  let cancelled : IO.Error :=
                    .userError "Io.rehome: the move was cancelled before it started"
                  withdrawRehome ci.loop sourceTicket
                  withdrawRehome ci.loop finishTicket
                  withdrawRehome ttable targetTicket
                  let _ ← Task.Join.resolveFirst? finishCell ctx.resumeShared (.error cancelled)
                  finalK (.error cancelled) ctx
              | some cleanupId =>
                cleanupIdRef.set (some cleanupId)
                -- The `finally` signals the gate even when the submission throws, so the registered cleanup
                -- always runs once the native answer (or its absence) exists.
                let status ← try
                    npUvCtxRehome ci.ctx ci.id target.handle sourceTicket targetTicket finishTicket
                  finally
                    SubmitGate.signal gate
                if status == 2 then
                  -- The fixed move-record table is exhausted. The shim admitted nothing: no reservation, no
                  -- queued move and no in-flight mark exist, so this is not a pre-commit cancellation. Report
                  -- the distinct typed failure instead of letting a cancellation claim the move.
                  accountRehomeCleanup cleanupId
                    (.error (.userError
                      "Io.rehome: the move-record table is exhausted (MAX_MOVE_RECS concurrent in-flight moves); the move was not admitted")) ctx finalK
                  return
                if status != 1 then
                  accountRehomeCleanup cleanupId
                    (.error (.userError
                      "Io.rehome: the source loop refused the rehome submission (it stopped, its queue is full, or the connection is no longer live)")) ctx finalK
                  return
                if isDefault then
                  let pumpFailure ← try
                    ensurePump
                    pure (none : Option IO.Error)
                  catch e => pure (some e)
                  match pumpFailure with
                  | some e =>
                      accountRehomeCleanup cleanupId
                        (.error (.userError
                          s!"Io.rehome: the default loop's driver could not be restarted: {e}")) ctx finalK
                      return
                  | none => npUvCtxWheelWake 0
                -- Both waits use fresh tokens: once the native move is in flight, a cancellation must not stop
                -- the step that observes the adoption/commit and delivers the moved connection.
                let targetCancel ← Task.Cancel.new
                let targetCtx := { ctx with cancel := targetCancel }
                (Task.Async.await
                    (show Task.Task (Except IO.Error Result) from ⟨cell, targetCancel⟩)).step
                  (fun r ctx' => do
                    -- The settling side took its own entry; remove the side that will never settle, so a moved
                    -- connection leaves no parked work behind on either loop. The finish entry stays until the
                    -- source answers it (or the cleanup settles it).
                    withdrawRehome ci.loop sourceTicket
                    withdrawRehome ttable targetTicket
                    match r with
                    | .ok (.accepted id) =>
                        guardedDelivery do
                          -- The target took the delivery reservation atomically with this `.ok` decision,
                          -- before this continuation could run. Once held, the target's stop keeps it live
                          -- (and driven) until finalK releases it, so record it here and release exactly
                          -- that reservation; a target that had already begun stopping delivered the typed
                          -- teardown refusal instead and never reaches this branch.
                          deliveryReservedRef.set true
                          -- The target reported the adoption only after admitting the source commit, so the move
                          -- is irreversible now. Reserve completion before waiting for the source finish: a
                          -- cancellation already in progress must lose to the moved connection.
                          let (_, afterFailure, deferredFailure) ←
                            Task.Cancel.reserveCompleted taskCancel (← cleanupIdRef.get)
                          recordCaptured afterFailure deferredFailure
                          (match sourceLoop? with
                            | some sourceLoop => wakeCarrierLoop sourceLoop
                            | none => npUvCtxWheelWake 0)
                          let finishCancel ← Task.Cancel.new
                          (Task.Async.await
                              (show Task.Task (Except IO.Error Result)
                                from ⟨finishCell, finishCancel⟩)).step
                            (fun finish ctx'' => do
                              guardedDelivery do
                                withdrawRehome ci.loop finishTicket
                                let deliverOrRefuse (ctx''' : Task.Ctx) : IO Unit := do
                                  -- The target loop owns the adopted connection until this result is delivered.
                                  -- A registered target that has begun its shutdown is treated as gone: its free
                                  -- is about to close the adopted handle, so wait for that free's outcome
                                  -- instead of delivering onto it. A target already forgotten by the registry
                                  -- likewise waits. A live target keeps the commit-wins outcome whether the
                                  -- source acknowledgement arrived or the source went away while closing.
                                  -- The delivery's own reservation, not the registry alone, is the liveness
                                  -- marker: a reserved delivery keeps the target from draining its stop until
                                  -- finalK releases it, so a registered target is live for this handoff.
                                  let targetLive := (← carrierLoopForCtx? target.handle).isSome
                                    && (← deliveryReservedRef.get)
                                  if targetLive then
                                    let tid ← target.ownerTid?
                                    -- The moved connection keeps the source's published route and pinned marker
                                    -- while its loop and accepted-loop owner id become the target's: a pinned
                                    -- completion still resumes on the original owner lane.
                                    let moved ← connOfRehomed ci id ttable target.handle tid
                                    accountRehomeCleanup cleanupId (.ok moved)
                                      { ctx''' with cancel := taskCancel } finalK
                                  else
                                    -- The registry drops a loop before its native free, so absence alone does
                                    -- not prove the adopted handle is closed. Wait for that free's recorded
                                    -- outcome — `shutdownAndFree` always settles it, and it also settles a
                                    -- target entry that was deferred out of `abortAll` — and report
                                    -- accordingly: a successful free is the teardown's own close-before-
                                    -- refusal, while a refused or failed free is surfaced as the teardown
                                    -- error instead of the refusal so the failure is never masked. No close
                                    -- is issued through the freed handle.
                                    match ← target.awaitNativeFree with
                                    | .ok () =>
                                        accountRehomeCleanup cleanupId
                                          (.error rehomeTargetTornDownError)
                                          { ctx''' with cancel := taskCancel } finalK
                                    | .error e =>
                                        accountRehomeCleanup cleanupId (.error e)
                                          { ctx''' with cancel := taskCancel } finalK
                                -- An error acknowledgement carries a teardown-origin marker only when it came
                                -- from the free-owned path; only that marker proves the source closure. Any
                                -- other error (ordinary abort, standalone stop, default-context source) is not
                                -- a closure, so the adopted target is retired before the error is carried.
                                match finish with
                                | .ok _ => deliverOrRefuse ctx''
                                | .error e =>
                                    if isRehomeSourceTornDownClosed e then
                                      deliverOrRefuse ctx''
                                    else
                                      let targetLive := (← carrierLoopForCtx? target.handle).isSome
                                        && (← deliveryReservedRef.get)
                                      if targetLive then
                                        if (← npUvCtxCloseT target.handle id 0) == 1 then
                                          accountRehomeCleanup cleanupId (.error e)
                                            { ctx'' with cancel := taskCancel } finalK
                                        else
                                          -- The submission was refused. Re-read the state: a target that began
                                          -- teardown between the liveness read and this call owns the close via
                                          -- its free, so that outcome is the close and the source error is
                                          -- carried; only a still-live, not-tearing-down target's refusal is the
                                          -- close failure. A refused admission is never a handoff.
                                          let stillLive := (← carrierLoopForCtx? target.handle).isSome
                                            && (← deliveryReservedRef.get)
                                          if stillLive then
                                            accountRehomeCleanup cleanupId
                                              (.error (.userError
                                                "Io.rehome: the adopted target refused a close submission; the target loop is stopped or its queue is full"))
                                              { ctx'' with cancel := taskCancel } finalK
                                          else
                                            match ← target.awaitNativeFree with
                                            | .ok () =>
                                                accountRehomeCleanup cleanupId (.error e)
                                                  { ctx'' with cancel := taskCancel } finalK
                                            | .error fe =>
                                                accountRehomeCleanup cleanupId (.error fe)
                                                  { ctx'' with cancel := taskCancel } finalK
                                      else
                                        -- The target is shutting down or already forgotten: its free owns any
                                        -- adopted handle. Its recorded outcome is the close; a failed free is
                                        -- the teardown error to propagate.
                                        match ← target.awaitNativeFree with
                                        | .ok () =>
                                            accountRehomeCleanup cleanupId (.error e)
                                              { ctx'' with cancel := taskCancel } finalK
                                        | .error fe =>
                                            accountRehomeCleanup cleanupId (.error fe)
                                              { ctx'' with cancel := taskCancel } finalK)
                            { ctx' with cancel := finishCancel }
                    | .ok _ =>
                        accountRehomeCleanup cleanupId
                          (.error (.userError "Io.rehome: the loop delivered a mismatched completion"))
                          { ctx' with cancel := taskCancel } finalK
                    | .error e =>
                        accountRehomeCleanup cleanupId (.error e)
                          { ctx' with cancel := taskCancel } finalK) targetCtx⟩

/-- **Receive up to `size` bytes**, `none` at end of stream. The read is submitted and the operation parks; the
loop thread's own `uv_read_stop` after each read is what makes this one read per call rather than a stream.
`recvCore` is the shared body; `onRegistered` runs on the submitting step once the read is registered and its
native submission was accepted, before the operation parks. -/
private def recvCore (c : ConnImpl) (size : UInt64) (onRegistered : IO Unit) :
    Task.EAsync IO.Error (Option ByteArray) :=
  ⟨fun k ctx => do
    match ← checkConnOwner c ctx "Io.Conn.recv" with
    | some e =>
        k (.error e) ctx
        return
    | none => pure ()
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.Conn.recv: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let route ← c.awaitedRoute ctx
    match ← c.joinPush ctx (resolveItem route cell (.error loopGoneError)) with
    | none => k (.error loopGoneError) ctx
    | some jp =>
      let admitted : Except IO.Error Unit ←
        if c.ctx == 0 then
          (do
            match ← register c.loop c.id .read ticket cell jp.push (deferred := jp.deferred) (route := route) with
            | .error e => pure (.error e)
            | .ok () =>
              if (← npUvReadT c.id size ticket) == 0 then
                withdraw c.loop c.id .read ticket
                pure (.error (.userError "Io.Conn.recv: the loop refused a read submission"))
              else pure (.ok ()))
        else
          (do
            match ← carrierLoopForCtx? c.ctx with
            | none =>
                pure (.error loopGoneError)
            | some l =>
                l.admitRead (register c.loop c.id .read ticket cell jp.push (deferred := jp.deferred) (route := route))
                  (npUvCtxReadT c.ctx c.id size ticket) (withdraw c.loop c.id .read ticket))
      match admitted with
      | .error e =>
          jp.cancel
          k (.error e) ctx
      | .ok () =>
        onRegistered
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => k (match r with
            | .ok (.read d) => .ok d
            | .ok _         => .error (.userError "Io.Conn.recv: the loop delivered a mismatched completion")
            | .error e      => .error e) ctx') ctx⟩

/-- **Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recv (c : Conn) (size : UInt64) : Task.EAsync IO.Error (Option ByteArray) :=
  recvCore c.toImpl size (pure ())

/-- **Receive, with a registration acknowledgement.** `onRegistered` runs after the read's partition entry exists
and its native submission was accepted, and before the read parks. A reader that must know its native read is in
place — a teardown that may have to abort it — waits on this instead of on a delay.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvOnRegistered (c : Conn) (size : UInt64) (onRegistered : IO Unit) :
    Task.EAsync IO.Error (Option ByteArray) :=
  recvCore c.toImpl size onRegistered

/-- **A submission the loop refused owns its own cleanup.** This path never reaches `readDone`/`opDone` — no
completion will arrive — so the primitive closes the connection here, and a shim that refuses the close too is
raised: the alternative is a connection left open with a step that has ended. -/
private def closeOnRefusal (c : ConnImpl) (what : String) : IO Unit := do
  if (← npUvCtxCloseT c.ctx c.id 0) == 1 then
    c.noteClosed
  else
    throw (IO.userError s!"Io: the shim refused the cleanup close of connection {c.idx} after {what}")

/-- The outcome of attempting a raw leaf on a direct-view connection. `.taken` means the operation registered
on the direct path; `.fallback` means the caller should note a fallback and run the unchanged general path;
`.refused e` means the direct registration or submission was refused, the connection was closed by
`closeOnRefusal`, and `e` is the refused-submission error to deliver to the inline resume. -/
private inductive DirectAttempt where
  | taken
  | fallback
  | refused (e : IO.Error)

/-- Cheap owner-thread check for a direct-view raw leaf: direct view, carrier context, not pinned, no owner lane,
and the captured owner tid equals the calling thread's. Off-owner calls fall back to the general path; the
native export's owner check remains the live safety check for the context. -/
private def directOwnerOk (ci : ConnImpl) : IO Bool := do
  if !ci.direct || ci.ctx == 0 || ci.pinned || ci.owner.isSome then
    pure false
  else
    match ci.directOwnerTid with
    | none => pure false
    | some tid => pure ((← IO.getTID).toNat == tid)

/-- Arm the owning loop's direct poll after a direct registration/submission was accepted (status 1). A
fallback, occupied slot or inline refusal never arms. -/
private def armDirect (ci : ConnImpl) : IO Unit := do
  match ci.directArm with
  | some arm => arm
  | none => pure ()

/-- Note one raw-leaf fallback on this connection's loop, when the connection is a direct view and its context
is still a handle the native table can admit. This is the only counter update on the general-path side and takes
no loop lock. -/
private def noteDirectFallback (ci : ConnImpl) : IO Unit := do
  if ci.direct && ci.ctx != 0 then
    npCtxDirectNoteFallback ci.ctx

/-- Wake a direct-view connection's loop after a raw leaf took the general fallback path. A non-owner caller's
general registration and submission reach the native loop's wake, but a driver parked on its executor's
condition variable is reached only by the loop's installed owner wake; waking after the submission closes that
window without changing any non-direct connection's path. -/
private def wakeDirectLoop (ci : ConnImpl) : IO Unit := do
  if ci.direct && ci.ctx != 0 then
    let owner? := ci.directOwnerTid
    let here := (← IO.getTID).toNat
    let offOwner := match owner? with
      | some tid => here != tid
      | none => true
    if offOwner then
      match ← carrierLoopForCtx? ci.ctx with
      | some l => wakeCarrierLoop l
      | none => pure ()

/-- Wrap a direct callback in the body's pre/post-terminal throw guard: a raw `IO.Error` thrown while the
callback runs goes to `directOnThrow`, which either turns it into the body's error terminal or rethrows it
unchanged after the terminal. -/
private def guardDirectCallback (ci : ConnImpl)
    (complete : Except IO.Error Result → IO Unit) : Except IO.Error Result → IO Unit :=
  fun r =>
    try
      complete r
    catch e =>
      match ci.directOnThrow with
      | some onThrow => onThrow e
      | none => throw e

/-- How a direct read admission ended. `.occupied` is the overlapping same-direction case, which falls back to
the general path; `.refused e` already closed the connection (or the loop's read gate was closed) and `e` is the
refused-submission error to deliver on the owner thread. -/
private inductive DirectReadAdmit where
  | admitted
  | occupied
  | refused (e : IO.Error)

/-- Admit a direct read under the loop's read gate: register the direct slot, submit the native read with the
high-bit stamp, and on a refused registration or submission clear the slot and close the connection with the
same cleanup as the general path. The registration and submission are one critical section of the gate, so a
stop cannot leave a direct slot registered without its native read or vice versa. -/
private def CarrierLoop.admitDirectRead (l : CarrierLoop) (ci : ConnImpl) (size : UInt64)
    (deadline : UInt64) (k : Except IO.Error Result → IO Unit)
    (refused : IO.Error) : IO DirectReadAdmit := do
  l.readGate.atomically do
    if !(← get) then
      return .refused (.userError "Io: the carrier loop is stopping; a read cannot be admitted")
    match ← npCtxDirectRead ci.ctx ci.id size deadline k with
    | 1 => return .admitted
    | 0 => return .occupied
    | 3 =>
        closeOnRefusal ci "a refused read submission"
        return .refused refused
    | _ =>
        closeOnRefusal ci "a refused read registration"
        return .refused refused

/-- Attempt one direct read (`recvRaw` with no deadline, `recvStallRaw` with a loop-wheel deadline). The
deadline is measured on the loop's own `wheelNow` when a stall offset is supplied. -/
private def directReadAttempt (ci : ConnImpl) (size : UInt64)
    (stallOffsetNanos? : Option Nat) (complete : Except IO.Error Result → IO Unit)
    (refused : IO.Error) : IO DirectAttempt := do
  if !(← directOwnerOk ci) then
    pure .fallback
  else
    match ← carrierLoopForCtx? ci.ctx with
    | none => pure .fallback
    | some l =>
        let deadline ← match stallOffsetNanos? with
          | none => pure directNoDeadline
          | some offsetNanos => do
              let now ← l.wheelNow
              pure (now + offsetNanos).toUInt64
        let guarded := guardDirectCallback ci complete
        match ← l.admitDirectRead ci size deadline guarded refused with
          | .admitted =>
              armDirect ci
              pure .taken
          | .occupied => pure .fallback
          | .refused e => pure (.refused e)

/-- Attempt one direct write (`sendRaw`/`sendAllRaw`). No read gate is involved; registration and native
submission refusal clear the slot, close the connection with the same cleanup as the general path, and return
the verb's refused-submission error. -/
private def directWriteAttempt (ci : ConnImpl)
    (submit : (Except IO.Error Result → IO Unit) → IO UInt32)
    (complete : Except IO.Error Result → IO Unit) (refused : IO.Error) : IO DirectAttempt := do
  if !(← directOwnerOk ci) then
    pure .fallback
  else
    let guarded := guardDirectCallback ci complete
    match ← submit guarded with
    | 1 =>
        armDirect ci
        pure .taken
    | 0 => pure .fallback
    | 3 =>
        closeOnRefusal ci "a refused write submission"
        pure (.refused refused)
    | _ =>
        closeOnRefusal ci "a refused write registration"
        pure (.refused refused)

/-- The unambiguous outcome of one owner-lane eager write attempt. A decline means nothing was written and the
caller runs the existing queued path with the full input; a written count may be a full write or a partial
prefix; a failure carries the libuv failure voice after the existing write-failure close-and-mark cleanup. -/
inductive OwnerWriteOutcome where
  /-- The native guard declined the eager attempt without writing any byte. -/
  | declined
  /-- The eager write accepted this many bytes (a full write or a partial prefix). -/
  | written (bytes : Nat)
  /-- The eager write failed; the connection was closed and marked as a failed write. -/
  | failed (error : IO.Error)

/-- Internal runtime bridge for the pinned owner-lane eager send attempt. Its two operations borrow the Lean
payload for one synchronous native try-write on the owner thread and answer `OwnerWriteOutcome`; it carries no
native handle, token or mutable capability, and is not a consumer effect verb. -/
structure OwnerWritePlan where
  /-- Attempt one eager write of the whole buffer. -/
  runBytes : ByteArray → IO OwnerWriteOutcome
  /-- Attempt one eager write of every chunk in array order. -/
  runChunks : Array ByteArray → IO OwnerWriteOutcome

/-- Decode one native eager-write status word, performing the existing write-failure cleanup for a libuv error:
the failure voice is `"a socket write failed"`, the native close is submitted, and the connection is marked
closed when it was accepted. An unknown tag is a contract defect and is raised loudly. -/
private def ownerWriteOutcomeOf (ci : ConnImpl) (word : UInt64) : IO OwnerWriteOutcome := do
  if word == 0xffffffffffffffff then
    pure .declined
  else
    let tag := word >>> 32
    if tag == 0 then
      pure (.written (word &&& 0xffffffff).toNat)
    else if tag == 1 then
      let low := (word &&& 0xffffffff).toNat
      let status : Int := if low >= 2 ^ 31 then (low : Int) - 2 ^ 32 else (low : Int)
      let e ← libuvError "a socket write failed" status
      if (← npUvCtxCloseT ci.ctx ci.id 0) == 1 then
        markConnClosedById ci.loop ci.id
        pure (.failed e)
      else
        pure (.failed (.userError "Io: the shim refused to close a write-broken connection"))
    else
      throw (IO.userError s!"Io: the owner-lane eager write returned an unknown status word {word}")

/-- Build the owner-lane eager write bridge for connection `c`. Internal plumbing only: the returned plan
exposes the two borrowed eager attempts and nothing about the connection's representation or identity. -/
def ownerWritePlan (c : Conn) : OwnerWritePlan :=
  let ci := c.toImpl
  ⟨fun bytes => do
      let word ← npCtxOwnerTryWrite ci.ctx ci.id bytes
      ownerWriteOutcomeOf ci word,
    fun chunks => do
      let word ← npCtxOwnerTryWritev ci.ctx ci.id chunks
      ownerWriteOutcomeOf ci word⟩

/-- The unambiguous outcome of one owner-lane buffered take. A decline means nothing was consumed and the
caller runs the existing queued or ticketed read path; end of stream is repeatable without clearing the native
end-of-stream state; data carries the bytes copied out of the shim's buffer in order, up to the clamped
requested size. -/
inductive OwnerBufferedRead where
  /-- The native guard declined the take without consuming any byte or mutating the connection. -/
  | declined
  /-- The connection's end of stream was already observed; repeatable and consumes nothing. -/
  | eof
  /-- Buffered bytes copied out in order. -/
  | data (bytes : ByteArray)

/-- Owner-lane synchronous buffered take on connection `id` of `ctx`, copying up to `size` buffered bytes (zero
or beyond the shim limit means the shim limit) or reporting repeatable end of stream. It performs no
submission, callback, read ticket or wake and declines without consuming anything on any guard failure: a
foreign thread, zero or non-owner context, stale identity, rehoming, shutdown, close, stop, a queued read-order
record, a pending, wanted, ticketed or delivered read, a failed read, or no buffered bytes and no end of
stream. -/
@[extern "np_ctx_owner_read_buffered"] private opaque npCtxOwnerReadBuffered (ctx : UInt64)
  (id : UInt32) (size : UInt64) : IO OwnerBufferedRead

/-- Internal runtime bridge for the owner-lane buffered take on connection `c`. A plan is a pure value whose
`run` action attempts one synchronous read of up to `size` already-buffered bytes, or repeatable end of stream,
on the connection's owner thread. A direct single-owner view declines before the native call, because it shares
its source's context and identity while the native export cannot observe the view's direct flag; the caller runs
its existing direct path. Internal plumbing only: the plan exposes no connection representation, native handle,
token or mutable capability, and is not a consumer effect verb. -/
structure OwnerBufferedReadPlan where
  /-- Attempt one synchronous buffered take. -/
  run : IO OwnerBufferedRead

/-- Build the owner-lane buffered-take plan for connection `c`: apply `run` to attempt one synchronous take of up
to `size` already-buffered bytes or repeatable end of stream, with a direct view declining before the native
call. Internal plumbing only. -/
def ownerBufferedRead (c : Conn) (size : UInt64) : OwnerBufferedReadPlan :=
  ⟨do
    let ci := c.toImpl
    if ci.direct then pure .declined else npCtxOwnerReadBuffered ci.ctx ci.id size⟩

/-- Whether a raw read on this connection may take the owner-lane direct fast path: a nonzero carrier context,
not a direct view, with an installed owner delivery route carrying a stop capability. -/
private def ownerReadRouteOpen (ci : ConnImpl) : IO Bool := do
  if ci.ctx == 0 || ci.direct then
    pure false
  else
    pure ((← LeanIn.Runtime.AtomicUInt64.loadAcquire ci.ownerRoute) != 0)

/-- Wrap a raw read completion callback in the body's pre-delivery action and shared route delivery, with the
operation's mismatch voice. Used by the general ticketed path and the owner-lane fast path alike. -/
private def recvRawComplete (c : Conn) (what : String) (beforeDeliver : IO Unit)
    (resume : Except IO.Error (Option ByteArray) → IO Unit) : Except IO.Error Result → IO Unit :=
  fun r => do
    beforeDeliver
    c.deliver (resume (match r with
      | .ok (.read d) => .ok d
      | .ok _         => .error (.userError s!"{what}: the loop delivered a mismatched completion")
      | .error e      => .error e))

/-- **Receive, raw**: like `recv`, but no `Join` cell. The connection's recorded shared route, when it has one,
enqueues the resume for a carrier; a connection without one resumes inline on the loop thread (the legacy and
client shape). The bytes arrive by the same `read`/`readDone` shim path; only the delivery differs. -/
private def recvRawTicket (c : Conn) (size : UInt64) (ticket : UInt64)
    (resume : Except IO.Error (Option ByteArray) → IO Unit)
    (what : String := "Io.recvRaw") (beforeDeliver : IO Unit := pure ()) : IO Unit := do
  let ci := c.toImpl
  let complete := recvRawComplete c what beforeDeliver resume
  if ci.ctx == 0 then
    registerRawCtx ci.ctx ci.id .read ticket complete
    unless (← npUvReadT ci.id size ticket) != 0 do
      withdrawRawTicket ci.id .read ticket
      closeOnRefusal ci "a refused read submission"
      beforeDeliver
      c.deliverForeign (resume (.error (.userError s!"{what}: the loop refused a read submission")))
  else
    match ← carrierLoopForCtx? ci.ctx with
    | none =>
        beforeDeliver
        c.deliverForeign (resume (.error loopGoneError))
    | some l =>
        match ← l.admitRead (tryRegisterRawCtx ci.ctx ci.id .read ticket complete)
            (npUvCtxReadT ci.ctx ci.id size ticket)
            (do
              withdrawRawCtx ci.ctx ci.id .read ticket
              closeOnRefusal ci "a refused read submission") with
        | .error e =>
            beforeDeliver
            c.deliverForeign (resume (.error e))
        | .ok () => pure ()

/-- The unchanged general ticketed receive body, used by a non-direct connection and by a direct-view fallback. -/
private def recvRawGeneral (c : Conn) (size : UInt64)
    (resume : Except IO.Error (Option ByteArray) → IO Unit) : IO Unit := do
  match ← freshTicket with
  | some ticket => recvRawTicket c size ticket resume
  | none =>
      c.deliverForeign (resume (.error (.userError "Io.recvRaw: the registration-ticket space is exhausted")))

/-- **Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def recvRaw (c : Conn) (size : UInt64) (resume : Except IO.Error (Option ByteArray) → IO Unit) : IO Unit := do
  let ci := c.toImpl
  if ci.direct then
    let complete : Except IO.Error Result → IO Unit := fun r =>
      resume (match r with
        | .ok (.read d) => .ok d
        | .ok _         => .error (.userError "Io.recvRaw: the loop delivered a mismatched completion")
        | .error e      => .error e)
    match ← directReadAttempt ci size none complete
        (.userError "Io: the carrier loop refused a read submission") with
    | .taken => pure ()
    | .fallback =>
        noteDirectFallback ci
        recvRawGeneral c size resume
        wakeDirectLoop ci
    | .refused e => resume (.error e)
  else if ← ownerReadRouteOpen ci then
    match ← freshTicket with
    | some ticket =>
        let complete := recvRawComplete c "Io.recvRaw" (pure ()) resume
        if (← npCtxOwnerRead ci.ctx ci.id size ticket complete) == 1 then
          pure ()
        else
          recvRawTicket c size ticket resume
    | none =>
        c.deliverForeign (resume (.error
          (.userError "Io.recvRaw: the registration-ticket space is exhausted")))
  else
    recvRawGeneral c size resume

/-- **Receive, raw, with withdrawal**: like `recvRaw`, but returns the action that drops this operation's exact
ticketed registration without completing it. The action is idempotent and never invokes `resume`; a native
completion that already took the ticket still delivers its result (the caller's first-wins guard arbitrates
with cancellation), and a late completion after withdrawal finds no registration and is ignored.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def recvWithdrawable (c : Conn) (size : UInt64)
    (resume : Except IO.Error (Option ByteArray) → IO Unit) : IO (IO Unit) := do
  let ci := c.toImpl
  noteDirectFallback ci
  match ← freshTicket with
  | some ticket =>
      let settled ← LeanIn.Runtime.AtomicUInt64.new 0
      let beforeDeliver := LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
      let ownerAdmitted ←
        if ← ownerReadRouteOpen ci then
          let complete := recvRawComplete c "Io.recvWithdrawable" beforeDeliver resume
          pure ((← npCtxOwnerRead ci.ctx ci.id size ticket complete) == 1)
        else pure false
      unless ownerAdmitted do
        recvRawTicket c size ticket resume (what := "Io.recvWithdrawable") (beforeDeliver := beforeDeliver)
      if ci.direct then wakeDirectLoop ci
      let withdraw : IO Unit := do
        if (← LeanIn.Runtime.AtomicUInt64.loadAcquire settled) == 0 then
          if ownerAdmitted then
            let _ ← npCtxOwnerReadTake ci.ctx ci.id ticket
            pure ()
          else if ci.ctx == 0 then withdrawRawTicket ci.id .read ticket
          else withdrawRawCtx ci.ctx ci.id .read ticket
        else pure ()
      return withdraw
  | none =>
      c.deliverForeign (resume (.error
        (.userError "Io.recvWithdrawable: the registration-ticket space is exhausted")))
      return (do pure ())

/-- **Read with a swept stall bound**: register the read, record the slot, and let the driver expire it. The
resume type matches `recvTimeoutRaw`'s, so a caller's match is unchanged.

The slot is keyed by this registration's own ticket, so two bounded reads on one connection keep independent
deadlines, and neither a sweep nor a completion of one can reach the other.

A connection accepted on a carrier's own context keeps its slot in that loop's `stallRef`, and the loop's own
driver sweeps it against the loop's own reading. That registration is guarded by the loop's `wheelDomain` under
the same lock order the harness install uses, and the deadline is measured on whichever clock the loop's wheel
reads: the installed harness clock's virtual instant when one drives the loop, `IO.monoNanosNow` otherwise.
The default context keeps the file's singleton slot, measured on the live clock as before.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def recvStallRaw (c : Conn) (d : Std.Time.Millisecond.Offset) (size : UInt64)
    (resume : Option (Except IO.Error (Option ByteArray)) → IO Unit) : IO Unit := do
  let ci := c.toImpl
  let offsetNanos := d.toInt.toNat * 1000000
  let finish : Except IO.Error Result → IO Unit := fun r => do
    match r with
    | .ok .timedOut    => resume none
    | .ok (.read data) => resume (some (Except.ok data))
    | .ok _            => resume (some (Except.error (.userError "Io.recvStallRaw: the loop delivered a mismatched completion")))
    | .error e         => resume (some (Except.error e))
  if ci.direct then
    match ← directReadAttempt ci size (some offsetNanos) finish
        (.userError "Io: the carrier loop refused a read submission") with
    | .taken => return
    | .fallback => noteDirectFallback ci
    | .refused e =>
        resume (some (.error e))
        return
  let ticket ← match ← freshTicket with
    | some t => pure t
    | none =>
        c.deliverForeign (resume (some (.error
          (.userError "Io.recvStallRaw: the registration-ticket space is exhausted"))))
        return
  match ← (if ci.ctx == 0 then pure none else carrierLoopForCtx? ci.ctx) with
  | some l =>
      -- Registered directly rather than through `recvRaw`, whose wrapper maps any non-`read` result to an
      -- error: the sweep's `timedOut` must arrive here as `none`, the driver's timeout signal.
      let complete : Except IO.Error Result → IO Unit := fun r => c.deliver (do
        l.eraseStallSlot ticket
        finish r)
      match ← l.admitRead
          (do
            l.insertStall ci.idx ci.id offsetNanos ticket
            match ← tryRegisterRawCtx ci.ctx ci.id .read ticket complete with
            | .error e => do
                l.eraseStallSlot ticket
                pure (.error e)
            | .ok () => pure (.ok ()))
          (npUvCtxReadT ci.ctx ci.id size ticket)
          (do
            l.eraseStallSlot ticket
            withdrawRawCtx ci.ctx ci.id .read ticket
            closeOnRefusal ci "a refused read submission") with
      | .error e => c.deliverForeign (resume (some (.error e)))
      | .ok () => pure ()
  | none =>
      if ci.ctx == 0 then
        let stallMirrors ← defaultLoopMirrors
        let now ← IO.monoNanosNow
        defaultStallInsert stallMirrors
          { deadline := now + offsetNanos, idx := ci.idx, id := ci.id, ticket := ticket }
        unless (← npRawRegisterT ci.id (opIdx .read) ticket (fun r => c.deliver (do
          defaultStallErase stallMirrors ticket
          finish r))) != 0 do
          defaultStallErase stallMirrors ticket
          closeOnRefusal ci "a refused read registration"
          c.deliverForeign (resume (some (Except.error (.userError "Io.recvStallRaw: the raw registration was refused"))))
          return
        unless (← npUvReadT ci.id size ticket) != 0 do
          defaultStallErase stallMirrors ticket
          withdrawRawTicket ci.id .read ticket
          closeOnRefusal ci "a refused read submission"
          c.deliverForeign (resume (some (Except.error (.userError "Io.recvStallRaw: the loop refused a read submission"))))
      else
        -- The owning loop has retired or was never registered; no wheel remains to sweep a live slot and the
        -- context is not admitting reads, so report the refusal without a native submission.
        c.deliverForeign (resume (some (Except.error loopGoneError)))
  if ci.direct then wakeDirectLoop ci

/-- **Read with a swept stall bound, with withdrawal**: like `recvStallRaw`, but returns the action that erases
this operation's exact stall slot and drops this operation's exact ticketed registration without completing it.
The action is idempotent and never invokes `resume`; a normal read completion erases the slot and resumes `some`
of its outcome once, a sweep expiry erases the slot and resumes `none` once, and a late completion after
withdrawal finds no registration and is ignored.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def recvStallWithdrawable (c : Conn) (d : Std.Time.Millisecond.Offset) (size : UInt64)
    (resume : Option (Except IO.Error (Option ByteArray)) → IO Unit) : IO (IO Unit) := do
  let ci := c.toImpl
  noteDirectFallback ci
  let ticket ← match ← freshTicket with
    | some t => pure t
    | none =>
        c.deliverForeign (resume (some (.error
          (.userError "Io.recvStallWithdrawable: the registration-ticket space is exhausted"))))
        return (do pure ())
  let offsetNanos := d.toInt.toNat * 1000000
  let won ← Std.Mutex.new false
  let settled ← LeanIn.Runtime.AtomicUInt64.new 0
  let claim : IO Bool := won.atomically do
    if ← get then return false
    set true
    return true
  let finish : Except IO.Error Result → IO Unit := fun r => do
    if ← claim then
      match r with
      | .ok .timedOut    => resume none
      | .ok (.read data) => resume (some (Except.ok data))
      | .ok _            => resume (some (Except.error
        (.userError "Io.recvStallWithdrawable: the loop delivered a mismatched completion")))
      | .error e         => resume (some (Except.error e))
  match ← (if ci.ctx == 0 then pure none else carrierLoopForCtx? ci.ctx) with
  | some l =>
      let complete : Except IO.Error Result → IO Unit := fun r => do
        LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
        c.deliver (do
          l.eraseStallSlot ticket
          finish r)
      match ← l.admitRead
          (do
            l.insertStall ci.idx ci.id offsetNanos ticket
            match ← tryRegisterRawCtx ci.ctx ci.id .read ticket complete with
            | .error e => do
                l.eraseStallSlot ticket
                pure (.error e)
            | .ok () => pure (.ok ()))
          (npUvCtxReadT ci.ctx ci.id size ticket)
          (do
            l.eraseStallSlot ticket
            withdrawRawCtx ci.ctx ci.id .read ticket
            closeOnRefusal ci "a refused read submission") with
      | .error e =>
          c.deliverForeign (resume (some (.error e)))
          return (do pure ())
      | .ok () =>
          if ci.direct then wakeDirectLoop ci
          return (do
            let mine ← claim
            l.eraseStallSlot ticket
            if mine then
              if (← LeanIn.Runtime.AtomicUInt64.loadAcquire settled) == 0 then
                withdrawRawCtx ci.ctx ci.id .read ticket
              else pure ()
            else pure ())
  | none =>
      if ci.ctx == 0 then
        let stallMirrors ← defaultLoopMirrors
        let now ← IO.monoNanosNow
        defaultStallInsert stallMirrors
          { deadline := now + offsetNanos, idx := ci.idx, id := ci.id, ticket := ticket }
        unless (← npRawRegisterT ci.id (opIdx .read) ticket (fun r => do
          LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
          c.deliver (do
            defaultStallErase stallMirrors ticket
            finish r))) != 0 do
          defaultStallErase stallMirrors ticket
          closeOnRefusal ci "a refused read registration"
          c.deliverForeign (resume (some (Except.error
            (.userError "Io.recvStallWithdrawable: the raw registration was refused"))))
          return (do pure ())
        unless (← npUvReadT ci.id size ticket) != 0 do
          defaultStallErase stallMirrors ticket
          withdrawRawTicket ci.id .read ticket
          closeOnRefusal ci "a refused read submission"
          c.deliverForeign (resume (some (Except.error
            (.userError "Io.recvStallWithdrawable: the loop refused a read submission"))))
          return (do pure ())
        return (do
          let mine ← claim
          defaultStallErase stallMirrors ticket
          if mine then
            if (← LeanIn.Runtime.AtomicUInt64.loadAcquire settled) == 0 then
              withdrawRawTicket ci.id .read ticket
            else pure ()
          else pure ())
      else
        -- The owning loop has retired or was never registered; no wheel remains to sweep a live slot and the
        -- context is not admitting reads, so report the refusal without a native submission.
        c.deliverForeign (resume (some (Except.error loopGoneError)))
        return (do pure ())

/-- **Receive with a stall deadline**, awaited as one of ours. `none` means the deadline expired; `some none`
is end of stream. The deadline uses the driver's own stall sweep, so no live clock is read in the client.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvStall (c : Conn) (d : Std.Time.Millisecond.Offset) (size : UInt64) :
    Task.EAsync IO.Error (Option (Option ByteArray)) :=
  ⟨fun k ctx => do
    match ← checkConnOwner c.toImpl ctx "Io.Conn.recvStall" with
    | some e =>
        k (.error e) ctx
        return
    | none => pure ()
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error (Option (Option ByteArray)))))
    let route ← (c.toImpl).awaitedRoute ctx
    match ← (c.toImpl).joinPush ctx (resolveItem route cell (.error loopGoneError)) with
    | none => k (.error loopGoneError) ctx
    | some jp =>
      monadLift (try
        recvStallRaw c d size fun r =>
          let out : Except IO.Error (Option (Option ByteArray)) :=
            match r with
            | none             => .ok none
            | some (.ok d)     => .ok (some d)
            | some (.error e)  => .error e
          deliverResult jp.push jp.deferred route cell out
      catch e =>
        jp.cancel
        throw e)
      (Task.Async.await
        (show Task.Task (Except IO.Error (Option (Option ByteArray))) from ⟨cell, ctx.cancel⟩)).step
        (fun r ctx' => k r ctx') ctx⟩

/-- **Send, raw**: like `send`, without the `Join` cell. The completion follows the connection's recorded shared
route when it has one, so it runs on a carrier; otherwise it runs inline on the loop thread. A refused
submission resumes an error rather than dropping the continuation: a write that never happened is not a
completion.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def sendRaw (c : Conn) (data : ByteArray) (resume : Except IO.Error Unit → IO Unit) : IO Unit := do
  let ci := c.toImpl
  if ci.direct then
    let complete : Except IO.Error Result → IO Unit := fun r => resume (match r with
      | .ok _    => .ok ()
      | .error e => .error e)
    match ← directWriteAttempt ci (fun k => npCtxDirectWrite ci.ctx ci.id data k) complete
        (.userError "Io.sendRaw: the loop refused a write submission") with
    | .taken => return
    | .fallback => noteDirectFallback ci
    | .refused e =>
        resume (.error e)
        return
  let ticket ← match ← freshTicket with
    | some t => pure t
    | none =>
        c.deliverForeign (resume (.error (.userError "Io.sendRaw: the registration-ticket space is exhausted")))
        return
  registerRawCtx ci.ctx ci.id .write ticket (fun r => c.deliver (resume (match r with
    | .ok _    => .ok ()
    | .error e => .error e)))
  unless (← npUvCtxWriteT ci.ctx ci.id data ticket) != 0 do
    withdrawRawCtx ci.ctx ci.id .write ticket
    closeOnRefusal ci "a refused write submission"
    c.deliverForeign (resume (.error (.userError "Io.sendRaw: the loop refused a write submission")))
  if ci.direct then wakeDirectLoop ci

/-- **Send, raw, with withdrawal**: like `sendRaw`, but returns the action that drops this operation's exact
ticketed write registration without completing it. The action is idempotent and never invokes `resume`.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def sendWithdrawable (c : Conn) (data : ByteArray)
    (resume : Except IO.Error Unit → IO Unit) : IO (IO Unit) := do
  let ci := c.toImpl
  noteDirectFallback ci
  match ← freshTicket with
  | some ticket =>
      let settled ← LeanIn.Runtime.AtomicUInt64.new 0
      registerRawCtx ci.ctx ci.id .write ticket (fun r => do
        LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
        c.deliver (resume (match r with
          | .ok _    => .ok ()
          | .error e => .error e)))
      unless (← npUvCtxWriteT ci.ctx ci.id data ticket) != 0 do
        withdrawRawCtx ci.ctx ci.id .write ticket
        closeOnRefusal ci "a refused write submission"
        LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
        c.deliverForeign (resume (.error
          (.userError "Io.sendWithdrawable: the loop refused a write submission")))
      if ci.direct then wakeDirectLoop ci
      let withdraw : IO Unit := do
        if (← LeanIn.Runtime.AtomicUInt64.loadAcquire settled) == 0 then
          withdrawRawCtx ci.ctx ci.id .write ticket
        else pure ()
      return withdraw
  | none =>
      c.deliverForeign (resume (.error
        (.userError "Io.sendWithdrawable: the registration-ticket space is exhausted")))
      return (do pure ())

/-- **Sleep, raw**: resume after `d` on the clock's `schedule` (passed in so this file does not import the
clock seam — the same seam `recvTimeoutRaw` arms through). One timer, one resume, on the thread the clock's
timer fires on; the `Cancel` is made here so the deadline can be cancelled by the clock's own machinery, but
nothing here cancels it.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def sleepRaw (schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit)
    (d : Std.Time.Millisecond.Offset) (resume : IO Unit) : IO Unit := do
  let cancel ← Task.Cancel.new
  schedule d cancel resume

/-- **Close, raw** (experiment): close the connection's handle on the loop thread. The result is `true` when
the shim accepted the submission, `false` when it refused -- a caller that reports a clean close must read it,
because a refused close left the handle's end unreported.
**Awaitability:** machine-direct — recognized in-step by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def closeRaw (c : Conn) : IO Bool := do
  let ci := c.toImpl
  if (← npUvCtxCloseT ci.ctx ci.id 0) == 1 then
    ci.noteClosed
    pure true
  else pure false

/-- **Close a connection a step is done with, loudly.** The cleanup a failed write or an end of stream owes:
`closeRaw` answers `false` when the loop refuses the submission (the loop is stopped, or its submission queue
is full, `MAX_SUBMIT`), and that refusal leaves the connection open while the step that owned it has ended —
a state no reader of the connection can be told about. So the refusal is raised rather than discarded, naming
the connection; a caller that genuinely has nothing to do with a refusal is the loop's own teardown, which has
already ended.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def closeAfterFailure (c : Conn) : IO Unit := do
  unless ← closeRaw c do
    throw (IO.userError
      s!"Io.closeAfterFailure: the loop refused the cleanup close of connection {(c.toImpl).idx} — it is left open")

/-- **Receive with a deadline, raw**: race a read against a timer armed via `schedule` (a clock's `schedule`,
passed in so this file does not import the clock seam). The first to fire wins: a completed read cancels the
timer and resumes `some` of its outcome -- `.ok` with the read, `.error` with its failure, so a reset is not
mistaken for an orderly end of stream; the deadline withdraws the parked read and resumes `none` (stalled). The
`won` cell is the first-wins guard — the timer's fire and the read's completion can race on different threads
(a live loop thread against a harness driver's advance).
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def recvTimeoutRaw (c : Conn)
    (schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit)
    (d : Std.Time.Millisecond.Offset) (size : UInt64)
    (resume : Option (Except IO.Error (Option ByteArray)) → IO Unit) : IO Unit := do
  let ci := c.toImpl
  noteDirectFallback ci
  let ticket ← match ← freshTicket with
    | some t => pure t
    | none =>
        c.deliverForeign (resume (some (.error
          (.userError "Io.recvTimeoutRaw: the registration-ticket space is exhausted"))))
        return
  let won ← Std.Mutex.new false
  let timerCancel ← Task.Cancel.new
  schedule d timerCancel (do
    let first ← won.atomically do
      if ← get then pure false else do set true; pure true
    if first then do
      withdrawRawCtx ci.ctx ci.id .read ticket
      c.deliverForeign (resume none))
  recvRawTicket c size ticket (fun r => do
    Task.Cancel.set timerCancel
    let first ← won.atomically do
      if ← get then pure false else do set true; pure true
    if first then resume (some r))
  if ci.direct then wakeDirectLoop ci

/-- **Receive with a deadline, raw, with withdrawal**: like `recvTimeoutRaw`, but returns an action that removes
this operation's exact ticketed read, sets the timer's cancellation token, and runs the timer retirement the
clock returned so the wheel or harness entry is actually dropped. The action is idempotent and never invokes
`resume`; a read completion or timer fire that already won the first-wins guard delivers once, and the two late
completions after withdrawal are inert. A normal read completion still cancels and retires the timer and resumes
`some result` once; a normal timer fire still withdraws the read and resumes `none` once.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def recvTimeoutWithdrawable (c : Conn)
    (scheduleCancel : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit → IO (IO Unit))
    (d : Std.Time.Millisecond.Offset) (size : UInt64)
    (resume : Option (Except IO.Error (Option ByteArray)) → IO Unit) : IO (IO Unit) := do
  let ci := c.toImpl
  noteDirectFallback ci
  match ← freshTicket with
  | none =>
      c.deliverForeign (resume (some (.error
        (.userError "Io.recvTimeoutWithdrawable: the registration-ticket space is exhausted"))))
      return (do pure ())
  | some ticket =>
      let won ← Std.Mutex.new false
      let settled ← LeanIn.Runtime.AtomicUInt64.new 0
      let claim : IO Bool := won.atomically do
        if ← get then return false
        set true
        return true
      let abandonRead : IO Unit := do
        if ci.ctx == 0 then withdrawRawTicket ci.id .read ticket
        else withdrawRawCtx ci.ctx ci.id .read ticket
      let timerCancel ← Task.Cancel.new
      let timerRetireRef ← Std.Mutex.new ((Pure.pure () : IO Unit))
      let retireTimer : IO Unit := do
        let retire ← timerRetireRef.atomically do get
        retire
      let fire : IO Unit := do
        if ← claim then
          abandonRead
          c.deliverForeign (resume none)
      let retire ← scheduleCancel d timerCancel fire (pure ())
      timerRetireRef.atomically do set retire
      let finishRead : Except IO.Error (Option ByteArray) → IO Unit := fun r => do
        Task.Cancel.set timerCancel
        retireTimer
        if ← claim then resume (some r)
      try
        recvRawTicket c size ticket finishRead (what := "Io.recvTimeoutWithdrawable")
          (beforeDeliver := LeanIn.Runtime.AtomicUInt64.storeRelease settled 1)
      catch e =>
        Task.Cancel.set timerCancel
        retireTimer
        throw e
      if ci.direct then wakeDirectLoop ci
      let withdraw : IO Unit := do
        let mine ← claim
        Task.Cancel.set timerCancel
        retireTimer
        if mine then
          if (← LeanIn.Runtime.AtomicUInt64.loadAcquire settled) == 0 then
            abandonRead
          else pure ()
        else pure ()
      return withdraw

/-- **Submit one raw read and report the admission outcome.** The two admission paths are `recvRawTicket`'s:
the default context registers through `registerRawCtx` and submits with `npUvReadT` (withdrawing and closing on
a refused submission), and a connection on a carrier loop registers through `tryRegisterRawCtx` and submits
through the loop's `admitRead` (which withdraws and closes on a denied admission). Refusals that belong to the
submission are already withdrawn and cleaned up here; the caller delivers the returned error and arms no timer.
The `complete` continuation is the registration's raw completion, registered only before a submission is
admitted. -/
private def submitRawReadAfter (c : Conn) (size : UInt64) (ticket : UInt64)
    (complete : Except IO.Error Result → IO Unit) : IO (Except IO.Error Unit) := do
  let ci := c.toImpl
  if ci.ctx == 0 then
    registerRawCtx ci.ctx ci.id .read ticket complete
    if (← npUvReadT ci.id size ticket) != 0 then
      pure (.ok ())
    else
      withdrawRawTicket ci.id .read ticket
      closeOnRefusal ci "a refused read submission"
      pure (.error (.userError "Io.recvTimeoutAfterSubmitWithCompletion: the loop refused a read submission"))
  else
    match ← carrierLoopForCtx? ci.ctx with
    | none => pure (.error loopGoneError)
    | some l =>
        l.admitRead (tryRegisterRawCtx ci.ctx ci.id .read ticket complete)
          (npUvCtxReadT ci.ctx ci.id size ticket)
          (do
            withdrawRawCtx ci.ctx ci.id .read ticket
            closeOnRefusal ci "a refused read submission")

/-- **Receive with a deadline, raw, armed after submission**: like `recvTimeoutRaw`, but the deadline is armed
only after the read submission has been admitted. The first to fire wins: a completed read cancels the timer
and resumes `some` of its outcome -- `.ok` with the read (end of stream is `.ok none`, not a failure), `.error`
with its failure -- and the expiry withdraws the parked read and resumes `none` (stalled), matching
`recvTimeoutRaw`'s resume type. The `won` cell is the same first-wins guard: the read's completion and the
timer's fire can race on different threads, so a read that completes between the admitted submission and the
arming wins the guard and the later fire does nothing.

The read completion is a loop-made completion delivered through the connection's recorded delivery route
(`Conn.deliver`): the accepting worker's pinned lane for a `Runtime.serveGroupCarriers` connection, or inline on
the loop thread when no route is recorded (the legacy client shape). The timer's fire and every refusal are
delivered off the owning loop through `Conn.deliverForeign` with typed foreign admission. A refused submission
is withdrawn and closed by the helper before it returns (`closeOnRefusal` on both admission paths, as
`recvRawTicket` refuses), and its error is then delivered through the foreign route; a submission whose owning
loop is unavailable is refused before any registration exists, so its `loopGoneError` is delivered through the
foreign route with nothing to withdraw and no close owed, like `recvRawTicket`'s own unavailable path. Neither
arms a timer.

Nothing wider is promised: no owner placement independent of the connection's recorded serving route, no claim
about reuseport route selection or distribution, and no owner check beyond the caller's existing step-identity
discipline (`PinnedConn`'s `requireOwner`). Raw failures are delivered as errors through the pinned error channel
(catchable with `Pinned.handle`), not as success-type values. Existing behavior is unchanged: `recvRawTicket`,
`recvRaw` and `recvTimeoutRaw` keep their bytes and behavior, and this operation does not call `recvRawTicket`;
its private submission helper mirrors those register/withdraw/refusal shapes, so the raw completion registry sees
only shapes it already has.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def recvTimeoutAfterSubmitWithCompletion (c : Conn)
    (schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit)
    (d : Std.Time.Millisecond.Offset) (size : UInt64)
    (resume : Option (Except IO.Error (Option ByteArray)) → IO Unit) : IO Unit := do
  let ci := c.toImpl
  noteDirectFallback ci
  let ticket ← match ← freshTicket with
    | some t => pure t
    | none =>
        c.deliverForeign (resume (some (.error
          (.userError "Io.recvTimeoutAfterSubmitWithCompletion: the registration-ticket space is exhausted"))))
        return
  let won ← Std.Mutex.new false
  let timerCancel ← Task.Cancel.new
  let complete : Except IO.Error Result → IO Unit := fun r => c.deliver do
    Task.Cancel.set timerCancel
    let first ← won.atomically do
      if ← get then pure false else do set true; pure true
    if first then
      resume (some (match r with
        | .ok (.read data) => .ok data
        | .ok _            => .error (.userError "Io.recvTimeoutAfterSubmitWithCompletion: the loop delivered a mismatched completion")
        | .error e         => .error e))
  match ← submitRawReadAfter c size ticket complete with
  | .error e => c.deliverForeign (resume (some (.error e)))
  | .ok () =>
      schedule d timerCancel (do
        let first ← won.atomically do
          if ← get then pure false else do set true; pure true
        if first then do
          withdrawRawCtx ci.ctx ci.id .read ticket
          c.deliverForeign (resume none))
  if ci.direct then wakeDirectLoop ci

/-- **Send all chunks, raw**: a vectored write without the `Join` cell. The completion follows the connection's
recorded shared route when it has one; otherwise it runs inline on the loop thread. A refused submission resumes
an error rather than dropping the continuation, exactly as `sendRaw`.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def sendAllRaw (c : Conn) (chunks : Array ByteArray) (resume : Except IO.Error Unit → IO Unit) : IO Unit := do
  let ci := c.toImpl
  if ci.direct then
    let complete : Except IO.Error Result → IO Unit := fun r => resume (match r with
      | .ok _    => .ok ()
      | .error e => .error e)
    match ← directWriteAttempt ci (fun k => npCtxDirectWritev ci.ctx ci.id chunks k) complete
        (.userError "Io.sendAllRaw: the loop refused a write submission") with
    | .taken => return
    | .fallback => noteDirectFallback ci
    | .refused e =>
        resume (.error e)
        return
  let ticket ← match ← freshTicket with
    | some t => pure t
    | none =>
        c.deliverForeign (resume (.error (.userError "Io.sendAllRaw: the registration-ticket space is exhausted")))
        return
  registerRawCtx ci.ctx ci.id .write ticket (fun r => c.deliver (resume (match r with
    | .ok _    => .ok ()
    | .error e => .error e)))
  unless (← npUvCtxWritevT ci.ctx ci.id chunks ticket) != 0 do
    withdrawRawCtx ci.ctx ci.id .write ticket
    closeOnRefusal ci "a refused write submission"
    c.deliverForeign (resume (.error (.userError "Io.sendAllRaw: the loop refused a write submission")))
  if ci.direct then wakeDirectLoop ci

/-- **Send all chunks, raw, with withdrawal**: like `sendAllRaw`, but returns the action that drops this
operation's exact ticketed vectored-write registration without completing it. The action is idempotent and
never invokes `resume`.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def sendAllWithdrawable (c : Conn) (chunks : Array ByteArray)
    (resume : Except IO.Error Unit → IO Unit) : IO (IO Unit) := do
  let ci := c.toImpl
  noteDirectFallback ci
  match ← freshTicket with
  | some ticket =>
      let settled ← LeanIn.Runtime.AtomicUInt64.new 0
      registerRawCtx ci.ctx ci.id .write ticket (fun r => do
        LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
        c.deliver (resume (match r with
          | .ok _    => .ok ()
          | .error e => .error e)))
      unless (← npUvCtxWritevT ci.ctx ci.id chunks ticket) != 0 do
        withdrawRawCtx ci.ctx ci.id .write ticket
        closeOnRefusal ci "a refused write submission"
        LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
        c.deliverForeign (resume (.error
          (.userError "Io.sendAllWithdrawable: the loop refused a write submission")))
      if ci.direct then wakeDirectLoop ci
      let withdraw : IO Unit := do
        if (← LeanIn.Runtime.AtomicUInt64.loadAcquire settled) == 0 then
          withdrawRawCtx ci.ctx ci.id .write ticket
        else pure ()
      return withdraw
  | none =>
      c.deliverForeign (resume (.error
        (.userError "Io.sendAllWithdrawable: the registration-ticket space is exhausted")))
      return (do pure ())

/-- **Send one buffer**, awaiting its completion. The bytes are copied into memory the write request owns at the
submission, so the caller's buffer can go away before the write finishes.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def send (c : Conn) (data : ByteArray) : Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let ci := c.toImpl
    match ← checkConnOwner ci ctx "Io.Conn.send" with
    | some e =>
        k (.error e) ctx
        return
    | none => pure ()
    match ← ci.life.writeRefusal with
    | some e =>
        k (.error e) ctx
        return
    | none => pure ()
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.Conn.send: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let route ← ci.awaitedRoute ctx
    match ← ci.joinPush ctx (resolveItem route cell (.error loopGoneError)) with
    | none => k (.error loopGoneError) ctx
    | some jp =>
      match ← register ci.loop ci.id .write ticket cell jp.push (deferred := jp.deferred) (route := route) with
      | .error e =>
          jp.cancel
          k (.error e) ctx
      | .ok () =>
        if (← npUvCtxWriteT ci.ctx ci.id data ticket) == 0 then
          withdraw ci.loop ci.id .write ticket
          jp.cancel
          k (.error (.userError "Io.Conn.send: the loop refused a write submission")) ctx
        else
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => k (match r with
              | .ok .done => .ok ()
              | .ok _     => .error (.userError "Io.Conn.send: the loop delivered a mismatched completion")
              | .error e  => .error e) ctx') ctx⟩

/-- **Send several buffers as one write.** One submission carrying every buffer, in order, so the peer reads one
segment: the buffers are written back to back inside one `uv_write`, which is both what the operation means and
what keeps Nagle out of it — two separate writes on a connection with unacknowledged data are two segments, and
the second waits on the peer's delayed ACK.

`refusal` is the failure reported when this connection's owning loop has been released — the transport's typed
write route uses it to report its own closed identity.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def sendAllWithRefusal (c : Conn) (chunks : Array ByteArray) (refusal : IO.Error) :
    Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let ci := c.toImpl
    match ← checkConnOwner ci ctx "Io.Conn.sendAll" with
    | some e =>
        k (.error e) ctx
        return
    | none => pure ()
    match ← ci.life.writeRefusal with
    | some e =>
        k (.error e) ctx
        return
    | none => pure ()
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.Conn.sendAll: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let route ← ci.awaitedRoute ctx
    match ← ci.joinPush ctx (resolveItem route cell (.error loopGoneError)) with
    | none => k (.error loopGoneError) ctx
    | some jp =>
      match ← registerOwned refusal ci .write ticket cell jp.push (deferred := jp.deferred) (route := route) with
      | .error e =>
          jp.cancel
          k (.error e) ctx
      | .ok () =>
        if (← npUvCtxWritevT ci.ctx ci.id chunks ticket) == 0 then
          withdraw ci.loop ci.id .write ticket
          jp.cancel
          k (.error (.userError "Io.Conn.sendAll: the loop refused a write submission")) ctx
        else
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => k (match r with
              | .ok .done => .ok ()
              | .ok _     => .error (.userError "Io.Conn.sendAll: the loop delivered a mismatched completion")
              | .error e  => .error e) ctx') ctx⟩

/-- **Send several buffers as one write.** One submission carrying every buffer, in order, so the peer reads one
segment: the buffers are written back to back inside one `uv_write`, which is both what the operation means and
what keeps Nagle out of it — two separate writes on a connection with unacknowledged data are two segments, and
the second waits on the peer's delayed ACK. A released loop keeps this operation's stopped-loop refusal;
a caller that reports its own closed identity uses `sendAllWithRefusal`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def sendAll (c : Conn) (chunks : Array ByteArray) : Task.EAsync IO.Error Unit :=
  sendAllWithRefusal c chunks stoppedLoopError

/-- What the lifecycle lock answered to a shutdown request: already closed, a stored failure, an existing
shared completion cell with its attempt generation to join, or a fresh attempt and cell this caller must
submit. -/
private inductive ShutdownPlan where
  | closed
  | failed (error : IO.Error)
  | joinCell (gen : Nat) (cell : Task.Join (Except IO.Error Result))
  | submit (gen : Nat) (cell : Task.Join (Except IO.Error Result))

/-- **Await the shared shutdown cell.** Every waiter registers on the same cell; the native completion settles
it once through the loop table. A native failure is stored as the lifecycle's terminal failure only when the
current in-flight attempt has this waiter's generation. -/
private def awaitShutdown (life : ConnLife) (gen : Nat) (cell : Task.Join (Except IO.Error Result))
    (k : Except IO.Error Unit → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit :=
  (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
    (fun r ctx' => do
      match r with
      | .ok .done => k (.ok ()) ctx'
      | .ok _ =>
          life.noteShutdownFailed gen (.userError "Io.Conn.shutdown: the loop delivered a mismatched completion")
          k (.error (.userError "Io.Conn.shutdown: the loop delivered a mismatched completion")) ctx'
      | .error error =>
          life.noteShutdownFailed gen error
          k (.error error) ctx') ctx

/-- **Shut the write side down.** The shim reports the shutdown's completion; the handle stays open until a
separate close, so the peer can still send and this end can still receive until that close. The operation is
idempotent after success: a repeated call joins the retained completion cell without a second native
submission. A connection closed through an accepted close submission refuses with `connClosedError`, and a
native failure is stored for later callers. Pre-submission refusals leave the shutdown retryable. A managed
process stdio connection and an adopted self-stdio connection are finish-incapable: `shutdown` refuses them with
`connFinishUnsupportedError` before any lifecycle-state change or native submission, so no native shutdown is
submitted and `Io.close`/`Io.closeWait` afterwards remains full release.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def shutdown (c : Conn) : Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let ci := c.toImpl
    match ← checkConnOwner ci ctx "Io.Conn.shutdown" with
    | some e =>
        k (.error e) ctx
        return
    | none => pure ()
    if !ci.finishCapable then
      k (.error connFinishUnsupportedError) ctx
      return
    let plan ← ci.life.state.atomically do
      let s ← get
      if s.closed then return ShutdownPlan.closed
      else
        match s.shutdown with
        | .failed error => return ShutdownPlan.failed error
        | .inFlight gen cell => return ShutdownPlan.joinCell gen cell
        | .open =>
            let cell ← liftM (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
            let gen := s.shutdownGen + 1
            set { s with shutdown := .inFlight gen cell, shutdownGen := gen }
            return ShutdownPlan.submit gen cell
    match plan with
    | .closed => k (.error connClosedError) ctx
    | .failed error => k (.error error) ctx
    | .joinCell gen cell => awaitShutdown ci.life gen cell k ctx
    | .submit gen cell =>
        let refuse : IO.Error → IO Unit := fun error => do
          ci.life.clearShutdown gen
          let _ ← Task.Join.resolveFirst? cell ctx.resumeShared (.error error)
          k (.error error) ctx
        let ticket ← match ← freshTicket with
          | some t => pure t
          | none =>
              refuse (.userError "Io.Conn.shutdown: the registration-ticket space is exhausted")
              return
        let route ← ci.awaitedRoute ctx
        match ← ci.joinPush ctx (resolveItem route cell (.error loopGoneError)) with
        | none =>
            refuse loopGoneError
            return
        | some jp =>
          match ← register ci.loop ci.id .shutdown ticket cell jp.push (deferred := jp.deferred) (route := route) with
          | .error e =>
              jp.cancel
              refuse e
              return
          | .ok () =>
            if (← npUvCtxShutdownT ci.ctx ci.id ticket) == 0 then
              withdraw ci.loop ci.id .shutdown ticket
              jp.cancel
              refuse (.userError "Io.Conn.shutdown: the loop refused a shutdown submission")
              return
            awaitShutdown ci.life gen cell k ctx⟩

/-- **Close and await the native close acknowledgement.** The shim's close callback is the point at which the
slot is released, so this distinction matters for a caller that reuses a slot or reports a clean close.

`refusal` is the failure reported when this connection's owning loop has been released — the transport's close
attempt uses it to record the runtime's canonical loop-gone outcome.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def closeWaitWithRefusal (c : Conn) (refusal : IO.Error) :
    Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let ci := c.toImpl
    match ← checkConnOwner ci ctx "Io.Conn.closeWait" with
    | some e =>
        k (.error e) ctx
        return
    | none => pure ()
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.Conn.closeWait: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let route ← ci.awaitedRoute ctx
    match ← ci.joinPush ctx (resolveItem route cell (.error loopGoneError)) with
    | none => k (.error loopGoneError) ctx
    | some jp =>
      match ← registerOwned refusal ci .close ticket cell jp.push (deferred := jp.deferred) (route := route) with
      | .error e =>
          jp.cancel
          k (.error e) ctx
      | .ok () =>
        if (← npUvCtxCloseT ci.ctx ci.id ticket) == 0 then
          withdraw ci.loop ci.id .close ticket
          jp.cancel
          k (.error (.userError "Io.Conn.closeWait: the loop refused a close submission")) ctx
        else
          ci.noteClosed
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => k (match r with
              | .ok .done => .ok ()
              | .ok _     => .error (.userError "Io.Conn.closeWait: the loop delivered a mismatched completion")
              | .error e  => .error e) ctx') ctx⟩

/-- **Close and await the native close acknowledgement.** The shim's close callback is the point at which the
slot is released, so this distinction matters for a caller that reuses a slot or reports a clean close. A
released loop keeps this operation's stopped-loop refusal; a caller that needs its own closed identity
uses `closeWaitWithRefusal`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def closeWait (c : Conn) : Task.EAsync IO.Error Unit :=
  closeWaitWithRefusal c stoppedLoopError

/-- **Close the connection's handle**: submit the close so the socket's native close can run. This is a
submission rather than an awaited operation: it returns once the loop has accepted the close, without waiting
for the native close acknowledgement, for the socket to retire, or for the shim's slot to come back. A caller
that needs those to have happened awaits `closeWait`, whose completion is the native close acknowledgement.

When a close submission is accepted while the native slot still identifies this same connection, the shim's
`SUB_CLOSE` handling checks `uv_is_closing`; if it is already true, it treats the accepted submission as a no-op.
A refusal occurs before this check and is not covered by the no-op. This does not cover a retained `Conn` after
the slot is released and reused.

The call raises when the shim refuses the submission; a nonzero context can refuse because it is stopping, and
any context may refuse for a full queue or gone loop.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close (c : Conn) : IO Unit := do
  let ci := c.toImpl
  if (← npUvCtxCloseT ci.ctx ci.id 0) == 0 then
    throw (IO.userError "Io.close: the shim refused to close the connection")
  ci.noteClosed

/-- **Apply the calling thread's loop's queued submissions and run one non-blocking iteration.** A single-carrier
`Runtime.run` makes the caller the owner of a carrier loop, so an explicit driver inside its program must reach
the same context that program's sockets do. A thread with no loop keeps the default context, which is the pump
thread's shape and the unchanged legacy path; that path takes the default context's driver lease, re-entering
when the calling thread already holds it (a `blockOnIo` driver does).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvRunNowait : IO UInt32 := do
  match ← currentCarrierLoop? with
  | some l => npUvCtxRunNowait l.nativeHandle
  | none   => withDefaultLease npUvRunNowaitDefault

/-- **Submit an outbound IPv4 connect on the calling thread's own loop** when it has one, and on the default
context otherwise. A carrier's connections live in its own shim context, so a submission made from the carrier
thread joins that context's queue: a raw connect from the same step and the connection's close then contend for
one submission queue. A thread with no carrier loop keeps the default context, which is the unchanged legacy
path.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvConnect (addr port token timeout : UInt32) : IO UInt32 := do
  match ← currentCarrierLoop? with
  | some l => npUvCtxConnect l.nativeHandle addr port token timeout
  | none   => npUvConnectDefault addr port token timeout

/-- The spawn ABI's none sentinel: the shim creates its pipe for that standard channel. -/
private def noStdioFd : UInt32 := 0xFFFFFFFF

/-- Encode an optional caller-owned stdio descriptor for the spawn ABI. -/
private def stdioFdWord : Option Nat → UInt32
  | none => noStdioFd
  | some fd => fd.toUInt32

/-- How a spawn's atomic registration and native submission finished. -/
private inductive ProcessSpawnSubmit where
  | submitted
  | cancelled
  | refused (e : IO.Error)

/-- **Launch one child process.** The calling carrier's own loop is used when the thread has one, and the
default context otherwise, exactly as `npUvConnect` selects it; the completion is dispatched by the loop that
received the submission and parks in that loop's table. The owner-keyed `.spawn` parked entry, the pending-spawn
record and the native submission are one table critical section, so a cancellation either withdraws the entry
before the submission or sees it and later cleans up the child. The submission is queued for loop dispatch; the caller neither runs `uv_spawn` inline nor blocks; the loop-driving thread executes it. A native launch failure is returned as a value (`Except` of the
libuv status and the requested executable); a registration or submission refusal stays on `IO.Error`. The
termination state created here travels in the pending-spawn record, so an exit that arrives before the launch's
own result still finds it; a successful child stays awaiting delivery until its continuation claims caller
ownership under the table lock just before handing out the `Process` handle.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def processSpawn (file : String) (args : Array String) (cwd : String)
    (env : Option (Array String))
    (stdinFd stdoutFd stderrFd : Option Nat) :
    Task.EAsync IO.Error (Except (Int × String) ProcessHandle) :=
  ⟨fun k ctx => do
    let (table, loopCtx) ← clientLoopForCaller
    -- The loop id a listener records for its connections: the carrier thread bound to the loop that ran the
    -- launch, read from the loop itself so it matches `Listener.acceptedLoopId?` even though the result
    -- continuation can resume on another executor worker.
    let acceptedLoop ←
      if loopCtx == 0 then pure (none : Option Nat)
      else
        match ← carrierLoopForCtx? loopCtx with
        | some l => l.ownerTid?
        | none => pure none
    let owner := ctx.cancel
    let token ← match ← freshProcessToken with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.Process.spawn: the spawn-token space is exhausted")) ctx
          return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.Process.spawn: the registration-ticket space is exhausted")) ctx
          return
    let waits ← ProcessWaits.new
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let push := ctx.resumeShared
    let hasEnv : UInt32 := match env with
      | some _ => 1
      | none   => 0
    let submit : ProcessSpawnSubmit ← table.atomically do
      let t ← get
      if t.stopped then
        return .refused stoppedLoopError
      if ← owner.isSet then
        return .cancelled
      let entry : Parked :=
        { conn := token, op := .spawn, ticket := ticket, cell := cell, push := push,
          owner := some owner, route := fun _ it => push it }
      set { t with
        parked := t.parked ++ [entry],
        pendingSpawns := { token := token, waits := waits } :: t.pendingSpawns }
      let queued ← npUvCtxProcessSpawnT loopCtx file args cwd (env.getD #[])
        (stdioFdWord stdinFd) (stdioFdWord stdoutFd) (stdioFdWord stderrFd) hasEnv token ticket
      if queued == 0 then
        let t' ← get
        let (_, t'') := t'.takeWhere
          (fun p => p.op == .spawn && p.conn == token && p.ticket == ticket)
        set { t'' with
          pendingSpawns := t''.pendingSpawns.filter (fun p => p.token != token) }
        return .refused (.userError "Io.Process.spawn: the loop refused the spawn submission")
      else
        return .submitted
    match submit with
    | .cancelled => pure ()
    | .refused e => k (.error e) ctx
    | .submitted =>
        (Task.Async.await
          (show Task.Task (Except IO.Error Result) from ⟨cell, owner⟩)).step
          (fun r ctx' => do
            match r with
            | .ok (.spawned id pid stdinId stdoutId stderrId) =>
                let canConstruct ← preClaimSpawnDelivery table id owner
                if !canConstruct then
                  let _ ← tryCleanupKill loopCtx table id
                  pure ()
                else
                  let built : Except IO.Error ProcessHandle ←
                    try
                      let stdinC ← connOfSlot stdinId table loopCtx acceptedLoop (finishCapable := false)
                      let stdoutC ← connOfSlot stdoutId table loopCtx acceptedLoop (finishCapable := false)
                      let stderrC ← connOfSlot stderrId table loopCtx acceptedLoop (finishCapable := false)
                      let handle := ProcessHandle.ofImpl
                        { id := id, pid := pid, ctx := loopCtx, table := table, waits := waits,
                          stdinC := stdinC, stdoutC := stdoutC, stderrC := stderrC }
                      pure (.ok handle)
                    catch e =>
                      pure (.error e)
                  match built with
                  | .ok handle =>
                      let deliver ← claimSpawnDelivery table id owner
                      if deliver then
                        spawnDeliveryGatePark
                        k (.ok (.ok handle)) ctx'
                      else
                        let _ ← tryCleanupKill loopCtx table id
                        pure ()
                  | .error e =>
                      markSpawnCleanup table id
                      let _ ← tryCleanupKill loopCtx table id
                      if ← owner.isSet then
                        pure ()
                      else
                        k (.error e) ctx'
            | .ok (.spawnFailed status) => k (.ok (.error (status, file))) ctx'
            | .ok _ =>
                k (.error (.userError
                  "Io.Process.spawn: the loop delivered a mismatched completion")) ctx'
            | .error e => k (.error e) ctx') ctx⟩

/-- The pinned-spawn refusal for a step missing the owner-wake or owner-stop capability. -/
def spawnPinnedNoOwnerMessage : String :=
  "Process.spawnPinned: pinned spawn requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"

/-- The pinned-spawn refusal when the recorded firing identity names a different lane than `Ctx.ownerStop`. -/
def spawnPinnedLaneMismatchMessage : String :=
  "Process.spawnPinned: pinned spawn requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane; run the spawn on the lane whose Ctx.ownerStop the step carries"

/-- The pinned-spawn refusal when the step carries no recorded current lane identity. -/
def spawnPinnedNoLaneIdentityMessage : String :=
  "Process.spawnPinned: pinned spawn requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none; call it from a runtime step on an executor lane instead of a synthetic context"

/-- The pinned-spawn refusal when the calling thread owns no registered carrier loop. -/
def spawnPinnedNoLoopMessage : String :=
  "Process.spawnPinned: pinned spawn requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn"

/-- The pinned-spawn refusal when the 32-bit spawn-token space is exhausted. -/
def spawnPinnedNoTokenMessage : String :=
  "Process.spawnPinned: no spawn token could be minted because the 32-bit spawn-token space is exhausted; wait for in-flight spawns to settle before retrying"

/-- The pinned-spawn refusal when the 64-bit registration-ticket space is exhausted. -/
def spawnPinnedNoTicketMessage : String :=
  "Process.spawnPinned: no registration ticket could be minted because the 64-bit registration-ticket space is exhausted; wait for in-flight operations to settle before retrying"

/-- The pinned-spawn refusal when the loop delivered a mismatched completion. -/
def spawnPinnedMismatchedCompletionMessage : String :=
  "Process.spawnPinned: the loop delivered a mismatched completion; no process handle was produced; retry the spawn on a live loop"

/-- **Launch one child process pinned to the calling step's owner lane.** The launch requires the step's
owner-route capability: the step must carry `Ctx.ownerWake?` and `Ctx.ownerStop`, and its current firing
identity must match the settlement capability's lane (`Ctx.matchesCurrentOwnerStop = some true`,
`Ctx.currentOwnerLane? = some (token, index)`); a step without that capability is refused with the
missing-owner-capability precondition. A pinned spawn has no default context, so a thread with no carrier loop is
refused too. The spawn token, ticket, `ProcessWaits`, `Task.Join` cell, table critical section with
`pendingSpawns` and native `npUvCtxProcessSpawnT` are the unpinned launch machinery; only the parking, the
stdio connections and their delivery routes are pinned.

The one-shot `Sched.Executor.OwnerStop` settlement is registered before the parked entry can exist, so the
stop section and the launch completion settle the parked cell exactly once. The parked entry still records
`owner := some owner`, so task cancellation withdraws it on the same shared path and the child stays
cleanup-only, SIGKILL-attempted and tracked until reap; cancellation shares the unpinned commit-point
semantics: from the instant the delivery claim returns true with the completed-settlement reservation held,
a later cancellation loses and the caller receives the handle, and a cancellation that finalizes before the
claim returns true leaves any live child cleanup-owned and the caller sees cancellation. On a successful
launch the three stdio ends are built `pinned` with the owner identity record and their pinned delivery routes
are published through `Conn.setDelivery` before the handle is returned; the handle carries the same owner
identity for its termination wake. **Entry-form classification:** loop-required — the step's owner-route capability and the calling thread's registered carrier loop are preconditions, refused locally when absent; see `docs/interface.md` §8. The handle carries the same owner identity for its termination wake.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def processSpawnPinned (file : String) (args : Array String) (cwd : String)
    (env : Option (Array String)) :
    Task.EAsync IO.Error (Except (Int × String) ProcessHandle) :=
  ⟨fun k ctx => do
    let (execToken, ownerIdx, wake, stopCap) ←
      match ctx.ownerWake?, ctx.ownerStop with
      | some wake, some stopCap =>
          let laneMatch ← ctx.matchesCurrentOwnerStop stopCap
          match laneMatch, ctx.currentOwnerLane? with
          | some true, some (token, index) => pure (token, index, wake, stopCap)
          | some false, _ =>
              k (.error (.userError spawnPinnedLaneMismatchMessage)) ctx
              return
          | _, _ =>
              k (.error (.userError spawnPinnedNoLaneIdentityMessage)) ctx
              return
      | _, _ =>
          k (.error (.userError spawnPinnedNoOwnerMessage)) ctx
          return
    match ← currentCarrierLoop? with
    | none =>
        k (.error (.userError spawnPinnedNoLoopMessage)) ctx
        return
    | some _ => pure ()
    let (table, loopCtx) ← clientLoopForCaller
    let owner := ctx.cancel
    let token ← match ← freshProcessToken with
      | some t => pure t
      | none =>
          k (.error (.userError spawnPinnedNoTokenMessage)) ctx
          return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError spawnPinnedNoTicketMessage)) ctx
          return
    let waits ← ProcessWaits.newPinned wake
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let some stopId ← Sched.Executor.OwnerStop.register stopCap
        (resolveItem ctx.routeAt cell (.error loopGoneError)) | k (.error loopGoneError) ctx
    let commit : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
      match ← ctx.matchesCurrentOwnerStop stopCap with
      | some true => fun id it => Sched.Executor.OwnerStop.commitOwner stopCap id it
      | _         => fun id it => Sched.Executor.OwnerStop.commit stopCap id it
    let push : Task.Item → BaseIO Unit := fun it => do
      let _ ← commit stopId it
      pure ()
    let hasEnv : UInt32 := match env with
      | some _ => 1
      | none   => 0
    let submit : ProcessSpawnSubmit ← table.atomically do
      let t ← get
      if t.stopped then
        return .refused stoppedLoopError
      if ← owner.isSet then
        return .cancelled
      let entry : Parked :=
        { conn := token, op := .spawn, ticket := ticket, cell := cell, push := push,
          owner := some owner, deferred := true, route := ctx.routeAt }
      set { t with
        parked := t.parked ++ [entry],
        pendingSpawns := { token := token, waits := waits,
                           retire := some (Sched.Executor.OwnerStop.cancel stopCap stopId) }
          :: t.pendingSpawns }
      let queued ← npUvCtxProcessSpawnT loopCtx file args cwd (env.getD #[])
        noStdioFd noStdioFd noStdioFd hasEnv token ticket
      if queued == 0 then
        let t' ← get
        let (_, t'') := t'.takeWhere
          (fun p => p.op == .spawn && p.conn == token && p.ticket == ticket)
        set { t'' with
          pendingSpawns := t''.pendingSpawns.filter (fun p => p.token != token) }
        return .refused (.userError "Process.spawnPinned: the loop refused the spawn submission")
      else
        return .submitted
    match submit with
    | .cancelled =>
        Sched.Executor.OwnerStop.cancel stopCap stopId
        pure ()
    | .refused e =>
        Sched.Executor.OwnerStop.cancel stopCap stopId
        k (.error e) ctx
    | .submitted =>
        (Task.Async.await
          (show Task.Task (Except IO.Error Result) from ⟨cell, owner⟩)).step
          (fun r ctx' => do
            match r with
            | .ok (.spawned id pid stdinId stdoutId stderrId) =>
                let canConstruct ← preClaimSpawnDelivery table id owner
                if !canConstruct then
                  let _ ← tryCleanupKill loopCtx table id
                  pure ()
                else
                  let built : Except IO.Error ProcessHandle ←
                    try
                      let stdinC ← connOf stdinId table loopCtx (pinned := true)
                        (owner := some (execToken, ownerIdx)) (finishCapable := false)
                      let stdoutC ← connOf stdoutId table loopCtx (pinned := true)
                        (owner := some (execToken, ownerIdx)) (finishCapable := false)
                      let stderrC ← connOf stderrId table loopCtx (pinned := true)
                        (owner := some (execToken, ownerIdx)) (finishCapable := false)
                      let route := discardAdmission wake
                      let ownerRoute := ownerLegRoute wake (ctx.routeAt ownerIdx)
                      let stopPush : Task.Item → BaseIO Sched.Executor.PinnedAdmission := fun it => do
                        match ← Sched.Executor.OwnerStop.register stopCap it with
                        | some _ => return .accepted
                        | none   => return .refused
                      Conn.setDelivery stdinC ownerRoute route (some wake) (some stopPush) (some stopCap)
                      Conn.setDelivery stdoutC ownerRoute route (some wake) (some stopPush) (some stopCap)
                      Conn.setDelivery stderrC ownerRoute route (some wake) (some stopPush) (some stopCap)
                      let handle := ProcessHandle.ofImpl
                        { id := id, pid := pid, ctx := loopCtx, table := table, waits := waits,
                          stdinC := some stdinC, stdoutC := some stdoutC, stderrC := some stderrC,
                          owner := some (execToken, ownerIdx) }
                      pure (.ok handle)
                    catch e =>
                      pure (.error e)
                  match built with
                  | .ok handle =>
                      let deliver ← claimSpawnDelivery table id owner
                      if deliver then
                        k (.ok (.ok handle)) ctx'
                      else
                        let _ ← tryCleanupKill loopCtx table id
                        pure ()
                  | .error e =>
                      markSpawnCleanup table id
                      let _ ← tryCleanupKill loopCtx table id
                      if ← owner.isSet then
                        pure ()
                      else
                        k (.error e) ctx'
            | .ok (.spawnFailed status) => k (.ok (.error (status, file))) ctx'
            | .ok _ =>
                k (.error (.userError spawnPinnedMismatchedCompletionMessage)) ctx'
            | .error e => k (.error e) ctx') ctx⟩

/-- The refusal self-stdio adoption reports when the calling thread owns no registered carrier loop. It has its
own voice distinct from `affinityNoCarrierMessage`; `isAffinityNoCarrier` accepts both so callers that classify
adoption refusals keep the same predicate. -/
def selfStdioNoCarrierMessage : String :=
  "Io.selfStdio: adoption requires the calling thread's registered carrier loop; the thread owns none; run inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn (plain Runtime.run provides one only for its own fresh branch's lifetime)"

/-- The `IO.Error` form of `selfStdioNoCarrierMessage`. -/
def selfStdioNoCarrierError : IO.Error := .userError selfStdioNoCarrierMessage

/-- The refusal self-stdio adoption reports when the standard descriptor could not be duplicated. `fd` is the
standard descriptor and `e` the native duplicate failure; the real descriptor was left untouched. -/
def selfStdioDuplicateMessage (fd : Nat) (e : String) : String :=
  s!"Io.selfStdio: could not duplicate standard descriptor {fd} for adoption: {e}; the descriptor was left untouched; run adoption where standard descriptors can be duplicated"

/-- Duplicate standard descriptor `fd` for adoption. The exported shim function raises a native duplicate
failure as an `IO.Error`; the returned descriptor is the only one the adoption owns and the original descriptor
stays with the process. -/
@[extern "np_uv_stdio_dup"] private opaque npUvStdioDup (fd : UInt32) : IO UInt32

/-- The lock guarding the adopted self-stdout connection (`fd 1`). The cell stays `none` until the entry is
first called, so a program that never adopts performs no duplicate and no native adoption. On success it holds
the singleton connection every later call returns; on refusal it stays `none`. The real descriptor 1 is owned by
the process and is never handed to `adoptPipe` or closed by the runtime, while the duplicate adopted from it is
owned by the adoption (its native handle closes it, or `adoptPipe`'s refusal paths close it) and is never lost
unaccounted. Adopting sets the shared open file description nonblocking, so the flag applies process-wide to
the real channel for programs that adopt. -/
private initialize selfStdoutCell : Std.Mutex (Option Conn) ← Std.Mutex.new none

/-- The lock guarding the adopted self-stdin connection (`fd 0`). The cell stays `none` until the entry is
first called, so a program that never adopts performs no duplicate and no native adoption. On success it holds
the singleton connection every later call returns; on refusal it stays `none`. The real descriptor 0 is owned by
the process and is never handed to `adoptPipe` or closed by the runtime, while the duplicate adopted from it is
owned by the adoption (its native handle closes it, or `adoptPipe`'s refusal paths close it) and is never lost
unaccounted. Adopting sets the shared open file description nonblocking, so the flag applies process-wide to
the real channel for programs that adopt. -/
private initialize selfStdinCell : Std.Mutex (Option Conn) ← Std.Mutex.new none

/-- The lock guarding the adopted self-stderr connection (`fd 2`). The cell stays `none` until the entry is
first called, so a program that never adopts performs no duplicate and no native adoption. On success it holds
the singleton connection every later call returns; on refusal it stays `none`. The real descriptor 2 is owned by
the process and is never handed to `adoptPipe` or closed by the runtime, while the duplicate adopted from it is
owned by the adoption (its native handle closes it, or `adoptPipe`'s refusal paths close it) and is never lost
unaccounted. Adopting sets the shared open file description nonblocking, so the flag applies process-wide to
the real channel for programs that adopt. -/
private initialize selfStderrCell : Std.Mutex (Option Conn) ← Std.Mutex.new none

/-- **Adopt one standard descriptor on the calling thread's own carrier loop.** Internal runtime plumbing used by
the public self-stdio surface in `LeanIn.Runtime` (`LeanIn/Runtime/Net.lean`); not a supported consumer entry
and has no stability promise. The first call resolves
`currentCarrierLoop?`; a thread with no carrier loop receives the self-stdio adoption no-carrier refusal (still
matched by `isAffinityNoCarrier`) and nothing is duplicated or adopted. Otherwise the real descriptor is duplicated through `npUvStdioDup` and only the
duplicate is handed to `adoptPipe`, which adopts it as a connection on that loop through the existing
`SUB_PIPE_OPEN` path. The cell stores the returned connection; every later call returns the stored connection
without a further duplicate or adoption.

Ownership: the real descriptor `fd` (`0`, `1` or `2`) belongs to the process. It is never handed to `adoptPipe`
and never closed by the runtime. The duplicate belongs to the adoption from the moment it is created: `adoptPipe`'s
pre-submit refusal paths close it, a refused or failed native submission releases it in the shim, and a
successful adoption's native handle owns it until close or loop teardown. This entry closes the duplicate only
when a concurrent first use lost to a connection another call already stored; on every refusal path it does not
close it again, and the cell stays `none` with the real descriptor untouched.

A successful adoption opens the duplicate with `uv_pipe_open`, which sets the descriptor nonblocking; `dup`
shares the open file description, so the standard channel is nonblocking for the whole process from then on.
This boundary is inherent to async adoption and affects only programs that adopt a self end. -/
private def adoptSelfStdio (fd : UInt32) (cell : Std.Mutex (Option Conn)) :
    Task.EAsync IO.Error Conn :=
  ⟨fun k ctx => do
    match ← cell.atomically do pure (← get) with
    | some conn => k (.ok conn) ctx
    | none =>
      match ← currentCarrierLoop? with
      | none => k (.error selfStdioNoCarrierError) ctx
      | some loop =>
        let dupResult : Except IO.Error UInt32 ←
          try
            pure (.ok (← npUvStdioDup fd))
          catch e =>
            pure (.error e)
        match dupResult with
        | .error e =>
            k (.error (.userError (selfStdioDuplicateMessage fd.toNat (toString e)))) ctx
        | .ok dup =>
            (adoptPipe dup loop (finishCapable := false)).step (fun r ctx' => do
              match r with
              | .error e =>
                  -- The duplicate is already released: adoptPipe closes it on every pre-submit refusal and the
                  -- shim releases it on a refused or failed native submission. The entry closes nothing here,
                  -- so no refusal path double-closes, and the real descriptor stays untouched.
                  k (.error e) ctx'
              | .ok conn =>
                  let stored? ← cell.atomically do
                    match ← get with
                    | some existing => pure (some existing)
                    | none =>
                        set (some conn)
                        pure (none : Option Conn)
                  match stored? with
                  | none => k (.ok conn) ctx'
                  | some existing =>
                      -- A concurrent first use stored its connection first. Release this redundant duplicate
                      -- adoption (never the real descriptor) and hand every caller the stored connection.
                      let closeResult : Except IO.Error Unit ←
                        try
                          close conn
                          pure (.ok ())
                        catch e =>
                          pure (.error e)
                      match closeResult with
                      | .ok () => k (.ok existing) ctx'
                      | .error e => k (.error e) ctx') ctx⟩

/-- Internal runtime plumbing used by the public self-stdio surface in `LeanIn.Runtime`
(`LeanIn/Runtime/Net.lean`); not a supported consumer entry and has no stability promise. Adopts the process's
own stdout (`fd 1`) lazily through its singleton cell.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def selfStdoutEntry : Task.EAsync IO.Error Conn := adoptSelfStdio 1 selfStdoutCell

/-- Internal runtime plumbing used by the public self-stdio surface in `LeanIn.Runtime`
(`LeanIn/Runtime/Net.lean`); not a supported consumer entry and has no stability promise. Adopts the process's
own stdin (`fd 0`) lazily through its singleton cell.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def selfStdinEntry : Task.EAsync IO.Error Conn := adoptSelfStdio 0 selfStdinCell

/-- Internal runtime plumbing used by the public self-stdio surface in `LeanIn.Runtime`
(`LeanIn/Runtime/Net.lean`); not a supported consumer entry and has no stability promise. Adopts the process's
own stderr (`fd 2`) lazily through its singleton cell.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def selfStderrEntry : Task.EAsync IO.Error Conn := adoptSelfStdio 2 selfStderrCell

/-- **Await a child's termination.** The wait registers its own context and route with the process identity,
so the loop's exit event settles it on the waiting computation's executor, including a wait from another
executor than the launch's. The termination state was created with the launch and retains the terminal result,
so a waiter that arrives after the child has already exited still sees the typed result instead of missing the
event. For a born-pinned process the waiter's delivery takes the owner lane's pinned route recorded at launch
(wheel-waking the child's native context after an accepted enqueue), rather than the registering step's shared
route; an unpinned process keeps the shared route.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def processWait (h : ProcessHandle) : Task.EAsync IO.Error ProcessTermination :=
  let impl := ProcessHandle.toImpl h
  ⟨fun k ctx => impl.waits.register impl.ctx impl.owner ctx k⟩

/-- **Signal a child process.** The submission names the process by its generation-bearing identity, so the
loop's own thread touches the handle; a child that has already exited or whose handle is closing is refused with
`ESRCH` rather than signalled by a possibly reused pid. The completion is awaited so a caller that records a
successful kill has one.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def processKill (h : ProcessHandle) (signal : UInt32) : Task.EAsync IO.Error Unit :=
  let impl := ProcessHandle.toImpl h
  ⟨fun k ctx => do
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.Process.kill: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← register impl.table impl.id .kill ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let queued ← npUvCtxProcessKillT impl.ctx impl.id signal ticket
        if queued == 0 then
          withdraw impl.table impl.id .kill ticket
          k (.error (.userError "Io.Process.kill: the loop refused the kill submission")) ctx
        else
          (Task.Async.await
            (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => match r with
              | .ok .done => k (.ok ()) ctx'
              | .ok _ =>
                  k (.error (.userError
                    "Io.Process.kill: the loop delivered a mismatched completion")) ctx'
              | .error e => k (.error e) ctx') ctx⟩

/-! ## UDP datagram client endpoints

An opaque datagram endpoint names its shim handle, the loop context that owns it and that loop's table. `udpBind`
opens one on the calling thread's loop (or the default context), and the endpoint's operations submit to the
context that owns it so an operation issued from another carrier still reaches that loop. Each operation parks
in the owning loop's table and is settled by the ticketed UDP completion events dispatched above. -/

/-- One received datagram as the runtime reports it: the caller-bounded payload, the sender's source address,
the sender's actual datagram size and whether bytes were dropped. -/
structure UdpDatagram where
  payload : ByteArray
  source : Std.Net.SocketAddress
  datagramSize : Nat
  truncated : Bool

private structure UdpSocketImpl where
  /-- The shim's generation-bearing datagram handle id. -/
  id : UInt32
  /-- The native shim context that owns the datagram handle. -/
  ctx : UInt64
  /-- The loop table the handle's operations park in. -/
  table : TableRef
  /-- The endpoint the handle is bound to, recorded when the bind completed. -/
  localAddr : Std.Net.SocketAddress

namespace UdpSocket

/-- The private spec pattern: the public type has no eliminator, so a caller cannot forge or read a handle. -/
private structure Spec where
  ty : Type
  ofImpl : UdpSocketImpl → ty
  toImpl : ty → UdpSocketImpl

private def specImpl : Spec where
  ty := UdpSocketImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end UdpSocket

/-- **A bound UDP datagram endpoint** owned by a runtime loop. Its representation is private; the operations
below are the only way to use it. -/
def UdpSocket : Type := (UdpSocket.spec).ty

private def UdpSocket.ofImpl (s : UdpSocketImpl) : UdpSocket := (UdpSocket.spec).ofImpl s
private def UdpSocket.toImpl (s : UdpSocket) : UdpSocketImpl := (UdpSocket.spec).toImpl s

/-- The endpoint this socket is bound to. -/
def UdpSocket.localAddr (s : UdpSocket) : Std.Net.SocketAddress := (UdpSocket.toImpl s).localAddr

/-- Encode a socket address for the datagram bindings: family 4 with four address bytes or family 6 with
sixteen, and the port. -/
private def udpAddrWire (a : Std.Net.SocketAddress) : UInt32 × ByteArray × UInt32 :=
  match a with
  | .v4 x => (4, ByteArray.mk x.addr.octets.toArray, x.port.toUInt32)
  | .v6 x => (6, ipv6Wire x.addr, x.port.toUInt32)

/-- Park a datagram operation in the table of the loop that owns it, refusing with the loop-gone error when a
carrier loop that owns the handle has been released. -/
private def udpRegister (table : TableRef) (ctx : UInt64) (conn : UInt32) (op : Op)
    (ticket : UInt64) (cell : Task.Join (Except IO.Error Result))
    (push : Task.Item → BaseIO Unit) : IO (Except IO.Error Unit) := do
  if ctx == 0 then
    register table conn op ticket cell push
  else
    match ← carrierLoopForCtx? ctx with
    | none => pure (.error loopGoneError)
    | some _ => parkUnlessStopped loopGoneError table conn op ticket cell push

/-- **Bind a UDP datagram socket** to `addr` on the calling thread's loop (or the default context) and return
the endpoint with the exact address the kernel bound. A failed bind is an `IO.Error` naming the native cause.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def udpBind (addr : Std.Net.SocketAddress) : Task.EAsync IO.Error UdpSocket :=
  ⟨fun k ctx => do
    let (table, loopCtx) ← clientLoopForCaller
    let token ← connectNext.modifyGet fun n => (n, n + 1)
    if token == 0 then
      k (.error (.userError "Io.udpBind: the bind-token space is exhausted")) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.udpBind: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← udpRegister table loopCtx token .udpBind ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let (family, bytes, port) := udpAddrWire addr
        let submitted ← npUvUdpBind family bytes port token ticket
        if submitted == 0 then
          withdraw table token .udpBind ticket
          k (.error (.userError "Io.udpBind: the loop refused a datagram bind submission")) ctx
        else
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => do
              let out ← match r with
                | .ok (.accepted id) =>
                    let packed ← npUvUdpBound loopCtx id
                    match unpackSockAddr packed with
                    | some localAddr =>
                        pure (.ok (UdpSocket.ofImpl
                          { id := id, ctx := loopCtx, table := table, localAddr := localAddr }))
                    | none =>
                        pure (.error (.userError
                          "Io.udpBind: the shim returned an unreadable bound address"))
                | .ok (.udpFailure status) =>
                    let e ← libuvError "Io.udpBind: a datagram bind failed" status
                    pure (.error e)
                | .ok _ =>
                    pure (.error (.userError "Io.udpBind: the loop delivered a mismatched completion"))
                | .error e => pure (.error e)
              k out ctx') ctx⟩

/-- **Send one datagram** to `target`, completing when the native submission reports its status. A failed send
is an `IO.Error` naming the native cause.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def UdpSocket.sendTo (s : UdpSocket) (payload : ByteArray) (target : Std.Net.SocketAddress) :
    Task.EAsync IO.Error Unit :=
  let impl := UdpSocket.toImpl s
  ⟨fun k ctx => do
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.UdpSocket.sendTo: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← udpRegister impl.table impl.ctx impl.id .udpSend ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let (family, bytes, port) := udpAddrWire target
        let submitted ← npUvUdpSendT impl.ctx impl.id payload family bytes port ticket
        if submitted == 0 then
          withdraw impl.table impl.id .udpSend ticket
          k (.error (.userError "Io.UdpSocket.sendTo: the loop refused a datagram send submission")) ctx
        else
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => match r with
              | .ok .done => k (.ok ()) ctx'
              | .ok _ =>
                  k (.error (.userError
                    "Io.UdpSocket.sendTo: the loop delivered a mismatched completion")) ctx'
              | .error e => k (.error e) ctx') ctx⟩

/-- **Receive one datagram**, bounded by `maxSize`, or `none` when the armed receive is settled by a close.
A failed receive is an `IO.Error` naming the native cause.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def UdpSocket.recvFrom (s : UdpSocket) (maxSize : Nat) :
    Task.EAsync IO.Error (Option UdpDatagram) :=
  let impl := UdpSocket.toImpl s
  ⟨fun k ctx => do
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.UdpSocket.recvFrom: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← udpRegister impl.table impl.ctx impl.id .udpRecv ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let submitted ← npUvUdpRecvT impl.ctx impl.id maxSize.toUInt64 ticket
        if submitted == 0 then
          withdraw impl.table impl.id .udpRecv ticket
          k (.error (.userError "Io.UdpSocket.recvFrom: the loop refused a datagram receive submission")) ctx
        else
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => do
              let out ← match r with
                | .ok (.datagram payload source datagramSize truncated) =>
                    pure (.ok (some { payload := payload, source := source,
                                      datagramSize := datagramSize, truncated := truncated }))
                | .ok .recvClosed => pure (.ok (none : Option UdpDatagram))
                | .ok _ =>
                    pure (.error (.userError
                      "Io.UdpSocket.recvFrom: the loop delivered a mismatched completion"))
                | .error e => pure (.error e)
              k out ctx') ctx⟩

/-- **Close a UDP datagram socket**, awaiting the native close acknowledgement. An armed receive is settled as
`none` before the close completes.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def UdpSocket.close (s : UdpSocket) : Task.EAsync IO.Error Unit :=
  let impl := UdpSocket.toImpl s
  ⟨fun k ctx => do
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "Io.UdpSocket.close: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← udpRegister impl.table impl.ctx impl.id .udpClose ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let submitted ← npUvUdpCloseT impl.ctx impl.id ticket
        if submitted == 0 then
          withdraw impl.table impl.id .udpClose ticket
          k (.error (.userError "Io.UdpSocket.close: the loop refused a datagram close submission")) ctx
        else
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => match r with
              | .ok .done => k (.ok ()) ctx'
              | .ok _ =>
                  k (.error (.userError
                    "Io.UdpSocket.close: the loop delivered a mismatched completion")) ctx'
              | .error e => k (.error e) ctx') ctx⟩

/-! ## Generic pollable descriptor sources (`IoSource`)

An opaque source names a generic pollable descriptor registered on one runtime loop. `IoSource.adopt` transfers
ownership of the descriptor to the runtime and `IoSource.register` borrows it; both bind to the calling thread's
loop (or the default context), set the descriptor nonblocking on its shared open-file-description, and carry at
most one outstanding wait, read or write. A one-shot readiness wait, read or write is parked in the owning loop's
table and settled by the ticketed source completion events dispatched above. -/

private structure IoSourceImpl where
  /-- The shim's generation-bearing source id. -/
  id : UInt32
  /-- The native shim context that owns the source. -/
  ctx : UInt64
  /-- The loop table the source's operations park in. -/
  table : TableRef
  /-- How the descriptor is owned. -/
  ownership : FdOwnership
  /-- The descriptor number the source was opened from. -/
  fd : Nat
  /-- 0 open, 1 closing, 2 closed. -/
  state : Std.Mutex Nat

namespace IoSource

/-- The private spec pattern: the public type has no eliminator, so a caller cannot forge or read a source. -/
private structure Spec where
  ty : Type
  ofImpl : IoSourceImpl → ty
  toImpl : ty → IoSourceImpl

private def specImpl : Spec where
  ty := IoSourceImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end IoSource

/-- **A pollable descriptor source** owned by a runtime loop. Its representation is private; the operations
below are the only way to use it. -/
def IoSource : Type := (IoSource.spec).ty

private def IoSource.ofImpl (s : IoSourceImpl) : IoSource := (IoSource.spec).ofImpl s
private def IoSource.toImpl (s : IoSource) : IoSourceImpl := (IoSource.spec).toImpl s

/-- **The largest single read request**, 4 MiB (4194304 bytes). A read size of zero or above this bound is refused
locally before any submission. -/
def IoSource.maxReadSize : Nat := 4194304

private def IoSourceImpl.phase (impl : IoSourceImpl) : IO Nat :=
  impl.state.atomically do pure (← get)

private def validateSourceFd (what : String) (fd : Nat) : Except IO.Error UInt32 :=
  if fd >= 2 ^ 31 then
    .error (.userError s!"{what}: invalid file descriptor")
  else
    .ok fd.toUInt32

/-- Wake the registered carrier loop that owns `ctx` when the caller is not that loop's own carrier: the shim's
native submission wake ends only the native poll, while `wakeCarrierLoop` also invokes the loop's installed owner
wake for a carrier parked on the executor condition variable. The default context (`ctx == 0`) and a submission
from the source's own carrier need no extra wake. -/
private def wakeSourceOwnerIfForeign (ctx : UInt64) : IO Unit := do
  if ctx == 0 then return
  match ← currentCarrierLoop? with
  | some current =>
      if current.nativeHandle == ctx then return
  | none => pure ()
  match ← carrierLoopForCtx? ctx with
  | some owner => wakeCarrierLoop owner
  | none => pure ()

/-- Park a descriptor source operation in the table of the loop that owns it, refusing with the loop-gone
error when a carrier loop that owns the source has been released. -/
private def sourceRegister (table : TableRef) (ctx : UInt64) (conn : UInt32) (op : Op)
    (ticket : UInt64) (cell : Task.Join (Except IO.Error Result))
    (push : Task.Item → BaseIO Unit) : IO (Except IO.Error Unit) := do
  if ctx == 0 then
    register table conn op ticket cell push
  else
    match ← carrierLoopForCtx? ctx with
    | none => pure (.error loopGoneError)
    | some _ => parkUnlessStopped loopGoneError table conn op ticket cell push

private def sourceOpen (ownership : FdOwnership) (fd : Nat) :
    Task.EAsync IO.Error IoSource :=
  ⟨fun k ctx => do
    let what :=
      match ownership with
      | .owned => "IoSource.adopt"
      | .borrowed => "IoSource.register"
    match validateSourceFd what fd with
    | .error e =>
        k (.error e) ctx
        return
    | .ok fd32 =>
        let (table, loopCtx) ← clientLoopForCaller
        let token ← connectNext.modifyGet fun n => (n, n + 1)
        if token == 0 then
          k (.error (.userError s!"{what}: the registration-token space is exhausted")) ctx
          return
        let ticket ← match ← freshTicket with
          | some t => pure t
          | none =>
              k (.error (.userError s!"{what}: the registration-ticket space is exhausted")) ctx
              return
        let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
        match ← sourceRegister table loopCtx token .ioOpen ticket cell ctx.resumeShared with
        | .error e => k (.error e) ctx
        | .ok () =>
            let owned : UInt32 := match ownership with | .owned => 1 | .borrowed => 0
            let submitted ← npUvCtxIoOpen loopCtx fd32 owned token ticket
            if submitted == 0 then
              withdraw table token .ioOpen ticket
              k (.error (.userError s!"{what}: the loop refused a source registration submission")) ctx
            else
              (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
                (fun r ctx' => do
                  let out ← match r with
                    | .ok (.sourceOpened id) => do
                        let state ← Std.Mutex.new (0 : Nat)
                        pure (.ok (IoSource.ofImpl
                          { id := id, ctx := loopCtx, table := table, ownership := ownership,
                            fd := fd, state := state }))
                    | .ok _ =>
                        pure (.error (.userError
                          s!"{what}: the loop delivered a mismatched completion"))
                    | .error e => pure (.error e)
                  k out ctx') ctx⟩

/-- **Adopt a pollable descriptor**: transfer ownership to the runtime and register it on the calling thread's
loop (or the default context). The descriptor is set nonblocking on its shared open-file-description, and an
owned descriptor is closed exactly once on explicit close or loop teardown. A failed registration closes an owned
descriptor once and leaves a borrowed descriptor untouched.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def IoSource.adopt (fd : Nat) : Task.EAsync IO.Error IoSource := sourceOpen .owned fd

/-- **Register a pollable descriptor without taking ownership**: borrow the descriptor on the calling thread's
loop (or the default context). The descriptor is set nonblocking on its shared open-file-description; the runtime
never closes it, and the caller must keep it open until close completes.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def IoSource.register (fd : Nat) : Task.EAsync IO.Error IoSource := sourceOpen .borrowed fd

/-- **Wait once for readiness** on at least one of readable or writable interest. The wait completes with the
observed flags and stops polling until the next operation; a second outstanding operation refuses busy.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def IoSource.waitReady (s : IoSource) (readable writable : Bool := false) :
    Task.EAsync IO.Error IoReady :=
  let impl := IoSource.toImpl s
  ⟨fun k ctx => do
    if !readable && !writable then
      k (.error (.userError "IoSource.waitReady: at least one of readable or writable must be true")) ctx
      return
    if (← impl.state.atomically do pure (← get)) != 0 then
      k (.error ioSourceClosedError) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "IoSource.waitReady: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← sourceRegister impl.table impl.ctx impl.id .ioWait ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let mask : UInt32 :=
          (if readable then (1 : UInt32) else 0) ||| (if writable then (2 : UInt32) else 0)
        let submitted ← npUvCtxIoWait impl.ctx impl.id mask ticket
        if submitted == 0 then
          withdraw impl.table impl.id .ioWait ticket
          k (.error (.userError "IoSource.waitReady: the loop refused a readiness wait submission")) ctx
        else
          wakeSourceOwnerIfForeign impl.ctx
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => do
              let out ← match r with
                | .ok (.sourceReady ready) => pure (.ok ready)
                | .ok _ =>
                    pure (.error (.userError
                      "IoSource.waitReady: the loop delivered a mismatched completion"))
                | .error e => pure (.error e)
              k out ctx') ctx⟩

/-- **Read once** up to `size` bytes from the source. `size` must be between 1 and `IoSource.maxReadSize`; the
result carries the bytes returned, or `none` at end of stream. One nonblocking read executes per completion and
the source never buffers across calls.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def IoSource.read (s : IoSource) (size : Nat) :
    Task.EAsync IO.Error (Option ByteArray) :=
  let impl := IoSource.toImpl s
  ⟨fun k ctx => do
    if size == 0 || size > IoSource.maxReadSize then
      k (.error (.userError "IoSource.read: size must be between 1 and 4194304")) ctx
      return
    if (← impl.state.atomically do pure (← get)) != 0 then
      k (.error ioSourceClosedError) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "IoSource.read: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← sourceRegister impl.table impl.ctx impl.id .ioRead ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let submitted ← npUvCtxIoRead impl.ctx impl.id size.toUInt64 ticket
        if submitted == 0 then
          withdraw impl.table impl.id .ioRead ticket
          k (.error (.userError "IoSource.read: the loop refused a read submission")) ctx
        else
          wakeSourceOwnerIfForeign impl.ctx
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => do
              let out ← match r with
                | .ok (.sourceRead data) => pure (.ok data)
                | .ok _ =>
                    pure (.error (.userError
                      "IoSource.read: the loop delivered a mismatched completion"))
                | .error e => pure (.error e)
              k out ctx') ctx⟩

/-- **Write once** from a copy of `bytes` taken before the submission returns. A zero-length write completes as
0 without a syscall; a short accepted count is returned as-is; one nonblocking write executes per completion.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def IoSource.write (s : IoSource) (bytes : ByteArray) :
    Task.EAsync IO.Error Nat :=
  let impl := IoSource.toImpl s
  ⟨fun k ctx => do
    if (← impl.state.atomically do pure (← get)) != 0 then
      k (.error ioSourceClosedError) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "IoSource.write: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← sourceRegister impl.table impl.ctx impl.id .ioWrite ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let submitted ← npUvCtxIoWrite impl.ctx impl.id bytes ticket
        if submitted == 0 then
          withdraw impl.table impl.id .ioWrite ticket
          k (.error (.userError "IoSource.write: the loop refused a write submission")) ctx
        else
          wakeSourceOwnerIfForeign impl.ctx
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => do
              let out ← match r with
                | .ok (.sourceWrote count) => pure (.ok count)
                | .ok _ =>
                    pure (.error (.userError
                      "IoSource.write: the loop delivered a mismatched completion"))
                | .error e => pure (.error e)
              k out ctx') ctx⟩

/-- **Close the source**, awaiting the native close acknowledgement. Close is idempotent: a source already closed
completes immediately; concurrent closers each submit their own close ticket and share the native acknowledgement.
An owned descriptor is closed exactly once by the runtime; a borrowed descriptor is never closed.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def IoSource.close (s : IoSource) : Task.EAsync IO.Error Unit :=
  let impl := IoSource.toImpl s
  ⟨fun k ctx => do
    let proceed ← impl.state.atomically do
      let st ← get
      if st == 2 then pure false
      else
        if st == 0 then set 1
        pure true
    if !proceed then
      k (.ok ()) ctx
      return
    let ticket ← match ← freshTicket with
      | some t => pure t
      | none =>
          k (.error (.userError "IoSource.close: the registration-ticket space is exhausted")) ctx
          return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← sourceRegister impl.table impl.ctx impl.id .ioClose ticket cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
        let submitted ← npUvCtxIoClose impl.ctx impl.id ticket
        if submitted == 0 then
          withdraw impl.table impl.id .ioClose ticket
          k (.error (.userError "IoSource.close: the loop refused a close submission")) ctx
        else
          wakeSourceOwnerIfForeign impl.ctx
          (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
            (fun r ctx' => do
              let out ← match r with
                | .ok .sourceClosed => do
                    impl.state.atomically do set 2
                    pure (.ok ())
                | .ok _ => do
                    impl.state.atomically do set 2
                    pure (.error (.userError
                      "IoSource.close: the loop delivered a mismatched completion"))
                | .error e => do
                    impl.state.atomically do set 2
                    pure (.error e)
              k out ctx') ctx⟩

/-- Whether the source is closed, closing, or its owning carrier loop has been released.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def IoSource.isClosed (s : IoSource) : IO Bool := do
  let impl := IoSource.toImpl s
  if (← impl.state.atomically do pure (← get)) != 0 then
    return true
  if impl.ctx != 0 then
    match ← carrierLoopForCtx? impl.ctx with
    | none => return true
    | some _ => return false
  else
    return false

/-- The live descriptor number while the source is open and not closing, or `none` otherwise. The accessor
performs no I/O, changes no flags and closes nothing.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def IoSource.rawFd? (s : IoSource) : IO (Option Nat) := do
  let impl := IoSource.toImpl s
  if (← impl.state.atomically do pure (← get)) != 0 then
    return none
  let fd ← npUvCtxIoFd impl.ctx impl.id
  if fd == 0xFFFFFFFF then
    return none
  else
    return some fd.toNat

private def sourceAwaitWithdrawable {α : Type}
    (cancel : Task.Cancel)
    (cell : Task.Join (Except IO.Error Result))
    (push : Task.Item → BaseIO Unit)
    (map : Except IO.Error Result → Except IO.Error α)
    (settled : LeanIn.Runtime.AtomicUInt64)
    (resume : Except IO.Error α → IO Unit) : IO Unit := do
  let waiterCtx := Task.Ctx.unbound cancel push
  Task.Join.onReady cell waiterCtx (fun r _ => do
    if (← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed settled 1) == 0 then
      resume (map r))

/-- **Wait for readiness with withdrawal**: like `IoSource.waitReady`, but returns the idempotent action that
removes this wait's Lean registration and cancels a not-yet-executed native operation without completing it. The
action never invokes `resume` after withdrawal; a completion that already won the first-wins guard still delivers
once, and a late completion after withdrawal is dropped.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def IoSource.waitReadyWithdrawable (s : IoSource) (readable writable : Bool)
    (resume : Except IO.Error IoReady → IO Unit) : IO (IO Unit) := do
  let impl := IoSource.toImpl s
  let noop : IO Unit := pure ()
  if !readable && !writable then
    resume (.error (.userError "IoSource.waitReady: at least one of readable or writable must be true"))
    return noop
  if (← impl.state.atomically do pure (← get)) != 0 then
    resume (.error ioSourceClosedError)
    return noop
  match ← freshTicket with
  | none =>
      resume (.error (.userError "IoSource.waitReady: the registration-ticket space is exhausted"))
      return noop
  | some ticket =>
      let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
      let settled ← LeanIn.Runtime.AtomicUInt64.new 0
      let cancel ← Task.Cancel.new
      let push : Task.Item → BaseIO Unit := fun it => do
        let _ ← EIO.toBaseIO (it.fire : IO Unit)
        pure ()
      sourceAwaitWithdrawable cancel cell push
        (fun r => match r with
          | .ok (.sourceReady ready) => .ok ready
          | .ok _ => .error (.userError
              "IoSource.waitReadyWithdrawable: the loop delivered a mismatched completion")
          | .error e => .error e)
        settled resume
      match ← sourceRegister impl.table impl.ctx impl.id .ioWait ticket cell push with
      | .error e =>
          LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
          Task.Cancel.cancel cancel
          resume (.error e)
          return noop
      | .ok () =>
          let mask : UInt32 :=
            (if readable then (1 : UInt32) else 0) ||| (if writable then (2 : UInt32) else 0)
          let submitted ← npUvCtxIoWait impl.ctx impl.id mask ticket
          if submitted == 0 then
            withdraw impl.table impl.id .ioWait ticket
            LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
            Task.Cancel.cancel cancel
            resume (.error (.userError
              "IoSource.waitReadyWithdrawable: the loop refused a readiness wait submission"))
            return noop
          wakeSourceOwnerIfForeign impl.ctx
          return (do
            if (← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed settled 1) == 0 then
              Task.Cancel.cancel cancel
              withdraw impl.table impl.id .ioWait ticket
              let cancelled ← npUvCtxIoCancel impl.ctx impl.id ticket
              if cancelled != 0 then
                wakeSourceOwnerIfForeign impl.ctx
              pure ()
            else pure ())

/-- **Read with withdrawal**: like `IoSource.read`, but returns the idempotent action that removes this read's
Lean registration and cancels a not-yet-executed native operation without completing it. The action never invokes
`resume` after withdrawal; a completion that already won the first-wins guard still delivers once, and an
executed read result arriving after withdrawal is consumed and discarded by dispatch without resuming the
callback.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def IoSource.readWithdrawable (s : IoSource) (size : Nat)
    (resume : Except IO.Error (Option ByteArray) → IO Unit) : IO (IO Unit) := do
  let impl := IoSource.toImpl s
  let noop : IO Unit := pure ()
  if size == 0 || size > IoSource.maxReadSize then
    resume (.error (.userError "IoSource.read: size must be between 1 and 4194304"))
    return noop
  if (← impl.state.atomically do pure (← get)) != 0 then
    resume (.error ioSourceClosedError)
    return noop
  match ← freshTicket with
  | none =>
      resume (.error (.userError "IoSource.readWithdrawable: the registration-ticket space is exhausted"))
      return noop
  | some ticket =>
      let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
      let settled ← LeanIn.Runtime.AtomicUInt64.new 0
      let cancel ← Task.Cancel.new
      let push : Task.Item → BaseIO Unit := fun it => do
        let _ ← EIO.toBaseIO (it.fire : IO Unit)
        pure ()
      sourceAwaitWithdrawable cancel cell push
        (fun r => match r with
          | .ok (.sourceRead data) => .ok data
          | .ok _ => .error (.userError
              "IoSource.readWithdrawable: the loop delivered a mismatched completion")
          | .error e => .error e)
        settled resume
      match ← sourceRegister impl.table impl.ctx impl.id .ioRead ticket cell push with
      | .error e =>
          LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
          Task.Cancel.cancel cancel
          resume (.error e)
          return noop
      | .ok () =>
          let submitted ← npUvCtxIoRead impl.ctx impl.id size.toUInt64 ticket
          if submitted == 0 then
            withdraw impl.table impl.id .ioRead ticket
            LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
            Task.Cancel.cancel cancel
            resume (.error (.userError "IoSource.readWithdrawable: the loop refused a read submission"))
            return noop
          wakeSourceOwnerIfForeign impl.ctx
          return (do
            if (← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed settled 1) == 0 then
              Task.Cancel.cancel cancel
              withdraw impl.table impl.id .ioRead ticket
              let cancelled ← npUvCtxIoCancel impl.ctx impl.id ticket
              if cancelled != 0 then
                wakeSourceOwnerIfForeign impl.ctx
              pure ()
            else pure ())

/-- **Write with withdrawal**: like `IoSource.write`, but returns the idempotent action that removes this write's
Lean registration and cancels a not-yet-executed native operation without completing it. The action never invokes
`resume` after withdrawal; a completion that already won the first-wins guard still delivers once, and an
executed write result arriving after withdrawal is dropped without resuming the callback; bytes of an executed
write may already have reached the descriptor.
**Awaitability:** cps-only — completion-callback form; not classifier-recognized — bridge it yourself. -/
def IoSource.writeWithdrawable (s : IoSource) (bytes : ByteArray)
    (resume : Except IO.Error Nat → IO Unit) : IO (IO Unit) := do
  let impl := IoSource.toImpl s
  let noop : IO Unit := pure ()
  if (← impl.state.atomically do pure (← get)) != 0 then
    resume (.error ioSourceClosedError)
    return noop
  match ← freshTicket with
  | none =>
      resume (.error (.userError "IoSource.writeWithdrawable: the registration-ticket space is exhausted"))
      return noop
  | some ticket =>
      let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
      let settled ← LeanIn.Runtime.AtomicUInt64.new 0
      let cancel ← Task.Cancel.new
      let push : Task.Item → BaseIO Unit := fun it => do
        let _ ← EIO.toBaseIO (it.fire : IO Unit)
        pure ()
      sourceAwaitWithdrawable cancel cell push
        (fun r => match r with
          | .ok (.sourceWrote count) => .ok count
          | .ok _ => .error (.userError
              "IoSource.writeWithdrawable: the loop delivered a mismatched completion")
          | .error e => .error e)
        settled resume
      match ← sourceRegister impl.table impl.ctx impl.id .ioWrite ticket cell push with
      | .error e =>
          LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
          Task.Cancel.cancel cancel
          resume (.error e)
          return noop
      | .ok () =>
          let submitted ← npUvCtxIoWrite impl.ctx impl.id bytes ticket
          if submitted == 0 then
            withdraw impl.table impl.id .ioWrite ticket
            LeanIn.Runtime.AtomicUInt64.storeRelease settled 1
            Task.Cancel.cancel cancel
            resume (.error (.userError "IoSource.writeWithdrawable: the loop refused a write submission"))
            return noop
          wakeSourceOwnerIfForeign impl.ctx
          return (do
            if (← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed settled 1) == 0 then
              Task.Cancel.cancel cancel
              withdraw impl.table impl.id .ioWrite ticket
              let cancelled ← npUvCtxIoCancel impl.ctx impl.id ticket
              if cancelled != 0 then
                wakeSourceOwnerIfForeign impl.ctx
              pure ()
            else pure ())

end Io

/-- The explicit group-compatible bind (see `Io.startGroupListener`). Called only by the multi-carrier
server route; ordinary `Listener.bind` stays exclusive. `worker` is the accepting carrier's executor index.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def startGroupListener (addr : Std.Net.SocketAddress) (forceHandoff : Bool := false)
    (worker : Nat := 0) : IO Listener :=
  Io.startGroupListener addr forceHandoff worker

/-- How a listener obtained its port.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.routeOf (l : Listener) : IO ListenerRoute := Io.Listener.routeOf l

/-- Join this carrier's loop to this group listener (see `Io.Listener.joinGroup`). `worker` is this carrier's
executor index.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Listener.joinGroup (source : Listener) (worker : Nat := 0) : IO Listener :=
  Io.Listener.joinGroup source worker

/-- Queue this loop's listener close (see `Io.Listener.close`).
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.close (l : Listener) : IO Unit := Io.Listener.close l

/-- Stop accepting from this listener without retiring its loop, on behalf of its own owner (see
`Io.Listener.abortAccept`).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Listener.abortAccept (l : Listener) : IO Unit := Io.Listener.abortAccept l

/-- Stop accepting from this listener on behalf of another carrier, delivering through `foreignPush` (see
`Io.Listener.abortAcceptForeign`).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Listener.abortAcceptForeign (l : Listener) (foreignPush : Task.Item → BaseIO Unit) : IO Unit :=
  Io.Listener.abortAcceptForeign l foreignPush

/-- The executor worker this group listener's accepts belong to. -/
def Listener.ownerWorker (l : Listener) : Nat := Io.Listener.ownerWorker l

/-- The carrier thread of the loop that currently owns this connection (see `Io.Conn.acceptedLoopId?`).
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Conn.acceptedLoopId? (c : Conn) : IO (Option Nat) := Io.Conn.acceptedLoopId? c

/-- The shim context this connection's slot actually lives in (see `Io.Conn.nativeContext?`).
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Conn.nativeContext? (c : Conn) : IO (Option UInt64) := Io.Conn.nativeContext? c

/-- Whether this connection was constructed on a pinned owner route (see `Io.Conn.pinsOwner?`).
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Conn.pinsOwner? (c : Conn) : IO Bool := Io.Conn.pinsOwner? c

/-- Deliver a continuation on the connection's owner through its installed route (see
`Io.Conn.deliverOnOwner`).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Conn.deliverOnOwner {α : Type} (c : Conn) (k : α → IO Unit) (v : α) : IO Unit :=
  Io.Conn.deliverOnOwner c k v

/-- The loop a group listener's accepted connections belong to.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.acceptedLoopId? (l : Listener) : IO (Option Nat) := Io.Listener.acceptedLoopId? l

/-- **Run a connection's body and then close its connection.**

A connection's lifetime is its body's: when the body returns — or fails — the wrapper submits the close, so the
socket's native close can run, the peer eventually reads the FIN, and the shim's slot comes back when that
close is acknowledged. This is the rule the accept loops assume, and the rule the service's own obligations are
stated over (`Service.NoDrop` and `Service.Bounded` count an admitted connection as gone when its body is done
with it). The shim holds the handle, so the loop that handed the connection over says so on the body's behalf.
The close is a no-op only for a connection that is already closing when the close submission was accepted,
while its native slot still identifies that same connection. This no-op statement does not cover a retained
`Conn` after that slot is released and reused.

The close is submitted on both paths without waiting for the native retirement: `serve` returns once the close
submission was accepted, not once the socket and its slot are gone. If the submission itself fails, that failure
takes precedence over the body's own, because it is the one the caller could not otherwise observe; a refused
submission does not by itself establish that the loop is going away or unrecoverable, since a full submission
queue is an equal cause. -/
private def Conn.serve (body : Conn → Task.EAsync IO.Error Unit) (c : Conn) : Task.EAsync IO.Error Unit := do
  let bodyFailed? ← try
      body c
      pure none
    catch e => pure (some e)
  monadLift (Io.close c)
  match bodyFailed? with
  | none   =>
      pure ()
  | some e =>
      throw e

/-- Public wrapper for a connection body with the close-on-exit lifetime rule.

The body's own first step publishes the serving root's shared-route verb for both pushes on a non-pinned,
non-default connection, so an asynchronous socket completion the loop delivers enqueues the body's continuation
for a carrier instead of running it inline on the loop thread. On such a carrier-context route carrying no stop
capability, any awaited connection completion context — including one carrying `ctx.ownerStop` — follows that
published route's foreign push non-deferred with no stop hook, a token-less no-capability context keeps the
provider route, and a token-bearing no-capability context refuses before parking. A connection on the default
context publishes no route and keeps that inline delivery. A connection a group listener accepted (`pinned`)
already has the accepting
worker's two pinned verbs installed by `Conn.setDelivery` before its first step, so this wrapper leaves that
route alone: an owner-made completion takes the lane alone, a foreign one wakes the owner, and an awaited
completion with a settlement capability selects its commit origin from the current firing identity against the
route's stop capability.

A handler reports failure through its `Task.EAsync IO.Error Unit` error rather than by throwing from that
body. The group-serving routes resolve a carrier's raw-exit failure as the existing inner `.error` after
aborting and closing the group's listeners before carrier-loop shutdown; other raw `IO` exceptions remain
unsupported.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Conn.serveBody (body : Conn → Task.EAsync IO.Error Unit) (c : Conn) : Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let ci := c.toImpl
    if ci.ctx != 0 && !ci.pinned && !ci.direct then
      routeCellPublish ci.route
        { ownerPush := ctx.resumeShared, foreignPush := ctx.resumeShared }
    (Conn.serve body c).step k ctx⟩

/-- The non-blocking loop pass, routed to the calling thread's own carrier loop when it has one and to the
default context otherwise. This is the binding explicit drivers inside a `Runtime.run` program use; the
signature and the default fallback are unchanged. See `Io.npUvRunNowait`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvRunNowait : IO UInt32 := Io.npUvRunNowait

/-- The IPv4 connect submission, routed to the calling thread's own carrier loop when it has one and to the
default context otherwise. The signature and the default fallback are unchanged. See `Io.npUvConnect`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvConnect (addr port token timeout : UInt32) : IO UInt32 :=
  Io.npUvConnect addr port token timeout

/-- Release a context made by `npUvCtxNew`: its handles, requests, event buffer, raw registrations and locks.
Returns 1 on a complete teardown and 0 when the loop still owns a close or the caller is not the context's
owner, so the owner can retry.

A registered carrier loop that names `ctx` is settled through its Lean teardown before the native release is
attempted: `CarrierLoop.stop` fails every operation parked on that loop — an accepted, still-queued pipe
adoption included — and refuses every raw registration it holds, so an accepted waiter resolves before the
release and a free that returns 1 has settled all of them. The ownership decision is taken under the loop's
owner lock, the same lock `CarrierLoop.bindOwner` publishes the owner under. A bound loop's owner is published
once and immutable, so its settlement needs no arbitration there and runs outside the lock exactly as
`CarrierLoop.shutdownAndFree`'s does. A still-unbound loop may be released by any thread, so its decision,
settlement and release stay under that lock: a racing first bind either wins first — this call then sees
another thread as owner and is answered by the native refusal alone, leaving the loop's state alone — or loses
and later observes the context released only if that release returned 1; a native refusal or a partial teardown
returns 0 and leaves the context and its Lean entry reachable, so a later bind still finds it unbound or
refused. A caller that is not the bound owner's thread is answered by the native release alone, which refuses
before mutating anything. A context no carrier loop is registered for is answered by the native release alone.
That includes the default context: handle 0's `loopRef` and `signalWaiterRef` carry the default Lean state, but
it is not a registered `CarrierLoop` and cannot be settled here, and its native release returns 0 because the
default context is never released. A teardown step that throws is raised before the native release is attempted,
so the context stays reachable for a retry. The registry entry is removed only when the release returns 1, and
then it is removed from the handle view (and from the thread view only where that entry still names this loop);
a release that returns 0 keeps the entry so the context remains findable and retryable. A native context
identity is never reissued, so after a successful release a later lookup finds no entry and the raw release of
that handle refuses.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def npUvCtxFree (ctx : UInt64) : IO UInt32 := Io.freeContextSettled ctx

end LeanIn.Runtime

namespace LeanIn.Net.Unix

/-- Kernel-asserted identity of the connected AF_UNIX peer, captured when the socket was accepted, connected
or adopted. Immutable value; `pid` is diagnostic only, because the OS may reuse it. -/
structure PeerCredentials where
  /-- The peer's effective user identifier. -/
  uid : UInt32
  /-- The peer's effective group identifier. -/
  gid : UInt32
  /-- The peer's process identifier, diagnostic only and not an authorization identity. -/
  pid : UInt32
deriving Repr, BEq, DecidableEq

/-- Fail-closed Unix peer-credential failure. -/
inductive PeerCredentialsError where
  /-- The host/shim does not provide `SO_PEERCRED`. -/
  | unsupported
  /-- The connection is closed, is not a Unix-domain socket, or the native query failed. -/
  | unavailable (cause : String)
deriving Repr, BEq, DecidableEq

/-- Decode a big-endian 32-bit field at `off` in the shim's credential record. -/
private def peerCredU32BE (raw : ByteArray) (off : Nat) : UInt32 :=
  (raw[off]!.toUInt32 <<< 24) ||| (raw[off + 1]!.toUInt32 <<< 16) |||
  (raw[off + 2]!.toUInt32 <<< 8) ||| raw[off + 3]!.toUInt32

/-- Decode the shim's strict peer-credential record: `[0, uid, gid, pid]` (13 bytes) for captured credentials,
`[1]` (1 byte) for a build without `SO_PEERCRED`, or `[2, reason, errno]` (6 bytes, one reason byte and four
big-endian errno bytes) for an unavailable capture. Any other size, tag or reason is malformed. -/
private def decodePeerCredentials (raw : ByteArray) :
    Option (Except PeerCredentialsError PeerCredentials) :=
  if raw.size == 13 && raw[0]! == 0 then
    some (.ok {
      uid := peerCredU32BE raw 1
      gid := peerCredU32BE raw 5
      pid := peerCredU32BE raw 9 })
  else if raw.size == 1 && raw[0]! == 1 then
    some (.error .unsupported)
  else if raw.size == 6 && raw[0]! == 2 && raw[1]! <= 2 then
    let reason := raw[1]!
    let errno := peerCredU32BE raw 2
    let cause :=
      match reason with
      | 0 => s!"SO_PEERCRED: no captured credential snapshot for this connection (errno {errno})"
      | 1 => s!"SO_PEERCRED getsockopt failed with errno {errno}"
      | _ => s!"SO_PEERCRED: the connection descriptor is unavailable (errno {errno})"
    some (.error (.unavailable cause))
  else
    none

/-- Query the captured peer credentials for a connection, refusing an accepted close before the native query
and mapping a malformed shim record to an unavailable failure rather than a credential value. -/
private def queryPeerCredentials (c : LeanIn.Runtime.Conn) :
    IO (Except PeerCredentialsError PeerCredentials) := do
  let (closed, ctx, id) ← LeanIn.Runtime.connPeerCredentialInputs c
  if closed then
    return .error (.unavailable "the connection is closed")
  let raw ← LeanIn.Runtime.npUvCtxPeerCredentials ctx id
  match decodePeerCredentials raw with
  | some result => return result
  | none => return .error (.unavailable "the shim returned a malformed peer-credential record")

/-- **Read the connected socket's peer credentials.** The kernel's `SO_PEERCRED` identity is captured once on the
owning loop thread when the socket was accepted, connected or adopted, and this query reads that snapshot. A
connection whose close was accepted before the query answers `.error (.unavailable "the connection is closed")`;
a non-Unix socket, a refused capture, or a missing snapshot answers `.error (.unavailable cause)` with a nonempty
cause; a build without `SO_PEERCRED` answers `.error .unsupported`. A malformed shim record answers unavailable
and never a credential value. No raw descriptor, FFI handle or native slot crosses this surface, and a failure
never fabricates zero or environment-derived credentials. `pid` is diagnostic only.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def peerCredentials (c : LeanIn.Runtime.Conn) :
    LeanIn.Task.EAsync PeerCredentialsError PeerCredentials :=
  ⟨fun k ctx => do
    let result : Except IO.Error (Except PeerCredentialsError PeerCredentials) ←
      try pure (Except.ok (← queryPeerCredentials c)) catch e => pure (Except.error e)
    match result with
    | .ok outcome => k outcome ctx
    | .error e => k (.error (.unavailable (toString e))) ctx⟩

end LeanIn.Net.Unix

/-! # The pipe-pair ends

One local byte stream, created as a `socketpair(AF_UNIX, SOCK_STREAM)` and adopted one end at a time on the
carrier loop each end is selected for. The implementation lives here, beside the native bindings it needs, so
those bindings (`npUvPipePair`, `npUvCtxPipeOpen`, and the close behind `End.dispose`) stay private to this
module rather than becoming callable surface.

An `End` is a one-shot token: `End.adopt` consumes it, and a second adoption is refused rather than resubmitting
a descriptor the first call already gave away; disposing an already spent end is a no-op.

The `ConnectedStream` dictionary over an adopted end is declared by the public facade in `LeanIn.Net.Pipe`.-/

namespace LeanIn.Net.Pipe

/-- The state behind one unadopted end: the descriptor it still owns, or `none` once it was adopted or
disposed. The cell is mutex-guarded because `End.adopt` and `End.dispose` are public operations that can be
called from different threads: the take that spends the end is one critical section, so exactly one of them
can obtain the descriptor. Private: the public `End` below is the only type a caller sees. -/
private structure EndImpl where
  fd : Std.Mutex (Option UInt32)

namespace End

/-- The operations behind an end, kept in a private spec so the public type has no public eliminator: no
`cases` can reach the descriptor behind an end. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : EndImpl → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → EndImpl

private def specImpl : Spec where
  ty := EndImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end End

/-- **One end of a new pipe pair**, before it is adopted on a loop. Its descriptor is owned here until `adopt`
hands it to the shim or `dispose` closes it. Like `Io.Conn` and `Io.Listener`, it is a token rather than a
record: its representation is the private spec above, so a caller can hold one and hand it back to the
operations in this module but cannot construct one or read the descriptor behind it. -/
def End : Type := (End.spec).ty

private def End.ofImpl (e : EndImpl) : End := (End.spec).ofImpl e
private def End.toImpl (e : End) : EndImpl := (End.spec).toImpl e

private def End.ofFd (fd : UInt32) : IO End := do
  return End.ofImpl ⟨← Std.Mutex.new (some fd)⟩

/-- Take the end's descriptor, leaving the end spent. `none` means the end was already adopted or disposed. The
read-and-clear is one critical section, so concurrent `adopt`/`dispose` calls cannot both obtain the
descriptor. -/
private def End.take (e : End) : IO (Option UInt32) :=
  (e.toImpl).fd.atomically do
    let st ← get
    match st with
    | some fd =>
        set (none : Option UInt32)
        return some fd
    | none => return none

/-- **Create one local pipe pair.** Both ends are returned unadopted, in no particular order: choosing which end
belongs on which loop is the caller's. A failed `socketpair` is an error rather than a pair of absent ends.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def pair : IO (End × End) := do
  let fds ← Runtime.npUvPipePair
  if fds.size != 2 then
    throw (.userError "LeanIn.Net.Pipe.pair: the shim refused to create a socket pair")
  let left ← End.ofFd fds[0]!
  let right ← End.ofFd fds[1]!
  return (left, right)

/-- **Adopt one end on the loop selected for it.** The selected loop's own thread opens the descriptor, so the
returned connection's native context is that loop and its operations are submitted there, whichever thread made
the call; `Io.Conn.nativeContext?` reads that context back from the live native slot. The end is consumed:
adopting it a second time is refused.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def End.adopt (e : End) (loop : Runtime.Io.CarrierLoop) : Task.EAsync IO.Error Runtime.Conn :=
  ⟨fun k ctx => do
    match ← e.take with
    | none =>
        k (.error (.userError "LeanIn.Net.Pipe.End.adopt: this end has already been adopted or disposed")) ctx
    | some fd =>
        (Runtime.Io.adoptPipe fd loop).step k ctx⟩

/-- **Close an end that will not be adopted.** Idempotent: a spent end is left as it is. A failed close is raised
rather than reported as success, and the end stays spent because the descriptor's state after that failure is
not something a second close may assume. This reuses the module's private `npUvPipeCloseFd`; no second production binding to the native symbol exists.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def End.dispose (e : End) : IO Unit := do
  match ← e.take with
  | none    => pure ()
  | some fd => Runtime.npUvPipeCloseFd fd

end LeanIn.Net.Pipe

namespace LeanIn.Runtime.Io

/-- **No carrier to pin.** The refusal `setCarrierAffinity` reports when the calling thread owns no carrier
loop. A start hook runs before its carrier loop registers, so a hook that needs to pin uses `pinnedStartHook`. -/
def affinityNoCarrierMessage : String := "Io: the calling thread owns no carrier loop"

/-- The `IO.Error` form of `affinityNoCarrierMessage`. -/
def affinityNoCarrierError : IO.Error := .userError affinityNoCarrierMessage

/-- Whether `e` is a no-carrier refusal: either the affinity verb's voice or the distinct self-stdio adoption
voice. -/
def isAffinityNoCarrier (e : IO.Error) : Bool :=
  match e with
  | .userError m => m == affinityNoCarrierMessage || m == selfStdioNoCarrierMessage
  | _ => false

/-- **CPU affinity unavailable.** The refusal the affinity operations report when the platform cannot set or
report the calling thread's CPU set. -/
def affinityUnavailableMessage : String := "Io: CPU affinity is unavailable on this platform"

/-- The `IO.Error` form of `affinityUnavailableMessage`. -/
def affinityUnavailableError : IO.Error := .userError affinityUnavailableMessage

/-- Whether `e` is the unavailable refusal. -/
def isAffinityUnavailable (e : IO.Error) : Bool :=
  match e with
  | .userError m => m == affinityUnavailableMessage
  | _ => false

/-- Decode the shim's set status: `0` applied, `1` unavailable, any other value a failed syscall named by the
status the shim returns (`1000 + errno`). -/
private def decodeAffinitySetStatus (status : UInt32) : IO Unit := do
  if status == 0 then
    pure ()
  else if status == 1 then
    throw affinityUnavailableError
  else
    throw (.userError s!"Io: setting CPU affinity failed with status {status}")

/-- The UInt32 CPU indices of `cpus`, refusing an index that does not fit rather than truncating it. -/
private def affinityCpuIndices (cpus : List Nat) : IO (Array UInt32) := do
  let mut out : Array UInt32 := #[]
  for c in cpus do
    if c > 0xFFFFFFFF then
      throw (.userError s!"Io: CPU index {c} does not fit in a UInt32")
    out := out.push c.toUInt32
  return out

/-- **Pin the calling carrier thread to `cpus`.** Refuses `affinityNoCarrierError` when the calling thread owns
no carrier loop — a start hook runs before its carrier loop registers and therefore cannot call this verb; it
uses `pinnedStartHook` instead. Refuses `affinityUnavailableError` when the platform has no affinity syscall;
any other nonzero shim status raises a `userError` naming it. An empty `cpus` list reaches the syscall and fails
with `EINVAL` through that same decode.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def setCarrierAffinity (cpus : List Nat) : IO Unit := do
  match ← currentCarrierLoop? with
  | none => throw affinityNoCarrierError
  | some _ => pure ()
  let status ← npUvAffinitySet (← affinityCpuIndices cpus)
  decodeAffinitySetStatus status

/-- **Read the calling thread's applied CPU set.** Calling-thread-scoped, so no carrier ownership is required.
Reports exactly the set the kernel holds for this thread, as ascending CPU indices. Refuses
`affinityUnavailableError` when the platform cannot report it — the shim's empty array, which a live mask never
is.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def getCarrierAffinity : IO (List Nat) := do
  let cpus ← npUvAffinityGet
  if cpus.isEmpty then
    throw affinityUnavailableError
  return cpus.toList.map (fun c => c.toNat)

/-- **The spawn-time hook body that pins a carrier before its first work.** Compose with
`Runtime.startCarriersWith`: `pinnedStartHook cpus onStart` pins the calling thread to `cpus` through the raw
shim — a start hook runs before `bindOwner`/`registerCarrierLoop`, so `setCarrierAffinity` would refuse there by
design — and then runs `onStart worker`. A pin failure throws and fails that carrier alone, surfacing through
`Carriers.join`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def pinnedStartHook (cpus : List Nat) (onStart : Nat → IO Unit) : Nat → IO Unit :=
  fun worker => do
    let status ← npUvAffinitySet (← affinityCpuIndices cpus)
    decodeAffinitySetStatus status
    onStart worker

end LeanIn.Runtime.Io

end


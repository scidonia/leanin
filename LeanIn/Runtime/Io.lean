module

public import Std
public import LeanIn.Task.Basic
public import LeanIn.Task.Error


public import Std.Net.Addr
public import Std.Time.Time.Unit.Millisecond
public section
/-!
# The I/O path on our own libuv loop

This is the server-side socket layer: a listener and a connection whose operations are completed by *our own*
libuv loop, parked on the runtime's own `Join` cells, so a completion is delivered through the runtime's inject
rather than across the promise bridge. It replaces the leaf seam on this path — `Runtime.Leaf.awaitAsyncE` and
the `Std.Async` leaf behind it. The bridge is what it replaces, and the numbers behind that decision are in the
run notes: awaiting an already-resolved promise through the seam measures 99 µs where the same shape inside our
own machinery measures 11 µs.

**C never enters Lean.** `c/netuv.c` records events and leaves read bytes in the connection's own buffer; the
loop thread drains that queue with `npUvEvents` and `npUvTake` and delivers what it finds. No libuv callback
calls back into Lean, and no Lean code runs on a thread Lean did not create.

**A loop per carrier.** `CarrierLoop` pairs one of the shim's contexts with the Lean state its events need — the
connection table, stalled-read slots, the timer queue and wheel, the signal waiter, and the connect-token
counter — and records the carrier thread that owns it. Carrier startup creates one per carrier; the carrier
adopts it, drives it on its idle step and frees it. The default context keeps the singleton path below until the
single-loop entry is moved onto the per-loop object.

**The default context's loop thread is a stock task, not a carrier.** `uv_run` blocks, so a carrier driving the
default loop would stall the executor it belongs to. The thread is `IO.asTask … .dedicated`, and it runs
`npUvRunOnce` until the shim reports the loop drained. A carrier's own loop is driven differently: with a bounded
poll from the carrier's idle step, so it never parks the executor it belongs to. Everything a loop delivers it
delivers as work: resolving a cell calls the registering step's own `ctx.resumeShared`, which is
`Runtime.sharedPush e` — the inject — so the resumed step runs on a carrier, and a handler keeps running on the
carrier its connection was accepted on.

**Where the executor comes from, and why it is not a parameter.** A step's `Ctx` carries `resumeShared`, and
`Runtime.Ctx.at` builds it as `sharedPush e` — the same function for every worker of a given executor. So the
operations take the shared route from the step that submits them, which is where every other delivery in this
runtime takes it (`Runtime/Leaf.lean`'s leaf continuations, `Runtime/Blocking.lean`'s completions, the harness
clock's fire), and the loop thread never needs the executor itself: what it holds is the (cell, push) pair the
submitting step parked. Threading an `Executor` through these signatures would be a second way of reading one
function.

**One listener at a time on the default context, and that is the shim's shape rather than a preference.** A
shim context owns one loop and one listening handle, so the default context's `startListener` retires a running
loop before it binds its own: the previous loop's thread is asked to stop, drained, and joined. A listener whose
loop has been retired fails its parked operations loudly rather than hanging — a connection or an accept from it
is a caller error, and it is reported as one.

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
`hooks` parameter is carried but not read — the accept loops and `Http.lean` pass it, and their signatures are
the callers'.
-/

namespace LeanIn.Runtime

/-- Begin one read on connection `idx`, held to at most `size` bytes. Returns 1 when the read was submitted and 0
when the loop is gone or its submission queue is full, in which case no completion will come. -/
@[extern "np_uv_read"] opaque npUvRead (idx : UInt32) (size : UInt64) : IO UInt32

/-- Write one buffer on connection `idx`, copying it into memory the write request owns. 1 submitted, 0 refused.
-/
@[extern "np_uv_write"] opaque npUvWrite (idx : UInt32) (bytes : @& ByteArray) : IO UInt32

/-- Write every buffer of `chunks` on connection `idx` as **one** write, in order: the shim copies them into one
block so the peer reads one segment. 1 submitted, 0 refused. -/
@[extern "np_uv_writev"] opaque npUvWritev (idx : UInt32) (chunks : @& Array ByteArray) : IO UInt32

/-- Shut down connection `idx`'s write side, then close its handle on that completion. 1 submitted, 0 refused. -/
@[extern "np_uv_shutdown"] opaque npUvShutdown (idx : UInt32) : IO UInt32

/-- Close connection `idx`'s handle. 1 submitted, 0 refused. -/
@[extern "np_uv_close"] opaque npUvClose (idx : UInt32) : IO UInt32

/-- Submit an outbound IPv4 connect. `addr` is four host-order octets packed in the low 32 bits and `port` is
host order; `token` identifies the Lean waiter. Returns 1 when the submission was accepted, 0 when the loop is
gone or its submission queue is full. -/
@[extern "np_uv_connect"] opaque npUvConnect (addr port token timeout : UInt32) : IO UInt32

/-- Submit an outbound IPv6 connect. `addr` is the 16 address bytes in network order; `port` is host order and
`token` identifies the Lean waiter. Returns 1 when the submission was accepted, 0 when the loop is gone, its
submission queue is full, or the byte array is not 16 bytes. -/
@[extern "np_uv_connect6"] opaque npUvConnect6 (addr : @& ByteArray) (port token timeout : UInt32) : IO UInt32

/-- Submit a name resolution (`AF_UNSPEC`, `SOCK_STREAM`) for `host`, completed on the loop thread. Returns 1
when queued, 0 when the loop is gone, the submission queue or the request table is full. -/
@[extern "np_uv_resolve"] opaque npUvResolve (host : @& String) (token : UInt32) : IO UInt32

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

/-- Drain submissions and run one **non-blocking** poll. Used when the driver has just produced work itself (a
fired timer's continuation is in the executor's inject) and must harvest socket events without parking. -/
@[extern "np_uv_run_nowait"] opaque npUvRunNowait : IO UInt32

/-- Drain the shim's event queue: `(kind, conn, arg)` triples, flat in one array. -/
@[extern "np_uv_events"] opaque npUvEvents : IO (Array UInt32)

/-- The bytes accumulated on connection `idx`, clearing them. The loop thread's alone: it is called where a
completion's bytes are still that connection's, before the next read on it can start. -/
@[extern "np_uv_take"] opaque npUvTake (idx n : UInt32) : IO ByteArray

/-- Ask the loop to stop and drain. Callable from any thread; the loop thread does the closing. -/
@[extern "np_uv_stop"] opaque npUvStop : IO Unit

/-- The libuv name of an error code — `ECONNRESET`, `ECANCELED` — for a failure a caller can read. -/
@[extern "np_uv_err_name"] opaque npUvErrName (code : UInt32) : IO String

/-! **Per-context exports.** Each binding below drives the loop context named by `ctx`; a handle of `0` names the
default context and is therefore what each legacy binding above calls. A context made by `npUvCtxNew` carries its
own loop, handles, submission and event queues, connection slots and resolver and signal state
(`c/netuv.c:26-34`), and one caller drives it on one thread. -/

/-- Create a loop context of its own. Never returns the default context's `0` handle. -/
@[extern "np_uv_ctx_new"] opaque npUvCtxNew : IO UInt64

/-- Release a context made by `npUvCtxNew`: its handles, requests, event buffer, raw registrations and locks.
Returns 1 on a complete teardown and 0 when the loop still owns a close, so a caller can retry. -/
@[extern "np_uv_ctx_free"] opaque npUvCtxFree (ctx : UInt64) : IO UInt32

/-- Bind `127.0.0.1:port` on `ctx` and listen; the port actually bound, or 0. -/
@[extern "np_uv_ctx_start"] opaque npUvCtxStart (ctx : UInt64) (port : UInt32) : IO UInt32

/-- One read on connection `idx` of `ctx`, held to at most `size` bytes. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_read"] opaque npUvCtxRead (ctx : UInt64) (idx : UInt32) (size : UInt64) : IO UInt32

/-- One write on connection `idx` of `ctx`, copying the buffer into memory the request owns. 1 submitted. -/
@[extern "np_uv_ctx_write"] opaque npUvCtxWrite (ctx : UInt64) (idx : UInt32) (bytes : @& ByteArray) : IO UInt32

/-- One vectored write on connection `idx` of `ctx`. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_writev"] opaque npUvCtxWritev (ctx : UInt64) (idx : UInt32)
  (chunks : @& Array ByteArray) : IO UInt32

/-- Shut down connection `idx` of `ctx`'s write side. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_shutdown"] opaque npUvCtxShutdown (ctx : UInt64) (idx : UInt32) : IO UInt32

/-- Close connection `idx`'s handle in `ctx`. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_close"] opaque npUvCtxClose (ctx : UInt64) (idx : UInt32) : IO UInt32

/-- Submit an outbound IPv4 connect on `ctx`. 1 accepted, 0 refused. -/
@[extern "np_uv_ctx_connect"] opaque npUvCtxConnect (ctx : UInt64)
  (addr port token timeout : UInt32) : IO UInt32

/-- Submit an outbound IPv6 connect on `ctx`. 1 accepted, 0 refused. -/
@[extern "np_uv_ctx_connect6"] opaque npUvCtxConnect6 (ctx : UInt64)
  (addr : @& ByteArray) (port token timeout : UInt32) : IO UInt32

/-- Submit a name resolution on `ctx`. 1 queued, 0 refused. -/
@[extern "np_uv_ctx_resolve"] opaque npUvCtxResolve (ctx : UInt64) (host : @& String)
  (token : UInt32) : IO UInt32

/-- The `count * 17` bytes of one resolution completed on `ctx`, releasing its slot. -/
@[extern "np_uv_ctx_resolved"] opaque npUvCtxResolved (ctx : UInt64) (token : UInt32) : IO ByteArray

/-- Withdraw a resolution submitted on `ctx`; the statuses are the legacy binding's. -/
@[extern "np_uv_ctx_resolve_cancel"] opaque npUvCtxResolveCancel (ctx : UInt64) (token : UInt32) : IO UInt32

/-- Resolutions `ctx` currently holds. -/
@[extern "np_uv_ctx_resolve_live"] opaque npUvCtxResolveLive (ctx : UInt64) : IO UInt32

/-- Apply `ctx`'s queued submissions and run one iteration, parking at most `timeoutMs`; 0 arms no timer. -/
@[extern "np_uv_ctx_run_once_timeout"] opaque npUvCtxRunOnceTimeout (ctx : UInt64)
  (timeoutMs : UInt32) : IO UInt32

/-- Drain `ctx`'s submissions and run one non-blocking poll. -/
@[extern "np_uv_ctx_run_nowait"] opaque npUvCtxRunNowait (ctx : UInt64) : IO UInt32

/-- End the poll `ctx` is parked in so it re-reads its wheel. -/
@[extern "np_uv_ctx_wheel_wake"] opaque npUvCtxWheelWake (ctx : UInt64) : BaseIO Unit

/-- Watch a signal on `ctx`. 1 submitted, 0 refused. -/
@[extern "np_uv_ctx_signal_watch"] opaque npUvCtxSignalWatch (ctx : UInt64)
  (signum repeating : UInt32) : IO UInt32

/-- Drain `ctx`'s event queue: `(kind, conn, arg)` triples, flat in one array. -/
@[extern "np_uv_ctx_events"] opaque npUvCtxEvents (ctx : UInt64) : IO (Array UInt32)

/-- The bytes accumulated on connection `idx` of `ctx`, clearing them. -/
@[extern "np_uv_ctx_take"] opaque npUvCtxTake (ctx : UInt64) (idx : UInt32) (n : UInt64) : IO ByteArray

/-- Ask `ctx`'s loop to stop and drain. Callable from any thread. -/
@[extern "np_uv_ctx_stop"] opaque npUvCtxStop (ctx : UInt64) : IO Unit

/-- The peer's IPv4 address for connection `idx` of `ctx`, packed into the low 32 bits. -/
@[extern "np_uv_ctx_peer_ipv4"] opaque npUvCtxPeerIpv4 (ctx : UInt64) (idx : UInt32) : IO UInt32

/-- The peer's port for connection `idx` of `ctx`. -/
@[extern "np_uv_ctx_peer_port"] opaque npUvCtxPeerPort (ctx : UInt64) (idx : UInt32) : IO UInt32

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
  deriving DecidableEq, BEq, Hashable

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

/-- One operation parked for the loop to complete: the connection it is on, what it is, the cell its result
lands in, and the route the loop thread delivers on — the submitting step's own shared route. -/
private structure Parked where
  conn : UInt32
  op   : Op
  cell : Task.Join (Except IO.Error Result)
  push : Task.Item → BaseIO Unit
  /-- The computation that parked this operation, when it is attributable. `Runtime.cancel` withdraws the
  registrations of the computation it cancels, so a resolution it abandoned cannot leave a cell for a later
  completion to resolve. Operations whose owner is not recorded carry `none`. -/
  owner : Option Task.Cancel := none

/-- The loop's table: the operations parked for it, and the connections it accepted with no accept parked to
receive them. One lock, because the loop thread and the carriers both touch it — and the `stopped` flag lives
here rather than in a second `IO.Ref` so that the check a registration makes and the sweep a stop makes cannot
happen under two different locks. -/
private structure Table where
  parked  : List Parked := []
  arrived : List UInt32 := []
  stopped : Bool := false

/-- The oldest entry matching `p`, and the table without it. -/
private def Table.takeWhere (t : Table) (p : Parked → Bool) : Option Parked × Table :=
  let rec go : List Parked → List Parked → Option Parked × List Parked
    | [], acc => (none, acc.reverse)
    | x :: xs, acc => if p x then (some x, acc.reverse ++ xs) else go xs (x :: acc)
  let (found, rest) := go t.parked []
  (found, { t with parked := rest })

/-- A listener bound by the shim in this file: the address libuv bound it to, and the loop its connections
belong to. -/
structure Listener where
  private mk ::
  /-- The address bound. -/
  private addr : Std.Net.SocketAddress
  /-- The loop this listener's connections belong to. -/
  private loop : Std.Mutex Table

/-- A connection from this file's listener. -/
structure Conn where
  private mk ::
  /-- The shim's slot index, which is what the C submission names. -/
  private idx : UInt32
  /-- The generation-bearing identity carried by every event. It is what a parked operation matches on, so an
  event naming a previous occupant of this slot cannot resolve this connection. -/
  private id : UInt32
  /-- The loop that owns it. An operation on a connection whose loop has been stopped is refused rather than
  parked: a retired listener's connection is a caller's error, and a hang would report it as a wait. -/
  private loop : Std.Mutex Table

/-- Build a connection from a public id. The low 12 bits are the shallow slot index; the rest is the generation. -/
private def connOf (id : UInt32) (loop : Std.Mutex Table) : Conn :=
  ⟨id &&& 0xFFF, id, loop⟩


/-- The pump thread, when one is driving the loop. A single-carrier driver (`Runtime.run`) drives the loop
itself and starts none; the multi-carrier and virtual-clock entries (`Io.ensurePump`) start one, because their
carriers park on the executor's condvar rather than on the loop. -/
private initialize pumpRef : IO.Ref (Option (_root_.Task (Except IO.Error Unit))) ← IO.mkRef none

/-- The running pump thread's OS thread id, and `none` when no pump is running — before the task's body has
begun, and again once it has exited. The pump task writes it and a carrier reads it through `Io.pumpTid?`, so it
is cross-thread state like the driver flags: a plain `IO.Ref` would be a data race, with the reading thread not
guaranteed to see the write. -/
private initialize pumpTidRef : Std.Mutex (Option Nat) ← Std.Mutex.new none

/-- The next connect token. A token, not the slot index, is what the waiter is registered under: the shim
allocates the slot on the loop thread after the submission, so the carrier cannot know it in advance. -/
private initialize connectNext : IO.Ref UInt32 ← IO.mkRef 1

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
the wheel, newest first. Carriers touch only this queue, which is taken in one pointer swap. A list and not an
`Array`: this cell is global, so everything stored in it is marked, and a marked array is copied by every push —
and a single-carrier driver only drains here once its queues are empty, so a burst of arms is a deep queue. -/
private initialize timerPending : Std.Mutex (List WheelTimer) ← Std.Mutex.new []

/-- The timing wheel, ordered on the deadline. Only the loop's *driver* touches it — the single-carrier driver
or the pump thread, never both at once — so the lock is uncontended; it exists to keep the two from racing if
an entry point changes which one drives, not because two threads share it. The driver drains `timerPending`
into it and reads the earliest deadline and the due timers from it, both `O(log n)`. -/
private initialize wheelRef : Std.Mutex (Std.TreeMap Nat (Array WheelTimer)) ← Std.Mutex.new Std.TreeMap.empty

/-- The next wheel entry's identity, for retiring one timer without touching its neighbours. -/
private initialize timerNextId : IO.Ref Nat ← IO.mkRef 0

/-- A signal waiter: the signum it is for, the cell resolved with that signum when the shim's watcher fires, and
the route the waiter was registered on. One watch at a time for now — the one the signal-driven drain uses. -/
private initialize signalWaiterRef : Std.Mutex (Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit))) ←
  Std.Mutex.new none

/-- Set while a single-carrier driver (`Runtime.run`'s `blockOnIo`) is driving the loop itself: `liveSchedule`
and `startListener` must not start a pump thread, because the driver is the pump. Cleared when the driver
finishes. -/
private initialize driverActiveRef : Std.Mutex Bool ← Std.Mutex.new false

/-- Set to ask a running pump thread to yield to a taking-over driver — it exits without stopping the loop,
which the driver then drives. Reset once the pump has yielded. -/
private initialize pumpQuitRef : Std.Mutex Bool ← Std.Mutex.new false

/-- Read a cross-thread flag under its lock. These flags are set by the driver's thread and read by the pump
thread and by carriers (`liveSchedule`, `ensurePump`), so a plain `IO.Ref` is a data race and the pump can miss
the quit request — which leaves the driver waiting in `takeover` forever, the pump owning the loop, and the
handler running on a carrier instead of the driver's thread. -/
private def flagGet (r : Std.Mutex Bool) : IO Bool := r.atomically do pure (← get)

/-- Set a cross-thread flag under its lock, so the release is visible to the thread that polls it. -/
private def flagSet (r : Std.Mutex Bool) (b : Bool) : IO Unit := r.atomically do set b

/-- The peer's IPv4 address, packed into the low 32 bits; 0 when unavailable. -/
@[extern "np_uv_peer_ipv4"] opaque npUvPeerIpv4 (idx : UInt32) : IO UInt32
/-- The peer's port; 0 when unavailable. -/
@[extern "np_uv_peer_port"] opaque npUvPeerPort (idx : UInt32) : IO UInt32

/-- The peer's socket address, when the shim can read it. -/
def peerAddr (c : Conn) : IO (Option Std.Net.SocketAddress) := do
  let ip ← npUvPeerIpv4 c.idx
  let port ← npUvPeerPort c.idx
  if ip == 0 && port == 0 then return none
  let oct (shift : UInt32) : UInt8 := ((ip >>> shift) &&& 0xFF).toUInt8
  return some (.v4 ⟨⟨#v[oct 24, oct 16, oct 8, oct 0]⟩, port.toUInt16⟩)

namespace Io

/-- The running loop's connection table, if a listener is bound: `startListener` replaces it, and `Io.stop`
retires it. The table is what operations park on and what `dispatch` resolves; it is *not* the loop's driver. -/
private initialize loopRef : IO.Ref (Option (Std.Mutex Table)) ← IO.mkRef none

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

/-- **A stalled read's slot**: the connection's outstanding read and the instant it must be answered by. The
request path writes one entry and the completion erases it; nothing is scheduled, so there is no timer
registration on the hot path at all. The driver sweeps expired slots on its own poll timeout (see
`driveOnce`), which is where the stall bound is enforced. A loop keeps its own slots: a connection belongs to
the loop that accepted it. -/
private structure StallSlot where
  deadline : Nat

/-- The signed reading of an event argument. libuv reports a failure as the negated error code; the shim carries
the argument as a `UInt32` (an immediate scalar, where a boxed `UInt64` allocated one object per field), so the
sign comes back here from two's complement. -/
private def signed (arg : UInt32) : Int :=
  let n := arg.toNat
  if n ≥ 2 ^ 31 then (n : Int) - 2 ^ 32 else (n : Int)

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
own. -/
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
  /-- The OS thread id of the carrier that created the loop, and so the only thread that may drive it. -/
  private owner : Std.Mutex (Option Nat)
  /-- The connection table this loop's events land in. A fresh loop starts with an empty one, so a signal
  completion has a dispatch route before any listener or client operation asks for a table. -/
  private tableRef : IO.Ref (Option (Std.Mutex Table))
  /-- Stalled read slots, this loop's own. -/
  private stallRef : Std.Mutex (Std.TreeMap UInt32 StallSlot)
  /-- Timers carriers handed the loop, newest first, not yet taken into the wheel. -/
  private timerPending : Std.Mutex (List WheelTimer)
  /-- The timing wheel, ordered on the deadline. Its driver alone touches it. -/
  private wheel : Std.Mutex (Std.TreeMap Nat (Array WheelTimer))
  /-- The next wheel entry's identity. -/
  private timerNextId : IO.Ref Nat
  /-- The signal waiter registered on this loop's watcher. -/
  private signalWaiter : Std.Mutex (Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit)))
  /-- The next connect token submitted on this loop. -/
  private connectNext : IO.Ref UInt32
  /-- Bounded polls the owner has run on this context. Diagnostic only: nothing reads it to make a decision. -/
  private polls : Std.Mutex Nat
  /-- The clock this loop's wheel reads: the live one until the first harness arm installs that clock's
  identity token and reading, after which the loop accepts deadlines only from that clock. A loop's wheel has
  one time base at a time, and a loop that has never been handed a harness deadline reads the live clock
  exactly as it always did. -/
  private wheelDomain : Std.Mutex WheelDomain

/-- Build a loop record around a native context handle, owned by `owner`. -/
private def CarrierLoop.create (handle : UInt64) (owner : Option Nat) : IO CarrierLoop := do
  let ownerRef ← Std.Mutex.new owner
  let table ← Std.Mutex.new ({} : Table)
  let tableRef ← IO.mkRef (some table : Option (Std.Mutex Table))
  let stallRef ← Std.Mutex.new (Std.TreeMap.empty : Std.TreeMap UInt32 StallSlot)
  let timerPending ← Std.Mutex.new ([] : List WheelTimer)
  let wheel ← Std.Mutex.new (Std.TreeMap.empty : Std.TreeMap Nat (Array WheelTimer))
  let timerNextId ← IO.mkRef (0 : Nat)
  let signalWaiter ← Std.Mutex.new (none : Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit)))
  let connectNext ← IO.mkRef (1 : UInt32)
  let polls ← Std.Mutex.new (0 : Nat)
  let wheelDomain ← Std.Mutex.new ({} : WheelDomain)
  return ⟨handle, ownerRef, tableRef, stallRef, timerPending, wheel, timerNextId, signalWaiter, connectNext,
    polls, wheelDomain⟩

/-- **A loop with no owner yet**, for the carrier startup path: startup creates one per carrier before the
carrier thread runs, and the carrier records itself with `bindOwner` as its first act. Nothing drives the loop
before that call. -/
def CarrierLoop.newUnbound : IO CarrierLoop := do
  let handle ← npUvCtxNew
  if handle == 0 then
    throw (.userError "Io.CarrierLoop.newUnbound: the shim refused to create a loop context")
  return (← CarrierLoop.create handle none)

/-- Record the calling carrier as `l`'s owner. A loop has one owner; a second carrier claiming it is an error
rather than a quiet takeover. -/
def CarrierLoop.bindOwner (l : CarrierLoop) : IO Unit := do
  let tid := (← IO.getTID).toNat
  let owner ← l.owner.atomically do pure (← get)
  match owner with
  | none => l.owner.atomically do set (some tid)
  | some other =>
      unless other == tid do
        throw (.userError
          s!"Io.CarrierLoop.bindOwner: the loop already belongs to carrier thread {other}, not {tid}")

/-- **A loop of the calling thread's own**: a fresh shim context, owned by this carrier, with empty Lean state. -/
def CarrierLoop.new : IO CarrierLoop := do
  let l ← CarrierLoop.newUnbound
  l.bindOwner
  return l

/-- The native context handle this loop drives, for a caller that must name it. -/
def CarrierLoop.nativeHandle (l : CarrierLoop) : UInt64 := l.handle

/-- The carrier thread that owns this loop, when it has one. -/
def CarrierLoop.ownerTid? (l : CarrierLoop) : IO (Option Nat) := l.owner.atomically do pure (← get)

/-- The reading this loop's wheel compares deadlines against: the harness clock's virtual instant when one
has been installed here, and the live monotone reading otherwise. -/
private def CarrierLoop.wheelNow (l : CarrierLoop) : IO Nat := do
  let d ← l.wheelDomain.atomically do pure (← get)
  match d.harness with
  | some (_, now) => now
  | none          => IO.monoNanosNow

/-- How many times this loop's owner has run one bounded poll of its context (`np_uv_ctx_run_nowait` or
`np_uv_ctx_run_once_timeout`). Diagnostic only: no decision reads it. -/
def CarrierLoop.pollCount (l : CarrierLoop) : IO Nat :=
  l.polls.atomically do pure (← get)

/-- Count one bounded poll the owner just ran. The increment happens after the native call returns, so the
count names completed polls. -/
private def CarrierLoop.notePoll (l : CarrierLoop) : IO Unit :=
  l.polls.atomically do modify (fun n => n + 1)

/-- The loops currently owned by running carriers, keyed by the OS thread id of the owner. A step that
schedules a timer or watches a signal looks its own loop up here; a thread with no entry uses the default
context, which is what keeps the single-loop entry's behavior unchanged. -/
private initialize carrierLoops : Std.Mutex (List (Nat × CarrierLoop)) ←
  Std.Mutex.new ([] : List (Nat × CarrierLoop))

/-- Record `l` as the calling carrier's loop. A thread has at most one. -/
def registerCarrierLoop (l : CarrierLoop) : IO Unit := do
  let tid := (← IO.getTID).toNat
  carrierLoops.atomically do
    set ((← get).filter (fun p => p.1 != tid) ++ [(tid, l)])

/-- Drop `l` from the registry by its handle, whichever thread is retiring it. Teardown does this under the
registry's lock before it frees the context, so a wake can never name a context that has gone. -/
private def forgetCarrierLoop (l : CarrierLoop) : IO Unit := do
  carrierLoops.atomically do
    set ((← get).filter (fun p => (p.2).nativeHandle != l.nativeHandle))

/-- The calling thread's carrier loop, or `none` on a thread with no loop of its own. -/
private def currentCarrierLoop? : IO (Option CarrierLoop) := do
  let tid := (← IO.getTID).toNat
  let loops ← carrierLoops.atomically do pure (← get)
  return (loops.find? (fun p => p.1 == tid)).map (fun p => p.2)

/-- **End a native park on every carrier's loop.** An executor push from a thread that owns no carrier loop
notifies the executor's own park but cannot reach a carrier that is parked in its loop's bounded poll, and that
carrier may be the one that will run the pushed item one loop-iteration earlier. The registry's lock is held
across the wakes, and a carrier removes itself under the same lock before it frees its context, so no wake can
name a context that has already gone. -/
def wakeCarrierLoops : BaseIO Unit :=
  carrierLoops.atomically do
    for p in (← get) do
      npUvCtxWheelWake p.2.nativeHandle

/-- Refuse a drive from a thread other than the loop's owner. A shim context is driven on one thread
(`c/netuv.c:26-34`), so a second driver would race the owner rather than widen it. -/
private def CarrierLoop.requireOwner (l : CarrierLoop) : IO Unit := do
  let owner ← l.owner.atomically do pure (← get)
  match owner with
  | none => pure ()
  | some tid =>
      let here := (← IO.getTID).toNat
      unless here == tid do
        throw (.userError s!"Io.CarrierLoop: a loop is driven only by its owning carrier thread ({tid}), not {here}")

/-- Allocate the next connect token on this loop. A token names the waiter of one connect submitted on the
loop, so two loops cannot consume each other's token space. -/
def CarrierLoop.nextToken (l : CarrierLoop) : IO UInt32 := do
  l.connectNext.modifyGet fun n => (n, n + 1)

/-- **Watch a signal on this loop**, resolving `cell` through the loop's own waiter when the watcher fires. -/
private def CarrierLoop.signalWatch (l : CarrierLoop) (signum : Nat) (repeating : Bool)
    (cell : Task.Join Int) (push : Task.Item → BaseIO Unit) : IO Unit := do
  l.signalWaiter.atomically do
    set (some (signum, cell, push) : Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit)))
  let ok ← npUvCtxSignalWatch l.handle signum.toUInt32 (if repeating then 1 else 0)
  unless ok == 1 do
    l.signalWaiter.atomically do set (none : Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit)))
    throw (.userError "Io.CarrierLoop.signalWatch: the shim refused the signal watch")

/-- Retire one timer of this loop by identity. Used by the scheduler that armed it. -/
def CarrierLoop.liveCancelTimer (l : CarrierLoop) (id : Nat) : IO Unit := do
  let takenPending ← l.timerPending.atomically do
    let ts ← get
    let (hit, rest) := ts.partition (·.id == id)
    set rest
    return hit
  let takenWheel ← l.wheel.atomically do
    let w ← get
    let mut hit : Array WheelTimer := #[]
    let mut w' : Std.TreeMap Nat (Array WheelTimer) := Std.TreeMap.empty
    for (d, ts) in w.toList do
      let (mine, rest) := ts.partition (·.id == id)
      hit := hit ++ mine
      unless rest.isEmpty do w' := w'.insert d rest
    set w'
    return hit
  for t in takenPending ++ takenWheel.toList do t.onCancel

/-- **Arm one live timer on this loop and return the call that retires it.** A loop a harness clock drives
orders every deadline in its wheel against that clock's virtual reading, so a live deadline here would be
compared against a number it was never measured on. The arm is refused loudly, before anything is queued;
a loop with no harness clock keeps its ordinary live path. -/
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
        l.timerPending.atomically do modify ({ id, deadline, cancel, fire, onCancel } :: ·)
  npUvCtxWheelWake l.handle
  return (l.liveCancelTimer id : IO Unit)

/-- **Abort everything waiting on this loop without freeing it**: retire its timers (running each cancellation
continuation), fail its parked operations, and mark its table stopped. The loop stays usable for cleanup, which
is what a teardown needs before its final drain. -/
def CarrierLoop.abortAll (l : CarrierLoop) : IO Unit := do
  let pending ← l.timerPending.atomically do
    let ts ← get; set ([] : List WheelTimer); return ts.reverse
  let wheeled ← l.wheel.atomically do
    let w ← get; set (Std.TreeMap.empty : Std.TreeMap Nat (Array WheelTimer))
    return w.toList.flatMap (fun (_, ts) => ts.toList)
  for t in pending ++ wheeled do
    t.onCancel
  match ← l.tableRef.get with
  | none => pure ()
  | some table =>
      let parked ← table.atomically do
        let t ← get
        let ps := t.parked
        set { t with parked := [], arrived := [], stopped := true }
        return ps
      for p in parked do
        Task.Join.resolveFirst p.cell p.push
          (.error (.userError "Io: the loop aborted an operation that was parked"))

/-- **Ask this loop to stop**: retire its timers and parked operations, then raise the native stop. The owner
frees the context afterwards, and the shim's `npUvCtxFree` closes and drains the loop. -/
def CarrierLoop.stop (l : CarrierLoop) : IO Unit := do
  l.abortAll
  npUvCtxStop l.handle
  npUvCtxWheelWake l.handle

/-- **Park an operation for the loop to complete**, or refuse it because the loop has been stopped. The refusal
is what keeps a retired listener's operation from parking until the process ends. -/
private def register (loop : Std.Mutex Table) (conn : UInt32) (op : Op)
    (cell : Task.Join (Except IO.Error Result)) (push : Task.Item → BaseIO Unit) :
    IO (Except IO.Error Unit) :=
  loop.atomically do
    let t : Table ← get
    if t.stopped then return .error (.userError "Io: the libuv loop has been stopped")
    let entry : Parked := { conn := conn, op := op, cell := cell, push := push }
    set { t with parked := t.parked ++ [entry] }
    return .ok ()

/-- Drop the entry a refused submission left behind, so a later event cannot resolve a cell nothing owns. -/
private def withdraw (loop : Std.Mutex Table) (conn : UInt32) (op : Op) : IO Unit :=
  loop.atomically do
    let (_, t') := (← get).takeWhere (fun p => p.op == op && p.conn == conn)
    set t'

/-- **A raw completion** (defunctionalization experiment): a continuation the loop thread runs *directly* when
the operation completes — no `Join` cell, no `Item`, no inject, no carrier hop. The `Raw` paths measure what
that skip is worth against the `Join`-cell path.

The table parks one completion per `(connection, op)` **in the shim**, as an owned Lean closure pointer. A Lean
`Std.Mutex` table publishes each closure into a persistent reference, which marks the closure and everything it
captures multi-threaded and disables exclusive updates; a C slot does not participate in that classification and
the shim still never calls Lean. The shim's own lock keeps the compound read/modify/write safe. -/
private def opIdx : Op → UInt32
  | .accept   => 0
  | .connect  => 4
  | .read     => 1
  | .write    => 2
  | .shutdown => 3
  | .close    => 5
  -- A resolution has no raw registration; the index is unreachable because only `register` parks it.
  | .resolve  => 0xFF

@[extern "np_raw_register"] opaque npRawRegister (conn : UInt32) (op : UInt32)
  (k : Except IO.Error Result → IO Unit) : IO UInt32

@[extern "np_raw_count"] opaque npRawCount : IO UInt32

@[extern "np_raw_take"] opaque npRawTake (conn : UInt32) (op : UInt32) :
  IO (Option (Except IO.Error Result → IO Unit))

@[extern "np_raw_live"] opaque npRawLive : IO Bool

/-- A context's raw registration: the same registry the legacy exports drive, named by its context handle. -/
@[extern "np_ctx_raw_take"] opaque npRawCtxTake (ctx : UInt64) (conn : UInt32) (op : UInt32) :
  IO (Option (Except IO.Error Result → IO Unit))

/-- Whether a context has any raw registration outstanding. -/
@[extern "np_ctx_raw_live"] opaque npRawCtxLive (ctx : UInt64) : IO Bool

/-- **Park a raw completion** for the loop to run on completion (experiment path). -/
def registerRaw (conn : UInt32) (op : Op) (resume : Except IO.Error Result → IO Unit) : IO Unit := do
  unless (← npRawRegister conn (opIdx op) resume) != 0 do
    throw (IO.userError s!"Io: raw registration refused for connection {conn} (registry uninitialised or index out of range)")

/-- Take and run the raw completion for `conn`/`op` of `ctx`, if one is parked. -/
private def rawResume (ctx : UInt64) (conn : UInt32) (op : Op) (res : Except IO.Error Result) : IO Unit := do
  match ← npRawCtxTake ctx conn (opIdx op) with
  | some resume => resume res
  | none        => pure ()

/-- **Drop a raw registration** without completing it — the loser of a `recvTimeout` race, so a fired deadline
does not leave a read parked that nobody will resume. -/
def withdrawRaw (conn : UInt32) (op : Op) : IO Unit := do
  match ← npRawTake conn (opIdx op) with
  | some _ => pure ()
  | none   => pure ()

/-- Executable checks of the raw registry's ownership protocol: take-once, no take-twice, replace keeps one
entry, withdraw leaves none, and the live count returns to zero. Fails loudly on the first violation. -/
def rawRegistrySelfTest : IO Unit := do
  let _ ← npUvRunOnceTimeout 0   -- create the loop, which initialises the registry's lock
  let k : Except IO.Error Result → IO Unit := fun _ => pure ()
  registerRaw 4000 .read k
  unless (← npRawTake 4000 (opIdx .read)).isSome do
    throw (IO.userError "raw registry: take after register returned none")
  unless (← npRawTake 4000 (opIdx .read)).isNone do
    throw (IO.userError "raw registry: an entry was taken twice")
  registerRaw 4000 .write k
  registerRaw 4000 .write k
  unless (← npRawTake 4000 (opIdx .write)).isSome do
    throw (IO.userError "raw registry: replace left no entry")
  registerRaw 4001 .shutdown k
  withdrawRaw 4001 .shutdown
  unless (← npRawTake 4001 (opIdx .shutdown)).isNone do
    throw (IO.userError "raw registry: withdraw left an entry")
  let n ← npRawCount
  unless n == 0 do
    throw (IO.userError s!"raw registry: {n} entries survive the protocol")
  npUvStop

/-- Hand an accepted connection to the oldest parked accept, or hold it until one registers. -/
private def arrive (loop : Std.Mutex Table) (id : UInt32) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .accept)
    set (if found.isSome then t' else { t' with arrived := t'.arrived ++ [id] })
    return found
  match taken? with
  | some p => Task.Join.resolveFirst p.cell p.push (.ok (.accepted id))
  | none   => pure ()

/-- Fail the oldest parked accept: there is no free connection slot for the connection that arrived. -/
private def noSlot (loop : Std.Mutex Table) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .accept)
    set t'
    return found
  match taken? with
  | some p =>
    Task.Join.resolveFirst p.cell p.push
      (.error (.userError "Io: no free connection slot (the shim's slot table is full)"))
  | none => pure ()

/-- **Register an accept**, taking a connection the loop has already accepted if there is one. Three outcomes:
a connection to hand back in this step (`some` of an `ok` index), a parked operation (`ok none`), or a refusal
because the loop has been stopped. -/
private def claim (l : Listener) (cell : Task.Join (Except IO.Error Result))
    (push : Task.Item → BaseIO Unit) : IO (Except IO.Error (Option UInt32)) :=
  l.loop.atomically do
    let t : Table ← get
    if t.stopped then return .error (.userError "Io: the libuv loop has been stopped")
    match t.arrived with
    | idx :: rest => set { t with arrived := rest }; return .ok (some idx)
    | [] =>
      let entry : Parked := { conn := 0, op := .accept, cell := cell, push := push }
      set { t with parked := t.parked ++ [entry] }
      return .ok none

/-- **A read completed.** The bytes are taken here, on the loop thread, so they are still this connection's; a
failed read closes the connection, because a socket that reported one is not coming back and its slot must.

A completion can arrive with no consumer: a stall sweep or a withdraw takes the read's registration while the
shim keeps the read armed, so the bytes it was parked on still turn up here. Taking them then would consume
their only copy with nobody to hand it to, and the next read on the connection would see the stream as if they
never arrived. So the take happens only once a consumer is bound — the parked table's entry or the raw
registration — and otherwise the bytes stay in the shim's own buffer, where the next submission delivers them.
End of stream carries no bytes and is marked on the connection instead, so leaving it is the same state a
parked read would have found. -/
private def readDone (ctx : UInt64) (loop : Std.Mutex Table) (id : UInt32) (n : Int) : IO Unit := do
  let idx := id &&& 0xFFF
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .read && p.conn == id)
    set t'
    return found
  if n < 0 then
    let e ← libuvError "a socket read failed" n
    match taken? with
    | some p => Task.Join.resolveFirst p.cell p.push (.error e)
    | none   => rawResume ctx idx .read (.error e)
    if (← npUvCtxClose ctx idx) == 0 then
      throw (IO.userError "Io: the shim refused to close a read-broken connection")
  else
    match taken? with
    | some p =>
      let bytes ← npUvCtxTake ctx idx (UInt64.ofNat n.toNat)
      Task.Join.resolveFirst p.cell p.push (.ok (.read (if n == 0 then none else some bytes)))
    | none =>
      match ← npRawCtxTake ctx idx (opIdx .read) with
      | some resume =>
        let bytes ← npUvCtxTake ctx idx (UInt64.ofNat n.toNat)
        resume (.ok (.read (if n == 0 then none else some bytes)))
      | none =>
        pure ()

/-- **A name resolution completed.** The records are exactly `count * 17` bytes; a shorter or longer payload is a
contract defect, reported to the parked caller instead of parsed partially. The slot is released by the shim's
`np_uv_resolved`, which the dispatch thread calls here. -/
private def resolveDone (ctx : UInt64) (loop : Std.Mutex Table) (token count : UInt32) : IO Unit := do
  let bytes ← npUvCtxResolved ctx token
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .resolve && p.conn == token)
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
      Task.Join.resolveFirst p.cell p.push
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
      Task.Join.resolveFirst p.cell p.push (.ok (.resolved addrs))

/-- **A name resolution failed**, with the libuv status that caused it. -/
private def resolveFailed (loop : Std.Mutex Table) (status token : UInt32) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .resolve && p.conn == token)
    set t'
    return found
  if let some p := taken? then
    Task.Join.resolveFirst p.cell p.push (.ok (.resolveFailure (signed status)))
  -- With no registration left, the failure is dropped; a post-cancellation callback is counted by the shim's
  -- late counter, not here.

/-- **An outbound connect succeeded.** The slot is published under the token the carrier registered, so two
connects completing out of order cannot swap their results. -/
private def connectDone (loop : Std.Mutex Table) (id token : UInt32) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .connect && p.conn == token)
    set t'
    return found
  match taken? with
  | some p => Task.Join.resolveFirst p.cell p.push (.ok (.accepted id))
  | none   => pure ()

/-- **An outbound connect failed.** The shim has already closed the slot; the waiter is resolved with the
libuv failure that caused it. -/
private def connectFailed (loop : Std.Mutex Table) (status token : UInt32) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .connect && p.conn == token)
    set t'
    return found
  if let some p := taken? then
    Task.Join.resolveFirst p.cell p.push (.ok (.connectFailure (signed status)))

/-- **A close completed.** The close callback is the only acknowledgement that the native slot has been
released, so a caller that reports a close has to await this event. -/
private def closeDone (loop : Std.Mutex Table) (id : UInt32) : IO Unit := do
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .close && p.conn == id)
    set t'
    return found
  match taken? with
  | some p => Task.Join.resolveFirst p.cell p.push (.ok .done)
  | none   => pure ()

/-- **A write or a shutdown completed.** A failed write closes the connection for the same reason a failed read
does; a failed shutdown does not, because the shim closes the handle on a shutdown's completion either way. -/
private def opDone (ctx : UInt64) (loop : Std.Mutex Table) (id : UInt32) (status : Int) (op : Op) :
    IO Unit := do
  let idx := id &&& 0xFFF
  let taken? ← loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == op && p.conn == id)
    set t'
    return found
  if status == 0 then
    match taken? with
    | some p => Task.Join.resolveFirst p.cell p.push (.ok .done)
    | none   => rawResume ctx idx op (.ok .done)
  else
    let e ← libuvError
      (if op == .write then "a socket write failed" else "shutting a socket's write side down failed") status
    match taken? with
    | some p => Task.Join.resolveFirst p.cell p.push (.error e)
    | none   => rawResume ctx idx op (.error e)
    if op == .write then
      unless (← npUvCtxClose ctx idx) == 1 do
        throw (IO.userError "Io: the shim refused to close a write-broken connection")

/-- A watched signal fired: resolve the waiter registered on `waiter` with the signum, one watch at a time. The
waiter's route was stored when it was registered, so the resumed step takes it exactly as a socket completion's
would. The cell is a parameter because each loop keeps its own; the default context's is `signalWaiterRef`. -/
private def signalFiredOf
    (waiter : Std.Mutex (Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit))))
    (signum : Int) : IO Unit := do
  let w ← waiter.atomically do
    let cur ← get
    set (none : Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit)))
    return cur
  match w with
  | some (_, cell, push) => Task.Join.resolveFirst cell push signum
  | none => pure ()

/-- **Watch a signal on the calling carrier's loop**, or on the default context from a thread that owns no
loop. -/
private def signalWatchDefault (signum : Nat) (repeating : Bool) (cell : Task.Join Int)
    (push : Task.Item → BaseIO Unit) : IO Unit := do
  signalWaiterRef.atomically do
    set (some (signum, cell, push) : Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit)))
  let ok ← npUvSignalWatch signum.toUInt32 (if repeating then 1 else 0)
  unless ok == 1 do
    signalWaiterRef.atomically do set (none : Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit)))
    throw (IO.userError "Io.signalWatch: the shim refused the signal watch")

/-- **Watch a signal**: submit a one-shot or repeating watch to the loop and register the cell the shim's
`EV_SIGNAL` resolves with the signum when it fires. The watch is a submission the loop applies on its own
thread, like every other operation on it; the signal itself ends the loop's park, so no separate wake is needed.
The watch goes to the loop of the carrier the step runs on, so its completion is delivered by that loop's own
driver. -/
def signalWatch (signum : Nat) (repeating : Bool) (cell : Task.Join Int) (push : Task.Item → BaseIO Unit) :
    IO Unit := do
  match ← currentCarrierLoop? with
  | some l => l.signalWatch signum repeating cell push
  | none   => signalWatchDefault signum repeating cell push

/-- **Deliver one batch of shim events**, in the order the shim recorded them. An unrecognised kind, or an
overflowed queue, is a defect in this file's contract with `c/netuv.c` rather than a connection's behaviour, so
it throws and the loop thread dies loudly instead of continuing with a queue it cannot read. `ctx` names the
context the events came from, and `signal` the waiter its watcher registered. -/
private def dispatch (ctx : UInt64) (loop : Std.Mutex Table)
    (signal : Std.Mutex (Option (Nat × Task.Join Int × (Task.Item → BaseIO Unit))))
    (evs : Array UInt32) : IO Unit := do
  let mut i := 0
  while i + 2 < evs.size do
    let kind := evs[i]!
    let conn := evs[i + 1]!
    let arg  := evs[i + 2]!
    i := i + 3
    match kind.toNat with
    | 1 => arrive loop conn                                             -- accepted
    | 2 => readDone ctx loop conn (signed arg)                          -- read completed
    | 3 => opDone ctx loop conn (signed arg) .write                     -- write completed
    | 4 => opDone ctx loop conn (signed arg) .shutdown                  -- shutdown completed
    | 5 => throw (IO.userError "Io: the shim's event queue overflowed; the loop was not being drained")
    | 6 => noSlot loop                                                  -- no free connection slot
    | 7 => signalFiredOf signal (signed conn)                           -- a watched signal fired (signum in conn)
    | 8 => connectDone loop conn arg                                    -- outbound connect succeeded
    | 9 => connectFailed loop conn arg                                  -- outbound connect failed
    | 10 => closeDone loop conn                                        -- native close acknowledged
    | 11 => resolveDone ctx loop conn arg                               -- a name resolution completed
    | 12 => resolveFailed loop conn arg                                 -- a name resolution failed
    | k => throw (IO.userError s!"Io: unknown libuv event kind {k}")

/-- Pop every wheel entry whose deadline has passed, earliest first, leaving only future timers. The map is
keyed on the deadline, so this is one `minEntry?`/`erase` per *due* deadline — `O(k log n)` for `k` due, and a
single `O(log n)` peek when nothing is due — never a scan of the timers still waiting. -/
private partial def popDue (wheel : Std.TreeMap Nat (Array WheelTimer)) (now : Nat)
    (acc : Array WheelTimer) : Std.TreeMap Nat (Array WheelTimer) × Array WheelTimer :=
  match wheel.minEntry? with
  | some (d, ts) =>
    if d ≤ now then popDue (wheel.erase d) now (acc ++ ts)
    else (wheel, acc)
  | none => (wheel, acc)

/-- **Is a listener bound?** Whether the loop has accepted connections whose final bytes it owes — the exit
flush's condition. -/
def hasListener : IO Bool := return (← loopRef.get).isSome

private initialize stallRef : Std.Mutex (Std.TreeMap UInt32 StallSlot) ←
  Std.Mutex.new Std.TreeMap.empty

/-- The earliest slot deadline, if any: the driver folds it into its poll timeout. -/
private def stallNext? : IO (Option Nat) :=
  stallRef.atomically do
    let m ← get
    pure (m.toList.foldl (fun acc (_, s) => match acc with
      | none => some s.deadline
      | some d => some (if s.deadline < d then s.deadline else d)) none)

/-- Whether any raw operation is outstanding (temporary diagnostic). -/
private def stallLive : IO Bool :=
  stallRef.atomically do pure ((← get).size != 0)

/-- Whether any *raw* operation is outstanding. The driver must keep driving the loop while one is, even when its
own executor has nothing to run: a raw completion is the loop's to deliver, and parking on the executor's
condition variable there strands it (the submission's wake reaches the loop, not the executor). -/
private def rawLive : IO Bool :=
  npRawLive

/-- Close the expired slots: take them out under the lock, then withdraw their reads and resume them outside it,
so a late completion is dropped rather than resuming a machine that has moved on. -/
private def sweepDue : IO Bool := do
  let now ← IO.monoNanosNow
  let due ← stallRef.atomically do
    let m ← get
    let due := m.toList.filter (fun (_, s) => s.deadline ≤ now)
    set (due.foldl (fun m (c, _) => m.erase c) m)
    pure due
  for (c, _) in due do
    rawResume 0 c .read (.ok .timedOut)
  pure (!due.isEmpty)

/-- **One pump of the I/O loop**, the loop's only driver. Drain the timers carriers scheduled into the wheel,
fire every one that has come due, run one shim iteration parked on the earliest remaining deadline, and dispatch
what it records to the bound listener's table if there is one. The single-carrier driver (`blockOnIo`) calls
this on its idle step; the pump thread the multi-carrier and virtual-clock entries start loops on it — never
both at once.

`ownedWorkOnly` selects the nothing-to-drive test (see below): `blockOnIo`, which has taken the loop over,
passes `true` so it parks unless its *own* executor has loop work; the pump passes `false` so it keeps serving a
bound listener. Returns `false` when the loop was stopped (the shim's `2`) or when there is nothing to drive, so
a driver with its own park can fall back to it; `true` after a real pump. -/
def driveOnce (ownedWorkOnly : Bool) : IO Bool := do
  let now ← IO.monoNanosNow
  -- A slot whose deadline has passed is closed here, on the driver: its resume enqueues work (or ends the
  -- connection), so the driver returns rather than parking with that work pending.
  if ← sweepDue then return true
  let fresh ← timerPending.atomically do
    let ps ← get
    set ([] : List WheelTimer)
    return ps.reverse
  wheelRef.atomically do
    modify (fun w => fresh.foldl (fun acc t =>
      match acc.get? t.deadline with
      | some ts => acc.insert t.deadline (ts.push t)
      | none    => acc.insert t.deadline #[t]) w)
  let due ← wheelRef.atomically do
    let w ← get
    let (w', due) := popDue w now #[]
    set w'
    return due
  for t in due do
    if ← Task.Cancel.isSet t.cancel then t.onCancel else t.fire
  -- Firing a timer enqueued its continuation on the executor's inject. If any fired, that work is ready now, so
  -- harvest socket events *without* parking and return: the driver runs those continuations before it would
  -- block again. Parking here instead is the hang — the poll cannot see the executor's queue.
  if !due.isEmpty then
    let active ← npUvRunNowait
    match ← loopRef.get with
    | some table => dispatch 0 table signalWaiterRef (← npUvEvents)
    | none => pure ()
    return active != 2
  let wheelDue ← wheelRef.atomically do return (← get).minKey?
  let stallDue ← stallNext?
  let nextDue := match wheelDue, stallDue with
    | none, x => x
    | x, none => x
    | some a, some b => some (if a ≤ b then a else b)
  -- What counts as "nothing to drive" depends on the driver. The **pump** exists to serve a *bound* listener for
  -- a driver that never takes the loop over (`blockOnWith`, the virtual-clock entries): it must keep pumping
  -- while a listener is bound, because the accept that gives it work is registered by a task the pump itself
  -- has not yet run — parking on an empty `parked` table here would strand that accept forever. The
  -- **single-carrier driver** (`blockOnIo`) *has* taken the loop over, so a bound listener it does not own — one
  -- a drained executor left behind — is not work for it: it must condvar-park on its own executor's empty
  -- queues (a bare `Join` wait, like the handlebench's), not loop-park on another executor's listener, or a
  -- reader of the parked count spins on it.
  let nothingOne ← if ownedWorkOnly then
      match ← loopRef.get with
      | none => pure true
      | some table => table.atomically do pure (← get).parked.isEmpty
    else
      pure !(← hasListener)
  -- A raw operation is loop work even though it is not in the Join-based parked table. So is a native
  -- resolution libuv still holds: its callback is delivered only by a loop iteration, and a driver that
  -- claimed there was nothing to drive would strand it until the executor happened to wake again.
  let resolveLive ← npUvResolveLive
  let nothing := nothingOne && !(← rawLive) && resolveLive == 0
  if nothing && nextDue.isNone then
    return false
  -- A single-carrier driver must return to its executor: its program can finish on another carrier,
  -- and a stop arrives from another thread, neither of which a poll blocked until a far timer would
  -- observe. Bound its park; socket events and the wheel wake still cut it short.
  let capMs : Nat := if ownedWorkOnly then 100 else 60000
  let timeoutMs : UInt32 := match nextDue with
    | some d => if d > now then (min capMs (max 1 ((d - now) / 1000000))).toUInt32 else 1
    -- With no deadline but raw work outstanding, block until an event: a raw completion is delivered by the
    -- loop, so an event is what ends the wait. Polling at 1 ms here cost one extra syscall per request — the
    -- write wait, which carries no stall slot — and measured 10 % of C=1 throughput; spinning at zero burns the
    -- core instead.
    | none => if nothing then 0 else (min capMs 1000).toUInt32
  let active ← npUvRunOnceTimeout timeoutMs
  match ← loopRef.get with
  | some table => dispatch 0 table signalWaiterRef (← npUvEvents)
  | none => pure ()
  return active != 2

/-- Close the expired stalled-read slots of `l`, resuming each on this loop's own raw registry. `now` is the
reading the driver already took — the loop's own when a harness clock drives it — so the whole owner step
reads one clock, and a harness run never falls back to the live one here. -/
private def CarrierLoop.sweepDue (l : CarrierLoop) (now : Nat) : IO Bool := do
  let due ← l.stallRef.atomically do
    let m ← get
    let due := m.toList.filter (fun (_, s) => s.deadline ≤ now)
    set (due.foldl (fun m (c, _) => m.erase c) m)
    pure due
  for (c, _) in due do
    rawResume l.handle c .read (.ok .timedOut)
  pure (!due.isEmpty)

/-- **One pump of this carrier's loop.** Drain the timers its carriers handed it, fire every one that has come
due, sweep the stall slots, run one iteration of its native context parked at most on the earliest remaining
deadline, and dispatch what it records into its own table. Only the owning carrier calls this; the shim states
that a context is driven on one thread (`c/netuv.c:26-34`).

`ownedWorkOnly` is the carrier's shape: with no parked operation the loop has nothing to serve, so the call
returns instead of parking. `false` is the pump shape, which keeps serving while a listener is bound. Returns
`true` when it drove the loop and `false` when there is nothing to drive, so the carrier can fall back to its
executor's own park. -/
def CarrierLoop.driveOnce (l : CarrierLoop) (ownedWorkOnly : Bool) : IO Bool := do
  l.requireOwner
  -- The reading the wheel's due test uses, and the base of the poll timeout below. A live loop reads the
  -- monotone clock as before; a loop a harness clock has armed reads that clock's virtual instant, so an
  -- advance moves every harness deadline on this loop without any wall time passing.
  let now ← l.wheelNow
  if ← l.sweepDue now then return true
  let fresh ← l.timerPending.atomically do
    let ps ← get
    set ([] : List WheelTimer)
    return ps.reverse
  l.wheel.atomically do
    modify (fun w => fresh.foldl (fun acc t =>
      match acc.get? t.deadline with
      | some ts => acc.insert t.deadline (ts.push t)
      | none    => acc.insert t.deadline #[t]) w)
  let due ← l.wheel.atomically do
    let w ← get
    let (w', due) := popDue w now #[]
    set w'
    return due
  for t in due do
    if ← Task.Cancel.isSet t.cancel then t.onCancel else t.fire
  if !due.isEmpty then
    let active ← npUvCtxRunNowait l.handle
    l.notePoll
    match ← l.tableRef.get with
    | some table => dispatch l.handle table l.signalWaiter (← npUvCtxEvents l.handle)
    | none => pure ()
    return active != 2
  let wheelDue ← l.wheel.atomically do return (← get).minKey?
  let stallDue ← l.stallRef.atomically do
    let m ← get
    pure (m.toList.foldl (fun acc (_, s) => match acc with
      | none => some s.deadline
      | some d => some (if s.deadline < d then s.deadline else d)) none)
  let nextDue := match wheelDue, stallDue with
    | none, x => x
    | x, none => x
    | some a, some b => some (if a ≤ b then a else b)
  let signalArmed ← l.signalWaiter.atomically do pure (← get).isSome
  let table? ← l.tableRef.get
  let nothingOne ← if ownedWorkOnly then
      match table? with
      | none => pure true
      | some table => table.atomically do pure ((← get).parked.isEmpty && !signalArmed)
    else
      pure (table?.isNone && !signalArmed)
  let rawLive ← npRawCtxLive l.handle
  let resolveLive ← npUvCtxResolveLive l.handle
  let nothing := nothingOne && !rawLive && resolveLive == 0
  if nothing && nextDue.isNone then
    return false
  let capMs : Nat := if ownedWorkOnly then 100 else 60000
  let timeoutMs : UInt32 := match nextDue with
    | some d => if d > now then (min capMs (max 1 ((d - now) / 1000000))).toUInt32 else 1
    | none => if nothing then 0 else (min capMs 1000).toUInt32
  let active ← npUvCtxRunOnceTimeout l.handle timeoutMs
  l.notePoll
  match ← l.tableRef.get with
  | some table => dispatch l.handle table l.signalWaiter (← npUvCtxEvents l.handle)
  | none => pure ()
  return active != 2

/-- **Bring the loop's native context up before any work can use it.** A fresh shim context has no uv loop until
something drives it, and a signal watch submitted before then is refused. The owner runs one non-blocking
iteration here — before the carrier takes any queued task — counts it as a completed poll, and dispatches
whatever it recorded into the loop's own table. -/
def CarrierLoop.bootstrap (l : CarrierLoop) : IO Unit := do
  l.requireOwner
  let _ ← npUvCtxRunNowait l.handle
  l.notePoll
  match ← l.tableRef.get with
  | some table => dispatch l.handle table l.signalWaiter (← npUvCtxEvents l.handle)
  | none => pure ()

/-- **Stop and release this carrier's loop.** Abort what is parked, ask the context to stop, then free it: the
shim's `npUvCtxFree` closes and drains the loop and refuses (0) when a close still owns it, so this never drives
an unbounded drain on the carrier's way out. A refusal is raised rather than dropped: the context still holds
native state, and the carrier that owned it is exiting. -/
def CarrierLoop.shutdownAndFree (l : CarrierLoop) : IO Unit := do
  l.stop
  l.tableRef.set none
  forgetCarrierLoop l
  unless (← npUvCtxFree l.handle) == 1 do
    throw (.userError "Io.CarrierLoop.shutdownAndFree: the shim refused to release the loop context")

/-- The pump thread's loop: drive until the loop is stopped or there is nothing left to drive, or until a
single-carrier driver takes it over (`pumpQuitRef`). -/
private partial def pumpLoop : IO Unit := do
  if ← flagGet pumpQuitRef then pure ()
  else if ← driveOnce false then pumpLoop else pure ()

/-- **Take the loop over for a single-carrier driver.** A pump thread started before the driver began — by the
listener bind or a scheduled timer — is asked to yield (it exits without stopping the loop), and the driver flag
is set so nothing starts another pump while this driver runs. -/
def takeover : IO Unit := do
  flagSet driverActiveRef true
  flagSet pumpQuitRef true
  npUvWheelWake
  match ← pumpRef.get with
  | some t =>
      let _ ← IO.wait t
      pumpRef.set none
  | none => pure ()
  flagSet pumpQuitRef false

/-- **Release the loop** when a single-carrier driver finishes: the flag is cleared so a later listener or timer
can start a pump again. -/
def releaseDriver : IO Unit := flagSet driverActiveRef false

/-- Record the pump thread's id under the lock that makes it safe to read from a carrier. -/
private def pumpTidSet (v : Option Nat) : IO Unit := pumpTidRef.atomically do set v

/-- **The pump thread's OS thread id**, when one is driving the loop, or `none` when none is. Diagnostic only:
a handler reads it to report the thread on the loop beside the carrier running the handler. The pump task
records it with `IO.getTID` *inside* its own body — `IO.asTask` returns before that body runs, so its caller
cannot — and clears it on exit, so a value here names a live thread. -/
def pumpTid? : IO (Option Nat) := pumpTidRef.atomically do pure (← get)

/-- **Start a pump thread** for an entry whose carriers do not drive the loop — the multi-carrier entry and the
virtual-clock driver, whose carriers park on the executor's condvar while real sockets still need a thread on
the loop. No-op while a single-carrier driver is active or a pump is already running. -/
def ensurePump : IO Unit := do
  if ← flagGet driverActiveRef then pure ()
  else
    match ← pumpRef.get with
    | some _ => pure ()
    | none   =>
        let t ← IO.asTask (do
          pumpTidSet (some (← IO.getTID).toNat)
          try
            pumpLoop
          finally
            pumpTidSet none) _root_.Task.Priority.dedicated
        pumpRef.set (some t)

/-- **Retire one timer by identity.** If it is still queued or wheeled it is removed and its cancellation
continuation runs; if the driver has already taken it as due, the caller has set the token, so the driver runs
the cancellation continuation there instead. Callers that set the token before this call (a scope cancel does)
therefore get exactly one of fire and onCancel. -/
private def liveCancelTimerDefault (id : Nat) : IO Unit := do
  let takenPending ← timerPending.atomically do
    let ts ← get
    let (hit, rest) := ts.partition (·.id == id)
    set rest
    return hit
  let takenWheel ← wheelRef.atomically do
    let w ← get
    let mut hit : Array WheelTimer := #[]
    let mut w' : Std.TreeMap Nat (Array WheelTimer) := Std.TreeMap.empty
    for (d, ts) in w.toList do
      let (mine, rest) := ts.partition (·.id == id)
      hit := hit ++ mine
      unless rest.isEmpty do w' := w'.insert d rest
    set w'
    return hit
  for t in takenPending ++ takenWheel.toList do t.onCancel

private def liveScheduleCancelDefault (deadline : Nat) (cancel : Task.Cancel) (fire onCancel : IO Unit) :
    IO (IO Unit) := do
  let id ← timerNextId.modifyGet fun n => (n, n + 1)
  timerPending.atomically (modify ({ id, deadline, cancel, fire, onCancel } :: ·))
  unless ← flagGet driverActiveRef do ensurePump
  npUvWheelWake
  return (liveCancelTimerDefault id : IO Unit)

/-- **Retire one timer by identity** on the calling carrier's loop, or on the default context's wheel from a
thread that owns no loop. -/
def liveCancelTimer (id : Nat) : IO Unit := do
  match ← currentCarrierLoop? with
  | some l => l.liveCancelTimer id
  | none   => liveCancelTimerDefault id

/-- Arm a timer on the calling carrier's loop, returning its retirement call. -/
def liveScheduleCancel (deadline : Nat) (cancel : Task.Cancel) (fire onCancel : IO Unit) : IO (IO Unit) := do
  match ← currentCarrierLoop? with
  | some l => l.liveScheduleCancel deadline cancel fire onCancel
  | none   => liveScheduleCancelDefault deadline cancel fire onCancel

/-- Arm a timer on the calling carrier's loop, or on the default context's wheel from a thread that owns no
loop. The owning carrier's idle step drains and fires it. -/
def liveSchedule (deadline : Nat) (cancel : Task.Cancel) (fire : IO Unit) : IO Unit := do
  let _ ← liveScheduleCancel deadline cancel fire (pure ())

/-- Whether the calling thread owns a carrier loop, so a caller can choose its route before it arms. -/
def ownsCarrierLoop : IO Bool := return (← currentCarrierLoop?).isSome

/-- **Put this loop's wheel on `clockId`'s time base**, recording `now` as its reading the first time. The
decision is one locked step with the live arm's check (`CarrierLoop.liveScheduleCancel`), so either the install
sees a live timer already queued and refuses, or the live arm sees the installed clock and refuses — never
both. A repeat from the same clock leaves the reading already recorded in place; a different clock is refused.
The loop's own `timerPending` and `wheel` are read under that same lock, so a live deadline cannot slip in
between the check and the record. -/
private def CarrierLoop.checkHarnessDomain (l : CarrierLoop) (clockId : WheelClockId) (now : IO Nat) : IO Unit :=
  l.wheelDomain.atomically do
    let d ← get
    match d.harness with
    | some (installed, _) =>
        unless WheelClockId.eq installed clockId do
          throw (.userError
            "Io.armOnOwnCarrierLoop?: this carrier loop is driven by another harness clock; a deadline from a different clock cannot be armed on it")
    | none =>
        let pending ← l.timerPending.atomically do pure (← get).length
        let wheeled ← l.wheel.atomically do pure (← get).toList.length
        unless pending == 0 && wheeled == 0 do
          throw (.userError
            s!"Io.armOnOwnCarrierLoop?: this carrier loop still has {pending + wheeled} live timer(s); installing a harness clock over them would compare them against the wrong reading")
        set { d with harness := some (clockId, now) }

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
An advance of the clock only has to move the instant and end the owner's native park. -/
def armOnOwnCarrierLoop? (clockId : WheelClockId) (now : IO Nat) (instant : Nat) (cancel : Task.Cancel)
    (fire onCancel : IO Unit) (recordMarker : IO Nat) : IO (Option (Nat × IO Unit)) := do
  match ← currentCarrierLoop? with
  | none => return none
  | some l => return some (← l.armHarness clockId now instant cancel fire onCancel recordMarker)

/-- **Abort everything waiting, without stopping the loop**: fail parked operations, retire queued and
wheeled timers (running each cancellation continuation), and mark the table stopped so accepts fail.
The loop stays usable for the cleanup that follows, which is what a deadline needs: a body's close is an
ordinary submission and must not be refused. -/
def abortAll : IO Unit := do
  -- A timer retired here will never fire. Run its cancellation continuation so a sleeper parked
  -- on it is aborted rather than left for a deadline that cannot arrive. This holds even when no
  -- listener bound a loop table: timers are queued independently of one.
  let pending ← timerPending.atomically do
    let ts ← get; set ([] : List WheelTimer); return ts.reverse
  let wheeled ← wheelRef.atomically do
    let w ← get; set (Std.TreeMap.empty : Std.TreeMap Nat (Array WheelTimer)); return w.toList.flatMap (fun (_, ts) => ts.toList)
  for t in pending ++ wheeled do
    t.onCancel
  match ← loopRef.get with
  | none => pure ()
  | some table =>
      let parked ← table.atomically do
        let t ← get
        let ps := t.parked
        set { t with parked := [], arrived := [], stopped := true }
        return ps
      for p in parked do
        Task.Join.resolveFirst p.cell p.push
          (.error (.userError "Io: the loop aborted an operation that was parked"))

/-- **Stop the running loop**: abort parked work and timers (`abortAll`), ask the shim to stop,
and drain the loop. The abort is separate so a deadline can settle waiters while the loop is still
usable by the cleanup that follows: a connection body's close is an ordinary submission. -/
def stop : IO Unit := do
  abortAll
  match ← loopRef.get with
  | none => pure ()
  | some _table => do
      npUvStop
      npUvWheelWake
      -- An active single-carrier driver owns the loop and will drain it; the stopper must not
      -- drive a second pass on the same loop.
      if ← flagGet driverActiveRef then return
      match ← pumpRef.get with
      | some t =>
          let _ ← IO.wait t
          pumpRef.set none
      | none =>
          let mut active ← npUvRunOnceTimeout 0
          while active == 1 do
            active ← npUvRunOnceTimeout 0
      loopRef.set none

/-- **Bind a listener.** The port must be an IPv4 loopback one: the shim binds `127.0.0.1` itself, so a different
address is refused loudly rather than silently binding loopback. A running loop is stopped first (`stop`), and
every published operation on its listener and its connections then fails rather than hanging.

A pump thread is started to drive the loop only if no single-carrier driver is active; when one is — the server
under `Runtime.run` — it drives the loop itself and no second thread is started. -/
def startListener (addr : Std.Net.SocketAddress) (_backlog : UInt32) : IO Listener := do
  let port ← match addr with
    | .v4 a =>
      unless a.addr.octets == #v[127, 0, 0, 1] do
        throw (IO.userError "Io.startListener: the shim binds 127.0.0.1 and no other address")
      pure a.port
    | .v6 _ =>
      throw (IO.userError "Io.startListener: the shim binds the IPv4 loopback address only")
  stop
  let bound ← npUvStart port.toUInt32
  if bound == 0 then
    throw (IO.userError s!"Io.startListener: could not bind 127.0.0.1:{port}")
  let table ← Std.Mutex.new ({} : Table)
  loopRef.set (some table)
  unless ← flagGet driverActiveRef do ensurePump
  return ⟨.v4 ⟨⟨#v[127, 0, 0, 1]⟩, bound.toUInt16⟩, table⟩

/-- **A loop with no listener**, for a client-only program. The shim creates its loop on demand; this installs
the coordination table `connect` parks in and starts the pump unless a single-carrier driver owns the loop. -/
private def clientLoop : IO (Std.Mutex Table) := do
  match ← loopRef.get with
  | some table => return table
  | none =>
    let _ ← npUvRunOnceTimeout 0
    let table ← Std.Mutex.new ({} : Table)
    loopRef.set (some table)
    unless ← flagGet driverActiveRef do ensurePump
    return table

/-- **One outbound connect attempt on either address family.** The shim allocates the slot on its own thread
and reports it under this call's token, so the carrier never sees a slot before it exists. The libuv connect
status is returned as a value (`Except Int Conn`) rather than folded into prose, so the typed wrapper below can
classify a deadline and a resolution wrapper can try the next address. Submission failures stay on
`IO.Error`. -/
private def connectAttempt (addr : Std.Net.SocketAddress) (timeoutMs : UInt32) :
    Task.EAsync IO.Error (Except Int Conn) :=
  ⟨fun k ctx => do
    let table ← clientLoop
    let token ← connectNext.modifyGet fun n => (n, n + 1)
    if token == 0 then
      k (.error (.userError "Io.connect: the connect-token space is exhausted")) ctx
      return
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← register table token .connect cell ctx.resumeShared with
    | .error e => k (.error e) ctx
    | .ok () =>
      let submitted ← match addr with
        | .v4 a =>
          let o := a.addr.octets
          let bits : UInt32 :=
            (o[0]!.toUInt32 <<< 24) ||| (o[1]!.toUInt32 <<< 16) ||| (o[2]!.toUInt32 <<< 8) ||| o[3]!.toUInt32
          npUvConnect bits a.port.toUInt32 token timeoutMs
        | .v6 a =>
          let segs := a.addr.segments.toArray
          let mut bytes := ByteArray.empty
          for i in [:8] do
            let seg := segs[i]!
            bytes := (bytes.push (seg >>> 8).toUInt8).push (seg &&& 0xFF).toUInt8
          npUvConnect6 bytes a.port.toUInt32 token timeoutMs
      if submitted == 0 then
        withdraw table token .connect
        k (.error (.userError "Io.connect: the loop refused a connect submission")) ctx
      else
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => k (match r with
            | .ok (.accepted id)        => .ok (.ok (connOf id table))
            | .ok (.connectFailure st)  => .ok (.error st)
            | .ok _                     => .error (.userError "Io.connect: the loop delivered a mismatched completion")
            | .error e                  => .error e) ctx') ctx⟩

/-- **Connect to a peer**, IPv4 or IPv6, awaited as one of ours. A refused or otherwise failed connect is an
`IO.Error`; the message is libuv's name and status. -/
def connect (addr : Std.Net.SocketAddress) (timeoutMs : UInt32 := 10000) : Task.EAsync IO.Error Conn := do
  match ← connectAttempt addr timeoutMs with
  | .ok c => return c
  | .error status =>
      let e ← Task.EAsync.ofAsync (Task.Async.ofIO (libuvError "a socket connect failed" status))
      throw e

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

/-- **Connect with a typed failure.** A connect deadline is `.timedOut`; every other failure is `.failed` with
libuv's name and status. The deadline is the shim's connect timer, so a stalled peer is the case this reports
without waiting for the OS's own timeout. -/
def connectChecked (addr : Std.Net.SocketAddress) (timeoutMs : UInt32 := 10000) :
    Task.EAsync ConnectFailure Conn := do
  match ← captureConnect (connectAttempt addr timeoutMs) with
  | .error e        => throw (.local (toString e))
  | .ok (.ok c)     => return c
  | .ok (.error st) =>
      let name ← liftIOFail (npUvErrName st.natAbs.toUInt32)
      if name == "ETIMEDOUT" then throw .timedOut
      else throw (.failed s!"{name} ({st})")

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
what lets `Runtime.cancel` attribute and withdraw the registration (and the native submission) of the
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
is seen by the token check here, which then neither registers nor submits. The native submission is only queued
here; the loop applies it on its own thread. A refused submission takes its own registration back under the same
lock, so no completion can later be delivered to a cell nothing owns. -/
private def submitResolve (loop : Std.Mutex Table) (token : UInt32) (host : String)
    (cell : Task.Join (Except IO.Error Result)) (push : Task.Item → BaseIO Unit)
    (owner : Task.Cancel) : IO ResolveSubmit :=
  loop.atomically do
    let t : Table ← get
    if t.stopped then return .refused (.userError "Io: the libuv loop has been stopped")
    if ← owner.isSet then return .cancelled
    let entry : Parked :=
      { conn := token, op := .resolve, cell := cell, push := push, owner := some owner }
    set { t with parked := t.parked ++ [entry] }
    if (← npUvResolve host token) == 0 then
      let (_, t') := (← get).takeWhere (fun p => p.op == .resolve && p.conn == token)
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
  let table ← liftIOResolve clientLoop
  let token ← liftIOResolve (connectNext.modifyGet fun n => (n, n + 1))
  if token == 0 then
    throw (.local "Io.resolveHost: the resolve-token space is exhausted")
  let owner ← Task.EAsync.ofAsync currentCancel
  let cell ← liftIOResolve (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
  let push ← Task.EAsync.ofAsync Task.Async.resumeShared
  match ← liftIOResolve (submitResolve table token host cell push owner) with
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
addresses carry `port`. A resolver refusal is `.failed`; a loop or submission refusal is `.local`. -/
def resolveChecked (host : String) (port : UInt16) :
    Task.EAsync ResolveFailure (Array Std.Net.SocketAddress) :=
  resolveCore host port (pure ())

/-- **Resolve with a registration acknowledgement.** `onRegistered` runs on the submitting carrier after
`uv_getaddrinfo`'s submission is queued and before the operation parks, so a caller that must synchronise on the
registration — a cancellation that has to arrive before the loop applies it, or a control that reads the parked
state — waits on this rather than on a delay. -/
def resolveCheckedOnRegistered (host : String) (port : UInt16) (onRegistered : IO Unit) :
    Task.EAsync ResolveFailure (Array Std.Net.SocketAddress) :=
  resolveCore host port onRegistered

/-- **How many resolutions are parked on the loop right now.** A reading of the Lean-side table, separate from
the native requests libuv holds; `resolveStats` reports both. -/
def parkedResolves : IO Nat := do
  match ← loopRef.get with
  | none => return 0
  | some table => table.atomically do
      let t ← get
      return t.parked.foldl (fun n p => if p.op == .resolve then n + 1 else n) 0

/-- **Record the parked-resolution count at the cancelling computation's outer-handle resolution point.**
`Runtime.cancel` calls this immediately before `Join.resolveFirst`, after the loop withdrawal, so a reading of
`0` states that the cancelled resolution's registration was already gone at the moment its handle was settled. -/
def observeOuterResolve : IO Unit := do
  let n ← parkedResolves
  resolveTelemetryModify fun s => { s with outerResolveParked := n }

/-- The shim's cancellation statuses, kept named so the distinction between "nothing outstanding" and a
genuine refusal is visible at every match. -/
private def cancelStatusQueued   : UInt32 := 1
private def cancelStatusAccepted : UInt32 := 2
private def cancelStatusNothing  : UInt32 := 3

/-- **Withdraw every parked resolution owned by `c`.** `Runtime.cancel` calls this after it sets the token, so a
cancelled computation's registration leaves the table at the cancellation rather than at whatever completion
arrives later. Each withdrawn registration asks the shim to withdraw the submission: one still in the queue is
removed before the loop can apply it; one the loop has claimed is withdrawn in `apply_submit` if the claim is
consumed before `uv_getaddrinfo`, so no request is started and no libuv cancellation applies; and one already
submitted gets a reserved-path cancellation that the loop thread turns into `uv_cancel`, with the request
retained through its callback.

The registration's cell is not settled here. The cancelled computation's own token stops its continuation from
running, and its handle is resolved by the caller's cancellation; settling the inner cell as well could deliver
a second completion to a step whose outer handle is already resolved.

A "nothing outstanding" answer is not a failure: the native request may have completed or may never have been
applied. A genuine refusal is returned, not swallowed, so `Runtime.cancel` can finish the outer handle and the
registry cleanup before surfacing it.

A lookup that has already been applied to libuv cannot be guaranteed never to have started. That case is
reported by the shim's monotone started count and its late-completion count, not asserted away: only the queued
(not-yet-applied) cancellation is deterministic. -/
def cancelResolves (c : Task.Cancel) : IO (Option IO.Error) := do
  match ← loopRef.get with
  | none => return none
  | some table =>
    let taken ← table.atomically do
      let t ← get
      let (mine, rest) := t.parked.partition fun p =>
        p.op == .resolve && (match p.owner with | some o => o.id == c.id | none => false)
      set { t with parked := rest }
      return mine
    let mut refusal : Option IO.Error := none
    for p in taken do
      let status ← npUvResolveCancel p.conn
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
    return refusal

/-- **The resolution counts, in one reading.** `parked` is the Lean table's registrations; `native` is the
requests libuv holds; `started` is the monotone count of `uv_getaddrinfo` invocations, so a per-run delta proves
whether any lookup began; `late` counts callbacks after a cancellation was requested, and is the one
authoritative late reading; the telemetry fields count the withdrawal's own steps. -/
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

/-- Read the resolution counts. Diagnostics only: `parked` and the native counters are read under their own
locks, not as one transaction with each other. -/
def resolveStats : IO ResolveStats := do
  let parked ← parkedResolves
  let native ← npUvResolveLive
  let started ← npUvResolveStarted
  let late ← npUvResolveLate
  let t ← resolveTelemetry.atomically do pure (← get)
  return { parked := parked, native := native.toNat, started := started.toNat, late := late.toNat,
           withdrawn := t.withdrawn, queuedRemoved := t.queuedRemoved,
           cancelRequested := t.cancelRequested, noOutstanding := t.noOutstanding,
           cancelRefused := t.cancelRefused, parkedAtOuterResolve := t.outerResolveParked }

private def captureResolveResult {α : Type} (a : Task.EAsync ResolveFailure α) :
    Task.EAsync IO.Error (Except ResolveFailure α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- **Resolve with the established `IO.Error` surface.** The resolver's refusal and the local failure both become
a descriptive error; a caller that needs the distinction uses `resolveChecked`. -/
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
ended. -/
def abortRead (c : Conn) : IO Bool := do
  let taken? ← c.loop.atomically do
    let (found, t') := (← get).takeWhere (fun p => p.op == .read && p.conn == c.id)
    set t'
    return found
  match taken? with
  | some p =>
      Task.Join.resolveFirst p.cell p.push
        (.error (.userError "Io: the connection was closed while a read was parked"))
      return true
  | none => return false

/-- The address this listener is bound to — the one libuv reported at bind time, so an ephemeral port is the one
the OS chose rather than the zero that asked for it. -/
def sockName (l : Listener) : IO Std.Net.SocketAddress := return l.addr

/-- **Accept, awaited as one of ours.** A connection libuv has already accepted but that no accept has claimed
is returned in this step; otherwise the operation parks on a cell the loop thread resolves when a connection
arrives. An accept that the loop can no longer complete is a failure rather than a wait. -/
def accept (l : Listener) : Task.EAsync IO.Error Conn :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    match ← claim l cell ctx.resumeShared with
    | .error e      => k (.error e) ctx
    | .ok (some id) => k (.ok (connOf id l.loop)) ctx
    | .ok none =>
      (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
        (fun r ctx' => k (match r with
          | .ok (.accepted id) => .ok (connOf id l.loop)
          | .ok _               => .error (.userError "Io.accept: the loop delivered a mismatched completion")
          | .error e            => .error e) ctx') ctx⟩

/-- **Accept, raw**: the callback form of `accept`, for compiled machines. An already-arrived connection is
handed over in this step; otherwise the accept parks and the loop delivers the resume through `push` — the
app's inject — when a connection arrives. A resume therefore runs as an executor item on a carrier, never on
the loop thread. -/
def acceptRaw (l : Listener) (push : Task.Item → BaseIO Unit)
    (resume : Except IO.Error Conn → IO Unit) : IO Unit := do
  let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
  match ← claim l cell push with
  | .error e       => resume (.error e)
  | .ok (some id) => resume (.ok (connOf id l.loop))
  | .ok none =>
    let ctx := Task.Ctx.at (← Task.Cancel.new) (fun _ it => push it) push {} 0
    Task.Join.onReady cell ctx (fun r _ => resume (match r with
      | .ok (.accepted id) => .ok (connOf id l.loop)
      | .ok _               => .error (.userError "Io.acceptRaw: the loop delivered a mismatched completion")
      | .error e            => .error e))

/-- **Accept without waiting**: a connection the loop has already accepted and no accept has claimed, or `none`.
This is the non-blocking attempt `Runtime.serveUntilStopped` polls with, so its cost is the table's lock and not
a scheduling round; a connection still in the kernel's backlog is `none` until the loop reports it, which is the
same interval the polling driver already lives with. -/
def tryAccept (l : Listener) : IO (Option Conn) :=
  l.loop.atomically do
    let t ← get
    match t.arrived with
    | id :: rest => set { t with arrived := rest }; return (some (connOf id l.loop))
    | []          => return none

/-- **Receive up to `size` bytes**, `none` at end of stream. The read is submitted and the operation parks; the
loop thread's own `uv_read_stop` after each read is what makes this one read per call rather than a stream.
`recvCore` is the shared body; `onRegistered` runs on the submitting step once the read is registered and its
native submission was accepted, before the operation parks. -/
private def recvCore (c : Conn) (size : UInt64) (onRegistered : IO Unit) :
    Task.EAsync IO.Error (Option ByteArray) :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let push := ctx.resumeShared
    match ← register c.loop c.id .read cell push with
    | .error e => k (.error e) ctx
    | .ok () =>
      if (← npUvRead c.idx size) == 0 then
        withdraw c.loop c.id .read
        k (.error (.userError "Io.Conn.recv: the loop refused a read submission")) ctx
      else
        onRegistered
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => k (match r with
            | .ok (.read d) => .ok d
            | .ok _         => .error (.userError "Io.Conn.recv: the loop delivered a mismatched completion")
            | .error e      => .error e) ctx') ctx⟩

def recv (c : Conn) (size : UInt64) : Task.EAsync IO.Error (Option ByteArray) :=
  recvCore c size (pure ())

/-- **Receive, with a registration acknowledgement.** `onRegistered` runs after the read's partition entry exists
and its native submission was accepted, and before the read parks. A reader that must know its native read is in
place — a teardown that may have to abort it — waits on this instead of on a delay. -/
def recvOnRegistered (c : Conn) (size : UInt64) (onRegistered : IO Unit) :
    Task.EAsync IO.Error (Option ByteArray) :=
  recvCore c size onRegistered

/-- **A submission the loop refused owns its own cleanup.** This path never reaches `readDone`/`opDone` — no
completion will arrive — so the primitive closes the connection here, and a shim that refuses the close too is
raised: the alternative is a connection left open with a step that has ended. -/
private def closeOnRefusal (c : Conn) (what : String) : IO Unit := do
  unless (← npUvClose c.idx) == 1 do
    throw (IO.userError s!"Io: the shim refused the cleanup close of connection {c.idx} after {what}")

/-- **Receive, raw** (defunctionalization experiment): like `recv`, but `resume` runs *on the loop thread* —
no `Join` cell, `Item`, inject or carrier hop. The bytes arrive by the same `read`/`readDone` shim path; only the
delivery is different. This and `sendRaw` measure what the `Join`-cell delivery costs against a direct resume. -/def recvRaw (c : Conn) (size : UInt64) (resume : Except IO.Error (Option ByteArray) → IO Unit) : IO Unit := do
  registerRaw c.idx .read (fun r => resume (match r with
    | .ok (.read d) => .ok d
    | .ok _         => .error (.userError "Io.recvRaw: the loop delivered a mismatched completion")
    | .error e      => .error e))
  unless (← npUvRead c.idx size) != 0 do
    withdrawRaw c.idx .read
    closeOnRefusal c "a refused read submission"
    resume (.error (.userError "Io.recvRaw: the loop refused a read submission"))

/-- **Read with a swept stall bound**: register the read, record the slot, and let the driver expire it. The
resume type matches `recvTimeoutRaw`'s, so a caller's match is unchanged. -/
def recvStallRaw (c : Conn) (d : Std.Time.Millisecond.Offset) (size : UInt64)
    (resume : Option (Except IO.Error (Option ByteArray)) → IO Unit) : IO Unit := do
  let now ← IO.monoNanosNow
  stallRef.atomically do
    modify (·.insert c.idx { deadline := now + d.toInt.toNat * 1000000 })
  -- Registered directly rather than through `recvRaw`, whose wrapper maps any non-`read` result to an error:
  -- the sweep's `timedOut` must arrive here as `none`, the driver's timeout signal.
  registerRaw c.idx .read (fun r => do
    stallRef.atomically do modify (·.erase c.idx)
    match r with
    | .ok .timedOut    => resume none
    | .ok (.read d)    => resume (some (Except.ok d))
    | .ok _            => resume (some (Except.error (.userError "Io.recvStallRaw: the loop delivered a mismatched completion")))
    | .error e         => resume (some (Except.error e)))
  unless (← npUvRead c.idx size) != 0 do
    withdrawRaw c.idx .read
    closeOnRefusal c "a refused read submission"
    resume (some (Except.error (.userError "Io.recvStallRaw: the loop refused a read submission")))

/-- **Receive with a stall deadline**, awaited as one of ours. `none` means the deadline expired; `some none`
is end of stream. The deadline uses the driver's own stall sweep, so no live clock is read in the client. -/
def recvStall (c : Conn) (d : Std.Time.Millisecond.Offset) (size : UInt64) :
    Task.EAsync IO.Error (Option (Option ByteArray)) :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error (Option (Option ByteArray)))))
    let push := ctx.resumeShared
    monadLift (recvStallRaw c d size fun r =>
      let out : Except IO.Error (Option (Option ByteArray)) :=
        match r with
        | none             => .ok none
        | some (.ok d)     => .ok (some d)
        | some (.error e)  => .error e
      Task.Join.resolveFirst cell push out)
    (Task.Async.await
      (show Task.Task (Except IO.Error (Option (Option ByteArray))) from ⟨cell, ctx.cancel⟩)).step
      (fun r ctx' => k r ctx') ctx⟩

/-- **Send, raw** (experiment): like `send`, with the completion run on the loop thread. A refused submission
resumes an error rather than dropping the continuation: a write that never happened is not a completion. -/
def sendRaw (c : Conn) (data : ByteArray) (resume : Except IO.Error Unit → IO Unit) : IO Unit := do
  registerRaw c.idx .write (fun r => resume (match r with
    | .ok _    => .ok ()
    | .error e => .error e))
  unless (← npUvWrite c.idx data) != 0 do
    withdrawRaw c.idx .write
    closeOnRefusal c "a refused write submission"
    resume (.error (.userError "Io.sendRaw: the loop refused a write submission"))

/-- **Sleep, raw**: resume after `d` on the clock's `schedule` (passed in so this file does not import the
clock seam — the same seam `recvTimeoutRaw` arms through). One timer, one resume, on the thread the clock's
timer fires on; the `Cancel` is made here so the deadline can be cancelled by the clock's own machinery, but
nothing here cancels it. -/
def sleepRaw (schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit)
    (d : Std.Time.Millisecond.Offset) (resume : IO Unit) : IO Unit := do
  let cancel ← Task.Cancel.new
  schedule d cancel resume

/-- **Close, raw** (experiment): close the connection's handle on the loop thread. The result is `true` when
the shim accepted the submission, `false` when it refused -- a caller that reports a clean close must read it,
because a refused close left the handle's end unreported. -/
def closeRaw (c : Conn) : IO Bool := return (← npUvClose c.idx) == 1

/-- **Close a connection a step is done with, loudly.** The cleanup a failed write or an end of stream owes:
`closeRaw` answers `false` when the loop refuses the submission (the loop is stopped, or its submission queue
is full, `MAX_SUBMIT`), and that refusal leaves the connection open while the step that owned it has ended —
a state no reader of the connection can be told about. So the refusal is raised rather than discarded, naming
the connection; a caller that genuinely has nothing to do with a refusal is the loop's own teardown, which has
already ended. -/
def closeAfterFailure (c : Conn) : IO Unit := do
  unless ← closeRaw c do
    throw (IO.userError
      s!"Io.closeAfterFailure: the loop refused the cleanup close of connection {c.idx} — it is left open")

/-- **Receive with a deadline, raw**: race a read against a timer armed via `schedule` (a clock's `schedule`,
passed in so this file does not import the clock seam). The first to fire wins: a completed read cancels the
timer and resumes `some` of its outcome -- `.ok` with the read, `.error` with its failure, so a reset is not
mistaken for an orderly end of stream; the deadline withdraws the parked read and resumes `none` (stalled). The
`won` cell is the first-wins guard — the timer's fire and the read's completion can race on different threads
(a live loop thread against a harness driver's advance). -/
def recvTimeoutRaw (c : Conn)
    (schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit)
    (d : Std.Time.Millisecond.Offset) (size : UInt64)
    (resume : Option (Except IO.Error (Option ByteArray)) → IO Unit) : IO Unit := do
  let won ← Std.Mutex.new false
  let timerCancel ← Task.Cancel.new
  schedule d timerCancel (do
    let first ← won.atomically do
      if ← get then pure false else do set true; pure true
    if first then do
      withdrawRaw c.idx .read
      resume none)
  recvRaw c size (fun r => do
    Task.Cancel.set timerCancel
    let first ← won.atomically do
      if ← get then pure false else do set true; pure true
    if first then resume (some r))

/-- **Send all chunks, raw** (experiment): a vectored write whose completion runs on the loop thread. A refused
submission resumes an error rather than dropping the continuation, exactly as `sendRaw`. -/
def sendAllRaw (c : Conn) (chunks : Array ByteArray) (resume : Except IO.Error Unit → IO Unit) : IO Unit := do
  registerRaw c.idx .write (fun r => resume (match r with
    | .ok _    => .ok ()
    | .error e => .error e))
  unless (← npUvWritev c.idx chunks) != 0 do
    withdrawRaw c.idx .write
    closeOnRefusal c "a refused write submission"
    resume (.error (.userError "Io.sendAllRaw: the loop refused a write submission"))

/-- **Send one buffer**, awaiting its completion. The bytes are copied into memory the write request owns at the
submission, so the caller's buffer can go away before the write finishes. -/
def send (c : Conn) (data : ByteArray) : Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let push := ctx.resumeShared
    match ← register c.loop c.id .write cell push with
    | .error e => k (.error e) ctx
    | .ok () =>
      if (← npUvWrite c.idx data) == 0 then
        withdraw c.loop c.id .write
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
the second waits on the peer's delayed ACK. -/
def sendAll (c : Conn) (chunks : Array ByteArray) : Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let push := ctx.resumeShared
    match ← register c.loop c.id .write cell push with
    | .error e => k (.error e) ctx
    | .ok () =>
      if (← npUvWritev c.idx chunks) == 0 then
        withdraw c.loop c.id .write
        k (.error (.userError "Io.Conn.sendAll: the loop refused a write submission")) ctx
      else
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => k (match r with
            | .ok .done => .ok ()
            | .ok _     => .error (.userError "Io.Conn.sendAll: the loop delivered a mismatched completion")
            | .error e  => .error e) ctx') ctx⟩

/-- **Shut the write side down.** The shim closes the connection's handle on that completion, so the peer reads
the end of stream before the socket goes, and this returns once the shutdown did. -/
def shutdown (c : Conn) : Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let push := ctx.resumeShared
    match ← register c.loop c.id .shutdown cell push with
    | .error e => k (.error e) ctx
    | .ok () =>
      if (← npUvShutdown c.idx) == 0 then
        withdraw c.loop c.id .shutdown
        k (.error (.userError "Io.Conn.shutdown: the loop refused a shutdown submission")) ctx
      else
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => k (match r with
            | .ok .done => .ok ()
            | .ok _     => .error (.userError "Io.Conn.shutdown: the loop delivered a mismatched completion")
            | .error e  => .error e) ctx') ctx⟩

/-- **Close and await the native close acknowledgement.** The shim's close callback is the point at which the
slot is released, so this distinction matters for a caller that reuses a slot or reports a clean close. -/
def closeWait (c : Conn) : Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Result)))
    let push := ctx.resumeShared
    match ← register c.loop c.id .close cell push with
    | .error e => k (.error e) ctx
    | .ok () =>
      if (← npUvClose c.idx) == 0 then
        withdraw c.loop c.id .close
        k (.error (.userError "Io.Conn.closeWait: the loop refused a close submission")) ctx
      else
        (Task.Async.await (show Task.Task (Except IO.Error Result) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => k (match r with
            | .ok .done => .ok ()
            | .ok _     => .error (.userError "Io.Conn.closeWait: the loop delivered a mismatched completion")
            | .error e  => .error e) ctx') ctx⟩

/-- **Close the connection's handle**: the socket goes, the peer's read ends at the FIN, and the shim's slot
comes back. A submission rather than an awaited operation — there is no completion to deliver, and a caller that
closes a connection has nothing left to wait for on it.

Idempotent, and that is why it is safe to close a connection whose write side was already shut down: the shim
checks `uv_is_closing`, so a second close is a no-op that reports success. It fails only when the shim cannot take
the submission at all — a loop that has been stopped, or a full submission queue — where there is nothing the
caller can do but hear it. -/
def close (c : Conn) : IO Unit := do
  if (← npUvClose c.idx) == 0 then
    throw (IO.userError "Io.close: the shim refused to close the connection")

end Io
end LeanIn.Runtime
end

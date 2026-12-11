# 05 - I/O and timers

The runtime does not turn I/O into a Lean callback. The native shim records readiness and completion events into
a loop; a carrier-owned loop drains them; a Lean step resumes as an executor item on a Task route. Time enters as
a clock parameter, and deadlines are per operation rather than properties of a route.
## The loop boundary
The libuv loop belongs to LeanIn and runs on a Lean thread, one iteration at a time. Its callbacks only record
events, and read bytes stay in the connection's own buffer; Lean drains the queue and copies bytes when it takes
them. The shim never calls back into Lean, so no Lean code runs on a thread Lean did not create
([netuv:1-23](../../c/netuv.c#L1-L23)).
Each event names a connection and a kind, and the loop thread alone touches connection state; submissions arrive
under the context lock and are applied in order at the top of the loop iteration
([netuv:29-68](../../c/netuv.c#L29-L68)).
A calling carrier supplies its own loop when it has one; a thread with no carrier loop keeps the default context
and the client loop the single-threaded entry installs
([Io:2968-2985](../../LeanIn/Runtime/Io.lean#L2968-L2985)).
An accepted connection resumes through an executor item on a carrier, never on the loop thread; `acceptRaw` states
that a resume runs as an executor item ([Io:3679-3695](../../LeanIn/Runtime/Io.lean#L3679-L3695)).
## Connections and clients
`Runtime.Io.accept` returns a `Conn`, the runtime's connection handle
([Io:3659-3667](../../LeanIn/Runtime/Io.lean#L3659-L3667)).
`Tcp.Client` is the connected TCP socket surface: a private constructor around a runtime `Conn`, a state cell, a
read slot, the hooks and clock, and the long-lived reader ([Tcp:194-207](../../LeanIn/Net/Tcp.lean#L194-L207)).
The client's read path is one long-lived reader plus a `ReadSlot`: the reader owns every socket read, and
`Tcp.Client.recv?` asks the reader for one read and delegates the wait to the slot
([Tcp:20-27](../../LeanIn/Net/Tcp.lean#L20-L27)).
`Runtime.Io.recv` is one logical completion per call: it submits a read request and parks
([Io:3739-3742](../../LeanIn/Runtime/Io.lean#L3739-L3742)).
The native read can stay armed and read ahead into the connection's own buffer; a zero-length callback leaves it
running, and the buffer cap is the backpressure stop
([netuv:1540-1556](../../c/netuv.c#L1540-L1556)).
A later submission delivers buffered data (or a stored EOF/error); with nothing buffered, it starts a native read
only if one is not already armed ([netuv:2209-2235](../../c/netuv.c#L2209-L2235)).
Taking data restarts reading if the cap stopped it and the connection is not at EOF or in error
([netuv:3054-3057](../../c/netuv.c#L3054-L3057)).
`Tcp.Client.recv?` is the concrete client method; it takes the stop handle and optional deadline and returns the
client outcome ([Tcp:764-780](../../LeanIn/Net/Tcp.lean#L764-L780)).
`Transport.recv?` is the typeclass's generic contract, not the concrete method; it fixes the stop/deadline shape and
the rule that a stop or deadline cancels only the non-consuming readiness wait, never the reader
([docs/transport:20-32](../transport.md#L20-L32)).
## Clocks
A `Clock` is a record of two operations: a monotone reading in nanoseconds and a one-shot wait. `Runtime.sleep`
and `Runtime.withTimeout` take one ([Clock:14-18](../../LeanIn/Runtime/Clock.lean#L14-L18)).
`Clock.live` is the production composition: `IO.monoNanosNow` for the reading, and the libuv timer behind the
seam for the wait.
`HarnessClock` is the other implementation: a virtual instant and sorted pending timers under one mutex, with
`advance` moving to the earliest deadline and firing that timer. Nothing is registered with libuv, and the instant
is read as a number rather than waited out ([Clock:20-23](../../LeanIn/Runtime/Clock.lean#L20-L23)).
On a carrier-owned loop the harness deadline is queued in that carrier's pending timers and the loop's wheel is
given the harness instant; the owner fires it inside the loop's drive, exactly as it fires a live timer, while
`advance` moves the instant and wakes the owners ([Clock:25-31](../../LeanIn/Runtime/Clock.lean#L25-L31)).
The harness instant is a number under a mutex, not a wall-clock reading; advancing it is not sleeping
([Clock:47-49](../../LeanIn/Runtime/Clock.lean#L47-L49)).
`HarnessClock.advance` moves the instant forward and fires a local deadline itself, but a carrier-wheel deadline
only moves the instant and wakes the owners, which fire on their own threads
([Clock:402-406](../../LeanIn/Runtime/Clock.lean#L402-L406)).
## Deadlines and stop
`Transport.recv?` takes a stop handle and an optional deadline, and the result type separates them from the
stream's data: outer `none` is the caller's stop, `some none` is end of stream, and `some (some bytes)` is data;
an expired deadline is `.error .deadline`, a closed client `.error .closed`, and a second concurrent read `.busy`
([docs/transport:20-39](../transport.md#L20-L39)).
The race is over the non-consuming readiness wait only. A stop or deadline winner leaves the long-lived reader
and the slot untouched, so the next caller receives the bytes.
At the raw layer, the deadline is a first-wins race between the read's completion and a timer: a completed read
cancels the timer and resumes its outcome, while the deadline withdraws the parked read registration and resumes
`none` ([Io:3969-4015](../../LeanIn/Runtime/Io.lean#L3969-L4015)).
The VM's read-with-deadline keeps the distinction as a value: it returns `Option (Option ByteArray)`, and a raw
read failure aborts the machine; what a deadline or end of stream means is left to the caller
([VM:345-360](../../LeanIn/Runtime/VM.lean#L345-L360)).
## withTimeout is not a route deadline
`Runtime.withTimeout` is a Task-level race between one `Async` computation and a clock, not a deadline on a route.
`Join.resolveFirst` is the race's resolution rule: two writers are expected, and the first wins
([Time:14-31](../../LeanIn/Runtime/Time.lean#L14-L31)).
The deadline is armed on the clock's wheel as a fire that resolves the cell, not as a spawned task parked on a
sleep. The computation is spawned and its handle kept; when the timer wins, it cancels that computation's token
before resolving the cell with `none`, so queued steps are skipped at fire
([Time:80-115](../../LeanIn/Runtime/Time.lean#L80-L115)).
It does not withdraw a raw read or write already submitted to libuv, and it does not preempt an operation already
running on a blocking or foreign thread; those finish, and the loser's write is ignored. The first writer's
outcome stands ([Time:32-39](../../LeanIn/Runtime/Time.lean#L32-L39)).
`Runtime.serveShared` has no stop or deadline parameter; its body is a connection body, and any per-operation
stop or deadline belongs to the operation above it, not to the route
([Net:1796-1799](../../LeanIn/Runtime/Net.lean#L1796-L1799)).
### From the systems side
Read the loop as a readiness/completion queue owned by a carrier; its owner drains it, and a stop or deadline wins
only the caller's readiness wait. A harness clock is an advanceable number, not a wall clock.
### From the Lean side
`Clock` is two operations; `Clock.live` is the production composition, and `HarnessClock` advances a virtual
instant. `withTimeout` is a `Join.resolveFirst` race over one `Async`, not a route-level deadline.
## References
The transport contract is in [`docs/transport.md`](../transport.md), the pinned client boundary is in
[`docs/pinned-conn.md`](../pinned-conn.md), and the authoring surface is in
[`docs/async-guide.md`](../async-guide.md).

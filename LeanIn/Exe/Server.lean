module

import Std

import LeanIn
import LeanIn.Runtime.Net
import LeanIn.Http.Server

/-!
# An HTTP server on `leanin`'s runtime

Run it with `lake exe server [port]` — the port defaults to 8080. It serves every connection on an executor of
our own, driving `LeanIn.Http.H1`'s pure machine through `LeanIn.Http.Server.serveConn` — a per-connection state
machine compiled by `async`. The protocol is ours as well (parsing, framing, keep-alive and the limits live in
`LeanIn.Http.H1`), and the driver, the accept loop and every await are ours, so a handler runs on one of our
carriers rather than on the stock `Task` pool.

By default the listener is bound inside the program `Runtime.runCarriersWait` runs, so the bind lands on a
carrier and that carrier's own shim context owns the listener and its accepted connections. No separate pump
thread drives the socket loop: the carrier that bound it does.

`--per-loop-listeners` selects the explicit group route instead: `Runtime.serveGroupCarriers` binds the
group's listener(s) and fans out after the first bind. Where TCP SO_REUSEPORT is available each carrier
listens independently; otherwise one acceptor owns the only listening socket and dispatches each client to a
carrier loop. A connection then belongs to the loop that accepted it, which is not necessarily the carrier
that performed the group's initial bind; the group's per-connection record reports that accepted loop from
the connection itself. That route pins the connection to its carrier: the handler's first step is spawned on
the accepting loop's owner, and its socket completions — raw and awaited, including a timeout — are enqueued
for that owner's lane instead of the shared inject, while generic tasks still take the shared route. `--per-loop-listeners=handoff` forces the
single-acceptor fallback on a platform that also supports SO_REUSEPORT.

`Runtime.serveNJoinShared` is the accept loop when `count=N` is given, and `Runtime.serveForeverShared` is the
loop otherwise: both spawn each connection's body on the shared inject, and the finite form awaits every body
before the program returns. `Runtime.serveGroupCarriers` returns the first handler's typed `IO.Error`; in the
unbounded form, that error stops accepting before another request is served. Active-sibling drain is not asserted at
the public boundary; this route makes no promise about when already accepted sibling bodies complete or are
cancelled relative to route return.
-/

open LeanIn
open LeanIn.Http

/-- The reply to any request: the method, path and version echoed back in a small body. -/
def reply (head : H1.Head) : H1.ResponseHead × ByteArray :=
  let body :=
    s!"hello from leanin\nmethod={head.method} path={head.targetString} version={head.version}\n".toUTF8
  let headers := #[("Content-Length", toString body.size)]
  ({ status := 200, reason := "OK", headers }, body)

/-- A test-mode rendezvous between two handler steps: each arrival parks its own machine
    (`VM.ioE`) and the second arrival resumes both, so neither arrival holds a carrier while it
    waits. Test-only, reached only by `--handler-rendezvous`. -/
private structure HandlerRendezvous where
  state : Std.Mutex (Nat × List (Unit → IO Unit))

private def HandlerRendezvous.new : IO HandlerRendezvous := do
  return ⟨← Std.Mutex.new (0, [])⟩

private def HandlerRendezvous.arrive (r : HandlerRendezvous) (k : Unit → IO Unit) : IO Unit := do
  let ready : Option (List (Unit → IO Unit)) ← r.state.atomically do
    let st ← get
    let n := st.1
    let ks := st.2
    if n + 1 >= 2 then
      set (0, ([] : List (Unit → IO Unit)))
      pure (some (ks ++ [k]))
    else
      set (n + 1, ks ++ [k])
      pure none
  match ready with
  | some ks => for kk in ks do kk ()
  | none    => pure ()

private def HandlerRendezvous.await (r : HandlerRendezvous) : LeanIn.Runtime.VM Unit :=
  LeanIn.Runtime.VM.ioE fun kok _ => r.arrive kok

/-- Report the counters the executor already keeps, every 20 000 requests. `taken` is the cumulative items served —
every worker's pool, its owner-only pinned lane, and the shared inject — so `taken / requests` is the number of
scheduling round-trips one request costs. Nothing on the hot path is instrumented but one `IO.Ref` bump. -/
def reportMetrics (e : Sched.Executor LeanIn.Task.Item 256) (hooks : Runtime.Hooks)
    (served : IO.Ref Nat) (t0 : Option Nat) : IO Unit := do
  let n ← served.modifyGet fun n => (n + 1, n + 1)
  if n % 20000 == 0 then
    let s ← e.snapshot
    let fired := ((← e.metrics).getD []).map (fun (cc : Sched.CarrierCounters) => cc.fired) |>.sum
    let pend ← Runtime.pending hooks
    let nsPerReq ← match t0 with
      | some t0 =>
        let t ← IO.monoNanosNow
        pure s!"{(t - t0) / n}"
      | none => pure "test-clock"
    IO.println s!"metrics|requests={n}|taken={s.taken}|takenMilliPerReq={(s.taken * 1000) / n}|fired={fired}|held={s.held}|pending={pend}|nsPerReq={nsPerReq}"

public def main (args : List String) : IO UInt32 := do
  let port : UInt16 :=
    match args with
    | p :: _ => (p.toNat?.getD 8080).toUInt16
    | [] => 8080
  let hooks ← Runtime.Hooks.new
  let workers :=
    args.findSome? (fun a => (a.dropPrefix? "workers=").bind (fun n => n.toNat?)) |>.getD 1
  let e ← Sched.Executor.new LeanIn.Task.Item 256 workers
  let bigstall := args.contains "bigstall"
  -- Test-mode clock selector: a static harness clock, so the driver's read deadlines are armed on
  -- it and no live clock is read. Test-only, reached only by `test-clock`.
  let testClock ←
    if args.contains "test-clock" then some <$> Runtime.HarnessClock.new else pure none
  let clock :=
    match testClock with
    | some hc => Runtime.HarnessClock.clock hc
    | none    => Runtime.Clock.live hooks
  let rendezvous ←
    if args.contains "--handler-rendezvous" then some <$> HandlerRendezvous.new else pure none
  -- `maxMessages` bumped far past the default 100 so keep-alive is not closed mid-benchmark, as the client
  -- harness (one connection, sequential keep-alive) would otherwise measure only the first 100 exchanges.
  let cfg : LeanIn.Http.Server.Config :=
    { h1 := { maxMessages := 1000000000 }, clock := clock,
      stallTimeout := if bigstall then 3600000 else 12000 }
  let quiet := args.contains "quiet"
  -- `metrics` reports, every 20 000 requests, the counters the executor already keeps: `taken` is cumulative
  -- items served (every worker's pool, its owner-only pinned lane, and the shared inject), so `taken / requests`
  -- is the number of scheduling round-trips one request costs. Nothing on the hot path is instrumented — one `IO.Ref` bump per request.
  let metrics := args.contains "metrics"
  let served ← IO.mkRef (0 : Nat)
  -- A test-clock run must not read the live clock anywhere: the metric's elapsed window is left out and the
  -- report prints its clock name instead.
  let metricsT0 : Option Nat ←
    match testClock with
    | some _ => pure none
    | none   => some <$> IO.monoNanosNow
  -- `static` answers with a response built once, so a measurement separates this runtime's cost from the cost of
  -- formatting the echoed body per request.
  let static := args.contains "static"
  -- Test-only knob for the handler-thread contract, not a default server behavior: `--handler-sleep-ms=N` parks
  -- the handler for N ms after it reports its carrier and the pump, so a scenario can observe which carrier
  -- resumes it across a real suspension. Absent, or given as 0, leaves ordinary request handling untouched.
  let handlerSleepMs :=
    args.findSome? (fun a => (a.dropPrefix? "--handler-sleep-ms=").bind (fun n => n.toNat?)) |>.getD 0
  let staticBody : ByteArray := "hello from leanin\nmethod=GET path=/bench version=HTTP/1.1\n".toUTF8
  let staticHead : H1.ResponseHead :=
    { status := 200, reason := "OK", headers := #[("Content-Length", toString staticBody.size)] }
  -- `--per-loop-listeners` selects the explicit group route: one listener per carrier under SO_REUSEPORT,
  -- or one acceptor dispatching to every carrier where it is unavailable, plus a per-connection accepted-loop
  -- field on the handler record. `=handoff` forces the single-acceptor fallback instead of SO_REUSEPORT.
  -- Neither selector is default server behavior, so the ordinary record and route stay unchanged.
  -- The environment gate is the form a scenario can apply unchanged to a base server: base ignores
  -- the variable and keeps its single-listener behavior, while this route reads it. `handoff` also
  -- forces the single-acceptor fallback; any other value selects the automatic reuseport-or-fallback
  -- decision.
  let envGate ← IO.getEnv "LEANIN_PER_LOOP_LISTENERS"
  let groupSelector := args.contains "--per-loop-listeners"
  let forceHandoff := args.contains "--per-loop-listeners=handoff"
    || envGate == some "handoff"
  let perLoop := groupSelector || forceHandoff || envGate.isSome
  let handlerFor (acceptedLoop? : Option Nat) : LeanIn.Http.Server.Handler := fun head _body => do
    if metrics then
      monadLift (reportMetrics e hooks served metricsT0)
    if static then
      return (staticHead, staticBody)
    if quiet then
      pure ()
    else
      let tid ← monadLift (IO.getTID : IO UInt64)
      let pumpTidOpt ← monadLift (Runtime.Io.pumpTid? : IO (Option Nat))
      let pumpTid := pumpTidOpt.map toString |>.getD "none"
      -- The accepted-loop field is printed only for the group route. It comes from the connection itself,
      -- so two connections served by the same handler step can name their own accept loops.
      let loopField :=
        if perLoop then
          match acceptedLoop? with
          | some id => s!" acceptedLoop={id}"
          | none    => " acceptedLoop=none"
        else ""
      monadLift (IO.println s!"  {head.method} {head.targetString} -> 200, on carrier {tid}, pump {pumpTid}{loopField}")
    if handlerSleepMs > 0 then
      Runtime.VM.sleep cfg.clock (Std.Time.Millisecond.Offset.ofNat handlerSleepMs)
    match rendezvous with
    | some r => r.await
    | none   => pure ()
    return reply head
  -- `count=N` serves exactly N connections and then exits: the finite workload a profiler needs, so the process
  -- writes one complete profile instead of being killed mid-run.
  let count? := args.findSome? (fun a =>
    (a.dropPrefix? "count=").bind (fun n => n.toNat?))
  let defaultHandler := handlerFor none
  let body : Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit :=
    fun c => LeanIn.Http.Server.serveConn cfg c defaultHandler
  -- The group route hands each connection to a body over the pinned `PinnedConn`; the loop that accepted it is
  -- read from that connection, not from the handler thread or a process-global reading, so a handoff or
  -- reuseport group can have a connection accepted by any member loop. The buffered handler runs on the pinned
  -- route's buffered loop, which keeps the machine's own response framing and the accepting loop's carrier.
  let pinnedBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let acceptedLoop? ← Runtime.PinnedConn.acceptedLoopId? pc
    LeanIn.Http.Server.serveConnPinned cfg pc (handlerFor acceptedLoop?)
  let routeText : Runtime.ListenerRoute → String
    | .exclusive => "exclusive"
    | .reuseport => "reuseport"
    | .handoff   => "handoff"
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr route => do
    IO.println s!"leanin server listening on {addr}"
    -- Test-only: the group contract's positive control that the selected route really is the handoff one
    -- rather than a reuseport bind that happened to distribute.
    if perLoop then
      IO.println s!"perLoop|route={routeText route}"
  -- The ordinary route binds inside the program the carriers execute, so it lands on a carrier: the listener,
  -- its accepted connections and every socket submission belong to that carrier's own shim context, and that
  -- carrier drives the loop. The explicit group route binds one listener per carrier through
  -- `Runtime.serveGroupCarriers`; a connection belongs to the loop that accepted it, which need not be the
  -- loop that performed the group's initial bind, and the group route keeps that connection's handler and raw
  -- completions on the accepting loop's owner (the route is installed before the body starts).
  let (carriers, outcome) ←
    if perLoop then
      Runtime.serveGroupCarriers e hooks workers (Runtime.loopback port) count? forceHandoff announce pinnedBody
    else
      let prog : LeanIn.Task.EAsync IO.Error Unit := do
        let l ← monadLift (Runtime.Listener.bind (Runtime.loopback port))
        let addr ← monadLift (Runtime.Listener.sockName l)
        monadLift (IO.println s!"leanin server listening on {addr}")
        match count? with
        | some n => Runtime.serveNJoinShared hooks e l n body
        | none   => Runtime.serveForeverShared hooks e l body
      Runtime.runCarriersWait e workers prog
  -- Test-mode observation for the per-carrier loop contract: after the run, report each returned
  -- carrier loop's owner row so a caller can bind the thread that drove the connection's loop to the
  -- placement record. Test-only, reached only by `test-clock`; the default server prints nothing here.
  if testClock.isSome then
    let rows ← carriers.loopObservations
    for row in rows do
      let owner :=
        match row.ownerTid with
        | some tid => s!"some:{tid}"
        | none     => "none"
      IO.println s!"loopObservation|worker={row.workerIndex}|owner={owner}|handle={row.nativeHandle}|polls={row.pollCount}"
  Runtime.Io.stop
  match outcome with
  | .ok _ => return 0
  | .error err =>
    IO.println s!"the accept loop ended: {err}"
    return 1

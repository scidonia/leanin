module

import LeanIn
import LeanIn.Net.Pipe

/-!
# The test-only client for the pipe-pair contract

`lake exe pipeTest c1`, `lake exe pipeTest c2`, `lake exe pipeTest c3`, `lake exe pipeTest c4`, `lake exe pipeTest c5`,
`lake exe pipeTest c6`, `lake exe pipeTest c7`, `lake exe pipeTest c8`, `lake exe pipeTest c9`, `lake exe pipeTest c10`
and `lake exe pipeTest c11` drive the pipe-pair surface. It is a test driver, not library surface: it prints `|`-separated
records and `tests/pipe.sh`
owns the assertions.

**C1 — pair creation and per-end loop ownership.** Two carrier loops are started on two dedicated threads, each
bound to that thread and to its own shim context. The driving thread — which owns neither selected loop —
creates one pipe pair and adopts one end on each selected loop, in turn. For each endpoint the driver reports
the shim's own answer for the context the endpoint's slot actually lives in (`Io.Conn.nativeContext?`, which
contributes only the connection identity and locates its live slot, never the loop argument); for each selected
loop it reports the loop's own native handle and owner thread (`CarrierLoop.nativeHandle`,
`CarrierLoop.ownerTid?`). The pair record and the adoption caller's thread complete the observation. The driver
asserts no relation itself; it reports only what the public operations returned.

Records, one line each and flushed:

* `pipe|pair|ends=2` — both ends of one freshly created pair were created.
* `pipe|adopt|caller=<tid>|first=a|second=b` — the thread that adopted both ends, and the adoption order.
* `pipe|loop|name=<a|b>|tid=<n>|ctx=<n>` — each selected loop's owner thread and native context handle.
* `pipe|end|name=<a|b>|ctx=<n>` — the native context each adopted endpoint's slot actually lives in.

A refusal before both ends are adopted prints `pipeTest|c1|error=<text>` on stderr and exits 1. A premise the
scenario cannot express — the two selected loops sharing a native context or an owner thread — is a setup
failure and exits 2.

**C2 — successive partial reads preserve the peer-written bytes.** One fresh pair is adopted one end per selected
loop. On the peer end the driver writes the fixed 32-byte payload
`00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef` through the public
`Pipe.connectedStream` adapter, advancing by the count each completed write reports until the whole payload is
supplied; on the opposite adopted end it reads through the same adapter, capping each call at five bytes, until
the payload's bytes have all arrived. It reports the write and each successive read:

* `pipe|write|bytes=<hex>|accepted=<decimal>` — the payload, hex-encoded, and the cumulative total accepted by the
  completed write-all operation through the peer's adapter.
* `pipe|read|index=<decimal>|bytes=<hex>` — one successive read from the receiving end, in call order, with its
  zero-based index and the hex of the chunk it returned.

A refusal before the payload is written or read — an adoption, write or read failure, an early end of stream, or
an empty chunk — prints `pipeTest|c2|error=<text>` on stderr and exits 1. An indistinct-loop premise is a setup
failure and exits 2.

**C3 — end of stream follows the peer's final bytes.** One fresh pair is adopted one end per selected loop. On the
peer end the driver writes the fixed 32-byte payload through the public `Pipe.connectedStream` adapter, advancing
by the count each completed write reports until the whole payload is supplied, and then shuts that end's write
side down through the public `Runtime.Io.shutdown`, awaiting its completion. On the opposite adopted end it reads
through the same adapter, capping each call at five bytes, and continues past the payload's bytes until the
adapter reports end of stream. It reports the write, each read and the end-of-stream observation:

* `pipe|write|bytes=<hex>|accepted=<decimal>` — the payload, hex-encoded, and the cumulative total accepted by the
  completed write-all operation through the peer's adapter.
* `pipe|read|index=<decimal>|bytes=<hex>` — one successive read from the receiving end, in call order, with its
  zero-based index and the hex of the chunk it returned.
* `pipe|eof|after=<decimal>|chunks=<decimal>` — the receiving end's end-of-stream observation, with the cumulative
  number of bytes received before it and the number of read records that preceded it.

A refusal before the payload is written, the peer's write side is shut down, or end of stream is observed — an
adoption, write or shutdown failure, a read failure, an early end of stream, an empty chunk where end of stream
was expected, or no end of stream within the driver's bounded read budget — prints `pipeTest|c3|error=<text>` on
stderr and exits 1. An indistinct-loop premise is a setup failure and exits 2.

**C4 — shutting down one end's sending direction leaves its receiving direction usable.** One fresh pair is
adopted one end per selected loop. The caller end writes the fixed 32-byte forward payload through its public
`Pipe.connectedStream` adapter, then shuts down only its sending direction through the public `Runtime.Io.shutdown`
and awaits that completion. The peer end reads the forward payload through its own adapter: the bytes arrive even
though the caller's sending direction has closed. The peer then writes the distinct fixed 32-byte reverse payload
through its adapter, and the caller end reads the reverse payload through the same adapter whose sending direction
it shut down. It reports both writes, the shutdown, and every read on each direction:

* `pipe|write|dir=forward|bytes=<hex>|accepted=<decimal>` — the forward payload, hex-encoded, and the cumulative
  total accepted by the completed write-all operation through the caller end's adapter.
* `pipe|shutdown|end=caller|dir=send` — the caller end's sending direction was shut down through
  `Runtime.Io.shutdown` and its completion awaited.
* `pipe|read|dir=forward|index=<decimal>|bytes=<hex>` — one successive read from the peer end, in call order, with
  its zero-based index and the hex of the chunk it returned.
* `pipe|write|dir=reverse|bytes=<hex>|accepted=<decimal>` — the reverse payload, hex-encoded, and the cumulative
  total accepted by the completed write-all operation through the peer end's adapter.
* `pipe|read|dir=reverse|index=<decimal>|bytes=<hex>` — one successive read from the caller end, in call order,
  with its zero-based index and the hex of the chunk it returned.

A refusal before the forward payload is written, the caller's sending direction is shut down, the forward payload
is read back, the reverse payload is written, or the reverse payload is read — an adoption, write, shutdown or
read failure, or an early end of stream where bytes were expected — prints `pipeTest|c4|error=<text>` on stderr
and exits 1. An indistinct-loop premise is a setup failure and exits 2.
-/

open LeanIn

namespace PipeTest

/-- A one-shot completion latch, so a thread waits without polling a clock. -/
private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit :=
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit :=
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def optNat : Option Nat → String
  | some n => toString n
  | none   => "-"

private def optCtx : Option UInt64 → String
  | some h => toString h
  | none   => "-"

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- Lower-case hexadecimal of every byte, with no separators. -/
private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

/-- One carrier loop on a dedicated thread. The thread binds and registers the loop, puts its wheel on a virtual
time base, publishes it, then services it with the loop's own blocking drive: a submission or the retiring
side's stop ends the park natively, so neither the drive nor this harness reads the live clock. On the way out —
including a drive failure — the owner thread releases the loop itself; the adopter only reads the published
handle, context and owner. The owner takes any requested snapshot before a drive and runs it after that drive
returns, so the snapshot follows a drive that began after the request and after that drive's dispatch ran every
completion it delivered. -/
private structure LoopHunt where
  lp        : IO.Ref (Option LeanIn.Runtime.Io.CarrierLoop)
  done      : Std.Mutex Bool
  ready     : Latch
  snapshots : Std.Mutex (List (IO Unit))
  task      : _root_.Task (Except IO.Error Unit)

private def startLoop : IO LoopHunt := do
  let lpRef ← IO.mkRef (none : Option LeanIn.Runtime.Io.CarrierLoop)
  let done ← Std.Mutex.new false
  let ready ← Latch.new
  let snapshots ← Std.Mutex.new ([] : List (IO Unit))
  let task ← IO.asTask (do
      try
        let lp ← LeanIn.Runtime.Io.CarrierLoop.new
        try
          lp.bootstrap
          LeanIn.Runtime.Io.registerCarrierLoop lp
          -- `driveOnce` reads this loop's wheel reading unconditionally. A loop with no harness domain would
          -- read `IO.monoNanosNow`, so install the virtual domain before the first drive: one dummy deadline
          -- records the `pure 0` reading, and its retirement leaves the domain in place with no timer.
          let clockId ← LeanIn.Runtime.Io.WheelClockId.fresh
          let dummyCancel ← LeanIn.Task.Cancel.new
          match ← LeanIn.Runtime.Io.armOnOwnCarrierLoop? clockId (pure 0) 0 dummyCancel
              (pure ()) (pure ()) (pure 0) with
          | some (_, retire) => retire
          | none =>
              throw (.userError "pipeTest: the dedicated carrier loop was not registered for its virtual clock")
          lpRef.set (some lp)
          ready.signal
          let mut go := true
          while go do
            -- The pump shape parks natively when there is nothing to serve; a submission or the retiring
            -- side's stop ends the park, and the virtual wheel domain keeps `driveOnce` off the live clock.
            -- A snapshot another thread requested is taken before this drive and run after it returns: the
            -- drive began after the request, so it applied every submission the request followed, and its
            -- dispatch has already run every completion it delivered when the action reads.
            let pending ← snapshots.atomically do
              let ps ← get
              set ([] : List (IO Unit))
              return ps
            let _ ← lp.driveOnce false
            for act in pending do act
            go := !(← done.atomically do return (← get))
        finally
          -- The owner thread releases the loop even when its drive failed.
          lp.shutdownAndFree
      catch e =>
        -- A setup failure must not strand the thread that waits for publication.
        ready.signal
        throw e) _root_.Task.Priority.dedicated
  return { lp := lpRef, done := done, ready := ready, snapshots := snapshots, task := task }

/-- Retire one loop. Signal `done` first, then wake the loop's owner through the runtime's internal owner wake
so its blocking drive returns at once; the owner thread leaves its loop and frees the context itself. A wake of
a loop whose owner has already released it is a no-op, so this is safe on a loop that finished early. The
thread's own failure takes precedence over a wake failure, because it is the one that explains the exit. -/
private def stopLoop (h : LoopHunt) : IO (Option IO.Error) := do
  h.done.atomically do set true
  let stopFailure : Option IO.Error ←
    match ← h.lp.get with
    | some lp =>
        try
          LeanIn.Runtime.Io.wakeCarrierLoop lp
          pure none
        catch e => pure (some e)
    | none => pure none
  match ← IO.wait h.task with
  | .ok _    => pure stopFailure
  | .error e => pure (some e)

/-- Run `act` on the loop's owning thread after a `driveOnce` returns, and wait for it to have run. The owner
takes the request only from its own drive loop, before the drive it will run the action after, so that drive
began after the request: it has applied every submission enqueued before it and its dispatch has run every
completion it delivered when `act` reads. A failure of `act` wakes the waiter before it ends the owner's loop,
so the caller cannot be left waiting on it. -/
private def LoopHunt.snapshot (h : LoopHunt) (act : IO Unit) : IO Unit := do
  let served ← Latch.new
  h.snapshots.atomically do
    modify (fun ps => ps.concat (do
      try
        act
      finally
        served.signal))
  served.wait

/-- A failure a scenario reports apart: a premise it could not set up, or an operation's refusal. -/
private inductive ScenarioFailure where
  | setup (text : String)
  | scenario (text : String)

private structure C1Observation where
  tidA      : Option Nat
  tidB      : Option Nat
  ctxA      : UInt64
  ctxB      : UInt64
  callerTid : Nat
  firstCtx  : Option UInt64
  secondCtx : Option UInt64

private def observeC1 : IO (Except ScenarioFailure C1Observation) := do
  let a ← startLoop
  let b ← startLoop
  a.ready.wait
  b.ready.wait
  let observed ←
    try
      let lpA? ← a.lp.get
      let lpB? ← b.lp.get
      match lpA?, lpB? with
      | some lpA, some lpB => do
          let tidA ← lpA.ownerTid?
          let tidB ← lpB.ownerTid?
          let ctxA := lpA.nativeHandle
          let ctxB := lpB.nativeHandle
          -- A premise the scenario cannot express: the two selected loops must be distinct contexts owned by
          -- distinct threads, or an endpoint's reported context could not distinguish them.
          if ctxA == ctxB || tidA == tidB then
            pure (.error (.setup
              s!"the two selected loops are not distinct: ctx={ctxA},{ctxB} tid={optNat tidA},{optNat tidB}"))
          else do
            let callerTid := (← IO.getTID).toNat
            let (left, right) ← LeanIn.Net.Pipe.pair
            let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let program : LeanIn.Task.EAsync IO.Error
                (LeanIn.Runtime.Conn × LeanIn.Runtime.Conn) := do
              try
                let first ← LeanIn.Net.Pipe.End.adopt left lpA
                let second ← LeanIn.Net.Pipe.End.adopt right lpB
                return (first, second)
              catch e =>
                -- Adoption consumes an end. Disposing both is idempotent, and it closes the end a failed
                -- adoption never reached.
                monadLift (LeanIn.Net.Pipe.End.dispose left)
                monadLift (LeanIn.Net.Pipe.End.dispose right)
                throw e
            -- The virtual-clock driver: `now` is a constant and the executor is unmetered, so no reading is
            -- taken; unlike `Runtime.run` this creates and drives no loop of its own, so no other wheel on this
            -- thread can reach the live clock either.
            match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
            | .error err => pure (.error (.scenario (toString err)))
            | .ok (first, second) => do
                let firstCtx ← LeanIn.Runtime.Conn.nativeContext? first
                let secondCtx ← LeanIn.Runtime.Conn.nativeContext? second
                pure (.ok { tidA, tidB, ctxA, ctxB, callerTid, firstCtx, secondCtx })
      | _, _ => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  let failA ← stopLoop a
  let failB ← stopLoop b
  let teardown := match failA, failB with
    | some err, _ => some err
    | _, some err => some err
    | none, none  => none
  match teardown with
  | some err =>
      -- A loop that did not release cleanly is reported before any relation is read from it.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC1 : IO UInt32 := do
  match ← observeC1 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c1|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c1|error={text}"
      return 1
  | .ok o =>
      say "pipe|pair|ends=2"
      say s!"pipe|adopt|caller={o.callerTid}|first=a|second=b"
      say s!"pipe|loop|name=a|tid={optNat o.tidA}|ctx={o.ctxA}"
      say s!"pipe|loop|name=b|tid={optNat o.tidB}|ctx={o.ctxB}"
      say s!"pipe|end|name=a|ctx={optCtx o.firstCtx}"
      say s!"pipe|end|name=b|ctx={optCtx o.secondCtx}"
      return 0

/-! ## C2 — the peer end's write and the receiver's successive partial reads -/

/-- The fixed 32-byte payload C2 and C3 use: the 16-byte sequence
`00017c7fff8081fe0123456789abcdef`, twice. -/
private def fixedPayload : ByteArray :=
  ByteArray.mk #[
    0x00, 0x01, 0x7c, 0x7f, 0xff, 0x80, 0x81, 0xfe, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
    0x00, 0x01, 0x7c, 0x7f, 0xff, 0x80, 0x81, 0xfe, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef]

/-- Write the whole buffer through the adapter, advancing by the count each completed write accepted, and return
the cumulative count accepted. A write that accepts nothing, reports more bytes than it was handed, or never
finishes is a failure rather than a silently truncated payload. -/
private def writeAllAux (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (carrier : LeanIn.Runtime.Conn) (bytes : ByteArray) (off total : Nat) :
    Nat → LeanIn.Task.EAsync IO.Error Nat
  | 0 =>
      throw (.userError
        s!"pipeTest: the peer end accepted no complete payload after {total} of {bytes.size} bytes")
  | fuel + 1 =>
      if off >= bytes.size then
        pure total
      else do
        let accepted ← stream.write carrier (bytes.extract off bytes.size)
        if accepted == 0 then
          throw (.userError s!"pipeTest: the peer end accepted no bytes at offset {off} of {bytes.size}")
        else if accepted > bytes.size - off then
          throw (.userError
            s!"pipeTest: the peer end reported {accepted} accepted bytes for the remaining {bytes.size - off}")
        else
          writeAllAux stream carrier bytes (off + accepted) (total + accepted) fuel

private def writeAll (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (carrier : LeanIn.Runtime.Conn) (bytes : ByteArray) : LeanIn.Task.EAsync IO.Error Nat :=
  writeAllAux stream carrier bytes 0 0 1024

/-- Read through the adapter until `total` bytes have arrived, capping each call at `cap`, and return every
chunk it returned in call order. An end of stream, an empty chunk, or a chunk beyond the requested cap before
the payload is complete is a failure rather than a fabricated or truncated read. -/
private def readChunksAux (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (carrier : LeanIn.Runtime.Conn) (cap total received : Nat) (chunks : Array ByteArray) :
    Nat → LeanIn.Task.EAsync IO.Error (Array ByteArray)
  | 0 =>
      throw (.userError s!"pipeTest: the receiving end delivered only {received} of {total} bytes")
  | fuel + 1 =>
      if received >= total then
        pure chunks
      else do
        let want := min cap (total - received)
        match ← stream.read carrier want.toUInt64 with
        | none =>
            throw (.userError
              s!"pipeTest: the receiving end reached end of stream after {received} of {total} bytes")
        | some chunk =>
            if chunk.size == 0 then
              throw (.userError
                s!"pipeTest: the receiving end returned an empty chunk after {received} of {total} bytes")
            else if chunk.size > want then
              throw (.userError
                s!"pipeTest: the receiving end returned {chunk.size} bytes for a {want}-byte request")
            else
              readChunksAux stream carrier cap total (received + chunk.size) (chunks.push chunk) fuel

private def readChunks (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (carrier : LeanIn.Runtime.Conn) (cap total : Nat) :
    LeanIn.Task.EAsync IO.Error (Array ByteArray) :=
  readChunksAux stream carrier cap total 0 #[] 1024

private structure C2Observation where
  accepted : Nat
  chunks   : Array ByteArray

private def observeC2 : IO (Except ScenarioFailure C2Observation) := do
  let a ← startLoop
  let b ← startLoop
  a.ready.wait
  b.ready.wait
  let observed ←
    try
      match ← a.lp.get, ← b.lp.get with
      | some lpA, some lpB => do
          let tidA ← lpA.ownerTid?
          let tidB ← lpB.ownerTid?
          -- The same premise C1 cannot express: an endpoint's owner can only be read from loops that are
          -- distinct native contexts owned by distinct threads.
          if lpA.nativeHandle == lpB.nativeHandle || tidA == tidB then
            pure (.error (.setup
              s!"the two selected loops are not distinct: ctx={lpA.nativeHandle},{lpB.nativeHandle} tid={optNat tidA},{optNat tidB}"))
          else do
            let (left, right) ← LeanIn.Net.Pipe.pair
            let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let stream := LeanIn.Net.Pipe.connectedStream
            let payload := fixedPayload
            let program : LeanIn.Task.EAsync IO.Error C2Observation := do
              try
                let peer ← LeanIn.Net.Pipe.End.adopt left lpA
                let receiver ← LeanIn.Net.Pipe.End.adopt right lpB
                let accepted ← writeAll stream peer payload
                let chunks ← readChunks stream receiver 5 payload.size
                return { accepted := accepted, chunks := chunks }
              catch e =>
                -- Adoption consumes an end. Disposing both is idempotent, and it closes the end a failed
                -- adoption never reached.
                monadLift (LeanIn.Net.Pipe.End.dispose left)
                monadLift (LeanIn.Net.Pipe.End.dispose right)
                throw e
            -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives
            -- no loop of its own, so the two selected loops are the only ones servicing the endpoint operations.
            match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
            | .error err => pure (.error (.scenario (toString err)))
            | .ok observation => pure (.ok observation)
      | _, _ => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  let failA ← stopLoop a
  let failB ← stopLoop b
  let teardown := match failA, failB with
    | some err, _ => some err
    | _, some err => some err
    | none, none  => none
  match teardown with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC2 : IO UInt32 := do
  match ← observeC2 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c2|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c2|error={text}"
      return 1
  | .ok o =>
      say s!"pipe|write|bytes={hexBytes fixedPayload}|accepted={o.accepted}"
      let mut index := 0
      for chunk in o.chunks do
        say s!"pipe|read|index={index}|bytes={hexBytes chunk}"
        index := index + 1
      return 0

/-! ## C3 — end of stream follows the peer's final bytes -/

/-- Read through the adapter until it reports end of stream, capping each call at `cap` and returning every chunk
it returned in call order together with the cumulative byte count. A read failure, an empty chunk, or a chunk
beyond the requested cap is a failure, as is end of stream before the peer's `expected` accepted bytes have
arrived: end of stream is the observation this scenario exists for, so it must follow those bytes rather than
replace them. The absence of end of stream within the bounded read budget is a driver bound rather than a clock. -/
private def readUntilEofAux (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (carrier : LeanIn.Runtime.Conn) (cap expected received : Nat) (chunks : Array ByteArray) :
    Nat → LeanIn.Task.EAsync IO.Error (Array ByteArray × Nat)
  | 0 =>
      throw (.userError
        s!"pipeTest: the receiving end did not report end of stream after {received} bytes")
  | fuel + 1 => do
      match ← stream.read carrier cap.toUInt64 with
      | none =>
          if received < expected then
            throw (.userError
              s!"pipeTest: the receiving end reached end of stream after {received} of {expected} bytes")
          else
            pure (chunks, received)
      | some chunk =>
          if chunk.size == 0 then
            throw (.userError
              s!"pipeTest: the receiving end returned an empty chunk after {received} bytes instead of end of stream")
          else if chunk.size > cap then
            throw (.userError
              s!"pipeTest: the receiving end returned {chunk.size} bytes for a {cap}-byte request")
          else
            readUntilEofAux stream carrier cap expected (received + chunk.size) (chunks.push chunk) fuel

private def readUntilEof (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (carrier : LeanIn.Runtime.Conn) (cap expected : Nat) :
    LeanIn.Task.EAsync IO.Error (Array ByteArray × Nat) :=
  readUntilEofAux stream carrier cap expected 0 #[] 1024

private structure C3Observation where
  accepted : Nat
  chunks   : Array ByteArray
  received : Nat

private def observeC3 : IO (Except ScenarioFailure C3Observation) := do
  let a ← startLoop
  let b ← startLoop
  a.ready.wait
  b.ready.wait
  let observed ←
    try
      match ← a.lp.get, ← b.lp.get with
      | some lpA, some lpB => do
          let tidA ← lpA.ownerTid?
          let tidB ← lpB.ownerTid?
          -- The same premise C1 and C2 cannot express: an endpoint's owner can only be read from loops that are
          -- distinct native contexts owned by distinct threads.
          if lpA.nativeHandle == lpB.nativeHandle || tidA == tidB then
            pure (.error (.setup
              s!"the two selected loops are not distinct: ctx={lpA.nativeHandle},{lpB.nativeHandle} tid={optNat tidA},{optNat tidB}"))
          else do
            let (left, right) ← LeanIn.Net.Pipe.pair
            let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let stream := LeanIn.Net.Pipe.connectedStream
            let payload := fixedPayload
            let program : LeanIn.Task.EAsync IO.Error C3Observation := do
              try
                let peer ← LeanIn.Net.Pipe.End.adopt left lpA
                let receiver ← LeanIn.Net.Pipe.End.adopt right lpB
                let accepted ← writeAll stream peer payload
                LeanIn.Runtime.Io.shutdown peer
                let (chunks, received) ← readUntilEof stream receiver 5 accepted
                return { accepted := accepted, chunks := chunks, received := received }
              catch e =>
                -- Adoption consumes an end. Disposing both is idempotent, and it closes the end a failed
                -- adoption never reached.
                monadLift (LeanIn.Net.Pipe.End.dispose left)
                monadLift (LeanIn.Net.Pipe.End.dispose right)
                throw e
            -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives
            -- no loop of its own, so the two selected loops are the only ones servicing the endpoint operations.
            match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
            | .error err => pure (.error (.scenario (toString err)))
            | .ok observation => pure (.ok observation)
      | _, _ => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  let failA ← stopLoop a
  let failB ← stopLoop b
  let teardown := match failA, failB with
    | some err, _ => some err
    | _, some err => some err
    | none, none  => none
  match teardown with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC3 : IO UInt32 := do
  match ← observeC3 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c3|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c3|error={text}"
      return 1
  | .ok o =>
      say s!"pipe|write|bytes={hexBytes fixedPayload}|accepted={o.accepted}"
      let mut index := 0
      for chunk in o.chunks do
        say s!"pipe|read|index={index}|bytes={hexBytes chunk}"
        index := index + 1
      say s!"pipe|eof|after={o.received}|chunks={o.chunks.size}"
      return 0

/-! ## C4 — shutting down one end's sending direction leaves its receiving direction usable -/

/-- The fixed 32-byte payload C4's peer end writes back, so the two directions carry distinct bytes and a read can
only reconstruct the direction it came from: the 16-byte sequence `0123456789abcdeffedcba9876543210`, twice. -/
private def reversePayload : ByteArray :=
  ByteArray.mk #[
    0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10,
    0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10]

private structure C4Observation where
  forwardAccepted : Nat
  forwardChunks   : Array ByteArray
  reverseAccepted : Nat
  reverseChunks   : Array ByteArray

private def observeC4 : IO (Except ScenarioFailure C4Observation) := do
  let a ← startLoop
  let b ← startLoop
  a.ready.wait
  b.ready.wait
  let observed ←
    try
      match ← a.lp.get, ← b.lp.get with
      | some lpA, some lpB => do
          let tidA ← lpA.ownerTid?
          let tidB ← lpB.ownerTid?
          -- The same premise C1-C3 cannot express: an endpoint's owner can only be read from loops that are
          -- distinct native contexts owned by distinct threads.
          if lpA.nativeHandle == lpB.nativeHandle || tidA == tidB then
            pure (.error (.setup
              s!"the two selected loops are not distinct: ctx={lpA.nativeHandle},{lpB.nativeHandle} tid={optNat tidA},{optNat tidB}"))
          else do
            let (left, right) ← LeanIn.Net.Pipe.pair
            let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let stream := LeanIn.Net.Pipe.connectedStream
            let program : LeanIn.Task.EAsync IO.Error C4Observation := do
              try
                let caller ← LeanIn.Net.Pipe.End.adopt left lpA
                let peer ← LeanIn.Net.Pipe.End.adopt right lpB
                let forwardAccepted ← writeAll stream caller fixedPayload
                -- Shut down only the caller's sending direction, and await the shim's completion before the peer
                -- answers: the handle stays open, so the caller can still receive.
                LeanIn.Runtime.Io.shutdown caller
                let forwardChunks ← readChunks stream peer 5 fixedPayload.size
                let reverseAccepted ← writeAll stream peer reversePayload
                let reverseChunks ← readChunks stream caller 5 reversePayload.size
                return { forwardAccepted := forwardAccepted, forwardChunks := forwardChunks,
                         reverseAccepted := reverseAccepted, reverseChunks := reverseChunks }
              catch e =>
                -- Adoption consumes an end. Disposing both is idempotent, and it closes the end a failed
                -- adoption never reached.
                monadLift (LeanIn.Net.Pipe.End.dispose left)
                monadLift (LeanIn.Net.Pipe.End.dispose right)
                throw e
            -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives
            -- no loop of its own, so the two selected loops are the only ones servicing the endpoint operations.
            match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
            | .error err => pure (.error (.scenario (toString err)))
            | .ok observation => pure (.ok observation)
      | _, _ => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  let failA ← stopLoop a
  let failB ← stopLoop b
  let teardown := match failA, failB with
    | some err, _ => some err
    | _, some err => some err
    | none, none  => none
  match teardown with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC4 : IO UInt32 := do
  match ← observeC4 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c4|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c4|error={text}"
      return 1
  | .ok o =>
      say s!"pipe|write|dir=forward|bytes={hexBytes fixedPayload}|accepted={o.forwardAccepted}"
      say "pipe|shutdown|end=caller|dir=send"
      let mut forwardIndex := 0
      for chunk in o.forwardChunks do
        say s!"pipe|read|dir=forward|index={forwardIndex}|bytes={hexBytes chunk}"
        forwardIndex := forwardIndex + 1
      say s!"pipe|write|dir=reverse|bytes={hexBytes reversePayload}|accepted={o.reverseAccepted}"
      let mut reverseIndex := 0
      for chunk in o.reverseChunks do
        say s!"pipe|read|dir=reverse|index={reverseIndex}|bytes={hexBytes chunk}"
        reverseIndex := reverseIndex + 1
      return 0

/- ## C5 — each adopted end is closed by the loop that owns it, and one end's close leaves the other live -/

/-- What C5 observes for the two adopted ends: the loop selected for each end and its owner thread, the native
context each end's live slot names before its own close, and the slot lookup the shim answers after each close
completion, so an end's liveness is read back from the identity rather than carried beside the connection. -/
private structure C5Observation where
  tidCaller           : Option Nat
  tidPeer             : Option Nat
  loopCallerCtx       : UInt64
  loopPeerCtx         : UInt64
  callerCtx           : UInt64
  peerCtx             : UInt64
  callerAfterClose    : Option UInt64
  peerAfterCallerClose : Option UInt64
  peerAfterPeerClose  : Option UInt64

private def observeC5 : IO (Except ScenarioFailure C5Observation) := do
  let a ← startLoop
  let b ← startLoop
  a.ready.wait
  b.ready.wait
  let observed ←
    try
      match ← a.lp.get, ← b.lp.get with
      | some lpA, some lpB => do
          let tidA ← lpA.ownerTid?
          let tidB ← lpB.ownerTid?
          -- The same premise C1-C4 cannot express: an endpoint's live slot owner only distinguishes the two
          -- ends if each was adopted on its own distinct native context, owned by its own thread.
          if lpA.nativeHandle == lpB.nativeHandle || tidA == tidB then
            pure (.error (.setup
              s!"the two selected loops are not distinct: ctx={lpA.nativeHandle},{lpB.nativeHandle} tid={optNat tidA},{optNat tidB}"))
          else do
            let (left, right) ← LeanIn.Net.Pipe.pair
            let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let stream := LeanIn.Net.Pipe.connectedStream
            let program : LeanIn.Task.EAsync IO.Error C5Observation := do
              try
                let caller ← LeanIn.Net.Pipe.End.adopt left lpA
                let peer ← LeanIn.Net.Pipe.End.adopt right lpB
                -- Each end's live slot names the loop that opened it, read back through the shim.
                let callerCtx ←
                  match ← monadLift (LeanIn.Runtime.Conn.nativeContext? caller) with
                  | some h => pure h
                  | none =>
                      throw (.userError "pipeTest: the caller end's live slot named no owner context before its close")
                let peerCtx ←
                  match ← monadLift (LeanIn.Runtime.Conn.nativeContext? peer) with
                  | some h => pure h
                  | none =>
                      throw (.userError "pipeTest: the peer end's live slot named no owner context before its close")
                -- Close the caller end through its adapter, awaiting the shim's close acknowledgement. That
                -- acknowledgement is the callback that retires the end's slot, so its completion is the point
                -- from which the slot must no longer be found.
                stream.close caller
                let callerAfterClose ← monadLift (LeanIn.Runtime.Conn.nativeContext? caller)
                (match callerAfterClose with
                 | some h =>
                     throw (.userError
                       s!"pipeTest: the caller end's live slot still named context {h} after its close completed")
                 | none => pure ())
                -- The peer end is a different slot on a different loop: its close was not submitted, so its
                -- live slot must still be there and still name the context it was opened in.
                let peerAfterCallerClose ← monadLift (LeanIn.Runtime.Conn.nativeContext? peer)
                (match peerAfterCallerClose with
                 | none =>
                     throw (.userError "pipeTest: closing the caller end released the peer end's live slot")
                 | some h =>
                     if h != peerCtx then
                       throw (.userError
                         s!"pipeTest: the peer end's live slot moved from context {peerCtx} to {h} when the caller end closed")
                     else pure ())
                -- The peer is independently closable: its own close completes, and only then its slot is gone.
                stream.close peer
                let peerAfterPeerClose ← monadLift (LeanIn.Runtime.Conn.nativeContext? peer)
                (match peerAfterPeerClose with
                 | some h =>
                     throw (.userError
                       s!"pipeTest: the peer end's live slot still named context {h} after its close completed")
                 | none => pure ())
                return { tidCaller := tidA, tidPeer := tidB,
                         loopCallerCtx := lpA.nativeHandle, loopPeerCtx := lpB.nativeHandle,
                         callerCtx := callerCtx, peerCtx := peerCtx,
                         callerAfterClose := callerAfterClose,
                         peerAfterCallerClose := peerAfterCallerClose,
                         peerAfterPeerClose := peerAfterPeerClose }
              catch e =>
                -- Adoption consumes an end. Disposing both is idempotent, and it closes the end a failed
                -- adoption never reached.
                monadLift (LeanIn.Net.Pipe.End.dispose left)
                monadLift (LeanIn.Net.Pipe.End.dispose right)
                throw e
            -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives
            -- no loop of its own, so the two selected loops are the only ones servicing the endpoint operations.
            match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
            | .error err => pure (.error (.scenario (toString err)))
            | .ok observation => pure (.ok observation)
      | _, _ => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  let failA ← stopLoop a
  let failB ← stopLoop b
  let teardown := match failA, failB with
    | some err, _ => some err
    | _, some err => some err
    | none, none  => none
  match teardown with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

/-- The slot a close observation found: `none` when the shim no longer carries a live slot for that identity,
or the context of the slot it still names. -/
private def optSlot : Option UInt64 → String
  | some h => s!"ctx={h}"
  | none   => "none"

private def runC5 : IO UInt32 := do
  match ← observeC5 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c5|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c5|error={text}"
      return 1
  | .ok o =>
      say s!"pipe|loop|name=caller|tid={optNat o.tidCaller}|ctx={o.loopCallerCtx}"
      say s!"pipe|loop|name=peer|tid={optNat o.tidPeer}|ctx={o.loopPeerCtx}"
      say s!"pipe|end|name=caller|ctx={o.callerCtx}"
      say s!"pipe|end|name=peer|ctx={o.peerCtx}"
      say s!"pipe|close|name=caller|ctx={o.callerCtx}"
      say s!"pipe|released|name=caller|ctx={o.callerCtx}|slot={optSlot o.callerAfterClose}"
      say s!"pipe|live|name=peer|ctx={o.peerCtx}|slot={optSlot o.peerAfterCallerClose}"
      say s!"pipe|close|name=peer|ctx={o.peerCtx}"
      say s!"pipe|released|name=peer|ctx={o.peerCtx}|slot={optSlot o.peerAfterPeerClose}"
      return 0

/-! ## C6 — a producer's write backpressures while the receiver stops draining, then completes

The producer end is adopted on one selected loop and the receiver end on the other. The pair C6 creates is
bounded before it exists: a test-only one-shot setting asks the shim for a 4096-byte `SO_SNDBUF` and `SO_RCVBUF`
on both descriptors, reads each effective value back, and refuses the pair — closing both descriptors — rather
than falling back to host defaults when any set or query fails, an effective value is not positive, or an
effective value exceeds 65536 bytes. The driver hands the producer end the whole 2 MiB payload as **one** write
through `Runtime.Io.sendRaw` and does not wait for it, then submits a zero-length write on the same connection.
That zero-length write only wakes the loop: its own completion says nothing about the earlier write and is never
used as an ordering barrier, because the shim reports it at application time while the nonempty write's
completion arrives asynchronously.

The receiver drains one fixed 4096-byte slice and submits no further read. The driver then has the producer
loop's owner take a snapshot of the write's one-shot outcome **after** that loop's `driveOnce` has returned: the
drive's dispatch has already run every completion it delivered, so an outcome still unset at the snapshot is not
an event waiting to be dispatched. The bounded pair grounds the other half: with at most 131072 bytes of send and
receive capacity, the shim's 256 KiB read-ahead and the 4096-byte slice, at most 397312 payload bytes can be
buffered or consumed before reads resume, so the write cannot finish between the snapshot and the resumed drain.
The zero-length write's own failure is still reported, but its completion is never an observation. Only after the
snapshot does the receiver resume, draining the rest of the payload: the write's completion is awaited after that
drain, which is the progress the drain makes possible, and the chunks read, in call order, are scanned against
the payload's own byte cycle so the sequence is bound to the bytes written and to their order. -/

/-- A one-shot outcome cell: the shim's own loop thread publishes the value an asynchronous operation reported,
and this driver thread either reads it without waiting (`peek`) or waits for it (`wait`). Both are
mutex-and-condition-variable operations, so a write that has not completed is observed as unset rather than
inferred from elapsed time. -/
private structure Once (α : Type) where
  state : Std.Mutex (Option α)
  cv    : Std.Condvar

private def Once.new {α : Type} : IO (Once α) := do
  return { state := ← Std.Mutex.new (none : Option α), cv := ← Std.Condvar.new }

private def Once.publish (o : Once α) (v : α) : IO Unit :=
  o.state.atomically do
    set (some v)
    o.cv.notifyAll

/-- The published value, or `none` while the operation has not reported. -/
private def Once.peek (o : Once α) : IO (Option α) :=
  o.state.atomically do return (← get)

/-- The published value, waiting until the operation reports. -/
private def Once.wait (o : Once α) : IO (Option α) :=
  o.state.atomicallyOnce o.cv (pred := do return (← get).isSome) (k := do return (← get))

/-- The producer completion's state as the producer loop's owner found it after a drive's dispatch: still
unpublished, published as success, or published as a failure. -/
private inductive PendingSnapshot where
  | unset
  | completed
  | failed (err : IO.Error)

/-- The test-only one-shot socket-buffer bound for the next pair. It arms `requested` as `SO_SNDBUF` and
`SO_RCVBUF` on both descriptors of the next pair the shim creates, reads each effective value back, and refuses
that pair — closing both descriptors — when any set or query fails, an effective value is not positive, or an
effective value exceeds `maxEffective`; the refusal raises the shim's own error naming the cause and any
descriptor whose cleanup close failed. The setting is consumed by that one pair; a pair created without it is
untouched. -/
@[extern "np_uv_pipe_test_configure_next_pair"]
private opaque npUvPipeTestConfigureNextPair (requested maxEffective : UInt32) : IO Unit

/-- The bound C6 arms for the next pair it creates: a 4096-byte request on both directions of both ends, and a
65536-byte ceiling on every effective value the kernel reports back. -/
private def backpressurePairRequested : UInt32 := 4096

private def backpressurePairMaxEffective : UInt32 := 65536

/-- The producer's payload in C6: the byte cycle `0x00`…`0xff` repeated over `backpressurePayloadSize` bytes. The
cycle keeps the sequence order-sensitive — a chunk read out of order, repeated or truncated cannot match it — and
the size puts it beyond what the bounded pair's kernel socket buffers, the shim's read-ahead and the one paused
slice hold with no further reader, so the write cannot complete while the receiver is not draining. -/
private def backpressurePayloadSize : Nat := 2 * 1024 * 1024

private def backpressurePayload : ByteArray := Id.run do
  let mut b := ByteArray.emptyWithCapacity backpressurePayloadSize
  for i in [0:backpressurePayloadSize] do
    b := b.push (UInt8.ofNat i)
  return b

/-- Continue an FNV-1a (64-bit) digest over `bytes` from `h`. The reported value is a function of the bytes and
their order, so it names the sequence the receiver actually read rather than a length or a summary the driver
chose. -/
private def digestAux (h : UInt64) (bytes : ByteArray) : UInt64 :=
  ByteArray.foldl (fun h x => (h ^^^ x.toUInt64) * 0x100000001b3) h bytes

private def digestSeed : UInt64 := 0xcbf29ce484222325

/-- Scan the chunks in call order, continuing the digest and checking every byte against the payload's own cycle
at its absolute offset. Returns the digest, the total bytes read and the number of bytes off that cycle. -/
private def scanOrdered (chunks : Array ByteArray) : UInt64 × Nat × Nat :=
  let step := fun (acc : UInt64 × Nat × Nat) (x : UInt8) =>
    let (h, off, bad) := acc
    let h' := (h ^^^ x.toUInt64) * 0x100000001b3
    let bad' := if x == UInt8.ofNat (off % 256) then bad else bad + 1
    (h', off + 1, bad')
  chunks.foldl (fun acc chunk => ByteArray.foldl step acc chunk) (digestSeed, 0, 0)

/-- Lower-case, zero-padded 16-digit hexadecimal of one 64-bit value, so a digest is a fixed-width field. -/
private def hexUInt64 (v : UInt64) : String :=
  let n := v.toNat
  (List.range 16).foldl (fun s (i : Nat) => s.push (hexDigit (n / 16 ^ (15 - i) % 16))) ""

/-- The bytes C6's receiver reads before it stops draining: one fixed slice that leaves the payload outstanding
and is one completed drain rather than a probe of the buffer's edge. -/
private def pausedReadBytes : Nat := 4096

/-- The cap on each read in C6's resumed drain: the shim's own largest single read, so the drain is a bounded
number of completions rather than one call per byte. -/
private def drainReadBytes : Nat := 65536

/-- What C6 observed: the payload's size and digest, the accepted count the write reported, the chunks the
receiver read in each phase (all `paused` ones before all `resumed` ones, in call order), the count received at
the pending observation, and the digest and total of every byte read. -/
private structure C6Observation where
  payloadSize    : Nat
  writtenDigest  : UInt64
  accepted       : Nat
  paused         : Array ByteArray
  resumed        : Array ByteArray
  pendingAt      : Nat
  receivedTotal  : Nat
  receivedDigest : UInt64

private def observeC6 : IO (Except ScenarioFailure C6Observation) := do
  let a ← startLoop
  let b ← startLoop
  a.ready.wait
  b.ready.wait
  let observed ←
    try
      match ← a.lp.get, ← b.lp.get with
      | some lpA, some lpB => do
          let tidA ← lpA.ownerTid?
          let tidB ← lpB.ownerTid?
          -- The same premise C1-C5 cannot express: each end's completion is only attributable to one loop when
          -- the two selected loops are distinct native contexts owned by distinct threads.
          if lpA.nativeHandle == lpB.nativeHandle || tidA == tidB then
            pure (.error (.setup
              s!"the two selected loops are not distinct: ctx={lpA.nativeHandle},{lpB.nativeHandle} tid={optNat tidA},{optNat tidB}"))
          else do
            -- Bound the one pair this scenario creates: the setting is consumed by the next `pair` call and
            -- leaves every other pair, including a default one, on the host's own buffer sizes.
            npUvPipeTestConfigureNextPair backpressurePairRequested backpressurePairMaxEffective
            let (left, right) ← LeanIn.Net.Pipe.pair
            let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let stream := LeanIn.Net.Pipe.connectedStream
            let payload := backpressurePayload
            -- The one-shot outcomes the raw completions publish on the loops' own threads, and the producer
            -- loop owner's post-drive snapshot of the write's cell.
            let writer ← Once.new (α := Except IO.Error Unit)
            let wake ← Once.new (α := Except IO.Error Unit)
            let snapshot ← Once.new (α := PendingSnapshot)
            let program : LeanIn.Task.EAsync IO.Error C6Observation := do
              try
                let producer ← LeanIn.Net.Pipe.End.adopt left lpA
                let receiver ← LeanIn.Net.Pipe.End.adopt right lpB
                -- The whole payload as one write, not awaited: while the receiver is not draining, whether this
                -- completion has arrived is the observation under test.
                monadLift (LeanIn.Runtime.Io.sendRaw producer payload (fun r => writer.publish r))
                -- A zero-length write submitted after it on the same connection only wakes the loop. The shim
                -- reports it at application time, so its completion is never an ordering barrier for the
                -- asynchronous write above; its own failure is reported below.
                monadLift (LeanIn.Runtime.Io.sendRaw producer ByteArray.empty (fun r => wake.publish r))
                -- Drain one fixed slice and stop: the receiver has taken bytes and submits no further read.
                let paused ← readChunks stream receiver pausedReadBytes pausedReadBytes
                let pausedTotal := paused.foldl (fun n (c : ByteArray) => n + c.size) 0
                -- The observation is the producer loop's owner's reading after a drive that began after this
                -- request: every completion that drive delivered has already run, and the bounded pair keeps
                -- the write from finishing before reads resume, so an unset cell here is the write outstanding
                -- rather than an event still waiting to be dispatched.
                monadLift (a.snapshot (do
                  match ← writer.peek with
                  | none              => snapshot.publish .unset
                  | some (.ok ())     => snapshot.publish .completed
                  | some (.error err) => snapshot.publish (.failed err)))
                match ← monadLift snapshot.wait with
                | some .unset => pure ()
                | some .completed =>
                    throw (.userError
                      s!"pipeTest: the producer's {payload.size}-byte write completed while the receiver was not draining; the payload does not exceed this pair's bound")
                | some (.failed err) =>
                    throw (.userError
                      s!"pipeTest: the producer's write failed while the receiver was not draining: {err}")
                | none =>
                    throw (.userError "pipeTest: the producer loop's owner never reported its snapshot")
                -- The wake write's own failure is reported; its completion is not an observation.
                match ← monadLift wake.peek with
                | some (.error err) =>
                    throw (.userError s!"pipeTest: the wake's zero-length write failed: {err}")
                | _ => pure ()
                let remaining := payload.size - pausedTotal
                if remaining == 0 then
                  throw (.userError s!"pipeTest: the paused drain consumed all {payload.size} payload bytes")
                else
                  -- Resume: the rest of the payload, which is what lets the outstanding write finish.
                  let resumed ← readChunks stream receiver drainReadBytes remaining
                  match ← monadLift writer.wait with
                  | some (.ok ()) => pure ()
                  | some (.error err) =>
                      throw (.userError
                        s!"pipeTest: the producer's write failed after the receiver resumed draining: {err}")
                  | none =>
                      throw (.userError
                        "pipeTest: the producer's write never completed after the receiver resumed draining")
                  let (receivedDigest, receivedTotal, outOfOrder) := scanOrdered (paused ++ resumed)
                  if receivedTotal != payload.size then
                    throw (.userError
                      s!"pipeTest: the receiver read {receivedTotal} of {payload.size} bytes")
                  else if outOfOrder != 0 then
                    throw (.userError
                      s!"pipeTest: {outOfOrder} of the receiver's {receivedTotal} bytes were out of the written order")
                  else
                    return { payloadSize := payload.size,
                             writtenDigest := digestAux digestSeed payload,
                             accepted := payload.size,
                             paused := paused, resumed := resumed, pendingAt := pausedTotal,
                             receivedTotal := receivedTotal, receivedDigest := receivedDigest }
              catch e =>
                -- Adoption consumes an end. Disposing both is idempotent, and it closes the end a failed
                -- adoption never reached.
                monadLift (LeanIn.Net.Pipe.End.dispose left)
                monadLift (LeanIn.Net.Pipe.End.dispose right)
                throw e
            -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives no
            -- loop of its own, so the two selected loops are the only ones servicing the endpoint operations.
            match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
            | .error err => pure (.error (.scenario (toString err)))
            | .ok observation => pure (.ok observation)
      | _, _ => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  let failA ← stopLoop a
  let failB ← stopLoop b
  let teardown := match failA, failB with
    | some err, _ => some err
    | _, some err => some err
    | none, none  => none
  match teardown with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC6 : IO UInt32 := do
  match ← observeC6 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c6|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c6|error={text}"
      return 1
  | .ok o =>
      let mut index := 0
      for chunk in o.paused do
        say s!"pipe|read|phase=paused|index={index}|size={chunk.size}"
        index := index + 1
      say s!"pipe|pending|size={o.payloadSize}|received={o.pendingAt}"
      for chunk in o.resumed do
        say s!"pipe|read|phase=resumed|index={index}|size={chunk.size}"
        index := index + 1
      say s!"pipe|complete|size={o.payloadSize}|accepted={o.accepted}"
      say s!"pipe|payload|size={o.payloadSize}|digest={hexUInt64 o.writtenDigest}"
      say s!"pipe|received|size={o.receivedTotal}|digest={hexUInt64 o.receivedDigest}"
      say s!"pipe|total|received={o.receivedTotal}|reads={index}"
      return 0

/-! ## C7 — a second adoption of one end is refused, and the first adopted connection stays usable

The first end is adopted on one selected loop. The same token is then handed to `End.adopt` again: the token was
spent by the first call, so the shim is never asked to open that descriptor a second time. The opposite end is
adopted on the other selected loop, and the two adopted connections carry the fixed forward and reverse payloads
in both directions. The payload exchange is the observation that the refused repeat did not disturb the first
connection; an empty record set or an error echo alone would not show it. -/

/-- Read and clear one connection cell as its own `IO` action. Naming the action's monad here is what lets the
program lift a concrete `IO` step instead of asking the executor layer to infer the ref's own monad. -/
private def clearCell (cell : IO.Ref (Option LeanIn.Runtime.Conn)) : IO (Option LeanIn.Runtime.Conn) :=
  cell.modifyGet fun st => (st, none)

/-- Store one adopted connection in its cell, through the same `IO` step the cleanup path reads it with. -/
private def fillCell (cell : IO.Ref (Option LeanIn.Runtime.Conn)) (conn : LeanIn.Runtime.Conn) : IO Unit :=
  cell.set (some conn)

/-- Close one adopted connection, clearing its cell first so a later cleanup cannot close it a second time. A
failed close propagates: on the scenario's success path the close is part of the observation it reports. -/
private def closeAdopted (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (cell : IO.Ref (Option LeanIn.Runtime.Conn)) : LeanIn.Task.EAsync IO.Error Unit := do
  match ← monadLift (clearCell cell) with
  | some conn => stream.close conn
  | none      => pure ()

/-- Close one adopted connection on a failure path, clearing its cell first. The failure that led here is the one
that explains the run, so a secondary close failure is discarded rather than replacing it. -/
private def closeAdoptedQuietly (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (cell : IO.Ref (Option LeanIn.Runtime.Conn)) : LeanIn.Task.EAsync IO.Error Unit := do
  try
    closeAdopted stream cell
  catch _ => pure ()

/-- What C7 observed: the refusal the second adoption reported (`none` when it was accepted instead, which the
contract must fail on), and the two directions the first adopted connection exchanged with its peer. -/
private structure C7Observation where
  repeatRefusal   : Option String
  forwardAccepted : Nat
  forwardChunks   : Array ByteArray
  reverseAccepted : Nat
  reverseChunks   : Array ByteArray

private def observeC7 : IO (Except ScenarioFailure C7Observation) := do
  let a ← startLoop
  let b ← startLoop
  a.ready.wait
  b.ready.wait
  let observed ←
    try
      match ← a.lp.get, ← b.lp.get with
      | some lpA, some lpB => do
          let tidA ← lpA.ownerTid?
          let tidB ← lpB.ownerTid?
          -- The same premise C1-C6 cannot express: each connection's operations are only attributable to one loop
          -- when the two selected loops are distinct native contexts owned by distinct threads.
          if lpA.nativeHandle == lpB.nativeHandle || tidA == tidB then
            pure (.error (.setup
              s!"the two selected loops are not distinct: ctx={lpA.nativeHandle},{lpB.nativeHandle} tid={optNat tidA},{optNat tidB}"))
          else do
            let (left, right) ← LeanIn.Net.Pipe.pair
            let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let stream := LeanIn.Net.Pipe.connectedStream
            let program : LeanIn.Task.EAsync IO.Error C7Observation := do
              -- The adopted connections are held in cells so a failure can close exactly the ones it reached: a
              -- connection whose cell was cleared is never closed a second time.
              let firstRef ← monadLift (IO.mkRef (none : Option LeanIn.Runtime.Conn))
              let peerRef ← monadLift (IO.mkRef (none : Option LeanIn.Runtime.Conn))
              let repeatRef ← monadLift (IO.mkRef (none : Option LeanIn.Runtime.Conn))
              try
                let first ← LeanIn.Net.Pipe.End.adopt left lpA
                monadLift (fillCell firstRef first)
                -- The same token again: a refusal here is the observation, so it is reported rather than thrown,
                -- and nothing is submitted on the loop for it. An acceptance is also reported instead of assumed
                -- away, and the connection it returned is closed with the rest.
                let repeatRefusal ←
                  try
                    let repeated ← LeanIn.Net.Pipe.End.adopt left lpA
                    monadLift (fillCell repeatRef repeated)
                    pure (none : Option String)
                  catch err =>
                    pure (some (toString err))
                let peer ← LeanIn.Net.Pipe.End.adopt right lpB
                monadLift (fillCell peerRef peer)
                -- The first connection must still carry bytes in both directions after the refusal.
                let forwardAccepted ← writeAll stream first fixedPayload
                let forwardChunks ← readChunks stream peer 5 fixedPayload.size
                let reverseAccepted ← writeAll stream peer reversePayload
                let reverseChunks ← readChunks stream first 5 reversePayload.size
                closeAdopted stream firstRef
                closeAdopted stream peerRef
                closeAdopted stream repeatRef
                return { repeatRefusal := repeatRefusal,
                         forwardAccepted := forwardAccepted, forwardChunks := forwardChunks,
                         reverseAccepted := reverseAccepted, reverseChunks := reverseChunks }
              catch err => do
                -- Close the adopted connections first, then release both end tokens. Adoption consumes an end, so
                -- disposing both is idempotent; it closes the end a failed adoption never reached and cannot close
                -- a connection that was already adopted.
                closeAdoptedQuietly stream repeatRef
                closeAdoptedQuietly stream peerRef
                closeAdoptedQuietly stream firstRef
                monadLift (LeanIn.Net.Pipe.End.dispose left)
                monadLift (LeanIn.Net.Pipe.End.dispose right)
                throw err
            -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives no
            -- loop of its own, so the two selected loops are the only ones servicing the endpoint operations.
            match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
            | .error err => pure (.error (.scenario (toString err)))
            | .ok observation => pure (.ok observation)
      | _, _ => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  let failA ← stopLoop a
  let failB ← stopLoop b
  let teardown := match failA, failB with
    | some err, _ => some err
    | _, some err => some err
    | none, none  => none
  match teardown with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC7 : IO UInt32 := do
  match ← observeC7 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c7|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c7|error={text}"
      return 1
  | .ok o =>
      say "pipe|adopt|name=first|result=ok"
      match o.repeatRefusal with
      | some err => say s!"pipe|adopt|name=first|repeat|result=refused|error={err}"
      | none     => say "pipe|adopt|name=first|repeat|result=accepted"
      say s!"pipe|write|dir=forward|bytes={hexBytes fixedPayload}|accepted={o.forwardAccepted}"
      let mut forwardIndex := 0
      for chunk in o.forwardChunks do
        say s!"pipe|read|dir=forward|index={forwardIndex}|bytes={hexBytes chunk}"
        forwardIndex := forwardIndex + 1
      say s!"pipe|write|dir=reverse|bytes={hexBytes reversePayload}|accepted={o.reverseAccepted}"
      let mut reverseIndex := 0
      for chunk in o.reverseChunks do
        say s!"pipe|read|dir=reverse|index={reverseIndex}|bytes={hexBytes chunk}"
        reverseIndex := reverseIndex + 1
      return 0

/-! ## C8 — disposing an unused pair end closes its descriptor, so the adopted side reads end of stream

One end is adopted on the selected loop and used as the receiving connection; the other end stays an opaque
`End` and is never adopted, so its descriptor is still the pair's native peer. `End.dispose` is called on it and
must return successfully. The receiving connection then reads through the public `Pipe.connectedStream` adapter
until the adapter reports end of stream: nothing was ever written on the pair, so end of stream is the only result
that can follow the close, and the reported chunks and byte total are what the adapter actually returned. The
adopted connection is closed through the same adapter afterwards.

The mode also reports one lower-level control: a test-only binding to the shim's native descriptor close is called
with `0x7fffffff`, a descriptor that is invalid on the supported host, and the failure it raises is reported. The
control exercises the native-to-Lean error mapping of the close wrapper; it is never handed a pair end, so it says
nothing about `End.dispose` itself. The control's refusal is one of the mode's reported records and never fails it,
while a failed `End.dispose` on the unused end does fail the mode and is reported as that operation's failure. -/

/-- The test-only binding to the shim's native descriptor close, used only for the lower-level close-error
control: it is called with an invalid descriptor and its raised failure is reported, never with a pair end. -/
@[extern "np_uv_pipe_fd_close"] private opaque npUvPipeCloseFdProbe (fd : UInt32) : IO Unit

/-- The descriptor the lower-level control hands the native close: `INT_MAX`, which is not a valid descriptor on
the supported host, so a correct mapping raises rather than reporting success. -/
private def c8InvalidFd : UInt32 := 0x7fffffff

/-- Answer the failure the native close wrapper reports for the invalid descriptor. The wrapper answers with an
`IO` failure — an error result rather than a success value — and an `IO` action's own bind short-circuits it, so
the handler has to sit inside the lifted `IO` action: the enclosing computation's `try`/`catch` sees only failures
delivered on its own value channel, and this one would instead leave the whole program and surface as the run's
failure rather than as a reported record. -/
private def closeInvalidFdControl : IO (Option String) := do
  try
    npUvPipeCloseFdProbe c8InvalidFd
    pure (none : Option String)
  catch err => pure (some (toString err))

/-- Dispose the unused pair end, naming the operation when the native close refuses. Handled inside the `IO` action
for the same reason as the control, but unlike the control the refusal is not expected: the caller keeps it as a
C8 failure. -/
private def disposeUnusedEnd (e : LeanIn.Net.Pipe.End) : IO Unit := do
  try
    LeanIn.Net.Pipe.End.dispose e
  catch err =>
    throw (IO.userError s!"disposing the unused pair end failed: {err}")

/-- What C8 observed: the chunks the adopted connection's reads actually returned before end of stream, their
cumulative byte count, and the failure the lower-level close control raised (`none` if it reported success). -/
private structure C8Observation where
  chunks     : Array ByteArray
  received   : Nat
  probeError : Option String

private def observeC8 : IO (Except ScenarioFailure C8Observation) := do
  let a ← startLoop
  a.ready.wait
  let observed ←
    try
      match ← a.lp.get with
      | some lpA => do
          let (left, right) ← LeanIn.Net.Pipe.pair
          let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
          let stream := LeanIn.Net.Pipe.connectedStream
          let program : LeanIn.Task.EAsync IO.Error C8Observation := do
            -- The adopted connection is held in a cell so a failure closes exactly the one it reached and a
            -- later cleanup cannot close it a second time.
            let connRef ← monadLift (IO.mkRef (none : Option LeanIn.Runtime.Conn))
            try
              let receiver ← LeanIn.Net.Pipe.End.adopt left lpA
              monadLift (fillCell connRef receiver)
              -- The peer end was never adopted, so its descriptor is still the pair's native peer. Closing it
              -- must surface as end of stream on the adopted side, not as an open descriptor. Its refusal is a
              -- failed premise, so it stays a C8 failure and is named apart from the expected control below.
              monadLift (disposeUnusedEnd right)
              let (chunks, received) ← readUntilEof stream receiver 5 0
              closeAdopted stream connRef
              -- The lower-level control: an invalid descriptor must raise through the native close wrapper
              -- rather than report success. It is reported, not turned into a scenario failure, so a report
              -- of success is visible to the caller instead of being assumed away. The helper keeps the catch
              -- inside the `IO` action: an `IO` failure short-circuits that action's own bind and never reaches
              -- this computation's failure channel, so a handler written here would let it leave the program.
              let probeError? ← monadLift closeInvalidFdControl
              return { chunks := chunks, received := received, probeError := probeError? }
            catch err => do
              -- Close the adopted connection first, then release both end tokens. Adoption consumes an end, so
              -- disposing both is idempotent; it closes the unused end and cannot close a connection that was
              -- already adopted.
              closeAdoptedQuietly stream connRef
              monadLift (LeanIn.Net.Pipe.End.dispose left)
              monadLift (LeanIn.Net.Pipe.End.dispose right)
              throw err
          -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives no
          -- loop of its own, so the selected loop is the only one servicing the connection's operations.
          match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
          | .error err => pure (.error (.scenario (toString err)))
          | .ok observation => pure (.ok observation)
      | none => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  match ← stopLoop a with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC8 : IO UInt32 := do
  match ← observeC8 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c8|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c8|error={text}"
      return 1
  | .ok o =>
      say "pipe|adopt|name=first|result=ok"
      say "pipe|dispose|name=unused|result=ok"
      let mut index := 0
      for chunk in o.chunks do
        say s!"pipe|read|index={index}|bytes={hexBytes chunk}"
        index := index + 1
      say s!"pipe|eof|after={o.received}|chunks={o.chunks.size}"
      match o.probeError with
      | some err => say s!"pipe|close-error|source=raw|fd={c8InvalidFd}|result=error|error={err}"
      | none     => say s!"pipe|close-error|source=raw|fd={c8InvalidFd}|result=ok"
      return 0

/-! ## C9 — disposing a spent end leaves its adopted connection undisturbed

One pair is adopted on the selected loop, one end as each connection, and the end whose token `End.adopt`
consumed is then disposed through the public `End.dispose`. The token is already spent, so the disposal must
return successfully and must not close the descriptor the adoption handed to the loop. The same token is
disposed a second time, after that prior disposal, which must be harmless too. The adopted connection then
carries the fixed forward and reverse payloads through the public `Pipe.connectedStream` adapter in both
directions; reads and writes on that same connection are the observation that the disposals did not disturb it.
A second pair, whose ends are never adopted, supplies the other spent state: its end's first disposal closes the
descriptor, and a second disposal, after that prior disposal, must be harmless.

The mode reports, in the order the program performed them, the C9 disposals and adoption it asserts on, and both
directions of the exchange; the disposal of the never-adopted pair's peer end is cleanup and has no record:

* `pipe|adopt|name=first|result=ok` — the endpoint whose token was consumed by adoption.
* `pipe|dispose|name=first|after=adopt|result=ok` — disposing that endpoint's spent token returned.
* `pipe|dispose|name=first|after=dispose|result=ok` — the second disposal of that token returned.
* `pipe|dispose|name=spare|after=unused|result=ok` — the first disposal of an end that was never adopted returned.
* `pipe|dispose|name=spare|after=dispose|result=ok` — its second disposal returned.
* `pipe|write|dir=forward|bytes=<hex>|accepted=<decimal>` — the forward payload and the total the peer's adapter
  accepted for it.
* `pipe|read|dir=forward|index=<decimal>|bytes=<hex>` — one successive read from the disposed token's connection.
* `pipe|write|dir=reverse|bytes=<hex>|accepted=<decimal>` — the reverse payload and the total the same
  connection's adapter accepted for it.
* `pipe|read|dir=reverse|index=<decimal>|bytes=<hex>` — one successive read from the peer's connection.

A refusal from any of those disposals, or a failed write or read on the adopted connection, prints
`pipeTest|c9|error=<text>` on stderr and exits 1. An unpublished carrier loop is a setup failure and exits 2. -/

/-- What C9 observed: the two directions the adopted connection exchanged with its peer after the disposals. -/
private structure C9Observation where
  forwardAccepted : Nat
  forwardChunks   : Array ByteArray
  reverseAccepted : Nat
  reverseChunks   : Array ByteArray

private def observeC9 : IO (Except ScenarioFailure C9Observation) := do
  let a ← startLoop
  a.ready.wait
  let observed ←
    try
      match ← a.lp.get with
      | some lpA => do
          let (first, peer) ← LeanIn.Net.Pipe.pair
          let (spare, sparePeer) ← LeanIn.Net.Pipe.pair
          let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
          let stream := LeanIn.Net.Pipe.connectedStream
          let program : LeanIn.Task.EAsync IO.Error C9Observation := do
            -- The adopted connections are held in cells so a failure closes exactly the ones it reached: a
            -- connection whose cell was cleared is never closed a second time.
            let firstRef ← monadLift (IO.mkRef (none : Option LeanIn.Runtime.Conn))
            let peerRef ← monadLift (IO.mkRef (none : Option LeanIn.Runtime.Conn))
            try
              let firstConn ← LeanIn.Net.Pipe.End.adopt first lpA
              monadLift (fillCell firstRef firstConn)
              let peerConn ← LeanIn.Net.Pipe.End.adopt peer lpA
              monadLift (fillCell peerRef peerConn)
              -- The token was spent by adoption, so disposing it must return without closing the descriptor the
              -- adoption gave the loop. A second disposal of the same spent token is harmless. A refusal
              -- propagates as the `End.dispose` error itself rather than one restated here.
              monadLift (LeanIn.Net.Pipe.End.dispose first)
              monadLift (LeanIn.Net.Pipe.End.dispose first)
              -- An end that was never adopted: the first disposal closes it, and the second is harmless. Both
              -- happen before the exchange, so a disposal that touched the wrong descriptor would show there.
              monadLift (LeanIn.Net.Pipe.End.dispose spare)
              monadLift (LeanIn.Net.Pipe.End.dispose spare)
              monadLift (LeanIn.Net.Pipe.End.dispose sparePeer)
              -- The first adopted connection must still carry bytes in both directions.
              let forwardAccepted ← writeAll stream peerConn fixedPayload
              let forwardChunks ← readChunks stream firstConn 5 fixedPayload.size
              let reverseAccepted ← writeAll stream firstConn reversePayload
              let reverseChunks ← readChunks stream peerConn 5 reversePayload.size
              closeAdopted stream firstRef
              closeAdopted stream peerRef
              return { forwardAccepted := forwardAccepted, forwardChunks := forwardChunks,
                       reverseAccepted := reverseAccepted, reverseChunks := reverseChunks }
            catch err => do
              -- Close the adopted connections first, then release every end token. Adoption consumes an end, so
              -- disposing all four is idempotent; it closes the ends no adoption reached and cannot close a
              -- connection that was already adopted.
              closeAdoptedQuietly stream peerRef
              closeAdoptedQuietly stream firstRef
              monadLift (LeanIn.Net.Pipe.End.dispose first)
              monadLift (LeanIn.Net.Pipe.End.dispose peer)
              monadLift (LeanIn.Net.Pipe.End.dispose spare)
              monadLift (LeanIn.Net.Pipe.End.dispose sparePeer)
              throw err
          -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives no
          -- loop of its own, so the selected loop is the only one servicing the connection's operations.
          match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
          | .error err => pure (.error (.scenario (toString err)))
          | .ok observation => pure (.ok observation)
      | none => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  match ← stopLoop a with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC9 : IO UInt32 := do
  match ← observeC9 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c9|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c9|error={text}"
      return 1
  | .ok o =>
      say "pipe|adopt|name=first|result=ok"
      say "pipe|dispose|name=first|after=adopt|result=ok"
      say "pipe|dispose|name=first|after=dispose|result=ok"
      say "pipe|dispose|name=spare|after=unused|result=ok"
      say "pipe|dispose|name=spare|after=dispose|result=ok"
      say s!"pipe|write|dir=forward|bytes={hexBytes fixedPayload}|accepted={o.forwardAccepted}"
      let mut forwardIndex := 0
      for chunk in o.forwardChunks do
        say s!"pipe|read|dir=forward|index={forwardIndex}|bytes={hexBytes chunk}"
        forwardIndex := forwardIndex + 1
      say s!"pipe|write|dir=reverse|bytes={hexBytes reversePayload}|accepted={o.reverseAccepted}"
      let mut reverseIndex := 0
      for chunk in o.reverseChunks do
        say s!"pipe|read|dir=reverse|index={reverseIndex}|bytes={hexBytes chunk}"
        reverseIndex := reverseIndex + 1
      return 0

/-! ## C10 — flushing an adopted pipe connection succeeds

One fresh pair is adopted one end per selected loop. The writer end sends the fixed 32-byte payload through the
public `Pipe.connectedStream` adapter, and the peer end reads it back through the same adapter, so the pair's
route is the public Pipe adapter and the bytes the peer received are an observed result rather than a restatement
of what was requested. The writer end's `flush` is then called through that same adapter dictionary and awaited;
its record names the native context the writer connection's live slot still holds, which is the adopted
connection the flush was invoked on.

`flush` is documented to succeed without native work, so the mode reports only that the call returned and that
the flushed connection still names its adopted live slot. It makes no claim that flush drains, blocks on, or
guarantees pending bytes: the peer's read is route identification, not a flush barrier.

Records, one line each and flushed:

* `pipe|adopt|name=writer|ctx=<n>` — the native context the writer connection's live slot names after adoption.
* `pipe|adopt|name=peer|ctx=<n>` — the same for the peer connection.
* `pipe|write|bytes=<hex>|accepted=<decimal>` — the payload, hex-encoded, and the cumulative total accepted by the
  completed write-all operation through the writer's adapter.
* `pipe|read|index=<decimal>|bytes=<hex>` — one successive read from the peer connection, in call order, with its
  zero-based index and the hex of the chunk it returned.
* `pipe|flush|name=writer|ctx=<n>|result=ok` — emitted only after the adapter's `flush` returned, with the native
  context the flushed connection's live slot still names.

A refusal before the payload is written or read, the peer observes fewer bytes than were written, or the flushed
connection no longer names a live slot — an adoption, write, read or flush failure, an early end of stream, an
empty chunk, or a vanished slot — prints `pipeTest|c10|error=<text>` on stderr and exits 1. An indistinct-loop
premise is a setup failure and exits 2. -/

/-- What C10 observed: the native context each adopted connection's live slot names, the payload's accepted count
through the writer's adapter, the chunks the peer's adapter actually returned, and the context the flushed
connection's live slot still names after `flush` returned. -/
private structure C10Observation where
  writerCtx : UInt64
  peerCtx   : UInt64
  accepted  : Nat
  chunks    : Array ByteArray
  flushCtx  : UInt64

private def observeC10 : IO (Except ScenarioFailure C10Observation) := do
  let a ← startLoop
  let b ← startLoop
  a.ready.wait
  b.ready.wait
  let observed ←
    try
      match ← a.lp.get, ← b.lp.get with
      | some lpA, some lpB => do
          let tidA ← lpA.ownerTid?
          let tidB ← lpB.ownerTid?
          -- The same premise C1-C7 cannot express: each connection's observations are only attributable to one
          -- loop when the two selected loops are distinct native contexts owned by distinct threads.
          if lpA.nativeHandle == lpB.nativeHandle || tidA == tidB then
            pure (.error (.setup
              s!"the two selected loops are not distinct: ctx={lpA.nativeHandle},{lpB.nativeHandle} tid={optNat tidA},{optNat tidB}"))
          else do
            let (left, right) ← LeanIn.Net.Pipe.pair
            let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
            let stream := LeanIn.Net.Pipe.connectedStream
            let payload := fixedPayload
            let program : LeanIn.Task.EAsync IO.Error C10Observation := do
              try
                let writer ← LeanIn.Net.Pipe.End.adopt left lpA
                let peer ← LeanIn.Net.Pipe.End.adopt right lpB
                let writerCtx ←
                  match ← monadLift (LeanIn.Runtime.Conn.nativeContext? writer) with
                  | some h => pure h
                  | none =>
                      throw (.userError "pipeTest: the writer connection's live slot named no owner context after adoption")
                let peerCtx ←
                  match ← monadLift (LeanIn.Runtime.Conn.nativeContext? peer) with
                  | some h => pure h
                  | none =>
                      throw (.userError "pipeTest: the peer connection's live slot named no owner context after adoption")
                let accepted ← writeAll stream writer payload
                let chunks ← readChunks stream peer 5 payload.size
                -- The writer's own `flush` through the Pipe adapter, after the write the peer has read. The
                -- adapter documents flush as succeeding without native work, so only its return is reported.
                stream.flush writer
                let flushCtx ←
                  match ← monadLift (LeanIn.Runtime.Conn.nativeContext? writer) with
                  | some h => pure h
                  | none =>
                      throw (.userError "pipeTest: the flushed connection's live slot named no owner context after flush returned")
                return { writerCtx := writerCtx, peerCtx := peerCtx, accepted := accepted,
                         chunks := chunks, flushCtx := flushCtx }
              catch e =>
                -- Adoption consumes an end. Disposing both is idempotent, and it closes the end a failed
                -- adoption never reached.
                monadLift (LeanIn.Net.Pipe.End.dispose left)
                monadLift (LeanIn.Net.Pipe.End.dispose right)
                throw e
            -- The virtual-clock driver: no reading is taken, and unlike `Runtime.run` this creates and drives
            -- no loop of its own, so the two selected loops are the only ones servicing the endpoint operations.
            match ← LeanIn.Runtime.runWith e (pure 0) (pure false) program with
            | .error err => pure (.error (.scenario (toString err)))
            | .ok observation => pure (.ok observation)
      | _, _ => pure (.error (.setup "a carrier loop did not publish its handle"))
    catch e => pure (.error (.scenario (toString e)))
  let failA ← stopLoop a
  let failB ← stopLoop b
  let teardown := match failA, failB with
    | some err, _ => some err
    | _, some err => some err
    | none, none  => none
  match teardown with
  | some err =>
      -- A loop that did not release cleanly is reported before any observation it carried is trusted.
      pure (.error (.scenario s!"loop teardown: {err}"))
  | none => pure observed

private def runC10 : IO UInt32 := do
  match ← observeC10 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c10|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c10|error={text}"
      return 1
  | .ok o =>
      say s!"pipe|adopt|name=writer|ctx={o.writerCtx}"
      say s!"pipe|adopt|name=peer|ctx={o.peerCtx}"
      say s!"pipe|write|bytes={hexBytes fixedPayload}|accepted={o.accepted}"
      let mut index := 0
      for chunk in o.chunks do
        say s!"pipe|read|index={index}|bytes={hexBytes chunk}"
        index := index + 1
      say s!"pipe|flush|name=writer|ctx={o.flushCtx}|result=ok"
      return 0

/-! ## C11 — a pending accepted adoption is settled before context free returns

One runtime client owns a fresh carrier loop on the calling thread. It bootstraps the loop (initialising the
native context and publishing this thread as its owner), registers it, creates one local pair, and submits one
end's public `Pipe.End.adopt` on that loop. The adoption's step is driven by the client itself, so it runs to the
point where the queued adoption is parked on the task's own cell; the loop is never driven, so the submission
cannot complete and the same task is deterministically pending.

The same calling thread first completes one second public `Runtime.runFresh` call: its root is an immediate no-op
on an executor of the client's own. The original loop stays live with its parked adoption, unchanged, after that
call. The client then calls the public `Runtime.npUvCtxFree` on the original loop's own handle — the context-free
call, made while that adoption is pending. The parked cell's resolution delivers its registered waiter to the
client's own push, and that push fires the item inline on the resolving thread, so the same task's continuation
records its outcome during the free call, before the call returns. After the free call has returned the client
reports the
task's state first and the free call's own result second, so a settlement marker can only precede the
free-return marker when that settlement happened during the call. A task still pending at this boundary is
reported as `state=pending`, so the scenario completes instead of waiting on the unresolved cell: the fixture's
`Then` is what fails.

Records, one line each and flushed, in this order:

* `pipe|adopt|ctx=<decimal>|after=free|state=settled|result=<ok|error>` — the same loop's handle and the outcome
  the adoption's own continuation observed during the free call; or
  `pipe|adopt|ctx=<decimal>|after=free|state=pending` — that it had not settled there; then
* `pipe|free|ctx=<decimal>|result=<decimal>` — the native context handle the free was called with, and the
  decimal result the public free call returned (`1` a complete teardown, `0` a refusal).

The adoption is submitted and then observed at the free-return boundary; the driver asserts no relation itself.
A setup failure — the loop could not be created, bootstrapped or registered, no pair could be created, or the
adoption did not remain pending before the free call — is reported and exits 2. A failure while submitting or
reading the observation prints `pipeTest|c11|error=<text>` on stderr and exits 1. -/

/-- What C11 observed: the loop handle the adoption was submitted on and the free was called with, the free
call's own result, and the adoption task's outcome read after that call returned (`none` while it was pending). -/
private structure C11Observation where
  ctx        : UInt64
  freeResult : UInt32
  adoption   : Option String

/-- The C11 setup premise: a loop context this client owns on the calling thread, with one fresh pair. Every
step here that fails is a premise the scenario cannot express, so it is a setup failure rather than a contract
outcome. -/
private def c11Setup : IO (Except ScenarioFailure
    (LeanIn.Runtime.Io.CarrierLoop × LeanIn.Net.Pipe.End × LeanIn.Net.Pipe.End)) := do
  try
    let lp ← LeanIn.Runtime.Io.CarrierLoop.new
    -- Bootstrapping initialises the native context and publishes this thread as its owner; registering the loop
    -- lets `End.adopt` resolve it from the handle it is given.
    lp.bootstrap
    LeanIn.Runtime.Io.registerCarrierLoop lp
    let (end0, peer) ← LeanIn.Net.Pipe.pair
    pure (.ok (lp, end0, peer))
  catch e =>
    pure (.error (.setup s!"C11 setup: {e}"))

private def observeC11 : IO (Except ScenarioFailure C11Observation) := do
  match ← c11Setup with
  | .error e => pure (.error e)
  | .ok (lp, end0, peer) =>
    try
      let outcome ← Std.Mutex.new (none : Option String)
      let record : Except IO.Error LeanIn.Runtime.Conn → LeanIn.Task.Ctx → IO Unit :=
        fun r _ => outcome.atomically do
          set (some (match r with
            | .ok _    => "ok"
            | .error _ => "error"))
      -- The parked cell delivers its waiter to this step's own push, and the push fires the item inline on
      -- whichever thread resolves the cell. `EIO.toBaseIO` is how a scheduling verb runs the continuation: the
      -- task's own step is IO, and a throw from it is recorded rather than lost in the base action.
      let cancel ← LeanIn.Task.Cancel.new
      let fireFailure ← Std.Mutex.new (none : Option IO.Error)
      let ctx := LeanIn.Task.Ctx.unbound cancel (fun it => do
        match ← EIO.toBaseIO it.fire with
        | .ok ()   => pure ()
        | .error e => fireFailure.atomically do set (some e))
      let adopt := LeanIn.Net.Pipe.End.adopt end0 lp
      -- Submit the adoption and drive its step only as far as the park: the pair end is handed to the shim's
      -- queue and the wait registers on the cell this same task holds. The loop is never driven here, so the
      -- queued submission cannot complete and the task is deterministically pending.
      adopt.step record ctx
      let early ← outcome.atomically do return (← get)
      match early with
      | some _ =>
          LeanIn.Net.Pipe.End.dispose end0
          LeanIn.Net.Pipe.End.dispose peer
          pure (.error (.setup "the adoption submission did not remain pending before the free call"))
      | none => do
          -- The same owner thread first completes one second public run on a fresh loop of its own. The
          -- original loop stays live with its parked adoption, unchanged, after that call.
          let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
          let noOpRoot : LeanIn.Task.Async Unit := pure ()
          LeanIn.Runtime.runFresh executor noOpRoot
          -- The When: the public context-free call, on the original loop this client owns, while the
          -- adoption is still pending. The task is not awaited, so an unsettled one leaves this call to
          -- return and is reported.
          let freeResult ← LeanIn.Runtime.npUvCtxFree lp.nativeHandle
          -- The state observed at the free-return boundary. An inline firing during the call recorded its
          -- outcome before this point; a task that is still pending here recorded nothing.
          let fireErr? ← fireFailure.atomically do return (← get)
          let adoption ← outcome.atomically do return (← get)
          LeanIn.Net.Pipe.End.dispose end0
          LeanIn.Net.Pipe.End.dispose peer
          match fireErr? with
          | some e => pure (.error (.scenario s!"the adoption continuation threw during the free call: {e}"))
          | none =>
              pure (.ok { ctx := lp.nativeHandle, freeResult := freeResult, adoption := adoption })
    catch e =>
      pure (.error (.scenario (toString e)))

private def runC11 : IO UInt32 := do
  match ← observeC11 with
  | .error (.setup text) =>
      IO.eprintln s!"pipeTest|c11|error={text}"
      return 2
  | .error (.scenario text) =>
      IO.eprintln s!"pipeTest|c11|error={text}"
      return 1
  | .ok o =>
      -- The settlement marker precedes the free-return marker: a settled outcome can only appear there when
      -- the same task recorded it during the free call.
      match o.adoption with
      | none    => say s!"pipe|adopt|ctx={o.ctx}|after=free|state=pending"
      | some r  => say s!"pipe|adopt|ctx={o.ctx}|after=free|state=settled|result={r}"
      say s!"pipe|free|ctx={o.ctx}|result={o.freeResult}"
      return 0

end PipeTest

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["c1"] => PipeTest.runC1
  | ["c2"] => PipeTest.runC2
  | ["c3"] => PipeTest.runC3
  | ["c4"] => PipeTest.runC4
  | ["c5"] => PipeTest.runC5
  | ["c6"] => PipeTest.runC6
  | ["c7"] => PipeTest.runC7
  | ["c8"] => PipeTest.runC8
  | ["c9"] => PipeTest.runC9
  | ["c10"] => PipeTest.runC10
  | ["c11"] => PipeTest.runC11
  | _ =>
      IO.eprintln "usage: pipeTest c1|c2|c3|c4|c5|c6|c7|c8|c9|c10|c11"
      return 2

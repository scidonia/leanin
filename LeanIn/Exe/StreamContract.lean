module

import LeanIn
import LeanIn.Net.Tcp
import LeanIn.Net.Pipe

/-!
# The test-only consumer for the connected-stream contract

`lake exe streamContract <mode>` drives the `ConnectedStream` record through a deterministic in-process fake and
through the real TCP and pinned-client adapters. It is a test driver, not library surface: every mode prints one
structured `streamContract|...|field=value` record, and `tests/stream-contract.sh` owns the assertions.

* `fake` — scripted reads and writes force a partial read (`readCap` 4 against a 64-byte request), a short write
  (`writeCap` 4 against an 11-byte message), a flush, a close, and a refused read after close.
* `fake-close-refused` — the fake's `close` refuses; the consumer reports the failure on the record and on
  stderr rather than turning it into success.
* `tcp <port>` — connects to `127.0.0.1:<port>` and drives the `Tcp.connectedStream` record. The peer sends
  `abcdefgh`, waits for `sync\n`, sends `ijkl`, then waits for `hello world`. The consumer reads both chunks with
  a 64-byte request (each is a short read), writes the sync line directly, writes `hello world` through a
  test-only capping wrapper that accepts at most four bytes per call, flushes, closes, and reads once more,
  reporting whether that post-close read is refused, reaches EOF, or returns data.
* `tcp-recv <port>` — drives the `recv?` field of `Tcp.connectedStream` over three fresh loopback
  connections: the peer sends its payload immediately on the first connection and the field returns it; on the
  second the peer stays silent and the field's 100 ms deadline expires as the typed `.deadline` name; on the
  third the consumer starts a parked field read, resolves its stop to observe outer `none`, sends
  `stop-resolved\n`, and receives the peer's subsequent payload through a plain read, showing nothing was
  consumed.
* `pinned <port>` — connects through `PinnedClient.connect` on its owning carrier loop and drives the
  `PinnedClient.connectedStream` record against an echo peer: write `ping`, flush, accumulate the four `pong`
  bytes through a consumer-side one-byte read cap, close, then read once more to observe `.closed`. The whole
  sequence is one owner-loop computation, because the pinned handle's operations are owner-only.
* `pipe` — drives `Pipe.connectedStream`'s `recv?` field over adopted local pipe ends across fresh pairs:
  data-first returns `some (some bytes)`, deadline-first reports `IO.userError "Runtime.Conn: the receive
  deadline expired"` on the `IO.Error` channel, and stop-first reports outer `none` and then, after the
  harness clock's deadline withdraws the parked read, receives the peer's later bytes through a plain read.
* `stub` — projects the `recv?` field of the fixture's stub dictionary (the scripted fake at its default) and
  records whether it is `none` or `some`.

No mode reaches an external network beyond the repository's local loopback fixture. The `tcp-recv` mode arms
its 100 ms deadline on `Runtime.Clock.live` for the silent-connection leg; the clock reads only arm deadlines,
and the assertions bind the typed error name, never elapsed time.
-/

open LeanIn
open LeanIn.Net

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def netAct {α : Type} (act : IO α) : Task.EAsync LeanIn.Net.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

/-- Lift an `IO.Error` channel action onto the transport channel, preserving the carrier's description. -/
private def toNet {α : Type} (a : Task.EAsync IO.Error α) : Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (LeanIn.Net.Error.ofIO e)) ctx') ctx⟩

private def capture {ε α : Type} (a : Task.EAsync ε α) : Task.EAsync ε (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def netName : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

/-! ## A deterministic fake carrier -/

private structure FakeState where
  /-- The scripted byte chunks, reported in order. -/
  pending : List ByteArray := []
  /-- The most bytes one read returns, so a larger request is forced to be short. -/
  readCap : Nat := 4
  /-- The most bytes one write accepts, so a larger buffer is forced to be short. -/
  writeCap : Nat := 4
  /-- The bytes accepted so far, for the consumer's own check. -/
  written : ByteArray := ByteArray.empty
  /-- How many write calls accepted bytes. -/
  writes : Nat := 0
  /-- How many flush calls succeeded. -/
  flushes : Nat := 0
  /-- The close has run; later operations are refused. -/
  closed : Bool := false
  /-- The close reports a refusal instead of releasing the stream. -/
  closeRefused : Bool := false

private structure Fake where
  state : IO.Ref FakeState

private def Fake.read (f : Fake) (size : UInt64) : Task.EAsync IO.Error (Option ByteArray) := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "streamContract fake: read on a closed stream")
  else
    match s.pending with
    | [] => return none
    | chunk :: rest =>
        let n := min s.readCap (min size.toNat chunk.size)
        if n == 0 then
          return some ByteArray.empty
        else
          let out := chunk.extract 0 n
          let remaining := chunk.extract n chunk.size
          let pending := if remaining.size == 0 then rest else remaining :: rest
          ioAct (f.state.set { s with pending := pending })
          return some out

private def Fake.write (f : Fake) (bytes : ByteArray) : Task.EAsync IO.Error Nat := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "streamContract fake: write on a closed stream")
  else
    let n := min s.writeCap bytes.size
    let accepted := bytes.extract 0 n
    ioAct (f.state.set { s with written := s.written ++ accepted, writes := s.writes + 1 })
    return n

private def Fake.flush (f : Fake) : Task.EAsync IO.Error Unit := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "streamContract fake: flush on a closed stream")
  else
    ioAct (f.state.set { s with flushes := s.flushes + 1 })

private def Fake.close (f : Fake) : Task.EAsync IO.Error Unit := do
  let s ← ioAct f.state.get
  if s.closeRefused then
    throw (IO.userError "streamContract fake: close refused")
  else
    ioAct (f.state.set { s with closed := true })

private def fakeStream : ConnectedStream IO.Error Fake where
  read := Fake.read
  write := Fake.write
  flush := Fake.flush
  close := Fake.close

/-! ## Shared consumer steps -/

/-- Read until `count` bytes have arrived, recording how many reads it took and whether any read returned fewer
bytes than the requested maximum. `eof` is the failure value for an end of stream before `count`. -/
private def readExactlyAux {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (count : Nat) (request : UInt64) (eof : ε) :
    Nat → ByteArray → Nat → Bool → Task.EAsync ε (ByteArray × Nat × Bool)
  | 0, acc, reads, sawShort => pure (acc.extract 0 (min acc.size count), reads, sawShort)
  | fuel + 1, acc, reads, sawShort =>
      if acc.size >= count then
        pure (acc.extract 0 count, reads, sawShort)
      else do
        match ← stream.read carrier request with
        | none => throw eof
        | some chunk =>
            let short := chunk.size.toUInt64 < request
            readExactlyAux stream carrier count request eof fuel
              (acc ++ chunk) (reads + 1) (sawShort || short)

private def readExactly {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (count : Nat) (request : UInt64) (eof : ε) :
    Task.EAsync ε (ByteArray × Nat × Bool) :=
  readExactlyAux stream carrier count request eof 1024 ByteArray.empty 0 false

/-- Write the whole buffer, advancing by the count each call accepted and recording how many calls it took. A
zero-byte acceptance is the `zero` failure. -/
private def writeAllAux {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (bytes : ByteArray) (zero : ε) : Nat → Nat → Nat → Task.EAsync ε (Nat × Nat)
  | 0, _, _ => throw zero
  | fuel + 1, offset, calls =>
      if offset >= bytes.size then pure (offset, calls)
      else do
        let n ← stream.write carrier (bytes.extract offset bytes.size)
        if n == 0 then throw zero
        else writeAllAux stream carrier bytes zero fuel (offset + n) (calls + 1)

private def writeAll {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (bytes : ByteArray) (zero : ε) : Task.EAsync ε (Nat × Nat) :=
  writeAllAux stream carrier bytes zero 1024 0 0

/-- A test-only consumer-side wrapper that makes the carrier accept at most `cap` bytes per write. It forces the
short-write path over a carrier whose own native write always accepts the whole buffer. -/
private def capWrites {ε α : Type} (stream : ConnectedStream ε α) (cap : Nat) :
    ConnectedStream ε α where
  read := stream.read
  write := fun carrier bytes =>
    if bytes.size <= cap then stream.write carrier bytes
    else stream.write carrier (bytes.extract 0 cap)
  flush := stream.flush
  close := stream.close

/-- A test-only consumer-side wrapper that makes a carrier return at most `cap` bytes per read. It forces the
short-read path over a carrier whose own native read may return the whole request at once, so an accumulating
read is observed across several calls instead of one. -/
private def capReads {ε α : Type} (stream : ConnectedStream ε α) (cap : Nat) :
    ConnectedStream ε α where
  read := fun carrier size =>
    if size.toNat <= cap then stream.read carrier size else stream.read carrier cap.toUInt64
  write := stream.write
  flush := stream.flush
  close := stream.close

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def tcpNeverStop : IO (Task.Task Unit) := do
  let cell ← (Task.Join.new : IO (Task.Join Unit))
  let token ← Task.Cancel.new
  return ⟨cell, token⟩

/-- Resolve `signal` and then run `op` in the same step, so the continuation of an awaited signal runs only
after `op` has parked or completed. -/
private def signalBefore (signal : Task.Join Unit) (op : Task.Async α) : Task.Async α :=
  ⟨fun k ctx => do
    Task.Join.resolveFirst signal ctx.resumeShared ()
    op.step k ctx⟩

private def awaitSignal (signal : Task.Join Unit) : Task.EAsync LeanIn.Net.Error Unit := do
  let token ← netAct Task.Cancel.new
  let _ ← Task.EAsync.ofAsync
    (Task.Async.await (show Task.Task Unit from ⟨signal, token⟩))
  pure ()

/-! ## The fake consumer -/

private def freshFake (closeRefused : Bool) : IO FakeState :=
  return {
    pending := ["abcdefgh".toUTF8, "ijkl".toUTF8]
    readCap := 4
    writeCap := 4
    closeRefused := closeRefused
  }

/-- Report a close refusal on the record and on stderr, so it is not readable as success. -/
private def reportCloseRefusal (detail : String) : IO Unit := do
  IO.eprintln s!"streamContract|fake-close-refused|error={detail}"
  IO.println s!"streamContract|fake-close-refused|close=refused|detail={detail}"

private async def fakeCloseRefusedProgram (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (fake : Fake) : Unit := do
  let _unused := u
  let stream : ConnectedStream IO.Error Fake := fakeStream
  let closed : Except IO.Error Unit :=
    await (LeanIn.Async.awaitOp push (stream.close fake))
  match closed with
  | .ok () =>
      await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO
        (IO.println "streamContract|fake-close-refused|close=ok|detail=none")))
      return ()
  | .error err =>
      await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO
        (reportCloseRefusal (toString err))))
      return ()

private async def fakeProgram (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (fake : Fake) (state : IO.Ref FakeState) : Unit := do
  let _unused := u
  let stream : ConnectedStream IO.Error Fake := fakeStream
  let eof : IO.Error := IO.userError "streamContract fake: the scripted read ended early"
  let zero : IO.Error := IO.userError "streamContract fake: write made no progress"
  let readResult : Except IO.Error (ByteArray × Nat × Bool) :=
    await (LeanIn.Async.awaitOp push (readExactly stream fake 12 64 eof))
  match readResult with
  | .error err => throw err
  | .ok got =>
      let data : ByteArray := got.1
      let reads : Nat := got.2.1
      let sawShort : Bool := got.2.2
      if !(data.size == 12 && String.fromUTF8! data == "abcdefghijkl") then
        throw (IO.userError s!"streamContract fake: read {String.fromUTF8! data}")
      let writeResult : Except IO.Error (Nat × Nat) :=
        await (LeanIn.Async.awaitOp push (writeAll stream fake "hello world".toUTF8 zero))
      match writeResult with
      | .error err => throw err
      | .ok acceptedPair =>
          let accepted : Nat := acceptedPair.1
          let writes : Nat := acceptedPair.2
          if accepted != 11 then
            throw (IO.userError s!"streamContract fake: accepted {accepted} bytes")
          let flushed : Except IO.Error Unit :=
            await (LeanIn.Async.awaitOp push (stream.flush fake))
          match flushed with
          | .error err => throw err
          | .ok () =>
              let s : FakeState :=
                await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO state.get))
              if s.written != "hello world".toUTF8 then
                throw (IO.userError "streamContract fake: the accepted bytes differ from the message")
              let closed : Except IO.Error Unit :=
                await (LeanIn.Async.awaitOp push (stream.close fake))
              match closed with
              | .error err => throw err
              | .ok () =>
                  let refusedResult : Except IO.Error (Option ByteArray) :=
                    await (LeanIn.Async.awaitOp push (stream.read fake 1))
                  let refused : String := match refusedResult with
                    | .error err => toString err
                    | .ok none => "eof"
                    | .ok (some _) => "data"
                  await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO
                    (IO.println s!"streamContract|fake|read={String.fromUTF8! data}|reads={reads}|partial={yesNo sawShort}|write={String.fromUTF8! s.written}|writes={writes}|shortWrite={yesNo (writes > 1)}|flush={s.flushes}|close=ok|refused=yes|detail={refused}")))
                  return ()

private def runFake (closeRefused : Bool) : IO UInt32 := do
  let state ← IO.mkRef (← freshFake closeRefused)
  let fake : Fake := ⟨state⟩
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  if closeRefused then
    let outcome : Except IO.Error Unit ←
      Runtime.run e (fakeCloseRefusedProgram () (Runtime.sharedPush e) fake)
    Runtime.Io.stop
    match outcome with
    | .ok () => return 0
    | .error err => IO.eprintln s!"streamContract|fake-close-refused|error={err}"; return 1
  else
    let outcome : Except IO.Error Unit ←
      Runtime.run e (fakeProgram () (Runtime.sharedPush e) fake state)
    Runtime.Io.stop
    match outcome with
    | .ok () => return 0
    | .error err => IO.eprintln s!"streamContract|fake|error={err}"; return 1

/-! ## The TCP consumer -/

private async def runTcpProgram (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (port : UInt16) : Except LeanIn.Net.Error Unit := do
  let _unused := u
  let connected : Except LeanIn.Net.Error LeanIn.Net.Tcp.Client :=
    await (LeanIn.Async.awaitOp push
      (toNet (LeanIn.Net.Tcp.connect (LeanIn.Runtime.loopback port))))
  match connected with
  | .error err => return .error err
  | .ok clientArg =>
      let c : LeanIn.Net.Tcp.Client := clientArg
      let stream : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.Client :=
        LeanIn.Net.Tcp.connectedStream
      let eof : LeanIn.Net.Error :=
        LeanIn.Net.Error.io "streamContract tcp: the peer closed before the scripted bytes arrived"
      let zero : LeanIn.Net.Error :=
        LeanIn.Net.Error.io "streamContract tcp: write made no progress"
      let read1 : Except LeanIn.Net.Error (ByteArray × Nat × Bool) :=
        await (LeanIn.Async.awaitOp push (readExactly stream c 8 64 eof))
      match read1 with
      | .error err => return .error err
      | .ok got1 =>
          let first : ByteArray := got1.1
          let reads1 : Nat := got1.2.1
          let partial1 : Bool := got1.2.2
          let write1 : Except LeanIn.Net.Error (Nat × Nat) :=
            await (LeanIn.Async.awaitOp push (writeAll stream c "sync\n".toUTF8 zero))
          match write1 with
          | .error err => return .error err
          | .ok gotSync =>
              let syncBytes : Nat := gotSync.1
              let syncCalls : Nat := gotSync.2
              let read2 : Except LeanIn.Net.Error (ByteArray × Nat × Bool) :=
                await (LeanIn.Async.awaitOp push (readExactly stream c 4 64 eof))
              match read2 with
              | .error err => return .error err
              | .ok got2 =>
                  let second : ByteArray := got2.1
                  let reads2 : Nat := got2.2.1
                  let partial2 : Bool := got2.2.2
                  let capped : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.Client :=
                    capWrites stream 4
                  let write2 : Except LeanIn.Net.Error (Nat × Nat) :=
                    await (LeanIn.Async.awaitOp push
                      (writeAll capped c "hello world".toUTF8 zero))
                  match write2 with
                  | .error err => return .error err
                  | .ok gotPayload =>
                      let payloadBytes : Nat := gotPayload.1
                      let payloadCalls : Nat := gotPayload.2
                      let flushed : Except LeanIn.Net.Error Unit :=
                        await (LeanIn.Async.awaitOp push (stream.flush c))
                      match flushed with
                      | .error err => return .error err
                      | .ok () =>
                          let closed : Except LeanIn.Net.Error Unit :=
                            await (LeanIn.Async.awaitOp push (stream.close c))
                          match closed with
                          | .error err => return .error err
                          | .ok () =>
                              let readAfter : Except LeanIn.Net.Error (Option ByteArray) :=
                                await (LeanIn.Async.awaitOp push (stream.read c 1))
                              -- Only a captured error is a refusal; EOF or returned data is an observed
                              -- non-refusal with its own detail.
                              let refused : Bool := match readAfter with
                                | .error _ => true
                                | .ok none => false
                                | .ok (some _) => false
                              let detail : String := match readAfter with
                                | .error err => netName err
                                | .ok none => "eof"
                                | .ok (some _) => "data"
                              let sawShort : Bool := partial1 || partial2
                              let shortWrite : Bool := payloadCalls > 1
                              if !(first.size == 8 && String.fromUTF8! first == "abcdefgh") then
                                return .error (LeanIn.Net.Error.io
                                  s!"streamContract tcp: first read {String.fromUTF8! first}")
                              if !(syncBytes == 5 && syncCalls == 1) then
                                return .error (LeanIn.Net.Error.io
                                  s!"streamContract tcp: sync write accepted={syncBytes} calls={syncCalls}")
                              if !(second.size == 4 && String.fromUTF8! second == "ijkl") then
                                return .error (LeanIn.Net.Error.io
                                  s!"streamContract tcp: second read {String.fromUTF8! second}")
                              if payloadBytes != 11 then
                                return .error (LeanIn.Net.Error.io
                                  s!"streamContract tcp: payload accepted={payloadBytes}")
                              await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO
                                (IO.println s!"streamContract|tcp|read={String.fromUTF8! (first ++ second)}|reads={reads1 + reads2}|partial={yesNo sawShort}|write=hello world|writes={payloadCalls}|shortWrite={yesNo shortWrite}|flush=ok|close=ok|refused={yesNo refused}|detail={detail}")))
                              return .ok ()

private def runTcp (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error (Except LeanIn.Net.Error Unit) ←
    Runtime.run e (runTcpProgram () (Runtime.sharedPush e) port)
  Runtime.Io.stop
  match outcome with
  | .ok (.ok ()) => return 0
  | .ok (.error err) => IO.eprintln s!"streamContract|tcp|error={netName err}"; return 1
  | .error io =>
      IO.eprintln s!"streamContract|tcp|error={netName (.io (toString io))}"
      return 1

/-- CS11: the `recv?` field of the re-typed `Tcp.connectedStream` over real loopback connections: the first
peer sends immediately, the second stays silent for the deadline, and the third sends after `stop-resolved\n`. -/
private def runTcpRecv (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync LeanIn.Net.Error Unit := do
    let stream : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.Client := LeanIn.Net.Tcp.connectedStream
    match LeanIn.Net.ConnectedStream.recv? stream with
    | none => throw (.io "streamContract tcp-recv: Tcp.connectedStream does not advertise recv?")
    | some read? => do
        let hooks ← netAct Runtime.Hooks.new
        let clock := Runtime.Clock.live hooks
        -- Data-first: the peer sends its payload immediately on the first connection.
        let dc ← toNet (LeanIn.Net.Tcp.connect (LeanIn.Runtime.loopback port))
        let dStop ← netAct tcpNeverStop
        match ← read? hooks clock dc dStop none with
        | some (some bytes) =>
            netAct (IO.println s!"streamContract|tcp-recv|case=data|outcome=data|bytes={String.fromUTF8! bytes}")
        | some none => throw (.io "streamContract tcp-recv data leg: end of stream")
        | none => throw (.io "streamContract tcp-recv data leg: stop")
        let _ ← stream.close dc
        -- Deadline-first on a silent connection: the typed Net.Error constructor name.
        let tc ← toNet (LeanIn.Net.Tcp.connect (LeanIn.Runtime.loopback port))
        let tStop ← netAct tcpNeverStop
        let deadline : Option Std.Time.Millisecond.Offset :=
          some (Std.Time.Millisecond.Offset.ofNat 100)
        match ← capture (read? hooks clock tc tStop deadline) with
        | .error err =>
            netAct (IO.println s!"streamContract|tcp-recv|case=deadline|outcome=error|detail={netName err}")
        | .ok _ => throw (.io "streamContract tcp-recv deadline leg: completed instead of timing out")
        let _ ← stream.close tc
        -- Stop-first with nothing consumed: a parked field read reports outer none, then the peer sends its
        -- payload after `stop-resolved\n` and a plain dictionary read receives it.
        let sc ← toNet (LeanIn.Net.Tcp.connect (LeanIn.Runtime.loopback port))
        let stopCell ← netAct LeanIn.Task.Join.new
        let stopToken ← netAct LeanIn.Task.Cancel.new
        let stop : LeanIn.Task.Task Unit := ⟨stopCell, stopToken⟩
        let signal ← netAct LeanIn.Task.Join.new
        let h ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn
          (signalBefore signal (read? hooks clock sc stop none)))
        awaitSignal signal
        let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
        netAct (LeanIn.Task.Join.resolveFirst stopCell push ())
        let first ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
        match first with
        | .ok none => pure ()
        | .ok _ => throw (.io "streamContract tcp-recv stop leg: did not report the stop")
        | .error err => throw (.io s!"streamContract tcp-recv stop leg failed: {netName err}")
        let _ ← toNet (LeanIn.Net.Tcp.send sc "stop-resolved\n".toUTF8)
        match ← stream.read sc 64 with
        | some bytes =>
            netAct (IO.println s!"streamContract|tcp-recv|case=stop|outcome=stop|after={String.fromUTF8! bytes}")
        | none => throw (.io "streamContract tcp-recv stop leg: a later read reached end of stream")
        let _ ← stream.close sc
  let outcome : Except LeanIn.Net.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err => IO.eprintln s!"streamContract|tcp-recv|error={netName err}"; return 1

/-! ## The pinned-client consumer -/

/-- The pinned-client sequence as one owner-loop computation: connect, write `ping`, flush, accumulate exactly
four response bytes through the one-byte read cap, close, then read once more. Every pinned operation is
owner-only, so the whole chain runs in one `Runtime.runOn`; a failure is recorded as the field of the stage that
produced it. -/
private def pinnedProgram (port : UInt16) : Task.EAsync LeanIn.Net.Error (Array String) := do
  let eof := LeanIn.Net.Error.io "streamContract pinned: the peer closed before pong arrived"
  let stream : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.PinnedClient :=
    LeanIn.Net.Tcp.PinnedClient.connectedStream
  match ← capture (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port)) with
  | .error err => return #[s!"connect={netName err}"]
  | .ok pc =>
      match ← capture (stream.write pc "ping".toUTF8) with
      | .error err => return #[s!"write={netName err}"]
      | .ok accepted =>
          match ← capture (stream.flush pc) with
          | .error err => return #[s!"write={accepted}", s!"flush={netName err}"]
          | .ok () =>
              match ← capture (readExactly (capReads stream 1) pc 4 4 eof) with
              | .error err =>
                  return #[s!"write={accepted}", "flush=ok", s!"read={netName err}"]
              | .ok (bytes, reads, sawShort) =>
                  let fields : Array String :=
                    #[s!"write={accepted}", "flush=ok", s!"read={String.fromUTF8! bytes}",
                      s!"reads={reads}", s!"partial={yesNo sawShort}"]
                  match ← capture (stream.close pc) with
                  | .error err => return fields.push s!"close={netName err}"
                  | .ok () =>
                      match ← capture (stream.read pc 1) with
                      | .error err => return (fields.push "close=ok").push s!"refused={netName err}"
                      | .ok none => return (fields.push "close=ok").push "refused=eof"
                      | .ok (some _) => return (fields.push "close=ok").push "refused=data"

/-- Drive `pinnedProgram` in one `Runtime.runOn` on the loop `withCarrierLoop` supplies, then print its one
record. -/
private def runPinned (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← LeanIn.Runtime.runOn lp e (pinnedProgram port) with
    | .error err => IO.eprintln s!"streamContract|pinned|error={netName err}"; return 1
    | .ok fields =>
        IO.println s!"streamContract|pinned|{String.intercalate "|" fields.toList}"
        return 0

/-! ## The pipe and stub-projection consumers -/

/-- A one-shot completion latch for the dedicated pipe loop's publication. -/
private structure PipeLatch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def PipeLatch.new : IO PipeLatch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def PipeLatch.signal (l : PipeLatch) : IO Unit :=
  l.state.atomically do
    set true
    l.cv.notifyAll

private def PipeLatch.wait (l : PipeLatch) : IO Unit :=
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

/-- One carrier loop on a dedicated thread, bound and registered there, with its wheel on a virtual time base
so `driveOnce` reads no live clock. -/
private structure PipeLoop where
  lp    : IO.Ref (Option LeanIn.Runtime.Io.CarrierLoop)
  done  : Std.Mutex Bool
  ready : PipeLatch
  task  : _root_.Task (Except IO.Error Unit)

private def startPipeLoop : IO PipeLoop := do
  let lpRef ← IO.mkRef (none : Option LeanIn.Runtime.Io.CarrierLoop)
  let done ← Std.Mutex.new false
  let ready ← PipeLatch.new
  let task ← IO.asTask (do
      try
        let lp ← LeanIn.Runtime.Io.CarrierLoop.new
        try
          lp.bootstrap
          LeanIn.Runtime.Io.registerCarrierLoop lp
          let clockId ← LeanIn.Runtime.Io.WheelClockId.fresh
          let dummyCancel ← LeanIn.Task.Cancel.new
          match ← LeanIn.Runtime.Io.armOnOwnCarrierLoop? clockId (pure 0) 0 dummyCancel
              (pure ()) (pure ()) (pure 0) with
          | some (_, retire) => retire
          | none =>
              throw (.userError
                "streamContract pipe: the dedicated carrier loop was not registered for its virtual clock")
          lpRef.set (some lp)
          ready.signal
          let mut go := true
          while go do
            let _ ← lp.driveOnce false
            go := !(← done.atomically do return (← get))
        finally
          lp.shutdownAndFree
      catch e =>
        ready.signal
        throw e) _root_.Task.Priority.dedicated
  return { lp := lpRef, done := done, ready := ready, task := task }

private def stopPipeLoop (h : PipeLoop) : IO (Option IO.Error) := do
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

private def pipeNeverStop : IO (Task.Task Unit) := do
  let cell ← (Task.Join.new : IO (Task.Join Unit))
  let token ← Task.Cancel.new
  return ⟨cell, token⟩

/-- Drive `Pipe.connectedStream`'s optional `recv?` field. The dictionary is the subject; a dictionary without
the field fails loudly rather than falling back. -/
private def pipeRecv? (stream : ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock) (c : LeanIn.Runtime.Conn)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync IO.Error (Option (Option ByteArray)) :=
  match LeanIn.Net.ConnectedStream.recv? stream with
  | some read? => read? hooks clock c stop deadline
  | none => Task.EAsync.fail (.userError "streamContract pipe: Pipe.connectedStream does not offer recv?")

private def pipeProgram (lp : LeanIn.Runtime.Io.CarrierLoop) (hc : Runtime.HarnessClock)
    (clock : Runtime.Clock) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream IO.Error LeanIn.Runtime.Conn := LeanIn.Net.Pipe.connectedStream
  let hooks ← ioAct Runtime.Hooks.new
  let shared ← Task.EAsync.ofAsync Task.Async.resumeShared
  let deadline := Std.Time.Millisecond.Offset.ofNat 1000

  -- Data-first: the peer's bytes are already in the socket, and the dictionary's cancelable read returns them.
  let (dLeft, dRight) ← ioAct LeanIn.Net.Pipe.pair
  let dPeer ← LeanIn.Net.Pipe.End.adopt dLeft lp
  let dClient ← LeanIn.Net.Pipe.End.adopt dRight lp
  let dWritten ← stream.write dPeer "hello".toUTF8
  unless dWritten == 5 do
    throw (.userError s!"streamContract pipe data: write accepted {dWritten}")
  let dStop ← ioAct pipeNeverStop
  match ← capture (pipeRecv? stream hooks clock dClient dStop none) with
  | .ok (some (some bytes)) =>
      ioAct (IO.println s!"streamContract|pipe|case=data|outcome=data|bytes={String.fromUTF8! bytes}")
  | .ok none => throw (.userError "streamContract pipe data: recv? reported stop")
  | .ok (some none) => throw (.userError "streamContract pipe data: recv? reported end of stream")
  | .error e => throw (.userError s!"streamContract pipe data: recv? failed: {e}")
  let _ ← stream.close dPeer
  let _ ← stream.close dClient

  -- Deadline-first: the peer is silent until the harness clock advances to the armed deadline, which reports the
  -- stable D4 message; a later plain read still receives the peer's bytes, so the expiry consumed nothing.
  let (tLeft, tRight) ← ioAct LeanIn.Net.Pipe.pair
  let tPeer ← LeanIn.Net.Pipe.End.adopt tLeft lp
  let tClient ← LeanIn.Net.Pipe.End.adopt tRight lp
  let tStop ← ioAct pipeNeverStop
  match ← capture (pipeRecv? stream hooks clock tClient tStop (some deadline)) with
  | .ok (some (some _)) => throw (.userError "streamContract pipe deadline: recv? returned data")
  | .ok none => throw (.userError "streamContract pipe deadline: recv? reported stop")
  | .ok (some none) => throw (.userError "streamContract pipe deadline: recv? reported end of stream")
  | .error e => do
      let _ ← stream.write tPeer "kept".toUTF8
      let after ← match ← stream.read tClient 64 with
        | none => throw (.userError "streamContract pipe deadline: a later read reported end of stream")
        | some bytes => pure bytes
      ioAct (IO.println
        s!"streamContract|pipe|case=deadline|outcome=error|detail={toString e}|after={String.fromUTF8! after}")
  let _ ← stream.close tPeer
  let _ ← stream.close tClient

  -- Stop-first: stop and deadline are both supplied and the peer is silent, so the already-resolved stop wins and
  -- reports outer `none`. The harness clock then fires the armed deadline, withdrawing the parked read while no
  -- data is in flight; the peer sends afterwards and a plain read receives the bytes.
  let (sLeft, sRight) ← ioAct LeanIn.Net.Pipe.pair
  let sPeer ← LeanIn.Net.Pipe.End.adopt sLeft lp
  let sClient ← LeanIn.Net.Pipe.End.adopt sRight lp
  let sCell ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let sToken ← ioAct Task.Cancel.new
  let _ ← ioAct (Task.Join.resolveFirst sCell shared ())
  let sStop : Task.Task Unit := ⟨sCell, sToken⟩
  match ← capture (pipeRecv? stream hooks clock sClient sStop (some deadline)) with
  | .ok none => do
      let advanced ← ioAct (Runtime.HarnessClock.advance hc)
      unless advanced do
        throw (.userError "streamContract pipe stop: the harness clock had no deadline to advance")
      let _ ← stream.write sPeer "kept".toUTF8
      let after ← match ← stream.read sClient 64 with
        | none => throw (.userError "streamContract pipe stop: a later read reported end of stream")
        | some bytes => pure bytes
      ioAct (IO.println
        s!"streamContract|pipe|case=stop|outcome=stop|advance={yesNo advanced}|after={String.fromUTF8! after}")
  | .ok (some _) => throw (.userError "streamContract pipe stop: recv? returned data or end of stream")
  | .error e => throw (.userError s!"streamContract pipe stop: recv? failed: {e}")
  let _ ← stream.close sPeer
  let _ ← stream.close sClient
  pure ()

private def runPipe : IO UInt32 := do
  let loop ← startPipeLoop
  loop.ready.wait
  match ← loop.lp.get with
  | none => do
      let stopFailure ← stopPipeLoop loop
      IO.eprintln s!"streamContract|pipe|error=the carrier loop did not publish (teardown={stopFailure})"
      return 1
  | some lp => do
      let e ← Sched.Executor.new LeanIn.Task.Item 256 1
      let hc ← Runtime.HarnessClock.new
      let clock := Runtime.HarnessClock.clock hc
      let outcome : Except IO.Error Unit ← Runtime.runVirtual hc e (pipeProgram lp hc clock)
      Runtime.Io.stop
      let stopFailure ← stopPipeLoop loop
      match stopFailure, outcome with
      | some err, _ =>
          IO.eprintln s!"streamContract|pipe|error=loop teardown: {err}"
          return 1
      | none, .error err =>
          IO.eprintln s!"streamContract|pipe|error={err}"
          return 1
      | none, .ok () => return 0

/-- The stub projection: the fixture's scripted fake carries the field at its default, so the exe reports the
projection `recv? = none` without any production carrier left unwired for the example. -/
private def runStub : IO UInt32 := do
  let stream : ConnectedStream IO.Error Fake := fakeStream
  match LeanIn.Net.ConnectedStream.recv? stream with
  | none =>
      IO.println "streamContract|stub|recv?=none"
      return 0
  | some _ =>
      IO.println "streamContract|stub|recv?=some"
      return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["fake"] => runFake false
  | ["fake-close-refused"] => runFake true
  | ["tcp", port] => runTcp ((port.toNat?.getD 0).toUInt16)
  | ["tcp-recv", port] => runTcpRecv ((port.toNat?.getD 0).toUInt16)
  | ["pinned", port] => runPinned ((port.toNat?.getD 0).toUInt16)
  | ["pipe"] => runPipe
  | ["stub"] => runStub
  | _ =>
      IO.eprintln "usage: streamContract (fake | fake-close-refused | tcp <port> | tcp-recv <port> | pinned <port> | pipe | stub)"
      return 2

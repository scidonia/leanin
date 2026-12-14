module

import LeanIn
import LeanIn.Net.Tcp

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
* `pinned <port>` — connects through `PinnedClient.connect` on its owning carrier loop and drives the
  `PinnedClient.connectedStream` record against an echo peer: write `ping`, flush, accumulate the four `pong`
  bytes through a consumer-side one-byte read cap, close, then read once more to observe `.closed`. The whole
  sequence is one owner-loop computation, because the pinned handle's operations are owner-only.

No mode reaches an external network or a live clock beyond the repository's local loopback fixture.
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

private def runFake (closeRefused : Bool) : IO UInt32 := do
  let state ← IO.mkRef (← freshFake closeRefused)
  let fake : Fake := ⟨state⟩
  let stream : ConnectedStream IO.Error Fake := fakeStream
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  if closeRefused then
    let prog : Task.EAsync IO.Error Unit := do
      match ← capture (stream.close fake) with
      | .ok () => ioAct (IO.println "streamContract|fake-close-refused|close=ok|detail=none")
      | .error err => ioAct (reportCloseRefusal (toString err))
    let outcome : Except IO.Error Unit ← Runtime.run e prog
    Runtime.Io.stop
    match outcome with
    | .ok () => return 0
    | .error err => IO.eprintln s!"streamContract|fake-close-refused|error={err}"; return 1
  else
    let prog : Task.EAsync IO.Error Unit := do
      let eof := IO.userError "streamContract fake: the scripted read ended early"
      let zero := IO.userError "streamContract fake: write made no progress"
      let (data, reads, sawShort) ← readExactly stream fake 12 64 eof
      unless data.size == 12 && String.fromUTF8! data == "abcdefghijkl" do
        throw (IO.userError s!"streamContract fake: read {String.fromUTF8! data}")
      let (accepted, writes) ← writeAll stream fake "hello world".toUTF8 zero
      unless accepted == 11 do
        throw (IO.userError s!"streamContract fake: accepted {accepted} bytes")
      stream.flush fake
      let s ← ioAct state.get
      unless s.written == "hello world".toUTF8 do
        throw (IO.userError "streamContract fake: the accepted bytes differ from the message")
      stream.close fake
      let refused := match ← capture (stream.read fake 1) with
        | .error err => toString err
        | .ok none => "eof"
        | .ok (some _) => "data"
      ioAct (IO.println s!"streamContract|fake|read={String.fromUTF8! data}|reads={reads}|partial={yesNo sawShort}|write={String.fromUTF8! s.written}|writes={writes}|shortWrite={yesNo (writes > 1)}|flush={s.flushes}|close=ok|refused=yes|detail={refused}")
    let outcome : Except IO.Error Unit ← Runtime.run e prog
    Runtime.Io.stop
    match outcome with
    | .ok () => return 0
    | .error err => IO.eprintln s!"streamContract|fake|error={err}"; return 1

/-! ## The TCP consumer -/

private def runTcp (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync LeanIn.Net.Error Unit := do
    let c ← toNet (LeanIn.Net.Tcp.connect (LeanIn.Runtime.loopback port))
    let stream : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.Client := LeanIn.Net.Tcp.connectedStream
    let eof := LeanIn.Net.Error.io "streamContract tcp: the peer closed before the scripted bytes arrived"
    let zero := LeanIn.Net.Error.io "streamContract tcp: write made no progress"
    let (first, reads1, partial1) ← readExactly stream c 8 64 eof
    let (syncBytes, syncCalls) ← writeAll stream c "sync\n".toUTF8 zero
    let (second, reads2, partial2) ← readExactly stream c 4 64 eof
    let capped := capWrites stream 4
    let (payloadBytes, payloadCalls) ← writeAll capped c "hello world".toUTF8 zero
    stream.flush c
    stream.close c
    -- Only a captured error is a refusal; EOF or returned data is an observed non-refusal with its own detail.
    let (refused, detail) ← match ← capture (stream.read c 1) with
      | .error err => pure (true, netName err)
      | .ok none => pure (false, "eof")
      | .ok (some _) => pure (false, "data")
    let sawShort := partial1 || partial2
    let shortWrite := payloadCalls > 1
    unless first.size == 8 && String.fromUTF8! first == "abcdefgh" do
      throw (LeanIn.Net.Error.io s!"streamContract tcp: first read {String.fromUTF8! first}")
    unless syncBytes == 5 && syncCalls == 1 do
      throw (LeanIn.Net.Error.io s!"streamContract tcp: sync write accepted={syncBytes} calls={syncCalls}")
    unless second.size == 4 && String.fromUTF8! second == "ijkl" do
      throw (LeanIn.Net.Error.io s!"streamContract tcp: second read {String.fromUTF8! second}")
    unless payloadBytes == 11 do
      throw (LeanIn.Net.Error.io s!"streamContract tcp: payload accepted={payloadBytes}")
    netAct (IO.println s!"streamContract|tcp|read={String.fromUTF8! (first ++ second)}|reads={reads1 + reads2}|partial={yesNo sawShort}|write=hello world|writes={payloadCalls}|shortWrite={yesNo shortWrite}|flush=ok|close=ok|refused={yesNo refused}|detail={detail}")
  let outcome : Except LeanIn.Net.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err => IO.eprintln s!"streamContract|tcp|error={netName err}"; return 1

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

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["fake"] => runFake false
  | ["fake-close-refused"] => runFake true
  | ["tcp", port] => runTcp ((port.toNat?.getD 0).toUInt16)
  | ["pinned", port] => runPinned ((port.toNat?.getD 0).toUInt16)
  | _ =>
      IO.eprintln "usage: streamContract (fake | fake-close-refused | tcp <port> | pinned <port>)"
      return 2

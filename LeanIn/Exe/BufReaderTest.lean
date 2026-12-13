module

import LeanIn

/-!
# The test-only consumer for the buffered reader

`lake exe bufReaderTest <mode>` drives `LeanIn.Net.BufReader` over a deterministic in-process fake that serves
scripted byte chunks through `ConnectedStream`. No mode reaches the network or a live clock.

* `short-read` — one ten-byte request over a fake capped at three bytes per underlying read, so the reader must
  collect the scripted source across four short reads.
* `retain` — an eight-byte source behind two four-byte requests: the first read returns the four-byte prefix and
  the second returns the four-byte suffix from the retained bytes, with no further underlying read.
* `eof` — a six-byte source behind three four-byte requests: the first returns four bytes, the second returns
  the two retained bytes while the underlying stream reports end of stream, and the third reports end of stream
  with nothing retained.

Each mode prints one structured `bufReaderTest|...|field=value` record naming the scripted source, every
request, every returned value (`eof` for end of stream), and the underlying read count. A consumer passes the
bytes it was given; the fake holds only the scripted input and never retains bytes past a request itself.
-/

open LeanIn
open LeanIn.Net

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private structure FakeState where
  /-- The scripted chunks still to deliver, in order. -/
  pending : List ByteArray := []
  /-- The most bytes one underlying read returns. -/
  readCap : Nat := 4096
  /-- How many underlying reads the reader has issued. -/
  reads : Nat := 0
  /-- Some underlying read returned fewer bytes than the reader asked for. -/
  sawShort : Bool := false

private structure Fake where
  state : IO.Ref FakeState

private def Fake.read (f : Fake) (size : UInt64) : Task.EAsync IO.Error (Option ByteArray) := do
  let s ← ioAct f.state.get
  match s.pending with
  | [] =>
      ioAct (f.state.set { s with reads := s.reads + 1 })
      return none
  | chunk :: rest =>
      let n := min s.readCap (min size.toNat chunk.size)
      let out := chunk.extract 0 n
      let remaining := chunk.extract n chunk.size
      let pending := if remaining.size == 0 then rest else remaining :: rest
      ioAct (f.state.set { s with
        pending := pending
        reads := s.reads + 1
        sawShort := s.sawShort || n < size.toNat })
      return (some out)

private def Fake.write (_ : Fake) (_ : ByteArray) : Task.EAsync IO.Error Nat :=
  throw (IO.userError "bufReaderTest fake: write is not part of the read harness")

private def Fake.flush (_ : Fake) : Task.EAsync IO.Error Unit :=
  throw (IO.userError "bufReaderTest fake: flush is not part of the read harness")

private def Fake.close (_ : Fake) : Task.EAsync IO.Error Unit :=
  throw (IO.userError "bufReaderTest fake: close is not part of the read harness")

private def fakeStream : ConnectedStream IO.Error Fake where
  read := Fake.read
  write := Fake.write
  flush := Fake.flush
  close := Fake.close

/-- A read result as a record value: the bytes themselves, or `eof` when the reader reported end of stream. -/
private def render : Option ByteArray → String
  | none => "eof"
  | some bytes => String.fromUTF8! bytes

private def readSize : Option ByteArray → Nat
  | none => 0
  | some bytes => bytes.size

private def eofFlag : Option ByteArray → String
  | none => "yes"
  | some _ => "no"

/-- Run one driver body against a fresh fake over the scripted `pending` chunks, with `readCap` as the most
bytes one underlying read returns. -/
private def runWithFake (pending : List ByteArray) (readCap : Nat)
    (body : IO.Ref FakeState → BufReader IO.Error Fake → Task.EAsync IO.Error Unit) : IO UInt32 := do
  let state ← IO.mkRef { pending := pending, readCap := readCap }
  let fake : Fake := ⟨state⟩
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync IO.Error Unit := do
    let reader ← liftM (BufReader.create fakeStream fake)
    body state reader
  let outcome : Except IO.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err => IO.eprintln s!"bufReaderTest|error={err}"; return 1

private def runShortRead : IO UInt32 :=
  runWithFake ["abcdefghij".toUTF8] 3 fun state reader => do
    let result ← reader.read 10
    let s ← ioAct state.get
    ioAct (IO.println s!"bufReaderTest|short-read|source=abcdefghij|request=10|read={render result}|readSize={readSize result}|eof={eofFlag result}|underlyingReads={s.reads}|underlyingShort={yesNo s.sawShort}")

private def runRetain : IO UInt32 :=
  runWithFake ["abcdefgh".toUTF8] 8 fun state reader => do
    let first ← reader.read 4
    let afterFirst ← ioAct state.get
    let second ← reader.read 4
    let afterSecond ← ioAct state.get
    ioAct (IO.println s!"bufReaderTest|retain|source=abcdefgh|firstRequest=4|first={render first}|firstReadSize={readSize first}|firstEof={eofFlag first}|secondRequest=4|second={render second}|secondReadSize={readSize second}|secondEof={eofFlag second}|firstUnderlying={afterFirst.reads}|secondUnderlying={afterSecond.reads - afterFirst.reads}|underlyingReads={afterSecond.reads}")

private def runEof : IO UInt32 :=
  runWithFake ["abcdef".toUTF8] 6 fun state reader => do
    let first ← reader.read 4
    let firstReads ← ioAct state.get
    let second ← reader.read 4
    let secondReads ← ioAct state.get
    let third ← reader.read 4
    let thirdReads ← ioAct state.get
    ioAct (IO.println s!"bufReaderTest|eof|source=abcdef|firstRequest=4|first={render first}|firstEof={eofFlag first}|firstUnderlying={firstReads.reads}|secondRequest=4|second={render second}|secondEof={eofFlag second}|secondUnderlying={secondReads.reads - firstReads.reads}|thirdRequest=4|third={render third}|thirdEof={eofFlag third}|underlyingReads={thirdReads.reads}")

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["short-read"] => runShortRead
  | ["retain"] => runRetain
  | ["eof"] => runEof
  | _ =>
      IO.eprintln "usage: bufReaderTest (short-read | retain | eof)"
      return 2

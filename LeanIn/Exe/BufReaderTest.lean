module

import LeanIn
import LeanIn.Net.Pipe

/-!
# The test-only consumer for the buffered reader

`lake exe bufReaderTest <mode>` drives `LeanIn.Net.BufReader` over a deterministic in-process fake that serves
scripted byte chunks through `ConnectedStream`, except that `field-until` drives the connected-stream record's
optional `recvUntil?` field directly, `field-none` observes that field's absence, and `pipe-assemble` and
`pipe-stop` drive real adopted `Pipe` socketpair ends through `Runtime.Conn` on a harness-clock virtual wheel.
No mode reaches an external network or reads a live clock: the pipe ends are local, and the harness clock
supplies virtual instants rather than a live clock read for assertions.

* `short-read` — one ten-byte request over a fake capped at three bytes per underlying read, so the reader must
  collect the scripted source across four short reads.
* `retain` — an eight-byte source behind two four-byte requests: the first read returns the four-byte prefix and
  the second returns the four-byte suffix from the retained bytes, with no further underlying read.
* `eof` — a six-byte source behind three four-byte requests: the first returns four bytes, the second returns
  the two retained bytes while the underlying stream reports end of stream, and the third reports end of stream
  with nothing retained.

* `field-read` — the reader over a fake offering `recv?`: a four-byte request is assembled across two field
  reads carrying the same stop, deadline, hooks and clock, and the second request is served from the retained
  suffix with no further field call. The record carries the scripted source, both requests and returned values,
  the caller's stop id, hooks marker, clock marker and deadlines, the field-call counts, and one
  `callN<Hooks|Clock|Stop|StopResolved|Deadline>` set per field call.
* `field-eof` — a field EOF after collected bytes returns those bytes, and the next request with nothing
  collected reports the EOF outcome.
* `field-zero` — an empty chunk with nothing collected reports the EOF outcome, an empty chunk after collected
  bytes returns the collected bytes, and a later request reports the EOF outcome.
* `field-stop` — a resolved stop turns a refill into the outer `none` outcome; bytes already collected are
  restored and the next request is served from the suffix with no field call.
* `field-deadline` — a field failure is propagated as the read's error, with the collected suffix restored for
  the next request.
* `fallback` — the same reader over the stub dictionary (no `recv?` field) serves data and EOF through plain
  `read` while a resolved stop and a deadline are supplied, recording the stop, hooks, clock, deadline, plain
  read count and field-call count.
* `until-straddle` — a delimiter-delimited read whose delimiter bytes arrive in separate underlying reads (a
  two-byte per-read cap splits the three-byte delimiter across the second and third deliveries), recording the
  source, delimiter, cap, `found` outcome, returned bytes and size, and each underlying delivery.
* `until-cap` — a cap-exceeded delimiter read returns `capped`, restores the scanned bytes ahead of the suffix,
  and a retry with a bigger cap returns the complete span from the original position, recording both legs.
* `until-suffix` — over-delivered bytes after a delimiter hit are retained and served by the next read with no
  further underlying read, recording both legs.
* `until-stop` — a resolved stop turns a mid-scan refill into the outer `none` outcome with the scanned bytes
  restored; the next plain `recvUntil` returns the full span, recording both legs and the field-call
  observations.
* `readline-strip` — line reads over a source with a `\r\n` line, a bare `\r` mid-line, and a trailing line
  ending the source without `\n`; each leg records its outcome, returned bytes (control bytes escaped) and
  size, plus a plain next read after a found hit served from the retained suffix with no further underlying
  read.
* `field-until` — the connected-stream record's optional `recvUntil?` field, offered by a fake that
  implements it over its scripted chunks and its own suffix cell: legs bind a found hit with its over-delivered
  suffix retained in the carrier cell, a follow-up served from that suffix with no new chunk delivery, a cap
  that restores its scanned bytes ahead of the suffix, and a continuation from the restored suffix into end of
  stream with the collected bytes; the record also carries the fake's per-call hooks, clock, stop and deadline
  observations.
* `field-none` — a stub connected stream whose `recvUntil?` field is `none`: a caller asking the record for a
  delimiter-delimited read observes the refusal honestly, with no silent fallback and no underlying read.
* `pipe-assemble` — one reader over a real adopted pipe end assembles a six-byte request across two underlying
  field reads (the peer writes `abc`, then writes `def` when the harness clock reaches the scheduled virtual
  instant).
* `pipe-stop` — one reader over a real adopted pipe end retains an over-delivered suffix across a stop winner,
  then returns that suffix on the next call after the harness clock withdraws the parked read.

Each mode prints one structured `bufReaderTest|...|field=value` record naming the scripted source, every
request, every returned value (`eof` for end of stream), and the underlying read count. A consumer passes the
bytes it was given; the buffered-reader fake holds only the scripted input and never retains bytes past a
request itself, while the `recvUntil?` field fake keeps its own carrier-side suffix cell.
-/

open LeanIn
open LeanIn.Net

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def yesNo (b : Bool) : String := if b then "yes" else "no"

/-- One scripted outcome of the fake's cancelable read field. `dataThenStop` serves its bytes and resolves the
caller's stop cell, so the next field call observes the resolved stop. -/
private inductive RecvStep where
  | data (bytes : ByteArray)
  | dataThenStop (bytes : ByteArray)
  | eof
  | error (message : String)

/-- What the fake's cancelable field observed from one call. -/
private structure RecvObs where
  hooksMarker : Nat
  clockNow : Nat
  stopId : Nat
  stopResolved : Bool
  deadline : String

private def deadlineText : Option Std.Time.Millisecond.Offset → String
  | none => "none"
  | some d => toString d.toInt.toNat

private structure FakeState where
  /-- The scripted chunks still to deliver, in order. -/
  pending : List ByteArray := []
  /-- The most bytes one underlying read returns. -/
  readCap : Nat := 4096
  /-- How many underlying reads the reader has issued. -/
  reads : Nat := 0
  /-- Some underlying read returned fewer bytes than the reader asked for. -/
  sawShort : Bool := false
  /-- Scripted cancelable field outcomes still to serve, in order. -/
  recvScript : List RecvStep := []
  /-- The bytes each plain underlying read delivered, in order. -/
  readLog : List ByteArray := []
  /-- How many cancelable field calls the reader has issued. -/
  recvCalls : Nat := 0
  /-- The hooks/clock/stop/deadline each cancelable field call was handed, in order. -/
  recvLog : List RecvObs := []
  /-- The fake carrier's own suffix cell for the delimiter-delimited field: bytes delivered past a hit or
  restored on a cap, held by the fake rather than the caller. -/
  suffix : ByteArray := ByteArray.empty
  /-- The hooks/clock/stop/deadline each delimiter-delimited field call was handed, in order. -/
  untilLog : List RecvObs := []
  /-- How many delimiter-delimited field calls the caller issued. -/
  untilCalls : Nat := 0
  /-- How many scripted chunks the delimiter-delimited field has drawn from `pending`. -/
  untilDeliveries : Nat := 0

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
        sawShort := s.sawShort || n < size.toNat
        readLog := s.readLog ++ [out] })
      return (some out)

private def Fake.write (_ : Fake) (_ : ByteArray) : Task.EAsync IO.Error Nat :=
  throw (IO.userError "bufReaderTest fake: write is not part of the read harness")

private def Fake.flush (_ : Fake) : Task.EAsync IO.Error Unit :=
  throw (IO.userError "bufReaderTest fake: flush is not part of the read harness")

private def Fake.close (_ : Fake) : Task.EAsync IO.Error Unit :=
  throw (IO.userError "bufReaderTest fake: close is not part of the read harness")

/-- The fake's scripted cancelable read. A resolved stop wins with outer `none` before the scripted chunk is
consumed; otherwise the script delivers its next chunk, reports EOF when depleted, or fails with its message. -/
private def Fake.recv? (hooks : Runtime.Hooks) (clock : Runtime.Clock) (f : Fake)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync IO.Error (Option (Option ByteArray)) := do
  let hooksMarker ← ioAct hooks.since.get
  let clockNow ← ioAct clock.now
  let cancelled ← ioAct (Task.Cancel.isSet stop.token)
  let resolved ← ioAct (Task.Join.value? stop.cell)
  let stopResolved := cancelled || resolved.isSome
  let obs : RecvObs :=
    { hooksMarker, clockNow, stopId := Task.Cancel.id stop.token, stopResolved
      deadline := deadlineText deadline }
  let s ← ioAct f.state.get
  let log := s.recvLog ++ [obs]
  if stopResolved then
    ioAct (f.state.set { s with recvCalls := s.recvCalls + 1, recvLog := log })
    return none
  else
    match s.recvScript with
    | [] =>
        ioAct (f.state.set { s with recvCalls := s.recvCalls + 1, recvLog := log })
        return some none
    | step :: rest => do
        ioAct (f.state.set { s with
          recvCalls := s.recvCalls + 1
          recvLog := log
          recvScript := rest })
        match step with
        | .data bytes => return some (some bytes)
        | .dataThenStop bytes => do
            let push ← Task.EAsync.ofAsync Task.Async.push
            ioAct (Task.Join.resolveFirst stop.cell push ())
            return some (some bytes)
        | .eof => return some none
        | .error message => throw (IO.userError message)

private def fakeStream : ConnectedStream IO.Error Fake where
  read := Fake.read
  write := Fake.write
  flush := Fake.flush
  close := Fake.close

private def fieldStream : ConnectedStream IO.Error Fake where
  read := Fake.read
  write := Fake.write
  flush := Fake.flush
  close := Fake.close
  recv? := some Fake.recv?

/-- Put bytes back ahead of the fake carrier's own suffix cell, preserving stream order. -/
private def Fake.prependSuffix (f : Fake) (bytes : ByteArray) : Task.EAsync IO.Error Unit := do
  if !bytes.isEmpty then
    let s ← ioAct f.state.get
    ioAct (f.state.set { s with suffix := bytes ++ s.suffix })

/-- The fake's delimiter scan over its own suffix cell and scripted chunks: drain the suffix first in bounded
windows, fall back to the next scripted chunk when the suffix is empty, retain over-delivered bytes after a
hit ahead of the suffix, and restore all scanned bytes ahead of it on a cap. -/
private partial def Fake.scanUntil (f : Fake) (delim : ByteArray) (maxLen : Nat)
    (acc : ByteArray) : Task.EAsync IO.Error (Option (Option RecvUntilResult)) := do
  let room := maxLen - acc.size
  if room == 0 then
    Fake.prependSuffix f acc
    return some (some .capped)
  else do
    let next ← ioAct do
      let s ← f.state.get
      if !s.suffix.isEmpty then
        let n := min room s.suffix.size
        let chunk := s.suffix.extract 0 n
        let rest := s.suffix.extract n s.suffix.size
        f.state.set { s with suffix := rest }
        pure (some chunk)
      else
        match s.pending with
        | [] => pure none
        | chunk :: rest =>
            f.state.set { s with pending := rest, untilDeliveries := s.untilDeliveries + 1 }
            pure (some chunk)
    match next with
    | none =>
        if acc.isEmpty then return some none
        else return some (some (.eof acc))
    | some chunk =>
        if chunk.isEmpty then
          if acc.isEmpty then return some none
          else return some (some (.eof acc))
        else do
          let n := min room chunk.size
          let consumed := chunk.extract 0 n
          let leftover := chunk.extract n chunk.size
          let combined := acc ++ consumed
          let start := acc.size - (delim.size - 1)
          match findDelimiter delim combined start with
          | some e =>
              Fake.prependSuffix f (combined.extract e combined.size ++ leftover)
              return some (some (.found (combined.extract 0 e)))
          | none =>
              if combined.size >= maxLen then
                Fake.prependSuffix f (combined ++ leftover)
                return some (some .capped)
              else
                Fake.prependSuffix f leftover
                Fake.scanUntil f delim maxLen combined

/-- The fake's optional delimiter-delimited field: records the hooks, clock, stop and deadline of each call,
honors a resolved stop with outer `none`, and otherwise scans its scripted chunks and own suffix cell. -/
private def Fake.recvUntil? (hooks : Runtime.Hooks) (clock : Runtime.Clock) (f : Fake)
    (delim : ByteArray) (maxLen : UInt64) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync IO.Error (Option (Option RecvUntilResult)) := do
  let hooksMarker ← ioAct hooks.since.get
  let clockNow ← ioAct clock.now
  let cancelled ← ioAct (Task.Cancel.isSet stop.token)
  let resolved ← ioAct (Task.Join.value? stop.cell)
  let stopResolved := cancelled || resolved.isSome
  let obs : RecvObs :=
    { hooksMarker, clockNow, stopId := Task.Cancel.id stop.token, stopResolved
      deadline := deadlineText deadline }
  let s ← ioAct f.state.get
  ioAct (f.state.set { s with
    untilCalls := s.untilCalls + 1
    untilLog := s.untilLog ++ [obs] })
  if stopResolved then
    return none
  else if delim.size == 0 then
    return some (some (.found ByteArray.empty))
  else if maxLen == 0 then
    return some (some .capped)
  else
    Fake.scanUntil f delim maxLen.toNat ByteArray.empty

private def fieldUntilStream : ConnectedStream IO.Error Fake where
  read := Fake.read
  write := Fake.write
  flush := Fake.flush
  close := Fake.close
  recvUntil? := some Fake.recvUntil?

/-- The stub connected-stream dictionary whose optional `recvUntil?` field is `none`; its plain `read` still
serves the scripted chunks. -/
private def noneUntilStream : ConnectedStream IO.Error Fake where
  read := Fake.read
  write := Fake.write
  flush := Fake.flush
  close := Fake.close
  recvUntil? := none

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

private def outcomeName : Option (Option ByteArray) → String
  | none => "stop"
  | some none => "eof"
  | some (some _) => "data"

private def outcomeText : Option (Option ByteArray) → String
  | none => "stop"
  | some none => "eof"
  | some (some bytes) => String.fromUTF8! bytes

private def outcomeSize : Option (Option ByteArray) → Nat
  | some (some bytes) => bytes.size
  | _ => 0

private def outcomeEof : Option (Option ByteArray) → String
  | some none => "yes"
  | _ => "no"

private def untilOutcomeName : RecvUntilResult → String
  | .found _ => "found"
  | .capped => "capped"
  | .eof _ => "eof"

private def untilOutcomeText : RecvUntilResult → String
  | .found bytes => String.fromUTF8! bytes
  | .eof bytes => String.fromUTF8! bytes
  | .capped => "capped"

private def untilOutcomeSize : RecvUntilResult → Nat
  | .found bytes => bytes.size
  | .eof bytes => bytes.size
  | .capped => 0

/-- Render one byte with control bytes escaped, so a record carrying a line's bytes stays on one line. -/
private def escapeByte (b : UInt8) : String :=
  if b == 0x0A then "\\n"
  else if b == 0x0D then "\\r"
  else if b == 0x5C then "\\\\"
  else if b >= 0x20 && b < 0x7F then s!"{Char.ofNat b.toNat}"
  else s!"\\x{b.toNat}"

private def escapeBytes (bytes : ByteArray) : String :=
  bytes.data.foldl (fun acc b => acc ++ escapeByte b) ""

private def untilOutcomeEscaped : RecvUntilResult → String
  | .found bytes => escapeBytes bytes
  | .eof bytes => escapeBytes bytes
  | .capped => "capped"

private def renderEscaped : Option ByteArray → String
  | none => "eof"
  | some bytes => escapeBytes bytes

private def untilResultName : Option (Option RecvUntilResult) → String
  | none => "stop"
  | some none => "eof"
  | some (some r) => untilOutcomeName r

private def untilResultText : Option (Option RecvUntilResult) → String
  | some (some r) => untilOutcomeText r
  | _ => ""

private def untilResultSize : Option (Option RecvUntilResult) → Nat
  | some (some r) => untilOutcomeSize r
  | _ => 0

private def readFields (log : List ByteArray) : String :=
  let rec go (i : Nat) (xs : List ByteArray) (acc : String) : String :=
    match xs with
    | [] => acc
    | b :: rest => go (i + 1) rest (acc ++ s!"|delivery{i}={String.fromUTF8! b}")
  go 1 log "" 

/-- A clock whose reading is a fixed marker, so a recorded reading binds the clock value that was handed to the
field without consulting any live clock. -/
private def markerClock (marker : Nat) : Runtime.Clock :=
  { now := pure marker
  , sleep := fun _ => Task.Async.ofIO (pure ())
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => pure (pure ())
  , swept := false }

private def obsFields (log : List RecvObs) : String :=
  let rec go (i : Nat) (xs : List RecvObs) (acc : String) : String :=
    match xs with
    | [] => acc
    | o :: rest =>
        go (i + 1) rest (acc ++
          s!"|call{i}Hooks={o.hooksMarker}|call{i}Clock={o.clockNow}|call{i}Stop={o.stopId}|call{i}StopResolved={yesNo o.stopResolved}|call{i}Deadline={o.deadline}")
  go 1 log "" 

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

private def runWithFieldFake (pending : List ByteArray) (readCap : Nat) (script : List RecvStep)
    (body : IO.Ref FakeState → BufReader IO.Error Fake → Task.EAsync IO.Error Unit) : IO UInt32 := do
  let state ← IO.mkRef { pending := pending, readCap := readCap, recvScript := script }
  let fake : Fake := ⟨state⟩
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync IO.Error Unit := do
    let reader ← liftM (BufReader.create fieldStream fake)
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

private def freshStop : Task.EAsync IO.Error (Task.Join Unit × Task.Cancel × Task.Task Unit × Nat) := do
  let cell ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let token ← ioAct Task.Cancel.new
  return (cell, token, (⟨cell, token⟩ : Task.Task Unit), Task.Cancel.id token)

private def markHooks (marker : Nat) : Task.EAsync IO.Error Runtime.Hooks := do
  let hooks ← ioAct Runtime.Hooks.new
  ioAct (hooks.since.set marker)
  return hooks

private def runFieldRead : IO UInt32 :=
  runWithFieldFake ["abcdefgh".toUTF8] 4096 [.data "abc".toUTF8, .data "defgh".toUTF8]
    fun state reader => do
      let hooks ← markHooks 4242
      let clock := markerClock 4241
      let (_, _, stop, stopId) ← freshStop
      let d1 := Std.Time.Millisecond.Offset.ofNat 1000
      let d2 := Std.Time.Millisecond.Offset.ofNat 2000
      let first ← reader.read? hooks clock stop (some d1) 4
      let s1 ← ioAct state.get
      let second ← reader.read? hooks clock stop (some d2) 4
      let s2 ← ioAct state.get
      ioAct (IO.println s!"bufReaderTest|field-read|source=abcdefgh|request1=4|firstOutcome={outcomeName first}|firstRead={outcomeText first}|firstReadSize={outcomeSize first}|firstEof={outcomeEof first}|underlyingAfterFirst={s1.recvCalls}|request2=4|secondOutcome={outcomeName second}|secondRead={outcomeText second}|secondReadSize={outcomeSize second}|secondEof={outcomeEof second}|underlyingAfterSecond={s2.recvCalls}|stopId={stopId}|hooksMarker=4242|clockNow=4241|deadline1=1000|deadline2=2000{obsFields s2.recvLog}")

private def runFieldEof : IO UInt32 :=
  runWithFieldFake [] 4096 [.data "abc".toUTF8, .eof]
    fun state reader => do
      let hooks ← markHooks 4242
      let clock := markerClock 4241
      let (_, _, stop, stopId) ← freshStop
      let d := Std.Time.Millisecond.Offset.ofNat 1000
      let first ← reader.read? hooks clock stop (some d) 6
      let s1 ← ioAct state.get
      let second ← reader.read? hooks clock stop (some d) 4
      let s2 ← ioAct state.get
      ioAct (IO.println s!"bufReaderTest|field-eof|source=abc|request1=6|firstOutcome={outcomeName first}|firstRead={outcomeText first}|firstReadSize={outcomeSize first}|firstEof={outcomeEof first}|underlyingAfterFirst={s1.recvCalls}|request2=4|secondOutcome={outcomeName second}|secondRead={outcomeText second}|secondReadSize={outcomeSize second}|secondEof={outcomeEof second}|underlyingAfterSecond={s2.recvCalls}|stopId={stopId}|hooksMarker=4242|clockNow=4241|deadline=1000{obsFields s2.recvLog}")

private def runFieldZero : IO UInt32 :=
  runWithFieldFake [] 4096
      [.data ByteArray.empty, .data "ab".toUTF8, .data ByteArray.empty, .eof]
    fun state reader => do
      let hooks ← markHooks 4242
      let clock := markerClock 4241
      let (_, _, stop, stopId) ← freshStop
      let d := Std.Time.Millisecond.Offset.ofNat 1000
      let first ← reader.read? hooks clock stop (some d) 4
      let s1 ← ioAct state.get
      let second ← reader.read? hooks clock stop (some d) 4
      let s2 ← ioAct state.get
      let third ← reader.read? hooks clock stop (some d) 4
      let s3 ← ioAct state.get
      ioAct (IO.println s!"bufReaderTest|field-zero|request1=4|firstOutcome={outcomeName first}|firstRead={outcomeText first}|firstReadSize={outcomeSize first}|firstEof={outcomeEof first}|underlyingAfterFirst={s1.recvCalls}|request2=4|secondOutcome={outcomeName second}|secondRead={outcomeText second}|secondReadSize={outcomeSize second}|secondEof={outcomeEof second}|underlyingAfterSecond={s2.recvCalls}|request3=4|thirdOutcome={outcomeName third}|thirdRead={outcomeText third}|thirdReadSize={outcomeSize third}|thirdEof={outcomeEof third}|underlyingAfterThird={s3.recvCalls}|stopId={stopId}|hooksMarker=4242|clockNow=4241|deadline=1000{obsFields s3.recvLog}")

private def runFieldStop : IO UInt32 :=
  runWithFieldFake [] 4096 [.data "abcdef".toUTF8]
    fun state reader => do
      let hooks ← markHooks 4242
      let clock := markerClock 4241
      let (cell, _, stop, stopId) ← freshStop
      let d1 := Std.Time.Millisecond.Offset.ofNat 1000
      let d2 := Std.Time.Millisecond.Offset.ofNat 2000
      let first ← reader.read? hooks clock stop (some d1) 4
      let s1 ← ioAct state.get
      let push ← Task.EAsync.ofAsync Task.Async.push
      ioAct (Task.Join.resolveFirst cell push ())
      let second ← reader.read? hooks clock stop (some d2) 4
      let s2 ← ioAct state.get
      let third ← reader.read? hooks clock stop none 2
      let s3 ← ioAct state.get
      ioAct (IO.println s!"bufReaderTest|field-stop|source=abcdef|request1=4|firstOutcome={outcomeName first}|firstRead={outcomeText first}|firstReadSize={outcomeSize first}|firstEof={outcomeEof first}|underlyingAfterFirst={s1.recvCalls}|request2=4|secondOutcome={outcomeName second}|secondRead={outcomeText second}|secondReadSize={outcomeSize second}|secondEof={outcomeEof second}|underlyingAfterSecond={s2.recvCalls}|request3=2|thirdOutcome={outcomeName third}|thirdRead={outcomeText third}|thirdReadSize={outcomeSize third}|thirdEof={outcomeEof third}|underlyingAfterThird={s3.recvCalls}|stopId={stopId}|hooksMarker=4242|clockNow=4241|deadline1=1000|deadline2=2000{obsFields s3.recvLog}")

private def runFieldDeadline : IO UInt32 :=
  runWithFieldFake [] 4096 [.data "abcdef".toUTF8, .error "bufReaderTest fake: deadline expired"]
    fun state reader => do
      let hooks ← markHooks 4242
      let clock := markerClock 4241
      let (_, _, stop, stopId) ← freshStop
      let d1 := Std.Time.Millisecond.Offset.ofNat 1000
      let d2 := Std.Time.Millisecond.Offset.ofNat 2000
      let first ← reader.read? hooks clock stop (some d1) 4
      let s1 ← ioAct state.get
      let second ← try
          let r ← reader.read? hooks clock stop (some d2) 4
          pure (Except.ok r : Except String (Option (Option ByteArray)))
        catch e =>
          pure (Except.error (toString e) : Except String (Option (Option ByteArray)))
      let s2 ← ioAct state.get
      let (secondOutcome, secondRead, secondSize, secondEofFlag, secondDetail) ←
        match second with
        | .ok r => pure (outcomeName r, outcomeText r, toString (outcomeSize r), outcomeEof r, "none")
        | .error msg => pure ("error", "error", "0", "no", msg)
      let third ← reader.read? hooks clock stop none 2
      let s3 ← ioAct state.get
      ioAct (IO.println s!"bufReaderTest|field-deadline|source=abcdef|request1=4|firstOutcome={outcomeName first}|firstRead={outcomeText first}|firstReadSize={outcomeSize first}|firstEof={outcomeEof first}|underlyingAfterFirst={s1.recvCalls}|request2=4|secondOutcome={secondOutcome}|secondRead={secondRead}|secondReadSize={secondSize}|secondEof={secondEofFlag}|secondDetail={secondDetail}|underlyingAfterSecond={s2.recvCalls}|request3=2|thirdOutcome={outcomeName third}|thirdRead={outcomeText third}|thirdReadSize={outcomeSize third}|thirdEof={outcomeEof third}|underlyingAfterThird={s3.recvCalls}|stopId={stopId}|hooksMarker=4242|clockNow=4241|deadline1=1000|deadline2=2000{obsFields s3.recvLog}")

private def runUntilStraddle : IO UInt32 :=
  runWithFake ["abcde".toUTF8] 2 fun state reader => do
    let result ← reader.recvUntil "cde".toUTF8 10
    let s ← ioAct state.get
    ioAct (IO.println s!"bufReaderTest|until-straddle|source=abcde|delimiter=cde|maxLen=10|outcome={untilOutcomeName result}|read={untilOutcomeText result}|readSize={untilOutcomeSize result}|underlyingReads={s.reads}|underlyingShort={yesNo s.sawShort}{readFields s.readLog}")

private def runUntilCap : IO UInt32 :=
  runWithFake ["abcde".toUTF8] 4096 fun state reader => do
    let first ← reader.recvUntil "de".toUTF8 3
    let s1 ← ioAct state.get
    let second ← reader.recvUntil "de".toUTF8 10
    let s2 ← ioAct state.get
    ioAct (IO.println s!"bufReaderTest|until-cap|source=abcde|delimiter=de|maxLen1=3|firstOutcome={untilOutcomeName first}|underlyingAfterFirst={s1.reads}|maxLen2=10|secondOutcome={untilOutcomeName second}|secondRead={untilOutcomeText second}|secondReadSize={untilOutcomeSize second}|underlyingAfterSecond={s2.reads}")

private def runUntilSuffix : IO UInt32 :=
  runWithFake ["abcXdef".toUTF8] 4096 fun state reader => do
    let first ← reader.recvUntil "X".toUTF8 10
    let s1 ← ioAct state.get
    let next ← reader.read 3
    let s2 ← ioAct state.get
    ioAct (IO.println s!"bufReaderTest|until-suffix|source=abcXdef|delimiter=X|maxLen=10|outcome={untilOutcomeName first}|read={untilOutcomeText first}|readSize={untilOutcomeSize first}|underlyingAfterFirst={s1.reads}|nextRequest=3|nextRead={render next}|nextReadSize={readSize next}|nextEof={eofFlag next}|nextUnderlying={s2.reads - s1.reads}|underlyingAfterNext={s2.reads}")

private def runUntilStop : IO UInt32 :=
  runWithFieldFake ["cdef".toUTF8] 4096 [.dataThenStop "ab".toUTF8]
    fun state reader => do
      let hooks ← markHooks 4242
      let clock := markerClock 4241
      let (_, _, stop, stopId) ← freshStop
      let d := Std.Time.Millisecond.Offset.ofNat 1000
      let first ← reader.recvUntil? hooks clock stop (some d) "de".toUTF8 10
      let s1 ← ioAct state.get
      let second ← reader.recvUntil "de".toUTF8 10
      let s2 ← ioAct state.get
      ioAct (IO.println s!"bufReaderTest|until-stop|source=abcdef|delimiter=de|maxLen=10|stopId={stopId}|hooksMarker=4242|clockNow=4241|deadline=1000|firstOutcome={untilResultName first}|firstFieldCalls={s1.recvCalls}|firstPlainReads={s1.reads}|secondOutcome={untilOutcomeName second}|secondRead={untilOutcomeText second}|secondReadSize={untilOutcomeSize second}|secondFieldCalls={s2.recvCalls}|secondPlainReads={s2.reads}|underlyingReads={s2.reads}{obsFields s2.recvLog}")

private def runReadlineStrip : IO UInt32 :=
  runWithFake ["alpha\r\nXYZbe\rta\nlast\r".toUTF8] 4096 fun state reader => do
    let line1 ← reader.readLine 32
    let s1 ← ioAct state.get
    let nextRead ← reader.read 3
    let s2 ← ioAct state.get
    let line2 ← reader.readLine 32
    let s3 ← ioAct state.get
    let line3 ← reader.readLine 32
    let s4 ← ioAct state.get
    ioAct (IO.println s!"bufReaderTest|readline-strip|source={escapeBytes "alpha\r\nXYZbe\rta\nlast\r".toUTF8}|maxLen=32|line1Outcome={untilOutcomeName line1}|line1Read={untilOutcomeEscaped line1}|line1ReadSize={untilOutcomeSize line1}|line1Underlying={s1.reads}|nextRequest=3|nextRead={renderEscaped nextRead}|nextReadSize={readSize nextRead}|nextEof={eofFlag nextRead}|nextUnderlying={s2.reads - s1.reads}|line2Outcome={untilOutcomeName line2}|line2Read={untilOutcomeEscaped line2}|line2ReadSize={untilOutcomeSize line2}|line2Underlying={s3.reads - s2.reads}|line3Outcome={untilOutcomeName line3}|line3Read={untilOutcomeEscaped line3}|line3ReadSize={untilOutcomeSize line3}|line3Underlying={s4.reads - s3.reads}|underlyingReads={s4.reads}")

private def runFieldUntil : IO UInt32 := do
  let state ← IO.mkRef ({ pending :=
      ["abcXdef".toUTF8, "ghij".toUTF8, "klmn".toUTF8], readCap := 4096 } : FakeState)
  let fake : Fake := ⟨state⟩
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync IO.Error Unit := do
    let stream : ConnectedStream IO.Error Fake := fieldUntilStream
    let hooks ← markHooks 4242
    let clock := markerClock 4241
    let (_, _, stop, stopId) ← freshStop
    let d1 := Std.Time.Millisecond.Offset.ofNat 1000
    let d2 := Std.Time.Millisecond.Offset.ofNat 2000
    let d3 := Std.Time.Millisecond.Offset.ofNat 3000
    let d4 := Std.Time.Millisecond.Offset.ofNat 4000
    match stream.recvUntil? with
    | none => throw (.userError "bufReaderTest field-until: the fake offers no recvUntil? field")
    | some field => do
        let first ← field hooks clock fake "X".toUTF8 10 stop (some d1)
        let s1 ← ioAct state.get
        let second ← field hooks clock fake "f".toUTF8 10 stop (some d2)
        let s2 ← ioAct state.get
        let third ← field hooks clock fake "Z".toUTF8 3 stop (some d3)
        let s3 ← ioAct state.get
        let fourth ← field hooks clock fake "Z".toUTF8 20 stop (some d4)
        let s4 ← ioAct state.get
        ioAct (IO.println s!"bufReaderTest|field-until|recvUntilField=some|delimiter1=X|maxLen1=10|firstOutcome={untilResultName first}|firstRead={untilResultText first}|firstReadSize={untilResultSize first}|firstSuffix={String.fromUTF8! s1.suffix}|firstSuffixSize={s1.suffix.size}|firstChunkDeliveries={s1.untilDeliveries}|delimiter2=f|maxLen2=10|secondOutcome={untilResultName second}|secondRead={untilResultText second}|secondReadSize={untilResultSize second}|secondSuffixSize={s2.suffix.size}|secondChunkDeliveries={s2.untilDeliveries - s1.untilDeliveries}|delimiter3=Z|maxLen3=3|thirdOutcome={untilResultName third}|thirdReadSize={untilResultSize third}|thirdSuffix={String.fromUTF8! s3.suffix}|thirdSuffixSize={s3.suffix.size}|thirdChunkDeliveries={s3.untilDeliveries - s2.untilDeliveries}|delimiter4=Z|maxLen4=20|fourthOutcome={untilResultName fourth}|fourthRead={untilResultText fourth}|fourthReadSize={untilResultSize fourth}|fourthSuffixSize={s4.suffix.size}|fourthChunkDeliveries={s4.untilDeliveries - s3.untilDeliveries}|stopId={stopId}|hooksMarker=4242|clockNow=4241|deadline1=1000|deadline2=2000|deadline3=3000|deadline4=4000|fieldCalls={s4.untilCalls}{obsFields s4.untilLog}")
  let outcome : Except IO.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err => IO.eprintln s!"bufReaderTest|error={err}"; return 1

private def runFieldNone : IO UInt32 := do
  let state ← IO.mkRef ({ pending := ["abcdef".toUTF8], readCap := 4096 } : FakeState)
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync IO.Error Unit := do
    let stream : ConnectedStream IO.Error Fake := noneUntilStream
    let hooks ← markHooks 4242
    let clock := markerClock 4241
    let (_, _, _, stopId) ← freshStop
    match stream.recvUntil? with
    | none => do
        let hooksMarker ← ioAct hooks.since.get
        let clockNow ← ioAct clock.now
        let s ← ioAct state.get
        ioAct (IO.println s!"bufReaderTest|field-none|source=abcdef|delimiter=de|maxLen=10|recvUntilField=none|fieldRoute=refused|stopId={stopId}|hooksMarker={hooksMarker}|clockNow={clockNow}|deadline=1000|underlyingReads={s.reads}|fieldCalls={s.untilCalls}|chunkDeliveries={s.untilDeliveries}")
    | some _ =>
        throw (.userError "bufReaderTest field-none: the stub dictionary unexpectedly offers recvUntil?")
  let outcome : Except IO.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err => IO.eprintln s!"bufReaderTest|error={err}"; return 1

private def runFallback : IO UInt32 :=
  runWithFake ["abcdefgh".toUTF8] 3 fun state reader => do
    let hooks ← markHooks 4242
    let clock := markerClock 4241
    let (cell, _, stop, stopId) ← freshStop
    let push ← Task.EAsync.ofAsync Task.Async.push
    ioAct (Task.Join.resolveFirst cell push ())
    let d := Std.Time.Millisecond.Offset.ofNat 1000
    let first ← reader.read? hooks clock stop (some d) 10
    let s1 ← ioAct state.get
    let second ← reader.read? hooks clock stop (some d) 4
    let s2 ← ioAct state.get
    ioAct (IO.println s!"bufReaderTest|fallback|source=abcdefgh|recvField=none|stopId={stopId}|stopResolved=yes|hooksMarker=4242|clockNow=4241|deadline=1000|request1=10|firstOutcome={outcomeName first}|firstRead={outcomeText first}|firstReadSize={outcomeSize first}|firstEof={outcomeEof first}|underlyingAfterFirst={s1.reads}|fieldAfterFirst={s1.recvCalls}|request2=4|secondOutcome={outcomeName second}|secondRead={outcomeText second}|secondReadSize={outcomeSize second}|secondEof={outcomeEof second}|underlyingAfterSecond={s2.reads}|fieldAfterSecond={s2.recvCalls}")

/-! ## The pipe consumer -/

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
                "bufReaderTest pipe: the dedicated carrier loop was not registered for its virtual clock")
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

private def runPipeMode
    (program : LeanIn.Runtime.Io.CarrierLoop → Runtime.HarnessClock → Runtime.Clock →
      Task.EAsync IO.Error Unit) : IO UInt32 := do
  let loop ← startPipeLoop
  loop.ready.wait
  match ← loop.lp.get with
  | none => do
      let stopFailure ← stopPipeLoop loop
      IO.eprintln s!"bufReaderTest|pipe|error=the carrier loop did not publish (teardown={stopFailure})"
      return 1
  | some lp => do
      let e ← Sched.Executor.new LeanIn.Task.Item 256 1
      let hc ← Runtime.HarnessClock.new
      let clock := Runtime.HarnessClock.clock hc
      let outcome : Except IO.Error Unit ← Runtime.runVirtual hc e (program lp hc clock)
      Runtime.Io.stop
      let stopFailure ← stopPipeLoop loop
      match stopFailure, outcome with
      | some err, _ =>
          IO.eprintln s!"bufReaderTest|pipe|error=loop teardown: {err}"
          return 1
      | none, .error err =>
          IO.eprintln s!"bufReaderTest|pipe|error={err}"
          return 1
      | none, .ok () => return 0

private def pipeAssembleProgram (lp : LeanIn.Runtime.Io.CarrierLoop)
    (_hc : Runtime.HarnessClock) (clock : Runtime.Clock) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream IO.Error LeanIn.Runtime.Conn := LeanIn.Net.Pipe.connectedStream
  let hooks ← markHooks 4242
  let (_, _, stop, _) ← freshStop
  let (left, right) ← ioAct LeanIn.Net.Pipe.pair
  let peer ← LeanIn.Net.Pipe.End.adopt left lp
  let client ← LeanIn.Net.Pipe.End.adopt right lp
  let reader ← liftM (BufReader.create stream client)
  let w1 ← stream.write peer "abc".toUTF8
  unless w1 == 3 do
    throw (.userError s!"bufReaderTest pipe-assemble: first peer write accepted {w1}")
  let writer : Task.EAsync IO.Error Unit := do
    let _ ← Task.EAsync.ofAsync (Runtime.Time.sleep clock (Std.Time.Millisecond.Offset.ofNat 500))
    let w2 ← stream.write peer "def".toUTF8
    unless w2 == 3 do
      throw (.userError s!"bufReaderTest pipe-assemble: second peer write accepted {w2}")
  let h ← Task.EAsync.ofAsync (Task.Async.spawn writer)
  let result ← reader.read? hooks clock stop none 6
  let writerResult ← Task.EAsync.ofAsync (Task.Async.await h)
  match writerResult with
  | .ok () => pure ()
  | .error err => throw err
  let _ ← stream.close peer
  let _ ← stream.close client
  ioAct (IO.println s!"bufReaderTest|pipe-assemble|source=abcdef|request=6|outcome={outcomeName result}|read={outcomeText result}|readSize={outcomeSize result}|eof={outcomeEof result}|deadline=none|secondWriteDelay=500")

private def pipeStopProgram (lp : LeanIn.Runtime.Io.CarrierLoop)
    (hc : Runtime.HarnessClock) (clock : Runtime.Clock) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream IO.Error LeanIn.Runtime.Conn := LeanIn.Net.Pipe.connectedStream
  let hooks ← markHooks 4242
  let (cell, _, stop, stopId) ← freshStop
  let (left, right) ← ioAct LeanIn.Net.Pipe.pair
  let peer ← LeanIn.Net.Pipe.End.adopt left lp
  let client ← LeanIn.Net.Pipe.End.adopt right lp
  let reader ← liftM (BufReader.create stream client)
  let w ← stream.write peer "abcdef".toUTF8
  unless w == 6 do
    throw (.userError s!"bufReaderTest pipe-stop: peer write accepted {w}")
  let first ← reader.read? hooks clock stop none 4
  let push ← Task.EAsync.ofAsync Task.Async.push
  ioAct (Task.Join.resolveFirst cell push ())
  let deadline := Std.Time.Millisecond.Offset.ofNat 1000
  let second ← reader.read? hooks clock stop (some deadline) 4
  let advanced ← ioAct (Runtime.HarnessClock.advance hc)
  let third ← reader.read? hooks clock stop none 2
  let _ ← stream.close peer
  let _ ← stream.close client
  ioAct (IO.println s!"bufReaderTest|pipe-stop|source=abcdef|stopId={stopId}|firstRequest=4|firstOutcome={outcomeName first}|firstRead={outcomeText first}|firstReadSize={outcomeSize first}|firstEof={outcomeEof first}|secondRequest=4|secondOutcome={outcomeName second}|secondRead={outcomeText second}|secondReadSize={outcomeSize second}|secondEof={outcomeEof second}|deadline2=1000|advance={yesNo advanced}|thirdRequest=2|thirdOutcome={outcomeName third}|thirdRead={outcomeText third}|thirdReadSize={outcomeSize third}|thirdEof={outcomeEof third}")

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["short-read"] => runShortRead
  | ["retain"] => runRetain
  | ["eof"] => runEof
  | ["field-read"] => runFieldRead
  | ["field-eof"] => runFieldEof
  | ["field-zero"] => runFieldZero
  | ["field-stop"] => runFieldStop
  | ["field-deadline"] => runFieldDeadline
  | ["fallback"] => runFallback
  | ["until-straddle"] => runUntilStraddle
  | ["until-cap"] => runUntilCap
  | ["until-suffix"] => runUntilSuffix
  | ["until-stop"] => runUntilStop
  | ["readline-strip"] => runReadlineStrip
  | ["field-until"] => runFieldUntil
  | ["field-none"] => runFieldNone
  | ["pipe-assemble"] => runPipeMode pipeAssembleProgram
  | ["pipe-stop"] => runPipeMode pipeStopProgram
  | _ =>
      IO.eprintln "usage: bufReaderTest (short-read | retain | eof | field-read | field-eof | field-zero | field-stop | field-deadline | fallback | until-straddle | until-cap | until-suffix | until-stop | readline-strip | field-until | field-none | pipe-assemble | pipe-stop)"
      return 2

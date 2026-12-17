module

public import Std

import LeanIn
import LeanIn.Net.SelfStdio

public section
/-!
# Driver modes for the self-stdio line protocol

`selfStdioLineTest <mode>` exercises the public `LeanIn.Net.SelfStdio` surface:
`sendWhole`, `sendLine`, `isShortWrite`/`shortWriteMessage` and `stdinReader` over the real adopted standard
streams and over scripted `ConnectedStream` stubs. Each mode prints its `record:selfstdioline|case=<id>|...`
line on stdout with `|`-separated named fields. Exit 0 means the mode's assertions held, exit 1 means a scenario
assertion failed, and exit 2 means a setup premise (usage or an unreadable input) could not be established.

The modes are:

* `SL1` — a short accept through a scripted stub is the typed short-write refusal with no flush, and a full
  accept through the same stub path flushes and reports the accepted count. Two records, distinguished by
  `leg=short|full`; the refused stub voice is printed to stderr.
* `SL2` — a full-accept scripted stub records `write-start`, `write-end:<accepted>` and `flush` in order,
  pinning that the flush follows the completed write.
* `SL3` — the parent adopts `selfStdout` and sends the four scripted payload legs through `sendLine`; its stdout
  is piped into `SL3-read`, which adopts `SelfStdio.stdinReader` and reads the lines with `readLine`, retrying
  the capped oversize leg at a larger `maxLen`.
* `SL4 plain` — one process with two sequential plain `Runtime.run e` calls: the first adopts `selfStdout` and
  writes `P1\n`; the second re-returns the stored connection and fails with
  `Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop` (`variant=plain`).
* `SL4 carrier` — one process with `Runtime.withCarrierLoop` and two sequential `Runtime.runOn lp e` calls over
  the adopted connection: both writes succeed (`variant=carrier`). Each invocation is a fresh process because the
  adoption singleton cell is process-global per end.
* `SL5` — the demo-grade REPL body over real fd 0 and fd 1: found lines are echoed through `sendLine`, a capped
  oversize line gets its too-long diagnostic and ends the loop.
-/

open LeanIn
open LeanIn.Net

namespace LeanIn.Exe.SelfStdioLineDriver

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def sayStderr (line : String) : IO Unit := do
  IO.eprintln line
  (← IO.getStderr).flush

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def errorMessage : IO.Error → String
  | .userError m => m
  | other => toString other

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def escapeByte (b : UInt8) : String :=
  if b == 0x0A then "\\n"
  else if b == 0x0D then "\\r"
  else if b == 0x5C then "\\\\"
  else if b >= 0x20 && b < 0x7F then s!"{Char.ofNat b.toNat}"
  else s!"\\x{b.toNat}"

/-- Render a line's bytes escaped so a record stays on one line; printable ASCII is unchanged. -/
private def textOf (bytes : ByteArray) : String :=
  bytes.data.foldl (fun acc b => acc ++ escapeByte b) ""

private def opsText (xs : List String) : String := String.intercalate "," xs

private def pushLog (r : IO.Ref (List String)) (v : String) : IO Unit := do
  r.set ((← r.get) ++ [v])

private def outcomeName : RecvUntilResult → String
  | .found _ => "found"
  | .capped => "capped"
  | .eof _ => "eof"

private def isCleanEof : RecvUntilResult → Bool
  | .eof bytes => bytes.isEmpty
  | _ => false

private def outcomeHex : RecvUntilResult → String
  | .found bytes => hexBytes bytes
  | .eof bytes => hexBytes bytes
  | .capped => "00"

/-! ## SL1 — a short accept is a typed refusal with no flush after it -/

private def sl1Stub (ops : IO.Ref (List String)) (accept : Nat)
    (acceptedCell : IO.Ref Nat) (sizeCell : IO.Ref Nat) :
    ConnectedStream IO.Error Unit where
  read := fun _ _ => pure none
  write := fun _ bytes => do
    let _ ← ioAct do
      pushLog ops "write"
      acceptedCell.set accept
      sizeCell.set bytes.size
    pure accept
  flush := fun _ => do
    let _ ← ioAct (pushLog ops "flush")
    pure ()
  close := fun _ => pure ()

private def sl1Leg (e : Sched.Executor LeanIn.Task.Item 256) (accept : Nat) :
    IO (Option IO.Error × Nat × Nat × List String) := do
  let ops ← IO.mkRef ([] : List String)
  let acceptedCell ← IO.mkRef 0
  let sizeCell ← IO.mkRef 0
  let stream : ConnectedStream IO.Error Unit := sl1Stub ops accept acceptedCell sizeCell
  let payload : ByteArray := "0123456789".toUTF8
  let prog : Task.EAsync IO.Error Nat := do
    SelfStdio.sendWhole stream () payload
  let result : Except IO.Error Nat ←
    try Runtime.run e prog
    catch err => pure (.error err)
  let accepted ← acceptedCell.get
  let size ← sizeCell.get
  let opsList ← ops.get
  match result with
  | .ok _ => pure (none, accepted, size, opsList)
  | .error err => pure (some err, accepted, size, opsList)

private def sl1 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let (shortErr, sAccepted, sSize, sOps) ← sl1Leg e 3
  let shortFlag := match shortErr with
    | some err => SelfStdio.isShortWrite err
    | none => false
  say (s!"record:selfstdioline|case=SL1|leg=short|shortWrite={yesNo shortFlag}" ++
    s!"|accepted={sAccepted}|size={sSize}|ops={opsText sOps}")
  match shortErr with
  | some err => sayStderr (errorMessage err)
  | none => pure ()
  let (fullErr, fAccepted, fSize, fOps) ← sl1Leg e 10
  let fullFlag := match fullErr with
    | some err => SelfStdio.isShortWrite err
    | none => false
  say (s!"record:selfstdioline|case=SL1|leg=full|shortWrite={yesNo fullFlag}" ++
    s!"|accepted={fAccepted}|size={fSize}|ops={opsText fOps}")
  let shortOk :=
    match shortErr with
    | some err =>
        SelfStdio.isShortWrite err && sAccepted == 3 && sSize == 10 && sOps == ["write"]
    | none => false
  let fullOk :=
    fullErr.isNone && !fullFlag && fAccepted == 10 && fSize == 10 && fOps == ["write", "flush"]
  if shortOk && fullOk then
    pure 0
  else do
    sayStderr "selfstdioline|case=SL1|assertion_failed"
    pure 1

/-! ## SL2 — a full send flushes strictly after write completion -/

private def sl2Stub (opsCell : IO.Ref (List String)) (logCell : IO.Ref (List String))
    (acceptedCell : IO.Ref Nat) (sizeCell : IO.Ref Nat) :
    ConnectedStream IO.Error Unit where
  read := fun _ _ => pure none
  write := fun _ bytes => do
    let _ ← ioAct (pushLog opsCell "write")
    let _ ← ioAct (pushLog logCell "write-start")
    let n := bytes.size
    let _ ← ioAct do
      acceptedCell.set n
      sizeCell.set bytes.size
    let _ ← ioAct (pushLog logCell s!"write-end:{n}")
    pure n
  flush := fun _ => do
    let _ ← ioAct (pushLog opsCell "flush")
    let _ ← ioAct (pushLog logCell "flush")
    pure ()
  close := fun _ => pure ()

private def sl2 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let opsCell ← IO.mkRef ([] : List String)
  let logCell ← IO.mkRef ([] : List String)
  let acceptedCell ← IO.mkRef 0
  let sizeCell ← IO.mkRef 0
  let stream : ConnectedStream IO.Error Unit := sl2Stub opsCell logCell acceptedCell sizeCell
  let payload : ByteArray := "0123456789".toUTF8
  let prog : Task.EAsync IO.Error Nat := do
    SelfStdio.sendWhole stream () payload
  let result : Except IO.Error Nat ←
    try Runtime.run e prog
    catch err => pure (.error err)
  let opsList ← opsCell.get
  let logList ← logCell.get
  let accepted ← acceptedCell.get
  let size ← sizeCell.get
  say (s!"record:selfstdioline|case=SL2|ops={opsText opsList}|accepted={accepted}" ++
    s!"|size={size}|opLog={opsText logList}")
  match result with
  | .ok n =>
      let ok := opsList == ["write", "flush"] && accepted == size && accepted == 10 &&
        size == 10 && n == 10 &&
        logList == ["write-start", "write-end:10", "flush"]
      if ok then
        pure 0
      else do
        sayStderr "selfstdioline|case=SL2|assertion_failed"
        pure 1
  | .error err =>
      sayStderr (errorMessage err)
      pure 1

/-! ## SL3 — capped line read over the real self-stdio pair -/

private def sl3BigPayload : String :=
  "SL3-BIG-" ++ String.ofList (List.replicate 4992 'x')

private def sl3Parent : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync IO.Error Unit := do
    let conn ← Runtime.selfStdout
    let stream := Pipe.connectedStream
    let _ ← SelfStdio.sendLine stream conn "SL3-ALPHA"
    let _ ← SelfStdio.sendLine stream conn sl3BigPayload
    let _ ← SelfStdio.sendLine stream conn "SL3-CRLF\r"
    let _ ← SelfStdio.sendLine stream conn "SL3-BARE\rCR"
    pure ()
  let result : Except IO.Error Unit ←
    try
      Runtime.withCarrierLoop fun lp => Runtime.runOn lp e prog
    catch err => pure (.error err)
  match result with
  | .ok () => pure 0
  | .error err =>
      sayStderr s!"selfstdioline|case=SL3|parent_error={errorMessage err}"
      pure 1

private structure ReadStats where
  delivered : Nat := 0

/-- The adopted stdin stream with a counter over bytes returned, so consumed line bytes (delivered minus the
retained suffix) are measured rather than assumed. -/
private def countingStream (stats : IO.Ref ReadStats) :
    ConnectedStream IO.Error Runtime.Conn where
  read := fun conn size => do
    let out ← Pipe.connectedStream.read conn size
    let n := match out with
      | some bytes => bytes.size
      | none => 0
    let _ ← ioAct do
      let s ← stats.get
      stats.set { s with delivered := s.delivered + n }
    pure out
  write := Pipe.connectedStream.write
  flush := Pipe.connectedStream.flush
  close := Pipe.connectedStream.close
  recv? := Pipe.connectedStream.recv?

private def consumedTotal (stats : IO.Ref ReadStats)
    (reader : BufReader IO.Error Runtime.Conn) : IO Nat := do
  let s ← stats.get
  let unread ← reader.unread.get
  pure (s.delivered - unread.size)

private def sl3ReaderRecords : Task.EAsync IO.Error (Array String) := do
  let stats ← ioAct (IO.mkRef ({ delivered := 0 } : ReadStats))
  let base ← SelfStdio.stdinReader
  let reader : BufReader IO.Error Runtime.Conn := { base with stream := countingStream stats }
  let mut records : Array String := #[]
  let delimiter := "strip-lf-and-one-cr"
  let beforeA ← ioAct (consumedTotal stats reader)
  let resA ← reader.readLine 4096
  let afterA ← ioAct (consumedTotal stats reader)
  if isCleanEof resA then
    pure records
  else do
    records := records.push
      (s!"record:selfstdioline|case=SL3|leg=alpha|outcome={outcomeName resA}" ++
        s!"|bytes={afterA - beforeA}|hex={outcomeHex resA}|delimiter={delimiter}")
    let beforeO ← ioAct (consumedTotal stats reader)
    let firstO ← reader.readLine 4096
    if isCleanEof firstO then
      pure records
    else do
      let retryO ← match firstO with
        | .capped => reader.readLine 8192
        | other => pure other
      let afterO ← ioAct (consumedTotal stats reader)
      records := records.push
        (s!"record:selfstdioline|case=SL3|leg=oversize|first={outcomeName firstO}" ++
          s!"|retry={outcomeName retryO}|bytes={afterO - beforeO}" ++
          s!"|hex={outcomeHex retryO}|delimiter={delimiter}")
      let beforeC ← ioAct (consumedTotal stats reader)
      let resC ← reader.readLine 4096
      let afterC ← ioAct (consumedTotal stats reader)
      if isCleanEof resC then
        pure records
      else do
        let consumedC := afterC - beforeC
        let strippedC := match resC with
          | .found line => consumedC == line.size + 2
          | _ => false
        records := records.push
          (s!"record:selfstdioline|case=SL3|leg=crlf|outcome={outcomeName resC}" ++
            s!"|stripped={yesNo strippedC}|bytes={consumedC}|hex={outcomeHex resC}" ++
            s!"|delimiter={delimiter}")
        let beforeB ← ioAct (consumedTotal stats reader)
        let resB ← reader.readLine 4096
        let afterB ← ioAct (consumedTotal stats reader)
        if isCleanEof resB then
          pure records
        else do
          let consumedB := afterB - beforeB
          let strippedB := match resB with
            | .found line => consumedB == line.size + 2
            | _ => false
          records := records.push
            (s!"record:selfstdioline|case=SL3|leg=bareCR|outcome={outcomeName resB}" ++
              s!"|stripped={yesNo strippedB}|bytes={consumedB}|hex={outcomeHex resB}" ++
              s!"|delimiter={delimiter}")
          pure records

private def sl3Reader : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let result : Except IO.Error (Array String) ←
    try
      Runtime.withCarrierLoop fun lp => Runtime.runOn lp e sl3ReaderRecords
    catch err => pure (.error err)
  match result with
  | .error err =>
      sayStderr s!"selfstdioline|case=SL3|reader_error={errorMessage err}"
      pure 1
  | .ok records =>
      for rec in records do
        say rec
      pure 0

/-! ## SL4 — plain `Runtime.run` versus a carrier loop across calls -/

private def sl4RunPlain (e : Sched.Executor LeanIn.Task.Item 256) (label : String) :
    IO (Except IO.Error Unit) := do
  let prog : Task.EAsync IO.Error Unit := do
    let conn ← Runtime.selfStdout
    let stream := Pipe.connectedStream
    let _ ← SelfStdio.sendLine stream conn label
    pure ()
  let result : Except IO.Error Unit ←
    try Runtime.run e prog
    catch err => pure (.error err)
  pure result

private def sl4Plain : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let plainFirst ← sl4RunPlain e "P1"
  let plainSecond ← sl4RunPlain e "P2"
  let pf := match plainFirst with
    | .ok () => "ok"
    | .error _ => "refused"
  let ps := match plainSecond with
    | .ok () => "ok"
    | .error _ => "refused"
  let voice := match plainSecond with
    | .error err => errorMessage err
    | .ok () => "none"
  match plainSecond with
  | .error err => sayStderr (errorMessage err)
  | .ok () => pure ()
  say (s!"record:selfstdioline|case=SL4|variant=plain|plainFirst={pf}|plainSecond={ps}" ++
    s!"|plainSecondVoice={voice}")
  let ok := pf == "ok" && ps == "refused" &&
    voice == LeanIn.Runtime.Io.stoppedLoopMessage
  if ok then
    pure 0
  else do
    sayStderr "selfstdioline|case=SL4|assertion_failed"
    pure 1

private def sl4Carrier : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let carrierOutcome : Except IO.Error (Except IO.Error Unit × Except IO.Error Unit) ←
    try
      Runtime.withCarrierLoop fun lp => do
        let p1 : Task.EAsync IO.Error Unit := do
          let conn ← Runtime.selfStdout
          let stream := Pipe.connectedStream
          let _ ← SelfStdio.sendLine stream conn "C1"
          pure ()
        let p2 : Task.EAsync IO.Error Unit := do
          let conn ← Runtime.selfStdout
          let stream := Pipe.connectedStream
          let _ ← SelfStdio.sendLine stream conn "C2"
          pure ()
        let r1 : Except IO.Error Unit ←
          try Runtime.runOn lp e p1
          catch err => pure (.error err)
        let r2 : Except IO.Error Unit ←
          try Runtime.runOn lp e p2
          catch err => pure (.error err)
        pure (.ok (r1, r2))
    catch err => pure (.error err)
  let (carrierFirst, carrierSecond) := match carrierOutcome with
    | .ok (r1, r2) => (r1, r2)
    | .error err => ((.error err : Except IO.Error Unit), (.error err : Except IO.Error Unit))
  let cf := match carrierFirst with
    | .ok () => "ok"
    | .error _ => "refused"
  let cs := match carrierSecond with
    | .ok () => "ok"
    | .error _ => "refused"
  say (s!"record:selfstdioline|case=SL4|variant=carrier|carrierFirst={cf}|carrierSecond={cs}")
  let ok := cf == "ok" && cs == "ok"
  if ok then
    pure 0
  else do
    sayStderr "selfstdioline|case=SL4|assertion_failed"
    pure 1

/-! ## SL5 — the demo-grade REPL body end-to-end -/

private structure ReplStats where
  lines : Nat
  echoed : Nat
  cappedResponses : Nat
  exitReason : String

private def sl5Program : Task.EAsync IO.Error ReplStats := do
  let stream := Pipe.connectedStream
  let out ← Runtime.selfStdout
  let lines ← SelfStdio.stdinReader
  let mut serving := true
  let mut lineCount := 0
  let mut echoedCount := 0
  let mut exitReason := "eof"
  while serving do
    lineCount := lineCount + 1
    match ← lines.readLine 4096 with
    | .found line =>
        SelfStdio.sendLine stream out s!"repl: {textOf line}"
        echoedCount := echoedCount + 1
    | .capped =>
        -- over-cap line: typed read failure; diagnostic, then end (SL5) --
        SelfStdio.sendLine stream out "repl: line too long"
        exitReason := "capped"
        serving := false
    | .eof _ => serving := false
  let cappedResponses := if exitReason == "capped" then 1 else 0
  pure { lines := lineCount, echoed := echoedCount, cappedResponses := cappedResponses,
         exitReason := exitReason }

private def sl5 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let result : Except IO.Error ReplStats ←
    try
      Runtime.withCarrierLoop fun lp => Runtime.runOn lp e sl5Program
    catch err => pure (.error err)
  match result with
  | .error err =>
      sayStderr s!"selfstdioline|case=SL5|error={errorMessage err}"
      pure 1
  | .ok stats =>
      let eofFlag := if stats.exitReason == "eof" then "yes" else "no"
      say (s!"record:selfstdioline|case=SL5|lines={stats.lines}|echoed={stats.echoed}" ++
        s!"|cappedResponses={stats.cappedResponses}|exitReason={stats.exitReason}|eof={eofFlag}")
      let ok := stats.lines == 4 && stats.echoed == 3 && stats.cappedResponses == 1 &&
        stats.exitReason == "capped" && eofFlag == "no"
      if ok then
        pure 0
      else do
        sayStderr "selfstdioline|case=SL5|assertion_failed"
        pure 1

/-- Entry point for the `selfStdioLineTest` executable modes. -/
def run (args : List String) : IO UInt32 := do
  let code ← match args with
    | ["SL1"] => sl1
    | ["SL2"] => sl2
    | ["SL3"] => sl3Parent
    | ["SL3-read"] => sl3Reader
    | ["SL4", "plain"] => sl4Plain
    | ["SL4", "carrier"] => sl4Carrier
    | ["SL5"] => sl5
    | _ =>
        sayStderr "usage: selfStdioLineTest <SL1|SL2|SL3|SL3-read|SL4 plain|SL4 carrier|SL5>"
        pure 2
  try
    Runtime.Io.stop
  catch _ => pure ()
  pure code

end LeanIn.Exe.SelfStdioLineDriver

public def main (args : List String) : IO UInt32 :=
  LeanIn.Exe.SelfStdioLineDriver.run args

end

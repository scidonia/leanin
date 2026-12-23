module

import LeanIn
import LeanIn.FS.File
import LeanInCore.Native.FileCore

/-!
# Filesystem `File` contract driver

A standalone public-API Lean driver compiled and linked by `tests/filesystem-file-contract.sh`. `main`
dispatches `FS1` through `FS8` with a fresh scratch directory owned by the shell fixture, uses only the public
`LeanIn.FS.File` surface (`LeanIn.FS.File.«open»`, `OpenOptions`, `Metadata`, `WriteAllResult`, and the
`File.*` operations), public `LeanIn.Runtime.BlockingPool`/`Hooks`/`Task`/`Sched` facilities, and the public
native errno accessors `LeanInCore.Native.FileCore.errno* 0`, and prints one
`record:filesystemfile|case=FSn|...|done=1` line on stdout. Diagnostics go to stderr. The shell fixture owns
every assertion and the independent read-back.
-/

open LeanIn
open LeanIn.Task
open LeanIn.Runtime

namespace FilesystemFileContract

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def sanitize (text : String) : String :=
  ((((text.replace "|" "/").replace " " "_").replace "\n" "_").replace "\r" "_").replace "\t" "_"

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def errText : LeanIn.FS.FsError → String
  | .os errno _ => s!"os:{errno}"
  | .closed => "closed"
  | .cancelled => "cancelled"
  | .runtime message => s!"runtime:{sanitize message}"

private def errMessage : LeanIn.FS.FsError → String
  | .os _ message => sanitize message
  | .closed => "closed"
  | .cancelled => "cancelled"
  | .runtime message => sanitize message

private def exceptText {α : Type} (render : α → String) : Except LeanIn.FS.FsError α → String
  | .ok v => s!"ok:{render v}"
  | .error e => s!"err:{errText e}"

private def unitShow : Unit → String := fun _ => "unit"
private def natShow : Nat → String := toString
private def fileShow : LeanIn.FS.File → String := fun _ => "file"
private def metaShow : LeanIn.FS.Metadata → String := fun _ => "meta"
private def sizeShow : UInt64 → String := toString

private def openOut := exceptText fileShow
private def natOut := exceptText natShow
private def unitOut := exceptText unitShow
private def metaOut := exceptText metaShow
private def sizeOut := exceptText sizeShow

private def writeAllOut : Except LeanIn.FS.FsError LeanIn.FS.WriteAllResult → String
  | .ok r =>
      let failure :=
        match r.failure? with
        | none => "none"
        | some e => s!"some_{errText e}"
      s!"ok:{r.written}:{failure}"
  | .error e => s!"err:{errText e}"

private def writeAllOk (w : LeanIn.FS.WriteAllResult) (n : Nat) : Bool :=
  match w.failure? with
  | none => w.written == n
  | some _ => false

private def metaTypeText (m : LeanIn.FS.Metadata) : String :=
  match m.fileType with
  | .file => "file"
  | .directory => "directory"
  | .symlink => "symlink"
  | .other => "other"

private def fst3 {α β γ : Type} (t : α × β × γ) : α := t.1

private def msgOf {α : Type} : Except LeanIn.FS.FsError α → String
  | .ok _ => "none"
  | .error e => errMessage e

private def readFields (r : Except LeanIn.FS.FsError (Option ByteArray)) :
    String × String × String :=
  match r with
  | .ok none => ("ok:none", "none", "0")
  | .ok (some b) => ("ok:some", hexBytes b, toString b.size)
  | .error e => (s!"err:{errText e}", "none", "0")

private def recLine (caseId : String) (fields : List (String × String)) : String :=
  let tail := fields.foldl
    (fun (acc : String) (kv : String × String) => acc ++ "|" ++ kv.1 ++ "=" ++ kv.2) ""
  s!"record:filesystemfile|case={caseId}{tail}|done=1"

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def capture {ε α : Type} (a : Task.EAsync ε α) : Task.Async (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

private def io {α : Type} (act : IO α) : Task.Async α := Task.Async.ofIO act

private def failIO {α : Type} (message : String) : Task.Async α :=
  io (throw (IO.userError message))

private def expectOk {α : Type} (what : String) : Except LeanIn.FS.FsError α → Task.Async α
  | .ok v => pure v
  | .error e => failIO s!"{what}: {errText e}"

private def openF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String)
    (opts : LeanIn.FS.OpenOptions) : Task.Async (Except LeanIn.FS.FsError LeanIn.FS.File) :=
  capture (LeanIn.FS.File.«open» pool hooks path opts)

private def closeF (f : LeanIn.FS.File) : Task.Async (Except LeanIn.FS.FsError Unit) :=
  capture (LeanIn.FS.File.close f)

private def readAtF (f : LeanIn.FS.File) (offset : UInt64) (maxBytes : Nat) :
    Task.Async (Except LeanIn.FS.FsError (Option ByteArray)) :=
  capture (LeanIn.FS.File.readAt f offset maxBytes)

private def writeAtF (f : LeanIn.FS.File) (offset : UInt64) (bytes : ByteArray) :
    Task.Async (Except LeanIn.FS.FsError Nat) :=
  capture (LeanIn.FS.File.writeAt f offset bytes)

private def appendF (f : LeanIn.FS.File) (bytes : ByteArray) :
    Task.Async (Except LeanIn.FS.FsError Nat) :=
  capture (LeanIn.FS.File.append f bytes)

private def writeAllAtF (f : LeanIn.FS.File) (offset : UInt64) (bytes : ByteArray) (chunk : Nat) :
    Task.Async (Except LeanIn.FS.FsError LeanIn.FS.WriteAllResult) :=
  capture (LeanIn.FS.File.writeAllAt f offset bytes chunk)

private def setLengthF (f : LeanIn.FS.File) (length : UInt64) :
    Task.Async (Except LeanIn.FS.FsError Unit) :=
  capture (LeanIn.FS.File.setLength f length)

private def sizeF (f : LeanIn.FS.File) : Task.Async (Except LeanIn.FS.FsError UInt64) :=
  capture (LeanIn.FS.File.size f)

private def metadataF (f : LeanIn.FS.File) :
    Task.Async (Except LeanIn.FS.FsError LeanIn.FS.Metadata) :=
  capture (LeanIn.FS.File.metadata f)

private def syncAllF (f : LeanIn.FS.File) : Task.Async (Except LeanIn.FS.FsError Unit) :=
  capture (LeanIn.FS.File.syncAll f)

private def syncDataF (f : LeanIn.FS.File) : Task.Async (Except LeanIn.FS.FsError Unit) :=
  capture (LeanIn.FS.File.syncData f)

private def countFds : IO Nat := do
  let entries ← (⟨"/proc/self/fd"⟩ : System.FilePath).readDir
  return entries.size

private def newScriptedPool : IO Runtime.BlockingPool := do
  let state ← Std.Mutex.new
    ({ queue := LeanIn.Deque.empty, stopping := false, exited := 0 } : Runtime.PoolState)
  let cv ← Std.Condvar.new
  pure { state := state, cv := cv, workers := 0 }

private def poolQueueSize (p : Runtime.BlockingPool) : IO Nat :=
  p.state.atomically do
    let st ← get
    return st.queue.size

private def setPoolStopping (p : Runtime.BlockingPool) : IO Unit :=
  p.state.atomically do
    let st ← get
    set { st with stopping := true }

private def runOneJob (p : Runtime.BlockingPool) : IO Unit := do
  let job? ← Runtime.BlockingPool.take p
  match job? with
  | some job => job
  | none => throw (IO.userError "filesystem-file-contract: scripted pool had no queued job")

private def needNoJobLeft (p : Runtime.BlockingPool) (what : String) : Task.Async Unit := do
  let n ← io (poolQueueSize p)
  if n == 0 then pure ()
  else failIO s!"{what}: scripted pool still has {n} queued job(s)"

private def captureCtx : Task.Async Task.Ctx := ⟨fun k ctx => k ctx ctx⟩

private def awaitCell {α : Type} (cell : Task.Join α) : Task.Async α := ⟨fun k ctx => do
  match ← Task.Join.value? cell with
  | some v => k v ctx
  | none => Task.Join.onReady cell ctx k⟩

/-- Run one asynchronous operation's first step synchronously with this computation's context, returning the
join cell its continuation resolves. Any pool job the step submits is queued before this returns. -/
private def scriptedBegin {α : Type} (a : Task.Async α) : Task.Async (Task.Join α) := do
  let ctx ← captureCtx
  let cell ← io (Task.Join.new (α := α))
  let cont : α → Task.Ctx → IO Unit := fun v _ => do
    let _ ← Task.Join.resolveFirst? cell ctx.resumeShared v
    pure ()
  io (a.step cont ctx)
  pure cell

private def flushShared : Task.Async Unit := ⟨fun k ctx => do
  let gate ← Task.Join.new (α := Unit)
  let push := ctx.resumeShared
  let marker : Task.Item := Task.Item.ofAction do
    let _ ← Task.Join.resolveFirst? gate push ()
    pure ()
  let _ ← (liftM (push marker) : IO Unit)
  match ← Task.Join.value? gate with
  | some _ => k () ctx
  | none => Task.Join.onReady gate ctx k⟩

/-- Run one operation that is expected to submit exactly one job to a scripted pool: execute its first step
synchronously, verify exactly one job is queued, run that job by hand, and await the result. -/
private def scriptedOne {α : Type} (p : Runtime.BlockingPool) (a : Task.Async α) : Task.Async α := do
  let cell ← scriptedBegin a
  let q ← io (poolQueueSize p)
  if q != 1 then failIO s!"expected exactly one queued job, saw {q}"
  io (runOneJob p)
  awaitCell cell

private def repeatBytes (unit : ByteArray) (n : Nat) : ByteArray :=
  Id.run do
    let mut acc : ByteArray := ByteArray.empty
    for _ in List.range n do
      acc := acc ++ unit
    return acc

private def repeatCharBytes (c : Char) (n : Nat) : ByteArray :=
  ByteArray.mk (Array.replicate n (UInt8.ofNat c.toNat))

private def emptyBytes : ByteArray := ByteArray.empty

private def einval : Int32 := LeanInCore.Native.FileCore.errnoEinval 0
private def eisdir : Int32 := LeanInCore.Native.FileCore.errnoEisdir 0
private def ebadf : Int32 := LeanInCore.Native.FileCore.errnoEbadf 0
private def eio : Int32 := LeanInCore.Native.FileCore.errnoEio 0

/-- FS1 — open options, create/truncate/createNew, mode, non-regular refusal, NUL path, fd leak. -/
private def fs1Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let fRo := dir ++ "/fs1_ro"
  let fCreate := dir ++ "/fs1_create"
  let fTrunc := dir ++ "/fs1_trunc"
  let fCN := dir ++ "/fs1_cn_fresh"
  let fCNExist := dir ++ "/fs1_cn_exist"
  let fCNBug := dir ++ "/fs1_cn_bug"
  let fMode := dir ++ "/fs1_mode"
  let fLoop := dir ++ "/fs1_loop"
  let adir := dir ++ "/fs1_dir"
  let fifo := dir ++ "/fs1_fifo"
  let nulPath := dir ++ "/fs1_nul" ++ String.ofList [Char.ofNat 0] ++ "x"

  let rNo ← openF pool hooks fCreate ({} : LeanIn.FS.OpenOptions)
  let rCreateNoWrite ← openF pool hooks fCreate ({ create := true } : LeanIn.FS.OpenOptions)
  let rTruncNoWrite ← openF pool hooks fTrunc ({ truncate := true } : LeanIn.FS.OpenOptions)
  let rModeBig ← openF pool hooks fMode
    ({ write := true, create := true, mode := 0o10000 } : LeanIn.FS.OpenOptions)
  let rCNNoWrite ← openF pool hooks fCN ({ createNew := true } : LeanIn.FS.OpenOptions)

  let rRo ← openF pool hooks fRo ({ read := true } : LeanIn.FS.OpenOptions)
  let hRo ← expectOk "FS1 read-only open" rRo
  let rRoRead ← readAtF hRo 0 5
  let roHex := (readFields rRoRead).2.1
  let roLen := (readFields rRoRead).2.2
  let _ ← closeF hRo

  let rCreate ← openF pool hooks fCreate
    ({ write := true, create := true } : LeanIn.FS.OpenOptions)
  let hCreate ← expectOk "FS1 create open" rCreate
  let createWritten ← expectOk "FS1 create write" (← writeAtF hCreate 0 "abc".toUTF8)
  let _ ← closeF hCreate

  let rTrunc ← openF pool hooks fTrunc
    ({ read := true, write := true, truncate := true } : LeanIn.FS.OpenOptions)
  let hTrunc ← expectOk "FS1 truncate open" rTrunc
  let truncSizeBefore ← expectOk "FS1 truncate size" (← sizeF hTrunc)
  let truncWritten ← expectOk "FS1 truncate write" (← writeAtF hTrunc 0 "xy".toUTF8)
  let _ ← closeF hTrunc

  let rCNExist ← openF pool hooks fCNExist
    ({ write := true, createNew := true } : LeanIn.FS.OpenOptions)
  let rCNBug ← openF pool hooks fCNBug
    ({ write := true, createNew := true, create := true, truncate := true } :
      LeanIn.FS.OpenOptions)

  let rCNFresh ← openF pool hooks fCN
    ({ write := true, createNew := true } : LeanIn.FS.OpenOptions)
  let hCNFresh ← expectOk "FS1 createNew fresh open" rCNFresh
  let cnFreshWritten ← expectOk "FS1 createNew write" (← writeAtF hCNFresh 0 "fresh".toUTF8)
  let _ ← closeF hCNFresh

  let rMode ← openF pool hooks fMode
    ({ write := true, createNew := true, mode := 0o600 } : LeanIn.FS.OpenOptions)
  let hMode ← expectOk "FS1 mode open" rMode
  let modeMeta ← expectOk "FS1 mode metadata" (← metadataF hMode)
  let _ ← closeF hMode

  let rReopen ← openF pool hooks fCreate ({ read := true } : LeanIn.FS.OpenOptions)
  let hReopen ← expectOk "FS1 reopen open" rReopen
  let rReopenRead ← readAtF hReopen 0 10
  let reopenHex := (readFields rReopenRead).2.1
  let reopenLen := (readFields rReopenRead).2.2
  let _ ← closeF hReopen

  let fdRefuseBase ← io countFds
  let rDir ← openF pool hooks adir ({ read := true } : LeanIn.FS.OpenOptions)
  let rFifo ← openF pool hooks fifo ({ read := true } : LeanIn.FS.OpenOptions)
  let rNul ← openF pool hooks nulPath
    ({ write := true, create := true } : LeanIn.FS.OpenOptions)
  let fdRefuseAfter ← io countFds

  let fdBase ← io countFds
  for _ in List.range 5 do
    let rLoop ← openF pool hooks fLoop
      ({ read := true, write := true, create := true } : LeanIn.FS.OpenOptions)
    let hLoop ← expectOk "FS1 loop open" rLoop
    let _ ← closeF hLoop
    pure ()
  let fdAfter ← io countFds
  let rCtrl ← openF pool hooks fLoop ({ read := true } : LeanIn.FS.OpenOptions)
  let hCtrl ← expectOk "FS1 fd control open" rCtrl
  let fdControl ← io countFds
  let _ ← closeF hCtrl
  let fdFinal ← io countFds

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "FS1" [
    ("einval", toString einval), ("eisdir", toString eisdir),
    ("noAccess", openOut rNo), ("createNoWrite", openOut rCreateNoWrite),
    ("truncNoWrite", openOut rTruncNoWrite), ("modeTooBig", openOut rModeBig),
    ("createNewNoWrite", openOut rCNNoWrite),
    ("roOpen", openOut rRo), ("roHex", roHex), ("roLen", roLen),
    ("createOpen", openOut rCreate), ("createWritten", toString createWritten),
    ("truncOpen", openOut rTrunc), ("truncSizeBefore", toString truncSizeBefore),
    ("truncWritten", toString truncWritten),
    ("cnExisting", openOut rCNExist), ("cnExistingMsg", msgOf rCNExist),
    ("cnFresh", openOut rCNFresh), ("cnFreshWritten", toString cnFreshWritten),
    ("cnBug", openOut rCNBug),
    ("modeOpen", openOut rMode), ("modeMetaMode", toString modeMeta.mode),
    ("modeMetaType", metaTypeText modeMeta),
    ("reopenOpen", openOut rReopen), ("reopenHex", reopenHex), ("reopenLen", reopenLen),
    ("dirOutcome", openOut rDir), ("fifoOutcome", openOut rFifo),
    ("nulOutcome", openOut rNul), ("nulMsg", msgOf rNul),
    ("fdRefuseBase", toString fdRefuseBase), ("fdRefuseAfter", toString fdRefuseAfter),
    ("fdBase", toString fdBase), ("fdAfter", toString fdAfter),
    ("fdControl", toString fdControl), ("fdFinal", toString fdFinal)]))

/-- FS2 — positional writes/reads, sparse extension, length, metadata, refusals, post-close. -/
private def fs2Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let fMain := dir ++ "/fs2_main"
  let fRo := dir ++ "/fs2_ro"
  let fWo := dir ++ "/fs2_wo"
  let main ← openF pool hooks fMain
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)
  let h ← expectOk "FS2 main open" main

  let w1 ← expectOk "FS2 w1" (← writeAtF h 3 "XYZ".toUTF8)
  let s1 ← expectOk "FS2 size1" (← sizeF h)
  let r1 ← readAtF h 0 10
  let (r1Out, r1Hex, r1Len) := readFields r1
  let w2 ← expectOk "FS2 w2" (← writeAtF h 20 "Q".toUTF8)
  let s2 ← expectOk "FS2 size2" (← sizeF h)
  let rgap ← readAtF h 10 4
  let (_, gapHex, gapLen) := readFields rgap
  let reof ← readAtF h 21 5
  let (eofOut, eofHex, eofLen) := readFields reof
  let wShort ← expectOk "FS2 short-write" (← writeAtF h 0 "ABCDE".toUTF8)
  let rShort ← readAtF h 0 3
  let (_, shortHex, shortLen) := readFields rShort
  let _ ← expectOk "FS2 setLength trunc" (← setLengthF h 2)
  let sTrunc ← expectOk "FS2 size after trunc" (← sizeF h)
  let rTrunc ← readAtF h 0 10
  let (_, truncHex, truncLen) := readFields rTrunc
  let _ ← expectOk "FS2 setLength extend" (← setLengthF h 10)
  let sExt ← expectOk "FS2 size after extend" (← sizeF h)
  let rExt ← readAtF h 2 3
  let (_, extGapHex, extGapLen) := readFields rExt
  let sFinal ← expectOk "FS2 size final" (← sizeF h)
  let md ← expectOk "FS2 metadata" (← metadataF h)

  let rRoOpen ← openF pool hooks fRo ({ read := true } : LeanIn.FS.OpenOptions)
  let hRo ← expectOk "FS2 ro open" rRoOpen
  let writeRo ← writeAtF hRo 0 "x".toUTF8
  let setLenRo ← setLengthF hRo 0
  let appendRo ← appendF hRo "x".toUTF8
  let _ ← closeF hRo

  let rWoCreate ← openF pool hooks fWo
    ({ write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)
  let hWoSeed ← expectOk "FS2 wo seed open" rWoCreate
  let _ ← expectOk "FS2 wo seed write" (← writeAtF hWoSeed 0 "seed".toUTF8)
  let _ ← closeF hWoSeed
  let rWo2 ← openF pool hooks fWo ({ write := true } : LeanIn.FS.OpenOptions)
  let hWo ← expectOk "FS2 wo open" rWo2
  let readWo ← readAtF hWo 0 1
  let _ ← closeF hWo

  let badOffRead ← readAtF h 9223372036854775808 1
  let badMaxZero ← readAtF h 0 0
  let badMaxHuge ← readAtF h 0 2147483648
  let badWriteOverflow ← writeAtF h 9223372036854775807 "ab".toUTF8
  let badSetLen ← setLengthF h 9223372036854775808

  let _ ← closeF h
  let postClose ← readAtF h 0 1
  let isClosed ← io (LeanIn.FS.File.isClosed h)

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "FS2" [
    ("einval", toString einval), ("ebadf", toString ebadf),
    ("w1Count", toString w1), ("size1", toString s1),
    ("read1Outcome", r1Out), ("read1Hex", r1Hex), ("read1Len", r1Len),
    ("w2Count", toString w2), ("size2", toString s2),
    ("gapHex", gapHex), ("gapLen", gapLen),
    ("eofOutcome", eofOut), ("eofHex", eofHex), ("eofLen", eofLen),
    ("shortCount", toString wShort), ("shortHex", shortHex), ("shortLen", shortLen),
    ("truncSize", toString sTrunc), ("truncHex", truncHex), ("truncLen", truncLen),
    ("extSize", toString sExt), ("extGapHex", extGapHex), ("extGapLen", extGapLen),
    ("sizeFinal", toString sFinal),
    ("metaType", metaTypeText md), ("metaSize", toString md.size),
    ("metaMode", toString md.mode),
    ("metaInodeNz", yesNo (md.inode != 0)), ("metaDeviceNz", yesNo (md.device != 0)),
    ("writeRo", natOut writeRo), ("setLenRo", unitOut setLenRo),
    ("appendRo", natOut appendRo),
    ("readWo", fst3 (readFields readWo)),
    ("badOffRead", fst3 (readFields badOffRead)),
    ("badMaxZero", fst3 (readFields badMaxZero)),
    ("badMaxHuge", fst3 (readFields badMaxHuge)),
    ("badWriteOverflow", natOut badWriteOverflow),
    ("badSetLen", unitOut badSetLen),
    ("postClose", fst3 (readFields postClose)), ("postIsClosed", yesNo isClosed)]))

/-- FS3 — append ordering, read+append, refusals, empty append and caller short-count loop. -/
private def fs3Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let fMain := dir ++ "/fs3_file"
  let fNon := dir ++ "/fs3_non"
  let appendOpenRes ← openF pool hooks fMain
    ({ read := true, append := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)
  let h ← expectOk "FS3 open" appendOpenRes
  let a1 ← expectOk "FS3 append1" (← appendF h "hello".toUTF8)
  let a2 ← expectOk "FS3 append2" (← appendF h "-".toUTF8)
  let a3 ← expectOk "FS3 append3" (← appendF h "world".toUTF8)
  let rRead ← readAtF h 0 20
  let (_, readHex, readLen) := readFields rRead
  let sizeAfter ← expectOk "FS3 size" (← sizeF h)
  let writeAtOut ← writeAtF h 0 "x".toUTF8
  let writeAllOutRes ← writeAllAtF h 0 "x".toUTF8 4
  let nonAppendH ← expectOk "FS3 non-append open" (← openF pool hooks fNon
    ({ write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions))
  let nonAppendOut ← appendF nonAppendH "x".toUTF8
  let _ ← closeF nonAppendH
  let roH ← expectOk "FS3 ro open" (← openF pool hooks fMain ({ read := true } : LeanIn.FS.OpenOptions))
  let roAppendOut ← appendF roH "x".toUTF8
  let _ ← closeF roH
  let emptyCount ← expectOk "FS3 empty append" (← appendF h emptyBytes)
  let emptySize ← expectOk "FS3 empty size" (← sizeF h)
  let unit := "0123456789abcdef".toUTF8
  let payload := repeatBytes unit 64
  let mut accepted : Nat := 0
  let mut guard : Nat := 0
  while accepted < payload.size && guard < 200 do
    let piece := payload.extract accepted payload.size
    let n ← expectOk "FS3 loop append" (← appendF h piece)
    accepted := accepted + n
    guard := guard + 1
  let _ ← closeF h
  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "FS3" [
    ("einval", toString einval), ("ebadf", toString ebadf),
    ("appendOpen", openOut appendOpenRes),
    ("a1", toString a1), ("a2", toString a2), ("a3", toString a3),
    ("appendHex", readHex), ("appendLen", readLen), ("appendSize", toString sizeAfter),
    ("writeAtOut", natOut writeAtOut), ("writeAtMsg", msgOf writeAtOut),
    ("writeAllOut", writeAllOut writeAllOutRes),
    ("nonAppendOut", natOut nonAppendOut), ("nonAppendMsg", msgOf nonAppendOut),
    ("roAppendOut", natOut roAppendOut),
    ("emptyCount", toString emptyCount), ("emptySize", toString emptySize),
    ("loopTotal", toString accepted)]))

/-- FS4 — syncAll/syncData, close-once, post-close refusals, concurrent close, reopen read-back, fds. -/
private def fs4Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let fMain := dir ++ "/fs4_file"
  let fConc := dir ++ "/fs4_conc"
  let h ← expectOk "FS4 open" (← openF pool hooks fMain
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions))
  let writeCount ← expectOk "FS4 write" (← writeAtF h 0 "sync-data".toUTF8)
  let syncAllRes ← syncAllF h
  let syncDataRes ← syncDataF h
  let isClosedBefore ← io (LeanIn.FS.File.isClosed h)
  let close1 ← closeF h
  let isClosedAfter ← io (LeanIn.FS.File.isClosed h)
  let close2 ← closeF h
  let postRead ← readAtF h 0 1
  let postWrite ← writeAtF h 0 "x".toUTF8
  let postAppend ← appendF h "x".toUTF8
  let postSetLen ← setLengthF h 0
  let postSize ← sizeF h
  let postMeta ← metadataF h
  let postSyncAll ← syncAllF h
  let postSyncData ← syncDataF h
  let hRe ← expectOk "FS4 reopen" (← openF pool hooks fMain ({ read := true } : LeanIn.FS.OpenOptions))
  let reRead ← readAtF hRe 0 9
  let (_, reopenHex, reopenLen) := readFields reRead
  let _ ← closeF hRe

  let hC ← expectOk "FS4 conc open" (← openF pool hooks fConc
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions))
  let concWrite ← expectOk "FS4 conc write" (← writeAtF hC 0 "conc".toUTF8)
  let t1 ← Task.Async.spawn (closeF hC)
  let t2 ← Task.Async.spawn (closeF hC)
  let c1 ← Task.Async.await t1
  let c2 ← Task.Async.await t2
  let hC2 ← expectOk "FS4 conc reopen" (← openF pool hooks fConc ({ read := true } : LeanIn.FS.OpenOptions))
  let cRead ← readAtF hC2 0 4
  let (_, concReopenHex, _) := readFields cRead
  let _ ← closeF hC2

  let fdBase ← io countFds
  for _ in List.range 3 do
    let hLoop ← expectOk "FS4 loop open" (← openF pool hooks fMain
      ({ read := true, write := true } : LeanIn.FS.OpenOptions))
    let _ ← closeF hLoop
    pure ()
  let fdAfter ← io countFds
  let hCtrl ← expectOk "FS4 fd control" (← openF pool hooks fMain ({ read := true } : LeanIn.FS.OpenOptions))
  let fdControl ← io countFds
  let _ ← closeF hCtrl
  let fdFinal ← io countFds

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "FS4" [
    ("syncAllOut", unitOut syncAllRes), ("syncDataOut", unitOut syncDataRes),
    ("isClosedBefore", yesNo isClosedBefore), ("writeCount", toString writeCount),
    ("close1", unitOut close1), ("close2", unitOut close2),
    ("isClosedAfter", yesNo isClosedAfter),
    ("postRead", fst3 (readFields postRead)), ("postWrite", natOut postWrite),
    ("postAppend", natOut postAppend), ("postSetLen", unitOut postSetLen),
    ("postSize", sizeOut postSize), ("postMeta", metaOut postMeta),
    ("postSyncAll", unitOut postSyncAll), ("postSyncData", unitOut postSyncData),
    ("reopenHex", reopenHex), ("reopenLen", reopenLen),
    ("concWrite", toString concWrite), ("concClose1", unitOut c1),
    ("concClose2", unitOut c2), ("concReopenHex", concReopenHex),
    ("fdBase", toString fdBase), ("fdAfter", toString fdAfter),
    ("fdControl", toString fdControl), ("fdFinal", toString fdFinal)]))

/-- FS5 — local refusal matrix with no queued job, access refusals, stopping-pool refusals. -/
private def fs5Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pLocal ← io newScriptedPool
  let pApp ← io newScriptedPool
  let fRw := dir ++ "/fs5_rw"
  let fRo := dir ++ "/fs5_ro"
  let fWo := dir ++ "/fs5_wo"
  let fApp := dir ++ "/fs5_app"
  let hRW ← expectOk "FS5 rw open" (← scriptedOne pLocal (openF pLocal hooks fRw
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)))
  let hRO ← expectOk "FS5 ro open" (← scriptedOne pLocal (openF pLocal hooks fRo
    ({ read := true } : LeanIn.FS.OpenOptions)))
  let hWO ← expectOk "FS5 wo open" (← scriptedOne pLocal (openF pLocal hooks fWo
    ({ write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)))
  let hApp ← expectOk "FS5 app open" (← scriptedOne pApp (openF pApp hooks fApp
    ({ append := true, create := true } : LeanIn.FS.OpenOptions)))

  let openNoAccess ← openF pLocal hooks fRw ({} : LeanIn.FS.OpenOptions)
  let nulPath := dir ++ "/fs5_nul" ++ String.ofList [Char.ofNat 0]
  let nulOpen ← openF pLocal hooks nulPath
    ({ write := true, create := true } : LeanIn.FS.OpenOptions)

  let fdBeforeLocal ← io countFds
  let readBadZero ← readAtF hRW 0 0
  let readBadHuge ← readAtF hRW 0 2147483648
  let readBadOff ← readAtF hRW 9223372036854775808 1
  let writeOverflow ← writeAtF hRW 9223372036854775807 "ab".toUTF8
  let appendNon ← appendF hRW "x".toUTF8
  let writeAllChunk ← writeAllAtF hRW 0 "x".toUTF8 0
  let roWrite ← writeAtF hRO 0 "x".toUTF8
  let roSetLen ← setLengthF hRO 0
  let roAppend ← appendF hRO "x".toUTF8
  let woRead ← readAtF hWO 0 1
  let appendHandleWrite ← writeAtF hApp 0 "x".toUTF8
  let localQueueAfter ← io (poolQueueSize pLocal)
  let appQueueAfter ← io (poolQueueSize pApp)
  let fdAfterLocal ← io countFds

  let _ ← scriptedOne pLocal (closeF hWO)
  let _ ← scriptedOne pLocal (closeF hRO)

  let fdStopBase ← io countFds
  let hStopCtrl ← expectOk "FS5 control open" (← scriptedOne pLocal (openF pLocal hooks
    (dir ++ "/fs5_control")
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)))
  let fdStopControl ← io countFds
  let _ ← scriptedOne pLocal (closeF hStopCtrl)

  io (setPoolStopping pLocal)
  io (setPoolStopping pApp)
  let openStop ← openF pLocal hooks (dir ++ "/fs5_stop_open")
    ({ write := true, create := true } : LeanIn.FS.OpenOptions)
  let readStop ← readAtF hRW 0 1
  let writeStop ← writeAtF hRW 0 "a".toUTF8
  let setLenStop ← setLengthF hRW 0
  let sizeStop ← sizeF hRW
  let metaStop ← metadataF hRW
  let syncAllStop ← syncAllF hRW
  let syncDataStop ← syncDataF hRW
  let appendStop ← appendF hApp "x".toUTF8
  let closeStop ← closeF hRW
  let closeStopAgain ← closeF hRW
  let closeIsClosed ← io (LeanIn.FS.File.isClosed hRW)
  let openAfterStopQueue ← io (poolQueueSize pLocal)
  let appStopQueue ← io (poolQueueSize pApp)
  let fdStopAfter ← io countFds
  io (say (recLine "FS5" [
    ("einval", toString einval), ("eisdir", toString eisdir), ("ebadf", toString ebadf),
    ("openNoAccess", openOut openNoAccess), ("nulOpen", openOut nulOpen),
    ("readBadZero", fst3 (readFields readBadZero)),
    ("readBadHuge", fst3 (readFields readBadHuge)),
    ("readBadOff", fst3 (readFields readBadOff)),
    ("writeOverflow", natOut writeOverflow),
    ("appendNon", natOut appendNon),
    ("writeAllChunk", writeAllOut writeAllChunk),
    ("roWrite", natOut roWrite), ("roSetLen", unitOut roSetLen),
    ("roAppend", natOut roAppend),
    ("woRead", fst3 (readFields woRead)),
    ("appendHandleWrite", natOut appendHandleWrite),
    ("fdBeforeLocal", toString fdBeforeLocal), ("fdAfterLocal", toString fdAfterLocal),
    ("localQueueAfter", toString localQueueAfter), ("appQueueAfter", toString appQueueAfter),
    ("fdStopBase", toString fdStopBase), ("fdStopControl", toString fdStopControl),
    ("fdStopAfter", toString fdStopAfter),
    ("openStop", openOut openStop), ("readStop", fst3 (readFields readStop)),
    ("writeStop", natOut writeStop), ("setLenStop", unitOut setLenStop),
    ("sizeStop", sizeOut sizeStop), ("metaStop", metaOut metaStop),
    ("syncAllStop", unitOut syncAllStop), ("syncDataStop", unitOut syncDataStop),
    ("appendStop", natOut appendStop),
    ("closeStop", unitOut closeStop), ("closeStopAgain", unitOut closeStopAgain),
    ("closeStopIsClosed", yesNo closeIsClosed),
    ("openAfterStopQueue", toString openAfterStopQueue),
    ("appStopQueue", toString appStopQueue)]))

/-- FS6 — deterministic scripted-pool lifecycle: admission, close waits pending, one close, concurrent
close, cancelled await settles, open cancellation closes descriptor. -/
private def fs6Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let p ← io newScriptedPool
  let fLife := dir ++ "/fs6_life"
  let fdBase ← io countFds
  let openRes ← scriptedOne p (openF p hooks fLife
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions))
  let h ← expectOk "FS6 life open" openRes
  let fdAfterOpen ← io countFds

  let wt ← scriptedBegin (writeAtF h 0 "hello".toUTF8)
  let queueWhilePending ← io (poolQueueSize p)
  let isClosedBefore ← io (LeanIn.FS.File.isClosed h)
  let ct ← scriptedBegin (closeF h)
  let queueWhileClosing ← io (poolQueueSize p)
  let isClosedAfter ← io (LeanIn.FS.File.isClosed h)
  let refusedWhilePending ← readAtF h 0 1
  io (runOneJob p)
  let writeRes ← awaitCell wt
  let closeResult ← awaitCell ct
  let closeAgain ← closeF h
  let queueAfterClose ← io (poolQueueSize p)
  let fdAfterClose ← io countFds

  let fConc := dir ++ "/fs6_conc"
  let h2 ← expectOk "FS6 conc open" (← scriptedOne p (openF p hooks fConc
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)))
  let c1t ← scriptedBegin (closeF h2)
  let c2t ← scriptedBegin (closeF h2)
  let concQueueBeforeRun ← io (poolQueueSize p)
  io (runOneJob p)
  let concClose1 ← awaitCell c1t
  let concClose2 ← awaitCell c2t
  let concRepeated ← closeF h2
  let concQueueAfter ← io (poolQueueSize p)

  let fCancel := dir ++ "/fs6_cancel"
  let h3 ← expectOk "FS6 cancel open" (← scriptedOne p (openF p hooks fCancel
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)))
  let ctx3 ← captureCtx
  let cancel3 ← io Task.Cancel.new
  let ctx3Child : Task.Ctx := { ctx3 with cancel := cancel3 }
  let wcell ← io (Task.Join.new (α := Except LeanIn.FS.FsError Nat))
  let wcont : Except LeanIn.FS.FsError Nat → Task.Ctx → IO Unit := fun v _ => do
    let _ ← Task.Join.resolveFirst? wcell ctx3.resumeShared v
    pure ()
  io ((writeAtF h3 0 "canc".toUTF8).step wcont ctx3Child)
  let ct3 ← scriptedBegin (closeF h3)
  io (liftM (Task.Cancel.set cancel3))
  io (runOneJob p)
  let cancelClose ← awaitCell ct3
  flushShared
  let cancelAwaitValue ← io (Task.Join.value? wcell)
  let cancelIsClosed ← io (LeanIn.FS.File.isClosed h3)
  let cancelQueueAfter ← io (poolQueueSize p)
  let cancelFdAfter ← io countFds

  let fOpenCancel := dir ++ "/fs6_open"
  let fdBase2 ← io countFds
  let ctxO ← captureCtx
  let cancelO ← io Task.Cancel.new
  let ctxOChild : Task.Ctx := { ctxO with cancel := cancelO }
  let ocell ← io (Task.Join.new (α := Except LeanIn.FS.FsError LeanIn.FS.File))
  let ocont : Except LeanIn.FS.FsError LeanIn.FS.File → Task.Ctx → IO Unit := fun v _ => do
    let _ ← Task.Join.resolveFirst? ocell ctxO.resumeShared v
    pure ()
  io ((openF p hooks fOpenCancel ({ read := true } : LeanIn.FS.OpenOptions)).step ocont ctxOChild)
  let openCancelQueueBefore ← io (poolQueueSize p)
  io (liftM (Task.Cancel.set cancelO))
  io (runOneJob p)
  flushShared
  let openCancelValue ← io (Task.Join.value? ocell)
  let openCancelFdAfter ← io countFds
  let openCancelQueue ← io (poolQueueSize p)

  io (say (recLine "FS6" [
    ("openOutcome", openOut openRes),
    ("writeOutcome", natOut writeRes),
    ("queueWhilePending", toString queueWhilePending),
    ("isClosedBefore", yesNo isClosedBefore),
    ("queueWhileClosing", toString queueWhileClosing),
    ("isClosedAfter", yesNo isClosedAfter),
    ("refusedWhilePending", fst3 (readFields refusedWhilePending)),
    ("closeResult", unitOut closeResult), ("closeAgain", unitOut closeAgain),
    ("queueAfterClose", toString queueAfterClose),
    ("fdBase", toString fdBase), ("fdAfterOpen", toString fdAfterOpen),
    ("fdAfterClose", toString fdAfterClose),
    ("concQueueBeforeRun", toString concQueueBeforeRun),
    ("concClose1", unitOut concClose1), ("concClose2", unitOut concClose2),
    ("concRepeated", unitOut concRepeated), ("concQueueAfter", toString concQueueAfter),
    ("cancelWriteAwait", match cancelAwaitValue with | none => "unresolved" | some _ => "resolved"),
    ("cancelCloseResult", unitOut cancelClose),
    ("cancelIsClosed", yesNo cancelIsClosed),
    ("cancelQueueAfter", toString cancelQueueAfter),
    ("cancelFdAfter", toString cancelFdAfter),
    ("openCancelQueueBefore", toString openCancelQueueBefore),
    ("openCancelFdUnchanged", yesNo (openCancelFdAfter == fdBase2)),
    ("openCancelQueue", toString openCancelQueue),
    ("openCancelAwait", match openCancelValue with | none => "unresolved" | some _ => "resolved")]))

/-- FS7 — writeAllAt multi-chunk, empty, first-admission refusals, mid-loop closed with progress. -/
private def fs7Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let fMulti := dir ++ "/fs7_multi"
  let fEmpty := dir ++ "/fs7_empty"
  let fRo := dir ++ "/fs7_ro"
  let fApp := dir ++ "/fs7_app"
  let payload := repeatBytes "0123456789abcdef".toUTF8 100
  let h ← expectOk "FS7 multi open" (← openF pool hooks fMulti
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions))
  let multiRes ← writeAllAtF h 0 payload 300
  let multiSize ← expectOk "FS7 multi size" (← sizeF h)
  let chunkZero ← writeAllAtF h 0 payload 0
  let chunkHuge ← writeAllAtF h 0 payload 2147483648
  let offsetOverflow ← writeAllAtF h 9223372036854775808 payload 4
  let _ ← closeF h
  let closedOutcome ← writeAllAtF h 0 payload 4

  let hEmpty ← expectOk "FS7 empty open" (← openF pool hooks fEmpty
    ({ write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions))
  let emptyRes ← writeAllAtF hEmpty 0 emptyBytes 4
  let _ ← closeF hEmpty

  let hRo ← expectOk "FS7 ro open" (← openF pool hooks fRo ({ read := true } : LeanIn.FS.OpenOptions))
  let roOutcome ← writeAllAtF hRo 0 payload 4
  let _ ← closeF hRo

  let hApp ← expectOk "FS7 app open" (← openF pool hooks fApp
    ({ append := true, create := true } : LeanIn.FS.OpenOptions))
  let appendOutcome ← writeAllAtF hApp 0 payload 4
  let _ ← closeF hApp

  io (Runtime.BlockingPool.shutdownAndWait pool)

  let hooks2 ← io Runtime.Hooks.new
  let pm ← io newScriptedPool
  let fMid := dir ++ "/fs7_mid"
  let hMid ← expectOk "FS7 mid open" (← scriptedOne pm (openF pm hooks2 fMid
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions)))
  let bytes12 := "AAAABBBBCCCC".toUTF8
  let wt ← scriptedBegin (writeAllAtF hMid 0 bytes12 4)
  io (runOneJob pm)
  flushShared
  let midQueueChunk2 ← io (poolQueueSize pm)
  let ct ← scriptedBegin (closeF hMid)
  let midIsClosed ← io (LeanIn.FS.File.isClosed hMid)
  let midQueueBeforeSecond ← io (poolQueueSize pm)
  io (runOneJob pm)
  let midRes ← awaitCell wt
  let midClose ← awaitCell ct
  let midQueueAfter ← io (poolQueueSize pm)
  let midClosedAfter ← io (LeanIn.FS.File.isClosed hMid)
  let _ := midClose
  pure ()

  io (say (recLine "FS7" [
    ("einval", toString einval), ("ebadf", toString ebadf),
    ("multiWritten", writeAllOut multiRes), ("multiSize", toString multiSize),
    ("emptyWritten", writeAllOut emptyRes),
    ("chunkZero", writeAllOut chunkZero),
    ("chunkHuge", writeAllOut chunkHuge),
    ("offsetOverflow", writeAllOut offsetOverflow),
    ("closedOutcome", writeAllOut closedOutcome),
    ("roOutcome", writeAllOut roOutcome),
    ("appendOutcome", writeAllOut appendOutcome),
    ("midQueueChunk2", toString midQueueChunk2),
    ("midIsClosed", yesNo midIsClosed),
    ("midQueueBeforeSecond", toString midQueueBeforeSecond),
    ("midWritten", writeAllOut midRes),
    ("midQueueAfter", toString midQueueAfter),
    ("midClosedAfter", yesNo midClosedAfter),
    ("zeroProgressEio", "unforced")]))

/-- FS8 — ten parallel disjoint-range writers on one shared File, plus a partial-writer case. -/
private def fs8Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 4)
  let sliceSize : Nat := 1000
  let chunkSize : Nat := 250
  let fFull := dir ++ "/fs8_full"
  let h ← expectOk "FS8 full open" (← openF pool hooks fFull
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions))
  let hs ← (List.range 10).mapM (fun i =>
    Task.Async.spawn (writeAllAtF h (UInt64.ofNat (i * sliceSize))
      (repeatCharBytes (Char.ofNat (65 + i)) sliceSize) chunkSize))
  let rs ← hs.mapM Task.Async.await
  let fullOk := rs.all (fun r =>
    match r with
    | .ok w => writeAllOk w sliceSize
    | .error _ => false)
  let fullWorkersOk := (rs.filter (fun r =>
    match r with
    | .ok w => writeAllOk w sliceSize
    | .error _ => false)).length
  let fullSize ← expectOk "FS8 full size" (← sizeF h)
  let fullSync ← syncAllF h
  let fullClose ← closeF h

  let fPartial := dir ++ "/fs8_partial"
  let hP ← expectOk "FS8 partial open" (← openF pool hooks fPartial
    ({ read := true, write := true, create := true, truncate := true } : LeanIn.FS.OpenOptions))
  let _ ← expectOk "FS8 partial setLength" (← setLengthF hP (UInt64.ofNat (10 * sliceSize)))
  let pRegions := ((List.range 10).filter (fun i => i != 4))
  let phs ← pRegions.mapM (fun i =>
    Task.Async.spawn (writeAllAtF hP (UInt64.ofNat (i * sliceSize))
      (repeatCharBytes (Char.ofNat (65 + i)) sliceSize) chunkSize))
  let prs ← phs.mapM Task.Async.await
  let partialWorkersOk := (prs.filter (fun r =>
    match r with
    | .ok w => writeAllOk w sliceSize
    | .error _ => false)).length
  let zbytes := repeatCharBytes 'Z' chunkSize
  let mut accepted4 : Nat := 0
  let mut guard4 : Nat := 0
  while accepted4 < chunkSize && guard4 < 200 do
    let n ← expectOk "FS8 partial worker4 chunk"
      (← writeAtF hP (UInt64.ofNat (4 * sliceSize + accepted4))
        (zbytes.extract accepted4 chunkSize))
    if n == 0 then
      failIO "FS8 partial worker4 chunk: writeAt accepted zero bytes"
    accepted4 := accepted4 + n
    guard4 := guard4 + 1
  let partialAccepted := accepted4
  let partialFail ← writeAtF hP 9223372036854775807 (ByteArray.mk #[1, 2])
  let partialSize ← expectOk "FS8 partial size" (← sizeF hP)
  let partialSync ← syncAllF hP
  let partialClose ← closeF hP

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "FS8" [
    ("einval", toString einval), ("ebadf", toString ebadf),
    ("sliceSize", toString sliceSize), ("chunkSize", toString chunkSize),
    ("fullWriteOk", yesNo fullOk), ("fullWorkersOk", toString fullWorkersOk),
    ("fullSize", toString fullSize), ("fullSync", unitOut fullSync),
    ("fullClose", unitOut fullClose),
    ("partialWorkersOk", toString partialWorkersOk),
    ("partialAccepted", toString partialAccepted),
    ("partialFail", natOut partialFail),
    ("partialSize", toString partialSize),
    ("partialSync", unitOut partialSync),
    ("partialClose", unitOut partialClose)]))

private def runCase (id : String) (dir : String) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  try
    match id with
    | "FS1" => Runtime.run e (fs1Program dir)
    | "FS2" => Runtime.run e (fs2Program dir)
    | "FS3" => Runtime.run e (fs3Program dir)
    | "FS4" => Runtime.run e (fs4Program dir)
    | "FS5" => Runtime.run e (fs5Program dir)
    | "FS6" => Runtime.run e (fs6Program dir)
    | "FS7" => Runtime.run e (fs7Program dir)
    | "FS8" => Runtime.run e (fs8Program dir)
    | _ => throw (IO.userError s!"usage: filesystem-file-contract FS1..FS8 <dir>")
    pure 0
  catch err =>
    IO.eprintln s!"filesystem-file-contract: scenario observation failed: {oneLine (toString err)}"
    IO.Process.exit 3

end FilesystemFileContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id, dir] => FilesystemFileContract.runCase id dir
  | _ =>
      IO.eprintln "usage: filesystem-file-contract FS1..FS8 <dir>"
      pure 2

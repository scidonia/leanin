module

import LeanIn
import LeanIn.FS.Namespace
import LeanInCore.Native.FileCore

/-!
# Filesystem namespace contract driver

A standalone public-API Lean driver compiled and linked by `tests/filesystem-namespace-contract.sh`. `main`
dispatches `NS1` through `NS10` with a fresh scratch directory owned by the shell fixture, uses only the public
`LeanIn.FS.Namespace`/`File`/`Error` surface, public `LeanIn.Runtime`/`Task`/`Sched` facilities, and the public
native errno accessors `LeanInCore.Native.FileCore.errno* 0`, and prints one
`record:filesystemnamespace|case=NSn|...|done=1` line on stdout. Diagnostics go to stderr. The shell fixture
owns every assertion and the independent read-back.
-/

open LeanIn
open LeanIn.Task
open LeanIn.Runtime

namespace FilesystemNamespaceContract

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
private def metaShow : LeanIn.FS.Metadata → String := fun _ => "meta"
private def dirShow : Array LeanIn.FS.DirEntry → String := fun _ => "directory"
private def strShow (s : String) : String := sanitize s

private def unitOut := exceptText unitShow
private def natOut := exceptText natShow
private def metaOut := exceptText metaShow
private def dirOut := exceptText dirShow
private def strOut := exceptText strShow

private def msgOf {α : Type} : Except LeanIn.FS.FsError α → String
  | .ok _ => "none"
  | .error e => errMessage e

private def metaTypeText (m : LeanIn.FS.Metadata) : String :=
  match m.fileType with
  | .file => "file"
  | .directory => "directory"
  | .symlink => "symlink"
  | .other => "other"

private def metaTypeOf (r : Except LeanIn.FS.FsError LeanIn.FS.Metadata) : String :=
  match r with
  | .ok m => metaTypeText m
  | .error _ => "-"

private def metaField (r : Except LeanIn.FS.FsError LeanIn.FS.Metadata)
    (f : LeanIn.FS.Metadata → String) : String :=
  match r with
  | .ok m => f m
  | .error _ => "0"

private def strLe (a b : String) : Bool :=
  match compare a b with
  | .gt => false
  | _ => true

private def insertStr (x : String) (l : List String) : List String :=
  match l with
  | [] => [x]
  | y :: ys => if strLe x y then x :: l else y :: insertStr x ys

private def sortStrings (l : List String) : List String :=
  l.foldl (fun acc x => insertStr x acc) []

private def joinNames (entries : Array LeanIn.FS.DirEntry) : String :=
  let sorted := sortStrings (entries.toList.map (fun e => e.name))
  match sorted with
  | [] => "-"
  | first :: rest => rest.foldl (fun acc s => acc ++ "," ++ s) first

private def entryType (entries : Array LeanIn.FS.DirEntry) (name : String) : String :=
  match entries.toList.find? (fun e => e.name == name) with
  | none => "absent"
  | some e =>
      match e.fileType with
      | some .file => "some_file"
      | some .directory => "some_directory"
      | some .symlink => "some_symlink"
      | some .other => "some_other"
      | none => "none"

private def cellText {α : Type} : Option α → String
  | none => "unresolved"
  | some _ => "resolved"

private def recLine (caseId : String) (fields : List (String × String)) : String :=
  let tail := fields.foldl
    (fun (acc : String) (kv : String × String) => acc ++ "|" ++ kv.1 ++ "=" ++ kv.2) ""
  s!"record:filesystemnamespace|case={caseId}{tail}|done=1"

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

private def statF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.stat pool hooks path)

private def lstatF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.lstat pool hooks path)

private def metadataF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.metadata pool hooks path)

private def readDirF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.readDir pool hooks path)

private def createDirF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String)
    (mode : Nat := 0o755) :=
  capture (LeanIn.FS.createDir pool hooks path mode)

private def createDirAllF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String)
    (mode : Nat := 0o755) :=
  capture (LeanIn.FS.createDirAll pool hooks path mode)

private def removeFileF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.removeFile pool hooks path)

private def removeDirF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.removeDir pool hooks path)

private def removeDirAllF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.removeDirAll pool hooks path)

private def renameF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (oldPath newPath : String) :=
  capture (LeanIn.FS.rename pool hooks oldPath newPath)

private def linkF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks)
    (existingPath newPath : String) :=
  capture (LeanIn.FS.link pool hooks existingPath newPath)

private def symlinkF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks)
    (target linkPath : String) :=
  capture (LeanIn.FS.symlink pool hooks target linkPath)

private def readLinkF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.readLink pool hooks path)

private def canonicalizeF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.canonicalize pool hooks path)

private def chmodF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String)
    (mode : Nat) :=
  capture (LeanIn.FS.chmod pool hooks path mode)

private def syncDirF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.syncDir pool hooks path)

private def copyF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (src dst : String)
    (chunk : Nat := 1048576) :=
  capture (LeanIn.FS.copy pool hooks src dst chunk)

private def openReadF (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String) :=
  capture (LeanIn.FS.File.«open» pool hooks path { read := true })

private def closeF (f : LeanIn.FS.File) :=
  capture (LeanIn.FS.File.close f)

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
  | none => throw (IO.userError "filesystem-namespace-contract: scripted pool had no queued job")

private def captureCtx : Task.Async Task.Ctx := ⟨fun k ctx => k ctx ctx⟩

private def awaitCell {α : Type} (cell : Task.Join α) : Task.Async α := ⟨fun k ctx => do
  match ← Task.Join.value? cell with
  | some v => k v ctx
  | none => Task.Join.onReady cell ctx k⟩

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

private def scriptedBegin {α : Type} (a : Task.Async α) : Task.Async (Task.Join α) := do
  let ctx ← captureCtx
  let cell ← io (Task.Join.new (α := α))
  let cont : α → Task.Ctx → IO Unit := fun v _ => do
    let _ ← Task.Join.resolveFirst? cell ctx.resumeShared v
    pure ()
  io (a.step cont ctx)
  pure cell

private def scriptedOne {α : Type} (p : Runtime.BlockingPool) (a : Task.Async α) : Task.Async α := do
  let cell ← scriptedBegin a
  let q ← io (poolQueueSize p)
  if q != 1 then failIO s!"expected exactly one queued job, saw {q}"
  io (runOneJob p)
  awaitCell cell

private def scriptedBeginCancelled {α : Type} (a : Task.Async α) : Task.Async (Task.Join α) := do
  let ctx ← captureCtx
  let tok ← io Task.Cancel.new
  io (liftM (Task.Cancel.set tok))
  let child : Task.Ctx := { ctx with cancel := tok }
  let cell ← io (Task.Join.new (α := α))
  let cont : α → Task.Ctx → IO Unit := fun v _ => do
    let _ ← Task.Join.resolveFirst? cell ctx.resumeShared v
    pure ()
  io (a.step cont child)
  pure cell

private def nulChar : String := String.ofList [Char.ofNat 0]

private def einval : Int32 := LeanInCore.Native.FileCore.errnoEinval 0
private def eisdir : Int32 := LeanInCore.Native.FileCore.errnoEisdir 0
private def ebadf : Int32 := LeanInCore.Native.FileCore.errnoEbadf 0
private def eio : Int32 := LeanInCore.Native.FileCore.errnoEio 0
private def enoent : Int32 := LeanInCore.Native.FileCore.errnoEnoent 0
private def eexist : Int32 := LeanInCore.Native.FileCore.errnoEexist 0
private def enotdir : Int32 := LeanInCore.Native.FileCore.errnoEnotdir 0
private def enotempty : Int32 := LeanInCore.Native.FileCore.errnoEnotempty 0
private def eloop : Int32 := LeanInCore.Native.FileCore.errnoEloop 0
private def enametoolong : Int32 := LeanInCore.Native.FileCore.errnoEnametoolong 0

/-- NS1 — stat/lstat/metadata, FileType and Metadata relations. -/
private def ns1Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let fFile := dir ++ "/ns1_file"
  let fDir := dir ++ "/ns1_dir"
  let fLink := dir ++ "/ns1_link"
  let fDangle := dir ++ "/ns1_dangle"
  let fMissing := dir ++ "/ns1_missing"
  let nulPath := dir ++ "/ns1_nul" ++ nulChar ++ "x"

  let statFileR ← statF pool hooks fFile
  let statFileM ← expectOk "NS1 stat file" statFileR
  let lstatTargetR ← lstatF pool hooks fFile
  let lstatTargetM ← expectOk "NS1 lstat file" lstatTargetR
  let metaFileR ← metadataF pool hooks fFile
  let metaFileM ← expectOk "NS1 metadata file" metaFileR
  let statDirR ← statF pool hooks fDir
  let statDirM ← expectOk "NS1 stat dir" statDirR
  let metaDirR ← metadataF pool hooks fDir
  let metaDirM ← expectOk "NS1 metadata dir" metaDirR
  let statLinkR ← statF pool hooks fLink
  let statLinkM ← expectOk "NS1 stat link" statLinkR
  let metaLinkR ← metadataF pool hooks fLink
  let metaLinkM ← expectOk "NS1 metadata link" metaLinkR
  let lstatLinkR ← lstatF pool hooks fLink
  let lstatLinkM ← expectOk "NS1 lstat link" lstatLinkR
  let statRelR ← statF pool hooks "ns1_file"
  let statRelM ← expectOk "NS1 stat relative" statRelR
  let statDangleR ← statF pool hooks fDangle
  let lstatDangleR ← lstatF pool hooks fDangle
  let lstatDangleM ← expectOk "NS1 lstat dangling" lstatDangleR
  let statMissingR ← statF pool hooks fMissing
  let lstatMissingR ← lstatF pool hooks fMissing
  let statNulR ← statF pool hooks nulPath
  let lstatNulR ← lstatF pool hooks nulPath

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "NS1" [
    ("einval", toString einval), ("enoent", toString enoent),
    ("statFile", metaOut statFileR), ("statFileType", metaTypeText statFileM),
    ("statFileSize", toString statFileM.size), ("statFileMode", toString statFileM.mode),
    ("statFileInode", toString statFileM.inode), ("statFileDevice", toString statFileM.device),
    ("statFileMsec", toString statFileM.modifiedSec),
    ("lstatTarget", metaOut lstatTargetR), ("lstatTargetType", metaTypeText lstatTargetM),
    ("lstatTargetSize", toString lstatTargetM.size), ("lstatTargetMode", toString lstatTargetM.mode),
    ("lstatTargetInode", toString lstatTargetM.inode), ("lstatTargetDevice", toString lstatTargetM.device),
    ("lstatTargetMsec", toString lstatTargetM.modifiedSec),
    ("statLink", metaOut statLinkR), ("statLinkType", metaTypeText statLinkM),
    ("statLinkSize", toString statLinkM.size), ("statLinkMode", toString statLinkM.mode),
    ("statLinkInode", toString statLinkM.inode), ("statLinkDevice", toString statLinkM.device),
    ("statLinkMsec", toString statLinkM.modifiedSec),
    ("lstatLink", metaOut lstatLinkR), ("lstatLinkType", metaTypeText lstatLinkM),
    ("lstatLinkInode", toString lstatLinkM.inode),
    ("metaFile", metaOut metaFileR), ("metaFileType", metaTypeText metaFileM),
    ("metaFileSize", toString metaFileM.size), ("metaFileMode", toString metaFileM.mode),
    ("metaFileInode", toString metaFileM.inode), ("metaFileDevice", toString metaFileM.device),
    ("metaFileMsec", toString metaFileM.modifiedSec),
    ("metaDir", metaOut metaDirR), ("metaDirType", metaTypeText metaDirM),
    ("metaDirSize", toString metaDirM.size), ("metaDirMode", toString metaDirM.mode),
    ("metaDirInode", toString metaDirM.inode), ("metaDirDevice", toString metaDirM.device),
    ("metaDirMsec", toString metaDirM.modifiedSec),
    ("metaLink", metaOut metaLinkR), ("metaLinkType", metaTypeText metaLinkM),
    ("metaLinkSize", toString metaLinkM.size), ("metaLinkMode", toString metaLinkM.mode),
    ("metaLinkInode", toString metaLinkM.inode), ("metaLinkDevice", toString metaLinkM.device),
    ("metaLinkMsec", toString metaLinkM.modifiedSec),
    ("statDir", metaOut statDirR), ("statDirType", metaTypeText statDirM),
    ("statDirSize", toString statDirM.size), ("statDirMode", toString statDirM.mode),
    ("statDirInode", toString statDirM.inode), ("statDirDevice", toString statDirM.device),
    ("statDirMsec", toString statDirM.modifiedSec),
    ("statRel", metaOut statRelR), ("statRelType", metaTypeText statRelM),
    ("statRelSize", toString statRelM.size), ("statRelInode", toString statRelM.inode),
    ("statDangle", metaOut statDangleR),
    ("lstatDangle", metaOut lstatDangleR), ("lstatDangleType", metaTypeText lstatDangleM),
    ("statMissing", metaOut statMissingR), ("statMissingMsg", msgOf statMissingR),
    ("lstatMissing", metaOut lstatMissingR), ("lstatMissingMsg", msgOf lstatMissingR),
    ("statNul", metaOut statNulR), ("statNulMsg", msgOf statNulR),
    ("lstatNul", metaOut lstatNulR), ("lstatNulMsg", msgOf lstatNulR)]))

/-- NS2 — readDir snapshot, DirEntry names/types, exclusions, errors, fd hygiene. -/
private def ns2Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let dMain := dir ++ "/ns2_dir"
  let dEmpty := dir ++ "/ns2_empty"
  let fPlain := dir ++ "/ns2_plain"
  let fMissing := dir ++ "/ns2_missing"
  let nulPath := dir ++ "/ns2_nul" ++ nulChar ++ "x"

  let fdBase ← io countFds
  let dirR ← readDirF pool hooks dMain
  let entries ← expectOk "NS2 readDir dir" dirR
  let fileR ← readDirF pool hooks fPlain
  let missingR ← readDirF pool hooks fMissing
  let nulR ← readDirF pool hooks nulPath
  let emptyR ← readDirF pool hooks dEmpty
  let emptyEntries ← expectOk "NS2 readDir empty" emptyR
  let fdAfter ← io countFds
  let hCtrl ← expectOk "NS2 fd control open" (← openReadF pool hooks fPlain)
  let fdControl ← io countFds
  let _ ← closeF hCtrl
  let fdFinal ← io countFds

  let lstatA ← lstatF pool hooks (dMain ++ "/a_file")
  let lstatB ← lstatF pool hooks (dMain ++ "/b_sub")
  let lstatC ← lstatF pool hooks (dMain ++ "/c_link")
  let dtypeKnown := entries.all (fun e => e.fileType.isSome)

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "NS2" [
    ("enotdir", toString enotdir), ("enoent", toString enoent), ("einval", toString einval),
    ("dirOutcome", dirOut dirR), ("names", joinNames entries), ("count", toString entries.size),
    ("typeA", entryType entries "a_file"), ("typeB", entryType entries "b_sub"),
    ("typeC", entryType entries "c_link"),
    ("lstatA", metaTypeOf lstatA), ("lstatB", metaTypeOf lstatB), ("lstatC", metaTypeOf lstatC),
    ("dtypeKnown", yesNo dtypeKnown),
    ("emptyOutcome", dirOut emptyR), ("emptyNames", joinNames emptyEntries),
    ("emptyCount", toString emptyEntries.size),
    ("fileOutcome", dirOut fileR),
    ("missingOutcome", dirOut missingR), ("missingMsg", msgOf missingR),
    ("nulOutcome", dirOut nulR), ("nulMsg", msgOf nulR),
    ("fdBase", toString fdBase), ("fdAfter", toString fdAfter),
    ("fdControl", toString fdControl), ("fdFinal", toString fdFinal)]))

/-- NS3 — createDir/createDirAll and removal basics. -/
private def ns3Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let pNew := dir ++ "/ns3_new"
  let pExist := dir ++ "/ns3_exist"
  let pBad := dir ++ "/ns3_bad"
  let pA := dir ++ "/ns3_a"
  let pB := dir ++ "/ns3_a/ns3_b"
  let pC := dir ++ "/ns3_a/ns3_b/ns3_c"
  let pReg := dir ++ "/ns3_reg"
  let pLeafParent := dir ++ "/ns3_parent"
  let pLeaf := dir ++ "/ns3_parent/leaf"
  let pSymDirTarget := dir ++ "/ns3_symdir_target"
  let pSymDirLink := dir ++ "/ns3_symdir_link"
  let pRmFile := dir ++ "/ns3_rm_file"
  let pSymTarget := dir ++ "/ns3_symtarget"
  let pSymLink := dir ++ "/ns3_symlink"
  let pRmEmpty := dir ++ "/ns3_rm_empty"
  let pRmNonempty := dir ++ "/ns3_rm_nonempty"
  let pRmRegular := dir ++ "/ns3_rm_regular"
  let pDirForRmFile := dir ++ "/ns3_dir_rmfile"
  let pMissing := dir ++ "/ns3_missing"
  let nulPath := dir ++ "/ns3_nul" ++ nulChar ++ "x"

  let mkNewR ← createDirF pool hooks pNew 0o750
  let mkNewStatR ← lstatF pool hooks pNew
  let mkNewStatM ← expectOk "NS3 lstat new dir" mkNewStatR
  let mkExistingR ← createDirF pool hooks pExist 0o755
  let mkBadR ← createDirF pool hooks pBad 0o10000
  let mkAllR ← createDirAllF pool hooks (pC) 0o750
  let mA ← expectOk "NS3 lstat a" (← lstatF pool hooks pA)
  let mB ← expectOk "NS3 lstat b" (← lstatF pool hooks pB)
  let mC ← expectOk "NS3 lstat c" (← lstatF pool hooks pC)
  let mkAllExistingR ← createDirAllF pool hooks pExist 0o750
  let mkAllFileR ← createDirAllF pool hooks pReg 0o750
  let mkAllLeafR ← createDirAllF pool hooks pLeaf 0o750
  let mkAllThroughR ← createDirAllF pool hooks (pReg ++ "/child") 0o750
  let mkAllSymR ← createDirAllF pool hooks pSymDirLink 0o750
  let mkAllSymPrefixR ← createDirAllF pool hooks (pSymDirLink ++ "/child") 0o750
  let mkAllEmptyR ← createDirAllF pool hooks "" 0o755
  let mkAllRootR ← createDirAllF pool hooks "/" 0o755
  let rmFileR ← removeFileF pool hooks pRmFile
  let rmSymR ← removeFileF pool hooks pSymLink
  let rmDirAsFileR ← removeFileF pool hooks pDirForRmFile
  let rmEmptyR ← removeDirF pool hooks pRmEmpty
  let rmNonemptyR ← removeDirF pool hooks pRmNonempty
  let rmFileAsDirR ← removeDirF pool hooks pRmRegular
  let rmMissingR ← removeFileF pool hooks pMissing
  let nulCreateDirR ← createDirF pool hooks nulPath 0o755
  let nulCreateDirAllR ← createDirAllF pool hooks nulPath 0o755
  let nulRemoveFileR ← removeFileF pool hooks nulPath
  let nulRemoveDirR ← removeDirF pool hooks nulPath

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "NS3" [
    ("eexist", toString eexist), ("einval", toString einval), ("enoent", toString enoent),
    ("enotdir", toString enotdir), ("enotempty", toString enotempty), ("eisdir", toString eisdir),
    ("mkNew", unitOut mkNewR), ("mkNewType", metaTypeText mkNewStatM),
    ("mkNewMode", toString mkNewStatM.mode),
    ("mkExisting", unitOut mkExistingR),
    ("mkBad", unitOut mkBadR), ("mkBadMsg", msgOf mkBadR),
    ("mkAll", unitOut mkAllR),
    ("mAType", metaTypeText mA), ("mAMode", toString mA.mode),
    ("mBType", metaTypeText mB), ("mBMode", toString mB.mode),
    ("mCType", metaTypeText mC), ("mCMode", toString mC.mode),
    ("mkAllExisting", unitOut mkAllExistingR),
    ("mkAllFile", unitOut mkAllFileR), ("mkAllFileMsg", msgOf mkAllFileR),
    ("mkAllLeaf", unitOut mkAllLeafR), ("mkAllLeafMsg", msgOf mkAllLeafR),
    ("mkAllThrough", unitOut mkAllThroughR), ("mkAllThroughMsg", msgOf mkAllThroughR),
    ("mkAllSym", unitOut mkAllSymR), ("mkAllSymMsg", msgOf mkAllSymR),
    ("mkAllSymPrefix", unitOut mkAllSymPrefixR), ("mkAllSymPrefixMsg", msgOf mkAllSymPrefixR),
    ("mkAllEmpty", unitOut mkAllEmptyR), ("mkAllEmptyMsg", msgOf mkAllEmptyR),
    ("mkAllRoot", unitOut mkAllRootR),
    ("rmFile", unitOut rmFileR), ("rmSym", unitOut rmSymR),
    ("rmDirAsFile", unitOut rmDirAsFileR), ("rmDirAsFileMsg", msgOf rmDirAsFileR),
    ("rmEmpty", unitOut rmEmptyR),
    ("rmNonempty", unitOut rmNonemptyR), ("rmNonemptyMsg", msgOf rmNonemptyR),
    ("rmFileAsDir", unitOut rmFileAsDirR), ("rmFileAsDirMsg", msgOf rmFileAsDirR),
    ("rmMissing", unitOut rmMissingR), ("rmMissingMsg", msgOf rmMissingR),
    ("nulCreateDir", unitOut nulCreateDirR), ("nulCreateDirMsg", msgOf nulCreateDirR),
    ("nulCreateDirAll", unitOut nulCreateDirAllR), ("nulCreateDirAllMsg", msgOf nulCreateDirAllR),
    ("nulRemoveFile", unitOut nulRemoveFileR), ("nulRemoveFileMsg", msgOf nulRemoveFileR),
    ("nulRemoveDir", unitOut nulRemoveDirR), ("nulRemoveDirMsg", msgOf nulRemoveDirR)]))

/-- NS4 — removeDirAll narrow safety, symlink non-following, trailing slash, first-error stop. -/
private def ns4Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let nulPath := dir ++ "/ns4_nul" ++ nulChar ++ "x"
  let treeR ← removeDirAllF pool hooks (dir ++ "/ns4_tree")
  let topLinkR ← removeDirAllF pool hooks (dir ++ "/ns4_toplink")
  let topSlashR ← removeDirAllF pool hooks (dir ++ "/ns4_topslash/")
  let nestedR ← removeDirAllF pool hooks (dir ++ "/ns4_nest")
  let dangleR ← removeDirAllF pool hooks (dir ++ "/ns4_dangle")
  let fileR ← removeDirAllF pool hooks (dir ++ "/ns4_file")
  let emptyR ← removeDirAllF pool hooks ""
  let rootR ← removeDirAllF pool hooks "/"
  let slash3R ← removeDirAllF pool hooks "///"
  let missingR ← removeDirAllF pool hooks (dir ++ "/ns4_missing")
  let nulR ← removeDirAllF pool hooks nulPath
  io (Runtime.BlockingPool.shutdownAndWait pool)

  let hooks2 ← io Runtime.Hooks.new
  let pFe ← io newScriptedPool
  let feTop := dir ++ "/ns4_fe/top"
  let feCell ← scriptedBegin (removeDirAllF pFe hooks2 feTop)
  io (runOneJob pFe); flushShared
  io (runOneJob pFe); flushShared
  io (IO.FS.removeFile (⟨feTop ++ "/child"⟩ : System.FilePath))
  io (runOneJob pFe)
  let feOut ← awaitCell feCell
  let feQueueAfter ← io (poolQueueSize pFe)

  io (say (recLine "NS4" [
    ("enotdir", toString enotdir), ("einval", toString einval), ("enoent", toString enoent),
    ("treeOutcome", unitOut treeR),
    ("topLinkOutcome", unitOut topLinkR),
    ("topSlashOutcome", unitOut topSlashR),
    ("nestedOutcome", unitOut nestedR),
    ("dangleOutcome", unitOut dangleR),
    ("fileOutcome", unitOut fileR), ("fileMsg", msgOf fileR),
    ("emptyOutcome", unitOut emptyR), ("emptyMsg", msgOf emptyR),
    ("rootOutcome", unitOut rootR), ("rootMsg", msgOf rootR),
    ("slash3Outcome", unitOut slash3R), ("slash3Msg", msgOf slash3R),
    ("missingOutcome", unitOut missingR), ("missingMsg", msgOf missingR),
    ("nulOutcome", unitOut nulR), ("nulMsg", msgOf nulR),
    ("feOutcome", unitOut feOut), ("feMsg", msgOf feOut),
    ("feQueueAfter", toString feQueueAfter)]))

/-- NS5 — rename, link, symlink, readLink, canonicalize, chmod, syncDir. -/
private def ns5Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let nulPath := dir ++ "/ns5_nul" ++ nulChar ++ "x"
  let pSrc := dir ++ "/ns5_src"
  let pDst := dir ++ "/ns5_dst"
  let pRenSrc := dir ++ "/ns5_ren_src"
  let pRenDst := dir ++ "/ns5_ren_dst"
  let pRenKeep := dir ++ "/ns5_ren_keep"
  let pLinkExisting := dir ++ "/ns5_link_existing"
  let pLinkNew := dir ++ "/ns5_link_new"
  let pLinkExists2 := dir ++ "/ns5_link_exists2"
  let pTarget := dir ++ "/ns5_target"
  let pSymRel := dir ++ "/ns5_symrel"
  let pSymAbs := dir ++ "/ns5_symabs"
  let pSymDangle := dir ++ "/ns5_symdangle"
  let pChmodFile := dir ++ "/ns5_chmodfile"
  let pChmodTarget := dir ++ "/ns5_chmod_target"
  let pChmodLink := dir ++ "/ns5_chmod_link"
  let pSyncDir := dir ++ "/ns5_sync_dir"
  let pMissing := dir ++ "/ns5_missing"
  let canonRel := "ns5_canon_link/../sub/file"

  let renameR ← renameF pool hooks pSrc pDst
  let renameOverR ← renameF pool hooks pRenSrc pRenDst
  let renameMissingR ← renameF pool hooks pMissing pRenKeep
  let linkR ← linkF pool hooks pLinkExisting pLinkNew
  let linkExistsR ← linkF pool hooks pLinkExisting pLinkExists2
  let symRelR ← symlinkF pool hooks "ns5_target" pSymRel
  let symAbsR ← symlinkF pool hooks pTarget pSymAbs
  let symDangleR ← symlinkF pool hooks "ns5_dangling_target" pSymDangle
  let readRelR ← readLinkF pool hooks pSymRel
  let readAbsR ← readLinkF pool hooks pSymAbs
  let readDangleR ← readLinkF pool hooks pSymDangle
  let readRegularR ← readLinkF pool hooks pTarget
  let readMissingR ← readLinkF pool hooks pMissing
  let canonR ← canonicalizeF pool hooks canonRel
  let canonMissingR ← canonicalizeF pool hooks pMissing
  let chmodR ← chmodF pool hooks pChmodFile 0o600
  let chmodStatM ← expectOk "NS5 lstat chmod file" (← lstatF pool hooks pChmodFile)
  let chmodLinkR ← chmodF pool hooks pChmodLink 0o640
  let chmodTargetM ← expectOk "NS5 lstat chmod target" (← lstatF pool hooks pChmodTarget)
  let chmodBadR ← chmodF pool hooks pChmodFile 0o10000
  let chmodMissingR ← chmodF pool hooks pMissing 0o600
  let syncDirR ← syncDirF pool hooks pSyncDir
  let syncFileR ← syncDirF pool hooks pTarget
  let syncMissingR ← syncDirF pool hooks pMissing
  let nulRenameOldR ← renameF pool hooks nulPath pDst
  let nulRenameNewR ← renameF pool hooks pRenKeep nulPath
  let nulLinkExistingR ← linkF pool hooks nulPath pLinkNew
  let nulLinkNewR ← linkF pool hooks pLinkExisting nulPath
  let nulSymlinkTargetR ← symlinkF pool hooks nulPath pSymRel
  let nulSymlinkLinkR ← symlinkF pool hooks "ns5_target" nulPath

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "NS5" [
    ("enoent", toString enoent), ("eexist", toString eexist),
    ("einval", toString einval), ("enotdir", toString enotdir),
    ("renameOutcome", unitOut renameR),
    ("renameOverOutcome", unitOut renameOverR),
    ("renameMissingOutcome", unitOut renameMissingR), ("renameMissingMsg", msgOf renameMissingR),
    ("linkOutcome", unitOut linkR),
    ("linkExistsOutcome", unitOut linkExistsR), ("linkExistsMsg", msgOf linkExistsR),
    ("symRelOutcome", unitOut symRelR),
    ("symAbsOutcome", unitOut symAbsR),
    ("symDangleOutcome", unitOut symDangleR),
    ("readRelOutcome", strOut readRelR),
    ("readAbsOutcome", strOut readAbsR),
    ("readDangleOutcome", strOut readDangleR),
    ("readRegularOutcome", strOut readRegularR), ("readRegularMsg", msgOf readRegularR),
    ("readMissingOutcome", strOut readMissingR), ("readMissingMsg", msgOf readMissingR),
    ("canonOutcome", strOut canonR), ("canonPath",
      match canonR with | .ok s => sanitize s | .error _ => "none"),
    ("canonMissingOutcome", strOut canonMissingR), ("canonMissingMsg", msgOf canonMissingR),
    ("chmodOutcome", unitOut chmodR), ("chmodMode", toString chmodStatM.mode),
    ("chmodLinkOutcome", unitOut chmodLinkR),
    ("chmodLinkTargetMode", toString chmodTargetM.mode),
    ("chmodBadOutcome", unitOut chmodBadR), ("chmodBadMsg", msgOf chmodBadR),
    ("chmodMissingOutcome", unitOut chmodMissingR), ("chmodMissingMsg", msgOf chmodMissingR),
    ("syncDirOutcome", unitOut syncDirR),
    ("syncFileOutcome", unitOut syncFileR), ("syncFileMsg", msgOf syncFileR),
    ("syncMissingOutcome", unitOut syncMissingR), ("syncMissingMsg", msgOf syncMissingR),
    ("nulRenameOldOutcome", unitOut nulRenameOldR), ("nulRenameOldMsg", msgOf nulRenameOldR),
    ("nulRenameNewOutcome", unitOut nulRenameNewR), ("nulRenameNewMsg", msgOf nulRenameNewR),
    ("nulLinkExistingOutcome", unitOut nulLinkExistingR), ("nulLinkExistingMsg", msgOf nulLinkExistingR),
    ("nulLinkNewOutcome", unitOut nulLinkNewR), ("nulLinkNewMsg", msgOf nulLinkNewR),
    ("nulSymlinkTargetOutcome", unitOut nulSymlinkTargetR),
    ("nulSymlinkTargetMsg", msgOf nulSymlinkTargetR),
    ("nulSymlinkLinkOutcome", unitOut nulSymlinkLinkR),
    ("nulSymlinkLinkMsg", msgOf nulSymlinkLinkR)]))

/-- NS6 — copy success, chunking, bytes-only, partial/error precedence, refusals. -/
private def ns6Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let nulPath := dir ++ "/ns6_nul" ++ nulChar ++ "x"
  let s0 := dir ++ "/ns6_s0"
  let s1 := dir ++ "/ns6_s1"
  let s6 := dir ++ "/ns6_s6"
  let s7 := dir ++ "/ns6_s7"
  let s14 := dir ++ "/ns6_s14"
  let c7_0 ← copyF pool hooks s0 (dir ++ "/ns6_c7_0") 7
  let c7_1 ← copyF pool hooks s1 (dir ++ "/ns6_c7_1") 7
  let c7_6 ← copyF pool hooks s6 (dir ++ "/ns6_c7_6") 7
  let c7_7 ← copyF pool hooks s7 (dir ++ "/ns6_c7_7") 7
  let c7_14 ← copyF pool hooks s14 (dir ++ "/ns6_c7_14") 7
  let cd_0 ← copyF pool hooks s0 (dir ++ "/ns6_cd_0")
  let cd_1 ← copyF pool hooks s1 (dir ++ "/ns6_cd_1")
  let cd_6 ← copyF pool hooks s6 (dir ++ "/ns6_cd_6")
  let cd_7 ← copyF pool hooks s7 (dir ++ "/ns6_cd_7")
  let cd_14 ← copyF pool hooks s14 (dir ++ "/ns6_cd_14")
  let c1_14 ← copyF pool hooks s14 (dir ++ "/ns6_c1_14") 1
  let truncR ← copyF pool hooks s7 (dir ++ "/ns6_trunc") 7
  let modeR ← copyF pool hooks s7 (dir ++ "/ns6_mode_dst") 7
  let modeStat ← lstatF pool hooks (dir ++ "/ns6_mode_dst")
  let chunkZeroR ← copyF pool hooks s7 (dir ++ "/ns6_bad0") 0
  let chunkHugeR ← copyF pool hooks s7 (dir ++ "/ns6_badbig") 2147483648
  let nulSrcR ← copyF pool hooks nulPath (dir ++ "/ns6_nulsrc_dst")
  let nulDstR ← copyF pool hooks s7 nulPath
  let chunkWinsR ← copyF pool hooks nulPath nulPath 0
  let fdBase ← io countFds
  let missingSrcR ← copyF pool hooks (dir ++ "/ns6_missing") (dir ++ "/ns6_missing_dst")
  let dstDirR ← copyF pool hooks s7 (dir ++ "/ns6_dstdir")
  let fdAfterRefuse ← io countFds
  let hCtrl ← expectOk "NS6 fd control open" (← openReadF pool hooks s7)
  let fdControl ← io countFds
  let _ ← closeF hCtrl
  let fdFinal ← io countFds

  io (Runtime.BlockingPool.shutdownAndWait pool)
  io (say (recLine "NS6" [
    ("einval", toString einval), ("enoent", toString enoent), ("eisdir", toString eisdir),
    ("c7_0", natOut c7_0), ("c7_1", natOut c7_1), ("c7_6", natOut c7_6),
    ("c7_7", natOut c7_7), ("c7_14", natOut c7_14),
    ("cd_0", natOut cd_0), ("cd_1", natOut cd_1), ("cd_6", natOut cd_6),
    ("cd_7", natOut cd_7), ("cd_14", natOut cd_14),
    ("c1_14", natOut c1_14),
    ("truncOutcome", natOut truncR),
    ("modeOutcome", natOut modeR),
    ("modeDstType", metaTypeOf modeStat), ("modeDstMode", metaField modeStat (fun m => toString m.mode)),
    ("chunkZero", natOut chunkZeroR), ("chunkZeroMsg", msgOf chunkZeroR),
    ("chunkHuge", natOut chunkHugeR), ("chunkHugeMsg", msgOf chunkHugeR),
    ("nulSrc", natOut nulSrcR), ("nulSrcMsg", msgOf nulSrcR),
    ("nulDst", natOut nulDstR), ("nulDstMsg", msgOf nulDstR),
    ("chunkWins", natOut chunkWinsR), ("chunkWinsMsg", msgOf chunkWinsR),
    ("missingSrc", natOut missingSrcR), ("missingSrcMsg", msgOf missingSrcR),
    ("dstDir", natOut dstDirR), ("dstDirMsg", msgOf dstDirR),
    ("fdBase", toString fdBase), ("fdAfterRefuse", toString fdAfterRefuse),
    ("fdControl", toString fdControl), ("fdFinal", toString fdFinal),
    ("closeErrorPrecedence", "unforced"), ("midChunkIoError", "unforced"),
    ("unforced", "unforced")]))

/-- NS7 — local-validation/no-submission matrix and stopping-pool refusal. -/
private def ns7Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pLocal ← io newScriptedPool
  let pMid ← io newScriptedPool
  let nulPath := dir ++ "/ns7_nul" ++ nulChar ++ "x"
  let present := dir ++ "/ns7_present"
  let pRemoveTarget := dir ++ "/ns7_remove_target"
  let pRmdirTarget := dir ++ "/ns7_rmdir_target"
  let pRdall := dir ++ "/ns7_rdall"
  let pRenameSrc := dir ++ "/ns7_rename_src"
  let pControlDir := dir ++ "/ns7_control_dir"

  let localFdBefore ← io countFds
  let nulStat ← statF pLocal hooks nulPath
  let nulLstat ← lstatF pLocal hooks nulPath
  let nulMeta ← metadataF pLocal hooks nulPath
  let nulReadDir ← readDirF pLocal hooks nulPath
  let nulCreateDir ← createDirF pLocal hooks nulPath 0o755
  let nulCreateDirAll ← createDirAllF pLocal hooks nulPath 0o755
  let nulRemoveFile ← removeFileF pLocal hooks nulPath
  let nulRemoveDir ← removeDirF pLocal hooks nulPath
  let nulRemoveDirAll ← removeDirAllF pLocal hooks nulPath
  let nulRenameOld ← renameF pLocal hooks nulPath (dir ++ "/ns7_rename_target")
  let nulRenameNew ← renameF pLocal hooks pRenameSrc nulPath
  let nulLinkExisting ← linkF pLocal hooks nulPath (dir ++ "/ns7_link_new")
  let nulLinkNew ← linkF pLocal hooks present nulPath
  let nulSymlinkTarget ← symlinkF pLocal hooks nulPath (dir ++ "/ns7_sym_new")
  let nulSymlinkLink ← symlinkF pLocal hooks "target" nulPath
  let nulReadLink ← readLinkF pLocal hooks nulPath
  let nulCanonicalize ← canonicalizeF pLocal hooks nulPath
  let nulChmod ← chmodF pLocal hooks nulPath 0o644
  let nulSyncDir ← syncDirF pLocal hooks nulPath
  let nulCopySrc ← copyF pLocal hooks nulPath (dir ++ "/ns7_copy_dst")
  let nulCopyDst ← copyF pLocal hooks present nulPath
  let badModeCreateDir ← createDirF pLocal hooks (dir ++ "/ns7_badmode_dir") 0o10000
  let badModeCreateDirAll ← createDirAllF pLocal hooks (dir ++ "/ns7_badmode_dirall/a") 0o10000
  let badModeChmod ← chmodF pLocal hooks present 0o10000
  let emptyCreateDirAll ← createDirAllF pLocal hooks "" 0o755
  let emptyRemoveDirAll ← removeDirAllF pLocal hooks ""
  let root1RemoveDirAll ← removeDirAllF pLocal hooks "/"
  let root2RemoveDirAll ← removeDirAllF pLocal hooks "///"
  let chunk0Copy ← copyF pLocal hooks present (dir ++ "/ns7_copy_dst0") 0
  let chunkHugeCopy ← copyF pLocal hooks present (dir ++ "/ns7_copy_dstbig") 2147483648
  let chunkWinsCopy ← copyF pLocal hooks nulPath nulPath 0
  let localQueueAfter ← io (poolQueueSize pLocal)
  let localFdAfter ← io countFds

  let posStat ← scriptedOne pLocal (statF pLocal hooks present)
  let stopFdBefore ← io countFds
  io (setPoolStopping pLocal)
  let stopStat ← statF pLocal hooks present
  let stopLstat ← lstatF pLocal hooks present
  let stopMeta ← metadataF pLocal hooks present
  let stopReadDir ← readDirF pLocal hooks dir
  let stopCreateDir ← createDirF pLocal hooks (dir ++ "/ns7_stop_dir") 0o755
  let stopCreateDirAll ← createDirAllF pLocal hooks (dir ++ "/ns7_stop_dirall/a/b") 0o755
  let stopRemoveFile ← removeFileF pLocal hooks pRemoveTarget
  let stopRemoveDir ← removeDirF pLocal hooks pRmdirTarget
  let stopRemoveDirAll ← removeDirAllF pLocal hooks pRdall
  let stopRename ← renameF pLocal hooks pRenameSrc (dir ++ "/ns7_rename_dst")
  let stopLink ← linkF pLocal hooks present (dir ++ "/ns7_link_new")
  let stopSymlink ← symlinkF pLocal hooks "target" (dir ++ "/ns7_sym_new")
  let stopReadLink ← readLinkF pLocal hooks present
  let stopCanonicalize ← canonicalizeF pLocal hooks present
  let stopChmod ← chmodF pLocal hooks present 0o600
  let stopSyncDir ← syncDirF pLocal hooks pControlDir
  let stopCopy ← copyF pLocal hooks present (dir ++ "/ns7_stop_copy_dst")
  let stopQueueAfter ← io (poolQueueSize pLocal)
  let stopFdAfter ← io countFds

  let midSrc := dir ++ "/ns7_mid_src"
  let midDst := dir ++ "/ns7_mid_dst"
  let midStopFdBefore ← io countFds
  let midCell ← scriptedBegin (copyF pMid hooks midSrc midDst)
  io (runOneJob pMid); flushShared
  io (runOneJob pMid)
  io (setPoolStopping pMid)
  flushShared
  let midStopOutcome ← awaitCell midCell
  let midStopQueueAfter ← io (poolQueueSize pMid)
  let midStopFdAfter ← io countFds

  io (say (recLine "NS7" [
    ("einval", toString einval),
    ("nulStat", metaOut nulStat), ("nulStatMsg", msgOf nulStat),
    ("nulLstat", metaOut nulLstat), ("nulLstatMsg", msgOf nulLstat),
    ("nulMeta", metaOut nulMeta), ("nulMetaMsg", msgOf nulMeta),
    ("nulReadDir", dirOut nulReadDir), ("nulReadDirMsg", msgOf nulReadDir),
    ("nulCreateDir", unitOut nulCreateDir), ("nulCreateDirMsg", msgOf nulCreateDir),
    ("nulCreateDirAll", unitOut nulCreateDirAll), ("nulCreateDirAllMsg", msgOf nulCreateDirAll),
    ("nulRemoveFile", unitOut nulRemoveFile), ("nulRemoveFileMsg", msgOf nulRemoveFile),
    ("nulRemoveDir", unitOut nulRemoveDir), ("nulRemoveDirMsg", msgOf nulRemoveDir),
    ("nulRemoveDirAll", unitOut nulRemoveDirAll), ("nulRemoveDirAllMsg", msgOf nulRemoveDirAll),
    ("nulRenameOld", unitOut nulRenameOld), ("nulRenameOldMsg", msgOf nulRenameOld),
    ("nulRenameNew", unitOut nulRenameNew), ("nulRenameNewMsg", msgOf nulRenameNew),
    ("nulLinkExisting", unitOut nulLinkExisting), ("nulLinkExistingMsg", msgOf nulLinkExisting),
    ("nulLinkNew", unitOut nulLinkNew), ("nulLinkNewMsg", msgOf nulLinkNew),
    ("nulSymlinkTarget", unitOut nulSymlinkTarget), ("nulSymlinkTargetMsg", msgOf nulSymlinkTarget),
    ("nulSymlinkLink", unitOut nulSymlinkLink), ("nulSymlinkLinkMsg", msgOf nulSymlinkLink),
    ("nulReadLink", strOut nulReadLink), ("nulReadLinkMsg", msgOf nulReadLink),
    ("nulCanonicalize", strOut nulCanonicalize), ("nulCanonicalizeMsg", msgOf nulCanonicalize),
    ("nulChmod", unitOut nulChmod), ("nulChmodMsg", msgOf nulChmod),
    ("nulSyncDir", unitOut nulSyncDir), ("nulSyncDirMsg", msgOf nulSyncDir),
    ("nulCopySrc", natOut nulCopySrc), ("nulCopySrcMsg", msgOf nulCopySrc),
    ("nulCopyDst", natOut nulCopyDst), ("nulCopyDstMsg", msgOf nulCopyDst),
    ("badModeCreateDir", unitOut badModeCreateDir), ("badModeCreateDirMsg", msgOf badModeCreateDir),
    ("badModeCreateDirAll", unitOut badModeCreateDirAll),
    ("badModeCreateDirAllMsg", msgOf badModeCreateDirAll),
    ("badModeChmod", unitOut badModeChmod), ("badModeChmodMsg", msgOf badModeChmod),
    ("emptyCreateDirAll", unitOut emptyCreateDirAll),
    ("emptyCreateDirAllMsg", msgOf emptyCreateDirAll),
    ("emptyRemoveDirAll", unitOut emptyRemoveDirAll),
    ("emptyRemoveDirAllMsg", msgOf emptyRemoveDirAll),
    ("root1RemoveDirAll", unitOut root1RemoveDirAll),
    ("root1RemoveDirAllMsg", msgOf root1RemoveDirAll),
    ("root2RemoveDirAll", unitOut root2RemoveDirAll),
    ("root2RemoveDirAllMsg", msgOf root2RemoveDirAll),
    ("chunk0Copy", natOut chunk0Copy), ("chunk0CopyMsg", msgOf chunk0Copy),
    ("chunkHugeCopy", natOut chunkHugeCopy), ("chunkHugeCopyMsg", msgOf chunkHugeCopy),
    ("chunkWinsCopy", natOut chunkWinsCopy), ("chunkWinsCopyMsg", msgOf chunkWinsCopy),
    ("localQueueAfter", toString localQueueAfter),
    ("localFdBefore", toString localFdBefore), ("localFdAfter", toString localFdAfter),
    ("posStat", metaOut posStat),
    ("stopStat", metaOut stopStat), ("stopLstat", metaOut stopLstat),
    ("stopMeta", metaOut stopMeta), ("stopReadDir", dirOut stopReadDir),
    ("stopCreateDir", unitOut stopCreateDir), ("stopCreateDirAll", unitOut stopCreateDirAll),
    ("stopRemoveFile", unitOut stopRemoveFile), ("stopRemoveDir", unitOut stopRemoveDir),
    ("stopRemoveDirAll", unitOut stopRemoveDirAll), ("stopRename", unitOut stopRename),
    ("stopLink", unitOut stopLink), ("stopSymlink", unitOut stopSymlink),
    ("stopReadLink", strOut stopReadLink), ("stopCanonicalize", strOut stopCanonicalize),
    ("stopChmod", unitOut stopChmod), ("stopSyncDir", unitOut stopSyncDir),
    ("stopCopy", natOut stopCopy),
    ("stopQueueAfter", toString stopQueueAfter),
    ("stopFdBefore", toString stopFdBefore), ("stopFdAfter", toString stopFdAfter),
    ("midStopOutcome", natOut midStopOutcome),
    ("midStopQueueAfter", toString midStopQueueAfter),
    ("midStopFdBefore", toString midStopFdBefore), ("midStopFdAfter", toString midStopFdAfter),
    ("copyStopFdDelta", toString (midStopFdAfter - midStopFdBefore))]))

/-- NS8 — deterministic scripted-pool cancellation checkpoints and partial-progress controls. -/
private def ns8Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let p ← io newScriptedPool
  let preDir := dir ++ "/ns8_pre_dir"
  let preTree := dir ++ "/ns8_pre_tree"
  let preCreateCell ← scriptedBeginCancelled (createDirAllF p hooks preDir)
  let preCreateQueue ← io (poolQueueSize p)
  let preCreateOut ← awaitCell preCreateCell
  let preRemoveCell ← scriptedBeginCancelled (removeDirAllF p hooks preTree)
  let preRemoveQueue ← io (poolQueueSize p)
  let preRemoveOut ← awaitCell preRemoveCell

  let midTree := dir ++ "/ns8_mid/top"
  let ctxR ← captureCtx
  let tokR ← io Task.Cancel.new
  let childR : Task.Ctx := { ctxR with cancel := tokR }
  let cellR ← io (Task.Join.new (α := Except LeanIn.FS.FsError Unit))
  let contR : Except LeanIn.FS.FsError Unit → Task.Ctx → IO Unit := fun v _ => do
    let _ ← Task.Join.resolveFirst? cellR ctxR.resumeShared v
    pure ()
  io ((removeDirAllF p hooks midTree).step contR childR)
  io (runOneJob p); flushShared
  io (runOneJob p); flushShared
  io (runOneJob p); flushShared
  let remMidQBefore ← io (poolQueueSize p)
  io (liftM (Task.Cancel.set tokR))
  io (runOneJob p)
  flushShared
  let remMidQAfter ← io (poolQueueSize p)
  let remMidCell ← io (Task.Join.value? cellR)

  let p2 ← io newScriptedPool
  let src := dir ++ "/ns8_src"
  let dst := dir ++ "/ns8_copy_dst"
  let copyMidFdBase ← io countFds
  let ctxC ← captureCtx
  let tokC ← io Task.Cancel.new
  let childC : Task.Ctx := { ctxC with cancel := tokC }
  let cellC ← io (Task.Join.new (α := Except LeanIn.FS.FsError Nat))
  let contC : Except LeanIn.FS.FsError Nat → Task.Ctx → IO Unit := fun v _ => do
    let _ ← Task.Join.resolveFirst? cellC ctxC.resumeShared v
    pure ()
  io ((copyF p2 hooks src dst 4).step contC childC)
  io (runOneJob p2); flushShared
  io (runOneJob p2); flushShared
  io (runOneJob p2); flushShared
  let copyMidQBefore ← io (poolQueueSize p2)
  io (liftM (Task.Cancel.set tokC))
  io (runOneJob p2)
  flushShared
  let copyMidQAfter ← io (poolQueueSize p2)
  let copyMidCell ← io (Task.Join.value? cellC)
  let copyMidFdAfter ← io countFds

  io (say (recLine "NS8" [
    ("preCreateOutcome", unitOut preCreateOut),
    ("preCreateQueue", toString preCreateQueue),
    ("preRemoveOutcome", unitOut preRemoveOut),
    ("preRemoveQueue", toString preRemoveQueue),
    ("remMidQBefore", toString remMidQBefore),
    ("remMidQAfter", toString remMidQAfter),
    ("remMidCell", cellText remMidCell),
    ("copyMidQBefore", toString copyMidQBefore),
    ("copyMidQAfter", toString copyMidQAfter),
    ("copyMidCell", cellText copyMidCell),
    ("copyMidFdBase", toString copyMidFdBase),
    ("copyMidFdAfter", toString copyMidFdAfter),
    ("copyMidFdDelta", toString (copyMidFdAfter - copyMidFdBase))]))

/-- NS9 — fd hygiene, concurrent operations, per-call pool ownership. -/
private def ns9Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool1 ← io (Runtime.BlockingPool.new 1)
  let present := dir ++ "/ns9_present"
  let tree := dir ++ "/ns9_tree"
  let src := dir ++ "/ns9_copy_src"

  let fdBase ← io countFds
  let cycStat ← statF pool1 hooks present
  let cycLstat ← lstatF pool1 hooks present
  let cycReadDir ← readDirF pool1 hooks tree
  let cycCopy0 ← copyF pool1 hooks src (dir ++ "/ns9_copy0") 3
  let cycRm0 ← removeDirAllF pool1 hooks (dir ++ "/ns9_rmtree0")
  let cycSync0 ← syncDirF pool1 hooks (dir ++ "/ns9_sync_dir")
  let cycCopy1 ← copyF pool1 hooks src (dir ++ "/ns9_copy1") 3
  let cycRm1 ← removeDirAllF pool1 hooks (dir ++ "/ns9_rmtree1")
  let cycSync1 ← syncDirF pool1 hooks (dir ++ "/ns9_sync_dir")
  let fdAfter ← io countFds
  let hCtrl ← expectOk "NS9 fd control open" (← openReadF pool1 hooks present)
  let fdControl ← io countFds
  let _ ← closeF hCtrl
  let fdFinal ← io countFds

  let hooks2 ← io Runtime.Hooks.new
  let pool2 ← io (Runtime.BlockingPool.new 2)
  let srcA := dir ++ "/ns9_con_a"
  let srcB := dir ++ "/ns9_con_b"
  let dstA := dir ++ "/ns9_dst_a"
  let dstB := dir ++ "/ns9_dst_b"
  let tA ← Task.Async.spawn (copyF pool2 hooks2 srcA dstA 3)
  let tB ← Task.Async.spawn (copyF pool2 hooks2 srcB dstB 5)
  let concCopyA ← Task.Async.await tA
  let concCopyB ← Task.Async.await tB
  let tDirA ← Task.Async.spawn (createDirF pool2 hooks2 (dir ++ "/ns9_conc_dir_a") 0o755)
  let tDirB ← Task.Async.spawn (createDirF pool2 hooks2 (dir ++ "/ns9_conc_dir_b") 0o755)
  let concDirA ← Task.Async.await tDirA
  let concDirB ← Task.Async.await tDirB
  let tStat ← Task.Async.spawn (statF pool2 hooks2 (tree ++ "/f1"))
  let tRead ← Task.Async.spawn (readDirF pool2 hooks2 tree)
  let concStat ← Task.Async.await tStat
  let concReadDir ← Task.Async.await tRead
  let concStatM ← expectOk "NS9 conc stat" concStat
  let concReadEntries ← expectOk "NS9 conc readDir" concReadDir

  let hooksStop ← io Runtime.Hooks.new
  let pStop ← io newScriptedPool
  io (setPoolStopping pStop)
  let hooksRun ← io Runtime.Hooks.new
  let pRun ← io (Runtime.BlockingPool.new 1)
  let stopOut ← statF pStop hooksStop present
  let runOut ← statF pRun hooksRun present
  let runStatM ← expectOk "NS9 run pool stat" runOut

  io (Runtime.BlockingPool.shutdownAndWait pool1)
  io (Runtime.BlockingPool.shutdownAndWait pool2)
  io (Runtime.BlockingPool.shutdownAndWait pRun)
  io (say (recLine "NS9" [
    ("fdBase", toString fdBase), ("fdAfter", toString fdAfter),
    ("fdControl", toString fdControl), ("fdFinal", toString fdFinal),
    ("cycStat", metaOut cycStat), ("cycLstat", metaOut cycLstat),
    ("cycReadDir", dirOut cycReadDir), ("cycCopy0", natOut cycCopy0),
    ("cycRm0", unitOut cycRm0), ("cycSync0", unitOut cycSync0),
    ("cycCopy1", natOut cycCopy1), ("cycRm1", unitOut cycRm1),
    ("cycSync1", unitOut cycSync1),
    ("concCopyA", natOut concCopyA), ("concCopyB", natOut concCopyB),
    ("concDirA", unitOut concDirA), ("concDirB", unitOut concDirB),
    ("concStat", metaOut concStat), ("concStatType", metaTypeText concStatM),
    ("concStatSize", toString concStatM.size),
    ("concReadDir", dirOut concReadDir), ("concReadNames", joinNames concReadEntries),
    ("concReadCount", toString concReadEntries.size),
    ("stopOut", metaOut stopOut), ("runOut", metaOut runOut),
    ("runType", metaTypeText runStatM)]))

/-- NS10 — error mapping, message context, errno-accessor binding. -/
private def ns10Program (dir : String) : Task.Async Unit := do
  let hooks ← io Runtime.Hooks.new
  let pool ← io (Runtime.BlockingPool.new 1)
  let present := dir ++ "/ns10_present"
  let nulPath := dir ++ "/ns10_nul" ++ nulChar ++ "x"
  let pMissing := dir ++ "/ns10_missing"
  let pReg := dir ++ "/ns10_reg"
  let pExist := dir ++ "/ns10_exist"
  let pNonempty := dir ++ "/ns10_nonempty"
  let pDirTarget := dir ++ "/ns10_dir_target"
  let pLinkExists := dir ++ "/ns10_link_exists"
  let pSyncDir := dir ++ "/ns10_sync_dir"
  let pCopyDstDir := dir ++ "/ns10_copy_dst_dir"

  let positiveR ← statF pool hooks present
  let positiveM ← expectOk "NS10 positive stat" positiveR
  let statMissing ← statF pool hooks pMissing
  let lstatMissing ← lstatF pool hooks pMissing
  let metaMissing ← metadataF pool hooks pMissing
  let readDirFile ← readDirF pool hooks pReg
  let createDirExist ← createDirF pool hooks pExist 0o755
  let createDirAllFile ← createDirAllF pool hooks pReg 0o755
  let removeFileDir ← removeFileF pool hooks pDirTarget
  let removeDirNonempty ← removeDirF pool hooks pNonempty
  let removeDirAllFile ← removeDirAllF pool hooks pReg
  let renameMissing ← renameF pool hooks pMissing (dir ++ "/ns10_rename_dst")
  let linkMissing ← linkF pool hooks pMissing (dir ++ "/ns10_link_new")
  let symlinkExists ← symlinkF pool hooks "some-target" pLinkExists
  let readLinkFile ← readLinkF pool hooks pReg
  let canonicalizeMissing ← canonicalizeF pool hooks pMissing
  let chmodMissing ← chmodF pool hooks pMissing 0o600
  let syncDirFile ← syncDirF pool hooks pReg
  let copyMissingSrc ← copyF pool hooks pMissing (dir ++ "/ns10_copy_missing_dst")
  let copyDstDir ← copyF pool hooks pReg pCopyDstDir
  io (Runtime.BlockingPool.shutdownAndWait pool)

  let hooksL ← io Runtime.Hooks.new
  let pLocal ← io newScriptedPool
  let localModeCreateDir ← createDirF pLocal hooksL (dir ++ "/ns10_badmode") 0o10000
  let localChunkCopy ← copyF pLocal hooksL pReg (dir ++ "/ns10_badchunk_dst") 0
  let localNulStat ← statF pLocal hooksL nulPath
  let localNulCopySrc ← copyF pLocal hooksL nulPath (dir ++ "/ns10_nul_dst")
  let localEmptyRemoveDirAll ← removeDirAllF pLocal hooksL ""
  let localRootRemoveDirAll ← removeDirAllF pLocal hooksL "/"
  let localQueue ← io (poolQueueSize pLocal)
  io (setPoolStopping pLocal)
  let stopOutcome ← statF pLocal hooksL present

  io (say (recLine "NS10" [
    ("einval", toString einval), ("eisdir", toString eisdir), ("ebadf", toString ebadf),
    ("eio", toString eio), ("enoent", toString enoent), ("eexist", toString eexist),
    ("enotdir", toString enotdir), ("enotempty", toString enotempty),
    ("eloop", toString eloop), ("enametoolong", toString enametoolong),
    ("positive", metaOut positiveR), ("positiveType", metaTypeText positiveM),
    ("statMissing", metaOut statMissing), ("statMissingMsg", msgOf statMissing),
    ("lstatMissing", metaOut lstatMissing), ("lstatMissingMsg", msgOf lstatMissing),
    ("metaMissing", metaOut metaMissing), ("metaMissingMsg", msgOf metaMissing),
    ("readDirFile", dirOut readDirFile), ("readDirFileMsg", msgOf readDirFile),
    ("createDirExist", unitOut createDirExist), ("createDirExistMsg", msgOf createDirExist),
    ("createDirAllFile", unitOut createDirAllFile), ("createDirAllFileMsg", msgOf createDirAllFile),
    ("removeFileDir", unitOut removeFileDir), ("removeFileDirMsg", msgOf removeFileDir),
    ("removeDirNonempty", unitOut removeDirNonempty),
    ("removeDirNonemptyMsg", msgOf removeDirNonempty),
    ("removeDirAllFile", unitOut removeDirAllFile), ("removeDirAllFileMsg", msgOf removeDirAllFile),
    ("renameMissing", unitOut renameMissing), ("renameMissingMsg", msgOf renameMissing),
    ("linkMissing", unitOut linkMissing), ("linkMissingMsg", msgOf linkMissing),
    ("symlinkExists", unitOut symlinkExists), ("symlinkExistsMsg", msgOf symlinkExists),
    ("readLinkFile", strOut readLinkFile), ("readLinkFileMsg", msgOf readLinkFile),
    ("canonicalizeMissing", strOut canonicalizeMissing),
    ("canonicalizeMissingMsg", msgOf canonicalizeMissing),
    ("chmodMissing", unitOut chmodMissing), ("chmodMissingMsg", msgOf chmodMissing),
    ("syncDirFile", unitOut syncDirFile), ("syncDirFileMsg", msgOf syncDirFile),
    ("copyMissingSrc", natOut copyMissingSrc), ("copyMissingSrcMsg", msgOf copyMissingSrc),
    ("copyDstDir", natOut copyDstDir), ("copyDstDirMsg", msgOf copyDstDir),
    ("localModeCreateDir", unitOut localModeCreateDir),
    ("localModeCreateDirMsg", msgOf localModeCreateDir),
    ("localChunkCopy", natOut localChunkCopy), ("localChunkCopyMsg", msgOf localChunkCopy),
    ("localNulStat", metaOut localNulStat), ("localNulStatMsg", msgOf localNulStat),
    ("localNulCopySrc", natOut localNulCopySrc), ("localNulCopySrcMsg", msgOf localNulCopySrc),
    ("localEmptyRemoveDirAll", unitOut localEmptyRemoveDirAll),
    ("localEmptyRemoveDirAllMsg", msgOf localEmptyRemoveDirAll),
    ("localRootRemoveDirAll", unitOut localRootRemoveDirAll),
    ("localRootRemoveDirAllMsg", msgOf localRootRemoveDirAll),
    ("localQueue", toString localQueue),
    ("stopOutcome", metaOut stopOutcome)]))

private def runCase (id : String) (dir : String) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  try
    match id with
    | "NS1" => Runtime.run e (ns1Program dir)
    | "NS2" => Runtime.run e (ns2Program dir)
    | "NS3" => Runtime.run e (ns3Program dir)
    | "NS4" => Runtime.run e (ns4Program dir)
    | "NS5" => Runtime.run e (ns5Program dir)
    | "NS6" => Runtime.run e (ns6Program dir)
    | "NS7" => Runtime.run e (ns7Program dir)
    | "NS8" => Runtime.run e (ns8Program dir)
    | "NS9" => Runtime.run e (ns9Program dir)
    | "NS10" => Runtime.run e (ns10Program dir)
    | _ => throw (IO.userError s!"usage: filesystem-namespace-contract NS1..NS10 <dir>")
    pure 0
  catch err =>
    IO.eprintln s!"filesystem-namespace-contract: scenario observation failed: {oneLine (toString err)}"
    IO.Process.exit 3

end FilesystemNamespaceContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id, dir] => FilesystemNamespaceContract.runCase id dir
  | _ =>
      IO.eprintln "usage: filesystem-namespace-contract NS1..NS10 <dir>"
      pure 2

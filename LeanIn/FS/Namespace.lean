module

public import LeanIn.FS.File
public import LeanIn.FS.Error
public import LeanIn.Runtime.Blocking
public import LeanIn.Task.Error
public import LeanInCore.Native.FileCore

public section
/-!
# Asynchronous filesystem namespace operations

The public path-based namespace surface over the #322 regular-file core and a caller-owned
`LeanIn.Runtime.BlockingPool`/`Runtime.Hooks`. `import LeanIn.FS.Namespace` is opt-in: `LeanIn.lean` does not
re-export it. Types (`FileType`, `Metadata`, `FsError`) and the `File` handle come from `LeanIn.FS.File`; this
module adds `DirEntry` and the namespace functions.

Every function validates its arguments locally (NUL paths, modes at most `0o7777`, copy chunk bounds,
`createDirAll`/`removeDirAll` empty/root refusals) before any pool submission, submits exactly one job per
syscall to the caller's pool, registers a `Hooks` liveness witness, converts a stopping-pool submission refusal
into a delivered `.runtime` carrying the pool message verbatim, and maps a negative native `-errno` through
`FsError.native`. Recursive/chunked operations (`createDirAll`, `removeDirAll`, `copy`) are Lean compositions
of those single-job steps, each admitted and settled independently, with cancellation checkpoints between
steps; no rollback of completed steps or partial bytes, and no global or runtime-owned pool.

Directory listings are snapshots assembled inside one job: the native opaque `DIR*` handle is opened, read and
`closedir`-ed inside that job on every path and never exposed to callers. `DirEntry.fileType` is `some` when the
entry's `d_type` maps to file/directory/symlink/other and `none` for `DT_UNKNOWN`; callers needing authoritative
metadata call `lstat`. `removeDirAll` is narrow and safe: it refuses an empty path and any path solely of `/`,
never follows a symlink at any level (a top-level or nested symlink is unlinked as a link, its target
untouched), refuses a non-directory non-symlink top target with `ENOTDIR` without removing it, stops at the
first error and does not roll back. It is path-based, so concurrent mutation of the tree (for example swapping
a directory for a symlink between steps) can escape the intended tree; the caller needs exclusive control. `copy`
is explicit, bytes-only and non-atomic; it loops `File.readAt`/`File.writeAllAt` in chunks, closes both handles
on every non-cancelled path with destination-then-source close precedence, and does not copy mode, timestamps,
owner or xattrs.

**Awaitability.** Every function is a `task-op` (`Task.EAsync`): await with `Machine.awaitOp push` or
`Task.Async.await`; none adds an `Awaitable` instance or a machine-direct classifier row.
-/

namespace LeanIn.FS

/-- One directory entry from a `readDir` snapshot: its name and, when the filesystem reported one, its kind
(`none` when `d_type` is `DT_UNKNOWN`; call `lstat` for authoritative metadata). -/
structure DirEntry where
  name : String
  fileType : Option FileType
  deriving Repr, BEq

private def hasNul (s : String) : Bool :=
  s.toList.any (fun c => c == Char.ofNat 0)

private def maxChunk : Nat := 2147483647

private def nulError (op detail : String) : FsError :=
  FsError.invalidArgument s!"{op}: {detail} contains a NUL byte"

private def ioErrorMessage : IO.Error → String
  | .userError message => message
  | other => toString other

private def failNow {α : Type} (e : FsError) : LeanIn.Task.EAsync FsError α :=
  LeanIn.Task.EAsync.fail e

/-- Wrap an `EAsync` so its failure is delivered as a value rather than short-circuiting the composition. -/
private def attempt {α : Type} (a : LeanIn.Task.EAsync FsError α) :
    LeanIn.Task.EAsync FsError (Except FsError α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- Submit one job to the caller's pool: register a `Hooks` liveness witness, convert a stopping-pool
submission refusal into a delivered `.runtime` preserving the pool message, catch job exceptions as
`.runtime`, and deliver the outcome through `ctx.resumeShared` as a token-stamped deferred item. -/
private def job {α : Type} (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (act : IO (Except FsError α)) : LeanIn.Task.EAsync FsError α :=
  ⟨fun k ctx => do
     let done ← IO.Promise.new (α := Unit)
     hooks.add ctx.cancel ((done.result?).map (fun _ => ()) (sync := true))
     try
       pool.submit (do
         let outcome : Except FsError α ←
           try act catch e => pure (.error (.runtime (ioErrorMessage e)))
         done.resolve ()
         ctx.resumeShared (LeanIn.Task.Item.ofDeferred ctx (k outcome)))
     catch e =>
       done.resolve ()
       k (.error (.runtime (ioErrorMessage e))) ctx⟩

/-- Cancellation checkpoint for composed operations: fails `.runtime` naming the operation when the awaiting
computation's cancel token is set. -/
private def checkCancelled (op : String) : LeanIn.Task.EAsync FsError Unit :=
  ⟨fun k ctx => do
     if ← ctx.cancel.isSet then
       k (.error (.runtime s!"LeanIn.FS.{op}: awaiting computation cancelled")) ctx
     else
       k (.ok ()) ctx⟩

private def modeCheck (op : String) (mode : Nat) : Except FsError UInt32 :=
  if mode > 0o7777 then
    .error (FsError.invalidArgument s!"{op}: mode {mode} is above 0o7777")
  else
    .ok (UInt32.ofNat mode)

private def decodeMetadata (raw : LeanInCore.Native.FileCore.StatRecord) : Metadata :=
  { fileType :=
      match raw.typeTag with
      | 0 => .file
      | 1 => .directory
      | 2 => .symlink
      | _ => .other
    size := raw.size
    mode := raw.mode
    inode := raw.inode
    device := raw.device
    modifiedSec := raw.modifiedSec
    modifiedNsec := raw.modifiedNsec }

private def word (b : ByteArray) (off : Nat) : UInt64 :=
  let byte (i : Nat) : UInt64 := (b[off + i]!).toNat.toUInt64
  byte 0 ||| (byte 1 <<< 8) ||| (byte 2 <<< 16) ||| (byte 3 <<< 24) |||
    (byte 4 <<< 32) ||| (byte 5 <<< 40) ||| (byte 6 <<< 48) ||| (byte 7 <<< 56)

private def decodeUtf8 (op what : String) (bytes : ByteArray) : Except FsError String :=
  match String.fromUTF8? bytes with
  | some s => .ok s
  | none => .error (FsError.invalidArgument s!"{op}: {what} is not valid UTF-8")

private def decodeDirEntry (op : String) (b : ByteArray) : Except FsError DirEntry :=
  let tag := word b 0
  let len := (word b 8).toNat
  match decodeUtf8 op "directory entry name" (b.extract 16 (min (16 + len) b.size)) with
  | .error e => .error e
  | .ok name =>
      let fileType? : Option FileType :=
        match tag with
        | 0 => some .file
        | 1 => some .directory
        | 2 => some .symlink
        | 3 => some .other
        | _ => none
      .ok { name := name, fileType := fileType? }

/-- One directory-listing loop inside a single job; closes the `DIR*` handle on every path. -/
private partial def readDirLoop (op : String) (handle : Int64) (acc : Array DirEntry) :
    IO (Except FsError (Array DirEntry)) := do
  let out : ByteArray := ByteArray.mk (Array.replicate 272 (0 : UInt8))
  let r ← LeanInCore.Native.FileCore.fileDirNext handle out
  if r < 0 then
    let e ← FsError.native (-r).toInt32 op
    let _ ← LeanInCore.Native.FileCore.fileDirClose handle
    return .error e
  else if r == 0 then
    let c ← LeanInCore.Native.FileCore.fileDirClose handle
    if c < 0 then
      let e ← FsError.native (-c).toInt32 op
      return .error e
    else
      return .ok acc
  else
    match decodeDirEntry op out with
    | .error e =>
        let _ ← LeanInCore.Native.FileCore.fileDirClose handle
        return .error e
    | .ok entry =>
        readDirLoop op handle (acc.push entry)

private def readDirRaw (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : String) (op : String) : LeanIn.Task.EAsync FsError (Array DirEntry) :=
  job pool hooks (do
    let h ← LeanInCore.Native.FileCore.fileDirOpen path
    if h < 0 then
      let e ← FsError.native (-h).toInt32 op
      return .error e
    else
      try
        readDirLoop op h #[]
      catch e =>
        let _ ← LeanInCore.Native.FileCore.fileDirClose h
        return .error (.runtime (ioErrorMessage e)))

private def statMeta (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : String) (follow : Bool) (op : String) : LeanIn.Task.EAsync FsError Metadata :=
  if hasNul path then
    failNow (nulError op "path")
  else
    job pool hooks (do
      let out : ByteArray := ByteArray.mk (Array.replicate 64 (0 : UInt8))
      let r ← LeanInCore.Native.FileCore.fileStat path follow out
      if r < 0 then
        let e ← FsError.native (-r).toInt32 op
        return .error e
      else
        return .ok (decodeMetadata (LeanInCore.Native.FileCore.decodeStat out)))

/-- **Metadata following symlinks** with one `stat` job; a dangling symlink fails `.os ENOENT`. -/
def stat (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError Metadata :=
  statMeta pool hooks path true "stat"

/-- **Metadata of the link itself** with one `lstat` job; a symlink reports `.symlink` and need not resolve. -/
def lstat (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError Metadata :=
  statMeta pool hooks path false "lstat"

/-- Alias for `stat`: metadata following symlinks. -/
def metadata (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError Metadata :=
  stat pool hooks path

/-- **Directory snapshot** with one job: opens the directory, reads every entry excluding `.` and `..`,
`closedir`s inside the job, and returns the entries in unspecified order. A non-directory fails `.os ENOTDIR`,
a missing path `.os ENOENT`. -/
def readDir (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError (Array DirEntry) :=
  if hasNul path then
    failNow (nulError "readDir" "path")
  else
    readDirRaw pool hooks path "readDir"

private def mkdirJob (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : String) (mode : UInt32) (op : String) : LeanIn.Task.EAsync FsError Unit :=
  job pool hooks (do
    let r ← LeanInCore.Native.FileCore.fileMkdir path mode
    if r < 0 then
      let e ← FsError.native (-r).toInt32 op
      return .error e
    else
      return .ok ())

/-- **Create one directory** with one `mkdir` job. `mode` must be at most `0o7777`; the process umask still
applies. Existing paths fail from the OS (`EEXIST`, `ENOENT`, `ENOTDIR`, ...). -/
def createDir (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String)
    (mode : Nat := 0o755) : LeanIn.Task.EAsync FsError Unit :=
  if hasNul path then
    failNow (nulError "createDir" "path")
  else
    match modeCheck "createDir" mode with
    | .error e => failNow e
    | .ok m => mkdirJob pool hooks path m "createDir"

private def buildPrefixes (absolute : Bool) (components : List String) : List String :=
  let rec go (cur : String) (first : Bool) (rest : List String) : List String :=
    match rest with
    | [] => []
    | c :: cs =>
        let next :=
          if first then (if absolute then "/" ++ c else c)
          else if cur == "/" then "/" ++ c
          else cur ++ "/" ++ c
        next :: go next false cs
  go "" true components

private partial def createDirAllPrefixes (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (mode : UInt32) (prefixes : List String) :
    LeanIn.Task.EAsync FsError Unit := do
  match prefixes with
  | [] => pure ()
  | p :: rest =>
      checkCancelled "createDirAll"
      let r ← attempt (mkdirJob pool hooks p mode "createDirAll")
      match r with
      | .ok () => createDirAllPrefixes pool hooks mode rest
      | .error e =>
          match e with
          | .os errno _ =>
              if errno == LeanInCore.Native.FileCore.errnoEexist 0 then
                let st ← attempt (statMeta pool hooks p false "createDirAll")
                match st with
                | .ok md =>
                    if md.fileType == .directory then
                      createDirAllPrefixes pool hooks mode rest
                    else if rest.isEmpty then
                      throw (.os (LeanInCore.Native.FileCore.errnoEexist 0)
                        "createDirAll: path exists and is not a directory")
                    else
                      throw (.os (LeanInCore.Native.FileCore.errnoEnotdir 0)
                        "createDirAll: path component is not a directory")
                | .error le => throw le
              else
                throw e
          | _ => throw e

private def createDirAllRun (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : String) (mode : UInt32) : LeanIn.Task.EAsync FsError Unit :=
  let components := (path.splitOn "/").filter (fun c => !c.isEmpty)
  if components.isEmpty then
    -- A path consisting only of `/` is the root: check it is a directory and succeed.
    do
      checkCancelled "createDirAll"
      let st ← attempt (statMeta pool hooks path false "createDirAll")
      match st with
      | .error e => throw e
      | .ok md =>
          if md.fileType == .directory then pure ()
          else
            throw (.os (LeanInCore.Native.FileCore.errnoEexist 0)
              "createDirAll: path exists and is not a directory")
  else
    createDirAllPrefixes pool hooks mode (buildPrefixes (path.startsWith "/") components)

/-- **Create a directory and missing parents.** Refuses an empty path and invalid mode locally; calls `mkdir`
once per slash-separated prefix (leading `/` preserved, repeated `/` skipped, `.`/`..` passed to the kernel).
An existing directory prefix is accepted unchanged via `lstat`; an existing non-directory fails `.os EEXIST`
(`"createDirAll: path exists and is not a directory"`) when it is the final component, and `.os ENOTDIR`
(`"createDirAll: path component is not a directory"`) when components follow it. Other errors stop at the
first failure. `"/"` checks
that the root is a directory and succeeds. Cancellation checkpoints run between components; created prefixes
may remain. -/
def createDirAll (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String)
    (mode : Nat := 0o755) : LeanIn.Task.EAsync FsError Unit :=
  if hasNul path then
    failNow (nulError "createDirAll" "path")
  else if path.isEmpty then
    failNow (FsError.invalidArgument "createDirAll: path is empty")
  else
    match modeCheck "createDirAll" mode with
    | .error e => failNow e
    | .ok m => createDirAllRun pool hooks path m

private def unlinkJob (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : String) (op : String) : LeanIn.Task.EAsync FsError Unit :=
  job pool hooks (do
    let r ← LeanInCore.Native.FileCore.fileUnlink path
    if r < 0 then
      let e ← FsError.native (-r).toInt32 op
      return .error e
    else
      return .ok ())

private def rmdirJob (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : String) (op : String) : LeanIn.Task.EAsync FsError Unit :=
  job pool hooks (do
    let r ← LeanInCore.Native.FileCore.fileRmdir path
    if r < 0 then
      let e ← FsError.native (-r).toInt32 op
      return .error e
    else
      return .ok ())

/-- **Remove one file or symlink** with one `unlink` job; a directory fails `.os EISDIR`, a symlink removes the
link itself. -/
def removeFile (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError Unit :=
  if hasNul path then
    failNow (nulError "removeFile" "path")
  else
    unlinkJob pool hooks path "removeFile"

/-- **Remove one empty directory** with one `rmdir` job; non-directory fails `.os ENOTDIR`, non-empty fails
`.os ENOTEMPTY`, and the root is passed to the OS. Never recursive, never follows symlinks. -/
def removeDir (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError Unit :=
  if hasNul path then
    failNow (nulError "removeDir" "path")
  else
    rmdirJob pool hooks path "removeDir"

private def isOnlySlashes (s : String) : Bool :=
  !s.isEmpty && s.toList.all (fun c => c == '/')

private def stripTrailingSlashes (s : String) : String :=
  let rec drop (rev : List Char) : List Char :=
    match rev with
    | '/' :: rest => drop rest
    | _ => rev
  String.ofList (drop s.toList.reverse).reverse

private def joinPath (dir name : String) : String :=
  if dir.endsWith "/" then dir ++ name else dir ++ "/" ++ name

mutual
private partial def removeDirAllChildren (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (dir : String) (entries : Array DirEntry) (i : Nat) :
    LeanIn.Task.EAsync FsError Unit := do
  if i >= entries.size then
    checkCancelled "removeDirAll"
    rmdirJob pool hooks dir "removeDirAll"
  else
    match entries[i]? with
    | none =>
        checkCancelled "removeDirAll"
        rmdirJob pool hooks dir "removeDirAll"
    | some entry =>
        let child := joinPath dir entry.name
        checkCancelled "removeDirAll"
        let st ← attempt (statMeta pool hooks child false "removeDirAll")
        match st with
        | .error e => throw e
        | .ok md =>
            match md.fileType with
            | .symlink =>
                checkCancelled "removeDirAll"
                unlinkJob pool hooks child "removeDirAll"
                removeDirAllChildren pool hooks dir entries (i + 1)
            | .directory =>
                removeDirAllTree pool hooks child
                removeDirAllChildren pool hooks dir entries (i + 1)
            | _ =>
                checkCancelled "removeDirAll"
                unlinkJob pool hooks child "removeDirAll"
                removeDirAllChildren pool hooks dir entries (i + 1)

private partial def removeDirAllTree (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (dir : String) : LeanIn.Task.EAsync FsError Unit := do
  checkCancelled "removeDirAll"
  let entries ← attempt (readDirRaw pool hooks dir "removeDirAll")
  match entries with
  | .error e => throw e
  | .ok arr => removeDirAllChildren pool hooks dir arr 0
end

private def removeDirAllRun (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (path : String) : LeanIn.Task.EAsync FsError Unit := do
  checkCancelled "removeDirAll"
  let st ← attempt (statMeta pool hooks path false "removeDirAll")
  match st with
  | .error e => throw e
  | .ok md =>
      match md.fileType with
      | .directory => removeDirAllTree pool hooks path
      | .symlink =>
          checkCancelled "removeDirAll"
          unlinkJob pool hooks path "removeDirAll"
      | _ =>
          throw (.os (LeanInCore.Native.FileCore.errnoEnotdir 0)
            "removeDirAll: path exists and is not a directory")

/-- **Recursively remove a directory tree, narrowly and safely.** Refuses an empty path and any path consisting
solely of `/` locally `.os EINVAL`. The top target is inspected with `lstat`: missing fails `.os ENOENT`; a
symlink is unlinked as a link only (its target untouched); a non-directory non-symlink fails `.os ENOTDIR` with
no removal; a directory is walked with `lstat`/`readDir`/`unlink`/`rmdir`, and no symlink at any level is ever
followed (links are unlinked). Stops at the first error, never rolls back, and has cancellation checkpoints
before each step. Path-based with no `openat` handles, so concurrent tree mutation can escape the tree; use only
on a path under exclusive control. -/
def removeDirAll (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError Unit :=
  if hasNul path then
    failNow (nulError "removeDirAll" "path")
  else if path.isEmpty then
    failNow (FsError.invalidArgument "removeDirAll: path is empty")
  else if isOnlySlashes path then
    failNow (FsError.invalidArgument "removeDirAll: refusing to remove the root path")
  else
    removeDirAllRun pool hooks (stripTrailingSlashes path)

/-- **Rename a path** with one `rename` job; OS semantics including replace and `EXDEV`. Both paths are
NUL-checked locally. -/
def rename (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (oldPath newPath : String) :
    LeanIn.Task.EAsync FsError Unit :=
  if hasNul oldPath then
    failNow (nulError "rename" "old path")
  else if hasNul newPath then
    failNow (nulError "rename" "new path")
  else
    job pool hooks (do
      let r ← LeanInCore.Native.FileCore.fileRename oldPath newPath
      if r < 0 then
        let e ← FsError.native (-r).toInt32 "rename"
        return .error e
      else
        return .ok ())

/-- **Create a hard link** with one `link(2)` job; both paths are NUL-checked locally and the OS supplies
cross-device/target-exists errors and Linux source-symlink semantics. -/
def link (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (existingPath newPath : String) : LeanIn.Task.EAsync FsError Unit :=
  if hasNul existingPath then
    failNow (nulError "link" "existing path")
  else if hasNul newPath then
    failNow (nulError "link" "new path")
  else
    job pool hooks (do
      let r ← LeanInCore.Native.FileCore.fileLink existingPath newPath
      if r < 0 then
        let e ← FsError.native (-r).toInt32 "link"
        return .error e
      else
        return .ok ())

/-- **Create a symbolic link** with one `symlink(2)` job; `target` is not resolved or checked and may be
relative or dangling. Both strings are NUL-checked locally. -/
def symlink (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (target linkPath : String) : LeanIn.Task.EAsync FsError Unit :=
  if hasNul target then
    failNow (nulError "symlink" "target")
  else if hasNul linkPath then
    failNow (nulError "symlink" "link path")
  else
    job pool hooks (do
      let r ← LeanInCore.Native.FileCore.fileSymlink target linkPath
      if r < 0 then
        let e ← FsError.native (-r).toInt32 "symlink"
        return .error e
      else
        return .ok ())

/-- **Read a symbolic link target** with one job: tries a 4096-byte buffer and grows to 65536 bytes inside the
same job when the native call reports it too small; beyond 65536 bytes returns `.os ENAMETOOLONG`. Returns the
raw target string; a non-symlink fails `.os EINVAL` from the OS. -/
def readLink (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError String :=
  if hasNul path then
    failNow (nulError "readLink" "path")
  else
    job pool hooks (do
      let attemptRead (size : Nat) : IO (Except FsError (Option String)) := do
        let buf : ByteArray := ByteArray.mk (Array.replicate size (0 : UInt8))
        let r ← LeanInCore.Native.FileCore.fileReadLink path buf
        if r < 0 then
          let errno := (-r).toInt32
          if errno == LeanInCore.Native.FileCore.errnoEnametoolong 0 then
            return .ok none
          else
            let e ← FsError.native errno "readLink"
            return .error e
        else
          let n := r.toNatClampNeg
          match decodeUtf8 "readLink" "link target" (buf.extract 0 (min n buf.size)) with
          | .error e => return .error e
          | .ok s => return .ok (some s)
      match ← attemptRead 4096 with
      | .error e => return .error e
      | .ok (some s) => return .ok s
      | .ok none =>
          match ← attemptRead 65536 with
          | .error e => return .error e
          | .ok (some s) => return .ok s
          | .ok none =>
              return .error (.os (LeanInCore.Native.FileCore.errnoEnametoolong 0)
                "readLink: link target too long for 65536-byte buffer"))

/-- **Canonicalize a path** with one job: native `realpath` (the path must exist; no `-m`), growing from 4096 to
65536 bytes on a too-small buffer; returns the absolute canonical path or `.os` (`ENOENT`, `ELOOP`, ...). -/
def canonicalize (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError String :=
  if hasNul path then
    failNow (nulError "canonicalize" "path")
  else
    job pool hooks (do
      let attemptResolve (size : Nat) : IO (Except FsError (Option String)) := do
        let buf : ByteArray := ByteArray.mk (Array.replicate size (0 : UInt8))
        let r ← LeanInCore.Native.FileCore.fileRealpath path buf
        if r < 0 then
          let errno := (-r).toInt32
          if errno == LeanInCore.Native.FileCore.errnoEnametoolong 0 then
            return .ok none
          else
            let e ← FsError.native errno "canonicalize"
            return .error e
        else
          let n := r.toNatClampNeg
          match decodeUtf8 "canonicalize" "canonical path" (buf.extract 0 (min n buf.size)) with
          | .error e => return .error e
          | .ok s => return .ok (some s)
      match ← attemptResolve 4096 with
      | .error e => return .error e
      | .ok (some s) => return .ok s
      | .ok none =>
          match ← attemptResolve 65536 with
          | .error e => return .error e
          | .ok (some s) => return .ok s
          | .ok none =>
              return .error (.os (LeanInCore.Native.FileCore.errnoEnametoolong 0)
                "canonicalize: canonical path too long for 65536-byte buffer"))

/-- **Change a path's mode** with one `chmod` job (follows symlinks as the OS does); `mode` must be at most
`0o7777`, validated locally. -/
def chmod (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String)
    (mode : Nat) : LeanIn.Task.EAsync FsError Unit :=
  if hasNul path then
    failNow (nulError "chmod" "path")
  else
    match modeCheck "chmod" mode with
    | .error e => failNow e
    | .ok m =>
        job pool hooks (do
          let r ← LeanInCore.Native.FileCore.fileChmod path m
          if r < 0 then
            let e ← FsError.native (-r).toInt32 "chmod"
            return .error e
          else
            return .ok ())

/-- **Make a directory's entries durable** with one job: opens `path` as a directory, `fsync`s it retrying
`EINTR`, closes it once, and reports an fsync error first, else a close error, else succeeds. Filesystems
without directory `fsync` report `.os` rather than hiding it. -/
def syncDir (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String) :
    LeanIn.Task.EAsync FsError Unit :=
  if hasNul path then
    failNow (nulError "syncDir" "path")
  else
    job pool hooks (do
      let r ← LeanInCore.Native.FileCore.fileSyncDir path
      if r < 0 then
        let e ← FsError.native (-r).toInt32 "syncDir"
        return .error e
      else
        return .ok ())

private def closeBestEffort (f : File) : LeanIn.Task.EAsync FsError Unit := do
  let _ ← attempt (File.close f)
  pure ()

private def closeAfterSuccess (dst src : File) : LeanIn.Task.EAsync FsError Unit := do
  let dc ← attempt (File.close dst)
  match dc with
  | .error e =>
      closeBestEffort src
      throw e
  | .ok () =>
      let sc ← attempt (File.close src)
      match sc with
      | .error e => throw e
      | .ok () => pure ()

private partial def copyLoop (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks)
    (src dst : File) (chunk : Nat) (offset : UInt64) (total : Nat) :
    LeanIn.Task.EAsync FsError Nat := do
  let cp ← attempt (checkCancelled "copy")
  match cp with
  | .error e =>
      closeBestEffort dst
      closeBestEffort src
      throw e
  | .ok () =>
      let rr ← attempt (File.readAt src offset chunk)
      match rr with
      | .error e =>
          closeBestEffort dst
          closeBestEffort src
          throw e
      | .ok none =>
          closeAfterSuccess dst src
          pure total
      | .ok (some bytes) =>
          let wr ← attempt (File.writeAllAt dst offset bytes chunk)
          match wr with
          | .error e =>
              closeBestEffort dst
              closeBestEffort src
              throw e
          | .ok res =>
              match res.failure? with
              | some e =>
                  closeBestEffort dst
                  closeBestEffort src
                  throw e
              | none =>
                  copyLoop pool hooks src dst chunk
                    (offset + UInt64.ofNat res.written) (total + res.written)

/-- **Copy bytes from `src` to `dst`**, returning the byte count. Explicit, bytes-only and non-atomic: opens
`src` read-only then `dst` write+create+truncate (default mode `0o644`), loops `File.readAt`/`File.writeAllAt`
over chunks (`chunk` in `1..2^31-1`, default 1 MiB), and closes destination then source on every non-cancelled
path (success-path close errors are reported destination first; prior open/data errors are not masked). Local
validation runs chunk then source/destination NUL checks before any open; a source-open failure leaves no
destination. Cancellation is checked before each chunk, closing both handles best effort and returning `.runtime
"LeanIn.FS.copy: awaiting computation cancelled"`; ordinary await cancellation that skips a continuation leaves
descriptors until process exit (same documented best-effort limit as `File.open`). A failure leaves a partial
destination; copy to a temporary path and `rename` + `syncDir` for replace-in-place. `src == dst` is outside
the contract. No mode/timestamps/owner/xattrs are copied and no `sendfile`/`copy_file_range` is used.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def copy (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (src dst : String)
    (chunk : Nat := 1048576) : LeanIn.Task.EAsync FsError Nat :=
  if chunk < 1 || chunk > maxChunk then
    failNow (FsError.invalidArgument "copy: chunk must be in 1..2^31-1")
  else if hasNul src then
    failNow (nulError "copy" "source path")
  else if hasNul dst then
    failNow (nulError "copy" "destination path")
  else
    do
      let s ← File.«open» pool hooks src { read := true }
      let dr ← attempt (File.«open» pool hooks dst
        { write := true, create := true, truncate := true })
      match dr with
      | .error e =>
          closeBestEffort s
          throw e
      | .ok d =>
          copyLoop pool hooks s d chunk 0 0

end LeanIn.FS

end

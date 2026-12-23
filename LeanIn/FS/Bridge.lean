module

public import LeanIn.Runtime.Blocking
public import LeanIn.Task.Error
public import LeanIn.FS.Error
public import LeanInCore.Native.FileCore

public section
/-!
# Filesystem handle bridge

The private handle representation, admission/close state machine, job dispatch, option/flag mapping and
native-error mapping behind `LeanIn.FS.File`. `File` is opaque to callers: its representation is a private
spec around `FileImpl`, a mutex-guarded `FileState` plus the caller-owned `BlockingPool` and `Runtime.Hooks`
captured at `open`.

**Admission and settlement.** Every operation checks the handle under the mutex, refuses `.closed` when the
phase is closing/closed, validates its arguments and access locally, and either returns a no-job result (empty
input) or increments `pending` and releases the lock before submitting one pool job. The job action — never the
caller continuation — runs the syscall, reacquires the handle lock, records the result and decrements
`pending`; if `pending` reaches zero while the phase is closing and no close has been claimed, that settling
job claims the single close transition and performs the one native `close` on the pool thread. Cancelling the
awaiting computation skips its continuation but still lets the admitted job settle `pending` and close waiters.

**Close-once.** The first `close` moves the phase to closing, creates the one shared
`Task.Join (Except FsError Unit)` cell and either submits the single close job (when `pending == 0`) or leaves
the close to the last settling job (when `pending > 0`). Concurrent and repeated closes observe the stored
outcome without another submission or native `close`; a close failure is reported to all waiters and the
handle is closed regardless. `isClosed` is a lock-guarded read true once closing starts.

**Pool-stopping refusal.** A stopping pool refuses `BlockingPool.submit` with
`"BlockingPool.submit: the pool is shutting down"`. The bridge converts every such refusal into a delivered
value: an operation returns `.runtime` with the pool message and decrements its admitted `pending` (claiming
the pending close with the same `.runtime` outcome if it was the last pending operation and a close was
waiting), and a pending-zero close stores `.runtime` as the close outcome, marks the handle closed and
resolves the shared cell — running no syscall in either case. The descriptor of a handle whose close was
refused because the pool stopped is not closed by Lean and is reclaimed at process exit; callers close handles
before shutting the pool down.

**Cancellation.** `open` checks the awaiting computation's cancel token after creating a descriptor and, when
cancelled, closes it once before delivery (best effort; a cancellation racing after that check can leave the
descriptor until process exit). Other operations rely on the runtime's deferred-item token stamping.

**Input payload isolation.** A read's fresh output buffer is allocated per job. A write or append input
`ByteArray` is copied into a fresh job-owned `ByteArray` at admission (a correctness cost recorded here and
in the design decision note) because `BlockingPool.submit` does not mark a captured payload multi-threaded
before publishing it to a worker; the job then touches only its own copy. The path string captured by `open`
is an immutable Lean `String` under the existing blocking-pool immutable-payload assumption.
-/

namespace LeanIn.FS.Bridge

private inductive AccessMode where
  | readOnly
  | writeOnly
  | readWrite
  deriving BEq, Inhabited

private inductive Phase where
  | «open»
  | closing
  | closed
  deriving BEq, Inhabited

private structure FileState where
  fd : UInt32
  access : AccessMode
  append : Bool
  phase : Phase := .«open»
  pending : Nat := 0
  closeCell? : Option (LeanIn.Task.Join (Except FsError Unit)) := none
  closeResult? : Option (Except FsError Unit) := none
  closeClaimed : Bool := false

private structure FileImpl where
  state : Std.Mutex FileState
  pool : LeanIn.Runtime.BlockingPool
  hooks : LeanIn.Runtime.Hooks

private structure FileSpec where
  ty : Type
  ofImpl : FileImpl → ty
  toImpl : ty → FileImpl

private def fileSpecImpl : FileSpec where
  ty := FileImpl
  ofImpl := id
  toImpl := id

private opaque fileSpec : FileSpec := fileSpecImpl

/-- **An open regular-file handle.** Opaque to callers: no public constructor or eliminator reaches the mutex
state, the descriptor, the pool or the hooks behind it. -/
def FileHandle : Type := fileSpec.ty

private def ofImpl (i : FileImpl) : FileHandle := fileSpec.ofImpl i

private def toImpl (h : FileHandle) : FileImpl := fileSpec.toImpl h

/-- The decoded fields of the fixed `fstat` record. -/
abbrev RawMetadata := LeanInCore.Native.FileCore.StatRecord

/-- Whether a string carries a NUL byte, which a C path string cannot represent. -/
def hasNul (s : String) : Bool :=
  s.toList.any (fun c => c == Char.ofNat 0)

/-- The upper bound shared by offsets, lengths and `offset + size`: `2^63 - 1`. -/
private def maxOffset : Nat := 9223372036854775807

/-- The upper bound of `maxBytes` and `chunk`: `2^31 - 1`. -/
private def maxChunk : Nat := 2147483647

/-- Extract the message of an `IO.Error` refusal, preserving the pool's `userError` message verbatim. -/
private def ioErrorMessage : IO.Error → String
  | .userError message => message
  | other => toString other

/-- Map a positive native errno to `.os errno "context: message"`. -/
private def osError (errno : Int32) (context : String) : IO FsError :=
  FsError.native errno context

/-- Validate abstract open options and map them to the native access/opts/mode triple. Application order is:
at least one access, create/createNew/truncate needing write or append, mode at most `0o7777`. `createNew`
ignores `create` and `truncate` when it sets the native exclusive flags. -/
def openRequest (read write append truncate create createNew : Bool) (mode : Nat) :
    Except FsError (UInt32 × UInt32 × UInt32) :=
  if !(read || write || append) then
    .error (FsError.invalidArgument "File.open: no access requested; set read, write, or append")
  else if create && !(write || append) then
    .error (FsError.invalidArgument "File.open: create requires write or append access")
  else if createNew && !(write || append) then
    .error (FsError.invalidArgument "File.open: createNew requires write or append access")
  else if truncate && !(write || append) then
    .error (FsError.invalidArgument "File.open: truncate requires write or append access")
  else if mode > 0o7777 then
    .error (FsError.invalidArgument s!"File.open: mode {mode} is above 0o7777")
  else
    let access : UInt32 :=
      if append then (if read then 2 else 1)
      else if read && write then 2
      else if write then 1
      else 0
    let opts : UInt32 :=
      (if append then 1 else 0) +
      (if createNew then 6
       else (if create then 2 else 0) + (if truncate then 8 else 0))
    .ok (access, opts, UInt32.ofNat mode)

/-- Resolve `open` with the abstract access/opts/mode triple, mapping native failures and the non-regular
refusals to `FsError`. A cancelled await closes a just-created descriptor once before returning. -/
def openFile (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String)
    (access opts mode : UInt32) : LeanIn.Task.EAsync FsError FileHandle :=
  ⟨fun k ctx => do
     if hasNul path then
       k (.error (FsError.invalidArgument
         "File.open: path contains a NUL byte; pass a NUL-free UTF-8 path")) ctx
     else
       let done ← IO.Promise.new (α := Unit)
       hooks.add ctx.cancel ((done.result?).map (fun _ => ()) (sync := true))
       let accessMode : AccessMode :=
         if access == 0 then .readOnly else if access == 1 then .writeOnly else .readWrite
       let appendFlag : Bool := opts % 2 == 1
       let act : IO (Except FsError FileHandle) := do
         let r ← LeanInCore.Native.FileCore.fileOpen path access opts mode
         if r < 0 then
           let errno := (-r).toInt32
           if errno == LeanInCore.Native.FileCore.errnoEisdir 0 then
             return .error (.os errno "opened path is a directory; directories are not File handles")
           else if errno == LeanInCore.Native.FileCore.errnoEinval 0 then
             return .error (.os errno "opened path is not a regular file")
           else
             let e ← osError errno "File.open"
             return .error e
         else
           let fd : UInt32 := UInt32.ofNat r.toNatClampNeg
           if ← ctx.cancel.isSet then
             let _ ← LeanInCore.Native.FileCore.fileClose fd
             return .error (.runtime "File.open: awaiting computation cancelled")
           else
             let state ← Std.Mutex.new ({ fd := fd, access := accessMode, append := appendFlag } : FileState)
             return .ok (ofImpl ⟨state, pool, hooks⟩)
       try
         pool.submit (do
           let outcome : Except FsError FileHandle ←
             try act catch e => pure (.error (.runtime (ioErrorMessage e)))
           done.resolve ()
           ctx.resumeShared (LeanIn.Task.Item.ofDeferred ctx (k outcome)))
       catch e =>
         done.resolve ()
         k (.error (.runtime (ioErrorMessage e))) ctx
  ⟩

/-- Decrement the pending count on a settled job; when this was the last pending job of a closing handle and
no close has been claimed, return the descriptor and shared close cell for this job to close. -/
private def settlePending (impl : FileImpl) :
    IO (Option (UInt32 × LeanIn.Task.Join (Except FsError Unit))) :=
  impl.state.atomically do
    let st ← get
    let pending' := if st.pending > 0 then st.pending - 1 else 0
    if pending' == 0 && st.phase == .closing && !st.closeClaimed then
      set { st with pending := pending', closeClaimed := true }
      match st.closeCell? with
      | some cell => return some (st.fd, cell)
      | none => return none
    else
      set { st with pending := pending' }
      return none

/-- Record a performed close attempt's outcome and mark the handle closed, returning the shared cell. -/
private def completeClose (impl : FileImpl) (outcome : Except FsError Unit) :
    IO (Option (LeanIn.Task.Join (Except FsError Unit))) :=
  impl.state.atomically do
    let st ← get
    set { st with phase := .closed, closeResult? := some outcome }
    return st.closeCell?

/-- Settle a job whose submission was refused by a stopping pool: decrement its admitted `pending` and, when
it was the last pending job of a closing handle, claim the close with a `.runtime` refusal outcome carrying
the pool's message; no syscall runs. -/
private def settleRefusal (impl : FileImpl) (message : String) :
    IO (Option (LeanIn.Task.Join (Except FsError Unit) × Except FsError Unit)) :=
  impl.state.atomically do
    let st ← get
    let pending' := if st.pending > 0 then st.pending - 1 else 0
    if pending' == 0 && st.phase == .closing && !st.closeClaimed then
      let outcome : Except FsError Unit := .error (.runtime message)
      set { st with pending := pending', closeClaimed := true, phase := .closed, closeResult? := some outcome }
      match st.closeCell? with
      | some cell => return some (cell, outcome)
      | none => return none
    else
      set { st with pending := pending' }
      return none

/-- Perform the one native close for `fd`, mapping its result to the close outcome. -/
private def runClose (fd : UInt32) : IO (Except FsError Unit) := do
  let r ← LeanInCore.Native.FileCore.fileClose fd
  if r == 0 then
    return .ok ()
  else
    let errno := (-r).toInt32
    let e ← osError errno "File.close"
    return .error e

/-- Submit an admitted operation job to the pool: register a `Hooks` liveness witness, run `act` on a pool
worker, settle `pending` (and the claimed close when it is the last job of a closing handle), resolve the
witness and deliver the value through `ctx.resumeShared` as a token-stamped deferred item. A stopping-pool
submission refusal resolves the witness, settles the refusal path and delivers `onRefuse` as a value. -/
private def startJob {ρ : Type} (impl : FileImpl) (ctx : LeanIn.Task.Ctx) (fd : UInt32)
    (act : UInt32 → IO ρ) (onThrow : String → ρ) (onRefuse : String → ρ)
    (k : ρ → LeanIn.Task.Ctx → IO Unit) : IO Unit := do
  let done ← IO.Promise.new (α := Unit)
  impl.hooks.add ctx.cancel ((done.result?).map (fun _ => ()) (sync := true))
  try
    impl.pool.submit (do
      let outcome : ρ ← try act fd catch e => pure (onThrow (ioErrorMessage e))
      let closeOn? ← settlePending impl
      match closeOn? with
      | some (closeFd, _) =>
          let closeOutcome : Except FsError Unit ←
            try runClose closeFd catch e => pure (.error (.runtime (ioErrorMessage e)))
          let cell? ← completeClose impl closeOutcome
          match cell? with
          | some cell => LeanIn.Task.Join.resolve cell ctx.resumeShared closeOutcome
          | none => pure ()
      | none => pure ()
      done.resolve ()
      ctx.resumeShared (LeanIn.Task.Item.ofDeferred ctx (k outcome)))
  catch e =>
    done.resolve ()
    let message := ioErrorMessage e
    let refusal? ← settleRefusal impl message
    match refusal? with
    | some (cell, outcome) => LeanIn.Task.Join.resolve cell ctx.resumeShared outcome
    | none => pure ()
    k (onRefuse message) ctx

/-- Submit the single close job for a closing handle with no pending operations, or convert a stopping-pool
submission refusal into the stored `.runtime` close outcome and resolve the shared cell without any syscall. -/
private def submitCloseJob (impl : FileImpl) (ctx : LeanIn.Task.Ctx) (fd : UInt32) : IO Unit := do
  let done ← IO.Promise.new (α := Unit)
  impl.hooks.add ctx.cancel ((done.result?).map (fun _ => ()) (sync := true))
  try
    impl.pool.submit (do
      let outcome : Except FsError Unit ←
        try runClose fd catch e => pure (.error (.runtime (ioErrorMessage e)))
      let cell? ← completeClose impl outcome
      done.resolve ()
      match cell? with
      | some cell => LeanIn.Task.Join.resolve cell ctx.resumeShared outcome
      | none => pure ())
  catch e =>
    done.resolve ()
    let outcome : Except FsError Unit := .error (.runtime (ioErrorMessage e))
    let cell? ← impl.state.atomically do
      let st ← get
      set { st with phase := .closed, closeResult? := some outcome }
      return st.closeCell?
    match cell? with
    | some cell => LeanIn.Task.Join.resolve cell ctx.resumeShared outcome
    | none => pure ()

/-- Await a `Join` cell asynchronously, delivering its value to `k`. -/
private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
     match ← LeanIn.Task.Join.value? j with
     | some v => k v ctx
     | none => LeanIn.Task.Join.onReady j ctx k⟩

/-- **Positional read.** One `pread` job; `none` for EOF (a zero return), `some bytes` for a short or full
read. -/
def readAt (h : FileHandle) (offset : UInt64) (maxBytes : Nat) :
    LeanIn.Task.EAsync FsError (Option ByteArray) :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let decision : Sum FsError UInt32 ← impl.state.atomically do
       let st ← get
       if st.phase != .«open» then
         return Sum.inl .closed
       else if offset.toNat > maxOffset then
         return Sum.inl (FsError.invalidArgument "File.readAt: offset exceeds 2^63 - 1")
       else if maxBytes < 1 || maxBytes > maxChunk then
         return Sum.inl (FsError.invalidArgument "File.readAt: maxBytes must be in 1..2^31-1")
       else if st.access == .writeOnly then
         return Sum.inl (FsError.badFd "File.readAt: handle is write-only")
       else
         set { st with pending := st.pending + 1 }
         return Sum.inr st.fd
     match decision with
     | Sum.inl e => k (.error e) ctx
     | Sum.inr fd =>
         let buf : ByteArray := ByteArray.mk (Array.replicate maxBytes (0 : UInt8))
         let off : UInt64 := offset
         let mb : UInt32 := UInt32.ofNat maxBytes
         startJob impl ctx fd
           (act := fun fd => do
              let r ← LeanInCore.Native.FileCore.filePread fd off buf mb
              if r < 0 then
                let e ← osError (-r).toInt32 "File.readAt"
                return .error e
              else if r == 0 then
                return .ok (none : Option ByteArray)
              else
                let n : Nat := r.toNatClampNeg
                return .ok (some (buf.extract 0 (min n buf.size))))
           (onThrow := fun message => .error (.runtime message))
           (onRefuse := fun message => .error (.runtime message))
           (k := fun res ctx' => k res ctx')
  ⟩

/-- The detailed outcome of one positional write attempt for `writeAllAt` composition. -/
private inductive IoOutcome (α : Type) where
  /-- Refused before any syscall ran (closed handle, local validation, or stopping-pool submission). -/
  | refused (e : FsError)
  /-- The syscall ran and failed. -/
  | failed (e : FsError)
  /-- The syscall ran and returned a value. -/
  | done (value : α)

/-- One `pwrite` attempt with the admission/validation of `writeAt`, preserving whether a failure was a
pre-syscall refusal or a completed syscall failure. -/
private def writeAtRaw (h : FileHandle) (offset : UInt64) (bytes : ByteArray) :
    LeanIn.Task.Async (IoOutcome Nat) :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let decision : Sum FsError (Option UInt32) ← impl.state.atomically do
       let st ← get
       if st.phase != .«open» then
         return Sum.inl .closed
       else if offset.toNat + bytes.size > maxOffset then
         return Sum.inl (FsError.invalidArgument
           "File.writeAt: offset plus byte count exceeds 2^63 - 1")
       else if st.access == .readOnly then
         return Sum.inl (FsError.badFd "File.writeAt: handle is read-only")
       else if st.append then
         return Sum.inl (FsError.invalidArgument
           "writeAt is refused on an append handle; use File.append")
       else if bytes.size == 0 then
         return Sum.inr none
       else
         set { st with pending := st.pending + 1 }
         return Sum.inr (some st.fd)
     match decision with
     | Sum.inl e => k (.refused e) ctx
     | Sum.inr none => k (.done 0) ctx
     | Sum.inr (some fd) =>
         let jobBytes := bytes.extract 0 bytes.size
         let off := offset
         startJob impl ctx fd
           (act := fun fd => do
              let r ← LeanInCore.Native.FileCore.filePwrite fd off jobBytes
              if r < 0 then
                let e ← osError (-r).toInt32 "File.writeAt"
                return .failed e
              else
                return .done r.toNatClampNeg)
           (onThrow := fun message => .failed (.runtime message))
           (onRefuse := fun message => .refused (.runtime message))
           (k := fun out ctx' => k out ctx')
  ⟩

/-- **Positional write.** One `pwrite` job; returns the accepted count (0 for empty input). -/
def writeAt (h : FileHandle) (offset : UInt64) (bytes : ByteArray) :
    LeanIn.Task.EAsync FsError Nat :=
  ⟨fun k ctx =>
     (writeAtRaw h offset bytes).step (fun out ctx' =>
       k (match out with
         | .done n => .ok n
         | .refused e => .error e
         | .failed e => .error e) ctx') ctx⟩

/-- **Append write.** One `write(2)` job on an `O_APPEND` handle; returns the accepted count (0 for empty
input). -/
def append (h : FileHandle) (bytes : ByteArray) : LeanIn.Task.EAsync FsError Nat :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let decision : Sum FsError (Option UInt32) ← impl.state.atomically do
       let st ← get
       if st.phase != .«open» then
         return Sum.inl .closed
       else if st.access == .readOnly then
         return Sum.inl (FsError.badFd "File.append: handle is read-only")
       else if !st.append then
         return Sum.inl (FsError.invalidArgument
           "File.append requires a handle opened with append")
       else if bytes.size == 0 then
         return Sum.inr none
       else
         set { st with pending := st.pending + 1 }
         return Sum.inr (some st.fd)
     match decision with
     | Sum.inl e => k (.error e) ctx
     | Sum.inr none => k (.ok 0) ctx
     | Sum.inr (some fd) =>
         let jobBytes := bytes.extract 0 bytes.size
         startJob impl ctx fd
           (act := fun fd => do
              let r ← LeanInCore.Native.FileCore.fileWrite fd jobBytes
              if r < 0 then
                let e ← osError (-r).toInt32 "File.append"
                return .error e
              else
                return .ok r.toNatClampNeg)
           (onThrow := fun message => .error (.runtime message))
           (onRefuse := fun message => .error (.runtime message))
           (k := fun res ctx' => k res ctx')
  ⟩

/-- Await one raw positional write as an `EAsync` value (the outcome is always on the success channel). -/
private def writeAtRawE (h : FileHandle) (offset : UInt64) (bytes : ByteArray) :
    LeanIn.Task.EAsync FsError (IoOutcome Nat) :=
  ⟨fun k ctx => (writeAtRaw h offset bytes).step (fun out ctx' => k (.ok out) ctx') ctx⟩

/-- The `writeAllAt` chunk loop: advance by accepted bytes, keep looping on short writes, stop with progress
and a failure on refusal or syscall error, and treat a zero-progress non-empty write as `.os EIO`. -/
private partial def writeAllLoop (h : FileHandle) (chunk : Nat) (offset : UInt64)
    (remaining : ByteArray) (written : Nat) :
    LeanIn.Task.EAsync FsError (Nat × Option FsError) := do
  if remaining.size == 0 then
    pure (written, none)
  else
    let pieceSize := min chunk remaining.size
    let piece := remaining.extract 0 pieceSize
    let out ← writeAtRawE h offset piece
    match out with
    | .refused e =>
        if written == 0 then
          throw e
        else
          pure (written, some e)
    | .failed e => pure (written, some e)
    | .done n =>
        if n == 0 then
          pure (written, some (FsError.ioFailure "File.writeAllAt: write made no progress"))
        else
          writeAllLoop h chunk (offset + UInt64.ofNat n) (remaining.extract n remaining.size)
            (written + n)

/-- **Positional write-all.** Lean composition of independently admitted `writeAt` chunk jobs reporting
accepted progress. `.error` is returned only when no bytes were accepted before the first refusal; after any
accepted bytes, later refusal/failure is reported in `failure?` with `written` so far. No bytes are rolled
back. -/
def writeAllAt (h : FileHandle) (offset : UInt64) (bytes : ByteArray) (chunk : Nat) :
    LeanIn.Task.EAsync FsError (Nat × Option FsError) :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let pre : Sum FsError Unit ← impl.state.atomically do
       let st ← get
       if st.phase != .«open» then
         return Sum.inl .closed
       else if chunk < 1 || chunk > maxChunk then
         return Sum.inl (FsError.invalidArgument
           "File.writeAllAt: chunk must be in 1..2^31-1")
       else if offset.toNat + bytes.size > maxOffset then
         return Sum.inl (FsError.invalidArgument
           "File.writeAllAt: offset plus byte count exceeds 2^63 - 1")
       else if st.access == .readOnly then
         return Sum.inl (FsError.badFd "File.writeAllAt: handle is read-only")
       else if st.append then
         return Sum.inl (FsError.invalidArgument
           "writeAt is refused on an append handle; use File.append")
       else
         return Sum.inr ()
     match pre with
     | Sum.inl e => k (.error e) ctx
     | Sum.inr () =>
         if bytes.size == 0 then
           k (.ok (0, none)) ctx
         else
           (writeAllLoop h chunk offset bytes 0).step k ctx
  ⟩

/-- **Set the file length** with one `ftruncate` job (sparse extension; no preallocation guarantee). -/
def setLength (h : FileHandle) (length : UInt64) : LeanIn.Task.EAsync FsError Unit :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let decision : Sum FsError UInt32 ← impl.state.atomically do
       let st ← get
       if st.phase != .«open» then
         return Sum.inl .closed
       else if length.toNat > maxOffset then
         return Sum.inl (FsError.invalidArgument "File.setLength: length exceeds 2^63 - 1")
       else if st.access == .readOnly then
         return Sum.inl (FsError.badFd "File.setLength: handle is read-only")
       else
         set { st with pending := st.pending + 1 }
         return Sum.inr st.fd
     match decision with
     | Sum.inl e => k (.error e) ctx
     | Sum.inr fd =>
         startJob impl ctx fd
           (act := fun fd => do
              let r ← LeanInCore.Native.FileCore.fileFtruncate fd length
              if r < 0 then
                let e ← osError (-r).toInt32 "File.setLength"
                return .error e
              else
                return .ok ())
           (onThrow := fun message => .error (.runtime message))
           (onRefuse := fun message => .error (.runtime message))
           (k := fun res ctx' => k res ctx')
  ⟩

/-- One `fstat` job returning the decoded native record. -/
private def statJob (h : FileHandle) (context : String) :
    LeanIn.Task.EAsync FsError RawMetadata :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let decision : Sum FsError UInt32 ← impl.state.atomically do
       let st ← get
       if st.phase != .«open» then
         return Sum.inl .closed
       else
         set { st with pending := st.pending + 1 }
         return Sum.inr st.fd
     match decision with
     | Sum.inl e => k (.error e) ctx
     | Sum.inr fd =>
         let out : ByteArray := ByteArray.mk (Array.replicate 64 (0 : UInt8))
         startJob impl ctx fd
           (act := fun fd => do
              let r ← LeanInCore.Native.FileCore.fileFstat fd out
              if r < 0 then
                let e ← osError (-r).toInt32 context
                return .error e
              else
                return .ok (LeanInCore.Native.FileCore.decodeStat out))
           (onThrow := fun message => .error (.runtime message))
           (onRefuse := fun message => .error (.runtime message))
           (k := fun res ctx' => k res ctx')
  ⟩

/-- **File size in bytes** from one `fstat` job. -/
def size (h : FileHandle) : LeanIn.Task.EAsync FsError UInt64 :=
  ⟨fun k ctx =>
     (statJob h "File.size").step (fun res ctx' =>
       k (match res with
         | .ok st => .ok st.size
         | .error e => .error e) ctx') ctx⟩

/-- **File metadata** from one `fstat` job. -/
def metadata (h : FileHandle) : LeanIn.Task.EAsync FsError RawMetadata :=
  statJob h "File.metadata"

/-- **Flush file data and metadata** with one `fsync` job. -/
def syncAll (h : FileHandle) : LeanIn.Task.EAsync FsError Unit :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let decision : Sum FsError UInt32 ← impl.state.atomically do
       let st ← get
       if st.phase != .«open» then
         return Sum.inl .closed
       else
         set { st with pending := st.pending + 1 }
         return Sum.inr st.fd
     match decision with
     | Sum.inl e => k (.error e) ctx
     | Sum.inr fd =>
         startJob impl ctx fd
           (act := fun fd => do
              let r ← LeanInCore.Native.FileCore.fileFsync fd
              if r < 0 then
                let e ← osError (-r).toInt32 "File.syncAll"
                return .error e
              else
                return .ok ())
           (onThrow := fun message => .error (.runtime message))
           (onRefuse := fun message => .error (.runtime message))
           (k := fun res ctx' => k res ctx')
  ⟩

/-- **Flush file data** with one `fdatasync` job. -/
def syncData (h : FileHandle) : LeanIn.Task.EAsync FsError Unit :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let decision : Sum FsError UInt32 ← impl.state.atomically do
       let st ← get
       if st.phase != .«open» then
         return Sum.inl .closed
       else
         set { st with pending := st.pending + 1 }
         return Sum.inr st.fd
     match decision with
     | Sum.inl e => k (.error e) ctx
     | Sum.inr fd =>
         startJob impl ctx fd
           (act := fun fd => do
              let r ← LeanInCore.Native.FileCore.fileFdatasync fd
              if r < 0 then
                let e ← osError (-r).toInt32 "File.syncData"
                return .error e
              else
                return .ok ())
           (onThrow := fun message => .error (.runtime message))
           (onRefuse := fun message => .error (.runtime message))
           (k := fun res ctx' => k res ctx')
  ⟩

/-- What a close request decided under the handle lock. -/
private inductive CloseDecision where
  | immediate (result : Except FsError Unit)
  | await (cell : LeanIn.Task.Join (Except FsError Unit))
  | submit (fd : UInt32) (cell : LeanIn.Task.Join (Except FsError Unit))

/-- **Close the handle once.** The first close moves the phase to closing and either submits the single
close job (no pending operations) or leaves it to the last settling job; concurrent and later closes share
the stored outcome. Cancelling a close waiter skips only that waiter's continuation. -/
def close (h : FileHandle) : LeanIn.Task.EAsync FsError Unit :=
  ⟨fun k ctx => do
     let impl := toImpl h
     let fresh ← LeanIn.Task.Join.new (α := Except FsError Unit)
     let decision : CloseDecision ← impl.state.atomically do
       let st ← get
       match st.phase with
       | .closed =>
           match st.closeResult? with
           | some result => return .immediate result
           | none => return .immediate (.error (.runtime "File.close: internal close state missing"))
       | .closing =>
           match st.closeResult? with
           | some result => return .immediate result
           | none =>
               match st.closeCell? with
               | some cell => return .await cell
               | none => return .immediate (.error (.runtime "File.close: internal close cell missing"))
       | .«open» =>
           if st.pending == 0 then
             set { st with phase := .closing, closeCell? := some fresh, closeResult? := none, closeClaimed := true }
             return .submit st.fd fresh
           else
             set { st with phase := .closing, closeCell? := some fresh, closeResult? := none }
             return .await fresh
     match decision with
     | .immediate result => k result ctx
     | .await cell => (awaitJoin cell).step k ctx
     | .submit fd cell =>
         submitCloseJob impl ctx fd
         (awaitJoin cell).step k ctx
  ⟩

/-- **Whether the handle is closing or closed**, a synchronous lock-guarded read with no syscall. -/
def isClosed (h : FileHandle) : IO Bool := do
  let impl := toImpl h
  impl.state.atomically do
    let st ← get
    return st.phase != .«open»

end LeanIn.FS.Bridge

end

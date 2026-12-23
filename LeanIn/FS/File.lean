module

public import LeanIn.Runtime.Blocking
public import LeanIn.Task.Error
public import LeanIn.FS.Error
public import LeanIn.FS.Bridge

public section
/-!
# Asynchronous regular files

The public asynchronous regular-file surface over a caller-owned `BlockingPool`. `import LeanIn.FS.File` is
opt-in: the module is not re-exported by `LeanIn.lean`. A `File` is an opaque handle with no public constructor
or eliminator; every data operation is positional (`pread`/`pwrite`) and takes its explicit byte offset, so
concurrent callers on one shared handle never share a cursor. There is no hidden buffer and no `flush`;
`writeAt`/`writeAllAt`/`append` completing means the kernel accepted the bytes, and durability requires an
explicit `syncAll` (`fsync`) or `syncData` (`fdatasync`).

`OpenOptions` validation and flag mapping are local and deterministic; the opened descriptor is validated as a
regular file, with directories refused `.os EISDIR` and other non-regular files refused `.os EINVAL`. A path
containing a NUL byte is refused locally before any C string handoff. On a closing or closed handle every
operation refuses `.closed` before argument validation or any pool submission. `close` is close-once: the
first close marks the handle closing, waits for admitted jobs, performs exactly one native `close`, and
shares its outcome with concurrent and repeated close callers. `writeAllAt` is a Lean composition of
independently admitted chunk jobs reporting accepted progress in `WriteAllResult`; accepted bytes are never
rolled back.

**Awaitability.** The asynchronous operations are `task-op`: await them with `Machine.awaitOp push` or through
`Task.Async.await`. `File.isClosed` is a synchronous `IO` action with no syscall.
-/

namespace LeanIn.FS

/-- Options for `File.open`. At least one of `read`, `write` or `append` must be requested; `write` or
`append` grants write access, and `create`, `createNew` and `truncate` require write access. `createNew` sets
exclusive creation and ignores `create` and `truncate`. `append` opens with `O_APPEND` (`O_RDWR` when `read`
is also set, otherwise `O_WRONLY`). `mode` is applied only when creating and must be at most `0o7777`; the
process umask still applies. -/
structure OpenOptions where
  read : Bool := false
  write : Bool := false
  append : Bool := false
  truncate : Bool := false
  create : Bool := false
  createNew : Bool := false
  mode : Nat := 0o644
  deriving Repr, BEq, Inhabited

namespace OpenOptions

/-- The default options: no access requested, mode `0o644`. -/
def default : OpenOptions := {}

/-- Validate the options locally, returning a deterministic `.os EINVAL` refusal naming `File.open` and the
unsatisfied condition. -/
def validate (o : OpenOptions) : Except FsError Unit :=
  match Bridge.openRequest o.read o.write o.append o.truncate o.create o.createNew o.mode with
  | .ok _ => .ok ()
  | .error e => .error e

end OpenOptions

/-- The kind of filesystem object a metadata record describes. -/
inductive FileType where
  | file
  | directory
  | symlink
  | other
  deriving Repr, BEq, Inhabited

/-- Metadata decoded from the handle's `fstat` record. A `File` handle is always a regular file, so its
`fileType` is `.file`. -/
structure Metadata where
  fileType : FileType
  size : UInt64
  mode : UInt32
  inode : UInt64
  device : UInt64
  modifiedSec : Int64
  modifiedNsec : Int64
  deriving Repr, BEq

/-- The outcome of `File.writeAllAt`: the bytes accepted so far and the failure that stopped a later chunk,
if any. Accepted bytes are never rolled back. -/
structure WriteAllResult where
  written : Nat := 0
  failure? : Option FsError := none
  deriving Repr

/-- **An open regular-file handle.** Opaque: callers hold it, pass it and call the methods below, and cannot
construct, inspect or eliminate it. -/
abbrev File := Bridge.FileHandle

/-- Decode the native `fstat` record into public `Metadata`. -/
private def decodeMetadata (raw : Bridge.RawMetadata) : Metadata :=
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

namespace File

/-- **Open a regular file asynchronously.** Validates `opts` locally, refuses a path containing a NUL byte
locally before any C string handoff, maps the options to POSIX flags, and submits one `open` job to `pool`.
The opened descriptor is checked with `fstat` as a regular file inside the job; a directory is closed once and
refused `.os EISDIR` (`"opened path is a directory; directories are not File handles"`), and any other
non-regular file is closed once and refused `.os EINVAL` (`"opened path is not a regular file"`). If the pool
is stopping, no syscall runs and the operation returns `.runtime` with the pool's message. If the awaiting
computation is cancelled after the descriptor was created, the job closes it once before returning (best
effort).
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def «open» (pool : LeanIn.Runtime.BlockingPool) (hooks : LeanIn.Runtime.Hooks) (path : String)
    (opts : OpenOptions := {}) : LeanIn.Task.EAsync FsError File :=
  match Bridge.openRequest opts.read opts.write opts.append opts.truncate opts.create opts.createNew opts.mode with
  | .error e => LeanIn.Task.EAsync.fail e
  | .ok (access, flags, mode) => Bridge.openFile pool hooks path access flags mode

/-- **Read at an explicit offset.** One `pread` job; `maxBytes` must be in `1..2^31-1` and `offset` at most
`2^63 - 1`. Returns `none` at EOF (a zero-byte read) and `some bytes` for a non-empty short or full read. A
write-only handle is refused `.os EBADF`. No shared cursor is touched.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def readAt (f : File) (offset : UInt64) (maxBytes : Nat) :
    LeanIn.Task.EAsync FsError (Option ByteArray) :=
  Bridge.readAt f offset maxBytes

/-- **Write at an explicit offset.** One `pwrite` job; returns the accepted count (0 for empty input; a short
count is normal and the caller loops). `offset + bytes.size` is bounded to `2^63 - 1` without wraparound. A
read-only handle is refused `.os EBADF`; an append handle is refused `.os EINVAL`
(`"writeAt is refused on an append handle; use File.append"`). Writing past EOF extends sparsely.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def writeAt (f : File) (offset : UInt64) (bytes : ByteArray) : LeanIn.Task.EAsync FsError Nat :=
  Bridge.writeAt f offset bytes

/-- **Append on an `O_APPEND` handle.** One native `write(2)` job with kernel append ordering; returns the
accepted count (0 for empty input; a short count is normal and the caller loops). Refused `.os EINVAL`
(`"File.append requires a handle opened with append"`) on a non-append handle and `.os EBADF` on a read-only
handle. The only write operation available on an append handle.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def append (f : File) (bytes : ByteArray) : LeanIn.Task.EAsync FsError Nat :=
  Bridge.append f bytes

/-- **Write all bytes from an explicit offset in chunk-sized slices.** A Lean composition of independently
admitted `pwrite` jobs advancing by accepted bytes and continuing on short writes. `chunk` must be in
`1..2^31-1` and defaults to 1 MiB. `.error` is returned only when the first admission is refused before any
bytes are accepted (closed handle, invalid offset/size/chunk, read-only handle, append handle, or a stopping
pool); after any accepted bytes, a later refusal or failure is reported in `WriteAllResult.failure?` with
`written` set to the bytes accepted so far. A zero-progress non-empty write is an `.os EIO` failure. Accepted
bytes are never rolled back.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def writeAllAt (f : File) (offset : UInt64) (bytes : ByteArray) (chunk : Nat := 1048576) :
    LeanIn.Task.EAsync FsError WriteAllResult :=
  ⟨fun k ctx =>
     (Bridge.writeAllAt f offset bytes chunk).step (fun res ctx' =>
       k (match res with
         | .ok (written, failure?) => .ok { written := written, failure? := failure? }
         | .error e => .error e) ctx') ctx⟩

/-- **Set the file length** with one `ftruncate` job. Extension is sparse (a zero-filled hole), not a space
preallocation guarantee; `length` is bounded to `2^63 - 1` and a read-only handle is refused `.os EBADF`.
Independent of any cursor.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def setLength (f : File) (length : UInt64) : LeanIn.Task.EAsync FsError Unit :=
  Bridge.setLength f length

/-- **Current file size** from one `fstat` job.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def size (f : File) : LeanIn.Task.EAsync FsError UInt64 :=
  Bridge.size f

/-- **Metadata** from one `fstat` job; the handle is a regular file, so `fileType` is `.file`.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def metadata (f : File) : LeanIn.Task.EAsync FsError Metadata :=
  ⟨fun k ctx =>
     (Bridge.metadata f).step (fun res ctx' =>
       k (match res with
         | .ok raw => .ok (decodeMetadata raw)
         | .error e => .error e) ctx') ctx⟩

/-- **Flush file data and metadata** with one `fsync` job. Completion means durability as offered by the
filesystem; closing does not imply durability. A closing/closed handle is refused `.closed`.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def syncAll (f : File) : LeanIn.Task.EAsync FsError Unit :=
  Bridge.syncAll f

/-- **Flush file data** with one `fdatasync` job (data plus the metadata needed to retrieve it).
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def syncData (f : File) : LeanIn.Task.EAsync FsError Unit :=
  Bridge.syncData f

/-- **Close the handle once.** The first close marks the handle closing so new operations refuse `.closed`,
waits for admitted jobs, performs exactly one native `close` (never retried on `EINTR`), and stores the close
outcome. Concurrent and repeated close callers share that one outcome without another submission or native
close; a close error is reported to all waiters and the handle is closed regardless. Cancelling a close
waiter skips only its continuation. If the pool is stopping when the close job would be submitted, the close
is refused `.runtime` preserving the pool message and no syscall runs.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def close (f : File) : LeanIn.Task.EAsync FsError Unit :=
  Bridge.close f

/-- **Whether the handle is closing or closed**, a synchronous lock-guarded read with no syscall; true once
close starts, including while admitted operations drain.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def isClosed (f : File) : IO Bool :=
  Bridge.isClosed f

end File

end LeanIn.FS

end

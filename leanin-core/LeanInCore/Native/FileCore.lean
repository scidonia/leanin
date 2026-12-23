module

public import Std

public section
/-!
# Native file-core bindings

The `@[extern]` bindings and result/field encoders for `c/file_core.c`: thin libc-only POSIX wrappers for
regular files. They carry no handle state, buffering, scheduling, pool or mutex policy; that lives in
`LeanIn.FS.Bridge`.

**Result convention.** Every call returning `Int64` inside `IO` returns a non-negative success value (a
descriptor, an accepted byte count, or `0`) or a negative `-errno`, where `errno` is the positive native value.
`np_file_open` maps the abstract access value `0` read-only / `1` write-only / `2` read-write and the abstract
option bits `1` append / `2` create / `4` exclusive / `8` truncate, always ORs `O_CLOEXEC | O_NONBLOCK`, and
validates `S_ISREG` on the opened descriptor: a directory is closed once and returns `-EISDIR`, any other
non-regular file is closed once and returns `-EINVAL`.

**Retry policy.** `pread`, `pwrite`, `write`, `fsync` and `fdatasync` retry `EINTR` natively; `open`, `fstat`,
`ftruncate` and `close` do not. `close` performs exactly one `close(2)` and treats the descriptor as gone on
every return path.

**fstat record.** `np_file_fstat` writes a fixed 64-byte little-endian record into the caller-provided fresh
buffer: type tag (0 file, 1 directory, 2 symlink, 3 other), size, mode, inode, device, mtime seconds, mtime
nanoseconds, reserved zero. `decodeStat` reads that record into `StatRecord`.

**Namespace wrappers.** `fileStat`, `fileMkdir`, `fileUnlink`, `fileRmdir`, `fileRename`, `fileLink`,
`fileSymlink`, `fileReadLink`, `fileRealpath`, `fileChmod` and `fileSyncDir` are thin libc-only path calls with
the same `-errno` convention. `fileDirOpen` returns an opaque job-local `DIR*` handle as a non-negative
`Int64`; `fileDirNext` fills a fixed 272-byte record (bytes 0..7 type tag 0 file/1 dir/2 symlink/3
other/4 unknown, bytes 8..15 name length, bytes 16..270 name UTF-8 bytes) skipping `.` and `..`, returning `1`
for an entry, `0` at end-of-directory or `-errno`; `fileDirClose` `closedir`s the handle exactly once. No
namespace wrapper retries `EINTR` except `fileSyncDir`'s `fsync`; `realpath` frees its native allocation
before returning, and `fileReadLink`/`fileRealpath` report `-ENAMETOOLONG` when the caller's buffer is too
small so Lean can grow it from 4096 to 65536 bytes.

**Errno vocabulary.** `errnoEinval`, `errnoEisdir`, `errnoEbadf`, `errnoEio`, `errnoEnoent`, `errnoEexist`,
`errnoEnotdir`, `errnoEnotempty`, `errnoEloop` and `errnoEnametoolong` are opaque native constants, so Lean
never hardcodes POSIX errno numbers. `errorMessage` returns the bounded native message for an errno.
-/

namespace LeanInCore.Native.FileCore

/-- Open `path` with the abstract access/options mapping and regular-file validation. A non-negative result is
the descriptor and a negative result is `-errno`. -/
@[extern "np_file_open"] opaque fileOpen (path : @& String) (access : UInt32) (opts : UInt32)
  (mode : UInt32) : IO Int64

/-- One positional read attempt into the caller-provided fresh buffer, retrying `EINTR` without changing the
offset. Returns the byte count or `-errno`; never loops for a short transfer. -/
@[extern "np_file_pread"] opaque filePread (fd : UInt32) (offset : UInt64) (buf : ByteArray)
  (maxBytes : UInt32) : IO Int64

/-- One positional write attempt, retrying `EINTR` without changing the offset. Returns the accepted count or
`-errno`; never loops for a short transfer. -/
@[extern "np_file_pwrite"] opaque filePwrite (fd : UInt32) (offset : UInt64)
  (bytes : @& ByteArray) : IO Int64

/-- One `write(2)` attempt for an append descriptor, retrying `EINTR`. Returns the accepted count or `-errno`. -/
@[extern "np_file_write"] opaque fileWrite (fd : UInt32) (bytes : @& ByteArray) : IO Int64

/-- `fsync(fd)` with native `EINTR` retry; `0` or `-errno`. -/
@[extern "np_file_fsync"] opaque fileFsync (fd : UInt32) : IO Int64

/-- `fdatasync(fd)` with native `EINTR` retry; `0` or `-errno`. -/
@[extern "np_file_fdatasync"] opaque fileFdatasync (fd : UInt32) : IO Int64

/-- `ftruncate(fd, length)`; `0` or `-errno`. -/
@[extern "np_file_ftruncate"] opaque fileFtruncate (fd : UInt32) (length : UInt64) : IO Int64

/-- `fstat(fd)` writing the fixed 64-byte little-endian record into `out`; `0` or `-errno`. -/
@[extern "np_file_fstat"] opaque fileFstat (fd : UInt32) (out : ByteArray) : IO Int64

/-- The one non-retried `close(2)` attempt: `0` or `-errno`. The descriptor is treated as gone either way. -/
@[extern "np_file_close"] opaque fileClose (fd : UInt32) : IO Int64

/-- `stat(path)` when `follow` is true or `lstat(path)` otherwise, writing the fixed 64-byte little-endian
record into `out` (which must be at least 64 bytes); `0` or `-errno`. Not retried on `EINTR`. -/
@[extern "np_file_stat"] opaque fileStat (path : @& String) (follow : Bool) (out : ByteArray) : IO Int64

/-- Open a directory stream with `opendir(path)`; a non-negative `Int64` is the opaque job-local `DIR*`
handle (`closedir`-ed by `fileDirClose`) and a negative value is `-errno`. -/
@[extern "np_file_dir_open"] opaque fileDirOpen (path : @& String) : IO Int64

/-- Read one entry from the `DIR*` handle into a fresh 272-byte record, skipping `.` and `..`: `1` for an
entry, `0` at end-of-directory or `-errno`; a short buffer or invalid handle is `-EINVAL`. No `EINTR` retry. -/
@[extern "np_file_dir_next"] opaque fileDirNext (handle : Int64) (out : ByteArray) : IO Int64

/-- Call `closedir` exactly once on the opaque `DIR*` handle: `0` or `-errno`; no retry. -/
@[extern "np_file_dir_close"] opaque fileDirClose (handle : Int64) : IO Int64

/-- `mkdir(path, mode)`; `0` or `-errno`. Not retried on `EINTR`. -/
@[extern "np_file_mkdir"] opaque fileMkdir (path : @& String) (mode : UInt32) : IO Int64

/-- `unlink(path)`; `0` or `-errno`. Not retried on `EINTR`. -/
@[extern "np_file_unlink"] opaque fileUnlink (path : @& String) : IO Int64

/-- `rmdir(path)`; `0` or `-errno`. Not retried on `EINTR`. -/
@[extern "np_file_rmdir"] opaque fileRmdir (path : @& String) : IO Int64

/-- `rename(old, new)`; `0` or `-errno`. Not retried on `EINTR`. -/
@[extern "np_file_rename"] opaque fileRename (oldPath : @& String) (newPath : @& String) : IO Int64

/-- `link(existing, new)`; `0` or `-errno`. Not retried on `EINTR`. -/
@[extern "np_file_link"] opaque fileLink (existingPath : @& String) (newPath : @& String) : IO Int64

/-- `symlink(target, linkPath)`; `0` or `-errno`. Not retried on `EINTR`. -/
@[extern "np_file_symlink"] opaque fileSymlink (target : @& String) (linkPath : @& String) : IO Int64

/-- `readlink(path)` into the caller's buffer: returns the byte count, `-ENAMETOOLONG` when the buffer is too
small, or another `-errno`. No allocation, no `EINTR` retry. -/
@[extern "np_file_readlink"] opaque fileReadLink (path : @& String) (out : ByteArray) : IO Int64

/-- `realpath(path)` (the path must exist; no `-m`) copied into the caller's buffer: returns the byte count,
`-ENAMETOOLONG` when the buffer cannot hold the result plus NUL, or another `-errno`; the native allocation is
freed on every path. Not retried on `EINTR`. -/
@[extern "np_file_realpath"] opaque fileRealpath (path : @& String) (out : ByteArray) : IO Int64

/-- `chmod(path, mode)` (follows symlinks); `0` or `-errno`. Not retried on `EINTR`. -/
@[extern "np_file_chmod"] opaque fileChmod (path : @& String) (mode : UInt32) : IO Int64

/-- Open the directory `path` with `O_RDONLY|O_DIRECTORY|O_CLOEXEC`, `fsync` it retrying `EINTR`, and close it
exactly once; returns the fsync error if any, else the close error, else `0`. -/
@[extern "np_file_sync_dir"] opaque fileSyncDir (path : @& String) : IO Int64

/-- Native `EINVAL`. Opaque so Lean hardcodes no errno number. The unused `UInt32` tag is the Lean
function-ABI carrier for a zero-information native accessor. -/
@[extern "np_file_errno_einval"] opaque errnoEinval (_ : UInt32) : Int32

/-- Native `EISDIR`. -/
@[extern "np_file_errno_eisdir"] opaque errnoEisdir (_ : UInt32) : Int32

/-- Native `EBADF`. -/
@[extern "np_file_errno_ebadf"] opaque errnoEbadf (_ : UInt32) : Int32

/-- Native `EIO`. -/
@[extern "np_file_errno_eio"] opaque errnoEio (_ : UInt32) : Int32

/-- Native `ENOENT`. -/
@[extern "np_file_errno_enoent"] opaque errnoEnoent (_ : UInt32) : Int32

/-- Native `EEXIST`. -/
@[extern "np_file_errno_eexist"] opaque errnoEexist (_ : UInt32) : Int32

/-- Native `ENOTDIR`. -/
@[extern "np_file_errno_enotdir"] opaque errnoEnotdir (_ : UInt32) : Int32

/-- Native `ENOTEMPTY`. -/
@[extern "np_file_errno_enotempty"] opaque errnoEnotempty (_ : UInt32) : Int32

/-- Native `ELOOP`. -/
@[extern "np_file_errno_eloop"] opaque errnoEloop (_ : UInt32) : Int32

/-- Native `ENAMETOOLONG`. -/
@[extern "np_file_errno_enametoolong"] opaque errnoEnametoolong (_ : UInt32) : Int32

/-- The bounded native `strerror_r` message for an errno value. -/
@[extern "np_file_error_message"] opaque errorMessage (errno : Int32) : IO String

/-- The decoded fields of the fixed 64-byte `fstat` record. -/
structure StatRecord where
  typeTag : UInt64
  size : UInt64
  mode : UInt32
  inode : UInt64
  device : UInt64
  modifiedSec : Int64
  modifiedNsec : Int64

/-- Read a little-endian 64-bit word at byte offset `off` of a record. -/
private def word (b : ByteArray) (off : Nat) : UInt64 :=
  let byte (i : Nat) : UInt64 := (b[off + i]!).toNat.toUInt64
  byte 0 ||| (byte 1 <<< 8) ||| (byte 2 <<< 16) ||| (byte 3 <<< 24) |||
    (byte 4 <<< 32) ||| (byte 5 <<< 40) ||| (byte 6 <<< 48) ||| (byte 7 <<< 56)

/-- Decode the fixed 64-byte `fstat` record into its fields. -/
def decodeStat (b : ByteArray) : StatRecord :=
  { typeTag := word b 0
    size := word b 8
    mode := (word b 16).toNat.toUInt32
    inode := word b 24
    device := word b 32
    modifiedSec := (word b 40).toInt64
    modifiedNsec := (word b 48).toInt64 }

end LeanInCore.Native.FileCore

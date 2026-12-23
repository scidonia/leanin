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

**Errno vocabulary.** `errnoEinval`, `errnoEisdir`, `errnoEbadf` and `errnoEio` are opaque native constants, so
Lean never hardcodes POSIX errno numbers. `errorMessage` returns the bounded native message for an errno.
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

/-- Native `EINVAL`. Opaque so Lean hardcodes no errno number. The unused `UInt32` tag is the Lean
function-ABI carrier for a zero-information native accessor. -/
@[extern "np_file_errno_einval"] opaque errnoEinval (_ : UInt32) : Int32

/-- Native `EISDIR`. -/
@[extern "np_file_errno_eisdir"] opaque errnoEisdir (_ : UInt32) : Int32

/-- Native `EBADF`. -/
@[extern "np_file_errno_ebadf"] opaque errnoEbadf (_ : UInt32) : Int32

/-- Native `EIO`. -/
@[extern "np_file_errno_eio"] opaque errnoEio (_ : UInt32) : Int32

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

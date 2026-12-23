module

public import LeanInCore.Native.FileCore
public import LeanIn.Task.Error

public section
/-!
# Filesystem error channel

The typed failure channel for the asynchronous filesystem bridge. A native failure and a deterministic local
refusal both use `.os errno message`, carrying the positive POSIX errno supplied by the native core and a
human-readable message with operation context; callers branch on the errno rather than parsing prose. `.closed`
is the refusal of an operation on a closing or closed handle, `.cancelled` is reserved for the later cooperative
token stage, and `.runtime` carries a bridge/runtime refusal not expressible as an OS errno (a stopping-pool
submission refusal preserving the pool message, a converted submission failure, or an internal invariant
violation).

Errno numbers come from `LeanInCore.Native.FileCore`'s opaque native constants, so no Lean module hardcodes a
Linux errno value. `FsError.invalidArgument`, `FsError.badFd` and `FsError.ioFailure` are the local refusal
builders.
-/

namespace LeanIn.FS

/-- **Why a filesystem operation failed.** `os` carries a positive native errno and a context message; `closed`
means the handle was already closing or closed; `cancelled` is reserved for cooperative-token interruption; and
`runtime` is a bridge/runtime refusal carrying its message verbatim. -/
inductive FsError where
  /-- A native or locally refused OS error: positive `errno` and a context message. -/
  | os (errno : Int32) (message : String)
  /-- The operation addressed a handle that was closing or closed. -/
  | closed
  /-- A cooperative interruption (reserved for the later token stage). -/
  | cancelled
  /-- A bridge/runtime-level refusal not expressible as an OS errno. -/
  | runtime (message : String)
  deriving Repr

namespace FsError

/-- Whether this failure is `.closed`. -/
def isClosed : FsError → Bool
  | .closed => true
  | _ => false

/-- Whether this failure is `.cancelled`. -/
def isCancelled : FsError → Bool
  | .cancelled => true
  | _ => false

/-- The positive errno carried by `.os`, or `none` for the other constructors. -/
def errno? : FsError → Option Int32
  | .os errno _ => some errno
  | _ => none

/-- A local invalid-argument refusal using the native `EINVAL` value. -/
def invalidArgument (message : String) : FsError :=
  .os (LeanInCore.Native.FileCore.errnoEinval 0) message

/-- A local bad-descriptor refusal using the native `EBADF` value. -/
def badFd (message : String) : FsError :=
  .os (LeanInCore.Native.FileCore.errnoEbadf 0) message

/-- A local I/O failure using the native `EIO` value. -/
def ioFailure (message : String) : FsError :=
  .os (LeanInCore.Native.FileCore.errnoEio 0) message

/-- Map a positive native errno to `.os errno "context: message"` with the bounded native message. -/
def native (errno : Int32) (context : String) : IO FsError := do
  let message ← LeanInCore.Native.FileCore.errorMessage errno
  return .os errno s!"{context}: {message}"

end FsError

end LeanIn.FS

end

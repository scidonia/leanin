# Asynchronous regular-file contract

`LeanIn.FS.File` is an opt-in public surface (`import LeanIn.FS.File`, separately `LeanIn.FS.Error` through it)
over a caller-owned `LeanIn.Runtime.BlockingPool`. `File.«open»` maps `OpenOptions` to POSIX open flags,
always sets `O_CLOEXEC | O_NONBLOCK`, and validates the opened descriptor with `fstat` as a regular file: a
directory is refused `.os EISDIR` and any other non-regular file `.os EINVAL`, each after closing the
descriptor once inside the job. A `File` is opaque (no public constructor or eliminator). Every data operation
is positional (`pread`/`pwrite`), takes an explicit offset, and shares no cursor or hidden buffer with other
callers. `File.isClosed` is a synchronous lock-guarded read with no syscall. Local validation refuses invalid
options, NUL paths, out-of-range offsets/sizes/chunks and invalid access with an `.os` error carrying the
native errno from `LeanInCore.Native.FileCore.errno*`, before any pool submission. The open descriptor is
closed exactly once: a first `close` marks the handle closing immediately, waits for admitted jobs, and the last
settling job or the single close job performs the one native `close` (never retried on `EINTR`); concurrent
and repeated closes share one stored outcome. A stopping pool refuses a submission with `.runtime` carrying
`"BlockingPool.submit: the pool is shutting down"` and runs no syscall; a pending-zero close refused that way
stores that outcome, marks the handle closed, and leaves the descriptor to process exit. `writeAllAt` is a
Lean loop of admitted chunk jobs reporting accepted progress in `WriteAllResult`; accepted bytes are never
rolled back, first-admission refusal is on the `EAsync` error channel, and a later refusal/failure (including a
zero-progress non-empty write as `.os EIO`) is reported in `failure?` with `written` so far. Cancelling an
await skips its continuation while the admitted job still settles pending work and close waiters; open
cancellation closes a descriptor created before delivery (best effort; a racing cancellation can leak until
process exit).

## Limits

- Regular files only; no namespace operations, streams, buffering, shared cursor, `seek`, `try_clone`,
  `io_uring`, FUSE, Windows or ACL/xattr/locking surface is exercised or claimed.
- `writeAt`/`append` return the accepted count of one syscall (short counts are normal and caller-looped);
  durability requires explicit `syncAll`/`syncData`; close does not imply durability.
- A zero-progress `pwrite` on a non-empty remaining slice maps to `.os EIO`; a regular-file fixture on a normal
  filesystem cannot force it, so the record marks it `unforced`.
- Overlapping writes from concurrent workers are outside the contract; the ten-worker case uses disjoint ranges.
- A Linux host prerequisite supplies `/proc/self/fd`, `mkfifo`, `dd`, `cmp`, `head`, `cat`, `wc`, `cp`, `tr`,
  `timeout` and `mktemp` (checked upfront for FS1–FS8); their absence is a setup error (exit 2), never a silent
  pass. BASE checks `git` and `tar`. No live clock, sleep, timing/latency assertion, network, model or external
  service is used; the watchdog only bounds a hang as a setup failure.

## Public surface observed

```lean
namespace LeanIn.FS
inductive FsError | os (errno : Int32) (message : String) | closed | cancelled | runtime (message : String)
def FsError.isClosed : FsError → Bool
def FsError.isCancelled : FsError → Bool
def FsError.errno? : FsError → Option Int32

structure OpenOptions where
  read write append truncate create createNew : Bool := false
  mode : Nat := 0o644
def OpenOptions.default : OpenOptions
def OpenOptions.validate : OpenOptions → Except FsError Unit

inductive FileType | file | directory | symlink | other
structure Metadata where
  fileType : FileType; size : UInt64; mode : UInt32; inode : UInt64; device : UInt64
  modifiedSec : Int64; modifiedNsec : Int64
structure WriteAllResult where written : Nat := 0; failure? : Option FsError := none
abbrev File := Bridge.FileHandle   -- opaque: no public constructor or eliminator

namespace File
def «open» (pool : Runtime.BlockingPool) (hooks : Runtime.Hooks) (path : String)
    (opts : OpenOptions := {}) : Task.EAsync FsError File
def readAt (f : File) (offset : UInt64) (maxBytes : Nat) : Task.EAsync FsError (Option ByteArray)
def writeAt (f : File) (offset : UInt64) (bytes : ByteArray) : Task.EAsync FsError Nat
def append (f : File) (bytes : ByteArray) : Task.EAsync FsError Nat
def writeAllAt (f : File) (offset : UInt64) (bytes : ByteArray) (chunk : Nat := 1048576) :
    Task.EAsync FsError WriteAllResult
def setLength (f : File) (length : UInt64) : Task.EAsync FsError Unit
def size (f : File) : Task.EAsync FsError UInt64
def metadata (f : File) : Task.EAsync FsError Metadata
def syncAll (f : File) : Task.EAsync FsError Unit
def syncData (f : File) : Task.EAsync FsError Unit
def close (f : File) : Task.EAsync FsError Unit
def isClosed (f : File) : IO Bool
end File
end LeanIn.FS
```

Native bindings in `LeanInCore.Native.FileCore` expose wrappers `np_file_open`, `np_file_pread`,
`np_file_pwrite`, `np_file_write`, `np_file_fsync`, `np_file_fdatasync`, `np_file_ftruncate`,
`np_file_fstat`, `np_file_close`, the errno accessors `np_file_errno_{einval,eisdir,ebadf,eio}` (bound as
`errnoEinval 0`, `errnoEisdir 0`, `errnoEbadf 0`, `errnoEio 0`) and `np_file_error_message`. The driver never
hardcodes an errno number; it reads the accessor values into the record and the shell binds the observed errno
field to them.

## Running

From the repository root:

```sh
nix develop -c bash tests/filesystem-file-contract.sh FS1
nix develop -c bash tests/filesystem-file-contract.sh FS2
nix develop -c bash tests/filesystem-file-contract.sh FS3
nix develop -c bash tests/filesystem-file-contract.sh FS4
nix develop -c bash tests/filesystem-file-contract.sh FS5
nix develop -c bash tests/filesystem-file-contract.sh FS6
nix develop -c bash tests/filesystem-file-contract.sh FS7
nix develop -c bash tests/filesystem-file-contract.sh FS8
nix develop -c bash tests/filesystem-file-contract.sh BASE
```

Each `FSn` invocation builds `LeanIn:static`, the native archives (`netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`, `stream_job`, `sync_core`, `file_core`) and
the core static export, compiles `tests/filesystem-file-contract.lean` from stdin with `lake env lean --stdin
-c` to a temporary C file, links it in a temporary directory with `lake env leanc` and the explicit archive
list including `leanin-core/.lake/build/lib/libfile_core.a`, stages a fresh scratch directory under
`mktemp -d` outside the repository, and runs one scenario under a watchdog. No tracked executable and no Lake
target is added. `BASE` runs on an isolated `git archive` extraction of the nominated revision and builds
nothing.

## Output grammar

One line on stdout:

```
record:filesystemfile|case=<FSn>|<key>=<value>|...|done=1
```

Fields are unique, nonempty, in the exact order named in each scenario, with no whitespace or `|` in a value;
messages have spaces encoded as `_`. An `Except FsError α` outcome renders `ok:<value>` (`ok:file`, `ok:unit`,
`ok:<len>`, `ok:some`/`ok:none`, `ok:<mode>`) or `err:closed`, `err:cancelled`, `err:os:<errno>` with the
positive native errno, or `err:runtime:<message>`. A `WriteAllResult` renders `ok:<written>:none` or
`ok:<written>:some_<error>`. Booleans render `yes`/`no`; counts decimal; byte strings lower-case hex of exact
length. `BASE` prints:

```
record:filesystemfilebase|case=BASE|filesAbsent=yes|searchAbsent=yes|controlFiles=present|controlSearch=present|equivAbsent=yes
```

A missing, repeated, extra, reordered, empty or malformed record or field value is a setup error (`2`). A
value mismatch against a scenario's Then is an assertion failure (`1`). When the driver cannot complete an
expected-success operation the shell requires for the Then (for example an open or close that should succeed),
the driver exits with its internal scenario-observation status `3`, which the shell maps to the scenario's own
Then failure (`1`); the driver prints the observed failure to stderr.

### Exit codes

| status | meaning |
| --- | --- |
| 0 | every field and relation of FSn holds, or BASE's absence, control and equivalent-exposure observation holds |
| 1 | FSn's own Then failed from the record's named fields, the independent read-back, or a driver scenario-observation failure (internal status 3), or BASE found the intended surface present |
| 2 | setup only: unknown selector, build/compile/link/run failure, missing/malformed record or field, failed parser or detector control, missing host prerequisite, setup error, or watchdog expiry |

## Shared controls (each run)

- **Record parser self-test.** A canonical synthetic record is accepted; near-misses (reordered, repeated,
  missing, empty-valued, extra, trailing-pipe, repeated-key, absent-key) are rejected with exit `2`. The
  outcome validator rejects `err:`, `err:os:`, `ok:`, `err:os:x` and a bogus word while accepting
  `ok:3`, `err:os:22`, `err:closed` and `err:runtime:foo_bar`; the boolean validator rejects `maybe`; the hex
  validator rejects wrong length, odd length, upper case and non-hex. Real records are also run through the
  near-miss rejection set.
- **Byte comparator control.** Every independent file comparison mutates one byte of a copy of the expected
  bytes and requires the same `cmp -s` detector to reject it.
- **Absence/refusal controls.** Every refusal assertion is paired in the same record with a positive operation
  (a valid open/read/write/append/sync/close succeeds; a valid field is read back); the `/proc/self/fd`
  detector sees an intentionally unclosed handle (`fdControl == fdBase + 1`) before the leak assertion
  (`fdAfter == fdBase`); the scripted pool reports its queue sizes so a local refusal that submitted a job
  would be caught.
- **Relational bindings.** `size`/`metadata.size`/on-disk `wc -c`, read bytes vs written bytes, observed errno
  vs `errno* 0` accessor fields, `WriteAllResult.written`/`failure?` vs the refused operation, queue sizes
  before/after, and fd counts are compared as named operands, never by token presence.

## FS1 — open options, create/truncate/createNew, mode, non-regular refusal, NUL path, fd leak

**Actor.** A standalone public-API driver plus the shell fixture on a fresh scratch directory.

**Boundary.** `File.«open»`, `OpenOptions`, `File.metadata`, `File.isClosed`, `File.close`, real regular files,
a staged directory and FIFO, `/proc/self/fd`, and the shell's independent file reads.

**Given.** Fresh `fs1_ro` (`hello`), `fs1_cn_exist` (`exist`), `fs1_cn_bug` (`keep`), directory `fs1_dir`, FIFO
`fs1_fifo`, and a fresh one-worker `BlockingPool`/`Hooks`.

**When.** Invalid options (no access, `create` without write, `truncate` without write, `mode = 0o10000`,
`createNew` without write) are opened; read-only open reads `hello`; `write+create` creates and writes `abc`;
`read+write+truncate` opens `abcdef` and observes size `0`, then writes `xy`; `createNew` on an existing path
fails; `createNew` combined with `create`/`truncate` on existing `keep` fails without truncating; `createNew`
creates `fs1_cn_fresh` and writes `fresh`; `createNew mode 0o600` creates `fs1_mode`; a closed file is reopened
and read back. After every earlier arm has closed its handle, `/proc/self/fd` is counted into `fdRefuseBase`,
then the directory, FIFO and NUL path are opened, and `/proc/self/fd` is counted into `fdRefuseAfter`
immediately after all three refusals. Finally, five open/close cycles are bracketed by `/proc/self/fd` counts
with an unclosed-handle control.

**Then.** `noAccess`, `createNoWrite`, `truncNoWrite`, `modeTooBig`, `createNewNoWrite` equal
`err:os:$einval`; `roOpen=ok:file`, `roHex=68656c6c6f`, `roLen=5`; `createOpen=ok:file`, `createWritten=3` and
the file holds `abc`; `truncOpen=ok:file`, `truncSizeBefore=0`, `truncWritten=2` and the file holds `xy`;
`cnExisting` and `cnBug` are `err:os:` with an errno other than `EINVAL` and `cnExistingMsg` contains
`File.open`; the existing files keep `exist` and `keep`; `cnFresh=ok:file`, `cnFreshWritten=5` and the file
holds `fresh`; `modeOpen=ok:file`, `modeMetaType=file`, `modeMetaMode & 0o777 == 0o600 & ~umask`; `reopenOpen=ok:file`,
`reopenHex=616263`, `reopenLen=3`; `dirOutcome=err:os:$eisdir`; `fifoOutcome=err:os:$einval`;
`nulOutcome=err:os:$einval` and `nulMsg` contains `path_contains_a_NUL_byte`; `fdRefuseBase == fdRefuseAfter`
(no descriptor leaked by the directory `EISDIR` refusal or the FIFO/special `EINVAL` refusal, each of which
closed its descriptor once inside the open job); `fdAfter == fdBase`, `fdControl == fdBase + 1`,
`fdFinal == fdBase`.

**Why.** Pins the complete option validation/flag mapping, exclusive creation, sparse truncation, mode/umask
application, non-regular refusal with close-once, local NUL refusal before any C handoff, and descriptor
hygiene. The `fdRefuseBase`/`fdRefuseAfter` window around the directory/FIFO/NUL refusals tests the close-once
hypothesis on refusal: a leaked descriptor from either non-regular refusal raises `fdRefuseAfter`.

**Mock shape.** Real files/directory/FIFO under the scratch directory; a fresh one-worker public
`BlockingPool`. Negative controls: the five invalid option arms refuse before submission; the unclosed-handle
control proves `/proc/self/fd` sees a descriptor (`fdControl == fdBase + 1`); `fdRefuseBase == fdRefuseAfter`
is the refusal-window check; `createNew` on existing leaves bytes unchanged.

**Command.** `nix develop -c bash tests/filesystem-file-contract.sh FS1`

## FS2 — positional reads/writes, sparse extension, length, metadata, refusals, post-close

**Actor.** The same public-API driver and shell on a fresh scratch directory.

**Boundary.** `File.readAt`, `File.writeAt`, `File.setLength`, `File.size`, `File.metadata`, `File.close`,
`File.isClosed` on a real regular file; independent shell read-back.

**Given.** Fresh `fs2_main` (created/truncated on open), staged read-only `fs2_ro` (`seed`), a write-only file
`fs2_wo`, and a one-worker pool.

**When.** Write `XYZ` at offset 3; read 0..10; write `Q` at 20; read a zero gap at 10..14; read past EOF at 21;
write `ABCDE` at 0 and read 3 bytes short; `setLength 2` and read; `setLength 10` and read the extended gap;
read `size` and `metadata`; refuse `writeAt`/`setLength`/`append` on the read-only handle and `readAt` on the
write-only handle; refuse out-of-range offset, `maxBytes` 0/`2^31`, offset+size overflow, and oversized
`setLength`; close and retry `readAt` and `isClosed`.

**Then.** `w1Count=3`, `size1=6`, `read1Outcome=ok:some`, `read1Hex=00000058595a` (len 6); `w2Count=1`,
`size2=21`, `gapHex=00000000` (len 4), `eofOutcome=ok:none`/`eofHex=none`/`eofLen=0`; `shortCount=5`,
`shortHex=414243` (len 3); `truncSize=2`, `truncHex=4142` (len 2); `extSize=10`, `extGapHex=000000` (len 3);
`sizeFinal=10`, `metaSize == sizeFinal == 10`, `metaType=file`, `metaMode` matches `0o644 & ~umask`,
`metaInodeNz=yes`, `metaDeviceNz=yes`; `writeRo`/`setLenRo`/`appendRo`/`readWo` equal `err:os:$ebadf`; all five
out-of-range arms equal `err:os:$einval`; `postClose=err:closed`, `postIsClosed=yes`; the file on disk is
`AB` plus eight zero bytes (`wc -c = 10`).

**Why.** Pins offset-only (no cursor) semantics, sparse holes and extension, exact short reads and EOF, length
and metadata agreement with the bytes and on-disk size, access/argument refusals, and post-close refusal.

**Mock shape.** Real temp file; one-worker pool. Negative controls: the read-only/write-only handles reject the
opposite access, and the valid interleaved positional operations succeed beside the refusals.

**Command.** `nix develop -c bash tests/filesystem-file-contract.sh FS2`

## FS3 — append ordering, read+append, refusals, empty append, caller loop

**Actor.** The public-API driver and shell.

**Boundary.** `File.append` on a read+append handle and on non-append/read-only handles, `File.readAt`,
`File.writeAt`, `File.writeAllAt`, `File.size`, real regular file read-back.

**Given.** Fresh `fs3_file` opened `read+append+create+truncate`, fresh `fs3_non` opened `write+create+truncate`,
and a one-worker pool.

**When.** Append `hello`, `-`, `world`; read all; read size; attempt `writeAt` and `writeAllAt` on the append
handle; append on the non-append handle; append on a read-only handle; append empty bytes; append a 1024-byte
payload (`64 × "0123456789abcdef"`) in a caller loop advancing by accepted counts; close.

**Then.** `appendOpen=ok:file`; `a1=5`, `a2=1`, `a3=5`; `appendHex=68656c6c6f2d776f726c64` (`appendLen=11`,
`appendSize=11`); `writeAtOut=err:os:$einval` with `writeAtMsg` containing `refused_on_an_append_handle`;
`writeAllOut=err:os:$einval`; `nonAppendOut=err:os:$einval` with `nonAppendMsg` containing
`File.append_requires_a_handle_opened_with_append`; `roAppendOut=err:os:$ebadf`; `emptyCount=0`,
`emptySize=11`; `loopTotal=1024`; the file on disk equals `hello-world` plus 64 copies of
`0123456789abcdef` (1035 bytes), with a mutated-expected comparator control.

**Why.** Pins kernel append ordering, read availability on a read+append handle, the append/writeAt mutual
refusal, read-only refusal, zero-length no-op, and progress by accepted counts without a hidden cursor.

**Mock shape.** Real temp files; one-worker pool. Negative controls: the append-handle write refusals and the
mutated-byte comparator control.

**Command.** `nix develop -c bash tests/filesystem-file-contract.sh FS3`

## FS4 — sync, close-once, post-close, concurrent close, reopen read-back, fd counts

**Actor.** The public-API driver and shell.

**Boundary.** `File.syncAll`, `File.syncData`, `File.close`, `File.isClosed`, every post-close operation,
concurrent close callers, reopen read-back, `/proc/self/fd`.

**Given.** Fresh `fs4_file` and `fs4_conc`, a one-worker pool, and the scratch directory.

**When.** Write `sync-data`, call `syncAll` and `syncData`, read `isClosed` before/after, close, close again,
attempt all data operations after close, reopen read-only and read back; open `fs4_conc`, write `conc`, spawn
two concurrent closes and await both, reopen and read back; run three open/close cycles between fd counts plus
an unclosed control.

**Then.** `syncAllOut=ok:unit`, `syncDataOut=ok:unit`, `isClosedBefore=no`, `writeCount=9`, `close1=ok:unit`,
`close2=ok:unit`, `isClosedAfter=yes`; every `post*` field is `err:closed`; `reopenHex=73796e632d64617461`
(len 9); `concWrite=4`, `concClose1=ok:unit`, `concClose2=ok:unit`, `concReopenHex=636f6e63`; `fdAfter == fdBase`,
`fdControl == fdBase + 1`, `fdFinal == fdBase`; on-disk contents match `sync-data` and `conc`.

**Why.** Pins explicit durability operations, one close transition shared by concurrent closers, post-close
refusal on every operation, reopen read-back, and no descriptor leak.

**Mock shape.** Real temp files; one-worker pool. Negative controls: the unclosed fd control and the post-close
refusals beside the successful pre-close operations.

**Command.** `nix develop -c bash tests/filesystem-file-contract.sh FS4`

## FS5 — local refusal matrix and stopping-pool refusal

**Actor.** The public-API driver on a manually driven public `BlockingPool` (zero workers, scripted dequeues).

**Boundary.** All local validation/access refusals with the queue observed empty and fd counts unchanged;
every operation submitted to a stopping pool with `.runtime` preserving the pool message; a pending-zero close
refused and stored.

**Given.** Scripted pools `pLocal` and `pApp`, a staged read-only file `fs5_ro`, open handles `rw`, `ro`, `wo`
and `app` opened by running their single open job by hand, a scratch control file `fs5_control` created and
closed through a scripted control handle `hStopCtrl`, and `stopping := true` set on the public pool state.
`fs5_stop_open` is not pre-staged.

**When.** Invalid open options and a NUL path; on `rw`: invalid `maxBytes` (0, `2^31`), oversized offset,
overflowing `writeAt`, `append` on non-append, `writeAllAt` chunk 0; on `ro`: write/`setLength`/append; on
`wo`: read; on `app`: `writeAt`. With `rw` and `app` still open, `ro`/`wo` closed and both pools not stopping,
`/proc/self/fd` is counted into `fdStopBase`; the control handle is opened on `fs5_control` (read+write+create+
truncate), `/proc/self/fd` is counted into `fdStopControl`, and the control handle is closed before stopping.
Both pools then set stopping, and open on `fs5_stop_open` (write+create), read, write, `setLength`, `size`,
`metadata`, `syncAll`, `syncData`, append, close, and repeated close are performed; `/proc/self/fd` is counted
into `fdStopAfter` after all stopping-pool calls.

**Then.** `openNoAccess` and `nulOpen` equal `err:os:$einval`; every local refusal equals `err:os:$einval` or
`err:os:$ebadf` bound to the driver's `errno* 0` fields; `fdBeforeLocal == fdAfterLocal`, `localQueueAfter=0`,
`appQueueAfter=0`; `fdStopControl == fdStopBase + 1` (the same-run affirmative control shows the fd detector
sees the one extra open control descriptor), `fdStopAfter == fdStopBase` (no stopping-pool call closed or
created a descriptor; an inline native close of `rw` would lower the count and an inline open would raise it);
the scratch file `fs5_control` is present (affirmative control for the file-existence check) and
`fs5_stop_open` is absent (no inline open created its path); every stopping-pool operation equals
`err:runtime:BlockingPool.submit:_the_pool_is_shutting_down`; `closeStopIsClosed=yes`, repeated close shares
the stored outcome, `openAfterStopQueue=0`, `appStopQueue=0`.

**Why.** Pins that local refusals run before any submission/syscall (no job queued, no fd change), and that
every operation and close on a stopping pool converts the refusal into a delivered `.runtime` value with the
stable pool message and no native close or inline open. Unchanged `/proc/self/fd` across the stopping window
plus the absent `fs5_stop_open` path and the present `fs5_control` path distinguish a stopping-pool refusal
from an inline open/close. The descriptor of a handle whose close was refused remains unclosed until process
exit (the `closeStop` refusal runs no native close).

**Mock shape.** Scripted zero-worker `BlockingPool` constructed from its public state fields; jobs dequeued
with public `BlockingPool.take` by the driver; real scratch files and `/proc/self/fd`. Negative controls: a
local refusal that submitted would leave the queue nonzero or return the stopping message; valid
open/read/write succeed before stopping; `fdStopControl == fdStopBase + 1` and `fs5_control` present prove
the fd and file-existence detectors observe an open handle/file, while `fdStopAfter == fdStopBase` and
`fs5_stop_open` absent prove the stopping-pool calls performed no syscall.

**Command.** `nix develop -c bash tests/filesystem-file-contract.sh FS5`

## FS6 — deterministic scripted-pool lifecycle, cancellation, open cancellation

**Actor.** The public-API driver on a scripted-zero-worker public `BlockingPool` and real temp files.

**Boundary.** Admission, close-waits-pending, one close per handle observed via `/proc/self/fd` and outcomes,
concurrent close sharing one cell, cancelled await with job settlement, pre-delivery open cancellation
descriptor close.

**Given.** Scripted pool `p`, staged file `fs6_open`, fresh files `fs6_life`, `fs6_conc`, `fs6_cancel`, and
`/proc/self/fd` counts.

**When.** Open `fs6_life` by running its open job; spawn a gated `writeAt`, observe queue size and
`isClosed=no`; spawn `close`, observe queue still 1 and `isClosed=yes`, attempt `readAt` (`.closed`); run the
parked write job, await the write and close, close again, count fds. Open `fs6_conc`, spawn two closes, observe
one queued close job, run it, await both, close again. Open `fs6_cancel`, spawn a write and a close, cancel the
write task, run the parked job, await close and the cancelled await, count fds. Stage `fs6_open`, spawn `open`,
cancel that task, run the open job, count fds.

**Then.** `queueWhilePending=1`, `isClosedBefore=no`, `queueWhileClosing=1`, `isClosedAfter=yes`,
`refusedWhilePending=err:closed`, `writeOutcome=ok:5`, `closeResult=ok:unit`, `closeAgain=ok:unit`,
`queueAfterClose=0`, `fdAfterOpen == fdBase+1`, `fdAfterClose == fdBase`; `concQueueBeforeRun=1`, both
concurrent closes `ok:unit`, `concRepeated=ok:unit`, `concQueueAfter=0`; `cancelWriteAwait=unresolved` (the cancelled
continuation cell was skipped and never delivered), `cancelCloseResult=ok:unit`, `cancelIsClosed=yes`,
`cancelQueueAfter=0`, `cancelFdAfter == fdBase`, and `fs6_cancel` holds `canc` (the job ran despite
cancellation); open cancellation has `openCancelQueueBefore=1`, `openCancelFdUnchanged=yes`,
`openCancelQueue=0`, `openCancelAwait=unresolved` (the cancelled delivery was skipped);
`fs6_life` holds `hello`.

**Why.** Deterministically pins admission-before-submission, close marking `closing` immediately and refusing
new operations, close waiting for pending jobs, exactly one native close (fd returns to baseline), concurrent
close sharing one outcome with one submission, cancellation skipping only the continuation while the job
settles pending/close, and the open-cancellation descriptor close-once path, with no sleeps or races.

**Mock shape.** Scripted zero-worker public pool; real files; public `Task.Async.spawn`/`Task.cancel`/
`isClosed`/`/proc/self/fd`. Negative controls: the unclosed control within the fd counts would show
`fdAfterOpen == fdBase+1`; the refused `readAt` after `close` starts proves the closing phase.

**Command.** `nix develop -c bash tests/filesystem-file-contract.sh FS6`

## FS7 — writeAllAt chunking, refusal channels, mid-loop close progress

**Actor.** The public-API driver with a one-worker pool and a scripted zero-worker pool, plus the shell.

**Boundary.** `File.writeAllAt` multi-chunk success, empty input, first-admission `.error`, mid-loop `.closed`
in `WriteAllResult.failure?` with retained progress, and on-disk read-back.

**Given.** Fresh `fs7_multi`, `fs7_empty`, staged `fs7_ro`, fresh `fs7_app`, and fresh scripted file `fs7_mid`;
the 1600-byte payload is 100 copies of `0123456789abcdef`.

**When.** Write the payload with chunk 300 on a real handle; read size; attempt chunk 0, chunk `2^31`, offset
`2^63`; close and retry; open an empty-target handle and write empty bytes; attempt on read-only and append
handles; on the scripted handle spawn `writeAllAt` with `AAAABBBBCCCC` chunk 4, run chunk 1, flush the
continuation so chunk 2 is queued, spawn `close`, run chunk 2 (which settles close once), await the write and
close.

**Then.** `multiWritten=ok:1600:none`, `multiSize=1600`, `emptyWritten=ok:0:none`; `chunkZero`, `chunkHuge`,
`offsetOverflow` equal `err:os:$einval`; `closedOutcome=err:closed`; `roOutcome=err:os:$ebadf`;
`appendOutcome=err:os:$einval`; `midQueueChunk2=1`, `midIsClosed=yes`, `midQueueBeforeSecond=1`,
`midWritten=ok:8:some_closed`, `midQueueAfter=0`, `midClosedAfter=yes`; `zeroProgressEio=unforced`; on-disk
`fs7_multi` is the exact 1600-byte payload (with mutated-expected control) and `fs7_mid` is exactly
`AAAABBBB` (8 bytes, no rollback of accepted chunks).

**Why.** Pins chunk-loop progress continuation, first-admission error versus post-progress failure channel,
local/cross-handle refusals, the closed-between-chunks outcome with retained accepted bytes, and records the
unforced zero-progress `EIO` mapping.

**Mock shape.** Real temp file plus scripted zero-worker pool for the mid-loop close ordering; shell `cmp` for
bytes. Negative controls: empty input returns `0` while invalid chunks refuse; mutated expected bytes are
rejected.

**Command.** `nix develop -c bash tests/filesystem-file-contract.sh FS7`

## FS8 — ten parallel disjoint-range writers and a partial writer

**Actor.** Ten public-API worker tasks on one shared `File`, plus a partial-writer case, and the shell's
independent read-back.

**Boundary.** Concurrent `File.writeAllAt` on disjoint ranges of one shared handle (slice 1000 bytes, chunk
250 bytes, patterns `A`..`J`), `setLength`, `syncAll`, `close`, per-slice byte verification, partial progress
without rollback.

**Given.** Fresh `fs8_full` and `fs8_partial`, a four-worker pool, one shared handle per case, and the shell's
independently generated expected files.

**When.** Open `fs8_full` read+write+create+truncate; spawn ten workers writing `[i*1000,(i+1)*1000)` with
character `'A'+i` and chunk 250 via `writeAllAt`; await all; read size, sync, close. Open `fs8_partial`,
`setLength 10000`, have nine workers write their slices via `writeAllAt` chunk 250 (each checking
`written == 1000` and no failure), have worker 4 write 250 `Z` bytes at offset 4000 through a caller loop over
`writeAt` until the accepted count reaches 250, then attempt a `writeAt` overflowing `2^63-1`, read size, sync,
close. The shell compares both files byte-for-byte and checks each 1000-byte slice separately.

**Then.** `fullWriteOk=yes`, `fullWorkersOk=10`, `fullSize=10000`, `fullSync=ok:unit`, `fullClose=ok:unit`;
`partialWorkersOk=9`, `partialAccepted=250`, `partialFail=err:os:$einval`, `partialSize=10000`,
`partialSync=ok:unit`, `partialClose=ok:unit`; `fs8_full` is 10000 bytes matching slices `A`..`J` and `wc -c`
equals `fullSize`; each extracted slice matches its expected pattern (no overwrite across slices);
`fs8_partial` is 10000 bytes with slices 0..3 and 5..9 intact, slice 4 holding 250 `Z` bytes followed by 750
zeros; both have a mutated-expected comparator control that must fail.

**Why.** Pins exact concurrent disjoint-range bytes and length on one shared `File` without a cursor, explicit
sync/close, per-slice verification, and that a refused write leaves earlier accepted bytes and other slices
intact with no rollback claim.

**Mock shape.** Real temp files; four-worker public pool; ten spawned worker computations; shell `cmp`, `dd`,
`wc -c`. Negative controls: mutated expected bytes rejected; the overflow refusal beside the accepted 250
bytes.

**Command.** `nix develop -c bash tests/filesystem-file-contract.sh FS8`

## BASE — new-surface observation at `dcc0bdc8929fe5c50b96f3cb1c8180df8b153d22`

**Reachability.** All FS1–FS8 outcomes are `new surface` at base
`dcc0bdc8929fe5c50b96f3cb1c8180df8b153d22`: the intended public boundary (`LeanIn.FS.File`/`Error`/`Bridge`,
`FsError`, `OpenOptions`, opaque `File` operations, `np_file_*`, `file_core`) is absent under any name at that
base. There is no pre-fix assertion red, no staged cut, and no watchdog timeout used as red; the contract is
pinned green on the final bytes.

**Absence evidence.** `tests/filesystem-file-contract.sh BASE` extracts an isolated `git archive
dcc0bdc8929fe5c50b96f3cb1c8180df8b153d22 | tar -x -C <fresh mktemp -d>` outside the repository and requires:
all of `LeanIn/FS/File.lean`, `LeanIn/FS/Error.lean`, `LeanIn/FS/Bridge.lean`,
`leanin-core/c/file_core.c`, `leanin-core/LeanInCore/Native/FileCore.lean`, `tests/filesystem-file-contract.md`,
`tests/filesystem-file-contract.sh` and `tests/filesystem-file-contract.lean` are absent (`filesAbsent=yes`),
the `LeanIn/FS` directory is absent, and a recursive exact-name search over `leanin-core`, `c`, `lakefile.lean`
and `LeanIn` for `LeanIn\.FS|FsError|OpenOptions|writeAllAt|readAt|writeAt|np_file_|file_core` finds zero hits
(`searchAbsent=yes`). The same absence information is available directly with `git show
dcc0bdc8929fe5c50b96f3cb1c8180df8b153d22:LeanIn/FS/File.lean` (fails) and `git grep -nE
'LeanIn\.FS|FsError|OpenOptions|writeAllAt|readAt|writeAt|np_file_|file_core' dcc0bdc8929fe5c50b96f3cb1c8180df8b153d22
-- LeanIn leanin-core c lakefile.lean` (zero hits).

**Detector-validity control.** In the same extracted base tree, the same file query and search find the
byte-pinned existing core symbol and files: `leanin-core/c/sync_core.c` contains `np_sync_chan_new` and
`LeanIn/Runtime/Blocking.lean` declares the `BlockingPool.submit` path (`controlFiles=present`,
`controlSearch=present`). A missing control fails as a setup error (`2`), never as absence.

**Equivalent-exposure check.** The same extracted tree is searched for an equivalent filesystem bridge under
another name with the boundary-delimited set `np_file_[A-Za-z0-9_]*`, `file_core`, `FsError`, `OpenOptions`,
`readAt`, `writeAt`, `writeAllAt`, `FileHandle` and a `LeanIn.FS` namespace, plus a declaration-shape search
for `struct`/`abbrev`/`def`/`inductive`/`namespace File` (so a `BlockingPool` file wrapper would be caught by
its `File` surface); all produce zero hits (`equivAbsent=yes`), and no `LeanIn/FS` directory exists. Lean
core's `IO.FS` is not a combined positional asynchronous bridge, and no `LeanIn` module exposes file
`open`/`readAt`/`writeAt`/`writeAllAt` over a `BlockingPool`.

BASE prints the `record:filesystemfilebase|case=BASE|...` line and exits `0` only when absence, control and
equivalent-exposure check all hold, exits `1` when the surface is present on the nominated base, and exits `2`
on a setup or detector failure. A missing revision, `git`, `tar` or control file is a setup error. BASE is a
base-observation mode, never a scenario Then, and it never fabricates an assertion red.

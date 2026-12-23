# LeanIn asynchronous filesystem and parallel-slice file writes: design and feasibility

Scope: a design and feasibility note for a LeanIn filesystem layer: asynchronous files and sequential stream
wrappers, positional reads and writes for parallel slice writers on one file, open/create, removal, rename,
copy, metadata and directory operations, compared with Tokio's `tokio::fs` surface and mapped onto LeanIn's
caller-owned `BlockingPool`, the planned #311 cooperative blocking token, #308 `IoSource` limits, and the
async stream surfaces. This is a source-grounded engineering argument tied to the base tree
(`552d4ab129803a55a9d78e7bfc9361003194cb59`), not an implemented capability and not a proof. No production
Lean or C code, test, pin or documentation page is changed here, and no measurement or benchmark was run.

## 1. Goal, scope, non-goals and driving 10-slice use case

### 1.1 The driving workload

The driving case is a download or build pipeline writing one output file from **10 parallel slice writers**.
Each writer owns a disjoint byte interval of one shared open file, writes in bounded chunks, and stops when
its slice is accepted. The writers must not interfere through a shared file cursor, must report partial
progress when one fails, and must synchronize the finished file only after all writers join. The same file
also needs ordinary sequential access: reading in order, seeking, writing, flushing buffered wrapper state,
syncing and closing. The note evaluates the explicit allowance that a full Tokio-style asynchronous
filesystem surface is too much for LeanIn and a minimal bridge over the existing caller-owned `BlockingPool`
may be the right answer; it treats that option as a serious candidate, compared against a full Tokio-shaped
abstraction, a pure core-`IO.FS` bridge, and `io_uring`.

### 1.2 What must be answered

1. Tokio's filesystem surface and `File` internals, including blocking-backed I/O and `io_uring` limits;
   applicable LeanIn primitives (`BlockingPool`, #311 `BlockingToken`, #308 `IoSource`, `Runtime.Hooks`,
   `Task.EAsync`/`Cancel`/`Join`, `Runtime.Drain`, `ConnectedStream`, `BufReader`/`BufWriter`, core `IO.FS`).
2. A decisive recommendation, each rejected alternative tied to the mechanism its rejection depends on.
3. Handle, cursor, ownership, positional and open-option semantics for concurrent disjoint slices; lifecycle,
   close/drain, flush versus fsync, cancellation, partial ops, errors, backpressure, platform limits and
   namespace operations.
4. A concrete Lean API/module/native layout sketch with Lake wiring notes; the 10-slice write scenario and
   ordering rules; a two-tier verification strategy; a staged implementation plan with a bounded first slice,
   labelled estimates, risks, explicit non-claims, open decisions and an issue #322 report draft.

### 1.3 Evidence base and limits

Repository anchors are against the base tree and were checked against the cited files. Tokio facts are from
`docs.rs` latest (`1.55.0`) API documentation and upstream master source paths; those live upstream links are
not the repository's vendored Tokio copy. [`tokio-map.md`](../tokio-map.md):1-5 records the repository's
reference-copy provenance (commit `3eb95a40f1b88623470c4e902e2fa90e807fdeed`) and its driver table at `:92-97`;
it is cited only for facts it states. Lean and `Std` provenance is the v4.35.0 release named by
[`lean-toolchain`](../../lean-toolchain):1 and [`decisions.md`](../decisions.md):5. No benchmark, callgrind run
or wall-time measurement was made; quoted counts are structural source facts, not measured speedups. All
engineer-day ranges are estimates, not commitments or measured ratios.

### 1.4 Non-goals

- No production Lean or C code, public API, signature, awaitability row, refusal text, test, fixture, pin,
  manifest or toolchain change in this note; no API sketch here is implemented, advertised or verified.
- No full Tokio clone, no runtime-owned global blocking pool, no buffered shared-cursor `File`, and no
  `io_uring` implementation now; no claim that blocking-backed I/O is faster or slower than a ring.
- No cancellation recall, no preemption of an in-flight syscall, no durability beyond explicit
  `fsync`/`fdatasync`/directory fsync, no Windows or special-file support, and no proof.
- No issue or pull-request state change; section 12 is a draft marked NOT POSTED.

## 2. Tokio filesystem surface and architecture comparison

### 2.1 Surface inventory

`tokio::fs` is behind the `fs` feature (`https://docs.rs/tokio/latest/tokio/fs/index.html`). Free asynchronous
functions: `read`, `read_to_string`, `write`, `copy`, `create_dir`, `create_dir_all`, `remove_dir`,
`remove_dir_all`, `remove_file`, `rename`, `hard_link`, `read_link`, `canonicalize`, `metadata`,
`symlink_metadata`, `set_permissions`, `read_dir`, `try_exists`, plus Unix/Windows symlink variants
(`https://docs.rs/tokio/latest/tokio/fs/fn.read.html` and siblings). Types: `File`, `OpenOptions`,
`DirBuilder`, `FileTimes`, `DirEntry`, `ReadDir` (`https://docs.rs/tokio/latest/tokio/fs/struct.File.html`);
`ReadDirStream` lives in `tokio-stream`, not `tokio::fs`. Every operation reports `std::io::Error`.

The surface mirrors `std::fs` and blocking APIs: `OpenOptions` carries `read`, `write`, `append`, `truncate`,
`create`, `create_new` and platform extensions (Unix `mode`, `custom_flags`); `set_permissions`, `FileTimes`
and `DirBuilder` cover metadata and directory creation. Tokio documents that most operating systems provide no
native asynchronous filesystem API, so `tokio::fs` runs blocking operations on Tokio's blocking pool, and
warns that the functions are for ordinary files, that named pipes/special files can hang shutdown, that
cancelling a future stops waiting but not the underlying blocking operation (a cancelled write may still
write), and that performance requires batching buffered operations (`BufReader`/`BufWriter`)
(`https://docs.rs/tokio/latest/tokio/fs/index.html`).

### 2.2 Tokio `File` internals

- Structure: `File { std: Arc<StdFile>, inner: Mutex<Inner>, max_buf_size: usize }`; `Inner` holds
  `state: Idle(Option<Buf>) | Busy(JoinHandle<(Operation, Buf)>)`, `last_write_err: Option<io::ErrorKind>`, and
  the logical `pos` (`https://raw.githubusercontent.com/tokio-rs/tokio/master/tokio/src/fs/file.rs`).
  `max_buf_size` defaults to 2 MiB.
- Dispatch: `read`, `write` and `seek` use `spawn_blocking`; writes use `spawn_mandatory_blocking` so a write
  is scheduled rather than silently dropped during shutdown. `write` returns after scheduling into the
  internal buffer; `flush` waits for the buffered write to complete.
- Cursor and buffering: buffered read/seek adjusts the logical position by unread buffered bytes; `start_seek`
  errors while an operation is busy. `try_clone` creates a new `File` and `Inner` with local position 0
  sharing the OS handle (the OS cursor is shared; each wrapper's logical position is separate).
- Lifecycle: there is no `Drop` implementation that closes synchronously; pending I/O delays drop and the
  docs say to flush before dropping. `sync_all`, `sync_data`, `set_len`, `metadata`, `set_permissions` and
  `try_clone` lock the inner state and complete in-flight work first. `poll_shutdown` is `poll_flush`, so
  shutting down a `File` through the async writer interface does not close the OS handle. No `AsyncBufRead`
  implementation; buffering is inside `File`.
- Open options: `append` ignores the offset, `create_new` ignores `create` and `truncate`, `truncate` requires
  write, and options follow `std::fs::OpenOptions` per platform.
- Positional operations: there is no public `read_at` or `write_at` on Tokio's `File`; issue #1529 is open
  (`https://github.com/tokio-rs/tokio/issues/1529`) and a pull request for Unix positional operations through
  `spawn_blocking` is open (`https://github.com/tokio-rs/tokio/pull/8235`). Tokio's `File` is a buffered
  shared-cursor type, not a positional one.
- Error handling: a write failure observed by the read path is retained in `last_write_err` and surfaced
  later, so a `File` can carry deferred operation errors across calls.

### 2.3 Tokio runtime limits that shape the comparison

- Blocking pool: separate from async workers, spawned by `spawn_blocking`, and not work-stealing
  ([`tokio-map.md`](../tokio-map.md):107-111); a pool of blocking threads with default maximum 512 threads, a
  10-second keep-alive, and an unbounded queue, where shutdown waits for started blocking jobs
  (`shutdown_timeout` stops waiting, not the job)
  (`https://raw.githubusercontent.com/tokio-rs/tokio/master/tokio/src/runtime/blocking/pool.rs`);
  `spawn_blocking` cannot be aborted once started
  (`https://docs.rs/tokio/latest/tokio/task/fn.spawn_blocking.html`). `tokio::fs` shares this runtime-owned pool.
- Cancellation: the runtime owns the pool and blocking work is not interruptible, so Tokio gives future
  cancellation, not syscall cancellation or recall. LeanIn's base `BlockingPool` has the same property.
- `io_uring`: Tokio exposes it only on Linux and only as an experimental backend; the feature requires
  `--cfg tokio_unstable` and the `io-uring` feature ([`tokio-map.md`](../tokio-map.md):94-99). The upstream
  driver probes for `ENOSYS`/`EPERM` and falls back to the blocking or poll driver, uses a 256-entry ring, and
  covers a subset of operations (many `tokio::fs` operations still use `spawn_blocking` in `src/fs/*.rs`)
  (`https://raw.githubusercontent.com/tokio-rs/tokio/master/tokio/src/runtime/io/driver/uring.rs`;
  `https://raw.githubusercontent.com/tokio-rs/tokio/master/tokio/src/fs/file.rs`). Tokio's `tokio::fs` docs
  describe the module as blocking operations on the blocking pool, and the `io_uring` driver remains unstable
  and partial.

### 2.4 What Tokio did well and what it cost

Tokio buys drop-in Rust familiarity, one `std::io::Error`, a broad namespace, and a buffered `File` whose
`write`/`flush` split hides blocking scheduling. It pays with a runtime-owned pool, a 2 MiB buffer per file,
shared-cursor/buffering state interacting with seek, a deferred write-error field, no public positional I/O,
and completion points that are scheduling rather than kernel acceptance. LeanIn has a caller-owned pool and no
runtime-owned global pool ([`decisions.md`](../decisions.md):179-193), so replicating the runtime-owned parts
would change ownership policy rather than port an algorithm.

## 3. LeanIn primitives and limits map

### 3.1 The caller-owned blocking pool

[`LeanIn/Runtime/Blocking.lean`](../../LeanIn/Runtime/Blocking.lean) already provides the blocking route:

- State/ownership: `PoolState` (`:68-73`) holds a FIFO `Deque (IO Unit)`, `stopping` and `exited` under the
  pool's own `Std.Mutex`; `BlockingPool` (`:75-78`) adds a `Std.Condvar` and the caller-chosen `workers`.
  `BlockingPool.new` (`:130-141`) refuses width zero and starts each worker as
  `IO.asTask … Task.Priority.dedicated` (`:139`), a dedicated OS thread; there is no default/lazy/global pool.
- Queueing/shutdown: `take` (`:89-103`) pops FIFO and parks inside the same critical section; `submit`
  (`:148-160`) appends and notifies unconditionally under the lock, refusing a stopping pool with
  `"BlockingPool.submit: the pool is shutting down"`. `shutdown` (`:182-186`) drains queued jobs;
  `shutdownAndWait` (`:192-196`) waits for every worker to exit, and a job that never returns makes that wait
  unbounded. The queue is unbounded backlog debt recorded by D13 ([`decisions.md`](../decisions.md):179-193, `:260`).
- Submission: `spawnBlockingE` (`:209-229`) takes a caller-owned pool, `Runtime.Hooks` and an `IO α` action,
  registers a liveness witness in `Hooks` (a promise whose derived task `Runtime.pending` reads), submits the
  action, and on completion resolves the witness and delivers the continuation through `ctx.resumeShared` so
  it runs on a carrier, not the pool thread; a failing action is caught into an `Except IO.Error α` value so
  it cannot kill a worker. A stopping-pool submit throw resolves the witness before rethrowing and no job runs.
  `spawnBlocking` (`:237-242`) panics on failure; `submitContinuation` (`:167-177`) and `spawnBlockingDirect`
  (`:258-260`) are a direct route with no promise, fresh token, stop handle or `Hooks` witness, refusing before
  action or delivery on a stopping pool.
- Limits: jobs are not interruptible after start; workers are fixed and not work-stealing; `submit` holds the
  pool lock to append; shutdown waits for running jobs; the pool exposes no file API ([`decisions.md`](../decisions.md):179-193).
  The pool's own header states it is not part of the executor, the model, `Item` or `Hooks`, and its threads
  hold no executor state ([`LeanIn/Runtime/Blocking.lean`](../../LeanIn/Runtime/Blocking.lean):51-52).

The design treats the pool as a **caller-provided execution route**, not a filesystem owner: the file layer
captures or is passed a pool, submits one blocking syscall job per operation, and uses the existing
`spawnBlockingE` witness and `ctx.resumeShared` route so cancellation semantics are the runtime's own.

### 3.2 The planned #311 cooperative token (not on this base)

`BlockingToken` does not exist in the base tree (no definition in `LeanIn/` or `leanin-core/`); it is tracked
separately as issue #311 ([`ROADMAP.md`](../../ROADMAP.md):15-25). Its stated shape is additive: an opaque
token with interruption query/request and optional watch/unwatch, a typed interrupted outcome, token-taking
spawn helpers while existing `spawnBlocking`/`spawnBlockingE` stay unchanged, accepted interruption
persisted, no preemption, and cooperative checkpoints. For files this gives a useful but limited checkpoint:
check before submitting a syscall and between chunks of `writeAllAt`/copy; an in-flight `pread`, `pwrite` or
`fsync` still runs to completion and cannot be recalled. A file layer that wants token checkpoints depends on
#311 as a later additive stage.

### 3.3 `#308` `IoSource` refuses regular files

[`LeanIn/Runtime/Io.lean`](../../LeanIn/Runtime/Io.lean):11216-11224 describes `IoSource` (defined at `:11257`)
as an opaque source for a pollable Linux descriptor on one runtime loop; it binds to the calling thread's loop
(or default context), sets the descriptor non-blocking on its shared open-file description, and carries at most
one outstanding wait, read or write. `IoSource.maxReadSize` is 4 MiB (`:11262-11264`), `adopt`/`register` are
`:11338-11347`,
and a loop holds at most 256 source slots with `ENOMEM` on exhaustion ([`interface.md`](../interface.md):1257-1259,
[`decisions.md`](../decisions.md):927-929). Regular files are not pollable through libuv's `uv_poll_t` and are
refused with `EPERM` by contract: [`tests/pollable-fd-contract.md`](../../tests/pollable-fd-contract.md):202-230
(PF2), `:362-393` (PF8), and `:443-446` (regular files intentionally refused with `EPERM`, not a supported mode).

`IoSource` is unsuitable for files: it cannot register a regular file, is loop-bound rather than pool-bound,
allows one outstanding byte operation, caps a read at 4 MiB, has no positional offset, no `fsync`/`fdatasync`,
no explicit regular-file close, and its 256-slot capacity is a loop resource unrelated to slice writers. Files
need the blocking-pool path, not the pollable-descriptor path.

### 3.4 Task, cancellation and hooks

`Task.EAsync ε α` is `Task.Async (Except ε α)` ([`LeanIn/Task/Error.lean`](../../LeanIn/Task/Error.lean):23), so
an error-carrying operation is an ordinary Async computation whose failure is a value. `Task.Cancel` exposes
`set`/`isSet` ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):911-915), `watch` (`:944`), `unwatch`
(`:977`) with exactly-once wait actions, and `cancel` (`:1004`). `Runtime.Hooks`
([`LeanIn/Runtime/Leaf.lean`](../../LeanIn/Runtime/Leaf.lean):61-67) holds the registrations `Runtime.pending`
reads; a blocking job resolves its own promise and its bind callback enqueues the token-gated item for a
carrier rather than touching the registry. `Runtime.Leaf.cancel`/`race` are at `:415-433`.

The consequence for files: cancelling the awaiting computation skips its continuation (the deferred item is
stamped with `ctx.cancel`), but the submitted pool job still runs. Any handle bookkeeping that must happen
regardless of whether the awaiter listens (admission release, close-after-last-operation, native close)
belongs in the **job action on the pool thread**, not only in the caller's continuation.

### 3.5 `Runtime.Drain` as a lifecycle precedent, not a drop-in

[`LeanIn/Runtime/Scope.lean`](../../LeanIn/Runtime/Scope.lean):194-221 defines `Drain.CloseKind`, `Report` and
`Policy` (`settle`, `cancelAfter`, `abort`); `:289` is opaque `Drain`, `:415` the ticket, `:427-455` `settle`,
`:466-469` `new`, `:477-490` `admit`, `:495-496` `stopAccepting`, and `:510-566` `close`. A `Drain` admits
tickets, stops accepting, and closes under a policy; `settle` is first-wins; `close` waits for every accepted
ticket to settle; a cancellation request does not settle a ticket whose action cannot be cancelled. The
admission-and-close pattern is worth borrowing, but instantiating `Drain` directly for `File` is not the fit:
file pool jobs are uncancellable once started, `Drain`'s cancellation hooks add a clock/timer dependency and
counts a handle does not need, `Drain.close` returns a report rather than owning a descriptor and scheduling
one native close, and concurrent/idempotent close callers need a shared stored outcome. The note borrows the
vocabulary and builds a smaller handle state machine in `LeanIn/FS/Bridge.lean`; a common admission primitive
could be adopted later.

### 3.6 `ConnectedStream`, `BufReader` and `BufWriter` are network-shaped

[`LeanIn/Net/Transport.lean`](../../LeanIn/Net/Transport.lean):110-151 defines `Transport` and `:153-198`
`ConnectedStream ε α` (`read`, `write` returning accepted `Nat`, `flush`, `close`, optional `recv?`, `recvUntil?`,
`finish?`); `FinishError` is at `:200`. Its contract is for connected byte streams: a `write` error is terminal
and must not be retried, `close` releases the stream, `finish?` is a write-side half-close leaving the read
side open, and optional cancelable reads race stop/deadline and restore unreturned bytes.

[`LeanIn/Net/BufReader.lean`](../../LeanIn/Net/BufReader.lean):1-44 is a one-consumer buffered reader keeping
an `unread` suffix in an `IO.Ref`, explicitly unsynchronized for concurrent reads. [`LeanIn/Net/BufWriter.lean`](../../LeanIn/Net/BufWriter.lean):1-58
is a one-operation-at-a-time buffered writer with a threshold, terminal stream failure, `.busy` admission and
`finish`/`close` ordering; `WriterError` is at `:76`. Both assume a network-like carrier: one consumer, busy
admission, terminal write errors, half-close, and no seek, positional operations, `fsync`/`fdatasync` or
durability. A file is not a `ConnectedStream` in that sense; section 5.4 defines sequential wrappers that own an
explicit cursor and explains why they are not `ConnectedStream` conformances and what an adapter could look like.

### 3.7 Lean core `IO.FS` gaps

Lean v4.35.0 core `IO.FS` (`lean-toolchain`:1, provenance [`decisions.md`](../decisions.md):5) serves simple
path/whole-file work, but cannot serve this design:

- `IO.FS.Handle` is opaque with **no explicit close**: the descriptor closes when the last reference is dropped
  by GC, with no deterministic point and no close error. Reads/writes are cursor-based and buffered; `flush`
  pushes the buffer, `rewind` resets the cursor, `truncate` applies at the cursor. There is **no arbitrary
  seek**, no positional `pread`/`pwrite`, no `readAt`/`writeAt`, no `fsync`/`fdatasync`, and no way to write a
  disjoint slice without owning/rewinding the shared cursor.
- `IO.FS.Mode` is fixed (`read`, `write`, `writeNew`, `readWrite`, `append`) without combinations such as
  read+append or read+write+create without truncate.
- Namespace: `realPath`, `removeFile`, `removeDir`, `createDir`, `rename`, `hardLink`, `createTempFile`,
  `createTempDir`, `createDirAll`, `removeDirAll`, externs `readDir`, `metadata`, `symlinkMetadata`;
  `Metadata` exposes `accessed`, `modified`, `byteSize`, `type`, `numLinks` but no permissions/inode/mode;
  `FileRight` with `setAccessRights` changes rights by path; there is **no symlink creation and no readlink**.
- `IO.Error` carries `osCode` constructors (`noFileOrDirectory`, `permissionDenied`, `alreadyExists`,
  `invalidArgument`, `resourceExhausted`, `inappropriateType`, `interrupted`, ... plus `userError`) but no
  independent typed errno channel for concurrent per-operation diagnostics.
- Paths must be NUL-checked before C-string copies; `Process.spawn` already does this locally
  ([`LeanIn/Net/Process.lean`](../../LeanIn/Net/Process.lean):102-137) and file paths need the same. LeanIn's
  supported build is Linux/POSIX; Windows is not supported at this base.

A pure `IO.FS` bridge is therefore rejected as the core implementation: it cannot express explicit close,
positional parallel writes, arbitrary seek, durability sync or symlink/readlink, and its buffered shared cursor
makes 10 disjoint slice writers on one handle unsafe or serialized.

## 4. Recommendation and alternatives evaluated

### 4.1 Recommendation

**Recommend the minimal bridge model**: a small Lean filesystem layer whose operations submit **one blocking
POSIX syscall job** to a **caller-owned `BlockingPool`**, complete through the existing
`spawnBlockingE`/`ctx.resumeShared` continuation route, and expose an opaque `File` handle built on a small
Linux/POSIX native core (`leanin-core/c/file_core.c` with externs in `leanin-core/LeanInCore/Native/FileCore.lean`).
Keep the surface minimal and explicit: `OpenOptions` and `open`; positional `readAt`/`writeAt`/`writeAllAt`,
`append` for `O_APPEND` handles, `setLength`, `size`/`metadata`, `syncAll`, `syncData`, `close`, `isClosed`;
path-based namespace operations and a Lean-composed chunked `copy`; later optional single-consumer
`FileReader`/`FileWriter`/`FileStream` wrappers
owning an explicit Lean cursor and optional #311 token checkpoints. No full Tokio clone, no runtime-owned pool,
no buffered shared-cursor `File`, and no `io_uring` now.

### 4.2 Why not a full Tokio-style filesystem abstraction

A full clone would add a runtime-owned/default blocking pool, a buffered `File` (2 MiB buffer, shared logical
cursor), a scheduling-vs-completion split between `write` and `flush`, `try_clone`, full `OpenOptions` platform
flags, and the complete `tokio::fs` namespace. LeanIn has no runtime-owned global blocking pool: the pool is
caller-owned and explicitly shut down, and a default/global pool would contradict that ownership model
([`decisions.md`](../decisions.md):179-193, `Blocking.lean:130-141`). The driving workload needs **explicit
positional writes on one shared handle**, which Tokio's public `File` does not offer
(`https://github.com/tokio-rs/tokio/issues/1529`), so a faithful clone would still need the positional extension
plus buffer/cursor interaction for every operation. The full abstraction's real purchase is API familiarity,
one error shape, and buffered sequential convenience; none justifies a runtime-owned pool, per-file hidden
buffering, shared-cursor seek rules and a broad platform surface before a consumer exists. Sequential
convenience can be added later as thin wrappers over positional operations.

### 4.3 Why not a pure `IO.FS`-only bridge

The rejection depends on core `IO.FS`'s opaque GC-closed handle, cursor-only buffered I/O and missing surface
(section 3.7): no explicit close means no deterministic drain or close error; no positional `pread`/`pwrite`
means 10 slice writers cannot write disjoint ranges on one handle without serializing a shared cursor; no
arbitrary seek blocks sequential wrappers; no `fsync`/`fdatasync` removes durability; no symlink/readlink
leaves the namespace incomplete. A pure wrapper could cover simple whole-file conveniences, but not the driving
scenario, and would create an API that appears file-capable while lacking the properties defined here. Such
convenience wrappers could coexist later, but not as the core.

### 4.4 Why not `io_uring` now

`io_uring` is Linux-only, needs a new ring setup/teardown, completion pump and buffer/file-table lifetime
discipline, and faces `io_uring_disabled` sysctls, container seccomp filters, and `ENOSYS`/`EPERM` fallback
([`decisions.md`](../decisions.md):145;
`https://raw.githubusercontent.com/tokio-rs/tokio/master/tokio/src/runtime/io/driver/uring.rs`). Tokio's
experimental backend is behind `--cfg tokio_unstable` and the `io-uring` feature
([`tokio-map.md`](../tokio-map.md):94-99), covers only part of the operation surface, and leaves many operations
on `spawn_blocking`
(`https://raw.githubusercontent.com/tokio-rs/tokio/master/tokio/src/runtime/io/driver/uring.rs`;
`https://raw.githubusercontent.com/tokio-rs/tokio/master/tokio/src/fs/file.rs`). For 10 slice writers, a small
pool of blocking threads already performs `pwrite`/`pread`/`fsync` work without a new completion pump;
correctness does not depend on a ring, and
a ring multiplies lifecycle, cancellation, buffer-ownership and portability work. Reopen only if measurement on
a representative workload shows blocking-pool dispatch or syscall overhead dominates and the project accepts a
Linux-only ring with explicit fallback; no speedup is claimed either way.

### 4.5 Comparison summary

| Option | Mechanism | What it buys | Why not now |
| --- | --- | --- | --- |
| Minimal bridge over caller-owned `BlockingPool` + POSIX core | One syscall job per op; explicit positional ops; Lean handle state; native `file_core.c` | Deterministic close/sync, parallel disjoint writes, no global pool, libuv-free build | Recommended; cost is explicit lifecycle and syscall surface to implement/test |
| Full Tokio-style `tokio::fs` clone | Runtime-owned/default pool, buffered shared-cursor `File`, broad free functions | API familiarity, buffered sequential convenience | Conflicts with callers owning the pool; no public positional I/O; buffer/cursor/error complexity not needed |
| Pure core `IO.FS` bridge | Wrap existing `IO.FS` only | No new native code | No explicit close, seek, pread/pwrite, fsync/fdatasync, symlink/readlink; cannot serve parallel slices or durability |
| `io_uring` now | Ring pump over Linux kernel | Different syscall dispatch; completion batching | Linux/unstable/fallback constraints, new pump and lifetime work, partial coverage, no measured need |

### 4.6 Why a minimal native POSIX core is required

The minimal native core is required: core `IO.FS` cannot express explicit close, positional `pread`/`pwrite`,
arbitrary seek independent of the OS descriptor, `fsync`/`fdatasync`, the `fstat` fields needed for regular-file
validation and metadata, symlink/readlink, or directory sync. The native core stays small: raw Linux/POSIX
wrappers returning `errno`/counts with EINTR retry, and no policy, buffering, scheduling or handle state in C.
The Lean bridge owns flags, admission, close sequencing and error mapping.

## 5. Handle, cursor, positional and open semantics

### 5.1 Handle ownership and concurrency

- `File` is an opaque Lean handle with a private representation: a `Std.Mutex` state plus the pool and hooks
  captured at `open`. There is no hidden global pool; operations use the caller-supplied pool/hooks. A `File`
  must not outlive its pool/hooks; closing handles before pool shutdown is a caller obligation.
- States: `open` (fd present, admitting), `closing` (close requested, new operations refused `.closed`, admitted
  operations drain), and `closed` (native close attempted/completed, no new operations). Admission increments
  `pending` before submission; the **pool job action** decrements it when the syscall returns (not the caller
  continuation), records the result and notifies close waiters. This matters because cancelling the awaiting
  computation skips the continuation while the syscall still finishes.
- Concurrency: disjoint byte ranges are safe concurrently on one shared handle because all reads/writes are
  positional (`pread`/`pwrite`) and the Lean state lock is held only for admission/settle/close transitions,
  never across the syscall. There is no shared cursor. Overlapping concurrent ranges are outside the contract:
  POSIX promises no serialization or last-writer-wins outcome, and chunks may interleave at kernel granularity.
- No fd reuse while admitted: `close` waits for `pending` to reach zero before the one native close, so the
  kernel cannot reuse the descriptor number while a job still references it. The job closure captures the
  handle/native state.
- Finalizer: an object finalizer is only a **leak backstop**, not an implicit close guarantee. It must not close
  a fd with pending admitted operations and must never be relied on for ordering or errors; explicit `close` is
  required.

### 5.2 Open options

`OpenOptions` fields: `read`, `write`, `append`, `truncate`, `create`, `createNew`, `mode : Nat := 0o644`.
Validation happens in Lean before submission:

- At least one of `read`, `write`, or `append` must be requested; `write` or `append` grants write access.
- `append` adds `O_APPEND` to write access: with `read` the flags are `O_RDWR | O_APPEND`, otherwise
  `O_WRONLY | O_APPEND` (whether or not `write` is also set). On an append handle only `File.append` may write
  (`readAt` still works when `read` is set; `writeAt`/`writeAllAt` are refused `.os EINVAL`); `File.append` on a
  handle without `append` is refused locally `.os EINVAL`.
- `create`, `createNew` and `truncate` require write access (write or append), otherwise local `.os EINVAL`
  (matching std/Tokio). `createNew` sets `O_CREAT | O_EXCL` and ignores `create` and `truncate`; `create` sets
  `O_CREAT`; `truncate` sets `O_TRUNC`.
- `mode` is passed only when creating; values above `0o7777` are refused locally as `.os EINVAL`; the process
  umask still applies.
- Native open always ORs `O_CLOEXEC` and `O_NONBLOCK`; `O_NONBLOCK` has no effect on a regular file but guards
  against blocking open on a FIFO/special path before the post-open check.
- After `open`, `fstat` on the returned descriptor requires `S_ISREG`. A directory is closed once and refused
  `.os EISDIR`; any other non-regular file (FIFO, socket, device) is closed once and refused `.os EINVAL`.
  Directories go through namespace operations. Checking the opened descriptor (not the path) is race-safe.
- Paths are Lean `String`s interpreted as UTF-8 bytes; an embedded NUL is refused locally before any C string
  copy (`.os EINVAL`), matching the `Process.spawn` precedent ([`LeanIn/Net/Process.lean`](../../LeanIn/Net/Process.lean):102-137).
  Empty paths are left to the OS unless a later convenience wrapper refuses them.

### 5.3 Positional semantics

Positional `File` data operations take an explicit byte offset and never touch a cursor; `File.append` is the
one non-positional data operation, using kernel append ordering on an `O_APPEND` descriptor:

- `readAt (f : File) (offset : UInt64) (maxBytes : Nat) : Task.EAsync FsError (Option ByteArray)`: offsets are
  bounded to `Int64` max (`offset > 2^63 - 1` refused locally `.os EINVAL`); `maxBytes` must be `1 .. 2^31 - 1`
  (refused locally otherwise). One `pread` attempt; `none` means 0 bytes read (EOF); `some bytes` is non-empty
  and may be shorter than `maxBytes`; reading past EOF returns `none`; a read on a write-only handle is refused
  `.os EBADF`. `pread` does not mutate the OS offset.
- `writeAt (f : File) (offset : UInt64) (bytes : ByteArray) : Task.EAsync FsError Nat`: one `pwrite` attempt;
  returns accepted bytes (0 for empty input, short counts are normal and the caller loops). Offsets and
  `offset + size` are bounded to `Int64` max (overflow checked; invalid refused locally `.os EINVAL`). Writing
  past EOF extends sparsely with a zero-filled gap. `writeAt`/`writeAllAt` on an `append` handle are refused
  locally `.os EINVAL` because Linux `pwrite` on an `O_APPEND` descriptor ignores the offset and appends; use
  `File.append` on append handles. A write on a read-only handle is refused `.os EBADF`.
- `File.append (f : File) (bytes : ByteArray) : Task.EAsync FsError Nat`: one native `write(2)` job on an
  `O_APPEND` descriptor, with no offset; returns accepted bytes (0 for empty input, short counts are normal and
  the caller loops). Refused locally `.os EINVAL` on a handle without `append`. Same cancellation/partial-prefix
  caveat as `writeAt`: a cancelled await does not recall the admitted `write(2)` job. On an append handle this
  is the only write operation; `writeAt`/`writeAllAt` remain refused `.os EINVAL`, and with `read` also set
  `readAt` remains available.
- `writeAllAt (f : File) (offset : UInt64) (bytes : ByteArray) (chunk : Nat := 1048576)` loops over `writeAt`
  in chunks, advancing by accepted bytes and looping on short writes. It reports progress rather than hiding
  it: the sketch returns `WriteAllResult { written : Nat, failure? : Option FsError }` in the success channel,
  with `.error` reserved for refusals before any bytes are admitted (closed handle, invalid offset, append or
  access refusal, pool stopping). Zero progress for a non-empty remaining chunk is an `.os EIO` failure; EINTR
  is retried natively. With a #311 token (later stage), the token is checked before submission and between
  chunks; interruption stops the loop with `failure? = some .cancelled` and the bytes accepted so far.
  `writeAllAt` never rolls back accepted bytes.
- Composition semantics: `writeAllAt`, `copy` and `removeDirAll` are Lean compositions of admitted
  single-syscall operations, not native single jobs; each chunk (or namespace step) is admitted and settled
  independently. A concurrent `close` between chunks can complete once no chunk is in flight and the next chunk
  admission is refused `.closed`: `writeAllAt` reports that refusal through `WriteAllResult.failure?` with the
  bytes already accepted in `written`, and only a refusal of the first admission, before any bytes are
  submitted, is `.error`. `copy` similarly stops with a partial destination and returns the refusal;
  `removeDirAll` stops at the first refused namespace step.
- `setLength (f : File) (length : UInt64) : Task.EAsync FsError Unit` uses `ftruncate` to truncate or extend
  (sparse zero-filled extension); it requires write access (`.os EBADF` otherwise) and bounds length to `Int64`
  max. It is independent of any cursor; racing truncation with writes is outside the contract.
- Completion versus durability: a successful `writeAt`/`writeAllAt` means the kernel accepted the bytes
  (normally into the page cache), not durability. There is no hidden write buffer in `File`; durability needs
  explicit `syncAll`/`syncData`.

### 5.4 No shared cursor; sequential wrappers own a cursor in Lean

`File` has **no cursor API**: the native core offers positional `pread`/`pwrite` and a single `write` used only
for `O_APPEND` handles; there is no `read` or `lseek` on the shared file offset. A non-append `File`
descriptor's OS offset stays unused, while append handles rely on kernel append behavior. Sequential access is
provided by optional single-consumer wrappers in a later stage:

- `FileReader` holds a `File` and a private `offset : UInt64`. `read maxBytes` calls
  `File.readAt f offset maxBytes`; on `some bytes` it advances `offset` by `bytes.size`, on `none` it leaves it
  unchanged. `seek (whence : SeekFrom)` (`set` absolute, `current` signed delta, `end` signed delta from
  `File.size`) validates the result in `0 .. Int64.max` and returns the new offset; seeking past EOF is allowed
  (reads return `none`, writes extend sparsely). `close` delegates to `File.close`.
- `FileWriter` holds a `File`, a private `offset : UInt64` and an optional buffer (unbuffered first). `write
  bytes` calls `File.writeAt f offset bytes`, advances by the accepted count and returns it; `writeAll` uses
  `writeAllAt` over chunks; `seek` behaves as for `FileReader`. `flush` on an unbuffered writer completes
  immediately with no native call (writes were already submitted); a buffered variant pushes buffered bytes
  through `writeAllAt` at the cursor. `flush` is **never** `fsync`/`fdatasync`; `syncAll`/`syncData` stay explicit.
- `FileStream` holds a `File` and one explicit cursor with `read`, `write`, `seek`, `flush` and `close` for
  sequential bidirectional callers; its cursor is shared only between its own operations, and `flush` is not
  durability.
- Single-consumer rule: wrapper cursors are ordinary Lean fields, not internally locked; concurrent calls
  through one wrapper are outside the contract (a buffered wrapper may add `.busy` admission later). The cursor
  advances when the await result is delivered, so cancelling an awaiting computation skips delivery and leaves
  the cursor at the pre-call offset even though the job may have written bytes; **positional operations are the
  cancellation-friendly surface**, and a caller that may cancel a sequential wrapper operation must reconcile
  its cursor (`seek`/`size`/re-read).
- Why wrappers are **not** `ConnectedStream` conformances: `ConnectedStream` has no seek, positional offset,
  `fsync`/`fdatasync` or durability contract, models a terminal write error and optional half-close `finish?`,
  and `BufReader`/`BufWriter` assume network-like one-consumer buffering. If a consumer later needs a
  `ConnectedStream`-generic file, a small adapter over `FileReader`/`FileWriter` can map `read`/`write` to
  cursor operations, `flush` to wrapper flush (still not durability), `close` to `File.close`, and omit
  `finish?` (reporting `.unsupported`); it must document that `syncAll` is outside the stream interface.

## 6. Lifecycle, durability, cancellation, errors, limits and namespace operations

### 6.1 Ownership and close/drain

- Admission: an operation takes the handle lock briefly, refuses `.closed` if closing/closed, else increments
  `pending` and releases the lock before running the syscall job. If the pool refuses submission because it is
  stopping, the bridge catches the refusal, decrements `pending` and returns `.runtime` (the submission throw
  becomes a value, not an escaped async failure). The job action runs the syscall, then takes the handle lock
  to record the result and decrement `pending`; if `pending` reaches zero with a close waiting, the last settling
  job claims the close transition and performs the one native `::close` on the pool thread before releasing
  close waiters.
- `close`: under the handle lock, if already closing/closed, join the existing outcome; else set `closing`
  (new operations get `.closed`). If `pending == 0`, claim and run the single native close on the pool; if
  `pending > 0`, the last settling job performs it. Exactly one native close occurs; all close callers share one
  `Task.Join`/stored outcome; repeated close returns that outcome without another syscall (success stays success;
  a close failure is reported to all waiters and the handle is marked closed regardless, with no retry).
  Concurrent close calls are first-wins on the transition and observe one result. Cancelling a close waiter
  skips only that continuation: close still proceeds and the handle remains closed. `isClosed` is a synchronous
  observation true once `closing` is set, including while operations drain.
- Close error policy: `close` is not retried on `EINTR` (POSIX leaves descriptor state ambiguous); it is attempted
  once, the handle becomes closed, and errno is reported. Read/write/sync syscalls retry `EINTR` natively.
- Pool shutdown: a submitted job runs to completion and cannot be recalled; `shutdownAndWait` waits for queued
  and running jobs (`Blocking.lean:182-196`), so a stuck regular-file syscall (for example on a hung network
  filesystem) can make shutdown unbounded. Closing after the pool begins stopping is an open decision (section
  11.3).

### 6.2 Flush, fsync, datasync, directory sync and length

- There is no `flush` on `File`: every `writeAt` is a direct `pwrite` and every `append` a direct `write(2)` into
  the kernel and there is no hidden Lean buffer. `flush` exists only on a buffered sequential wrapper and means
  pushing wrapper bytes into the kernel; it is not durability.
- `syncAll` is `fsync(fd)` (data, metadata, size); `syncData` is `fdatasync(fd)` (data plus metadata needed to
  retrieve it). Both are pool jobs, retry `EINTR` natively, and map failures to `.os errno`. Call them after all
  writers join and final chunks return accepted counts; syncing while later writes are still being submitted
  does not guarantee those later writes become durable. Closing does not imply durability, and syncing after
  close is impossible on that handle.
- `syncDir (path)` opens the directory with `O_RDONLY | O_DIRECTORY | O_CLOEXEC` (plus non-blocking hygiene),
  runs `fsync` on the directory descriptor and closes it. Directory fsync makes created, renamed, removed or
  linked entries durable on Linux filesystems; filesystems without support return `.os EINVAL` or another errno,
  reported rather than hidden. A durable replace procedure: write a temporary file, `syncAll`, `close`, `rename`,
  then `syncDir` on the parent directory.
- `setLength`/truncation: `ftruncate` changes length; `syncAll` (or `syncData` for size relevant to retrieval)
  makes the new length durable. Extension is sparse, not a space preallocation guarantee; `fallocate` is not in
  the first version.
- `File.size` and `File.metadata` submit one `fstat` job on the handle (admitted like other operations; refused
  `.closed` once closing), returning the `Metadata` fields of §6.7.

### 6.3 Cancellation and partial operations

- Cancellation of the awaiting computation stops waiting and skips its continuation, as the runtime's
  deferred-item cancellation does (`LeanIn/Runtime/Blocking.lean:28-34`). A submitted syscall job cannot be
  stopped, interrupted or recalled once started; a cancelled read may still complete, and a cancelled write may
  still write an unknown prefix. `writeAllAt` stops submitting further chunks after the cancelled await (its
  loop continuation never resumes), but its in-flight chunk `pwrite` job runs to completion. Accepted bytes are not
  rolled back; the file may contain a partial slice, and the caller reconciles with `size`/read-back or discards
  a temporary file. There is no transactional multi-write or rollback.
- Cancellation never corrupts handle state: the pool job action still settles `pending`, releases close waiters
  and records the result even if no continuation consumes it. Closing still waits for that job.
- #311 cooperative token integration (later stage) adds `.cancelled`: check before submission (no syscall if
  already interrupted) and between `writeAllAt`/copy chunks; an interruption observed while a syscall is in
  flight is persisted/observed after it returns, with no preemption or recall. Existing APIs stay unchanged;
  token-taking helpers are additive.
- Partial operations: `readAt` may return a short non-empty chunk; `writeAt` may accept a short prefix;
  `writeAllAt` returns `WriteAllResult.written` for partial progress, and a failed `pwrite` has no accepted
  count of its own while earlier chunks remain counted. `WriteAllResult` is delivered only if the waiter is not
  cancelled; a cancelled waiter receives no progress value even if bytes landed.

### 6.4 Error taxonomy

```lean
inductive FsError where
  | os (errno : Int32) (message : String)
  | closed
  | cancelled
  | runtime (message : String)
```

- `.os errno message` carries Linux/POSIX `errno` from native code and a human-readable message. Local argument
  validation (offset overflow, zero/oversized read size, invalid `OpenOptions`, append `writeAt`, non-append
  `File.append`, NUL path, non-regular open) also uses `.os` with `EINVAL`/`EISDIR`/`EBADF` and a precise
  message, so callers branch on errno without parsing prose. Errno constants come from the native
  header/value accessor; Lean does not hardcode numbers.
- `.closed` is returned for an operation on a closing/closed handle before submission. `.cancelled` is produced
  only by an explicit cooperative token interruption checkpoint in the later #311 stage; ordinary awaiting-task
  cancellation skips the continuation and delivers no value.
- `.runtime message` is for bridge/runtime-level refusals not expressible as OS errno: pool-stopping
  submission refusal (preserving the pool message), a converted submission throw, a mismatched native
  completion, or an internal invariant violation.
- `EINTR` is retried natively for `pread`, `pwrite`, `fsync`, `fdatasync` (and other interruptible read/write/
  sync syscalls), not for `close`; a retry preserves the positional offset. There is no promise of Tokio's
  `std::io::ErrorKind` compatibility or classification; `FsError` is LeanIn's typed channel. Namespace/path
  errors come from native `errno` (`ENOENT`, `EEXIST`, `ENOTDIR`, `ENOTEMPTY`, `EACCES`, `EROFS`, `ELOOP`,
  `EINVAL`, ...), with operation and path context in the message where useful.

### 6.5 Backpressure and queue limits

There is no internal per-file queue or buffer: each admitted single-syscall operation submits one job to the
shared `BlockingPool` (`writeAllAt`, `copy` and `removeDirAll` are Lean compositions of such jobs, one per
chunk or namespace step). In-flight concurrency is bounded by active caller tasks and pool width, while the
pool queue is the existing unbounded FIFO (`Blocking.lean:89-103`; [`decisions.md`](../decisions.md):179-193,
`:260`). Callers
that want bounded work bound their own concurrency (for example one outstanding operation per slice writer and a
chosen number of active writers). `BlockingPool.shutdownAndWait` waits for queued jobs and workers; a stuck
syscall hangs shutdown, and a stopping pool refuses new submissions (the bridge converts that to `.runtime`).
Bounding `BlockingPool.submit` is a separate deferred item; this design adds no second queue or semaphore.

### 6.6 Platform limits and special files

- Linux/POSIX only; no Windows path or `OpenOptions` flags, no portability layer.
- Regular files only for `File`: open validates `S_ISREG` on the opened descriptor and refuses directories and
  all special files. Ordinary files avoid a worker parked in a FIFO/device read/write or a blocked FIFO open,
  which would hang pool shutdown; `O_NONBLOCK` during open is an additional guard. Directories use explicit
  path-based operations, not the `File` handle.
- Supported filesystems are whatever POSIX syscalls the host mounts provide; network filesystems can make
  blocking calls slow or unkillable, and directory fsync support varies by filesystem.
- Paths are UTF-8, NUL-free strings; non-UTF-8 paths/filenames are not representable. No ACLs, extended
  attributes, file locking (`flock`/`fcntl` locks), `mmap`, `sendfile`, `copy_file_range`, `fallocate`, or
  openat-based directory handles in v1.

### 6.7 Directory and namespace operations

Each namespace operation is one pool job (path NUL validation first) or a Lean composition over those jobs:

- `metadata` (`stat`, follows symlinks) and `lstat`/`symlinkMetadata` (does not follow) return
  `Metadata { fileType : FileType, size : UInt64, mode : UInt32, inode : UInt64, device : UInt64,
  modifiedSec : Int64, modifiedNsec : Int64 }`; `FileType` covers file, directory, symlink and other.
- `readDir (path)` returns a snapshot `Array DirEntry` of the directory at job time, excluding `.` and `..`, in
  kernel/unspecified order (callers sort if needed). Entries carry name and, when available, file type; callers
  needing authoritative metadata call `lstat`. The directory is opened and closed inside the job; errors are `.os`.
- `mkdir (path) (mode := 0o755)`, `mkdirAll (path) (mode := 0o755)` (existing directory is success; existing
  non-directory or non-directory component fails with the errno), `removeFile`, `removeDir` (non-empty fails
  `ENOTEMPTY`), `removeDirAll` (recursive from `lstat`/`readDir`/`removeFile`/`removeDir` for cancellation
  checkpoints and errno context; symlinked directories are removed as symlinks and never followed; path-based
  traversal races with concurrent mutation are documented), `rename`, `hardLink`, `symlink`, `readLink`,
  `canonicalize` (like `realpath`), `chmod`, and `syncDir` as above.
- `copy (src) (dst) (chunk := 1048576)` is a Lean composition: open source read-only and destination
  write/truncate/create, loop `readAt` into `writeAllAt` at increasing offsets, check #311 token/cancellation
  between chunks, close both handles in all paths, return bytes copied. No native `sendfile`/`copy_file_range`;
  the user-space loop is cancellable between chunks and works across local filesystems. It copies bytes only
  (no mode/timestamps unless added by the caller), is not atomic (failure leaves a partial destination; copy to
  a temporary path and `rename` + `syncDir` for replace-in-place), and self-copy is outside the contract.
- Optional later directory handles (`openDir`/`openAt`) would remove path-race windows; not required for v1.

## 7. Concrete API, module and native layout sketch

### 7.1 Lean modules

New Lean modules would live under `LeanIn/FS/` (a new top-level glob added to Lake later; not in this change):

- **`LeanIn/FS/Error.lean`**: `inductive FsError | os (errno : Int32) (message : String) | closed | cancelled |
  runtime (message : String)`; `FsError.invalidArgument (message : String) : FsError` (native `EINVAL` value);
  `FsError.isClosed`, `isCancelled`, `errno? : FsError → Option Int32`, internal `FsError.ofIO`/message helpers.
- **`LeanIn/FS/File.lean`**:
  - `structure OpenOptions where read write append truncate create createNew : Bool := false; mode : Nat := 0o644`
    with `OpenOptions.default` and `OpenOptions.validate`; `opaque File` (private representation: fd, access
    flags, `BlockingPool`, `Runtime.Hooks`, `Std.Mutex` handle state).
  - `def open (pool : BlockingPool) (hooks : Runtime.Hooks) (path : String) (opts : OpenOptions := {}) :
    Task.EAsync FsError File`
  - `def File.readAt (f : File) (offset : UInt64) (maxBytes : Nat) : Task.EAsync FsError (Option ByteArray)`
  - `def File.writeAt (f : File) (offset : UInt64) (bytes : ByteArray) : Task.EAsync FsError Nat`
  - `def File.append (f : File) (bytes : ByteArray) : Task.EAsync FsError Nat`
  - `structure WriteAllResult where written : Nat := 0; failure? : Option FsError := none`
  - `def File.writeAllAt (f : File) (offset : UInt64) (bytes : ByteArray) (chunk : Nat := 1048576) :
    Task.EAsync FsError WriteAllResult`
  - `def File.setLength (f : File) (length : UInt64) : Task.EAsync FsError Unit`; `def File.size (f : File) :
    Task.EAsync FsError UInt64`; `def File.metadata (f : File) : Task.EAsync FsError Metadata`
  - `def File.syncAll (f : File) : Task.EAsync FsError Unit`; `def File.syncData (f : File) :
    Task.EAsync FsError Unit`; `def File.close (f : File) : Task.EAsync FsError Unit`;
    `def File.isClosed (f : File) : IO Bool` (synchronous, no syscall); later `LeanIn/FS/Stream.lean` with
    `FileReader`, `FileWriter`, `FileStream`, `SeekFrom` and optional buffered variants.
- **`LeanIn/FS/Namespace.lean`**: `inductive FileType | file | directory | symlink | other`;
  `structure Metadata` (type, size, mode, inode, device, modification times); `structure DirEntry`;
  `def stat`, `def lstat`, `def readDir`, `def mkdir`, `def mkdirAll`, `def removeFile`, `def removeDir`,
  `def removeDirAll`, `def rename`, `def hardLink`, `def symlink`, `def readLink`, `def canonicalize`,
  `def chmod`, `def syncDir`, `def copy` (all taking the caller's `BlockingPool` and `Runtime.Hooks`, returning
  `Task.EAsync FsError ...`). A `DirBuilder` convenience is not required in v1; `mkdir`/`mkdirAll` cover it.
- **`LeanIn/FS/Bridge.lean`** (internal): handle state and admission/close transition; path NUL check and
  UTF-8 copy; `OpenOptions` to POSIX flags and validation; job dispatch around `spawnBlockingE`/
  `submitContinuation` that admits under the handle lock, converts a stopping-pool submission throw into a
  settled `.runtime` result, and records completion in the job action on the pool thread; native errno/completion
  to `FsError` mapping; shared close completion. No hidden global pool: each operation uses the pool/hooks
  captured by `File` or passed explicitly to a namespace function.

### 7.2 Native core

`leanin-core/c/file_core.c` (new file, not in this change) with Lean bindings in
`leanin-core/LeanInCore/Native/FileCore.lean`:

- Thin POSIX wrappers, libc only, no libuv and no pthread dependency: descriptor/file `open(path, flags, mode)`,
  `pread`, `pwrite`, `write`, `fstat`, `ftruncate`, `fsync`, `fdatasync`, `close`; namespace `stat`, `lstat`,
  directory open/read/close for the snapshot, `mkdir`, `unlink`, `rmdir`, `rename`, `link`, `symlink`, `readlink`,
  `realpath`/canonicalize, `chmod`, directory `fsync`; errno constants needed by the Lean bridge (`EINVAL`,
  `EISDIR`, `EBADF`, `EINTR`, or a header/value accessor so Lean does not duplicate numbers).
- ABI sketch: functions return `errno` (0 success, positive errno failure) with out-parameters for counts/handles/
  buffers, or a small result scalar; `off_t` is 64-bit on the supported 64-bit Linux build (`_FILE_OFFSET_BITS=64`
  where needed); sizes are checked against `size_t`; buffers are borrowed during the call and copied into a
  returned `ByteArray` before the job returns. Read, write and sync wrappers retry `EINTR` internally; `close` is
  not retried; no wrapper loops to complete a short transfer. `open` is followed by `fstat` and regular-file
  validation in the same native job (close on refusal).
- Paths arrive as UTF-8 bytes already NUL-checked by Lean and copied to NUL-terminated C strings; readlink/
  realpath use bounded/growing buffers and free native allocations before returning. Symbols use the `np_file_*`
  naming family (matching `np_sync_*`); no file-layer scheduler, mutex, buffering or handle policy in C.

### 7.3 Lake wiring notes

- Root [`lakefile.lean`](../../lakefile.lean):56-64 adds `.submodules `LeanIn.FS` to the `LeanIn` globs.
  `productionNativeLibs` (`:17-22`) adds `"file_core"`. `coreLeanObjectPaths` (`:24-35`) adds the core
  `LeanInCore/Native/FileCore.c.o.export` object. `interpreterLinkArgs` (`:37-50`) currently selects
  `coreLibDir` only for `sync_core`; adding `file_core` requires treating both core native archives as
  core-package libraries (for example a small `coreNativeLibs` list), so the shared loader still folds every
  production archive into one `--load-dynlib` entry.
- [`leanin-core/lakefile.lean`](../../leanin-core/lakefile.lean):15-21 adds `extern_lib file_core` compiling
  `c/file_core.c` with `-fPIC` and the Lean include directory, no `-pthread`, archived as
  `leanin-core/.lake/build/lib/libfile_core.a`.
- Default `nix develop -c lake build LeanIn` stays libuv-free: `file_core.c` links only libc and is reached only
  by the new `LeanIn.FS` modules; the existing interpreter-loader contract
  ([`tests/interpreter-loader-contract.md`](../../tests/interpreter-loader-contract.md)) will need its
  archive-folding checks updated in the implementation item that adds the archive. No Lake wiring changes here.

## 8. Parallel 10-slice write scenario and ordering rules

### 8.1 Scenario

1. A caller creates a target file with `OpenOptions { read := true, write := true, create := true,
   truncate := true }` (no `append`), or opens an existing file read+write; if the final length is known it may
   call `setLength` to establish the size and sparse holes, otherwise writing the last slice extends the file.
2. Ten workers start (for example ten Lean async tasks, bounded to pool width by caller choice). Worker `i` owns
   the disjoint slice `[i*S, (i+1)*S)` for fixed slice length `S` and processes bounded chunks (for example
   1 MiB) with `File.writeAllAt` at the explicit slice offset, or `File.writeAt` in its own loop.
3. Each worker has **at most one outstanding operation** on the shared `File`: it awaits one
   `writeAt`/`writeAllAt` result before issuing the next chunk. All workers share the `File` value (no clone, no
   shared cursor). Admission is per call under the handle lock and every syscall is a `pwrite` at the worker's
   explicit offset, so workers never interfere in Lean and the kernel sees disjoint ranges.
4. A worker stops issuing chunks on the first error or interruption and records progress (prior chunks plus
   `WriteAllResult.written` for the failing call). Other workers continue unless the caller cancels them; after
   all stop or join, the caller applies its failure policy (discard/remove a temporary file, or report partial).
5. After all ten join successfully, one `syncAll` (or `syncData` for data-only durability) covers all accepted
   writes, then `close`. For atomic replace-into-place publication the target is a temporary name; after
   `syncAll` and `close`, `rename` to the final name and `syncDir` the parent directory.
6. Verification checks exact length and every byte of every slice (read-back or hashing by the fixture) and that
   no slice overwrote another.

### 8.2 Ordering, completion and durability rules

- **Disjoint ranges are the contract.** Worker `i` writes only inside `[i*S, (i+1)*S)`. Overlapping writes by
  different workers are outside the contract: POSIX gives no serialization or last-writer-wins guarantee for
  concurrent overlapping `pwrite`, and the kernel may split large requests, so overlapping writers may
  interleave bytes arbitrarily. Callers needing deterministic overlay semantics serialize those writes.
- **No shared cursor.** `pwrite` does not mutate the file offset and `File` exposes no cursor, so ordering is
  determined only by offset ranges and the kernel's handling of concurrent writes, not by a cursor lock.
- **Admission and completion.** An operation completes in Lean when its pool job returns and the `File` handle
  settle step records the syscall result; a successful `writeAt` means the kernel accepted those bytes into the
  file/page cache, not durable storage. A worker may issue its next chunk as soon as the previous
  `writeAt`/`writeAllAt` returns an accepted count. `writeAllAt` is a Lean composition of independently admitted
  chunk `pwrite` jobs, so a concurrent `close` between chunks can complete and the next chunk admission is
  refused `.closed`, reported through `WriteAllResult.failure?` with the bytes already accepted.
- **Durability ordering.** No write is durable until `syncAll`/`syncData` returns successfully after all writes
  it covers are accepted. `syncData` covers data and metadata needed to retrieve it; use `syncAll` when
  metadata durability matters. Directory entries for create/rename/remove need `syncDir` on the affected
  directory; `syncDir` after `rename` publishes the durable entry.
- **Cancellation and failure cleanup.** Cancelling a worker's await skips its continuation (no further chunks),
  but its in-flight chunk `pwrite` job runs to completion and may have written a prefix; no rollback. To
  stop the batch, cancel or stop awaiting the other workers, wait for their in-flight jobs to settle, then close
  the handle; closing waits for all admitted jobs (`pending == 0`) before native close. The partial file is
  removed or kept by caller policy. A cancelled `close` wait does not undo close.
- **Append handles.** `append` refuses `writeAt`/`writeAllAt` locally (`EINVAL`), so sequential append callers
  use `File.append`: one `write(2)` job on an `O_APPEND` descriptor, where the kernel places each write at the
  current end of file and no offset is supplied. This is not positional slices; a handle opened with both
  `append` and `read` may still call `readAt`. A short append count is normal and the caller loops; cancellation
  leaves the same partial-prefix caveat as other writes, with no rollback. A handle without `append` refuses
  `File.append` locally (`EINVAL`).

## 9. Contract and verification strategy for a future implementation

No contract, fixture, driver or test is added or run by this note. A future implementation item would use the
repository's existing idiom ([`tests/pollable-fd-contract.md`](../../tests/pollable-fd-contract.md); Markdown
scenarios in `tests/`, adjacent shell fixture, standalone Lean driver where needed). Two tiers separate
deterministic lifecycle reasoning from real syscall behavior.

### 9.1 Tier 1: deterministic lifecycle and scripted-backend contracts

Proposed shape (unrun proposal): `tests/fs-contract.md`, `tests/fs-contract.sh`, and standalone Lean driver
`tests/fs-contract.lean` invoked as `nix develop -c bash tests/fs-contract.sh FS1` (and other scenario ids). No
live clock, network or external model; scripted completion gates make interleavings deterministic.

- An internal scripted backend (same operation signatures as the native core) parks jobs on `IO.Promise`/
  `Task.Join` gates controlled by the driver; the native contract does not change. Scenarios:
  1. Admission/close ordering: a submitted operation completes after `close`; `close` sets closing, later
     operations get `.closed`, close waits for the admitted job, native close is called exactly once after it
     settles, and all close waiters observe one outcome.
  2. Concurrent close: two close callers race with a pending operation; first-wins closing, one native close,
     same outcome, second close submits nothing.
  3. Cancellation/abandonment: a caller's await is cancelled while its job is parked; the job settles in the
     pool action, `pending` reaches zero, `close` completes, and no continuation is delivered.
  4. Submission refusal: a stopping pool refuses submit; the bridge converts the throw to `.runtime`, decrements
     `pending`, and leaves close able to complete; no native syscall runs.
  5. Partial read/write and error mapping: scripted short read (`some` then `none`), short `pwrite`, `EINTR`
     retry before success, non-retryable errno to `.os`, zero-progress non-empty write to `.os EIO`; offset
     overflow, zero/oversized read, NUL path, invalid options, append `writeAt` and access refusals are local.
  6. `writeAllAt` progress/chunk boundary: a failing middle chunk yields `WriteAllResult.written` equal to prior
     accepted bytes and `failure? = some e`; a #311-stopped/cancelled chunk loop reports persisted progress.
- These assert behavior at the verification boundary with a fake backend for external syscalls; a watchdog
  bounds a hang as a setup failure, never a passing outcome.

### 9.2 Tier 2: real temporary-file contracts at the public API

Proposed second family in the same `tests/fs-contract.md`/`.sh` fixture (or adjacent `tests/fs-file-contract.*`),
using fresh temporary directories and real Linux files:

- Open/options: read, write, read+write, append, truncate (requires write), create, createNew (exclusive;
  ignores create/truncate), mode/umask, regular-file refusal for a directory (`EISDIR`) and FIFO (`EINVAL`,
  opened non-blocking so the fixture cannot hang), NUL-path local refusal before submission, no leaked fd.
- Positional: `readAt` within/beyond EOF (`none` beyond), short reads with small `maxBytes`, `writeAt` at
  explicit offsets, writing past EOF producing sparse zero-filled extension, `setLength` truncation/extension,
  access refusals, append-handle positional refusal.
- Sequential wrappers (when implemented): cursor advancement on short reads/writes, seek `set`/`current`/`end`,
  seek past EOF, `flush` no-op versus `syncAll`/`syncData`, post-close `.closed`, idempotent close, cancellation
  cursor caveat.
- 10-writer disjoint-slice contract: create one target file, 10 workers with disjoint ranges and 1 MiB (or
  fixture-sized) chunks, join, `syncAll`, `close`, verify exact bytes and length against expected content;
  include a partial-writer/failure case checking progress and no-rollback expectation, and an overlap case
  documented as outside the contract.
- Durability/namespace: `syncAll`/`syncData` succeed; `syncDir` on created/renamed directory succeeds or reports
  the filesystem errno; `mkdir`/`mkdirAll`, `readDir` snapshot, `removeFile`, `removeDir` (`ENOTEMPTY`),
  `removeDirAll` (symlink not followed), `rename`, `hardLink`, `symlink`/`readLink`, `canonicalize`, `chmod`,
  `metadata`/`lstat`, and `copy` (partial-failure non-atomicity documented, not asserted atomic).
- Close/drain concurrency: close with an outstanding write job, concurrent close, post-close `.closed` on every
  operation, `isClosed` transitions; pool-shutdown refusal once the stopping-pool close policy is decided; a
  stuck syscall is bounded by the watchdog as setup/limit observation, not timing assertion.

### 9.3 Gates

- Run each contract on final bytes after the last edit; build the driver's import target first and re-check on a
  clean build tree where the repository's build-state rule applies. First-slice gates: Tier 1 scenarios green;
  10-writer real-file scenario green with exact byte/length verification; non-regular refusal prompt with no
  hang and no leaked fd; default `lake build LeanIn` remains libuv-free and the interpreter-loader contract is
  updated for the new archive. No existing behavior contract is weakened and no new framework is introduced;
  commands above are proposed and unrun for this note.

## 10. Staged implementation plan, estimates and stop/go gates

Every duration is an **estimate only** (engineer-days), not a commitment, schedule promise or measured speedup;
Stage 0 plus Stage 1 is the bounded first slice; totals are `9-16` engineer-days and the first slice is `4-8`.

### Stage 0 — Native POSIX file core and Lake wiring: `0.5-1` engineer-day

- Likely files: `leanin-core/c/file_core.c`, `leanin-core/LeanInCore/Native/FileCore.lean`,
  `leanin-core/lakefile.lean` (`extern_lib file_core`), root `lakefile.lean` (`productionNativeLibs`,
  `coreLeanObjectPaths`, `interpreterLinkArgs`), and a native probe/fixture in a future item.
- Observables/gate: open/read/write/positional `pread`/`pwrite`/`fstat`/`ftruncate`/`fsync`/`fdatasync`/`close`
  wrappers, regular-file validation/non-regular refusal, EINTR retry, errno constants, no libuv/pthread, archive
  folding; a standalone native probe exercises every wrapper on temporary files and a FIFO, default `lake build
  LeanIn` stays libuv-free, and the interpreter-loader contract is updated and green. Stop if errno/offset ABI or
  archive folding cannot stay libuv-free.
- Main risk: Lean C ABI/errno conventions, 64-bit offset handling, loader archive selection.

### Stage 1 — `File` bridge, open/positional ops/sync/close, lifecycles and 10-writer contract: `3.5-7` engineer-days

- Likely files: `LeanIn/FS/Error.lean`, `LeanIn/FS/File.lean`, `LeanIn/FS/Bridge.lean`, root `lakefile.lean`
  glob, proposed `tests/fs-contract.md`, `tests/fs-contract.sh`, `tests/fs-contract.lean`.
- Observables/gate: `OpenOptions` validation/flags; `open` regular-file refusal; handle admission/close state
  machine; `readAt`, `writeAt`, `writeAllAt` with progress, `setLength`, `size`, `metadata`, `syncAll`,
  `syncData`, `close`, `isClosed`; Tier 1 lifecycle contracts and the 10-writer disjoint-slice real-file contract
  with exact byte/length verification, all green on final bytes; close waits for admitted jobs and closes once;
  non-regular refusal cannot hang; pool refusal becomes `.runtime`; build stays libuv-free. Stop if close/
  admission ordering cannot be deterministic with cancellation delivery or conflicts with pool shutdown.
- Main risk: close/drain ordering across pool threads and cancelled continuations; settling state in the job
  action; fd lifetime and error mapping.

### Stage 2 — Namespace, metadata, copy and directory sync: `2-3.5` engineer-days

- Likely files: `LeanIn/FS/Namespace.lean`, native namespace bindings in `file_core.c`/`FileCore.lean`, contract
  scenarios for metadata/readDir/removal/rename/link/symlink/readlink/canonicalize/chmod/syncDir/copy.
- Observables/gate: metadata/lstat/file type, readDir snapshot, mkdir/mkdirAll, remove*, rename/hardLink/symlink/
  readLink/canonicalize/chmod, `syncDir`, path NUL validation and errno mapping, chunked `copy` with
  cancellation checkpoints and documented partial/non-atomic semantics; contracts green on temporary
  directories, `removeDirAll` never follows symlinked directories, directory fsync errors surfaced, Stage 1
  contracts unchanged.
- Main risk: path-based TOCTOU races in recursive operations, readlink/realpath buffers, directory-fsync support.

### Stage 3 — #311 cooperative token integration and optional sequential/buffered wrappers: `2-3` engineer-days

- Likely files: `LeanIn/FS/Error.lean`/`Bridge.lean` (token-taking helpers), `LeanIn/FS/Stream.lean`
  (`FileReader`, `FileWriter`, `FileStream`, optional buffered variants), contract scenarios.
- Observables/gate: additive token-taking helpers using #311 `BlockingToken` checkpoints before submission and
  between chunks with persisted `.cancelled`, no preemption/recall; sequential wrapper cursor/seek/read/write/
  flush/sync/close semantics, single-consumer rule and cancellation cursor caveat, no `ConnectedStream` conformance
  required; #311 landed with a stable API, token contracts green, Stage 1/2 APIs unchanged, wrappers cover
  seek/short ops/flush-vs-sync/post-close. Stop if #311 cannot integrate without changing existing blocking
  helpers or wrapper semantics need an unjustified buffering contract.
- Main risk: #311 timing/API; wrapper cancellation/buffering edges; wrappers mistaken for durable streams.

### Stage 4 — Stress, documentation, and issue report: `1-1.5` engineer-days

- Likely files: stress contracts/fixtures in `tests/`, reader-facing documentation updates in
  `docs/interface.md` and related pages (future item), an issue #322 outcome report.
- Observables/gate: repeated concurrent close/open/write/remove stress with no fd leak or lost close; docs and
  awaitability rows for the implemented surface; test/benchmark records if any (none required for a first slice);
  explicit limits carried forward; stress and selected contracts green on final bytes, documentation matches the
  implemented surface, async-primitives governance checks stay green, open decisions resolved or carried as
  documented limits.
- Main risk: stress flakes from real filesystem timing, documentation mismatch, scope creep into `io_uring`,
  directory handles or platform extensions.

Total: `9-16` engineer-days; first slice (Stage 0 + Stage 1): `4-8` engineer-days. Estimates only. Standard
gates apply to a future implementation: a behavior contract at the public boundary for each new externally
visible outcome (file and namespace semantics), focused docs/awaitability checks for API documentation, and no
claim of proof or runtime guarantees beyond tested boundaries.

## 11. Risks, explicit non-claims and open decisions

### 11.1 Risks

- **Stuck syscall and pool shutdown.** A regular file on a hung network filesystem can block `pwrite`, `fsync`
  or `close`; the job cannot be recalled, `BlockingPool.shutdownAndWait` waits for it (`Blocking.lean:192-196`),
  and shutdown can hang. Refusing non-regular files removes the known FIFO/device hang, not network hangs.
- **Unbounded blocking queue.** `BlockingPool` has an unbounded FIFO and O(length) append under its lock
  ([`decisions.md`](../decisions.md):179-193, `:260`); this design adds no per-file queue/cap, so callers bound
  their own concurrency.
- **Cancellation after submission.** A cancelled write may still write, partial prefixes have no rollback, and a
  cancelled close wait does not undo close; `writeAllAt` progress is not delivered to a cancelled waiter.
- **Close/drain and fd lifetime.** Closing before admitted jobs settle could let the kernel reuse the fd number
  and send a late syscall to another open file; settling `pending` in the pool job and closing only at zero
  prevents this, but a mistake in that ordering would be a serious bug. Concurrent close must share exactly one
  native close; a close failure also leaves descriptor state uncertain by POSIX.
- **Pool stopping and close.** A close after pool shutdown begins may be refused (inline fallback versus
  finalizer/process exit is an open decision). Post-open `fstat` refuses non-regular files, though some device
  opens could still be slow with `O_NONBLOCK`; refusal must close once and not leak.
- **Directory durability and path races.** `syncDir` may fail on some filesystems; path-based namespace operations and recursive `removeDirAll` are subject to TOCTOU races with concurrent mutation; no openat handles.
- **Linux errno and `pwrite` behavior.** Errno values and Linux's `pwrite`-on-`O_APPEND` are platform facts that local validation and append refusal depend on; no Windows portability.
- **#311 dependency and finalizer nondeterminism.** Token checkpoints depend on #311 landing; a GC finalizer can
  only be a backstop and relying on it leaks descriptors or closes at arbitrary times.
- **No benchmark evidence.** No wall-time, throughput, contention or buffer-sizing measurement was run; no
  performance claim is made for blocking-pool dispatch versus `io_uring` or buffered wrappers.

### 11.2 Explicit non-claims

- No production code, public API, signature, awaitability row, refusal text, typed outcome, test, fixture, pin,
  manifest or toolchain change is made by this note; nothing here is an implemented route.
- No full Tokio compatibility, no `std::io::ErrorKind` compatibility, no `tokio::fs` clone, no runtime-owned or
  global blocking pool, and no `io_uring` implementation or performance comparison; no speedup/ratio/threshold claim.
- No cancellation recall or preemption of an admitted syscall, and no rollback of partial writes.
- No durability promise beyond explicit successful `fsync`/`fdatasync`/directory fsync; close does not imply
  durability; `flush` on a buffered wrapper is not durability.
- No Windows support, no special-file (`File`) support, no ACL/xattr/mmap/locking support, no `sendfile`/
  `copy_file_range`/`fallocate` in v1, no non-UTF-8 path support.
- No proof, no weak-memory/linearizability claim, no measurement, and no claim that section 12's draft was posted.

### 11.3 Open decisions

Each decision names the premise that would reopen or settle it:

1. **#311 token-taking API and ordering.** Helper names, token ownership, watch/unwatch semantics and whether an
   in-flight result reports `.cancelled` or the raw result when the token was set after submission depend on
   #311 landing; reopen when its design is fixed. The file layer stays additive.
2. **Error-constructor final shape.** Raw `Int32` errno plus message versus a typed errno subset, and which local
   refusals are `.os` versus `.runtime`, settles after first consumers exist; reopen if consumers need
   exhaustive errno branching or a cross-platform variant (`std::io::ErrorKind` compatibility is not a goal).
3. **Close on a stopping pool.** Choose (a) refusing `.runtime` with finalizer/process exit as leak backstop, or
   (b) best-effort inline native close when the pool is stopping and no jobs are pending; premise: whether a
   carrier must never run a file syscall even in shutdown. Reopen at implementation; a future pool
   shutdown-drain hook could close idle handles.
4. **Sequential/buffered wrappers.** Whether `FileReader`/`FileWriter`/`FileStream` and a buffered writer are
   needed, their buffer size/busy policy, and whether a `ConnectedStream` adapter is wanted; reopen when a
   consumer needs stream-generic composition or buffered throughput (positional `File` suffices for 10 writers).
5. **Directory handles versus path-based namespace.** Whether `openat`-style handles remove enough path races and
   repeated resolution to justify the surface; reopen under concurrent hostile mutation or a measured
   resolution-cost concern (path-based v1 covers ordinary use).
6. **Per-file in-flight cap and bounded pool.** Whether a handle caps admitted jobs or relies on caller bounding
   and a future bounded pool; reopen when that item lands or callers cannot bound concurrency (D13 debt,
   [`decisions.md`](../decisions.md):260).
7. **Preallocation.** Sparse `setLength` is v1; whether `fallocate`/`posix_fallocate` is needed; reopen if the
   workload measures space fragmentation or allocation issues.
8. **`io_uring` trigger.** Reopen only if a representative measured workload shows blocking-pool dispatch/syscall
   overhead dominates and the project accepts a Linux-only ring with explicit fallback and new lifetime/
   completion work. No such measurement exists here.

## 12. Issue #322 report draft (unposted)

**NOT POSTED - draft only.** Issue: #322 (`scidonia/leanin`).

Draft text:

> A design note for a LeanIn asynchronous filesystem and parallel-slice file writes is at
> `docs/notes/LeanIn_AsyncFilesystem_Design.md` (base `552d4ab129803a55a9d78e7bfc9361003194cb59`).
>
> Recommendation: do not clone Tokio's full asynchronous filesystem surface now. Use a minimal asynchronous
> bridge over the caller-owned `LeanIn.Runtime.BlockingPool` plus a small Linux/POSIX native file core
> (`leanin-core/c/file_core.c`, `leanin-core/LeanInCore/Native/FileCore.lean`), exposing an opaque `File` with
> positional `readAt`/`writeAt`/`writeAllAt`, `append`, `setLength`, `size`/`metadata`, `syncAll`/`syncData`,
> `close`/`isClosed`, and path-based namespace operations. Optional later `FileReader`/`FileWriter`/`FileStream`
> wrappers own an explicit Lean cursor; `flush` on a buffered wrapper pushes buffer state, not `fsync`. No
> runtime-owned/global pool, no buffered shared-cursor `File`, no `io_uring` now.
>
> Alternatives evaluated: (a) the minimal bridge (recommended); (b) a full Tokio-style `tokio::fs` clone with
> runtime-owned pool, 2 MiB buffered `File`, shared cursor, `try_clone` and full namespace, rejected because
> LeanIn's pool is caller-owned, Tokio's public `File` has no positional `read_at`/`write_at`, and buffer/cursor/
> pool complexity does not serve the 10-writer case; (c) a pure core `IO.FS` bridge, rejected because
> `IO.FS.Handle` has no explicit close, arbitrary seek, positional `pread`/`pwrite`, `fsync`/`fdatasync`, or
> symlink/readlink, with fixed modes and cursor-only buffering; (d) `io_uring`, rejected for now because it is
> Linux-only, experimental/conditional in Tokio, needs a new ring completion/buffer lifetime layer, partially
> covers the surface, and has no measured justification (no speedup claimed either way).
>
> Key semantics: `File` has no shared cursor and supports concurrent operations on disjoint ranges; offsets are
> explicit and bounded to `Int64` max; `writeAt`/`writeAllAt` are refused on `append` handles, which write through
> `File.append` (one `write(2)` job on an `O_APPEND` descriptor; refused on non-append handles); open ORs
> `O_CLOEXEC|O_NONBLOCK` then `fstat`-refuses non-regular files; close sets closing, refuses new operations
> `.closed`, waits for admitted jobs, and closes the fd exactly once (concurrent/idempotent close shares one
> outcome; close-wait cancellation does not undo close); writes complete on kernel acceptance, not durability;
> `syncAll`/`syncData`/`syncDir` are explicit; awaited cancellation cannot recall an admitted syscall and may
> leave a partial prefix with no rollback; #311 `BlockingToken` checkpoints are an additive later stage; the
> pool queue stays unbounded and a stuck syscall can hang shutdown; Linux/POSIX regular files/directories only,
> no Windows or special files.
>
> 10-slice scenario: open/create/truncate a non-append read+write file, optionally `setLength` to final size,
> 10 workers over disjoint `[i*S, (i+1)*S)` ranges with at most one outstanding operation per worker using
> 1 MiB chunks, join, then one `syncAll` (or `syncData`) and `close`; for replace-into-place, write a temporary
> file, sync, close, rename, then `syncDir` the parent. Verify exact bytes/length; overlapping writes are outside
> the contract; failure/cancellation leaves a partial prefix and cleanup removes/discards the temp file.
>
> Staged estimates (engineer-days, estimates only, not commitments): Stage 0 native POSIX core + Lake wiring
> `0.5-1`; Stage 1 `File` bridge/open/positional/sync/close + deterministic contract + 10-writer real-file
> contract `3.5-7` (first slice total `4-8`); Stage 2 namespace/metadata/copy/dir sync `2-3.5`; Stage 3 #311
> token integration + optional sequential/buffered wrappers `2-3`; Stage 4 stress/docs/issue report `1-1.5`;
> total `9-16`.
>
> Open decisions: #311 token API/ordering; final `FsError` errno/constructor shape; close on a stopping pool
> (inline fallback versus refusal + finalizer/process exit); sequential/buffered wrappers or a `ConnectedStream`
> adapter; directory handles versus path-based namespace; per-file in-flight cap/bounded pool; preallocation;
> and the measurement trigger to reopen `io_uring`.
>
> No production code, public API, test, fixture, pin, manifest or toolchain change is made or proposed here; no
> benchmark or measurement was run.

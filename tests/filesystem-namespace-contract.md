# Asynchronous filesystem namespace contract

`LeanIn.FS.Namespace` is an opt-in public surface (`import LeanIn.FS.Namespace`, not re-exported by
`LeanIn.lean`) over a caller-owned `LeanIn.Runtime.BlockingPool`/`Hooks`, reusing `LeanIn.FS.File`'s
`FileType`/`Metadata`/`FsError` channel and extending the native `LeanInCore.Native.FileCore` wrappers with thin
libc-only namespace calls (`np_file_stat`, `np_file_dir_open`/`next`/`close`, `np_file_mkdir`, `np_file_unlink`,
`np_file_rmdir`, `np_file_rename`, `np_file_link`, `np_file_symlink`, `np_file_readlink`, `np_file_realpath`,
`np_file_chmod`, `np_file_sync_dir`) and errno accessors (`errnoEinval`, `errnoEisdir`, `errnoEbadf`, `errnoEio`,
`errnoEnoent`, `errnoEexist`, `errnoEnotdir`, `errnoEnotempty`, `errnoEloop`, `errnoEnametoolong`, each read as
`errno* 0`). No namespace function captures a global or runtime-owned pool, and no `.closed`/`.cancelled` outcome
is produced (there is no handle argument); `.cancelled` stays reserved.

Every function validates its arguments locally (a NUL byte in any path operand, a mode above `0o7777`, a copy
chunk outside `1..2^31-1`, `createDirAll`/`removeDirAll` empty or root `/` paths) with `.os EINVAL` before any
submission. Each single-syscall operation submits one job to the caller's pool, registers a `Hooks` liveness
witness, converts a stopping-pool submission refusal into a delivered `.runtime` carrying
`"BlockingPool.submit: the pool is shutting down"` verbatim, catches job exceptions as `.runtime`, and maps a
negative native result through `FsError.native` to `.os <positive errno>`. `stat` follows symlinks, `lstat` does
not, `metadata` is an alias for `stat` (so its failures carry the `stat:` context). `readDir` returns one job's
snapshot of the directory, excluding `.` and `..`, with `DirEntry { name, fileType : Option FileType }` (`none`
when `d_type` is `DT_UNKNOWN`); its opaque `DIR*` handle is opened, read and `closedir`-ed inside that job on
every path. `createDirAll` walks slash-separated prefixes, accepts an existing directory unchanged, refuses an
existing non-directory leaf with `.os EEXIST "createDirAll: path exists and is not a directory"`, and returns
`.os ENOTDIR "createDirAll: path component is not a directory"` when a non-directory intermediate component
(regular file or symlink, with no symlink following) blocks traversal. `removeDirAll` is narrow and safe:
it refuses empty and all-`/` paths locally, never follows a symlink at any level (a top-level or nested symlink
is unlinked as a link, its target untouched), strips a trailing `/` from the top-level path so a top-level
symlink is unlinked rather than resolved, refuses a non-symlink non-directory top target with `.os ENOTDIR`
without removal, walks with `lstat`/`readDir`/`unlink`/`rmdir`, stops at the first error and does not roll back.
`rename`/`link`/`symlink`/`readLink`/`canonicalize`/`chmod`/`syncDir` are single jobs with OS semantics;
`readLink`/`canonicalize` grow a buffer 4096 -> 65536 bytes inside the job. `copy` is explicit, bytes-only,
chunk-defaulted (1 MiB) and non-atomic: it validates chunk then both paths before any open, opens source then
destination (`write+create+truncate`, default mode `0o644`), loops `readAt`/`writeAllAt`, closes destination then
source on every non-cancelled path, and reports close errors on success without masking prior errors. `copy` is
a Lean composition over `File`: source/destination open and data failures retain the underlying `File`
operation context (for example `File.open:` or the directory refusal message), while `copy`'s own local
validation and close/cancellation errors carry `copy:`. `createDirAll`, `removeDirAll` and `copy` check
cancellation between steps/chunks; a pre-set token at the synchronous first checkpoint returns `.runtime
"LeanIn.FS.<op>: awaiting computation cancelled"`; ordinary await cancellation skips the continuation after an
admitted job, leaving partial state and (for `copy`) its two descriptors open until process exit.

## Limits

- Path-based composition has no `openat`/fd-relative handles: concurrent mutation of a tree (for example
  swapping a directory for a symlink between steps) can escape the intended `removeDirAll` tree; callers need
  exclusive control. No stream/buffered/seek wrapper change, no `sendfile`/`copy_file_range`, no `io_uring`,
  FUSE, Windows, Sealean, pthread or libuv dependency in the native file core, and no `Awaitable` instance or
  machine-direct classifier row is added.
- `copy` is not atomic: any failure leaves a partial/truncated destination; use temp + `rename` + `syncDir` to
  replace in place. `src == dst` is outside the contract. Bytes only: mode, timestamps, owner and xattrs are not
  copied. Cancelled or mid-copy stopping paths leave descriptors until process exit (best-effort close like
  P322 `File.open`).
- `DirEntry.fileType` can be `none` when the filesystem reports `DT_UNKNOWN`; the contract records
  `dtypeKnown=no` as a host limit rather than silently passing. Non-UTF-8 directory names and link targets are
  refused with a clean `FsError` (never a panic); fixtures use ASCII/UTF-8 names and targets.
- Unforced arms: destination-then-source close-error precedence on successful `copy` and a forced mid-chunk
  read/write failure cannot be forced on a normal temp filesystem without fault injection; the record marks them
  `unforced`. Permission-based "unremovable child" is not asserted because tests may run as root; NS4 uses a
  deterministic scripted-pool first-error stop instead.
- A Linux host prerequisite supplies `/proc/self/fd`, `git`, `tar`, `mktemp`, `cmp`, `wc`, `cat`, `stat`,
  `readlink`, `timeout`, `chmod`, `ln`, `mkdir`, `rm`, `cp`, `dd` and `tr` (checked upfront for NS1-NS10); their
  absence is a setup error (`2`), never a silent pass. BASE checks `git`, `tar` and `grep`. No live clock,
  sleep, timing/latency assertion, network, model or external service is used; the watchdog only bounds a hang
  as a setup failure.

## Public surface observed

```lean
namespace LeanIn.FS
structure DirEntry where
  name : String
  fileType : Option FileType
  deriving Repr, BEq

def stat         (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError Metadata
def lstat        (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError Metadata
def metadata     (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError Metadata
def readDir      (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError (Array DirEntry)
def createDir    (pool : BlockingPool) (hooks : Hooks) (path : String) (mode : Nat := 0o755) : EAsync FsError Unit
def createDirAll (pool : BlockingPool) (hooks : Hooks) (path : String) (mode : Nat := 0o755) : EAsync FsError Unit
def removeFile   (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError Unit
def removeDir    (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError Unit
def removeDirAll (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError Unit
def rename       (pool : BlockingPool) (hooks : Hooks) (oldPath newPath : String) : EAsync FsError Unit
def link         (pool : BlockingPool) (hooks : Hooks) (existingPath newPath : String) : EAsync FsError Unit
def symlink      (pool : BlockingPool) (hooks : Hooks) (target linkPath : String) : EAsync FsError Unit
def readLink     (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError String
def canonicalize (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError String
def chmod        (pool : BlockingPool) (hooks : Hooks) (path : String) (mode : Nat) : EAsync FsError Unit
def syncDir      (pool : BlockingPool) (hooks : Hooks) (path : String) : EAsync FsError Unit
def copy         (pool : BlockingPool) (hooks : Hooks) (src dst : String) (chunk : Nat := 1048576)
                 : EAsync FsError Nat
end LeanIn.FS
```

Native errno accessors in `LeanInCore.Native.FileCore`: `errnoEinval 0`, `errnoEisdir 0`, `errnoEbadf 0`,
`errnoEio 0`, `errnoEnoent 0`, `errnoEexist 0`, `errnoEnotdir 0`, `errnoEnotempty 0`, `errnoEloop 0`,
`errnoEnametoolong 0`. The driver never hardcodes an errno number; it reads the accessors into the record and
the shell binds observed errno fields to those fields.

## Running

From the repository root:

```sh
nix develop -c bash tests/filesystem-namespace-contract.sh NS1
...
nix develop -c bash tests/filesystem-namespace-contract.sh NS10
nix develop -c bash tests/filesystem-namespace-contract.sh BASE
```

Each `NSn` invocation builds `LeanIn:static`, the native archives (`netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`, `stream_job`, `sync_core`, `file_core`) and
the core static export, compiles `tests/filesystem-namespace-contract.lean` from stdin with `lake env lean
--stdin -c` to a temporary C file, links it in a temporary directory with `lake env leanc` and the explicit
archive list including `leanin-core/.lake/build/lib/libfile_core.a`, stages a fresh scratch directory under
`mktemp -d` outside the repository (with `umask 022`), and runs one scenario under a watchdog with the scratch
directory as the driver's working directory. No tracked executable and no Lake target is added. `BASE` runs on
an isolated `git archive` extraction of the nominated revision `d0e83a00f4f60a3cfb1825329944828f64118675` and
builds nothing.

## Output grammar

One line on stdout:

```
record:filesystemnamespace|case=<NSn>|<key>=<value>|...|done=1
```

Fields are unique, nonempty, in the exact order named in each scenario, with no whitespace or `|` in a value;
messages have spaces encoded as `_`. An `Except FsError α` outcome renders `ok:<value>` (`ok:unit`, `ok:meta`,
`ok:directory`, `ok:<len>`, or the sanitized string for `readLink`/`canonicalize`) or `err:closed`,
`err:cancelled`, `err:os:<positive errno>`, `err:runtime:<message>`. Booleans render `yes`/`no`; counts decimal.
`BASE` prints:

```
record:filesystemnamespacebase|case=BASE|filesAbsent=yes|searchAbsent=yes|controlFiles=present|controlSearch=present|equivAbsent=yes
```

A missing, repeated, extra, reordered, empty or malformed record or field value is a setup error (`2`); a value
mismatch against a scenario's Then is an assertion failure (`1`). When the driver cannot complete an
expected-success operation the shell requires for the Then, the driver exits with its internal
scenario-observation status `3`, which the shell maps to the scenario's own Then failure (`1`); the driver prints
the observed failure to stderr.

### Exit codes

| status | meaning |
| --- | --- |
| 0 | every field and relation of NSn holds, or BASE's absence, control and equivalent-exposure observation holds |
| 1 | NSn's own Then failed from the record's named fields, the independent read-back, or a driver scenario-observation failure (internal status 3), or BASE found the intended surface present |
| 2 | setup only: unknown selector, build/compile/link/run failure, missing/malformed record or field, failed parser or detector control, missing host prerequisite, setup error, or watchdog expiry |

## Shared controls (each run)

- **Record parser self-test.** A canonical synthetic record is accepted; near-misses (reordered, repeated,
  missing, empty-valued, extra, trailing-pipe, repeated-key, absent-key) are rejected with exit `2`. The
  outcome validator accepts `ok:<value>`, `err:closed`, `err:cancelled`, `err:os:<n>`, `err:runtime:<msg>` and
  rejects `err:`, `err:os:`, `ok:`, `err:os:x` and a bogus word; the boolean validator rejects `maybe`; the hex
  validator rejects wrong length, odd length, upper case and non-hex. Every real record also runs through the
  near-miss rejection set.
- **Byte comparator control.** Every independent file comparison mutates one byte of a copy of the expected
  bytes and requires the same `cmp -s` detector to reject it.
- **Absence/refusal controls.** Every refusal assertion is paired in the same record with a positive operation
  in the same record; the `/proc/self/fd` detector sees an intentionally unclosed handle
  (`fdControl == fdBase + 1`) before leak assertions (`fdAfter == fdBase`); the scripted zero-worker pool
  reports its queue sizes so a local refusal that submitted a job would be caught.
- **Relational bindings.** Metadata fields vs shell `stat -c`/`wc -c`, sorted names vs shell-staged names,
  copy byte counts and destination bytes vs source bytes, inode/nlink relations, canonical path vs shell
  `readlink -f`, errno fields vs `errno* 0` accessor fields, queue sizes before/after, and fd counts are
  compared as named operands, never by token presence.
- **Scripted pool shape.** NS7/NS8 construct a public `BlockingPool` structure value with `workers := 0`, inspect
  its queue under its mutex, run jobs by hand with `BlockingPool.take`, set stopping under the mutex, and drive
  cancellation with public `Task.Cancel`/`Task.Ctx`/`Task.Join` and the shared-delivery flush; no threads or
  sleeps are used in NS7/NS8. NS9 uses real two-worker/one-worker pools only for disjoint-path concurrency and
  per-call pool ownership.

## NS1 — stat/lstat/metadata, FileType and Metadata relations

**Actor.** A standalone public-API driver plus the shell fixture on a fresh scratch directory.

**Boundary.** `stat`, `lstat`, `metadata` over a real scratch tree; `Metadata`/`FileType`; one-worker pool;
shell `stat -c %s/%a/%i` and stored bytes.

**Given.** Regular file (`hello`, mode `0644`), directory, symlink to file, dangling symlink, missing path,
relative path `ns1_file`, NUL path.

**When.** Call `stat`, `lstat`, `metadata` on each; read fields into the record; shell reads back the same
paths.

**Then.** `stat ns1_link` reports `fileType=file` and equals `lstat ns1_file` field-by-field
(`size`, `mode`, `inode`, `device`, `modifiedSec`); its `size` equals shell `stat -c %s`/`wc -c`, its low mode
bits equal `stat -c %a`, and its `inode`/`device` are nonzero. `lstat ns1_link` reports `fileType=symlink` and its
`inode` equals shell `stat -c %i` of the link. `metadata` equals `stat` field-by-field for file, directory and
symlink. `stat ns1_dangle` -> `err:os:$enoent` while `lstat` -> `ok:meta`/`fileType=symlink`. Missing paths
both -> `err:os:$enoent` with `stat:`/`lstat:` prefixes; NUL paths -> `err:os:$einval` with the op prefix and
`path_contains_a_NUL_byte`. `stat ns1_dir` reports `directory`; relative path matches the absolute file. Errno
fields equal the driver-read `errnoEinval 0`/`errnoEnoent 0`.

**Mock shape.** Real temp files/directory/symlinks; one-worker public pool; shell read-back.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS1`

## NS2 — readDir snapshot, DirEntry names/types, exclusions, errors, fd hygiene

**Actor.** The same driver and shell on a fresh scratch directory.

**Boundary.** `readDir`, `DirEntry`, `lstat` for authoritative type; real directories; `/proc/self/fd`.

**Given.** Directory with `a_file`, `b_sub`, `c_link`; empty directory; plain regular file; missing path; NUL
path.

**When.** `readDir` each; sort returned names; `lstat` each child; bracket the calls with `/proc/self/fd` counts
and an unclosed `File` control.

**Then.** Sorted names equal `a_file,b_sub,c_link` exactly (no `.`/`..`, no duplicates/extras); count 3; order is
not asserted. Each returned `fileType` equals `some file`/`some directory`/`some symlink` matching `lstat` of the
same child (matched by name), or `dtypeKnown=no` is recorded as a host limit on `DT_UNKNOWN`. Empty directory
returns `ok:directory` with `emptyNames=-`/`emptyCount=0`. Plain file -> `err:os:$enotdir`; missing ->
`err:os:$enoent`; NUL -> `err:os:$einval` with `readDir:` and NUL message. `fdAfter == fdBase`,
`fdControl == fdBase + 1`, `fdFinal == fdBase`. Errno fields equal `errnoEnotdir 0`/`errnoEnoent 0`/
`errnoEinval 0`.

**Mock shape.** Real scratch directory tree; one-worker pool; staged names.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS2`

## NS3 — createDir/createDirAll and removal basics

**Actor.** Driver + shell on fresh scratch.

**Boundary.** `createDir`, `createDirAll`, `removeFile`, `removeDir`; shell `[ -d ]`, `[ -e ]`, `[ -L ]`,
`stat -c %a`.

**Given.** `umask 022`; staged existing dir with sentinel, regular files/dir, symlink to dir, non-empty dir
target, empty dir target, missing path, NUL paths.

**When.** Run every arm; shell reads back creation mode/existence and intact contents.

**Then.** `createDir ns3_new 0o750` -> `ok:unit`, lstat directory with mode `0o750 & ~umask` matching shell
`stat -c %a`; existing -> `err:os:$eexist`; mode `0o10000` -> `err:os:$einval` with `createDir:`/`above_0o7777`
and no path created. `createDirAll ns3_a/ns3_b/ns3_c 0o750` creates all three with that mode; existing directory
-> `ok:unit` with sentinel unchanged; existing regular file target and leaf -> `err:os:$eexist` with
`createDirAll:_path_exists_and_is_not_a_directory`; `<regular-file>/child` and `<symlink-to-dir>/child`
(intermediate non-directory components, lstat sees a symlink as a non-directory and createDirAll does not follow
symlinks) -> `err:os:$enotdir` with `createDirAll:_path_component_is_not_a_directory`; symlink-to-dir leaf ->
`err:os:$eexist` with the not-a-directory message; empty path -> `err:os:$einval` with
`createDirAll:_path_is_empty`; `"/"` -> `ok:unit`.
`removeFile` removes a file and removes a symlink as a link (target sentinel intact), directory target ->
`err:os:$eisdir` with contents intact. `removeDir` removes an empty directory, non-empty -> `err:os:$enotempty`
with contents intact, regular file -> `err:os:$enotdir` with file intact. NUL paths on all four operations ->
`err:os:$einval` with op prefix and NUL message. Errno fields equal `errnoEexist`/`errnoEinval`/`errnoEnoent`/
`errnoEnotdir`/`errnoEnotempty`/`errnoEisdir 0`.

**Mock shape.** Real scratch tree; one-worker pool; shell existence/mode/byte read-back.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS3`

## NS4 — removeDirAll narrow safety, symlink non-following, trailing slash, first-error stop

**Actor.** Driver + shell on fresh scratch; scripted zero-worker pool for the first-error arm.

**Boundary.** `removeDirAll`, `readDir`, `lstat`; staged tree and outside sentinels; shell `[ -e ]`, `[ -L ]`,
`readlink -f`, byte comparator.

**Given.** Nested tree with files and symlinks to an outside directory/file and a dangling symlink; separate
top-level symlinks to the outside directory (plain and with trailing `/`); separate dangling symlink; regular
file; missing/empty/root/`///` paths; first-error tree `ns4_fe/top/child` plus sibling `ns4_fe/sibling`.

**When.** `removeDirAll` each target; shell inspects tree/outside; first-error arm drives jobs by hand, deletes
the child after `readDir`, and runs the queued child `lstat`.

**Then.** `removeDirAll ns4_tree` -> `ok:unit`, tree gone, outside sentinels byte-identical (mutated comparator
control), symlinks unlinked not followed. Top-level symlink -> `ok:unit`, link gone, target dir/sentinel intact.
Top-level symlink with trailing slash (`ns4_topslash/`) -> `ok:unit`, link gone, target dir/sentinel intact
(F1: trailing slash stripped so the link is unlinked, never followed). Nested symlink arm parent gone, target
intact; dangling symlink -> `ok:unit`, link gone. Regular file -> `err:os:$enotdir`,
`removeDirAll:_path_exists_and_is_not_a_directory`, file unchanged. Empty -> `err:os:$einval`,
`removeDirAll:_path_is_empty`; `/` and `///` -> `err:os:$einval`,
`removeDirAll:_refusing_to_remove_the_root_path`; missing -> `err:os:$enoent` with `removeDirAll:` prefix; NUL ->
`err:os:$einval` with NUL message. First-error arm: after `lstat(top)`, `readDir(top)`, fixture deletes the
child, the queued `lstat(child)` yields `err:os:$enoent`, queue size 0, parent dir and sibling remain,
continuation resolves with the ENOENT error. Errno fields equal `errnoEnotdir`/`errnoEinval`/`errnoEnoent 0`.

**Limit recorded.** Path-based composition has no `openat` handles: concurrent tree mutation between steps is
outside the contract. Permission-based "unremovable child" is not asserted because tests may run as root; the
deterministic first-error arm replaces it.

**Mock shape.** Real scratch tree + outside sentinels; one-worker pool; scripted zero-worker public pool with
fixture IO deletion between jobs (no threads/timing).

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS4`

## NS5 — rename, link, symlink, readLink, canonicalize, chmod, syncDir

**Actor.** Driver + shell on fresh scratch.

**Boundary.** `rename`, `link`, `symlink`, `readLink`, `canonicalize`, `chmod`, `syncDir`; real files/dirs/
symlinks; shell `stat -c %i/%h/%a`, `readlink`, `readlink -f`, byte comparator; one-worker pool.

**Given.** Fresh files (`src`, `ren_src`, `ren_dst`, `ren_keep`, `link_existing`, `link_exists2`, `target`,
`chmodfile`, `chmod_target` + `chmod_link`, canonical tree `ns5_real/sub/file` + `ns5_canon_link`), missing
path, NUL path.

**When.** Exercise every arm; shell read-back.

**Then.** `rename src dst` -> `ok:unit`, source gone, destination bytes equal original; rename over existing
replaces with old source bytes; rename missing -> `err:os:$enoent` with `rename:` prefix and destination
unchanged. `link existing new` -> `ok:unit` with equal shell inodes, nlink 2, equal contents; link to existing
destination -> `err:os:$eexist` with `link:` prefix. `symlink` relative, absolute and dangling targets ->
`ok:unit` and shell `readlink` equals the exact target strings. `readLink` returns exact relative/absolute/
dangling target strings; regular file -> `err:os:$einval`; missing -> `err:os:$enoent`, both with `readLink:`
prefix. `canonicalize` of the relative path containing `..` and a symlink component returns exactly shell
`readlink -f`; missing -> `err:os:$enoent` with `canonicalize:` prefix. `chmod 0o600` sets mode `0600` observed
via `lstat` and shell `stat -c %a`; chmod on a symlink changes its target's mode to `0640` while the link stays
a symlink; `chmod 0o10000` -> `err:os:$einval` with `chmod:`/`above_0o7777` and mode unchanged; missing ->
`err:os:$enoent` with `chmod:` prefix. `syncDir` on directory -> `ok:unit`; regular file -> `err:os:$enotdir`
with `syncDir:` prefix; missing -> `err:os:$enoent` with `syncDir:` prefix. NUL on both operands of
rename/link/symlink -> `err:os:$einval` with op prefix and NUL message, nothing changed. Errno fields equal
`errnoEnoent`/`errnoEexist`/`errnoEinval`/`errnoEnotdir 0`.

**Mock shape.** Real scratch tree; one-worker pool; shell stat/readlink/cmp read-back.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS5`

## NS6 — copy success, chunking, bytes-only, partial/error precedence, refusals

**Actor.** Driver + shell on fresh scratch.

**Boundary.** `copy`; real files; shell `wc -c`, `cmp`, `stat -c %a`, `[ ! -e ]`; one-worker pool.

**Given.** Sources of sizes 0, 1, `chunk-1`=6, `chunk`=7, `chunk+7`=14 with binary bytes including NUL, mode
`0600`; pre-existing 16-byte destination; fresh destinations; missing source; destination directory; NUL paths;
invalid chunks; `umask 022`.

**When.** Run each arm; shell reads back sizes/bytes/modes/existence.

**Then.** For each size with `chunk=7` and default chunk, `copy` returns `ok:<size>` equal source and destination
`wc -c`; destination bytes equal source via comparator with mutated control; `chunk=1`, `chunk=7` and default
chunk produce byte-identical destinations. Empty source -> `ok:0`, destination exists and is empty. Pre-existing
longer destination is truncated to 7 bytes equal source. Bytes-only: fresh destination mode matches
`0o644 & ~umask` (shell `0644`), not source `0600`; lstat destination mode agrees. Refusals create/modify
nothing: `chunk=0` and `chunk=2147483648` -> `err:os:$einval` with `copy:_chunk_must_be_in_1..2^31-1`; NUL
source/destination -> `err:os:$einval` with `copy:_source_path_contains_a_NUL_byte`/
`copy:_destination_path_contains_a_NUL_byte`; chunk check wins over NUL; missing source -> `err:os:$enoent`,
destination not created; destination directory -> `err:os:$eisdir`, directory unchanged/empty. fd counts around
the refusal window equal baseline with unclosed-handle control at baseline+1. Errno fields equal `errnoEinval`/
`errnoEnoent`/`errnoEisdir 0`.

**Unforced arms recorded.** `closeErrorPrecedence=unforced` and `midChunkIoError=unforced`; close hygiene on
success/non-cancelled failure paths is asserted by fd counts in NS9; cancellation leaves the documented open
handles in NS8.

**Mock shape.** Real temp files; one-worker pool; shell byte comparator with mutated control.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS6`

## NS7 — local-validation/no-submission matrix and stopping-pool refusal

**Actor.** Public-API driver on a scripted zero-worker public `BlockingPool` (`workers := 0`; `new 0` is not
used).

**Boundary.** All 17 namespace functions plus `DirEntry`; stopping flag set under the pool mutex; local
refusals; `/proc/self/fd`; shell existence checks of present/absent controls.

**Given.** Fresh scratch with present controls; scripted running pool with empty queue; NUL paths, modes
`0o10000`, chunks `0`/`2147483648`, empty paths, `/`/`///`.

**When.** Call every local-refusal arm; check queue 0, fd count, and absence of mutation. Positive control `stat`
on present file via one hand-run job. Set `stopping := true`, call every function once. Then fresh scripted pool:
run source and destination opens, set `stopping := true` before flushing the destination-open continuation so
the next `readAt` submission is refused.

**Then.** Every local refusal returns `err:os:$einval` with the §0 op prefix and message substring, submits 0
jobs (`localQueueAfter=0`), leaves fd count equal, and creates/removes nothing (`ns7_*` absent targets absent,
present controls intact). With `stopping := true`, all 17 functions (including metadata, createDirAll,
removeDirAll, copy) return `err:runtime:BlockingPool.submit:_the_pool_is_shutting_down`, `stopQueueAfter=0`,
fd count equal, present controls intact, absent targets absent, no tree/file removed. Mid-copy stopping arm:
next `readAt` refused -> same pool message, queue 0, destination exists truncated/empty (admitted open only),
`midStopFdAfter == midStopFdBefore + 2`, `copyStopFdDelta=2` (documented best-effort stopping limit).

**Mock shape.** Scripted zero-worker public pool; real scratch controls; no threads/sleeps.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS7`

## NS8 — deterministic cancellation checkpoints (scripted pool)

**Actor.** Public-API driver on a scripted zero-worker pool with explicit `Task.Ctx`/`Task.Cancel`/`Task.Join`
and shared-delivery flush.

**Boundary.** `createDirAll`, `removeDirAll`, `copy`; queue sizes, continuation-cell resolution, partial state,
fd observation; real scratch tree/files.

**Given.** Pre-cancel paths; staged tree `ns8_mid/top` with `child` and `other`; source `AAAABBBB` with
`chunk=4` and fresh destination; scripted pools.

**When / Then.** Pre-cancelled first checkpoint: `createDirAll` and `removeDirAll` with token set before `.step`
return `err:runtime:LeanIn.FS.<op>:_awaiting_computation_cancelled` synchronously, queue 0, path still absent /
tree still present. `removeDirAll` mid-tree: drive `lstat(top)`, `readDir(top)`, `lstat(first)`, next queued job
is the first `unlink`; set cancel token, run that queued job, flush: exactly one admitted unlink happened (top
remains with exactly one of child/other), queue 0, continuation cell unresolved (no rollback, no completion).
`copy` mid-loop: run both opens, `readAt`, next queued `writeAllAt` for first chunk; set cancel token, run it,
flush: destination contains exactly the first chunk (`AAAA`, 4 bytes, comparator control), queue 0, cell
unresolved, `copyMidFdAfter == copyMidFdBase + 2`/`copyMidFdDelta=2` (documented cancellation limitation: close
cleanup is in the skipped continuation). No `.runtime` cancelled message is asserted on the mid-composition
await route; the pre-cancelled first checkpoint binds that error value and message.

**Mock shape.** Scripted zero-worker public pool; public `Task.Cancel`/`Task.Join`; real scratch tree/files; no
threads/sleeps; only `.step`, `BlockingPool.take`, pool queue inspection and `Task.Join` reached.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS8`

## NS9 — fd hygiene, concurrent operations, per-call pool ownership

**Actor.** Driver + shell on fresh scratch.

**Boundary.** Namespace operations; `/proc/self/fd`; public `BlockingPool.new 2`/`new 1`; stopping pool beside
running pool; shell read-back.

**Given.** Fresh scratch files/trees; two-worker pool for concurrency; stopping scripted pool and independent
one-worker running pool; unclosed `File` control.

**When.** Bracket `stat`/`lstat`/`readDir`/two `copy`/two `removeDirAll`/two `syncDir` cycles by `/proc/self/fd`
counts; spawn two concurrent `copy` calls to disjoint destinations with distinct contents/chunks; two concurrent
`createDir`; concurrent `stat`/`readDir`; call `stat` on stopping and running pools in the same program.

**Then.** `fdAfter == fdBase`, unclosed control `fdControl == fdBase + 1`, close restores `fdFinal == fdBase`;
cycle outcomes all succeed and read-back matches. Concurrent copies return `ok:10`/`ok:12` with each
destination equal to its own source (no cross-talk); both concurrent createDir succeed and both directories
exist; concurrent stat/readDir agree with shell (`size 3`, `type file`, sorted names `f1,lnk,sub`, count 3).
Stopping-pool `stat` returns the pool `.runtime` message while the independent running one-worker pool succeeds
`ok:meta`/`file` (proves caller-owned per-call pools/hooks, no global pool).

**Mock shape.** Real scratch files/dirs; two-worker/one-worker pools only for disjoint-path concurrency; scripted
stopping pool; byte comparator with mutated control.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS9`

## NS10 — error mapping, message context, errno-accessor binding

**Actor.** Driver + shell on fresh scratch with a one-worker pool and a scripted pool.

**Boundary.** All namespace operations' failure values/messages; `errno* 0` accessors read into the record;
stopping-pool message verbatim.

**Given.** Staged failures for `ENOENT`, `EEXIST`, `ENOTDIR`, `ENOTEMPTY`, `EISDIR`, `EINVAL`; scripted local
refusal arms; stopping pool.

**When.** Run each failing arm; record outcomes/messages and all ten accessor values; check accessors are
positive and pairwise distinct. Run local refusals on the scripted pool, check queue 0, then a stopping call.

**Then.** All ten accessor fields are positive and pairwise distinct (coincidence or non-positive is setup error
`2`, never a silent pass). Each OS failure's errno equals the corresponding same-record accessor field
(`stat` missing -> `enoent`; `createDir` existing -> `eexist`; `readDir` file -> `enotdir`; `removeDir`
non-empty -> `enotempty`; `removeFile` dir -> `eisdir`; local mode/chunk/NUL/empty/root -> `einval`). Direct
namespace operations' messages carry their `<op>:` prefix (`metadata` errors carry `stat:`); local refusals
carry the §0 substring. `copy` is a Lean composition over `File`: source/destination open failures retain the
underlying `File` operation context (`File.open:` for missing source, the directory refusal anchor for a
destination directory) while binding to the `enoent`/`eisdir` accessors; copy local refusals carry `copy:`.
Local refusals submit no job (`localQueue=0`). Stopping-pool call message equals
`BlockingPool.submit: the pool is shutting down` verbatim (`stopOutcome=err:runtime:...`). No literal errno
integer appears in driver or shell.

**Mock shape.** Real scratch paths for OS errors; scripted pool for local/stopping arms; accessors read from
native at run time.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh NS10`

## BASE — new-surface absence observation at `d0e83a00f4f60a3cfb1825329944828f64118675`

**Actor.** Shell fixture only (no Lean build, no driver binary).

**Boundary.** `git archive d0e83a00f4f60a3cfb1825329944828f64118675` extracted into a fresh `mktemp -d`
outside the repository; `git cat-file -e`, `tar`, `grep -rnE`, `[ -e ]`, `[ -f ]`.

**When.** Extract base; check absence of `LeanIn/FS/Namespace.lean` and the three contract files; run the
narrowed namespace-boundary token/declaration search over the base tree's `LeanIn`, `leanin-core`, `c` (if
present) and `lakefile.lean`; run the detector-validity control with the same file-existence and grep detectors
(finding existing P322 files/symbols and a staged synthetic namespace declaration hit); run the separate
equivalent-exposure search and its P322-token control; print one BASE record.

**Then.** **Absence evidence (role 1):** the four new files are absent (`filesAbsent=yes`) and the narrowed
boundary search matches the namespace module/namespace `LeanIn.FS.Namespace`, `DirEntry`, the native namespace
wrapper symbols (`np_file_stat`, `np_file_dir_open`/`next`/`close`, `np_file_mkdir`, `np_file_unlink`,
`np_file_rmdir`, `np_file_rename`, `np_file_link`, `np_file_symlink`, `np_file_readlink`, `np_file_realpath`,
`np_file_chmod`, `np_file_sync_dir`), `fileDirOpen`/`fileDirNext`/`fileDirClose`/`fileStat`, and namespace
function declaration shapes over those paths has zero hits (`searchAbsent=yes`). The pre-existing stdlib
`System.FilePath.readDir` call at `LeanIn/Exe/SelfStdioDriver.lean:269` is inspected and recorded as
non-namespace evidence (excluded from the narrowed detector, not a namespace surface); P322
`LeanIn/FS/{File,Error,Bridge}.lean` and descriptor `File.metadata` are expected present and not equivalent
exposure. **Detector-validity control (role 2, same detectors on the same extraction):** must find
`LeanIn/FS/File.lean`, `Error.lean`, `Bridge.lean`, `leanin-core/c/file_core.c` containing `np_file_open`,
`leanin-core/LeanInCore/Native/FileCore.lean` containing `fileOpen`, `tests/filesystem-file-contract.lean`, and
a staged synthetic namespace declaration hit under the same absence regex; any control miss is setup error
`2`, never a pass (`controlFiles=present`/`controlSearch=present`). **Equivalent-exposure search:** the separate
narrowed callable-surface search for `readDirEntries|listDir|mkdirAll|mkdirP|hardLink|symlinkAt|unlinkAt|
removeTree|removeRecursive|deleteTree|copyFile|readlink|realpath|sync_dir|dir_open|dir_next|dir_close` and
declaration shapes over the same tree has no live callable hit (`equivAbsent=yes`); its own control runs the
same search with P322 tokens `OpenOptions|readAt|np_file_open` and must find them (else setup error `2`). Any
observed hit is inspected and excluded only with its anchor recorded; exclusion is never a silent pass. On any
observation failure -> exit `1` with the BASE record showing `no`; missing tools/absent base revision -> exit
`2`.

**Mock shape.** None: real base archive extraction; no build, no network.

**Command.** `nix develop -c bash tests/filesystem-namespace-contract.sh BASE`

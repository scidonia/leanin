# Pollable descriptor source contract

This page specifies the behavior contract for the generic pollable descriptor source in
`LeanIn.Runtime.Io`: `IoSource.adopt` (owned transfer), `IoSource.register` (borrowed registration),
`IoSource.waitReady`, `IoSource.read`, `IoSource.write`, `IoSource.close`, `IoSource.isClosed`,
`IoSource.rawFd?`, the CPS withdrawal forms, `IoReady`, `FdOwnership`, and `IoSource.maxReadSize`. The fixture is
`tests/pollable-fd-contract.sh` with the standalone Lean caller `tests/pollable-fd-contract.lean`.

The actor is a standalone Lean caller that uses only public `LeanIn.Runtime.Io` operations (and public
`Runtime.withCarrierLoop`/`Runtime.runOn` helpers in PF8). The external boundary is a local descriptor passed
from a same-process Python peer through `socketpair(AF_UNIX, SOCK_STREAM)` (or a temporary regular file) with
`pass_fds`; the peer synchronizes by marker files in a temporary directory. No scenario reaches an external
network, model, or live clock. The fixture's watchdog only bounds a hang; no assertion compares elapsed time.

## Running one scenario

From the repository root, through the dev shell:

```
nix develop -c bash tests/pollable-fd-contract.sh PF1
nix develop -c bash tests/pollable-fd-contract.sh PF2
nix develop -c bash tests/pollable-fd-contract.sh PF3
nix develop -c bash tests/pollable-fd-contract.sh PF4
nix develop -c bash tests/pollable-fd-contract.sh PF5
nix develop -c bash tests/pollable-fd-contract.sh PF6
nix develop -c bash tests/pollable-fd-contract.sh PF7
nix develop -c bash tests/pollable-fd-contract.sh PF8
nix develop -c bash tests/pollable-fd-contract.sh PF9
nix develop -c bash tests/pollable-fd-contract.sh PF10
nix develop -c bash tests/pollable-fd-contract.sh PARSER
nix develop -c bash tests/pollable-fd-contract.sh BASE
```

`PF1`–`PF8` build `controls` plus the `LeanIn.Runtime.Io` object, filter
`LeanIn/Exe/Controls.c.o.export` from `.lake/build/bin/controls.rsp`, append any missing
`LeanIn/Runtime/*.c.o.export` objects and `libnetuv.a`, build the interpreter loader from
`LeanIn/Runtime/AtomicUInt64.c.o.export` plus `libnetuv.a`, compile `tests/pollable-fd-contract.lean` from stdin
with `lake env lean --load-dynlib=<loader> --stdin -c`, link with `lake env leanc` against the filtered
response, and run the scenario under a bounded watchdog. No tracked executable or Lake target is added.

`PF9` and `PF10` are pure-text shell checks over the checked-in documentation and source tree, dispatched
before `require_python`, `write_peer_script`, and `build_driver`; they need no Lean build, Lake target, Python
peer, or watchdog. `PARSER` runs the record parser self-control only. `BASE` extracts the nominated base revision
into a temporary isolated archive outside the repository, runs the absence and detector-validity searches and
compile probes described below, and exits `3` when the intended public boundary is confirmed absent.

## Exit statuses

| Status | Meaning |
| --- | --- |
| `0` | Every named field and relation holds, the PF9/PF10 documentation and source-tree pins hold, or the PARSER self-control holds. |
| `1` | The scenario's own Then failed on a shape-valid record or peer relation, a subject operation the scenario requires to succeed failed, a PF9/PF10 required row or literal is missing or a forbidden token or missing preservation token is found, or BASE found the intended boundary present at the base. |
| `2` | Setup only: build, compile, link, missing `python3`, peer staging, argument or marker I/O errors, absent or malformed peer record, or a failed PF9/PF10 detector self-control. |
| `3` | BASE confirmed the intended public boundary absent at the nominated revision. |
| `124` | The subject outlived its bounded invocation (watchdog expiry). |
| `137` | The subject was terminated by SIGKILL. |

## Record grammar and parser

Each scenario prints exactly one line beginning `record:pollablefd|case=PF<n>|` followed by the exact ordered
fields listed for that scenario and ending `|done=1`. Field values are nonempty and contain no `|` or newline.
Byte fields ending in `Hex` are lower-case even-length hexadecimal paired with a decimal `*Len` byte count, or
the literal `none` exactly when the length is zero. Counts and descriptor numbers are decimal. Outcome fields
use `ok`, `error:userError`, `error:other`, or `none`; boolean fields use `yes` or `no`.

A peer result line is one line `PFPEER|case=PF<n>|...|done=1` with the scenario's exact ordered peer fields,
parsed with the same single-occurrence, order and hex/length rules. A missing, repeated or structurally
malformed peer record is setup (status 2); a shape-valid peer record whose value disagrees with the caller is a
Then failure (status 1).

The shell fixture runs its parser self-control in every invocation and as the `PARSER` selector: it accepts the
canonical declared shape and rejects a missing, duplicated, empty, extra or reordered field, wrong-length,
odd-length, uppercase or non-hex hexadecimal, `none` with a nonzero length, an unknown outcome word, and an
unknown boolean word. A false self-control is a setup error; synthetic control records are never subject records.

## Shared base observation for PF1–PF8

Nominated base revision: `9899c1dafeb0922b309d3002abf99a5c6b93c1ef`.

The intended public `IoSource` boundary is absent under any name at that revision.

### Absence evidence

An isolated archive of the base revision was created outside the repository:

```
BASE=/tmp/leanin-p308-base-9899c1d
rm -rf "$BASE" && mkdir -p "$BASE"
git archive 9899c1dafeb0922b309d3002abf99a5c6b93c1ef | tar -x -C "$BASE"
# exit 0
```

Literal search for the intended names in the two affected files:

```
cd "$BASE"
grep -nE 'IoSource|FdOwnership|IoReady|np_uv_ctx_io_|EV_SRC_|SUB_SRC_' LeanIn/Runtime/Io.lean c/netuv.c
# exit 1; zero lines of output
```

Compile probe against an isolated base module tree. The base `LeanIn/Runtime/Io.lean` was compiled against the
unchanged dependency module objects and a symlink overlay of the current build tree was used with the base
`Io.olean`/`Io.olean.server`/`Io.olean.private`/`Io.ir` files in place:

```
nix develop -c lake env lean -R /tmp/leanin-p308-base-9899c1d \
  -o /tmp/baselean/LeanIn/Runtime/Io.olean \
  /tmp/leanin-p308-base-9899c1d/LeanIn/Runtime/Io.lean
# exit 0; produced Io.olean, Io.olean.server, Io.olean.private, Io.ir, Io.ir.sig

nix develop -c bash -c 'lake env bash -c "export LEAN_PATH=/tmp/baselean2; lean --stdin -c /tmp/base-absence-probe.c"' \
  < /tmp/base-probe-absence.lean
# exit 1; no C output produced
# <stdin>:7:7: error(lean.unknownIdentifier): Unknown identifier `IoSource`
# <stdin>:8:7: error(lean.unknownIdentifier): Unknown identifier `FdOwnership`
# <stdin>:9:7: error(lean.unknownIdentifier): Unknown identifier `IoReady`
# <stdin>:10:7: error(lean.unknownIdentifier): Unknown identifier `IoSource.adopt`
# <stdin>:11:7: error(lean.unknownIdentifier): Unknown identifier `IoSource.register`
# <stdin>:12:7: error(lean.unknownIdentifier): Unknown identifier `IoSource.waitReady`
# <stdin>:13:7: error(lean.unknownIdentifier): Unknown identifier `IoSource.read`
# <stdin>:14:7: error(lean.unknownIdentifier): Unknown identifier `IoSource.write`
# <stdin>:15:7: error(lean.unknownIdentifier): Unknown identifier `IoSource.close`
# <stdin>:16:7: error(lean.unknownIdentifier): Unknown identifier `IoSource.rawFd?`
```

The probe source declares `module`, imports `LeanIn.Runtime.Io`, opens `LeanIn.Runtime.Io`, and checks
`IoSource`, `FdOwnership`, `IoReady`, `IoSource.adopt`, `IoSource.register`, `IoSource.waitReady`,
`IoSource.read`, `IoSource.write`, `IoSource.close`, and `IoSource.rawFd?`.

### Detector-validity control

The same literal search detector and compile-probe shape, against the same isolated base archive, find and
compile the existing datagram family in the same two files:

```
grep -nE 'UdpSocket|np_uv_udp_' LeanIn/Runtime/Io.lean c/netuv.c
# exit 0; 53 matching lines, including:
# LeanIn/Runtime/Io.lean:5301:@[extern "np_uv_udp_bind"] private opaque npUvUdpBindPlain ...
# LeanIn/Runtime/Io.lean:10842:def UdpSocket : Type := (UdpSocket.spec).ty
# LeanIn/Runtime/Io.lean:10872:def udpBind (addr : Std.Net.SocketAddress) : Task.EAsync IO.Error UdpSocket :=

nix develop -c bash -c 'lake env bash -c "export LEAN_PATH=/tmp/baselean2; lean --stdin -c /tmp/base-control-probe.c"' \
  < /tmp/base-probe-control.lean
# exit 0; produced /tmp/base-control-probe.c
# LeanIn.Runtime.Io.UdpSocket : Type
# LeanIn.Runtime.Io.udpBind (addr : Std.Net.SocketAddress) : LeanIn.Task.EAsync IO.Error UdpSocket
# LeanIn.Runtime.Io.UdpSocket.localAddr (s : UdpSocket) : Std.Net.SocketAddress
# LeanIn.Runtime.Io.UdpSocket.sendTo (s : UdpSocket) (payload : ByteArray) (target : Std.Net.SocketAddress) : LeanIn.Task.EAsync IO.Error Unit
# LeanIn.Runtime.Io.UdpSocket.recvFrom (s : UdpSocket) (maxSize : Nat) : LeanIn.Task.EAsync IO.Error (Option UdpDatagram)
# LeanIn.Runtime.Io.UdpSocket.close (s : UdpSocket) : LeanIn.Task.EAsync IO.Error Unit
```

The acceptance role of this control is distinct from the absence role of the zero-match search and
unknown-identifier probe above: it shows the same search and compile detector accepts an existing public
boundary on the same base files.

### Equivalent-exposure check

The base archive was searched for a public generic descriptor-authority boundary under other names:

```
grep -rnE 'uv_poll|pollable|IoSource|FdOwnership|IoReady|np_uv_ctx_io_|poll\(2\)' LeanIn c/netuv.c
# exit 0; 9 matching lines, all in c/netuv.c and all uv_poll_t uses in the existing UDP datagram machinery:
# c/netuv.c:351:  uv_poll_t poll;
# c/netuv.c:8309: * by the loop thread and watched with a `uv_poll_t`: sends copy the payload into a request the shim owns
# c/netuv.c:8332:static void on_udp_poll(uv_poll_t *h, int status, int events);
# c/netuv.c:8340:    if (u->poll_active) { uv_poll_stop(&u->poll); u->poll_active = 0; }
# c/netuv.c:8342:    int status = uv_poll_start(&u->poll, events, on_udp_poll);
# c/netuv.c:8476:static void on_udp_poll(uv_poll_t *h, int status, int events) {
# c/netuv.c:8537:  uv_poll_t *p = (uv_poll_t *)h;
# c/netuv.c:8606:    uv_poll_stop(&u->poll);
# c/netuv.c:8673:  int init = uv_poll_init(ctx->loop, &u->poll, fd);
```

Searches for `pollable`, `IoSource`, `FdOwnership`, `IoReady`, `np_uv_ctx_io_`, and `poll(2)` in
`LeanIn/` and `c/netuv.c` returned no lines. The only `uv_poll` occurrences are inside `c/netuv.c`'s existing
`udp_t` poll watcher (`on_udp_poll`/`uv_poll_start`/`uv_poll_stop`/`uv_poll_init`); `LeanIn/` contains no
`uv_poll` occurrence. No public generic descriptor source exists at the base under another name.

## Scenario records

### PF1 — owned adoption, raw-fd accessor, concurrent close, close-once, EBADF class

- **Actor:** a Lean caller using `IoSource.adopt`, `IoSource.rawFd?`, `IoSource.isClosed` and `IoSource.close`,
  with the Python peer holding the other end of one `socketpair`.
- **Boundary:** the public `IoSource` API and the adopted descriptor's lifetime.
- **When:** adopt the passed descriptor; observe `rawFd?`; launch two concurrent `IoSource.close` callers on the
  same source; then close once more after completion; observe `rawFd?` and `isClosed`; re-adopt the same
  descriptor number and adopt a never-opened descriptor number (2000000000) as the EBADF detector control.
- **Then:** `adopt` succeeds and `rawFd == fd`; both concurrent closes complete `ok`; the second close after
  completion is `ok`; `rawFd?` becomes `none`; `isClosed` is `yes`; the peer observes EOF; both re-adoption and
  the known-bad descriptor probe fail `error:userError` with `EBADF` in the message.
- **Fields:** `fd, rawFd, adoptOutcome, adoptMessage, closedRawFd, isClosed, concurrentClose1,
  concurrentClose2, secondClose, readoptOutcome, readoptMessage, badFdOutcome, badFdMessage, done`.
- **Peer fields:** `passFd, eof, done`.
- **Relations:** `fd == peer.passFd`; `rawFd == fd`; `adoptOutcome == ok` and `adoptMessage == none`, both
  derived from the captured `IoSource.adopt` result; `closedRawFd == none`; `isClosed == yes`; close outcomes
  `ok`; `readoptMessage` and `badFdMessage` contain `EBADF`; `peer.eof == yes`.
- **Limits:** the EBADF control and the re-adoption error share the same native registration-failure class; the
  peer's EOF bounds the absence of data with a select bound, never a live-clock assertion.

### PF2 — borrowed registration, local invalid-fd refusals, regular-file EPERM, no consumption

- **Actor:** a Lean caller using `IoSource.register`, `IoSource.adopt`, `IoSource.rawFd?`, `IoSource.close`,
  `IoSource.read` and `IoSource.waitReady`, with the Python peer holding a socketpair end and a temporary
  regular file descriptor.
- **Boundary:** public registration/refusal paths and descriptor ownership on refusal.
- **When:** register the borrowed socketpair fd, observe `rawFd?`, close it, observe `rawFd?`, re-register the
  same borrowed fd; arm a pending `waitReady` on the empty pair and close it; signal the peer to write; register
  the same fd again and read the peer's payload; call adopt/register with `2^31` and `2^31 + 7`; register the
  regular-file fd twice; adopt the regular-file fd and then adopt it again.
- **Then:** borrowed register/re-register succeed with `rawFd == fd`; close returns `ok` and `rawFd?` becomes
  `none`; the pending wait settles as a user error without consuming data; the later read returns the peer's
  exact bytes; invalid fd refusals are local with the exact adopt/register messages; both borrowed regular-file
  refusals and the owned regular-file refusal report `EPERM` (not `EBADF`); the second adopt of the regular-file
  fd reports `EBADF` (the owned refusal closed it once).
- **Fields:** `fd, fileFd, register1Outcome, register1RawFd, close1Outcome, closedRawFd, reregisterOutcome,
  reregisterRawFd, armedPendingOutcome, armedPendingMessage, armedCloseOutcome, adoptInvalidOutcome,
  adoptInvalidMessage, registerInvalidOutcome, registerInvalidMessage, adoptHugeOutcome, adoptHugeMessage,
  registerHugeOutcome, registerHugeMessage, registerFileOutcome, registerFileMessage, registerFileAgainOutcome,
  registerFileAgainMessage, adoptFileOutcome, adoptFileMessage, readoptFileOutcome, readoptFileMessage,
  readBackHex, readBackLen, close3Outcome, done`.
- **Peer fields:** `passFd, fileFd, sentHex, sentLen, done`.
- **Relations:** `fd == peer.passFd`; `fileFd == peer.fileFd`; register raw fds equal `fd`; `readBackHex ==
  peer.sentHex` and `readBackLen == peer.sentLen` (non-empty); invalid messages equal
  `IoSource.adopt: invalid file descriptor` and `IoSource.register: invalid file descriptor`;
  `registerFileMessage`, `registerFileAgainMessage` and `adoptFileMessage` contain `EPERM` and not `EBADF`;
  `readoptFileMessage` contains `EBADF` and not `EPERM`.
- **Limits:** `waitReady` on the empty pair is closed by the borrowed source close; whether the close observes
  it before or after the wait submission, it must remain an error and must not consume the later peer write.

### PF3 — waitReady validation, one-shot readiness, re-arm after drain, withdrawal without consumption

- **Actor:** a Lean caller using `IoSource.waitReady` and `IoSource.waitReadyWithdrawable` (with `IoSource.read`
  used only to drain each signalled byte so the next wait starts on an empty pair), with the Python peer
  writing after each arm marker.
- **Boundary:** public one-shot readiness wait, re-arm and withdrawal.
- **When:** call `waitReady` with both interests false; arm readable wait 1 (peer writes one byte); drain;
  arm readable wait 2 as a normal `waitReadyWithdrawable` completion (peer writes a second byte), await its
  callback and drain; arm `waitReadyWithdrawable` on an empty pair, withdraw it immediately; arm a fresh readable
  wait (peer writes a third byte); drain; close.
- **Then:** both-false interest refuses locally with the exact message; each wait returns `readable = yes`,
  `writable = no` after its own peer write; the peer observes that the second and third ready markers did not
  exist before its corresponding write (one-shot stop, no early completion), and after each write waits for the
  corresponding ready marker before reporting; the completed withdrawable wait's resume count is `1`; the
  withdrawn wait's resume count stays `0`; all three read bytes equal the peer's sent bytes; close is `ok`.
- **Fields:** `fd, rawFd, invalidOutcome, invalidMessage, ready1Readable, ready1Writable, read1Hex, read2Hex,
  ready2Readable, ready2Writable, completedResumeCount, withdrawResumeCount, ready3Readable, ready3Writable,
  read3Hex, close, done`.
- **Peer fields:** `passFd, sent1Hex, sent2Hex, sent3Hex, sentAllHex, sentLen, earlyDoneArm2, earlyDoneFresh,
  done`.
- **Relations:** `fd == peer.passFd`; `rawFd == fd`; invalid message equals
  `IoSource.waitReady: at least one of readable or writable must be true`; read bytes equal each peer sent hex
  and length; `sentAllHex` equals the concatenation `sent1Hex + sent2Hex + sent3Hex`, all derived from the bytes
  actually sent; `earlyDoneArm2 == no` and `earlyDoneFresh == no`; `completedResumeCount == 1`;
  `withdrawResumeCount == 0`; close `ok`.
- **Limits:** the three signals are one byte each; drain reads are setup to keep the pair empty for the next
  one-shot wait, not an additional read contract. The before-write `earlyDoneArm2`/`earlyDoneFresh` checks only
  observe an early marker visible at that point; after each write the peer waits for `pf3_ready2`/`pf3_ready3`
  before reporting, showing the same marker detector sees the marker when present.

### PF4 — waitReadyWithdrawable completion, idempotent withdrawal, dropped late completion

- **Actor:** a Lean caller using `IoSource.waitReadyWithdrawable` and `IoSource.waitReady` on two socketpairs
  held by the same Python peer.
- **Boundary:** CPS withdrawal semantics.
- **When:** on source 1, arm a readable wait, let the peer write one byte after the arm marker, wait for the
  callback, call the returned withdraw action twice, checking the count after each. On source 2, arm a readable
  wait on an empty pair, withdraw it before any peer write, signal the peer to write late, then call a fresh
  `waitReady` on source 2 and call the withdraw action again.
- **Then:** source 1 resumes exactly once with a readiness result; both post-completion withdrawals leave the
  count at 1; source 2 count is 0 before the late write and remains 0 after the late write and after the fresh
  wait completes; the fresh wait observes the late byte; both closes are `ok`.
- **Fields:** `fd1, rawFd1, fd2, rawFd2, ready1Readable, resumeCount1, resumeAfterWithdraw1,
  withdrawAgainCount1, resumeCount2BeforeLate, freshReady2Readable, resumeCount2AfterLate,
  withdrawAgainCount2, close1, close2, done`.
- **Peer fields:** `passFd1, passFd2, sent1Hex, sent2Hex, done`.
- **Relations:** fd/rawFd equality for both sources; `ready1Readable == yes`; counts `1,1,1,0,0,0` in field
  order; `freshReady2Readable == yes`; closes `ok`; peer sends one byte each.
- **Limits:** the late write is dropped by the withdrawn wait's own first-wins guard; the fresh wait is a public
  operation that drives the loop to dispatch the late event and proves the count stays zero.

### PF5 — one-shot read: validation, busy, short read, no read-ahead, EOF

- **Actor:** a Lean caller using `IoSource.read` and `IoSource.readWithdrawable` with the Python peer staging
  payloads on explicit markers.
- **Boundary:** the public read path and its local refusals.
- **When:** adopt; call `read` with size 0 and with `IoSource.maxReadSize + 1`; arm `readWithdrawable` on an
  empty pair and call a second `read` while it is outstanding; withdraw the pending read; signal the peer for a
  3-byte short read with caller size 10; signal for a 4-byte write with caller size 10; then signal for a 2-byte
  write completed by a normal `readWithdrawable` with caller size 10; signal EOF and read; close.
- **Then:** both size refusals are local with the exact message; the second read while busy returns the exact
  busy message and `isIoSourceBusy` is `yes`; the withdrawn pending read's resume count is 0; the normal
  `readWithdrawable` resumes once with resume count 1 and the 2-byte peer payload; the reads return exactly 3,
  4 and 2 bytes matching the peer payloads (no read-ahead); after peer close the read reports EOF; close is `ok`.
- **Fields:** `fd, rawFd, sizeZeroOutcome, sizeZeroMessage, sizeMaxOutcome, sizeMaxMessage, busyOutcome,
  busyMessage, busyIsBusy, busyWithdrawResumeCount, normalReadResumeCount, shortHex, shortLen, fourHex, fourLen,
  twoHex, twoLen, eof, close, done`.
- **Peer fields:** `passFd, sentShortHex, sentShortLen, sentFourHex, sentFourLen, sentTwoHex, sentTwoLen, done`.
- **Relations:** `fd == peer.passFd`; `rawFd == fd`; both size messages equal
  `IoSource.read: size must be between 1 and 4194304`; `busyMessage == IoSource: an operation is already
  outstanding`; `busyIsBusy == yes`; `busyWithdrawResumeCount == 0`; `normalReadResumeCount == 1`; each read
  hex/len equals the paired peer sent hex/len (3, 4, 2 bytes); `eof == yes`; close `ok`.

### PF6 — one-shot write: byte identity, zero length, withdrawable write, withdrawn pending, EPIPE

- **Actor:** a Lean caller using `IoSource.write` and `IoSource.writeWithdrawable`, with the Python peer
  draining staged reads and closing its end on an explicit marker.
- **Boundary:** the public write path and signal safety.
- **When:** adopt and write a known payload; write a zero-length `ByteArray`; read the peer's sentinel written
  after the zero-length write marker; perform a normal `writeWithdrawable` completion and then call its withdraw
  action; submit a zero-length `writeWithdrawable` and withdraw it before the loop applies the submission;
  signal the peer to close; read EOF; write a nonzero payload after peer close; close the source.
- **Then:** the first write count equals its length and the peer received byte-identical bytes; zero-length
  write returns 0 and the caller's subsequent read returns exactly the peer sentinel bytes; normal withdrawable
  write resumes exactly once with the accepted count, and the post-completion withdraw action does not resume
  again; the withdrawn pending write's resume count stays 0; the post-close write returns a user error whose
  message contains `EPIPE`; the read before it observes EOF; the process reaches its done record (exit 0); close
  is `ok`.
- **Fields:** `fd, rawFd, sent1Hex, sent1Len, accepted1, zeroAccepted, zeroReadHex, zeroReadLen, wdSentHex,
  wdSentLen, wdAccepted, wdResumeCount, wdResumeAfterWithdraw, withdrawnResumeCount, epipeReadEof,
  epipeOutcome, epipeMessage, close, done`.
- **Peer fields:** `passFd, recv1Hex, recv1Len, sentinelHex, sentinelLen, recv2Hex, recv2Len, done`.
- **Relations:** `fd == peer.passFd`; `rawFd == fd`; `sent1Hex` equals the hex of input
  `write-payload-0123456789` and `accepted1 == sent1Len`; peer `recv1Hex/recv1Len` equal caller
  `sent1Hex/sent1Len`; `zeroAccepted == 0`; `zeroReadHex/Len` equal peer `sentinelHex/Len` on the ordered
  stream, proving no extra bytes preceded the sentinel; `wdSentHex` equals the hex of input
  `wd-payload-abcdef` and `wdAccepted == wdSentLen`; peer `recv2Hex/recv2Len` equal caller
  `wdSentHex/wdSentLen`; resume counts `1,1,0`; `epipeReadEof == yes`; `epipeOutcome == error:userError`;
  `epipeMessage` contains `EPIPE`; close `ok`.
- **Limits:** the withdrawn write uses a zero-length `writeWithdrawable` withdrawn synchronously before any loop
  step, so no bytes are sent and the completion cannot win before the withdrawal guard. The peer writes its
  sentinel after the zero-length write marker; because the stream is ordered, a caller read returning exactly
  the sentinel proves no bytes from the zero-length write preceded it.

### PF7 — close settles pending read/readiness, closed refusals, idempotent close

- **Actor:** a Lean caller using borrowed `IoSource.register` and `IoSource.readWithdrawable`,
  `IoSource.waitReadyWithdrawable`, `IoSource.close`, `IoSource.waitReady`, `IoSource.read`, `IoSource.write`,
  `IoSource.rawFd?` and `IoSource.isClosed` with a silent Python peer holding the other socketpair end.
- **Boundary:** source close lifecycle and settlement on the same borrowed descriptor.
- **When:** register borrowed fd, arm `readWithdrawable` on the empty pair and close; observe post-close
  `rawFd?`, `isClosed`, waitReady, read, write and second close; re-register the same borrowed fd, arm
  `waitReadyWithdrawable` and close; re-register again, arm `waitReadyWithdrawable`, withdraw it, and close.
- **Then:** pending read and pending readiness are each settled by close with the exact closed-before-completion
  message and resume once; both closes return `ok`; post-close `waitReady`/`read`/`write` each fail with the
  exact closed message; `rawFd?` is `none`; `isClosed` is `yes`; second close is `ok`; the withdrawn pending
  wait's resume count stays 0 and its close is `ok`.
- **Fields:** `fd, initialRawFd, readPendingOutcome, readPendingMessage, readPendingIsClosedBefore,
  readPendingCount, readCloseOutcome, closedRawFd, closedIsClosed, closedWaitOutcome, closedWaitMessage,
  closedReadOutcome, closedReadMessage, closedWriteOutcome, closedWriteMessage, secondClose,
  waitPendingOutcome, waitPendingMessage, waitPendingCount, waitCloseOutcome, withdrawnResumeCount,
  withdrawnCloseOutcome, done`.
- **Peer fields:** `passFd, done`.
- **Relations:** `fd == peer.passFd`; `initialRawFd == fd`; pending outcomes `error:userError`, messages equal
  `IoSource: the source was closed before the operation completed`, `isClosedBefore == yes`, counts 1;
  post-close outcomes `error:userError`, messages equal `IoSource: the source is closed`; `closedRawFd == none`;
  `closedIsClosed == yes`; closes `ok`; withdrawn count 0.
- **Limits:** the peer holds the other end silent and open for the whole scenario as a precondition; the borrowed
  descriptor is closed and re-registered between the three sources.

### PF8 — carrier-loop binding, teardown ownership split, released-loop refusal

- **Actor:** a Lean caller under `Runtime.withCarrierLoop` and `Runtime.runOn` on one carrier loop, then a
  second carrier loop, with the Python peer holding two socketpair ends and a temporary regular file.
- **Boundary:** a source bound to one carrier loop and that loop's stop/teardown.
- **When:** on the first carrier loop, adopt an owned source and register a borrowed source; for each source do
  `waitReady`, `read` the peer's marker-gated request, and `write` a reply that the peer reads and records;
  leave `withCarrierLoop` without closing the source handles. Then write the teardown marker so the peer
  observes EOF on the owned end, enter a second carrier loop, and on the retained owned source call `waitReady`
  and inspect `rawFd?`/`isClosed`; re-adopt the recorded owned fd number; register the temporary regular-file
  fd; re-register the recorded borrowed fd number; close the re-registered borrowed source.
- **Then:** both sources perform readiness/read/write through the first carrier loop with byte-identical
  peer request/reply values; after teardown the owned source reports `rawFd? = none`, `isClosed = yes`, and the
  peer observes EOF on its end; re-adopting the owned fd fails with an `EBADF` user error; the retained source
  operation reports the exact `loopGoneMessage` (`Io: the connection's carrier loop is no longer registered`)
  with `isLoopGone = yes`; the temporary regular-file fd produces an `EPERM` user error (not `EBADF`), showing
  the liveness detector distinguishes an open nonpollable fd from a closed fd; the borrowed fd remains open and
  re-registers on the second carrier loop with `rawFd == borrowFd` and close `ok`.
- **Fields:** `ownFd, borrowFd, fileFd, ownRawFdOpen, borrowRawFdOpen, ownReadyReadable, ownReadHex,
  ownReadLen, ownSentHex, ownSentLen, ownWriteCount, borrowReadyReadable, borrowReadHex, borrowReadLen,
  borrowSentHex, borrowSentLen, borrowWriteCount, teardownOwnRawFd, teardownOwnIsClosed, releasedOutcome,
  releasedMessage, releasedIsLoopGone, readoptOutcome, readoptMessage, fileProbeOutcome, fileProbeMessage,
  reregisterOutcome, reregisterRawFd, reregisterClose, done`.
- **Peer fields:** `passFdOwn, passFdBorrow, passFdFile, ownReqHex, ownReqLen, ownRecvHex, ownRecvLen,
  borrowReqHex, borrowReqLen, borrowRecvHex, borrowRecvLen, ownedEof, done`.
- **Relations:** fd fields equal the three peer passFd fields; both open raw fds equal their passed fd; readiness
  both `yes`; caller read hex/len equals the peer request hex/len for each source; caller sent hex equals the
  hex of `OWNREPLY`/`BORREPLY`, write counts equal sent lengths, and peer received hex/len equal caller
  sent hex/len; `teardownOwnRawFd == none`; `teardownOwnIsClosed == yes`; `releasedOutcome == error:userError`,
  `releasedMessage` equals `loopGoneMessage`, `releasedIsLoopGone == yes`; `readoptOutcome == error:userError`
  with `readoptMessage` containing `EBADF`; `fileProbeOutcome == error:userError` with `fileProbeMessage`
  containing `EPERM` and not `EBADF`; `reregisterOutcome == ok`, `reregisterRawFd == borrowFd`, close `ok`;
  peer `ownedEof == yes`.
- **Limits:** teardown timing is synchronized by the `pf8_teardown` marker written after the first
  `withCarrierLoop` returns; the peer's EOF observation and the second loop's re-adoption/re-registration
  checks are independent of that marker's timing beyond the marker gate.

### PF9 — documentation rows and limits pin (C7/C9)

- **Reachability:** `focused alternative`. **Base observation:** the docs and existing pin fixtures exist at base
  `9899c1dafeb0922b309d3002abf99a5c6b93c1ef`; there is no pre-fix behavioral boundary for a documentation claim,
  and the base docs predate the `IoSource` surface. The focused check is the pure-text documentation pin below.
- **Actor:** the contract fixture as reader over the checked-in documentation.
- **Boundary:** the documentation text itself, not a runtime API.
- **When:** apply one fixed-string and exact-row detector over the named documentation files, with same-run
  controls; then apply the same exact-row and literal matchers to temporary mutated copies under the fixture's
  temporary directory.
- **Then:** `docs/interface.md` contains exactly 11 rows beginning
  ``| `LeanIn.Runtime.Io.IoSource.`` and each of the 11 exact IoSource awaitability rows (name, class and route
  bound together); each required limit/API literal is present in its named file; the existing
  `UdpSocket.close` row is found by the same row detector; mutating `readWithdrawable`'s class from `cps-only` to
  `machine-op` is rejected by the same row/count matcher; mutating the `EPERM` literal in the prose to `EACCES`
  is rejected by the same literal matcher. Missing or wrong row or literal is a Then failure (`1`); a failed
  detector self-control is setup (`2`).
- **Mock shape:** none; pure text/grep over checked-in files and temporary mutated copies; no network, model,
  clock, build, or Python peer.
- **Focused command:** `nix develop -c bash tests/pollable-fd-contract.sh PF9`.

### PF10 — no-FUSE/no-device-protocol absence and preservation pin (C7/C8)

- **Reachability:** `focused alternative`. **Base observation:** `LeanIn/` and `c/netuv.c` exist at base
  `9899c1dafeb0922b309d3002abf99a5c6b93c1ef`; there is no pre-fix behavioral boundary. The absence scan is a
  focused text check with same-run affirmative controls, and preservation tokens are present at base and on the
  current tree.
- **Actor:** the contract fixture as reader over the checked-in source tree.
- **Boundary:** the source text scope `LeanIn/` (recursive) and `c/netuv.c`.
- **When:** run the forbidden-token regex over `LeanIn/` and `c/netuv.c`, then same-detector affirmative
  controls and preservation checks.
- **Then:** the forbidden-token scan (`FUSE_|fuse_|/dev/fuse|SCM_RIGHTS|FUSE_DEV_IOC|fuse_backing_map|FUSE_PASSTHROUGH|ioctl`)
  has zero matching lines; same-detector controls find `uv_poll_t` in `c/netuv.c` and `IoSource` in
  `LeanIn/Runtime/Io.lean`, and a temporary mutant containing `ioctl` and `FUSE_PASSTHROUGH` is detected by the
  same regex; preservation tokens `def IoSource`, `def UdpSocket`, `def processSpawn`, `def signalChannel`,
  `def End.adopt` in `LeanIn/Runtime/Io.lean`, `partial def serveForever` in `LeanIn/Runtime/Net.lean`,
  and `uv_poll_t` and `np_uv_udp_` in `c/netuv.c` are present. A forbidden match or missing preservation token
  is a Then failure (`1`); a missing path or failed detector self-control is setup (`2`).
- **Mock shape:** none; pure text/grep over the real source files plus one temporary mutant file; no network,
  model, clock, build, or Python peer.
- **Focused command:** `nix develop -c bash tests/pollable-fd-contract.sh PF10`.

## Shared limits

- The scenarios exercise Linux pollable descriptors (AF_UNIX sockets and a regular file for the EPERM/EBADF
  refusal classes). No FUSE or device protocol is involved; a host without `socketpair`/`pass_fds` cannot run
  the fixture and is a setup error.
- Regular files are intentionally refused with `EPERM`; that refusal is the contract, not a supported mode.
- The fixture measures readiness and completion only through peer sends/closes and marker ordering; no live
  clock is read for an assertion, and watchdog expiry (124/137) is never a Then outcome.
- Each scenario invokes its own peer and linked caller in a fresh temporary directory; no tracked executable or
  Lake target is added and no scenario depends on a previous scenario's side effects.

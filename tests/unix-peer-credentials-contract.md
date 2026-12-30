# Unix peer credentials contract

The subject is the additive public peer-credential surface in `LeanIn.Net.Unix`: the immutable
`PeerCredentials` value (`uid`, `gid`, `pid : UInt32`, with `Repr`/`BEq`/`DecidableEq` and no default or
inhabited identity), the fail-closed `PeerCredentialsError` (`.unsupported` and `.unavailable cause`), the generic
accessor `peerCredentials : Runtime.Conn → Task.EAsync PeerCredentialsError PeerCredentials`, and the owner-lane
wrapper `pinnedPeerCredentials : Runtime.PinnedConn → Pinned (Except PeerCredentialsError PeerCredentials)`. The
kernel's `SO_PEERCRED` identity is captured once on the owning loop thread at accept/connect/adoption, read through
the runtime's private handle/native shim, and returned as the typed value or typed failure; no raw FD, FFI handle,
context slot, or default/zero identity is exposed.

The scenarios drive those public entries with real local peers inside the fixture's temporary directory: local
Python `AF_UNIX` processes, one loopback TCP listener, and one fixture-owned named FIFO. No scenario reaches a
remote network service, a language model, or a live clock, and none asserts on elapsed time: a watchdog only
bounds an invocation that does not finish.

The driver is the temporary native executable built from `tests/unix-peer-credentials-contract.lean`.
`tests/unix-peer-credentials-contract.sh` builds the interpreter loader from
`LeanIn/Runtime/AtomicUInt64.c.o.export` plus `libnetuv.a`, builds the `LeanIn.Net.Unix` and `LeanIn.Net.Pipe`
modules and their `:o` link objects together with `tcpClient`, compiles the driver source from stdin with
`lake env lean --load-dynlib=… --stdin -c`, and links it with `lake env leanc` against a copy of
`.lake/build/bin/tcpClient.rsp` with `tcpClient`'s own root object removed and the `LeanIn.Net.Unix` and
`LeanIn.Net.Pipe` objects prepended. The driver writes its single record line to a fixture-provided record file,
so `UPC5` can redirect the driver's stdout to the FIFO without capturing a record through it. Nothing tracked is
added and no Lake target or executable changes.

Run one selector from the repository root:

```sh
nix develop -c bash tests/unix-peer-credentials-contract.sh BASE
nix develop -c bash tests/unix-peer-credentials-contract.sh UPC1
nix develop -c bash tests/unix-peer-credentials-contract.sh UPC2
nix develop -c bash tests/unix-peer-credentials-contract.sh UPC3
nix develop -c bash tests/unix-peer-credentials-contract.sh UPC4
nix develop -c bash tests/unix-peer-credentials-contract.sh UPC5
nix develop -c bash tests/unix-peer-credentials-contract.sh UPC6
nix develop -c bash tests/unix-peer-credentials-contract.sh UPC7
nix develop -c bash tests/unix-peer-credentials-contract.sh UPC8
```

## Exit status

| status | classification |
| --- | --- |
| `0` | the scenario's `Then` holds (or `UPC8`'s compile-surface probes hold) |
| `1` | the scenario's own `Then` failed, including a shape-valid driver record whose arm/value/cause/field relation disagrees with the peer or expected literal, a malformed or missing driver record, a driver that did not elaborate, a compile probe whose outcome contradicts the public surface, or `BASE` observing the intended boundary present |
| `2` | setup only: unknown or missing scenario id, fixture build/link/loader failure, missing `python3`, peer staging failure, missing/FIFO/record-file I/O failure, malformed peer record, a driver that exited without a classified record, a failed parser or detector self-control, or a false affirmative control |
| `3` | `BASE` confirmed the intended public boundary absent at the fixed base revision; no scenario record was produced |
| `124` | the subject outlived the bounded invocation (watchdog expiry; neither `Then` nor setup) |
| `137` | the subject was terminated by `SIGKILL` (neither `Then` nor setup) |

The invocation is bounded by `LEANIN_WATCHDOG` seconds (default `60`) and each build by
`LEANIN_BUILD_WATCHDOG` seconds (default `300`).

## Record grammar and strict parser

The driver writes exactly one line `upc|<SCENARIO>|k=v|k=v|...|done=1` to its fixture-provided record file. Each
peer writes exactly one line `upcPeer|<SCENARIO>|uid=<dec>|gid=<dec>|pid=<dec>|done=1` to its stdout, captured by
the fixture. The fixture's strict parser requires exactly the expected keys in the expected order, each as
`key=value` with a nonempty value, a `[A-Za-z][A-Za-z0-9]*` key, no duplicate, no extra field, no reordering, and
a terminal `done=1`. A malformed or missing driver record is a `Then` failure (status `1`); a malformed or missing
peer record is setup (status `2`); a shape-valid peer record whose values disagree with the driver's binding is a
`Then` failure (status `1`).

Credential outcome groups are always encoded as five ordered fields `<prefix>Cred`, `<prefix>Uid`,
`<prefix>Gid`, `<prefix>Pid`, `<prefix>Cause`; when the prefix is empty the keys are `cred`, `uid`, `gid`, `pid`,
`cause`. The arm is exactly `ok`, `unsupported`, or `unavailable`. An `ok` arm carries decimal `uid`/`gid`/`pid`
and `cause=none`; an `unsupported` arm carries `uid=gid=pid=none` and `cause=none`; an `unavailable` arm carries
`uid=gid=pid=none` and a nonempty `cause` other than `none`. The parser rejects an unknown arm or an arm/value
mismatch before `Then` compares the outcome against the peer record or expected literal.

Exact ordered driver field sets per scenario:

- `UPC1`: `cred uid gid pid cause done`
- `UPC2`: `outCred outUid outGid outPid outCause ctlCred ctlUid ctlGid ctlPid ctlCause done`
- `UPC3`: `preCloseCred preCloseUid preCloseGid preClosePid preCloseCause postCloseCred postCloseUid
  postCloseGid postClosePid postCloseCause freshCred freshUid freshGid freshPid freshCause
  oldAfterFreshCred oldAfterFreshUid oldAfterFreshGid oldAfterFreshPid oldAfterFreshCause done`
- `UPC4`: `tcpCred tcpUid tcpGid tcpPid tcpCause ctlCred ctlUid ctlGid ctlPid ctlCause done`
- `UPC5`: `selfCred selfUid selfGid selfPid selfCause ctlCred ctlUid ctlGid ctlPid ctlCause done`
- `UPC6`: `preCloseCred preCloseUid preCloseGid preClosePid preCloseCause preThrew postCloseCred postCloseUid
  postCloseGid postClosePid postCloseCause postThrew done`
- `UPC7`: `ownerWorker foreignLane crossExecLane cred uid gid pid cause foreignAttempt foreignKind foreignText
  crossAttempt crossKind crossText done`
- `UPC8`: no driver record; compile-surface probes only.

`UPC7`'s attempt fields carry only outcome kind and raw refusal text, no credential fields; the owner fields are
the successful credential group. `UPC6`'s `preThrew`/`postThrew` are `yes` or `no`; a thrown pinned call also
encodes the outcome arm as `threw` and is rejected by the parser before the `Then` assertions.

The fixture runs its parser self-control in every invocation (including `BASE`): it accepts canonical driver and
peer records covering the `ok`, `unsupported`, and `unavailable` arms, and rejects a missing, duplicated, empty,
reordered, or extra field, an unknown outcome arm, an arm/value mismatch, and a missing `done=1`. A false
self-control is setup (status `2`).

## BASE selector

The `BASE` selector runs against the fixed base revision
`02b5feb520ee03e2a33eef7cb38591c84be6e70a`. It extracts that revision with `git archive` into a temporary
directory and runs, on files from the extracted revision, an absence search for the public peer-credential
names, an equivalent-exposure search under other names, and two positive same-search controls
(`connectPinned`/`servePinned` in `LeanIn/Net/Unix.lean`, and `peerAddr`/`peer_snapshot` in
`LeanIn/Runtime/Io.lean` and `c/netuv.c`). It builds nothing and emits no scenario record.

The absence search covers `LeanIn/Net/Unix.lean`, `LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Net.lean`, and
`c/netuv.c` with the names `PeerCredentials`, `peerCredentials`, `pinnedPeerCredentials`, `SO_PEERCRED`,
`struct ucred`, and `ucred`. The generic token `getsockopt` is deliberately excluded because it already
exists at base in `c/netuv.c` for `SO_REUSEPORT`/stdio probing, with no peer-credential use. The
equivalent-exposure search covers `LeanIn` and `c/netuv.c` with
`peer.*(cred|uid|gid|pid)|ucred|SO_PEERCRED|peerCredential|peer_credential` and requires exactly the one
module-documentation prose line at `LeanIn/Net/Unix.lean:38`, with no equivalent public credential accessor
under another name; `peerAddr` and `acceptedLoopId?` are address/loop observations, and Process `pid` is a
child-process identifier, not peer credentials.

Exit status: `3` when the boundary is absent (empty absence search, exactly the one prose line from the
equivalent-exposure search, and both positive search controls); `1` when a match in the absence search or
an additional/different equivalent-exposure line shows the boundary present; `2` on a failed extraction or
a nonpositive search control.

## Scenarios

### UPC1 — accepted AF_UNIX connection reports its peer's credentials

**Actor:** a downstream Lean caller using public `LeanIn.Net.Unix.listener`/`Listener.accept` and
`Unix.peerCredentials`, with one local Python `AF_UNIX` client peer.

**Boundary:** `nix develop -c bash tests/unix-peer-credentials-contract.sh UPC1`; public
`Unix.peerCredentials (c : Runtime.Conn)` on the accepted connection.

**Given:** a fresh filesystem path in the fixture's temporary directory; a Python client process records its own
`os.geteuid()`, `os.getegid()`, and `os.getpid()` in its `upcPeer|UPC1|uid=...|gid=...|pid=...|done=1` record and
connects to the path, holding the connection open until the driver closes it.

**When:** the driver binds the listener, accepts the connection, awaits `Unix.peerCredentials c`, writes
`upc|UPC1|cred=...|uid=...|gid=...|pid=...|cause=...|done=1`, then awaits connection close and listener close.

**Then:** `cred=ok`, `cause=none`, and the driver record's decimal `uid`, `gid`, `pid` equal the peer record's
`uid`, `gid`, `pid` respectively (three independent field bindings); `uid`/`gid` may be `0` (root CI), and no
value is defaulted or compared to a literal. A record with `unavailable`/`unsupported`, a mismatched field, or a
`failure` field fails.

**Why:** the kernel's `SO_PEERCRED` captured at `uv_accept` is the accepted peer's asserted identity; this pins
real success and the exact field binding, not a placeholder.

**Limits:** one accepted connection; one local peer; no throughput, authorization policy, or timing assertion.

### UPC2 — outbound AF_UNIX connection reports its server credentials

**Actor:** a downstream Lean caller using `Unix.connector.connect` and `Unix.peerCredentials`, with a local Python
`AF_UNIX` server process and a second, distinct Python client process as the same-run accepted control.

**Boundary:** `nix develop -c bash tests/unix-peer-credentials-contract.sh UPC2`; public `Unix.peerCredentials` on
the outbound `Runtime.Conn` and on an accepted control `Runtime.Conn`.

**Given:** a fresh server path; a Python server that signals readiness after bind/listen, accepts the outbound
connection, and records its effective `uid`/`gid`/`pid`; a second Python client process that records its own
`uid`/`gid`/`pid` and connects to the driver's listener path. The fixture requires the two peer pids to differ; if
they do not, that is a setup failure.

**When:** the driver connects outbound with `Unix.connector.connect`, queries `peerCredentials`, binds the control
listener, accepts the control connection and queries it, writes both outcome groups in one record
(`out*` then `ctl*`), then closes both connections and the listener.

**Then:** outbound arm is `ok`, `outCause=none`, with `outUid`/`outGid`/`outPid` equal to the server record's
fields; control arm is `ok`, `ctlCause=none`, with `ctlUid`/`ctlGid`/`ctlPid` equal to the second client record's
fields; the two peer pids differ and the bound outbound pid equals the server pid while the bound control pid
equals the control peer pid (and differs from the outbound pid). An echoed constant or swapped binding fails.

**Why:** outbound credentials are captured at `on_pipe_connect` success, and two distinct peer pids in the same
run rule out a single constant or direction-swapped answer.

**Limits:** one outbound and one accepted control connection; ordinary fixture peers; no literal uid/gid
expectation and no nonzero-id assumption.

### UPC3 — a closed connection refuses and a fresh connection works

**Actor:** a downstream Lean caller holding a path `Runtime.Conn`, closing it through public
`Pipe.connectedStream.close` (`Runtime.Io.closeWait`), with two distinct Python client processes (old and fresh).

**Boundary:** `nix develop -c bash tests/unix-peer-credentials-contract.sh UPC3`; public `Unix.peerCredentials`
before close, after awaited close, on the fresh connection, and on the old handle after the fresh connection
exists.

**Given:** the driver binds a path listener; Python peer A (record `upcPeer|UPC3|uid|gid|pid`) connects and holds
the connection; the fixture waits for peer A's record before starting peer B (a separate process with a distinct
pid); the driver accepts old, queries it, awaits close, then accepts fresh and queries it, then queries the old
handle again while the fresh connection and listener remain alive.

**When:** the driver records `preClose`, `postClose`, `fresh`, and `oldAfterFresh` outcome groups, each in the
shared arm encoding, in one record.

**Then:** `preClose=ok` with `preCloseUid`/`preCloseGid`/`preClosePid` equal to peer A's record;
`postClose=unavailable` with `postCloseCause` exactly `the connection is closed` and `postCloseUid=postCloseGid=postClosePid=none`;
`fresh=ok` with `freshUid`/`freshGid`/`freshPid` equal to peer B's record; `oldAfterFresh=unavailable` with
`oldAfterFreshCause` exactly `the connection is closed` and `oldAfterFreshUid=oldAfterFreshGid=oldAfterFreshPid=none`.
Any `ok` on either closed query, any non-closed cause, or a fresh binding that does not work fails.

**Why:** close must be fail-closed on the retained handle even after a new connection exists, while the accessor
still works on the fresh connection (same-run affirmative control) and peer A/B distinct pids distinguish the two
occupants.

**Limits:** at the public boundary the closed flag short-circuits before the native query, so this scenario
observes closed-state refusal and does not observe native slot-index reuse or the private `full_id` identity key;
that keying is private defense-in-depth and source-reviewed, not claimed as a public observation here.

### UPC4 — a non-Unix TCP socket fails closed as unavailable

**Actor:** a downstream Lean caller connecting via public `Runtime.Io.connect (Runtime.loopback port)` to a local
Python TCP listener on `127.0.0.1`, with a same-run AF_UNIX control connection.

**Boundary:** `nix develop -c bash tests/unix-peer-credentials-contract.sh UPC4`; public `Unix.peerCredentials` on
the TCP `Runtime.Conn` and on the AF_UNIX control `Conn`.

**Given:** a Python TCP listener bound on `127.0.0.1` with an ephemeral port passed to the driver; the TCP peer
records its `uid`/`gid`/`pid` and holds the connection; a separate Python AF_UNIX control peer with its own record
connects to the driver's path listener.

**When:** the driver binds the path listener, connects over TCP, queries `peerCredentials` on the TCP handle,
accepts and queries the AF_UNIX control handle, writes `tcp*`/`ctl*` outcome groups in one record, then closes
both handles and the listener.

**Then:** `tcpCred=unavailable`, `tcpUid=tcpGid=tcpPid=none`, and `tcpCause` exactly
`SO_PEERCRED: no captured credential snapshot for this connection (errno 0)` (no credential fields, not
`unsupported`, not the getsockopt cause); the AF_UNIX control arm is `ok`, `ctlCause=none`, matching its peer's
`uid`/`gid`/`pid`. Any TCP `ok`/`unsupported`, a different cause, or a missing control success fails.

**Why:** TCP handles are never captured as Unix peers, so the accessor must fail closed instead of fabricating
zero credentials or claiming platform unsupport, while the same-run AF_UNIX success proves the accessor is live.

**Limits:** loopback TCP only; the TCP path exercises the missing-snapshot reason-0 branch, not getsockopt
(`UPC5` covers getsockopt); no remote network.

### UPC5 — an adopted FIFO stdout fails closed through getsockopt

**Actor:** a downstream Lean caller on its own carrier loop (`Runtime.withCarrierLoop`/`Runtime.runOn`), adopting
`Runtime.selfStdout` with its stdout redirected by the fixture to a named FIFO, plus a same-run AF_UNIX path
control.

**Boundary:** `nix develop -c bash tests/unix-peer-credentials-contract.sh UPC5`; public `Runtime.selfStdout` and
`Unix.peerCredentials` on the adopted FIFO `Runtime.Conn` and on the AF_UNIX control `Conn`.

**Given:** the fixture creates a named FIFO, starts a reader that opens and holds its read end open before the
driver is launched, and launches the driver with stdout redirected to the FIFO; the driver writes its single
record to the fixture-provided file, never to stdout; a Python AF_UNIX control peer connects to the driver's path
listener and records its identity; the driver establishes its carrier loop and awaits `Runtime.selfStdout` once.

**When:** the driver queries `peerCredentials` on the adopted FIFO connection and on the AF_UNIX control
connection, writes `self*`/`ctl*` outcome groups in one record, closes both connections through the public close
path (`closeWait`), and stops its loop.

**Then:** `selfCred=unavailable`, `selfUid=selfGid=selfPid=none`, and `selfCause` matches the exact pattern
`SO_PEERCRED getsockopt failed with errno <decimal>` (literal prefix, one or more decimal digits; reason-1
getsockopt path, not missing-snapshot and not descriptor-unavailable); the AF_UNIX control arm is `ok`,
`ctlCause=none`, matching its peer's `uid`/`gid`/`pid`. Any `ok`/`unsupported`/zero identity on the FIFO or a
wrong cause form fails.

**Why:** an adopted non-socket descriptor reaches the native `SUB_PIPE_OPEN` capture; the failed
`getsockopt(SO_PEERCRED)` must record its reason and errno and decode to a typed unavailable cause with no
credential value, while the control proves the same run's success path.

**Limits:** the FIFO is only a non-socket descriptor source; the scenario asserts the getsockopt-failure cause
form (not a fixed errno literal), never writes stdout, and does not adopt stdin/stderr. If `uv_pipe_open` refuses
the FIFO the driver cannot reach the query, which is a setup/plan revision point, not a substitute raw-FD test.
No live-clock assertion.

### UPC6 — owner-lane pinned query preserves typed errors as values

**Actor:** an owner-lane `Unix.servePinned` body on worker `0` of a two-worker executor, serving a real Python
`AF_UNIX` client connection.

**Boundary:** `nix develop -c bash tests/unix-peer-credentials-contract.sh UPC6`; public
`Unix.pinnedPeerCredentials (pc : Runtime.PinnedConn)` on the owner lane.

**Given:** a two-worker executor with carriers started; the driver binds a path listener on worker `0`; a Python
client connects and records its effective `uid`/`gid`/`pid`; `Unix.servePinned` serves one connection and runs the
body on the accepting owner lane.

**When:** inside the pinned body, before close, the driver awaits `pinnedPeerCredentials pc` (binding the returned
`Except` value and separately capturing whether it threw) and records its outcome; it then invokes
`PinnedConn.close pc` and awaits `pinnedPeerCredentials pc` again, capturing any thrown error separately, and
records `preClose`/`postClose` outcomes and `preThrew`/`postThrew`.

**Then:** pre-close arm is `ok`, `preCloseCause=none`, with `preCloseUid`/`preCloseGid`/`preClosePid` equal to the
Python peer record; `preThrew=no`; post-close arm is `unavailable`, `postCloseCause` exactly
`the connection is closed`, `postCloseUid=postCloseGid=postClosePid=none`, and `postThrew=no`; no fabricated
credential on the error value. An owner-lane throw, non-typed error, or `ok` after close fails.

**Why:** the pinned wrapper owns the same connection query but returns credential failures as `Except` values on
the owner lane; a close must stay a typed unavailable value rather than an `IO.Error` or a credential fallback.

**Limits:** one accepted served connection; does not exercise owner-route stop (covered by existing pinned-family
tests) or foreign lanes (`UPC7`); no timing assertion.

### UPC7 — pinned owner guard refuses foreign and same-index cross-executor callers

**Actor:** two live executors (`e` with two workers, `e2` with one worker) with carriers started; owner worker `0`
of `e` serves an accepted path connection and stores its `PinnedConn`; foreign worker `1` of `e` and same-index
worker `0` of `e2` each serve their own accepted connection and call `Unix.pinnedPeerCredentials` on the stored
handle.

**Boundary:** `nix develop -c bash tests/unix-peer-credentials-contract.sh UPC7`; public `Unix.servePinned`,
`Unix.pinnedPeerCredentials`, and the existing Pinned owner-lane guard.

**Given:** three fresh paths and three Python `AF_UNIX` client peers (one per serve); a fresh `Task.Join` ready
latch and done gate; the owner body records `ownerWorker=0`, `foreignLane=1`, `crossExecLane=0`, queries and
records its own succeeded credentials, stores the handle, signals readiness, then stays parked on the done gate;
the foreign and cross-executor bodies wait for readiness, run their own live serve on their lane, and call
`pinnedPeerCredentials storedPc` inside `try`/`catch`.

**When:** owner, foreign, and cross-executor attempts run in one invocation; the owner record carries its success
credential fields, and each attempt record carries only outcome kind and raw refusal text (no credential fields).

**Then:** owner credential arm is `ok`, `cause=none`, with `uid`/`gid`/`pid` equal to the owner Python peer's
fields; `foreignAttempt=refused`, `foreignKind=userError`, and `foreignText` exactly equal to the sentence
`PinnedConn.peerCredentials: the step is firing on worker <foreignLane>, not the connection's owner worker <ownerWorker> (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)`
built from the recorded `ownerWorker`, `foreignLane`, and `crossExecLane`; `crossAttempt=refused`,
`crossKind=userError`, and `crossText` exactly equal to the same sentence with firing worker `<crossExecLane>` and
owner worker `<ownerWorker>` (same numeric index on another executor is still refused). The fixture builds both
expected sentences from the recorded lane fields and compares whole strings; any successful foreign/cross call,
non-`userError` throw, wrong operation name, or substring-only match fails.

**Why:** the pinned wrapper must refuse before querying credentials on any foreign firing lane, including another
executor's same-index lane, through the established owner-refusal voice; the owner success in the same run is the
affirmative control that the call works where it is allowed.

**Limits:** exercises one owner success, one foreign-worker-1 refusal, and one cross-executor-same-index-worker-0
refusal; the unbound/no-identity branch of the same lane-refusal helper is not separately driven because a pinned
body always carries a firing lane; it is the existing parameterized refusal family with
`what=PinnedConn.peerCredentials`, not a new refusal row. No timing assertion.

### UPC8 — public surface shape and absence of a default/inhabited identity

**Actor:** compile-only public-surface probes over `LeanIn.Net.Unix`.

**Boundary:** `nix develop -c bash tests/unix-peer-credentials-contract.sh UPC8`; public Lean declarations
`LeanIn.Net.Unix.PeerCredentials`, `PeerCredentialsError`, `peerCredentials`, and `pinnedPeerCredentials`, compiled
through public module imports.

**Given:** the built `LeanIn.Net.Unix` module and loader; a positive probe source naming only public names; a
negative probe asserting `#synth Inhabited LeanIn.Net.Unix.PeerCredentials` and
`default : LeanIn.Net.Unix.PeerCredentials` fails; an affirmative same-detector control probe asserting
`#synth Inhabited UInt32` and `default : UInt32` succeeds.

**When:** the fixture compiles each probe independently with `lake env lean` against the built modules and the
same loader.

**Then:** the positive probe exits `0` while (a) constructing `{ uid := u, gid := g, pid := p }` from three
`UInt32`s, (b) projecting `uid`/`gid`/`pid` with type `UInt32`, (c) matching `PeerCredentialsError` exhaustively
with exactly `.unsupported` and `.unavailable cause`, (d) type-checking exact definitions
`LeanIn.Runtime.Conn → LeanIn.Task.EAsync PeerCredentialsError PeerCredentials` for `peerCredentials` and
`LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned (Except PeerCredentialsError PeerCredentials)` for
`pinnedPeerCredentials` (so no raw FD/FFI handle type appears in either signature), and (e) checking
`Repr`/`BEq`/`DecidableEq` use on `PeerCredentials`; the negative probe exits nonzero with diagnostics naming both
`Inhabited` and `PeerCredentials`; the same-detector control exits `0`. Any wrong probe exit or missing diagnostic
fails; a false affirmative control is setup (`2`).

**Why:** public caller compilation pins the exact immutable field types, error arms, accessor signatures and
no-handle exposure; the negative probe establishes that no default/`Inhabited` identity is supplied, with a
same-detector positive control, while remaining a compile-surface observation.

**Limits:** the non-Linux `#if defined(SO_PEERCRED)` unsupported runtime branch cannot execute on this Linux-only
host; `UPC8` compiles the `.unsupported` arm and `.unavailable` arm surface, and the runtime branch is covered by
source review and recorded as a limit, not a fabricated runtime success. The negative probe checks absence of
`Inhabited`/default, not that a manually constructed `PeerCredentials` cannot contain numeric zero (uid 0 is a
valid kernel identity).

## Contract limits

- Success scenarios (`UPC1`, `UPC2`, `UPC6`, `UPC7` owner) compare against a live local peer's actual effective
  uid/gid and pid, not a literal; CI may run as uid 0, so success is not asserted to be nonzero and zero is not
  treated as failure.
- Failure arms bind exact typed unavailable causes (closed, missing snapshot, getsockopt) and never accept a
  credential value; malformed native records are mapped to unavailable by the shared decoder.
- `UPC3`'s public boundary observes closed-state refusal; native `full_id` stale-slot keying is private
  defense-in-depth and not directly observable through a public `Conn`.
- `UPC5` relies on FIFO stdout adoption reaching `SUB_PIPE_OPEN` capture; the driver never writes stdout and
  records through a fixture file, with the FIFO read end opened by the fixture before launch. It asserts the
  getsockopt cause pattern rather than a literal errno.
- `UPC8`'s non-Linux `.unsupported` branch is compile-guarded and unexecuted on the Linux host; the public-surface
  probe and negative no-default probe pin what is compilable here.
- Peer credentials are the kernel's connection-establishment snapshot; `pid` is diagnostic only and may be
  reused; no credential revalidation after exec/setuid, no authorization policy, no abstract-namespace support,
  no descriptor passing, and no raw descriptor/FFI handle exposure are promised. No scenario calls a real LLM,
  remote network service, or live clock; loopback TCP only; watchdogs bound hangs and are not `Then` assertions.

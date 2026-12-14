# Unix-domain listener and client contract

The subject is the filesystem-path Unix-domain-socket route in `LeanIn.Net.Unix`: `Unix.listener`, a
`LeanIn.Net.Listener` over `ByteArray` path endpoints whose accepted handle is the existing `Runtime.Conn`, and
`Unix.connector`, a `LeanIn.Net.Connector` over the same endpoint type. The route is a POSIX `AF_UNIX`
filesystem-path route and is filesystem-path only on its Linux target: it binds and connects through
`uv_pipe_bind` and `uv_pipe_connect`, which treat the endpoint as a `sockaddr_un` filesystem name, so Linux
`@name` abstract-namespace paths are unavailable (the excluded `bind2`/`connect2` pair would offer them). Those
calls silently truncate at `sun_path`, which is 108 bytes including the terminating NUL, so a supported path
payload is at most 107 bytes; 108 bytes is the first length that must be refused rather than truncated. That
107-byte cap is specific to this repository's Linux targets: a future non-Linux POSIX target would need its own
cap. This repository has no Windows build target;
on Windows `uv_pipe_t` would mean a named pipe rather than a filesystem path, and that meaning is out of scope
for this route until `scidonia/leanin#60`, with no named-pipe semantics promised. The scenarios drive the public
capability records and `Pipe.connectedStream`, with one local `AF_UNIX` peer per exchange and a temporary
directory holding every path. No scenario reaches a network service, a language model or a live clock, and none
asserts on elapsed time: a watchdog only bounds an invocation that does not finish.

The driver is a temporary native executable, because the entry points behind these records are native bindings
that `lean --run` cannot invoke. `tests/uds-listener-contract.sh` writes its Lean source into a temporary
directory, compiles it from stdin with `lake env lean --load-dynlib=… --stdin -c` and links it with
`lake env leanc` against the `tcpClient` link response file after removing that executable's own root object; the
objects of `LeanIn.Net.Unix` and `LeanIn.Net.Pipe`, which `tcpClient` does not import, are passed before the
response file so the archives it lists still resolve their symbols. The
`--load-dynlib` archive carries the built interpreter implementation of `LeanIn.Runtime.AtomicUInt64` and the
socket shim, because the interpreter runs imported module initialisers while it elaborates the driver. The
fixture builds the `:o` link objects of `LeanIn.Net.Unix` and `LeanIn.Net.Pipe` — which building those modules
alone does not produce — together with `tcpClient`, so a tree with no prior object build needs no separate
pre-build step. It builds them only after the route probe above has run, so a tree without the route reports the
route's absence (status `3`) rather than a missing object; these object-facet builds are the driver run's own
setup, not a product behaviour. Nothing tracked is added and no Lake target or executable changes.

Run one scenario with `nix develop -c bash tests/uds-listener-contract.sh UDS1`, from the repository root
(`UDS1` … `UDS8`, `UA1`, `UA2`, `UA2b`, `UA3`, `UB1`, `UB2`, `UB3`). The script's exit status classifies a run
exactly:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: a record does not bind the fields the outcome names, an expected operation reported a failure, a peer fixture could not complete the exchange, or the driver did not elaborate after the route probe accepted the public route |
| `2` | setup failed: no scenario id or an unknown one, the library targets or the interpreter library did not build, the link inputs are missing, the driver did not link, the driver reported a fixture setup failure or exited without a classified record, a peer fixture never started listening, a premise the scenario cannot express does not hold, or the scenario's affirmative control was not flagged |
| `3` | the intended public route is absent at this revision: the compiler reports no `LeanIn.Net.Unix` module (no `LeanIn/Net/Unix.lean` source, or no built olean for it), or the module exists but the probe's only diagnostics are the absent `Unix.listener` and `Unix.connector` names |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`3` is reported apart from the other nonzero statuses because it is the route's own absence rather than a failure
of the behaviour under test: the driver produced no record, so nothing was asserted. The fixture distinguishes an
absent route from a broken one by building the named module first and then compiling a probe that applies
`Unix.listener.bind`, `accept`, `close` and `Unix.connector.connect` at `ByteArray` and nothing else. A build or
probe failure whose diagnostics are exactly the absent module or the absent route names is the route's absence,
which status `3` reports; any other build, probe, link or loader error is setup (`2`), because it would not
establish the absence. Once the probe accepts the route, the driver's own elaboration is part of the scenario's
`Then`: the accepted handle must be the existing `Runtime.Conn` (it is consumed through `Pipe.connectedStream`)
and `bind` and `connect` must take the path bytes, so a driver that does not elaborate fails with `1`, not `2`.
`124` and `137` are neither a `Then` nor a setup failure: the subject produced no record to assert against. The
invocation is bounded by `LEANIN_WATCHDOG` seconds (default `60`) and each build by `LEANIN_BUILD_WATCHDOG`
seconds (default `300`); a watchdog bounds a hang and establishes neither timing nor causality.

The driver prints one record line, `uds|<scenario>|key=value|…`, and the peer fixtures print one `udsPeer|…`
line. The fixture parses only a record's `key=value` fields, rejects a field without that form, an empty or
malformed key, and a repeated key, and requires exactly one record per line. Every asserted value is bound to its
own record field, a byte payload is compared as a hexadecimal field and its length is derived from that field's
byte count rather than retyped, and a scenario fails if its record carries a `failure` field.

At the C1-only base `33f842207719bb755c2d48f995490d93b0222bab` the route is absent under every name:
`LeanIn/Net` contains no
`Unix.lean`, no file or module references `LeanIn.Net.Unix`, and the shim contains only the pair-adoption path
(`uv_pipe_pair`, `uv_pipe_open`, `uv_pipe_fd_close`) with no `uv_pipe_bind`, `uv_pipe_connect` or `UV_PIPE`
listener/connect use. Running any scenario at such a revision reports status `3`: the route's own absence is the
observation and no record was produced. The existing default-endpoint TCP capability (`nix develop -c bash
tests/capability.sh CAP1`) and the N5 pipe pair (`nix develop -c bash tests/pipe.sh C1`) are the affirmative
controls that the capability shape and the per-loop adoption the scenarios build on still hold; they are not a
Unix-domain path route.

## UDS1 — an accepted connection carries a request and a reply

**Actor:** a downstream Lean client using `Unix.listener.bind` and `accept`, with one local `AF_UNIX` client as
the peer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UDS1`. A temporary driver
binds the path, accepts the Python client's connection and drives the accepted `Runtime.Conn` through
`Pipe.connectedStream`; the fixture observes the driver's record and the peer's record.

**Given:** a fresh path inside the fixture's temporary directory, a fixed request the Python client sends and a
fixed reply the driver writes back.

**When:** the caller invokes the scenario once; the peer connects, sends its request and reads to end of stream.

**Then:** the record's `bind`, `accept` and `close` fields report `ok`; the driver's `requestHex` equals the
peer's `sentHex` and its `requestLen` equals that payload's byte count; the peer's `receivedHex` equals the
driver's `replyHex` and the peer's `receivedLen` equals the reply's byte count; both payloads are nonempty. A
record whose counts merely agree with each other, or whose hex fields are present but bound to the other
direction, fails.

**Why:** a listener that accepts a path connection is only useful if the accepted handle carries bytes both ways
through the carrier's connected stream, not merely a slot number.

**Limits:** the exchange is one request and one reply over one accepted connection in the fixture's own temporary
directory. The scenario establishes the bytes both peers observed, not any throughput, ordering beyond the single
exchange, or peer-address property.

## UDS2 — accept and connect complete on the loops that own the sockets

**Actor:** a downstream Lean client using the public listener and connector on two distinct carrier loops.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UDS2`. The driver runs a
server computation on one executor's carrier and a client computation on another executor's carrier, and the
fixture observes each loop's recorded owner and native context plus the thread each completion resumed on.

**Given:** two executors each with one dedicated carrier, so two distinct loops with distinct owner threads and
distinct native contexts; the server binds on its own carrier loop and the client connects on its own.

**When:** the caller invokes the scenario once; the client connects after the server reports that its path is
bound.

**Then:** `connectResumeTid` equals `clientOwnerTid`, `acceptResumeTid` equals `serverOwnerTid`, and
`acceptedCtx` equals the server loop's native context, where `clientOwnerTid`, `serverOwnerTid` and the two
native contexts are the carriers' own recorded observations. Same-run swapped-owner controls must be rejected:
`acceptResumeTid` must differ from `clientOwnerTid`, `connectResumeTid` must differ from `serverOwnerTid`, and
`acceptedCtx` must differ from the client loop's context. The premises that the operations were issued on their
owner loops (`bindIssueTid` equals `serverOwnerTid`, `connectIssueTid` equals `clientOwnerTid`) and that the two
loops are distinct must hold, or the run is a setup failure. The record also carries the connector's own
connection context for diagnosis; the outcome does not assert it.

**Why:** a completion that lands on another carrier would run socket work on a loop it does not own, which is the
placement a path listener and connector must not introduce.

**Limits:** the assertion is about the loop that resumed the completion and the context the socket slot lives
in, not about a general OS-thread placement promise; a same-run swapped pairing is what rejects a coincidental
equality. The fixture selects the loops itself, so a process with only one loop cannot exercise it.

## UDS3 — a body served for an accepted connection starts on the accepting loop

**Actor:** a downstream Lean client accepting a connection through the public capability and serving it with
`Runtime.Conn.servePinned`.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UDS3`. The driver accepts
on the server carrier, calls `Conn.servePinned` on the accepted connection from that accepting step, and records
the body's entry thread separately from the accepting thread.

**Given:** a server carrier loop on one executor and a client carrier loop on another, the listener bound on the
server loop and the client sending one line.

**When:** the caller invokes the scenario once.

**Then:** `serve` reports `ok`, `bodyEntries` is `1`, `acceptResumeTid` equals `serverOwnerTid` — so the
accepting thread the next comparison names is the server carrier the fixture selected — and `bodyEntryTid` equals
`acceptResumeTid`; a same-run swapped-owner control must be rejected, so `bodyEntryTid` differs from
`clientOwnerTid`. The premises that the two loops are distinct and that each program ran on its own carrier must
hold, or the run is a setup failure. The record also carries the body's `acceptedLoopId?` reading for diagnosis;
the outcome does not assert it.

**Why:** an accepted body that starts on a foreign loop breaks the ownership rule the pinned route exists to
enforce, and it would surface as a refusal or a misplacement only when a body reads or writes.

**Limits:** the body is entered and performs one pinned receive on the connection; the scenario establishes the
entry placement and the one body entry, not continuation placement for every later operation.

## UDS4 — a connector to a missing path reports an error

**Actor:** a public Unix-domain connector client.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UDS4`; the driver creates a
sibling marker file beside the connector path in the fixture's temporary directory, applies the same `fileExists`
detector to the marker and to the connector path, and calls `Unix.connector.connect` with a path in that directory
that no socket occupies.

**Given:** the connector path does not exist and its sibling marker does; the driver writes the marker, the same
`fileExists` detector finds that marker present, and only after that reading does the driver check the connector
path with that detector, immediately before the call.

**When:** the caller invokes the scenario once.

**Then:** `pathControlPresent` is `1` — the same detector found the sibling marker present in this run — and
`pathAbsent`, read after it, is `1` — the driver checked that the connector path was absent at the call —
`result` reports `error`, and `resultKind` reports `userError`: the native refusal of the verified absent path
delivers `Except.error IO.Error` through the public `EAsync IO.Error` channel, not an uncaught driver failure, a
successful connection or a parked operation. A control that does not find the marker is a setup failure, because
the detector was not shown to report a present path and its negative reading would prove nothing; a target the
detector finds present is likewise a setup failure, since an absent path is the premise of the call whose refusal
this outcome pins. The scenario does not assert the error message. A success, a missing `result` or `resultKind`
field, or a different kind fails; a run that does not finish is the watchdog's `124`, reported apart from both.

**Why:** a missing path is the ordinary first failure a client meets, and a connect that parks instead of failing
would strand the caller's step with no error to report. The path was verified absent before the call, so the
error this scenario pins is the native call's own refusal of that absent path rather than a malformed endpoint's.

**Limits:** one verified-absent connector path and one present sibling marker are the premises. The marker is a
local fixture whose only role is that same-run positive reading; the scenario asserts the detector reported this
marker present and this connector path absent, not a general filesystem promise. It asserts the public error
channel and the `userError` kind for this input state, not a deadline, an error message or a validation order. It
adds no existing-regular-file case: no portability evidence is available for one, and it would add no needed
error-channel distinction.

**Relationship to UDS5:** UDS4 exercises native refusal of an absent path; UDS5 exercises malformed endpoint
input. Both may surface through the same `IO.Error.userError` variant, so what distinguishes them is the input
state the caller supplied, not the error constructor. A `userError` from an empty, NUL-containing or over-long
path does not make UDS5 a missing-path case, and UDS4's absent path is not malformed input.

## UDS5 — malformed endpoint inputs are rejected by both public records

**Actor:** a public Unix-domain listener consumer and a public Unix-domain connector client.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UDS5`; the driver calls
`Unix.listener.bind` and `Unix.connector.connect` with the empty path, a path containing an embedded NUL byte, and
a path of exactly 108 bytes — the first length that cannot fit the Linux target's 107-byte filesystem-path bound
— then binds one valid path as the affirmative control for the same filesystem detector.

**Given:** a fresh empty directory inside the fixture's temporary directory; an empty input; a NUL-containing
input whose prefix names an entry inside that directory; a path of exactly 108 bytes beneath it, built from the
directory's own byte length so the fixture derives the length rather than retyping it; and a valid path there.

**When:** the caller invokes the scenario once.

**Then:** the listener fields `empty`, `nul` and `long`, and the connector fields `connectEmpty`, `connectNul` and
`connectLong`, each report `error` through the public `EAsync IO.Error` channel, with no driver-level `failure`;
the scenario pins no error kind for these fields. The directory's entry list is unchanged after the three
rejected binds, so nothing was created under a truncated or NUL-terminated name, and the affirmative control uses
the same detector: `valid` reports `ok` and the entry list then contains exactly `valid`. A record that reports a
successful invalid bind or connect, or an entry left behind by one, fails; a control that does not show the valid
bind is a setup failure because the detector would not have found a created entry.

**Why:** a path that is truncated at the native boundary binds or connects to a different name than the caller
asked for, and an empty or NUL-containing path has no filesystem meaning; both public records must refuse
malformed input rather than act on a substituted name.

**Limits:** the bound is a property of the current Linux target: `sockaddr_un`'s `sun_path` is 108 bytes including
the terminating NUL, so a filesystem path can carry at most 107 bytes and 108 is the first invalid length. The
scenario supplies exactly 108 bytes, so an over-long path must fail loudly through the public error channel
instead of libuv silently truncating it at `sizeof(sockaddr_un.sun_path)` to a different name; it pins this
repository's Linux target's bound, not a portable maximum, so a future non-Linux POSIX target would need its own
cap. The route uses `uv_pipe_bind` and `uv_pipe_connect`, not the `bind2`/`connect2` pair, so Linux `@name`
abstract-namespace sockets are unsupported and every endpoint in this contract is a filesystem path; the
scenario exercises only filesystem-path inputs. Windows named-pipe semantics are out of scope until
`scidonia/leanin#60`. The observable distinguishes a rejection from a native bind or connect that accepted a
truncated name, and the listener-side detector shows no entry was created, but the scenario does not prove that
validation happened before the native call when the native call would itself have refused the bytes, because both
produce the same public outcome and the same empty directory. It does not duplicate UDS4's missing-path connect:
UDS4 covers a verified-absent path, while this scenario covers malformed input. It adds no existing-file case,
because no OS-portability evidence is available and it adds no needed error-channel distinction.

## UDS6 — a bind over an existing file leaves it untouched

**Actor:** a public Unix-domain listener consumer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UDS6`; the fixture creates
a regular marker file at the requested path and the driver calls `Unix.listener.bind` on that path.

**Given:** a marker file with fixed contents, created and read by the fixture before the driver runs.

**When:** the caller invokes the scenario once.

**Then:** the record's `result` reports `error`, the marker still exists, and its bytes are identical to the bytes
read before the call — the fixture digests the file before and after with the same command.

**Why:** a bind that unlinks an existing path to make room destroys whatever occupied the name, which is a
caller's file, not the listener's.

**Limits:** the detector compares the path's bytes and existence before and after; it does not compare inode
identity, so an unlink followed by a byte-identical recreation would satisfy it.

## UDS7 — a bound path is absent when the public close returns

**Actor:** a public Unix-domain listener consumer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UDS7`; the driver binds a
fresh path, checks it with `System.FilePath.pathExists`, calls `Unix.listener.close` through the existing
`Runtime.runOn` test-driver boundary, and checks the same path immediately when that invocation returns. No
owner-loop drive occurs between that return and the second check.

**Given:** a fresh path in the fixture's temporary directory that no entry occupies, and no timing assumption: the
close is queue-based, and the check is made at the public completion boundary rather than at the native call's
submission.

**When:** the caller invokes the scenario once.

**Then:** the record's `bind` and `close` fields report `ok` — the bind and the close both succeeded —
`presentBefore` is `1` and `presentAfter` is `0`: the same detector finds the path after the bind and, when
`close` returns, no longer finds it. The driver runs no owner-loop turns after `close` returns and before the
`presentAfter` read, and the scenario asserts no turn count; `Runtime.runOn`'s post-completion `npUvCtxRunNowait`
pair (`LeanIn/Runtime/Driver.lean:188-191`) may already have applied the queued native close before it returns.
A path that is still present when the close returns fails. The scenario makes no immediate-rebind promise: it
asserts absence at the close invocation's return, not that a bind of the same path succeeds next.

**Why:** libuv removes a bound pipe name when its owner loop applies the native close, and a test or a later bind
that assumes the path survives that return races the loop rather than observing it.

**Limits:** the observation is the public `Runtime.runOn` completion, so the scenario asserts neither the raw
queued close's own phase nor any timing guarantee, and it drives no loop turn to obtain the outcome. libuv unlinks
the bound pathname, not the inode, when it applies the native close, so an application that replaces that
directory entry while the listener is live can have the replacement removed too; the scenario checks neither inode
identity nor preservation, and applications must not rely on the library keeping a replacement at the bound path.
No inode-identity cleanup, typed cleanup error or immediate rebind is promised.

## UDS8 — a connector's connected stream carries bytes both ways

**Actor:** a downstream Lean client calling `Unix.connector.connect` and driving the returned connection through
`Pipe.connectedStream`, with one local Python `AF_UNIX` echo peer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UDS8`; the peer binds and
listens before the driver connects, and both sides print one record.

**Given:** the peer's path and a readiness file it creates after listening; a fixed request the driver sends and
the peer echoes.

**When:** the caller invokes the scenario once.

**Then:** the record's `connect` and `close` fields report `ok`; the driver's `sentHex` equals the peer's
`receivedHex`, and its `receivedHex` equals the peer's `sentHex`, with each length equal to its hex field's byte
count and both payloads nonempty.

**Why:** a connector that returns a handle the carrier's connected stream cannot drive would leave the client
unable to send or receive through the route it was given.

**Limits:** one connection and one echo over the fixture's temporary path; the scenario establishes the bytes,
not buffering, partial-write behaviour or any property of the peer beyond what it recorded.

## UA1 — a bind whose directory is absent reports a typed error

**Actor:** a public Unix-domain listener consumer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UA1`; the driver creates a
sibling marker file beside the directory that will hold the bind path, applies the same `fileExists` detector to
the marker and to that directory, and calls `Unix.listener.bind` with a path inside the absent directory.

**Given:** the bind path's directory does not exist and its sibling marker does; the driver writes the marker, the
same `fileExists` detector finds that marker present, and only after that reading does the driver check the
directory with that detector, immediately before the bind path is constructed and passed.

**When:** the caller invokes the scenario once.

**Then:** `pathControlPresent` is `1` — the same detector found the sibling marker present in this run — and
`dirAbsent`, read after it, is `1` — the driver checked that the bind path's directory was absent at the call —
`result` reports `error`, and `resultKind` reports `userError`: the bind refusal on an absent directory delivers
`Except.error IO.Error` through the public `EAsync IO.Error` channel, not an uncaught driver failure, a success or
a parked operation. A control that does not find the marker is a setup failure, because the detector was not
shown to report a present path and its negative reading would prove nothing; a directory the detector finds
present is likewise a setup failure, since an absent directory is the premise of the call whose refusal this
outcome pins. The scenario does not assert the error message. A success, a missing `result` or `resultKind` field,
or a different kind fails; a run that does not finish is the watchdog's `124`, reported apart from both.

**Why:** binding beneath a directory that does not exist is an ordinary listener-side failure, and a bind that
parks or reports success would leave the caller with no error for a path that cannot be created.

**Limits:** one verified-absent directory and one present sibling marker are the premises. The marker is a local
fixture whose only role is that same-run positive reading; the scenario asserts the detector reported this marker
present and this directory absent, not a general filesystem promise. It asserts the public error channel and the
`userError` kind for this input state, not a deadline, an error message or a validation order. It does not
duplicate UDS4's connector-side missing path, UDS5's malformed endpoint input or UDS6's existing-file bind.

## UA3 — a bind of an over-long path reports the typed cap refusal

**Actor:** a public Unix-domain listener consumer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UA3`; the driver builds a
path of exactly 108 bytes beneath a fresh temporary directory and calls `Unix.listener.bind` on it, recording the
call's typed outcome.

**Given:** a fresh empty directory inside the fixture's temporary directory; a path of exactly 108 bytes beneath
it, built from the directory's own byte length so the fixture derives the length rather than retyping it.

**When:** the caller invokes the scenario once.

**Then:** `longPathLen` is `108`, `result` reports `error`, `resultKind` reports `userError`, and `resultText`
ends with `a Unix-domain path is limited to 107 bytes and this one is 108 bytes` — the documented cap refusal
naming the Linux target's 107-byte bound and this path's own length. The internal `Io.startPipeListener:` layer
prefix is not pinned. A successful bind, a missing or different kind, or a message without that sentence fails; a
run that does not finish is the watchdog's `124`, reported apart from both.

**Why:** 108 bytes is the first filesystem-path payload that cannot fit `sockaddr_un.sun_path`, so refusing it
before the native call is what prevents libuv from truncating the name and binding a path the caller did not ask
for.

**Limits:** the bound is a property of the current Linux target's `sun_path` (108 bytes including the terminating
NUL), not a portable maximum. The scenario exercises the listener-side bind only; UDS5's connector-side over-long
connect stays unchanged and its `long` field still pins no kind, and UA3 is additive rather than a change to that
outcome. It asserts the public error channel, the `userError` kind and the documented cap sentence, not the internal
`what` prefix of the message and not the exact point of validation relative to the native call when a native
refusal could also fail.

## UA2 — accept after the listener's close reports a typed error

**Actor:** a public Unix-domain listener consumer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UA2`; the driver takes the
socket path and a close-marker path (`"$sock.closed"`), binds the fresh path, calls `Unix.listener.close` on that
listener, writes `closed` to the marker once close has returned, and then calls `Unix.listener.accept` on the same
listener, recording each operation's outcome separately.

**Given:** a fresh path in the fixture's temporary directory that no entry occupies.

**When:** the caller invokes the scenario once.

**Then:** the record's `bind` and `close` fields report `ok` — the bind and the close both succeeded — `accept`
reports `error`, and `acceptKind` reports `userError`: the accept-stopped refusal reaches the caller as the
accept call's own typed outcome through the public `EAsync IO.Error` channel, not as a driver-level `failure`, a
success or a parked operation. A success, a missing `accept` or `acceptKind` field, or a different kind fails;
if the close has returned (its marker exists) and the accept issued after it never resolves within the watchdog
bound, the scenario's own `Then` fails; a run that does not finish without the marker is the watchdog's `124`,
reported apart from both.

**Why:** an accept issued against a closed listener has no live accept loop to park on and must refuse loudly
with a typed error rather than hang the caller's step or return a handle.

**Limits:** one bind-close-accept sequence on one carrier loop; the scenario asserts the error channel and the
`userError` kind, not the message, timing or cleanup promises already carried by UDS7.

## UA2b — close resolves an accept already parked on the listener

**Actor:** two programs on one carrier: an acceptor that binds the path and parks in `Unix.listener.accept`, and a
closer that takes that listener from a holder and calls `Unix.listener.close` while the accept is parked.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UA2b`; the driver compiles
through the fixture's existing driver route and takes the socket path and a close-marker path (`"$sock.closed"`).
The acceptor walks the carrier lane first, sets the shared holder and signals its bound latch in one synchronous
stretch, then calls `accept`; the closer is spawned only after that latch is signalled, waits for it, takes the
listener from the holder, calls `close` and writes `closed` to the marker path to prove the close returned.

**Given:** a fresh socket path and a fresh sibling marker path in the fixture's temporary directory, one started
carrier, and two `spawnCallerLane` programs ordered so the acceptor's `accept` is parked on the listener's table
before the closer's `close` is dequeued.

**When:** the caller invokes the scenario once.

**Then:** the record's `bind` and `close` fields report `ok`, `accept` reports `error`, `acceptKind` reports
`userError`, and `acceptText` is exactly `Io: the listener's accept loop was stopped` — the abort path's
existing message delivered through the route the parked accept registered, not a driver-level `failure`, a
success or a different refusal. If the close has returned (its marker exists) and the parked accept never
resolves within the watchdog bound, the scenario's own `Then` fails; a run that does not finish without the
marker is the watchdog's `124`, reported apart from both.

**Why:** an accept already parked on the listener when close runs must be resolved with the terminal refusal
instead of waiting forever for a native event that a closed listener can no longer produce, and the refusal must
carry the abort path's exact voice so callers see one stop message for this listener.

**Limits:** one parked accept and one close on one carrier, synchronized only by the fixture's latches and the
executor's pinned lane — no clock, no peer connection and no timing promise. The marker is driver-side staging in
the scenario's temporary directory whose only role is to show that close returned; the scenario asserts the
accept's typed refusal and exact message, not what happens to a second parked accept or to later operations.

## UB1 — the applied close removes the bound path it created (same inode)

**Actor:** a public Unix-domain listener consumer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UB1`; the driver binds a
fresh path that no entry occupies, checks it, calls `Unix.listener.close` through the existing `Runtime.runOn`
test-driver boundary, and checks the same path when that invocation returns. No owner-loop drive occurs between
that return and the check.

**Given:** a fresh path in the fixture's temporary directory and no timing assumption beyond the UDS7 boundary.

**When:** the caller invokes the scenario once.

**Then:** the record's `bind` and `close` fields report `ok`, `presentBefore` is `1` and `presentAfter` is `0`,
and the shell finds no entry at the path after the driver exits. The close removed the entry the bind created:
at that boundary the entry still resolves to the identity the bind recorded, so the conditional removal applies.

**Why:** the applied close removes the bound pathname only when it still resolves to the identity recorded at
bind; the same-inode case is the removal side of that rule.

**Limits:** this scenario pins removal in the same-inode case only; the replaced-entry case is UB2's subject and
the immediate rebind is UB3's. It asserts no timing guarantee beyond the `Runtime.runOn` completion boundary and
drives no loop turn to obtain the outcome.

## UB2 — a replacement at the bound path survives the applied close

**Actor:** a public Unix-domain listener consumer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UB2`; the driver binds a
fresh path, writes a marker regular file at that bound path — replacing the socket's directory entry with a
different inode by construction — calls `Unix.listener.close`, and reads the file back when the close returns.

**Given:** the replacement is an ordinary regular file the driver itself writes; no external system is involved.

**When:** the caller invokes the scenario once.

**Then:** the record's `bind`, `replace` and `close` fields report `ok`, `replacedPresent` is `1` and
`replacedIntact` is `1`, where `replacedIntact` compares the read-back bytes with the marker the driver wrote.
The shell independently asserts the file exists and its content equals the marker. The file that replaced the
bound path is left untouched by the applied close.

**Why:** the applied close unlinks the bound path only when it still resolves to the `st_dev`/`st_ino` identity
recorded right after the shim's `bind` — the entry's identity no longer matches, so the removal is skipped and
the replacement survives. At the base revision libuv unlinked the stored pathname by name, removing the
replacement with it; the conditional check is what changed.

**Limits:** the scenario exercises the replaced-entry case only and asserts nothing about the socket's own
removal in that case; a crash or unclean exit path that never applies the close is outside this contract. The
identity is the on-disk entry's, observed by `stat` after bind — no `fstat`-of-socket identity is asserted.

## UB3 — the same path binds again immediately after a clean close

**Actor:** a public Unix-domain listener consumer.

**Boundary:** the public invocation `nix develop -c bash tests/uds-listener-contract.sh UB3`; the driver binds a
fresh path, closes it, and binds the same path again immediately when the close returns — at the
`Runtime.runOn` completion boundary, with no additional owner-loop drive — then closes it again.

**Given:** the same path bytes are passed to both binds; the second bind is issued at the same boundary at which
UB1 and UDS7 observe absence.

**When:** the caller invokes the scenario once.

**Then:** the record's `bind1`, `close1`, `bind2` and `close2` fields report `ok`, `presentAfterClose1` is `0`,
`presentFinal` is `0`, and the shell finds no entry at the path after the driver exits. Binding the same path
again immediately after a clean close succeeds: no stale-file refusal, no manual cleanup step between the close
and the rebind.

**Why:** the applied close both removes the bound entry (identity still matching) and retires the listening
handle, so the next bind takes the fresh-bind path on the same name; a leftover socket file would make the
second bind fail.

**Limits:** the rebind is asserted at the `Runtime.runOn` completion boundary with no extra drive, the same
boundary at which absence is asserted; a rebind issued before that boundary is outside this contract. A close
that was never applied (loop gone, context retired mid-queue) is outside this contract's scope.

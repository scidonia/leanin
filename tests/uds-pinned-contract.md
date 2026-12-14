# Pinned Unix-domain connect, accept and promotion compatibility contract

The subject is the filesystem-path Unix-domain pinned route added beside the existing
`LeanIn.Net.Unix` listener and connector: `Unix.connectPinned` reaches a path socket born pinned on the calling
step's carrier and returns the opaque `Runtime.PinnedConn`, `Unix.servePinned` serves path-listener connections
pinned on the accepting carrier, and the same handle participates in the established `Conn.servePinned`
promotion checks. The scenarios drive those public entries, with one local Python `AF_UNIX` peer per exchange
inside a temporary directory. No scenario reaches a network service, a language model or a live clock, and none
asserts on elapsed time: a watchdog only bounds an invocation that does not finish.

The driver is a temporary native executable, because the entry points behind these records are native bindings
that `lean --run` cannot invoke. `tests/uds-pinned-contract.sh` writes its Lean source into a temporary
directory, compiles it from stdin with `lake env lean --load-dynlib=… --stdin -c` and links it with
`lake env leanc` against the `tcpClient` link response file after removing that executable's own root object; the
objects of `LeanIn.Net.Unix` and `LeanIn.Net.Pipe`, which `tcpClient` does not import, are passed before the
response file so the archives it lists still resolve their symbols. The `--load-dynlib` archive carries the built
interpreter implementation of `LeanIn.Runtime.AtomicUInt64` and the socket shim, because the interpreter runs
imported module initialisers while it elaborates the driver. The fixture builds the `:o` link objects of
`LeanIn.Net.Unix` and `LeanIn.Net.Pipe` — which building those modules alone does not produce — together with
`tcpClient`, so a tree with no prior object build needs no separate pre-build step. It builds them only after the
scenario's route probe has run, so a tree without the route reports the route's absence (status `3`) rather than a
missing object; these object-facet builds are the driver run's own setup, not a product behaviour. Nothing
tracked is added and no Lake target or executable changes.

Run one scenario with `nix develop -c bash tests/uds-pinned-contract.sh UP1`,
`nix develop -c bash tests/uds-pinned-contract.sh UP2`, or `nix develop -c bash tests/uds-pinned-contract.sh UP3`,
from the repository root. This pair covers `UP1`, `UP2` and `UP3`. The script's exit status classifies a run
exactly:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: a record does not bind the fields the outcome names, an expected operation reported a failure, a peer fixture could not complete its side, or the driver did not elaborate after the route probe accepted the public route |
| `2` | setup failed: no scenario id or an unknown one, the library targets or the interpreter library did not build, the link inputs are missing, the driver did not link, the driver reported a fixture setup failure or exited without a classified record, a peer fixture never started listening, a premise the scenario cannot express does not hold, or the scenario's affirmative control was not flagged |
| `3` | the intended public route is absent at this revision: the compiler reports no `LeanIn.Net.Unix` module (no `LeanIn/Net/Unix.lean` source, or no built olean for it), or the module exists but the probe's only diagnostics are the absent route names |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`3` is reported apart from the other nonzero statuses because it is the route's own absence rather than a failure
of the behaviour under test: the driver produced no record, so nothing was asserted. The fixture distinguishes an
absent route from a broken one by building the named module first and then compiling a probe that names only
that scenario's public surface: for `UP1`, `Unix.connectPinned`, `Runtime.PinnedConn`,
`Pinned.awaitShared` and `Shared.ofEAsync`; for `UP2`, `Unix.servePinned` and `Runtime.servePinnedJoin`; for
`UP3`, `Io.connectPipePinnedChecked`. A build or probe failure whose diagnostics are exactly the absent module or
the absent route names is the route's absence,
which status `3` reports; any other build, probe, link or loader error is setup (`2`), because it would not
establish the absence. Once the probe accepts the route, the driver's own elaboration is part of the scenario's
`Then`: a driver that does not elaborate fails with `1`, not `2`. `124` and `137` are neither a `Then` nor a setup
failure: the subject produced no record to assert against. The invocation is bounded by `LEANIN_WATCHDOG` seconds
(default `60`) and each build by `LEANIN_BUILD_WATCHDOG` seconds (default `300`); a watchdog bounds a hang and
establishes neither timing nor causality.

The driver prints one record line, `uds|<scenario>|key=value|…`, and the peer fixtures print one `udsPeer|…`
line. The fixture parses only a record's `key=value` fields, rejects a field without that form, an empty or
malformed key, and a repeated key, and requires exactly one record per line. Every asserted value is bound to its
own record field, a byte payload is compared as a hexadecimal field and its length is derived from that field's
byte count rather than retyped, and a scenario fails if its record carries a `failure` field.

At base revision `370903978f33a3f88911619ff9e18bf70a9d9fe0` the pinned Unix-domain connect surface is absent
under every name: `LeanIn/Net/Unix.lean` exposes only the unpinned `connector.connect` → `Io.connectPipe` and no
`Pinned` symbol, the pinned connect route in `LeanIn/Runtime/Io.lean` matches only `Std.Net.SocketAddress`
(`connectPinnedAttempt`/`connectPinnedChecked`), and no `connectPipePinned*`, `Unix.connectPinned`,
`servePinnedJoin` or `Unix.servePinned` exists anywhere. At that revision no single-listener pinned serve for
path listeners exists under any name either: the base's pinned accepted-side entries are the TCP group route
(`serveGroupCarriers`) and the `Conn.servePinned` opt-in, no capability-level pinned serve exists for
`Unix.Listener`, and no `servePinnedJoin`/`Unix.servePinned` symbol exists anywhere. The accepted-side
equivalent exposure at base is the two-step accept plus `Conn.servePinned`: an accepted path-listener connection
could be pinned by two caller steps, with the route installed only at the `servePinned` call and no joined serve
entry. What `UP2` pins is the one-entry serve that installs the accepting carrier's route before the body's
first step and joins every body before returning, which is absent under any name at base. Running `UP1`, `UP2` or
`UP3` at that revision reports status `3`: each scenario's own probe names its surface (`Unix.connectPinned` and
`Runtime.PinnedConn` for `UP1`; `Unix.servePinned` and `Runtime.servePinnedJoin` for `UP2`;
`Io.connectPipePinnedChecked` for `UP3`), the route's own absence is the observation, and no record was produced.
The unpinned Unix-domain route works at that revision (`nix develop -c bash tests/uds-listener-contract.sh UDS1`
passed at the isolated base copy, and the route probe accepts `Unix.listener`/`Unix.connector`), so the fixture's
record parsing and peer exchange already bind an existing
route; in the `UP1` run the same peer echo and field bindings apply to the pinned connect, in the `UP2` run the
foreign attempt's own serve completes on the connection it owns as the same-call control for the refusal
detector, and in the `UP3` run the unpinned echo exchange and the direct pinned serve of an unpinned accepted
connection are the controls for the born-pinned refusal.

## UP1 — a pinned connect is born owned on the calling carrier

**Actor:** a downstream Lean driver composing `Unix.connectPinned`, `Conn.servePinned`, `PinnedConn` operations
and `Unix.listener`/`Listener.accept` on its own executors' carriers, with one local Python `AF_UNIX` echo peer as
the server.

**Boundary:** the public invocation `nix develop -c bash tests/uds-pinned-contract.sh UP1`. The temporary driver
runs its main program on worker `0`'s pinned lane of executor `e` (two workers), connects outbound to the Python
echo peer from inside a pinned serve body on worker `0`, echoes through the pinned handle, and attempts a send on
the same handle from worker `1` of `e` and from worker `0` of a distinct executor `e2` (one worker), each inside
a pinned serve body on that lane; the fixture observes the driver's record and the echo peer's record.

**Given:** a Python echo server listening at a fresh path inside the fixture's temporary directory; three fresh
paths for the driver's path listeners (one on worker `0`, one on worker `1`, one on worker `0` of `e2`); a fixed
request the driver sends through its pinned handle.

**When:** the caller invokes the scenario once; the driver connects to the echo peer on worker `0`, exchanges
one request and echoed reply through the pinned handle, then fires the off-owner and cross-executor attempts on
the stored handle while the born-pinned body is still open.

**Then:** `connect` reports `ok`; `ownerWorker` is `0`; `replyHex` is nonempty and equals the echo peer's
`sentHex` byte-for-byte with `replyLen` derived from `replyHex`; the off-owner attempt on worker `1` reports
`foreignAttempt=refused` with a refusal text in the owner-refusal voice, and the worker index parsed from that
text as the attempt lane equals `foreignLane` (`1`) and differs from `ownerWorker`, while the owner index parsed
from the same text equals `ownerWorker` and equals `foreignRefusalOwner`; the same-index attempt on worker `0` of
the distinct executor `e2` reports `crossExecAttempt=refused`, its refusal text names attempt worker
`crossExecLane` (`0`, equal in index to `ownerWorker`) and owner worker `ownerWorker`, and the parsed owner equals
`crossExecRefusalOwner`. A record carrying a `failure` field, an unpinned handle passing a pinned assertion, a
successful off-owner send, or a refusal text whose parsed owner index does not bind `ownerWorker` (or whose voice
is not `PinnedConn.send`'s owner refusal) fails. The echo peer's own record must show the same hexadecimal
payload it received and sent, with matching derived lengths.

**Why:** a pinned connect is only useful if the connection's operations are owned by the carrier lane that ran
the connect, while every other lane — including the same worker index of another executor — is refused with the
owner error rather than performing socket work. The two-key check is what distinguishes the same numeric index
from ownership.

**Limits:** the scenario exercises one outbound connect, one request/reply echo, and two off-owner attempts on a
handle that stays open. It asserts the refusal the public `PinnedConn.send` reports and the parsed worker
indices, not the opaque owner token, and it does not exercise the connect deadline, a timed-out connect, or
repeated concurrent attempts. The accept-socket peers exist only to keep a serve body open on the target lanes;
they carry no asserted payload.

## UP2 — a path listener serves an accepted connection pinned on the accepting carrier

**Actor:** a downstream Lean driver binding a path listener on the calling driver's own carrier loop (worker `0`)
and serving through `Unix.servePinned`/`Runtime.servePinnedJoin`, with one local Python `AF_UNIX` echo peer as
the connecting client.

**Boundary:** the public invocation `nix develop -c bash tests/uds-pinned-contract.sh UP2`. The temporary driver
runs its main program on worker `0`'s pinned lane of an executor with two workers, binds the path listener on
that carrier loop, launches a foreign-attempt helper and spawns the pinned serve task for one connection through
`Unix.servePinned`, awaits the helper's done-gate release, and then awaits the serve task's result; the pinned
body echoes the peer's line, waits on the done gate, and then fails with the join-probe error, while the helper
serves an owned accepted connection on worker `1` and attempts a send on the accepted handle from that body; the
fixture observes the driver's record and the echo peer's record.

**Given:** a fresh path for the subject listener inside the fixture's temporary directory, with a Python client
peer that connects to it, sends one fixed line and records what it sent and received; a fresh path for the
foreign attempt's listener, fed by an accept-socket peer; one executor with two workers and two bound carrier
loops.

**When:** the caller invokes the scenario once; the driver binds its listener, spawns the foreign-attempt helper
and the `Unix.servePinned` task for one connection, and its body receives the peer's line, sends it back through
the same pinned handle, records the carrier worker, the accepting loop id and the echoed bytes, stores the
handle, resolves the helper's ready cell and parks on the done gate; the helper serves the second connection
pinned on worker `1` and fires an off-owner `PinnedConn.send` on the stored accepted handle before releasing the
gate; the body then fails with the join-probe error, and the driver awaits the helper and then the serve task's
result.

**Then:** `serveJoined` reports `ok` and `serveFailureText` is the body's typed join-probe failure `up2 join
probe: the body completed its pinned echo` — the serve's result carries the body's typed join-probe failure,
binding that the serve awaited every launched body before returning; `ownerWorker` is
`0` — the driver's declaration of the accepting carrier's worker; `replyHex` is nonempty and equals the echo
peer's `sentHex` byte-for-byte with `replyLen` derived from `replyHex` — the accepted connection completed I/O
in its pinned body through `PinnedConn.recv`/`send`; `acceptedLoopId` is a numeric value (a digit string) — the
body's `PinnedConn.acceptedLoopId?` observation naming the accepting carrier's loop thread (a diagnostic binding
whose value the outcome does not assert beyond being numeric); and the foreign attempt on worker `1` reports
`foreignAttempt=refused` with a refusal text that parses as the whole `PinnedConn.send` owner-refusal sentence
whose attempt lane equals `foreignLane` (`1`) and differs from `ownerWorker`, and whose owner index equals
`ownerWorker` (`0`) and binds `foreignRefusalOwner`. A record carrying a `failure` field, missing `serveJoined`
or `serveFailureText`, a `serveJoined` value other than `ok`, a `serveFailureText` that is not the body's
join-probe failure text, a successful foreign send, a refusal text that is not the owner-refusal voice, or a
parsed index that does not bind the declared lanes fails. The echo peer's own record shows the same hexadecimal
payload it sent and received, with matching derived lengths, and the foreign attempt's own serve completes on the
connection it owns.

**Why:** a path listener served through one pinned entry must install the accepting carrier's pinned delivery
route before the body's first step, run the body as a `PinnedConn → Pinned Unit` on that carrier, join every
body before returning, and keep the same two-key owner check on the accepted handle so a foreign carrier is
refused with the owner error rather than performing socket work.

**Limits:** the scenario exercises one accepted connection, one request/reply echo in its pinned body, and one
foreign attempt fired from worker `1` on the stored handle while the subject body stays open. It does not
exercise a second accept, a refused installation, connection movement, or the install-refused refusal path; the
foreign attempt's own serve is an immediately-returning control on a connection the calling step owns. The
accept-socket peer for that control exists only to complete the accept and carries no asserted payload. The
echo completed before the body parked on the done gate; the marker failure after the gate releases is the join
evidence carried by the serve's result, not an I/O failure of the echo.

## UP3 — a born-pinned connection refuses `Conn.servePinned` while unpinned connections serve

**Actor:** a downstream Lean driver composing `Io.connectPipePinnedChecked`, `Conn.servePinned`,
`Unix.listener`/`Listener.accept`, `Unix.connector.connect` and `Pipe.connectedStream` on its own executor's
carriers, with one local Python `AF_UNIX` peer as the echo server and another for the pinned connect's liveness.

**Boundary:** the public invocation `nix develop -c bash tests/uds-pinned-contract.sh UP3`. The temporary driver
runs its main program on worker `0`'s pinned lane of an executor with two bound carrier loops: an owner-lane item
performs the pinned path connect, the driver calls `Conn.servePinned` on that born-pinned handle, connects an
unpinned connection through `Unix.connector.connect` and echoes through `Pipe.connectedStream`, and a fresh
`Unix.listener`-accepted connection is served with `Conn.servePinned` on worker `1`'s carrier through an
immediately-returning body.

**Given:** two Python `AF_UNIX` peers listening at fresh paths inside the fixture's temporary directory (one echo
server and one liveness socket for the pinned connect, plus a connector client for the accepted-connection control);
a fresh path for the accepted-connection listener; one executor with two workers and two bound carrier loops; a
fixed request the driver sends through the unpinned connection.

**When:** the caller invokes the scenario once; the driver performs the born-pinned connect on worker `0`'s lane,
calls `Conn.servePinned` on it, drives one request/reply echo over a fresh unpinned connection, and serves a fresh
unpinned accepted connection on worker `1`'s carrier with the same `Conn.servePinned` call.

**Then:** `pinnedConnect` reports `ok`; `servePinnedBornPinned` reports `refused` and `refusalText` binds the
already-pinned phrase `constructed on a pinned owner route` (the full voice
`Conn.servePinned: the connection was constructed on a pinned owner route (a group listener or a pinned connect),
so this wrapper does not install its owner route`); `unpinnedEcho` reports `ok`, with `replyHex` nonempty,
`replyLen` derived from `replyHex`, and `replyHex` equal byte-for-byte to the echo peer's `sentHex` field (the
peer's received hex equals its sent hex); and `servePinnedUnpinned` reports `ok` for the fresh unpinned accepted
connection served directly from its accepting carrier. A record carrying a `failure` field, a born-pinned serve
that succeeds or whose refusal text is a different guard's voice, an unpinned echo that does not bind the peer's
sent bytes, or a failed unpinned serve fails.

**Why:** the already-pinned guard is what keeps a connection created on a pinned owner route from having a second
owner route installed over it, and the refusal must be specific to the born-pinned marker rather than a generic
refusal of `Conn.servePinned`. The unpinned echo exchange and the same-call serve of an unpinned accepted
connection are the affirmative controls in the same run showing both the unpinned route and the `Conn.servePinned`
entry still work for connections that were not born pinned.

**Limits:** the scenario asserts the born-pinned refusal text delivered by `Conn.servePinned`, the full unpinned
echo exchange over `Pipe.connectedStream`, and the immediate-return serve of one fresh accepted unpinned
connection. It does not exercise connection movement between loops, a second serve, or the service's
close-on-exit behavior beyond the no-op body returning. The pinned connect's liveness peer asserts no bytes.

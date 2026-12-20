# Connected-stream contract

The subject is `LeanIn.Net.ConnectedStream ε α`, the error-parameterized connected-stream record over a carrier
`α`. Its operations are a bounded `read` returning `Option ByteArray`, a `write` returning the count it accepted,
`flush`, `close`, and the optional cancelable `recv?` field (default `none`); the carrier's own error type `ε` is preserved rather than collapsed to one fixed channel.
`LeanIn.Net.Tcp.connectedStream` and `LeanIn.Net.Tcp.PinnedClient.connectedStream` adapt the two native TCP handles on the typed `LeanIn.Net.Error` channel, and the
test-only `streamContract` executable is the downstream consumer these scenarios drive. The
`fake`, `tcp`, `pinned`, and `stub` modes each print one structured stdout `streamContract|...|field=value`
record; `fake-close-refused` prints a close record on stdout and a separate refusal error record on stderr.
`pipe` and `tcp-recv` print one record per case; `tests/stream-contract.sh` parses the named fields and owns
the assertions.

On a fresh checkout, build the test executable before running any scenario:
`nix develop -c lake build streamContract`.

Run one scenario with `nix develop -c bash tests/stream-contract.sh CS1` (likewise `CS2`, `CS3`, `CS4`, `CS5`,
`CS6`, `CS7`, `CS8`, `CS9`, `CS10`, `CS11`), from the repository root. The script's exit status classifies the
run exactly:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: a missing, repeated, malformed or empty `streamContract` record or required field on stdout or stderr is an observable subject outcome, not a setup failure |
| `2` | setup failed: the build executable is missing, a loopback peer, its port or its output file is unavailable, a peer record is structurally malformed, or GNU `timeout` could not run the subject (its own statuses `125`-`127`) |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`124` and `137` are neither a `Then` failure nor a setup failure: the subject produced no record to assert
against, and the fixture reports the expiry on stderr as `stream-contract: WATCHDOG EXPIRED` (SIGKILL as
`stream-contract: TERMINATED`) rather than folding it into a contract outcome. The invocation is bounded by
`LEANIN_WATCHDOG` seconds (default `60`). Statuses `125`-`127` belong to GNU `timeout` itself, so they are
setup failures; a peer that does not finish within the fixture's bounded wait is a setup failure as well.

## The fixture

CS1-CS3 drive the deterministic in-process fake: two scripted byte chunks, a four-byte read cap, and a four-byte
write cap, with close refusing subsequent operations. CS4, CS5, CS6 and CS11 start temporary Python peers on an
IPv4 loopback address and read back the peer's own structured record and completion marker from the fixture's
trap-cleaned temporary directory. A peer field that records bytes received from the client (`sync`, `payload`,
`request`) may be present but empty when the client sent nothing; that empty capture reaches the scenario's
comparison and fails there rather than being read as a fixture failure. CS7-CS9 drive the `pipe` mode over real
adopted socketpair ends with the harness clock as the only timing source; CS10 drives the `stub` projection
over the fixture's fake dictionary whose fields are at their defaults. No scenario reaches an external network.
CS11's deadline leg arms a 100 ms deadline on the live clock (`Runtime.Clock.live`) and asserts the typed error name, never elapsed time.

Native TCP writes are all-or-error and report the whole submitted length. The three short writes in CS4 are
forced only by the test-only consumer-side wrapper that caps each write call at four bytes, not by the native
handle. Both native adapters' `flush` succeeds as a no-op because a connected TCP handle buffers no writes.

## CS1 — a scripted fake returns a partial read and the consumer preserves the complete byte sequence

**Actor:** a downstream Lean application caller using the test-only `streamContract` executable.

**Boundary:** the supported shell contract command, which launches the executable's `fake` mode; the scenario
does not call internal record functions.

**Given:** the fake is initialized with ordered chunks `abcdefgh` and `ijkl`, a four-byte read cap, and a
consumer request of 64 bytes while the caller asks for 12 bytes total.

**When:** the caller runs `nix develop -c bash tests/stream-contract.sh CS1`.

**Then:** the single `streamContract|fake|...` record has `read=abcdefghijkl`, `reads=3`, and `partial=yes`. The
fixture parses those named fields and requires those exact values, so three returned chunks each fall below the
64-byte request and concatenate to the scripted 12 bytes.

## CS2 — fake short writes are retried, flush succeeds, close succeeds, then a read is refused

**Actor:** a downstream Lean application caller using the test-only `streamContract` executable.

**Boundary:** the supported shell contract command in `fake` mode.

**Given:** the fake accepts at most four bytes per write; the consumer submits `hello world`, then flushes and
closes before trying another read.

**When:** the caller runs `nix develop -c bash tests/stream-contract.sh CS2`.

**Then:** the one parsed fake record has `write=hello world`, `writes=3`, `shortWrite=yes`, `flush=1`, `close=ok`,
and `refused=yes`. `write` is the fake's bytes actually accepted, so the final accepted bytes equal the requested
message. The read after close is an error: the record's `detail` is nonempty and is neither `eof` nor `data`.

## CS3 — a close refusal is reported on both output channels, not converted to success

**Actor:** a downstream Lean application caller inspecting the result of the fake stream's close.

**Boundary:** the `fake-close-refused` mode through
`nix develop -c bash tests/stream-contract.sh CS3`; stdout and stderr are captured separately by the shell
fixture.

**Given:** the fake is configured so its close returns the fixed `IO.Error` refusal
`streamContract fake: close refused`.

**When:** the caller invokes the shell contract command.

**Then:** the mode exits successfully as an observation driver, stdout contains exactly one
`streamContract|fake-close-refused|close=refused|detail=...` record, and stderr contains
`streamContract|fake-close-refused|error=...`. The fixture binds `detail` and `error` from their respective
records and requires them to be the same nonempty refusal text `streamContract fake: close refused`; it rejects
`close=ok`, a missing record, and a driver error.

## CS4 — the real TCP consumer observes short reads, consumer-capped short writes, no-op flush, and refusal after close

**Actor:** a downstream application caller using a connected TCP stream.

**Boundary:** the test executable through `nix develop -c bash tests/stream-contract.sh CS4`, against the
fixture's temporary IPv4 loopback peer.

**Given:** the peer sends `abcdefgh`, waits for the exact line `sync\n`, sends `ijkl`, then reads the payload;
the client requests 64 bytes for each read and writes `hello world` through the test-only consumer wrapper that
caps each call at four bytes.

**When:** the caller runs the `tcp <port>` mode.

**Then:** the one client record has `read=abcdefghijkl`, `partial=yes`, `write=hello world`, `writes=3`,
`shortWrite=yes`, `flush=ok`, `close=ok`, `refused=yes`, and a nonempty `detail` that is neither `eof` nor
`data`. `refused` and `detail` are bound from that same client record: `refused=yes` is emitted only when the
post-close read was captured as an error, with `detail` carrying that error's text; an end-of-stream or
returned-data outcome emits `refused=no` with `detail=eof` or `detail=data`. The contract therefore rejects a
success-shaped result even if the driver prints a refusal token. The peer records its sent bytes and its
received sync and payload as named fields. The contract binds the client's `read` to the peer's concatenated
`sent` value and the client's `write` to the peer's actual received `payload`, requiring respectively
`abcdefghijkl` and `hello world`; it also requires the peer's `sync` field to be the escaped line `sync\n` and
at least two client read calls.

**Limits:** native TCP writes are all-or-error and report the full submitted length; the three short writes are
forced only by the consumer-side four-byte capping wrapper. The adapter's `flush` succeeds as a no-op because
native TCP has no buffering; the scenario asserts its successful public outcome, not buffered output.

At the interface, a `write` or `flush` error is terminal for the stream: the accepted count of the failed call
is unspecified (the TCP adapter accepts zero and reports all-or-error), and the caller must abandon the stream
rather than retry or flush it. A short write is not an error.

## CS5 — the pinned client exchanges bytes on its owner, flushes, closes, and refuses a later read

**Actor:** a downstream application caller running on the pinned client's owning carrier loop.

**Boundary:** the test executable through `nix develop -c bash tests/stream-contract.sh CS5`, using the public
pinned-client connection and the local echo peer.

**Given:** the peer accepts the loopback connection, receives `ping`, and replies with the four bytes `pong`;
the test-only consumer caps each underlying read to one byte, so every read is a valid short read.

**When:** the caller runs the `pinned <port>` mode, which requests four response bytes, accumulates successive
reads until all four arrive, flushes, closes, and then reads again on the same handle and owner loop.

**Then:** the parsed client record has exactly `write=4`, `flush=ok`, `read=pong`, `reads=4`, `partial=yes`,
`close=ok`, `refused=closed`. The `reads` and `partial` fields establish four one-byte results for the
four-byte request. The peer record's `request` is the bytes received from the client and is `ping`, and the
client's `read` field equals that peer record's `response`, which is `pong`.

## CS6 — the re-typed TCP stream dictionary reports the typed carrier failure after close

**Actor:** a downstream application caller using the connected TCP stream through the public
`Tcp.connectedStream` dictionary.

**Boundary:** the test executable through `nix develop -c bash tests/stream-contract.sh CS6`, against the
fixture's temporary IPv4 loopback peer.

**Given:** the peer sends `abcdefgh`, waits for the exact line `sync\n`, sends `ijkl`, then reads the payload;
the client requests 64 bytes for each read, writes `sync\n` directly and `hello world` through the test-only
consumer wrapper that caps each call at four bytes, flushes, closes, and reads once more.

**When:** the caller runs the `tcp <port>` mode.

**Then:** the one client record has `read=abcdefghijkl`, `partial=yes`, `write=hello world`, `writes=3`,
`shortWrite=yes`, `flush=ok`, `close=ok`, `refused=yes`, and `detail=closed`. The contract binds the client's
`read` to the peer's concatenated `sent` value and the client's `write` to the peer's actual received `payload`,
requiring respectively `abcdefghijkl` and `hello world`; the peer's `sync` field is the escaped line `sync\n`
and at least two client read calls are required. The post-close read is an error on the dictionary's
`LeanIn.Net.Error` channel, and `detail` is the typed constructor name `closed`, not an `IO.Error` message
string; the contract rejects `refused=no`, `detail=eof`, `detail=data`, and any other detail text.

## CS7 — the pipe dictionary's cancelable read returns the peer's scripted data

**Actor:** a downstream Lean application caller using the test-only `streamContract` executable.

**Boundary:** the supported shell contract command, which launches the executable's `pipe` mode; the primary
path crosses the public `Pipe.connectedStream` record's optional `recv?` field over a real adopted
`Runtime.Conn` end, not a direct call of the underlying definition.

**Given:** the peer end of a fresh pipe pair writes `hello`; the caller supplies a never-resolved stop and no
deadline to the dictionary's field.

**When:** the caller runs `nix develop -c bash tests/stream-contract.sh CS7`.

**Then:** the single `streamContract|pipe|case=data|...` record has the declared `case`/`outcome`/`bytes`
shape, with `case=data`, `outcome=data`, and `bytes` bound to the peer's scripted send `hello`. The fixture
requires the exact record shape and rejects a missing or repeated data record, a wrong outcome, any bytes
other than the scripted send, and any extra or missing field.

## CS8 — the pipe dictionary's cancelable read reports the exact deadline expiry without consuming bytes

**Actor:** a downstream Lean application caller using the test-only `streamContract` executable.

**Boundary:** the supported shell contract command in `pipe` mode, crossing `Pipe.connectedStream`'s `recv?`
over a real adopted `Runtime.Conn` end with the harness clock armed before the peer sends.

**Given:** the peer end is silent; the caller supplies a never-resolved stop and the harness clock's armed
deadline. After the expiry the peer writes `kept`, which a plain read through the same dictionary retrieves.

**When:** the caller runs `nix develop -c bash tests/stream-contract.sh CS8`.

**Then:** the single parsed `streamContract|pipe|case=deadline|...` record has exactly the
`case`/`outcome`/`detail`/`after` shape with `case=deadline`, `outcome=error`,
`detail=Runtime.Conn: the receive deadline expired` (the exact D4 message), and `after=kept`, where `after` is
the bytes the plain read retrieved after the expiry. The fixture's deadline-message detector requires that
exact value and rejects a prefix or suffix near miss; its same-run affirmative control matches the exact
message.

## CS9 — the pipe dictionary's stop winner leaves the later peer bytes unconsumed

**Actor:** a downstream Lean application caller using the test-only `streamContract` executable.

**Boundary:** the supported shell contract command in `pipe` mode, crossing `Pipe.connectedStream`'s `recv?`
over a real adopted `Runtime.Conn` end with both stop and deadline supplied.

**Given:** the peer end is silent until the stop has won; the caller supplies an already-resolved stop and an
armed 1000 ms deadline on the harness clock. After the stop report, the harness clock advances past the armed
deadline, withdrawing the parked read while no data is in flight, and the peer then writes `kept`.

**When:** the caller runs `nix develop -c bash tests/stream-contract.sh CS9`.

**Then:** the single parsed `streamContract|pipe|case=stop|...` record has exactly the
`case`/`outcome`/`advance`/`after` shape with `case=stop`, `outcome=stop`, `advance=yes`, and `after=kept`.
`advance=yes` binds that the withdraw step ran after the stop win, and `after` is the post-settle delivery
leg's bytes bound to the peer's scripted value `kept`, binding that the stop and withdraw consumed nothing.
The fixture rejects a missing or repeated stop record, `advance=no`, a wrong outcome, and any other `after`
value.

**Carrier guarantee.** A stop or deadline winner of the `recv?` field consumes nothing only where the carrier's read path is slot-backed: the TCP client and pinned-client dictionaries hold that guarantee (CS11's stop case, PS3), while the pipe carrier holds it for a deadline winner — the raw primitive withdraws the parked read — and not for a stop winner: a pipe-carrier stop winner drops the abandoned read's in-flight bytes, as `Runtime.Conn.recv?`'s docstring records, so CS9 binds only the outer-`none` stop outcome there.

## CS10 — the default field is none on the fixture's stub dictionary

**Actor:** a downstream Lean application caller inspecting the public `ConnectedStream` record of the fixture's
stub dictionary.

**Boundary:** the supported shell contract command in `stub` mode, through
`nix develop -c bash tests/stream-contract.sh CS10`; the dictionary's fields are at their defaults, so no
production carrier is left unwired for the example.

**Given:** the fixture's stub dictionary is the scripted fake with no `recv?` field supplied.

**When:** the caller runs the `stub` mode.

**Then:** the one `streamContract|stub|recv?=none` record has the declared `recv?` field with the exact value
`none`. The fixture's absence detector requires that exact record shape and value; its same-run affirmative
control on a well-formed `recv?=some` record reports presence rather than absence, and near misses (a
duplicate, extra, empty or wrong-case field, or a wrong record prefix) are rejected. The equivalent exposure
in the executable surface is the `tcpClient` modes that refuse when a transport does not advertise
`recvSized?` (`LeanIn/Exe/TcpClient.lean:417`, `:511`).

## CS11 — the re-typed TCP stream dictionary's cancelable read returns data, reports the typed deadline, and leaves stop-won bytes for a later read

**Actor:** a downstream application caller using the public `Tcp.connectedStream` dictionary through the
test-only `streamContract` executable's `tcp-recv` mode.

**Boundary:** the test executable through `nix develop -c bash tests/stream-contract.sh CS11`, against the
fixture's temporary IPv4 loopback peer, driving the dictionary's `recv?` field over three fresh connections.

**Given:** the peer sends `abcdefgh` on the first connection, stays silent on the second until the client
closes, and on the third waits for the client's trigger line `stop-resolved\n` before sending
`after-payload`.

**When:** the caller runs `tcp-recv <port>`: the data leg reads through the dictionary's field, the deadline
leg arms a deadline on the silent peer, and the stop leg resolves its stop before sending the trigger line and
then performs a plain read through the same dictionary.

**Then:** the three records have their exact declared shapes: `case=data|outcome=data|bytes=…` with `bytes`
bound to the peer's scripted `sent` value `abcdefgh`; `case=deadline|outcome=error|detail=deadline` with
`detail` bound to the typed `Net.Error` constructor name `deadline`; and `case=stop|outcome=stop|after=…` with
outer `none` on the stop and `after` bound to the peer's post-trigger bytes `after-payload`, establishing that
the stop winner consumed nothing. The fixture requires each case record exactly once and rejects any other
field value or shape.

## Close scope

The close covered here is the unbuffered close result. A refused close is reported on both output channels
rather than hidden as success (CS3); a successful close is followed by refusal of a further operation (CS2, CS4,
CS5). No buffered-plaintext flush at close is covered by this contract, because these connected handles buffer
no writes; the buffered writer's close-time drain/flush is covered in `tests/buf-writer.md` (its close-order and
close-failure modes). Directional write-side half-close is a separate contract in
[`tests/connected-stream-finish-contract.md`](connected-stream-finish-contract.md) (`CF1`–`CF13`); this page's
close scope and `tests/stream-contract.sh` are unchanged.

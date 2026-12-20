# Connected-stream finish contract

This page specifies the behavior contract for directional write-side finish (half-close) across the connected
stream seam, `BufferedWriter`, the pinned stream seam, and the Pipe/Unix/Process/self-stdio carriers. The fixture is
`tests/connected-stream-finish-contract.sh` (assertions and local staging) with the standalone Lean caller
`tests/connected-stream-finish-contract.lean`.

Each scenario names one downstream Lean application caller acting through public LeanIn APIs. The fixture binds
every asserted field and relation to a named source: caller bytes to the peer's own byte report, finish detail to
the carrier's typed error, counts to their own snapshots, and error texts to the public stable messages. No
assertion reads a live clock, sleeps for an outcome, or reaches an external network service.

## Running a scenario

Run one scenario from the repository root through the project's dev shell:

```
nix develop -c bash tests/connected-stream-finish-contract.sh CF1
...
nix develop -c bash tests/connected-stream-finish-contract.sh CF12
nix develop -c bash tests/connected-stream-finish-contract.sh CF13
```

The fixture's setup is local and temporary:

1. `lake build controls LeanIn.Net.BufWriter:o LeanIn.Net.SelfStdio:o LeanIn.Net.Unix:o` under a bounded build
   watchdog. `controls` provides the link response file and the library objects; the three `:o` facets provide the
   objects the response omits for modules imported only by this caller (no tracked executable or Lake target is
   added).
2. Copy `.lake/build/bin/controls.rsp` minus the `LeanIn/Exe/Controls.c.o.export` root object, appending any of
   those three module objects the response lacks.
3. Compile `tests/connected-stream-finish-contract.lean` with
   `lake env lean --stdin -c <tmp>/caller.c` and link with
   `lake env leanc -o <tmp>/caller <tmp>/caller.c @<tmp>/link.rsp`.
4. Stage local peers (Python IPv4 loopback or AF_UNIX peers, shell pipes and files) under `mktemp -d`; cleanup
   removes the temporary directory and any live peer.

The linked executable dispatches `CF1`…`CF13` plus the modes `CF10 <self>`, `CF10-child`,
`CF11-pipe <result-file>`, `CF11-file <result-file>` and `CF13 <port>`.

## Exit statuses

The fixture classifies a run exactly:

| Status | Meaning |
| --- | --- |
| `0` | Every named field and relation holds. |
| `1` | The scenario's own Then failed on a shape-valid record or peer relation: a missing, repeated, malformed, empty, reordered or wrong-valued field, or a wrong byte relation, or a subject process that ran and exited nonzero. |
| `2` | Setup only: build, compile, link, missing `python3` for peer scenarios, peer/listener/port/socket-path staging failure, absent/repeated or structurally malformed peer output, subject setup exit 2, unknown selector, or a staging watchdog expiry. |
| `124` | The subject outlived its bounded invocation (watchdog expiry; neither Then nor setup). |
| `137` | The subject was terminated by SIGKILL (neither Then nor setup). |

Watchdogs bound a hang only; an expiry is never an assertion outcome. A peer process's own nonzero exit or
watchdog expiry is a staging failure (status 2); the subject's watchdog expiry is status 124.

## Record grammar and parser

A caller, handler or self-stdio result record is exactly one line beginning
`record:streamfinish|case=CF<n>|` followed by the exact ordered fields listed for that scenario and ending
`|done=1`. Field values are nonempty and contain no `|` or newline. Bytes are lower-case even-length hexadecimal
in `*Hex` fields paired with decimal `*Len` fields equal to the byte count; counts are decimal.

A peer record is exactly one line `SFPEER|case=CF<n>|` followed by the scenario's exact ordered peer fields ending
`|done=1`, parsed with the same single-occurrence, order and hex/length checks. A missing, repeated or structurally
malformed peer record is setup (status 2); a shape-valid peer record whose value disagrees with the caller is a
Then failure (status 1).

The shell parser provides `tokens`, `field`/`bound_field` (single nonempty occurrence), `record_is`/`fields_of`
(exact ordered unique key set), `require_decimal`, `require_hex` (lower-case `^[0-9a-f]*$`, even length, byte
count equal to the decimal length), `case_record`/`peer_record`, and vocabulary checks:
`finish_kind` (`ok|unsupported|stream|noProgress|closed|busy`), `writer_kind`
(`ok|stream|noProgress|closed|busy`), `io_kind` (`userError|other`), `net_word`
(`connect|dns|deadline|cancelled|busy|closed|io`), and `close_outcome` (exactly `ok`, `error`, or
`error:<word>` with `<word>` in `userError|other|connect|dns|deadline|cancelled|busy|closed|io`). Same-invocation
self-controls verify the parser accepts the canonical shape and rejects a missing, duplicated, empty, extra or
reordered field, wrong-length/uppercase/odd/non-hex hex, and unknown vocabulary tokens; a false self-control is a
setup error and synthetic control records are never subject records.

## Shared scenario setup

Common actor: a downstream Lean application caller using only public LeanIn APIs, invoked through the temporary
linked caller's mode `CF<n>` (or the handler/client/child mode named in the scenario). In-process fakes are
deterministic `ConnectedStream`/`PinnedStream` dictionaries over `IO.Ref` state with scripted read chunks, write
plans, flush/finish/close failure toggles, ordered event lists, and explicit resolved `Task.Join` gates for parked
overlap. Local Python loopback or AF_UNIX peers stage the TCP, pinned-TCP, group-route and Unix legs; the fixture
executable itself is the Process child; shell pipes and file redirection stage self-stdio. No external network,
model, or live clock is reached.

---

### CF1 — BufferedWriter.finish drains, flushes and half-closes the write side; read side remains usable; close is full release

- **Actor:** downstream caller using public `BufferedWriter`, `BufReader` and `ConnectedStream` over a deterministic
  fake.
- **Boundary:** `BufferedWriter.new/write/finish/close`, `BufReader.create/read`; one
  `record:streamfinish|case=CF1|...` line.
- **Given:** a threshold-64 writer over a fake with scripted read chunk `"read-back"`, event log
  (`write`, `flush`, `finish`, `close`), carrier accepted-byte sink; a `BufReader` over the same stream/carrier; a
  second empty-buffer fake.
- **When:** write `"finish-me"` (buffered below threshold); call `BufferedWriter.finish`; snapshot pre-close state;
  read 9 bytes through `BufReader`; repeat `finish`; try `write`/`flush` on the writer; call `close` and repeat
  `close`; call `finish` after close; in the second run call `finish` twice on an empty buffer.
- **Then:** record fields in order `payloadHex, payloadLen, preCloseEvents, preCloseWrittenHex, preCloseWrittenLen,
  preCloseFinishCalls, preCloseCloseCalls, readAfterHex, readAfterLen, finish1, finish2, writeAfter, flushAfter,
  close1, close2, postCloseEvents, postCloseCloseCalls, postCloseFinishCalls, finishAfterClose, emptyFinish1,
  emptyFinish2, emptyEvents, emptyFinishCalls, emptyCloseCalls, done`. Relations:
  `payloadHex=66696e6973682d6d65`, `payloadLen=9`; `preCloseWrittenHex == payloadHex`,
  `preCloseWrittenLen == payloadLen`; `preCloseEvents=write,flush,finish`; `preCloseFinishCalls=1`,
  `preCloseCloseCalls=0`; `readAfterHex=726561642d6261636b`, `readAfterLen=9`; `finish1=ok`, `finish2=ok`;
  `writeAfter=closed`, `flushAfter=closed`; `close1=ok`, `close2=ok`; `postCloseEvents=write,flush,finish,close`,
  `postCloseCloseCalls=1`, `postCloseFinishCalls=1`; `finishAfterClose=closed`; `emptyFinish1=ok`, `emptyFinish2=ok`;
  `emptyEvents=flush,finish`, `emptyFinishCalls=1`, `emptyCloseCalls=0`.
- **Affirmative control:** the pre-finish write and post-finish read succeed, close occurs once with no extra
  drain/finish, and the empty-buffer run proves flush precedes finish even with no write.
- **Limits:** the fake models carrier semantics only; real carrier half-close/read behavior is CF5–CF13. No live
  clock.

### CF2 — Unsupported capability is typed before touching buffer/carrier; closed writer refuses finish

- **Actor:** downstream caller using public `ConnectedStream.finish` and `BufferedWriter.finish` over
  unsupported/receive-only/closed fakes.
- **Boundary:** seam helper and writer finish over dictionaries with `finish? = none`, a receive-only dictionary,
  and a closed writer over a supported fake.
- **Given:** writer with `finish? = none`, threshold 64, buffered `"keep-buffered"` (13 bytes); a receive-only
  dictionary (read returns data, write refuses with userError, no `finish?`); a supported fake writer closed through
  public `close`; a fresh supported writer.
- **When:** call `BufferedWriter.finish` on the unsupported writer; inspect events; call `flush` to submit the
  preserved bytes; call `ConnectedStream.finish` on stub and receive-only dictionaries; call `finish` after `close`;
  call `finish` on a fresh supported writer.
- **Then:** fields in order `unsupportedFinish, eventsAfterUnsupported, bufferedLenAfter, flushAfterKind,
  flushedHex, flushedLen, streamNoneFinish, receiveOnlyFinish, closedFinish, closedFinishCarrierCalls,
  supportedFinish, supportedFinishCarrierCalls, done`. Require `unsupportedFinish=unsupported`,
  `eventsAfterUnsupported=none`, `bufferedLenAfter=13` (the preserved buffered bytes measured by the carrier sink
  after flush, since the writer keeps its buffer private), `flushAfterKind=ok`,
  `flushedHex=6b6565702d6275666665726564`, `flushedLen=13`; `streamNoneFinish=unsupported`,
  `receiveOnlyFinish=unsupported`; `closedFinish=closed`, `closedFinishCarrierCalls=0`;
  `supportedFinish=ok`, `supportedFinishCarrierCalls=1`.
- **Affirmative control:** the supported-fake run records one carrier finish call and `ok`; the post-unsupported
  flush proves the buffered bytes were not lost.
- **Limits:** `PinnedStream` unsupported/stream/ok typed results are exercised inside a real pinned handler in CF8,
  because a `Pinned` value has no public standalone runner without a connection route.

### CF3 — BufferedWriter finish status taxonomy: busy, noProgress, flush/finish failure stored terminal, close precedence, stored failure

- **Actor:** downstream caller using public `BufferedWriter` over scripted fakes with public `Task.Join` gates.
- **Boundary:** `BufferedWriter.write/finish/close/flush`; a spawned parked write uses public
  `Task.Async.spawn`/`Task.Join` gates.
- **Given:** (a) fake whose first write parks after `entered` resolves and waits on `release`; (b) fake write plan
  `[accept 0]` later changed to accept-all; (c) fake `flushFail = some "flush-refused"`; (d) fake
  `finishFail = some "finish-refused"`; (e) fake whose first carrier write fails `"write-broke"` at threshold 0.
- **When:** (a) spawn a write, wait for `entered`, call finish, release, await write, finish again; (b) buffer
  `"hold"` at threshold 64, finish, inspect, allow writes, finish again; (c) buffer `"data"`, finish, then
  write/flush/finish/close/close/finish-after-close; (d) buffer `"fin"`, finish then close; (e) perform failing
  write, snapshot carrier calls, finish.
- **Then:** fields in order `busyFinish, busyAfterRelease, busyWrittenHex, busyWrittenLen, noProgressFinish,
  noProgressBufferedLen, noProgressRetry, noProgressWrittenHex, noProgressWrittenLen, noProgressFinishCalls,
  flushFailFinish, flushFailDetail, flushFailWriteAfter, flushFailFlushAfter, flushFailFinishAgain,
  flushFailClose1, flushFailClose2, flushFailFinishAfterClose, flushFailCloseCalls, finishFailResult,
  finishFailDetail, finishFailClose, finishFailCloseCalls, storedFailFinish, storedFailDetail,
  storedFailCarrierCallsDelta, done`. Require `busyFinish=busy`, `busyAfterRelease=ok`,
  `busyWrittenHex=62757379`, `busyWrittenLen=4`; `noProgressFinish=noProgress`, `noProgressBufferedLen=4` (the
  retried preserved bytes measured by the carrier sink), `noProgressRetry=ok`, `noProgressWrittenHex=686f6c64`,
  `noProgressWrittenLen=4`, `noProgressFinishCalls=1`; `flushFailFinish=stream`, `flushFailDetail=flush-refused`,
  `flushFailWriteAfter=stream`, `flushFailFlushAfter=stream`, `flushFailFinishAgain=stream`,
  `flushFailClose1=stream`, `flushFailClose2=ok`, `flushFailFinishAfterClose=closed`, `flushFailCloseCalls=1`;
  `finishFailResult=stream`, `finishFailDetail=finish-refused`, `finishFailClose=stream`,
  `finishFailCloseCalls=1`; `storedFailFinish=stream`, `storedFailDetail=write-broke`,
  `storedFailCarrierCallsDelta=0`.
- **Affirmative control:** the busy leg's second finish succeeds after release and records the written bytes; the
  noProgress retry records the full payload and one carrier finish call; each failure leg records the carrier
  detail verbatim.
- **Limits:** zero-progress detection is on the carrier write step; no timing or race; gates are explicit public
  `Task.Join` resolutions.

### CF4 — QUIC-facing directional fakes: optional finish, idempotence, independent read side, typed engine errors, receive-only unsupported

- **Actor:** downstream caller composing directional `ConnectedStream` dictionaries over a scripted engine fake with
  typed test error `QuicTestError` (`reset | stopSending | closed | idleTimeout`).
- **Boundary:** `ConnectedStream.finish?`/`ConnectedStream.finish` over fake directional views; no QUIC dependency
  or API is added.
- **Given:** a send-capable directional fake whose `finish?` is idempotent (counts engine FIN once) with a separately
  readable receive direction returning `"reply"`; four termination fakes whose `finish?` raises each typed
  `QuicTestError`; a receive-only fake with `finish? = none`.
- **When:** write `"request"` then finish on send view; finish again; read receive data after finish; finish each
  termination view; finish receive-only view.
- **Then:** fields in order `sendFinish1, sendFinish2, engineFinCalls, sentHex, sentLen, recvAfterHex, recvAfterLen,
  resetFinish, resetDetail, stopFinish, stopDetail, closedFinish, closedDetail, idleFinish, idleDetail,
  recvOnlyFinish, done`. Require `sendFinish1=ok`, `sendFinish2=ok`, `engineFinCalls=1`;
  `sentHex=72657175657374`, `sentLen=7`; `recvAfterHex=7265706c79`, `recvAfterLen=5`; `resetFinish=stream`/
  `resetDetail=reset`, `stopFinish=stream`/`stopDetail=stopSending`, `closedFinish=stream`/`closedDetail=closed`,
  `idleFinish=stream`/`idleDetail=idleTimeout`; `recvOnlyFinish=unsupported`.
- **Affirmative control:** send finish succeeds and the read side still returns the reply; engine FIN count is one
  across two finish calls.
- **Limits:** engine, STOP_SENDING and idle-timeout semantics are modeled by a test fake only; LeanIn has no QUIC
  implementation and adds no reset/stopSending API (confirmed by base declaration search and docs). Pinned
  counterpart typed cases are in CF8.

### CF5 — TCP ConnectedStream finish: payload+FIN, peer reply readable after finish, write refusal, finish-after-close typed, full close

- **Actor:** downstream caller using `Tcp.connectAddr`/`Tcp.connectedStream`/`BufferedWriter`/`BufReader` against a
  local loopback Python peer.
- **Boundary:** public TCP client stream APIs; caller record plus peer file record
  `SFPEER|case=CF5|receivedHex=...|receivedLen=...|eof=...|replyHex=...|replyLen=...|done=1`.
- **Given:** Python loopback listener on `127.0.0.1` ephemeral port; one connection reads until EOF, records
  bytes/eof, sends `"pong"` after EOF, closes; a fresh `Tcp.Client`; a `BufReader` over the client.
- **When:** write `"ping-data"` through `BufferedWriter` (threshold 64); `BufferedWriter.finish`; repeat finish;
  read 4 bytes after finish via `BufReader`; read 1 byte through `ConnectedStream.read`, awaiting the peer's EOF
  `none`; writer `write`/`flush` after finish; direct `ConnectedStream.write` after finish; `BufferedWriter.close`;
  direct `ConnectedStream.read` after close; `BufferedWriter.finish` after close; direct
  `ConnectedStream.finish` after close. The peer closes its end after sending `"pong"`.
- **Then:** caller fields in order `writtenHex, writtenLen, finish1, finish2, readAfterHex, readAfterLen,
  readAfterEof, writeAfterWriter, flushAfterWriter, writeAfterDirect, close, readAfterClose,
  writerFinishAfterClose, streamFinishAfterClose, streamFinishAfterCloseDetail, done`. Require
  `writtenHex == peer.receivedHex`, `writtenLen == peer.receivedLen`, 9 bytes `"ping-data"`; peer `eof=1`;
  `readAfterHex == peer.replyHex`, 4 bytes `"pong"`; `readAfterEof=eof` (`none` mapped to `eof`, data to `data`,
  error to `error`); `finish1=ok`, `finish2=ok`; `writeAfterWriter=closed`, `flushAfterWriter=closed`;
  `writeAfterDirect=io`; `close=ok`; `readAfterClose=closed`; `writerFinishAfterClose=closed`;
  `streamFinishAfterClose=stream`, `streamFinishAfterCloseDetail=closed`.
- **Affirmative control:** peer sees payload then EOF while still sending `"pong"`, caller reads it and the EOF
  after finish, and close succeeds; the peer's write side remains able to deliver the reply after EOF.
- **Limits:** native `uv_shutdown` completion is local/owner-side, not peer ACK; no elapsed-time assertion. The
  explicit EOF read before close also completes the shim's read side deterministically: with a keep-armed read,
  submitting close after shutdown before the peer's EOF is processed can leave the close acknowledgement
  outstanding in the unchanged `c/netuv.c` `SUB_CLOSE` drain path.

### CF6 — TCP finish statuses on lifecycle boundaries: fresh ok/repeat, after close typed `.closed`, on claimed client typed `.busy`

- **Actor:** downstream caller using `Tcp.connectAddr`, `Tcp.connectedStream`, `Tcp.claim`, `Tcp.close` against a
  loopback Python peer accepting three connections.
- **Boundary:** public TCP APIs; caller record plus `SFPEER|case=CF6|accepted=...|eofs=...|done=1`.
- **Given:** Python loopback listener accepting three connections in order, reading each to EOF and counting EOFs;
  three fresh `Tcp.Client` connections.
- **When:** (1) fresh: `ConnectedStream.finish` twice, then `ConnectedStream.close`; (2) after-close:
  `ConnectedStream.close`, then `ConnectedStream.finish`; (3) claimed: `Tcp.claim` succeeds returning
  `Runtime.Conn`, then `ConnectedStream.finish` on the original client, then `Tcp.close` the client.
- **Then:** caller fields in order `claimed, freshFinish, freshFinish2, freshClose, afterCloseClose,
  afterCloseFinish, afterCloseDetail, claimedFinish, claimedDetail, claimedClose, done`; close results map
  `.ok () → ok`, any error → `error:<netWord>`. Require `claimed=ok`; `freshFinish=ok`, `freshFinish2=ok`,
  `freshClose=ok`; `afterCloseClose=ok`, `afterCloseFinish=stream`, `afterCloseDetail=closed`;
  `claimedFinish=stream`, `claimedDetail=busy`; `claimedClose=ok`; peer `accepted=3`, `eofs=3`.
- **Affirmative control:** fresh connection finish/repeat succeeds; all three sockets close and the peer observes
  three EOFs.
- **Limits / revision:** no real TCP reset timing claim; kernel reset delivery versus local `shutdown(2)` is
  timing-dependent and LeanIn TCP has no STOP_SENDING or connection idle-timeout operation. Deterministic typed
  termination refusals use `FinishError.stream` preservation on fakes (CF3, CF4) plus the closed/claimed lifecycle
  statuses here. A TCP reset/EPIPE the kernel reports becomes `.io` (or `.closed` when the handle/loop is gone)
  through `finishErrorOf`, never success.

### CF7 — Tcp.PinnedClient stream finish: owner gate, off-owner refusal, half-close/read tail, write-after-finish `.io`, close-after-finish

- **Actor:** downstream caller on a `Tcp.PinnedClient` owning carrier loop (`Executor.new 256 1` +
  `Runtime.withCarrierLoop`/`Runtime.runOn`, as in `StreamContract.runPinned`) against a loopback Python peer.
- **Boundary:** public `Tcp.PinnedClient.connect`, `Tcp.PinnedClient.connectedStream`, `ConnectedStream.finish`,
  `BufferedWriter`, `BufReader`; peer file record
  `SFPEER|case=CF7|receivedHex=...|receivedLen=...|eof=...|replyHex=...|replyLen=...|done=1`.
- **Given:** Python loopback peer reading to EOF, recording payload/eof, sending `"pong"` after EOF and closing; a
  fresh pinned client on its owner lane; a public `Task.Ctx.unbound` context built with `Task.Cancel.new` and a
  no-op push for one off-owner finish attempt that captures the immediate refusal.
- **When:** connect; attempt off-owner finish via the unbound context; owner writes `"pin-data"` through
  `BufferedWriter`; owner `BufferedWriter.finish`; repeat finish; read 4 bytes through `BufReader` after finish;
  writer write/flush after finish; direct `ConnectedStream.write` after finish; close via `BufferedWriter.close`
  (the writer owns the carrier; do not close the carrier through another route while the writer owns it); writer
  finish after close; direct `ConnectedStream.finish` after close.
- **Then:** fields in order `offOwnerFinish, offOwnerDetail, offOwnerMessage, writeAfterOffOwner, writtenHex,
  writtenLen, finish1, finish2, readAfterHex, readAfterLen, writeAfterWriter, writeAfterDirect, close,
  writerFinishAfterClose, streamFinishAfterClose, streamFinishAfterCloseDetail, done`. Require `offOwnerFinish=stream`,
  `offOwnerDetail=io`, `offOwnerMessage` equal to the exact public
  `pinnedClientOwnerRefusalMessage "PinnedClient.finish"` =
  `"PinnedClient.finish: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane"`;
  `writeAfterOffOwner=ok`; `writtenHex`/`writtenLen` bind to peer received `"pin-data"` (8 bytes); peer `eof=1`, reply
  `"pong"`; `readAfterHex`/`readAfterLen` bind to peer reply (4 bytes); `finish1=ok`, `finish2=ok`;
  `writeAfterWriter=closed`; `writeAfterDirect=io`; `close=ok` (writer kind); `writerFinishAfterClose=closed`;
  `streamFinishAfterClose=stream`, `streamFinishAfterCloseDetail=closed`.
- **Affirmative control:** owner write succeeds after the off-owner refusal and finish/read/repeat work; peer bytes
  bind.
- **Limits:** off-owner is exercised via a public unbound `Task.Ctx` step, no OS-thread race; owner-lane identity
  remains the `PinnedClient` contract. Closing the carrier directly while a `BufferedWriter` owns it is a caller
  ownership violation (the writer's `finished` bit would keep a repeated writer finish returning `ok`); the contract
  therefore closes through `BufferedWriter.close`, which marks the writer closed and makes the subsequent writer
  finish report `.closed` while the direct stream finish reports `.stream`/`.closed`.

### CF8 — PinnedConn.stream / PinnedStream.finish on an accepted connection: half-close, read tail, write refusal, fake pinned unsupported/stream/ok, close after finish typed

- **Actor:** downstream server engine supplying a `PinnedConn → Pinned Unit` handler to public
  `Runtime.serveGroupCarriers` on a two-worker metered executor, with a local loopback Python client.
- **Boundary:** public `Runtime.serveGroupCarriers`, `Runtime.PinnedConn.stream`, `Runtime.PinnedStream.finish`,
  `PinnedConn.recv/recv?/send/close`; one handler record in the server log and one
  `SFPEER|case=CF8|sentHex=...|sentLen=...|replyHex=...|replyLen=...|eof=...|tailSentHex=...|closedByHandler=...|done=1`
  client record.
- **Given:** Python client connects to the announced port, sends `"req\n"`, reads the handler reply, reads to EOF,
  then sends trailing `"Z"` and waits for connection close; three fake `PinnedStream Unit` dictionaries
  (`finish? = none`; `finish? = some (throw (.userError "engine-reset"))`; `finish? = some (pure ())`); handler runs
  on the connection owner lane.
- **When (handler):** read request until newline; send `"resp\n"`; `PinnedStream.finish PinnedConn.stream pc`
  twice; send `"late"` after finish catching `IO.Error`; read client trailing bytes after finish; call
  `PinnedStream.finish` on the three fake dictionaries; call `PinnedConn.close pc`; call
  `PinnedStream.finish PinnedConn.stream pc` after close.
- **Then:** handler fields in order `requestHex, requestLen, replyHex, replyLen, finish1, finish2, sendAfterFinish,
  sendAfterFinishMessage, sendAfterFinishIsWriteClosed, tailHex, tailLen, fakeNone, fakeErr, fakeErrKind,
  fakeErrMessage, fakeOk, close, finishAfterClose, finishAfterCloseDetail, finishAfterCloseMessage,
  finishAfterCloseIsConnClosed, done`. Require handler `requestHex/len == peer.sentHex/len` (`"req\n"`), handler
  `replyHex/len == peer.replyHex/len` (`"resp\n"`), peer `eof=1`; `finish1=ok`, `finish2=ok`;
  `sendAfterFinish=userError`, `sendAfterFinishMessage == "Io: the connection's write side is shut down"`,
  `sendAfterFinishIsWriteClosed=yes`; `tailHex=5a`, `tailLen=1` bound to `peer.tailSentHex`; `fakeNone=unsupported`,
  `fakeErr=stream`, `fakeErrKind=userError`, `fakeErrMessage=engine-reset`, `fakeOk=ok`; `close=ok`;
  `finishAfterClose=stream`, `finishAfterCloseDetail=userError`,
  `finishAfterCloseMessage == "Io: the connection is closed"`, `finishAfterCloseIsConnClosed=yes`; peer
  `closedByHandler=1`.
- **Affirmative control:** request/reply cross and peer observes EOF only when handler finishes while handler still
  reads the later trailing byte; fake `ok` result and close succeed.
- **Limits:** `PinnedConn.shutdown`'s owner guard is exercised on the handler owner lane only; no public path lets a
  non-owner invoke a `Pinned` operation on an arbitrary `PinnedConn` without a connection route. No live clock or
  peer timing assertion.

### CF9 — Pipe.connectedStream finish over an adopted socketpair: idempotent half-close, peer EOF, read side, write refusal, closed typed refusal and low-level helper checks

- **Actor:** downstream caller adopting both ends of a public `Pipe.pair` on a carrier loop
  (`Runtime.withCarrierLoop` + `Runtime.runOn`), with a concurrent public `Task.Async.spawn` peer read/write job.
- **Boundary:** public `Pipe.pair`, `End.adopt`, `Pipe.connectedStream.finish?`/`ConnectedStream.finish/read/write/close`,
  `Runtime.Io.shutdown`; one record line.
- **Given:** adopted left (peer) and right (client) ends on one carrier loop; `BufReader` over each; peer job reads
  11 bytes `"payload-123"` via `BufReader.read`, then reads 1 byte expecting `none` (EOF), then writes
  `"reply-456"` (9 bytes) on left and closes its left end (`stream.close left`, recording `closePeer`); client
  writes payload on right first.
- **When:** write payload on client; spawn peer job; `ConnectedStream.finish` on client; repeat finish; read 9-byte
  reply on client after finish; capture write-after-finish (before close); await the peer job to completion
  (`closePeer=ok`, peer end closed); close client via `ConnectedStream.close`; direct `ConnectedStream.finish`
  after close; direct `Runtime.Io.shutdown` on closed conn.
- **Then:** fields in order `payloadHex, payloadLen, peerReadHex, peerReadLen, peerEof, finish1, finish2,
  readAfterHex, readAfterLen, writeAfterKind, writeAfterIsWriteClosed, closeClient, finishAfterClose,
  finishAfterCloseDetail, finishAfterCloseMessage, finishAfterCloseIsClosed, directShutdownAfterClose,
  directShutdownIsClosed, closePeer, done`. Require `payloadHex`/`payloadLen` `"payload-123"` (11 bytes);
  `peerReadHex == payloadHex`, `peerReadLen=11`, `peerEof=yes`; `finish1=ok`, `finish2=ok`; `readAfterHex`/`readAfterLen`
  `"reply-456"` (9 bytes); `writeAfterKind=userError`, `writeAfterIsWriteClosed=yes`; `closeClient=ok`;
  `finishAfterClose=stream`, `finishAfterCloseDetail=userError`,
  `finishAfterCloseMessage == "Io: the connection is closed"`, `finishAfterCloseIsClosed=yes`;
  `directShutdownAfterClose=userError`, `directShutdownIsClosed=yes`; `closePeer=ok`.
- **Affirmative control:** peer job's payload read succeeds before EOF, client's post-finish read succeeds, repeat
  finish is ok, and both closes succeed; the second direct shutdown on the closed connection reports the stable
  closed helper rather than a second native error.
- **Limits / revision:** the shim's `SUB_CLOSE` on a connection whose write side was shut down drains reads until
  peer EOF before closing, and the client's reply read leaves the shim's read armed; if client close is submitted
  before the peer's close completes, the drain race can leave the close acknowledgement outstanding. The peer job
  therefore closes its end after writing the reply and completes, and the caller awaits that completion before
  closing the client; no sleep or race is used. A test peer that holds its write end open forever, or a caller that
  closes while its own keep-armed read and an in-flight peer close race, exercises the shim's `SUB_CLOSE` drain
  limitation (documented here as an existing `c/netuv.c` limitation), not stream finish.

### CF10 — Process managed stdio is finish-incapable: typed refusal before native work; stdin writes and close still work

- **Actor:** downstream caller using public `Process.spawn` (with `self` = the fixture executable as an absolute path
  and child mode `CF10-child`), `Process.stdin/stdout`, `Pipe.connectedStream`, `ConnectedStream.finish/write/close`,
  `Process.wait`; child mode is part of the fixture executable.
- **Boundary:** public Process/Pipe APIs; parent record on stdout.
- **Given:** the linked fixture executable path passed by the shell; child mode reads stdin lines until EOF, then
  writes `"child-response\n"` to stdout and exits 0; parent runs inside `Runtime.withCarrierLoop` + `Runtime.runOn`
  on a one-worker executor. Process managed stdio ends (stdin/stdout/stderr, unpinned and pinned spawn) are
  finish-incapable by construction.
- **When:** parent spawns self with `["CF10-child"]`, `env := none`, no inherited stdio overrides; verifies
  `Process.stdin`/`stdout` are `some`; writes `"parent-request\n"` through `Pipe.connectedStream`; calls
  `ConnectedStream.finish` on stdin conn (`finish1`); repeat finish (`finish2`); writes `"late\n"` directly on stdin
  after the refused finish; closes stdin conn (`closeIn`, full release); reads stdout conn until `none` accumulating
  bytes; closes stdout conn (`closeOut`); awaits `Process.wait`.
- **Then:** fields in order `spawn, stdinPresent, stdoutPresent, requestHex, requestLen, finish1, finish1Kind,
  finish1Message, finish1IsFinishUnsupported, finish2, finish2Kind, finish2Message, finish2IsFinishUnsupported,
  writeAfterFinish, writeAfterIsWriteClosed, closeIn, responseHex, responseLen, stdoutEof, closeOut, wait, done`.
  Require `spawn=ok`, `stdinPresent=yes`, `stdoutPresent=yes`; `requestHex`/`requestLen` `"parent-request\n"`
  (15 bytes); `finish1=stream`, `finish1Kind=userError`, `finish1Message` equals exact
  `"Io: the connection does not support a write-side finish"`, `finish1IsFinishUnsupported=yes`; `finish2` identical
  with `finish2Message == finish1Message` and `finish2IsFinishUnsupported=yes`; `writeAfterFinish=ok`,
  `writeAfterIsWriteClosed=no`; `closeIn=ok`; `responseHex`/`responseLen` `"child-response\n"` (15 bytes);
  `stdoutEof=yes`; `closeOut=ok`; `wait=exited:0`.
- **Affirmative control:** child spawn succeeds, stdin/stdout handles are present; finish refuses via the typed
  capability error before any native shutdown, stdin writes still work, closeIn completes full release and child sees
  explicit close EOF, response arrives, closeOut completes, and child exits 0.
- **Limits:** all three managed stdio ends are built finish-incapable by the shared `connOfSlot`/`connOf` path;
  CF10 observes the stdin write side (source inspection covers stdout/stderr and pinned spawn ends). `c/netuv.c` is
  untouched and no finish path reaches its drain hang.

### CF11 — Self-stdio is finish-incapable: typed refusal before native work; selfStdout writes, selfStdin read and close still work

- **Actor:** fixture executable in child modes `CF11-pipe <result-file>` and `CF11-file <result-file>` using public
  `Runtime.selfStdout`/`selfStdin`/`Pipe.connectedStream`/`ConnectedStream.finish/write/close`; shell drives
  pipes/files.
- **Boundary:** public self-stdio APIs through shell redirection; per-leg result-file record and parent-observed pipe
  bytes.
- **Given (pipe leg):** shell runs `printf 'self-line\n' | "$SELF" CF11-pipe "$tmp/cf11-pipe.result" | cat > "$tmp/cf11-pipe.out"`
  (bounded). The child runs one `Runtime.run e` program on a fresh one-worker executor, adopts `selfStdout` and
  `selfStdin`, writes `"child-ready\n"` to selfStdout, calls `ConnectedStream.finish` twice (both typed capability
  refusals), writes `"late"` to selfStdout after the refused finish, calls `ConnectedStream.close` on selfStdout
  (`closeOut`; full release completes), reads 10 bytes from selfStdin after the refused finish via public
  stream/BufReader, writes its record to the result file and exits 0. All self-stdio adopted ends are
  finish-incapable regardless of descriptor kind. **Given (file leg):** shell runs
  `"$SELF" CF11-file "$tmp/cf11-file.result" > "$tmp/cf11-file.out"`; the child runs one `Runtime.run e` program,
  tries `Runtime.selfStdout`; if adoption errors it records the adoption error (no finish/close possible), and
  such a record fails the scenario's Then; otherwise it calls `ConnectedStream.finish` on selfStdout, then
  `ConnectedStream.close` (`closeOut`), records the outcome to the result file and exits 0.
- **When:** shell waits the bounded pipeline/child, checks the pipe's parent-visible bytes (`cat` output), then
  parses each result-file record.
- **Then (pipe record fields):** `record:streamfinish|case=CF11|leg=pipe|finish1=<kind>|finish1Kind=<ioKind>|finish1Message=<text>|finish1IsFinishUnsupported=<yes|no>|finish2=<kind>|finish2Kind=<ioKind>|finish2Message=<text>|finish2IsFinishUnsupported=<yes|no>|writeAfter=<ok|error:userError|error:other>|writeAfterIsWriteClosed=<yes|no>|closeOut=<ok|error:userError|error:other>|readAfterFinishHex=<hex>|readAfterFinishLen=<n>|done=1`.
  Require `cf11-pipe.out` bytes exactly `"child-ready\nlate"` (hex `6368696c642d72656164790a6c617465`, length 16;
  real fd1 closes when the child exits, not from finish); `finish1=stream`, `finish1Kind=userError`,
  `finish1Message` equals exact `"Io: the connection does not support a write-side finish"`,
  `finish1IsFinishUnsupported=yes`; `finish2` identical with `finish2Message == finish1Message` and
  `finish2IsFinishUnsupported=yes`; `writeAfter=ok`, `writeAfterIsWriteClosed=no`; `closeOut=ok`;
  `readAfterFinishHex`/`readAfterFinishLen` `"self-line\n"` (10 bytes).
- **Then (file record fields):** `record:streamfinish|case=CF11|leg=file|adoptOutcome=<ok|error>|adoptKind=<ioKind|none>|adoptMessage=<text|none>|finish=<kind|none>|finishKind=<ioKind|none>|finishMessage=<text|none>|finishIsFinishUnsupported=<yes|no>|closeOut=<ok|error:userError|error:other|none>|done=1`.
  Require `adoptOutcome=ok`, `adoptKind=none`, `adoptMessage=none`, `finish=stream`, `finishKind=userError`,
  `finishMessage` equals exact `"Io: the connection does not support a write-side finish"`,
  `finishIsFinishUnsupported=yes`, `closeOut=ok`; an adoption-error record fails the scenario's Then on this host.
- **Affirmative control:** pipe leg writes `"child-ready\n"` and `"late"` reach `cat` with exact bytes and read-back
  of stdin succeeds after the typed finish refusal; self-stdio pipe/file finish refusals are typed capability errors
  before any native shutdown; closeOut completes full release; file leg finish reports the typed outcome rather than
  a native `ENOTSOCK` error or fabricated success.
- **Limits:** self-stdio adopted ends are finish-incapable regardless of whether the descriptor is a pipe, socket, or
  regular file; `ENOTSOCK`/native error is never reached. `c/netuv.c` is untouched.

### CF12 — Unix-domain carrier finish through Pipe.connectedStream

- **Actor:** downstream caller using public `LeanIn.Net.Unix.connector.connect` (plus `Pipe.connectedStream`) on a
  carrier loop (`Runtime.withCarrierLoop` + `Runtime.runOn`) against a local Python AF_UNIX peer.
- **Boundary:** public Unix connector + Pipe dictionary; caller record plus
  `SFPEER|case=CF12|receivedHex=...|receivedLen=...|eof=...|replyHex=...|replyLen=...|done=1`.
- **Given:** Python peer binds an AF_UNIX `SOCK_STREAM` socket in the fixture's temporary directory (path length
  checked ≤107 bytes), accepts one connection, reads until EOF, records bytes/eof, sends `"uds-reply"`, closes its
  write side and waits for caller close; caller connects via `Unix.connector.connect (path.toUTF8)` inside the loop.
- **When:** write `"uds-req"`; `ConnectedStream.finish`; repeat finish; read reply after finish; read 1 byte through
  `ConnectedStream.read`, awaiting the peer's EOF `none`; direct write after finish; close; finish after close;
  direct `Runtime.Io.shutdown` after close. The peer closes its write side after sending `"uds-reply"`.
- **Then:** caller fields in order `connected, writtenHex, writtenLen, finish1, finish2, readAfterHex, readAfterLen,
  readAfterEof, writeAfterKind, writeAfterIsWriteClosed, close, finishAfterClose, finishAfterCloseDetail,
  finishAfterCloseMessage, finishAfterCloseIsClosed, directShutdownAfterClose, directShutdownIsClosed, done`.
  Require `connected=ok`; `writtenHex`/`writtenLen` `"uds-req"` (7 bytes), equal to peer received; peer `eof=1`,
  reply `"uds-reply"` (9 bytes); `readAfterHex`/`readAfterLen == peer.replyHex/len`; `readAfterEof=eof`;
  `finish1=ok`, `finish2=ok`; `writeAfterKind=userError`, `writeAfterIsWriteClosed=yes`; `close=ok`;
  `finishAfterClose=stream`, `finishAfterCloseDetail=userError`,
  `finishAfterCloseMessage == "Io: the connection is closed"`, `finishAfterCloseIsClosed=yes`;
  `directShutdownAfterClose=userError`, `directShutdownIsClosed=yes`.
- **Affirmative control:** connection bytes cross, peer sees EOF and sends the reply, caller reads the reply and
  the peer's EOF after finish, repeat finish is ok, close is ok.
- **Limits:** `LeanIn.Net.Unix.lean` is unchanged; it shares `Pipe.connectedStream`/`Io.shutdown`. Host AF_UNIX is
  exercised by existing `tests/uds-pinned-contract.sh` Python AF_UNIX peers; the fixture checks `python3` and socket
  path length as setup conditions. The explicit EOF read before close completes the shim's read side
  deterministically; submitting close after shutdown before the peer's EOF is processed can otherwise hit the
  existing `c/netuv.c` `SUB_CLOSE` drain race.

### CF13 — Tcp released-loop failed finish retains stored shutdown failure

- **Actor:** downstream caller with a public `Tcp.Client` connected inside `Runtime.withCarrierLoop` +
  `Runtime.runOn` (one-worker executor), using `ConnectedStream.finish` and `LeanIn.Net.Tcp.shutdown` after the
  loop is released.
- **Boundary:** public `Tcp.connectAddr`, `Tcp.connectedStream`/`ConnectedStream.finish`, `Tcp.shutdown`; caller
  record; a local loopback peer holds the accepted connection.
- **Given:** Python loopback peer binds `127.0.0.1:0`, accepts one connection and holds it open without sending;
  caller connects via `Tcp.connectAddr (Runtime.loopback port)` inside `Runtime.withCarrierLoop`/`Runtime.runOn`;
  the loop is released when `withCarrierLoop` returns; caller then runs `Runtime.run e`.
- **When:** on the released client, call `ConnectedStream.finish LeanIn.Net.Tcp.connectedStream client` twice, then
  `LeanIn.Net.Tcp.shutdown client` twice.
- **Then:** fields in order `finish1, finish1Detail, finish1Message, finish2, finish2Detail, finish2Message,
  shutdown1, shutdown1Message, shutdown1IsStoppedLoop, shutdown1IsLoopGone, shutdown2, shutdown2Message,
  shutdown2IsStoppedLoop, shutdown2IsLoopGone, done`, in
  `record:streamfinish|case=CF13|finish1=<kind>|finish1Detail=<netWord>|finish1Message=<text>|finish2=<kind>|finish2Detail=<netWord>|finish2Message=<text>|shutdown1=<ok|error:userError|error:other>|shutdown1Message=<text>|shutdown1IsStoppedLoop=<yes|no>|shutdown1IsLoopGone=<yes|no>|shutdown2=<ok|error:userError|error:other>|shutdown2Message=<text>|shutdown2IsStoppedLoop=<yes|no>|shutdown2IsLoopGone=<yes|no>|done=1`.
  Require `finish1=stream`, `finish1Detail=io`, `finish1Message` equal to the exact stopped-loop refusal
  `"Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the
  operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop"`
  (`LeanIn.Runtime.Io.stoppedLoopMessage`); `finish2=stream`, `finish2Detail=io`, `finish2Message == finish1Message`;
  `shutdown1=error:userError`, `shutdown1Message == finish1Message`, `shutdown1IsStoppedLoop=yes`,
  `shutdown1IsLoopGone=no`; `shutdown2=error:userError`, `shutdown2Message == finish1Message`,
  `shutdown2IsStoppedLoop=yes`, `shutdown2IsLoopGone=no`.
- **Affirmative control:** the held peer connection is accepted, both finish calls report the stored failed-finish
  outcome, and both shutdown calls report the stored failure instead of `ok`.
- **Limits:** the released-loop path reports the stopped-loop refusal (`finishDetail=io`, `isStoppedLoop=yes`,
  `isLoopGone=no`), not loop-gone/closed; it is not reclassified as `.closed`. No live clock or elapsed-time
  assertion exists, and no source behavior is changed for this scenario.

## Deliberate non-claims

- A released carrier loop's failed finish reports the stopped-loop refusal as `FinishError.stream` carrying
  `Io.stoppedLoopMessage`, and `Tcp.shutdown` replays that stored failure; it is not reclassified as loop-gone or
  `.closed`.
- No QUIC/TLS implementation, reset, STOP_SENDING or connection-close API is added. QUIC/TLS are downstream optional
  seam compositions; CF4 uses a test fake.
- TCP/Unix/pinned finish completion is local native acceptance, not peer acknowledgment; a TCP reset or EPIPE the
  kernel reports becomes typed `.io`/`.closed` through `finishErrorOf`, never success. No real TCP reset timing
  assertion exists.
- Process managed stdio ends (stdin/stdout/stderr, pinned and unpinned spawn) and all self-stdio adopted ends are
  finish-incapable: `Io.shutdown` returns `IO.Error.userError connFinishUnsupportedMessage
  "Io: the connection does not support a write-side finish"` before any shutdown state or native submission
  (`isConnFinishUnsupported` true); through `ConnectedStream.finish` this surfaces as `FinishError.stream` carrying
  that userError, never `FinishError.unsupported`. The refusal leaves the connection unchanged, so ordinary I/O
  remains subject to that descriptor's direction, and `close` completes full release.
- A shut-down capable connection whose peer holds its end open, or a capable client whose close races its own
  keep-armed read against an in-flight peer close, exercises the existing `c/netuv.c` `SUB_CLOSE` drain
  limitation and is not asserted by this contract (see CF5/CF9/CF12 limits); Process/self-stdio finish refusals
  never reach that path.
- `PinnedStream.finish` returns a typed `Except (FinishError IO.Error)` result without throwing; `Pinned` has no
  public standalone runner, so fake pinned cases run in CF8's real owner handler.
- Existing `close` behavior and `WriterError` constructors are unchanged; `finish` never calls `close`.
- No scenario reads a live clock, sleeps for an outcome, or asserts elapsed time; watchdogs bound hangs only.

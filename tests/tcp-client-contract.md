# TCP client contract

The public executable is `tcpClient`. These checks use local Python fixtures; no external network is involved. The executable is built separately with `nix develop -c lake build tcpClient`.

Scenario IDs follow the transport plan's `T` numbers: `TC1` is T1, and the new scenarios are `TC4`–`TC8` for T2–T6. `TC9` covers a pooled client's need for a loop that outlives one operation. `PH1`–`PH4` are the pinned-host scenarios, driven like `TC1`–`TC8` and numbered outside the `T` series. `PS1` is the pinned transport's `recvSized?` scenario; `PS2` and `PS3` drive the `recv?` field of `PinnedClient.connectedStream`. `PB1` and `PB2` are the born-pinned outbound body route's done and lost arms; `PB3` is the producer's foreign-identity refusal with its owner-lane control; `PB4` is one reusable body closure across two episodes. `PRS1` is the raw pinned route's stop-raced receive: its data, end-of-stream, stop and error outcomes through one record. `PRS2` is the pinned route's two-arm race: the channel wake wins while the parked read completes late as a mid-completion loser, the read completion wins while the channel stays parked, and a cross-carrier channel wake settles the race exactly once through one record. The fixture never reads a live clock for an assertion; a watchdog bounds a hang, and the typed connect result names the path that completed.

## TC1 — T1: a client exchange crosses the native connect path

**Actor:** the `tcpClient` executable, from LeanIn's own event loop.

**When:** it connects to a local TCP echo fixture, sends `hello` as three buffers, and reads the reply.

**Then:** it prints exactly

```
tcpClient|sent=5|received=hello
```

and exits 0. The fixture reads the bytes from the accepted connection and returns those same bytes, so the assertion binds the sent and received values rather than only the presence of a token.

**Limits:** the peer observes one byte stream, so the check binds the received concatenation and does not observe how many caller buffers produced it. The executable's exchange is the existing exact-byte contract.

## TC2 — a refused connect is an error, not a client

**Actor:** the `tcpClient` executable.

**When:** it connects to an IPv4 loopback port with no listener.

**Then:** it exits nonzero and prints a line beginning `tcpClient|error=`. It does not print a successful exchange line: the script first shows that its exchange detector matches the success form, then requires the refusal run's output not to contain it. The fixture obtains an unused port by binding and closing a socket immediately before the run; the race is bounded to the local machine and the assertion is the failure mode, not a timing value.

## TC3 — an idle receive deadline expires

**Actor:** the `tcpClient` executable.

**When:** the fixture accepts the connection but sends nothing, and the client asks for a 100 ms receive deadline.

**Then:** the client exits nonzero and prints `tcpClient|error=Tcp.Client: the receive deadline expired`. The fixture's silence is the condition under test, and the assertion names the deadline path rather than any socket failure.

## TC4 — T2: IPv6 loopback carries the same exchange

**Actor:** the `tcpClient` executable in its `v6` mode.

**When:** it connects to a local `::1` TCP echo fixture and sends `hello`.

**Then:** it prints exactly

```
tcpClient|v6|sent=5|received=hello
```

and exits 0. Before `Tcp.connectAddr` accepted IPv6, the runtime refused the address, so this outcome depends on the IPv6 submission rather than on the IPv4 path.

**Why:** the consumer needs `nats://` over IPv6, and the v6 submission must not be silently mapped to IPv4.

## TC5 — T3: a hostname is resolved over A and AAAA

**Actor:** the `tcpClient` executable in its `host` mode.

**When:** it connects to `localhost:<port>` twice: once with only an A (`127.0.0.1`) listener, then with only an AAAA (`::1`) listener. `localhost` resolves with both families, AAAA first in this environment.

**Then:** each run prints exactly

```
tcpClient|host=localhost|sent=5|received=hello
```

and exits 0. The A-only run succeeds only through the A record (the AAAA attempt is refused); the AAAA-only run succeeds only through the AAAA record (the A attempt is refused), so the pair binds both resolution results to the exchange rather than accepting a single family.

**Why:** `Tcp.connect` by host and port is how the consumer reaches `nats://` and `tls://` endpoints, and a resolver that discarded one family would pass only one of the two runs.

## TC6 — T4: a refused connect and a connect deadline are typed

**Actor:** the `tcpClient` executable in its `refused` and `deadline` modes.

**When:** it connects to an IPv4 loopback port with no listener; separately, it connects to a local listener whose accept queue the fixture fills with nonblocking sockets before the client runs, with a 200 ms connect deadline.

**Then:** the refused run prints exactly `tcpClient|connectError=connect` and exits 0; the deadline run prints exactly `tcpClient|connectError=deadline` and exits 0. The deadline run is bounded by the fixture's watchdog, and the typed field — not the elapsed time — is the assertion. A connect that never armed its timer would stay parked until the fixture's sockets close and would then report `connect`, so `deadline` distinguishes the timer from the OS's refusal.

**Why:** callers branch on `.connect` and `.deadline` rather than parsing prose, and the connect deadline is the bound the consumer's connection setup relies on.

## TC7 — T5: a parked read loses to stop without consuming bytes

**Actor:** the `tcpClient` executable in its `stop` mode, against a fixture that sends nothing until it has received both of the client's trigger lines.

**When:** the client sends `go`, starts a `recv?`, and waits for the signal that computation resolves immediately before the read starts — the waiting continuation runs only after the read has acquired the reader admission and parked. It then calls a second `recv?` while the first holds that admission, resolves the first call's stop handle, and sends `after`; the fixture sends `after-payload` only after that second trigger.

**Then:** the second call reports the typed busy refusal, the first reports the caller's stop (`tcpClient|stop|busy=busy|first=stopped|second=after-payload`), and the post-stop read receives exactly `after-payload`. If the stopped read had dequeued or cancelled the reader, the later bytes would not be available to the second read, so the second read is the affirmative control for the absence of consumption.

**Why:** the consumer's read loop races socket input against stop and signatures; a stop that loses the bytes it was parked on is a silent defect.

**Limits:** the shell asserts the executable's stdout and exit status; it does not observe the reader task or the slot's internals. It establishes a parked caller and that bytes arriving after the stop are read; a publication that completes at the same instant the stop wins is covered separately by `tests/transport-slot-contract.sh`'s stop-keeps-the-outcome case, which drives the slot directly rather than through a socket.

## TC8 — T6: close wakes a parked read and a parked write

**Actor:** the `tcpClient` executable in its `close` mode, against a fixture that accepts the connection and never reads from it.

**When:** the client starts a `recv?` and a 16 MiB `sendAll` on the silent connection. Each operation resolves a signal immediately before it starts, and the main computation resumes only after both operations have either parked or completed; it then closes the client.

**Then:** before the close neither operation has completed (so both were parked rather than not started), and after it both have: the client prints exactly

```
tcpClient|close|readBefore=no|writeBefore=no|readAfter=yes|writeAfter=yes
```

and exits within the fixture's watchdog. The before/after fields come from the same completion flags, so the absence of a completion before the close has the after-close completion as its affirmative control.

A third run starts three closes before any can finish. They share one attempt: all report success, and `joined=2` is the later calls' own count of the close attempts they joined. The client prints exactly

```
tcpClient|close-serial|closeA=ok|closeB=ok|closeC=ok|joined=2
```

A second run exercises the recovery branch. The client parks a read and waits for the reader's own registration acknowledgement (`Tcp.waitReaderStart`, which resolves only after the native read submission was accepted), then fills the shim's submission queue with connect submissions from one step (before the loop can apply them) and closes: the native close submission is refused, `close` aborts the still-parked read's registration, joins the reader, and returns the close failure. The client prints exactly

```
tcpClient|close-failure|closeError=io|closeRetry=io|closeAttempts=2|readerJoined=yes|abortedRead=yes
```

and exits 0. `closeRetry=io` shows a second close after the failed one reports the failure rather than success, and `closeAttempts=2` shows that a second attempt began. The `readerJoined` field follows the awaited reader handle, so a close that stranded the reader would not print it; `abortedRead=yes` is the close's own observation that `abortRead` took the still-parked read registration, so a close that never rescued the read prints `no` and fails the check.

**Why:** close is the consumer's terminal path; a parked read or write that survives it leaves a carrier and a native request behind. `Tcp.close` waits for the shim's native close acknowledgement before it returns, so the after-close completions and the bounded exit follow that acknowledgement, and a refused acknowledgement still returns its failure after the reader is joined.

**Limits:** the fixture's peer never reads, which is what parks the write, and it waits for the client's FIN with `EPOLLRDHUP` rather than for a fixed interval. The shell bounds the whole run and observes the public executable, not libuv's internal callback accounting beyond `close` returning after the native acknowledgement.

## TC9 — a client outlives one operation when its loop does

**Actor:** a temporary native driver compiled and linked against the built tree, driven against a local echo fixture of the same shape as `TC1`'s — one connection per two-step use, echoing what it receives. The entry points are runtime APIs rather than an existing `tcpClient` mode, and `lean --run` cannot invoke the socket shim's native externs, so the driver is compiled to C and linked like `tests/happy-eyeballs-contract.sh` does.

**When:** under one `Runtime.withCarrierLoop`, the driver connects and sends `hello` in a first `Runtime.runOn` call, then receives the echo in a second, separate `Runtime.runOn` call. It then performs the same two steps through the scoped entry: the first `Runtime.run` connects and sends, and a second `Runtime.run` receives.

**Then:** the driver prints exactly

```
tcpClient|loop-lifetime|keptFirst=ok|keptSecond=hello|scopedFirst=ok|scopedSecond=closed
```

and exits 0. `keptSecond=hello` binds the second call's payload to the bytes the fixture echoed from the first call's send, so the client kept the loop it was connected on. The scoped pair is the negative control: both first steps succeed, and the second scoped receive is refused with the typed `.closed` — the runtime's dead-loop refusal mapped to the transport channel — so the loop's lifetime, not the first operation, decides the second outcome. A runtime whose `runOn` accepts a loop without submitting on it would fail `keptSecond`, which is why the payload, not a bare exit status, is asserted.

**Limits:** the shell observes the driver's stdout and exit status; it does not read the loop registry or the loop context directly. The fixture answers on the connection each first call opened, so a second call's bytes can only arrive through that connection's recorded context.

## PH1 — a pinned host connect succeeds and refuses an off-owner operation

**Actor:** the `tcpClient` executable in its `pinnedhost` mode, on its own scheduler with one carrier started via `Runtime.startCarriers e 1`.

**When:** it resolves `pinned.test` to the loopback address of a local TCP echo fixture through a scripted in-process `Resolver`, calls public `Tcp.PinnedClient.connectHost`, sends and receives `hello` on the returned client, fires a `PinnedClient.recv` item for worker 1 with the same owner token, then sends and receives `control` on the owner and closes.

**Then:** it prints exactly

```
tcpClient|pinnedhost|connect=ok|sent=5|received=hello|foreignError=io|foreignDetail=PinnedClient: operation is not on its owning carrier|ownerReceived=control|close=ok
```

and exits 0. Every field is bound by the record: `received=hello` is the echo of the bytes the owner sent on the connected client, `foreignError=io` and `foreignDetail` are the owner refusal reported by the foreign worker item, `ownerReceived=control` is the post-refusal exchange proving the refusal left the connection usable, and `close=ok` is the awaited close result.

**Limits:** the scripted resolver returns the fixture's loopback address and no DNS is consulted; the fixture does not read the client's private task state. The off-owner attempt is fired as a pinned item for worker 1 on a two-worker executor with one started carrier, not by starting a second carrier.

## PH2 — a pinned host resolution failure is typed and leaves the carrier usable

**Actor:** the `tcpClient` executable in its `pinnedhostfail` mode.

**When:** it calls public `Tcp.PinnedClient.connectHost` with a scripted `Resolver` whose `resolve` returns `.failed "scripted resolution failure"`, then opens an address-based `PinnedClient.connect` to a local loopback echo fixture, sends `control`, and reads the echo.

**Then:** it prints exactly

```
tcpClient|pinnedhostfail|connectError=dns|connectDetail=scripted resolution failure|control=ok|received=control
```

and exits 0. `connectError=dns` and `connectDetail=scripted resolution failure` bind the typed `.dns` family and the resolver's own message; `control=ok` and `received=control` bind the subsequent exchange on the same carrier to the fixture's echo.

**Limits:** the failure is produced by the scripted resolver value; the check does not reach DNS. The fixture observes one connection, for the control exchange.

## PH3 — a pinned host connect deadline covers lookup and attempts

**Actor:** the `tcpClient` executable in its `pinnedhoststall` mode (the caller-clock producer) and its `pinnedhostdeadline` mode (the default live-clock producer).

**When:** the first producer calls public `Tcp.PinnedClient.connectHostWithClock` with a scripted `Resolver` parked on a never-resolved wait and a 50 ms budget under `Runtime.runVirtual` on a fresh `Runtime.HarnessClock`; separately, the second producer calls public `Tcp.PinnedClient.connectHost` with a scripted loopback resolver, a 200 ms budget, and a listener whose accept queue the fixture fills with nonblocking connects before the run.

**Then:** the first producer prints exactly

```
tcpClient|pinnedhoststall|connectError=deadline|completed=yes
```

and the second prints exactly

```
tcpClient|pinnedhostdeadline|connectError=deadline
```

and both exit 0. `completed=yes` shows the lookup-stall race returned to the caller after the budget won rather than staying parked, and `connectError=deadline` in both producers binds the deadline path rather than a resolver or OS refusal. In the second producer the filled accept queue stalls the native connect so the attempt timer expires; a connect that never armed its timer would stay parked until the fixture's sockets closed and report `connect`.

**Limits:** the first producer uses only virtual time on the harness clock; the second drives the request through the live-clock wrapper and asserts the typed error name, never an elapsed time. The second producer's deadline is the attempt's own native timer, which is what shows the started attempt ran to its own outcome rather than being cancelled; the fixture's filled accept queue leaves no established peer socket, so the shim's internal cleanup of the abandoned attempt is outside what any scenario here can observe. A watchdog bounds a hang and is not an assertion.

## PH4 — an empty resolution result is the connectHost-compatible typed error

**Actor:** the `tcpClient` executable in its `pinnedhostempty` mode.

**When:** it calls public `Tcp.PinnedClient.connectHost` with a scripted `Resolver` that returns an empty array of resolved addresses.

**Then:** it prints exactly

```
tcpClient|pinnedhostempty|connectError=dns|connectDetail=the resolver returned no addresses for pinned.test
```

and exits 0. The detail binds the unpinned `connectHost` family's message shape and the error name binds `.dns`, rather than an `.io` wrapping surprise.

**Limits:** the resolver returns the empty result directly and no address is attempted, so no fixture is needed.

## PHC1 — a pinned host connect tries addresses in resolver order

**Actor:** the `tcpClient` executable in its `phc1` mode, on one carrier (`Runtime.withCarrierLoop` + `Runtime.runOn`, the `runCarrierTyped` idiom), calling public `Tcp.PinnedClient.connectHost` with a scripted in-process `Resolver` record literal. Requirement source: sc-http-lean #88 (failover-order half), co-owned per leanin #201's implemented-already disposition: the resolver seam exists and this claim was never pinned.

**When:** the order arm invokes `phc1 <refusePort> <servePort> a`; the scripted resolver returns `[A, B]` as two `Resolved.ofAddress` loopback records, where A is a closed loopback port (an immediate typed refusal) and B is the local Python tagging echo fixture, and the mode connects to `pinned.test` with the default 10000 ms budget, sends `hello`, and reads the reply. The affirmative-control arm invokes `phc1 <refusePort> <servePort> b`; its resolver returns the reversed `[B, A]` order, so B serves the same exchange while the second scripted entry is A. Each arm runs five consecutive passes against fresh loopback fixtures.

**Then:** the order arm prints exactly

```
tcpClient|phc1|order=a|connectError=none|received=B:hello|servedBy=b|expect=b|match=yes
```

and the control arm prints exactly

```
tcpClient|phc1|order=b|connectError=none|received=B:hello|servedBy=b|expect=a|match=no
```

and both exit 0. The shell parses each record with the PB key=value rules, rejecting a field without `key=value` form, an empty or malformed key, a repeated key, and any unexpected field, and binds every named field: `order` is the scripted first entry (`a` or `b`); `connectError=none` binds a successful connect; `received=B:hello` is the fixture B echo of the bytes the mode sent, tagged with B's `B:` prefix; `servedBy=b` is the driver's classification of that tag; `expect` is the second scripted entry; and `match` is `yes` exactly when `servedBy` equals `expect`. The order arm pins the claim: with A refusing and B listening, the exchange can succeed only through the resolver's later entry B, and the record reports `servedBy=b`, `expect=b`, `match=yes`. The control arm's deliberately reversed order makes B the first entry and A the second, so its correct record has `expect=a` and `match=no`; a control run reporting `match=yes` proves the byte-comparison detector did not fire and is reported as a failed affirmative control (exit 2). A wrong field value in either arm is the scenario's own `Then` failure (exit 1); an absent or repeated record line or field is a setup error (exit 2).

**Limits:** the order arm observes that the resolver's serving address served the exchange and that the record detector discriminates the two scripted orderings; it cannot observe A's refusal attempt directly because the pinned path emits no resolver trace events. `servedBy` binds the serving fixture's port identity through its `B:` byte tag because only B listens on loopback. No budget arithmetic is asserted here (PHC2 owns the DNS-inclusive budget claim); loopback only, no DNS, no live-clock assertion, and a watchdog bounds a hang and is not an assertion.

**Base observation and affirmative control:** at `c7d0742`, the intended external boundary — a multi-address pinned host-connect ordering scenario — is genuinely absent under any name: the contract files carry no `PHC1` id and `LeanIn/Exe/TcpClient.lean` has no `phc1` mode or dispatch arm; the same search finds the existing `PH1`, `PH3` and `PH4` ids and the `pinnedhost*` dispatch entries. More narrowly, the two claims themselves are unpinned at that base, not merely a missing scenario id: the pinned host scenarios present there use single-address or failing resolvers, and the only multi-address A/AAAA resolution scenario is `TC5`, on the unpinned route. `PH1` and `PH3` pass at base, showing the pinned connect seam works; the same-run reversed-order control arm demonstrates that the order detector fires on a record whose order claim is wrong. The base observation therefore records that nothing pinned the resolver-order claim before `PHC1`.

**Why:** a consumer depending on sc-http-lean #88's failover behavior needs a pinned hostname connect to try the resolver's returned addresses in order, so a refused first address falls through to the next listener rather than failing at the first entry or silently reordering the addresses.

## PHC2 — the pinned host connect budget is DNS-inclusive and expires typed `.deadline`

**Actor:** the `tcpClient` executable in its `phc2` mode, on one carrier (`runCarrierTyped`), calling public `Tcp.PinnedClient.connectHostWithClock` with an injected `Runtime.Clock.live` clock; its scripted `Resolver` record literal closes over that same clock and first sleeps `dnsMs` on it before returning one `Resolved.ofAddress` loopback record for the target port. Requirement source: sc-http-lean #88 (DNS-inclusive budget half), co-owned per leanin #201's implemented-already disposition: the clock seam exists and this claim was never pinned.

**When:** the budget arm invokes `phc2 <hangPort> 1000 300` against the local filled-accept-queue hang fixture (a listener with `listen(0)` whose backlog is filled with nonblocking connects, the PH3 staging shape), with a 1000 ms total budget and a 300 ms lookup delay on the same live clock. The affirmative-control arm invokes the same mode and arguments against a closed loopback port (`phc2 <closedPort> 1000 300`) so the lookup delay is followed by an immediate typed refusal instead of a stalled attempt. Each arm runs five consecutive passes.

**Then:** the budget arm prints exactly

```
tcpClient|phc2|connectError=deadline|elapsedMs=<n>|budgetMs=1000|dnsMs=300
```

and exits 0, and the control arm prints exactly

```
tcpClient|phc2|connectError=connect|elapsedMs=<n>|budgetMs=1000|dnsMs=300
```

and exits 0. The shell parses the record with the PB key=value rules, rejects malformed, repeated or unexpected fields, and binds every named field: `connectError` is the typed `Net.Error` constructor name (`deadline` for the budget arm, `connect` for the control arm); `elapsedMs` is the mode's monotonic elapsed milliseconds around the connect call; `budgetMs=1000` and `dnsMs=300` bind the invocation arguments. The band arithmetic lives in the shell detector, not in the mode's self-report: from the record's own `budgetMs` it computes `[budgetMs − 100, budgetMs + 100]` and requires `900 ≤ elapsedMs ≤ 1100` for the budget arm, so an implementation that restarts the full budget after the lookup fires at `dnsMs + budgetMs = 1300` ms and fails outside the band. The control arm requires `connectError=connect` and `elapsedMs ≤ 700`, below and outside the budget band; a control record reporting `connectError=deadline` or an elapsed time inside the band proves the typed-deadline or band detector did not fire and is reported as a failed affirmative control (exit 2). A wrong field value or out-of-band elapsed in either arm is the scenario's own `Then` failure (exit 1); an absent or repeated record is a setup error (exit 2). A staging guard requires `dnsMs < budgetMs − 200` (300 < 800 holds).

**Limits:** `Clock.live` is the injected clock because the attempt phase measures the remaining budget on the monotonic clock and arms each attempt's own native timer (`LeanIn/Net/Tcp.lean:2657-2666`); a `HarnessClock` would decouple the lookup clock from the native attempt timescale and make the real elapsed assertion meaningless. PH3's lookup-stall producer remains the virtual-time harness idiom for its own claim. The control arm is the same-run affirmative control for both the typed `.deadline` assertion and the shell band; `tests/clock-seam-contract.md`'s `CS1` pins the same budget shape on the unpinned route only. Per-address budget accounting and pinned-path trace events are out of scope. The filled accept queue leaves no established peer socket, so the shim's internal cleanup of the abandoned attempt is outside what this scenario observes; loopback only, no external network, and the watchdog bounds a hang rather than asserting timing.

**Base observation and affirmative control:** at `c7d0742`, the intended external boundary — a pinned host connect with a DNS-inclusive total budget and a typed `.deadline` result asserted by elapsed band — is genuinely absent under any name: the contract files carry no `PHC2` id and `LeanIn/Exe/TcpClient.lean` has no `phc2` mode or dispatch arm; the same search finds the existing `PH1`, `PH3` and `PH4` ids and the `pinnedhoststall` dispatch entry. The claim itself is unpinned at that base: no scenario asserts DNS-inclusive budget arithmetic, and `PH3`'s Limits sentence states that its deadline producer "asserts the typed error name, never an elapsed time"; `clock-seam-contract.md`'s `CS1` pins the same total-budget shape on the unpinned route only. `PH1` and `PH3` pass at base, showing the pinned host producers and typed deadline seam work; the same-run control arm returns `connectError=connect` with `elapsedMs` ≈ `dnsMs` (≤ 700 ms, outside the band), showing both the typed-deadline detector and the shell band detector fire on the wrong record. The base observation therefore records that nothing pinned the DNS-inclusive budget claim before `PHC2`.

**Why:** callers of sc-http-lean #88 rely on one total connect deadline measured from before hostname resolution, covering both lookup and attempts and reporting the typed `.deadline`; a deadline that starts only after resolution would overrun the caller's bound by the lookup duration.

## PS1 — the pinned transport advertises a sized read with prefix, retained suffix, stop and deadline

**Actor:** the `tcpClient` executable in its `ps1` mode, on its own scheduler (`Sched.Executor.new LeanIn.Task.Item 256 2`, one carrier started via `Runtime.startCarriers e 1`), driving `Tcp.PinnedClient.transport` through public `Transport.recv?`, `Transport.recvSized?` and `Transport.recv` over three fresh pinned connections, and driving `Tcp.transport` through the same operations over one fresh unpinned connection opened with `Tcp.connectAddr`, to the local Python fixture. The fixture sends the fixed 12-byte payload `ABCDEFGHIJKL` as one small write on branches 1, 2 and 4, and stays silent on branch 3.

**When:** before the branches, the mode reads `Transport.recvSized?` at its declared type over `Tcp.PinnedClient.transport` and over `Tcp.transport` and records whether each field is `some` as `pinnedSizedSome` and `unpinnedSizedSome`. It then runs four branches in order:

1. On the first pinned connection, the mode starts a plain `Transport.recv?` read inside a `signalBefore`/`awaitSignal` wrapper so it is parked before the mode resolves its `Task.Join` stop; the read reports outer `none`. The mode then sends the trigger line `b1-stop-resolved`, which is the first time the fixture sends the 12-byte payload, as one write. The stopped read's inflight native read publishes that payload into the slot as one oversized chunk; the mode performs `Transport.recvSized?` with explicit size 4, then a plain `Transport.recv`.
2. On a second fresh pinned connection, the mode starts a `Transport.recvSized?` read (explicit size 64) inside the same wrapper, resolves its stop while parked, asserts outer `none`, and sends the trigger line `b2-stop-resolved`; the fixture sends its payload only after that trigger, and the mode performs a plain `Transport.recv`.
3. On a third fresh pinned connection the fixture stays silent; the mode performs a `Transport.recvSized?` read with `neverStop` and a 100 ms deadline on `Runtime.Clock.live hooks`.
4. On a fourth fresh unpinned connection opened with `Tcp.connectAddr` to the same fixture, the mode mirrors branch 1 on `Tcp.transport`: it starts a plain `Transport.recv?` inside the same `signalBefore`/`awaitSignal` wrapper so it is parked before its `Task.Join` stop resolves, asserts outer `none`, and sends the trigger line `ctl-stop-resolved`, which is when the fixture sends the 12-byte payload; the stopped read's inflight native read publishes that payload into the unpinned slot as one oversized chunk, the mode performs `Transport.recvSized?` with explicit size 4 over `Tcp.transport`, then a plain `Transport.recv` over `Tcp.transport`.

**Then:** the mode prints exactly

```
tcpClient|PS1|pinnedSizedSome=yes|unpinnedSizedSome=yes|b1Stop=none|b1Prefix=ABCD|b1Suffix=EFGHIJKL|b2Stop=none|b2Payload=ABCDEFGHIJKL|b3Deadline=deadline|ctlPrefix=ABCD|ctlSuffix=EFGHIJKL
```

and exits 0. The shell parses the `tcpClient|PS1|` record into named fields and binds each against the fixture's recorded payload: `pinnedSizedSome=yes` and `unpinnedSizedSome=yes` are the two declared-type field inspections; `b1Stop=none` and `b2Stop=none` are the parked reads' outer-`none` outcomes; `b1Prefix` is the first 4 bytes the size-4 sized read returned through the pinned dictionary lambda's split, and `b1Suffix` is the remaining 8 bytes observed by the next plain `Transport.recv` from the pinned retention slot; `b2Payload` is the full payload observed by the plain read after the stopped sized read, showing nothing was consumed; `b3Deadline=deadline` is the typed `.deadline` error name; `ctlPrefix` and `ctlSuffix` are the first 4 and remaining 8 bytes returned through the unpinned dictionary's sized read and suffix slot in the control branch.

**Base observation and affirmative control:** at `ee5be57`, `Transport.recvSized? (Tcp.PinnedClient.transport)` reads `none` at the declared type (`Transport.lean`'s field default), so the intended boundary is absent under any name: the pinned dictionary's docstring at that revision states that no sized selectable read is advertised, `PinnedClient.recv` does not race a stop or a deadline, and `PinnedClient.recv?` takes no size. The live unpinned control in the same run is the affirmative control for that reading, under `AGENTS.md`'s same-run rule: the same declared-type inspection over `Tcp.transport` reads `some`, and the same choreography on that dictionary returns the bounded prefix and the retained suffix from its slot, showing the detector and the fixture synchronization work while branch 1 exercises the pinned path. Every invocation of this scenario re-runs that live control, so the absence/affirmative pairing is carried by the repository's own contract rather than only a one-time observation.

**Why:** the pinned client's `Transport` dictionary must honor an explicit read size and keep the unreturned suffix for the next read, while a stop or deadline winner consumes nothing and reports its own typed outcome — the consumer's cancelable read loop depends on all three.

**Limits:** the shell observes the executable's stdout and exit status; it does not inspect either slot's internals. The 12-byte payload exceeds the size-4 read, so `b1Suffix` and `ctlSuffix` are non-empty by construction and a run where either sized read returned the whole chunk cannot pass; the fixture sends only after the trigger line that follows each stop's result, so no branch depends on thread scheduling. The deadline branch asserts the typed error name, not elapsed time, and the fixture stays silent; the watchdog bounds a hang and is not an assertion.

## PS2 — the pinned stream dictionary's cancelable read returns data and reports the typed deadline

**Actor:** the `tcpClient` executable in its `ps2` mode, on its own scheduler (`Sched.Executor.new LeanIn.Task.Item 256 2`, one carrier started via `Runtime.startCarriers e 1`), driving the `recv?` field of the public `Tcp.PinnedClient.connectedStream` dictionary over two fresh pinned connections in one owner-loop computation, to the local Python fixture.

**When:** branch 1 sends `ps2-data\n`, the fixture replies with its scripted payload, and the dictionary's field reads with a never-resolved stop and no deadline. Branch 2 opens a fresh pinned connection, sends `ps2-deadline\n`, and reads with a never-resolved stop and a 100 ms deadline while the fixture stays silent.

**Then:** the mode prints exactly

```
tcpClient|PS2|data=pinned-data|deadline=deadline
```

and exits 0. The `data` field is bound to the fixture's scripted payload passed to its peer, and `deadline` is the typed `Net.Error` constructor name `deadline`, not a prose message. The fixture requires the exact record, rejecting a missing data outcome, a stop or end-of-stream data leg, and any deadline detail other than `deadline`.

**Base observation and affirmative control:** at `4b14906`, `ConnectedStream` (`LeanIn/Net/Transport.lean:111`) declares only `read`, `write`, `flush` and `close`, so the pinned dictionary carries no cancelable read field; the outcome is absent under any name at that base. The equivalent exposure under another name is the `Transport.recv?` path on both TCP transports exercised by TC7 and PS1, whose typed stop and deadline outcomes are the affirmative controls for the same detector.

**Why:** a caller that races the pinned stream's read against stop and a deadline needs the dictionary field to return data and report the typed `.deadline` on the carrier's own error channel.

**Limits:** the shell observes the executable's stdout and exit status; it does not inspect the slot internals. The deadline branch asserts the typed error name, not elapsed time, and the fixture stays silent; the watchdog bounds a hang and is not an assertion.

## PS3 — the pinned stream dictionary's stop winner leaves the peer's bytes for the next read

**Actor:** the `tcpClient` executable in its `ps3` mode, on its own scheduler (`Sched.Executor.new LeanIn.Task.Item 256 2`, one carrier started via `Runtime.startCarriers e 1`), driving the `recv?` field of the public `Tcp.PinnedClient.connectedStream` dictionary over one pinned connection in one owner-loop computation, to the local Python fixture.

**When:** the mode starts a dictionary read inside a `signalBefore`/`awaitSignal` wrapper so it is parked before resolving its stop, the read reports outer `none`, and the mode then sends the trigger line `ps3-stop-resolved\n`. The fixture sends its scripted payload only after that trigger, and the mode performs a second dictionary read with a never-resolved stop.

**Then:** the mode prints exactly

```
tcpClient|PS3|stop=none|after=after-payload
```

and exits 0. `stop=none` binds the parked read's outer-`none` stop outcome, and `after` is bound to the fixture's scripted payload sent after the trigger, showing the stopped read consumed nothing and the next read receives every byte (slot-backed determinism, mirroring TC7 through the dictionary).

**Base observation and affirmative control:** at `4b14906`, `ConnectedStream` (`LeanIn/Net/Transport.lean:111`) declares only `read`, `write`, `flush` and `close`, so the pinned dictionary carries no cancelable read field; the outcome is absent under any name at that base. The equivalent exposure under another name is the `Transport.recv?` path on both TCP transports exercised by TC7 and PS1, whose stop-wins-without-consumption outcome is the affirmative control for the same detector.

**Why:** a stop that loses the bytes it was parked on is a silent defect; the next read after a stop winner must observe the peer's later bytes.

**Limits:** the shell observes the executable's stdout and exit status; it does not inspect the slot internals. The fixture sends only after the trigger line that follows the stop result, so no branch depends on thread scheduling.

**Carrier guarantee.** A stop or deadline winner of the `recv?` field consumes nothing only where the carrier's read path is slot-backed: the TCP client and pinned-client carriers hold that guarantee (TC7, PS3), while the pipe carrier holds it for a deadline winner only — a stop winner there drops the abandoned read's in-flight bytes, as `Runtime.Conn.recv?`'s docstring records.

## PB1 — a done episode: born-pinned dial, many-dispatch body, close on exit

**Actor:** the `tcpClient` executable in its `pinnedbody` mode, on its own scheduler with one carrier (`Runtime.startCarriers e 1`), its main step on worker 0's pinned lane, exchanging with one local Python loopback echo peer (the `TC1` fixture idiom).

**When:** the caller invokes the mode once against the peer's ephemeral port; the driver dials `Runtime.connectPinned e addr 5000 body` from worker 0's lane, the body performs three sequential echo rounds through `PinnedConn.send`/`PinnedConn.recv` on the one `PinnedConn` handle the route hands it — each round places a handler dispatch on worker 0's pinned lane, parks on the read and resumes, so three dispatches occur on one handle — and then returns `.ok`.

**Then:** it prints exactly one client record line

```
tcpClient|pinnedbody|outcome=done|ownerWorker=0|rounds=3|received1Hex=<hex of round 1 echo>|received2Hex=<hex of round 2 echo>|received3Hex=<hex of round 3 echo>
```

and exits 0, while the peer prints its own record line

```
peer|pinnedbody|rounds=3|round1Hex=<hex of round 1>|round2Hex=<hex of round 2>|round3Hex=<hex of round 3>|peerClosed=yes
```

The shell parses both records' `key=value` fields separated by `|`, rejecting a field without that form, an empty or malformed key, and a repeated key; field order is not significant, and the detector binds each named field. It binds the parsed fields: `outcome=done` is the done arm of the two-arm outcome, parsed as a field value; `ownerWorker=0` is the lane the dial verified and the body ran on; `rounds=3` is the client's many-dispatch handle count; each round's `receivedNHex` equals the peer's `roundNHex` and the fixed round payload's hex (`pb1-round1`, `pb1-round2`, `pb1-round3`) byte-for-byte; the peer's `rounds=3` shows the same three payloads received and echoed; and `peerClosed=yes` is the peer's observation that the client disconnected after the body's exit — body exit means connection close on the done arm. A record carrying a `failure` field, `outcome` parsing as anything but `done`, `ownerWorker` other than `0`, a byte mismatch in any round, `rounds` other than 3, or a peer record that does not show the close after three rounds fails.

**Base observation and affirmative control:** at `6903deb`, the intended external boundary — dial born-pinned, run a body on the owner carrier, two-arm outcome — is genuinely absent under any name: a probe naming only `LeanIn.Runtime.connectPinned`, `LeanIn.Runtime.PinnedBodyExit`, and its `done`/`lost` constructors fails with unknown-identifier diagnostics for exactly those names, while `PinnedConn.serve` is private, `Conn.servePinned` deliberately refuses a connection constructed on a pinned owner route, and `PinnedClient.connect*` yields owner-gated handles with no body route. In the same run the unpinned `TC1` and pinned-handle `PH1` routes pass with the same fixture machinery, the affirmative controls that the record parsing and echo exchange work at that base.

**Why:** the done arm is only useful if the dial is born pinned on the verified owner lane, the handle survives many dispatches for the whole episode, and the route closes the connection when the body ends on its own — the consumer's "body ended, connection done" arm, distinguishable from a redial.

**Limits:** one episode, three rounds, one carrier; no off-owner attempt and no deadline dial; the peer is loopback only and no assertion reads a live clock; a watchdog bounds a hang and establishes neither timing nor causality.

## PB2 — a lost episode: the staged connection loss is the redial arm with its typed cause

**Actor:** the `tcpClient` executable in its `pinnedbodylost` mode, on the same scheduler and carrier shape as `PB1`, exchanging with one local Python loopback peer that completes exactly one echo round and then closes the socket (the staged loss is the peer's own scripted action, deterministic, not a race).

**When:** the caller invokes the mode once against the peer's ephemeral port; the driver dials `Runtime.connectPinned e addr 5000 body` from worker 0's lane, the body performs round 1 through `PinnedConn.send`/`PinnedConn.recv`, then its round-2 `PinnedConn.recv` observes the staged end of stream and the body returns its failure on the pinned `MonadExcept IO.Error` channel with a cause naming the read that observed the close.

**Then:** it prints exactly one client record line

```
tcpClient|pinnedbodylost|outcome=lost|ownerWorker=0|rounds=1|received1Hex=<hex of round 1 echo>|cause=pinnedbodylost: the round-2 read observed the peer's staged close after round 1
```

and exits 0, while the peer prints its own record line

```
peer|pinnedbodylost|rounds=1|round1Hex=<hex of round 1>|closedAfter=1
```

The shell parses both records' `key=value` fields separated by `|`, rejecting a field without that form, an empty or malformed key, and a repeated key; field order is not significant, and the detector binds each named field. It binds: `outcome=lost` is the lost arm, parsed as a field value; `cause` equals the driver's exact typed cause literal and names the round-2 read that observed the staged close; `rounds=1` on the client line is bound to the peer's `closedAfter=1`; `rounds=1` is the client's completed-round count; `ownerWorker=0` is the lane the dial verified; and `received1Hex` equals the peer's `round1Hex` and the fixed round-1 payload `pb2-round1`'s hex byte-for-byte. A record whose `outcome` parses as `done`, whose `cause` field is absent or does not name the staged read, whose `rounds` is not 1, or that carries a `failure` field fails.

**Base observation and affirmative control:** at `6903deb`, the intended external boundary is genuinely absent under any name for the same reason as `PB1` — the probe naming `LeanIn.Runtime.connectPinned` and `LeanIn.Runtime.PinnedBodyExit` fails with unknown-identifier diagnostics for exactly those names, `PinnedConn.serve` is private, `Conn.servePinned` refuses a born-pinned connection, and `PinnedClient.connect*` exposes no body route. The unpinned `TC1` and pinned-handle `PH1` routes pass in the same base run as the affirmative controls for the fixture and record parsing.

**Why:** the two-outcome distinction is the consumer's redial decision: the same route that reports `done` for a body that ended on its own must report `lost` with the typed cause when the connection dies under the body — never a boolean, never a swallowed failure.

**Limits:** the staged loss is a peer-side close, so the route's close-on-exit on the lost arm is client-side and this staging cannot observe it from the peer; the done arm's close is peer-observed in `PB1`, and the route closes unconditionally on both arms, so the lost arm's close is covered by that rule plus `PB1`'s symmetric observation rather than asserted here. No deadline dial, no timeout arm, no live-clock assertion.

## PB3 — a foreign firing identity is refused before any socket work or body run, with a same-run owner-lane control

**Actor:** the `tcpClient` executable in its `pinnedbodyrefuse` mode, on its own scheduler: executor `e` with one carrier, a distinct executor `foreignE` with one carrier; one local Python loopback peer fixture.

**When:** the caller invokes the mode once against the peer's ephemeral port; the driver first fires `Runtime.connectPinned e addr body` from `foreignE`'s worker-0 lane — the calling step's firing identity names a different executor than `e`, so the route refuses with the typed local `ConnectFailure` before any dial submission — then the same run's control fires `Runtime.connectPinned e addr controlBody` from `e`'s own worker-0 lane and completes one real echo episode (payload `pb-refuse-control`, 17 bytes). The refused call's body closure carries a counter it would leave at 1 if it ever ran (`bodyRuns`), placed through `Runtime.Pinned.placeOn 0 .strict`.

**Then:** it prints exactly one client record line

```
tcpClient|pinnedbodyrefuse|outcome=refused|refusalType=local|refusalDetail=Runtime.connectPinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership|bodyRuns=0|control=done|controlEcho=pb-refuse-control|controlEchoHex=<hex of "pb-refuse-control">
```

and exits 0, while the peer prints its own record line

```
peer|pinnedbodyrefuse|accepted=1|round1Hex=<hex of "pb-refuse-control">|peerClosed=yes
```

The shell parses both records' `key=value` fields separated by `|`, rejecting a field without that form, an empty or malformed key, and a repeated key; field order is not significant, and the detector binds each named field. It binds: `outcome=refused`; `refusalType=local` is the `ConnectFailure.local` arm, parsed as a field value; `refusalDetail` equals the route's exact cross-executor refusal literal above; `bodyRuns=0` shows the refused call's body never ran; `control=done` and `controlEcho=pb-refuse-control` bind the owner-lane control's completed episode; `controlEchoHex` equals the expected `pb-refuse-control` hex and the bytes of `controlEcho`. The peer's record is the same-run observation that the refused call added zero accepted connections while the control added the only one: `accepted=1`, `round1Hex` equal to the control payload hex and to the client's `controlEchoHex`, and `peerClosed=yes`. A record carrying a `failure` field, a `refusalDetail` that differs from the exact literal, `bodyRuns` other than 0, `outcome` other than `refused`, a peer `accepted` other than 1, or any hex mismatch fails. The in-mode control episode is the affirmative control for the refusal detector in the same run: the same mode, peer and record machinery complete a real episode, so the refusal finding is not a broken fixture.

**Base observation and affirmative control:** at `6903deb`, the intended external boundary — a public connect-and-run producer that verifies the calling step's firing identity and refuses a foreign executor before dial or body — is genuinely absent under any name: a probe naming only `LeanIn.Runtime.connectPinned` and `LeanIn.Runtime.PinnedBodyExit` with its `done`/`lost` constructors fails with unknown-identifier diagnostics for exactly those names; no public TCP entry verifies and refuses a foreign firing identity, `PinnedClient.connect*` yields owner-gated handles whose refusal is a handle-operation refusal (`PH1`'s `foreignError=io`), not a producer refusal, `Conn.servePinned` refuses born-pinned connections, `PinnedConn.serve` and `Pinned.run` are private, and a two-step composition cannot be assembled from public entries. No committed revision carries the route without its owner verification, so no assertion-level red is reconstructible; the base observation is the route's absence at `6903deb`, with no cut constructed. In the same run the unpinned `TC1` and pinned-handle `PH1` routes pass with the same fixture machinery, the affirmative controls that the record parsing and echo exchange work at that base.

**Why:** the producer's owner verification is the boundary that keeps a born-pinned dial off a foreign lane — including the same worker index of a different executor — and it must refuse typed, before any socket work or body run, exactly as `connectPipePinned` does.

**Limits:** one refusal shape (cross-executor, equal worker index); the absent-identity and unregistered-thread refusal arms are the same verification's other messages and are not separately staged; the control is one episode; no live-clock assertion; a watchdog bounds a hang only.

## PB4 — one reusable body closure across two episodes: staged lost, then done, state surviving

**Actor:** the `tcpClient` executable in its `pinnedbodyretry` mode, on its own scheduler (executor `e`, one carrier); one local Python loopback peer fixture serving both episodes in order.

**When:** the caller invokes the mode once against the peer's ephemeral port; the driver runs two episodes over one body closure closed over an `IO.Ref Nat` session counter, passed to every `Runtime.connectPinned` call, while an outer unpinned loop calls the producer once per episode. Episode 1 dials, the body reads its counter (`prev=0`, becomes 1), sends the state-derived payload `pb4-episode1`, receives its echo, then its second read observes the staged end of stream and returns the typed cause on the pinned channel — the loop records `lost` and calls the producer again with the same closure. Episode 2 dials, the body reads the surviving counter (`prev=1`, becomes 2), sends `pb4-episode2` — derived from the carried state — receives its echo, and returns `.ok`, ending the loop as `done`. The peer echoes one round on connection 1 and then closes it (the staged loss), and echoes one round on connection 2 and stays open until the client's episode-2 exit closes it.

**Then:** it prints exactly one client record line

```
tcpClient|pinnedbodyretry|episode1=lost|episode1Cause=pinnedbodyretry: the episode 1 second read observed the peer's staged close|episode1EchoHex=<hex of "pb4-episode1">|episode2=done|episode2ValueHex=<hex of "pb4-episode2">|episode2EchoHex=<hex of "pb4-episode2">|sessionState=2|episodes=2
```

and exits 0, while the peer prints its own record line

```
peer|pinnedbodyretry|conn1Rounds=1|conn1Round1Hex=<hex of "pb4-episode1">|conn1ClosedAfter=1|conn2Rounds=1|conn2Round1Hex=<hex of "pb4-episode2">|conn2PeerClosed=yes
```

The shell parses both records' `key=value` fields separated by `|`, rejecting a field without that form, an empty or malformed key, and a repeated key; field order is not significant, and the detector binds each named field. It binds: `episode1=lost` with `episode1Cause` equal to the exact literal above; `episode1EchoHex` equal to the expected `pb4-episode1` hex; `episode2=done` with `episode2ValueHex` and `episode2EchoHex` both equal to the expected `pb4-episode2` hex; `sessionState=2`; `episodes=2`. State survival is asserted through the payload, not through a count of words: `pb4-episode2` is derived from the counter the closure carried into episode 2 (a fresh closure would produce `pb4-episode1`), so the byte equality against the expected hex establishes that the same closure's session state survived across episodes and drove behavior on the wire. The peer's record binds the staged shape: connection 1 `conn1Rounds=1`, `conn1Round1Hex` equal to the `pb4-episode1` hex and the client's `episode1EchoHex`, and `conn1ClosedAfter=1`; connection 2 `conn2Rounds=1`, `conn2Round1Hex` equal to the `pb4-episode2` hex and the client's `episode2ValueHex`/`episode2EchoHex`, and `conn2PeerClosed=yes` (the route closed the connection when the body exited). A record carrying a `failure` field, any literal or hex mismatch, `sessionState` other than 2, or `episodes` other than 2 fails.

**Base observation and affirmative control:** at `6903deb`, the intended external boundary — a caller composing connect-and-run episodes over a reusable body closure through public `LeanIn.Runtime.connectPinned` — is genuinely absent under any name: the probe naming only `LeanIn.Runtime.connectPinned` and `LeanIn.Runtime.PinnedBodyExit` with its `done`/`lost` constructors fails with unknown-identifier diagnostics for exactly those names, no public entry composes a connect-and-run body episode, `PinnedClient.connect*` yields owner-gated handles with no body route, `Conn.servePinned` refuses a born-pinned connection, `PinnedConn.serve` and `Pinned.run` are private, and a two-step composition cannot be assembled from public entries. The composition boundary is consumer-side over the producer, so its base is `6903deb`, where the producer's absence is genuine and the assurance is the pinned green run on the final bytes. In the same run the unpinned `TC1` and pinned-handle `PH1` routes pass with the same fixture machinery, the affirmative controls that the record parsing and echo exchange work at that base.

**Why:** the consumer's reconnect composition is the binding requirement: outer unpinned retry loop, one producer call per episode, one reusable body closure whose closed-over session state survives across episodes and is observable in the second episode's traffic — `lost` then `done` through the same route and the same closure.

**Limits:** two episodes, one staged loss shape (peer-side close after one round, as `PB2`); the mode's own shape pre-check makes a non-staged outcome emit `failure=` rather than a misleading record; no backoff/timing assertion; no live-clock assertion.

## PRS1 — the raw pinned route's stop-raced receive settles data, end of stream, stop and error through the executable

**Actor:** the `tcpClient` executable in its `pinnedrecvstop` mode, on its own scheduler with one carrier per episode, exchanging with one local Python loopback peer over four sequential connections.

**When:** the caller invokes `tcpClient pinnedrecvstop <port>`. Before the episodes, the mode inspects `(PinnedConn.stream pc).recv?` at its declared type and records whether the field is `some` as `streamRecvSome`. It then runs four `Runtime.connectPinned` episodes, each body sending its trigger line first:

1. `pinnedrecv-data\n`: the peer replies with the fixed payload `prs1-data` as one write; the body parks in `PinnedConn.recv?` and the read completes with `some (some bytes)`.
2. `pinnedrecv-stop\n`: the body spawns a child whose first step can run only after the `recv?` step has registered its close settlement, submitted the read and parked; the driver stops the owner executor only after the child's arming signal, and the parked receive reports the outer-`none` stop outcome. The peer sends nothing and waits for the connection's end.
3. `pinnedrecv-eos\n`: the peer closes gracefully (`SHUT_WR` then close) with no payload, and the read completes with `some none`.
4. `pinnedrecv-err\n`: the peer sets `SO_LINGER` to `{1, 0}` and closes abortively with no data in flight; the read's `IO.Error` travels the pinned error channel, the body catches it with `Pinned.handle`, and returns its non-empty detail.

The mode prints one record line and exits 0; any non-conforming episode outcome prints a `failure=` record and exits 1.

**Then:** it prints exactly one record line

```
tcpClient|pinnedrecvstop|streamRecvSome=yes|dataOutcome=done|dataRecv=data|dataHex=<hex of "prs1-data">|stopOutcome=done|stopRecv=stop|stopArmed=yes|eosOutcome=done|eosRecv=eof|errOutcome=done|errCaught=yes|errDetail=<non-empty>|ownerWorker=0
```

and exits 0. The shell parses the record into named fields with the same `key=value` split the PB records use, rejecting a field without that form, an empty or malformed key, and a repeated key; field order is not significant, and the detector binds each named field: `streamRecvSome=yes` is the declared-type inspection of the `PinnedStream.recv?` field and its `PinnedConn.stream` wiring; `dataOutcome=done` and `dataRecv=data` bind episode 1's completed body and its `some (some bytes)` classification; `dataHex` is lowercase hex equal byte-for-byte to the fixed payload `prs1-data` that the peer sends only after `pinnedrecv-data\n`; `stopOutcome=done` and `stopRecv=stop` bind episode 2's body completing after the parked read's outer-`none` stop outcome, distinguished from `some none` and data; `stopArmed=yes` is the driver's observation of the body's arming signal before the executor stop; `eosOutcome=done` and `eosRecv=eof` bind episode 3's `some none` end of stream after the peer's graceful close; `errOutcome=done`, `errCaught=yes` and a non-empty `errDetail` bind episode 4's caught pinned-channel error and prove the catch completed the body rather than losing it; and `ownerWorker=0` is the dial's verified owner lane. The absence of a `failure=` field is asserted, so a record produced by any non-conforming episode shape fails the check.

**Base observation and affirmative control:** at `2383ea7`, the intended external boundary — a stop-raced receive on the raw `PinnedConn` route — is genuinely absent under any name: the archive's `TcpClient.lean` has no `pinnedrecvstop` mode, no declaration of `LeanIn.Runtime.PinnedConn.recv?` exists in `Net.lean`, and `Net.lean`'s `PinnedStream` omission docstring states that the pinned route offers no stop-raced read and that `PinnedConn.recvTimeout` races deadline against read only taking no stop handle. In the same base session, `PB1` runs green on the same binary as the affirmative control for the fixture, record parsing and exchange machinery, and `TC7` and `PS3` are the equivalent-boundary controls under other names: the unpinned `Tcp.Client.recv?` stop path and the pinned-client stream dictionary's `recv?` field exist at that revision. At `2383ea7`, invoking `pinnedrecvstop <port>` falls through to the default exchange mode, which takes the mode word as its port and the refusal is immediate; the check fails at its own exit/record assertion and no `tcpClient|pinnedrecvstop|` record is produced.

**Why:** a caller running a body on the raw pinned route needs a receive that races the read against the owner executor's close with the same outcome shapes as the unpinned stop-raced read — data and end of stream as read completions, outer `none` for the stop winner, and the read's failure on the pinned error channel — and the stream dictionary must carry the field.

**Loser classes:**

| Winner | Loser | Loser class |
| --- | --- | --- |
| Read completion (data or EOS) | the stop registration | retired by the completion's first-wins `commitStop`; a later close no longer settles this call |
| Stop (owner executor close) | the in-flight read | **abandoned-read caveat** (`Conn.recv?`'s class, `Net.lean:103-110`): the read stays in flight, later completes, and its bytes are consumed from the socket and dropped; the one-shot commit refuses the read's outcome |
| Close wins, read completes anyway | the read's result | read finishes its leaf, bytes consumed and discarded; the first-wins claim discards the result |

**Race-window invariant:** the stop arm drives park-then-close: the body spawns a child whose first step can run only after the `recv?` step has registered its close settlement, submitted the read and parked, and the driver stops the executor only after that arming signal. A lost-wake window — a close firing without taking the registration while the step is parked — would leave the body parked forever; the observable failure is the watchdog bounding the invocation, so the stop arm's watchdog-bounded completion is the liveness observation and `stopRecv=stop` is the settlement-correctness observation. The reverse interleaving, a stop already taken before `recv?` registers, is covered by the refused-registration-inline path and yields the same outer-`none` outcome; this fixture does not stage that path.

**Limits:** the stop arm's stop is the owner executor's close — the only stop the pinned route offers; the field shape carries no caller-supplied stop handle by construction (`Net.lean` `PinnedStream` docstring), so no caller-stop-handle arm exists to drive. The abandoned-read side is not peer-observable in this fixture: a stop winner's later-completing read consumes bytes nobody observes, and the peer cannot see the drop; the caveat's recording is verified by inspection of the `recv?` docstring and `Conn.recv?`'s (`Net.lean:~1028-1093`, `:103-110`), not by the executable. The stop arm's abandoned read is moot at the contract level because the episode's connection closes on the stop arm — the route closes the connection on body exit — while the read-layer re-issue rule is stated on PRS2, where a re-issued race lives. No live clock is read for any assertion; a watchdog bounds a hang and establishes neither timing nor causality, and the stop arm's completion within the watchdog is the lost-wake liveness observation, not a timing value. The error arm asserts the caught channel (`errCaught=yes`, non-empty `errDetail`, `done` not `lost`), not exact errno prose; the EOS arm's FIN and the error arm's `SO_LINGER`-0 RST are deterministic Linux-loopback peer actions with no data in flight. The near-miss self-test is synthetic, built from record syntax; loopback only; no real-network partition or OS-level timeout claim. The doc-echo surfaces (`Net.lean` `PinnedStream`/`PinnedBufReader` docstrings, `docs/interface.md:239` region, `docs/design/04-pinning.md:34`) are inspection anchors of the landed bytes, not executable assertions.

## PRS2 — the pinned route's two-arm race settles on the channel wake, the read completion, and across carriers through the executable

**Actor:** the `tcpClient` executable in its `pinnedrace2` mode, invoked as `tcpClient pinnedrace2 <port>` by the shell, against one local Python loopback peer fixture (the PB1/PRS1 idiom, ephemeral port).

**When:** the caller invokes `tcpClient pinnedrace2 <port>`. The mode runs three `Runtime.connectPinned` episodes, each body calling `Runtime.Pinned.race2` between the connection's raw read arm (`PinnedConn.recv`) and a channel-await arm, and each body sending its trigger line first:

1. `pinnedrace2-chan\n`: the peer sends nothing until it receives `pinnedrace2-chan-late\n`. The mode's producer actor, parked on the gate channel, is woken only after the channel arm has parked on its receive, and hands the fixed value `race2-chan` to the channel arm; the race settles on the channel arm (`.inr`). The body then sends `pinnedrace2-chan-late\n`; the peer answers with the fixed payload `race2-late` as one write, and the body awaits the read arm's own completion observer, whose bytes were consumed strictly after the race settled and discarded. The body's continuation counter stays at one.
2. `pinnedrace2-read\n`: the peer answers with the fixed payload `race2-read` as one write; the race settles on the read arm (`.inl`). No producer runs in this episode, and the body's pre-check asserts the channel arm's completion marker stayed false (parked).
3. `pinnedrace2-cross\n`: a two-carrier executor whose owner is worker 0, with the channel producer pushed to worker 1 through the gate and value channels. The peer sends nothing until it receives `pinnedrace2-cross-late\n`; the wake crosses carriers, the race settles on the channel arm (`.inr`), the body sends the late trigger, the peer answers with `race2-cross-late` as one write, and the loser read completes on those bytes and is discarded; the continuation counter remains one.

The mode prints one record line and exits 0; any non-conforming episode outcome prints a per-arm `failure=` record and exits 1.

**Then:** it prints exactly one record line

```
tcpClient|pinnedrace2|ownerWorker=0|chanOutcome=done|chanWinner=inr|chanValue=race2-chan|chanLoser=completed|chanLateHex=<hex of "race2-late">|chanSettlements=1|readOutcome=done|readWinner=inl|readHex=<hex of "race2-read">|readLoser=parked|readSettlements=1|crossOutcome=done|crossWinner=inr|crossValue=race2-cross|crossLateHex=<hex of "race2-cross-late">|crossOwnerWorker=0|crossProducerWorker=1|crossed=yes|crossSettlements=1
```

and exits 0. The shell parses the record with the same `key=value` split as the PB records, rejecting a field without that form, an empty or malformed key, and a repeated key; field order is not significant, and each named field is bound:

| Field | Binding |
| --- | --- |
| `ownerWorker=0` | the dial's verified owner lane for episodes 1 and 2; the race's own step runs on the owner lane and `Pinned.spawn`'s guard refuses otherwise |
| `chanOutcome=done` | episode 1's body completed after the race settled and the loser observation finished |
| `chanWinner=inr` | episode 1's race result names the channel arm — the sum discriminator itself, not a prose label |
| `chanValue=race2-chan` | byte-for-byte the fixed value `race2ChanValue` the producer sends only after the gate fires, which fires only from the signaller child whose first step can run only after the channel arm parked on its receive — so the bytes can only be the channel arm's wake |
| `chanLoser=completed` | episode 1's read arm is a **mid-completion loser**: the read completed after the race had already settled on the channel, observed through the arm's own completion observer resolving the loser cell |
| `chanLateHex=<hex>` | lowercase hex equal to the fixture payload `race2-late`'s hex; the peer sends those bytes only after receiving `pinnedrace2-chan-late\n`, which the body sends only after the race settled `.inr` — the loser read consumed peer bytes strictly after the settlement and bound them to its own observation, the abandoned-read caveat's executable teeth |
| `chanSettlements=1` | the body's continuation counter (re-read after the loser completed): the race settled the body exactly once although the loser read completed afterwards; the first-wins claim refused the loser's result |
| `readOutcome=done` / `readWinner=inl` / `readHex=<hex of "race2-read">` | episode 2: the read arm wins with byte-for-byte the payload the peer sends only after `pinnedrace2-read\n` |
| `readLoser=parked` | episode 2's channel arm is a **parked loser**: no producer runs, and the body's pre-check asserts the channel arm's completion marker stayed false; a completion emits a `failure=` record and exits 1 |
| `readSettlements=1` | exactly-once in the single-carrier read-win interleaving |
| `crossOutcome=done` / `crossWinner=inr` / `crossValue=race2-cross` / `crossLateHex=<hex of "race2-cross-late">` | episode 3's two-carrier outcome, winner and late loser bytes, all bound to episode 3's own fixtures |
| `crossOwnerWorker=0` | episode 3's owner lane on its two-carrier executor: the race's own step stayed on the owner lane across carriers |
| `crossProducerWorker=1` | the producer actor's measured carrier (`IO.getTID` matched against the carriers' loop observations): the wake genuinely crossed carriers, the producer parked and sent from worker 1 while the race settled on worker 0 |
| `crossed=yes` | the cross-carrier relation derived from the measured producer lane, bound jointly with `crossProducerWorker=1` so a mode computing it inconsistently fails the record |
| `crossSettlements=1` | exactly-once when the race window is driven across two carriers |
| absence: no `failure=` field | the per-arm pre-checks convert any non-conforming episode outcome into `failure=` + exit 1, which this assertion rejects |

**Exactly once across carriers:** episode 3's race registers one closed item on the owner executor and both arm handlers commit through the same first-wins registration, so exactly one continuation fires even though the wake is produced from another carrier and the loser read completes afterwards on the owner lane. `crossSettlements=1`, `crossProducerWorker=1` and `crossed=yes` are asserted jointly: a race that woke twice, settled on the wrong carrier, or reported the crossing inconsistently fails the record, and any refusal from the arm placement surfaces as a `failure=` record.

**Loser classes:**

| Race settles on | Read arm (`PinnedConn.recv`) | Channel arm (channel await) |
| --- | --- | --- |
| Channel wake wins (`inr`; episodes 1 and 3) | **mid-completion loser**: the parked read completes after the race settled; its bytes (`race2-late` / `race2-cross-late`) are consumed and delivered to the loser's own cell, never through the race result — the **abandoned-read caveat** applies; the first-wins claim discards the result and `chanSettlements`/`crossSettlements` stays 1 | **winner**: the wake delivers `race2-chan` / `race2-cross` through `.inr` |
| Read completion wins (`inl`; episode 2) | **winner**: the read bytes travel through `.inl` | **parked loser**: stays parked on its channel receive with no producer running; the race withdraws no registration, so it settles later only via its own operation's path — a channel value through the wake's own retry, or a close through the owner-keyed close hook (`Task/Sync.lean:693-724` settlement shape); the body discards the arm |

What the executable observes for the parked loser is that the arm stayed parked through the body's completion (`readLoser=parked` plus the mode's completion-marker pre-check), not the later settlement itself (see Limits).

**Abandoned-read re-issue on one connection.** A raw read on one connection occupies a single native read slot, while raw registrations themselves stay ticketed in the context's registry and never replace one another. Because the race withdraws no arm, the loser's registration remains live:

- **What a late frame completes.** Without a newer read admitted on the connection, the losing read stays the current ticket: when bytes, end of stream or a socket error next arrive, they complete that read and its outcome is discarded — the consumed-and-dropped caveat. A queued socket-error event closes the connection even when its ticket was already superseded.
- **Re-issuing the race.** Re-issuing the race with a fresh connection read arm while a loser is still parked is allowed, but the fresh read admitted on the connection retickets its single read slot to itself: bytes, end of stream and socket errors arriving from then on are delivered to the newest read, and the earlier parked read never completes. A fresh plain read on the same connection has the same effect.
- **No withdrawal, accumulated registrations.** This route has no withdrawal verb: a loser whose registration is never withdrawn stays in the registry until the connection closes, and repeated un-withdrawn losers accumulate in the context's overflow pool (4096 entries), whose entries are released only when the connection closes.

**Base observation and affirmative control:** at `2383ea7`, the intended external boundary — a first-wins two-arm race on the pinned owner-lane route — is genuinely absent under any name: the archive's `TcpClient.lean` has no `pinnedrace2` mode and no dispatch entry for it, and a source probe naming `LeanIn.Runtime.Pinned.race2` fails with unknown-identifier diagnostics. The equivalent exposure under other names exists only on the unpinned/shared side (`LeanIn/Task/Basic.lean:1858` `Task.select` with the `LeanIn/Task/Select.lean` macro, and `LeanIn/Runtime/VM.lean:122-127` `selectRaw`); base `Net.lean`'s `Pinned` namespace offers `spawn`/`await`/`awaitShared`/`cancel`/`placeOn`/`sleep`, each of which awaits exactly one computation, and `LeanIn/Net/Tcp.lean`'s private `select` is the pinned-client's slot-read helper racing one read's readiness against stop and deadline, not a two-arm race over two arms. In that base session `PB1` runs green on the same binary as the affirmative control for the fixture, record parsing and echo exchange machinery, and `PB3` is the owner-lane-refusal equivalent-boundary control under another name; on the worktree green run `PRS1` runs in the same invocation beside `PRS2`. At base, `pinnedrace2 <port>` falls through to the default exchange mode, so the invocation fails fast with a client error rather than a `tcpClient|pinnedrace2|` record, and `PRS2` fails at its own exit-and-record assertion (never a watchdog setup error or a scaffolding failure).

**Race-window invariant:** both arms are spawned (their first steps enqueued) and their arm bodies are placed on the owner's pinned lane before the race registers and parks; both arm cells are stateful and observed with `Task.Join.onReady`, so a completion landing in the arm-to-park window is either seen immediately or registered on the cell rather than lost. The race's own closed item is armed through `env.onStopItem` before the step can park, and both join handlers commit through `env.commitStop` against that one shared first-wins registration, so exactly one continuation fires on any interleaving. At the fixture, the gate ordering pins arm-before-settle deterministically: the signaller child's first step can run only after the channel arm parked, and the peer's late bytes are sent only after the race settled. A lost-wake window or a double settlement surfaces as a `failure=` record or a settlements field other than 1; a hang surfaces as the watchdog, so the watchdog-bounded completion is the liveness observation and the winners/settlements fields are the settlement-correctness observations. The invariants themselves are inspection anchors of `Net.lean:1018-1052` plus the landed docstring; the executable pins their observable consequences.

**Why:** a caller racing a pinned read against a channel wake needs exactly one settlement on the owner lane, with the losing arm left uncancelled and its late bytes discarded rather than delivered through the race result — and the same guarantee must hold when the wake arrives from another carrier.

**Limits:**

- The parked channel loser's later settlement (a value arriving after the race settled, or the owner-keyed close hook settling `.closed` at episode teardown) is exercised but not observed as an assertion: episode 2 runs no producer, and the arm's teardown settlement is not staged with its own record field. The class is pinned by `readLoser=parked`, the mode's completion-marker pre-check, and the unwithdrawn-registration design at `Net.lean:1018-1052`, not by a second observable.
- The abandoned-read drop is not peer-observable as dropped: the peer sees its late bytes consumed, and "discarded by the claim" is observed through the settlements counters and the loser hex binding (the bytes reached the loser's cell, not the race result), not through a peer-side absence.
- No live clock for any assertion; a watchdog bounds a hang and establishes neither timing nor causality.
- The arm-first-step steal that the arms' `placeOn` owner-lane placement guards against is a scheduler property the fixture cannot force deterministically; the record pins the observed lanes (`ownerWorker`, `crossOwnerWorker`, `crossProducerWorker`, `crossed`), not the steal itself.
- The gate ordering and the loser-after-settlement ordering are the mode's and the fixture's own choreography; they pin the ordering the episode drives, and do not establish that every interleaving is covered — the interleaving coverage claim rests on the stateful-cell/first-wins design, inspected, not executed.
- Loopback only; no real-network partition or OS-level timeout claim. The near-miss self-test is synthetic, built from record syntax.

## Running

```
nix develop -c lake build tcpClient
nix develop -c bash tests/tcp-client-contract.sh TC1 TC2 TC3 TC4 TC5 TC6 TC7 TC8 TC9
nix develop -c bash tests/tcp-client-contract.sh PH1
nix develop -c bash tests/tcp-client-contract.sh PH2
nix develop -c bash tests/tcp-client-contract.sh PH3
nix develop -c bash tests/tcp-client-contract.sh PH4
nix develop -c bash tests/tcp-client-contract.sh PHC1
nix develop -c bash tests/tcp-client-contract.sh PHC2
nix develop -c bash tests/tcp-client-contract.sh PS1
nix develop -c bash tests/tcp-client-contract.sh PS2
nix develop -c bash tests/tcp-client-contract.sh PS3
nix develop -c bash tests/tcp-client-contract.sh PB1
nix develop -c bash tests/tcp-client-contract.sh PB2
nix develop -c bash tests/tcp-client-contract.sh PB3
nix develop -c bash tests/tcp-client-contract.sh PB4
nix develop -c bash tests/tcp-client-contract.sh PRS1
nix develop -c bash tests/tcp-client-contract.sh PRS2
```

The checks run on Linux loopback. They observe the public executable's stdout and exit status; they do not observe libuv internals, and they do not establish behavior under a real network partition or an OS-level connect timeout.

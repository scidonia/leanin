# TCP client contract

The public executable is `tcpClient`. These checks use local Python fixtures; no external network is involved. The executable is built separately with `nix develop -c lake build tcpClient`.

Scenario IDs follow the transport plan's `T` numbers: `TC1` is T1, and the new scenarios are `TC4`–`TC8` for T2–T6. `TC9` covers a pooled client's need for a loop that outlives one operation. `PH1`–`PH4` are the pinned-host scenarios, driven like `TC1`–`TC8` and numbered outside the `T` series. The fixture never reads a live clock for an assertion; a watchdog bounds a hang, and the typed connect result names the path that completed.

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

## Running

```
nix develop -c lake build tcpClient
nix develop -c bash tests/tcp-client-contract.sh TC1 TC2 TC3 TC4 TC5 TC6 TC7 TC8 TC9
nix develop -c bash tests/tcp-client-contract.sh PH1
nix develop -c bash tests/tcp-client-contract.sh PH2
nix develop -c bash tests/tcp-client-contract.sh PH3
nix develop -c bash tests/tcp-client-contract.sh PH4
```

The checks run on Linux loopback. They observe the public executable's stdout and exit status; they do not observe libuv internals, and they do not establish behavior under a real network partition or an OS-level connect timeout.

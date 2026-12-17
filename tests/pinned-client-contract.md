# Pinned client contract

The client under test is `LeanIn.Net.Tcp.PinnedClient`, a distinct owner-only handle over one ticketed runtime connection. Every scenario drives its public operations — `connect`, `recv`, `send`, `sendAll`, `close` — from a temporary downstream Lean caller that imports `LeanIn.Net.Tcp` and uses only public carrier and executor entries (`Runtime.withCarrierLoop`, `Runtime.runOn`, `Sched.Executor.new`, `Runtime.startCarriers`, `Runtime.fired`, `Sched.Executor.pushPinnedRaw`). Peers are local Python fixtures; no external network is involved. The caller is built separately with `nix develop -c lake build tcpClient`. The supported async route is public `LeanIn.Async.awaitOp`, the lowering an async machine's `await` uses: it supplies the unbound `Task.Ctx`, and `PC3U` is the one scenario that reaches a `PinnedClient` operation through it.

Run one scenario with `nix develop -c bash tests/pinned-client-contract.sh PC1` (likewise `PC2`, `PC3R`, `PC3S`, `PC3A`, `PC3C`, `PC3X`, `PC3U`, `PC4D`, `PC4W`, `PC4C`, `PC4L`, `PC5`, `PC6s`, `PC6d`, `PC7`), from the repository root. Exit 2 is setup: the build, the temporary caller's compile or link, a peer that does not report its port, an absent or malformed record, or a driver that does not complete. Exit 1 is the scenario's own `Then`. A watchdog only bounds the invocation; it is not an assertion.

## The fixture

The shell fixture compiles one temporary caller with `lake env lean --stdin -c` and links it against the `tcpClient` build's response file after removing that executable's own root object, so the caller runs against the library built from this tree. The caller prints one structured `ID|...|field=value` record and exits 0; the shell parses named fields with one detector and owns every assertion. A peer writes its own record and a completion marker under the fixture's trap-cleaned temporary directory.

Ordering that must follow an operation result is carried by a named FIFO the caller writes after that result; ordering between carriers is carried by one-shot mutex and condition-variable gates the fixture opens at the prescribed point. For `PC6s` and `PC6d` the peer stays silent through the first receive result, writes its one byte `0xA5` only after the caller's gate, and acknowledges the completed `sendall` attempt on a second named FIFO that the caller reads before its follow-up receive and close; a failed write closes the peer's write direction before that acknowledgement, so the follow-up settles to its public result and the scenario's own `Then` fails on the recorded peer write rather than on a watchdog. For `PC2`, `PC3C` and `PC5`, a peer that expects a fixed-length request reads up to that many bytes under a bound; a short or absent request is retained as the peer's observed request (a partial value, or `-` for none) and the peer sends its fixed or echo reply anyway, so the caller's receive still completes and the shell's literal request assertion fails the scenario's own `Then` rather than a setup check. The peer's socket bound limits only fixture progress: no assertion reads elapsed time, and no scenario reaches a live clock, an external network or a language model. Genuine harness or peer-creation failures and malformed records remain setup errors.

For `PC3U` the peer reads the literal marker once, opens its acknowledgement FIFO only after that read, and keeps counting the same literal through the connection's end; its partial, EOF or bounded-timeout reads are recorded Then outcomes, and a missing acknowledgement or a failed peer read fails the Then rather than a setup check. For `PC3X` the peer also opens a separate loopback detector-control connection, reads exactly the literal `foreign-marker` from it, and writes the control result before acknowledging; the caller's read of that acknowledgement releases the foreign call, so the control is positive before the subject stream is evaluated. The owner route is the executor's worker `0`; a foreign caller is that executor's worker `1`, except in `PC3X`, where it is worker `0` of a second live executor. A worker's local route is the LIFO slot, so when a scenario queues two operations before awaiting either, the later queue is served first; a scenario that needs the close to lead therefore enqueues the other operation first.

## PC1 — a consumer can hold the handle and cannot construct or deconstruct it

**Actor:** a downstream Lean module author.

**Boundary:** ordinary public-module source submitted to the Lean compiler, importing `LeanIn.Net.Tcp`.

**When:** three separate modules are compiled: one that receives a `PinnedClient` value and passes it to the public operations, one that constructs the handle from its fields, and one that pattern-matches the handle to read those fields (`match pc with | ⟨_, owner, _⟩ => owner`).

**Then:** the consumer module compiles with status zero, and both other modules fail with a diagnostic naming the unavailable representation — an unknown constructor or state type, an invalid structure literal, or a value that is not an inductive type for the constructor pattern. The positive compile is the affirmative control for the compiler detector, so an unrelated import or type error does not satisfy the negative assertions.

**Why:** the handle is a token for one connection's identity and lifecycle; a consumer that could rebuild it could fabricate an owner or reach the mutable state the operations guard.

**Limits:** this is compile-boundary evidence for representation hiding only. It says nothing about runtime ownership, which `PC2`, `PC3R`–`PC3X` and `PC4D`–`PC4L` carry.

## PC2 — the owner can connect and use the returned handle

**Actor:** a downstream Lean caller on its owning carrier loop.

**Boundary:** public `PinnedClient.connect`, then public `send` and `recv` on the returned handle, through `Runtime.withCarrierLoop` and `Runtime.runOn`.

**When:** it connects to a loopback echo peer, sends `probe`, releases the peer's gate after the send result, and reads the reply.

**Then:** the caller record has `connect = ok`, `send = ok`, and `received = echo:probe`; the peer record has the same connection key, `request = probe`, and `response = echo:probe`. The relation binds this handle's request to the echo of its own accepted connection.

**Why:** a pinned connect that captured the wrong owner, or did not publish the connection's delivery route before returning, fails here at the first public operation.

**Limits:** it establishes owner-connect usability and the request/response relation, not waiter registration, native-context choice, wake composition, route-before-return ordering or the owner-key comparison.

## PC3R — a foreign receive is refused and the owner still receives

**Actor:** a second carrier (worker 1) using a handle its owner (worker 0) opened, with the owner's own later receive as the positive control.

**Boundary:** public `PinnedClient.recv` called from the foreign carrier, beside the owner's public receive on the same handle.

**When:** one live handle exists; the foreign carrier calls `recv`; after that call's own result the peer's gate is released and the owner calls `recv`.

**Then:** the foreign call's own result is exactly `LeanIn.Net.Error.io` carrying `PinnedClient.recv: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane`, the peer records `sent = recv-control`, and the owner receives that same payload from the same connection.

**Why:** an operation from a non-owner must refuse before socket work, and the refusal must not damage the connection the owner still uses.

## PC3S — a foreign send is refused; the owner's own write is the detector's control

**Actor:** the same two carriers, plus the owner's separate control connection.

**Boundary:** public `PinnedClient.send` from the foreign carrier with `foreign-marker`, and the owner's public `send` of the same marker on its own connection.

**When:** the owner first sends `foreign-marker` once on its own connection and closes it; the subject handle is then opened and the foreign carrier sends the same marker on it.

**Then:** the foreign call's own result is the exact `.io` refusal; the owner's affirmative control `send` and `close` on its own connection both return `.ok`; the peer's control-connection byte record contains `foreign-marker` exactly once, and the subject connection's byte record contains no `foreign-marker`. The same literal-marker detector reads both records in one invocation, so a detector that cannot see the affirmative control cannot pass the absence assertion.

**Why:** a refusal returned after the bytes were submitted would leave a foreign write on the owner's stream; the control proves the detector can see that write where it is legitimate.

## PC3A — a foreign `sendAll` is refused with the same owner control

**Actor, boundary and then:** as `PC3S`, with both the control and the foreign attempt issued through public `sendAll` of two buffers whose concatenation is `foreign-marker`; the owner's affirmative control `sendAll` and `close` both return `.ok`, and the peer's per-connection records are read with the same marker detector.

**Why:** `sendAll` shares the write direction with `send`, so its foreign refusal must be the same typed outcome and must not leave the concatenated buffers on the owner's connection.

## PC3C — a foreign close is refused and the owner still exchanges and closes

**Actor:** the same two carriers, with a loopback request/response peer.

**Boundary:** public `PinnedClient.close` from the foreign carrier, then the owner's public `send`, `recv` and `close` on the same handle.

**When:** the foreign carrier calls `close` on the owner's handle; then the owner sends `req`, reads the peer's reply, and closes.

**Then:** the foreign close's own result is the exact `.io` refusal; the peer records `request = req` and `response = reply:req`; and the owner's exchange on the same handle is `send = ok`, `received = reply:req` (the peer's response), and `close = ok`.

**Why:** a foreign close that retired the connection would break the owner's still-live handle; the refusal must leave the lifecycle untouched.

## PC3X — the same worker index of another live executor is foreign

**Actor:** a downstream caller keeping two independent one-carrier executors alive. The first executor's worker 0 opens the handle and publishes only the opaque value through a synchronized cell; the second executor's worker 0 reads it and calls public `PinnedClient.send` while the first connection and both carriers remain live.

**Boundary:** public `PinnedClient.send` from the second executor at worker 0, with the first executor's owner sending its control marker and an explicit end marker afterwards, plus a separate loopback detector-control connection that carries the exact `foreign-marker\n` literal.

**When:** the owner publishes the handle; the fixture has sent exactly `foreign-marker` on the separate detector-control connection and the peer acknowledges the positive result of the one marker detector applied to that stream; then the foreign executor sends `foreign-marker`; then the owner sends `owner-control` and `end` on its own handle and closes it.

**Then:** the foreign send's own result is the exact `.io` refusal; the owner's control send, end-marker send and close on its own handle all return `.ok`; the subject connection's peer, reading lines under a bound, reports `ownerControlSeen = true`, `endSeen = true` (from its actual end-marker line, not from EOF) and `foreignMarkerSeen = false`; and the separate detector-control record reports `foreignMarkerControlSeen = true`. The same detector, `contains_foreign_marker(lines) := b"foreign-marker" in lines`, reads each stream's lines independently, and the streams are never merged. The positive control must be acknowledged before the foreign call is released and before the subject absence is read; a missing or false control is a setup failure, not a scenario outcome.

**Why:** a worker index alone is not an identity: worker 0 of a second executor must not pass an owner check that only compares indexes. The control shows the same detector does see the exact literal where it is present, so the subject's absence is evidence rather than an assertion by a detector that cannot fire.

## PC3U — an unbound async caller is refused and the owner's single marker is unchanged

**Actor:** a downstream Lean async caller holding a handle that public `PinnedClient.connect` opened on its owning carrier.

**Boundary:** public `LeanIn.Async.awaitOp` awaiting one public `PinnedClient.send` — the lowering an async machine's `await` uses, which supplies the unbound `Task.Ctx` without the caller constructing a context, mutating one, or inspecting the handle.

**When:** the owner first sends the literal `unbound-marker` once on the connection; the peer reads it, reports `markerCountBefore`, and opens its acknowledgement FIFO only after that read. After the acknowledgement the caller awaits one public `PinnedClient.send` of the same literal through `LeanIn.Async.awaitOp`, and then the owner closes.

**Then:** the awaited send's own result is exactly `LeanIn.Net.Error.io` carrying `PinnedClient.send: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane`; the owner's send and close results are both `.ok`; the caller record's input literal equals the marker the peer counted; and the peer reports `markerCountBefore = 1` and `markerCountAfter = 1`, so the bytes present before the unbound call are the same bytes after it.

**Why:** a supported async route reaches a genuinely unbound step through the public lowering, and it must be refused as an owner violation before any socket work rather than falling back to the default route.

**Limits:** this is the unbound branch of the owner guard through the public async lowering; the foreign worker and foreign executor identities are `PC3R`–`PC3X`.

## PC4D — one read and one write may be active together; a second read is `.busy`

**Actor:** the owning downstream caller on one handle.

**Boundary:** public `recv`, a second public `recv`, and public `send`.

**When:** the peer withholds bytes; the first receive has acquired admission and parked; a second receive is called; then a public send; then the fixture opens the peer's gate. The peer sends its fixed `reply:duplex-check` regardless of the request bytes it has seen, so the parked read completes even when the send was refused; after replying it drains the connection to EOF and records the bytes it received.

**Then:** `secondRead = busy`, `send = ok`, the peer's `request = duplex-check` and `response = reply:duplex-check`, and the handle's `received = peer.response = reply:duplex-check`. The parked read is the one that receives the peer's response.

**Why:** a second read must be refused in its own direction without blocking the write direction, and the admitted read must still deliver the response.

**Limits:** the peer records the request by draining after it has replied, so `request` is the client's bytes observed after the response rather than an input the peer used to produce it; the scenario asserts the request and response literals and `received = peer.response`.

## PC4W — a second write while one is parked is `.busy`

**Actor:** the owning downstream caller on one handle.

**Boundary:** public `sendAll` of a 16 MiB payload and a second public `send`.

**When:** the peer does not read; the 16 MiB write has been submitted and is parked; a second `send` is called; then the peer's gate is released and the first write completes.

**Then:** `secondSend = busy` and `firstWrite = ok`. The `sendAll` shares the write direction with `send`, so the second call must be refused in that direction while the first remains pending.

**Limits:** if the 16 MiB write completed before the second call the fixture reports a setup failure rather than a result; the scenario never treats an unparked first write as evidence.

## PC4C — three closes elect one leader and a released handle is `.closed`

**Actor:** the owning downstream caller, following the existing three-close driver shape.

**Boundary:** three public `close` calls started on one connected handle before any is awaited, then a public `send` after they settle.

**When:** the three closes are queued on the owner's route before the first is awaited; the first becomes the elected leader and parks for the native close acknowledgement; the others join its result. After they settle a new send is called.

**Then:** each close's own parsed result is `.ok`, and the new send is `.closed`.

**Why:** one close leader owns the native release; joiners must receive the leader's result rather than reporting their own failure, and once native release has published the terminal state only `.closed` is left.

## PC4L — the closing window is `.busy` and the released handle is `.closed`

**Actor:** the owning downstream caller on one handle.

**Boundary:** public `close` and public `send` queued on the same owner route before either is awaited, then a public `send` after close returns.

**When:** the send is enqueued first and the close second, so the local route serves the close first; it becomes the leader, marks the state closing, and parks for the native acknowledgement. The queued send then reaches public admission while that acknowledgement is pending. After the close returns, a further send is called.

**Then:** `close = ok`, `duringClose = busy`, and `afterRelease = closed`. The `.busy` is the closing-window admission result; the `.closed` is the terminal state the native release published; the two are distinct.

**Why:** `.busy` and `.closed` mean different things to a consumer — an operation refused while the close is in flight may be retried against a handle that is not yet released, while a terminal refusal never becomes usable again.

**Limits:** the gate is the ordered owner-lane queue ahead of native polling, not peer timing; no elapsed time is read. No settlement is asserted for an operation already parked when the loop stops.

## PC5 — two live handles on one owner keep their own connection and lifecycle

**Actor:** one downstream caller on a single owning carrier, with two separately identified loopback peers.

**Boundary:** two public `PinnedClient` handles, a public send and receive on each while both are live.

**When:** it opens both handles, sends `one` and `two`, starts the first handle's receive (signalling only after that read has parked), starts the second handle's receive, then releases both peers and reads both results.

**Then:** both send results are `.ok`; the first handle's request is `one`, the first peer's `request = one` and `response = reply:one`, and `client1.received = peer1.response`; the second handle's request is `two`, the second peer's `request = two` and `response = reply:two`, and `client2.received = peer2.response`. The two peers are distinct, and each response belongs to its own peer's request.

**Why:** a lifecycle state shared between handles would make one handle's parked read refuse the other's live read, and a delivery route shared between handles would cross-deliver the payloads.

## PC6s — a caller stop keeps the read's outcome for the next receive

**Actor:** the owning downstream caller on the handle's single carrier, driving the public `Transport` dictionary through a handle obtained only by public `LeanIn.Net.Tcp.PinnedClient.connect`.

**Boundary:** public `PinnedClient.connect` to the peer's loopback `SocketAddress`, then public `Transport.recv?` through `LeanIn.Net.Tcp.PinnedClient.transport`, over that real loopback connection whose scripted peer stays silent until the caller releases it.

**When:** the owner calls the public `Transport.recv?` once, with a `Task.Task Unit` stop handle whose `Task.Join` was resolved before the call, and no deadline.

**Then:** the first result is exactly outer `none` (`.ok none`). As the public observation of the state that one call left — not a second `When` — the fixture releases the peer, which writes the single byte `0xA5`. The caller reads the peer's write acknowledgement, which the peer opens only after its `sendall` attempt completes, before its follow-up receive and before closing; then it queries the same dictionary with a second `Transport.recv?` whose `Task.Join` remains unresolved and which has no deadline. The peer records its actual `sendall` result and the byte it sent. The peer write is required to succeed (`peerWrite = ok`), and the scenario's one parsed matcher accepts the later result only as `.ok (some (some receivedPayload))` and requires `receivedPayload` to equal the peer's recorded `sentPayload`; on the green tree it holds with that one byte. A post-gate `sendall` error is recorded and fails the `Then`; the peer shuts its write direction down before the acknowledgement, so the follow-up settles to its public result rather than parking into a watchdog.

**Why:** a caller stop retires only the caller's non-consuming readiness wait; the read underneath keeps running, and the bytes it produces must remain available unchanged to the next receive.

**Limits:** the public socket scenario demonstrates that the exact peer bytes remain available after the stop. With the peer intentionally silent until after the first result, a public observation cannot distinguish the original native read continuing from a later read of the same kernel-buffered bytes, so it is not claimed to prove which OS read delivered the payload. The no-native-read-cancellation part is checked against the source path: `readOnce` is an independent spawned child and neither the stop nor the deadline is passed to it or used to cancel it.

## PC6d — a caller deadline keeps the read's outcome for the next receive

**Actor:** the same owning caller on one carrier, with a handle obtained only by public `PinnedClient.connect`, a fresh `Runtime.HarnessClock`, and a same-carrier clock adapter.

**Boundary:** public `PinnedClient.connect` to the peer's loopback `SocketAddress`, then public `Transport.recv?` through `PinnedClient.transport` on the real loopback connection described for `PC6s`, with the caller's own virtual clock installed.

**When:** the owner calls the public `Transport.recv?` once, with a `Task.Task Unit` stop handle whose `Task.Join` remains unresolved and a 1 ms virtual deadline. The adapter signals its queued driver immediately before delegating the expiry `sleep` to `HarnessClock.clock`; because the driver runs on that single carrier, it advances the harness clock only after the delegated sleep has armed and yielded. Nothing reads a live clock or asserts elapsed time.

**Then:** the first result is exactly `.error .deadline`. As the public observation of the state that one call left — not a second `When` — the fixture releases the peer, which writes the single byte `0xA5`. The caller reads the peer's write acknowledgement, opened only after the `sendall` attempt, before its follow-up receive and before closing; then it queries the same dictionary with a second `Transport.recv?` and no deadline. The peer records its actual `sendall` result and the byte it sent. The peer write is required to succeed (`peerWrite = ok`), and the same single parsed matcher accepts the later result only as `.ok (some (some receivedPayload))` with `receivedPayload` equal to the peer's recorded `sentPayload`. A post-gate `sendall` error is recorded and fails the `Then`; the peer shuts its write direction down before the acknowledgement, so the follow-up settles to its public result rather than parking into a watchdog.

**Why:** an expired caller deadline retires only that wait; the native read is not cancelled and the bytes stay for the next receive.

**Limits:** as `PC6s`: the public payload does not establish which OS read delivered it, and native-read continuity is source evidence.

## PC7 — a released handle refuses a new operation as `.closed`

**Actor:** the owning downstream caller with one handle and a loopback peer.

**Boundary:** public `close`, then public `recv` on the same handle after native release.

**When:** the handle is connected, closed successfully, and then a receive is called.

**Then:** `close = ok` and `afterClose = closed`.

**Why:** the post-stop claim is narrow — only a released handle refusing new operations is promised; no settlement is asserted for an operation already parked when the loop stops, and the closing window is `PC4L`'s.

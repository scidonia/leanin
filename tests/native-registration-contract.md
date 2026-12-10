# Native registration, stale handles and owner safety

A context handle must name the context it was created for and nothing else. A call through a released
handle must be inert: it must not register raw state, read or consume a completion, drive or wake a loop,
start or stop a listener, connect, read, write, close, resolve or report metadata in whichever context
next occupies the freed storage. A raw ticket must follow its own registration, so a stale completion or
withdrawal cannot claim a same-key replacement. Owner teardown must refuse a caller that does not own the
context and must wait for admitted uses before releasing storage.

This contract pins those promises at the shim's exported C ABI (`c/netuv.c`) and, for the owner-safety
selectors, at the public `CarrierLoop` / `npUvRunNowait` boundary. Each scenario performs one external
action and asserts on parsed fields; a same-run positive control exercises the very detector the
assertion depends on.

Command: `nix develop -c bash tests/native-registration-contract.sh <selector>`. The C scenarios build a
temporary Lean-generated client that links the shim archive and drives the real `np_uv_ctx_*` /
`np_ctx_raw_*` exports; the owner-safety scenarios run the existing `controls` executable under
`--native-owner-safety`. No external service, model, live clock, signal, DNS lookup or filesystem fixture
takes part: loopback peers are created in the process, the resolver is a deterministic link-time fake,
and every libuv observer forwards to the real call.

## Records and verdicts

The client prints `NR|<selector>|...` lines with `key=value` fields. The script parses named fields; it
does not accept a token's presence in concatenated text as evidence of a relation. A failure before the
scenario's own `Then` — the build, the temporary client's compile or link, a missing or malformed record,
a failed same-slot predicate, a missing positive control — is a setup error with exit `2`. A `Then` that
does not hold exits `1`, and the printed failure names the assertion. A command-bounded watchdog only
bounds the invocation; it reads no clock towards any relation.

## SLOT-AB

Every stale-handle scenario marked SLOT-AB creates nonzero context A with `np_uv_ctx_new`, records A's
exact allocator-observed `loop_ctx` storage address, releases A through the real `np_uv_ctx_free` and
requires a completed release, then creates nonzero B and records B's exact storage address. The predicate
is true only when A's lend, A's release and B's lend name the same address. It is never inferred from
opaque handle equality or allocator intent. A failed predicate is prerequisite-blocked: the script
reports a setup error and claims no red.

## Raw registration and identity

### NR2 — distinct raw keys remain distinct

**Actor.** A native client at the raw-registration ABI. **Boundary.** One exported
`np_ctx_raw_register` call for the second distinct key pair. **Given.** `(connection=1, operation=0)` is
registered first; a separate non-colliding registration/claim through the same parsed take detector is the
affirmative control. **When.** Register `(connection=0, operation=4)` once. **Then.** Each registered pair
is taken once through the parsed callback detector and binds its own callback identity. The current
`idx * 4 + op` linearisation maps both pairs to slot 4; the second registration replaces the first, so
`(1,0)` returns the other callback. Base assertion red.

### NR3 — context identities are nonzero, monotone and never reused

**Actor.** A native client. **Boundary.** One exported `np_uv_ctx_new` call. **Given.** A is created,
released through the real free, and its retained backing slot is lent to B. **When.** Create B once.
**Then.** A and B are nonzero opaque values, B is strictly greater than A, and B differs although the
allocator returned the same storage. The base returns the allocation address, so B equals A. Base
assertion red. UInt64 exhaustion is a focused source-review branch, not an impossible runtime test.

### NR4a–NR4d — a stale ID cannot touch its successor's raw state

Each requires SLOT-AB. **Actor.** A native C client. **Boundary.** One exported call with A's saved
handle: `np_ctx_raw_register(A, 2, 0, closure)` (NR4a), `np_ctx_raw_count(A)` (NR4b),
`np_ctx_raw_take(A, 1, 0)` (NR4c), `np_ctx_raw_live(A)` (NR4d). **Given.** B holds a uniquely identified
registration; a disposable live context exercises the same export as the positive control. **Then.**
NR4a: B's raw count stays 1 and its `(2,0)` slot holds no stale registration. NR4b: the stale count does
not expose B's count. NR4c: the stale take returns nothing and B's original registration is still
takeable. NR4d: the stale liveness query does not report B live. The base pointer-valued handle aliases
B, so each own `Then` fails. Assertion reds.

## First-driver refusal

### NR10 — an off-owner first-driver free refuses

**Actor.** One native thread that first drives a nonzero context, and a distinct off-owner thread.
**Boundary.** `np_uv_ctx_run_nowait(handle)` then `np_uv_ctx_free(handle)` from the off-owner thread.
**Given.** The first thread drives the context once; parsed TIDs differ. **When.** The off-owner thread
calls free once. **Then.** The free result is `0`, bound to the handle and distinct TIDs. Only one direct-C
first driver is covered; the concurrent-first-driver lock race is focused source review.

The fixture binds the context's owner on the first-driver thread before that thread's first drive. Before
that binding was present, the fixture drove an unbound context, so the off-owner free took the unbound
release path and returned `1`; that was a fixture setup deficiency, not evidence about the owner-bound
refusal behaviour this Then asserts.

## Same-slot accept route

### NR13 — a stale stored target ID routes no descriptor to a same-slot successor

**Actor.** Acceptor A's owner, target B's owner, successor C's owner, and one local client.
**Boundary.** The public native `np_uv_ctx_add_accept_target` / accept / dispatch path, observed through
`np_uv_ctx_events`. **Given.** A is a fallback acceptor with B registered and armed; one A→B delivery is
positively established through the same `EV_ACCEPT` detector. B's owner then frees B; C is created and
the fixture requires `B.loop_ctx address == C.loop_ctx address` exactly. **When.** The client connects
once through A while A still holds B's registration. **Then.** C emits no `EV_ACCEPT` for the sentinel
client; the earlier A→B delivery is the positive control. The base stores a `loop_ctx *` and routes the
second descriptor to C. Base assertion red. A failed exact-reuse predicate is prerequisite-blocked.

## Accept-target admission and stopping-target refusal

### NR27 — a wrong-owner accept-target registration refuses

**Actor.** One native client on caller TID `T`, a distinct target-owner TID `U`, and live targets B and C.
**Boundary.** Exactly one exported `np_uv_ctx_add_accept_target(A, B)` call by T. **Given.** A is live,
unarmed and owned by T; C is a different live target owned by T; B is live, has a handle distinct from A and
C, and was first driven by U; the parsed TIDs differ. Before the When, T registers C on the same A and the
parsed control is exactly `.ok 1`, proving A is usable and its unarmed target set has capacity, with no
intervening arm or capacity mutation. **When.** T, A's owner, registers B on A exactly once. **Then.** The
result is exactly `IO.Error.userError` with message
`Io.CarrierLoop: a loop is driven only by its owning carrier thread`. An `.ok 0`, an `.ok 1`, or a different
error or message is a failed Then. On the base, the wrong-owner target admission leaves the ordinary
refusal value and the call returns an ok result. **Why.** A loop-affine registration made by the acceptor's
owner must not silently adopt a target owned by another thread.

Missing, duplicate or malformed identity records, equal TIDs, a failed drive, or a control that is not
exactly `.ok 1` is a setup failure, never a failed Then. **Double.** In-process native client and dedicated
TIDs; no network, service or clock. **Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR27`.

### NR28 — a stopping target refuses the descriptor

**Actor.** Owners of fallback acceptor A and nonzero target B, control acceptor Actl and target C, and local
loopback clients. **Boundary.** A client connecting to a listening fallback acceptor, observed through the
shim's real `EV_ACCEPT` and `EV_ACCEPT_FAIL` tuples. **Given / affirmative controls.** A's sole route to B
is established and one live A→B delivery is observed through the `EV_ACCEPT` detector, then cleared. A real
`EV_ACCEPT_FAIL` positive control uses the same `drain_events` decoder and the same
kind/connection/status predicate: Actl has one registered target C; C's owner requests `np_uv_ctx_stop(C)`
and drives C on its owner thread until `np_uv_ctx_run_nowait(C)` returns 2, confirming the loop is retired
while C's storage stays allocated. One control client then connects to Actl; the wrappers record exactly one
successful `uv_accept` and one successful `dup`, and the parser drains exactly one
`(kind=EV_ACCEPT_FAIL, conn=0, signed(arg)=UV_ENOMEM)` tuple. The event has no target field, so the control
is bound to C only by the unique action, the one-target route and C's recorded retired-loop phase. B is
nonzero, its loop and async handle are live, and its submission queue is empty. B's owner-binding
`np_uv_ctx_run_nowait(B)` and its later `np_uv_ctx_stop(B)` each record their result kind and value and
must return IO success `.ok 0` before the `When`. B's owner then calls `np_uv_ctx_stop(B)`, which
synchronously sets B's stopping state under the submission lock, and waits without driving B; the stop wake
stays pending. **When.** Exactly one client connects to A; the wrappers
record exactly one successful `uv_accept` and one successful `dup`, and A's sole target route is B. **Then.**
The same cleared detector requires exactly one `(kind=EV_ACCEPT_FAIL, conn=0, signed(arg)=UV_ENOMEM)` tuple
correlated only with that one action and route. On the base, with B's loop and async handle live,
`push_accept_fd` accepts and enqueues the descriptor and suppresses its own wake while B is stopping, so A
emits no failure tuple; the Then does not hold. A fixed guard refuses a stopping nonzero target under the
same submission lock before enqueue, and the existing dispatch mapping emits the failure tuple. **Why.** A
descriptor accepted after its target's stop begins must be refused and reported instead of queued into a
loop whose teardown has started.

This is the bounded stop-before-drain state, not the post-drain/pre-close interleaving; the fixed lock
relationship between the stopping check, enqueue, drain and close lies outside this contract's boundary. A
missing or malformed control tuple, a failed accept or dup, a B run or stop result that is not IO success
`.ok 0`, a wrong route, an ambiguous phase, or a malformed or duplicate When tuple is a setup failure; the
absence of the tuple after a valid control and a valid When is the failed Then. **Double.** In-process native clients and loopback peers; no external service or clock.
**Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR28`.

## Loop-operation stale handles

All require SLOT-AB. **Actor.** A native client on B's loop-owner thread. **Boundary.** One exported call
with stale ID A. **Given.** B is live and holds the sentinel state named below; a disposable control
context exercises the same export and detector. The base aliases A to B, so each own `Then` fails.

- **NR14a** `np_uv_ctx_run_once_timeout(A, 0)`: B has a queued read callback (a buffered sentinel byte
  plus a queued read submission). **Then** no B callback count is delivered before a fresh B drive.
- **NR14b** `np_uv_ctx_run_nowait(A)`: same sentinel; **Then** no B callback count is delivered.
- **NR14c** `np_uv_ctx_wheel_wake(A)`: the pass-through `uv_async_send` observer records the control wake
  and B's registration. **Then** the stale window contains no send to B's registered async handle.
- **NR14d** `np_uv_ctx_signal_watch(A, SIGUSR2, 0)`: B's loop is driven after the call. **Then** no
  watcher registration for the sentinel signum is recorded on B.
- **NR14e** `np_uv_ctx_events(A)`: B holds a queued connect event; the control readout observes the same
  event kind. **Then** the stale readout drains nothing and B's readout still finds the sentinel event.
- **NR14f** `np_uv_ctx_stop(A)`: B holds a queued sentinel callback; the control proves a stopped loop
  reports `2`. **Then** a fixture-only B drive still delivers the callback and B is not reported stopped.
  The base delivers the already-applied callback and then reports the stopped loop; the own `Then`
  fails on the stopped conjunct; the observation is that the callback was applied before the stop path
  destroyed the loop, rather than the callback being absent.
- **NR14g** `np_uv_ctx_free(A)`: B is live, unbound and at A's exact address; a disposable unbound control
  free returns `1`. **Then** the stale free returns `0`. No operation or cleanup is performed through B
  after the When. Base assertion red.

## Listener and accept-route stale handles

All require SLOT-AB. **Actor.** A native client and, where named, a local peer. **Boundary.** One
exported call with stale acceptor or target ID A, followed by fixture-only observation. The same export
on a disposable context is the positive control.

- **NR15a** `np_uv_ctx_start(A, 0)`: **Then** no bound port and a probe start on B succeeds.
- **NR15b** `np_uv_ctx_start_addr(A, 4, [127,0,0,1], 0, 0)`: **Then** the empty address and the B probe
  succeeds.
- **NR15c** `np_uv_ctx_start_group(A, 0, 1)`: **Then** no bound group port and the B probe succeeds.
- **NR15d** `np_uv_ctx_listener_mode(A)` with B on the fallback route: **Then** the stale mode is `0` and
  B's mode is unchanged.
- **NR15e** `np_uv_ctx_add_accept_target(A, T)` with B an unarmed fallback acceptor: **Then** the stale
  registration is refused and B's target relation is unchanged (its arm probe still refuses).
- **NR15f** `np_uv_ctx_add_accept_target(X, A)` with X live and B the same-slot successor: **Then** the
  stale target is refused and X's relation is unchanged.
- **NR15g** `np_uv_ctx_arm_accept(A)` with B configured but unarmed: **Then** B is not armed.
- **NR15h** `np_uv_ctx_stop_accepts(A)`: the sentinel client reaches the pass-through `uv_accept`
  barrier, the stale stop is the sole action, and the gate then releases. **Then** B adopts the queued
  descriptor and emits `EV_ACCEPT`. A disposable target shows the same detector observing a stop that
  prevents adoption, and X→B proves a control delivery.
- **NR15i** `np_uv_ctx_stop_listener(A)`: B proves one fresh acceptance, then a sentinel client is left
  pending. **Then** a fixture drive accepts the sentinel and B remains live. A disposable listener shows
  the same detector observing a stopped listener.

## Connection stale handles

All require SLOT-AB; B and a disposable control each own an in-process loopback connection. **Boundary.**
One exported call with stale ID A. **Then** binds the queried handles and the observed peer state. The
base aliases A to B, so each own `Then` fails.

- **NR16a/NR16b** `np_uv_ctx_connect` / `np_uv_ctx_connect6`: **Then** the listener records no connection
  attributable to the stale call. An unavailable IPv6 loopback is prerequisite-blocked.
- **NR16c** `np_uv_ctx_take(A, Bidx, n)`: **Then** the stale result is empty and B's readout still
  returns the exact sentinel bytes.
- **NR16d** `np_uv_ctx_read(A, Bidx, n)`: **Then** no read completion from the stale window carries B's
  bytes, and a later valid B read receives them.
- **NR16e/NR16f** `np_uv_ctx_write` / `np_uv_ctx_writev`: **Then** B's peer receives no bytes from the
  stale call; the same detector observed the control write.
- **NR16g** `np_uv_ctx_shutdown(A, Bidx)`: **Then** B's peer observes no EOF before a valid B shutdown.
- **NR16h** `np_uv_ctx_close(A, Bidx)`: **Then** B's peer remains open and the connection stays usable.
- **NR16i/NR16j/NR16k/NR16l** `peer_family` / `peer_ipv4` / `peer_ipv6` / `peer_port`: **Then** the stale
  query reports no B metadata (family `0`, address `0` or empty, port `0`).

## Resolver stale handles

All require SLOT-AB with B's loop live. The resolver is a link-time fake: `uv_getaddrinfo` queues a
deterministic result, `uv_cancel` marks it, and delivery is enabled only at the fixture's chosen release
point. No DNS or network takes part.

- **NR17a** `np_uv_ctx_resolve(A, "n1.invalid", token)`: **Then** the stale call starts no lookup.
- **NR17b** `np_uv_ctx_resolve_cancel(A, token)` while B's request is pending: **Then** B still receives
  its own eventual resolution. The control cancels a disposable request and observes the canceled
  completion through the same event detector.
- **NR17c** `np_uv_ctx_resolved(A, token)`: **Then** the stale readout exposes no B result and B's result
  is still retrievable.
- **NR17d/NR17e/NR17f** `resolve_started` / `resolve_live` / `resolve_late`: **Then** the stale count
  does not report B's nonzero count; the control reads a nonzero count on a disposable context.

## Post-stop submission refusal

These scenarios cover the deterministic stop-time submission gap, not the send/close race. A context
whose loop is still resident but has been stopped must refuse a later `push_submit`-family or inline
connect submission. NR24 covers one representative `push_submit` caller; NR25 and NR26 use separate
selectors because `connect` and `connect6` are distinct inline enqueue paths, not calls through
`push_submit`. Each scenario uses one public operation in the When and the
same parsed result-kind/value detector as its pre-stop affirmative control. Each successful run/Given,
control, stop/Given, and stale-When record carries exactly one nonzero `ctx` field naming the same
context. The shell requires all four IDs to be equal before evaluating the Then; a missing or duplicate
record or field, a malformed or zero ID, or an ID mismatch is a setup failure (exit 2). The sole own
Then is the stale-When result: the same detector must report an ok result with value `0`.

### NR24 — a stopped context refuses a later signal-watch submission

**Actor.** A native C client. **Boundary.** One exported `np_uv_ctx_signal_watch` call with the live
context's handle. **Given.** Create and bind a live nonzero context on one owner TID; leave its
initialized loop resident with no driver thread polling it. The context drive and public `np_uv_ctx_stop`
are checked as IO results before the When: the drive must return an ok result with its expected normal
drain value `0`, and `np_uv_ctx_stop` must return an ok result with value `0`; an IO error or any other
value is a setup failure. Call the same valid `signal_watch` operation once; the keyed parsed
result-kind/value detector affirmatively records an ok result with value `1`. `np_uv_ctx_stop`
synchronously sets `stopping` under `sub_lock`; no poll or drain occurs between the stop and the When.
**When.** Call `np_uv_ctx_signal_watch` once more on that context. **Then.** The same detector, keyed to
the same context and operation, requires an ok result with value `0`; an IO error is not a successful
refusal and fails the Then. No target-context call or wait follows. **Double.** Native public-ABI
client and parsed result-kind/value observer; the loop is never driven, so no OS signal is sent. A
missing live loop, a missing pre-stop ok-1 control, an ambiguous handle or record, an unexpected drive
or stop value, or a timeout is setup/prerequisite failure. **Files/selector.**
`tests/native-registration-contract.md`, `.sh`, `-driver.c`;
`nix develop -c bash tests/native-registration-contract.sh NR24`. **Base.**
`d9769c25a666a3726f8eab28321413d7b45eb570`.

### NR25 — a stopped context refuses a later IPv4 connect submission

**Actor.** A native C client. **Boundary.** One exported `np_uv_ctx_connect` call with the live
context's handle and a valid loopback IPv4 destination. **Given.** Same actor, live bound context. The
context drive and public `np_uv_ctx_stop` are checked as IO results before the When: the drive must
return an ok result with its expected normal drain value `0`, and `np_uv_ctx_stop` must return an ok
result with value `0`; an IO error or any other value is setup failure. The pre-stop affirmative control
through the exact same public operation and result detector requires an ok result with value `1`; a
missing or non-ok control is setup failure. The owner does not poll after setup, so the queued connect is
not executed and no external service is reached. **When.** Call `np_uv_ctx_connect` once with a valid
IPv4 `127.0.0.1` destination. **Then.** The same detector requires an ok result with value `0`; an IO
error fails the Then. No target follow-up call or wait. Missing controls, invalid input, an absent loop,
an unexpected drive or stop value, or a timeout is setup failure. **Double.** Native public-ABI client
and parsed result-kind/value observer. **Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR25`. **Base.**
`d9769c25a666a3726f8eab28321413d7b45eb570`.

### NR26 — a stopped context refuses a later IPv6 connect submission

**Actor.** A native C client. **Boundary.** One exported `np_uv_ctx_connect6` call with the live
context's handle and a valid loopback IPv6 destination. **Given.** Same actor, live bound context. The
context drive and public `np_uv_ctx_stop` are checked as IO results before the When: the drive must
return an ok result with its expected normal drain value `0`, and `np_uv_ctx_stop` must return an ok
result with value `0`; an IO error or any other value is setup failure. The pre-stop affirmative control
through the exact same public operation and result detector requires an ok result with value `1`; a
missing or non-ok control is setup failure. The owner does not poll after setup, so the queued connect is
not executed and no external service is reached. **When.** Call `np_uv_ctx_connect6` once with a valid
16-byte `::1` destination. **Then.** The same detector requires an ok result with value `0`; an IO
error fails the Then. No target follow-up call or wait. Missing controls, invalid input, an absent loop,
an unexpected drive or stop value, or a timeout is setup failure. **Double.** Native public-ABI client
and parsed result-kind/value observer. **Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR26`. **Base.**
`d9769c25a666a3726f8eab28321413d7b45eb570`.

## Raw-ticket completion scenarios

### NR1 — a stale completion cannot claim a same-key replacement

**Actor.** A loopback peer and a public `Runtime.Io` client on its carrier loop's nonzero context.
**Boundary.** `Runtime.Io.recvRaw` on that context, observed through the real `npUvCtxEvents` path.
**Given.** A registers one read on a live connection; the pass-through event fixture holds A's complete
returned record and captures A's exact original payload before B registers. B then registers on the same
connection, context, slot and `.read` operation, so A and B have identical full `Conn` IDs but distinct
private registrations; B's distinct payload and B's own complete record are held too. A disposable C read
on its own connection first delivers its distinct control payload through the same gate and
callback/payload detector, and that control is cleared before the When. The A, B and C callback labels,
full IDs, event order and exact payloads are bound; the fixture copies each complete record without reading
or printing any fixed-source private tail. **When.** Release A's original complete record exactly once,
unchanged. **Then.** The same detector shows A received its exact payload once and B remains pending with no
delivery. On the base, the three-word record carries no registration identity and the key-only claim lets
A's record take B's registration, so B receives A's payload and A receives none; the Then does not hold.
After the Then is recorded, the fixture may release B's already-held complete record unchanged and require
B's exact payload once; that release is choreography, not part of the sole When. **Why.** A completion must
resolve the registration that produced it even when a same-key replacement shares the connection's full ID.

A missing or malformed gate record, a control that does not deliver its exact payload, a full-ID mismatch,
or an unheld A or B record is a setup failure, never a failed Then. **Files/selector.**
`tests/native-registration-contract.md`, `.sh`, `-driver.c`;
`nix develop -c bash tests/native-registration-contract.sh NR1`.

### NR5 — context-zero restart fences old work

**Actor.** The default-context `Runtime.Io` client and a loopback peer. **Boundary.** Public
`Runtime.Io.recvRaw` across `Runtime.Io.stop` and a restart of the default loop. **Given.** A registers one
read on the default context; the fixture holds A's complete returned record and captures A's exact payload
before the stop. A disposable C read delivers its distinct control payload through the same gate and
callback/payload detector, and that control is cleared. The default loop is then stopped and restarted; B
registers on a new connection that reuses A's low-12-bit connection slot while carrying a different full
`Conn` ID, and B's distinct payload and own complete record are held. The A, B and C labels, full IDs, the
equal low-12 slots, event order and exact payloads are bound; every complete record is copied opaquely.
**When.** Replay A's original complete record exactly once, unchanged; the saved A payload returns once
through the existing take path. **Then.** The same detector shows B remains pending and received none of
A's payload. On the base, the record carries no originating epoch and the key-only claim addresses B's
replacement, so B receives A's payload; the Then does not hold. After the Then, the fixture releases B's
held record unchanged and requires B's exact payload once. For the fixed path, the record must carry A's
original private `(epoch, ticket)` so dispatch cannot match B's new registration and must discard A's saved
bytes. **Why.** A completion from a stopped default-loop incarnation must not claim work registered after
the restart.

A failed same-slot predicate, a missing control delivery, a missing held record, or an ambiguous restart is
a setup failure, never a failed Then. **Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR5`.

### NR5-lease — context-zero `DriverLease` permits a successive TID

**Actor.** Two dedicated `controls` tasks. **Boundary.** Public `Io.npUvRunNowait` with no carrier loop,
in one invocation with no context-zero restart. **Given.** A first dedicated task drives once, records
its actual TID, `ctx1=0` and successful `result1=0`, and its lease releases before the second call.
**When.** A second dedicated task with an observed distinct TID drives once. **Then** the parsed record
binds both calls to context `0` (`ctx1=0`, `ctx2=0`), asserts distinct TIDs and `result1=0`,
`result2=0` with no owner error. The single invocation with no restart structurally establishes the
same epoch; no epoch value is output or claimed. This is a no-red compatibility control: it is expected
to pass on the base and claims no N1 implementation effect. The shell selector's evidence is separate
from the direct `lake exe controls --native-owner-safety NR5-lease` harness result.

### NR6 — a matching read claim captures its own bytes owner-side

**Actor.** A loopback peer and a public `Runtime.Io` client on its carrier loop's nonzero context.
**Boundary.** Public `Runtime.Io.recvRaw` on that context, with the link-time pass-through event gate.
The gate passes through the ABI each source revision uses: on the base it wraps the public three-word
`np_uv_ctx_events` and ticket-0 `np_uv_ctx_take`; on the fixed runtime it wraps
`np_uv_ctx_events_ticketed` and `np_uv_ctx_take_t`, captures and replays the complete event unchanged,
and uses the exact full-ID/ticket take for its payload. The ticketed symbols are optional and inert
when the base lacks them; a link failure or an unreached wrapper is setup, never the Then.
**Given.** A registers one read; the gate holds A's complete record and captures its exact A6 bytes before B
registers. B then registers on the same connection, context, slot and `.read` operation, so A and B share
the full `Conn` ID but have distinct private registrations; B's exact B6 bytes and B's own complete record
are held too. A disposable C read first delivers its exact control payload through the same gate and
callback/payload detector. Both callback labels, the shared full ID, event order and exact payloads are
bound, and both records are held before the When. **When.** Release only A's original record once,
unchanged. **Then.** The same detector shows A received exactly A6 and B remains pending, so A's record did
not claim B. On the base, A's record claims B's key-only registration and B receives A6; the Then does not
hold. After the Then, the fixture releases B's held record unchanged and requires B's exact B6 once and
never a joined A6B6 or a bare A6. **Why.** A read claim must bind the connection, operation and originating
registration together, and one registration's bytes must never leak into another.

A missing or malformed record, a failed control, an unheld A or B record, or a full-ID mismatch is a setup
failure, never a failed Then. **Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR6`.

### NR7 — a pending write completion stays with its submission ticket

**Actor.** A public runtime client and a synchronized loopback peer. **Boundary.** One release of A's
held write completion. **Given.** A's write on the target connection is staged and its completion held
at a pass-through gate; B's `sendRaw` is submitted on that same connection with a unique payload and B's
own completion is held at a second gate. `driveUntilGateHeld` reports explicit success, and both A's and
B's completion gates must be observed held before the control or the `When`; if either gate is not
observed held, the driver emits a setup-failure record and exits `2` before the disposable control write
and the `When`, never a red. Only after both gates are held, a disposable write with a distinct
ticket completes on its own connection and peer, and the same completion detector observes that
completed marker; its bytes are excluded from the target A/B peer stream. If the marker is not observed
within the finite setup bound, the driver reports a setup failure and exits before the `When`; that is
not a red. **When.** A's held completion is released exactly once. **Then** the parser first requires
that control marker, then the completion detector shows B still pending; fixture choreography releases
B's own completion and the same detector sees B complete exactly once for B's ticket, with the peer byte
stream A7 then B7. The base key-only completion claims B while B's own event is
held, so the pending-state assertion fails. Base assertion red.

### NR8-timeout — a deadline withdrawal preserves the replacement ticket

**Actor.** The retained deadline callback for A's public `recvTimeoutRaw` read. **Boundary.** One firing of
that retained callback. **Given.** A's read and deadline are registered; B registers a public `recvRaw` read
under the same context and connection; a disposable C public read on its own connection first delivers its
exact control payload through the same gate and callback/payload detector, and that control is cleared
before B's record is held. B's exact payload is then staged on the default-context connection, and the
link-time `np_uv_events`/`np_uv_take` gate holds B's complete original record and captures its exact
payload before the deadline. A fixture observer then reads that saved capture without consuming it and
requires `saved-valid=true`, the exact length 2 and the exact bytes `B8` (hex `4238`); it records that
Given only after it validates, and a missing, invalid, short or wrong saved capture is setup that
withholds the deadline. The record is copied opaquely, without reading or printing any fixed-source
private tail, and the C and B connection IDs, event order and exact payloads are bound. After B's record
is held, the default context's `npRawCtxLive(0)` control is read separately and its result kind and value
are recorded; it must be `true`, and it is not by itself evidence of B's registration. **When.** Emit one
`event=when|action=fire-deadline|count=1` record and then fire A's retained deadline callback exactly
once; the harness requires that record to follow the B capture Given record, and no deadline is fired
when the capture Given is withheld. **Then.** A's timeout outcome is delivered exactly once, B's
registration remains live, and B's delivery marker is still `none`; the C control delivered its exact
payload. On the base, the deadline withdrawal is key-only and removes B's replacement, so B is no longer
live. After the Then is recorded, the fixture releases B's held original record unchanged and the same
detector observes B's exact payload once; that release is choreography, not part of the sole `When`. No
new cancellation API is used: the deadline wins its race, and nothing here promises general
pending-operation or user cancellation. **Why.** A deadline withdrawal must remove only the registration
whose timer fired.

A missing control, an absent retained callback, a raw-live control that is absent, false, malformed or
carries an IO error, a held C or B record that is missing, duplicated, malformed or on the wrong
connection, a failed take/payload capture, a saved-capture observation that is missing, invalid, short
or wrong, a When record that is missing, duplicated, malformed or does not follow the capture Given
record, or a malformed record is a setup failure, never a failed Then.
**Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR8-timeout`.

### NR8-cancel — read wins and cancels its deadline timer

Fixed-tree only; the selector is executable but is not run against the base. **Actor.** A public runtime
client with the injected deterministic scheduler and a controlled completion source. **Boundary.** One
controlled delivery of B's matching completion through the public outcome path. **Given.** A's
`recvTimeoutRaw` read and its scheduled deadline callback are registered and retained; A's matching read
result is delivered first, so A wins with its exact payload once and the existing `Task.Cancel.set`
marks only A's deadline timer canceled; B registers afterwards under the same context/key. A disposable
uncanceled timer proves the same timer detector observes one fired callback, and a separate
matching-completion control proves the same ticket/payload detector records one exact result. **When.**
The controlled completion source delivers B's matching completion once. **Then** A's result binds A's
ticket to A's exact payload once, the timer-cancel token is set and its callback does not fire, and B's
result binds B's ticket to B's exact payload once. No general pending read/write or user cancellation is
asserted or promised. Run only on the fixed tree alongside focused source review that the timer cancel
follows the read-win branch and does not withdraw a later registration.

### NR29 — two bounded same-Conn stall deadlines stay independent

**Actor.** A public runtime client running as the root of one owner carrier, with an open, silent loopback
peer. **Boundary.** Public `Runtime.Io.recvStallRaw` on one ordinary, unpinned `Conn`, submitted twice with
distinct callback closures; `Conn.setDelivery` is not installed. A separate same-carrier `Conn` carries the
single-stall control. **Given.** The client runs its root through the public carrier entry
(`Runtime.runCarriersWait`) and installs a public `HarnessClock` on its own carrier wheel through
`HarnessClock.clock` and `Clock.schedule`; the virtual instant is read through `HarnessClock.now` under the
clock's own mutex, and no `IO.Ref`, second clock, live clock, sleep or `IO.monoNanosNow` carries time or
observations. A `Clock.schedule` marker is armed at the control deadline before the bounded-stall insertion, so
the harness reading is installed before the insertion reads it; both deadlines are the same relative offset from
the same virtual instant. The client submits one bounded `recvStallRaw` on the control `Conn` and requires the
public control callback to report timeout (`resume none`) exactly once through the same detector used for A and
B, at the control marker's instant `tC`. The detector records each callback's `who`, public result label and
virtual instant; only the raw API's timeout sentinel (`resume none`) is recorded as `result=resume-none`, while
`resume-read`, `resume-eof` and `resume-error` are not timeouts. It then invokes A `recvStallRaw c 10ms` and B
`recvStallRaw c 20ms` sequentially on the exact same ordinary `Conn` while the peer stays silent: each public
call returns, and its callback is still unset before its deadline. Both submissions are accepted, not refused;
an inline refusal or any other pre-deadline callback is setup. With the instant held at `tC`, the client arms
public owner-wheel markers at +10ms and +20ms as phase barriers, not as assertions about a ticket or a map.
**When.** One public `HarnessClock.advance`, made by the separate client actor, moves the clock from `tC` to
the earliest pending marker, exactly `tA`; the carrier owner then sweeps the due stalls before firing that
marker, whose public callback is the phase barrier. **Then.** At the completed tA phase, exactly one
`who=A|result=resume-none|at=tA` record exists for A, recorded before the tA marker, and no B callback of any
result exists through that marker, so A's deadline did not claim or erase B's. On a slot-keyed implementation
B overwrites A's `UInt32` index, leaving only B's later deadline, so A's callback is absent at `tA` while B is
still pending. After the Then, and not as part of it, a second public `HarnessClock.advance`
moves to the `tB` marker and the same detector must observe exactly one B callback in total, its
`who=B|result=resume-none|at=tB` record before that marker, as a same-run affirmative control of the detector
and the sweep, so an absent B callback there would show a broken detector or sweep rather than the slot-keyed
overwrite. After that control the client closes its connections and the carrier's own teardown stops and frees
the loop, releasing any registration the slot-keyed map left unresolved; callbacks that arrive only during
that cleanup are outside the observation window and are not counted as scenario evidence. **Why.** Two bounded
raw reads on one connection must keep independent deadlines, so one timer's expiry must not withdraw another
registration.

A missing, duplicate or non-timeout control result, control callback or control marker, a refused or failed
public submission, a pre-deadline or premature A or B callback, a non-timeout or duplicate result in the Then or
post-Then phase, a missing or duplicate When record, a missing or duplicate tA or tB marker, a marker or
timeout result at the wrong virtual instant, a malformed or inconsistent record, or a failed post-Then control
is a setup failure (exit `2`), never a failed Then. The Then itself fails (exit `1`) only when the matching A
timeout result is absent at `tA` while B is also absent. The C driver is byte-for-byte unchanged, no
new FFI or test hook is added, and no private stall map, ticket or ID is inspected. This carrier scenario does
not claim the default-context map's behavior.
**Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR29`.

### NR30 — a failed `uv_signal_init` reaches the public signal waiter as a typed error

**Actor.** The shell, a control child and a target child. The control child is a public runtime client
running as the root of its own owner carrier, with a signal-specific local loopback peer for its
dispatch barrier. The target child is a public runtime client running as the root of its own owner
carrier; it creates no peer and connects nowhere. **Boundary.** The public
`Runtime.awaitSignal hooks .sigterm false` task, started with the public `Task.Async.spawn` and
observed through exactly one outer `Task.Join.value?` snapshot; no private waiter state is read. The
shell builds the generated client once and launches each child as a distinct fresh process. Only the
generated Lean `main` parses the internal `control` and `target` phase words; the C driver receives no
phase argument.

**Given.** The shell runs `client NR30 control` exactly once. The control peer may be set up before
arming. The control child and the target child are separate fresh processes, each with one
lifecycle: arm the selector-specific fake before creating that process's one `Runtime.HarnessClock`
and `CarrierLoop`, so the wrapper observes `uv_loop_init`. The control uses
`CarrierLoop.newUnbound` then `bindOwner`; the target uses the owner-binding `CarrierLoop.new`. Each
then drives, captures its one public result snapshot, performs mode-appropriate cleanup, and shuts
down that same loop exactly once. One lifecycle per process; no duplicate creation or premature
teardown, and no loop, clock, owner or process state is shared or carried
between them. The control child arms the existing `nrSigArmControl`. On its owner OS thread, in
order, it creates the fresh `Runtime.HarnessClock` with `Runtime.HarnessClock.new`, creates a
`CarrierLoop` with
`Runtime.Io.CarrierLoop.newUnbound`, binds the calling thread with `bindOwner`, bootstraps it, and
registers it with `Runtime.Io.registerCarrierLoop`. It then obtains the harness clock with
`Runtime.HarnessClock.clock` and arms it through the public `Clock.schedule` at a zero-millisecond
offset with a fresh unset `Task.Cancel` and a no-op fire, before any drive or connect. The control
arms a fake signal watch whose link-time start fake invokes the registered callback on the loop's own
thread, and reaches the public task cell as `.ok 15` on the typed source (`legacy:15` on the untyped
one). The fixture starts one signal-specific listening socket with no background accept loop. Only
then does it submit the initial `Runtime.Io.connect` inside public `Runtime.runWith`, whose clock
argument is `Runtime.HarnessClock.now` and whose idle turn advances the harness clock and calls
`Runtime.Io.driveOnce true`, returning whether either advanced or drove. After `Runtime.Io.connect`
returns the connection, the control child spawns the single public `Runtime.awaitSignal` task and then
calls public `Runtime.Io.recvOnRegistered c 64 onRegistered`; the native call accepts and queues
`SUB_READ` before the callback runs. In that callback the fixture accepts the next expected connection
on the signal-specific listener, sends exactly the one-byte payload `X` once through the synchronous
`nrSigPeerWrite`, and requires the full-send result before it returns. The callback does not wait for
the signal-start fake and does not drive the loop; the read awaits its result only after the callback
returns. The control child prints exactly one
`NR|NR30|control|result=...|barrier=...|setup=...|cleanup=...|init=...|start=...|init-real=...`
record. The shell requires the control process to succeed, exactly one well-formed control record, a
control result of `legacy:15` on the unchanged base (`ok:15` on the typed fixed source) through the
same `SignalResultText` normaliser and parser, control `init` and `start` counts of at least one, and
`init-real=1`. The child reports `setup` and `cleanup` separately and exits `2` unless cleanup is
`ok`. A missing, duplicate or malformed control record, a failed control process or setup, or a
control result outside those values is a setup failure (exit `2`); the shell then does not launch the
target. The control establishes the positive control for the shared public-result normaliser; it does
not establish context, loop, owner, process or submission continuity with the target.

**When.** Only after the control validates, the shell runs `client NR30 target` exactly once in a
distinct fresh process. That child arms the existing `nrSigArmTarget`. On its owner OS thread it
creates a fresh `Runtime.HarnessClock` with `Runtime.HarnessClock.new`, creates a `CarrierLoop` with
public `Runtime.Io.CarrierLoop.new`, which binds the calling thread as owner, calls `bootstrap`, and
registers it with `Runtime.Io.registerCarrierLoop`. It then calls public `Runtime.runWith` on that same
owner thread with the same harness clock: `now` is `Runtime.HarnessClock.now hc`, and each idle turn
first calls `Runtime.HarnessClock.advance hc` and then `Runtime.Io.driveOnce true`. It does not call
`startCarriers`, use the default context, or read a live clock. Inside that run the root spawns one
public `Runtime.awaitSignal` child with `Task.Async.spawn` and, before the first carrier drive, arms
and awaits a first zero-offset `Runtime.sleep` on the same harness clock. The first drive fires that
timer and then pumps and applies the queued `SUB_SIGNAL`; a fixed init-failure dispatch may resolve
the child's inner Join and enqueue its continuation. The first sleep's parent1 continuation is
already ahead in the shared inject FIFO, so it runs first and arms and awaits a second zero-offset
`Runtime.sleep` on the same clock. The already-enqueued child continuation then runs before a later
idle turn can advance the second timer and enqueue parent2; that child step settles the outer spawn
task's Join. Parent2 takes exactly one public `Task.Join.value?` snapshot of the outer task cell and
saves it. There is no polling, no raw `Clock.schedule` observation point, no awaiting of the child, no
second snapshot, and no `startCarriers`. A deterministic link-time fake is configured for exactly one target
`uv_signal_init` failure. The `uv_loop_init` wrapper is armed only for this selector and target
mode: it captures the target loop, counts the loop init and its real success, and brackets the real
`uv_loop_init` so the child watcher libuv installs during loop initialization is recognized as a
child call. During that bracket the `uv_signal_init` wrapper forwards to the real init and returns
its result unchanged, counting the child watcher separately and never recording it as the target
handle or consuming the configured failure. After the bracket, the first `uv_signal_init` outside
it on the captured loop is the target signal watch: the wrapper calls the real init first, records
the target call, its real success and the handle only that call initialized, and then returns
status `-22`; it does not invoke the registered callback. Any further outside-bracket
`uv_signal_init` is counted as unexpected and forwarded unchanged, never injected and never claimed
as the target. The start wrapper records the start, marks the target handle runtime-owned before
calling the real start when its handle matches, and injects no start error, so the base path may
reach it. The saved value is captured before teardown. After the one outer `Task.Join.value?`
snapshot is saved and before `Runtime.runWith`
returns, the target reads the established per-process setup counts and, when the decoded target
`init-real` is `1`, the same owner thread calls the existing link-time fixture cleanup
`nrSigCleanup` exactly once. The helper releases the target handle it really initialized before
returning `-22` unless the start wrapper marked that handle runtime-owned, in which case the
runtime's own close reaches it once during the same-owner `shutdownAndFree` and the helper does not
close it; the child watcher is never mistaken for or closed as the target. The helper returns
status `1` on success, and the target requires exactly that value. The cleanup does not gate on
`start` — the base may ignore the init failure and reach the start wrapper, which forwards the real
call, and start stays under test — and neither rereads nor replaces the saved value. After
`Runtime.runWith` returns the same owner thread calls public `shutdownAndFree`; a `CarrierLoop.new`
that throws before returning a loop has no loop to retire. A
`nrSigCleanup` failure — a thrown `IO.Error` or any returned status other than `1` — is a
fixture-cleanup failure: the target reports it through its separate `setup` field and exits `2`, and
it is never the Then. The target child prints
exactly one
`NR|NR30|target|result=...|barrier=...|setup=...|cleanup=...|init=...|start=...|init-real=...|loop-init-calls=...|loop-init-real=...|loop-child-init-calls=...|loop-child-init-real=...|unexpected-init-calls=...`
record. The shell requires the target process to succeed, exactly one well-formed target record,
`barrier=ok` (both zero-offset sleeps returned), and the exact target setup guard
`loop-init-calls=1`, `loop-init-real=1`, `loop-child-init-calls=1`, `loop-child-init-real=1`,
`init=1`, `init-real=1`, `unexpected-init-calls=0`; it does not require `start=0`, because the base
may reach the passed-through start wrapper. The captured value is asserted only after `Runtime.runWith` returns, never reread or
renormalised after cleanup. A failed control record or check, a target carrier construction,
bootstrap or registration failure, a `nrSigCleanup` failure (a thrown `IO.Error` or any returned
status other than `1`), any target setup count other than the exact guard above, a missing,
malformed or duplicate target record, or a `runWith`, client,
watchdog or other harness or setup failure is a setup failure (exit `2`), never the Then. There is
no retry.

**Then.** The saved target public `result` field must equal exactly the complete value
`error:uv_signal_init: EINVAL (-22)`. That field binds the operation and the signed status in one
value; a prefix, substring, token-presence, split-field, normalised legacy value, duplicate or any
other outcome fails this Then. An init failure must be surfaced as the exact typed value; a still-pending target cell is not a valid result. **Why.** An accepted native setup failure must reach the caller as the
waiter's typed result rather than being silently discarded. The no-`uv_signal_start`,
no-reference-publication and no-close-of-uninitialized-handle invariants, and the fixed ordering that
publishes the typed init failure before the outer snapshot, are focused source review and are not part
of this public Then.

**Scope and limits.** The two fresh processes are the isolation boundary: the control child's stopped
but not removed `signal_up` cannot reach the target child's initialization, because the target child
creates and initializes its own loop. The contract observes only the public outer task cell and the
`SignalResultText` normalisation; it does not claim the control and target share a loop, carrier,
context, process or submission order, and it sends no OS signal. Each child performs exactly one
lifecycle: it arms the selector-specific fake before creating that process's one
`Runtime.HarnessClock` and `CarrierLoop`, so the wrapper observes `uv_loop_init`; the control uses
`CarrierLoop.newUnbound` then `bindOwner`, and the target uses the owner-binding `CarrierLoop.new`.
It then drives, captures its one public result snapshot, performs mode-appropriate cleanup, and shuts
down that same loop exactly once. One lifecycle per process, with no duplicate creation or premature
teardown: no phase creates a second carrier loop or target signal watch, and no loop is retired
before its phase has captured the one snapshot and completed its fixture cleanup. The target's two
zero-offset sleeps
are cooperative sequencing barriers on the harness clock, not a read barrier, poll or live-clock
wait. The driver fixture arms a mode only for NR30's target: `nrSigArmTarget` selects it,
`__wrap_uv_loop_init` brackets the target loop and counts its init and the child watcher's init
separately, and `__wrap_uv_signal_init` returns the configured `-22` only for the target signal
watch after calling the real init. The target's `nrSigCleanup` call releases that
really-initialized target handle only when the start wrapper has not transferred ownership to the
runtime; a returned status of exactly `1` reports success, and a thrown `IO.Error` or any other
status is a fixture-cleanup failure, not a signal-result observation, so it is setup rather than
part of this public Then. Its interaction with base teardown is focused source review. NR31 keeps
its existing packed low bits and its single-level init/start path unchanged.
**Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR30`.

### NR31 — a failed `uv_signal_start` reaches the public signal waiter as a typed error

**Actor.** The shell, a control child and a target child; each child is a public runtime client running
as the root of its own owner carrier, with a signal-specific local loopback peer for the dispatch
barrier. **Boundary.** The public `Runtime.awaitSignal hooks .sigterm false` task, started with the
public `Task.Async.spawn` and observed through one `Task.Join.value?` snapshot; no private waiter
state is read. The shell builds the generated client once and launches each child as a distinct fresh
process. Only the generated Lean `main` parses the internal `control` and `target` phase words, and it
sets the selector label before dispatch so every record is labelled `NR31`; the C driver receives no
phase argument.
**Given.** The shell runs `client NR31 control` exactly once. That child arms the existing
`nrSigArmControl` and, as the root of its own owner carrier, creates its own public loop and a fresh
`Runtime.HarnessClock` and retires that loop. On the child's owner OS thread, in order, it creates the
fresh `Runtime.HarnessClock` with `Runtime.HarnessClock.new`, creates a `CarrierLoop` with
`Runtime.Io.CarrierLoop.newUnbound`, binds the calling thread with `bindOwner`, bootstraps it, and
registers it with `Runtime.Io.registerCarrierLoop`. It then obtains the harness clock with
`Runtime.HarnessClock.clock` and arms it through the public `Clock.schedule` at a zero-millisecond
offset with a fresh unset `Task.Cancel` and a no-op fire, before any drive or connect. The control
arms a fake signal watch whose link-time start fake invokes the registered callback on the loop's own
thread, and reaches the public task cell as `.ok 15` on the typed source (`legacy:15` on the untyped
one). The fixture starts one signal-specific listening socket with no background accept loop. Only
then does it submit the initial `Runtime.Io.connect` inside public `Runtime.runWith`, whose clock
argument is `Runtime.HarnessClock.now` and whose idle turn advances the harness clock and calls
`Runtime.Io.driveOnce true`, returning whether either advanced or drove, so each idle turn drives
that same registered loop through the read barrier. After `Runtime.Io.connect` returns the
connection, the control child has its connected public client. It spawns the single public
`Runtime.awaitSignal` task and then calls public `Runtime.Io.recvOnRegistered c 64 onRegistered`;
the native call accepts and queues `SUB_READ` before the callback runs. In that callback the fixture
accepts the next expected connection on the signal-specific listener, sends exactly the one-byte
payload `X` once through the synchronous `nrSigPeerWrite`, and requires the full-send result before it
returns. The callback does not wait for the signal-start fake and does not drive the loop; the read
awaits its result only after the callback returns. The control child prints exactly one
`NR|NR31|control|result=...|barrier=...|setup=...|cleanup=...|init=...|start=...|init-real=...`
record. The shell requires the control process to succeed, exactly one well-formed control record, a
control result of `legacy:15` on the unchanged base (`ok:15` on the typed fixed source) through the
same `SignalResultText` normaliser and parser, control `init` and `start` counts of at least one, and
`init-real=1`. The child reports `setup` and `cleanup` separately and exits `2` unless cleanup is
`ok`. A missing, duplicate or malformed control record, a failed control process or setup, or a
control result outside those values is a setup failure (exit `2`); the shell then does not launch
the target.

**When.** Only after the control validates, the shell runs `client NR31 target` exactly once in a
distinct fresh process. That child arms the existing `nrSigArmTarget` and repeats the same fresh
loop, clock, registration, fixture listener, connect and read-registration callback with its own
`Task.Async.spawn` of the single public `Runtime.awaitSignal` task. A deterministic link-time fake is
configured for exactly one `uv_signal_start` failure: init succeeds through the real call, the fake
start returns status `-22` without starting an OS signal and without invoking the registered
callback. The target child's initial `Runtime.Io.connect` precedes its public waiter spawn and the
start fake, and the start-failure difference begins only after that connect succeeds; a pre-barrier
setup refusal therefore remains unresolved and is the setup risk shared with the control, not
evidence about NR31. The spawned task's first item is queued before the parent parks, so after the
callback sends and the read parks the single-worker driver takes that child before its first idle
poll and `Runtime.awaitSignal` queues `SUB_SIGNAL` before the first native poll; the native shim
applies the queued submissions `SUB_READ` then `SUB_SIGNAL` before `UV_RUN_ONCE`, and on the control
path the fake invokes the registered signal callback synchronously while applying the start
submission, so `EV_SIGNAL` precedes the subsequent poll's `EV_READ`. The read completion that
resumes the parent follows the target's native call on the same loop, so it is a non-clock
same-loop dispatch barrier, and FIFO resolves the signal cell before the single snapshot.
Immediately after `recvOnRegistered` returns data and before teardown the target child takes the
single public `Task.Join.value?` snapshot into an immutable phase record.
A `finally`-style path always calls public `shutdownAndFree` on that same thread after capture,
including after a refused connect or any bootstrap, registration, barrier or observation failure; a
`newUnbound` that throws before returning a loop has no loop to retire. The captured value is
returned with the setup and cleanup status reported separately, and the shell asserts the saved
captured value only after the public single-carrier `Runtime.runWith` entry returns, never rereading
or normalising it after cleanup. The target child prints exactly one
`NR|NR31|target|result=...|barrier=...|setup=...|cleanup=...|init=...|start=...|init-real=...`
record; the shell requires the target process to succeed, exactly one well-formed target record,
`barrier=ok`, `init-real=1`, a target init count of at least one, and a target start count of at
least one. A short or failed fixture send, a failed accept, a refused connect or read submission,
a refused bootstrap, registration or submission, a failed or missing peer send or accept, a missing
or duplicate target record, a missing barrier, or a target setup or cleanup failure is a setup
failure (exit `2`), never the Then. There is no retry. The fixed implementation must publish its
typed start failure before or with the read event, by the time of the same snapshot; that ordering
remains a required focused source review, not an observed result.
**Then.** After the barrier, the returned task cell contains exactly
one `.error`; that same public formatted error value is exactly the complete result
`error:uv_signal_start: EINVAL (-22)`. The base ignores the start
status and leaves the public task cell `none/pending`, so under an accepted setup and completed
barrier the base signal task remains pending; that pending cell is the expected base Then mismatch.
A missing init or start call, a refused submission, a malformed control, or a
missing barrier is setup (exit `2`), never the Then. **Why.** A start failure after a valid init must
reach the caller as the waiter's typed result rather than being silently discarded. Close and
reference balancing after a failed start are assigned to focused source review.
**Scope and limits.** The two fresh processes are the isolation boundary: the control child's
successful start cannot reach the target child's initialization, because the target child creates
and initializes its own loop and reaches its own start fake only after its own successful connect.
The contract observes only the public task cell and the `SignalResultText` normalisation; it does not
claim the control and target share a loop, carrier, process or submission order, and it sends no
OS signal. The fixed ordering and the close/reference balancing after a failed start remain focused
source review, not observed results.
**Files/selector.** Same files;
`nix develop -c bash tests/native-registration-contract.sh NR31`.

### NR9 — a refused-submission rollback removes only its own ticket

**Actor.** A public runtime client with a synchronized pass-through submission wrapper. **Boundary.** One
release of A's refused submission result, which causes its normal rollback. **Given.** A's registration
and refused submission result are staged; B is registered as the sole replacement under the same
isolated context/key and B's ticket recorded. A one-registration control proves the same
`npRawCtxLive(ctx)` detector reads `true`. **When.** Release A's refused submission result exactly once;
its normal caller path performs the rollback. **Then** A's refusal is observed and
`npRawCtxLive(ctx)==true` is asserted for B's sole registration; the same-run one-registration control
also reads `true`. B is not completed and no payload delivery is claimed. The base rollback is key-only
and can remove B's replacement, so the B-live assertion fails. Base assertion red.

## Owner-safety scenarios (controls executable)

These run `lake exe controls --native-owner-safety <selector>` and parse one record.

### NR11 — an off-owner shutdown refuses before bookkeeping mutation

**Actor.** The owning carrier thread, one named off-owner Lean task, and a local in-process peer.
**Boundary.** Public `CarrierLoop.shutdownAndFree`. **Given.** The owner binds and drives a
`CarrierLoop`; a real public `Conn.recvRaw` is pending on its local connection, and the peer holds a
distinctive payload until released. The frame is synchronized; the owner TID is captured with
`IO.getTID` on the owner thread before the off-owner task is spawned, the off-owner task records its own
TID, and no private `ownerTid?` field is inspected. Before calling `shutdownAndFree`, the worker compares
its own `IO.getTID` with the captured owner TID; on equality it emits a setup-failure record and returns
without the call, without releasing the held payload, continuing the receive, tearing the owner loop
down, or any other unsafe follow-up, and the harness treats that as setup failure, never a red.
**When.** The off-owner task calls
`shutdownAndFree` once. **Then** the parsed owner and off-owner TIDs are asserted to differ, then the
off-owner call raises the owner-affinity `IO.userError`
beginning `Io.CarrierLoop: a loop is driven only by its owning carrier thread`. Only after that exact
refusal is the held peer payload released, and the owner's pending public `recvRaw` receives the exact
bytes once, after which the owner tears down. If the call returns normally or raises a different error —
the expected base behavior — the record is emitted and the fixture stops without touching or using the
loop or connection again. The base shutdown runs `stop`, clears the table and frees without an owner
check, so the refusal assertion fails. Base assertion red; a crash or use-after-free is never evidence.

### NR18 — an unbound free makes public owner binding fail

**Actor.** A Lean control client. **Boundary.** Public `CarrierLoop.bindOwner` after a separate thread
freed the still-unbound context. **Given.** The loop is created unbound; a cleanup thread invokes native
`np_uv_ctx_free` and records `1` without any path that could bind the owner. **When.** The original
thread calls `bindOwner` once. **Then** `bindOwner` raises the public owner-binding error. The base
`bindOwner` records the Lean TID without asking C, so it succeeds. Base assertion red. Publication of
`ownerTid?` only after native bind success is focused source/typecheck review, not a boundary probe.

### NR19 — a post-bind pre-drive off-owner native free refuses

**Actor.** The Lean owner thread and one distinct native-free thread. **Boundary.** The existing native
`np_uv_ctx_free` on a context the owner bound but never drove, followed by an owner control. **Given.**
The loop is bound on the owner thread; the owner TID is captured with `IO.getTID` on that thread and the
phase records that no drive occurred. Before calling native free, the worker compares its own `IO.getTID`
with the captured owner TID; on equality it emits a setup-failure record and returns without the free,
without the owner drive, use or free, or any other unsafe follow-up, and the harness treats that as setup
failure, never a red. **When.** The off-owner thread frees once. **Then** the free result is `0`, bound to the handle, TIDs and
pre-drive phase. Only after that assertion is recorded, the owner calls `npUvCtxRunNowait` and the same
parsed record asserts `0`, after which the owner frees the context and the parsed `owner-free` result is
asserted `1`. If the base free returns `1`, the run stops at that assertion and never drives, uses or
frees the already-freed handle. The base `bindOwner`
changes only Lean state, so the native free succeeds. Base assertion red.

### NR20 — a nonzero wrong-owner `run_nowait` reports `IO.Error`

**Actor.** The owner of a bound nonzero context and a distinct Lean caller thread. **Boundary.** Public
`npUvCtxRunNowait(nonzeroHandle)`. **Given.** The context is bound and its loop is live but drained;
the owner TID is captured with `IO.getTID` on the owner thread, and the off-owner call is synchronized to
finish before the owner acts. Before calling `npUvCtxRunNowait`, the caller worker compares its own
`IO.getTID` with the captured owner TID; on equality it emits a setup-failure record and returns without
the boundary call or any other unsafe follow-up, and the harness treats that as setup failure, never a
red. **When.**
The off-owner thread calls `run_nowait` once. **Then** it first yields the distinct owner-affinity
`IO.Error`, not `IO.ok 0`; only after that assertion is recorded, the owner's same-context drained drive
must return `0`, and the owner then frees the context with parsed `owner-free == 1`. If the base returns
`IO.ok 0`, the run stops at the error assertion and does not take the owner follow-up path. Base
assertion red. Context zero is excluded from this refusal path.

### NR12 — owner teardown waits for one admitted use

The fixture binds the context's owner on the owner thread before that thread's first loop drive. Before that
binding was present, the selector stopped before its Then, which was a fixture setup failure rather than an
assertion red for this native behaviour.

**Actor.** The context
owner, a worker with one admitted resolver use, and a fixture observer. **Boundary.** One public owner
`np_uv_ctx_free` while the admitted `np_uv_ctx_resolve` is paused at a link-time pass-through
`uv_async_send` gate after queue admission but before the call returns. **Given.** The deterministic
resolver fake and the target's exact allocator-observed `loop_ctx` storage identity are recorded, and the
admitted resolver is held at the gate, keeping its use reference live. A separate disposable context is
allocated while the target remains live and its exact storage identity must differ from the target's;
that control is freed before the `When` through one shared tagged free-return observer, which must
record the control's successful return, and the same allocation-release detector must observe exactly
one release of the control identity. The drain's selected condition-wait primitive is link-wrapped with
a same-mutex observer barrier that proves free reached its sealed drain wait. **When.** The owner frees
the target once while the admitted resolver call remains paused. **Then** the target-specific fields
stay separate from the disposable control: the resolver remains held, free has not returned, and the
target identity has zero releases before retirement. After the admitted gate is released, the resolver
retires and free returns; that same shared free-return observer records the target's tagged return `1`,
and the same release detector records exactly one release of the target identity. Seal-before-wait and
refusal of new uses after sealing are focused source/typecheck review; no post-seal boundary probe is
claimed. No pre-fix run or red is claimed for this schedule.

## Positive controls and limits

Every detector is exercised in the same run: a control registration, take, live count, event, listener
mode, arm, delivery, connection, peer metadata, resolver start or late count is observed before the
scenario's own assertion depends on it. The fixture's `uv_async_init`, `uv_async_send`,
`uv_signal_start`, `uv_accept`, `uv_getaddrinfo`, `uv_cancel`, `uv_freeaddrinfo` and `uv_run` wrappers
forward to the real call. For NR30 and NR31, deterministic link-time signal fakes intercept
`uv_signal_init` and `uv_signal_start`; the positive control invokes the registered callback, while
the target case returns the configured setup error. The init-failure fake first calls the real
`uv_signal_init` for safe fixture cleanup, so it does not model an uninitialized handle. No OS signal
is sent. Unrelated libuv observers continue to forward to their real calls. The stale-handle
scenarios divert only the context's own allocation into the retained slot; NR12 instead records the
ordinary allocator address of its target and disposable control, so their identities are distinct and
each release is counted at the real `free`.

The contract does not establish every interleaving. It covers one stale call per selector, one
same-slot reuse construction, and one controlled order of gated completions; it does not prove
concurrent first-driver races, every callback/free overlap, UInt64 exhaustion, general task/user
cancellation, or the whole lifecycle. Those branches are named above as focused source review.

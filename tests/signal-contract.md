# Per-delivery signal watcher contract

The per-delivery signal watcher family is the parallel, re-armable signal surface beside the legacy
single-waiter path. `Runtime.Io.armSignalWatcher (signum : Nat)` arms one watcher for exactly one delivery
of `signum` on the calling thread's carrier loop — or on the default context when the thread owns no loop —
and yields a `Runtime.Io.SignalWatcher` handle; `SignalWatcher.await` resolves that handle exactly once with
`.ok signum` when the signal is delivered, or with a typed `.error` naming the failing operation
(`uv_signal_init` or `uv_signal_start`) and its signed status when the native setup failed. A refusal at
creation or submission resolves the arm step with `.error` and yields no handle. Each arm allocates a fresh
one-shot shim slot, so a re-arm is simply a new arm, N watchers of one signal on one loop all observe the
same delivery, and a signal delivered while no watcher is armed is a kernel-semantics miss rather than a
delivery queued for the next arm.

The family is additive: the legacy single-waiter path (`Runtime.Leaf.awaitSignal`, `Io.signalWatchWith`, the
released `signalWatch`, and the teardown refusal) is untouched and remains the caller-serialized one-shot
route it was.

The bounded-channel wrapper — `Runtime.Io.signalChannel`, `SignalChannel.recv`,
`SignalChannel.dropCount` and `SignalChannel.receivedCount` — sits over the per-delivery primitive: an
armed loop re-arms after each delivery and offers the delivery to a bounded `Task.Sync.Channel`, and
subscribers await deliveries through the channel. Each delivery that lands while the stream is armed is
counted once in `receivedCount`, whatever the loop does with it: accepted into the channel, dropped
because the channel was full (also counted in `dropCount`), or refused because the stream was closing.
The accounting is therefore accepted + dropped-because-full + refused-because-closing = raises that
landed while armed; on an open stream this reduces to delivered + wrapperDrops = armed raises, and a
raise lost in the re-arm gap never reached the wrapper and is counted in neither. **The two documented
lies** — this is not a lossless stream of every signal:

1. **The re-arm gap is lossy regardless of capacity.** A signal delivered between one delivery's
   settlement and the next arm is lost by the kernel and is never queued, even when the channel is
   empty and has room to spare. It never reached the wrapper and is not counted in the drop counter.
2. **Overflow policy is drop-with-counter.** A delivery arriving while the bounded channel is full is
   dropped and the drop counter increments (`SignalChannel.dropCount`); the counter is observable and
   nothing errors. The drop counter counts wrapper-overflow drops only; the honest accounting on an
   open stream is therefore `delivered + wrapperDrops` over raises that landed while armed, never over
   all raises.

## Interface boundary

Every scenario drives the public per-delivery watcher entry on one carrier loop through the `controls`
executable's `--signal <scenario>` mode; no scenario inspects the watcher registry, the shim's slot table,
the carrier's internals or a test-only hook. The scenario arms and awaits a watcher as a task spawned on
the carrier, and synchronizes arming by the carrier's public `loopObservations` completed-poll count
(the two-advance idiom the per-carrier contracts use), never a sleep and never a live clock. The only
signal sender is a dedicated in-process raiser thread created by the mode, which calls the public
`Runtime.Io.npUvRaise` path once released from a mutex/condition-variable gate. No external system is
reached: no network, no external signal sender, no language model, no live clock.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/signal-contract.sh SG1
nix develop -c bash tests/signal-contract.sh SG2
nix develop -c bash tests/signal-contract.sh SG3
nix develop -c bash tests/signal-contract.sh SG4
nix develop -c bash tests/signal-contract.sh SG5
nix develop -c bash tests/signal-contract.sh SG6
nix develop -c bash tests/signal-contract.sh SG7
```

The selector names the scenario; no argument selects `SG1`. The driver runs the public `controls`
executable in its `--signal <scenario>` record mode and reads its single
`record:signal|case=<scenario>|` record from stdout, binding each assertion to the record's own named
field. It adds no test-only seam. The control reports observations: once it has produced its scenario
record it exits successfully, and every claim about those observations is asserted here, at its own named
assertion. An outcome that does not hold therefore fails the selected scenario's `Then` (exit `1`); only
a missing or malformed record, a non-running executable, or a watchdog expiry is a setup condition (exit
`2`). No scenario reaches a network service, a language model or a live clock: every synchronization is an
in-process mutex/condition-variable event or a bounded poll-advance spin, the signal is self-raised from
the registered thread, and every raise uses SIGWINCH (28 on Linux), whose default disposition is ignore,
so a raise landing while no watcher is armed is survivable and its loss is the kernel-semantics
observation.

Exit status: `0` the selected scenario's `Then` holds; `1` the selected scenario's own `Then` does not
hold; `2` a setup condition before the assertion — the executable did not run or did not print its
baseline header, a required scenario record or named field is absent or repeated, an invocation exceeded
its watchdog, or the selector is unknown.

Every invocation runs under an external `timeout`. The bound exists to turn a hang into a report, not to
assert anything about a clock. If it expires, the driver exits `2` and prints `setup timeout, last stage:
<name>`, using the `<name>` of the last stage marker the control flushed before it was stopped. A process
killed mid-await cannot emit a partial final record, so only its last flushed stage is available; a
bounded wait is never counted as a `Then` that failed or a `Then` that held.

## Output grammar

The control writes three kinds of line, and only the first is a record:

- **Record.** Exactly `record:signal|case=<scenario>|<key>=<value>|...`: one line, fields joined by `|`
  with no trailing `|`, each value free of `|` and of a newline, and each `<key>` present exactly once. It
  is printed last, after every observation it names has been taken, and it is the only line the driver
  selects: `grep "^record:signal|case=<scenario>|"`, then the defensive `|stage=`, `|failed=` and
  `|setupError=` filters. Zero records, or more than one, is a setup condition (`2`), never a `Then` that
  failed or held.
- **Stage marker.** Exactly `signal|case=<scenario>|stage=<name>`, with `<name>` matching
  `[A-Za-z][A-Za-z0-9]*`, flushed when the control reaches the named stage. It is progress, not an
  assertion, and it is never selected as a record. SG1 flushes `start`, `armed`, `advanced`, `raised` and
  `resolved`; SG2 flushes `start`, `armed`, `advanced`, `raised`, `controlResolved`, `gapRaised`,
  `rearmed`, `gapChecked`, `finalRaised` and `finalResolved`; SG3 flushes `start`, `armed`, `advanced`,
  `raised` and `resolved`; SG4 flushes `start`, `armed`, `advanced`, `raised` and `settled`; SG5 flushes
  `start`, `overflowStart`, `overflowOpened`, `overflowArmed`, `overflowFilled`, `overflowDrained`,
  `gap1Armed`, `gap1GapRaised`, `gap1WindowChecked`, `gap1Delivered`, `gap4Armed`, `gap4GapRaised`,
  `gap4WindowChecked`, `gap4Delivered` and `done`; SG6 flushes `start`, `armed`, `advanced`, `raised`,
  `stopped` and `settled`; SG7 flushes `start` and `done`.
- **Failure marker.** Exactly `signal|case=<scenario>|failed=<text>` when the control could not complete
  the scenario. It is not a record — no `Then` was observed — so the driver reports setup (`2`) and prints
  the marker, never a red or a pass.

A marker line that ever carried the record prefix is still rejected: the marker fields are filtered from
the selected lines as defence in depth, so a `stage=`, `failed=` or `setupError=` field can never be bound
as the scenario's record.

## Shared base observation (Reachability: new surface, SG1–SG5)

The nominated base is `854e362edb1e89d7e9318335ea93c66afa296386` (dag/0.17.0 tip). The intended boundaries
— a per-delivery, re-armable signal watcher with N watchers on one signal, a stop path that retires a
still-armed per-delivery watcher under drain-settlement ordering, and a bounded-channel signal wrapper
with a drop counter — are genuinely absent at that base under any name, driven at the public controls
executable. Base observation, from an isolated `git archive 854e362edb1e89d7e9318335ea93c66afa296386 |
tar -x -C <temp dir>` checkout:

- **Absent runtime surface.** In the base `LeanIn/Runtime/Io.lean`, the counts of `armSignalWatcher`,
  `awaitSignalOnce`, `SignalWatcher`, `np_uv_ctx_signal_watcher` and `np_uv_raise` are all zero; the base
  `c/netuv.c` likewise has no `np_uv_ctx_signal_watcher` or `np_uv_raise`.
- **Absent controls mode.** The base `LeanIn/Test/Control.lean` `runMode` dispatch has no `--signal` arm
  (its named scenario modes end at `--registry-cancel` before the options it then carries). Running the
  base `controls --signal SG1` exits `0` after printing the baseline header and the default control
  suite, with zero `record:signal|` lines and zero `signal|case=SG1|` stage markers — no scenario is
  exposed.
- **Equivalent-exposure affirmative control.** The same instrument (a symbol count on the same file and
  the same public controls executable) finds the legacy single-waiter route where it exists at base:
  `signalWatch|awaitSignal` matches 16 lines and `SignalWaiter` 34 lines in `LeanIn/Runtime/Io.lean`;
  `Runtime.Leaf.awaitSignal` is defined at `LeanIn/Runtime/Leaf.lean:252`; and base `Io.lean:1614-1616` states
  the legacy limit: "One watcher per loop, and the caller serializes it … Overlapping submissions are not
  supported". That legacy route is pinned green at the same base revision through the public executable:
  `nix develop -c bash tests/executor-contract.sh SC17` exits `0` (three invocations, each reporting
  `signal=ok:15` driving the stop), and `nix develop -c bash tests/per-carrier-loop-contract.sh SC35`
  exits `0` (its records show `sc35Control|completions=1`, `sc35Result|signal=ok:0`, and one worker-0
  `signalWaiter` row with `signum := 15`, `disposition := ...refused`, `resolutionCount := 1`). SC35 is
  the per-carrier-loop fixture's selector; `executor-contract.sh`'s selector list runs SC1–SC18 and
  SC21–SC27 and has no SC35, so its documented home is `tests/per-carrier-loop-contract.sh`. The legacy
  route cannot express re-arm or N watchers on one loop, so it is the equivalent-exposure check and not
  the intended boundary.
- **No stop-path per-delivery retirement at base (SG4's boundary).** Base `LeanIn/Runtime/Io.lean` has no
  `retireSignal`, no per-delivery watcher registry and no stop-path retirement of one (the counts of
  `retireSignal`, `SignalWatcher` and `armSignalWatcher` are all zero). What the base stop path offers is
  the legacy still-armed single-waiter teardown refusal: `CarrierLoop.abortAllAfterGuard` settles a
  still-armed `SignalWaiter` with the `.refused` disposition and the typed teardown sentinel `.ok 0`
  through `resolveSignalWaiterOf`, and the default `stop` carries the same still-armed `.ok 0`
  settlement. SC35's green teardown record at base — `sc35Row` with the worker-0 `signalWaiter` refused,
  `resolutionCount := 1`, and `sc35Result|signal=ok:0` — is the equivalent-exposure affirmative control
  for that legacy refusal. It has no per-delivery registered watcher to retire, no delivery-wins-before-
  retirement ordering log, and no watcher-triggered scope-cancel/stop flow.
- **No signal-fed bounded channel at base (SG5's boundary).** At base `854e362`, exact-identifier
  searches across `LeanIn` find zero occurrences of `signalChannel`, `SignalChannel`, `dropCount` and
  `receivedCount`; no signal-fed bounded channel or wrapper exists under any name. The
  equivalent-exposure affirmative control is `Task.Sync.Channel` in base `LeanIn/Task/Sync.lean`: a
  bounded channel primitive exists at base (`Channel` is defined there; `Channel.new α cap` refuses
  capacity zero and `trySend`/`recv`/`close` manage the bounded queue), but it has no signal feed, and
  the legacy single-waiter route has no stream shape either (the SC17/SC35 exposure above). No
  `--signal` mode exists at base, so every SG invocation at base is a setup condition (no
  `record:signal` line), which is neither a red nor a pass. The five new-surface contracts are therefore
  accepted only when pinned and green on the final bytes; no reconstructed cut and no waiver is used.

## Shared mock shape

No external system is reached. Each scenario runs one fresh `Executor` with one carrier
(`Sched.Executor.new LeanIn.Task.Item 256 1` via `Runtime.startCarriers e 1`, the `controls --signal`
mode). The watcher arm+await runs as a task spawned on that carrier. The raiser is a dedicated in-process
thread parked on a `Std.Mutex`/`Std.Condvar` gate; once released it calls `npUvRaise 28` from inside the
thread and reports the return code to the mode, which treats a nonzero return as a setup failure. Arming
is synchronized by spinning the mode on the carrier's public `loopObservations` completed-poll count until
it advances two bounded polls past the arming stage — never a sleep and never a live clock; an armed
per-delivery watcher keeps the carrier's shift polling, so the count advances. Every outcome assertion
binds a watcher's own settled value and its own resolution count to that watcher's named field, not to a
token's presence in the record.

## SG1 — a delivery resolves a parked watcher exactly once

**Actor.** The controls process as a public runtime client.

**Boundary.** `nix develop -c bash tests/signal-contract.sh SG1`, invoking
`lake exe controls --signal SG1`.

**Given.** One fresh one-carrier executor; one spawned carrier task calls
`Runtime.Io.armSignalWatcher 28` and awaits the returned `SignalWatcher` with `SignalWatcher.await`,
recording its settled value and its resolution count in its own cells. The task signals an armed event
once the arm step yields the handle, the mode advances the carrier's poll count by two bounded polls, and
a dedicated raiser thread is ready to call `npUvRaise 28`.

**When.** The mode records whether the watcher's result cell was still empty after the poll advance
(`parkedBefore`), releases the raiser thread once to raise SIGWINCH from inside that thread, then spins
boundedly until the watcher's result cell is populated and reads the settled value and resolution count.

**Then.** Exactly one record with
`record:signal|case=SG1|resolve=ok:28|resolutions=1|parkedBefore=1`. `resolve` is bound to the awaited
task's actual settled value (`ok:28`, the delivered SIGWINCH signum, not a pending or error outcome);
`resolutions=1` is that watcher's own resolution count; and `parkedBefore=1` shows the await was parked
before the raise was released, so the delivery resolved an armed watcher rather than a raise arriving
after the fact.

**Why.** The per-delivery watcher must resolve an armed, parked await exactly once with the delivered
signum when the signal arrives from another thread.

**Base observation.** New surface at base `854e362`; see the shared base observation.

## SG2 — re-arm gap honesty

**Actor.** The controls process as a public runtime client.

**Boundary.** `nix develop -c bash tests/signal-contract.sh SG2`, same invocation shape.

**Given.** One fresh one-carrier executor and a sequence of arms against the same signum SIGWINCH (28),
whose default disposition is ignore so a raise in the unarmed window is survivable. Each arm is a spawned
carrier task calling `armSignalWatcher 28` and `SignalWatcher.await`, with its own result cell and
resolution counter; each raise comes from a dedicated in-process raiser thread after the mode has
advanced the carrier's poll count by two bounded polls.

**When.** In one run, in order: (1) arm W1, poll-advance, raise → W1's outcome and resolution count;
(2) after W1 has settled and no watcher is armed, raise SIGWINCH again; (3) arm W2, poll-advance, then
advance four further bounded polls with no raise and read W2's resolution count; (4) raise SIGWINCH
again and read W2's settled outcome and final resolution count.

**Then.** Exactly one record with
`record:signal|case=SG2|controlResolve=ok:28|gapResolutions=0|finalResolve=ok:28|finalResolutions=1`.
The affirmative control is first: `controlResolve=ok:28` is W1's settled value from the same arm/poll-
advance/raise detector the absence claim uses, proving the raise route and arming both work in this run.
After the unarmed gap raise, the rearmed W2 records `gapResolutions=0` through the bounded no-raise
window — the gap raise was not retroactively delivered — and then `finalResolve=ok:28` with
`finalResolutions=1`, exactly one resolution after both raises.

**Why.** A signal delivered while no watcher is armed must not be queued for a later arm; the next arm
observes only the next delivery, and exactly once.

**Base observation.** New surface at base `854e362`; see the shared base observation.

## SG3 — N watchers on one signal all observe one delivery

**Actor.** The controls process as a public runtime client.

**Boundary.** `nix develop -c bash tests/signal-contract.sh SG3`, same invocation shape.

**Given.** One fresh one-carrier executor; two separate spawned carrier tasks each arm their own
`SignalWatcher` for SIGWINCH (28) on the same carrier loop — `armSignalWatcher 28` and
`SignalWatcher.await` — each with its own result cell and resolution counter. Both arms are independent
handles, not one shared waiter. A dedicated raiser thread is ready to raise SIGWINCH once.

**When.** The mode waits until both arms have signalled armed, advances the carrier's poll count by two
bounded polls, releases the raiser thread once to raise SIGWINCH, spins boundedly until both watcher
result cells are populated, and reads each watcher's own settled value and resolution count.

**Then.** Exactly one record with
`record:signal|case=SG3|watcherA=ok:28|watcherB=ok:28|count=2`. `watcherA` and `watcherB` bind each
watcher's own settled value (`ok:28`) to its own field, and `count` is the sum of the two watchers'
resolution counts. Because both settled values are bound, each watcher resolved at least once; with
`count=2` both therefore resolved exactly once from the single delivery.

**Why.** The per-delivery family promises N watchers on one signal on one loop, each observing the whole
delivery once, unlike the legacy one-watcher-per-loop route.

**Base observation.** New surface at base `854e362`; see the shared base observation.

## SG4 — stop-path retirement under drain-settlement ordering

**Actor.** The controls process as a public runtime client.

**Boundary.** `nix develop -c bash tests/signal-contract.sh SG4`, invoking
`lake exe controls --signal SG4`; the public `Runtime.Io.armSignalWatcher` / `SignalWatcher.await`,
`Runtime.Scope.cancelNow`, and `Runtime.Io.stop`.

**Given.** One fresh one-carrier executor; two spawned carrier tasks each arm their own per-delivery
watcher and await it. The triggering task arms a watcher for SIGTERM (15); the victim task arms a watcher
for SIGWINCH (28) on the same carrier and stays armed. Both tasks signal their armed events; the mode
advances the carrier's poll count by two bounded polls and reads `retireArmed` from the victim's armed
event before releasing the raiser. One dedicated in-process raiser thread is ready to raise SIGTERM from
inside that thread; no external signal sender is used, and SIGTERM is raised with the triggering watcher
armed so libuv's handler intercepts it.

**When.** The mode releases the raiser thread once to raise SIGTERM. The triggering watcher's await
resolves with the delivered signum and its resolving task logs `deliveryResolved` in the monotone
`SignalOrder` log, cancels the root scope with `Runtime.Scope.cancelNow` and logs `scopeCancelled`, then
calls `Runtime.Io.stop`, which aborts the carrier loop and retires the still-armed victim watcher; it logs
`stopReturned`. The victim's own await resolves with the teardown sentinel and logs `retirementResolved`.
The mode spins boundedly until both the done event and the victim's result cell are observed, reads the
ordering log, derives `deliverBeforeRetire` (the `deliveryResolved` event precedes `retirementResolved`)
and `scopeAfterResolve` (the `deliveryResolved` event precedes `scopeCancelled`) from that observed
sequence rather than from constants, and reads the root scope's cancelled state, the stop's returned
flag, and both watchers' own settled values and resolution counts.

**Then.** Exactly one record with
`record:signal|case=SG4|deliverResolve=ok:15|deliverResolutions=1|deliverBeforeRetire=yes|scopeCancelled=yes|scopeAfterResolve=yes|retireArmed=yes|retireResolve=ok:0|retireResolutions=1|stopReturned=yes`.
`deliverResolve=ok:15` binds the triggering watcher's own settled value to the delivered SIGTERM signum and
`deliverResolutions=1` binds that watcher's own count to exactly one settlement. `retireArmed=yes` is the
victim's armed state read before the raise, `retireResolve=ok:0` binds the victim's own settled value to
the teardown sentinel, and `retireResolutions=1` binds that watcher's own count to exactly one settlement,
so both watchers' exactly-once claims are bound to their own fields. `deliverBeforeRetire=yes` and
`scopeAfterResolve=yes` are the derived ordering relations from the recorded monotone settlement log, so a
run in which retirement wins the race or scope cancellation precedes the resolution records `no` and fails
this `Then`. `scopeCancelled=yes` and `stopReturned=yes` show the initiated-stop flow ran to completion.

**Why.** A delivery that resolves during the drain must win before the stop's retirement cancels the
watcher, the resolving task cancels the root scope after that resolution, and the stop retires a
still-armed watcher exactly once with the teardown sentinel — the initiated-stop flow and drain-settlement
ordering the per-delivery family promises.

**Base observation.** New surface at base `854e362`: base has no per-delivery watcher to retire and no
stop-path per-delivery retirement (base `Io.lean` has zero `retireSignal`/`SignalWatcher`/
`armSignalWatcher` symbols); the base stop path offers only the legacy still-armed single-waiter teardown
refusal (`abortAllAfterGuard` settling `SignalWaiter` with `.refused` and `.ok 0`), pinned green at base
by `nix develop -c bash tests/per-carrier-loop-contract.sh SC35` (exit `0`; `sc35Row` worker-0
`signalWaiter` refused with `signum := 15`, `resolutionCount := 1`; `sc35Result|signal=ok:0`). See the
shared base observation.

## SG5 — bounded-channel wrapper: drop-with-counter overflow and re-arm-gap loss

**Actor.** The controls process as a public runtime client.

**Boundary.** `nix develop -c bash tests/signal-contract.sh SG5`, invoking
`lake exe controls --signal SG5`; the public `Runtime.Io.signalChannel`, `SignalChannel.recv`,
`SignalChannel.dropCount` and `SignalChannel.receivedCount`.

**Given.** Fresh one-carrier executor phases with all raises self-raised as SIGWINCH (28) from
registered in-process raiser threads; no external systems. The overflow phase opens a stream of capacity
1 with no subscriber draining: it advances the carrier's poll count by two bounded polls, then raises
four times, synchronizing after each raise on `receivedCount` reaching the accumulated raise count plus
two more bounded poll advances so each raise lands while the stream is armed and its re-arm has
completed; it then reads `receivedCount` and `dropCount` and drains the queued value through
`SignalChannel.recv`. Two gap trials run at capacities 1 and 4: each opens and arms a stream, spawns a
subscriber task whose first `SignalChannel.recv` takes the first delivery and then, synchronously in
that carrier step after the wrapper's item has queued its re-arm submission and before the carrier's
next loop poll applies it, raises SIGWINCH once for the re-arm-gap raise (recording its return code) and
parks on a second `recv`; after two bounded poll advances the mode reads the attended window readings
`receivedCount`, `dropCount` and the subscriber's consumed count; a post-gap raise from a registered
raiser thread then supplies the affirmative control and the trial reads the second value, final
`receivedCount` and final `dropCount`.

**When.** The mode runs the overflow phase and then the gap trials at capacities 1 and 4, each on its
own fresh executor, and prints one record after all three phases complete.

**Then.** Exactly one record with
`record:signal|case=SG5|overflowCap=1|overflowRaises=4|overflowReceived=4|overflowDrops=3|overflowDelivered=1|overflowValues=28|gap1Cap=1|gap1First=28|gap1GapRaiseRc=0|gap1WindowReceived=1|gap1WindowDrops=0|gap1WindowConsumed=1|gap1Second=28|gap1FinalReceived=2|gap1FinalDrops=0|gap4Cap=4|gap4First=28|gap4GapRaiseRc=0|gap4WindowReceived=1|gap4WindowDrops=0|gap4WindowConsumed=1|gap4Second=28|gap4FinalReceived=2|gap4FinalDrops=0`.
The overflow phase binds `overflowRaises=4` raises landing while armed to `overflowReceived=4`, with
`overflowDrops=3` and `overflowDelivered=1` satisfying the honest accounting: accepted +
dropped-because-full + refused-because-closing = raises that landed while armed; on this open stream
that reduces to `delivered + wrapperDrops = 1 + 3 = 4` (both equal to the armed raises and the observed
count), `overflowValues=28` binding the one admitted delivery's value, and no error raised on
overflow. At each gap capacity, `gap<k>First=28` and
`gap<k>GapRaiseRc=0` show the first delivery and a successful in-process gap raise; the window readings
`gap<k>WindowReceived=1`, `gap<k>WindowDrops=0` and `gap<k>WindowConsumed=1` show the gap raise was
kernel-lost and NOT counted in the drop counter or received count (only the first delivery was observed
and consumed); and the affirmative control `gap<k>Second=28`, `gap<k>FinalReceived=2`,
`gap<k>FinalDrops=0` shows the post-gap raise delivered through the same stream with no drops.

**Why.** The wrapper's two documented lies are pinned distinctly: overflow is drop-with-counter under
the honest accounting accepted + dropped-because-full + refused-because-closing = raises that landed
while armed (on an open stream this reduces to `delivered + wrapperDrops = armed raises`); a raise lost
in the re-arm gap is lost by the kernel and counted in neither, at either capacity.

**Base observation.** New surface at base `854e362`; see the shared base observation (zero
`signalChannel`/`SignalChannel`/`dropCount`/`receivedCount` symbols at base; `Task.Sync.Channel` is the
equivalent exposure, a bounded channel with no signal feed).

## SG6 — foreign-stop drain settlement

**Actor.** The controls process as a public runtime client.

**Boundary.** `nix develop -c bash tests/signal-contract.sh SG6`, invoking
`lake exe controls --signal SG6`; the public `Runtime.Io.armSignalWatcher` / `SignalWatcher.await` and
`Runtime.Io.stop` called from the main thread, a non-owner of the carrier loop.

**Given.** One fresh one-carrier executor; two spawned carrier tasks each arm their own per-delivery
watcher and await it. W1 arms a watcher for SIGWINCH (28) and waits for a delivery; W2 arms a watcher for
SIGURG (23, whose default disposition is ignore and which this scenario never raises) and waits for its
settlement. The scenario's dedicated in-process raiser thread is ready to raise SIGWINCH; both watchers
are armed before the carrier's poll count is advanced by two bounded polls, after which the mode releases
the raiser. `Runtime.Io.stop` is called from the main thread — a non-owner of the carrier loop — strictly
after the raiser's raise has returned.

**When.** The mode releases the raiser thread once to raise SIGWINCH from inside that thread, records the
`raised` stage once the raise call has returned, and then calls `Runtime.Io.stop` from the main thread.
The stop wakes the loop and, under the fixed dispatch-gated window, waits for one completed
poll-and-dispatch pass before retiring the remaining armed watchers; W1's queued delivery is dispatched
by that pass and resolves its awaitable with the delivered signum, while W2 is retired by the same
stopper with the teardown sentinel. The mode waits boundedly until both result cells are populated, reads
the monotone `SignalOrder` log snapshot, derives `deliverBeforeStop` from it (`deliveryResolved` before
`retirementResolved`, never a constant), and reads each watcher's own settled value and resolution count
and the stop-returned flag.

**Then.** Exactly one record with
`record:signal|case=SG6|deliverResolve=ok:28|deliverResolutions=1|deliverBeforeStop=yes|retireResolve=ok:0|retireResolutions=1|stopReturned=yes`.
`deliverResolve=ok:28` binds W1's own settled value to the delivered SIGWINCH signum and
`deliverResolutions=1` binds W1's own count to exactly one settlement; `retireResolve=ok:0` binds W2's
own settled value to the teardown sentinel and `retireResolutions=1` binds W2's own count to exactly one
settlement through the same stopper (the affirmative control that the stopper does retire an armed
watcher, and that no signal was ever raised for W2); `deliverBeforeStop=yes` is the derived ordering
relation from the recorded monotone settlement log; and `stopReturned=yes` shows the foreign stop
returned. A run in which retirement wins the race records `deliverBeforeStop=no` (and, when the
retirement take resolves W1 before dispatch, `deliverResolve=ok:0`), failing this `Then`.

**Why.** A foreign stopper (a non-owner of the carrier loop) must let a delivery already fired before the
stop resolve its watcher before retirement cancels it, while retiring the remaining never-delivered
armed watcher exactly once with the teardown sentinel.

**Base observation (Reachability: `red`, with the race clause stated).** The nominated pre-fix revision
is `6de781a3e6bd15e3f4acda22fe76af5666844d34` (I3 before amendment #2). The boundary existed there under
the window's name — per-delivery watchers and stop-path retirement were already present — but the
foreign-stopper window gated on the pre-dispatch poll-count increment (`notePoll` ran before the dispatch
pass in `driveOnce`), so this scenario's `Then` (`deliverResolve=ok:28`, `deliverBeforeStop=yes`) fails
exactly when the retirement take precedes the wake's dispatch. That failure depends on which thread wins,
so by the race clause the pre-fix red is supporting observation only; no deterministic cut was
constructed and none is needed. Observation: at bare `6de781a` the SG6 controls mode does not yet exist
(its mode block landed with the fix commit `7f98e73`; `controls --signal SG6` there exits `2` with the
usage listing SG1–SG4). On a labelled reconstructed source snapshot — the isolated `6de781a` archive with
only `7f98e73`'s SG6 mode block in `LeanIn/Test/Control.lean`, leaving the pre-fix `LeanIn/Runtime/Io.lean`
byte-unchanged — 150 runs of `controls --signal SG6` produced 141 passes and 9 failures: all 9 failed with
`deliverBeforeStop=no`, and 2 of those also with `deliverResolve=ok:0` instead of `ok:28`; across the
150 runs `deliverResolve` was `ok:28` 148 times and `ok:0` 2 times, `deliverBeforeStop` was `yes` 141
times and `no` 9 times, `deliverResolutions=1`, `retireResolve=ok:0`, `retireResolutions=1` and
`stopReturned=yes` held in all 150 runs, and no run timed out. Deterministic construction argument on the
fixed bytes: amendment #2 moves `notePoll` after the dispatch pass in both `driveOnce` branches (and
`bootstrap`), so a poll-count advance names a completed poll-and-dispatch pass; libuv's signal callbacks
run inside the poll iteration before it returns, so a raise pending at the windowed poll is queued and
dispatched by that pass before the take retires the remaining entries, and W1's raise fires strictly
before `Runtime.Io.stop` begins (the raiser returns before the mode calls stop), so W1's delivery is
pending before the windowed poll and resolves ahead of retirement. The losing case of a callback firing
between the windowed dispatch pass and the take is the documented residual cancel race. Acceptance rests
on the pinned green on the final bytes plus this construction argument; the plan reviewer judges it from
the decision record.

## SG7 — default-context delivery witness

**Actor.** The controls process as a public runtime client.

**Boundary.** `nix develop -c bash tests/signal-contract.sh SG7`, invoking
`lake exe controls --signal SG7`; the public `armSignalWatcher` / `SignalWatcher.await` armed by a step
on a thread with no carrier loop (the documented default-context fallback), the public single-carrier
driver (`Runtime.Io.takeover` + `Runtime.blockOnWith` with an idle hook applying `Io.driveOnce true`),
and `npUvRaise`.

**Given.** One fresh one-carrier executor and one bound loopback listener so the default context exists
and is the arm target; the watcher task runs on the calling thread of the default driver with no carrier
loop and arms on the default context. A dedicated in-process raiser thread waits for the watcher's armed
event and for the driver's go-raise event, then calls `npUvRaise` for SIGWINCH (28). The driver's idle
hook applies and polls the default context (`Runtime.Io.driveOnce true`), signals the go-raise event on
the first drove poll, counts cycles, and on reaching the bound of 64 cycles ensures go-raise; it also
spawns a no-op item to keep the executor cycling so the bounded finished predicate is re-checked; the
finished predicate returns true once the watcher's result cell is populated or 64 cycles have completed.
No external system is reached.

**When.** The mode stages `start`, takes over the default driver with `Runtime.Io.takeover`, runs
`Runtime.blockOnWith e IO.monoNanosNow idle finished`, releases the driver in a `finally`, waits for the
raiser task, checks the raise return code is 0, and reads the watcher's settled value and resolution
count. The raiser fires only after the driver has begun applying work (the go-raise event is set on the
first drove poll).

**Then.** Exactly one record with
`record:signal|case=SG7|defaultResolve=ok:28|defaultResolutions=1|driveReturned=yes`.
`defaultResolve=ok:28` binds the default-context watcher's own settled value to the delivered SIGWINCH
signum, `defaultResolutions=1` binds its own count to exactly one settlement, and `driveReturned=yes`
shows the bounded 64-cycle drive returned instead of hanging.

**Why.** The documented default-context fallback must deliver a signal to a watcher armed on the default
context; an armed default watcher as the sole outstanding work must keep the default driver working
until its delivery is dispatched.

**Base observation (Reachability: `red`, deterministic — no race clause).** SG7 rides C1's new-surface
watcher family as the fallback witness; the per-delivery watcher and `npUvRaise` already exist at the
nominated pre-fix revision `946754f` (the D11 fix reverted). Pre-fix, `driveOnceDefaultOutcome`'s
nothing-work checks and `defaultPendingWork` omitted the per-delivery armed check, so the default driver
idled past an armed default watcher without dispatching its delivery and the bounded drive returned
with the watcher pending. Observation at the isolated pre-fix snapshot (git archive of `946754f` plus
the current `LeanIn/Test/Control.lean` SG7 mode block, with `LeanIn/Runtime/Io.lean`'s two default-site
edits absent/reverted): `controls --signal SG7` ran 10 times — all 10 exited 0 with no timeout and the
same record `record:signal|case=SG7|defaultResolve=pending|defaultResolutions=0|driveReturned=yes`
(10/10 `defaultResolve=pending`, 10/10 `defaultResolutions=0`, 10/10 `driveReturned=yes`; stage `done`
each run). This is the scenario's own `Then` failing deterministically at its named fields
`defaultResolve` and `defaultResolutions`, never a watchdog 124 or hang. Equivalent exposure: the legacy
default-context route is masked in every pinned legacy scenario by a bound listener keeping the pump
driving, and the legacy armed-waiter idle check is absent on the default flavor, so no base scenario
exercises a default-context watcher as the sole outstanding work.

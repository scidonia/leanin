# Submitted/select-owner cancel lifecycle contract

The lifecycle contract covers a retained `Submitted` submission, the owner-lane `selectOwner` wait over submitted
and timer arms, and the teardown delivery of an unconsumed pending read or a parked stop-drain waiter. SCC5 pins
teardown-safe pinned delivery and SCC6 pins stop-drain waiter delivery.

**Limits and non-claims.** No public lossless-cancelable receive promise is made: a native read already accepted
by the loop cannot be recalled, and an explicit close, stop or withdrawal makes late completion inert only for
the Lean registration it withdraws. No C-source, weak-memory, FFI or source-level end-to-end IO proof is claimed.
No new compiler form, classifier-recognized name, `Awaitable` instance, awaitability class or `select!` behavior
is added. No fairness or timing claim is stated beyond the list-order tie among already-ready arms and the
first-ready rule. A scenario reaches no external or off-host network service or peer, language model or live
clock — only a same-host `127.0.0.1` loopback TCP peer for its connection — and never uses a watchdog timeout as
its `Then` or as its red.

## Interface boundary

SCC5 and SCC6 drive only public operations: `Runtime.withCarrierLoop`, `Runtime.servePinned`,
`Runtime.Executor`/`newMetered`/`startCarriers`/`Carriers.stop`/`Carriers.join`, `Sched.Executor.stop`,
`Sched.Executor.foreignMakerRefusalMessage`/`foreignMakerRefusalExitCode`, `Runtime.Hooks`, `Runtime.loopback`,
`Runtime.PinnedConn` (`route`, `readEvent`), `Runtime.connectPinned`, `Submitted.start`/`waiterCount`,
`SelectArm.submitted`/`.timer`, `selectOwner`, `OwnerArmRefusal`, `Runtime.HarnessClock` and the public
`Task.Join`/`Task.Async`/`Task.EAsync` cells and gates. No scenario inspects private fields, eliminates the
opaque `Submitted`, or uses a private test hook.

Every scenario drives this boundary through the standalone linked driver in `tests/submitted-cancel-contract.lean`,
built and run by `tests/submitted-cancel-contract.sh`.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/submitted-cancel-contract.sh SCC5
nix develop -c bash tests/submitted-cancel-contract.sh SCC6
```

The fixture builds `LeanIn:static`, the core exported archive (`@leanin-core/LeanInCore:static.export`) and the
native archives (`netuv`, `pinned_cell`, `lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`,
`sync_core`), compiles `tests/submitted-cancel-contract.lean` from stdin with `lake env lean --stdin -c` into a
temporary directory, and links it there with `lake env leanc` against the tree's static libraries. It tracks no
executable and adds no Lake target. A same-host loopback Python peer is staged only for the selected scenario's
connection. The selector names the scenario; no argument or an unknown selector is a setup error. The driver
reports observations; every claim is asserted in the shell at its own named assertion. A scenario result that
does not hold fails the selected scenario's `Then` (exit `1`); only a missing, repeated or malformed record or
field, a non-running executable, a failed build or run, a missing peer record or port, a setup failure marker, or
a watchdog expiry is a setup condition (exit `2`).

## Output grammar

The driver writes the baseline header `submitted-cancel-contract driver` and, for the selected scenario, one
record or one setup failure marker, plus SCC5's `scc5|stage|...` and `scc5|ready=...` observation lines. It emits
no stage markers for SCC6.

- **Baseline header.** Every valid invocation prints the exact line `submitted-cancel-contract driver` before
  any observation. A run that omits it is a setup error.
- **Record.** Exactly `record:submittedcancel|case=<scenario>|<key>=<value>|...`: one line, fields joined by `|`
  with no trailing `|`, each `<key>` present once in the fixture's documented order, each value nonempty and
  free of `|` and of a newline. The shell selects lines with the exact prefix
  `record:submittedcancel|case=<scenario>|`, excluding `|setupError=` and `|stage=`. Zero records or more than one
  is a setup condition (`2`).
- **Setup failure marker.** Exactly `record:submittedcancel|case=<scenario>|setupError=<text>` when the driver
  could not complete the scenario (for example a caught program or carrier error). It is not a record — no
  `Then` was observed — so the fixture reports setup (`2`) and prints the marker.
- **Parsed fields.** `record_is` checks the exact field names in order with nonempty values; `field` binds one
  key's value only when it is present once and nonempty; `require_nat_field` rejects a non-decimal value in a
  `Nat` field. Every relational assertion binds parsed fields to their own named observations, never token
  presence in concatenated text. A same-run detector-validity control rejects a reordered record, a repeated
  field, a missing field, an empty field value, a repeated/absent/empty field lookup, and a non-decimal Nat
  string.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields or the observed process/peer outcome: a typed result, count, worker index, waiter count, timer pending count or connection state did not hold |
| 2 | a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing baseline header, missing/repeated/malformed record, field absent/repeated/reordered/empty/malformed, non-decimal value in a Nat field, missing peer record or port, setup failure marker, or external watchdog expiry |

The watchdog bounds the invocation only; it neither reads a clock towards any relation nor supplies a `Then`.
The fixture derives `Executor.foreignMakerRefusalMessage` and `Executor.foreignMakerRefusalExitCode` from the
tree under test by evaluating them, never by retyping their text.

## Shared mock shape and determinism

No external or off-host system is reached: no network service or peer beyond a same-host `127.0.0.1` loopback
TCP connection, no language model, no live clock, and no filesystem outside the temporary driver build tree.
SCC5 and SCC6 use one same-host loopback TCP pair on `127.0.0.1` (an ephemeral local Python peer process that
accepts or connects and holds the connection open sending no bytes), fresh metered executors, and explicit
`Task.Join` witness cells and gates. SCC5's loopback peer is started by
the fixture only after the driver announces its bound address; SCC6's peer listens on an ephemeral port and
publishes it before the driver dials. Timer arms use fresh `Runtime.HarnessClock` instances and are never
advanced; no assertion reads a live clock or elapsed time. Deterministic synchronization uses explicit public
`Task.Join` gates and witness cells resolved by the child operation before entering the parked select, so no
`Then` depends on a poll, elapsed time or which thread wins a race.

## SCC5 — Shutdown teardown of an unconsumed submitted readEvent does not terminate with the owner-only push refusal

**Actor.** A compiled Lean application caller on `Runtime.withCarrierLoop` and `Runtime.servePinned` with one
same-host loopback peer that holds its connection open and sends nothing, plus a fresh metered one-worker
executor.

**Boundary.** `Runtime.withCarrierLoop`, `Runtime.servePinned`, `PinnedConn.route`, `PinnedConn.readEvent`,
`Submitted.start`, the loop's `shutdownAndFree` teardown, the process exit status and stderr bytes, and the
public `Executor.foreignMakerRefusalMessage`/`Executor.foreignMakerRefusalExitCode` constants.

**Given.** A loop created by `Runtime.withCarrierLoop`, a fresh metered executor, a fresh `Runtime.Hooks`, one
listener bound on `127.0.0.1` port `0` with `count? = some 1`, the announced address, and the loopback peer that
connects and sends nothing.

**When.** The admitted pinned body runs on the connection's owner lane, starts `Submitted.start
(PinnedConn.readEvent pc)` and drops the returned token without consuming it. A same-run read-step witness set
inside the read operation's own step records that the operation's step ran after `Submitted.start` and entered
the native `readEvent` step before the body returns; the witness labels the read-step entry and does not claim
the native read reached an internal armed point. The body then returns, the serving call closes the connection
and returns its route outcome, and `withCarrierLoop` runs `CarrierLoop.shutdownAndFree` on the calling thread.

**Then.** The process exits `0`, its stderr is empty (no `Executor.foreignMakerRefusalMessage`), its observations
show the body ran once, `Submitted.start` returned `ok` with the read operation's step witness fired and the read
did not settle early, the route body and serving call returned `ok`, the with-loop call returned `ok`, and the
loopback peer observed the connection close. The driver record is exactly
`record:submittedcancel|case=SCC5|AnnounceCalls=1|BodyRuns=1|Route=ok|Armed=yes|Early=no|ReadStep=yes|Serve=ok|Loop=ok`.

**Base observation (`red`) at `ed7cc1ee598508c60358b662ebe120fd9ebfa516`.** The existing boundary
(`servePinned`/`withCarrierLoop`/`Submitted.start`/`PinnedConn.readEvent`) exists. On the same fixture at that
revision, the body arms the live owner read and `servePinned` returns `ok`; then `withCarrierLoop`'s
`shutdownAndFree` drains the still-live direct read on the unbound calling thread, `Conn.deliverOn` calls
`pinnedOwnerPush`, and `Executor.pushPinnedOwnerRaw` calls the foreign-maker refusal: the process exits `1`
with stderr exactly `Executor.foreignMakerRefusalMessage` followed by a newline, and prints no final record. The
fixture's `Then` fails at the process exit/no-route-return assertion (exit `1`); the stage lines show the body,
read-step witness, route body and serve result were all reached before teardown.

**Why.** A body that returns after arming a pending owner read must not turn a normal loop teardown into a
process-level refusal; the teardown delivery must be admission-safe and leave no owner-only push from an unbound
or post-drain teardown thread.

```sh
nix develop -c bash tests/submitted-cancel-contract.sh SCC5
```

## SCC6 — Stop-drain delivery serves a parked select waiter over a submitted pending read

**Actor.** A compiled Lean application caller on a fresh metered one-carrier executor (`Runtime.startCarriers e
1`) with one same-host loopback connection, an owner-lane actor spawned through `Runtime.Spawn.spawnCallerLane`,
and a main-thread observer that stops the executor and joins the carriers.

**Boundary.** `Runtime.connectPinned`, `PinnedConn.route`/`PinnedConn.readEvent`, `Submitted.start`/
`Submitted.waiterCount`, `SelectArm.submitted`/`.timer`, `selectOwner`, `Runtime.HarnessClock`,
`Sched.Executor.stop`, `Runtime.Carriers.join`, and public `Task.Join` result and count cells.

**Given.** One loopback connection owned by worker `0`, a fresh `HarnessClock`, a pending submitted
`PinnedConn.readEvent` arm, and a clock whose public `scheduleCancel` wrapper resolves a witness when the select
registers its timer arm.

**When.** The actor starts the submitted read under `Submitted.start`, waits for the read-step witness, spawns a
select child that calls `selectOwner` over the submitted arm and a timer arm, waits for the timer-registration
witness (which orders the parked select after both arm registrations), records the pre-stop observations, signals
the main thread, and parks. The read-step witness is set inside the read operation's own step, so the pre-stop
`PreWitness` record names read-step entry, not an internal native armed point. The main thread then calls
`Sched.Executor.stop e` and `Runtime.Carriers.join carriers`, and reads the public select-result cell,
continuation count and worker, submitted waiter count and pending timer count after the join (no elapsed-time
wait).

**Then.** Before the stop the recorded observations are affirmative: the read-step witness fired (`PreWitness`
`yes`), submitted waiter count `1`, pending timer `1`, zero continuations and an empty result cell. After the stop
and join, the select's result cell holds the stop-settled outcome `ok:closed`, the select continuation ran exactly
once on worker `0`, the submitted waiter count is `0`, the pending timer count is `0`, and `Carriers.join`
returned `ok`. The driver record is exactly
`record:submittedcancel|case=SCC6|PreWitness=yes|PreWc=1|PrePend=1|PreCont=0|PreResult=none|PostResult=ok:closed|PostCont=1|PostWorker=0|PostWc=0|PostPend=0|Join=ok`.

**Base observation (`red`) at `ed7cc1ee598508c60358b662ebe120fd9ebfa516`.** The existing boundary
(`Submitted.start`/`selectOwner`/`Executor.stop`/`Carriers.join`) exists. On the same fixture at that revision,
stop publishes `stopping`, the stop-hook closed item settles the submitted read's cell, and the owner-wake route
built from `tryPushPinnedRaw` refuses onto the closed cell after `stopping` and drops the waiter push. After
`Carriers.join` returns, the select result cell is empty (`PostResult=none`) and the continuation count is `0`
(`PostCont=0`), while the pre-stop affirmatives held. The fixture's `Then` fails on `PostResult` (exit `1`), not
on a timeout; `Carriers.join` returns even though the waiter continuation was lost.

**Why.** A stop is a drain: a waiter over an owner-lane submitted read that the stop section settles must still
be delivered to its owner lane so its continuation runs before the drain ends, rather than being dropped by a
push refused onto the closed cell. The deterministic proxy observes the empty result cell after `join` instead
of waiting for a hang.

```sh
nix develop -c bash tests/submitted-cancel-contract.sh SCC6
```

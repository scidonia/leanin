# Owner-lane wait-any-of arms contract

The owner-lane select surface extends `LeanIn.Runtime.SelectArm` and adds an owner-validated entry beside the
existing native select. A `Submitted α` is an opaque retained submission: `Submitted.start` starts one
operation once on the calling owner lane through the captured owner route, keeps its first-wins result in a
retained cell, and returns a token with no public fields or eliminators. `Submitted.take?` consumes the retained
value once; `Submitted.waiterCount` is the read-only count of select waiter registrations on the slot's result
cell. `SelectArm.submitted` observes a retained submission and consumes it once on a winning arm;
`SelectArm.deadline` is an absolute `Runtime.Clock.now` instant ready immediately at or before that instant;
`selectOwner` validates the firing lane, owner-stop capability, current identity and recorded owner route before
registering anything and returns typed `OwnerArmRefusal` values. A losing arm withdraws only its own Lean
registration and leaves the submitted operation running with its result retained; a spent slot is skipped by plain
`select` non-destructively and refused by `selectOwner` with `.spentSubmitted`. Competing consumers share one
atomic claim across `take?` and select winners: exactly one receives the retained value, a losing `selectOwner`
settles `.spentSubmitted "selectOwner"` without a duplicate, and a losing plain `select` never delivers a duplicate
and leaves its other registered arms eligible.

**Limits and non-claims.** No public lossless-cancelable receive promise is made: a losing select withdraws only
its own Lean waiter registration and never cancels an accepted native read; `stop` and `deadline` remain teardown
controls with the existing `recvFromWith?` no-consumption behavior, and a receive's accepted datagram is never
consumed by close, stop, deadline or a losing arm. No C-source, weak-memory, FFI or source-level end-to-end IO
proof is claimed. No new compiler form, classifier-recognized top-level name, `Awaitable` instance, awaitability
class or `select!` behavior is added; compiled ready lowering skips `.submitted` and `.deadline` like `.timer`
and falls back to the existing `Runtime.select`. No fairness or timing claim is stated beyond the list-order tie
among already-ready arms and the first-ready rule. A `Submitted` slot is single-owner: plain `select` skips a
spent slot, and if all its arms are spent it never becomes ready. Competing consumers across `take?` and select
winners share one atomic claim, so a retained value is delivered at most once; a losing plain `select` never
delivers a duplicate and its other registered arms stay eligible. `MpscControl.turn` control priority and bounded
batches are preserved through the existing public `Mpsc` operations.

## Interface boundary

```lean
namespace LeanIn.Runtime
inductive OwnerArmRefusal where
  | noOwnerCapability (op : String)
  | noLaneIdentity (op : String)
  | ownerCapabilityMismatch (op : String) (firing : Nat)
  | wrongLane (op : String) (firing owner : Nat)
  | noOwnerRoute (op : String)
  | foreignSubmitted (op : String) (firing owner : Nat)
  | spentSubmitted (op : String)
deriving BEq, Repr, Inhabited

def Submitted (α : Type) : Type  -- opaque; no public fields or eliminators
namespace Submitted
  def start {α : Type} (a : Task.Async α) : Task.EAsync OwnerArmRefusal (Submitted α)
  def take? {α : Type} (s : Submitted α) : IO (Option α)
  def waiterCount {α : Type} (s : Submitted α) : IO Nat
  def cancel {α : Type} (s : Submitted α) (cancelled : α) :
      Task.EAsync OwnerArmRefusal Unit
  def drain {α : Type} (s : Submitted α) : Task.EAsync OwnerArmRefusal Unit
  def cancelAndDrain {α : Type} (s : Submitted α) (cancelled : α) :
      Task.EAsync OwnerArmRefusal Unit
end Submitted

inductive SelectArm (ρ : Type) where
  | cell {α : Type} (cell : Task.Join α) (onValue : α → ρ)
  | timer (clock : Clock) (delay : Std.Time.Millisecond.Offset) (onFire : ρ)
  | submitted {α : Type} (slot : Submitted α) (onValue : α → ρ)
  | deadline (clock : Clock) (atNanos : Nat) (onFire : ρ)

def select {ρ : Type} (arm : SelectArm ρ) (arms : List (SelectArm ρ)) : Task.Async ρ
def selectOwner {ρ : Type} (arm : SelectArm ρ) (arms : List (SelectArm ρ)) :
    Task.EAsync OwnerArmRefusal ρ
end
```

Every scenario drives this boundary through the standalone linked driver in
`tests/owner-lane-arms-contract.lean`, built and run by `tests/owner-lane-arms-contract.sh`. The driver uses
only public operations: `Submitted.start`/`take?`/`waiterCount`, the `SelectArm` constructors, `select`,
`selectOwner`, `OwnerArmRefusal` constructors and matching, `Task.Join` cells and gates, `Task.Async.spawn`/
`await`/`ofIO`/`currentOwnerLane?`/`push`, `Task.Task.cancel`/`Task.Cancel`, `Runtime.Executor`/
`startCarriers`/`spawnCallerLane`/`fired`/`runVirtual`/`sharedPush`, `HarnessClock`, `PinnedClient`/
`RecvFromControls`, `Mpsc`/`MpscControl`, `SharedWake`/`WakeRegistration`, `Sched.Executor` identity and lane
operations, and public `Ctx` record update inside a `Task.Async.step` wrapper. No scenario inspects private
fields, eliminates the opaque `Submitted` or `OwnerArmRefusal` internal state, or uses `casesOn` on an opaque
type.

**Opt-in cancel and drain.** The additive public surface `Submitted.cancel (s : Submitted α) (cancelled : α)`,
`Submitted.drain (s : Submitted α)` and `Submitted.cancelAndDrain (s : Submitted α) (cancelled : α)`
(`Task.EAsync OwnerArmRefusal Unit`) lets a caller cancel/withdraw a retained submission on its owner lane,
validated with the same typed `OwnerArmRefusal` values, settling the slot first-wins with the caller-supplied
value unless an operation already completed (which wins and is retained unchanged, no loss), and draining after
prior owner-lane deliveries until the slot is terminal without consuming the result. Losing arms themselves
still do not cancel submitted operations, and the OA1–OA9 driver and assertions below are unchanged;
cancellation is opt-in and callers cancel and drain pending arms before route return or connection shutdown.
The lifecycle is pinned by [tests/submitted-cancel-contract.md](submitted-cancel-contract.md) SCC1–SCC6.

## Running

From the repository root, through the pinned dev shell, with each invocation under the serial memory bound:

```bash
nix develop -c bash tests/owner-lane-arms-contract.sh OA1
nix develop -c bash tests/owner-lane-arms-contract.sh OA2
nix develop -c bash tests/owner-lane-arms-contract.sh OA3
nix develop -c bash tests/owner-lane-arms-contract.sh OA4
nix develop -c bash tests/owner-lane-arms-contract.sh OA5
nix develop -c bash tests/owner-lane-arms-contract.sh OA6
nix develop -c bash tests/owner-lane-arms-contract.sh OA7
nix develop -c bash tests/owner-lane-arms-contract.sh OA8
nix develop -c bash tests/owner-lane-arms-contract.sh OA9
```

The fixture builds `LeanIn:static`, the core exported archive (`@leanin-core/LeanInCore:static.export`) and the
native archives (`netuv`, `pinned_cell`, `lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`,
`sync_core`), compiles `tests/owner-lane-arms-contract.lean` from
stdin with `lake env lean --stdin -c` into a temporary directory, and links it there with `lake env leanc`
against the tree's static libraries. It tracks no executable and adds no Lake target. The selector names the
scenario; no argument or an unknown selector is a setup error. The driver reports observations; every claim is
asserted in the shell at its own named assertion. A scenario result that does not hold fails the selected
scenario's `Then` (exit `1`); only a missing, repeated or malformed record or field, a non-running executable, a
failed build or run, a setup failure marker, or a watchdog expiry is a setup condition (exit `2`).

## Output grammar

The driver writes the baseline header `owner-lane-arms-contract driver` and, for the selected scenario, one
record or one setup failure marker. It emits no stage markers.

- **Baseline header.** Every valid invocation prints the exact line `owner-lane-arms-contract driver` before
  any observation. A run that omits it is a setup error.
- **Record.** Exactly `record:ownerlanearms|case=<scenario>|<key>=<value>|...`: one line, fields joined by `|`
  with no trailing `|`, each `<key>` present once in the fixture's documented order, each value nonempty and
  free of `|` and of a newline. An empty received byte payload is rendered `none` in its hexadecimal field
  (`PayloadHex=none`, `PayloadLen=0`). The shell selects lines with the exact prefix
  `record:ownerlanearms|case=<scenario>|`, excluding `|setupError=` and `|stage=`. Zero records or more than
  one is a setup condition (`2`).
- **Setup failure marker.** Exactly `record:ownerlanearms|case=<scenario>|setupError=<text>` when the driver
  could not complete the scenario (for example a caught program or carrier error). It is not a record — no
  `Then` was observed — so the fixture reports setup (`2`) and prints the marker.
- **Parsed fields.** `record_is` checks the exact field names in order with nonempty values; `field` binds one
  key's value only when it is present once and nonempty; `require_nat_field` rejects a non-decimal value in a
  `Nat` field. Every relational assertion binds parsed fields to their own named observations (payload bytes,
  source/size/truncated fields from the winning `RecvFrom`, worker indexes, waiter/timer counts, `TurnResult`
  control/data counts and `keepaliveDue`, `OwnerArmRefusal` constructors), never token presence in concatenated
  text. A same-run detector-validity control rejects a reordered record, a repeated field, a missing field, an
  empty field value, a repeated/absent/empty field lookup, and a non-decimal Nat string.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields: a typed outcome, count, worker index, timer pending count, waiter count, payload relation, turn batch or refusal constructor did not hold |
| 2 | a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing baseline header, missing/repeated/malformed record, field absent/repeated/reordered/empty/malformed, non-decimal value in a Nat field, setup failure marker, or external watchdog expiry |

The watchdog bounds the invocation only; it neither reads a clock towards any relation nor supplies a `Then`.

## Shared base observation (Reachability: new surface)

The nominated base is `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`. All scenarios OA1–OA9 classify as `new
surface` at that revision: the intended external boundary (`Submitted`, `Submitted.start`/`take?`/
`waiterCount`, `SelectArm.submitted`/`.deadline`, `selectOwner`, `OwnerArmRefusal`) is genuinely absent under
any name. OA8 and OA9 exercise the same public boundary (the competing-claim and claim-before-pendingWin
helpers are private and add no public declaration), so the absence evidence and controls below stand for OA8
and OA9 as well. No pre-fix assertion red and no reconstructed cut is staged; the approved contract is pinned
green on the final bytes. The base observation was taken from an isolated checkout extracted with

```
git archive 1802e32111583c4bc64c9fd4295a5ba3c95e2b82 | tar -x -C <fresh temporary directory outside the repository>
```

with the base modules and the base interpreter loader built in that copy (`lake build LeanIn:static netuv
pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core`, and the loader shared object
from the base `AtomicUInt64.c.o.export` and `libnetuv.a` with `-luv`). It carries two separately named roles on
the same detectors:

- **Absence evidence (compile probe).** A probe importing `LeanIn.Runtime.VM` and `LeanIn.Runtime.Net` and
  checking `LeanIn.Runtime.Submitted`, `LeanIn.Runtime.Submitted.start`, `LeanIn.Runtime.Submitted.take?`,
  `LeanIn.Runtime.Submitted.waiterCount`, `LeanIn.Runtime.OwnerArmRefusal`,
  `LeanIn.Runtime.SelectArm.submitted`, `LeanIn.Runtime.SelectArm.deadline` and
  `LeanIn.Runtime.selectOwner` exits `1` with an error for each absent name: `Unknown identifier` for
  `LeanIn.Runtime.Submitted`, `.start`, `.take?`, `.waiterCount`, `LeanIn.Runtime.OwnerArmRefusal` and
  `LeanIn.Runtime.selectOwner`, and `Unknown constant` for `LeanIn.Runtime.SelectArm.submitted` and
  `LeanIn.Runtime.SelectArm.deadline`. No declaration with those names resolves at the base.
- **Absence evidence (declaration search).** Literal search over the base `LeanIn/Runtime/VM.lean` for
  `Submitted`, `OwnerArmRefusal`, `selectOwner`, `SelectArm.submitted` and `SelectArm.deadline` returns `0`
  hits; search over base `tests/` for `owner-lane-arms-contract` returns `0` hits and no
  `tests/owner-lane-arms-contract.*` file exists.
- **Detector-validity control (same compile probe, separately named).** The same probe and import path on the
  same base checkout, with the same base loader, resolve existing declarations with exit `0`:
  `LeanIn.Runtime.SelectArm.cell`, `LeanIn.Runtime.SelectArm.timer`, `LeanIn.Runtime.select`,
  `LeanIn.Runtime.deadlineCell`, `LeanIn.Net.Udp.PinnedClient.recvFromWith?`,
  `LeanIn.Net.Udp.PinnedClient.close`, `LeanIn.Runtime.LaneHandoff.Mpsc.awaitOwner`,
  `LeanIn.Runtime.LaneHandoff.MpscControl.turn`, `LeanIn.Runtime.PinnedConn.attachWake`,
  `LeanIn.Runtime.SharedWake.attach` and `LeanIn.Task.Join.waiterCount`. This control is not evidence for the
  absence role.
- **Detector-validity control (same declaration search, separately named).** The same literal search over the
  base source finds `inductive SelectArm` at `LeanIn/Runtime/VM.lean:251` and `def select` at
  `LeanIn/Runtime/VM.lean:262`, `def recvFromWith?` at `LeanIn/Net/Udp.lean:844`, `def awaitOwner` at
  `LeanIn/Runtime/LaneHandoff/Mpsc.lean:942`, `def turn` at
  `LeanIn/Runtime/LaneHandoff/MpscControl.lean:67`, and `def attachWake (pc : PinnedConn)` at
  `LeanIn/Runtime/Net.lean:1816`. It also finds existing control modes `--udp-contract` (`:12403`) and
  `--select-contract` (`:17554`) in `LeanIn/Test/Control.lean`. This control is not evidence for the absence
  role.
- **Equivalent-exposure check.** No base public boundary exposes the intended outcome under another name:
  `Runtime.select` takes only `.cell` (`Task.Join`) and `.timer` (relative delay, fire-only readiness),
  returns `Task.Async ρ` with no owner-lane validation or typed refusal, has no retained submission handle
  (a caller-spawned `Task` handle exposes a cell and token but no first-wins retention/consumption policy), and
  has no absolute clock instant arm; `Task.select` is homogeneous over `Task` handles and returns index/value
  without consuming results or checking lanes; `Runtime.Leaf.race` cancels tasks; `Runtime.selectRaw`,
  `timerRaw`, `timeoutRaw` and `deadlineCell` are two-cell/relative/body-deadline helpers with no owner-lane arm;
  `Udp.PinnedClient.recvFromWith?` is a single controlled receive with its own owner check returning
  `LeanIn.Net.Error`, not a wait-any-of over submitted op + timer + mailbox with a retained no-loss slot;
  `Mpsc.awaitOwner` is a single `Task.Async OwnerReady` wait returning `.work/.sealed/.closed`, not a select
  surface with typed wrong-lane refusal; `PinnedConn.attachWake`/`SharedWake.attach` only attach strict wake
  routes.

## Shared mock shape and determinism

No external system is reached: no network service, external peer process, language model, live clock, or
filesystem outside the temporary driver build tree. UDP scenarios use same-process `127.0.0.1` ephemeral
loopback handles opened on the owner lane; no other peer exists. Timer and deadline scenarios use fresh
`Runtime.HarnessClock` (`HarnessClock.clock`/`pending`/`advance` and explicit `Clock.schedule`/`scheduleCancel`
actions where a witness gate is needed) and explicit advances; no assertion reads a live clock or elapsed time.
Mailbox scenarios use `Mpsc.new` with a strict `WakeRegistration.target` from `SharedWake.new e 0` /
`SharedWake.attach`, attached via `Mpsc.attachOwner`, and public `MpscControl.turn`/`Mpsc.*` drains. Pure
task-layer scenarios OA1 and OA6's timer/deadline episodes run on a fresh single-worker executor under
`Runtime.runVirtual`; UDP, mailbox, refusal and owner-route scenarios run on a fresh two-worker metered executor
with `Runtime.startCarriers e 2` and `Runtime.Spawn.spawnCallerLane e actor`, so `ownerStop`, current firing
identity and `ownerWake` are the real owner lane's. Deterministic synchronization uses explicit `Task.Join`
gate cells resolved by the child select before entering the select (so the parked pre-winner checkpoint is
ordered after registration), spawned witness cells, and resolved gates; no `Then` depends on a poll or elapsed
time. Each scenario carries same-run affirmative controls (positive pre-winner waiter/timer-pending readings,
a `.busy` concurrent receive, an owner-lane control success beside refusals, positive in-flight/drain counts,
owner-route call counts, a witness timer for the refusing route, and detector near-miss rejection). Opaque
`Submitted` state is never inspected through eliminators; only public `waiterCount`/`take?` and the scenario's
own public operations are used.

## OA1 — Retained submitted-op arms: first-ready typed outcome, loser withdrawal without cancellation, result retention and one-shot consumption

**Actor.** A public task-layer program on a fresh `HarnessClock` under `Runtime.runVirtual` on a fresh
single-worker executor (`Sched.Executor.new LeanIn.Task.Item 256 1`), with the root fired with the worker-0
owner-stop capability, current owner identity and owner-route table.

**Boundary.** `Submitted.start`/`take?`/`waiterCount`, `SelectArm.submitted`/`.timer`/`.deadline`,
`selectOwner` and plain `select`, observed through `record:ownerlanearms|case=OA1|...`.

**Given.** A deterministic gate-controlled `Task.Async Nat` op (`11`/`22`/`33` behind a fresh `Join Unit`
gate), a parked select with submitted + relative-timer + absolute-deadline arms, a fresh `HarnessClock`, and a
spawned select child that resolves its start gate before entering select.

**When.** (a) The submitted op completes while parked; (b) the timer wins while the submitted op is pending, the
op then completes, and the same `Submitted` is re-armed next turn; (c) the selecting task is cancelled while
parked and the op then completes; (d) a spent slot is re-armed through `selectOwner` and placed beside a ready
cell arm in plain `select`.

**Then.** Fields bound in order: `aPreWc aPrePend aWinner aCont aWcPost aPendPost aTakeAfter | bPreWc bPrePend
bWinner bCont bPendPost bWcPost bTakePending bRearmWinner bRearmCont bTakeAfterRearm | cPreWc cPrePend
cCancelValue cCont cWcPost cPendPost cRearmWinner | dRefusal dWcAfter dPendAfter dPlanWinner dPlanWc dPlanTake
dExtra`. The affirmative pre-winner readings are positive (`aPreWc=1`, `bPreWc=1`, `cPreWc=1`, pending `> 0`);
episode (a) has one winner `ok:submitted:11`, one continuation, zero post-winner submitted waiters and pending
timers, and `take?` returns `none` after consumption; episode (b) has `ok:timer`, one continuation, pending `0`,
submitted waiter `0`, `take?` `none` while the op is pending, `ok:submitted:22` on the same slot next turn, one
re-arm continuation and no second value after consumption; episode (c) returns the cancelled value, runs zero
continuations, leaves submitted waiter `0` and pending `0`, and the same slot later yields `ok:submitted:33`;
episode (d) refuses the spent slot with `err:spentSubmitted:selectOwner`, registers nothing (`dWcAfter=0`,
`dPendAfter=0`), plain `select` skips the spent arm and returns `cell:cellReady` with waiter count `0` and no
re-delivery/consumption, and the same-run negative control `dExtra=0` binds no second continuation value.

**Same-run controls.** Positive pre-winner waiter/pending readings in all three parked episodes; post-withdrawal
zeros; successful re-arms; a negative continuation counter that must remain zero.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base observation
above. **Mock shape.** Fresh single-worker executor under `Runtime.runVirtual`, fresh `HarnessClock`, explicit
`Task.Join` gates and witness cells; no live clock, network or external system.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA1`.

## OA2 — Owner-lane placement and typed wrong-lane refusals with no shared fallback

**Actor.** An owner-lane actor on worker 0 of a two-worker metered executor (`Runtime.Executor.newMetered 256 2`,
`Runtime.startCarriers e 2`, `Runtime.Spawn.spawnCallerLane e actor`), an off-owner step on worker 1 launched via
public `Runtime.fired` + `Sched.Executor.tryPushPinnedRaw`, a foreign slot submitted on a separate one-worker
executor under `Runtime.runVirtual`, and synthetic contexts built from public `Task.Ctx.unbound` and public
`Ctx` record updates inside a `Task.Async.step` wrapper.

**Boundary.** `Submitted.start`, `selectOwner`, `OwnerArmRefusal` and the owner-lane route checks, observed
through `record:ownerlanearms|case=OA2|...`.

**Given.** A worker-0 owner lane, a gated submitted op and a ready gate, a slot owned on worker 0, a slot from
another executor, and contexts with no owner capability, no lane identity, no recorded owner route, or a
capability minted for another worker.

**When.** The owner lane runs a control `selectOwner`; worker 1 attempts `selectOwner` on the worker-0 slot; the
actor runs `selectOwner`/`Submitted.start` under the capability-mismatch, no-route, no-capability and
no-identity contexts; the actor runs `selectOwner` with the foreign slot; and the worker-0 slot is later re-armed
and resolved on its owner lane.

**Then.** Fields bound in order: `failureVoice ownerWorker ownerTokenSame | ctlWinner ctlWorker ctlTokenSame
ctlCont | wrongRefusal wrongPending wrongWcBefore wrongWcAfter wrongRearmWinner | mismatchRefusal mismatchPending
| foreignRefusal foreignTake | unboundSelect unboundStart noLaneSelect noLaneStart noRouteSelect noRouteStart |
refusalPending extraOk`. `failureVoice=none`; the owner control returns `ok:submitted:7` with continuation worker
`0` and matching executor token; the worker-1 attempt returns `err:wrongLane:selectOwner:1:0` with no timer armed
and unchanged waiter count `0`, and the owner lane later retrieves `ok:submitted:8`; the mismatch attempt returns
`err:ownerCapabilityMismatch:selectOwner:0` with no timer pending; the foreign slot returns
`err:foreignSubmitted:selectOwner:0:0` and remains unconsumed (`foreignTake=some:5`); synthetic unbound contexts
return `err:noOwnerCapability:selectOwner` and `err:noOwnerCapability:Submitted.start`; the capability-carrying
but identity-less context returns `err:noLaneIdentity` for both; the no-route context returns
`err:noOwnerRoute` for both; `refusalPending=0` and `extraOk=0` show no refused call armed a timer or ran a
continuation.

**Same-run controls.** Owner-lane success beside each refusal; unchanged waiter counts and zero pending; the
refused slot's later owner-lane result; a counter for any unexpected `.ok` result that must stay zero.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base observation
above. **Mock shape.** Per the shared mock shape; loopback is unused and a fresh `HarnessClock` supplies the
timer arms of refusal attempts (whose pending count must stay zero); no live clock, external network, model or
private state.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA2`.

## OA3 — UDP retained receive wait-any-of and losing-arm no-loss over loopback

**Actor.** An owner-lane actor on worker 0 with `Udp.PinnedClient` handles opened on `127.0.0.1` ephemeral
loopback ports, a local loopback sender handle, a fresh `HarnessClock`, and an `Mpsc` mailbox queue with a
strict `SharedWake` registration attached through `Mpsc.attachOwner`.

**Boundary.** `Submitted.start (PinnedClient.recvFromWith? pc clock {maxSize := 64, deadline := none, stop :=
none})`, `Submitted.start (Mpsc.awaitOwner q)`, `SelectArm.submitted`/`.timer`/`.deadline`/`selectOwner`.

**Given.** One admitted receive with no stop handle and no per-command deadline, a same-process loopback peer,
a mailbox queue, and fresh receivers per episode.

**When.** (a) A datagram wins; (b) a timer wins while a receive is in flight, then the peer sends and the same
`Submitted` is re-armed next turn; (b-mail) a mailbox wake wins while another receive is in flight, then the peer
sends and the same `Submitted` is re-armed; (c) a receive completes before an earlier expired-deadline arm wins
(completion confirmed through a public witness gate resolved by a wrapper around `recvFromWith?`, with no private
peek); (d) a second concurrent `recvFromWith?` is attempted while the first is in flight, then the first is
settled and a fresh receive is issued.

**Then.** Fields bound in order: `failureVoice ownerWorker ownerTokenSame | aPreWc aPrePend aWinner aCont
aWcPost aPendPost | bPreWc bPrePend bWinner bCont bPendPost bWcPost bTakeAfterTimer bRearmWinner bRearmCont
bTakeAfterRearm | mPreWc mPreMailWc mPrePend mOfferControl mOfferData mWinner mCont mPendPost mWcPost
mTakeAfterWinner mRearmWinner mRearmCont | cWinner cCont cPendPost cWcPost cRearmWinner cTakeAfterRearm |
dPreWc dPrePend dBusyOutcome dBusyKind dWinner dCont dPendPost dFreshOutcome dFreshKind`, followed by the
twelve observations for each receive prefix `aRecv`, `bRearmRecv`, `mRearmRecv`, `cRearmRecv`, `dRecv`,
`dFreshRecv`: `<p>Outcome <p>ErrorKind <p>SentHex <p>SentLen <p>PayloadHex <p>PayloadLen <p>SrcHost <p>SrcPort
<p>SenderHost <p>SenderPort <p>DatagramSize <p>Truncated`. Positive pre-winner waiter and pending readings are
recorded (`aPreWc=1`, `bPreWc=1`, `mPreWc=1`, `mPreMailWc=1`, `dPreWc=1`, pending `>0`). Each full receive has
`Outcome=ok`, `ErrorKind=none`, matching sent/payload hex with hex length derived from its own length field, payload
length = sent length = `DatagramSize`, `Truncated=no`, loopback source host/port equal to the bound sender
endpoint, and winner `ok:recv:ok:<PayloadLen>`. The timer win has `ok:timer`, continuation count `1` and pending
`0`; the losing receive waiter count is `0` and the same slot re-arms to recover the datagram exactly once
(`bTakeAfterTimer=none`, `bRearmWinner=ok:recv:ok:<len>`, `bTakeAfterRearm=none`); the mailbox win has
`ok:mail:work` with `mPendPost=0` and its re-arm recovers the datagram exactly once; the expired-deadline arm
returns `ok:deadline` and leaves the pre-completed submitted slot unconsumed (`cWcPost=0`, next-turn
`ok:recv:ok:<len>`, `cTakeAfterRearm=none`); the concurrent second receive returns `dBusyOutcome=error`,
`dBusyKind=busy` while the first wins its datagram and a fresh receive after settlement succeeds
(`dFreshOutcome=ok`, `dFreshKind=none`). No stop handle is supplied (`stop := none`) and no per-command stop
token is toggled; the control passes carry `deadline := none` and `stop := none`.

**Same-run controls.** Positive pre-winner waiter/pending counts; accepted offers; an explicit `.busy` control;
a fresh receive after settlement; a public witness gate confirming pre-completion; a timer-pending zero after a
timer win.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base observation
above. **Mock shape.** Per the shared mock shape; same-process `127.0.0.1` loopback `PinnedClient` handles
opened on the owner lane, fresh `HarnessClock`, strict `SharedWake`/`Mpsc.attachOwner` mailbox; no live clock,
external network, model or private state.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA3`.

## OA4 — Close, stop, deadline teardown and selecting-task cancel settle exactly once without losing a datagram

**Actor.** An owner-lane actor on worker 0 with fresh `Udp.PinnedClient` receiver/sender handles on
`127.0.0.1` ephemeral loopback ports and a fresh `HarnessClock`, plus caller-owned public `Task.Task Unit` stop
handles built from fresh `Task.Join`/`Task.Cancel`.

**Boundary.** `PinnedClient.close`, `recvFromWith?`'s existing `stop` and `deadline` controls, `Submitted`,
`selectOwner`, `Task.Task.cancel`.

**Given.** Parked wait-any-of selects with submitted receive + timer + deadline arms in separate episodes; a
receive deadline on the supplied harness clock; a teardown stop handle.

**When.** (a) Close the receiver on the owner lane while a select is parked, then close again, take and attempt
a second `selectOwner`; (b) send a datagram from the peer, fire the stop handle, start the receive with that
fired stop handle behind a gate op (the reader is still spawned and buffers the datagram) and park the select,
then resolve the gate and after settlement take a fresh receive; (c) send a datagram and advance the harness
clock past the receive deadline while the select is parked, then take a fresh receive; (d) park a select,
attempt a concurrent receive (`.busy`), cancel the selecting task, send a datagram and re-arm the same slot.

**Then.** Fields bound in order: `failureVoice ownerWorker ownerTokenSame | aPreWc aPrePend aWinner aErrorKind
aCont aPendPost aWcPost aTakeAfter aCloseFirst aCloseAgain aSecondSelect | bPreWc bPrePend bWinner bErrorKind
bCont bPendPost bWcPost bContFinal | cPreWc cPrePend cWinner cErrorKind cCont cPendPost cWcPost | dPreWc
dPrePend dBusyOutcome dBusyKind dCancelValue dCont dWcPost dPendPost dRearmWinner dRearmCont`, followed by the
twelve receive observations for prefixes `bFreshRecv`, `cFreshRecv`, `dRearmRecv`. Positive pre-action
waiter/timer counts are recorded in every episode. Close settles the winning recv arm exactly once as
`ok:recv:error:closed` with error kind `closed`, continuation count `1`, pending `0`, waiter `0`, `take?`
`none`, close idempotent (`aCloseFirst=ok`, `aCloseAgain=ok`), and a later `selectOwner` refused as
`err:spentSubmitted:selectOwner`. Stop settles once as `ok:recv:error:cancelled`, pending `0`, waiter `0`,
repeated stop inert (`bContFinal=1`), and the fresh receive returns the preserved datagram
(`bFreshRecvOutcome=ok` with full matching payload). Deadline settles once as `ok:recv:error:deadline`, pending
`0`, waiter `0`, and the fresh receive returns the preserved datagram (`cFreshRecvOutcome=ok` with full matching
payload). Cancelling the selecting task runs no continuation (`dCont=0`), withdraws its waiter and retires its
timers (`dWcPost=0`, `dPendPost=0`), the concurrent receive was `.busy`, and the accepted read completes later
so the same slot re-arms to recover the datagram (`dRearmWinner=ok:recv:ok:<len>`, full receive match).

**Same-run controls.** Positive pre-action waiter/pending readings; `.busy` concurrent receive; fresh receive
after stop/deadline; compare close-repeat and repeated-stop continuation count.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base observation
above. **Mock shape.** Per the shared mock shape; loopback `PinnedClient` pair, fresh `HarnessClock`, public stop
handles; no live clock, external network, model or private state.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA4`.

## OA5 — Mailbox wake and bounded control-priority owner turn

**Actor.** An owner-lane actor on worker 0 of a two-worker metered executor over `Mpsc` queues with a strict
`WakeRegistration.target` obtained from public `SharedWake.new e 0` / `SharedWake.attach` and attached via
`Mpsc.attachOwner`, with control/data producers offering items.

**Boundary.** `Submitted.start (Mpsc.awaitOwner q)`, `selectOwner`, `MpscControl.turn`, and public `Mpsc.*`
operations.

**Given.** Queues with attached strict owner wake routes, a parked wait-any-of with mailbox Submitted arm beside
timer and deadline arms, late control/data offers, a fresh queue with three control and three data items, and
sealed/closed queues.

**When.** (a) Control and data items are offered, waking the mailbox arm; (b) a timer wins while the mailbox
await is pending and control arrives later; (c) the actor drains two turns with `MpscControl.turn q maxControl
maxData keepaliveDue`; (d) sealed and closed queues are waited on through the submitted mailbox arm.

**Then.** Fields bound in order: `failureVoice ownerWorker ownerTokenSame | aPreWc aPrePend aOwnerArmed
aOfferControl aOfferData aWinner aCont aContWorker aContTokenSame aPendPost aWcPost aTakeAfter | bPreWc
bPrePend bOwnerArmed bWinner bCont bPendPost bWcPost bTakePending bOfferLate bRearmWinner bRearmCont bTurnControl
bTurnData | cOfferControl cOfferData cT1Control cT1Data cT1Keepalive cT1Phase cT1RemainControl cT1RemainData
cT1InFlight cT1SettleRemain cT2Control cT2Data cT2Keepalive cT2Phase cT2RemainControl cT2RemainData cT2InFlight
cT2SettleRemain | dSealedWinner dSealedCont dClosedWinner dClosedCont`. Positive pre-wake waiter/pending readings
and owner wake armed (`aOwnerArmed=yes`, `bOwnerArmed=yes`) are recorded; offers are accepted; the mailbox arm
returns `ok:mail:work` on the owner lane (`aContWorker=0`, `aContTokenSame=yes`), its timer retired and waiter
withdrawn, consumed once; the timer win is `ok:timer` with pending `0` and the losing mailbox await is not
cancelled: after a late control offer `7`, the same slot re-arms to `ok:mail:work` and `bTurnControl=7` drains
the retained control item with no data; control/data offers are accepted; turn 1 takes bounded FIFO control
`1,2` and bounded FIFO data `10,11`, echoes `keepaliveDue=yes`, reports public phase `open`, leaves one control
and one data item for turn 2, charges 4 in-flight items and settles them to zero; turn 2 takes `3` and `12`,
echoes `keepaliveDue=no`, leaves counts zero, charges 2 in-flight items and settles to zero; the bounded batch
leaves control for the next turn (`cT1RemainControl > 0`); sealed and closed queues return `ok:mail:sealed` and
`ok:mail:closed` with one continuation each.

**Same-run controls.** Positive pre-wake waiter/pending/armed readings; accepted offers; retained turn item;
turn-1 remaining counts positive and turn-2 drain; in-flight charged and settled counts; unknown `keepaliveDue`
echoes.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base observation
above. **Mock shape.** Per the shared mock shape; `Mpsc` with `SharedWake` strict registration, explicit guard
gates and clock; no live clock, network, model or private state.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA5`.

## OA6 — Absolute deadline readiness, timer retirement, idle park and zero-length edges

**Actor.** A public task-layer program on a fresh `HarnessClock` under `Runtime.runVirtual` on a fresh
single-worker executor for the timer/deadline arms, and the two-worker owner-lane entry
(`Runtime.startCarriers e 2` + `Runtime.Spawn.spawnCallerLane e actor`) with a fresh `PinnedClient` loopback
pair for the zero-length receive.

**Boundary.** `SelectArm.deadline`, `SelectArm.submitted` (zero-length receive), `selectOwner`,
`HarnessClock.pending`/`advance`, `PinnedClient.recvFromWith?` with `maxSize = 0`.

**Given.** A warmed harness instant (`now0 > 0`), resolved cell and pre-completed submitted arms, future
deadlines with 10 ms and 1 ns remainders, an idle unresolved cell, a fresh loopback peer, and a `maxSize = 0`
receive of a nonempty datagram.

**When.** (a) A deadline at `now` and one at `now - 1` are armed beside resolved cell/pre-completed submitted
arms with list order varying; (b) a future deadline is armed with all other arms idle and `HarnessClock.pending`
is checkpointed before and after explicit yield witnesses, then advanced; (b2) a deadline at `now + 1 ns` is
armed and advanced; (c) a resolved cell wins while a later future deadline is armed and a subsequent advance
occurs; (u) a `maxSize = 0` receive wins a nonempty datagram over loopback and a fresh receive follows.

**Then.** Fields bound in order: `failureVoice now0 | d1Winner d2Winner d3Winner d4Winner d3TakeAfter d4TakeAfter
d1Pending d2Pending d3Pending d4Pending dAdvanceAfter | bPrePending bAfterWaitPending bAfterWaitCont bAdvance
bWinner bCont bContPend bPendingAfter bAdvanceAgain | b2NowAtArm b2AtNanos b2PrePending b2Advance b2Winner
b2Cont b2NowAfter b2PendingAfter b2AdvanceAgain | cPrePending cCellWc cWinner cCont cContPend cLateAdvance
cLateCont cPendingAfter | uPreWc uPrePend uWinner uCont uPendPost uWcPost uSecondOutcome uSecondKind
uOwnerWorker uOwnerTokenSame`, followed by the twelve receive observations for `uRecv` and `uSecondRecv`.
Immediate expiries win in list order without arming timers (`ok:deadlineNow`, `ok:cell:cellReady`,
`ok:deadlinePast` while the losing pre-completed submitted slot remains unconsumed `some:41`, `ok:submitted:42`
consuming once), all pending counts `0` and the later advance `no`. The parked future deadline holds exactly one
pending timer across checkpoints with no fire before advance (`bPrePending=1`, `bAfterWaitPending=1`,
`bAfterWaitCont=0`), advance returns `yes`, delivers `onFire` `ok:deadline10`, leaves continuation check pending
`0`, and a later advance is `no`. The 1 ns remainder binds `b2AtNanos - b2NowAtArm = 1` with `b2NowAtArm <
b2AtNanos`, arms one pending timer, advances to the 1 ms ceiling (`b2NowAfter - b2NowAtArm = 1000000 >=
b2AtNanos - b2NowAtArm`), delivers `ok:deadlineDelta`, leaves pending `0`, and a later advance is `no`. A cell
winner `ok:cell:5` retires its losing future deadline before its continuation (pending `0`), the later advance is
`no`, continuation count stays `1`, and pending stays `0`. The zero-length receive reports winner
`ok:recv:ok:0`, `uRecvOutcome=ok`, `uRecvErrorKind=none`, `uRecvPayloadHex=none`, `uRecvPayloadLen=0`,
`uRecvDatagramSize = uRecvSentLen > 0`, `uRecvTruncated=yes`, matching loopback source/sender endpoint, and the
second receive returns its full payload (`uSecondRecvOutcome=ok`, full receive match).

**Same-run controls.** Positive pre-winner waiter/pending counts; a pre-advance no-fire continuation count; a
public fresh receive after the zero-length edge; exact ceiling/instant relations; negative no-late-fire
advances.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base observation
above. **Mock shape.** Per the shared mock shape; fresh single-worker virtual driver for the timer/deadline
episodes, two-worker carrier driver with loopback `PinnedClient` pair for the zero-length receive, fresh
`HarnessClock`, explicit Join/witness gates; no live clock, external network, model or private state.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA6`.

## OA7 — Owner-route placement under a foreign/shared resume context and no shared fallback on refused owner admission

**Actor.** An owner-lane actor on worker 0 of a two-worker metered executor (`Runtime.Executor.newMetered 256 2`,
`Runtime.startCarriers e 2`, `Runtime.Spawn.spawnCallerLane e actor`), with public `Ctx` record-update wrappers
inside `Task.Async.step` and `AtomicUInt64` observation counters.

**Boundary.** `Submitted.start`, `selectOwner`, `OwnerArmRefusal`, the captured owner route versus
`ctx.resume`/`ctx.routeAt`/`ctx.resumeShared`, and `recvFromWith?`'s internally spawned reader.

**Given.** A real owner-lane context whose `resume`, `routeAt` and `resumeShared` are replaced by a counting
proxy over `Runtime.sharedPush e` while `ownerStop`, current identity and `ownerWake` remain the real lane's; a
gated `Task.Async` op that uses `ctx.resume` and `Task.Async.spawn` to start a child and complete; a
`recvFromWith?` retained-reader-shaped op; a timer/deadline select; and a second context whose `ownerWake`
admission always returns `.refused` while its resume/routeAt/resumeShared proxy the same counting push.

**When.** (a) The actor starts the gated op and the retained-reader op under the foreign resume context, parks
`selectOwner` over a submitted arm plus timer/deadline, advances the harness clock, completes the gated op, and
sends a loopback datagram to the retained receive; (b) it starts a never-completing op under the refusing
context, parks a select over that submitted arm plus timer/deadline, advances the clock to a witness timer gate,
then cancels the selecting task.

**Then.** Fields bound in order: `failureVoice ownerTid ownerWorker ownerTokenSame | aTimerPreWc aTimerPrePend
aTimerWinner aTimerCont aTimerWorker aTimerTokenSame aTimerPendPost | aOpWinner aOpCont aOpWorker aOpTokenSame
aOpOpWorker aOpOpTokenSame aOpChildWorker aOpChildTokenSame aOpActionTid aOpTakeAfter | aRecvPreWc aRecvPrePend
aRecvWinner aRecvCont aRecvWorker aRecvTokenSame aRecvPendPost | aForeignPushes | bPreWc bPrePend bWinnerCont
bCancelValue bWcPost bPendPost bForeignPushes bRefusedRouteCalls`, followed by the twelve receive observations
for `aRecv`. Under the foreign resume context, the timer/deadline fire and winner delivery run on owner worker
`0` with matching executor token, the op and its spawned child run on worker `0` with matching tokens, the
`ctx.resume` action item runs on the owner thread (`aOpActionTid = ownerTid`), the op winner is `ok:num:77`, the
retained-reader op completes and its recv winner is `ok:recv:ok:<len>` with full matching payload on worker `0`,
and the foreign/shared proxy count stays `0` throughout (`aForeignPushes=0`). Under the refusing owner route,
the select parks with positive waiter/pending readings, the witness gate lets the due timer fire, the refused
owner route is consulted (`bRefusedRouteCalls > 0`) while the shared fallback count stays `0`
(`bForeignPushes=0`), no continuation runs (`bWinnerCont=0`), and cancellation yields the cancelled value with
waiter and timer retired (`bWcPost=0`, `bPendPost=0`).

**Same-run controls.** Positive pre-winner waiter/pending readings; owner-lane continuation workers and tokens;
the counting foreign/shared push staying zero; the refusing route call count positive while the shared fallback
count stays zero; no-continuation negative control.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base observation
above. **Mock shape.** Per the shared mock shape; two-worker metered executor, loopback pair, fresh
`HarnessClock`, a witness timer on that clock for the refusing-route gate, public `Ctx` record updates and
`AtomicUInt64` counters; no live clock, external network, model or private state.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA7`.

## OA8 — Competing consumers share one atomic claim across take? and select winners

**Actor.** A public task-layer program on a fresh `HarnessClock` under `Runtime.runVirtual` on a fresh
single-worker executor (`Sched.Executor.new LeanIn.Task.Item 256 1`), with the root fired with the worker-0
owner-stop capability, current owner identity and owner-route table.

**Boundary.** `Submitted.start`/`take?`/`waiterCount`, `SelectArm.submitted`/`.cell`/`.timer`, `selectOwner`,
plain `select`, observed through `record:ownerlanearms|case=OA8|...`.

**Given.** Gated `Submitted Nat` ops (values 101–105), unresolved cell arms, a fresh `HarnessClock`, and witness
cells resolved by an op before its return where the `take?`-versus-selector ordering is observed.

**When.** (a) Two `selectOwner`s park on one retained slot with cell arms and timers, then the op completes;
(b1) a parked `selectOwner` races a `take?` called on the uncompleted slot, then the op completes; (b2) a parked
`selectOwner` races a `take?` called after the op's witness confirms completion and before the selector's waiter
runs; (c) a parked plain `select` over submitted + future timer loses the claim to `take?`, then its timer
becomes ready; (d) a selecting task is cancelled while the op is pending, then the op completes and a later
`selectOwner` claims the value.

**Then.** Fields bound in order: `aPreWc aPrePend aCellWcPre aOutcome1 aOutcome2 aValueDeliveries aSpentRefusals
aOtherOutcomes aTakeAfter aWcPost aCellWcPost aPendPost | b1PreWc b1PrePend b1Take b1Outcome b1Cont b1WcPost
b1PendPost | b2PreWc b2PrePend b2Take b2Outcome b2Cont b2WcPost b2PendPost | cPreWc cPrePend cTake
cPendingAfterLost cAdvance cTimerWinner cTimerCont cWcPost cPendPost cTakeAfter | dPreWc dPrePend
dCancelledValue dCancelledDelivered dCancelledWcPost dCancelledPendPost dRearmWinner dRearmCont dTakeAfter`.
Affirmative pre-winner readings are positive (`aPreWc=2`, `aCellWcPre=2`, `b1PreWc=1`, `b2PreWc=1`, `cPreWc=1`,
`dPreWc=1`, pending counts positive). Episode (a): exactly one value delivery (`aValueDeliveries=1`, one of
`aOutcome1`/`aOutcome2` is `ok:submitted:101`) and exactly one typed refusal (`aSpentRefusals=1`, the other is
`err:spentSubmitted:selectOwner`) with no other outcome; `take?` returns `none`, waiter count `0`, both cell-arm
waiters withdrawn (`aCellWcPost=0`) and timers retired (`aPendPost=0`). Episode (b1): the losing `take?` returns
`none` while the parked selector delivers `ok:submitted:102` with one continuation, waiter `0` and timer `0`.
Episode (b2): the winning `take?` returns `some:103` while the parked selector withdraws its arms/timer, runs no
continuation and settles `err:spentSubmitted:selectOwner`, waiter `0` and timer `0`. Episode (c): `take?` returns
`some:104`, the lost claim leaves the other timer registered (`cPendingAfterLost=1`), advancing fires it
(`cAdvance=yes`) and the plain select returns `ok:timer` with one continuation, waiter `0`, timer `0` and no
duplicate (`cTakeAfter=none`). Episode (d): cancellation returns `cancelled` with zero deliveries
(`dCancelledDelivered=0`), waiter `0` and timer `0`; after the op completes a later `selectOwner` claims
`ok:submitted:105` once with one continuation and `take?` then returns `none`.

**Same-run controls.** Positive pre-completion parked waiter/cell-waiter/pending readings in every episode;
multiset/count assertions for the scheduling-dependent winner identity (one value, one `.spentSubmitted`, one
`none`) rather than which selector won; a witness cell confirming pre-completion for the `take?`-wins order; a
checkpoint after the lost plain-select claim showing the timer still armed; post-withdrawal zero waits and
timers; detector near-miss record rejection in the shell binder.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base observation
above (the API is the same public boundary, and the private competing-claim helper under the slot mutex adds no
public declaration, so the existing absence evidence and controls stand and no reconstructed cut is staged).
**Mock shape.** Per the shared mock shape; fresh single-worker executor under `Runtime.runVirtual`, fresh
`HarnessClock`, explicit `Task.Join` gates/witness cells and public `selectOwner`/`select`/`take?` only; no live
clock, network, model or private state.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA8`.

## OA9 — Claim-before-pendingWin: no deferred losing claim and already-registered ready arms remain eligible

**Actor.** A public task-layer program on a fresh `HarnessClock` under `Runtime.runVirtual` on a fresh
single-worker executor (`Sched.Executor.new LeanIn.Task.Item 256 1`), with the root fired with the worker-0
owner-stop capability, current owner identity and owner-route table.

**Boundary.** Plain `select` over `.submitted` + `.cell`/`.submitted` arms and the shared `Submitted` atomic
claim, observed through `record:ownerlanearms|case=OA9|...`.

**Given.** Gated `Submitted Nat` ops (values 201–205), a pending cell arm, a ready cell, a fresh
`HarnessClock`, and witness cells resolved by an op before its return where the `take?`-versus-selector
ordering is observed.

**When.** (a) A parked plain `select` over pending submitted A (201), a pending cell arm C and a timer has A
complete and lose the claim to `take?`, then C resolves; (b) a plain `select` over pending submitted A (202),
a timer and an already-ready submitted B (203) at call wins on B, then A later completes; (c) a submitted arm
C (204) is ready and taken through `take?` before the plain `select` call, so it is spent at the
registration barrier, with an already-ready submitted arm D (205) next, a pending cell and a timer after it.

**Then.** Fields bound in order: `aPreSlotWc aPreCellWc aPrePend aTake aPendAfterLost aContBeforeC | aWinner
aCont aPendPost aSlotWcPost aCellWcPost aTakeAfter | bPreTakeA bWinner bCont bPendPost bSlotAWcPost
bSlotBWcPost bTakeBAfter bSlotAWcAfterA bTakeA bTakeAAfter | cSpentTake cWinner cCont cPendPost cSlotDWcPost
cLaterCellWc cTakeAfterD cTakeAfterC`. Affirmative pre-winner readings are positive (`aPreSlotWc=1`,
`aPreCellWc=1`, pending `>0`). Episode (a): `take?` returns `some:201`, the lost claim leaves the timer armed
(`aPendAfterLost=1`) and the select parked with no continuation (`aContBeforeC=0`), then resolving C makes the
plain select return `ok:cell:cellReady` with one continuation, waiter counts `0`, timer pending `0` and no
duplicate A (`aTakeAfter=none`). Episode (b): the pending A has no value before the call (`bPreTakeA=none`),
the already-ready B wins with `ok:submittedB:203` and one continuation, the timer is retired (`bPendPost=0`),
A's waiter and B's waiter counts are `0`, B is consumed once (`bTakeBAfter=none`), A's later completion
registers nothing (`bSlotAWcAfterA=0`) and remains available once to `take?` (`bTakeA=some:202`,
`bTakeAAfter=none`). Episode (c): the pre-taken arm returns `some:204`, the spent arm is skipped in list order,
the next ready submitted arm D wins with `ok:submittedD:205` and one continuation, its waiter is retired and
consumed once (`cTakeAfterD=none`), the later pending cell is not registered (`cLaterCellWc=0`), the later
timer is not armed (`cPendPost=0`), and the skipped spent slot is not re-delivered (`cTakeAfterC=none`).

**Same-run controls.** Positive pre-winner waiter/pending readings while the plain select is parked; a
post-lost-claim timer-pending reading and zero pre-C continuation count; a witness cell confirming the
selector's pre-completion ordering against `take?`; pre-take controls on the pending and spent slots;
post-withdrawal zero waits/timers; detector near-miss record rejection in the shell binder.

**Base observation.** `new surface` at `1802e32111583c4bc64c9fd4295a5ba3c95e2b82`; see the shared base
observation above (the API is the same public boundary, and the private claim-before-pendingWin winner changes
add no public declaration, so the existing absence evidence and controls stand and no reconstructed cut is
staged). **Mock shape.** Per the shared mock shape; fresh single-worker executor under `Runtime.runVirtual`,
fresh `HarnessClock`, explicit `Task.Join` gates/witness cells and public `select`/`take?`/`waiterCount` only;
no live clock, network, model or private state.

**Paths and focused command.** Doc `tests/owner-lane-arms-contract.md`; fixture
`tests/owner-lane-arms-contract.sh`; driver `tests/owner-lane-arms-contract.lean`; command
`nix develop -c bash tests/owner-lane-arms-contract.sh OA9`.

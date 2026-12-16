# The persistent-read probe contract

The persistent-read probe clears the replacement selection API — `LeanIn.Runtime.SelectArm`,
`LeanIn.Runtime.select`, `LeanIn.Task.Join.waiterCount` and `LeanIn.Task.Join.value?` with the public
`Runtime.HarnessClock` — against the bounded-waiter rule before the old selection path is removed. One
persistent read completion cell (`Task.Join ByteArray`) is held unresolved across repeated cycles; each cycle
selects the read cell together with losing wake and harness-timer arms mapped into a common result type. At
quiescent checkpoints before the read resolves, the retained read-cell waiters stay bounded, no read payload is
created or lost, and loser registrations (cell waiters and timer wheel entries) are retired synchronously at the
winning continuation. After the read resolves once, the read cell yields its exact payload once and the read arm
callback runs once.

This page pins two public-boundary scenarios over the `controls --persistent-read-probe <scenario>` record
mode: PR1 — pre-resolution quiescent checkpoint with live payloads 0 and waiters 1, then loser retirement
clears them; and PR2 — repeated losing cycles against one persistent read cell keep live payloads 0 and waiters
bounded.

## Interface boundary

Every scenario drives the public `LeanIn.Runtime` surface through the public `controls` executable's
`--persistent-read-probe <scenario>` mode:

```lean
namespace LeanIn.Runtime
inductive SelectArm (ρ : Type) where
  | cell {α : Type} (cell : Task.Join α) (onValue : α → ρ)
  | timer (clock : Clock) (delay : Std.Time.Millisecond.Offset) (onFire : ρ)

def select {ρ : Type} (arm : SelectArm ρ) (arms : List (SelectArm ρ)) : Task.Async ρ

def HarnessClock.new : IO HarnessClock
def HarnessClock.clock (hc : HarnessClock) : Clock
def HarnessClock.pending (hc : HarnessClock) : IO Nat
end

namespace LeanIn.Task
def Join.new : IO (Join α)
def Join.resolved (α := α) (x : α) : IO (Join α)
def Join.value? (j : Join α) : IO (Option α)
def Join.resolve (j : Join α) (push : TaskPush α) (x : α) : IO Unit
def Join.resolveFirst (j : Join α) (push : TaskPush α) (x : α) : IO Unit
def Join.waiterCount (j : Join α) : IO Nat
end
```

The control uses only public operations: `Runtime.select`, the `SelectArm` constructors, `Task.Join.new`,
`Join.resolved`, `Join.value?`, `Join.resolve`, `Join.resolveFirst`, `Join.waiterCount`, `Task.Async.spawn`/
`await`/`push`, `Task.EAsync.ofAsync`, and `Runtime.HarnessClock.*`. No scenario reads private fields, uses a
private field accessor, or depends on a test-only seam in the library. The control reads the boundary through
three public observables:

- **live payloads** — `Join.value?` on the persistent read cell (`none` = 0, `some` = 1) together with the
  control's own ledger of read-arm `onValue` deliveries; before the read resolves both are 0, and after
  explicit resolution the cell holds one payload and the read arm callback has run once with it;
- **waiters** — `Join.waiterCount` on the persistent read cell, reporting retained waiter registrations at
  quiescent checkpoints; the affirmative control before resolution parks one select arm on the read cell and
  observes count 1;
- **timer pending** — `HarnessClock.pending` when a timer arm is armed; before loser retirement it is 1, at the
  post-winner checkpoint it is 0.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/persistent-read-probe.sh PR1
nix develop -c bash tests/persistent-read-probe.sh PR2
```

The fixture builds the `controls` executable as setup (`lake build controls`) and runs
`lake exe controls --persistent-read-probe <scenario>` under an external watchdog. The selector names the
scenario; no argument or an unknown selector is a setup error. The control reports observations: once it has
produced its scenario record it exits successfully, and every claim about those observations is asserted in the
shell at its own named assertion. An outcome that does not hold therefore fails the selected scenario's `Then`
(exit `1`); only a missing, repeated or malformed record or field, a non-running executable, a failed build or
run, or a watchdog expiry is a setup condition (exit `2`).

## Output grammar

The control writes the baseline header and, for the selected scenario, one record or one setup failure marker.
It emits no stage markers in this mode.

- **Baseline header.** Every invocation prints the exact line `controls for the bridge axioms` before any
  observation. A run that omits it did not reach the control mode and is a setup error.
- **Record.** Exactly `record:persistentread|case=<scenario>|<key>=<value>|...`: one line, fields joined by
  `|` with no trailing `|`, each `<key>` present exactly once, and each value free of `|` and of a newline
  (setup error text escapes `|` and a newline). It is printed only after every observation it names has been
  taken. It is the only line the driver selects: the line carrying
  `record:persistentread|case=<scenario>|`, with defensive filters for `|setupError=` and `|stage=`. Zero
  records, or more than one, is a setup condition (`2`), never a `Then` that failed or held.
- **Setup failure marker.** Exactly `record:persistentread|case=<scenario>|setupError=<text>` when the control
  could not complete the scenario (for example a caught program error). It is not a record — no `Then` was
  observed — so the driver reports setup (`2`) and prints the marker, never a red or a pass. The marker shares
  the record prefix, so the driver detects it before selecting a record and also excludes it from the record
  lines.

## Exit codes

| status | meaning |
| ------ | ------- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields: a live-payload count, waiter count, timer pending count, payload delivery count, winning tag or value, payload equality or payload hex did not equal its expected value |
| 2 | a setup condition before the assertion: the target did not build or run, the baseline header or record is missing, repeated or malformed, a field is absent, repeated, empty, not a decimal count or not the expected hex/sequence shape where one is defined, the selector is unknown, or the external watchdog expired |

Exit `2` is never a check result: the run did not reach the assertion. The watchdog bounds the invocation only;
it neither reads a clock towards any relation nor supplies a `Then`.

## Shared base observation (Reachability: new surface)

The base revision is `b5d23e7d5781085198bfaa452b1230e7310e7d54`. The intended persistent-read-probe boundary
and the replacement selection API it clears are genuinely absent at that base under any name. The base
observation was taken from an isolated checkout extracted with
`git archive b5d23e7d5781085198bfaa452b1230e7310e7d54 | tar -x -C <fresh temporary directory outside the repository>`,
with the base modules' own interpreter loader built in that copy for the compile probe. It carries two
separately named roles on the same detector:

- **Absence evidence (compile probe).** In the isolated base checkout, the compile probe for
  `LeanIn.Runtime.SelectArm`, `LeanIn.Runtime.select` and `LeanIn.Task.Join.waiterCount` exits nonzero and
  reports `Unknown identifier`/`Unknown constant` for those names. No declaration with those names resolves at
  that base (`LeanIn.Runtime.SelectArm`, `LeanIn.Runtime.select` and `LeanIn.Task.Join.waiterCount` each have
  `0` declarations at base).
- **Absence evidence (declaration/fixture search).** At base, `git ls-tree` shows no
  `tests/persistent-read-probe.md` and no `tests/persistent-read-probe.sh` — the fixture paths themselves are
  absent from the base tree. Literal `git grep` over base tracked files for `--persistent-read-probe`,
  `persistentRead` and `persistentread` returns `0` hits; base `LeanIn/Test/Control.lean` has `0` occurrences
  of `--persistent-read-probe`/`persistentRead`; base `tests/` contains no `persistent-read-probe` file. The
  literal path strings `tests/persistent-read-probe.md` and `tests/persistent-read-probe.sh` do match
  `ROADMAP.md` at base lines `666`, `667`, `679`, `680`, `1160`, `1161` and `1176`, but those are roadmap
  item-text mentions only, not a fixture file, control mode, declaration or equivalent exposure; the paths are
  absent at base as a boundary.
- **Detector-validity control (same compile probe, separately named).** The same base probe on the same base
  environment resolves existing public declarations with exit `0`: `#check LeanIn.Runtime.selectRaw`,
  `#check LeanIn.Runtime.timerRaw`, `#check LeanIn.Task.Join.onReady`, `#check LeanIn.Task.Join.value?`,
  `#check LeanIn.Net.ReadSlot.readyCount` and `#check LeanIn.Runtime.HarnessClock.pending`. This control is
  not evidence for the absence role.
- **Detector-validity control (same declaration/fixture search, separately named).** The same literal search
  over the base tree finds existing fixtures `tests/transport-slot-contract.md`/`.sh` (including its
  `readyCount` bounded-waiter assertions) and `tests/parked-lane-contract.md`/`.sh`, and finds existing control
  modes `--transport-slot-contract` and `--parked-lane` in base `LeanIn/Test/Control.lean`. This control is
  not evidence for the absence role.
- **Equivalent-exposure check.** The nearest base boundary, `LeanIn.Net.ReadSlot`/`ReadSlot.recv?` with
  `ReadSlot.readyCount` and `tests/transport-slot-contract.sh`, pins a capacity-one read slot's readiness
  registrations with a bounded sweep. It does not expose native heterogeneous cell/timer selection, it has no
  retained `Join` waiter count (`Join.waiterCount`), no timer-as-effect arm, no synchronous loser registration
  withdrawal at select winner selection, and no probe over the replacement selection API; it therefore does
  not offer this outcome under another name. `Task.select`/`selectRaw`/`timerRaw` likewise lack the replacement
  API and its bound. No reconstructed cut is used; the scenarios above are asserted directly against the
  public boundary and pinned green on the final bytes.

## Shared mock shape and deterministic harness

No external system is reached: no network service, socket, language model, live clock or filesystem outside
the control's own in-process state. Each scenario runs on a fresh single-carrier executor
(`Sched.Executor.new LeanIn.Task.Item 256 1`) with a fresh `Runtime.HarnessClock` through
`Runtime.runVirtual`. All completions are in-process `Task.Join` cells resolved by the control program, and
there is one persistent read cell reused across all cycles in a scenario. Synchronization is deterministic: a
child select resolves an `entered` Join cell immediately before calling `Runtime.select`, and the parent awaits
that cell so its subsequent checkpoint observes the parked select after the child's step has registered and
parked; cycle transitions resolve explicit wake cells and timer arms advance on the harness clock only through
explicit `HarnessClock.advance`. No assertion depends on elapsed time; the external watchdog only converts a
stall into exit `2`. Affirmative controls before resolution are recorded separately: `controlWaiters = 1`,
`controlLivePayloads = 0`, `controlReadDeliveries = 0`, and (timer arm present) `controlTimerPending = 1`. The
control reads only public APIs; no private state and no test-only seam is used.

## PR1 — pre-resolution quiescent checkpoint: live payloads 0 and waiters 1, then loser retirement clears them

**Actor.** A public Task/Async control program on `Runtime.runVirtual` with a fresh single-carrier executor
and fresh `HarnessClock`, driving one persistent `Task.Join ByteArray` read cell.

**Boundary.** Public `LeanIn.Runtime.select`/`SelectArm`, `LeanIn.Task.Join.value?`/`waiterCount` and
`Runtime.HarnessClock`, observed through `controls --persistent-read-probe PR1`.

**Given.** One persistent read cell unresolved; a wake `Task.Join Nat` cell unresolved; a timer arm on the
harness clock at a future offset; a child program spawned by public Task/Async API whose body resolves an
`entered` Join cell and then parks on a three-arm `Runtime.select` over read/wake/timer mapped into a tagged
result (`read:<bytes>`, `wake:<nat>`, `idle`); a control-owned payload-delivery counter incremented by the
read arm's `onValue`.

**When.** The parent awaits `entered` and takes checkpoint A (quiescent parked select before resolution); then
the parent resolves the wake cell with `11` so the read arm loses and the select returns the non-read winner;
the parent awaits the child continuation and takes checkpoint B; then the parent resolves the persistent read
cell once with the payload `pr1-persistent-read-payload` and runs a final read select on the same cell.

**Then.** Exactly one `record:persistentread|case=PR1|...` record exists, its fields are exactly the named PR1
fields in order, and every clause holds from its parsed named fields:

- Checkpoint A (affirmative pre-resolution controls): `controlWaiters = 1` (the read arm registered a waiter),
  `controlLivePayloads = 0` (`Join.value? readCell = none`), `controlReadDeliveries = 0` (no read payload
  callback ran) and `controlTimerPending = 1` (the timer arm is armed and not yet retired).
- Checkpoint B at the child continuation: `postWaiterCount = 0` (the loser registration retired
  synchronously), `postLivePayloads = 0` (`Join.value? readCell = none` before read resolution),
  `postReadDeliveries = 0` (read payload ledger 0), `postTimerPending = 0` (timer loser retired), and the
  winning arm's tag and value are bound as `winnerTag = wake`, `winnerValue = 11`.
- After resolving the read with P (`pr1-persistent-read-payload`, UTF-8 hex
  `7072312d70657273697374656e742d726561642d7061796c6f6164`): the final select returns P as
  `finalTag = read` with `finalPayload = 7072312d70657273697374656e742d726561642d7061796c6f6164`, the cell
  holds the same payload (`finalCellValue = 7072312d70657273697374656e742d726561642d7061796c6f6164`),
  `payloadMatches = yes`, `finalReadWaiterCount = 0`, `livePayloadsAfterResolution = 1` (`Join.value?` is
  `some P`) and `finalReadDeliveries = 1` (the read arm callback ran once).

**Why.** Before the persistent read resolves, no payload may be fabricated or dropped, and a parked arm's
waiter registration must be observable and synchronously retired when another arm wins.

**Base observation.** New surface at base `b5d23e7d`; see the shared base observation above.

## PR2 — repeated cycles against one persistent read cell keep live payloads 0 and waiters bounded

**Actor.** The same public control program and harness actor as PR1, with one persistent `Task.Join ByteArray`
read cell reused across 64 cycles.

**Boundary.** Public `LeanIn.Runtime.select`/`SelectArm`, `LeanIn.Task.Join.value?`/`waiterCount` and
`Runtime.HarnessClock`, observed through `controls --persistent-read-probe PR2`.

**Given.** One persistent read cell unresolved; cycle 1 spawns a child that parks on a three-arm select over
the read cell, a wake cell and a harness-timer arm after resolving an `entered` cell; cycles 2–64 each select
the read arm against a fresh pre-resolved wake cell `wake:1002` … `wake:1064` and a timer arm, mapped into the
same tagged result; a control checkpoint is taken at every continuation before the read resolves.

**When.** At cycle start the parent waits for `entered` and takes the parked affirmative-control checkpoint
recording read `waiterCount = 1`, live payloads 0, read deliveries 0 and timer pending 1; then cycle 1 resolves
wake `1001` and cycles 2–64 each run with a fresh wake value and timer arm, recording after every continuation:
read `waiterCount`, live payloads (`Join.value?` plus read-arm delivery ledger), timer pending and winner tag.
After the 64th cycle the parent records the retained waiter count and timer pending, resolves the persistent
read cell once with payload `pr2-persistent-read-payload`, and runs a final read select on the same cell.

**Then.** Exactly one `record:persistentread|case=PR2|...` record exists, its fields are exactly the named PR2
fields in order, and every clause holds from its parsed named fields:

- Cycle-1 pre-resolution affirmative control: `controlWaiters = 1` (the read arm registered a waiter),
  `controlLivePayloads = 0`, `controlReadDeliveries = 0`, `controlTimerPending = 1`; cycle-1 continuation:
  `cycle1Winner = wake:1001`, `cycle1PostWaiters = 0`, `cycle1PostLivePayloads = 0`,
  `cycle1PostReadDeliveries = 0`, `cycle1PostTimerPending = 0`.
- All 64 cycles completed with non-read winners: `cycleCount = 64`, `winnerNonReadCount = 64`, and
  `winnerSequence` is exactly `wake:1001,wake:1002,...,wake:1064` (64 comma-separated entries, each
  `wake:<n>` for n from 1001 to 1064 inclusive, with no `read` entry).
- Bounded retention and preserved payload across the cycles before resolution:
  `maxRetainedWaiters <= 1` (and never 64 or growing with the cycle count, with the affirmative
  `controlWaiters = 1` read in the same run), `retainedAfterCycles = 0`,
  `maxLivePayloadsBeforeResolution = 0`, `maxReadDeliveriesBeforeResolution = 0`,
  `timerPendingAfterCycle = 0`, `maxTimerPendingAfterCycle = 0`.
- After resolving the read with P (`pr2-persistent-read-payload`, UTF-8 hex
  `7072322d70657273697374656e742d726561642d7061796c6f6164`): `finalTag = read`,
  `finalPayload = 7072322d70657273697374656e742d726561642d7061796c6f6164`,
  `finalCellValue = 7072322d70657273697374656e742d726561642d7061796c6f6164`, `payloadMatches = yes`,
  `finalReadWaiterCount = 0`, `livePayloadsAfterResolution = 1` and `finalReadDeliveries = 1`.

The shell binds every numeric bound and payload equality from the parsed record fields and asserts the
affirmative pre-resolution readings in the same run: a record that saw no waiter or timer before resolution
fails the affirmative assertion rather than passing a bound.

**Why.** Repeated losing waits against one stalled read must not grow the replacement API's retained waiter
list without bound, and must preserve the read's payload until resolution.

**Base observation.** New surface at base `b5d23e7d`; see the shared base observation above.

## Limits

The probe measures retention at deterministic quiescent checkpoints, not memory growth or elapsed time; no
live clock, socket or thread-race assertion is used. The persistent read cell is a public `Task.Join`
completion cell; the control observes it through `Join.value?` and `Join.waiterCount`, and the only
in-process ledger is the control's own count of read-arm callback deliveries at the public boundary.

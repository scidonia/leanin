module

public import Std
public import LeanIn.Sched.Executor
import LeanIn
import LeanIn.Sched.LaneProvenance

public section

/-!
# The pinned lane's enqueue and take costs

This driver measures two things and nothing else: the single-thread p=1 component cost of the two pinned
push routes, and a synthetic owner-work cycle in which an off-owner producer delivers into the owner's lane
while the owner is busy.

## Component cost: `--component-take owner-take|foreign-take --iterations N`

One thread owns one carrier. `owner-take` is `pushPinnedOwnerRaw` followed by `takePinned`; `foreign-take` is
the same-thread `pushPinnedRaw` followed by `takePinned`. Every returned packed ID is checked against the ID
that was pushed, so a mismatched or empty take is a setup failure (exit 2) rather than a sample. The batch is
timed by one monotonic clock reading before the first push and one after the last take: no per-item clock is
read, and the printed `nsPerDelivery` is that single elapsed span divided by the fixed count.

`--warmup-items M` runs M untimed pairs first (default 0). `--warmup-seconds S` and `--sample-seconds S` are
optional caps on the warm-up and measured phases; a phase that overruns its cap is a setup failure naming the
load, the phase, the counts and both nanoseconds. The caps bound a phase, they never define one: the fixed
count ends the phase, and the cap is checked from the one end-of-phase clock reading so it adds no per-item
clock overhead. Without the caps (the Callgrind runs) nothing bounds a phase but the fixed count.

`nix develop -c valgrind --tool=callgrind ... ./.lake/build/bin/controls --pinned-lane-bench
--component-take <mode> --iterations <n>` uses the same mode with no caps: the same binary at two counts, and
the slope `(I100000 - I10000) / 90000` cancels the process-startup constant.

## Owner-work cycle: `--owner-work W --items N`

One off-owner producer has at most one delivery in flight. Each cycle is a fixed structural gate over W
dependent integer operations (each step's operand is the previous step's result, so no step can be hoisted or
run in parallel): the owner performs a one-operation prefix, opens that item's window under the gate's state
mutex and signals, performs the remaining W-1 operations, waits for the producer's accepted action under the
same mutex, closes the window, and takes the exact item with one `takePinned`. The producer signals readiness
under the gate mutex before the measured timer starts, then spins at the gate: each attempt acquires the same
mutex, re-verifies the exact item's window is open and pushes the exact ID while holding it, then publishes
`readyFor` for the next item in the same critical section. `openWindow` refuses an item the producer is not
ready for (`producerNotReady`), and `closeWindow` waits for the accept or a terminal producer defect
(`stagedProducerDrop`, or `producerFailed` carrying the producer's failure message), so a healthy run cannot
close an unaccepted window. The
acknowledgement of item n is published under the same mutex that opens item n+1's window, so it lies after
take n and before push n+1 by construction. Any setup defect exits 2 with a `pinnedbenchpairingerror` record
naming the kind and item — no sample is ever retried, excluded or partly summarized — and a take that finds
the lane empty is likewise a setup failure.

The measured window is one monotonic span from the first measured work chunk to the last take, again with no
per-item clock reads; `--warmup-items M` runs M untimed cycles first, and `--warmup-seconds`/`--sample-seconds`
cap the warm-up and measured phases exactly as in the component mode.

`--work-only` runs the same W chunks for the same count with no executor, producer, gate or take: one
monotonic span, reported as `nsPerCycle`. It calibrates the work's own cost.

`--gate-only` runs the same W window, one-operation prefix, open/signal, producer entry and close for the same
count with no executor, push or take: the producer signals readiness and spins at the gate, its one accepted
action is the entry itself, the owner's ready wait lies before the timed span, and its close waits for the
accept; exactly one entry per cycle is counted. One monotonic span, reported as `nsPerCycle`; a missing ready
signal, an unaccepted window or an entry count other than the fixed cycle count is a setup failure. Gate-only
minus work-only is the gate's estimated overhead, and the measured phase's per-delivery figure minus gate-only
is its delivery share; both are context, never gates.

`PINNED_LANE_BENCH_STAGE_BREAK` is the driver's staged-break seam for the owner-work producer, read only in
owner-work mode: `no-ready` withholds the ready signal so the owner's ready wait refuses with
`producerNotReady`; `drop-push-at=<k>` withholds item k's push so `closeWindow` refuses with
`stagedProducerDrop|itemId=k`; any other value is a loud refusal naming the variable. Both staged breaks exit
2 and never emit a measurement row.

`--trace-ack` with `--items 2` runs the two-delivery protocol and prints only the observed event order —
`push1 < take1 < ack1 < push2 < take2 < ack2` — with no performance figure. It validates the ordering that
the owner-work cycle relies on: the second push exists only after the first take's acknowledgement, and each
owner work chunk lies between two takes. A different order is a setup failure (exit 2).

## Pool step: `--pool-step --iterations N [--workers W]`

The fixed pool-step workload is one executor with one carrier, running `N` spawn+await tasks through
`Runtime.run`: a task body that does nothing is spawned `N` times and the handles are awaited in order, one
monotonic span around the whole program (default `N = 10 000`). `--warmup-items M` runs `M` untimed steps
first; `--warmup-seconds` and `--sample-seconds` cap those two phases exactly as in the component mode, and a
phase that overruns its cap is a setup failure. No per-item clock is read.

With `--workers W` (`W >= 2`) the multi-worker variant runs a fixed steal/flush workload on an executor with
`W` workers: the producer places two items into victim worker `0`'s ring ahead of the owner's take, thief
worker `1` calls `Executor.stealInto 1 0` and takes the ring item, and four owner `Executor.takeReport`s
alternate `Executor.spawnInto` slot items so the fourth take flushes the spent slot to the shared list; the
flushed item is drained from the inject before the next step. Every step records one real steal and one real
flush, and the run reports the `steals` and `flushes` counts; a positive step count with either count zero is
a setup defect (exit 2). The multi-worker callgrind child passes `--separate-callers=1`, so its
`victimCellMutexPerStep` bucket attributes the victim cell's mutex path (the `OwnerCell` mutex/state verbs
and the `BaseMutex` lock/unlock and state references called from the steal/flush/owner-take paths) rather
than leaving that path in the unassigned shared-primitive bucket, while `stealFlushPerStep` holds the
steal/flush wrapper symbols themselves.

The driver develops the instruction attribution itself, from callgrind over the production path: it runs the
same executable as a child under `valgrind --tool=callgrind` at `N` steps and at a `0`-step baseline (the
slope cancels process startup, executor construction and the runtime's fixed program setup), annotates each
profile with `callgrind_annotate --auto=no --threshold=100`, and sums each function's self instruction count
into the buckets below by the production symbol names `callgrind` reports. Every bucket is therefore a real
instruction count of the production code that ran, not a reimplementation of it. The parent also runs the
workload in-process for the wall figure. The child invocation is marked by the internal
`PINNED_LANE_BENCH_CALLGRIND_CHILD` environment variable, which makes the child run one uncapped workload and
nothing else; running `--pool-step` itself under an enclosing callgrind profile detects the preload and runs
one workload without spawning a nested profiler.

Bucket fields are per step: `poolOwnerVerbsPerStep` (`lockOwner`/`getOwner`/`setOwner` plus `Pool` operations
and the ring/deque data they call), `tickPerStep`, `stealFlushPerStep`, `injectPerStep`,
`joinCancelSpawnPerStep` (Join, Cancel, task machinery and the spawn-id counter),
`itemAllocApplyPerStep` (item construction/firing and Lean allocation, RC and apply), plus
`mutexPrimitivesPerStep` (the shared `BaseMutex`/`Std.Mutex`/condvar primitives, which pool, inject and task
locks all call and so are reported separately rather than misattributed) and `otherPerStep` as the remainder;
the multi-worker record adds `victimCellMutexPerStep` for the victim cell's mutex path and `steals`/`flushes`
for its recorded counts. `totalInstructions` is the startup-cancelled instruction total for the `N` steps,
`totalPerStep` is that over `N`, and `steps` is `N`.

## Pool pair: `--pool-pair`

`--pool-pair` measures the owner submit/take pair's cost in ONE invocation with four interleaved arms:
`production` is the owner path through the executor's per-worker cell (`OwnerCell.lockOwner`/`getOwner`/
`setOwner`/`unlockOwner` around `Pool.submit` and `Pool.take`, with the cell already shared the way a running
executor's cell is reachable from a thief); `baseMutex` is a bare `Std.BaseMutex` taking two lock/unlock pairs
per owner pair (one per pool transaction); `privateRef` is the same pool submit/take pair through a
private `IO.Ref` with no lock; and `thief` prefills a victim cell's ring outside its timed span and performs
one `Executor.stealInto` per op against that populated victim cell. `baseMutex` and `privateRef` are
instrument calibration arms bounding what a lock-free owner path could save; they are never production
claims. Order alternates forward and reverse on odd and even pairs,
`--iterations N` owns the per-arm ops per pair (default `20 000`), `--pairs P` the interleaved pair count
(default 9), and `--warmup-items`/`--warmup-seconds`/`--sample-seconds` follow the shared convention. Each arm
span is one monotonic start/end reading; the record prints each arm's minimum and median elapsed and
nanosecond-per-pair (nanosecond-per-steal for `thief`) values, and ratios computed only inside this run:
`minRatio...` from the minima and `medianRatio...` from the medians, including the thief arm against the
production owner pair. A production, private-ref or thief-victim pool left non-empty is a setup failure.

## Records and exit status

Each measured batch prints one `pinnedbench|load=…` record carrying `items`, `attempted`, `matched`,
`unmatched=0`, the single `elapsedNs`, and `nsPerDelivery` or `nsPerCycle` over the fixed count. The
owner-work record names its gate counts per phase — `warmupWindows`/`warmupEntries` for the warm-up,
`measuredWindows`/`measuredEntries` for the measured phase, and `totalWindows`/`totalEntries` for their sum —
so no count can be read as belonging to the other phase. The owner-work and gate-only records carry
`staging=producerSpinReady`, naming the handshake-plus-spin producer staging that brackets the delivery. A
setup defect prints one `pinnedbenchpairingerror|load=…|kind=…|…` record and exits 2. Exit 0 is a completed
batch; exit 1 is a runtime failure; exit 2 is a setup failure, never a measurement.
-/

namespace LeanIn.Exe.PinnedLaneBench

/-- One measured batch's optional caps, in nanoseconds: a warm-up bound and a sample bound, not the sample
definition. `none` leaves the phase unbounded but for its fixed count. -/
private structure Caps where
  warmupNs : Option Nat := none
  budgetNs : Option Nat := none

/-- Refuse a batch as a setup failure: one `pinnedbenchpairingerror` record naming the load, the defect and its
fields, flushed before exit 2. A harness defect never becomes a measurement row. -/
private def setupDefect {α : Type} (load kind fields : String) : IO α := do
  IO.println s!"pinnedbenchpairingerror|load={load}|kind={kind}|{fields}"
  (← IO.getStdout).flush
  IO.Process.exit 2

/-- Refuse a phase that ran past its cap: a setup failure naming the load, the phase, the fixed count, the
elapsed span and the cap. The cap never truncates a phase; it refuses one that did not fit inside it. -/
private def checkCap (load phase : String) (deliveries : Nat) (capNs : Option Nat)
    (elapsedNs : Nat) : IO Unit := do
  match capNs with
  | none => pure ()
  | some cap =>
      if cap < elapsedNs then
        setupDefect load "deadline"
          (s!"phase={phase}|deliveries={deliveries}|completed={deliveries}"
            ++ s!"|elapsedNs={elapsedNs}|capNs={cap}")

/-- Announce a batch as it begins, flushed before its first iteration. The runner captures this stream
through a pipe and reads the banner to attribute a watchdog timeout, so the line must be visible before the
batch can run long. -/
private def announceArm (load : String) : IO Unit := do
  IO.println s!"pinnedbenchstart|load={load}"
  (← IO.getStdout).flush

/-- **One component batch**: `deliveries` push-and-take pairs of one route on one carrier, timed by one
monotonic reading before the first push and one after the last take. Every returned ID is checked against the
pushed ID. The lane is taken with `takePinned`, the owner's own take, in both routes; only the push verb
differs. Returns the batch's elapsed nanoseconds. -/
private def componentBatchTimed (e : Sched.Executor UInt64 256) (mode phase : String)
    (deliveries : Nat) (capNs : Option Nat) : IO Nat := do
  let start ← IO.monoNanosNow
  let mut k : Nat := 0
  while k < deliveries do
    let id := UInt64.ofNat (k + 1)
    if mode == "owner-take" then
      e.pushPinnedOwnerRaw 0 id
    else
      e.pushPinnedRaw 0 id
    match ← e.takePinned 0 with
    | some got =>
        unless got == id do
          setupDefect mode "unexpectedId" s!"itemId={got}|expected={id}"
    | none =>
        setupDefect mode "emptyLane" s!"itemId={id}"
    k := k + 1
  let stop ← IO.monoNanosNow
  let elapsed := stop - start
  checkCap mode phase deliveries capNs elapsed
  return elapsed

/-- The owner-take route runs on the worker's registered driver lane, as it does in the runtime; the
foreign-take route runs off-lane. The lane binding lies outside the timed span in both arms. -/
private def componentBatch (e : Sched.Executor UInt64 256) (mode phase : String)
    (deliveries : Nat) (capNs : Option Nat) : IO Nat :=
  if mode == "owner-take" then
    Sched.LaneProvenance.withLane e.ownerInstanceId 0
      (componentBatchTimed e mode phase deliveries capNs)
  else
    componentBatchTimed e mode phase deliveries capNs

/-- **The component point.** Warm up the route if a warm-up count was given, then time one fixed batch and
print its record. Both routes are the same executable and the same carrier; the runner pairs them. -/
private def componentSample (mode : String) (warmupItems measuredItems : Nat) (caps : Caps) : IO Unit := do
  announceArm mode
  let e ← Sched.Executor.new UInt64 256 1
  if 0 < warmupItems then
    let _ ← componentBatch e mode "warmup" warmupItems caps.warmupNs
    pure ()
  else
    pure ()
  let elapsed ← componentBatch e mode "measured" measuredItems caps.budgetNs
  IO.println (s!"pinnedbench|load={mode}|items={measuredItems}"
    ++ s!"|attempted={measuredItems}|matched={measuredItems}|unmatched=0"
    ++ s!"|elapsedNs={elapsed}|nsPerDelivery={elapsed / measuredItems}"
    ++ s!"|pairing=exactId|inFlight=1|timedBatch=oneMonotonicStartAndEnd")

/-- W dependent integer operations: each multiplication and addition consumes the previous step's result, so
the chain cannot be reordered, vectorized or partially hoisted, and exactly `steps` steps execute. The seed
is the previous cycle's digest, so no chunk is independent of the ones before it. -/
private def dependentWork (steps : Nat) (seed : UInt64) : UInt64 := Id.run do
  let mut acc := seed
  for _ in [0:steps] do
    acc := acc * 1664525 + 1013904223
  return acc

/-- A staged break of the owner-work producer, used to affirm the staging detectors. `none` is the healthy
producer; `noReady` withholds the ready handshake; `dropPushAt k` withholds the push for item `k`. -/
private inductive StagedBreak where
  | none
  | noReady
  | dropPushAt (k : Nat)
  deriving Inhabited

/-- The owner-work protocol's shared state. `running` opens and closes the phase. `producerReady` records the
producer's handshake under the gate mutex, and `readyFor` names the item whose window the producer is
committed to spin for, advanced in the same critical section that accepts a push. `droppedAt` records a
staged withheld push, and `producerFailed`/`producerRefused` record a producer failure (with its message in
`producerFailedMsg`) or a refused ready handshake, so the owner's waits surface either as a setup defect. At
most one window is open at a time:
`windowsOpened` counts the windows opened so far; `windowItem` names the item whose window is open, and
`windowAccepted` records whether the producer's one action inside it was accepted. `acked` is the highest
acknowledged item, published under the same mutex that opens the next window; `entries` counts accepted
producer actions; `trace` collects the event order only in the acknowledgement-trace path. -/
private structure WorkState where
  running           : Bool := false
  producerReady     : Bool := false
  readyFor          : Nat := 0
  droppedAt         : Nat := 0
  producerFailed    : Bool := false
  producerFailedMsg : String := ""
  producerRefused   : Bool := false
  acked             : Nat := 0
  windowsOpened     : Nat := 0
  windowOpen        : Bool := false
  windowItem        : Nat := 0
  windowAccepted    : Bool := false
  entries           : Nat := 0
  trace             : Array String := #[]

/-- Append one event label to the trace, in the same mutex that orders the protocol's transitions. Used only
by the acknowledgement-trace path. -/
private def recordEvent (st : Std.Mutex WorkState) (label : String) : IO Unit :=
  st.atomically do
    let s ← get
    set { s with trace := s.trace.push label }

/-- The owner's gate open: assert that the producer is ready for this exact item, acknowledge the previous
item and open this item's window in one critical section, then signal the producer. Because the
acknowledgement is published here, before the window the next push requires, the producer's next push cannot
be recorded before it. The fixed one-operation prefix has already run, so the work is provably under way when
the window opens. A producer that never signaled ready, or is no longer committed to this item, is refused as
`producerNotReady` before the window is advertised. -/
private def openWindow (st : Std.Mutex WorkState) (cv : Std.Condvar) (load : String)
    (traceAck : Bool) (id : Nat) : IO Unit :=
  st.atomically do
    let s ← get
    unless s.producerReady && s.readyFor == id do
      setupDefect load "producerNotReady"
        s!"itemId={id}|phase=open|producerReady={s.producerReady}|readyFor={s.readyFor}"
    let s := { s with acked := id - 1, windowsOpened := s.windowsOpened + 1, windowOpen := true,
                      windowItem := id, windowAccepted := false }
    let s :=
      if traceAck && 1 < id then
        { s with trace := s.trace.push s!"ack{id - 1}" }
      else s
    set s
    cv.notifyAll

/-- The owner's gate close, under the same mutex the window was opened with: wait for the producer's action
to be accepted, or for a terminal producer defect to be recorded, then take the window down. The wait is the
structural backstop: the close can no longer complete with the window unaccepted. A staged drop is a setup
failure naming `stagedProducerDrop|itemId=k`; a failed producer is a setup failure naming `producerFailed`. -/
private def closeWindow (st : Std.Mutex WorkState) (cv : Std.Condvar) (load : String) : IO Unit :=
  st.atomicallyOnce cv
    (pred := do
      let s ← get
      return s.windowAccepted || s.droppedAt != 0 || s.producerFailed)
    (k := do
      let s ← get
      if s.windowAccepted then
        set { s with windowOpen := false, windowItem := 0, windowAccepted := false }
        cv.notifyAll
        return ()
      else if s.droppedAt != 0 then
        setupDefect load "stagedProducerDrop" s!"itemId={s.droppedAt}|phase=close"
      else
        setupDefect load "producerFailed"
          s!"itemId={s.windowItem}|phase=close|producerFailedMsg={s.producerFailedMsg}")

/-- Publish the last item's acknowledgement and stop the phase in one critical section. -/
private def finishPhase (st : Std.Mutex WorkState) (cv : Std.Condvar) (traceAck : Bool)
    (total : Nat) : IO Unit :=
  st.atomically do
    let s ← get
    let s := { s with acked := total, running := false, windowOpen := false, windowItem := 0,
                      windowAccepted := false }
    let s :=
      if traceAck then
        { s with trace := s.trace.push s!"ack{total}" }
      else s
    set s
    cv.notifyAll

/-- Close the warm-up phase at its boundary: under the gate mutex, verify that exactly `warmupItems` windows
and producer entries have completed, that no window is open, and that the previous item's acknowledgement was
the last one published, then publish the final warm-up item's acknowledgement before the measured timer
starts. A phase whose counts do not line up is a setup failure, so no item can cross from the warm-up into
the measured phase. Returns the warm-up window and entry counts. -/
private def settleWarmup (st : Std.Mutex WorkState) (cv : Std.Condvar)
    (warmupItems : Nat) : IO (Nat × Nat) :=
  st.atomically do
    let s ← get
    unless s.windowsOpened == warmupItems && s.entries == warmupItems && !s.windowOpen &&
        (warmupItems == 0 || s.acked + 1 == warmupItems) do
      setupDefect "owner-work" "phaseBoundary"
        s!"warmupWindows={s.windowsOpened}|warmupEntries={s.entries}|acked={s.acked}|expectedWarmupItems={warmupItems}"
    set { s with acked := warmupItems }
    cv.notifyAll
    return (s.windowsOpened, s.entries)

/-- What one producer attempt at one item's window found. `entered` means the producer's action ran while the
window for that item was open, under the same mutex the owner opened it with; `stopped` means the phase
ended; `dropped` means a staged withheld push was recorded; `failed` means the producer recorded a failure. -/
private inductive SpinOutcome where
  | entered
  | stopped
  | dropped
  | failed

/-- One producer attempt at item `id`'s window under the gate mutex: re-check the exact window predicate,
run `accept` and publish the accept, the entry count and `readyFor := id + 1` in the same critical section,
or return `none` to retry immediately. `some .stopped`, `some .dropped` and `some .failed` end the spin. -/
private def spinAttempt (st : Std.Mutex WorkState) (cv : Std.Condvar) (id : Nat)
    (accept : WorkState → IO WorkState) : IO (Option SpinOutcome) :=
  st.atomically do
    let s ← get
    if !s.running then
      return some .stopped
    else if s.producerFailed then
      return some .failed
    else if s.droppedAt != 0 then
      return some .dropped
    else if s.windowOpen && s.windowItem == id && s.acked + 1 == id then
      let s' ← accept s
      set { s' with windowAccepted := true, entries := s'.entries + 1, readyFor := id + 1 }
      cv.notifyAll
      return some .entered
    else
      return none

/-- Spin at the gate until item `id`'s exact window is accepted, or the phase ends, or a terminal producer
flag is recorded. Each attempt acquires and releases the gate mutex and retries immediately: no condvar wait,
no sleep and no clock read in the loop, so the producer is runnable at the gate from the ready signal on. -/
private def spinForWindow (st : Std.Mutex WorkState) (cv : Std.Condvar) (id : Nat)
    (accept : WorkState → IO WorkState) : IO SpinOutcome := do
  let mut outcome : SpinOutcome := .stopped
  let mut waiting := true
  while waiting do
    match ← spinAttempt st cv id accept with
    | some o =>
        outcome := o
        waiting := false
    | none => pure ()
  return outcome

/-- Wait for the phase to open, then perform the producer's ready handshake under the gate mutex: either
signal `producerReady` with `readyFor := 1`, or, for a staged `no-ready` break, record `producerRefused` and
stop. Returns whether the producer should keep running. -/
private def producerHandshake (st : Std.Mutex WorkState) (cv : Std.Condvar)
    (staged : StagedBreak) : IO Bool := do
  st.atomicallyOnce cv (pred := do return (← get).running) (k := do return ())
  match staged with
  | .noReady =>
      st.atomically do
        let s ← get
        set { s with producerRefused := true }
        cv.notifyAll
      return false
  | _ =>
      st.atomically do
        let s ← get
        set { s with producerReady := true, readyFor := 1 }
        cv.notifyAll
      return true

/-- The producer loop shared by the measured cycle and the gate-only calibration: ready handshake, then spin
at the gate for each item's exact window, running `accept` under the gate mutex while it is open. A staged
`drop-push-at=k` records `droppedAt := k` under the gate mutex and stops before item `k`'s push. Returns the
number of accepted actions. -/
private def producerLoop (st : Std.Mutex WorkState) (cv : Std.Condvar) (total : Nat)
    (staged : StagedBreak) (accept : Nat → WorkState → IO WorkState) : IO Nat := do
  let ready ← producerHandshake st cv staged
  unless ready do
    return 0
  let mut seq : Nat := 0
  let mut count : Nat := 0
  while seq < total do
    let id := seq + 1
    let dropHere :=
      match staged with
      | .dropPushAt k => id == k
      | _ => false
    if dropHere then
      st.atomically do
        let s ← get
        set { s with droppedAt := id }
        cv.notifyAll
      seq := total
    else
      match ← spinForWindow st cv id (accept id) with
      | .entered =>
          seq := seq + 1
          count := count + 1
      | .stopped => seq := total
      | .dropped => seq := total
      | .failed => seq := total
  return count

/-- Wrap a producer body so any exception records `producerFailed` under the gate mutex, notifies the owner
and returns normally; the owner's next wait then reports `producerFailed` as a setup defect instead of the
join hanging. -/
private def guardProducer (st : Std.Mutex WorkState) (cv : Std.Condvar)
    (body : IO Unit) : IO Unit := do
  try
    body
  catch e =>
    st.atomically do
      let s ← get
      set { s with producerFailed := true, producerFailedMsg := toString e }
      cv.notifyAll

/-- The one off-owner producer: handshake, then spin at the gate and push item `id` only while holding the
gate mutex with that exact window open, so the push cannot linearize after the owner's close. The trace
records the push before the push, so the event order cannot claim a push that did not precede the take that
follows it. `pushes` records how many pushes completed, for the owner's structural count check after the
join. -/
private def workProducer (e : Sched.Executor UInt64 256) (st : Std.Mutex WorkState)
    (cv : Std.Condvar) (total : Nat) (traceAck : Bool) (pushes : IO.Ref Nat)
    (staged : StagedBreak) : IO Unit := do
  let count ← producerLoop st cv total staged fun id s => do
    let s :=
      if traceAck then
        { s with trace := s.trace.push s!"push{id}" }
      else s
    e.pushPinnedRaw 0 (UInt64.ofNat id)
    pure s
  pushes.set count

/-- The gate-only producer: the same ready handshake and spin at the gate as the measured cycle, but its one
accepted action is the entry itself, counted under the gate mutex for the caller's exact structural check. No
executor, no push and no take. -/
private def gateProducer (st : Std.Mutex WorkState) (cv : Std.Condvar)
    (total : Nat) (entries : IO.Ref Nat) (staged : StagedBreak) : IO Unit := do
  let count ← producerLoop st cv total staged fun _ s => pure s
  entries.set count

/-- What one owner-work run observed: the measured window and the warm-up window in nanoseconds, the final
dependent-work digest (which keeps every cycle's work live), the measured and warm-up window/entry counts for
the structural checks, and the trace when one was requested. `windows` and `entries` are the measured phase's
counts; `warmupWindows` and `warmupEntries` are the warm-up phase's. -/
private structure WorkResult where
  measuredNs      : Nat := 0
  warmupNs        : Nat := 0
  digest          : UInt64 := 0
  windows         : Nat := 0
  entries         : Nat := 0
  warmupWindows   : Nat := 0
  warmupEntries   : Nat := 0
  trace           : Array String := #[]

/-- **One owner-work run.** The owner opens the phase, waits for the producer's ready handshake under the gate
mutex before the warm-up timer starts, and then begins the cycle: `warmupItems + measuredItems` times, a
one-operation prefix, the item's window opened under the gate mutex, the remaining W-1 operations, the close
waited until the producer's action is accepted, and one `takePinned` with an exact-ID check. The producer
spins at the gate and pushes item `n + 1` inside that item's open window while holding the same mutex, so the
push is provably inside the owner's work; the acknowledgement of item n is published when item n+1's window
opens, after take n and before push n+1. At the warm-up boundary the last warm-up acknowledgement is published
under the same mutex before the measured timer starts, so no item crosses the boundary. The measured window
ends immediately after the last take, before that delivery's acknowledgement. A stop and a structural join
follow; the push, acknowledgement, window and entry counts must equal the fixed total, and the warm-up and
measured parts must each equal their own fixed count. -/
private def ownerWorkRun (ownerWork warmupItems measuredItems : Nat)
    (traceAck : Bool) (staged : StagedBreak) : IO WorkResult := do
  let load := "owner-work"
  let total := warmupItems + measuredItems
  let remainingWork := ownerWork - 1
  let e ← Sched.Executor.new UInt64 256 1
  let st ← Std.Mutex.new ({} : WorkState)
  let cv ← Std.Condvar.new
  let pushes ← IO.mkRef (0 : Nat)
  let producer ← IO.asTask
    (guardProducer st cv (workProducer e st cv total traceAck pushes staged))
    _root_.Task.Priority.dedicated
  st.atomically do
    let s ← get
    set { s with running := true }
    cv.notifyAll
  st.atomicallyOnce cv
    (pred := do
      let s ← get
      return s.producerReady || s.producerFailed || s.producerRefused)
    (k := do
      let s ← get
      if s.producerFailed then
        setupDefect load "producerFailed"
          s!"phase=ready|producerFailedMsg={s.producerFailedMsg}"
      else if s.producerRefused then
        setupDefect load "producerNotReady" "phase=ready"
      else
        return ())
  let warmupStart ← IO.monoNanosNow
  let mut k : Nat := 0
  let mut digest : UInt64 := 0
  let mut warmupNs : Nat := 0
  let mut measuredStart : Nat := 0
  let mut measuredNs : Nat := 0
  let mut warmupWindows : Nat := 0
  let mut warmupEntries : Nat := 0
  while k < total do
    let id := k + 1
    let phase := if id <= warmupItems then "warmup" else "measured"
    if k == warmupItems then
      let counts ← settleWarmup st cv warmupItems
      warmupWindows := counts.1
      warmupEntries := counts.2
      let now ← IO.monoNanosNow
      warmupNs := now - warmupStart
      measuredStart := now
    -- The fixed one-operation prefix: the owner is provably inside the cycle's work before the window opens.
    digest := dependentWork 1 digest
    openWindow st cv load traceAck id
    digest := dependentWork remainingWork digest
    closeWindow st cv load
    match ← e.takePinned 0 with
    | some got =>
        let expected := UInt64.ofNat id
        unless got == expected do
          setupDefect load "unexpectedId" s!"itemId={got}|expected={expected}|phase={phase}"
        if traceAck then
          recordEvent st s!"take{id}"
        if id == total then
          measuredNs := (← IO.monoNanosNow) - measuredStart
    | none =>
        setupDefect load "emptyTakeAfterWork" s!"itemId={id}|phase={phase}"
    k := k + 1
  finishPhase st cv traceAck total
  match ← IO.wait producer with
  | .ok _ => pure ()
  | .error ex => throw ex
  let pushed ← pushes.get
  unless pushed == total do
    setupDefect load "countMismatch" s!"pushed={pushed}|expected={total}"
  let s ← st.atomically do return (← get)
  unless s.acked == total do
    setupDefect load "countMismatch" s!"acked={s.acked}|expected={total}"
  unless s.entries == total do
    setupDefect load "countMismatch" s!"totalEntries={s.entries}|expected={total}"
  unless s.windowsOpened == total do
    setupDefect load "countMismatch" s!"totalWindows={s.windowsOpened}|expected={total}"
  let measuredWindows := s.windowsOpened - warmupWindows
  let measuredEntries := s.entries - warmupEntries
  unless warmupWindows == warmupItems do
    setupDefect load "phaseBoundary" s!"warmupWindows={warmupWindows}|expected={warmupItems}"
  unless warmupEntries == warmupItems do
    setupDefect load "phaseBoundary" s!"warmupEntries={warmupEntries}|expected={warmupItems}"
  unless measuredWindows == measuredItems do
    setupDefect load "phaseBoundary" s!"measuredWindows={measuredWindows}|expected={measuredItems}"
  unless measuredEntries == measuredItems do
    setupDefect load "phaseBoundary" s!"measuredEntries={measuredEntries}|expected={measuredItems}"
  return { measuredNs := measuredNs, warmupNs := warmupNs, digest := digest,
           windows := measuredWindows, entries := measuredEntries,
           warmupWindows := warmupWindows, warmupEntries := warmupEntries, trace := s.trace }

/-- **The owner-work point.** Run the cycle, cap the two phases, and print one record: the measured window
over the fixed measured count, with the measured and warm-up window/entry counts recorded separately and
their sum as the structural total, so no count can be read as belonging to the other phase. -/
private def ownerWorkSample (ownerWork warmupItems measuredItems : Nat) (caps : Caps)
    (staged : StagedBreak) : IO Unit := do
  announceArm "owner-work"
  let res ← ownerWorkRun ownerWork warmupItems measuredItems false staged
  if 0 < warmupItems then
    checkCap "owner-work" "warmup" warmupItems caps.warmupNs res.warmupNs
  checkCap "owner-work" "measured" measuredItems caps.budgetNs res.measuredNs
  IO.println (s!"pinnedbench|load=owner-work|ownerWork={ownerWork}|items={measuredItems}"
    ++ s!"|attempted={measuredItems}|matched={measuredItems}|unmatched=0"
    ++ s!"|elapsedNs={res.measuredNs}|nsPerDelivery={res.measuredNs / measuredItems}"
    ++ s!"|pairing=exactId|inFlight=1|producer=foreign"
    ++ s!"|gate=oneOpPrefixMutexWindow|staging=producerSpinReady|prefix=1|remaining={ownerWork - 1}"
    ++ s!"|warmupWindows={res.warmupWindows}|warmupEntries={res.warmupEntries}"
    ++ s!"|measuredWindows={res.windows}|measuredEntries={res.entries}"
    ++ s!"|totalWindows={res.warmupWindows + res.windows}"
    ++ s!"|totalEntries={res.warmupEntries + res.entries}"
    ++ s!"|timedPhase=oneMonotonicStartAndEnd|workDigest={res.digest}")

/-- **The work-only calibration.** The same W chunks for the same count with no executor, producer or take:
one monotonic span, reported as nanoseconds per cycle. This is context for the measured phase, not a gate. -/
private def workOnlySample (ownerWork items : Nat) : IO UInt32 := do
  announceArm "owner-work-only"
  let start ← IO.monoNanosNow
  let mut digest : UInt64 := 0
  let mut k : Nat := 0
  while k < items do
    digest := dependentWork ownerWork digest
    k := k + 1
  let stop ← IO.monoNanosNow
  let elapsed := stop - start
  IO.println (s!"pinnedbench|load=owner-work-only|ownerWork={ownerWork}|items={items}"
    ++ s!"|elapsedNs={elapsed}|nsPerCycle={elapsed / items}"
    ++ s!"|timedPhase=oneMonotonicStartAndEnd|workDigest={digest}")
  return 0

/-- **The gate-only calibration.** The measured cycle's W=4096 window — one-operation prefix, open and
signal under the gate mutex, the remaining operations, close under the same mutex — with no executor, push or
take: the producer signals readiness, spins at the gate and its one accepted action is the entry itself,
counted exactly once per cycle; the owner's ready wait lies before the timed span and its close waits for the
accept. One monotonic span; a missing ready signal, an unaccepted window or an entry count other than the
fixed cycle count is a setup failure. Context, not a gate. -/
private def gateOnlySample (ownerWork items : Nat) (staged : StagedBreak) : IO UInt32 := do
  let load := "owner-work-gate-only"
  let remainingWork := ownerWork - 1
  announceArm load
  let st ← Std.Mutex.new ({} : WorkState)
  let cv ← Std.Condvar.new
  let entries ← IO.mkRef (0 : Nat)
  let producer ← IO.asTask
    (guardProducer st cv (gateProducer st cv items entries staged))
    _root_.Task.Priority.dedicated
  st.atomically do
    let s ← get
    set { s with running := true }
    cv.notifyAll
  st.atomicallyOnce cv
    (pred := do
      let s ← get
      return s.producerReady || s.producerFailed || s.producerRefused)
    (k := do
      let s ← get
      if s.producerFailed then
        setupDefect load "producerFailed"
          s!"phase=ready|producerFailedMsg={s.producerFailedMsg}"
      else if s.producerRefused then
        setupDefect load "producerNotReady" "phase=ready"
      else
        return ())
  let start ← IO.monoNanosNow
  let mut digest : UInt64 := 0
  let mut k : Nat := 0
  while k < items do
    let id := k + 1
    digest := dependentWork 1 digest
    openWindow st cv load false id
    digest := dependentWork remainingWork digest
    closeWindow st cv load
    k := k + 1
  let stop ← IO.monoNanosNow
  finishPhase st cv false items
  match ← IO.wait producer with
  | .ok _ => pure ()
  | .error ex => throw ex
  let entered ← entries.get
  let s ← st.atomically do return (← get)
  unless entered == items do
    setupDefect load "countMismatch" s!"cycleEntries={entered}|expected={items}"
  unless s.entries == items do
    setupDefect load "countMismatch" s!"cycleEntries={s.entries}|expected={items}"
  unless s.windowsOpened == items do
    setupDefect load "countMismatch" s!"cycleWindows={s.windowsOpened}|expected={items}"
  unless s.acked == items do
    setupDefect load "countMismatch" s!"cycleAcked={s.acked}|expected={items}"
  let elapsed := stop - start
  IO.println (s!"pinnedbench|load={load}|ownerWork={ownerWork}|items={items}"
    ++ s!"|cycles={items}|cycleWindows={s.windowsOpened}|cycleEntries={s.entries}|cycleAcked={s.acked}"
    ++ s!"|elapsedNs={elapsed}|nsPerCycle={elapsed / items}"
    ++ s!"|gate=oneOpPrefixMutexWindow|staging=producerSpinReady|prefix=1|remaining={remainingWork}"
    ++ s!"|timedPhase=oneMonotonicStartAndEnd|workDigest={digest}")
  return 0

/-- **The acknowledgement trace.** Two deliveries of the owner-work protocol, printed as the observed event
order with no performance figure. The expected order is the protocol's own claim: `push1` before `take1`
before `ack1` before `push2`, and each owner work chunk between two takes. A different order is a setup
failure naming what was observed. -/
private def traceAckRun (ownerWork items : Nat) (staged : StagedBreak) : IO UInt32 := do
  unless items == 2 do
    setupDefect "owner-work" "unexpectedItems" s!"items={items}|expected=2"
  announceArm "owner-work-trace"
  let res ← ownerWorkRun ownerWork 0 items true staged
  let expected := "push1>take1>ack1>push2>take2>ack2"
  let observed := String.intercalate ">" res.trace.toList
  if observed != expected then
    IO.println (s!"pinnedbenchtraceerror|kind=ackOrder|observed={observed}|expected={expected}")
    (← IO.getStdout).flush
    IO.Process.exit 2
  IO.println (s!"pinnedbenchtrace|mode=owner-work-ack|ownerWork={ownerWork}|items={items}"
    ++ s!"|order={expected}|observed={observed}|workChunks={items}"
    ++ s!"|gate=oneOpPrefixMutexWindow|prefix=1|remaining={ownerWork - 1}"
    ++ s!"|measuredWindows={res.windows}|measuredEntries={res.entries}"
    ++ s!"|timedPhase=none|workDigest={res.digest}")
  (← IO.getStdout).flush
  return 0

/-! ### Pool step: the spawn+await workload and its callgrind attribution -/

/-- **The fixed pool-step workload**: one executor, `steps` spawned tasks awaited in order. The task body
does nothing, so the measured instructions are the executor, task, pool and item path itself. -/
private def poolStepProgram (steps : Nat) : LeanIn.Task.Async Unit := do
  let body : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO (pure ())
  let handles ← (List.range steps).mapM (fun _ => LeanIn.Task.Async.spawn body)
  for h in handles do
    let _ ← LeanIn.Task.Async.await h
  pure ()

/-- **One timed pool-step run**: a fresh executor, then one monotonic span around the whole spawn+await
program. Executor construction lies outside the span, like the component mode's carrier setup. -/
private def poolStepPhase (steps : Nat) : IO Nat := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let start ← IO.monoNanosNow
  let _ ← LeanIn.Runtime.run e (poolStepProgram steps)
  let stop ← IO.monoNanosNow
  return stop - start

/-- The child-mode workload: executor construction and one program run, with no clock and no recursion into
the profiler. The parent subtracts the `0`-step baseline's profile, so both fixed costs cancel. -/
private def poolStepAttributionWorkload (steps : Nat) : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let _ ← LeanIn.Runtime.run e (poolStepProgram steps)
  pure ()

/-! ### Pool step: the multi-worker steal/flush workload -/

/-- One multi-worker step drives the victim worker's cell mutex on both cross-worker paths. Worker `0` is the
victim and worker `1` the thief (any executor with at least two workers has both cells). A producer places two
items into the victim's ring before the owner takes, so the thief's `Executor.stealInto` always finds the ring
populated; the owner then spawns one LIFO slot item per take, four times, so the slot allowance reaches its cap
with the slot occupied and the fourth `Executor.takeReport` flushes it to the shared list (the flush's item is
then drained so the step ends with the composition empty). Returns whether this step's steal and flush both
happened. -/
private def poolStepMultiStep (e : Sched.Executor UInt64 256) (k : Nat) : IO (Bool × Bool) := do
  e.submitInto 0 (UInt64.ofNat (k * 8 + 1))
  e.submitInto 0 (UInt64.ofNat (k * 8 + 2))
  let stolen ← e.stealInto 1 0
  let stole := stolen.isSome
  e.spawnInto 0 (UInt64.ofNat (k * 8 + 3))
  let _ ← e.takeReport
  e.spawnInto 0 (UInt64.ofNat (k * 8 + 4))
  let _ ← e.takeReport
  e.spawnInto 0 (UInt64.ofNat (k * 8 + 5))
  let _ ← e.takeReport
  e.spawnInto 0 (UInt64.ofNat (k * 8 + 6))
  let report ← e.takeReport
  let flushed := report.served == Sched.Served.flushed
  let _ ← e.popInject
  return (stole, flushed)

/-- Run `steps` multi-worker steal/flush steps on an existing executor and return the observed steal and flush
counts. -/
private def poolStepMultiRun (e : Sched.Executor UInt64 256) (steps : Nat) : IO (Nat × Nat) := do
  let mut steals : Nat := 0
  let mut flushes : Nat := 0
  for k in [0:steps] do
    let (stole, flushed) ← poolStepMultiStep e k
    if stole then steals := steals + 1
    if flushed then flushes := flushes + 1
  return (steals, flushes)

/-- **One timed multi-worker pool-step run**: a fresh executor with `workers` workers, then one monotonic span
around the steal/flush workload. Executor construction lies outside the span. -/
private def poolStepMultiPhase (workers steps : Nat) : IO (Nat × Nat × Nat) := do
  let e ← Sched.Executor.new UInt64 256 workers
  let start ← IO.monoNanosNow
  let (steals, flushes) ← poolStepMultiRun e steps
  let stop ← IO.monoNanosNow
  return (stop - start, steals, flushes)

/-- The multi-worker callgrind child workload: constructor plus the uncapped workload, with no clock. A
positive step count must record a real steal and a real flush; a zero count exits as a setup defect so the
attribution cannot silently profile a blind workload. The `0`-step baseline runs no step and is exempt. -/
private def poolStepMultiAttributionWorkload (workers steps : Nat) : IO Unit := do
  let e ← Sched.Executor.new UInt64 256 workers
  let (steals, flushes) ← poolStepMultiRun e steps
  if 0 < steps then
    if steals == 0 then
      setupDefect "pool-step" "zeroSteals" s!"steps={steps}|workers={workers}"
    if flushes == 0 then
      setupDefect "pool-step" "zeroFlushes" s!"steps={steps}|workers={workers}"

private def callgrindChildEnv : String := "PINNED_LANE_BENCH_CALLGRIND_CHILD"

private def hasSubstr (s sub : String) : Bool :=
  (s.splitOn sub).length > 1

/-- Whether the process is already a guest of valgrind, read from the preload valgrind installs. -/
private def underValgrind : IO Bool := do
  match ← IO.getEnv "LD_PRELOAD" with
  | none => return false
  | some v => return hasSubstr v "vgpreload"

/-- Run the same executable as a child under callgrind at `steps` spawn+await steps (or multi-worker
steal/flush steps when `workers > 1`), marked so the child runs only the workload. The multi-worker profile
separates callers so the victim-cell mutex bucket can assign a `BaseMutex` primitive to the cell path that
called it. A missing or failing profiler is a setup failure naming what was attempted. -/
private def runCallgrindChild (exe : System.FilePath) (out : System.FilePath)
    (steps workers : Nat) : IO Unit := do
  let mut args : Array String :=
    #["--tool=callgrind", s!"--callgrind-out-file={out.toString}", "--quiet"]
  if 1 < workers then
    args := args.push "--separate-callers=1"
  args := args ++
    #[exe.toString, "--pinned-lane-bench", "--pool-step", "--iterations", toString steps]
  if 1 < workers then
    args := args ++ #["--workers", toString workers]
  let procOut ←
    try
      IO.Process.output ({ cmd := "valgrind", args := args, env := #[(callgrindChildEnv, some "1")] })
    catch e =>
      IO.eprintln s!"pinned bench: valgrind could not be started: {e}"
      setupDefect "pool-step" "valgrindSpawnFailed" s!"steps={steps}|workers={workers}"
  if procOut.exitCode != 0 then
    if !procOut.stderr.isEmpty then IO.eprintln procOut.stderr
    setupDefect "pool-step" "callgrindFailed"
      s!"steps={steps}|workers={workers}|exitCode={procOut.exitCode}"

/-- Annotate one callgrind profile with function-level self costs spanning the whole file. -/
private def annotateCallgrind (out : System.FilePath) : IO String := do
  let procOut ←
    try
      IO.Process.output ({ cmd := "callgrind_annotate", args := #["--threshold=100", "--auto=no", out.toString] })
    catch e =>
      IO.eprintln s!"pinned bench: callgrind_annotate could not be started: {e}"
      setupDefect "pool-step" "annotateSpawnFailed" "tool=callgrind_annotate"
  if procOut.exitCode != 0 then
    if !procOut.stderr.isEmpty then IO.eprintln procOut.stderr
    setupDefect "pool-step" "annotateFailed" s!"exitCode={procOut.exitCode}"
  return procOut.stdout

private def trimSpaces (s : String) : String := s.trimAscii.toString

private def dropPrefix (s pre : String) : String :=
  if s.startsWith pre then (s.drop pre.length).toString else s

/-- One annotation row: the leading self instruction count (commas removed by the caller) and the function
name with callgrind's file suffix and unknown-location prefix stripped. Non-row lines return `none`. -/
private def parseAnnotateRow (line : String) : Option (Nat × String) :=
  let t := trimSpaces line
  if t.isEmpty then none
  else
    match t.splitOn "(" with
    | [] => none
    | countPart :: rest =>
        let digits := String.ofList ((trimSpaces countPart).toList.filter (fun c => c != ','))
        match String.toNat? digits with
        | none => none
        | some n =>
            let afterOpen := String.intercalate "(" rest
            match afterOpen.splitOn ")" with
            | [] => none
            | _ :: nameParts =>
                let namePart := trimSpaces (String.intercalate ")" nameParts)
                let name0 := match namePart.splitOn " [" with
                  | n :: _ => n
                  | [] => namePart
                let name := trimSpaces (dropPrefix name0 "???:")
                if name.isEmpty then none else some (n, name)

/-- Why the mutex primitives are reported as their own bucket: the same `BaseMutex`, `Std.Mutex` wrapper and
condvar symbols are called by the pool, the inject and the task machinery, so a function-level profile cannot
assign them to one of the named sites without a call-graph pass. -/
private inductive AttributionBucket where
  | poolOwnerVerbs
  | tick
  | stealFlush
  | victimCellMutex
  | inject
  | joinCancelSpawn
  | itemAllocApply
  | mutexPrimitives

private def containsAny (name : String) (subs : List String) : Bool :=
  subs.any (fun sub => hasSubstr name sub)

/-- Whether a callgrind symbol belongs to the victim pool cell's mutex path. In the multi-worker attribution
profile the callee names carry a `'caller` suffix (`--separate-callers=1`), so the `OwnerCell` mutex and state
verbs, and every `BaseMutex` lock/unlock or state reference called from the victim-cell paths, are recognised
by the cell-path names rather than folded into the unassigned shared-primitive bucket. The steal/flush wrapper
symbols themselves stay in `stealFlushPerStep`, so the two buckets split the path without double counting. -/
private def isVictimCellMutexSymbol (name : String) : Bool :=
  if containsAny name ["Sched_OwnerCell_", "ownerCellSpec"] then
    true
  else if containsAny name
      ["lean_io_basemutex_lock", "lean_io_basemutex_unlock", "Basemutex_lock", "Basemutex_unlock",
       "BaseMutex_lock", "BaseMutex_unlock", "lean_st_ref_get", "lean_st_ref_set", "lean_st_ref_swap"] then
    containsAny name
      ["OwnerCell", "ownerCellSpec", "Executor_stealInto", "Executor_takeOrdinaryReport",
       "Executor_takeOrdinary", "Executor_submitLocalRaw", "Executor_submitLocal", "Executor_submitInto",
       "Executor_spawnLocalRaw", "Executor_spawnLocal", "Executor_spawnInto", "Executor_tickFor",
       "Executor_tick"]
  else
    false

/-- Classify one production symbol into the attribution buckets documented in this file's `--pool-step`
section, by the names Lean and the C shim emit. The order is the specificity order: the multi-worker
victim-cell mutex bucket, tick, steal/flush and the inject sections are separated before the generic
`Pool`/`Executor` owner-verb families, and the task bucket is separated before the item/RC one. -/
private def bucketOfFunction (multiWorker : Bool) (name : String) : Option AttributionBucket :=
  if multiWorker && isVictimCellMutexSymbol name then
    some .victimCellMutex
  else if containsAny name ["Executor_tickFor", "Executor_tick", "Pool_tick"] then
    some .tick
  else if containsAny name ["Executor_stealInto", "Pool_flushSlot"] then
    some .stealFlush
  else if containsAny name
      ["OwnerCell_lockOwner", "OwnerCell_getOwner", "OwnerCell_setOwner", "OwnerCell_unlockOwner",
       "Sched_Pool_", "LeanIn_Data_Deque_", "LeanIn_Sched_Deque_", "Deque_", "OwnerRing",
       "LeanIn_Data_Ring_", "LeanIn_Sched_Ring_"] then
    some .poolOwnerVerbs
  else if containsAny name
      ["Executor_pushItems", "Executor_pushInjectRaw", "Executor_pushInjectIO", "Executor_pushInject",
       "Executor_popInject", "Executor_tryPushInjectRaw", "Executor_park", "Executor_waitForWork",
       "Executor_waitFinished", "Executor_signalLocalReady", "Executor_takeOwnerPoll",
       "Executor_offerOwnerItem", "Executor_beginOwnerPoll", "Executor_endOwnerPoll",
       "Executor_ownerPollClosed"] then
    some .inject
  else if containsAny name
      ["LeanIn_Task_Join", "LeanIn_Task_Cancel", "LeanIn_Task_Ctx", "LeanIn_Task_Async",
       "LeanIn_Task_settleCompleted", "LeanIn_Task_Task_", "LeanIn_Task_join",
       "np_atomic_u64_increment_checked", "np_join_value_"] then
    some .joinCancelSpawn
  else if containsAny name
      ["LeanIn_Task_Item_", "lean_alloc", "lean_free", "lean_dec_ref", "lean_inc_ref", "lean_del_",
       "lean_mark", "lean_apply", "lean_st_ref", "lean_copy", "lean_persistent", "lean_ctor",
       "lean_box", "lean_unbox", "lean_mk_", "lean_string_", "fix_args", "mi_free", "mi_malloc",
       "_int_malloc", "_int_free", "malloc", "free", "memcpy", "memset"] then
    some .itemAllocApply
  else if containsAny name
      ["Std_Mutex_atomically", "Std_Mutex_tryAtomically", "Std_Mutex_atomicallyOnce",
       "BaseMutex", "lean_io_basemutex", "pthread_mutex", "pthread_cond", "Std_Condvar",
       "lean_io_condvar", "Condvar"] then
    some .mutexPrimitives
  else if containsAny name ["LeanIn_Sched_Executor_", "LeanIn_Sched_OwnerCell_"] then
    -- The remaining executor/owner-cell symbols are the owner-path verbs themselves
    -- (`submitLocal`, `spawnLocal`, `takeOrdinaryReport`, `takeReport`, `cell`, ...).
    some .poolOwnerVerbs
  else
    none

private structure InstructionBuckets where
  total            : Nat := 0
  poolOwnerVerbs   : Nat := 0
  tick             : Nat := 0
  stealFlush       : Nat := 0
  victimCellMutex  : Nat := 0
  inject           : Nat := 0
  joinCancelSpawn  : Nat := 0
  itemAllocApply   : Nat := 0
  mutexPrimitives  : Nat := 0
deriving Inhabited

private def addToBucket (b : InstructionBuckets) (bucket : Option AttributionBucket) (n : Nat) :
    InstructionBuckets :=
  match bucket with
  | some .poolOwnerVerbs => { b with poolOwnerVerbs := b.poolOwnerVerbs + n }
  | some .tick => { b with tick := b.tick + n }
  | some .stealFlush => { b with stealFlush := b.stealFlush + n }
  | some .victimCellMutex => { b with victimCellMutex := b.victimCellMutex + n }
  | some .inject => { b with inject := b.inject + n }
  | some .joinCancelSpawn => { b with joinCancelSpawn := b.joinCancelSpawn + n }
  | some .itemAllocApply => { b with itemAllocApply := b.itemAllocApply + n }
  | some .mutexPrimitives => { b with mutexPrimitives := b.mutexPrimitives + n }
  | none => b

/-- Sum one annotated profile's self costs into buckets, with `total` from the `PROGRAM TOTALS` row. -/
private def parseAnnotate (multiWorker : Bool) (text : String) : InstructionBuckets :=
  text.splitOn "\n" |>.foldl (fun acc line =>
    match parseAnnotateRow line with
    | none => acc
    | some (n, name) =>
        if name == "PROGRAM TOTALS" then { acc with total := n }
        else addToBucket acc (bucketOfFunction multiWorker name) n) {}

private def natDelta (a b : Nat) : Nat := if b ≤ a then a - b else 0

private def bucketDelta (big base : InstructionBuckets) : InstructionBuckets where
  total := natDelta big.total base.total
  poolOwnerVerbs := natDelta big.poolOwnerVerbs base.poolOwnerVerbs
  tick := natDelta big.tick base.tick
  stealFlush := natDelta big.stealFlush base.stealFlush
  victimCellMutex := natDelta big.victimCellMutex base.victimCellMutex
  inject := natDelta big.inject base.inject
  joinCancelSpawn := natDelta big.joinCancelSpawn base.joinCancelSpawn
  itemAllocApply := natDelta big.itemAllocApply base.itemAllocApply
  mutexPrimitives := natDelta big.mutexPrimitives base.mutexPrimitives

/-- **The callgrind attribution.** Profile the production path at `steps` and at `0` in two child runs of
this same executable, annotate both, and take the delta so process startup, executor construction and the
runtime's fixed program setup cancel. Both children run uncapped. -/
private def callgrindAttribution (steps workers : Nat) : IO InstructionBuckets := do
  let exe ← IO.appPath
  let multiWorker := 1 < workers
  let big ← IO.FS.withTempFile fun _ out => do
    runCallgrindChild exe out steps workers
    let annotated ← annotateCallgrind out
    return parseAnnotate multiWorker annotated
  let base ← IO.FS.withTempFile fun _ out => do
    runCallgrindChild exe out 0 workers
    let annotated ← annotateCallgrind out
    return parseAnnotate multiWorker annotated
  return bucketDelta big base

/-- **The pool-step point.** Time one measured spawn+await batch (after an optional untimed warm-up batch),
cap both phases, then attribute instructions through the callgrind slope and print one record carrying the
wall figure and every bucket. With `--workers N` (`N >= 2`) the multi-worker steal/flush workload replaces
the spawn+await workload; it reports its recorded steal and flush counts and defects if either is zero, and
its victim-cell mutex bucket attributes the steal/flush cell-mutex path explicitly. An enclosing callgrind
profile takes the no-nested-profiler branch: the workload runs uncapped once and the wall record is printed
without instruction buckets, because the enclosing profile is where those instructions are counted. -/
private def poolStepSample (workers warmupItems measuredItems : Nat) (caps : Caps) : IO Unit := do
  announceArm "pool-step"
  if workers == 1 then
    if 0 < warmupItems then
      let warmupElapsed ← poolStepPhase warmupItems
      checkCap "pool-step" "warmup" warmupItems caps.warmupNs warmupElapsed
    let elapsed ← poolStepPhase measuredItems
    checkCap "pool-step" "measured" measuredItems caps.budgetNs elapsed
    if ← underValgrind then
      IO.println (s!"pinnedbench|load=pool-step|steps={measuredItems}|items={measuredItems}"
        ++ s!"|attempted={measuredItems}|matched={measuredItems}|unmatched=0"
        ++ s!"|elapsedNs={elapsed}|nsPerStep={elapsed / measuredItems}"
        ++ s!"|timedPhase=oneMonotonicStartAndEnd|instructionSource=externalCallgrind")
      (← IO.getStdout).flush
      return
    let b ← callgrindAttribution measuredItems workers
    let per : Nat → Nat := fun n => n / measuredItems
    let namedSum := b.poolOwnerVerbs + b.tick + b.stealFlush + b.inject + b.joinCancelSpawn +
      b.itemAllocApply + b.mutexPrimitives
    let otherTotal := if namedSum ≤ b.total then b.total - namedSum else 0
    IO.println (s!"pinnedbench|load=pool-step|steps={measuredItems}|items={measuredItems}"
      ++ s!"|attempted={measuredItems}|matched={measuredItems}|unmatched=0"
      ++ s!"|elapsedNs={elapsed}|nsPerStep={elapsed / measuredItems}"
      ++ s!"|timedPhase=oneMonotonicStartAndEnd"
      ++ s!"|instructionSource=callgrindSlope|callgrindSteps={measuredItems}|callgrindBaselineSteps=0"
      ++ s!"|totalInstructions={b.total}|totalPerStep={per b.total}"
      ++ s!"|poolOwnerVerbsPerStep={per b.poolOwnerVerbs}"
      ++ s!"|tickPerStep={per b.tick}"
      ++ s!"|stealFlushPerStep={per b.stealFlush}"
      ++ s!"|injectPerStep={per b.inject}"
      ++ s!"|joinCancelSpawnPerStep={per b.joinCancelSpawn}"
      ++ s!"|itemAllocApplyPerStep={per b.itemAllocApply}"
      ++ s!"|mutexPrimitivesPerStep={per b.mutexPrimitives}"
      ++ s!"|otherPerStep={per otherTotal}"
      ++ s!"|bucketBasis=callgrindSelfCostSymbolBuckets")
    (← IO.getStdout).flush
  else
    if 0 < warmupItems then
      let (warmupElapsed, _, _) ← poolStepMultiPhase workers warmupItems
      checkCap "pool-step" "warmup" warmupItems caps.warmupNs warmupElapsed
    let (elapsed, steals, flushes) ← poolStepMultiPhase workers measuredItems
    checkCap "pool-step" "measured" measuredItems caps.budgetNs elapsed
    if steals == 0 then
      setupDefect "pool-step" "zeroSteals" s!"steps={measuredItems}|workers={workers}"
    if flushes == 0 then
      setupDefect "pool-step" "zeroFlushes" s!"steps={measuredItems}|workers={workers}"
    if ← underValgrind then
      IO.println (s!"pinnedbench|load=pool-step|steps={measuredItems}|items={measuredItems}"
        ++ s!"|workers={workers}|steals={steals}|flushes={flushes}"
        ++ s!"|attempted={measuredItems}|matched={measuredItems}|unmatched=0"
        ++ s!"|elapsedNs={elapsed}|nsPerStep={elapsed / measuredItems}"
        ++ s!"|timedPhase=oneMonotonicStartAndEnd|instructionSource=externalCallgrind")
      (← IO.getStdout).flush
      return
    let b ← callgrindAttribution measuredItems workers
    let per : Nat → Nat := fun n => n / measuredItems
    let namedSum := b.poolOwnerVerbs + b.tick + b.stealFlush + b.victimCellMutex + b.inject +
      b.joinCancelSpawn + b.itemAllocApply + b.mutexPrimitives
    let otherTotal := if namedSum ≤ b.total then b.total - namedSum else 0
    IO.println (s!"pinnedbench|load=pool-step|steps={measuredItems}|items={measuredItems}"
      ++ s!"|workers={workers}|steals={steals}|flushes={flushes}"
      ++ s!"|attempted={measuredItems}|matched={measuredItems}|unmatched=0"
      ++ s!"|elapsedNs={elapsed}|nsPerStep={elapsed / measuredItems}"
      ++ s!"|timedPhase=oneMonotonicStartAndEnd"
      ++ s!"|instructionSource=callgrindSlope|callgrindSteps={measuredItems}|callgrindBaselineSteps=0"
      ++ s!"|callerAttribution=separateCallers1"
      ++ s!"|totalInstructions={b.total}|totalPerStep={per b.total}"
      ++ s!"|poolOwnerVerbsPerStep={per b.poolOwnerVerbs}"
      ++ s!"|tickPerStep={per b.tick}"
      ++ s!"|stealFlushPerStep={per b.stealFlush}"
      ++ s!"|victimCellMutexPerStep={per b.victimCellMutex}"
      ++ s!"|injectPerStep={per b.inject}"
      ++ s!"|joinCancelSpawnPerStep={per b.joinCancelSpawn}"
      ++ s!"|itemAllocApplyPerStep={per b.itemAllocApply}"
      ++ s!"|mutexPrimitivesPerStep={per b.mutexPrimitives}"
      ++ s!"|otherPerStep={per otherTotal}"
      ++ s!"|bucketBasis=callgrindSelfCostSymbolBuckets")
    (← IO.getStdout).flush

/-! ### Pool pair: owner-path ceiling and thief cost in one invocation -/

private inductive PairArm where
  | production
  | baseMutex
  | privateRef
  | thief

private def pairArmName : PairArm → String
  | .production => "production"
  | .baseMutex => "baseMutex"
  | .privateRef => "privateRef"
  | .thief => "thief"

/-- The thief victim ring's capacity, chosen so a measured span can prefill `--iterations` items (default
20 000) before the single monotonic start reading; the capacity is a type constant and allocates nothing. -/
private def poolPairThiefCap : Nat := 1_000_000

/-- Prefill the thief arm's victim ring with `ops` items outside its timed span, through the cell's direct
owner verbs, so every timed `Executor.stealInto` takes one item from a populated victim cell. The victim is
worker `1` of the thief executor and the thief is worker `0`; a count over the configured capacity is refused
as a setup defect rather than silently overflowing the ring. -/
private def poolPairPopulateVictim (victim : Sched.Executor UInt64 poolPairThiefCap)
    (ops : Nat) : IO Unit := do
  if poolPairThiefCap < ops then
    setupDefect "pool-pair" "victimCapacity"
      s!"iterations={ops}|victimCapacity={poolPairThiefCap}"
  let cell := victim.cell 1
  cell.lockOwner
  let p ← cell.getOwner
  let mut q := p
  for k in [0:ops] do
    q := (q.submit (UInt64.ofNat (k + 1))).2
  cell.setOwner q
  cell.unlockOwner

/-- **One arm's timed span**: `ops` owner submit/take pairs, or `ops` single-item steals for the thief arm.
The production arm takes the executor's own per-worker `OwnerCell` with the direct owner verbs and a
`Pool.submit`/`Pool.take` pair; the bare-mutex calibration takes two `Std.BaseMutex` lock/unlock pairs (one
per pool transaction of the owner pair); the private-ref calibration runs the same pool pair through a
private `IO.Ref` with no lock; the thief arm prefills its victim cell outside the span and then performs one
`Executor.stealInto` per op against that populated victim cell. One monotonic span per arm, no per-item clock. -/
private def poolPairArmOnce (arm : PairArm) (e : Sched.Executor UInt64 256)
    (victim : Sched.Executor UInt64 poolPairThiefCap)
    (mtx : Std.BaseMutex) (ref : IO.Ref (Sched.Pool UInt64 256)) (ops : Nat) : IO Nat := do
  match arm with
  | .production =>
      let cell := e.cell 0
      let start ← IO.monoNanosNow
      for _ in [0:ops] do
        cell.lockOwner
        let p ← cell.getOwner
        let r := p.submit (1 : UInt64)
        cell.setOwner r.2
        cell.unlockOwner
        cell.lockOwner
        let p ← cell.getOwner
        let r := p.take
        cell.setOwner r.2
        cell.unlockOwner
      let stop ← IO.monoNanosNow
      return stop - start
  | .baseMutex =>
      let start ← IO.monoNanosNow
      for _ in [0:ops] do
        Std.BaseMutex.lock mtx
        Std.BaseMutex.unlock mtx
        Std.BaseMutex.lock mtx
        Std.BaseMutex.unlock mtx
      let stop ← IO.monoNanosNow
      return stop - start
  | .privateRef =>
      let start ← IO.monoNanosNow
      for _ in [0:ops] do
        let p ← ref.get
        let r := p.submit (1 : UInt64)
        ref.set r.2
        let p ← ref.get
        let r := p.take
        ref.set r.2
      let stop ← IO.monoNanosNow
      return stop - start
  | .thief =>
      poolPairPopulateVictim victim ops
      let start ← IO.monoNanosNow
      for _ in [0:ops] do
        match ← victim.stealInto 0 1 with
        | some _ => pure ()
        | none =>
            setupDefect "pool-pair" "emptyVictim" s!"iterations={ops}"
      let stop ← IO.monoNanosNow
      return stop - start

private def insertNat (x : Nat) : List Nat → List Nat
  | [] => [x]
  | y :: ys => if x ≤ y then x :: y :: ys else y :: insertNat x ys

private def sortedNats (xs : List Nat) : List Nat :=
  xs.foldl (fun acc x => insertNat x acc) []

private def nthNat : List Nat → Nat → Nat
  | [], _ => 0
  | x :: _, 0 => x
  | _ :: xs, n + 1 => nthNat xs n

/-- The minimum and upper median of a nonempty list, as `(min, median)`. -/
private def minAndMedian (xs : List Nat) : Nat × Nat :=
  let sorted := sortedNats xs
  (nthNat sorted 0, nthNat sorted (sorted.length / 2))

private def ratioString (a b : Nat) : String :=
  if b == 0 then "0" else toString (a.toFloat / b.toFloat)

/-- **The pool-pair point.** One invocation, four interleaved arms over `pairs` alternating forward/reverse
orders: the owner production pair, the bare-mutex and private-ref calibration arms, and the thief arm (one
`Executor.stealInto` per op against a populated victim cell). `iterations` ops per arm span, optional per-arm
warm-up and phase caps. Prints per-arm minima and medians and same-run ratios, including the thief arm's
ns/steal and its ratios against the owner pair; the calibration arms are instrument constants. -/
private def poolPairRun (iterations pairs warmupItems : Nat) (caps : Caps) : IO UInt32 := do
  announceArm "pool-pair"
  let e ← Sched.Executor.new UInt64 256 1
  let victim ← Sched.Executor.new UInt64 poolPairThiefCap 2
  let mtx ← Std.BaseMutex.new
  let ref ← IO.mkRef (Sched.emptyPool UInt64 256)
  -- A running executor's pool cell is reachable from a thief's thread; touch the cell from another thread so
  -- the production arm measures the marked/shared cell it actually runs with.
  let touch ← IO.asTask
    (do
      let _ ← (e.cell 0).inspect (fun _ => (pure () : IO Unit))
      pure ())
    _root_.Task.Priority.dedicated
  match ← IO.wait touch with
  | .ok _ => pure ()
  | .error ex => throw ex
  let arms : Array PairArm := #[.production, .baseMutex, .privateRef, .thief]
  if 0 < warmupItems then
    for arm in arms do
      let warmupElapsed ← poolPairArmOnce arm e victim mtx ref warmupItems
      checkCap "pool-pair" s!"warmup-{pairArmName arm}" warmupItems caps.warmupNs warmupElapsed
  let mut prodVals : List Nat := []
  let mut baseVals : List Nat := []
  let mut refVals : List Nat := []
  let mut thiefVals : List Nat := []
  for round in [1:pairs + 1] do
    let order := if round % 2 == 1 then arms else arms.reverse
    let mut prod := 0
    let mut base := 0
    let mut priv := 0
    let mut thief := 0
    for arm in order do
      let elapsed ← poolPairArmOnce arm e victim mtx ref iterations
      checkCap "pool-pair" s!"round-{round}-{pairArmName arm}" iterations caps.budgetNs elapsed
      match arm with
      | .production => prod := elapsed
      | .baseMutex => base := elapsed
      | .privateRef => priv := elapsed
      | .thief => thief := elapsed
    prodVals := prodVals ++ [prod]
    baseVals := baseVals ++ [base]
    refVals := refVals ++ [priv]
    thiefVals := thiefVals ++ [thief]
  let p ← (e.cell 0).inspect pure
  unless p.inFlight == 0 do
    setupDefect "pool-pair" "unbalancedPool" s!"productionInFlight={p.inFlight}"
  let pr ← ref.get
  unless pr.inFlight == 0 do
    setupDefect "pool-pair" "unbalancedPool" s!"privateRefInFlight={pr.inFlight}"
  let pv ← (victim.cell 1).inspect pure
  unless pv.inFlight == 0 do
    setupDefect "pool-pair" "unbalancedPool" s!"thiefVictimInFlight={pv.inFlight}"
  let (prodMin, prodMed) := minAndMedian prodVals
  let (baseMin, baseMed) := minAndMedian baseVals
  let (refMin, refMed) := minAndMedian refVals
  let (thiefMin, thiefMed) := minAndMedian thiefVals
  let perPair : Nat → Nat := fun elapsed => elapsed / iterations
  let line := s!"pinnedbench|load=pool-pair|iterations={iterations}|pairs={pairs}"
    ++ s!"|warmupItems={warmupItems}|arms=4|order=alternatingForwardReverse"
    ++ s!"|timedSpan=oneMonotonicStartAndEnd"
    ++ s!"|productionMinElapsedNs={prodMin}|productionMedianElapsedNs={prodMed}"
    ++ s!"|productionMinNsPerPair={perPair prodMin}|productionMedianNsPerPair={perPair prodMed}"
    ++ s!"|baseMutexMinElapsedNs={baseMin}|baseMutexMedianElapsedNs={baseMed}"
    ++ s!"|baseMutexMinNsPerPair={perPair baseMin}|baseMutexMedianNsPerPair={perPair baseMed}"
    ++ s!"|privateRefMinElapsedNs={refMin}|privateRefMedianElapsedNs={refMed}"
    ++ s!"|privateRefMinNsPerPair={perPair refMin}|privateRefMedianNsPerPair={perPair refMed}"
    ++ s!"|thiefMinElapsedNs={thiefMin}|thiefMedianElapsedNs={thiefMed}"
    ++ s!"|thiefMinNsPerSteal={perPair thiefMin}|thiefMedianNsPerSteal={perPair thiefMed}"
    ++ s!"|minRatioProductionOverBaseMutex={ratioString prodMin baseMin}"
    ++ s!"|medianRatioProductionOverBaseMutex={ratioString prodMed baseMed}"
    ++ s!"|minRatioProductionOverPrivateRef={ratioString prodMin refMin}"
    ++ s!"|medianRatioProductionOverPrivateRef={ratioString prodMed refMed}"
    ++ s!"|minRatioBaseMutexOverPrivateRef={ratioString baseMin refMin}"
    ++ s!"|medianRatioBaseMutexOverPrivateRef={ratioString baseMed refMed}"
    ++ s!"|minRatioThiefOverProduction={ratioString thiefMin prodMin}"
    ++ s!"|medianRatioThiefOverProduction={ratioString thiefMed prodMed}"
    ++ s!"|minRatioProductionOverThief={ratioString prodMin thiefMin}"
    ++ s!"|medianRatioProductionOverThief={ratioString prodMed thiefMed}"
    ++ s!"|calibrationBasis=instrumentConstants|ratioBasis=minimaAndMediansFromSameRun"
  IO.println line
  (← IO.getStdout).flush
  return 0

/-- The driver's flag surface: one component route, one owner-work run, one pool-step run (single- or
multi-worker), or one pool-pair run; the modes stay separate and a flag belonging to another mode is
refused. -/
private structure Options where
  componentTake  : Option String := none
  ownerWork      : Option Nat := none
  poolStep       : Bool := false
  poolPair       : Bool := false
  workOnly       : Bool := false
  gateOnly       : Bool := false
  traceAck       : Bool := false
  showCaps       : Bool := false
  warmupItems    : Nat := 0
  items          : Nat := 3000
  itemsSpecified : Bool := false
  pairs          : Option Nat := none
  workers        : Option Nat := none
  warmupSeconds  : Option Nat := none
  sampleSeconds  : Option Nat := none

/-- A whole-number flag value, or a loud failure naming the flag and what was given. -/
private def natOf (flag value : String) : IO Nat := do
  match String.toNat? value with
  | some n => return n
  | none => throw (IO.userError s!"pinned bench: {flag} needs a whole number, got {value}")

/-- Parse the frozen flag surface in any order. An unknown or incomplete token is an error rather than a
silent default, because a mistyped measurement flag would be read later as data. -/
private partial def parseArgs (o : Options) : List String → IO Options
  | [] => return o
  | "--component-take" :: v :: rest =>
      if v == "owner-take" || v == "foreign-take" then
        parseArgs { o with componentTake := some v } rest
      else
        throw (IO.userError
          s!"pinned bench: --component-take must be owner-take or foreign-take, got {v}")
  | "--owner-work" :: v :: rest => do
      let n ← natOf "--owner-work" v
      parseArgs { o with ownerWork := some n } rest
  | "--items" :: v :: rest => do
      let n ← natOf "--items" v
      parseArgs { o with items := n, itemsSpecified := true } rest
  | "--iterations" :: v :: rest => do
      let n ← natOf "--iterations" v
      parseArgs { o with items := n, itemsSpecified := true } rest
  | "--warmup-items" :: v :: rest => do
      let n ← natOf "--warmup-items" v
      parseArgs { o with warmupItems := n } rest
  | "--warmup-seconds" :: v :: rest => do
      let n ← natOf "--warmup-seconds" v
      parseArgs { o with warmupSeconds := some n } rest
  | "--sample-seconds" :: v :: rest => do
      let n ← natOf "--sample-seconds" v
      parseArgs { o with sampleSeconds := some n } rest
  | "--pool-step" :: rest => parseArgs { o with poolStep := true } rest
  | "--pool-pair" :: rest => parseArgs { o with poolPair := true } rest
  | "--pairs" :: v :: rest => do
      let n ← natOf "--pairs" v
      parseArgs { o with pairs := some n } rest
  | "--workers" :: v :: rest => do
      let n ← natOf "--workers" v
      parseArgs { o with workers := some n } rest
  | "--work-only" :: rest => parseArgs { o with workOnly := true } rest
  | "--gate-only" :: rest => parseArgs { o with gateOnly := true } rest
  | "--trace-ack" :: rest => parseArgs { o with traceAck := true } rest
  | "--show-caps" :: rest => parseArgs { o with showCaps := true } rest
  | a :: _ =>
      throw (IO.userError
        s!"pinned bench: unknown or incomplete argument {a}; expected --component-take owner-take|foreign-take, --owner-work W, --pool-step, --pool-pair, --pairs P, --workers N, --iterations N, --items N, --warmup-items N, --warmup-seconds N, --sample-seconds N, --work-only, --gate-only, --trace-ack or --show-caps")

/-- A cap flag must be positive and is converted from seconds to the nanoseconds `checkCap` compares: a
zero-second cap cannot contain any batch, so it is a mistyped option rather than a bound. -/
private def positiveSeconds (flag : String) (value : Option Nat) : IO (Option Nat) := do
  match value with
  | none => return none
  | some n =>
      if n == 0 then
        throw (IO.userError s!"pinned bench: {flag} must be positive, got 0")
      else
        return some (n * 1_000_000_000)

/-- The component mode: one route, an optional warm-up, one timed batch. Work-only, gate-only and trace flags
do not belong here and are refused instead of ignored. -/
private def runComponent (o : Options) (mode : String) : IO UInt32 := do
  if o.workers.isSome then
    throw (IO.userError "pinned bench: --workers belongs to --pool-step, not --component-take")
  if o.workOnly then
    throw (IO.userError "pinned bench: --work-only belongs to --owner-work, not --component-take")
  if o.gateOnly then
    throw (IO.userError "pinned bench: --gate-only belongs to --owner-work, not --component-take")
  if o.traceAck then
    throw (IO.userError "pinned bench: --trace-ack belongs to --owner-work, not --component-take")
  if o.pairs.isSome then
    throw (IO.userError "pinned bench: --pairs belongs to --pool-pair, not --component-take")
  if o.items == 0 then
    throw (IO.userError "pinned bench: --iterations must be positive")
  let warmupCaps ← positiveSeconds "--warmup-seconds" o.warmupSeconds
  let budgetCaps ← positiveSeconds "--sample-seconds" o.sampleSeconds
  if warmupCaps.isSome && o.warmupItems == 0 then
    throw (IO.userError
      "pinned bench: --warmup-seconds caps a warm-up, but --warmup-items is 0; give a warm-up count or drop the cap")
  let caps : Caps := { warmupNs := warmupCaps, budgetNs := budgetCaps }
  componentSample mode o.warmupItems o.items caps
  return 0

/-- The staged-break env seam: unset is the healthy producer, `no-ready` withholds the ready handshake and
`drop-push-at=<k>` withholds item `k`'s push. Any other value is refused naming the variable rather than
silently ignored. -/
private def parseStagedBreak : IO StagedBreak := do
  let bad (v : String) : IO StagedBreak :=
    throw (IO.userError
      s!"pinned bench: PINNED_LANE_BENCH_STAGE_BREAK='{v}' is not a staging break; expected no-ready or drop-push-at=<positive item>")
  match ← IO.getEnv "PINNED_LANE_BENCH_STAGE_BREAK" with
  | none => return .none
  | some v =>
      if v == "no-ready" then
        return .noReady
      else
        match v.splitOn "drop-push-at=" with
        | ["", kStr] =>
            match String.toNat? kStr with
            | some k => if k == 0 then bad v else return .dropPushAt k
            | none => bad v
        | _ => bad v

/-- The owner-work mode: the timed cycle, its work-only or gate-only calibration, or the two-item
acknowledgement trace. Each variant refuses the flags that would be silently unused in it. -/
private def runOwnerWork (o : Options) (ownerWork : Nat) : IO UInt32 := do
  if o.workers.isSome then
    throw (IO.userError "pinned bench: --workers belongs to --pool-step, not --owner-work")
  if o.pairs.isSome then
    throw (IO.userError "pinned bench: --pairs belongs to --pool-pair, not --owner-work")
  if ownerWork == 0 then
    throw (IO.userError "pinned bench: --owner-work must be positive")
  if o.workOnly && o.gateOnly then
    throw (IO.userError "pinned bench: --work-only and --gate-only are separate owner-work calibrations")
  let staged ← parseStagedBreak
  if o.workOnly || o.gateOnly then
    if o.traceAck then
      throw (IO.userError
        "pinned bench: --trace-ack is a separate owner-work mode from --work-only and --gate-only")
    if o.warmupItems != 0 then
      throw (IO.userError "pinned bench: a calibration runs no cycle, so it takes no --warmup-items")
    if o.warmupSeconds.isSome || o.sampleSeconds.isSome then
      throw (IO.userError "pinned bench: a calibration runs no capped phase, so it takes no second cap")
    if o.items == 0 then
      throw (IO.userError "pinned bench: --items must be positive")
    if o.workOnly then
      match staged with
      | .none => pure ()
      | _ =>
          throw (IO.userError
            "pinned bench: PINNED_LANE_BENCH_STAGE_BREAK stages the producer, which --work-only does not run")
      workOnlySample ownerWork o.items
    else
      gateOnlySample ownerWork o.items staged
  else if o.traceAck then
    if o.warmupItems != 0 then
      throw (IO.userError "pinned bench: --trace-ack runs exactly two deliveries, so it takes no --warmup-items")
    if o.warmupSeconds.isSome || o.sampleSeconds.isSome then
      throw (IO.userError "pinned bench: --trace-ack reports no phase, so it takes no second cap")
    traceAckRun ownerWork o.items staged
  else
    if o.items == 0 then
      throw (IO.userError "pinned bench: --items must be positive")
    let warmupCaps ← positiveSeconds "--warmup-seconds" o.warmupSeconds
    let budgetCaps ← positiveSeconds "--sample-seconds" o.sampleSeconds
    if warmupCaps.isSome && o.warmupItems == 0 then
      throw (IO.userError
        "pinned bench: --warmup-seconds caps a warm-up, but --warmup-items is 0; give a warm-up count or drop the cap")
    let caps : Caps := { warmupNs := warmupCaps, budgetNs := budgetCaps }
    ownerWorkSample ownerWork o.warmupItems o.items caps staged
    return 0

/-- The pool-step mode: the spawn+await workload, its optional warm-up and caps, its wall timing and the
callgrind attribution. The attribution child runs only the workload at the given count (0 is the baseline).
Work-only, gate-only, trace and pool-pair flags do not belong here and are refused. -/
private def runPoolStep (o : Options) : IO UInt32 := do
  if o.workOnly then
    throw (IO.userError "pinned bench: --work-only belongs to --owner-work, not --pool-step")
  if o.gateOnly then
    throw (IO.userError "pinned bench: --gate-only belongs to --owner-work, not --pool-step")
  if o.traceAck then
    throw (IO.userError "pinned bench: --trace-ack belongs to --owner-work, not --pool-step")
  if o.pairs.isSome then
    throw (IO.userError "pinned bench: --pairs belongs to --pool-pair, not --pool-step")
  let workers := o.workers.getD 1
  if 1 < workers then
    pure ()
  else if o.workers.isSome then
    throw (IO.userError "pinned bench: --workers selects the multi-worker pool-step variant and needs at least 2 workers; omit --workers for the single-worker workload")
  let steps := if o.itemsSpecified then o.items else 10000
  match ← IO.getEnv callgrindChildEnv with
  | some _ =>
      if 1 < workers then
        poolStepMultiAttributionWorkload workers steps
      else
        poolStepAttributionWorkload steps
      return 0
  | none =>
      if steps == 0 then
        throw (IO.userError "pinned bench: --iterations must be positive")
      let warmupCaps ← positiveSeconds "--warmup-seconds" o.warmupSeconds
      let budgetCaps ← positiveSeconds "--sample-seconds" o.sampleSeconds
      if warmupCaps.isSome && o.warmupItems == 0 then
        throw (IO.userError
          "pinned bench: --warmup-seconds caps a warm-up, but --warmup-items is 0; give a warm-up count or drop the cap")
      let caps : Caps := { warmupNs := warmupCaps, budgetNs := budgetCaps }
      poolStepSample workers o.warmupItems steps caps
      return 0

/-- The pool-pair mode: one invocation, four interleaved arms (production, baseMutex, privateRef, and the
thief). Work-only, gate-only and trace flags do not
belong here and are refused. -/
private def runPoolPair (o : Options) : IO UInt32 := do
  if o.workers.isSome then
    throw (IO.userError "pinned bench: --workers belongs to --pool-step, not --pool-pair")
  if o.workOnly then
    throw (IO.userError "pinned bench: --work-only belongs to --owner-work, not --pool-pair")
  if o.gateOnly then
    throw (IO.userError "pinned bench: --gate-only belongs to --owner-work, not --pool-pair")
  if o.traceAck then
    throw (IO.userError "pinned bench: --trace-ack belongs to --owner-work, not --pool-pair")
  let iterations := if o.itemsSpecified then o.items else 20000
  if iterations == 0 then
    throw (IO.userError "pinned bench: --iterations must be positive")
  let pairs := o.pairs.getD 9
  if pairs == 0 then
    throw (IO.userError "pinned bench: --pairs must be positive")
  let warmupCaps ← positiveSeconds "--warmup-seconds" o.warmupSeconds
  let budgetCaps ← positiveSeconds "--sample-seconds" o.sampleSeconds
  if warmupCaps.isSome && o.warmupItems == 0 then
    throw (IO.userError
      "pinned bench: --warmup-seconds caps a warm-up, but --warmup-items is 0; give a warm-up count or drop the cap")
  let caps : Caps := { warmupNs := warmupCaps, budgetNs := budgetCaps }
  poolPairRun iterations pairs o.warmupItems caps

/-- **The cap-inspection mode.** With no measurement, convert both cap flags through the same parser and
converter the benchmark uses and print the exact nanosecond values. A missing or zero cap, or any benchmark
mode, is refused rather than silently ignored. -/
private def showCaps (o : Options) : IO UInt32 := do
  if o.componentTake.isSome then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --component-take")
  if o.ownerWork.isSome then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --owner-work")
  if o.poolStep then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --pool-step")
  if o.poolPair then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --pool-pair")
  if o.pairs.isSome then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --pairs")
  if o.workers.isSome then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --workers")
  if o.workOnly || o.gateOnly then
    throw (IO.userError
      "pinned bench: --show-caps inspects the caps only; it does not take --work-only or --gate-only")
  if o.traceAck then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --trace-ack")
  let warmupCaps ← positiveSeconds "--warmup-seconds" o.warmupSeconds
  let sampleCaps ← positiveSeconds "--sample-seconds" o.sampleSeconds
  match warmupCaps, sampleCaps with
  | some warmupCapNs, some sampleCapNs =>
      IO.println s!"pinnedbenchcaps|warmupCapNs={warmupCapNs}|sampleCapNs={sampleCapNs}"
      return 0
  | none, _ => throw (IO.userError "pinned bench: --show-caps needs --warmup-seconds")
  | _, none => throw (IO.userError "pinned bench: --show-caps needs --sample-seconds")

/-- **The mode's entry point.** Exactly one mode: a cap inspection, a component route, an owner-work run,
a pool-step attribution run, or a pool-pair run. More than one, or none, is refused rather than guessed. -/
def run (args : List String) : IO UInt32 := do
  let o ← parseArgs ({} : Options) args
  if o.showCaps then
    showCaps o
  else if o.poolStep && (o.componentTake.isSome || o.ownerWork.isSome || o.poolPair) then
    throw (IO.userError
      "pinned bench: --pool-step is a separate mode from --component-take, --owner-work and --pool-pair; give exactly one")
  else if o.poolPair && (o.componentTake.isSome || o.ownerWork.isSome) then
    throw (IO.userError
      "pinned bench: --pool-pair is a separate mode from --component-take, --owner-work and --pool-step; give exactly one")
  else
    match o.componentTake, o.ownerWork with
    | some mode, none => runComponent o mode
    | none, some ownerWork => runOwnerWork o ownerWork
    | some _, some _ =>
        throw (IO.userError
          "pinned bench: --component-take and --owner-work are separate modes; give exactly one")
    | none, none =>
        if o.poolStep then runPoolStep o
        else if o.poolPair then runPoolPair o
        else throw (IO.userError
          "pinned bench: expected --component-take owner-take|foreign-take --iterations N, --owner-work W --items N, --pool-step --iterations N [--workers N] or --pool-pair")

end LeanIn.Exe.PinnedLaneBench

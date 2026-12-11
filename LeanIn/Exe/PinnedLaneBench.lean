module

public import Std
public import LeanIn.Sched.Executor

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
mutex and signals, performs the remaining W-1 operations, closes the window under the same mutex, and takes
the exact item with one `takePinned`. The producer waits for that exact window, acquires the same mutex,
re-verifies the window is still open, and pushes the exact ID while holding it. The acknowledgement of item n
is published under the same mutex that opens item n+1's window, so it lies after take n and before push n+1 by
construction. The owner never spins in a poll loop and never waits on a condition; only the producer may
briefly block on the state mutex while the owner holds it. A producer that misses the window is a setup
failure (exit 2) naming the item — no sample is ever retried, excluded or partly summarized — and a take that
finds the lane empty is likewise a setup failure.

The measured window is one monotonic span from the first measured work chunk to the last take, again with no
per-item clock reads; `--warmup-items M` runs M untimed cycles first, and `--warmup-seconds`/`--sample-seconds`
cap the warm-up and measured phases exactly as in the component mode.

`--work-only` runs the same W chunks for the same count with no executor, producer, gate or take: one
monotonic span, reported as `nsPerCycle`. It calibrates the work's own cost.

`--gate-only` runs the same W window, one-operation prefix, open/signal, producer entry and close for the same
count with no executor, push or take: the producer only enters the open window and is counted, exactly once
per cycle. One monotonic span, reported as `nsPerCycle`; a missed window or an entry count other than the fixed
cycle count is a setup failure. Gate-only minus work-only is the gate's estimated overhead, and the measured
phase's per-delivery figure minus gate-only is its delivery share; both are context, never gates.

`--trace-ack` with `--items 2` runs the two-delivery protocol and prints only the observed event order —
`push1 < take1 < ack1 < push2 < take2 < ack2` — with no performance figure. It validates the ordering that
the owner-work cycle relies on: the second push exists only after the first take's acknowledgement, and each
owner work chunk lies between two takes. A different order is a setup failure (exit 2).

## Records and exit status

Each measured batch prints one `pinnedbench|load=…` record carrying `items`, `attempted`, `matched`,
`unmatched=0`, the single `elapsedNs`, and `nsPerDelivery` or `nsPerCycle` over the fixed count. The
owner-work record names its gate counts per phase — `warmupWindows`/`warmupEntries` for the warm-up,
`measuredWindows`/`measuredEntries` for the measured phase, and `totalWindows`/`totalEntries` for their sum —
so no count can be read as belonging to the other phase. A setup defect prints one
`pinnedbenchpairingerror|load=…|kind=…|…` record and exits 2. Exit 0 is a completed batch; exit 1 is a runtime
failure; exit 2 is a setup failure, never a measurement.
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
private def componentBatch (e : Sched.Executor UInt64 256) (mode phase : String)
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

/-- The owner-work protocol's shared state. `running` opens and closes the phase. At most one window is open
at a time: `windowsOpened` counts the windows opened so far, so a producer can tell a window that has not
opened yet from one that has already closed; `windowItem` names the item whose window is open, and
`windowAccepted` records whether the producer's one action inside it was accepted. `acked` is the highest
acknowledged item, published under the same mutex that opens the next window; `entries` counts accepted
producer actions; `trace` collects the event order only in the acknowledgement-trace path. -/
private structure WorkState where
  running        : Bool := false
  acked          : Nat := 0
  windowsOpened  : Nat := 0
  windowOpen     : Bool := false
  windowItem     : Nat := 0
  windowAccepted : Bool := false
  entries        : Nat := 0
  trace          : Array String := #[]

/-- Append one event label to the trace, in the same mutex that orders the protocol's transitions. Used only
by the acknowledgement-trace path. -/
private def recordEvent (st : Std.Mutex WorkState) (label : String) : IO Unit :=
  st.atomically do
    let s ← get
    set { s with trace := s.trace.push label }

/-- The owner's gate open: acknowledge the previous item and open this item's window in one critical section,
then signal the producer. Because the acknowledgement is published here, before the window the next push
requires, the producer's next push cannot be recorded before it. The fixed one-operation prefix has already
run, so the work is provably under way when the window opens. -/
private def openWindow (st : Std.Mutex WorkState) (cv : Std.Condvar) (traceAck : Bool)
    (id : Nat) : IO Unit :=
  st.atomically do
    let s ← get
    let s := { s with acked := id - 1, windowsOpened := s.windowsOpened + 1, windowOpen := true,
                      windowItem := id, windowAccepted := false }
    let s :=
      if traceAck && 1 < id then
        { s with trace := s.trace.push s!"ack{id - 1}" }
      else s
    set s
    cv.notifyAll

/-- The owner's gate close, under the same mutex the window was opened with: take the window down and report
whether the producer's action was accepted inside it. A window closed without an accepted action is a missed
schedule, reported by the caller as a setup failure, never retried or excluded. -/
private def closeWindow (st : Std.Mutex WorkState) (cv : Std.Condvar) : IO Bool :=
  st.atomically do
    let s ← get
    let accepted := s.windowOpen && s.windowAccepted
    set { s with windowOpen := false, windowItem := 0, windowAccepted := false }
    cv.notifyAll
    return accepted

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
window for that item was open, under the same mutex the owner opened it with; `missed` means the window
closed first; `stopped` means the phase ended. -/
private inductive WindowOutcome where
  | entered
  | missed
  | stopped

/-- One producer attempt at item `id`'s window: park until the phase opens that exact window (after the
previous item's acknowledgement), ends, or closes it unobserved, then run `accept` under the same mutex the
window was opened with. The predicate is re-checked under the lock, so the producer never polls and never acts
outside an open window; `missed` is returned rather than waiting for a later window, so a missed schedule
cannot be retried. -/
private def windowAttempt (st : Std.Mutex WorkState) (cv : Std.Condvar) (id : Nat)
    (accept : WorkState → IO WorkState) : IO WindowOutcome :=
  st.atomicallyOnce cv
    (pred := do
      let s ← get
      return !s.running || (s.windowOpen && s.windowItem == id && s.acked + 1 == id)
        || id <= s.windowsOpened)
    (k := do
      let s ← get
      if !s.running then
        return WindowOutcome.stopped
      else if s.windowOpen && s.windowItem == id && s.acked + 1 == id then
        set (← accept s)
        return WindowOutcome.entered
      else
        return WindowOutcome.missed)

/-- The one off-owner producer. It waits for item `seq + 1`'s exact window and pushes that ID only while
holding the gate mutex with the window open, so the push cannot linearize after the owner's close. The trace
records the push before the push, so the event order cannot claim a push that did not precede the take that
follows it. A stop (or a reached total) ends it. `pushes` records how many pushes completed, for the owner's
structural count check after the join. -/
private def workProducer (e : Sched.Executor UInt64 256) (st : Std.Mutex WorkState)
    (cv : Std.Condvar) (total : Nat) (traceAck : Bool) (pushes : IO.Ref Nat) : IO Unit := do
  st.atomicallyOnce cv (pred := do return (← get).running) (k := do return ())
  let mut seq : Nat := 0
  while seq < total do
    let id := seq + 1
    let outcome ← windowAttempt st cv id fun s => do
      let s :=
        if traceAck then
          { s with trace := s.trace.push s!"push{id}" }
        else s
      e.pushPinnedRaw 0 (UInt64.ofNat id)
      pure { s with windowAccepted := true, entries := s.entries + 1 }
    match outcome with
    | .entered => seq := seq + 1
    | .missed  => seq := total
    | .stopped => seq := total
  pushes.set seq

/-- The gate-only producer: the same wait for an exact window as the measured cycle, but its one accepted
action is the entry itself, counted under the gate mutex for the caller's exact structural check. No executor,
no push and no take. -/
private def gateProducer (st : Std.Mutex WorkState) (cv : Std.Condvar)
    (total : Nat) (entries : IO.Ref Nat) : IO Unit := do
  st.atomicallyOnce cv (pred := do return (← get).running) (k := do return ())
  let mut seq : Nat := 0
  while seq < total do
    let id := seq + 1
    let outcome ← windowAttempt st cv id fun s =>
      pure { s with windowAccepted := true, entries := s.entries + 1 }
    match outcome with
    | .entered => seq := seq + 1
    | .missed  => seq := total
    | .stopped => seq := total
  entries.set seq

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

/-- **One owner-work run.** The owner opens the phase and immediately begins the cycle:
`warmupItems + measuredItems` times, a one-operation prefix, the item's window opened under the gate mutex,
the remaining W-1 operations, the window closed under the same mutex, and one `takePinned` with an exact-ID
check. The producer pushes item `n + 1` inside that item's open window while holding the same mutex, so the
push is provably inside the owner's work; the acknowledgement of item n is published when item n+1's window
opens, after take n and before push n+1. At the warm-up boundary the last warm-up acknowledgement is published
under the same mutex before the measured timer starts, so no item crosses the boundary. The measured window
ends immediately after the last take, before that delivery's acknowledgement. A stop and a structural join
follow; the push, acknowledgement, window and entry counts must equal the fixed total, and the warm-up and
measured parts must each equal their own fixed count. -/
private def ownerWorkRun (ownerWork warmupItems measuredItems : Nat)
    (traceAck : Bool) : IO WorkResult := do
  let load := "owner-work"
  let total := warmupItems + measuredItems
  let remainingWork := ownerWork - 1
  let e ← Sched.Executor.new UInt64 256 1
  let st ← Std.Mutex.new ({} : WorkState)
  let cv ← Std.Condvar.new
  let pushes ← IO.mkRef (0 : Nat)
  let producer ← IO.asTask (workProducer e st cv total traceAck pushes)
    _root_.Task.Priority.dedicated
  st.atomically do
    let s ← get
    set { s with running := true }
    cv.notifyAll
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
    openWindow st cv traceAck id
    digest := dependentWork remainingWork digest
    unless (← closeWindow st cv) do
      setupDefect load "windowMissed"
        s!"itemId={id}|phase={phase}|prefix=1|remaining={remainingWork}"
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
private def ownerWorkSample (ownerWork warmupItems measuredItems : Nat) (caps : Caps) : IO Unit := do
  announceArm "owner-work"
  let res ← ownerWorkRun ownerWork warmupItems measuredItems false
  if 0 < warmupItems then
    checkCap "owner-work" "warmup" warmupItems caps.warmupNs res.warmupNs
  checkCap "owner-work" "measured" measuredItems caps.budgetNs res.measuredNs
  IO.println (s!"pinnedbench|load=owner-work|ownerWork={ownerWork}|items={measuredItems}"
    ++ s!"|attempted={measuredItems}|matched={measuredItems}|unmatched=0"
    ++ s!"|elapsedNs={res.measuredNs}|nsPerDelivery={res.measuredNs / measuredItems}"
    ++ s!"|pairing=exactId|inFlight=1|producer=foreign"
    ++ s!"|gate=oneOpPrefixMutexWindow|prefix=1|remaining={ownerWork - 1}"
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
take: the producer only enters the open window and is counted, exactly once per cycle. One monotonic span; a
missed window or an entry count other than the fixed cycle count is a setup failure. Context, not a gate. -/
private def gateOnlySample (ownerWork items : Nat) : IO UInt32 := do
  let load := "owner-work-gate-only"
  let remainingWork := ownerWork - 1
  announceArm load
  let st ← Std.Mutex.new ({} : WorkState)
  let cv ← Std.Condvar.new
  let entries ← IO.mkRef (0 : Nat)
  let producer ← IO.asTask (gateProducer st cv items entries) _root_.Task.Priority.dedicated
  st.atomically do
    let s ← get
    set { s with running := true }
    cv.notifyAll
  let start ← IO.monoNanosNow
  let mut digest : UInt64 := 0
  let mut k : Nat := 0
  while k < items do
    let id := k + 1
    digest := dependentWork 1 digest
    openWindow st cv false id
    digest := dependentWork remainingWork digest
    unless (← closeWindow st cv) do
      setupDefect load "windowMissed"
        s!"itemId={id}|phase=gateOnly|prefix=1|remaining={remainingWork}"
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
    ++ s!"|gate=oneOpPrefixMutexWindow|prefix=1|remaining={remainingWork}"
    ++ s!"|timedPhase=oneMonotonicStartAndEnd|workDigest={digest}")
  return 0

/-- **The acknowledgement trace.** Two deliveries of the owner-work protocol, printed as the observed event
order with no performance figure. The expected order is the protocol's own claim: `push1` before `take1`
before `ack1` before `push2`, and each owner work chunk between two takes. A different order is a setup
failure naming what was observed. -/
private def traceAckRun (ownerWork items : Nat) : IO UInt32 := do
  unless items == 2 do
    setupDefect "owner-work" "unexpectedItems" s!"items={items}|expected=2"
  announceArm "owner-work-trace"
  let res ← ownerWorkRun ownerWork 0 items true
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

/-- The driver's flag surface: one component route or one owner-work run, and nothing else. -/
private structure Options where
  componentTake : Option String := none
  ownerWork     : Option Nat := none
  workOnly      : Bool := false
  gateOnly      : Bool := false
  traceAck      : Bool := false
  showCaps      : Bool := false
  warmupItems   : Nat := 0
  items         : Nat := 3000
  warmupSeconds : Option Nat := none
  sampleSeconds : Option Nat := none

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
      parseArgs { o with items := n } rest
  | "--iterations" :: v :: rest => do
      let n ← natOf "--iterations" v
      parseArgs { o with items := n } rest
  | "--warmup-items" :: v :: rest => do
      let n ← natOf "--warmup-items" v
      parseArgs { o with warmupItems := n } rest
  | "--warmup-seconds" :: v :: rest => do
      let n ← natOf "--warmup-seconds" v
      parseArgs { o with warmupSeconds := some n } rest
  | "--sample-seconds" :: v :: rest => do
      let n ← natOf "--sample-seconds" v
      parseArgs { o with sampleSeconds := some n } rest
  | "--work-only" :: rest => parseArgs { o with workOnly := true } rest
  | "--gate-only" :: rest => parseArgs { o with gateOnly := true } rest
  | "--trace-ack" :: rest => parseArgs { o with traceAck := true } rest
  | "--show-caps" :: rest => parseArgs { o with showCaps := true } rest
  | a :: _ =>
      throw (IO.userError
        s!"pinned bench: unknown or incomplete argument {a}; expected --component-take owner-take|foreign-take, --owner-work W, --items N, --warmup-items N, --warmup-seconds N, --sample-seconds N, --work-only, --gate-only, --trace-ack or --show-caps")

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
  if o.workOnly then
    throw (IO.userError "pinned bench: --work-only belongs to --owner-work, not --component-take")
  if o.gateOnly then
    throw (IO.userError "pinned bench: --gate-only belongs to --owner-work, not --component-take")
  if o.traceAck then
    throw (IO.userError "pinned bench: --trace-ack belongs to --owner-work, not --component-take")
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

/-- The owner-work mode: the timed cycle, its work-only or gate-only calibration, or the two-item
acknowledgement trace. Each variant refuses the flags that would be silently unused in it. -/
private def runOwnerWork (o : Options) (ownerWork : Nat) : IO UInt32 := do
  if ownerWork == 0 then
    throw (IO.userError "pinned bench: --owner-work must be positive")
  if o.workOnly && o.gateOnly then
    throw (IO.userError "pinned bench: --work-only and --gate-only are separate owner-work calibrations")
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
      workOnlySample ownerWork o.items
    else
      gateOnlySample ownerWork o.items
  else if o.traceAck then
    if o.warmupItems != 0 then
      throw (IO.userError "pinned bench: --trace-ack runs exactly two deliveries, so it takes no --warmup-items")
    if o.warmupSeconds.isSome || o.sampleSeconds.isSome then
      throw (IO.userError "pinned bench: --trace-ack reports no phase, so it takes no second cap")
    traceAckRun ownerWork o.items
  else
    if o.items == 0 then
      throw (IO.userError "pinned bench: --items must be positive")
    let warmupCaps ← positiveSeconds "--warmup-seconds" o.warmupSeconds
    let budgetCaps ← positiveSeconds "--sample-seconds" o.sampleSeconds
    if warmupCaps.isSome && o.warmupItems == 0 then
      throw (IO.userError
        "pinned bench: --warmup-seconds caps a warm-up, but --warmup-items is 0; give a warm-up count or drop the cap")
    let caps : Caps := { warmupNs := warmupCaps, budgetNs := budgetCaps }
    ownerWorkSample ownerWork o.warmupItems o.items caps
    return 0

/-- **The cap-inspection mode.** With no measurement, convert both cap flags through the same parser and
converter the benchmark uses and print the exact nanosecond values. A missing or zero cap, or any benchmark
mode, is refused rather than silently ignored. -/
private def showCaps (o : Options) : IO UInt32 := do
  if o.componentTake.isSome then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --component-take")
  if o.ownerWork.isSome then
    throw (IO.userError "pinned bench: --show-caps inspects the caps only; it does not take --owner-work")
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

/-- **The mode's entry point.** Exactly one mode: a cap inspection, a component route, or an owner-work run.
More than one, or none, is refused rather than guessed. -/
def run (args : List String) : IO UInt32 := do
  let o ← parseArgs ({} : Options) args
  if o.showCaps then
    showCaps o
  else
    match o.componentTake, o.ownerWork with
    | some mode, none => runComponent o mode
    | none, some ownerWork => runOwnerWork o ownerWork
    | some _, some _ =>
        throw (IO.userError
          "pinned bench: --component-take and --owner-work are separate modes; give exactly one")
    | none, none =>
        throw (IO.userError
          "pinned bench: expected --component-take owner-take|foreign-take --iterations N or --owner-work W --items N")

end LeanIn.Exe.PinnedLaneBench

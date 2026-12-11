module

public import Std
public import LeanIn.Sched.Executor

public section

/-!
# The pinned lane's enqueue and take costs

`nix develop -c lake exe controls --pinned-lane-bench [--warmup-seconds N] [--sample-seconds N]
[--wake-order w1-first|w4-first]` measures, in one invocation, the loads the pinned lane's cost decision
rests on. Every load is warmed up for `--warmup-seconds` (default 1) and then measured for
`--sample-seconds` (default 3):

* **owner** — the owner-only ping-pong: `pushPinnedOwnerRaw` then `takePinned` on one lane, one item at a
  time, from the owning thread. Two lane transactions per item and no shared-cell transaction at all.
* **foreign-1 / foreign-4** — one or four dedicated producer threads push deliveries with `pushPinnedRaw`,
  and the owner drains each one as it arrives with `takeFor`. Every push enters the shared cell to set the
  readiness bit; none broadcasts, because nothing is parked. The lane payload is only the ID, which packs the
  producer's index and its own sequence, so IDs are unique without a shared counter and the payload stays one
  word. Each producer reads `t0` immediately before its push and appends `(itemId, t0)` to its private log;
  the owner reads `t1` as its first action after a take returns and appends `(itemId, t1)` to its own log. No
  acknowledgment or outstanding-slot wait exists; the producers are quiesced structurally at the phase end,
  and only then are the two logs joined by ID. A missing, duplicate or unpaired ID, or a push/take count
  mismatch, is a harness defect: the driver prints one `pinnedbenchpairingerror` record naming the load, the
  defect and the ID or count, and exits 2 rather than report a measurement.
* **wake-1 / wake-4** — a dedicated target carrier plus zero or three dedicated decoys, each parked on its
  own empty lane. The owner pushes one item to the target's lane with `pushPinnedRaw`, which broadcasts to
  every parked waiter; the target wakes and takes the item with `takeFor`, and a decoy the broadcast released
  finds its own predicate still false and re-waits inside the same `Executor.park` call. The pushed item
  carries the ID the owner pushed and the stamp it read immediately before the push; the target stamps its
  own clock immediately after `takeFor` returns, and the owner pairs that delivery only when the returned ID
  is the one it pushed. `--wake-order` chooses whether `wake-1` or `wake-4` is measured first in this
  invocation, so the runner can alternate the order across rounds.

Before every wake push the driver gates on the carriers' current park state: each named actor must be inside
its own `Executor.park` call — the target on lane 1 and, for four, three decoys on distinct empty lanes — and
then the composition's public `Executor.snapshot` must report exactly 1 or 4 carriers parked, nothing held,
and not stopping. A broadcast that leaves a carrier's own predicate false re-waits it inside the call it
already recorded, so a decoy keeps the park it began and its readiness token stays at the value that call
published; the actor's at-park flag therefore carries the claim, and only the target must show a new token,
because its previous call ended with the take that completed the previous delivery. The flags and tokens are
per actor because the aggregate count cannot say which lane is parked; the public count is what corroborates
that all of them are recorded as parked. The caller never parks, no other waiter or work exists on that
executor, and nothing stops it before the loop ends, so the push lands while every counted carrier is still
parked and a recorded park is what the wake reaches. A gate that does not converge is a setup failure: the
driver prints one `pinnedbenchgateerror` record naming the arm, the actors not at their park and the tokens
it last read, and exits 2, so a run is refused as a setup error rather than reported as a measurement.

An item's timed span runs from the push to the **target owner's take**: the target records its monotonic
clock immediately after `takeFor` returns, before it does anything else, and the owner reads that stamp and
the ID it belongs to, so the bench's completion handshake is outside the span. The foreign point's `F` is
measured per delivery the same way: a producer reads its monotonic clock immediately before its own
`pushPinnedRaw` and keeps that stamp in its private log, the owner reads its clock as the first action after
the `takeFor` that returns the item, and the two logs are joined by item ID only after the producers have
been quiesced and the lane drained. `F` is the summed joined span divided by the joined deliveries; the
phase gate, the join and every count check stay outside every span. The owner point is measured from the
calling thread.

Each load first prints `pinnedbenchstart|load=…`, flushed before its warm-up begins, and then one
`pinnedbench|load=…|…` record with `items`, `ops` and `nsPerDelivery`, plus its coverage: `attempted` (the
deliveries the load pushed), `matched` (the takes that returned the pushed ID and so contributed a span),
`unmatched` (the takes that did not pair and were excluded; the foreign arm reports a defect and exits 2
instead), `emptyPolls`, and `coverage` naming the `matched`-of-`attempted` basis. A load whose deliveries
carry item IDs also records a bounded witness of exact `(itemId, t0, t1)` triples — at most eight per load,
`witnessCap=8|witnessCount=…|witness=id,t0,t1;…` — so the record names the IDs and stamps it paired and not
only how many; the owner load pairs each take's value and names that check instead. `nsPerDelivery` is
divided by `matched`, never by `attempted`. The owner and
wake records carry `elapsedNs` (the owner phase's wall span, the wake load's summed paired push-to-take
spans) and `nsPerOp` from that span. The foreign records carry `spansNs` — the summed joined per-delivery
push-start to take-return spans — plus `timedSpan` and `payload`, and no per-op figure, because their
measured span already covers both the push and the take of one delivery. Each wake record also carries its
`actors` labels and the per-actor `actorTokens` the gate observed. The invocation ends with one
`pinnedbenchsummary` record carrying `F`, `F4`, `W1`, `W4`,
`deltaNs = W4 - W1` and `D = (W4 - W1) / 3`. `F`, `W1`, `W4` are nanoseconds per completed delivery, and
`D` is nanoseconds per additional parked carrier per delivery. `F` is the foreign-1 point: a per-delivery
push-to-take span, with zero parked carriers, so it enters the lane and the shared cell but never
broadcasts. `tests/pinned-lane-bench.sh` pairs two built binaries over nine rounds, alternating the
base/candidate and `--wake-order` choices, and reports the median and IQR. A watchdog timeout is a setup
failure, not a measurement, and the runner names the arm whose start banner it read last, so a load that
never printed a completion record is still attributed.

**The fan-out materiality rule is predeclared, and the runner reports it as advice.** The rule holds when
every round delta is positive and the median delta is at least the median no-waiter foreign push/drain cost
plus the interquartile range of the deltas — `all D_j > 0` and `median(D) >= median(F) + IQR(D)` — where
`D_j = (W4_j - W1_j) / 3` and `F` is the no-waiter foreign per-delivery push-and-drain nanoseconds. With the
frozen nine-pair protocol that is all nine deltas. The runner reports only the advisory
`fanout=would-motivate|would-not-motivate` diagnostic, never a go/no-go decision; a noisy separation is
reported as it measures. The diagnostic is taken on a self-pair of one binary passed as both base and
candidate plus `--stage2-diagnostic --baseline-run <log> --rejected-run <log>`, so every `F`, `W1`, `W4` and
`D` in the rule comes from that self-paired artifact. The baseline log is accepted only when it carries the
four-field record a completed run prints — `gitHead`, `harnessSha256`, `binarySha256` and
`hostLoadAverage` — and that record must come from a self-paired run, must not name the rejected attempt's
binary, and must carry the harness content digest the current harness still produces. `harnessSha256` is one
SHA-256 over the harness sources in a fixed order, so an uncommitted edit between the baseline and the
diagnostic refuses it, which a commit id could not reveal. A baseline self-pair, a non-self-pair, a missing or
invalid field, a changed harness, or a candidate digest equal to either the baseline or the rejected
artifact never yields a diagnostic; the runner refuses those as setup errors. The clock is used only to size
a phase and to report elapsed time; no synchronization decision is taken on it.
-/

namespace LeanIn.Exe.PinnedLaneBench

/-- The two phase lengths, in nanoseconds. -/
structure Point where
  warmupNs : Nat
  budgetNs : Nat

/-- One timed delivery on the parked-wake arm: the ID that pairs the push with the take that returns it, and
the posting thread's monotonic clock read immediately before that push. The foreign arm's lane payload is the
packed ID alone, with its push stamp kept in that producer's private log. -/
structure Delivery where
  itemId : Nat
  t0     : Nat
deriving Inhabited

/-- The number of exact-ID witnesses a load records: the first few paired deliveries as `(itemId, t0, t1)`.
A bound, so a record's witness is evidence of the pairing without growing with the sample. -/
private def witnessCap : Nat := 8

/-- What one measured phase paired: the summed spans of the deliveries whose take returned the pushed ID,
how many deliveries it attempted, how many of those it could pair and so contribute to the average, how many
it could not pair, how many polls found the lane empty, and the bounded witness of the exact IDs it paired.
Only `spans` feeds a per-delivery figure, and only over `matched`; an unmatched delivery is counted here
rather than averaged in. -/
structure Tally where
  spans     : Nat := 0
  attempted : Nat := 0
  matched   : Nat := 0
  unmatched : Nat := 0
  empty     : Nat := 0
  /-- Up to `witnessCap` paired deliveries, each `(itemId, t0, t1)`, in the order the join pairs them. -/
  witness   : List (Nat × Nat × Nat) := []
deriving Inhabited

/-- Count one delivery whose take returned the pushed ID: its span enters the average and its exact ID, push
stamp and take stamp enter the witness while it has room. -/
private def Tally.paired (t : Tally) (id t0 t1 : Nat) : Tally :=
  { t with spans := t.spans + (t1 - t0),
           attempted := t.attempted + 1,
           matched := t.matched + 1,
           witness := (if t.witness.length < witnessCap then t.witness ++ [(id, t0, t1)] else t.witness) }

/-- Count one delivery whose take returned an ID that did not pair with its push: its span is excluded from
the average and the delivery is counted in the coverage instead. -/
private def Tally.unpaired (t : Tally) : Tally :=
  { t with attempted := t.attempted + 1, unmatched := t.unmatched + 1 }

/-- The coverage every load record carries, so a partial pairing cannot be read as a full sample: the
deliveries attempted, the takes that returned the pushed ID, the takes that did not and were excluded, and
the empty polls between them. `matched` is the divisor of `nsPerDelivery`, never `attempted`. -/
private def renderTally (t : Tally) : String :=
  s!"|attempted={t.attempted}|matched={t.matched}|unmatched={t.unmatched}"
    ++ s!"|emptyPolls={t.empty}|coverage=matchedOfAttempted:{t.matched}/{t.attempted}"

/-- The bounded exact-ID witness a load whose deliveries carry IDs records beside its coverage: up to
`witnessCap` paired deliveries as `itemId,t0,t1`, so the record names exact IDs and their push/take stamps
rather than only how many takes paired. A load that paired nothing refuses to record, so a printed witness is
never empty. -/
private def renderWitness (t : Tally) : String :=
  let entries := t.witness.map fun e => s!"{e.1},{e.2.1},{e.2.2}"
  let joined := String.intercalate ";" entries
  s!"|witnessCap={witnessCap}|witnessCount={t.witness.length}|witness={joined}"

/-- Elapsed time per timed operation, with a zero-operand guard no sample should need. -/
private def nsPerOp (elapsed ops : Nat) : Nat :=
  if ops == 0 then 0 else elapsed / ops

/-- Elapsed time per enqueue-and-take delivery. -/
private def perDelivery (elapsed items : Nat) : Nat :=
  if items == 0 then 0 else elapsed / items

/-- Announce a load arm as it begins, flushed before its first warm-up iteration. The runner captures this
stream through a pipe and reads the banner to attribute a watchdog timeout, so the line must be visible
before the arm can run long: a banner left in a stream buffer would leave the timed-out arm unobserved. -/
private def announceArm (load : String) : IO Unit := do
  IO.println s!"pinnedbenchstart|load={load}"
  (← IO.getStdout).flush

/-- **The owner-only point.** One item at a time: the owning thread pushes it with the owner-only verb and
takes it back from the same lane. `elapsedNs` is the wall span of the measured phase. -/
private def ownerSample (p : Point) : IO Unit := do
  let e ← Sched.Executor.new Nat 256 1
  let mut phaseStart ← IO.monoNanosNow
  let mut warm : Bool := 0 < p.warmupNs
  let mut items : Nat := 0
  let mut ops : Nat := 0
  let mut go := true
  while go do
    -- One chunk; written out rather than called through a closure, because this body is the measurement.
    -- A counted `while` rather than `List.range`: the range list would be allocated inside the timed loop.
    let mut k : Nat := 0
    while k < 1024 do
      e.pushPinnedOwnerRaw 0 k
      match ← e.takePinned 0 with
      | some got =>
          unless got == k do
            throw (IO.userError s!"pinned bench: owner ping-pong took {got}, expected {k}")
      | none =>
          throw (IO.userError "pinned bench: owner ping-pong found the lane empty after its own push")
      k := k + 1
    items := items + 1024
    ops := ops + 2048
    let now ← IO.monoNanosNow
    if warm then
      if p.warmupNs ≤ now - phaseStart then
        warm := false
        phaseStart := now
        items := 0
        ops := 0
    else if p.budgetNs ≤ now - phaseStart then
      go := false
  let elapsed := (← IO.monoNanosNow) - phaseStart
  -- The owner's deliveries pair by construction: every take's value is checked against the push it serves,
  -- so the coverage is the delivery count itself.
  IO.println (s!"pinnedbench|load=owner|items={items}|ops={ops}|elapsedNs={elapsed}"
    ++ s!"|nsPerOp={nsPerOp elapsed ops}|nsPerDelivery={perDelivery elapsed items}|broadcasts=0"
    ++ s!"|pairing=valueCheckedAtTake"
    ++ renderTally { attempted := items, matched := items })

/-- One foreign producer's private push log: `(itemId, t0)` for each delivery it pushed, in push order. Only
this producer writes it, and the owner reads it only after this producer's task has completed, so no lock
guards it. -/
abbrev PushLog := IO.Ref (Array (UInt64 × Nat))

/-- Refuse a foreign phase as a setup error: one `pinnedbenchpairingerror` record naming the load, the defect
and the offending ID or count, flushed before exit 2. A harness defect never becomes a measurement row, and
this record is what the runner reports as a setup error. -/
private def foreignDefect {α : Type} (load kind fields : String) : IO α := do
  IO.println (s!"pinnedbenchpairingerror|load={load}|kind={kind}|{fields}")
  (← IO.getStdout).flush
  IO.Process.exit 2

/-- One foreign producer: wait for the owner to open the phase, then push deliveries until the owner closes
it. The lane payload is a single `UInt64`, which packs this producer's index and its 0-based sequence —
`sequence * producerCount + producerIndex + 1` — so it is unique without any shared counter. The producer
reads `t0` immediately before the push and appends `(itemId, t0)` to its own log after it. Nothing waits for
an acknowledgment, so no coordination stands between `t0` and the push. -/
private def foreignProducer (e : Sched.Executor UInt64 256) (running : Std.Mutex Bool)
    (cv : Std.Condvar) (p producers : Nat) (log : PushLog) : IO Unit := do
  running.atomicallyOnce cv (pred := do return (← get)) (k := do return ())
  -- The log is built as a local, uniquely owned array and published once when this producer leaves: appending
  -- through the ref on every delivery would copy the whole log each time, and the owner reads it only after
  -- this task has completed.
  let mut pushes : Array (UInt64 × Nat) := #[]
  let mut seq : Nat := 0
  let mut go := true
  while go do
    let live ← running.atomically do return (← get)
    if live then
      let id := UInt64.ofNat (seq * producers) + UInt64.ofNat p + 1
      let t0 ← IO.monoNanosNow
      e.pushPinnedRaw 0 id
      pushes := pushes.push (id, t0)
      seq := seq + 1
    else
      go := false
  log.set pushes

/-- Join the producers' push logs with the owner's take log by item ID, after quiescence has fixed both. An ID
the owner took twice, an ID a producer pushed that the owner never took, an ID the owner took that no
producer pushed, and a push log whose ID does not decode to its position are harness defects: each names the
ID and exits 2. Returns the phase's tally with the joined spans and the bounded witness of exact
`(itemId, t0, t1)` triples. -/
private def foreignJoin (load : String) (producers : Nat) (pushes : List (Array (UInt64 × Nat)))
    (takes : Array (UInt64 × Nat)) (tally : Tally) : IO Tally := do
  -- The join is indexed by ID: IDs are dense from 1, so one cell per delivery says whether, and when, that ID
  -- was taken. A cell already set when another take names it is a duplicate take.
  let mut maxId : UInt64 := 0
  for e in takes do
    if maxId < e.1 then maxId := e.1
  let mut takenAt := Array.replicate (maxId.toNat + 1) 0
  for e in takes do
    if takenAt.getD (e.1.toNat) 0 != 0 then
      foreignDefect load "duplicateTake" s!"itemId={e.1}"
    takenAt := takenAt.set! (e.1.toNat) (e.2 + 1)
  let mut tally := tally
  let mut p := 0
  for log in pushes do
    let mut seq := 0
    for e in log do
      let expected := UInt64.ofNat (seq * producers) + UInt64.ofNat p + 1
      if e.1 != expected then
        foreignDefect load "unexpectedId" s!"itemId={e.1}|expected={expected}|producer={p}"
      let cell := takenAt.getD (e.1.toNat) 0
      if cell == 0 then
        foreignDefect load "missingTake" s!"itemId={e.1}"
      takenAt := takenAt.set! (e.1.toNat) 0
      let t1 := cell - 1
      if t1 < e.2 then
        throw (IO.userError
          s!"pinned bench: foreign delivery {e.1} went backwards: pushed at {e.2}, taken at {t1}")
      tally := tally.paired (e.1.toNat) e.2 t1
      seq := seq + 1
    p := p + 1
  -- Any take still marked names an ID no producer pushed.
  let mut i := 1
  while i < takenAt.size do
    if takenAt.getD i 0 != 0 then
      foreignDefect load "orphanTake" s!"itemId={i}"
    i := i + 1
  return tally

/-- Measure one foreign phase for `budget`: the drain loop opens the phase on its first pass, takes with
`takeFor` and logs `(itemId, t1)` immediately after each take until the budget is spent, then closes it.
Quiescence is structural, never timed: every producer task handle is awaited, the lane is drained to empty,
and the take log must hold exactly the pushes the producers logged with nothing left in the executor before
the logs are joined. A count mismatch or an item left outstanding refuses the phase as a setup error.
Returns the phase's tally. -/
private def foreignMeasure (e : Sched.Executor UInt64 256) (load : String) (producers : Nat)
    (budget : Nat) : IO Tally := do
  let running ← Std.Mutex.new false
  let cv ← Std.Condvar.new
  let spawned ← (List.range producers).mapM fun p => do
    let log ← IO.mkRef (#[] : Array (UInt64 × Nat))
    let task ← IO.asTask (foreignProducer e running cv p producers log) _root_.Task.Priority.dedicated
    return (log, task)
  -- The owner's take log is a local, uniquely owned array: appends are amortized constant time, and no other
  -- thread reads it.
  let mut takes : Array (UInt64 × Nat) := #[]
  let mut tally : Tally := {}
  let mut joinedProducers := false
  try
    let start ← IO.monoNanosNow
    let mut opened := false
    let mut go := true
    while go do
      unless opened do
        -- The phase opens from inside the loop, so production begins with the drain already running.
        running.atomically do
          set true
          cv.notifyAll
        opened := true
      match ← e.takeFor 0 with
      | none => tally := { tally with empty := tally.empty + 1 }
      | some id =>
          -- The clock is read as the first action after the take returns, and the log write follows it.
          let t1 ← IO.monoNanosNow
          takes := takes.push (id, t1)
      go := (← IO.monoNanosNow) - start < budget
    running.atomically do
      set false
      cv.notifyAll
    -- Structural quiescence: await every handle first, so no push can land after the drain below.
    for s in spawned do
      match ← IO.wait s.2 with
      | .ok _ => pure ()
      | .error ex => throw ex
    joinedProducers := true
    -- Every producer has completed, so one empty lane is final.
    let mut draining := true
    while draining do
      match ← e.takeFor 0 with
      | some id =>
          let t1 ← IO.monoNanosNow
          takes := takes.push (id, t1)
      | none => draining := false
    let pushes ← spawned.mapM fun s => s.1.get
    let mut pushed : Nat := 0
    for l in pushes do
      pushed := pushed + l.size
    unless takes.size == pushed do
      foreignDefect load "countMismatch" s!"taken={takes.size}|pushed={pushed}"
    let st ← e.snapshot
    unless st.held == 0 do
      foreignDefect load "outstandingDelivery" s!"held={st.held}"
    let joinedTally ← foreignJoin load producers pushes takes tally
    tally := joinedTally
  catch ex =>
    running.atomically do
      set false
      cv.notifyAll
    unless joinedProducers do
      for s in spawned do
        match ← IO.wait s.2 with
        | .ok _ => pure ()
        | .error _ => pure ()
    throw ex
  return tally

/-- **The foreign point.** `producers` dedicated threads push deliveries with `pushPinnedRaw`, each carrying
its packed ID as the whole lane payload; `t0` is read immediately before the push and kept in that producer's
private log, not in the payload. The owner polls the lane with `takeFor`, reads `t1` as its first action after
a take returns, and logs `(itemId, t1)`. The phase then quiesces structurally — every producer handle awaited,
the lane drained, the take count checked against the pushes, nothing left outstanding — and only then are the
logs joined by ID, so a delivery's span is one push and one take and no acknowledgment or gate lies inside
it. With no waiter parked on this executor, no push broadcasts. Returns the per-delivery nanoseconds over the
joined deliveries. -/
private def foreignSample (p : Point) (producers : Nat) : IO Nat := do
  let load := s!"foreign-{producers}"
  let e ← Sched.Executor.new UInt64 256 1
  if 0 < p.warmupNs then
    let _ ← foreignMeasure e load producers p.warmupNs
    pure ()
  else
    pure ()
  let tally ← foreignMeasure e load producers p.budgetNs
  unless 0 < tally.matched do
    throw (IO.userError s!"pinned bench: {load} joined no delivery")
  let st ← e.snapshot
  unless st.pinnedBroadcasts == 0 do
    throw (IO.userError
      s!"pinned bench: {load} broadcast {st.pinnedBroadcasts} times with no waiter parked, expected 0")
  IO.println (s!"pinnedbench|load={load}|producers={producers}"
    ++ s!"|items={tally.matched}|ops={2 * tally.matched}|spansNs={tally.spans}"
    ++ s!"|nsPerDelivery={perDelivery tally.spans tally.matched}|broadcasts=0"
    ++ s!"|timedSpan=takeForReturnMinusPrePushMonoNanos|payload=packedItemId"
    ++ renderWitness tally ++ renderTally tally)
  return perDelivery tally.spans tally.matched

/-- What the parked-wake load shares: each named carrier's readiness generation and current park state, and
the target's completed takes. A carrier bumps its own lane's generation and marks itself at its park
immediately before it enters `Executor.park`; the target also publishes the monotonic stamp it reads
immediately after its take and the ID that take returned. -/
structure WakeState where
  /-- Per-lane readiness generation, indexed by lane - 1. A carrier bumps its slot immediately before it
  parks, so a bump is a claim about that actor alone. -/
  ready : Array Nat := #[]
  /-- Per-lane park state, indexed by lane - 1: true from the moment the actor enters its own
  `Executor.park` call until that call returns. A call that a broadcast releases but whose predicate is still
  false re-waits inside the same call, so this stays true and the lane's generation stays unchanged. -/
  active : Array Bool := #[]
  /-- Target takes so far. -/
  count : Nat := 0
  /-- The ID the target's latest take returned. -/
  tookId : Nat := 0
  /-- The target's clock reading immediately after its latest take. -/
  tookAt : Nat := 0
deriving Inhabited

/-- One named actor's label: the target on lane 1, a decoy on every other lane. -/
private def actorLabel (lane : Nat) : String :=
  if lane == 1 then s!"target:lane{lane}" else s!"decoy:lane{lane}"

/-- The named actors of a wake load, in lane order: the target on lane 1 and one decoy per extra lane. -/
private def renderActors (expected : Nat) : String :=
  String.intercalate "," ((List.range expected).map fun k => actorLabel (k + 1))

/-- The readiness generation each named actor reported, in lane order. -/
private def renderTokens (expected : Nat) (tokens : Array Nat) : String :=
  String.intercalate "," ((List.range expected).map fun k =>
    s!"lane{k + 1}:{tokens.getD k 0}")

/-- Each named actor's current park state, in lane order: `@park` inside its `Executor.park` call, `@away`
after that call returned and before the next one began. -/
private def renderParkStates (expected : Nat) (active : Array Bool) : String :=
  String.intercalate "," ((List.range expected).map fun k =>
    s!"{actorLabel (k + 1)}@{if active.getD k false then "park" else "away"}")

/-- The named actors the gate's per-actor requirement rejects: not inside their own park call, or — for the
target alone — still on the generation of the previous park, whose call ended with the take that completed
the previous delivery. A decoy that a broadcast released but whose predicate was still false never left its
call, so its unchanged generation is not a failure. -/
private def renderMissingActors (expected : Nat) (ready : Array Nat) (active : Array Bool)
    (prev : Array Nat) : String :=
  String.intercalate "," ((List.range expected).filterMap fun k =>
    let lane := k + 1
    let atPark := active.getD k false
    let accepted : Bool :=
      if lane == 1 then
        atPark && decide (prev.getD k 0 < ready.getD k 0)
      else
        atPark && decide (ready.getD k 0 ≥ prev.getD k 0)
    if accepted then
      (none : Option String)
    else
      some (actorLabel lane))

/-- One carrier's shift for a parked wake: bump its own readiness generation and mark itself at its park,
enter `Executor.park` on its own lane, and when that call returns, clear the flag and take whatever the lane
holds with `takeFor`. Only the target (lane 1) ever receives an item; it reads its clock as the first thing
after that take returns and publishes the ID the take returned with that reading, so the owner can pair the
span with the push it made. A broadcast that finds a carrier's own predicate still false re-waits it inside
the call it already recorded, so a decoy's generation and flag stay as that call published them until the
call actually returns. A stop wakes the carrier with nothing to take, and the next loop test ends its
shift. -/
private def wakeCarrier (e : Sched.Executor Delivery 256) (state : Std.Mutex WakeState)
    (cv : Std.Condvar) (i : Nat) (target : Bool) : IO Unit := do
  let slot := i - 1
  let mut go := true
  while go do
    if ← e.isStopping then
      go := false
    else
      state.atomically do
        let s ← get
        set { s with
          ready := s.ready.set! slot (s.ready.getD slot 0 + 1)
          active := s.active.set! slot true }
      let _ ← e.park i
      state.atomically do
        let s ← get
        set { s with active := s.active.set! slot false }
      match ← e.takeFor i with
      | some d =>
          let took ← IO.monoNanosNow
          if target then
            state.atomically do
              let s ← get
              set { s with count := s.count + 1, tookId := d.itemId, tookAt := took }
              cv.notifyAll
          else
            pure ()
      | none => pure ()

/-- Spawn the target (lane 1) and `extras` decoys on lanes 2 .. 1 + extras, each on its own thread. -/
private def startWakeCarriers (e : Sched.Executor Delivery 256) (extras : Nat)
    (state : Std.Mutex WakeState) (cv : Std.Condvar) :
    IO (List (_root_.Task (Except IO.Error Unit))) :=
  (List.range (1 + extras)).mapM fun k =>
    let i := k + 1
    IO.asTask (wakeCarrier e state cv i (i == 1)) _root_.Task.Priority.dedicated

/-- Gate before a wake push. Each named actor must be inside its own `Executor.park` call — the target on
lane 1 and each decoy on its own lane — and the target must have entered a new call since the previous
push, because its previous one ended with the take that completed the previous delivery. A decoy that a
broadcast released but whose own predicate was still false never left its call, so its unchanged readiness
generation is still valid. Then the composition's public state must report exactly `expected` carriers
parked, no work held, and not stopping. The per-actor flags make the requirement about each named actor;
`parked` is recorded in the same shared cell a push's broadcast tests, and nothing else pushes or stops
during the measurement, so a pass here is the evidence that the push lands on a recorded park and every
named carrier is still at that park when it arrives. A gate that does not converge is a setup failure: the
driver prints one `pinnedbenchgateerror` record naming the arm, the actors not at their park, their
generations and the composition's last state, then exits 2 instead of reporting a measurement. Returns the
generations the gate observed. -/
private def awaitActors (e : Sched.Executor Delivery 256) (state : Std.Mutex WakeState)
    (expected : Nat) (prev : Array Nat) : IO (Array Nat) := do
  let mut rounds := 0
  let mut ok := false
  let mut tokens := prev
  while !ok && rounds < 200000 do
    let seen ← state.atomically do
      let s ← get
      return (s.ready, s.active)
    let gens := seen.1
    let active := seen.2
    let mut atPark := gens.size == expected && active.size == expected
    let mut k := 0
    while atPark && k < expected do
      if !active.getD k false then
        atPark := false
      k := k + 1
    let mut entered := false
    let mut j := 1
    if atPark then
      -- The target's previous park ended with the take that completed the previous delivery, so no earlier
      -- generation can be the park this push reaches. Every other actor may still be on the generation of
      -- the call it has not left.
      entered := decide (prev.getD 0 0 < gens.getD 0 0)
      while entered && j < expected do
        if gens.getD j 0 < prev.getD j 0 then
          entered := false
        j := j + 1
    if entered then
      let st ← e.snapshot
      if st.held == 0 && !st.stopping && st.parked == expected then
        tokens := gens
        ok := true
    rounds := rounds + 1
  unless ok do
    let st ← e.snapshot
    let seen ← state.atomically do
      let s ← get
      return (s.ready, s.active)
    let gens := seen.1
    let active := seen.2
    let record :=
      s!"pinnedbenchgateerror|load=wake-{expected}|expected={expected}|parked={st.parked}"
      ++ s!"|held={st.held}|stopping={st.stopping}|gateRounds={rounds}"
      ++ s!"|missingActors={renderMissingActors expected gens active prev}"
      ++ s!"|atPark={renderParkStates expected active}"
      ++ s!"|actorTokens={renderTokens expected gens}"
    IO.println record
    (← IO.getStdout).flush
    IO.Process.exit 2
  return tokens

/-- What one wake phase observed: its per-delivery tally, the broadcasts the pushes issued and the actor
generations the gate last saw. -/
structure WakeTally where
  tally      : Tally := {}
  broadcasts : Nat := 0
  tokens     : Array Nat := #[]
deriving Inhabited

/-- Measure `expected`-carrier wakes for `budget`: each push carries an ID derived from the target's
cumulative take count — so an ID never repeats within this load, warm-up included — and the clock read
immediately before the push. The target stamps its own clock and returns the ID its take returned, and the
span is counted only when that ID is the one pushed. The gate, the wait for the target's reading and the
broadcast check lie outside every span. Returns the phase's tally, broadcast count and last actor
generations. -/
private def wakeMeasure (e : Sched.Executor Delivery 256) (state : Std.Mutex WakeState)
    (cv : Std.Condvar) (expected budget : Nat) (seen : Array Nat) : IO WakeTally := do
  let before := (← e.snapshot).pinnedBroadcasts
  let start ← IO.monoNanosNow
  let mut tally : Tally := {}
  let mut tokens := seen
  let mut go := true
  while go do
    let gate ← awaitActors e state expected tokens
    tokens := gate
    let prior ← state.atomically do
      let s ← get
      return s.count
    -- The target's take count is cumulative across this load's phases, so an ID derived from it never repeats
    -- within one wake load; it is chosen before the clock reading that starts the span.
    let id := prior + 1
    let t0 ← IO.monoNanosNow
    e.pushPinnedRaw 1 { itemId := id, t0 := t0 }
    let took ← state.atomicallyOnce cv
      (pred := do
        let s ← get
        return prior < s.count)
      (k := do
        let s ← get
        return (s.tookId, s.tookAt))
    if took.1 == id then
      if took.2 < t0 then
        throw (IO.userError
          s!"pinned bench: wake stamp went backwards: pushed at {t0}, target took at {took.2}")
      tally := tally.paired id t0 took.2
    else
      tally := tally.unpaired
    go := (← IO.monoNanosNow) - start < budget
  let after := (← e.snapshot).pinnedBroadcasts
  let broadcasts := after - before
  unless broadcasts == tally.attempted do
    throw (IO.userError
      s!"pinned bench: {tally.attempted} pushes to a parked target produced {broadcasts} broadcasts, expected {tally.attempted}")
  return { tally := tally, broadcasts := broadcasts, tokens := tokens }

/-- **One parked-wake point.** `expected` carriers — the target and `expected - 1` decoys — are inside their
own `Executor.park` calls on distinct empty lanes before every push, and the public count reports them parked;
the owner pushes one item to the target's lane with `pushPinnedRaw`, which broadcasts to all parked waiters,
and the target takes it with `takeFor` and publishes the ID its take returned with the clock it read
immediately after. `elapsedNs` sums only the spans whose ID paired with the push; the record names every
actor, the token the gate observed for it, and the load's matched/unmatched coverage. Returns the
per-delivery nanoseconds over the paired deliveries. -/
private def wakeSample (p : Point) (expected : Nat) : IO Nat := do
  let extras := expected - 1
  -- worker 0 is unused; the target owns lane 1 and the decoys own lanes 2 .. expected
  let e ← Sched.Executor.new Delivery 256 (1 + expected)
  let state ← Std.Mutex.new
    ({ ready := Array.replicate expected 0, active := Array.replicate expected false } : WakeState)
  let cv ← Std.Condvar.new
  let tasks ← startWakeCarriers e extras state cv
  let mut failure : Option IO.Error := none
  let mut tally : Tally := {}
  let mut broadcasts : Nat := 0
  let mut tokens : Array Nat := Array.replicate expected 0
  try
    if 0 < p.warmupNs then
      let warmed ← wakeMeasure e state cv expected p.warmupNs tokens
      tokens := warmed.tokens
    else
      pure ()
    let measured ← wakeMeasure e state cv expected p.budgetNs tokens
    tally := measured.tally
    broadcasts := measured.broadcasts
    tokens := measured.tokens
    unless 0 < tally.matched do
      throw (IO.userError
        s!"pinned bench: the wake load paired no delivery in {tally.attempted} pushes")
    let st ← e.snapshot
    unless st.held == 0 do
      throw (IO.userError s!"pinned bench: the wake drain left {st.held} items unclaimed")
  catch ex => failure := some ex
  e.stop
  let mut joinFailure : Option IO.Error := none
  for t in tasks do
    match ← IO.wait t with
    | .ok _ => pure ()
    | .error ex => joinFailure := some ex
  match failure with
  | some ex => throw ex
  | none =>
    match joinFailure with
    | some ex => throw ex
    | none =>
        IO.println (s!"pinnedbench|load=wake-{expected}|parked={expected}|extras={extras}|target=1"
          ++ s!"|parkedPerPush={expected}|items={tally.matched}|ops={2 * tally.matched}"
          ++ s!"|elapsedNs={tally.spans}"
          ++ s!"|nsPerOp={nsPerOp tally.spans (2 * tally.matched)}"
          ++ s!"|nsPerDelivery={perDelivery tally.spans tally.matched}"
          ++ s!"|broadcasts={broadcasts}|parkChecks={tally.attempted}"
          ++ s!"|actors={renderActors expected}|actorTokens={renderTokens expected tokens}"
          ++ s!"|gate=perActorActiveAtPark+snapshotParked"
          ++ s!"|timedSpan=takeForReturnMinusPrePushMonoNanos|payload=itemId+prePushMonoNanos"
          ++ renderWitness tally ++ renderTally tally)
        return perDelivery tally.spans tally.matched

/-- A whole number of seconds, or a loud failure naming the flag and what was given. -/
private def secondsOf (flag value : String) : IO Nat := do
  match String.toNat? value with
  | some n => return n
  | none   => throw (IO.userError s!"pinned bench: {flag} needs a whole number of seconds, got {value}")

/-- The frozen flag surface, in any order: `--warmup-seconds N`, `--sample-seconds N`, and
`--wake-order w1-first|w4-first`. An unknown or incomplete token is an error rather than a silent
default, because a mistyped measurement flag would be read later as data. -/
private partial def parseFlags (warmup sample : Nat) (order : String) :
    List String → IO (Nat × Nat × String)
  | [] => do return (warmup, sample, order)
  | "--warmup-seconds" :: v :: rest => do
      parseFlags (← secondsOf "--warmup-seconds" v) sample order rest
  | "--sample-seconds" :: v :: rest => do
      parseFlags warmup (← secondsOf "--sample-seconds" v) order rest
  | "--wake-order" :: v :: rest => do
      parseFlags warmup sample v rest
  | a :: _ => do
      throw (IO.userError
        s!"pinned bench: unknown or incomplete argument {a}; expected --warmup-seconds N --sample-seconds N --wake-order w1-first|w4-first")

/-- The two parked-wake levels in the order this invocation measures them: `--wake-order` picks whether
`wake-1` or `wake-4` runs first, so a runner can alternate the order across rounds. Returns `(W1, W4)`. -/
private def wakePair (p : Point) (order : String) : IO (Nat × Nat) := do
  if order == "w1-first" then do
    announceArm "wake-1"
    let w1 ← wakeSample p 1
    announceArm "wake-4"
    let w4 ← wakeSample p 4
    return (w1, w4)
  else do
    announceArm "wake-4"
    let w4 ← wakeSample p 4
    announceArm "wake-1"
    let w1 ← wakeSample p 1
    return (w1, w4)

/-- **The mode's entry point.** One invocation measures owner, foreign at one and four producers, and the
two parked-wake levels in the requested order, each with its own warm-up and sample phase, and ends with a
summary carrying `F`, `F4`, `W1`, `W4` and `D = (W4 - W1) / 3`. -/
def run (args : List String) : IO UInt32 := do
  let flags ← parseFlags 1 3 "w1-first" args
  let warmupSeconds := flags.1
  let sampleSeconds := flags.2.1
  let wakeOrder := flags.2.2
  unless 0 < sampleSeconds do
    throw (IO.userError s!"pinned bench: --sample-seconds must be positive, got {sampleSeconds}")
  unless wakeOrder == "w1-first" || wakeOrder == "w4-first" do
    throw (IO.userError
      s!"pinned bench: --wake-order must be w1-first or w4-first, got {wakeOrder}")
  let p : Point :=
    { warmupNs := warmupSeconds * 1000000000
      budgetNs := sampleSeconds * 1000000000 }
  IO.println (s!"pinnedbench|mode=pinned-lane|warmupSeconds={warmupSeconds}"
    ++ s!"|sampleSeconds={sampleSeconds}|wakeOrder={wakeOrder}")
  announceArm "owner"
  ownerSample p
  announceArm "foreign-1"
  let f1 ← foreignSample p 1
  announceArm "foreign-4"
  let f4 ← foreignSample p 4
  let wakes ← wakePair p wakeOrder
  let w1 := wakes.1
  let w4 := wakes.2
  let delta := (w4 : Int) - (w1 : Int)
  let d := delta / 3
  IO.println (s!"pinnedbenchsummary|wakeOrder={wakeOrder}|F={f1}|F4={f4}"
    ++ s!"|W1={w1}|W4={w4}|deltaNs={delta}|D={d}")
  return 0

end LeanIn.Exe.PinnedLaneBench

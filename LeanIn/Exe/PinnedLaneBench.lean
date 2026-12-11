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
* **foreign-1 / foreign-4** — one or four dedicated producer threads deliver batches with `pushPinnedRaw`
  and the owner drains each round with `takePinned`. Every push enters the shared cell to set the readiness
  bit; none broadcasts, because nothing is parked. Each item carries the producer's monotonic stamp read
  immediately before its own push, and the owner reads its clock immediately after the take that returns
  that item, so the timed span is per delivery: the round handshake is once per round and outside it.
* **wake-1 / wake-4** — a dedicated target carrier plus zero or three dedicated decoys, each parked on its
  own empty lane. The owner pushes one item to the target's lane with `pushPinnedRaw`, which broadcasts to
  every parked waiter; the target wakes, takes the item, and the decoys re-park. `--wake-order` chooses
  whether `wake-1` or `wake-4` is measured first in this invocation, so the runner can alternate the order
  across rounds.

Before every wake push the driver gates twice: every named actor must have bumped its own readiness token
immediately before parking on its own lane — the target on lane 1 and, for four, three decoys on distinct
empty lanes — and then the composition's public `Executor.snapshot` must report exactly 1 or 4 carriers
parked, nothing held, and not stopping. The tokens are per actor because the aggregate count cannot say
which lane is parked; the public count is what corroborates that all of them are recorded as parked. The
caller never parks, no other waiter or work exists on that executor, and nothing stops it before the loop
ends, so the push lands while every counted carrier is still parked and a recorded park is what the wake
reaches.

An item's timed span runs from the push to the **target owner's lane take**: the target records its
monotonic clock immediately after `takePinned` returns, and the owner reads that stamp, so the bench's
completion handshake is outside the span. The foreign point's `F` is measured per delivery the same way: a
producer reads its monotonic clock immediately before its own `pushPinnedRaw` and pushes that stamp as the
item's payload, and the owner reads its clock immediately after the `takePinned` that returns the item, so
`F` is the summed per-delivery span divided by the deliveries and the round's open, wait and drain
bookkeeping stays outside every span. The owner point is measured from the calling thread.

Each load first prints `pinnedbenchstart|load=…`, flushed before its warm-up begins, and then one
`pinnedbench|load=…|…` record with `items`, `ops` and `nsPerDelivery`; the owner and
wake records carry `elapsedNs` (the owner phase's wall span, the wake load's summed push-to-take spans) and
`nsPerOp` from that span. The foreign records carry `spansNs` — the summed per-delivery push-start to
drain-take spans — plus `timedSpan` and `stampPayload`, and no per-op figure, because their measured span
already covers both the push and the take of one delivery. Each wake record also carries its `actors` labels
and the per-actor `actorTokens` the gate observed. The invocation ends with one `pinnedbenchsummary` record
carrying `F`, `F4`, `W1`, `W4`,
`deltaNs = W4 - W1` and `D = (W4 - W1) / 3`. `F`, `W1`, `W4` are nanoseconds per completed delivery, and
`D` is nanoseconds per additional parked carrier per delivery. `F` is the foreign-1 point: a per-delivery
push-to-drain-take span, with zero parked carriers, so it enters the lane and the shared cell but never
broadcasts. `tests/pinned-lane-bench.sh` pairs two built binaries over nine rounds, alternating the
base/candidate and `--wake-order` choices, and reports the median and IQR. A watchdog timeout is a setup
failure, not a measurement, and the runner names the arm whose start banner it read last, so a load that
never printed a completion record is still attributed.

**The Stage-2 threshold is predeclared.** Stage 2 is pursued only if every round delta is positive and the
median delta is at least the median no-waiter foreign push/drain cost plus the interquartile range of the
deltas — `all D_j > 0` and `median(D) >= median(F) + IQR(D)` — where `D_j = (W4_j - W1_j) / 3` and `F` is
the no-waiter foreign per-delivery push-and-drain nanoseconds. With the frozen nine-pair protocol that is
all nine deltas. Otherwise, including when the delta is too noisy to separate, stop after Stage 1. When
Stage 2 is evaluated, the runner is given the post-Stage-1 binary as both base and candidate plus the
explicit `--stage2-decision --baseline-digest <recorded baseline SHA-256>`, so every `F`, `W1`, `W4` and `D`
in the threshold comes from that self-paired artifact, whose verified SHA-256 must differ from the recorded
baseline. A baseline self-pair, a non-self-pair, a missing or invalid digest, or a missing flag never
yields a decision; the runner refuses those as setup errors. The clock is used only to size a phase and to
report elapsed time; no synchronization decision is taken on it.
-/

namespace LeanIn.Exe.PinnedLaneBench

/-- The two phase lengths and the foreign batch size. -/
structure Point where
  warmupNs : Nat
  budgetNs : Nat
  batch    : Nat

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
  IO.println (s!"pinnedbench|load=owner|items={items}|ops={ops}|elapsedNs={elapsed}"
    ++ s!"|nsPerOp={nsPerOp elapsed ops}|nsPerDelivery={perDelivery elapsed items}|broadcasts=0")

/-- The foreign point's round protocol: the owner opens round `opened`, every producer delivers one batch
and increments `pushed`, the owner waits until `opened` rounds have `opened * producers` deliveries, drains
`batch * producers` items, and records the round as `drained`. The counters are cumulative, so a producer
waking for the next round can never have its count reset underneath it. -/
structure ForeignState where
  /-- Rounds the owner has opened. -/
  opened  : Nat := 0
  /-- Producer completions, cumulatively. -/
  pushed  : Nat := 0
  /-- The highest round the owner has drained. -/
  drained : Nat := 0
  /-- Set at the end of the sample so every side leaves. -/
  stop    : Bool := false
deriving Inhabited

/-- One foreign producer: wait for the owner's next round, push one batch with the foreign verb, report the
delivery, and wait for the owner to drain that round before starting the next one. Each item's payload is
that delivery's start stamp, read immediately before its own push, so the owner's take pairs its end with
this push rather than with a round boundary. -/
private def foreignProducer (e : Sched.Executor Nat 256) (state : Std.Mutex ForeignState)
    (cv : Std.Condvar) (batch : Nat) : IO Unit := do
  let mut mine : Nat := 0
  let mut go := true
  while go do
    let round? ← state.atomicallyOnce cv
      (pred := do
        let s ← get
        return s.stop || mine < s.opened)
      (k := do
        let s ← get
        if s.stop then
          return (none : Option Nat)
        else
          return (some s.opened))
    match round? with
    | none => go := false
    | some round =>
        let mut i := 0
        while i < batch do
          let pushedAt ← IO.monoNanosNow
          e.pushPinnedRaw 0 pushedAt
          i := i + 1
        state.atomically do
          let s ← get
          set { s with pushed := s.pushed + 1 }
          cv.notifyAll
        state.atomicallyOnce cv
          (pred := do
            let s ← get
            return s.stop || round ≤ s.drained)
          (k := do return ())
        mine := round

/-- One foreign round: open it, wait for every producer's delivery, drain the batch, and release the
producers for the next round. Returns the summed per-delivery spans: each item's start is the stamp it
carried and its end is the clock read immediately after the take that returned it. The open and wait are
outside every span. -/
private def foreignRound (e : Sched.Executor Nat 256) (state : Std.Mutex ForeignState)
    (cv : Std.Condvar) (producers batch : Nat) : IO Nat := do
  let opened ← state.atomically do
    let s ← get
    set { s with opened := s.opened + 1 }
    cv.notifyAll
    return s.opened + 1
  state.atomicallyOnce cv
    (pred := do
      let s ← get
      return s.stop || opened * producers ≤ s.pushed)
    (k := do return ())
  let mut spans : Nat := 0
  let mut n : Nat := 0
  while n < batch * producers do
    match ← e.takePinned 0 with
    | some pushedAt =>
        let took ← IO.monoNanosNow
        if took < pushedAt then
          throw (IO.userError
            s!"pinned bench: foreign delivery stamp went backwards: pushed at {pushedAt}, taken at {took}")
        spans := spans + (took - pushedAt)
        n := n + 1
    | none =>
        throw (IO.userError
          s!"pinned bench: foreign round {opened} drained short: the lane was empty after {producers} producers reported their batch")
  state.atomically do
    let s ← get
    set { s with drained := opened }
    cv.notifyAll
  return spans

/-- Measure the foreign path for `budget`: the summed per-delivery spans, the deliveries, and the rounds.
The `start` reading sizes the phase only; no round-boundary time enters the returned span. -/
private def foreignMeasure (e : Sched.Executor Nat 256) (state : Std.Mutex ForeignState)
    (cv : Std.Condvar) (producers batch budget : Nat) : IO (Nat × Nat × Nat) := do
  let start ← IO.monoNanosNow
  let mut spans : Nat := 0
  let mut items : Nat := 0
  let mut count : Nat := 0
  let mut go := true
  while go do
    spans := spans + (← foreignRound e state cv producers batch)
    items := items + batch * producers
    count := count + 1
    go := (← IO.monoNanosNow) - start < budget
  return (spans, items, count)

/-- **The foreign point.** `producers` dedicated threads push each round with `pushPinnedRaw`, each item
carrying the producer's stamp read immediately before that push, and the owner drains with `takePinned`,
stamping immediately after each take returns. `spansNs` sums those per-delivery spans; the round open, the
producer-completion wait and the drain bookkeeping are outside them. No waiter parks on this executor, so
the record's `broadcasts` must stay zero. Returns the per-delivery nanoseconds. -/
private def foreignSample (p : Point) (producers : Nat) : IO Nat := do
  let e ← Sched.Executor.new Nat 256 1
  let state ← Std.Mutex.new ({} : ForeignState)
  let cv ← Std.Condvar.new
  let tasks ← (List.range producers).mapM fun _ =>
    IO.asTask (foreignProducer e state cv p.batch) _root_.Task.Priority.dedicated
  let mut failure : Option IO.Error := none
  let mut items : Nat := 0
  let mut ops : Nat := 0
  let mut rounds : Nat := 0
  let mut spans : Nat := 0
  try
    if 0 < p.warmupNs then
      let _ ← foreignMeasure e state cv producers p.batch p.warmupNs
      pure ()
    else
      pure ()
    let measured ← foreignMeasure e state cv producers p.batch p.budgetNs
    spans := measured.1
    items := measured.2.1
    rounds := measured.2.2
    ops := 2 * items
    let st ← e.snapshot
    unless st.held == 0 do
      throw (IO.userError s!"pinned bench: the foreign drain left {st.held} items unclaimed")
    unless st.pinnedBroadcasts == 0 do
      throw (IO.userError
        s!"pinned bench: the foreign point broadcast {st.pinnedBroadcasts} times with no waiter parked, expected 0")
  catch ex => failure := some ex
  state.atomically do
    let s ← get
    set { s with stop := true }
    cv.notifyAll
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
        IO.println (s!"pinnedbench|load=foreign-{producers}|producers={producers}|batch={p.batch}"
          ++ s!"|items={items}|ops={ops}|rounds={rounds}|spansNs={spans}"
          ++ s!"|nsPerDelivery={perDelivery spans items}|broadcasts=0"
          ++ s!"|timedSpan=producerPushStartToOwnerDrainTakeReturn|stampPayload=prePushMonoNanos")
        return perDelivery spans items

/-- What the parked-wake load shares: each named carrier's readiness generation, and the target's completed
takes. A carrier bumps its own lane's generation immediately before it parks; the target also publishes the
monotonic stamp it reads immediately after its take. -/
structure WakeState where
  /-- Per-lane readiness generation, indexed by lane - 1. A carrier bumps its slot immediately before it
  parks, so a bump is a claim about that actor alone. -/
  ready : Array Nat := #[]
  /-- Target takes so far. -/
  count : Nat := 0
  /-- The target's clock reading immediately after its latest take. -/
  tookAt : Nat := 0
deriving Inhabited

/-- The named actors of a wake load, in lane order: the target on lane 1 and one decoy per extra lane. -/
private def renderActors (expected : Nat) : String :=
  String.intercalate "," ((List.range expected).map fun k =>
    let lane := k + 1
    if lane == 1 then s!"target:lane{lane}" else s!"decoy:lane{lane}")

/-- The readiness generation each named actor reported, in lane order. -/
private def renderTokens (expected : Nat) (tokens : Array Nat) : String :=
  String.intercalate "," ((List.range expected).map fun k =>
    s!"lane{k + 1}:{tokens.getD k 0}")

/-- One carrier's shift for a parked wake: bump its own readiness token, park on its own lane, and when a
wake returns, take whatever the lane holds. Only the target (lane 1) ever receives an item; it stamps the
take and signals the owner. A stop wakes the carrier with nothing to take, and the next loop test ends its
shift. -/
private def wakeCarrier (e : Sched.Executor Nat 256) (state : Std.Mutex WakeState)
    (cv : Std.Condvar) (i : Nat) (target : Bool) : IO Unit := do
  let slot := i - 1
  let mut go := true
  while go do
    if ← e.isStopping then
      go := false
    else
      state.atomically do
        let s ← get
        set { s with ready := s.ready.set! slot (s.ready.getD slot 0 + 1) }
      let _ ← e.park i
      match ← e.takePinned i with
      | some _ =>
          if target then
            let took ← IO.monoNanosNow
            state.atomically do
              let s ← get
              set { s with count := s.count + 1, tookAt := took }
              cv.notifyAll
          else
            pure ()
      | none => pure ()

/-- Spawn the target (lane 1) and `extras` decoys on lanes 2 .. 1 + extras, each on its own thread. -/
private def startWakeCarriers (e : Sched.Executor Nat 256) (extras : Nat)
    (state : Std.Mutex WakeState) (cv : Std.Condvar) :
    IO (List (_root_.Task (Except IO.Error Unit))) :=
  (List.range (1 + extras)).mapM fun k =>
    let i := k + 1
    IO.asTask (wakeCarrier e state cv i (i == 1)) _root_.Task.Priority.dedicated

/-- Gate before a wake push. Every named actor must have bumped its own readiness token since the previous
push — the target's on lane 1 and each decoy's on its own lane — and then the composition's public state
must report exactly `expected` carriers parked, no work held, and not stopping. The tokens make the
requirement per actor; `parked` is recorded in the same shared cell a push's broadcast tests, and nothing
else pushes or stops during the measurement, so a pass here is the evidence that the push lands on a
recorded park and every named carrier is still parked when it arrives. Returns the generations the gate
observed. -/
private def awaitActors (e : Sched.Executor Nat 256) (state : Std.Mutex WakeState)
    (expected : Nat) (seen : Array Nat) : IO (Array Nat) := do
  let mut rounds := 0
  let mut ok := false
  let mut tokens := seen
  while !ok && rounds < 200000 do
    let gens ← state.atomically do
      let s ← get
      return s.ready
    let mut fresh := gens.size == expected
    let mut k := 0
    while fresh && k < expected do
      if gens.getD k 0 ≤ tokens.getD k 0 then
        fresh := false
      k := k + 1
    if fresh then
      let st ← e.snapshot
      if st.held == 0 && !st.stopping && st.parked == expected then
        tokens := gens
        ok := true
    rounds := rounds + 1
  unless ok do
    let st ← e.snapshot
    let gens ← state.atomically do
      let s ← get
      return s.ready
    throw (IO.userError
      s!"pinned bench: expected {expected} parked carriers, each having bumped its own readiness token, and no other work (last read: {st.parked} parked, {st.held} held, stopping={st.stopping}; tokens {renderTokens expected gens})")
  return tokens

/-- Measure `expected`-carrier wakes for `budget`: the summed per-item push-to-take spans, the items
delivered, the broadcasts issued in the measured window, and the last actor generations the gate observed.
Each push is preceded by the per-actor gate, so a measured span is one delivery to carriers whose own
readiness tokens and the public parked count were both checked immediately before it. -/
private def wakeMeasure (e : Sched.Executor Nat 256) (state : Std.Mutex WakeState)
    (cv : Std.Condvar) (expected budget : Nat) (seen : Array Nat) :
    IO (Nat × Nat × Nat × Array Nat) := do
  let before := (← e.snapshot).pinnedBroadcasts
  let start ← IO.monoNanosNow
  let mut elapsed : Nat := 0
  let mut items : Nat := 0
  let mut tokens := seen
  let mut go := true
  while go do
    let gate ← awaitActors e state expected tokens
    tokens := gate
    let prior ← state.atomically do
      let s ← get
      return s.count
    let t0 ← IO.monoNanosNow
    e.pushPinnedRaw 1 (items + 1)
    let t1 ← state.atomicallyOnce cv
      (pred := do
        let s ← get
        return prior < s.count)
      (k := do
        let s ← get
        return s.tookAt)
    if t1 < t0 then
      throw (IO.userError
        s!"pinned bench: wake stamp went backwards: pushed at {t0}, target took at {t1}")
    elapsed := elapsed + (t1 - t0)
    items := items + 1
    go := (← IO.monoNanosNow) - start < budget
  let after := (← e.snapshot).pinnedBroadcasts
  return (elapsed, items, after - before, tokens)

/-- **One parked-wake point.** `expected` carriers — the target and `expected - 1` decoys — are parked on
distinct empty lanes, each having bumped its own readiness token, and the public count reports them parked
before every push; the owner pushes one item to the target's lane with `pushPinnedRaw`, which broadcasts to
all parked waiters, and the target takes it and stamps the take. `elapsedNs` sums the per-item push-to-take
spans; the record names every actor and the token the gate observed for it. Returns the per-delivery
nanoseconds. -/
private def wakeSample (p : Point) (expected : Nat) : IO Nat := do
  let extras := expected - 1
  -- worker 0 is unused; the target owns lane 1 and the decoys own lanes 2 .. expected
  let e ← Sched.Executor.new Nat 256 (1 + expected)
  let state ← Std.Mutex.new ({ ready := Array.replicate expected 0 } : WakeState)
  let cv ← Std.Condvar.new
  let tasks ← startWakeCarriers e extras state cv
  let mut failure : Option IO.Error := none
  let mut items : Nat := 0
  let mut ops : Nat := 0
  let mut elapsed : Nat := 0
  let mut broadcasts : Nat := 0
  let mut tokens : Array Nat := Array.replicate expected 0
  try
    if 0 < p.warmupNs then
      let warmed ← wakeMeasure e state cv expected p.warmupNs tokens
      tokens := warmed.2.2.2
    else
      pure ()
    let measured ← wakeMeasure e state cv expected p.budgetNs tokens
    elapsed := measured.1
    items := measured.2.1
    broadcasts := measured.2.2.1
    tokens := measured.2.2.2
    ops := 2 * items
    unless broadcasts == items do
      throw (IO.userError
        s!"pinned bench: {items} pushes to a parked target produced {broadcasts} broadcasts, expected {items}")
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
          ++ s!"|parkedPerPush={expected}|items={items}|ops={ops}|elapsedNs={elapsed}"
          ++ s!"|nsPerOp={nsPerOp elapsed ops}|nsPerDelivery={perDelivery elapsed items}"
          ++ s!"|broadcasts={broadcasts}|parkChecks={items}"
          ++ s!"|actors={renderActors expected}|actorTokens={renderTokens expected tokens}"
          ++ s!"|gate=perActorReadyToken+snapshotParked")
        return perDelivery elapsed items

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
      budgetNs := sampleSeconds * 1000000000
      batch := 256 }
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

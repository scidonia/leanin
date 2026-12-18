module

import LeanIn

/-!
# `lake exe perfDispatch` — dispatch service and lifecycle microbenchmarks on the BENCH-RECORD protocol

One invocation runs exactly one scenario in mode `cps` and prints one `bench|...` record line on the
`BENCH-RECORD` (`protocol=1`) protocol documented in `bench/PROTOCOL.md`. Setup lies outside the measured
span; `wallNs` covers the N exchanges/operations only and `nsPerOp` is its floor division by
`--iterations`. Every scenario collects one nanosecond sample per operation and reports nearest-rank
`p50Ns`, `p99Ns` and `p999Ns` beside `nsPerOp`.

Scenarios (canonical order):

* `dispatch` — a non-HTTP per-stream request/reply service. Each stream performs its share of the N
  exchanges: an 8-byte request payload is dispatched to a handler and the byte-exact reply is checked.
  Dispatch variants: `inline` runs the handler body directly in the stream step on its carrier with no
  inject or mailbox crossing; `shared` spawns the handler body through the shared inject
  (`Runtime.spawnShared`) so any carrier may run it; `mailbox` offers each request to a capacity-1
  `Runtime.ParkedLane.Home` attached through `Runtime.ParkedLane.attach`, and the stream awaits the
  `ParkedLane.Ticket` and checks its value and completion. Outcome-cell variants: `join` waits on a
  `Task.Join` resolved by handler completion (value/error checked); `cell` waits on a fresh
  single-assignment cooperative outcome cell implemented locally here as one `Std.Mutex` holding the
  published `Option (Except IO.Error α)` value and the pending waiter list, with first-wins publish
  resuming waiters and await registering a waiter or returning inline. No public `OutcomeCell` primitive
  exists in `LeanIn`, so this is a measured baseline cell and not a runtime claim. Optional fields after
  `loadAfter`, in order: `workers`, `streams`, `variant`, `outcomeCell`, `dispatched`, `completed`,
  `samples`, `p50Ns`, `p99Ns`, `p999Ns`.
* `lifecycle-join` — per operation `Task.Join.new`, `Task.Join.resolve` through the shared push,
  `Task.Async.await` and a value check.
* `lifecycle-rawcell` — per operation `Runtime.RawCell.new`, resolve, `Runtime.RawCell.await` and a
  value check.
* `lifecycle-outcome` — per operation local single-assignment outcome cell new, publish, await and a
  value check.
* `lifecycle-spawn-cancel` — per operation `Task.Join.new` + `Task.Cancel.new` + `Task.Async.spawn` of
  a child parked on a never-resolved await with a `Task.Async.finally` counter, `Task.Task.cancel`,
  await settlement, require the cancelled result and require the finalizer count to be exactly 1.

Each lifecycle scenario verifies `completed == N` and exits 1 on a shortfall or mismatch, with `streams`
splitting the N operations across streams. Optional fields after `loadAfter`, in order: `workers`,
`streams`, `completed`, `samples`, `p50Ns`, `p99Ns`, `p999Ns`.

Exit codes: `0` record printed; `1` scenario runtime or verification failure; `2` bad argument, invalid
knob, unsupported mode, unreadable required host metadata, or setup failure. No record is printed on exit
1 or 2; diagnostics go to stderr.
-/

open LeanIn

namespace LeanIn.Exe.PerfDispatch

private def setupPrefix : String := "setup: "

private def setupError {α : Type} (msg : String) : IO α :=
  throw (IO.userError (setupPrefix ++ msg))

/-! ## Shared helpers -/

private structure RunResult where
  wallNs : Nat
  fields : List (String × String) := []

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def sanitize (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if c == '|' then '/' else if c == '\n' || c == '\r' then ' ' else c)

private def trimText (s : String) : String := s.trimAscii.toString

/-! ## Host metadata -/

private def readRequired (path : String) : IO String := do
  try
    IO.FS.readFile path
  catch err =>
    setupError s!"cannot read {path}: {err}"

/-- Parse `/proc/self/stat` utime/stime (fields 14 and 15) after the parenthesised comm field. -/
private def parseSelfStat (line : String) : Option (Nat × Nat) :=
  match (line.splitOn ")").getLast? with
  | none => none
  | some tail =>
    let toks := (tail.splitOn " ").filter (fun t => t.length > 0)
    match toks.drop 11 with
    | u :: s :: _ =>
      match String.toNat? u, String.toNat? s with
      | some un, some sn => some (un, sn)
      | _, _ => none
    | _ => none

private def readSelfTicks : IO (Nat × Nat) := do
  let line ← readRequired "/proc/self/stat"
  match parseSelfStat line with
  | some ticks => pure ticks
  | none => setupError "cannot parse utime/stime (fields 14/15) from /proc/self/stat"

private def readLoadAvg : IO String := do
  let text ← readRequired "/proc/loadavg"
  let toks := (text.splitOn " ").filter (fun t => t.length > 0)
  match toks with
  | a :: b :: c :: _ => pure s!"{sanitize a}/{sanitize b}/{sanitize c}"
  | _ => setupError "cannot parse one/five/fifteen-minute load from /proc/loadavg"

private def parseCpuList (text : String) : Option Nat :=
  let parts := (trimText text).splitOn ","
  let rec go (ps : List String) (acc : Nat) : Option Nat :=
    match ps with
    | [] => some acc
    | p :: rest =>
      let p := trimText p
      if p.isEmpty then none
      else
        match p.splitOn "-" with
        | [one] =>
          match String.toNat? one with
          | some _ => go rest (acc + 1)
          | none => none
        | [lo, hi] =>
          match String.toNat? lo, String.toNat? hi with
          | some a, some b =>
            if a <= b then go rest (acc + (b - a + 1)) else none
          | _, _ => none
        | _ => none
  if parts.isEmpty then none else go parts 0

private def readCores (cpuinfo : String) : IO Nat := do
  let online? ← try
      let s ← IO.FS.readFile "/sys/devices/system/cpu/online"
      pure (parseCpuList s)
    catch _ => pure none
  let n := match online? with
    | some n => n
    | none =>
      (cpuinfo.splitOn "\n").foldl (fun acc line =>
        if (trimText line).startsWith "processor" then acc + 1 else acc) 0
  if n == 0 then setupError "cannot determine the online logical CPU count"
  else pure n

private def readCpuPlatform (cpuinfo : String) : IO String := do
  let lines := cpuinfo.splitOn "\n"
  let rec find : List String → Option String
    | [] => none
    | line :: rest =>
      let t := trimText line
      if t.startsWith "model name" then
        match t.splitOn ":" with
        | _ :: tail =>
          let v := trimText (String.intercalate ":" tail)
          if v.isEmpty then none else some v
        | [] => none
      else find rest
  match find lines with
  | some v => pure (sanitize v)
  | none => pure "unknown"

private def readKernel : IO String := do
  let fromProc? ← try
      let s ← readRequired "/proc/sys/kernel/osrelease"
      let t := trimText s
      if t.isEmpty then pure none else pure (some t)
    catch _ => pure none
  match fromProc? with
  | some v => pure (sanitize v)
  | none =>
    let out ← try
        IO.Process.output { cmd := "uname", args := #["-r"] }
      catch _ => setupError "cannot read kernel release from /proc/sys/kernel/osrelease or uname -r"
    if out.exitCode == 0 then
      let t := trimText out.stdout
      if t.isEmpty then setupError "uname -r returned an empty kernel release"
      else pure (sanitize t)
    else setupError s!"uname -r exited {out.exitCode}"

private def readPinning : IO String := do
  let text ← readRequired "/proc/self/status"
  let rec find : List String → Option String
    | [] => none
    | line :: rest =>
      if line.startsWith "Cpus_allowed_list:" then
        match line.splitOn ":" with
        | _ :: tail =>
          let v := trimText (String.intercalate ":" tail)
          if v.isEmpty then none else some v
        | [] => none
      else find rest
  match find (text.splitOn "\n") with
  | some v => pure (sanitize v)
  | none => setupError "cannot read Cpus_allowed_list from /proc/self/status"

private def detectCommit (commitOpt : Option String) : IO String := do
  match commitOpt with
  | some c => pure (sanitize (trimText c))
  | none =>
    let out ← try
        IO.Process.output { cmd := "git", args := #["rev-parse", "HEAD"] }
      catch _ => pure { exitCode := 1, stdout := "", stderr := "" }
    if out.exitCode == 0 then
      let t := trimText out.stdout
      if t.isEmpty then pure "unknown" else pure (sanitize t)
    else pure "unknown"

/-! ## Scenario tokens and percentiles -/

private inductive DispatchVariant where
  | inline
  | shared
  | mailbox
deriving BEq, Inhabited, Repr

private inductive OutcomeKind where
  | join
  | cell
deriving BEq, Inhabited, Repr

private def DispatchVariant.token : DispatchVariant → String
  | .inline => "inline"
  | .shared => "shared"
  | .mailbox => "mailbox"

private def OutcomeKind.token : OutcomeKind → String
  | .join => "join"
  | .cell => "cell"

/-- Nearest-rank percentile over already-sorted samples: `index = min(N-1, ceil(p/100*N)-1)`. -/
private def percentileOf (sorted : List Nat) (pNum pDen : Nat) : Nat :=
  match sorted.length with
  | 0 => 0
  | n =>
    let rank := (pNum * n + pDen - 1) / pDen
    let idx := min (n - 1) (rank - 1)
    sorted.getD idx 0

private def nearestRankFields (samples : List Nat) : List (String × String) :=
  let sorted := samples.mergeSort (· ≤ ·)
  let p50 := percentileOf sorted 50 100
  let p99 := percentileOf sorted 99 100
  let p999 := percentileOf sorted 999 1000
  [("samples", toString samples.length),
   ("p50Ns", toString p50),
   ("p99Ns", toString p99),
   ("p999Ns", toString p999)]

/-! ## Local single-assignment outcome cell (measured baseline) -/

/-- A local single-assignment cooperative outcome cell: one `Std.Mutex` holds the published
`Option (Except IO.Error α)` value and the pending waiter list of
`(Task.Ctx × (Except IO.Error α → Task.Ctx → IO Unit))`. `publish` is first-wins and resumes every
registered waiter through its own `ctx.resumeShared` with a deferred item; `await` returns an already
published value inline or registers its `(k, ctx)` waiter under the same lock and returns, so waiting
allocates no OS thread. This is a measured baseline cell, not a runtime primitive claim. -/
private structure OutcomeCellState (α : Type) where
  value   : Option (Except IO.Error α) := none
  waiters : List (Task.Ctx × (Except IO.Error α → Task.Ctx → IO Unit)) := []

private structure OutcomeCell (α : Type) where
  state : Std.Mutex (OutcomeCellState α)

private def OutcomeCell.new {α : Type} : IO (OutcomeCell α) := do
  return { state := ← Std.Mutex.new ({} : OutcomeCellState α) }

private def OutcomeCell.publish {α : Type} (c : OutcomeCell α)
    (r : Except IO.Error α) : IO Unit := do
  let waiters ← c.state.atomically do
    let st ← get
    match st.value with
    | some _ => return ([] : List (Task.Ctx × (Except IO.Error α → Task.Ctx → IO Unit)))
    | none =>
        set { st with value := some r, waiters := [] }
        return st.waiters
  for (wctx, resume) in waiters do
    wctx.resumeShared (Task.Item.ofDeferred wctx (fun ctx' => resume r ctx'))

private def OutcomeCell.awaitE {α : Type} (c : OutcomeCell α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    let existing ← c.state.atomically do
      let st ← get
      match st.value with
      | some r => return some r
      | none =>
          set { st with waiters := (ctx, k) :: st.waiters }
          return none
    match existing with
    | some r => k r ctx
    | none => pure ()⟩

/-! ## Dispatch pieces -/

/-- An opaque per-operation outcome: `Task.Join` resolved by handler completion or the local
single-assignment outcome cell. Both carry `Except IO.Error ByteArray` so a handler error is checked
by the stream rather than lost. -/
private inductive DispatchOutcome where
  | join (cell : Task.Join (Except IO.Error ByteArray))
  | cell (cell : OutcomeCell ByteArray)

private structure MailboxRequest where
  payload : ByteArray
  outcome : DispatchOutcome

private def dispatchPayload (stream op : Nat) : ByteArray :=
  ByteArray.mk #[
    UInt8.ofNat (stream % 256),
    UInt8.ofNat (op % 256),
    UInt8.ofNat ((op / 256) % 256),
    UInt8.ofNat ((stream * 17 + op * 31 + 5) % 256),
    UInt8.ofNat 0x5A,
    UInt8.ofNat 0xA5,
    UInt8.ofNat ((stream * 7 + op) % 256),
    UInt8.ofNat ((stream + op * 13) % 256)
  ]

private def completeDispatchOutcome (push : Task.Item → BaseIO Unit)
    (o : DispatchOutcome) (r : Except IO.Error ByteArray) : IO Unit := do
  match o with
  | .join cell => Task.Join.resolve cell push r
  | .cell cell => OutcomeCell.publish cell r

/-- The handler body: check the 8-byte request and complete the outcome with the byte-exact reply
(the request bytes) or a typed error value. -/
private def dispatchHandler (push : Task.Item → BaseIO Unit) (o : DispatchOutcome)
    (req : ByteArray) : IO Unit := do
  let reply : Except IO.Error ByteArray :=
    if req.size == 8 then .ok req
    else .error (.userError s!"dispatch: request payload has {req.size} bytes, expected 8")
  completeDispatchOutcome push o reply

private def awaitDispatchOutcome (token : Task.Cancel)
    (o : DispatchOutcome) : Task.EAsync IO.Error ByteArray := do
  match o with
  | .join cell =>
    let handle : Task.Task (Except IO.Error ByteArray) := ⟨cell, token⟩
    let r ← eAsync (Task.Async.await handle)
    match r with
    | .error e => throw e
    | .ok v => pure v
  | .cell cell => OutcomeCell.awaitE cell

private structure StreamResult where
  dispatched : Nat
  completed  : Nat
  samples    : List Nat

private partial def dispatchStreamLoop (hooks : Runtime.Hooks) (e : Runtime.Executor 256)
    (variant : DispatchVariant) (outcomeKind : OutcomeKind)
    (streamIdx : Nat) (i share : Nat) (token : Task.Cancel)
    (home? : Option (Runtime.ParkedLane.Home MailboxRequest ByteArray))
    (dispatched completed : Nat) (samples : List Nat) :
    Task.EAsync IO.Error StreamResult := do
  if i >= share then
    pure { dispatched := dispatched, completed := completed, samples := samples.reverse }
  else
    let req := dispatchPayload streamIdx i
    let push : Task.Item → BaseIO Unit := Runtime.sharedPush e
    let t0 ← eIO IO.monoNanosNow
    let outcome : DispatchOutcome ← match outcomeKind with
      | .join =>
        let cell ← eIO (Task.Join.new (α := Except IO.Error ByteArray))
        pure (.join cell)
      | .cell =>
        let cell ← eIO (OutcomeCell.new (α := ByteArray))
        pure (.cell cell)
    let dispatched' := dispatched + 1
    let reply : ByteArray ←
      match variant with
      | .inline =>
        eIO (dispatchHandler push outcome req)
        awaitDispatchOutcome token outcome
      | .shared =>
        let handlerProg : Task.EAsync IO.Error Unit := do
          eIO (dispatchHandler push outcome req)
        let _ ← eIO (Runtime.spawnShared e handlerProg)
        awaitDispatchOutcome token outcome
      | .mailbox =>
        match home? with
        | none => throw (.userError "dispatch: mailbox variant without an attached home")
        | some home =>
          let offered ← eAsync
            (Runtime.ParkedLane.Home.offer home ({ payload := req, outcome := outcome } : MailboxRequest))
          match offered with
          | .offered ticket =>
            let ticketReply ← Runtime.ParkedLane.Ticket.await ticket
            if ticketReply != req then
              throw (.userError s!"dispatch: mailbox ticket reply mismatch on stream {streamIdx} op {i}")
            let reply ← awaitDispatchOutcome token outcome
            pure reply
          | .closed => throw (.userError "dispatch: mailbox offer returned closed")
          | .full => throw (.userError "dispatch: mailbox offer returned full")
    if reply != req then
      throw (.userError s!"dispatch: reply mismatch on stream {streamIdx} op {i}")
    let t1 ← eIO IO.monoNanosNow
    dispatchStreamLoop hooks e variant outcomeKind streamIdx (i + 1) share token home?
      dispatched' (completed + 1) ((t1 - t0) :: samples)

private def dispatchStream (hooks : Runtime.Hooks) (e : Runtime.Executor 256)
    (variant : DispatchVariant) (outcomeKind : OutcomeKind)
    (index share : Nat) (home? : Option (Runtime.ParkedLane.Home MailboxRequest ByteArray))
    (startGate finishGate readyGate doneGate : IO.Promise (Except IO.Error Unit)) :
    Task.EAsync IO.Error StreamResult := do
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) readyGate : BaseIO Unit)
  let _ ← Runtime.Leaf.awaitPromiseE hooks startGate
  let token ← eIO (Task.Cancel.new : IO Task.Cancel)
  let outcome : Except IO.Error StreamResult ←
    try
      let res ← dispatchStreamLoop hooks e variant outcomeKind index 0 share token home? 0 0 []
      pure (.ok res)
    catch err => pure (.error err)
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) doneGate : BaseIO Unit)
  let _ ← Runtime.Leaf.awaitPromiseE hooks finishGate
  match outcome with
  | .ok res => pure res
  | .error err => throw err

private def dispatchProgram (hooks : Runtime.Hooks) (e : Runtime.Executor 256)
    (n workers streams : Nat) (variant : DispatchVariant) (outcomeKind : OutcomeKind) :
    Task.EAsync IO.Error RunResult := do
  let startGate ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let finishGate ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let mailboxSetup :
      Option (Runtime.ParkedLane.Home MailboxRequest ByteArray × Runtime.ParkedLane.Lane Unit) ←
    match variant with
    | .mailbox =>
      let home ← eIO (Runtime.ParkedLane.Home.new (α := MailboxRequest) (β := ByteArray) 1)
      let push : Task.Item → BaseIO Unit := Runtime.sharedPush e
      let step : Task.Task Unit → MailboxRequest →
          Task.EAsync IO.Error (Runtime.ParkedLane.Step ByteArray Unit) :=
        fun _ req => do
          eIO (dispatchHandler push req.outcome req.payload)
          pure (Runtime.ParkedLane.Step.continue req.payload)
      let lane ← Runtime.ParkedLane.attach home step
      pure (some (home, lane))
    | _ => pure none
  let gates ← (List.range streams).mapM fun _ => do
    let ready ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let done ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    pure (ready, done)
  let home? := mailboxSetup.map (fun p => p.1)
  let mut handles : List (Task.Task (Except IO.Error StreamResult)) := []
  let mut idx := 0
  for gate in gates do
    let share := n / streams + (if idx < n % streams then 1 else 0)
    let h ← eIO (Runtime.spawnShared e
      (dispatchStream hooks e variant outcomeKind idx share home? startGate finishGate gate.1 gate.2))
    handles := handles ++ [h]
    idx := idx + 1
  for gate in gates do
    let _ ← Runtime.Leaf.awaitPromiseE hooks gate.1
  let t0 ← eIO IO.monoNanosNow
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) startGate : BaseIO Unit)
  for gate in gates do
    let _ ← Runtime.Leaf.awaitPromiseE hooks gate.2
  let t1 ← eIO IO.monoNanosNow
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) finishGate : BaseIO Unit)
  let mut totalDispatched := 0
  let mut totalCompleted := 0
  let mut samples : List Nat := []
  for h in handles do
    let r ← eAsync (Task.Async.await h)
    match r with
    | .error err => throw err
    | .ok res =>
      totalDispatched := totalDispatched + res.dispatched
      totalCompleted := totalCompleted + res.completed
      samples := samples ++ res.samples
  if totalDispatched != n then
    throw (.userError s!"dispatch: dispatched {totalDispatched}, expected {n}")
  if totalCompleted != n then
    throw (.userError s!"dispatch: completed {totalCompleted}, expected {n}")
  match mailboxSetup with
  | some (home, lane) =>
    eIO (Runtime.ParkedLane.Home.close home)
    let ex ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    match ex with
    | .closed => pure ()
    | .done _ => throw (.userError "dispatch: attached mailbox lane exited done instead of closed")
    | .cancelled reason =>
      throw (.userError s!"dispatch: attached mailbox lane exited cancelled: {reason}")
    | .failed cause =>
      throw (.userError s!"dispatch: attached mailbox lane exited failed: {cause}")
  | none => pure ()
  let rankFields := nearestRankFields samples
  if (samples.length != n) then
    throw (.userError s!"dispatch: collected {samples.length} latency samples, expected {n}")
  return { wallNs := t1 - t0,
           fields := [
             ("workers", toString workers),
             ("streams", toString streams),
             ("variant", variant.token),
             ("outcomeCell", outcomeKind.token),
             ("dispatched", toString totalDispatched),
             ("completed", toString totalCompleted)
           ] ++ rankFields }

private def runDispatch (workers streams n : Nat) (variant : DispatchVariant)
    (outcomeKind : OutcomeKind) : IO RunResult := do
  let e ← try
      Sched.Executor.new Task.Item 256 workers
    catch err => setupError s!"cannot create dispatch executor: {err}"
  let hooks ← try Runtime.Hooks.new
    catch err => setupError s!"cannot create dispatch hooks: {err}"
  let (_, res) ← Runtime.runCarriers e workers
    (dispatchProgram hooks e n workers streams variant outcomeKind)
  match res with
  | .ok r => pure r
  | .error err => throw err

/-! ## Lifecycle pieces -/

private def rawCellAwaitE {α : Type} (cell : Runtime.RawCell α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    Runtime.RawCell.await cell (fun v =>
      ctx.resumeShared (Task.Item.ofDeferred ctx (k (.ok v))))
    pure ()⟩

private partial def lifecycleJoinLoop (push : Task.Item → BaseIO Unit) (token : Task.Cancel)
    (streamIdx : Nat) (i share : Nat) (completed : Nat) (samples : List Nat) :
    Task.EAsync IO.Error (Nat × List Nat) := do
  if i >= share then pure (completed, samples.reverse)
  else
    let t0 ← eIO IO.monoNanosNow
    let cell ← eIO (Task.Join.new (α := Nat))
    let v := streamIdx * 1000000 + i
    eIO (Task.Join.resolve cell push v)
    let handle : Task.Task Nat := ⟨cell, token⟩
    let got ← eAsync (Task.Async.await handle)
    if got != v then
      throw (.userError s!"lifecycle-join: got {got}, expected {v}")
    let t1 ← eIO IO.monoNanosNow
    lifecycleJoinLoop push token streamIdx (i + 1) share (completed + 1) ((t1 - t0) :: samples)

private partial def lifecycleRawCellLoop (streamIdx : Nat) (i share : Nat) (completed : Nat)
    (samples : List Nat) : Task.EAsync IO.Error (Nat × List Nat) := do
  if i >= share then pure (completed, samples.reverse)
  else
    let t0 ← eIO IO.monoNanosNow
    let cell ← eIO (Runtime.RawCell.new (α := Nat))
    let v := streamIdx * 1000000 + i
    eIO (Runtime.RawCell.resolve cell v)
    let got ← rawCellAwaitE cell
    if got != v then
      throw (.userError s!"lifecycle-rawcell: got {got}, expected {v}")
    let t1 ← eIO IO.monoNanosNow
    lifecycleRawCellLoop streamIdx (i + 1) share (completed + 1) ((t1 - t0) :: samples)

private partial def lifecycleOutcomeLoop (streamIdx : Nat)
    (i share : Nat) (completed : Nat) (samples : List Nat) :
    Task.EAsync IO.Error (Nat × List Nat) := do
  if i >= share then pure (completed, samples.reverse)
  else
    let t0 ← eIO IO.monoNanosNow
    let cell ← eIO (OutcomeCell.new (α := Nat))
    let v := streamIdx * 1000000 + i
    eIO (OutcomeCell.publish cell (.ok v))
    let got ← OutcomeCell.awaitE cell
    if got != v then
      throw (.userError s!"lifecycle-outcome: got {got}, expected {v}")
    let t1 ← eIO IO.monoNanosNow
    lifecycleOutcomeLoop streamIdx (i + 1) share (completed + 1) ((t1 - t0) :: samples)

private def cancelableChild (started : Task.Task Unit) (counter : Std.Mutex Nat)
    (push : Task.Item → BaseIO Unit) : Task.Async String :=
  Task.Async.«finally»
    (do
      let _ ← Task.Async.ofIO (Task.Join.resolve started.cell push ())
      (Runtime.Time.never : Task.Async String))
    (Task.Async.ofIO (counter.atomically do set ((← get) + 1)))

private partial def lifecycleSpawnCancelLoop (push : Task.Item → BaseIO Unit)
    (streamIdx : Nat) (i share : Nat) (completed : Nat) (samples : List Nat) :
    Task.EAsync IO.Error (Nat × List Nat) := do
  if i >= share then pure (completed, samples.reverse)
  else
    let t0 ← eIO IO.monoNanosNow
    let startedCell ← eIO (Task.Join.new (α := Unit))
    let startedToken ← eIO (Task.Cancel.new : IO Task.Cancel)
    let started : Task.Task Unit := ⟨startedCell, startedToken⟩
    let counter ← eIO (Std.Mutex.new (0 : Nat))
    let childBody : Task.Async String := cancelableChild started counter push
    let child ← eAsync (Task.Async.spawn childBody)
    let _ ← eAsync (Task.Async.await started)
    let _ ← eIO (Task.Task.cancel child push "cancelled")
    let got ← eAsync (Task.Async.await child)
    if got != "cancelled" then
      throw (.userError "lifecycle-spawn-cancel: child did not settle cancelled")
    let count ← eIO (counter.atomically do return (← get))
    if count != 1 then
      throw (.userError s!"lifecycle-spawn-cancel: finalizer count {count}, expected 1")
    let t1 ← eIO IO.monoNanosNow
    lifecycleSpawnCancelLoop push streamIdx (i + 1) share (completed + 1) ((t1 - t0) :: samples)

private def lifecycleStream (scenario : String) (hooks : Runtime.Hooks)
    (e : Runtime.Executor 256) (index share : Nat)
    (startGate finishGate readyGate doneGate : IO.Promise (Except IO.Error Unit)) :
    Task.EAsync IO.Error (Nat × List Nat) := do
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) readyGate : BaseIO Unit)
  let _ ← Runtime.Leaf.awaitPromiseE hooks startGate
  let outcome : Except IO.Error (Nat × List Nat) ←
    try
      match scenario with
      | "lifecycle-join" =>
        let token ← eIO (Task.Cancel.new : IO Task.Cancel)
        let r ← lifecycleJoinLoop (Runtime.sharedPush e) token index 0 share 0 []
        pure (.ok r)
      | "lifecycle-rawcell" =>
        let r ← lifecycleRawCellLoop index 0 share 0 []
        pure (.ok r)
      | "lifecycle-outcome" =>
        let r ← lifecycleOutcomeLoop index 0 share 0 []
        pure (.ok r)
      | "lifecycle-spawn-cancel" =>
        let r ← lifecycleSpawnCancelLoop (Runtime.sharedPush e) index 0 share 0 []
        pure (.ok r)
      | _ => throw (.userError s!"unknown lifecycle scenario '{scenario}'")
    catch err => pure (.error err)
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) doneGate : BaseIO Unit)
  let _ ← Runtime.Leaf.awaitPromiseE hooks finishGate
  match outcome with
  | .ok res => pure res
  | .error err => throw err

private def lifecycleProgram (scenario : String) (hooks : Runtime.Hooks) (e : Runtime.Executor 256)
    (n workers streams : Nat) : Task.EAsync IO.Error RunResult := do
  let startGate ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let finishGate ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gates ← (List.range streams).mapM fun _ => do
    let ready ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let done ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    pure (ready, done)
  let mut handles : List (Task.Task (Except IO.Error (Nat × List Nat))) := []
  let mut idx := 0
  for gate in gates do
    let share := n / streams + (if idx < n % streams then 1 else 0)
    let h ← eIO (Runtime.spawnShared e
      (lifecycleStream scenario hooks e idx share startGate finishGate gate.1 gate.2))
    handles := handles ++ [h]
    idx := idx + 1
  for gate in gates do
    let _ ← Runtime.Leaf.awaitPromiseE hooks gate.1
  let t0 ← eIO IO.monoNanosNow
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) startGate : BaseIO Unit)
  for gate in gates do
    let _ ← Runtime.Leaf.awaitPromiseE hooks gate.2
  let t1 ← eIO IO.monoNanosNow
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) finishGate : BaseIO Unit)
  let mut totalCompleted := 0
  let mut samples : List Nat := []
  for h in handles do
    let r ← eAsync (Task.Async.await h)
    match r with
    | .error err => throw err
    | .ok res =>
      let (completed, ss) := res
      totalCompleted := totalCompleted + completed
      samples := samples ++ ss
  if totalCompleted != n then
    throw (.userError s!"{scenario}: completed {totalCompleted}, expected {n}")
  if samples.length != n then
    throw (.userError s!"{scenario}: collected {samples.length} latency samples, expected {n}")
  return { wallNs := t1 - t0,
           fields := [
             ("workers", toString workers),
             ("streams", toString streams),
             ("completed", toString totalCompleted)
           ] ++ nearestRankFields samples }

private def runLifecycle (scenario : String) (workers streams n : Nat) : IO RunResult := do
  let e ← try
      Sched.Executor.new Task.Item 256 workers
    catch err => setupError s!"cannot create {scenario} executor: {err}"
  let hooks ← try Runtime.Hooks.new
    catch err => setupError s!"cannot create {scenario} hooks: {err}"
  let (_, res) ← Runtime.runCarriers e workers
    (lifecycleProgram scenario hooks e n workers streams)
  match res with
  | .ok r => pure r
  | .error err => throw err

/-! ## Scenario table, CLI and record printing -/

private structure Options where
  scenario        : Option String := none
  mode            : Option String := none
  iterations      : Nat := 1000
  repeatCount     : Nat := 1
  commit          : Option String := none
  workers         : Nat := 1
  streams         : Nat := 1
  workersExplicit : Bool := false
  streamsExplicit : Bool := false
  variant         : DispatchVariant := .inline
  outcomeKind     : OutcomeKind := .join
  variantExplicit : Bool := false
  outcomeExplicit : Bool := false
  capacity        : Nat := 8
  capacityExplicit : Bool := false
  burst           : Nat := 1
  burstExplicit   : Bool := false
  arm             : String := "spsc"
  armExplicit     : Bool := false
  lanePath        : String := "public"
  pathExplicit    : Bool := false
  wake            : String := "scheduler"
  wakeExplicit    : Bool := false
  tail            : String := "none"
  tailExplicit    : Bool := false
  route           : String := "pinned-to-shared"
  routeExplicit   : Bool := false
  handoff         : String := "inline"
  handoffExplicit : Bool := false
  contention      : Nat := 0
  contentionExplicit : Bool := false
  family          : String := "channel"
  familyExplicit  : Bool := false
  caseName        : String := "parked"
  caseExplicit    : Bool := false
  waiters         : Nat := 1
  waitersExplicit : Bool := false
  operator        : String := "spawn"
  operatorExplicit : Bool := false
  listScenarios   : Bool := false
  help            : Bool := false

/-! ## Handoff dispatch, matrix and native-sync helpers -/

private def handoffValue (stream op item : Nat) : Nat :=
  ((stream + 1) * 1000003 + op) * 128 + item

private def spinWork (spins : Nat) : IO Unit := do
  let mut acc : UInt64 := 0x2545F4914F6CDD1D
  for i in [0:spins] do
    acc := acc * 1664525 + i.toUInt64 + 1013904223
  if acc == 0xFFFFFFFFFFFFFFFF then
    throw (IO.userError "handoff: contention spin accumulator hit the sentinel")

private def pushContentionE (e : Runtime.Executor 256) (pinned : Bool)
    (ext? : Option Runtime.ExternalWorker) : Task.EAsync IO.Error Unit := do
  if pinned then
    monadLift (e.pushPinnedRaw 0 (Task.Item.ofAction (spinWork 10000)))
  match ext? with
  | some ew =>
    let _ ← eIO (Runtime.ExternalWorker.spawn ew (Task.Async.ofIO (spinWork 10000)))
    pure ()
  | none => pure ()

private def matrixRecordFields (workers streams capacity burst dispatched completed : Nat)
    (route handoff : String) (contention : Nat) (tail : String) (samples : List Nat) :
    List (String × String) :=
  [("workers", toString workers),
   ("streams", toString streams),
   ("capacity", toString capacity),
   ("burst", toString burst),
   ("route", route),
   ("handoff", handoff),
   ("contention", toString contention),
   ("tail", tail),
   ("dispatched", toString dispatched),
   ("completed", toString completed)] ++ nearestRankFields samples

private def awaitJoinE {α : Type} (j : Task.Join α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? j with
    | some v => k (.ok v) ctx
    | none => Task.Join.onReady j ctx (fun v ctx' => k (.ok v) ctx')⟩

private def resolveJoinE {α : Type} (j : Task.Join α) (push : Task.Item → BaseIO Unit) (v : α) :
    Task.EAsync IO.Error Unit :=
  eIO (Task.Join.resolve j push v)

private def newJoinArrayE (n : Nat) : Task.EAsync IO.Error (Array (Task.Join Unit)) := do
  let mut arr := (#[] : Array (Task.Join Unit))
  for _ in [0:n] do
    let j ← eIO (Task.Join.new (α := Unit))
    arr := arr.push j
  pure arr

private def getJoinE (arr : Array (Task.Join Unit)) (i : Nat) (what : String) :
    Task.EAsync IO.Error (Task.Join Unit) :=
  match arr[i]? with
  | some j => pure j
  | none => throw (.userError s!"{what}: join index {i} out of range")

private def spawnOnWorker {α : Type} (e : Runtime.Executor 256) (w : Nat)
    (prog : Task.EAsync IO.Error α) :
    Task.EAsync IO.Error (Task.Task (Except IO.Error α)) := do
  let cell ← eIO (Task.Join.new (α := Except IO.Error α))
  let token ← eIO (Task.Cancel.new : IO Task.Cancel)
  let pushShared := Runtime.sharedPush e
  let item := Task.Item.ofIndexed (some token)
    (fun idx => Runtime.fired token e prog
      (fun r _ => Task.Join.resolve cell pushShared r) idx)
  monadLift (e.pushPinnedRaw w item)
  pure ⟨cell, token⟩

private def spawnExternal {α : Type} (w : Runtime.ExternalWorker) (prog : Task.EAsync IO.Error α) :
    Task.EAsync IO.Error (Task.Task (Except IO.Error α)) := do
  let h ← eIO (Runtime.ExternalWorker.spawn w prog)
  pure h

private def cancelTaskE {α : Type} (t : Task.Task α) (push : Task.Item → BaseIO Unit) (v : α) :
    Task.EAsync IO.Error Unit :=
  eIO (Task.Task.cancel t push v)

private def externalTidE (w : Runtime.ExternalWorker) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error Nat := do
  let cell ← eIO (Task.Join.new (α := Nat))
  let prog : Task.EAsync IO.Error Unit := do
    let tid := (← eIO (IO.getTID : IO UInt64)).toNat
    eIO (Task.Join.resolve cell pushShared tid)
    pure ()
  let _ ← eIO (Runtime.ExternalWorker.spawn w prog)
  awaitJoinE cell

private def attachRing (cap : Nat) : IO (Runtime.LaneHandoff.SpscRing ×
    Runtime.LaneHandoff.SpscProducer × Runtime.LaneHandoff.SpscConsumer) := do
  let ring ← Runtime.LaneHandoff.SpscRing.new (UInt64.ofNat cap)
  let prod ← match ← Runtime.LaneHandoff.SpscRing.attachProducer ring 101 with
    | .attached p => pure p
    | .alreadyAttached => setupError "spsc: producer already attached"
    | .closed => setupError "spsc: ring closed before producer attach"
  let cons ← match ← Runtime.LaneHandoff.SpscRing.attachConsumer ring 102 with
    | .attached c => pure c
    | .alreadyAttached => setupError "spsc: consumer already attached"
    | .closed => setupError "spsc: ring closed before consumer attach"
  pure (ring, prod, cons)

private def offerExpectAccepted (prod : Runtime.LaneHandoff.SpscProducer) (value : Nat) : IO Unit := do
  match ← Runtime.LaneHandoff.SpscProducer.tryOffer prod 101 value with
  | .accepted => pure ()
  | .full => throw (IO.userError s!"handoff: spsc tryOffer({value}) returned full")
  | .closed => throw (IO.userError s!"handoff: spsc tryOffer({value}) returned closed")
  | .wrongOwner => throw (IO.userError s!"handoff: spsc tryOffer({value}) returned wrongOwner")
  | .wakeFailed => throw (IO.userError s!"handoff: spsc tryOffer({value}) returned wakeFailed")

private def takeExpectValue (cons : Runtime.LaneHandoff.SpscConsumer) (expected : Nat) : IO Unit := do
  match ← Runtime.LaneHandoff.SpscConsumer.tryTake (α := Nat) cons 102 with
  | .item value =>
    if value == expected then pure ()
    else throw (IO.userError s!"handoff: spsc tryTake returned {value}, expected {expected}")
  | .empty => throw (IO.userError s!"handoff: spsc tryTake returned empty, expected {expected}")
  | .closed => throw (IO.userError s!"handoff: spsc tryTake returned closed, expected {expected}")
  | .wrongOwner => throw (IO.userError "handoff: spsc tryTake returned wrongOwner")

private def spscPhaseText (r : Runtime.LaneHandoff.SpscRing) : IO String := do
  match ← Runtime.LaneHandoff.SpscRing.closePhase r with
  | .open => pure "open"
  | .closing => pure "closing"
  | .closed => pure "closed"

private def verifyExpectedList (items : List Nat) (stream op start : Nat) : IO Nat := do
  let mut idx := start
  for v in items do
    let expected := handoffValue stream op idx
    if v != expected then
      throw (IO.userError s!"handoff: got {v}, expected {expected}")
    idx := idx + 1
  pure idx

private def handoffRecordFields (workers streams capacity burst dispatched completed : Nat)
    (armS pathS wakeModeS tailS : String) (samples : List Nat) :
    List (String × String) :=
  [("workers", toString workers),
   ("streams", toString streams),
   ("capacity", toString capacity),
   ("burst", toString burst),
   ("arm", armS),
   ("path", pathS),
   ("wakeMode", wakeModeS),
   ("tail", tailS),
   ("dispatched", toString dispatched),
   ("completed", toString completed)] ++ nearestRankFields samples

private def runHandoffDispatchFfi (opts : Options) : IO RunResult := do
  let n := opts.iterations
  let cap := opts.capacity
  let burst := opts.burst
  let arm := opts.arm
  let tail := opts.tail
  let noPush : Task.Item → BaseIO Unit := fun _ => pure ()
  let total := n * burst
  let t0 ← IO.monoNanosNow
  let mut samples : List Nat := []
  match arm with
  | "spsc" =>
    let mutableRing ← if tail == "close" || tail == "cancel" then pure none else pure (some (← attachRing cap))
    for op in [0:n] do
      let (ring, prod, cons) ←
        if tail == "close" || tail == "cancel" then
          let r ← attachRing cap
          pure r
        else
          match mutableRing with
          | some r => pure r
          | none => setupError "handoff: missing spsc ring"
      let tOp0 ← IO.monoNanosNow
      let mut offered := 0
      let mut taken := 0
      while offered < burst do
        let v := handoffValue 0 op offered
        match ← Runtime.LaneHandoff.SpscProducer.tryOffer prod 101 v with
        | .accepted => offered := offered + 1
        | .full =>
          takeExpectValue cons (handoffValue 0 op taken)
          taken := taken + 1
        | .closed => throw (IO.userError "handoff ffi spsc: offer returned closed")
        | .wrongOwner => throw (IO.userError "handoff ffi spsc: offer returned wrongOwner")
        | .wakeFailed => throw (IO.userError "handoff ffi spsc: offer returned wakeFailed")
      if tail == "close" then
        match ← Runtime.LaneHandoff.SpscProducer.close prod 101 with
        | .cut => pure ()
        | _ => throw (IO.userError "handoff ffi spsc: close did not report cut")
      if tail == "cancel" then
        match ← Runtime.LaneHandoff.SpscProducer.cancel prod 101 with
        | .cut => pure ()
        | _ => throw (IO.userError "handoff ffi spsc: cancel did not report cut")
        if !(← Runtime.LaneHandoff.SpscRing.isCancelled ring) then
          throw (IO.userError "handoff ffi spsc: cancel did not set isCancelled")
      if tail == "drain" || tail == "close" || tail == "cancel" then
        match ← Runtime.LaneHandoff.SpscConsumer.drain (α := Nat) cons 102 with
        | .drained items =>
          let newTaken ← verifyExpectedList items 0 op taken
          taken := newTaken
        | .wrongOwner => throw (IO.userError "handoff ffi spsc: drain returned wrongOwner")
      while taken < burst do
        takeExpectValue cons (handoffValue 0 op taken)
        taken := taken + 1
      if tail == "close" || tail == "cancel" then
        let ph ← spscPhaseText ring
        if ph != "closed" then
          throw (IO.userError s!"handoff ffi spsc: terminal phase {ph}, expected closed")
      if taken != burst || offered != burst then
        throw (IO.userError s!"handoff ffi spsc: offered {offered}/taken {taken}, expected {burst}")
      let tOp1 ← IO.monoNanosNow
      samples := (tOp1 - tOp0) :: samples
    let _ := mutableRing
    pure ()
  | "mpsc" =>
    let mutableQ ← if tail == "close" then pure none else pure (some (← Runtime.LaneHandoff.Mpsc.new cap cap))
    for op in [0:n] do
      let q ←
        if tail == "close" then Runtime.LaneHandoff.Mpsc.new cap cap
        else match mutableQ with
          | some q => pure q
          | none => setupError "handoff: missing mpsc queue"
      let tOp0 ← IO.monoNanosNow
      let mut offered := 0
      let mut taken := 0
      while offered < burst do
        let v := handoffValue 0 op offered
        match ← Runtime.LaneHandoff.Mpsc.tryOffer q v with
        | .accepted => offered := offered + 1
        | .full =>
          let maxTake := burst - taken
          match ← Runtime.LaneHandoff.Mpsc.takeDataBatch (α := Nat) q maxTake with
          | .batch items =>
            let newTaken ← verifyExpectedList items 0 op taken
            let _ ← Runtime.LaneHandoff.Mpsc.settleInFlight q items.length
            taken := newTaken
          | .empty => throw (IO.userError "handoff ffi mpsc: full offer followed by empty batch")
          | .closed => throw (IO.userError "handoff ffi mpsc: take returned closed")
        | .closed => throw (IO.userError "handoff ffi mpsc: offer returned closed")
      while taken < burst do
        let maxTake := burst - taken
        match ← Runtime.LaneHandoff.Mpsc.takeDataBatch (α := Nat) q maxTake with
        | .batch items =>
          let newTaken ← verifyExpectedList items 0 op taken
          let _ ← Runtime.LaneHandoff.Mpsc.settleInFlight q items.length
          taken := newTaken
        | .empty => throw (IO.userError "handoff ffi mpsc: take returned empty before burst drained")
        | .closed => throw (IO.userError "handoff ffi mpsc: take returned closed")
      if tail == "close" then
        Runtime.LaneHandoff.Mpsc.sealData q
        Runtime.LaneHandoff.Mpsc.sealControl q
        let mut done := false
        while !done do
          match ← Runtime.LaneHandoff.Mpsc.takeDataBatch (α := Nat) q (burst - taken) with
          | .batch items =>
            let newTaken ← verifyExpectedList items 0 op taken
            let _ ← Runtime.LaneHandoff.Mpsc.settleInFlight q items.length
            taken := newTaken
          | .empty => done := true
          | .closed => done := true
        match ← Runtime.LaneHandoff.Mpsc.finish q with
        | .settled => pure ()
        | .notSealed => throw (IO.userError "handoff ffi mpsc: finish reported notSealed")
        | .blocked => throw (IO.userError "handoff ffi mpsc: finish reported blocked")
      if taken != burst || offered != burst then
        throw (IO.userError s!"handoff ffi mpsc: offered {offered}/taken {taken}, expected {burst}")
      let tOp1 ← IO.monoNanosNow
      samples := (tOp1 - tOp0) :: samples
    let _ := mutableQ
    pure ()
  | "channel" =>
    let mutableCh ← if tail == "close" then pure none else pure (some (← Task.Sync.Channel.new Nat cap))
    for op in [0:n] do
      let ch ←
        if tail == "close" then Task.Sync.Channel.new Nat cap
        else match mutableCh with
        | some ch => pure ch
        | none => setupError "handoff: missing channel"
      let tOp0 ← IO.monoNanosNow
      let mut offered := 0
      let mut taken := 0
      while offered < burst do
        let v := handoffValue 0 op offered
        match ← Task.Sync.Channel.trySend ch v noPush with
        | .sent => offered := offered + 1
        | .full =>
          match ← Task.Sync.Channel.tryRecv ch noPush with
          | .value got =>
            let expected := handoffValue 0 op taken
            if got != expected then
              throw (IO.userError s!"handoff ffi channel: got {got}, expected {expected}")
            taken := taken + 1
          | .empty => throw (IO.userError "handoff ffi channel: full send followed by empty recv")
          | .closed => throw (IO.userError "handoff ffi channel: recv returned closed")
        | .closed => throw (IO.userError "handoff ffi channel: send returned closed")
      if tail == "close" then
        Task.Sync.Channel.close ch
      while taken < burst do
        match ← Task.Sync.Channel.tryRecv ch noPush with
        | .value got =>
          let expected := handoffValue 0 op taken
          if got != expected then
            throw (IO.userError s!"handoff ffi channel: got {got}, expected {expected}")
          taken := taken + 1
        | .empty =>
          if tail == "close" then
            throw (IO.userError "handoff ffi channel: closed channel reported empty")
          else
            throw (IO.userError "handoff ffi channel: recv returned empty before burst drained")
        | .closed =>
          if tail == "close" then throw (IO.userError "handoff ffi channel: recv closed before values drained")
          else throw (IO.userError "handoff ffi channel: recv returned closed")
      if tail == "close" then
        match ← Task.Sync.Channel.tryRecv ch noPush with
        | .closed => pure ()
        | _ => throw (IO.userError "handoff ffi channel: channel did not observe terminal closed")
      if taken != burst || offered != burst then
        throw (IO.userError s!"handoff ffi channel: offered {offered}/taken {taken}, expected {burst}")
      let tOp1 ← IO.monoNanosNow
      samples := (tOp1 - tOp0) :: samples
    let _ := mutableCh
    pure ()
  | _ => setupError s!"handoff ffi: arm '{arm}' is not supported"
  let t1 ← IO.monoNanosNow
  if samples.length != n then
    throw (IO.userError s!"handoff ffi: collected {samples.length} samples, expected {n}")
  return { wallNs := t1 - t0,
           fields := handoffRecordFields 1 1 cap burst total total arm "ffi" "none" tail samples }


private def verifyHandoffItem (stream op item v : Nat) (what : String) : IO Unit := do
  let expected := handoffValue stream op item
  if v != expected then
    throw (IO.userError s!"{what}: stream {stream} op {op} item {item}: got {v}, expected {expected}")

private def channelOwnerProg (ch : Task.Sync.Channel Nat) (stream share burst : Nat)
    (acks : Array (Task.Join Unit)) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error Unit := do
  for op in [0:share] do
    for item in [0:burst] do
      let r ← eAsync (Task.Sync.Channel.recv ch)
      match r with
      | .value v => eIO (verifyHandoffItem stream op item v "handoff channel")
      | .empty => throw (.userError "handoff channel: recv returned empty")
      | .closed => throw (.userError "handoff channel: recv returned closed")
    let ack ← getJoinE acks op "channel ack"
    eIO (Task.Join.resolve ack pushShared ())

private def mpscOwnerProg (q : Runtime.LaneHandoff.Mpsc) (stream share burst : Nat)
    (acks : Array (Task.Join Unit)) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error Unit := do
  for op in [0:share] do
    let mut taken := 0
    while taken < burst do
      let ready ← eAsync (Runtime.LaneHandoff.Mpsc.awaitOwner q)
      match ready with
      | .work =>
        let outcome ← eIO (Runtime.LaneHandoff.Mpsc.takeDataBatch (α := Nat) q (burst - taken))
        match outcome with
        | .batch items =>
          if items.isEmpty then
            throw (.userError "handoff mpsc: takeDataBatch returned an empty batch")
          for v in items do
            if taken >= burst then
              throw (.userError "handoff mpsc: owner received more items than burst")
            eIO (verifyHandoffItem stream op taken v "handoff mpsc")
            taken := taken + 1
          let _ ← monadLift (Runtime.LaneHandoff.Mpsc.settleInFlight q items.length)
          pure ()
        | .empty => pure ()
        | .closed => throw (.userError "handoff mpsc: takeDataBatch returned closed")
      | .sealed => throw (.userError "handoff mpsc: awaitOwner reported sealed")
      | .closed => throw (.userError "handoff mpsc: awaitOwner reported closed")
    let ack ← getJoinE acks op "mpsc ack"
    eIO (Task.Join.resolve ack pushShared ())

private def captureOwnerPushE (pushRef : Std.Mutex (Option (Task.Item → BaseIO Unit)))
    (readyJoin : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error Unit := do
  let push ← eAsync Task.Async.push
  eIO (pushRef.atomically do set (some push))
  eIO (Task.Join.resolve readyJoin pushShared ())

private def spscOwnerProg (ring : Runtime.LaneHandoff.SpscRing)
    (cons : Runtime.LaneHandoff.SpscConsumer) (ownerId : UInt64)
    (stream share burst : Nat) (passAcks acks : Array (Task.Join Unit))
    (passCount : Runtime.AtomicUInt64)
    (wakeBox : Std.Mutex (Option (Task.Join Unit)))
    (pushRef : Std.Mutex (Option (Task.Item → BaseIO Unit)))
    (readyJoin : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit)
    (drainMode : Bool) (expectedTid? : Option Nat) : Task.EAsync IO.Error Unit := do
  match expectedTid? with
  | some expected =>
    let tid := (← eIO (IO.getTID : IO UInt64)).toNat
    if tid != expected then
      throw (.userError s!"handoff spsc: owner ran on tid {tid}, expected external tid {expected}")
  | none => pure ()
  captureOwnerPushE pushRef readyJoin pushShared
  let mut passIdx := 0
  for op in [0:share] do
    let mut taken := 0
    while taken < burst do
      let mut gotWork := false
      while !gotWork do
        let wakeJoin ← eIO (Task.Join.new (α := Unit))
        eIO (wakeBox.atomically do set (some wakeJoin))
        let arm ← monadLift (Runtime.LaneHandoff.SpscConsumer.arm cons ownerId)
        match arm with
        | .armed =>
          let _ ← awaitJoinE wakeJoin
          eIO (wakeBox.atomically do set (none : Option (Task.Join Unit)))
          let queued ← monadLift (Runtime.LaneHandoff.SpscRing.queuedCount ring)
          if queued > 0 then
            gotWork := true
        | .drain =>
          eIO (wakeBox.atomically do set (none : Option (Task.Join Unit)))
          gotWork := true
        | .closed => throw (.userError "handoff spsc: consumer arm returned closed")
        | .wrongOwner => throw (.userError "handoff spsc: consumer arm returned wrongOwner")
        | .wakeFailed => throw (.userError "handoff spsc: consumer arm returned wakeFailed")
      if drainMode then
        match ← monadLift (Runtime.LaneHandoff.SpscConsumer.drain (α := Nat) cons ownerId) with
        | .drained items =>
          if items.isEmpty then
            throw (.userError "handoff spsc: drain returned no items after wake")
          for v in items do
            if taken >= burst then
              throw (.userError "handoff spsc: drain returned more items than burst")
            eIO (verifyHandoffItem stream op taken v "handoff spsc"
              )
            taken := taken + 1
        | .wrongOwner => throw (.userError "handoff spsc: drain returned wrongOwner")
      else do
        let mut go := true
        while go && taken < burst do
          match ← monadLift (Runtime.LaneHandoff.SpscConsumer.tryTake (α := Nat) cons ownerId) with
          | .item v =>
            eIO (verifyHandoffItem stream op taken v "handoff spsc")
            taken := taken + 1
          | .empty => go := false
          | .closed => throw (.userError "handoff spsc: tryTake returned closed")
          | .wrongOwner => throw (.userError "handoff spsc: tryTake returned wrongOwner")
      let passAck ← getJoinE passAcks passIdx "spsc passAck"
      eIO (Task.Join.resolve passAck pushShared ())
      monadLift (Runtime.AtomicUInt64.storeRelease passCount (UInt64.ofNat (passIdx + 1)))
      passIdx := passIdx + 1
    let ack ← getJoinE acks op "spsc ack"
    eIO (Task.Join.resolve ack pushShared ())

private def channelDrainOwnerProg (ch : Task.Sync.Channel Nat) (stream share burst : Nat)
    (signals pumpAcks acks : Array (Task.Join Unit))
    (pushRef : Std.Mutex (Option (Task.Item → BaseIO Unit)))
    (readyJoin : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error Unit := do
  captureOwnerPushE pushRef readyJoin pushShared
  let mut pumpIdx := 0
  for op in [0:share] do
    let mut taken := 0
    while taken < burst do
      let sigJoin ← getJoinE signals pumpIdx "channel drain signal"
      let _ ← awaitJoinE sigJoin
      let mut go := true
      while go && taken < burst do
        match ← eIO (Task.Sync.Channel.tryRecv ch pushShared) with
        | .value v =>
          eIO (verifyHandoffItem stream op taken v "handoff channel drain")
          taken := taken + 1
        | .empty => go := false
        | .closed => throw (.userError "handoff channel drain: tryRecv returned closed")
      let pumpAck ← getJoinE pumpAcks pumpIdx "channel drain pumpAck"
      eIO (Task.Join.resolve pumpAck pushShared ())
      pumpIdx := pumpIdx + 1
    let ack ← getJoinE acks op "channel drain ack"
    eIO (Task.Join.resolve ack pushShared ())

private def channelProducerProg (ch : Task.Sync.Channel Nat) (stream share burst : Nat)
    (acks : Array (Task.Join Unit)) (ready done start : Task.Join Unit)
    (pushShared : Task.Item → BaseIO Unit) : Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let mut samples : List Nat := []
  let mut dispatched := 0
  for op in [0:share] do
    let t0 ← eIO IO.monoNanosNow
    for item in [0:burst] do
      let v := handoffValue stream op item
      let r ← eAsync (Task.Sync.Channel.send ch v)
      match r with
      | .sent => pure ()
      | .full => throw (.userError "handoff channel: send returned full")
      | .closed => throw (.userError "handoff channel: send returned closed")
    let ack ← getJoinE acks op "channel ack"
    let _ ← awaitJoinE ack
    let t1 ← eIO IO.monoNanosNow
    dispatched := dispatched + burst
    samples := (t1 - t0) :: samples
  eIO (Task.Join.resolve done pushShared ())
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def mpscProducerProg (e : Runtime.Executor 256) (contentionPinned : Bool)
    (contentionExt? : Option Runtime.ExternalWorker) (q : Runtime.LaneHandoff.Mpsc)
    (stream share burst : Nat)
    (acks : Array (Task.Join Unit)) (ready done start : Task.Join Unit)
    (pushShared : Task.Item → BaseIO Unit) : Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let mut samples : List Nat := []
  let mut dispatched := 0
  for op in [0:share] do
    let t0 ← eIO IO.monoNanosNow
    pushContentionE e contentionPinned contentionExt?
    for item in [0:burst] do
      let v := handoffValue stream op item
      let r ← eAsync (Runtime.LaneHandoff.Mpsc.offer q v)
      match r with
      | .accepted => pure ()
      | .full => throw (.userError "handoff mpsc: offer returned full")
      | .closed => throw (.userError "handoff mpsc: offer returned closed")
    let ack ← getJoinE acks op "mpsc ack"
    let _ ← awaitJoinE ack
    let t1 ← eIO IO.monoNanosNow
    dispatched := dispatched + burst
    samples := (t1 - t0) :: samples
  eIO (Task.Join.resolve done pushShared ())
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def checkSpscWake (d : Runtime.LaneHandoff.SpscWakeDispatch) :
    Task.EAsync IO.Error Unit :=
  match d with
  | .noWake => pure ()
  | .ownerAccepted => pure ()
  | .ownerRefused => throw (.userError "handoff spsc: owner push refused")
  | .noOwnerRoute => throw (.userError "handoff spsc: owner route missing")
  | .wrongOwner => throw (.userError "handoff spsc: deliverWake returned wrongOwner")
  | .wakeFailed => throw (.userError "handoff spsc: doorbell wake failed")

private def deliverSpscWakeE (cons : Runtime.LaneHandoff.SpscConsumer) (ownerId : UInt64)
    (target : Runtime.LaneHandoff.WakeTarget)
    (wakeBox : Std.Mutex (Option (Task.Join Unit)))
    (ownerPush : Task.Item → BaseIO Unit) : Task.EAsync IO.Error Unit := do
  let item := Task.Item.ofAction do
    match ← wakeBox.atomically do
      let pending ← get
      set (none : Option (Task.Join Unit))
      return pending
    with
    | some wakeJoin => Task.Join.resolve wakeJoin ownerPush ()
    | none => pure ()
  let wakeResult ← monadLift
    (Runtime.LaneHandoff.SpscConsumer.deliverWake cons ownerId target item)
  checkSpscWake wakeResult

private def checkAdmission (what : String) (a : Sched.Executor.PinnedAdmission) :
    Task.EAsync IO.Error Unit :=
  match a with
  | .accepted => pure ()
  | .refused => throw (.userError s!"{what}: owner push refused")

private def spscProducerProg (e : Runtime.Executor 256) (contentionPinned : Bool)
    (contentionExt? : Option Runtime.ExternalWorker)
    (prod : Runtime.LaneHandoff.SpscProducer)
    (cons : Runtime.LaneHandoff.SpscConsumer) (ownerId : UInt64)
    (target : Runtime.LaneHandoff.WakeTarget) (stream share burst : Nat)
    (passAcks acks : Array (Task.Join Unit))
    (passCount : Runtime.AtomicUInt64)
    (wakeBox : Std.Mutex (Option (Task.Join Unit)))
    (pushRef : Std.Mutex (Option (Task.Item → BaseIO Unit)))
    (ready done start : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let pushOpt ← eIO (pushRef.atomically do return (← get))
  let ownerPush ← match pushOpt with
    | some push => pure push
    | none => throw (.userError "handoff spsc: owner push route not ready")
  let mut samples : List Nat := []
  let mut dispatched := 0
  for op in [0:share] do
    let t0 ← eIO IO.monoNanosNow
    pushContentionE e contentionPinned contentionExt?
    let mut offered := 0
    while offered < burst do
      let v := handoffValue stream op offered
      match ← monadLift (Runtime.LaneHandoff.SpscProducer.tryOffer prod 101 v) with
      | .accepted => offered := offered + 1
      | .full =>
        deliverSpscWakeE cons ownerId target wakeBox ownerPush
        let before := (← monadLift (Runtime.AtomicUInt64.loadAcquire passCount)).toNat
        match ← monadLift (Runtime.LaneHandoff.SpscProducer.tryOffer prod 101 v) with
        | .accepted => offered := offered + 1
        | .full =>
          let passAck ← getJoinE passAcks before "spsc passAck"
          let _ ← awaitJoinE passAck
        | .closed => throw (.userError "handoff spsc: offer returned closed")
        | .wrongOwner => throw (.userError "handoff spsc: offer returned wrongOwner")
        | .wakeFailed => throw (.userError "handoff spsc: offer returned wakeFailed")
      | .closed => throw (.userError "handoff spsc: offer returned closed")
      | .wrongOwner => throw (.userError "handoff spsc: offer returned wrongOwner")
      | .wakeFailed => throw (.userError "handoff spsc: offer returned wakeFailed")
    deliverSpscWakeE cons ownerId target wakeBox ownerPush
    let ack ← getJoinE acks op "spsc ack"
    let _ ← awaitJoinE ack
    let t1 ← eIO IO.monoNanosNow
    dispatched := dispatched + burst
    samples := (t1 - t0) :: samples
  eIO (Task.Join.resolve done pushShared ())
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def channelDrainProducerProg (ch : Task.Sync.Channel Nat)
    (target : Runtime.LaneHandoff.WakeTarget) (stream share burst : Nat)
    (signals pumpAcks acks : Array (Task.Join Unit))
    (pushRef : Std.Mutex (Option (Task.Item → BaseIO Unit)))
    (ready done start : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let pushOpt ← eIO (pushRef.atomically do return (← get))
  let ownerPush ← match pushOpt with
    | some push => pure push
    | none => throw (.userError "handoff channel drain: owner push route not ready")
  let targetPush ← match target.ownerPush with
    | some push => pure push
    | none => throw (.userError "handoff channel drain: wake target has no owner push")
  let mut samples : List Nat := []
  let mut dispatched := 0
  let mut pumpIdx := 0
  for op in [0:share] do
    let t0 ← eIO IO.monoNanosNow
    let mut offered := 0
    while offered < burst do
      let v := handoffValue stream op offered
      match ← eIO (Task.Sync.Channel.trySend ch v pushShared) with
      | .sent => offered := offered + 1
      | .full =>
        let sigJoin ← getJoinE signals pumpIdx "channel drain signal"
        let pumpAck ← getJoinE pumpAcks pumpIdx "channel drain pumpAck"
        let item := Task.Item.ofAction (Task.Join.resolve sigJoin ownerPush ())
        let adm ← monadLift (targetPush item)
        let _ ← checkAdmission "handoff channel drain" adm
        let _ ← awaitJoinE pumpAck
        pumpIdx := pumpIdx + 1
      | .closed => throw (.userError "handoff channel drain: send returned closed")
    do
      let sigJoin ← getJoinE signals pumpIdx "channel drain signal"
      let pumpAck ← getJoinE pumpAcks pumpIdx "channel drain pumpAck"
      let item := Task.Item.ofAction (Task.Join.resolve sigJoin ownerPush ())
      let adm ← monadLift (targetPush item)
      let _ ← checkAdmission "handoff channel drain" adm
      let _ ← awaitJoinE pumpAck
      pumpIdx := pumpIdx + 1
    let ack ← getJoinE acks op "channel drain ack"
    let _ ← awaitJoinE ack
    let t1 ← eIO IO.monoNanosNow
    dispatched := dispatched + burst
    samples := (t1 - t0) :: samples
  eIO (Task.Join.resolve done pushShared ())
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private structure HandoffGates where
  ready : Array (Task.Join Unit)
  done  : Array (Task.Join Unit)
  start : Task.Join Unit

private def makeHandoffGates (streams : Nat) : Task.EAsync IO.Error HandoffGates := do
  let ready ← newJoinArrayE streams
  let done ← newJoinArrayE streams
  let start ← eIO (Task.Join.new (α := Unit))
  pure { ready := ready, done := done, start := start }

private def awaitHandoffStreams (handles : Array (Task.Task (Except IO.Error StreamResult))) :
    Task.EAsync IO.Error (Nat × Nat × List Nat) := do
  let mut dispatched := 0
  let mut completed := 0
  let mut samples : List Nat := []
  for h in handles do
    let r ← eAsync (Task.Async.await h)
    match r with
    | .error err => throw err
    | .ok res =>
      dispatched := dispatched + res.dispatched
      completed := completed + res.completed
      samples := samples ++ res.samples
  pure (dispatched, completed, samples)

private def ownerTargetE (e : Runtime.Executor 256) (wake : String) (worker : Nat)
    (extTarget? : Option Runtime.LaneHandoff.WakeTarget) :
    Task.EAsync IO.Error (Runtime.LaneHandoff.WakeTarget × Option Runtime.WakeRegistration) := do
  match wake with
  | "external" =>
    match extTarget? with
    | some t => pure (t, none)
    | none => throw (.userError "handoff: external wake target missing")
  | _ =>
    let sw ← eIO (Runtime.SharedWake.new e worker)
    match ← eIO (Runtime.SharedWake.attach sw) with
    | .attached reg =>
      pure (Runtime.WakeRegistration.target reg, some reg)
    | .refused _ => throw (.userError "handoff: SharedWake.attach refused")

private def spawnOwnerE (e : Runtime.Executor 256) (wake : String) (worker : Nat)
    (extWorker? : Option Runtime.ExternalWorker) (prog : Task.EAsync IO.Error Unit) :
    Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  match wake with
  | "external" =>
    match extWorker? with
    | some w => spawnExternal w prog
    | none => throw (.userError "handoff: external worker missing")
  | _ => spawnOnWorker e worker prog

private def closeRegsE (regs : Array Runtime.WakeRegistration) : Task.EAsync IO.Error Unit := do
  for reg in regs do
    eIO (Runtime.WakeRegistration.close reg)

private def handoffOwnedSpsc (e : Runtime.Executor 256) (wake : String) (workers : Nat)
    (extWorker? : Option Runtime.ExternalWorker)
    (extTarget? : Option Runtime.LaneHandoff.WakeTarget)
    (extTid? : Option Nat)
    (n streamsCount cap burst : Nat) (tail : String)
    (ownerWorker? : Option Nat) (contentionPinned : Bool)
    (contentionExt? : Option Runtime.ExternalWorker)
    (matrixMeta? : Option (String × String × Nat)) :
    Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let gates ← makeHandoffGates streamsCount
  let drainMode := tail == "drain"
  let mut regs : Array Runtime.WakeRegistration := #[]
  let mut ownerHandles : Array (Task.Task (Except IO.Error Unit)) := #[]
  let mut readyJoins : Array (Task.Join Unit) := #[]
  let mut prodArray : Array Runtime.LaneHandoff.SpscProducer := #[]
  let mut consArray : Array Runtime.LaneHandoff.SpscConsumer := #[]
  let mut targetArray : Array Runtime.LaneHandoff.WakeTarget := #[]
  let mut ackArrays : Array (Array (Task.Join Unit)) := #[]
  let mut passAckArrays : Array (Array (Task.Join Unit)) := #[]
  let mut passCounts : Array Runtime.AtomicUInt64 := #[]
  let mut wakeBoxes : Array (Std.Mutex (Option (Task.Join Unit))) := #[]
  let mut pushRefs : Array (Std.Mutex (Option (Task.Item → BaseIO Unit))) := #[]
  for s in [0:streamsCount] do
    let share := n / streamsCount + (if s < n % streamsCount then 1 else 0)
    let worker := match ownerWorker? with
      | some w => w
      | none => if workers == 0 then 0 else s % workers
    let (target, reg?) ← ownerTargetE e wake worker extTarget?
    match reg? with
    | some reg => regs := regs.push reg
    | none => pure ()
    let (ring, prod, cons) ← eIO (attachRing cap)
    let acks ← newJoinArrayE share
    let maxPasses := share * burst + 8
    let passAcks ← newJoinArrayE maxPasses
    let passCount ← eIO (Runtime.AtomicUInt64.new 0)
    let wakeBox ← eIO (Std.Mutex.new (none : Option (Task.Join Unit)))
    let readyJoin ← eIO (Task.Join.new (α := Unit))
    let pushRef ← eIO (Std.Mutex.new (none : Option (Task.Item → BaseIO Unit)))
    let ownerProg := spscOwnerProg ring cons 102 s share burst passAcks acks passCount
      wakeBox pushRef readyJoin pushShared drainMode
      (if wake == "external" then extTid? else none)
    let h ← spawnOwnerE e wake worker extWorker? ownerProg
    ownerHandles := ownerHandles.push h
    readyJoins := readyJoins.push readyJoin
    prodArray := prodArray.push prod
    consArray := consArray.push cons
    targetArray := targetArray.push target
    ackArrays := ackArrays.push acks
    passAckArrays := passAckArrays.push passAcks
    passCounts := passCounts.push passCount
    wakeBoxes := wakeBoxes.push wakeBox
    pushRefs := pushRefs.push pushRef
  for j in readyJoins do
    let _ ← awaitJoinE j
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:streamsCount] do
    let share := n / streamsCount + (if s < n % streamsCount then 1 else 0)
    let prod ← match prodArray[s]? with | some x => pure x | none => throw (.userError "spsc prod index")
    let cons ← match consArray[s]? with | some x => pure x | none => throw (.userError "spsc cons index")
    let target ← match targetArray[s]? with | some x => pure x | none => throw (.userError "spsc target index")
    let acks ← match ackArrays[s]? with | some x => pure x | none => throw (.userError "spsc ack index")
    let passAcks ← match passAckArrays[s]? with | some x => pure x | none => throw (.userError "spsc passAck index")
    let passCount ← match passCounts[s]? with | some x => pure x | none => throw (.userError "spsc passCount index")
    let wakeBox ← match wakeBoxes[s]? with | some x => pure x | none => throw (.userError "spsc wakeBox index")
    let pushRef ← match pushRefs[s]? with | some x => pure x | none => throw (.userError "spsc pushRef index")
    let ready ← getJoinE gates.ready s "spsc ready"
    let done ← getJoinE gates.done s "spsc done"
    let streamProg := spscProducerProg e contentionPinned contentionExt? prod cons 102 target
      s share burst passAcks acks passCount wakeBox pushRef ready done gates.start pushShared
    let h ← eIO (Runtime.spawnShared e streamProg)
    handles := handles.push h
  for j in gates.ready do
    let _ ← awaitJoinE j
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE gates.start pushShared ()
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  for h in ownerHandles do
    match ← eAsync (Task.Async.await h) with
    | .error err => throw err
    | .ok () => pure ()
  closeRegsE regs
  if dispatched != n * burst then
    throw (.userError s!"handoff-dispatch spsc: dispatched {dispatched}, expected {n * burst}")
  if completed != n * burst then
    throw (.userError s!"handoff-dispatch spsc: completed {completed}, expected {n * burst}")
  if samples.length != n then
    throw (.userError s!"handoff-dispatch spsc: collected {samples.length} samples, expected {n}")
  let fields ← match matrixMeta? with
    | some (route, handoff, contention) =>
      pure (matrixRecordFields workers streamsCount cap burst dispatched completed
        route handoff contention tail samples)
    | none =>
      pure (handoffRecordFields workers streamsCount cap burst dispatched completed
        "spsc" "public" wake tail samples)
  return { wallNs := t1 - t0, fields := fields }

private def handoffOwnedMpsc (e : Runtime.Executor 256) (wake : String) (workers : Nat)
    (extWorker? : Option Runtime.ExternalWorker)
    (extTarget? : Option Runtime.LaneHandoff.WakeTarget)
    (n streamsCount cap burst : Nat) (tail : String)
    (ownerWorker? : Option Nat) (contentionPinned : Bool)
    (contentionExt? : Option Runtime.ExternalWorker)
    (matrixMeta? : Option (String × String × Nat)) :
    Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let gates ← makeHandoffGates streamsCount
  let mut regs : Array Runtime.WakeRegistration := #[]
  let mut ownerHandles : Array (Task.Task (Except IO.Error Unit)) := #[]
  let mut qArray : Array Runtime.LaneHandoff.Mpsc := #[]
  let mut ackArrays : Array (Array (Task.Join Unit)) := #[]
  for s in [0:streamsCount] do
    let share := n / streamsCount + (if s < n % streamsCount then 1 else 0)
    let worker := match ownerWorker? with
      | some w => w
      | none => if workers == 0 then 0 else s % workers
    let (target, reg?) ← ownerTargetE e wake worker extTarget?
    match reg? with
    | some reg => regs := regs.push reg
    | none => pure ()
    let q ← eIO (Runtime.LaneHandoff.Mpsc.new cap cap)
    eIO (Runtime.LaneHandoff.Mpsc.attachOwner q target)
    let acks ← newJoinArrayE share
    let ownerProg := mpscOwnerProg q s share burst acks pushShared
    let h ← spawnOwnerE e wake worker extWorker? ownerProg
    ownerHandles := ownerHandles.push h
    qArray := qArray.push q
    ackArrays := ackArrays.push acks
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:streamsCount] do
    let share := n / streamsCount + (if s < n % streamsCount then 1 else 0)
    let q ← match qArray[s]? with | some x => pure x | none => throw (.userError "mpsc q index")
    let acks ← match ackArrays[s]? with | some x => pure x | none => throw (.userError "mpsc ack index")
    let ready ← getJoinE gates.ready s "mpsc ready"
    let done ← getJoinE gates.done s "mpsc done"
    let streamProg := mpscProducerProg e contentionPinned contentionExt? q s share burst
      acks ready done gates.start pushShared
    let h ← eIO (Runtime.spawnShared e streamProg)
    handles := handles.push h
  for j in gates.ready do
    let _ ← awaitJoinE j
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE gates.start pushShared ()
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  for h in ownerHandles do
    match ← eAsync (Task.Async.await h) with
    | .error err => throw err
    | .ok () => pure ()
  closeRegsE regs
  if dispatched != n * burst || completed != n * burst then
    throw (.userError s!"handoff-dispatch mpsc: dispatched {dispatched}/completed {completed}, expected {n * burst}")
  if samples.length != n then
    throw (.userError s!"handoff-dispatch mpsc: collected {samples.length} samples, expected {n}")
  let fields ← match matrixMeta? with
    | some (route, handoff, contention) =>
      pure (matrixRecordFields workers streamsCount cap burst dispatched completed
        route handoff contention tail samples)
    | none =>
      pure (handoffRecordFields workers streamsCount cap burst dispatched completed
        "mpsc" "public" wake tail samples)
  return { wallNs := t1 - t0, fields := fields }

private def handoffOwnedChannel (e : Runtime.Executor 256) (wake : String) (workers : Nat)
    (extWorker? : Option Runtime.ExternalWorker)
    (extTarget? : Option Runtime.LaneHandoff.WakeTarget)
    (n streamsCount cap burst : Nat) (tail : String) :
    Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let gates ← makeHandoffGates streamsCount
  let drainMode := tail == "drain"
  let mut regs : Array Runtime.WakeRegistration := #[]
  let mut ownerHandles : Array (Task.Task (Except IO.Error Unit)) := #[]
  let mut readyJoins : Array (Task.Join Unit) := #[]
  let mut chArray : Array (Task.Sync.Channel Nat) := #[]
  let mut targetArray : Array Runtime.LaneHandoff.WakeTarget := #[]
  let mut ackArrays : Array (Array (Task.Join Unit)) := #[]
  let mut signalArrays : Array (Array (Task.Join Unit)) := #[]
  let mut pumpAckArrays : Array (Array (Task.Join Unit)) := #[]
  let mut pushRefs : Array (Std.Mutex (Option (Task.Item → BaseIO Unit))) := #[]
  for s in [0:streamsCount] do
    let share := n / streamsCount + (if s < n % streamsCount then 1 else 0)
    let worker := if workers == 0 then 0 else s % workers
    let (target, reg?) ← ownerTargetE e wake worker extTarget?
    match reg? with
    | some reg => regs := regs.push reg
    | none => pure ()
    let ch ← eIO (Task.Sync.Channel.new Nat cap)
    let acks ← newJoinArrayE share
    if drainMode then
      let maxPumps := share * (burst + 1) + 8
      let signals ← newJoinArrayE maxPumps
      let pumpAcks ← newJoinArrayE maxPumps
      let readyJoin ← eIO (Task.Join.new (α := Unit))
      let pushRef ← eIO (Std.Mutex.new (none : Option (Task.Item → BaseIO Unit)))
      let ownerProg := channelDrainOwnerProg ch s share burst signals pumpAcks acks
        pushRef readyJoin pushShared
      let h ← spawnOwnerE e wake worker extWorker? ownerProg
      ownerHandles := ownerHandles.push h
      readyJoins := readyJoins.push readyJoin
      signalArrays := signalArrays.push signals
      pumpAckArrays := pumpAckArrays.push pumpAcks
      pushRefs := pushRefs.push pushRef
    else
      let readyJoin ← eIO (Task.Join.new (α := Unit))
      let ownerProg := channelOwnerProg ch s share burst acks pushShared
      let h ← spawnOwnerE e wake worker extWorker? ownerProg
      ownerHandles := ownerHandles.push h
      readyJoins := readyJoins.push readyJoin
      signalArrays := signalArrays.push (#[] : Array (Task.Join Unit))
      pumpAckArrays := pumpAckArrays.push (#[] : Array (Task.Join Unit))
      pushRefs := pushRefs.push (← eIO (Std.Mutex.new (none : Option (Task.Item → BaseIO Unit))))
    chArray := chArray.push ch
    targetArray := targetArray.push target
    ackArrays := ackArrays.push acks
  if drainMode then
    for j in readyJoins do
      let _ ← awaitJoinE j
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:streamsCount] do
    let share := n / streamsCount + (if s < n % streamsCount then 1 else 0)
    let ch ← match chArray[s]? with | some x => pure x | none => throw (.userError "channel index")
    let acks ← match ackArrays[s]? with | some x => pure x | none => throw (.userError "channel ack index")
    let ready ← getJoinE gates.ready s "channel ready"
    let done ← getJoinE gates.done s "channel done"
    let streamProg ←
      if drainMode then do
        let target ← match targetArray[s]? with | some x => pure x | none => throw (.userError "channel target index")
        let signals ← match signalArrays[s]? with | some x => pure x | none => throw (.userError "channel signal index")
        let pumpAcks ← match pumpAckArrays[s]? with | some x => pure x | none => throw (.userError "channel pumpAck index")
        let pushRef ← match pushRefs[s]? with | some x => pure x | none => throw (.userError "channel pushRef index")
        pure (channelDrainProducerProg ch target s share burst signals pumpAcks acks pushRef
          ready done gates.start pushShared)
      else
        pure (channelProducerProg ch s share burst acks ready done gates.start pushShared)
    let h ← eIO (Runtime.spawnShared e streamProg)
    handles := handles.push h
  for j in gates.ready do
    let _ ← awaitJoinE j
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE gates.start pushShared ()
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  for h in ownerHandles do
    match ← eAsync (Task.Async.await h) with
    | .error err => throw err
    | .ok () => pure ()
  closeRegsE regs
  if dispatched != n * burst || completed != n * burst then
    throw (.userError s!"handoff-dispatch channel: dispatched {dispatched}/completed {completed}, expected {n * burst}")
  if samples.length != n then
    throw (.userError s!"handoff-dispatch channel: collected {samples.length} samples, expected {n}")
  return { wallNs := t1 - t0,
           fields := handoffRecordFields workers streamsCount cap burst dispatched completed
             "channel" "public" wake tail samples }

private def withNativePollStaging (e : Runtime.Executor 256) (wake : String) (workers : Nat)
    (act : Task.EAsync IO.Error RunResult) : Task.EAsync IO.Error RunResult := do
  if wake != "native-poll" then
    act
  else do
    let hooks ← eIO Runtime.Hooks.new
    let pushShared := Runtime.sharedPush e
    let started ← newJoinArrayE workers
    let mut sigHandles : Array (Task.Task (Except IO.Error Unit)) := #[]
    for w in [0:workers] do
      let st ← getJoinE started w "native-poll signal started"
      let prog : Task.EAsync IO.Error Unit := do
        eIO (Task.Join.resolve st pushShared ())
        let _ ← eAsync (Runtime.Leaf.awaitSignal hooks .sigterm false)
        pure ()
      let h ← spawnOnWorker e w prog
      sigHandles := sigHandles.push h
    for j in started do
      let _ ← awaitJoinE j
    eIO (Sched.Executor.setCarrierWake e Runtime.wakeOwnerLoops)
    let res ← try
        let r ← act
        pure (Except.ok r)
      catch err => pure (Except.error err)
    for h in sigHandles do
      eIO (Task.Task.cancel h pushShared (.ok ()))
    for h in sigHandles do
      match ← eAsync (Task.Async.await h) with
      | .ok () => pure ()
      | .error _ => pure ()
    match res with
    | .ok r => pure r
    | .error err => throw err

private def handoffOwnedProgram (e : Runtime.Executor 256) (wake : String) (workers : Nat)
    (extWorker? : Option Runtime.ExternalWorker)
    (extTarget? : Option Runtime.LaneHandoff.WakeTarget)
    (extTid? : Option Nat)
    (opts : Options) : Task.EAsync IO.Error RunResult := do
  let n := opts.iterations
  let s := opts.streams
  let act := match opts.arm with
    | "spsc" =>
      handoffOwnedSpsc e wake workers extWorker? extTarget? extTid? n s opts.capacity opts.burst
        opts.tail none false none none
    | "mpsc" =>
      handoffOwnedMpsc e wake workers extWorker? extTarget? n s opts.capacity opts.burst opts.tail
        none false none none
    | "channel" =>
      handoffOwnedChannel e wake workers extWorker? extTarget? n s opts.capacity opts.burst opts.tail
    | _ => throw (.userError s!"handoff-dispatch: arm '{opts.arm}' is not handled on the public path")
  withNativePollStaging e wake workers act

private def freshExternalReg (wake : String) :
    Task.EAsync IO.Error (Option (Runtime.ExternalWorker × Runtime.WakeRegistration)) := do
  if wake == "external" then
    let ew ← eIO Runtime.ExternalWorker.new
    match ← eIO (Runtime.ExternalWorker.attachWake ew) with
    | .attached reg => pure (some (ew, reg))
    | .refused _ => throw (.userError "handoff: external attach refused")
  else
    pure none

private def teardownExternal (x? : Option (Runtime.ExternalWorker × Runtime.WakeRegistration)) :
    Task.EAsync IO.Error Unit := do
  match x? with
  | none => pure ()
  | some (ew, reg) =>
    eIO (Runtime.WakeRegistration.close reg)
    eIO (Runtime.ExternalWorker.shutdownAndWait ew)

private def lockstepStreamProg (e : Runtime.Executor 256) (contentionPinned contentionExternal : Bool)
    (wake arm tail : String) (stream share burst cap : Nat)
    (ready start : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let mut samples : List Nat := []
  let mut dispatched := 0
  for op in [0:share] do
    let ext? ← freshExternalReg wake
    match arm with
    | "spsc" => do
      let (ring, prod, cons) ← eIO (attachRing cap)
      let t0 ← eIO IO.monoNanosNow
      pushContentionE e contentionPinned
        (if contentionExternal then ext?.map (fun p => p.1) else none)
      let mut offered := 0
      let mut taken := 0
      while offered < burst do
        match ← monadLift
            (Runtime.LaneHandoff.SpscProducer.tryOffer prod 101 (handoffValue stream op offered)) with
        | .accepted => offered := offered + 1
        | .full =>
          eIO (takeExpectValue cons (handoffValue stream op taken))
          taken := taken + 1
        | .closed => throw (.userError "handoff spsc tail: offer returned closed")
        | .wrongOwner => throw (.userError "handoff spsc tail: offer returned wrongOwner")
        | .wakeFailed => throw (.userError "handoff spsc tail: offer returned wakeFailed")
      if tail == "cancel" then
        match ← monadLift (Runtime.LaneHandoff.SpscProducer.cancel prod 101) with
        | .cut => pure ()
        | _ => throw (.userError "handoff spsc tail: cancel did not report cut")
        unless ← monadLift (Runtime.LaneHandoff.SpscRing.isCancelled ring) do
          throw (.userError "handoff spsc tail: cancel did not set isCancelled")
      else
        match ← monadLift (Runtime.LaneHandoff.SpscProducer.close prod 101) with
        | .cut => pure ()
        | _ => throw (.userError "handoff spsc tail: close did not report cut")
      match ← monadLift (Runtime.LaneHandoff.SpscConsumer.drain (α := Nat) cons 102) with
      | .drained items =>
        let newTaken ← eIO (verifyExpectedList items stream op taken)
        taken := newTaken
      | .wrongOwner => throw (.userError "handoff spsc tail: drain returned wrongOwner")
      if taken != burst then
        throw (.userError s!"handoff spsc tail: drained {taken}, expected {burst}")
      let ph ← eIO (Runtime.LaneHandoff.SpscRing.closePhase ring)
      match ph with
      | .closed => pure ()
      | _ => throw (.userError "handoff spsc tail: terminal phase is not closed")
      let t1 ← eIO IO.monoNanosNow
      samples := (t1 - t0) :: samples
      dispatched := dispatched + burst
    | "mpsc" => do
      let q ← eIO (Runtime.LaneHandoff.Mpsc.new cap cap)
      let t0 ← eIO IO.monoNanosNow
      pushContentionE e contentionPinned
        (if contentionExternal then ext?.map (fun p => p.1) else none)
      let mut offered := 0
      let mut taken := 0
      while offered < burst do
        match ← monadLift (Runtime.LaneHandoff.Mpsc.tryOffer q (handoffValue stream op offered)) with
        | .accepted => offered := offered + 1
        | .full =>
          match ← eIO (Runtime.LaneHandoff.Mpsc.takeDataBatch (α := Nat) q (burst - taken)) with
          | .batch items =>
            let newTaken ← eIO (verifyExpectedList items stream op taken)
            let _ ← monadLift (Runtime.LaneHandoff.Mpsc.settleInFlight q items.length)
            taken := newTaken
          | .empty => throw (.userError "handoff mpsc tail: full offer followed by empty batch")
          | .closed => throw (.userError "handoff mpsc tail: take returned closed")
        | .closed => throw (.userError "handoff mpsc tail: offer returned closed")
      eIO (Runtime.LaneHandoff.Mpsc.sealData q)
      eIO (Runtime.LaneHandoff.Mpsc.sealControl q)
      let mut done := false
      while !done do
        match ← eIO (Runtime.LaneHandoff.Mpsc.takeDataBatch (α := Nat) q (burst - taken)) with
        | .batch items =>
          let newTaken ← eIO (verifyExpectedList items stream op taken)
          let _ ← monadLift (Runtime.LaneHandoff.Mpsc.settleInFlight q items.length)
          taken := newTaken
        | .empty => done := true
        | .closed => done := true
      if taken != burst then
        throw (.userError s!"handoff mpsc tail: drained {taken}, expected {burst}")
      match ← monadLift (Runtime.LaneHandoff.Mpsc.finish q) with
      | .settled => pure ()
      | .notSealed => throw (.userError "handoff mpsc tail: finish reported notSealed")
      | .blocked => throw (.userError "handoff mpsc tail: finish reported blocked")
      let t1 ← eIO IO.monoNanosNow
      samples := (t1 - t0) :: samples
      dispatched := dispatched + burst
    | "channel" => do
      let ch ← eIO (Task.Sync.Channel.new Nat cap)
      let t0 ← eIO IO.monoNanosNow
      pushContentionE e contentionPinned
        (if contentionExternal then ext?.map (fun p => p.1) else none)
      let mut offered := 0
      let mut taken := 0
      while offered < burst do
        match ← eIO (Task.Sync.Channel.trySend ch (handoffValue stream op offered) pushShared) with
        | .sent => offered := offered + 1
        | .full =>
          match ← eIO (Task.Sync.Channel.tryRecv ch pushShared) with
          | .value got =>
            let expected := handoffValue stream op taken
            if got != expected then
              throw (.userError s!"handoff channel tail: got {got}, expected {expected}")
            taken := taken + 1
          | .empty => throw (.userError "handoff channel tail: full send followed by empty recv")
          | .closed => throw (.userError "handoff channel tail: recv returned closed")
        | .closed => throw (.userError "handoff channel tail: send returned closed")
      eIO (Task.Sync.Channel.close ch)
      let mut closedSeen := false
      while taken < burst do
        match ← eIO (Task.Sync.Channel.tryRecv ch pushShared) with
        | .value got =>
          let expected := handoffValue stream op taken
          if got != expected then
            throw (.userError s!"handoff channel tail: got {got}, expected {expected}")
          taken := taken + 1
        | .empty => throw (.userError "handoff channel tail: closed channel reported empty")
        | .closed => closedSeen := true; break
      if !closedSeen then
        match ← eIO (Task.Sync.Channel.tryRecv ch pushShared) with
        | .closed => pure ()
        | _ => throw (.userError "handoff channel tail: channel did not observe terminal closed")
      if taken != burst then
        throw (.userError s!"handoff channel tail: drained {taken}, expected {burst}")
      let t1 ← eIO IO.monoNanosNow
      samples := (t1 - t0) :: samples
      dispatched := dispatched + burst
    | _ => throw (.userError s!"handoff tail: arm '{arm}' invalid")
    teardownExternal ext?
  return { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def homeStreamProg (e : Runtime.Executor 256) (stream share burst cap : Nat)
    (tailS : String)
    (ready start : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error StreamResult := do
  let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
    fun _ a => pure (Runtime.ParkedLane.Step.continue (a + 1))
  let mut samples : List Nat := []
  let mut dispatched := 0
  if tailS == "none" then
    let h ← eIO (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) cap)
    let lane ← Runtime.ParkedLane.attach h step
    eIO (Task.Join.resolve ready pushShared ())
    let _ ← awaitJoinE start
    for op in [0:share] do
      let t0 ← eIO IO.monoNanosNow
      let _ := e
      let mut tickets : List (Runtime.ParkedLane.Ticket Nat) := []
      for item in [0:burst] do
        match ← eAsync (Runtime.ParkedLane.Home.offer h (handoffValue stream op item)) with
        | .offered ticket => tickets := tickets ++ [ticket]
        | .closed => throw (.userError "handoff home: offer returned closed")
        | .full => throw (.userError "handoff home: offer returned full")
      let mut idx := 0
      for ticket in tickets do
        let v ← Runtime.ParkedLane.Ticket.await ticket
        let expected := handoffValue stream op idx + 1
        if v != expected then
          throw (.userError s!"handoff home: ticket value {v}, expected {expected}")
        idx := idx + 1
      let t1 ← eIO IO.monoNanosNow
      samples := (t1 - t0) :: samples
      dispatched := dispatched + burst
    eIO (Runtime.ParkedLane.Home.close h)
    match ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane) with
    | .closed => pure ()
    | .done _ => throw (.userError "handoff home: attached lane exited done")
    | .cancelled _ => throw (.userError "handoff home: attached lane exited cancelled")
    | .failed _ => throw (.userError "handoff home: attached lane exited failed")
  else
    eIO (Task.Join.resolve ready pushShared ())
    let _ ← awaitJoinE start
    for op in [0:share] do
      let h ← eIO (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) cap)
      let lane ← Runtime.ParkedLane.attach h step
      let t0 ← eIO IO.monoNanosNow
      let _ := e
      let mut tickets : List (Runtime.ParkedLane.Ticket Nat) := []
      for item in [0:burst] do
        match ← eAsync (Runtime.ParkedLane.Home.offer h (handoffValue stream op item)) with
        | .offered ticket => tickets := tickets ++ [ticket]
        | .closed => throw (.userError "handoff home close: offer returned closed")
        | .full => throw (.userError "handoff home close: offer returned full")
      eIO (Runtime.ParkedLane.Home.close h)
      let mut idx := 0
      for ticket in tickets do
        let v ← Runtime.ParkedLane.Ticket.await ticket
        let expected := handoffValue stream op idx + 1
        if v != expected then
          throw (.userError s!"handoff home close: ticket value {v}, expected {expected}")
        idx := idx + 1
      match ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane) with
      | .closed => pure ()
      | .done _ => throw (.userError "handoff home close: attached lane exited done")
      | .cancelled _ => throw (.userError "handoff home close: attached lane exited cancelled")
      | .failed _ => throw (.userError "handoff home close: attached lane exited failed")
      let t1 ← eIO IO.monoNanosNow
      samples := (t1 - t0) :: samples
      dispatched := dispatched + burst
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def handoffSimpleProgram (e : Runtime.Executor 256) (kind : String)
    (opts : Options) (workers : Nat) : Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let gates ← makeHandoffGates opts.streams
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:opts.streams] do
    let share := opts.iterations / opts.streams +
      (if s < opts.iterations % opts.streams then 1 else 0)
    let ready ← getJoinE gates.ready s "ready"
    let prog ←
      if kind == "home" then
        pure (homeStreamProg e s share opts.burst opts.capacity opts.tail
          ready gates.start pushShared)
      else
        pure (lockstepStreamProg e false false opts.wake opts.arm opts.tail s share opts.burst
          opts.capacity ready gates.start pushShared)
    let h ← eIO (Runtime.spawnShared e prog)
    handles := handles.push h
  for j in gates.ready do
    let _ ← awaitJoinE j
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE gates.start pushShared ()
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  if dispatched != opts.iterations * opts.burst || completed != opts.iterations * opts.burst then
    throw (.userError s!"handoff-dispatch {kind}: dispatched {dispatched}/completed {completed}, expected {opts.iterations * opts.burst}")
  if samples.length != opts.iterations then
    throw (.userError s!"handoff-dispatch {kind}: collected {samples.length} samples, expected {opts.iterations}")
  return { wallNs := t1 - t0,
           fields := handoffRecordFields workers opts.streams opts.capacity opts.burst
             dispatched completed opts.arm "public" opts.wake opts.tail samples }

private def externalWorkerTid (w : Runtime.ExternalWorker) : IO Nat := do
  let promise ← (IO.Promise.new : IO (IO.Promise Unit))
  let tidRef ← Std.Mutex.new (0 : Nat)
  let prog : Task.EAsync IO.Error Unit := do
    let tid := (← eIO (IO.getTID : IO UInt64)).toNat
    eIO (tidRef.atomically do set tid)
    monadLift (IO.Promise.resolve () promise : BaseIO Unit)
  let _ ← Runtime.ExternalWorker.spawn w prog
  let _ ← IO.wait (IO.Promise.result! promise)
  tidRef.atomically do return (← get)

private def runHandoffPublic (opts : Options) (workers : Nat) : IO RunResult := do
  let wake := opts.wake
  let e ← try Sched.Executor.new Task.Item 256 workers
    catch err => setupError s!"cannot create handoff-dispatch executor: {err}"
  if opts.arm == "home" then
    let (_, res) ← Runtime.runCarriers e workers (handoffSimpleProgram e "home" opts workers)
    match res with
    | .ok r => pure r
    | .error err => throw err
  else if opts.tail == "none" || opts.tail == "drain" then
    match wake with
    | "external" =>
      let ew ← try Runtime.ExternalWorker.new
        catch err => setupError s!"cannot create external worker: {err}"
      let reg ← try Runtime.ExternalWorker.attachWake ew
        catch err => setupError s!"cannot attach external wake: {err}"
      let regObj ← match reg with
        | .attached r => pure r
        | .refused _ =>
          Runtime.ExternalWorker.shutdownAndWait ew
          setupError "external wake attach refused"
      let target := Runtime.WakeRegistration.target regObj
      let extTid? ← if opts.arm == "spsc" then
          let tid ← try externalWorkerTid ew
            catch err =>
              try Runtime.WakeRegistration.close regObj catch _ => pure ()
              try Runtime.ExternalWorker.shutdownAndWait ew catch _ => pure ()
              throw err
          pure (some tid)
        else pure none
      let result ←
        try
          let (_, res) ← Runtime.runCarriers e workers
            (handoffOwnedProgram e wake workers (some ew) (some target) extTid? opts)
          pure res
        catch err => pure (Except.error err)
      try Runtime.WakeRegistration.close regObj catch _ => pure ()
      try Runtime.ExternalWorker.shutdownAndWait ew catch _ => pure ()
      match result with
      | .ok res => pure res
      | .error err => throw err
    | _ =>
      let (_, res) ← Runtime.runCarriers e workers
        (handoffOwnedProgram e wake workers none none none opts)
      match res with
      | .ok r => pure r
      | .error err => throw err
  else
    let (_, res) ← Runtime.runCarriers e workers (handoffSimpleProgram e "lockstep" opts workers)
    match res with
    | .ok r => pure r
    | .error err => throw err

private def matrixInlineStreamProg (e : Runtime.Executor 256) (handoff : String)
    (contention : Bool) (stream share burst : Nat)
    (ready start : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let mut samples : List Nat := []
  let mut dispatched := 0
  for op in [0:share] do
    let t0 ← eIO IO.monoNanosNow
    if contention then
      monadLift (e.pushPinnedRaw 0 (Task.Item.ofAction (spinWork 10000)))
    for item in [0:burst] do
      let v := handoffValue stream op item
      if handoff == "inline" then
        let reply := v + 1
        if reply != v + 1 then
          throw (.userError "handoff matrix inline: reply mismatch")
      else
        let handler : Task.EAsync IO.Error Nat := pure (v + 1)
        let h ← eIO (Runtime.spawnShared e handler)
        match ← eAsync (Task.Async.await h) with
        | .ok reply =>
          if reply != v + 1 then
            throw (.userError s!"handoff matrix shared: got {reply}, expected {v + 1}")
        | .error err => throw err
    let t1 ← eIO IO.monoNanosNow
    dispatched := dispatched + burst
    samples := (t1 - t0) :: samples
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def matrixPinnedSharedProgram (e : Runtime.Executor 256) (opts : Options)
    (workers : Nat) : Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let gates ← makeHandoffGates opts.streams
  let _ ← resolveJoinE gates.start pushShared ()
  let t0 ← eIO IO.monoNanosNow
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:opts.streams] do
    let share := opts.iterations / opts.streams +
      (if s < opts.iterations % opts.streams then 1 else 0)
    let ready ← getJoinE gates.ready s "matrix ready"
    let prog := matrixInlineStreamProg e opts.handoff (opts.contention == 1)
      s share opts.burst ready gates.start pushShared
    let h ← spawnOnWorker e 0 prog
    handles := handles.push h
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  if dispatched != opts.iterations * opts.burst || completed != opts.iterations * opts.burst then
    throw (.userError s!"handoff-matrix: dispatched {dispatched}/completed {completed}, expected {opts.iterations * opts.burst}")
  if samples.length != opts.iterations then
    throw (.userError s!"handoff-matrix: collected {samples.length} samples, expected {opts.iterations}")
  return { wallNs := t1 - t0,
           fields := matrixRecordFields workers opts.streams opts.capacity opts.burst
             dispatched completed opts.route opts.handoff opts.contention opts.tail samples }

private def matrixExternalInlineStreamProg (ew : Runtime.ExternalWorker) (extTid : Nat)
    (contention : Bool) (stream share burst : Nat)
    (ready start : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let mut samples : List Nat := []
  let mut dispatched := 0
  for op in [0:share] do
    let t0 ← eIO IO.monoNanosNow
    if contention then
      let spin : Task.EAsync IO.Error Unit := eIO (spinWork 10000)
      let _ ← eIO (Runtime.ExternalWorker.spawn ew spin)
    for item in [0:burst] do
      let v := handoffValue stream op item
      let handler : Task.EAsync IO.Error Nat := do
        let tid := (← eIO (IO.getTID : IO UInt64)).toNat
        if tid != extTid then
          throw (.userError s!"handoff external inline: handler ran on tid {tid}, expected {extTid}")
        pure (v + 1)
      let h ← eIO (Runtime.ExternalWorker.spawn ew handler)
      match ← eAsync (Task.Async.await h) with
      | .ok reply =>
        if reply != v + 1 then
          throw (.userError s!"handoff external inline: got {reply}, expected {v + 1}")
      | .error err => throw err
    let t1 ← eIO IO.monoNanosNow
    dispatched := dispatched + burst
    samples := (t1 - t0) :: samples
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def matrixExternalInlineProgram (e : Runtime.Executor 256)
    (ew : Runtime.ExternalWorker) (extTid : Nat) (opts : Options) (workers : Nat) :
    Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let gates ← makeHandoffGates opts.streams
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:opts.streams] do
    let share := opts.iterations / opts.streams +
      (if s < opts.iterations % opts.streams then 1 else 0)
    let ready ← getJoinE gates.ready s "matrix ready"
    let prog := matrixExternalInlineStreamProg ew extTid (opts.contention == 1)
      s share opts.burst ready gates.start pushShared
    let h ← eIO (Runtime.spawnShared e prog)
    handles := handles.push h
  for j in gates.ready do
    let _ ← awaitJoinE j
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE gates.start pushShared ()
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  if dispatched != opts.iterations * opts.burst || completed != opts.iterations * opts.burst then
    throw (.userError s!"handoff-matrix external inline: dispatched {dispatched}/completed {completed}, expected {opts.iterations * opts.burst}")
  if samples.length != opts.iterations then
    throw (.userError s!"handoff-matrix external inline: collected {samples.length} samples, expected {opts.iterations}")
  return { wallNs := t1 - t0,
           fields := matrixRecordFields workers opts.streams opts.capacity opts.burst
             dispatched completed opts.route opts.handoff opts.contention opts.tail samples }

private def setupHomesOnWorkerE (e : Runtime.Executor 256) (worker streams cap : Nat) :
    Task.EAsync IO.Error (Array (Runtime.ParkedLane.Home Nat Nat) ×
      Array (Runtime.ParkedLane.Lane Nat)) := do
  let homesRef ← eIO (Std.Mutex.new (#[] : Array (Runtime.ParkedLane.Home Nat Nat)))
  let lanesRef ← eIO (Std.Mutex.new (#[] : Array (Runtime.ParkedLane.Lane Nat)))
  let ready ← eIO (Task.Join.new (α := Unit))
  let pushShared := Runtime.sharedPush e
  let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
    fun _ a => pure (Runtime.ParkedLane.Step.continue (a + 1))
  let setup : Task.EAsync IO.Error Unit := do
    let mut hs := (#[] : Array (Runtime.ParkedLane.Home Nat Nat))
    let mut ls := (#[] : Array (Runtime.ParkedLane.Lane Nat))
    for _ in [0:streams] do
      let h ← eIO (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) cap)
      let lane ← Runtime.ParkedLane.attach h step
      hs := hs.push h
      ls := ls.push lane
    eIO (homesRef.atomically do set hs)
    eIO (lanesRef.atomically do set ls)
    eIO (Task.Join.resolve ready pushShared ())
  let _ ← spawnOnWorker e worker setup
  let _ ← awaitJoinE ready
  let hs ← eIO (homesRef.atomically do return (← get))
  let ls ← eIO (lanesRef.atomically do return (← get))
  pure (hs, ls)

private def attachHomeOnWorkerE (e : Runtime.Executor 256) (worker cap : Nat) :
    Task.EAsync IO.Error (Runtime.ParkedLane.Home Nat Nat × Runtime.ParkedLane.Lane Nat) := do
  let homeRef ← eIO (Std.Mutex.new (none : Option (Runtime.ParkedLane.Home Nat Nat)))
  let laneRef ← eIO (Std.Mutex.new (none : Option (Runtime.ParkedLane.Lane Nat)))
  let ready ← eIO (Task.Join.new (α := Unit))
  let pushShared := Runtime.sharedPush e
  let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
    fun _ a => pure (Runtime.ParkedLane.Step.continue (a + 1))
  let setup : Task.EAsync IO.Error Unit := do
    let h ← eIO (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) cap)
    let lane ← Runtime.ParkedLane.attach h step
    eIO (homeRef.atomically do set (some h))
    eIO (laneRef.atomically do set (some lane))
    eIO (Task.Join.resolve ready pushShared ())
  let _ ← spawnOnWorker e worker setup
  let _ ← awaitJoinE ready
  let h? ← eIO (homeRef.atomically do return (← get))
  let l? ← eIO (laneRef.atomically do return (← get))
  match h?, l? with
  | some h, some lane => pure (h, lane)
  | _, _ => throw (.userError "handoff matrix mailbox: worker attachment setup incomplete")

private def matrixMailboxNoneStreamProg (e : Runtime.Executor 256) (contention : Bool)
    (home : Runtime.ParkedLane.Home Nat Nat) (stream share burst : Nat)
    (ready start : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let mut samples : List Nat := []
  let mut dispatched := 0
  for op in [0:share] do
    let t0 ← eIO IO.monoNanosNow
    if contention then
      monadLift (e.pushPinnedRaw 0 (Task.Item.ofAction (spinWork 10000)))
    let mut tickets : List (Runtime.ParkedLane.Ticket Nat) := []
    for item in [0:burst] do
      match ← eAsync (Runtime.ParkedLane.Home.offer home (handoffValue stream op item)) with
      | .offered ticket => tickets := tickets ++ [ticket]
      | .closed => throw (.userError "handoff matrix mailbox: offer returned closed")
      | .full => throw (.userError "handoff matrix mailbox: offer returned full")
    let mut idx := 0
    for ticket in tickets do
      let v ← Runtime.ParkedLane.Ticket.await ticket
      let expected := handoffValue stream op idx + 1
      if v != expected then
        throw (.userError s!"handoff matrix mailbox: ticket value {v}, expected {expected}")
      idx := idx + 1
    let t1 ← eIO IO.monoNanosNow
    dispatched := dispatched + burst
    samples := (t1 - t0) :: samples
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def matrixMailboxNoneProgram (e : Runtime.Executor 256) (opts : Options)
    (workers : Nat) : Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let (hs, lanes) ← setupHomesOnWorkerE e 0 opts.streams opts.capacity
  let gates ← makeHandoffGates opts.streams
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:opts.streams] do
    let share := opts.iterations / opts.streams +
      (if s < opts.iterations % opts.streams then 1 else 0)
    let home ← match hs[s]? with | some h => pure h | none => throw (.userError "mailbox home index")
    let ready ← getJoinE gates.ready s "matrix ready"
    let prog := matrixMailboxNoneStreamProg e (opts.contention == 1) home s share opts.burst
      ready gates.start pushShared
    let h ← eIO (Runtime.spawnShared e prog)
    handles := handles.push h
  for j in gates.ready do
    let _ ← awaitJoinE j
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE gates.start pushShared ()
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  let mut idx := 0
  for home in hs do
    eIO (Runtime.ParkedLane.Home.close home)
    let lane ← match lanes[idx]? with | some l => pure l | none => throw (.userError "mailbox lane index")
    match ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane) with
    | .closed => pure ()
    | _ => throw (.userError "handoff matrix mailbox: attached lane did not exit closed")
    idx := idx + 1
  if dispatched != opts.iterations * opts.burst || completed != opts.iterations * opts.burst then
    throw (.userError s!"handoff-matrix mailbox: dispatched {dispatched}/completed {completed}, expected {opts.iterations * opts.burst}")
  if samples.length != opts.iterations then
    throw (.userError s!"handoff-matrix mailbox: collected {samples.length} samples, expected {opts.iterations}")
  return { wallNs := t1 - t0,
           fields := matrixRecordFields workers opts.streams opts.capacity opts.burst
             dispatched completed opts.route opts.handoff opts.contention opts.tail samples }

private def matrixMailboxCloseStreamProg (e : Runtime.Executor 256) (contention : Bool)
    (stream share burst cap : Nat)
    (ready start : Task.Join Unit) (pushShared : Task.Item → BaseIO Unit) :
    Task.EAsync IO.Error StreamResult := do
  eIO (Task.Join.resolve ready pushShared ())
  let _ ← awaitJoinE start
  let mut samples : List Nat := []
  let mut dispatched := 0
  for op in [0:share] do
    let (home, lane) ← attachHomeOnWorkerE e 0 cap
    let t0 ← eIO IO.monoNanosNow
    if contention then
      monadLift (e.pushPinnedRaw 0 (Task.Item.ofAction (spinWork 10000)))
    let mut tickets : List (Runtime.ParkedLane.Ticket Nat) := []
    for item in [0:burst] do
      match ← eAsync (Runtime.ParkedLane.Home.offer home (handoffValue stream op item)) with
      | .offered ticket => tickets := tickets ++ [ticket]
      | .closed => throw (.userError "handoff matrix mailbox close: offer returned closed")
      | .full => throw (.userError "handoff matrix mailbox close: offer returned full")
    eIO (Runtime.ParkedLane.Home.close home)
    let mut idx := 0
    for ticket in tickets do
      let v ← Runtime.ParkedLane.Ticket.await ticket
      let expected := handoffValue stream op idx + 1
      if v != expected then
        throw (.userError s!"handoff matrix mailbox close: ticket value {v}, expected {expected}")
      idx := idx + 1
    match ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane) with
    | .closed => pure ()
    | _ => throw (.userError "handoff matrix mailbox close: attached lane did not exit closed")
    let t1 ← eIO IO.monoNanosNow
    dispatched := dispatched + burst
    samples := (t1 - t0) :: samples
  pure { dispatched := dispatched, completed := dispatched, samples := samples.reverse }

private def matrixMailboxCloseProgram (e : Runtime.Executor 256) (opts : Options)
    (workers : Nat) : Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let gates ← makeHandoffGates opts.streams
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:opts.streams] do
    let share := opts.iterations / opts.streams +
      (if s < opts.iterations % opts.streams then 1 else 0)
    let ready ← getJoinE gates.ready s "matrix ready"
    let prog := matrixMailboxCloseStreamProg e (opts.contention == 1) s share opts.burst
      opts.capacity ready gates.start pushShared
    let h ← eIO (Runtime.spawnShared e prog)
    handles := handles.push h
  for j in gates.ready do
    let _ ← awaitJoinE j
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE gates.start pushShared ()
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  if dispatched != opts.iterations * opts.burst || completed != opts.iterations * opts.burst then
    throw (.userError s!"handoff-matrix mailbox close: dispatched {dispatched}/completed {completed}, expected {opts.iterations * opts.burst}")
  if samples.length != opts.iterations then
    throw (.userError s!"handoff-matrix mailbox close: collected {samples.length} samples, expected {opts.iterations}")
  return { wallNs := t1 - t0,
           fields := matrixRecordFields workers opts.streams opts.capacity opts.burst
             dispatched completed opts.route opts.handoff opts.contention opts.tail samples }

private def matrixLockstepProgram (e : Runtime.Executor 256) (opts : Options)
    (workers : Nat) (wake : String) (contentionPinned contentionExternal : Bool) :
    Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let gates ← makeHandoffGates opts.streams
  let mut handles : Array (Task.Task (Except IO.Error StreamResult)) := #[]
  for s in [0:opts.streams] do
    let share := opts.iterations / opts.streams +
      (if s < opts.iterations % opts.streams then 1 else 0)
    let ready ← getJoinE gates.ready s "matrix ready"
    let prog := lockstepStreamProg e contentionPinned contentionExternal wake opts.handoff opts.tail
      s share opts.burst opts.capacity ready gates.start pushShared
    let h ← eIO (Runtime.spawnShared e prog)
    handles := handles.push h
  for j in gates.ready do
    let _ ← awaitJoinE j
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE gates.start pushShared ()
  let (dispatched, completed, samples) ← awaitHandoffStreams handles
  let t1 ← eIO IO.monoNanosNow
  if dispatched != opts.iterations * opts.burst || completed != opts.iterations * opts.burst then
    throw (.userError s!"handoff-matrix lockstep: dispatched {dispatched}/completed {completed}, expected {opts.iterations * opts.burst}")
  if samples.length != opts.iterations then
    throw (.userError s!"handoff-matrix lockstep: collected {samples.length} samples, expected {opts.iterations}")
  return { wallNs := t1 - t0,
           fields := matrixRecordFields workers opts.streams opts.capacity opts.burst
             dispatched completed opts.route opts.handoff opts.contention opts.tail samples }

private def runHandoffMatrix (opts : Options) (workers : Nat) : IO RunResult := do
  let e ← try Sched.Executor.new Task.Item 256 workers
    catch err => setupError s!"cannot create handoff-matrix executor: {err}"
  let contention := opts.contention == 1
  let matrixMeta : Option (String × String × Nat) := some (opts.route, opts.handoff, opts.contention)
  match opts.route with
  | "pinned-to-shared" =>
    let (_, res) ← Runtime.runCarriers e workers (matrixPinnedSharedProgram e opts workers)
    match res with
    | .ok r => pure r
    | .error err => throw err
  | "shared-to-pinned" =>
    match opts.handoff with
    | "mailbox" =>
      if opts.tail == "none" then
        let (_, res) ← Runtime.runCarriers e workers (matrixMailboxNoneProgram e opts workers)
        match res with
        | .ok r => pure r
        | .error err => throw err
      else
        let (_, res) ← Runtime.runCarriers e workers (matrixMailboxCloseProgram e opts workers)
        match res with
        | .ok r => pure r
        | .error err => throw err
    | "spsc" =>
      if opts.tail == "none" || opts.tail == "drain" then
        let (_, res) ← Runtime.runCarriers e workers
          (handoffOwnedSpsc e "scheduler" workers none none none opts.iterations opts.streams
            opts.capacity opts.burst opts.tail (some 0) contention none matrixMeta)
        match res with
        | .ok r => pure r
        | .error err => throw err
      else
        let (_, res) ← Runtime.runCarriers e workers
          (matrixLockstepProgram e opts workers "scheduler" contention false)
        match res with
        | .ok r => pure r
        | .error err => throw err
    | "mpsc" =>
      if opts.tail == "none" || opts.tail == "drain" then
        let (_, res) ← Runtime.runCarriers e workers
          (handoffOwnedMpsc e "scheduler" workers none none opts.iterations opts.streams
            opts.capacity opts.burst opts.tail (some 0) contention none matrixMeta)
        match res with
        | .ok r => pure r
        | .error err => throw err
      else
        let (_, res) ← Runtime.runCarriers e workers
          (matrixLockstepProgram e opts workers "scheduler" contention false)
        match res with
        | .ok r => pure r
        | .error err => throw err
    | _ => setupError "handoff-matrix: unsupported handoff"
  | "external" =>
    match opts.handoff with
    | "inline" =>
      let ew ← try Runtime.ExternalWorker.new
        catch err => setupError s!"cannot create external worker: {err}"
      let reg ← try Runtime.ExternalWorker.attachWake ew
        catch err => setupError s!"cannot attach external wake: {err}"
      let regObj ← match reg with
        | .attached r => pure r
        | .refused _ =>
          Runtime.ExternalWorker.shutdownAndWait ew
          setupError "external wake attach refused"
      let tid ← try externalWorkerTid ew
        catch err =>
          try Runtime.WakeRegistration.close regObj catch _ => pure ()
          try Runtime.ExternalWorker.shutdownAndWait ew catch _ => pure ()
          throw err
      let res ← try
          let (_, r) ← Runtime.runCarriers e workers
            (matrixExternalInlineProgram e ew tid opts workers)
          pure r
        catch err => pure (Except.error err)
      try Runtime.WakeRegistration.close regObj catch _ => pure ()
      try Runtime.ExternalWorker.shutdownAndWait ew catch _ => pure ()
      match res with
      | .ok r => pure r
      | .error err => throw err
    | "spsc" =>
      if opts.tail == "none" || opts.tail == "drain" then
        let ew ← try Runtime.ExternalWorker.new
          catch err => setupError s!"cannot create external worker: {err}"
        let reg ← try Runtime.ExternalWorker.attachWake ew
          catch err => setupError s!"cannot attach external wake: {err}"
        let regObj ← match reg with
          | .attached r => pure r
          | .refused _ =>
            Runtime.ExternalWorker.shutdownAndWait ew
            setupError "external wake attach refused"
        let tid ← try externalWorkerTid ew
          catch err =>
            try Runtime.WakeRegistration.close regObj catch _ => pure ()
            try Runtime.ExternalWorker.shutdownAndWait ew catch _ => pure ()
            throw err
        let target := Runtime.WakeRegistration.target regObj
        let res ← try
            let (_, r) ← Runtime.runCarriers e workers
              (handoffOwnedSpsc e "external" workers (some ew) (some target) (some tid)
                opts.iterations opts.streams opts.capacity opts.burst opts.tail none false
                (if contention then some ew else none) matrixMeta)
            pure r
          catch err => pure (Except.error err)
        try Runtime.WakeRegistration.close regObj catch _ => pure ()
        try Runtime.ExternalWorker.shutdownAndWait ew catch _ => pure ()
        match res with
        | .ok r => pure r
        | .error err => throw err
      else
        let (_, res) ← Runtime.runCarriers e workers
          (matrixLockstepProgram e opts workers "external" false contention)
        match res with
        | .ok r => pure r
        | .error err => throw err
    | "mpsc" =>
      if opts.tail == "none" || opts.tail == "drain" then
        let ew ← try Runtime.ExternalWorker.new
          catch err => setupError s!"cannot create external worker: {err}"
        let reg ← try Runtime.ExternalWorker.attachWake ew
          catch err => setupError s!"cannot attach external wake: {err}"
        let regObj ← match reg with
          | .attached r => pure r
          | .refused _ =>
            Runtime.ExternalWorker.shutdownAndWait ew
            setupError "external wake attach refused"
        let target := Runtime.WakeRegistration.target regObj
        let res ← try
            let (_, r) ← Runtime.runCarriers e workers
              (handoffOwnedMpsc e "external" workers (some ew) (some target) opts.iterations
                opts.streams opts.capacity opts.burst opts.tail none false
                (if contention then some ew else none) matrixMeta)
            pure r
          catch err => pure (Except.error err)
        try Runtime.WakeRegistration.close regObj catch _ => pure ()
        try Runtime.ExternalWorker.shutdownAndWait ew catch _ => pure ()
        match res with
        | .ok r => pure r
        | .error err => throw err
      else
        let (_, res) ← Runtime.runCarriers e workers
          (matrixLockstepProgram e opts workers "external" false contention)
        match res with
        | .ok r => pure r
        | .error err => throw err
    | _ => setupError "handoff-matrix: unsupported external handoff"
  | _ => setupError s!"handoff-matrix: unsupported route '{opts.route}'"

private structure SampleSink where
  data : Std.Mutex (Array Nat)

private def SampleSink.new : IO SampleSink := do
  pure { data := ← Std.Mutex.new (#[] : Array Nat) }

private def SampleSink.stamp (_s : SampleSink) : IO Nat := IO.monoNanosNow

private def SampleSink.finish (s : SampleSink) (start : Nat) : IO Unit := do
  let now ← IO.monoNanosNow
  let delta := if now >= start then now - start else 0
  s.data.atomically do set ((← get).push delta)

private def SampleSink.take (s : SampleSink) : IO (List Nat) := do
  let arr ← s.data.atomically do return (← get)
  pure arr.toList

private def rawJoinAwait {α : Type} (j : Task.Join α) : Task.Async α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? j with
    | some v => k v ctx
    | none => Task.Join.onReady j ctx (fun v ctx' => k v ctx')⟩

private def familyCode (f : String) : Nat :=
  if f == "channel" then 0 else if f == "mutex" then 1 else 2

private def nativeSyncRecordFields (family caseName pathS : String) (waiters completed : Nat)
    (samples : List Nat) : List (String × String) :=
  [("family", family),
   ("path", pathS),
   ("case", caseName),
   ("waiters", toString waiters),
   ("completed", toString completed)] ++ nearestRankFields samples

private async def nsAsyncContentionWaiter (u : Unit) (push : Task.Item → BaseIO Unit)
    (family : Nat) (ch : Task.Sync.Channel Nat) (m : Task.Sync.Mutex)
    (sem : Task.Sync.Semaphore) (seen : Std.Mutex (List Nat))
    (started : Task.Join Unit) (base : Nat) (share : Nat) (total : Nat)
    (sink : SampleSink) : Unit := do
  let _start : Unit := await (LeanIn.Async.awaitOp push (rawJoinAwait started))
  let _i : Nat := 0
  while _i < share do
    let s0 : Nat := await (LeanIn.Async.awaitOp push (Task.Async.ofIO (SampleSink.stamp sink)))
    match family with
    | 0 =>
      let v := base + _i
      let sendRes : Task.Sync.SendResult :=
        await (LeanIn.Async.awaitOp push (Task.Sync.Channel.send ch v))
      match sendRes with
      | .sent => pure ()
      | _ => throw (IO.userError "native-sync channel: send did not report sent")
      let got : Task.Sync.RecvResult Nat :=
        await (LeanIn.Async.awaitOp push (Task.Sync.Channel.recv ch))
      match got with
      | .value x =>
        let ok : Bool := await (LeanIn.Async.awaitOp push (Task.Async.ofIO
          (seen.atomically do
            let l ← get
            if x < total && !l.contains x then
              set (x :: l)
              pure true
            else
              pure false)))
        if !ok then throw (IO.userError s!"native-sync channel: received {x} out of range or duplicate")
      | _ => throw (IO.userError "native-sync channel: receive returned no value")
    | 1 =>
      let _locked : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Mutex.lock m))
      Task.Sync.Mutex.unlock m push
    | _ =>
      let _acquired : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Semaphore.acquire sem))
      Task.Sync.Semaphore.release sem push
    await (LeanIn.Async.awaitOp push (Task.Async.ofIO (SampleSink.finish sink s0)))
    let _i := _i + 1
  return ()

private async def nsAsyncParkedWaiter (u : Unit) (push : Task.Item → BaseIO Unit)
    (family : Nat) (ch : Task.Sync.Channel Nat) (m : Task.Sync.Mutex)
    (sem : Task.Sync.Semaphore) (started : Task.Join Unit) : Nat := do
  let _start : Unit := await (LeanIn.Async.awaitOp push
    (Task.Async.ofIO (Task.Join.resolve started push ())))
  match family with
  | 0 =>
    let got : Task.Sync.RecvResult Nat :=
      await (LeanIn.Async.awaitOp push (Task.Sync.Channel.recv ch))
    match got with
    | .value v => return v
    | .closed => throw (IO.userError "native-sync parked: channel closed")
    | .empty => throw (IO.userError "native-sync parked: channel empty")
  | 1 =>
    let _locked : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Mutex.lock m))
    Task.Sync.Mutex.unlock m push
    return 0
  | _ =>
    let _acquired : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Semaphore.acquire sem))
    return 0

private async def nsAsyncCancelWaiter (u : Unit) (push : Task.Item → BaseIO Unit)
    (family : Nat) (ch : Task.Sync.Channel Nat) (m : Task.Sync.Mutex)
    (sem : Task.Sync.Semaphore) (started : Task.Join Unit) : String := do
  let _start : Unit := await (LeanIn.Async.awaitOp push
    (Task.Async.ofIO (Task.Join.resolve started push ())))
  match family with
  | 0 =>
    let got : Task.Sync.RecvResult Nat :=
      await (LeanIn.Async.awaitOp push (Task.Sync.Channel.recv ch))
    match got with
    | .value _ => return "done"
    | .closed => return "done"
    | .empty => return "done"
  | 1 =>
    let _locked : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Mutex.lock m))
    return "done"
  | _ =>
    let _acquired : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Semaphore.acquire sem))
    return "done"

private async def nsAsyncCloseWaiter (u : Unit) (push : Task.Item → BaseIO Unit)
    (ch : Task.Sync.Channel Nat) (started : Task.Join Unit) : Nat := do
  let _start : Unit := await (LeanIn.Async.awaitOp push
    (Task.Async.ofIO (Task.Join.resolve started push ())))
  let got : Task.Sync.RecvResult Nat :=
    await (LeanIn.Async.awaitOp push (Task.Sync.Channel.recv ch))
  match got with
  | .closed => return 1
  | .value _ => return 0
  | .empty => return 0

private def cpsContentionWaiter (family : Nat) (ch : Task.Sync.Channel Nat)
    (m : Task.Sync.Mutex) (sem : Task.Sync.Semaphore) (seen : Std.Mutex (List Nat))
    (started : Task.Join Unit) (base share total : Nat) (sink : SampleSink)
    (pushShared : Task.Item → BaseIO Unit) : Task.EAsync IO.Error Unit := do
  let _ ← awaitJoinE started
  for op in [0:share] do
    let s0 ← eIO (SampleSink.stamp sink)
    if family == 0 then
      let v := base + op
      match ← eAsync (Task.Sync.Channel.send ch v) with
      | .sent => pure ()
      | .full => throw (.userError "native-sync channel: send returned full")
      | .closed => throw (.userError "native-sync channel: send returned closed")
      match ← eAsync (Task.Sync.Channel.recv ch) with
      | .value x =>
        let ok ← eIO (seen.atomically do
          let l ← get
          if x < total && !l.contains x then
            set (x :: l)
            pure true
          else
            pure false)
        if !ok then
          throw (.userError s!"native-sync channel: received {x} out of range or duplicate")
      | .empty => throw (.userError "native-sync channel: recv returned empty")
      | .closed => throw (.userError "native-sync channel: recv returned closed")
    else if family == 1 then
      let _ ← eAsync (Task.Sync.Mutex.lock m)
      let push ← eAsync Task.Async.push
      eIO (Task.Sync.Mutex.unlock m push)
    else
      let _ ← eAsync (Task.Sync.Semaphore.acquire sem)
      let push ← eAsync Task.Async.push
      eIO (Task.Sync.Semaphore.release sem push)
    eIO (SampleSink.finish sink s0)
  let _ := pushShared
  pure ()

private def cpsParkedWaiter (family : Nat) (ch : Task.Sync.Channel Nat)
    (m : Task.Sync.Mutex) (sem : Task.Sync.Semaphore) (started : Task.Join Unit)
    (pushShared : Task.Item → BaseIO Unit) : Task.EAsync IO.Error Nat := do
  eIO (Task.Join.resolve started pushShared ())
  if family == 0 then
    match ← eAsync (Task.Sync.Channel.recv ch) with
    | .value v => pure v
    | .empty => throw (.userError "native-sync parked: recv returned empty")
    | .closed => throw (.userError "native-sync parked: recv returned closed")
  else if family == 1 then
    let _ ← eAsync (Task.Sync.Mutex.lock m)
    let push ← eAsync Task.Async.push
    eIO (Task.Sync.Mutex.unlock m push)
    pure 0
  else
    let _ ← eAsync (Task.Sync.Semaphore.acquire sem)
    pure 0

private def cpsCancelWaiter (family : Nat) (ch : Task.Sync.Channel Nat)
    (m : Task.Sync.Mutex) (sem : Task.Sync.Semaphore) (started : Task.Join Unit)
    (pushShared : Task.Item → BaseIO Unit) : Task.EAsync IO.Error String := do
  eIO (Task.Join.resolve started pushShared ())
  if family == 0 then
    match ← eAsync (Task.Sync.Channel.recv ch) with
    | .value _ => pure "done"
    | .empty => pure "done"
    | .closed => pure "done"
  else if family == 1 then
    let _ ← eAsync (Task.Sync.Mutex.lock m)
    pure "done"
  else
    let _ ← eAsync (Task.Sync.Semaphore.acquire sem)
    pure "done"

private def cpsCloseWaiter (ch : Task.Sync.Channel Nat) (started : Task.Join Unit)
    (pushShared : Task.Item → BaseIO Unit) : Task.EAsync IO.Error Nat := do
  eIO (Task.Join.resolve started pushShared ())
  match ← eAsync (Task.Sync.Channel.recv ch) with
  | .closed => pure 1
  | .value _ => pure 0
  | .empty => pure 0

private def nativeSyncContentionProgram (e : Runtime.Executor 256) (family : String)
    (n waiters : Nat) (mode : String) : Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let fcode := familyCode family
  let ch ← eIO (Task.Sync.Channel.new Nat 1)
  let m ← eIO Task.Sync.Mutex.new
  let sem ← eIO (Task.Sync.Semaphore.new 1)
  let seen ← eIO (Std.Mutex.new ([] : List Nat))
  let sink ← eIO SampleSink.new
  let started ← eIO (Task.Join.new (α := Unit))
  let q := n / waiters
  let r := n % waiters
  let mut handles : Array (Task.Task (Except IO.Error Unit)) := #[]
  for w in [0:waiters] do
    let share := q + (if w < r then 1 else 0)
    let base := w * q + min w r
    let prog : Task.EAsync IO.Error Unit :=
      if mode == "async" then
        nsAsyncContentionWaiter () pushShared fcode ch m sem seen started base share n sink
      else
        cpsContentionWaiter fcode ch m sem seen started base share n sink pushShared
    let h ← eIO (Runtime.spawnShared e prog)
    handles := handles.push h
  let t0 ← eIO IO.monoNanosNow
  let _ ← resolveJoinE started pushShared ()
  for h in handles do
    match ← eAsync (Task.Async.await h) with
    | .error err => throw err
    | .ok () => pure ()
  let t1 ← eIO IO.monoNanosNow
  let samples ← eIO (SampleSink.take sink)
  if family == "channel" then
    let seenList ← eIO (seen.atomically do return (← get))
    let sorted := seenList.mergeSort (· ≤ ·)
    if sorted != List.range n then
      throw (.userError s!"native-sync channel: received set mismatch (count {seenList.length}, expected {n})")
  if samples.length != n then
    throw (.userError s!"native-sync contention: collected {samples.length} samples, expected {n}")
  return { wallNs := t1 - t0,
           fields := nativeSyncRecordFields family "contention" "public" waiters n samples }

private def nativeSyncParkedProgram (e : Runtime.Executor 256) (family : String)
    (n waiters : Nat) (mode : String) : Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let fcode := familyCode family
  let mut samples : List Nat := []
  let t0 ← eIO IO.monoNanosNow
  for _round in [0:n] do
    let ch ← eIO (Task.Sync.Channel.new Nat 1)
    let m ← eIO Task.Sync.Mutex.new
    let sem ← eIO (Task.Sync.Semaphore.new (if fcode == 2 then 0 else 1))
    if fcode == 1 then
      let _ ← eAsync (Task.Sync.Mutex.lock m)
      pure ()
    let started ← newJoinArrayE waiters
    let mut handles : Array (Task.Task (Except IO.Error Nat)) := #[]
    for w in [0:waiters] do
      let sw ← getJoinE started w "started"
      let prog : Task.EAsync IO.Error Nat :=
        if mode == "async" then
          nsAsyncParkedWaiter () pushShared fcode ch m sem sw
        else
          cpsParkedWaiter fcode ch m sem sw pushShared
      let h ← eIO (Runtime.spawnShared e prog)
      handles := handles.push h
    for w in [0:waiters] do
      let sw ← getJoinE started w "started"
      let _ ← awaitJoinE sw
    let tR0 ← eIO IO.monoNanosNow
    let pushMain ← eAsync Task.Async.push
    if fcode == 0 then
      for v in [0:waiters] do
        match ← eAsync (Task.Sync.Channel.send ch v) with
        | .sent => pure ()
        | .full => throw (.userError "native-sync parked: send returned full")
        | .closed => throw (.userError "native-sync parked: send returned closed")
    else if fcode == 1 then
      eIO (Task.Sync.Mutex.unlock m pushMain)
    else
      for _ in [0:waiters] do
        eIO (Task.Sync.Semaphore.release sem pushMain)
    let mut results : List Nat := []
    for h in handles do
      match ← eAsync (Task.Async.await h) with
      | .error err => throw err
      | .ok v => results := results ++ [v]
    if fcode == 0 then
      let sorted := results.mergeSort (· ≤ ·)
      if sorted != List.range waiters then
        throw (.userError s!"native-sync parked channel: result set mismatch ({sorted}, expected 0..{waiters - 1})")
    else
      for v in results do
        if v != 0 then
          throw (.userError s!"native-sync parked: unexpected waiter result {v}")
    let tR1 ← eIO IO.monoNanosNow
    samples := (tR1 - tR0) :: samples
  let t1 ← eIO IO.monoNanosNow
  if samples.length != n then
    throw (.userError s!"native-sync parked: collected {samples.length} samples, expected {n}")
  return { wallNs := t1 - t0,
           fields := nativeSyncRecordFields family "parked" "public" waiters n samples }

private def nativeSyncCancelProgram (e : Runtime.Executor 256) (family : String)
    (n waiters : Nat) (mode : String) : Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let fcode := familyCode family
  let mut samples : List Nat := []
  let t0 ← eIO IO.monoNanosNow
  for _round in [0:n] do
    let ch ← eIO (Task.Sync.Channel.new Nat 1)
    let m ← eIO Task.Sync.Mutex.new
    let sem ← eIO (Task.Sync.Semaphore.new (if fcode == 2 then 0 else 1))
    if fcode == 1 then
      let _ ← eAsync (Task.Sync.Mutex.lock m)
      pure ()
    let mut counters : Array (Std.Mutex Nat) := #[]
    for _ in [0:waiters] do
      counters := counters.push (← eIO (Std.Mutex.new (0 : Nat)))
    let started ← newJoinArrayE waiters
    let mut handles : Array (Task.Task (Except IO.Error String)) := #[]
    let mut idx := 0
    for w in [0:waiters] do
      let sw ← getJoinE started w "started"
      let counter ← match counters[idx]? with
        | some c => pure c
        | none => throw (.userError "native-sync cancel: counter index")
      let body : Task.Async (Except IO.Error String) :=
        if mode == "async" then
          nsAsyncCancelWaiter () pushShared fcode ch m sem sw
        else
          cpsCancelWaiter fcode ch m sem sw pushShared
      let fin : Task.Async Unit :=
        Task.Async.ofIO (counter.atomically do modify (fun c => c + 1))
      let wrapped : Task.Async (Except IO.Error String) := Task.Async.«finally» body fin
      let h ← eIO (Runtime.spawnShared e wrapped)
      handles := handles.push h
      idx := idx + 1
    for w in [0:waiters] do
      let sw ← getJoinE started w "started"
      let _ ← awaitJoinE sw
    let tR0 ← eIO IO.monoNanosNow
    for h in handles do
      eIO (Task.Task.cancel h pushShared (.ok "cancelled"))
    for h in handles do
      match ← eAsync (Task.Async.await h) with
      | .ok "cancelled" => pure ()
      | .ok other => throw (.userError s!"native-sync cancel: waiter settled with '{other}'")
      | .error err => throw err
    idx := 0
    for c in counters do
      let count ← eIO (c.atomically do return (← get))
      if count != 1 then
        throw (.userError s!"native-sync cancel: finalizer count {count}, expected 1")
      idx := idx + 1
    if fcode == 0 then
      match ← eIO (Task.Sync.Channel.tryRecv ch pushShared) with
      | .empty => pure ()
      | _ => throw (.userError "native-sync cancel: channel observed a value after cancellation")
    else if fcode == 1 then
      let pushMain ← eAsync Task.Async.push
      eIO (Task.Sync.Mutex.unlock m pushMain)
      let acquired ← eIO (Task.Sync.Mutex.tryLock m)
      if !acquired then
        throw (.userError "native-sync cancel: mutex permit was consumed by cancellation")
      eIO (Task.Sync.Mutex.unlock m pushMain)
    else
      let acquired ← eIO (Task.Sync.Semaphore.tryAcquire sem)
      if acquired then
        throw (.userError "native-sync cancel: semaphore permit granted after cancellation")
    let tR1 ← eIO IO.monoNanosNow
    samples := (tR1 - tR0) :: samples
  let t1 ← eIO IO.monoNanosNow
  if samples.length != n then
    throw (.userError s!"native-sync cancel: collected {samples.length} samples, expected {n}")
  return { wallNs := t1 - t0,
           fields := nativeSyncRecordFields family "cancel" "public" waiters n samples }

private def nativeSyncCloseProgram (e : Runtime.Executor 256)
    (n waiters : Nat) (mode : String) : Task.EAsync IO.Error RunResult := do
  let pushShared := Runtime.sharedPush e
  let mut samples : List Nat := []
  let t0 ← eIO IO.monoNanosNow
  for _round in [0:n] do
    let ch ← eIO (Task.Sync.Channel.new Nat 1)
    let started ← newJoinArrayE waiters
    let mut handles : Array (Task.Task (Except IO.Error Nat)) := #[]
    for w in [0:waiters] do
      let sw ← getJoinE started w "started"
      let prog : Task.EAsync IO.Error Nat :=
        if mode == "async" then
          nsAsyncCloseWaiter () pushShared ch sw
        else
          cpsCloseWaiter ch sw pushShared
      let h ← eIO (Runtime.spawnShared e prog)
      handles := handles.push h
    for w in [0:waiters] do
      let sw ← getJoinE started w "started"
      let _ ← awaitJoinE sw
    let tR0 ← eIO IO.monoNanosNow
    eIO (Task.Sync.Channel.close ch)
    for h in handles do
      match ← eAsync (Task.Async.await h) with
      | .ok 1 => pure ()
      | .ok other => throw (.userError s!"native-sync close: waiter returned {other}, expected closed")
      | .error err => throw err
    let tR1 ← eIO IO.monoNanosNow
    samples := (tR1 - tR0) :: samples
  let t1 ← eIO IO.monoNanosNow
  if samples.length != n then
    throw (.userError s!"native-sync close: collected {samples.length} samples, expected {n}")
  return { wallNs := t1 - t0,
           fields := nativeSyncRecordFields "channel" "close" "public" waiters n samples }

private def runNativeSync (opts : Options) (mode : String) : IO RunResult := do
  let e ← try Sched.Executor.new Task.Item 256 1
    catch err => setupError s!"cannot create native-sync executor: {err}"
  let n := opts.iterations
  let family := opts.family
  let caseName := opts.caseName
  let waiters := opts.waiters
  let prog : Task.EAsync IO.Error RunResult :=
    match caseName with
    | "contention" => nativeSyncContentionProgram e family n waiters mode
    | "parked" => nativeSyncParkedProgram e family n waiters mode
    | "cancel" => nativeSyncCancelProgram e family n waiters mode
    | "close" => nativeSyncCloseProgram e n waiters mode
    | _ => throw (.userError s!"native-sync: unsupported case '{caseName}'")
  let (_, res) ← Runtime.runCarriers e 1 prog
  match res with
  | .ok r => pure r
  | .error err => throw err


/-! ## Machine fastpath benchmark helpers -/

private structure OpSampler where
  data  : Std.Mutex (Array Nat)
  start : Std.Mutex Nat

private def OpSampler.new : IO OpSampler := do
  pure { data := ← Std.Mutex.new (#[] : Array Nat), start := ← Std.Mutex.new 0 }

private def OpSampler.beginOp (s : OpSampler) : IO Unit := do
  let now ← IO.monoNanosNow
  s.start.atomically do set now

private def OpSampler.endOp (s : OpSampler) : IO Unit := do
  let now ← IO.monoNanosNow
  let t0 ← s.start.atomically do get
  let delta := if now >= t0 then now - t0 else 0
  s.data.atomically do set ((← get).push delta)

private def OpSampler.take (s : OpSampler) : IO (List Nat) := do
  let arr ← s.data.atomically do return (← get)
  pure arr.toList

private async def mfSpawnChild (u : Unit) (v : Nat) : Nat := do
  return v + 1

private async def mfAsyncSpawnLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (sampler : OpSampler) (n : Nat) : Nat := do
  let _i : Nat := 0
  while _i < n do
    OpSampler.beginOp sampler
    let cell : LeanIn.Runtime.RawCell (Except IO.Error Nat) :=
      await (mfSpawnChild.spawn push () _i)
    let r : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
    match r with
    | .ok v =>
      if v == _i + 1 then pure ()
      else throw (IO.userError s!"machine-fastpath spawn: got {v}, expected {_i + 1}")
    | .error e => throw e
    OpSampler.endOp sampler
    let _i := _i + 1
  return n

private async def mfDirectSpawnLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (sampler : OpSampler) (n : Nat) : Nat := do
  let _i : Nat := 0
  while _i < n do
    OpSampler.beginOp sampler
    let v : Nat := await (mfSpawnChild.spawnAwait push () _i)
    if v == _i + 1 then pure ()
    else throw (IO.userError s!"machine-fastpath spawn: got {v}, expected {_i + 1}")
    OpSampler.endOp sampler
    let _i := _i + 1
  return n

private def mfCpsSpawnLoop (sampler : OpSampler) (n : Nat) :
    Task.EAsync IO.Error Nat := do
  for i in [0:n] do
    eIO (OpSampler.beginOp sampler)
    let h ← eAsync (Task.Async.spawn (Task.Async.ofIO (pure (i + 1) : IO Nat)))
    let v ← eAsync (Task.Async.await h)
    if v != i + 1 then
      throw (.userError s!"machine-fastpath spawn: got {v}, expected {i + 1}")
    eIO (OpSampler.endOp sampler)
  return n

private async def mfAsyncChannelLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (ch : Task.Sync.Channel Nat) (sampler : OpSampler) (n : Nat) : Nat := do
  let _i : Nat := 0
  while _i < n do
    OpSampler.beginOp sampler
    let sendRes : Task.Sync.SendResult :=
      await (LeanIn.Async.awaitOp push (Task.Sync.Channel.send ch _i))
    match sendRes with
    | .sent => pure ()
    | _ => throw (IO.userError "machine-fastpath channel: send did not report sent")
    let got : Task.Sync.RecvResult Nat :=
      await (LeanIn.Async.awaitOp push (Task.Sync.Channel.recv ch))
    match got with
    | .value x =>
      if x == _i then pure ()
      else throw (IO.userError s!"machine-fastpath channel: received {x}, expected {_i}")
    | _ => throw (IO.userError "machine-fastpath channel: receive did not return a value")
    OpSampler.endOp sampler
    let _i := _i + 1
  return n

private def mfCpsChannelLoop (ch : Task.Sync.Channel Nat) (sampler : OpSampler) (n : Nat) :
    Task.EAsync IO.Error Nat := do
  for i in [0:n] do
    eIO (OpSampler.beginOp sampler)
    match ← eAsync (Task.Sync.Channel.send ch i) with
    | .sent => pure ()
    | .full => throw (.userError "machine-fastpath channel: send returned full")
    | .closed => throw (.userError "machine-fastpath channel: send returned closed")
    match ← eAsync (Task.Sync.Channel.recv ch) with
    | .value x =>
      if x == i then pure ()
      else throw (.userError s!"machine-fastpath channel: received {x}, expected {i}")
    | .empty => throw (.userError "machine-fastpath channel: recv returned empty")
    | .closed => throw (.userError "machine-fastpath channel: recv returned closed")
    eIO (OpSampler.endOp sampler)
  return n

private inductive MfChannelPhase where
  | pair (i : Nat)
  | afterSend (i : Nat)
  | sendFallback (i : Nat)
  | recvFallback (i : Nat)

private partial def mfDirectChannelDrive (push : Task.Item → BaseIO Unit)
    (ch : Task.Sync.Channel Nat) (sampler : OpSampler) (n : Nat)
    (k : Except IO.Error Nat → Task.Ctx → IO Unit) (ctx : Task.Ctx)
    (phase : MfChannelPhase) : IO Unit := do
  match phase with
  | .sendFallback i =>
    (Task.Sync.Channel.send ch i).step (fun sendRes ctx' => do
      match sendRes with
      | .sent => mfDirectChannelDrive push ch sampler n k ctx' (.afterSend i)
      | .full => k (.error (.userError "machine-fastpath channel: send returned full")) ctx'
      | .closed => k (.error (.userError "machine-fastpath channel: send returned closed")) ctx') ctx
  | .recvFallback i =>
    (Task.Sync.Channel.recv ch).step (fun got ctx' => do
      match got with
      | .value x =>
        if x != i then
          k (.error (.userError s!"machine-fastpath channel: received {x}, expected {i}")) ctx'
        else
          OpSampler.endOp sampler
          mfDirectChannelDrive push ch sampler n k ctx' (.pair (i + 1))
      | .empty => k (.error (.userError "machine-fastpath channel: recv returned empty")) ctx'
      | .closed => k (.error (.userError "machine-fastpath channel: recv returned closed")) ctx') ctx
  | .afterSend i =>
    match ← Task.Sync.Channel.tryRecv ch push with
    | .value x =>
      if x != i then
        k (.error (.userError s!"machine-fastpath channel: received {x}, expected {i}")) ctx
      else
        OpSampler.endOp sampler
        mfDirectChannelDrive push ch sampler n k ctx (.pair (i + 1))
    | .empty => mfDirectChannelDrive push ch sampler n k ctx (.recvFallback i)
    | .closed => k (.error (.userError "machine-fastpath channel: recv returned closed")) ctx
  | .pair startI =>
    let mut i := startI
    let mut next : Option MfChannelPhase := none
    let mut failure : Option String := none
    while failure.isNone && next.isNone && i < n do
      OpSampler.beginOp sampler
      let sendRes ← Task.Sync.Channel.trySend ch i push
      match sendRes with
      | .sent =>
        let recvRes ← Task.Sync.Channel.tryRecv ch push
        match recvRes with
        | .value x =>
          if x != i then
            failure := some s!"machine-fastpath channel: received {x}, expected {i}"
          else
            OpSampler.endOp sampler
            i := i + 1
        | .empty => next := some (.recvFallback i)
        | .closed => failure := some "machine-fastpath channel: recv returned closed"
      | .full => next := some (.sendFallback i)
      | .closed => failure := some "machine-fastpath channel: send returned closed"
    match failure with
    | some msg => k (.error (.userError msg)) ctx
    | none =>
      match next with
      | some p => mfDirectChannelDrive push ch sampler n k ctx p
      | none => k (.ok i) ctx

private def mfDirectChannelComputation (push : Task.Item → BaseIO Unit)
    (ch : Task.Sync.Channel Nat) (sampler : OpSampler) (n : Nat) :
    Task.EAsync IO.Error (Nat × Nat) :=
  ⟨fun k ctx => do
    let t0 ← IO.monoNanosNow
    let done : Except IO.Error Nat → Task.Ctx → IO Unit := fun r ctx' => do
      match r with
      | .ok completed =>
        let t1 ← IO.monoNanosNow
        let wallNs := if t1 >= t0 then t1 - t0 else 0
        k (.ok (completed, wallNs)) ctx'
      | .error e => k (.error e) ctx'
    mfDirectChannelDrive push ch sampler n done ctx (.pair 0)⟩

private async def mfAsyncSelectLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (a : Task.Join Nat) (b : Task.Join Nat) (clock : Runtime.Clock) (sampler : OpSampler)
    (n : Nat) : Nat := do
  let _i : Nat := 0
  while _i < n do
    OpSampler.beginOp sampler
    let out : Nat := await (LeanIn.Async.awaitOp push
      (LeanIn.Runtime.select (LeanIn.Runtime.SelectArm.cell a id)
        [LeanIn.Runtime.SelectArm.cell b id,
         LeanIn.Runtime.SelectArm.timer clock (60000 : Std.Time.Millisecond.Offset) 0]))
    if out == 1 then pure ()
    else throw (IO.userError s!"machine-fastpath select: got {out}, expected 1")
    OpSampler.endOp sampler
    let _i := _i + 1
  return n

private def mfCpsSelectLoop (a b : Task.Join Nat) (clock : Runtime.Clock)
    (sampler : OpSampler) (n : Nat) : Task.EAsync IO.Error Nat := do
  for _ in [0:n] do
    eIO (OpSampler.beginOp sampler)
    let out ← eAsync (LeanIn.Runtime.select (LeanIn.Runtime.SelectArm.cell a id)
      [LeanIn.Runtime.SelectArm.cell b id,
       LeanIn.Runtime.SelectArm.timer clock (60000 : Std.Time.Millisecond.Offset) 0])
    if out != 1 then
      throw (.userError s!"machine-fastpath select: got {out}, expected 1")
    eIO (OpSampler.endOp sampler)
  return n

private inductive MfSelectRun where
  | done (completed : Nat)
  | needWait (i : Nat)
  | failed (message : String)

private def mfDirectSelectRun (a b : Task.Join Nat) (sampler : OpSampler)
    (startI n : Nat) : IO MfSelectRun := do
  let mut i := startI
  let mut out : Option MfSelectRun := none
  while out.isNone do
    if i >= n then
      out := some (.done i)
    else
      OpSampler.beginOp sampler
      match ← Task.Join.value? a with
      | some v =>
        if v == 1 then
          OpSampler.endOp sampler
          i := i + 1
        else
          out := some (.failed s!"machine-fastpath select: got {v}, expected 1")
      | none =>
        match ← Task.Join.value? b with
        | some v =>
          if v == 1 then
            OpSampler.endOp sampler
            i := i + 1
          else
            out := some (.failed s!"machine-fastpath select: got {v}, expected 1")
        | none => out := some (.needWait i)
  match out with
  | some r => pure r
  | none => pure (.failed "machine-fastpath select: internal loop state")

private partial def mfDirectSelectDrive (clock : Runtime.Clock) (a b : Task.Join Nat)
    (sampler : OpSampler) (n : Nat) (startI : Nat)
    (k : Except IO.Error (Nat × Nat) → Task.Ctx → IO Unit) (ctx : Task.Ctx)
    (t0 : Nat) : IO Unit := do
  match ← mfDirectSelectRun a b sampler startI n with
  | .done completed =>
    let t1 ← IO.monoNanosNow
    let wallNs := if t1 >= t0 then t1 - t0 else 0
    k (.ok (completed, wallNs)) ctx
  | .failed msg => k (.error (.userError msg)) ctx
  | .needWait i =>
    (LeanIn.Runtime.select (LeanIn.Runtime.SelectArm.cell a id)
      [LeanIn.Runtime.SelectArm.cell b id,
       LeanIn.Runtime.SelectArm.timer clock (60000 : Std.Time.Millisecond.Offset) 0]).step
      (fun out ctx' => do
        if out != 1 then
          k (.error (.userError s!"machine-fastpath select: got {out}, expected 1")) ctx'
        else
          OpSampler.endOp sampler
          mfDirectSelectDrive clock a b sampler n (i + 1) k ctx' t0) ctx

private def mfDirectSelectComputation (clock : Runtime.Clock) (a b : Task.Join Nat)
    (sampler : OpSampler) (n : Nat) : Task.EAsync IO.Error (Nat × Nat) :=
  ⟨fun k ctx => do
    let t0 ← IO.monoNanosNow
    mfDirectSelectDrive clock a b sampler n 0 k ctx t0⟩

private async def mfAsyncTimerLoop (u : Unit) (clock : Runtime.Clock)
    (sampler : OpSampler) (n : Nat) : Nat := do
  let _i : Nat := 0
  while _i < n do
    OpSampler.beginOp sampler
    let slept : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
    OpSampler.endOp sampler
    let _i := _i + 1
  return n

private def mfCpsTimerLoop (clock : Runtime.Clock) (sampler : OpSampler) (n : Nat) :
    Task.EAsync IO.Error Nat := do
  for _ in [0:n] do
    eIO (OpSampler.beginOp sampler)
    let _ ← eAsync (Runtime.Time.sleep clock 1)
    eIO (OpSampler.endOp sampler)
  return n

private partial def mfDirectTimerLoop (clock : Runtime.Clock) (sampler : OpSampler)
    (cancel : Task.Cancel) (n : Nat) (completed : Nat)
    (k : Except IO.Error (Nat × Nat) → Task.Ctx → IO Unit) (ctx : Task.Ctx)
    (t0 : Nat) : IO Unit := do
  if completed >= n then
    let t1 ← IO.monoNanosNow
    let wallNs := if t1 >= t0 then t1 - t0 else 0
    k (.ok (completed, wallNs)) ctx
  else
    OpSampler.beginOp sampler
    clock.schedule (1 : Std.Time.Millisecond.Offset) cancel (do
      OpSampler.endOp sampler
      mfDirectTimerLoop clock sampler cancel n (completed + 1) k ctx t0)

private def mfDirectTimerComputation (clock : Runtime.Clock) (sampler : OpSampler)
    (n : Nat) : Task.EAsync IO.Error (Nat × Nat) :=
  ⟨fun k ctx => do
    let cancel ← Task.Cancel.new
    let t0 ← IO.monoNanosNow
    mfDirectTimerLoop clock sampler cancel n 0 k ctx t0⟩

private def mfRunAsyncSpawn (e : Runtime.Executor 256) (sampler : OpSampler)
    (n : Nat) : Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfAsyncSpawnLoop () (Runtime.sharedPush e) sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def mfRunDirectSpawn (e : Runtime.Executor 256) (sampler : OpSampler)
    (n : Nat) : Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfDirectSpawnLoop () (Runtime.sharedPush e) sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def mfRunCpsSpawn (sampler : OpSampler) (n : Nat) :
    Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfCpsSpawnLoop sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def mfRunAsyncChannel (e : Runtime.Executor 256) (sampler : OpSampler)
    (ch : Task.Sync.Channel Nat) (n : Nat) : Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfAsyncChannelLoop () (Runtime.sharedPush e) ch sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def mfRunCpsChannel (ch : Task.Sync.Channel Nat) (sampler : OpSampler)
    (n : Nat) : Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfCpsChannelLoop ch sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def mfRunAsyncSelect (e : Runtime.Executor 256) (sampler : OpSampler)
    (a b : Task.Join Nat) (clock : Runtime.Clock) (n : Nat) :
    Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfAsyncSelectLoop () (Runtime.sharedPush e) a b clock sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def mfRunCpsSelect (a b : Task.Join Nat) (clock : Runtime.Clock)
    (sampler : OpSampler) (n : Nat) : Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfCpsSelectLoop a b clock sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def mfRunAsyncTimer (clock : Runtime.Clock) (sampler : OpSampler)
    (n : Nat) : Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfAsyncTimerLoop () clock sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def mfRunCpsTimer (clock : Runtime.Clock) (sampler : OpSampler)
    (n : Nat) : Task.EAsync IO.Error (Nat × Nat) := do
  let t0 ← eIO IO.monoNanosNow
  let completed ← mfCpsTimerLoop clock sampler n
  let t1 ← eIO IO.monoNanosNow
  pure (completed, t1 - t0)

private def finishMachineFastpath (operator : String) (n : Nat) (res : Nat × Nat)
    (sampler : OpSampler) : IO RunResult := do
  let (completed, wallNs) := res
  let samples ← OpSampler.take sampler
  if completed != n then
    throw (IO.userError s!"machine-fastpath {operator}: completed {completed}, expected {n}")
  if samples.length != n then
    throw (IO.userError s!"machine-fastpath {operator}: collected {samples.length} samples, expected {n}")
  return { wallNs := wallNs,
           fields := [("operator", operator), ("completed", toString completed)]
             ++ nearestRankFields samples }

private def runMachineFastpath (opts : Options) (mode : String) : IO RunResult := do
  let n := opts.iterations
  let operator := opts.operator
  let e ← try Sched.Executor.new Task.Item 256 1
    catch err => setupError s!"cannot create machine-fastpath executor: {err}"
  let sampler ← try OpSampler.new
    catch err => setupError s!"cannot create machine-fastpath sampler: {err}"
  let push := Runtime.sharedPush e
  let runPlain (prog : Task.EAsync IO.Error (Nat × Nat)) : IO (Nat × Nat) := do
    match ← Runtime.run e prog with
    | .ok r => pure r
    | .error err => throw err
  let runVirtualPlain (hc : Runtime.HarnessClock) (prog : Task.EAsync IO.Error (Nat × Nat)) :
      IO (Nat × Nat) := do
    match ← Runtime.runVirtual hc e prog with
    | .ok r => pure r
    | .error err => throw err
  match operator with
  | "spawn" =>
    let res ← match mode with
      | "async" => runPlain (mfRunAsyncSpawn e sampler n)
      | "cps" => runPlain (mfRunCpsSpawn sampler n)
      | "direct" => runPlain (mfRunDirectSpawn e sampler n)
      | _ => setupError s!"machine-fastpath: unsupported mode '{mode}'"
    finishMachineFastpath operator n res sampler
  | "channel" =>
    let ch ← try Task.Sync.Channel.new Nat 1
      catch err => setupError s!"cannot create machine-fastpath channel: {err}"
    let res ← match mode with
      | "async" => runPlain (mfRunAsyncChannel e sampler ch n)
      | "cps" => runPlain (mfRunCpsChannel ch sampler n)
      | "direct" => runPlain (mfDirectChannelComputation push ch sampler n)
      | _ => setupError s!"machine-fastpath: unsupported mode '{mode}'"
    finishMachineFastpath operator n res sampler
  | "select" =>
    let hc ← try Runtime.HarnessClock.new
      catch err => setupError s!"cannot create machine-fastpath harness clock: {err}"
    let clock := Runtime.HarnessClock.clockWithWake hc push
    let a ← try Task.Join.resolved (α := Nat) 1
      catch err => setupError s!"cannot create machine-fastpath select cell: {err}"
    let b ← try Task.Join.resolved (α := Nat) 2
      catch err => setupError s!"cannot create machine-fastpath select cell: {err}"
    let res ← match mode with
      | "async" => runPlain (mfRunAsyncSelect e sampler a b clock n)
      | "cps" => runPlain (mfRunCpsSelect a b clock sampler n)
      | "direct" => runPlain (mfDirectSelectComputation clock a b sampler n)
      | _ => setupError s!"machine-fastpath: unsupported mode '{mode}'"
    finishMachineFastpath operator n res sampler
  | "timer" =>
    let hc ← try Runtime.HarnessClock.new
      catch err => setupError s!"cannot create machine-fastpath harness clock: {err}"
    let clock := Runtime.HarnessClock.clockWithWake hc push
    let res ← match mode with
      | "async" => runVirtualPlain hc (mfRunAsyncTimer clock sampler n)
      | "cps" => runVirtualPlain hc (mfRunCpsTimer clock sampler n)
      | "direct" => runVirtualPlain hc (mfDirectTimerComputation clock sampler n)
      | _ => setupError s!"machine-fastpath: unsupported mode '{mode}'"
    let now ← Runtime.HarnessClock.now hc
    if now != n * 1_000_000 then
      throw (IO.userError
        s!"machine-fastpath timer: virtual clock advanced to {now}, expected {n * 1_000_000}")
    let pending ← Runtime.HarnessClock.pending hc
    if pending != 0 then
      throw (IO.userError s!"machine-fastpath timer: {pending} virtual timers remain pending")
    finishMachineFastpath operator n res sampler
  | _ => setupError s!"machine-fastpath: unsupported operator '{operator}'"

private def runHandoffDispatch (opts : Options) (workers : Nat) : IO RunResult := do
  if opts.lanePath == "ffi" then
    runHandoffDispatchFfi opts
  else
    runHandoffPublic opts workers

/-! ## Scenario table, CLI and record printing -/

private def scenarioTable : List (String × List String × String) := [
  ("dispatch", ["cps"],
   "N request/reply exchanges across streams with inline, shared or mailbox dispatch and join or outcome-cell completion"),
  ("lifecycle-join", ["cps"],
   "N Task.Join new, resolve through the shared push, await and value check cycles across streams"),
  ("lifecycle-rawcell", ["cps"],
   "N Runtime.RawCell new, resolve, await and value check cycles across streams"),
  ("lifecycle-outcome", ["cps"],
   "N local single-assignment outcome cell new, publish, await and value check cycles across streams"),
  ("lifecycle-spawn-cancel", ["cps"],
   "N spawn plus cancel cycles with a child parked on never, settlement checked and finalizer count exactly one"),
  ("handoff-dispatch", ["cps"],
   "N burst handoff dispatch operations across streams, arms and wake paths with optional tails and single-thread FFI baselines"),
  ("handoff-matrix", ["cps"],
   "N burst origin-to-destination handoff operations across route, handoff, contention and tail axes"),
  ("native-sync", ["async", "cps"],
   "N native sync contention, parked, cancel or close rounds across families, waiters and public async/cps modes"),
  ("machine-fastpath", ["async", "cps", "direct"],
   "N compiled machine, EAsync or direct candidate machine-op cycles across spawn, select, channel and timer")
]

private def modesText (ms : List String) : String := String.intercalate "," ms

private def listLines : List String :=
  scenarioTable.map fun (name, modes, desc) =>
    s!"scenario|{name}|modes={modesText modes}|description={desc}"

private def scenarioModes (name : String) : Option (List String) :=
  (scenarioTable.find? (fun e => e.1 == name)).map (fun e => e.2.1)

private def checkPair (scenario mode : String) : Except String Unit :=
  match scenarioModes scenario with
  | none => .error s!"unknown scenario '{scenario}'"
  | some modes =>
    if modes.contains mode then
      .ok ()
    else if modes == ["cps"] then
      .error s!"mode '{mode}' is not supported (expected cps)"
    else
      .error s!"mode '{mode}' is not supported for scenario '{scenario}' (supported: {modesText modes})"

private def helpText : String :=
  "Usage: perfDispatch --scenario <dispatch|lifecycle-join|lifecycle-rawcell|lifecycle-outcome|lifecycle-spawn-cancel|handoff-dispatch|handoff-matrix|native-sync|machine-fastpath>\n" ++
  "                    --mode <async|cps|direct> [options]\n" ++
  "       perfDispatch --list-scenarios\n" ++
  "       perfDispatch --help\n" ++
  "\n" ++
  "Runs one scenario once and prints one bench|... BENCH-RECORD (protocol=1) line.\n" ++
  "Only mode cps is supported for every scenario except native-sync (async or cps) and\n" ++
  "machine-fastpath (async, cps or direct).\n" ++
  "\n" ++
  "Options:\n" ++
  "  --scenario <name>        scenario name (required)\n" ++
  "  --mode <async|cps|direct> mode label (required; async for native-sync and machine-fastpath,\n" ++
  "                           direct only for machine-fastpath)\n" ++
  "  --iterations <N>         total exchanges/operations/rounds N (default 1000; positive)\n" ++
  "  --repeat <R>             1-based repeat label (default 1; positive)\n" ++
  "  --commit <sha>           commit override (default git rev-parse HEAD, else unknown)\n" ++
  "  --workers <N>            executor carrier count, 1..64 (default 1; default 2 for\n" ++
  "                           handoff-matrix; not valid for native-sync or machine-fastpath)\n" ++
  "  --streams <C>            stream count splitting N operations (default 1; positive; N >= C;\n" ++
  "                           not valid for native-sync or machine-fastpath)\n" ++
  "  --variant <inline|shared|mailbox>\n" ++
  "                           dispatch variant (default inline; scenario dispatch only)\n" ++
  "  --outcome-cell <join|cell>\n" ++
  "                           dispatch outcome cell (default join; scenario dispatch only)\n" ++
  "  --arm <spsc|mpsc|channel|home>  handoff-dispatch arm (default spsc)\n" ++
  "  --path <public|ffi>      handoff-dispatch path (default public; ffi requires workers=1,\n" ++
  "                           streams=1 and no explicit --wake)\n" ++
  "  --capacity <C>           handoff capacity 1..65536 (default 8; spsc requires a power of two)\n" ++
  "  --burst <B>              handoff burst 1..64 (default 1)\n" ++
  "  --wake <scheduler|native-poll|external>\n" ++
  "                           handoff-dispatch public wake mode (default scheduler)\n" ++
  "  --route <pinned-to-shared|shared-to-pinned|external>\n" ++
  "                           handoff-matrix route (default pinned-to-shared)\n" ++
  "  --handoff <inline|shared|mailbox|spsc|mpsc>\n" ++
  "                           handoff-matrix handoff (default inline)\n" ++
  "  --contention <0|1>       handoff-matrix contention arm (default 0)\n" ++
  "  --tail <none|close|drain|cancel>\n" ++
  "                           handoff-dispatch/matrix terminal tail (default none)\n" ++
  "  --family <channel|mutex|semaphore>\n" ++
  "                           native-sync family (default channel)\n" ++
  "  --case <contention|parked|cancel|close>\n" ++
  "                           native-sync case (default parked; close is channel only)\n" ++
  "  --waiters <N>            native-sync waiters 1..256 (default 1)\n" ++
  "  --operator <spawn|select|channel|timer>\n" ++
  "                           machine-fastpath operator (default spawn)\n" ++
  "  --list-scenarios         print one scenario line per shape in canonical order\n" ++
  "  --help                   print this help\n" ++
  "\n" ++
  "Every scenario collects one nanosecond latency sample per operation and reports nearest-rank\n" ++
  "p50Ns, p99Ns and p999Ns beside nsPerOp. Optional record fields follow the required fields (after\n" ++
  "loadAfter) in this documented order:\n" ++
  "  dispatch: workers, streams, variant, outcomeCell, dispatched, completed, samples, p50Ns, p99Ns, p999Ns\n" ++
  "    dispatched == completed == N; variant is inline|shared|mailbox; outcomeCell is join|cell.\n" ++
  "  lifecycle-join, lifecycle-rawcell, lifecycle-outcome, lifecycle-spawn-cancel:\n" ++
  "    workers, streams, completed, samples, p50Ns, p99Ns, p999Ns\n" ++
  "    completed == N as a lifecycle completion count.\n" ++
  "  handoff-dispatch: workers, streams, capacity, burst, arm, path, wakeMode, tail, dispatched,\n" ++
  "    completed, samples, p50Ns, p99Ns, p999Ns\n" ++
  "    dispatched == completed == N * burst; path=ffi fixes workers=1, streams=1, wakeMode=none.\n" ++
  "  handoff-matrix: workers, streams, capacity, burst, route, handoff, contention, tail, dispatched,\n" ++
  "    completed, samples, p50Ns, p99Ns, p999Ns\n" ++
  "    dispatched == completed == N * burst; workers >= 2; contention is 0|1.\n" ++
  "  native-sync: family, path, case, waiters, completed, samples, p50Ns, p99Ns, p999Ns\n" ++
  "    path=public; completed == samples == N.\n" ++
  "  machine-fastpath: operator, completed, samples, p50Ns, p99Ns, p999Ns\n" ++
  "    operator is spawn|select|channel|timer; completed == samples == N.\n" ++
  "  Every other optional value is decimal. The dispatch cell outcome is a local measured baseline\n" ++
  "  single-assignment cell holding its value and waiter list under one Std.Mutex, not a runtime\n" ++
  "  primitive claim.\n" ++
  "\n" ++
  "Exit codes: 0 record printed; 1 scenario runtime or verification failure; 2 bad argument,\n" ++
  "invalid knob, unsupported mode or pair, unreadable host metadata, or setup failure. No record is\n" ++
  "printed on exit 1 or 2.\n"

private def parsePositive (flag value : String) : Except String Nat := do
  match String.toNat? value with
  | some n =>
    if n == 0 then .error s!"{flag} must be a positive integer, got {value}"
    else .ok n
  | none => .error s!"{flag} must be a positive integer, got {value}"

private def parseBoundedPositive (flag value : String) (max : Nat) : Except String Nat := do
  let n ← parsePositive flag value
  if n > max then .error s!"{flag} must be between 1 and {max}, got {value}"
  else .ok n

private def parseVariant (flag value : String) : Except String DispatchVariant :=
  match value with
  | "inline" => .ok .inline
  | "shared" => .ok .shared
  | "mailbox" => .ok .mailbox
  | _ => .error s!"{flag} must be inline, shared or mailbox, got {value}"

private def parseOutcomeKind (flag value : String) : Except String OutcomeKind :=
  match value with
  | "join" => .ok .join
  | "cell" => .ok .cell
  | _ => .error s!"{flag} must be join or cell, got {value}"

private def parseCapacity (v : String) : Except String Nat :=
  parseBoundedPositive "--capacity" v 65536

private def parseBurst (v : String) : Except String Nat :=
  parseBoundedPositive "--burst" v 64

private def parseArmValue (v : String) : Except String String :=
  match v with
  | "spsc" | "mpsc" | "channel" | "home" => .ok v
  | _ => .error s!"--arm must be spsc, mpsc, channel or home, got '{v}'"

private def parseLanePathValue (v : String) : Except String String :=
  match v with
  | "public" | "ffi" => .ok v
  | _ => .error s!"--path must be public or ffi, got '{v}'"

private def parseWakeValue (v : String) : Except String String :=
  match v with
  | "scheduler" | "native-poll" | "external" => .ok v
  | _ => .error s!"--wake must be scheduler, native-poll or external, got '{v}'"

private def parseTailValue (v : String) : Except String String :=
  match v with
  | "none" | "close" | "drain" | "cancel" => .ok v
  | _ => .error s!"--tail must be none, close, drain or cancel, got '{v}'"

private def parseRouteValue (v : String) : Except String String :=
  match v with
  | "pinned-to-shared" | "shared-to-pinned" | "external" => .ok v
  | _ => .error s!"--route must be pinned-to-shared, shared-to-pinned or external, got '{v}'"

private def parseHandoffValue (v : String) : Except String String :=
  match v with
  | "inline" | "shared" | "mailbox" | "spsc" | "mpsc" => .ok v
  | _ => .error s!"--handoff must be inline, shared, mailbox, spsc or mpsc, got '{v}'"

private def parseFamilyValue (v : String) : Except String String :=
  match v with
  | "channel" | "mutex" | "semaphore" => .ok v
  | _ => .error s!"--family must be channel, mutex or semaphore, got '{v}'"

private def parseCaseValue (v : String) : Except String String :=
  match v with
  | "contention" | "parked" | "cancel" | "close" => .ok v
  | _ => .error s!"--case must be contention, parked, cancel or close, got '{v}'"

private partial def parseArgs (o : Options) : List String → Except String Options
  | [] => .ok o
  | ["--scenario"] => .error "--scenario needs a value"
  | ["--mode"] => .error "--mode needs a value"
  | ["--iterations"] => .error "--iterations needs a value"
  | ["--repeat"] => .error "--repeat needs a value"
  | ["--commit"] => .error "--commit needs a value"
  | ["--workers"] => .error "--workers needs a value"
  | ["--streams"] => .error "--streams needs a value"
  | ["--variant"] => .error "--variant needs a value"
  | ["--outcome-cell"] => .error "--outcome-cell needs a value"
  | ["--capacity"] => .error "--capacity needs a value"
  | ["--burst"] => .error "--burst needs a value"
  | ["--arm"] => .error "--arm needs a value"
  | ["--path"] => .error "--path needs a value"
  | ["--wake"] => .error "--wake needs a value"
  | ["--tail"] => .error "--tail needs a value"
  | ["--route"] => .error "--route needs a value"
  | ["--handoff"] => .error "--handoff needs a value"
  | ["--contention"] => .error "--contention needs a value"
  | ["--family"] => .error "--family needs a value"
  | ["--case"] => .error "--case needs a value"
  | ["--waiters"] => .error "--waiters needs a value"
  | ["--operator"] => .error "--operator needs a value"
  | "--scenario" :: v :: rest => parseArgs { o with scenario := some v } rest
  | "--mode" :: v :: rest => parseArgs { o with mode := some v } rest
  | "--iterations" :: v :: rest =>
    match parsePositive "--iterations" v with
    | .ok n => parseArgs { o with iterations := n } rest
    | .error msg => .error msg
  | "--repeat" :: v :: rest =>
    match parsePositive "--repeat" v with
    | .ok n => parseArgs { o with repeatCount := n } rest
    | .error msg => .error msg
  | "--commit" :: v :: rest =>
    if (trimText v).isEmpty then .error "--commit needs a nonempty value"
    else parseArgs { o with commit := some v } rest
  | "--workers" :: v :: rest =>
    match parseBoundedPositive "--workers" v 64 with
    | .ok n => parseArgs { o with workers := n, workersExplicit := true } rest
    | .error msg => .error msg
  | "--streams" :: v :: rest =>
    match parsePositive "--streams" v with
    | .ok n => parseArgs { o with streams := n, streamsExplicit := true } rest
    | .error msg => .error msg
  | "--variant" :: v :: rest =>
    match parseVariant "--variant" v with
    | .ok n => parseArgs { o with variant := n, variantExplicit := true } rest
    | .error msg => .error msg
  | "--outcome-cell" :: v :: rest =>
    match parseOutcomeKind "--outcome-cell" v with
    | .ok n => parseArgs { o with outcomeKind := n, outcomeExplicit := true } rest
    | .error msg => .error msg
  | "--capacity" :: v :: rest =>
    match parseCapacity v with
    | .ok n => parseArgs { o with capacity := n, capacityExplicit := true } rest
    | .error msg => .error msg
  | "--burst" :: v :: rest =>
    match parseBurst v with
    | .ok n => parseArgs { o with burst := n, burstExplicit := true } rest
    | .error msg => .error msg
  | "--arm" :: v :: rest =>
    match parseArmValue v with
    | .ok s => parseArgs { o with arm := s, armExplicit := true } rest
    | .error msg => .error msg
  | "--path" :: v :: rest =>
    match parseLanePathValue v with
    | .ok s => parseArgs { o with lanePath := s, pathExplicit := true } rest
    | .error msg => .error msg
  | "--wake" :: v :: rest =>
    match parseWakeValue v with
    | .ok s => parseArgs { o with wake := s, wakeExplicit := true } rest
    | .error msg => .error msg
  | "--tail" :: v :: rest =>
    match parseTailValue v with
    | .ok s => parseArgs { o with tail := s, tailExplicit := true } rest
    | .error msg => .error msg
  | "--route" :: v :: rest =>
    match parseRouteValue v with
    | .ok s => parseArgs { o with route := s, routeExplicit := true } rest
    | .error msg => .error msg
  | "--handoff" :: v :: rest =>
    match parseHandoffValue v with
    | .ok s => parseArgs { o with handoff := s, handoffExplicit := true } rest
    | .error msg => .error msg
  | "--contention" :: v :: rest =>
    match v with
    | "0" => parseArgs { o with contention := 0, contentionExplicit := true } rest
    | "1" => parseArgs { o with contention := 1, contentionExplicit := true } rest
    | _ => .error s!"--contention must be 0 or 1, got '{v}'"
  | "--family" :: v :: rest =>
    match parseFamilyValue v with
    | .ok s => parseArgs { o with family := s, familyExplicit := true } rest
    | .error msg => .error msg
  | "--case" :: v :: rest =>
    match parseCaseValue v with
    | .ok s => parseArgs { o with caseName := s, caseExplicit := true } rest
    | .error msg => .error msg
  | "--waiters" :: v :: rest =>
    match parseBoundedPositive "--waiters" v 256 with
    | .ok n => parseArgs { o with waiters := n, waitersExplicit := true } rest
    | .error msg => .error msg
  | "--operator" :: v :: rest =>
    match v with
    | "spawn" | "select" | "channel" | "timer" =>
      parseArgs { o with operator := v, operatorExplicit := true } rest
    | _ => .error s!"--operator must be spawn, select, channel or timer, got '{v}'"
  | "--list-scenarios" :: rest => parseArgs { o with listScenarios := true } rest
  | "--help" :: rest => parseArgs { o with help := true } rest
  | arg :: _ => .error s!"unknown or incomplete argument '{arg}'"

private def isPowerOfTwo (n : Nat) : Bool :=
  let rec go (fuel k : Nat) : Bool :=
    match fuel with
    | 0 => false
    | fuel' + 1 =>
      if k == 1 then true
      else if k % 2 == 0 then go fuel' (k / 2) else false
  if n == 0 then false else go n n

private def effectiveWorkers (scenario : String) (opts : Options) : Nat :=
  if opts.workersExplicit then opts.workers
  else if scenario == "handoff-matrix" then 2
  else 1

private def handoffTailAllowed (arm tail : String) : Bool :=
  match tail with
  | "none" => arm == "spsc" || arm == "mpsc" || arm == "channel" || arm == "home"
  | "close" => arm == "spsc" || arm == "mpsc" || arm == "channel" || arm == "home"
  | "drain" => arm == "spsc" || arm == "mpsc" || arm == "channel"
  | "cancel" => arm == "spsc"
  | _ => false

private def matrixHandoffTailAllowed (handoff tail : String) : Bool :=
  match tail with
  | "none" => handoff == "inline" || handoff == "shared" || handoff == "mailbox" ||
      handoff == "spsc" || handoff == "mpsc"
  | "close" => handoff == "mailbox" || handoff == "spsc" || handoff == "mpsc"
  | "drain" => handoff == "spsc" || handoff == "mpsc"
  | "cancel" => handoff == "spsc"
  | _ => false

private def validateKnobs (scenario : String) (opts : Options) : Except String Unit := do
  let isHandoffDispatch := scenario == "handoff-dispatch"
  let isHandoffMatrix := scenario == "handoff-matrix"
  let isNativeSync := scenario == "native-sync"
  let isMachineFastpath := scenario == "machine-fastpath"
  let isHandoff := isHandoffDispatch || isHandoffMatrix
  if opts.variantExplicit || opts.outcomeExplicit then
    if scenario != "dispatch" then
      .error "--variant and --outcome-cell are valid for scenario dispatch only"
  if opts.capacityExplicit && !isHandoff then
    .error "--capacity is valid for scenarios handoff-dispatch and handoff-matrix only"
  if opts.burstExplicit && !isHandoff then
    .error "--burst is valid for scenarios handoff-dispatch and handoff-matrix only"
  if opts.armExplicit && !isHandoffDispatch then
    .error "--arm is valid for scenario handoff-dispatch only"
  if opts.pathExplicit && !isHandoffDispatch then
    .error "--path is valid for scenario handoff-dispatch only"
  if opts.wakeExplicit && !isHandoffDispatch then
    .error "--wake is valid for scenario handoff-dispatch only"
  if opts.tailExplicit && !isHandoff then
    .error "--tail is valid for scenarios handoff-dispatch and handoff-matrix only"
  if (opts.routeExplicit || opts.handoffExplicit || opts.contentionExplicit) && !isHandoffMatrix then
    .error "--route, --handoff and --contention are valid for scenario handoff-matrix only"
  if (opts.familyExplicit || opts.caseExplicit || opts.waitersExplicit) && !isNativeSync then
    .error "--family, --case and --waiters are valid for scenario native-sync only"
  if opts.operatorExplicit && !isMachineFastpath then
    .error "--operator is valid for scenario machine-fastpath only"
  if isNativeSync && (opts.workersExplicit || opts.streamsExplicit) then
    .error "--workers and --streams are not supported for scenario native-sync"
  if isMachineFastpath && (opts.workersExplicit || opts.streamsExplicit) then
    .error "--workers and --streams are not supported for scenario machine-fastpath"
  if opts.iterations < opts.streams then
    .error s!"--iterations ({opts.iterations}) must be at least --streams ({opts.streams})"
  if isHandoffDispatch then
    if opts.lanePath == "ffi" then
      if opts.wakeExplicit then
        .error "--wake is not valid with --path ffi (wakeMode is fixed none)"
      if opts.workers != 1 then
        .error "single-thread FFI baseline requires --workers 1"
      if opts.streams != 1 then
        .error "single-thread FFI baseline requires --streams 1"
      if opts.arm == "home" then
        .error "single-thread FFI baseline is not defined for arm home"
    else
      if opts.arm == "home" && (opts.wake == "native-poll" || opts.wake == "external") then
        .error s!"arm home is not supported for wake mode '{opts.wake}'"
    if opts.arm == "spsc" && !isPowerOfTwo opts.capacity then
      .error s!"spsc capacity must be a power of two, got {opts.capacity}"
    if !handoffTailAllowed opts.arm opts.tail then
      .error s!"tail '{opts.tail}' is not supported for arm '{opts.arm}'"
  if isHandoffMatrix then
    if effectiveWorkers scenario opts < 2 then
      .error "handoff-matrix requires --workers >= 2"
    let validHandoff :=
      match opts.route with
      | "pinned-to-shared" => opts.handoff == "inline" || opts.handoff == "shared"
      | "shared-to-pinned" => opts.handoff == "mailbox" || opts.handoff == "spsc" || opts.handoff == "mpsc"
      | "external" => opts.handoff == "inline" || opts.handoff == "spsc" || opts.handoff == "mpsc"
      | _ => false
    if !validHandoff then
      .error s!"handoff '{opts.handoff}' is not valid for route {opts.route}"
    if opts.handoff == "spsc" && !isPowerOfTwo opts.capacity then
      .error s!"spsc capacity must be a power of two, got {opts.capacity}"
    if !matrixHandoffTailAllowed opts.handoff opts.tail then
      .error s!"tail '{opts.tail}' is not supported for handoff '{opts.handoff}'"
  if isNativeSync then
    if opts.caseName == "close" && opts.family != "channel" then
      .error "case close is only supported for family channel"
  .ok ()

private def runScenario (scenario mode : String) (opts : Options) : IO RunResult := do
  let n := opts.iterations
  match scenario with
  | "dispatch" =>
    runDispatch opts.workers opts.streams n opts.variant opts.outcomeKind
  | "lifecycle-join" =>
    runLifecycle "lifecycle-join" opts.workers opts.streams n
  | "lifecycle-rawcell" =>
    runLifecycle "lifecycle-rawcell" opts.workers opts.streams n
  | "lifecycle-outcome" =>
    runLifecycle "lifecycle-outcome" opts.workers opts.streams n
  | "lifecycle-spawn-cancel" =>
    runLifecycle "lifecycle-spawn-cancel" opts.workers opts.streams n
  | "handoff-dispatch" =>
    runHandoffDispatch opts (effectiveWorkers scenario opts)
  | "handoff-matrix" =>
    runHandoffMatrix opts (effectiveWorkers scenario opts)
  | "native-sync" =>
    runNativeSync opts mode
  | "machine-fastpath" =>
    runMachineFastpath opts mode
  | _ => setupError s!"unknown scenario '{scenario}'"

private def runOne (processStart : Nat) (opts : Options) (scenario mode : String) :
    IO UInt32 := do
  let n := opts.iterations
  let rep := opts.repeatCount
  let startTicks ← readSelfTicks
  let cpuinfo ← readRequired "/proc/cpuinfo"
  let cores ← readCores cpuinfo
  let cpuPlatform ← readCpuPlatform cpuinfo
  let kernel ← readKernel
  let pinning ← readPinning
  let commit ← detectCommit opts.commit
  let loadBefore ← readLoadAvg
  let res ← runScenario scenario mode opts
  let loadAfter ← readLoadAvg
  let endTicks ← readSelfTicks
  let endNs ← IO.monoNanosNow
  let userTicks := endTicks.1 - startTicks.1
  let sysTicks := endTicks.2 - startTicks.2
  if endTicks.1 < startTicks.1 || endTicks.2 < startTicks.2 then
    setupError "process CPU tick counters went backwards while measuring"
  let userMs := userTicks * 10
  let sysMs := sysTicks * 10
  let processWallMs := (endNs - processStart) / 1_000_000
  let wallNs := res.wallNs
  let nsPerOp := wallNs / n
  let optionalText :=
    if res.fields.isEmpty then ""
    else "|" ++ String.intercalate "|" (res.fields.map fun (k, v) => s!"{k}={v}")
  IO.println
    (s!"bench|protocol=1|repeat={rep}|scenario={sanitize scenario}|mode={sanitize mode}" ++
     s!"|iterations={n}|wallNs={wallNs}|nsPerOp={nsPerOp}" ++
     s!"|processWallMs={processWallMs}" ++
     s!"|processCpuUserMs={userMs}|processCpuSysMs={sysMs}|processCpuMs={userMs + sysMs}" ++
     s!"|cores={cores}|pinning={pinning}" ++
     s!"|commit={commit}|kernel={kernel}|cpuPlatform={cpuPlatform}" ++
     s!"|loadBefore={loadBefore}|loadAfter={loadAfter}" ++ optionalText)
  (← IO.getStdout).flush
  return 0

def run (args : List String) : IO UInt32 := do
  let processStart ← IO.monoNanosNow
  match parseArgs {} args with
  | .error msg =>
    IO.eprintln s!"perfDispatch: {msg}"
    return 2
  | .ok opts =>
    if opts.help then
      IO.print helpText
      return 0
    if opts.listScenarios then
      for line in listLines do IO.println line
      return 0
    match opts.scenario, opts.mode with
    | some scenario, some mode =>
      match checkPair scenario mode with
      | .error msg =>
        IO.eprintln s!"perfDispatch: {msg}"
        return 2
      | .ok () =>
        match validateKnobs scenario opts with
        | .error msg =>
          IO.eprintln s!"perfDispatch: {msg}"
          return 2
        | .ok () =>
          try
            runOne processStart opts scenario mode
          catch err =>
            let msg := toString err
            if msg.startsWith setupPrefix then
              IO.eprintln s!"perfDispatch: {msg}"
              return 2
            else
              IO.eprintln s!"perfDispatch: scenario {scenario}/{mode} failed: {msg}"
              return 1
    | _, _ =>
      IO.eprintln "perfDispatch: --scenario and --mode are required (or use --list-scenarios / --help)"
      return 2

end LeanIn.Exe.PerfDispatch

public def main (args : List String) : IO UInt32 := LeanIn.Exe.PerfDispatch.run args

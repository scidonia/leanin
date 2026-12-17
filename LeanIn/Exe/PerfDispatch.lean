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
   "N spawn plus cancel cycles with a child parked on never, settlement checked and finalizer count exactly one")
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
    if mode != "cps" then
      .error s!"mode '{mode}' is not supported (expected cps)"
    else if modes.contains mode then
      .ok ()
    else
      .error s!"scenario '{scenario}' does not support mode '{mode}' (supported: {modesText modes})"

private def helpText : String :=
  "Usage: perfDispatch --scenario <dispatch|lifecycle-join|lifecycle-rawcell|lifecycle-outcome|lifecycle-spawn-cancel>\n" ++
  "                    --mode cps [options]\n" ++
  "       perfDispatch --list-scenarios\n" ++
  "       perfDispatch --help\n" ++
  "\n" ++
  "Runs one dispatch or lifecycle shape once and prints one bench|... BENCH-RECORD (protocol=1) line.\n" ++
  "Only mode cps is supported for every scenario.\n" ++
  "\n" ++
  "Options:\n" ++
  "  --scenario <name>        dispatch, lifecycle-join, lifecycle-rawcell, lifecycle-outcome or\n" ++
  "                           lifecycle-spawn-cancel\n" ++
  "  --mode cps               mode label (only cps)\n" ++
  "  --iterations <N>         total exchanges/operations N (default 1000; positive)\n" ++
  "  --repeat <R>             1-based repeat label (default 1; positive)\n" ++
  "  --commit <sha>           commit override (default git rev-parse HEAD, else unknown)\n" ++
  "  --workers <N>            executor carrier count, 1..64 (default 1)\n" ++
  "  --streams <C>            stream count splitting N operations (default 1; positive; N >= C)\n" ++
  "  --variant <inline|shared|mailbox>\n" ++
  "                           dispatch variant (default inline; scenario dispatch only)\n" ++
  "  --outcome-cell <join|cell>\n" ++
  "                           dispatch outcome cell (default join; scenario dispatch only)\n" ++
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
  "  Every other optional value is decimal. The dispatch cell outcome is a local measured baseline\n" ++
  "  single-assignment cell holding its value and waiter list under one Std.Mutex, not a runtime\n" ++
  "  primitive claim.\n" ++
  "\n" ++
  "Exit codes: 0 record printed; 1 scenario runtime or verification failure; 2 bad argument,\n" ++
  "invalid knob, unsupported mode, unreadable host metadata, or setup failure. No record is\n" ++
  "printed on exit 1 or 2.\n"

private structure Options where
  scenario        : Option String := none
  mode            : Option String := none
  iterations      : Nat := 1000
  repeatCount     : Nat := 1
  commit          : Option String := none
  workers         : Nat := 1
  streams         : Nat := 1
  variant         : DispatchVariant := .inline
  outcomeKind     : OutcomeKind := .join
  variantExplicit : Bool := false
  outcomeExplicit : Bool := false
  listScenarios   : Bool := false
  help            : Bool := false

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
    | .ok n => parseArgs { o with workers := n } rest
    | .error msg => .error msg
  | "--streams" :: v :: rest =>
    match parsePositive "--streams" v with
    | .ok n => parseArgs { o with streams := n } rest
    | .error msg => .error msg
  | "--variant" :: v :: rest =>
    match parseVariant "--variant" v with
    | .ok n => parseArgs { o with variant := n, variantExplicit := true } rest
    | .error msg => .error msg
  | "--outcome-cell" :: v :: rest =>
    match parseOutcomeKind "--outcome-cell" v with
    | .ok n => parseArgs { o with outcomeKind := n, outcomeExplicit := true } rest
    | .error msg => .error msg
  | "--list-scenarios" :: rest => parseArgs { o with listScenarios := true } rest
  | "--help" :: rest => parseArgs { o with help := true } rest
  | arg :: _ => .error s!"unknown or incomplete argument '{arg}'"

private def validateKnobs (scenario : String) (opts : Options) : Except String Unit := do
  if opts.iterations < opts.streams then
    .error s!"--iterations ({opts.iterations}) must be at least --streams ({opts.streams})"
  if scenario != "dispatch" && (opts.variantExplicit || opts.outcomeExplicit) then
    .error "--variant and --outcome-cell are valid for scenario dispatch only"
  .ok ()

private def runScenario (scenario _mode : String) (opts : Options) : IO RunResult := do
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

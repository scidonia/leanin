module

import LeanIn
import LeanIn.Async

/-!
# `lake exe perfBench` — the runtime's own benchmark shapes on the BENCH-RECORD protocol

One invocation runs exactly one scenario in exactly one mode and prints one `bench|...` record line.
Setup (executor, carriers, clock, channels, gates) lies outside the measured span; the span covers
the scenario loop's own execution. The record grammar and field meanings are documented in
`bench/PROTOCOL.md`; `bench/runtime.sh` is the driver that repeats invocations and pins CPUs.
-/

open LeanIn

namespace LeanIn.Exe.PerfBench

private def setupPrefix : String := "setup: "

private def setupError {α : Type} (msg : String) : IO α :=
  throw (IO.userError (setupPrefix ++ msg))

/-! ## Small shared helpers -/

/-- A one-shot gate: a mutex-guarded flag and a condition variable. -/
private structure Event where
  flag : Std.Mutex Bool
  cv   : Std.Condvar

private def Event.new : IO Event := do
  return { flag := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.flag.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.flag.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def setFailure (m : Std.Mutex (Option String)) (msg : String) : IO Unit :=
  m.atomically do
    if (← get).isNone then set (some msg)

private def getFailure (m : Std.Mutex (Option String)) : IO (Option String) :=
  m.atomically do return (← get)

private def sanitize (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if c == '|' then '/' else if c == '\n' || c == '\r' then ' ' else c)

/-- Per-operation nanosecond samples for latency percentiles. Collection is disabled for runs
that do not report percentiles, so the timing loops pay only a boolean test per operation. -/
private structure Samples where
  data    : Std.Mutex (Array Nat)
  enabled : Bool

private def Samples.new (enabled : Bool) : IO Samples := do
  let data ← Std.Mutex.new (#[] : Array Nat)
  return { data := data, enabled := enabled }

private def Samples.stamp (s : Samples) : IO Nat :=
  if s.enabled then IO.monoNanosNow else pure 0

private def Samples.finish (s : Samples) (start : Nat) : IO Unit :=
  if s.enabled then do
    let now ← IO.monoNanosNow
    let delta := if now >= start then now - start else 0
    s.data.atomically do set ((← get).push delta)
  else pure ()

private def Samples.take (s : Samples) : IO (Array Nat) :=
  s.data.atomically do return (← get)

/-- Nearest-rank percentile over a sorted sample array: index
`min(N-1, ceil(p/d * N) - 1)`. -/
private def percentileNat (sorted : Array Nat) (p d : Nat) : Nat :=
  let n := sorted.size
  if n == 0 then 0
  else
    let rank := (p * n + d - 1) / d
    let idx := min (n - 1) (if rank == 0 then 0 else rank - 1)
    sorted.getD idx 0

private def latencySuffix (samples : Array Nat) : String :=
  let sorted := samples.qsort (fun a b => a < b)
  let p50 := percentileNat sorted 50 100
  let p99 := percentileNat sorted 99 100
  let p999 := percentileNat sorted 999 1000
  s!"|samples={samples.size}|p50Ns={p50}|p99Ns={p99}|p999Ns={p999}"

/-- The resolved per-invocation knobs after scenario-specific validation. -/
private structure Config where
  carriers       : Nat := 1
  waiters        : Nat := 1
  saturator      : Nat := 0
  saturatorSpins : Nat := 10000
  stage          : String := "full"
  latency        : Bool := false

private def isWakeScenario (s : String) : Bool :=
  s == "wake-same-carrier" || s == "wake-cross-worker" ||
    s == "wake-owner-lane" || s == "wake-timer"

private def isNewScenario (s : String) : Bool :=
  s == "carrier-scaling" || s == "worker0-contention" || isWakeScenario s

private def scenarioRequiresTwoCarriers (s : String) : Bool :=
  s == "cross-worker-wake" || s == "owner-lane" ||
    s == "worker0-contention" || s == "wake-cross-worker"

private def trimText (s : String) : String := s.trimAscii.toString

private def dropPrefix (s pre : String) : String :=
  if s.startsWith pre then (s.drop pre.length).toString else s

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def withSampleE {α : Type} (samples : Samples) (act : Task.EAsync IO.Error α) :
    Task.EAsync IO.Error α :=
  if samples.enabled then do
    let s0 ← eIO samples.stamp
    let v ← act
    let _ ← eIO (samples.finish s0)
    return v
  else act

private def withSampleVm {α : Type} (samples : Samples) (act : Runtime.VM α) : Runtime.VM α :=
  if samples.enabled then do
    let s0 ← (monadLift (samples.stamp : IO Nat) : Runtime.VM Nat)
    let v ← act
    let _ ← (monadLift (samples.finish s0 : IO Unit) : Runtime.VM Unit)
    return v
  else act

private def runAsyncRoot (carriers : Nat) (prog : Task.EAsync IO.Error Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 carriers
  match ← Runtime.run e prog with
  | .ok v => pure v
  | .error err => throw err

private def runVirtualRoot (hc : Runtime.HarnessClock) (e : Runtime.Executor 256)
    (prog : Task.EAsync IO.Error Nat) : IO Nat := do
  match ← Runtime.runVirtual hc e prog with
  | .ok v => pure v
  | .error err => throw err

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

/-! ## Compiled `async def` machines -/

async def spawnChild (u : Unit) : Unit := do
  return ()

async def spawnJoinLoop (u : Unit) (push : Task.Item → BaseIO Unit) (n : Nat)
    (samples : Samples) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
    if samples.enabled then
      let s0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO samples.stamp))
      let cell : LeanIn.Runtime.RawCell (Except IO.Error Unit) := await (spawnChild.spawn push ())
      let res : Except IO.Error Unit := await (LeanIn.Runtime.RawCell.await cell)
      match res with
      | .ok v =>
          let _ok := v
      | .error e =>
          throw e
      await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (samples.finish s0)))
    else
      let cell : LeanIn.Runtime.RawCell (Except IO.Error Unit) := await (spawnChild.spawn push ())
      let res : Except IO.Error Unit := await (LeanIn.Runtime.RawCell.await cell)
      match res with
      | .ok v =>
          let _ok := v
      | .error e =>
          throw e
    let _i := _i + 1
  let t1 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  return t1 - t0

async def awaitJoinMachine (u : Unit) (push : Task.Item → BaseIO Unit)
    (h : Task.Task Nat) : Nat := do
  let v : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await h))
  return v

async def channelLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (ch : Task.Sync.Channel Nat) (n : Nat) (samples : Samples) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
    if samples.enabled then
      let s0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO samples.stamp))
      let sendRes : Task.Sync.SendResult :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch _i))
      match sendRes with
      | .sent =>
          let _ok := sendRes
      | _ =>
          throw (IO.userError "channel: send did not report sent")
      let got : Task.Sync.RecvResult Nat :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.recv ch))
      match got with
      | .value v =>
          if v == _i then
            let _ok := v
          else
            throw (IO.userError s!"channel: received {v}, expected {_i}")
      | _ =>
          throw (IO.userError "channel: receive did not return a value")
      await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (samples.finish s0)))
    else
      let sendRes : Task.Sync.SendResult :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch _i))
      match sendRes with
      | .sent =>
          let _ok := sendRes
      | _ =>
          throw (IO.userError "channel: send did not report sent")
      let got : Task.Sync.RecvResult Nat :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.recv ch))
      match got with
      | .value v =>
          if v == _i then
            let _ok := v
          else
            throw (IO.userError s!"channel: received {v}, expected {_i}")
      | _ =>
          throw (IO.userError "channel: receive did not return a value")
    let _i := _i + 1
  let t1 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  return t1 - t0

async def mutexLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (m : Task.Sync.Mutex) (n : Nat) (samples : Samples) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
    if samples.enabled then
      let s0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO samples.stamp))
      let locked : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Mutex.lock m))
      Task.Sync.Mutex.unlock m push
      await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (samples.finish s0)))
    else
      let locked : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Mutex.lock m))
      Task.Sync.Mutex.unlock m push
    let _i := _i + 1
  let t1 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  return t1 - t0

async def semaphoreLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (s : Task.Sync.Semaphore) (n : Nat) (samples : Samples) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
    if samples.enabled then
      let s0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO samples.stamp))
      let got : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Semaphore.acquire s))
      Task.Sync.Semaphore.release s push
      await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (samples.finish s0)))
    else
      let got : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Semaphore.acquire s))
      Task.Sync.Semaphore.release s push
    let _i := _i + 1
  let t1 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  return t1 - t0

async def timerLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (clock : Runtime.Clock) (n : Nat) (samples : Samples) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
    if samples.enabled then
      let s0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO samples.stamp))
      let slept : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
      await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (samples.finish s0)))
    else
      let slept : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
    let _i := _i + 1
  let t1 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  return t1 - t0

/-- A child computation whose finalizer increments `counter` once and whose body resolves `started` before
parking forever. The wrapper registers the finalizer before the body's first step runs, so awaiting
`started` establishes that the finalizer is registered. -/
private def cancelableChild (started : Task.Task Unit) (counter : Std.Mutex Nat)
    (push : Task.Item → BaseIO Unit) : Task.Async String :=
  Task.Async.«finally»
    (do
      let _ ← Task.Async.ofIO (Task.Join.resolve started.cell push ())
      (Runtime.Time.never : Task.Async String))
    (Task.Async.ofIO (counter.atomically do set ((← get) + 1)))

async def cancelLoop (u : Unit) (push : Task.Item → BaseIO Unit) (n : Nat)
    (samples : Samples) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
    if samples.enabled then
      let s0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO samples.stamp))
      let startedCell : Task.Join Unit :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (Task.Join.new : IO (Task.Join Unit))))
      let startedToken : Task.Cancel :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (Task.Cancel.new : IO Task.Cancel)))
      let _started : Task.Task Unit := ⟨startedCell, startedToken⟩
      let counter : Std.Mutex Nat :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))))
      let childBody : Task.Async String := cancelableChild _started counter push
      let child : Task.Task String :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.spawn childBody))
      let _startedWait : Unit :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await _started))
      Task.Task.cancel child push "cancelled"
      let got : String :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await child))
      if got != "cancelled" then
        throw (IO.userError "cancellation-cleanup: child did not settle cancelled")
      let count : Nat :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (counter.atomically do return (← get))))
      if count != 1 then
        throw (IO.userError "cancellation-cleanup: finalizer count is not 1")
      await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (samples.finish s0)))
    else
      let startedCell : Task.Join Unit :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (Task.Join.new : IO (Task.Join Unit))))
      let startedToken : Task.Cancel :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (Task.Cancel.new : IO Task.Cancel)))
      let _started : Task.Task Unit := ⟨startedCell, startedToken⟩
      let counter : Std.Mutex Nat :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))))
      let childBody : Task.Async String := cancelableChild _started counter push
      let child : Task.Task String :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.spawn childBody))
      let _startedWait : Unit :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await _started))
      Task.Task.cancel child push "cancelled"
      let got : String :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await child))
      if got != "cancelled" then
        throw (IO.userError "cancellation-cleanup: child did not settle cancelled")
      let count : Nat :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (counter.atomically do return (← get))))
      if count != 1 then
        throw (IO.userError "cancellation-cleanup: finalizer count is not 1")
    let _i := _i + 1
  let t1 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  return t1 - t0

/-! ## Scenarios -/

private def runCalibration (n : Nat) (samples : Samples) : IO Nat := do
  let t0 ← IO.monoNanosNow
  for _ in [0:n] do
    let s0 ← samples.stamp
    let t ← IO.asTask (pure () : IO Unit) _root_.Task.Priority.default
    match ← IO.wait t with
    | .ok () => pure ()
    | .error err => throw err
    samples.finish s0
  let t1 ← IO.monoNanosNow
  return t1 - t0

private def spawnJoinCpsOp : Task.EAsync IO.Error Unit := do
  let h ← eAsync (Task.Async.spawn (Task.Async.ofIO (pure () : IO Unit)))
  let _ ← eAsync (Task.Async.await h)
  pure ()

private def spawnJoinCpsProgram (n : Nat) (samples : Samples) : Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← withSampleE samples spawnJoinCpsOp
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def runSpawnJoin (cfg : Config) (mode : String) (n : Nat) (samples : Samples) : IO Nat := do
  match mode with
  | "async" =>
    let e ← Sched.Executor.new Task.Item 256 cfg.carriers
    match ← Runtime.run e (spawnJoinLoop () (Runtime.sharedPush e) n samples) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" => runAsyncRoot cfg.carriers (spawnJoinCpsProgram n samples)
  | _ => throw (IO.userError s!"spawn-join: unsupported mode {mode}")

private structure WakeCase where
  handle    : Task.Task Nat
  value     : Nat
  parked    : Event
  done      : Event
  senderDone : Event
  result    : Std.Mutex (Option (Except IO.Error Nat))
  failure   : Std.Mutex (Option String)

private def WakeCase.new (value : Nat) : IO WakeCase := do
  let cell ← Task.Join.new (α := Nat)
  let token ← Task.Cancel.new
  return {
    handle := ⟨cell, token⟩, value := value,
    parked := ← Event.new, done := ← Event.new, senderDone := ← Event.new,
    result := ← Std.Mutex.new none, failure := ← Std.Mutex.new none }

private def runCrossWorkerWake (cfg : Config) (mode : String) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let carriers ← Runtime.startCarriers e cfg.carriers
  let cases ← (List.range n).mapM fun i => WakeCase.new (i + 1)
  let senderCancel ← Task.Cancel.new
  let recvProgFor (c : WakeCase) : Task.EAsync IO.Error Nat :=
    match mode with
    | "async" => awaitJoinMachine () (Runtime.sharedPush e) c.handle
    | "cps" => Task.EAsync.ofAsync (Task.Async.await c.handle)
    | _ => Task.EAsync.ofAsync (pure (0 : Nat))
  let runCase (c : WakeCase) : IO Unit := do
    let recvDone : Except IO.Error Nat → Task.Ctx → IO Unit := fun r _ => do
      c.result.atomically do set (some r)
      Event.signal c.done
    let recvProg := recvProgFor c
    e.pushPinnedRaw 0 (Task.Item.ofIndexed (some c.handle.token)
      (fun idx => Runtime.fired c.handle.token e recvProg recvDone idx))
    e.pushPinnedRaw 0 (Task.Item.ofAction (Event.signal c.parked))
    Event.wait c.parked
    let senderProg : Task.EAsync IO.Error Unit := do
      let push ← eAsync Task.Async.push
      let _ ← eIO (Task.Join.resolve c.handle.cell push c.value)
      pure ()
    let senderDone : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
      match r with
      | .ok () => pure ()
      | .error err => setFailure c.failure (toString err)
      Event.signal c.senderDone
    e.pushPinnedRaw 1 (Task.Item.ofIndexed (some senderCancel)
      (fun idx => Runtime.fired senderCancel e senderProg senderDone idx))
    Event.wait c.done
    Event.wait c.senderDone
    match ← getFailure c.failure with
    | some msg => throw (IO.userError s!"cross-worker-wake: {msg}")
    | none => pure ()
    match ← c.result.atomically do return (← get) with
    | some (.ok v) =>
      if v != c.value then
        throw (IO.userError s!"cross-worker-wake: got {v}, expected {c.value}")
    | some (.error err) => throw (IO.userError s!"cross-worker-wake: receiver failed: {err}")
    | none => throw (IO.userError "cross-worker-wake: receiver produced no result")
  let t0 ← IO.monoNanosNow
  let t1 ← try
      for c in cases do
        let s0 ← samples.stamp
        runCase c
        samples.finish s0
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private def channelCpsOp (ch : Task.Sync.Channel Nat) (i : Nat) : Task.EAsync IO.Error Unit := do
  let sendRes ← eAsync (Task.Sync.Channel.send ch i)
  match sendRes with
  | .sent => pure ()
  | _ => throw (.userError "channel: send did not report sent")
  let got ← eAsync (Task.Sync.Channel.recv ch)
  match got with
  | .value v =>
    if v == i then pure () else throw (.userError s!"channel: received {v}, expected {i}")
  | _ => throw (.userError "channel: receive did not return a value")
  pure ()

private def channelCpsProgram (ch : Task.Sync.Channel Nat) (n : Nat) (samples : Samples) :
    Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for i in [0:n] do
    let _ ← withSampleE samples (channelCpsOp ch i)
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def runChannel (cfg : Config) (mode : String) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let ch ← Task.Sync.Channel.new Nat 1
  match mode with
  | "async" =>
    match ← Runtime.run e (channelLoop () (Runtime.sharedPush e) ch n samples) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" =>
    match ← Runtime.run e (channelCpsProgram ch n samples) with
    | .ok v => pure v
    | .error err => throw err
  | _ => throw (IO.userError s!"channel: unsupported mode {mode}")

private def mailboxProgram (n : Nat) (samples : Samples) : Task.EAsync IO.Error Nat := do
  let h ← eIO (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 1)
  let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
    fun _ a => pure (Runtime.ParkedLane.Step.continue (a + 1))
  let lane ← Runtime.ParkedLane.attach h step
  let t0 ← eIO IO.monoNanosNow
  for i in [0:n] do
    let input := i + 1
    let _ ← withSampleE samples (do
      let r ← eAsync (Runtime.ParkedLane.Home.offer h input)
      match r with
      | .offered ticket =>
        let v ← Runtime.ParkedLane.Ticket.await ticket
        if v == input + 1 then pure ()
        else throw (.userError s!"mailbox: ticket value {v}, expected {input + 1}")
      | .closed => throw (.userError "mailbox: home closed")
      | .full => throw (.userError "mailbox: offer returned full")
      pure ())
    pure ()
  let t1 ← eIO IO.monoNanosNow
  let _ ← eIO (Runtime.ParkedLane.Home.close h)
  let ex ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane)
  match ex with
  | .closed => pure ()
  | _ => throw (.userError "mailbox: attached lane did not exit closed")
  return t1 - t0

private def runMailbox (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  match ← Runtime.runFresh e (mailboxProgram n samples) with
  | .ok v => pure v
  | .error err => throw err

private def mutexCpsProgram (push : Task.Item → BaseIO Unit) (m : Task.Sync.Mutex)
    (n : Nat) (samples : Samples) : Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← withSampleE samples (do
      let _ ← eAsync (Task.Sync.Mutex.lock m)
      let _ ← eIO (Task.Sync.Mutex.unlock m push)
      pure ())
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def semaphoreCpsProgram (push : Task.Item → BaseIO Unit) (s : Task.Sync.Semaphore)
    (n : Nat) (samples : Samples) : Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← withSampleE samples (do
      let _ ← eAsync (Task.Sync.Semaphore.acquire s)
      let _ ← eIO (Task.Sync.Semaphore.release s push)
      pure ())
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def runMutex (cfg : Config) (mode : String) (n : Nat) (samples : Samples) : IO Nat := do
  match mode with
  | "async" =>
    let e ← Sched.Executor.new Task.Item 256 cfg.carriers
    let m ← Task.Sync.Mutex.new
    match ← Runtime.run e (mutexLoop () (Runtime.sharedPush e) m n samples) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" =>
    let e ← Sched.Executor.new Task.Item 256 cfg.carriers
    let m ← Task.Sync.Mutex.new
    match ← Runtime.run e (mutexCpsProgram (Runtime.sharedPush e) m n samples) with
    | .ok v => pure v
    | .error err => throw err
  | _ => throw (IO.userError s!"mutex: unsupported mode {mode}")

private def runSemaphore (cfg : Config) (mode : String) (n : Nat) (samples : Samples) : IO Nat := do
  match mode with
  | "async" =>
    let e ← Sched.Executor.new Task.Item 256 cfg.carriers
    let s ← Task.Sync.Semaphore.new 1
    match ← Runtime.run e (semaphoreLoop () (Runtime.sharedPush e) s n samples) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" =>
    let e ← Sched.Executor.new Task.Item 256 cfg.carriers
    let s ← Task.Sync.Semaphore.new 1
    match ← Runtime.run e (semaphoreCpsProgram (Runtime.sharedPush e) s n samples) with
    | .ok v => pure v
    | .error err => throw err
  | _ => throw (IO.userError s!"semaphore: unsupported mode {mode}")

private def timerCpsProgram (clock : Runtime.Clock) (n : Nat) (samples : Samples) :
    Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← withSampleE samples (do
      let _ ← eAsync (Runtime.Time.sleep clock 1)
      pure ())
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def timerVmMachine (clock : Runtime.Clock) (n : Nat) (samples : Samples) : Runtime.VM Nat := do
  let t0 ← (monadLift (IO.monoNanosNow : IO Nat) : Runtime.VM Nat)
  for _ in [0:n] do
    let _ ← withSampleVm samples (Runtime.VM.sleep clock 1 : Runtime.VM Unit)
    pure ()
  let t1 ← (monadLift (IO.monoNanosNow : IO Nat) : Runtime.VM Nat)
  return t1 - t0

private def timerVmProgram (clock : Runtime.Clock) (n : Nat) (samples : Samples) :
    Task.EAsync IO.Error Nat :=
  ⟨fun k ctx => do
    let cell : Runtime.RawCell Nat ← Runtime.RawCell.new
    Runtime.VM.runToCell (timerVmMachine clock n samples) cell
    Runtime.RawCell.await cell (fun v => k (.ok v) ctx)⟩

private def runTimer (cfg : Config) (mode : String) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clockWithWake hc (Runtime.sharedPush e)
  let result ← match mode with
    | "async" => Runtime.runVirtual hc e (timerLoop () (Runtime.sharedPush e) clock n samples)
    | "cps" => Runtime.runVirtual hc e (timerCpsProgram clock n samples)
    | "vm" => Runtime.runVirtual hc e (timerVmProgram clock n samples)
    | _ => throw (IO.userError s!"timer: unsupported mode {mode}")
  match result with
  | .ok elapsed =>
    let now ← Runtime.HarnessClock.now hc
    if now != n * 1_000_000 then
      throw (IO.userError s!"timer: virtual clock advanced to {now}, expected {n * 1_000_000}")
    pure elapsed
  | .error err => throw err

private def runPinnedLane (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new UInt64 256 cfg.carriers
  let t0 ← IO.monoNanosNow
  for k in [0:n] do
    let s0 ← samples.stamp
    let id := UInt64.ofNat (k + 1)
    e.pushPinnedRaw 0 id
    match ← e.takePinned 0 with
    | some got =>
      if got != id then
        throw (IO.userError s!"pinned-lane: took {got}, expected {id}")
    | none => throw (IO.userError "pinned-lane: takePinned returned none")
    samples.finish s0
  let t1 ← IO.monoNanosNow
  return t1 - t0

private structure OwnerCase where
  ch        : Task.Sync.Channel Nat
  value     : Nat
  parked    : Event
  done      : Event
  wakerDone : Event
  recv      : Std.Mutex (Option (Task.Sync.RecvResult Nat × Nat))
  failure   : Std.Mutex (Option String)

private def OwnerCase.new (value : Nat) : IO OwnerCase := do
  let ch ← Task.Sync.Channel.new Nat 1
  return {
    ch := ch, value := value,
    parked := ← Event.new, done := ← Event.new, wakerDone := ← Event.new,
    recv := ← Std.Mutex.new none, failure := ← Std.Mutex.new none }

private partial def waitCarrierOwnerTid (carriers : Runtime.Carriers 256) (worker : Nat)
    (fuel : Nat) : IO Nat := do
  let rows ← carriers.loopObservations
  match (rows.find? (fun r => r.workerIndex == worker)).bind (fun r => r.ownerTid) with
  | some tid => pure tid
  | none =>
    if fuel == 0 then
      setupError s!"carrier {worker} did not record its owner thread id within the bound"
    else
      IO.sleep 1
      waitCarrierOwnerTid carriers worker (fuel - 1)

private def runOwnerLane (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let carriers ← Runtime.startCarriers e cfg.carriers
  let ownerTid ← waitCarrierOwnerTid carriers 0 10000
  let cases ← (List.range n).mapM fun i => OwnerCase.new (i + 1)
  let wakerCancel ← Task.Cancel.new
  let runCase (c : OwnerCase) : IO Unit := do
    let recvDone : Except IO.Error (Task.Sync.RecvResult Nat) → Task.Ctx → IO Unit :=
      fun r _ => do
        let tid := (← IO.getTID).toNat
        match r with
        | .ok res => c.recv.atomically do set (some (res, tid))
        | .error err => setFailure c.failure (toString err)
        Event.signal c.done
    let recvProg : Task.EAsync IO.Error (Task.Sync.RecvResult Nat) :=
      Task.EAsync.ofAsync (Task.Sync.Channel.recv c.ch)
    let recvCancel ← Task.Cancel.new
    e.pushPinnedRaw 0 (Task.Item.ofIndexed (some recvCancel)
      (fun idx => Runtime.fired recvCancel e recvProg recvDone idx))
    e.pushPinnedRaw 0 (Task.Item.ofAction (Event.signal c.parked))
    Event.wait c.parked
    let wakerProg : Task.EAsync IO.Error Unit := do
      let r ← eAsync (Task.Sync.Channel.send c.ch c.value)
      if r == .sent then pure () else throw (.userError "owner-lane: send did not report sent")
    let wakerDone : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
      match r with
      | .ok () => pure ()
      | .error err => setFailure c.failure (toString err)
      Event.signal c.wakerDone
    e.pushPinnedRaw 1 (Task.Item.ofIndexed (some wakerCancel)
      (fun idx => Runtime.fired wakerCancel e wakerProg wakerDone idx))
    Event.wait c.done
    Event.wait c.wakerDone
    match ← getFailure c.failure with
    | some msg => throw (IO.userError s!"owner-lane: {msg}")
    | none => pure ()
    match ← c.recv.atomically do return (← get) with
    | some (res, tid) =>
      match res with
      | .value v =>
        if v != c.value then
          throw (IO.userError s!"owner-lane: received {v}, expected {c.value}")
      | _ => throw (IO.userError "owner-lane: receive did not return a value")
      if tid != ownerTid then
        throw (IO.userError s!"owner-lane: retry ran on tid {tid}, expected owner tid {ownerTid}")
    | none => throw (IO.userError "owner-lane: receiver produced no result")
  let t0 ← IO.monoNanosNow
  let t1 ← try
      for c in cases do
        let s0 ← samples.stamp
        runCase c
        samples.finish s0
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private def cancelCpsProgram (e : Runtime.Executor 256) (n : Nat) (samples : Samples) :
    Task.EAsync IO.Error Nat := do
  let push : Task.Item → BaseIO Unit := Runtime.sharedPush e
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← withSampleE samples (do
      let startedCell : Task.Join Unit ← eIO (Task.Join.new (α := Unit))
      let startedToken : Task.Cancel ← eIO Task.Cancel.new
      let started : Task.Task Unit := ⟨startedCell, startedToken⟩
      let counter : Std.Mutex Nat ← eIO (Std.Mutex.new (0 : Nat))
      let childBody : Task.Async String := cancelableChild started counter push
      let child ← eAsync (Task.Async.spawn childBody)
      let _ ← eAsync (Task.Async.await started)
      let _ ← eIO (Task.Task.cancel child push "cancelled")
      let got : String ← eAsync (Task.Async.await child)
      if got != "cancelled" then
        throw (.userError "cancellation-cleanup: child did not settle cancelled")
      let count : Nat ← eIO (counter.atomically do return (← get))
      if count != 1 then
        throw (.userError "cancellation-cleanup: finalizer count is not 1")
      pure ())
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def cancelVmProgram (e : Runtime.Executor 256) (hc : Runtime.HarnessClock)
    (clock : Runtime.Clock) (n : Nat) (samples : Samples) : Task.EAsync IO.Error Nat := do
  let push : Task.Item → BaseIO Unit := Runtime.sharedPush e
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← withSampleE samples (do
      let scope ← eIO Runtime.Scope.new
      let counter : Std.Mutex Nat ← eIO (Std.Mutex.new (0 : Nat))
      let _ ← eIO (Runtime.Scope.onExit scope (counter.atomically do set ((← get) + 1)))
      let startedCell : Task.Join Unit ← eIO (Task.Join.new (α := Unit))
      let startedToken : Task.Cancel ← eIO Task.Cancel.new
      let started : Task.Task Unit := ⟨startedCell, startedToken⟩
      let childProg : Task.Async (Runtime.Outcome Unit) :=
        ⟨fun k ctx => do
          let vm : Runtime.VM Unit := do
            let _ ← (monadLift (Task.Join.resolve startedCell push () : IO Unit) : Runtime.VM Unit)
            (Runtime.VM.sleep clock 60000 : Runtime.VM Unit)
          Runtime.VM.runAsyncScoped scope (Runtime.VM.requestScope vm)
            (fun outcome => k outcome ctx)⟩
      let child ← eAsync (Task.Async.spawn childProg)
      let _ ← eAsync (Task.Async.await started)
      let _ ← eIO (Runtime.Scope.cancelNow scope)
      let outcome : Runtime.Outcome Unit ← eAsync (Task.Async.await child)
      match outcome with
      | .aborted _ => pure ()
      | _ => throw (.userError "cancellation-cleanup: VM sleep did not end aborted")
      let count1 : Nat ← eIO (counter.atomically do return (← get))
      if count1 != 1 then
        throw (.userError "cancellation-cleanup: VM cleanup count is not 1")
      let _ ← eIO (Runtime.Scope.cancelNow scope)
      let _ ← eIO (Runtime.Scope.exit scope)
      let count2 : Nat ← eIO (counter.atomically do return (← get))
      if count2 != 1 then
        throw (.userError "cancellation-cleanup: VM cleanup ran more than once")
      pure ())
    pure ()
  let t1 ← eIO IO.monoNanosNow
  let pending ← eIO (Runtime.HarnessClock.pending hc)
  if pending != 0 then
    throw (.userError "cancellation-cleanup: virtual timer was not retired")
  return t1 - t0

private def runCancellation (cfg : Config) (mode : String) (n : Nat) (samples : Samples) : IO Nat := do
  match mode with
  | "async" =>
    let e ← Sched.Executor.new Task.Item 256 cfg.carriers
    match ← Runtime.run e (cancelLoop () (Runtime.sharedPush e) n samples) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" =>
    let e ← Sched.Executor.new Task.Item 256 cfg.carriers
    match ← Runtime.run e (cancelCpsProgram e n samples) with
    | .ok v => pure v
    | .error err => throw err
  | "vm" =>
    let e ← Sched.Executor.new Task.Item 256 cfg.carriers
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    runVirtualRoot hc e (cancelVmProgram e hc clock n samples)
  | _ => throw (IO.userError s!"cancellation-cleanup: unsupported mode {mode}")

/-! ## New runtime instruments -/

private def pushAction (e : Runtime.Executor 256) (worker : Nat) (act : IO Unit) : IO Unit := do
  e.pushPinnedRaw worker (Task.Item.ofAction act)

private def pushFired {α : Type} (e : Runtime.Executor 256) (worker : Nat)
    (cancel : Task.Cancel) (prog : Task.EAsync IO.Error α)
    (done : Except IO.Error α → Task.Ctx → IO Unit) : IO Unit := do
  e.pushPinnedRaw worker (Task.Item.ofIndexed (some cancel)
    (fun idx => Runtime.fired cancel e prog done idx))

private def resolveLocalProgram (cell : Task.Join Nat) (value : Nat) :
    Task.EAsync IO.Error Unit := do
  let push ← eAsync Task.Async.push
  let _ ← eIO (Task.Join.resolve cell push value)
  pure ()

private def resolvePushProgram (push : Task.Item → BaseIO Unit) (cell : Task.Join Nat)
    (value : Nat) : Task.EAsync IO.Error Unit := do
  let _ ← eIO (Task.Join.resolve cell push value)
  pure ()

private def awaitJoinValueProgram (handle : Task.Task Nat) (sink : Std.Mutex (Option Nat)) :
    Task.EAsync IO.Error Unit := do
  let v ← eAsync (Task.Async.await handle)
  let _ ← eIO (sink.atomically do set (some v))
  pure ()

private structure JoinWaiterCase where
  doneEv   : Event
  parkedEv : Event
  result   : Std.Mutex (Option Nat)
  cancel   : Task.Cancel

private def JoinWaiterCase.new : IO JoinWaiterCase := do
  let doneEv ← Event.new
  let parkedEv ← Event.new
  let result ← Std.Mutex.new (none : Option Nat)
  let cancel ← Task.Cancel.new
  return { doneEv := doneEv, parkedEv := parkedEv, result := result, cancel := cancel }

private def joinWaiterDone (c : JoinWaiterCase) (failure : Std.Mutex (Option String)) :
    Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
  match r with
  | .ok () => pure ()
  | .error err => setFailure failure (toString err)
  Event.signal c.doneEv

private def launchJoinWaiter (e : Runtime.Executor 256) (worker : Nat)
    (handle : Task.Task Nat) (c : JoinWaiterCase)
    (failure : Std.Mutex (Option String)) : IO Unit :=
  pushFired e worker c.cancel (awaitJoinValueProgram handle c.result)
    (joinWaiterDone c failure)

private def checkJoinWaiter (c : JoinWaiterCase) (expected : Nat) (label : String) : IO Unit := do
  match ← c.result.atomically do return (← get) with
  | some v =>
    if v != expected then
      throw (IO.userError s!"{label}: got {v}, expected {expected}")
  | none => throw (IO.userError s!"{label}: waiter produced no value")

private structure WakeOps where
  pushWaiters : IO Unit
  pushParked  : IO Unit
  waitParked  : IO Unit
  pushWake    : IO Unit
  waitResumed : IO Unit
  cleanup     : IO Unit

/-- One iteration of a wake scenario in the selected stage: `full` = placement + park + wake +
resume; `park` = placement through parked observation; `placement` = enqueue/placement only;
`wake` = already-parked waiter woken through resumed observation. Each stage sample is one
operation; the cleanup after the measured span completes and drains the operation. -/
private def runWakeStage (stage : String) (samples : Samples) (ops : WakeOps) : IO Unit := do
  match stage with
  | "placement" =>
    let s0 ← samples.stamp
    ops.pushWaiters
    samples.finish s0
    ops.pushParked
    ops.waitParked
    ops.pushWake
    ops.waitResumed
    ops.cleanup
  | "park" =>
    let s0 ← samples.stamp
    ops.pushWaiters
    ops.pushParked
    ops.waitParked
    samples.finish s0
    ops.pushWake
    ops.waitResumed
    ops.cleanup
  | "wake" =>
    ops.pushWaiters
    ops.pushParked
    ops.waitParked
    let s0 ← samples.stamp
    ops.pushWake
    ops.waitResumed
    samples.finish s0
    ops.cleanup
  | _ =>
    let s0 ← samples.stamp
    ops.pushWaiters
    ops.pushParked
    ops.waitParked
    ops.pushWake
    ops.waitResumed
    samples.finish s0
    ops.cleanup

private def runCarrierScaling (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let carriers ← Runtime.startCarriers e cfg.carriers
  let P := cfg.carriers
  let W := cfg.waiters
  let t0 ← IO.monoNanosNow
  let t1 ← try
      for i in [0:n] do
        let value := i + 1
        let cell ← Task.Join.new (α := Nat)
        let token ← Task.Cancel.new
        let handle : Task.Task Nat := ⟨cell, token⟩
        let failure ← Std.Mutex.new (none : Option String)
        let cases ← (List.range W).mapM fun _ => JoinWaiterCase.new
        let target := i % P
        let wakerWorker := (target + 1) % P
        let s0 ← samples.stamp
        for c in cases do
          launchJoinWaiter e target handle c failure
        for c in cases do
          pushAction e target (Event.signal c.parkedEv)
        for c in cases do
          Event.wait c.parkedEv
        let wakerCancel ← Task.Cancel.new
        let wakerDoneEv ← Event.new
        let wakerProg : Task.EAsync IO.Error Unit := resolveLocalProgram cell value
        let wakerDone : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
          match r with
          | .ok () => pure ()
          | .error err => setFailure failure (toString err)
          Event.signal wakerDoneEv
        pushFired e wakerWorker wakerCancel wakerProg wakerDone
        for c in cases do
          Event.wait c.doneEv
        Event.wait wakerDoneEv
        samples.finish s0
        match ← getFailure failure with
        | some msg => throw (IO.userError s!"carrier-scaling: {msg}")
        | none => pure ()
        for c in cases do
          checkJoinWaiter c value "carrier-scaling"
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private def spinWork (spins : Nat) : IO Unit := do
  let mut acc : UInt64 := 0x2545F4914F6CDD1D
  for i in [0:spins] do
    acc := acc * 1664525 + i.toUInt64 + 1013904223
  if acc == 0xFFFFFFFFFFFFFFFF then
    throw (IO.userError "worker0-contention: spin accumulator hit the sentinel")

private def runWorker0Contention (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let carriers ← Runtime.startCarriers e cfg.carriers
  let push0 : Task.Item → BaseIO Unit := fun it => e.pushPinnedRaw 0 it
  let t0 ← IO.monoNanosNow
  let t1 ← try
      for i in [0:n] do
        let value := i + 1
        let cell ← Task.Join.new (α := Nat)
        let token ← Task.Cancel.new
        let handle : Task.Task Nat := ⟨cell, token⟩
        let failure ← Std.Mutex.new (none : Option String)
        let c ← JoinWaiterCase.new
        let s0 ← samples.stamp
        launchJoinWaiter e 0 handle c failure
        pushAction e 0 (Event.signal c.parkedEv)
        Event.wait c.parkedEv
        if cfg.saturator == 1 then
          let spinStarted ← Event.new
          let spins := cfg.saturatorSpins
          pushAction e 0 (do
            Event.signal spinStarted
            spinWork spins)
          Event.wait spinStarted
        let wakerCancel ← Task.Cancel.new
        let wakerDoneEv ← Event.new
        let wakerProg : Task.EAsync IO.Error Unit := resolvePushProgram push0 cell value
        let wakerDone : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
          match r with
          | .ok () => pure ()
          | .error err => setFailure failure (toString err)
          Event.signal wakerDoneEv
        pushFired e 1 wakerCancel wakerProg wakerDone
        Event.wait c.doneEv
        Event.wait wakerDoneEv
        samples.finish s0
        match ← getFailure failure with
        | some msg => throw (IO.userError s!"worker0-contention: {msg}")
        | none => pure ()
        checkJoinWaiter c value "worker0-contention"
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private structure ChannelWakeCase where
  ch       : Task.Sync.Channel Nat
  expected : Nat
  doneEv   : Event
  parkedEv : Event
  recv     : Std.Mutex (Option (Task.Sync.RecvResult Nat))
  cancel   : Task.Cancel

private def ChannelWakeCase.new (expected : Nat) : IO ChannelWakeCase := do
  let ch ← Task.Sync.Channel.new Nat 1
  let doneEv ← Event.new
  let parkedEv ← Event.new
  let recv ← Std.Mutex.new (none : Option (Task.Sync.RecvResult Nat))
  let cancel ← Task.Cancel.new
  return { ch := ch, expected := expected, doneEv := doneEv, parkedEv := parkedEv,
           recv := recv, cancel := cancel }

private def launchChannelWake (e : Runtime.Executor 256) (worker : Nat)
    (c : ChannelWakeCase) (failure : Std.Mutex (Option String)) : IO Unit := do
  let prog : Task.EAsync IO.Error (Task.Sync.RecvResult Nat) :=
    Task.EAsync.ofAsync (Task.Sync.Channel.recv c.ch)
  let done : Except IO.Error (Task.Sync.RecvResult Nat) → Task.Ctx → IO Unit := fun r _ => do
    match r with
    | .ok res => c.recv.atomically do set (some res)
    | .error err => setFailure failure (toString err)
    Event.signal c.doneEv
  pushFired e worker c.cancel prog done

private def checkChannelWake (c : ChannelWakeCase) (label : String) : IO Unit := do
  match ← c.recv.atomically do return (← get) with
  | some (.value v) =>
    if v != c.expected then
      throw (IO.userError s!"{label}: received {v}, expected {c.expected}")
  | some _ => throw (IO.userError s!"{label}: receive did not return a value")
  | none => throw (IO.userError s!"{label}: receiver produced no result")

private def sendAllProgram (pairs : List (Task.Sync.Channel Nat × Nat)) :
    Task.EAsync IO.Error Unit := do
  for (ch, v) in pairs do
    let r ← eAsync (Task.Sync.Channel.send ch v)
    match r with
    | .sent => pure ()
    | _ => throw (.userError "wake: send did not report sent")

private def runWakeCrossWorker (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let carriers ← Runtime.startCarriers e cfg.carriers
  let W := cfg.waiters
  let t0 ← IO.monoNanosNow
  let t1 ← try
      for i in [0:n] do
        let value := i + 1
        let cell ← Task.Join.new (α := Nat)
        let token ← Task.Cancel.new
        let handle : Task.Task Nat := ⟨cell, token⟩
        let failure ← Std.Mutex.new (none : Option String)
        let cases ← (List.range W).mapM fun _ => JoinWaiterCase.new
        let wakerCancel ← Task.Cancel.new
        let wakerDoneEv ← Event.new
        let wakerProg : Task.EAsync IO.Error Unit := resolveLocalProgram cell value
        let wakerDone : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
          match r with
          | .ok () => pure ()
          | .error err => setFailure failure (toString err)
          Event.signal wakerDoneEv
        let ops : WakeOps := {
          pushWaiters := do
            for c in cases do launchJoinWaiter e 0 handle c failure
          pushParked := do
            for c in cases do pushAction e 0 (Event.signal c.parkedEv)
          waitParked := do
            for c in cases do Event.wait c.parkedEv
          pushWake := pushFired e 1 wakerCancel wakerProg wakerDone
          waitResumed := do
            for c in cases do Event.wait c.doneEv
            Event.wait wakerDoneEv
          cleanup := pure ()
        }
        runWakeStage cfg.stage samples ops
        match ← getFailure failure with
        | some msg => throw (IO.userError s!"wake-cross-worker: {msg}")
        | none => pure ()
        for c in cases do
          checkJoinWaiter c value "wake-cross-worker"
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private def runWakeSameCarrier (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let carriers ← Runtime.startCarriers e cfg.carriers
  let W := cfg.waiters
  let P := cfg.carriers
  let t0 ← IO.monoNanosNow
  let t1 ← try
      for i in [0:n] do
        let tw := i % P
        let cases ← (List.range W).mapM fun k =>
          ChannelWakeCase.new (i * W + k + 1)
        let pairs := cases.map fun c => (c.ch, c.expected)
        let failure ← Std.Mutex.new (none : Option String)
        let wakerCancel ← Task.Cancel.new
        let wakerDoneEv ← Event.new
        let wakerProg : Task.EAsync IO.Error Unit := sendAllProgram pairs
        let wakerDone : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
          match r with
          | .ok () => pure ()
          | .error err => setFailure failure (toString err)
          Event.signal wakerDoneEv
        let ops : WakeOps := {
          pushWaiters := do
            for c in cases do launchChannelWake e tw c failure
          pushParked := do
            for c in cases do pushAction e tw (Event.signal c.parkedEv)
          waitParked := do
            for c in cases do Event.wait c.parkedEv
          pushWake := pushFired e tw wakerCancel wakerProg wakerDone
          waitResumed := do
            for c in cases do Event.wait c.doneEv
            Event.wait wakerDoneEv
          cleanup := pure ()
        }
        runWakeStage cfg.stage samples ops
        match ← getFailure failure with
        | some msg => throw (IO.userError s!"wake-same-carrier: {msg}")
        | none => pure ()
        for c in cases do
          checkChannelWake c "wake-same-carrier"
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private structure OwnerWakeCase where
  ch       : Task.Sync.Channel Nat
  expected : Nat
  doneEv   : Event
  parkedEv : Event
  recv     : Std.Mutex (Option (Task.Sync.RecvResult Nat × Nat))
  cancel   : Task.Cancel

private def OwnerWakeCase.new (expected : Nat) : IO OwnerWakeCase := do
  let ch ← Task.Sync.Channel.new Nat 1
  let doneEv ← Event.new
  let parkedEv ← Event.new
  let recv ← Std.Mutex.new (none : Option (Task.Sync.RecvResult Nat × Nat))
  let cancel ← Task.Cancel.new
  return { ch := ch, expected := expected, doneEv := doneEv, parkedEv := parkedEv,
           recv := recv, cancel := cancel }

private def launchOwnerWake (e : Runtime.Executor 256) (worker : Nat)
    (c : OwnerWakeCase) (failure : Std.Mutex (Option String)) : IO Unit := do
  let prog : Task.EAsync IO.Error (Task.Sync.RecvResult Nat) :=
    Task.EAsync.ofAsync (Task.Sync.Channel.recv c.ch)
  let done : Except IO.Error (Task.Sync.RecvResult Nat) → Task.Ctx → IO Unit := fun r _ => do
    let tid := (← IO.getTID).toNat
    match r with
    | .ok res => c.recv.atomically do set (some (res, tid))
    | .error err => setFailure failure (toString err)
    Event.signal c.doneEv
  pushFired e worker c.cancel prog done

private def runWakeOwnerLane (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let carriers ← Runtime.startCarriers e cfg.carriers
  let ownerTid ← waitCarrierOwnerTid carriers 0 10000
  let wakerWorker := if cfg.carriers >= 2 then 1 else 0
  let W := cfg.waiters
  let t0 ← IO.monoNanosNow
  let t1 ← try
      for i in [0:n] do
        let cases ← (List.range W).mapM fun k =>
          OwnerWakeCase.new (i * W + k + 1)
        let pairs := cases.map fun c => (c.ch, c.expected)
        let failure ← Std.Mutex.new (none : Option String)
        let wakerCancel ← Task.Cancel.new
        let wakerDoneEv ← Event.new
        let wakerProg : Task.EAsync IO.Error Unit := sendAllProgram pairs
        let wakerDone : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
          match r with
          | .ok () => pure ()
          | .error err => setFailure failure (toString err)
          Event.signal wakerDoneEv
        let ops : WakeOps := {
          pushWaiters := do
            for c in cases do launchOwnerWake e 0 c failure
          pushParked := do
            for c in cases do pushAction e 0 (Event.signal c.parkedEv)
          waitParked := do
            for c in cases do Event.wait c.parkedEv
          pushWake := pushFired e wakerWorker wakerCancel wakerProg wakerDone
          waitResumed := do
            for c in cases do Event.wait c.doneEv
            Event.wait wakerDoneEv
          cleanup := pure ()
        }
        runWakeStage cfg.stage samples ops
        match ← getFailure failure with
        | some msg => throw (IO.userError s!"wake-owner-lane: {msg}")
        | none => pure ()
        for c in cases do
          match ← c.recv.atomically do return (← get) with
          | some (res, tid) =>
            match res with
            | .value v =>
              if v != c.expected then
                throw (IO.userError s!"wake-owner-lane: received {v}, expected {c.expected}")
            | _ => throw (IO.userError "wake-owner-lane: receive did not return a value")
            if tid != ownerTid then
              throw (IO.userError s!"wake-owner-lane: retry ran on tid {tid}, expected owner tid {ownerTid}")
          | none => throw (IO.userError "wake-owner-lane: receiver produced no result")
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private structure TimerWaiterCase where
  doneEv   : Event
  parkedEv : Event
  cancel   : Task.Cancel

private def TimerWaiterCase.new : IO TimerWaiterCase := do
  let doneEv ← Event.new
  let parkedEv ← Event.new
  let cancel ← Task.Cancel.new
  return { doneEv := doneEv, parkedEv := parkedEv, cancel := cancel }

private def timerWaiterProgram (clock : Runtime.Clock) : Task.EAsync IO.Error Unit := do
  let _ ← eAsync (Runtime.Time.sleep clock 1)
  pure ()

private partial def drainHarnessPending (hc : Runtime.HarnessClock) (fuel : Nat) : IO Unit := do
  let pending ← Runtime.HarnessClock.pending hc
  if pending == 0 then pure ()
  else if fuel == 0 then
    throw (IO.userError "wake-timer: pending virtual timers did not drain")
  else do
    let _ ← Runtime.HarnessClock.advance hc
    drainHarnessPending hc (fuel - 1)

private def runWakeTimer (cfg : Config) (n : Nat) (samples : Samples) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 cfg.carriers
  let carriers ← Runtime.startCarriers e cfg.carriers
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let W := cfg.waiters
  let P := cfg.carriers
  let t0 ← IO.monoNanosNow
  let t1 ← try
      for i in [0:n] do
        let failure ← Std.Mutex.new (none : Option String)
        let indexed ← (List.range W).mapM fun k => do
          let c ← TimerWaiterCase.new
          return (c, (i + k) % P)
        let doneFor (c : TimerWaiterCase) :
            Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
          match r with
          | .ok () => pure ()
          | .error err => setFailure failure (toString err)
          Event.signal c.doneEv
        let ops : WakeOps := {
          pushWaiters := do
            for (c, wk) in indexed do
              pushFired e wk c.cancel (timerWaiterProgram clock) (doneFor c)
          pushParked := do
            for (c, wk) in indexed do
              pushAction e wk (Event.signal c.parkedEv)
          waitParked := do
            for (c, _) in indexed do Event.wait c.parkedEv
          pushWake := do
            let advanced ← Runtime.HarnessClock.advance hc
            if !advanced then
              throw (IO.userError "wake-timer: virtual clock had no pending timer to advance")
          waitResumed := do
            for (c, _) in indexed do Event.wait c.doneEv
          cleanup := drainHarnessPending hc 1000000
        }
        runWakeStage cfg.stage samples ops
        match ← getFailure failure with
        | some msg => throw (IO.userError s!"wake-timer: {msg}")
        | none => pure ()
      let now ← Runtime.HarnessClock.now hc
      if now != n * 1_000_000 then
        throw (IO.userError s!"wake-timer: virtual clock advanced to {now}, expected {n * 1_000_000}")
      let pending ← Runtime.HarnessClock.pending hc
      if pending != 0 then
        throw (IO.userError s!"wake-timer: {pending} virtual timer(s) still pending")
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

/-! ## Scenario table, CLI and record printing -/

private def scenarioTable : List (String × List String × String) := [
  ("calibration", ["async", "cps", "vm"],
   "stock IO.asTask spawn+join host control; mode is a label only"),
  ("spawn-join", ["async", "cps"],
   "N task spawn and join cycles"),
  ("cross-worker-wake", ["async", "cps"],
   "N Join wake deliveries from a second carrier to a waiter parked on another"),
  ("channel", ["async", "cps"],
   "N bounded Channel send and receive round trips"),
  ("mailbox", ["cps"],
   "N ParkedLane.Home offer and Ticket completion cycles on an attached lane"),
  ("mutex", ["async", "cps"],
   "N uncontended Mutex lock and unlock pairs"),
  ("semaphore", ["async", "cps"],
   "N uncontended Semaphore acquire and release pairs"),
  ("timer", ["async", "cps", "vm"],
   "N sequential timer waits on a virtual HarnessClock"),
  ("pinned-lane", ["async", "cps", "vm"],
   "N pinned-lane push and take deliveries; mode is a label only"),
  ("owner-lane", ["cps"],
   "N channel-owner-lane wake deliveries with the retry on the recorded owner"),
  ("cancellation-cleanup", ["async", "cps", "vm"],
   "N cancellations with finalizer or scope cleanup observed exactly once"),
  ("carrier-scaling", ["cps"],
   "N cross-carrier Join-wake deliveries across carriers and waiters"),
  ("worker0-contention", ["cps"],
   "N cross-worker Join-wake deliveries with an optional worker-0 pinned-lane CPU saturator"),
  ("wake-same-carrier", ["cps"],
   "N same-carrier Channel wake deliveries with stage decomposition"),
  ("wake-cross-worker", ["cps"],
   "N worker-0 Join wakes from worker 1 with stage decomposition"),
  ("wake-owner-lane", ["cps"],
   "N owner-lane Channel.recv wake deliveries with stage decomposition"),
  ("wake-timer", ["cps"],
   "N virtual HarnessClock timer wakes with stage decomposition")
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
    if mode != "async" && mode != "cps" && mode != "vm" then
      .error s!"unknown mode '{mode}' (expected async, cps or vm)"
    else if modes.contains mode then
      .ok ()
    else
      .error s!"scenario '{scenario}' does not support mode '{mode}' (supported: {modesText modes})"

private def helpText : String :=
  "Usage: perfBench --scenario <name> --mode <async|cps|vm> [--iterations N] [--repeat R] [--commit <sha>]\n" ++
  "         [--carriers N] [--waiters N] [--saturator 0|1] [--saturator-spins N]\n" ++
  "         [--stage full|park|placement|wake] [--latency]\n" ++
  "       perfBench --list-scenarios\n" ++
  "       perfBench --help\n"

private structure Options where
  scenario       : Option String := none
  mode           : Option String := none
  iterations     : Nat := 1000
  repeatCount    : Nat := 1
  commit         : Option String := none
  listScenarios  : Bool := false
  help           : Bool := false
  carriers       : Option Nat := none
  waiters        : Option Nat := none
  saturator      : Option Nat := none
  saturatorSpins : Option Nat := none
  stage          : Option String := none
  latency        : Bool := false

private def parsePositive (flag value : String) : Except String Nat := do
  match String.toNat? value with
  | some n =>
    if n == 0 then .error s!"{flag} must be a positive integer, got {value}"
    else .ok n
  | none => .error s!"{flag} must be a positive integer, got {value}"

private partial def parseArgs (o : Options) : List String → Except String Options
  | [] => .ok o
  | ["--scenario"] => .error "--scenario needs a value"
  | ["--mode"] => .error "--mode needs a value"
  | ["--iterations"] => .error "--iterations needs a value"
  | ["--repeat"] => .error "--repeat needs a value"
  | ["--commit"] => .error "--commit needs a value"
  | ["--carriers"] => .error "--carriers needs a value"
  | ["--waiters"] => .error "--waiters needs a value"
  | ["--saturator"] => .error "--saturator needs a value"
  | ["--saturator-spins"] => .error "--saturator-spins needs a value"
  | ["--stage"] => .error "--stage needs a value"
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
  | "--carriers" :: v :: rest =>
    match parsePositive "--carriers" v with
    | .ok n => parseArgs { o with carriers := some n } rest
    | .error msg => .error msg
  | "--waiters" :: v :: rest =>
    match parsePositive "--waiters" v with
    | .ok n => parseArgs { o with waiters := some n } rest
    | .error msg => .error msg
  | "--saturator" :: v :: rest =>
    match v with
    | "0" => parseArgs { o with saturator := some 0 } rest
    | "1" => parseArgs { o with saturator := some 1 } rest
    | _ => .error s!"--saturator must be 0 or 1, got '{v}'"
  | "--saturator-spins" :: v :: rest =>
    match parsePositive "--saturator-spins" v with
    | .ok n => parseArgs { o with saturatorSpins := some n } rest
    | .error msg => .error msg
  | "--stage" :: v :: rest =>
    if (trimText v).isEmpty then .error "--stage needs a nonempty value"
    else parseArgs { o with stage := some v } rest
  | "--latency" :: rest => parseArgs { o with latency := true } rest
  | "--list-scenarios" :: rest => parseArgs { o with listScenarios := true } rest
  | "--help" :: rest => parseArgs { o with help := true } rest
  | arg :: _ => .error s!"unknown or incomplete argument '{arg}'"

private def validateConfig (opts : Options) (scenario : String) : Except String Config :=
  let defaultCarriers := if scenarioRequiresTwoCarriers scenario then 2 else 1
  let carriers := opts.carriers.getD defaultCarriers
  let waitersSupported := scenario == "carrier-scaling" || isWakeScenario scenario
  let waiters := opts.waiters.getD 1
  let stage := opts.stage.getD "full"
  let saturatorSupported := scenario == "worker0-contention"
  let saturator := opts.saturator.getD 0
  let spins := opts.saturatorSpins.getD 10000
  if scenario == "calibration" && opts.carriers.isSome then
    .error "--carriers is not supported for calibration"
  else if carriers < 1 || carriers > 64 then
    .error s!"--carriers must be in 1..64, got {carriers}"
  else if scenarioRequiresTwoCarriers scenario && carriers < 2 then
    .error s!"scenario '{scenario}' requires --carriers >= 2, got {carriers}"
  else if opts.waiters.isSome && !waitersSupported then
    .error s!"--waiters is not supported for scenario '{scenario}'"
  else if waitersSupported && (waiters < 1 || waiters > 256) then
    .error s!"--waiters must be in 1..256, got {waiters}"
  else if opts.stage.isSome && !isWakeScenario scenario then
    .error s!"--stage is not supported for scenario '{scenario}'"
  else if !(["full", "park", "placement", "wake"].contains stage) then
    .error s!"--stage must be full, park, placement or wake, got '{stage}'"
  else if (opts.saturator.isSome || opts.saturatorSpins.isSome) && !saturatorSupported then
    .error "--saturator and --saturator-spins are only supported for worker0-contention"
  else if saturatorSupported && spins == 0 then
    .error "--saturator-spins must be a positive integer"
  else
    .ok { carriers := carriers, waiters := waiters, saturator := saturator,
          saturatorSpins := spins, stage := stage, latency := opts.latency }

private def runScenario (cfg : Config) (scenario mode : String) (n : Nat)
    (samples : Samples) : IO Nat := do
  match scenario with
  | "calibration" => runCalibration n samples
  | "spawn-join" => runSpawnJoin cfg mode n samples
  | "cross-worker-wake" => runCrossWorkerWake cfg mode n samples
  | "channel" => runChannel cfg mode n samples
  | "mailbox" => runMailbox cfg n samples
  | "mutex" => runMutex cfg mode n samples
  | "semaphore" => runSemaphore cfg mode n samples
  | "timer" => runTimer cfg mode n samples
  | "pinned-lane" => runPinnedLane cfg n samples
  | "owner-lane" => runOwnerLane cfg n samples
  | "cancellation-cleanup" => runCancellation cfg mode n samples
  | "carrier-scaling" => runCarrierScaling cfg n samples
  | "worker0-contention" => runWorker0Contention cfg n samples
  | "wake-same-carrier" => runWakeSameCarrier cfg n samples
  | "wake-cross-worker" => runWakeCrossWorker cfg n samples
  | "wake-owner-lane" => runWakeOwnerLane cfg n samples
  | "wake-timer" => runWakeTimer cfg n samples
  | _ => throw (IO.userError s!"unknown scenario '{scenario}'")

private def runOne (processStart : Nat) (opts : Options) (cfg : Config) (scenario mode : String) :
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
  let collect := cfg.latency || isNewScenario scenario
  let samples ← Samples.new collect
  let wallNs ← runScenario cfg scenario mode n samples
  let sampleArr ← samples.take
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
  let nsPerOp := wallNs / n
  let optFields :=
    match scenario with
    | "calibration" =>
        if cfg.latency then latencySuffix sampleArr else ""
    | "carrier-scaling" =>
        s!"|carriers={cfg.carriers}|waiters={cfg.waiters}" ++ latencySuffix sampleArr
    | "worker0-contention" =>
        s!"|carriers={cfg.carriers}|saturator={cfg.saturator}|saturatorSpins={cfg.saturatorSpins}" ++
          latencySuffix sampleArr
    | "wake-same-carrier" | "wake-cross-worker" | "wake-owner-lane" | "wake-timer" =>
        s!"|carriers={cfg.carriers}|waiters={cfg.waiters}|stage={sanitize cfg.stage}" ++
          latencySuffix sampleArr
    | _ =>
        let base := s!"|carriers={cfg.carriers}"
        if cfg.latency then base ++ latencySuffix sampleArr else base
  IO.println
    (s!"bench|protocol=1|repeat={rep}|scenario={sanitize scenario}|mode={sanitize mode}" ++
     s!"|iterations={n}|wallNs={wallNs}|nsPerOp={nsPerOp}" ++
     s!"|processWallMs={processWallMs}" ++
     s!"|processCpuUserMs={userMs}|processCpuSysMs={sysMs}|processCpuMs={userMs + sysMs}" ++
     s!"|cores={cores}|pinning={pinning}" ++
     s!"|commit={commit}|kernel={kernel}|cpuPlatform={cpuPlatform}" ++
     s!"|loadBefore={loadBefore}|loadAfter={loadAfter}" ++ optFields)
  (← IO.getStdout).flush
  return 0

def run (args : List String) : IO UInt32 := do
  let processStart ← IO.monoNanosNow
  match parseArgs {} args with
  | .error msg =>
    IO.eprintln s!"perfBench: {msg}"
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
        IO.eprintln s!"perfBench: {msg}"
        return 2
      | .ok () =>
        match validateConfig opts scenario with
        | .error msg =>
          IO.eprintln s!"perfBench: {msg}"
          return 2
        | .ok cfg =>
          try
            runOne processStart opts cfg scenario mode
          catch err =>
            let msg := toString err
            if msg.startsWith setupPrefix then
              IO.eprintln s!"perfBench: {msg}"
              return 2
            else
              IO.eprintln s!"perfBench: scenario {scenario}/{mode} failed: {msg}"
              return 1
    | _, _ =>
      IO.eprintln "perfBench: --scenario and --mode are required (or use --list-scenarios / --help)"
      return 2

end LeanIn.Exe.PerfBench

public def main (args : List String) : IO UInt32 := LeanIn.Exe.PerfBench.run args

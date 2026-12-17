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

private def trimText (s : String) : String := s.trimAscii.toString

private def dropPrefix (s pre : String) : String :=
  if s.startsWith pre then (s.drop pre.length).toString else s

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def runAsyncRoot (prog : Task.EAsync IO.Error Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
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

async def spawnJoinLoop (u : Unit) (push : Task.Item → BaseIO Unit) (n : Nat) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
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
    (ch : Task.Sync.Channel Nat) (n : Nat) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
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
    (m : Task.Sync.Mutex) (n : Nat) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
    let locked : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Mutex.lock m))
    Task.Sync.Mutex.unlock m push
    let _i := _i + 1
  let t1 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  return t1 - t0

async def semaphoreLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (s : Task.Sync.Semaphore) (n : Nat) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
    let got : Unit := await (LeanIn.Async.awaitOp push (Task.Sync.Semaphore.acquire s))
    Task.Sync.Semaphore.release s push
    let _i := _i + 1
  let t1 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  return t1 - t0

async def timerLoop (u : Unit) (push : Task.Item → BaseIO Unit)
    (clock : Runtime.Clock) (n : Nat) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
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

async def cancelLoop (u : Unit) (push : Task.Item → BaseIO Unit) (n : Nat) : Nat := do
  let t0 : Nat := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO IO.monoNanosNow))
  let _i : Nat := 0
  while _i < n do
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

private def runCalibration (n : Nat) : IO Nat := do
  let t0 ← IO.monoNanosNow
  for _ in [0:n] do
    let t ← IO.asTask (pure () : IO Unit) _root_.Task.Priority.default
    match ← IO.wait t with
    | .ok () => pure ()
    | .error err => throw err
  let t1 ← IO.monoNanosNow
  return t1 - t0

private def spawnJoinCpsProgram (n : Nat) : Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let h ← eAsync (Task.Async.spawn (Task.Async.ofIO (pure () : IO Unit)))
    let _ ← eAsync (Task.Async.await h)
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def runSpawnJoin (mode : String) (n : Nat) : IO Nat := do
  match mode with
  | "async" =>
    let e ← Sched.Executor.new Task.Item 256 1
    match ← Runtime.run e (spawnJoinLoop () (Runtime.sharedPush e) n) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" => runAsyncRoot (spawnJoinCpsProgram n)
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

private def runCrossWorkerWake (mode : String) (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 2
  let carriers ← Runtime.startCarriers e 2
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
      for c in cases do runCase c
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private def channelCpsProgram (ch : Task.Sync.Channel Nat) (n : Nat) : Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for i in [0:n] do
    let sendRes ← eAsync (Task.Sync.Channel.send ch i)
    match sendRes with
    | .sent => pure ()
    | _ => throw (.userError "channel: send did not report sent")
    let got ← eAsync (Task.Sync.Channel.recv ch)
    match got with
    | .value v =>
      if v == i then pure () else throw (.userError s!"channel: received {v}, expected {i}")
    | _ => throw (.userError "channel: receive did not return a value")
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def runChannel (mode : String) (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  let ch ← Task.Sync.Channel.new Nat 1
  match mode with
  | "async" =>
    match ← Runtime.run e (channelLoop () (Runtime.sharedPush e) ch n) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" =>
    match ← Runtime.run e (channelCpsProgram ch n) with
    | .ok v => pure v
    | .error err => throw err
  | _ => throw (IO.userError s!"channel: unsupported mode {mode}")

private def mailboxProgram (n : Nat) : Task.EAsync IO.Error Nat := do
  let h ← eIO (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 1)
  let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
    fun _ a => pure (Runtime.ParkedLane.Step.continue (a + 1))
  let lane ← Runtime.ParkedLane.attach h step
  let t0 ← eIO IO.monoNanosNow
  for i in [0:n] do
    let input := i + 1
    let r ← eAsync (Runtime.ParkedLane.Home.offer h input)
    match r with
    | .offered ticket =>
      let v ← Runtime.ParkedLane.Ticket.await ticket
      if v == input + 1 then pure ()
      else throw (.userError s!"mailbox: ticket value {v}, expected {input + 1}")
    | .closed => throw (.userError "mailbox: home closed")
    | .full => throw (.userError "mailbox: offer returned full")
  let t1 ← eIO IO.monoNanosNow
  let _ ← eIO (Runtime.ParkedLane.Home.close h)
  let ex ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane)
  match ex with
  | .closed => pure ()
  | _ => throw (.userError "mailbox: attached lane did not exit closed")
  return t1 - t0

private def runMailbox (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  match ← Runtime.runFresh e (mailboxProgram n) with
  | .ok v => pure v
  | .error err => throw err

private def mutexCpsProgram (push : Task.Item → BaseIO Unit) (m : Task.Sync.Mutex)
    (n : Nat) : Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← eAsync (Task.Sync.Mutex.lock m)
    let _ ← eIO (Task.Sync.Mutex.unlock m push)
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def semaphoreCpsProgram (push : Task.Item → BaseIO Unit) (s : Task.Sync.Semaphore)
    (n : Nat) : Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← eAsync (Task.Sync.Semaphore.acquire s)
    let _ ← eIO (Task.Sync.Semaphore.release s push)
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def runMutex (mode : String) (n : Nat) : IO Nat := do
  match mode with
  | "async" =>
    let e ← Sched.Executor.new Task.Item 256 1
    let m ← Task.Sync.Mutex.new
    match ← Runtime.run e (mutexLoop () (Runtime.sharedPush e) m n) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" =>
    let e ← Sched.Executor.new Task.Item 256 1
    let m ← Task.Sync.Mutex.new
    match ← Runtime.run e (mutexCpsProgram (Runtime.sharedPush e) m n) with
    | .ok v => pure v
    | .error err => throw err
  | _ => throw (IO.userError s!"mutex: unsupported mode {mode}")

private def runSemaphore (mode : String) (n : Nat) : IO Nat := do
  match mode with
  | "async" =>
    let e ← Sched.Executor.new Task.Item 256 1
    let s ← Task.Sync.Semaphore.new 1
    match ← Runtime.run e (semaphoreLoop () (Runtime.sharedPush e) s n) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" =>
    let e ← Sched.Executor.new Task.Item 256 1
    let s ← Task.Sync.Semaphore.new 1
    match ← Runtime.run e (semaphoreCpsProgram (Runtime.sharedPush e) s n) with
    | .ok v => pure v
    | .error err => throw err
  | _ => throw (IO.userError s!"semaphore: unsupported mode {mode}")

private def timerCpsProgram (clock : Runtime.Clock) (n : Nat) : Task.EAsync IO.Error Nat := do
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
    let _ ← eAsync (Runtime.Time.sleep clock 1)
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def timerVmMachine (clock : Runtime.Clock) (n : Nat) : Runtime.VM Nat := do
  let t0 ← (monadLift (IO.monoNanosNow : IO Nat) : Runtime.VM Nat)
  for _ in [0:n] do
    (Runtime.VM.sleep clock 1 : Runtime.VM Unit)
  let t1 ← (monadLift (IO.monoNanosNow : IO Nat) : Runtime.VM Nat)
  return t1 - t0

private def timerVmProgram (clock : Runtime.Clock) (n : Nat) : Task.EAsync IO.Error Nat :=
  ⟨fun k ctx => do
    let cell : Runtime.RawCell Nat ← Runtime.RawCell.new
    Runtime.VM.runToCell (timerVmMachine clock n) cell
    Runtime.RawCell.await cell (fun v => k (.ok v) ctx)⟩

private def runTimer (mode : String) (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clockWithWake hc (Runtime.sharedPush e)
  let result ← match mode with
    | "async" => Runtime.runVirtual hc e (timerLoop () (Runtime.sharedPush e) clock n)
    | "cps" => Runtime.runVirtual hc e (timerCpsProgram clock n)
    | "vm" => Runtime.runVirtual hc e (timerVmProgram clock n)
    | _ => throw (IO.userError s!"timer: unsupported mode {mode}")
  match result with
  | .ok elapsed =>
    let now ← Runtime.HarnessClock.now hc
    if now != n * 1_000_000 then
      throw (IO.userError s!"timer: virtual clock advanced to {now}, expected {n * 1_000_000}")
    pure elapsed
  | .error err => throw err

private def runPinnedLane (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new UInt64 256 1
  let t0 ← IO.monoNanosNow
  for k in [0:n] do
    let id := UInt64.ofNat (k + 1)
    e.pushPinnedRaw 0 id
    match ← e.takePinned 0 with
    | some got =>
      if got != id then
        throw (IO.userError s!"pinned-lane: took {got}, expected {id}")
    | none => throw (IO.userError "pinned-lane: takePinned returned none")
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

private def runOwnerLane (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 2
  let carriers ← Runtime.startCarriers e 2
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
      for c in cases do runCase c
      IO.monoNanosNow
    finally
      carriers.stop
      carriers.join
  return t1 - t0

private def cancelCpsProgram (e : Runtime.Executor 256) (n : Nat) : Task.EAsync IO.Error Nat := do
  let push : Task.Item → BaseIO Unit := Runtime.sharedPush e
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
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
    pure ()
  let t1 ← eIO IO.monoNanosNow
  return t1 - t0

private def cancelVmProgram (e : Runtime.Executor 256) (hc : Runtime.HarnessClock)
    (clock : Runtime.Clock) (n : Nat) : Task.EAsync IO.Error Nat := do
  let push : Task.Item → BaseIO Unit := Runtime.sharedPush e
  let t0 ← eIO IO.monoNanosNow
  for _ in [0:n] do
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
    pure ()
  let t1 ← eIO IO.monoNanosNow
  let pending ← eIO (Runtime.HarnessClock.pending hc)
  if pending != 0 then
    throw (.userError "cancellation-cleanup: virtual timer was not retired")
  return t1 - t0

private def runCancellation (mode : String) (n : Nat) : IO Nat := do
  match mode with
  | "async" =>
    let e ← Sched.Executor.new Task.Item 256 1
    match ← Runtime.run e (cancelLoop () (Runtime.sharedPush e) n) with
    | .ok v => pure v
    | .error err => throw err
  | "cps" =>
    let e ← Sched.Executor.new Task.Item 256 1
    match ← Runtime.run e (cancelCpsProgram e n) with
    | .ok v => pure v
    | .error err => throw err
  | "vm" =>
    let e ← Sched.Executor.new Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    runVirtualRoot hc e (cancelVmProgram e hc clock n)
  | _ => throw (IO.userError s!"cancellation-cleanup: unsupported mode {mode}")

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
   "N cancellations with finalizer or scope cleanup observed exactly once")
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
  "       perfBench --list-scenarios\n" ++
  "       perfBench --help\n"

private structure Options where
  scenario      : Option String := none
  mode          : Option String := none
  iterations    : Nat := 1000
  repeatCount   : Nat := 1
  commit        : Option String := none
  listScenarios : Bool := false
  help          : Bool := false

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
  | "--list-scenarios" :: rest => parseArgs { o with listScenarios := true } rest
  | "--help" :: rest => parseArgs { o with help := true } rest
  | arg :: _ => .error s!"unknown or incomplete argument '{arg}'"

private def runScenario (scenario mode : String) (n : Nat) : IO Nat := do
  match scenario with
  | "calibration" => runCalibration n
  | "spawn-join" => runSpawnJoin mode n
  | "cross-worker-wake" => runCrossWorkerWake mode n
  | "channel" => runChannel mode n
  | "mailbox" => runMailbox n
  | "mutex" => runMutex mode n
  | "semaphore" => runSemaphore mode n
  | "timer" => runTimer mode n
  | "pinned-lane" => runPinnedLane n
  | "owner-lane" => runOwnerLane n
  | "cancellation-cleanup" => runCancellation mode n
  | _ => throw (IO.userError s!"unknown scenario '{scenario}'")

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
  let wallNs ← runScenario scenario mode n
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
  IO.println
    (s!"bench|protocol=1|repeat={rep}|scenario={sanitize scenario}|mode={sanitize mode}" ++
     s!"|iterations={n}|wallNs={wallNs}|nsPerOp={nsPerOp}" ++
     s!"|processWallMs={processWallMs}" ++
     s!"|processCpuUserMs={userMs}|processCpuSysMs={sysMs}|processCpuMs={userMs + sysMs}" ++
     s!"|cores={cores}|pinning={pinning}" ++
     s!"|commit={commit}|kernel={kernel}|cpuPlatform={cpuPlatform}" ++
     s!"|loadBefore={loadBefore}|loadAfter={loadAfter}")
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
        try
          runOne processStart opts scenario mode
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

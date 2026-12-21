module

import LeanIn

/-!
# Existing-surface paired benchmark driver

Standalone driver compiled from this same source against the base tree and the candidate tree by
`bench/async-primitives.sh`. One invocation runs one scenario in mode `cps` and prints exactly one
`bench|...` BENCH-RECORD (`protocol=1`) line on stdout. Setup lies outside the measured span; the span
covers the scenario loop's own execution.

Scenarios:

* `drain-settle` — admit N tickets outside the span, settle all of them inside the span, verify every
  `Drain.Ticket.settle` returned `true`, then stop accepting.
* `blocking-submit` — width-1 `BlockingPool` blocked by a gated first job; inside the span submit N
  no-op jobs, then release the gate, shut the pool down and verify the N jobs ran.
* `wait-finished` — pre-create N `Executor` instances and per-run Join/start gates, root programs and
  off-thread wakers outside the span; inside the span run N sequential `Runtime.runCarriers e 1` calls,
  verifying each returned value. Reap wakers after the span.
* `take-empty` — one `Executor` outside the span; inside the span N calls to `Executor.takeFor 0` on the
  empty executor, verifying each returns `none`.

Exit codes: `0` record printed; `1` scenario verification failure; `2` bad argument, unsupported
scenario, unreadable required host metadata, or setup failure. No record is printed on exit 1 or 2.
-/

open LeanIn

namespace AsyncPrimitivesExisting

private def setupPrefix : String := "setup: "

private def setupError {α : Type} (msg : String) : IO α :=
  throw (IO.userError (setupPrefix ++ msg))

private def verifyError {α : Type} (msg : String) : IO α :=
  throw (IO.userError ("verify: " ++ msg))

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

-- Parse `/proc/self/stat` utime/stime (fields 14 and 15) after the parenthesised comm field.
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

/-! ## Gates -/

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

/-! ## Scenarios -/

private def runDrainSettle (n : Nat) : IO Nat := do
  let d ← Runtime.Drain.new
  let mut tickets : Array Runtime.Drain.Ticket := #[]
  for _ in [0:n] do
    match ← Runtime.Drain.admit d (pure ()) with
    | .accepted t => tickets := tickets.push t
    | .refused => setupError "Drain.admit refused before stopAccepting"
  let t0 ← IO.monoNanosNow
  for t in tickets do
    let won ← Runtime.Drain.Ticket.settle t
    if !won then
      verifyError "Drain.Ticket.settle returned false for an unsettled ticket"
  let t1 ← IO.monoNanosNow
  Runtime.Drain.stopAccepting d
  if tickets.size != n then
    verifyError s!"admitted {tickets.size} tickets, expected {n}"
  return t1 - t0

private def runBlockingSubmit (n : Nat) : IO Nat := do
  let p ← Runtime.BlockingPool.new 1
  let started ← Event.new
  let gate ← Event.new
  p.submit (do
    started.signal
    gate.wait)
  started.wait
  let counter ← Std.Mutex.new (0 : Nat)
  let t0 ← IO.monoNanosNow
  for _ in [0:n] do
    p.submit (counter.atomically do set ((← get) + 1))
  let t1 ← IO.monoNanosNow
  gate.signal
  p.shutdownAndWait
  let count ← counter.atomically do return (← get)
  if count != n then
    verifyError s!"blocking-submit ran {count} jobs, expected {n}"
  return t1 - t0

private structure WaitFixture where
  exec    : Runtime.Executor 256
  started : Event
  join    : Task.Join Nat
  root    : Task.Async Nat
  waker   : _root_.Task (Except IO.Error Unit)

private def runWaitFinished (n : Nat) : IO Nat := do
  let mut fixtures : Array WaitFixture := #[]
  for _ in [0:n] do
    let e ← Sched.Executor.new Task.Item 256 1
    let started ← Event.new
    let join ← Task.Join.new (α := Nat)
    let root : Task.Async Nat :=
      ⟨fun k ctx => do
        started.signal
        Task.Join.onReady join ctx k⟩
    let waker ← IO.asTask (do
        started.wait
        Task.Join.resolve join (Runtime.sharedPush e) 7)
      _root_.Task.Priority.dedicated
    fixtures := fixtures.push { exec := e, started := started, join := join,
                                root := root, waker := waker }
  let t0 ← IO.monoNanosNow
  for fx in fixtures do
    let (_, v) ← Runtime.runCarriers fx.exec 1 fx.root
    if v != 7 then
      verifyError s!"wait-finished returned {v}, expected 7"
  let t1 ← IO.monoNanosNow
  for fx in fixtures do
    match ← IO.wait fx.waker with
    | .ok _ => pure ()
    | .error err => verifyError s!"wait-finished waker failed: {err}"
  return t1 - t0

private def runTakeEmpty (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  let t0 ← IO.monoNanosNow
  for _ in [0:n] do
    match ← e.takeFor 0 with
    | none => pure ()
    | some _ => verifyError "Executor.takeFor 0 returned an item on an empty executor"
  let t1 ← IO.monoNanosNow
  e.stop
  return t1 - t0

private def runScenario (scenario : String) (n : Nat) : IO Nat := do
  match scenario with
  | "drain-settle" => runDrainSettle n
  | "blocking-submit" => runBlockingSubmit n
  | "wait-finished" => runWaitFinished n
  | "take-empty" => runTakeEmpty n
  | _ => setupError s!"unknown scenario '{scenario}'"

private def defaultIterations (scenario : String) : Nat :=
  match scenario with
  | "drain-settle" => 4096
  | "blocking-submit" => 4096
  | "wait-finished" => 50
  | "take-empty" => 500000
  | _ => 0

/-! ## Arguments and record -/

private structure Options where
  scenario    : Option String := none
  iterations  : Option Nat := none
  repeatCount : Nat := 1
  commit      : Option String := none
  help        : Bool := false

private def parsePositive (flag value : String) : Except String Nat :=
  match String.toNat? value with
  | some n =>
      if n == 0 then .error s!"{flag} must be a positive integer, got '{value}'"
      else .ok n
  | none => .error s!"{flag} must be a positive integer, got '{value}'"

private partial def parseArgs (o : Options) : List String → Except String Options
  | [] => .ok o
  | ["--scenario"] => .error "--scenario needs a value"
  | ["--iterations"] => .error "--iterations needs a value"
  | ["--repeat"] => .error "--repeat needs a value"
  | ["--commit"] => .error "--commit needs a value"
  | "--scenario" :: v :: rest =>
      if (trimText v).isEmpty then .error "--scenario needs a nonempty value"
      else parseArgs { o with scenario := some v } rest
  | "--iterations" :: v :: rest =>
      match parsePositive "--iterations" v with
      | .ok n => parseArgs { o with iterations := some n } rest
      | .error msg => .error msg
  | "--repeat" :: v :: rest =>
      match parsePositive "--repeat" v with
      | .ok n => parseArgs { o with repeatCount := n } rest
      | .error msg => .error msg
  | "--commit" :: v :: rest =>
      if (trimText v).isEmpty then .error "--commit needs a nonempty value"
      else parseArgs { o with commit := some v } rest
  | "--help" :: rest => parseArgs { o with help := true } rest
  | "--arm" :: _ :: _ =>
      .error "--arm is only supported by the new-primitive driver"
  | arg :: _ => .error s!"unknown or incomplete argument '{arg}'"

private def helpText : String :=
  "usage: existingBench --scenario <drain-settle|blocking-submit|wait-finished|take-empty>\n" ++
  "                    [--iterations N] [--repeat R] [--commit <sha>] [--help]\n\n" ++
  "Runs one existing-surface scenario once in mode cps and prints one bench|... record on stdout.\n" ++
  "Defaults: drain-settle=4096, blocking-submit=4096, wait-finished=50, take-empty=500000.\n" ++
  "Exit 0 record printed; 1 scenario verification failure; 2 bad argument or setup failure.\n"

private def runOne (processStart : Nat) (scenario : String) (n rep : Nat)
    (commitOpt : Option String) : IO UInt32 := do
  let startTicks ← readSelfTicks
  let cpuinfo ← readRequired "/proc/cpuinfo"
  let cores ← readCores cpuinfo
  let cpuPlatform ← readCpuPlatform cpuinfo
  let kernel ← readKernel
  let pinning ← readPinning
  let commit ← detectCommit commitOpt
  let loadBefore ← readLoadAvg
  let wallNs ← runScenario scenario n
  let loadAfter ← readLoadAvg
  let endTicks ← readSelfTicks
  let endNs ← IO.monoNanosNow
  if endTicks.1 < startTicks.1 || endTicks.2 < startTicks.2 then
    setupError "process CPU tick counters went backwards while measuring"
  let userMs := (endTicks.1 - startTicks.1) * 10
  let sysMs := (endTicks.2 - startTicks.2) * 10
  let processWallMs := (endNs - processStart) / 1_000_000
  let nsPerOp := wallNs / n
  IO.println
    (s!"bench|protocol=1|repeat={rep}|scenario={sanitize scenario}|mode=cps" ++
     s!"|iterations={n}|wallNs={wallNs}|nsPerOp={nsPerOp}" ++
     s!"|processWallMs={processWallMs}" ++
     s!"|processCpuUserMs={userMs}|processCpuSysMs={sysMs}|processCpuMs={userMs + sysMs}" ++
     s!"|cores={cores}|pinning={pinning}" ++
     s!"|commit={commit}|kernel={kernel}|cpuPlatform={cpuPlatform}" ++
     s!"|loadBefore={loadBefore}|loadAfter={loadAfter}")
  (← IO.getStdout).flush
  return 0

private def run (args : List String) : IO UInt32 := do
  let processStart ← IO.monoNanosNow
  match parseArgs {} args with
  | .error msg =>
      IO.eprintln s!"existingBench: {msg}"
      return 2
  | .ok opts =>
      if opts.help then
        IO.print helpText
        return 0
      match opts.scenario with
      | none =>
          IO.eprintln "existingBench: --scenario is required (or use --help)"
          return 2
      | some scenario =>
          if defaultIterations scenario == 0 then
            IO.eprintln s!"existingBench: unknown scenario '{scenario}'"
            return 2
          let n := opts.iterations.getD (defaultIterations scenario)
          try
            runOne processStart scenario n opts.repeatCount opts.commit
          catch err =>
            let msg := toString err
            if msg.startsWith setupPrefix then
              IO.eprintln s!"existingBench: {msg}"
              return 2
            else
              IO.eprintln s!"existingBench: scenario {scenario} failed: {msg}"
              return 1

end AsyncPrimitivesExisting

public def main (args : List String) : IO UInt32 := AsyncPrimitivesExisting.run args

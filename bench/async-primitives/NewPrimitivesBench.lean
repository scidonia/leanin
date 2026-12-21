module

import LeanIn

/-!
# New-primitive candidate-only benchmark driver

Standalone driver compiled against the candidate tree by `bench/async-primitives.sh`. One invocation
runs one scenario with one arm in mode `cps` and prints exactly one `bench|...` BENCH-RECORD
(`protocol=1`) line with the optional `arm=<token>` field after `loadAfter`.

Scenarios and arms:

* `slot-lifecycle` — `slot`: `Task.Slot.new`/`complete`/`value?` per iteration; `join`:
  `Task.Join.new`/`resolveFirst?`/`value?` per iteration.
* `inline-spawn` — `inline`: `Runtime.startInlineWithCancel` on a reusable `Task.Cancel` with a
  synchronously completing `pure` computation; `spawn-await`: `Task.Async.spawn`/`Task.Async.await`
  of a `pure` computation. Both run inside one `Runtime.runFresh` root and time only the loop.
* `blocking-direct` — `direct`: width-1 `BlockingPool` with CPS recursion over
  `Runtime.spawnBlockingDirect` (no per-operation `Task.Join`); `spawn`: width-1 `BlockingPool` with
  `Runtime.spawnBlocking` wrapped in `Task.Async.spawn` and awaited each iteration. Both run inside one
  `Runtime.runFresh` root and time only the loop.
* `stream-mailbox` — `mailbox`: capacity-1 `Runtime.StreamMailbox Nat Nat` synchronous
  `trySubmit`/`takeBatch`/`Job.complete`/`Ticket.value?`/`settle` cycle; `mpsc`: capacity-1 raw
  `LaneHandoff.Mpsc` `tryOffer`/`takeDataBatch`/`settleInFlight` cycle.

Exit codes: `0` record printed; `1` scenario verification failure; `2` bad argument, unknown
scenario/arm pair, unreadable required host metadata, or setup failure. No record is printed on exit
1 or 2.
-/

open LeanIn

namespace AsyncPrimitivesNew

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

/-! ## Scenarios -/

private def runSlotLifecycleSlot (n : Nat) : IO Nat := do
  let t0 ← IO.monoNanosNow
  for _ in [0:n] do
    let s ← LeanIn.Task.Slot.new (α := Nat)
    if !(← LeanIn.Task.Slot.complete s 7) then
      verifyError "Task.Slot.complete first call returned false"
    match ← LeanIn.Task.Slot.value? s with
    | some v =>
        if v != 7 then verifyError s!"Task.Slot.value? returned {v}, expected 7"
    | none => verifyError "Task.Slot.value? returned none after complete"
  let t1 ← IO.monoNanosNow
  return t1 - t0

private def runSlotLifecycleJoin (n : Nat) : IO Nat := do
  let t0 ← IO.monoNanosNow
  for _ in [0:n] do
    let j ← LeanIn.Task.Join.new (α := Nat)
    if !(← LeanIn.Task.Join.resolveFirst? j (fun _ => pure ()) 7) then
      verifyError "Task.Join.resolveFirst? returned false on a fresh join"
    match ← LeanIn.Task.Join.value? j with
    | some v =>
        if v != 7 then verifyError s!"Task.Join.value? returned {v}, expected 7"
    | none => verifyError "Task.Join.value? returned none after resolveFirst?"
  let t1 ← IO.monoNanosNow
  return t1 - t0

private def runInlineSpawnInline (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  let root : LeanIn.Task.Async (Bool × Nat) :=
    ⟨fun k ctx => do
      let token ← LeanIn.Task.Cancel.new
      let t0 ← IO.monoNanosNow
      let mut ok := true
      for _ in [0:n] do
        match ← Runtime.startInlineWithCancel ctx token
            (pure (7 : Nat) : LeanIn.Task.Async Nat) with
        | .completed v => if v != 7 then ok := false
        | .deferred _ => ok := false
      let t1 ← IO.monoNanosNow
      k (ok, t1 - t0) ctx⟩
  let res ← Runtime.runFresh e root
  e.stop
  if !res.1 then
    verifyError "inline-spawn inline arm did not complete synchronously with value 7"
  return res.2

private def runInlineSpawnAwait (n : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  let rec loop : Nat → Bool → LeanIn.Task.Async Bool
    | 0, acc => pure acc
    | k + 1, acc => do
        let h ← LeanIn.Task.Async.spawn (pure (7 : Nat) : LeanIn.Task.Async Nat)
        let v ← LeanIn.Task.Async.await h
        loop k (acc && v == 7)
  let prog := loop n true
  let root : LeanIn.Task.Async (Bool × Nat) :=
    ⟨fun k ctx => do
      let t0 ← IO.monoNanosNow
      prog.step (fun ok ctx' => do
        let t1 ← IO.monoNanosNow
        k (ok, t1 - t0) ctx') ctx⟩
  let res ← Runtime.runFresh e root
  e.stop
  if !res.1 then
    verifyError "inline-spawn spawn-await arm returned a value other than 7"
  return res.2

private def runBlockingDirectDirect (n : Nat) (p : Runtime.BlockingPool) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  let root : LeanIn.Task.Async (Bool × Nat) :=
    ⟨fun k ctx0 => do
      let t0 ← IO.monoNanosNow
      let rec loop (i : Nat) (ok : Bool) (ctx : LeanIn.Task.Ctx) : IO Unit := do
        match i with
        | 0 =>
            let t1 ← IO.monoNanosNow
            k (ok, t1 - t0) ctx
        | m + 1 =>
            Runtime.spawnBlockingDirect p ctx (pure (7 : Nat) : IO Nat)
              (fun r ctx' =>
                let ok' := ok && (match r with
                  | .ok v => v == 7
                  | .error _ => false)
                loop m ok' ctx')
      loop n true ctx0⟩
  let res ← Runtime.runFresh e root
  e.stop
  if !res.1 then
    verifyError "blocking-direct direct arm observed a failed or mismatched result"
  return res.2

private def runBlockingDirectSpawn (n : Nat) (p : Runtime.BlockingPool)
    (hooks : Runtime.Hooks) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  let rec loop : Nat → Bool → LeanIn.Task.Async Bool
    | 0, acc => pure acc
    | k + 1, acc => do
        let h ← LeanIn.Task.Async.spawn
          (Runtime.spawnBlocking p hooks (pure (7 : Nat) : IO Nat))
        let v ← LeanIn.Task.Async.await h
        loop k (acc && v == 7)
  let prog := loop n true
  let root : LeanIn.Task.Async (Bool × Nat) :=
    ⟨fun k ctx => do
      let t0 ← IO.monoNanosNow
      prog.step (fun ok ctx' => do
        let t1 ← IO.monoNanosNow
        k (ok, t1 - t0) ctx') ctx⟩
  let res ← Runtime.runFresh e root
  e.stop
  if !res.1 then
    verifyError "blocking-direct spawn arm observed a failed or mismatched result"
  return res.2

private def runBlockingWithPool (n : Nat)
    (f : Runtime.BlockingPool → IO Nat) : IO Nat := do
  let p ← Runtime.BlockingPool.new 1
  try
    let wall ← f p
    p.shutdownAndWait
    pure wall
  catch err =>
    p.shutdownAndWait
    throw err

private def runStreamMailboxMailbox (n : Nat) : IO Nat := do
  let mb : Runtime.StreamMailbox Nat Nat ← Runtime.StreamMailbox.new 1
  let t0 ← IO.monoNanosNow
  for i in [0:n] do
    let v := i + 1
    match ← Runtime.StreamMailbox.trySubmit mb v with
    | .submitted ticket =>
        match ← Runtime.StreamMailbox.takeBatch mb 1 with
        | .batch jobs =>
            match jobs with
            | [job] =>
                if Runtime.StreamMailbox.Job.payload job != v then
                  verifyError "StreamMailbox Job.payload mismatch"
                if !(← Runtime.StreamMailbox.Job.complete job (.ok v)) then
                  verifyError "StreamMailbox Job.complete first call returned false"
                match ← Runtime.StreamMailbox.Ticket.value? ticket with
                | some r =>
                    match r with
                    | .ok got =>
                        if got != v then verifyError "StreamMailbox ticket value mismatch"
                    | .error _ => verifyError "StreamMailbox ticket carried an error"
                | none => verifyError "StreamMailbox ticket was pending after completion"
                let remaining ← Runtime.StreamMailbox.settle mb 1
                if remaining != 0 then
                  verifyError s!"StreamMailbox.settle left {remaining} in flight"
            | _ => verifyError "StreamMailbox.takeBatch did not return one job"
        | _ => verifyError "StreamMailbox.takeBatch did not return a batch"
    | _ => verifyError "StreamMailbox.trySubmit did not accept on a capacity-1 mailbox"
  let t1 ← IO.monoNanosNow
  Runtime.StreamMailbox.destroy mb
  return t1 - t0

private def runStreamMailboxMpsc (n : Nat) : IO Nat := do
  let q ← Runtime.LaneHandoff.Mpsc.new 1 1
  let t0 ← IO.monoNanosNow
  for i in [0:n] do
    let v := i + 1
    match ← Runtime.LaneHandoff.Mpsc.tryOffer q v with
    | .accepted =>
        match ← Runtime.LaneHandoff.Mpsc.takeDataBatch (α := Nat) q 1 with
        | .batch items =>
            match items with
            | [got] =>
                if got != v then verifyError "Mpsc takeDataBatch value mismatch"
                let remaining ← Runtime.LaneHandoff.Mpsc.settleInFlight q 1
                if remaining != 0 then
                  verifyError s!"Mpsc.settleInFlight left {remaining} in flight"
            | _ => verifyError "Mpsc.takeDataBatch did not return one item"
        | _ => verifyError "Mpsc.takeDataBatch did not return a batch"
    | _ => verifyError "Mpsc.tryOffer did not accept on a capacity-1 ring"
  let t1 ← IO.monoNanosNow
  Runtime.LaneHandoff.Mpsc.destroy q
  return t1 - t0

private def allowedArms (scenario : String) : List String :=
  match scenario with
  | "slot-lifecycle" => ["slot", "join"]
  | "inline-spawn" => ["inline", "spawn-await"]
  | "blocking-direct" => ["direct", "spawn"]
  | "stream-mailbox" => ["mailbox", "mpsc"]
  | _ => []

private def defaultIterations (scenario : String) : Nat :=
  match scenario with
  | "slot-lifecycle" => 100000
  | "inline-spawn" => 10000
  | "blocking-direct" => 1000
  | "stream-mailbox" => 20000
  | _ => 0

private def runScenario (scenario arm : String) (n : Nat) : IO Nat := do
  match scenario, arm with
  | "slot-lifecycle", "slot" => runSlotLifecycleSlot n
  | "slot-lifecycle", "join" => runSlotLifecycleJoin n
  | "inline-spawn", "inline" => runInlineSpawnInline n
  | "inline-spawn", "spawn-await" => runInlineSpawnAwait n
  | "blocking-direct", "direct" =>
      runBlockingWithPool n (runBlockingDirectDirect n)
  | "blocking-direct", "spawn" =>
      runBlockingWithPool n fun p => do
        let hooks ← Runtime.Hooks.new
        runBlockingDirectSpawn n p hooks
  | "stream-mailbox", "mailbox" => runStreamMailboxMailbox n
  | "stream-mailbox", "mpsc" => runStreamMailboxMpsc n
  | _, _ => setupError s!"unknown scenario/arm pair '{scenario}/{arm}'"

/-! ## Arguments and record -/

private structure Options where
  scenario    : Option String := none
  arm         : Option String := none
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
  | ["--arm"] => .error "--arm needs a value"
  | ["--iterations"] => .error "--iterations needs a value"
  | ["--repeat"] => .error "--repeat needs a value"
  | ["--commit"] => .error "--commit needs a value"
  | "--scenario" :: v :: rest =>
      if (trimText v).isEmpty then .error "--scenario needs a nonempty value"
      else parseArgs { o with scenario := some v } rest
  | "--arm" :: v :: rest =>
      if (trimText v).isEmpty then .error "--arm needs a nonempty value"
      else parseArgs { o with arm := some v } rest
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
  | arg :: _ => .error s!"unknown or incomplete argument '{arg}'"

private def helpText : String :=
  "usage: newPrimitivesBench --scenario <slot-lifecycle|inline-spawn|blocking-direct|stream-mailbox>\n" ++
  "                           --arm <slot|join|inline|spawn-await|direct|spawn|mailbox|mpsc>\n" ++
  "                           [--iterations N] [--repeat R] [--commit <sha>] [--help]\n\n" ++
  "Runs one candidate-only scenario/arm pair once in mode cps and prints one bench|... record with\n" ++
  "arm=<token> after loadAfter. Defaults: slot-lifecycle=100000, inline-spawn=10000,\n" ++
  "blocking-direct=1000, stream-mailbox=20000.\n" ++
  "Exit 0 record printed; 1 scenario verification failure; 2 bad argument or setup failure.\n"

private def runOne (processStart : Nat) (scenario arm : String) (n rep : Nat)
    (commitOpt : Option String) : IO UInt32 := do
  let startTicks ← readSelfTicks
  let cpuinfo ← readRequired "/proc/cpuinfo"
  let cores ← readCores cpuinfo
  let cpuPlatform ← readCpuPlatform cpuinfo
  let kernel ← readKernel
  let pinning ← readPinning
  let commit ← detectCommit commitOpt
  let loadBefore ← readLoadAvg
  let wallNs ← runScenario scenario arm n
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
     s!"|loadBefore={loadBefore}|loadAfter={loadAfter}|arm={sanitize arm}")
  (← IO.getStdout).flush
  return 0

private def run (args : List String) : IO UInt32 := do
  let processStart ← IO.monoNanosNow
  match parseArgs {} args with
  | .error msg =>
      IO.eprintln s!"newPrimitivesBench: {msg}"
      return 2
  | .ok opts =>
      if opts.help then
        IO.print helpText
        return 0
      match opts.scenario, opts.arm with
      | some scenario, some arm =>
          if defaultIterations scenario == 0 then
            IO.eprintln s!"newPrimitivesBench: unknown scenario '{scenario}'"
            return 2
          if !(allowedArms scenario).contains arm then
            IO.eprintln s!"newPrimitivesBench: arm '{arm}' is not valid for scenario '{scenario}'"
            return 2
          let n := opts.iterations.getD (defaultIterations scenario)
          try
            runOne processStart scenario arm n opts.repeatCount opts.commit
          catch err =>
            let msg := toString err
            if msg.startsWith setupPrefix then
              IO.eprintln s!"newPrimitivesBench: {msg}"
              return 2
            else
              IO.eprintln s!"newPrimitivesBench: scenario {scenario}/{arm} failed: {msg}"
              return 1
      | _, _ =>
          IO.eprintln "newPrimitivesBench: --scenario and --arm are required (or use --help)"
          return 2

end AsyncPrimitivesNew

public def main (args : List String) : IO UInt32 := AsyncPrimitivesNew.run args

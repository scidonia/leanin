module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Leaf
import LeanIn.Sched.Executor
import LeanIn.Async.Machine

open LeanIn

namespace BenchPlacement

/-!
# Paired placement measurement caller

Invoked as a fresh process per arm/round by `bench/placement.sh`. It runs one arm of either
`queued-placement` or `rehomed-serve`, verifies the placement/byte relations that arm claims,
and prints one `placement|protocol=1|...` record on stdout. Timing fields are measured and
printed, never compared to a threshold. Setup failures exit 2; placement/byte correctness
failures exit 1; only a verified run prints a record.
-/

private abbrev Item := LeanIn.Task.Item
private abbrev Completion := LeanIn.Async.CompletionOf IO.Error Unit

private def setupError {α : Type} (msg : String) : IO α :=
  throw (IO.userError ("setup: " ++ msg))

private def correctnessError {α : Type} (msg : String) : IO α :=
  throw (IO.userError ("correctness: " ++ msg))

/-- One-shot event: a flag under a lock and a condition variable to park on. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def trimText (s : String) : String := s.trimAscii.toString

/-- Record values contain no `|`, whitespace or `=`; host-derived strings are sanitized into that
   shape (`|` and `=` become `/`; CR, LF, tab and space become `_`). -/
private def sanitizeValue (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if c == '|' || c == '=' then '/'
    else if c == '\r' || c == '\n' || c == '\t' || c == ' ' then '_'
    else c)

private def refusalText : Runtime.WorkerPlacementRefusal → String
  | .invalidWorker => "invalidWorker"
  | .foreignWorker => "foreignWorker"
  | .stoppedLane   => "stoppedLane"

private def resultText : IO.Error → String
  | .userError msg => sanitizeValue msg
  | other => sanitizeValue (toString other)

/-! ## Host metadata (bench/PROTOCOL.md values, placement-record sanitization) -/

private structure HostMeta where
  kernel      : String
  cpuPlatform : String
  cores       : Nat
  pinning     : String

private def readRequired (path : String) : IO String := do
  try
    IO.FS.readFile path
  catch err =>
    setupError s!"cannot read {path}: {err}"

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
  | some v => pure (sanitizeValue v)
  | none => pure "unknown"

private def readKernel : IO String := do
  let fromProc? ← try
      let s ← readRequired "/proc/sys/kernel/osrelease"
      let t := trimText s
      if t.isEmpty then pure none else pure (some t)
    catch _ => pure none
  match fromProc? with
  | some v => pure (sanitizeValue v)
  | none =>
      let out ← try
          IO.Process.output { cmd := "uname", args := #["-r"] }
        catch _ => setupError "cannot read kernel release from /proc/sys/kernel/osrelease or uname -r"
      if out.exitCode == 0 then
        let t := trimText out.stdout
        if t.isEmpty then setupError "uname -r returned an empty kernel release"
        else pure (sanitizeValue t)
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
  | some v => pure (sanitizeValue v)
  | none => setupError "cannot read Cpus_allowed_list from /proc/self/status"

private def readHostMeta : IO HostMeta := do
  let cpuinfo ← readRequired "/proc/cpuinfo"
  let kernel ← readKernel
  let cpuPlatform ← readCpuPlatform cpuinfo
  let cores ← readCores cpuinfo
  let pinning ← readPinning
  pure { kernel := kernel, cpuPlatform := cpuPlatform, cores := cores, pinning := pinning }

private def readLoadAvg : IO String := do
  let text ← readRequired "/proc/loadavg"
  let toks := ((text.splitOn "\n").getD 0 "").splitOn " " |>.filter (fun t => t.length > 0)
  match toks with
  | a :: b :: c :: _ => pure s!"{sanitizeValue a}/{sanitizeValue b}/{sanitizeValue c}"
  | _ => setupError "cannot parse one/five/fifteen-minute load from /proc/loadavg"

/-! ## Command line -/

private structure RawArgs where
  workload    : Option String := none
  pair        : Option String := none
  arm         : Option String := none
  round       : Option String := none
  order       : Option String := none
  workers     : Option String := none
  targets     : Option String := none
  requests    : Option String := none
  connections : Option String := none
  commit      : Option String := none
  dirty       : Option String := none
  announce    : Option String := none

private def parseArgsGo : List String → RawArgs → Except String RawArgs
  | [], raw => .ok raw
  | "--workload" :: v :: rest, raw => parseArgsGo rest { raw with workload := some v }
  | "--pair" :: v :: rest, raw => parseArgsGo rest { raw with pair := some v }
  | "--arm" :: v :: rest, raw => parseArgsGo rest { raw with arm := some v }
  | "--round" :: v :: rest, raw => parseArgsGo rest { raw with round := some v }
  | "--order" :: v :: rest, raw => parseArgsGo rest { raw with order := some v }
  | "--workers" :: v :: rest, raw => parseArgsGo rest { raw with workers := some v }
  | "--targets" :: v :: rest, raw => parseArgsGo rest { raw with targets := some v }
  | "--requests" :: v :: rest, raw => parseArgsGo rest { raw with requests := some v }
  | "--connections" :: v :: rest, raw => parseArgsGo rest { raw with connections := some v }
  | "--commit" :: v :: rest, raw => parseArgsGo rest { raw with commit := some v }
  | "--dirty" :: v :: rest, raw => parseArgsGo rest { raw with dirty := some v }
  | "--announce" :: v :: rest, raw => parseArgsGo rest { raw with announce := some v }
  | flag :: _, _ => .error s!"unknown or incomplete option {flag}"

private def required {α : Type} (name : String) (o : Option α) : Except String α :=
  match o with
  | some v => .ok v
  | none => .error s!"missing {name}"

private def parsePos (name s : String) : Except String Nat :=
  match String.toNat? s with
  | some n => if n == 0 then .error s!"{name} must be positive" else .ok n
  | none => .error s!"{name} must be a positive integer, got {s}"

private def parseDirty (s : String) : Except String Bool :=
  match s with
  | "0" => .ok false
  | "1" => .ok true
  | _ => .error s!"--dirty must be 0 or 1, got {s}"

private def validWorkload (s : String) : Bool :=
  s == "queued-placement" || s == "rehomed-serve"

private def validPair (s : String) : Bool :=
  s == "queued-single" || s == "queued-multi" || s == "serve-single" || s == "serve-multi"

private def validArm (s : String) : Bool :=
  s == "queued-spawn-shared" || s == "queued-spawn-home-single" ||
  s == "queued-spawn-home-multi" || s == "serve-general" ||
  s == "serve-rehomed-single" || s == "serve-rehomed-multi"

private def armAllowed (workload pair arm : String) : Bool :=
  match workload, pair, arm with
  | "queued-placement", "queued-single", "queued-spawn-shared" => true
  | "queued-placement", "queued-single", "queued-spawn-home-single" => true
  | "queued-placement", "queued-multi", "queued-spawn-shared" => true
  | "queued-placement", "queued-multi", "queued-spawn-home-multi" => true
  | "rehomed-serve", "serve-single", "serve-general" => true
  | "rehomed-serve", "serve-single", "serve-rehomed-single" => true
  | "rehomed-serve", "serve-multi", "serve-general" => true
  | "rehomed-serve", "serve-multi", "serve-rehomed-multi" => true
  | _, _, _ => false

private structure Config where
  workload    : String
  pair        : String
  arm         : String
  round       : Nat
  order       : String
  workers     : Nat
  targets     : Nat
  requests    : Nat
  connections : Nat
  commit      : String
  dirty       : Bool
  announce    : Option String

private def cleanToken (s : String) : Bool :=
  !s.isEmpty && s.toList.all fun c =>
    c != '|' && c != '=' && c != '\r' && c != '\n' && c != '\t' && c != ' '

private def parseConfig (args : List String) : Except String Config := do
  let raw ← parseArgsGo args {}
  let workload ← required "--workload" raw.workload
  let pair ← required "--pair" raw.pair
  let arm ← required "--arm" raw.arm
  let roundStr ← required "--round" raw.round
  let order ← required "--order" raw.order
  let workersStr ← required "--workers" raw.workers
  let targetsStr ← required "--targets" raw.targets
  let requestsStr ← required "--requests" raw.requests
  let connectionsStr ← required "--connections" raw.connections
  let commitRaw ← required "--commit" raw.commit
  let dirtyStr ← required "--dirty" raw.dirty
  let round ← parsePos "--round" roundStr
  let workers ← parsePos "--workers" workersStr
  let targets ← parsePos "--targets" targetsStr
  let requests ← parsePos "--requests" requestsStr
  let connections ← parsePos "--connections" connectionsStr
  let dirty ← parseDirty dirtyStr
  if !validWorkload workload then throw "--workload is not queued-placement, rehomed-serve or all"
  if !validPair pair then throw s!"unknown pair {pair}"
  if !validArm arm then throw s!"unknown arm {arm}"
  if order != "AB" && order != "BA" then throw s!"--order must be AB or BA, got {order}"
  if !cleanToken commitRaw then throw "--commit must be nonempty without |, = or whitespace"
  if !armAllowed workload pair arm then
    throw s!"arm {arm} is not valid for workload {workload} pair {pair}"
  if workers < 3 then throw "--workers must be at least 3"
  if targets == 0 || targets > workers - 1 then
    throw "--targets must satisfy 1 <= targets <= workers - 1"
  if (arm == "queued-spawn-home-multi" || arm == "serve-rehomed-multi") && targets < 2 then
    throw s!"arm {arm} requires --targets >= 2"
  if (arm == "queued-spawn-home-multi" || arm == "serve-rehomed-multi") && connections < targets then
    throw s!"arm {arm} requires --connections >= --targets"
  let serve := arm == "serve-general" || arm == "serve-rehomed-single" || arm == "serve-rehomed-multi"
  if serve && raw.announce.isNone then throw s!"arm {arm} requires --announce <path>"
  if !serve && raw.announce.isSome then throw s!"arm {arm} does not take --announce"
  pure {
    workload := workload, pair := pair, arm := arm, round := round, order := order,
    workers := workers, targets := targets, requests := requests,
    connections := connections, commit := sanitizeValue commitRaw, dirty := dirty,
    announce := raw.announce }

/-! ## Shared helpers -/

private def expectedForQueued (arm : String) (targets j : Nat) : Nat :=
  if arm == "queued-spawn-shared" then 0
  else if arm == "queued-spawn-home-single" then 1
  else 1 + (j % targets)

private def expectedForServe (arm : String) (targets ord : Nat) : Nat :=
  if arm == "serve-general" then 0
  else if arm == "serve-rehomed-single" then 1
  else 1 + (ord % targets)

private def targetWorkers (arm : String) (targets : Nat) : List Nat :=
  if arm == "queued-spawn-shared" || arm == "serve-general" then [0]
  else if arm == "queued-spawn-home-single" || arm == "serve-rehomed-single" then [1]
  else (List.range targets).map (fun k => k + 1)

private def lookupWorkerByTid (pairs : List (Nat × Nat)) (tid : Nat) : Option Nat :=
  (pairs.find? (fun p => p.2 == tid)).map (fun p => p.1)

private def tidOf (pairs : List (Nat × Nat)) (worker : Nat) : IO Nat := do
  match pairs.find? (fun p => p.1 == worker) with
  | some (_, t) => pure t
  | none => setupError s!"carrier worker {worker} has no recorded owner tid"

private def waitOwnerTid {cap : Nat} (c : Runtime.Carriers cap) (worker : Nat) : IO Nat := do
  let mut found : Option Nat := none
  let mut fuel := 30000
  while found.isNone && 0 < fuel do
    fuel := fuel - 1
    let obs ← Runtime.Carriers.loopObservations c
    match obs.find? (fun o => o.workerIndex == worker) with
    | some o =>
        match o.ownerTid with
        | some tid => found := some tid
        | none => IO.sleep 1
    | none => IO.sleep 1
  match found with
  | some tid => pure tid
  | none => setupError s!"carrier worker {worker} did not record an owner tid"

private def ownerTidPairs {cap : Nat} (c : Runtime.Carriers cap) : IO (List (Nat × Nat)) := do
  let rows ← Runtime.Carriers.loopObservations c
  rows.mapM fun o => do
    match o.ownerTid with
    | some tid => pure (o.workerIndex, tid)
    | none => setupError s!"carrier worker {o.workerIndex} recorded no owner tid"

private def awaitAll (handles : List (LeanIn.Task.Task Unit)) : LeanIn.Task.Async Unit :=
  let rec go : List (LeanIn.Task.Task Unit) → LeanIn.Task.Async Unit
    | [] => pure ()
    | h :: rest => do
        let _ ← LeanIn.Task.Async.await h
        go rest
  go handles

private def emitRecord (cfg : Config) (host : HostMeta)
    (loadBefore loadAfter : String)
    (accepted settled : Nat)
    (placedByWorker bodyTargetWorkerMatches : String)
    (bodyTargetTidMatch : Nat)
    (bodyTargetTids : String)
    (directHits fallbacks bytesIn bytesOut : Nat)
    (elapsedNs nsPerOp : Nat) : IO Unit := do
  let line := String.intercalate "|" [
    "placement",
    "protocol=1",
    s!"workload={cfg.workload}",
    s!"pair={cfg.pair}",
    s!"round={cfg.round}",
    s!"order={cfg.order}",
    s!"arm={cfg.arm}",
    s!"commit={cfg.commit}",
    s!"kernel={host.kernel}",
    s!"cpuPlatform={host.cpuPlatform}",
    s!"cores={host.cores}",
    s!"pinning={host.pinning}",
    s!"workers={cfg.workers}",
    s!"targets={cfg.targets}",
    s!"requests={cfg.requests}",
    s!"connections={cfg.connections}",
    s!"accepted={accepted}",
    s!"settled={settled}",
    s!"placedByWorker={placedByWorker}",
    s!"bodyTargetWorkerMatches={bodyTargetWorkerMatches}",
    s!"bodyTargetTidMatch={bodyTargetTidMatch}",
    s!"bodyTargetTids={bodyTargetTids}",
    s!"directHits={directHits}",
    s!"fallbacks={fallbacks}",
    s!"bytesIn={bytesIn}",
    s!"bytesOut={bytesOut}",
    s!"loadBefore={loadBefore}",
    s!"loadAfter={loadAfter}",
    s!"elapsedNs={elapsedNs}",
    s!"nsPerOp={nsPerOp}",
    s!"dirty={if cfg.dirty then 1 else 0}"
  ]
  IO.println line
  (← IO.getStdout).flush

/-! ## Workload queued-placement -/

private structure RootObs where
  index          : Nat
  expectedWorker : Nat
  laneWorker     : Option Nat
  tokenSame      : Bool
  tid            : Nat
deriving Inhabited

private def observedOf (ownerTids : List (Nat × Nat)) (laneWorker : Option Nat)
    (tokenSame : Bool) (tid : Nat) : Nat :=
  match laneWorker, tokenSame with
  | some w, true => w
  | _, _ =>
      match lookupWorkerByTid ownerTids tid with
      | some w => w
      | none => 999

private def laneOkOf (laneWorker : Option Nat) (tokenSame : Bool) : Bool :=
  match laneWorker with
  | some _ => tokenSame
  | none => true

/-- Await the release gate, signalling the fixture-owned parked counter once this root's
    waiter is registered. Before release the gate has no value, so `onReady` registers the
    waiter and returns; after release the fast path runs the continuation inline. -/
private def parkOnGate (gate : LeanIn.Task.Join Unit) (onParked : IO Unit) :
    LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
    match ← LeanIn.Task.Join.value? gate with
    | some () => k () ctx
    | none =>
        LeanIn.Task.Join.onReady gate ctx k
        onParked
        pure ()⟩

private partial def releaseGates {cap : Nat} (e : Runtime.Executor cap) (arm : String)
    (targets : Nat) (gates : Array (LeanIn.Task.Join Unit)) (j : Nat) : IO Unit := do
  if j >= gates.size then
    pure ()
  else
    let gate ← match gates[j]? with
      | some g => pure g
      | none => setupError s!"gate index {j} out of range"
    let worker := expectedForQueued arm targets j
    let push : LeanIn.Task.Item → BaseIO Unit := fun it =>
      Sched.Executor.pushHome e worker it
    LeanIn.Task.Join.resolve gate push ()
    releaseGates e arm targets gates (j + 1)

private def runQueued (cfg : Config) : IO Unit := do
  let host ← readHostMeta
  let loadBefore ← readLoadAvg
  let e ← Sched.Executor.new Item 0 cfg.workers
  -- Phase 1: worker 0's carrier only. Roots spawned before the remaining target carriers
  -- start cannot be stolen off worker 0's shared local queue; they park on their release
  -- gates before those carriers start, and their release continuations are delivered to the
  -- owner pinned lane, which no sibling carrier can steal.
  let c0 ← Runtime.startCarriersFrom e 0 1
  let tid0 ← waitOwnerTid c0 0
  let gatesList ← (List.range cfg.requests).mapM fun _ =>
    (LeanIn.Task.Join.new (α := Unit) : IO (LeanIn.Task.Join Unit))
  let gates := gatesList.toArray
  let mut slots : Array (Std.Mutex (Option RootObs)) := #[]
  for _ in [0:cfg.requests] do
    slots := slots.push (← Std.Mutex.new (none : Option RootObs))
  let parkedCount ← Std.Mutex.new (0 : Nat)
  let allParked ← Event.new
  let onParked : IO Unit := do
    let n ← parkedCount.atomically do
      let x ← get
      set (x + 1)
      pure (x + 1)
    if n == cfg.requests then
      Event.signal allParked
  let mut handles : Array (LeanIn.Task.Task Unit) := #[]
  let mut accepted := 0
  for j in [0:cfg.requests] do
    let gate ← match gates[j]? with
      | some g => pure g
      | none => setupError s!"gate index {j} out of range"
    let slot ← match slots[j]? with
      | some s => pure s
      | none => setupError s!"slot index {j} out of range"
    let expected := expectedForQueued cfg.arm cfg.targets j
    let body : LeanIn.Task.Async Unit := do
      let _ ← parkOnGate gate onParked
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      let tid ← LeanIn.Task.Async.ofIO tidNow
      LeanIn.Task.Async.ofIO do
        let (laneWorker, tokenSame) :=
          match lane with
          | some (tok, w) =>
              (some w, Sched.Executor.OwnerToken.same tok (Sched.Executor.ownerToken e))
          | none => (none, false)
        let observation : RootObs :=
          { index := j, expectedWorker := expected,
            laneWorker := laneWorker, tokenSame := tokenSame, tid := tid }
        slot.atomically do
          set (some observation)
    if cfg.arm == "queued-spawn-shared" then
      let h ← Runtime.Spawn.spawn e .normal body
      handles := handles.push h
      accepted := accepted + 1
    else
      match ← Runtime.Spawn.spawnOn e expected body with
      | .ok h =>
          handles := handles.push h
          accepted := accepted + 1
      | .error reason =>
          correctnessError s!"spawnOn worker {expected} refused: {refusalText reason}"
  let startRest : IO (Runtime.Carriers 0 × List (Nat × Nat)) := do
    let cRest ← Runtime.startCarriersFrom e 1 cfg.targets
    for k in List.range cfg.targets do
      let _ ← waitOwnerTid cRest (k + 1)
    let restTids ← ownerTidPairs cRest
    pure (cRest, restTids)
  let (cRest, restTids) ←
    if cfg.arm == "queued-spawn-shared" then do
      Event.wait allParked
      startRest
    else do
      let rest ← startRest
      Event.wait allParked
      pure rest
  let ownerTids := (0, tid0) :: restTids
  let doneEv ← Event.new
  let waiter : LeanIn.Task.Async Unit := do
    let _ ← awaitAll handles.toList
    LeanIn.Task.Async.ofIO (Event.signal doneEv)
  match ← Runtime.Spawn.spawnOn e 0 waiter with
  | .ok _ => pure ()
  | .error reason => setupError s!"waiter spawn on worker 0 refused: {refusalText reason}"
  let t0 ← IO.monoNanosNow
  releaseGates e cfg.arm cfg.targets gates 0
  Event.wait doneEv
  let t1 ← IO.monoNanosNow
  let elapsedNs := if t1 >= t0 then t1 - t0 else 0
  Runtime.Carriers.stop cRest
  Runtime.Carriers.stop c0
  Runtime.Carriers.join cRest
  Runtime.Carriers.join c0
  let loadAfter ← readLoadAvg
  let mut roots : List RootObs := []
  for j in [0:cfg.requests] do
    let slot ← match slots[j]? with
      | some s => pure s
      | none => setupError s!"slot index {j} out of range"
    match ← slot.atomically do pure (← get) with
    | some o => roots := roots ++ [o]
    | none => correctnessError s!"root {j} did not record a body observation"
  if roots.length != cfg.requests then
    correctnessError s!"observed {roots.length} roots, expected {cfg.requests}"
  for j in [0:cfg.requests] do
    let count := (roots.filter (fun o => o.index == j)).length
    if count != 1 then
      correctnessError s!"root {j} ran {count} times, expected once"
  if accepted != cfg.requests then
    correctnessError s!"accepted {accepted} roots, expected {cfg.requests}"
  let targets := targetWorkers cfg.arm cfg.targets
  let mut matched := 0
  let mut tidMatch := true
  let mut observedOutside := false
  for o in roots do
    let observed := observedOf ownerTids o.laneWorker o.tokenSame o.tid
    let laneOk := laneOkOf o.laneWorker o.tokenSame
    if observed == o.expectedWorker && laneOk then
      matched := matched + 1
    if !targets.contains observed then
      observedOutside := true
    let expectedTid ← tidOf ownerTids o.expectedWorker
    if o.tid != expectedTid || !laneOk then
      tidMatch := false
  if observedOutside then
    let desc := String.intercalate "," (roots.map fun o =>
      s!"i{o.index}:w{observedOf ownerTids o.laneWorker o.tokenSame o.tid}/e{o.expectedWorker}:t{o.tid}:lane{laneOkOf o.laneWorker o.tokenSame}")
    correctnessError s!"a queued body ran on a worker outside target workers: roots={desc} ownerTids={ownerTids}"
  if matched != cfg.requests then
    correctnessError s!"queued placement matched {matched}/{cfg.requests}"
  if !tidMatch then
    correctnessError "queued body tid did not match its expected target worker's owner tid"
  let mut placedParts : List String := []
  for w in targets do
    let count := (roots.filter fun o =>
      observedOf ownerTids o.laneWorker o.tokenSame o.tid == w).length
    placedParts := placedParts ++ [s!"w{w}:{count}"]
  let mut tidParts : List String := []
  for w in targets do
    let t ← tidOf ownerTids w
    tidParts := tidParts ++ [s!"w{w}:{t}"]
  let nsPerOp := elapsedNs / cfg.requests
  emitRecord cfg host loadBefore loadAfter
    accepted cfg.requests
    (String.intercalate "," placedParts)
    s!"{matched}/{cfg.requests}"
    (if tidMatch then 1 else 0)
    (String.intercalate "," tidParts)
    0 0 0 0 elapsedNs nsPerOp

/-! ## Workload rehomed-serve -/

private structure ServeEntry where
  ordinal        : Nat
  tid            : Nat
  acceptedLoop   : Option Nat
  expectedWorker : Nat
  bytesIn        : Nat := 0
  bytesOut       : Nat := 0
  exchanges      : Nat := 0
  done           : Bool := false
  failed         : Bool := false
  failText       : String := "none"
deriving Inhabited

private structure ServeAgg where
  nextOrdinal : Nat := 0
  entries     : List ServeEntry := []
deriving Inhabited

private def requestBytes : ByteArray := "placement-request\n".toUTF8
private def replyBytes : ByteArray := "placement-reply\n".toUTF8

private def aggAlloc (agg : Std.Mutex ServeAgg) (tid : Nat) (acceptedLoop : Option Nat)
    (expectedFor : Nat → Nat) : IO Nat :=
  agg.atomically do
    let s : ServeAgg ← get
    let ord := s.nextOrdinal
    let entry : ServeEntry :=
      { ordinal := ord, tid := tid, acceptedLoop := acceptedLoop,
        expectedWorker := expectedFor ord }
    set { s with nextOrdinal := ord + 1, entries := s.entries ++ [entry] }
    pure ord

private def aggFinish (agg : Std.Mutex ServeAgg) (ordinal bytesIn bytesOut exchanges : Nat)
    (done failed : Bool) (failText : String) : IO Unit :=
  agg.atomically do
    let s : ServeAgg ← get
    set { s with entries := s.entries.map fun (e : ServeEntry) =>
      if e.ordinal == ordinal then
        { e with bytesIn := bytesIn, bytesOut := bytesOut, exchanges := exchanges,
                 done := done, failed := failed, failText := failText }
      else e }

private partial def serveBodyRead (c : Runtime.Conn) (remaining : Nat) (acc : ByteArray)
    (bytesIn bytesOut exchanges : Nat)
    (onDone : Nat → Nat → Nat → IO Unit)
    (onFail : String → Nat → Nat → Nat → IO Unit) : IO Unit := do
  if remaining == 0 then
    onDone bytesIn bytesOut exchanges
  else
    Runtime.Io.recvRaw c (256 : UInt64) fun r => do
      match r with
      | .error err => onFail s!"recv: {err}" bytesIn bytesOut exchanges
      | .ok none => onFail "eof before framed request" bytesIn bytesOut exchanges
      | .ok (some chunk) => do
          let acc' := acc ++ chunk
          let hasNL := acc'.toList.any (fun b : UInt8 => b == 10)
          if !hasNL && acc'.size > requestBytes.size then
            onFail "request frame exceeds expected length" bytesIn bytesOut exchanges
          else if hasNL then
            if acc' == requestBytes then
              let bytesIn' := bytesIn + acc'.size
              Runtime.Io.sendAllRaw c #[replyBytes] fun w => do
                match w with
                | .error err => onFail s!"send: {err}" bytesIn' bytesOut exchanges
                | .ok () =>
                    serveBodyRead c (remaining - 1) ByteArray.empty bytesIn'
                      (bytesOut + replyBytes.size) (exchanges + 1) onDone onFail
            else
              onFail s!"unexpected request frame of {acc'.size} bytes" bytesIn bytesOut exchanges
          else
            serveBodyRead c remaining acc' bytesIn bytesOut exchanges onDone onFail

private def makeServeBody (agg : Std.Mutex ServeAgg) (arm : String) (targets requests : Nat) :
    Runtime.Conn → Completion → IO Unit :=
  fun c completion => do
    let tid ← tidNow
    let acceptedLoop ← Runtime.Conn.acceptedLoopId? c
    let ordinal ← aggAlloc agg tid acceptedLoop (expectedForServe arm targets)
    let claimed ← Std.Mutex.new (false : Bool)
    let claim : IO Bool := claimed.atomically do
      if ← get then return false
      set true
      return true
    let finishDone (bytesIn bytesOut exchanges : Nat) : IO Unit := do
      if ← claim then
        aggFinish agg ordinal bytesIn bytesOut exchanges true false "none"
        completion.done ()
    let finishFail (msg : String) (bytesIn bytesOut exchanges : Nat) : IO Unit := do
      if ← claim then
        aggFinish agg ordinal bytesIn bytesOut exchanges false true (sanitizeValue msg)
        completion.fail (IO.userError msg)
    try
      serveBodyRead c requests ByteArray.empty 0 0 0 finishDone finishFail
    catch err =>
      finishFail (toString err) 0 0 0

private def sumDirectCounts (loops : List Runtime.Io.CarrierLoop) : IO (Nat × Nat) := do
  let mut hits := 0
  let mut fallbacks := 0
  for l in loops do
    let (h, f) ← Runtime.Io.CarrierLoop.directOpCounts l
    hits := hits + h
    fallbacks := fallbacks + f
  pure (hits, fallbacks)

private structure ServeRun where
  ok        : Bool
  result    : String
  t0        : Option Nat
  t1        : Nat
  hits      : Nat
  fallbacks : Nat

private def runServe (cfg : Config) : IO Unit := do
  let host ← readHostMeta
  let loadBefore ← readLoadAvg
  let announcePath := match cfg.announce with
    | some p => p
    | none => ""
  if announcePath.isEmpty then setupError "serve arm requires --announce <path>"
  let acceptorTid ← tidNow
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new Item 0 cfg.workers
  -- serve-general runs serveSingleOwner on the calling thread's own acceptor loop with worker 0
  -- reserved for that driver (no carriers started); the rehomed arms start target carriers 1..targets
  -- and reserve worker 0 for the acceptor driver.
  let (carriersOpt, carrierTids) ←
    if cfg.arm == "serve-general" then
      pure ((none : Option (Runtime.Carriers 0)), ([] : List (Nat × Nat)))
    else do
      let c ← Runtime.startCarriersFrom e 1 cfg.targets
      for k in List.range cfg.targets do
        let _ ← waitOwnerTid c (k + 1)
      let tids ← ownerTidPairs c
      pure (some c, tids)
  let allTids := (0, acceptorTid) :: carrierTids
  let targetLoops : List (Nat × Runtime.Io.CarrierLoop) ←
    match carriersOpt with
    | none => pure []
    | some c =>
        if cfg.arm == "serve-rehomed-single" then do
          match Runtime.Carriers.loopFor? c 1 with
          | some l => pure [(1, l)]
          | none => setupError "carrier worker 1 has no started loop"
        else if cfg.arm == "serve-rehomed-multi" then do
          let mut pairs : List (Nat × Runtime.Io.CarrierLoop) := []
          for k in List.range cfg.targets do
            let w := k + 1
            match Runtime.Carriers.loopFor? c w with
            | some l => pairs := pairs ++ [(w, l)]
            | none => setupError s!"carrier worker {w} has no started loop"
          pure pairs
        else
          pure []
  let agg ← Std.Mutex.new ({} : ServeAgg)
  let body := makeServeBody agg cfg.arm cfg.targets cfg.requests
  let served ← Runtime.withCarrierLoop fun acceptor => do
    match ← acceptor.ownerTid? with
    | some owner =>
        if owner != acceptorTid then
          setupError s!"acceptor loop owner tid {owner} is not calling thread {acceptorTid}"
    | none => setupError "acceptor loop has no owner tid"
    let directLoops : List Runtime.Io.CarrierLoop :=
      if cfg.arm == "serve-general" then [acceptor]
      else targetLoops.map (fun p => p.2)
    let (h0, f0) ← sumDirectCounts directLoops
    let t0Ref ← Std.Mutex.new (none : Option Nat)
    let announceCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let t ← IO.monoNanosNow
      t0Ref.atomically do set (some t)
      let text ← match addr with
        | .v4 a => pure s!"127.0.0.1:{a.port}"
        | .v6 _ => throw (IO.userError "announce address is not IPv4 loopback")
      IO.FS.writeFile ⟨announcePath⟩ (text ++ "\n")
    let result ←
      if cfg.arm == "serve-general" then do
        match ← Runtime.serveSingleOwner acceptor e hooks (Runtime.loopback 0)
            (some cfg.connections) announceCb body with
        | .ok () => pure (.ok () : Except String Unit)
        | .error err => pure (.error (resultText err))
      else do
        match ← Runtime.serveRehomed e acceptor targetLoops hooks (Runtime.loopback 0)
            (some cfg.connections) announceCb body with
        | .ok () => pure (.ok () : Except String Unit)
        | .error (.refused reason) => pure (.error ("refused:" ++ refusalText reason))
        | .error (.failed err) => pure (.error (resultText err))
    let t1 ← IO.monoNanosNow
    let (h1, f1) ← sumDirectCounts directLoops
    let t0? ← t0Ref.atomically do pure (← get)
    let hits := if h1 >= h0 then h1 - h0 else 0
    let fallbacks := if f1 >= f0 then f1 - f0 else 0
    let ok := match result with
      | .ok () => true
      | .error _ => false
    let text := match result with
      | .ok () => "ok"
      | .error msg => msg
    pure ({ ok := ok, result := text, t0 := t0?, t1 := t1, hits := hits, fallbacks := fallbacks } :
      ServeRun)
  match carriersOpt with
  | some c =>
      Runtime.Carriers.stop c
      Runtime.Carriers.join c
  | none => pure ()
  let loadAfter ← readLoadAvg
  if !served.ok then
    correctnessError s!"serve call failed: {served.result}"
  let t0 ← match served.t0 with
    | some t => pure t
    | none => setupError "serve arm did not run its announce callback"
  let elapsedNs := if served.t1 >= t0 then served.t1 - t0 else 0
  let aggState ← agg.atomically do pure (← get)
  let entries := aggState.entries
  let mut totalBytesIn := 0
  let mut totalBytesOut := 0
  let mut doneCount := 0
  let mut matched := 0
  let mut tidAll := true
  let targets := targetWorkers cfg.arm cfg.targets
  let mut actualWorkers : List (Nat × Option Nat) := []
  for e in entries do
    totalBytesIn := totalBytesIn + e.bytesIn
    totalBytesOut := totalBytesOut + e.bytesOut
    if e.done && !e.failed && e.exchanges == cfg.requests then
      doneCount := doneCount + 1
    let expectedW := expectedForServe cfg.arm cfg.targets e.ordinal
    let expectedTid ← tidOf allTids expectedW
    let actualW := lookupWorkerByTid allTids e.tid
    actualWorkers := actualWorkers ++ [(e.ordinal, actualW)]
    if actualW == some expectedW && e.expectedWorker == expectedW then
      matched := matched + 1
    if !(e.tid == expectedTid && e.acceptedLoop == some expectedTid) then
      tidAll := false
  if entries.length != cfg.connections then
    correctnessError s!"serve observed {entries.length} bodies, expected {cfg.connections}"
  if doneCount != cfg.connections then
    correctnessError s!"serve settled {doneCount}/{cfg.connections} bodies"
  for n in [0:cfg.connections] do
    let count := (entries.filter (fun e => e.ordinal == n)).length
    if count != 1 then
      correctnessError s!"connection ordinal {n} recorded {count} times, expected once"
  if matched != cfg.connections then
    let desc := String.intercalate "," (entries.map fun e =>
      s!"o{e.ordinal}:tid{e.tid}:loop{e.acceptedLoop}:exp{e.expectedWorker}:aw{lookupWorkerByTid allTids e.tid}")
    correctnessError s!"serve target WorkerMatches {matched}/{cfg.connections}: entries={desc} allTids={allTids}"
  if !tidAll then
    let desc := String.intercalate "," (entries.map fun e =>
      s!"o{e.ordinal}:tid{e.tid}:loop{e.acceptedLoop}:exp{e.expectedWorker}")
    correctnessError s!"serve body/accepted-loop tid did not match expected target owner tid: entries={desc} allTids={allTids}"
  let expectedBytesIn := cfg.requests * cfg.connections * requestBytes.size
  let expectedBytesOut := cfg.requests * cfg.connections * replyBytes.size
  if totalBytesIn != expectedBytesIn then
    correctnessError s!"serve bytesIn {totalBytesIn}, expected {expectedBytesIn}"
  if totalBytesOut != expectedBytesOut then
    correctnessError s!"serve bytesOut {totalBytesOut}, expected {expectedBytesOut}"
  for e in entries do
    if e.bytesIn != cfg.requests * requestBytes.size ||
        e.bytesOut != cfg.requests * replyBytes.size then
      correctnessError s!"serve connection {e.ordinal} byte totals do not match the request count"
  let mut placedParts : List String := []
  for w in targets do
    let count := (entries.filter (fun e =>
      lookupWorkerByTid allTids e.tid == some w)).length
    placedParts := placedParts ++ [s!"w{w}:{count}"]
  let mut tidParts : List String := []
  for w in targets do
    let t ← tidOf allTids w
    tidParts := tidParts ++ [s!"w{w}:{t}"]
  let exchangesTotal := cfg.requests * cfg.connections
  let nsPerOp := elapsedNs / exchangesTotal
  emitRecord cfg host loadBefore loadAfter
    cfg.connections cfg.connections
    (String.intercalate "," placedParts)
    s!"{matched}/{cfg.connections}"
    (if tidAll then 1 else 0)
    (String.intercalate "," tidParts)
    served.hits served.fallbacks totalBytesIn totalBytesOut elapsedNs nsPerOp

public def runMain (args : List String) : IO UInt32 := do
  try
    let cfg ← match parseConfig args with
      | .ok cfg => pure cfg
      | .error msg => setupError msg
    if cfg.workload == "queued-placement" then
      runQueued cfg
    else if cfg.workload == "rehomed-serve" then
      runServe cfg
    else
      setupError s!"unknown workload {cfg.workload}"
    return 0
  catch err =>
    match err with
    | .userError msg =>
        if msg.startsWith "correctness:" then
          IO.eprintln s!"placement: {msg}"
          return 1
        else
          IO.eprintln s!"placement: setup failure: {msg}"
          return 2
    | other =>
        IO.eprintln s!"placement: setup failure: {other}"
        return 2

end BenchPlacement

public def main (args : List String) : IO UInt32 :=
  try
    BenchPlacement.runMain args
  catch err =>
    IO.eprintln s!"placement: setup failure: {err}"
    return 2

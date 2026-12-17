module

import Std

/-!
# `native-sync-direct` — direct C-core attribution helper for `native-sync`

Standalone BENCH-RECORD (`protocol=1`) producer that calls the private native sync core symbols
`np_sync_*` directly through local ABI mirrors, without importing `LeanIn.Task.Sync`. It emits one record
with the required fields and the `native-sync` optional field order:
`family, path, case, waiters, completed, samples, p50Ns, p99Ns, p999Ns` (`path=c-direct`). Exit codes:
0 record printed; 1 verification failure; 2 bad argument, unsupported pair or setup failure. No record is
printed on a nonzero exit.
-/

namespace NativeSyncDirect

opaque Waiter : Type
opaque ChanCore : Type
opaque SemCore : Type
opaque WaitNode : Type

inductive ChanSendFast where
  | closed
  | sentNoWake
  | full
  | sentWake (wakees : List Waiter)

inductive ChanRecvFast (α : Type) where
  | valueNoWake (value : α)
  | valueWake (value : α) (wakees : List Waiter)
  | empty
  | closed

instance : Nonempty ChanSendFast := ⟨.closed⟩
instance {α : Type} : Nonempty (ChanRecvFast α) := ⟨.empty⟩

@[extern "np_sync_chan_new"] opaque chanNew (capacity : Nat) : IO ChanCore
@[extern "np_sync_chan_destroy"] opaque chanDestroy (c : @& ChanCore) : BaseIO Unit
@[extern "np_sync_chan_try_send"] opaque chanTrySend {α : Type} (c : @& ChanCore)
  (v : @& α) : BaseIO ChanSendFast
@[extern "np_sync_chan_try_recv"] opaque chanTryRecv {α : Type} (c : @& ChanCore) :
  BaseIO (ChanRecvFast α)
@[extern "np_sync_chan_close"] opaque chanClose (c : @& ChanCore) : BaseIO (List Waiter)
@[extern "np_sync_chan_lock"] opaque chanLock (c : @& ChanCore) : BaseIO Unit
@[extern "np_sync_chan_unlock"] opaque chanUnlock (c : @& ChanCore) : BaseIO Unit
@[extern "np_sync_chan_send_ready_locked"] opaque chanSendReadyLocked (c : @& ChanCore) :
  BaseIO UInt8
@[extern "np_sync_chan_recv_ready_locked"] opaque chanRecvReadyLocked (c : @& ChanCore) :
  BaseIO UInt8
@[extern "np_sync_chan_park_send_locked"] opaque chanParkSendLocked
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8
@[extern "np_sync_chan_park_recv_locked"] opaque chanParkRecvLocked
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8
@[extern "np_sync_chan_cancel_node"] opaque chanCancelNode
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO (Option Waiter)

@[extern "np_sync_sem_new"] opaque semNew (permits : Nat) : IO SemCore
@[extern "np_sync_sem_destroy"] opaque semDestroy (s : @& SemCore) : BaseIO Unit
@[extern "np_sync_sem_try_acquire"] opaque semTryAcquire (s : @& SemCore) : BaseIO UInt8
@[extern "np_sync_sem_release"] opaque semRelease (s : @& SemCore) : BaseIO (List Waiter)
@[extern "np_sync_sem_lock"] opaque semLock (s : @& SemCore) : BaseIO Unit
@[extern "np_sync_sem_unlock"] opaque semUnlock (s : @& SemCore) : BaseIO Unit
@[extern "np_sync_sem_try_acquire_locked"] opaque semTryAcquireLocked
  (s : @& SemCore) : BaseIO UInt8
@[extern "np_sync_sem_park_locked"] opaque semParkLocked
  (s : @& SemCore) (node : @& WaitNode) : BaseIO UInt8
@[extern "np_sync_sem_cancel_node"] opaque semCancelNode
  (s : @& SemCore) (node : @& WaitNode) : BaseIO (Option Waiter)

@[extern "np_sync_node_new"] opaque nodeNew : IO WaitNode
@[extern "np_sync_node_destroy"] opaque nodeDestroy (node : @& WaitNode) : BaseIO Unit

private def setupPrefix : String := "setup: "

private def setupError {α : Type} (msg : String) : IO α :=
  throw (IO.userError (setupPrefix ++ msg))

private def sanitize (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if c == '|' then '/' else if c == '\n' || c == '\r' then ' ' else c)

private def trimText (s : String) : String := s.trimAscii.toString

private def readRequired (path : String) : IO String := do
  try IO.FS.readFile path
  catch err => setupError s!"cannot read {path}: {err}"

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
  | none => setupError "cannot parse utime/stime from /proc/self/stat"

private def readLoadAvg : IO String := do
  let text ← readRequired "/proc/loadavg"
  let toks := (text.splitOn " ").filter (fun t => t.length > 0)
  match toks with
  | a :: b :: c :: _ => pure s!"{sanitize a}/{sanitize b}/{sanitize c}"
  | _ => setupError "cannot parse /proc/loadavg"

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
          | some a, some b => if a <= b then go rest (acc + (b - a + 1)) else none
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
  if n == 0 then setupError "cannot determine online logical CPU count" else pure n

private def readCpuPlatform (cpuinfo : String) : IO String := do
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
  match find (cpuinfo.splitOn "\n") with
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
    let out ← try IO.Process.output { cmd := "uname", args := #["-r"] }
      catch _ => setupError "cannot read kernel release"
    if out.exitCode == 0 then
      let t := trimText out.stdout
      if t.isEmpty then setupError "uname -r returned an empty kernel release" else pure (sanitize t)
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
    let out ← try IO.Process.output { cmd := "git", args := #["rev-parse", "HEAD"] }
      catch _ => pure { exitCode := 1, stdout := "", stderr := "" }
    if out.exitCode == 0 then
      let t := trimText out.stdout
      if t.isEmpty then pure "unknown" else pure (sanitize t)
    else pure "unknown"

private def percentileOf (sorted : List Nat) (pNum pDen : Nat) : Nat :=
  match sorted.length with
  | 0 => 0
  | n =>
    let rank := (pNum * n + pDen - 1) / pDen
    let idx := min (n - 1) (rank - 1)
    sorted.getD idx 0

private def optionalFields (family caseName : String) (waiters completed : Nat)
    (samples : List Nat) : List (String × String) :=
  let sorted := samples.mergeSort (· ≤ ·)
  [("family", family),
   ("path", "c-direct"),
   ("case", caseName),
   ("waiters", toString waiters),
   ("completed", toString completed),
   ("samples", toString samples.length),
   ("p50Ns", toString (percentileOf sorted 50 100)),
   ("p99Ns", toString (percentileOf sorted 99 100)),
   ("p999Ns", toString (percentileOf sorted 999 1000))]

private structure Config where
  family : String := "channel"
  caseName : String := "parked"
  waiters : Nat := 1
  mode : String := "cps"
  iterations : Nat := 1000
  repeatCount : Nat := 1
  commit : Option String := none
  help : Bool := false

private def usage : String :=
  "Usage: native-sync-direct --mode <async|cps> [options]\n" ++
  "  --family <channel|mutex|semaphore>  (default channel)\n" ++
  "  --case <contention|parked|cancel|close> (default parked)\n" ++
  "  --waiters <N>                       (default 1; 1..256)\n" ++
  "  --iterations <N>                    (default 1000; positive)\n" ++
  "  --repeat <R>                         (default 1; positive)\n" ++
  "  --commit <sha>                      commit override\n" ++
  "  --help                              print this usage\n"

private def parsePositive (flag value : String) : Except String Nat :=
  match String.toNat? value with
  | some n => if n == 0 then .error s!"{flag} must be a positive integer" else .ok n
  | none => .error s!"{flag} must be a positive integer, got {value}"

private partial def parseArgs (o : Config) : List String → Except String Config
  | [] => .ok o
  | ["--family"] => .error "--family needs a value"
  | ["--case"] => .error "--case needs a value"
  | ["--waiters"] => .error "--waiters needs a value"
  | ["--mode"] => .error "--mode needs a value"
  | ["--iterations"] => .error "--iterations needs a value"
  | ["--repeat"] => .error "--repeat needs a value"
  | ["--commit"] => .error "--commit needs a value"
  | "--family" :: v :: rest =>
    match v with
    | "channel" | "mutex" | "semaphore" => parseArgs { o with family := v } rest
    | _ => .error s!"--family must be channel, mutex or semaphore, got '{v}'"
  | "--case" :: v :: rest =>
    match v with
    | "contention" | "parked" | "cancel" | "close" => parseArgs { o with caseName := v } rest
    | _ => .error s!"--case must be contention, parked, cancel or close, got '{v}'"
  | "--waiters" :: v :: rest =>
    match parsePositive "--waiters" v with
    | .ok n => if n > 256 then .error s!"--waiters must be between 1 and 256, got {v}"
      else parseArgs { o with waiters := n } rest
    | .error msg => .error msg
  | "--mode" :: v :: rest =>
    match v with
    | "async" | "cps" => parseArgs { o with mode := v } rest
    | _ => .error s!"--mode must be async or cps, got '{v}'"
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
  | "--help" :: _ => .ok { o with help := true }
  | arg :: _ => .error s!"unknown or incomplete argument '{arg}'"

private def verifyCase (cfg : Config) : Except String Unit := do
  if cfg.caseName == "close" && cfg.family != "channel" then
    .error "case close is only supported for family channel"
  .ok ()

private partial def chanSendLoop (ch : ChanCore) (v : Nat) : IO Unit := do
  match ← chanTrySend ch v with
  | .closed => throw (IO.userError "native-sync-direct channel: try_send returned closed")
  | .full => chanSendLoop ch v
  | .sentNoWake => pure ()
  | .sentWake _ => pure ()

private partial def chanRecvLoop (ch : ChanCore) : IO Nat := do
  match ← chanTryRecv (α := Nat) ch with
  | .valueNoWake v => pure v
  | .valueWake v _ => pure v
  | .empty => chanRecvLoop ch
  | .closed => throw (IO.userError "native-sync-direct channel: try_recv returned closed")

private partial def semAcquireLoop (s : SemCore) : IO Unit := do
  let got ← semTryAcquire s
  if got == 1 then
    pure ()
  else
    semAcquireLoop s

private partial def semAcquireLockedLoop (s : SemCore) : IO Unit := do
  semLock s
  let got ← semTryAcquireLocked s
  semUnlock s
  if got == 1 then pure () else semAcquireLockedLoop s

private def runStockWaiters (w : Nat) (body : Nat → IO (List Nat)) : IO (List Nat) := do
  let start ← (IO.Promise.new : IO (IO.Promise Unit))
  let mut finishes : Array (IO.Promise (Except IO.Error (List Nat))) := #[]
  let mut tasks : Array (_root_.Task (Except IO.Error Unit)) := #[]
  for idx in [0:w] do
    let p ← (IO.Promise.new : IO (IO.Promise (Except IO.Error (List Nat))))
    finishes := finishes.push p
    let t ← IO.asTask (do
      IO.wait (IO.Promise.result! start)
      let outcome ← try
          let ss ← body idx
          pure (Except.ok ss)
        catch e => pure (Except.error e)
      IO.Promise.resolve outcome p) _root_.Task.Priority.default
    tasks := tasks.push t
  IO.Promise.resolve () start
  let mut all : List Nat := []
  for p in finishes do
    match ← IO.wait (IO.Promise.result! p) with
    | .ok ss => all := all ++ ss
    | .error e => throw e
  for t in tasks do
    match ← IO.wait t with
    | .ok () => pure ()
    | .error e => throw e
  pure all

private def contentionChannelBody (ch : ChanCore) (seen : Std.Mutex (List Nat))
    (total q r idx : Nat) : IO (List Nat) := do
  let share := q + (if idx < r then 1 else 0)
  let base := idx * q + min idx r
  let mut samples : List Nat := []
  for i in [0:share] do
    let t0 ← IO.monoNanosNow
    chanSendLoop ch (base + i)
    let got ← chanRecvLoop ch
    let ok ← seen.atomically do
      let l ← get
      if got < total && !l.contains got then
        set (got :: l)
        pure true
      else
        pure false
    if !ok then
      throw (IO.userError s!"native-sync-direct channel: received {got} duplicate or out of range")
    let t1 ← IO.monoNanosNow
    samples := (t1 - t0) :: samples
  pure samples.reverse

private def contentionSemBody (s : SemCore) (share : Nat) : IO (List Nat) := do
  let mut samples : List Nat := []
  for _ in [0:share] do
    let t0 ← IO.monoNanosNow
    semAcquireLockedLoop s
    let ws ← semRelease s
    if !ws.isEmpty then
      throw (IO.userError "native-sync-direct semaphore: release returned waiters in contention")
    let t1 ← IO.monoNanosNow
    samples := (t1 - t0) :: samples
  pure samples.reverse

private def runContention (cfg : Config) : IO (List Nat) := do
  let n := cfg.iterations
  let w := cfg.waiters
  let q := n / w
  let r := n % w
  if cfg.family == "channel" then
    let ch ← chanNew 1
    let seen ← Std.Mutex.new ([] : List Nat)
    let samples ← runStockWaiters w fun idx => contentionChannelBody ch seen n q r idx
    let seenList ← seen.atomically do return (← get)
    if seenList.length != n then
      throw (IO.userError s!"native-sync-direct channel: seen {seenList.length} values, expected {n}")
    chanDestroy ch
    pure samples
  else
    let sem ← semNew 1
    let samples ← runStockWaiters w fun idx =>
      contentionSemBody sem (q + (if idx < r then 1 else 0))
    semDestroy sem
    pure samples

private def parkChannelNodes (ch : ChanCore) (w : Nat) : IO (Array WaitNode) := do
  let mut nodes : Array WaitNode := #[]
  for _ in [0:w] do
    let node ← nodeNew
    chanLock ch
    let r ← chanParkRecvLocked ch node
    chanUnlock ch
    if r != 0 then
      throw (IO.userError s!"native-sync-direct channel: park_recv returned {r}, expected 0")
    nodes := nodes.push node
  pure nodes

private def parkSemNodes (s : SemCore) (w : Nat) : IO (Array WaitNode) := do
  let mut nodes : Array WaitNode := #[]
  for _ in [0:w] do
    let node ← nodeNew
    semLock s
    let r ← semParkLocked s node
    semUnlock s
    if r != 0 then
      throw (IO.userError s!"native-sync-direct semaphore: park returned {r}, expected 0")
    nodes := nodes.push node
  pure nodes

private def cancelChanNodes (ch : ChanCore) (nodes : Array WaitNode) : IO Unit := do
  for node in nodes do
    let removed ← chanCancelNode ch node
    match removed with
    | none => pure ()
    | some _ => throw (IO.userError "native-sync-direct channel: bare node carried a waiter descriptor")
    nodeDestroy node

private def cancelSemNodes (s : SemCore) (nodes : Array WaitNode) : IO Unit := do
  for node in nodes do
    let removed ← semCancelNode s node
    match removed with
    | none => pure ()
    | some _ => throw (IO.userError "native-sync-direct semaphore: bare node carried a waiter descriptor")
    nodeDestroy node

private def runParked (cfg : Config) : IO (List Nat) := do
  let w := cfg.waiters
  let mut samples : List Nat := []
  for _ in [0:cfg.iterations] do
    if cfg.family == "channel" then
      let ch ← chanNew 1
      let nodes ← parkChannelNodes ch w
      let t0 ← IO.monoNanosNow
      match ← chanTrySend ch (1 : Nat) with
      | .closed => throw (IO.userError "native-sync-direct parked channel: try_send returned closed")
      | .full => throw (IO.userError "native-sync-direct parked channel: try_send returned full")
      | .sentNoWake => pure ()
      | .sentWake _ => pure ()
      match ← chanTryRecv (α := Nat) ch with
      | .valueNoWake v =>
        if v != 1 then throw (IO.userError s!"native-sync-direct parked channel: got {v}, expected 1")
      | .valueWake v _ =>
        if v != 1 then throw (IO.userError s!"native-sync-direct parked channel: got {v}, expected 1")
      | .empty => throw (IO.userError "native-sync-direct parked channel: send did not enqueue")
      | .closed => throw (IO.userError "native-sync-direct parked channel: channel closed")
      for node in nodes do
        let removed ← chanCancelNode ch node
        match removed with
        | none => pure ()
        | some _ => throw (IO.userError "native-sync-direct parked channel: node carried a descriptor")
        nodeDestroy node
      let t1 ← IO.monoNanosNow
      samples := (t1 - t0) :: samples
      chanDestroy ch
    else if cfg.family == "mutex" then
      let sem ← semNew 1
      let held ← semTryAcquire sem
      if held != 1 then
        throw (IO.userError "native-sync-direct parked mutex: initial acquire failed")
      let nodes ← parkSemNodes sem w
      let t0 ← IO.monoNanosNow
      let ws ← semRelease sem
      if !ws.isEmpty then
        throw (IO.userError "native-sync-direct parked mutex: release returned waiters")
      let got ← semTryAcquire sem
      if got != 1 then
        throw (IO.userError "native-sync-direct parked mutex: released permit unavailable")
      let ws2 ← semRelease sem
      if !ws2.isEmpty then
        throw (IO.userError "native-sync-direct parked mutex: second release returned waiters")
      cancelSemNodes sem nodes
      let t1 ← IO.monoNanosNow
      samples := (t1 - t0) :: samples
      semDestroy sem
    else
      let sem ← semNew 0
      let nodes ← parkSemNodes sem w
      let t0 ← IO.monoNanosNow
      let ws ← semRelease sem
      if !ws.isEmpty then
        throw (IO.userError "native-sync-direct parked semaphore: release returned waiters")
      let got ← semTryAcquire sem
      if got != 1 then
        throw (IO.userError "native-sync-direct parked semaphore: released permit unavailable")
      cancelSemNodes sem nodes
      let t1 ← IO.monoNanosNow
      samples := (t1 - t0) :: samples
      semDestroy sem
  pure samples.reverse

private def runCancel (cfg : Config) : IO (List Nat) := do
  let w := cfg.waiters
  let mut samples : List Nat := []
  for _ in [0:cfg.iterations] do
    if cfg.family == "channel" then
      let ch ← chanNew 1
      let nodes ← parkChannelNodes ch w
      let t0 ← IO.monoNanosNow
      cancelChanNodes ch nodes
      match ← chanTryRecv (α := Nat) ch with
      | .empty => pure ()
      | _ => throw (IO.userError "native-sync-direct cancel channel: value observed after cancellation")
      let t1 ← IO.monoNanosNow
      samples := (t1 - t0) :: samples
      chanDestroy ch
    else if cfg.family == "mutex" then
      let sem ← semNew 1
      let held ← semTryAcquire sem
      if held != 1 then
        throw (IO.userError "native-sync-direct cancel mutex: initial acquire failed")
      let nodes ← parkSemNodes sem w
      let t0 ← IO.monoNanosNow
      cancelSemNodes sem nodes
      let ws ← semRelease sem
      if !ws.isEmpty then
        throw (IO.userError "native-sync-direct cancel mutex: release returned waiters")
      let got ← semTryAcquire sem
      if got != 1 then
        throw (IO.userError "native-sync-direct cancel mutex: permit consumed by cancelled waiter")
      let t1 ← IO.monoNanosNow
      samples := (t1 - t0) :: samples
      semDestroy sem
    else
      let sem ← semNew 0
      let nodes ← parkSemNodes sem w
      let t0 ← IO.monoNanosNow
      cancelSemNodes sem nodes
      let got ← semTryAcquire sem
      if got != 0 then
        throw (IO.userError "native-sync-direct cancel semaphore: permit granted after cancellation")
      let t1 ← IO.monoNanosNow
      samples := (t1 - t0) :: samples
      semDestroy sem
  pure samples.reverse

private def runClose (cfg : Config) : IO (List Nat) := do
  let w := cfg.waiters
  let mut samples : List Nat := []
  for _ in [0:cfg.iterations] do
    let ch ← chanNew 1
    let nodes ← parkChannelNodes ch w
    let t0 ← IO.monoNanosNow
    let waiters ← chanClose ch
    match waiters with
    | [] => pure ()
    | _ => throw (IO.userError "native-sync-direct close: bare nodes produced waiter descriptors")
    for node in nodes do
      let removed ← chanCancelNode ch node
      match removed with
      | none => pure ()
      | some _ => throw (IO.userError "native-sync-direct close: node carried a descriptor")
      nodeDestroy node
    match ← chanTryRecv (α := Nat) ch with
    | .closed => pure ()
    | _ => throw (IO.userError "native-sync-direct close: channel did not observe closed")
    let t1 ← IO.monoNanosNow
    samples := (t1 - t0) :: samples
    chanDestroy ch
  pure samples.reverse

private def runOne (processStart : Nat) (cfg : Config) : IO UInt32 := do
  let startTicks ← readSelfTicks
  let cpuinfo ← readRequired "/proc/cpuinfo"
  let cores ← readCores cpuinfo
  let cpuPlatform ← readCpuPlatform cpuinfo
  let kernel ← readKernel
  let pinning ← readPinning
  let commit ← detectCommit cfg.commit
  let loadBefore ← readLoadAvg
  let t0 ← IO.monoNanosNow
  let samples ← match cfg.caseName with
    | "contention" => runContention cfg
    | "parked" => runParked cfg
    | "cancel" => runCancel cfg
    | "close" => runClose cfg
    | _ => setupError s!"unsupported case '{cfg.caseName}'"
  let t1 ← IO.monoNanosNow
  let loadAfter ← readLoadAvg
  let endTicks ← readSelfTicks
  let endNs ← IO.monoNanosNow
  if endTicks.1 < startTicks.1 || endTicks.2 < startTicks.2 then
    setupError "process CPU tick counters went backwards while measuring"
  let userMs := (endTicks.1 - startTicks.1) * 10
  let sysMs := (endTicks.2 - startTicks.2) * 10
  let processWallMs := (endNs - processStart) / 1_000_000
  let wallNs := t1 - t0
  let n := cfg.iterations
  let nsPerOp := wallNs / n
  if samples.length != n then
    throw (IO.userError s!"native-sync-direct: collected {samples.length} samples, expected {n}")
  let optional := optionalFields cfg.family cfg.caseName cfg.waiters n samples
  let optionalText := "|" ++ String.intercalate "|" (optional.map fun (k, v) => s!"{k}={v}")
  IO.println
    (s!"bench|protocol=1|repeat={cfg.repeatCount}|scenario=native-sync|mode={sanitize cfg.mode}" ++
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
    IO.eprintln s!"native-sync-direct: {msg}"
    return 2
  | .ok cfg =>
    if cfg.help then
      IO.print usage
      return 0
    match verifyCase cfg with
    | .error msg =>
      IO.eprintln s!"native-sync-direct: {msg}"
      return 2
    | .ok () =>
      try
        runOne processStart cfg
      catch err =>
        let msg := toString err
        if msg.startsWith setupPrefix then
          IO.eprintln s!"native-sync-direct: {msg}"
          return 2
        else
          IO.eprintln s!"native-sync-direct: scenario native-sync/{cfg.mode} failed: {msg}"
          return 1

end NativeSyncDirect

public def main (args : List String) : IO UInt32 := NativeSyncDirect.run args

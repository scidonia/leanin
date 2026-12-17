module

import Std

/-!
# Paired pinned-lane take latency harness (test-only)

Compiled into a temporary scratch directory by `tests/pinned-lane/measure.sh`; never imported by `LeanIn`.
The production cell's `np_pinned_cell_*` externs are declared here directly so the driver does not import the
production library. The reference arm links the test-only `np_pinned_basecell_*` cell
(`base_cell_ref.c`), a mechanism replica of base revision a9b7fa7's take semantics (one foreign node popped
under the submission lock per call, owner FIFO first), not the whole base revision and not an executor.

Each paired round creates a fresh cell, lets `producers` concurrent producer tasks push `burst` distinct tagged
payloads each, then drains the cell while timing each successful `take` in nanoseconds. Every arm validates
exact per-producer tag order (all tags present once), full drain (`take` returns none, depth 0, taken equals
pushed count, ready 0), and counted-payload finalizers after destroy. Any validation failure or incomplete arm
is a setup error: exit 2, no measurement row printed. Timing is printed, never asserted as pass/fail.
-/

opaque TestCell : Type
opaque TestPayload : Type

@[extern "np_pinned_cell_new"] opaque candNew : IO TestCell
@[extern "np_pinned_cell_try_push_foreign"] opaque candTryPushForeign (cell : @& TestCell)
  (item : TestPayload) : BaseIO UInt64
@[extern "np_pinned_cell_take"] opaque candTake (cell : @& TestCell) : BaseIO (Option TestPayload)
@[extern "np_pinned_cell_depth"] opaque candDepth (cell : @& TestCell) : BaseIO UInt64
@[extern "np_pinned_cell_taken"] opaque candTaken (cell : @& TestCell) : BaseIO UInt64
@[extern "np_pinned_cell_ready"] opaque candReady (cell : @& TestCell) : BaseIO UInt64
@[extern "np_pinned_cell_destroy"] opaque candDestroy (cell : @& TestCell) : BaseIO Unit

@[extern "np_pinned_basecell_new"] opaque refNew : IO TestCell
@[extern "np_pinned_basecell_try_push_foreign"] opaque refTryPushForeign (cell : @& TestCell)
  (item : TestPayload) : BaseIO UInt64
@[extern "np_pinned_basecell_take"] opaque refTake (cell : @& TestCell) : BaseIO (Option TestPayload)
@[extern "np_pinned_basecell_depth"] opaque refDepth (cell : @& TestCell) : BaseIO UInt64
@[extern "np_pinned_basecell_taken"] opaque refTaken (cell : @& TestCell) : BaseIO UInt64
@[extern "np_pinned_basecell_ready"] opaque refReady (cell : @& TestCell) : BaseIO UInt64
@[extern "np_pinned_basecell_destroy"] opaque refDestroy (cell : @& TestCell) : BaseIO Unit

@[extern "np_p125_payload_new"] opaque payloadNew (tag : UInt64) : IO TestPayload
@[extern "np_p125_payload_consume_tag"] opaque payloadConsumeTag (p : TestPayload) : BaseIO UInt64
@[extern "np_p125_payload_finalizers"] opaque payloadFinalizers : BaseIO UInt64
@[extern "np_p125_payload_reset"] opaque payloadReset : BaseIO Unit

private inductive Arm where
  | candidate
  | reference

private def armName : Arm → String
  | .candidate => "candidate"
  | .reference => "reference"

private def opsNew : Arm → IO TestCell
  | .candidate => candNew
  | .reference => refNew

private def opsPush (arm : Arm) (cell : @& TestCell) (item : TestPayload) : BaseIO UInt64 :=
  match arm with
  | .candidate => candTryPushForeign cell item
  | .reference => refTryPushForeign cell item

private def opsTake (arm : Arm) (cell : @& TestCell) : BaseIO (Option TestPayload) :=
  match arm with
  | .candidate => candTake cell
  | .reference => refTake cell

private def opsDepth (arm : Arm) (cell : @& TestCell) : BaseIO UInt64 :=
  match arm with
  | .candidate => candDepth cell
  | .reference => refDepth cell

private def opsTaken (arm : Arm) (cell : @& TestCell) : BaseIO UInt64 :=
  match arm with
  | .candidate => candTaken cell
  | .reference => refTaken cell

private def opsReady (arm : Arm) (cell : @& TestCell) : BaseIO UInt64 :=
  match arm with
  | .candidate => candReady cell
  | .reference => refReady cell

private def opsDestroy (arm : Arm) (cell : @& TestCell) : BaseIO Unit :=
  match arm with
  | .candidate => candDestroy cell
  | .reference => refDestroy cell

private structure Options where
  bursts : List Nat := [1, 8, 64]
  producers : List Nat := [1, 4]
  rounds : Nat := 64
  selfDefect : Option String := none
  commit : String := "unknown"
  date : String := "unknown"
  command : String := "unknown"
  host : String := "unknown"

private def parseNatList (flag value : String) : IO (List Nat) := do
  let parts := value.splitOn ","
  let mut out : List Nat := []
  for part in parts do
    let tok := part.trimAscii.toString
    match String.toNat? tok with
    | some n =>
        if n == 0 then
          throw (IO.userError s!"{flag}: values must be positive")
        out := out ++ [n]
    | none => throw (IO.userError s!"{flag}: not a natural number: {tok}")
  if out.isEmpty then
    throw (IO.userError s!"{flag}: empty list")
  return out

private partial def parseArgs (args : List String) (opts : Options) : IO Options :=
  match args with
  | [] => pure opts
  | "--bursts" :: v :: rest => do
      parseArgs rest { opts with bursts := ← parseNatList "--bursts" v }
  | "--producers" :: v :: rest => do
      parseArgs rest { opts with producers := ← parseNatList "--producers" v }
  | "--rounds" :: v :: rest => do
      match String.toNat? v.trimAscii.toString with
      | some n =>
          if n == 0 then throw (IO.userError "--rounds: value must be positive")
          parseArgs rest { opts with rounds := n }
      | none => throw (IO.userError s!"--rounds: not a natural number: {v}")
  | "--self-defect" :: v :: rest =>
      parseArgs rest { opts with selfDefect := some v }
  | "--commit" :: v :: rest => parseArgs rest { opts with commit := v }
  | "--date" :: v :: rest => parseArgs rest { opts with date := v }
  | "--command" :: v :: rest => parseArgs rest { opts with command := v }
  | "--host" :: v :: rest => parseArgs rest { opts with host := v }
  | a :: _ => throw (IO.userError s!"unknown argument: {a}")

private def readLoad : IO String := do
  try
    let s ← IO.FS.readFile "/proc/loadavg"
    let t := s.trimAscii.toString
    return (t.replace " " ",").replace "\n" ""
  catch _ =>
    return "unavailable"

private def producerTask (arm : Arm) (cell : TestCell) (producer burst : Nat)
    (selfDefect : Option String) : IO Bool := do
  let mut allAccepted := true
  for i in [0:burst] do
    let baseTag : Nat := producer * 1000 + i
    let mut tag : UInt64 := baseTag.toUInt64
    let mut skip := false
    match selfDefect with
    | some "drop-item" =>
        if producer == 0 && i + 1 == burst then skip := true
    | some "bad-id" =>
        if producer == 0 && i + 1 == burst then tag := tag + 5000
    | _ => pure ()
    if !skip then
      let payload ← payloadNew tag
      let accepted ← opsPush arm cell payload
      if accepted != 1 then allAccepted := false
  return allAccepted

private def validateTag (burst producers : Nat) (next : Array Nat) (tag : UInt64) :
    Option (Array Nat) :=
  let t := tag.toNat
  let p := t / 1000
  let i := t % 1000
  if p < producers && i < burst then
    let cur := next[p]!
    if i == cur then some (next.set! p (cur + 1)) else none
  else
    none

private def drainAndValidate (arm : Arm) (cell : TestCell) (burst producers : Nat) :
    IO (Array Nat) := do
  let total := burst * producers
  let nextRef ← IO.mkRef (Array.replicate producers 0)
  let deadline := (← IO.monoNanosNow) + 2_000_000_000
  let mut received := 0
  let mut lat : Array Nat := #[]
  while received < total do
    let t0 ← IO.monoNanosNow
    match ← opsTake arm cell with
    | none =>
        let now ← IO.monoNanosNow
        if now > deadline then
          throw (IO.userError
            s!"{armName arm}: incomplete arm, expected {total} items, received {received}")
        IO.sleep 1
    | some payload =>
        let t1 ← IO.monoNanosNow
        let tag ← payloadConsumeTag payload
        lat := lat.push (t1 - t0)
        received := received + 1
        match validateTag burst producers (← nextRef.get) tag with
        | some next => nextRef.set next
        | none =>
            throw (IO.userError
              s!"{armName arm}: unexpected, duplicate or out-of-order item tag {tag.toNat} (received {received}/{total})")
  match ← opsTake arm cell with
  | some payload =>
      let tag ← payloadConsumeTag payload
      throw (IO.userError
        s!"{armName arm}: extra item tag {tag.toNat} after expected {total} items")
  | none => pure ()
  let depth ← opsDepth arm cell
  let taken ← opsTaken arm cell
  let ready ← opsReady arm cell
  if depth != 0 || taken != total.toUInt64 || ready != 0 then
    throw (IO.userError
      s!"{armName arm}: post-drain state mismatch depth={depth.toNat} taken={taken.toNat} ready={ready.toNat} expectedDepth=0 expectedTaken={total} expectedReady=0")
  let next ← nextRef.get
  for p in [0:producers] do
    if next[p]! != burst then
      throw (IO.userError
        s!"{armName arm}: producer {p} delivered {next[p]!} of {burst} items in order")
  return lat

private def runArmRound (arm : Arm) (burst producers : Nat) (selfDefect : Option String) :
    IO (Array Nat) := do
  let _ ← payloadReset
  let cell ← opsNew arm
  let tasks ← (List.range producers).mapM fun p =>
    IO.asTask (producerTask arm cell p burst selfDefect) _root_.Task.Priority.dedicated
  let mut allAccepted := true
  for t in tasks do
    match ← IO.wait t with
    | .ok ok => if !ok then allAccepted := false
    | .error err => throw err
  if !allAccepted then
    throw (IO.userError s!"{armName arm}: a producer push was refused")
  let lat ← drainAndValidate arm cell burst producers
  let _ ← opsDestroy arm cell
  let fin ← payloadFinalizers
  let total := burst * producers
  if fin != total.toUInt64 then
    throw (IO.userError
      s!"{armName arm}: finalizer count {fin.toNat} expected {total}")
  return lat

private def appendLat (dst src : Array Nat) : Array Nat := Id.run do
  let mut out := dst
  for x in src do
    out := out.push x
  return out

private structure ArmStats where
  arm : Arm
  burst : Nat
  producers : Nat
  latencies : Array Nat

private def nearRank (sorted : Array Nat) (num den : Nat) : Nat :=
  let n := sorted.size
  if n == 0 then 0
  else
    let rank := (num * n + den - 1) / den
    let idx := if rank == 0 then 0 else min (rank - 1) (n - 1)
    sorted[idx]!

private def armRecord (opts : Options) (s : ArmStats) (loadBefore loadAfter : String) : String :=
  let sorted := s.latencies.qsort (fun a b => a < b)
  let n := sorted.size
  let p50 := nearRank sorted 50 100
  let p99 := nearRank sorted 99 100
  let p999 := nearRank sorted 999 1000
  let label := match s.arm with
    | .candidate => "production-PinnedCell-np_pinned_cell"
    | .reference => "mechanism-replica-of-base-a9b7fa7-take-semantics-not-whole-base-revision"
  s!"pinnedlane|arm={armName s.arm}|label={label}|burst={s.burst}|producers={s.producers}|unit=ns/op|percentile=nearest-rank|samples={n}|p50Ns={p50}|p99Ns={p99}|p999Ns={p999}|commit={opts.commit}|date={opts.date}|command={opts.command}|host={opts.host}|loadBefore={loadBefore}|loadAfter={loadAfter}"

private def runAll (opts : Options) : IO (Array ArmStats) := do
  let mut results : Array ArmStats := #[]
  for burst in opts.bursts do
    for producers in opts.producers do
      -- Unmeasured warm-up for both arms (alternating which arm warms first by burst parity).
      if burst % 2 == 0 then
        let _ ← runArmRound .reference burst producers opts.selfDefect
        let _ ← runArmRound .candidate burst producers opts.selfDefect
      else
        let _ ← runArmRound .candidate burst producers opts.selfDefect
        let _ ← runArmRound .reference burst producers opts.selfDefect
      let mut candLat : Array Nat := #[]
      let mut refLat : Array Nat := #[]
      for r in [0:opts.rounds] do
        if r % 2 == 0 then
          candLat := appendLat candLat (← runArmRound .candidate burst producers opts.selfDefect)
          refLat := appendLat refLat (← runArmRound .reference burst producers opts.selfDefect)
        else
          refLat := appendLat refLat (← runArmRound .reference burst producers opts.selfDefect)
          candLat := appendLat candLat (← runArmRound .candidate burst producers opts.selfDefect)
      results := results.push ({ arm := .candidate, burst := burst, producers := producers, latencies := candLat } : ArmStats)
      results := results.push ({ arm := .reference, burst := burst, producers := producers, latencies := refLat } : ArmStats)
  return results

public def main (args : List String) : IO UInt32 := do
  try
    let opts ← parseArgs args {}
    let loadBefore ← readLoad
    let results ← runAll opts
    let loadAfter ← readLoad
    for s in results do
      IO.println (armRecord opts s loadBefore loadAfter)
    (← IO.getStdout).flush
    return 0
  catch e =>
    IO.eprintln s!"pinnedlane: setup error: {e.toString}"
    return 2

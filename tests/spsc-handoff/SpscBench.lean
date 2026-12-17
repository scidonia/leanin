module

import LeanIn
import LeanIn.Runtime.LaneHandoff.Spsc

/-!
# Paired Spsc, Channel, and ParkedLane mailbox benchmark

One invocation runs every selected shape/variant/capacity in interleaved repeats and prints one
`spsc-bench|...` record per row after all repeats. Records carry the commit, UTC date, command, host,
load average, iteration/repeat counts, per-operation nanosecond min/median/max, and the row's limits.
No speed ratio is asserted; the records are printed and compared. Each row measures its named same-process
one-thread Lean FFI pair, not end-to-end executor dispatch, and makes no sub-microsecond end-to-end dispatch or
executor/PinnedConn integration claim.

Stream rows compare the Spsc hot path (`spsc-hot`, no arm or wake), the full Spsc handoff
(`spsc-full`, arm plus claimed-kick offer plus doorbell drain/delivery plus take), and
`Task.Sync.Channel` (`trySend`/`tryRecv` with a no-op push). Mailbox rows compare
`ParkedLane.Home` (`offer` plus `Ticket.await` on an attached lane driven through
`Runtime.runFresh`) beside the matching-capacity `channel` and `spsc-full` rows.

Every measured message is checked for the expected incrementing value; each row also runs a
capacity/FIFO control in setup before timing. `nsPerOp` is reported as min/median/max nanoseconds per
producer-to-consumer message pair (one offer/send plus one take/recv), so values and limits must be
read together.
-/

open LeanIn
open LeanIn.Runtime.LaneHandoff

namespace SpscBench

private structure Config where
  streamIterations : Nat := 10000
  mailboxIterations : Nat := 1000
  repeats : Nat := 5
  capacities : List Nat := [1, 64]
  commit : String := "unknown"
  date : String := "unknown"
  command : String := "SpscBench"
  host : String := "unknown"
  loadavg : String := "unknown"
deriving Inhabited

private def usage : String :=
  "usage: SpscBench [--iterations N] [--stream-iterations N] [--mailbox-iterations N] " ++
  "[--repeats N] [--capacities 1,64] [--commit SHA] [--date UTC] [--command CMD] " ++
  "[--host HOST] [--load LOAD]"

private def parsePositive (flag value : String) : Except String Nat :=
  match String.toNat? value with
  | some n => if n == 0 then .error s!"{flag} must be positive" else .ok n
  | none => .error s!"{flag} expects a positive integer, got {value}"

private def parseCapacities (value : String) : Except String (List Nat) := do
  let parts := value.splitOn ","
  if parts.isEmpty then throw "capacities must not be empty"
  let mut acc : List Nat := []
  for part in parts do
    match String.toNat? part with
    | some n =>
        if n == 0 then
          throw s!"capacity must be positive, got {part}"
        else
          acc := acc ++ [n]
    | none => throw s!"capacity expects a positive integer, got {part}"
  if acc.isEmpty then throw "capacities must not be empty"
  pure acc

private partial def parseArgs (args : List String) (cfg : Config) : Except String Config :=
  match args with
  | [] => pure cfg
  | "--iterations" :: v :: rest => do
      let n ← parsePositive "--iterations" v
      parseArgs rest { cfg with streamIterations := n, mailboxIterations := n }
  | "--stream-iterations" :: v :: rest => do
      let n ← parsePositive "--stream-iterations" v
      parseArgs rest { cfg with streamIterations := n }
  | "--mailbox-iterations" :: v :: rest => do
      let n ← parsePositive "--mailbox-iterations" v
      parseArgs rest { cfg with mailboxIterations := n }
  | "--repeats" :: v :: rest => do
      let n ← parsePositive "--repeats" v
      parseArgs rest { cfg with repeats := n }
  | "--capacities" :: v :: rest => do
      let caps ← parseCapacities v
      parseArgs rest { cfg with capacities := caps }
  | "--commit" :: v :: rest => parseArgs rest { cfg with commit := v }
  | "--date" :: v :: rest => parseArgs rest { cfg with date := v }
  | "--command" :: v :: rest => parseArgs rest { cfg with command := v }
  | "--host" :: v :: rest => parseArgs rest { cfg with host := v }
  | "--load" :: v :: rest => parseArgs rest { cfg with loadavg := v }
  | "--help" :: _ => .error usage
  | flag :: _ => .error s!"unknown or incomplete flag: {flag}; {usage}"

private def sanitize (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if c == '|' then '/' else if c == '\n' || c == '\r' then ' ' else c)

private def fail {α : Type} (msg : String) : IO α :=
  throw (IO.userError s!"spsc-bench: {msg}")

private def noPush : Task.Item → BaseIO Unit :=
  fun _ => pure ()

private def attachRing (cap : Nat) : IO (SpscRing × SpscProducer × SpscConsumer) := do
  let ring ← SpscRing.new (UInt64.ofNat cap)
  let prod ← match ← SpscRing.attachProducer ring 101 with
    | .attached p => pure p
    | .alreadyAttached => fail "producer already attached"
    | .closed => fail "ring closed before producer attach"
  let cons ← match ← SpscRing.attachConsumer ring 102 with
    | .attached c => pure c
    | .alreadyAttached => fail "consumer already attached"
    | .closed => fail "ring closed before consumer attach"
  pure (ring, prod, cons)

private def offerExpectAccepted (prod : SpscProducer) (value : Nat) : IO Unit := do
  match ← SpscProducer.tryOffer prod 101 value with
  | .accepted => pure ()
  | .full => fail s!"tryOffer({value}) returned full"
  | .closed => fail s!"tryOffer({value}) returned closed"
  | .wrongOwner => fail s!"tryOffer({value}) returned wrongOwner"
  | .wakeFailed => fail s!"tryOffer({value}) returned wakeFailed"

private def takeExpectValue (cons : SpscConsumer) (expected : Nat) : IO Unit := do
  match ← SpscConsumer.tryTake (α := Nat) cons 102 with
  | .item value =>
      if value == expected then pure ()
      else fail s!"tryTake returned {value}, expected {expected}"
  | .empty => fail s!"tryTake returned empty, expected {expected}"
  | .closed => fail s!"tryTake returned closed, expected {expected}"
  | .wrongOwner => fail "tryTake returned wrongOwner"

private def checkRingFifo (cap : Nat) (prod : SpscProducer) (cons : SpscConsumer) : IO Unit := do
  for i in [0:cap] do
    offerExpectAccepted prod i
  match ← SpscProducer.tryOffer prod 101 cap with
  | .full => pure ()
  | .accepted => fail s!"ring accepted past capacity {cap}"
  | .closed => fail "ring closed during FIFO control"
  | .wrongOwner => fail "ring FIFO control returned wrongOwner"
  | .wakeFailed => fail "ring FIFO control returned wakeFailed"
  for i in [0:cap] do
    takeExpectValue cons i
  match ← SpscConsumer.tryTake (α := Nat) cons 102 with
  | .empty => pure ()
  | .item value => fail s!"ring not empty after drain, got {value}"
  | .closed => fail "ring closed during FIFO drain"
  | .wrongOwner => fail "ring FIFO drain returned wrongOwner"

private def measureSpscHot (cap iterations : Nat) : IO Nat := do
  let (_, prod, cons) ← attachRing cap
  checkRingFifo cap prod cons
  let t0 ← IO.monoNanosNow
  for i in [0:iterations] do
    offerExpectAccepted prod i
    takeExpectValue cons i
  let t1 ← IO.monoNanosNow
  pure (t1 - t0)

private def measureSpscFull (cap iterations : Nat) : IO Nat := do
  let (_, prod, cons) ← attachRing cap
  checkRingFifo cap prod cons
  let target : LeanIn.Runtime.LaneHandoff.WakeTarget :=
    LeanIn.Runtime.LaneHandoff.WakeTarget.owner
      (fun _ => pure .accepted)
      (fun _ => pure ())
  let wakeItem : Task.Item := default
  let t0 ← IO.monoNanosNow
  for i in [0:iterations] do
    match ← SpscConsumer.arm cons 102 with
    | .armed => pure ()
    | .drain => fail "arm returned drain on an empty unarmed ring"
    | .closed => fail "arm returned closed on an open ring"
    | .wrongOwner => fail "arm returned wrongOwner"
    | .wakeFailed => fail "arm returned wakeFailed"
    offerExpectAccepted prod i
    if i % 2 == 0 then
      match ← SpscConsumer.tryDrainWake cons 102 with
      | .woke => pure ()
      | .noWake => fail "tryDrainWake returned noWake after a claimed kick"
      | .wrongOwner => fail "tryDrainWake returned wrongOwner"
      | .wakeFailed => fail "tryDrainWake returned wakeFailed"
    else
      match ← SpscConsumer.deliverWake cons 102 target wakeItem with
      | .ownerAccepted => pure ()
      | .noWake => fail "deliverWake returned noWake after a claimed kick"
      | .ownerRefused => fail "deliverWake returned ownerRefused"
      | .noOwnerRoute => fail "deliverWake returned noOwnerRoute"
      | .wrongOwner => fail "deliverWake returned wrongOwner"
      | .wakeFailed => fail "deliverWake returned wakeFailed"
    takeExpectValue cons i
  let t1 ← IO.monoNanosNow
  pure (t1 - t0)

private def checkChannelFifo (cap : Nat) (ch : Task.Sync.Channel Nat) : IO Unit := do
  for i in [0:cap] do
    match ← Task.Sync.Channel.trySend ch i noPush with
    | .sent => pure ()
    | .full => fail s!"channel trySend({i}) returned full before capacity {cap}"
    | .closed => fail "channel trySend returned closed in FIFO control"
  match ← Task.Sync.Channel.trySend ch cap noPush with
  | .full => pure ()
  | .sent => fail s!"channel accepted past capacity {cap}"
  | .closed => fail "channel closed during FIFO control"
  for i in [0:cap] do
    match ← Task.Sync.Channel.tryRecv ch noPush with
    | .value value =>
        if value == i then pure ()
        else fail s!"channel tryRecv returned {value}, expected {i}"
    | .empty => fail s!"channel tryRecv returned empty, expected {i}"
    | .closed => fail "channel closed during FIFO drain"
  match ← Task.Sync.Channel.tryRecv ch noPush with
  | .empty => pure ()
  | .value value => fail s!"channel not empty after drain, got {value}"
  | .closed => fail "channel closed after FIFO drain"

private def measureChannel (cap iterations : Nat) : IO Nat := do
  let ch ← Task.Sync.Channel.new Nat cap
  checkChannelFifo cap ch
  let t0 ← IO.monoNanosNow
  for i in [0:iterations] do
    match ← Task.Sync.Channel.trySend ch i noPush with
    | .sent => pure ()
    | .full => fail "channel trySend returned full on an empty channel"
    | .closed => fail "channel trySend returned closed on an open channel"
    match ← Task.Sync.Channel.tryRecv ch noPush with
    | .value value =>
        if value == i then pure ()
        else fail s!"channel tryRecv returned {value}, expected {i}"
    | .empty => fail "channel tryRecv returned empty after trySend"
    | .closed => fail "channel tryRecv returned closed on an open channel"
  let t1 ← IO.monoNanosNow
  pure (t1 - t0)

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def mailboxProgram (capacity iterations : Nat) : Task.EAsync IO.Error Nat := do
  let h ← eIO (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) capacity)
  let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
    fun _ a => pure (Runtime.ParkedLane.Step.continue (a + 1))
  let lane ← Runtime.ParkedLane.attach h step
  let t0 ← eIO IO.monoNanosNow
  for i in [0:iterations] do
    let input := i + 1
    let r ← eAsync (Runtime.ParkedLane.Home.offer h input)
    match r with
    | .offered ticket =>
        let value ← Runtime.ParkedLane.Ticket.await ticket
        if value == input + 1 then pure ()
        else throw (.userError s!"mailbox: ticket value {value}, expected {input + 1}")
    | .closed => throw (.userError "mailbox: offer returned closed")
    | .full => throw (.userError "mailbox: offer returned full")
  let t1 ← eIO IO.monoNanosNow
  let _ ← eIO (Runtime.ParkedLane.Home.close h)
  let ex ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane)
  match ex with
  | .closed => pure ()
  | _ => throw (.userError "mailbox: attached lane did not exit closed")
  return t1 - t0

private def measureHome (cap iterations : Nat) : IO Nat := do
  let e ← Sched.Executor.new Task.Item 256 1
  match ← Runtime.runFresh e (mailboxProgram cap iterations) with
  | .ok ns => pure ns
  | .error err => fail s!"mailbox: {err}"

private def perOpFloor (elapsed iterations : Nat) : Nat :=
  if iterations == 0 then 0 else elapsed / iterations

private def streamHotLimits : String :=
  "same-process one-thread Lean FFI driving; nsPerOp is one tryOffer+tryTake message pair; ring empty before each offer; no arm wake or doorbell; capacity changes ring size only; not executor dispatch; includes Lean FFI wrapper overhead"

private def streamFullLimits : String :=
  "same-process one-thread Lean FFI driving; nsPerOp is one offer+take message pair; includes arm claimed-kick tryOffer doorbell drain or ownerPush delivery and tryTake; even iterations call tryDrainWake directly odd iterations call deliverWake to an accepting owner-push WakeTarget; includes eventfd syscalls and Lean FFI overhead; not executor dispatch"

private def channelLimits : String :=
  "same-process one-thread Lean FFI driving; nsPerOp is one trySend+tryRecv message pair with a no-op push; channel state atomics/lock inside; not executor dispatch; includes Lean FFI wrapper overhead"

private def homeLimits : String :=
  "same-process one-thread Lean FFI driving through Runtime.runFresh with one executor and one attached ParkedLane lane; nsPerOp is one Home.offer+Ticket.await completed by the lane step; includes executor/lane scheduling and ticket allocation; producer-only tryOffer has no settlement without the attached lane and is not a separate row; capacity is Home channel capacity"

private def medianOf (sorted : Array Nat) : Nat :=
  let n := sorted.size
  if n == 0 then 0
  else if n % 2 == 1 then sorted.getD (n / 2) 0
  else
    let a := sorted.getD (n / 2 - 1) 0
    let b := sorted.getD (n / 2) 0
    (a + b) / 2

private def emitRecord (cfg : Config) (shape variant path : String) (capacity iterations : Nat)
    (limits : String) (samples : Array Nat) : IO Unit := do
  let sorted := samples.qsort (fun a b => a < b)
  let n := sorted.size
  let minNs := sorted.getD 0 0
  let maxNs := sorted.getD (if n == 0 then 0 else n - 1) 0
  let medianNs := medianOf sorted
  let line := "spsc-bench" ++
    s!"|shape={sanitize shape}" ++
    s!"|variant={sanitize variant}" ++
    s!"|path={sanitize path}" ++
    s!"|capacity={capacity}" ++
    s!"|iterations={iterations}" ++
    s!"|repeats={cfg.repeats}" ++
    s!"|minNsPerOp={minNs}" ++
    s!"|medianNsPerOp={medianNs}" ++
    s!"|maxNsPerOp={maxNs}" ++
    s!"|commit={sanitize cfg.commit}" ++
    s!"|date={sanitize cfg.date}" ++
    s!"|command={sanitize cfg.command}" ++
    s!"|host={sanitize cfg.host}" ++
    s!"|loadavg={sanitize cfg.loadavg}" ++
    s!"|limits={sanitize limits}"
  IO.println line
  (← IO.getStdout).flush

private def runBench (cfg : Config) : IO UInt32 := do
  for cap in cfg.capacities do
    let mut streamHot : Array Nat := #[]
    let mut streamFull : Array Nat := #[]
    let mut streamChannel : Array Nat := #[]
    let mut mailboxHome : Array Nat := #[]
    let mut mailboxFull : Array Nat := #[]
    let mut mailboxChannel : Array Nat := #[]
    for r in [0:cfg.repeats] do
      let order : List Nat :=
        if r % 2 == 0 then [0, 1, 2, 3, 4, 5] else [5, 4, 3, 2, 1, 0]
      for tag in order do
        match tag with
        | 0 =>
            let elapsed ← measureSpscHot cap cfg.streamIterations
            streamHot := streamHot.push (perOpFloor elapsed cfg.streamIterations)
        | 1 =>
            let elapsed ← measureSpscFull cap cfg.streamIterations
            streamFull := streamFull.push (perOpFloor elapsed cfg.streamIterations)
        | 2 =>
            let elapsed ← measureChannel cap cfg.streamIterations
            streamChannel := streamChannel.push (perOpFloor elapsed cfg.streamIterations)
        | 3 =>
            let elapsed ← measureHome cap cfg.mailboxIterations
            mailboxHome := mailboxHome.push (perOpFloor elapsed cfg.mailboxIterations)
        | 4 =>
            let elapsed ← measureSpscFull cap cfg.mailboxIterations
            mailboxFull := mailboxFull.push (perOpFloor elapsed cfg.mailboxIterations)
        | 5 =>
            let elapsed ← measureChannel cap cfg.mailboxIterations
            mailboxChannel := mailboxChannel.push (perOpFloor elapsed cfg.mailboxIterations)
        | _ => fail s!"internal variant tag {tag}"
    emitRecord cfg "stream" "spsc-hot" "hot-path" cap cfg.streamIterations
      streamHotLimits streamHot
    emitRecord cfg "stream" "spsc-full" "full-handoff" cap cfg.streamIterations
      streamFullLimits streamFull
    emitRecord cfg "stream" "channel" "baseline" cap cfg.streamIterations
      channelLimits streamChannel
    emitRecord cfg "mailbox" "home" "baseline" cap cfg.mailboxIterations
      homeLimits mailboxHome
    emitRecord cfg "mailbox" "spsc-full" "full-handoff" cap cfg.mailboxIterations
      streamFullLimits mailboxFull
    emitRecord cfg "mailbox" "channel" "baseline" cap cfg.mailboxIterations
      channelLimits mailboxChannel
  return 0

public def runMain (args : List String) : IO UInt32 := do
  match parseArgs args {} with
  | .error msg =>
      IO.eprintln s!"spsc-bench: {msg}"
      return 2
  | .ok cfg =>
      try
        runBench cfg
      catch err =>
        IO.eprintln s!"spsc-bench: {err}"
        return 1

end SpscBench

public def main (args : List String) : IO UInt32 := SpscBench.runMain args

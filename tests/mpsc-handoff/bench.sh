#!/usr/bin/env bash
#
# MPSC dispatch benchmark driver (MHB1). See tests/mpsc-handoff/bench.md.
#
# One invocation compiles a temporary Lean driver once (under mktemp -d) using only public APIs and runs
# one child process per arm for each repeat: repeat=1..R × canonical arms mpsc-hot, channel-hot, home-hot,
# mpsc-park, channel-park, home-park. Each child prints one BENCH-RECORD line; this driver verifies every
# arm before printing any row to stdout.
#
# Environment knobs (defaults):
#   MHB_PRODUCERS=4        producers per arm
#   MHB_ITEMS=1000         items per producer (iterations = producers * items)
#   MHB_REPEATS=3          repeated interleaved invocations
#   MHB_CAPACITY_PARK=4    capacity of the park arms (hot arms use iterations)
#   MHB_WATCHDOG=300       per-child host watchdog in seconds
#   MHB_BUILD_WATCHDOG=1800 build/compile/link watchdog in seconds
#
# Exit 0: every arm produced and validated its record; rows printed to stdout.
# Exit 1: a record failed a verification relation (diagnostic on stderr, no rows on stdout).
# Exit 2: bad argument, build/compile/link or runtime/host setup failure, or a missing, repeated, or
#         structurally malformed record (wrong field count/order/empty/non-decimal/protocol/scenario/mode/
#         arm/pinning/load format).
#
# Usage, from the repository root:
#   nix develop -c bash tests/mpsc-handoff/bench.sh

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)" || {
  printf 'mpsc-handoff-bench: setup error: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'mpsc-handoff-bench: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly producers_arg="${MHB_PRODUCERS:-4}"
readonly items_arg="${MHB_ITEMS:-1000}"
readonly repeats_arg="${MHB_REPEATS:-3}"
readonly capacity_park_arg="${MHB_CAPACITY_PARK:-4}"
readonly watchdog="${MHB_WATCHDOG:-300}"
readonly build_watchdog="${MHB_BUILD_WATCHDOG:-1800}"

setup_error() {
  printf 'mpsc-handoff-bench: setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

record_error() {
  printf 'mpsc-handoff-bench: record error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

verify_error() {
  printf 'mpsc-handoff-bench: verification failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

positive_nat() {
  is_nat "$1" && [ $((10#$1)) -gt 0 ]
}

positive_nat "$producers_arg" ||
  setup_error "MHB_PRODUCERS must be a positive integer, got '$producers_arg'"
positive_nat "$items_arg" ||
  setup_error "MHB_ITEMS must be a positive integer, got '$items_arg'"
positive_nat "$repeats_arg" ||
  setup_error "MHB_REPEATS must be a positive integer, got '$repeats_arg'"
positive_nat "$capacity_park_arg" ||
  setup_error "MHB_CAPACITY_PARK must be a positive integer, got '$capacity_park_arg'"
positive_nat "$watchdog" ||
  setup_error "MHB_WATCHDOG must be a positive integer, got '$watchdog'"
positive_nat "$build_watchdog" ||
  setup_error "MHB_BUILD_WATCHDOG must be a positive integer, got '$build_watchdog'"

producers=$((10#$producers_arg))
items=$((10#$items_arg))
repeats=$((10#$repeats_arg))
capacity_park=$((10#$capacity_park_arg))
total=$((producers * items))

arms=(mpsc-hot channel-hot home-hot mpsc-park channel-park home-park)

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

# --- build the repository library targets and the temporary benchmark driver -----------------------
sync_core_target=""
sync_core_archive=".lake/build/lib/libsync_core.a"
core_lean_archive=""
core_lean_target=""
if [ -f leanin-core/c/sync_core.c ]; then
  sync_core_target=sync_core
  sync_core_archive="leanin-core/.lake/build/lib/libsync_core.a"
  core_lean_archive="leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export"
  core_lean_target="@leanin-core/LeanInCore:static.export"
elif [ -f c/sync_core.c ]; then
  sync_core_target=sync_core
fi
timeout "$build_watchdog" lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc $sync_core_target $core_lean_target \
  >"$tmp/build.log" 2>&1 ||
  setup_error "the library targets did not build" "$(tail -n 40 "$tmp/build.log")"

cat >"$tmp/MpscHandoffBench.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Net
import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff

namespace MpscHandoffBench

private def setupPrefix : String := "setup: "

private def setupError {α : Type} (msg : String) : IO α :=
  throw (IO.userError (setupPrefix ++ msg))

private def sanitize (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if c == '|' then '/' else if c == '\n' || c == '\r' then ' ' else c)

private def trimText (s : String) : String := s.trimAscii.toString

private inductive Arm where
  | mpscHot
  | channelHot
  | homeHot
  | mpscPark
  | channelPark
  | homePark
deriving BEq, Repr, Inhabited

private def Arm.name : Arm → String
  | .mpscHot => "mpsc-hot"
  | .channelHot => "channel-hot"
  | .homeHot => "home-hot"
  | .mpscPark => "mpsc-park"
  | .channelPark => "channel-park"
  | .homePark => "home-park"

private def Arm.fromString : String → Option Arm
  | "mpsc-hot" => some .mpscHot
  | "channel-hot" => some .channelHot
  | "home-hot" => some .homeHot
  | "mpsc-park" => some .mpscPark
  | "channel-park" => some .channelPark
  | "home-park" => some .homePark
  | _ => none

private def Arm.isHot : Arm → Bool
  | .mpscHot | .channelHot | .homeHot => true
  | .mpscPark | .channelPark | .homePark => false

private structure Options where
  arm : Arm
  repeatLabel : Nat
  producers : Nat
  items : Nat
  capacity : Nat

private def positiveNat (s : String) : Option Nat :=
  match String.toNat? s with
  | some n => if n > 0 then some n else none
  | none => none

private def parseArgs (args : List String) : Except String Options :=
  match args with
  | [armS, repS, prodS, itemsS, capS] =>
      match Arm.fromString armS with
      | none => .error s!"unknown arm '{armS}'"
      | some arm =>
          match positiveNat repS, positiveNat prodS, positiveNat itemsS, positiveNat capS with
          | some repeatLabel, some producers, some items, some capacity =>
              .ok { arm := arm, repeatLabel := repeatLabel, producers := producers,
                    items := items, capacity := capacity }
          | _, _, _, _ =>
              .error "repeat, producers, itemsPerProducer and capacity must be positive integers"
  | _ =>
      .error "usage: mpsc-handoff-bench <arm> <repeat> <producers> <itemsPerProducer> <capacity>"

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    let r : Except IO.Error α ← try pure (.ok (← act)) catch e => pure (.error e)
    match r with
    | .ok v => k (.ok v) ctx
    | .error e => k (.error e) ctx⟩

private def eAsync {α : Type} (act : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync act

private def setupAsync {α : Type} (what : String)
    (act : Task.EAsync IO.Error α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => act.step (fun r ctx' =>
    match r with
    | .ok v => k (.ok v) ctx'
    | .error e => k (.error (.userError (setupPrefix ++ s!"{what}: {e}"))) ctx') ctx⟩

private def setupIO {α : Type} (what : String) (act : IO α) : Task.EAsync IO.Error α :=
  setupAsync what (eIO act)

private def captureCtx : Task.Async Task.Ctx :=
  ⟨fun k ctx => k ctx ctx⟩

private def awaitGate (hooks : Runtime.Hooks) (gate : IO.Promise (Except IO.Error Unit)) :
    Task.EAsync IO.Error Unit :=
  Runtime.Leaf.awaitPromiseE hooks gate

/-! ## Items and verification -/

private structure DispatchItem where
  producer : Nat
  seq : Nat
  payload : Nat
deriving BEq, Repr, Inhabited

private def mkItem (producer seq : Nat) : DispatchItem :=
  { producer := producer, seq := seq, payload := (producer * 131 + seq * 17 + 5) % 251 }

private structure VerifyState where
  next : Array Nat
  completed : Nat

private structure Verifier where
  state : Std.Mutex VerifyState

private def Verifier.new (producers : Nat) : IO Verifier := do
  let state ← Std.Mutex.new
    ({ next := (List.replicate producers 1).toArray, completed := 0 } : VerifyState)
  pure { state := state }

private def Verifier.verify (v : Verifier) (item : DispatchItem) : IO Unit := do
  let err? ← v.state.atomically do
    let st ← get
    if item.producer >= st.next.size then
      pure (some s!"producer {item.producer} out of range")
    else
      let want := st.next.getD item.producer 0
      if item.seq != want then
        pure (some s!"producer {item.producer} seq {item.seq}, expected {want}")
      else if item.payload != (mkItem item.producer item.seq).payload then
        pure (some s!"producer {item.producer} seq {item.seq} payload {item.payload} mismatch")
      else
        set { st with next := st.next.set! item.producer (want + 1),
                       completed := st.completed + 1 }
        pure none
  match err? with
  | some msg => throw (.userError s!"verification failed: {msg}")
  | none => pure ()

private def Verifier.completedCount (v : Verifier) : IO Nat := do
  v.state.atomically do
    let st ← get
    pure st.completed

private structure ProducerStats where
  dispatched : Nat
  slowPathEntries : Nat
  samples : List Nat

private structure ArmRun where
  wallNs : Nat
  dispatched : Nat
  completed : Nat
  slowPathEntries : Nat
  wakePushes : Nat
  wakeRefusals : Nat
  samples : List Nat

private def failureRead (failure : Std.Mutex (Option String)) : IO (Option String) := do
  failure.atomically do pure (← get)

private def readNatMutex (cell : Std.Mutex Nat) : IO Nat := do
  cell.atomically do pure (← get)

private def withFailure (cell : Std.Mutex (Option String))
    (prog : Task.EAsync IO.Error ProducerStats) : Task.EAsync IO.Error ProducerStats :=
  ⟨fun k ctx => prog.step (fun r ctx' =>
    match r with
    | .ok v => k (.ok v) ctx'
    | .error e => do
        let msg := toString e
        cell.atomically do
          let cur ← get
          if cur.isNone then set (some msg)
        k (.error e) ctx') ctx⟩

private def checkFailure (failure : Std.Mutex (Option String)) : Task.EAsync IO.Error Unit := do
  let msg? ← eIO (failureRead failure)
  match msg? with
  | some msg => throw (.userError s!"verification failed: producer failure: {msg}")
  | none => pure ()

private def mpscTryOffer (q : Mpsc) (item : DispatchItem) : IO OfferOutcome := do
  let o ← Mpsc.tryOffer q item
  pure o

private def mpscSettle (q : Mpsc) (n : Nat) : IO UInt64 := do
  let r ← Mpsc.settleInFlight q n
  pure r

private def mpscOwnerWakeRefused (q : Mpsc) : IO Nat := do
  let n ← Mpsc.ownerWakeRefusedCount q
  pure n.toNat

private def awaitProducer (h : Task.Task (Except IO.Error ProducerStats)) :
    Task.EAsync IO.Error ProducerStats := do
  let r ← eAsync (Task.Async.await h)
  match r with
  | .ok st => pure st
  | .error e => throw e

private def collectStats (handles : List (Task.Task (Except IO.Error ProducerStats))) :
    Task.EAsync IO.Error (Nat × Nat × List Nat) := do
  let mut dispatched := 0
  let mut slow := 0
  let mut samples : List Nat := []
  for h in handles do
    let st ← awaitProducer h
    dispatched := dispatched + st.dispatched
    slow := slow + st.slowPathEntries
    samples := samples ++ st.samples
  pure (dispatched, slow, samples)

/-! ## Producers -/

private partial def producerMpscLoop (q : Mpsc) (p K : Nat) (hot : Bool)
    (seq dispatched slow : Nat) (samples : List Nat) :
    Task.EAsync IO.Error ProducerStats := do
  if seq > K then
    return { dispatched := dispatched, slowPathEntries := slow, samples := samples.reverse }
  else
    let item := mkItem p seq
    let t0 ← eIO IO.monoNanosNow
    let outcome ← eIO (mpscTryOffer q item)
    match outcome with
    | .accepted =>
        let t1 ← eIO IO.monoNanosNow
        producerMpscLoop q p K hot (seq + 1) (dispatched + 1) slow ((t1 - t0) :: samples)
    | .full =>
        if hot then
          throw (.userError "verification failed: mpsc-hot offer unexpectedly full")
        else
          let o2 ← eAsync (Mpsc.offer q item)
          match o2 with
          | .accepted =>
              let t1 ← eIO IO.monoNanosNow
              producerMpscLoop q p K hot (seq + 1) (dispatched + 1) (slow + 1)
                ((t1 - t0) :: samples)
          | _ =>
              throw (.userError "verification failed: mpsc-park blocking offer did not return accepted")
    | .closed =>
        throw (.userError "verification failed: mpsc offer returned closed")

private def producerMpsc (hooks : Runtime.Hooks) (gate : IO.Promise (Except IO.Error Unit))
    (q : Mpsc) (p K : Nat) (hot : Bool) : Task.EAsync IO.Error ProducerStats := do
  let _ ← awaitGate hooks gate
  producerMpscLoop q p K hot 1 0 0 []

private partial def producerChannelLoop (ch : Task.Sync.Channel DispatchItem)
    (push : Task.Item → BaseIO Unit) (p K : Nat) (hot : Bool)
    (seq dispatched slow : Nat) (samples : List Nat) :
    Task.EAsync IO.Error ProducerStats := do
  if seq > K then
    return { dispatched := dispatched, slowPathEntries := slow, samples := samples.reverse }
  else
    let item := mkItem p seq
    let t0 ← eIO IO.monoNanosNow
    let r ← eIO (Task.Sync.Channel.trySend ch item push)
    match r with
    | .sent =>
        let t1 ← eIO IO.monoNanosNow
        producerChannelLoop ch push p K hot (seq + 1) (dispatched + 1) slow
          ((t1 - t0) :: samples)
    | .full =>
        if hot then
          throw (.userError "verification failed: channel-hot send unexpectedly full")
        else
          let r2 ← eAsync (Task.Sync.Channel.send ch item)
          match r2 with
          | .sent =>
              let t1 ← eIO IO.monoNanosNow
              producerChannelLoop ch push p K hot (seq + 1) (dispatched + 1) (slow + 1)
                ((t1 - t0) :: samples)
          | _ =>
              throw (.userError "verification failed: channel-park blocking send did not return sent")
    | .closed =>
        throw (.userError "verification failed: channel send returned closed")

private def producerChannel (hooks : Runtime.Hooks) (gate : IO.Promise (Except IO.Error Unit))
    (ch : Task.Sync.Channel DispatchItem) (push : Task.Item → BaseIO Unit) (p K : Nat)
    (hot : Bool) : Task.EAsync IO.Error ProducerStats := do
  let _ ← awaitGate hooks gate
  producerChannelLoop ch push p K hot 1 0 0 []

private partial def producerHomeLoop (home : Runtime.ParkedLane.Home DispatchItem DispatchItem)
    (p K : Nat) (hot : Bool) (seq dispatched slow : Nat) (samples : List Nat)
    (pending : List (DispatchItem × Runtime.ParkedLane.Ticket DispatchItem)) :
    Task.EAsync IO.Error ProducerStats := do
  if seq > K then
    for entry in pending.reverse do
      let reply ← Runtime.ParkedLane.Ticket.await entry.2
      if reply != entry.1 then
        throw (.userError "verification failed: home ticket reply mismatch")
    return { dispatched := dispatched, slowPathEntries := slow, samples := samples.reverse }
  else
    let item := mkItem p seq
    let t0 ← eIO IO.monoNanosNow
    let r ← eIO (Runtime.ParkedLane.Home.tryOffer home item)
    match r with
    | .offered ticket =>
        let t1 ← eIO IO.monoNanosNow
        producerHomeLoop home p K hot (seq + 1) (dispatched + 1) slow
          ((t1 - t0) :: samples) ((item, ticket) :: pending)
    | .full =>
        if hot then
          throw (.userError "verification failed: home-hot offer unexpectedly full")
        else
          let r2 ← eAsync (Runtime.ParkedLane.Home.offer home item)
          match r2 with
          | .offered ticket =>
              let t1 ← eIO IO.monoNanosNow
              producerHomeLoop home p K hot (seq + 1) (dispatched + 1) (slow + 1)
                ((t1 - t0) :: samples) ((item, ticket) :: pending)
          | .closed =>
              throw (.userError "verification failed: home-park blocking offer returned closed")
          | .full =>
              throw (.userError "verification failed: home-park blocking offer returned full")
    | .closed =>
        throw (.userError "verification failed: home offer returned closed")

private def producerHome (hooks : Runtime.Hooks) (gate : IO.Promise (Except IO.Error Unit))
    (home : Runtime.ParkedLane.Home DispatchItem DispatchItem) (p K : Nat) (hot : Bool) :
    Task.EAsync IO.Error ProducerStats := do
  let _ ← awaitGate hooks gate
  producerHomeLoop home p K hot 1 0 0 [] []

/-! ## Owner consumers -/

private partial def ownerMpscHot (q : Mpsc) (verifier : Verifier)
    (failure : Std.Mutex (Option String)) (total maxBatch : Nat) (completed : Nat) :
    Task.EAsync IO.Error Unit := do
  if completed >= total then
    pure ()
  else
    checkFailure failure
    let r ← eIO (Mpsc.takeDataBatch (α := DispatchItem) q maxBatch)
    match r with
    | .batch items =>
        if items.isEmpty then
          throw (.userError "verification failed: takeDataBatch returned an empty batch")
        else
          for item in items do
            eIO (verifier.verify item)
          let _ ← eIO (mpscSettle q items.length)
          ownerMpscHot q verifier failure total maxBatch (completed + items.length)
    | .empty =>
        ownerMpscHot q verifier failure total maxBatch completed
    | .closed =>
        throw (.userError "verification failed: mpsc queue closed before completion")

private partial def ownerMpscPark (q : Mpsc) (verifier : Verifier)
    (failure : Std.Mutex (Option String)) (total maxControl maxData : Nat) (completed : Nat) :
    Task.EAsync IO.Error Unit := do
  if completed >= total then
    pure ()
  else
    checkFailure failure
    let ready ← eAsync (Mpsc.awaitOwner q)
    match ready with
    | .work =>
        let turn ← eIO
          (MpscControl.turn (γ := Nat) (α := DispatchItem) q maxControl maxData false)
        for item in turn.data do
          eIO (verifier.verify item)
        let _ ← eIO (mpscSettle q turn.data.length)
        if turn.data.isEmpty then
          ownerMpscPark q verifier failure total maxControl maxData completed
        else
          ownerMpscPark q verifier failure total maxControl maxData
            (completed + turn.data.length)
    | .sealed =>
        throw (.userError "verification failed: mpsc queue sealed before completion")
    | .closed =>
        throw (.userError "verification failed: mpsc queue closed before completion")

private partial def ownerChannel (ch : Task.Sync.Channel DispatchItem)
    (push : Task.Item → BaseIO Unit) (verifier : Verifier)
    (failure : Std.Mutex (Option String)) (total : Nat) (completed : Nat) :
    Task.EAsync IO.Error Unit := do
  if completed >= total then
    pure ()
  else
    checkFailure failure
    let r ← eIO (Task.Sync.Channel.tryRecv ch push)
    match r with
    | .value item =>
        eIO (verifier.verify item)
        ownerChannel ch push verifier failure total (completed + 1)
    | .empty =>
        let r2 ← eAsync (Task.Sync.Channel.recv ch)
        match r2 with
        | .value item =>
            eIO (verifier.verify item)
            ownerChannel ch push verifier failure total (completed + 1)
        | .empty =>
            ownerChannel ch push verifier failure total completed
        | .closed =>
            throw (.userError "verification failed: channel closed before completion")
    | .closed =>
        throw (.userError "verification failed: channel closed before completion")

/-! ## Arms -/

private def runMpscArm (e : Runtime.Executor 256) (hooks : Runtime.Hooks) (opts : Options)
    (hot : Bool) : Task.EAsync IO.Error ArmRun := do
  let total := opts.producers * opts.items
  let q ← setupIO "Mpsc.new" (Mpsc.new opts.capacity 1)
  let verifier ← eIO (Verifier.new opts.producers)
  let failure ← eIO (Std.Mutex.new (none : Option String))

  let wakeCounter? : Option (Std.Mutex Nat) ←
    if hot then
      pure none
    else
      let ctx ← eAsync captureCtx
      let target := WakeTarget.ofCtx ctx
      match target.ownerPush with
      | none =>
          throw (.userError (setupPrefix ++ "runFresh owner context has no ownerPush route"))
      | some realPush =>
          let counter ← eIO (Std.Mutex.new (0 : Nat))
          let wrapped : Task.Item → BaseIO Sched.Executor.PinnedAdmission := fun item => do
            counter.atomically do modify (fun n => n + 1)
            realPush item
          let _ ← setupIO "Mpsc.attachOwner"
            (Mpsc.attachOwner q (WakeTarget.owner wrapped (fun _ => pure ())))
          pure (some counter)

  let gate ← setupIO "start gate" (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let mut handles : List (Task.Task (Except IO.Error ProducerStats)) := []
  for p in List.range opts.producers do
    let h ← eIO (Runtime.spawnShared e
      (withFailure failure (producerMpsc hooks gate q p opts.items hot)))
    handles := handles ++ [h]

  let t0 ← eIO IO.monoNanosNow
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) gate : BaseIO Unit)
  if hot then
    ownerMpscHot q verifier failure total 64 0
  else
    ownerMpscPark q verifier failure total 4 64 0

  let (dispatched, slow, samples) ← collectStats handles
  let t1 ← eIO IO.monoNanosNow
  let wakePushes ← match wakeCounter? with
    | none => pure 0
    | some counter => eIO (readNatMutex counter)
  let wakeRefusals ← eIO (mpscOwnerWakeRefused q)
  let completed ← eIO (verifier.completedCount)
  let _ ← setupIO "Mpsc.destroy" (Mpsc.destroy q)
  pure { wallNs := t1 - t0, dispatched := dispatched, completed := completed,
         slowPathEntries := slow, wakePushes := wakePushes, wakeRefusals := wakeRefusals,
         samples := samples }

private def runChannelArm (e : Runtime.Executor 256) (hooks : Runtime.Hooks) (opts : Options)
    (hot : Bool) : Task.EAsync IO.Error ArmRun := do
  let total := opts.producers * opts.items
  let push := Runtime.sharedPush e
  let ch ← setupIO "Channel.new" (Task.Sync.Channel.new DispatchItem opts.capacity)
  let verifier ← eIO (Verifier.new opts.producers)
  let failure ← eIO (Std.Mutex.new (none : Option String))
  let gate ← setupIO "start gate" (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let mut handles : List (Task.Task (Except IO.Error ProducerStats)) := []
  for p in List.range opts.producers do
    let h ← eIO (Runtime.spawnShared e
      (withFailure failure (producerChannel hooks gate ch push p opts.items hot)))
    handles := handles ++ [h]

  let t0 ← eIO IO.monoNanosNow
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) gate : BaseIO Unit)
  ownerChannel ch push verifier failure total 0
  let (dispatched, slow, samples) ← collectStats handles
  let t1 ← eIO IO.monoNanosNow
  let _ ← setupIO "Channel.close" (Task.Sync.Channel.close ch)
  let completed ← eIO (verifier.completedCount)
  pure { wallNs := t1 - t0, dispatched := dispatched, completed := completed,
         slowPathEntries := slow, wakePushes := 0, wakeRefusals := 0, samples := samples }

private def runHomeArm (e : Runtime.Executor 256) (hooks : Runtime.Hooks) (opts : Options)
    (hot : Bool) : Task.EAsync IO.Error ArmRun := do
  let verifier ← eIO (Verifier.new opts.producers)
  let failure ← eIO (Std.Mutex.new (none : Option String))
  let home ← setupIO "Home.new"
    (Runtime.ParkedLane.Home.new (α := DispatchItem) (β := DispatchItem) opts.capacity)
  let step : Task.Task Unit → DispatchItem →
      Task.EAsync IO.Error (Runtime.ParkedLane.Step DispatchItem Unit) :=
    fun _ item => do
      eIO (verifier.verify item)
      pure (Runtime.ParkedLane.Step.continue item)
  let lane ← setupAsync "ParkedLane.attach" (Runtime.ParkedLane.attach home step)
  let gate ← setupIO "start gate" (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let mut handles : List (Task.Task (Except IO.Error ProducerStats)) := []
  for p in List.range opts.producers do
    let h ← eIO (Runtime.spawnShared e
      (withFailure failure (producerHome hooks gate home p opts.items hot)))
    handles := handles ++ [h]

  let t0 ← eIO IO.monoNanosNow
  monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) gate : BaseIO Unit)
  let (dispatched, slow, samples) ← collectStats handles
  let t1 ← eIO IO.monoNanosNow
  let completed ← eIO (verifier.completedCount)
  let _ ← setupIO "Home.close" (Runtime.ParkedLane.Home.close home)
  let ex ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane)
  match ex with
  | .closed => pure ()
  | .done _ => throw (.userError "verification failed: Home lane exited done instead of closed")
  | .cancelled reason =>
      throw (.userError s!"verification failed: Home lane exited cancelled: {reason}")
  | .failed cause =>
      throw (.userError s!"verification failed: Home lane exited failed: {cause}")
  pure { wallNs := t1 - t0, dispatched := dispatched, completed := completed,
         slowPathEntries := slow, wakePushes := 0, wakeRefusals := 0, samples := samples }

private def runArm (e : Runtime.Executor 256) (hooks : Runtime.Hooks) (opts : Options) :
    Task.EAsync IO.Error ArmRun :=
  match opts.arm with
  | .mpscHot => runMpscArm e hooks opts true
  | .mpscPark => runMpscArm e hooks opts false
  | .channelHot => runChannelArm e hooks opts true
  | .channelPark => runChannelArm e hooks opts false
  | .homeHot => runHomeArm e hooks opts true
  | .homePark => runHomeArm e hooks opts false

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

private def detectCommit : IO String := do
  let out ← try
      IO.Process.output { cmd := "git", args := #["rev-parse", "HEAD"] }
    catch _ => pure { exitCode := 1, stdout := "", stderr := "" }
  if out.exitCode == 0 then
    let t := trimText out.stdout
    if t.isEmpty then pure "unknown" else pure (sanitize t)
  else pure "unknown"

/-! ## Driver -/

private def runScenario (opts : Options) : IO (Except IO.Error ArmRun) := do
  let e? : Except IO.Error (Runtime.Executor 256) ←
    try pure (.ok (← Runtime.Executor.newMetered 256 2))
    catch err =>
      pure (.error (.userError (setupPrefix ++ s!"executor setup failed: {err}")))
  match e? with
  | .error err => pure (.error err)
  | .ok ex =>
      let h? : Except IO.Error Runtime.Hooks ←
        try pure (.ok (← Runtime.Hooks.new))
        catch err =>
          pure (.error (.userError (setupPrefix ++ s!"hooks setup failed: {err}")))
      match h? with
      | .error err => pure (.error err)
      | .ok hooks =>
          let c? : Except IO.Error (Runtime.Carriers 256) ←
            try pure (.ok (← Runtime.startCarriersFrom ex 1 1))
            catch err =>
              pure (.error (.userError (setupPrefix ++ s!"carrier start failed: {err}")))
          match c? with
          | .error err => pure (.error err)
          | .ok carriers =>
              let res : Except IO.Error ArmRun ←
                try
                  Runtime.runFresh ex (runArm ex hooks opts)
                catch err =>
                  pure (.error (.userError (setupPrefix ++ s!"runtime driver failed: {err}")))
              let tear : Except IO.Error Unit ←
                try
                  carriers.stop
                  carriers.join
                  pure (.ok ())
                catch err =>
                  pure (.error (.userError (setupPrefix ++ s!"carrier teardown failed: {err}")))
              match tear with
              | .error err =>
                  match res with
                  | .error orig => pure (.error orig)
                  | .ok _ => pure (.error err)
              | .ok () => pure res

private def percentileOf (sorted : List Nat) (pNum pDen : Nat) : Nat :=
  match sorted.length with
  | 0 => 0
  | n =>
      let rank := (pNum * n + pDen - 1) / pDen
      let idx := min (n - 1) (rank - 1)
      sorted.getD idx 0

private def verifyOutput (opts : Options) (out : ArmRun) : Option String :=
  let total := opts.producers * opts.items
  if out.dispatched != total then
    some s!"dispatched {out.dispatched}, expected {total}"
  else if out.completed != total then
    some s!"completed {out.completed}, expected {total}"
  else if out.samples.length != total then
    some s!"samples {out.samples.length}, expected {total}"
  else if out.wakeRefusals != 0 then
    some s!"wakeRefusals {out.wakeRefusals}, expected 0"
  else if opts.arm.isHot && out.slowPathEntries != 0 then
    some s!"hot slowPathEntries {out.slowPathEntries}, expected 0"
  else if opts.arm == .mpscHot && out.wakePushes != 0 then
    some s!"mpsc-hot wakePushes {out.wakePushes}, expected 0"
  else none

private def runMain (processStart : Nat) (opts : Options) : IO UInt32 := do
  let startTicks ← readSelfTicks
  let cpuinfo ← readRequired "/proc/cpuinfo"
  let cores ← readCores cpuinfo
  let cpuPlatform ← readCpuPlatform cpuinfo
  let kernel ← readKernel
  let pinning ← readPinning
  let commit ← detectCommit
  let loadBefore ← readLoadAvg

  let outcome ← runScenario opts
  match outcome with
  | .error err =>
      let msg := toString err
      IO.eprintln s!"mpsc-handoff-bench: {msg}"
      return (if msg.startsWith setupPrefix then 2 else 1)
  | .ok out =>
      let loadAfter ← readLoadAvg
      let endTicks ← readSelfTicks
      let endNs ← IO.monoNanosNow
      if endTicks.1 < startTicks.1 || endTicks.2 < startTicks.2 then
        setupError "process CPU tick counters went backwards while measuring"
      let total := opts.producers * opts.items
      match verifyOutput opts out with
      | some msg =>
          IO.eprintln s!"mpsc-handoff-bench: verification failed: {msg}"
          return 1
      | none =>
          let sorted := out.samples.mergeSort (· ≤ ·)
          let p50 := percentileOf sorted 50 100
          let p99 := percentileOf sorted 99 100
          let p999 := percentileOf sorted 999 1000
          if p50 > p99 || p99 > p999 then
            IO.eprintln "mpsc-handoff-bench: verification failed: percentile order is not p50 <= p99 <= p999"
            return 1
          let wallNs := out.wallNs
          let nsPerOp := wallNs / total
          let processWallMs := (endNs - processStart) / 1_000_000
          let userMs := (endTicks.1 - startTicks.1) * 10
          let sysMs := (endTicks.2 - startTicks.2) * 10
          let optionalText :=
            s!"|arm={opts.arm.name}|workers=2|producers={opts.producers}" ++
            s!"|itemsPerProducer={opts.items}|capacity={opts.capacity}" ++
            s!"|dispatched={out.dispatched}|completed={out.completed}|verified=1|fifo=per-producer" ++
            s!"|slowPathEntries={out.slowPathEntries}|wakePushes={out.wakePushes}" ++
            s!"|wakeRefusals={out.wakeRefusals}|samples={out.samples.length}" ++
            s!"|p50Ns={p50}|p99Ns={p99}|p999Ns={p999}"
          IO.println
            (s!"bench|protocol=1|repeat={opts.repeatLabel}|scenario=mpsc-dispatch|mode=cps" ++
             s!"|iterations={total}|wallNs={wallNs}|nsPerOp={nsPerOp}" ++
             s!"|processWallMs={processWallMs}" ++
             s!"|processCpuUserMs={userMs}|processCpuSysMs={sysMs}|processCpuMs={userMs + sysMs}" ++
             s!"|cores={cores}|pinning={pinning}|commit={commit}|kernel={kernel}" ++
             s!"|cpuPlatform={cpuPlatform}|loadBefore={loadBefore}|loadAfter={loadAfter}" ++
             optionalText)
          (← IO.getStdout).flush
          return 0

end MpscHandoffBench

public def main (args : List String) : IO UInt32 := do
  let processStart ← IO.monoNanosNow
  match MpscHandoffBench.parseArgs args with
  | .error msg =>
      IO.eprintln s!"mpsc-handoff-bench: {msg}"
      return 2
  | .ok opts =>
      try
        MpscHandoffBench.runMain processStart opts
      catch err =>
        let msg := toString err
        IO.eprintln s!"mpsc-handoff-bench: {msg}"
        return (if msg.startsWith MpscHandoffBench.setupPrefix then 2 else 1)
LEAN

timeout "$build_watchdog" lake env lean --stdin -c "$tmp/bench.c" <"$tmp/MpscHandoffBench.lean" \
  >"$tmp/compile.log" 2>&1 ||
  setup_error "the temporary benchmark driver did not compile" "$(tail -n 60 "$tmp/compile.log")"
[ -s "$tmp/bench.c" ] || setup_error "the temporary benchmark driver produced no C output"

timeout "$build_watchdog" lake env leanc -o "$tmp/mpsc-handoff-bench" "$tmp/bench.c" \
  -L .lake/build/lib .lake/build/lib/libleanin_LeanIn.a $core_lean_archive .lake/build/lib/liblane_handoff_mpsc.a "$sync_core_archive" .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv \
  >"$tmp/link.log" 2>&1 ||
  setup_error "the temporary benchmark driver did not link" "$(tail -n 40 "$tmp/link.log")"
[ -x "$tmp/mpsc-handoff-bench" ] || setup_error "the temporary benchmark driver executable was not produced"

# --- strict BENCH-RECORD validation ----------------------------------------------------------------

readonly -a bench_keys=(protocol repeat scenario mode iterations wallNs nsPerOp processWallMs
  processCpuUserMs processCpuSysMs processCpuMs cores pinning commit kernel cpuPlatform loadBefore
  loadAfter arm workers producers itemsPerProducer capacity dispatched completed verified fifo
  slowPathEntries wakePushes wakeRefusals samples p50Ns p99Ns p999Ns)

validate_row() {
  local row="$1" exp_arm="$2" exp_repeat="$3" exp_producers="$4" exp_items="$5"
  local exp_total="$6" exp_capacity="$7"
  local -a toks=()
  local line="$row"
  IFS='|' read -r -a toks <<< "$line"
  [ "${#toks[@]}" -eq 35 ] ||
    record_error "record has ${#toks[@]} fields, expected 35" "row: [$row]"
  [ "${toks[0]}" = "bench" ] ||
    record_error "record does not begin with bench" "row: [$row]"

  local -A vals=()
  local i key tok val
  for ((i = 0; i < ${#bench_keys[@]}; i++)); do
    tok="${toks[$((i + 1))]}"
    key="${tok%%=*}"
    val="${tok#*=}"
    [ "$key" = "${bench_keys[$i]}" ] ||
      record_error "field $((i + 1)) is '$key', expected '${bench_keys[$i]}'" "row: [$row]"
    [ -n "$val" ] || record_error "field '$key' is empty" "row: [$row]"
    vals["$key"]="$val"
  done

  local -a numeric_fields=(protocol repeat iterations wallNs nsPerOp processWallMs processCpuUserMs
    processCpuSysMs processCpuMs cores workers producers itemsPerProducer capacity dispatched completed
    verified slowPathEntries wakePushes wakeRefusals samples p50Ns p99Ns p999Ns)
  local name
  for name in "${numeric_fields[@]}"; do
    is_nat "${vals[$name]}" ||
      record_error "field '$name' is not decimal: '${vals[$name]}'" "row: [$row]"
  done

  [ "${vals[protocol]}" = "1" ] ||
    record_error "protocol is '${vals[protocol]}', expected 1" "row: [$row]"
  case "${vals[arm]}" in
  mpsc-hot | channel-hot | home-hot | mpsc-park | channel-park | home-park) ;;
  *) record_error "unknown arm '${vals[arm]}'" "row: [$row]" ;;
  esac
  [ "${vals[scenario]}" = "mpsc-dispatch" ] ||
    record_error "scenario is '${vals[scenario]}', expected mpsc-dispatch" "row: [$row]"
  [ "${vals[mode]}" = "cps" ] ||
    record_error "mode is '${vals[mode]}', expected cps" "row: [$row]"
  [[ "${vals[pinning]}" =~ ^[0-9]+([,-][0-9]+)*$ ]] ||
    record_error "pinning is not a Linux CPU list: '${vals[pinning]}'" "row: [$row]"
  [[ "${vals[loadBefore]}" =~ ^[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+$ ]] ||
    record_error "loadBefore is malformed: '${vals[loadBefore]}'" "row: [$row]"
  [[ "${vals[loadAfter]}" =~ ^[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+$ ]] ||
    record_error "loadAfter is malformed: '${vals[loadAfter]}'" "row: [$row]"

  [ "${vals[repeat]}" = "$exp_repeat" ] ||
    verify_error "repeat=${vals[repeat]}, expected $exp_repeat" "row: [$row]"
  [ "${vals[arm]}" = "$exp_arm" ] ||
    verify_error "arm=${vals[arm]}, expected $exp_arm" "row: [$row]"
  [ $((10#${vals[iterations]})) -eq "$exp_total" ] ||
    verify_error "iterations=${vals[iterations]}, expected $exp_total" "row: [$row]"
  [ $((10#${vals[workers]})) -eq 2 ] ||
    verify_error "workers=${vals[workers]}, expected 2" "row: [$row]"
  [ $((10#${vals[producers]})) -eq "$exp_producers" ] ||
    verify_error "producers=${vals[producers]}, expected $exp_producers" "row: [$row]"
  [ $((10#${vals[itemsPerProducer]})) -eq "$exp_items" ] ||
    verify_error "itemsPerProducer=${vals[itemsPerProducer]}, expected $exp_items" "row: [$row]"
  [ $((10#${vals[capacity]})) -eq "$exp_capacity" ] ||
    verify_error "capacity=${vals[capacity]}, expected $exp_capacity" "row: [$row]"
  [ $((10#${vals[dispatched]})) -eq "$exp_total" ] ||
    verify_error "dispatched=${vals[dispatched]}, expected $exp_total" "row: [$row]"
  [ $((10#${vals[completed]})) -eq "$exp_total" ] ||
    verify_error "completed=${vals[completed]}, expected $exp_total" "row: [$row]"
  [ "${vals[verified]}" = "1" ] ||
    verify_error "verified=${vals[verified]}, expected 1" "row: [$row]"
  [ "${vals[fifo]}" = "per-producer" ] ||
    verify_error "fifo=${vals[fifo]}, expected per-producer" "row: [$row]"
  [ "${vals[wakeRefusals]}" = "0" ] ||
    verify_error "wakeRefusals=${vals[wakeRefusals]}, expected 0" "row: [$row]"
  [ $((10#${vals[samples]})) -eq "$exp_total" ] ||
    verify_error "samples=${vals[samples]}, expected $exp_total" "row: [$row]"
  [ $((10#${vals[samples]})) -eq $((10#${vals[iterations]})) ] ||
    verify_error "samples=${vals[samples]} differs from iterations=${vals[iterations]}" "row: [$row]"

  local wall_ns=$((10#${vals[wallNs]}))
  local iterations=$((10#${vals[iterations]}))
  local expect_ns_per_op=$((wall_ns / iterations))
  [ $((10#${vals[nsPerOp]})) -eq "$expect_ns_per_op" ] ||
    verify_error "nsPerOp=${vals[nsPerOp]}, expected floor(wallNs/iterations)=$expect_ns_per_op" "row: [$row]"
  local cpu_user=$((10#${vals[processCpuUserMs]}))
  local cpu_sys=$((10#${vals[processCpuSysMs]}))
  [ $((10#${vals[processCpuMs]})) -eq $((cpu_user + cpu_sys)) ] ||
    verify_error "processCpuMs=${vals[processCpuMs]}, expected processCpuUserMs+processCpuSysMs=$((cpu_user + cpu_sys))" "row: [$row]"
  [ $((10#${vals[cores]})) -ge 1 ] ||
    verify_error "cores=${vals[cores]}, expected at least 1" "row: [$row]"
  local p50=$((10#${vals[p50Ns]}))
  local p99=$((10#${vals[p99Ns]}))
  local p999=$((10#${vals[p999Ns]}))
  if [ "$p50" -gt "$p99" ] || [ "$p99" -gt "$p999" ]; then
    verify_error "percentiles are not ordered p50Ns=$p50 p99Ns=$p99 p999Ns=$p999" "row: [$row]"
  fi
  case "$exp_arm" in
  *-hot)
    [ "${vals[slowPathEntries]}" = "0" ] ||
      verify_error "hot arm $exp_arm slowPathEntries=${vals[slowPathEntries]}, expected 0" "row: [$row]"
    ;;
  esac
  if [ "$exp_arm" = "mpsc-hot" ]; then
    [ "${vals[wakePushes]}" = "0" ] ||
      verify_error "mpsc-hot wakePushes=${vals[wakePushes]}, expected 0" "row: [$row]"
  fi
}

# --- run repeat=1..R × canonical arms, validating every record before printing any row --------------

: >"$tmp/rows.txt"
for ((rep = 1; rep <= repeats; rep++)); do
  for arm in "${arms[@]}"; do
    case "$arm" in
    *-hot) capacity="$total" ;;
    *) capacity="$capacity_park" ;;
    esac
    out="$tmp/$arm-$rep.out"
    err="$tmp/$arm-$rep.err"
    : >"$out"
    : >"$err"
    rc=0
    timeout "$watchdog" "$tmp/mpsc-handoff-bench" "$arm" "$rep" "$producers" "$items" "$capacity" \
      >"$out" 2>"$err" || rc=$?
    if [ "$rc" -eq 124 ]; then
      setup_error "arm $arm repeat $rep did not finish before the host watchdog" "$(tail -n 20 "$err")"
    elif [ "$rc" -eq 2 ]; then
      setup_error "arm $arm repeat $rep reported a setup failure" "$(tail -n 20 "$err")"
    elif [ "$rc" -eq 1 ]; then
      verify_error "arm $arm repeat $rep reported a verification failure" "$(tail -n 20 "$err")"
    elif [ "$rc" -ne 0 ]; then
      setup_error "arm $arm repeat $rep exited $rc" "$(tail -n 20 "$err")"
    fi
    mapfile -t lines < "$out"
    [ "${#lines[@]}" -eq 1 ] ||
      record_error "arm $arm repeat $rep produced ${#lines[@]} stdout line(s), expected 1" \
        "stdout: [$(cat "$out")]" "stderr: $(tail -n 20 "$err")"
    validate_row "${lines[0]}" "$arm" "$rep" "$producers" "$items" "$total" "$capacity"
    printf '%s\n' "${lines[0]}" >>"$tmp/rows.txt"
  done
done

cat "$tmp/rows.txt"
exit 0

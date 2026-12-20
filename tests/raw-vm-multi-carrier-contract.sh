#!/usr/bin/env bash
#
# Raw-completion and multi-carrier control contract. See tests/raw-vm-multi-carrier-contract.md.
#
# In a clean checkout, build the controls executable once before the scenarios:
#
#   nix develop -c lake build controls
#
# Then run a scenario:
#
#   nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV1
#
# The scenarios drive a temporary native caller compiled against this tree's library. RV5 starts the public
# group route `Runtime.serveGroupCarriers` on two carriers with a pinned connection body, reports the
# connection's own `acceptedLoopId?`, the handler's first-step thread, the thread the awaited receive that
# completed the request line resumed on and the thread the awaited `PinnedConn.send` resumed on, and occupies
# the accepting carrier's own LIFO slot with a chain that keeps that carrier off the shared inject. The chain
# is built from public executor operations only; it changes no production behavior. RV1 runs two tasks, one
# per carrier's LIFO slot: carrier 0 registers a `RawCell` waiter, runs `VM.sleep` through `VM.runAsync` on a
# fake clock, and reads `Task.Cancel.isSet`; carrier 1 fires the stored fake-clock action once `runAsync` has
# parked and sets the token, and the machine's resume resolves the `RawCell` twice. RV6 runs in-process on the
# public executor driver: it stages one marker only in worker 0's pinned lane, calls public
# `Sched.Executor.takeReport` and `Sched.Executor.take`, and reports each staged marker with the returned item
# and — for the report — the decision's source name.
#
# RV2, RV3 and RV4 run the same temporary caller against the pinned group route: RV2 exercises the raw
# receive completion on the pinned connection across four sequential requests, RV3 the raw deadline armed
# after the read submission is admitted, and RV4 an awaited receive overlapping generic work stolen from the
# owning worker's ring. RV7 starts two carriers and a same-process loopback listener/connection on worker 1's
# loop, then runs eight public raw receive/send rounds whose callbacks capture fresh RawCell/IO.Ref objects
# created on worker 0; it prints carriers, per-round and peer wire records, a summary and done.
#
# Exit: 0 when the selected scenario's records hold; 1 when its own assertion fails; 2 on a setup error
# (build, run, watchdog, connection, an absent/repeated/malformed record).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_RAW_VM_MULTI_CARRIER_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_RAW_VM_MULTI_CARRIER_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  RV1 | RV2 | RV3 | RV4 | RV5 | RV6 | RV7) ;;
  *)
    printf 'setup error: usage: %s RV1|RV2|RV3|RV4|RV5|RV6|RV7\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'raw-vm-multi-carrier-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'raw-vm-multi-carrier-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Multi.lean ]] || setup_error "LeanIn/Runtime/Multi.lean is absent"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

driver=""
helper_pid=""
client_pid=""

cleanup_helper() {
  if [ -n "$client_pid" ] && kill -0 "$client_pid" 2>/dev/null; then
    kill "$client_pid" 2>/dev/null || true
    wait "$client_pid" 2>/dev/null || true
  fi
  client_pid=""
  if [ -n "$helper_pid" ] && kill -0 "$helper_pid" 2>/dev/null; then
    kill "$helper_pid" 2>/dev/null || true
    wait "$helper_pid" 2>/dev/null || true
  fi
  helper_pid=""
}
trap 'cleanup_helper; rm -rf "$tmp"' EXIT

helper_source() {
  cat >"$tmp/RawVmMultiCarrier.lean" <<'LEAN'
module

import LeanIn

open LeanIn

/-- A one-shot event: a flag under a lock and a condition variable to park on. A signal sets the flag
and wakes every waiter under the lock the waiter re-checks it under, so no signal is missed. -/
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

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def natText (n : Option Nat) : String :=
  match n with
  | some v => toString v
  | none   => "none"

/-- Lower-case hexadecimal of every byte, with no separators. This is the record's unambiguous rendering of
the exact bytes: the length is recorded separately, and no trimming, decoding or newline folding happens. -/
private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

/-- **The owner's lane kept live.** One carrier step drives that carrier's own native loop once, refreshes
its LIFO allowance, and — unless stopped — puts a successor in its own LIFO slot. The slot is owner-made
and never stolen, so the carrier takes the successor before the shared inject every time, which is what
keeps this carrier off shared work while the other carrier remains free to take it. -/
private partial def chainStep (e : Sched.Executor LeanIn.Task.Item 256) (stop : IO.Ref Bool)
    (cancel : LeanIn.Task.Cancel) : LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (Runtime.Io.driveOnce true)
  let _ ← LeanIn.Task.Async.ofIO (e.tickFor 0)
  let done ← LeanIn.Task.Async.ofIO (stop.get)
  unless done do
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (chainStep e stop cancel) (fun _ _ => pure ()))
    let _ ← LeanIn.Task.Async.ofIO (e.spawnInto 0 item)
  pure ()

private def queueChain (e : Sched.Executor LeanIn.Task.Item 256) (stop : IO.Ref Bool) : IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (Runtime.fired cancel e (chainStep e stop cancel) (fun _ _ => pure ()))
  e.spawnInto 0 item

LEAN
  # Emit only the selected caller.
  case "$scenario" in
    RV1)
      cat >>"$tmp/RawVmMultiCarrier.lean" <<'LEAN'

private def runRawCell : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let records ← Std.Mutex.new ([] : List String)
  let record (line : String) : IO Unit :=
    records.atomically do modify (fun xs => xs ++ [line])
  let cell ← Runtime.RawCell.new
  let timerFire ← Std.Mutex.new (none : Option (IO Unit))
  -- A fake clock: `now` is a constant, `schedule` is inert, and `scheduleCancel` only stores the fire. The
  -- fire is invoked by carrier 1, never by a live clock, so the machine's completion has a known thread.
  let fakeClock : Runtime.Clock :=
    { now := pure 0
      sleep := fun _ => LeanIn.Task.Async.ofIO (pure ())
      schedule := fun _ _ _ => pure ()
      scheduleCancel := fun _d _ fire _ => do
        timerFire.atomically do set (some fire)
        return (pure ())
      swept := false }
  let machine : Runtime.VM Nat := do
    Runtime.VM.sleep fakeClock (Std.Time.Millisecond.Offset.ofNat 1)
    return 7
  let waiterRegistered ← Event.new
  let rawResolved ← Event.new
  let machineParked ← Event.new
  let cancelSet ← Event.new
  let done ← Event.new
  let cancel ← LeanIn.Task.Cancel.new
  -- Carrier 0: register the raw waiter, park the machine, then read the token. Every phase begins at a
  -- barrier, so the records are ordered even though the two carriers run concurrently.
  let task0 : LeanIn.Task.Async Unit := do
    let tid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (record s!"rv1|stage=start|worker=0|tid={tid}")
    -- Register the raw waiter before the machine can complete. The callback runs on the resolving thread
    -- and resolves the cell it waits on. The cell already holds its first value, so that extra resolve is
    -- ignored; a callback invoked while the cell's lock was still held would deadlock here and the caller
    -- would time out, which is the completion control, not an assertion.
    let _ ← LeanIn.Task.Async.ofIO
      (Runtime.RawCell.await cell (fun v => do
        let rid ← IO.getTID
        record s!"rv1|stage=waiterResume|value={v}|tid={rid}"
        Runtime.RawCell.resolve cell 33
        record "rv1|stage=selfResolve|result=returned"))
    let waiterTid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (record s!"rv1|stage=waiter|tid={waiterTid}")
    let _ ← LeanIn.Task.Async.ofIO (Event.signal waiterRegistered)
    -- The machine's resume resolves the raw cell, so the cell is completed by the VM on the firing carrier,
    -- after `runAsync` has returned with the sleep parked.
    let _ ← LeanIn.Task.Async.ofIO
      (Runtime.VM.runAsync machine (fun v => do
        let resolverTid ← IO.getTID
        record s!"rv1|stage=completion|value={v}|tid={resolverTid}"
        Runtime.RawCell.resolve cell 11
        Runtime.RawCell.resolve cell 22
        record s!"rv1|stage=resolver|tid={resolverTid}"))
    let sleepStartTid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (record s!"rv1|stage=sleepStart|tid={sleepStartTid}")
    let _ ← LeanIn.Task.Async.ofIO (Event.signal machineParked)
    let _ ← LeanIn.Task.Async.ofIO (Event.wait rawResolved)
    let _ ← LeanIn.Task.Async.ofIO
      (Runtime.RawCell.await cell (fun v => do
        let rid ← IO.getTID
        record s!"rv1|stage=late|value={v}|tid={rid}"))
    let _ ← LeanIn.Task.Async.ofIO (Event.wait cancelSet)
    let set ← LeanIn.Task.Async.ofIO (LeanIn.Task.Cancel.isSet cancel : IO Bool)
    let readerTid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (record s!"rv1|stage=cancelRead|set={set}|tid={readerTid}")
    let _ ← LeanIn.Task.Async.ofIO (Event.signal done)
    pure ()
  -- Carrier 1: fire the stored fake-clock action once the machine is parked, then set the token and wake
  -- the waiting reader. The machine's resume resolves the raw cell and runs the waiter here.
  let task1 : LeanIn.Task.Async Unit := do
    let tid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (record s!"rv1|stage=start|worker=1|tid={tid}")
    let _ ← LeanIn.Task.Async.ofIO (Event.wait waiterRegistered)
    let _ ← LeanIn.Task.Async.ofIO (Event.wait machineParked)
    let fire? ← LeanIn.Task.Async.ofIO (timerFire.atomically do pure (← get))
    let fire ← LeanIn.Task.Async.ofIO
      (match fire? with
       | some fire => pure fire
       | none => throw (IO.userError "rv1: the fake clock stored no fire action")
       : IO (IO Unit))
    let fireTid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (record s!"rv1|stage=fire|tid={fireTid}")
    let _ ← LeanIn.Task.Async.ofIO fire
    let _ ← LeanIn.Task.Async.ofIO (Event.signal rawResolved)
    let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Cancel.set cancel : IO Unit)
    let setterTid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (record s!"rv1|stage=cancelSet|tid={setterTid}")
    let _ ← LeanIn.Task.Async.ofIO (Event.signal cancelSet)
    pure ()
  let queue (worker : Nat) (a : LeanIn.Task.Async Unit) : IO Unit := do
    let c ← LeanIn.Task.Cancel.new
    let item := LeanIn.Task.Item.ofIndexed (some c)
      (Runtime.fired c e a (fun _ _ => pure ()))
    e.spawnInto worker item
  queue 0 task0
  queue 1 task1
  let c ← Runtime.startCarriers e 2
  Event.wait done
  c.stop
  LeanIn.Runtime.Io.wakeCarrierLoops
  c.join
  let lines ← records.atomically do pure (← get)
  for line in lines do say line
  say "rv1|done=1"
  LeanIn.Runtime.Io.stop
  return 0
LEAN
      ;;
    RV2)
      cat >>"$tmp/RawVmMultiCarrier.lean" <<'LEAN'

/-- Run one `IO` action on the pinned connection's owner and return its result, through the public
`PinnedConn.awaitLeaf` seam. -/
private def ownerIO {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- What one raw request-line read produced: the completed line or the bytes seen before end of stream. -/
private inductive RawRecvLine where
  | line (data : ByteArray)
  | eof (partialBytes : ByteArray)
  deriving Nonempty

/-- Read one request line on a pinned connection through the public raw receive: successive raw chunks are
accumulated until the line delimiter `\n` arrives. The public raw receive promises only up to the requested
bytes, so one chunk is not a complete request. -/
private partial def rawRecvLine (pc : Runtime.PinnedConn) (acc : ByteArray) :
    Runtime.Pinned RawRecvLine := do
  match ← Runtime.PinnedConn.recvOnDeliverRoute pc 256 with
  | none => pure (RawRecvLine.eof acc)
  | some chunk =>
      let acc := acc ++ chunk
      if acc.toList.any (fun b => b == 0x0A) then pure (RawRecvLine.line acc)
      else rawRecvLine pc acc

/-- The pinned raw handler. Each body step records the connection's accepted loop, the handler's first-step
thread, the thread the raw completion resumed on and the exact bytes read, then echoes the same bytes through an
awaited send. -/
private def pinnedRawBody (stop : IO.Ref Bool) (records : Std.Mutex (List String)) :
    Runtime.PinnedConn → Runtime.Pinned Unit :=
  fun pc => do
    let accepted? ← Runtime.PinnedConn.acceptedLoopId? pc
    let accepted := natText accepted?
    let firstTid ← ownerIO pc IO.getTID
    let outcome ← rawRecvLine pc ByteArray.empty
    let data := match outcome with
      | RawRecvLine.line bytes => bytes
      | RawRecvLine.eof bytes => bytes
    let readTid ← ownerIO pc IO.getTID
    ownerIO pc (records.atomically do
      modify (fun xs => xs ++ [s!"rv|mode=read|acceptedLoop={accepted}|firstStepTid={firstTid}|readResumeTid={readTid}|receivedHex={hexBytes data}|receivedLen={data.size}|sendHex={hexBytes data}|sendLen={data.size}"]))
    Runtime.PinnedConn.send pc data
    ownerIO pc (stop.set true)

/-- The pinned group caller for RV2: two carriers, four connections, and the worker-0 LIFO chain that keeps
the accepting carrier off the shared inject. -/
private def runRawGroup : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let stop ← IO.mkRef false
  let records ← Std.Mutex.new ([] : List String)
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let groupOk ← IO.mkRef false
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := pinnedRawBody stop records
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 4) true
        announce body
      match outcome with
      | .ok () =>
          groupOk.set true
          say "rv|group=ok"
      | .error err => say s!"rv|group=error|{toString err}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← match ← addrCell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  queueChain e stop
  say s!"rv|ready={addr}"
  let outcome ← IO.wait server
  match outcome with
  | .error err =>
      say s!"rv|serverError|{toString err}"
  | .ok () => pure ()
  let lines ← records.atomically do pure (← get)
  for line in lines do say line
  let ok ← groupOk.get
  say "rv|done=1"
  return if ok then 0 else 2
LEAN
      ;;
    RV3)
      cat >>"$tmp/RawVmMultiCarrier.lean" <<'LEAN'

/-- Run one `IO` action on the pinned connection's owner and return its result, through the public
`PinnedConn.awaitLeaf` seam. -/
private def ownerIO {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- The pinned timeout handler. The fake schedule stores the runtime's fire action and signals `armed`; because
the public operation arms the deadline only after the read submission was admitted, `armed` implies the read is
already submitted. The body records the connection's accepted loop, the handler's first-step thread, the thread
the expiry resumed on, the firing thread read from the caller's cell and the timeout outcome, then answers
`timeout\n`. -/
private def pinnedTimeoutBody
    (stop : IO.Ref Bool) (records : Std.Mutex (List String))
    (fireCell : Std.Mutex (Option (IO Unit)))
    (fireTidCell : Std.Mutex (Option UInt64))
    (armed : Event) :
    Runtime.PinnedConn → Runtime.Pinned Unit :=
  fun pc => do
    let accepted? ← Runtime.PinnedConn.acceptedLoopId? pc
    let accepted := natText accepted?
    let firstTid ← ownerIO pc IO.getTID
    let fakeSchedule : Std.Time.Millisecond.Offset → LeanIn.Task.Cancel → IO Unit → IO Unit :=
      fun _ _ fire => do
        fireCell.atomically do set (some fire)
        Event.signal armed
    let timeoutResult ← Runtime.PinnedConn.recvTimeoutAfterSubmit pc fakeSchedule
      (Std.Time.Millisecond.Offset.ofNat 1) 256
    let timeoutTid ← ownerIO pc IO.getTID
    let outcome := match timeoutResult with
      | none => "timeout"
      | some none => "eof"
      | some (some _) => "read"
    let fireTid? ← ownerIO pc (fireTidCell.atomically do pure (← get))
    let fireTid := match fireTid? with
      | some t => toString t
      | none => "none"
    let reply : ByteArray := "timeout\n".toUTF8
    Runtime.PinnedConn.send pc reply
    ownerIO pc (records.atomically do
      modify (fun xs => xs ++ [s!"rv|mode=timeout|acceptedLoop={accepted}|firstStepTid={firstTid}|timeoutResumeTid={timeoutTid}|fireTid={fireTid}|outcome={outcome}|sendHex={hexBytes reply}|sendLen={reply.size}"]))
    ownerIO pc (stop.set true)

/-- The pinned group caller for RV3: two carriers, one connection, the worker-0 LIFO chain, and the caller's own
thread firing the stored fake-clock action once `armed` is signalled. -/
private def runTimeoutGroup : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let stop ← IO.mkRef false
  let records ← Std.Mutex.new ([] : List String)
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let armed ← Event.new
  let fireCell ← Std.Mutex.new (none : Option (IO Unit))
  let fireTidCell ← Std.Mutex.new (none : Option UInt64)
  let groupOk ← IO.mkRef false
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit :=
    pinnedTimeoutBody stop records fireCell fireTidCell armed
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
        announce body
      match outcome with
      | .ok () =>
          groupOk.set true
          say "rv|group=ok"
      | .error err => say s!"rv|group=error|{toString err}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← match ← addrCell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  queueChain e stop
  say s!"rv|ready={addr}"
  Event.wait armed
  let fireTid ← IO.getTID
  fireTidCell.atomically do set (some fireTid)
  let fire? ← fireCell.atomically do pure (← get)
  match fire? with
  | some fire => fire
  | none => throw (IO.userError "rv3: the fake schedule stored no fire action")
  let outcome ← IO.wait server
  match outcome with
  | .error err =>
      say s!"rv|serverError|{toString err}"
  | .ok () => pure ()
  let lines ← records.atomically do pure (← get)
  for line in lines do say line
  let ok ← groupOk.get
  say "rv|done=1"
  return if ok then 0 else 2
LEAN
      ;;
    RV4)
      cat >>"$tmp/RawVmMultiCarrier.lean" <<'LEAN'

/-- Run one `IO` action on the pinned connection's owner and return its result, through the public
`PinnedConn.awaitLeaf` seam. -/
private def ownerIO {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- **The owner's lane kept live, successor first.** One carrier step drives that carrier's own native loop once,
refreshes its LIFO allowance, and — unless stopped — puts a successor in its own LIFO slot at the start of the
step. The slot is owner-made and never stolen, so the carrier takes the slot before the shared inject every time
while the successor is already in place when a suspended continuation resumes on the owner. -/
private partial def chainStepStart (e : Sched.Executor LeanIn.Task.Item 256) (stop : IO.Ref Bool)
    (cancel : LeanIn.Task.Cancel) : LeanIn.Task.Async Unit := do
  let done ← LeanIn.Task.Async.ofIO (stop.get)
  unless done do
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (chainStepStart e stop cancel) (fun _ _ => pure ()))
    let _ ← LeanIn.Task.Async.ofIO (e.spawnInto 0 item)
  let _ ← LeanIn.Task.Async.ofIO (Runtime.Io.driveOnce true)
  let _ ← LeanIn.Task.Async.ofIO (e.tickFor 0)
  pure ()

private def queueChainStart (e : Sched.Executor LeanIn.Task.Item 256) (stop : IO.Ref Bool) : IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (Runtime.fired cancel e (chainStepStart e stop cancel) (fun _ _ => pure ()))
  e.spawnInto 0 item

/-- The pinned overlap handler. The first step records the accepted loop and its own thread; the registration
acknowledgement signals `readArmed`; after the awaited read completes it records the thread and bytes, releases
the parked generic task through the public channel operation, and parks on an acknowledgement through
`awaitLeaf`'s deferred resume. On the acknowledgement it reads the generic task's recorded threads, echoes the
received bytes through an awaited send, records the full overlap record, and stops the chain. -/
private def pinnedStealBody
    (stop : IO.Ref Bool)
    (records : Std.Mutex (List String))
    (gate : LeanIn.Task.Sync.Channel Unit)
    (readArmed : Event)
    (resumeCell : Std.Mutex (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit)))
    (genericStartCell : Std.Mutex (Option UInt64))
    (genericWorkCell : Std.Mutex (Option UInt64))
    (fallbackPush : LeanIn.Task.Item → BaseIO Unit) :
    Runtime.PinnedConn → Runtime.Pinned Unit :=
  fun pc => do
    let accepted? ← Runtime.PinnedConn.acceptedLoopId? pc
    let accepted := natText accepted?
    let firstTid ← ownerIO pc IO.getTID
    let recvOpt ← Runtime.PinnedConn.recvOnRegistered pc 256 (Event.signal readArmed)
    let data := match recvOpt with
      | some bytes => bytes
      | none => ByteArray.empty
    let recvTid ← ownerIO pc IO.getTID
    let ack ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      resumeCell.atomically do set (some resume)
      let _ ← LeanIn.Task.Sync.Channel.trySend gate () fallbackPush
      pure ())
    match ack with
    | .value () => pure ()
    | .error e => throw e
    | .abort e => throw e
    let genStart? ← ownerIO pc (genericStartCell.atomically do pure (← get))
    let genWork? ← ownerIO pc (genericWorkCell.atomically do pure (← get))
    let genStart := match genStart? with
      | some t => toString t
      | none => "none"
    let genWork := match genWork? with
      | some t => toString t
      | none => "none"
    let _ ← Runtime.PinnedConn.send pc data
    let sendTid ← ownerIO pc IO.getTID
    ownerIO pc (records.atomically do
      modify (fun xs => xs ++ [s!"rv|mode=steal|acceptedLoop={accepted}|firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex={hexBytes data}|receivedLen={data.size}|sendResumeTid={sendTid}|sendHex={hexBytes data}|sendLen={data.size}|genericStartTid={genStart}|genericWorkTid={genWork}"]))
    ownerIO pc (stop.set true)

/-- The pinned group caller for RV4: two carriers, one connection, a worker-0 chain whose successor is placed at
the start of each step, one generic ring item submitted into worker 0's ordinary ring after `readArmed`, and the
external `rv|send=1` grant emitted only after `readArmed` and `genericParked`. -/
private def runStealGroup : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let stop ← IO.mkRef false
  let records ← Std.Mutex.new ([] : List String)
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let readArmed ← Event.new
  let genericParked ← Event.new
  let gate ← LeanIn.Task.Sync.Channel.new Unit 1
  let resumeCell ← Std.Mutex.new
    (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let genericStartCell ← Std.Mutex.new (none : Option UInt64)
  let genericWorkCell ← Std.Mutex.new (none : Option UInt64)
  let groupOk ← IO.mkRef false
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let fallbackPush : LeanIn.Task.Item → BaseIO Unit :=
    fun it => e.submitLocal 1 (LeanIn.Task.Item.sendable it)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit :=
    pinnedStealBody stop records gate readArmed resumeCell genericStartCell genericWorkCell
      fallbackPush
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
        announce body
      match outcome with
      | .ok () =>
          groupOk.set true
          say "rv|group=ok"
      | .error err => say s!"rv|group=error|{toString err}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← match ← addrCell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  queueChainStart e stop
  say s!"rv|ready={addr}"
  Event.wait readArmed
  let genericTask : LeanIn.Task.Async Unit := do
    let startTid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (genericStartCell.atomically do set (some startTid))
    let parkGate : LeanIn.Task.Async (LeanIn.Task.Sync.RecvResult Unit) :=
      ⟨fun k ctx => do
        (LeanIn.Task.Sync.Channel.recv gate).step k ctx
        Event.signal genericParked⟩
    match ← parkGate with
    | .value () => pure ()
    | _ => pure ()
    let workTid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (genericWorkCell.atomically do set (some workTid))
    let resume? ← LeanIn.Task.Async.ofIO (resumeCell.atomically do pure (← get))
    match resume? with
    | some resume => LeanIn.Task.Async.ofIO (resume (.value ()))
    | none => pure ()
  let cancel ← LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (Runtime.fired cancel e genericTask (fun _ _ => pure ()))
  e.submitInto 0 item
  Event.wait genericParked
  say "rv|send=1"
  let outcome ← IO.wait server
  match outcome with
  | .error err =>
      say s!"rv|serverError|{toString err}"
  | .ok () => pure ()
  let lines ← records.atomically do pure (← get)
  for line in lines do say line
  let ok ← groupOk.get
  say "rv|done=1"
  return if ok then 0 else 2
LEAN
      ;;
    RV5)
      cat >>"$tmp/RawVmMultiCarrier.lean" <<'LEAN'

/-- Run one `IO` action on the pinned connection's owner and return its result, through the public
`PinnedConn.awaitLeaf` seam. -/
private def ownerIO {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- What one request-line read produced: the completed line, an end of stream before the line delimiter, or a
transport error. `eof` keeps the partial bytes, so a truncated request is never mistaken for a complete one.
`Nonempty` is derived so that `recvLine`, a `partial` definition, has the nonempty witness its return type
needs. -/
private inductive RecvLine where
  | line (data : ByteArray)
  | eof (partialBytes : ByteArray)
  | failed
  deriving Nonempty

/-- Read one request line on a pinned connection: successive public `PinnedConn.recv` chunks are accumulated
until the line delimiter `\n` arrives. The public receive promises only up to the requested bytes, so one
chunk is not a complete request. -/
private partial def recvLine (pc : Runtime.PinnedConn) (acc : ByteArray) : Runtime.Pinned RecvLine := do
  match ← Runtime.Pinned.handle
      (show Runtime.Pinned (Option (Option ByteArray)) from do
        let r ← Runtime.PinnedConn.recv pc 256
        pure (some r))
      (fun _ => pure none) with
  | none => pure RecvLine.failed
  | some none => pure (RecvLine.eof acc)
  | some (some chunk) =>
      let acc := acc ++ chunk
      if acc.toList.any (fun b => b == 0x0A) then pure (RecvLine.line acc)
      else recvLine pc acc

/-- The pinned awaited handler. Its first step records the connection's accepted loop. Successive
`PinnedConn.recv` chunks are accumulated until the request line's `\n`, and the continuation of the read that
completed the line records the thread it resumed on; the `PinnedConn.send` continuation records the thread the
write resumed on and that the same bytes were echoed. The handler echoes exactly the completed request line,
so the peer reads its request back and then the close that ends its stream. An end of stream before the
delimiter is recorded as an incomplete request and is never echoed. -/
private def pinnedAwaitedBody (stop : IO.Ref Bool) (records : Std.Mutex (List String)) :
    Runtime.PinnedConn → Runtime.Pinned Unit :=
  fun pc => do
    let accepted? ← Runtime.PinnedConn.acceptedLoopId? pc
    let accepted := natText accepted?
    let firstTid ← ownerIO pc IO.getTID
    let record (fields : String) : Runtime.Pinned Unit :=
      ownerIO pc (records.atomically do
        modify (fun xs => xs ++ [s!"rv|mode=easync|acceptedLoop={accepted}|{fields}"]))
    let outcome ← recvLine pc ByteArray.empty
    let recvTid ← ownerIO pc IO.getTID
    match outcome with
    | RecvLine.failed =>
        record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex=|receivedLen=0|sendResumeTid=0|sendHex=|sendLen=0|recvStatus=error"
        ownerIO pc (stop.set true)
    | RecvLine.eof partialBytes =>
        record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex={hexBytes partialBytes}|receivedLen={partialBytes.size}|sendResumeTid=0|sendHex=|sendLen=0|recvStatus=eof"
        ownerIO pc (stop.set true)
    | RecvLine.line data =>
        let sendOk ← Runtime.Pinned.handle
          (show Runtime.Pinned Bool from do
            Runtime.PinnedConn.send pc data
            pure true)
          (fun _ => pure false)
        let sendTid ← ownerIO pc IO.getTID
        let status := if sendOk then "|sendStatus=ok" else "|sendStatus=error"
        record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex={hexBytes data}|receivedLen={data.size}|sendResumeTid={sendTid}|sendHex={hexBytes data}|sendLen={data.size}{status}"
        ownerIO pc (stop.set true)

/-- The pinned group caller for RV5: two carriers, one fallback connection, and the worker-0 LIFO chain that
keeps the accepting carrier off the shared inject. -/
private def runPinnedGroup (count : Nat) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let stop ← IO.mkRef false
  let records ← Std.Mutex.new ([] : List String)
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let groupOk ← IO.mkRef false
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := pinnedAwaitedBody stop records
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some count) true
        announce body
      match outcome with
      | .ok () =>
          groupOk.set true
          say "rv|group=ok"
      | .error err => say s!"rv|group=error|{toString err}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← match ← addrCell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  queueChain e stop
  say s!"rv|ready={addr}"
  let outcome ← IO.wait server
  match outcome with
  | .error err =>
      say s!"rv|serverError|{toString err}"
  | .ok () => pure ()
  let lines ← records.atomically do pure (← get)
  for line in lines do say line
  let ok ← groupOk.get
  say "rv|done=1"
  return if ok then 0 else 2
LEAN
      ;;
    RV7)
      cat >>"$tmp/RawVmMultiCarrier.lean" <<'LEAN'

private structure RV7Acc where
  round            : Nat := 0
  createTid        : Nat := 0
  recvCallbackTid  : Nat := 0
  sendCallbackTid  : Nat := 0
  recvStatus       : String := "none"
  recvHex          : String := ""
  recvLen          : Nat := 0
  sendStatus       : String := "none"
  sendHex          : String := ""
  sendLen          : Nat := 0
  recvCellValue    : Nat := 0
  recvRefValue     : Nat := 0
  sendCellValue    : Nat := 0
  sendRefValue     : Nat := 0
  peerSentHex      : String := ""
  peerSentLen      : Nat := 0
  peerReplyHex     : String := ""
  peerReplyLen     : Nat := 0
  peerEof          : Nat := 0
  recvDone         : Bool := false
  sendDone         : Bool := false
  peerSendDone     : Bool := false
  peerRecvDone     : Bool := false
deriving Inhabited

private def rv7AllDone (a : RV7Acc) : Bool :=
  a.recvDone && a.sendDone && a.peerSendDone && a.peerRecvDone

private def rv7Note (acc : Std.Mutex RV7Acc) (roundDone : Event)
    (f : RV7Acc → RV7Acc) : IO Unit := do
  let all ← acc.atomically do
    let a := f (← get)
    set a
    pure (rv7AllDone a)
  if all then Event.signal roundDone

private structure RV7Actors where
  tid0 : Option Nat := none
  tid1 : Option Nat := none
deriving Inhabited

private def rv7ActorNote (actors : Std.Mutex RV7Actors) (ready : Event)
    (which : Nat) (tid : Nat) : IO Unit := do
  let both ← actors.atomically do
    let a ← get
    let a' := if which == 0 then { a with tid0 := some tid } else { a with tid1 := some tid }
    set a'
    pure (a'.tid0.isSome && a'.tid1.isSome)
  if both then Event.signal ready

private structure RV7Setup where
  listener : Option Runtime.Listener := none
  server   : Option Runtime.Conn := none
  client   : Option Runtime.Conn := none
  error    : Option String := none
deriving Inhabited

private def rv7SetupUpdate (setup : Std.Mutex RV7Setup) (setupDone : Event)
    (f : RV7Setup → RV7Setup) : IO Unit := do
  let ready ← setup.atomically do
    let s := f (← get)
    set s
    pure (s.error.isSome || (s.server.isSome && s.client.isSome))
  if ready then Event.signal setupDone

private def rv7DistinctCount (xs : List Nat) : Nat :=
  let rec go (xs : List Nat) (seen : List Nat) (n : Nat) : Nat :=
    match xs with
    | [] => n
    | x :: rest => if seen.contains x then go rest seen n else go rest (x :: seen) (n + 1)
  go xs [] 0

/-- **Keep carrier 1's loop owner active.** One carrier step on worker 1 drives that carrier's own native loop
once, refreshes its LIFO allowance and, unless stopped, puts a successor in its own LIFO slot. It is built from
public executor and loop operations only; keeping worker 1 running means the two loopback connections on its
loop are always polled while worker 0 blocks on the round's synchronization gates, with no live clock. -/
private partial def rv7PumpStep (e : Sched.Executor LeanIn.Task.Item 256) (stop : IO.Ref Bool)
    (cancel : LeanIn.Task.Cancel) : LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (Runtime.Io.driveOnce true)
  let _ ← LeanIn.Task.Async.ofIO (e.tickFor 1)
  let done ← LeanIn.Task.Async.ofIO (stop.get)
  unless done do
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (rv7PumpStep e stop cancel) (fun _ _ => pure ()))
    let _ ← LeanIn.Task.Async.ofIO (e.spawnInto 1 item)
  pure ()

private def queuePump (e : Sched.Executor LeanIn.Task.Item 256) (stop : IO.Ref Bool) : IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (Runtime.fired cancel e (rv7PumpStep e stop cancel) (fun _ _ => pure ()))
  e.spawnInto 1 item

/-- **One rounded raw round.** The creating step runs on carrier 0 and allocates a fresh `RawCell Nat`
and `IO.Ref Nat` for each callback; both raw submissions target connections living on carrier 1's loop, so
each callback runs on carrier 1's loop thread with the captured objects from carrier 0. The callbacks record
their bytes, resolved cell/ref values and thread ids into the round cell; the creating step submits receive,
peer receive and peer send first, waits for the receive callback, submits the echo send, then waits for every
callback before printing the parsed round and client lines. -/
private partial def rv7RoundsGo (serverConn clientConn : Runtime.Conn) (rounds : Nat) (i : Nat)
    (crossRef : IO.Ref Nat) (tidsRef : IO.Ref (List Nat)) : IO Unit := do
  if i >= rounds then pure () else do
    let createTid := (← IO.getTID).toNat
    let expectedVal := i + 1
    let requestText := s!"rawstress-{i}\n"
    let request := requestText.toUTF8
    let recvCell ← Runtime.RawCell.new
    let recvRef ← IO.mkRef (0 : Nat)
    let sendCell ← Runtime.RawCell.new
    let sendRef ← IO.mkRef (0 : Nat)
    let acc ← Std.Mutex.new ({} : RV7Acc)
    acc.atomically do
      let a := (← get)
      set { a with round := i, createTid := createTid }
    let recvDoneEv ← Event.new
    let roundDoneEv ← Event.new
    let recvCb : Except IO.Error (Option ByteArray) → IO Unit := fun r => do
      let tid := (← IO.getTID).toNat
      let (status, data) := match r with
        | .ok (some b) => ("ok", b)
        | .ok none     => ("error", ByteArray.empty)
        | .error _     => ("error", ByteArray.empty)
      Runtime.RawCell.resolve recvCell expectedVal
      recvRef.set expectedVal
      Runtime.RawCell.await recvCell (fun cellV => do
        let refV ← recvRef.get
        rv7Note acc roundDoneEv (fun a => { a with
          recvCallbackTid := tid, recvStatus := status,
          recvHex := hexBytes data, recvLen := data.size,
          recvCellValue := cellV, recvRefValue := refV, recvDone := true })
        Event.signal recvDoneEv)
    let sendCb : Except IO.Error Unit → IO Unit := fun r => do
      let tid := (← IO.getTID).toNat
      let status := match r with | .ok () => "ok" | .error _ => "error"
      Runtime.RawCell.resolve sendCell expectedVal
      sendRef.set expectedVal
      Runtime.RawCell.await sendCell (fun cellV => do
        let refV ← sendRef.get
        rv7Note acc roundDoneEv (fun a => { a with
          sendCallbackTid := tid, sendStatus := status,
          sendHex := hexBytes request, sendLen := request.size,
          sendCellValue := cellV, sendRefValue := refV, sendDone := true }))
    let peerSendCb : Except IO.Error Unit → IO Unit := fun r => do
      let ok := match r with | .ok () => true | .error _ => false
      rv7Note acc roundDoneEv (fun a => { a with
        peerSentHex := if ok then hexBytes request else "",
        peerSentLen := if ok then request.size else 0,
        peerSendDone := true })
    let peerRecvCb : Except IO.Error (Option ByteArray) → IO Unit := fun r => do
      let (eof, data) := match r with
        | .ok (some b) => (0, b)
        | .ok none     => (1, ByteArray.empty)
        | .error _     => (0, ByteArray.empty)
      rv7Note acc roundDoneEv (fun a => { a with
        peerReplyHex := hexBytes data, peerReplyLen := data.size,
        peerEof := eof, peerRecvDone := true })
    Runtime.Io.recvRaw serverConn 64 recvCb
    Runtime.Io.recvRaw clientConn 64 peerRecvCb
    Runtime.Io.sendRaw clientConn request peerSendCb
    Event.wait recvDoneEv
    Runtime.Io.sendRaw serverConn request sendCb
    Event.wait roundDoneEv
    let a ← acc.atomically do pure (← get)
    say (s!"rv|mode=rawstress|round={a.round}|createTid={a.createTid}" ++
      s!"|recvCallbackTid={a.recvCallbackTid}|sendCallbackTid={a.sendCallbackTid}" ++
      s!"|recvStatus={a.recvStatus}|recvHex={a.recvHex}|recvLen={a.recvLen}" ++
      s!"|sendStatus={a.sendStatus}|sendHex={a.sendHex}|sendLen={a.sendLen}" ++
      s!"|recvCellValue={a.recvCellValue}|recvRefValue={a.recvRefValue}" ++
      s!"|sendCellValue={a.sendCellValue}|sendRefValue={a.sendRefValue}")
    say (s!"client|i={a.round}|sentHex={a.peerSentHex}|sentLen={a.peerSentLen}" ++
      s!"|replyHex={a.peerReplyHex}|replyLen={a.peerReplyLen}|eof={a.peerEof}")
    let cross ← crossRef.get
    if a.createTid != a.recvCallbackTid || a.createTid != a.sendCallbackTid then
      crossRef.set (cross + 1)
    let tids ← tidsRef.get
    tidsRef.set (a.createTid :: a.recvCallbackTid :: a.sendCallbackTid :: tids)
    rv7RoundsGo serverConn clientConn rounds (i + 1) crossRef tidsRef

private def rv7Rounds (serverConn clientConn : Runtime.Conn) (rounds : Nat)
    (allDone : Event) : IO Unit := do
  let crossRef ← IO.mkRef (0 : Nat)
  let tidsRef ← IO.mkRef ([] : List Nat)
  rv7RoundsGo serverConn clientConn rounds 0 crossRef tidsRef
  let cross ← crossRef.get
  let tids ← tidsRef.get
  let distinct := rv7DistinctCount tids
  say s!"rv|mode=rawstress|summary|rounds={rounds}|crossCarrierRounds={cross}|distinctCarrierTids={distinct}"
  Event.signal allDone

/-- **The two-carrier raw recv/send stress caller.** Two carriers are started with
`Runtime.startCarriers`; worker 1 binds a loopback listener on its own loop and connects a same-process
loopback peer, while worker 0's creating step allocates each round's fresh `RawCell`/`IO.Ref` objects and
submits the public raw operations against the two carrier-1 connections. No live clock is read and no
external service or network is reached. -/
private def runRawStress : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let actors ← Std.Mutex.new ({} : RV7Actors)
  let actorsReady ← Event.new
  let setup ← Std.Mutex.new ({} : RV7Setup)
  let setupDone ← Event.new
  let pumpStop ← IO.mkRef false
  let setupTask : LeanIn.Task.Async Unit := do
    let tid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (rv7ActorNote actors actorsReady 1 tid.toNat)
    let bindRes ← LeanIn.Task.Async.ofIO
      (try
        let l ← Runtime.Listener.bind (Runtime.loopback 0)
        pure (Except.ok l : Except IO.Error Runtime.Listener)
      catch err => pure (Except.error err : Except IO.Error Runtime.Listener))
    match bindRes with
    | .error err =>
        LeanIn.Task.Async.ofIO (rv7SetupUpdate setup setupDone
          (fun s => { s with error := some s!"bind: {err}" }))
    | .ok l =>
        let _ ← LeanIn.Task.Async.ofIO (rv7SetupUpdate setup setupDone
          (fun s => { s with listener := some l }))
        let addr ← LeanIn.Task.Async.ofIO (Runtime.Listener.sockName l)
        let acceptResume : Except IO.Error Runtime.Conn → IO Unit := fun r => do
          match r with
          | .ok c => rv7SetupUpdate setup setupDone (fun s => { s with server := some c })
          | .error err => rv7SetupUpdate setup setupDone (fun s => { s with error := some s!"accept: {err}" })
        let push : LeanIn.Task.Item → BaseIO Unit := fun it => e.pushPinnedRaw 1 it
        let acceptRes ← LeanIn.Task.Async.ofIO
          (try
            Runtime.Io.acceptRaw l push acceptResume
            pure (none : Option String)
          catch err => pure (some s!"accept-submit: {err}"))
        match acceptRes with
        | some msg =>
            LeanIn.Task.Async.ofIO (rv7SetupUpdate setup setupDone
              (fun s => { s with error := some msg }))
        | none =>
            let cr ← Runtime.Io.connect addr 10000
            match cr with
            | .ok c =>
                LeanIn.Task.Async.ofIO (rv7SetupUpdate setup setupDone
                  (fun s => { s with client := some c }))
            | .error err =>
                LeanIn.Task.Async.ofIO (rv7SetupUpdate setup setupDone
                  (fun s => { s with error := some s!"connect: {err}" }))
  let worker0TidTask : LeanIn.Task.Async Unit := do
    let tid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO (rv7ActorNote actors actorsReady 0 tid.toNat)
    pure ()
  let queue (worker : Nat) (a : LeanIn.Task.Async Unit) : IO Unit := do
    let c ← LeanIn.Task.Cancel.new
    let item := LeanIn.Task.Item.ofIndexed (some c)
      (Runtime.fired c e a (fun _ _ => pure ()))
    e.spawnInto worker item
  queue 0 worker0TidTask
  queue 1 setupTask
  let carriers ← Runtime.startCarriers e 2
  Event.wait actorsReady
  Event.wait setupDone
  let s ← setup.atomically do pure (← get)
  let a ← actors.atomically do pure (← get)
  match s.error, s.server, s.client, a.tid0, a.tid1 with
  | none, some serverConn, some clientConn, some t0, some t1 => do
      say s!"rv|mode=rawstress|carriers|worker0Tid={t0}|worker1Tid={t1}"
      queuePump e pumpStop
      let finished ← Event.new
      let errRef ← IO.mkRef (none : Option String)
      let item := LeanIn.Task.Item.ofAction (do
        try
          rv7Rounds serverConn clientConn 8 finished
        catch err =>
          errRef.set (some (toString err))
          Event.signal finished)
      e.pushPinnedRaw 0 item
      Event.wait finished
      match ← errRef.get with
      | some msg =>
          IO.eprintln s!"rv7 setup: {msg}"
          pumpStop.set true
          carriers.stop
          carriers.join
          return 2
      | none =>
          pumpStop.set true
          carriers.stop
          carriers.join
          say "rv|done=1"
          Runtime.Io.stop
          return 0
  | _, _, _, _, _ => do
      IO.eprintln "rv7 setup: listener or loopback connection was not established"
      carriers.stop
      carriers.join
      return 2
LEAN
      ;;
  esac
  # The RV6 caller is emitted only for RV6. Its pinned-lane staging uses the public driver operations the
  # RV1 and RV5 callers do not need.
  if [ "$scenario" = RV6 ]; then
    cat >>"$tmp/RawVmMultiCarrier.lean" <<'LEAN'

/-- A staged item as a record field: an absent result is rendered, not rejected, so the report's shape
check can read the take's own outcome. -/
private def itemText : Option Nat → String
  | some x => toString x
  | none   => "<none>"

/-- The take decision's source name as text. The fixed tree adds a constructor this caller does not name,
so the record reads the decision's rendered name and keeps only its last component: the same bytes compile
against both shapes, and `.pinned` is the fixed tree's name for the worker's pinned lane. -/
private def servedTag (s : Sched.Served) : String :=
  let raw := reprStr s
  "." ++ (raw.splitOn ".").foldl (fun _ part => part) raw

/-- **The public worker-0 take and report on a pinned-only lane.** Each marker is staged only in worker 0's
pinned lane; the pool, the LIFO slot and the shared inject stay empty. The records carry the staged marker,
the returned item and — for the report — the decision's source name, so the driver's two public operations
are observed on one lane each. -/
private def runTakeReport : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  e.pushPinnedRaw 0 701
  let report ← e.takeReport
  say s!"rv6|takeReport|inputMarker=701|returnedItem={itemText report.item}|reportedSource={servedTag report.served}"
  e.pushPinnedRaw 0 702
  let taken ← e.take
  say s!"rv6|take|inputMarker=702|returnedItem={itemText taken}"
  say "rv6|done=1"
  LeanIn.Runtime.Io.stop
  return 0
LEAN
  fi
  {
    cat <<'LEAN'

public def main (args : List String) : IO UInt32 := do
  match args with
LEAN
    case "$scenario" in
      RV1) printf '  | "RV1" :: _ => runRawCell\n' ;;
      RV2) printf '  | "RV2" :: _ => runRawGroup\n' ;;
      RV3) printf '  | "RV3" :: _ => runTimeoutGroup\n' ;;
      RV4) printf '  | "RV4" :: _ => runStealGroup\n' ;;
      RV5) printf '  | "RV5" :: _ => runPinnedGroup 1\n' ;;
      RV6) printf '  | "RV6" :: _ => runTakeReport\n' ;;
      RV7) printf '  | "RV7" :: _ => runRawStress\n' ;;
    esac
    cat <<'LEAN'
  | _ =>
      say "rv|usage=RV1|RV2|RV3|RV4|RV5|RV6|RV7"
      return 2
LEAN
  } >>"$tmp/RawVmMultiCarrier.lean"
}

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  helper_source
  bounded_build lake env lean --stdin -c "$tmp/RawVmMultiCarrier.c" \
    <"$tmp/RawVmMultiCarrier.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/RawVmMultiCarrier.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/rawVmMultiCarrier" "$tmp/RawVmMultiCarrier.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/rawVmMultiCarrier" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/rawVmMultiCarrier"
}

wait_for_line() {
  local file="$1" pattern="$2" pid="$3" attempt
  for attempt in $(seq 1 1200); do
    if grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

client_run() {
  local port="$1" count="$2" out="$3" mode="${4:-rv5}" grant="${5:-}"
  if ! timeout 120 python3 - "$port" "$count" "$mode" "$grant" >"$out" 2>&1 <<'PY'
import os
import socket
import sys
import time

port = int(sys.argv[1])
count = int(sys.argv[2])
mode = sys.argv[3]
grant = sys.argv[4]

def emit(i, sent, reply, eof):
    print("client|i=%d|sentHex=%s|sentLen=%d|replyHex=%s|replyLen=%d|eof=%d"
          % (i, sent.hex(), len(sent), reply.hex(), len(reply), eof))

for i in range(1, count + 1):
    sock = socket.create_connection(("127.0.0.1", port), timeout=30)
    try:
        if mode == "rv3":
            # RV3's client sends nothing and reads the server's reply through EOF.
            reply = b""
            eof = 0
            while True:
                chunk = sock.recv(4096)
                if not chunk:
                    eof = 1
                    break
                reply += chunk
            emit(i, b"", reply, eof)
        elif mode == "rv4":
            # RV4's client waits for the caller's external send grant before sending its request.
            if not grant:
                raise RuntimeError("rv4: the caller supplied no grant file path")
            deadline = time.monotonic() + 60.0
            while not os.path.exists(grant):
                if time.monotonic() > deadline:
                    raise RuntimeError("rv4: the send grant was absent at client timeout: %s" % grant)
                time.sleep(0.01)
            payload = ("rv-%d\n" % i).encode()
            sock.sendall(payload)
            reply = b""
            eof = 0
            while True:
                chunk = sock.recv(4096)
                if not chunk:
                    eof = 1
                    break
                reply += chunk
            emit(i, payload, reply, eof)
        elif mode == "rv2":
            payload = ("rv-%d\n" % i).encode()
            sock.sendall(payload)
            # RV2's client reads exactly the known echo length and closes its own socket, so eof=0
            # records that no server close was observed and the run makes no server-EOF claim.
            need = len(payload)
            reply = b""
            while len(reply) < need:
                chunk = sock.recv(need - len(reply))
                if not chunk:
                    break
                reply += chunk
            emit(i, payload, reply, 0)
        else:
            payload = ("rv-%d\n" % i).encode()
            sock.sendall(payload)
            # RV5 reads every byte until the server closes, so its reply and eof cover the whole wire
            # response rather than a line prefix. An early close or a trailing read is visible in the
            # printed length and hex.
            reply = b""
            eof = 0
            while True:
                chunk = sock.recv(4096)
                if not chunk:
                    eof = 1
                    break
                reply += chunk
            emit(i, payload, reply, eof)
    finally:
        sock.close()
PY
  then
    setup_error "the loopback client did not run" "$(tail -n 20 "$out")"
  fi
}

# is_hex <text> — a non-empty, even-length string of lower-case hexadecimal digits.
is_hex() {
  case "$1" in
    '' | *[!0-9a-f]*) return 1 ;;
  esac
  [ $(( ${#1} % 2 )) -eq 0 ]
}

# group_record_fields <record> <mode> — parse one connection record's named fields into GR_ACCEPTED,
# GR_FIRST, GR_RESUME, GR_SEND, GR_FIRE, GR_GEN_START, GR_GEN_WORK, GR_RECV_HEX, GR_RECV_LEN,
# GR_SEND_HEX, GR_SEND_LEN, GR_SEND_STATUS and GR_OUTCOME. The byte fields are lower-case hex with a
# separate decimal length; a missing, non-numeric, non-hex, inconsistent-length or wrong-mode field is a
# malformed record, as is an awaited send status outside the closed `ok`/`error` vocabulary.
group_record_fields() {
  local line="$1" mode="$2" value
  case "$line" in
    "rv|mode="*) ;;
    *) return 1 ;;
  esac
  [ "$(field "$line" mode)" = "$mode" ] || return 1
  GR_ACCEPTED="$(field "$line" acceptedLoop)"
  GR_FIRST="$(field "$line" firstStepTid)"
  GR_SEND=""
  GR_FIRE=""
  GR_GEN_START=""
  GR_GEN_WORK=""
  GR_RECV_HEX=""
  GR_RECV_LEN=""
  GR_SEND_HEX=""
  GR_SEND_LEN=""
  GR_SEND_STATUS=""
  GR_OUTCOME=""
  if [ "$mode" = "read" ]; then
    GR_RESUME="$(field "$line" readResumeTid)"
  elif [ "$mode" = "timeout" ]; then
    GR_RESUME="$(field "$line" timeoutResumeTid)"
    GR_FIRE="$(field "$line" fireTid)"
    GR_OUTCOME="$(field "$line" outcome)"
    [ -n "$GR_OUTCOME" ] || return 1
  else
    GR_RESUME="$(field "$line" recvResumeTid)"
    GR_SEND="$(field "$line" sendResumeTid)"
    if [ "$mode" = "easync" ]; then
      GR_SEND_STATUS="$(field "$line" sendStatus)"
      case "$GR_SEND_STATUS" in
        ok | error) ;;
        *) return 1 ;;
      esac
    fi
    if [ "$mode" = "steal" ]; then
      GR_GEN_START="$(field "$line" genericStartTid)"
      GR_GEN_WORK="$(field "$line" genericWorkTid)"
    fi
  fi
  if [ "$mode" != "timeout" ]; then
    GR_RECV_HEX="$(field "$line" receivedHex)"
    GR_RECV_LEN="$(field "$line" receivedLen)"
    is_hex "$GR_RECV_HEX" || return 1
    is_nat "$GR_RECV_LEN" || return 1
    [ $(( ${#GR_RECV_HEX} / 2 )) -eq "$GR_RECV_LEN" ] || return 1
  fi
  GR_SEND_HEX="$(field "$line" sendHex)"
  GR_SEND_LEN="$(field "$line" sendLen)"
  is_hex "$GR_SEND_HEX" || return 1
  is_nat "$GR_SEND_LEN" || return 1
  [ $(( ${#GR_SEND_HEX} / 2 )) -eq "$GR_SEND_LEN" ] || return 1
  for value in "$GR_ACCEPTED" "$GR_FIRST" "$GR_RESUME"; do
    is_nat "$value" || return 1
  done
  if [ "$mode" = "timeout" ]; then
    is_nat "$GR_FIRE" || return 1
  fi
  if [ "$mode" = "easync" ] || [ "$mode" = "steal" ]; then
    is_nat "$GR_SEND" || return 1
  fi
  if [ "$mode" = "steal" ]; then
    is_nat "$GR_GEN_START" || return 1
    is_nat "$GR_GEN_WORK" || return 1
  fi
  return 0
}

# group_timeout_outcome_ok <record> — RV3's deferred outcome predicate: the timeout record reports the
# expiry. It is not part of the shape parser, so the resume and fire relations are asserted first.
group_timeout_outcome_ok() {
  [ "$(field "$1" outcome)" = "timeout" ]
}

# group_send_status_ok <record> — RV5's awaited-send predicate. The shape parser accepts the closed
# `ok`/`error` vocabulary structurally; the scenario's own assertion requires the write to have completed.
group_send_status_ok() {
  [ "$(field "$1" sendStatus)" = "ok" ]
}

# exchange_expect <index> — derive the exact request bytes from the same expression the client uses, so
# the fixture cannot disagree with the client by retyping a value. Sets EX_REQUEST_HEX and EX_REQUEST_LEN.
exchange_expect() {
  EX_REQUEST_HEX="$(printf 'rv-%s\n' "$1" | od -An -v -tx1 | tr -d ' \n')"
  EX_REQUEST_LEN="$(printf 'rv-%s\n' "$1" | wc -c | tr -d ' ')"
  [ -n "$EX_REQUEST_HEX" ] && is_nat "$EX_REQUEST_LEN"
}

# timeout_reply_expect — derive RV3's exact eight-byte reply from the same expression the handler sends,
# so the fixture cannot disagree with the handler by retyping a value. Sets EX_REPLY_HEX and EX_REPLY_LEN.
timeout_reply_expect() {
  EX_REPLY_HEX="$(printf 'timeout\n' | od -An -v -tx1 | tr -d ' \n')"
  EX_REPLY_LEN="$(printf 'timeout\n' | wc -c | tr -d ' ')"
  [ -n "$EX_REPLY_HEX" ] && is_nat "$EX_REPLY_LEN"
}

# bind_exchange <record> <client-line> <expected-hex> <expected-len> [eof-outcome] — one parsed
# per-request observation binding the handler's record to the client's raw wire observation: the exact
# request bytes, the actual payload passed to send, and the reply bytes the client read. With eof-outcome
# 1 (the default) the client read through the server's close and eof=1 is an outcome; RV2 passes 0 because
# its client stops at the exact echo and closes, so it makes no claim about a server EOF or about trailing
# bytes. A wrong non-empty reply is the scenario's assertion; a reply that never arrived is a setup error.
bind_exchange() {
  local record="$1" client="$2" expected_hex="$3" expected_len="$4" eof_outcome="${5:-1}"
  local recv_hex recv_len send_hex send_len sent_hex sent_len reply_hex reply_len eof value
  [ -n "$record" ] && [ -n "$client" ] ||
    setup_error "a request has no record or no client exchange" "record: ${record:-<absent>}"
  recv_hex="$(field "$record" receivedHex)"
  recv_len="$(field "$record" receivedLen)"
  send_hex="$(field "$record" sendHex)"
  send_len="$(field "$record" sendLen)"
  sent_hex="$(field "$client" sentHex)"
  sent_len="$(field "$client" sentLen)"
  reply_hex="$(field "$client" replyHex)"
  reply_len="$(field "$client" replyLen)"
  eof="$(field "$client" eof)"
  for value in "$recv_len" "$send_len" "$sent_len" "$reply_len" "$eof"; do
    is_nat "$value" ||
      setup_error "a byte count or EOF field is not decimal" "record: $record" "client: $client"
  done
  [ "$recv_hex" = "$expected_hex" ] ||
    assertion_failed "the handler received different bytes than the client sent" \
      "expected: $expected_hex" "receivedHex: $recv_hex" "record: $record"
  [ "$recv_len" = "$expected_len" ] ||
    assertion_failed "the handler received a different byte count than the client sent" \
      "expected: $expected_len" "receivedLen: $recv_len" "record: $record"
  [ "$send_hex" = "$expected_hex" ] ||
    assertion_failed "the handler's send payload is not the exact request bytes" \
      "expected: $expected_hex" "sendHex: $send_hex" "record: $record"
  [ "$send_len" = "$expected_len" ] ||
    assertion_failed "the handler's send payload has a different byte count than the request" \
      "expected: $expected_len" "sendLen: $send_len" "record: $record"
  [ "$sent_hex" = "$expected_hex" ] ||
    assertion_failed "the client's captured request bytes differ from the expected request" \
      "expected: $expected_hex" "sentHex: $sent_hex" "client: $client"
  [ "$sent_len" = "$expected_len" ] ||
    assertion_failed "the client's captured request has the wrong byte count" \
      "expected: $expected_len" "sentLen: $sent_len" "client: $client"
  [ -n "$reply_hex" ] && [ "$reply_len" -ne 0 ] ||
    setup_error "the client observed no reply bytes" "client: $client"
  case "$eof_outcome" in
    1)
      [ "$eof" = "1" ] ||
        assertion_failed "the reply was not followed by EOF" "eof: $eof" "client: $client"
      ;;
    0) ;;
    *) setup_error "bind_exchange received an invalid EOF outcome" "eof-outcome: $eof_outcome" ;;
  esac
  [ "$reply_hex" = "$send_hex" ] ||
    assertion_failed "the bytes on the wire differ from the handler's send payload" \
      "sendHex: $send_hex" "replyHex: $reply_hex" "client: $client"
  [ "$reply_len" = "$send_len" ] ||
    assertion_failed "the wire reply has a different byte count than the handler sent" \
      "sendLen: $send_len" "replyLen: $reply_len" "client: $client"
  [ "$reply_hex" = "$expected_hex" ] ||
    assertion_failed "the reply is not the exact request bytes including the newline" \
      "expected: $expected_hex" "replyHex: $reply_hex" "client: $client"
  [ "$reply_len" = "$expected_len" ] ||
    assertion_failed "the reply has a different byte count than the request" \
      "expected: $expected_len" "replyLen: $reply_len" "client: $client"
}

# rv7_hex_len_ok <hex> <len> — true when <hex> decodes to exactly <len> bytes. Lower-case even-length
# hexadecimal with no separators; an empty hex is accepted only for length zero.
rv7_hex_len_ok() {
  local hex="$1" len="$2"
  is_nat "$len" || return 1
  if [ -n "$hex" ]; then
    is_hex "$hex" || return 1
  else
    [ "$len" -eq 0 ] || return 1
  fi
  [ $(( ${#hex} / 2 )) -eq "$len" ]
}

# rv7_round_fields <line> — parse one RV7 round record by name into RV7_* fields. The record must carry
# exactly the declared fields in order, with numeric thread/value fields, closed statuses and hex lengths
# consistent with their byte counts.
rv7_round_fields() {
  local line="$1" i key
  local -a toks keys
  IFS='|' read -r -a toks <<< "$line"
  [ "${#toks[@]}" -eq 16 ] || return 1
  [ "${toks[0]}" = "rv" ] || return 1
  [ "${toks[1]}" = "mode=rawstress" ] || return 1
  keys=(round createTid recvCallbackTid sendCallbackTid recvStatus recvHex recvLen \
    sendStatus sendHex sendLen recvCellValue recvRefValue sendCellValue sendRefValue)
  for i in "${!keys[@]}"; do
    key="${keys[$i]}"
    case "${toks[$((i + 2))]}" in
      "$key="?*) : ;;
      *) return 1 ;;
    esac
  done
  RV7_ROUND="$(field "$line" round)"
  RV7_CREATE_TID="$(field "$line" createTid)"
  RV7_RECV_TID="$(field "$line" recvCallbackTid)"
  RV7_SEND_TID="$(field "$line" sendCallbackTid)"
  RV7_RECV_STATUS="$(field "$line" recvStatus)"
  RV7_RECV_HEX="$(field "$line" recvHex)"
  RV7_RECV_LEN="$(field "$line" recvLen)"
  RV7_SEND_STATUS="$(field "$line" sendStatus)"
  RV7_SEND_HEX="$(field "$line" sendHex)"
  RV7_SEND_LEN="$(field "$line" sendLen)"
  RV7_RECV_CELL="$(field "$line" recvCellValue)"
  RV7_RECV_REF="$(field "$line" recvRefValue)"
  RV7_SEND_CELL="$(field "$line" sendCellValue)"
  RV7_SEND_REF="$(field "$line" sendRefValue)"
  for key in "$RV7_ROUND" "$RV7_CREATE_TID" "$RV7_RECV_TID" "$RV7_SEND_TID" \
      "$RV7_RECV_LEN" "$RV7_SEND_LEN" "$RV7_RECV_CELL" "$RV7_RECV_REF" \
      "$RV7_SEND_CELL" "$RV7_SEND_REF"; do
    is_nat "$key" || return 1
  done
  case "$RV7_RECV_STATUS" in ok | error) ;; *) return 1 ;; esac
  case "$RV7_SEND_STATUS" in ok | error) ;; *) return 1 ;; esac
  rv7_hex_len_ok "$RV7_RECV_HEX" "$RV7_RECV_LEN" || return 1
  rv7_hex_len_ok "$RV7_SEND_HEX" "$RV7_SEND_LEN" || return 1
  return 0
}

# rv7_summary_fields <line> — parse the one summary record into RV7_SUMMARY_*.
rv7_summary_fields() {
  local line="$1"
  local -a toks
  IFS='|' read -r -a toks <<< "$line"
  [ "${#toks[@]}" -eq 6 ] || return 1
  [ "${toks[0]}" = "rv" ] || return 1
  [ "${toks[1]}" = "mode=rawstress" ] || return 1
  [ "${toks[2]}" = "summary" ] || return 1
  case "${toks[3]}" in rounds=?*) ;; *) return 1 ;; esac
  case "${toks[4]}" in crossCarrierRounds=?*) ;; *) return 1 ;; esac
  case "${toks[5]}" in distinctCarrierTids=?*) ;; *) return 1 ;; esac
  RV7_SUMMARY_ROUNDS="$(field "$line" rounds)"
  RV7_SUMMARY_CROSS="$(field "$line" crossCarrierRounds)"
  RV7_SUMMARY_DISTINCT="$(field "$line" distinctCarrierTids)"
  for key in "$RV7_SUMMARY_ROUNDS" "$RV7_SUMMARY_CROSS" "$RV7_SUMMARY_DISTINCT"; do
    is_nat "$key" || return 1
  done
  return 0
}

# rv7_carriers_fields <line> — parse the two carrier thread ids into RV7_W0_TID/RV7_W1_TID.
rv7_carriers_fields() {
  local line="$1"
  local -a toks
  IFS='|' read -r -a toks <<< "$line"
  [ "${#toks[@]}" -eq 5 ] || return 1
  [ "${toks[0]}" = "rv" ] || return 1
  [ "${toks[1]}" = "mode=rawstress" ] || return 1
  [ "${toks[2]}" = "carriers" ] || return 1
  case "${toks[3]}" in worker0Tid=?*) ;; *) return 1 ;; esac
  case "${toks[4]}" in worker1Tid=?*) ;; *) return 1 ;; esac
  RV7_W0_TID="$(field "$line" worker0Tid)"
  RV7_W1_TID="$(field "$line" worker1Tid)"
  is_nat "$RV7_W0_TID" || return 1
  is_nat "$RV7_W1_TID" || return 1
  return 0
}

# rv7_client_fields <line> — parse one client wire observation into RV7_CLIENT_*.
rv7_client_fields() {
  local line="$1" key
  local -a toks
  IFS='|' read -r -a toks <<< "$line"
  [ "${#toks[@]}" -eq 7 ] || return 1
  [ "${toks[0]}" = "client" ] || return 1
  local keys=(i sentHex sentLen replyHex replyLen eof)
  local i
  for i in "${!keys[@]}"; do
    key="${keys[$i]}"
    case "${toks[$((i + 1))]}" in
      "$key="?*) : ;;
      *) return 1 ;;
    esac
  done
  RV7_CLIENT_I="$(field "$line" i)"
  RV7_CLIENT_SENT_HEX="$(field "$line" sentHex)"
  RV7_CLIENT_SENT_LEN="$(field "$line" sentLen)"
  RV7_CLIENT_REPLY_HEX="$(field "$line" replyHex)"
  RV7_CLIENT_REPLY_LEN="$(field "$line" replyLen)"
  RV7_CLIENT_EOF="$(field "$line" eof)"
  is_nat "$RV7_CLIENT_I" || return 1
  is_nat "$RV7_CLIENT_SENT_LEN" || return 1
  is_nat "$RV7_CLIENT_REPLY_LEN" || return 1
  case "$RV7_CLIENT_EOF" in 0 | 1) ;; *) return 1 ;; esac
  rv7_hex_len_ok "$RV7_CLIENT_SENT_HEX" "$RV7_CLIENT_SENT_LEN" || return 1
  rv7_hex_len_ok "$RV7_CLIENT_REPLY_HEX" "$RV7_CLIENT_REPLY_LEN" || return 1
  return 0
}

# rv7_request_expect <round> — derive the exact request bytes from the same expression the caller uses.
# Sets RV7_REQ_HEX and RV7_REQ_LEN.
rv7_request_expect() {
  RV7_REQ_HEX="$(printf 'rawstress-%s\n' "$1" | od -An -v -tx1 | tr -d ' \n')"
  RV7_REQ_LEN="$(printf 'rawstress-%s\n' "$1" | wc -c | tr -d ' ')"
  [ -n "$RV7_REQ_HEX" ] && is_nat "$RV7_REQ_LEN"
}

# rv7_parser_control — the RV7 shape parsers on well-formed records and near misses that must be rejected.
rv7_parser_control() {
  local round_valid='rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1'
  local client_valid='client|i=0|sentHex=7261777374726573732d300a|sentLen=12|replyHex=7261777374726573732d300a|replyLen=12|eof=0'
  local summary_valid='rv|mode=rawstress|summary|rounds=8|crossCarrierRounds=8|distinctCarrierTids=2'
  local carriers_valid='rv|mode=rawstress|carriers|worker0Tid=10|worker1Tid=20'
  rv7_round_fields "$round_valid" ||
    setup_error "the RV7 round parser rejected a well-formed record"
  rv7_round_fields 'rv|mode=rawstress|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted a record with no round number"
  rv7_round_fields 'rv|mode=rawstress|round=0|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted a record with no creating thread id"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=x|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted a non-numeric receive callback thread"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=partial|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted an unknown receive status"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=zz|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted a non-hex received payload"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=11|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted an inconsistent received length"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=x|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted a non-numeric sent length"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=zz|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted a non-hex sent payload"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=x|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted a non-numeric cell value"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvHex=7261777374726573732d300a|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1|extra=1' &&
    setup_error "the RV7 round parser accepted an extra field"
  rv7_round_fields 'rv|mode=rawstress|round=0|createTid=10|recvCallbackTid=20|sendCallbackTid=20|recvStatus=ok|recvStatus=ok|recvLen=12|sendStatus=ok|sendHex=7261777374726573732d300a|sendLen=12|recvCellValue=1|recvRefValue=1|sendCellValue=1|sendRefValue=1' &&
    setup_error "the RV7 round parser accepted a repeated field"
  rv7_client_fields "$client_valid" ||
    setup_error "the RV7 client parser rejected a well-formed record"
  rv7_client_fields 'client|i=0|sentHex=zz|sentLen=12|replyHex=7261777374726573732d300a|replyLen=12|eof=0' &&
    setup_error "the RV7 client parser accepted a non-hex sent payload"
  rv7_client_fields 'client|i=0|sentHex=7261777374726573732d300a|sentLen=12|replyHex=7261777374726573732d300a|replyLen=11|eof=0' &&
    setup_error "the RV7 client parser accepted an inconsistent reply length"
  rv7_client_fields 'client|i=0|sentHex=7261777374726573732d300a|sentLen=12|replyHex=7261777374726573732d300a|replyLen=12|eof=2' &&
    setup_error "the RV7 client parser accepted an unknown EOF value"
  rv7_client_fields 'client|i=x|sentHex=7261777374726573732d300a|sentLen=12|replyHex=7261777374726573732d300a|replyLen=12|eof=0' &&
    setup_error "the RV7 client parser accepted a non-numeric round"
  rv7_summary_fields "$summary_valid" ||
    setup_error "the RV7 summary parser rejected a well-formed record"
  rv7_summary_fields 'rv|mode=rawstress|summary|rounds=8|crossCarrierRounds=x|distinctCarrierTids=2' &&
    setup_error "the RV7 summary parser accepted a non-numeric cross-carrier count"
  rv7_summary_fields 'rv|mode=rawstress|summary|rounds=8|crossCarrierRounds=8' &&
    setup_error "the RV7 summary parser accepted a summary with no distinct carrier count"
  rv7_carriers_fields "$carriers_valid" ||
    setup_error "the RV7 carriers parser rejected a well-formed record"
  rv7_carriers_fields 'rv|mode=rawstress|carriers|worker0Tid=10' &&
    setup_error "the RV7 carriers parser accepted a record with one carrier thread id"
  rv7_carriers_fields 'rv|mode=rawstress|carriers|worker0Tid=10|worker1Tid=x' &&
    setup_error "the RV7 carriers parser accepted a non-numeric carrier thread id"
}

# group_parser_control — the same shape parser the scenario uses, on well-formed records and near misses.
group_parser_control() {
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|readResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=72762d310a|sendLen=5' read ||
    setup_error "the record parser rejected a well-formed read record"
  group_record_fields 'rv|mode=read|firstStepTid=10|readResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=72762d310a|sendLen=5' read &&
    setup_error "the record parser accepted a read record with no acceptedLoop"
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=72762d310a|sendLen=5' read &&
    setup_error "the record parser accepted a read record with no readResumeTid"
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|readResumeTid=10|receivedLen=5|sendHex=72762d310a|sendLen=5' read &&
    setup_error "the record parser accepted a read record with no received bytes"
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|readResumeTid=10|receivedHex=zz|receivedLen=5|sendHex=72762d310a|sendLen=5' read &&
    setup_error "the record parser accepted a non-hex received request"
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|readResumeTid=10|receivedHex=72762d310a|receivedLen=4|sendHex=72762d310a|sendLen=5' read &&
    setup_error "the record parser accepted an inconsistent received length"
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|readResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendLen=5' read &&
    setup_error "the record parser accepted a read record with no send payload"
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|readResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=72762d310a' read &&
    setup_error "the record parser accepted a read record with no send length"
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|readResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=zz|sendLen=5' read &&
    setup_error "the record parser accepted a non-hex send payload"
  group_record_fields 'rv|mode=read|acceptedLoop=10|firstStepTid=10|readResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=72762d310a|sendLen=x' read &&
    setup_error "the record parser accepted a non-numeric send length"
  group_record_fields 'rv|mode=read|acceptedLoop=x|firstStepTid=10|readResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=72762d310a|sendLen=5' read &&
    setup_error "the record parser accepted a non-numeric acceptedLoop"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=20|outcome=timeout|sendHex=74696d656f75740a|sendLen=8' timeout ||
    setup_error "the record parser rejected a well-formed timeout record"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|fireTid=20|outcome=timeout|sendHex=74696d656f75740a|sendLen=8' timeout &&
    setup_error "the record parser accepted a timeout record with no timeoutResumeTid"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|outcome=timeout|sendHex=74696d656f75740a|sendLen=8' timeout &&
    setup_error "the record parser accepted a timeout record with no fire thread"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=x|outcome=timeout|sendHex=74696d656f75740a|sendLen=8' timeout &&
    setup_error "the record parser accepted a non-numeric fire thread"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=20|sendHex=74696d656f75740a|sendLen=8' timeout &&
    setup_error "the record parser accepted a timeout record with no outcome"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=20|outcome=timeout|sendLen=8' timeout &&
    setup_error "the record parser accepted a timeout record with no send payload"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=20|outcome=timeout|sendHex=zz|sendLen=8' timeout &&
    setup_error "the record parser accepted a non-hex timeout reply"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=20|outcome=timeout|sendHex=74696d656f75740a' timeout &&
    setup_error "the record parser accepted a timeout record with no send length"
  group_record_fields 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=20|outcome=timeout|sendHex=74696d656f75740a|sendLen=x' timeout &&
    setup_error "the record parser accepted a non-numeric timeout send length"
  group_timeout_outcome_ok 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=20|outcome=timeout|sendHex=74696d656f75740a|sendLen=8' ||
    setup_error "the deferred outcome check rejected the timeout outcome"
  group_timeout_outcome_ok 'rv|mode=timeout|acceptedLoop=10|firstStepTid=10|timeoutResumeTid=10|fireTid=20|outcome=read|sendHex=74696d656f75740a|sendLen=8' &&
    setup_error "the deferred outcome check accepted a non-timeout outcome"
  group_record_fields \
    'rv|mode=steal|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|genericStartTid=20|genericWorkTid=20' \
    steal ||
    setup_error "the record parser rejected a well-formed overlap record"
  group_record_fields \
    'rv|mode=steal|acceptedLoop=10|firstStepTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|genericStartTid=20|genericWorkTid=20' \
    steal &&
    setup_error "the record parser accepted an overlap record with no recvResumeTid"
  group_record_fields \
    'rv|mode=steal|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|genericWorkTid=20' \
    steal &&
    setup_error "the record parser accepted an overlap record with no generic start thread"
  group_record_fields \
    'rv|mode=steal|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|genericStartTid=20|genericWorkTid=x' \
    steal &&
    setup_error "the record parser accepted a non-numeric generic work thread"
  group_record_fields \
    'rv|mode=steal|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|genericStartTid=20|genericWorkTid=20' \
    steal &&
    setup_error "the record parser accepted an overlap record with no received bytes"
  group_record_fields \
    'rv|mode=steal|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendLen=5|genericStartTid=20|genericWorkTid=20' \
    steal &&
    setup_error "the record parser accepted an overlap record with no send payload"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|sendStatus=ok' \
    easync ||
    setup_error "the record parser rejected a well-formed awaited record"
  group_send_status_ok \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|sendStatus=ok' ||
    setup_error "the awaited-send check rejected a completed send"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|sendStatus=error' \
    easync ||
    setup_error "the record parser rejected a well-formed failed-send record"
  group_send_status_ok \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|sendStatus=error' &&
    setup_error "the awaited-send check accepted a failed send"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|sendStatus=ok' easync &&
    setup_error "the record parser accepted an awaited record with no recvResumeTid"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=72762d310a|sendLen=5|sendStatus=ok' easync &&
    setup_error "the record parser accepted an awaited record with no sendResumeTid"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendLen=5|sendStatus=ok' easync &&
    setup_error "the record parser accepted an awaited record with no send payload"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|sendStatus=ok' easync &&
    setup_error "the record parser accepted an awaited record with no received bytes"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=x|sendHex=72762d310a|sendLen=5|sendStatus=ok' \
    easync &&
    setup_error "the record parser accepted a non-numeric sendResumeTid"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5' easync &&
    setup_error "the record parser accepted an awaited record with no send status"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5|sendStatus=partial' \
    easync &&
    setup_error "the record parser accepted an awaited record with an unknown send status"
}

parse_group_records() {
  local log="$1" expected_mode="$2" expected_count="$3"
  local line mode accepted first resume send fire genStart genWork received count=0
  local -a loops=()
  GROUP_RECORDS=()
  while IFS= read -r line; do
    case "$line" in
      "rv|mode="*) ;;
      *) continue ;;
    esac
    mode="$(field "$line" mode)"
    [ "$mode" = "$expected_mode" ] || continue
    count=$((count + 1))
    GROUP_RECORDS+=("$line")
    group_record_fields "$line" "$expected_mode" ||
      assertion_failed "a connection record is malformed or carries a non-decimal field" "record: $line"
    accepted="$GR_ACCEPTED"
    first="$GR_FIRST"
    resume="$GR_RESUME"
    send="$GR_SEND"
    fire="$GR_FIRE"
    genStart="$GR_GEN_START"
    genWork="$GR_GEN_WORK"
    if [ "$expected_mode" = "timeout" ]; then
      [ "$resume" = "$accepted" ] ||
        assertion_failed "a timeout continuation did not resume on its connection's accepted loop" \
          "record: $line" "acceptedLoop=$accepted timeoutResumeTid=$resume"
      [ "$fire" != "$accepted" ] ||
        assertion_failed "the fake clock fired on the accepted connection's loop" \
          "record: $line" "acceptedLoop=$accepted fireTid=$fire"
    elif [ "$expected_mode" = "steal" ]; then
      [ "$genStart" != "$accepted" ] ||
        assertion_failed "the generic ring item ran on the connection's accepted loop" \
          "record: $line" "acceptedLoop=$accepted genericStartTid=$genStart"
      [ "$resume" = "$accepted" ] ||
        assertion_failed "an awaited receive did not resume on its connection's accepted loop" \
          "record: $line" "acceptedLoop=$accepted recvResumeTid=$resume"
    elif [ "$expected_mode" = "easync" ]; then
      [ "$resume" = "$accepted" ] ||
        assertion_failed "an awaited receive did not resume on its connection's accepted loop" \
          "record: $line" "acceptedLoop=$accepted recvResumeTid=$resume"
    else
      [ "$resume" = "$accepted" ] ||
        assertion_failed "a raw completion did not resume on its connection's accepted loop" \
          "record: $line" "acceptedLoop=$accepted resumeTid=$resume"
    fi
    # The timeout scenario checks the client's exact reply between this record's outcome and the
    # handler's first step, so its case asserts the first-step relation after the exchange.
    if [ "$expected_mode" != "timeout" ]; then
      [ "$first" = "$accepted" ] ||
        assertion_failed "a handler's first step did not run on its connection's accepted loop" \
          "record: $line" "acceptedLoop=$accepted firstStepTid=$first"
    fi
    if [ "$expected_mode" = "easync" ] || [ "$expected_mode" = "steal" ]; then
      [ "$send" = "$accepted" ] ||
        assertion_failed "an awaited send did not resume on its connection's accepted loop" \
          "record: $line" "acceptedLoop=$accepted sendResumeTid=$send"
    fi
    if [ "$expected_mode" = "steal" ]; then
      [ "$genWork" != "$accepted" ] ||
        assertion_failed "the generic work step ran on the connection's accepted loop" \
          "record: $line" "acceptedLoop=$accepted genericWorkTid=$genWork"
    fi
    loops+=("$accepted")
  done <"$log"
  [ "$count" -eq "$expected_count" ] ||
    assertion_failed "expected $expected_count records, found $count" "helper output: $log"
  if [ "$expected_mode" = "timeout" ]; then
    group_timeout_outcome_ok "${GROUP_RECORDS[0]}" ||
      assertion_failed "a timeout record's outcome is not the expiry" \
        "record: ${GROUP_RECORDS[0]}" "outcome=$(field "${GROUP_RECORDS[0]}" outcome)"
  fi
  PARSED_LOOPS=("${loops[@]}")
}

case "$scenario" in
RV1)
  build_driver
  log="$tmp/rv1.log"
  : >"$log"
  timeout "$watchdog" "$driver" RV1 >"$log" 2>&1
  rc=$?
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  start0=""
  start1=""
  waiter=""
  resolver=""
  waiterResume=""
  self=""
  late=""
  sleepStart=""
  fire=""
  completion=""
  cancelSetLine=""
  cancelRead=""
  doneLine=""
  lineno=0
  waiterResume_lineno=0
  sleep_lineno=0
  fire_lineno=0
  completion_lineno=0
  set_lineno=0
  read_lineno=0
  while IFS= read -r line; do
    lineno=$((lineno + 1))
    case "$line" in
      "rv1|stage=start|worker=0|"*) start0="$line" ;;
      "rv1|stage=start|worker=1|"*) start1="$line" ;;
      "rv1|stage=waiter|"*) waiter="$line" ;;
      "rv1|stage=resolver|"*) resolver="$line" ;;
      "rv1|stage=waiterResume|"*)
        [ -z "$waiterResume" ] || assertion_failed "the raw waiter ran more than once" "$line"
        waiterResume="$line"
        waiterResume_lineno=$lineno
        ;;
      "rv1|stage=selfResolve|"*) self="$line" ;;
      "rv1|stage=late|"*) late="$line" ;;
      "rv1|stage=sleepStart|"*) sleepStart="$line"; sleep_lineno=$lineno ;;
      "rv1|stage=fire|"*)
        [ -z "$fire" ] || assertion_failed "the fake clock fired more than once" "$line"
        fire="$line"
        fire_lineno=$lineno
        ;;
      "rv1|stage=completion|"*)
        [ -z "$completion" ] || assertion_failed "the machine completed more than once" "$line"
        completion="$line"
        completion_lineno=$lineno
        ;;
      "rv1|stage=cancelSet|"*) cancelSetLine="$line"; set_lineno=$lineno ;;
      "rv1|stage=cancelRead|"*) cancelRead="$line"; read_lineno=$lineno ;;
      "rv1|done=1") doneLine=1 ;;
      "rv1|"*) ;;
    esac
  done <"$log"
  [ -n "$start0" ] && [ -n "$start1" ] ||
    assertion_failed "both queued tasks did not report their start" "helper output: $log"
  is_nat "$(field "$start0" tid)" && is_nat "$(field "$start1" tid)" ||
    assertion_failed "a start record carries no decimal thread" "records: $start0 / $start1"
  [ "$(field "$start0" tid)" != "$(field "$start1" tid)" ] ||
    assertion_failed "the two queued tasks ran on one carrier" "tids: $(field "$start0" tid)"
  # RV1-O1: the raw cell is resolved on the other carrier, delivers its first value once, and keeps it.
  for name in waiter resolver; do
    value="$(eval "printf '%s' \"\$$name\"")"
    [ -n "$value" ] || assertion_failed "the $name record is absent" "helper output: $log"
    is_nat "$(field "$value" tid)" ||
      assertion_failed "the $name record carries no decimal thread" "record: $value"
  done
  [ "$(field "$waiter" tid)" = "$(field "$start0" tid)" ] ||
    assertion_failed "the raw waiter was not registered on the first carrier" "record: $waiter"
  [ "$(field "$resolver" tid)" = "$(field "$start1" tid)" ] ||
    assertion_failed "the raw cell was not resolved on the second carrier" "record: $resolver"
  [ "$(field "$waiter" tid)" != "$(field "$resolver" tid)" ] ||
    assertion_failed "the raw waiter and resolver ran on one carrier" \
      "waiter: $waiter" "resolver: $resolver"
  [ -n "$waiterResume" ] || assertion_failed "the raw cell delivered no waiter" "helper output: $log"
  is_nat "$(field "$waiterResume" tid)" ||
    assertion_failed "the waiter-resume record carries no decimal thread" "record: $waiterResume"
  [ "$(field "$waiterResume" tid)" = "$(field "$resolver" tid)" ] ||
    assertion_failed "the raw waiter did not resume on the resolving carrier" \
      "waiterResume: $waiterResume" "resolver: $resolver"
  [ "$(field "$waiterResume" value)" = "11" ] ||
    assertion_failed "the raw cell did not deliver its first value" "record: $waiterResume"
  [ -n "$late" ] || assertion_failed "the late raw waiter saw no value" "helper output: $log"
  [ "$(field "$late" value)" = "11" ] ||
    assertion_failed "a later raw waiter did not see the first value" "record: $late"
  # The callback-outside-lock branch is a completion control here, not an asserted outcome: a callback under
  # the cell's lock would hang and the caller would be killed, which is a setup error below.
  [ "$(field "$self" result)" = "returned" ] ||
    setup_error "the callback self-resolve completion control did not return" "$(tail -n 20 "$log")"
  # RV1-O2: the machine sleeps on carrier 0 and completes only on carrier 1's fire.
  [ -n "$sleepStart" ] || assertion_failed "the machine did not park on the fake clock" "helper output: $log"
  [ -n "$fire" ] || assertion_failed "the fake clock never fired" "helper output: $log"
  [ -n "$completion" ] || assertion_failed "the machine produced no completion" "helper output: $log"
  is_nat "$(field "$sleepStart" tid)" && is_nat "$(field "$fire" tid)" &&
    is_nat "$(field "$completion" tid)" ||
    assertion_failed "a sleep record carries no decimal thread" \
      "sleepStart: $sleepStart" "fire: $fire" "completion: $completion"
  [ "$(field "$sleepStart" tid)" = "$(field "$start0" tid)" ] ||
    assertion_failed "the machine did not start its sleep on the first carrier" "record: $sleepStart"
  [ "$(field "$sleepStart" tid)" != "$(field "$fire" tid)" ] ||
    assertion_failed "the fake clock fired on the sleeping carrier" "sleepStart: $sleepStart" "fire: $fire"
  [ "$(field "$fire" tid)" = "$(field "$start1" tid)" ] ||
    assertion_failed "the fake clock did not fire on the second carrier" "record: $fire"
  [ "$(field "$completion" tid)" = "$(field "$fire" tid)" ] ||
    assertion_failed "the machine's completion did not run on the firing carrier" \
      "fire: $fire" "completion: $completion"
  [ "$(field "$completion" value)" = "7" ] ||
    assertion_failed "the machine completed with the wrong value" "record: $completion"
  [ "$completion_lineno" -gt "$fire_lineno" ] ||
    assertion_failed "the machine completed before the fake clock fired" \
      "fire line: $fire_lineno" "completion line: $completion_lineno"
  [ "$completion_lineno" -gt "$sleep_lineno" ] ||
    assertion_failed "the machine completed before it was parked" \
      "sleepStart line: $sleep_lineno" "completion line: $completion_lineno"
  [ "$(field "$resolver" tid)" = "$(field "$fire" tid)" ] ||
    assertion_failed "the raw cell was not resolved on the firing carrier" \
      "resolver: $resolver" "fire: $fire"
  [ "$waiterResume_lineno" -gt "$fire_lineno" ] ||
    assertion_failed "the raw waiter resumed before the fake clock fired" \
      "fire line: $fire_lineno" "waiterResume line: $waiterResume_lineno"
  # RV1-O3: the token is set on the second carrier and read as set on the first, after the barrier.
  [ -n "$cancelSetLine" ] || assertion_failed "no setter recorded the cancellation" "helper output: $log"
  [ -n "$cancelRead" ] || assertion_failed "no reader recorded the cancellation" "helper output: $log"
  [ "$(field "$cancelRead" set)" = "true" ] ||
    assertion_failed "a cancellation set on one carrier was not observed on the other" "record: $cancelRead"
  [ "$(field "$cancelSetLine" tid)" = "$(field "$start1" tid)" ] ||
    assertion_failed "the cancellation setter was not the worker-1 task" "record: $cancelSetLine"
  [ "$(field "$cancelRead" tid)" = "$(field "$start0" tid)" ] ||
    assertion_failed "the cancellation reader was not the worker-0 task" "record: $cancelRead"
  [ "$(field "$cancelSetLine" tid)" != "$(field "$cancelRead" tid)" ] ||
    assertion_failed "the cancellation setter and reader were the same carrier" \
      "setter: $cancelSetLine" "reader: $cancelRead"
  [ "$read_lineno" -gt "$set_lineno" ] ||
    assertion_failed "the cancellation was read before it was set" \
      "set line: $set_lineno" "read line: $read_lineno"
  [ -n "$doneLine" ] || assertion_failed "the caller did not report completion" "helper output: $log"
  printf 'raw-vm-multi-carrier-contract|RV1|waiter=%s|resolver=%s|sleepStart=%s|fire=%s|completion=%s|value=%s|set=%s|read=%s\n' \
    "$(field "$waiter" tid)" "$(field "$resolver" tid)" "$(field "$sleepStart" tid)" \
    "$(field "$fire" tid)" "$(field "$completion" tid)" "$(field "$completion" value)" \
    "$(field "$cancelSetLine" tid)" "$(field "$cancelRead" tid)"
  ;;
RV2)
  build_driver
  group_parser_control
  log="$tmp/rv2.log"
  : >"$log"
  timeout "$watchdog" "$driver" RV2 >"$log" 2>&1 &
  helper_pid=$!
  wait_for_line "$log" '^rv\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^rv|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
  client_run "$port" 4 "$tmp/rv2-client.log" rv2
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  parse_group_records "$log" read 4
  client_lines=$(grep -c '^client|' "$tmp/rv2-client.log" || true)
  [ "$client_lines" -eq 4 ] ||
    setup_error "expected four client exchanges, found $client_lines" "$(cat "$tmp/rv2-client.log")"
  client_lines_arr=()
  while IFS= read -r line; do
    case "$line" in
      'client|'*) client_lines_arr+=("$line") ;;
    esac
  done <"$tmp/rv2-client.log"
  for i in 1 2 3 4; do
    exchange_expect "$i" || setup_error "could not encode request rv-$i"
    pair_record=""
    for record in "${GROUP_RECORDS[@]}"; do
      if [ "$(field "$record" receivedHex)" = "$EX_REQUEST_HEX" ]; then
        [ -z "$pair_record" ] ||
          assertion_failed "more than one connection record carried request rv-$i" \
            "requestHex: $EX_REQUEST_HEX" "record: $record"
        pair_record="$record"
      fi
    done
    [ -n "$pair_record" ] ||
      assertion_failed "no connection record carried request rv-$i" \
        "requestHex: $EX_REQUEST_HEX"
    pair_client=""
    for line in "${client_lines_arr[@]}"; do
      if [ "$(field "$line" sentHex)" = "$EX_REQUEST_HEX" ]; then
        [ -z "$pair_client" ] ||
          assertion_failed "more than one client exchange carried request rv-$i" \
            "requestHex: $EX_REQUEST_HEX" "client: $line"
        pair_client="$line"
      fi
    done
    [ -n "$pair_client" ] ||
      assertion_failed "no client exchange carried request rv-$i" \
        "requestHex: $EX_REQUEST_HEX"
    bind_exchange "$pair_record" "$pair_client" "$EX_REQUEST_HEX" "$EX_REQUEST_LEN" 0
  done
  distinct_loops="$(printf '%s\n' "${PARSED_LOOPS[@]}" | sort -u | wc -l | tr -d ' ')"
  [ "$distinct_loops" -eq 2 ] ||
    assertion_failed "the four records did not name exactly two accepted loops" \
      "acceptedLoops: ${PARSED_LOOPS[*]}" "distinct: $distinct_loops"
  printf 'raw-vm-multi-carrier-contract|RV2|records=%s|loops=%s|distinctLoops=%s|replyHex=%s\n' \
    "${#GROUP_RECORDS[@]}" "${PARSED_LOOPS[*]}" "$distinct_loops" \
    "$(field "$pair_client" replyHex)"
  ;;
RV3)
  build_driver
  group_parser_control
  log="$tmp/rv3.log"
  : >"$log"
  timeout "$watchdog" "$driver" RV3 >"$log" 2>&1 &
  helper_pid=$!
  wait_for_line "$log" '^rv\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^rv|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
  client_run "$port" 1 "$tmp/rv3-client.log" rv3
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  parse_group_records "$log" timeout 1
  client_lines=$(grep -c '^client|' "$tmp/rv3-client.log" || true)
  [ "$client_lines" -eq 1 ] ||
    setup_error "expected one client exchange, found $client_lines" "$(cat "$tmp/rv3-client.log")"
  client_line="$(grep '^client|' "$tmp/rv3-client.log" | head -1)"
  timeout_reply_expect || setup_error "could not encode the timeout reply"
  record="${GROUP_RECORDS[0]}"
  reply_hex="$(field "$client_line" replyHex)"
  reply_len="$(field "$client_line" replyLen)"
  send_hex="$(field "$record" sendHex)"
  send_len="$(field "$record" sendLen)"
  eof="$(field "$client_line" eof)"
  for value in "$reply_len" "$send_len" "$eof"; do
    is_nat "$value" ||
      setup_error "a byte count or EOF field is not decimal" \
        "record: $record" "client: $client_line"
  done
  [ -n "$reply_hex" ] && [ "$reply_len" -ne 0 ] ||
    setup_error "the client observed no reply bytes" "client: $client_line"
  [ "$reply_hex" = "$EX_REPLY_HEX" ] ||
    assertion_failed "the client reply is not the exact timeout bytes" \
      "expected: $EX_REPLY_HEX" "replyHex: $reply_hex" "client: $client_line"
  [ "$reply_len" = "$EX_REPLY_LEN" ] ||
    assertion_failed "the client reply has a different byte count than the timeout bytes" \
      "expected: $EX_REPLY_LEN" "replyLen: $reply_len" "client: $client_line"
  [ "$eof" = "1" ] ||
    assertion_failed "the timeout reply was not followed by EOF" \
      "eof: $eof" "client: $client_line"
  [ "$send_hex" = "$EX_REPLY_HEX" ] ||
    assertion_failed "the handler's send payload is not the timeout reply" \
      "expected: $EX_REPLY_HEX" "sendHex: $send_hex" "record: $record"
  [ "$send_len" = "$EX_REPLY_LEN" ] ||
    assertion_failed "the handler's send payload has a different byte count than the timeout reply" \
      "expected: $EX_REPLY_LEN" "sendLen: $send_len" "record: $record"
  [ "$(field "$record" firstStepTid)" = "$(field "$record" acceptedLoop)" ] ||
    assertion_failed "a handler's first step did not run on its connection's accepted loop" \
      "record: $record" \
      "acceptedLoop=$(field "$record" acceptedLoop) firstStepTid=$(field "$record" firstStepTid)"
  printf 'raw-vm-multi-carrier-contract|RV3|acceptedLoop=%s|firstStepTid=%s|timeoutResumeTid=%s|fireTid=%s|outcome=%s|replyHex=%s\n' \
    "$(field "$record" acceptedLoop)" "$(field "$record" firstStepTid)" \
    "$(field "$record" timeoutResumeTid)" "$(field "$record" fireTid)" \
    "$(field "$record" outcome)" "$reply_hex"
  ;;
RV4)
  build_driver
  group_parser_control
  log="$tmp/rv4.log"
  grant="$tmp/rv4.grant"
  rm -f "$grant"
  : >"$log"
  timeout "$watchdog" "$driver" RV4 >"$log" 2>&1 &
  helper_pid=$!
  wait_for_line "$log" '^rv\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^rv|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
  client_run "$port" 1 "$tmp/rv4-client.log" rv4 "$grant" &
  client_pid=$!
  wait_for_line "$log" '^rv\|send=1$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish the send grant" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing the send grant" "$(tail -n 20 "$log")"
  fi
  : >"$grant"
  wait "$client_pid"
  crc=$?
  client_pid=""
  [ "$crc" -eq 0 ] ||
    setup_error "the loopback client did not run" "$(tail -n 20 "$tmp/rv4-client.log")"
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  parse_group_records "$log" steal 1
  client_lines=$(grep -c '^client|' "$tmp/rv4-client.log" || true)
  [ "$client_lines" -eq 1 ] ||
    setup_error "expected one client exchange, found $client_lines" "$(cat "$tmp/rv4-client.log")"
  client_line="$(grep '^client|' "$tmp/rv4-client.log" | head -1)"
  exchange_expect 1 || setup_error "could not encode request rv-1"
  bind_exchange "${GROUP_RECORDS[0]}" "$client_line" "$EX_REQUEST_HEX" "$EX_REQUEST_LEN" 1
  record="${GROUP_RECORDS[0]}"
  printf 'raw-vm-multi-carrier-contract|RV4|acceptedLoop=%s|firstStepTid=%s|recvResumeTid=%s|sendResumeTid=%s|genericStartTid=%s|genericWorkTid=%s|replyHex=%s\n' \
    "$(field "$record" acceptedLoop)" "$(field "$record" firstStepTid)" \
    "$(field "$record" recvResumeTid)" "$(field "$record" sendResumeTid)" \
    "$(field "$record" genericStartTid)" "$(field "$record" genericWorkTid)" \
    "$(field "$client_line" replyHex)"
  ;;
RV5)
  build_driver
  group_parser_control
  log="$tmp/rv5.log"
  : >"$log"
  timeout "$watchdog" "$driver" RV5 >"$log" 2>&1 &
  helper_pid=$!
  wait_for_line "$log" '^rv\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^rv|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
  client_run "$port" 1 "$tmp/rv5-client.log"
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  parse_group_records "$log" easync 1
  client_lines=$(grep -c '^client|' "$tmp/rv5-client.log" || true)
  [ "$client_lines" -eq 1 ] ||
    setup_error "expected one client exchange, found $client_lines" "$(cat "$tmp/rv5-client.log")"
  client_line="$(grep '^client|' "$tmp/rv5-client.log" | head -1)"
  group_send_status_ok "${GROUP_RECORDS[0]}" ||
    assertion_failed "the handler's awaited send did not complete" \
      "record: ${GROUP_RECORDS[0]}" "sendStatus=$(field "${GROUP_RECORDS[0]}" sendStatus)"
  exchange_expect 1 || setup_error "could not encode request rv-1"
  bind_exchange "${GROUP_RECORDS[0]}" "$client_line" "$EX_REQUEST_HEX" "$EX_REQUEST_LEN"
  printf 'raw-vm-multi-carrier-contract|RV5|acceptedLoop=%s|firstStepTid=%s|recvResumeTid=%s|sendResumeTid=%s|requestHex=%s|sendHex=%s|replyHex=%s\n' \
    "$(field "${GROUP_RECORDS[0]}" acceptedLoop)" "$(field "${GROUP_RECORDS[0]}" firstStepTid)" \
    "$(field "${GROUP_RECORDS[0]}" recvResumeTid)" "$(field "${GROUP_RECORDS[0]}" sendResumeTid)" \
    "$EX_REQUEST_HEX" "$(field "${GROUP_RECORDS[0]}" sendHex)" "$(field "$client_line" replyHex)"
  ;;
RV6)
  build_driver
  log="$tmp/rv6.log"
  : >"$log"
  timeout "$watchdog" "$driver" RV6 >"$log" 2>&1
  rc=$?
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  grep -q '^rv6|done=1$' "$log" ||
    setup_error "the caller did not reach its done marker" "$(tail -n 20 "$log")"
  report_count=$(grep -c '^rv6|takeReport|' "$log" || true)
  take_count=$(grep -c '^rv6|take|' "$log" || true)
  [ "$report_count" -eq 1 ] ||
    assertion_failed "the takeReport call did not produce exactly one record" "records: $report_count"
  [ "$take_count" -eq 1 ] ||
    assertion_failed "the take call did not produce exactly one record" "records: $take_count"
  report_line="$(grep '^rv6|takeReport|' "$log" | head -1)"
  take_line="$(grep '^rv6|take|' "$log" | head -1)"
  # Shape only: the staged markers and the record's own field syntax. An absent result and an absent
  # source label are represented by the record and are not rejected here; the relations below read them.
  report_marker="$(field "$report_line" inputMarker)"
  take_marker="$(field "$take_line" inputMarker)"
  [ -n "$report_marker" ] && [ -n "$take_marker" ] ||
    assertion_failed "a record does not carry its staged input marker" \
      "report: $report_line" "take: $take_line"
  [ "$report_marker" = "701" ] ||
    assertion_failed "the report record is not the first staged marker" "inputMarker: $report_marker"
  [ "$take_marker" = "702" ] ||
    assertion_failed "the take record is not the second staged marker" "inputMarker: $take_marker"
  # RV6-O1: the public report returned worker 0's pinned-only item.
  report_returned="$(field "$report_line" returnedItem)"
  [ "$report_returned" = "$report_marker" ] ||
    assertion_failed "public takeReport returned no worker-0 pinned item" \
      "inputMarker: $report_marker" "returnedItem: ${report_returned:-<absent>}" "record: $report_line"
  # RV6-O2: the same record names the pinned lane as the source.
  report_source="$(field "$report_line" reportedSource)"
  [ "$report_source" = ".pinned" ] ||
    assertion_failed "public takeReport did not report the pinned lane as the source" \
      "reportedSource: ${report_source:-<absent>}" "record: $report_line"
  # RV6-O3: the public take, which delegates to the same driver path, returned its pinned-only item.
  take_returned="$(field "$take_line" returnedItem)"
  [ "$take_returned" = "$take_marker" ] ||
    assertion_failed "public take returned no worker-0 pinned item" \
      "inputMarker: $take_marker" "returnedItem: ${take_returned:-<absent>}" "record: $take_line"
  printf 'raw-vm-multi-carrier-contract|RV6|reportInput=%s|reportReturned=%s|reportedSource=%s|takeInput=%s|takeReturned=%s\n' \
    "$report_marker" "$report_returned" "$report_source" "$take_marker" "$take_returned"
  ;;
RV7)
  build_driver
  rv7_parser_control
  log="$tmp/rv7.log"
  : >"$log"
  timeout "$watchdog" "$driver" RV7 >"$log" 2>&1
  rc=$?
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  carriers_line=""
  summary_line=""
  done_count=0
  round_count=0
  client_count=0
  declare -A rv7_round_by_num=() rv7_client_by_i=() rv7_seen_tid=()
  while IFS= read -r line; do
    case "$line" in
      "rv|done=1")
        done_count=$((done_count + 1))
        ;;
      "rv|mode=rawstress|carriers|"*)
        [ -z "$carriers_line" ] ||
          setup_error "the caller printed more than one RV7 carriers record" "record: $line"
        carriers_line="$line"
        ;;
      "rv|mode=rawstress|summary|"*)
        [ -z "$summary_line" ] ||
          setup_error "the caller printed more than one RV7 summary record" "record: $line"
        summary_line="$line"
        ;;
      "rv|mode=rawstress|"*)
        rv7_round_fields "$line" ||
          setup_error "an RV7 round record is malformed" "record: $line"
        [ -z "${rv7_round_by_num[$RV7_ROUND]+x}" ] ||
          setup_error "the caller printed a duplicate RV7 round record" \
            "round: $RV7_ROUND" "record: $line"
        rv7_round_by_num[$RV7_ROUND]="$line"
        round_count=$((round_count + 1))
        ;;
      "client|"*)
        rv7_client_fields "$line" ||
          setup_error "an RV7 client wire record is malformed" "record: $line"
        [ -z "${rv7_client_by_i[$RV7_CLIENT_I]+x}" ] ||
          setup_error "the caller printed a duplicate client wire record" \
            "round: $RV7_CLIENT_I" "record: $line"
        rv7_client_by_i[$RV7_CLIENT_I]="$line"
        client_count=$((client_count + 1))
        ;;
      "rv|"*)
        setup_error "the caller printed an unexpected RV7 record" "record: $line"
        ;;
    esac
  done <"$log"
  [ "$done_count" -eq 1 ] ||
    setup_error "the caller did not print exactly one rv|done=1 marker" \
      "done markers: $done_count" "$(tail -n 20 "$log")"
  [ -n "$carriers_line" ] ||
    setup_error "the caller printed no RV7 carriers record" "$(tail -n 20 "$log")"
  rv7_carriers_fields "$carriers_line" ||
    setup_error "the RV7 carriers record is malformed" "record: $carriers_line"
  carrier0_tid="$RV7_W0_TID"
  carrier1_tid="$RV7_W1_TID"
  [ "$carrier0_tid" -gt 0 ] && [ "$carrier1_tid" -gt 0 ] ||
    setup_error "an RV7 carrier thread id is not positive" "record: $carriers_line"
  [ "$carrier0_tid" != "$carrier1_tid" ] ||
    setup_error "the two RV7 carriers share a thread id" "record: $carriers_line"
  [ -n "$summary_line" ] ||
    setup_error "the caller printed no RV7 summary record" "$(tail -n 20 "$log")"
  rv7_summary_fields "$summary_line" ||
    setup_error "the RV7 summary record is malformed" "record: $summary_line"
  [ "$round_count" -eq 8 ] ||
    setup_error "expected 8 RV7 round records, found $round_count" "$(tail -n 20 "$log")"
  [ "$client_count" -eq 8 ] ||
    setup_error "expected 8 RV7 client wire records, found $client_count" "$(tail -n 20 "$log")"
  # RV7-O1: exactly 8 round records with unique rounds 0..7 and their paired client wire records.
  for i in 0 1 2 3 4 5 6 7; do
    [ -n "${rv7_round_by_num[$i]+x}" ] ||
      assertion_failed "the round records do not cover round $i" \
        "rounds: ${!rv7_round_by_num[*]}"
    [ -n "${rv7_client_by_i[$i]+x}" ] ||
      assertion_failed "no client wire record pairs with round $i" \
        "clients: ${!rv7_client_by_i[*]}"
  done
  [ "$RV7_SUMMARY_ROUNDS" = "8" ] ||
    assertion_failed "the summary round count is not 8" "record: $summary_line"
  actual_cross=0
  saw_carrier0=0
  saw_carrier1=0
  for i in 0 1 2 3 4 5 6 7; do
    round_line="${rv7_round_by_num[$i]}"
    client_line="${rv7_client_by_i[$i]}"
    rv7_round_fields "$round_line" ||
      setup_error "an RV7 round record is malformed" "record: $round_line"
    rv7_client_fields "$client_line" ||
      setup_error "an RV7 client wire record is malformed" "record: $client_line"
    [ "$RV7_ROUND" = "$i" ] ||
      assertion_failed "the round record is not round $i" "record: $round_line"
    [ "$RV7_CLIENT_I" = "$i" ] ||
      assertion_failed "the client wire record is not round $i" "record: $client_line"
    # RV7-O2: both raw callbacks completed successfully on every round.
    [ "$RV7_RECV_STATUS" = "ok" ] ||
      assertion_failed "round $i's raw receive callback did not complete ok" \
        "recvStatus: $RV7_RECV_STATUS" "record: $round_line"
    [ "$RV7_SEND_STATUS" = "ok" ] ||
      assertion_failed "round $i's raw send callback did not complete ok" \
        "sendStatus: $RV7_SEND_STATUS" "record: $round_line"
    # RV7-O3: the exact request bytes rawstress-<i>\n were received and echoed, and the peer saw them.
    rv7_request_expect "$i" ||
      setup_error "could not encode the round $i request bytes"
    [ "$RV7_RECV_HEX" = "$RV7_REQ_HEX" ] ||
      assertion_failed "round $i's receive callback recorded different bytes" \
        "expected: $RV7_REQ_HEX" "recvHex: $RV7_RECV_HEX" "record: $round_line"
    [ "$RV7_RECV_LEN" = "$RV7_REQ_LEN" ] ||
      assertion_failed "round $i's receive callback recorded a different byte count" \
        "expected: $RV7_REQ_LEN" "recvLen: $RV7_RECV_LEN" "record: $round_line"
    [ "$RV7_SEND_HEX" = "$RV7_REQ_HEX" ] ||
      assertion_failed "round $i's send callback recorded different bytes" \
        "expected: $RV7_REQ_HEX" "sendHex: $RV7_SEND_HEX" "record: $round_line"
    [ "$RV7_SEND_LEN" = "$RV7_REQ_LEN" ] ||
      assertion_failed "round $i's send callback recorded a different byte count" \
        "expected: $RV7_REQ_LEN" "sendLen: $RV7_SEND_LEN" "record: $round_line"
    [ "$RV7_CLIENT_SENT_HEX" = "$RV7_REQ_HEX" ] ||
      assertion_failed "round $i's client wire record has different sent bytes" \
        "expected: $RV7_REQ_HEX" "sentHex: $RV7_CLIENT_SENT_HEX" "record: $client_line"
    [ "$RV7_CLIENT_SENT_LEN" = "$RV7_REQ_LEN" ] ||
      assertion_failed "round $i's client wire record has a different sent length" \
        "expected: $RV7_REQ_LEN" "sentLen: $RV7_CLIENT_SENT_LEN" "record: $client_line"
    [ "$RV7_CLIENT_REPLY_HEX" = "$RV7_REQ_HEX" ] ||
      assertion_failed "round $i's client wire record has different reply bytes" \
        "expected: $RV7_REQ_HEX" "replyHex: $RV7_CLIENT_REPLY_HEX" "record: $client_line"
    [ "$RV7_CLIENT_REPLY_LEN" = "$RV7_REQ_LEN" ] ||
      assertion_failed "round $i's client wire record has a different reply length" \
        "expected: $RV7_REQ_LEN" "replyLen: $RV7_CLIENT_REPLY_LEN" "record: $client_line"
    [ "$RV7_CLIENT_EOF" = "0" ] ||
      assertion_failed "round $i's loopback peer observed EOF before the exchange finished" \
        "eof: $RV7_CLIENT_EOF" "record: $client_line"
    # RV7-O4: every fresh captured cell/ref holds this round's value i+1.
    expected_value=$((i + 1))
    [ "$RV7_RECV_CELL" = "$expected_value" ] ||
      assertion_failed "round $i's receive cell value is not its fresh captured value" \
        "expected: $expected_value" "recvCellValue: $RV7_RECV_CELL" "record: $round_line"
    [ "$RV7_RECV_REF" = "$expected_value" ] ||
      assertion_failed "round $i's receive ref value is not its fresh captured value" \
        "expected: $expected_value" "recvRefValue: $RV7_RECV_REF" "record: $round_line"
    [ "$RV7_SEND_CELL" = "$expected_value" ] ||
      assertion_failed "round $i's send cell value is not its fresh captured value" \
        "expected: $expected_value" "sendCellValue: $RV7_SEND_CELL" "record: $round_line"
    [ "$RV7_SEND_REF" = "$expected_value" ] ||
      assertion_failed "round $i's send ref value is not its fresh captured value" \
        "expected: $expected_value" "sendRefValue: $RV7_SEND_REF" "record: $round_line"
    # RV7-O5: the creating and callback thread relations match the two carrier threads and the summary.
    is_nat "$RV7_CREATE_TID" && [ "$RV7_CREATE_TID" -gt 0 ] ||
      assertion_failed "round $i's creating thread id is not positive" \
        "createTid: $RV7_CREATE_TID" "record: $round_line"
    is_nat "$RV7_RECV_TID" && [ "$RV7_RECV_TID" -gt 0 ] ||
      assertion_failed "round $i's receive callback thread id is not positive" \
        "recvCallbackTid: $RV7_RECV_TID" "record: $round_line"
    is_nat "$RV7_SEND_TID" && [ "$RV7_SEND_TID" -gt 0 ] ||
      assertion_failed "round $i's send callback thread id is not positive" \
        "sendCallbackTid: $RV7_SEND_TID" "record: $round_line"
    if [ "$RV7_CREATE_TID" != "$RV7_RECV_TID" ] ||
        [ "$RV7_CREATE_TID" != "$RV7_SEND_TID" ]; then
      actual_cross=$((actual_cross + 1))
    fi
    for tid in "$RV7_CREATE_TID" "$RV7_RECV_TID" "$RV7_SEND_TID"; do
      rv7_seen_tid[$tid]=1
      [ "$tid" != "$carrier0_tid" ] || saw_carrier0=1
      [ "$tid" != "$carrier1_tid" ] || saw_carrier1=1
    done
  done
  actual_distinct="${#rv7_seen_tid[@]}"
  [ "$actual_cross" -ge 1 ] ||
    assertion_failed "no round established a cross-thread capture" \
      "createTid equalled both callback thread ids on every round"
  [ "$RV7_SUMMARY_CROSS" = "$actual_cross" ] ||
    assertion_failed "the summary crossCarrierRounds does not match the round records" \
      "summary: $RV7_SUMMARY_CROSS" "actual: $actual_cross"
  [ "$RV7_SUMMARY_DISTINCT" = "$actual_distinct" ] ||
    assertion_failed "the summary distinctCarrierTids does not match the round records" \
      "summary: $RV7_SUMMARY_DISTINCT" "actual: $actual_distinct"
  [ "$saw_carrier0" -eq 1 ] && [ "$saw_carrier1" -eq 1 ] ||
    assertion_failed "both carrier thread ids did not appear in the round records" \
      "carrier0Tid: $carrier0_tid" "carrier1Tid: $carrier1_tid" \
      "roundTids: ${!rv7_seen_tid[*]}"
  printf 'raw-vm-multi-carrier-contract|RV7|rounds=%s|crossCarrierRounds=%s|distinctCarrierTids=%s|worker0Tid=%s|worker1Tid=%s\n' \
    "$round_count" "$actual_cross" "$actual_distinct" "$carrier0_tid" "$carrier1_tid"
  ;;
esac

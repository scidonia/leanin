#!/usr/bin/env bash
#
# Raw-completion and multi-carrier control contract. See tests/raw-vm-multi-carrier-contract.md.
#
# In a clean checkout, resolve the local packages and build the controls executable once before the
# scenarios; the guard below checks `.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run a scenario:
#
#   nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV1
#
# The scenarios drive a temporary native caller compiled against this tree's library. RV2, RV3, RV4 and RV5
# start the public group route `Runtime.serveGroupCarriers` on two carriers, hand a connection body that
# reports the connection's own `acceptedLoopId?`, the handler's first-step thread and the thread that resumed
# it, and occupy the accepting carrier's own LIFO slot with a chain that keeps that carrier off the shared
# inject. The chain is built from public executor operations only; it changes no production behavior. RV2
# observes a raw read completion, RV3 a raw deadline expiry whose fake fire runs on the caller's own thread,
# and RV5 an awaited recv followed by an awaited send. RV4 overlaps a pinned awaited receive with a generic
# item in worker 0's ring that worker 1 steals and runs while the receive continuation is suspended on an
# acknowledgement gate. RV1 runs two tasks, one per carrier's LIFO slot: carrier 0 registers a `RawCell`
# waiter, runs `VM.sleep` through `VM.runAsync` on a fake clock, and reads `Task.Cancel.isSet`; carrier 1
# fires the stored fake-clock action once `runAsync` has parked and sets the token, and the machine's resume
# resolves the `RawCell` twice. RV6 runs in-process on the public executor driver: it stages one marker only
# in worker 0's pinned lane, calls public `Sched.Executor.takeReport` and `Sched.Executor.take`, and reports
# each staged marker with the returned item and — for the report — the decision's source name.
#
# Exit: 0 when the selected scenario's records hold; 1 when its own assertion fails; 2 on a setup error
# (build, run, watchdog, connection, or an absent/repeated/malformed record).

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
  RV1 | RV2 | RV3 | RV4 | RV5 | RV6) ;;
  *)
    printf 'setup error: usage: %s RV1|RV2|RV3|RV4|RV5|RV6\n' "$0" >&2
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
[[ -d .lake/packages ]] ||
  setup_error ".lake/packages is absent; run 'nix develop -c lake build controls' in this checkout first" \
    "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

driver=""
helper_pid=""

cleanup_helper() {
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

private def hasNewline (b : ByteArray) : Bool :=
  match String.fromUTF8? b with
  | some s => s.contains '\n'
  | none   => false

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

/-- The same chain with its successor placed **before** the step drives the loop. The slot is therefore
occupied for almost the whole step, so a continuation pushed onto worker 0's own route finds the slot taken and
displaces the successor rather than being displaced by it; the owner takes that continuation next. -/
private partial def chainStepFirst (e : Sched.Executor LeanIn.Task.Item 256) (stop : IO.Ref Bool)
    (cancel : LeanIn.Task.Cancel) : LeanIn.Task.Async Unit := do
  let done ← LeanIn.Task.Async.ofIO (stop.get)
  unless done do
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (chainStepFirst e stop cancel) (fun _ _ => pure ()))
    let _ ← LeanIn.Task.Async.ofIO (e.spawnInto 0 item)
  let _ ← LeanIn.Task.Async.ofIO (Runtime.Io.driveOnce true)
  let _ ← LeanIn.Task.Async.ofIO (e.tickFor 0)
  pure ()

private def queueChainFirst (e : Sched.Executor LeanIn.Task.Item 256) (stop : IO.Ref Bool) : IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (Runtime.fired cancel e (chainStepFirst e stop cancel) (fun _ _ => pure ()))
  e.spawnInto 0 item

/-- **Read until the peer's newline** through `Runtime.Io.recvRaw`, then hand the accumulated bytes to
`finish` on whichever thread delivered the completion. -/
private partial def readLine (c : Runtime.Conn) (acc : ByteArray)
    (finish : ByteArray → IO Unit) : IO Unit := do
  Runtime.Io.recvRaw c 256 (fun r => match r with
    | .ok (some data) =>
        let acc := acc ++ data
        if hasNewline acc then finish acc else readLine c acc finish
    | .ok none => finish acc
    | .error _ => finish acc)

/-- The connection body. It records the connection's accepted loop, the step's own thread and the thread
the raw completion resumed on, then answers the peer. The timeout mode supplies a schedule that only
stores the fire; the caller's own thread invokes it after the read is registered, so the expiry is
delivered from a non-owner thread with no clock and no elapsed-time wait. -/
private def connectionBody (mode : String) (stop : IO.Ref Bool)
    (records : Std.Mutex (List String)) (armed : Std.Mutex (Option (IO Unit)))
    (firedTid : Std.Mutex (Option Nat))
    (armedEv submittedEv : Event) : Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit :=
  fun c => ⟨fun k ctx => do
    let accepted? ← Runtime.Conn.acceptedLoopId? c
    let accepted := natText accepted?
    let firstTid ← IO.getTID
    let record (fields : String) : IO Unit := do
      records.atomically do
        modify (fun xs => xs ++ [s!"rv|mode={mode}|acceptedLoop={accepted}|{fields}"])
    match mode with
    | "read" =>
        readLine c ByteArray.empty (fun data => do
          let resumeTid ← IO.getTID
          let payload := data
          record s!"firstStepTid={firstTid}|readResumeTid={resumeTid}|receivedHex={hexBytes data}|receivedLen={data.size}|sendHex={hexBytes payload}|sendLen={payload.size}"
          stop.set true
          Runtime.Io.sendRaw c payload (fun _ => k (.ok ()) ctx))
    | "timeout" =>
        let schedule (d : Std.Time.Millisecond.Offset) (_cancel : LeanIn.Task.Cancel)
            (fire : IO Unit) : IO Unit := do
          armed.atomically do set (some fire)
          Event.signal armedEv
        Runtime.Io.recvTimeoutRaw c schedule (Std.Time.Millisecond.Offset.ofNat 1000) 64
          (fun r => do
            let resumeTid ← IO.getTID
            let fireTid? ← firedTid.atomically do pure (← get)
            let outcome := match r with
              | none             => "timeout"
              | some (.ok _)     => "read"
              | some (.error _)  => "error"
            let reply := "timeout\n".toUTF8
            record s!"firstStepTid={firstTid}|timeoutResumeTid={resumeTid}|fireTid={natText fireTid?}|outcome={outcome}|sendHex={hexBytes reply}|sendLen={reply.size}"
            stop.set true
            Runtime.Io.sendRaw c reply (fun _ => k (.ok ()) ctx))
        Event.signal submittedEv
    | _ =>
        record s!"firstStepTid={firstTid}|modeError=unknown"
        stop.set true
        k (.ok ()) ctx
  ⟩

/-- The awaited handler. Its first step records the connection's accepted loop; the `recv` continuation
records the thread the read resumed on; the `send` continuation records the thread the write resumed on and
that the same bytes were echoed. The handler echoes exactly what it received, so the peer reads its request
back and then the close that ends its stream. -/
private def awaitedBody (stop : IO.Ref Bool) (records : Std.Mutex (List String)) :
    Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit :=
  fun c => ⟨fun k ctx => do
    let accepted? ← Runtime.Conn.acceptedLoopId? c
    let accepted := natText accepted?
    let firstTid ← IO.getTID
    let record (fields : String) : IO Unit := do
      records.atomically do
        modify (fun xs => xs ++ [s!"rv|mode=easync|acceptedLoop={accepted}|{fields}"])
    (Runtime.Io.recv c 256).step (fun rr ctxRecv => do
      let recvTid ← IO.getTID
      match rr with
      | .ok (some data) =>
          let payload := data
          (Runtime.Io.send c payload).step (fun sr ctxSend => do
            let sendTid ← IO.getTID
            match sr with
            | .ok () =>
                record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex={hexBytes data}|receivedLen={data.size}|sendResumeTid={sendTid}|sendHex={hexBytes payload}|sendLen={payload.size}"
            | .error _ =>
                record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex={hexBytes data}|receivedLen={data.size}|sendResumeTid={sendTid}|sendHex={hexBytes payload}|sendLen={payload.size}|sendStatus=error"
            stop.set true
            k (.ok ()) ctxSend) ctxRecv
      | .ok none =>
          record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex=|receivedLen=0|sendResumeTid=0|sendHex=|sendLen=0|recvStatus=eof"
          stop.set true
          k (.ok ()) ctxRecv
      | .error _ =>
          record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex=|receivedLen=0|sendResumeTid=0|sendHex=|sendLen=0|recvStatus=error"
          stop.set true
          k (.ok ()) ctxRecv) ctx⟩

/-- The overlapping handler. Its awaited receive registers through `recvOnRegistered`, so the caller learns the
native read is in place; the receive continuation records its thread and the handler's context, releases the
generic start gate through the shared route, and suspends on an acknowledgement gate. The generic task, running
on the carrier that stole it, records its work step and resolves that gate through the saved handler route. The
handler's send then resumes on the accepted connection's route. -/
private def stealBody (stop : IO.Ref Bool) (records : Std.Mutex (List String))
    (readArmed : Event)
    (startGate ackGate : LeanIn.Task.Join Unit)
    (genericStart genericWork : Std.Mutex (Option Nat))
    (handlerCtx : IO.Ref (Option LeanIn.Task.Ctx)) :
    Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit :=
  fun c => ⟨fun k ctx => do
    let accepted? ← Runtime.Conn.acceptedLoopId? c
    let accepted := natText accepted?
    let firstTid ← IO.getTID
    let record (fields : String) : IO Unit := do
      records.atomically do
        modify (fun xs => xs ++ [s!"rv|mode=steal|acceptedLoop={accepted}|{fields}"])
    (Runtime.Io.recvOnRegistered c 256 (Event.signal readArmed)).step (fun rr ctxRecv => do
      let recvTid ← IO.getTID
      handlerCtx.set (some ctxRecv)
      match rr with
      | .ok (some data) =>
          LeanIn.Task.Join.resolve startGate ctxRecv.resumeShared ()
          LeanIn.Task.Join.onReady ackGate ctxRecv (fun _ ctxAck => do
            let payload := data
            (Runtime.Io.send c payload).step (fun sr ctxSend => do
              let sendTid ← IO.getTID
              let genericStartTid ← genericStart.atomically do pure (← get)
              let genericWorkTid ← genericWork.atomically do pure (← get)
              let status := match sr with
                | .ok ()    => ""
                | .error _  => "|sendStatus=error"
              record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex={hexBytes data}|receivedLen={data.size}|sendResumeTid={sendTid}|sendHex={hexBytes payload}|sendLen={payload.size}{status}|genericStartTid={natText genericStartTid}|genericWorkTid={natText genericWorkTid}"
              stop.set true
              k (.ok ()) ctxSend) ctxAck)
      | .ok none =>
          record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex=|receivedLen=0|sendResumeTid=0|sendHex=|sendLen=0|recvStatus=eof|genericStartTid=none|genericWorkTid=none"
          stop.set true
          k (.ok ()) ctxRecv
      | .error _ =>
          record s!"firstStepTid={firstTid}|recvResumeTid={recvTid}|receivedHex=|receivedLen=0|sendResumeTid=0|sendHex=|sendLen=0|recvStatus=error|genericStartTid=none|genericWorkTid=none"
          stop.set true
          k (.ok ()) ctxRecv) ctx⟩

private def runGroup (mode : String) (count : Nat) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let stop ← IO.mkRef false
  let records ← Std.Mutex.new ([] : List String)
  let armed ← Std.Mutex.new (none : Option (IO Unit))
  let firedTid ← Std.Mutex.new (none : Option Nat)
  let armedEv ← Event.new
  let submittedEv ← Event.new
  let readArmed ← Event.new
  let genericParked ← Event.new
  let startGate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let ackGate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let genericStart ← Std.Mutex.new (none : Option Nat)
  let genericWork ← Std.Mutex.new (none : Option Nat)
  let handlerCtx ← IO.mkRef (none : Option LeanIn.Task.Ctx)
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let groupOk ← IO.mkRef false
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let body : Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit :=
    if mode == "easync" then awaitedBody stop records
    else if mode == "steal" then
      stealBody stop records readArmed startGate ackGate genericStart genericWork handlerCtx
    else connectionBody mode stop records armed firedTid armedEv submittedEv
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
  -- Install the chain before the peer is told the route is ready, so the accepting carrier is already
  -- taking its own slot when the first connection completes.
  if mode == "steal" then queueChainFirst e stop else queueChain e stop
  say s!"rv|ready={addr}"
  if mode == "timeout" then
    Event.wait armedEv
    Event.wait submittedEv
    match ← armed.atomically do pure (← get) with
    | some fire =>
        let fireTid ← IO.getTID
        firedTid.atomically do set (some fireTid.toNat)
        fire
    | none      => throw (IO.userError "the timeout schedule stored no fire action")
  if mode == "steal" then
    Event.wait readArmed
    let generic : LeanIn.Task.Async Unit := ⟨fun k ctx => do
      let tid ← IO.getTID
      genericStart.atomically do set (some tid.toNat)
      LeanIn.Task.Join.onReady startGate ctx (fun _ ctx' => do
        let workTid ← IO.getTID
        genericWork.atomically do set (some workTid.toNat)
        match ← handlerCtx.get with
        | some hctx => LeanIn.Task.Join.resolve ackGate hctx.resume ()
        | none      => throw (IO.userError "rv4: the handler context was not recorded")
        k () ctx')
      Event.signal genericParked⟩
    let cancel ← LeanIn.Task.Cancel.new
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e generic (fun _ _ => pure ()))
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
  # Select the RV6 caller only for RV6. Its pinned-lane staging names `Sched.Executor.pushPinnedRaw`, which
  # exists on the D12 shapes but not on the exact base revision; RV1–RV5 must compile their own caller there
  # and reach their own assertions rather than fail in a helper their scenario never runs.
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
  | "RV1" :: _ => runRawCell
  | "RV2" :: _ => runGroup "read" 4
  | "RV3" :: _ => runGroup "timeout" 1
  | "RV4" :: _ => runGroup "steal" 1
  | "RV5" :: _ => runGroup "easync" 1
LEAN
    if [ "$scenario" = RV6 ]; then
      printf '  | "RV6" :: _ => runTakeReport\n'
    fi
    cat <<'LEAN'
  | _ =>
      say "rv|usage=RV1|RV2|RV3|RV4|RV5|RV6"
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
  local port="$1" count="$2" mode="$3" out="$4" gate="${5:-}"
  if ! timeout 120 python3 - "$port" "$count" "$mode" "$gate" >"$out" 2>&1 <<'PY'
import socket
import sys
import time

port = int(sys.argv[1])
count = int(sys.argv[2])
mode = sys.argv[3]
gate = sys.argv[4]

def send_granted():
    if not gate:
        return True
    try:
        with open(gate, "r") as fh:
            return any(line.rstrip("\n") == "rv|send=1" for line in fh)
    except FileNotFoundError:
        return False

for i in range(1, count + 1):
    sock = socket.create_connection(("127.0.0.1", port), timeout=30)
    try:
        deadline = time.time() + 60
        while not send_granted():
            if time.time() > deadline:
                raise SystemExit("the caller did not grant the send within 60s")
            time.sleep(0.005)
        if mode == "timeout":
            payload = b""
        else:
            payload = ("rv-%d\n" % i).encode()
            sock.sendall(payload)
        # RV2 (read mode) reads exactly the known length of its echo and then closes; it does not wait
        # for the server's close, so it makes no EOF or trailing-byte claim. RV3, RV4 and RV5 read every
        # byte until the server closes, so their reply and eof cover the whole wire response rather than
        # a line prefix. A timeout, an early close, or a trailing read is visible in the printed length
        # and hex.
        reply = b""
        eof = 0
        if mode == "read":
            wanted = len(payload)
            while len(reply) < wanted:
                chunk = sock.recv(wanted - len(reply))
                if not chunk:
                    raise SystemExit("the server closed before the full echo arrived")
                reply += chunk
        else:
            while True:
                chunk = sock.recv(4096)
                if not chunk:
                    eof = 1
                    break
                reply += chunk
        print("client|i=%d|sentHex=%s|sentLen=%d|replyHex=%s|replyLen=%d|eof=%d"
              % (i, payload.hex(), len(payload), reply.hex(), len(reply), eof))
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
# GR_SEND_HEX, GR_SEND_LEN and GR_OUTCOME. The byte fields are lower-case hex with a separate decimal
# length; a missing, non-numeric, non-hex, inconsistent-length or wrong-mode field is a malformed record.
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

# exchange_expect <index> — derive the exact request bytes from the same expression the client uses, so
# the fixture cannot disagree with the client by retyping a value. Sets EX_REQUEST_HEX and EX_REQUEST_LEN.
exchange_expect() {
  EX_REQUEST_HEX="$(printf 'rv-%s\n' "$1" | od -An -v -tx1 | tr -d ' \n')"
  EX_REQUEST_LEN="$(printf 'rv-%s\n' "$1" | wc -c | tr -d ' ')"
  [ -n "$EX_REQUEST_HEX" ] && is_nat "$EX_REQUEST_LEN"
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
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5' \
    easync ||
    setup_error "the record parser rejected a well-formed awaited record"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5' easync &&
    setup_error "the record parser accepted an awaited record with no recvResumeTid"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendHex=72762d310a|sendLen=5' easync &&
    setup_error "the record parser accepted an awaited record with no sendResumeTid"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=10|sendLen=5' easync &&
    setup_error "the record parser accepted an awaited record with no send payload"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedLen=5|sendResumeTid=10|sendHex=72762d310a|sendLen=5' easync &&
    setup_error "the record parser accepted an awaited record with no received bytes"
  group_record_fields \
    'rv|mode=easync|acceptedLoop=10|firstStepTid=10|recvResumeTid=10|receivedHex=72762d310a|receivedLen=5|sendResumeTid=x|sendHex=72762d310a|sendLen=5' \
    easync &&
    setup_error "the record parser accepted a non-numeric sendResumeTid"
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
  client_run "$port" 4 read "$tmp/rv2-client.log"
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  parse_group_records "$log" read 4
  # Every sent request was answered with its own bytes, and its record names that request.
  client_lines=$(grep -c '^client|' "$tmp/rv2-client.log" || true)
  [ "$client_lines" -eq 4 ] ||
    setup_error "expected four client exchanges, found $client_lines" "$(cat "$tmp/rv2-client.log")"
  rx_hexes=()
  for idx in 1 2 3 4; do
    exchange_expect "$idx" || setup_error "could not encode request rv-$idx"
    rx_hexes+=("$EX_REQUEST_HEX")
    matched=0
    matched_record=""
    for record in "${GROUP_RECORDS[@]}"; do
      if [ "$(field "$record" receivedHex)" = "$EX_REQUEST_HEX" ]; then
        matched=$((matched + 1))
        matched_record="$record"
      fi
    done
    [ "$matched" -eq 1 ] ||
      assertion_failed "request rv-$idx does not appear on exactly one record" \
        "expectedHex: $EX_REQUEST_HEX" "matches: $matched"
    client_line="$(grep "^client|i=$idx|" "$tmp/rv2-client.log" | head -1)"
    [ -n "$client_line" ] ||
      setup_error "request rv-$idx produced no client exchange" "$(cat "$tmp/rv2-client.log")"
    bind_exchange "$matched_record" "$client_line" "$EX_REQUEST_HEX" "$EX_REQUEST_LEN" 0
  done
  unique_loops=$(printf '%s\n' "${PARSED_LOOPS[@]}" | sort -u | wc -l)
  [ "$unique_loops" -eq 2 ] ||
    assertion_failed "the group did not serve the requests from both accepted loops" \
      "acceptedLoops: ${PARSED_LOOPS[*]}"
  printf 'raw-vm-multi-carrier-contract|RV2|records=4|acceptedLoops=%s|requestHex=%s\n' \
    "${PARSED_LOOPS[*]}" "$(IFS=,; printf '%s' "${rx_hexes[*]}")"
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
  client_run "$port" 1 timeout "$tmp/rv3-client.log"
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
  [ -n "$client_line" ] ||
    setup_error "the timed-out request produced no client exchange" "$(cat "$tmp/rv3-client.log")"
  expected_reply_hex="$(printf 'timeout\n' | od -An -v -tx1 | tr -d ' \n')"
  expected_reply_len="$(printf 'timeout\n' | wc -c | tr -d ' ')"
  reply_hex="$(field "$client_line" replyHex)"
  reply_len="$(field "$client_line" replyLen)"
  reply_eof="$(field "$client_line" eof)"
  is_nat "$reply_len" && is_nat "$reply_eof" ||
    setup_error "the client's reply byte count or EOF field is not decimal" "client: $client_line"
  [ -n "$reply_hex" ] && [ "$reply_len" -ne 0 ] ||
    setup_error "the timed-out request received no reply bytes" "$(cat "$tmp/rv3-client.log")"
  [ "$reply_eof" = "1" ] ||
    assertion_failed "the timeout reply was not followed by EOF" \
      "client: $client_line" "expected: eof=1"
  [ "$reply_hex" = "$expected_reply_hex" ] ||
    assertion_failed "the timed-out request did not receive its exact reply bytes" \
      "client: $client_line" "expectedHex: $expected_reply_hex"
  [ "$reply_len" = "$expected_reply_len" ] ||
    assertion_failed "the timed-out reply has the wrong byte count" \
      "client: $client_line" "expectedLen: $expected_reply_len"
  send_hex="$(field "${GROUP_RECORDS[0]}" sendHex)"
  send_len="$(field "${GROUP_RECORDS[0]}" sendLen)"
  [ "$send_hex" = "$expected_reply_hex" ] ||
    assertion_failed "the handler sent different bytes than the client observed" \
      "record: ${GROUP_RECORDS[0]}" "expectedHex: $expected_reply_hex"
  [ "$send_len" = "$expected_reply_len" ] ||
    assertion_failed "the handler's reply payload has the wrong byte count" \
      "record: ${GROUP_RECORDS[0]}" "expectedLen: $expected_reply_len"
  first="$(field "${GROUP_RECORDS[0]}" firstStepTid)"
  accepted="$(field "${GROUP_RECORDS[0]}" acceptedLoop)"
  [ "$first" = "$accepted" ] ||
    assertion_failed "a handler's first step did not run on its connection's accepted loop" \
      "record: ${GROUP_RECORDS[0]}" "acceptedLoop=$accepted firstStepTid=$first"
  printf 'raw-vm-multi-carrier-contract|RV3|acceptedLoop=%s|fireTid=%s|timeoutResumeTid=%s|replyHex=%s\n' \
    "$(field "${GROUP_RECORDS[0]}" acceptedLoop)" "$(field "${GROUP_RECORDS[0]}" fireTid)" \
    "$(field "${GROUP_RECORDS[0]}" timeoutResumeTid)" "$reply_hex"
  ;;
RV4)
  build_driver
  group_parser_control
  log="$tmp/rv4.log"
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
  client_run "$port" 1 steal "$tmp/rv4-client.log" "$log"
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
  bind_exchange "${GROUP_RECORDS[0]}" "$client_line" "$EX_REQUEST_HEX" "$EX_REQUEST_LEN"
  printf 'raw-vm-multi-carrier-contract|RV4|acceptedLoop=%s|genericStartTid=%s|recvResumeTid=%s|sendResumeTid=%s|genericWorkTid=%s|requestHex=%s|sendHex=%s|replyHex=%s\n' \
    "$(field "${GROUP_RECORDS[0]}" acceptedLoop)" "$(field "${GROUP_RECORDS[0]}" genericStartTid)" \
    "$(field "${GROUP_RECORDS[0]}" recvResumeTid)" "$(field "${GROUP_RECORDS[0]}" sendResumeTid)" \
    "$(field "${GROUP_RECORDS[0]}" genericWorkTid)" "$EX_REQUEST_HEX" \
    "$(field "${GROUP_RECORDS[0]}" sendHex)" "$(field "$client_line" replyHex)"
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
  client_run "$port" 1 easync "$tmp/rv5-client.log"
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
esac

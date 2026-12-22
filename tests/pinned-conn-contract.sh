#!/usr/bin/env bash
#
# Accepted PinnedConn server contract. See tests/pinned-conn-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout. The setup below
# ensures `.lake/packages` exists for this empty-package manifest without fetching or mutating the manifest:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/pinned-conn-contract.sh SC1
#
# SC1: one connection is admitted through the public one-carrier group route; the handler reads the
# accepting loop's identity from `PinnedConn.acceptedLoopId?` and records `IO.getTID` inside a public
# `PinnedConn.awaitLeaf` registration, so the two separately observed thread ids are compared directly.
#
# SC2: a local loopback peer sends a fixed byte sequence; the accepted handler reads it, sends a fixed reply,
# closes explicitly, and returns. The record binds both byte relations to the peer's own report; the peer's
# read ends with `eof=1` in the run whose handler returned and whose route completed, and the contract
# attributes that EOF to neither the explicit close nor the route's close. `closed=1` is the staging
# condition that the handler ran the explicit close; the two byte relations and `eof=1` are asserted,
# and nothing about which close ended the peer's read.
#
# SC3: the peer sends a fixed payload and half-closes its write side; the handler records that payload and
# then calls `recv` again. The first read is the affirmative control; the second must be `none`, distinct
# from an error and from a zero-length buffer.
#
# SC4: the accepted handler, on its owner, closes the connection with the public `PinnedConn.close` and
# then calls the public `PinnedConn.send`; it catches the operation's `IO.Error` locally, and the record's
# `sendAfterClose` must be the `userError` constructor (the message is diagnostic only). The route's outer
# completion is recorded as observed, not asserted.
#
# SC5: the handler wraps a successful body in the public `Pinned.finally`; the finalizer increments a
# test-owned counter and then raises. The handler catches that failure locally and the record must show
# `handlerRan=1`, `finalizerCount=1` and the `userError` constructor; the message is diagnostic only. The
# route's outer completion is recorded as observed, not asserted.
#
# SC6: the handler reads its peer's address on the owner (the affirmative control), then crosses to worker 1
# by building a public `Runtime.Shared.ofEAsync` over `LeanIn.Task.EAsync.ofAsync`, placing it on worker 1's
# pinned lane with the public `Sched.Executor.pushPinnedRaw` and awaiting it with the public
# `Runtime.Pinned.awaitShared` behind a gate. After the crossing, a public `PinnedConn.awaitLeaf` probe
# wrapped in `Pinned.handle` samples the continuation's worker, and the resumed step itself calls the public
# `PinnedConn.peerAddr` under the same typed-error capture. The continuation must run on the connection's
# owner and its own call must report the same loopback peer address the owner control read.
#
# SC7: the handler wraps a body waiting on a public `PinnedConn.awaitLeaf` in the public `Pinned.finally`; an
# off-lane dedicated task waits for the registration's armed signal and stops the executor through the public
# `Sched.Executor.stop`. The stop drain settles the awaited leaf with `pinnedClosedMessage`, and the finalizer
# must run exactly once on the connection owner, preserving that closed cause as the typed error the handler
# catches. The route's outer completion is recorded as observed, not asserted.
#
# Exit: 0 when the selected scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup
# error (build, run, watchdog, connection, or an absent/repeated/malformed record).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_CONN_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_CONN_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  SC1 | SC2 | SC3 | SC4 | SC5 | SC6 | SC7) ;;
  *)
    printf 'setup error: usage: %s SC1|SC2|SC3|SC4|SC5|SC6|SC7\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-conn-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-conn-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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
[[ -f LeanIn/Runtime/Net.lean ]] || setup_error "LeanIn/Runtime/Net.lean is absent"
[[ -d .lake/packages ]] || mkdir -p .lake/packages ||
  setup_error "cannot create .lake/packages" \
    "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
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
  cat >"$tmp/PinnedConnContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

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

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def leafTag : Runtime.PinnedConn.LeafResult Unit → String
  | .value _ => "value"
  | .error _ => "error"
  | .abort _ => "abort"

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- Lower-case hexadecimal of every byte, with no separators. The record states the length separately, so
a retained newline or a trailing byte is visible rather than folded away. -/
private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

/-- Position `i` of a list, or `none`. Written out because a bare `List` in this toolchain has no
`get?` projection. -/
private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

/-- The worker index whose carrier recorded `tid`, by equality against the worker-ordered metrics. The tid
is never used as an index. -/
private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def setOptNat (cell : Std.Mutex (Option Nat)) (v : Option Nat) : IO Unit := do
  cell.atomically do set v

private def readOptNat (cell : Std.Mutex (Option Nat)) : IO (Option Nat) := do
  cell.atomically do pure (← get)

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

/-- The payload of the error the handler raised, read from its own constructor rather than through
`toString`, so the comparison is with the `IO.Error` the route returned. -/
private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

/-- The public owner escape: run one arbitrary IO action on the connection's owner through
`PinnedConn.awaitLeaf`, which is the only caller-facing way to do IO inside a pinned step. -/
private def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- Report a line built by IO from a step that may be foreign; the IO runs on the shared task. -/
private def reportSharedIO (act : IO String) : Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      say (← act)
      k () ctx⟩)

/-- A shared step that the executor places on `worker`'s pinned lane and that resolves only after
`gate`; it records the worker it actually resumed on and the worker its continuation context carries. -/
private def crossToWorker (e : Sched.Executor LeanIn.Task.Item 256) (worker : Nat)
    (gate : Event) (tidCell : Std.Mutex (Option Nat))
    (workerCell : Std.Mutex (Option Nat))
    (ctxWorkerCell : Std.Mutex (Option Nat)) : Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      e.pushPinnedRaw worker (LeanIn.Task.Item.ofDeferred ctx (fun ctx' => do
        let tid ← tidNow
        let tids ← metricTids e
        tidCell.atomically do set (some tid)
        workerCell.atomically do set (workerOf tids tid)
        ctxWorkerCell.atomically do set ctx'.worker?
        Event.wait gate
        k () ctx'))⟩)

/-- Start the public group route for `carriers` acceptors on an ephemeral loopback port, publish the port,
and leave the route running on its own task. The route prints its own `pc|group=...` outcome when it
returns. -/
private def startRoute (carriers : Nat) (e : Sched.Executor LeanIn.Task.Item 256)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) : IO (Task (Except IO.Error Unit)) := do
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) carriers
        (Runtime.loopback 0) (some 1) true announce body
      match outcome with
      | .ok () => say "pc|group=ok"
      | .error err =>
          say s!"pc|group=error|errorKind={errorKind err}|errorText={errorText err}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError "pinned-conn-contract: the route published no address")
  say s!"pc|ready={addr}"
  pure server

/-- SC1: the accepted connection's own loop identity is the handler's owner thread. -/
private def runSC1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let acceptedCell ← Std.Mutex.new (none : Option Nat)
  let handlerCell ← Std.Mutex.new (none : Option Nat)
  let leafCell ← Std.Mutex.new (none : Option String)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let accepted? ← Runtime.PinnedConn.acceptedLoopId? pc
    ownerIO pc (acceptedCell.atomically do set accepted?)
    let r ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
        let tid ← IO.getTID
        handlerCell.atomically do set (some tid.toNat)
        resume (.value ()))
    ownerIO pc (leafCell.atomically do set (some (leafTag r)))
  let server ← startRoute 1 e body
  let _ ← IO.wait server
  let accepted ← acceptedCell.atomically do pure (← get)
  let handler ← handlerCell.atomically do pure (← get)
  let leaf ← leafCell.atomically do pure (← get)
  let tids ← metricTids e
  let metric0 := match listAt? tids 0 with
    | some t => toString t
    | none   => "none"
  say (s!"pc|scenario=SC1|acceptedLoop={natText accepted}|handlerTid={natText handler}" ++
    s!"|metric0Tid={metric0}|leaf={leaf.getD "none"}|done=1")
  return 0

/-- SC2: bytes sent by the peer are the bytes the handler reads, the handler's reply is the bytes the peer
receives, and the peer's read ends with EOF in the run where the handler returned and the route completed.
The handler's explicit close is recorded; the contract attributes the EOF to neither that close nor the
route's close and uses it as evidence for neither. -/
private def runSC2 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let receivedCell ← Std.Mutex.new (none : Option ByteArray)
  let sentCell ← Std.Mutex.new (none : Option ByteArray)
  let closedCell ← Std.Mutex.new (false : Bool)
  let reply : ByteArray := "sc2-reply\n".toUTF8
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let data ← Runtime.PinnedConn.recv pc 64
    ownerIO pc (receivedCell.atomically do set data)
    Runtime.PinnedConn.send pc reply
    ownerIO pc (sentCell.atomically do set (some reply))
    Runtime.PinnedConn.close pc
    ownerIO pc (closedCell.atomically do set true)
  let server ← startRoute 1 e body
  let _ ← IO.wait server
  let received ← receivedCell.atomically do pure (← get)
  let sent ← sentCell.atomically do pure (← get)
  let closed ← closedCell.atomically do pure (← get)
  let (receivedHex, receivedLen) := match received with
    | some d => (hexBytes d, d.size)
    | none   => ("", 0)
  let (sentHex, sentLen) := match sent with
    | some d => (hexBytes d, d.size)
    | none   => ("", 0)
  say (s!"pc|scenario=SC2|receivedHex={receivedHex}|receivedLen={receivedLen}" ++
    s!"|sentHex={sentHex}|sentLen={sentLen}|closed={if closed then "1" else "0"}|done=1")
  return 0

/-- SC3: a clean peer half-close is `recv = none`, distinct from an error and from a zero-length read,
after the peer's payload was read successfully. -/
private def runSC3 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let firstCell ← Std.Mutex.new (none : Option ByteArray)
  let secondCell ← Std.Mutex.new (none : Option String)
  let secondHexCell ← Std.Mutex.new ""
  let secondLenCell ← Std.Mutex.new (0 : Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let first ← Runtime.PinnedConn.recv pc 64
    ownerIO pc (firstCell.atomically do set first)
    let second : Except IO.Error (Option ByteArray) ← Runtime.Pinned.handle
      (do
        let d ← Runtime.PinnedConn.recv pc 64
        pure (.ok d))
      (fun err => pure (.error err))
    match second with
    | .ok none =>
        ownerIO pc (secondCell.atomically do set (some "eof"))
    | .ok (some d) =>
        ownerIO pc (do
          secondCell.atomically do set (some "read")
          secondHexCell.atomically do set (hexBytes d)
          secondLenCell.atomically do set d.size)
    | .error _ =>
        ownerIO pc (secondCell.atomically do set (some "error"))
  let server ← startRoute 1 e body
  let _ ← IO.wait server
  let first ← firstCell.atomically do pure (← get)
  let second ← secondCell.atomically do pure (← get)
  let secondHex ← secondHexCell.atomically do pure (← get)
  let secondLen ← secondLenCell.atomically do pure (← get)
  let (firstHex, firstLen) := match first with
    | some d => (hexBytes d, d.size)
    | none   => ("", 0)
  say (s!"pc|scenario=SC3|firstHex={firstHex}|firstLen={firstLen}" ++
    s!"|second={second.getD "none"}|secondHex={secondHex}|secondLen={secondLen}|done=1")
  return 0

/-- SC4: on its owner, the accepted handler closes the connection and then sends; the send is refused
with a typed error, caught in the handler, and the record carries that error's constructor. -/
private def runSC4 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let ranCell ← Std.Mutex.new (false : Bool)
  let closedCell ← Std.Mutex.new (false : Bool)
  let kindCell ← Std.Mutex.new (none : Option String)
  let messageCell ← Std.Mutex.new (none : Option String)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    ownerIO pc (ranCell.atomically do set true)
    Runtime.PinnedConn.close pc
    ownerIO pc (closedCell.atomically do set true)
    let attempt : Runtime.Pinned (Except IO.Error Unit) := do
      Runtime.PinnedConn.send pc "sc4-after-close\n".toUTF8
      pure (.ok ())
    let res ← Runtime.Pinned.handle attempt (fun err => pure (.error err))
    match res with
    | .ok () =>
        ownerIO pc (kindCell.atomically do set (some "value"))
    | .error err =>
        ownerIO pc (do
          kindCell.atomically do set (some (errorKind err))
          messageCell.atomically do set (some (errorText err)))
  let server ← startRoute 1 e body
  let _ ← IO.wait server
  let ran ← ranCell.atomically do pure (← get)
  let closed ← closedCell.atomically do pure (← get)
  let kind ← kindCell.atomically do pure (← get)
  let message ← messageCell.atomically do pure (← get)
  say (s!"pc|scenario=SC4|handlerRan={if ran then "1" else "0"}" ++
    s!"|closed={if closed then "1" else "0"}|sendAfterClose={kind.getD "none"}" ++
    s!"|sendMessage={message.getD "none"}|done=1")
  return 0

/-- SC5: an accepted-route `Pinned.finally` runs its marker exactly once when the body succeeds; the
handler catches the finalizer's failure locally and the record carries its constructor. -/
private def runSC5 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let ranCell ← Std.Mutex.new (false : Bool)
  let finalizerCount ← Std.Mutex.new (0 : Nat)
  let kindCell ← Std.Mutex.new (none : Option String)
  let messageCell ← Std.Mutex.new (none : Option String)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    ownerIO pc (ranCell.atomically do set true)
    let attempt : Runtime.Pinned (Except IO.Error Unit) := do
      Runtime.Pinned.finally
        (Runtime.Pinned.ret ())
        (do
          ownerIO pc (finalizerCount.atomically do modify (fun n => n + 1))
          throw (IO.userError "sc5-finalizer-error"))
      pure (.ok ())
    let res ← Runtime.Pinned.handle attempt (fun err => pure (.error err))
    match res with
    | .ok () =>
        ownerIO pc (kindCell.atomically do set (some "value"))
    | .error err =>
        ownerIO pc (do
          kindCell.atomically do set (some (errorKind err))
          messageCell.atomically do set (some (errorText err)))
  let server ← startRoute 1 e body
  let _ ← IO.wait server
  let ran ← ranCell.atomically do pure (← get)
  let count ← finalizerCount.atomically do pure (← get)
  let kind ← kindCell.atomically do pure (← get)
  let message ← messageCell.atomically do pure (← get)
  say (s!"pc|scenario=SC5|handlerRan={if ran then "1" else "0"}" ++
    s!"|finalizerCount={count}|finalizeResult={kind.getD "none"}" ++
    s!"|finalizeMessage={message.getD "none"}|done=1")
  return 0

/-- SC6: the shared crossing rejoins the connection's owner. After the gated worker-1 crossing, the
pinned continuation is sampled with the public owner-only probe and then runs the public owner-only
`peerAddr`; on the unfixed route both calls are refused on the foreign step, so the sampled worker and
the peer address are reported as `none` rather than preventing the row. -/
private def runSC6 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let ownerWorkerCell ← Std.Mutex.new (none : Option Nat)
  let crossWorkerCell ← Std.Mutex.new (none : Option Nat)
  let crossTidCell ← Std.Mutex.new (none : Option Nat)
  let crossCtxCell ← Std.Mutex.new (none : Option Nat)
  let ownerResultCell ← Std.Mutex.new (none : Option String)
  let ownerAddrCell ← Std.Mutex.new (none : Option String)
  let continuationWorkerCell ← Std.Mutex.new (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let otid ← ownerIO pc tidNow
    let tids ← ownerIO pc (metricTids e)
    ownerIO pc (setOptNat ownerWorkerCell (workerOf tids otid))
    -- The affirmative control: on the owner the call reports the loopback peer's address.
    let ownerAddr ← Runtime.PinnedConn.peerAddr pc
    ownerIO pc (do
      ownerResultCell.atomically do
        set (some (match ownerAddr with | some _ => "some" | none => "none"))
      ownerAddrCell.atomically do
        set (some (match ownerAddr with | some a => addrText a | none => "none")))
    let gate ← ownerIO pc Event.new
    let _ ← Runtime.Pinned.spawn (ownerIO pc (Event.signal gate))
    let shared := crossToWorker e 1 gate crossTidCell crossWorkerCell crossCtxCell
    let _ ← Runtime.Pinned.awaitShared shared
    -- Sample the continuation worker with the public owner-only probe, wrapped so a refused
    -- continuation is reported as `none` instead of failing the row.
    let probeRegister : (Runtime.PinnedConn.LeafResult Unit → IO Unit) → IO Unit := fun resume => do
      let tid ← tidNow
      let tids ← metricTids e
      continuationWorkerCell.atomically do set (workerOf tids tid)
      resume (.value ())
    let probe : Runtime.Pinned (Except IO.Error Unit) := do
      let _ ← Runtime.PinnedConn.awaitLeaf pc probeRegister
      pure (.ok ())
    let _ ← Runtime.Pinned.handle probe
      (fun _ => pure (Except.error (IO.userError "owner probe refused") : Except IO.Error Unit))
    -- The resumed step's own public owner-only call, under the same typed-error capture.
    let addrAttempt : Runtime.Pinned (Except IO.Error (Option Std.Net.SocketAddress)) := do
      let a ← Runtime.PinnedConn.peerAddr pc
      pure (.ok a)
    let addrRes ← Runtime.Pinned.handle addrAttempt (fun err => pure (.error err))
    let resumedAddr : String :=
      match addrRes with
      | .ok (some a) => addrText a
      | .ok none     => "none"
      | .error _     => "none"
    let _ ← Runtime.Pinned.awaitShared (reportSharedIO (do
      let ownerWorker ← readOptNat ownerWorkerCell
      let crossWorker ← readOptNat crossWorkerCell
      let stepWorker ← readOptNat crossCtxCell
      let continuationWorker ← readOptNat continuationWorkerCell
      let ownerResult ← ownerResultCell.atomically do pure (← get)
      let ownerAddr ← ownerAddrCell.atomically do pure (← get)
      return s!"pc|scenario=SC6|ownerResult={ownerResult.getD "none"}" ++
        s!"|ownerAddr={ownerAddr.getD "none"}|resumedAddr={resumedAddr}" ++
        s!"|ownerWorker={natText ownerWorker}|crossWorker={natText crossWorker}" ++
        s!"|stepWorker={natText stepWorker}|continuationWorker={natText continuationWorker}|done=1"))
  let server ← startRoute 2 e body
  let _ ← IO.wait server
  return 0

/-- SC7: a finalizer refused by a stopped owner lane runs inline on the registered owner lane during the stop
drain, exactly once, and preserves the closed cause of the awaited body. The handler arms an awaited leaf, an
off-lane dedicated task stops the executor, and the handler records the finalizer's count, thread and caught
outcome. -/
private def runSC7 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let armed ← Event.new
  let ranCell ← Std.Mutex.new (false : Bool)
  let ownerTidCell ← Std.Mutex.new (none : Option Nat)
  let finalizerCount ← Std.Mutex.new (0 : Nat)
  let finalizerTidCell ← Std.Mutex.new (none : Option Nat)
  let kindCell ← Std.Mutex.new (none : Option String)
  let messageCell ← Std.Mutex.new (none : Option String)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let ownerTid ← ownerIO pc tidNow
    ownerIO pc (do
      ranCell.atomically do set true
      setOptNat ownerTidCell (some ownerTid))
    let attempt : Runtime.Pinned (Except IO.Error Unit) := do
      Runtime.Pinned.finally
        (do
          let r ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
              Event.signal armed
              pure ())
          match r with
          | .value _ => pure ()
          | .error err => throw err
          | .abort err => throw err)
        (ownerIO pc (do
          let tid ← tidNow
          finalizerCount.atomically do modify (fun n => n + 1)
          setOptNat finalizerTidCell (some tid)))
      pure (.ok ())
    let res ← Runtime.Pinned.handle attempt (fun err => pure (.error err))
    match res with
    | .ok () =>
        ownerIO pc (kindCell.atomically do set (some "value"))
    | .error err =>
        ownerIO pc (do
          kindCell.atomically do set (some (errorKind err))
          messageCell.atomically do set (some (errorText err)))
  let server ← startRoute 1 e body
  let stopper ← IO.asTask (do
      Event.wait armed
      Sched.Executor.stop e) _root_.Task.Priority.dedicated
  let _ ← IO.wait server
  let _ ← IO.wait stopper
  let ran ← ranCell.atomically do pure (← get)
  let ownerTid ← ownerTidCell.atomically do pure (← get)
  let count ← finalizerCount.atomically do pure (← get)
  let finalizerTid ← finalizerTidCell.atomically do pure (← get)
  let kind ← kindCell.atomically do pure (← get)
  let message ← messageCell.atomically do pure (← get)
  let kindText := kind.getD "none"
  let messageText := message.getD "none"
  let closedCausePreserved :=
    if kindText == "userError" && messageText == Runtime.pinnedClosedMessage then "1" else "0"
  say (s!"pc|scenario=SC7|handlerRan={if ran then "1" else "0"}" ++
    s!"|finalizerCount={count}|finalizerTid={finalizerTid.getD 0}" ++
    s!"|ownerTid={natText ownerTid}|finalizeResult={kindText}" ++
    s!"|finalizeMessage={messageText}|closedCausePreserved={closedCausePreserved}|done=1")
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SC1" :: _ => runSC1
  | "SC2" :: _ => runSC2
  | "SC3" :: _ => runSC3
  | "SC4" :: _ => runSC4
  | "SC5" :: _ => runSC5
  | "SC6" :: _ => runSC6
  | "SC7" :: _ => runSC7
  | _ =>
      say "pc|usage=SC1|SC2|SC3|SC4|SC5|SC6|SC7"
      return 2
LEAN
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
  bounded_build lake env lean --stdin -c "$tmp/PinnedConnContract.c" \
    <"$tmp/PinnedConnContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/PinnedConnContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/pinnedConn" "$tmp/PinnedConnContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/pinnedConn" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/pinnedConn"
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

# client_run <port> <mode> <out> — one loopback client. `send` writes the fixed SC2 request; `halfclose`
# writes the fixed SC3 payload and shuts its write side down; `hold` writes nothing. Every mode reads to
# the server's close and prints its own bytes, so the fixture binds the connection's records to a real
# local peer.
client_run() {
  local port="$1" mode="$2" out="$3"
  if ! timeout 180 python3 - "$port" "$mode" >"$out" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])
mode = sys.argv[2]

sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    payload = b""
    if mode == "send":
        payload = b"sc2-request\n"
        sock.sendall(payload)
    elif mode == "halfclose":
        payload = b"sc3-request\n"
        sock.sendall(payload)
        sock.shutdown(socket.SHUT_WR)
    reply = b""
    eof = 0
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            eof = 1
            break
        reply += chunk
    print("client|mode=%s|sentHex=%s|sentLen=%d|replyHex=%s|replyLen=%d|eof=%d"
          % (mode, payload.hex(), len(payload), reply.hex(), len(reply), eof))
finally:
    sock.close()
PY
  then
    setup_error "the loopback client did not run" "$(tail -n 20 "$out")"
  fi
}

start_scenario() {
  local name="$1" log="$2"
  : >"$log"
  timeout "$watchdog" "$driver" "$name" "$@" >"$log" 2>&1 &
  helper_pid=$!
}

ready_port() {
  local log="$1" wrc port
  wait_for_line "$log" '^pc\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^pc|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
  printf '%s' "$port"
}

finish_scenario() {
  local log="$1" rc
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
}

scenario_record() {
  local log="$1" name="$2" count line
  count="$(grep -c "^pc|scenario=$name|" "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the $name caller did not produce exactly one record (found $count)" "$(tail -n 20 "$log")"
  line="$(grep "^pc|scenario=$name|" "$log" | head -1)"
  printf '%s' "$line"
}

require_fields() {
  local line="$1" name="$2" field_name
  shift 2
  for field_name in "$@"; do
    is_nat "$(field "$line" "$field_name")" ||
      setup_error "$name record field '$field_name' is not decimal" "record: $line"
  done
}

require_group_ok() {
  local log="$1" n
  n="$(grep -c '^pc|group=ok$' "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "the route did not report one clean completion (found $n)" \
      "$(grep '^pc|group=' "$log" || true)" "$(tail -n 20 "$log")"
}

client_record() {
  local file="$1" mode="$2" line
  line="$(grep "^client|mode=$mode|" "$file" | head -1)"
  [ -n "$line" ] || setup_error "the loopback client produced no record" "$(cat "$file")"
  printf '%s' "$line"
}

check_sc1() {
  local log="$1" line
  line="$(scenario_record "$log" SC1)"
  require_fields "$line" SC1 handlerTid metric0Tid
  case "$(field "$line" acceptedLoop)" in
    none)
      assertion_failed "the accepted connection recorded no accepting loop identity" "record: $line"
      ;;
  esac
  is_nat "$(field "$line" acceptedLoop)" ||
    setup_error "the SC1 record's acceptedLoop field is not decimal" "record: $line"
  [ "$(field "$line" leaf)" = "value" ] ||
    assertion_failed "the handler's awaitLeaf registration did not complete with a value" "record: $line"
  [ "$(field "$line" acceptedLoop)" = "$(field "$line" handlerTid)" ] ||
    assertion_failed "acceptedLoop != handlerTid: the accepting loop is not the handler's thread" \
      "acceptedLoop=$(field "$line" acceptedLoop)" "handlerTid=$(field "$line" handlerTid)" \
      "record: $line"
  [ "$(field "$line" handlerTid)" = "$(field "$line" metric0Tid)" ] ||
    assertion_failed "the handler did not run on the executor's first carrier's thread" \
      "handlerTid=$(field "$line" handlerTid)" "metric0Tid=$(field "$line" metric0Tid)" "record: $line"
  printf 'pinned-conn-contract|SC1|acceptedLoop=%s|handlerTid=%s|metric0Tid=%s|leaf=%s\n' \
    "$(field "$line" acceptedLoop)" "$(field "$line" handlerTid)" \
    "$(field "$line" metric0Tid)" "$(field "$line" leaf)"
}

check_sc2() {
  local log="$1" line client
  line="$(scenario_record "$log" SC2)"
  require_fields "$line" SC2 receivedLen sentLen closed
  client="$(client_record "$tmp/sc2-client.log" send)"
  require_fields "$client" SC2-client sentLen replyLen eof
  [ "$(field "$line" closed)" = "1" ] ||
    setup_error "the handler did not run the explicit close step; the scenario was not staged" \
      "record: $line"
  [ "$(field "$client" sentLen)" -gt 0 ] ||
    setup_error "the loopback client sent no bytes; the byte relation was not staged" "record: $client"
  # The peer's bytes are the bytes the accepted handler read.
  [ "$(field "$line" receivedLen)" = "$(field "$client" sentLen)" ] &&
    [ "$(field "$line" receivedHex)" = "$(field "$client" sentHex)" ] ||
    assertion_failed "peerSent != handlerReceived" \
      "client: $client" "record: $line"
  # The handler's bytes are the bytes the peer received.
  [ "$(field "$line" sentLen)" = "$(field "$client" replyLen)" ] &&
    [ "$(field "$line" sentHex)" = "$(field "$client" replyHex)" ] ||
    assertion_failed "handlerSent != peerReceived" \
      "client: $client" "record: $line"
  # The peer's read ends with eof=1 in this run; the contract attributes that EOF to neither the
  # explicit close nor the route's close, so no ordering between the peer's EOF and either is claimed.
  [ "$(field "$client" eof)" = "1" ] ||
    assertion_failed "the peer did not observe EOF in the completed run" "record: $client"
  printf 'pinned-conn-contract|SC2|receivedHex=%s|sentHex=%s|closed=%s|eof=%s\n' \
    "$(field "$line" receivedHex)" "$(field "$line" sentHex)" "$(field "$line" closed)" \
    "$(field "$client" eof)"
}

check_sc3() {
  local log="$1" line client
  line="$(scenario_record "$log" SC3)"
  require_fields "$line" SC3 firstLen secondLen
  client="$(client_record "$tmp/sc3-client.log" halfclose)"
  require_fields "$client" SC3-client sentLen replyLen eof
  [ "$(field "$client" sentLen)" -gt 0 ] ||
    setup_error "the loopback client sent no payload; the affirmative control was not staged" \
      "record: $client"
  # The affirmative control: the first read carries exactly the peer's payload.
  [ "$(field "$line" firstLen)" = "$(field "$client" sentLen)" ] &&
    [ "$(field "$line" firstHex)" = "$(field "$client" sentHex)" ] ||
    assertion_failed "the first read did not carry the peer's bytes" \
      "client: $client" "record: $line"
  # The peer's clean half-close is `none`, not an error and not a zero-length buffer.
  [ "$(field "$line" second)" = "eof" ] ||
    assertion_failed "the second recv after the peer's half-close was '$(field "$line" second)', not none" \
      "record: $line"
  printf 'pinned-conn-contract|SC3|firstHex=%s|second=%s\n' \
    "$(field "$line" firstHex)" "$(field "$line" second)"
}

check_sc4() {
  local log="$1" line
  line="$(scenario_record "$log" SC4)"
  [ "$(field "$line" handlerRan)" = "1" ] ||
    setup_error "the handler did not run before the route returned; the scenario was not staged" \
      "record: $line"
  [ "$(field "$line" closed)" = "1" ] ||
    setup_error "the handler did not run the explicit close step; the scenario was not staged" \
      "record: $line"
  # The handler's own Then: a send after the explicit close is refused with IO.Error.userError. The
  # message is recorded as a diagnostic and is not asserted.
  [ "$(field "$line" sendAfterClose)" = "userError" ] ||
    assertion_failed "send after the explicit close returned '$(field "$line" sendAfterClose)', not the typed IO.Error.userError refusal" \
      "sendMessage=$(field "$line" sendMessage)" "record: $line"
  printf 'pinned-conn-contract|SC4|closed=1|sendAfterClose=%s|sendMessage=%s\n' \
    "$(field "$line" sendAfterClose)" "$(field "$line" sendMessage)"
}

check_sc5() {
  local log="$1" line
  line="$(scenario_record "$log" SC5)"
  require_fields "$line" SC5 finalizerCount
  [ "$(field "$line" handlerRan)" = "1" ] ||
    setup_error "the handler did not run before the route returned; the scenario was not staged" \
      "record: $line"
  # The handler's own Then: the finalizer's marker ran exactly once and its failure is the typed
  # IO.Error.userError the handler caught. The message is diagnostic and is not asserted.
  [ "$(field "$line" finalizerCount)" = "1" ] ||
    assertion_failed "the finalizer's marker ran $(field "$line" finalizerCount) time(s), not exactly once" \
      "record: $line"
  [ "$(field "$line" finalizeResult)" = "userError" ] ||
    assertion_failed "the finalizer's failure was '$(field "$line" finalizeResult)', not the typed IO.Error.userError" \
      "finalizeMessage=$(field "$line" finalizeMessage)" "record: $line"
  printf 'pinned-conn-contract|SC5|finalizerCount=%s|finalizeResult=%s|finalizeMessage=%s\n' \
    "$(field "$line" finalizerCount)" "$(field "$line" finalizeResult)" \
    "$(field "$line" finalizeMessage)"
}

check_sc6() {
  local log="$1" line
  line="$(scenario_record "$log" SC6)"
  require_fields "$line" SC6 ownerWorker crossWorker stepWorker done
  # The affirmative control: the owner-side call reports the loopback peer's address, so the resumed
  # step's own call below is meaningful only because the same operation succeeded on this connection.
  [ "$(field "$line" ownerResult)" = "some" ] ||
    assertion_failed "the owner-side peerAddr control returned '$(field "$line" ownerResult)', not an address" \
      "record: $line"
  case "$(field "$line" ownerAddr)" in
    127.0.0.1:*)
      ;;
    *)
      assertion_failed "the owner-side peerAddr control reported no loopback peer address" "record: $line"
      ;;
  esac
  [ "$(field "$line" ownerWorker)" = "0" ] &&
    [ "$(field "$line" crossWorker)" = "1" ] &&
    [ "$(field "$line" stepWorker)" = "1" ] ||
    setup_error "the cross did not stage owner worker 0 and a worker-1 resolver step" "record: $line"
  # The contract: the continuation after the shared crossing is back on the connection's owner, and
  # its own owner-only call therefore succeeds. On the unfixed route the foreign step is refused before
  # the probe registers, so `continuationWorker` is the complete observation `none` and fails here.
  [ "$(field "$line" continuationWorker)" = "$(field "$line" ownerWorker)" ] ||
    assertion_failed "the resumed pinned step ran on worker '$(field "$line" continuationWorker)', not the connection owner '$(field "$line" ownerWorker)'" \
      "record: $line"
  # The resumed step's own owner-only call reports the same loopback peer address as the owner control.
  [ "$(field "$line" resumedAddr)" = "$(field "$line" ownerAddr)" ] ||
    assertion_failed "the resumed pinned step's peerAddr returned '$(field "$line" resumedAddr)', not the owner's address '$(field "$line" ownerAddr)'" \
      "record: $line"
  printf 'pinned-conn-contract|SC6|ownerResult=%s|ownerAddr=%s|resumedAddr=%s|ownerWorker=%s|crossWorker=%s|stepWorker=%s|continuationWorker=%s\n' \
    "$(field "$line" ownerResult)" "$(field "$line" ownerAddr)" "$(field "$line" resumedAddr)" \
    "$(field "$line" ownerWorker)" "$(field "$line" crossWorker)" "$(field "$line" stepWorker)" \
    "$(field "$line" continuationWorker)"
}

check_sc7() {
  local log="$1" line
  line="$(scenario_record "$log" SC7)"
  require_fields "$line" SC7 finalizerCount finalizerTid ownerTid closedCausePreserved done
  [ "$(field "$line" handlerRan)" = "1" ] ||
    setup_error "the handler did not run before the route returned; the scenario was not staged" \
      "record: $line"
  # The handler's own Then, in order: the finalizer ran exactly once, on the connection owner, and the
  # handler caught the typed error preserving the closed cause of the awaited body. The message is
  # recorded as a diagnostic only; closedCausePreserved binds it to Runtime.pinnedClosedMessage.
  [ "$(field "$line" finalizerCount)" = "1" ] ||
    assertion_failed "the finalizer's marker ran $(field "$line" finalizerCount) time(s), not exactly once" \
      "record: $line"
  [ "$(field "$line" finalizerTid)" = "$(field "$line" ownerTid)" ] ||
    assertion_failed "the finalizer ran on thread '$(field "$line" finalizerTid)', not the connection owner '$(field "$line" ownerTid)'" \
      "record: $line"
  [ "$(field "$line" finalizeResult)" = "userError" ] ||
    assertion_failed "the handler's caught outcome was '$(field "$line" finalizeResult)', not the typed IO.Error.userError" \
      "finalizeMessage=$(field "$line" finalizeMessage)" "record: $line"
  [ "$(field "$line" closedCausePreserved)" = "1" ] ||
    assertion_failed "closedCausePreserved=$(field "$line" closedCausePreserved), not 1" \
      "record: $line"
  printf 'pinned-conn-contract|SC7|handlerRan=1|finalizerCount=%s|finalizerTid=%s|ownerTid=%s|finalizeResult=%s|finalizeMessage=%s|closedCausePreserved=%s\n' \
    "$(field "$line" finalizerCount)" "$(field "$line" finalizerTid)" \
    "$(field "$line" ownerTid)" "$(field "$line" finalizeResult)" \
    "$(field "$line" finalizeMessage)" "$(field "$line" closedCausePreserved)"
}

run_sc1() {
  local log="$tmp/sc1.log" port
  start_scenario SC1 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/sc1-client.log"
  finish_scenario "$log"
  require_group_ok "$log"
  check_sc1 "$log"
}

run_sc2() {
  local log="$tmp/sc2.log" port
  start_scenario SC2 "$log"
  port="$(ready_port "$log")"
  client_run "$port" send "$tmp/sc2-client.log"
  finish_scenario "$log"
  require_group_ok "$log"
  check_sc2 "$log"
}

run_sc3() {
  local log="$tmp/sc3.log" port
  start_scenario SC3 "$log"
  port="$(ready_port "$log")"
  client_run "$port" halfclose "$tmp/sc3-client.log"
  finish_scenario "$log"
  require_group_ok "$log"
  check_sc3 "$log"
}

run_sc4() {
  local log="$tmp/sc4.log" port
  start_scenario SC4 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/sc4-client.log"
  finish_scenario "$log"
  check_sc4 "$log"
}

run_sc5() {
  local log="$tmp/sc5.log" port
  start_scenario SC5 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/sc5-client.log"
  finish_scenario "$log"
  check_sc5 "$log"
}

run_sc6() {
  local log="$tmp/sc6.log" port
  start_scenario SC6 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/sc6-client.log"
  finish_scenario "$log"
  require_group_ok "$log"
  check_sc6 "$log"
}

run_sc7() {
  local log="$tmp/sc7.log" port
  start_scenario SC7 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/sc7-client.log"
  finish_scenario "$log"
  check_sc7 "$log"
}

build_driver

case "$scenario" in
  SC1) run_sc1 ;;
  SC2) run_sc2 ;;
  SC3) run_sc3 ;;
  SC4) run_sc4 ;;
  SC5) run_sc5 ;;
  SC6) run_sc6 ;;
  SC7) run_sc7 ;;
esac

#!/usr/bin/env bash
#
# The mailbox fan-out pattern on the public Channel, Join and select boundary.
# See tests/channel-mailbox-contract.md.
#
# Three scenarios. The public Channel, Join and select operations under test are driven by a temporary Lean
# caller; local helpers record what each actor observed — operation results, thread ids and sequence numbers —
# and synchronize the actors, and the shell binds each compared value to its record's named field. Nothing
# here reads a channel's representation, a waiter, a route field, or a task's cell: every observation is an
# operation result, a thread id, or an order the caller's own gates establish.
#
#   MB1  a capacity-one channel reports empty, sent, full and closed, close drains a queued value and refuses
#        a later send, and a repeated close completes
#   MB2  one receiver on one carrier serves three sends from two other carriers at capacity one: the first
#        send completes before any receive, the other two complete only after receives free room, and every
#        request id maps to its own payload and is consumed once
#   MB3  two requests each carry their own Join cell; the dispatcher's reply is bound to the request it
#        answers and observed once, a second resolution is refused, and select reports the gated winner
#        while the losing handle remains awaitable
#
# Usage, from the repository root:
#   nix develop -c bash tests/channel-mailbox-contract.sh MB1
#
# Exit 2 is a setup failure: the target did not build, the caller did not compile or link, the caller exited
# nonzero, a record is missing, repeated or malformed, a gate the scenario needs did not arrive, a checker
# control was insensitive, or the watchdog expired. Exit 1 is a scenario's own Then failing. Exit 0 is every
# assertion of the selected scenario holding.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'mb: setup failure: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'mb: setup failure: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly label="$scenario"
readonly watchdog="${LEANIN_CHANNEL_MAILBOX_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_CHANNEL_MAILBOX_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  MB1 | MB2 | MB3) ;;
  *)
    printf 'usage: %s MB1|MB2|MB3\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'channel-mailbox-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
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

line_count() {
  if [ -z "$1" ]; then printf '0'; else printf '%s\n' "$1" | grep -c '^'; fi
}

# records <file> <tag> — every record line the file carries under that tag, whatever its field order.
records() {
  grep -E "^$2\|" "$1" || true
}

# rows_field <file> <tag> <key> <value> — the records whose field `key` equals `value`.
rows_field() {
  local file="$1" tag="$2" key="$3" value="$4" row
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    [ "$(field "$row" "$key")" = "$value" ] && printf '%s\n' "$row"
  done < <(records "$file" "$tag")
}

single_tag_row() {
  local file="$1" tag="$2" found n
  found="$(records "$file" "$tag")"
  n="$(line_count "$found")"
  [ "$n" -eq 1 ] ||
    setup_error "$tag: expected exactly one record (found $n)" "file: $file"
  printf '%s' "$found"
}

single_row() {
  local file="$1" tag="$2" key="$3" value="$4" found n
  found="$(rows_field "$file" "$tag" "$key" "$value")"
  n="$(line_count "$found")"
  [ "$n" -eq 1 ] ||
    setup_error "$tag $key=$value: expected exactly one record (found $n)" "file: $file"
  printf '%s' "$found"
}

permute_row() {
  printf '%s' "$1" | awk -F'|' '{ printf "%s", $1; for (i = NF; i >= 2; i--) printf "|%s", $i; printf "\n" }'
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Task/Sync.lean ]] || setup_error "LeanIn/Task/Sync.lean is absent"
# A path-only or no-package manifest needs only a built `.lake`; `.lake/packages` exists only when
# Lake resolves non-path dependencies.
if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if all(p.get("type") == "path" for p in d.get("packages", [])) else 1)' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; run 'nix develop -c lake build tcpClient' in this checkout first" \
      "a built checkout is required (no fetch, no lake update, no manifest mutation)"
else
  [[ -d .lake/packages ]] ||
    setup_error ".lake/packages is absent; run 'nix develop -c lake build tcpClient' in this checkout first" \
      "resolved non-path dependencies are required (no fetch, no lake update, no manifest mutation)"
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
# ordinary target response.
a4_loader_so="$tmp/lp-atomic.so"
a4_atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
a4_netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/a4-loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/a4-loader-build.log")"
fi
[ -f "$a4_atomic_obj" ] ||
  setup_error "missing interpreter object: $a4_atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
[ -f "$a4_netuv_lib" ] ||
  setup_error "missing socket shim archive: $a4_netuv_lib" "run: lake build netuv"
if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" "$a4_atomic_obj" "$a4_netuv_lib" -luv \
    >"$tmp/a4-loader.log" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/a4-loader.log")"
fi

caller_source() {
  cat >"$tmp/ChannelMailboxContract.lean" <<'LEAN'
import LeanIn

open LeanIn

/-!
# The mailbox fan-out pattern at the public Channel boundary

The public `Task.Sync.Channel`, `Task.Join` and `Task.select` operations under test are driven by a caller;
local helpers record the actors' observations — operation results, thread ids and sequence numbers — and
synchronize the actors. The fixture reads no channel representation, a waiter, a context's route field, or a
task's cell state. No scenario reaches a network service, a model, or a live clock.
-/

namespace ChannelMailboxContract

private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256
private abbrev Atomic := LeanIn.Task.Async
private abbrev Item := LeanIn.Task.Item
private abbrev Ctx := LeanIn.Task.Ctx
private abbrev Cancel := LeanIn.Task.Cancel
private abbrev SendRes := LeanIn.Task.Sync.SendResult
private abbrev Join := LeanIn.Task.Join

/-- A one-shot event: a flag under a lock and a condition variable to park on. `signal` sets the flag and
wakes every waiter under the same lock the waiter re-checks it under, so no signal is lost. -/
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

/-- A one-shot local gate: resolving it wakes every waiter, and waiting blocks until it is resolved. -/
private abbrev Gate := IO.Promise Unit

private def Gate.new : IO Gate := (IO.Promise.new : IO (IO.Promise Unit))

private def Gate.signal (g : Gate) : IO Unit := do
  g.resolve ()
  pure ()

private def Gate.wait (g : Gate) : IO Unit := do
  let _ ← IO.wait (IO.Promise.result? g)
  pure ()

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tidText (t : UInt64) : String := toString t.toNat

private def threadText : IO String := do return tidText (← IO.getTID)

/-- The order of one scenario's recorded observations: a fresh number per recorded event. -/
private structure Seq where
  n : Std.Mutex Nat

private def Seq.new : IO Seq := do return { n := ← Std.Mutex.new 0 }

private def Seq.next (s : Seq) : IO Nat :=
  s.n.atomically do
    let v ← get
    set (v + 1)
    return v

/-- A counter for records numbered as they are produced. -/
private structure Counter where
  n : Std.Mutex Nat

private def Counter.new : IO Counter := do return { n := ← Std.Mutex.new 0 }

private def Counter.next (c : Counter) : IO Nat :=
  c.n.atomically do
    let v ← get
    set (v + 1)
    return v

/-- The observed fields of one scenario, keyed by field name. Each key is written by the thread that
observed it, and the caller prints the scenario's rows only once every field it needs is present. -/
private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new : IO Rec := do
  return { m := ← Std.Mutex.new ([] : List (String × String)) }

private def Rec.put (r : Rec) (k v : String) : IO Unit :=
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

/-- A countdown of expected completions, with the event that fires when the last one lands. -/
private structure Countdown where
  left : Std.Mutex Nat
  done : Event

private def Countdown.new (n : Nat) : IO Countdown := do
  return { left := ← Std.Mutex.new n, done := ← Event.new }

private def Countdown.one (c : Countdown) : IO Unit := do
  let last ← c.left.atomically do
    let v ← get
    set (v - 1)
    return v == 1
  if last then Event.signal c.done

private def sendText : SendRes → String
  | .sent   => "sent"
  | .full   => "full"
  | .closed => "closed"

private def recvText {α : Type} : LeanIn.Task.Sync.RecvResult α → String
  | .empty   => "empty"
  | .closed  => "closed"
  | .value _ => "value"

private def stringRecvText : LeanIn.Task.Sync.RecvResult String → String
  | .value v => "value:" ++ v
  | .empty   => "empty"
  | .closed  => "closed"

/-- The three carriers' own thread ids and the calling thread, printed once before any scenario action. Each
named worker runs one public action that records the thread it runs on and counts down, and the caller waits
for all three rather than sampling the carriers or sleeping. -/
private def startActors : IO (Ex × LeanIn.Runtime.Carriers 256 × String × String × String × String) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let carriers ← LeanIn.Runtime.startCarriers e 3
  let seen ← Std.Mutex.new ([] : List (Nat × String))
  let captured ← Countdown.new 3
  let capture (i : Nat) : Item :=
    LeanIn.Task.Item.ofAction (do
      let tid ← threadText
      let _ ← seen.atomically do
        set ((i, tid) :: (← get).filter (fun pair => pair.1 != i))
      Countdown.one captured)
  e.pushPinnedRaw 0 (capture 0)
  e.pushPinnedRaw 1 (capture 1)
  e.pushPinnedRaw 2 (capture 2)
  Event.wait captured.done
  let recorded ← seen.atomically do return (← get)
  let pick (i : Nat) : IO String :=
    match recorded.find? (fun pair => pair.1 == i) with
    | some (_, tid) => pure tid
    | none          => throw (IO.userError s!"the carriers recorded no worker-{i} thread id")
  let w0 ← pick 0
  let w1 ← pick 1
  let w2 ← pick 2
  if w0 == w1 || w0 == w2 || w1 == w2 then
    throw (IO.userError "the carriers recorded a repeated thread id")
  let callerTid ← threadText
  say s!"actors|worker0Tid={w0}|worker1Tid={w1}|worker2Tid={w2}|callerTid={callerTid}"
  return (e, carriers, w0, w1, w2, callerTid)

/-- An `ofIndexed` root whose action fires the computation at the worker the item is taken for. -/
private def actorItem {α : Type} (cancel : Cancel) (e : Ex) (a : Atomic α)
    (done : α → Ctx → IO Unit) : Item :=
  LeanIn.Task.Item.ofIndexed (some cancel) (fun i => LeanIn.Runtime.fired cancel e a done i)

/-- Run an `IO` action as a step of a computation. -/
private def lift {α : Type} (act : IO α) : Atomic α := LeanIn.Task.Async.ofIO act

/-- The current step's own route, read where the step runs. -/
private def localPush : Atomic (Item → BaseIO Unit) := LeanIn.Task.Async.push

/-- A step whose action ignores the firing worker's index. -/
private def actionItem (act : IO Unit) : Item := LeanIn.Task.Item.ofAction act

/-- Await a Join cell at the public `Task.Join.onReady` boundary. -/
private def awaitCell {α : Type} (j : LeanIn.Task.Join α) : Atomic α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

-- MB1 — bounded results and close ------------------------------------------------------------------------

private def mb1Steps (ch : LeanIn.Task.Sync.Channel String) (r : Rec) : Atomic Unit := do
  let push ← localPush
  let empty ← lift (LeanIn.Task.Sync.Channel.tryRecv ch push)
  let _ ← lift (r.put "empty.result" (stringRecvText empty))
  let first ← lift (LeanIn.Task.Sync.Channel.trySend ch "message-1" push)
  let _ ← lift (r.put "send-first.result" (sendText first))
  let _ ← lift (r.put "send-first.payload" "message-1")
  let second ← lift (LeanIn.Task.Sync.Channel.trySend ch "message-2" push)
  let _ ← lift (r.put "send-full.result" (sendText second))
  let _ ← lift (r.put "send-full.payload" "message-2")
  let _ ← lift (LeanIn.Task.Sync.Channel.close ch)
  let _ ← lift (r.put "close.result" "ok")
  let queued ← lift (LeanIn.Task.Sync.Channel.tryRecv ch push)
  let _ ← lift (r.put "read-queued.result" (stringRecvText queued))
  let drained ← lift (LeanIn.Task.Sync.Channel.tryRecv ch push)
  let _ ← lift (r.put "read-drained.result" (stringRecvText drained))
  let late ← lift (LeanIn.Task.Sync.Channel.trySend ch "message-3" push)
  let _ ← lift (r.put "send-late.result" (sendText late))
  let _ ← lift (r.put "send-late.payload" "message-3")
  let _ ← lift (LeanIn.Task.Sync.Channel.close ch)
  let _ ← lift (r.put "close-again.result" "ok")
  pure ()

private def runMb1 : IO UInt32 := do
  let (e, carriers, _w0, _w1, _w2, _caller) ← startActors
  let r ← Rec.new
  let ch ← LeanIn.Task.Sync.Channel.new String 1
  let done ← Gate.new
  e.pushPinnedRaw 0 (actorItem (← LeanIn.Task.Cancel.new) e (mb1Steps ch r)
    (fun _ _ => Gate.signal done))
  Gate.wait done

  let resultRow (step : String) : IO Unit := do
    say s!"mb1|step={step}|result={← r.finding (step ++ ".result")}"
  let sendRow (step : String) : IO Unit := do
    let payload ← r.finding (step ++ ".payload")
    say s!"mb1|step={step}|result={← r.finding (step ++ ".result")}|payload={payload}"
  resultRow "empty"
  sendRow "send-first"
  sendRow "send-full"
  resultRow "close"
  resultRow "read-queued"
  resultRow "read-drained"
  sendRow "send-late"
  resultRow "close-again"

  carriers.stop
  carriers.join
  return 0

-- MB2 — one receiver, many senders, and backpressure -----------------------------------------------------

private abbrev Mail := String × String

/-- Record one receive attempt: the fields the checker matches against the sends, the receiver's carrier
and the observation order. -/
private def recordRecv (r : Rec) (i : Counter) (seq : Seq) (values : Countdown)
    (firstDequeue : Event) (requestId payload : String) : Atomic Unit := do
  let index ← lift i.next
  let order ← lift seq.next
  let tid ← lift threadText
  let _ ← lift (r.put (s!"recv.{index}.requestId") requestId)
  let _ ← lift (r.put (s!"recv.{index}.payload") payload)
  let _ ← lift (r.put (s!"recv.{index}.ownerTid") tid)
  let _ ← lift (r.put (s!"recv.{index}.seq") (toString order))
  let _ ← lift (if index == 0 then Event.signal firstDequeue else pure ())
  let _ ← lift (Countdown.one values)
  pure ()

private partial def recvValues (ch : LeanIn.Task.Sync.Channel Mail) (r : Rec) (i : Counter) (seq : Seq)
    (values : Countdown) (firstDequeue : Event) : Nat → Atomic Unit
  | 0 => pure ()
  | n + 1 => do
    let res ← LeanIn.Task.Sync.Channel.recv ch
    match res with
    | .value (requestId, payload) =>
      recordRecv r i seq values firstDequeue requestId payload
      recvValues ch r i seq values firstDequeue n
    | .empty =>
      -- A blocking receive on an open channel waits for a value, so `empty` is an unexpected outcome.
      -- Close first: the follow-up receive then reports a queued value or `closed` without parking, and a
      -- sender parked on the full buffer is released with `closed` rather than waiting for room. Record the
      -- unexpected outcome together with what the follow-up returned, so the assertions reject this row.
      let _ ← lift (LeanIn.Task.Sync.Channel.close ch)
      let follow ← LeanIn.Task.Sync.Channel.recv ch
      let (requestId, payload) :=
        match follow with
        | .value (requestId, payload) => ("empty+" ++ requestId, payload)
        | .empty => ("empty+empty", "empty")
        | .closed => ("empty+closed", "closed")
      recordRecv r i seq values firstDequeue requestId payload
      recvValues ch r i seq values firstDequeue n
    | .closed =>
      -- `closed` is terminal: drain what the close still holds, recording each outcome tagged so the
      -- assertions reject it. Closing here also releases a sender still parked on the full buffer.
      let _ ← lift (LeanIn.Task.Sync.Channel.close ch)
      recordRecv r i seq values firstDequeue "closed" "closed"
      for _ in List.range n do
        let follow ← LeanIn.Task.Sync.Channel.recv ch
        let (requestId, payload) :=
          match follow with
          | .value (requestId, payload) => ("closed+" ++ requestId, payload)
          | .empty => ("closed+empty", "empty")
          | .closed => ("closed+closed", "closed")
        recordRecv r i seq values firstDequeue requestId payload
      pure ()

private def sendRecorded (ch : LeanIn.Task.Sync.Channel Mail) (requestId payload : String) (r : Rec)
    (seq : Seq) (sends : Countdown) : Atomic Unit := do
  let res ← LeanIn.Task.Sync.Channel.send ch (requestId, payload)
  let order ← lift seq.next
  let _ ← lift (r.put (s!"send.{requestId}.requestId") requestId)
  let _ ← lift (r.put (s!"send.{requestId}.payload") payload)
  let _ ← lift (r.put (s!"send.{requestId}.result") (sendText res))
  let _ ← lift (r.put (s!"send.{requestId}.seq") (toString order))
  let _ ← lift (Countdown.one sends)
  pure ()

private def senderOne (ch : LeanIn.Task.Sync.Channel Mail) (id p : String) (r : Rec) (seq : Seq)
    (sends : Countdown) : Atomic Unit :=
  sendRecorded ch id p r seq sends

private def senderTwo (ch : LeanIn.Task.Sync.Channel Mail) (id1 p1 id2 p2 : String) (r : Rec) (seq : Seq)
    (sends : Countdown) : Atomic Unit := do
  sendRecorded ch id1 p1 r seq sends
  sendRecorded ch id2 p2 r seq sends

private def runMb2 : IO UInt32 := do
  let (e, carriers, w0, _w1, _w2, _caller) ← startActors
  let r ← Rec.new
  let seq ← Seq.new
  let index ← Counter.new
  let ch ← LeanIn.Task.Sync.Channel.new Mail 1
  let values ← Countdown.new 3
  let sends ← Countdown.new 3
  let receiverRegistered ← Event.new
  let releaseReceiver ← Event.new
  let firstDequeue ← Event.new
  let senderAHeld ← Event.new
  let senderBHeld ← Event.new
  let releaseSenders ← Event.new
  let receiverDone ← Event.new

  -- The receiver registers first on worker 0; the gate queued behind it holds the carrier, so the wake the
  -- first send queues on this carrier's lane cannot run until the caller releases it.
  e.pushPinnedRaw 0 (actorItem (← LeanIn.Task.Cancel.new) e (recvValues ch r index seq values firstDequeue 3)
    (fun _ _ => Event.signal receiverDone))
  e.pushPinnedRaw 0 (actionItem (do
    Event.signal receiverRegistered
    Event.wait releaseReceiver))
  Event.wait receiverRegistered

  -- Sender A sends the first message (there is room) and then parks on the second (the buffer is full); the
  -- gate behind its computation then holds worker 1, so the wake a receive queues cannot run on it yet.
  e.pushPinnedRaw 1 (actorItem (← LeanIn.Task.Cancel.new) e
    (senderTwo ch "req-a1" "payload-a1" "req-a2" "payload-a2" r seq sends) (fun _ _ => pure ()))
  e.pushPinnedRaw 1 (actionItem (do
    Event.signal senderAHeld
    Event.wait releaseSenders))
  Event.wait senderAHeld

  -- Sender B only starts once the first message is already queued, so its send finds the buffer full and
  -- parks. Which sender's value a receive frees room for is not asserted.
  e.pushPinnedRaw 2 (actorItem (← LeanIn.Task.Cancel.new) e
    (senderOne ch "req-b1" "payload-b1" r seq sends) (fun _ _ => pure ()))
  e.pushPinnedRaw 2 (actionItem (do
    Event.signal senderBHeld
    Event.wait releaseSenders))
  Event.wait senderBHeld

  -- One value is queued and two sends are parked. The single receiver drains; the senders are released only
  -- after its first receive is recorded.
  Event.signal releaseReceiver
  Event.wait firstDequeue
  Event.signal releaseSenders
  Event.wait values.done

  -- Every receive row is recorded now. Emit them before the `sends.done` wait so they are in place ahead of
  -- it; the assertion runs only after this process returns, by which point the close has released any parked
  -- sender and `sends.done` has fired.
  for i in [0, 1, 2] do
    say (s!"mb2|kind=recv|requestId={← r.finding (s!"recv.{i}.requestId")}" ++
      s!"|payload={← r.finding (s!"recv.{i}.payload")}" ++
      s!"|ownerTid={← r.finding (s!"recv.{i}.ownerTid")}" ++
      s!"|seq={← r.finding (s!"recv.{i}.seq")}")
  -- A receive that observed an unexpected outcome already closed the channel; closing again is a no-op,
  -- and any sender still parked here is released with `closed` so its call returns and records.
  LeanIn.Task.Sync.Channel.close ch
  Event.wait receiverDone
  Event.wait sends.done

  for id in ["req-a1", "req-a2", "req-b1"] do
    let requestId ← r.finding (s!"send.{id}.requestId")
    let payload ← r.finding (s!"send.{id}.payload")
    let order ← r.finding (s!"send.{id}.seq")
    say (s!"mb2|kind=send|requestId={requestId}|payload={payload}" ++
      s!"|result={← r.finding (s!"send.{id}.result")}|seq={order}")
  let _ ← pure w0

  carriers.stop
  carriers.join
  return 0

-- MB3 — one-shot request/reply through Join, and selection ------------------------------------------------

private abbrev ReqMsg := String × String × LeanIn.Task.Join String

private structure Slot where
  m : Std.Mutex (Option (LeanIn.Task.Task String))

private def Slot.new : IO Slot := do
  return { m := ← Std.Mutex.new (none : Option (LeanIn.Task.Task String)) }

private def Slot.put (s : Slot) (t : LeanIn.Task.Task String) : IO Unit :=
  s.m.atomically do set (some t)

private def Slot.held (s : Slot) : IO (LeanIn.Task.Task String) := do
  let held ← s.m.atomically do return (← get)
  match held with
  | some t => return t
  | none   => throw (IO.userError "the spawned task's handle was not stored")

/-- The senders' reply cells, kept by request id. The dispatcher consults this registry only when a request
was not delivered, so that sender observes a recorded outcome and stops waiting instead of parking. -/
private structure PendingEntry where
  requestId : String
  replyTo : String
  cell : LeanIn.Task.Join String

private structure Pending where
  m : Std.Mutex (List PendingEntry)

private def Pending.new : IO Pending := do
  return { m := ← Std.Mutex.new ([] : List PendingEntry) }

private def Pending.put (p : Pending) (requestId replyTo : String) (cell : LeanIn.Task.Join String) :
    IO Unit :=
  p.m.atomically do
    set (PendingEntry.mk requestId replyTo cell :: (← get).filter (fun e => e.requestId != requestId))

private def Pending.take (p : Pending) (requestId : String) : IO (Option PendingEntry) := do
  p.m.atomically do
    let entries ← get
    match entries.find? (fun e => e.requestId == requestId) with
    | some e =>
        set (entries.filter (fun x => x.requestId != requestId))
        return some e
    | none => return none

/-- What one blocking receive delivered: a request together with the first `.empty` it surfaced before
delivering, or the terminal outcome that ended the wait. -/
private inductive Received where
  | request (msg : ReqMsg) (outcome : Option String)
  | absent (outcome : String)

/-- Receive one request. A blocking receive on an open channel waits for a value, so a first `.empty` is
retried once and its observation travels with the result: it becomes the request's recorded outcome when a
value follows, or part of the absent outcome when the retry fails. `.closed` is terminal and is never retried. -/
private def recvRequest (ch : LeanIn.Task.Sync.Channel ReqMsg) : Atomic Received := do
  let first ← LeanIn.Task.Sync.Channel.recv ch
  match first with
  | .value v => pure (.request v none)
  | .closed => pure (.absent "closed")
  | .empty =>
      let second ← LeanIn.Task.Sync.Channel.recv ch
      match second with
      | .value v => pure (.request v (some "empty"))
      | .closed => pure (.absent "empty+closed")
      | .empty => pure (.absent "empty")

/-- The dispatcher: receive both requests, report, then answer in a fixed order under the caller's gates. A
request whose receive surfaced an unexpected outcome is answered with that outcome, so the sender records what
the receive path did. A request absent from both receives is answered through its registered cell with the
terminal outcome, so that sender records it and every actor finishes. -/
private def dispatcherSteps (ch : LeanIn.Task.Sync.Channel ReqMsg) (pending : Pending) (r : Rec)
    (bothReceived repliedA repliedB replyGateA replyGateB : Gate) : Atomic Unit := do
  let first ← recvRequest ch
  let second ← recvRequest ch
  let requestOf (received : Received) : Option (ReqMsg × Option String) :=
    match received with
    | .request msg outcome => some (msg, outcome)
    | .absent _ => none
  let absentOf (received : Received) : Option String :=
    match received with
    | .request _ _ => none
    | .absent outcome => some outcome
  let candidates : List (ReqMsg × Option String) :=
    (match requestOf first with | some msg => [msg] | none => []) ++
    (match requestOf second with | some msg => [msg] | none => [])
  let absentOutcome : String :=
    match (absentOf first, absentOf second) with
    | (some a, some b) => if a == b then a else a ++ "+" ++ b
    | (some a, none) => a
    | (none, some b) => b
    | (none, none) => "missing"
  let pick (id : String) : Option (ReqMsg × Option String) :=
    candidates.find? (fun pair => (pair.1).1 == id)
  let push ← localPush
  let _ ← lift (Gate.signal bothReceived)
  for id in ["req-b", "req-a"] do
    match pick id with
    | none =>
      let registered ← lift (Pending.take pending id)
      let replyTo ← (match registered with
        | some entry => pure entry.replyTo
        | none => pure "missing")
      let cell ← (match registered with
        | some entry => pure entry.cell
        | none => lift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join String)))
      let reply := "receive:" ++ absentOutcome
      let _ ← lift (r.put (s!"dispatch.{id}.replyTo") replyTo)
      let _ ← lift (if id == "req-a" then Gate.wait replyGateA else Gate.wait replyGateB)
      let _ ← lift (LeanIn.Task.Join.resolve cell push reply)
      let _ ← lift (r.put (s!"dispatch.{id}.reply") reply)
      let _ ← lift (if id == "req-a" then Gate.signal repliedA else Gate.signal repliedB)
      pure ()
    | some ((requestId, replyTo, cell), outcome) => do
      let _ ← lift (r.put (s!"dispatch.{requestId}.replyTo") replyTo)
      let _ ← lift (if requestId == "req-a" then Gate.wait replyGateA else Gate.wait replyGateB)
      let reply := match outcome with
        | some observed => "receive:" ++ observed
        | none          => "reply:" ++ requestId
      let _ ← lift (LeanIn.Task.Join.resolve cell push reply)
      let _ ← lift (r.put (s!"dispatch.{requestId}.reply") reply)
      let _ ← lift (if requestId == "req-a" then Gate.signal repliedA else Gate.signal repliedB)
      pure ()

/-- A sender: offer a request carrying its own reply cell, then await that cell. -/
private def senderSteps (ch : LeanIn.Task.Sync.Channel ReqMsg) (requestId replyTo : String)
    (cell : LeanIn.Task.Join String) (r : Rec) (sends : Countdown) : Atomic Unit := do
  let res ← LeanIn.Task.Sync.Channel.send ch (requestId, replyTo, cell)
  let _ ← lift (r.put (s!"send.{requestId}.replyTo") replyTo)
  let _ ← lift (r.put (s!"send.{requestId}.sendResult") (sendText res))
  let reply ← awaitCell cell
  let _ ← lift (r.put (s!"send.{requestId}.reply") reply)
  let _ ← lift (Countdown.one sends)
  pure ()

/-- Spawn one gated computation on the step's own carrier and store its handle. -/
private def spawnGated (slot : Slot) (gate : Gate) (value : String) (spawned : Gate) : Atomic Unit := do
  let h ← LeanIn.Task.Async.spawn (do
    let _ ← lift (Gate.wait gate)
    pure value)
  let _ ← lift (slot.put h)
  let _ ← lift (Gate.signal spawned)
  pure ()

/-- Select the first handle to become ready, then await the loser on its own cell. -/
private def selectSteps (slot1 slot2 : Slot) (r : Rec) (seq : Seq)
    (returned loserReturned : Gate) : Atomic Unit := do
  let h1 ← lift (slot1.held)
  let h2 ← lift (slot2.held)
  let (winner, value) ← LeanIn.Task.select h1 [h2]
  let order ← lift seq.next
  let _ ← lift (r.put "select.winnerIndex" (toString winner))
  let _ ← lift (r.put "select.winnerValue" value)
  let _ ← lift (r.put "select.selectSeq" (toString order))
  let _ ← lift (Gate.signal returned)
  let loser := if winner == 0 then h2 else h1
  let loserValue ← LeanIn.Task.Async.await loser
  let loserOrder ← lift seq.next
  let _ ← lift (r.put "select.loserValue" loserValue)
  let _ ← lift (r.put "select.loserSeq" (toString loserOrder))
  let _ ← lift (Gate.signal loserReturned)
  pure ()

private def runMb3 : IO UInt32 := do
  let (e, carriers, _w0, _w1, _w2, _caller) ← startActors
  let r ← Rec.new
  let seq ← Seq.new
  let pushShared := LeanIn.Runtime.sharedPush e
  let ch ← LeanIn.Task.Sync.Channel.new ReqMsg 2
  let replyCellA ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join String))
  let replyCellB ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join String))
  let pending ← Pending.new
  Pending.put pending "req-a" "reply-a" replyCellA
  Pending.put pending "req-b" "reply-b" replyCellB
  let sends ← Countdown.new 2
  let bothReceived ← Gate.new
  let repliedA ← Gate.new
  let repliedB ← Gate.new
  let replyGateA ← Gate.new
  let replyGateB ← Gate.new

  e.pushPinnedRaw 0 (actorItem (← LeanIn.Task.Cancel.new) e
    (dispatcherSteps ch pending r bothReceived repliedA repliedB replyGateA replyGateB)
    (fun _ _ => pure ()))
  e.pushPinnedRaw 1 (actorItem (← LeanIn.Task.Cancel.new) e
    (senderSteps ch "req-a" "reply-a" replyCellA r sends) (fun _ _ => pure ()))
  e.pushPinnedRaw 2 (actorItem (← LeanIn.Task.Cancel.new) e
    (senderSteps ch "req-b" "reply-b" replyCellB r sends) (fun _ _ => pure ()))

  Gate.wait bothReceived
  Gate.signal replyGateB
  Gate.wait repliedB
  Gate.signal replyGateA
  Gate.wait repliedA
  Event.wait sends.done

  -- A resolved cell keeps its first value: the second resolution is refused rather than replacing it. Only the
  -- runtime's own double-resolution error is that refusal; any other exception is a real failure and is rethrown.
  let duplicate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join String))
  let _ ← LeanIn.Task.Join.resolve duplicate pushShared "first-reply"
  let attempt ← try
    LeanIn.Task.Join.resolve duplicate pushShared "second-reply"
    pure "accepted"
  catch err =>
    match err with
    | .userError msg =>
        if msg == "Join.resolve: a task was resolved twice" then pure "refused"
        else throw err
    | _ => throw err
  let cellCtx := LeanIn.Task.Ctx.unbound (← LeanIn.Task.Cancel.new) pushShared
  LeanIn.Task.Join.onReady duplicate cellCtx (fun v _ => r.put "duplicate.observed" v)
  r.put "duplicate.attempt" attempt

  -- Selection: two gated computations on their own carriers, select on a third. The winning gate is released
  -- first; the loser stays unresolved until after select returns.
  let slot1 ← Slot.new
  let slot2 ← Slot.new
  let winnerGate ← Gate.new
  let loserGate ← Gate.new
  let h1Spawned ← Gate.new
  let h2Spawned ← Gate.new
  let selectRegistered ← Gate.new
  let selectReturned ← Gate.new
  let loserReturned ← Gate.new
  e.pushPinnedRaw 1 (actorItem (← LeanIn.Task.Cancel.new) e
    (spawnGated slot1 winnerGate "value-h1" h1Spawned) (fun _ _ => pure ()))
  e.pushPinnedRaw 2 (actorItem (← LeanIn.Task.Cancel.new) e
    (spawnGated slot2 loserGate "value-h2" h2Spawned) (fun _ _ => pure ()))
  Gate.wait h1Spawned
  Gate.wait h2Spawned
  e.pushPinnedRaw 0 (actorItem (← LeanIn.Task.Cancel.new) e
    (selectSteps slot1 slot2 r seq selectReturned loserReturned) (fun _ _ => pure ()))
  e.pushPinnedRaw 0 (actionItem (Gate.signal selectRegistered))
  Gate.wait selectRegistered
  Gate.signal winnerGate
  Gate.wait selectReturned
  r.put "select.gate2Seq" (toString (← seq.next))
  Gate.signal loserGate
  Gate.wait loserReturned

  for id in ["req-a", "req-b"] do
    let replyTo ← r.finding (s!"send.{id}.replyTo")
    say (s!"mb3|kind=sender|requestId={id}|replyTo={replyTo}" ++
      s!"|sendResult={← r.finding (s!"send.{id}.sendResult")}" ++
      s!"|reply={← r.finding (s!"send.{id}.reply")}")
  for id in ["req-a", "req-b"] do
    let replyTo ← r.finding (s!"dispatch.{id}.replyTo")
    say (s!"mb3|kind=dispatch|requestId={id}|replyTo={replyTo}" ++
      s!"|reply={← r.finding (s!"dispatch.{id}.reply")}")
  say (s!"mb3|kind=duplicate|attempt={← r.finding "duplicate.attempt"}" ++
    s!"|observed={← r.finding "duplicate.observed"}")
  say (s!"mb3|kind=select|winnerIndex={← r.finding "select.winnerIndex"}" ++
    s!"|winnerValue={← r.finding "select.winnerValue"}" ++
    s!"|loserValue={← r.finding "select.loserValue"}" ++
    s!"|selectSeq={← r.finding "select.selectSeq"}" ++
    s!"|gate2Seq={← r.finding "select.gate2Seq"}" ++
    s!"|loserSeq={← r.finding "select.loserSeq"}")

  carriers.stop
  carriers.join
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["MB1"] => runMb1
  | ["MB2"] => runMb2
  | ["MB3"] => runMb3
  | _ =>
      say "mb|usage=MB1|MB2|MB3"
      return 2

end ChannelMailboxContract

public def main (args : List String) : IO UInt32 :=
  try
    ChannelMailboxContract.main args
  catch err =>
    IO.eprintln s!"channel-mailbox-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
}

build_caller() {
  local rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
  local link="$tmp/link.rsp"
  caller_source
  bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient executable did not build" "$(tail -n 30 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
  grep -v -e 'LeanIn/Exe/TcpClient\.c\.o\.export' -e '^"-lnetuv"$' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  bounded_build lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/ChannelMailboxContract.c" \
    <"$tmp/ChannelMailboxContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/ChannelMailboxContract.c" ] ||
    setup_error "the scenario caller produced no C output" "expected a nonempty $tmp/ChannelMailboxContract.c"
  bounded_build lake env leanc -o "$tmp/channelMailboxContract" "$tmp/ChannelMailboxContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/channelMailboxContract" ] ||
    setup_error "the scenario caller was not produced" "expected $tmp/channelMailboxContract to be executable"
}

out="$tmp/caller.out"
run_caller() {
  local status
  timeout "$watchdog" "$tmp/channelMailboxContract" "$scenario" >"$out" 2>&1
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the invocation did not finish within ${watchdog}s — a bounded wait, not a check result" \
      "output: $(tail -n 20 "$out")"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: the caller exited $status" "output: $(tail -n 20 "$out")"
  fi
}

require_nat() {
  local line="$1" name="$2"
  shift 2
  local key
  for key in "$@"; do
    is_nat "$(field "$line" "$key")" ||
      setup_error "$name: field '$key' is not a decimal observation" "record: $line"
  done
}

actors_row_in() {
  local file="$1" line
  line="$(single_tag_row "$file" actors)"
  require_nat "$line" "the actors record" worker0Tid worker1Tid worker2Tid callerTid
  printf '%s' "$line"
}

failures=()
record_failure() {
  failures+=("$1")
}

# capture_check <checker> [args…] — run a checker against a control record set with a fresh failure list;
# returns 0 when the checker recorded nothing. The real run's failures are left untouched.
capture_check() {
  local saved=("${failures[@]}")
  failures=()
  "$@" >/dev/null
  local count="${#failures[@]}"
  failures=("${saved[@]}")
  [ "$count" -eq 0 ]
}

report_failures() {
  if [ "${#failures[@]}" -gt 0 ]; then
    local failure
    for failure in "${failures[@]}"; do
      printf 'channel-mailbox-contract: %s assertion failed: %s\n' "$label" "$failure"
    done
    exit 1
  fi
  printf 'channel-mailbox-contract|%s|ok\n' "$label"
}

# MB1 checks ----------------------------------------------------------------------------------------------

mb1_check_rows() {
  local file="$1" payload row
  [ "$(line_count "$(records "$file" mb1)")" -eq 8 ] ||
    setup_error "MB1: expected eight step records" "file: $file"
  [ "$(field "$(single_row "$file" mb1 step empty)" result)" = "empty" ] ||
    record_failure "MB1 empty: the empty read did not report 'empty' (reported '$(field "$(single_row "$file" mb1 step empty)" result)')"
  row="$(single_row "$file" mb1 step send-first)"
  payload="$(field "$row" payload)"
  [ -n "$payload" ] || setup_error "MB1 send-first: the record names no payload" "record: $row"
  [ "$(field "$row" result)" = "sent" ] ||
    record_failure "MB1 send-first: the first send did not report 'sent' (reported '$(field "$row" result)')"
  [ "$(field "$(single_row "$file" mb1 step send-full)" result)" = "full" ] ||
    record_failure "MB1 send-full: the send into a full channel did not report 'full' (reported '$(field "$(single_row "$file" mb1 step send-full)" result)')"
  [ "$(field "$(single_row "$file" mb1 step close)" result)" = "ok" ] ||
    record_failure "MB1 close: the close did not complete"
  [ "$(field "$(single_row "$file" mb1 step read-queued)" result)" = "value:$payload" ] ||
    record_failure "MB1 read-queued: the queued read returned '$(field "$(single_row "$file" mb1 step read-queued)" result)' but the first send carried '$payload'"
  [ "$(field "$(single_row "$file" mb1 step read-drained)" result)" = "closed" ] ||
    record_failure "MB1 read-drained: the drained read did not report 'closed' (reported '$(field "$(single_row "$file" mb1 step read-drained)" result)')"
  [ "$(field "$(single_row "$file" mb1 step send-late)" result)" = "closed" ] ||
    record_failure "MB1 send-late: the send after close did not report 'closed' (reported '$(field "$(single_row "$file" mb1 step send-late)" result)')"
  [ "$(field "$(single_row "$file" mb1 step close-again)" result)" = "ok" ] ||
    record_failure "MB1 close-again: the repeated close did not complete"
}

write_mb1_control() {
  local mode="$1" dest="$2" row current replacement mutated output=""
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    case "$mode" in
      permute) output+="$(permute_row "$row")"$'\n' ;;
      mutate)
        if [ "$(field "$row" step)" = "read-queued" ]; then
          current="$(field "$row" result)"
          replacement="value:message-2"
          [ "$current" != "$replacement" ] || replacement="value:message-3"
          mutated="${row/result=$current/result=$replacement}"
          [ "$mutated" != "$row" ] ||
            setup_error "MB1: the checker control's mutation changed nothing" "row: $row"
          output+="$mutated"$'\n'
        else
          output+="$row"$'\n'
        fi
        ;;
    esac
  done < <(records "$out" mb1)
  printf '%s' "$output" >"$dest"
}

run_mb1() {
  write_mb1_control permute "$tmp/mb1-permute.txt"
  if ! capture_check mb1_check_rows "$tmp/mb1-permute.txt"; then
    setup_error "MB1: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_mb1_control mutate "$tmp/mb1-mutate.txt"
  if capture_check mb1_check_rows "$tmp/mb1-mutate.txt"; then
    setup_error "MB1: the checker accepted a queued read whose recorded result no longer names the sent payload" \
      "the queued-read assertion must bind the result to the first send's payload field"
  fi
  mb1_check_rows "$out"
}

# MB2 checks ----------------------------------------------------------------------------------------------

mb2_check_rows() {
  local file="$1" actors w0 w1 w2 sends recvs n_s n_r row other
  actors="$(actors_row_in "$file")"
  w0="$(field "$actors" worker0Tid)"
  w1="$(field "$actors" worker1Tid)"
  w2="$(field "$actors" worker2Tid)"
  [ "$w0" != "$w1" ] && [ "$w0" != "$w2" ] && [ "$w1" != "$w2" ] ||
    record_failure "MB2: the actors record repeats a carrier thread id (worker0Tid=$w0, worker1Tid=$w1, worker2Tid=$w2)"

  sends="$(rows_field "$file" mb2 kind send)"
  recvs="$(rows_field "$file" mb2 kind recv)"
  n_s="$(line_count "$sends")"
  n_r="$(line_count "$recvs")"
  [ "$n_s" -eq 3 ] || setup_error "MB2: expected three send records (found $n_s)" "file: $file"
  [ "$n_r" -eq 3 ] || setup_error "MB2: expected three receive records (found $n_r)" "file: $file"

  local -a send_rows recv_rows
  mapfile -t send_rows <<<"$sends"
  mapfile -t recv_rows <<<"$recvs"

  local request_id payload result
  for row in "${send_rows[@]}"; do
    [ -n "$row" ] || continue
    require_nat "$row" "MB2's send record" seq
    request_id="$(field "$row" requestId)"
    payload="$(field "$row" payload)"
    result="$(field "$row" result)"
    [ -n "$request_id" ] && [ -n "$payload" ] ||
      setup_error "MB2 send: a record names no requestId or payload" "record: $row"
    [ "$result" = "sent" ] ||
      record_failure "MB2 send $request_id: the send returned '$result', expected 'sent'"
  done
  for row in "${recv_rows[@]}"; do
    [ -n "$row" ] || continue
    require_nat "$row" "MB2's receive record" ownerTid seq
    [ "$(field "$row" ownerTid)" = "$w0" ] ||
      record_failure "MB2 recv: the receive ran on thread $(field "$row" ownerTid), not the receiver carrier $w0"
    [ -n "$(field "$row" requestId)" ] && [ -n "$(field "$row" payload)" ] ||
      setup_error "MB2 recv: a record names no requestId or payload" "record: $row"
  done

  # Every request id and payload is unique across the sends.
  local duplicated
  duplicated="$(for row in "${send_rows[@]}"; do field "$row" requestId; done | sort | uniq -d)"
  [ -z "$duplicated" ] ||
    record_failure "MB2: a request id is sent twice ($duplicated)"
  duplicated="$(for row in "${send_rows[@]}"; do field "$row" payload; done | sort | uniq -d)"
  [ -z "$duplicated" ] ||
    record_failure "MB2: a payload is sent twice ($duplicated)"

  # Exactly one send completed before the first receive was recorded, and it carried the value that read
  # carried: that is the backpressure the capacity exerts, with no claim about which parked sender wins.
  local first_seq="" first_request="" first_payload=""
  for row in "${recv_rows[@]}"; do
    local s
    s="$(field "$row" seq)"
    if [ -z "$first_seq" ] || [ "$s" -lt "$first_seq" ]; then
      first_seq="$s"
      first_request="$(field "$row" requestId)"
      first_payload="$(field "$row" payload)"
    fi
  done
  local before=0 before_row=""
  for row in "${send_rows[@]}"; do
    if [ "$(field "$row" seq)" -lt "$first_seq" ]; then
      before=$((before + 1))
      before_row="$row"
    fi
  done
  [ "$before" -eq 1 ] ||
    record_failure "MB2: $before sends completed before the first receive, expected exactly one"
  if [ -n "$before_row" ]; then
    [ "$(field "$before_row" requestId)" = "$first_request" ] &&
      [ "$(field "$before_row" payload)" = "$first_payload" ] ||
      record_failure "MB2: the send completed before the first receive carried '$(field "$before_row" requestId)'/'$(field "$before_row" payload)' but the receiver read '$first_request'/'$first_payload'"
  fi

  # Each send is matched by exactly one receive record naming the same request id and payload, and the
  # converse: the receive is not paired by token presence in joined output.
  local matched
  for row in "${send_rows[@]}"; do
    matched=0
    for other in "${recv_rows[@]}"; do
      if [ "$(field "$other" requestId)" = "$(field "$row" requestId)" ] &&
        [ "$(field "$other" payload)" = "$(field "$row" payload)" ]; then
        matched=$((matched + 1))
      fi
    done
    [ "$matched" -eq 1 ] ||
      record_failure "MB2: the send for $(field "$row" requestId) is matched by $matched receive records, expected exactly one"
  done
  for row in "${recv_rows[@]}"; do
    matched=0
    for other in "${send_rows[@]}"; do
      if [ "$(field "$other" requestId)" = "$(field "$row" requestId)" ] &&
        [ "$(field "$other" payload)" = "$(field "$row" payload)" ]; then
        matched=$((matched + 1))
      fi
    done
    [ "$matched" -eq 1 ] ||
      record_failure "MB2: the receive of $(field "$row" requestId) is matched by $matched send records, expected exactly one"
  done
}

write_mb2_control() {
  local mode="$1" dest="$2" actors sends recvs row output="" i n
  actors="$(single_tag_row "$out" actors)"
  sends="$(rows_field "$out" mb2 kind send)"
  recvs="$(rows_field "$out" mb2 kind recv)"
  output+="$actors"$'\n'
  local -a send_rows recv_rows reqs
  mapfile -t send_rows <<<"$sends"
  mapfile -t recv_rows <<<"$recvs"
  case "$mode" in
    permute)
      for row in "${send_rows[@]}" "${recv_rows[@]}"; do
        [ -n "$row" ] && output+="$(permute_row "$row")"$'\n'
      done
      ;;
    mutate)
      [ "${#recv_rows[@]}" -eq 3 ] ||
        setup_error "MB2 control: expected three receive records to mutate" "file: $out"
      for row in "${send_rows[@]}"; do
        [ -n "$row" ] && output+="$row"$'\n'
      done
      for row in "${recv_rows[@]}"; do reqs+=("$(field "$row" requestId)"); done
      n="${#recv_rows[@]}"
      for ((i = 0; i < n; i++)); do
        row="${recv_rows[$i]}"
        local current replacement mutated
        current="${reqs[$i]}"
        replacement="${reqs[$(((i + 1) % n))]}"
        mutated="${row/requestId=$current/requestId=$replacement}"
        [ "$mutated" != "$row" ] ||
          setup_error "MB2 control: the request-id mutation changed nothing" "row: $row"
        output+="$mutated"$'\n'
      done
      ;;
  esac
  printf '%s' "$output" >"$dest"
}

run_mb2() {
  # The controls assume a well-formed record set. Check the run first; when it already records failed
  # assertions, a control built from those records would fail its own premise and turn them into a setup
  # error, so report the run's assertions instead of the control's.
  mb2_check_rows "$out"
  [ "${#failures[@]}" -eq 0 ] || return 0
  write_mb2_control permute "$tmp/mb2-permute.txt"
  if ! capture_check mb2_check_rows "$tmp/mb2-permute.txt"; then
    setup_error "MB2: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_mb2_control mutate "$tmp/mb2-mutate.txt"
  if capture_check mb2_check_rows "$tmp/mb2-mutate.txt"; then
    setup_error "MB2: the checker accepted a receive record whose request id was changed" \
      "the relation must bind each request id to the payload the same send carried"
  fi
}

# MB3 checks ----------------------------------------------------------------------------------------------

mb3_check_rows() {
  local file="$1" senders dispatches dup sel row other request_id reply_to reply matched
  actors_row_in "$file" >/dev/null
  senders="$(rows_field "$file" mb3 kind sender)"
  dispatches="$(rows_field "$file" mb3 kind dispatch)"
  local n_senders n_dispatches
  n_senders="$(line_count "$senders")"
  n_dispatches="$(line_count "$dispatches")"
  [ "$n_senders" -eq 2 ] ||
    setup_error "MB3: expected two sender records (found $n_senders)" "file: $file"
  [ "$n_dispatches" -eq 2 ] ||
    setup_error "MB3: expected two dispatcher records (found $n_dispatches)" "file: $file"
  dup="$(single_row "$file" mb3 kind duplicate)"
  sel="$(single_row "$file" mb3 kind select)"

  [ "$(field "$dup" attempt)" = "refused" ] ||
    record_failure "MB3 duplicate: the second resolution was '$(field "$dup" attempt)', expected 'refused'"
  [ "$(field "$dup" observed)" = "first-reply" ] ||
    record_failure "MB3 duplicate: the cell was observed as '$(field "$dup" observed)', expected the first resolution 'first-reply'"

  require_nat "$sel" "MB3's select record" winnerIndex selectSeq gate2Seq loserSeq
  [ "$(field "$sel" winnerIndex)" = "0" ] ||
    record_failure "MB3 select: the winner index was '$(field "$sel" winnerIndex)', expected 0 (the handle whose gate was released first)"
  [ "$(field "$sel" winnerValue)" = "value-h1" ] ||
    record_failure "MB3 select: the winner's value was '$(field "$sel" winnerValue)', expected 'value-h1'"
  [ "$(field "$sel" loserValue)" = "value-h2" ] ||
    record_failure "MB3 select: the losing handle returned '$(field "$sel" loserValue)' when awaited, expected its own 'value-h2'"
  [ "$(field "$sel" winnerValue)" != "$(field "$sel" loserValue)" ] ||
    record_failure "MB3 select: the winner and the loser reported one value"
  [ "$(field "$sel" selectSeq)" -lt "$(field "$sel" gate2Seq)" ] ||
    record_failure "MB3 select: the losing gate was released before select returned (selectSeq=$(field "$sel" selectSeq), gate2Seq=$(field "$sel" gate2Seq))"
  [ "$(field "$sel" gate2Seq)" -lt "$(field "$sel" loserSeq)" ] ||
    record_failure "MB3 select: the losing handle completed before its gate was released (gate2Seq=$(field "$sel" gate2Seq), loserSeq=$(field "$sel" loserSeq))"

  local -a sender_rows dispatch_rows
  mapfile -t sender_rows <<<"$senders"
  mapfile -t dispatch_rows <<<"$dispatches"
  for row in "${sender_rows[@]}"; do
    [ -n "$row" ] || continue
    request_id="$(field "$row" requestId)"
    reply_to="$(field "$row" replyTo)"
    reply="$(field "$row" reply)"
    [ -n "$request_id" ] && [ -n "$reply_to" ] ||
      setup_error "MB3 sender: a record names no requestId or replyTo" "record: $row"
    [ "$(field "$row" sendResult)" = "sent" ] ||
      record_failure "MB3 sender $request_id: the request send returned '$(field "$row" sendResult)', expected 'sent'"
    [ "$reply" = "reply:$request_id" ] ||
      record_failure "MB3 sender $request_id: the reply was '$reply', expected 'reply:$request_id'"
    matched=0
    for other in "${dispatch_rows[@]}"; do
      [ "$(field "$other" requestId)" = "$request_id" ] && matched=$((matched + 1))
    done
    [ "$matched" -eq 1 ] ||
      record_failure "MB3 sender $request_id: $matched dispatcher records name that request, expected exactly one"
    if [ "$matched" -eq 1 ]; then
      for other in "${dispatch_rows[@]}"; do
        if [ "$(field "$other" requestId)" = "$request_id" ]; then
          [ "$(field "$other" replyTo)" = "$reply_to" ] ||
            record_failure "MB3 sender $request_id: the dispatcher replied to '$(field "$other" replyTo)', the sender's own cell is '$reply_to'"
          [ "$(field "$other" reply)" = "$reply" ] ||
            record_failure "MB3 sender $request_id: the dispatcher's reply field is '$(field "$other" reply)', the sender observed '$reply'"
        fi
      done
    fi
  done
  local duplicated
  duplicated="$(for row in "${dispatch_rows[@]}"; do field "$row" requestId; done | sort | uniq -d)"
  [ -z "$duplicated" ] ||
    record_failure "MB3: the dispatcher answered one request id twice ($duplicated)"
}

write_mb3_control() {
  local mode="$1" dest="$2" actors senders dispatches dup sel row output="" i n
  actors="$(single_tag_row "$out" actors)"
  senders="$(rows_field "$out" mb3 kind sender)"
  dispatches="$(rows_field "$out" mb3 kind dispatch)"
  dup="$(single_row "$out" mb3 kind duplicate)"
  sel="$(single_row "$out" mb3 kind select)"
  output+="$actors"$'\n'
  local -a sender_rows dispatch_rows
  mapfile -t sender_rows <<<"$senders"
  mapfile -t dispatch_rows <<<"$dispatches"
  case "$mode" in
    permute)
      for row in "${sender_rows[@]}" "${dispatch_rows[@]}" "$dup" "$sel"; do
        [ -n "$row" ] && output+="$(permute_row "$row")"$'\n'
      done
      ;;
    mutate)
      n="${#dispatch_rows[@]}"
      [ "$n" -ge 2 ] ||
        setup_error "MB3 control: expected two dispatcher records to mutate" "file: $out"
      for row in "${sender_rows[@]}"; do
        [ -n "$row" ] && output+="$row"$'\n'
      done
      local target other mutated
      target="$(field "${dispatch_rows[0]}" replyTo)"
      other="$(field "${dispatch_rows[1]}" replyTo)"
      for ((i = 0; i < n; i++)); do
        row="${dispatch_rows[$i]}"
        if [ "$i" -eq 0 ]; then
          mutated="${row/replyTo=$target/replyTo=$other}"
          [ "$mutated" != "$row" ] ||
            setup_error "MB3 control: the replyTo mutation changed nothing" "row: $row"
          output+="$mutated"$'\n'
        else
          output+="$row"$'\n'
        fi
      done
      output+="$dup"$'\n'"$sel"$'\n'
      ;;
  esac
  printf '%s' "$output" >"$dest"
}

run_mb3() {
  write_mb3_control permute "$tmp/mb3-permute.txt"
  if ! capture_check mb3_check_rows "$tmp/mb3-permute.txt"; then
    setup_error "MB3: the checker rejected a field-order permutation of a well-formed record set" \
      "the parser must address records by field, not by position"
  fi
  write_mb3_control mutate "$tmp/mb3-mutate.txt"
  if capture_check mb3_check_rows "$tmp/mb3-mutate.txt"; then
    setup_error "MB3: the checker accepted a dispatcher record whose replyTo names the other request's cell" \
      "the relation must bind the reply to the request that carries that replyTo"
  fi
  mb3_check_rows "$out"
}

build_caller
run_caller

case "$scenario" in
  MB1) run_mb1 ;;
  MB2) run_mb2 ;;
  MB3) run_mb3 ;;
esac

report_failures

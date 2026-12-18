#!/usr/bin/env bash
#
# Behaviour check for the compiled awaited-item guard: a compiled `async def` child machine spawned on the
# LeanIn executor catches a raw `IO.Error` thrown by a caller-supplied `Task.Async` operation it awaits through
# `LeanIn.Async.awaitOp`, routes the failure into the machine's failure channel, runs its top-level `finally do`
# finalizer before delivery, settles the child handle before the enclosing `Task.select`/`Runtime.Leaf.race`
# returns, and leaves no unsettled child handle. See tests/compiled-item-guard-contract.md.
#
# Setup and build are bounded and performed inside the fixture with `lake build controls`; no external
# service, socket, network, live clock or tracked helper file is used. The temporary Lean caller is compiled
# and linked against the tree the fixture sits in with the `controls` link response, like the other contract
# fixtures.
#
# Usage, from the repository root:
#   nix develop -c bash tests/compiled-item-guard-contract.sh CIG1
#   nix develop -c bash tests/compiled-item-guard-contract.sh CIG2
#   nix develop -c bash tests/compiled-item-guard-contract.sh CIG3
#
# Exit: 0 when the selected scenario's record and same-run controls hold; 1 when the scenario's own Then fails;
# 2 on a setup error (build, compile, link, run, watchdog, missing/repeated/malformed record, or a detector
# self-control that did not accept the canonical record or reject a near miss).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_COMPILED_ITEM_GUARD_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_COMPILED_ITEM_GUARD_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  CIG1 | CIG2 | CIG3) ;;
  *)
    printf 'setup error: usage: %s CIG1|CIG2|CIG3\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'compiled-item-guard-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'compiled-item-guard-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the single nonempty `key=value` member of a `|`-separated record.
field() {
  local rec="$1" key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
      "$key="*)
        n=$((n + 1))
        val="${tok#"$key="}"
        ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# record_is <body> <key>... — true when the record body splits into exactly those keys, in that order, each
# nonempty and unique. An extra, missing, reordered, duplicated or empty field is rejected.
record_is() {
  local body="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
      "$k="?*) : ;;
      *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(printf '%s\n' "$body" | tr '|' '\n')
  [ "$n" -eq "${#want[@]}" ]
}

require_shape() {
  local rec="$1" head="$2"
  shift 2
  [ "${rec%%|*}" = "$head" ] ||
    setup_error "$scenario record has the wrong prefix" "record: $rec"
  record_is "${rec#*|}" "$@" ||
    setup_error "$scenario: the record is not the fixture's shape" \
      "expected exactly the fields: $*" "record: $rec"
}

require_nats() {
  local rec="$1" what="$2"
  shift 2
  local key val
  for key in "$@"; do
    val="$(field "$rec" "$key")" ||
      setup_error "$what: field '$key' is absent or repeated" "record: $rec"
    is_nat "$val" ||
      setup_error "$what: field '$key' is not a decimal observation (got '$val')" "record: $rec"
  done
}

require_enums() {
  local rec="$1" what="$2"
  shift 2
  local spec key val allowed option ok
  for spec in "$@"; do
    key="${spec%%=*}"
    allowed="${spec#*=}"
    val="$(field "$rec" "$key")" ||
      setup_error "$what: field '$key' is absent or repeated" "record: $rec"
    ok=0
    IFS='/' read -r -a options <<<"$allowed"
    for option in "${options[@]}"; do
      if [ "$val" = "$option" ]; then ok=1; break; fi
    done
    [ "$ok" -eq 1 ] ||
      setup_error "$what: field '$key' has value '$val' outside its closed set ($allowed)" "record: $rec"
  done
}

expect_eq() {
  local rec="$1" key="$2" expected="$3" what="$4"
  local val
  val="$(field "$rec" "$key")" ||
    setup_error "$scenario: field '$key' is absent or repeated" "record: $rec"
  [ "$val" = "$expected" ] ||
    assertion_failed "$what: $key was '$val', not '$expected'" "record: $rec"
}

expect_bound_eq() {
  local rec="$1" key="$2" boundKey="$3" what="$4"
  local val bound
  val="$(field "$rec" "$key")" ||
    setup_error "$scenario: field '$key' is absent or repeated" "record: $rec"
  bound="$(field "$rec" "$boundKey")" ||
    setup_error "$scenario: field '$boundKey' is absent or repeated" "record: $rec"
  [ "$val" = "$bound" ] ||
    assertion_failed "$what: $key '$val' does not equal $boundKey '$bound'" "record: $rec"
}

expect_lt() {
  local rec="$1" left="$2" right="$3" what="$4"
  local l r
  l="$(field "$rec" "$left")" ||
    setup_error "$scenario: field '$left' is absent or repeated" "record: $rec"
  r="$(field "$rec" "$right")" ||
    setup_error "$scenario: field '$right' is absent or repeated" "record: $rec"
  is_nat "$l" && is_nat "$r" ||
    setup_error "$scenario: '$left' or '$right' is not decimal" "record: $rec"
  [ "$l" -lt "$r" ] ||
    assertion_failed "$what: $left ($l) is not before $right ($r)" "record: $rec"
}

# ----------------------------------------------------------------------------------------------------------
# Lean fixture source. All public APIs used here exist at base aa369d03d5466ddd944d6def7c1df6986905e923.
# ----------------------------------------------------------------------------------------------------------
helper_source() {
  cat >"$tmp/CompiledItemGuardContract.lean" <<'LEAN'
module

import LeanIn.Async
import LeanIn.Async.Op
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Leaf
import LeanIn.Task.Basic
import LeanIn.Task.Sync
import LeanIn.Sched.Executor

open LeanIn

namespace CigContract

/-- The observable shape of one child-handle observation. Every relation asserted by the shell compares two
fields of the same record; the payload fields are the same-run source those messages are bound to. -/
private structure ObsOutcome where
  payload : String
  escaped : String := "no"
  escapeKind : String := "none"
  escapeMessage : String := "none"
  enclosing : String := "task.select"
  returned : String := "no"
  winnerIndex : String := "0"
  valueChannel : String := "none"
  valueKind : String := "none"
  valueMessage : String := "none"
  settledAtReturn : String := "no"
  handleChannel : String := "none"
  handleKind : String := "none"
  handleMessage : String := "none"
  waiterCount : String := "0"
  leakedChildren : String := "0"
  finalizerCount : String := "0"
  finalizerSeq : String := "0"
  returnSeq : String := "0"

private def ObsOutcome.initial (payload enclosing : String) : ObsOutcome :=
  { payload := payload, enclosing := enclosing }

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

/-- The per-observation finalizer counter and sequence, plus the return-sequence generator. The compiled child's
top-level `finally do` finalizer receives this value as an authored parameter. -/
private structure RunTrack where
  finCount : Std.Mutex Nat
  finSeq   : Std.Mutex Nat
  retSeq   : Std.Mutex Nat
  gen      : Std.Mutex Nat

private def RunTrack.new : IO RunTrack := do
  return { finCount := ← Std.Mutex.new 0, finSeq := ← Std.Mutex.new 0,
           retSeq := ← Std.Mutex.new 0, gen := ← Std.Mutex.new 0 }

private def RunTrack.next (t : RunTrack) : IO Nat :=
  t.gen.atomically do
    let n ← get
    set (n + 1)
    pure (n + 1)

private def RunTrack.finalizerStep (t : RunTrack) : IO Unit := do
  let _ ← t.finCount.atomically do
    let n ← get
    set (n + 1)
    pure (n + 1)
  let s ← t.next
  t.finSeq.atomically do set s

private def RunTrack.noteReturn (t : RunTrack) : IO Nat := do
  let s ← t.next
  t.retSeq.atomically do set s
  pure s

private def RunTrack.count (t : RunTrack) : IO Nat :=
  t.finCount.atomically do pure (← get)

private def RunTrack.finSeqVal (t : RunTrack) : IO Nat :=
  t.finSeq.atomically do pure (← get)

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit :=
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.putMany (r : Rec) (pairs : List (String × String)) : IO Unit := do
  for (k, v) in pairs do
    r.put k v

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def Rec.rowLine (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def exceptFields (v : Except IO.Error String) : String × String × String × String :=
  match v with
  | .ok s    => ("ok", s, "none", "none")
  | .error e => ("error", "none", errorKind e, errorText e)

private def handleFields (hv : Option (Except IO.Error String)) :
    String × String × String × String :=
  match hv with
  | none => ("none", "none", "none", "no")
  | some v =>
      let (ch, _, kind, msg) := exceptFields v
      (ch, kind, msg, "yes")

private abbrev SubjectHandle := LeanIn.Task.Task (Except IO.Error String)
private abbrev SenderHandle := LeanIn.Task.Task Unit

private structure Obs where
  payload    : String
  enclosing  : String
  track      : RunTrack
  slot       : Std.Mutex (Option SubjectHandle)
  senderSlot : Std.Mutex (Option SenderHandle)
  outcome    : Std.Mutex ObsOutcome

private def Obs.new (payload enclosing : String) : IO Obs := do
  return {
    payload := payload,
    enclosing := enclosing,
    track := ← RunTrack.new,
    slot := ← Std.Mutex.new (none : Option SubjectHandle),
    senderSlot := ← Std.Mutex.new (none : Option SenderHandle),
    outcome := ← Std.Mutex.new (ObsOutcome.initial payload enclosing)
  }

private def Obs.storeSubject (obs : Obs) (h : SubjectHandle) : IO Unit :=
  obs.slot.atomically do set (some h)

private def Obs.storeSender (obs : Obs) (h : SenderHandle) : IO Unit :=
  obs.senderSlot.atomically do set (some h)

private def Obs.modify (obs : Obs) (f : ObsOutcome → ObsOutcome) : IO Unit :=
  obs.outcome.atomically do set (f (← get))

private def Obs.countLeaked (obs : Obs) : IO Nat := do
  let mut n := 0
  match ← obs.slot.atomically do pure (← get) with
  | some h =>
      match ← LeanIn.Task.Join.value? h.cell with
      | none => n := n + 1
      | some _ => pure ()
  | none => pure ()
  match ← obs.senderSlot.atomically do pure (← get) with
  | some h =>
      match ← LeanIn.Task.Join.value? h.cell with
      | none => n := n + 1
      | some _ => pure ()
  | none => pure ()
  pure n

private def Obs.recordReturn (obs : Obs) (enclosing : String) (idx : Nat)
    (v : Except IO.Error String) (h : SubjectHandle) : IO Unit := do
  let hv ← LeanIn.Task.Join.value? h.cell
  let wc ← LeanIn.Task.Join.waiterCount h.cell
  let retSeq ← obs.track.noteReturn
  let fc ← obs.track.count
  let fs ← obs.track.finSeqVal
  let leaked ← obs.countLeaked
  let (ch, _val, kind, msg) := exceptFields v
  let (hch, hkind, hmsg, settled) := handleFields hv
  obs.modify fun o => { o with
    escaped := "no"
    escapeKind := "none"
    escapeMessage := "none"
    enclosing := enclosing
    returned := "yes"
    winnerIndex := toString idx
    valueChannel := ch
    valueKind := kind
    valueMessage := msg
    settledAtReturn := settled
    handleChannel := hch
    handleKind := hkind
    handleMessage := hmsg
    waiterCount := toString wc
    leakedChildren := toString leaked
    finalizerCount := toString fc
    finalizerSeq := toString fs
    returnSeq := toString retSeq }

private def Obs.observeEscape (obs : Obs) (err : IO.Error) : IO Unit := do
  let leaked ← obs.countLeaked
  match ← obs.slot.atomically do pure (← get) with
  | none =>
      obs.modify fun o => { o with
        escaped := "yes"
        escapeKind := errorKind err
        escapeMessage := errorText err
        returned := "no"
        settledAtReturn := "no"
        handleChannel := "none"
        handleKind := "none"
        handleMessage := "none"
        waiterCount := "0"
        leakedChildren := toString leaked }
  | some h =>
      let hv ← LeanIn.Task.Join.value? h.cell
      let wc ← LeanIn.Task.Join.waiterCount h.cell
      let (hch, hkind, hmsg, settled) := handleFields hv
      obs.modify fun o => { o with
        escaped := "yes"
        escapeKind := errorKind err
        escapeMessage := errorText err
        returned := "no"
        settledAtReturn := settled
        handleChannel := hch
        handleKind := hkind
        handleMessage := hmsg
        waiterCount := toString wc
        leakedChildren := toString leaked }

private def newExecutor : IO (Sched.Executor LeanIn.Task.Item 256) :=
  Sched.Executor.new LeanIn.Task.Item 256 1

private def observeRun (obs : Obs) (e : Sched.Executor LeanIn.Task.Item 256)
    (program : LeanIn.Task.Async Unit) : IO Unit := do
  try
    let _ ← LeanIn.Runtime.runFresh e program
    pure ()
  catch err =>
    obs.observeEscape err

/-- The compiled child machine: awaits its caller-supplied `Task.Async` operation through the compiled
`LeanIn.Async.awaitOp` lowering and carries a top-level finalizer that records count and sequence. -/
async def cigChild (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (op : LeanIn.Task.EAsync IO.Error Unit) (okValue : String) (track : RunTrack) : String := do
  finally do
    (do track.finalizerStep)
    return ()
  let r : Except IO.Error Unit := await (LeanIn.Async.awaitOp push op)
  match r with
  | .ok () => return okValue
  | .error e => throw e

/-- The scripted abort control's child: its `Op.send` transport error must reach the inherited abort
destination directly, never a typed catch handler. -/
async def cigAbortChild (iface : LeanIn.Async.Op.Interface) : Unit := do
  let r : Except IO.Error Unit := await (LeanIn.Async.Op.send iface "cig3-abort".toUTF8)
  match r with
  | .ok () => return ()
  | .error e => throw e

async def cigAbortParent (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (iface : LeanIn.Async.Op.Interface) (typedCounter : Std.Mutex Nat) : Unit := do
  try
    let _r : Unit := await (cigAbortChild.spawnAwait push iface)
    return ()
  catch _ =>
    (do
      typedCounter.atomically do
        let n ← get
        set (n + 1))
    return ()

private def bumpCounter (c : Std.Mutex Nat) : IO Unit :=
  c.atomically do
    let n ← get
    set (n + 1)

private def okOp : LeanIn.Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => k (.ok ()) ctx⟩

private def typedOp (payload : String) : LeanIn.Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => k (.error (IO.userError payload)) ctx⟩

private def synchronousThrowOp (payload : String) : LeanIn.Task.EAsync IO.Error Unit :=
  ⟨fun _ _ => throw (IO.userError payload)⟩

/-- Wait on a public Join cell from a hand-written computation: the same register-or-run rule `Async.await` uses. -/
private def awaitJoin (j : LeanIn.Task.Join Unit) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
      match ← LeanIn.Task.Join.value? j with
      | some () => k () ctx
      | none    => LeanIn.Task.Join.onReady j ctx k⟩

/-- The resumed subject: park `Channel.recv` on the empty capacity-1 channel, signal the sender gate once the
receiver has actually parked, then throw raw from the resumed continuation. The gate makes the sender's send run
after the park regardless of the single-cardinal local-queue slot order. -/
private def channelRecvThrowOp (ch : LeanIn.Task.Sync.Channel Unit)
    (parked : LeanIn.Task.Join Unit) (gatePush : LeanIn.Task.Item → BaseIO Unit)
    (payload : String) : LeanIn.Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
      (LeanIn.Task.Sync.Channel.recv ch).step
        (fun r ctx' => do
          match r with
          | .value () => throw (IO.userError payload)
          | .empty => k (.ok ()) ctx'
          | .closed => k (.ok ()) ctx')
        ctx
      let _ ← LeanIn.Task.Join.resolveFirst? parked gatePush ()
      pure ()⟩

private def senderProgram (ch : LeanIn.Task.Sync.Channel Unit)
    (parked : LeanIn.Task.Join Unit) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
      (awaitJoin parked).step
        (fun () ctx' => do
          (LeanIn.Task.Sync.Channel.send ch ()).step
            (fun _ ctx'' => k () ctx'') ctx')
        ctx⟩

private def routePushOp
    (selectRoute : LeanIn.Task.Ctx → LeanIn.Task.Item → BaseIO Unit) (payload : String) :
    LeanIn.Task.EAsync IO.Error Unit :=
  ⟨fun _ ctx => do
      let item : LeanIn.Task.Item :=
        LeanIn.Task.Item.ofAction (throw (IO.userError payload))
      selectRoute ctx item⟩

private def runNormalControl (okValue : String) (rec : Rec)
    (channelKey valueKey countKey : String) : IO Unit := do
  let e ← newExecutor
  let track ← RunTrack.new
  let res ← Std.Mutex.new (none : Option (String × String))
  let push := LeanIn.Runtime.sharedPush e
  let program : LeanIn.Task.Async Unit := do
    let h ← LeanIn.Task.Async.spawn (cigChild () push okOp okValue track)
    let (_, v) ← LeanIn.Task.select h []
    let (ch, val, _, _) := exceptFields v
    LeanIn.Task.Async.ofIO (res.atomically do set (some (ch, val)))
  try
    let _ ← LeanIn.Runtime.runFresh e program
    let fc ← track.count
    match ← res.atomically do pure (← get) with
    | some (ch, val) =>
        rec.put channelKey ch
        rec.put valueKey val
        rec.put countKey (toString fc)
    | none =>
        rec.put channelKey "none"
        rec.put valueKey "none"
        rec.put countKey (toString fc)
  catch _ =>
    let fc ← track.count
    rec.put channelKey "none"
    rec.put valueKey "none"
    rec.put countKey (toString fc)

private def runTypedControl (typedPayload : String) (rec : Rec) : IO Unit := do
  let e ← newExecutor
  let track ← RunTrack.new
  let res ← Std.Mutex.new (none : Option (String × String × String))
  let push := LeanIn.Runtime.sharedPush e
  let program : LeanIn.Task.Async Unit := do
    let h ← LeanIn.Task.Async.spawn (cigChild () push (typedOp typedPayload) "unused" track)
    let (_, v) ← LeanIn.Task.select h []
    let (ch, _, kind, msg) := exceptFields v
    LeanIn.Task.Async.ofIO (res.atomically do set (some (ch, kind, msg)))
  try
    let _ ← LeanIn.Runtime.runFresh e program
    let fc ← track.count
    match ← res.atomically do pure (← get) with
    | some (ch, kind, msg) =>
        rec.put "typedChannel" ch
        rec.put "typedKind" kind
        rec.put "typedMessage" msg
        rec.put "typedFinalizerCount" (toString fc)
    | none =>
        rec.put "typedChannel" "none"
        rec.put "typedKind" "none"
        rec.put "typedMessage" "none"
        rec.put "typedFinalizerCount" (toString fc)
  catch _ =>
    let fc ← track.count
    rec.put "typedChannel" "none"
    rec.put "typedKind" "none"
    rec.put "typedMessage" "none"
    rec.put "typedFinalizerCount" (toString fc)

private def runCancelControl (rec : Rec) : IO Unit := do
  let e ← newExecutor
  let track ← RunTrack.new
  let res ← Std.Mutex.new (none : Option (String × String × String))
  let push := LeanIn.Runtime.sharedPush e
  let cancelPayload := "cig2-cancel-payload"
  let parked ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let parkOp : LeanIn.Task.EAsync IO.Error Unit :=
    ⟨fun _ _ => do
        let _ ← LeanIn.Task.Join.resolveFirst? parked push ()
        pure ()⟩
  let program : LeanIn.Task.Async Unit := do
    let h ← LeanIn.Task.Async.spawn (cigChild () push parkOp "unused" track)
    let canceller : LeanIn.Task.Async Unit :=
      ⟨fun k ctx => do
          (awaitJoin parked).step
            (fun () ctx' => do
              LeanIn.Task.Task.cancel h push (.error (IO.Error.userError cancelPayload))
              k () ctx')
            ctx⟩
    let _ ← LeanIn.Task.Async.spawn canceller
    let (_, v) ← LeanIn.Task.select h []
    let (ch, _, kind, msg) := exceptFields v
    LeanIn.Task.Async.ofIO (res.atomically do set (some (ch, kind, msg)))
  try
    let _ ← LeanIn.Runtime.runFresh e program
    let fc ← track.count
    match ← res.atomically do pure (← get) with
    | some (ch, kind, msg) =>
        rec.put "cancelChannel" ch
        rec.put "cancelKind" kind
        rec.put "cancelMessage" msg
        rec.put "cancelFinalizerCount" (toString fc)
        rec.put "cancelEscaped" "no"
    | none =>
        rec.put "cancelChannel" "none"
        rec.put "cancelKind" "none"
        rec.put "cancelMessage" "none"
        rec.put "cancelFinalizerCount" (toString fc)
        rec.put "cancelEscaped" "no"
  catch _ =>
    let fc ← track.count
    rec.put "cancelChannel" "none"
    rec.put "cancelKind" "none"
    rec.put "cancelMessage" "none"
    rec.put "cancelFinalizerCount" (toString fc)
    rec.put "cancelEscaped" "yes"

private def runAbortControl (rec : Rec) : IO Unit := do
  let e ← newExecutor
  let push := LeanIn.Runtime.sharedPush e
  let typedCounter ← Std.Mutex.new 0
  let observedCounter ← Std.Mutex.new 0
  let reasonMatches ← Std.Mutex.new "no"
  let abortPayload := "cig3-abort-payload"
  let ops : LeanIn.Async.Op.Interface :=
    { readFn := fun _ _ resume => resume none
      sendFn := fun _ resume => resume (.error (IO.userError abortPayload))
      sendAllFn := fun _ resume => resume (.error (IO.userError abortPayload))
      closeFn := fun _ => pure () }
  let program : LeanIn.Task.Async Unit :=
    ⟨fun k ctx => do
        let once ← Std.Mutex.new (false : Bool)
        let finish : IO Unit := do
          let first ← once.atomically do
            let f ← get
            if f then pure false else
              set true
              pure true
          if first then k () ctx else pure ()
        let comp : LeanIn.Async.CompletionOf IO.Error Unit :=
          { done := fun () => finish, fail := fun _ => finish }
        let abort : LeanIn.Async.AbortDestination := fun reason => do
          let first ← once.atomically do
            let f ← get
            if f then pure false else
              set true
              pure true
          if first then
            observedCounter.atomically do
              let n ← get
              set (n + 1)
            reasonMatches.atomically do
              set (if errorText reason == abortPayload then "yes" else "no")
            k () ctx
          else pure ()
        cigAbortParent.runWithAbort () push ops typedCounter comp abort⟩
  try
    let _ ← LeanIn.Runtime.runFresh e program
    pure ()
  catch _ =>
    pure ()
  let oc ← observedCounter.atomically do pure (← get)
  let tc ← typedCounter.atomically do pure (← get)
  let rm ← reasonMatches.atomically do pure (← get)
  rec.put "abortObserverCount" (toString oc)
  rec.put "abortReasonMatches" rm
  rec.put "abortTypedHandlerCount" (toString tc)

private def runSubjectArm (payload enclosing : String)
    (op : LeanIn.Task.EAsync IO.Error Unit) : IO ObsOutcome := do
  let obs ← Obs.new payload enclosing
  let e ← newExecutor
  let push := LeanIn.Runtime.sharedPush e
  let hooks ← LeanIn.Runtime.Hooks.new
  let program : LeanIn.Task.Async Unit := do
    let h ← LeanIn.Task.Async.spawn (cigChild () push op "unused" obs.track)
    LeanIn.Task.Async.ofIO (obs.storeSubject h)
    if enclosing == "leaf.race" then
      let (idx, v) ← LeanIn.Runtime.Leaf.race hooks (.ok "cig3-unused") h []
      LeanIn.Task.Async.ofIO (obs.recordReturn "leaf.race" idx v h)
    else
      let (idx, v) ← LeanIn.Task.select h []
      LeanIn.Task.Async.ofIO (obs.recordReturn "task.select" idx v h)
  observeRun obs e program
  obs.outcome.atomically do pure (← get)

private def runCig2Subject (ch : LeanIn.Task.Sync.Channel Unit) (payload : String) :
    IO ObsOutcome := do
  let obs ← Obs.new payload "leaf.race"
  let e ← newExecutor
  let push := LeanIn.Runtime.sharedPush e
  let hooks ← LeanIn.Runtime.Hooks.new
  let parked ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let subjectOp := channelRecvThrowOp ch parked push payload
  let program : LeanIn.Task.Async Unit := do
    let h ← LeanIn.Task.Async.spawn (cigChild () push subjectOp "unused" obs.track)
    LeanIn.Task.Async.ofIO (obs.storeSubject h)
    let sh ← LeanIn.Task.Async.spawn (senderProgram ch parked)
    LeanIn.Task.Async.ofIO (obs.storeSender sh)
    let (idx, v) ← LeanIn.Runtime.Leaf.race hooks (.ok "cig2-unused") h []
    LeanIn.Task.Async.ofIO (obs.recordReturn "leaf.race" idx v h)
  observeRun obs e program
  obs.outcome.atomically do pure (← get)

private def obsPairs (pref : String) (o : ObsOutcome) : List (String × String) :=
  if pref.isEmpty then
    [("payload", o.payload), ("escaped", o.escaped), ("escapeKind", o.escapeKind),
     ("escapeMessage", o.escapeMessage), ("enclosing", o.enclosing), ("returned", o.returned),
     ("winnerIndex", o.winnerIndex), ("valueChannel", o.valueChannel), ("valueKind", o.valueKind),
     ("valueMessage", o.valueMessage), ("settledAtReturn", o.settledAtReturn),
     ("handleChannel", o.handleChannel), ("handleKind", o.handleKind),
     ("handleMessage", o.handleMessage), ("waiterCount", o.waiterCount),
     ("leakedChildren", o.leakedChildren), ("finalizerCount", o.finalizerCount),
     ("finalizerSeq", o.finalizerSeq), ("returnSeq", o.returnSeq)]
  else
    [(pref ++ "Payload", o.payload), (pref ++ "Escaped", o.escaped),
     (pref ++ "EscapeKind", o.escapeKind), (pref ++ "EscapeMessage", o.escapeMessage),
     (pref ++ "Enclosing", o.enclosing), (pref ++ "Returned", o.returned),
     (pref ++ "WinnerIndex", o.winnerIndex), (pref ++ "ValueChannel", o.valueChannel),
     (pref ++ "ValueKind", o.valueKind), (pref ++ "ValueMessage", o.valueMessage),
     (pref ++ "SettledAtReturn", o.settledAtReturn), (pref ++ "HandleChannel", o.handleChannel),
     (pref ++ "HandleKind", o.handleKind), (pref ++ "HandleMessage", o.handleMessage),
     (pref ++ "WaiterCount", o.waiterCount), (pref ++ "LeakedChildren", o.leakedChildren),
     (pref ++ "FinalizerCount", o.finalizerCount), (pref ++ "FinalizerSeq", o.finalizerSeq),
     (pref ++ "ReturnSeq", o.returnSeq)]

private def obsKeys (pref : String) : List String :=
  (obsPairs pref (ObsOutcome.initial "" "")).map (·.1)

private def subjectKeys : List String := obsKeys ""

private def armKeys (pref : String) : List String := obsKeys pref

private def cig1Keys : List String :=
  subjectKeys ++
    ["normalChannel", "normalValue", "normalFinalizerCount",
     "typedChannel", "typedKind", "typedMessage", "typedFinalizerCount"]

private def cig2Keys : List String :=
  subjectKeys ++
    ["normalChannel", "normalValue", "normalFinalizerCount",
     "cancelChannel", "cancelKind", "cancelMessage", "cancelFinalizerCount", "cancelEscaped"]

private def cig3Keys : List String :=
  armKeys "resume" ++ armKeys "routeAt" ++ armKeys "shared" ++
    ["normalChannel", "normalValue", "normalFinalizerCount",
     "abortObserverCount", "abortReasonMatches", "abortTypedHandlerCount"]

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def runCIG1 : IO UInt32 := do
  let rec ← Rec.new [
    ("payload", "cig1-sync-payload"), ("escaped", "no"), ("escapeKind", "none"),
    ("escapeMessage", "none"), ("enclosing", "task.select"), ("returned", "no"),
    ("winnerIndex", "0"), ("valueChannel", "none"), ("valueKind", "none"),
    ("valueMessage", "none"), ("settledAtReturn", "no"), ("handleChannel", "none"),
    ("handleKind", "none"), ("handleMessage", "none"), ("waiterCount", "0"),
    ("leakedChildren", "0"), ("finalizerCount", "0"), ("finalizerSeq", "0"),
    ("returnSeq", "0"), ("normalChannel", "none"), ("normalValue", "none"),
    ("normalFinalizerCount", "0"), ("typedChannel", "none"), ("typedKind", "none"),
    ("typedMessage", "none"), ("typedFinalizerCount", "0")]
  runNormalControl "cig1-normal" rec "normalChannel" "normalValue" "normalFinalizerCount"
  runTypedControl "cig1-typed-payload" rec
  let outcome ← runSubjectArm "cig1-sync-payload" "task.select"
    (synchronousThrowOp "cig1-sync-payload")
  rec.putMany (obsPairs "" outcome)
  let line ← rec.rowLine "cig1" cig1Keys
  say line
  pure 0

private def runCIG2 : IO UInt32 := do
  let rec ← Rec.new [
    ("payload", "cig2-resumed-payload"), ("escaped", "no"), ("escapeKind", "none"),
    ("escapeMessage", "none"), ("enclosing", "leaf.race"), ("returned", "no"),
    ("winnerIndex", "0"), ("valueChannel", "none"), ("valueKind", "none"),
    ("valueMessage", "none"), ("settledAtReturn", "no"), ("handleChannel", "none"),
    ("handleKind", "none"), ("handleMessage", "none"), ("waiterCount", "0"),
    ("leakedChildren", "0"), ("finalizerCount", "0"), ("finalizerSeq", "0"),
    ("returnSeq", "0"), ("normalChannel", "none"), ("normalValue", "none"),
    ("normalFinalizerCount", "0"), ("cancelChannel", "none"), ("cancelKind", "none"),
    ("cancelMessage", "none"), ("cancelFinalizerCount", "0"), ("cancelEscaped", "no")]
  runNormalControl "cig2-normal" rec "normalChannel" "normalValue" "normalFinalizerCount"
  runCancelControl rec
  let ch ← LeanIn.Task.Sync.Channel.new Unit 1
  let outcome ← runCig2Subject ch "cig2-resumed-payload"
  rec.putMany (obsPairs "" outcome)
  let line ← rec.rowLine "cig2" cig2Keys
  say line
  pure 0

private def cig3Defaults : List (String × String) :=
  let arm (pref : String) (enclosing : String) : List (String × String) :=
    [(pref ++ "Payload", pref ++ "-payload"),
     (pref ++ "Escaped", "no"), (pref ++ "EscapeKind", "none"),
     (pref ++ "EscapeMessage", "none"), (pref ++ "Enclosing", enclosing),
     (pref ++ "Returned", "no"), (pref ++ "WinnerIndex", "0"),
     (pref ++ "ValueChannel", "none"), (pref ++ "ValueKind", "none"),
     (pref ++ "ValueMessage", "none"), (pref ++ "SettledAtReturn", "no"),
     (pref ++ "HandleChannel", "none"), (pref ++ "HandleKind", "none"),
     (pref ++ "HandleMessage", "none"), (pref ++ "WaiterCount", "0"),
     (pref ++ "LeakedChildren", "0"), (pref ++ "FinalizerCount", "0"),
     (pref ++ "FinalizerSeq", "0"), (pref ++ "ReturnSeq", "0")]
  arm "resume" "task.select" ++ arm "routeAt" "leaf.race" ++ arm "shared" "task.select" ++
    [("normalChannel", "none"), ("normalValue", "none"), ("normalFinalizerCount", "0"),
     ("abortObserverCount", "0"), ("abortReasonMatches", "no"), ("abortTypedHandlerCount", "0")]

private def runCIG3 : IO UInt32 := do
  let rec ← Rec.new cig3Defaults
  runNormalControl "cig3-normal" rec "normalChannel" "normalValue" "normalFinalizerCount"
  runAbortControl rec
  let resumeOp := routePushOp (fun ctx item => ctx.resume item) "resume-payload"
  let routeAtOp := routePushOp (fun ctx item => ctx.routeAt 0 item) "routeAt-payload"
  let sharedOp := routePushOp (fun ctx item => ctx.resumeShared item) "shared-payload"
  let resumeOutcome ← runSubjectArm "resume-payload" "task.select" resumeOp
  rec.putMany (obsPairs "resume" resumeOutcome)
  let routeAtOutcome ← runSubjectArm "routeAt-payload" "leaf.race" routeAtOp
  rec.putMany (obsPairs "routeAt" routeAtOutcome)
  let sharedOutcome ← runSubjectArm "shared-payload" "task.select" sharedOp
  rec.putMany (obsPairs "shared" sharedOutcome)
  let line ← rec.rowLine "cig3" cig3Keys
  say line
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "CIG1" :: _ => runCIG1
  | "CIG2" :: _ => runCIG2
  | "CIG3" :: _ => runCIG3
  | _ => throw (IO.userError "usage: CompiledItemGuardContract CIG1|CIG2|CIG3")

end CigContract

public def main (args : List String) : IO UInt32 :=
  try
    CigContract.main args
  catch err =>
    IO.eprintln s!"compiled-item-guard-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
}

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 25 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Task/Sync Sched/Basic Sched/Executor \
    Async Async/Machine Async/Op; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  helper_source
  bounded_build lake env lean --stdin -c "$tmp/CompiledItemGuardContract.c" \
    <"$tmp/CompiledItemGuardContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/CompiledItemGuardContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/compiledItemGuard" "$tmp/CompiledItemGuardContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/compiledItemGuard" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/compiledItemGuard"
}

one_row() {
  local file="$1" pattern="$2" what="$3" count line
  count="$(grep -Ec "$pattern" "$file" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$what: expected exactly one record (found $count)" "output: $(tail -n 30 "$file")"
  line="$(grep -E "$pattern" "$file" | head -1)"
  printf '%s' "$line"
}

# ----------------------------------------------------------------------------------------------------------
# Record shape, detector cores, and same-invocation self-controls.
# ----------------------------------------------------------------------------------------------------------
subject_keys=(payload escaped escapeKind escapeMessage enclosing returned winnerIndex
  valueChannel valueKind valueMessage settledAtReturn handleChannel handleKind handleMessage
  waiterCount leakedChildren finalizerCount finalizerSeq returnSeq)

cig1_keys=("${subject_keys[@]}" normalChannel normalValue normalFinalizerCount
  typedChannel typedKind typedMessage typedFinalizerCount)

cig2_keys=("${subject_keys[@]}" normalChannel normalValue normalFinalizerCount
  cancelChannel cancelKind cancelMessage cancelFinalizerCount cancelEscaped)

cig3_keys=()
for arm in resume routeAt shared; do
  cig3_keys+=("${arm}Payload" "${arm}Escaped" "${arm}EscapeKind" "${arm}EscapeMessage"
    "${arm}Enclosing" "${arm}Returned" "${arm}WinnerIndex" "${arm}ValueChannel"
    "${arm}ValueKind" "${arm}ValueMessage" "${arm}SettledAtReturn" "${arm}HandleChannel"
    "${arm}HandleKind" "${arm}HandleMessage" "${arm}WaiterCount" "${arm}LeakedChildren"
    "${arm}FinalizerCount" "${arm}FinalizerSeq" "${arm}ReturnSeq")
done
cig3_keys+=(normalChannel normalValue normalFinalizerCount
  abortObserverCount abortReasonMatches abortTypedHandlerCount)

cig1_core() {
  local rec="$1"
  require_shape "$rec" cig1 "${cig1_keys[@]}"
  require_nats "$rec" "CIG1" winnerIndex waiterCount leakedChildren finalizerCount \
    finalizerSeq returnSeq normalFinalizerCount typedFinalizerCount
  require_enums "$rec" "CIG1" \
    "escaped=yes/no" "escapeKind=userError/other/none" "enclosing=task.select/leaf.race/none" \
    "returned=yes/no" "valueChannel=ok/error/none" "valueKind=userError/other/none" \
    "settledAtReturn=yes/no" "handleChannel=ok/error/none" "handleKind=userError/other/none" \
    "normalChannel=ok/error/none" "typedChannel=ok/error/none" \
    "typedKind=userError/other/none"
  expect_eq "$rec" payload "cig1-sync-payload" "CIG1 subject payload"
  expect_eq "$rec" escaped "no" "CIG1 subject raw throw escaped to the driver"
  expect_eq "$rec" escapeKind "none" "CIG1 escaped kind"
  expect_eq "$rec" escapeMessage "none" "CIG1 escaped message"
  expect_eq "$rec" enclosing "task.select" "CIG1 enclosing operation"
  expect_eq "$rec" returned "yes" "CIG1 enclosing operation returned"
  expect_eq "$rec" winnerIndex "0" "CIG1 winner index"
  expect_eq "$rec" valueChannel "error" "CIG1 select value channel"
  expect_eq "$rec" valueKind "userError" "CIG1 select value kind"
  expect_bound_eq "$rec" valueMessage payload "CIG1 select value message"
  expect_eq "$rec" settledAtReturn "yes" "CIG1 child handle settlement at return"
  expect_eq "$rec" handleChannel "error" "CIG1 child handle channel"
  expect_eq "$rec" handleKind "userError" "CIG1 child handle kind"
  expect_bound_eq "$rec" handleMessage payload "CIG1 child handle message"
  expect_eq "$rec" waiterCount "0" "CIG1 child handle waiters at return"
  expect_eq "$rec" leakedChildren "0" "CIG1 leaked child handles"
  expect_eq "$rec" finalizerCount "1" "CIG1 child finalizer count"
  expect_lt "$rec" finalizerSeq returnSeq "CIG1 finalizer before return"
  expect_eq "$rec" normalChannel "ok" "CIG1 normal control channel"
  expect_eq "$rec" normalValue "cig1-normal" "CIG1 normal control value"
  expect_eq "$rec" normalFinalizerCount "1" "CIG1 normal control finalizer count"
  expect_eq "$rec" typedChannel "error" "CIG1 typed control channel"
  expect_eq "$rec" typedKind "userError" "CIG1 typed control kind"
  expect_eq "$rec" typedMessage "cig1-typed-payload" "CIG1 typed control message"
  expect_eq "$rec" typedFinalizerCount "1" "CIG1 typed control finalizer count"
}

cig2_core() {
  local rec="$1"
  require_shape "$rec" cig2 "${cig2_keys[@]}"
  require_nats "$rec" "CIG2" winnerIndex waiterCount leakedChildren finalizerCount \
    finalizerSeq returnSeq normalFinalizerCount cancelFinalizerCount
  require_enums "$rec" "CIG2" \
    "escaped=yes/no" "escapeKind=userError/other/none" "enclosing=task.select/leaf.race/none" \
    "returned=yes/no" "valueChannel=ok/error/none" "valueKind=userError/other/none" \
    "settledAtReturn=yes/no" "handleChannel=ok/error/none" "handleKind=userError/other/none" \
    "normalChannel=ok/error/none" "cancelChannel=ok/error/none" "cancelKind=userError/other/none" \
    "cancelEscaped=yes/no"
  expect_eq "$rec" payload "cig2-resumed-payload" "CIG2 subject payload"
  expect_eq "$rec" escaped "no" "CIG2 subject raw throw escaped to the driver"
  expect_eq "$rec" escapeKind "none" "CIG2 escaped kind"
  expect_eq "$rec" escapeMessage "none" "CIG2 escaped message"
  expect_eq "$rec" enclosing "leaf.race" "CIG2 enclosing operation"
  expect_eq "$rec" returned "yes" "CIG2 enclosing operation returned"
  expect_eq "$rec" winnerIndex "0" "CIG2 winner index"
  expect_eq "$rec" valueChannel "error" "CIG2 race value channel"
  expect_eq "$rec" valueKind "userError" "CIG2 race value kind"
  expect_bound_eq "$rec" valueMessage payload "CIG2 race value message"
  expect_eq "$rec" settledAtReturn "yes" "CIG2 child handle settlement at return"
  expect_eq "$rec" handleChannel "error" "CIG2 child handle channel"
  expect_eq "$rec" handleKind "userError" "CIG2 child handle kind"
  expect_bound_eq "$rec" handleMessage payload "CIG2 child handle message"
  expect_eq "$rec" waiterCount "0" "CIG2 child handle waiters at return"
  expect_eq "$rec" leakedChildren "0" "CIG2 leaked child handles"
  expect_eq "$rec" finalizerCount "1" "CIG2 child finalizer count"
  expect_lt "$rec" finalizerSeq returnSeq "CIG2 finalizer before return"
  expect_eq "$rec" normalChannel "ok" "CIG2 normal control channel"
  expect_eq "$rec" normalValue "cig2-normal" "CIG2 normal control value"
  expect_eq "$rec" normalFinalizerCount "1" "CIG2 normal control finalizer count"
  expect_eq "$rec" cancelChannel "error" "CIG2 cancellation control channel"
  expect_eq "$rec" cancelKind "userError" "CIG2 cancellation control kind"
  expect_eq "$rec" cancelMessage "cig2-cancel-payload" "CIG2 cancellation control message"
  expect_eq "$rec" cancelFinalizerCount "1" "CIG2 cancellation control finalizer count"
  expect_eq "$rec" cancelEscaped "no" "CIG2 cancellation control escape"
}

cig3_arm_core() {
  local rec="$1" arm="$2"
  local p="${arm}" payload="${arm}-payload"
  require_nats "$rec" "CIG3 $arm" "${p}WinnerIndex" "${p}WaiterCount" "${p}LeakedChildren" \
    "${p}FinalizerCount" "${p}FinalizerSeq" "${p}ReturnSeq"
  require_enums "$rec" "CIG3 $arm" \
    "${p}Escaped=yes/no" "${p}EscapeKind=userError/other/none" \
    "${p}Enclosing=task.select/leaf.race/none" "${p}Returned=yes/no" \
    "${p}ValueChannel=ok/error/none" "${p}ValueKind=userError/other/none" \
    "${p}SettledAtReturn=yes/no" "${p}HandleChannel=ok/error/none" \
    "${p}HandleKind=userError/other/none"
  expect_eq "$rec" "${p}Payload" "$payload" "CIG3 $arm payload"
  expect_eq "$rec" "${p}Escaped" "no" "CIG3 $arm raw throw escaped"
  expect_eq "$rec" "${p}EscapeKind" "none" "CIG3 $arm escaped kind"
  expect_eq "$rec" "${p}EscapeMessage" "none" "CIG3 $arm escaped message"
  case "$(field "$rec" "${p}Enclosing")" in
    task.select | leaf.race) ;;
    *) assertion_failed "CIG3 $arm enclosing observation was '$(field "$rec" "${p}Enclosing")', not task.select or leaf.race" "record: $rec" ;;
  esac
  expect_eq "$rec" "${p}Returned" "yes" "CIG3 $arm enclosing operation returned"
  expect_eq "$rec" "${p}WinnerIndex" "0" "CIG3 $arm winner index"
  expect_eq "$rec" "${p}ValueChannel" "error" "CIG3 $arm value channel"
  expect_eq "$rec" "${p}ValueKind" "userError" "CIG3 $arm value kind"
  expect_bound_eq "$rec" "${p}ValueMessage" "${p}Payload" "CIG3 $arm value message"
  expect_eq "$rec" "${p}SettledAtReturn" "yes" "CIG3 $arm handle settlement at return"
  expect_eq "$rec" "${p}HandleChannel" "error" "CIG3 $arm handle channel"
  expect_eq "$rec" "${p}HandleKind" "userError" "CIG3 $arm handle kind"
  expect_bound_eq "$rec" "${p}HandleMessage" "${p}Payload" "CIG3 $arm handle message"
  expect_eq "$rec" "${p}WaiterCount" "0" "CIG3 $arm handle waiters at return"
  expect_eq "$rec" "${p}LeakedChildren" "0" "CIG3 $arm leaked child handles"
  expect_eq "$rec" "${p}FinalizerCount" "1" "CIG3 $arm finalizer count"
  expect_lt "$rec" "${p}FinalizerSeq" "${p}ReturnSeq" "CIG3 $arm finalizer before return"
}

cig3_core() {
  local rec="$1"
  require_shape "$rec" cig3 "${cig3_keys[@]}"
  require_nats "$rec" "CIG3" normalFinalizerCount abortObserverCount abortTypedHandlerCount
  require_enums "$rec" "CIG3" \
    "normalChannel=ok/error/none" "abortReasonMatches=yes/no"
  cig3_arm_core "$rec" resume
  cig3_arm_core "$rec" routeAt
  cig3_arm_core "$rec" shared
  expect_eq "$rec" normalChannel "ok" "CIG3 normal control channel"
  expect_eq "$rec" normalValue "cig3-normal" "CIG3 normal control value"
  expect_eq "$rec" normalFinalizerCount "1" "CIG3 normal control finalizer count"
  expect_eq "$rec" abortObserverCount "1" "CIG3 abort observer count"
  expect_eq "$rec" abortReasonMatches "yes" "CIG3 abort reason match"
  expect_eq "$rec" abortTypedHandlerCount "0" "CIG3 abort typed handler count"
}

expect_rc() {
  local expected="$1" fn="$2" rec="$3" what="$4" rc=0
  ( "$fn" "$rec" ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq "$expected" ] ||
    setup_error "$scenario detector self-control $what (expected status $expected, got $rc)" \
      "record: $rec"
}

cig1_self_control() {
  local line="$1" mutant
  local canonical='cig1|payload=cig1-sync-payload|escaped=no|escapeKind=none|escapeMessage=none|enclosing=task.select|returned=yes|winnerIndex=0|valueChannel=error|valueKind=userError|valueMessage=cig1-sync-payload|settledAtReturn=yes|handleChannel=error|handleKind=userError|handleMessage=cig1-sync-payload|waiterCount=0|leakedChildren=0|finalizerCount=1|finalizerSeq=5|returnSeq=9|normalChannel=ok|normalValue=cig1-normal|normalFinalizerCount=1|typedChannel=error|typedKind=userError|typedMessage=cig1-typed-payload|typedFinalizerCount=1'
  expect_rc 0 cig1_core "$canonical" "did not accept the canonical record"
  mutant="${canonical/|escaped=no|/|escaped=yes|}"
  expect_rc 1 cig1_core "$mutant" "did not reject escaped=yes"
  mutant="${canonical/|returned=yes|/|returned=no|}"
  expect_rc 1 cig1_core "$mutant" "did not reject returned=no"
  mutant="${canonical/|settledAtReturn=yes|/|settledAtReturn=no|}"
  expect_rc 1 cig1_core "$mutant" "did not reject settledAtReturn=no"
  mutant="${canonical/|valueMessage=cig1-sync-payload|/|valueMessage=cig1-wrong|}"
  expect_rc 1 cig1_core "$mutant" "did not reject a broken valueMessage payload equality"
  mutant="${canonical/|handleMessage=cig1-sync-payload|/|handleMessage=cig1-wrong|}"
  expect_rc 1 cig1_core "$mutant" "did not reject a broken handleMessage payload equality"
  mutant="${canonical/|valueKind=userError|/|valueKind=other|}"
  expect_rc 1 cig1_core "$mutant" "did not reject a wrong error kind"
  mutant="${canonical/|waiterCount=0|/|waiterCount=1|}"
  expect_rc 1 cig1_core "$mutant" "did not reject nonzero waiterCount"
  mutant="${canonical/|leakedChildren=0|/|leakedChildren=1|}"
  expect_rc 1 cig1_core "$mutant" "did not reject nonzero leakedChildren"
  mutant="${canonical/|finalizerSeq=5|/|finalizerSeq=9|}"
  expect_rc 1 cig1_core "$mutant" "did not reject finalizerSeq not before returnSeq"
  mutant="${canonical/|normalChannel=ok|/|normalChannel=error|}"
  expect_rc 1 cig1_core "$mutant" "did not reject a wrong normal control field"
  mutant="${canonical/|typedMessage=cig1-typed-payload|/|typedMessage=cig1-wrong|}"
  expect_rc 1 cig1_core "$mutant" "did not reject a wrong typed control field"
  mutant="$(printf '%s' "$canonical" | sed 's/|typedFinalizerCount=1//')"
  expect_rc 2 cig1_core "$mutant" "did not reject a missing control field"
  # The actual record is checked only after the detector's own controls held.
  cig1_core "$line"
}

cig2_self_control() {
  local line="$1" mutant
  local canonical='cig2|payload=cig2-resumed-payload|escaped=no|escapeKind=none|escapeMessage=none|enclosing=leaf.race|returned=yes|winnerIndex=0|valueChannel=error|valueKind=userError|valueMessage=cig2-resumed-payload|settledAtReturn=yes|handleChannel=error|handleKind=userError|handleMessage=cig2-resumed-payload|waiterCount=0|leakedChildren=0|finalizerCount=1|finalizerSeq=3|returnSeq=7|normalChannel=ok|normalValue=cig2-normal|normalFinalizerCount=1|cancelChannel=error|cancelKind=userError|cancelMessage=cig2-cancel-payload|cancelFinalizerCount=1|cancelEscaped=no'
  expect_rc 0 cig2_core "$canonical" "did not accept the canonical record"
  mutant="${canonical/|escaped=no|/|escaped=yes|}"
  expect_rc 1 cig2_core "$mutant" "did not reject escaped=yes"
  mutant="${canonical/|returned=yes|/|returned=no|}"
  expect_rc 1 cig2_core "$mutant" "did not reject returned=no"
  mutant="${canonical/|settledAtReturn=yes|/|settledAtReturn=no|}"
  expect_rc 1 cig2_core "$mutant" "did not reject settledAtReturn=no"
  mutant="${canonical/|valueMessage=cig2-resumed-payload|/|valueMessage=cig2-wrong|}"
  expect_rc 1 cig2_core "$mutant" "did not reject a broken valueMessage payload equality"
  mutant="${canonical/|handleMessage=cig2-resumed-payload|/|handleMessage=cig2-wrong|}"
  expect_rc 1 cig2_core "$mutant" "did not reject a broken handleMessage payload equality"
  mutant="${canonical/|valueKind=userError|/|valueKind=other|}"
  expect_rc 1 cig2_core "$mutant" "did not reject a wrong error kind"
  mutant="${canonical/|waiterCount=0|/|waiterCount=2|}"
  expect_rc 1 cig2_core "$mutant" "did not reject nonzero waiterCount"
  mutant="${canonical/|leakedChildren=0|/|leakedChildren=1|}"
  expect_rc 1 cig2_core "$mutant" "did not reject nonzero leakedChildren"
  mutant="${canonical/|finalizerSeq=3|/|finalizerSeq=7|}"
  expect_rc 1 cig2_core "$mutant" "did not reject finalizerSeq not before returnSeq"
  mutant="${canonical/|normalValue=cig2-normal|/|normalValue=cig2-wrong|}"
  expect_rc 1 cig2_core "$mutant" "did not reject a wrong normal control field"
  mutant="${canonical/|cancelFinalizerCount=1|/|cancelFinalizerCount=0|}"
  expect_rc 1 cig2_core "$mutant" "did not reject a wrong cancel control field"
  mutant="$(printf '%s' "$canonical" | sed 's/|cancelEscaped=no$/|cancelEscaped=yes/')"
  expect_rc 1 cig2_core "$mutant" "did not reject wrong cancelEscaped"
  mutant="$(printf '%s' "$canonical" | sed 's/|cancelEscaped=no//')"
  expect_rc 2 cig2_core "$mutant" "did not reject a missing control field"
  cig2_core "$line"
}

cig3_canonical_record() {
  local prefix='cig3'
  local arms=(resume routeAt shared)
  local arm keys suffix
  for arm in "${arms[@]}"; do
    prefix+="|${arm}Payload=${arm}-payload"
    prefix+="|${arm}Escaped=no|${arm}EscapeKind=none|${arm}EscapeMessage=none"
    if [ "$arm" = "routeAt" ]; then
      prefix+="|${arm}Enclosing=leaf.race"
    else
      prefix+="|${arm}Enclosing=task.select"
    fi
    prefix+="|${arm}Returned=yes|${arm}WinnerIndex=0"
    prefix+="|${arm}ValueChannel=error|${arm}ValueKind=userError|${arm}ValueMessage=${arm}-payload"
    prefix+="|${arm}SettledAtReturn=yes|${arm}HandleChannel=error|${arm}HandleKind=userError|${arm}HandleMessage=${arm}-payload"
    prefix+="|${arm}WaiterCount=0|${arm}LeakedChildren=0|${arm}FinalizerCount=1"
    if [ "$arm" = "shared" ]; then
      prefix+="|${arm}FinalizerSeq=21|${arm}ReturnSeq=25"
    elif [ "$arm" = "routeAt" ]; then
      prefix+="|${arm}FinalizerSeq=15|${arm}ReturnSeq=18"
    else
      prefix+="|${arm}FinalizerSeq=9|${arm}ReturnSeq=11"
    fi
  done
  prefix+="|normalChannel=ok|normalValue=cig3-normal|normalFinalizerCount=1"
  prefix+="|abortObserverCount=1|abortReasonMatches=yes|abortTypedHandlerCount=0"
  printf '%s' "$prefix"
}

cig3_self_control() {
  local line="$1" mutant
  local canonical
  canonical="$(cig3_canonical_record)"
  expect_rc 0 cig3_core "$canonical" "did not accept the canonical record"
  mutant="${canonical/|resumeEscaped=no|/|resumeEscaped=yes|}"
  expect_rc 1 cig3_core "$mutant" "did not reject resumed escaped=yes"
  mutant="${canonical/|routeAtReturned=yes|/|routeAtReturned=no|}"
  expect_rc 1 cig3_core "$mutant" "did not reject routeAt returned=no"
  mutant="${canonical/|sharedSettledAtReturn=yes|/|sharedSettledAtReturn=no|}"
  expect_rc 1 cig3_core "$mutant" "did not reject shared settledAtReturn=no"
  mutant="${canonical/|resumeValueMessage=resume-payload|/|resumeValueMessage=resume-wrong|}"
  expect_rc 1 cig3_core "$mutant" "did not reject a broken resume valueMessage equality"
  mutant="${canonical/|routeAtHandleMessage=routeAt-payload|/|routeAtHandleMessage=routeAt-wrong|}"
  expect_rc 1 cig3_core "$mutant" "did not reject a broken routeAt handleMessage equality"
  mutant="${canonical/|sharedHandleKind=userError|/|sharedHandleKind=other|}"
  expect_rc 1 cig3_core "$mutant" "did not reject a wrong error kind"
  mutant="${canonical/|resumeWaiterCount=0|/|resumeWaiterCount=1|}"
  expect_rc 1 cig3_core "$mutant" "did not reject nonzero waiterCount"
  mutant="${canonical/|routeAtLeakedChildren=0|/|routeAtLeakedChildren=1|}"
  expect_rc 1 cig3_core "$mutant" "did not reject nonzero leakedChildren"
  mutant="${canonical/|sharedFinalizerSeq=21|/|sharedFinalizerSeq=25|}"
  expect_rc 1 cig3_core "$mutant" "did not reject finalizerSeq not before returnSeq"
  mutant="${canonical/|normalValue=cig3-normal|/|normalValue=cig3-wrong|}"
  expect_rc 1 cig3_core "$mutant" "did not reject a wrong normal control field"
  mutant="${canonical/|abortObserverCount=1|/|abortObserverCount=0|}"
  expect_rc 1 cig3_core "$mutant" "did not reject a wrong abort observer count"
  mutant="$(printf '%s' "$canonical" | sed 's/|abortTypedHandlerCount=0$/|abortTypedHandlerCount=1/')"
  expect_rc 1 cig3_core "$mutant" "did not reject a wrong abort typed handler count"
  mutant="${canonical/|abortReasonMatches=yes|/|abortReasonMatches=no|}"
  expect_rc 1 cig3_core "$mutant" "did not reject a wrong abort reason match"
  mutant="$(printf '%s' "$canonical" | sed 's/|abortObserverCount=1//')"
  expect_rc 2 cig3_core "$mutant" "did not reject a missing abort control field"
  cig3_core "$line"
}

# ----------------------------------------------------------------------------------------------------------
# Run the temporary caller and dispatch to the selected scenario's detector.
# ----------------------------------------------------------------------------------------------------------
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Async.lean ]] || setup_error "LeanIn/Async.lean is absent"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT
driver=""

build_driver

record_log="$tmp/$scenario.log"
timeout "$watchdog" "$driver" "$scenario" >"$record_log" 2>&1
rc=$?
if [ "$rc" -eq 124 ]; then
  setup_error "the scenario caller did not finish within ${watchdog}s" "$(tail -n 20 "$record_log")"
fi
[ "$rc" -eq 0 ] ||
  setup_error "the scenario caller exited $rc" "$(tail -n 30 "$record_log")"

case "$scenario" in
  CIG1)
    line="$(one_row "$record_log" '^cig1\|' 'CIG1 record')"
    cig1_self_control "$line"
    ;;
  CIG2)
    line="$(one_row "$record_log" '^cig2\|' 'CIG2 record')"
    cig2_self_control "$line"
    ;;
  CIG3)
    line="$(one_row "$record_log" '^cig3\|' 'CIG3 record')"
    cig3_self_control "$line"
    ;;
esac

printf 'compiled-item-guard-contract|%s|ok\n' "$scenario"
exit 0

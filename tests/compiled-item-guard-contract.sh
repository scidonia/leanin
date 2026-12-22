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
#   nix develop -c bash tests/compiled-item-guard-contract.sh CIG4
#
# CIG1-CIG3 drive the compiled awaited-item guard fixture. CIG4 is a pure-text documentation, guard-scope,
# limits and interface-table detector over the tracked documentation files; it runs before and does not
# invoke the Lean build/compile/link path.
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
  CIG1 | CIG2 | CIG3 | CIG4) ;;
  *)
    printf 'setup error: usage: %s CIG1|CIG2|CIG3|CIG4\n' "$0" >&2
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
# CIG4 — pure-text documentation, guard-scope, limits and interface-table detector (no Lean build).
# ----------------------------------------------------------------------------------------------------------

cig4_interface_claims() {
  cat <<'EOF'
A compiled awaited item routes raw IO step throws through the failure channel.
a raw `IO.Error` thrown by (a) the computation's synchronous `op.step`, (b) an item carrying the awaited context token (`Task.Item.ofDeferred`), or (c) any item pushed through the awaited context's `resume`/`routeAt`/`resumeShared` routes — including cancel-less `Task.Item.ofAction` and items carrying another token
sets the awaited token so later queued steps are skipped and reaches the machine's failure channel once through `IntoRaise.ofIOError`
The wrapped route action keeps the item's outer cancellation skip
normal completion, typed failure, transport abort (its destination unchanged) and cancellation are unchanged
a throw after a result or after failure is rethrown rather than delivering failure twice
compiled `finally do` finalizers run before delivery and a spawned child's `Task` handle settles with the failure value before `Task.select`/`Runtime.Leaf.race` returns, leaving no unsettled child handle
This adds no public effect verb, `Awaitable` instance or awaitability table row
leaves the classifier's recognized names and compiled-body effect/awaitability surface unchanged
the guard is a runtime/task-layer mechanism on the existing trusted executor/carrier substrate, not a source-level end-to-end IO theorem, and it changes neither the transport-abort destination nor the proof trusted base
The contract is [`tests/compiled-item-guard-contract.md`](../tests/compiled-item-guard-contract.md) CIG1–CIG3
Limits of the awaited-item guard.
pinned-body machine's op-route awaits lower through `(PinnedConn.route c).awaitOp` in `LeanIn/Runtime/Net.lean`; its raw-throw propagation and fail-slot behavior are unchanged
existing pinned MA contracts stay green
direct public `LeanIn.Async.awaitOp` carries no failure channel and keeps raw-throw propagation
generic hand-written `Task.Async.spawn` children whose result type carries no failure value cannot map a raw `IO.Error` to `α`
no fabricated default value or new handle representation
hand-written `Async.finallyWith` and `Process.withSpawn`/`withSpawnPinned` bodies run `body.step` unguarded in `Async.finallyWith`
raw IO-lift step-`throw` in a hand-written bracket body remains outside the finalizer guarantee
compiled awaited-item guard does not change that bracket guarantee
a raw throw raised inline inside a callback invoked by an item whose route or token belongs to another context and which was not pushed through the awaited context routes remains outside
EOF
}

cig4_async_claims() {
  cat <<'EOF'
Guarded awaited item.
a raw `IO.Error` thrown by the computation's synchronous `op.step`, by an item carrying the awaited context token (`Task.Item.ofDeferred`), or by any item pushed through the awaited context's `resume`/`routeAt`/`resumeShared` routes — including cancel-less `Task.Item.ofAction` and items carrying another token
sets the awaited token so later queued steps are skipped, keeps the item's outer cancellation skip, and enters the machine's failure channel once through `IntoRaise.ofIOError`
compiled `finally do` finalizers run before delivery and a spawned child's `Task` handle settles with the failure value before `Task.select`/`Runtime.Leaf.race` returns, leaving no unsettled child handle
No new public effect verb, `Awaitable` instance or awaitability table row is added
Pinned-body `PinnedConnRoute.awaitOp` in `LeanIn/Runtime/Net.lean` keeps its raw-throw propagation and fail-slot behavior unchanged
direct public `LeanIn.Async.awaitOp` carries no failure channel and keeps raw-throw propagation
generic hand-written `Task.Async.spawn` children whose result type carries no failure value cannot map a raw `IO.Error` to `α`
hand-written `Async.finallyWith` and `Process.withSpawn`/`withSpawnPinned` bodies keep `Async.finallyWith`'s unguarded `body.step` and raw IO-lift step-throw boundary
a raw throw raised inline inside a callback invoked by an item whose route or token belongs to another context and which was not pushed through the awaited context routes remains outside
The guard is a runtime/task-layer mechanism on the existing trusted executor/carrier substrate: no source-level end-to-end IO theorem is claimed, and the transport-abort destination and proof trusted base are unchanged.
routed into the machine's failure channel by the awaited-item guard stated under Awaiting an operation from another package, which runs compiled finalizers on that fail path and settles a spawned child handle before `Task.select`/`Runtime.Leaf.race` returns
The guard's limits remain as stated above: pinned `PinnedConnRoute.awaitOp` raw-throw propagation/fail-slot behavior, direct public `LeanIn.Async.awaitOp`, generic hand-written `Task.Async.spawn` children with no failure-valued result (no fabricated default or handle representation), hand-written `Async.finallyWith`/`Process.withSpawn` bodies and a foreign-context inline callback remain outside
no new public effect verb or awaitability table row is added, and the guard is a runtime/task-layer mechanism on the existing trusted executor/carrier substrate with no source-level end-to-end IO theorem and no change to the transport-abort destination or proof trusted base
EOF
}

cig4_spec_claims() {
  cat <<'EOF'
Guarded awaited-item throws.
a raw `IO.Error` thrown by the computation's synchronous `op.step`, by an item carrying the awaited context token (`Task.Item.ofDeferred`), or by any item pushed through the awaited context's `resume`/`routeAt`/`resumeShared` routes — including cancel-less `Task.Item.ofAction` and items carrying another token
reaches the machine's failure channel once through `IntoRaise.ofIOError`
compiled `finally do` finalizers run before delivery and a spawned child's `Task` handle settles with the failure value before `Task.select`/`Runtime.Leaf.race` returns, leaving no unsettled child handle
This adds no public effect verb, `Awaitable` instance or awaitability table row
pinned-body `PinnedConnRoute.awaitOp` in `LeanIn/Runtime/Net.lean` keeps its raw-throw propagation and fail-slot behavior unchanged (existing pinned MA contracts stay green)
direct public `LeanIn.Async.awaitOp` keeps raw-throw propagation with no failure channel
generic hand-written `Task.Async.spawn` children whose result type carries no failure value cannot map a raw `IO.Error` to `α`
hand-written `Async.finallyWith`/`Process.withSpawn`/`withSpawnPinned` bodies keep `Async.finallyWith`'s unguarded `body.step` and raw IO-lift step-throw boundary
a raw throw raised inline inside a callback invoked by an item whose route or token belongs to another context and not pushed through the awaited context routes remains outside
the guard is a runtime/task-layer mechanism on the existing trusted executor/carrier substrate, with no source-level end-to-end IO theorem and no change to the transport-abort destination or proof trusted base
is guarded as stated in **Guarded awaited-item throws** below
EOF
}

cig4_mach_claims() {
  cat <<'EOF'
Guarded awaited-item raw throws.
this covers a throw from the computation's synchronous `op.step`, an item carrying the awaited context token (`Task.Item.ofDeferred`), and any item pushed through the awaited context's `resume`/`routeAt`/`resumeShared` routes (including cancel-less `Task.Item.ofAction` and other-token items)
routes through `IntoRaise.ofIOError` to the active `try` handler or the completion/direct-fail path
Compiled `finally do` finalizers run on that fail path before delivery, and a spawned child's `Task` handle settles with the failure value before `Task.select`/`Runtime.Leaf.race` returns, with no unsettled child handle.
No new public effect verb or awaitability table row is added
Limits: pinned-body `PinnedConnRoute.awaitOp` in `LeanIn/Runtime/Net.lean` keeps its raw-throw propagation and fail-slot behavior unchanged
direct public `LeanIn.Async.awaitOp` keeps raw-throw propagation with no failure channel
generic hand-written `Task.Async.spawn` children whose result type carries no failure value cannot map a raw `IO.Error` to `α` (the caller-child contract stays as before, with no fabricated default or new handle representation)
hand-written `Async.finallyWith`/`Process.withSpawn`/`withSpawnPinned` bodies keep `Async.finallyWith`'s unguarded `body.step` and their raw IO-lift step-throw boundary
a raw throw raised inline inside a callback invoked by an item whose route or token belongs to another context and not pushed through the awaited context routes remains outside
the guard is a runtime/task-layer mechanism on the existing trusted executor/carrier substrate, with no source-level end-to-end IO theorem and no change to the transport-abort destination or proof trusted base
tests/compiled-item-guard-contract.md` CIG1–CIG3
EOF
}

cig4_proc_claims() {
  cat <<'EOF'
the compiled awaited-item guard for non-pinned compiled machines does not change this bracket guarantee
pinned `PinnedConnRoute.awaitOp`, direct public `LeanIn.Async.awaitOp`, generic hand-written `Task.Async.spawn` (no failure-valued result) and foreign-context inline-callback limits remain unchanged
the unguarded hand-written `Async.finallyWith` body and raw IO-lift step-`throw` boundary that the compiled awaited-item guard does not change
EOF
}

cig4_decode_awaitability_table() {
 base64 -d <<'EOF' | gzip -dc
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
EOF
}

cig4_decode_refusal_table() {
  base64 -d <<'EOF' | gzip -dc
H4sIAAAAAAACA91c3XPbOA5/v79Cb21mkkzsdNtde3L7kL2568zetLPtzT3TEh1zKotaiorrm/7x
B4AfImVJlj/aJPvSxpYIAj+CAAiA/pb8+/PNJPmWvJfXqSwKnurowywpBfyRJe6h4n/WQvEq0Sue
pCzPRfGQVJqXr6rkXn+9lpuCq/+yL/zXhBVZ89UnLUt4v2QLkQstgMBrWfBEqmQh9SphiidrUVVA
7WJOdBOhk6WS64QlFVePwMIKCOZc4Zg/6kKLNb9WdfGhSGQBL7mvNkKv7plSgqvfJcyZ4z+xSKxX
KAbENgWKlBoSMLKQybe/fdvF6aMo+UdDp/vrvyB2oXDHojg9VtsUT6XK8GmtFC9ARKFwEpHBB6G3
iZZJwdacXq7wj5wBTKyKkZzTcz8IRyDLgCQwiiPmCUBj1siyIc1HIrdZyYq31oYmhHW08lYtoTqZ
bzOQZGK55PSI5tGwZIYw1zrna3zgdWA7gOiJevlCUQ7F+9543x6jwWyXJZrX80UbFiW2jz+g4L/D
K7/Od0UvJCLY2uvKbGPzJm7sIuFfeVprqexcBTxiWSKXaBm2BZDVIkVeNf+qx1vJfaL0g3WCcr4w
AEeaykOgfHOqn9YrBdyDt1H8QYAkCgdYE4223uBk3kIT7mDCnQoogfTAF/DsxgAsdZFx1etA8HPL
4Rzviq036sPjTP74uWF0rMvdQeunIe2B19wDLb/wAj7VeZYsMLIA3ca/UlZXxurfTq8WIKodcGUG
VCVLQW8r2DEreBPGzJMNw70FCAB7orha5uJhpYOJrK0F4vAS2myttijDrvvcN9eApCP04vlK33Zr
B+Hwds+KGw1XTAt0vSL9wvWg5G/fkOThsCs7bFD+RnhZcjOuOmj1x804IPs4HXgBeOyGOQcj844N
qYUxhYEJUXwJ8mZRpFbVCzpwAEwOD6Gr8Os/a14TD8saPCzKDKMgiCsRCJKsHfqxJBePvOu4RkFh
yArrYiQScXHo6g+KXTKw0GeXPaI6AECbzRYUfcyFePy8b8WJZsaRAUVUgcqa6XRFvmZd5pz2BCpv
sGzzwHDi4w0cAkolszo9ZZX3s9Ev2siVfnJxj2QoFPwX+OSiBk/VSt75/Wwn7RAEw32nvcukkqFQ
EBfRgQyGFnCYQ8MITILZyQ4Ppp+Gz/0gBirU++wlgPmDeA0BndycQSuXFNHS7mnO6F5af07HFNgD
bJhiTmj8WbM82Uj1haODzfhXtMDIKbFdrQRE7iWrTLAfUtMmig/ZOFA9vxfD+5E9UlWfL8JPwHSE
8uQ0/bXHQjtFcIJkRvyqLstcwGfHN2wrhGLEbgPPIJbCm4bGLsSnPmYSwwcdNp+HYPvX4XBt/4us
x5MJF63J9Li9AYFRrYKkBQYyPr2VSW7Y9ynlVl3Eb3CsiJh9PN4a0cr0pZgbwyT0M5VgP/zjt8RL
XYZnIkW0FJjT5l8ZHaUMd/ew0QrdPkbvRFwZEiGaV1VU1Nsmr6NiBxbydnPF1qpcEXBEluyHSf7R
BnbkDq4D2rxln50aktMmHseJGcKI+VtZ3kWUFU8f27Phd7MmhW+XxgasVpfCAcagBWa4qTX5hMuu
DlqZXKqDKF0iUEbn6FsDH+ZqaIiNYsK5Z8EUTocKyhD0l0QnP4X6pGTKq+q6KtmmaCWu6bsXW0bu
lIz1yDZYQ568PR6wH1/fNEwcUd3slOw7Fzcn746D9kVU5w7TwANKc5OfT9/Bz6PwdOImbVedJr/s
AwZeNVRHV17o9TF1lybPTkOGc+y9m214ulDY6c0IYZ9tkWHA2hxaY5hO9gExPulJWdfS0HD+ty/z
6i1tnHc9kYNIMozCTaB4N/Gu/7rMAY4PxczFkBPYxnbLkM2Iqgn4LlngsH7gLZmtFCQsTXmpcWks
ISQ9b1FAIDDE4AUVHQAMpPfRPf8oc5FuIX5Sstb804qhlKADVmQitpAZggdvPKy6IorKjCIKFA7R
7MQN+DGR8zjdw7I1ihPw/ONRihZsN1a/XooCZNxGFVUKCdElvRqchcjbvYOjiZT4H8betIcrzZSe
tx7trpILDYJ3PJQmlO/AEdFNYRrAxESonBV1Gai7GRkFpd9d1gjrN7tYp6xIeW5UzzABox64HsNA
KHzAB7ofXhnlbyA1qouT5cyXZxB1v7/nfmT0HkUXDWOYJGmBGcwdcVv9EDFDgH86AmDaueYsAgav
eEDlemQiZ4s8SAV1IdeAax53QGXdv5fOqDFqrp+W0DwPuxEWb3ew2K/kaS4r8q8eZYYO06FvfKNV
JrssVn22VulNqo2lK3ema8J9ngmWmwNjVa95sDEblsiCpuhi7B4mfoKonIIyi5X1ducWL0IRw/0N
nGXtKdz4yGa56OOsK0AfWzgCRl+FQHUVu3ZP5zbkt2tAPkoWg2TPwfIQlxFqP3ehdunigkuic3fT
zxM2B/j0hfOGl6RcPTLal27gzE4NBcKUQuyB02nAxUCmow+41xgtpkpW1ZWL4iNrQBHF7ua9OFq6
gwSKYP/Fwf5eXt+DONcVL2yl3398AmXdq5mn8zdWM29vuiDq0swenp6TZh7L5NEKdjuhjCQv8P//
ZOV1lIbEB2fJ7CKh55LWHZDy2LyuR3E6TL87mevdansKW70yekQQHpFSOzs7nYLfjphp5OaPo4wu
e0RQNCnrAzpGTmcxkn5q0vk7VHHzfpZdNqjn1QPMUZDvP48pign2AXUon8dbpD2gFvJ9sxT72TzE
I3YgcZA3PBLJ7+EUb1lwVrAOBexmT1iNxx/4WGlVUzmI4ngbiZopzRnlNUse4K8SYnzgHL6/3GnQ
p3CfQfyqiiv7xKayMLOiMyHhkJVdWIlAHzaKwelQNaVMzGkbk1+Fk8+N5TcMXDUMmEmuXO0Q6z/h
5GbKRtYqzPwI1EGgREYfqOP/9jRmE+t/EfBi3Vjs143TWudMXONeHtfxR2c3nyGwAULjcp6Ozxi7
9DDsvl/fmQOPAqfx/WdPyHMMZDYayHN1/Qyvdqu7qQk47fTj5o26oJ6XYDH8/FD/gNTM/nQ2LqyA
OZaUS2TF3FDZQUs0d4isls6ayyLfNrcbcK7+OSiIcEUiF+zZENBYObp6FLQ1mEPCxdOIGOO9hI/e
vH2mhYfAEKndTUfwt7O+onLqEwaHsWJN5wbfPaTWbGu5trrfZqbz1BrTsDM+F0Fi7LHWx5W6IyW5
yrhmIh+jEyzH2begRtRg4NKiTYQAXPLMHlpIg9wIc0idJeGMTuUplRrmNIuUu3NXLI9z3T+Y0Qi8
N2Eg+ZGBec+wheGaaQ1yDHvhUckBf+ZrR7Ws1LXy9tjMd9bmnDMIs4/5GMrFsVByQecl1nsoLcyd
S8Pjhn3hrnp5BLYjjtEHQtfHNRA8lOMY0PRAQDtzHb7npTlcHYFbKy3TrfpdHU9nZDsGJ9sPzkrC
OkfGo7BC2QJ1c9KgTeOdpH0HcICxGntwlhAzrpJ/IUGqBzk/7c9Xvw+qzl5O5hRvEhdo5i30kcBI
HsFOAWpTimjmQsauC76Z+TeSmyTn7NFoqJKwhPbisqSQF8IyzddeQM8jhdueBnZEclZp9F148kSp
aSqtth+QDqiDy1WhDQYfVcPbiGHJsMCNdoouTa7B8C7k1yO5Th5ZXpvV8hK4onXBsfFhwZ3RjDDD
sMQ0uNwhyv/4KkxjS8PErI0JuF3XEmOrazZcJRXkhkJQkMMxiWJwTJAL4wHN6mOdDufzlw4zXGES
hLCkOY3fb1oFaA0wi4QpwJjNXhZE5XkYFP7e1BJPEH63GtkIT7aASOFusK/QAtMoEtl2KgEemWIi
jIVxXNUncHvaMQLbghdEBaDglSzuNK/0lfn7FAgoG+JodyEBfDcz9erESQrQw0MAS8REL0ZL2JMA
EDXjGHxMX84J8BiSA7jQDIOwIAfO3hqzudQUHFjaOz561j/9LiROwm5E0B3de2R3Jwn6D6moEy/E
1jPyqoorrihXJkyvgW1DGwbBdMAZ89kgcSBDoZRhn8l7CdF2vvyECTdY30yWxOT5e1jP0cD6uszR
VARfYs7wEQhX5DJp/1B7pEkJWrwWsOTpilp/lhxHXpDgnQkKy3Zvy+stNqYss7vpJb/L6rI5RsRA
Nu0k8FIuUvSrcDQpMqaw6aRKlSgxyJwan2ZhnyUNSQNm8CquZ86XGmDTsjYhCSLg12xD5/WOWUgP
0Ct6XrLjGQ55jIB5F2nVLLhREeaKEE6MeRacqqQYUQA31KUAg3E32D2+u9TudtBFUyLwZQkbt9Iv
JOigamabbIY1zVmanXNVc0nAXfG39kUs6seWLK7zK4Qk7BvvmXwGMQs12FKU7XokwxbhloK6wJEU
lbX2H8Jk6QV9wSQJhm892yrorKcQEGfDcyecujMnei/7h7KI7LWY89GuK1e4dvUGSewNMZXFIJGE
/QMhK8xQAUOfKUzWGnsAprjjgo5l9fXkwmRipnMzCJMGYWHYJy6HS+19P/N0Pv5CON7cdCgW+Y+w
9W6EZWtSk03HdJ+I3tI+yZRb/NcIPxkjvCtx9XXRYQeu+52Xpp/OxaDUkub79ht35y2PfzNMq9L7
KzixoMxIYm67aAPuBrqqsaBAVTEKn5v6kGWwWtVaG3CDsZncFD8eh0gZp/vWw+ewiJwLFfVGpNw2
Y8J2QIdjnueyaX2XcJ7bKKE1ll4UL6UySdPASTXdlWBSVtxWbfzVB2/DifjhHEai3vaJ+k+sdlrV
rWa9KrLg2PRKNzX8bTKXbg8awokLB0HO6sJ4+0za4okJhYueKYy22HUX/j5uo1Atk34GASKQ3nSA
9AmbCE0r4T0lB0zY6nomWlcF0Km29dNvPYMHJgS6bkjYp/1N3bTZmg54W2bp0IpL3KpACmOJqsk4
lhL8dMXNnln646tNRIvIPp4udQRsGLf/hrPaFmuu1ti87/bHikBpp8ZdWEwtw6qam6mIANHqTImK
OCXq7trZlbDzueDS37QJ4gmXw6ZIMkdH//4DKJa9eHOqEBE6b0fuTZ/HkkXzq2CickeexsabDgan
YmTJUcPoR1DK5O93yeTEmSL2MXwu4VhhlKO620d86iiiTU+5vVgTVE8nVs8qzzLws5aVbr9o1dHc
PbH7IVx1im2mjtrZ2Iqkx0iZDjJ3zs39ZhwbxFD0Pf5UgPNoual4umDKO0byhRjMW+XR9lbBOWgE
8UfDayE/08XBrincsWzobuFxo/pYMZmYLqqj7/idMLSTq+YX6/6wJ5v9qxHeE/Nn2+in706n0Mls
cz3wPrwduDvb6IuFJww1HP4f9Rw8UcFfAAA=
EOF
}

cig4_detect() { # <root> <scratch> <log>; returns 0 held, 1 own-Then failure, 2 internal failure
  local root="$1" scratch="$2" log="$3"
  : >"$log" || return 2
  local missing=0 rc=0
  local -a files=(docs/interface.md docs/async-guide.md docs/design/12-machine-spec.md
    docs/design/07-compiled-machines.md LeanIn/Net/Process.lean)
  local -a producers=(cig4_interface_claims cig4_async_claims cig4_spec_claims
    cig4_mach_claims cig4_proc_claims)
  local i rel producer path norm claim
  for i in "${!files[@]}"; do
    rel="${files[$i]}"
    producer="${producers[$i]}"
    path="$root/$rel"
    norm="$scratch/cig4.$i.norm"
    if [ ! -r "$path" ]; then
      printf '%s: required documentation file is missing or unreadable\n' "$rel" >>"$log"
      missing=1
      continue
    fi
    tr '\n\r\t' '   ' <"$path" | sed 's/  */ /g' >"$norm" || return 2
    while IFS= read -r claim; do
      [ -n "$claim" ] || continue
      if ! grep -Fq -- "$claim" "$norm"; then
        printf '%s: missing required claim: %s\n' "$rel" "$claim" >>"$log"
        missing=1
      fi
    done < <("$producer")
  done

  local spec="$root/docs/design/12-machine-spec.md"
  if [ -r "$spec" ]; then
    local row_prefix='| Raw IO step throws | **documented exclusion retained (not covered)**'
    local row_count row status_cell
    row_count="$(awk -v p="$row_prefix" 'index($0,p)==1 {n++} END {print n+0}' "$spec")"
    if [ "$row_count" -ne 1 ]; then
      printf 'docs/design/12-machine-spec.md: retained PR-g row prefix present %s times, expected exactly 1\n' \
        "$row_count" >>"$log"
      missing=1
    fi
    if [ "$row_count" -eq 1 ]; then
      row="$(awk -v p="$row_prefix" 'index($0,p)==1 {print; exit}' "$spec")"
      status_cell="$(printf '%s\n' "$row" | awk -F'|' '{print $3}')"
      printf '%s' "$status_cell" |
        grep -Fq -- 'caller-supplied `Task.Async` item awaited by a non-pinned compiled machine is guarded' ||
        {
          printf 'docs/design/12-machine-spec.md: channel-matrix row status is missing required claim: %s\n' \
            'caller-supplied `Task.Async` item awaited by a non-pinned compiled machine is guarded' >>"$log"
          missing=1
        }
      printf '%s' "$status_cell" | grep -Fq -- 'CIG1–CIG3' ||
        {
          printf 'docs/design/12-machine-spec.md: channel-matrix row status is missing required claim: %s\n' \
            'CIG1–CIG3' >>"$log"
          missing=1
        }
    fi
  fi

  local iface="$root/docs/interface.md"
  if [ -r "$iface" ]; then
    local if_rows if_sha mt_rows mt_sha
    awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
      "$iface" >"$scratch/cig4.awaitability.table" || return 2
    if_rows="$(grep -c '^| ' "$scratch/cig4.awaitability.table" || true)"
    if_sha="$(sha256sum "$scratch/cig4.awaitability.table" | awk '{print $1}')" || return 2
    if [ "$if_rows" -ne 670 ]; then
      printf 'docs/interface.md: awaitability table has %s rows, expected 670\n' "$if_rows" >>"$log"
      missing=1
    fi
    if [ "$if_sha" != "a8167d5a36a3440927c0cfd948e62e4fac7f901166d5368759c316f7e75b5559" ]; then
      printf 'docs/interface.md: awaitability table sha256 %s, expected a8167d5a36a3440927c0cfd948e62e4fac7f901166d5368759c316f7e75b5559\n' \
        "$if_sha" >>"$log"
      missing=1
    fi
    awk '/^## 9\. Refusal messages/{f=1} f && /^\| MT/{print}' \
      "$iface" >"$scratch/cig4.refusal.table" || return 2
    mt_rows="$(wc -l <"$scratch/cig4.refusal.table" | tr -d ' ')"
    mt_sha="$(sha256sum "$scratch/cig4.refusal.table" | awk '{print $1}')" || return 2
    if [ "$mt_rows" -ne 82 ]; then
      printf 'docs/interface.md: refusal table has %s rows, expected 82\n' "$mt_rows" >>"$log"
      missing=1
    fi
    if [ "$mt_sha" != "1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719" ]; then
      printf 'docs/interface.md: refusal table sha256 %s, expected 1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719\n' \
        "$mt_sha" >>"$log"
      missing=1
    fi
  fi
  [ "$missing" -eq 0 ] && return 0
  return 1
}

cig4_expect() { # <expected> <root> <what>
  local expected="$1" root="$2" what="$3" rc=0
  ( cig4_detect "$root" "$tmp/cig4.self" "$tmp/cig4.self.log" ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq "$expected" ] ||
    setup_error "CIG4 detector self-control $what (expected status $expected, got $rc)" \
      "detail: $(head -n 4 "$tmp/cig4.self.log" 2>/dev/null | tr '\n' ' ')"
}

cig4_fresh_mutant() {
  rm -rf "$tmp/mutant"
  cp -a "$tmp/canonical" "$tmp/mutant" ||
    setup_error "CIG4 self-control could not copy the canonical fixture"
}

cig4_delete_line() { # <rel> <needle>
  local f="$tmp/mutant/$1" needle="$2"
  awk -v n="$needle" 'index($0,n)==0' "$f" >"$f.cig4tmp" &&
    mv "$f.cig4tmp" "$f" ||
    setup_error "CIG4 self-control could not build a mutant fixture"
}

cig4_replace_text() { # <rel> <old> <new>
  local f="$tmp/mutant/$1" old="$2" new="$3"
  awk -v o="$old" -v n="$new" '
    {
      i = index($0, o)
      if (i > 0) print substr($0, 1, i - 1) n substr($0, i + length(o))
      else print $0
    }
  ' "$f" >"$f.cig4tmp" && mv "$f.cig4tmp" "$f" ||
    setup_error "CIG4 self-control could not build a mutant fixture"
}

cig4_insert_awaitability_row() {
  local f="$tmp/mutant/docs/interface.md"
  awk '
    BEGIN { done = 0 }
    {
      print
      if (!done && index($0, "| --- | --- | --- |") == 1) {
        print "| `LeanIn.Cig4Extra.fake` | machine-op | extra fixture row |"
        done = 1
      }
    }
  ' "$f" >"$f.cig4tmp" && mv "$f.cig4tmp" "$f" ||
    setup_error "CIG4 self-control could not build a mutant fixture"
}

cig4_delete_first_mt_row() {
  local f="$tmp/mutant/docs/interface.md"
  awk '
    index($0, "| MT") == 1 && !done { done = 1; next }
    { print }
  ' "$f" >"$f.cig4tmp" && mv "$f.cig4tmp" "$f" ||
    setup_error "CIG4 self-control could not build a mutant fixture"
}

run_CIG4() {
  command -v base64 >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1 ||
    setup_error "CIG4 self-control requires base64 and gzip"
  mkdir -p "$tmp/canonical/docs/design" "$tmp/canonical/LeanIn/Net" \
    "$tmp/cig4.self" "$tmp/cig4.actual" ||
    setup_error "CIG4 cannot create its scratch directories"

  cig4_interface_claims >"$tmp/canonical/docs/interface.md"
  {
    printf '\n### Awaitability table\n'
    cig4_decode_awaitability_table
    printf '### End awaitability table\n\n## 9. Refusal messages\n'
    cig4_decode_refusal_table
  } >>"$tmp/canonical/docs/interface.md" ||
    setup_error "CIG4 could not materialize the canonical interface fixture"
  cig4_async_claims >"$tmp/canonical/docs/async-guide.md"
  {
    cig4_spec_claims
    printf '\n| Raw IO step throws | **documented exclusion retained (not covered)** for a direct raw IO-lift step `throw` in the authored body, while a raw `IO.Error` from a caller-supplied `Task.Async` item awaited by a non-pinned compiled machine is guarded (CIG1–CIG3) |\n'
  } >"$tmp/canonical/docs/design/12-machine-spec.md"
  cig4_mach_claims >"$tmp/canonical/docs/design/07-compiled-machines.md"
  cig4_proc_claims >"$tmp/canonical/LeanIn/Net/Process.lean"

  cig4_expect 0 "$tmp/canonical" "did not accept the canonical documentation set"

  cig4_fresh_mutant
  cig4_delete_line docs/interface.md 'A compiled awaited item routes raw IO step throws through the failure channel.'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed guard-scope heading"

  cig4_fresh_mutant
  cig4_replace_text docs/interface.md '`resume`/`routeAt`/`resumeShared`' 'await routes'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed route/cancel-less coverage phrase"

  cig4_fresh_mutant
  cig4_replace_text docs/async-guide.md '`Task.Item.ofDeferred`' 'the awaited item token'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed awaited-token Task.Item.ofDeferred phrase"

  cig4_fresh_mutant
  cig4_replace_text docs/design/07-compiled-machines.md '`IntoRaise.ofIOError`' '`IntoRaise`'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed failure-once IntoRaise.ofIOError phrase"

  cig4_fresh_mutant
  cig4_delete_line docs/design/12-machine-spec.md 'finalizers run before delivery and a spawned child'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed finalizer/handle-settlement phrase"

  cig4_fresh_mutant
  cig4_delete_line docs/interface.md 'This adds no public effect verb,'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed no-new-row phrase"

  cig4_fresh_mutant
  cig4_replace_text docs/interface.md 'compiled-body effect/awaitability surface unchanged' 'compiled-body surface changed'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed classifier-surface phrase"

  cig4_fresh_mutant
  cig4_replace_text docs/interface.md '`(PinnedConn.route c).awaitOp`' 'a route helper'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed pinned-route limit clause"

  cig4_fresh_mutant
  cig4_replace_text docs/interface.md 'carries no failure channel and keeps raw-throw propagation' 'keeps raw-throw propagation only'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed direct-public-awaitOp limit clause"

  cig4_fresh_mutant
  cig4_replace_text docs/interface.md 'cannot map a raw `IO.Error` to `α`' 'does not cover raw IO errors'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed generic Task.Async.spawn limit clause"

  cig4_fresh_mutant
  cig4_replace_text docs/interface.md 'bodies run `body.step` unguarded in `Async.finallyWith`' 'bodies run `body.step` directly'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed hand-written bracket-body limit clause"

  cig4_fresh_mutant
  cig4_delete_line docs/async-guide.md 'a raw throw raised inline inside a callback invoked by an item'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed foreign-context inline-callback limit clause"

  cig4_fresh_mutant
  cig4_replace_text docs/interface.md 'not a source-level end-to-end IO theorem' 'a source-level theorem'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed trusted-base/no-theorem phrase"

  cig4_fresh_mutant
  cig4_replace_text docs/design/12-machine-spec.md '**documented exclusion retained (not covered)**' '**guarded**'
  cig4_expect 1 "$tmp/mutant" "did not reject an altered PR-g row prefix"

  cig4_fresh_mutant
  cig4_delete_line docs/design/12-machine-spec.md '| Raw IO step throws |'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed PR-g row"

  cig4_fresh_mutant
  cig4_insert_awaitability_row
  cig4_expect 1 "$tmp/mutant" "did not reject an added awaitability table row"

  cig4_fresh_mutant
  cig4_delete_line docs/interface.md 'LeanIn.Net.BufReader.read?'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed awaitability table row"

  cig4_fresh_mutant
  cig4_delete_first_mt_row
  cig4_expect 1 "$tmp/mutant" "did not reject a changed refusal row count"

  cig4_fresh_mutant
  cig4_replace_text docs/interface.md "pinned connect requires the calling step's Ctx.ownerWake?" "changed refusal message"
  cig4_expect 1 "$tmp/mutant" "did not reject a changed refusal table hash"

  cig4_fresh_mutant
  cig4_delete_line LeanIn/Net/Process.lean 'the compiled awaited-item guard for non-pinned compiled machines does not change this bracket guarantee'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed Process.lean bracket qualification"

  cig4_fresh_mutant
  cig4_replace_text LeanIn/Net/Process.lean 'the unguarded hand-written `Async.finallyWith` body' 'the hand-written `Async.finallyWith` body'
  cig4_expect 1 "$tmp/mutant" "did not reject a removed withSpawnPinned bracket boundary phrase"

  local rc=0
  cig4_detect "$repo_root" "$tmp/cig4.actual" "$tmp/cig4.actual.log" || rc=$?
  if [ "$rc" -eq 2 ]; then
    setup_error "CIG4 detector could not evaluate the documentation files"
  fi
  if [ "$rc" -eq 1 ]; then
    local -a details=()
    local line
    while IFS= read -r line; do
      details+=("$line")
    done <"$tmp/cig4.actual.log"
    assertion_failed "required S2 documentation claims or pinned controls are missing or altered" "${details[@]}"
  fi
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

if [ "$scenario" = "CIG4" ]; then
  run_CIG4
  printf 'compiled-item-guard-contract|CIG4|ok\n'
  exit 0
fi

# ----------------------------------------------------------------------------------------------------------
# Run the temporary caller and dispatch to the selected scenario's detector.
# ----------------------------------------------------------------------------------------------------------
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Async.lean ]] || setup_error "LeanIn/Async.lean is absent"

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

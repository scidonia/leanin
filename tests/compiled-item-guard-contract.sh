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
bRQBAA==
EOF
}

cig4_decode_refusal_table() {
  base64 -d <<'EOF' | gzip -dc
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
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
    if [ "$if_rows" -ne 654 ]; then
      printf 'docs/interface.md: awaitability table has %s rows, expected 654\n' "$if_rows" >>"$log"
      missing=1
    fi
    if [ "$if_sha" != "60379389b77d111a712dfc10395fd5d12b8111202526d5b5d8434cf113f8a69e" ]; then
      printf 'docs/interface.md: awaitability table sha256 %s, expected 60379389b77d111a712dfc10395fd5d12b8111202526d5b5d8434cf113f8a69e\n' \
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

#!/usr/bin/env bash
#
# The lane-handoff SPSC concrete model and C trace conformance contract.
# See tests/spsc-core-refinement-contract.md.
#
# One scenario per invocation:
#   SPR1  scripted differential trace conformance over real np_spsc_* exports and the concrete model
#   SPR2  bounded deterministic exhaustive and seeded differential schedules
#   SPR3  comparator mutation, trace-parser and script-parser negative controls
#   SPR4  documentation assumptions/limits detector with near-miss controls
#   SPR5  test-only probe boundary and production-archive symbol check
#   SPR6  model source, theorem-type, witness and axiom audit with negative controls
#
# The fixture compiles a temporary -DNATIVE_SYNC_TEST build of c/lane_handoff_spsc.c, the test-only
# tests/spsc-core-refinement-driver.c and a temporary Lean differential harness importing
# LeanIn.Model.LaneHandoffSpsc into a mktemp directory, then runs the harness. No Lake target is
# added and no tracked file is written. Exit 2 is a setup failure (build, compile, link, parser,
# watchdog or precondition failure); exit 1 is a scenario assertion/comparator mismatch; exit 0 is
# every relation of the selected scenario holding.

set -uo pipefail

setup_error() {
  printf 'spsc-core-refinement-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'spsc-core-refinement-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  setup_error "cannot locate the repository root"
cd "$repo_root" || setup_error "cannot enter $repo_root"

scenario="${1:-}"
shift || true
[ "$#" -eq 0 ] || setup_error "unexpected argument: $1"
case "$scenario" in
SPR1 | SPR2 | SPR3 | SPR4 | SPR5 | SPR6) ;;
*) setup_error "usage: nix develop -c bash tests/spsc-core-refinement-contract.sh SPR1|SPR2|SPR3|SPR4|SPR5|SPR6" ;;
esac

readonly watchdog="${LEANIN_SPSC_REFINEMENT_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_SPSC_REFINEMENT_BUILD_WATCHDOG:-1800}"
readonly mem_limit="${LEANIN_SPSC_REFINEMENT_MEM:-4G}"
readonly mem_kb="${LEANIN_SPSC_REFINEMENT_MEM_KB:-4194304}"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

use_systemd_run=0
if command -v systemd-run >/dev/null 2>&1 &&
  systemd-run --user --scope --quiet -p MemoryMax=128M -p MemorySwapMax=0 -- true >/dev/null 2>&1; then
  use_systemd_run=1
fi

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# Run a bounded-memory subprocess under the watchdog: systemd-run cgroup scope when available,
# else a strict virtual-memory ulimit. No parallel fan-out is used.
run_bounded() {
  local secs="$1"
  shift
  if [ "$use_systemd_run" -eq 1 ]; then
    timeout "$secs" systemd-run --user --scope --quiet -p "MemoryMax=$mem_limit" -p MemorySwapMax=0 -- "$@"
  else
    (
      ulimit -v "$mem_kb" || exit 2
      exec timeout "$secs" "$@"
    )
  fi
}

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

assert_field_eq() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" ||
    assertion_failed "$key field is missing or not unique/nonempty" "record: [$rec]"
  [ "$got" = "$want" ] || assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

one_record() {
  local file="$1" prefix="$2" anchor="$3" label="$4" n
  n="$(awk -v p="$prefix" -v a="$anchor" 'index($0, p) == 1 && index($0, a) > 0 { n++ } END { print n + 0 }' "$file")"
  [ "$n" -eq 1 ] ||
    assertion_failed "$label: produced $n records, expected 1" "output: $(tail -n 30 "$file")"
  awk -v p="$prefix" -v a="$anchor" 'index($0, p) == 1 && index($0, a) > 0 { print; exit }' "$file"
}

run_harness_mode() {
  local mode="$1" out="$2" err="$3" rc=0
  run_bounded "$watchdog" "$tmp/sprharness" "$mode" >"$out" 2>"$err" || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "$mode did not finish before the watchdog ($watchdog s)" "output: $(tail -n 20 "$out")"
  fi
  if [ "$rc" -eq 2 ]; then
    setup_error "$mode harness reported a setup failure" "$(tail -n 20 "$err")"
  fi
  if [ "$rc" -ne 0 ]; then
    assertion_failed "$mode harness exited $rc" "$(tail -n 20 "$err")" "output: $(tail -n 20 "$out")"
  fi
}

# =====================================================================================================
# Temporary native driver and Lean differential harness build
# =====================================================================================================

write_harness_source() {
  cat >"$tmp/SPRHarness.lean" <<'HARNESS_LEAN'
import LeanIn.Model.LaneHandoffSpsc

open LeanIn.Model.LaneHandoffSpsc

namespace SPRHarness

@[extern "spsc_spr_trace_script"]
opaque sprTraceScript (script : @& String) : IO String

private def maxU64 : Nat := 18446744073709551615
private def maxScalar : Nat := 9223372036854775807
private def maxSteps : Nat := 512
private def maxTokens : Nat := 8
private def maxTokenLen : Nat := 63

private def allDigits (s : String) : Bool :=
  !s.isEmpty && s.toList.all (fun c => c >= '0' && c <= '9')

private def parseNatBounded (digitsBound bound : Nat) (s : String) : Except String Nat :=
  if !allDigits s then
    .error s!"malformed decimal '{s}'"
  else if s.length > digitsBound then
    .error s!"decimal '{s}' has more than {digitsBound} digits"
  else
    match String.toNat? s with
    | none => .error s!"malformed decimal '{s}'"
    | some n =>
        if n <= bound then .ok n
        else .error s!"decimal '{s}' exceeds bound {bound}"

private def parseU64 (label s : String) : Except String Nat :=
  match parseNatBounded 20 maxU64 s with
  | .error e => .error s!"malformed or overflowing {label} '{s}': {e}"
  | .ok n => .ok n

private def parseScalarId (label s : String) : Except String Nat :=
  match parseNatBounded 19 maxScalar s with
  | .error e => .error s!"malformed or overflowing {label} '{s}': {e}"
  | .ok n => .ok n

private def joinComma (l : List Nat) : String :=
  match l with
  | [] => "-"
  | x :: xs => String.intercalate "," ((x :: xs).map toString)

private def isWs (c : Char) : Bool := c == ' ' || c == '\t' || c == '\r'

private def tokenizeLine (lineNo : Nat) (s : String) : Except String (List String) := do
  let rec finishToken (curRev : List Char) (acc : List String) : Except String (List String) := do
    if curRev.isEmpty then
      pure acc
    else
      let tok := String.ofList curRev.reverse
      if tok.length > maxTokenLen then
        throw s!"line {lineNo}: token exceeds {maxTokenLen} bytes"
      if acc.length + 1 > maxTokens then
        throw s!"line {lineNo}: too many tokens"
      pure (acc ++ [tok])
  let rec loop : List Char → List Char → List String → Except String (List String)
    | [], curRev, acc => finishToken curRev acc
    | c :: cs, curRev, acc =>
        if c.toNat == 0 then
          throw s!"line {lineNo}: NUL byte in script"
        else if isWs c then
          match finishToken curRev acc with
          | .error e => .error e
          | .ok acc' => loop cs [] acc'
        else
          loop cs (c :: curRev) acc
  loop s.toList [] []

private inductive SOp where
  | new (cap : Nat)
  | attachProducer (owner : Nat)
  | attachConsumer (owner : Nat)
  | offer (pid owner : Nat)
  | take (owner : Nat)
  | arm (owner : Nat)
  | drainWake (owner : Nat)
  | close (owner : Nat)
  | cancel (owner : Nat)

private structure ParseState where
  newSeen : Bool
  newOk : Bool
  producerAttached : Bool
  consumerAttached : Bool
  producerOwner : Option Nat
  phaseOpen : Bool
  steps : Nat

private def parseOp (st : ParseState) (lineNo : Nat) (toks : List String) :
    Except String (ParseState × Option SOp) := do
  match toks with
  | [] => throw s!"line {lineNo}: empty operation"
  | op :: args =>
      let known :=
        op == "new" || op == "attachProducer" || op == "attachConsumer" ||
        op == "offer" || op == "take" || op == "arm" || op == "drainWake" ||
        op == "close" || op == "cancel"
      if !known then throw s!"line {lineNo}: unknown op '{op}'"
      if st.steps >= maxSteps then
        throw s!"line {lineNo}: script step overflow (max {maxSteps})"
      if op == "new" then
        match args with
        | [capTok] =>
            if st.newSeen then throw s!"line {lineNo}: duplicate new (one ring per script)"
            if st.steps != 0 then throw s!"line {lineNo}: new must be the first operation"
            let cap ← parseU64 "capacity" capTok
            let ok := spscValidCapacity cap
            pure ({ st with
                    newSeen := true
                    newOk := ok
                    steps := st.steps + 1 }, some (.new cap))
        | _ => throw s!"line {lineNo}: new expects exactly one capacity token"
      else
        if !st.newSeen then throw s!"line {lineNo}: first operation must be new"
        if !st.newOk then throw s!"line {lineNo}: operation after failed new"
        if op == "attachProducer" || op == "attachConsumer" then
          match args with
          | [ownerTok] =>
              let owner ← parseU64 "owner" ownerTok
              if op == "attachProducer" then
                if st.phaseOpen && !st.producerAttached then
                  pure ({ st with
                          producerAttached := true
                          producerOwner := some owner
                          steps := st.steps + 1 }, some (.attachProducer owner))
                else
                  pure ({ st with steps := st.steps + 1 }, some (.attachProducer owner))
              else
                if st.phaseOpen && !st.consumerAttached then
                  pure ({ st with
                          consumerAttached := true
                          steps := st.steps + 1 }, some (.attachConsumer owner))
                else
                  pure ({ st with steps := st.steps + 1 }, some (.attachConsumer owner))
          | _ => throw s!"line {lineNo}: {op} expects one owner"
        else if op == "offer" then
          match args with
          | [pidTok, ownerTok] =>
              let pid ← parseScalarId "payload id" pidTok
              let owner ← parseU64 "owner" ownerTok
              if !st.producerAttached then
                throw s!"line {lineNo}: missing producer attach handle"
              pure ({ st with steps := st.steps + 1 }, some (.offer pid owner))
          | _ => throw s!"line {lineNo}: offer expects one payload id and one owner"
        else if op == "take" || op == "arm" || op == "drainWake" then
          match args with
          | [ownerTok] =>
              let owner ← parseU64 "owner" ownerTok
              if !st.consumerAttached then
                throw s!"line {lineNo}: missing consumer attach handle"
              let mo : SOp :=
                if op == "take" then .take owner
                else if op == "arm" then .arm owner
                else .drainWake owner
              pure ({ st with steps := st.steps + 1 }, some mo)
          | _ => throw s!"line {lineNo}: {op} expects one owner"
        else if op == "close" || op == "cancel" then
          match args with
          | [ownerTok] =>
              let owner ← parseU64 "owner" ownerTok
              if !st.producerAttached then
                throw s!"line {lineNo}: missing producer attach handle"
              let phaseOpen := st.phaseOpen && !(st.producerOwner == some owner)
              let mo : SOp := if op == "close" then .close owner else .cancel owner
              pure ({ st with
                      phaseOpen := phaseOpen
                      steps := st.steps + 1 }, some mo)
          | _ => throw s!"line {lineNo}: {op} expects one owner"
        else
          throw s!"line {lineNo}: unknown op '{op}'"

private def parseScriptLines (st : ParseState) (lineNo : Nat) :
    List String → Except String (List SOp)
  | [] => .ok []
  | line :: rest =>
      let trimmed := line.trimAscii.toString
      if trimmed.isEmpty then
        parseScriptLines st (lineNo + 1) rest
      else
        match trimmed.toList with
        | '#' :: _ => parseScriptLines st (lineNo + 1) rest
        | _ =>
            match tokenizeLine lineNo line with
            | .error e => .error e
            | .ok [] => .error s!"line {lineNo}: empty operation"
            | .ok toks =>
                match parseOp st lineNo toks with
                | .error e => .error e
                | .ok (st', none) => parseScriptLines st' (lineNo + 1) rest
                | .ok (st', some mo) =>
                    match parseScriptLines st' (lineNo + 1) rest with
                    | .error e => .error e
                    | .ok ops => .ok (mo :: ops)

private def parseScript (script : String) : Except String (List SOp) :=
  let init : ParseState :=
    { newSeen := false, newOk := false, producerAttached := false,
      consumerAttached := false, producerOwner := none, phaseOpen := true, steps := 0 }
  match parseScriptLines init 1 (script.splitOn "\n") with
  | .error e => .error e
  | .ok [] => .error "empty script"
  | .ok ops => .ok ops

-- ---------------------------------------------------------------------------------------------------
-- Model execution and canonical observation
-- ---------------------------------------------------------------------------------------------------

private structure SpscObs where
  capacity : Nat
  head : Nat
  tail : Nat
  armed : Nat
  phase : String
  cancelled : Nat
  wakeFailed : Nat
  queued : List Nat
deriving Repr, BEq, DecidableEq

private structure OwnersObs where
  producer : Option Nat
  consumer : Option Nat
deriving Repr, BEq, DecidableEq

private structure StepView where
  step : Nat
  op : String
  outcome : String
  value : Option Nat
  spsc : Option SpscObs
  owners : OwnersObs
deriving Repr, BEq, DecidableEq

private def phaseName : SpscPhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

private def offerOutcomeName : SpscOfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def cutOutcomeName : SpscCutOutcome → String
  | .cut => "cut"
  | .alreadyCut => "alreadyCut"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def armOutcomeName : SpscArmOutcome → String
  | .armed => "armed"
  | .drain => "drain"
  | .closed => "closed"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def wakeDrainOutcomeName : SpscWakeDrainOutcome → String
  | .noWake => "noWake"
  | .woke => "woke"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def attachOutcomeName : SpscAttachOutcome → String
  | .attached => "attached"
  | .alreadyAttached => "alreadyAttached"
  | .closed => "closed"

private def modelObs (s : SpscState) : SpscObs :=
  { capacity := s.capacity
    head := s.head
    tail := s.tail
    armed := if s.armed then 1 else 0
    phase := phaseName s.phase
    cancelled := if s.cancelled then 1 else 0
    wakeFailed := if s.wakeFailed then 1 else 0
    queued := spscQueued s }

private def modelOwners (s : SpscState) : OwnersObs :=
  { producer := s.producerOwner, consumer := s.consumerOwner }

private def emptyOwners : OwnersObs := { producer := none, consumer := none }

private def baseStep (stepNo : Nat) (op outcome : String) (s : Option SpscState)
    (value : Option Nat) : StepView :=
  { step := stepNo, op := op, outcome := outcome, value := value
    spsc := s.map modelObs
    owners := match s with
      | none => emptyOwners
      | some st => modelOwners st }

private def execModelOp (st : Option SpscState) (stepNo : Nat) (op : SOp) :
    Except String (Option SpscState × StepView) := do
  match op with
  | .new cap =>
      match st with
      | some _ => throw "internal: duplicate new"
      | none =>
          match spscNew cap with
          | none => pure (none, baseStep stepNo "new" "err" none none)
          | some s => pure (some s, baseStep stepNo "new" "ok" (some s) none)
  | .attachProducer owner =>
      let some s := st | throw "internal: operation without ring"
      let r := spscAttachProducer s owner
      pure (some r.state, baseStep stepNo "attachProducer" (attachOutcomeName r.outcome)
        (some r.state) none)
  | .attachConsumer owner =>
      let some s := st | throw "internal: operation without ring"
      let r := spscAttachConsumer s owner
      pure (some r.state, baseStep stepNo "attachConsumer" (attachOutcomeName r.outcome)
        (some r.state) none)
  | .offer pid owner =>
      let some s := st | throw "internal: operation without ring"
      let r := spscOffer s owner pid .delivered
      pure (some r.state, baseStep stepNo "offer" (offerOutcomeName r.outcome)
        (some r.state) none)
  | .take owner =>
      let some s := st | throw "internal: operation without ring"
      let r := spscTake s owner
      let outcome := match r.outcome with
        | .item _ => "item"
        | .empty => "empty"
        | .closed => "closed"
        | .wrongOwner => "wrongOwner"
      let value := match r.outcome with
        | .item p => some p
        | _ => none
      pure (some r.state, baseStep stepNo "take" outcome (some r.state) value)
  | .arm owner =>
      let some s := st | throw "internal: operation without ring"
      let r := spscArm s owner
      pure (some r.state, baseStep stepNo "arm" (armOutcomeName r.outcome) (some r.state) none)
  | .drainWake owner =>
      let some s := st | throw "internal: operation without ring"
      let read : SpscDoorbellRead := if s.doorbellPending then .woke else .empty
      let r := spscDrainWake s owner read
      pure (some r.state, baseStep stepNo "drainWake" (wakeDrainOutcomeName r.outcome)
        (some r.state) none)
  | .close owner =>
      let some s := st | throw "internal: operation without ring"
      let r := spscClose s owner .delivered
      pure (some r.state, baseStep stepNo "close" (cutOutcomeName r.outcome) (some r.state) none)
  | .cancel owner =>
      let some s := st | throw "internal: operation without ring"
      let r := spscCancel s owner .delivered
      pure (some r.state, baseStep stepNo "cancel" (cutOutcomeName r.outcome) (some r.state) none)

private def runModelOps : Option SpscState → Nat → List SOp → Except String (List StepView)
  | _, _, [] => .ok []
  | st, stepNo, op :: rest =>
      match execModelOp st stepNo op with
      | .error e => .error e
      | .ok (st', view) =>
          match runModelOps st' (stepNo + 1) rest with
          | .error e => .error e
          | .ok views => .ok (view :: views)

private def modelTrace (script : String) : Except String (List StepView) :=
  match parseScript script with
  | .error e => .error e
  | .ok ops => runModelOps none 1 ops

-- ---------------------------------------------------------------------------------------------------
-- Trace parsing and field-bound comparison
-- ---------------------------------------------------------------------------------------------------

private def parseNatList (label s : String) : Except String (List Nat) :=
  if s == "-" then pure []
  else
    let rec go : List String → Except String (List Nat)
      | [] => pure []
      | x :: xs =>
          match parseNatBounded 19 maxScalar x with
          | .error e => .error s!"{label}: {e}"
          | .ok n =>
              match go xs with
              | .error e => .error e
              | .ok ns => pure (n :: ns)
    go (s.splitOn ",")

private def parseSpscField (s : String) : Except String (Option SpscObs) := do
  if s == "-" then
    pure none
  else
    match s.splitOn ":" with
    | [capS, headS, tailS, armedS, phaseS, cancelledS, wakeS, queuedS] =>
        let capacity ← parseNatBounded 20 maxU64 capS
        let head ← parseNatBounded 20 maxU64 headS
        let tail ← parseNatBounded 20 maxU64 tailS
        let armed ← parseNatBounded 20 maxU64 armedS
        if armed > 1 then throw s!"spsc.armed: expected 0 or 1, got '{armedS}'"
        if !(phaseS == "open" || phaseS == "closing" || phaseS == "closed") then
          throw s!"spsc.phase: unknown phase '{phaseS}'"
        let cancelled ← parseNatBounded 20 maxU64 cancelledS
        if cancelled > 1 then throw s!"spsc.cancelled: expected 0 or 1, got '{cancelledS}'"
        let wakeFailed ← parseNatBounded 20 maxU64 wakeS
        if wakeFailed > 1 then throw s!"spsc.wakeFailed: expected 0 or 1, got '{wakeS}'"
        let queued ← parseNatList "spsc.queued" queuedS
        pure (some { capacity, head, tail, armed, phase := phaseS, cancelled, wakeFailed, queued })
    | _ => throw s!"spsc: expected 8 colon-separated fields in '{s}'"

private def parseOwnerField (label s : String) : Except String (Option Nat) := do
  if s == "none" then
    pure none
  else
    let n ← parseNatBounded 20 maxU64 s
    pure (some n)

private def parseOwnersField (s : String) : Except String OwnersObs := do
  match s.splitOn ":" with
  | [pS, cS] =>
      let producer ← parseOwnerField "owners.producer" pS
      let consumer ← parseOwnerField "owners.consumer" cS
      pure { producer, consumer }
  | _ => throw s!"owners: expected 2 colon-separated fields in '{s}'"

private def kv (key : String) (part : String) : Except String String :=
  match part.splitOn "=" with
  | [k, v] => if k == key then pure v else throw s!"expected field {key}"
  | _ => throw s!"malformed field '{part}'"

private def parseTraceLine (lineNo : Nat) (line : String) : Except String StepView := do
  match line.splitOn "|" with
  | tag :: rest =>
      if tag != "trace" then throw s!"line {lineNo}: expected trace record"
      match rest with
      | [pStep, pOp, pOut, pVal, pSpsc, pOwners, pDone] =>
          let stepS ← kv "step" pStep
          let opS ← kv "op" pOp
          let outS ← kv "outcome" pOut
          let valS ← kv "value" pVal
          let spscS ← kv "spsc" pSpsc
          let ownersS ← kv "owners" pOwners
          let doneS ← kv "done" pDone
          let step ← parseNatBounded 20 maxU64 stepS
          if opS.isEmpty then throw s!"line {lineNo}: empty op"
          if outS.isEmpty then throw s!"line {lineNo}: empty outcome"
          if doneS != "1" then throw s!"line {lineNo}: done must be 1"
          let value ←
            if valS == "-" then pure none
            else
              match parseNatBounded 19 maxScalar valS with
              | .error e => throw s!"value: {e}"
              | .ok n => pure (some n)
          let spsc ← parseSpscField spscS
          let owners ← parseOwnersField ownersS
          pure { step, op := opS, outcome := outS, value, spsc, owners }
      | _ => throw s!"line {lineNo}: expected 7 fields after trace"
  | [] => throw s!"line {lineNo}: empty trace line"

private def trimTrailingEmpty : List String → List String
  | [] => []
  | l :: ls =>
      let rest := trimTrailingEmpty ls
      if l.isEmpty && rest.isEmpty then [] else l :: rest

private def parseTraceLines : Nat → List String → Except String (List StepView)
  | _, [] => pure []
  | n, l :: ls =>
      match parseTraceLine n l with
      | .error e => .error e
      | .ok v =>
          match parseTraceLines (n + 1) ls with
          | .error e => .error e
          | .ok vs => pure (v :: vs)

private def parseTrace (text : String) : Except String (List StepView) :=
  let ls := trimTrailingEmpty (text.splitOn "\n")
  if ls.isEmpty then .error "empty trace"
  else parseTraceLines 1 ls

private def renderOptNat : Option Nat → String
  | none => "-"
  | some n => toString n

private def eqFieldS (step : Nat) (field cv mv : String) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={cv} model={mv}"

private def eqFieldN (step : Nat) (field : String) (cv mv : Nat) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={cv} model={mv}"

private def compareSpsc (step : Nat) : Option SpscObs → Option SpscObs → Except String Unit
  | none, none => pure ()
  | some c, some m => do
      eqFieldN step "spsc.capacity" c.capacity m.capacity
      eqFieldN step "spsc.head" c.head m.head
      eqFieldN step "spsc.tail" c.tail m.tail
      eqFieldN step "spsc.armed" c.armed m.armed
      eqFieldS step "spsc.phase" c.phase m.phase
      eqFieldN step "spsc.cancelled" c.cancelled m.cancelled
      eqFieldN step "spsc.wakeFailed" c.wakeFailed m.wakeFailed
      if c.queued.length != m.queued.length then
        throw s!"step={step} field=spsc.queuedCount c={c.queued.length} model={m.queued.length}"
      else
        eqFieldS step "spsc.queued" (joinComma c.queued) (joinComma m.queued)
  | some c, none => throw s!"step={step} field=spsc c={c.capacity}:{c.head}:{c.tail}:{c.armed}:{c.phase}:{c.cancelled}:{c.wakeFailed}:{joinComma c.queued} model=-"
  | none, some m => throw s!"step={step} field=spsc c=- model={m.capacity}:{m.head}:{m.tail}:{m.armed}:{m.phase}:{m.cancelled}:{m.wakeFailed}:{joinComma m.queued}"

private def compareOwners (step : Nat) (co mo : OwnersObs) : Except String Unit := do
  if co.producer != mo.producer then
    throw s!"step={step} field=owners.producer c={renderOptNat co.producer} model={renderOptNat mo.producer}"
  if co.consumer != mo.consumer then
    throw s!"step={step} field=owners.consumer c={renderOptNat co.consumer} model={renderOptNat mo.consumer}"

private def compareStep (cs ms : StepView) : Except String Unit := do
  if cs.step != ms.step then
    throw s!"step={cs.step} field=step c={cs.step} model={ms.step}"
  eqFieldS cs.step "op" cs.op ms.op
  eqFieldS cs.step "outcome" cs.outcome ms.outcome
  if cs.value != ms.value then
    throw s!"step={cs.step} field=value c={renderOptNat cs.value} model={renderOptNat ms.value}"
  compareSpsc cs.step cs.spsc ms.spsc
  compareOwners cs.step cs.owners ms.owners

private def compareTracesAux (stepNo : Nat) :
    List StepView → List StepView → Except String Unit
  | [], [] => pure ()
  | [], m => throw s!"step={stepNo} field=steps c=0 model={m.length}"
  | c, [] => throw s!"step={stepNo} field=steps c={c.length} model=0"
  | c :: cs, m :: ms =>
      match compareStep c m with
      | .error e => .error e
      | .ok _ => compareTracesAux (stepNo + 1) cs ms

private def compareTraces (cs ms : List StepView) : Except String Unit :=
  compareTracesAux 1 cs ms

-- ---------------------------------------------------------------------------------------------------
-- Differential driver helpers
-- ---------------------------------------------------------------------------------------------------

private inductive DiffResult where
  | ok
  | mismatch (diag : String)
  | setup (msg : String)

private def oneLineText (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def ioErrText : IO.Error → String
  | .userError message => oneLineText message
  | other => oneLineText (toString other)

private def runSchedule (script : String) : IO (Nat × DiffResult) := do
  try
    let cText ← sprTraceScript script
    let cSteps ←
      match parseTrace cText with
      | .ok s => pure s
      | .error e => return (0, .setup s!"C trace parse error: {e}")
    let mSteps ←
      match modelTrace script with
      | .ok s => pure s
      | .error e => return (0, .setup s!"model script error: {e}")
    match compareTraces cSteps mSteps with
    | .error e => pure (cSteps.length, .mismatch e)
    | .ok _ => pure (cSteps.length, .ok)
  catch e =>
    pure (0, .setup s!"driver setup error: {ioErrText e}")

private def scriptOf (lines : List String) : String :=
  String.intercalate "\n" lines ++ "\n"

private def runScriptList (cases : List (String × String)) : IO UInt32 := do
  let mut total := 0
  for (name, script) in cases do
    let (steps, res) ← runSchedule script
    match res with
    | .ok =>
        IO.println s!"trace|role=differential|case={name}|steps={steps}|mismatches=0|done=1"
        total := total + steps
    | .mismatch diag =>
        IO.eprintln s!"spr: differential mismatch case={name}: {diag}"
        return 1
    | .setup msg =>
        IO.eprintln s!"spr: setup failure case={name}: {msg}"
        return 2
  IO.println s!"batch|role=differential|scripts={cases.length}|steps={total}|mismatches=0|done=1"
  pure 0

-- ---------------------------------------------------------------------------------------------------
-- SPR1 scripted schedules
-- ---------------------------------------------------------------------------------------------------

private def spr1Scripts : List (String × String) :=
  [ ("new-zero", scriptOf [ "new 0" ])
  , ("new-nonpow2", scriptOf [ "new 3" ])
  , ("new-at-max", scriptOf [ "new 4611686018427387904" ])
  , ("new-over-max", scriptOf [ "new 4611686018427387909" ])
  , ("cap1-fifo-arm", scriptOf
      [ "new 1", "attachProducer 7", "attachConsumer 9", "arm 9", "arm 9"
      , "offer 11 7", "drainWake 9", "drainWake 9", "take 9", "arm 9"
      , "offer 12 7", "take 9", "drainWake 9", "close 7", "take 9"
      , "offer 13 7", "cancel 7" ])
  , ("cap2-wrap-full", scriptOf
      [ "new 2", "attachProducer 7", "attachConsumer 9", "offer 1 7", "offer 2 7"
      , "offer 3 7", "drainWake 9", "take 9", "offer 3 7", "take 9", "take 9"
      , "arm 9", "offer 4 7", "close 7", "drainWake 9", "take 9", "arm 9"
      , "take 9", "offer 5 7" ])
  , ("cap4-close-drain", scriptOf
      [ "new 4", "attachProducer 7", "attachConsumer 9", "offer 1 7", "offer 2 7"
      , "offer 3 7", "offer 4 7", "offer 5 7", "close 7", "close 7", "cancel 7"
      , "offer 6 7", "take 9", "take 9", "take 9", "take 9", "take 9", "arm 9" ])
  , ("cap8-arm-drain", scriptOf
      [ "new 8", "attachProducer 7", "attachConsumer 9", "offer 1 7", "arm 9"
      , "take 9", "arm 9", "arm 9", "offer 2 7", "drainWake 9", "take 9"
      , "drainWake 9" ])
  , ("cap8-cancel-armed", scriptOf
      [ "new 8", "attachProducer 7", "attachConsumer 9", "arm 9", "cancel 7"
      , "cancel 7", "drainWake 9", "drainWake 9", "offer 10 7", "take 9"
      , "attachProducer 8", "attachConsumer 10", "take 10", "arm 9" ])
  , ("close-armed-empty", scriptOf
      [ "new 1", "attachProducer 7", "attachConsumer 9", "arm 9", "close 7"
      , "cancel 7", "drainWake 9", "arm 9", "take 9", "attachConsumer 10" ])
  , ("cancel-drain-fifo", scriptOf
      [ "new 2", "attachProducer 7", "attachConsumer 9", "offer 1 7", "offer 2 7"
      , "cancel 7", "cancel 7", "offer 3 7", "take 9", "take 9", "take 9" ])
  , ("owner-mismatches-duplicate", scriptOf
      [ "new 2", "attachProducer 7", "attachProducer 7", "attachProducer 8"
      , "attachConsumer 9", "attachConsumer 10", "offer 11 8", "close 8"
      , "cancel 8", "take 8", "arm 8", "drainWake 8", "arm 9", "offer 11 8"
      , "offer 11 7", "close 8", "drainWake 8", "close 7", "offer 11 8"
      , "offer 11 7", "take 9", "take 9" ])
  , ("attach-after-cut", scriptOf
      [ "new 1", "attachProducer 7", "close 7", "attachConsumer 9"
      , "attachProducer 8", "offer 11 7", "cancel 7" ])
  ]

-- ---------------------------------------------------------------------------------------------------
-- SPR2 bounded deterministic schedules
-- ---------------------------------------------------------------------------------------------------

private def spscAlphabet (pos : Nat) : List String :=
  [ s!"offer {100 + pos} 7", "take 9", "arm 9", "drainWake 9", "close 7", "cancel 7" ]

private def sequencesOfLen (alphabetAt : Nat → List String) (pos len : Nat) : List (List String) :=
  match len with
  | 0 => [[]]
  | len' + 1 =>
      (alphabetAt pos).flatMap (fun op =>
        (sequencesOfLen alphabetAt (pos + 1) len').map (fun rest => op :: rest))

private def exhaustiveSchedules : List String :=
  [1, 2].flatMap fun cap =>
    ([1, 2, 3].flatMap fun len =>
      (sequencesOfLen spscAlphabet 0 len).map fun seq =>
        scriptOf (("new " ++ toString cap) :: "attachProducer 7" :: "attachConsumer 9" :: seq))

private structure Gen where
  s : UInt64

private def Gen.next (g : Gen) : UInt64 × Gen :=
  let s' := g.s * 6364136223846793005 + 1442695040888963407
  (s', { s := s' })

private def pick (xs : List Nat) (i : Nat) : Nat :=
  match xs with
  | [] => 0
  | x :: rest => if i == 0 then x else pick rest (i - 1)

private def genSeededOps (idx : Nat) : Nat → Nat → Gen → List String
  | _, 0, _ => []
  | j, rem + 1, g =>
      let (r, g') := g.next
      let pid := 100000 + idx * 1000 + j
      let op :=
        match r.toNat % 6 with
        | 0 => s!"offer {pid} 7"
        | 1 => "take 9"
        | 2 => "arm 9"
        | 3 => "drainWake 9"
        | 4 => "close 7"
        | _ => "cancel 7"
      op :: genSeededOps idx (j + 1) rem g'

private def genSeededSchedule (seed : UInt64) (idx : Nat) : String :=
  let g0 : Gen := { s := seed * 6364136223846793005 + UInt64.ofNat (idx + 1) }
  let (r0, g1) := g0.next
  let cap := pick [1, 2, 4] (r0.toNat % 3)
  let (r1, g2) := g1.next
  let len := 1 + (r1.toNat % 12)
  let prelude := [s!"new {cap}", "attachProducer 7", "attachConsumer 9"]
  scriptOf (prelude ++ genSeededOps idx 0 len g2)

private def seededSchedules : List String :=
  [1, 268, 4242].flatMap fun seed =>
    (List.range 32).map fun idx => genSeededSchedule (UInt64.ofNat seed) idx

private def runBatch (caseName : String) (scripts : List String) : IO (Nat × Nat × UInt32) := do
  let mut totalSteps := 0
  let mut count := 0
  for script in scripts do
    let (steps, res) ← runSchedule script
    match res with
    | .ok =>
        totalSteps := totalSteps + steps
        count := count + 1
    | .mismatch diag =>
        IO.eprintln s!"spr: differential mismatch case={caseName} schedule={count + 1}: {diag}"
        return (count, totalSteps, 1)
    | .setup msg =>
        IO.eprintln s!"spr: setup failure case={caseName} schedule={count + 1}: {msg}"
        return (count, totalSteps, 2)
  IO.println s!"trace|role=differential|case={caseName}|schedules={count}|steps={totalSteps}|mismatches=0|done=1"
  pure (count, totalSteps, 0)

private def runSPR2 : IO UInt32 := do
  let (c1, s1, rc1) ← runBatch "exhaustive-spsc" exhaustiveSchedules
  if rc1 != 0 then return rc1
  let (c2, s2, rc2) ← runBatch "generated-seeded" seededSchedules
  if rc2 != 0 then return rc2
  IO.println s!"batch|role=differential|schedules={c1 + c2}|steps={s1 + s2}|mismatches=0|done=1"
  pure 0

-- ---------------------------------------------------------------------------------------------------
-- SPR3 comparator mutation and parser controls
-- ---------------------------------------------------------------------------------------------------

private def getPair (script : String) : IO (Except String (List StepView × List StepView)) := do
  try
    let cText ← sprTraceScript script
    match parseTrace cText with
    | .error e => pure (.error s!"C trace parse error: {e}")
    | .ok cSteps =>
        match modelTrace script with
        | .error e => pure (.error s!"model script error: {e}")
        | .ok mSteps => pure (.ok (cSteps, mSteps))
  catch e =>
    pure (.error s!"driver setup error: {ioErrText e}")

private def updateStepAt (target : Nat) (f : StepView → StepView) :
    List StepView → Option (List StepView)
  | [] => none
  | s :: ss =>
      if s.step == target then some (f s :: ss)
      else
        match updateStepAt target f ss with
        | none => none
        | some ss' => some (s :: ss')

private def mutStep (steps : List StepView) (n : Nat) (f : StepView → StepView) :
    List StepView :=
  match updateStepAt n f steps with
  | some s => s
  | none => steps

private def mapSpscOf (f : SpscObs → SpscObs) (s : StepView) : StepView :=
  match s.spsc with
  | some c => { s with spsc := some (f c) }
  | none => s

private def mapOwnersOf (f : OwnersObs → OwnersObs) (s : StepView) : StepView :=
  { s with owners := f s.owners }

private def dropLastStep : List StepView → List StepView
  | [] => []
  | [_] => []
  | s :: rest => s :: dropLastStep rest

private def mutationBaseScript : String := scriptOf
  [ "new 4", "attachProducer 7", "attachConsumer 9", "offer 1 7", "offer 2 7"
  , "take 9", "take 9", "arm 9", "offer 3 7", "drainWake 9", "take 9"
  , "arm 9", "close 7", "drainWake 9", "take 9" ]

private def containsSub (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

private def mutationControl (name : String) (expectedStep : Nat) (expectedField : String)
    (mSteps : List StepView) (mutated : List StepView) : Except String Unit := do
  match compareTraces mutated mSteps with
  | .ok _ => throw s!"mutation control {name} was accepted"
  | .error diag =>
      let pat := s!"step={expectedStep} field={expectedField}"
      if !containsSub diag pat then
        throw s!"mutation control {name} produced '{diag}', expected prefix '{pat}'"
      pure ()

private def recordMutation (name : String) (expectedStep : Nat) (expectedField : String)
    (mSteps : List StepView) (mutated : List StepView) : IO UInt32 := do
  match mutationControl name expectedStep expectedField mSteps mutated with
  | .error e =>
      IO.eprintln s!"spr: {e}"
      pure 1
  | .ok _ =>
      IO.println s!"ctl|role=mutation-control|case={name}|rejected=1|step={expectedStep}|field={expectedField}|done=1"
      pure 0

private def parserControl (name : String) (text : String) : IO UInt32 := do
  match parseTrace text with
  | .error diag =>
      IO.println s!"ctl|role=trace-parser-control|case={name}|rejected=1|diagnostic={diag}|done=1"
      pure 0
  | .ok _ =>
      IO.eprintln s!"spr: trace parser control {name} was accepted"
      pure 1

private def runSPR3 : IO UInt32 := do
  let basePair ← getPair mutationBaseScript
  match basePair with
  | .error e =>
      IO.eprintln s!"spr: SPR3 setup failure: {e}"
      return 2
  | .ok (cSteps, mSteps) =>
      match compareTraces cSteps mSteps with
      | .error e =>
          IO.eprintln s!"spr: affirmative control pair rejected: {e}"
          return 1
      | .ok _ =>
          IO.println s!"ctl|role=positive-control|case=valid-pair|accepted=1|steps={cSteps.length}|done=1"
          let mutationCases : List (String × Nat × String × List StepView) :=
            [ ("outcome", 4, "outcome",
                mutStep cSteps 4 (fun s => { s with outcome := "full" }))
            , ("value", 6, "value",
                mutStep cSteps 6 (fun s => { s with value := some 2 }))
            , ("capacity", 1, "spsc.capacity",
                mutStep cSteps 1 (mapSpscOf (fun c => { c with capacity := 8 })))
            , ("head", 7, "spsc.head",
                mutStep cSteps 7 (mapSpscOf (fun c => { c with head := c.head + 1 })))
            , ("tail", 5, "spsc.tail",
                mutStep cSteps 5 (mapSpscOf (fun c => { c with tail := c.tail + 1 })))
            , ("armed", 8, "spsc.armed",
                mutStep cSteps 8 (mapSpscOf (fun c => { c with armed := 0 })))
            , ("phase", 13, "spsc.phase",
                mutStep cSteps 13 (mapSpscOf (fun c => { c with phase := "open" })))
            , ("cancelled", 13, "spsc.cancelled",
                mutStep cSteps 13 (mapSpscOf (fun c => { c with cancelled := 1 })))
            , ("wake-failed", 13, "spsc.wakeFailed",
                mutStep cSteps 13 (mapSpscOf (fun c => { c with wakeFailed := 1 })))
            , ("queued-order", 5, "spsc.queued",
                mutStep cSteps 5 (mapSpscOf (fun c => { c with queued := [2, 1] })))
            , ("queued-count", 5, "spsc.queuedCount",
                mutStep cSteps 5 (mapSpscOf (fun c => { c with queued := [1] })))
            , ("producer-owner", 2, "owners.producer",
                mutStep cSteps 2 (mapOwnersOf (fun o => { o with producer := some 8 })))
            , ("consumer-owner", 3, "owners.consumer",
                mutStep cSteps 3 (mapOwnersOf (fun o => { o with consumer := some 10 })))
            ]
          for (name, step, field, mutated) in mutationCases do
            let rc ← recordMutation name step field mSteps mutated
            if rc != 0 then return rc
          let otherPair ← getPair (scriptOf [ "new 1" ])
          match otherPair with
          | .error e =>
              IO.eprintln s!"spr: SPR3 swap schedule setup failure: {e}"
              return 2
          | .ok (otherC, otherM) =>
              match compareTraces otherC mSteps, compareTraces cSteps otherM with
              | .error diagA, .error diagB =>
                  if !(containsSub diagA "step=1 field=spsc.capacity" &&
                       containsSub diagB "step=1 field=spsc.capacity") then
                    IO.eprintln s!"spr: swapped trace diagnostics unexpected: '{diagA}' / '{diagB}'"
                    return 1
                  IO.println s!"ctl|role=mutation-control|case=swapped-traces|rejected=1|step=1|field=spsc.capacity|done=1"
              | _, _ =>
                  IO.eprintln "spr: swapped trace pair was accepted"
                  return 1
          let truncated := dropLastStep cSteps
          match compareTraces truncated mSteps with
          | .error diag =>
              if !containsSub diag s!"step={mSteps.length} field=steps" then
                IO.eprintln s!"spr: truncated trace diagnostic unexpected: '{diag}'"
                return 1
              IO.println s!"ctl|role=trace-parser-control|case=truncated-steps|rejected=1|diagnostic={diag}|done=1"
          | .ok _ =>
              IO.eprintln "spr: truncated trace was accepted"
              return 1
          let rcT ← parserControl "truncated-line"
            "trace|step=1|op=new|outcome=ok|value=-|spsc=-|owners=none:none"
          if rcT != 0 then return rcT
          let rcM ← parserControl "malformed-line"
            "trace|step=x|op=new|outcome=ok|value=-|spsc=-|owners=none:none|done=1"
          if rcM != 0 then return rcM
          IO.println s!"spr3|role=summary|mutations={mutationCases.length}|positive=1|swapped=1|truncated=1|parserControls=2|done=1"
          pure 0

private def parseControlMode (label path : String) : IO UInt32 := do
  let script ← IO.FS.readFile path
  let res : Except String (List StepView) ←
    try
      let cText ← sprTraceScript script
      match parseTrace cText with
      | .error e => pure (.error s!"C trace parse error: {e}")
      | .ok cSteps =>
          match modelTrace script with
          | .error e => pure (.error e)
          | .ok mSteps =>
              match compareTraces cSteps mSteps with
              | .error e => pure (.error e)
              | .ok _ => pure (.ok cSteps)
    catch e =>
      pure (.error (ioErrText e))
  match res with
  | .error e =>
      IO.println s!"parse|role=driver-parser|case={label}|accepted=0|status=2|diagnostic={oneLineText e}|done=1"
      IO.eprintln s!"spr parse control {label}: {oneLineText e}"
      pure 2
  | .ok steps =>
      IO.println s!"parse|role=driver-parser|case={label}|accepted=1|steps={steps.length}|done=1"
      pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["SPR1"] => runScriptList spr1Scripts
  | ["SPR2"] => runSPR2
  | ["SPR3"] => runSPR3
  | ["parse", label, path] => parseControlMode label path
  | _ =>
      IO.eprintln "usage: SPRHarness SPR1|SPR2|SPR3|parse <case> <script-path>"
      pure 2

end SPRHarness

public def main (args : List String) : IO UInt32 := SPRHarness.main args
HARNESS_LEAN
}

build_harness() {
  [[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
  [[ -f c/lane_handoff_spsc.c ]] || setup_error "c/lane_handoff_spsc.c is absent"
  [[ -f tests/spsc-core-refinement-driver.c ]] ||
    setup_error "tests/spsc-core-refinement-driver.c is absent"
  [[ -f LeanIn/Model/LaneHandoffSpsc.lean ]] ||
    setup_error "LeanIn/Model/LaneHandoffSpsc.lean is absent"

  bounded_build lake build LeanIn.Model.LaneHandoffSpsc:c >"$tmp/model-build.log" 2>&1 ||
    setup_error "LeanIn.Model.LaneHandoffSpsc:c did not build" "$(tail -n 30 "$tmp/model-build.log")"
  [[ -f .lake/build/ir/LeanIn/Model/LaneHandoffSpsc.c ]] ||
    setup_error "the built concrete model C output is absent" "run: lake build LeanIn.Model.LaneHandoffSpsc:c"
  [[ -f .lake/build/lib/lean/LeanIn/Model/LaneHandoffSpsc.olean ]] ||
    setup_error "the built concrete model olean is absent"

  local inc
  inc="$(lean --print-prefix)/include" || setup_error "lean --print-prefix failed"

  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -DNATIVE_SYNC_TEST -I"$inc" \
    -o "$tmp/lane_handoff_spsc_test.o" c/lane_handoff_spsc.c \
    >"$tmp/spsc-compile.log" 2>&1 ||
    setup_error "the test-native build of c/lane_handoff_spsc.c did not compile" "$(tail -n 30 "$tmp/spsc-compile.log")"
  [ -s "$tmp/lane_handoff_spsc_test.o" ] || setup_error "the test-native lane_handoff_spsc object is empty"

  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" \
    -o "$tmp/driver.o" tests/spsc-core-refinement-driver.c >"$tmp/driver-compile.log" 2>&1 ||
    setup_error "the SPSC trace driver did not compile" "$(tail -n 30 "$tmp/driver-compile.log")"
  [ -s "$tmp/driver.o" ] || setup_error "the SPSC trace driver object is empty"

  timeout "$build_watchdog" "${CC:-cc}" -c -O2 -fPIC -I"$inc" \
    -o "$tmp/LaneHandoffSpsc.o" .lake/build/ir/LeanIn/Model/LaneHandoffSpsc.c \
    >"$tmp/model-c-compile.log" 2>&1 ||
    setup_error "the built concrete model C output did not compile" "$(tail -n 30 "$tmp/model-c-compile.log")"
  [ -s "$tmp/LaneHandoffSpsc.o" ] || setup_error "the concrete model object is empty"

  write_harness_source
  LEAN_PATH="$repo_root/.lake/build/lib/lean:$repo_root/leanin-core/.lake/build/lib/lean" timeout "$build_watchdog" \
    lake env lean --root="$tmp" -c "$tmp/SPRHarness.c" "$tmp/SPRHarness.lean" \
    >"$tmp/harness-lean.log" 2>&1 ||
    setup_error "the temporary Lean harness did not compile" "$(tail -n 30 "$tmp/harness-lean.log")"
  [ -s "$tmp/SPRHarness.c" ] || setup_error "the temporary Lean harness produced no C output"

  timeout 300 "${CC:-cc}" -c -O2 -fPIC -I"$inc" \
    -o "$tmp/SPRHarness.o" "$tmp/SPRHarness.c" >"$tmp/harness-c-compile.log" 2>&1 ||
    setup_error "the harness C output did not compile" "$(tail -n 30 "$tmp/harness-c-compile.log")"

  timeout "$build_watchdog" lake env leanc -o "$tmp/sprharness" \
    "$tmp/SPRHarness.o" "$tmp/LaneHandoffSpsc.o" "$tmp/driver.o" "$tmp/lane_handoff_spsc_test.o" -pthread \
    >"$tmp/harness-link.log" 2>&1 ||
    setup_error "the temporary Lean harness did not link" "$(tail -n 30 "$tmp/harness-link.log")"
  [ -x "$tmp/sprharness" ] || setup_error "the temporary Lean harness executable is absent"
}

# =====================================================================================================
# SPR1 — scripted differential traces
# =====================================================================================================

run_spr1() {
  build_harness
  local out="$tmp/SPR1.out" err="$tmp/SPR1.err"
  run_harness_mode SPR1 "$out" "$err"

  local -a case_names case_steps
  case_names=(new-zero new-nonpow2 new-at-max new-over-max cap1-fifo-arm cap2-wrap-full
    cap4-close-drain cap8-arm-drain cap8-cancel-armed close-armed-empty cancel-drain-fifo
    owner-mismatches-duplicate attach-after-cut)
  case_steps=(1 1 1 1 17 19 18 12 14 10 11 22 7)
  local want_scripts=13 want_steps=134

  local i rec total=0
  for ((i = 0; i < ${#case_names[@]}; i++)); do
    rec="$(one_record "$out" "trace|role=differential|" "|case=${case_names[i]}|" "trace case ${case_names[i]}")"
    assert_field_eq "$rec" role differential
    assert_field_eq "$rec" case "${case_names[i]}"
    assert_field_eq "$rec" steps "${case_steps[i]}"
    assert_field_eq "$rec" mismatches 0
    assert_field_eq "$rec" done 1
    total=$((total + case_steps[i]))
  done
  [ "$total" -eq "$want_steps" ] || setup_error "internal expected step sum $total differs from $want_steps"
  local trace_count
  trace_count="$(awk 'index($0, "trace|role=differential|") == 1 { n++ } END { print n + 0 }' "$out")"
  [ "$trace_count" -eq "$want_scripts" ] ||
    assertion_failed "SPR1 produced $trace_count trace records, expected $want_scripts"

  rec="$(one_record "$out" "batch|role=differential|" "|scripts=${want_scripts}|" "batch summary")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" scripts "$want_scripts"
  assert_field_eq "$rec" steps "$want_steps"
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1
  printf 'spr1|role=summary|scripts=%s|steps=%s|mismatches=0|done=1\n' \
    "$want_scripts" "$want_steps"
}

# =====================================================================================================
# SPR2 — bounded deterministic exhaustive and seeded schedules
# =====================================================================================================

run_spr2() {
  build_harness
  local out="$tmp/SPR2.out" err="$tmp/SPR2.err"
  run_harness_mode SPR2 "$out" "$err"

  check_batch() {
    local case_name="$1" schedules="$2" steps="$3" rec
    rec="$(one_record "$out" "trace|role=differential|" "|case=${case_name}|" "generated batch $case_name")"
    assert_field_eq "$rec" role differential
    assert_field_eq "$rec" case "$case_name"
    assert_field_eq "$rec" schedules "$schedules"
    assert_field_eq "$rec" steps "$steps"
    assert_field_eq "$rec" mismatches 0
    assert_field_eq "$rec" done 1
  }
  check_batch exhaustive-spsc 516 3000
  check_batch generated-seeded 96 892

  local rec
  rec="$(one_record "$out" "batch|role=differential|" "|schedules=612|" "SPR2 batch summary")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" schedules 612
  assert_field_eq "$rec" steps 3892
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1
  printf 'spr2|role=summary|batches=2|schedules=612|steps=3892|mismatches=0|done=1\n'
}

# =====================================================================================================
# SPR3 — comparator mutation, trace-parser and script-parser negative controls
# =====================================================================================================

run_spr3() {
  build_harness
  local out="$tmp/SPR3.out" err="$tmp/SPR3.err"
  run_harness_mode SPR3 "$out" "$err"

  local rec
  rec="$(one_record "$out" "ctl|role=positive-control|" "|case=valid-pair|" "positive control")"
  assert_field_eq "$rec" role positive-control
  assert_field_eq "$rec" case valid-pair
  assert_field_eq "$rec" accepted 1
  assert_field_eq "$rec" steps 15
  assert_field_eq "$rec" done 1

  local mut_count=0
  while read -r mname mstep mfield; do
    rec="$(one_record "$out" "ctl|role=mutation-control|" "|case=${mname}|" "mutation control $mname")"
    assert_field_eq "$rec" role mutation-control
    assert_field_eq "$rec" case "$mname"
    assert_field_eq "$rec" rejected 1
    assert_field_eq "$rec" step "$mstep"
    assert_field_eq "$rec" field "$mfield"
    assert_field_eq "$rec" done 1
    mut_count=$((mut_count + 1))
  done <<'MUTATIONS'
outcome 4 outcome
value 6 value
capacity 1 spsc.capacity
head 7 spsc.head
tail 5 spsc.tail
armed 8 spsc.armed
phase 13 spsc.phase
cancelled 13 spsc.cancelled
wake-failed 13 spsc.wakeFailed
queued-order 5 spsc.queued
queued-count 5 spsc.queuedCount
producer-owner 2 owners.producer
consumer-owner 3 owners.consumer
swapped-traces 1 spsc.capacity
MUTATIONS
  [ "$mut_count" -eq 14 ] || setup_error "expected 14 mutation controls, checked $mut_count"

  local pname pdiag
  for pname in truncated-steps truncated-line malformed-line; do
    rec="$(one_record "$out" "ctl|role=trace-parser-control|" "|case=${pname}|" "trace parser control $pname")"
    assert_field_eq "$rec" role trace-parser-control
    assert_field_eq "$rec" case "$pname"
    assert_field_eq "$rec" rejected 1
    assert_field_eq "$rec" done 1
    pdiag="$(field "$rec" diagnostic)" || assertion_failed "parser control $pname has no diagnostic field"
    case "$pname" in
    truncated-steps)
      case "$pdiag" in
      *"step=15 field=steps"*) ;;
      *) assertion_failed "truncated-steps diagnostic '$pdiag' lacks step=15 field=steps" ;;
      esac
      ;;
    truncated-line)
      case "$pdiag" in
      *"expected 7 fields after trace"*) ;;
      *) assertion_failed "truncated-line diagnostic '$pdiag' lacks expected 7 fields after trace" ;;
      esac
      ;;
    malformed-line)
      case "$pdiag" in
      *"malformed decimal 'x'"*) ;;
      *) assertion_failed "malformed-line diagnostic '$pdiag' lacks malformed decimal 'x'" ;;
      esac
      ;;
    esac
  done

  rec="$(one_record "$out" "spr3|role=summary|" "|positive=1|" "SPR3 summary")"
  assert_field_eq "$rec" mutations 13
  assert_field_eq "$rec" positive 1
  assert_field_eq "$rec" swapped 1
  assert_field_eq "$rec" truncated 1
  assert_field_eq "$rec" parserControls 2
  assert_field_eq "$rec" done 1

  local pdir="$tmp/parse"
  mkdir -p "$pdir" || setup_error "cannot create the parser control directory"
  printf 'new 4\nattachProducer 7\nattachConsumer 9\noffer 1 7\noffer 2 7\ntake 9\ntake 9\narm 9\noffer 3 7\ndrainWake 9\ntake 9\narm 9\nclose 7\ndrainWake 9\ntake 9\n' >"$pdir/valid"
  printf 'new 1\nofferX 1 7\n' >"$pdir/unknown-op"
  printf 'new 1\nnew 2\n' >"$pdir/duplicate-new"
  printf 'attachProducer 7\nnew 1\n' >"$pdir/first-not-new"
  printf 'new 0\nattachProducer 7\n' >"$pdir/after-failed-new"
  printf 'new 12x\n' >"$pdir/malformed-capacity"
  printf 'new 18446744073709551616\n' >"$pdir/capacity-overflow"
  printf 'new 1\nattachProducer 7\noffer 9223372036854775808 7\n' >"$pdir/payload-overflow"
  printf 'new 1\nattachProducer 18446744073709551616\n' >"$pdir/owner-overflow"
  printf 'new 1\noffer 1 7\n' >"$pdir/missing-attach-producer"
  printf 'new 1\nattachProducer 7\ntake 9\n' >"$pdir/missing-attach-consumer"
  printf 'new 1\nattachProducer\n' >"$pdir/wrong-arg-count"
  printf 'new 1\n' >"$pdir/step-overflow"
  for ((i = 0; i < 512; i++)); do printf 'attachProducer 7\n' >>"$pdir/step-overflow"; done
  printf 'new 1\noffer 1 7\0\n' >"$pdir/nul-byte"
  {
    printf 'new 1\nattachProducer 7\noffer '
    printf '1%.0s' {1..70}
    printf ' 7\n'
  } >"$pdir/token-overflow"
  printf 'new 1 2 3 4 5 6 7 8 9\n' >"$pdir/line-token-overflow"

  local pout="$tmp/parse-positive.out" perr="$tmp/parse-positive.err" rc=0
  run_bounded "$watchdog" "$tmp/sprharness" parse valid "$pdir/valid" >"$pout" 2>"$perr" || rc=$?
  [ "$rc" -eq 0 ] || assertion_failed "valid script parse control exited $rc, expected 0" "$(cat "$pout" "$perr")"
  rec="$(one_record "$pout" "parse|role=driver-parser|" "|case=valid|" "valid parse positive control")"
  assert_field_eq "$rec" role driver-parser
  assert_field_eq "$rec" case valid
  assert_field_eq "$rec" accepted 1
  assert_field_eq "$rec" steps 15
  assert_field_eq "$rec" done 1

  local neg_name want_diag
  while read -r neg_name want_diag; do
    pout="$tmp/parse-$neg_name.out"
    perr="$tmp/parse-$neg_name.err"
    rc=0
    run_bounded "$watchdog" "$tmp/sprharness" parse "$neg_name" "$pdir/$neg_name" >"$pout" 2>"$perr" || rc=$?
    [ "$rc" -eq 2 ] || assertion_failed "parser negative control $neg_name exited $rc, expected setup status 2" "$(cat "$pout" "$perr")"
    rec="$(one_record "$pout" "parse|role=driver-parser|" "|case=${neg_name}|" "parser negative control $neg_name")"
    assert_field_eq "$rec" role driver-parser
    assert_field_eq "$rec" case "$neg_name"
    assert_field_eq "$rec" accepted 0
    assert_field_eq "$rec" status 2
    assert_field_eq "$rec" done 1
    neg_diag="$(field "$rec" diagnostic)" || assertion_failed "negative control $neg_name has no diagnostic field"
    case "$neg_diag" in
    *"$want_diag"*) ;;
    *) assertion_failed "negative control $neg_name diagnostic '$neg_diag' lacks '$want_diag'" ;;
    esac
  done <<'PARSE_NEG'
unknown-op unknown op
duplicate-new duplicate new
first-not-new first operation must be new
after-failed-new operation after failed new
malformed-capacity malformed or overflowing capacity
capacity-overflow malformed or overflowing capacity
payload-overflow malformed or overflowing payload id
owner-overflow malformed or overflowing owner
missing-attach-producer missing producer attach handle
missing-attach-consumer missing consumer attach handle
wrong-arg-count attachProducer expects one owner
step-overflow script step overflow
nul-byte NUL byte in script
token-overflow token exceeds 63 bytes
line-token-overflow too many tokens
PARSE_NEG

  printf 'spr3|role=summary|positive=1|mutationControls=14|traceParserControls=3|driverNegativeControls=15|driverPositiveControl=1|done=1\n'
}

# =====================================================================================================
# SPR4 — documentation assumptions/limits detector with near-miss controls
# =====================================================================================================

declare -a doc_pages=(
  "docs/design/17-spsc-refinement.md"
  "tests/spsc-core-refinement-contract.md"
)
declare -a doc_common_terms=(
  "empirical C-to-concrete-model"
  "single-threaded"
  "ordered-atomic"
  "not a refinement"
  "linearizability"
  "progress"
  "NATIVE_SYNC_TEST"
  "scalar Lean Nat"
  "Linux x86_64"
  "no C-source proof"
  "no weak-memory proof"
  "wakeFailed"
  "eventfd"
  "all eight obligations remain undischarged"
)
declare -a contract_extra_terms=(
  "SPR1"
  "SPR2"
  "SPR3"
  "SPR4"
  "SPR5"
  "SPR6"
  "Script grammar"
  "Canonical trace grammar"
  "np_spsc_test_capacity"
  "np_spsc_test_head"
  "np_spsc_test_tail"
  "np_spsc_test_armed"
  "np_spsc_test_slot_at"
  "np_spsc_test_ep_owner"
  "56fa1406853bf388fa41d2b491af3c15d4578075"
  "spsc.capacity"
  "owners.producer"
  "owners.consumer"
)
readonly stale_term="no C trace conformance harness for the SPSC ring exists"

detect_docs_tree() {
  local root="$1" log="$2" failed=0 rel file norm term
  : >"$log"
  for rel in "${doc_pages[@]}"; do
    file="$root/$rel"
    if [ ! -f "$file" ]; then
      printf 'missing-file: %s\n' "$rel" >>"$log"
      failed=1
      continue
    fi
    norm="$(tr '\n\t' '  ' <"$file" | tr -s ' ')"
    for term in "${doc_common_terms[@]}"; do
      case "$norm" in
      *"$term"*) ;;
      *)
        printf 'missing-term: %s: %s\n' "$rel" "$term" >>"$log"
        failed=1
        ;;
      esac
    done
    case "$norm" in
    *"$stale_term"*)
      printf 'stale-term: %s: %s\n' "$rel" "$stale_term" >>"$log"
      failed=1
      ;;
    esac
    if [ "$rel" = "tests/spsc-core-refinement-contract.md" ]; then
      for term in "${contract_extra_terms[@]}"; do
        case "$norm" in
        *"$term"*) ;;
        *)
          printf 'missing-term: %s: %s\n' "$rel" "$term" >>"$log"
          failed=1
          ;;
        esac
      done
    fi
  done
  return "$failed"
}

make_doc_tree() {
  local dest="$1" rel
  mkdir -p "$dest" || setup_error "cannot create isolated doc tree"
  for rel in "${doc_pages[@]}"; do
    mkdir -p "$dest/$(dirname "$rel")" || setup_error "cannot create isolated doc directory for $rel"
    cp "$repo_root/$rel" "$dest/$rel" || setup_error "cannot copy $rel into isolated doc tree"
  done
}

run_doc_negative() {
  local name="$1" rel="$2" from="$3" to="$4" expect="$5"
  local tree="$tmp/spr4-$name" log="$tmp/spr4-$name.log" norm regex
  make_doc_tree "$tree"
  regex="${from// /\\s+}"
  perl -0777 -i -pe "s/$regex/$to/g" "$tree/$rel" ||
    setup_error "doc negative control $name mutation failed"
  norm="$(tr '\n\t' '  ' <"$tree/$rel" | tr -s ' ')"
  case "$norm" in
  *"$from"*)
    setup_error "doc negative control $name did not change the target phrase"
    ;;
  esac
  if detect_docs_tree "$tree" "$log"; then
    assertion_failed "doc negative control $name was accepted by the detector"
  fi
  grep -Fq -- "$expect" "$log" ||
    assertion_failed "doc negative control $name did not report the expected relation" "$(cat "$log")"
  printf 'ctl|role=doc-negative-control|case=%s|rejected=1|relation=%s|done=1\n' "$name" "$expect"
}

run_doc_stale_claim_control() {
  local name="stale-claim-present" rel="docs/design/17-spsc-refinement.md"
  local tree="$tmp/spr4-$name" log="$tmp/spr4-$name.log" norm expect
  expect="stale-term: $rel: $stale_term"
  make_doc_tree "$tree"
  norm="$(tr '\n\t' '  ' <"$tree/$rel" | tr -s ' ')"
  case "$norm" in
  *"$stale_term"*)
    setup_error "doc negative control $name precondition failed: stale phrase already present in isolated $rel"
    ;;
  esac
  printf '%s\n' "$stale_term" >>"$tree/$rel" ||
    setup_error "doc negative control $name could not append the stale phrase to isolated $rel"
  norm="$(tr '\n\t' '  ' <"$tree/$rel" | tr -s ' ')"
  case "$norm" in
  *"$stale_term"*) ;;
  *)
    setup_error "doc negative control $name precondition failed: inserted stale phrase not present in isolated $rel"
    ;;
  esac
  if detect_docs_tree "$tree" "$log"; then
    assertion_failed "doc negative control $name was accepted by the detector"
  fi
  grep -Fxq -- "$expect" "$log" ||
    assertion_failed "doc negative control $name did not report the expected relation line" "$(cat "$log")"
  printf 'ctl|role=doc-negative-control|case=%s|rejected=1|relation=%s|done=1\n' "$name" "$expect"
}

run_spr4() {
  local log="$tmp/spr4-real.log"
  if ! detect_docs_tree "$repo_root" "$log"; then
    assertion_failed "documentation detector rejected the real pages" "$(cat "$log")"
  fi
  run_doc_negative c-source-claim "tests/spsc-core-refinement-contract.md" \
    "no C-source proof" "a C-source proof" \
    "missing-term: tests/spsc-core-refinement-contract.md: no C-source proof"
  run_doc_negative weak-memory-claim "tests/spsc-core-refinement-contract.md" \
    "no weak-memory proof" "a weak-memory proof" \
    "missing-term: tests/spsc-core-refinement-contract.md: no weak-memory proof"
  run_doc_negative discharged-obligations "tests/spsc-core-refinement-contract.md" \
    "all eight obligations remain undischarged" "all eight obligations are discharged" \
    "missing-term: tests/spsc-core-refinement-contract.md: all eight obligations remain undischarged"
  run_doc_negative removed-limits "docs/design/17-spsc-refinement.md" \
    "empirical C-to-concrete-model" "empirical trace" \
    "missing-term: docs/design/17-spsc-refinement.md: empirical C-to-concrete-model"
  run_doc_stale_claim_control
  printf 'spr4|role=summary|pages=%s|commonTerms=%s|contractTerms=%s|negativeControls=5|done=1\n' \
    "${#doc_pages[@]}" "${#doc_common_terms[@]}" "${#contract_extra_terms[@]}"
}

# =====================================================================================================
# SPR5 — test-only probe boundary and production-archive symbols
# =====================================================================================================

run_spr5() {
  [[ -f c/lane_handoff_spsc.c ]] || setup_error "c/lane_handoff_spsc.c is absent"
  [[ -f c/lane_handoff_common.c ]] || setup_error "c/lane_handoff_common.c is absent"
  bounded_build lake build lane_handoff_spsc >"$tmp/spr5-build.log" 2>&1 ||
    setup_error "the production lane_handoff_spsc archive did not build" "$(tail -n 30 "$tmp/spr5-build.log")"
  bounded_build lake build lane_handoff_common >"$tmp/spr5-common-build.log" 2>&1 ||
    setup_error "the production lane_handoff_common archive did not build" "$(tail -n 30 "$tmp/spr5-common-build.log")"

  local archive="$repo_root/.lake/build/lib/liblane_handoff_spsc.a"
  [ -f "$archive" ] || setup_error "production archive is absent: $archive"
  local objects
  objects="$(ar t "$archive" 2>/dev/null)" || setup_error "ar could not read $archive"
  printf '%s\n' "$objects" | grep -qx 'lane_handoff_spsc.o' ||
    assertion_failed "production archive has no lane_handoff_spsc.o member" "members: $objects"

  local syms
  syms="$(nm --defined-only "$archive" 2>/dev/null)" || setup_error "nm could not read $archive"
  local -a required=(
    np_spsc_new np_spsc_attach_producer np_spsc_attach_consumer np_spsc_phase
    np_spsc_queued np_spsc_cancelled np_spsc_wake_failed np_spsc_try_offer
    np_spsc_close np_spsc_cancel np_spsc_try_take np_spsc_arm np_spsc_try_drain_wake
  )
  local -a missing=() s
  for s in "${required[@]}"; do
    printf '%s\n' "$syms" | grep -Eq "[[:space:]]T $s$" || missing+=("$s")
  done
  [ "${#missing[@]}" -eq 0 ] ||
    assertion_failed "production archive lacks required symbols: ${missing[*]}"

  local prod_test_syms
  prod_test_syms="$(nm "$archive" 2>/dev/null | grep -cF 'np_spsc_test_' || true)"
  [ "$prod_test_syms" -eq 0 ] ||
    assertion_failed "production archive carries $prod_test_syms np_spsc_test_ symbol occurrence(s)"

  local affirmative_new affirmative_offer
  printf '%s\n' "$syms" | grep -Eq '[[:space:]]T np_spsc_new$' && affirmative_new=1 || affirmative_new=0
  printf '%s\n' "$syms" | grep -Eq '[[:space:]]T np_spsc_try_offer$' && affirmative_offer=1 || affirmative_offer=0
  [ "$affirmative_new" -eq 1 ] && [ "$affirmative_offer" -eq 1 ] ||
    setup_error "production symbol detector affirmative controls failed"

  local inc
  inc="$(lean --print-prefix)/include" || setup_error "lean --print-prefix failed"
  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -DNATIVE_SYNC_TEST -I"$inc" \
    -o "$tmp/spr5-test.o" c/lane_handoff_spsc.c >"$tmp/spr5-test-compile.log" 2>&1 ||
    setup_error "the test-native probe build did not compile" "$(tail -n 30 "$tmp/spr5-test-compile.log")"
  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" \
    -o "$tmp/spr5-prod.o" c/lane_handoff_spsc.c >"$tmp/spr5-prod-compile.log" 2>&1 ||
    setup_error "the production probe-less build did not compile" "$(tail -n 30 "$tmp/spr5-prod-compile.log")"

  local test_syms prod_syms
  test_syms="$(nm --defined-only "$tmp/spr5-test.o" 2>/dev/null)" ||
    setup_error "nm could not read the test-native object"
  prod_syms="$(nm --defined-only "$tmp/spr5-prod.o" 2>/dev/null)" ||
    setup_error "nm could not read the production object"

  local -a probes=(
    np_spsc_test_capacity np_spsc_test_head np_spsc_test_tail np_spsc_test_armed
    np_spsc_test_slot_at np_spsc_test_ep_owner
  )
  local probe
  for probe in "${probes[@]}"; do
    printf '%s\n' "$test_syms" | grep -Eq "[[:space:]]T $probe$" ||
      assertion_failed "test-native probe detector failed for $probe"
  done
  for s in "${required[@]}"; do
    printf '%s\n' "$test_syms" | grep -Eq "[[:space:]]T $s$" ||
      assertion_failed "test-native production symbol detector failed for $s"
    printf '%s\n' "$prod_syms" | grep -Eq "[[:space:]]T $s$" ||
      assertion_failed "production symbol detector failed for $s"
  done
  local prod_obj_test_syms
  prod_obj_test_syms="$(printf '%s\n' "$prod_syms" | grep -cF 'np_spsc_test_' || true)"
  [ "$prod_obj_test_syms" -eq 0 ] ||
    assertion_failed "production object carries $prod_obj_test_syms np_spsc_test_ symbol occurrence(s)"

  local prod_pp_test=0 test_pp_test=0 prod_pp_ctrl=0 test_pp_ctrl=0
  for probe in "${probes[@]}"; do
    local c0 c1
    c0="$(timeout 120 "${CC:-cc}" -E -P -I"$inc" c/lane_handoff_spsc.c 2>/dev/null | grep -cF -- "$probe" || true)"
    c1="$(timeout 120 "${CC:-cc}" -E -P -DNATIVE_SYNC_TEST -I"$inc" c/lane_handoff_spsc.c 2>/dev/null | grep -cF -- "$probe" || true)"
    [ "$c0" -eq 0 ] || assertion_failed "production preprocessor output exposes $probe ($c0 occurrences)"
    [ "$c1" -ge 1 ] || assertion_failed "test-native preprocessor output omits $probe"
    prod_pp_test=$((prod_pp_test + c0))
    test_pp_test=$((test_pp_test + c1))
  done
  prod_pp_ctrl="$(timeout 120 "${CC:-cc}" -E -P -I"$inc" c/lane_handoff_spsc.c 2>/dev/null | grep -cF 'np_spsc_new' || true)"
  test_pp_ctrl="$(timeout 120 "${CC:-cc}" -E -P -DNATIVE_SYNC_TEST -I"$inc" c/lane_handoff_spsc.c 2>/dev/null | grep -cF 'np_spsc_new' || true)"
  [ "$prod_pp_ctrl" -ge 1 ] && [ "$test_pp_ctrl" -ge 1 ] ||
    setup_error "preprocessor detector affirmative control failed for np_spsc_new"

  local lock_pattern='pthread_mutex_|pthread_cond_|pthread_rwlock_|pthread_spin_|uv_mutex_|uv_cond_|sem_|futex|__lll_|lean_mutex'
  objdump -dr --no-show-raw-insn "$tmp/spr5-test.o" >"$tmp/spr5-test.dis" 2>/dev/null ||
    setup_error "objdump could not disassemble the test-native object"
  awk '
    /^[0-9a-f]+ <[^>]+>:/ {
      name = $2
      gsub(/[<>:]/, "", name)
      in_probe = (name ~ /^np_spsc_test_(capacity|head|tail|armed|slot_at|ep_owner)$/)
      if (in_probe) { seen[name] = 1; print }
      next
    }
    in_probe { print }
    END {
      for (n in seen) print "PROBEFUNC " n
    }
  ' "$tmp/spr5-test.dis" >"$tmp/spr5-probes.dis"
  for probe in "${probes[@]}"; do
    grep -q "^PROBEFUNC $probe$" "$tmp/spr5-probes.dis" ||
      setup_error "probe disassembly did not include $probe"
  done
  local probe_lock_lines probe_lock_calls obj_lock_symbols
  probe_lock_lines="$(grep -Ec "$lock_pattern" "$tmp/spr5-probes.dis" || true)"
  [ "$probe_lock_lines" -eq 0 ] ||
    assertion_failed "probe functions contain $probe_lock_lines lock-related line(s)"
  probe_lock_calls="$(grep -E '[[:space:]]callq?[[:space:]]' "$tmp/spr5-probes.dis" | grep -Ec "$lock_pattern" || true)"
  [ "$probe_lock_calls" -eq 0 ] ||
    assertion_failed "probe functions contain $probe_lock_calls lock call(s)"
  obj_lock_symbols="$(nm -u "$tmp/spr5-test.o" 2>/dev/null | grep -Ec "$lock_pattern" || true)"
  [ "$obj_lock_symbols" -eq 0 ] ||
    assertion_failed "test-native object references $obj_lock_symbols lock symbol(s)"

  local common_archive="$repo_root/.lake/build/lib/liblane_handoff_common.a"
  [ -f "$common_archive" ] || setup_error "production common archive is absent: $common_archive"
  local common_syms common_names
  common_syms="$(nm --defined-only "$common_archive" 2>/dev/null)" ||
    setup_error "nm could not read $common_archive"
  common_names="$(printf '%s\n' "$common_syms" | awk '$2 == "T" && $3 ~ /^np_lane_slot_/ { print $3 }' | sort -u | paste -sd, -)"
  local expected_common="np_lane_slot_capacity,np_lane_slot_clear,np_lane_slot_close,np_lane_slot_closed,np_lane_slot_destroy,np_lane_slot_destroyed,np_lane_slot_empty,np_lane_slot_new,np_lane_slot_publish,np_lane_slot_publish_owned,np_lane_slot_ready,np_lane_slot_take"
  [ "$common_names" = "$expected_common" ] ||
    assertion_failed "c/lane_handoff_common.c production symbol set changed" "observed: $common_names" "expected: $expected_common"
  local common_test_syms common_source_test
  common_test_syms="$(nm "$common_archive" 2>/dev/null | grep -cF 'np_spsc_test_' || true)"
  [ "$common_test_syms" -eq 0 ] ||
    assertion_failed "common archive carries $common_test_syms np_spsc_test_ symbol occurrence(s)"
  common_source_test="$(grep -cE 'NATIVE_SYNC_TEST|np_spsc_test_' c/lane_handoff_common.c || true)"
  [ "$common_source_test" -eq 0 ] ||
    assertion_failed "c/lane_handoff_common.c carries $common_source_test test-guard/probe occurrence(s)"

  printf 'spr5|role=summary|object=lane_handoff_spsc.o|requiredSymbols=%s|missing=0|productionTestSymbols=%s|productionObjectTestSymbols=%s|testProbes=%s|preprocessorProdTestSymbols=%s|preprocessorTestProbeMatches=%s|preprocessorControl=%s|probeLockSymbols=%s|probeLockLines=%s|probeLockCalls=%s|commonSymbols=12|commonTestSymbols=%s|commonSourceTest=%s|done=1\n' \
    "${#required[@]}" "$prod_test_syms" "$prod_obj_test_syms" "${#probes[@]}" \
    "$prod_pp_test" "$test_pp_test" "$prod_pp_ctrl" "$obj_lock_symbols" "$probe_lock_lines" "$probe_lock_calls" \
    "$common_test_syms" "$common_source_test"
}

# =====================================================================================================
# SPR6 — model source, theorem-type, witness and axiom audit with negative controls
# =====================================================================================================

strip_lean_comments() {
  # strip_lean_comments <in> <out>
  perl -0777 -e '
    local $/;
    my $s = <STDIN>;
    my $out = "";
    my $i = 0;
    my $n = length($s);
    my $depth = 0;
    while ($i < $n) {
      my $c = substr($s, $i, 1);
      my $c2 = substr($s, $i, 2);
      if ($depth > 0) {
        if ($c2 eq "/-") { $depth++; $i += 2; next; }
        if ($c2 eq "-/") { $depth--; $i += 2; next; }
        $i++; next;
      }
      if ($c2 eq "--") {
        while ($i < $n && substr($s, $i, 1) ne "\n") { $i++; }
        next;
      }
      if ($c2 eq "/-") { $depth++; $out .= " "; $i += 2; next; }
      if ($c eq "\"") {
        $out .= "\"";
        $i++;
        while ($i < $n) {
          my $ch = substr($s, $i, 1);
          $out .= $ch;
          $i++;
          if ($ch eq "\\") {
            if ($i < $n) { $out .= substr($s, $i, 1); $i++; }
            next;
          }
          last if $ch eq "\"";
        }
        next;
      }
      $out .= $c;
      $i++;
    }
    print $out;
  ' <"$1" >"$2"
}

forbidden_source_scan() {
  local stripped="$1"
  grep -En '(^|[^[:alnum:]_])sorry([^[:alnum:]_]|$)|(^|[^[:alnum:]_])axiom[[:space:]]+[[:alnum:]_]|@\[extern|(^|[^[:alnum:]_])FFI([^[:alnum:]_]|$)|(^|[^[:alnum:]_])IO([^[:alnum:]_]|$)|libuv|(^|[^[:alnum:]_])uv_[[:alnum:]_]+' "$stripped" || true
}

write_axiom_eval_block() {
  local out="$1"
  shift
  cat >>"$out" <<'EVAL_PRE'
open Lean in
#eval show CoreM Unit from do
  let env ← getEnv
  let manifest : List String := [
EVAL_PRE
  local n
  for n in "$@"; do printf '    "%s",\n' "$n" >>"$out"; done
  cat >>"$out" <<'EVAL_POST'
  ]
  let mut seen : List String := []
  for full in manifest do
    if seen.contains full then
      IO.println s!"spr6|role=axiom-audit|status=duplicate|theorem={full}|done=1"
    else
      seen := seen ++ [full]
      match env.find? (String.toName full) with
      | none => IO.println s!"spr6|role=axiom-audit|status=unknown|theorem={full}|done=1"
      | some ci =>
          match ci with
          | .thmInfo _ =>
              let axioms ← Lean.collectAxioms (String.toName full)
              let rendered := String.intercalate ", " (axioms.toList.map toString)
              IO.println s!"spr6|role=axiom-audit|status=ok|theorem={full}|axioms=[{rendered}]|done=1"
          | _ => IO.println s!"spr6|role=axiom-audit|status=not-theorem|theorem={full}|done=1"
EVAL_POST
}

write_type_checker_body() {
  cat <<'TYPES_LEAN'
-- Approved concrete definitions and statement signatures.
example : spscCounterMod = 2 ^ 63 := rfl
example : spscMaxCapacity = 2 ^ 62 := rfl
example : ∀ n : Nat, spscWrap n = n % spscCounterMod := fun _ => rfl
example : ∀ head tail : Nat, spscOcc head tail = (tail + spscCounterMod - head) % spscCounterMod := fun _ _ => rfl
example : ∀ n : Nat, spscIsPow2 n = (List.range 62).any (fun k => n == 2 ^ k) := fun _ => rfl
example : ∀ cap : Nat, spscValidCapacity cap = (decide (0 < cap ∧ cap < spscMaxCapacity) && spscIsPow2 cap) := fun _ => rfl
example : spscInitial = ({} : SpscState) := rfl
example : ∀ (s : SpscState) (i : Nat), spscSlotIndex s i = (if s.capacity = 0 then 0 else (s.head + i) % s.capacity) := fun _ _ => rfl
example : ∀ s : SpscState, spscQueued s = (if s.capacity = 0 then [] else (List.range (spscOcc s.head s.tail)).filterMap (fun i => match s.slots[spscSlotIndex s i]? with | some (some pid) => some pid | _ => none)) := fun _ => rfl
example : Nat → Option SpscState := spscNew
example : SpscState → Nat → SpscAttachResult := spscAttachProducer
example : SpscState → Nat → SpscAttachResult := spscAttachConsumer
example : SpscState → Nat → Nat → SpscKickOutcome → SpscOfferResult := spscOffer
example : SpscState → Nat → Bool → SpscKickOutcome → SpscCutResult := spscCut
example : SpscState → Nat → SpscKickOutcome → SpscCutResult := spscClose
example : SpscState → Nat → SpscKickOutcome → SpscCutResult := spscCancel
example : SpscState → Nat → SpscTakeResult := spscTake
example : SpscState → Nat → SpscArmResult := spscArm
example : SpscState → Nat → SpscDoorbellRead → SpscWakeDrainResult := spscDrainWake
example : SpscState → SpscReleaseResult := spscReleaseShell
example : SpscState → Nat → Nat → SpscKickOutcome → SpscOfferResult := spscOfferNoWakeMutant
example : SpscState → Nat → Nat → SpscKickOutcome → SpscOfferResult → Prop := SpscOfferArmedWakeOk
example : SpscState → Nat → SpscTakeResult := spscTakeNoClearMutant
example : SpscState → Nat → SpscArmResult := spscArmClosedMutant
example : SpscState → SpscReleaseResult := spscReleasePartialMutant
example : SpscState → Nat → Nat → SpscKickOutcome → SpscOfferResult := spscOfferOwnerOrderMutant

-- Approved state fields and invariant field projections.
example (s : SpscState) : Nat := s.capacity
example (s : SpscState) : List (Option Nat) := s.slots
example (s : SpscState) : Nat := s.head
example (s : SpscState) : Nat := s.tail
example (s : SpscState) : Bool := s.armed
example (s : SpscState) : SpscPhase := s.phase
example (s : SpscState) : Bool := s.cancelled
example (s : SpscState) : Bool := s.wakeFailed
example (s : SpscState) : Option Nat := s.producerOwner
example (s : SpscState) : Option Nat := s.consumerOwner
example (s : SpscState) : Bool := s.doorbellPending
example (s : SpscState) : List Nat := s.marked
example (s : SpscState) : List Nat := s.dropped
example (s : SpscState) : Nat := s.shellCount

example (s : SpscState) (h : SpscInv s) : spscValidCapacity s.capacity = true := h.capacity_valid
example (s : SpscState) (h : SpscInv s) : s.head < spscCounterMod := h.head_bound
example (s : SpscState) (h : SpscInv s) : s.tail < spscCounterMod := h.tail_bound
example (s : SpscState) (h : SpscInv s) : spscOcc s.head s.tail ≤ s.capacity := h.occupied_bound
example (s : SpscState) (h : SpscInv s) : s.slots.length = s.capacity := h.slots_length
example (s : SpscState) (h : SpscInv s) : ∀ i < s.capacity, (s.slots[(s.head + i) % s.capacity]?).join.isSome = decide (i < spscOcc s.head s.tail) := h.slots_canonical
example (s : SpscState) (h : SpscInv s) : s.phase ≠ .open → s.wakeFailed = false → s.armed = false := h.nonopen_unarmed_unless_faulted
example (s : SpscState) (h : SpscInv s) : s.cancelled = true → s.phase ≠ .open := h.cancelled_nonopen
example (s : SpscState) (h : SpscInv s) : s.wakeFailed = true → s.phase ≠ .open := h.wake_failed_nonopen
example (s : SpscState) (h : SpscInv s) : s.marked.Nodup := h.marked_nodup
example (s : SpscState) (h : SpscInv s) (h0 : s.shellCount = 0) : s.slots = List.replicate s.capacity none ∧ s.head = 0 ∧ s.tail = 0 ∧ s.armed = false ∧ s.phase = .closed ∧ s.doorbellPending = false := h.shell_dead_quiescent h0

-- Approved enum constructors and completeness.
example : SpscPhase := SpscPhase.open
example : SpscPhase := SpscPhase.closing
example : SpscPhase := SpscPhase.closed
example : SpscOfferOutcome := SpscOfferOutcome.accepted
example : SpscOfferOutcome := SpscOfferOutcome.full
example : SpscOfferOutcome := SpscOfferOutcome.closed
example : SpscOfferOutcome := SpscOfferOutcome.wrongOwner
example : SpscOfferOutcome := SpscOfferOutcome.wakeFailed
example : SpscCutOutcome := SpscCutOutcome.cut
example : SpscCutOutcome := SpscCutOutcome.alreadyCut
example : SpscCutOutcome := SpscCutOutcome.wrongOwner
example : SpscCutOutcome := SpscCutOutcome.wakeFailed
example (payload : Nat) : SpscTakeOutcome := SpscTakeOutcome.item payload
example : SpscTakeOutcome := SpscTakeOutcome.empty
example : SpscTakeOutcome := SpscTakeOutcome.closed
example : SpscTakeOutcome := SpscTakeOutcome.wrongOwner
example : SpscArmOutcome := SpscArmOutcome.armed
example : SpscArmOutcome := SpscArmOutcome.drain
example : SpscArmOutcome := SpscArmOutcome.closed
example : SpscArmOutcome := SpscArmOutcome.wrongOwner
example : SpscArmOutcome := SpscArmOutcome.wakeFailed
example : SpscWakeDrainOutcome := SpscWakeDrainOutcome.noWake
example : SpscWakeDrainOutcome := SpscWakeDrainOutcome.woke
example : SpscWakeDrainOutcome := SpscWakeDrainOutcome.wrongOwner
example : SpscWakeDrainOutcome := SpscWakeDrainOutcome.wakeFailed
example : SpscAttachOutcome := SpscAttachOutcome.attached
example : SpscAttachOutcome := SpscAttachOutcome.alreadyAttached
example : SpscAttachOutcome := SpscAttachOutcome.closed
example : SpscPayloadEffect := SpscPayloadEffect.untouched
example : SpscPayloadEffect := SpscPayloadEffect.markedAndRetained
example : SpscPayloadEffect := SpscPayloadEffect.movedOut
example : SpscPayloadEffect := SpscPayloadEffect.droppedResidual
example : SpscKickOutcome := SpscKickOutcome.delivered
example : SpscKickOutcome := SpscKickOutcome.failed
example : SpscDoorbellRead := SpscDoorbellRead.woke
example : SpscDoorbellRead := SpscDoorbellRead.empty
example : SpscDoorbellRead := SpscDoorbellRead.failed

example (x : SpscPhase) : Nat :=
  match x with | .open => 0 | .closing => 1 | .closed => 2
example (x : SpscOfferOutcome) : Nat :=
  match x with
  | .accepted => 0 | .full => 1 | .closed => 2 | .wrongOwner => 3 | .wakeFailed => 4
example (x : SpscCutOutcome) : Nat :=
  match x with | .cut => 0 | .alreadyCut => 1 | .wrongOwner => 2 | .wakeFailed => 3
example (x : SpscTakeOutcome) : Nat :=
  match x with | .item _ => 0 | .empty => 1 | .closed => 2 | .wrongOwner => 3
example (x : SpscArmOutcome) : Nat :=
  match x with
  | .armed => 0 | .drain => 1 | .closed => 2 | .wrongOwner => 3 | .wakeFailed => 4
example (x : SpscWakeDrainOutcome) : Nat :=
  match x with | .noWake => 0 | .woke => 1 | .wrongOwner => 2 | .wakeFailed => 3
example (x : SpscAttachOutcome) : Nat :=
  match x with | .attached => 0 | .alreadyAttached => 1 | .closed => 2
example (x : SpscPayloadEffect) : Nat :=
  match x with | .untouched => 0 | .markedAndRetained => 1 | .movedOut => 2 | .droppedResidual => 3
example (x : SpscKickOutcome) : Nat :=
  match x with | .delivered => 0 | .failed => 1
example (x : SpscDoorbellRead) : Nat :=
  match x with | .woke => 0 | .empty => 1 | .failed => 2

-- Approved reachability constructors.
example : ∀ {capacity : Nat} {s : SpscState}, spscNew capacity = some s → SpscReach s := @SpscReach.new
example : ∀ {s : SpscState} {owner : Nat} {r : SpscAttachResult}, SpscReach s → spscAttachProducer s owner = r → SpscReach r.state := @SpscReach.attachProducer
example : ∀ {s : SpscState} {owner : Nat} {r : SpscAttachResult}, SpscReach s → spscAttachConsumer s owner = r → SpscReach r.state := @SpscReach.attachConsumer
example : ∀ {s : SpscState} {owner pid : Nat} {kick : SpscKickOutcome} {r : SpscOfferResult}, SpscReach s → spscOffer s owner pid kick = r → SpscReach r.state := @SpscReach.offer
example : ∀ {s : SpscState} {owner : Nat} {cancel : Bool} {kick : SpscKickOutcome} {r : SpscCutResult}, SpscReach s → spscCut s owner cancel kick = r → SpscReach r.state := @SpscReach.cut
example : ∀ {s : SpscState} {owner : Nat} {r : SpscTakeResult}, SpscReach s → spscTake s owner = r → SpscReach r.state := @SpscReach.take
example : ∀ {s : SpscState} {owner : Nat} {r : SpscArmResult}, SpscReach s → spscArm s owner = r → SpscReach r.state := @SpscReach.arm
example : ∀ {s : SpscState} {owner : Nat} {read : SpscDoorbellRead} {r : SpscWakeDrainResult}, SpscReach s → spscDrainWake s owner read = r → SpscReach r.state := @SpscReach.drainWake
example : ∀ {s : SpscState} {r : SpscReleaseResult}, SpscReach s → spscReleaseShell s = r → SpscReach r.state := @SpscReach.releaseShell

-- Approved result-structure fields.
example (r : SpscOfferResult) : SpscState := r.state
example (r : SpscOfferResult) : SpscOfferOutcome := r.outcome
example (r : SpscOfferResult) : SpscPayloadEffect := r.effect
example (r : SpscCutResult) : SpscState := r.state
example (r : SpscCutResult) : SpscCutOutcome := r.outcome
example (r : SpscTakeResult) : SpscState := r.state
example (r : SpscTakeResult) : SpscTakeOutcome := r.outcome
example (r : SpscTakeResult) : SpscPayloadEffect := r.effect
example (r : SpscArmResult) : SpscState := r.state
example (r : SpscArmResult) : SpscArmOutcome := r.outcome
example (r : SpscWakeDrainResult) : SpscState := r.state
example (r : SpscWakeDrainResult) : SpscWakeDrainOutcome := r.outcome
example (r : SpscAttachResult) : SpscState := r.state
example (r : SpscAttachResult) : SpscAttachOutcome := r.outcome
example (r : SpscReleaseResult) : SpscState := r.state
example (r : SpscReleaseResult) : List Nat := r.dropped

example : SpscInv spscInitial := spsc_initial_inv
example : ∀ (capacity : Nat), (∃ s, spscNew capacity = some s) ↔ spscValidCapacity capacity = true := spsc_new_some_iff
example : ∀ (capacity : Nat) {s : SpscState}, spscNew capacity = some s → SpscInv s := spsc_new_inv
example : ∀ {s : SpscState} {owner pid : Nat} {kick : SpscKickOutcome}, SpscInv s → SpscInv (spscOffer s owner pid kick).state := spsc_offer_inv
example : ∀ {s : SpscState} {owner : Nat} {cancel : Bool} {kick : SpscKickOutcome}, SpscInv s → SpscInv (spscCut s owner cancel kick).state := spsc_cut_inv
example : ∀ {s : SpscState} {owner : Nat}, SpscInv s → SpscInv (spscTake s owner).state := spsc_take_inv
example : ∀ {s : SpscState} {owner : Nat}, SpscInv s → SpscInv (spscArm s owner).state := spsc_arm_inv
example : ∀ {s : SpscState} {owner : Nat} {read : SpscDoorbellRead}, SpscInv s → SpscInv (spscDrainWake s owner read).state := spsc_drainWake_inv
example : ∀ {s : SpscState} {owner : Nat}, SpscInv s → SpscInv (spscAttachProducer s owner).state := spsc_attachProducer_inv
example : ∀ {s : SpscState} {owner : Nat}, SpscInv s → SpscInv (spscAttachConsumer s owner).state := spsc_attachConsumer_inv
example : ∀ {s : SpscState}, SpscInv s → SpscInv (spscReleaseShell s).state := spsc_releaseShell_inv
example : ∀ {s : SpscState}, SpscReach s → SpscInv s := spsc_reachable_inv
example : ∀ (s : SpscState) (owner pid : Nat) (kick : SpscKickOutcome), (s.shellCount = 0 ∨ s.producerOwner ≠ some owner) → (spscOffer s owner pid kick).outcome = .wrongOwner ∧ (spscOffer s owner pid kick).effect = .untouched ∧ (spscOffer s owner pid kick).state = s := spsc_offer_wrong_owner_precedes_fault
example : ∀ (s : SpscState) (owner : Nat) (cancel : Bool) (kick : SpscKickOutcome), (s.shellCount = 0 ∨ s.producerOwner ≠ some owner) → (spscCut s owner cancel kick).outcome = .wrongOwner ∧ (spscCut s owner cancel kick).state = s := spsc_cut_wrong_owner_precedes_fault
example : ∀ (s : SpscState) (owner : Nat), (s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) → (spscTake s owner).outcome = .wrongOwner ∧ (spscTake s owner).effect = .untouched ∧ (spscTake s owner).state = s := spsc_take_wrong_owner_precedes_closed
example : ∀ (s : SpscState) (owner : Nat), (s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) → (spscArm s owner).outcome = .wrongOwner ∧ (spscArm s owner).state = s := spsc_arm_wrong_owner_precedes_fault
example : ∀ (s : SpscState) (owner : Nat) (read : SpscDoorbellRead), (s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) → (spscDrainWake s owner read).outcome = .wrongOwner ∧ (spscDrainWake s owner read).state = s := spsc_drainWake_wrong_owner_precedes_fault
example : ∀ (s : SpscState) (owner pid : Nat) (kick : SpscKickOutcome), ((spscOffer s owner pid kick).outcome = .full ∨ (spscOffer s owner pid kick).outcome = .closed ∨ (spscOffer s owner pid kick).outcome = .wrongOwner) → (spscOffer s owner pid kick).effect = .untouched ∧ (spscOffer s owner pid kick).state = s := spsc_offer_prepublication_refusal_untouched
example : ∀ (s : SpscState) (owner pid : Nat) (kick : SpscKickOutcome), s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = true → (spscOffer s owner pid kick).outcome = .wakeFailed ∧ (spscOffer s owner pid kick).effect = .untouched ∧ (spscOffer s owner pid kick).state = s := spsc_offer_faulted_refusal_untouched
example : ∀ (s : SpscState) (owner pid : Nat) (kick : SpscKickOutcome), SpscInv s → s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = false → s.phase = .open → spscOcc s.head s.tail = s.capacity → (spscOffer s owner pid kick).outcome = .full ∧ (spscOffer s owner pid kick).effect = .untouched ∧ (spscOffer s owner pid kick).state = s := spsc_offer_full_refusal_untouched
example : ∀ (s : SpscState) (owner pid : Nat) (kick : SpscKickOutcome), SpscInv s → s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = false → s.phase = .open → spscOcc s.head s.tail < s.capacity → s.armed = false → (spscOffer s owner pid kick).outcome = .accepted ∧ (spscOffer s owner pid kick).effect = .markedAndRetained ∧ (spscOffer s owner pid kick).state.slots[s.tail % s.capacity]? = some (some pid) ∧ (spscOffer s owner pid kick).state.tail = spscWrap (s.tail + 1) ∧ (spscOffer s owner pid kick).state.armed = false ∧ (spscOffer s owner pid kick).state.doorbellPending = s.doorbellPending ∧ pid ∈ (spscOffer s owner pid kick).state.marked ∧ spscQueued (spscOffer s owner pid kick).state = spscQueued s ++ [pid] := spsc_offer_unarmed_publishes
example : ∀ (s : SpscState) (owner pid : Nat), SpscInv s → s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = false → s.phase = .open → spscOcc s.head s.tail < s.capacity → s.armed = true → (spscOffer s owner pid .delivered).outcome = .accepted ∧ (spscOffer s owner pid .delivered).effect = .markedAndRetained ∧ (spscOffer s owner pid .delivered).state.armed = false ∧ (spscOffer s owner pid .delivered).state.doorbellPending = true ∧ spscQueued (spscOffer s owner pid .delivered).state = spscQueued s ++ [pid] := spsc_offer_armed_delivered_wakes
example : ∀ (s : SpscState) (owner pid : Nat), SpscInv s → s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = false → s.phase = .open → spscOcc s.head s.tail < s.capacity → s.armed = true → (spscOffer s owner pid .failed).outcome = .wakeFailed ∧ (spscOffer s owner pid .failed).effect = .markedAndRetained ∧ (spscOffer s owner pid .failed).state.wakeFailed = true ∧ (spscOffer s owner pid .failed).state.phase = .closing ∧ (spscOffer s owner pid .failed).state.armed = false ∧ (spscOffer s owner pid .failed).state.slots[s.tail % s.capacity]? = some (some pid) ∧ (spscOffer s owner pid .failed).state.tail = spscWrap (s.tail + 1) ∧ spscQueued (spscOffer s owner pid .failed).state = spscQueued s ++ [pid] := spsc_offer_armed_failed_faults
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some owner → spscOcc s.head s.tail > 0 → ∃ pid, (spscTake s owner).outcome = .item pid ∧ (spscTake s owner).effect = .movedOut ∧ spscQueued s = pid :: spscQueued (spscTake s owner).state ∧ (spscTake s owner).state.head = spscWrap (s.head + 1) ∧ (spscTake s owner).state.slots[s.head % s.capacity]? = some none := spsc_take_item_moves_one
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some owner → spscOcc s.head s.tail = 0 → ((spscTake s owner).outcome = .empty ∨ (spscTake s owner).outcome = .closed) ∧ (spscTake s owner).effect = .untouched ∧ (spscTake s owner).state.slots = s.slots ∧ (spscTake s owner).state.head = s.head ∧ (spscTake s owner).state.tail = s.tail ∧ (s.phase = .open → (spscTake s owner).outcome = .empty ∧ (spscTake s owner).state = s) ∧ (s.phase ≠ .open → (spscTake s owner).outcome = .closed ∧ (spscTake s owner).state.phase = .closed) := spsc_take_empty_or_closed_untouched
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some owner → s.wakeFailed = false → s.phase = .open → spscOcc s.head s.tail = 0 → (spscArm s owner).outcome = .armed ∧ (spscArm s owner).state.armed = true ∧ (spscArm s owner).state.slots = s.slots ∧ (spscArm s owner).state.head = s.head ∧ (spscArm s owner).state.tail = s.tail ∧ (spscArm s owner).state.phase = s.phase ∧ (spscArm s owner).state.doorbellPending = s.doorbellPending := spsc_arm_empty_sets_armed
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some owner → s.wakeFailed = false → spscOcc s.head s.tail > 0 → (spscArm s owner).outcome = .drain ∧ (spscArm s owner).state = s := spsc_arm_visible_work_drains
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some owner → s.wakeFailed = false → s.phase = .closing → spscOcc s.head s.tail = 0 → (spscArm s owner).outcome = .closed ∧ (spscArm s owner).state.phase = .closed ∧ (spscArm s owner).state.armed = s.armed ∧ (spscArm s owner).state.doorbellPending = s.doorbellPending := spsc_arm_closing_empty_closes
example : ∀ (s : SpscState) (owner : Nat), (s.shellCount > 0 ∧ s.consumerOwner = some owner) → s.wakeFailed = true → (spscArm s owner).outcome = .wakeFailed ∧ (spscArm s owner).state = s := spsc_arm_faulted_fails
example : ∀ (s : SpscState) (consumerOwner producerOwner pid : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some consumerOwner → s.producerOwner = some producerOwner → (spscArm s consumerOwner).outcome = .armed → let s1 := (spscArm s consumerOwner).state; let r := spscOffer s1 producerOwner pid .delivered; r.outcome = .accepted ∧ r.state.armed = false ∧ r.state.doorbellPending = true ∧ r.effect = .markedAndRetained := spsc_arm_armed_offer_wakes
example : ∀ (s : SpscState) (owner : Nat) (cancel : Bool), SpscInv s → s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = false → s.phase = .open → s.armed = true → (spscCut s owner cancel .delivered).outcome = .cut ∧ (spscCut s owner cancel .delivered).state.phase = .closing ∧ (spscCut s owner cancel .delivered).state.armed = false ∧ (spscCut s owner cancel .delivered).state.doorbellPending = true ∧ (spscCut s owner cancel .delivered).state.cancelled = (s.cancelled || cancel) := spsc_cut_armed_delivered_kicks
example : ∀ (s : SpscState) (owner : Nat) (cancel : Bool), SpscInv s → s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = false → s.phase = .open → s.armed = true → (spscCut s owner cancel .failed).outcome = .wakeFailed ∧ (spscCut s owner cancel .failed).state.wakeFailed = true ∧ (spscCut s owner cancel .failed).state.phase = .closing ∧ (spscCut s owner cancel .failed).state.armed = false ∧ (spscCut s owner cancel .failed).state.cancelled = (s.cancelled || cancel) ∧ spscQueued (spscCut s owner cancel .failed).state = spscQueued s := spsc_cut_armed_failed_faults
example : ∀ (s : SpscState) (owner : Nat) (cancel : Bool) (kick : SpscKickOutcome), SpscInv s → s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = false → s.phase = .open → s.armed = false → (spscCut s owner cancel kick).outcome = .cut ∧ (spscCut s owner cancel kick).state.phase = .closing ∧ (spscCut s owner cancel kick).state.cancelled = (s.cancelled || cancel) ∧ (spscCut s owner cancel kick).state.doorbellPending = s.doorbellPending := spsc_cut_unarmed_no_kick
example : ∀ (s : SpscState) (owner : Nat) (cancel1 cancel2 : Bool) (kick1 : SpscKickOutcome), SpscInv s → s.shellCount > 0 → s.producerOwner = some owner → s.wakeFailed = false → s.phase = .open → (spscCut s owner cancel1 kick1).outcome = .cut → let s1 := (spscCut s owner cancel1 kick1).state; (spscCut s1 owner cancel2 .delivered).outcome = .alreadyCut ∧ (spscCut s1 owner cancel2 .delivered).state = s1 := spsc_cut_second_already
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some owner → (spscDrainWake s owner .woke).outcome = .woke ∧ (spscDrainWake s owner .woke).state.doorbellPending = false ∧ (spscDrainWake s owner .woke).state.slots = s.slots ∧ (spscDrainWake s owner .woke).state.phase = s.phase := spsc_drain_wake_woke_consumes
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some owner → s.wakeFailed = false → (spscDrainWake s owner .empty).outcome = .noWake ∧ (spscDrainWake s owner .empty).state = s := spsc_drain_wake_empty_no_wake
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.consumerOwner = some owner → (spscDrainWake s owner .failed).outcome = .wakeFailed ∧ (spscDrainWake s owner .failed).state.wakeFailed = true ∧ (spscDrainWake s owner .failed).state.phase = (if s.phase = .open then .closing else s.phase) ∧ (spscDrainWake s owner .failed).state.armed = s.armed ∧ spscQueued (spscDrainWake s owner .failed).state = spscQueued s := spsc_drain_wake_failed_faults
example : ∀ (s : SpscState) (owner : Nat), (s.shellCount > 0 ∧ s.consumerOwner = some owner) → s.wakeFailed = true → (spscDrainWake s owner .empty).outcome = .wakeFailed ∧ (spscDrainWake s owner .empty).state = s := spsc_drain_wake_faulted_empty_fails
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.phase = .open → s.producerOwner = none → (spscAttachProducer s owner).outcome = .attached ∧ (spscAttachProducer s owner).state.producerOwner = some owner ∧ (spscAttachProducer s owner).state.shellCount = s.shellCount + 1 ∧ (spscAttachProducer (spscAttachProducer s owner).state owner).outcome = .alreadyAttached ∧ (spscAttachProducer (spscAttachProducer s owner).state owner).state = (spscAttachProducer s owner).state := spsc_attach_producer_once
example : ∀ (s : SpscState) (owner : Nat), SpscInv s → s.shellCount > 0 → s.phase = .open → s.consumerOwner = none → (spscAttachConsumer s owner).outcome = .attached ∧ (spscAttachConsumer s owner).state.consumerOwner = some owner ∧ (spscAttachConsumer s owner).state.shellCount = s.shellCount + 1 ∧ (spscAttachConsumer (spscAttachConsumer s owner).state owner).outcome = .alreadyAttached ∧ (spscAttachConsumer (spscAttachConsumer s owner).state owner).state = (spscAttachConsumer s owner).state := spsc_attach_consumer_once
example : ∀ (s : SpscState) (owner : Nat), s.phase ≠ .open → (spscAttachProducer s owner).outcome = .closed ∧ (spscAttachProducer s owner).state = s ∧ (spscAttachConsumer s owner).outcome = .closed ∧ (spscAttachConsumer s owner).state = s := spsc_attach_closed_when_cut
example : ∀ (s : SpscState), SpscInv s → s.shellCount > 1 → (spscReleaseShell s).dropped = [] ∧ (spscReleaseShell s).state.shellCount = s.shellCount - 1 ∧ (spscReleaseShell s).state.slots = s.slots ∧ (spscReleaseShell s).state.head = s.head ∧ (spscReleaseShell s).state.tail = s.tail ∧ spscQueued (spscReleaseShell s).state = spscQueued s := spsc_release_not_last_keeps_queued
example : ∀ (s : SpscState), SpscInv s → s.shellCount = 1 → (spscReleaseShell s).dropped = spscQueued s ∧ (spscReleaseShell s).state.dropped = s.dropped ++ spscQueued s ∧ (spscReleaseShell s).state.shellCount = 0 ∧ spscQueued (spscReleaseShell s).state = [] ∧ (spscReleaseShell s).state.phase = .closed ∧ (spscReleaseShell (spscReleaseShell s).state).dropped = [] ∧ (spscReleaseShell (spscReleaseShell s).state).state = (spscReleaseShell s).state := spsc_release_last_drops_residual_once
example : ∃ s : SpscState, SpscReach s ∧ s.phase = .open ∧ s.armed = true ∧ spscQueued s = [] ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 := spsc_reachable_armed_witness
example : ∃ s : SpscState, SpscReach s ∧ spscOcc s.head s.tail = s.capacity ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ (spscOffer s 7 11 .delivered).outcome = .full ∧ (spscOffer s 7 11 .delivered).effect = .untouched := spsc_reachable_full_refusal_witness
example : ∃ s : SpscState, SpscReach s ∧ s.armed = true ∧ s.phase = .open ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ s.wakeFailed = false ∧ (spscOffer s 7 11 .delivered).outcome = .accepted ∧ (spscOffer s 7 11 .delivered).state.armed = false ∧ (spscOffer s 7 11 .delivered).state.doorbellPending = true ∧ SpscReach (spscOffer s 7 11 .delivered).state := spsc_reachable_armed_offer_wake_witness
example : ∃ s : SpscState, SpscReach s ∧ s.armed = true ∧ s.phase = .open ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ s.wakeFailed = false ∧ (spscOffer s 7 11 .failed).outcome = .wakeFailed ∧ (spscOffer s 7 11 .failed).state.wakeFailed = true ∧ spscQueued (spscOffer s 7 11 .failed).state = [11] ∧ SpscReach (spscOffer s 7 11 .failed).state := spsc_reachable_armed_offer_fault_witness
example : ∃ (s sCut sTaken sClosed : SpscState), SpscReach s ∧ s.capacity = 1 ∧ s.phase = .open ∧ spscQueued s = [10] ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ (spscClose s 7 .delivered).outcome = .cut ∧ (spscClose s 7 .delivered).state = sCut ∧ SpscReach sCut ∧ sCut.phase = .closing ∧ spscQueued sCut = [10] ∧ (spscTake sCut 9).outcome = .item 10 ∧ (spscTake sCut 9).state = sTaken ∧ SpscReach sTaken ∧ sTaken.phase = .closing ∧ spscQueued sTaken = [] ∧ (spscTake sTaken 9).outcome = .closed ∧ (spscTake sTaken 9).state = sClosed ∧ SpscReach sClosed ∧ sClosed.phase = .closed ∧ spscQueued sClosed = [] ∧ sClosed.producerOwner = some 7 ∧ sClosed.consumerOwner = some 9 := spsc_reachable_close_drain_witness
example : ∃ (s0 s1 s2 s3 s4 : SpscState), SpscReach s0 ∧ s0.capacity = 1 ∧ s0.phase = .open ∧ s0.producerOwner = some 7 ∧ s0.consumerOwner = some 9 ∧ spscQueued s0 = [] ∧ (spscOffer s0 7 10 .delivered).outcome = .accepted ∧ (spscOffer s0 7 10 .delivered).state = s1 ∧ SpscReach s1 ∧ spscQueued s1 = [10] ∧ s1.slots = [some 10] ∧ s1.head = 0 ∧ s1.tail = 1 ∧ (spscTake s1 9).outcome = .item 10 ∧ (spscTake s1 9).state = s2 ∧ SpscReach s2 ∧ spscQueued s2 = [] ∧ s2.slots = [none] ∧ s2.head = 1 ∧ s2.tail = 1 ∧ (spscOffer s2 7 11 .delivered).outcome = .accepted ∧ (spscOffer s2 7 11 .delivered).state = s3 ∧ SpscReach s3 ∧ spscQueued s3 = [11] ∧ s3.slots = [some 11] ∧ s3.head = 1 ∧ s3.tail = 2 ∧ (spscTake s3 9).outcome = .item 11 ∧ (spscTake s3 9).state = s4 ∧ SpscReach s4 ∧ spscQueued s4 = [] ∧ s4.slots = [none] ∧ s4.head = 2 ∧ s4.tail = 2 ∧ s4.capacity = 1 ∧ s4.shellCount = 3 := spsc_reachable_capacity_one_reuse_witness
example : ∃ s : SpscState, SpscReach s ∧ s.shellCount = 1 ∧ spscQueued s = [11] ∧ (spscReleaseShell s).dropped = [11] ∧ SpscReach (spscReleaseShell s).state := spsc_reachable_release_residual_witness
example : ∃ s : SpscState, SpscReach s ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ (spscOffer s 8 11 .delivered).outcome = .wrongOwner ∧ (spscOffer s 8 11 .delivered).effect = .untouched := spsc_reachable_wrong_owner_witness
example : ∃ s : SpscState, SpscReach s ∧ s.armed = true ∧ s.phase = .open ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ s.wakeFailed = false ∧ ¬ SpscOfferArmedWakeOk s 7 11 .delivered (spscOfferNoWakeMutant s 7 11 .delivered) := bad_offer_no_wake_mutant_rejected
example : ∃ s : SpscState, SpscReach s ∧ s.consumerOwner = some 9 ∧ spscOcc s.head s.tail > 0 ∧ ¬ SpscInv (spscTakeNoClearMutant s 9).state := bad_take_no_clear_mutant_breaks_inv
example : ∃ s : SpscState, SpscReach s ∧ s.consumerOwner = some 9 ∧ s.phase = .closed ∧ s.wakeFailed = false ∧ ¬ SpscInv (spscArmClosedMutant s 9).state := bad_arm_closed_arms_mutant_breaks_inv
example : ∃ s : SpscState, SpscReach s ∧ s.shellCount = 1 ∧ !(spscQueued s).isEmpty ∧ ¬ SpscInv (spscReleasePartialMutant s).state := bad_release_partial_mutant_breaks_inv
example : ∃ s : SpscState, SpscReach s ∧ s.wakeFailed = true ∧ s.producerOwner = some 7 ∧ (spscOfferOwnerOrderMutant s 8 11 .delivered).outcome = .wakeFailed ∧ ¬ ((spscOfferOwnerOrderMutant s 8 11 .delivered).outcome = .wrongOwner ∧ (spscOfferOwnerOrderMutant s 8 11 .delivered).effect = .untouched ∧ (spscOfferOwnerOrderMutant s 8 11 .delivered).state = s) := bad_offer_owner_order_mutant_rejected
TYPES_LEAN
}

axioms_bad_list() {
  local raw="${1#[}"
  raw="${raw%]}"
  [ -n "$raw" ] || return 0
  local out="" ax
  local IFS=','
  for ax in $raw; do
    ax="$(printf '%s' "$ax" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    [ -n "$ax" ] || continue
    case "$ax" in
    propext | Classical.choice | Quot.sound) ;;
    *) out="${out:+$out,}$ax" ;;
    esac
  done
  printf '%s' "$out"
}

run_spr6() {
  [[ -f LeanIn/Model/LaneHandoffSpsc.lean ]] ||
    setup_error "LeanIn/Model/LaneHandoffSpsc.lean is absent"
  local work="$tmp/spr6"
  mkdir -p "$work" || setup_error "cannot create SPR6 scratch directory"

  local build_rc=0
  timeout "$build_watchdog" lake build LeanIn.Model.LaneHandoffSpsc >"$work/build.log" 2>&1 || build_rc=$?
  [ "$build_rc" -ne 124 ] ||
    setup_error "lake build LeanIn.Model.LaneHandoffSpsc exceeded its watchdog ($build_watchdog s)"
  [ "$build_rc" -eq 0 ] ||
    setup_error "lake build LeanIn.Model.LaneHandoffSpsc failed (exit $build_rc)" "$(tail -n 40 "$work/build.log")"
  printf 'spr6|role=build|target=LeanIn.Model.LaneHandoffSpsc|exit=%s|done=1\n' "$build_rc"

  strip_lean_comments LeanIn/Model/LaneHandoffSpsc.lean "$work/model.stripped"
  local forbidden
  forbidden="$(forbidden_source_scan "$work/model.stripped")"
  if [ -n "$forbidden" ]; then
    assertion_failed "model source contains a forbidden token (sorry/axiom/@[extern]/FFI/IO/libuv/uv_)" "$forbidden"
  fi
  printf 'ctl|role=source-control|case=model-source|accepted=1|forbiddenTokens=0|done=1\n'

  [[ -f LeanIn/Task/Sync.lean ]] || setup_error "LeanIn/Task/Sync.lean is absent"
  strip_lean_comments LeanIn/Task/Sync.lean "$work/sync.stripped"
  local sync_extern
  sync_extern="$(grep -cF -- '@[extern' "$work/sync.stripped" || true)"
  [ "$sync_extern" -gt 0 ] ||
    setup_error "source detector failed to resolve @[extern] in LeanIn/Task/Sync.lean"
  printf 'ctl|role=source-control|case=task-sync-extern|resolved=1|matches=%s|done=1\n' "$sync_extern"

  printf 'theorem syntheticSorryTheorem : True := by sorry\n' >"$work/synthetic-sorry.lean"
  strip_lean_comments "$work/synthetic-sorry.lean" "$work/synthetic-sorry.stripped"
  local sorry_source_hits
  sorry_source_hits="$(forbidden_source_scan "$work/synthetic-sorry.stripped" | grep -cF 'sorry' || true)"
  [ "$sorry_source_hits" -gt 0 ] ||
    setup_error "source detector failed to reject sorry in a synthetic file"
  printf 'ctl|role=source-control|case=sorry-token|rejected=1|token=sorry|done=1\n'

  printf 'import Lean\naxiom customBadAxiom : False\ntheorem customAxiomTheorem : False := customBadAxiom\n' \
    >"$work/synthetic-custom-axiom.lean"
  strip_lean_comments "$work/synthetic-custom-axiom.lean" "$work/synthetic-custom-axiom.stripped"
  local axiom_source_hits
  axiom_source_hits="$(forbidden_source_scan "$work/synthetic-custom-axiom.stripped" | grep -cE 'axiom[[:space:]]+customBadAxiom' || true)"
  [ "$axiom_source_hits" -gt 0 ] ||
    setup_error "source detector failed to reject a synthetic custom axiom file"
  printf 'ctl|role=source-control|case=custom-axiom-token|rejected=1|token=axiom|done=1\n'

  local -a spr6_theorems=(
    spsc_initial_inv spsc_new_some_iff spsc_new_inv spsc_offer_inv spsc_cut_inv
    spsc_take_inv spsc_arm_inv spsc_drainWake_inv spsc_attachProducer_inv
    spsc_attachConsumer_inv spsc_releaseShell_inv spsc_reachable_inv
    spsc_offer_wrong_owner_precedes_fault spsc_cut_wrong_owner_precedes_fault
    spsc_take_wrong_owner_precedes_closed spsc_arm_wrong_owner_precedes_fault
    spsc_drainWake_wrong_owner_precedes_fault spsc_offer_prepublication_refusal_untouched
    spsc_offer_faulted_refusal_untouched spsc_offer_full_refusal_untouched
    spsc_offer_unarmed_publishes spsc_offer_armed_delivered_wakes
    spsc_offer_armed_failed_faults spsc_take_item_moves_one
    spsc_take_empty_or_closed_untouched spsc_arm_empty_sets_armed
    spsc_arm_visible_work_drains spsc_arm_closing_empty_closes spsc_arm_faulted_fails
    spsc_arm_armed_offer_wakes spsc_cut_armed_delivered_kicks
    spsc_cut_armed_failed_faults spsc_cut_unarmed_no_kick spsc_cut_second_already
    spsc_drain_wake_woke_consumes spsc_drain_wake_empty_no_wake
    spsc_drain_wake_failed_faults spsc_drain_wake_faulted_empty_fails
    spsc_attach_producer_once spsc_attach_consumer_once spsc_attach_closed_when_cut
    spsc_release_not_last_keeps_queued spsc_release_last_drops_residual_once
    spsc_reachable_armed_witness spsc_reachable_full_refusal_witness
    spsc_reachable_armed_offer_wake_witness spsc_reachable_armed_offer_fault_witness
    spsc_reachable_close_drain_witness spsc_reachable_capacity_one_reuse_witness
    spsc_reachable_release_residual_witness spsc_reachable_wrong_owner_witness
    bad_offer_no_wake_mutant_rejected bad_take_no_clear_mutant_breaks_inv
    bad_arm_closed_arms_mutant_breaks_inv bad_release_partial_mutant_breaks_inv
    bad_offer_owner_order_mutant_rejected
  )
  local dups
  dups="$(printf '%s\n' "${spr6_theorems[@]}" | sort | uniq -d)"
  [ -z "$dups" ] || setup_error "the theorem manifest has duplicate names: $dups"

  {
    printf 'import Lean\nimport LeanIn.Model.LaneHandoffSpsc\n\nopen Lean\nopen LeanIn.Model.LaneHandoffSpsc\n\n'
    write_type_checker_body
    printf '\n'
  } >"$work/SPR6Checker.lean"
  local -a full_names=()
  local t
  for t in "${spr6_theorems[@]}"; do
    full_names+=("LeanIn.Model.LaneHandoffSpsc.$t")
  done
  write_axiom_eval_block "$work/SPR6Checker.lean" "${full_names[@]}"

  local checker_rc=0
  timeout "$build_watchdog" lake env lean "$work/SPR6Checker.lean" >"$work/checker.log" 2>&1 || checker_rc=$?
  [ "$checker_rc" -ne 124 ] ||
    setup_error "the temporary SPR6 checker exceeded its watchdog ($build_watchdog s)"
  [ "$checker_rc" -eq 0 ] ||
    setup_error "the temporary SPR6 checker did not compile (missing declaration or failed type annotation)" \
      "$(grep -n -m 40 -E 'error:|unknown identifier|type mismatch' "$work/checker.log" || true)" \
      "$(tail -n 20 "$work/checker.log")"

  local audit_records rec full axioms bad
  audit_records="$(grep -c '^spr6|role=axiom-audit|' "$work/checker.log" || true)"
  [ "$audit_records" -eq "${#spr6_theorems[@]}" ] ||
    assertion_failed "axiom audit produced $audit_records records, expected ${#spr6_theorems[@]}"
  for full in "${full_names[@]}"; do
    rec="$(one_record "$work/checker.log" "spr6|role=axiom-audit|" "|theorem=$full|" "axiom record $full")"
    assert_field_eq "$rec" status ok
    axioms="$(field "$rec" axioms)" || assertion_failed "axiom record for $full has no axioms field" "record: [$rec]"
    bad="$(axioms_bad_list "$axioms")"
    if [ -n "$bad" ]; then
      assertion_failed "theorem $full depends on non-allowed axiom(s): $bad" "axioms=[$axioms]"
    fi
  done
  printf 'spr6|role=axiom-audit|theorems=%s|allowed=propext,Classical.choice,Quot.sound|sorryAx=absent|done=1\n' "${#spr6_theorems[@]}"

  # Same-run synthetic allowed theorem control.
  {
    printf 'import Lean\ntheorem syntheticAllowedTheorem (p : Prop) : p → p := fun h => h\n'
    write_axiom_eval_block /dev/stdout syntheticAllowedTheorem
  } >"$work/allowed.lean"
  local ctl_rc=0
  timeout "$watchdog" lake env lean "$work/allowed.lean" >"$work/allowed.log" 2>&1 || ctl_rc=$?
  [ "$ctl_rc" -ne 124 ] || setup_error "synthetic allowed theorem control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "synthetic allowed theorem control did not compile" "$(tail -n 20 "$work/allowed.log")"
  rec="$(one_record "$work/allowed.log" "spr6|role=axiom-audit|" "|theorem=syntheticAllowedTheorem|" "allowed control")"
  assert_field_eq "$rec" status ok
  axioms="$(field "$rec" axioms)" || assertion_failed "allowed control has no axioms field"
  bad="$(axioms_bad_list "$axioms")"
  [ -z "$bad" ] || assertion_failed "synthetic allowed theorem control was rejected" "bad=$bad axioms=[$axioms]"
  printf 'ctl|role=axiom-control|case=allowed-theorem|accepted=1|theorem=syntheticAllowedTheorem|axioms=%s|done=1\n' "$axioms"

  # Negative control: same auditor on a synthetic custom axiom theorem.
  {
    printf 'import Lean\naxiom customBadAxiom : False\ntheorem customAxiomTheorem : False := customBadAxiom\n'
    write_axiom_eval_block /dev/stdout customAxiomTheorem
  } >"$work/custom-axiom.lean"
  ctl_rc=0
  timeout "$watchdog" lake env lean "$work/custom-axiom.lean" >"$work/custom-axiom.log" 2>&1 || ctl_rc=$?
  [ "$ctl_rc" -ne 124 ] || setup_error "synthetic custom axiom control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "synthetic custom axiom control did not compile" "$(tail -n 20 "$work/custom-axiom.log")"
  rec="$(one_record "$work/custom-axiom.log" "spr6|role=axiom-audit|" "|theorem=customAxiomTheorem|" "custom axiom control")"
  assert_field_eq "$rec" status ok
  axioms="$(field "$rec" axioms)" || assertion_failed "custom axiom control has no axioms field"
  bad="$(axioms_bad_list "$axioms")"
  case ",$bad," in
  *,customBadAxiom,*) ;;
  *) assertion_failed "custom axiom auditor did not reject customBadAxiom" "bad=$bad axioms=[$axioms]" ;;
  esac
  printf 'ctl|role=axiom-control|case=custom-axiom|rejected=1|theorem=customAxiomTheorem|axiom=customBadAxiom|done=1\n'

  # Negative control: same auditor on a synthetic sorry theorem.
  {
    printf 'import Lean\ntheorem syntheticSorryTheorem : True := by sorry\n'
    write_axiom_eval_block /dev/stdout syntheticSorryTheorem
  } >"$work/sorry-axiom.lean"
  ctl_rc=0
  timeout "$watchdog" lake env lean "$work/sorry-axiom.lean" >"$work/sorry-axiom.log" 2>&1 || ctl_rc=$?
  [ "$ctl_rc" -ne 124 ] || setup_error "synthetic sorry control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "synthetic sorry control did not compile" "$(tail -n 20 "$work/sorry-axiom.log")"
  rec="$(one_record "$work/sorry-axiom.log" "spr6|role=axiom-audit|" "|theorem=syntheticSorryTheorem|" "sorry control")"
  assert_field_eq "$rec" status ok
  axioms="$(field "$rec" axioms)" || assertion_failed "sorry control has no axioms field"
  bad="$(axioms_bad_list "$axioms")"
  case ",$bad," in
  *,sorryAx,*) ;;
  *) assertion_failed "sorry auditor did not reject sorryAx" "bad=$bad axioms=[$axioms]" ;;
  esac
  printf 'ctl|role=axiom-control|case=sorry|rejected=1|theorem=syntheticSorryTheorem|axiom=sorryAx|done=1\n'

  # Auditor controls for unknown and duplicate manifest names.
  {
    printf 'import Lean\ntheorem syntheticKnownTheorem : True := trivial\n'
    write_axiom_eval_block /dev/stdout noSuchTheoremSPR6
  } >"$work/unknown.lean"
  ctl_rc=0
  timeout "$watchdog" lake env lean "$work/unknown.lean" >"$work/unknown.log" 2>&1 || ctl_rc=$?
  [ "$ctl_rc" -ne 124 ] || setup_error "unknown theorem control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "unknown theorem control did not compile" "$(tail -n 20 "$work/unknown.log")"
  rec="$(one_record "$work/unknown.log" "spr6|role=axiom-audit|" "|theorem=noSuchTheoremSPR6|" "unknown theorem control")"
  assert_field_eq "$rec" status unknown
  printf 'ctl|role=axiom-control|case=unknown-theorem|rejected=1|theorem=noSuchTheoremSPR6|status=unknown|done=1\n'

  {
    printf 'import Lean\ntheorem syntheticAllowedTheorem (p : Prop) : p → p := fun h => h\n'
    write_axiom_eval_block /dev/stdout syntheticAllowedTheorem syntheticAllowedTheorem
  } >"$work/duplicate.lean"
  ctl_rc=0
  timeout "$watchdog" lake env lean "$work/duplicate.lean" >"$work/duplicate.log" 2>&1 || ctl_rc=$?
  [ "$ctl_rc" -ne 124 ] || setup_error "duplicate theorem control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "duplicate theorem control did not compile" "$(tail -n 20 "$work/duplicate.log")"
  rec="$(one_record "$work/duplicate.log" "spr6|role=axiom-audit|" "|status=duplicate|theorem=syntheticAllowedTheorem|" "duplicate theorem control")"
  assert_field_eq "$rec" status duplicate
  printf 'ctl|role=axiom-control|case=duplicate-theorem|rejected=1|theorem=syntheticAllowedTheorem|status=duplicate|done=1\n'

  if command -v omp-proof >/dev/null 2>&1; then
    mkdir -p "$work/proof-receipt" || setup_error "cannot create proof-receipt directory"
    timeout "$build_watchdog" omp-proof receipt LeanIn/Model/LaneHandoffSpsc.lean "$work/proof-receipt" >"$work/omp-proof.log" 2>&1 ||
      setup_error "omp-proof receipt failed" "$(tail -n 20 "$work/omp-proof.log")"
    timeout "$build_watchdog" omp-proof axioms "$work/proof-receipt" >>"$work/omp-proof.log" 2>&1 ||
      setup_error "omp-proof axioms failed" "$(tail -n 20 "$work/omp-proof.log")"
    [ -f "$work/proof-receipt/proof-receipt.json" ] ||
      setup_error "omp-proof did not produce proof-receipt.json"
    printf 'spr6|role=proof-receipt|tool=present|receipt=1|done=1\n'
  else
    printf 'spr6|role=proof-receipt|tool=absent|limit=omp-proof-unavailable|done=1\n'
  fi

  printf 'spr6|role=summary|build=ok|sourceForbiddenTokens=0|theorems=%s|allowed=propext,Classical.choice,Quot.sound|sorryAx=absent|negativeControls=6|affirmativeControls=3|done=1\n' \
    "${#spr6_theorems[@]}"
}

case "$scenario" in
SPR1) run_spr1 ;;
SPR2) run_spr2 ;;
SPR3) run_spr3 ;;
SPR4) run_spr4 ;;
SPR5) run_spr5 ;;
SPR6) run_spr6 ;;
esac

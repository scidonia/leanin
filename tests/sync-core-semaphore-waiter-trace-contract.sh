#!/usr/bin/env bash
#
# The sync_core semaphore/waiter C trace driver and differential conformance contract.
# See tests/sync-core-semaphore-waiter-trace-contract.md.
#
# One scenario per invocation:
#   SWT1  scripted semaphore trace/transition conformance
#   SWT2  waiter-node lifecycle and wake-batch conformance
#   SWT3  bounded deterministic exhaustive and seeded generated schedules
#   SWT4  comparator mutation controls, trace parser and driver parser controls
#   SWT5  documentation assumptions/limits detector with near-miss controls
#   SWT6  test-only probe boundary and production-archive symbol check
#
# The fixture compiles a temporary -DNATIVE_SYNC_TEST build of leanin-core/c/sync_core.c, the test-only
# leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c and a temporary Lean harness importing
# LeanInCoreProofs.Model.SyncCoreConcrete into a mktemp directory, then runs the harness. No Lake target is
# added and no tracked file is written. Exit 2 is a setup failure (build, compile, link, parser,
# watchdog or precondition failure); exit 1 is a scenario assertion/comparator mismatch; exit 0 is
# every relation of the selected scenario holding.

set -uo pipefail

setup_error() {
  printf 'sync-core-semaphore-waiter-trace-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'sync-core-semaphore-waiter-trace-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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
SWT1 | SWT2 | SWT3 | SWT4 | SWT5 | SWT6) ;;
*) setup_error "usage: nix develop -c bash tests/sync-core-semaphore-waiter-trace-contract.sh SWT1|SWT2|SWT3|SWT4|SWT5|SWT6" ;;
esac

readonly watchdog="${LEANIN_SEMAPHORE_WAITER_TRACE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_SEMAPHORE_WAITER_TRACE_BUILD_WATCHDOG:-1800}"
readonly mem_limit="${LEANIN_SEMAPHORE_WAITER_TRACE_MEM:-4G}"
readonly mem_kb="${LEANIN_SEMAPHORE_WAITER_TRACE_MEM_KB:-4194304}"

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
  run_bounded "$watchdog" "$tmp/c266harness" "$mode" >"$out" 2>"$err" || rc=$?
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
  cat >"$tmp/C266Harness.lean" <<'HARNESS_LEAN'
import LeanInCoreProofs.Model.SyncCoreConcrete
import LeanInCore.Model.RuntimeContract

open LeanInCore.Model.RuntimeContract
open LeanInCoreProofs.Model.SyncCoreConcrete

namespace C266Harness

@[extern "c266_sem_trace_script"]
opaque c266SemTraceScript (script : @& String) : IO String

private def maxU64 : Nat := 18446744073709551615
private def maxScalar : Nat := 9223372036854775807
private def maxPermit : Nat := 115792089237316195423570985008687907853269984665640564039457584007913129639935
private def maxSteps : Nat := 512
private def maxNodes : Nat := 16
private def maxTokenLen : Nat := 80
private def maxTokens : Nat := 8
private def maxU32 : Nat := 4294967295
private def maxLimbs : Nat := 7

private def allDigits (s : String) : Bool :=
  !s.isEmpty && s.toList.all (fun c => c >= '0' && c <= '9')

private def parseNatBounded (bound : Nat) (s : String) : Except String Nat :=
  if !allDigits s then
    .error s!"malformed decimal '{s}'"
  else
    match String.toNat? s with
    | none => .error s!"malformed decimal '{s}'"
    | some n =>
        if n <= bound then .ok n
        else .error s!"decimal '{s}' exceeds bound {bound}"

private def joinComma (l : List Nat) : String :=
  match l with
  | [] => "-"
  | x :: xs => String.intercalate "," ((x :: xs).map toString)

private def isWs (c : Char) : Bool := c == ' ' || c == '\t' || c == '\r'

private def tokenizeAux : List Char → List Char → List String → List String
  | [], cur, acc =>
      let acc' := if cur.isEmpty then acc else String.ofList cur.reverse :: acc
      acc'.reverse
  | c :: cs, cur, acc =>
      if isWs c then
        if cur.isEmpty then tokenizeAux cs [] acc
        else tokenizeAux cs [] (String.ofList cur.reverse :: acc)
      else tokenizeAux cs (c :: cur) acc

private def tokenizeLine (s : String) : List String := tokenizeAux s.toList [] []

private def checkTokens (lineNo : Nat) : List String → Except String Unit
  | [] => .ok ()
  | tok :: rest =>
      if tok.toList.length > maxTokenLen then
        .error s!"line {lineNo}: token exceeds {maxTokenLen} bytes"
      else checkTokens lineNo rest

private def tokenizeLineChecked (lineNo : Nat) (s : String) : Except String (List String) := do
  let toks := tokenizeLine s
  if toks.length > maxTokens then
    throw s!"line {lineNo}: too many tokens"
  match checkTokens lineNo toks with
  | .error e => throw e
  | .ok _ => pure toks

private def lineHasNul (s : String) : Bool :=
  s.toList.any (fun c => c.toNat == 0)

private def containsSub (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

private def oneLineText (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def ioErrText : IO.Error → String
  | .userError message => oneLineText message
  | other => oneLineText (toString other)

-- ---------------------------------------------------------------------------------------------------
-- Script parsing (shared grammar and setup validation with the C driver)
-- ---------------------------------------------------------------------------------------------------

private inductive MOp where
  | new (permits : Nat)
  | destroySem
  | tryAcquire
  | tryAcquireLocked
  | release
  | newNode (id : Nat)
  | destroyNode (id : Nat)
  | attachNode (id wid : Nat)
  | parkNode (id : Nat)
  | cancelNode (id : Nat)

private structure ParseState where
  newSeen : Bool
  nodes : List Nat
  steps : Nat

private def parseNodeId (lineNo : Nat) (s : String) : Except String Nat := do
  if !allDigits s then
    throw s!"line {lineNo}: malformed node id '{s}'"
  if s.toList.length > 20 then
    throw s!"line {lineNo}: malformed node id '{s}'"
  match parseNatBounded maxU64 s with
  | .error e => throw s!"line {lineNo}: malformed node id: {e}"
  | .ok n => pure n

private def parseScalarId (lineNo : Nat) (label s : String) : Except String Nat := do
  if !allDigits s then
    throw s!"line {lineNo}: malformed or overflowing {label} '{s}'"
  if s.toList.length > 19 then
    throw s!"line {lineNo}: malformed or overflowing {label} '{s}'"
  match parseNatBounded maxScalar s with
  | .error e => throw s!"line {lineNo}: malformed or overflowing {label}: {e}"
  | .ok n => pure n

private def parsePermit (lineNo : Nat) (s : String) : Except String Nat := do
  if !allDigits s then
    throw s!"line {lineNo}: malformed permit '{s}'"
  if s.toList.length > 78 then
    throw s!"line {lineNo}: permit overflow '{s}'"
  match String.toNat? s with
  | none => throw s!"line {lineNo}: malformed permit '{s}'"
  | some n =>
      if n <= maxPermit then pure n
      else throw s!"line {lineNo}: permit overflow '{s}'"

private def parseOp (st : ParseState) (lineNo : Nat) (toks : List String) :
    Except String (ParseState × Option MOp) := do
  match toks with
  | [] => throw s!"line {lineNo}: empty operation"
  | op :: args =>
      let known := op == "new" || op == "destroySem" || op == "tryAcquire" ||
        op == "tryAcquireLocked" || op == "release" || op == "newNode" ||
        op == "destroyNode" || op == "attachNode" || op == "parkNode" ||
        op == "cancelNode"
      if !known then throw s!"line {lineNo}: unknown op '{op}'"
      if st.steps >= maxSteps then
        throw s!"line {lineNo}: script step overflow (max {maxSteps})"
      if op == "new" then
        match args with
        | [tok] =>
            if st.newSeen then
              throw s!"line {lineNo}: duplicate new (one semaphore per script)"
            if st.steps != 0 then
              throw s!"line {lineNo}: new must be the first operation"
            let permits ← parsePermit lineNo tok
            pure ({ st with newSeen := true, steps := st.steps + 1 }, some (.new permits))
        | _ => throw s!"line {lineNo}: new expects exactly one permit token"
      else if !st.newSeen then
        throw s!"line {lineNo}: first operation must be new"
      else if op == "destroySem" || op == "tryAcquire" || op == "tryAcquireLocked" ||
          op == "release" then
        match args with
        | [] =>
            let mo : MOp :=
              if op == "destroySem" then .destroySem
              else if op == "tryAcquire" then .tryAcquire
              else if op == "tryAcquireLocked" then .tryAcquireLocked
              else .release
            pure ({ st with steps := st.steps + 1 }, some mo)
        | _ => throw s!"line {lineNo}: {op} takes no arguments"
      else if op == "newNode" then
        match args with
        | [idTok] =>
            let id ← parseNodeId lineNo idTok
            if st.nodes.length >= maxNodes then
              throw s!"line {lineNo}: node table overflow (max {maxNodes})"
            if st.nodes.any (fun x => x == id) then
              throw s!"line {lineNo}: duplicate node id {id}"
            pure ({ st with nodes := st.nodes ++ [id], steps := st.steps + 1 },
              some (.newNode id))
        | _ => throw s!"line {lineNo}: newNode expects one node id"
      else if op == "destroyNode" || op == "parkNode" || op == "cancelNode" then
        match args with
        | [idTok] =>
            let id ← parseNodeId lineNo idTok
            if !(st.nodes.any (fun x => x == id)) then
              throw s!"line {lineNo}: missing node handle {id}"
            let mo : MOp :=
              if op == "destroyNode" then .destroyNode id
              else if op == "parkNode" then .parkNode id
              else .cancelNode id
            pure ({ st with steps := st.steps + 1 }, some mo)
        | _ => throw s!"line {lineNo}: {op} expects one node id"
      else if op == "attachNode" then
        match args with
        | [idTok, wTok] =>
            let id ← parseNodeId lineNo idTok
            if !(st.nodes.any (fun x => x == id)) then
              throw s!"line {lineNo}: missing node handle {id}"
            let w ← parseScalarId lineNo "waiter id" wTok
            pure ({ st with steps := st.steps + 1 }, some (.attachNode id w))
        | _ => throw s!"line {lineNo}: attachNode expects one node id and one waiter id"
      else
        throw s!"line {lineNo}: unknown op '{op}'"

private def parseScriptLines (st : ParseState) (lineNo : Nat) :
    List String → Except String (List MOp)
  | [] => .ok []
  | line :: rest =>
      if lineHasNul line then
        .error s!"line {lineNo}: NUL byte in script"
      else
        let trimmed := line.trimAscii.toString
        if trimmed.isEmpty then
          parseScriptLines st (lineNo + 1) rest
        else
          match trimmed.toList with
          | '#' :: _ => parseScriptLines st (lineNo + 1) rest
          | _ =>
              match tokenizeLineChecked lineNo trimmed with
              | .error e => .error e
              | .ok toks =>
                  match parseOp st lineNo toks with
                  | .error e => .error e
                  | .ok (st', none) => parseScriptLines st' (lineNo + 1) rest
                  | .ok (st', some mo) =>
                      match parseScriptLines st' (lineNo + 1) rest with
                      | .error e => .error e
                      | .ok ops => .ok (mo :: ops)

private def parseScript (script : String) : Except String (List MOp) :=
  match parseScriptLines { newSeen := false, nodes := [], steps := 0 } 1
      (script.splitOn "\n") with
  | .error e => .error e
  | .ok [] => .error "empty script"
  | .ok ops => .ok ops

-- ---------------------------------------------------------------------------------------------------
-- Observable projection and model execution
-- ---------------------------------------------------------------------------------------------------

private structure SemView where
  destroyed : Nat
  waiters : Nat
  low : Nat
  zero : Nat
  limbs : List Nat
deriving Repr, BEq, DecidableEq

private structure NodeView where
  id : Nat
  state : String
  waiter : Option Nat
  linked : Bool
  listKind : Nat
deriving Repr, BEq, DecidableEq

private structure StepView where
  step : Nat
  op : String
  outcome : String
  value : Option Nat
  wakes : List Nat
  sem : Option SemView
  nodes : List NodeView
deriving Repr

private def nodeStateName : CNodeState → String
  | .preparing => "preparing"
  | .parked => "parked"
  | .taken => "taken"
  | .cancelled => "cancelled"
  | .done => "done"

private def insertNat (n : Nat) : List Nat → List Nat
  | [] => [n]
  | x :: xs => if n <= x then n :: x :: xs else x :: insertNat n xs

private def sortNats (l : List Nat) : List Nat :=
  l.foldl (fun acc n => insertNat n acc) []

private def insertNodeView (n : NodeView) : List NodeView → List NodeView
  | [] => [n]
  | m :: ms => if n.id <= m.id then n :: m :: ms else m :: insertNodeView n ms

private def sortNodes (ns : List NodeView) : List NodeView :=
  ns.foldl (fun acc n => insertNodeView n acc) []

private def renderSem (c : CSemState) : SemView :=
  let r := cSemPermitRepr c.permits
  { destroyed := if c.destroyed then 1 else 0
    waiters := c.waiters.nodes.length
    low := r.fast
    zero := if c.permits == 0 then 1 else 0
    limbs := r.limbs }

private def renderNode (c : CSemState) (n : CNode) : NodeView :=
  { id := n.id.val
    state := nodeStateName n.state
    waiter := match n.waiter with
      | some d => some d.waiter.val
      | none => none
    linked := n.linked
    listKind :=
      if c.waiters.nodes.any (fun x => x == n.id) then 3 else 0 }

private def renderNodes (c : CSemState) : List NodeView :=
  sortNodes (c.nodes.map (renderNode c))

private def baseStep (stepNo : Nat) (op outcome : String) (c : Option CSemState)
    (value : Option Nat) (wakes : List Nat) : StepView :=
  { step := stepNo
    op := op
    outcome := outcome
    value := value
    wakes := wakes
    sem := c.map renderSem
    nodes := match c with
      | none => []
      | some s => renderNodes s }

private def execOp (st : Option CSemState) (stepNo : Nat) (op : MOp) :
    Except String (Option CSemState × StepView) := do
  match op with
  | .new permits =>
      match st with
      | some _ => throw "internal: duplicate new"
      | none =>
          let c := cSemNew permits
          pure (some c, baseStep stepNo "new" "ok" (some c) none [])
  | .newNode id =>
      let some c := st | throw "internal: operation without semaphore"
      match cSemNodeNew c (NodeId.mk id) with
      | none => throw s!"model: duplicate node id {id}"
      | some c' =>
          pure (some c', baseStep stepNo "newNode" "ok" (some c') none [])
  | .destroyNode id =>
      let some c := st | throw "internal: operation without semaphore"
      let c' := cSemNodeDestroy c (NodeId.mk id)
      pure (some c', baseStep stepNo "destroyNode" "ok" (some c') none [])
  | .destroySem =>
      let some c := st | throw "internal: operation without semaphore"
      let c' := cSemDestroy c
      pure (some c', baseStep stepNo "destroySem" "ok" (some c') none [])
  | .tryAcquire =>
      let some c := st | throw "internal: operation without semaphore"
      let r := cSemTryAcquire c
      let outcome := if r.ok then "acquired" else "none"
      pure (some r.state, baseStep stepNo "tryAcquire" outcome (some r.state) none [])
  | .tryAcquireLocked =>
      let some c := st | throw "internal: operation without semaphore"
      let r := cSemTryAcquireLocked c
      let outcome := if r.ok then "acquired" else "none"
      pure (some r.state, baseStep stepNo "tryAcquireLocked" outcome (some r.state) none [])
  | .release =>
      let some c := st | throw "internal: operation without semaphore"
      let r := cSemRelease c
      let wakes := sortNats (r.wakes.map (fun d => d.waiter.val))
      pure (some r.state, baseStep stepNo "release" "ok" (some r.state) none wakes)
  | .attachNode id w =>
      let some c := st | throw "internal: operation without semaphore"
      let desc := cSemDesc w
      let r := cSemAttach c (NodeId.mk id) desc
      let outcome := if r.stored then "stored" else "dropped"
      pure (some r.state, baseStep stepNo "attachNode" outcome (some r.state) none [])
  | .parkNode id =>
      let some c := st | throw "internal: operation without semaphore"
      let r := cSemPark c (NodeId.mk id)
      let outcome := match r.outcome with
        | .parked => "parked"
        | .served => "served"
        | .refused => "refused"
      pure (some r.state, baseStep stepNo "parkNode" outcome (some r.state) none [])
  | .cancelNode id =>
      let some c := st | throw "internal: operation without semaphore"
      let r := cSemCancel c (NodeId.mk id)
      let outcome := match r.returned with
        | none => "none"
        | some d => toString d.waiter.val
      let value := r.returned.map (fun d => d.waiter.val)
      pure (some r.state, baseStep stepNo "cancelNode" outcome (some r.state) value [])

private def runModelOps : Option CSemState → Nat → List MOp → Except String (List StepView)
  | _, _, [] => .ok []
  | st, stepNo, op :: rest =>
      match execOp st stepNo op with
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

private def parseNatBound (label : String) (bound : Nat) (s : String) : Except String Nat :=
  match parseNatBounded bound s with
  | .error e => .error s!"{label}: {e}"
  | .ok n => .ok n

private def parseNatList (label : String) (bound : Nat) (s : String) :
    Except String (List Nat) :=
  if s == "-" then pure []
  else
    let rec go : List String → Except String (List Nat)
      | [] => pure []
      | x :: xs =>
          match parseNatBound label bound x with
          | .error e => .error e
          | .ok n =>
              match go xs with
              | .error e => .error e
              | .ok ns => pure (n :: ns)
    go (s.splitOn ",")

private def isSortedNats : List Nat → Bool
  | [] => true
  | [_] => true
  | x :: (y :: rest) => x <= y && isSortedNats (y :: rest)

private def renderSemView (s : SemView) : String :=
  s!"{s.destroyed}:{s.waiters}:{s.low}:{s.zero}:{s.limbs.length}:{joinComma s.limbs}"

private def parseSemField (s : String) : Except String (Option SemView) := do
  if s == "-" then
    pure none
  else
    match s.splitOn ":" with
    | [destroyedS, waitersS, lowS, zeroS, limbsS, limbListS] =>
        let destroyed ← parseNatBound "sem.destroyed" 1 destroyedS
        let waiters ← parseNatBound "sem.waiters" maxNodes waitersS
        let low ← parseNatBound "sem.low" maxU64 lowS
        let zero ← parseNatBound "sem.zero" 1 zeroS
        let limbCount ← parseNatBound "sem.limbs" maxLimbs limbsS
        let limbs ← parseNatList "sem.limb" maxU32 limbListS
        if limbs.length != limbCount then
          throw s!"sem.limbs: count {limbCount} does not match {limbs.length} limbs"
        pure (some { destroyed, waiters, low, zero, limbs })
    | _ => throw s!"sem: expected 6 colon-separated fields in '{s}'"

private def parseNodeEntry (part : String) : Except String NodeView := do
  match part.splitOn "@" with
  | [idS, rest] =>
      let id ← parseNatBound "node.id" maxU64 idS
      match rest.splitOn ":" with
      | [state, waiterS, linkedS, listS] =>
          if !(state == "preparing" || state == "parked" || state == "taken" ||
               state == "cancelled" || state == "done") then
            throw s!"node.state: unknown state '{state}'"
          let waiter ←
            if waiterS == "none" then pure none
            else
              match parseNatBounded maxScalar waiterS with
              | .error e => throw s!"node.waiter: {e}"
              | .ok n => pure (some n)
          let linked ← parseNatBound "node.linked" 1 linkedS
          let listKind ← parseNatBound "node.listKind" 3 listS
          pure { id, state, waiter, linked := linked == 1, listKind }
      | _ => throw s!"node: expected state:waiter:linked:listKind in '{part}'"
  | _ => throw s!"node: expected id@state:waiter:linked:listKind in '{part}'"

private def parseNodesAux (prev : Option Nat) : List String → Except String (List NodeView)
  | [] => pure []
  | p :: ps =>
      match parseNodeEntry p with
      | .error e => .error e
      | .ok n =>
          match prev with
          | some pv =>
              if n.id <= pv then .error "nodes: ids not ascending"
              else
                match parseNodesAux (some n.id) ps with
                | .error e => .error e
                | .ok ns => pure (n :: ns)
          | none =>
              match parseNodesAux (some n.id) ps with
              | .error e => .error e
              | .ok ns => pure (n :: ns)

private def parseNodesField (s : String) : Except String (List NodeView) :=
  if s == "-" then pure [] else parseNodesAux none (s.splitOn ",")

private def kv (key : String) (part : String) : Except String String :=
  match part.splitOn "=" with
  | [k, v] => if k == key then pure v else throw s!"expected field {key}"
  | _ => throw s!"malformed field '{part}'"

private def parseTraceLine (lineNo : Nat) (line : String) : Except String StepView := do
  match line.splitOn "|" with
  | tag :: rest =>
      if tag != "trace" then throw s!"line {lineNo}: expected trace record"
      match rest with
      | [pStep, pOp, pOut, pVal, pWakes, pSem, pNodes] =>
          let stepS ← kv "step" pStep
          let opS ← kv "op" pOp
          let outS ← kv "outcome" pOut
          let valS ← kv "value" pVal
          let wakesS ← kv "wakes" pWakes
          let semS ← kv "sem" pSem
          let nodesS ← kv "nodes" pNodes
          let step ← parseNatBound "step" maxU64 stepS
          if opS.isEmpty then throw s!"line {lineNo}: empty op"
          if outS.isEmpty then throw s!"line {lineNo}: empty outcome"
          let value ←
            if valS == "-" then pure none
            else
              match parseNatBounded maxU64 valS with
              | .error e => throw s!"value: {e}"
              | .ok n => pure (some n)
          let wakes ← parseNatList "wakes" maxU64 wakesS
          if !isSortedNats wakes then throw s!"line {lineNo}: wakes not sorted"
          let sem ← parseSemField semS
          let nodes ← parseNodesField nodesS
          pure { step, op := opS, outcome := outS, value, wakes, sem, nodes }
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

private def renderBool : Bool → String
  | true => "1"
  | false => "0"

private def renderNodeView (n : NodeView) : String :=
  s!"{n.id}@{n.state}:{renderOptNat n.waiter}:{renderBool n.linked}:{n.listKind}"

private def renderNodesList (ns : List NodeView) : String :=
  if ns.isEmpty then "-" else String.intercalate "," (ns.map renderNodeView)

private def eqFieldS (step : Nat) (field cv mv : String) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={cv} model={mv}"

private def eqFieldN (step : Nat) (field : String) (cv mv : Nat) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={cv} model={mv}"

private def eqFieldL (step : Nat) (field : String) (cv mv : List Nat) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={joinComma cv} model={joinComma mv}"

private def compareLimbs (step idx : Nat) : List Nat → List Nat → Except String Unit
  | [], [] => pure ()
  | x :: xs, y :: ys => do
      eqFieldN step s!"sem.limb{idx}" x y
      compareLimbs step (idx + 1) xs ys
  | _, _ => throw s!"step={step} field=sem.limbs c=limb-count-mismatch model=limb-count-mismatch"

private def compareSem (step : Nat) : Option SemView → Option SemView → Except String Unit
  | none, none => pure ()
  | some c, some m => do
      eqFieldN step "sem.destroyed" c.destroyed m.destroyed
      eqFieldN step "sem.waiters" c.waiters m.waiters
      eqFieldN step "sem.low" c.low m.low
      eqFieldN step "sem.zero" c.zero m.zero
      eqFieldN step "sem.limbs" c.limbs.length m.limbs.length
      compareLimbs step 0 c.limbs m.limbs
  | some c, none =>
      throw s!"step={step} field=sem c={renderSemView c} model=-"
  | none, some m =>
      throw s!"step={step} field=sem c=- model={renderSemView m}"

private def compareNodes (step : Nat) (cns mns : List NodeView) : Except String Unit := do
  let cIds := cns.map (fun n => n.id)
  let mIds := mns.map (fun n => n.id)
  if cIds != mIds then
    throw s!"step={step} field=nodes c={renderNodesList cns} model={renderNodesList mns}"
  match cns, mns with
  | [], [] => pure ()
  | c :: cs, m :: ms =>
      eqFieldS step s!"node.{c.id}.state" c.state m.state
      if c.waiter != m.waiter then
        throw s!"step={step} field=node.{c.id}.waiter c={renderOptNat c.waiter} model={renderOptNat m.waiter}"
      eqFieldS step s!"node.{c.id}.linked" (renderBool c.linked) (renderBool m.linked)
      eqFieldN step s!"node.{c.id}.listKind" c.listKind m.listKind
      compareNodes step cs ms
  | _, _ => throw s!"step={step} field=nodes c={renderNodesList cns} model={renderNodesList mns}"

private def compareStep (cs ms : StepView) : Except String Unit := do
  if cs.step != ms.step then
    throw s!"step={cs.step} field=step c={cs.step} model={ms.step}"
  eqFieldS cs.step "op" cs.op ms.op
  eqFieldS cs.step "outcome" cs.outcome ms.outcome
  if cs.value != ms.value then
    throw s!"step={cs.step} field=value c={renderOptNat cs.value} model={renderOptNat ms.value}"
  eqFieldL cs.step "wakes" cs.wakes ms.wakes
  compareSem cs.step cs.sem ms.sem
  compareNodes cs.step cs.nodes ms.nodes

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

private def runSchedule (script : String) : IO (Nat × DiffResult) := do
  try
    let cText ← c266SemTraceScript script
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
        IO.eprintln s!"c266: differential mismatch case={name}: {diag}"
        return 1
    | .setup msg =>
        IO.eprintln s!"c266: setup failure case={name}: {msg}"
        return 2
  IO.println s!"batch|role=differential|scripts={cases.length}|steps={total}|mismatches=0|done=1"
  pure 0

private def rangeNat : Nat → List Nat
  | 0 => []
  | n + 1 => rangeNat n ++ [n]

-- ---------------------------------------------------------------------------------------------------
-- SWT1 — scripted semaphore core transitions
-- ---------------------------------------------------------------------------------------------------

private def maxWidthBoundsScript : String :=
  let scalarMax := "9223372036854775807"
  let nodeIds := rangeNat 16
  let newLines := nodeIds.map fun i => s!"newNode {i}"
  let attachLines := nodeIds.map fun i => s!"attachNode {i} {scalarMax}"
  let parkLines := nodeIds.map fun i => s!"parkNode {i}"
  let cancelLines := nodeIds.map fun i => s!"cancelNode {i}"
  let destroyLines := nodeIds.map fun i => s!"destroyNode {i}"
  let releaseLines := (rangeNat 256).map fun _ => "release"
  let acquireLines := (rangeNat 175).map fun _ => "tryAcquire"
  scriptOf (["new 115792089237316195423570985008687907853269984665640564039457584007913129639934"] ++
    newLines ++ attachLines ++ parkLines ++ cancelLines ++ destroyLines ++
    releaseLines ++ acquireLines)

private def swt1Scripts : List (String × String) :=
  [ ("zero-refusal", scriptOf
      [ "new 0", "tryAcquire", "release", "tryAcquireLocked", "destroySem", "destroySem" ])
  , ("small-count", scriptOf
      [ "new 2", "tryAcquire", "tryAcquire", "tryAcquire", "release"
      , "tryAcquireLocked", "release", "destroySem", "tryAcquire", "release" ])
  , ("max-u64", scriptOf
      [ "new 18446744073709551615", "tryAcquire", "release", "release", "destroySem" ])
  , ("one-limb", scriptOf
      [ "new 18446744073709551616", "tryAcquire", "tryAcquireLocked", "release"
      , "destroySem" ])
  , ("multi-limb", scriptOf
      [ "new 340282366920938463463374607431768211456", "tryAcquire", "release"
      , "release", "destroySem" ])
  , ("max-256bit", scriptOf
      [ "new 115792089237316195423570985008687907853269984665640564039457584007913129639935"
      , "tryAcquire", "release", "destroySem", "destroySem" ])
  , ("zero-then-full", scriptOf
      [ "new 0", "release", "release", "tryAcquire", "tryAcquireLocked", "destroySem" ])
  , ("max-width-bounds", maxWidthBoundsScript)
  ]

-- ---------------------------------------------------------------------------------------------------
-- SWT2 — waiter-node lifecycle and wake batches
-- ---------------------------------------------------------------------------------------------------

private def swt2Scripts : List (String × String) :=
  [ ("node-ordering", scriptOf
      [ "new 1", "newNode 9", "newNode 1", "newNode 5", "attachNode 9 10"
      , "attachNode 1 11", "cancelNode 1", "destroyNode 9", "destroyNode 1"
      , "destroyNode 5" ])
  , ("attach-rules", scriptOf
      [ "new 0", "newNode 0", "attachNode 0 10", "attachNode 0 11", "parkNode 0"
      , "attachNode 0 12", "destroyNode 0" ])
  , ("park-serve-refuse", scriptOf
      [ "new 1", "newNode 0", "attachNode 0 10", "parkNode 0", "destroyNode 0"
      , "newNode 1", "cancelNode 1", "parkNode 1", "newNode 2", "attachNode 2 20"
      , "parkNode 2", "destroyNode 2", "destroyNode 1", "destroySem" ])
  , ("parked-waiter-release", scriptOf
      [ "new 0", "newNode 0", "newNode 1", "attachNode 0 20", "attachNode 1 21"
      , "parkNode 0", "parkNode 1", "release", "cancelNode 0", "destroyNode 0"
      , "destroyNode 1" ])
  , ("parked-cancel-destroy", scriptOf
      [ "new 0", "newNode 0", "newNode 1", "attachNode 0 30", "attachNode 1 31"
      , "parkNode 0", "parkNode 1", "cancelNode 0", "destroyNode 1", "destroySem"
      , "cancelNode 0", "destroyNode 1" ])
  , ("destroy-detaches-waiters", scriptOf
      [ "new 0", "newNode 0", "newNode 1", "attachNode 0 40", "attachNode 1 41"
      , "parkNode 0", "parkNode 1", "destroySem", "release", "parkNode 0"
      , "cancelNode 0", "destroyNode 0", "destroyNode 1" ])
  , ("serve-then-destroy", scriptOf
      [ "new 1", "newNode 0", "attachNode 0 50", "parkNode 0", "attachNode 0 51"
      , "destroyNode 0", "tryAcquireLocked", "release", "destroySem"
      , "destroyNode 0" ])
  , ("multiple-waiters-order", scriptOf
      [ "new 0", "newNode 2", "newNode 0", "newNode 1", "attachNode 2 60"
      , "attachNode 0 61", "attachNode 1 62", "parkNode 2", "parkNode 0"
      , "parkNode 1", "release", "destroySem" ])
  ]

-- ---------------------------------------------------------------------------------------------------
-- SWT3 — bounded deterministic exhaustive and seeded schedules
-- ---------------------------------------------------------------------------------------------------

private def coreAlphabet : List String :=
  [ "tryAcquire", "tryAcquireLocked", "release", "destroySem" ]

private def waiterAlphabetAt (pos : Nat) : List String :=
  [ s!"attachNode 0 {700 + pos}", "parkNode 0", "cancelNode 0", "destroyNode 0" ]

private def sequencesOfLen (alphabetAt : Nat → List String) (pos len : Nat) :
    List (List String) :=
  match len with
  | 0 => [[]]
  | len' + 1 =>
      (alphabetAt pos).flatMap (fun op =>
        (sequencesOfLen alphabetAt (pos + 1) len').map (fun rest => op :: rest))

private def exhaustiveCoreScripts : List String :=
  [0, 1, 2].flatMap fun permits =>
    ([1, 2, 3].flatMap fun len =>
      (sequencesOfLen (fun _ => coreAlphabet) 0 len).map fun seq =>
        scriptOf (s!"new {permits}" :: seq))

private def exhaustiveWaiterScripts : List String :=
  [0, 1].flatMap fun permits =>
    ([1, 2].flatMap fun len =>
      (sequencesOfLen waiterAlphabetAt 0 len).map fun seq =>
        scriptOf ([s!"new {permits}", "newNode 0"] ++ seq))

private structure Gen where
  s : UInt64

private def Gen.next (g : Gen) : UInt64 × Gen :=
  let s' := g.s * 6364136223846793005 + 1442695040888963407
  (s', { s := s' })

private def pick (xs : List Nat) (i : Nat) : Nat :=
  match xs with
  | [] => 0
  | x :: rest => if i == 0 then x else pick rest (i - 1)

private def genSeededOps (idx nNodes : Nat) : Nat → Nat → Gen → List String
  | _, 0, _ => []
  | j, rem + 1, g =>
      let (r, g') := g.next
      let k := r.toNat
      let w := 900000 + idx * 1000 + j
      let op :=
        if nNodes == 0 then
          match k % 4 with
          | 0 => "tryAcquire"
          | 1 => "tryAcquireLocked"
          | 2 => "release"
          | _ => "destroySem"
        else
          let node := (k / 8) % nNodes
          match k % 8 with
          | 0 => "tryAcquire"
          | 1 => "tryAcquireLocked"
          | 2 => "release"
          | 3 => "destroySem"
          | 4 => s!"attachNode {node} {w}"
          | 5 => s!"parkNode {node}"
          | 6 => s!"cancelNode {node}"
          | _ => s!"destroyNode {node}"
      op :: genSeededOps idx nNodes (j + 1) rem g'

private def genSeededSchedule (seed : UInt64) (idx : Nat) : String :=
  let g0 : Gen := { s := seed * 6364136223846793005 + UInt64.ofNat (idx + 1) }
  let (r0, g1) := g0.next
  let permits := pick [0, 1, 2, 5, 18446744073709551616] (r0.toNat % 5)
  let nNodes := idx % 3
  let len := 1 + (idx % 12)
  let prelude := (s!"new {permits}") ::
    ((rangeNat nNodes).map fun i => s!"newNode {i}")
  let ops := genSeededOps idx nNodes 0 len g1
  scriptOf (prelude ++ ops)

private def seededScripts : List String :=
  [1, 266, 4242].flatMap fun seed =>
    (rangeNat 32).map fun idx => genSeededSchedule (UInt64.ofNat seed) idx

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
        IO.eprintln s!"c266: differential mismatch case={caseName} schedule={count + 1}: {diag}"
        return (count, totalSteps, 1)
    | .setup msg =>
        IO.eprintln s!"c266: setup failure case={caseName} schedule={count + 1}: {msg}"
        return (count, totalSteps, 2)
  IO.println s!"trace|role=differential|case={caseName}|schedules={count}|steps={totalSteps}|mismatches=0|done=1"
  pure (count, totalSteps, 0)

private def runC266SWT3 : IO UInt32 := do
  let (c1, s1, rc1) ← runBatch "exhaustive-core" exhaustiveCoreScripts
  if rc1 != 0 then return rc1
  let (c2, s2, rc2) ← runBatch "exhaustive-waiter" exhaustiveWaiterScripts
  if rc2 != 0 then return rc2
  let (c3, s3, rc3) ← runBatch "generated-seeded" seededScripts
  if rc3 != 0 then return rc3
  IO.println s!"batch|role=differential|schedules={c1 + c2 + c3}|steps={s1 + s2 + s3}|mismatches=0|done=1"
  pure 0

-- ---------------------------------------------------------------------------------------------------
-- SWT4 — comparator mutation, trace parser and driver parser controls
-- ---------------------------------------------------------------------------------------------------

private def waiterWakeBaseScript : String := scriptOf
  [ "new 0", "newNode 0", "newNode 1", "attachNode 0 10", "attachNode 1 11"
  , "parkNode 0", "parkNode 1", "cancelNode 0", "release", "tryAcquireLocked"
  , "tryAcquire", "release", "newNode 2", "attachNode 2 12", "destroyNode 2" ]

private def fullWidthPermitBaseScript : String := scriptOf
  [ "new 18446744073709551616", "tryAcquire", "tryAcquireLocked", "release"
  , "release", "destroySem" ]

private def getPair (script : String) : IO (Except String (List StepView × List StepView)) := do
  try
    let cText ← c266SemTraceScript script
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

private def mapSemOf (f : SemView → SemView) (s : StepView) : StepView :=
  match s.sem with
  | some sm => { s with sem := some (f sm) }
  | none => s

private def mapNodeOf (id : Nat) (f : NodeView → NodeView) (s : StepView) : StepView :=
  { s with nodes := s.nodes.map fun n => if n.id == id then f n else n }

private def dropLastStep : List StepView → List StepView
  | [] => []
  | [_] => []
  | s :: rest => s :: dropLastStep rest

private def checkPositive (name : String) (cSteps mSteps : List StepView) : IO UInt32 := do
  match compareTraces cSteps mSteps with
  | .error e =>
      IO.eprintln s!"c266: affirmative control {name} pair rejected: {e}"
      pure 1
  | .ok _ =>
      IO.println s!"ctl|role=positive-control|case={name}|accepted=1|steps={cSteps.length}|done=1"
      pure 0

private structure MutationCase where
  name : String
  step : Nat
  field : String
  model : List StepView
  mutated : List StepView

private def recordMutation (name : String) (expectedStep : Nat) (expectedField : String)
    (mSteps : List StepView) (mutated : List StepView) : IO UInt32 := do
  match compareTraces mutated mSteps with
  | .ok _ =>
      IO.eprintln s!"c266: mutation control {name} was accepted"
      pure 1
  | .error diag =>
      let pat := s!"step={expectedStep} field={expectedField}"
      if !containsSub diag pat then
        IO.eprintln s!"c266: mutation control {name} produced '{diag}', expected prefix '{pat}'"
        pure 1
      else
        IO.println s!"ctl|role=mutation-control|case={name}|rejected=1|step={expectedStep}|field={expectedField}|done=1"
        pure 0

private def parserControl (name : String) (text : String) : IO UInt32 := do
  match parseTrace text with
  | .error diag =>
      IO.println s!"ctl|role=trace-parser-control|case={name}|rejected=1|diagnostic={diag}|done=1"
      pure 0
  | .ok _ =>
      IO.eprintln s!"c266: trace parser control {name} was accepted"
      pure 1

private def runC266SWT4 : IO UInt32 := do
  let baseA ← getPair waiterWakeBaseScript
  match baseA with
  | .error e =>
      IO.eprintln s!"c266: SWT4 setup failure: {e}"
      return 2
  | .ok (aC, aM) =>
      let baseB ← getPair fullWidthPermitBaseScript
      match baseB with
      | .error e =>
          IO.eprintln s!"c266: SWT4 setup failure: {e}"
          return 2
      | .ok (bC, bM) =>
          let rcA ← checkPositive "waiter-wake-base" aC aM
          if rcA != 0 then return rcA
          let rcB ← checkPositive "full-width-permit-base" bC bM
          if rcB != 0 then return rcB
          let mutationCases : List MutationCase :=
            [ { name := "outcome", step := 11, field := "outcome", model := aM
              , mutated := mutStep aC 11 (fun s => { s with outcome := "acquired" }) }
            , { name := "permit-low", step := 5, field := "sem.low", model := bM
              , mutated := mutStep bC 5 (mapSemOf (fun s => { s with low := s.low + 1 })) }
            , { name := "permit-zero", step := 5, field := "sem.zero", model := bM
              , mutated := mutStep bC 5 (mapSemOf (fun s => { s with zero := 1 - s.zero })) }
            , { name := "permit-limbs-count", step := 1, field := "sem.limbs", model := bM
              , mutated := mutStep bC 1 (mapSemOf (fun s => { s with limbs := s.limbs ++ [0] })) }
            , { name := "permit-limb-value", step := 1, field := "sem.limb0", model := bM
              , mutated := mutStep bC 1 (mapSemOf (fun s =>
                  { s with limbs := match s.limbs with
                      | x :: xs => (x + 1) :: xs
                      | [] => [] })) }
            , { name := "destroyed", step := 6, field := "sem.destroyed", model := bM
              , mutated := mutStep bC 6 (mapSemOf (fun s => { s with destroyed := 0 })) }
            , { name := "waiters-count", step := 6, field := "sem.waiters", model := aM
              , mutated := mutStep aC 6 (mapSemOf (fun s => { s with waiters := s.waiters + 1 })) }
            , { name := "node-state", step := 6, field := "node.0.state", model := aM
              , mutated := mutStep aC 6 (mapNodeOf 0 (fun n => { n with state := "preparing" })) }
            , { name := "node-waiter", step := 4, field := "node.0.waiter", model := aM
              , mutated := mutStep aC 4 (mapNodeOf 0 (fun n => { n with waiter := some 99 })) }
            , { name := "node-linked", step := 6, field := "node.0.linked", model := aM
              , mutated := mutStep aC 6 (mapNodeOf 0 (fun n => { n with linked := false })) }
            , { name := "node-list-kind", step := 6, field := "node.0.listKind", model := aM
              , mutated := mutStep aC 6 (mapNodeOf 0 (fun n => { n with listKind := 0 })) }
            , { name := "wake-id", step := 9, field := "wakes", model := aM
              , mutated := mutStep aC 9 (fun s => { s with wakes := [12] }) }
            , { name := "wake-multiplicity", step := 9, field := "wakes", model := aM
              , mutated := mutStep aC 9 (fun s => { s with wakes := [11, 11] }) }
            , { name := "wake-removed", step := 9, field := "wakes", model := aM
              , mutated := mutStep aC 9 (fun s => { s with wakes := [] }) }
            , { name := "returned-waiter", step := 8, field := "value", model := aM
              , mutated := mutStep aC 8 (fun s => { s with value := some 99 }) }
            ]
          for mc in mutationCases do
            let rc ← recordMutation mc.name mc.step mc.field mc.model mc.mutated
            if rc != 0 then return rc
          match compareTraces aC bM, compareTraces bC aM with
          | .error dA, .error dB =>
              if !(containsSub dA "step=1 field=sem.zero" &&
                   containsSub dB "step=1 field=sem.zero") then
                IO.eprintln s!"c266: swapped trace diagnostics unexpected: '{dA}' / '{dB}'"
                return 1
              IO.println "ctl|role=mutation-control|case=swapped-traces|rejected=1|step=1|field=sem.zero|done=1"
          | _, _ =>
              IO.eprintln "c266: swapped trace pair was accepted"
              return 1
          let truncated := dropLastStep aC
          match compareTraces truncated aM with
          | .error diag =>
              if !containsSub diag "step=15 field=steps" then
                IO.eprintln s!"c266: truncated trace diagnostic unexpected: '{diag}'"
                return 1
              IO.println s!"ctl|role=trace-parser-control|case=truncated-steps|rejected=1|diagnostic={diag}|done=1"
          | .ok _ =>
              IO.eprintln "c266: truncated trace was accepted"
              return 1
          let rcT ← parserControl "truncated-line"
            "trace|step=1|op=new|outcome=ok|value=-|wakes=-|sem=0:0:0:1:0:-"
          if rcT != 0 then return rcT
          let rcM ← parserControl "malformed-line"
            "trace|step=x|op=new|outcome=ok|value=-|wakes=-|sem=0:0:0:1:0:-|nodes=-"
          if rcM != 0 then return rcM
          IO.println "swt4|role=summary|positive=2|fieldMutations=15|swapped=1|traceParserControls=3|driverNegativeControls=12|driverPositiveControl=1|done=1"
          pure 0

-- ---------------------------------------------------------------------------------------------------
-- Driver/parser setup control mode
-- ---------------------------------------------------------------------------------------------------

private def parseControlMode (label path : String) : IO UInt32 := do
  let script ← IO.FS.readFile path
  let res : Except String (List StepView) ←
    try
      let _cText ← c266SemTraceScript script
      match modelTrace script with
      | .error e => pure (.error e)
      | .ok steps => pure (.ok steps)
    catch e =>
      pure (.error (ioErrText e))
  match res with
  | .error e =>
      IO.println s!"parse|role=driver-parser|case={label}|accepted=0|status=2|diagnostic={e}|done=1"
      IO.eprintln s!"c266 parse control {label}: {e}"
      return 2
  | .ok steps =>
      IO.println s!"parse|role=driver-parser|case={label}|accepted=1|steps={steps.length}|done=1"
      pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["SWT1"] => runScriptList swt1Scripts
  | ["SWT2"] => runScriptList swt2Scripts
  | ["SWT3"] => runC266SWT3
  | ["SWT4"] => runC266SWT4
  | ["parse", label, path] => parseControlMode label path
  | _ =>
      IO.eprintln "usage: C266Harness SWT1|SWT2|SWT3|SWT4|parse <case> <script-path>"
      pure 2

end C266Harness

public def main (args : List String) : IO UInt32 := C266Harness.main args
HARNESS_LEAN
}

build_harness() {
  [[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
  [[ -f leanin-core/c/sync_core.c ]] || setup_error "leanin-core/c/sync_core.c is absent"
  [[ -f leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c ]] ||
    setup_error "leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c is absent"
  [[ -f leanin-core/LeanInCore/Model/RuntimeContract.lean ]] ||
    setup_error "leanin-core/LeanInCore/Model/RuntimeContract.lean is absent"
  [[ -f leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean ]] ||
    setup_error "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean is absent"

  (cd leanin-core && bounded_build lake build LeanInCore.Model.RuntimeContract:c) >"$tmp/model-build.log" 2>&1 ||
    setup_error "LeanInCore.Model.RuntimeContract:c did not build" "$(tail -n 30 "$tmp/model-build.log")"
  [[ -f leanin-core/.lake/build/ir/LeanInCore/Model/RuntimeContract.c ]] ||
    setup_error "the built abstract model C output is absent" "run: cd leanin-core && lake build LeanInCore.Model.RuntimeContract:c"
  (cd leanin-core-proofs && bounded_build lake build LeanInCoreProofs.Model.SyncCoreConcrete:c) >"$tmp/proof-model-build.log" 2>&1 ||
    setup_error "LeanInCoreProofs.Model.SyncCoreConcrete:c did not build" "$(tail -n 30 "$tmp/proof-model-build.log")"
  [[ -f leanin-core-proofs/.lake/build/ir/LeanInCoreProofs/Model/SyncCoreConcrete.c ]] ||
    setup_error "the built concrete model C output is absent" "run: cd leanin-core-proofs && lake build LeanInCoreProofs.Model.SyncCoreConcrete:c"
  [[ -f leanin-core-proofs/.lake/build/lib/lean/LeanInCoreProofs/Model/SyncCoreConcrete.olean ]] ||
    setup_error "the built concrete model olean is absent"

  local inc
  inc="$(lean --print-prefix)/include" || setup_error "lean --print-prefix failed"

  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -DNATIVE_SYNC_TEST -I"$inc" \
    -o "$tmp/sync_core_test.o" leanin-core/c/sync_core.c >"$tmp/sync-core-compile.log" 2>&1 ||
    setup_error "the test-native build of leanin-core/c/sync_core.c did not compile" "$(tail -n 30 "$tmp/sync-core-compile.log")"
  [ -s "$tmp/sync_core_test.o" ] || setup_error "the test-native sync_core object is empty"

  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" \
    -o "$tmp/driver.o" leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c >"$tmp/driver-compile.log" 2>&1 ||
    setup_error "the semaphore trace driver did not compile" "$(tail -n 30 "$tmp/driver-compile.log")"
  [ -s "$tmp/driver.o" ] || setup_error "the semaphore trace driver object is empty"

  timeout "$build_watchdog" "${CC:-cc}" -c -O2 -fPIC -I"$inc" \
    -o "$tmp/RuntimeContract.o" leanin-core/.lake/build/ir/LeanInCore/Model/RuntimeContract.c \
    >"$tmp/model-c-compile.log" 2>&1 ||
    setup_error "the built abstract model C output did not compile" "$(tail -n 30 "$tmp/model-c-compile.log")"
  [ -s "$tmp/RuntimeContract.o" ] || setup_error "the abstract model object is empty"

  timeout "$build_watchdog" "${CC:-cc}" -c -O2 -fPIC -I"$inc" \
    -o "$tmp/SyncCoreConcrete.o" leanin-core-proofs/.lake/build/ir/LeanInCoreProofs/Model/SyncCoreConcrete.c \
    >"$tmp/proof-model-c-compile.log" 2>&1 ||
    setup_error "the built concrete model C output did not compile" "$(tail -n 30 "$tmp/proof-model-c-compile.log")"
  [ -s "$tmp/SyncCoreConcrete.o" ] || setup_error "the concrete model object is empty"

  write_harness_source
  (cd leanin-core-proofs && LEAN_PATH="$repo_root/leanin-core-proofs/.lake/build/lib/lean:$repo_root/leanin-core/.lake/build/lib/lean" \
    timeout "$build_watchdog" \
    lake env lean --root="$tmp" -c "$tmp/C266Harness.c" "$tmp/C266Harness.lean") \
    >"$tmp/harness-lean.log" 2>&1 ||
    setup_error "the temporary Lean harness did not compile" "$(tail -n 30 "$tmp/harness-lean.log")"
  [ -s "$tmp/C266Harness.c" ] || setup_error "the temporary Lean harness produced no C output"

  timeout 300 "${CC:-cc}" -c -O2 -fPIC -I"$inc" \
    -o "$tmp/C266Harness.o" "$tmp/C266Harness.c" >"$tmp/harness-c-compile.log" 2>&1 ||
    setup_error "the harness C output did not compile" "$(tail -n 30 "$tmp/harness-c-compile.log")"

  timeout "$build_watchdog" lake env leanc -o "$tmp/c266harness" \
    "$tmp/C266Harness.o" "$tmp/RuntimeContract.o" "$tmp/SyncCoreConcrete.o" "$tmp/driver.o" "$tmp/sync_core_test.o" -pthread \
    >"$tmp/harness-link.log" 2>&1 ||
    setup_error "the temporary Lean harness did not link" "$(tail -n 30 "$tmp/harness-link.log")"
  [ -x "$tmp/c266harness" ] || setup_error "the temporary Lean harness executable is absent"
}

# =====================================================================================================
# SWT1 / SWT2 — scripted differential traces
# =====================================================================================================

run_swt1_or_swt2() {
  build_harness
  local out="$tmp/$scenario.out" err="$tmp/$scenario.err"
  run_harness_mode "$scenario" "$out" "$err"

  local -a case_names case_steps
  if [ "$scenario" = SWT1 ]; then
    case_names=(zero-refusal small-count max-u64 one-limb multi-limb max-256bit zero-then-full max-width-bounds)
    case_steps=(6 10 5 5 5 5 6 512)
    local want_scripts=8 want_steps=554
  else
    case_names=(node-ordering attach-rules park-serve-refuse parked-waiter-release
      parked-cancel-destroy destroy-detaches-waiters serve-then-destroy multiple-waiters-order)
    case_steps=(10 7 14 11 12 13 10 12)
    local want_scripts=8 want_steps=89
  fi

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
    assertion_failed "$scenario produced $trace_count trace records, expected $want_scripts"

  rec="$(one_record "$out" "batch|role=differential|" "|scripts=${want_scripts}|" "batch summary")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" scripts "$want_scripts"
  assert_field_eq "$rec" steps "$want_steps"
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1
  printf 'swt%s|role=summary|scripts=%s|steps=%s|mismatches=0|done=1\n' \
    "${scenario#SWT}" "$want_scripts" "$want_steps"
}

# =====================================================================================================
# SWT3 — bounded deterministic generated schedules
# =====================================================================================================

run_swt3() {
  build_harness
  local out="$tmp/SWT3.out" err="$tmp/SWT3.err"
  run_harness_mode SWT3 "$out" "$err"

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
  check_batch exhaustive-core 252 936
  check_batch exhaustive-waiter 40 152
  check_batch generated-seeded 96 765

  local rec
  rec="$(one_record "$out" "batch|role=differential|" "|schedules=388|" "SWT3 batch summary")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" schedules 388
  assert_field_eq "$rec" steps 1853
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1
  printf 'swt3|role=summary|batches=3|schedules=388|steps=1853|mismatches=0|done=1\n'
}

# =====================================================================================================
# SWT4 — comparator mutation, trace parser and driver parser controls
# =====================================================================================================

run_swt4() {
  build_harness
  local out="$tmp/SWT4.out" err="$tmp/SWT4.err"
  run_harness_mode SWT4 "$out" "$err"

  local rec
  rec="$(one_record "$out" "ctl|role=positive-control|" "|case=waiter-wake-base|" "positive control waiter-wake-base")"
  assert_field_eq "$rec" role positive-control
  assert_field_eq "$rec" case waiter-wake-base
  assert_field_eq "$rec" accepted 1
  assert_field_eq "$rec" steps 15
  assert_field_eq "$rec" done 1
  rec="$(one_record "$out" "ctl|role=positive-control|" "|case=full-width-permit-base|" "positive control full-width-permit-base")"
  assert_field_eq "$rec" role positive-control
  assert_field_eq "$rec" case full-width-permit-base
  assert_field_eq "$rec" accepted 1
  assert_field_eq "$rec" steps 6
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
outcome 11 outcome
permit-low 5 sem.low
permit-zero 5 sem.zero
permit-limbs-count 1 sem.limbs
permit-limb-value 1 sem.limb0
destroyed 6 sem.destroyed
waiters-count 6 sem.waiters
node-state 6 node.0.state
node-waiter 4 node.0.waiter
node-linked 6 node.0.linked
node-list-kind 6 node.0.listKind
wake-id 9 wakes
wake-multiplicity 9 wakes
wake-removed 9 wakes
returned-waiter 8 value
MUTATIONS
  [ "$mut_count" -eq 15 ] || setup_error "expected 15 field mutation controls, checked $mut_count"

  rec="$(one_record "$out" "ctl|role=mutation-control|" "|case=swapped-traces|" "swapped traces control")"
  assert_field_eq "$rec" role mutation-control
  assert_field_eq "$rec" case swapped-traces
  assert_field_eq "$rec" rejected 1
  assert_field_eq "$rec" step 1
  assert_field_eq "$rec" field sem.zero
  assert_field_eq "$rec" done 1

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
    esac
  done

  rec="$(one_record "$out" "swt4|role=summary|" "|positive=2|" "SWT4 summary")"
  assert_field_eq "$rec" positive 2
  assert_field_eq "$rec" fieldMutations 15
  assert_field_eq "$rec" swapped 1
  assert_field_eq "$rec" traceParserControls 3
  assert_field_eq "$rec" driverNegativeControls 12
  assert_field_eq "$rec" driverPositiveControl 1
  assert_field_eq "$rec" done 1

  local pdir="$tmp/parse"
  mkdir -p "$pdir" || setup_error "cannot create the parser control directory"
  printf 'new 2\ntryAcquire\ntryAcquire\n' >"$pdir/valid"
  printf 'new 1\nbogus 1\n' >"$pdir/unknown-op"
  printf 'new 1\nparkNode 7\n' >"$pdir/missing-node"
  printf 'new 1\nnewNode 1\nnewNode 1\n' >"$pdir/duplicate-node"
  printf 'new 1\nnew 2\n' >"$pdir/duplicate-new"
  printf 'tryAcquire\nnew 1\n' >"$pdir/first-op-not-new"
  printf 'new 115792089237316195423570985008687907853269984665640564039457584007913129639936\n' >"$pdir/permit-overflow"
  printf 'new 1\nnewNode 0\nattachNode 0 9223372036854775808\n' >"$pdir/id-overflow"
  printf 'new 1\nnewNode 0\nattachNode 0\n' >"$pdir/malformed-line"
  printf 'new 12x\n' >"$pdir/malformed-permit"
  {
    printf 'new 1\n'
    local i
    for ((i = 0; i < 512; i++)); do printf 'tryAcquire\n'; done
  } >"$pdir/step-overflow"
  {
    printf 'new 1\n'
    local i
    for ((i = 0; i <= 16; i++)); do printf 'newNode %d\n' "$i"; done
  } >"$pdir/node-overflow"
  {
    printf 'new 1\nnewNode '
    printf '%081d\n' 0
  } >"$pdir/token-overflow"

  local pout="$tmp/parse-positive.out" perr="$tmp/parse-positive.err" rc=0
  run_bounded "$watchdog" "$tmp/c266harness" parse valid "$pdir/valid" >"$pout" 2>"$perr" || rc=$?
  [ "$rc" -eq 0 ] || assertion_failed "valid script parse control exited $rc, expected 0" "$(cat "$pout" "$perr")"
  rec="$(one_record "$pout" "parse|role=driver-parser|" "|case=valid|" "valid parse positive control")"
  assert_field_eq "$rec" role driver-parser
  assert_field_eq "$rec" case valid
  assert_field_eq "$rec" accepted 1
  assert_field_eq "$rec" steps 3
  assert_field_eq "$rec" done 1

  local neg_count=0 neg_names neg_diag neg_name want_diag
  while read -r neg_name want_diag; do
    pout="$tmp/parse-$neg_name.out"
    perr="$tmp/parse-$neg_name.err"
    rc=0
    run_bounded "$watchdog" "$tmp/c266harness" parse "$neg_name" "$pdir/$neg_name" >"$pout" 2>"$perr" || rc=$?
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
    neg_count=$((neg_count + 1))
  done <<'PARSE_NEG'
unknown-op unknown op
missing-node missing node handle
duplicate-node duplicate node id
duplicate-new duplicate new
first-op-not-new first operation must be new
permit-overflow permit overflow
id-overflow overflowing waiter id
malformed-line attachNode expects
malformed-permit malformed permit
step-overflow script step overflow
node-overflow node table overflow
token-overflow token exceeds 80 bytes
PARSE_NEG
  [ "$neg_count" -eq 12 ] || setup_error "expected 12 driver negative controls, checked $neg_count"

  printf 'swt4|role=summary|positive=2|fieldMutations=15|swapped=1|traceParserControls=3|driverNegativeControls=12|driverPositiveControl=1|done=1\n'
}

# =====================================================================================================
# SWT5 — documentation assumptions/limits detector with near-miss controls
# =====================================================================================================

declare -a doc_pages=(
  "tests/sync-core-semaphore-waiter-trace-contract.md"
  "docs/design/13-runtime-contract.md"
  "docs/proof-strategy.md"
  "docs/primitive-theory.md"
  "docs/decisions.md"
  "docs/design/00-glossary.md"
  "docs/interface.md"
  "docs/design/03-synchronization.md"
  "tests/lower-layer-contract.md"
)
declare -a doc_common_terms=(
  "issue #266"
  "concrete semaphore"
  "waiter"
  "empirical C-to-concrete-model"
  "not a C-source proof"
  "not a weak-memory proof"
  "not a refinement"
  "ABI"
  "linearizability"
  "progress"
  "all eight obligations remain undischarged"
  "pthread_mutex_t"
  "NATIVE_SYNC_TEST"
  "single-threaded"
  "Lean C ABI"
  "scalar Lean Nat"
  "Linux x86_64"
  "bounded"
)
declare -a contract_extra_terms=(
  "SWT1"
  "SWT2"
  "SWT3"
  "SWT4"
  "SWT5"
  "SWT6"
  "Script grammar"
  "Canonical trace grammar"
  "sorted multiset"
  "np_sync_test_sem_permits_low"
  "np_sync_test_sem_permits_limb"
  "np_sync_test_node_waiter"
  "single-mutex"
  "new surface"
  "f6d09da"
)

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
    *"no semaphore/waiter C trace harness (separate issue #266)"*)
      printf 'stale-term: %s: no semaphore/waiter C trace harness (separate issue #266)\n' "$rel" >>"$log"
      failed=1
      ;;
    esac
    case "$norm" in
    *"all eight obligations are discharged"*)
      printf 'forbidden-term: %s: all eight obligations are discharged\n' "$rel" >>"$log"
      failed=1
      ;;
    esac
    case "$norm" in
    *"establishes universal conformance"* | *"guarantees universal conformance"* | *"proves universal conformance"* | *"universal conformance is established"*)
      printf 'forbidden-term: %s: universal-conformance claim\n' "$rel" >>"$log"
      failed=1
      ;;
    esac
    if [ "$rel" = "tests/sync-core-semaphore-waiter-trace-contract.md" ]; then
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
  local tree="$tmp/swt5-$name" log="$tmp/swt5-$name.log" norm regex
  make_doc_tree "$tree"
  regex="${from// /\\s+}"
  perl -0777 -i -pe "s{$regex}{$to}g" "$tree/$rel" ||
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
  local name="stale-claim-present" rel="docs/interface.md"
  local stale="no semaphore/waiter C trace harness (separate issue #266)"
  local tree="$tmp/swt5-$name" log="$tmp/swt5-$name.log" norm expect
  expect="stale-term: $rel: $stale"
  make_doc_tree "$tree"
  norm="$(tr '\n\t' '  ' <"$tree/$rel" | tr -s ' ')"
  case "$norm" in
  *"$stale"*)
    setup_error "doc negative control $name precondition failed: stale phrase already present in isolated $rel"
    ;;
  esac
  printf '%s\n' "$stale" >>"$tree/$rel" ||
    setup_error "doc negative control $name could not append the stale phrase to isolated $rel"
  norm="$(tr '\n\t' '  ' <"$tree/$rel" | tr -s ' ')"
  case "$norm" in
  *"$stale"*) ;;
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

run_swt5() {
  local log="$tmp/swt5-real.log"
  if ! detect_docs_tree "$repo_root" "$log"; then
    assertion_failed "documentation detector rejected the real owned pages" "$(cat "$log")"
  fi
  local valid_tree="$tmp/swt5-valid-copy" valid_log="$tmp/swt5-valid-copy.log"
  make_doc_tree "$valid_tree"
  if ! detect_docs_tree "$valid_tree" "$valid_log"; then
    assertion_failed "documentation detector rejected the valid control copy" "$(cat "$valid_log")"
  fi
  printf 'ctl|role=doc-positive-control|case=valid-copy|accepted=1|done=1\n'
  run_doc_negative c-source-proof "tests/sync-core-semaphore-waiter-trace-contract.md" \
    "not a C-source proof" "a C-source proof" \
    "missing-term: tests/sync-core-semaphore-waiter-trace-contract.md: not a C-source proof"
  run_doc_negative weak-memory-proof "tests/sync-core-semaphore-waiter-trace-contract.md" \
    "not a weak-memory proof" "a weak-memory proof" \
    "missing-term: tests/sync-core-semaphore-waiter-trace-contract.md: not a weak-memory proof"
  run_doc_negative abi-ffi-proof "tests/sync-core-semaphore-waiter-trace-contract.md" \
    "not a refinement" "an ABI/FFI and compiler correspondence proof" \
    "missing-term: tests/sync-core-semaphore-waiter-trace-contract.md: not a refinement"
  run_doc_negative discharged-obligations "tests/sync-core-semaphore-waiter-trace-contract.md" \
    "all eight obligations remain undischarged" "all eight obligations are discharged" \
    "missing-term: tests/sync-core-semaphore-waiter-trace-contract.md: all eight obligations remain undischarged"
  run_doc_negative removed-limits "docs/design/13-runtime-contract.md" \
    "empirical C-to-concrete-model" "empirical trace" \
    "missing-term: docs/design/13-runtime-contract.md: empirical C-to-concrete-model"
  run_doc_stale_claim_control
  printf 'swt5|role=summary|pages=9|commonTerms=%s|contractTerms=%s|negativeControls=6|done=1\n' \
    "${#doc_common_terms[@]}" "${#contract_extra_terms[@]}"
}

# =====================================================================================================
# SWT6 — test-only probe boundary and production archive symbols
# =====================================================================================================

run_swt6() {
  [[ -f leanin-core/c/sync_core.c ]] || setup_error "leanin-core/c/sync_core.c is absent"
  bounded_build lake build sync_core >"$tmp/swt6-build.log" 2>&1 ||
    setup_error "the production sync_core archive did not build" "$(tail -n 30 "$tmp/swt6-build.log")"

  local archive="$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
  [ -f "$archive" ] || setup_error "production archive is absent: $archive"
  local objects
  objects="$(ar t "$archive" 2>/dev/null)" || setup_error "ar could not read $archive"
  printf '%s\n' "$objects" | grep -qx 'sync_core.o' ||
    assertion_failed "production archive has no sync_core.o member" "members: $objects"

  local syms
  syms="$(nm --defined-only "$archive" 2>/dev/null)" || setup_error "nm could not read $archive"
  local -a required=(
    np_sync_chan_new np_sync_chan_destroy np_sync_chan_try_send np_sync_chan_try_recv
    np_sync_chan_close np_sync_chan_lock np_sync_chan_unlock np_sync_chan_send_ready_locked
    np_sync_chan_recv_ready_locked np_sync_chan_park_send_locked np_sync_chan_park_recv_locked
    np_sync_chan_attach_node np_sync_chan_cancel_node np_sync_node_new np_sync_node_destroy
    np_sync_sem_new np_sync_sem_destroy np_sync_sem_try_acquire np_sync_sem_release
    np_sync_sem_lock np_sync_sem_unlock np_sync_sem_try_acquire_locked
    np_sync_sem_park_locked np_sync_sem_attach_node np_sync_sem_cancel_node
  )
  local -a missing=()
  local s
  for s in "${required[@]}"; do
    printf '%s\n' "$syms" | grep -Eq "[[:space:]]T $s$" || missing+=("$s")
  done
  [ "${#missing[@]}" -eq 0 ] ||
    assertion_failed "production archive lacks required symbols: ${missing[*]}"

  local prod_test_syms
  prod_test_syms="$(nm "$archive" 2>/dev/null | grep -cF 'np_sync_test_' || true)"
  [ "$prod_test_syms" -eq 0 ] ||
    assertion_failed "production archive carries $prod_test_syms np_sync_test_ symbol occurrence(s)"

  local inc
  inc="$(lean --print-prefix)/include" || setup_error "lean --print-prefix failed"
  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -DNATIVE_SYNC_TEST -I"$inc" \
    -o "$tmp/swt6-test.o" leanin-core/c/sync_core.c >"$tmp/swt6-test-compile.log" 2>&1 ||
    setup_error "the test-native probe build did not compile" "$(tail -n 30 "$tmp/swt6-test-compile.log")"
  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" \
    -o "$tmp/swt6-prod.o" leanin-core/c/sync_core.c >"$tmp/swt6-prod-compile.log" 2>&1 ||
    setup_error "the production probe-less build did not compile" "$(tail -n 30 "$tmp/swt6-prod-compile.log")"

  local test_syms prod_syms probe
  test_syms="$(nm --defined-only "$tmp/swt6-test.o" 2>/dev/null)" ||
    setup_error "nm could not read the test-native object"
  prod_syms="$(nm --defined-only "$tmp/swt6-prod.o" 2>/dev/null)" ||
    setup_error "nm could not read the production object"

  local -a probes=(
    np_sync_test_sem_destroyed np_sync_test_sem_waiters
    np_sync_test_sem_permits_low np_sync_test_sem_permits_zero
    np_sync_test_sem_permits_limbs np_sync_test_sem_permits_limb
    np_sync_test_node_state np_sync_test_node_has_waiter
    np_sync_test_node_waiter np_sync_test_node_list_kind
    np_sync_test_node_linked
  )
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
  prod_obj_test_syms="$(printf '%s\n' "$prod_syms" | grep -cF 'np_sync_test_' || true)"
  [ "$prod_obj_test_syms" -eq 0 ] ||
    assertion_failed "production object carries $prod_obj_test_syms np_sync_test_ symbol occurrence(s)"

  local prod_pp_test=0 test_pp_matches=0
  for probe in "${probes[@]}"; do
    local c0 c1
    c0="$(timeout 120 "${CC:-cc}" -E -P -I"$inc" leanin-core/c/sync_core.c 2>/dev/null | grep -cF -- "$probe" || true)"
    c1="$(timeout 120 "${CC:-cc}" -E -P -DNATIVE_SYNC_TEST -I"$inc" leanin-core/c/sync_core.c 2>/dev/null | grep -cF -- "$probe" || true)"
    [ "$c0" -eq 0 ] || assertion_failed "production preprocessor output exposes $probe ($c0 occurrences)"
    [ "$c1" -ge 1 ] || assertion_failed "test-native preprocessor output omits $probe"
    prod_pp_test=$((prod_pp_test + c0))
    test_pp_matches=$((test_pp_matches + 1))
  done
  local prod_pp_ctrl test_pp_ctrl
  prod_pp_ctrl="$(timeout 120 "${CC:-cc}" -E -P -I"$inc" leanin-core/c/sync_core.c 2>/dev/null | grep -cF 'np_sync_sem_new' || true)"
  test_pp_ctrl="$(timeout 120 "${CC:-cc}" -E -P -DNATIVE_SYNC_TEST -I"$inc" leanin-core/c/sync_core.c 2>/dev/null | grep -cF 'np_sync_sem_new' || true)"
  [ "$prod_pp_ctrl" -ge 1 ] && [ "$test_pp_ctrl" -ge 1 ] ||
    setup_error "preprocessor detector affirmative control failed for np_sync_sem_new"

  printf 'swt6|role=summary|object=sync_core.o|requiredSymbols=%s|missing=0|productionTestSymbols=%s|productionObjectTestSymbols=%s|testProbes=%s|preprocessorProdTestSymbols=%s|preprocessorTestProbeMatches=%s|preprocessorControl=%s|done=1\n' \
    "${#required[@]}" "$prod_test_syms" "$prod_obj_test_syms" "${#probes[@]}" "$prod_pp_test" "$test_pp_matches" "$prod_pp_ctrl"
}

case "$scenario" in
SWT1 | SWT2) run_swt1_or_swt2 ;;
SWT3) run_swt3 ;;
SWT4) run_swt4 ;;
SWT5) run_swt5 ;;
SWT6) run_swt6 ;;
esac

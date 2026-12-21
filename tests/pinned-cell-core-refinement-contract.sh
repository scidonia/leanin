#!/usr/bin/env bash
#
# The pinned-cell concrete model trace-conformance contract. See
# tests/pinned-cell-core-refinement-contract.md.
#
# One scenario per invocation:
#   PCC1  scripted trace and transition conformance
#   PCC2  ownership and lifecycle controls
#   PCC3  bounded deterministic exhaustive and seeded schedules
#   PCC4  comparator mutation and parser negative controls
#   PCC5  documentation, assumptions and limits detector with near-miss controls
#   PCC6  test-only probe, production archive and bench archive boundary
#   PCC7  source, theorem manifest and axiom audit with forbidden-axiom control
#   base  isolated pre-fix absence observation for acd8278bb0fa6feb75c67b05bafbaba4362fdcbc
#
# The fixture compiles a temporary -DPINNED_CELL_TEST build of c/pinned_cell.c, the
# test-only tests/pinned-cell-core-refinement-driver.c and a temporary Lean harness importing
# LeanIn.Model.PinnedCellCore into a mktemp directory, then runs the harness. No Lake target is
# added and no tracked file is written. Exit 2 is a setup failure (build, compile, link, parser,
# watchdog or precondition failure); exit 1 is a scenario assertion/comparator/mutation/
# documentation/axiom mismatch; exit 0 is every relation of the selected scenario holding.

set -uo pipefail

setup_error() {
  printf 'pinned-cell-core-refinement-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-cell-core-refinement-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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
PCC1 | PCC2 | PCC3 | PCC4 | PCC5 | PCC6 | PCC7 | base) ;;
*) setup_error "usage: nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC1|PCC2|PCC3|PCC4|PCC5|PCC6|PCC7|base" ;;
esac

readonly watchdog="${LEANIN_PINNED_CELL_TRACE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_CELL_TRACE_BUILD_WATCHDOG:-1800}"
readonly mem_limit="${LEANIN_PINNED_CELL_TRACE_MEM:-4G}"
readonly mem_kb="${LEANIN_PINNED_CELL_TRACE_MEM_KB:-4194304}"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

use_systemd_run=0
if command -v systemd-run >/dev/null 2>&1 &&
  systemd-run --user --scope --quiet -p MemoryMax=128M -p MemorySwapMax=0 -- true >/dev/null 2>&1; then
  use_systemd_run=1
fi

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

assert_field_eq_msg() {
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
  run_bounded "$watchdog" "$tmp/pcc_harness" "$mode" >"$out" 2>"$err" || rc=$?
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
  cat >"$tmp/PinnedCellHarness.lean" <<'HARNESS_LEAN'
import LeanIn.Model.PinnedCellCore

namespace PccHarness

open LeanIn.Model.PinnedCellCore

@[extern "pcc_trace_script"]
opaque pccTraceScript (script : @& String) : IO String

@[extern "pcc_lifecycle_case"]
opaque pccLifecycleCase (caseName : @& String) : IO String

private def maxU64 : Nat := 18446744073709551615
private def maxSteps : Nat := 256

private def allDigits (s : String) : Bool :=
  !s.isEmpty && s.toList.all (fun c => c >= '0' && c <= '9')

private def parseU64Field (s : String) : Except String Nat :=
  if s.isEmpty || !allDigits s then
    .error s!"malformed decimal '{s}'"
  else if s.length > 20 then
    .error s!"decimal '{s}' exceeds u64 bound"
  else
    match String.toNat? s with
    | none => .error s!"malformed decimal '{s}'"
    | some n =>
        if n <= maxU64 then .ok n
        else .error s!"decimal '{s}' exceeds u64 bound"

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

private inductive SOp where
  | newCell
  | pushOwner (item : Nat)
  | tryPushForeign (item : Nat)
  | pushAfterClose (item : Nat)
  | take
  | dropHeld (item : Nat)
  | closeAdmission
  | setPrefer (value : Nat)
  | destroy
  | finalize

private structure ParseState where
  newSeen : Bool
  finalized : Bool
  seen : List Nat
  steps : Nat

private def opKnown (s : String) : Bool :=
  s == "new" || s == "pushOwner" || s == "tryPushForeign" || s == "pushAfterClose" ||
    s == "take" || s == "dropHeld" || s == "closeAdmission" || s == "setPrefer" ||
    s == "destroy" || s == "finalize"

private def validateTokens (lineNo : Nat) (toks : List String) : Except String Unit :=
  if toks.length > 8 then
    .error s!"line {lineNo}: too many tokens (max 8)"
  else
    match toks.find? (fun t => t.length > 63) with
    | some _ => .error s!"line {lineNo}: token exceeds 63 bytes"
    | none => .ok ()

private def parseU64At (lineNo : Nat) (tok : String) : Except String Nat :=
  match parseU64Field tok with
  | .error e => .error s!"line {lineNo}: {e}"
  | .ok n => .ok n

private def parseOp (st : ParseState) (lineNo : Nat) (toks : List String) :
    Except String (ParseState × SOp) := do
  match toks with
  | [] => throw s!"line {lineNo}: empty operation"
  | op :: args =>
      if !opKnown op then throw s!"line {lineNo}: unknown op '{op}'"
      if st.finalized then throw s!"line {lineNo}: operation after finalize"
      if st.steps >= maxSteps then
        throw s!"line {lineNo}: script step overflow (max {maxSteps})"
      if op == "new" then
        if st.newSeen then throw s!"line {lineNo}: duplicate new (one cell per script)"
        if st.steps != 0 then throw s!"line {lineNo}: first operation must be new"
        match args with
        | [] =>
            pure ({ st with newSeen := true, steps := st.steps + 1 }, .newCell)
        | _ => throw s!"line {lineNo}: new expects no arguments"
      else
        if !st.newSeen then throw s!"line {lineNo}: first operation must be new"
        if op == "pushOwner" || op == "tryPushForeign" || op == "pushAfterClose" then
          match args with
          | [tok] =>
              let item ← parseU64At lineNo tok
              if st.seen.any (fun x => x == item) then
                throw s!"line {lineNo}: duplicate item id {item}"
              let sop : SOp :=
                if op == "pushOwner" then .pushOwner item
                else if op == "tryPushForeign" then .tryPushForeign item
                else .pushAfterClose item
              pure ({ st with seen := item :: st.seen, steps := st.steps + 1 }, sop)
          | _ => throw s!"line {lineNo}: {op} expects one item id"
        else if op == "dropHeld" then
          match args with
          | [tok] =>
              let item ← parseU64At lineNo tok
              pure ({ st with steps := st.steps + 1 }, .dropHeld item)
          | _ => throw s!"line {lineNo}: dropHeld expects one item id"
        else if op == "setPrefer" then
          match args with
          | [tok] =>
              let value ← parseU64At lineNo tok
              pure ({ st with steps := st.steps + 1 }, .setPrefer value)
          | _ => throw s!"line {lineNo}: setPrefer expects one value"
        else
          match args with
          | [] =>
              let sop : SOp :=
                if op == "take" then .take
                else if op == "closeAdmission" then .closeAdmission
                else if op == "destroy" then .destroy
                else .finalize
              let fin := op == "finalize"
              pure ({ st with steps := st.steps + 1, finalized := st.finalized || fin }, sop)
          | _ => throw s!"line {lineNo}: {op} takes no arguments"

private def parseScriptLines (st : ParseState) (lineNo : Nat) :
    List String → Except String (List SOp)
  | [] => .ok []
  | line :: rest =>
      if line.length > 256 then
        .error s!"line {lineNo}: line exceeds 256 bytes"
      else
        let trimmed := line.trimAscii.toString
        if trimmed.isEmpty then
          parseScriptLines st (lineNo + 1) rest
        else
          match trimmed.toList with
          | '#' :: _ => parseScriptLines st (lineNo + 1) rest
          | _ =>
              let toks := tokenizeLine trimmed
              match validateTokens lineNo toks with
              | .error e => .error e
              | .ok _ =>
                  match parseOp st lineNo toks with
                  | .error e => .error e
                  | .ok (st', sop) =>
                      match parseScriptLines st' (lineNo + 1) rest with
                      | .error e => .error e
                      | .ok ops => .ok (sop :: ops)

private def parseScript (script : String) : Except String (List SOp) :=
  if script.toList.any (fun c => c.toNat == 0) then
    .error "NUL byte in script"
  else
    match parseScriptLines { newSeen := false, finalized := false, seen := [], steps := 0 } 1
        (script.splitOn "\n") with
    | .error e => .error e
    | .ok [] => .error "empty script: first operation must be new"
    | .ok ops => .ok ops

-- ---------------------------------------------------------------------------------------------------
-- Observable projection and model execution
-- ---------------------------------------------------------------------------------------------------

private structure CellView where
  owner : List Nat := []
  foreign : List Nat := []
  backlog : List Nat := []
  ready : Nat := 0
  depth : Nat := 0
  taken : Nat := 0
  prefer : Nat := 0
  closed : Nat := 0
  destroyed : Nat := 0
deriving Repr, BEq, DecidableEq

private structure StepView where
  step : Nat
  op : String
  outcome : String
  value : Option Nat
  cell : Option CellView
  held : List Nat
  marked : List Nat
  finalized : Nat
deriving Repr

private def insertNat (n : Nat) : List Nat → List Nat
  | [] => [n]
  | x :: xs => if n <= x then n :: x :: xs else x :: insertNat n xs

private def sortNats (l : List Nat) : List Nat :=
  l.foldl (fun acc n => insertNat n acc) []

private def boolNat (b : Bool) : Nat := if b then 1 else 0

private def viewOf (s : State) : CellView :=
  { owner := s.owner
    foreign := s.foreign
    backlog := s.backlog
    ready := boolNat s.ready
    depth := s.depth
    taken := s.taken
    prefer := s.prefer.toNat
    closed := boolNat s.closed
    destroyed := boolNat s.destroyed }

private def liveMarked (s : State) : List Nat :=
  let live := s.owner ++ s.foreign ++ s.backlog ++ s.held
  sortNats (live.filter (fun x => s.marked.any (fun y => y == x)))

private def outcomeName (o : Outcome) : String :=
  match o with
  | Outcome.push PushOutcome.accepted => "accepted"
  | Outcome.push PushOutcome.refused => "refused"
  | Outcome.take TakeOutcome.none => "none"
  | Outcome.take (TakeOutcome.some _) => "some"
  | Outcome.unit => "unit"

private def outcomeValue (o : Outcome) : Option Nat :=
  match o with
  | Outcome.take (TakeOutcome.some x) => some x
  | _ => none

private def mkStep (stepNo : Nat) (opName : String) (out : Outcome) (s' : State)
    (cellOn : Bool) : StepView :=
  { step := stepNo
    op := opName
    outcome := outcomeName out
    value := outcomeValue out
    cell := if cellOn then some (viewOf s') else none
    held := sortNats s'.held
    marked := liveMarked s'
    finalized := s'.released.length }

private def execModelStep (s : State) (stepNo : Nat) (sop : SOp) :
    Except String (State × StepView) :=
  match sop with
  | .newCell =>
      pure (s, { step := stepNo, op := "new", outcome := "ok", value := none,
                 cell := some (viewOf s), held := sortNats s.held,
                 marked := liveMarked s, finalized := s.released.length })
  | .pushOwner item =>
      let (out, s') := apply s (Op.pushOwner item)
      pure (s', mkStep stepNo "pushOwner" out s' true)
  | .tryPushForeign item =>
      let (out, s') := apply s (Op.tryPushForeign item)
      pure (s', mkStep stepNo "tryPushForeign" out s' true)
  | .pushAfterClose item =>
      let (out, s') := apply s (Op.pushAfterClose item)
      pure (s', mkStep stepNo "pushAfterClose" out s' true)
  | .take =>
      let (out, s') := apply s Op.take
      pure (s', mkStep stepNo "take" out s' true)
  | .dropHeld item =>
      if !(s.held.any (fun x => x == item)) then
        .error s!"dropHeld item {item} is not held"
      else
        let (out, s') := apply s (Op.dropHeld item)
        pure (s', mkStep stepNo "dropHeld" out s' true)
  | .closeAdmission =>
      let (out, s') := apply s Op.closeAdmission
      pure (s', mkStep stepNo "closeAdmission" out s' true)
  | .setPrefer value =>
      let (out, s') := apply s (Op.setPrefer (UInt64.ofNat value))
      pure (s', mkStep stepNo "setPrefer" out s' true)
  | .destroy =>
      let (out, s') := apply s Op.destroy
      pure (s', mkStep stepNo "destroy" out s' true)
  | .finalize =>
      let (out, s') := apply s Op.finalize
      pure (s', mkStep stepNo "finalize" out s' false)

private def runModelOps : State → Nat → List SOp → Except String (List StepView)
  | _, _, [] => .ok []
  | s, stepNo, sop :: rest =>
      match execModelStep s stepNo sop with
      | .error e => .error e
      | .ok (s', view) =>
          match runModelOps s' (stepNo + 1) rest with
          | .error e => .error e
          | .ok views => .ok (view :: views)

private def modelSteps (script : String) : Except String (List StepView) :=
  match parseScript script with
  | .error e => .error e
  | .ok ops => runModelOps init 1 ops

-- ---------------------------------------------------------------------------------------------------
-- Canonical trace rendering, parsing and field-bound comparison
-- ---------------------------------------------------------------------------------------------------

private def joinComma (l : List Nat) : String :=
  match l with
  | [] => "-"
  | x :: xs => String.intercalate "," ((x :: xs).map toString)

private def renderOptNat : Option Nat → String
  | none => "-"
  | some n => toString n

private def renderCell (c : CellView) : String :=
  s!"{joinComma c.owner}:{joinComma c.foreign}:{joinComma c.backlog}:{c.ready}:{c.depth}:{c.taken}:{c.prefer}:{c.closed}:{c.destroyed}"

private def renderCellOpt : Option CellView → String
  | none => "-"
  | some c => renderCell c

private def renderStepView (s : StepView) : String :=
  s!"trace|step={s.step}|op={s.op}|outcome={s.outcome}|value={renderOptNat s.value}|cell={renderCellOpt s.cell}|held={joinComma s.held}|marked={joinComma s.marked}|finalized={s.finalized}"

private def renderTrace (steps : List StepView) : String :=
  String.intercalate "\n" (steps.map renderStepView) ++ "\n"

private def parseNatListField (label s : String) : Except String (List Nat) :=
  if s == "-" then pure []
  else
    let rec go : List String → Except String (List Nat)
      | [] => pure []
      | x :: xs =>
          match parseU64Field x with
          | .error e => .error s!"{label}: {e}"
          | .ok n =>
              match go xs with
              | .error e => .error e
              | .ok ns => pure (n :: ns)
    go (s.splitOn ",")

private def isSortedNats : List Nat → Bool
  | [] => true
  | [_] => true
  | x :: (y :: rest) => x <= y && isSortedNats (y :: rest)

private def parseKv (key part : String) : Except String String :=
  match part.splitOn "=" with
  | [k, v] =>
      if k != key then .error s!"malformed field '{part}'"
      else if v.isEmpty then .error s!"malformed field '{part}'"
      else .ok v
  | _ => .error s!"malformed field '{part}'"

private def parseFieldNat (key part : String) : Except String Nat :=
  match part.splitOn "=" with
  | [k, v] =>
      if k != key then .error s!"malformed field '{part}'"
      else
        match parseU64Field v with
        | .error _ => .error s!"malformed field '{part}'"
        | .ok n => .ok n
  | _ => .error s!"malformed field '{part}'"

private def parseCellField (s : String) : Except String (Option CellView) := do
  if s == "-" then
    pure none
  else
    match s.splitOn ":" with
    | [a, b, c, r, d, t, p, cl, de] =>
        let owner ← parseNatListField "cell.owner" a
        let foreign ← parseNatListField "cell.foreign" b
        let backlog ← parseNatListField "cell.backlog" c
        let ready ← match parseU64Field r with | .ok n => pure n | .error _ => throw s!"cell: malformed fields in '{s}'"
        let depth ← match parseU64Field d with | .ok n => pure n | .error _ => throw s!"cell: malformed fields in '{s}'"
        let taken ← match parseU64Field t with | .ok n => pure n | .error _ => throw s!"cell: malformed fields in '{s}'"
        let prefer ← match parseU64Field p with | .ok n => pure n | .error _ => throw s!"cell: malformed fields in '{s}'"
        let closed ← match parseU64Field cl with | .ok n => pure n | .error _ => throw s!"cell: malformed fields in '{s}'"
        let destroyed ← match parseU64Field de with | .ok n => pure n | .error _ => throw s!"cell: malformed fields in '{s}'"
        pure (some { owner, foreign, backlog, ready, depth, taken, prefer, closed, destroyed })
    | _ => throw s!"cell: expected 9 colon-separated fields in '{s}'"

private def parseTraceLine (lineNo : Nat) (line : String) : Except String StepView := do
  match line.splitOn "|" with
  | tag :: rest =>
      if tag != "trace" then throw s!"line {lineNo}: expected trace record"
      match rest with
      | [pStep, pOp, pOut, pVal, pCell, pHeld, pMarked, pFin] =>
          let step ← parseFieldNat "step" pStep
          let opS ← parseKv "op" pOp
          let outS ← parseKv "outcome" pOut
          let valS ← parseKv "value" pVal
          let value ←
            if valS == "-" then pure none
            else
              match parseU64Field valS with
              | .error e => throw s!"value: {e}"
              | .ok n => pure (some n)
          let cellS ← parseKv "cell" pCell
          let cell ← parseCellField cellS
          let heldS ← parseKv "held" pHeld
          let held ← parseNatListField "held" heldS
          if !isSortedNats held then throw s!"line {lineNo}: held not sorted"
          let markedS ← parseKv "marked" pMarked
          let marked ← parseNatListField "marked" markedS
          if !isSortedNats marked then throw s!"line {lineNo}: marked not sorted"
          let finalized ← parseFieldNat "finalized" pFin
          pure { step, op := opS, outcome := outS, value, cell, held, marked, finalized }
      | _ => throw s!"line {lineNo}: expected 8 fields after trace"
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

private def eqFieldS (step : Nat) (field cv mv : String) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={cv} model={mv}"

private def eqFieldN (step : Nat) (field : String) (cv mv : Nat) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={cv} model={mv}"

private def eqFieldL (step : Nat) (field : String) (cv mv : List Nat) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={joinComma cv} model={joinComma mv}"

private def compareCell (step : Nat) : Option CellView → Option CellView → Except String Unit
  | none, none => pure ()
  | some c, some m => do
      eqFieldL step "cell.owner" c.owner m.owner
      eqFieldL step "cell.foreign" c.foreign m.foreign
      eqFieldL step "cell.backlog" c.backlog m.backlog
      eqFieldN step "cell.ready" c.ready m.ready
      eqFieldN step "cell.depth" c.depth m.depth
      eqFieldN step "cell.taken" c.taken m.taken
      eqFieldN step "cell.prefer" c.prefer m.prefer
      eqFieldN step "cell.closed" c.closed m.closed
      eqFieldN step "cell.destroyed" c.destroyed m.destroyed
  | some c, none => throw s!"step={step} field=cell.owner c={renderCell c} model=-"
  | none, some m => throw s!"step={step} field=cell.owner c=- model={renderCell m}"

private def compareStep (cs ms : StepView) : Except String Unit := do
  if cs.step != ms.step then
    throw s!"step={cs.step} field=step c={cs.step} model={ms.step}"
  eqFieldS cs.step "op" cs.op ms.op
  eqFieldS cs.step "outcome" cs.outcome ms.outcome
  if cs.value != ms.value then
    throw s!"step={cs.step} field=value c={renderOptNat cs.value} model={renderOptNat ms.value}"
  compareCell cs.step cs.cell ms.cell
  eqFieldL cs.step "held" cs.held ms.held
  eqFieldL cs.step "marked" cs.marked ms.marked
  eqFieldN cs.step "finalized" cs.finalized ms.finalized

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
-- Differential driver helpers and PCC1/PCC3 schedules
-- ---------------------------------------------------------------------------------------------------

private inductive DiffResult where
  | ok
  | mismatch (diag : String)
  | setup (msg : String)

private def runSchedule (script : String) : IO (Nat × DiffResult) := do
  try
    let cText ← pccTraceScript script
    let cSteps ←
      match parseTrace cText with
      | .ok s => pure s
      | .error e => return (0, .setup s!"C trace parse error: {e}")
    let mRaw ←
      match modelSteps script with
      | .ok s => pure s
      | .error e => return (0, .setup s!"model script error: {e}")
    let mSteps ←
      match parseTrace (renderTrace mRaw) with
      | .ok s => pure s
      | .error e => return (0, .setup s!"model trace parse error: {e}")
    match compareTraces cSteps mSteps with
    | .error e => pure (cSteps.length, .mismatch e)
    | .ok _ => pure (cSteps.length, .ok)
  catch e =>
    pure (0, .setup s!"driver setup error: {ioErrText e}")

private def scriptOf (lines : List String) : String :=
  String.intercalate "\n" lines ++ "\n"

private def rangeNat : Nat → List Nat
  | 0 => []
  | n + 1 => rangeNat n ++ [n]

private def maxWidthScript : String :=
  let pushes := (rangeNat 127).map fun i =>
    s!"pushOwner {18446744073709551615 - i}"
  let takes := (rangeNat 127).map fun _ => "take"
  scriptOf (["new"] ++ pushes ++ ["setPrefer 18446744073709551615"] ++ takes)

private def pcc1Scripts : List (String × String) :=
  [ ("owner-fifo-prefer", scriptOf
      [ "new", "pushOwner 1", "pushOwner 2", "setPrefer 7", "take"
      , "setPrefer 5", "take", "setPrefer 9", "take" ])
  , ("foreign-backlog-order", scriptOf
      [ "new", "tryPushForeign 10", "tryPushForeign 11", "tryPushForeign 12"
      , "take", "take", "take", "take" ])
  , ("owner-priority-over-backlog-and-inbound", scriptOf
      [ "new", "pushOwner 1", "tryPushForeign 20", "tryPushForeign 21", "take"
      , "pushOwner 2", "take", "tryPushForeign 22", "take", "take", "take", "take" ])
  , ("close-admission-mixed", scriptOf
      [ "new", "pushOwner 1", "tryPushForeign 2", "closeAdmission"
      , "tryPushForeign 3", "pushOwner 4", "pushAfterClose 5", "tryPushForeign 6"
      , "take", "take", "take", "take", "take" ])
  , ("take-empty-prefer-and-held-drop", scriptOf
      [ "new", "setPrefer 3", "take", "pushOwner 1", "setPrefer 4", "take"
      , "pushOwner 2", "take", "dropHeld 1", "dropHeld 2" ])
  , ("destroy-lifecycle", scriptOf
      [ "new", "pushOwner 1", "tryPushForeign 2", "setPrefer 11", "destroy"
      , "closeAdmission", "destroy", "tryPushForeign 3", "pushOwner 4"
      , "pushAfterClose 5", "setPrefer 12", "take" ])
  , ("finalize-live", scriptOf
      [ "new", "pushOwner 1", "pushOwner 2", "tryPushForeign 3", "take", "finalize" ])
  , ("max-width-bounds", maxWidthScript)
  ]

private def runPcc1 : IO UInt32 := do
  let mut total := 0
  let mut count := 0
  for (name, script) in pcc1Scripts do
    let (steps, res) ← runSchedule script
    match res with
    | .ok =>
        IO.println s!"trace|role=differential|case={name}|steps={steps}|mismatches=0|done=1"
        total := total + steps
        count := count + 1
    | .mismatch diag =>
        IO.eprintln s!"pcc: differential mismatch case={name}: {diag}"
        return 1
    | .setup msg =>
        IO.eprintln s!"pcc: setup failure case={name}: {msg}"
        return 2
  IO.println s!"batch|role=differential|scripts={count}|steps={total}|mismatches=0|done=1"
  pure 0

private def coreAlphabet (pos : Nat) : List String :=
  [ s!"pushOwner {1000 + pos}"
  , s!"tryPushForeign {1000 + pos}"
  , s!"pushAfterClose {1000 + pos}"
  , "take"
  , "closeAdmission"
  , s!"setPrefer {200 + pos}"
  , "destroy" ]

private def sequencesOfLen (alphabetAt : Nat → List String) (pos len : Nat) :
    List (List String) :=
  match len with
  | 0 => [[]]
  | len' + 1 =>
      (alphabetAt pos).flatMap (fun op =>
        (sequencesOfLen alphabetAt (pos + 1) len').map (fun rest => op :: rest))

private def exhaustiveCoreScripts : List String :=
  ([1, 2, 3].flatMap fun len =>
    (sequencesOfLen coreAlphabet 0 len).map fun seq =>
      scriptOf (["new"] ++ seq ++ ["finalize"]))

private structure Gen where
  s : UInt64

private def Gen.next (g : Gen) : UInt64 × Gen :=
  let s' := g.s * 6364136223846793005 + 1442695040888963407
  (s', { s := s' })

private def genSeededOps (seed : UInt64) (idx len : Nat) : List String :=
  let g0 : Gen := { s := seed * 6364136223846793005 + UInt64.ofNat (idx + 1) }
  let rec go (j rem : Nat) (g : Gen) : List String :=
    match rem with
    | 0 => []
    | rem' + 1 =>
        let (r1, g1) := g.next
        let (r2, g2) := g1.next
        let op :=
          match r1.toNat % 7 with
          | 0 => s!"pushOwner {100000 + idx * 1000 + j}"
          | 1 => s!"tryPushForeign {100000 + idx * 1000 + j}"
          | 2 => s!"pushAfterClose {100000 + idx * 1000 + j}"
          | 3 => "take"
          | 4 => "closeAdmission"
          | 5 => s!"setPrefer {r2.toNat}"
          | _ => "destroy"
        op :: go (j + 1) rem' g2
  go 0 len g0

private def seededScript (seed : UInt64) (idx : Nat) : String :=
  let len := 1 + (idx % 12)
  scriptOf (["new"] ++ genSeededOps seed idx len ++ ["finalize"])

private def generatedSeededScripts : List String :=
  [1, 265, 4242].flatMap fun seed =>
    (rangeNat 32).map fun idx => seededScript (UInt64.ofNat seed) idx

private def runPcc3Batch (caseName : String) (scripts : List String) :
    IO (Nat × Nat × UInt32) := do
  let mut totalSteps := 0
  let mut count := 0
  for script in scripts do
    let (steps, res) ← runSchedule script
    match res with
    | .ok =>
        totalSteps := totalSteps + steps
        count := count + 1
    | .mismatch diag =>
        IO.eprintln s!"pcc: differential mismatch case={caseName} schedule={count + 1}: {diag}"
        return (count, totalSteps, 1)
    | .setup msg =>
        IO.eprintln s!"pcc: setup failure case={caseName} schedule={count + 1}: {msg}"
        return (count, totalSteps, 2)
  IO.println s!"trace|role=differential|case={caseName}|schedules={count}|steps={totalSteps}|mismatches=0|done=1"
  pure (count, totalSteps, 0)

private def runPcc3 : IO UInt32 := do
  let (c1, s1, rc1) ← runPcc3Batch "exhaustive-core" exhaustiveCoreScripts
  if rc1 != 0 then return rc1
  let (c2, s2, rc2) ← runPcc3Batch "generated-seeded" generatedSeededScripts
  if rc2 != 0 then return rc2
  IO.println s!"batch|role=differential|schedules={c1 + c2}|steps={s1 + s2}|mismatches=0|done=1"
  pure 0

-- ---------------------------------------------------------------------------------------------------
-- PCC2 lifecycle controls
-- ---------------------------------------------------------------------------------------------------

private def lifecycleCases : List String :=
  [ "control-drop"
  , "retained-alias-refusal-unmarked"
  , "accepted-marked-destroy-once"
  , "taken-held-survives-destroy"
  , "shell-finalize-releases-queues-once"
  , "tombstone-late-push-refusals"
  ]

private def runPcc2 : IO UInt32 := do
  try
    for name in lifecycleCases do
      let line ← pccLifecycleCase name
      IO.println line
    pure 0
  catch e =>
    IO.eprintln s!"pcc2 setup failure: {ioErrText e}"
    pure 2

-- ---------------------------------------------------------------------------------------------------
-- PCC4 comparator mutation and parser negative controls
-- ---------------------------------------------------------------------------------------------------

private def getPair (script : String) :
    IO (Except String (List StepView × List StepView)) := do
  try
    let cText ← pccTraceScript script
    match parseTrace cText with
    | .error e => pure (.error s!"C trace parse error: {e}")
    | .ok cSteps =>
        match modelSteps script with
        | .error e => pure (.error s!"model script error: {e}")
        | .ok mRaw =>
            match parseTrace (renderTrace mRaw) with
            | .error e => pure (.error s!"model trace parse error: {e}")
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

private def mapCellOf (f : CellView → CellView) (s : StepView) : StepView :=
  match s.cell with
  | some c => { s with cell := some (f c) }
  | none => s

private def dropLastStep : List StepView → List StepView
  | [] => []
  | [_] => []
  | s :: rest => s :: dropLastStep rest

private def mutationBaseScript : String := scriptOf
  [ "new", "pushOwner 1", "pushOwner 2", "tryPushForeign 3", "tryPushForeign 4"
  , "take", "take", "tryPushForeign 5", "take", "take", "pushAfterClose 6"
  , "closeAdmission", "setPrefer 9", "destroy", "take" ]

private def mutationControl (name : String) (expectedStep : Nat) (expectedField : String)
    (mSteps mutated : List StepView) : Except String Unit := do
  match compareTraces mutated mSteps with
  | .ok _ => throw s!"mutation control {name} was accepted"
  | .error diag =>
      let pat := s!"step={expectedStep} field={expectedField}"
      if !containsSub diag pat then
        throw s!"mutation control {name} produced '{diag}', expected prefix '{pat}'"
      pure ()

private def recordMutation (name : String) (expectedStep : Nat) (expectedField : String)
    (mSteps mutated : List StepView) : IO UInt32 := do
  match mutationControl name expectedStep expectedField mSteps mutated with
  | .error e =>
      IO.eprintln s!"pcc: {e}"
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
      IO.eprintln s!"pcc: trace parser control {name} was accepted"
      pure 1

private def runPcc4 : IO UInt32 := do
  let basePair ← getPair mutationBaseScript
  match basePair with
  | .error e =>
      IO.eprintln s!"pcc4 setup failure: {e}"
      return 2
  | .ok (cSteps, mSteps) =>
      match compareTraces cSteps mSteps with
      | .error e =>
          IO.eprintln s!"pcc4 affirmative control pair rejected: {e}"
          return 1
      | .ok _ =>
          IO.println s!"ctl|role=positive-control|case=valid-pair|accepted=1|steps={cSteps.length}|done=1"
          let mutationCases : List (String × Nat × String × List StepView) :=
            [ ("outcome", 6, "outcome",
                mutStep cSteps 6 (fun s => { s with outcome := "none" }))
            , ("value", 9, "value",
                mutStep cSteps 9 (fun s => { s with value := some 999 }))
            , ("owner-order", 3, "cell.owner",
                mutStep cSteps 3 (mapCellOf (fun c => { c with owner := [2, 1] })))
            , ("foreign-order", 5, "cell.foreign",
                mutStep cSteps 5 (mapCellOf (fun c => { c with foreign := [4, 3] })))
            , ("backlog-count", 9, "cell.backlog",
                mutStep cSteps 9 (mapCellOf (fun c => { c with backlog := [4] })))
            , ("ready", 5, "cell.ready",
                mutStep cSteps 5 (mapCellOf (fun c => { c with ready := 0 })))
            , ("depth", 5, "cell.depth",
                mutStep cSteps 5 (mapCellOf (fun c => { c with depth := c.depth + 1 })))
            , ("taken", 6, "cell.taken",
                mutStep cSteps 6 (mapCellOf (fun c => { c with taken := c.taken + 1 })))
            , ("prefer", 13, "cell.prefer",
                mutStep cSteps 13 (mapCellOf (fun c => { c with prefer := c.prefer + 1 })))
            , ("closed", 12, "cell.closed",
                mutStep cSteps 12 (mapCellOf (fun c => { c with closed := 0 })))
            , ("destroyed", 14, "cell.destroyed",
                mutStep cSteps 14 (mapCellOf (fun c => { c with destroyed := 0 })))
            , ("held", 6, "held",
                mutStep cSteps 6 (fun s => { s with held := [1, 2] }))
            , ("marked", 4, "marked",
                mutStep cSteps 4 (fun s => { s with marked := [1, 3] }))
            , ("finalized", 14, "finalized",
                mutStep cSteps 14 (fun s => { s with finalized := 0 }))
            ]
          for (name, step, field, mutated) in mutationCases do
            let rc ← recordMutation name step field mSteps mutated
            if rc != 0 then return rc
          let otherPair ← getPair (scriptOf ["new", "pushOwner 5"])
          match otherPair with
          | .error e =>
              IO.eprintln s!"pcc4 swapped-trace schedule setup failure: {e}"
              return 2
          | .ok (otherC, otherM) =>
              let swappedA := compareTraces otherC mSteps
              let swappedB := compareTraces cSteps otherM
              match swappedA, swappedB with
              | .error diagA, .error diagB =>
                  if !(containsSub diagA "step=2 field=cell.owner" &&
                       containsSub diagB "step=2 field=cell.owner") then
                    IO.eprintln s!"pcc: swapped trace diagnostics unexpected: '{diagA}' / '{diagB}'"
                    return 1
                  IO.println "ctl|role=mutation-control|case=swapped-traces|rejected=1|step=2|field=cell.owner|done=1"
              | _, _ =>
                  IO.eprintln "pcc: swapped trace pair was accepted"
                  return 1
          let truncated := dropLastStep cSteps
          match compareTraces truncated mSteps with
          | .error diag =>
              if !containsSub diag "step=15 field=steps" then
                IO.eprintln s!"pcc: truncated trace diagnostic unexpected: '{diag}'"
                return 1
              IO.println "ctl|role=truncated-steps-control|case=truncated-steps|rejected=1|step=15|field=steps|done=1"
          | .ok _ =>
              IO.eprintln "pcc: truncated trace was accepted"
              return 1
          let rcT ← parserControl "truncated-line"
            "trace|step=1|op=new|outcome=ok|value=-|cell=-:-:-:0:0:0:0:0:0|held=-|marked=-"
          if rcT != 0 then return rcT
          let rcM ← parserControl "malformed-line"
            "trace|step=x|op=new|outcome=ok|value=-|cell=-:-:-:0:0:0:0:0:0|held=-|marked=-|finalized=0"
          if rcM != 0 then return rcM
          pure 0

private def parseControlMode (label path : String) : IO UInt32 := do
  let script ← IO.FS.readFile path
  let driverRes : Except String (List StepView) ←
    try
      let cText ← pccTraceScript script
      match parseTrace cText with
      | .error e => pure (.error e)
      | .ok cSteps => pure (.ok cSteps)
    catch e =>
      pure (.error (ioErrText e))
  let modelRes : Except String (List StepView) :=
    match modelSteps script with
    | .error e => .error e
    | .ok mRaw =>
        match parseTrace (renderTrace mRaw) with
        | .error e => .error e
        | .ok m => .ok m
  match driverRes, modelRes with
  | .error cerr, _ =>
      IO.println s!"parse|role=driver-parser|case={label}|accepted=0|status=2|diagnostic={cerr}|done=1"
      IO.eprintln s!"pcc parse control {label}: {cerr}"
      return 2
  | .ok _, .error merr =>
      IO.println s!"parse|role=driver-parser|case={label}|accepted=0|status=2|diagnostic={merr}|done=1"
      IO.eprintln s!"pcc parse control {label}: {merr}"
      return 2
  | .ok cSteps, .ok mSteps =>
      if cSteps.length != mSteps.length then
        IO.println s!"parse|role=driver-parser|case={label}|accepted=0|status=2|diagnostic=trace step count mismatch|done=1"
        return 2
      IO.println s!"parse|role=driver-parser|case={label}|accepted=1|steps={cSteps.length}|done=1"
      pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["PCC1"] => runPcc1
  | ["PCC2"] => runPcc2
  | ["PCC3"] => runPcc3
  | ["PCC4"] => runPcc4
  | ["parse", label, path] => parseControlMode label path
  | _ =>
      IO.eprintln "usage: PinnedCellHarness PCC1|PCC2|PCC3|PCC4|parse <case> <script-path>"
      pure 2

end PccHarness

public def main (args : List String) : IO UInt32 := PccHarness.main args
HARNESS_LEAN
}

build_harness() {
  [[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
  [[ -f c/pinned_cell.c ]] || setup_error "c/pinned_cell.c is absent"
  [[ -f tests/pinned-cell-core-refinement-driver.c ]] ||
    setup_error "tests/pinned-cell-core-refinement-driver.c is absent"
  [[ -f LeanIn/Model/PinnedCellCore.lean ]] ||
    setup_error "LeanIn/Model/PinnedCellCore.lean is absent"

  run_bounded "$build_watchdog" lake build LeanIn.Model.PinnedCellCore:c \
    >"$tmp/model-build.log" 2>&1 ||
    setup_error "LeanIn.Model.PinnedCellCore:c did not build" "$(tail -n 30 "$tmp/model-build.log")"
  [[ -f .lake/build/ir/LeanIn/Model/PinnedCellCore.c ]] ||
    setup_error "the built concrete model C output is absent" "run: lake build LeanIn.Model.PinnedCellCore:c"
  [[ -f .lake/build/lib/lean/LeanIn/Model/PinnedCellCore.olean ]] ||
    setup_error "the built concrete model olean is absent"

  local inc
  inc="$(run_bounded "$watchdog" lean --print-prefix)/include" || setup_error "lean --print-prefix failed"

  run_bounded "$watchdog" "${CC:-cc}" -c -O2 -fPIC -pthread -DPINNED_CELL_TEST -I"$inc" \
    -o "$tmp/pinned_cell_test.o" c/pinned_cell.c >"$tmp/pinned-cell-compile.log" 2>&1 ||
    setup_error "the test build of c/pinned_cell.c did not compile" "$(tail -n 30 "$tmp/pinned-cell-compile.log")"
  [ -s "$tmp/pinned_cell_test.o" ] || setup_error "the test pinned-cell object is empty"

  run_bounded "$watchdog" "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" \
    -o "$tmp/pinned_cell_driver.o" tests/pinned-cell-core-refinement-driver.c \
    >"$tmp/driver-compile.log" 2>&1 ||
    setup_error "the pinned-cell trace driver did not compile" "$(tail -n 30 "$tmp/driver-compile.log")"
  [ -s "$tmp/pinned_cell_driver.o" ] || setup_error "the pinned-cell trace driver object is empty"

  run_bounded "$build_watchdog" "${CC:-cc}" -c -O2 -fPIC -I"$inc" \
    -o "$tmp/PinnedCellCore.o" .lake/build/ir/LeanIn/Model/PinnedCellCore.c \
    >"$tmp/model-c-compile.log" 2>&1 ||
    setup_error "the built concrete model C output did not compile" "$(tail -n 30 "$tmp/model-c-compile.log")"
  [ -s "$tmp/PinnedCellCore.o" ] || setup_error "the concrete model object is empty"

  write_harness_source
  LEAN_PATH="$repo_root/.lake/build/lib/lean:$repo_root/leanin-core/.lake/build/lib/lean" run_bounded "$build_watchdog" \
    lake env lean --root="$tmp" -c "$tmp/PinnedCellHarness.c" "$tmp/PinnedCellHarness.lean" \
    >"$tmp/harness-lean.log" 2>&1 ||
    setup_error "the temporary Lean harness did not compile" "$(tail -n 40 "$tmp/harness-lean.log")"
  [ -s "$tmp/PinnedCellHarness.c" ] || setup_error "the temporary Lean harness produced no C output"

  run_bounded "$watchdog" "${CC:-cc}" -c -O2 -fPIC -I"$inc" \
    -o "$tmp/PinnedCellHarness.o" "$tmp/PinnedCellHarness.c" \
    >"$tmp/harness-c-compile.log" 2>&1 ||
    setup_error "the harness C output did not compile" "$(tail -n 30 "$tmp/harness-c-compile.log")"

  run_bounded "$build_watchdog" lake env leanc -o "$tmp/pcc_harness" \
    "$tmp/PinnedCellHarness.o" "$tmp/PinnedCellCore.o" "$tmp/pinned_cell_driver.o" \
    "$tmp/pinned_cell_test.o" -luv -pthread \
    >"$tmp/harness-link.log" 2>&1 ||
    setup_error "the temporary Lean harness did not link" "$(tail -n 40 "$tmp/harness-link.log")"
  [ -x "$tmp/pcc_harness" ] || setup_error "the temporary Lean harness executable is absent"
}

# =====================================================================================================
# PCC1 — scripted trace and transition conformance
# =====================================================================================================

run_pcc1() {
  build_harness
  local out="$tmp/PCC1.out" err="$tmp/PCC1.err"
  run_harness_mode PCC1 "$out" "$err"

  local -a case_names case_steps
  case_names=(owner-fifo-prefer foreign-backlog-order owner-priority-over-backlog-and-inbound
    close-admission-mixed take-empty-prefer-and-held-drop destroy-lifecycle finalize-live max-width-bounds)
  case_steps=(9 8 12 13 10 12 6 256)
  local want_scripts=8 want_steps=326 i rec total=0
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
    assertion_failed "PCC1 produced $trace_count trace records, expected $want_scripts"

  rec="$(one_record "$out" "batch|role=differential|" "|scripts=${want_scripts}|" "PCC1 batch summary")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" scripts "$want_scripts"
  assert_field_eq "$rec" steps "$want_steps"
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1
  cat "$out"
  printf 'pcc1|role=summary|scripts=%s|steps=%s|mismatches=0|done=1\n' "$want_scripts" "$want_steps"
}

# =====================================================================================================
# PCC2 — ownership and lifecycle controls
# =====================================================================================================

run_pcc2() {
  build_harness
  local out="$tmp/PCC2.out" err="$tmp/PCC2.err"
  run_harness_mode PCC2 "$out" "$err"

  local rec before after tmpv
  # 1. control-drop is the calibration control: mismatch is a setup/precondition failure.
  rec="$(one_record "$out" "lifecycle|role=ownership|" "|case=control-drop|" "control-drop")"
  assert_field_eq "$rec" role ownership
  assert_field_eq "$rec" case control-drop
  [ "$(field "$rec" controlTag)" = "900" ] || setup_error "control-drop calibration failed: controlTag != 900" "$rec"
  [ "$(field "$rec" controlMt)" = "0" ] || setup_error "control-drop calibration failed: controlMt != 0" "$rec"
  [ "$(field "$rec" controlRc)" = "1" ] || setup_error "control-drop calibration failed: controlRc != 1" "$rec"
  before="$(field "$rec" finalizedBeforeControl)"
  after="$(field "$rec" finalizedAfterControl)"
  [ "$before" = "0" ] || setup_error "control-drop calibration failed: finalizedBeforeControl=$before" "$rec"
  [ "$after" -eq $((before + 1)) ] ||
    setup_error "control-drop calibration failed: finalizedAfterControl=$after, before=$before" "$rec"
  assert_field_eq "$rec" done 1

  # 2. retained-alias refusal unmarked.
  rec="$(one_record "$out" "lifecycle|role=ownership|" "|case=retained-alias-refusal-unmarked|" "retained-alias-refusal-unmarked")"
  assert_field_eq "$rec" role ownership
  assert_field_eq "$rec" case retained-alias-refusal-unmarked
  assert_field_eq "$rec" retainedAdmitted 0
  assert_field_eq "$rec" retainedMtBefore 0
  assert_field_eq "$rec" retainedMtAfter 0
  before="$(field "$rec" retainedRcBefore)" || assertion_failed "missing retainedRcBefore" "$rec"
  after="$(field "$rec" retainedRcAfter)" || assertion_failed "missing retainedRcAfter" "$rec"
  [ "$before" = "2" ] || assertion_failed "retainedRcBefore=$before, expected 2" "$rec"
  [ "$after" -eq $((before - 1)) ] ||
    assertion_failed "retainedRcAfter=$after is not retainedRcBefore-1 ($before)" "$rec"
  assert_field_eq "$rec" retainedTag 3
  assert_field_eq "$rec" retainedReadable 1
  before="$(field "$rec" retainedFinalizedBefore)" || assertion_failed "missing retainedFinalizedBefore" "$rec"
  tmpv="$(field "$rec" retainedFinalizedAfterRefusal)" || assertion_failed "missing retainedFinalizedAfterRefusal" "$rec"
  [ "$tmpv" -eq "$before" ] ||
    assertion_failed "retainedFinalizedAfterRefusal=$tmpv, expected $before" "$rec"
  after="$(field "$rec" retainedFinalizedAfterAliasDrop)" || assertion_failed "missing retainedFinalizedAfterAliasDrop" "$rec"
  [ "$after" -eq $((tmpv + 1)) ] ||
    assertion_failed "retainedFinalizedAfterAliasDrop=$after, expected $((tmpv + 1))" "$rec"
  assert_field_eq "$rec" retainedClosedAfter 1
  assert_field_eq "$rec" retainedDestroyedAfter 0
  assert_field_eq "$rec" retainedDepthAfter 0
  assert_field_eq "$rec" retainedReadyAfter 0
  assert_field_eq "$rec" retainedOwnerAfter -
  assert_field_eq "$rec" retainedForeignAfter -
  assert_field_eq "$rec" retainedBacklogAfter -
  assert_field_eq "$rec" done 1

  # 3. accepted marked destroy once.
  rec="$(one_record "$out" "lifecycle|role=ownership|" "|case=accepted-marked-destroy-once|" "accepted-marked-destroy-once")"
  assert_field_eq "$rec" role ownership
  assert_field_eq "$rec" case accepted-marked-destroy-once
  assert_field_eq "$rec" acceptedOutcome accepted
  assert_field_eq "$rec" acceptedMt 1
  assert_field_eq "$rec" acceptedRc 1
  before="$(field "$rec" acceptedFinalizedBefore)" || assertion_failed "missing acceptedFinalizedBefore" "$rec"
  tmpv="$(field "$rec" acceptedFinalizedAfterDestroy)" || assertion_failed "missing acceptedFinalizedAfterDestroy" "$rec"
  [ "$tmpv" -eq $((before + 1)) ] ||
    assertion_failed "acceptedFinalizedAfterDestroy=$tmpv, expected $((before + 1))" "$rec"
  after="$(field "$rec" acceptedFinalizedAfterSecondDestroy)" || assertion_failed "missing acceptedFinalizedAfterSecondDestroy" "$rec"
  [ "$after" -eq "$tmpv" ] ||
    assertion_failed "acceptedFinalizedAfterSecondDestroy=$after, expected $tmpv" "$rec"
  tmpv="$(field "$rec" acceptedFinalizedAfterShellDrop)" || assertion_failed "missing acceptedFinalizedAfterShellDrop" "$rec"
  [ "$tmpv" -eq "$after" ] ||
    assertion_failed "acceptedFinalizedAfterShellDrop=$tmpv, expected $after" "$rec"
  assert_field_eq "$rec" destroyClosedAfter 1
  assert_field_eq "$rec" destroyDestroyedAfter 1
  assert_field_eq "$rec" destroyDepthAfter 0
  assert_field_eq "$rec" destroyReadyAfter 0
  assert_field_eq "$rec" destroyOwnerAfter -
  assert_field_eq "$rec" destroyForeignAfter -
  assert_field_eq "$rec" destroyBacklogAfter -
  assert_field_eq "$rec" done 1

  # 4. taken held survives destroy.
  rec="$(one_record "$out" "lifecycle|role=ownership|" "|case=taken-held-survives-destroy|" "taken-held-survives-destroy")"
  assert_field_eq "$rec" role ownership
  assert_field_eq "$rec" case taken-held-survives-destroy
  assert_field_eq "$rec" heldOutcome some
  assert_field_eq "$rec" heldValue 8
  assert_field_eq "$rec" heldMt 1
  assert_field_eq "$rec" heldRc 1
  before="$(field "$rec" heldFinalizedBeforeDestroy)" || assertion_failed "missing heldFinalizedBeforeDestroy" "$rec"
  tmpv="$(field "$rec" heldFinalizedAfterDestroy)" || assertion_failed "missing heldFinalizedAfterDestroy" "$rec"
  [ "$tmpv" -eq "$before" ] ||
    assertion_failed "heldFinalizedAfterDestroy=$tmpv, expected $before" "$rec"
  after="$(field "$rec" heldFinalizedAfterDrop)" || assertion_failed "missing heldFinalizedAfterDrop" "$rec"
  [ "$after" -eq $((tmpv + 1)) ] ||
    assertion_failed "heldFinalizedAfterDrop=$after, expected $((tmpv + 1))" "$rec"
  assert_field_eq "$rec" cellTakenAfterDestroy 1
  assert_field_eq "$rec" cellDepthAfterDestroy 0
  assert_field_eq "$rec" cellDestroyedAfterDestroy 1
  assert_field_eq "$rec" cellClosedAfterDestroy 1
  assert_field_eq "$rec" cellPreferAfterTake 0
  assert_field_eq "$rec" cellPreferAfterDestroy 0
  assert_field_eq "$rec" done 1

  # 5. shell finalize releases queues once.
  rec="$(one_record "$out" "lifecycle|role=ownership|" "|case=shell-finalize-releases-queues-once|" "shell-finalize-releases-queues-once")"
  assert_field_eq "$rec" role ownership
  assert_field_eq "$rec" case shell-finalize-releases-queues-once
  assert_field_eq "$rec" shellOwnerBefore 2
  assert_field_eq "$rec" shellForeignBefore 3
  assert_field_eq "$rec" shellBacklogBefore -
  assert_field_eq "$rec" shellReadyBefore 1
  assert_field_eq "$rec" shellDepthBefore 2
  assert_field_eq "$rec" shellTakenBefore 1
  assert_field_eq "$rec" shellPreferBefore 0
  assert_field_eq "$rec" shellClosedBefore 0
  assert_field_eq "$rec" shellDestroyedBefore 0
  assert_field_eq "$rec" shellHeldValue 1
  assert_field_eq "$rec" shellHeldMt 1
  assert_field_eq "$rec" shellHeldRc 1
  before="$(field "$rec" shellFinalizedBeforeDrop)" || assertion_failed "missing shellFinalizedBeforeDrop" "$rec"
  tmpv="$(field "$rec" shellFinalizedAfterDrop)" || assertion_failed "missing shellFinalizedAfterDrop" "$rec"
  [ "$tmpv" -eq $((before + 2)) ] ||
    assertion_failed "shellFinalizedAfterDrop=$tmpv, expected $((before + 2))" "$rec"
  after="$(field "$rec" shellFinalizedAfterHeldDrop)" || assertion_failed "missing shellFinalizedAfterHeldDrop" "$rec"
  [ "$after" -eq $((tmpv + 1)) ] ||
    assertion_failed "shellFinalizedAfterHeldDrop=$after, expected $((tmpv + 1))" "$rec"
  assert_field_eq "$rec" done 1

  # 6. tombstone late push refusals.
  rec="$(one_record "$out" "lifecycle|role=ownership|" "|case=tombstone-late-push-refusals|" "tombstone-late-push-refusals")"
  assert_field_eq "$rec" role ownership
  assert_field_eq "$rec" case tombstone-late-push-refusals
  assert_field_eq "$rec" lateDestroyedBefore 1
  assert_field_eq "$rec" lateOwnerBefore -
  assert_field_eq "$rec" lateForeignBefore -
  assert_field_eq "$rec" lateBacklogBefore -
  assert_field_eq "$rec" lateDepthBefore 0
  assert_field_eq "$rec" lateReadyBefore 0
  assert_field_eq "$rec" lateTakenBefore 0
  assert_field_eq "$rec" latePreferBefore 0
  assert_field_eq "$rec" lateClosedBefore 1
  before="$(field "$rec" lateOwnerRcBefore)" || assertion_failed "missing lateOwnerRcBefore" "$rec"
  after="$(field "$rec" lateOwnerRcAfter)" || assertion_failed "missing lateOwnerRcAfter" "$rec"
  [ "$before" = "2" ] || assertion_failed "lateOwnerRcBefore=$before, expected 2" "$rec"
  [ "$after" -eq $((before - 1)) ] ||
    assertion_failed "lateOwnerRcAfter=$after is not lateOwnerRcBefore-1 ($before)" "$rec"
  assert_field_eq "$rec" lateOwnerMtBefore 0
  assert_field_eq "$rec" lateOwnerMtAfter 0
  assert_field_eq "$rec" lateOwnerTag 9
  assert_field_eq "$rec" lateOwnerReadable 1
  before="$(field "$rec" lateOwnerFinalizedBefore)" || assertion_failed "missing lateOwnerFinalizedBefore" "$rec"
  tmpv="$(field "$rec" lateOwnerFinalizedAfterDrop)" || assertion_failed "missing lateOwnerFinalizedAfterDrop" "$rec"
  [ "$tmpv" -eq $((before + 1)) ] ||
    assertion_failed "lateOwnerFinalizedAfterDrop=$tmpv, expected $((before + 1))" "$rec"
  before="$(field "$rec" lateAfterRcBefore)" || assertion_failed "missing lateAfterRcBefore" "$rec"
  after="$(field "$rec" lateAfterRcAfter)" || assertion_failed "missing lateAfterRcAfter" "$rec"
  [ "$before" = "2" ] || assertion_failed "lateAfterRcBefore=$before, expected 2" "$rec"
  [ "$after" -eq $((before - 1)) ] ||
    assertion_failed "lateAfterRcAfter=$after is not lateAfterRcBefore-1 ($before)" "$rec"
  assert_field_eq "$rec" lateAfterMtBefore 0
  assert_field_eq "$rec" lateAfterMtAfter 0
  assert_field_eq "$rec" lateAfterTag 10
  assert_field_eq "$rec" lateAfterReadable 1
  after="$(field "$rec" lateAfterFinalizedAfterDrop)" || assertion_failed "missing lateAfterFinalizedAfterDrop" "$rec"
  [ "$after" -eq $((tmpv + 1)) ] ||
    assertion_failed "lateAfterFinalizedAfterDrop=$after, expected $((tmpv + 1))" "$rec"
  assert_field_eq "$rec" lateDepthAfter 0
  assert_field_eq "$rec" lateReadyAfter 0
  assert_field_eq "$rec" lateOwnerAfter -
  assert_field_eq "$rec" lateForeignAfter -
  assert_field_eq "$rec" lateBacklogAfter -
  assert_field_eq "$rec" done 1

  cat "$out"
  printf 'pcc2|role=summary|cases=6|controls=6|done=1\n'
}

# =====================================================================================================
# PCC3 — bounded deterministic exhaustive and seeded schedules
# =====================================================================================================

run_pcc3() {
  build_harness
  local out="$tmp/PCC3.out" err="$tmp/PCC3.err"
  run_harness_mode PCC3 "$out" "$err"

  local rec
  rec="$(one_record "$out" "trace|role=differential|" "|case=exhaustive-core|" "exhaustive-core batch")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" case exhaustive-core
  assert_field_eq "$rec" schedules 399
  assert_field_eq "$rec" steps 1932
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1

  rec="$(one_record "$out" "trace|role=differential|" "|case=generated-seeded|" "generated-seeded batch")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" case generated-seeded
  assert_field_eq "$rec" schedules 96
  assert_field_eq "$rec" steps 768
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1

  rec="$(one_record "$out" "batch|role=differential|" "|schedules=495|" "PCC3 batch summary")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" schedules 495
  assert_field_eq "$rec" steps 2700
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1
  cat "$out"
  printf 'pcc3|role=summary|batches=2|schedules=495|steps=2700|mismatches=0|done=1\n'
}

# =====================================================================================================
# PCC4 — comparator mutation and parser negative controls
# =====================================================================================================

run_pcc4() {
  build_harness
  local out="$tmp/PCC4.out" err="$tmp/PCC4.err"
  run_harness_mode PCC4 "$out" "$err"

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
outcome 6 outcome
value 9 value
owner-order 3 cell.owner
foreign-order 5 cell.foreign
backlog-count 9 cell.backlog
ready 5 cell.ready
depth 5 cell.depth
taken 6 cell.taken
prefer 13 cell.prefer
closed 12 cell.closed
destroyed 14 cell.destroyed
held 6 held
marked 4 marked
finalized 14 finalized
MUTATIONS
  [ "$mut_count" -eq 14 ] || setup_error "expected 14 mutation controls, checked $mut_count"

  rec="$(one_record "$out" "ctl|role=mutation-control|" "|case=swapped-traces|" "swapped traces")"
  assert_field_eq "$rec" rejected 1
  assert_field_eq "$rec" step 2
  assert_field_eq "$rec" field cell.owner
  assert_field_eq "$rec" done 1

  rec="$(one_record "$out" "ctl|role=truncated-steps-control|" "|case=truncated-steps|" "truncated steps control")"
  assert_field_eq "$rec" role truncated-steps-control
  assert_field_eq "$rec" case truncated-steps
  assert_field_eq "$rec" rejected 1
  assert_field_eq "$rec" step 15
  assert_field_eq "$rec" field steps
  assert_field_eq "$rec" done 1

  local pname pdiag diag_ok
  while read -r pname diag_ok; do
    rec="$(one_record "$out" "ctl|role=trace-parser-control|" "|case=${pname}|" "trace parser control $pname")"
    assert_field_eq "$rec" role trace-parser-control
    assert_field_eq "$rec" case "$pname"
    assert_field_eq "$rec" rejected 1
    assert_field_eq "$rec" done 1
    pdiag="$(field "$rec" diagnostic)" || assertion_failed "parser control $pname has no diagnostic field"
    case "$pdiag" in
    *"$diag_ok"*) ;;
    *) assertion_failed "parser control $pname diagnostic '$pdiag' lacks '$diag_ok'" ;;
    esac
  done <<'PARSER_CTL'
truncated-line expected 8 fields after trace
malformed-line malformed field 'step=x'
PARSER_CTL

  local pdir="$tmp/parse"
  mkdir -p "$pdir" || setup_error "cannot create the parser control directory"
  printf 'new\npushOwner 1\ntake\n' >"$pdir/valid"
  printf 'new\nbogus 1\n' >"$pdir/unknown-op"
  printf 'pushOwner 1\n' >"$pdir/first-not-new"
  printf 'new\nnew\n' >"$pdir/duplicate-new"
  printf 'new\nfinalize\ntake\n' >"$pdir/op-after-finalize"
  printf 'new\npushOwner 1\npushOwner 1\n' >"$pdir/duplicate-item"
  printf 'new\ndropHeld 7\n' >"$pdir/drop-unheld"
  printf 'new\npushOwner 18446744073709551616\n' >"$pdir/id-overflow"
  printf 'new\nsetPrefer 18446744073709551616\n' >"$pdir/prefer-overflow"
  printf 'new\npushOwner 1 2\n' >"$pdir/malformed-line"
  {
    printf 'new\n'
    for ((i = 1; i <= 256; i++)); do printf 'pushOwner %d\n' "$i"; done
  } >"$pdir/step-overflow"

  local pout="$tmp/parse-positive.out" perr="$tmp/parse-positive.err" rc=0
  run_bounded "$watchdog" "$tmp/pcc_harness" parse valid "$pdir/valid" >"$pout" 2>"$perr" || rc=$?
  [ "$rc" -eq 0 ] ||
    assertion_failed "valid script parse control exited $rc, expected 0" "$(cat "$pout" "$perr")"
  rec="$(one_record "$pout" "parse|role=driver-parser|" "|case=valid|" "valid parse positive control")"
  assert_field_eq "$rec" role driver-parser
  assert_field_eq "$rec" case valid
  assert_field_eq "$rec" accepted 1
  assert_field_eq "$rec" steps 3
  assert_field_eq "$rec" done 1

  cat "$out"
  printf '%s\n' "$rec"
  local neg_count=0 neg_name want_diag
  while read -r neg_name want_diag; do
    pout="$tmp/parse-$neg_name.out"
    perr="$tmp/parse-$neg_name.err"
    rc=0
    run_bounded "$watchdog" "$tmp/pcc_harness" parse "$neg_name" "$pdir/$neg_name" >"$pout" 2>"$perr" || rc=$?
    [ "$rc" -eq 2 ] ||
      assertion_failed "parser negative control $neg_name exited $rc, expected setup status 2" "$(cat "$pout" "$perr")"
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
    printf '%s\n' "$rec"
    neg_count=$((neg_count + 1))
  done <<'PARSE_NEG'
unknown-op unknown op
first-not-new first operation must be new
duplicate-new duplicate new
op-after-finalize operation after finalize
duplicate-item duplicate item id
drop-unheld not held
id-overflow exceeds u64 bound
prefer-overflow exceeds u64 bound
malformed-line expects
step-overflow script step overflow
PARSE_NEG
  [ "$neg_count" -eq 10 ] || setup_error "expected 10 parser negative controls, checked $neg_count"
  printf 'pcc4|role=summary|positive=1|mutationControls=14|swapped=1|truncated=1|traceParserControls=2|driverNegativeControls=10|driverPositiveControl=1|done=1\n'
}

# =====================================================================================================
# PCC5 — documentation assumptions/limits detector with near-miss controls
# =====================================================================================================

declare -a doc_pages=(
  "tests/pinned-cell-core-refinement-contract.md"
  "docs/design/18-pinned-cell-refinement.md"
)
declare -a doc_common_terms=(
  "#270"
  "empirical C-to-concrete-model"
  "not a C-source proof"
  "not a weak-memory proof"
  "not a refinement"
  "linearizability"
  "progress"
  "all eight obligations remain undischarged"
  "single-threaded"
  "uv_mutex_t"
  "PINNED_CELL_TEST"
  "Lean C ABI"
  "Linux x86_64"
  "does not claim that"
  "sequential operation semantics"
)
declare -a contract_extra_terms=(
  "PCC1" "PCC2" "PCC3" "PCC4" "PCC5" "PCC6" "PCC7"
  "Script grammar" "Canonical trace grammar"
  "np_pinned_test_owner_at" "np_pinned_test_foreign_at" "np_pinned_test_backlog_at"
  "np_pinned_test_closed" "np_pinned_test_destroyed"
  "retained-alias" "exactly-once" "finalized"
)
readonly stale_phrase="the concrete model is a proof of c/pinned_cell.c"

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
    *"$stale_phrase"*)
      printf 'stale-term: %s: %s\n' "$rel" "$stale_phrase" >>"$log"
      failed=1
      ;;
    esac
    if [ "$rel" = "tests/pinned-cell-core-refinement-contract.md" ]; then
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
  local tree="$tmp/pcc5-$name" log="$tmp/pcc5-$name.log" norm regex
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
  local name="stale-claim-present" rel="docs/design/18-pinned-cell-refinement.md"
  local tree="$tmp/pcc5-$name" log="$tmp/pcc5-$name.log" norm expect
  expect="stale-term: $rel: $stale_phrase"
  make_doc_tree "$tree"
  norm="$(tr '\n\t' '  ' <"$tree/$rel" | tr -s ' ')"
  case "$norm" in
  *"$stale_phrase"*)
    setup_error "doc negative control $name precondition failed: stale phrase already present in isolated $rel"
    ;;
  esac
  printf '%s\n' "$stale_phrase" >>"$tree/$rel" ||
    setup_error "doc negative control $name could not append the stale phrase to isolated $rel"
  norm="$(tr '\n\t' '  ' <"$tree/$rel" | tr -s ' ')"
  case "$norm" in
  *"$stale_phrase"*) ;;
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

run_pcc5() {
  local log="$tmp/pcc5-real.log"
  if ! detect_docs_tree "$repo_root" "$log"; then
    assertion_failed "documentation detector rejected the real owned pages" "$(cat "$log")"
  fi
  run_doc_negative c-source-proof "tests/pinned-cell-core-refinement-contract.md" \
    "not a C-source proof" "a C-source proof" \
    "missing-term: tests/pinned-cell-core-refinement-contract.md: not a C-source proof"
  run_doc_negative weak-memory-proof "tests/pinned-cell-core-refinement-contract.md" \
    "not a weak-memory proof" "a weak-memory proof" \
    "missing-term: tests/pinned-cell-core-refinement-contract.md: not a weak-memory proof"
  run_doc_negative discharged-obligations "tests/pinned-cell-core-refinement-contract.md" \
    "all eight obligations remain undischarged" "all eight obligations are discharged" \
    "missing-term: tests/pinned-cell-core-refinement-contract.md: all eight obligations remain undischarged"
  run_doc_negative removed-limits "docs/design/18-pinned-cell-refinement.md" \
    "empirical C-to-concrete-model" "empirical trace" \
    "missing-term: docs/design/18-pinned-cell-refinement.md: empirical C-to-concrete-model"
  run_doc_stale_claim_control
  printf 'pcc5|role=summary|pages=2|commonTerms=%s|contractTerms=%s|negativeControls=5|done=1\n' \
    "${#doc_common_terms[@]}" "${#contract_extra_terms[@]}"
}

# =====================================================================================================
# PCC6 — test-only probe, production archive and bench archive boundary
# =====================================================================================================

pcc6_require_T() {
  local syms="$1" name="$2" label="$3"
  printf '%s\n' "$syms" | grep -Eq "[[:space:]]T $name$" ||
    assertion_failed "$label lacks required symbol $name"
}

run_pcc6() {
  [[ -f c/pinned_cell.c ]] || setup_error "c/pinned_cell.c is absent"
  run_bounded "$build_watchdog" lake build pinned_cell >"$tmp/pcc6-prod-build.log" 2>&1 ||
    setup_error "the production pinned_cell archive did not build" "$(tail -n 30 "$tmp/pcc6-prod-build.log")"
  run_bounded "$build_watchdog" lake build pinned_cell_bench >"$tmp/pcc6-bench-build.log" 2>&1 ||
    setup_error "the bench pinned_cell archive did not build" "$(tail -n 30 "$tmp/pcc6-bench-build.log")"

  local prod_archive="$repo_root/.lake/build/lib/libpinned_cell.a"
  local bench_archive="$repo_root/.lake/build/lib/libpinned_cell_bench.a"
  [ -f "$prod_archive" ] || setup_error "production archive is absent: $prod_archive"
  [ -f "$bench_archive" ] || setup_error "bench archive is absent: $bench_archive"

  local objects
  objects="$(ar t "$prod_archive" 2>/dev/null)" || setup_error "ar could not read $prod_archive"
  printf '%s\n' "$objects" | grep -qx 'pinned_cell.o' ||
    assertion_failed "production archive has no pinned_cell.o member" "members: $objects"
  objects="$(ar t "$bench_archive" 2>/dev/null)" || setup_error "ar could not read $bench_archive"
  printf '%s\n' "$objects" | grep -qx 'pinned_cell_bench.o' ||
    assertion_failed "bench archive has no pinned_cell_bench.o member" "members: $objects"

  local prod_syms bench_syms
  prod_syms="$(nm --defined-only "$prod_archive" 2>/dev/null)" || setup_error "nm could not read $prod_archive"
  bench_syms="$(nm --defined-only "$bench_archive" 2>/dev/null)" || setup_error "nm could not read $bench_archive"

  local -a prod_required=(
    np_pinned_cell_new np_pinned_cell_push_owner np_pinned_cell_try_push_foreign
    np_pinned_cell_push_after_close np_pinned_cell_take np_pinned_cell_depth
    np_pinned_cell_taken np_pinned_cell_ready np_pinned_cell_prefer
    np_pinned_cell_set_prefer np_pinned_cell_close np_pinned_cell_destroy
  )
  local -a test_probes=(
    np_pinned_test_closed np_pinned_test_destroyed np_pinned_test_owner_len
    np_pinned_test_foreign_len np_pinned_test_backlog_len
    np_pinned_test_owner_at np_pinned_test_foreign_at np_pinned_test_backlog_at
  )
  local -a bench_cell=(
    np_pinned_bench_cell_new np_pinned_bench_cell_push_owner
    np_pinned_bench_cell_try_push_foreign np_pinned_bench_cell_push_after_close
    np_pinned_bench_cell_take np_pinned_bench_cell_depth np_pinned_bench_cell_taken
    np_pinned_bench_cell_ready np_pinned_bench_cell_prefer
    np_pinned_bench_cell_set_prefer np_pinned_bench_cell_close
    np_pinned_bench_cell_destroy np_pinned_bench_cell_is_destroyed
  )
  local -a bench_probes=(
    np_pinned_probe_payload_new np_pinned_probe_payload_tag
    np_pinned_probe_payload_finalizers np_pinned_probe_cell_finalizers
    np_pinned_probe_reset np_pinned_probe_push_mt_sample
    np_pinned_probe_lock_attempts np_pinned_probe_reset_lock_attempts
    np_pinned_probe_is_mt np_pinned_probe_rc np_pinned_probe_visit_new
    np_pinned_probe_mark_persistent np_pinned_probe_unmarked_shell_new
    np_pinned_probe_queue_unmarked np_pinned_probe_mark_mt np_pinned_probe_visits
    np_pinned_probe_hold_submission np_pinned_probe_release_submission
  )

  local s missing=0
  for s in "${prod_required[@]}"; do
    printf '%s\n' "$prod_syms" | grep -Eq "[[:space:]]T $s$" || missing=$((missing + 1))
  done
  [ "$missing" -eq 0 ] || assertion_failed "production archive lacks $missing required symbol(s)"

  local prod_count prod_test_syms prod_probe_syms prod_bench_syms
  prod_count="$(printf '%s\n' "$prod_syms" | grep -Ec '[[:space:]]T np_pinned_cell_' || true)"
  prod_test_syms="$(printf '%s\n' "$prod_syms" | grep -cF 'np_pinned_test_' || true)"
  prod_probe_syms="$(printf '%s\n' "$prod_syms" | grep -cF 'np_pinned_probe_' || true)"
  prod_bench_syms="$(printf '%s\n' "$prod_syms" | grep -cF 'np_pinned_bench_cell_' || true)"
  [ "$prod_count" -eq 12 ] ||
    assertion_failed "production archive defines $prod_count np_pinned_cell_ symbols, expected exactly 12"
  [ "$prod_test_syms" -eq 0 ] || assertion_failed "production archive carries $prod_test_syms np_pinned_test_ symbol(s)"
  [ "$prod_probe_syms" -eq 0 ] || assertion_failed "production archive carries $prod_probe_syms np_pinned_probe_ symbol(s)"
  [ "$prod_bench_syms" -eq 0 ] || assertion_failed "production archive carries $prod_bench_syms np_pinned_bench_cell_ symbol(s)"

  local inc
  inc="$(run_bounded "$watchdog" lean --print-prefix)/include" || setup_error "lean --print-prefix failed"
  run_bounded "$watchdog" "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" \
    -o "$tmp/pcc6-prod.o" c/pinned_cell.c >"$tmp/pcc6-prod-compile.log" 2>&1 ||
    setup_error "the production pinned-cell object did not compile" "$(tail -n 30 "$tmp/pcc6-prod-compile.log")"
  run_bounded "$watchdog" "${CC:-cc}" -c -O2 -fPIC -pthread -DPINNED_CELL_TEST -I"$inc" \
    -o "$tmp/pcc6-test.o" c/pinned_cell.c >"$tmp/pcc6-test-compile.log" 2>&1 ||
    setup_error "the test pinned-cell object did not compile" "$(tail -n 30 "$tmp/pcc6-test-compile.log")"
  run_bounded "$watchdog" "${CC:-cc}" -c -O2 -fPIC -pthread -DPINNED_CELL_BENCH_ONLY -I"$inc" \
    -o "$tmp/pcc6-bench.o" c/pinned_cell.c >"$tmp/pcc6-bench-compile.log" 2>&1 ||
    setup_error "the bench pinned-cell object did not compile" "$(tail -n 30 "$tmp/pcc6-bench-compile.log")"

  local prod_obj_syms test_obj_syms bench_obj_syms
  prod_obj_syms="$(nm --defined-only "$tmp/pcc6-prod.o" 2>/dev/null)" || setup_error "nm could not read production object"
  test_obj_syms="$(nm --defined-only "$tmp/pcc6-test.o" 2>/dev/null)" || setup_error "nm could not read test object"
  bench_obj_syms="$(nm --defined-only "$tmp/pcc6-bench.o" 2>/dev/null)" || setup_error "nm could not read bench object"

  for s in "${prod_required[@]}"; do
    pcc6_require_T "$prod_obj_syms" "$s" "production object"
  done
  local prod_obj_count prod_obj_test prod_obj_probe prod_obj_bench
  prod_obj_count="$(printf '%s\n' "$prod_obj_syms" | grep -Ec '[[:space:]]T np_pinned_cell_' || true)"
  [ "$prod_obj_count" -eq 12 ] ||
    assertion_failed "production object defines $prod_obj_count np_pinned_cell_ symbols, expected exactly 12"
  prod_obj_test="$(printf '%s\n' "$prod_obj_syms" | grep -cF 'np_pinned_test_' || true)"
  prod_obj_probe="$(printf '%s\n' "$prod_obj_syms" | grep -cF 'np_pinned_probe_' || true)"
  prod_obj_bench="$(printf '%s\n' "$prod_obj_syms" | grep -cF 'np_pinned_bench_cell_' || true)"
  [ "$prod_obj_test" -eq 0 ] && [ "$prod_obj_probe" -eq 0 ] && [ "$prod_obj_bench" -eq 0 ] ||
    assertion_failed "production object carries test/probe/bench symbols"

  for s in "${prod_required[@]}"; do
    pcc6_require_T "$test_obj_syms" "$s" "test object"
  done
  for s in "${test_probes[@]}"; do
    pcc6_require_T "$test_obj_syms" "$s" "test object"
  done
  local test_prod_count test_probes_count test_bench_syms test_probe_syms
  test_prod_count="$(printf '%s\n' "$test_obj_syms" | grep -Ec '[[:space:]]T np_pinned_cell_' || true)"
  test_probes_count="$(printf '%s\n' "$test_obj_syms" | grep -Ec '[[:space:]]T np_pinned_test_' || true)"
  test_bench_syms="$(printf '%s\n' "$test_obj_syms" | grep -cF 'np_pinned_bench_cell_' || true)"
  test_probe_syms="$(printf '%s\n' "$test_obj_syms" | grep -cF 'np_pinned_probe_' || true)"
  [ "$test_prod_count" -eq 12 ] ||
    assertion_failed "test object defines $test_prod_count np_pinned_cell_ symbols, expected exactly 12"
  [ "$test_probes_count" -eq 8 ] ||
    assertion_failed "test object defines $test_probes_count np_pinned_test_ symbols, expected exactly 8"
  [ "$test_bench_syms" -eq 0 ] || assertion_failed "test object carries $test_bench_syms bench cell symbol(s)"
  [ "$test_probe_syms" -eq 0 ] || assertion_failed "test object carries $test_probe_syms np_pinned_probe_ symbol(s)"

  for s in "${bench_cell[@]}"; do
    pcc6_require_T "$bench_syms" "$s" "bench archive"
    pcc6_require_T "$bench_obj_syms" "$s" "bench object"
  done
  for s in "${bench_probes[@]}"; do
    pcc6_require_T "$bench_syms" "$s" "bench archive"
    pcc6_require_T "$bench_obj_syms" "$s" "bench object"
  done
  local bench_test_syms bench_test_obj_syms
  bench_test_syms="$(printf '%s\n' "$bench_syms" | grep -cF 'np_pinned_test_' || true)"
  bench_test_obj_syms="$(printf '%s\n' "$bench_obj_syms" | grep -cF 'np_pinned_test_' || true)"
  [ "$bench_test_syms" -eq 0 ] || assertion_failed "bench archive carries $bench_test_syms np_pinned_test_ symbol(s)"
  [ "$bench_test_obj_syms" -eq 0 ] || assertion_failed "bench object carries $bench_test_obj_syms np_pinned_test_ symbol(s)"
  local bench_cell_syms bench_probe_syms bench_obj_cell_syms bench_obj_probe_syms
  bench_cell_syms="$(printf '%s\n' "$bench_syms" | grep -Ec '[[:space:]]T np_pinned_bench_cell_' || true)"
  bench_probe_syms="$(printf '%s\n' "$bench_syms" | grep -Ec '[[:space:]]T np_pinned_probe_' || true)"
  bench_obj_cell_syms="$(printf '%s\n' "$bench_obj_syms" | grep -Ec '[[:space:]]T np_pinned_bench_cell_' || true)"
  bench_obj_probe_syms="$(printf '%s\n' "$bench_obj_syms" | grep -Ec '[[:space:]]T np_pinned_probe_' || true)"
  [ "$bench_cell_syms" -eq 13 ] ||
    assertion_failed "bench archive defines $bench_cell_syms np_pinned_bench_cell_ symbols, expected exactly 13"
  [ "$bench_probe_syms" -eq 18 ] ||
    assertion_failed "bench archive defines $bench_probe_syms np_pinned_probe_ symbols, expected exactly 18"
  [ "$bench_obj_cell_syms" -eq 13 ] ||
    assertion_failed "bench object defines $bench_obj_cell_syms np_pinned_bench_cell_ symbols, expected exactly 13"
  [ "$bench_obj_probe_syms" -eq 18 ] ||
    assertion_failed "bench object defines $bench_obj_probe_syms np_pinned_probe_ symbols, expected exactly 18"

  run_bounded "$watchdog" "${CC:-cc}" -E -P -I"$inc" c/pinned_cell.c \
    >"$tmp/pcc6-prod.i" 2>"$tmp/pcc6-prod-E.log" ||
    setup_error "the production preprocessor run failed" "$(tail -n 20 "$tmp/pcc6-prod-E.log")"
  run_bounded "$watchdog" "${CC:-cc}" -E -P -DPINNED_CELL_TEST -I"$inc" c/pinned_cell.c \
    >"$tmp/pcc6-test.i" 2>"$tmp/pcc6-test-E.log" ||
    setup_error "the test preprocessor run failed" "$(tail -n 20 "$tmp/pcc6-test-E.log")"

  local probe c0 c1 prod_pp_test=0 test_pp_test=0
  for probe in "${test_probes[@]}"; do
    c0="$(grep -cF -- "$probe" "$tmp/pcc6-prod.i" || true)"
    c1="$(grep -cF -- "$probe" "$tmp/pcc6-test.i" || true)"
    [ "$c0" -eq 0 ] || assertion_failed "production preprocessor output exposes $probe ($c0 occurrence(s))"
    [ "$c1" -eq 1 ] || assertion_failed "test preprocessor output has $c1 occurrence(s) of $probe, expected 1"
    prod_pp_test=$((prod_pp_test + c0))
    test_pp_test=$((test_pp_test + c1))
  done
  local prod_pp_ctrl test_pp_ctrl
  prod_pp_ctrl="$(grep -cF 'np_pinned_cell_new' "$tmp/pcc6-prod.i" || true)"
  test_pp_ctrl="$(grep -cF 'np_pinned_cell_new' "$tmp/pcc6-test.i" || true)"
  [ "$prod_pp_ctrl" -ge 1 ] && [ "$test_pp_ctrl" -ge 1 ] ||
    assertion_failed "preprocessor control np_pinned_cell_new missing (prod=$prod_pp_ctrl test=$test_pp_ctrl)"

  printf 'pcc6|role=summary|object=pinned_cell.o|requiredSymbols=%s|missing=0|productionTestSymbols=%s|productionProbeSymbols=%s|productionBenchSymbols=%s|testProductionSymbols=%s|testProbes=%s|testBenchSymbols=%s|testProbeSymbols=%s|benchObject=pinned_cell_bench.o|benchCellSymbols=%s|benchProbeSymbols=%s|benchTestSymbols=%s|preprocessorProdTestSymbols=%s|preprocessorTestProbeMatches=%s|preprocessorControl=%s|done=1\n' \
    "$prod_count" "$prod_test_syms" "$prod_probe_syms" "$prod_bench_syms" \
    "$test_prod_count" "$test_probes_count" "$test_bench_syms" "$test_probe_syms" \
    "$bench_cell_syms" "$bench_probe_syms" "$bench_test_syms" \
    "$prod_pp_test" "$test_pp_test" "$prod_pp_ctrl"
}

# =====================================================================================================
# PCC7 — source, theorem manifest and axiom audit with forbidden-axiom control
# =====================================================================================================

strip_lean_comments() {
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

write_axiom_auditor() {
  local out="$1" prefix="$2"
  shift 2
  {
    printf 'import Lean\n'
    printf 'import LeanIn.Model.PinnedCellCore\n\n'
    printf 'open Lean\n\n'
    if [ "$prefix" = "control" ]; then
      printf 'axiom pccForbiddenAxiom : True\n'
      printf 'theorem pccForbiddenUses : True := pccForbiddenAxiom\n\n'
    fi
    printf 'open Lean in\n'
    printf '#eval show CoreM Unit from do\n'
    printf '  let env ← getEnv\n'
    printf '  let names : List String := [\n'
    local n
    for n in "$@"; do
      printf '    "%s",\n' "$n"
    done
    printf '  ]\n'
    printf '%s\n' \
      '  let mut seen : List String := []' \
      '  for s in names do' \
      '    if seen.contains s then' \
      '      throwError "duplicate theorem name {s}"' \
      '    seen := s :: seen' \
      '    let full := String.toName s' \
      '    match env.find? full with' \
      '    | none => throwError "unknown theorem {s}"' \
      '    | some (.thmInfo _) => pure ()' \
      '    | some _ => throwError "declaration {s} is not a theorem"' \
      '    let axioms ← Lean.collectAxioms full' \
      '    let allowed : List Lean.Name := [`propext, `Classical.choice, `Quot.sound]' \
      '    for ax in axioms do' \
      '      if ax == `sorryAx then' \
      '        throwError "theorem {s} depends on sorryAx"' \
      '      if !allowed.contains ax then' \
      '        throwError "theorem {s} depends on forbidden axiom {ax}"'
    if [ "$prefix" = "manifest" ]; then
      printf '  IO.println "pcc7|role=axiom-audit|theorems=40|allowed=propext,Classical.choice,Quot.sound|forbidden=0|done=1"\n'
    fi
  } >"$out"
}

run_pcc7() {
  [[ -f LeanIn/Model/PinnedCellCore.lean ]] || setup_error "LeanIn/Model/PinnedCellCore.lean is absent"
  run_bounded "$build_watchdog" lake build LeanIn.Model.PinnedCellCore \
    >"$tmp/pcc7-build.log" 2>&1 ||
    setup_error "the pinned-cell concrete model did not build" "$(tail -n 40 "$tmp/pcc7-build.log")"

  local work="$tmp/pcc7"
  mkdir -p "$work" || setup_error "cannot create PCC7 scratch directory"

  strip_lean_comments LeanIn/Model/PinnedCellCore.lean "$work/model.stripped"
  local forbidden_regex='(^|[^[:alnum:]_])sorry([^[:alnum:]_]|$)|(^|[^[:alnum:]_])axiom[[:space:]]+[[:alnum:]_]|@\[extern|(^|[^[:alnum:]_])FFI([^[:alnum:]_]|$)|(^|[^[:alnum:]_])IO([^[:alnum:]_]|$)|libuv|(^|[^[:alnum:]_])uv_[[:alnum:]_]+'
  local forbidden
  forbidden="$(grep -En "$forbidden_regex" "$work/model.stripped" || true)"
  if [ -n "$forbidden" ]; then
    assertion_failed "model source contains a forbidden token (sorry/axiom/@[extern]/FFI/IO/libuv/uv_)" "$forbidden"
  fi

  [[ -f LeanIn/Runtime/PinnedCell.lean ]] ||
    setup_error "LeanIn/Runtime/PinnedCell.lean is absent for the extern control"
  strip_lean_comments LeanIn/Runtime/PinnedCell.lean "$work/runtime-pinned.stripped"
  local extern_control sorry_control
  extern_control="$(grep -cF -- '@[extern' "$work/runtime-pinned.stripped" || true)"
  [ "$extern_control" -ge 1 ] ||
    setup_error "source detector failed to find @[extern] in LeanIn/Runtime/PinnedCell.lean"
  printf 'theorem syntheticSorry : True := by sorry\n' >"$work/synthetic-sorry.lean"
  strip_lean_comments "$work/synthetic-sorry.lean" "$work/synthetic-sorry.stripped"
  sorry_control="$(grep -Ec '(^|[^[:alnum:]_])sorry([^[:alnum:]_]|$)' "$work/synthetic-sorry.stripped" || true)"
  [ "$sorry_control" -ge 1 ] ||
    setup_error "source detector failed to find sorry in a synthetic file"
  printf 'pcc7|role=source-control|forbidden=0|externControl=%s|sorryControl=%s|done=1\n' \
    "$extern_control" "$sorry_control"

  local -a manifest=(
    step_apply perm_cons_append perm_erase_cons not_mem_of_nodup_append_cons
    mem_queues_iff mem_queues_owner mem_queues_foreign mem_queues_backlog
    queues_owner_append queues_foreign_append queues_take_owner queues_take_backlog
    queues_take_inbound isEmpty_append_singleton init_inv teardown_state_inv
    step_preserves_inv mem_append_of_mem_left trace_invariant trace_preserves_inv
    step_refines_spec refused_push_releases_item_unmarked accepted_push_marks_and_queues
    take_transfers_owned_ref take_none_is_stutter stale_ready_unreachable
    destroy_releases_queues_once finalize_releases_queues_once
    destroy_finalize_idempotent finalize_destroy_idempotent
    reachable_take_order_witness reachable_close_destroy_witness reachable_prefer_witness
    mutant_unmarked_foreign_push_breaks_inv mutant_foreign_push_missing_ready_breaks_inv
    mutant_foreign_push_ignoring_close_breaks_spec mutant_take_skipping_backlog_breaks_order
    mutant_failed_take_clearing_prefer_breaks_spec mutant_destroy_leaving_queues_breaks_inv
    mutant_destroy_releasing_held_breaks_inv
  )
  [ "${#manifest[@]}" -eq 40 ] || setup_error "internal theorem manifest has ${#manifest[@]} entries, expected 40"
  local -a manifest_full=()
  local name
  for name in "${manifest[@]}"; do
    manifest_full+=("LeanIn.Model.PinnedCellCore.$name")
  done

  write_axiom_auditor "$work/audit.lean" manifest "${manifest_full[@]}"
  local audit_rc=0
  LEAN_PATH="$repo_root/.lake/build/lib/lean:$repo_root/leanin-core/.lake/build/lib/lean" run_bounded "$build_watchdog" \
    lake env lean "$work/audit.lean" >"$work/audit.log" 2>&1 || audit_rc=$?
  if [ "$audit_rc" -eq 124 ]; then
    setup_error "the theorem axiom auditor exceeded its watchdog ($build_watchdog s)"
  fi
  if [ "$audit_rc" -ne 0 ]; then
    assertion_failed "the theorem axiom auditor rejected the manifest" "$(tail -n 30 "$work/audit.log")"
  fi
  local audit_line
  audit_line="$(grep -F 'pcc7|role=axiom-audit|' "$work/audit.log" | head -n 1 || true)"
  [ "$audit_line" = "pcc7|role=axiom-audit|theorems=40|allowed=propext,Classical.choice,Quot.sound|forbidden=0|done=1" ] ||
    assertion_failed "the theorem axiom auditor did not emit the expected record" "$(tail -n 30 "$work/audit.log")"
  printf '%s\n' "$audit_line"

  write_axiom_auditor "$work/forbidden-control.lean" control "pccForbiddenUses"
  local control_rc=0
  LEAN_PATH="$repo_root/.lake/build/lib/lean:$repo_root/leanin-core/.lake/build/lib/lean" run_bounded "$build_watchdog" \
    lake env lean "$work/forbidden-control.lean" >"$work/forbidden-control.log" 2>&1 || control_rc=$?
  if [ "$control_rc" -eq 124 ]; then
    setup_error "the forbidden-axiom control exceeded its watchdog ($build_watchdog s)"
  fi
  [ "$control_rc" -ne 0 ] ||
    assertion_failed "the axiom auditor accepted the forbidden-axiom control" "$(tail -n 20 "$work/forbidden-control.log")"
  grep -Fq -- 'pccForbiddenAxiom' "$work/forbidden-control.log" &&
    grep -Fq -- 'pccForbiddenUses' "$work/forbidden-control.log" ||
    assertion_failed "the forbidden-axiom rejection did not name both pccForbiddenAxiom and pccForbiddenUses" \
      "$(tail -n 30 "$work/forbidden-control.log")"
  printf 'pcc7|role=forbidden-axiom-control|case=custom-axiom|rejected=1|axiom=pccForbiddenAxiom|theorem=pccForbiddenUses|done=1\n'
  printf 'pcc7|role=summary|theorems=40|sourceControls=2|forbiddenAxiomControls=1|allowedAxioms=3|done=1\n'
}

# =====================================================================================================
# Base-boundary observation at acd8278bb0fa6feb75c67b05bafbaba4362fdcbc
# =====================================================================================================

run_base() {
  local rev="acd8278bb0fa6feb75c67b05bafbaba4362fdcbc"
  local base="$tmp/base"
  mkdir -p "$base" || setup_error "cannot create base extraction directory"
  git archive "$rev" | tar -x -C "$base" ||
    setup_error "could not extract base revision $rev into $base"

  local -a new_paths=(
    "tests/pinned-cell-core-refinement-contract.md"
    "tests/pinned-cell-core-refinement-contract.sh"
    "tests/pinned-cell-core-refinement-driver.c"
    "docs/design/18-pinned-cell-refinement.md"
  )
  local p present=0
  for p in "${new_paths[@]}"; do
    if [ -e "$base/$p" ]; then present=$((present + 1)); fi
  done
  [ "$present" -eq 0 ] ||
    assertion_failed "base revision already contains $present of 4 new boundary paths"
  local -a absence_tokens=(
    "np_pinned_test_" "pcc_trace_script" "pcc_lifecycle_case"
    "PCC1" "PCC2" "PCC3" "PCC4" "PCC5" "PCC6" "PCC7"
  )
  local tok token_matches=0
  for tok in "${absence_tokens[@]}"; do
    local n
    n="$(grep -RIF -- "$tok" "$base" 2>/dev/null | wc -l | tr -d ' ')"
    token_matches=$((token_matches + n))
  done
  local probe_test probe_guard probe_matches model_refs
  probe_test="$(grep -cF -- 'np_pinned_test_' "$base/c/pinned_cell.c" 2>/dev/null || true)"
  probe_guard="$(grep -cF -- 'PINNED_CELL_TEST' "$base/c/pinned_cell.c" 2>/dev/null || true)"
  probe_matches=$((probe_test + probe_guard))
  model_refs="$(grep -RIF -- 'PinnedCellCore' "$base/tests" "$base/docs" "$base/c" 2>/dev/null | wc -l | tr -d ' ')"
  local base_fail=0
  [ "$token_matches" -eq 0 ] || base_fail=1
  [ "$probe_matches" -eq 0 ] || base_fail=1
  [ "$model_refs" -eq 0 ] || base_fail=1
  printf 'base|rev=%s|role=absence-evidence|pathsAbsent=4/4|tokenMatches=%s|probeMatches=%s|modelRefsInTestsDocsC=%s|done=1\n' \
    "$rev" "$token_matches" "$probe_matches" "$model_refs"

  local -a validity_files=(
    "c/pinned_cell.c"
    "LeanIn/Runtime/PinnedCell.lean"
    "LeanIn/Model/PinnedCellCore.lean"
    "tests/sync-core-channel-trace-contract.sh"
    "docs/design/04-pinning.md"
  )
  local found=0 f
  for f in "${validity_files[@]}"; do
    if [ -f "$base/$f" ]; then found=$((found + 1)); fi
  done
  [ "$found" -eq 5 ] || assertion_failed "base detector validity files present $found/5, expected 5/5"
  local -a control_tokens=(
    "np_pinned_probe_payload_new" "np_pinned_bench_cell_" "PINNED_CELL_BENCH_ONLY" "uv_mutex_t"
  )
  for tok in "${control_tokens[@]}"; do
    local c
    c="$(grep -cF -- "$tok" "$base/c/pinned_cell.c" 2>/dev/null || true)"
    [ "$c" -ge 1 ] ||
      setup_error "detector-validity control token $tok was not found in base c/pinned_cell.c"
  done
  local ns_matches
  ns_matches="$(grep -cF -- 'namespace LeanIn.Model.PinnedCellCore' "$base/LeanIn/Model/PinnedCellCore.lean" 2>/dev/null || true)"
  [ "$ns_matches" -eq 1 ] ||
    setup_error "detector-validity control model namespace matches=$ns_matches, expected 1"
  printf 'base|rev=%s|role=detector-validity-control|filesPresent=5/5|controlMatches=>0|modelNamespaceMatches=%s|done=1\n' \
    "$rev" "$ns_matches"

  local bench_probe_matches pinned_test_guard model_refs_outside equivalent
  bench_probe_matches="$(grep -cF -- 'np_pinned_probe_' "$base/c/pinned_cell.c" 2>/dev/null || true)"
  [ "$bench_probe_matches" -ge 1 ] ||
    setup_error "equivalent-exposure detector found no bench probe in base c/pinned_cell.c"
  pinned_test_guard="$(grep -cF -- 'PINNED_CELL_TEST' "$base/c/pinned_cell.c" 2>/dev/null || true)"
  [ "$pinned_test_guard" -eq 0 ] ||
    assertion_failed "base c/pinned_cell.c carries PINNED_CELL_TEST ($pinned_test_guard)"
  model_refs_outside="$(grep -RIFl -- 'PinnedCellCore' "$base" 2>/dev/null |
    grep -v -F "/LeanIn/Model/PinnedCellCore.lean" | grep -v -F "/ROADMAP.md" | wc -l | tr -d ' ')"
  [ "$model_refs_outside" -eq 0 ] ||
    assertion_failed "base references PinnedCellCore outside the model and ROADMAP ($model_refs_outside file(s))"
  equivalent="$(grep -RIFl \
    -e 'PinnedCellCore' -e 'np_pinned_test_' -e 'pcc_trace_script' -e 'pcc_lifecycle_case' \
    "$base/tests" "$base/docs" "$base/c" 2>/dev/null | wc -l | tr -d ' ')"
  [ "$equivalent" -eq 0 ] ||
    assertion_failed "base exposes an equivalent trace boundary under another name ($equivalent file(s))"
  printf 'base|rev=%s|role=equivalent-exposure|benchProbeMatches=>0|pinnedTestGuardMatches=%s|modelRefsOutsideModelAndRoadmap=%s|equivalentBoundary=%s|done=1\n' \
    "$rev" "$pinned_test_guard" "$model_refs_outside" "$equivalent"
  return "$base_fail"
}

case "$scenario" in
base) run_base ;;
PCC1) run_pcc1 ;;
PCC2) run_pcc2 ;;
PCC3) run_pcc3 ;;
PCC4) run_pcc4 ;;
PCC5) run_pcc5 ;;
PCC6) run_pcc6 ;;
PCC7) run_pcc7 ;;
esac

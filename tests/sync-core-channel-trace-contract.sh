#!/usr/bin/env bash
#
# The sync_core channel C trace driver and differential conformance contract.
# See tests/sync-core-channel-trace-contract.md.
#
# One scenario per invocation:
#   CCT1  scripted trace/transition conformance (capacities, ring wrap/growth, close, destroy, ready)
#   CCT2  waiter-node lifecycle and wake-batch conformance
#   CCT3  bounded deterministic exhaustive and seeded generated schedules
#   CCT4  comparator mutation controls and parser negative controls
#   CCT5  documentation assumptions/limits detector with near-miss controls
#   CCT6  test-only probe boundary and production-archive symbol check
#
# The fixture compiles a temporary -DNATIVE_SYNC_TEST build of leanin-core/c/sync_core.c, the test-only
# leanin-core-proofs/C/sync-core-channel-trace-driver.c and a temporary Lean harness importing
# LeanInCoreProofs.Model.SyncCoreConcrete into a mktemp directory, then runs the harness. No Lake target is
# added and no tracked file is written. Exit 2 is a setup failure (build, compile, link, parser,
# watchdog or precondition failure); exit 1 is a scenario assertion/comparator mismatch; exit 0 is
# every relation of the selected scenario holding.

set -uo pipefail

setup_error() {
  printf 'sync-core-channel-trace-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'sync-core-channel-trace-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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
CCT1 | CCT2 | CCT3 | CCT4 | CCT5 | CCT6) ;;
*) setup_error "usage: nix develop -c bash tests/sync-core-channel-trace-contract.sh CCT1|CCT2|CCT3|CCT4|CCT5|CCT6" ;;
esac

readonly watchdog="${LEANIN_CHANNEL_TRACE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_CHANNEL_TRACE_BUILD_WATCHDOG:-1800}"
readonly mem_limit="${LEANIN_CHANNEL_TRACE_MEM:-4G}"
readonly mem_kb="${LEANIN_CHANNEL_TRACE_MEM_KB:-4194304}"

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
  run_bounded "$watchdog" "$tmp/c265harness" "$mode" >"$out" 2>"$err" || rc=$?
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
  cat >"$tmp/C265Harness.lean" <<'HARNESS_LEAN'
import LeanInCoreProofs.Model.SyncCoreConcrete
import LeanInCore.Model.RuntimeContract

open LeanInCore.Model.RuntimeContract
open LeanInCoreProofs.Model.SyncCoreConcrete

namespace C265Harness

@[extern "c265_trace_script"]
opaque c265TraceScript (script : @& String) : IO String

private def maxU64 : Nat := 18446744073709551615
private def maxScalar : Nat := 9223372036854775807
private def maxSteps : Nat := 512
private def maxNodes : Nat := 16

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
  | new (cap : Nat)
  | newNode (id : Nat)
  | destroyNode (id : Nat)
  | destroyChan
  | send (pid credit notice : Nat)
  | recv (wid : Nat)
  | close (notice : Nat)
  | readySend
  | readyRecv
  | parkSend (id : Nat)
  | parkRecv (id : Nat)
  | attachNode (id wid : Nat)
  | cancelNode (id : Nat)

private structure ParseState where
  newSeen : Bool
  newOk : Bool
  nodes : List Nat
  steps : Nat

private def parseNodeId (lineNo : Nat) (label s : String) : Except String Nat :=
  match parseNatBounded maxU64 s with
  | .error e => .error s!"line {lineNo}: malformed {label}: {e}"
  | .ok n => .ok n

private def parseScalarId (lineNo : Nat) (label s : String) : Except String Nat :=
  match parseNatBounded maxScalar s with
  | .error e => .error s!"line {lineNo}: malformed or overflowing {label}: {e}"
  | .ok n => .ok n

private def parseOp (st : ParseState) (lineNo : Nat) (toks : List String) :
    Except String (ParseState × Option MOp) := do
  match toks with
  | [] => throw s!"line {lineNo}: empty operation"
  | op :: args =>
      if op == "new" then
        match args with
        | [tok] =>
            if st.newSeen then throw s!"line {lineNo}: duplicate new (one channel per script)"
            if st.steps != 0 then throw s!"line {lineNo}: new must be the first operation"
            if st.steps >= maxSteps then throw s!"line {lineNo}: script step overflow"
            if tok == "unbounded" then
              pure ({ st with newSeen := true, newOk := true, steps := st.steps + 1 },
                some (.new (maxU64 + 1)))
            else
              let cap ← parseNodeId lineNo "capacity" tok
              let ok := cap != 0
              pure ({ st with newSeen := true, newOk := ok, steps := st.steps + 1 },
                some (.new cap))
        | _ => throw s!"line {lineNo}: new expects exactly one capacity token"
      else if !st.newSeen then
        throw s!"line {lineNo}: first operation must be new"
      else if !st.newOk then
        throw s!"line {lineNo}: operation after failed new 0"
      else if st.steps >= maxSteps then
        throw s!"line {lineNo}: script step overflow"
      else if op == "newNode" then
        match args with
        | [idTok] =>
            let id ← parseNodeId lineNo "node id" idTok
            if st.nodes.any (fun x => x == id) then
              throw s!"line {lineNo}: duplicate node id {id}"
            if st.nodes.length >= maxNodes then
              throw s!"line {lineNo}: node table overflow (max {maxNodes})"
            pure ({ st with nodes := st.nodes ++ [id], steps := st.steps + 1 },
              some (.newNode id))
        | _ => throw s!"line {lineNo}: newNode expects one node id"
      else if op == "destroyNode" || op == "parkSend" || op == "parkRecv" || op == "cancelNode" then
        match args with
        | [idTok] =>
            let id ← parseNodeId lineNo "node id" idTok
            if !(st.nodes.any (fun x => x == id)) then
              throw s!"line {lineNo}: missing node handle {id}"
            let mo : MOp :=
              if op == "destroyNode" then .destroyNode id
              else if op == "parkSend" then .parkSend id
              else if op == "parkRecv" then .parkRecv id
              else .cancelNode id
            pure ({ st with steps := st.steps + 1 }, some mo)
        | _ => throw s!"line {lineNo}: {op} expects one node id"
      else if op == "attachNode" then
        match args with
        | [idTok, wTok] =>
            let id ← parseNodeId lineNo "node id" idTok
            if !(st.nodes.any (fun x => x == id)) then
              throw s!"line {lineNo}: missing node handle {id}"
            let w ← parseScalarId lineNo "waiter id" wTok
            pure ({ st with steps := st.steps + 1 }, some (.attachNode id w))
        | _ => throw s!"line {lineNo}: attachNode expects one node id and one waiter id"
      else if op == "send" then
        match args with
        | [pTok, cTok, nTok] =>
            let p ← parseScalarId lineNo "payload id" pTok
            let c ← parseScalarId lineNo "credit id" cTok
            let n ← parseScalarId lineNo "notice id" nTok
            pure ({ st with steps := st.steps + 1 }, some (.send p c n))
        | _ => throw s!"line {lineNo}: send expects payload, credit and notice ids"
      else if op == "recv" then
        match args with
        | [wTok] =>
            let w ← parseScalarId lineNo "waiter id" wTok
            pure ({ st with steps := st.steps + 1 }, some (.recv w))
        | _ => throw s!"line {lineNo}: recv expects one waiter id"
      else if op == "close" then
        match args with
        | [nTok] =>
            let n ← parseScalarId lineNo "notice id" nTok
            pure ({ st with steps := st.steps + 1 }, some (.close n))
        | _ => throw s!"line {lineNo}: close expects one notice id"
      else if op == "destroyChan" || op == "readySend" || op == "readyRecv" then
        match args with
        | [] =>
            let mo : MOp :=
              if op == "destroyChan" then .destroyChan
              else if op == "readySend" then .readySend
              else .readyRecv
            pure ({ st with steps := st.steps + 1 }, some mo)
        | _ => throw s!"line {lineNo}: {op} takes no arguments"
      else
        throw s!"line {lineNo}: unknown op '{op}'"

private def parseScriptLines (st : ParseState) (lineNo : Nat) :
    List String → Except String (List MOp)
  | [] => .ok []
  | line :: rest =>
      let trimmed := line.trimAscii.toString
      if trimmed.isEmpty then
        parseScriptLines st (lineNo + 1) rest
      else
        match trimmed.toList with
        | '#' :: _ => parseScriptLines st (lineNo + 1) rest
        | _ =>
            let toks := tokenizeLine trimmed
            match parseOp st lineNo toks with
            | .error e => .error e
            | .ok (st', none) => parseScriptLines st' (lineNo + 1) rest
            | .ok (st', some mo) =>
                match parseScriptLines st' (lineNo + 1) rest with
                | .error e => .error e
                | .ok ops => .ok (mo :: ops)

private def parseScript (script : String) : Except String (List MOp) :=
  match parseScriptLines { newSeen := false, newOk := false, nodes := [], steps := 0 } 1
      (script.splitOn "\n") with
  | .error e => .error e
  | .ok [] => .error "empty script"
  | .ok ops => .ok ops

-- ---------------------------------------------------------------------------------------------------
-- Observable projection and model execution
-- ---------------------------------------------------------------------------------------------------

private structure ChanView where
  capLow : Nat
  capUnbounded : Nat
  ringCap : Nat
  size : Nat
  head : Nat
  tail : Nat
  closed : Nat
  destroyed : Nat
  senders : Nat
  receivers : Nat
  buffer : List Nat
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
  chan : Option ChanView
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

private def renderChan (c : CChanState) : ChanView :=
  { capLow := c.capLow
    capUnbounded := if c.capUnbounded then 1 else 0
    ringCap := c.ringCap
    size := c.size
    head := c.head
    tail := c.tail
    closed := if c.closed then 1 else 0
    destroyed := if c.destroyed then 1 else 0
    senders := c.senders.nodes.length
    receivers := c.receivers.nodes.length
    buffer := (cBufferPayloads c).map (fun p => p.val) }

private def renderNode (c : CChanState) (n : CNode) : NodeView :=
  { id := n.id.val
    state := nodeStateName n.state
    waiter := match n.waiter with
      | some d => some d.waiter.val
      | none => none
    linked := n.linked
    listKind :=
      if c.senders.nodes.any (fun x => x == n.id) then 1
      else if c.receivers.nodes.any (fun x => x == n.id) then 2
      else 0 }

private def renderNodes (c : CChanState) : List NodeView :=
  sortNodes (c.nodes.map (renderNode c))

private def finishIfWake (c : CChanState) : CChanState :=
  if c.wakeKind.isSome then (cChanFinishWake c).state else c

private def baseStep (stepNo : Nat) (op outcome : String) (c : Option CChanState)
    (value : Option Nat) (wakes : List Nat) : StepView :=
  { step := stepNo
    op := op
    outcome := outcome
    value := value
    wakes := wakes
    chan := c.map renderChan
    nodes := match c with
      | none => []
      | some s => renderNodes s }

private def execOp (st : Option CChanState) (stepNo : Nat) (op : MOp) :
    Except String (Option CChanState × StepView) := do
  match op with
  | .new cap =>
      match st with
      | some _ => throw "internal: duplicate new"
      | none =>
          match cChanNew cap with
          | none =>
              pure (none, baseStep stepNo "new" "err" none none [])
          | some c =>
              pure (some c, baseStep stepNo "new" "ok" (some c) none [])
  | .newNode id =>
      let some c := st | throw "internal: operation without channel"
      match cChanNodeNew c (NodeId.mk id) with
      | none => throw s!"model: duplicate node id {id}"
      | some c' =>
          pure (some c', baseStep stepNo "newNode" "ok" (some c') none [])
  | .destroyNode id =>
      let some c := st | throw "internal: operation without channel"
      let c' := cChanNodeDestroy c (NodeId.mk id)
      pure (some c', baseStep stepNo "destroyNode" "ok" (some c') none [])
  | .destroyChan =>
      let some c := st | throw "internal: operation without channel"
      let c' := cChanDestroy c
      pure (some c', baseStep stepNo "destroyChan" "ok" (some c') none [])
  | .send p cr n =>
      let some c := st | throw "internal: operation without channel"
      let r := cChanTrySend c (PayloadId.mk p) (CreditId.mk cr) (NoticeId.mk n)
      let outcome := match r.outcome with
        | .closed => "closed"
        | .full => "full"
        | .sent => "sent"
      let wakes := sortNats (r.wakes.map (fun d => d.waiter.val))
      let c' := finishIfWake r.state
      pure (some c', baseStep stepNo "send" outcome (some c') none wakes)
  | .recv w =>
      let some c := st | throw "internal: operation without channel"
      let r := cChanTryRecv c (WaiterId.mk w)
      let outcome := match r.outcome with
        | .value _ => "value"
        | .empty => "empty"
        | .closed => "closed"
      let value := match r.outcome with
        | .value p => some p.val
        | _ => none
      let wakes := sortNats (r.wakes.map (fun d => d.waiter.val))
      let c' := finishIfWake r.state
      pure (some c', baseStep stepNo "recv" outcome (some c') value wakes)
  | .close n =>
      let some c := st | throw "internal: operation without channel"
      let r := cChanClose c (NoticeId.mk n)
      let wakes := sortNats (r.wakes.map (fun d => d.waiter.val))
      let c' := finishIfWake r.state
      pure (some c', baseStep stepNo "close" "ok" (some c') none wakes)
  | .readySend =>
      let some c := st | throw "internal: operation without channel"
      let code :=
        if c.closed || c.destroyed then 1
        else if !c.capUnbounded && c.size >= c.capLow then 0
        else 2
      pure (some c, baseStep stepNo "readySend" (toString code) (some c) none [])
  | .readyRecv =>
      let some c := st | throw "internal: operation without channel"
      let code :=
        if c.size > 0 then 2
        else if c.closed || c.destroyed then 1
        else 0
      pure (some c, baseStep stepNo "readyRecv" (toString code) (some c) none [])
  | .parkSend id =>
      let some c := st | throw "internal: operation without channel"
      let r := cChanParkSend c (NodeId.mk id)
      let outcome := match r.outcome with
        | .parked => "parked"
        | .closed => "closed"
        | .destroyed => "refused"
        | .badNode => "refused"
      pure (some r.state, baseStep stepNo "parkSend" outcome (some r.state) none [])
  | .parkRecv id =>
      let some c := st | throw "internal: operation without channel"
      let r := cChanParkRecv c (NodeId.mk id)
      let outcome := match r.outcome with
        | .parked => "parked"
        | .closed => "closed"
        | .destroyed => "refused"
        | .badNode => "refused"
      pure (some r.state, baseStep stepNo "parkRecv" outcome (some r.state) none [])
  | .attachNode id w =>
      let some c := st | throw "internal: operation without channel"
      let desc : CWaitDesc :=
        { waiter := WaiterId.mk w, owner := none, generation := Generation.mk 0, policy := .strict }
      let r := cChanAttach c (NodeId.mk id) desc
      let outcome := if r.stored then "stored" else "dropped"
      pure (some r.state, baseStep stepNo "attachNode" outcome (some r.state) none [])
  | .cancelNode id =>
      let some c := st | throw "internal: operation without channel"
      let r := cChanCancel c (NodeId.mk id)
      let outcome := match r.returned with
        | none => "none"
        | some d => toString d.waiter.val
      pure (some r.state, baseStep stepNo "cancelNode" outcome (some r.state) none [])

private def runModelOps : Option CChanState → Nat → List MOp → Except String (List StepView)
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

private def parseNatField (label s : String) : Except String Nat :=
  match parseNatBounded maxU64 s with
  | .error e => .error s!"{label}: {e}"
  | .ok n => .ok n

private def parseNatList (label s : String) : Except String (List Nat) :=
  if s == "-" then pure []
  else
    let rec go : List String → Except String (List Nat)
      | [] => pure []
      | x :: xs =>
          match parseNatBounded maxU64 x with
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

private def parseChanField (s : String) : Except String (Option ChanView) := do
  if s == "-" then
    pure none
  else
    match s.splitOn ":" with
    | [a, b, c, d, e, f, g, h, i, j, k] =>
        let capLow ← parseNatField "chan.capLow" a
        let capUnbounded ← parseNatField "chan.capUnbounded" b
        let ringCap ← parseNatField "chan.ringCap" c
        let size ← parseNatField "chan.size" d
        let head ← parseNatField "chan.head" e
        let tail ← parseNatField "chan.tail" f
        let closed ← parseNatField "chan.closed" g
        let destroyed ← parseNatField "chan.destroyed" h
        let senders ← parseNatField "chan.senders" i
        let receivers ← parseNatField "chan.receivers" j
        let buffer ← parseNatList "chan.buffer" k
        pure (some { capLow, capUnbounded, ringCap, size, head, tail, closed, destroyed,
                     senders, receivers, buffer })
    | _ => throw s!"chan: expected 11 colon-separated fields in '{s}'"

private def parseNodeEntry (part : String) : Except String NodeView := do
  match part.splitOn "@" with
  | [idS, rest] =>
      let id ← parseNatField "node.id" idS
      match rest.splitOn ":" with
      | [state, waiterS, linkedS, listS] =>
          if !(state == "preparing" || state == "parked" || state == "taken" ||
               state == "cancelled" || state == "done") then
            throw s!"node.state: unknown state '{state}'"
          let waiter ←
            if waiterS == "none" then pure none
            else
              match parseNatBounded maxU64 waiterS with
              | .error e => throw s!"node.waiter: {e}"
              | .ok n => pure (some n)
          let linked ← parseNatBounded 1 linkedS
          let listKind ← parseNatBounded 3 listS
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
      | [pStep, pOp, pOut, pVal, pWakes, pChan, pNodes] =>
          let stepS ← kv "step" pStep
          let opS ← kv "op" pOp
          let outS ← kv "outcome" pOut
          let valS ← kv "value" pVal
          let wakesS ← kv "wakes" pWakes
          let chanS ← kv "chan" pChan
          let nodesS ← kv "nodes" pNodes
          let step ← parseNatField "step" stepS
          if opS.isEmpty then throw s!"line {lineNo}: empty op"
          if outS.isEmpty then throw s!"line {lineNo}: empty outcome"
          let value ←
            if valS == "-" then pure none
            else
              match parseNatBounded maxU64 valS with
              | .error e => throw s!"value: {e}"
              | .ok n => pure (some n)
          let wakes ← parseNatList "wakes" wakesS
          if !isSortedNats wakes then throw s!"line {lineNo}: wakes not sorted"
          let chan ← parseChanField chanS
          let nodes ← parseNodesField nodesS
          pure { step, op := opS, outcome := outS, value, wakes, chan, nodes }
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

private def renderBufferView (c : ChanView) : String := joinComma c.buffer

private def eqFieldS (step : Nat) (field cv mv : String) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={cv} model={mv}"

private def eqFieldN (step : Nat) (field : String) (cv mv : Nat) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={cv} model={mv}"

private def eqFieldL (step : Nat) (field : String) (cv mv : List Nat) : Except String Unit :=
  if cv == mv then pure () else throw s!"step={step} field={field} c={joinComma cv} model={joinComma mv}"

private def compareChan (step : Nat) : Option ChanView → Option ChanView → Except String Unit
  | none, none => pure ()
  | some c, some m => do
      eqFieldN step "chan.capLow" c.capLow m.capLow
      eqFieldN step "chan.capUnbounded" c.capUnbounded m.capUnbounded
      eqFieldN step "chan.ringCap" c.ringCap m.ringCap
      eqFieldN step "chan.size" c.size m.size
      eqFieldN step "chan.head" c.head m.head
      eqFieldN step "chan.tail" c.tail m.tail
      eqFieldN step "chan.closed" c.closed m.closed
      eqFieldN step "chan.destroyed" c.destroyed m.destroyed
      eqFieldN step "chan.senders" c.senders m.senders
      eqFieldN step "chan.receivers" c.receivers m.receivers
      eqFieldS step "chan.buffer" (renderBufferView c) (renderBufferView m)
  | some c, none => throw s!"step={step} field=chan c={c.capLow}:{c.capUnbounded}:{c.ringCap}:{c.size}:{c.head}:{c.tail}:{c.closed}:{c.destroyed}:{c.senders}:{c.receivers}:{renderBufferView c} model=-"
  | none, some m => throw s!"step={step} field=chan c=- model={m.capLow}:{m.capUnbounded}:{m.ringCap}:{m.size}:{m.head}:{m.tail}:{m.closed}:{m.destroyed}:{m.senders}:{m.receivers}:{renderBufferView m}"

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
  compareChan cs.step cs.chan ms.chan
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
    let cText ← c265TraceScript script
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
        IO.eprintln s!"c265: differential mismatch case={name}: {diag}"
        return 1
    | .setup msg =>
        IO.eprintln s!"c265: setup failure case={name}: {msg}"
        return 2
  IO.println s!"batch|role=differential|scripts={cases.length}|steps={total}|mismatches=0|done=1"
  pure 0

private def rangeNat : Nat → List Nat
  | 0 => []
  | n + 1 => rangeNat n ++ [n]

private def maxWidthBoundsScript : String :=
  let scalarMax := "9223372036854775807"
  let nodeIds := rangeNat 16
  let newNodeLines := nodeIds.map fun i => s!"newNode {i}"
  let attachLines := nodeIds.map fun i => s!"attachNode {i} {scalarMax}"
  let sendLine (i : Nat) : String :=
    s!"send {scalarMax} {i + 1} {1000 + i}"
  let fillLines := (rangeNat 128).map sendLine
  let fullLines := (rangeNat 351).map fun j => sendLine (128 + j)
  scriptOf (["new 128"] ++ newNodeLines ++ attachLines ++ fillLines ++ fullLines)

private def cct1Scripts : List (String × String) :=
  [ ("new-zero", scriptOf [ "new 0" ])
  , ("cap1-fifo-close", scriptOf
      [ "new 1", "readySend", "readyRecv", "send 1 1 1", "readySend", "send 2 2 2"
      , "recv 101", "readyRecv", "recv 102", "recv 103", "close 2", "readySend"
      , "recv 104", "send 3 3 3", "readyRecv", "close 4", "destroyChan", "destroyChan" ])
  , ("cap2-wrap", scriptOf
      [ "new 2", "send 1 1 1", "send 2 2 2", "send 3 3 3", "recv 101", "send 4 4 4"
      , "recv 102", "recv 103", "send 5 5 5", "send 6 6 6", "send 7 7 7"
      , "recv 104", "recv 105", "destroyChan" ])
  , ("cap5-fifo", scriptOf
      [ "new 5", "readySend", "readyRecv", "send 1 1 1", "send 2 2 2", "send 3 3 3"
      , "send 4 4 4", "send 5 5 5", "readySend", "send 6 6 6", "recv 101", "recv 102"
      , "recv 103", "recv 104", "recv 105", "readyRecv", "recv 106" ])
  , ("cap12-growth", scriptOf
      [ "new 12", "send 1 1 1", "send 2 2 2", "send 3 3 3", "send 4 4 4", "send 5 5 5"
      , "send 6 6 6", "send 7 7 7", "send 8 8 8", "send 9 9 9", "send 10 10 10"
      , "send 11 11 11", "send 12 12 12", "readySend", "send 13 13 13", "readyRecv"
      , "recv 101", "recv 102", "recv 103", "recv 104", "recv 105", "recv 106"
      , "recv 107", "recv 108", "recv 109", "recv 110", "recv 111", "recv 112"
      , "readyRecv", "recv 113" ])
  , ("unbounded-growth", scriptOf
      [ "new unbounded", "send 1 1 1", "send 2 2 2", "send 3 3 3", "send 4 4 4"
      , "send 5 5 5", "send 6 6 6", "send 7 7 7", "send 8 8 8", "send 9 9 9"
      , "recv 101", "send 10 10 10", "recv 102", "recv 103", "recv 104", "recv 105"
      , "recv 106", "recv 107", "recv 108", "recv 109", "recv 110", "readyRecv" ])
  , ("destroy-buffered", scriptOf
      [ "new 3", "newNode 3", "attachNode 3 33", "send 1 1 1", "send 2 2 2"
      , "close 2", "recv 101", "destroyChan", "destroyChan" ])
  , ("max-width-bounds", maxWidthBoundsScript)
  ]

private def cct2Scripts : List (String × String) :=
  [ ("node-lifecycle-cancel", scriptOf
      [ "new 2", "newNode 2", "newNode 0", "attachNode 2 100", "attachNode 2 101"
      , "attachNode 0 200", "parkRecv 0", "parkRecv 0", "cancelNode 0", "cancelNode 0"
      , "parkSend 0", "destroyNode 0", "destroyNode 0", "cancelNode 0", "cancelNode 2"
      , "destroyNode 2" ])
  , ("attach-park-close-refusals", scriptOf
      [ "new 1", "newNode 1", "newNode 2", "attachNode 1 11", "attachNode 2 22"
      , "parkRecv 1", "parkSend 2", "attachNode 1 12", "readySend", "readyRecv"
      , "close 5", "readySend", "readyRecv", "parkSend 2", "parkRecv 1"
      , "cancelNode 1", "cancelNode 2", "destroyChan", "parkRecv 2", "parkSend 2" ])
  , ("send-wake-multiple-receivers", scriptOf
      [ "new 1", "newNode 0", "newNode 1", "newNode 2", "attachNode 0 10"
      , "attachNode 1 20", "attachNode 2 30", "parkRecv 0", "parkRecv 1", "parkRecv 2"
      , "readySend", "send 7 1 1", "readyRecv", "recv 50", "readySend" ])
  , ("recv-wake-multiple-senders", scriptOf
      [ "new 1", "newNode 0", "newNode 1", "newNode 2", "attachNode 0 40"
      , "attachNode 1 50", "attachNode 2 60", "parkSend 0", "parkSend 1", "parkSend 2"
      , "readySend", "readyRecv", "send 8 1 1", "readyRecv", "recv 70", "readySend" ])
  , ("close-multi-both-lists", scriptOf
      [ "new 2", "newNode 0", "newNode 1", "newNode 2", "newNode 3"
      , "attachNode 0 10", "attachNode 1 20", "attachNode 2 30", "attachNode 3 40"
      , "parkSend 0", "parkSend 1", "parkRecv 2", "parkRecv 3", "close 5", "close 6" ])
  , ("node-destroy-phases", scriptOf
      [ "new 1", "newNode 0", "newNode 1", "newNode 2", "newNode 3"
      , "attachNode 0 10", "parkSend 0", "destroyNode 0", "attachNode 1 11"
      , "parkRecv 1", "cancelNode 1", "destroyNode 1", "attachNode 2 12"
      , "cancelNode 2", "attachNode 2 13", "destroyNode 2", "attachNode 3 14"
      , "destroyNode 3", "destroyNode 3" ])
  ]

-- ---------------------------------------------------------------------------------------------------
-- Bounded deterministic generated schedules
-- ---------------------------------------------------------------------------------------------------

private def channelAlphabet (pos : Nat) : List String :=
  [ s!"send {100 + pos} {200 + pos} {300 + pos}"
  , s!"recv {400 + pos}"
  , s!"close {300 + pos}"
  , "readySend"
  , "readyRecv" ]

private def nodeAlphabet (pos : Nat) : List String :=
  [ s!"attachNode 0 {500 + pos}"
  , "parkSend 0"
  , "parkRecv 0"
  , "cancelNode 0"
  , "destroyNode 0" ]

private def sequencesOfLen (alphabetAt : Nat → List String) (pos len : Nat) : List (List String) :=
  match len with
  | 0 => [[]]
  | len' + 1 =>
      (alphabetAt pos).flatMap (fun op =>
        (sequencesOfLen alphabetAt (pos + 1) len').map (fun rest => op :: rest))

private def exhaustiveChannelScripts : List String :=
  [1, 2].flatMap fun cap =>
    ([1, 2, 3].flatMap fun len =>
      (sequencesOfLen channelAlphabet 0 len).map fun seq =>
        scriptOf (s!"new {cap}" :: seq))

private def exhaustiveNodeScripts : List String :=
  [1, 2].flatMap fun cap =>
    [1, 2].flatMap fun nNodes =>
      let prelude := s!"new {cap}" :: ((rangeNat nNodes).map fun i => s!"newNode {i}")
      ([1, 2].flatMap fun len =>
        (sequencesOfLen nodeAlphabet 0 len).map fun seq =>
          scriptOf (prelude ++ seq))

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
      let p := 100000 + idx * 1000 + j
      let cr := 200000 + idx * 1000 + j
      let nt := 300000 + idx * 1000 + j
      let w := 400000 + idx * 1000 + j
      let op :=
        if nNodes == 0 then
          match k % 5 with
          | 0 => s!"send {p} {cr} {nt}"
          | 1 => s!"recv {w}"
          | 2 => s!"close {nt}"
          | 3 => "readySend"
          | _ => "readyRecv"
        else
          let node := (k / 11) % nNodes
          match k % 11 with
          | 0 => s!"send {p} {cr} {nt}"
          | 1 => s!"recv {w}"
          | 2 => s!"close {nt}"
          | 3 => "readySend"
          | 4 => "readyRecv"
          | 5 => s!"parkSend {node}"
          | 6 => s!"parkRecv {node}"
          | 7 => s!"attachNode {node} {w}"
          | 8 => s!"cancelNode {node}"
          | 9 => s!"destroyNode {node}"
          | _ => "destroyChan"
      op :: genSeededOps idx nNodes (j + 1) rem g'

private def genSeededSchedule (seed : UInt64) (idx : Nat) : String :=
  let g0 : Gen := { s := seed * 6364136223846793005 + UInt64.ofNat (idx + 1) }
  let (r0, g1) := g0.next
  let cap := pick [1, 2, 5, 12] (r0.toNat % 4)
  let (r1, g2) := g1.next
  let nNodes := r1.toNat % 3
  let (r2, g3) := g2.next
  let len := 1 + (r2.toNat % 12)
  let prelude := ("new " ++ toString cap) ::
    ((rangeNat nNodes).map fun i => s!"newNode {i}")
  let ops := genSeededOps idx nNodes 0 len g3
  scriptOf (prelude ++ ops)

private def seededScripts : List String :=
  [1, 265, 4242].flatMap fun seed =>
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
        IO.eprintln s!"c265: differential mismatch case={caseName} schedule={count + 1}: {diag}"
        return (count, totalSteps, 1)
    | .setup msg =>
        IO.eprintln s!"c265: setup failure case={caseName} schedule={count + 1}: {msg}"
        return (count, totalSteps, 2)
  IO.println s!"trace|role=differential|case={caseName}|schedules={count}|steps={totalSteps}|mismatches=0|done=1"
  pure (count, totalSteps, 0)

private def runCCT3 : IO UInt32 := do
  let (c1, s1, rc1) ← runBatch "exhaustive-channel" exhaustiveChannelScripts
  if rc1 != 0 then return rc1
  let (c2, s2, rc2) ← runBatch "exhaustive-node" exhaustiveNodeScripts
  if rc2 != 0 then return rc2
  let (c3, s3, rc3) ← runBatch "generated-seeded" seededScripts
  if rc3 != 0 then return rc3
  IO.println s!"batch|role=differential|schedules={c1 + c2 + c3}|steps={s1 + s2 + s3}|mismatches=0|done=1"
  pure 0

-- ---------------------------------------------------------------------------------------------------
-- Comparator mutation and negative controls
-- ---------------------------------------------------------------------------------------------------

private def getPair (script : String) : IO (Except String (List StepView × List StepView)) := do
  try
    let cText ← c265TraceScript script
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

private def mapChanOf (f : ChanView → ChanView) (s : StepView) : StepView :=
  match s.chan with
  | some c => { s with chan := some (f c) }
  | none => s

private def mapNodeOf (id : Nat) (f : NodeView → NodeView) (s : StepView) : StepView :=
  { s with nodes := s.nodes.map fun n => if n.id == id then f n else n }

private def dropLastStep : List StepView → List StepView
  | [] => []
  | [_] => []
  | s :: rest => s :: dropLastStep rest

private def mutationBaseScript : String := scriptOf
  [ "new 4", "newNode 2", "newNode 0", "attachNode 2 100", "attachNode 0 200"
  , "parkRecv 0", "send 7 1 1", "send 8 2 2", "readySend", "readyRecv"
  , "recv 9", "close 2", "readySend", "destroyChan", "destroyChan" ]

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
      IO.eprintln s!"c265: {e}"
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
      IO.eprintln s!"c265: trace parser control {name} was accepted"
      pure 1

private def runCCT4 : IO UInt32 := do
  let basePair ← getPair mutationBaseScript
  match basePair with
  | .error e =>
      IO.eprintln s!"c265: CCT4 setup failure: {e}"
      return 2
  | .ok (cSteps, mSteps) =>
      match compareTraces cSteps mSteps with
      | .error e =>
          IO.eprintln s!"c265: affirmative control pair rejected: {e}"
          return 1
      | .ok _ =>
          IO.println s!"ctl|role=positive-control|case=valid-pair|accepted=1|steps={cSteps.length}|done=1"
          let mutationCases : List (String × Nat × String × List StepView) :=
            [ ("outcome", 7, "outcome",
                mutStep cSteps 7 (fun s => { s with outcome := "full" }))
            , ("wakes-id", 7, "wakes",
                mutStep cSteps 7 (fun s => { s with wakes := [201] }))
            , ("wakes-multiplicity", 7, "wakes",
                mutStep cSteps 7 (fun s => { s with wakes := [200, 200] }))
            , ("wakes-missing", 7, "wakes",
                mutStep cSteps 7 (fun s => { s with wakes := [] }))
            , ("value", 11, "value",
                mutStep cSteps 11 (fun s => { s with value := some 8 }))
            , ("buffer-order", 8, "chan.buffer",
                mutStep cSteps 8 (mapChanOf (fun c => { c with buffer := [8, 7] })))
            , ("buffer-count", 8, "chan.buffer",
                mutStep cSteps 8 (mapChanOf (fun c => { c with buffer := [7] })))
            , ("geometry-size", 8, "chan.size",
                mutStep cSteps 8 (mapChanOf (fun c => { c with size := c.size + 1 })))
            , ("geometry-head", 11, "chan.head",
                mutStep cSteps 11 (mapChanOf (fun c => { c with head := c.head + 1 })))
            , ("geometry-tail", 8, "chan.tail",
                mutStep cSteps 8 (mapChanOf (fun c => { c with tail := c.tail + 1 })))
            , ("geometry-ring-cap", 8, "chan.ringCap",
                mutStep cSteps 8 (mapChanOf (fun c => { c with ringCap := c.ringCap + 1 })))
            , ("closed", 12, "chan.closed",
                mutStep cSteps 12 (mapChanOf (fun c => { c with closed := 0 })))
            , ("destroyed", 14, "chan.destroyed",
                mutStep cSteps 14 (mapChanOf (fun c => { c with destroyed := 0 })))
            , ("node-state", 6, "node.0.state",
                mutStep cSteps 6 (mapNodeOf 0 (fun n => { n with state := "preparing" })))
            , ("node-waiter", 4, "node.2.waiter",
                mutStep cSteps 4 (mapNodeOf 2 (fun n => { n with waiter := some 101 })))
            , ("node-linked", 6, "node.0.linked",
                mutStep cSteps 6 (mapNodeOf 0 (fun n => { n with linked := false })))
            , ("node-list-kind", 6, "node.0.listKind",
                mutStep cSteps 6 (mapNodeOf 0 (fun n => { n with listKind := 0 })))
            ]
          for (name, step, field, mutated) in mutationCases do
            let rc ← recordMutation name step field mSteps mutated
            if rc != 0 then return rc
          -- swapped traces between two schedules
          let otherPair ← getPair (scriptOf [ "new 1" ])
          match otherPair with
          | .error e =>
              IO.eprintln s!"c265: CCT4 swap schedule setup failure: {e}"
              return 2
          | .ok (otherC, otherM) =>
              let swappedA := compareTraces otherC mSteps
              let swappedB := compareTraces cSteps otherM
              match swappedA, swappedB with
              | .error diagA, .error diagB =>
                  if !(containsSub diagA "step=1 field=chan.capLow" &&
                       containsSub diagB "step=1 field=chan.capLow") then
                    IO.eprintln s!"c265: swapped trace diagnostics unexpected: '{diagA}' / '{diagB}'"
                    return 1
                  IO.println s!"ctl|role=mutation-control|case=swapped-traces|rejected=1|step=1|field=chan.capLow|done=1"
              | _, _ =>
                  IO.eprintln "c265: swapped trace pair was accepted"
                  return 1
          -- truncated trace (dropped last step)
          let truncated := dropLastStep cSteps
          match compareTraces truncated mSteps with
          | .error diag =>
              if !containsSub diag s!"step={mSteps.length} field=steps" then
                IO.eprintln s!"c265: truncated trace diagnostic unexpected: '{diag}'"
                return 1
              IO.println s!"ctl|role=trace-parser-control|case=truncated-steps|rejected=1|diagnostic={diag}|done=1"
          | .ok _ =>
              IO.eprintln "c265: truncated trace was accepted"
              return 1
          -- malformed/truncated trace line controls
          let rcT ← parserControl "truncated-line"
            "trace|step=1|op=new|outcome=ok|value=-|wakes=-|chan=4:0:4:0:0:0:0:0:0:0:-"
          if rcT != 0 then return rcT
          let rcM ← parserControl "malformed-line"
            "trace|step=x|op=new|outcome=ok|value=-|wakes=-|chan=-|nodes=-"
          if rcM != 0 then return rcM
          IO.println s!"cct4|role=summary|mutations={mutationCases.length}|positive=1|swapped=1|truncated=1|parserControls=2|done=1"
          pure 0

-- ---------------------------------------------------------------------------------------------------
-- Driver/parser setup control mode
-- ---------------------------------------------------------------------------------------------------

private def parseControlMode (label path : String) : IO UInt32 := do
  let script ← IO.FS.readFile path
  let res : Except String (List StepView) ←
    try
      let _cText ← c265TraceScript script
      match modelTrace script with
      | .error e => pure (.error e)
      | .ok steps => pure (.ok steps)
    catch e =>
      pure (.error (ioErrText e))
  match res with
  | .error e =>
      IO.println s!"parse|role=driver-parser|case={label}|accepted=0|status=2|diagnostic={e}|done=1"
      IO.eprintln s!"c265 parse control {label}: {e}"
      return 2
  | .ok steps =>
      IO.println s!"parse|role=driver-parser|case={label}|accepted=1|steps={steps.length}|done=1"
      pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["CCT1"] => runScriptList cct1Scripts
  | ["CCT2"] => runScriptList cct2Scripts
  | ["CCT3"] => runCCT3
  | ["CCT4"] => runCCT4
  | ["parse", label, path] => parseControlMode label path
  | _ =>
      IO.eprintln "usage: C265Harness CCT1|CCT2|CCT3|CCT4|parse <case> <script-path>"
      pure 2

end C265Harness

public def main (args : List String) : IO UInt32 := C265Harness.main args
HARNESS_LEAN
}

build_harness() {
  [[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
  [[ -f leanin-core/c/sync_core.c ]] || setup_error "leanin-core/c/sync_core.c is absent"
  [[ -f leanin-core-proofs/C/sync-core-channel-trace-driver.c ]] ||
    setup_error "leanin-core-proofs/C/sync-core-channel-trace-driver.c is absent"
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
    -o "$tmp/driver.o" leanin-core-proofs/C/sync-core-channel-trace-driver.c >"$tmp/driver-compile.log" 2>&1 ||
    setup_error "the channel trace driver did not compile" "$(tail -n 30 "$tmp/driver-compile.log")"
  [ -s "$tmp/driver.o" ] || setup_error "the channel trace driver object is empty"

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
    lake env lean --root="$tmp" -c "$tmp/C265Harness.c" "$tmp/C265Harness.lean") \
    >"$tmp/harness-lean.log" 2>&1 ||
    setup_error "the temporary Lean harness did not compile" "$(tail -n 30 "$tmp/harness-lean.log")"
  [ -s "$tmp/C265Harness.c" ] || setup_error "the temporary Lean harness produced no C output"

  timeout 300 "${CC:-cc}" -c -O2 -fPIC -I"$inc" \
    -o "$tmp/C265Harness.o" "$tmp/C265Harness.c" >"$tmp/harness-c-compile.log" 2>&1 ||
    setup_error "the harness C output did not compile" "$(tail -n 30 "$tmp/harness-c-compile.log")"

  timeout "$build_watchdog" lake env leanc -o "$tmp/c265harness" \
    "$tmp/C265Harness.o" "$tmp/RuntimeContract.o" "$tmp/SyncCoreConcrete.o" "$tmp/driver.o" "$tmp/sync_core_test.o" -pthread \
    >"$tmp/harness-link.log" 2>&1 ||
    setup_error "the temporary Lean harness did not link" "$(tail -n 30 "$tmp/harness-link.log")"
  [ -x "$tmp/c265harness" ] || setup_error "the temporary Lean harness executable is absent"
}

# =====================================================================================================
# CCT1 / CCT2 — scripted differential traces
# =====================================================================================================

run_cct1_or_cct2() {
  build_harness
  local out="$tmp/$scenario.out" err="$tmp/$scenario.err"
  run_harness_mode "$scenario" "$out" "$err"

  local -a case_names case_steps
  if [ "$scenario" = CCT1 ]; then
    case_names=(new-zero cap1-fifo-close cap2-wrap cap5-fifo cap12-growth unbounded-growth destroy-buffered max-width-bounds)
    case_steps=(1 18 14 17 30 22 9 512)
    local want_scripts=8 want_steps=623
  else
    case_names=(node-lifecycle-cancel attach-park-close-refusals send-wake-multiple-receivers
      recv-wake-multiple-senders close-multi-both-lists node-destroy-phases)
    case_steps=(16 20 15 16 15 19)
    local want_scripts=6 want_steps=101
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
  printf 'cct%s|role=summary|scripts=%s|steps=%s|mismatches=0|done=1\n' \
    "${scenario#CCT}" "$want_scripts" "$want_steps"
}

# =====================================================================================================
# CCT3 — bounded deterministic generated schedules
# =====================================================================================================

run_cct3() {
  build_harness
  local out="$tmp/CCT3.out" err="$tmp/CCT3.err"
  run_harness_mode CCT3 "$out" "$err"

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
  check_batch exhaustive-channel 310 1170
  check_batch exhaustive-node 120 520
  check_batch generated-seeded 96 810

  local rec
  rec="$(one_record "$out" "batch|role=differential|" "|schedules=526|" "CCT3 batch summary")"
  assert_field_eq "$rec" role differential
  assert_field_eq "$rec" schedules 526
  assert_field_eq "$rec" steps 2500
  assert_field_eq "$rec" mismatches 0
  assert_field_eq "$rec" done 1
  printf 'cct3|role=summary|batches=3|schedules=526|steps=2500|mismatches=0|done=1\n'
}

# =====================================================================================================
# CCT4 — comparator mutation and parser negative controls
# =====================================================================================================

run_cct4() {
  build_harness
  local out="$tmp/CCT4.out" err="$tmp/CCT4.err"
  run_harness_mode CCT4 "$out" "$err"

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
outcome 7 outcome
wakes-id 7 wakes
wakes-multiplicity 7 wakes
wakes-missing 7 wakes
value 11 value
buffer-order 8 chan.buffer
buffer-count 8 chan.buffer
geometry-size 8 chan.size
geometry-head 11 chan.head
geometry-tail 8 chan.tail
geometry-ring-cap 8 chan.ringCap
closed 12 chan.closed
destroyed 14 chan.destroyed
node-state 6 node.0.state
node-waiter 4 node.2.waiter
node-linked 6 node.0.linked
node-list-kind 6 node.0.listKind
swapped-traces 1 chan.capLow
MUTATIONS
  [ "$mut_count" -eq 18 ] || setup_error "expected 18 mutation controls, checked $mut_count"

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

  rec="$(one_record "$out" "cct4|role=summary|" "|positive=1|" "CCT4 summary")"
  assert_field_eq "$rec" mutations 17
  assert_field_eq "$rec" positive 1
  assert_field_eq "$rec" swapped 1
  assert_field_eq "$rec" truncated 1
  assert_field_eq "$rec" parserControls 2
  assert_field_eq "$rec" done 1

  local pdir="$tmp/parse"
  mkdir -p "$pdir" || setup_error "cannot create the parser control directory"
  printf 'new 2\nsend 1 1 1\nrecv 2\n' >"$pdir/valid"
  printf 'new 1\nbogus 1\n' >"$pdir/unknown-op"
  printf 'new 1\ndestroyNode 7\n' >"$pdir/missing-node"
  printf 'new 1\nnewNode 1\nnewNode 1\n' >"$pdir/duplicate-node"
  printf 'new 18446744073709551616\n' >"$pdir/capacity-overflow"
  printf 'new 1\nsend 9223372036854775808 1 1\n' >"$pdir/id-overflow"
  printf 'new 1\nsend 1 2\n' >"$pdir/malformed-line"

  local pout="$tmp/parse-positive.out" perr="$tmp/parse-positive.err" rc=0
  run_bounded "$watchdog" "$tmp/c265harness" parse valid "$pdir/valid" >"$pout" 2>"$perr" || rc=$?
  [ "$rc" -eq 0 ] || assertion_failed "valid script parse control exited $rc, expected 0" "$(cat "$pout" "$perr")"
  rec="$(one_record "$pout" "parse|role=driver-parser|" "|case=valid|" "valid parse positive control")"
  assert_field_eq "$rec" role driver-parser
  assert_field_eq "$rec" case valid
  assert_field_eq "$rec" accepted 1
  assert_field_eq "$rec" steps 3
  assert_field_eq "$rec" done 1

  local neg_names neg_diag
  while read -r neg_name want_diag; do
    pout="$tmp/parse-$neg_name.out"
    perr="$tmp/parse-$neg_name.err"
    rc=0
    run_bounded "$watchdog" "$tmp/c265harness" parse "$neg_name" "$pdir/$neg_name" >"$pout" 2>"$perr" || rc=$?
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
missing-node missing node handle
duplicate-node duplicate node id
capacity-overflow overflowing capacity
id-overflow overflowing payload id
malformed-line send expects
PARSE_NEG

  printf 'cct4|role=summary|positive=1|mutationControls=18|traceParserControls=3|driverNegativeControls=6|driverPositiveControl=1|done=1\n'
}

# =====================================================================================================
# CCT5 — documentation assumptions/limits detector with near-miss controls
# =====================================================================================================

declare -a doc_pages=(
  "tests/sync-core-channel-trace-contract.md"
  "docs/design/13-runtime-contract.md"
  "docs/proof-strategy.md"
  "docs/design/00-glossary.md"
  "docs/interface.md"
  "tests/lower-layer-contract.md"
)
declare -a doc_common_terms=(
  "issue #265"
  "empirical C-to-concrete-model"
  "not a C-source proof"
  "not a weak-memory proof"
  "not a refinement"
  "linearizability"
  "progress"
  "all eight obligations remain undischarged"
  "pthread_mutex_t"
  "NATIVE_SYNC_TEST"
  "single-threaded"
  "Lean C ABI"
  "scalar Lean Nat"
  "Linux x86_64"
  "semaphore or mutex model"
)
declare -a contract_extra_terms=(
  "CCT1"
  "CCT2"
  "CCT3"
  "CCT4"
  "CCT5"
  "CCT6"
  "Script grammar"
  "Canonical trace grammar"
  "sorted multiset"
  "np_sync_test_chan_buffer_at"
  "np_sync_test_node_waiter"
  "single-mutex"
  "park result"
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
    *"no C trace harness (separate issue #265)"*)
      printf 'stale-term: %s: no C trace harness (separate issue #265)\n' "$rel" >>"$log"
      failed=1
      ;;
    esac
    if [ "$rel" = "tests/sync-core-channel-trace-contract.md" ]; then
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
  local tree="$tmp/cct5-$name" log="$tmp/cct5-$name.log" norm regex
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
  local name="stale-claim-present" rel="docs/interface.md"
  local stale="no C trace harness (separate issue #265)"
  local tree="$tmp/cct5-$name" log="$tmp/cct5-$name.log" norm expect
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

run_cct5() {
  local log="$tmp/cct5-real.log"
  if ! detect_docs_tree "$repo_root" "$log"; then
    assertion_failed "documentation detector rejected the real owned pages" "$(cat "$log")"
  fi
  run_doc_negative c-source-proof "tests/sync-core-channel-trace-contract.md" \
    "not a C-source proof" "a C-source proof" \
    "missing-term: tests/sync-core-channel-trace-contract.md: not a C-source proof"
  run_doc_negative weak-memory-proof "tests/sync-core-channel-trace-contract.md" \
    "not a weak-memory proof" "a weak-memory proof" \
    "missing-term: tests/sync-core-channel-trace-contract.md: not a weak-memory proof"
  run_doc_negative discharged-obligations "tests/sync-core-channel-trace-contract.md" \
    "all eight obligations remain undischarged" "all eight obligations are discharged" \
    "missing-term: tests/sync-core-channel-trace-contract.md: all eight obligations remain undischarged"
  run_doc_negative removed-limits "docs/design/13-runtime-contract.md" \
    "empirical C-to-concrete-model" "empirical trace" \
    "missing-term: docs/design/13-runtime-contract.md: empirical C-to-concrete-model"
  run_doc_stale_claim_control
  printf 'cct5|role=summary|pages=6|commonTerms=%s|contractTerms=%s|negativeControls=5|done=1\n' \
    "${#doc_common_terms[@]}" "${#contract_extra_terms[@]}"
}

# =====================================================================================================
# CCT6 — test-only probe boundary and production archive symbols
# =====================================================================================================

run_cct6() {
  [[ -f leanin-core/c/sync_core.c ]] || setup_error "leanin-core/c/sync_core.c is absent"
  bounded_build lake build sync_core >"$tmp/cct6-build.log" 2>&1 ||
    setup_error "the production sync_core archive did not build" "$(tail -n 30 "$tmp/cct6-build.log")"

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
    -o "$tmp/cct6-test.o" leanin-core/c/sync_core.c >"$tmp/cct6-test-compile.log" 2>&1 ||
    setup_error "the test-native probe build did not compile" "$(tail -n 30 "$tmp/cct6-test-compile.log")"
  timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" \
    -o "$tmp/cct6-prod.o" leanin-core/c/sync_core.c >"$tmp/cct6-prod-compile.log" 2>&1 ||
    setup_error "the production probe-less build did not compile" "$(tail -n 30 "$tmp/cct6-prod-compile.log")"

  local test_syms prod_syms probe
  test_syms="$(nm --defined-only "$tmp/cct6-test.o" 2>/dev/null)" ||
    setup_error "nm could not read the test-native object"
  prod_syms="$(nm --defined-only "$tmp/cct6-prod.o" 2>/dev/null)" ||
    setup_error "nm could not read the production object"

  for probe in np_sync_test_chan_buffer_at np_sync_test_node_waiter np_sync_test_chan_size; do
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

  local prod_pp_test=0 test_pp_test=0 prod_pp_ctrl=0 test_pp_ctrl=0
  for probe in np_sync_test_chan_buffer_at np_sync_test_node_waiter; do
    local c0 c1
    c0="$(timeout 120 "${CC:-cc}" -E -P -I"$inc" leanin-core/c/sync_core.c 2>/dev/null | grep -cF -- "$probe" || true)"
    c1="$(timeout 120 "${CC:-cc}" -E -P -DNATIVE_SYNC_TEST -I"$inc" leanin-core/c/sync_core.c 2>/dev/null | grep -cF -- "$probe" || true)"
    [ "$c0" -eq 0 ] || assertion_failed "production preprocessor output exposes $probe ($c0 occurrences)"
    [ "$c1" -ge 1 ] || assertion_failed "test-native preprocessor output omits $probe"
    prod_pp_test=$((prod_pp_test + c0))
    test_pp_test=$((test_pp_test + c1))
  done
  prod_pp_ctrl="$(timeout 120 "${CC:-cc}" -E -P -I"$inc" leanin-core/c/sync_core.c 2>/dev/null | grep -cF 'np_sync_chan_new' || true)"
  test_pp_ctrl="$(timeout 120 "${CC:-cc}" -E -P -DNATIVE_SYNC_TEST -I"$inc" leanin-core/c/sync_core.c 2>/dev/null | grep -cF 'np_sync_chan_new' || true)"
  [ "$prod_pp_ctrl" -ge 1 ] && [ "$test_pp_ctrl" -ge 1 ] ||
    setup_error "preprocessor detector affirmative control failed for np_sync_chan_new"

  printf 'cct6|role=summary|object=sync_core.o|requiredSymbols=%s|missing=0|productionTestSymbols=%s|productionObjectTestSymbols=%s|testProbes=2|preprocessorProdTestSymbols=%s|preprocessorTestProbeMatches=%s|preprocessorControl=%s|done=1\n' \
    "${#required[@]}" "$prod_test_syms" "$prod_obj_test_syms" "$prod_pp_test" "$test_pp_test" "$prod_pp_ctrl"
}

case "$scenario" in
CCT1 | CCT2) run_cct1_or_cct2 ;;
CCT3) run_cct3 ;;
CCT4) run_cct4 ;;
CCT5) run_cct5 ;;
CCT6) run_cct6 ;;
esac

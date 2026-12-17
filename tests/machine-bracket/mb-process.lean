module

import Lean
import LeanIn.Net.Process

open Lean Elab Command

/-!
# Machine-bracket process probe (MB17)

Inspects the compiled environment of `LeanIn.Net.Process` for the bracket teardown wiring:

1. the generated compiled family for the private `async def reapMachine` (`reapMachine.St`,
   `reapMachine.step`, `reapMachine.run`, `reapMachine.runWithAbort`), bound to the declaration's
   private generated names, with no old CPS `reap` constant;
2. the dispatch of `withSpawn` and `withSpawnPinned`: each body references
   `LeanIn.Task.Async.finallyWith` and the generated `reapMachine.runWithAbort`, and references
   `LeanIn.Task.Async.«finally»` and a `reap` constant zero times.

The module system imports non-`@[expose]` definition bodies as axioms; the probe therefore loads the
compiled environment at `OLeanLevel.private` (which keeps definition bodies) and reads the constant
info from that environment. Nothing is executed.
-/

private def kindOf (ci : ConstantInfo) : String :=
  match ci with
  | .defnInfo _ => "defn"
  | .thmInfo _ => "thm"
  | .axiomInfo _ => "axiom"
  | .inductInfo _ => "induct"
  | .ctorInfo _ => "ctor"
  | .recInfo _ => "rec"
  | .opaqueInfo _ => "opaque"
  | .quotInfo _ => "quot"

private partial def countWhere (e : Expr) (p : Name → Bool) : Nat :=
  match e with
  | .const n _ => if p n then 1 else 0
  | .app f a => countWhere f p + countWhere a p
  | .lam _ t b _ => countWhere t p + countWhere b p
  | .forallE _ t b _ => countWhere t p + countWhere b p
  | .letE _ t v b _ => countWhere t p + countWhere v p + countWhere b p
  | .mdata _ b => countWhere b p
  | .proj _ _ s => countWhere s p
  | _ => 0

private def flatten (s : String) : String :=
  String.intercalate " " ((s.splitOn "\n").map (fun part => part.trimAscii.toString))

private partial def comps (n : Name) : List String :=
  match n with
  | .anonymous => []
  | .str p s => comps p ++ [s]
  | .num p k => comps p ++ [toString k]

private def lastComp? (n : Name) : Option String :=
  match n with
  | .str _ s => some s
  | .num _ k => some (toString k)
  | .anonymous => none

private def lastCompEq (n : Name) (s : String) : Bool :=
  match lastComp? n with
  | some x => x == s
  | none => false

private def endsWithComps (n : Name) (suffix : List String) : Bool :=
  let cs := comps n
  cs.length >= suffix.length && cs.drop (cs.length - suffix.length) == suffix

open Lean Elab Command in
#eval show CommandElabM Unit from do
  let env ← importModules #[{ module := `LeanIn.Net.Process }] {}
    (loadExts := false) (level := .private)
  let all := env.constants.toList
  let mut runWithAbortName? : Option Name := none
  for suffix in ["St", "step", "run", "runWithAbort"] do
    let found := all.filter (fun (n, _) => endsWithComps n ["reapMachine", suffix])
    if found.isEmpty then
      logInfo m!"mb-proc|family={suffix}|status=absent"
    else
      for (n, ci) in found do
        if suffix == "runWithAbort" && runWithAbortName?.isNone then
          runWithAbortName? := some n
        let vis := if Lean.isPrivateName n then "private" else "public"
        logInfo m!"mb-proc|family={suffix}|status=present|name={n}|visibility={vis}|kind={kindOf ci}"
        if suffix == "runWithAbort" then
          let ty ← liftTermElabM <| Lean.Meta.ppExpr ci.type
          logInfo m!"mb-proc-type|family=runWithAbort|type={flatten (toString ty)}"
  let reapMatches := all.filter (fun (n, _) => lastCompEq n "reap")
  if reapMatches.isEmpty then
    logInfo m!"mb-proc|legacy=reap|status=absent"
  else
    for (n, ci) in reapMatches do
      let vis := if Lean.isPrivateName n then "private" else "public"
      logInfo m!"mb-proc|legacy=reap|status=present|name={n}|visibility={vis}|kind={kindOf ci}"
  let subjects : List (String × Name) := [
    ("withSpawn", `LeanIn.Net.Process.withSpawn),
    ("withSpawnPinned", `LeanIn.Net.Process.withSpawnPinned)
  ]
  for (subject, full) in subjects do
    match env.find? full with
    | none => logInfo m!"mb-proc-ref|subject={subject}|status=absent"
    | some ci =>
        let body? : Option Expr :=
          match ci with
          | .defnInfo d => some d.value
          | _ => none
        let count (p : Name → Bool) : Nat :=
          match body? with
          | some e => countWhere e p
          | none => 0
        let finallyWith := count (fun n => n == `LeanIn.Task.Async.finallyWith)
        let reapRwa := count
          (fun n => match runWithAbortName? with | some t => n == t | none => false)
        let legacyFinally := count (fun n => n == `LeanIn.Task.Async.«finally»)
        let reap := count (fun n => lastCompEq n "reap")
        logInfo m!"mb-proc-ref|subject={subject}|status=present|finallyWith={toString finallyWith}|reapMachineRunWithAbort={toString reapRwa}|legacyFinally={toString legacyFinally}|reap={toString reap}"

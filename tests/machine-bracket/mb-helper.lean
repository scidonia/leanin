module

import Lean
import LeanIn

open Lean Elab Command

/-!
# Machine-bracket helper probe (MB2)

Inspects the compiled environment for the public compiler-support helpers and the task-layer
factoring relation: presence and visibility of `LeanIn.Async.finallyDirect`,
`LeanIn.Async.finallyEntry`, `LeanIn.Async.finallyEntryPinned` and
`LeanIn.Task.Async.finallyWith`; their declaration types; and whether the value of
`LeanIn.Task.Async.«finally»` references `LeanIn.Task.Async.finallyWith`.

The module system imports non-`@[expose]` definition bodies as axioms; the probe therefore loads the
compiled environment at `OLeanLevel.private` (which keeps definition bodies) and reads the constant
info from that environment. Nothing is executed.
-/

private partial def countConst (e : Expr) (target : Name) : Nat :=
  match e with
  | .const n _ => if n == target then 1 else 0
  | .app f a => countConst f target + countConst a target
  | .lam _ _ b _ => countConst b target
  | .forallE _ _ b _ => countConst b target
  | .letE _ _ v b _ => countConst v target + countConst b target
  | .mdata _ b => countConst b target
  | .proj _ _ s => countConst s target
  | _ => 0

private def flatten (s : String) : String :=
  String.intercalate " " ((s.splitOn "\n").map (fun part => part.trimAscii.toString))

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

open Lean Elab Command in
#eval show CommandElabM Unit from do
  let env ← importModules #[{ module := `LeanIn }] {} (loadExts := false) (level := .private)
  for name in
      [`LeanIn.Async.finallyDirect, `LeanIn.Async.finallyEntry,
       `LeanIn.Async.finallyEntryPinned, `LeanIn.Task.Async.finallyWith] do
    let s := name.toString
    match env.find? name with
    | none => logInfo m!"mb-helper|name={s}|status=absent"
    | some ci =>
        let vis := if Lean.isPrivateName name then "private" else "public"
        logInfo m!"mb-helper|name={s}|status=present|visibility={vis}|kind={kindOf ci}"
        let ty ← liftTermElabM <| Lean.Meta.ppExpr ci.type
        logInfo m!"mb-helper-type|name={s}|{flatten (toString ty)}"
  let finName : Name := `LeanIn.Task.Async.«finally»
  match env.find? finName with
  | none => logInfo m!"mb-helper|name=LeanIn.Task.Async.«finally»|status=absent"
  | some ci =>
      let vis := if Lean.isPrivateName finName then "private" else "public"
      let factoring :=
        match ci with
        | Lean.ConstantInfo.defnInfo d =>
            if countConst d.value `LeanIn.Task.Async.finallyWith > 0 then "finallyWith" else "none"
        | _ => "none"
      logInfo m!"mb-helper|name=LeanIn.Task.Async.«finally»|status=present|visibility={vis}|kind={kindOf ci}|factoring={factoring}"

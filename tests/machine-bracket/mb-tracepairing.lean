module

import Lean
import LeanIn.Test.TracePairing

open Lean Elab Command

/-!
# Machine-bracket trace-pairing probe (MB16)

Inspects the compiled environment of `LeanIn.Test.TracePairing` for the structure the finalizer shape is
built from:

1. the generated finalizer family for the compiled `async def shapeFinalizer`
   (`Shapes.shapeFinalizer.finally.St`, `.step`, `.run`), the compiled entry `Shapes.shapeFinalizer`
   with its `Task.EAsync` type, and the wiring of `Shapes.shapeFinalizer.runWithAbort` to
   `LeanIn.Async.finallyDirect` and the generated `finally.run`;
2. the absence of every constant in the module whose name has a `ShapeFinalizerMachine` component
   (the old hand-written stand-in);
3. the driver `runFinalizerCompiled`: its body references the compiled `Shapes.shapeFinalizer` entry
   and references `ShapeFinalizerMachine` zero times.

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

private def hasComp (n : Name) (s : String) : Bool :=
  (comps n).contains s

open Lean Elab Command in
#eval show CommandElabM Unit from do
  let env ← importModules #[{ module := `LeanIn.Test.TracePairing }] {}
    (loadExts := false) (level := .private)
  let entryName : Name := `LeanIn.Test.TracePairing.Shapes.shapeFinalizer
  let runWithAbortName : Name := `LeanIn.Test.TracePairing.Shapes.shapeFinalizer.runWithAbort
  let slots : List (String × Name) := [
    ("St", `LeanIn.Test.TracePairing.Shapes.shapeFinalizer.«finally».St),
    ("step", `LeanIn.Test.TracePairing.Shapes.shapeFinalizer.«finally».step),
    ("run", `LeanIn.Test.TracePairing.Shapes.shapeFinalizer.«finally».run),
    ("entry", entryName),
    ("runWithAbort", runWithAbortName)
  ]
  for (slot, full) in slots do
    match env.find? full with
    | none => logInfo m!"mb-tp|slot={slot}|status=absent"
    | some ci =>
        let vis := if Lean.isPrivateName full then "private" else "public"
        logInfo m!"mb-tp|slot={slot}|status=present|name={full}|visibility={vis}|kind={kindOf ci}"
  match env.find? entryName with
  | none => pure ()
  | some ci =>
      let ty ← liftTermElabM <| Lean.Meta.ppExpr ci.type
      logInfo m!"mb-tp-type|slot=entry|type={flatten (toString ty)}"
  let standinCount :=
    env.constants.toList.foldl
      (fun acc (n, _) => if hasComp n "ShapeFinalizerMachine" then acc + 1 else acc) 0
  logInfo m!"mb-tp-standin|component=ShapeFinalizerMachine|count={toString standinCount}"
  match env.constants.toList.find? (fun (n, _) => lastCompEq n "runFinalizerCompiled") with
  | none => logInfo m!"mb-tp-driver|driver=runFinalizerCompiled|status=absent"
  | some (_, ci) =>
      let body? : Option Expr :=
        match ci with
        | .defnInfo d => some d.value
        | _ => none
      let entryRefs :=
        match body? with
        | some e => countWhere e (fun n => n == entryName)
        | none => 0
      let standinRefs :=
        match body? with
        | some e => countWhere e (fun n => hasComp n "ShapeFinalizerMachine")
        | none => 0
      logInfo m!"mb-tp-driver|driver=runFinalizerCompiled|status=present|entryRefs={toString entryRefs}|standinRefs={toString standinRefs}"
  match env.find? runWithAbortName with
  | none => logInfo m!"mb-tp-wiring|slot=runWithAbort|status=absent"
  | some ci =>
      match ci with
      | .defnInfo d =>
          let finDirect := countWhere d.value (fun n => n == `LeanIn.Async.finallyDirect)
          let finRun := countWhere d.value
            (fun n => n == `LeanIn.Test.TracePairing.Shapes.shapeFinalizer.«finally».run)
          logInfo m!"mb-tp-wiring|slot=runWithAbort|status=present|finallyDirect={toString finDirect}|finallyRun={toString finRun}"
      | _ =>
          logInfo m!"mb-tp-wiring|slot=runWithAbort|status=present|finallyDirect=0|finallyRun=0"

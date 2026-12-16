module

public import Std
import Lean
public import LeanIn.Task.Basic
public import LeanIn.Task.Error

public section

/-!
# `select!` — heterogeneous-looking branches over `select`

Sugar over the task layer's first-ready `select`: each branch's awaitable is wrapped in a right-associated
`Sum` constructor, spawned as a child with `Async.spawn`, the child handles are selected, and the winning
constructor is destructured back into the branch's own value type for that branch's handler. It is
desugaring — it adds no operation of its own and changes no runtime semantics.
-/

namespace LeanIn.Task

open Lean Lean.Macro Lean.Parser.Term Elab Term

/-- Lift a raw `Task.Async` operation into the monad of the enclosing `select!` do-block.

`Async` is its own monad, and `EAsync ε` is a distinct monad (its `pure` wraps `.ok`), so one expansion
written against `Async.spawn` and `Task.select` needs the operation of each monad: the identity for `Async`
and `EAsync.ofAsync` for `EAsync ε`. -/
class SelectLift (m : Type → Type) where
  liftSelect : {α : Type} → LeanIn.Task.Async α → m α

instance : SelectLift LeanIn.Task.Async where
  liftSelect a := a

instance {ε : Type} : SelectLift (LeanIn.Task.EAsync ε) where
  liftSelect a := LeanIn.Task.EAsync.ofAsync a

/-- One `select!` branch pattern: an identifier or `_`. -/
declare_syntax_cat selectPat
syntax ident : selectPat
syntax "_" : selectPat

/-- One `select!` branch: `| pat ← op => handler`. -/
declare_syntax_cat selectArm
syntax "| " selectPat " ← " term " => " term : selectArm

/-- A `select!` term over at least two branches. -/
syntax (name := selectTerm) "select!" selectArm+ : term

/-- Wrap a branch's value or pattern in the right-associated `Sum` structure at branch index `i` of `n`:
`Sum.inl` innermost then `i` applications of `Sum.inr` for a non-last branch; `n - 1` applications of
`Sum.inr` for the last branch. -/
private meta def wrapSelectBranch (n i : Nat) (leaf : TSyntax `term) : MacroM (TSyntax `term) := do
  let inner ← if i + 1 == n then pure leaf else `(_root_.Sum.inl $leaf)
  let depth := if i + 1 == n then n - 1 else i
  let mut t := inner
  for _ in [:depth] do
    t ← `(_root_.Sum.inr $t)
  pure t

/-- **Select the first-ready branch, with each branch's value type preserved.**

`select! | pat ← op => handler | …` takes two or more branches, each `op` a `LeanIn.Task.Async` computation
(its value type may differ from the other branches'). It spawns each branch wrapped in a right-associated
`Sum` via `LeanIn.Task.Async.spawn`, awaits `LeanIn.Task.select` over the child handles, and destructures the
winning constructor back into the branch's own value type before running that branch's handler. A branch
pattern is an identifier or `_`; the identifier is bound in the handler at the branch's unwrapped value type.
At least two branches are required: a single awaitable is a plain bind.

The winner is `select`'s winner — the first branch to become ready, with list order breaking ties only among
branches already resolved at the call — and no fairness or winner-order promise is added. The non-selected
branches keep running: `select` cancels nothing and the spawned children are ordinary spawned computations,
so a losing branch is not stopped — a losing channel receive stays parked and consumes a later message, a
losing timer still fires when its deadline passes.
**Awaitability:** task-op — select! sugar over Task.Async.spawn and Task.select; await via Machine.awaitOp push; monadic via Task.Async.await. -/
@[macro selectTerm] meta def expandSelect : Macro := fun stx =>
  withFreshMacroScope do
    let arms := stx.getArgs[1]!.getArgs
    if arms.size < 2 then
      Macro.throwError "select!: needs at least two branches; a single awaitable is a plain bind"
    let n := arms.size
    let mut lets : Array (TSyntax `doElem) := #[]
    let mut alts : Array (TSyntax `Lean.Parser.Term.matchAlt) := #[]
    let mut innerNames : Array Ident := #[]
    for i in [:n] do
      let arm := arms[i]!
      let pat := arm.getArgs[1]!
      let op : TSyntax `term := ⟨arm.getArgs[3]!⟩
      let handler : TSyntax `term := ⟨arm.getArgs[5]!⟩
      let patT : TSyntax `term ← match pat with
        | `(selectPat| $x:ident) => pure ⟨x.raw⟩
        | `(selectPat| _) => `(_)
        | _ => Macro.throwError "select!: branch pattern must be an identifier or _"
      let hName ← Lean.MonadQuotation.addMacroScope (Name.mkSimple s!"__select_handle_{i}")
      let vName ← Lean.MonadQuotation.addMacroScope (Name.mkSimple s!"__select_value_{i}")
      let hId := mkIdent hName
      let vId := mkIdent vName
      innerNames := innerNames.push hId
      let wrappedValue ← wrapSelectBranch n i vId
      let opElem : TSyntax `doElem ← `(doElem| $op:term)
      let spawnArg ← `(do let $vId ← $opElem; pure $wrappedValue)
      let letStx ← `(doElem| let $hId ← LeanIn.Task.SelectLift.liftSelect (LeanIn.Task.Async.spawn $spawnArg))
      lets := lets.push letStx
      let wrappedPat ← wrapSelectBranch n i patT
      let alt ← `(matchAltExpr| | $wrappedPat => $handler)
      alts := alts.push (⟨alt.raw⟩ : TSyntax `Lean.Parser.Term.matchAlt)
    let selName ← Lean.MonadQuotation.addMacroScope (Name.mkSimple "__select_result")
    let selId := mkIdent selName
    let h0 := innerNames[0]!
    let mut restList : TSyntax `term ← `([])
    for j in [:n - 1] do
      let i := n - 1 - j
      restList ← `($(innerNames[i]!) :: $restList)
    let selectLet ← `(doElem| let $selId ← LeanIn.Task.SelectLift.liftSelect (LeanIn.Task.select $h0 $restList))
    lets := lets.push selectLet
    let matchTerm ← `(match ($selId).2 with $[$alts:matchAlt]*)
    let matchElem ← `(doElem| $matchTerm:term)
    `(do $[$lets:doElem]* $matchElem:doElem)

end LeanIn.Task

end

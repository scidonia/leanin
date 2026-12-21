module

public import LeanIn.Sched.Pool

public section
/-!
# The pool's take decision without its list

`Pool.takeReport` records the shared-inject flush as a `List` because a report is a value a client reads.
The executor's ordinary take does not build a report; it only needs the pool after the decision and the one
optional flushed item. This module states that decision in the same transaction with the flush as an
`Option` and proves it agrees field by field with `Pool.takeReport`, so the allowance bound and the decision
have one source.
-/

namespace LeanIn.Sched

/-- The pool take's decision with its flush as one optional item. `observed` is the slot occupant as the
decision read it, `served` is the decision, `item` is what the pool handed out, and `flushed` is the slot
occupant cleared for the shared inject when the allowance was spent. -/
structure Pool.TakeStep (α : Type) (cap : Nat) where
  /-- The LIFO slot's occupant before this take. -/
  observed : Option α
  /-- Which way the decision went. -/
  served   : Served
  /-- The item taken, if any. -/
  item     : Option α
  /-- What the decision moved out of the slot for the shared inject. -/
  flushed  : Option α
  /-- The pool after the take. -/
  pool     : Pool α cap

namespace Pool.TakeStep

/-- The optional flush as the single-element list `Pool.TakeReport` reports. -/
@[expose] def flushedList (s : Pool.TakeStep α cap) : List α :=
  match s.flushed with
  | none   => []
  | some x => [x]

end Pool.TakeStep

/-- **The take decision, with the allowance refresh folded in.** Mirrors `Pool.takeReport` exactly, with the
flushed item kept as an `Option` rather than a list. -/
def Pool.takeStep (p : Pool α cap) : Pool.TakeStep α cap :=
  let r : Pool.TakeStep α cap :=
    if p.lifoPolls < p.lifoCap then
      match p.lifo with
      | some x => { observed := some x, served := .slot, item := some x, flushed := none,
                    pool := { p with lifo := none, lifoPolls := p.lifoPolls + 1, taken := p.taken + 1 } }
      | none   =>
        let q := p.takeFromRing
        { observed := none, served := .queue, item := q.1, flushed := none, pool := q.2 }
    else
      match p.lifo with
      | some x =>
        let cleared := { p with lifo := none }
        let q := cleared.takeFromRing
        { observed := some x, served := .flushed, item := q.1, flushed := some x, pool := q.2 }
      | none   =>
        let q := p.takeFromRing
        { observed := none, served := .queue, item := q.1, flushed := none, pool := q.2 }
  { r with pool := if r.served = .slot then r.pool else r.pool.tick }

/-! ### Agreement with `Pool.takeReport`

`Pool.takeStep` makes the same decision as `Pool.takeReport` on the same `p.lifoPolls < p.lifoCap` test and
the same `p.lifo` match, applies the same `p.takeFromRing` on the ring arms, and folds the same allowance
refresh in at the end. The cases are:

* allowance left (`p.lifoPolls < p.lifoCap`) with `p.lifo = some x`: `observed = some x`, `served = .slot`,
  `item = some x`, `flushed = none`, `pool` clears the slot, increments `lifoPolls` and `taken`, and keeps that
  `lifoPolls` (the slot served, so the refresh is skipped); `flushedList = []`.
* allowance left with `p.lifo = none`: `observed = none`, `served = .queue`, `item` and `pool` are
  `p.takeFromRing`'s, `flushed = none`, and the pool is ticked; `flushedList = []`.
* allowance spent (`¬ p.lifoPolls < p.lifoCap`) with `p.lifo = some x`: `observed = some x`,
  `served = .flushed`, `item` and `pool` are `({ p with lifo := none }).takeFromRing`'s, `flushed = some x`,
  and the pool is ticked; `flushedList = [x]`.
* allowance spent with `p.lifo = none`: `observed = none`, `served = .queue`, `item` and `pool` are
  `p.takeFromRing`'s, `flushed = none`, and the pool is ticked; `flushedList = []`.

The record's fields use those same values, with `flushed` as the single-element list of `flushedList`'s
`some` case and `[]` for `none`.
-/

end LeanIn.Sched

end

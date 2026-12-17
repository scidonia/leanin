module

public import LeanIn.Runtime.LaneHandoff.Mpsc
public import LeanIn.Runtime.LaneHandoff.Core

public section
/-!
# Control-priority MPSC owner turn

One bounded owner turn over an `Mpsc` queue: drain the bounded control prefix present at turn entry in FIFO
order, then take one bounded data batch. The module is a thin policy layer over the public `Mpsc` operations and
imports no single-producer/single-consumer module.

A turn snapshots the control count at entry and takes at most `min maxControl snapshot` control items, so control
arrivals during the turn wait for the next turn and a control flood cannot loop unbounded or starve the data
batch. The keepalive flag is an owner-local `Bool` carried in the result: it is never enqueued to the control
ring and never consumes control capacity.
-/

namespace LeanIn.Runtime.LaneHandoff.MpscControl

/-- The result of one bounded owner turn: the control prefix taken before the data batch, the bounded data
batch, the owner-local keepalive-due flag echoed from the turn argument, and the queue's close phase after the
turn. -/
structure TurnResult (γ α : Type) where
  control : List γ
  data : List α
  keepaliveDue : Bool
  phase : ClosePhase
deriving Repr, Inhabited

/-- Whether an owner-local deadline has been reached: due when `deadline ≤ now`. Pure integer comparison, no
clock read and no queue interaction. **Awaitability:** pure — no monadic effect. -/
def keepaliveDue (now deadline : Nat) : Bool := deadline <= now

/-- Take up to `remaining` control items in FIFO order, stopping early on an empty or closed ring. -/
private def takeControlPrefix {γ : Type} (q : @& Mpsc) (remaining : Nat)
    (acc : List γ) : IO (List γ) := do
  match remaining with
  | 0 => pure acc.reverse
  | n + 1 =>
      match ← Mpsc.takeControl (γ := γ) q with
      | .item item => takeControlPrefix q n (item :: acc)
      | .empty => pure acc.reverse
      | .closed => pure acc.reverse

/-- One turn computed in `IO`: snapshot, bounded control prefix, bounded data batch, then phase. -/
private def turnIO {γ α : Type} (q : @& Mpsc) (maxControl maxData : Nat)
    (keepaliveDue : Bool) : IO (TurnResult γ α) := do
  let snapshot ← Mpsc.controlCount q
  let prefixLimit := min maxControl snapshot.toNat
  let control ← takeControlPrefix (γ := γ) q prefixLimit []
  let data ← match ← Mpsc.takeDataBatch (α := α) q maxData with
    | .batch items => pure items
    | .empty => pure []
    | .closed => pure []
  let phase ← Mpsc.phase q
  return { control := control, data := data, keepaliveDue := keepaliveDue, phase := phase }

/-- **One bounded control-priority owner turn.** Snapshots `controlCount` at turn entry, takes up to
`min maxControl snapshot` control items in FIFO order via `Mpsc.takeControl` (stopping on `.empty` or
`.closed`), then takes at most `maxData` data items via `Mpsc.takeDataBatch` (taking the batch on `.batch`,
and nothing on `.empty` or `.closed`), and reports the close phase via `Mpsc.phase`. Control items arriving
after the snapshot wait for the next turn. `keepaliveDue` is echoed in the result and never enqueues a control
item or consumes control capacity. Taken items are charged to `inFlight` by the public take operations until
the owner settles them. **Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def turn {γ α : Type} (q : @& Mpsc) (maxControl maxData : Nat)
    (keepaliveDue : Bool) : IO (TurnResult γ α) :=
  turnIO (γ := γ) (α := α) q maxControl maxData keepaliveDue

end LeanIn.Runtime.LaneHandoff.MpscControl

end

import LeanIn.Model.Cell
import LeanIn.Model.OwnerLifetime
import LeanIn.Model.Ordering

/-!
# The pure-model oracle for the lifetime fixture projections

The independent side of `tests/lifetime-model-contract.sh`. It drives concrete witness states through the
transitions of `LeanIn.Model.Ordering.Wake` and prints the projected records the lifetime fixtures emit:

```
lm1|event=then|a-exact=…|b-delivery=…
lm1|delivery|ticket=A|payload=A1|count=…
lm1|delivery|ticket=B|payload=A1|count=…
lm1|event=post|b-exact=…|b-a=…
lm1|delivery|ticket=B|payload=B1|count=…
lm2|owner-push|broadcastDelta=…|probeRecorded=…|probeReturned=…|controlDelta=…|…
lm3|foreign-push|broadcastDelta=…|pinnedTakeDelta=…|sourceWorker=…|ownerWorker=…|resumeWorker=…|…
lm4|socket-control|defaultPump=present|exclusiveBind=EADDRINUSE
```

The LM1, LM2 and LM3 records are computed from the witness states below: each state is reached by the model's
own transition constructors, and each projection is a function of the resulting `Wake.State` (the resolved or
queued ticket, the readiness change, the parked and notified bits, the resolved ticket after a take). The
fixture labels `ticket=A|B` and `payload=A1|B1` are script identities, not native ticket IDs; the oracle maps
them to its own `Nat` identities and back. LM4 is the one explicit fixture-contract expectation: no model in
this tree covers the ordinary-listener exclusive bind, so the oracle states the pair the C4 fixture must
observe, and the shell binds it to the parsed listener and `EADDRINUSE` lines.

## What this is not

These are projected protocol records. They do not observe route publication, reference credits, reads-from or
an owner-record store, and they are not an end-to-end model-to-I/O refinement. The one-ticket wake model does
not model A and B coexisting: the NR1 phases are projected as two separate one-ticket runs, and the
non-interference between the two registrations is a fixture observation, not a model theorem. The PL1/PL2
projections classify a push by the readiness change the model records; they do not give a native owner field.
-/

namespace LeanIn.Test.LifetimeModel

namespace Oracle

open LeanIn.Model.Ordering.Wake

abbrev S := State

/-- The model's initial wake state. -/
def initial : S := LeanIn.Model.Ordering.Wake.init

/-! ## Fixture labels

`ticketA`/`ticketB` stand for the NR1 script labels A and B, and `payloadA1`/`payloadB1` for the exact
payloads A1 and B1. They are fixture identities, never native ticket IDs. -/

def ticketA : Nat := 1

def ticketB : Nat := 2

def payloadA1 : Nat := 11

def payloadB1 : Nat := 12

/-- The payload an exact-ticket delivery carries in the fixture's labeling. -/
def payloadOf (ticket : Nat) : Nat :=
  if ticket = ticketA then payloadA1
  else if ticket = ticketB then payloadB1
  else 0

def ticketLabel (ticket : Nat) : String :=
  if ticket = ticketA then "A"
  else if ticket = ticketB then "B"
  else toString ticket

def payloadLabel (payload : Nat) : String :=
  if payload = payloadA1 then "A1"
  else if payload = payloadB1 then "B1"
  else toString payload

/-- An NR1 field that is `none` at zero and the decimal count otherwise. -/
def countText (n : Nat) : String := if n = 0 then "none" else toString n

/-! ## LM1 — the NR1 exact-ticket projection

Each phase is one one-ticket wake: a claim, a foreign push of the same identity, and the take that resolves
it. The `then` projection resolves A while B has no resolved delivery, so B's delivery count is zero; the `post` phase
resolves B carrying B's own payload, so B's A1-payload count is zero. The detector controls in the shell show
that the same counting routes find B1 and A1 when they are present. -/

abbrev thenQueued : S :=
  { phase := .queued
    claimedBy := some ticketA
    losingClaimants := []
    queuedTicket := some ticketA
    resolvedTicket := none
    ready := true
    parked := false
    notified := false }

abbrev thenTaken : S :=
  { phase := .resolved
    claimedBy := some ticketA
    losingClaimants := []
    queuedTicket := none
    resolvedTicket := some ticketA
    ready := false
    parked := false
    notified := false }

abbrev postQueued : S :=
  { phase := .queued
    claimedBy := some ticketB
    losingClaimants := []
    queuedTicket := some ticketB
    resolvedTicket := none
    ready := true
    parked := false
    notified := false }

abbrev postTaken : S :=
  { phase := .resolved
    claimedBy := some ticketB
    losingClaimants := []
    queuedTicket := none
    resolvedTicket := some ticketB
    ready := false
    parked := false
    notified := false }

example : Trace Step initial [.miss, .claim ticketA, .foreignPush ticketA ticketA] thenQueued :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.foreignPush rfl rfl (by exact List.not_mem_nil))
        (Trace.nil thenQueued)))

example : Trace Step initial
    [.miss, .claim ticketA, .foreignPush ticketA ticketA, .take] thenTaken :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.foreignPush rfl rfl (by exact List.not_mem_nil))
        (Trace.cons (Step.take rfl rfl) (Trace.nil thenTaken))))

example : Trace Step initial [.miss, .claim ticketB, .foreignPush ticketB ticketB] postQueued :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.foreignPush rfl rfl (by exact List.not_mem_nil))
        (Trace.nil postQueued)))

example : Trace Step initial
    [.miss, .claim ticketB, .foreignPush ticketB ticketB, .take] postTaken :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.foreignPush rfl rfl (by exact List.not_mem_nil))
        (Trace.cons (Step.take rfl rfl) (Trace.nil postTaken))))

/-- Deliveries of one ticket identity. -/
def ticketDeliveries (s : S) (ticket : Nat) : Nat :=
  if s.resolvedTicket = some ticket then 1 else 0

/-- Deliveries of one ticket carrying one payload identity. The payload is fixture metadata, so a ticket with
another payload counts as zero. -/
def deliveries (s : S) (ticket payload : Nat) : Nat :=
  if s.resolvedTicket = some ticket ∧ payloadOf ticket = payload then 1 else 0

def lm1 : IO Unit := do
  IO.println s!"lm1|event=then|a-exact={ticketDeliveries thenTaken ticketA}|b-delivery={countText (ticketDeliveries thenTaken ticketB)}"
  IO.println s!"lm1|delivery|ticket={ticketLabel ticketA}|payload={payloadLabel payloadA1}|count={deliveries thenTaken ticketA payloadA1}"
  IO.println s!"lm1|delivery|ticket={ticketLabel ticketB}|payload={payloadLabel payloadA1}|count={deliveries postTaken ticketB payloadA1}"
  IO.println s!"lm1|event=post|b-exact={ticketDeliveries postTaken ticketB}|b-a={deliveries postTaken ticketB payloadA1}"
  IO.println s!"lm1|delivery|ticket={ticketLabel ticketB}|payload={payloadLabel payloadB1}|count={deliveries postTaken ticketB payloadB1}"

/-! ## LM2 — the PL1 owner-push no-wake projection

An owner push stores its ticket without setting readiness or notifying anyone, so the readiness delta is
zero, a park probe records itself and is not released, and the delivering and resuming thread is the owner.
The positive control is a foreign push from a claimed wake with a parked waiter, which sets readiness and
notifies: its delta is one. The route projection maps the owner push onto worker `0` and the foreign control
onto a source worker distinct from the owner; those are fixture labels for the two scenarios. -/

def pl1Ticket : Nat := 7

def pl1OwnerWorker : Nat := 0

def pl2OwnerWorker : Nat := 0

def pl2SourceWorker : Nat := 1

abbrev pl1After : S :=
  { phase := .queued
    claimedBy := none
    losingClaimants := []
    queuedTicket := some pl1Ticket
    resolvedTicket := none
    ready := false
    parked := false
    notified := false }

abbrev pl1Probe : S :=
  { pl1After with parked := true, notified := false }

abbrev pl1ControlParked : S :=
  { phase := .claimed
    claimedBy := some pl1Ticket
    losingClaimants := []
    queuedTicket := none
    resolvedTicket := none
    ready := false
    parked := true
    notified := false }

abbrev pl1ControlAfter : S :=
  { phase := .queued
    claimedBy := some pl1Ticket
    losingClaimants := []
    queuedTicket := some pl1Ticket
    resolvedTicket := none
    ready := true
    parked := true
    notified := true }

example : Trace Step initial [.ownerPush pl1Ticket] pl1After :=
  Trace.cons (Step.ownerPush rfl) (Trace.nil pl1After)

example : Trace Step initial [.ownerPush pl1Ticket, .park] pl1Probe :=
  Trace.cons (Step.ownerPush rfl)
    (Trace.cons (Step.park rfl rfl) (Trace.nil pl1Probe))

example : Trace Step initial [.miss, .claim pl1Ticket, .park] pl1ControlParked :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.park rfl rfl) (Trace.nil pl1ControlParked)))

example : Trace Step initial
    [.miss, .claim pl1Ticket, .park, .foreignPush pl1Ticket pl1Ticket] pl1ControlAfter :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.park rfl rfl)
        (Trace.cons (Step.foreignPush rfl rfl (by exact List.not_mem_nil))
          (Trace.nil pl1ControlAfter))))

/-- The readiness change a push produced: the PL1 counter's projection. -/
def readinessDelta (before after : S) : Nat :=
  if before.ready = after.ready then 0 else 1

/-- Whether the push changed readiness, which is the observable distinction between the owner and foreign
verbs in these fixtures. -/
def isForeignPush (before after : S) : Bool := before.ready != after.ready

/-- A park records itself when the readiness bit is clear. -/
def probeRecorded (s : S) : Nat := if s.parked = true then 1 else 0

/-- A parked probe returns only after a notification wakes it. -/
def probeReturned (s : S) : Nat := if s.notified = true then 1 else 0

/-- The worker and thread-role projection of a route. The model has no worker index, so the owner and source
indices are scenario labels; the owner/foreign roles come from the readiness change of the push. -/
structure Route where
  sourceIsOwner : Bool
  deliveryIsOwner : Bool
  resumeIsOwner : Bool
  sourceWorker : Nat
  ownerWorker : Nat
  resumeWorker : Nat

def ownerRoute (owner : Nat) : Route :=
  { sourceIsOwner := true
    deliveryIsOwner := true
    resumeIsOwner := true
    sourceWorker := owner
    ownerWorker := owner
    resumeWorker := owner }

def foreignRoute (owner source : Nat) : Route :=
  { sourceIsOwner := false
    deliveryIsOwner := false
    resumeIsOwner := true
    sourceWorker := source
    ownerWorker := owner
    resumeWorker := owner }

def routeOf (before after : S) (owner source : Nat) : Route :=
  if isForeignPush before after then foreignRoute owner source else ownerRoute owner

def lm2 : IO Unit := do
  let r := routeOf initial pl1After pl1OwnerWorker pl2SourceWorker
  let callbackTid := if r.deliveryIsOwner then "owner" else "foreign"
  let resumeTid := if r.resumeIsOwner then "owner" else "foreign"
  IO.println s!"lm2|owner-push|broadcastDelta={readinessDelta initial pl1After}|probeRecorded={probeRecorded pl1Probe}|probeReturned={probeReturned pl1Probe}|controlDelta={readinessDelta pl1ControlParked pl1ControlAfter}|callbackWorker={r.ownerWorker}|ownerWorker={r.ownerWorker}|resumeWorker={r.resumeWorker}|callbackTid={callbackTid}|resumeTid={resumeTid}"

/-! ## LM3 — the PL2 foreign-push wake projection

A foreign push from a claimed wake with a parked waiter sets readiness and notifies; the broadcast delta is
one. The woken waiter leaves the park and the owner takes the queued continuation, so the pinned-take delta is
one. The source worker is the foreign scenario label and the owner/resume worker is the owner label; the source
thread is not the owner's. -/

def pl2Ticket : Nat := 9

abbrev pl2Parked : S :=
  { phase := .claimed
    claimedBy := some pl2Ticket
    losingClaimants := []
    queuedTicket := none
    resolvedTicket := none
    ready := false
    parked := true
    notified := false }

abbrev pl2After : S :=
  { phase := .queued
    claimedBy := some pl2Ticket
    losingClaimants := []
    queuedTicket := some pl2Ticket
    resolvedTicket := none
    ready := true
    parked := true
    notified := true }

abbrev pl2Taken : S :=
  { phase := .resolved
    claimedBy := some pl2Ticket
    losingClaimants := []
    queuedTicket := none
    resolvedTicket := some pl2Ticket
    ready := false
    parked := false
    notified := false }

example : Trace Step initial [.miss, .claim pl2Ticket, .park] pl2Parked :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.park rfl rfl) (Trace.nil pl2Parked)))

example : Trace Step initial
    [.miss, .claim pl2Ticket, .park, .foreignPush pl2Ticket pl2Ticket] pl2After :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.park rfl rfl)
        (Trace.cons (Step.foreignPush rfl rfl (by exact List.not_mem_nil))
          (Trace.nil pl2After))))

example : Trace Step initial
    [.miss, .claim pl2Ticket, .park, .foreignPush pl2Ticket pl2Ticket, .leavePark, .take]
    pl2Taken :=
  Trace.cons (Step.miss rfl)
    (Trace.cons (Step.claim rfl)
      (Trace.cons (Step.park rfl rfl)
        (Trace.cons (Step.foreignPush rfl rfl (by exact List.not_mem_nil))
          (Trace.cons (Step.leavePark rfl rfl)
            (Trace.cons (Step.take rfl rfl) (Trace.nil pl2Taken))))))

/-- One pinned take served the queued ticket. -/
def takeResolvedTicket (queued resolved : S) : Nat :=
  match queued.queuedTicket, resolved.resolvedTicket with
  | some q, some r => if q = r then 1 else 0
  | _, _ => 0

def lm3 : IO Unit := do
  let r := routeOf pl2Parked pl2After pl2OwnerWorker pl2SourceWorker
  let sourceTid := if r.sourceIsOwner then "owner" else "foreign"
  let resumeTid := if r.resumeIsOwner then "owner" else "foreign"
  IO.println s!"lm3|foreign-push|broadcastDelta={readinessDelta pl2Parked pl2After}|pinnedTakeDelta={takeResolvedTicket pl2After pl2Taken}|sourceWorker={r.sourceWorker}|ownerWorker={r.ownerWorker}|resumeWorker={r.resumeWorker}|sourceTid={sourceTid}|resumeTid={resumeTid}"

/-! ## LM4 — the C4 exclusive-bind expectation

No model here covers the ordinary-listener socket control, so this pair is the fixture-contract expectation
the shell binds to C4's parsed listener line and same-address `EADDRINUSE` line. The C4 fixture's separate
reuseport positive control is what makes the `EADDRINUSE` reading a control for exclusivity rather than an
unavailable platform. -/

def lm4 : IO Unit := do
  IO.println "lm4|socket-control|defaultPump=present|exclusiveBind=EADDRINUSE"

end Oracle

end LeanIn.Test.LifetimeModel

open LeanIn.Test.LifetimeModel.Oracle

def main : IO UInt32 := do
  lm1
  lm2
  lm3
  lm4
  return 0

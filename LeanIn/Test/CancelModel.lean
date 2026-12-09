import Std
import LeanIn.Model.Cancel

section
/-!
# The cancellation model's differential oracle

The model side of `tests/cancel-model-contract.md`. The shell runs one case's runtime record mode
(`lake exe controls --cancel-model CMn`), pipes exactly that case's `cm|` rows into this program, and
pairs the rows it prints here with the runtime rows by case and step. Every field this program prints is
either an identity the row carries or a value projected off a state the pure model
(`LeanIn.Model.Cancel`) reaches by executing an explicit event script from `initial`. No projection is
copied from a behavioral runtime field, and nothing here imports the runtime, the network stack or FFI,
so `lake env lean --run` stays valid. The file uses plain imports rather than `module`/`public`: the
interpreter `lean --run` uses does not load the IR of a `@[expose]` declaration imported through the
module system, so a `module` file could not execute the model's transitions.

## Script and projections

Each case's script is one ordered step per runtime row: an `event` name, the trace it belongs to, and the
model events that step executes. CM1 records the ordinary-completion control first (steps 1-2) and then
the cancelled child (steps 3-7); CM4 records a no-claim control task on one trace (step 1) and the claimed
child on the other (steps 2-4). The two traces are separate runs of the model, exactly as they are
separate tasks in the runtime. An `observe` step executes no model event: the runtime step adds nothing
the model can transition on (a task start, a sentinel, a re-read), so the step projects the state the
previous steps reached. A `refused` step is the model's negative observation: the event must be refused,
so the state is unchanged (CM2's late cancellation of an already completed task).

The scripts are:

| Case | Step | Event | Model events |
| --- | --- | --- | --- |
| CM1 | 1 | `ordinary-spawn` | `register` |
| | 2 | `ordinary-await` | `beginOrdinary`, `accountOutcome` (`.ok ()`), `acceptAtCompletion`, `settleOrdinary` |
| | 3 | `cancel-spawn` | `register` |
| | 4 | `start` | none |
| | 5 | `cancel` | `adoptAtClaim`, `takeCleanups` |
| | 6 | `cancel-await` | `phaseDone`, `startSlot`, `accountOutcome` (`.ok ()`), `releaseObservers`, `publish` |
| | 7 | `observe` | none |
| CM2 | 1 | `spawn` | `register` |
| | 2 | `await-error` | `beginOrdinary`, `recordOutcome` (`.error _`), `accountOutcome` (`.ok ()`), `acceptAtCompletion`, `settleOrdinary` |
| | 3 | `late-cancel` | `adoptAtClaim` must be refused |
| | 4 | `sentinel-spawn` | none |
| | 5 | `sentinel-await` | none |
| | 6 | `re-read` | none |
| CM3 | 1 | `spawn` | `register` |
| | 2 | `start` | none |
| | 3 | `cancel` | `adoptAtClaim`, `takeCleanups` |
| | 4 | `observe` | `phaseDone`, `startSlot`, `accountOutcome` (`.ok ()`), `releaseObservers`, `publish` |
| CM4 | 1 | `no-claim-return` | `register`, `beginOrdinary` |
| | 2 | `claim` | `register`, `adoptAtClaim` |
| | 3 | `waiter-park` | none (pre-take state) |
| | 4 | `take/publish` | `phaseDone`, `takeCleanups`, `accountOutcome` (`.ok ()`), `releaseObservers`, `publish` |

## Fields

Every row is event-scoped: the trace metadata `token,step,event,finalizer`, then that case's event
additions, in the order below, then — on a model row only — the case's model-only keys. A key the event
does not measure is absent, not `-`. The program prints the case selector and then exactly the record
schema's keys, in the record schema's order.

Case additions by event:

| Case | Event | Additions |
| --- | --- | --- |
| CM1 | `ordinary-spawn`, `ordinary-await`, `cancel-spawn`, `start`, `cancel` | `settlements,normalSettlements` |
| | `cancel-await` | `settlements,normalSettlements,awaitResult,awaitError` |
| | `observe` | `settlements,normalSettlements,awaitResult` |
| CM2 | `spawn` | `failedFinalizerCount` |
| | `await-error` | `failedFinalizerCount,cleanup,cause,awaitError,ordinaryCell` |
| | `late-cancel` | `failedFinalizerCount,cleanup` |
| | `sentinel-spawn`, `sentinel-await` | `failedFinalizerCount,cleanup,sentinelProgress` |
| | `re-read` | `failedFinalizerCount,cleanup,cause,awaitError,ordinaryCell,lateCancelNoOp,sentinelProgress` |
| CM3 | `spawn`, `start`, `cancel` | `cleanupCount` |
| | `observe` | `cleanupCount,awaitResult,awaitError` |
| CM4 | `no-claim-return` | `noCancelAwaitCleanup,waiterDeliveries` |
| | `claim` | `waiterDeliveries` |
| | `waiter-park` | `routeTableContext,waiterDeliveries` |
| | `take/publish` | `waiterDeliveries,waiterToken,routeTableContext,cleanup` |

The model-only keys, appended to every model row in this order:

| Case | Model-only fields |
| --- | --- |
| CM1 | `dispatch,cleanup,cause,pending,milestone,cell,startCount,accountCount` |
| CM2 | `dispatch,pending,milestone,cell,ownership,accessor` |
| CM3 | `dispatch,cleanup,cause,pending,milestone,cell,preSettlement,observerMilestone` |
| CM4 | `dispatch,cause,pending,milestone,cell,cleanupPoll` |

Identity inputs: `token` and `event` are identities the runtime reports; the model has no token identity,
so the program carries the row's value through. `step` and `finalizer` are the row's step and its trace's
finalizer identity (a number, constant within a trace). The carried runtime observations are CM1's
`normalSettlements`, `awaitResult` and `awaitError`, CM2's `sentinelProgress` and `awaitError`, CM3's
`awaitResult` and `awaitError`, and CM4's `noCancelAwaitCleanup`, `waiterToken` and
`routeTableContext`: the runtime's own affirmative-control,
immediate-return or liveness observations, which the shell asserts itself. A carried field whose runtime
row reports `unavailable` is written `-` in the model row: the model has no `unavailable` value, the shell
skips the runtime observation limit, and the model claims nothing about it.

Model projections, each read off the step's trace state:

- `dispatch` is `owner` once the trace's finalizer hook has started, and `-` before that; for CM4 it is also
  `owner` once the counted batch has taken the finalizer, because that step's frozen event order executes
  `takeCleanups` without a separate start event;
- `cleanup` is `-` before the finalizer has a terminal accounting event, then the accounted outcome's kind
  (`ok` or `userError`), where an accounted slot with no recorded receipt accounted a success. It is a
  model-only key on CM1 and CM3, and on CM2 and CM4 it fills the measured `cleanup` key of the events that
  carry one;
- `cause` is `-` before a cancellation claim and `userError` after one (the scenarios' fixed claim is a
  `userError`); CM2 is the exception: it has no cancellation claim, so its `cause` is the settled ordinary
  outcome's kind once completion settles the cell (`-` until then, `userError` for the owned ordinary
  failure), never a runtime value and never the absent cell's `none`;
- `pending` is the model's accepted-and-unaccounted slot count;
- `milestone` is `unclaimed`, `completed`, `claimed`, `withdrawn`, `observers` or `settled`;
- `cell` is `none`, `ok` or `userError`;
- CM1 `startCount` and `accountCount` count the cancelled finalizer's starts and terminal accounting
  events (zero while no cancelled finalizer exists), and `settlements` is the batch's publication count;
- CM2 `failedFinalizerCount` is the ordinary hook's start count, `ordinaryCell` and `lateCancelNoOp` are
  the cell's kind before and after the refused late claim, `ownership` is the finalizer's receipt state
  and `accessor` is the cleanup accessor's observation;
- CM3 `cleanupCount` is the cancelled hook's start count, `preSettlement` is `-`, `before` or `done`, and
  `observerMilestone` is `-`, `pending`, `released` or `settled`;
- CM4 `waiterDeliveries` is `0` until the terminal observers are released and `1` afterwards: the model's
  one terminal observer release is its only once-only delivery to parked observers. CM4's model row also
  carries the model-only `cleanupPoll` after its event's runtime additions: `CleanupPoll` is `ok` while no
  cancellation has claimed, `none` after `adoptAtClaim` and before the terminal publication, and `ok` from
  the publication on. `cleanupPoll` is never a runtime field. The `take/publish` `cleanup` value is the
  accounted slot outcome's kind, projected by the same rule as CM1's and CM3's model-only `cleanup`;

The model has no `unavailable` value, so this program never prints one. A runtime `unavailable` column is
the shell's observation limit to report; the shell skips it, and only a CM4 carried field maps it to `-`.

## Invocation

From the repository root:

```bash
lake exe controls --cancel-model CM1 | lake env lean --run LeanIn/Test/CancelModel.lean -- CM1
```

Exactly one of `CM1`, `CM2`, `CM3` or `CM4` selects the case; no argument selects `CM1`. The program exits
`0` after printing every model row, and `2` for setup: an unknown selector, no stdin rows, a row whose
case selector, field set or field order is not its event's exact schema, an empty field, a step that is not
the script's next step, an event that is not the script's event at that step, a finalizer that is not a
number or changes within one trace, a model event the fixed script has refused (or a late claim the script
requires to be refused but the model accepted), or a row count that does not match the script. It never
exits `1`: a behavioral disagreement is the shell's comparison, not this program's verdict.
-/

namespace LeanIn.Test.CancelModel

open LeanIn.Model

/-! ## Record vocabulary -/

/-- An outcome's kind. The model's error codes are abstract; every scenario's fixed failure is a
`IO.Error.userError`, so a recorded model failure reports `userError`. -/
def outcomeKind : Outcome → String
  | .ok () => "ok"
  | .error _ => "userError"

/-- A settled cell's value: absent, success or failure. -/
def cellKind : Option Outcome → String
  | none => "none"
  | some o => outcomeKind o

/-- The cleanup accessor's observation: parked, or an outcome. -/
def pollKind : Option Outcome → String
  | none => "none"
  | some o => outcomeKind o

/-- A finalizer's receipt state. -/
def receiptKind : ReceiptState → String
  | .absent => "absent"
  | .unowned _ => "unowned"
  | .ownedOrdinary _ => "ownedOrdinary"
  | .ownedCancellation _ => "ownedCancellation"

/-- The outcome kind a recorded receipt carries, if it carries one. -/
def receiptOutcomeKind : ReceiptState → Option String
  | .absent => none
  | .unowned o => some (outcomeKind o)
  | .ownedOrdinary o => some (outcomeKind o)
  | .ownedCancellation o => some (outcomeKind o)

/-- The route the finalizer's hook was dispatched on: the owner route once the hook started, nothing
before. -/
def dispatchKind (s : State) (id : FinalizerId) : String :=
  if s.started.contains id then "owner" else "-"

/-- The dispatch projection for a case. CM4's frozen event order takes the counted batch without a
separate start event, so a taken finalizer is already the batch's owner-route work. -/
def dispatchKindFor (selector : String) (s : State) (id : FinalizerId) : String :=
  if selector == "CM4" then
    if s.started.contains id || s.batchTaken.contains id then "owner" else "-"
  else
    dispatchKind s id

/-- The counted cleanup outcome: not applicable before the terminal accounting event, then the accounted
outcome's kind. An accounted slot with no recorded receipt was accounted with a successful outcome. -/
def cleanupKind (s : State) (id : FinalizerId) : String :=
  if AccountCount s id == 0 then
    "-"
  else
    match receiptOutcomeKind (Receipt s id) with
    | some kind => kind
    | none => "ok"

/-- The cancellation cause's kind, when a cancellation claim has won. -/
def causeKind (s : State) : String :=
  match s.claim with
  | .cancelled _ => "userError"
  | _ => "-"

/-- The cause projection for a case. A cancellation claim's fixed cause kind, except CM2: that case has no
cancellation claim, so its cause is the ordinary terminal outcome's kind once ordinary completion has
settled the cell, and `-` before that. Never a runtime input, and never the cell's absence value. -/
def causeKindFor (selector : String) (s : State) : String :=
  if selector == "CM2" then
    match s.claim, s.cell with
    | .completed, some outcome => outcomeKind outcome
    | _, _ => "-"
  else
    causeKind s

/-- The settlement milestone the trace has reached. -/
def milestoneKind (s : State) : String :=
  match s.claim with
  | .undecided => "unclaimed"
  | .completed => if s.settled then "settled" else "completed"
  | .cancelled _ =>
      if s.settled then
        "settled"
      else if s.terminalObserversReleased then
        "observers"
      else if s.phaseDone then
        "withdrawn"
      else
        "claimed"

/-- The pre-settlement withdrawal phase, for a cancelled claim. -/
def preSettlementKind (s : State) : String :=
  match s.claim with
  | .cancelled _ => if s.phaseDone then "done" else "before"
  | _ => "-"

/-- The terminal observer/cell milestone, for a cancelled claim. -/
def observerMilestoneKind (s : State) : String :=
  match s.claim with
  | .cancelled _ =>
      if s.settled then "settled"
      else if s.terminalObserversReleased then "released"
      else "pending"
  | _ => "-"

/-- A count over an optional finalizer identity: with no identity the trace has no such finalizer, so the
count is zero. -/
def countOf : Option FinalizerId → (FinalizerId → Nat) → Nat
  | none, _ => 0
  | some id, f => f id

/-! ## Scripts -/

/-- The claim cause every script's cancellation uses. The model tracks the cause as an abstract code; the
projected `cause` column reports its kind, not this value. -/
def cancellationCause : CancelCause := 17

/-- The trace a step belongs to. CM1 records the ordinary-completion control and the cancelled child; the
model has one task per state, so the two traces are run separately and the step names its trace. -/
inductive StepTrace where
  | control
  | main
deriving Repr, DecidableEq

/-- What a step does to its trace's state. -/
inductive Plan where
  /-- Execute these model events; each must be accepted. -/
  | execute (actions : FinalizerId → List Action)
  /-- This event must be refused, leaving the state unchanged. -/
  | refused (action : FinalizerId → Action)
  /-- Observe the state the previous steps reached. -/
  | observe

/-- One recorded step: its event name, its trace, and its model effect. -/
structure StepSpec where
  event : String
  trace : StepTrace
  plan : Plan

/-- The ordered script of one case. -/
def script : String → List StepSpec
  | "CM1" =>
      [ { event := "ordinary-spawn", trace := .control
          plan := .execute fun id => [.register id] }
      , { event := "ordinary-await", trace := .control
          plan := .execute fun id =>
            [.beginOrdinary id, .accountOutcome id (.ok ()), .acceptAtCompletion, .settleOrdinary] }
      , { event := "cancel-spawn", trace := .main
          plan := .execute fun id => [.register id] }
      , { event := "start", trace := .main, plan := .observe }
      , { event := "cancel", trace := .main
          plan := .execute fun _ => [.adoptAtClaim cancellationCause, .takeCleanups] }
      , { event := "cancel-await", trace := .main
          plan := .execute fun id =>
            [.phaseDone, .startSlot id, .accountOutcome id (.ok ()), .releaseObservers,
             .publish cancellationBatch 0] }
      , { event := "observe", trace := .main, plan := .observe } ]
  | "CM2" =>
      [ { event := "spawn", trace := .main
          plan := .execute fun id => [.register id] }
      , { event := "await-error", trace := .main
          plan := .execute fun id =>
            [.beginOrdinary id, .recordOutcome id (.error cancellationCause),
             .accountOutcome id (.ok ()), .acceptAtCompletion, .settleOrdinary] }
      , { event := "late-cancel", trace := .main
          plan := .refused fun _ => .adoptAtClaim cancellationCause }
      , { event := "sentinel-spawn", trace := .main, plan := .observe }
      , { event := "sentinel-await", trace := .main, plan := .observe }
      , { event := "re-read", trace := .main, plan := .observe } ]
  | "CM3" =>
      [ { event := "spawn", trace := .main
          plan := .execute fun id => [.register id] }
      , { event := "start", trace := .main, plan := .observe }
      , { event := "cancel", trace := .main
          plan := .execute fun _ => [.adoptAtClaim cancellationCause, .takeCleanups] }
      , { event := "observe", trace := .main
          plan := .execute fun id =>
            [.phaseDone, .startSlot id, .accountOutcome id (.ok ()), .releaseObservers,
             .publish cancellationBatch 0] } ]
  | "CM4" =>
      [ { event := "no-claim-return", trace := .control
          plan := .execute fun id => [.register id, .beginOrdinary id] }
      , { event := "claim", trace := .main
          plan := .execute fun id => [.register id, .adoptAtClaim cancellationCause] }
      , { event := "waiter-park", trace := .main, plan := .observe }
      , { event := "take/publish", trace := .main
          plan := .execute fun id =>
            [.phaseDone, .takeCleanups, .accountOutcome id (.ok ()), .releaseObservers,
             .publish cancellationBatch 0] } ]
  | _ => []

/-! ## Records -/

/-- The trace metadata every row carries, in the record schema's order. -/
def traceKeys : List String := ["token", "step", "event", "finalizer"]

/-- The measured keys an event carries, after the trace metadata. The runtime schema is event-scoped, so a
key the event does not measure is absent from its row, not `-`. -/
def eventKeys : String → String → Option (List String)
  | "CM1", event =>
      match event with
      | "ordinary-spawn" | "ordinary-await" | "cancel-spawn" | "start" | "cancel" =>
          some ["settlements", "normalSettlements"]
      | "cancel-await" =>
          some ["settlements", "normalSettlements", "awaitResult", "awaitError"]
      | "observe" =>
          some ["settlements", "normalSettlements", "awaitResult"]
      | _ => none
  | "CM2", event =>
      match event with
      | "spawn" => some ["failedFinalizerCount"]
      | "await-error" =>
          some ["failedFinalizerCount", "cleanup", "cause", "awaitError", "ordinaryCell"]
      | "late-cancel" => some ["failedFinalizerCount", "cleanup"]
      | "sentinel-spawn" | "sentinel-await" =>
          some ["failedFinalizerCount", "cleanup", "sentinelProgress"]
      | "re-read" =>
          some ["failedFinalizerCount", "cleanup", "cause", "awaitError", "ordinaryCell",
                "lateCancelNoOp", "sentinelProgress"]
      | _ => none
  | "CM3", event =>
      match event with
      | "spawn" | "start" | "cancel" => some ["cleanupCount"]
      | "observe" => some ["cleanupCount", "awaitResult", "awaitError"]
      | _ => none
  | "CM4", event =>
      match event with
      | "no-claim-return" => some ["noCancelAwaitCleanup", "waiterDeliveries"]
      | "claim" => some ["waiterDeliveries"]
      | "waiter-park" => some ["routeTableContext", "waiterDeliveries"]
      | "take/publish" =>
          some ["waiterDeliveries", "waiterToken", "routeTableContext", "cleanup"]
      | _ => none
  | _, _ => none

/-- One case's model-only keys, in the record schema's order. A model row carries them after its event's
runtime keys; no runtime row carries them. -/
def modelOnlyKeys : String → Option (List String)
  | "CM1" =>
      some ["dispatch", "cleanup", "cause", "pending", "milestone", "cell", "startCount",
            "accountCount"]
  | "CM2" => some ["dispatch", "pending", "milestone", "cell", "ownership", "accessor"]
  | "CM3" =>
      some ["dispatch", "cleanup", "cause", "pending", "milestone", "cell", "preSettlement",
            "observerMilestone"]
  | "CM4" => some ["dispatch", "cause", "pending", "milestone", "cell", "cleanupPoll"]
  | _ => none

/-- The exact runtime field set of one row, in order: the trace metadata, then the event's measured keys.
An event outside the case's script has no runtime schema. -/
def runtimeKeys (selector event : String) : Except String (List String) :=
  match eventKeys selector event with
  | some additions => .ok (traceKeys ++ additions)
  | none => .error s!"event [{event}] is not the case's event"

/-- A parsed row: its case selector and the `key=value` fields after it. -/
structure Row where
  caseName : String
  fields : List (String × String)

/-- One `key=value` record field. The field splits at its first `=`; the entire remainder, additional `=`
included, is the value. Only a missing or empty key and an empty value are rejected. -/
def parseField (part : String) : Except String (String × String) :=
  match part.splitOn "=" with
  | [] => .error s!"record field [{part}] is not [key=value] with a nonempty value"
  | key :: rest =>
      let value := String.intercalate "=" rest
      if key.isEmpty then
        .error s!"record field [{part}] has an empty key"
      else if value.isEmpty then
        .error s!"record field [{key}] has an empty value"
      else
        .ok (key, value)

/-- Parse a record's fields, in order. -/
def parseFields : List String → Except String (List (String × String))
  | [] => .ok []
  | part :: rest => do
      let kv ← parseField part
      let kvs ← parseFields rest
      .ok (kv :: kvs)

/-- Parse and structurally validate one `cm|case=CMn|…` row against its event's exact runtime schema. -/
def parseRow (selector : String) (line : String) : Except String Row := do
  match line.splitOn "|" with
  | "cm" :: rest => do
      let parsed ← parseFields rest
      match parsed with
      | ("case", recorded) :: fields =>
          if recorded != selector then
            .error s!"record selector [{recorded}] is not [{selector}]"
          else
            match fields.find? (fun kv => kv.1 == "event") with
            | none => .error "record is missing field [event]"
            | some (_, event) => do
                let expected ← runtimeKeys selector event
                let actual := fields.map (fun kv => kv.1)
                if actual != expected then
                  .error
                    s!"record fields [{String.intercalate " " actual}] are not \
                       [{String.intercalate " " expected}]"
                else
                  .ok { caseName := recorded, fields := fields }
      | _ => .error "record does not begin with its case selector"
  | _ => .error "record does not begin with [cm|]"

/-- Parse a piped row set, in order. -/
def parseRows (selector : String) : List String → Except String (List Row)
  | [] => .ok []
  | line :: rest => do
      let row ← parseRow selector line
      let rows ← parseRows selector rest
      .ok (row :: rows)

/-- A row's value for a field it carries. -/
def field (row : Row) (key : String) : Except String String :=
  match row.fields.find? (fun kv => kv.1 == key) with
  | some kv => .ok kv.2
  | none => .error s!"record is missing field [{key}]"

/-- A carried identity or control value. For CM4 a runtime row may report an observation limit; the model
row reports `-` there, because the model claims nothing about an unobserved identity and must never print
`unavailable`. -/
def carriedField (row : Row) (key : String) (observationLimit : Bool)
    : Except String String := do
  let value ← field row key
  .ok (if observationLimit && value == "unavailable" then "-" else value)

/-! ## Running the scripts -/

/-- The two traces' states and finalizer identities, built one step at a time. -/
structure Acc where
  mainState : State := initial
  controlState : State := initial
  mainId : Option FinalizerId := none
  controlId : Option FinalizerId := none

/-- The chosen trace's state. -/
def stateOf : StepTrace → Acc → State
  | .main, acc => acc.mainState
  | .control, acc => acc.controlState

/-- The chosen trace's finalizer identity. -/
def idOf : StepTrace → Acc → Option FinalizerId
  | .main, acc => acc.mainId
  | .control, acc => acc.controlId

/-- Record the chosen trace's finalizer identity. -/
def assignId : StepTrace → Acc → FinalizerId → Acc
  | .main, acc, id => { acc with mainId := some id }
  | .control, acc, id => { acc with controlId := some id }

/-- Replace the chosen trace's state. -/
def assignState : StepTrace → Acc → State → Acc
  | .main, acc, s => { acc with mainState := s }
  | .control, acc, s => { acc with controlState := s }

/-- A trace keeps one finalizer identity for the whole case. -/
def bindId (trace : StepTrace) (event : String) (id : FinalizerId)
    (acc : Acc) : Except String Acc :=
  match idOf trace acc with
  | none => .ok (assignId trace acc id)
  | some earlier =>
      if earlier == id then
        .ok acc
      else
        .error s!"event [{event}]: finalizer [{id}] differs from the trace's earlier [{earlier}]"

/-- Execute a script's events from a state, refusing the step when the model refuses any event. -/
def runActions (s : State) : List Action → Except String State
  | [] => .ok s
  | a :: rest =>
      match Transition s a with
      | some s' => runActions s' rest
      | none => .error s!"the model refused event {reprStr a}"

/-- Apply one step's planned events to its trace, returning the updated traces. -/
def applyStep (spec : StepSpec) (row : Row) (acc : Acc) : Except String Acc := do
  let finText ← field row "finalizer"
  let id ←
    match finText.toNat? with
    | some n => .ok n
    | none => .error s!"event [{spec.event}]: finalizer [{finText}] is not a number"
  let acc ← bindId spec.trace spec.event id acc
  let current := stateOf spec.trace acc
  match spec.plan with
  | .observe => .ok acc
  | .execute actions =>
      match runActions current (actions id) with
      | .ok next => .ok (assignState spec.trace acc next)
      | .error message => .error s!"event [{spec.event}]: {message}"
  | .refused action =>
      match Transition current (action id) with
      | none => .ok acc
      | some _ =>
          .error s!"event [{spec.event}]: the model accepted an event the scenario requires refused"

/-! ## Projections -/

/-- Render one row in the record schema. -/
def renderFields (fields : List (String × String)) : String :=
  String.intercalate "|" (fields.map fun kv => kv.1 ++ "=" ++ kv.2)

/-- Collect one value per key, in order. -/
def collectFields : List String → (String → Except String String)
    → Except String (List (String × String))
  | [], _ => .ok []
  | key :: rest, value => do
      let v ← value key
      let vs ← collectFields rest value
      .ok ((key, v) :: vs)

/-- The value of one measured runtime key. The carried observations come from the row; the case's
differential keys are projected off the model state, never echoed. -/
def runtimeFieldValue (selector event key : String) (acc : Acc) (id : FinalizerId)
    (row : Row) : Except String String :=
  match selector, key with
  | "CM1", "settlements" =>
      .ok (toString (PublishCount acc.mainState cancellationBatch))
  | "CM1", "normalSettlements" => carriedField row key false
  | "CM1", "awaitResult" => carriedField row key false
  | "CM1", "awaitError" => carriedField row key false
  | "CM2", "failedFinalizerCount" => .ok (toString (StartCount acc.mainState id))
  | "CM2", "cleanup" => .ok (cleanupKind acc.mainState id)
  | "CM2", "cause" => .ok (causeKindFor "CM2" acc.mainState)
  | "CM2", "ordinaryCell" => .ok (cellKind acc.mainState.cell)
  | "CM2", "lateCancelNoOp" => .ok (cellKind acc.mainState.cell)
  | "CM2", "sentinelProgress" => carriedField row key false
  | "CM2", "awaitError" => carriedField row key false
  | "CM3", "cleanupCount" => .ok (toString (StartCount acc.mainState id))
  | "CM3", "awaitResult" => carriedField row key false
  | "CM3", "awaitError" => carriedField row key false
  | "CM4", "noCancelAwaitCleanup" => carriedField row key true
  | "CM4", "waiterDeliveries" =>
      .ok (if acc.mainState.terminalObserversReleased then "1" else "0")
  | "CM4", "routeTableContext" => carriedField row key true
  | "CM4", "waiterToken" => carriedField row key true
  | "CM4", "cleanup" => .ok (cleanupKind acc.mainState id)
  | _, _ => .error s!"the model projects no field [{key}] at event [{event}]"

/-- The value of one model-only key, read off the step's trace state. -/
def modelFieldValue (selector key : String) (acc : Acc) (id : FinalizerId) (state : State)
    : Except String String :=
  match key with
  | "dispatch" => .ok (dispatchKindFor selector state id)
  | "cleanup" => .ok (cleanupKind state id)
  | "cause" => .ok (causeKindFor selector state)
  | "pending" => .ok (toString state.pending)
  | "milestone" => .ok (milestoneKind state)
  | "cell" => .ok (cellKind state.cell)
  | "startCount" => .ok (toString (countOf acc.mainId (StartCount acc.mainState)))
  | "accountCount" => .ok (toString (countOf acc.mainId (AccountCount acc.mainState)))
  | "ownership" => .ok (receiptKind (Receipt state id))
  | "accessor" => .ok (pollKind (CleanupPoll state))
  | "preSettlement" => .ok (preSettlementKind state)
  | "observerMilestone" => .ok (observerMilestoneKind state)
  | "cleanupPoll" => .ok (pollKind (CleanupPoll state))
  | _ => .error s!"the model projects no field [{key}]"

/-- Project one row from the state its step reached and the identities the row carries. -/
def projectRow (selector : String) (spec : StepSpec) (acc : Acc)
    (row : Row) : Except String String := do
  let id ←
    match idOf spec.trace acc with
    | some id => .ok id
    | none => .error s!"event [{spec.event}]: the trace has no finalizer identity"
  let state := stateOf spec.trace acc
  let token ← carriedField row "token" (selector == "CM4")
  let stepText ← field row "step"
  let eventText ← field row "event"
  let finText ← field row "finalizer"
  let additions ←
    match eventKeys selector eventText with
    | some keys => .ok keys
    | none => .error s!"event [{eventText}] is not the case's event"
  let runtimeFields ← collectFields additions
    (fun key => runtimeFieldValue selector eventText key acc id row)
  let modelKeys ←
    match modelOnlyKeys selector with
    | some keys => .ok keys
    | none => .error s!"unknown case [{selector}]"
  let modelFields ← collectFields modelKeys
    (fun key => modelFieldValue selector key acc id state)
  let trace :=
    [("token", token), ("step", stepText), ("event", eventText), ("finalizer", finText)]
  .ok s!"cm|case={selector}|{renderFields (trace ++ runtimeFields ++ modelFields)}"

/-- Project every row, in the script's order, from the model states the script reaches. -/
def projectAll (selector : String) (rows : List Row) : Except String (List String) :=
  let rec go (index : Nat) (specs : List StepSpec) (pending : List Row) (acc : Acc) :
      Except String (List String) :=
    match specs, pending with
    | [], [] => .ok []
    | spec :: moreSpecs, row :: moreRows => do
        let stepText ← field row "step"
        if stepText != toString index then
          .error s!"record step [{stepText}] is not the script's step [{index}]"
        else
          let eventText ← field row "event"
          if eventText != spec.event then
            .error
              s!"record event [{eventText}] is not the script's event [{spec.event}] at step [{index}]"
          else
            let acc ← applyStep spec row acc
            let line ← projectRow selector spec acc row
            let rest ← go (index + 1) moreSpecs moreRows acc
            .ok (line :: rest)
    | [], _ :: _ => .error "more records were supplied than the case's script has steps"
    | _ :: _, [] => .error "fewer records were supplied than the case's script has steps"
  go 1 (script selector) rows {}

/-- Validate a piped row set and project it, in the order it arrived. -/
def parseBatch (selector : String) (lines : List String) : Except String (List String) := do
  if lines.isEmpty then
    .error "no cm| records were supplied on stdin"
  else
    let rows ← parseRows selector lines
    match script selector with
    | [] => .error s!"unknown case [{selector}]; select CM1, CM2, CM3 or CM4"
    | _ => projectAll selector rows

/-- The case a selector names. -/
def knownSelector (selector : String) : Bool :=
  selector == "CM1" || selector == "CM2" || selector == "CM3" || selector == "CM4"

/-- The selector argument: one case name, an optional leading `--`, or no argument for CM1. -/
def selectorOf (args : List String) : Except String String :=
  match args with
  | "--" :: rest => selectorOf rest
  | [] => .ok "CM1"
  | [selector] =>
      if knownSelector selector then
        .ok selector
      else
        .error s!"unknown selector [{selector}]; select CM1, CM2, CM3 or CM4"
  | _ =>
      .error "expected one case selector; select CM1, CM2, CM3 or CM4"

/-- Read the piped records, one trimmed line at a time, until the input ends. A blank line is kept and
rejected by the record parser rather than silently ending the row set. -/
partial def readInput (stdin : IO.FS.Stream) (acc : List String) : IO (List String) := do
  let raw ← stdin.getLine
  if raw.isEmpty then
    return acc.reverse
  else
    readInput stdin (raw.trimAscii.toString :: acc)

end LeanIn.Test.CancelModel

/-- The oracle's entry point: project the piped case records and print one model row per runtime row. -/
def main (args : List String) : IO UInt32 := do
  match LeanIn.Test.CancelModel.selectorOf args with
  | .error message =>
      IO.eprintln s!"cancel-model oracle: setup error: {message}"
      return 2
  | .ok selector =>
      let lines ← LeanIn.Test.CancelModel.readInput (← IO.getStdin) []
      match LeanIn.Test.CancelModel.parseBatch selector lines with
      | .error message =>
          IO.eprintln s!"cancel-model oracle: setup error: {message}"
          return 2
      | .ok rendered =>
          for line in rendered do
            IO.println line
          return 0

end

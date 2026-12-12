module

public import LeanIn
import LeanIn.Runtime.PinnedCell

public section

open LeanIn

/-!
# The private pinned lane's instrument

`tests/pinned-private-lane.sh` dispatches its native selectors here. This executable observes the native cell
(`LeanIn.Runtime.PinnedCell`) and the pinned delivery mechanism; it is not part of the library and nothing in
`LeanIn` imports it.

`--marking`, `--lifecycle`, `--lifecycle-fallback`, `--owner-lock`, `--stress` and `--measure` each print the
fixed records their contract section describes. A relation that does not hold prints its records and exits `1`;
a staged premise that could not be reached prints a `bench: setup error:` line and exits `2`.

`c/pinned_cell.c` is compiled twice. The production copy is the library's cell and carries no instrumentation.
The benchmark build adds the `np_pinned_probe_*` helpers — a counted payload, the visible marking and
reference-count readers, a visit-counting marking control, the submission-mutex hold the owner-lock probe uses,
and the bench cell's own shell-finalizer count — and a second copy of the cell under `np_pinned_bench_cell_*`
whose owner and admitted-foreign pushes sample the payload's MT state between the mark and the append and whose
finalizer increments that count. The selectors that read probes drive that bench copy; `--measure` drives the
production copy, so its readings carry no probe at all, and the production archive defines none of them.

The marking-traversal control's affirmative half is the persistent mark of that counted external. Its negative
half needs a traversal that actually runs: the production constructor marks its shell multi-threaded at
creation, so marking a runtime cell is a no-op and shows nothing. The control therefore has its own deliberately
single-threaded shell of the bench copy's class, appended to without marking, and marks that shell once; the
class's empty `foreach` is then traversed for real and must visit nothing.

**What the probes can and cannot show.** They witness which marks, counted releases, lifecycle events and
mutex attempts happened; they cannot turn a scheduling race into a deterministic reading, and they say nothing
about native allocation or free — Valgrind Memcheck over this same executable is that separate instrument. The
reference adapter in `--measure` re-creates the base revision's per-worker mutex-backed lane in-process: the
two-list FIFO, the readiness and admission atomics outside its lock, and the shared parked cell with its
condition variable. It is a mechanism reference, not the base revision and not a whole-revision comparison;
the pool, shared list, stop path and owner-poll sink are not reconstructed.

**The fallback observation.** The fallback selectors drive a public executor, so the cell whose external
finalizer must reclaim a never-drained lane is the executor's own and the benchmark never names it; production
has no cell finalizer hook. The bench-owned probe payload is the witness instead: its finalizer runs when the
shell finalizer releases the queued item, and on these staged paths no explicit destroy and no owner teardown can
release that item, so a released payload is the shell finalizer's release of the cell's reference. The fallback
records report only that payload evidence — `payloadRefDrop`/`payloadFinalizers` and
`pendingRefDrop`/`pendingPayloadFinalizers` — and claim nothing about a direct shell free, which Memcheck covers.
The one direct finalizer count is the bench copy's own: the `owner-destroy` case of `--lifecycle` reads
`cellFinalizerCalls`, incremented in the bench cell class's finalizer. Production runs the same finalizer without
the counter, and no fallback row reads it.
-/

namespace LeanIn.PinnedPrivateBench

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def setupError (message : String) : IO UInt32 := do
  IO.eprintln s!"bench: setup error: {message}"
  (← IO.getStderr).flush
  return 2

private def admissionOfNat : Nat → String
  | 1 => "accepted"
  | _ => "refused"

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

/-- A counted, non-scalar payload whose finalizer is the instrument's release witness. -/
opaque ProbePayload : Type

@[extern "np_pinned_probe_payload_new"] opaque ProbePayload.new (tag : UInt64) : IO ProbePayload

@[extern "np_pinned_probe_payload_tag"] opaque ProbePayload.tag (p : @& ProbePayload) : BaseIO UInt64

@[extern "np_pinned_probe_payload_finalizers"] opaque payloadFinalizers : BaseIO UInt64

/-- The bench copy's own shell-finalizer count. Only the bench build's cell finalizer increments it, so it counts
the `BenchCell` shells reclaimed and nothing payload-derived; production compiles neither the counter nor this
reader. -/
@[extern "np_pinned_probe_cell_finalizers"] opaque cellFinalizers : BaseIO UInt64

@[extern "np_pinned_probe_reset"] opaque resetProbe : BaseIO Unit

/-- The MT bit the bench cell sampled between the mark and the append of the push just made. -/
@[extern "np_pinned_probe_push_mt_sample"] opaque pushMtSample : BaseIO UInt64

/-- The cell-mutex acquisitions counted at the cell's own acquisition point since the last reset. -/
@[extern "np_pinned_probe_lock_attempts"] opaque lockAttempts : BaseIO UInt64

/-- Reset the bench-only acquisition counter once the holder owns the submission mutex. -/
@[extern "np_pinned_probe_reset_lock_attempts"] opaque resetLockAttempts : BaseIO Unit

@[extern "np_pinned_probe_is_mt"] opaque isMt {α : Type} (o : @& α) : BaseIO UInt64

@[extern "np_pinned_probe_rc"] opaque rcOf {α : Type} (o : @& α) : BaseIO UInt64

/-- The benchmark build's copy of the cell, exported under its own symbol names. Its owner and admitted-foreign
pushes sample the payload's `lean_is_mt` state between the mark and the append, which `pushMtSample` reads. The
library and `--measure` bind the production copy instead, and that copy has no sample. A `BenchCell` is an
external object of the bench build's own class, so it is never mixed with a `Runtime.PinnedCell`. -/
opaque BenchCell : Type

@[extern "np_pinned_bench_cell_new"] opaque BenchCell.new : IO BenchCell

@[extern "np_pinned_bench_cell_push_owner"] opaque BenchCell.pushOwner {α : Type} (cell : @& BenchCell)
  (item : α) : BaseIO Unit

@[extern "np_pinned_bench_cell_try_push_foreign"] opaque BenchCell.tryPushForeign {α : Type}
  (cell : @& BenchCell) (item : α) : BaseIO UInt64

@[extern "np_pinned_bench_cell_take"] opaque BenchCell.take {α : Type} (cell : @& BenchCell) :
  BaseIO (Option α)

@[extern "np_pinned_bench_cell_depth"] opaque BenchCell.depth (cell : @& BenchCell) : BaseIO UInt64

@[extern "np_pinned_bench_cell_close"] opaque BenchCell.closeAdmission (cell : @& BenchCell) : BaseIO Unit

@[extern "np_pinned_bench_cell_destroy"] opaque BenchCell.destroy (cell : @& BenchCell) : BaseIO Unit

@[extern "np_pinned_bench_cell_is_destroyed"] opaque BenchCell.isDestroyed (cell : @& BenchCell) :
  BaseIO UInt64

/-- The marking control: an external whose `foreach` counts visits. -/
opaque VisitControl : Type

@[extern "np_pinned_probe_visit_new"] opaque VisitControl.new : IO VisitControl

@[extern "np_pinned_probe_mark_persistent"] opaque markPersistent {α : Type} (o : α) : BaseIO Unit

@[extern "np_pinned_probe_visits"] opaque visits : BaseIO UInt64

/-- A test-only single-threaded shell of the bench cell class, so marking it traverses the class's `foreach`
rather than short-circuiting on an already-marked shell. -/
@[extern "np_pinned_probe_unmarked_shell_new"] opaque unmarkedShellNew : IO BenchCell

/-- Append an unmarked payload to the test-only shell. Never used on a runtime cell. -/
@[extern "np_pinned_probe_queue_unmarked"] opaque queueUnmarked {α : Type} (c : @& BenchCell)
  (item : α) : BaseIO Unit

/-- A test-only multi-threaded mark, for traversing the deliberately single-threaded shell. -/
@[extern "np_pinned_probe_mark_mt"] opaque markMt {α : Type} (o : @& α) : BaseIO Unit

@[extern "np_pinned_probe_hold_submission"] opaque holdSubmission (c : @& BenchCell) : BaseIO Unit

@[extern "np_pinned_probe_release_submission"] opaque releaseSubmission (c : @& BenchCell) :
  BaseIO Unit

private def takeTag (cell : BenchCell) (expected : UInt64) : IO Bool := do
  let taken ← BenchCell.take (α := ProbePayload) cell
  match taken with
  | none => return false
  | some p => return (← ProbePayload.tag p) == expected

/-- An owner append whose payload alias is dropped before the caller reads the counters, so the counted release
is the cell's transfer only. -/
private def ownerPushPayload (cell : BenchCell) (tag : UInt64) : IO UInt64 := do
  let p ← ProbePayload.new tag
  BenchCell.pushOwner cell p
  pushMtSample

/-- A foreign append with the admission and the pre-ownership MT reading. -/
private def foreignPushPayload (cell : BenchCell) (tag : UInt64) : IO (UInt64 × UInt64) := do
  let p ← ProbePayload.new tag
  let admitted ← BenchCell.tryPushForeign cell p
  let mt ← pushMtSample
  return (admitted, mt)

private def ownerAcceptedCase : IO (UInt64 × Bool × Nat) := do
  let cell ← BenchCell.new
  let mt ← ownerPushPayload cell 1
  let got ← takeTag cell 1
  let releases ← payloadFinalizers
  return (mt, got, releases.toNat)

private def foreignAcceptedCase : IO (Bool × UInt64 × Bool × Nat) := do
  let cell ← BenchCell.new
  let (admitted, mt) ← foreignPushPayload cell 2
  let got ← takeTag cell 2
  let releases ← payloadFinalizers
  return (admitted != 0, mt, got, releases.toNat)

/-- A refused foreign push: the payload is not marked, the call consumes exactly its owned reference, and the
caller's retained alias still reads the object with the same positive net count. -/
private def foreignRefusedCase : IO (Nat × Nat × Nat × Nat × Nat × String) := do
  let cell ← BenchCell.new
  BenchCell.closeAdmission cell
  let p ← ProbePayload.new 3
  let preMt ← isMt p
  let rcBefore ← rcOf p
  let admitted ← BenchCell.tryPushForeign cell p
  let postMt ← isMt p
  let rcAfter ← rcOf p
  let readable ← ProbePayload.tag p
  return (admitted.toNat, preMt.toNat, postMt.toNat, rcBefore.toNat, rcAfter.toNat,
    if readable == 3 then "1" else "0")

/-- The lean_is_mt control: a fresh object is ST, and an object marked by the cell's owner path is MT. -/
private def markControl : IO (Nat × Nat) := do
  let cell ← BenchCell.new
  let p ← ProbePayload.new 4
  let negative ← isMt p
  let _ := p
  let q ← ProbePayload.new 5
  BenchCell.pushOwner cell q
  let positive ← isMt q
  return (positive.toNat, negative.toNat)

/-- The marking-traversal control, affirmative and negative in one run.

`lean_mark_persistent` of the visit-counted external traverses it, so that object's `foreach` runs exactly once
(`controlVisits`). The negative half uses a test-only shell of the production cell class that is left
single-threaded, and queues a still-single-threaded visit-counted payload in it without marking: marking the
shell multi-threaded then necessarily traverses the production class's `foreach`, and that class reports
nothing, so the payload is neither marked nor visited and the count stays at one (`afterCellMarkVisits`). A
class traversal that forwarded the payload would have marked it and run its `foreach`, so the premises checked
below separate an empty traversal from one that never ran. The production push, which always marks before it
appends, is not used by the negative half. -/
private def foreachControl : IO (Nat × Nat × Bool) := do
  let control ← VisitControl.new
  markPersistent control
  let before ← visits
  let shell ← unmarkedShellNew
  let shellMtBefore ← isMt shell
  let sensitive ← VisitControl.new
  queueUnmarked shell sensitive
  let sensitiveMtBefore ← isMt sensitive
  markMt shell
  let shellMtAfter ← isMt shell
  let sensitiveMtAfter ← isMt sensitive
  let after ← visits
  -- The shell was single-threaded and became marked, so its class traversal ran; the queued payload was still
  -- single-threaded, so a traversal that forwarded it would have marked and visited it.
  let staged := shellMtBefore == 0 && shellMtAfter == 1 && sensitiveMtBefore == 0 &&
    sensitiveMtAfter == 0
  return (before.toNat, after.toNat, staged)

private def markingRun : IO UInt32 := do
  -- Each case starts from zeroed counters and reads its own release count before the next case begins.
  resetProbe
  let (ownerMt, ownerTaken, ownerReleases) ← ownerAcceptedCase
  resetProbe
  let (foreignAdmitted, foreignMt, foreignTaken, foreignReleases) ← foreignAcceptedCase
  resetProbe
  let (refusedAdmission, preMt, postMt, rcBefore, rcAfter, aliasReadable) ← foreignRefusedCase
  resetProbe
  let (controlPositive, controlNegative) ← markControl
  resetProbe
  let (controlVisits, afterCellMarkVisits, controlStaged) ← foreachControl

  let ownerOk := ownerMt == 1 && ownerTaken && ownerReleases == 1
  let foreignOk := foreignAdmitted && foreignMt == 1 && foreignTaken && foreignReleases == 1
  let refusedOk := refusedAdmission == 0 && preMt == 0 && postMt == 0 && rcBefore > 0 &&
    rcAfter == rcBefore && aliasReadable == "1"
  let controlOk := controlPositive == 1 && controlNegative == 0

  if !ownerOk then
    return ← setupError "the owner-accepted payload was not marked before C ownership, taken once, or released once"
  if !foreignOk then
    return ← setupError "the foreign-accepted payload was not marked before C ownership, taken once, or released once"
  if !refusedOk then
    return ← setupError "the refused payload was not ST before and after or had no live reference"
  if !controlOk then
    return ← setupError "lean_is_mt did not separate a marked object from an unmarked one"
  if controlVisits != 1 || !controlStaged then
    return ← setupError
      "the traversal control did not stage a live cell with a traversal-sensitive queued payload"

  say "pplnative|case=owner-accepted|admission=accepted|payloadMt=1|taken=1|releaseCount=1|done=1"
  say "pplnative|case=foreign-accepted|admission=accepted|payloadMt=1|taken=1|releaseCount=1|done=1"
  say s!"pplnative|case=foreign-refused|admission=refused|preMt={preMt}|postMt={postMt}|rcBefore={rcBefore}|rcAfter={rcAfter}|aliasReadable={aliasReadable}|done=1"
  say s!"pplnative|case=mark-control|marker=lean_is_mt|positive={controlPositive}|negative={controlNegative}|done=1"
  say s!"pplnative|case=foreach-control|controlVisits={controlVisits}|afterCellMarkVisits={afterCellMarkVisits}|done=1"
  if afterCellMarkVisits != 1 then return 1
  return 0

/-- Owner-exit destruction: one explicit destroy releases the queued reference once, a second is a no-op, and
the shell finalizer that follows changes nothing. The cell is dropped inside the case, so the caller reads the
post-finalizer payload count and the bench copy's own shell-finalizer count. The shell-finalizer count is read
before the cell's last use, so the decref that runs the shell finalizer comes after it: the control must be zero
until that finalizer runs. -/
private def ownerDestroyCase : IO (UInt64 × Nat × Nat × Nat × UInt64) := do
  let cell ← BenchCell.new
  let mt ← ownerPushPayload cell 7
  BenchCell.destroy cell
  let afterDestroy ← payloadFinalizers
  BenchCell.destroy cell
  let afterSecond ← payloadFinalizers
  let shellFinalizersBeforeDrop ← cellFinalizers
  let tomb ← BenchCell.isDestroyed cell
  return (mt, afterDestroy.toNat, afterSecond.toNat, tomb.toNat, shellFinalizersBeforeDrop)

private def lifecycleRun : IO UInt32 := do
  resetProbe
  let (mt, afterDestroy, afterSecond, tombstone, shellFinalizersBeforeDrop) ← ownerDestroyCase
  let afterShell ← payloadFinalizers
  let cellCalls ← cellFinalizers
  say s!"pplnative|case=owner-destroy|admission=accepted|payloadMt={mt}|destroyed=1|tombstone={tombstone}|secondDestroy={if afterSecond == afterDestroy then "noop" else "again"}|payloadRefDrop={afterDestroy}|payloadFinalizersAfterDestroy={afterDestroy}|payloadFinalizersAfterShellFinalizer={afterShell}|cellFinalizerCalls={cellCalls}|done=1"
  if mt != 1 then
    return ← setupError "the destroyed cell's payload was not marked before C ownership"
  if tombstone != 1 || afterDestroy != 1 || afterSecond != 1 || afterShell != 1 || cellCalls != 1 ||
      shellFinalizersBeforeDrop != 0 then
    return 1
  return 0

/-- Start hook throws before the carrier adopts its loop: no owner teardown runs, and the shell finalizer must
reclaim the accepted payload. -/
private structure StartHookResult where
  admission   : Nat
  payloadMt   : UInt64
  hookOutcome : String

private def acceptanceNat : Sched.Executor.PinnedAdmission → Nat
  | .accepted => 1
  | .refused  => 0

private def startHookCase : IO StartHookResult := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let p ← ProbePayload.new 10
  -- The payload is held in a runtime ref the action reads: a direct closure capture of a borrowed payload can be
  -- released with the action's own environment, while the ref keeps the accepted item's graph the payload's
  -- owner until the item is released. The item is non-persistent because the ref is runtime-created.
  let slot ← IO.mkRef (some p)
  let item := LeanIn.Task.Item.ofAction (do
    let v ← slot.get
    match v with
    | some q => let _ ← ProbePayload.tag q; pure ()
    | none => pure ())
  let admission ← e.tryPushPinnedRaw 0 item
  let payloadMt ← isMt item
  let carriers ← Runtime.startCarriersWith e 0 1 (fun _ => throw (IO.userError "bench: the start hook failed"))
  let hookOutcome ←
    try
      carriers.join
      pure "ok"
    catch err => pure (errorKind err)
  return { admission := acceptanceNat admission, payloadMt := payloadMt, hookOutcome := hookOutcome }

/-- A never-started worker that the caller stops: admission closes, no owner loop exists to drain. -/
private structure UnstartedResult where
  admission     : Nat
  payloadMt     : UInt64
  stopRequested : Nat

private def unstartedCase : IO UnstartedResult := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let p ← ProbePayload.new 11
  let slot ← IO.mkRef (some p)
  let item := LeanIn.Task.Item.ofAction (do
    let v ← slot.get
    match v with
    | some q => let _ ← ProbePayload.tag q; pure ()
    | none => pure ())
  let admission ← e.tryPushPinnedRaw 0 item
  let payloadMt ← isMt item
  e.stop
  return { admission := acceptanceNat admission, payloadMt := payloadMt, stopRequested := 1 }

/-- The owner item throws after the first take; the second accepted item stays queued, no stop is published, and
the abandoned cell's finalizer must release the pending reference. -/
private structure UnreachedResult where
  firstAdmission   : Nat
  pendingAdmission : Nat
  firstPayloadMt   : UInt64
  pendingPayloadMt : UInt64
  firstTaken       : Nat
  firstAction      : String
  joinOutcome      : String
  pendingCount     : Nat
  finalizersAtJoin : Nat

private def unreachedCase : IO UnreachedResult := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let fired ← IO.mkRef false
  let p1 ← ProbePayload.new 12
  let p2 ← ProbePayload.new 13
  let slot1 ← IO.mkRef (some p1)
  let slot2 ← IO.mkRef (some p2)
  let first := LeanIn.Task.Item.ofAction (do
    fired.set true
    let v ← slot1.get
    match v with
    | some q => let _ ← ProbePayload.tag q; pure ()
    | none => pure ()
    throw (IO.userError "bench: the owner item threw"))
  let pending := LeanIn.Task.Item.ofAction (do
    let v ← slot2.get
    match v with
    | some q => let _ ← ProbePayload.tag q; pure ()
    | none => pure ())
  let firstAdmission ← e.tryPushPinnedRaw 0 first
  let pendingAdmission ← e.tryPushPinnedRaw 0 pending
  let firstPayloadMt ← isMt first
  let pendingPayloadMt ← isMt pending
  let carriers ← Runtime.startCarriers e 1
  let (joinOutcome, firstAction) ←
    try
      carriers.join
      pure ("ok", "none")
    catch err => pure (( "error" : String), errorKind err)
  let firedNow ← fired.get
  let firstTaken := if firedNow then 1 else 0
  -- The baseline is read before the snapshot: the snapshot is the executor's last use, so Lean consumes it there
  -- and its cell finalizer (the fallback under test) runs inside that call. Reading the baseline first keeps the
  -- pending reference on the after side of the difference this case reports.
  let finalizersAtJoin ← payloadFinalizers
  let snapshot ← e.snapshot
  return { firstAdmission := acceptanceNat firstAdmission,
           pendingAdmission := acceptanceNat pendingAdmission,
           firstPayloadMt := firstPayloadMt, pendingPayloadMt := pendingPayloadMt,
           firstTaken := firstTaken, firstAction := firstAction, joinOutcome := joinOutcome,
           pendingCount := snapshot.pinned.headD 0,
           finalizersAtJoin := finalizersAtJoin.toNat }

/-- One allocation after a case returns flushes the runtime's deferred RC deletion list, so the counted
finalizers that ran during the case's scope teardown are observable before the counters are read. -/
private def flushDeletions : IO Unit := do
  let _ ← IO.mkRef (0 : Nat)
  pure ()

private def lifecycleFallbackRun : IO UInt32 := do
  resetProbe
  let start ← startHookCase
  flushDeletions
  let startFinalizers ← payloadFinalizers

  resetProbe
  let unstarted ← unstartedCase
  flushDeletions
  let unstartedFinalizers ← payloadFinalizers

  resetProbe
  let unreached ← unreachedCase
  flushDeletions
  let unreachedFinalizers ← payloadFinalizers
  let pendingFinalizers := unreachedFinalizers.toNat - unreached.finalizersAtJoin

  -- The fallback cleanup is observed through the probe payload it releases. On these staged paths no explicit
  -- destroy and no owner teardown ran, so a released payload is the external finalizer releasing the cell's
  -- queued reference. That is payload-reference evidence, not a shell-finalizer count: the table reports only the
  -- payload witnesses, and Memcheck covers the native free the record cannot see.
  say s!"pplnative|case=fallback-start-hook|admission={admissionOfNat start.admission}|payloadMt={start.payloadMt}|hookOutcome={start.hookOutcome}|ownerLoopEntered=0|ownerTeardownReached=0|explicitDestroy=0|payloadRefDrop={startFinalizers.toNat}|payloadFinalizers={startFinalizers.toNat}|done=1"
  say s!"pplnative|case=fallback-unstarted-stopped|admission={admissionOfNat unstarted.admission}|payloadMt={unstarted.payloadMt}|workerStarted=0|stopRequested={unstarted.stopRequested}|ownerTeardownReached=0|explicitDestroy=0|payloadRefDrop={unstartedFinalizers.toNat}|payloadFinalizers={unstartedFinalizers.toNat}|done=1"
  say s!"pplnative|case=fallback-unreached-owner-teardown|trigger=work-item-throw|firstAdmission={admissionOfNat unreached.firstAdmission}|pendingAdmission={admissionOfNat unreached.pendingAdmission}|firstPayloadMt={unreached.firstPayloadMt}|pendingPayloadMt={unreached.pendingPayloadMt}|firstTaken={unreached.firstTaken}|firstAction={unreached.firstAction}|joinOutcome={unreached.joinOutcome}|stopRequested=0|ownerLoopEntered=1|ownerTeardownReached=0|explicitDestroy=0|pendingCountAfterThrow={unreached.pendingCount}|pendingRefDrop={pendingFinalizers}|pendingPayloadFinalizers={pendingFinalizers}|done=1"

  if start.admission != 1 || start.payloadMt != 1 || start.hookOutcome != "userError" then
    return ← setupError "the start-hook case did not stage a carrier that failed before its loop"
  if unstarted.admission != 1 || unstarted.payloadMt != 1 then
    return ← setupError "the unstarted case did not stage an accepted, marked payload"
  if unreached.firstAdmission != 1 || unreached.pendingAdmission != 1 ||
      unreached.firstPayloadMt != 1 || unreached.pendingPayloadMt != 1 then
    return ← setupError "the unreached-teardown case did not stage two accepted, marked items"
  if startFinalizers != 1 || unstartedFinalizers != 1 ||
      unreached.firstTaken != 1 || unreached.firstAction != "userError" ||
      unreached.joinOutcome != "error" ||
      unreached.pendingCount != 1 || pendingFinalizers != 1 then
    return 1
  return 0

/-- One owner-thread operation against the actual cell while a test-owned producer holds the real submission
mutex. The holder acquires the mutex, signals `held`, waits on the `ready` barrier while the counter is reset
from inside the critical section, and then watches the cell's own acquisition counter: an observed attempt
releases the holder immediately (so a wrong implementation completes instead of hanging), and a zero-attempt
result means the holder was still inside the critical section when the operation returned. -/
private def oneLockCase (cell : BenchCell) (case : String) (op : IO Unit) :
    IO (Bool × Nat × Nat) := do
  let held ← IO.Promise.new (α := Unit)
  let ready ← IO.Promise.new (α := Unit)
  let opDone ← IO.mkRef false
  let holderReleased ← IO.mkRef false
  let holder ← IO.asTask (do
      holdSubmission cell
      held.resolve ()
      let _ := ready.result?.get
      let mut go := true
      while go do
        if (← lockAttempts) != 0 then
          holderReleased.set true
          go := false
        else if (← opDone.get) then
          holderReleased.set true
          go := false
        else
          IO.sleep 0
      releaseSubmission cell) Task.Priority.dedicated
  let _ := held.result?.get
  resetLockAttempts
  ready.resolve ()
  op
  let attempts ← lockAttempts
  let releasedBefore ← holderReleased.get
  opDone.set true
  match ← IO.wait holder with
  | .ok _ => pure ()
  | .error err => throw err
  let completed := if attempts == 0 && !releasedBefore then 1 else 0
  let attemptField := if attempts == 0 then 0 else 1
  let ok := attemptField == 0 && completed == 1
  say s!"ppllock|case={case}|mutexHeld=1|attempts={attemptField}|completedWhileHeld={completed}|done=1"
  return (ok, attemptField, completed)

private def ownerLockRun : IO UInt32 := do
  resetProbe
  let cell ← BenchCell.new
  let (pushOk, _, _) ← oneLockCase cell "owner-push" (do
      let p ← ProbePayload.new 20
      BenchCell.pushOwner cell p)
  let taken ← BenchCell.take (α := ProbePayload) cell
  let depth ← BenchCell.depth cell
  if taken.isNone || depth != 0 then
    return ← setupError "the owner-push case did not empty the cell before the empty-take case"
  let (takeOk, _, _) ← oneLockCase cell "empty-take" (do
      let taken ← BenchCell.take (α := ProbePayload) cell
      unless taken.isNone do
        throw (IO.userError "bench: the empty-take case found an item"))
  if !pushOk || !takeOk then return 1
  return 0

private def stressRun : IO UInt32 := do
  resetProbe
  let producers := 4
  let perProducer := 10000
  let requested := producers * perProducer
  let cell ← BenchCell.new
  let gate ← IO.Promise.new (α := Unit)
  let acceptedRef ← IO.mkRef (0 : Nat)
  let doneRef ← IO.mkRef (0 : Nat)
  let tasks ← (List.range producers).mapM fun producer =>
    IO.asTask (do
        let _ := gate.result?.get
        let mut accepted : Nat := 0
        for seq in List.range perProducer do
          let p ← ProbePayload.new (UInt64.ofNat (producer * perProducer + seq))
          let ok ← BenchCell.tryPushForeign cell p
          if ok != 0 then accepted := accepted + 1
        acceptedRef.modify (fun n => n + accepted)
        doneRef.modify (fun n => n + 1)) Task.Priority.dedicated
  gate.resolve ()
  let nextRef ← IO.mkRef (#[0, 0, 0, 0] : Array Nat)
  let mut delivered : Nat := 0
  let mut unique : Nat := 0
  let mut duplicates : Nat := 0
  let mut missing : Nat := 0
  let mut fifoViolations : Nat := 0
  let mut go := true
  while go do
    match ← BenchCell.take (α := ProbePayload) cell with
    | some p =>
        let tag := (← ProbePayload.tag p).toNat
        delivered := delivered + 1
        let producer := tag / perProducer
        let seq := tag % perProducer
        if producer < producers then
          let next ← nextRef.get
          let expected := next[producer]!
          if seq == expected then
            nextRef.set (next.set! producer (seq + 1))
            unique := unique + 1
          else if seq < expected then
            duplicates := duplicates + 1
          else
            fifoViolations := fifoViolations + 1
            missing := missing + (seq - expected)
            nextRef.set (next.set! producer (seq + 1))
            unique := unique + 1
        else
          duplicates := duplicates + 1
    | none =>
        if (← doneRef.get) == producers then go := false
        else IO.sleep 0
  let next ← nextRef.get
  for producer in [:producers] do
    missing := missing + (perProducer - next[producer]!)
  for task in tasks do
    match ← IO.wait task with
    | .ok _ => pure ()
    | .error err => throw err
  let accepted ← acceptedRef.get
  let finalizers ← payloadFinalizers
  say s!"pplstress|producerCount={producers}|itemsPerProducer={perProducer}|requested={requested}|accepted={accepted}|delivered={delivered}|unique={unique}|duplicates={duplicates}|missing={missing}|fifoViolations={fifoViolations}|payloadFinalizers={finalizers}|done=1"
  if accepted != requested || delivered != requested || unique != requested || duplicates != 0 ||
      missing != 0 || fifoViolations != 0 || finalizers != UInt64.ofNat requested then
    return 1
  return 0

/-! ## The paired mechanism measurement

The reference adapter reproduces the base revision's per-worker mutex-backed pinned lane in-process: a
`Std.Mutex` over a two-list FIFO with the base lane's `prefer` and `taken` fields, a readiness `AtomicUInt64`
outside that lock, an admission `AtomicUInt64`, and a shared cell with a `parked` count and a `Std.Condvar`
whose park re-checks the readiness word under the shared lock in the base order. It is a mechanism reference,
not the base revision and not a whole-revision comparison: the pool, the shared list, the stop path and the
owner-poll sink are absent, so only the pinned lane and its park are reconstructed.

The candidate is the native cell. Both sides are driven with scalar `Nat` identities so the paired difference
isolates the queue and lock mechanics rather than payload allocation; the candidate still calls `lean_mark_mt`
on every insertion, as the production path does.

The workloads are fixed: 10,000 owner-continuation deliveries; 10,000 foreign deliveries from four producers
(2,500 each) with producer-delivery and bulk-completion spans; 100 parked handoff cycles; and 100 timer
handoff cycles. Each workload is warmed once per side, then measured in 30 interleaved pairs, alternating which
side runs first. Every raw pair is printed. A ratio row is the median of the 30 same-workload per-pair candidate
ns/item ÷ reference ns/item values, in multiplier units. No threshold is asserted.

`parked-handoff` uses the actual parked state as its trigger, once per item. Each cycle the owner takes, finds
nothing, and parks in `Executor.waitForWork` (the candidate) or the replica's base-order park; a producer thread
waits until the executor's `parked` reading or the replica's `parked` count is non-zero, performs exactly one
push through `Executor.tryPushPinnedRaw` or the replica's base foreign push, and waits for the owner's
acknowledgement of that take before starting the next cycle. The exact broadcast count (100), the per-cycle
acknowledgements, the parked count's return to zero and the delivered ID set are the witnesses that all 100
pushes found a genuinely parked owner rather than a poll loop.

`timer-handoff` arms one real one-shot per item on the runtime's own timing wheel with `Io.liveSchedule` from
the producer thread, which owns no carrier loop, so every arm lands on the default context's wheel and the
default pump thread invokes that item's fire callback. Each callback sets `t0` and then performs exactly one
push through `Executor.tryPushPinnedRaw` (candidate) or the replica's base foreign push (reference); the owner is
already parked, so the exact broadcast count and the delivered IDs are the same witnesses as the parked
workload, and the per-cycle spans are summed. The pair carries `route=fire-to-push` for the candidate and
`route=base-replica` for the reference, and omits the common generic `resumeShared -> carrier continuation` hop
both sides would pay. The claim is scoped to the timer fire, the pinned push and the parked owner wake plus take,
not to the full end-to-end timer continuation. The `armedOffCarrier` row witness requires every arming thread to
own no carrier loop, and `pumpCallback` requires every fire thread to be the one `Io.pumpTid?` names and to own
no carrier loop; a fire on a carrier loop or on the thread that parked fails the row.

Neither handoff workload polls the lane with `IO.sleep 0`, and neither uses a pre-sleep as a timer surrogate.
The bounded wait for the `parked` reading stages the park outside the measured span; it observes the actual
parked state, which is the trigger, rather than standing in for the wake mechanism. A batch that does not stage
exactly 100 cycles, an exact 100 broadcast count, a parked count back at zero and the full delivered ID set is a
setup failure (exit 2) and emits no measurement row. -/

/-- The base lane's two-list FIFO, with the base revision's `prefer` and `taken` fields. `pop` refills `front`
from `back` once and clears `prefer`, exactly as the base lane does. -/
private structure BaseLaneState where
  front  : List Nat := []
  back   : List Nat := []
  prefer : Bool := true
  taken  : Nat := 0

namespace BaseLaneState

private def isEmpty (s : BaseLaneState) : Bool := s.front.isEmpty && s.back.isEmpty

private def push (s : BaseLaneState) (x : Nat) : BaseLaneState := { s with back := x :: s.back }

private def pop (s : BaseLaneState) : Option (Nat × BaseLaneState) :=
  match s.front with
  | x :: rest => some (x, { s with front := rest, prefer := false, taken := s.taken + 1 })
  | [] =>
    match s.back.reverse with
    | [] => none
    | x :: rest =>
        some (x, { s with front := rest, back := [], prefer := false, taken := s.taken + 1 })

end BaseLaneState

/-- The base revision's shared cell, reduced to what its pinned park reads and its foreign push counts. -/
private structure BaseShared where
  /-- Waiters parked now, recorded once per wait. -/
  parked     : Nat := 0
  /-- Foreign enqueues that found a parked waiter and issued the broadcast. -/
  broadcasts : Nat := 0

/-- The base revision's pinned lane: one mutex over the two-list FIFO, a readiness word and an admission word
outside every lock, and the shared parked cell with its condition variable. -/
private structure BaseLane where
  lane      : Std.Mutex BaseLaneState
  ready     : LeanIn.Runtime.AtomicUInt64
  admission : LeanIn.Runtime.AtomicUInt64
  shared    : Std.Mutex BaseShared
  cv        : Std.Condvar

private def BaseLane.new : IO BaseLane :=
  return { lane      := ← Std.Mutex.new ({} : BaseLaneState)
           ready     := ← LeanIn.Runtime.AtomicUInt64.new 0
           admission := ← LeanIn.Runtime.AtomicUInt64.new 0
           shared    := ← Std.Mutex.new ({} : BaseShared)
           cv        := ← Std.Condvar.new }

/-- The base revision's owner push: one lane transaction and nothing else. -/
private def BaseLane.pushOwner (l : BaseLane) (x : Nat) : IO Unit :=
  l.lane.atomically do set ((← get).push x)

/-- The base revision's foreign push: admission inside the lane section, the append and the release store of
the readiness word, then the shared cell only to count and broadcast when a waiter is parked. -/
private def BaseLane.tryPushForeign (l : BaseLane) (x : Nat) : IO Bool := do
  let admitted ← l.lane.atomically do
    let closed ← LeanIn.Runtime.AtomicUInt64.loadAcquire l.admission
    if closed ≠ 0 then
      return false
    else
      set ((← get).push x)
      LeanIn.Runtime.AtomicUInt64.storeRelease l.ready 1
      return true
  if admitted then
    l.shared.atomically do
      let s ← get
      if 0 < s.parked then
        set { s with broadcasts := s.broadcasts + 1 }
        l.cv.notifyAll
    return true
  else
    return false

/-- The base revision's pop: a store release of the readiness word in the lane section when the pop leaves the
lane empty. -/
private def BaseLane.pop (l : BaseLane) : IO (Option Nat) :=
  l.lane.atomically do
    let lane ← get
    match lane.pop with
    | none =>
        LeanIn.Runtime.AtomicUInt64.storeRelease l.ready 0
        return none
    | some (x, rest) =>
        if rest.isEmpty then
          LeanIn.Runtime.AtomicUInt64.storeRelease l.ready 0
        set rest
        return some x

private def BaseLane.isEmpty (l : BaseLane) : IO Bool :=
  l.lane.atomically do pure (← get).isEmpty

/-- The base revision's park: refuse while the lane holds anything, otherwise record one waiter under the
shared lock, re-check the readiness word there with an acquire load, and wait on the condition variable. The
recorded count is decremented once on release, exactly as the base `recorded` ref does. -/
private def BaseLane.park (l : BaseLane) : IO Bool := do
  if !(← l.isEmpty) then return false
  else
    let recorded ← IO.mkRef false
    l.shared.atomicallyOnce l.cv
      (pred := do
        let word ← LeanIn.Runtime.AtomicUInt64.loadAcquire l.ready
        if word ≠ 0 then
          return true
        else
          let already ← recorded.get
          if !already then
            modify (fun s => { s with parked := s.parked + 1 })
            recorded.set true
          return false)
      (k := do
        if ← recorded.get then
          modify (fun s => { s with parked := if 0 < s.parked then s.parked - 1 else 0 })
          recorded.set false)
    return true

/-- One reading of the replica's parked state, broadcast count and lane depth/take count. -/
private structure BaseView where
  parked     : Nat
  broadcasts : Nat
  depth      : Nat
  taken      : Nat

private def BaseLane.observe (l : BaseLane) : IO BaseView := do
  let (depth, taken) ← l.lane.atomically do
    let s ← get
    return (s.front.length + s.back.length, s.taken)
  let s ← l.shared.atomically do pure (← get)
  return { parked := s.parked, broadcasts := s.broadcasts, depth := depth, taken := taken }

/-- Wait for the actual parked state of the base replica. A bounded setup observation outside the measured
span: the handoff is triggered by the park itself, not by this wait. -/
private def BaseLane.waitParked (l : BaseLane) : IO Unit := do
  let mut waited := 0
  while waited < 5000 do
    if (← l.shared.atomically do pure (← get).parked) > 0 then return
    IO.sleep 1
    waited := waited + 1
  IO.eprintln "bench: setup error: the base replica owner did not park"
  (← IO.getStderr).flush
  IO.Process.exit 2

/-- Wait for the actual parked reading of the candidate executor. A bounded setup observation outside the
measured span. -/
private def executorWaitParked (e : Sched.Executor LeanIn.Task.Item 256) : IO Unit := do
  let mut waited := 0
  while waited < 5000 do
    if (← e.observe).2 > 0 then return
    IO.sleep 1
    waited := waited + 1
  IO.eprintln "bench: setup error: the executor owner did not park"
  (← IO.getStderr).flush
  IO.Process.exit 2

/-- A bound on a handoff batch that does not complete all its cycles. An incomplete batch is not a
measurement, so it is reported as a setup failure. -/
private def handoffWatchdog (doneRef : IO.Ref Bool) (what : String) : IO Unit := do
  let mut waited := 0
  while waited < 5000 && !(← doneRef.get) do
    IO.sleep 10
    waited := waited + 10
  unless ← doneRef.get do
    IO.eprintln s!"bench: setup error: {what} did not complete its handoff cycles within 5000 ms"
    (← IO.getStderr).flush
    IO.Process.exit 2

private def insertSorted (x : Float) : List Float → List Float
  | [] => [x]
  | y :: ys => if x ≤ y then x :: y :: ys else y :: insertSorted x ys

private def sortFloats : List Float → List Float
  | [] => []
  | x :: xs => insertSorted x (sortFloats xs)

private def median (xs : List Float) : Float :=
  let sorted := sortFloats xs
  let n := sorted.length
  if n == 0 then 0
  else if n % 2 == 1 then sorted.getD (n / 2) 0
  else (sorted.getD (n / 2 - 1) 0 + sorted.getD (n / 2) 0) / 2

private def nsPer (elapsed items : Nat) : Float :=
  (elapsed.toFloat) / (items.toFloat)

private def bit (b : Bool) : String := if b then "1" else "0"

private def sayPair (workload order mechanism : String) (pair items elapsed : Nat) (extra : String) :
    IO Unit := do
  let perItem := nsPer elapsed items
  say s!"pplmeasure|workload={workload}|pair={pair}|order={order}|mechanism={mechanism}|items={items}|elapsedNs={elapsed}|nsPerItem={perItem}|{extra}done=1"

private def sayRatio (workload metric : String) (value : Float) : IO Unit :=
  say s!"pplmeasure|workload={workload}|metric={metric}|unit=multiplier|construction=median of 30 same-workload per-pair candidate ns/item / reference ns/item|value={value}"

/-- One owner-continuation batch on the reference adapter. -/
private def ownerReferenceBatch (items : Nat) : IO Nat := do
  let lane ← BaseLane.new
  let t0 ← IO.monoNanosNow
  for i in List.range items do lane.pushOwner i
  let mut taken := 0
  for _ in List.range items do
    match ← lane.pop with
    | some _ => taken := taken + 1
    | none => pure ()
  let t1 ← IO.monoNanosNow
  unless taken == items do throw (IO.userError s!"bench: reference owner batch drained {taken} of {items}")
  return t1 - t0

/-- One owner-continuation batch on the native cell. -/
private def ownerCandidateBatch (items : Nat) : IO Nat := do
  let cell ← Runtime.PinnedCell.new
  let t0 ← IO.monoNanosNow
  for i in List.range items do Runtime.PinnedCell.pushOwner cell (i : Nat)
  let mut taken := 0
  for _ in List.range items do
    match ← Runtime.PinnedCell.take (α := Nat) cell with
    | some _ => taken := taken + 1
    | none => pure ()
  let t1 ← IO.monoNanosNow
  unless taken == items do throw (IO.userError s!"bench: candidate owner batch drained {taken} of {items}")
  Runtime.PinnedCell.destroy cell
  return t1 - t0

private def measureOwner : IO UInt32 := do
  let items := 10000
  let _ ← ownerReferenceBatch items
  let _ ← ownerCandidateBatch items
  let mut ratios : List Float := []
  for pair in List.range 30 do
    let referenceFirst := pair % 2 == 0
    let order := if referenceFirst then "reference-first" else "candidate-first"
    let (refNs, candNs) : Nat × Nat ←
      if referenceFirst then do
        let r ← ownerReferenceBatch items
        let c ← ownerCandidateBatch items
        pure (r, c)
      else do
        let c ← ownerCandidateBatch items
        let r ← ownerReferenceBatch items
        pure (r, c)
    sayPair "owner-continuation" order "reference" pair items refNs ""
    sayPair "owner-continuation" order "candidate" pair items candNs ""
    ratios := ratios ++ [nsPer candNs items / nsPer refNs items]
  sayRatio "owner-continuation" "owner" (median ratios)
  return 0

/-- One foreign-bulk batch, four producers of `perProducer` each, validated by ID and per-producer order. -/
private structure BulkResult where
  producerElapsed : Nat
  bulkElapsed     : Nat

private def bulkReference (perProducer : Nat) : IO BulkResult := do
  let lane ← BaseLane.new
  let producers := 4
  let gate ← IO.Promise.new (α := Unit)
  let finishes ← IO.mkRef (#[0, 0, 0, 0] : Array Nat)
  let tasks ← (List.range producers).mapM fun producer =>
    IO.asTask (do
        let _ := gate.result?.get
        for seq in List.range perProducer do
          unless ← lane.tryPushForeign (producer * perProducer + seq) do
            throw (IO.userError "bench: the base replica refused a bulk push")
        let now ← IO.monoNanosNow
        finishes.modify (fun a => a.set! producer now)) Task.Priority.dedicated
  let t0 ← IO.monoNanosNow
  gate.resolve ()
  let total := producers * perProducer
  let mut next := #[0, 0, 0, 0]
  let mut delivered := 0
  let mut done := false
  while !done do
    match ← lane.pop with
    | some tag =>
        let producer := tag / perProducer
        let seq := tag % perProducer
        unless producer < producers && seq == next[producer]! do
          throw (IO.userError s!"bench: reference bulk delivered {tag} out of its producer order")
        next := next.set! producer (seq + 1)
        delivered := delivered + 1
        if delivered == total then done := true
    | none => IO.sleep 0
  let t1 ← IO.monoNanosNow
  for task in tasks do
    match ← IO.wait task with
    | .ok _ => pure ()
    | .error err => throw err
  let fin ← finishes.get
  let last := fin.foldl (fun acc t => if t > acc then t else acc) 0
  return ({ producerElapsed := last - t0, bulkElapsed := t1 - t0 } : BulkResult)

private def bulkCandidate (perProducer : Nat) : IO BulkResult := do
  let cell ← Runtime.PinnedCell.new
  let producers := 4
  let gate ← IO.Promise.new (α := Unit)
  let finishes ← IO.mkRef (#[0, 0, 0, 0] : Array Nat)
  let tasks ← (List.range producers).mapM fun producer =>
    IO.asTask (do
        let _ := gate.result?.get
        for seq in List.range perProducer do
          let ok ← Runtime.PinnedCell.tryPushForeign cell (producer * perProducer + seq : Nat)
          unless ok != 0 do throw (IO.userError "bench: a candidate bulk push was refused")
        let now ← IO.monoNanosNow
        finishes.modify (fun a => a.set! producer now)) Task.Priority.dedicated
  let t0 ← IO.monoNanosNow
  gate.resolve ()
  let total := producers * perProducer
  let mut next := #[0, 0, 0, 0]
  let mut delivered := 0
  let mut done := false
  while !done do
    match ← Runtime.PinnedCell.take (α := Nat) cell with
    | some tag =>
        let producer := tag / perProducer
        let seq := tag % perProducer
        unless producer < producers && seq == next[producer]! do
          throw (IO.userError s!"bench: candidate bulk delivered {tag} out of its producer order")
        next := next.set! producer (seq + 1)
        delivered := delivered + 1
        if delivered == total then done := true
    | none => IO.sleep 0
  let t1 ← IO.monoNanosNow
  for task in tasks do
    match ← IO.wait task with
    | .ok _ => pure ()
    | .error err => throw err
  let fin ← finishes.get
  let last := fin.foldl (fun acc t => if t > acc then t else acc) 0
  Runtime.PinnedCell.destroy cell
  return ({ producerElapsed := last - t0, bulkElapsed := t1 - t0 } : BulkResult)

private def measureForeign : IO UInt32 := do
  let perProducer := 2500
  let items := 4 * perProducer
  let _ ← bulkReference perProducer
  let _ ← bulkCandidate perProducer
  let mut producerRatios : List Float := []
  let mut bulkRatios : List Float := []
  for pair in List.range 30 do
    let referenceFirst := pair % 2 == 0
    let order := if referenceFirst then "reference-first" else "candidate-first"
    let (ref, cand) : BulkResult × BulkResult ←
      if referenceFirst then do
        let r ← bulkReference perProducer
        let c ← bulkCandidate perProducer
        pure (r, c)
      else do
        let c ← bulkCandidate perProducer
        let r ← bulkReference perProducer
        pure (r, c)
    sayPair "foreign-bulk" order "reference" pair items ref.producerElapsed
      s!"metric=producer-delivery|"
    sayPair "foreign-bulk" order "reference" pair items ref.bulkElapsed
      s!"metric=bulk-completion|"
    sayPair "foreign-bulk" order "candidate" pair items cand.producerElapsed
      s!"metric=producer-delivery|"
    sayPair "foreign-bulk" order "candidate" pair items cand.bulkElapsed
      s!"metric=bulk-completion|"
    producerRatios := producerRatios ++ [nsPer cand.producerElapsed items / nsPer ref.producerElapsed items]
    bulkRatios := bulkRatios ++ [nsPer cand.bulkElapsed items / nsPer ref.bulkElapsed items]
  sayRatio "foreign-bulk" "producer-delivery" (median producerRatios)
  sayRatio "foreign-bulk" "bulk-completion" (median bulkRatios)
  return 0

/-- What one handoff batch observed. `firstEmpty` records every take that must find nothing before its park;
`broadcasts` is the replica's broadcast counter or the candidate's `pinnedBroadcasts` delta and must equal the
item count; `takenDelta` is the replica's take count or the executor's `pinnedTaken` delta and must equal the
item count; `timerHonored` is true for a direct push and the per-cycle deadline comparison for the timer fires.
The producer waits on the delivered count after each push, so a cycle cannot start before the previous item was
taken. `armOffCarrier` and `pumpCallback` witness the timer route: every arm was issued from a thread that owns
no carrier loop, and every fire ran on the thread `Io.pumpTid?` names, which owns no carrier loop. Both are
vacuously true for the direct push, which arms no timer. -/
private structure HandoffResult where
  elapsed       : Nat
  count         : Nat
  idsOk         : Bool
  firstEmpty    : Bool
  started       : Bool
  timerHonored  : Bool
  pushOk        : Bool
  parkedAfter   : Nat
  broadcasts    : Nat
  takenDelta    : Nat
  drained       : Bool
  armOffCarrier : Bool
  pumpCallback  : Bool

/-- Every structural witness the fixed park→single-push→wake→take batch needs before a measurement row may be
emitted. A batch that misses one is a setup failure, not a sample: in particular the broadcast count must equal
the item count, not merely be non-zero. -/
private def handoffWitnessed (items : Nat) (r : HandoffResult) : Bool :=
  r.firstEmpty && r.started && r.pushOk && r.timerHonored && r.armOffCarrier &&
    r.pumpCallback && r.count == items && r.broadcasts == items && r.takenDelta == items &&
    r.parkedAfter == 0 && r.drained

/-- One base-replica handoff batch: `items` distinct park→single-push→wake→take cycles. The owner takes, finds
nothing, parks, and takes the one item that cycle's push delivers. The producer waits for the recorded park,
performs exactly one push, and then waits until the owner has delivered that item before starting the next
cycle. `timerBoundary` arms one real default-context `Io.liveSchedule` per item after the park and pushes from
that fire callback; otherwise the producer pushes directly. `t0` is set immediately before that cycle's push
and the per-cycle delivery spans are summed. -/
private def oneHandoffReference (items : Nat) (timerBoundary : Bool) : IO HandoffResult := do
  let lane ← BaseLane.new
  let delivered ← IO.mkRef (#[] : Array Nat)
  let ackedRef ← IO.mkRef (0 : Nat)
  let t0Ref ← IO.mkRef (0 : Nat)
  let startedRef ← IO.mkRef false
  let doneRef ← IO.mkRef false
  let before ← lane.observe
  let producer ← IO.asTask (do
      let okRef ← IO.mkRef true
      let honoredRef ← IO.mkRef true
      let armRef ← IO.mkRef true
      let pumpRef ← IO.mkRef true
      for i in List.range items do
        lane.waitParked
        if timerBoundary then do
          let cancel ← LeanIn.Task.Cancel.new
          let deadline := (← IO.monoNanosNow) + 1_000_000
          let fired ← IO.Promise.new (α := Unit)
          if ← LeanIn.Runtime.Io.ownsCarrierLoop then armRef.set false
          LeanIn.Runtime.Io.liveSchedule deadline cancel (do
            let now ← IO.monoNanosNow
            t0Ref.set now
            startedRef.set true
            if now < deadline then honoredRef.set false
            let fireTid := (← IO.getTID).toNat
            let pumpTid ← LeanIn.Runtime.Io.pumpTid?
            if (← LeanIn.Runtime.Io.ownsCarrierLoop) || pumpTid != some fireTid then pumpRef.set false
            unless ← lane.tryPushForeign i do okRef.set false
            fired.resolve ())
          let _ := fired.result?.get
        else do
          let now ← IO.monoNanosNow
          t0Ref.set now
          startedRef.set true
          unless ← lane.tryPushForeign i do okRef.set false
        while (← ackedRef.get) <= i do IO.sleep 1
      return (← okRef.get, ← honoredRef.get, ← armRef.get, ← pumpRef.get))
    Task.Priority.dedicated
  let watchdog ← IO.asTask (handoffWatchdog doneRef "the base replica handoff")
    Task.Priority.dedicated
  let mut deliveredCount := 0
  let mut elapsed := 0
  let mut firstEmpty := true
  while deliveredCount < items do
    match ← lane.pop with
    | some id =>
        -- Unreachable while the producer waits for the park: work was ready before this cycle's park.
        firstEmpty := false
        delivered.modify (fun a => a.push id)
        deliveredCount := deliveredCount + 1
        ackedRef.modify (fun n => n + 1)
    | none =>
        let _ ← lane.park
        match ← lane.pop with
        | some id =>
            let t1 ← IO.monoNanosNow
            elapsed := elapsed + (t1 - (← t0Ref.get))
            delivered.modify (fun a => a.push id)
            deliveredCount := deliveredCount + 1
            ackedRef.modify (fun n => n + 1)
        | none => pure ()
  doneRef.set true
  let (pushOk, honored, armOffCarrier, pumpCallback) ← match ← IO.wait producer with
    | .ok r => pure r
    | .error err => throw err
  match ← IO.wait watchdog with
  | .ok _ => pure ()
  | .error err => throw err
  let after ← lane.observe
  return { elapsed := elapsed, count := deliveredCount,
           idsOk := (← delivered.get) == (List.range items).toArray,
           firstEmpty := firstEmpty, started := (← startedRef.get),
           timerHonored := honored, pushOk := pushOk, parkedAfter := after.parked,
           broadcasts := after.broadcasts - before.broadcasts,
           takenDelta := after.taken - before.taken, drained := after.depth == 0,
           armOffCarrier := armOffCarrier, pumpCallback := pumpCallback }

/-- One native handoff batch: `items` distinct park→single-push→wake→take cycles. The owner runs
`takeFor 0` (nothing) → `waitForWork` → `takeFor 0` and fires the one item that cycle delivers. The producer
waits for the executor's actual `parked` reading, performs exactly one `tryPushPinnedRaw`, and then waits until
the owner has delivered that item before the next cycle. `timerBoundary` arms one real default-context
`Io.liveSchedule` per item after the park and pushes from that fire callback; `t0` is set inside that callback
immediately before that cycle's push and the per-cycle delivery spans are summed. -/
private def oneHandoffCandidate (items : Nat) (timerBoundary : Bool) : IO HandoffResult := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let delivered ← IO.mkRef (#[] : Array Nat)
  let itemsList : List LeanIn.Task.Item :=
    (List.range items).map fun i =>
      LeanIn.Task.Item.ofAction (do delivered.modify (fun a => a.push i))
  let itemsArr := itemsList.toArray
  let ackedRef ← IO.mkRef (0 : Nat)
  let t0Ref ← IO.mkRef (0 : Nat)
  let startedRef ← IO.mkRef false
  let doneRef ← IO.mkRef false
  let before ← e.snapshot
  let producer ← IO.asTask (do
      let okRef ← IO.mkRef true
      let honoredRef ← IO.mkRef true
      let armRef ← IO.mkRef true
      let pumpRef ← IO.mkRef true
      for i in List.range items do
        executorWaitParked e
        let item := itemsArr[i]!
        if timerBoundary then do
          let cancel ← LeanIn.Task.Cancel.new
          let deadline := (← IO.monoNanosNow) + 1_000_000
          let fired ← IO.Promise.new (α := Unit)
          if ← LeanIn.Runtime.Io.ownsCarrierLoop then armRef.set false
          LeanIn.Runtime.Io.liveSchedule deadline cancel (do
            let now ← IO.monoNanosNow
            t0Ref.set now
            startedRef.set true
            if now < deadline then honoredRef.set false
            let fireTid := (← IO.getTID).toNat
            let pumpTid ← LeanIn.Runtime.Io.pumpTid?
            if (← LeanIn.Runtime.Io.ownsCarrierLoop) || pumpTid != some fireTid then pumpRef.set false
            match ← e.tryPushPinnedRaw 0 item with
            | .accepted => pure ()
            | .refused  => okRef.set false
            fired.resolve ())
          let _ := fired.result?.get
        else do
          let now ← IO.monoNanosNow
          t0Ref.set now
          startedRef.set true
          match ← e.tryPushPinnedRaw 0 item with
          | .accepted => pure ()
          | .refused  => okRef.set false
        while (← ackedRef.get) <= i do IO.sleep 1
      return (← okRef.get, ← honoredRef.get, ← armRef.get, ← pumpRef.get))
    Task.Priority.dedicated
  let watchdog ← IO.asTask (handoffWatchdog doneRef "the native pinned handoff")
    Task.Priority.dedicated
  let mut deliveredCount := 0
  let mut elapsed := 0
  let mut firstEmpty := true
  while deliveredCount < items do
    match ← e.takeFor 0 with
    | some item =>
        -- Unreachable while the producer waits for the park: work was ready before this cycle's park.
        firstEmpty := false
        item.fire
        deliveredCount := deliveredCount + 1
        ackedRef.modify (fun n => n + 1)
    | none =>
        e.waitForWork
        match ← e.takeFor 0 with
        | some item =>
            let t1 ← IO.monoNanosNow
            elapsed := elapsed + (t1 - (← t0Ref.get))
            item.fire
            deliveredCount := deliveredCount + 1
            ackedRef.modify (fun n => n + 1)
        | none => pure ()
  doneRef.set true
  let (pushOk, honored, armOffCarrier, pumpCallback) ← match ← IO.wait producer with
    | .ok r => pure r
    | .error err => throw err
  match ← IO.wait watchdog with
  | .ok _ => pure ()
  | .error err => throw err
  let after ← e.snapshot
  let takenDelta := after.pinnedTaken.foldl (fun acc n => acc + n) 0 -
    before.pinnedTaken.foldl (fun acc n => acc + n) 0
  return { elapsed := elapsed, count := deliveredCount,
           idsOk := (← delivered.get) == (List.range items).toArray,
           firstEmpty := firstEmpty, started := (← startedRef.get),
           timerHonored := honored, pushOk := pushOk, parkedAfter := after.parked,
           broadcasts := after.pinnedBroadcasts - before.pinnedBroadcasts,
           takenDelta := takenDelta, drained := after.pinned.all (fun d => d == 0),
           armOffCarrier := armOffCarrier, pumpCallback := pumpCallback }

private def handoffSetupMessage (workload side : String) (r : HandoffResult) : String :=
  s!"{workload} {side}: firstEmpty={r.firstEmpty}|started={r.started}|pushOk={r.pushOk}|timerHonored={r.timerHonored}|armOffCarrier={r.armOffCarrier}|pumpCallback={r.pumpCallback}|count={r.count}|broadcasts={r.broadcasts}|takenDelta={r.takenDelta}|parkedAfter={r.parkedAfter}|drained={r.drained}"

private def measureHandoffs (workload : String) (timerBoundary : Bool) : IO UInt32 := do
  let items := 100
  let warmRef ← oneHandoffReference items timerBoundary
  let warmCand ← oneHandoffCandidate items timerBoundary
  if !handoffWitnessed items warmRef then
    return ← setupError (handoffSetupMessage workload "warm-up reference" warmRef)
  if !handoffWitnessed items warmCand then
    return ← setupError (handoffSetupMessage workload "warm-up candidate" warmCand)
  if !warmRef.idsOk || !warmCand.idsOk then
    throw (IO.userError s!"bench: {workload} warm-up delivered IDs out of order")
  let mut ratios : List Float := []
  for pair in List.range 30 do
    let referenceFirst := pair % 2 == 0
    let order := if referenceFirst then "reference-first" else "candidate-first"
    let (ref, cand) : HandoffResult × HandoffResult ←
      if referenceFirst then do
        let r ← oneHandoffReference items timerBoundary
        let c ← oneHandoffCandidate items timerBoundary
        pure (r, c)
      else do
        let c ← oneHandoffCandidate items timerBoundary
        let r ← oneHandoffReference items timerBoundary
        pure (r, c)
    -- A short broadcast count, a missing per-cycle acknowledgement or any other non-exact witness is a setup
    -- failure: the batch is not the fixed 100 park→single-push→wake→take workload at all, so no row is emitted.
    if !handoffWitnessed items ref then
      return ← setupError (handoffSetupMessage workload s!"pair {pair + 1} reference" ref)
    if !handoffWitnessed items cand then
      return ← setupError (handoffSetupMessage workload s!"pair {pair + 1} candidate" cand)
    let candidateRoute := if timerBoundary then "fire-to-push" else "native-pinned-park"
    let refTimerField := if timerBoundary then
        s!"armedOffCarrier={bit ref.armOffCarrier}|pumpCallback={bit ref.pumpCallback}|"
      else ""
    let candTimerField := if timerBoundary then
        s!"armedOffCarrier={bit cand.armOffCarrier}|pumpCallback={bit cand.pumpCallback}|"
      else ""
    sayPair workload order "reference" pair items ref.elapsed
      s!"route=base-replica|parkedAfter={ref.parkedAfter}|broadcasts={ref.broadcasts}|takenDelta={ref.takenDelta}|{refTimerField}"
    sayPair workload order "candidate" pair items cand.elapsed
      s!"route={candidateRoute}|parkedAfter={cand.parkedAfter}|pinnedBroadcastsDelta={cand.broadcasts}|pinnedTakenDelta={cand.takenDelta}|{candTimerField}"
    if !ref.idsOk || !cand.idsOk then
      throw (IO.userError s!"bench: {workload} pair {pair + 1}: delivered IDs out of order")
    ratios := ratios ++ [nsPer cand.elapsed items / nsPer ref.elapsed items]
  sayRatio workload "handoff" (median ratios)
  return 0

private def measureRun : IO UInt32 := do
  let rc1 ← measureOwner
  if rc1 != 0 then return rc1
  let rc2 ← measureForeign
  if rc2 != 0 then return rc2
  let rc3 ← measureHandoffs "parked-handoff" false
  if rc3 != 0 then return rc3
  measureHandoffs "timer-handoff" true

private def usage : IO UInt32 := do
  IO.eprintln "bench: usage: pinnedPrivateBench --marking | --lifecycle | --lifecycle-fallback | --owner-lock | --stress | --measure"
  return 2

/-- Dispatch one native selector. The executable's `main` is at the root namespace, because Lean's generated
driver looks for it there rather than inside this module's namespace. -/
def run (args : List String) : IO UInt32 := do
  match args with
  | "--marking" :: _ => markingRun
  | "--lifecycle" :: _ => lifecycleRun
  | "--lifecycle-fallback" :: _ => lifecycleFallbackRun
  | "--owner-lock" :: _ => ownerLockRun
  | "--stress" :: _ => stressRun
  | "--measure" :: _ => measureRun
  | _ => usage

end LeanIn.PinnedPrivateBench

public def main (args : List String) : IO UInt32 := LeanIn.PinnedPrivateBench.run args

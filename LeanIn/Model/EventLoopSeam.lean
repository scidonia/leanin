module

public import Std
public import LeanInCore.Model.RuntimeContract


public section
/-!
# The event-loop seam, mechanized as a concrete state machine

This module models the event-loop capability seam as a pure concrete transition system over loop
state: iteration phases, the backend lock, callback records and settlement, timers and the
explicit clock, readiness interests, coalesced cross-thread wakes, and handle close and reuse
generations. It also carries a named twelve-entry assumption register, a capability mapping into
the shared `RuntimeContract.CapabilityKind` register, and a projection into the shared
`IoSeamState`.

## What is checked

Every legal transition preserves the joint invariant `LoopInv`, so every state reachable through
`LoopReachable` from `loopInitial` satisfies it. Positive witnesses are reachable through
`LoopStep`, not hand-filled states. Mutation controls exhibit concrete states that violate the
invariant or the stated observation property, and refusal theorems show stale, early, duplicate or
blocked attempts have no transition.

## What is not claimed

This is an abstract concrete model under the twelve named assumptions, with no assumption or
shared obligation marked discharged. It makes no libuv, OS, C-source, native ABI, compiler/FFI,
refinement, weak-memory, linearizability, progress, liveness or timing claim; the concrete
backend and the Lean wrapper remain outside this model.
-/

namespace LeanIn.Model.EventLoopSeam

open LeanInCore.Model.RuntimeContract

/-! ## Concrete loop state -/

/-- Phase of one loop iteration. The backend lock is held while applying and polling, and is
released before draining and while idle. -/
inductive LoopPhase where
  | idle
  | applying
  | polling
  | draining
deriving DecidableEq, Repr

/-- One loop handle with its generation, lifecycle phase and listener/stream flags. -/
structure LoopHandle where
  id : HandleId
  generation : Generation
  phase : IoPhase := .open
  isListener : Bool := false
  isStream : Bool := false
  bound : Bool := false
deriving DecidableEq, Repr

/-- Lifecycle status of one timer entry. -/
inductive TimerStatus where
  | armed
  | fired
  | cancelled
deriving DecidableEq, Repr

/-- One timer entry in abstract clock units. At most one entry exists per timer id; re-arming
replaces the old entry at a strictly higher generation. -/
structure TimerEntry where
  id : TimerId
  generation : Generation
  tokenId : TokenId
  due : Nat
  armedAt : Nat
  duration : Nat
  status : TimerStatus := .armed
deriving DecidableEq, Repr

/-- One readiness interest keyed by handle, generation and token. -/
structure ReadinessEntry where
  handleId : HandleId
  generation : Generation
  tokenId : TokenId
  active : Bool := true
deriving DecidableEq, Repr

/-- One accepted request entry with its canonical key, kind, bound and status. -/
structure RequestEntry where
  key : RequestKey
  kind : IoRequestKind := .streamRead
  bound : Nat := 0
  status : IoRequestStatus := .pending
deriving DecidableEq, Repr

/-- One backend callback record enqueued under the backend lock for the current iteration. -/
structure CallbackRecord where
  key : RequestKey
  kind : IoTerminalKind
  iteration : Nat
deriving DecidableEq, Repr

/-- The concrete loop state. -/
structure LoopState where
  clock : Nat := 0
  iteration : Nat := 0
  phase : LoopPhase := .idle
  backendLockHeld : Bool := false
  callbackExecutionsInLock : Nat := 0
  wakePending : Bool := false
  wakeNotifications : Nat := 0
  wakeCoalesced : Nat := 0
  wakeDrains : Nat := 0
  handles : List LoopHandle := []
  requests : List RequestEntry := []
  readiness : List ReadinessEntry := []
  readinessObservations : Nat := 0
  timers : List TimerEntry := []
  callbacks : List CallbackRecord := []
  terminalEvents : List (RequestKey × IoTerminalKind) := []
  settledCount : Nat := 0
deriving DecidableEq, Repr

/-- The explicit initial loop state. -/
@[expose] def loopInitial : LoopState := {}

/-- Operations of the concrete event-loop model. -/
inductive LoopOp where
  | beginIteration
  | beginPoll
  | releaseBackendLock
  | drainCallback
  | endIteration
  | wakeDrain
  | clockNow
  | clockAdvance (n : Nat)
  | handleRegister (hid : HandleId) (gen : Generation)
  | closeHandle (hid : HandleId) (gen : Generation)
  | handleReuse (hid : HandleId) (newGen : Generation)
  | submitRequest (key : RequestKey) (kind : IoRequestKind) (bound : Nat)
  | requestCancel (key : RequestKey)
  | readinessRegister (hid : HandleId) (gen : Generation) (tok : TokenId)
  | readinessObserve (hid : HandleId) (gen : Generation) (tok : TokenId)
  | readinessCancel (hid : HandleId) (gen : Generation) (tok : TokenId)
  | recordCallback (key : RequestKey) (kind : IoTerminalKind)
  | timerArm (tid : TimerId) (gen : Generation) (tok : TokenId) (duration : Nat)
  | timerCancel (tid : TimerId) (gen : Generation) (tok : TokenId)
  | timerFire (tid : TimerId) (gen : Generation)
  | wakeCrossThread (tok : TokenId)
deriving DecidableEq, Repr

/-! ## Update helpers -/

def updateRequestCancel (key : RequestKey) (e : RequestEntry) : RequestEntry :=
  if e.key = key then { e with status := .cancelRequested } else e

theorem updateRequestCancel_key (key : RequestKey) (e : RequestEntry) :
    (updateRequestCancel key e).key = e.key := by
  unfold updateRequestCancel
  split <;> rfl

def updateRequestTerminal (key : RequestKey) (kind : IoTerminalKind)
    (e : RequestEntry) : RequestEntry :=
  if e.key = key then { e with status := .terminal kind } else e

theorem updateRequestTerminal_key (key : RequestKey) (kind : IoTerminalKind)
    (e : RequestEntry) : (updateRequestTerminal key kind e).key = e.key := by
  unfold updateRequestTerminal
  split <;> rfl

def closeHandlePhase (hid : HandleId) (phase : IoPhase) (h : LoopHandle) : LoopHandle :=
  if h.id = hid then { h with phase := phase } else h

theorem closeHandlePhase_id (hid : HandleId) (phase : IoPhase) (h : LoopHandle) :
    (closeHandlePhase hid phase h).id = h.id := by
  unfold closeHandlePhase
  split <;> rfl

def reuseHandleEntry (hid : HandleId) (newGen : Generation)
    (h : LoopHandle) : LoopHandle :=
  if h.id = hid then { h with generation := newGen, phase := .open } else h

theorem reuseHandleEntry_id (hid : HandleId) (newGen : Generation)
    (h : LoopHandle) : (reuseHandleEntry hid newGen h).id = h.id := by
  unfold reuseHandleEntry
  split <;> rfl

def cancelReadinessEntry (hid : HandleId) (gen : Generation) (tok : TokenId)
    (r : ReadinessEntry) : ReadinessEntry :=
  if r.handleId = hid ∧ r.generation = gen ∧ r.tokenId = tok then
    { r with active := false }
  else r

def invalidateReadinessEntry (hid : HandleId) (r : ReadinessEntry) : ReadinessEntry :=
  if r.handleId = hid then { r with active := false } else r

def timerCancelEntry (tid : TimerId) (gen : Generation) (tok : TokenId)
    (e : TimerEntry) : TimerEntry :=
  if e.id = tid ∧ e.generation = gen ∧ e.tokenId = tok then
    { e with status := .cancelled }
  else e

theorem timerCancelEntry_id (tid : TimerId) (gen : Generation) (tok : TokenId)
    (e : TimerEntry) : (timerCancelEntry tid gen tok e).id = e.id := by
  unfold timerCancelEntry
  split <;> rfl

def timerFireEntry (tid : TimerId) (gen : Generation)
    (e : TimerEntry) : TimerEntry :=
  if e.id = tid ∧ e.generation = gen then { e with status := .fired } else e

theorem timerFireEntry_id (tid : TimerId) (gen : Generation) (e : TimerEntry) :
    (timerFireEntry tid gen e).id = e.id := by
  unfold timerFireEntry
  split <;> rfl

def keepTimerExcept (tid : TimerId) (e : TimerEntry) : Bool :=
  decide (e.id ≠ tid)

theorem updateRequestTerminal_of_eq {key : RequestKey} {kind : IoTerminalKind}
    {e : RequestEntry} (h : e.key = key) :
    updateRequestTerminal key kind e = { e with status := .terminal kind } := by
  unfold updateRequestTerminal
  exact ite_eq_left h

theorem updateRequestTerminal_of_ne {key : RequestKey} {kind : IoTerminalKind}
    {e : RequestEntry} (h : e.key ≠ key) :
    updateRequestTerminal key kind e = e := by
  unfold updateRequestTerminal
  exact ite_eq_right h

theorem closeHandlePhase_of_eq {hid : HandleId} {phase : IoPhase} {h : LoopHandle}
    (hh : h.id = hid) :
    closeHandlePhase hid phase h = { h with phase := phase } := by
  unfold closeHandlePhase
  exact ite_eq_left hh

theorem closeHandlePhase_of_ne {hid : HandleId} {phase : IoPhase} {h : LoopHandle}
    (hh : h.id ≠ hid) :
    closeHandlePhase hid phase h = h := by
  unfold closeHandlePhase
  exact ite_eq_right hh

theorem closeHandlePhase_generation (hid : HandleId) (phase : IoPhase)
    (h : LoopHandle) : (closeHandlePhase hid phase h).generation = h.generation := by
  unfold closeHandlePhase
  split <;> rfl

theorem closeHandlePhase_phase (hid : HandleId) (phase : IoPhase) (h : LoopHandle) :
    (closeHandlePhase hid phase h).phase = if h.id = hid then phase else h.phase := by
  unfold closeHandlePhase
  split <;> rfl

theorem reuseHandleEntry_of_eq {hid : HandleId} {newGen : Generation} {h : LoopHandle}
    (hh : h.id = hid) :
    reuseHandleEntry hid newGen h = { h with generation := newGen, phase := .open } := by
  unfold reuseHandleEntry
  exact ite_eq_left hh

theorem reuseHandleEntry_of_ne {hid : HandleId} {newGen : Generation} {h : LoopHandle}
    (hh : h.id ≠ hid) : reuseHandleEntry hid newGen h = h := by
  unfold reuseHandleEntry
  exact ite_eq_right hh

theorem reuseHandleEntry_generation (hid : HandleId) (newGen : Generation)
    (h : LoopHandle) :
    (reuseHandleEntry hid newGen h).generation = if h.id = hid then newGen else h.generation := by
  unfold reuseHandleEntry
  split <;> rfl

theorem timerCancelEntry_generation (tid : TimerId) (gen : Generation) (tok : TokenId)
    (e : TimerEntry) : (timerCancelEntry tid gen tok e).generation = e.generation := by
  unfold timerCancelEntry
  split <;> rfl

theorem timerCancelEntry_of_match {tid : TimerId} {gen : Generation} {tok : TokenId}
    {e : TimerEntry} (h : e.id = tid ∧ e.generation = gen ∧ e.tokenId = tok) :
    timerCancelEntry tid gen tok e = { e with status := .cancelled } := by
  unfold timerCancelEntry
  exact ite_eq_left h

theorem timerFireEntry_generation (tid : TimerId) (gen : Generation) (e : TimerEntry) :
    (timerFireEntry tid gen e).generation = e.generation := by
  unfold timerFireEntry
  split <;> rfl

/-! ## Guarded transitions -/

/-- One guarded event-loop transition. Guards encode the allowed interface of each operation;
an operation whose guard fails has no transition. -/
inductive LoopStep : LoopOp → LoopState → LoopState → Prop where
  | beginIteration {s : LoopState} (phase : s.phase = .idle)
      (lock : s.backendLockHeld = false) :
      LoopStep .beginIteration s
        { s with phase := .applying, backendLockHeld := true, iteration := s.iteration + 1 }
  | beginPoll {s : LoopState} (phase : s.phase = .applying)
      (lock : s.backendLockHeld = true) :
      LoopStep .beginPoll s { s with phase := .polling }
  | releaseBackendLock {s : LoopState} (phase : s.phase = .polling)
      (lock : s.backendLockHeld = true) :
      LoopStep .releaseBackendLock s { s with phase := .draining, backendLockHeld := false }
  | endIteration {s : LoopState} (phase : s.phase = .draining)
      (lock : s.backendLockHeld = false) (callbacks : s.callbacks = []) :
      LoopStep .endIteration s { s with phase := .idle }
  | wakeDrain {s : LoopState} (phase : s.phase = .applying)
      (pending : s.wakePending = true) :
      LoopStep .wakeDrain s { s with wakePending := false, wakeDrains := s.wakeDrains + 1 }
  | clockNow (s : LoopState) : LoopStep .clockNow s s
  | clockAdvance {s : LoopState} (n : Nat) :
      LoopStep (.clockAdvance n) s { s with clock := s.clock + n }
  | handleRegister {s : LoopState} {hid : HandleId} {gen : Generation}
      (fresh : ∀ h ∈ s.handles, h.id ≠ hid) :
      LoopStep (.handleRegister hid gen) s
        { s with handles := s.handles ++
            [{ id := hid, generation := gen, phase := .open }] }
  | closeHandleToClosing {s : LoopState} {hid : HandleId} {gen : Generation}
      (present : ∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .open)
      (noActiveReadiness : ∀ r ∈ s.readiness, r.handleId = hid → r.active = false)
      (pending : ∃ e ∈ s.requests, e.key.handleId = hid ∧ e.status.isPending = true) :
      LoopStep (.closeHandle hid gen) s
        { s with handles := s.handles.map (closeHandlePhase hid .closing) }
  | closeHandleClosed {s : LoopState} {hid : HandleId} {gen : Generation}
      (present : ∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧
        (h.phase = .open ∨ h.phase = .closing))
      (noActiveReadiness : ∀ r ∈ s.readiness, r.handleId = hid → r.active = false)
      (noPending : ∀ e ∈ s.requests, e.key.handleId = hid → e.status.isPending = false)
      (noCallbacks : ∀ c ∈ s.callbacks, c.key.handleId ≠ hid) :
      LoopStep (.closeHandle hid gen) s
        { s with handles := s.handles.map (closeHandlePhase hid .closed) }
  | handleReuse {s : LoopState} {hid : HandleId} {newGen : Generation}
      (closed : ∃ h ∈ s.handles, h.id = hid ∧ h.phase = .closed ∧
        h.generation.val < newGen.val) :
      LoopStep (.handleReuse hid newGen) s
        { s with
          handles := s.handles.map (reuseHandleEntry hid newGen)
          readiness := s.readiness.map (invalidateReadinessEntry hid) }
  | submitRequest {s : LoopState} {key : RequestKey} {kind : IoRequestKind} {bound : Nat}
      (openHandle : ∃ h ∈ s.handles, h.id = key.handleId ∧ h.generation = key.generation ∧
        h.phase = .open)
      (fresh : ∀ e ∈ s.requests, e.key.canonical ≠ key.canonical)
      (positiveBound : 0 < bound) :
      LoopStep (.submitRequest key kind bound) s
        { s with requests := s.requests ++
            [{ key := key, kind := kind, bound := bound, status := .pending }] }
  | requestCancel {s : LoopState} {key : RequestKey}
      (existsPending : ∃ e ∈ s.requests, e.key = key ∧ e.status = .pending)
      (allPending : ∀ e ∈ s.requests, e.key = key → e.status = .pending) :
      LoopStep (.requestCancel key) s
        { s with requests := s.requests.map (updateRequestCancel key) }
  | readinessRegister {s : LoopState} {hid : HandleId} {gen : Generation} {tok : TokenId}
      (openHandle : ∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .open)
      (fresh : ∀ r ∈ s.readiness, ¬(r.handleId = hid ∧ r.generation = gen ∧
        r.tokenId = tok)) :
      LoopStep (.readinessRegister hid gen tok) s
        { s with readiness := s.readiness ++
            [{ handleId := hid, generation := gen, tokenId := tok, active := true }] }
  | readinessObserve {s : LoopState} {hid : HandleId} {gen : Generation} {tok : TokenId}
      (active : ∃ r ∈ s.readiness, r.handleId = hid ∧ r.generation = gen ∧
        r.tokenId = tok ∧ r.active = true)
      (openHandle : ∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .open) :
      LoopStep (.readinessObserve hid gen tok) s
        { s with readinessObservations := s.readinessObservations + 1 }
  | readinessCancel {s : LoopState} {hid : HandleId} {gen : Generation} {tok : TokenId}
      (active : ∃ r ∈ s.readiness, r.handleId = hid ∧ r.generation = gen ∧
        r.tokenId = tok ∧ r.active = true) :
      LoopStep (.readinessCancel hid gen tok) s
        { s with readiness := s.readiness.map (cancelReadinessEntry hid gen tok) }
  | recordCallback {s : LoopState} {key : RequestKey} {kind : IoTerminalKind}
      (phase : s.phase = .polling) (lock : s.backendLockHeld = true)
      (liveHandle : ∃ h ∈ s.handles, h.id = key.handleId ∧ h.generation = key.generation ∧
        h.phase ≠ .closed) :
      LoopStep (.recordCallback key kind) s
        { s with
          callbacks := s.callbacks ++ [{ key := key, kind := kind, iteration := s.iteration }]
          callbackExecutionsInLock := 0 }
  | drainCallback {s : LoopState} (c : CallbackRecord) (rest : List CallbackRecord)
      (phase : s.phase = .draining) (lock : s.backendLockHeld = false)
      (head : s.callbacks = c :: rest)
      (pendingRequest : ∃ e ∈ s.requests, e.key = c.key ∧ e.status.isPending = true)
      (currentGeneration : ∃ h ∈ s.handles, h.id = c.key.handleId ∧
        h.generation = c.key.generation ∧ (h.phase = .open ∨ h.phase = .closing))
      (freshTerminal : ∀ te ∈ s.terminalEvents, te.1 ≠ c.key) :
      LoopStep .drainCallback s
        { s with
          callbacks := rest
          requests := s.requests.map (updateRequestTerminal c.key c.kind)
          terminalEvents := s.terminalEvents ++ [(c.key, c.kind)]
          settledCount := s.settledCount + 1 }
  | timerArm {s : LoopState} {tid : TimerId} {gen : Generation} {tok : TokenId}
      {duration : Nat}
      (strictGeneration : ∀ e ∈ s.timers, e.id = tid → e.generation.val < gen.val) :
      LoopStep (.timerArm tid gen tok duration) s
        { s with timers := s.timers.filter (keepTimerExcept tid) ++
            [{ id := tid, generation := gen, tokenId := tok, due := s.clock + duration,
               armedAt := s.clock, duration := duration, status := .armed }] }
  | timerCancel {s : LoopState} {tid : TimerId} {gen : Generation} {tok : TokenId}
      (armedToken : ∃ e ∈ s.timers, e.id = tid ∧ e.generation = gen ∧
        e.tokenId = tok ∧ e.status = .armed) :
      LoopStep (.timerCancel tid gen tok) s
        { s with timers := s.timers.map (timerCancelEntry tid gen tok) }
  | timerFire {s : LoopState} {tid : TimerId} {gen : Generation}
      (ready : ∃ e ∈ s.timers, e.id = tid ∧ e.generation = gen ∧ e.status = .armed ∧
        e.due ≤ s.clock) :
      LoopStep (.timerFire tid gen) s
        { s with timers := s.timers.map (timerFireEntry tid gen) }
  | wakeCrossThread {s : LoopState} {tok : TokenId} :
      LoopStep (.wakeCrossThread tok) s
        { s with
          wakePending := true
          wakeNotifications := s.wakeNotifications + 1
          wakeCoalesced := if s.wakePending then s.wakeCoalesced + 1 else s.wakeCoalesced }

/-- States reachable from `loopInitial` through zero or more legal `LoopStep`s. -/
inductive LoopReachable : LoopState → Prop where
  | init : LoopReachable loopInitial
  | step {op : LoopOp} {s t : LoopState} :
      LoopReachable s → LoopStep op s t → LoopReachable t

/-! ## Safety invariant and Boolean counterpart -/

/-- Joint safety invariant of the concrete loop model. -/
structure LoopInv (s : LoopState) : Prop where
  idle_lock_released : s.phase = .idle → s.backendLockHeld = false
  applying_lock_held : s.phase = .applying → s.backendLockHeld = true
  polling_lock_held : s.phase = .polling → s.backendLockHeld = true
  draining_lock_released : s.phase = .draining → s.backendLockHeld = false
  no_lean_callback_under_lock : s.callbackExecutionsInLock = 0
  wake_accounting : s.wakeNotifications =
    s.wakeCoalesced + s.wakeDrains + (if s.wakePending then 1 else 0)
  readiness_active_handle : ∀ r ∈ s.readiness, r.active = true →
    ∃ h ∈ s.handles, h.id = r.handleId ∧ h.generation = r.generation ∧ h.phase = .open
  handles_id_nodup : (s.handles.map (fun h => h.id)).Nodup
  requests_canonical_nodup : (s.requests.map (fun e => e.key.canonical)).Nodup
  timers_id_nodup : (s.timers.map (fun e => e.id)).Nodup
  timer_due_eq : ∀ e ∈ s.timers, e.due = e.armedAt + e.duration
  terminal_keys_nodup : (s.terminalEvents.map Prod.fst).Nodup
  closed_no_pending : ∀ h ∈ s.handles, h.phase = .closed →
    ∀ e ∈ s.requests, e.key.handleId = h.id → e.status.isPending = false
  closed_no_callbacks : ∀ h ∈ s.handles, h.phase = .closed →
    ∀ c ∈ s.callbacks, c.key.handleId ≠ h.id
  callbacks_empty_idle : s.phase = .idle → s.callbacks = []
  callbacks_not_future : ∀ c ∈ s.callbacks, c.iteration ≤ s.iteration

@[expose] def phaseLockB (s : LoopState) : Bool :=
  match s.phase with
  | .idle => decide (s.backendLockHeld = false)
  | .applying => decide (s.backendLockHeld = true)
  | .polling => decide (s.backendLockHeld = true)
  | .draining => decide (s.backendLockHeld = false)

@[expose] def wakeAccountingB (s : LoopState) : Bool :=
  decide (s.wakeNotifications =
    s.wakeCoalesced + s.wakeDrains + (if s.wakePending then 1 else 0))

@[expose] def readinessActiveHandleB (s : LoopState) : Bool :=
  s.readiness.all fun r => !r.active || s.handles.any fun h =>
    decide (h.id = r.handleId ∧ h.generation = r.generation ∧ h.phase = .open)

@[expose] def handlesIdNodupB (s : LoopState) : Bool :=
  decide ((s.handles.map (fun h => h.id)).Nodup)

@[expose] def requestsCanonicalNodupB (s : LoopState) : Bool :=
  decide ((s.requests.map (fun e => e.key.canonical)).Nodup)

@[expose] def timersIdNodupB (s : LoopState) : Bool :=
  decide ((s.timers.map (fun e => e.id)).Nodup)

@[expose] def timerDueEqB (s : LoopState) : Bool :=
  s.timers.all fun e => decide (e.due = e.armedAt + e.duration)

@[expose] def terminalKeysNodupB (s : LoopState) : Bool :=
  decide ((s.terminalEvents.map Prod.fst).Nodup)

@[expose] def closedNoPendingB (s : LoopState) : Bool :=
  s.handles.all fun h => decide (h.phase ≠ .closed) ||
    s.requests.all fun e => decide (e.key.handleId ≠ h.id ∨ e.status.isPending = false)

@[expose] def closedNoCallbacksB (s : LoopState) : Bool :=
  s.handles.all fun h => decide (h.phase ≠ .closed) ||
    s.callbacks.all fun c => decide (c.key.handleId ≠ h.id)

@[expose] def callbacksEmptyIdleB (s : LoopState) : Bool :=
  decide (s.phase ≠ .idle ∨ s.callbacks = [])

@[expose] def callbacksNotFutureB (s : LoopState) : Bool :=
  s.callbacks.all fun c => decide (c.iteration ≤ s.iteration)

/-- Decidable Boolean check corresponding to `LoopInv`. -/
@[expose] def loopInvB (s : LoopState) : Bool :=
  phaseLockB s && s.callbackExecutionsInLock == 0 && wakeAccountingB s &&
    readinessActiveHandleB s && handlesIdNodupB s && requestsCanonicalNodupB s &&
    timersIdNodupB s && timerDueEqB s && terminalKeysNodupB s &&
    closedNoPendingB s && closedNoCallbacksB s && callbacksEmptyIdleB s &&
    callbacksNotFutureB s

/-! ## List helpers -/

theorem map_map_preserve {α β : Type} (f : α → α) (g : α → β)
    (hf : ∀ x, g (f x) = g x) : ∀ (l : List α), (l.map f).map g = l.map g := by
  intro l
  induction l with
  | nil => rfl
  | cons x xs ih =>
      simp [List.map, hf x, ih]

theorem nodup_append_singleton {α : Type} [DecidableEq α] {l : List α} {a : α}
    (h : l.Nodup) (ha : a ∉ l) : (l ++ [a]).Nodup := by
  rw [List.nodup_append]
  refine ⟨h, by simp, ?_⟩
  intro x hx y hy hxy
  subst hxy
  rcases List.mem_cons.mp hy with rfl | hy'
  · exact ha hx
  · exact List.not_mem_nil hy'

theorem nodup_map_filter_append_single {α β : Type} [DecidableEq β]
    {f : α → β} {p : α → Bool} {l : List α} {a : α}
    (h : (l.map f).Nodup)
    (ha : ∀ x ∈ l, p x = true → f x ≠ f a) :
    ((l.filter p).map f ++ [f a]).Nodup := by
  rw [List.nodup_append]
  refine ⟨?_, by simp, ?_⟩
  · exact List.Sublist.nodup (List.Sublist.map f (List.filter_sublist (p := p) (l := l))) h
  · intro x hx y hy
    rw [List.mem_map] at hx
    rcases hx with ⟨b, hb, rfl⟩
    rw [List.mem_filter] at hb
    rcases List.mem_cons.mp hy with rfl | hy'
    · exact ha b hb.1 hb.2
    · exact absurd hy' (List.not_mem_nil)

theorem nodup_map_eq_of_mem {α β : Type} [DecidableEq β] {f : α → β}
    : ∀ {l : List α}, (l.map f).Nodup → ∀ {x y : α},
      x ∈ l → y ∈ l → f x = f y → x = y := by
  intro l
  induction l with
  | nil =>
      intro _ x y hx _ _
      exact absurd hx (List.not_mem_nil)
  | cons a rest ih =>
      intro h x y hx hy hxy
      rw [List.map] at h
      have hna : f a ∉ rest.map f := (List.nodup_cons.mp h).1
      have hr : (rest.map f).Nodup := (List.nodup_cons.mp h).2
      rcases List.mem_cons.mp hx with rfl | hx'
      · rcases List.mem_cons.mp hy with rfl | hy'
        · rfl
        · exfalso
          apply hna
          rw [hxy]
          exact List.mem_map.mpr ⟨y, hy', rfl⟩
      · rcases List.mem_cons.mp hy with rfl | hy'
        · exfalso
          apply hna
          rw [← hxy]
          exact List.mem_map.mpr ⟨x, hx', rfl⟩
        · exact ih hr hx' hy' hxy

theorem mem_map_of_mem_filter {α : Type} {p : α → Bool} {l : List α}
    {x : α} (hx : x ∈ l.filter p) : x ∈ l :=
  (List.mem_filter.mp hx).1

/-! ## Invariant preservation -/

theorem loop_initial_inv : LoopInv loopInitial := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
    simp [loopInitial]

theorem loop_step_inv {op : LoopOp} {s t : LoopState} (st : LoopStep op s t)
    (h : LoopInv s) : LoopInv t := by
  cases st with
  | beginIteration hphase hlock =>
      refine ⟨?_, ?_, ?_, ?_, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        h.timers_id_nodup, h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, ?_, ?_⟩
      · intro hx; cases hx
      · intro _; rfl
      · intro hx; cases hx
      · intro hx; cases hx
      · intro hx; cases hx
      · intro c hc
        have hcb := h.callbacks_empty_idle hphase
        simp [hcb] at hc
  | beginPoll hphase hlock =>
      refine ⟨?_, ?_, ?_, ?_, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        h.timers_id_nodup, h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, ?_, h.callbacks_not_future⟩
      · intro hx; cases hx
      · intro hx; cases hx
      · intro _; exact hlock
      · intro hx; cases hx
      · intro hx; cases hx
  | releaseBackendLock hphase hlock =>
      refine ⟨?_, ?_, ?_, ?_, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        h.timers_id_nodup, h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, ?_, h.callbacks_not_future⟩
      · intro hx; cases hx
      · intro hx; cases hx
      · intro hx; cases hx
      · intro _; rfl
      · intro hx; cases hx
  | endIteration hphase hlock hcallbacks =>
      refine ⟨?_, ?_, ?_, ?_, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        h.timers_id_nodup, h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, ?_, ?_⟩
      · intro _; exact hlock
      · intro hx; cases hx
      · intro hx; cases hx
      · intro hx; cases hx
      · intro _; exact hcallbacks
      · intro c hc
        simp [hcallbacks] at hc
  | @wakeDrain _ hphase hpending =>
      refine ⟨?_, ?_, ?_, ?_, h.no_lean_callback_under_lock, ?_,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        h.timers_id_nodup, h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, ?_, h.callbacks_not_future⟩
      · intro hx; rw [hphase] at hx; cases hx
      · intro _; exact h.applying_lock_held hphase
      · intro hx; rw [hphase] at hx; cases hx
      · intro hx; rw [hphase] at hx; cases hx
      · have hw := h.wake_accounting
        simp [hpending] at hw ⊢
        omega
      · intro hx; rw [hphase] at hx; cases hx
  | clockNow =>
      exact h
  | @clockAdvance _ n =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        h.timers_id_nodup, h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, h.callbacks_empty_idle, h.callbacks_not_future⟩
  | @handleRegister _ hid gen hfresh =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        ?_, ?_, h.requests_canonical_nodup, h.timers_id_nodup, h.timer_due_eq,
        h.terminal_keys_nodup, ?_, ?_, h.callbacks_empty_idle, h.callbacks_not_future⟩
      · intro r hr hact
        rcases h.readiness_active_handle r hr hact with ⟨h0, hm0, hid0, hgen0, hph0⟩
        exact ⟨h0, List.mem_append.mpr (Or.inl hm0), hid0, hgen0, hph0⟩
      · have hnot : hid ∉ s.handles.map (fun h => h.id) := by
          intro hm
          rcases List.mem_map.mp hm with ⟨h0, hm0, heq⟩
          exact hfresh h0 hm0 heq
        have happ := nodup_append_singleton h.handles_id_nodup hnot
        simpa [List.map_append] using happ
      · intro h' hh' hclosed e he hekey
        rcases List.mem_append.mp hh' with hh_old | hh_new
        · exact h.closed_no_pending h' hh_old hclosed e he hekey
        · simp only [List.mem_singleton] at hh_new
          subst hh_new
          simp at hclosed
      · intro h' hh' hclosed c hc
        rcases List.mem_append.mp hh' with hh_old | hh_new
        · exact h.closed_no_callbacks h' hh_old hclosed c hc
        · simp only [List.mem_singleton] at hh_new
          subst hh_new
          simp at hclosed
  | @closeHandleToClosing _ hid gen hpresent hnoactive hpending =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        ?_, ?_, h.requests_canonical_nodup, h.timers_id_nodup, h.timer_due_eq,
        h.terminal_keys_nodup, ?_, ?_, h.callbacks_empty_idle, h.callbacks_not_future⟩
      · intro r hr hact
        rcases h.readiness_active_handle r hr hact with ⟨h0, hm0, hid0, hgen0, hph0⟩
        have hne : h0.id ≠ hid := by
          intro heq
          have hfalse := hnoactive r hr (hid0.symm.trans heq)
          rw [hact] at hfalse
          cases hfalse
        refine ⟨h0, ?_, hid0, hgen0, ?_⟩
        · rw [List.mem_map]
          exact ⟨h0, hm0, by simp [closeHandlePhase, hne]⟩
        · simpa [closeHandlePhase, hne] using hph0
      · have hmapp : ((s.handles.map (closeHandlePhase hid .closing)).map (fun h => h.id)) =
            s.handles.map (fun h => h.id) :=
          map_map_preserve (closeHandlePhase hid .closing) (fun h => h.id)
            (by intro x; unfold closeHandlePhase; split <;> rfl) s.handles
        rw [hmapp]
        exact h.handles_id_nodup
      · intro h' hh' hclosed e he hekey
        rw [List.mem_map] at hh'
        rcases hh' with ⟨h0, hm0, rfl⟩
        by_cases heq : h0.id = hid
        · simp [closeHandlePhase, heq] at hclosed
        · have h0closed : h0.phase = .closed := by
            simpa [closeHandlePhase, heq] using hclosed
          exact h.closed_no_pending h0 hm0 h0closed e he
              (by simpa [closeHandlePhase_id] using hekey)
      · intro h' hh' hclosed c hc
        rw [List.mem_map] at hh'
        rcases hh' with ⟨h0, hm0, rfl⟩
        by_cases heq : h0.id = hid
        · simp [closeHandlePhase, heq] at hclosed
        · have h0closed : h0.phase = .closed := by
            simpa [closeHandlePhase, heq] using hclosed
          simpa [closeHandlePhase_id] using h.closed_no_callbacks h0 hm0 h0closed c hc
  | @closeHandleClosed _ hid gen hpresent hnoactive hnoPending hnoCallbacks =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        ?_, ?_, h.requests_canonical_nodup, h.timers_id_nodup, h.timer_due_eq,
        h.terminal_keys_nodup, ?_, ?_, h.callbacks_empty_idle, h.callbacks_not_future⟩
      · intro r hr hact
        rcases h.readiness_active_handle r hr hact with ⟨h0, hm0, hid0, hgen0, hph0⟩
        have hne : h0.id ≠ hid := by
          intro heq
          have hfalse := hnoactive r hr (hid0.symm.trans heq)
          rw [hact] at hfalse
          cases hfalse
        refine ⟨h0, ?_, hid0, hgen0, ?_⟩
        · rw [List.mem_map]
          exact ⟨h0, hm0, by simp [closeHandlePhase, hne]⟩
        · simpa [closeHandlePhase, hne] using hph0
      · have hmapp : ((s.handles.map (closeHandlePhase hid .closed)).map (fun h => h.id)) =
            s.handles.map (fun h => h.id) :=
          map_map_preserve (closeHandlePhase hid .closed) (fun h => h.id)
            (by intro x; unfold closeHandlePhase; split <;> rfl) s.handles
        rw [hmapp]
        exact h.handles_id_nodup
      · intro h' hh' hclosed e he hekey
        rw [List.mem_map] at hh'
        rcases hh' with ⟨h0, hm0, rfl⟩
        by_cases heq : h0.id = hid
        · have hkey : e.key.handleId = hid := by
            simpa [closeHandlePhase, heq] using hekey
          exact hnoPending e he hkey
        · have h0closed : h0.phase = .closed := by
            simpa [closeHandlePhase, heq] using hclosed
          exact h.closed_no_pending h0 hm0 h0closed e he
              (by simpa [closeHandlePhase_id] using hekey)
      · intro h' hh' hclosed c hc
        rw [List.mem_map] at hh'
        rcases hh' with ⟨h0, hm0, rfl⟩
        by_cases heq : h0.id = hid
        · have hc' : c.key.handleId ≠ hid := hnoCallbacks c hc
          simpa [closeHandlePhase, heq] using hc'
        · have h0closed : h0.phase = .closed := by
            simpa [closeHandlePhase, heq] using hclosed
          simpa [closeHandlePhase_id] using h.closed_no_callbacks h0 hm0 h0closed c hc
  | @handleReuse _ hid newGen hclosedHandle =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        ?_, ?_, h.requests_canonical_nodup, h.timers_id_nodup, h.timer_due_eq,
        h.terminal_keys_nodup, ?_, ?_, h.callbacks_empty_idle, h.callbacks_not_future⟩
      · intro r hr hact
        rw [List.mem_map] at hr
        rcases hr with ⟨r0, hr0, rfl⟩
        have hne : r0.handleId ≠ hid := by
          intro heq
          simp [invalidateReadinessEntry, heq] at hact
        have hact0 : r0.active = true := by
          simpa [invalidateReadinessEntry, hne] using hact
        rcases h.readiness_active_handle r0 hr0 hact0 with ⟨h0, hm0, hid0, hgen0, hph0⟩
        have hhne : h0.id ≠ hid := by
          rw [hid0]; exact hne
        refine ⟨h0, ?_, ?_, ?_, ?_⟩
        · rw [List.mem_map]
          exact ⟨h0, hm0, by simp [reuseHandleEntry, hhne]⟩
        · simpa [invalidateReadinessEntry, hne] using hid0
        · simpa [invalidateReadinessEntry, hne] using hgen0
        · simpa [reuseHandleEntry, hhne] using hph0
      · have hmapp : ((s.handles.map (reuseHandleEntry hid newGen)).map (fun h => h.id)) =
            s.handles.map (fun h => h.id) :=
          map_map_preserve (reuseHandleEntry hid newGen) (fun h => h.id)
            (by intro x; unfold reuseHandleEntry; split <;> rfl) s.handles
        rw [hmapp]
        exact h.handles_id_nodup
      · intro h' hh' hclosed e he hekey
        rw [List.mem_map] at hh'
        rcases hh' with ⟨h0, hm0, rfl⟩
        by_cases heq : h0.id = hid
        · simp [reuseHandleEntry, heq] at hclosed
        · have h0closed : h0.phase = .closed := by
            simpa [reuseHandleEntry, heq] using hclosed
          exact h.closed_no_pending h0 hm0 h0closed e he
              (by simpa [reuseHandleEntry_id] using hekey)
      · intro h' hh' hclosed c hc
        rw [List.mem_map] at hh'
        rcases hh' with ⟨h0, hm0, rfl⟩
        by_cases heq : h0.id = hid
        · simp [reuseHandleEntry, heq] at hclosed
        · have h0closed : h0.phase = .closed := by
            simpa [reuseHandleEntry, heq] using hclosed
          simpa [reuseHandleEntry_id] using h.closed_no_callbacks h0 hm0 h0closed c hc
  | @submitRequest _ key kind bound hopen hfresh hbound =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, ?_, h.timers_id_nodup,
        h.timer_due_eq, h.terminal_keys_nodup, ?_, h.closed_no_callbacks,
        h.callbacks_empty_idle, h.callbacks_not_future⟩
      · have hnot : key.canonical ∉ s.requests.map (fun e => e.key.canonical) := by
          intro hm
          rcases List.mem_map.mp hm with ⟨e, he, hcan⟩
          exact hfresh e he hcan
        have hmap : ((s.requests ++
            ([{ key := key, kind := kind, bound := bound, status := .pending }] :
              List RequestEntry)).map
              (fun e => e.key.canonical)) =
            s.requests.map (fun e => e.key.canonical) ++ [key.canonical] := by
          simp [List.map_append]
        rw [hmap]
        exact nodup_append_singleton h.requests_canonical_nodup hnot
      · intro h' hh' hclosed e he hehid
        rcases List.mem_append.mp he with he_old | he_new
        · exact h.closed_no_pending h' hh' hclosed e he_old hehid
        · simp only [List.mem_singleton] at he_new
          subst he_new
          rcases hopen with ⟨h0, h0m, h0id, h0gen, h0phase⟩
          have hsame : h' = h0 :=
            nodup_map_eq_of_mem h.handles_id_nodup hh' h0m
              (by rw [← hehid, h0id])
          have hph := h0phase
          rw [← hsame] at hph
          rw [hclosed] at hph
          cases hph
  | @requestCancel _ key hexists hallpending =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, ?_, h.timers_id_nodup,
        h.timer_due_eq, h.terminal_keys_nodup, ?_, h.closed_no_callbacks,
        h.callbacks_empty_idle, h.callbacks_not_future⟩
      · have hmapp : ((s.requests.map (updateRequestCancel key)).map
            (fun e => e.key.canonical)) =
            s.requests.map (fun e => e.key.canonical) :=
          map_map_preserve (updateRequestCancel key) (fun e => e.key.canonical)
            (by intro x; simp [updateRequestCancel_key]) s.requests
        rw [hmapp]
        exact h.requests_canonical_nodup
      · intro h' hh' hclosed e he hehid
        rw [List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        have hold : e0.status.isPending = false := by
          apply h.closed_no_pending h' hh' hclosed e0 he0
          simpa [updateRequestCancel_key] using hehid
        by_cases hck : e0.key = key
        · have hp := hallpending e0 he0 hck
          rw [hp] at hold
          simp [IoRequestStatus.isPending] at hold
        · simpa [updateRequestCancel, hck] using hold
  | @readinessRegister _ hid gen tok hopen hfresh =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        ?_, h.handles_id_nodup, h.requests_canonical_nodup, h.timers_id_nodup,
        h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, h.callbacks_empty_idle, h.callbacks_not_future⟩
      · intro r hr hact
        rcases List.mem_append.mp hr with hr_old | hr_new
        · exact h.readiness_active_handle r hr_old hact
        · simp only [List.mem_singleton] at hr_new
          subst hr_new
          rcases hopen with ⟨h0, hm0, hid0, hgen0, hph0⟩
          exact ⟨h0, hm0, hid0, hgen0, hph0⟩
  | @readinessObserve _ hid gen tok hactive hopen =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        h.timers_id_nodup, h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, h.callbacks_empty_idle, h.callbacks_not_future⟩
  | @readinessCancel _ hid gen tok hactive =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        ?_, h.handles_id_nodup, h.requests_canonical_nodup, h.timers_id_nodup,
        h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, h.callbacks_empty_idle, h.callbacks_not_future⟩
      · intro r hr hact
        rw [List.mem_map] at hr
        rcases hr with ⟨r0, hr0, rfl⟩
        by_cases hmatch : r0.handleId = hid ∧ r0.generation = gen ∧ r0.tokenId = tok
        · simp [cancelReadinessEntry, hmatch] at hact
        · have hact0 : r0.active = true := by
            simpa [cancelReadinessEntry, hmatch] using hact
          simpa [cancelReadinessEntry, hmatch] using h.readiness_active_handle r0 hr0 hact0
  | @recordCallback _ key kind hphase hlock hlive =>
      refine ⟨?_, ?_, ?_, ?_, rfl, h.wake_accounting, h.readiness_active_handle,
        h.handles_id_nodup, h.requests_canonical_nodup, h.timers_id_nodup,
        h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending, ?_, ?_, ?_⟩
      · intro hx; rw [hphase] at hx; cases hx
      · intro hx; rw [hphase] at hx; cases hx
      · intro _; exact hlock
      · intro hx; rw [hphase] at hx; cases hx
      · intro h' hh' hclosed c hc
        rcases List.mem_append.mp hc with hc_old | hc_new
        · exact h.closed_no_callbacks h' hh' hclosed c hc_old
        · simp only [List.mem_singleton] at hc_new
          subst hc_new
          rcases hlive with ⟨h0, h0m, h0id, h0gen, h0phase⟩
          intro heq
          have hsame : h' = h0 :=
            nodup_map_eq_of_mem h.handles_id_nodup hh' h0m
              (heq.symm.trans h0id.symm)
          rw [hsame] at hclosed
          exact h0phase hclosed
      · intro hx; rw [hphase] at hx; cases hx
      · intro c hc
        rcases List.mem_append.mp hc with hc_old | hc_new
        · exact h.callbacks_not_future c hc_old
        · simp only [List.mem_singleton] at hc_new
          subst hc_new
          simp
  | @drainCallback _ c rest hphase hlock hhead hpending hcurrent hfreshTerminal =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, ?_, h.timers_id_nodup,
        h.timer_due_eq, ?_, ?_, ?_, ?_, ?_⟩
      · have hmapp : ((s.requests.map (updateRequestTerminal c.key c.kind)).map
            (fun e => e.key.canonical)) =
            s.requests.map (fun e => e.key.canonical) :=
          map_map_preserve (updateRequestTerminal c.key c.kind) (fun e => e.key.canonical)
            (by intro x; simp [updateRequestTerminal_key]) s.requests
        rw [hmapp]
        exact h.requests_canonical_nodup
      · have hnot : c.key ∉ s.terminalEvents.map Prod.fst := by
          intro hm
          rcases List.mem_map.mp hm with ⟨te, hte, hkey⟩
          exact hfreshTerminal te hte hkey
        have hmap : ((s.terminalEvents ++ [(c.key, c.kind)]).map Prod.fst) =
            s.terminalEvents.map Prod.fst ++ [c.key] := by
          simp [List.map_append]
        rw [hmap]
        exact nodup_append_singleton h.terminal_keys_nodup hnot
      · intro h' hh' hclosed e he hehid
        rw [List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        have hold : e0.status.isPending = false := by
          apply h.closed_no_pending h' hh' hclosed e0 he0
          simpa [updateRequestTerminal_key] using hehid
        by_cases hck : e0.key = c.key
        · simp [updateRequestTerminal, hck, IoRequestStatus.isPending]
        · simpa [updateRequestTerminal, hck] using hold
      · intro h' hh' hclosed c' hc'
        have hc_rest : c' ∈ rest := by simpa using hc'
        have hmem : c' ∈ s.callbacks := by
          rw [hhead]
          exact List.mem_cons.mpr (Or.inr hc_rest)
        exact h.closed_no_callbacks h' hh' hclosed c' hmem
      · intro hx; rw [hphase] at hx; cases hx
      · intro c' hc'
        have hc_rest : c' ∈ rest := by simpa using hc'
        have hmem : c' ∈ s.callbacks := by
          rw [hhead]
          exact List.mem_cons.mpr (Or.inr hc_rest)
        simpa using h.callbacks_not_future c' hmem
  | @timerArm _ tid gen tok duration hstrict =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        ?_, ?_, h.terminal_keys_nodup, h.closed_no_pending, h.closed_no_callbacks,
        h.callbacks_empty_idle, h.callbacks_not_future⟩
      · have hmap : ((s.timers.filter (keepTimerExcept tid) ++
            ([{ id := tid, generation := gen, tokenId := tok, due := s.clock + duration,
                armedAt := s.clock, duration := duration, status := .armed }] :
                List TimerEntry)).map
              (fun e => e.id)) =
            (s.timers.filter (keepTimerExcept tid)).map (fun e => e.id) ++ [tid] := by
          simp [List.map_append]
        rw [hmap]
        have hnew : tid ∉ (s.timers.filter (keepTimerExcept tid)).map (fun e => e.id) := by
          intro hm
          rcases List.mem_map.mp hm with ⟨x, hx, hxid⟩
          have hp := (List.mem_filter.mp hx).2
          unfold keepTimerExcept at hp
          have hne : x.id ≠ tid := of_decide_eq_true hp
          exact hne hxid
        have hfilt : ((s.timers.filter (keepTimerExcept tid)).map (fun e => e.id)).Nodup :=
          List.Sublist.nodup (List.Sublist.map (fun e => e.id)
            (List.filter_sublist (p := keepTimerExcept tid) (l := s.timers))) h.timers_id_nodup
        exact nodup_append_singleton hfilt hnew
      · intro e he
        rcases List.mem_append.mp he with he_filtered | he_new
        · have he_old : e ∈ s.timers := mem_map_of_mem_filter he_filtered
          exact h.timer_due_eq e he_old
        · simp only [List.mem_singleton] at he_new
          subst he_new
          simp
  | @timerCancel _ tid gen tok hready =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        ?_, ?_, h.terminal_keys_nodup, h.closed_no_pending, h.closed_no_callbacks,
        h.callbacks_empty_idle, h.callbacks_not_future⟩
      · have hmapp : ((s.timers.map (timerCancelEntry tid gen tok)).map
            (fun e => e.id)) = s.timers.map (fun e => e.id) :=
          map_map_preserve (timerCancelEntry tid gen tok) (fun e => e.id)
            (by intro x; unfold timerCancelEntry; split <;> rfl) s.timers
        rw [hmapp]
        exact h.timers_id_nodup
      · intro e he
        rw [List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        unfold timerCancelEntry
        split
        · exact h.timer_due_eq e0 he0
        · exact h.timer_due_eq e0 he0
  | @timerFire _ tid gen hready =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, h.wake_accounting,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        ?_, ?_, h.terminal_keys_nodup, h.closed_no_pending, h.closed_no_callbacks,
        h.callbacks_empty_idle, h.callbacks_not_future⟩
      · have hmapp : ((s.timers.map (timerFireEntry tid gen)).map
            (fun e => e.id)) = s.timers.map (fun e => e.id) :=
          map_map_preserve (timerFireEntry tid gen) (fun e => e.id)
            (by intro x; unfold timerFireEntry; split <;> rfl) s.timers
        rw [hmapp]
        exact h.timers_id_nodup
      · intro e he
        rw [List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        unfold timerFireEntry
        split
        · exact h.timer_due_eq e0 he0
        · exact h.timer_due_eq e0 he0
  | @wakeCrossThread _ tok =>
      refine ⟨h.idle_lock_released, h.applying_lock_held, h.polling_lock_held,
        h.draining_lock_released, h.no_lean_callback_under_lock, ?_,
        h.readiness_active_handle, h.handles_id_nodup, h.requests_canonical_nodup,
        h.timers_id_nodup, h.timer_due_eq, h.terminal_keys_nodup, h.closed_no_pending,
        h.closed_no_callbacks, h.callbacks_empty_idle, h.callbacks_not_future⟩
      · have hw := h.wake_accounting
        cases hp : s.wakePending with
        | true =>
            simp [hp] at hw ⊢
            omega
        | false =>
            simp [hp] at hw ⊢
            omega

theorem loop_reachable_inv {s : LoopState} (h : LoopReachable s) : LoopInv s := by
  induction h with
  | init => exact loop_initial_inv
  | step _ hstep ih => exact loop_step_inv hstep ih

/-! ## Boolean invariant soundness -/

theorem phaseLockB_fields {s : LoopState} (h : phaseLockB s = true) :
    (s.phase = .idle → s.backendLockHeld = false) ∧
    (s.phase = .applying → s.backendLockHeld = true) ∧
    (s.phase = .polling → s.backendLockHeld = true) ∧
    (s.phase = .draining → s.backendLockHeld = false) := by
  cases hp : s.phase <;> simp [phaseLockB, hp] at h ⊢ <;> simp_all

theorem readinessActiveHandleB_sound {s : LoopState}
    (h : readinessActiveHandleB s = true) :
    ∀ r ∈ s.readiness, r.active = true →
      ∃ h' ∈ s.handles, h'.id = r.handleId ∧ h'.generation = r.generation ∧
        h'.phase = .open := by
  intro r hr hact
  have hall := (List.all_eq_true.mp h) r hr
  simp [hact] at hall
  rcases hall with ⟨h', h'm, hid, hgen, hphase⟩
  exact ⟨h', h'm, hid, hgen, hphase⟩

theorem timerDueEqB_sound {s : LoopState} (h : timerDueEqB s = true) :
    ∀ e ∈ s.timers, e.due = e.armedAt + e.duration := by
  intro e he
  exact of_decide_eq_true ((List.all_eq_true.mp h) e he)

theorem closedNoPendingB_sound {s : LoopState} (h : closedNoPendingB s = true) :
    ∀ h' ∈ s.handles, h'.phase = .closed →
      ∀ e ∈ s.requests, e.key.handleId = h'.id → e.status.isPending = false := by
  intro h' hm hclosed e em heq
  have hall := (List.all_eq_true.mp h) h' hm
  simp [hclosed] at hall
  rcases hall e em with hne | hfalse
  · exact absurd heq hne
  · exact hfalse

theorem closedNoCallbacksB_sound {s : LoopState}
    (h : closedNoCallbacksB s = true) :
    ∀ h' ∈ s.handles, h'.phase = .closed →
      ∀ c ∈ s.callbacks, c.key.handleId ≠ h'.id := by
  intro h' hm hclosed c cm
  have hall := (List.all_eq_true.mp h) h' hm
  simp [hclosed] at hall
  exact hall c cm

theorem callbacksEmptyIdleB_sound {s : LoopState}
    (h : callbacksEmptyIdleB s = true) : s.phase = .idle → s.callbacks = [] := by
  intro hp
  have hd := of_decide_eq_true h
  simp [hp] at hd
  exact hd

theorem callbacksNotFutureB_sound {s : LoopState}
    (h : callbacksNotFutureB s = true) :
    ∀ c ∈ s.callbacks, c.iteration ≤ s.iteration := by
  intro c hc
  exact of_decide_eq_true ((List.all_eq_true.mp h) c hc)

theorem loopInvB_sound {s : LoopState} (h : loopInvB s = true) : LoopInv s := by
  unfold loopInvB at h
  simp only [Bool.and_eq_true, beq_iff_eq] at h
  rcases h with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hphase, hcb⟩, hwake⟩, hready⟩, hhandles⟩, hreqs⟩,
    htimers⟩, hdue⟩, hterm⟩, hclosedp⟩, hclosedc⟩, hcbempty⟩, hcbfuture⟩
  rcases phaseLockB_fields hphase with ⟨hidle, happlying, hpolling, hdraining⟩
  exact ⟨hidle, happlying, hpolling, hdraining, hcb, of_decide_eq_true hwake,
    readinessActiveHandleB_sound hready, of_decide_eq_true hhandles,
    of_decide_eq_true hreqs, of_decide_eq_true htimers, timerDueEqB_sound hdue,
    of_decide_eq_true hterm, closedNoPendingB_sound hclosedp,
    closedNoCallbacksB_sound hclosedc, callbacksEmptyIdleB_sound hcbempty,
    callbacksNotFutureB_sound hcbfuture⟩

/-! ## Formalization-contract theorems -/

/-- FC-V272-2: a callback record is enqueued only under the polling lock without settling or
executing Lean code under that lock. -/
theorem callback_record_only_under_lock {s t : LoopState}
    {key : LeanInCore.Model.RuntimeContract.RequestKey}
    {kind : LeanInCore.Model.RuntimeContract.IoTerminalKind}
    (h : LoopStep (.recordCallback key kind) s t) :
    s.phase = .polling ∧ s.backendLockHeld = true ∧ t.backendLockHeld = true ∧
      t.callbackExecutionsInLock = 0 ∧
      t.callbacks = s.callbacks ++ [{ key := key, kind := kind, iteration := s.iteration }] ∧
      t.requests = s.requests := by
  cases h with
  | recordCallback hphase hlock _ =>
      refine ⟨hphase, hlock, hlock, rfl, rfl, rfl⟩

/-- FC-V272-2: draining requires the released lock in the draining phase. -/
theorem callback_drain_requires_released_lock {s t : LoopState}
    (h : LoopStep .drainCallback s t) :
    s.phase = .draining ∧ s.backendLockHeld = false := by
  cases h with
  | drainCallback _ _ hphase hlock _ _ _ _ =>
      exact ⟨hphase, hlock⟩

/-- FC-V272-3: arming records `due = clock + duration` in the requested generation. -/
theorem timer_arm_due_equation {s t : LoopState} {tid : TimerId} {gen : Generation}
    {tok : TokenId} {duration : Nat}
    (h : LoopStep (.timerArm tid gen tok duration) s t) :
    ∃ e ∈ t.timers, e.id = tid ∧ e.generation = gen ∧ e.tokenId = tok ∧
      e.due = s.clock + duration ∧ e.status = .armed := by
  cases h with
  | timerArm _ =>
      refine ⟨{ id := tid, generation := gen, tokenId := tok, due := s.clock + duration,
                armedAt := s.clock, duration := duration, status := .armed }, ?_,
                rfl, rfl, rfl, rfl, rfl⟩
      simp

/-- FC-V272-3: firing requires an armed entry at the requested generation whose due time is
reached. -/
theorem timer_fire_requires_armed_due_generation {s t : LoopState} {tid : TimerId}
    {gen : Generation} (h : LoopStep (.timerFire tid gen) s t) :
    ∃ e ∈ s.timers, e.id = tid ∧ e.generation = gen ∧ e.status = .armed ∧
      e.due ≤ s.clock := by
  cases h with
  | timerFire ready => exact ready

/-- Explicit clock advance is monotone. -/
theorem clock_advance_monotone (s : LoopState) (n : Nat) :
    s.clock ≤ s.clock + n :=
  Nat.le_add_right s.clock n

/-- The clock-read operation leaves the loop state unchanged. -/
theorem clock_now_state_unchanged {s t : LoopState} (h : LoopStep .clockNow s t) :
    t = s := by
  cases h
  rfl

/-- FC-V272-4: readiness observation increments the observation count and leaves the interest
active and unchanged. -/
theorem readiness_observe_non_consuming {s t : LoopState} {hid : HandleId}
    {gen : Generation} {tok : TokenId}
    (h : LoopStep (.readinessObserve hid gen tok) s t) :
    ∃ r ∈ s.readiness, r.handleId = hid ∧ r.generation = gen ∧ r.tokenId = tok ∧
      r.active = true ∧ t.readiness = s.readiness ∧
      t.readinessObservations = s.readinessObservations + 1 := by
  cases h with
  | readinessObserve hactive _ =>
      rcases hactive with ⟨r, hr, hhid, hgen, htok, hact⟩
      exact ⟨r, hr, hhid, hgen, htok, hact, rfl, rfl⟩

/-- FC-V272-4: a cross-thread wake increments notifications and coalesces into the pending bit
when one is already pending. -/
theorem wake_cross_thread_coalesces {s t : LoopState} {tok : TokenId}
    (h : LoopStep (.wakeCrossThread tok) s t) :
    t.wakeNotifications = s.wakeNotifications + 1 ∧
      (s.wakePending = true → t.wakePending = true ∧
        t.wakeCoalesced = s.wakeCoalesced + 1) ∧
      (s.wakePending = false → t.wakePending = true ∧
        t.wakeCoalesced = s.wakeCoalesced) := by
  cases h with
  | @wakeCrossThread _ tok =>
      refine ⟨rfl, ?_, ?_⟩
      · intro hp
        exact ⟨rfl, by simp [hp]⟩
      · intro hf
        exact ⟨rfl, by simp [hf]⟩

/-- FC-V272-4: a closed handle has no pending request. -/
theorem close_handle_no_pending_when_closed {s t : LoopState} {hid : HandleId}
    {gen : Generation} (h : LoopStep (.closeHandle hid gen) s t) :
    ∀ h' ∈ t.handles, h'.id = hid → h'.phase = .closed →
      ∀ e ∈ t.requests, e.key.handleId = hid → e.status.isPending = false := by
  cases h with
  | @closeHandleToClosing _ hid gen hpresent hnoactive hpending =>
      intro h' hh' hhid hclosed
      rw [List.mem_map] at hh'
      rcases hh' with ⟨h0, hm0, rfl⟩
      rw [closeHandlePhase_id] at hhid
      simp [closeHandlePhase, hhid] at hclosed
  | @closeHandleClosed _ hid gen hpresent hnoactive hnoPending hnoCallbacks =>
      intro h' hh' hhid hclosed e he hehid
      rw [List.mem_map] at hh'
      rcases hh' with ⟨h0, hm0, rfl⟩
      exact hnoPending e he hehid

/-! ## Capability mapping and projection -/

/-- Map each modeled loop operation to its shared capability kind where the capability seam names
it. Listener and stream operations remain in the shared seam and are not re-modeled here. -/
@[expose] def LoopOp.capabilityKind? : LoopOp → Option CapabilityKind
  | .readinessRegister _ _ _ => some .readinessRegister
  | .readinessCancel _ _ _ => some .readinessCancel
  | .requestCancel _ => some .cancel
  | .closeHandle _ _ => some .closeHandle
  | .timerArm _ _ _ _ => some .timerArm
  | .timerCancel _ _ _ => some .timerCancel
  | .clockNow => some .clockNow
  | .wakeCrossThread _ => some .wakeCrossThread
  | _ => none

/-- Projection helper used by `mapped_capability_member`. -/
@[expose] def opCapability? (op : LoopOp) : Option CapabilityKind := op.capabilityKind?

/-- Project the concrete loop state into the shared identity-keyed seam state. Listener/stream
child claims and reservations stay in the shared contract and project empty here. -/
@[expose] def projectLoopState (s : LoopState) : IoSeamState :=
  { clock := s.clock
    handles := s.handles.map fun h =>
      { id := h.id, generation := h.generation, phase := h.phase,
        isListener := h.isListener, isStream := h.isStream, bound := h.bound }
    requests := s.requests.map fun e =>
      { key := e.key, bound := e.bound, kind := e.kind, status := e.status }
    readiness := s.readiness.map fun r =>
      { handleId := r.handleId, generation := r.generation,
        tokenId := r.tokenId, active := r.active }
    readinessObservations := s.readinessObservations
    timers := s.timers.map fun e =>
      { id := e.id, generation := e.generation, tokenId := e.tokenId, due := e.due,
        armed := decide (e.status = .armed), fired := decide (e.status = .fired) }
    loopWakePending := s.wakePending
    loopWakeCoalesced := s.wakeCoalesced
    terminalEvents := s.terminalEvents
    reservedChildren := []
    claimedChildren := [] }

theorem projectLoopState_handles_agree (s : LoopState) :
    (projectLoopState s).handles.map (fun h => (h.id, h.generation, h.phase)) =
      s.handles.map (fun h => (h.id, h.generation, h.phase)) := by
  simp [projectLoopState]

theorem projectLoopState_requests_agree (s : LoopState) :
    (projectLoopState s).requests.map (fun e => (e.key, e.kind, e.bound, e.status)) =
      s.requests.map (fun e => (e.key, e.kind, e.bound, e.status)) := by
  simp [projectLoopState]

theorem projectLoopState_readiness_agree (s : LoopState) :
    (projectLoopState s).readiness.map (fun r => (r.handleId, r.generation, r.tokenId, r.active)) =
      s.readiness.map (fun r => (r.handleId, r.generation, r.tokenId, r.active)) := by
  simp [projectLoopState]

theorem projectLoopState_timers_agree (s : LoopState) :
    (projectLoopState s).timers.map
        (fun e => (e.id, e.generation, e.tokenId, e.due, e.armed, e.fired)) =
      s.timers.map (fun e => (e.id, e.generation, e.tokenId, e.due,
        decide (e.status = .armed), decide (e.status = .fired))) := by
  simp [projectLoopState]

/-- A near-miss projection that flips the wake-pending bit. -/
@[expose] def projectLoopStateNearMiss (s : LoopState) : IoSeamState :=
  { projectLoopState s with loopWakePending := !s.wakePending }

theorem projectLoopStateNearMiss_rejected (s : LoopState) :
    (projectLoopStateNearMiss s).loopWakePending ≠ s.wakePending ∨
      (projectLoopStateNearMiss s).clock ≠ s.clock := by
  left
  have hne : (!s.wakePending) ≠ s.wakePending := by
    cases s.wakePending <;> decide
  simp [projectLoopStateNearMiss, projectLoopState]

/-- FC-V272-5: mapped loop operations land in the shared capability register. -/
theorem mapped_capability_member {op : LoopOp}
    {k : LeanInCore.Model.RuntimeContract.CapabilityKind}
    (h : opCapability? op = some k) :
    k ∈ LeanInCore.Model.RuntimeContract.capabilityRegister := by
  unfold opCapability? LoopOp.capabilityKind? at h
  cases op <;> simp_all <;> exact capabilityRegister_complete k

/-- FC-V272-5: the concrete loop state projects to the shared seam state with clock and wake
accounting field agreement. -/
theorem projectLoopState_fields (s : LoopState) :
    (projectLoopState s).clock = s.clock ∧
      (projectLoopState s).loopWakePending = s.wakePending ∧
      (projectLoopState s).loopWakeCoalesced = s.wakeCoalesced := by
  simp [projectLoopState]

/-! ## Named platform assumption register -/

/-- Four-class classification for event-loop seam assumptions. -/
inductive SeamAssumptionClass where
  | platformGuarantee
  | implementationDuty
  | adapterAssumption
  | empiricalAdaptationCue
deriving DecidableEq, Repr

/-- The twelve named event-loop seam assumptions. -/
inductive EventLoopAssumptionId where
  | loopOwnerSerialization
  | callbackRecordOnlyNoLeanUnderLock
  | completionIterationOrdering
  | timerDueAndGeneration
  | readinessNonConsuming
  | wakeCoalescing
  | closeSettlementNoSilentDrop
  | monotoneClockA7
  | carrierThreadA6
  | crossThreadWakeTransport
  | eventLoopTransportProfile
  | libuvAdapterObservedBehavior
deriving DecidableEq, Repr

/-- One assumption register entry with its statement, optional scheduler-premise cross-references
and explicit unverified status. -/
structure SeamAssumptionEntry where
  id : EventLoopAssumptionId
  statement : String
  premises : List SchedulerAxiomId := []
  verified : Bool := false
deriving DecidableEq, Repr

@[expose] def seamAssumptionClass : EventLoopAssumptionId → SeamAssumptionClass
  | .loopOwnerSerialization => .implementationDuty
  | .callbackRecordOnlyNoLeanUnderLock => .implementationDuty
  | .completionIterationOrdering => .implementationDuty
  | .timerDueAndGeneration => .implementationDuty
  | .readinessNonConsuming => .implementationDuty
  | .wakeCoalescing => .implementationDuty
  | .closeSettlementNoSilentDrop => .implementationDuty
  | .monotoneClockA7 => .platformGuarantee
  | .carrierThreadA6 => .platformGuarantee
  | .crossThreadWakeTransport => .adapterAssumption
  | .eventLoopTransportProfile => .adapterAssumption
  | .libuvAdapterObservedBehavior => .empiricalAdaptationCue

/-- The closed twelve-entry assumption register in manifest order: 2 platform guarantees,
7 implementation duties, 2 adapter assumptions and 1 empirical adaptation cue. -/
@[expose] def seamAssumptionRegister : List SeamAssumptionEntry :=
  [ { id := .loopOwnerSerialization, statement :=
      "Owes that each loop belongs to one owner thread and performs one iteration at a time." },
    { id := .callbackRecordOnlyNoLeanUnderLock, statement :=
      "Owes that backend callbacks only enqueue records under the backend lock and never enter Lean or settle requests there." },
    { id := .completionIterationOrdering, statement :=
      "Owes that completion settlement happens only in the drain phase after the lock is released, in FIFO iteration order." },
    { id := .timerDueAndGeneration, statement :=
      "Owes due time equal to explicit clock plus duration, strictly advancing re-arm generations, and refusal of stale, duplicate or early fires." },
    { id := .readinessNonConsuming, statement :=
      "Owes that readiness observation leaves the interest active and consumes no data." },
    { id := .wakeCoalescing, statement :=
      "Owes that cross-thread wake calls coalesce into one pending bit with exact notification, coalesce and drain accounting." },
    { id := .closeSettlementNoSilentDrop, statement :=
      "Owes that close is refused with active readiness, reaches closed only with no pending request or undrained callback, and cannot silently drop a completion." },
    { id := .monotoneClockA7, statement :=
      "Platform guarantee A7: the explicit clock is non-decreasing and advances only by stated clock-advance events; no resolution or wall-clock guarantee is supplied.", premises := [.a7] },
    { id := .carrierThreadA6, statement :=
      "Platform guarantee A6: a dedicated task creates an OS thread and creation precedes its first instruction; each carrier thread owns its loop.", premises := [.a6] },
    { id := .crossThreadWakeTransport, statement :=
      "Adapter assumption: the selected backend provides a cross-thread wake transport matched by loop progress; conditional on the backend choice, with no liveness bound and no libuv or OS proof supplied.", premises := [.a6] },
    { id := .eventLoopTransportProfile, statement :=
      "Adapter assumption: the selected backend supplies its clock, wake, cancellation and buffer-retirement profile; conditional on the backend choice, with no libuv or OS proof supplied.", premises := [.a6, .a7] },
    { id := .libuvAdapterObservedBehavior, statement :=
      "Empirical adaptation cue only: observed libuv adapter callbacks, close ordering and timer behavior are compared against the named duties; this is not a libuv or OS proof." } ]

@[expose] def seamAssumptionVerified (a : EventLoopAssumptionId) : Bool :=
  match seamAssumptionRegister.find? (fun e => e.id == a) with
  | some e => e.verified
  | none => false

theorem seamAssumptionRegister_nodup :
    (seamAssumptionRegister.map (fun e => e.id)).Nodup := by
  decide

theorem seamAssumptionRegister_complete (a : EventLoopAssumptionId) :
    a ∈ seamAssumptionRegister.map (fun e => e.id) := by
  cases a <;> decide

theorem seamAssumptionClass_counts :
    (seamAssumptionRegister.filter
        (fun e => seamAssumptionClass e.id == .platformGuarantee)).length = 2 ∧
      (seamAssumptionRegister.filter
        (fun e => seamAssumptionClass e.id == .implementationDuty)).length = 7 ∧
      (seamAssumptionRegister.filter
        (fun e => seamAssumptionClass e.id == .adapterAssumption)).length = 2 ∧
      (seamAssumptionRegister.filter
        (fun e => seamAssumptionClass e.id == .empiricalAdaptationCue)).length = 1 := by
  decide

theorem no_seam_assumption_discharged (a : EventLoopAssumptionId) :
    seamAssumptionVerified a = false := by
  cases a <;> decide

theorem seamAssumptionRegister_all_unverified :
    seamAssumptionRegister.all (fun e => !e.verified) = true := by
  simp [seamAssumptionRegister]

/-- Scheduler-premise cross-references for the seam assumptions that carry one. -/
@[expose] def seamAssumptionPremises : EventLoopAssumptionId → List SchedulerAxiomId
  | .carrierThreadA6 => [.a6]
  | .monotoneClockA7 => [.a7]
  | .crossThreadWakeTransport => [.a6]
  | .eventLoopTransportProfile => [.a6, .a7]
  | _ => []

theorem seamAssumptionPremises_subset (a : EventLoopAssumptionId) :
    ∀ ax ∈ seamAssumptionPremises a, ax ∈ schedulerAxiomRegister := by
  intro ax hax
  cases a with
  | carrierThreadA6 =>
      simp [seamAssumptionPremises] at hax
      rw [hax]
      exact schedulerAxiomRegister_complete .a6
  | monotoneClockA7 =>
      simp [seamAssumptionPremises] at hax
      rw [hax]
      exact schedulerAxiomRegister_complete .a7
  | crossThreadWakeTransport =>
      simp [seamAssumptionPremises] at hax
      rw [hax]
      exact schedulerAxiomRegister_complete .a6
  | eventLoopTransportProfile =>
      simp [seamAssumptionPremises] at hax
      rcases hax with rfl | rfl
      · exact schedulerAxiomRegister_complete .a6
      · exact schedulerAxiomRegister_complete .a7
  | _ => simp [seamAssumptionPremises] at hax

/-! ## Witness identifiers and controls -/

@[expose] def witnessHandleId : HandleId := ⟨1⟩
@[expose] def witnessGeneration0 : Generation := ⟨0⟩
@[expose] def witnessGeneration1 : Generation := ⟨1⟩
@[expose] def witnessGeneration2 : Generation := ⟨2⟩
@[expose] def witnessGeneration3 : Generation := ⟨3⟩
@[expose] def witnessTimerId : TimerId := ⟨1⟩
@[expose] def witnessTokenId : TokenId := ⟨1⟩
@[expose] def witnessTokenId2 : TokenId := ⟨2⟩
@[expose] def witnessRequestId : RequestId := ⟨1⟩
@[expose] def witnessRequestKey : RequestKey :=
  { handleId := witnessHandleId, generation := witnessGeneration0,
    requestId := witnessRequestId, tokenId := witnessTokenId }
@[expose] def witnessTerminalKind : IoTerminalKind := .readCompleted 4 false

@[expose] def leanCallbackUnderLockMutant : LoopState :=
  { loopInitial with
    phase := .polling
    backendLockHeld := true
    callbackExecutionsInLock := 1 }

theorem leanCallbackUnderLockMutant_breaks :
    ¬ LoopInv leanCallbackUnderLockMutant := by
  intro h
  have h0 : (1 : Nat) = 0 := by
    simpa [leanCallbackUnderLockMutant, loopInitial] using h.no_lean_callback_under_lock
  omega

@[expose] def consumingReadinessBefore : LoopState :=
  { loopInitial with
    handles := [{ id := witnessHandleId, generation := witnessGeneration0,
                  phase := .open }]
    readiness := [{ handleId := witnessHandleId, generation := witnessGeneration0,
                    tokenId := witnessTokenId, active := true }] }

@[expose] def consumingReadinessMutant : LoopState :=
  { consumingReadinessBefore with
    readiness := [{ handleId := witnessHandleId, generation := witnessGeneration0,
                    tokenId := witnessTokenId, active := false }]
    readinessObservations := 1 }

theorem consumingReadinessMutant_breaks :
    consumingReadinessMutant.readiness ≠ consumingReadinessBefore.readiness := by
  intro h
  have hmap := congrArg (List.map (fun r : ReadinessEntry => r.active)) h
  simp [consumingReadinessMutant, consumingReadinessBefore] at hmap

@[expose] def doubleSettlementMutant : LoopState :=
  { loopInitial with
    terminalEvents := [(witnessRequestKey, witnessTerminalKind),
                       (witnessRequestKey, witnessTerminalKind)]
    settledCount := 2 }

theorem doubleSettlementMutant_breaks :
    ¬ LoopInv doubleSettlementMutant := by
  intro h
  have h0 := h.terminal_keys_nodup
  simp [doubleSettlementMutant] at h0

@[expose] def silentDropCloseMutant : LoopState :=
  { loopInitial with
    handles := [{ id := witnessHandleId, generation := witnessGeneration0,
                  phase := .closed }]
    requests := [{ key := witnessRequestKey, kind := .streamRead, bound := 4,
                   status := .pending }] }

theorem silentDropCloseMutant_breaks :
    ¬ LoopInv silentDropCloseMutant := by
  intro h
  have h0 := h.closed_no_pending
    ({ id := witnessHandleId, generation := witnessGeneration0, phase := .closed } : LoopHandle)
    (by simp [silentDropCloseMutant]) rfl
    ({ key := witnessRequestKey, kind := .streamRead, bound := 4,
       status := .pending } : RequestEntry)
    (by simp [silentDropCloseMutant])
    (by simp [witnessRequestKey])
  simp [IoRequestStatus.isPending] at h0

@[expose] def uncoalescedWakeMutant : LoopState :=
  { loopInitial with
    wakePending := true
    wakeNotifications := 2
    wakeCoalesced := 0
    wakeDrains := 0 }

theorem uncoalescedWakeMutant_breaks :
    ¬ LoopInv uncoalescedWakeMutant := by
  intro h
  have hw : (2 : Nat) = 1 := by
    simpa [uncoalescedWakeMutant, loopInitial] using h.wake_accounting
  omega

/-! ## Refusal theorems -/

theorem timer_fire_stale_generation_refused {s : LoopState} {tid : TimerId}
    {gen : Generation}
    (hstale : ∀ e ∈ s.timers, e.id = tid → e.generation ≠ gen) :
    ∀ t, ¬ LoopStep (.timerFire tid gen) s t := by
  intro t hstep
  cases hstep with
  | timerFire ready =>
      rcases ready with ⟨e, he, hid, hgen, _⟩
      exact hstale e he hid hgen

theorem timer_cancel_stale_refused {s : LoopState} {tid : TimerId}
    {gen : Generation} {tok : TokenId}
    (hstale : ∀ e ∈ s.timers, e.id = tid → e.generation = gen → e.tokenId = tok →
      e.status ≠ .armed) :
    ∀ t, ¬ LoopStep (.timerCancel tid gen tok) s t := by
  intro t hstep
  cases hstep with
  | timerCancel ready =>
      rcases ready with ⟨e, he, hid, hgen, htok, harm⟩
      exact hstale e he hid hgen htok harm

theorem timer_fire_before_due_refused {s : LoopState} {tid : TimerId}
    {gen : Generation}
    (hfuture : ∀ e ∈ s.timers, e.id = tid → e.generation = gen → s.clock < e.due) :
    ∀ t, ¬ LoopStep (.timerFire tid gen) s t := by
  intro t hstep
  cases hstep with
  | timerFire ready =>
      rcases ready with ⟨e, he, hid, hgen, _harm, hle⟩
      have hgt := hfuture e he hid hgen
      omega

theorem close_handle_active_readiness_refused {s : LoopState} {hid : HandleId}
    {gen : Generation}
    (hactive : ∃ r ∈ s.readiness, r.handleId = hid ∧ r.active = true) :
    ∀ t, ¬ LoopStep (.closeHandle hid gen) s t := by
  intro t hstep
  cases hstep with
  | @closeHandleToClosing _ _ _ present noActiveReadiness pending =>
      rcases hactive with ⟨r, hr, hhid, hact⟩
      have hfalse := noActiveReadiness r hr hhid
      rw [hact] at hfalse
      cases hfalse
  | @closeHandleClosed _ _ _ present noActiveReadiness noPending noCallbacks =>
      rcases hactive with ⟨r, hr, hhid, hact⟩
      have hfalse := noActiveReadiness r hr hhid
      rw [hact] at hfalse
      cases hfalse

theorem close_handle_closed_refused {s : LoopState} {hid : HandleId}
    {gen : Generation}
    (hclosed : ∀ h ∈ s.handles, h.id = hid → h.phase = .closed) :
    ∀ t, ¬ LoopStep (.closeHandle hid gen) s t := by
  intro t hstep
  cases hstep with
  | @closeHandleToClosing _ _ _ present noActiveReadiness pending =>
      rcases present with ⟨h, hm, hhid, _hgen, hopen⟩
      have hph := hclosed h hm hhid
      rw [hph] at hopen
      cases hopen
  | @closeHandleClosed _ _ _ present noActiveReadiness noPending noCallbacks =>
      rcases present with ⟨h, hm, hhid, _hgen, hphase⟩
      have hph := hclosed h hm hhid
      rw [hph] at hphase
      rcases hphase with hph' | hph' <;> cases hph'

theorem handle_reuse_invalidates_readiness {s t : LoopState} {hid : HandleId}
    {newGen : Generation} (h : LoopStep (.handleReuse hid newGen) s t) :
    ∀ r ∈ t.readiness, r.handleId = hid → r.active = false := by
  intro r hr hhid
  cases h with
  | handleReuse closed =>
      rw [List.mem_map] at hr
      rcases hr with ⟨r0, _hr0, rfl⟩
      by_cases hh : r0.handleId = hid
      · simp [invalidateReadinessEntry, hh]
      · simp [invalidateReadinessEntry, hh] at hhid

theorem drain_callback_stale_generation_refused {s : LoopState}
    {c : CallbackRecord} {rest : List CallbackRecord}
    (hhead : s.callbacks = c :: rest)
    (hstale : ∀ h ∈ s.handles, h.id = c.key.handleId →
      h.generation ≠ c.key.generation) :
    ∀ t, ¬ LoopStep .drainCallback s t := by
  intro t hstep
  cases hstep with
  | @drainCallback _ c' rest' phase lock head pending currentGeneration freshTerminal =>
      have hcons : c' :: rest' = c :: rest := by
        rw [← head, ← hhead]
      have hcc : c' = c := by
        have hheadEq := congrArg List.head? hcons
        simpa using hheadEq
      rw [hcc] at currentGeneration
      rcases currentGeneration with ⟨h, hm, hid, hgen, hphase⟩
      exact hstale h hm hid hgen

theorem drain_callback_duplicate_settlement_refused {s : LoopState}
    {c : CallbackRecord} {rest : List CallbackRecord}
    (hhead : s.callbacks = c :: rest)
    (hdup : c.key ∈ s.terminalEvents.map Prod.fst) :
    ∀ t, ¬ LoopStep .drainCallback s t := by
  intro t hstep
  cases hstep with
  | @drainCallback _ c' rest' phase lock head pending currentGeneration freshTerminal =>
      have hcons : c' :: rest' = c :: rest := by
        rw [← head, ← hhead]
      have hcc : c' = c := by
        have hheadEq := congrArg List.head? hcons
        simpa using hheadEq
      rw [← hcc] at hdup
      rcases List.mem_map.mp hdup with ⟨te, hte, hkey⟩
      exact freshTerminal te hte hkey

/-! ## Reachable positive witnesses -/

theorem readiness_observe_withdraw_reachable_witness :
    ∃ s : LoopState, LoopReachable s ∧
      s.readiness.length = 1 ∧ s.readinessObservations = 1 ∧
      (∀ r ∈ s.readiness, r.active = false) := by
  let s0 : LoopState := loopInitial
  let hEnt : LoopHandle :=
    { id := witnessHandleId, generation := witnessGeneration0, phase := .open }
  let s1 : LoopState := { s0 with handles := s0.handles ++ [hEnt] }
  let rEnt : ReadinessEntry :=
    { handleId := witnessHandleId, generation := witnessGeneration0,
      tokenId := witnessTokenId, active := true }
  let s2 : LoopState := { s1 with readiness := s1.readiness ++ [rEnt] }
  let s3 : LoopState := { s2 with readinessObservations := s2.readinessObservations + 1 }
  let s4 : LoopState :=
    { s3 with readiness := s3.readiness.map (cancelReadinessEntry witnessHandleId
      witnessGeneration0 witnessTokenId) }
  have h1 : LoopStep (.handleRegister witnessHandleId witnessGeneration0) s0 s1 := by
    apply LoopStep.handleRegister
    intro h hm
    simp [s0, loopInitial] at hm
  have h2 : LoopStep (.readinessRegister witnessHandleId witnessGeneration0
      witnessTokenId) s1 s2 := by
    apply LoopStep.readinessRegister
    · refine ⟨hEnt, ?_, rfl, rfl, rfl⟩
      simp [s1]
    · intro r hr
      simp [s1, s0, loopInitial] at hr
  have h3 : LoopStep (.readinessObserve witnessHandleId witnessGeneration0
      witnessTokenId) s2 s3 := by
    apply LoopStep.readinessObserve
    · refine ⟨rEnt, ?_, rfl, rfl, rfl, rfl⟩
      simp [s2]
    · refine ⟨hEnt, ?_, rfl, rfl, rfl⟩
      simp [s2, s1]
  have h4 : LoopStep (.readinessCancel witnessHandleId witnessGeneration0
      witnessTokenId) s3 s4 := by
    apply LoopStep.readinessCancel
    refine ⟨rEnt, ?_, rfl, rfl, rfl, rfl⟩
    simp [s3, s2]
  have r1 := LoopReachable.step LoopReachable.init h1
  have r2 := LoopReachable.step r1 h2
  have r3 := LoopReachable.step r2 h3
  have r4 := LoopReachable.step r3 h4
  refine ⟨s4, r4, ?_⟩
  simp [s4, s3, s2, s1, s0, loopInitial, rEnt, cancelReadinessEntry,
    witnessHandleId, witnessGeneration0, witnessTokenId]

theorem wake_coalesce_drain_reachable_witness :
    ∃ s : LoopState, LoopReachable s ∧
      s.wakePending = false ∧ s.wakeNotifications = 2 ∧
      s.wakeCoalesced = 1 ∧ s.wakeDrains = 1 ∧ s.phase = .applying := by
  let s0 : LoopState := loopInitial
  let s1 : LoopState :=
    { s0 with
      wakePending := true
      wakeNotifications := s0.wakeNotifications + 1
      wakeCoalesced := if s0.wakePending then s0.wakeCoalesced + 1 else s0.wakeCoalesced }
  let s2 : LoopState :=
    { s1 with
      wakePending := true
      wakeNotifications := s1.wakeNotifications + 1
      wakeCoalesced := if s1.wakePending then s1.wakeCoalesced + 1 else s1.wakeCoalesced }
  let s3 : LoopState :=
    { s2 with
      phase := .applying
      backendLockHeld := true
      iteration := s2.iteration + 1 }
  let s4 : LoopState :=
    { s3 with wakePending := false, wakeDrains := s3.wakeDrains + 1 }
  have h1 : LoopStep (.wakeCrossThread witnessTokenId) s0 s1 :=
    LoopStep.wakeCrossThread
  have h2 : LoopStep (.wakeCrossThread witnessTokenId) s1 s2 :=
    LoopStep.wakeCrossThread
  have h3 : LoopStep .beginIteration s2 s3 := by
    apply LoopStep.beginIteration
    · simp [s2, s1, s0, loopInitial]
    · simp [s2, s1, s0, loopInitial]
  have h4 : LoopStep .wakeDrain s3 s4 := by
    apply LoopStep.wakeDrain
    · simp [s3]
    · simp [s3, s2]
  have r1 := LoopReachable.step LoopReachable.init h1
  have r2 := LoopReachable.step r1 h2
  have r3 := LoopReachable.step r2 h3
  have r4 := LoopReachable.step r3 h4
  refine ⟨s4, r4, ?_⟩
  simp [s4, s3, s2, s1, s0, loopInitial]

theorem iteration_callback_reachable_witness :
    ∃ s : LoopState, LoopReachable s ∧
      s.phase = .polling ∧ s.backendLockHeld = true ∧
      s.callbackExecutionsInLock = 0 ∧
      s.requests.length = 1 ∧
      (∀ e ∈ s.requests, e.status.isPending = true) ∧
      s.callbacks.length = 1 ∧
      (∀ c ∈ s.callbacks, c.key = witnessRequestKey ∧
        c.kind = witnessTerminalKind ∧ c.iteration = s.iteration) := by
  let s0 : LoopState := loopInitial
  let hEnt : LoopHandle :=
    { id := witnessHandleId, generation := witnessGeneration0, phase := .open }
  let s1 : LoopState := { s0 with handles := s0.handles ++ [hEnt] }
  let req : RequestEntry :=
    { key := witnessRequestKey, kind := .streamRead, bound := 4, status := .pending }
  let s2 : LoopState := { s1 with requests := s1.requests ++ [req] }
  let s3 : LoopState :=
    { s2 with
      phase := .applying
      backendLockHeld := true
      iteration := s2.iteration + 1 }
  let s4 : LoopState := { s3 with phase := .polling }
  let cb : CallbackRecord :=
    { key := witnessRequestKey, kind := witnessTerminalKind, iteration := s4.iteration }
  let s5 : LoopState :=
    { s4 with callbacks := s4.callbacks ++ [cb], callbackExecutionsInLock := 0 }
  have h1 : LoopStep (.handleRegister witnessHandleId witnessGeneration0) s0 s1 := by
    apply LoopStep.handleRegister
    intro h hm
    simp [s0, loopInitial] at hm
  have h2 : LoopStep (.submitRequest witnessRequestKey .streamRead 4) s1 s2 := by
    apply LoopStep.submitRequest
    · refine ⟨hEnt, ?_, rfl, rfl, rfl⟩
      simp [s1]
    · intro e he
      simp [s1, s0, loopInitial] at he
    · decide
  have h3 : LoopStep .beginIteration s2 s3 := by
    apply LoopStep.beginIteration
    · simp [s2, s1, s0, loopInitial]
    · simp [s2, s1, s0, loopInitial]
  have h4 : LoopStep .beginPoll s3 s4 := by
    apply LoopStep.beginPoll
    · simp [s3]
    · simp [s3]
  have h5 : LoopStep (.recordCallback witnessRequestKey witnessTerminalKind) s4 s5 := by
    apply LoopStep.recordCallback
    · simp [s4]
    · simp [s4, s3]
    · refine ⟨hEnt, ?_, rfl, rfl, ?_⟩
      · simp [s4, s3, s2, s1]
      · decide
  have r1 := LoopReachable.step LoopReachable.init h1
  have r2 := LoopReachable.step r1 h2
  have r3 := LoopReachable.step r2 h3
  have r4 := LoopReachable.step r3 h4
  have r5 := LoopReachable.step r4 h5
  refine ⟨s5, r5, ?_⟩
  simp [s5, s4, s3, s2, s1, s0, loopInitial, cb, req,
    witnessRequestKey, witnessTerminalKind, witnessHandleId, witnessGeneration0,
    IoRequestStatus.isPending]


theorem callback_settlement_reachable_witness :
    ∃ s : LoopState, LoopReachable s ∧
      s.phase = .idle ∧ s.callbacks = [] ∧ s.settledCount = 1 ∧
      s.terminalEvents = [(witnessRequestKey, witnessTerminalKind)] ∧
      s.requests.length = 1 := by
  let s0 : LoopState := loopInitial
  let hEnt : LoopHandle :=
    { id := witnessHandleId, generation := witnessGeneration0, phase := .open }
  let s1 : LoopState := { s0 with handles := s0.handles ++ [hEnt] }
  let req : RequestEntry :=
    { key := witnessRequestKey, kind := .streamRead, bound := 4, status := .pending }
  let s2 : LoopState := { s1 with requests := s1.requests ++ [req] }
  let s3 : LoopState :=
    { s2 with
      phase := .applying
      backendLockHeld := true
      iteration := s2.iteration + 1 }
  let s4 : LoopState := { s3 with phase := .polling }
  let cb : CallbackRecord :=
    { key := witnessRequestKey, kind := witnessTerminalKind, iteration := s4.iteration }
  let s5 : LoopState :=
    { s4 with callbacks := s4.callbacks ++ [cb], callbackExecutionsInLock := 0 }
  let s6 : LoopState := { s5 with phase := .draining, backendLockHeld := false }
  let s7 : LoopState :=
    { s6 with
      callbacks := []
      requests := s6.requests.map (updateRequestTerminal cb.key cb.kind)
      terminalEvents := s6.terminalEvents ++ [(cb.key, cb.kind)]
      settledCount := s6.settledCount + 1 }
  let s8 : LoopState := { s7 with phase := .idle }
  have h1 : LoopStep (.handleRegister witnessHandleId witnessGeneration0) s0 s1 := by
    apply LoopStep.handleRegister
    intro h hm
    simp [s0, loopInitial] at hm
  have h2 : LoopStep (.submitRequest witnessRequestKey .streamRead 4) s1 s2 := by
    apply LoopStep.submitRequest
    · refine ⟨hEnt, ?_, rfl, rfl, rfl⟩
      simp [s1]
    · intro e he
      simp [s1, s0, loopInitial] at he
    · decide
  have h3 : LoopStep .beginIteration s2 s3 := by
    apply LoopStep.beginIteration
    · simp [s2, s1, s0, loopInitial]
    · simp [s2, s1, s0, loopInitial]
  have h4 : LoopStep .beginPoll s3 s4 := by
    apply LoopStep.beginPoll
    · simp [s3]
    · simp [s3]
  have h5 : LoopStep (.recordCallback witnessRequestKey witnessTerminalKind) s4 s5 := by
    apply LoopStep.recordCallback
    · simp [s4]
    · simp [s4, s3]
    · refine ⟨hEnt, ?_, rfl, rfl, ?_⟩
      · simp [s4, s3, s2, s1]
      · decide
  have h6 : LoopStep .releaseBackendLock s5 s6 := by
    apply LoopStep.releaseBackendLock
    · simp [s5, s4]
    · simp [s5, s4, s3]
  have h7 : LoopStep .drainCallback s6 s7 := by
    refine LoopStep.drainCallback cb [] ?_ ?_ ?_ ?_ ?_ ?_
    · simp [s6]
    · simp [s6]
    · simp [s6, s5, s4, s3, s2, s1, s0, loopInitial, cb]
    · refine ⟨req, ?_, rfl, rfl⟩
      simp [s6, s5, s4, s3, s2, s1, s0, loopInitial]
    · refine ⟨hEnt, ?_, rfl, rfl, Or.inl rfl⟩
      simp [s6, s5, s4, s3, s2, s1, s0, loopInitial]
    · intro te hte
      simp [s6, s5, s4, s3, s2, s1, s0, loopInitial] at hte
  have h8 : LoopStep .endIteration s7 s8 := by
    apply LoopStep.endIteration
    · simp [s7, s6]
    · simp [s7, s6]
    · rfl
  have r1 := LoopReachable.step LoopReachable.init h1
  have r2 := LoopReachable.step r1 h2
  have r3 := LoopReachable.step r2 h3
  have r4 := LoopReachable.step r3 h4
  have r5 := LoopReachable.step r4 h5
  have r6 := LoopReachable.step r5 h6
  have r7 := LoopReachable.step r6 h7
  have r8 := LoopReachable.step r7 h8
  refine ⟨s8, r8, ?_, ?_, ?_, ?_, ?_⟩
  · simp [s8]
  · simp [s8, s7]
  · simp [s8, s7, s6, s5, s4, s3, s2, s1, s0, loopInitial]
  · simp [s8, s7, s6, s5, s4, s3, s2, s1, s0, loopInitial, cb,
      witnessRequestKey, witnessTerminalKind, witnessHandleId, witnessGeneration0]
  · simp [s8, s7, s6, s5, s4, s3, s2, s1, s0, loopInitial]

theorem timer_arm_fire_cancel_rearm_reachable_witness :
    ∃ s : LoopState, LoopReachable s ∧ s.clock = 5 ∧
      ∃ e ∈ s.timers, e.id = witnessTimerId ∧
        e.generation = witnessGeneration2 ∧ e.status = .cancelled := by
  let s0 : LoopState := loopInitial
  let e1 : TimerEntry :=
    { id := witnessTimerId, generation := witnessGeneration1, tokenId := witnessTokenId,
      due := s0.clock + 5, armedAt := s0.clock, duration := 5, status := .armed }
  let s1 : LoopState :=
    { s0 with timers := s0.timers.filter (keepTimerExcept witnessTimerId) ++ [e1] }
  let s2 : LoopState := { s1 with clock := s1.clock + 5 }
  let s3 : LoopState :=
    { s2 with timers := s2.timers.map (timerFireEntry witnessTimerId witnessGeneration1) }
  let e2 : TimerEntry :=
    { id := witnessTimerId, generation := witnessGeneration2, tokenId := witnessTokenId,
      due := s3.clock + 3, armedAt := s3.clock, duration := 3, status := .armed }
  let s4 : LoopState :=
    { s3 with timers := s3.timers.filter (keepTimerExcept witnessTimerId) ++ [e2] }
  let s5 : LoopState :=
    { s4 with timers := s4.timers.map (timerCancelEntry witnessTimerId
        witnessGeneration2 witnessTokenId) }
  have h1 : LoopStep (.timerArm witnessTimerId witnessGeneration1 witnessTokenId 5) s0 s1 := by
    apply LoopStep.timerArm
    intro e he
    simp [s0, loopInitial] at he
  have h2 : LoopStep (.clockAdvance 5) s1 s2 :=
    LoopStep.clockAdvance 5
  have h3 : LoopStep (.timerFire witnessTimerId witnessGeneration1) s2 s3 := by
    apply LoopStep.timerFire
    refine ⟨e1, ?_, rfl, rfl, rfl, ?_⟩
    · simp [s2, s1, s0, loopInitial]
    · simp [e1, s2, s1, s0, loopInitial]
  have h4 : LoopStep (.timerArm witnessTimerId witnessGeneration2 witnessTokenId 3) s3 s4 := by
    apply LoopStep.timerArm
    intro e he hid
    have he' : e ∈ s1.timers.map (timerFireEntry witnessTimerId witnessGeneration1) := by
      simpa [s3, s2] using he
    rw [List.mem_map] at he'
    rcases he' with ⟨e0, he0, rfl⟩
    have he0eq : e0 = e1 := by
      have hmem : e0 ∈ ([e1] : List TimerEntry) := by
        simpa [s1, s0, loopInitial] using he0
      simpa using hmem
    subst he0eq
    rw [timerFireEntry_generation]
    simp [e1, witnessGeneration1, witnessGeneration2]
  have h5 : LoopStep (.timerCancel witnessTimerId witnessGeneration2 witnessTokenId) s4 s5 := by
    apply LoopStep.timerCancel
    refine ⟨e2, ?_, rfl, rfl, rfl, rfl⟩
    simp [s4]
  have r1 := LoopReachable.step LoopReachable.init h1
  have r2 := LoopReachable.step r1 h2
  have r3 := LoopReachable.step r2 h3
  have r4 := LoopReachable.step r3 h4
  have r5 := LoopReachable.step r4 h5
  refine ⟨s5, r5, ?_, ?_⟩
  · simp [s5, s4, s3, s2, s1, s0, loopInitial]
  · have hm : e2 ∈ s4.timers := by simp [s4]
    have hmap : timerCancelEntry witnessTimerId witnessGeneration2 witnessTokenId e2 =
        { e2 with status := .cancelled } :=
      timerCancelEntry_of_match ⟨rfl, rfl, rfl⟩
    refine ⟨{ e2 with status := .cancelled }, ?_, rfl, rfl, rfl⟩
    rw [show s5.timers = s4.timers.map
      (timerCancelEntry witnessTimerId witnessGeneration2 witnessTokenId) from rfl]
    rw [List.mem_map]
    exact ⟨e2, hm, hmap⟩

theorem close_settlement_reuse_reachable_witness :
    ∃ s : LoopState, LoopReachable s ∧ s.phase = .idle ∧
      (∃ r ∈ s.readiness, r.handleId = witnessHandleId ∧
        r.generation = witnessGeneration0 ∧ r.active = false) ∧
      (∃ h ∈ s.handles, h.id = witnessHandleId ∧
        h.generation = witnessGeneration1 ∧ h.phase = .open) := by
  let s0 : LoopState := loopInitial
  let hEnt : LoopHandle :=
    { id := witnessHandleId, generation := witnessGeneration0, phase := .open }
  let s1 : LoopState := { s0 with handles := s0.handles ++ [hEnt] }
  let rEnt : ReadinessEntry :=
    { handleId := witnessHandleId, generation := witnessGeneration0,
      tokenId := witnessTokenId, active := true }
  let s2 : LoopState := { s1 with readiness := s1.readiness ++ [rEnt] }
  let s3 : LoopState :=
    { s2 with readiness := s2.readiness.map (cancelReadinessEntry witnessHandleId
      witnessGeneration0 witnessTokenId) }
  let req : RequestEntry :=
    { key := witnessRequestKey, kind := .streamRead, bound := 4, status := .pending }
  let s4 : LoopState := { s3 with requests := s3.requests ++ [req] }
  let hClose : LoopHandle := closeHandlePhase witnessHandleId .closing hEnt
  let s5 : LoopState :=
    { s4 with handles := s4.handles.map (closeHandlePhase witnessHandleId .closing) }
  let s6 : LoopState :=
    { s5 with
      phase := .applying
      backendLockHeld := true
      iteration := s5.iteration + 1 }
  let s7 : LoopState := { s6 with phase := .polling }
  let cb : CallbackRecord :=
    { key := witnessRequestKey, kind := witnessTerminalKind, iteration := s7.iteration }
  let s8 : LoopState :=
    { s7 with callbacks := s7.callbacks ++ [cb], callbackExecutionsInLock := 0 }
  let s9 : LoopState := { s8 with phase := .draining, backendLockHeld := false }
  let s10 : LoopState :=
    { s9 with
      callbacks := []
      requests := s9.requests.map (updateRequestTerminal cb.key cb.kind)
      terminalEvents := s9.terminalEvents ++ [(cb.key, cb.kind)]
      settledCount := s9.settledCount + 1 }
  let s11 : LoopState := { s10 with phase := .idle }
  let s12 : LoopState :=
    { s11 with handles := s11.handles.map (closeHandlePhase witnessHandleId .closed) }
  let s13 : LoopState :=
    { s12 with
      handles := s12.handles.map (reuseHandleEntry witnessHandleId witnessGeneration1)
      readiness := s12.readiness.map (invalidateReadinessEntry witnessHandleId) }
  have h1 : LoopStep (.handleRegister witnessHandleId witnessGeneration0) s0 s1 := by
    apply LoopStep.handleRegister
    intro h hm
    simp [s0, loopInitial] at hm
  have h2 : LoopStep (.readinessRegister witnessHandleId witnessGeneration0
      witnessTokenId) s1 s2 := by
    apply LoopStep.readinessRegister
    · refine ⟨hEnt, ?_, rfl, rfl, rfl⟩
      simp [s1]
    · intro r hr
      simp [s1, s0, loopInitial] at hr
  have h3 : LoopStep (.readinessCancel witnessHandleId witnessGeneration0
      witnessTokenId) s2 s3 := by
    apply LoopStep.readinessCancel
    refine ⟨rEnt, ?_, rfl, rfl, rfl, rfl⟩
    simp [s2, s1]
  have h4 : LoopStep (.submitRequest witnessRequestKey .streamRead 4) s3 s4 := by
    apply LoopStep.submitRequest
    · refine ⟨hEnt, ?_, rfl, rfl, rfl⟩
      simp [s3, s2, s1]
    · intro e he
      simp [s3, s2, s1, s0, loopInitial] at he
    · decide
  have h5 : LoopStep (.closeHandle witnessHandleId witnessGeneration0) s4 s5 := by
    apply LoopStep.closeHandleToClosing
    · refine ⟨hEnt, ?_, rfl, rfl, rfl⟩
      simp [s4, s3, s2, s1]
    · intro r hr hhid
      have hr3 : r = cancelReadinessEntry witnessHandleId witnessGeneration0
          witnessTokenId rEnt := by
        have hmem : r ∈ [cancelReadinessEntry witnessHandleId witnessGeneration0
            witnessTokenId rEnt] := by
          simpa [s4, s3, s2, s1, s0, loopInitial] using hr
        simpa using hmem
      rw [hr3]
      simp [cancelReadinessEntry, rEnt, witnessHandleId, witnessGeneration0,
        witnessTokenId]
    · refine ⟨req, ?_, rfl, rfl⟩
      simp [s4, s3, s2, s1, s0, loopInitial]
  have h6 : LoopStep .beginIteration s5 s6 := by
    apply LoopStep.beginIteration
    · simp [s5, s4, s3, s2, s1, s0, loopInitial]
    · simp [s5, s4, s3, s2, s1, s0, loopInitial]
  have h7 : LoopStep .beginPoll s6 s7 := by
    apply LoopStep.beginPoll
    · simp [s6]
    · simp [s6]
  have h8 : LoopStep (.recordCallback witnessRequestKey witnessTerminalKind) s7 s8 := by
    apply LoopStep.recordCallback
    · simp [s7]
    · simp [s7, s6]
    · refine ⟨hClose, ?_, ?_, ?_, ?_⟩
      · simp [s7, s6, s5, s4, s3, s2, s1, hClose]
      · rw [closeHandlePhase_id]
        simp [hEnt, witnessRequestKey]
      · rw [closeHandlePhase_generation]
        simp [hEnt, witnessRequestKey]
      · intro hph
        have hph' : hClose.phase = .closing := by
          unfold hClose
          rw [closeHandlePhase_of_eq (rfl : hEnt.id = witnessHandleId)]
        rw [hph'] at hph
        cases hph
  have h9 : LoopStep .releaseBackendLock s8 s9 := by
    apply LoopStep.releaseBackendLock
    · simp [s8, s7]
    · simp [s8, s7, s6]
  have hCloseId : hClose.id = witnessHandleId := by
    unfold hClose
    rw [closeHandlePhase_id]
  have hCloseGen : hClose.generation = witnessGeneration0 := by
    unfold hClose
    rw [closeHandlePhase_generation]
  have hClosePhase : hClose.phase = .closing := by
    unfold hClose
    rw [closeHandlePhase_of_eq (rfl : hEnt.id = witnessHandleId)]
  have h10 : LoopStep .drainCallback s9 s10 := by
    refine LoopStep.drainCallback cb [] ?_ ?_ ?_ ?_ ?_ ?_
    · simp [s9]
    · simp [s9]
    · simp [s9, s8, s7, s6, s5, s4, s3, s2, s1, s0, loopInitial]
    · refine ⟨req, ?_, rfl, rfl⟩
      simp [s9, s8, s7, s6, s5, s4, s3, s2, s1, s0, loopInitial]
    · refine ⟨hClose, ?_, ?_, ?_, ?_⟩
      · simp [s9, s8, s7, s6, s5, s4, s3, s2, s1, s0, loopInitial, hClose]
      · rw [hCloseId]
        simp [cb, witnessRequestKey]
      · rw [hCloseGen]
        simp [cb, witnessRequestKey]
      · exact Or.inr hClosePhase
    · intro te hte
      simp [s9, s8, s7, s6, s5, s4, s3, s2, s1, s0, loopInitial] at hte
  have h11 : LoopStep .endIteration s10 s11 := by
    apply LoopStep.endIteration
    · simp [s10, s9]
    · simp [s10, s9]
    · rfl
  have h12 : LoopStep (.closeHandle witnessHandleId witnessGeneration0) s11 s12 := by
    apply LoopStep.closeHandleClosed
    · refine ⟨hClose, ?_, ?_, ?_, ?_⟩
      · simp [s11, s10, s9, s8, s7, s6, s5, s4, s3, s2, s1, hClose]
      · rw [hCloseId]
      · rw [hCloseGen]
      · exact Or.inr hClosePhase
    · intro r hr hhid
      have hr11 : r ∈ s11.readiness := by simpa [s12] using hr
      have hr3 : r = cancelReadinessEntry witnessHandleId witnessGeneration0
          witnessTokenId rEnt := by
        have hmem : r ∈ [cancelReadinessEntry witnessHandleId witnessGeneration0
            witnessTokenId rEnt] := by
          simpa [s11, s10, s9, s8, s7, s6, s5, s4, s3, s2, s1, s0,
            loopInitial] using hr11
        simpa using hmem
      rw [hr3]
      simp [cancelReadinessEntry, rEnt, witnessHandleId, witnessGeneration0,
        witnessTokenId]
    · intro e he hehid
      have he' : e ∈ s4.requests.map (updateRequestTerminal cb.key cb.kind) := by
        simpa [s11, s10, s9, s8, s7, s6, s5] using he
      rw [List.mem_map] at he'
      rcases he' with ⟨e0, he0, rfl⟩
      have heq : e0 = req := by
        simpa [s4, s3, s2, s1, s0, loopInitial] using he0
      subst heq
      rw [updateRequestTerminal_of_eq (rfl : req.key = cb.key)]
      rfl
    · intro c hc
      simp [s11, s10] at hc
  have h13 : LoopStep (.handleReuse witnessHandleId witnessGeneration1) s12 s13 := by
    apply LoopStep.handleReuse
    refine ⟨closeHandlePhase witnessHandleId .closed hClose, ?_, ?_, ?_, ?_⟩
    · simp [s12, s11, s10, s9, s8, s7, s6, s5, s4, s3, s2, s1, hClose]
    · rw [closeHandlePhase_id, hCloseId]
    · unfold closeHandlePhase
      rw [ite_eq_left (show hClose.id = witnessHandleId from hCloseId)]
    · rw [closeHandlePhase_generation, hCloseGen]
      simp [witnessGeneration0, witnessGeneration1]
  have r1 := LoopReachable.step LoopReachable.init h1
  have r2 := LoopReachable.step r1 h2
  have r3 := LoopReachable.step r2 h3
  have r4 := LoopReachable.step r3 h4
  have r5 := LoopReachable.step r4 h5
  have r6 := LoopReachable.step r5 h6
  have r7 := LoopReachable.step r6 h7
  have r8 := LoopReachable.step r7 h8
  have r9 := LoopReachable.step r8 h9
  have r10 := LoopReachable.step r9 h10
  have r11 := LoopReachable.step r10 h11
  have r12 := LoopReachable.step r11 h12
  have r13 := LoopReachable.step r12 h13
  refine ⟨s13, r13, ?_, ?_, ?_⟩
  · simp [s13, s12, s11]
  · let rFinal : ReadinessEntry :=
      invalidateReadinessEntry witnessHandleId
        (cancelReadinessEntry witnessHandleId witnessGeneration0 witnessTokenId rEnt)
    refine ⟨rFinal, ?_, ?_, ?_, ?_⟩
    · simp [s13, s12, s11, s10, s9, s8, s7, s6, s5, s4, s3, s2, s1, s0,
        loopInitial, rFinal, rEnt]
    · simp [rFinal, invalidateReadinessEntry, cancelReadinessEntry, rEnt,
        witnessHandleId, witnessGeneration0, witnessTokenId]
    · simp [rFinal, invalidateReadinessEntry, cancelReadinessEntry, rEnt,
        witnessHandleId, witnessGeneration0, witnessTokenId]
    · simp [rFinal, invalidateReadinessEntry, cancelReadinessEntry, rEnt,
        witnessHandleId, witnessGeneration0, witnessTokenId]
  · let hFinal : LoopHandle :=
      reuseHandleEntry witnessHandleId witnessGeneration1
        (closeHandlePhase witnessHandleId .closed hClose)
    have hFinalMem : hFinal ∈ s13.handles := by
      simp [s13, s12, s11, s10, s9, s8, s7, s6, s5, s4, s3, s2, s1, hFinal, hClose]
    have hClosedId : (closeHandlePhase witnessHandleId .closed hClose).id =
        witnessHandleId := by
      rw [closeHandlePhase_id, hCloseId]
    have hFinalId : hFinal.id = witnessHandleId := by
      unfold hFinal
      rw [reuseHandleEntry_id, hClosedId]
    have hFinalGen : hFinal.generation = witnessGeneration1 := by
      unfold hFinal
      rw [reuseHandleEntry_generation]
      rw [ite_eq_left hClosedId]
    have hFinalPhase : hFinal.phase = .open := by
      unfold hFinal
      rw [reuseHandleEntry_of_eq hClosedId]
    exact ⟨hFinal, hFinalMem, hFinalId, hFinalGen, hFinalPhase⟩

theorem projection_reachable_witness :
    ∃ s : LoopState, LoopReachable s ∧
      (projectLoopState s).clock = s.clock ∧
      (projectLoopState s).loopWakePending = s.wakePending ∧
      (projectLoopState s).loopWakeCoalesced = s.wakeCoalesced ∧
      (projectLoopState s).handles.map (fun h => (h.id, h.generation, h.phase)) =
        s.handles.map (fun h => (h.id, h.generation, h.phase)) ∧
      (projectLoopState s).requests.map (fun e => (e.key, e.kind, e.bound, e.status)) =
        s.requests.map (fun e => (e.key, e.kind, e.bound, e.status)) ∧
      (projectLoopState s).readiness.map
          (fun r => (r.handleId, r.generation, r.tokenId, r.active)) =
        s.readiness.map (fun r => (r.handleId, r.generation, r.tokenId, r.active)) := by
  rcases wake_coalesce_drain_reachable_witness with ⟨s, hr, _, _, _, _, _⟩
  exact ⟨s, hr, (projectLoopState_fields s).1, (projectLoopState_fields s).2.1,
    (projectLoopState_fields s).2.2, projectLoopState_handles_agree s,
    projectLoopState_requests_agree s, projectLoopState_readiness_agree s⟩


end LeanIn.Model.EventLoopSeam

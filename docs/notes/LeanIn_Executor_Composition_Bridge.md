# The executor–composition bridge: what P8 requires and what is missing

Subject: the refinement between `LeanIn.Sched.Executor` and `LeanIn.Model.Multi` at P carriers. Status:
open. This is an account of the semantic gap, not a theorem and not a proof sketch of one. It adds no Lean
declaration, changes no model statement, and introduces no axiom, `opaque` predicate or `sorry`.

## 1. The obligation

P8 is the refinement row of the property ladder: the running implementation is a refinement of the pure model
of P3–P5. At the composition the model is `Model.Multi`: P pools, P owner-only pinned lanes, one shared
inject, and one park flag per carrier. The implementation is `Sched.Executor`: P pool cells, P pinned-lane
cells, one shared inject cell, one condition variable, and the metering counters, which do not take part in the
protocol. The notation `Impl.op ⊑ Model.op` (`docs/interface.md` §6) is the per-operation form; the content
behind it is a statement about **behaviours**, not about a single state.

Fix a client program `C` — a finite program of submits, spawns, takes, ticks, parks, steals and a stop, with
its arguments. A *history* is a finite alternating sequence of logical states and critical-section
transactions:

```
π  =  σ₀ --τ₁→ σ₁ --τ₂→ … --τₙ→ σₙ
```

where `σ` is the content of every protected cell at a transaction boundary (each pool, each pinned lane, the
shared cell) together with the protocol state the cells carry, and `τ` is one lock-protected step — one
`atomically` block's guard and effect. A transaction is not an API call. `takeOrdinary` is several
transactions; `park` is two; `snapshot` is one per cell. Where a step's body takes a second lock inside the
first (pool or lane, then inject), as the overflow append and the take's flush do, the outer write and the
inner append are still two steps at different times and the interval between them is a state of its own;
§6.4 shows that the pointwise correspondence does not hold across it. Only the lock order is shared, not one
atomic transition.

The model side is the transition system already defined by `Multi.Reachable`
(`LeanIn/Model/Multi.lean:881-903`): `init`, `pushLocal`, `spawnLocal`, `flushLocal`, `pushShared`,
`pushPinned`, `takePinned`, `takeLocal`, `takeShared`, `stealInto`, `park`, `tick`, `stop`. A model history is
a path

```
μ  =  m₀ --u₁→ m₁ --u₂→ … --uₖ→ mₖ,      m₀ = Multi.initial α cap n,  0 < n,
```

with each `uᵢ` an instance of one of those constructors. The observations `obs` are the values a client sees
when an operation returns: the `Option α` returned by a take, the `Option α` returned by a steal, the `Bool`
returned by a park, and `stopping`. `observe` is not in `obs` as it stands: it returns `(s.held, s.parked)`
from one `Snapshot` (`Executor.lean:1037-1039`), and `snapshot` reads each pool and lane in its own section
and the inject in another (`:1019-1033`), so the pair need not describe any single instant. Including those
counts requires a one-section reading or a consistent-observation semantics; until then they are a
diagnostic, as §7 records. The executor's `parked` count also spans the driver, which the model's per-carrier
flags do not.

P8 at the composition is then the trace-inclusion statement

```
∀ π ∈ HistImpl(C),  ∃ μ ∈ HistModel(C),  obs(π) = obs(μ),
```

plus the state relation that makes the final model state `Reachable`. The second half is what makes P8 worth
proving: once `m.Reachable`, the three composition obligations apply to the image of the run —
`reachable_live` (`Multi.lean:1399`), `reachable_consistent` (`:1417`) and `reachable_bound` (`:1422`). None
of this is a progress claim. `Multi.Live` is a safety obligation ("held work implies an unparked carrier").
P2's liveness claim is conditional on fairness; `docs/primitive-theory.md` §4 also states the P9
impossibility result. Section 6 states that fairness and real-time are not claimed.

The service-level half of P8 — the six operations `accept`, `request`, `respond`, `deadline`, `complete`,
`close` refining `Model.Service` — is a further layer. It composes with the present bridge, but it does not
substitute for it, and nothing below is a statement about `Service`.

## 2. What is proved today, and what each theorem covers

The existing refinement-shaped results are all about a `Pool` or a `Scheduler`, never about an `Executor`.

| Declaration | Statement | What it does not cover |
|---|---|---|
| `Sched.Pool.toModel_toRing` (`LeanIn/Sched/Pool.lean:423`) | placement, projected and threaded through an explicit inject list, is the model's `toRing` | an executor cell, a lock, a trace; takes `inj` as a parameter and assumes `p.ring.WF`, `0 < cap` |
| `Sched.Pool.toModel_submit` (`:449`) | `Model.Pool.submit` is `toRing` plus the count | same |
| `Sched.Pool.toModel_spawn` (`:458`) | spawn's slot/ring behaviour, projected, is the model's | same |
| `Sched.Pool.toModel_inFlight` (`:240`), `toModel_tick` (`:246`) | the count and the allowance refresh commute with the projection | counts only, not contents |
| `takeFromRing_inFlight` (`:291`), `flushSlot_inFlight` (`:313`), `takeReport_inFlight` (`:325`), `takeReport_lifoPolls` (`:355`), `takeReport_flushes_when_spent` (`:369`), `takeReport_bounded` (`:378`) | how the take, the flush and the steal move counts and the allowance | no content projection for take, flush or steal: nothing says the *item served* or the *ring after the take* is the model's |
| `Sched.Scheduler.toModel_initial` … `toModel_stop` (`LeanIn/Sched/Scheduler.lean:90-105`), `toModel_WF`/`toModel_Live` (`:111-117`) | exact protocol projection for the `Scheduler` type | `Executor` never uses `Scheduler`; its `InjectState` is a separate structure with `pinnedReady`, `wakes` and `finished`, which `Scheduler` does not have |
| `Multi.pushLocal_spec`, `park_spec`, `stealInto_spec`, … (`LeanIn/Model/Multi.lean:633-771`) | each model transition's guard and successor, so a simulation has a model-side half | they say nothing about an implementation step |
| `Multi.reachable_live` / `_consistent` / `_bound` (`:1399`/`:1417`/`:1422`) | the composition's three obligations over `Reachable` | they need a proof that the executor's runs land in `Reachable`; that proof is the missing bridge |
| `Executor` (`LeanIn/Sched/Executor.lean`) | definitions and `IO`/`BaseIO` operations | the file declares **no theorem, lemma or example**; every claim about its behaviour is a comment |

The only map from an executor-side type to `Model.Multi` anywhere is `Snapshot.toModel`
(`LeanIn/Sched/Executor.lean:262`), and §4 shows why it is not the relation.

## 3. Why no closed Lean proposition exists from the current declarations

A Lean statement of P8 needs four things, and the repository has none of them: an implementation semantics, a
relation from implementation states to model states, an operation-to-transaction decomposition, and an
observation function at operation boundaries.

**(a) There is no implementation state or semantics.** `Executor`'s fields are private: arrays of
`Std.Mutex (Pool α cap)`, `Std.Mutex (PinnedLane α)`, one `Std.Mutex (InjectState α)`, a `Std.Condvar`, the
counters, the pool placeholder and the owner token (`Executor.lean:381-420`). The public surface is
`snapshot`, `observe`, `metrics` and the operations' `IO` results. `LeanIn/Theory/World.lean` models locks,
condition variables and the clock, and `LeanIn/Theory/Bridge.lean` relates the primitives to that model, but
neither models the engine state inside the locks. There is no `Executor.Reachable`, no `Executor.Trace`, no
`step : Executor → … → Prop`, and no operational semantics for `BaseIO`. Without a state type and a step
relation there is no domain for the statement.

**(b) There is no relation.** A refinement theorem needs `R : ExecState → Multi α cap → Prop` with an initial
clause and a step clause. The declarations define `Pool.toModel`, `Scheduler.toModel` and
`Snapshot.toModel`, but no relation between a run of the executor and a `Multi` state. `Pool.toModel` has the
wrong domain: it is one cell, not the composition. `Scheduler.toModel` is a different type. `Snapshot.toModel`
is a function from a non-atomic reading (§4).

**(c) The granularity does not match.** A model transition updates the whole composition at once. An executor
operation is a composite of critical sections whose linearization points are separate, and the intermediate
states are real:

- `Executor.takeOrdinaryReport` (`:722-733`) computes the pool's decision and writes `rep.pool` back, then,
  still inside the same pool section, calls `Executor.pushItems` (`:505-510`) for `rep.flushed`. `pushItems`
  takes the inject lock, so the composite is pool → inject, but the append's lock is acquired only *after*
  the pool write: the slot is already cleared while the shared cell still holds the pre-flush inject (which
  may be non-empty), and the flushed items live only in the local `TakeReport` (`Pool.lean:123-133`).
  `Multi.flushLocal` (`Multi.lean:453`) performs the clear and the append in one transition, so no `Multi`
  state has the pool cleared and the inject not yet appended. The model would need a pending-overflow field,
  or a proof that the interval is unobservable in the observations that matter.
- `Executor.takeOrdinary` (`:735-756`) follows the report with one `Executor.stealInto` (`:703`) and
  then `Executor.popInject` (`:516`). One API call can therefore be a sequence of model transitions —
  `flushLocal`, `takeLocal`, `tick`, `stealInto`, `takeShared` — chosen by which section served, each at its
  own linearization point and interleaved with other carriers' transactions.
- `Executor.takeFor` (`:758-784`) tries `attemptPinned`, then ordinary work, then pinned again. The
  model expresses those as separate transitions (`takePinned`, `takeLocal`, `stealInto`, `takeShared`,
  `takePinned`), so the API operation's result is a *combination* whose mapping depends on which section
  served.
- `Executor.park` (`:787-811`) reads its own pool under its own lock, then re-checks the shared list, the
  stopping flag and its own pinned readiness bit inside the inject section, records the wait and sleeps.
  `Multi.park` (`Multi.lean:528`) is one transition whose guard is all of that at once. The two-phase split
  needs a stability argument for the pool half — the slot is owner-only, and a thief's `takeFromRing` can
  only remove ring items, so an empty read cannot become non-empty except through the owner, while a
  non-empty read refuses the park — and a soundness argument for the readiness bit (below), neither of which
  is currently a theorem.
- `Executor.snapshot` (`:1019-1033`) reads every pool and lane under its own lock in a loop, then the inject
  under its own lock. The returned value is a sequence of instants, not a state at one instant.
- `Executor.stop` (`:656-661`) sets the flag and calls `notifyAll`. `Multi.stop` (`Multi.lean:544`) has no
  wake step; the woken carriers' subsequent behaviour is what the model expresses, so the wake must be a
  stutter or must be absorbed into the carriers' next transitions.

**(d) Some implementation state has no model field.** The model has a `parked : List Bool` per carrier. The
executor has a `parked : Nat` count shared by carriers and the calling-thread driver, plus per-waiter
`recorded` flags in the wait, `wakes` completion tokens, `finished`, and the `pinnedReady` list. It also has
the `PinnedLane`'s `front`/`back`/`prefer`/`bitSet`/`taken`. `Multi` has no field for any of these. A
relation must decide, for each, whether it is abstracted by a proved invariant or represented; "the count
happens to be enough" is not a definition.

**The model's wake transition set is also narrower than the implementation's.** In `Multi`, only
`pushShared` (`:466`) and `pushPinned` (`:472`) clear a park flag; `pushLocal` (`:429`), `flushLocal`
(`:453`) and `takeShared` (`:503`) do not. The executor's `pushItems` calls `notifyOne` whenever an append
sees `parked > 0` — a local submit's overflow and a take's flush included — but that is only a *possible*
carrier wake. The counter is decremented only when a wait predicate succeeds and the wait returns
(`Executor.park`; the driver's `Executor.waitForWork` records into the same field), so the count spans
carriers and the driver and `notifyOne` may wake either. A notified carrier can re-check, find the item
already taken by another consumer, and keep waiting with `parked` still counted; nothing in the append
identifies a carrier whose flag the model should clear. If the model is the side changed, its transition
would therefore have to correspond to a *successful, identity-specific* carrier wake — the notified
carrier's predicate succeeds and its wait returns — not to the append as such. Where such a wake occurs and
the model leaves that carrier's flag true, the next `pushLocal` or `park` for it is refused by the model's
`parkedAt i = false` premise (`Multi.lean:429`, `:528`) although the implementation proceeds. That is a
divergence in enabled transitions, not only in the observed count; §6.0 states the two candidate
reconciliations and selects neither.

**(e) The writable types are therefore open or vacuous.** One can write a type that quantifies over
`R : Executor α cap → Multi α cap → Prop`, but then the interesting clauses — initial correspondence, step
preservation, observation agreement — are hypotheses, and they *are* the bridge. §5 makes the vacuity
precise. This is why the absence is a missing vocabulary, not merely a missing proof: the statement cannot be
closed over the current declarations, and a closed-looking one would not mean P8.

## 4. Why `Snapshot.toModel` is not the relation

Its own docstring is explicit: the projection is "a diagnostic reading, not a claimed reachable state"
(`Executor.lean:255-260`). Four independent defects make it unusable as a refinement map.

1. **Parked identity is lost.** The model keeps one flag per carrier; the snapshot keeps a count, and
   `toModel` rebuilds the flags as the first `min s.parked s.total` carriers (`:262-272`). The count carries
   no identity, so the prefix assignment is a guess. Consider the `Snapshot` *value*
   `workers = [p, emptyPool]` with `p.inFlight > 0`, `parked = 1`, `total = 2`, `pinned = [[], []]`,
   `inject = []`. Then `toModel.parked = [true, false]`, so worker 0 is projected as parked while its pool
   holds work, and `Multi.ZeroParked` fails. `ZeroParked` is part of `Multi.Invariant`
   (`Multi.lean:964-985`), and `reachable_invariant` gives it for every reachable state, so this projected
   state is not `Reachable`. The tuple is a `Snapshot` value and is not claimed to have been observed from a
   live executor; that is enough to refute a *universal* reachability statement over the projection's
   domain. The identity loss is the same on a live read: if the parked worker is not the first one, the
   prefix names the wrong carrier.
2. **The reading is not atomic.** `snapshot` reads each pool, then each lane, then the inject under separate
   lock acquisitions. Two fields in one returned value can come from different times, so the value need not
   have been the composition's state at any instant. A relation built on it cannot be preserved by a step,
   because it does not denote a pre-state.
3. **The conservation law is tautological on it.** `toModel` defines
   `pushed := s.held + s.taken` (`:270`), and `Multi.Consistent` is `held + taken = pushed`
   (`Multi.lean:312`). Every snapshot therefore projects to a `Consistent` state by construction. A
   projection that defines one quantity from the two it should constrain cannot witness a conservation
   failure, which is precisely what the composition's second obligation is about.
4. **There is no commutation theorem.** Nothing says
   `(snapshot after op).toModel = Model.op (snapshot before).toModel`. The pool theorems
   (`toModel_submit` etc.) take the inject list explicitly and say nothing about the executor's cells, its
   locks or its parked state. `Snapshot` also drops `pinnedReady`, `wakes`, `finished`, the `PinnedLane`'s
   internal state and all lock/condvar state, so the wake protocol's obligations cannot even be stated over
   it.

A function with a lossy, non-atomic domain and a derived counter is a diagnostic. Using it as the refinement
relation would prove a statement about the projection and leave the executor unmentioned.

## 5. Why an assumption-conditioned theorem is not a substitute

The tempting shape is

```
variable (R : Executor α cap → Model.Multi α cap → Prop)
variable (hR : ∀ e, ∃ m, m.Reachable ∧ R e m)
-- … step preservation, observation agreement …
```

Defining `R` through `Snapshot.toModel` is not a fourth option (§4); apart from that projection, there are
only three ways to fill it, and none is P8.

- **`R` unconstrained.** With `R := fun _ _ => True`, `hR` is discharged by `Multi.initial` alone, and the
  conclusion says nothing about `e`. The theorem is true and vacuous. Any `R` weak enough to be assumed
  without proving the bridge is weak enough to admit behaviour the executor does not have.
- **`R` is the bridge.** If `R` records the pointwise correspondence of pools, lanes, inject, counts and
  parked identities, then `hR` is exactly the statement that every executor state has a reachable model
  image, and the step clause is exactly the per-transaction simulation. The theorem becomes a restatement of
  the missing proof with the proof assumed.
- **`R` is opaque.** A new `opaque` predicate is an assumption the kernel does not see: `#print axioms` does
  not name it, which `AGENTS.md` warns about at the axiom-audit paragraph. A new `axiom` is named but is
  still an unproved semantic claim, and it enlarges the trusted base beyond `propext`/`Quot.sound`. Neither
  is allowed, and neither makes the executor-related conclusion true: the hypothesis still has to be
  discharged for the actual executor.

Weakening the model is not an option either. `reachable_live`, `reachable_consistent` and `reachable_bound`
are the specification; dropping `Consistent`, replacing `Live` by a count inequality, or restricting the
quantification to snapshots would prove a different, weaker statement. The deficiency is the relation, not
the laws.

## 6. What would discharge it

The construction has seven parts. The first is a reconciliation of the wake discipline, which might land on
the model or on the executor and is selected nowhere here; the rest are new definitions and proofs over the
model once that choice is made. No existing law is weakened.

**0. The wake discrepancy, and two candidate reconciliations.** The model's flag-clearing transitions
(`pushShared`, `pushPinned`) do not cover the executor's notification path: `pushItems` notifies while
`parked > 0`, but a carrier's wait ends only if its own predicate succeeds after the notification, and the
count spans carriers and the driver. The model-side branch would add a transition whose occurrence
corresponds to a *successful, identity-specific* carrier wake — the notified carrier's predicate succeeds
and its wait returns — not an unpark on every local or flush append. Its technical scope is the wake
predicate and the identity of the returning carrier, neither of which the current flag-clearing steps record;
`reachable_live`, `reachable_consistent` and `reachable_bound` would then need re-proving over the extended
transition set. Clearing a flag only removes antecedents from `ZeroParked`/`PinnedZero` and only makes `Live`
and `InjectWatched` easier, while `Consistent` and `Bounded` are untouched, so that branch would be an
extension rather than a weakening. The executor-side branch would restrict `pushItems`' `notifyOne` to the
cross-carrier shared push (`pushInjectRaw`), leaving an owner's overflow or flush append unnotified, so no
wake is issued on an append whose model transition does not clear a flag; that is a code change, and its
technical scope includes a liveness argument for a carrier already parked when a suppressed notification is
skipped — either another modelled push wakes it, or its wait must be shown not to depend on that append.
Neither branch is selected here: the discrepancy establishes that the two sides differ, not that the model
must change.

**1. A logical executor state.** Define `ExecState` from the content of the protected cells: `workers :
List (Pool α cap)`, the pinned lane's content (`front`, `back`, `prefer`, `bitSet`, `taken`; the `PinnedLane`
structure is private, so the definition lives in the executor module or spells those fields), and `inject :
InjectState α`. This is not a new mutable structure: it is the pure content that the existing `atomically`
blocks read and write. It does not contain everything the relation needs: the local `TakeReport` of an
in-flight flush, per-carrier parked identity, and an independent cross-carrier push count live in a call's
local state or nowhere at all. Each is a ghost or instrumented field the construction must add by name, and
part 5 says which. `ExecState` is otherwise the cells' abstraction at transaction boundaries.

**2. A transaction transition system and its atomicity.** Define
`TxStep : ExecState → TxLabel → ExecState → Prop`, one constructor per critical section: `submitLocal`,
`spawnLocal`, `takePool` (the flush decision and the pool write), `pushItems` (the inject append and its
notification), `popInject`, `pushPinnedOwner`, `pushPinnedForeign`, `popPinned`, `stealFromRing`, `tick`,
`parkRecord`, `stop`. `takePool` and `pushItems` are separate constructors; nothing below may assume one
combined step over their boundary (§6.4). If the driver is a waiter in the relation, the inventory must also
carry `waitForWork` (the shared count and the `wakes` token), `noteFinished` (`finished` and `wakes`),
`clearFinished` (`finished`), and the read-only `waitFinished` poll. If the driver is excluded, each of those
must be proved a stutter — `waitForWork`'s count and token, `noteFinished`'s flag and token, `clearFinished`'s
flag — and the relation must not observe them. Prove each constructor is one atomic step under A1–A5, and
that the lock order is the composition's — pool or lane before inject, never the reverse. This is the
serializability lemma of `docs/primitive-theory.md` §4 instantiated at the executor, not the general lemma:
it is a per-transaction atomicity proof, and it is the first place the current development has no analogue.

**3. Content projection for take, flush and steal.** The existing pair theorems cover placement only. A
simulation needs the served *item* and the resulting *contents*:

- `takeReport`: the served item, the pool after the decision, and the flushed list, projected, are the
  model's slot/ring take and its slot clear, with the flushed list threaded into the inject exactly as
  `toModel_submit` threads the overflow.
- `flushSlot`: the cleared slot and the returned list project to the model's slot clear; the append is the
  model's `flushLocal`, and the allowance refresh that `takeReport` folds in is separate (part 4 below).
- `takeFromRing`: the ring's contents after the take are the model's ring after its ring take
  (`Model.Pool.takeFromRing`); the thief never reaches the slot on either side.

These are the pool-level lemmas that `takeReport_inFlight`, `flushSlot_inFlight` and
`takeFromRing_inFlight` do not give: those state counts, not contents. With them, each `takePool`/`steal`
transaction has a content-level model image.

**4. Absorb the composite gap.** The flush and the inject append are in one pool section but not under one
lock: `takeOrdinaryReport` (`:722-733`) writes `rep.pool` and then calls `pushItems` (`:505-510`), which
takes the inject lock, and the pool lock is released only after the append returns. The flushed list lives
only in the local `TakeReport` (`Pool.lean:123-133`) during the interval; it is in no cell, so the
`ExecState` of part 1 does not contain it. The owner's `submit` and `spawn` overflow take the same path
(`submitLocalRaw`, `spawnLocalRaw`), so the interval also arises against `Multi.pushLocal` and `spawnLocal`.

Two facts pin the interval down. This transaction does not touch the inject until the append, so at the
boundary the shared cell still holds the *pre-flush* inject, which may already be non-empty; other carriers'
appends are separate transactions with their own places in the history. And the pool content is already the
post-flush picture — the slot cleared, the ring take done — while the inject is the pre-flush picture.
`Multi.flushLocal` (`:453`) clears the slot and appends in one transition, so no `Multi` state has that pair
of values, and a pointwise relation between the cells and a `Multi` state cannot hold at the boundary
between the two steps.

The construction owes one of these, and must name which:

- **A pending-flush component.** Extend `ExecState` with the local report — the flushed list and the pool
  decision — as ghost or instrumented state, and give the relation a clause at the interval: the
  implementation's slot is empty, the model's slot holds the pending list, and the inject is the pre-flush
  inject on both sides. `pushItems` then clears the component as the model's append half.
- **An atomicity proof for the pair.** Prove the two steps may be treated as one linearized `flushLocal`:
  every transaction whose result could distinguish the intermediate state touches only the inject —
  `popInject`/`takeShared`, and another carrier's `pushItems` — and each has its model image at the
  pre-flush state. No other thread reads this pool's content, because the pool lock is held until the append
  returns; concurrent inject transactions are ordered against the append by the append's position in the
  shared list. That is a commutation proof under two locks, and it is not currently available.
- **A simulation at operation boundaries.** Define the relation where an operation returns, not at every
  transaction boundary, and bridge the intermediate boundaries by a backward or stuttering argument. Then
  the pair needs no model image, but the induction of part 5 changes shape and must be stated at that
  granularity.

The two cases below are the model-side bookkeeping once the boundary is handled; neither repairs it by
itself.

- If the pool transaction flushed and its ring take returned no item, the pair maps to the model's
  `flushLocal` followed by `tick i`. `Pool.takeReport` resets the allowance for a `.flushed` decision
  whether or not the ring take found an item, while `Multi.flushLocal` leaves the allowance spent and no
  successful `takeLocal` follows to make the refresh a model step. A bare `flushLocal` therefore does not
  agree with the implementation; the states agree only after the `tick i`.
- If the pool transaction also took from the ring, the model must perform `flushLocal` (the slot clear plus
  the append `pushItems` realises), `takeLocal` for the ring item, and `tick i` (the allowance refresh
  `takeReport` folds in), with the pair occupying one point in the model history; the inject holds the
  flushed item only once the append is ordered, and the allowance agrees after the take.

A concurrent transaction in the interval is transcribed at the pre-flush state, not in an empty-inject
state. `takeShared`/`popInject` takes the pre-flush front item when the pre-flush inject is non-empty,
exactly as the model's `takeShared` does there, and is ordered before the append and before any `takeLocal`;
it is a refusal only when the pre-flush inject is already empty. `park` on another carrier agrees with the
model's `park` at the pre-flush state only under the same guard: pre-flush inject empty, the parker's own
pool and pinned lane empty, not stopping, and its readiness bit clear. Otherwise the executor refuses the
park, as the model does, and the two must be related by that guard; `Executor.park` re-checks `st.items`,
`st.stopping` and `st.pinnedReady` (`:796`), and its pool read is only the first half.

Both cases rest on the slot being owner-only (only the owner calls `takeReport`, `submit`, `spawn` and
`tick`; `stealInto` uses `takeFromRing`, which cannot see the slot). If the commutation fails, the model
itself needs a pending-overflow field; the honest repair is an extension, not a weakened law.

For `park`, the read of the owner's pool is stable in the direction the argument needs. The slot is
owner-only and the caller is the owner, but the ring is not: `stealInto` (`:703-709`) removes the victim's
ring front under the victim's lock. That cannot make an empty read stale by becoming non-empty, because a
thief only removes; and a non-empty read refuses the park, so a thief's removal is harmless. The remaining
obligation is the readiness bit: at the park's linearization point,

```
lane i non-empty  ⇒  pinnedReady[i] = true
```

must hold. An owner-made push does not set the bit; it happens while the owner is running, and the carrier
loop calls `takeFor` before `park`, so the owner's own entries are consumed or visible. A foreign push sets
the bit under the inject lock and notifies under the same lock, so it either precedes the predicate (bit set)
or follows the recorded park (wake). That is the "no lost wakeup" argument in `Executor.park`'s comment;
turning it into the invariant above is a missing lemma, not a missing insight.

**5. The relation and the simulation.** Define `R : ExecState → Multi α cap → Prop` at the points the
simulation is checked. At an operation boundary the flush interval is internal to the step; at a transaction
boundary it needs part 4's pending-flush clause or its atomicity proof.

- `workers` maps pointwise through `Pool.toModel`; under part 4's pending-flush option the clause is
  replaced at the interval by the pending-flush one — the implementation's slot is empty and the model's
  holds the pending list;
- `pinned` maps pointwise to `Multi.pinned`;
- `inject.items` maps to `Multi.inject.items`;
- `taken` is `Σ pool.taken + Σ lane.taken + inject.served`;
- `pushed` must count new submissions at their origins, independently of `held` and `taken`, or
  `Multi.Consistent` becomes tautological. `Pool.pushed` already covers local submits and spawns, but
  `InjectState` has `served` and no `pushed` (`:183-219`), while `PinnedLane` has `taken` and no
  `pushed` (`:284-290`). A complete relation must account for shared/pinned submissions exactly once,
  without counting a task already included in `Pool.pushed`: local overflow into inject, a `TakeReport`
  flush/requeue, and other storage transfers are not new submissions and must not increment it.
  Therefore `pushItems` is not a valid counter hook; it serves those paths as well as new shared appends.
  No executor-to-model event-accounting relation exists today, so this consistency obligation remains
  undischarged.
- `parkedAt i` needs data the executor does not keep. `InjectState.parked` is a `Nat` shared by every
  waiter, carriers and the calling-thread driver alike (`:183-219`), `park`'s identity lives only in its
  local `recorded` ref (`:787-811`), and `waitForWork` records into the same count and consumes the `wakes`
  tokens (`:830-860`); no carrier identity is stored. The relation needs either per-carrier parked identity
  added to the state — a ghost field written by `parkRecord` and cleared by the returning wait — or a
  history-based flag built from the park and wake events;
- the driver's obligation is chosen with that. If the driver is worker 0, its `waitForWork` is carrier 0's
  park and its wait sets and clears carrier 0's flag; if it is excluded, `waitForWork`'s count and `wakes`
  mutations and `noteFinished`/`clearFinished` must be proved stutters, and `parked`, `wakes` and `finished`
  stay out of `obs`;
- `stopping` and the allowance fields agree;
- a carrier executing a transaction is not parked, which is what `pushLocal` and `flushLocal` require of the
  acting carrier; this is an invariant of the relation, not an extra hypothesis.

Prove: initial correspondence, step preservation (each `TxStep` either stutters or is an instance of a
`Multi` transition, with refusals as stutters, not transitions), and observation agreement (the operation's
returned `Option`/`Bool` and `stopping`; the `observe` counts only if §1's one-section reading exists).
Initial correspondence carries the effective carrier count: `Executor.new` clamps with `let n := max 1
workers` (`Executor.lean:442`), while `Multi.Reachable.init` demands `0 < n` (`Multi.lean:882`), so
`Executor.new 0` has one carrier and `Multi.initial α cap 0` is not reachable. The relation is stated for
`0 < n`, or with `n_eff := max 1 n` used on both sides — the executor built with `workers` and the model
built with `n_eff`. Induct over the history at the chosen granularity to transcribe `π` into `μ`; then the
final model state is `Reachable` and the three composition laws apply. This is the step that yields P8.

**6. The service layer, if it is included.** The six service operations need a second simulation from the
executor/connection record to `Model.Service`, or a composition with the connection↔task correspondence.
`Service.Reachable` and its invariants (`reachable_noDrop`, `reachable_bounded`, `reachable_requests`,
`reachable_pendingWithinLive`) are the target; the executor bridge alone does not reach them.

## 7. What the construction does not give

- **Progress.** No step in the construction proves that a pushed task is eventually taken. That is P2/P9,
  needs the A6 fairness hypothesis, and is not claimed.
- **A service-level theorem.** §6.6 is a separate simulation; the executor bridge is necessary but not
  sufficient.
- **A single-instant reading.** `observe` returns `(s.held, s.parked)` from one `Snapshot`, and that value is
  assembled from several lock sections, so it is not a state. `obs` is the operation returns — the returned
  `Option`/`Bool` and `stopping` — and the counts enter only if `observe` is given a one-section reading or a
  consistent-observation semantics; §1 states that exclusion and §6.5 repeats it.
- **A faithful `parked` count.** Under step 0's model-side branch the model's flags would track waiting
  carriers, but the executor's count also spans the driver's wait. If a client may read that count, the
  relation must prove it agrees; otherwise `parked` is diagnostic, like the rest of the projection, and the
  driver's inclusion is the separate obligation §6.5 names.
- **A stronger `Snapshot`.** The projection stays diagnostic even after the bridge. Nothing in the
  construction makes `Snapshot.toModel` reachable, because the count loses identity and the read is not
  atomic. A `Snapshot` can remain a useful client-facing reading without being a refinement witness.

## 8. Existing audit, and its coverage

The source's `#print axioms` blocks cover the declarations they list, not all support laws. At
`LeanIn/Model/Multi.lean:1815-1824` the block prints `reachable_live`, `reachable_consistent`,
`reachable_bound`, `reachable_toSched_live`, `tick_other_untouched`, `takeStep_returns_if_present`, and the
four illustrative negative laws (`pushSharedWithoutWaking_breaks_live`,
`parkHoldingOwnWork_breaks_ZeroParked`, `stealDropping_breaks_consistent`, `fourthPoll_breaks_bound`). At
`LeanIn/Sched/Pool.lean:479-483` it prints `takeReport_inFlight`, `tick_inFlight`, `takeReport_lifoPolls`,
`takeReport_flushes_when_spent` and `takeReport_bounded`. Neither block prints `Sched.Pool.toModel_submit` or
`Sched.Pool.toModel_spawn`, and `LeanIn/Sched/Scheduler.lean` has no `#print axioms` block, so
`toModel_enqueue` (`:93`) has no source audit. The axiom discipline `AGENTS.md` states — `propext`,
`Quot.sound` and, where a case split reaches it, `Classical.choice`; `#print axioms` for each new theorem —
applies to the declarations whose axioms are printed, and the compile-failing `LeanIn/Test/axiom-audit.sh`
enforces it only for `Cancel`, `Cell`, `OwnerLifetime` and `Ordering`; the `Multi`, `Pool` and `Scheduler`
laws have no enforced audit beyond the two print blocks.

Interactive `#print axioms` output for a declaration outside these blocks is evidence about that
declaration only: it is not part of the source audit and the build does not reproduce it. Direct queries
for `reachable_live`, `reachable_consistent`, `reachable_bound`, `toModel_submit`, `toModel_spawn`,
`toModel_enqueue`, and the listed take-report/allowance laws report only `propext` and `Quot.sound`;
`tick_inFlight` reports no axioms. This interactive evidence concerns those declarations only;
`AGENTS.md` states the permitted ceiling as `propext`, `Quot.sound`, and, where applicable,
`Classical.choice`. The queries cover laws as they stand; they do not cover a bridge, because no bridge
theorem exists to check. The kernel check is `nix develop -c lake build`, and the source audit points
remain the two blocks above.

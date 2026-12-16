# `leanin` — plan and roadmap

A concurrency library and scheduler for **Lean 4**, with the scheduling policy written in Lean, the algorithms taken from Tokio, and machine-checked proofs for the properties that matter.

| Document                                                | Contents                                                                                     |
| ------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| [`docs/decisions.md`](docs/decisions.md)                | **D0–D30 closed.** The 0.12 roadmap is [below](#012-roadmap). Read this first                |
| [`docs/primitive-theory.md`](docs/primitive-theory.md)  | What the externs guarantee: axioms, discharge, control tests                                 |
| [`docs/interface.md`](docs/interface.md)                | The fixed interface: one spec, two implementations                                           |
| [`docs/nats-transport-plan.md`](nats-transport-plan.md) | The NATS transport workplan: deliverables, start gates, and the order each unblocks the next |
| [`docs/lean-scheduler.md`](docs/lean-scheduler.md)      | What scheduler Lean actually uses today, from the C++ runtime                                |
| [`docs/tokio-map.md`](docs/tokio-map.md)                | What we take from Tokio, component by component                                              |
| [`docs/proof-strategy.md`](docs/proof-strategy.md)      | Property ladder, TCB, the hard parts                                                         |
| [`docs/reading-list.md`](docs/reading-list.md)          | Annotated primary sources with verification status                                           |
| [`docs/evidence.md`](evidence.md)                       | Every measured and read-first-hand fact, with anchors                                        |
| [`docs/introduction.md`](introduction.md)               | The first-principles introduction and design series, from mental model to using LeanIn       |

______________________________________________________________________

## 0. Status

**M0 is complete.** D0–D10 in [`docs/decisions.md`](docs/decisions.md) are all closed — including the `Task`-as-waker bridge, which was the last unverified assumption and is now spiked with a passing observation ([`evidence.md`](evidence.md) §5). The interface in [`docs/interface.md`](docs/interface.md) is freezable, and M1's Lean theory is `LeanIn/Theory/`.

**M2 is closed and M3 has started**, which is worth saying where this section used to say no library code existed. The pure model is implemented and machine-checked — `LeanIn/Model/{Pool,Scheduler}.lean` and `LeanIn/Theory/World.lean`, with `lake exe dynamics` probing each contract's hypotheses for vacuity — and `LeanIn/Data/Ring.lean` is M2b. `LeanIn/Theory/Bridge.lean` states the nine primitive contracts, each with a control; `tests/bridge-contract.sh` runs three native scenarios against them; and M3's spine is `LeanIn/Sched/Basic.lean`, whose first scenario `tests/executor-contract.sh SC1` passes against a contract written before the code it now checks.

M3's remaining work, and what a network service would need on top of it, are laid out in [`docs/tokio-workplan.md`](docs/tokio-workplan.md) — nine deliverables with the evidence each requires, ordered so each unblocks the next, extending this plan's M4 and M5 rather than replacing them. W6, the async mutex, semaphore and bounded channel (D14), is met there: SC13 is green and its rows are in `docs/PERFORMANCE.md`. W12, the task-local context and the `JoinSet`-shaped connection registry (D16), is met there too: SC15 is green — `nix develop -c bash tests/executor-contract.sh SC15` — and its rows are in `docs/PERFORMANCE.md` §3.2. W7, selection and racing (`select`/`join`, and the runtime's `race`) and a placement priority argument on `Runtime.Spawn.spawn` (D17), is met: SC16 is green — `nix develop -c bash tests/executor-contract.sh SC16` — and its rows are in `docs/PERFORMANCE.md` §3.3.

W13, the runtime handle, the counters and deterministic time (D18), is met too: SC17 is green — `nix develop -c bash tests/executor-contract.sh SC17` — and its rows are in `docs/PERFORMANCE.md` §3.4.

Two findings did the shaping, and both were surprises:

1. **The scheduler is a global singleton with no injection point.** `static task_manager * g_task_manager` (`object.cpp:1095`), constructed at startup, no handle, no second instance. So there is no runtime object to replace: a scheduler is a fork, a parallel runtime, or an `@[extern]`-and-own-library arrangement. We chose the third (D0).
1. **`Std.Async` is not a runtime.** It is `BaseIO (MaybeTask α)` and every operation delegates to `Task` (`Basic.lean:327,389,432,456,463,474`) — no queue, no waker, no poll. Driving it *is* using the stock pool. So the task layer is ours by elimination (D3), while the leaf layer (timers, sockets, `Std.Sync`) is reused.

______________________________________________________________________

## 0.12 Roadmap

0.12.0 prioritizes what dependent libraries need to ship a feature: carrier owner records behind a real atomic, the broader cross-carrier cancellation surface, the multi-carrier caller-owned serve, the service placement answer, and the contract and test gaps a pin depends on. Proof credibility (#114–#116) and Windows (#60) are deferred by design.

| Item   | Outcome                                                                                                                                                                                                                                                                 | Depends on |
| ------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------- |
| **O1** | Carrier owner records are published and read through a real atomic whose ordering is defined, so the owner check has a stated memory model rather than a tests-only assumption; the owner-only default is unchanged (C3, #103).                                         | —          |
| **O2** | Cross-executor and foreign `Pinned.cancel` are a defined surface with the wake, already-stopped, duplicate and exact-once outcomes asserted, or explicitly narrowed with a documented boundary; the 0.11.0 same-executor non-owner route is unchanged (#68, #88, #111). | —          |
| **O3** | With `lp` owned by the caller and carriers started at indices 1+, admitted bodies and their stored client-completion chain reach the caller's lane; the single-caller shape and the group routes are unchanged (#118).                                                  | O2         |
| **O4** | Accepted service requests either dispatch across carriers or the public docs state the best-effort placement explicitly; the blocking-handler serialization is documented or removed (#117).                                                                            | O3         |
| **O5** | The named stale or blocked checks either pass with corrected contracts or are recorded with precise, evidence-backed reasons, and no excluded check is counted as a pass (#91, #89, #92, #109, #110).                                                                   | —          |

O5 has no dependency edge, but it shares `LeanIn/Test/Control.lean` and `tests/` with O1–O4, so it follows any overlapping runtime work on those surfaces.

**Deferred by design.** #114–#116 (state-or-prove proof credibility) and #60 (Windows) cost dependent-unblocking capacity without shipping a dependent feature, so they wait. Downstream work in sc-http-lean and nats-lean — h2, websocket, JetStream and service policy — is owned there. #84 PA9-state is folded into O5 and closes without code if its reference is already gone. O5 also corrects two documentation claims found while O1 updated its documentation: the README's old "D0–D22, all closed" claim (the register now ends at D30) and the missing 0.12 roadmap in the README docs index and this page. The nats-lean P5-pinning (#91) and local-await (#94) questions are answered by O1/O2/O3's outcomes; no separate LeanIn item is opened until the downstream repins and reports a gap.

## 1. What we are building

Four things, and deliberately no more:

1. **A task layer** — our own `Task`/`Async`, continuation-based, because `Std.Async` cannot be reused and `Task` cannot be patched (D3).
1. **A scheduling policy** — a single-carrier executor first (D2), with the multi-carrier work-stealing scheduler as a *refinement* of it rather than a first build.
1. **A blocking pool** — forced early, because with one carrier a blocking task blocks everything.
1. **A theory of the primitives** — the axioms that make the rest provable ([`primitive-theory.md`](primitive-theory.md)).

If the project ever reads as "reimplement Tokio", scope has escaped. Lean's standard library already has the async surface, the sync primitives, libuv I/O and an HTTP server (`Std.Http.Server`); what LeanIn lacks is exactly the four items above.

______________________________________________________________________

## 2. What the current scheduler does, and why we are replacing the policy

Measured on this machine, 8 cores ([`evidence.md`](evidence.md)):

| Probe                         | Result           | Reading                                          |
| ----------------------------- | ---------------- | ------------------------------------------------ |
| 64 tasks @ default priority   | 7–8 threads      | pool capped at core count                        |
| 64 × `IO.sleep 100`           | **801 ms**       | `ceil(64/8)×100`: blocking occupies a worker     |
| 64 × `Async.sleep 100`        | **102 ms**       | libuv timers cost no worker                      |
| same, at `LEAN_NUM_THREADS=1` | 6406 ms / 102 ms | one blocked worker per task; reactor independent |

The policy we are replacing: nine shared FIFO deques behind **one** mutex, strict priority, no stealing, no fairness, and `IO.sleep` implemented through `lean_dbg_sleep` — a debug helper whose Lean definition ignores its argument ([`lean-scheduler.md`](lean-scheduler.md) §7).

______________________________________________________________________

## 3. Strategy

**Prove the parts. Test the seams. Fix the interface first.**

- **Model first for the core, running code for the surface.** The pure model is executable, so it is testable the day it compiles, and every property is stated against it.
- **The axioms enter the proof in one place** — a serializability lemma — so they do not thread through every argument ([`primitive-theory.md`](primitive-theory.md) §4).
- **Test where proof cannot yet reach, and say so.** Lean has no ThreadSanitizer and no deterministic scheduler hook, so until the single-carrier executor exists, concurrent code is validated by stress under varied `LEAN_NUM_THREADS` and priorities. After it exists, failures are replayable.
- **Invert Tokio where the substrate differs.** Batch-stealing amortises a CAS and never blocks the victim; under a lock it lengthens the critical section and blocks the victim. So we steal one element, and copy the rest of the shape unchanged.

______________________________________________________________________

## 4. Workspace and toolchain

- Toolchain named in two places that must agree: `lean-toolchain` (`leanprover/lean4:v4.35.0`, for elan) and `flake.nix` (the official `v4.35.0` binary release, for nix) — because `Std.WP` exists only in the 4.35 line. The nix path builds from source through nixpkgs rather than installing through elan, which resolves `lean-toolchain` over a network that offline runs cannot use.
- Build: `nix develop -c lake build`; harness: `nix develop -c lake exe controls` (the scheduler spike that produced `docs/evidence.md`'s baseline was retired once its numbers were recorded — see that file's header). The dev shell wraps `lake`/`lean` in `nice -n 19`; `LEANIN_LEAN_NICE=0` opts out.
- Reference trees, read-only and outside the build: `Vendor/tokio/` (algorithms) and `Vendor/lean4/` (the runtime, at the exact toolchain commit).
- No Lake dependencies yet — `Std` ships with the toolchain. `iris-lean`, if used, arrives as a pinned flake input materialised into an offline workspace, as `SpecAMQP` does for mathlib.

```
LeanIn/
  Model/      Queue.lean  Scheduler.lean     -- pure, executable, the spec
  Theory/     Machine.lean  Axioms.lean      -- M and ⟦·⟧, the primitive theory
  Sched/      Inject.lean  Worker.lean  Park.lean
  Runtime/    Executor.lean  Blocking.lean
  Task/       Task.lean  Async.lean          -- our task layer, MonadAsync/MonadAwait
  Test/       Control.lean                   -- one control per axiom
Vendor/{tokio,lean4}/
docs/
```

______________________________________________________________________

## 5. Roadmap

```mermaid
graph TD
  M0["M0 · decisions<br/>D0–D7 settled · O1–O3<br/>spike the Task-as-waker bridge"] --> M1
  M1["M1 · theory + interface in Lean<br/>machine M · axioms · ⟦·⟧<br/>control per axiom"] --> M2
  M2["M2 · pure model<br/>queue invariants 1–5<br/>no-lost-wakeup · no-lost-work"] --> M3
  M3["M3 · single-carrier executor<br/>concurrent impl refines M2<br/>deterministic replay"] --> M4
  M4["M4 · blocking pool<br/>fixes the 801 ms case<br/>forced by single carrier"] --> M5
  M5["M5 · multi-carrier + stealing<br/>P workers · refinement of M2/M3"]
  M5 --> L["later · atomics/lock-free<br/>only if measurement demands"]
```

Critical path to something usable: **M1 → M2 → M3**. M4 is forced by D2 and is small.

______________________________________________________________________

### M0 — Close the open questions

**Goal:** make the interface freezable.

**Build**

- ~~Copy Tokio~~ — **done**: `Vendor/tokio` at `3eb95a40…`, `master`, 2026-10-07.
- ~~Pin the runtime source~~ — **done**: `Vendor/lean4` at `v4.35.0-rc3`, commit `470d5ce…`, the exact toolchain commit.
- ~~Pin the environment~~ — **done**: `flake.nix` + `flake.lock`.
- **Spike O3**: attach a continuation to a `Task` that pushes into a `LeanIn` inject queue and notifies; show a task body never executes on the stock pool. This is the one unverified design assumption.

**Decide** — ~~O1~~ → **D8**, ~~O2~~ → **D9**, ~~O3~~ → **D10**, all closed in [`decisions.md`](decisions.md).

**Exit criteria — met**

- D8 and D9 recorded with their reasons; **D10 spiked with a passing observation** (three runs, all checks true; the spike harness was retired once recorded — its verbatim output is in [`evidence.md`](evidence.md)).
- The baseline in [`evidence.md`](evidence.md) is reproduced and recorded there (the spike harness has since been retired; the record stands as taken on that machine).

______________________________________________________________________

### M1 — The theory and the interface, in Lean

**Goal:** the axioms exist as Lean declarations, and the interface is frozen against them.

**Landed so far.** The machine, its theorems, and the bridge:

- `LeanIn/Theory/World.lean` — `World`, `Act`, `step`/`Step`, and proofs of mutual exclusion (`lock_has_one_owner`, `lock_gives_ownership`), A3's impossibility (`unlock_without_ownership_has_no_transition`), A5's loss of notification (`notifyOne_no_waiters`, with affirmative controls), A4's `spurious_wakeup_permitted`, and no fairness (`both_orders_permitted`, `reacquisition_while_others_wait`). Plus vacuity checks showing every hypothesis is inhabited and every predicate distinguishes. **No sorries.**
- `LeanIn/Theory/Bridge.lean` — the bridge axioms, one declaration per native operation, each with its citation, plus the `#print axioms` audit, whose output names Lean built-ins: `propext`, `Quot.sound`, and `Classical.choice` where a proof uses `by_cases`, `simp` or `split`; none is a bridge axiom.
- `LeanIn/Test/Control.lean` — the runtime controls, one per testable axiom (A1, A2, A4, A5, A7), with their observations in [`evidence.md`](docs/evidence.md) §6. A3 and A4 are documented as *not* testable rather than skipped quietly.

**Still to do** — the interface signatures, and the refinement obligation stated against them.

**Build** — `LeanIn/Theory/`, then `docs/interface.md` realised as Lean signatures

- the machine `M`: engine state, locks, condvar waiter sets, clock;
- `⟦·⟧` for the primitive fragment;
- A1–A7 as Lean axioms, each carrying its source citation in a doc-comment;
- one **control** per axiom in `LeanIn/Test/Control.lean` — a test that would fail if the axiom were false, because a marker that never fires passes forever;
- the interface signatures from [`interface.md`](interface.md), both pure and `IO`, with the refinement obligation stated (not yet discharged).

**Test** — the controls, run as an executable. Each is an affirmative control for the corresponding axiom, not a smoke test.

**Exit criteria** — the axiom set compiles, is the size of the list in D7 (no accidental extras), and every axiom has a control that has been observed to distinguish "holds" from "does not hold".

______________________________________________________________________

### M2 — The pure model

**Goal:** a scheduler as mathematics, with no concurrency at all, and executable.

**Build** — `LeanIn/Model/`

- `Queue α := List α` with `push`/`pop`/`steal` per [`interface.md`](interface.md) §2;
- the worker shape: bounded ring, one-slot LIFO, `lifoPolls` capped at 3, overflow to inject;
- `Scheduler`: workers, inject, idle set, `stopping`.

**Landed so far** — `LeanIn/Model/Pool.lean`, the worker shape:

- `Pool` with the ring, LIFO slot, per-tick allowance, inject queue, and the `pushed`/`taken` bookkeeping Tokio lacks. **No sorries.**
- **`Consistent`** — no lost work, as an equation: `inFlight + taken = pushed`. Preserved by `submit`, `take`, `steal` and `tick`; Tokio asserts this at runtime (`queue.rs:571`).
- **`take_returns_if_present`** — `take` never reports nothing while work is present. This is the theorem the LIFO *flush* exists for: without it the per-tick allowance could strand work while `Consistent` still held.
- **`submit_bounded`** — the ring stays within capacity through overflow.
- Vacuity checks for every predicate, including the control that work held *only* in the LIFO slot is genuinely not stealable while the owner can still reach it.
- **The audit**: `#print axioms` on four of these reports only `propext` and `Quot.sound` — none of the bridge axioms. The model is not circular; it does not assume the primitives it is about.

**Landed** — `LeanIn/Model/Scheduler.lean`, the wake protocol:

- `Sched` (work, parked, total, stopping) and `Sched.Live`: work implies a worker that is not parked. `Reachable` restricts the claim to states the protocol can produce, because a state with work and every worker parked *is* well-formed and *would* be a lost wakeup — so `Live` is genuinely stronger than `WF`, and the control shows it.
- **`reachable_live`** — no lost wakeup, from every reachable state.
- The unpark in `enqueue` is **load-bearing, not decorative**: `enqueueWithoutWaking_breaks_live` exhibits a well-formed, `Live` state that a plausible enqueue destroys. That is A5 in protocol form — the notification has no memory, so the unpark cannot be deferred to a separate step.
- `park` has no transition unless `work = 0`: the check is structural, not advisory, and the controls show both directions so the refusal is not vacuous.
- Audit: `reachable_live` depends on `propext`, `Classical.choice` and `Quot.sound` only. No bridge axiom; `Classical.choice` is from `by_cases`, a Lean built-in.

**Still to do** — invariants 2–4 over the pool as a whole: well-defined reads, uniqueness, existence.

**Prove**

- queue invariants 1–5 (no lost work, well-defined reads, uniqueness, existence, bounded capacity);
- **no lost wakeup**: if work exists and a worker is parked, one is woken;
- **no lost work at shutdown**: draining returns every queued element;
- **bounded work per tick**: the coop budget and the LIFO cap do what they claim.

**Test** — the model is executable, so: `#eval` on small schedules, enumerated interleavings, property tests over generated schedules. **A vacuity check on every predicate**: `parked`/`idle` must be inhabited by some reachable state and not by others, so the theorems are not vacuous.

**Exit criteria** — sorry-free; a corpus of generated schedules runs and the invariants hold; the `steal`-order property is demonstrated by a failing control on a deliberately mis-ordered variant.

______________________________________________________________________

### M2b — The ring buffer container (D12)

**Goal:** the container the spec describes, and the laws tying it to the spec.

`Pool.ring : List α` is the ghost view, not an implementation. The container is a fixed-size `Array` of slots plus the index of the oldest live element plus a live count -- `Array` and not `List`, because `Array.set` updates in place while `List.set` copies a prefix, and the ring exists to move no element.

**Build** — `LeanIn/Data/Ring.lean`

- `Ring` with `slots`, `head`, `size`;
- `Ring.toList` — the ghost view, oldest first, so every downstream proof is about a list;
- `Ring.WF` — the store's size is `cap`, the live count fits, **and the live range is dense** (no holes), so `toList` yields real elements rather than defaults;
- `push` / `pop`.

**Prove**

- `push_toList` and `pop_toList` — the laws that make `Ring` an implementation of the spec's queue;
- the one lemma where the arithmetic lives: distinct live indices occupy distinct slots. Everything modular is isolated there, and no proof downstream of the ghost view ever sees an index.

**Why before M3:** the concurrent queue is a `Ring` under a mutex. This is the implementation's core, and it is pure, so it is provable now rather than under a lock.

**Precedent:** `Std.DHashMap` — an Array implementation carrying a bundled well-formedness invariant, proved against a `List` model in `Std/Data/DHashMap/Lemmas.lean`. Array container, list ghost view, laws in their own file.

**Landed** — `LeanIn/Data/Ring.lean`. The container, with every law proved:

- `Ring` (fixed-size `Array` store, head index, live count), `Ring.toList` (the ghost view, the only place a `List` appears), `Ring.WF` (with the `join`-guarded density conjunct), `push`, `pop`;
- **`slot_ne`** — distinct live indices occupy distinct slots. Everything modular is here;
- **`push_toList`**, **`pop_toList`** — the laws tying the container to the spec;
- **`push_wf`**, **`pop_wf`** — the invariant is preserved, without which the laws would be one-shot;
- **`pop_isSome`** — density does work: a non-empty ring can always be popped.

Audit: all five depend only on `propext` and `Quot.sound`.

**How the arithmetic is done — the finding that mattered.** `omega` handles `%` only after it is *eliminated*, so `slot_ne` normalises with `Nat.mod_add_mod` and then splits on whether each argument is below or above `cap`. The step that took the longest to find: that split must carry its **side condition** out with it. `Nat` subtraction saturates, so a bare `m % cap = m - cap` is *satisfiable* at `m = cap = 0` and refutes nothing — the `cap ≤ m` that `key` now returns alongside it is what makes the equation contradicted. A second, quieter trap: `hw : r.WF` is opaque to `omega`, so `hw.2.1` has to be extracted into a local before any bound on `r.size` is visible.

**Vacuity checks are in — and they earned their keep.** Three checks: `emptyRing Nat 4` is well-formed; a ring whose live count exceeds its capacity is *not*, so `WF` distinguishes rather than holding of everything; and a push followed by a pop can always proceed.

The first one **found a real defect**. `emptyRing` was defined with `slots := []`, but `WF` requires `slots.size = cap` — so `emptyRing Nat 4` was never well-formed and every law instantiating it was about nothing. It is now `Array.replicate cap none`. A gap I nearly left as "outstanding" turned out to be hiding a bug in the very definition the checks existed to validate.

Getting the checks to typecheck also needed a technique worth recording: **use defeq coercion, not `simp`**. `(emptyRing Nat 4).size` reduces to `0` definitionally but is not a `simp` target, so `have : i < 0 := hi` works where `simp [emptyRing] at hi` leaves a goal behind.

**The store was a `List` at first, and that was the wrong container.** A ring exists to move no element, and `List.set` copies the prefix up to the index, so the cost is the distance from the front — average `cap / 2` — while `Array.set` updates in place when the array is uniquely referenced. Measured against the previous list-backed implementation, same loop and same workload, both producing checksum `19795624800` (`cap = 1024`, 200 000 push/pop pairs):

| store              | time    |
| ------------------ | ------- |
| `Array (Option α)` | 384 ms  |
| `List (Option α)`  | 2571 ms |

The store is now `Array (Option α)`, and `push`/`pop` write through `Array.setIfInBounds`, which stays total and independent of `WF` (`Array.set` demands a bound proof). The `List` survives only in `Ring.toList`, the ghost view, where its algebraic lemmas keep the proofs short — the same split Lean's own containers use, and the reason D12's `Array`-with-a-`List`-view shape is the house pattern rather than an invention. The migration was mechanical: the three update lemmas map one-to-one onto the ones already in use (`List.length_set` → `Array.size_setIfInBounds`, `List.getElem?_set_ne` → `Array.getElem?_setIfInBounds_ne`, `List.getElem?_set_self` → `Array.getElem?_setIfInBounds_self_of_lt`), so all five laws still prove with the same axiom audit.

**Exit criteria** — the laws hold, the checks distinguish, and the ghost view is the only representation any downstream proof mentions.

______________________________________________________________________

### M3 — The single-carrier executor

**Goal:** the first thing a user can run — and the deterministic runtime falls out of it.

**Build** — `LeanIn/Sched/`, `LeanIn/Runtime/`, `LeanIn/Task/`

- the worker loop over the model's structure, backed by `Mutex`/`Condvar`;
- the inject queue and the park protocol;
- our `Task`/`Async` with `MonadAsync`/`MonadAwait` instances;
- the bridge from `Task`-as-waker into `inject` (M0's spike, promoted);
- `blockOn`: drive the executor on the caller's thread.

**Prove** — refinement of M2 (`Impl.push ⊑ Model.push`, etc.), using the serializability lemma.

**Test**

- run real work; confirm the executor uses **one** thread and no pool workers;
- **deterministic replay**: same seed, same trace, byte-for-byte; a failure replays from its seed.
- the A5 control in situ: a park/wake protocol that survives a lost notification because state is checked under the lock.

**Exit criteria** — the executor runs; refinement obligations discharged for the operations in [`interface.md`](interface.md) §6; replay is deterministic; and Lean now has something it did not have before, which is a scheduler whose behaviour is *specified*.

______________________________________________________________________

### M4 — The blocking pool

**Goal:** stop blocking work from stopping everything — blocking **I/O and CPU**, not just `IO.sleep` (D11).

**Why here.** D2 forces it: with one carrier, `IO.sleep` on the executor blocks the executor. This is the 801 ms pathology from [`evidence.md`](evidence.md), and under a single carrier it is *worse* than under the stock pool, which at least has 8 workers. It is also the only place `leanin` gets I/O concurrency: polling stays single-threaded (D11), and for files a thread is the only option.

**Build** — `LeanIn/Runtime/Blocking.lean`: a bounded pool of carrier threads, off the executor's queue, with its own queue and its own shutdown. Threads come from `Task.Priority.dedicated`, so no new primitive; A6 (dedicated task ⇒ `pthread_create`) was written as v2-only when v1 created no thread, and v1 now *consumes* it through `Task` (D13).

**Test** — the two measured cases, as regression guards: `N` blocking jobs must not stall the executor, and the stock pool must be left untouched.

**Exit criteria** — the 801 ms case no longer applies to `leanin` work; blocking work is accounted for and cannot starve the executor.

______________________________________________________________________

### M5 — Multi-carrier and stealing

**Goal:** the Tokio-shaped scheduler, as a refinement of M3 rather than a new design.

**Build** — per-worker rings behind their own `Mutex`, the inject queue, the idle set, park/unpark across threads, the steal protocol with batch size **one** (D4).

**Prove**

- refinement of the M2 model, now with real interleaving;
- no lost wakeup across threads;
- **completion, conditional on a fairness hypothesis** — A1 gives no fairness and A6 gives no scheduling guarantee, so the hypothesis belongs in the statement (D-absences, [`primitive-theory.md`](primitive-theory.md) §3).

**Test** — the contention case; scale to ≥ 10⁵ tasks; a drain test with all workers parked.

**Exit criteria** — work stealing beats or matches the stock pool on the async benchmark while preserving every M2 invariant.

**Met (SC18), with one condition recorded.** The carriers, the batch-one steal and the cross-thread wake are green (`SC18`, with `SC1`–`SC6` and the rest of `SC1`–`SC17` unchanged through the model port), the M2 invariants are preserved through the unchanged `blockOn` path, and the scheduler's three obligations are re-discharged for P carriers in `LeanIn/Model/Multi.lean` (`docs/decisions.md` D19, `docs/proof-strategy.md` §3). The two measurement conditions are the rows of `docs/PERFORMANCE.md` §3.5: the batch-shape gap is a row swept over `p` with its endpoints asserted by reading the printed bands, and the chain-shape advantage **fails** against the base revision's own same-session ratio and is recorded as a regression with its decomposition rather than re-baselined — the item-level take path was repaired (the spent allowance now refreshes inside the take's own transaction, and the hot path is inlined) and the residual is the split's own per-operation overhead.

______________________________________________________________________

### Later, and only on evidence

- **Atomics / lock-free queues** — a new extern family plus weak-memory reasoning `iris-lean` cannot do. Only if M5's measurement demands it.
- **The randomized bound** (Blumofe–Leiserson) — needs balls-and-bins concentration that Mathlib lacks. Off the critical path and independently publishable.
- **Ergonomics** (`select!`-style macros, `JoinSet`) — policy, tested not proved.

______________________________________________________________________

## 6. Risk register

| Risk                                                     | Impact                                                   | Mitigation                                                                                      |
| -------------------------------------------------------- | -------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| O2 (`Send` replacement) stays open                       | the interface cannot freeze; a racing `spawn` is unsound | close it in M0; the leaning is a marker type now, a restricted-subset theorem later             |
| The `Task`-as-waker bridge (O3) does not work            | M3's external-event path needs redesign                  | **spiked in M0**, before anything depends on it                                                 |
| No semantics for `IO`/`Task` (the original Gap A)        | proofs are about a model, not the running Lean term      | that is what [`primitive-theory.md`](primitive-theory.md) is for; the TCB is stated, not hidden |
| The TCB grows silently as shortcuts are taken            | the claim weakens without anyone noticing                | D7's list is closed and checked against the externs the artifact actually reaches               |
| `iris-lean` is SC-only                                   | no weak-memory reasoning                                 | D4 (lock-per-queue) means we do not need any; D6 states it                                      |
| Even verified kernels assume scheduler fairness          | a fairness claim would be novel, not routine             | state fairness as a hypothesis; P9 off the critical path                                        |
| Single carrier does not fix blocking, and makes it worse | M4 is forced, not optional                               | M4 is small and scheduled immediately after M3                                                  |
| Scope creep into "reimplementing Tokio"                  | unbounded                                                | §1's four items; everything else named out of scope                                             |
| `iris-lean` does not build on 4.35.0-rc3                 | Rocq fallback needed for v2 proofs                       | verify in M1; the local Rocq 9 switch has `coq-iris 4.4.0` and `rocq-iris dev 2026-06-04`              |

______________________________________________________________________

## 7. Open decisions

None. All of D0–D30 are closed in [`docs/decisions.md`](decisions.md); the current 0.12 roadmap is [above](#012-roadmap).

**D9 is the one to revisit** — a marker type stands in for `Send`, which is sound only if users respect it. The better end state is a *proved* non-interference property for a restricted subset of the API, and that is worth reconsidering once the interface has seen real use.

**D19 is D9's successor** ([`docs/decisions.md`](docs/decisions.md)): the marker lands as `Task.Sendable`, checked at both ends of a carrier boundary, and what it enforces is stated against what remains a convention — a caller's captured environment is not reachable by any private constructor, so the interface's promise is narrowed to what is enforced rather than implied to close O2 fully. The restricted-subset theorem D9 wanted is kept as the target of that convention and is gated on the serializability lemma [`primitive-theory.md`](primitive-theory.md) §4 states as unproved.

## 8. What "done" looks like

- A single-carrier executor runs real Lean programs deterministically, and its correctness is a refinement of an executable model.
- The primitives it stands on are named in one file, each with a citation and a control.
- A work-stealing multi-carrier scheduler refines the same model, with completion stated against an explicit fairness hypothesis.
- Every failure is replayable from a seed.
- Nothing in the TCB is unstated, and nothing in the interface promises a guarantee the primitives do not give.

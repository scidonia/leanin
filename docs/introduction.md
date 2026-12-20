# Introduction

LeanIn is a concurrency runtime with a work-stealing scheduler for Lean 4 ([README:9](../README.md#L9)). Its premise is that concurrency can live in a proof assistant as Lean data rather than opaque closures ([README:11–12](../README.md#L11-L12)).

The purpose of this series is to give a reader who has never seen LeanIn a way in: the shared vocabulary, a mental model, and a reading order. It describes the tree in front of you; where a chapter records a limit, that limit is part of the description.

## Two doors

If you come from systems, you will recognize the shape: per-carrier loops, work stealing, and pinned lanes ([Io:28–32](../LeanIn/Runtime/Io.lean#L28-L32), [Executor:832–841](../LeanIn/Sched/Executor.lean#L832-L841), [Executor:625–659](../LeanIn/Sched/Executor.lean#L625-L659)).

If you come from Lean, you will recognize the material: LeanIn's `Task` and `Async` are data, and the laws they answer to are stated at the interface ([Task/Basic:982–1000](../LeanIn/Task/Basic.lean#L982-L1000), [1037–1042](../LeanIn/Task/Basic.lean#L1037-L1042), [interface:172–208](interface.md#L172-L208)).

## Two crosswalks

### From the systems side

The scheduler's closest comparison is Tokio's multi-thread flavour: a per-worker local queue and a shared inject ([tokio-map:21–27](tokio-map.md#L21-L27)).

### From the Lean side

`select` and `join` are ordinary combinators over handles, and `select` detects readiness without cancelling anything ([interface:270–280](interface.md#L270-L280)). `LeanIn/Theory/Bridge.lean` — the bridge — is the layer connecting the pure model's theorems to the native runtime operations, by axiomatizing their contracts rather than proving them from the native code ([09 — Proofs](design/09-proofs.md) covers it in full). `#print axioms` lists axiom dependencies only, while explicit hypotheses remain separate ([Bridge:19–23](../LeanIn/Theory/Bridge.lean#L19-L23), [465–467](../LeanIn/Theory/Bridge.lean#L465-L467)).

The one explicit hypothesis this section names is `Rep.NonAliasing`: the bridge's hypothesis that two *represented* mutexes a theorem relates map to two *distinct* model locks, `r.lockOf m₁ ≠ r.lockOf m₂` ([Bridge:142](../LeanIn/Theory/Bridge.lean#L142)). It is a hypothesis rather than a proved, globally-true law because the native representation can't give a global one: distinctness is only known for objects that are simultaneously live, and a freed mutex's address can be reused by a later allocation, so a theorem needs only that *the two mutexes it actually relates* are distinct — not that every mutex is distinct from every other mutex everywhere. Per-operation refinement is argued, gated on the missing serializability lemma ([interface:677–680](interface.md#L677-L680)).

## Reading path

This introduction opens a twenty-one-page series. The chapters build on each other, but each one explains the terms it introduces in its own prose — you do not need to have memorized the glossary first. Chapter 00 is a lookup table: skim it if you like, or skip it and come back when a chapter uses a name you want the exact declaration for.

1. [00 — Glossary](design/00-glossary.md): a lookup table, not required reading — come back to it when you want a term's exact declaration.
1. [01 — Mental model](design/01-mental-model.md): the executor and the task layer.
1. [02 — Sharing](design/02-sharing.md): the shared inject.
1. [03 — Synchronization](design/03-synchronization.md): mutexes, semaphores, wait groups, and channels — the one-owner-many-senders pattern, and building your own request/reply dispatch.
1. [04 — Pinning](design/04-pinning.md): owner-bound connections and `PinnedConn`.
1. [05 — Cancellation](design/05-cancellation.md): tokens and the read's stop and deadline.
1. [06 — I/O and timers](design/06-io-and-timers.md): the per-carrier loop and the timing wheel.
1. [07 — Compiled machines](design/07-compiled-machines.md): why a `do` body is compiled to a state machine, and how you write one with `async def`.
1. [08 — Service](design/08-service.md): accept, handler, publish and drain.
1. [09 — Proofs](design/09-proofs.md): the model, the bridge and the current proof status.
1. [10 — Using](design/10-using.md): the caller-owned serving entry point.
1. [11 — Signals](design/11-signals.md): the re-armable per-delivery signal watcher family and the bounded-channel wrapper — carrier-local placement, the two documented lies, stop-path retirement and signal dispositions.
1. [12 — The machine spec](design/12-machine-spec.md): the emission contract for `async def`, machine-to-machine composition, context-independent await, and the migration from the reference CPS form.
1. [13 — The lower-layer runtime contract](design/13-runtime-contract.md): the backend-neutral seam contract for object ownership and marking, publication and slot reuse, waiters and wake, bounded primitives, close/drain/refusal vocabulary, no-allocation fast paths, the abstract event-loop/I/O capability seam, and the trusted-base/refinement-obligation register.

1. [14 — Direct-machine fast path](design/14-direct-machine-fast-path.md): the synchronous spawn/select/channel/timer lowering design, M227 measurement and limits.
1. [15 — Native verification spike](design/15-native-verification-spike.md): the Sealean C-source proof-route evaluation, observed gaps and bounded no-go.
1. [16 — Machine-entry spike](design/16-machine-entry-spike.md): the machine-entry/native-driver feasibility report, cost and boundary analysis and bounded no-go.
1. [17 — Lane-handoff SPSC concrete refinement](design/17-spsc-refinement.md): the concrete sequential model of the lane-handoff SPSC arm/doorbell ring, its kernel-checked obligations, reachable witnesses and mutation controls, and the bounded empirical C trace conformance harness with explicit single-thread and ordered-atomic assumptions and non-proof limits.
1. [18 — Pinned-cell concrete refinement](design/18-pinned-cell-refinement.md): the concrete sequential model of the owner, foreign inbound and owner-only backlog queues, its kernel-checked refinement, ownership and mutation controls, and the bounded empirical C trace conformance harness with explicit assumptions and non-proof limits.
1. [19 — The Lean runtime ABI boundary](design/19-runtime-boundary.md): the bounded concrete/contract model for borrowed/owned reference handoff, reference counting, mark-MT before publication, external-class registration, `foreach` child-root reporting, destroy/finalizer quiescence and GC-root discipline, with its named assumption and limit registers and stated non-proof limits.
1. [20 — Event-loop capability seam](design/20-event-loop-seam.md): the concrete Lean loop model, twelve-entry event-loop assumption register, focused conformance fixture and bounded retain-libuv decision note, with explicit no-libuv/OS-proof limits.

## Where the detail lives

This introduction links rather than restates. The current reference pages are [`README.md`](../README.md), [`docs/interface.md`](interface.md), [`docs/async-guide.md`](async-guide.md), [`docs/async-vm.md`](async-vm.md), [`docs/pinned-conn.md`](pinned-conn.md), [`docs/transport.md`](transport.md), [`docs/design/13-runtime-contract.md`](design/13-runtime-contract.md), [`docs/proof-strategy.md`](proof-strategy.md), [`docs/tokio-map.md`](tokio-map.md), [`docs/decisions.md`](decisions.md), [`docs/reading-list.md`](reading-list.md), and [`docs/PLAN.md`](PLAN.md).

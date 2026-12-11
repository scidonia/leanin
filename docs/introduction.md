# Introduction

LeanIn is a concurrency runtime with a work-stealing scheduler for Lean 4
([README:9](../README.md#L9)).
Its premise is that concurrency can live in a proof assistant as Lean data rather than opaque closures
([README:11–12](../README.md#L11-L12)).

The purpose of this series is to give a reader who has never seen LeanIn a way in: the shared vocabulary, a
mental model, and a reading order. It describes the tree in front of you; where a chapter records a limit,
that limit is part of the description.

## Two doors

If you come from systems, you will recognize the shape: per-carrier loops, work stealing, and pinned lanes
([Io:28–32](../LeanIn/Runtime/Io.lean#L28-L32),
[Executor:731–740](../LeanIn/Sched/Executor.lean#L731-L740),
[Executor:524–558](../LeanIn/Sched/Executor.lean#L524-L558)).

If you come from Lean, you will recognize the material: LeanIn's `Task` and `Async` are data, and the laws they
answer to are stated at the interface
([Task/Basic:982–1000](../LeanIn/Task/Basic.lean#L982-L1000),
[1037–1042](../LeanIn/Task/Basic.lean#L1037-L1042),
[interface:172–206](interface.md#L172-L206)).

## Two crosswalks

### From the systems side

The scheduler's closest comparison is Tokio's multi-thread flavour: a per-worker local queue and a shared
inject
([tokio-map:21–27](tokio-map.md#L21-L27)).

### From the Lean side

`select` and `join` are ordinary combinators over handles, and `select` detects readiness without cancelling
anything
([interface:268–278](interface.md#L268-L278)).
Chapter 07 carries the proof caveat: `#print axioms` lists axiom dependencies only, while explicit hypotheses
such as `Rep.NonAliasing` remain separate
([Bridge:19–23](../LeanIn/Theory/Bridge.lean#L19-L23),
[465–467](../LeanIn/Theory/Bridge.lean#L465-L467)); per-operation refinement is argued, gated on the
missing serializability lemma
([interface:675–678](interface.md#L675-L678)).

## Reading path

This introduction opens a planned ten-page series. Read it with the nine chapters in this order; the links name
the planned files, and each chapter assumes the vocabulary of the ones before it.

1. [00 — Glossary](design/00-glossary.md): the vocabulary used by the series.
2. [01 — Mental model](design/01-mental-model.md): the executor and the task layer.
3. [02 — Pinning](design/02-pinning.md): owner-bound connections and `PinnedConn`.
4. [03 — Sharing](design/03-sharing.md): the shared inject and channels.
5. [04 — Cancellation](design/04-cancellation.md): tokens and the read's stop and deadline.
6. [05 — I/O and timers](design/05-io-and-timers.md): the per-carrier loop and the timing wheel.
7. [06 — Service](design/06-service.md): accept, handler, publish and drain.
8. [07 — Proofs](design/07-proofs.md): the model, the bridge and the current proof status.
9. [08 — Using](design/08-using.md): the caller-owned serving route.

## Where the detail lives

This introduction links rather than restates. The current reference pages are
[`README.md`](../README.md), [`docs/interface.md`](interface.md), [`docs/async-guide.md`](async-guide.md),
[`docs/async-vm.md`](async-vm.md), [`docs/pinned-conn.md`](pinned-conn.md), [`docs/transport.md`](transport.md),
[`docs/proof-strategy.md`](proof-strategy.md), [`docs/tokio-map.md`](tokio-map.md),
[`docs/decisions.md`](decisions.md), [`docs/reading-list.md`](reading-list.md), and
[`docs/PLAN.md`](PLAN.md).

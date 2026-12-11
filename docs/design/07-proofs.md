# 07 - Proofs

A theorem in `LeanIn.Model` is a theorem about the pure model. It is not by itself a theorem about the runtime.
The ledger below keeps the statuses apart: proved in the model, still conditional, argued/open on the runtime side,
assumed by the bridge, audited, and tested.

| Status | What is established | Where |
|---|---|---|
| Proved, pure model | P1/steal safety, P6/no lost wakeup, and accounting and allowance safety in `Model.Multi` | [proof-strategy:211-218](../proof-strategy.md#L211-L218) |
| Not discharged | P2 eventual completion/progress and P9 fairness are not discharged: their progress requires a fairness hypothesis, because A6 gives no scheduling guarantee | [proof-strategy:219-221](../proof-strategy.md#L219-L221), [primitive-theory:107-110](../primitive-theory.md#L107-L110), [136-140](../primitive-theory.md#L136-L140) |
| Argued/open | P8 per-operation refinement of the #114 composition remains argued, not proved; its bridge is gated on the unproved serializability lemma | [proof-strategy:223-227](../proof-strategy.md#L223-L227), [primitive-theory:118-130](../primitive-theory.md#L118-L130) |
| Assumed | Nine bridge operation contracts are axioms; `Rep.NonAliasing` is a separate explicit hypothesis | [Bridge:16-23](../../LeanIn/Theory/Bridge.lean#L16-L23) |
| Audited | #113 checks transitive axiom dependencies for `Cancel`/`Cell`/`OwnerLifetime`/`Ordering` against `{propext, Classical.choice, Quot.sound}`; explicit, not part of the default build | [AxiomAudit:8-28](../../LeanIn/Test/AxiomAudit.lean#L8-L28) |
| Tested | #116 issues writes in order; this is operational evidence only | [Control:1947-1963](../../LeanIn/Test/Control.lean#L1947-L1963) |

The proved rows are over the pure `Model.Multi`, not over the running program; the runtime-side claim remains the
argued P8 row. The ledger does not establish eventual completion, a full runtime refinement, or refinement by test.
## Axioms and hypotheses
`#print axioms` reports a theorem's dependencies, not its hypotheses: an axiom-free line means no axiom was assumed,
not that nothing was assumed ([Bridge:465-468](../../LeanIn/Theory/Bridge.lean#L465-L468),
[AGENTS:162-168](../../AGENTS.md#L162-L168)).
The separate `Rep.NonAliasing` hypothesis is not one of the nine bridge axioms; the audit's allowed set does not
make it an axiom.
The #113 audit is deliberately narrow: it covers the four model modules listed above, runs explicitly, and is not
part of the default `lake build`; the 0.11 release records it ([release:39](../releases/0.11.0.md#L39)).
## One-shot in the task layer
`Task.Join` is structurally one-shot: `resolve` rejects a second writer, `resolveFirst?` lets the first writer win
and ignores a later one, and `settleCompleted` gates a task completion on the token's settlement and pending cleanup
before writing the cell ([Task:929-956](../../LeanIn/Task/Basic.lean#L929-L956),
[1072-1083](../../LeanIn/Task/Basic.lean#L1072-L1083)).
The #116 exercise issues its writes in order, so its evidence is operational; it is not a proof about a concurrent
race.
### From the systems side
Keep four kinds of claim apart: a pure-model theorem, a bridge assumption, an argued runtime refinement, and an
operational test. A green test is not a refinement proof.
### From the Lean side
Read `Model.Multi` as the pure Lean target and the runtime refinement as a separate open obligation; a model theorem
does not typecheck the implementation.
## References
The status ladder is in [`docs/proof-strategy.md`](../proof-strategy.md), the interface and refinement table in
[`docs/interface.md`](../interface.md), the primitive theory in [`docs/primitive-theory.md`](../primitive-theory.md),
and the release record in [`docs/releases/0.11.0.md`](../releases/0.11.0.md).

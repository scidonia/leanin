# Roadmap: the 0.13 quality-work cycle - first-principles docs and the proof-side statements

**Status: closed without a version.** This cycle changed no runtime or API behavior, so it
landed on `main` as a docs merge; no `0.13.0` tag or release is cut, and downstreams do not
bump pins.

0.13 is quality work, not dependent-unblocking: every dependent is unblocked on 0.12.0.
The line delivers the first-principles introduction series (#120), the honest proof-side
documents for #114 (the composition named as an assumption) and #116 (the FIFO non-promise
and the one-shot's structural status), and the housekeeping that closes or records the
remaining 0.12-era items, plus a timeboxed attempt at the #114 composition proof. Proofs beyond the docs statements (#114's actual composition
proof) and Windows (#60) stay deferred.

```json
{
  "version": 2,
  "collector": "dag/leanin-0.13",
  "base": "db79d5b3d9401683cdb972e3ded2539c550648d3",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "items": [
    {
      "id": "D1",
      "title": "First-principles introduction series (#120)",
      "outcome": "A reader from either the Lean side or the systems side can state what a carrier, a pinned lane, a shared inject, the wheel, and the service are after a narrative series under docs/, with the two-door intro, the cross-language glossary, the eight design chapters, and the two sidebars.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/introduction.md",
        "docs/design/",
        "README.md",
        "docs/reading-list.md",
        "docs/PLAN.md"
      ],
      "overlap": "independent",
      "overlapNote": "New pages only; links into the existing reference pages, never rewrites them.",
      "order": 10,
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/d1-intro-docs",
      "evidence": [
        "the eight chapters and glossary exist and read linearly",
        "every code anchor resolves in the current tree",
        "the proofs chapter's ledger matches docs/proof-strategy.md and the axiom audit",
        "the worked example matches the shipped serve+pool+cancellation shape"
      ],
      "commit": "docs: add the first-principles introduction series"
    },
    {
      "id": "D2",
      "title": "The proof-side statements (#114 assumption, #116 FIFO/one-shot)",
      "outcome": "#114 is recorded as an explicit named assumption (the pool->executor composition, its status, and a tracked follow-up); #116 states the FIFO non-promise and the one-shot's structural resolve-once (with the tests cited as operational evidence, never as proof). No LeanIn guarantee is stated over the composition.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/decisions.md",
        "docs/interface.md",
        "docs/channels.md",
        "docs/proof-strategy.md",
        "docs/primitive-theory.md"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares docs/decisions.md and docs/interface.md with D3's doc claims; D2 lands first.",
      "order": 20,
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/d2-proof-docs",
      "evidence": [
        "#114: the assumption record names the bridge, its status, and the follow-up",
        "#116: the FIFO non-promise and the one-shot structural statement, with anchors and the test coverage",
        "no 'proved' claim beyond the recorded status"
      ],
      "commit": "docs: record the composition assumption and the mailbox settlement status"
    },
    {
      "id": "D3",
      "title": "Housekeeping - verify/close or record the 0.12-era items",
      "outcome": "Each remaining 0.12-era open item is verified against the released tree and either closed with the evidence or recorded with its exact residual and boundary: #103 (O1 verified), #111 (PCX1 covers the PA10 outcomes), #84/#89/#91/#92/#109/#110 (stale repairs or the exact blocked reason), #68/#88/#118 (the honest boundaries).",
      "dependsOn": ["D2"],
      "ownedPaths": [
        "tests/",
        "docs/decisions.md",
        "docs/interface.md",
        "docs/proof-strategy.md"
      ],
      "overlap": "serialize",
      "overlapNote": "Serialized after D2 on the shared docs; the issue closings are out-of-tree actions.",
      "order": 30,
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/d3-housekeeping",
      "evidence": [
        "each item's disposition cites the check or the exact residual",
        "no behavior change unless a check fails",
        "the docs claims match the dispositions"
      ],
      "commit": "chore: close or record the 0.12-era residuals"
    },
    {
      "id": "D4",
      "title": "Attempt the model-to-implementation composition proof (#114)",
      "outcome": "The pool->executor composition (Impl.op ⊑ Model.op over the Multi/Pool/Scheduler laws) is either proved and exported with axioms checked, or a precise blocked report names the exact step that resists and the timebox expires. A proved result supersedes D2's assumption wording; a blocked result keeps D2's assumption record and opens the residual.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/Multi.lean",
        "LeanIn/Model/Pool.lean",
        "LeanIn/Sched/Scheduler.lean",
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Test/",
        "docs/proof-strategy.md"
      ],
      "overlap": "serialize",
      "overlapNote": "Proof code is disjoint from D1/D2's docs; docs/proof-strategy.md overlaps D2, so D4's doc delta lands after D2.",
      "order": 40,
      "profile": "Assurance",
      "workflow": "lean-proof-review",
      "branch": "wi/d4-composition-proof",
      "evidence": [
        "either a kernel-checked, sorry-free composition theorem with #print axioms showing only the three permitted axioms",
        "or the exact blocked report: the step, the goal, and what would discharge it",
        "no weakening of the model laws or the statement to make it fit"
      ],
      "commit": "proof: attempt the pool->executor composition"
    }
  ],
  "excluded": [
    "#114's actual composition proof (multi-week; the assumption is recorded)",
    "#60 Windows (deferred)",
    "the global Runtime.runOn caller-lane placement (withdrawn; needs a real requirement)"
  ]
}
```

0.13 is deliberately small and documentation-shaped: no runtime behavior changes are
planned, and the only Lean code touch is a check that a disposition needs.

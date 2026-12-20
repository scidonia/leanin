# Roadmap: 0.28.0 next release

Initial scope is the next unblocked native-verification/conformance slice (#266) while the v0.27.x patch lane carries downstream-native-loader and multi-worker scaling work (#279/#280). Scope will grow as work is accepted.

```json
{
  "version": 2,
  "amendments": [],
  "collector": "dag/0.28",
  "base": "f6d09dae536d347972850f9231f586212bb702a4",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "S266",
      "title": "sync_core semaphore, mutex and waiter: concrete refinement and C trace conformance (#266)",
      "outcome": "The P264/C265 concrete-model and test-only C trace-conformance route extends from the channel slice to the sync_core semaphore, mutex and waiter state/transition families under explicit single-mutex/platform assumptions, with kernel-checked refinement/mutation proofs and bounded differential C traces; limits remain explicit and no C-source or weak-memory claim is made.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/RuntimeContract.lean",
        "c/sync_core.c",
        "tests/lower-layer-contract.md",
        "tests/lower-layer-contract.sh",
        "tests/sync-core-channel-trace-contract.md",
        "tests/sync-core-channel-trace-contract.sh",
        "tests/sync-core-channel-trace-driver.c",
        "tests/sync-core-semaphore-waiter-trace-contract.md",
        "tests/sync-core-semaphore-waiter-trace-contract.sh",
        "tests/sync-core-semaphore-waiter-trace-driver.c",
        "docs/design/13-runtime-contract.md",
        "docs/proof-strategy.md",
        "docs/primitive-theory.md",
        "docs/decisions.md",
        "docs/design/00-glossary.md",
        "docs/interface.md",
        "docs/design/03-synchronization.md",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 1,
      "overlapNote": "Formal/conformance slice; independent of the v0.27.x patch runtime work. Conductor integrates docs and pins.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "concrete Lean state/transition models and kernel-checked refinement/mutation controls for semaphore/mutex/waiter helpers under explicit assumptions",
        "C trace driver and bounded differential traces over the real sync_core exports, separated from the Lean concrete model",
        "lake build, LL1-LL6, CCT/contract checks, axiom audit with allowed axioms only and no sorry; docs/evidence state concrete-model and empirical limits"
      ],
      "commit": "model: extend sync_core concrete refinement and trace conformance to semaphore, mutex and waiter"
    }
  ]
}
```

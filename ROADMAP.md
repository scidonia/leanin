# Roadmap: 0.27.0 performance and verified-core start

The accepted C218 bounded abstract freeze is already merged into this release. This wave keeps the next release balanced and bounded: P264 starts pure-Lean concrete refinement for one serialized core slice; S273 is a time-boxed Sealean/C-proof-route spike with no toolchain commitment; C275 profiles the 64-connection/multi-worker saturation regime after the v0.26.1 #261 slice-A patch lands; F274 adds a small formal-impact map/CI disposition after P264. The separate v0.26.1 patch lane carries the raw-registry speedup; it is merged into 0.27 before release.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#user",
      "reason": "C275 adds §20 to PERFORMANCE; authorize EA1/MD7 doc-pin updates",
      "changes": [
        {
          "item": "C275",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "docs/PERFORMANCE.md",
            "bench/run.sh",
            "bench/PROTOCOL.md",
            "bench/results"
          ],
          "to": [
            "docs/PERFORMANCE.md",
            "bench/run.sh",
            "bench/PROTOCOL.md",
            "bench/results",
            "tests/echo-allocation-contract.md",
            "tests/echo-allocation-contract.sh",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 3,
      "source": "#user",
      "reason": "P264 wiki identified summary/history omissions in decisions/glossary/interface; authorize doc updates",
      "changes": [
        {
          "item": "P264",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Model/RuntimeContract.lean",
            "tests/lower-layer-contract.md",
            "tests/lower-layer-contract.sh",
            "docs/design/13-runtime-contract.md",
            "docs/proof-strategy.md",
            "docs/primitive-theory.md"
          ],
          "to": [
            "LeanIn/Model/RuntimeContract.lean",
            "tests/lower-layer-contract.md",
            "tests/lower-layer-contract.sh",
            "docs/design/13-runtime-contract.md",
            "docs/proof-strategy.md",
            "docs/primitive-theory.md",
            "docs/decisions.md",
            "docs/design/00-glossary.md",
            "docs/interface.md"
          ],
          "basis": "boundary"
        }
      ]
    }
  ],
  "collector": "dag/0.27",
  "base": "8e75510b78165c89c7d1f1207c4e1de42dc093f8",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "P264",
      "title": "sync_core channel: concrete Lean state machine and refinement/mutation proofs (#264)",
      "outcome": "A pure Lean concrete state/transition model for the c/sync_core.c channel operation family is defined and proved to refine the accepted C218 channel/close/waiter obligations under the single-mutex serialization assumption, with mutation controls for wrong waiter/wake/close/credit behavior. The result is a concrete-model proof, not a claim that the C source is proved or that weak-memory behavior is covered; explicit trust assumptions and limits are recorded.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/RuntimeContract.lean",
        "tests/lower-layer-contract.md",
        "tests/lower-layer-contract.sh",
        "docs/design/13-runtime-contract.md",
        "docs/proof-strategy.md",
        "docs/primitive-theory.md",
        "docs/decisions.md",
        "docs/design/00-glossary.md",
        "docs/interface.md"
      ],
      "overlap": "advisory",
      "order": 1,
      "overlapNote": "Pure-Lean model/docs work; shares docs/tests with S273/F274 and is integrated by the conductor. No runtime/C change.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "concrete Lean state/transition model for the sync_core channel slice with kernel-checked refinement to the accepted abstract model and named mutation controls",
        "lake build and LL4 axiom audit green with no sorry and only the allowed axioms; lower-layer contract/evidence docs updated with the explicit concrete-model-only limit",
        "no C-source or weak-memory refinement claim added"
      ],
      "commit": "model: add sync_core channel concrete state machine and refinement proofs"
    },
    {
      "id": "S273",
      "title": "Sealean/C-proof-route spike: fit for the verified native core (#273)",
      "outcome": "A time-boxed spike evaluates Sealean as a C-source proof route for the verified native core without committing the release to it. It records exactly what Sealean can and cannot cover today, attempts or performs one minimal sequential-helper/slice translation or proof check, and produces a go/no-go recommendation among Sealean-style C semantics, another C verifier/C semantics, or verified codegen for the #273 route, with gaps and costs stated.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/decisions.md",
        "docs/design/13-runtime-contract.md",
        "docs/proof-strategy.md",
        "docs/design/15-native-verification-spike.md"
      ],
      "overlap": "advisory",
      "order": 2,
      "overlapNote": "Research/decision spike; no runtime or C implementation changes. Shares design/decision docs with P264/F274 and is integrated by the conductor.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "written Sealean/C-proof-route fit map against the verified-core issue list with observed evidence from the public sealean revision and one minimal prototype or attempted translation/proof",
        "explicit gaps for the concurrent cores (globals, structs, pointer depth, pthread/C11 atomics, FFI/GC), a go/no-go recommendation and a cost/scope statement; no toolchain commitment",
        "no production code changes and no refactor of LeanIn to Sealean; docs record the decision and open questions"
      ],
      "commit": "docs: spike Sealean fit for native C refinement"
    },
    {
      "id": "C275",
      "title": "Capacity profile: 64-connection and multi-worker saturation on the 0.27 tree (#275)",
      "outcome": "The 64-connection/multi-worker saturation regime is profiled on the 0.27 tree with the v0.26.1 #261 slice-A patch included, separating per-symbol/bucket costs for Lean heap/refcount/GC, locks/syscalls, scheduler/executor and loop/libuv/FFI. Raw records and a PERFORMANCE section state commits, commands, load and limits; the evidence decides whether #261 slice B, another bounded optimization or #188 is next.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/PERFORMANCE.md",
        "bench/run.sh",
        "bench/PROTOCOL.md",
        "bench/results",
        "tests/echo-allocation-contract.md",
        "tests/echo-allocation-contract.sh",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh"
      ],
      "overlap": "advisory",
      "order": 3,
      "overlapNote": "Starts after the v0.26.1 R261A patch is merged into the 0.27 tree; shares PERFORMANCE only with the patch and is integrated by the conductor.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "raw 64-connection/multi-worker saturation profile records with commit/date/commands/load/limits and no timing threshold; CPU-time and Callgrind buckets/symbols where available",
        "server capacity separated from client/ceiling; scaling shapes and existing contracts untouched",
        "decision note for #261 slice B vs another bounded optimization vs #188 recorded on the issues"
      ],
      "commit": "perf: profile 64-connection saturation on the 0.27 tree"
    },
    {
      "id": "F274",
      "title": "Formal-impact map and CI disposition for native-seam changes (#274)",
      "outcome": "A checked coverage map links native-seam/runtime subsystems and operations to C218 model obligations and behavior contracts, and a lightweight formal-impact disposition is required for changes touching raw registry/withdraw, wake/waiter, owner-stop/close/drain, ownership, handoff or loop/FFI. Missing dispositions or unregistered primitives are detected without changing runtime behavior.",
      "dependsOn": [
        "P264"
      ],
      "ownedPaths": [
        "tests/lower-layer-contract.md",
        "tests/lower-layer-contract.sh",
        "tests/formal-impact-contract.md",
        "tests/formal-impact-contract.sh",
        "docs/design/13-runtime-contract.md",
        "docs/proof-strategy.md"
      ],
      "overlap": "advisory",
      "order": 4,
      "overlapNote": "Follows P264; shares docs/lower-layer checks with P264 and is integrated by the conductor. No runtime code changes.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "machine-checkable coverage map/inventory linking subsystems and operations to model obligations and contract tests",
        "self-control rejects an unregistered operation or missing disposition; existing lower-layer/model checks stay green",
        "docs explain the disposition without workflow jargon in runtime source"
      ],
      "commit": "test: map native-seam formal impact and require dispositions"
    }
  ]
}
```

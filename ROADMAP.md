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
    },
    {
      "revision": 4,
      "source": "#user",
      "reason": "C265 wiki found unowned stale claims and contract index omissions; authorize docs updates",
      "changes": [
        {
          "item": "C265",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "tests/sync-core-channel-trace-contract.md",
            "tests/sync-core-channel-trace-contract.sh",
            "tests/sync-core-channel-trace-driver.c",
            "c/sync_core.c",
            "LeanIn/Model/RuntimeContract.lean",
            "tests/lower-layer-contract.md",
            "tests/lower-layer-contract.sh",
            "docs/design/13-runtime-contract.md",
            "docs/proof-strategy.md",
            "docs/design/00-glossary.md",
            "docs/interface.md"
          ],
          "to": [
            "tests/sync-core-channel-trace-contract.md",
            "tests/sync-core-channel-trace-contract.sh",
            "tests/sync-core-channel-trace-driver.c",
            "c/sync_core.c",
            "LeanIn/Model/RuntimeContract.lean",
            "tests/lower-layer-contract.md",
            "tests/lower-layer-contract.sh",
            "docs/design/13-runtime-contract.md",
            "docs/proof-strategy.md",
            "docs/design/00-glossary.md",
            "docs/interface.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "README.md",
            "AGENTS.md",
            "docs/design/03-synchronization.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 5,
      "source": "#proposal",
      "reason": "E276 wiki doc-gap: update stale sharedPush wake claim in design/02-sharing and drifted Basic.lean line citation in decisions.md",
      "changes": [
        {
          "item": "E276",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "c/netuv.c",
            "LeanIn/Exe/DefuncEcho.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "tests/multi-carrier.sh",
            "bench/results",
            "docs/PERFORMANCE.md"
          ],
          "to": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "c/netuv.c",
            "LeanIn/Exe/DefuncEcho.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "tests/multi-carrier.sh",
            "bench/results",
            "docs/PERFORMANCE.md",
            "docs/design/02-sharing.md",
            "docs/decisions.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 6,
      "source": "#proposal",
      "reason": "E276 census re-pin: LH5/contract marker lines changed DC1 M3a/M3b",
      "changes": [
        {
          "item": "E276",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "c/netuv.c",
            "LeanIn/Exe/DefuncEcho.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "tests/multi-carrier.sh",
            "bench/results",
            "docs/PERFORMANCE.md",
            "docs/design/02-sharing.md",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "c/netuv.c",
            "LeanIn/Exe/DefuncEcho.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "tests/multi-carrier.sh",
            "bench/results",
            "docs/PERFORMANCE.md",
            "docs/design/02-sharing.md",
            "docs/decisions.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 7,
      "source": "#proposal",
      "reason": "E276 census re-pin: include DM6 census consistency pins",
      "changes": [
        {
          "item": "E276",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "c/netuv.c",
            "LeanIn/Exe/DefuncEcho.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "tests/multi-carrier.sh",
            "bench/results",
            "docs/PERFORMANCE.md",
            "docs/design/02-sharing.md",
            "docs/decisions.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ],
          "to": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "c/netuv.c",
            "LeanIn/Exe/DefuncEcho.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "tests/multi-carrier.sh",
            "bench/results",
            "docs/PERFORMANCE.md",
            "docs/design/02-sharing.md",
            "docs/decisions.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh"
          ]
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
    },
    {
      "id": "E276",
      "title": "Shared-executor and multi-carrier dispatch/wake optimization after the 64-connection capacity profile (#276)",
      "outcome": "The dominant shared-executor/multi-carrier dispatch, wake and owner-route cost identified by C275 is attributed and reduced with bounded changes, preserving public APIs and exact no-lost-wake, owner-lane, stop/close/abort, gate-eligibility and formal-impact semantics. Before/after w1/w2/w4/w8 evidence records instructions/locks/buckets and paired medians/ranges without timing thresholds.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Task/Sync.lean",
        "c/netuv.c",
        "LeanIn/Exe/DefuncEcho.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/lock-executor-hotpath-contract.md",
        "tests/lock-executor-hotpath-contract.sh",
        "tests/multi-carrier.sh",
        "bench/results",
        "docs/PERFORMANCE.md",
        "docs/design/02-sharing.md",
        "docs/decisions.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh"
      ],
      "overlap": "advisory",
      "order": 5,
      "overlapNote": "Starts after C275's decision (C275 merged); shares Executor/Io/controls with D247 and is integrated by the conductor. No API/contract change.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "before/after raw 64-connection/multi-worker w1/w2/w4/w8 evidence with commit/date/commands/load/limits, bucket/symbol attribution and paired medians/ranges; no timing threshold",
        "focused contract for changed dispatch/wake semantics and limits plus existing PR/MA/LI/CMS/PA/SC/SD/TO/RM/raw-registry/multi-carrier checks green",
        "formal-impact disposition for any touched native seam/raw registry/wake/owner-stop path; no owner-lane/stop/close/abort/no-lost-wake regression"
      ],
      "commit": "perf: reduce shared-executor multi-carrier dispatch and wake cost"
    },
    {
      "id": "H188",
      "title": "Machine-entry/native-driver spike after the 0.27 capacity profile (#188)",
      "outcome": "A time-boxed deep spike evaluates the executor Lean-side substrate re-expressed as machine entries and/or a native machine driver, using C275's saturation attribution to decide whether moving stepping/operation dispatch below the Lean object/lock/scheduler layer is architecturally worth doing. It records one prototype or measured model, the GC/ownership/continuation boundary, costs, risks and a go/no-go recommendation; no production code commitment.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/design/16-machine-entry-spike.md",
        "docs/design/13-runtime-contract.md",
        "docs/design/12-machine-spec.md",
        "docs/decisions.md",
        "docs/proof-strategy.md"
      ],
      "overlap": "advisory",
      "order": 6,
      "overlapNote": "Research/decision spike; no runtime/C implementation changes. Shares design/decision docs with the native-verification track and is integrated by the conductor.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "written machine-entry/native-driver fit map anchored in C275 buckets and current machine/await paths",
        "one bounded prototype or executable model/measurement showing expected cost movement and explicit GC/ownership/continuation/ABI boundaries, costs and risks",
        "go/no-go recommendation and smallest next slice; no production code or contract commitment"
      ],
      "commit": "docs: spike machine-entry and native-driver boundary"
    },
    {
      "id": "D247",
      "title": "Stop-drain SD18T/SD18TN/SD24 hang: lost close settlement and stop ordering (#247)",
      "outcome": "The pre-existing stop-drain hang family (SD18T/SD18TN/SD24/SD11) is diagnosed and fixed at the root cause: a lost close settlement or stop ordering defect around PinnedClient/owner-stop settlement and drain ordering. Focused stop/close/no-lost-settlement contracts pass on the fixed tree with base observations recorded; existing cancellation/drain/owner-lane contracts stay green.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/stop-drain-contract.md",
        "tests/stop-drain-contract.sh",
        "tests/lock-executor-hotpath-contract.md",
        "tests/lock-executor-hotpath-contract.sh",
        "docs/design/05-cancellation.md",
        "docs/design/06-io-and-timers.md",
        "docs/interface.md"
      ],
      "overlap": "advisory",
      "order": 7,
      "overlapNote": "Correctness item shares Executor/Io/controls with E276; both are bounded and integrated by the conductor. Base failures SD18T/SD18TN/SD24/SD11 already reproduced on 3be602b.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "root-cause diagnosis with base/fixed observations for SD18T/SD18TN/SD24/SD11; no timeout/skip masking or assertion weakening",
        "focused stop-drain/settlement contract and existing stop/deadline/scope/cancellation/owner-lane checks green",
        "no runtime behavior outside stop/close settlement/order changed; docs updated for any corrected semantics"
      ],
      "commit": "runtime: fix stop-drain lost close settlement and ordering"
    },
    {
      "id": "C265",
      "title": "sync_core channel: C trace driver and differential conformance harness (#265)",
      "outcome": "A test-only C driver exercises the real exported c/sync_core.c channel operations and emits a deterministic transition/state trace, and a differential harness compares it with the P264 concrete Lean model on scripted and bounded exhaustive/random schedules. The result is empirical C-to-concrete-model conformance evidence with explicit platform/mutex assumptions, not a C-source proof or weak-memory claim.",
      "dependsOn": [],
      "ownedPaths": [
        "tests/sync-core-channel-trace-contract.md",
        "tests/sync-core-channel-trace-contract.sh",
        "tests/sync-core-channel-trace-driver.c",
        "c/sync_core.c",
        "LeanIn/Model/RuntimeContract.lean",
        "tests/lower-layer-contract.md",
        "tests/lower-layer-contract.sh",
        "docs/design/13-runtime-contract.md",
        "docs/proof-strategy.md",
        "docs/design/00-glossary.md",
        "docs/interface.md",
        "docs/decisions.md",
        "docs/primitive-theory.md",
        "README.md",
        "AGENTS.md",
        "docs/design/03-synchronization.md"
      ],
      "overlap": "advisory",
      "order": 8,
      "overlapNote": "Follows P264 (merged); touches tests and lower-layer docs/model alignment only, integrated by the conductor.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "test-only C trace driver over real exported sync_core channel operations with deterministic scripted traces and a bounded generated schedule suite",
        "differential harness compares C traces with the concrete Lean model and rejects mutation/negative controls; explicit pthread/mutex/ABI assumptions and C-source-proof limit stated",
        "no production behavior change; existing build/LL/raw-registry/native-sync contracts green"
      ],
      "commit": "test: add sync_core channel C trace conformance harness"
    }
  ]
}
```

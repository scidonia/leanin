# Roadmap: 0.33.0 BlockingPool cooperative cancellation and native owner-wait design

This collector carries the bounded cooperative `BlockingPool` cancellation/interrupt token (#311), a design/feasibility spike for the native lock-free sequential owner-close/context-cancel wait primitive behind #319, and a deep design spike for the Tokio-inspired asynchronous filesystem and file-stream abstraction (#322). Sealean/formal work (#278) remains deferred; #302/#298 residuals wait on downstream measurements/priority.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#steering",
      "reason": "P311 D13 insertion shifts decision anchors and wiki found stale owned-doc facts",
      "changes": [
        {
          "item": "P311",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Blocking.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/blocking-cancel-contract.md",
            "tests/blocking-cancel-contract.sh",
            "tests/blocking-cancel-contract.lean",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/event-loop-seam-contract.md",
            "tests/event-loop-seam-contract.sh",
            "tests/machine-await-contract.md",
            "tests/machine-await-contract.sh",
            "tests/async-primitives-doc-contract.md",
            "tests/async-primitives-doc-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/06-io-and-timers.md",
            "docs/design/13-runtime-contract.md",
            "docs/decisions.md",
            "AGENTS.md",
            "README.md"
          ],
          "to": [
            "LeanIn/Runtime/Blocking.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/blocking-cancel-contract.md",
            "tests/blocking-cancel-contract.sh",
            "tests/blocking-cancel-contract.lean",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/event-loop-seam-contract.md",
            "tests/event-loop-seam-contract.sh",
            "tests/machine-await-contract.md",
            "tests/machine-await-contract.sh",
            "tests/async-primitives-doc-contract.md",
            "tests/async-primitives-doc-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/06-io-and-timers.md",
            "docs/design/13-runtime-contract.md",
            "docs/decisions.md",
            "AGENTS.md",
            "README.md",
            "docs/channels.md",
            "docs/design/03-synchronization.md",
            "docs/design/05-cancellation.md",
            "docs/design/09-proofs.md",
            "docs/design/15-native-verification-spike.md",
            "tests/core-package-contract.md",
            "docs/tokio-workplan.md"
          ]
        }
      ]
    }
  ],
  "collector": "dag/0.33",
  "base": "69a9c3a6415751ff5d0b8751c2cfabe79671caa0",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "items": [
    {
      "id": "P311",
      "issue": 311,
      "title": "BlockingPool cooperative cancellation and interrupt token",
      "outcome": "Implement an additive cooperative cancellation/interrupt token for BlockingPool jobs per the #311 spike: opaque BlockingToken with interruption query/request and optional watch/unwatch, typed interrupted outcome, and token-taking spawn helpers while leaving existing spawnBlocking/spawnBlockingE APIs unchanged. Accepted interruption is persisted; arbitrary blocking calls are never preempted, and callers check/checkpoint cooperatively. Include deterministic contracts, docs and pins, with explicit lifecycle/ownership/limits.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Blocking.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Task/Sync.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/blocking-cancel-contract.md",
        "tests/blocking-cancel-contract.sh",
        "tests/blocking-cancel-contract.lean",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "tests/lock-executor-hotpath-contract.md",
        "tests/lock-executor-hotpath-contract.sh",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "tests/event-loop-seam-contract.md",
        "tests/event-loop-seam-contract.sh",
        "tests/machine-await-contract.md",
        "tests/machine-await-contract.sh",
        "tests/async-primitives-doc-contract.md",
        "tests/async-primitives-doc-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/06-io-and-timers.md",
        "docs/design/13-runtime-contract.md",
        "docs/decisions.md",
        "AGENTS.md",
        "README.md",
        "docs/channels.md",
        "docs/design/03-synchronization.md",
        "docs/design/05-cancellation.md",
        "docs/design/09-proofs.md",
        "docs/design/15-native-verification-spike.md",
        "tests/core-package-contract.md",
        "docs/tokio-workplan.md"
      ],
      "order": 1,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "cooperative interrupt accepted/persisted/settled outcomes and no-forced-preemption limits pinned by deterministic contracts",
        "existing BlockingPool APIs preserved; stop/cancel/shutdown/ownership behavior unaffected",
        "build, focused contracts, docs/pins green; exact limits stated"
      ],
      "commit": "runtime: add cooperative cancellation token to BlockingPool"
    },
    {
      "id": "S319",
      "issue": 319,
      "title": "Native lock-free owner-close/context-cancel wait primitive design spike",
      "outcome": "Produce a bounded design/feasibility note for a native lock-free sequential owner-close/context-cancel wait primitive covering the remaining #319 fallback locks: candidate API, native/Lean touchpoints, ownership/lifetime/cancel/stop/close races, memory-ordering and wake protocol, compatibility/fallback posture, staged implementation and cost estimate. No production behavior or API change in this item; commit the design note and report/open decisions on #319. Do not claim strict lock-free sequential receive until a separate implementation item verifies it.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/notes/LeanIn_OwnerWait_Lockfree_Design.md"
      ],
      "order": 2,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "design note covers exact #319 residual sites, candidate native/Lean API, race/ownership/ordering arguments and limits",
        "staged implementation plan and explicit non-claims recorded; no production code change",
        "issue #319 report or note links to the committed design note"
      ],
      "commit": "docs: design native lock-free owner-wait cancellation primitive"
    },
    {
      "id": "S322",
      "issue": 322,
      "title": "Async filesystem abstraction and parallel-slice file writes design spike",
      "outcome": "Produce a deep design/feasibility note for a core LeanIn asynchronous filesystem abstraction: files as async streams with read/write/flush/close plus seek, open/create, removal, rename, copy, metadata and directory operations, broadly following Tokio's filesystem surface. Compare Tokio's architecture and map it onto LeanIn's BlockingPool, #311 BlockingToken, #308 IoSource limits and async stream surfaces; evaluate worker-backed file I/O vs io_uring; define handle/cursor/positional pread/pwrite semantics for parallel slice downloads writing to one file; cover ownership, close/drain, flush/fsync, cancellation, partial ops, errors, platform limits and directory/namespace operations. Deliver concrete API sketch, module layout, staged implementation plan and cost estimates, contract/test strategy and open decisions. No production code or API change in this item.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/notes/LeanIn_AsyncFilesystem_Design.md"
      ],
      "order": 3,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "design note compares Tokio fs surface and Tokio architecture against LeanIn and records a concrete API/module sketch",
        "parallel slice-write scenario (10 writers, one file) has explicit offset/ownership/ordering semantics and a contract/verification plan",
        "worker-pool vs io_uring, cancellation, close/flush, directory operations, platform limits, staged plan and open decisions recorded; no production change"
      ],
      "commit": "docs: design async filesystem and file-stream abstraction"
    }
  ]
}
```
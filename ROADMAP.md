# Roadmap: 0.32.1 PinnedConn fallback/alloc fast path (#319)

```json
{
  "version": 2,
  "collector": "dag/0.32.1",
  "base": "dd0dceb61f8a220f484674752a4e501ba2acf5ee",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "items": [
    {
      "id": "P319",
      "issue": 319,
      "title": "PinnedConn sequential fallback and inline Task.Cancel allocation fast path",
      "outcome": "Implement bounded API-neutral acceleration slices from Spike319 (#319): trim FastRecvState allocations and, if cancellation ordering/observability contracts hold, replace global Leaf.watchCancel/unwatchCancel in fastControlledRecv with existing per-token Task.Cancel.watch/unwatch; preserve stop/cancel/close/first-wins/no-loss/public outcomes and do not claim strict lock-free sequential receive. Include deterministic before/after lock/allocation/callgrind evidence, focused contracts, docs and pins.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Leaf.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Async.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/pinned-recv-fastpath-contract.md",
        "tests/pinned-recv-fastpath-contract.sh",
        "tests/pinned-recv-fastpath-contract.lean",
        "tests/pinned-recv-contract.md",
        "tests/pinned-recv-contract.sh",
        "tests/pinned-owner-lane-contract.md",
        "tests/pinned-owner-lane-contract.sh",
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
        "docs/pinned-conn.md",
        "docs/PERFORMANCE.md",
        "docs/design/06-io-and-timers.md",
        "docs/design/13-runtime-contract.md",
        "docs/decisions.md",
        "AGENTS.md",
        "README.md"
      ],
      "order": 1,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "before/after lock/allocation/callgrind evidence for fastControlledRecv fallback; no strict lock-free claim",
        "stop/cancel/close/first-wins/no-loss and PinnedConn recv contracts preserved; base-red/head-green focused contract if feasible",
        "build, focused contracts, docs/pins green; exact limits stated"
      ],
      "commit": "runtime: trim PinnedConn fallback allocations and observer fast path"
    }
  ]
}
```

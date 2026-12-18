# Roadmap: 0.25.0 echo profile performance follow-ups

The 0.24.0 profile of the echo/await hot path put most user-space cost above the native seam: Lean
allocation/refcount/GC is the largest bucket, and per-operation mutex/waiter registration is next. This
line takes the two profile follow-ups in parallel with disjoint primary paths: A243 reduces per-operation
allocation/refcount/GC, and L244 reduces per-operation mutex/waiter-registration cost. Both preserve
observable semantics, owner-lane/stop/no-loss contracts and the existing benchmark protocols. #232 remains
pending a focused pinned-body profile before any S2 owner-origin work is committed; #239/#240/#185/#188
remain out of this line until a concrete need or prerequisite lands.

```json
{
  "version": 2,
  "collector": "dag/0.25",
  "base": "1377b35441dbb020835323edc4eae4dd91176d16",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "A243",
      "title": "Echo profile: reduce per-operation allocation, refcount and GC cost (#243)",
      "outcome": "Per-echo-round allocation, reference-count traffic and GC marking are measurably reduced on the compiled echo/await path without changing observable semantics, owner-lane/stop/error behavior or existing contracts; before/after callgrind/user-instruction and allocation/GC evidence plus paired same-host throughput evidence are recorded with limits; no timing threshold is asserted.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Exe/DefuncEcho.lean",
        "docs/PERFORMANCE.md"
      ],
      "overlap": "advisory",
      "order": 1,
      "overlapNote": "Shared documentation and any runtime test surface with L244 are integrated by the conductor; A243 keeps primary code edits to the compiled/async/task allocation path.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "before/after callgrind instruction and allocation/GC counts on the same echo workload and commit/device/load",
        "paired same-host throughput evidence with stated limits; no timing threshold",
        "existing echo, await, cancellation/abort, owner-lane and contract gates remain green; no new public API"
      ],
      "commit": "perf: reduce echo-path allocation, refcount and GC cost"
    },
    {
      "id": "L244",
      "title": "Echo profile: reduce per-operation mutex and waiter-registration cost (#244)",
      "outcome": "Per-operation mutex and waiter-registration cost on the echo/await hot path is measurably reduced while preserving exact stop/close/abort settlement, owner-lane routing, no-lost-wake and existing public contracts; before/after callgrind/user-instruction and locking evidence plus paired same-host throughput evidence are recorded with limits; no timing threshold is asserted.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Task/Sync.lean",
        "LeanIn/Runtime/Basic.lean",
        "c/netuv.c",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean"
      ],
      "overlap": "advisory",
      "order": 2,
      "overlapNote": "Primary edits are the runtime/sync/executor/native lock and waiter registration paths; shared runtime test or documentation surfaces with A243 are integrated by the conductor. The #232 S2 owner-origin fast path is evaluated only as a bounded candidate here if the focused profile supports it.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "before/after callgrind/user-instruction and lock/registration counts on the same echo workload and commit/device/load",
        "paired same-host throughput evidence with stated limits; no timing threshold",
        "owner-lane, stop/close/abort, no-lost-wake, pinned and existing contract gates remain green"
      ],
      "commit": "perf: reduce echo-path mutex and waiter-registration cost"
    }
  ]
}
```

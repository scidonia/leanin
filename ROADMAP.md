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
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "L244 found pre-existing fixture setup gaps: stop-drain rewrite_link keep list omits LaneHandoff/Net Capability exports, and pinned-conn requires .lake/packages which an empty manifest checkout does not create",
      "changes": [
        {
          "item": "L244",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Basic.lean",
            "c/netuv.c",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Basic.lean",
            "c/netuv.c",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/stop-drain-contract.sh",
            "tests/pinned-conn-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 3,
      "source": "#proposal",
      "reason": "O249 adds public awaitability rows and a worker-observation contract; authorize CIG4/DM6 doc-pin updates and documentation index entries",
      "changes": [
        {
          "item": "O249",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "tests/worker-observation-contract.md",
            "tests/worker-observation-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md"
          ],
          "to": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "tests/worker-observation-contract.md",
            "tests/worker-observation-contract.sh",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "AGENTS.md",
            "README.md"
          ]
        }
      ]
    },
    {
      "revision": 4,
      "source": "#proposal",
      "reason": "L244 netuv.c ctx_release lock-free unsealed path falsifies tests/lifetime-model-contract.md:51; authorize the contract-page source-anchor correction",
      "changes": [
        {
          "item": "L244",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Basic.lean",
            "c/netuv.c",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/stop-drain-contract.sh",
            "tests/pinned-conn-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Basic.lean",
            "c/netuv.c",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/stop-drain-contract.sh",
            "tests/pinned-conn-contract.sh",
            "tests/lifetime-model-contract.md"
          ]
        }
      ]
    },
    {
      "revision": 5,
      "source": "#proposal",
      "reason": "F246 S4 docs must correct docs/design/05-cancellation.md's VMOf.runK guard wording for the #251 no-scope path",
      "changes": [
        {
          "item": "F246",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "c/netuv.c",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/vm-errors-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/PERFORMANCE.md",
            "bench/results"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "c/netuv.c",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/vm-errors-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/PERFORMANCE.md",
            "bench/results"
          ]
        }
      ]
    },
    {
      "revision": 6,
      "source": "#proposal",
      "reason": "F246 S2 adds two awaitability rows and must mechanically re-pin the DM6/CIG4 awaitability table pins",
      "changes": [
        {
          "item": "F246",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "c/netuv.c",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/vm-errors-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/PERFORMANCE.md",
            "bench/results"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "c/netuv.c",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/vm-errors-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/PERFORMANCE.md",
            "bench/results"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 7,
      "source": "#proposal",
      "reason": "P252 adds public awaitability rows and possible refusal voices; authorize CIG4/DM6/RM2 pin updates",
      "changes": [
        {
          "item": "P252",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/pinned-placement-entry-contract.md",
            "tests/pinned-placement-entry-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "AGENTS.md",
            "README.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/pinned-placement-entry-contract.md",
            "tests/pinned-placement-entry-contract.sh",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "AGENTS.md",
            "README.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 8,
      "source": "#proposal",
      "reason": "P252 adds a new focused fixture in DC1 scope; authorize census re-pin",
      "changes": [
        {
          "item": "P252",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/pinned-placement-entry-contract.md",
            "tests/pinned-placement-entry-contract.sh",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "AGENTS.md",
            "README.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/pinned-placement-entry-contract.md",
            "tests/pinned-placement-entry-contract.sh",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "AGENTS.md",
            "README.md"
          ]
        }
      ]
    },
    {
      "revision": 9,
      "source": "#proposal",
      "reason": "P252 general Pinned lane entry requires glossary and cancellation reader-page updates",
      "changes": [
        {
          "item": "P252",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/pinned-placement-entry-contract.md",
            "tests/pinned-placement-entry-contract.sh",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "AGENTS.md",
            "README.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/pinned-placement-entry-contract.md",
            "tests/pinned-placement-entry-contract.sh",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "docs/design/00-glossary.md",
            "docs/design/05-cancellation.md",
            "AGENTS.md",
            "README.md"
          ],
          "basis": "boundary"
        }
      ]
    }
  ],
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
        "LeanIn/Exe/Controls.lean",
        "tests/stop-drain-contract.sh",
        "tests/pinned-conn-contract.sh",
        "tests/lifetime-model-contract.md"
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
    },
    {
      "id": "O249",
      "title": "Add public machine-awaitable Async.currentOwnerLane? and Async.worker? observations (#249)",
      "outcome": "Expose public task operations to read the current firing worker/owner-lane observation without changing Ctx opacity or owner-lane authorization: Async.currentOwnerLane? returns the opaque executor token plus normalized worker, Async.worker? returns the scheduling worker observation, both answer none on synthetic/unbound contexts and work monadically and from compiled async def via task-op await; documented as observations, not capabilities.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Task/Basic.lean",
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "tests/worker-observation-contract.md",
        "tests/worker-observation-contract.sh",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "serialize",
      "order": 3,
      "overlapNote": "Small public observation accessor pair; overlaps F246's Task/Async surface, so land before F246. No per-worker ambient environment slot and no change to owner-lane capabilities.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused contract: live carrier currentOwnerLane? names executor token and normalized worker; worker? agrees; synthetic/unbound context answers none; rebound continuation reads the new firing worker; monadic and compiled machine-awaitable forms agree",
        "existing owner-lane/pinned-connection/await contracts remain green; docs and awaitability entries updated; no new capability or per-worker slot"
      ],
      "commit": "task: expose worker and owner-lane observations"
    },
    {
      "id": "F246",
      "title": "Single-owner machine-direct connection fast path (#246) and VM single-owner leaf/runAsync cost (#251)",
      "outcome": "A supported single-owner machine-direct connection path restores raw loop-thread callbacks for the hot recv/send/sendAll/close operations without the generic Task.EAsync/Join/ticket/route/owner-stop overhead, and a single-owner/no-scope VM fast path avoids per-leaf VMOf.runK gate/retirement mutexes and the per-request mutex-guarded RawCell in VM.runAsync while keeping the guarded general path, preserving the shared Conn/Async.Op.Interface contract, owner-lane/stop/close/abort and no-loss semantics and falling back to the general path for cross-thread or control events; old-style echo/H1-compatible callgrind and paired throughput evidence are recorded with limits and no timing threshold.",
      "dependsOn": [
        "A243",
        "L244"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Async.lean",
        "LeanIn/Async/Op.lean",
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Test/Control.lean",
        "c/netuv.c",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "tests/vm-errors-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/05-cancellation.md",
        "docs/PERFORMANCE.md",
        "bench/results"
      ],
      "overlap": "serialize",
      "order": 4,
      "overlapNote": "A243/L244 are merged; O249 shares Async/Task/Basic and docs and will be merged mechanically after F246 or vice versa. H1 codec work remains in sc-http-lean (#141/#142/#143); only the LeanIn single-owner delivery path is in scope.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused single-owner loopback/H1-compatible callgrind evidence and paired same-host throughput evidence with before/after instructions and stated limits; no timing threshold; VMOf.runK no-scope/no-foreign-cancellation and VM.runAsync fast-path measurements with the guarded general path retained",
        "new focused contract pins the fast-path shape, its explicit limits and fallback on cross-thread/control events, and VM single-owner/no-scope semantics; existing PR/MA/MB/LI/CMS/PA/SC and owner/stop/no-loss contracts stay green",
        "documentation states which shapes use the fast path and that the H1 codec cost is separate"
      ],
      "commit": "runtime: add single-owner machine-direct connection fast path"
    },
    {
      "id": "P252",
      "title": "Public entry to run a Pinned computation on a worker lane from an unpinned Shared/EAsync task (#252)",
      "outcome": "A supported public entry starts a supplied Pinned computation on the current or explicitly selected worker's pinned lane from an unpinned Shared/Task.EAsync step, verifies executor token, lane identity/registration and lane liveness with typed refusals (absent identity, wrong executor, unregistered thread, stopped lane), runs the body under an owner-lane PinnedEnv with owner-stop/cancellation and route-live registration, and returns an awaitable settlement usable from the unpinned caller without moving the pinned body off its owner lane; it covers submitting to a per-worker connection lane without opening a connection, preserves #157/#179/#195/#217/#246/#249 semantics, and states caller-cancel/drop versus target-lane-stop settlement and explicit-worker behavior; API/contracts/docs and focused tests land with no benchmark claim.",
      "dependsOn": [
        "F246"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Async.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Test/Control.lean",
        "tests/pinned-placement-entry-contract.md",
        "tests/pinned-placement-entry-contract.sh",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/refusal-message-contract.md",
        "tests/refusal-message-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/04-pinning.md",
        "docs/design/00-glossary.md",
        "docs/design/05-cancellation.md",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "serialize",
      "order": 5,
      "overlapNote": "Queued after F246 because both touch Runtime/Net, Async and docs; #252 is a public pinned-lane entry, not a connection/dial or ParkedLane.attach replacement. No benchmark/performance claim.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused contract scenarios prove unpinned caller -> current/explicit worker lane start/await, lane verification typed refusals, owner-stop/cancellation/close settlement, no migration of the pinned body and no extra connection",
        "existing pinned-connection/serve/owner-lane/await/ParkedLane contracts stay green; docs state exact caller-cancel/drop vs target-stop and explicit-worker semantics"
      ],
      "commit": "runtime: expose pinned lane entry and await from unpinned tasks"
    }
  ]
}
```

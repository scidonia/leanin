# Roadmap: 0.22.0 performance and lower-layer contract

Base: `v0.21.0` (`65072940b3526cebdc3ae7163676362059f760ce`). Accepted items merge into
`dag/0.22` and are pushed to `release/0.22.0` for the draft release pull request.

Three immediate tracks follow the v0.21.0 fixed-worker campaign (`docs/PERFORMANCE.md` §14):
a backend-neutral lower-layer contract and Lean model (#218), the pure-Lean public wake/waiter
wrapper performance pass (#219), and the queue-level atomic pinned-lane prototype (#125). The
direct-machine fast-path evaluation (#220) is queued after #218/#219 as a focused design and
benchmark slice. Sealean/zigolean cleanroom implementation, full #185 M4, and #188's
machine-entry substrate re-hosting remain deferred.

The gate is `nix develop -c lake build`; benchmark records are printed and compared, not asserted,
and no automated benchmark cadence is introduced.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "C218 wiki found counting/index/reference pages stale after adding docs/design/13-runtime-contract.md and D38; add them to C218 scope for the same docs pass.",
      "changes": [
        {
          "item": "C218",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "docs/design/13-runtime-contract.md",
            "docs/interface.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/decisions.md",
            "LeanIn/Model/RuntimeContract.lean",
            "tests/lower-layer-contract.md",
            "tests/lower-layer-contract.sh"
          ],
          "to": [
            "docs/design/13-runtime-contract.md",
            "docs/interface.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/decisions.md",
            "LeanIn/Model/RuntimeContract.lean",
            "tests/lower-layer-contract.md",
            "tests/lower-layer-contract.sh",
            "README.md",
            "docs/introduction.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md"
          ]
        }
      ]
    },
    {
      "revision": 3,
      "source": "#proposal",
      "reason": "W219 wiki found reader docs and source comments stale after cancellation/wake/waiter changes and a missing public-wake/README/benchmark provenance update; add them to W219 scope for the same reviewed change.",
      "changes": [
        {
          "item": "W219",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/dispatch.sh",
            "bench/runtime.sh",
            "bench/results",
            "docs/PERFORMANCE.md",
            "tests/public-wake-contract.md",
            "tests/public-wake-contract.sh",
            "tests/public-wake"
          ],
          "to": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/dispatch.sh",
            "bench/runtime.sh",
            "bench/results",
            "docs/PERFORMANCE.md",
            "tests/public-wake-contract.md",
            "tests/public-wake-contract.sh",
            "tests/public-wake",
            "README.md",
            "docs/interface.md",
            "docs/channels.md",
            "docs/primitive-theory.md",
            "docs/decisions.md",
            "docs/design/03-synchronization.md",
            "docs/design/06-io-and-timers.md",
            "docs/design/05-cancellation.md",
            "docs/proof-strategy.md",
            "docs/design/13-runtime-contract.md",
            "tests/channel-opacity-contract.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 4,
      "source": "#proposal",
      "reason": "S220 needs to add a machine-fastpath perfDispatch scenario; authorize the lane-benchmark contract pins and PROTOCOL updates.",
      "changes": [
        {
          "item": "S220",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "docs/design/14-direct-machine-fast-path.md",
            "docs/PERFORMANCE.md",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/dispatch.sh",
            "bench/results",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh"
          ],
          "to": [
            "docs/design/14-direct-machine-fast-path.md",
            "docs/PERFORMANCE.md",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/dispatch.sh",
            "bench/results",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/lane-benchmark-contract.md",
            "tests/lane-benchmark-contract.sh",
            "bench/PROTOCOL.md"
          ]
        }
      ]
    },
    {
      "revision": 5,
      "source": "#proposal",
      "reason": "P125 wiki found stale pinned-cell/backlog docs and drifted anchors after batch-detach; add those docs/contracts to P125 scope for the same reviewed change.",
      "changes": [
        {
          "item": "P125",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/PinnedCell.lean",
            "c/pinned_cell.c",
            "lakefile.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/pinned-lane-contract.md",
            "tests/pinned-lane-contract.sh",
            "tests/pinned-lane"
          ],
          "to": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/PinnedCell.lean",
            "c/pinned_cell.c",
            "lakefile.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/pinned-lane-contract.md",
            "tests/pinned-lane-contract.sh",
            "tests/pinned-lane",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/proof-strategy.md",
            "tests/pinned-private-lane.md"
          ],
          "basis": "shared-surface"
        }
      ]
    }
  ],
  "collector": "dag/0.22",
  "base": "65072940b3526cebdc3ae7163676362059f760ce",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "C218",
      "title": "Backend-neutral lower-layer runtime contract and Lean model (#218)",
      "outcome": "A reviewed backend-neutral lower-layer runtime contract and Lean-side model/assumption register define the primitive/scheduler seams a cleanroom native layer must satisfy: Lean object ownership/refcount and lean_mark_mt/destroy rules, atomic publication/ordering and slot reuse, waiter registration/park/unpark/targeted wake with no-lost-wake invariants, bounded queue/lock/channel/mutex/semaphore operational contracts, close/drain/backpressure/refusal/result vocabulary, callback/threading boundaries and no-allocation fast-path expectations, plus a backend-neutral event-loop/I/O capability seam (readiness, timers/clock, cross-thread wake, socket/stream operations) with libuv named only as one backend; Lean keeps scheduler policy, cancellation claims, typed outcomes, route selection and lifecycle; no Sealean/zigolean implementation and no scheduler/cancellation policy moved out of Lean.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/design/13-runtime-contract.md",
        "docs/interface.md",
        "docs/primitive-theory.md",
        "docs/proof-strategy.md",
        "docs/decisions.md",
        "LeanIn/Model/RuntimeContract.lean",
        "tests/lower-layer-contract.md",
        "tests/lower-layer-contract.sh",
        "README.md",
        "docs/introduction.md",
        "docs/design/00-glossary.md",
        "docs/design/03-synchronization.md"
      ],
      "overlap": "serialize",
      "order": 0,
      "overlapNote": "Contract/model item owns the shared design/assumption docs; later items report doc gaps rather than editing them concurrently.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "contract and Lean model/assumption register cover ownership, publication, wake, close/drain/refusal and backend capability seams",
        "assumption/trusted-base register names C11 atomics/pthread/Lean runtime RC/GC/allocator limits and the refinement obligations",
        "backend seam contains no libuv types; libuv is recorded as one adapter and future backends remain possible",
        "docs/design/13-runtime-contract.md and linked docs agree; Lean model builds under the gate"
      ],
      "commit": "docs: define the lower-layer runtime contract and Lean model"
    },
    {
      "id": "W219",
      "title": "Pure-Lean public wake/waiter wrapper performance pass (#219)",
      "outcome": "Public Lean wake/waiter wrapper overhead is reduced against the B219 fixed-worker baseline: shared/pinned wake and park paths simplify condvar/shared-mutex and owner-route selection toward atomic readiness and targeted wake where semantics allow; per-op allocation/refcount/waiter/Join/outcome-cell/cancel/Item/Ctx churn is reduced in parked/cancel/close sync and dispatch paths; typed errors, cancellation settlement, P217 owner-lane routing, no-lost-wake and close/drain semantics remain unchanged; focused fixed-worker benchmarks and targeted hot-path profiling record p50/p99/p999 and attribution with limits (no automated cadence).",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Task/Sync.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Exe/PerfDispatch.lean",
        "bench/dispatch.sh",
        "bench/runtime.sh",
        "bench/results",
        "docs/PERFORMANCE.md",
        "tests/public-wake-contract.md",
        "tests/public-wake-contract.sh",
        "tests/public-wake",
        "README.md",
        "docs/interface.md",
        "docs/channels.md",
        "docs/primitive-theory.md",
        "docs/decisions.md",
        "docs/design/03-synchronization.md",
        "docs/design/06-io-and-timers.md",
        "docs/design/05-cancellation.md",
        "docs/proof-strategy.md",
        "docs/design/13-runtime-contract.md",
        "tests/channel-opacity-contract.md"
      ],
      "overlap": "serialize",
      "order": 1,
      "overlapNote": "Shares Executor/Control/test/bench surfaces with P125 and S220; lands before them on those paths.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "focused contracts pin owner-lane/P217 routing, typed outcomes, cancellation settlement, no-lost-wake and close/drain behavior after wrapper changes",
        "B219 fixed-worker comparison shows measured reduction on identified parked/cancel/close and dispatch paths; p50/p99/p999 and limits recorded",
        "existing effect-naming/owner-lane/native handoff contracts remain green",
        "targeted profiling/callgrind, if run, is limited to selected public hot paths and records its limits"
      ],
      "commit": "runtime: reduce public wake and waiter wrapper overhead"
    },
    {
      "id": "P125",
      "title": "Queue-level atomic pinned lane prototype (#125)",
      "outcome": "The pinned lane's per-push/take mutex and shared-executor lock/broadcast path is replaced or bounded by a queue-level atomic protocol where the prototype proves safety: explicit owner/foreign admission, readiness/wake publication, Lean reference marking and ownership, stop/close/drop behavior, and memory-ordering assumptions are stated and tested; benchmarked against the current pinned lane and B219 shared-to-pinned/mailbox arms; if the prototype is not safe, a go/no-go record and retained evidence identify the rejected design.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/PinnedCell.lean",
        "c/pinned_cell.c",
        "lakefile.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/pinned-lane-contract.md",
        "tests/pinned-lane-contract.sh",
        "tests/pinned-lane",
        "docs/design/04-pinning.md",
        "docs/design/06-io-and-timers.md",
        "docs/proof-strategy.md",
        "tests/pinned-private-lane.md"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "Shares Executor/Control/test surfaces with W219 and lakefile registration; follows W219 on the shared runtime files.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "focused contracts pin owner/foreign push and take, readiness/wake, close/stop/drop and no-lost-wake behavior",
        "foreign admission and Lean object marking/ownership/order rules are stated and tested; unsafe paths are refused or recorded",
        "benchmark against current pinned lane and B219 shared-to-pinned/mailbox arms records p50/p99/p999 and limits",
        "existing executor/pinned-lane contracts remain green"
      ],
      "commit": "runtime: add queue-level atomic pinned lane protocol"
    },
    {
      "id": "S220",
      "title": "Direct-machine fast-path design and benchmark evaluation (#220)",
      "outcome": "A bounded design and benchmark evaluation determines whether compiled machine spawn/select/channel/timer operations can lower directly to the handoff/wake/sync primitives without per-op Task.Async/Join/outcome-cell/closure wrapper overhead; it specifies the candidate semantics, compares it against the equivalent EAsync/awaitable and current compiled/CPS path, and records go/no-go plus what part of #185/#188 would implement it; no new machine surface beyond the candidate.",
      "dependsOn": [
        "C218",
        "W219"
      ],
      "ownedPaths": [
        "docs/design/14-direct-machine-fast-path.md",
        "docs/PERFORMANCE.md",
        "LeanIn/Exe/PerfDispatch.lean",
        "bench/dispatch.sh",
        "bench/results",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/lane-benchmark-contract.md",
        "tests/lane-benchmark-contract.sh",
        "bench/PROTOCOL.md"
      ],
      "overlap": "serialize",
      "order": 3,
      "overlapNote": "Follows C218 and W219 and shares performance/benchmark surfaces with W219.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "candidate direct lowering, cancellation/loser-settlement and owner-lane semantics are specified",
        "focused benchmark/perfDispatch comparison against the wrapper path records limits and go/no-go",
        "recommendation names the follow-up in #185/#188 or the drop reason"
      ],
      "commit": "perf: evaluate a direct-machine fast path"
    },
    {
      "id": "B222",
      "title": "Fixed-worker 0.22 performance rerun and v0.21 baseline comparison (#222)",
      "outcome": "A quiet fixed worker of the B219 class records paired v0.21 base (0ec0edb) and 0.22 head 0.22 performance measurements in bench/results and docs/PERFORMANCE.md §14.9: handoff-dispatch, handoff-matrix, native-sync public/C-direct, machine-fastpath async/cps/direct and pinnedPrivateBench --measure, with a campaign sidecar naming commit/device/load/pinning/commands and explicit no-cross-machine-ratio limits; local guanyin rows remain marked local/indicative and no PMU/separate-host claim is made unless run.",
      "dependsOn": [],
      "ownedPaths": [
        "bench/results",
        "docs/PERFORMANCE.md"
      ],
      "overlap": "advisory",
      "order": 4,
      "overlapNote": "Benchmark records and performance docs only; shares docs/PERFORMANCE.md with earlier benchmark records under advisory overlap.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "same-worker paired base/head rows and a B219 0ec0edb fixed-worker reference comparison with explicit no-cross-machine-ratio limits",
        "records exist for W219 native-sync/handoff, S220 machine-fastpath, and P125 pinned-lane measurement",
        "campaign sidecar names worker, zone, shape, commit, load, pinning, commands and limits",
        "worker deleted after the campaign and no automated cadence added"
      ],
      "commit": "bench: record fixed-worker 0.22 performance rerun"
    },
    {
      "id": "M227",
      "title": "Direct-machine fast path implementation: ready select/channel/sync lowering and spawnAwait collapse (#227)",
      "outcome": "Compiled machines gain the narrowed direct fast path recommended by #220: ready-first select lowering, an in-step ready channel/mutex/semaphore path with direct continuation, and single-use spawn+join collapsed to the existing spawnAwait direct continuation; parked/cancellation paths keep the current wrapper fallback, CPS stays reference semantics, typed outcomes and loser settlement/owner-lane/no-lost-wake/abort/cleanup semantics are preserved, and perfDispatch machine-fastpath async/cps/direct measurements are recorded; no new public surface or scheduler/cancellation/route policy moves into native code.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Test/Control.lean",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/machine-await-contract.md",
        "tests/machine-inlining-contract.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/design/14-direct-machine-fast-path.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "docs/async-guide.md",
        "docs/interface.md",
        "docs/decisions.md"
      ],
      "overlap": "advisory",
      "order": 5,
      "overlapNote": "Shares performance docs only with B222 and compiler surfaces with no active item; parallel with B222.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "focused contracts pin ready-first select/channel/sync direct lowering and spawnAwait collapse with wrapped fallback for parked/cancellation paths",
        "typed outcomes, loser settlement, owner-lane/P217 routing, no-lost-wake, abort/scope cleanup and CPS reference parity remain green",
        "perfDispatch machine-fastpath async/cps/direct comparison recorded with limits; no fixed-worker claim unless run",
        "effect-naming, lane-integration, machine-await and census gates remain green"
      ],
      "commit": "machine: lower ready select/channel/sync fast paths"
    },
    {
      "id": "R228",
      "title": "C218 runtime-contract/model remediation (#228)",
      "outcome": "The C218 contract and Lean protocol model are repaired so they can serve as the cleanroom target: commitment and notification outcomes are separated and payloads remain identified across wakeFailed/refusal paths; owner admission/wake refusal, detached notices and re-park generations are modeled; the actual SPSC arm protocol and both directions of slot reuse/admission/destroy are specified; the I/O capability seam has identity-keyed submission/completion histories, cancellation and buffer-lifetime rules; ownership ledgers/lifetimes, callback/allocation negative guards, trace-level monotonicity/capacity/mutex/refusal claims, split trusted-base assumptions and the eight refinement obligations gain real propositions and a trace-refinement criterion. Regression witnesses and LL4 identity/order mutations pin the repaired gaps, and one capacity-one channel end-to-end slice plus a two-token cancel/close slice are recorded; native refinement remains explicitly undischarged.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/design/13-runtime-contract.md",
        "LeanIn/Model/RuntimeContract.lean",
        "tests/lower-layer-contract.md",
        "tests/lower-layer-contract.sh",
        "docs/primitive-theory.md",
        "docs/proof-strategy.md",
        "docs/decisions.md"
      ],
      "overlap": "advisory",
      "order": 6,
      "overlapNote": "Shares docs/decisions.md with M227 under advisory merge; contract/model/test paths are otherwise disjoint from running B222 and M227.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "regression witnesses for strict ownerless park, commit-then-strict-refusal, two wakeFailed cases, zero-reference retain, locked allocation and duplicate token completion",
        "commit/notification, owner admission/wake, arm protocol and slot reuse, ownership lifetime/credit, callback/allocation and I/O identity-history gaps repaired in contract/model",
        "LL4 extended with quantified transition properties, positive reachability of premises and identity/ordering mutations; LL1-LL5 and base checks green",
        "capacity-one channel two-receiver/owner-stop/close slice and two-token cancel/close slice recorded; trusted-base/obligation split and trace-refinement criterion recorded; native refinement obligations remain undischarged"
      ],
      "commit": "contract: repair runtime model and lower-layer obligations"
    }
  ]
}
```

# Roadmap: 0.26.0 echo profile follow-ups

The v0.25.0 CPU-time profile of the async echo put most remaining user-space cost above the native
seam: Lean heap/refcount/GC is still the largest bucket, with remaining lock/syscall and
scheduler/executor work next. This line starts three follow-ups from that profile: D254 makes
single-owner direct delivery usable on the ordinary `serveShared`/echo route and includes the bounded
#232 S2 pinned-body-await measurement; A255 reduces remaining per-suspension Lean
allocation/refcount/shared-marking cost; L256 reduces remaining lock/syscall and scheduler/executor
hot-path cost. All preserve observable semantics, owner-lane/stop/close/no-loss contracts and the
benchmark protocol; R248 is pulled in after L256 as a bounded triage/fix item for the native-registration
NR8-timeout/NR9/NR13/NR24-NR26 gate failures (#248), deciding fixture-versus-runtime expectations first;
#232 S2 is not a separate parallel implementation item.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "L256 needs a focused lock/executor contract pair and raw benchmark records",
      "changes": [
        {
          "item": "L256",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Io.lean",
            "c/netuv.c",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "docs/PERFORMANCE.md"
          ],
          "to": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Io.lean",
            "c/netuv.c",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "docs/PERFORMANCE.md",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "bench/results"
          ]
        }
      ]
    },
    {
      "revision": 3,
      "source": "#proposal",
      "reason": "D254 ordinary serveShared direct delivery makes two design-doc fallback passages stale; authorize correction and matching MD7 pins",
      "changes": [
        {
          "item": "D254",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/caller-multicarrier-serve-contract.md",
            "tests/caller-multicarrier-serve-contract.sh",
            "docs/PERFORMANCE.md",
            "docs/interface.md",
            "docs/async-guide.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/caller-multicarrier-serve-contract.md",
            "tests/caller-multicarrier-serve-contract.sh",
            "docs/PERFORMANCE.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md"
          ]
        }
      ]
    },
    {
      "revision": 4,
      "source": "#proposal",
      "reason": "D254 MD8/MD9 fixture lines change DC1 M3b totals; authorize census re-pin",
      "changes": [
        {
          "item": "D254",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/caller-multicarrier-serve-contract.md",
            "tests/caller-multicarrier-serve-contract.sh",
            "docs/PERFORMANCE.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/caller-multicarrier-serve-contract.md",
            "tests/caller-multicarrier-serve-contract.sh",
            "docs/PERFORMANCE.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 5,
      "source": "#proposal",
      "reason": "D254 census re-pin also changes DM6's hardcoded M3b census consistency pin",
      "changes": [
        {
          "item": "D254",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/caller-multicarrier-serve-contract.md",
            "tests/caller-multicarrier-serve-contract.sh",
            "docs/PERFORMANCE.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/caller-multicarrier-serve-contract.md",
            "tests/caller-multicarrier-serve-contract.sh",
            "docs/PERFORMANCE.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 6,
      "source": "#proposal",
      "reason": "A255 eligible-raw-effect helper emission makes design/compiled-machine docs stale; authorize docs and matching doc pins",
      "changes": [
        {
          "item": "A255",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "tests/echo-allocation-contract.md",
            "tests/echo-allocation-contract.sh",
            "docs/PERFORMANCE.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "tests/echo-allocation-contract.md",
            "tests/echo-allocation-contract.sh",
            "docs/PERFORMANCE.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md",
            "docs/async-guide.md",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 7,
      "source": "#proposal",
      "reason": "L256 integration with merged D254/A255 requires updating doc pins and Executor line-range links",
      "changes": [
        {
          "item": "L256",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Io.lean",
            "c/netuv.c",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "docs/PERFORMANCE.md",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "bench/results"
          ],
          "to": [
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Io.lean",
            "c/netuv.c",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "docs/PERFORMANCE.md",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "bench/results",
            "tests/echo-allocation-contract.md",
            "tests/echo-allocation-contract.sh",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "docs/design/02-sharing.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 8,
      "source": "#proposal",
      "reason": "P259 new public servePinned io row and accepted-pinned root-verb docs require doc/pin/census updates",
      "changes": [
        {
          "item": "P259",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/pinned-caller-owned-serve-contract.md",
            "tests/pinned-caller-owned-serve-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/pinned-caller-owned-serve-contract.md",
            "tests/pinned-caller-owned-serve-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/04-pinning.md",
            "docs/pinned-conn.md",
            "docs/decisions.md",
            "docs/design/06-io-and-timers.md"
          ],
          "basis": "boundary"
        }
      ]
    }
  ],
  "collector": "dag/0.26",
  "base": "b79cb0d482c651a50b30d4999c8f9fa90b429cb0",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "D254",
      "title": "Post-v0.25 echo profile: ordinary single-owner direct delivery and pinned-body-await measurement (#254)",
      "outcome": "The ordinary single-owner serveShared/echo route can use direct connection delivery without a separate public entry point, preserving the shared Conn/Async.Op.Interface contract, owner-lane/stop/close/abort/no-loss semantics and deterministic fallback for cross-thread or control events; callgrind and CPU-time profile deltas plus paired throughput evidence are recorded with limits and no timing threshold. As a bounded part, the compiled pinned-body-await / owner-origin-commit shape from #232 S2 is profiled; if material the lower-cost await is implemented through the same owner-lane/direct-delivery mechanism preserving #217/#224/#233 semantics, otherwise evidence is recorded and S2 remains deferred/closed.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Async.lean",
        "LeanIn/Exe/DefuncEcho.lean",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "tests/caller-multicarrier-serve-contract.md",
        "tests/caller-multicarrier-serve-contract.sh",
        "docs/PERFORMANCE.md",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/12-machine-spec.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh"
      ],
      "overlap": "advisory",
      "order": 1,
      "overlapNote": "Shared runtime and performance-doc surfaces with A255/L256 are integrated by the conductor; D254 owns the ordinary direct-delivery path and the #232 S2 measurement decision.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused contract pins ordinary single-owner route selection, direct delivery, fallback on cross-thread/control events and preserved owner/stop/close/no-loss semantics",
        "recorded callgrind instruction/lock counts and post-v0.25 CPU-time profile deltas on echo/H1 with raw records and stated limits; no timing threshold",
        "bounded pinned-body-await / owner-origin-commit measurement with a clear material/not-material disposition for #232 S2",
        "existing PR/MA/MB/LI/CMS/PA/SC/MD contracts remain green; no separate public API requirement"
      ],
      "commit": "runtime: extend single-owner direct delivery to ordinary serveShared route"
    },
    {
      "id": "A255",
      "title": "Post-v0.25 echo profile: reduce remaining per-suspension Lean allocation, refcount and shared-marking costs (#255)",
      "outcome": "An inclusive callgraph and allocation-site profile identifies the remaining per-operation Lean allocation/refcount/GC paths in the compiled async echo, and the avoidable per-suspension state/capture/closure, owner-local/shared-marking and temporary-object costs are measurably reduced without changing machine, awaitability, cancellation/abort or owner-lane contracts; before/after callgrind and allocation evidence plus paired throughput evidence are recorded with limits and no timing threshold.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Exe/DefuncEcho.lean",
        "tests/echo-allocation-contract.md",
        "tests/echo-allocation-contract.sh",
        "docs/PERFORMANCE.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/12-machine-spec.md",
        "docs/async-guide.md",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh"
      ],
      "overlap": "advisory",
      "order": 2,
      "overlapNote": "A255 owns the compiled async/task allocation path; shared Async/DefuncEcho/performance-doc surfaces with D254/L256 are integrated by the conductor.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "inclusive callgraph/allocation-site evidence on the v0.25.0 echo baseline and final tree, separating object-count reduction from allocator effects",
        "deterministic callgrind instruction/refcount/GC evidence and paired same-host throughput with limits; no timing threshold",
        "existing async/machine/owner-lane/stop/cancel and contract gates remain green; no observable semantic change"
      ],
      "commit": "perf: reduce remaining compiled async echo allocation and refcount cost"
    },
    {
      "id": "L256",
      "title": "Post-v0.25 echo profile: reduce remaining lock/syscall and scheduler/executor hot-path costs (#256)",
      "outcome": "Inclusive callchain profiling identifies the remaining lock/syscall and executor hot paths, and owner-thread direct/borrowed paths reduce per-event mutex, wake and scheduler work with explicit fallback for foreign completions and stop/close/control events; callgrind lock counts and post-v0.25 CPU-time profile deltas plus paired throughput are recorded with limits and no timing threshold, preserving no-lost-wake, owner-lane and pinned contracts.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Task/Sync.lean",
        "LeanIn/Runtime/Io.lean",
        "c/netuv.c",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "docs/PERFORMANCE.md",
        "tests/lock-executor-hotpath-contract.md",
        "tests/lock-executor-hotpath-contract.sh",
        "bench/results",
        "tests/echo-allocation-contract.md",
        "tests/echo-allocation-contract.sh",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "docs/design/02-sharing.md"
      ],
      "overlap": "advisory",
      "order": 3,
      "overlapNote": "L256 owns scheduler/executor and lock/waiter hot paths; shared Runtime/Io and performance-doc surfaces with D254/A255 are integrated by the conductor.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "inclusive callchain evidence for remaining mutex/syscall and executor symbols with raw records and limits",
        "focused contracts for owner-thread direct/borrowed paths and foreign/control-event fallback; existing owner-lane/stop/no-lost-wake/pinned contracts remain green",
        "callgrind pthread/uv lock counts and post-v0.25 CPU-time profile deltas with paired throughput limits; no timing threshold"
      ],
      "commit": "perf: reduce remaining echo lock and executor hot-path cost"
    },
    {
      "id": "R248",
      "title": "Native-registration gate triage and fix: NR8-timeout/NR9/NR13/NR24-NR26 on base 3be602b (#248)",
      "outcome": "The native-registration failures on base 3be602b are triaged to an explicit fixture-versus-runtime disposition: legacy/ticketed raw-registry symbol expectations and unbound-context semantics are repaired either in the test/fixture contract or in runtime behavior, with base/fixed evidence; the six failing selectors NR8-timeout, NR9, NR13, NR24, NR25 and NR26 pass under the corrected contract without weakening any real owner/publication or stop-refusal assertion.",
      "dependsOn": [
        "L256"
      ],
      "ownedPaths": [
        "tests/native-registration-contract.md",
        "tests/native-registration-contract.sh",
        "tests/native-registration-driver.c",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Runtime/Io.lean",
        "c/netuv.c"
      ],
      "overlap": "advisory",
      "order": 4,
      "overlapNote": "Queued after L256 because it shares Runtime/Io, netuv and controls surfaces; no separate native-registration feature work.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "base 3be602b and fixed-tree observations for the six failing selectors, with an explicit legacy-ticketed/unbound-context expectation decision",
        "focused native-registration contract scenarios pass after the repair; real owner/publication and stop-refusal assertions remain unchanged",
        "no unrelated runtime behavior change; docs state the settled expectation where relevant"
      ],
      "commit": "fix: reconcile native-registration expectations and unbound-context behavior"
    },
    {
      "id": "P259",
      "title": "Public pinned caller-owned serve entry for PinnedConn bodies (#259)",
      "outcome": "A public caller-owned serve entry accepts a listener on a caller-owned CarrierLoop with count?/announce/stop-safe drain and launches each accepted connection's supplied PinnedConn -> Pinned Unit body on the accepting worker's owner lane with pinned delivery installed, without blocking the accept loop on the body handle; typed refusals for non-owner/unregistered/stopped lanes and a matching executable contract/control; existing public APIs and serveShared/servePinned/servePinnedJoin/serveSingleOwner contracts remain unchanged.",
      "dependsOn": [
        "L256"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Test/Control.lean",
        "tests/pinned-caller-owned-serve-contract.md",
        "tests/pinned-caller-owned-serve-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/12-machine-spec.md",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/design/04-pinning.md",
        "docs/pinned-conn.md",
        "docs/decisions.md",
        "docs/design/06-io-and-timers.md"
      ],
      "overlap": "advisory",
      "order": 5,
      "overlapNote": "Queued after L256; shares Runtime/Basic and controls with L256/R248 and is integrated by the conductor. Existing serveShared/servePinned/servePinnedJoin/serveSingleOwner behavior is not replaced.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused contract proves caller-owned accept/count/announce/stop-safe drain, non-blocking per-accepted PinnedConn body launch on the accepting owner lane with pinned delivery, typed lane/registration/liveness refusals, and no accept-loop blocking",
        "existing pinned/caller-owned/serve/owner-lane/stop/no-loss contracts stay green",
        "docs update interface/async-guide/design pages with the exact public entry, non-awaiting launch, refusal and drain contract; awaitability/pin updates only as mechanically required"
      ],
      "commit": "runtime: add pinned caller-owned serve entry for PinnedConn bodies"
    }
  ]
}
```

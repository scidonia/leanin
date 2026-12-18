# Roadmap: 0.26.0 echo profile follow-ups

The v0.25.0 CPU-time profile of the async echo put most remaining user-space cost above the native
seam: Lean heap/refcount/GC is still the largest bucket, with remaining lock/syscall and
scheduler/executor work next. This line starts three follow-ups from that profile: D254 makes
single-owner direct delivery usable on the ordinary `serveShared`/echo route and includes the bounded
#232 S2 pinned-body-await measurement; A255 reduces remaining per-suspension Lean
allocation/refcount/shared-marking cost; L256 reduces remaining lock/syscall and scheduler/executor
hot-path cost. All preserve observable semantics, owner-lane/stop/close/no-loss contracts and the
benchmark protocol; #232 S2 is not a separate parallel implementation item.

```json
{
  "version": 2,
  "amendments": [],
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
        "docs/async-guide.md"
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
        "docs/PERFORMANCE.md"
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
        "docs/PERFORMANCE.md"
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
    }
  ]
}
```

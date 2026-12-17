# Roadmap: benchmark map and profiling baseline

Establish a repeatable performance map of the LeanIn runtime so that optimization work is driven by measured costs and profiles, with Node and Tokio as calibration rows rather than targets.

The runtime measurement item (B1) defines the record protocol and the LeanIn workload executable. The dependent-shaped workload item (B2) consumes that protocol and adds representative service shapes. The external calibration item (B3) supplies a compiled load client and a Tokio echo peer beside the existing Node echo, without blocking on the LeanIn harness. The baseline item (B4) consumes B1 and B2, uses B3 for calibration, runs the campaign on fixed cloud workers, and records the v0.20.0 performance map, profile summaries, and ranked optimization candidates.

Benchmarks are instruments: records are printed and compared, not asserted. Every recorded row names its commit, shape, load, and host metadata; paired comparisons come from one interleaved invocation; no cross-invocation ratio is claimed.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "B1 wiki stage found reader-facing benchmark discovery surfaces outside B1 owned paths; route AGENTS.md and docs/TODO.md to B4 beside README.md and docs/PERFORMANCE.md",
      "changes": [
        {
          "item": "B4",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "docs/PERFORMANCE.md",
            "README.md",
            "bench/results"
          ],
          "to": [
            "docs/PERFORMANCE.md",
            "README.md",
            "bench/results",
            "AGENTS.md",
            "docs/TODO.md"
          ]
        }
      ]
    },
    {
      "revision": 3,
      "source": "#proposal",
      "reason": "B2 wiki stage found bench/PROTOCOL.md and reader-facing benchmark surfaces need the workload record fields and both executables documented together in the baseline report",
      "changes": [
        {
          "item": "B4",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "docs/PERFORMANCE.md",
            "README.md",
            "bench/results",
            "AGENTS.md",
            "docs/TODO.md"
          ],
          "to": [
            "docs/PERFORMANCE.md",
            "README.md",
            "bench/results",
            "AGENTS.md",
            "docs/TODO.md",
            "bench/PROTOCOL.md"
          ],
          "basis": "boundary"
        }
      ]
    }
  ],
  "collector": "dag/bench",
  "base": "b9ec88b8493b9e88fd1b176dc33f65e44a869aac",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [
    {
      "id": "BENCH-RECORD",
      "name": "benchmark record protocol and machine-readable record fields",
      "owner": "B1",
      "surface": [
        "bench/PROTOCOL.md"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "B1",
      "title": "Runtime benchmark protocol and LeanIn profile executable",
      "outcome": "A LeanIn benchmark executable and driver measure the runtime's own shapes across async, cps and vm where applicable: task spawn/join, cross-worker wake delivery, channels and mailboxes, mutex and semaphore, timer scheduling, pinned-lane and owner-lane delivery, and cancellation/cleanup. Each record names the scenario, mode, cores, pinning, commit, kernel, CPU platform, host load, wall time and process CPU time, and the driver supports repeated runs and a machine-readable record stream documented in bench/PROTOCOL.md.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Exe/PerfBench.lean",
        "bench/runtime.sh",
        "bench/PROTOCOL.md",
        "lakefile.lean"
      ],
      "overlap": "serialize",
      "order": 1,
      "overlapNote": "lakefile.lean is shared with B2; B2 follows B1.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "nix develop -c lake build perfBench",
        "bench/runtime.sh produces the documented record fields and a calibration control",
        "every runtime scenario in the list is reachable from the executable",
        "a repeated invocation records stable scenario and host fields"
      ],
      "commit": "bench: add the runtime benchmark protocol and profile executable"
    },
    {
      "id": "B2",
      "title": "Dependent-shaped workload benchmarks",
      "outcome": "Representative service workloads are measurable on the same record protocol: a pinned-group serve loop draining under an explicit policy, a mailbox/loop request-reply exchange, and framed TCP request-response traffic. Each shape runs through public API entry points, reports its per-item cost and scaling inputs, and leaves protocol correctness to the existing contract fixtures rather than duplicating them.",
      "dependsOn": [
        "B1"
      ],
      "consumes": [
        "BENCH-RECORD"
      ],
      "ownedPaths": [
        "LeanIn/Exe/PerfWorkloads.lean",
        "bench/workloads.sh",
        "lakefile.lean"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "lakefile.lean is shared with B1; B2 follows B1.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "nix develop -c lake build perfWorkloads",
        "bench/workloads.sh emits BENCH-RECORD rows for all three shapes",
        "pinned serve shape observes accepted, served and refused counts",
        "mailbox and TCP shapes expose scaling knobs without changing existing contract fixtures"
      ],
      "commit": "bench: add dependent-shaped workload measurements"
    },
    {
      "id": "B3",
      "title": "Compiled load client and Tokio echo calibration",
      "outcome": "The echo benchmark can run LeanIn async/cps/vm beside Node 24 and Tokio 1.54.2 on identical wire behavior with one compiled load client, and can report client-ceiling and server-peer pairs from the same interleaved invocation. The existing Python client path remains available for comparison, and the harness accepts an explicit server host for a separate load-generator worker.",
      "dependsOn": [],
      "ownedPaths": [
        "bench/run.sh",
        "bench/echo-client.py",
        "bench/echo-client.rs",
        "bench/echo-client",
        "bench/echo-lean",
        "bench/echo-node.js",
        "bench/echo-tokio/Cargo.toml",
        "bench/echo-tokio/Cargo.lock",
        "bench/echo-tokio/src/main.rs"
      ],
      "overlap": "serialize",
      "order": 3,
      "overlapNote": "bench/run.sh is the shared echo driver; B3 owns its peer and client extension.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "cargo build --release --manifest-path bench/echo-tokio/Cargo.toml",
        "nix develop -c bash bench/run.sh records paired LeanIn, Node and Tokio sessions",
        "the compiled client is used by both server peers and a client-ceiling control is recorded",
        "an explicit --server-host path works for a separate load-generator worker"
      ],
      "commit": "bench: add compiled echo client and Tokio calibration peer"
    },
    {
      "id": "B4",
      "title": "Cloud-isolated profiling campaign and v0.20.0 baseline report",
      "outcome": "The runtime, dependent-shape and echo suites are run on fixed cloud workers with recorded machine shape, zone, CPU platform, kernel, load and commit; CPU profiles identify the dominant costs in the slow CPS echo, spawn/join, waiter/sync and network paths; and docs/PERFORMANCE.md records the resulting performance map, profile summaries, and ranked optimization candidates with their evidence and limits.",
      "dependsOn": [
        "B1",
        "B2",
        "B3"
      ],
      "consumes": [
        "BENCH-RECORD"
      ],
      "ownedPaths": [
        "docs/PERFORMANCE.md",
        "README.md",
        "bench/results",
        "AGENTS.md",
        "docs/TODO.md",
        "bench/PROTOCOL.md"
      ],
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "runtime and workload records from a fixed cloud worker include shape, zone, CPU platform, load and commit",
        "paired echo calibration rows cover LeanIn async/cps/vm, Node and Tokio",
        "perf profile summaries name the dominant costs for the slow paths",
        "docs/PERFORMANCE.md records the rows, profile evidence, limits and ranked optimization candidates"
      ],
      "commit": "bench: record the v0.20.0 performance map and profile findings"
    }
  ]
}
```

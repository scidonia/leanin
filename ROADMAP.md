# Roadmap: 0.31.0 generic pollable fd / IoSource primitive

This collector carries only the generic pollable-fd / IoSource work requested for driver/FUSE shapes (#308). FUSE-specific protocol, passthrough and SCM_RIGHTS behavior stays in the external adapter/C shim. Sc-http-lean residual asks (#302 and mailbox/stream-job follow-ups) and Sealean/formal work remain outside this roadmap.

```json
{
  "version": 2,
  "collector": "dag/0.31",
  "base": "7f0d949e606ffdcc73017806e45c2486c7030a29",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "items": [
    {
      "id": "P308",
      "issue": 308,
      "title": "Generic pollable fd / IoSource registration on the carrier loop",
      "outcome": "Add a generic carrier-loop fd source abstraction for arbitrary Linux descriptors: carrier-loop readiness/poll registration with explicit ownership/adopt/borrow and close, one-shot nonblocking read/write over ByteArray (vectored writev only if it falls out naturally), cancellation/withdraw, and an optional raw-fd/ioctl escape hatch, with no FUSE/device-protocol knowledge. Preserve existing socket/pipe/process/signal behavior; include focused contracts, docs and pins.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/IoSource.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "c/netuv.c",
        "lakefile.lean",
        "tests/pollable-fd-contract.md",
        "tests/pollable-fd-contract.sh",
        "tests/pollable-fd-contract.lean",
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
        "tests/echo-allocation-contract.md",
        "tests/echo-allocation-contract.sh",
        "tests/lower-layer-contract.md",
        "tests/lower-layer-contract.sh",
        "tests/lane-integration-contract.md",
        "tests/lane-integration-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/transport.md",
        "docs/design/00-glossary.md",
        "docs/design/06-io-and-timers.md",
        "docs/design/13-runtime-contract.md",
        "docs/decisions.md",
        "AGENTS.md",
        "README.md"
      ],
      "order": 1,
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "pollable fd readiness/read/write/close/cancel contracts, including borrow/adopt ownership, stop/deadline/cancel settlement and fd lifetime",
        "existing socket/pipe/process/signal and owner-lane contracts stay green; no FUSE protocol knowledge in LeanIn",
        "build, focused contracts, axiom/census/doc/SCOPE/EL8 pins green; docs state exact limits and API"
      ],
      "commit": "runtime: add generic pollable fd and IoSource primitive"
    }
  ]
}
```

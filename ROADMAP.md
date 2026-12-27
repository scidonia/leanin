# Roadmap: 0.34.2 IoSource cross-carrier wake patch

Patch collector for #332: an `IoSource` registered on carrier loop A whose wait/read/write/close is submitted from carrier B must wake carrier A even when A is parked on the executor's condition variable; native async-handle wake alone is insufficient under `Runtime.runCarriers`.

```json
{
  "version": 2,
  "collector": "dag/0.34.2",
  "base": "8fd028ee28d00368e40c2fcfad1c31258f4ef099",
  "merge": "merge",
  "delivery": "pr",
  "ci": "advisory",
  "gate": "nix develop -c lake build LeanIn controls",
  "items": [
    {
      "id": "P332",
      "issue": 332,
      "title": "Wake the owning carrier when IoSource submits across carriers",
      "profile": "Standard",
      "workflow": "build-first",
      "order": 1,
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Net.lean",
        "c/netuv.c",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/pollable-fd-contract.md",
        "tests/pollable-fd-contract.sh",
        "tests/pollable-fd-contract.lean",
        "tests/iowake-multicarrier-contract.md",
        "tests/iowake-multicarrier-contract.sh",
        "tests/iowake-multicarrier-contract.lean",
        "tests/lock-executor-hotpath-contract.md",
        "tests/lock-executor-hotpath-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "tests/event-loop-seam-contract.md",
        "tests/event-loop-seam-contract.sh",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "tests/pinned-owner-lane-contract.md",
        "tests/pinned-owner-lane-contract.sh",
        "docs/design/06-io-and-timers.md",
        "docs/interface.md",
        "docs/decisions.md",
        "AGENTS.md",
        "README.md"
      ],
      "outcome": "Make IoSource submissions from a foreign carrier wake the owning carrier loop through the targeted owner-wake path (native wake plus installed executor owner wake, as appropriate), covering wait/read/write/close and withdrawal/cancel paths while preserving same-owner behavior and existing ownership/close/withdrawal semantics; no public API/awaitability change.",
      "contract": "A source registered on carrier loop A with wait/read/write submitted from carrier B under Runtime.runCarriers (p>=2) must wake and settle carrier A without hang/timeout; base-red/fix-green and same-owner controls; existing PF1-PF10 and related contracts remain green.",
      "evidence": [
        "multi-carrier p>=2 IoSource cross-carrier wake/read/write regression with base-red/fix-green and owner-pinned control",
        "build LeanIn controls and affected pin/PF contracts green; docs limits updated"
      ],
      "commit": "runtime: wake owner carrier for cross-carrier IoSource submissions"
    }
  ]
}
```

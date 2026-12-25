# Roadmap: 0.34.1 Pinned.spawn first-step owner placement

Patch collector for issue #325: `Pinned.spawn` must start the child's first step on the connection's owner pinned lane so a multi-carrier work-stealing sibling cannot fire it under the wrong lane identity and silently kill the child.

```json
{
  "version": 2,
  "collector": "dag/0.34.1",
  "base": "64046b2c",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "P325",
      "title": "Pinned.spawn owner-originated first step and multi-carrier regression",
      "issue": 325,
      "outcome": "Make Pinned.spawn place the child's first step explicitly on the connection owner's pinned lane instead of relying on ctx.resume, preserving the existing PinnedTask/Pinned API and owner semantics. If the owner route refuses or the child would fire off-owner, fail loudly through the Pinned error channel rather than leaving a silently dead child. Add a multi-carrier p>=2 sibling-work-stealing regression covering group-served PinnedConn and connectPinned/Pinned.start child spawns.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [],
      "order": 1,
      "overlap": "advisory",
      "overlapNote": "Patch lane for #325; conductor accepts reviewed bytes and final gate.",
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "tests/pinned-spawn-first-step-contract.md",
        "tests/pinned-spawn-first-step-contract.sh",
        "tests/pinned-spawn-first-step-contract.lean",
        "tests/pinned-conn-contract.md",
        "tests/pinned-conn-contract.sh",
        "tests/pinned-owner-lane-contract.md",
        "tests/pinned-owner-lane-contract.sh",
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
        "docs/design/04-pinning.md",
        "docs/pinned-conn.md",
        "docs/interface.md",
        "docs/decisions.md",
        "AGENTS.md",
        "README.md"
      ],
      "evidence": [
        "multi-carrier p>=2 sibling-work-stealing regression: child first step/body runs on connection owner worker; no dead handle",
        "owner-originated push refusal/off-owner path fails loudly through Pinned error channel",
        "existing pinned/connected-stream/owner-lane contracts remain green",
        "focused build and affected pin gates green; no public API change"
      ],
      "commit": "runtime: start Pinned.spawn children on the owner pinned lane"
    }
  ]
}
```

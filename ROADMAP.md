# Roadmap: 0.23.0 pinned send and machine-effects scope

Base: `v0.22.1` (`cc6a4c3987580e1473dd51e3fe70974e92933d1b`) with #233 fixed.

This release line has two items:

1. **#232** - add the machine-awaitable pinned send surface (`PinnedConn.sendAsync` / `sendAllAsync`) and, if bounded, lower-cost compiled pinned-body awaits. This is the downstream h2-serve-4 residual from sc-http-lean W14: the long-lived event-loop machine still pays compiled pinned-body await costs and the Pinned-only send bridge (`PinnedConn.send`/`sendAll` are Pinned-monad only). The first slice is the public send surface, contracts and paired writer-bridge measurement; the owner-origin commit fast path is a second slice only if it stays local and does not pre-empt the #185/#188 substrate decision.
2. **#185** - scope-pin the remaining M4 machine-effects work (socket ownership as machine effects). This is a scope/contract decision first: decide what #185 owns versus #188's machine-entry substrate, especially parked/pinned waiter descriptors and lower-cost awaited delivery, before broad implementation.

Deferred: #188 (deep machine-entry substrate) stays `later` pending the #185 scope decision; #213 (separate-host benchmark limits) and #60 (Windows native path) stay `later`.

The release changes public contracts through #232's new API and awaitability rows, so this is a minor `0.23.0` line, not a `0.22.x` patch.

```json
{
  "version": 2,
  "collector": "dag/0.23",
  "base": "cc6a4c3987580e1473dd51e3fe70974e92933d1b",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "P232",
      "title": "Machine-awaitable pinned send and lower-cost compiled pinned-body awaits (h2-serve-4 residual)",
      "outcome": "#232 lands the machine-awaitable PinnedConn.sendAsync/sendAllAsync surface with settled error and empty-write semantics, owner-lane/stop/abort/typed-outcome contracts, awaitability/docs updates, and paired W14 writer-bridge/h2-serve-4 evidence; any owner-origin commit fast path remains bounded to existing compiled pinned-body await semantics and preserves #217/#233 behavior. Existing PinnedConn.send/sendAll signatures remain unchanged.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Test/Control.lean",
        "tests/pinned-recv-contract.md",
        "tests/pinned-recv-contract.sh",
        "tests/machine-await-contract.md",
        "tests/machine-await-contract.sh",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/pinned-conn.md",
        "docs/design/04-pinning.md",
        "docs/design/06-io-and-timers.md",
        "docs/design/12-machine-spec.md",
        "docs/decisions.md",
        "README.md",
        "AGENTS.md"
      ],
      "overlap": "serialize",
      "order": 1,
      "overlapNote": "Public pinned send contract and runtime awaited-route surfaces; serialize with the #185 scope decision on shared docs/design/12-machine-spec.md and docs/decisions.md.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "sendAsync/sendAllAsync public contracts cover typed errors, closed connection, cancellation/abort, owner-lane settlement and empty/vectored writes; existing send/sendAll behavior unchanged",
        "PS/PR/MA and owner-lane regression scenarios stay green, including the #233 serveShared CMS2 regression",
        "paired downstream h2-serve-4 and writer-bridge comparison recorded with commit/device/load/limits; no hidden retry/coalescing",
        "if the owner-origin commit fast path is attempted, owner provenance is verified and off-owner fallback preserves #217 behavior"
      ],
      "commit": "runtime: add machine-awaitable pinned send"
    },
    {
      "id": "S185",
      "title": "M4: spawn and select as machine effects (reopen the async workplan's compiled-surface target)",
      "outcome": "The remaining M4 scope is pinned in the machine-effects contract: socket ownership as machine effects is stated explicitly, and the boundary between #185 and #188 (especially parked/pinned waiter descriptors and lower-cost awaited delivery) is recorded with acceptance criteria and non-goals before broad implementation starts.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "docs/async-guide.md",
        "docs/interface.md",
        "docs/decisions.md"
      ],
      "overlap": "advisory",
      "order": 2,
      "overlapNote": "Scope decision only; shares docs/design/12-machine-spec.md and docs/decisions.md with P232, so verify no contradictory lowering claims.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "the remaining #185 socket-effects scope, ownership, acceptance criteria and non-goals are stated in the design record",
        "the #185 versus #188 boundary for parked/pinned waiter descriptors and lower-cost pinned-body awaits is recorded, with #232 S2/S3 implications",
        "no contradictory public contract or lowering claim remains between machine spec, compiled-machines guide, async guide, interface and decisions"
      ],
      "commit": "docs: pin M4 socket-effects scope and #188 boundary"
    }
  ]
}
```

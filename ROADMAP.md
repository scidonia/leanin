# Roadmap: 0.24.0 benchmark limits and next performance work

Base: `v0.23.0` (`60324d8bd10a4fc0bfa0fd84263dd098b84b6a16`). Accepted items merge into
`dag/0.24` and are pushed to `release/0.24.0` for the draft release pull request.

The 0.24.0 line opens with the benchmark-coverage limit from #213: a true VPC-internal separate-host echo run on two dedicated benchmark workers. Software-only perfstat and the IAP-tunnel separate-host run already landed in the 0.22 line; this item supplies the direct-network capacity-grade number and records the worker/firewall setup and limits. #238 adds the controlled no-loss UDP receive needed by a QUIC-style owner-lane carrier: existing recvFrom stays unchanged; a per-call controlled receive on Udp.Client/Udp.PinnedClient with maxSize/optional deadline/stop, typed outcomes and hard no-loss semantics, plus the owner-lane composition contract. #232 (the pinned-send/awaited-route residual) will be added when sc-http-lean's W14 paired measurement unblocks its remaining S2/residual disposition; the scope may grow further as downstream measurements and the independent C218 contract work produce items.

```json
{
  "version": 2,
  "collector": "dag/0.24",
  "base": "60324d8bd10a4fc0bfa0fd84263dd098b84b6a16",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "B213G",
      "title": "True VPC-internal separate-host echo benchmark (#213)",
      "outcome": "A true separate-host echo run is recorded on two dedicated benchmark workers over the VPC internal network, using a benchmark-specific worker boot/firewall configuration (or equivalent narrow ingress) and a source-restricted GCE rule that is deleted after the run. Raw streams, campaign sidecar and docs/PERFORMANCE.md record topology, commit, devices, load, commands, pinning and limits; the run separates server and load-generator hosts and does not reuse the IAP-loopback tunnel. Historical B213/B219/B222/B230/B213F records remain unchanged; no cross-machine ratio is claimed.",
      "dependsOn": [],
      "ownedPaths": [
        "bench/results",
        "docs/PERFORMANCE.md",
        "bench/dispatch.sh",
        "bench/runtime.sh",
        "bench/PROTOCOL.md",
        "LeanIn/Exe/PerfDispatch.lean",
        "README.md",
        "AGENTS.md"
      ],
      "overlap": "serialize",
      "order": 1,
      "overlapNote": "Benchmark records/docs and dispatch surfaces shared with earlier benchmark items; sole item in the current 0.24.0 draft scope.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "separate-host two-worker echo recorded with internal VPC networking (not loopback/IAP tunnel), topology, commit, devices, load and limits",
        "temporary source-restricted GCE ingress rule and benchmark worker host firewall setup are documented with their cleanup verified",
        "existing historical benchmark records remain unchanged and no cross-machine ratio is claimed"
      ],
      "commit": "bench: record true VPC-internal separate-host echo"
    },
    {
      "id": "U238",
      "title": "Cancelable no-loss UDP receive and owner-lane composition (#238)",
      "outcome": "Udp.Client and owner-pinned Udp.PinnedClient gain a per-call controlled receive with maxSize plus optional deadline on an explicit Runtime.Clock (including HarnessClock) and optional stop, in both monadic and machine-awaitable forms. Existing recvFrom stays unchanged. Typed outcomes separate data, closed, deadline, cancelled/stop and I/O failure while preserving all RecvFrom fields (payload, source, datagramSize, truncated). Stop/deadline end only the wait: the socket remains open and usable, no datagram is consumed or dropped, and a concurrently arriving datagram is delivered to this call or preserved for the next receive. One receive is admitted at a time; a second concurrent receive is refused (.busy or equivalent); close wakes a parked receive with the closed outcome and leaves no waiter. The native withdrawable/readiness receive versus internal retained reader/slot design is chosen before implementation with its formal-impact note (if slot-based, upper-layer no-loss/ownership obligations over the existing lower-layer seam; if native, the lower-layer contract/model is updated first). Owner-lane composition is documented and tested: parked receive plus sendTo from the owner lane plus timer/command wakeups stay on the owner lane with foreign-lane refusal preserved. No public ReadSlot/dictionary API; ECN/local destination metadata, buffer-reuse receive (#178), batched send, and QUIC-specific APIs stay out of scope.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Net/Udp.lean",
        "LeanIn/Runtime/Io.lean",
        "c/netuv.c",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Test/Control.lean",
        "tests/udp-contract.md",
        "tests/udp-contract.sh",
        "docs/transport.md",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/12-machine-spec.md",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "README.md",
        "AGENTS.md"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "UDP runtime/native and contract/doc surfaces; B213G benchmark surfaces are disjoint. #232 remains contingent on downstream measurement.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "UDP contract scenarios under HarnessClock: timer/deadline wins with no datagram pending; sendTo from timer handler while wait is abandoned; datagram arriving after stop delivered next receive; close wakes parked receive; second concurrent receive refused; owner-lane delivery and foreign-lane refusal unchanged; at most one bounded live-clock case",
        "typed data/closed/deadline/cancelled/io outcomes preserve RecvFrom fields; no hidden retry and no busy poll; existing recvFrom unchanged",
        "awaitability table and docs/transport.md/async-guide/interface/machine-spec record the new row and outcomes; CIG4/DM6/census pins updated with provenance; formal-impact note records native-vs-slot design choice",
        "no public reader-slot/dictionary; ECN/local metadata, #178, batched send and QUIC API out of scope"
      ],
      "commit": "udp: add controlled no-loss receive for owner-lane carriers"
    }
  ]
}
```

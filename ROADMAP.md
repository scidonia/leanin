# Roadmap: 0.24.0 benchmark limits and next performance work

Base: `v0.23.0` (`60324d8bd10a4fc0bfa0fd84263dd098b84b6a16`). Accepted items merge into
`dag/0.24` and are pushed to `release/0.24.0` for the draft release pull request.

The 0.24.0 line opens with the one remaining benchmark-coverage limit from #213: a true VPC-internal
separate-host echo run on two dedicated benchmark workers. Software-only perfstat and the IAP-tunnel
separate-host run already landed in the 0.22 line; this item supplies the direct-network capacity-grade
number and records the worker/firewall setup and limits. #232 (the pinned-send/awaited-route residual) will
be added when sc-http-lean's W14 paired measurement unblocks its remaining S2/residual disposition; the
scope may grow further as downstream measurements and the independent C218 contract work produce items.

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
    }
  ]
}
```

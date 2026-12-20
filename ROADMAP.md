# Roadmap: 0.28.0 next release

Initial scope is the next unblocked native-verification/conformance slices: sync_core semaphore/mutex/waiter (#266), lane-handoff SPSC (#268), pinned-cell owner/foreign queue (#270), Lean runtime ABI/GC boundary (#271) and event-loop/libuv capability seam (#272). Each item owns a new model module, focused contract/test files and a standalone design page; the conductor owns shared RuntimeContract imports, README/AGENTS indexes and pinned document/test hashes. The v0.27.x patch lane develops downstream-native-loader and multi-worker scaling work (#279/#280).

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#user",
      "reason": "W283 needs Async.lean ready-select arm handling and MD7 awaitability pins",
      "changes": [
        {
          "item": "W283",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/owner-lane-arms-contract.md",
            "tests/owner-lane-arms-contract.sh",
            "tests/owner-lane-arms-contract.lean",
            "docs/async-guide.md",
            "docs/interface.md",
            "docs/design/06-io-and-timers.md",
            "docs/design/12-machine-spec.md",
            "docs/design/13-runtime-contract.md",
            "docs/decisions.md",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "AGENTS.md",
            "README.md"
          ],
          "to": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Async.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/owner-lane-arms-contract.md",
            "tests/owner-lane-arms-contract.sh",
            "tests/owner-lane-arms-contract.lean",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "docs/async-guide.md",
            "docs/interface.md",
            "docs/design/06-io-and-timers.md",
            "docs/design/12-machine-spec.md",
            "docs/design/13-runtime-contract.md",
            "docs/decisions.md",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "AGENTS.md",
            "README.md"
          ]
        }
      ]
    },
    {
      "revision": 3,
      "source": "#user",
      "reason": "F284 needs MD7 awaitability table count/hash update",
      "changes": [
        {
          "item": "F284",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Net/Transport.lean",
            "LeanIn/Net/BufWriter.lean",
            "LeanIn/Net/BufReader.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Pipe.lean",
            "LeanIn/Net/SelfStdio.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/connected-stream-finish-contract.md",
            "tests/connected-stream-finish-contract.sh",
            "tests/connected-stream-finish-contract.lean",
            "tests/stream-contract.md",
            "tests/stream-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/transport.md",
            "docs/design/06-io-and-timers.md",
            "docs/design/13-runtime-contract.md",
            "docs/decisions.md",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "AGENTS.md",
            "README.md"
          ],
          "to": [
            "LeanIn/Net/Transport.lean",
            "LeanIn/Net/BufWriter.lean",
            "LeanIn/Net/BufReader.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Pipe.lean",
            "LeanIn/Net/SelfStdio.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/connected-stream-finish-contract.md",
            "tests/connected-stream-finish-contract.sh",
            "tests/connected-stream-finish-contract.lean",
            "tests/stream-contract.md",
            "tests/stream-contract.sh",
            "tests/machine-direct-connection-contract.md",
            "tests/machine-direct-connection-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/transport.md",
            "docs/design/06-io-and-timers.md",
            "docs/design/13-runtime-contract.md",
            "docs/decisions.md",
            "tests/compiled-item-guard-contract.md",
            "tests/compiled-item-guard-contract.sh",
            "tests/direct-machine-fast-path-contract.md",
            "tests/direct-machine-fast-path-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "AGENTS.md",
            "README.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 4,
      "source": "#user",
      "reason": "A271 wiki found shared index omissions for new design chapter 19; authorize intro/README/glossary updates",
      "changes": [
        {
          "item": "A271",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Model/RuntimeBoundary.lean",
            "tests/runtime-boundary-contract.md",
            "tests/runtime-boundary-contract.sh",
            "docs/design/19-runtime-boundary.md"
          ],
          "to": [
            "LeanIn/Model/RuntimeBoundary.lean",
            "tests/runtime-boundary-contract.md",
            "tests/runtime-boundary-contract.sh",
            "docs/design/19-runtime-boundary.md",
            "docs/introduction.md",
            "README.md",
            "docs/design/00-glossary.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 5,
      "source": "#user",
      "reason": "P270 conductor integration: SCOPE pin/allowlist and shared design index/contract doc updates",
      "changes": [
        {
          "item": "P270",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Model/PinnedCellCore.lean",
            "c/pinned_cell.c",
            "tests/pinned-cell-core-refinement-contract.md",
            "tests/pinned-cell-core-refinement-contract.sh",
            "tests/pinned-cell-core-refinement-driver.c",
            "docs/design/18-pinned-cell-refinement.md"
          ],
          "to": [
            "LeanIn/Model/PinnedCellCore.lean",
            "c/pinned_cell.c",
            "tests/pinned-cell-core-refinement-contract.md",
            "tests/pinned-cell-core-refinement-contract.sh",
            "tests/pinned-cell-core-refinement-driver.c",
            "docs/design/18-pinned-cell-refinement.md",
            "tests/lock-executor-hotpath-contract.md",
            "tests/lock-executor-hotpath-contract.sh",
            "README.md",
            "docs/introduction.md",
            "docs/design/00-glossary.md",
            "AGENTS.md",
            "docs/design/13-runtime-contract.md",
            "docs/proof-strategy.md",
            "docs/decisions.md",
            "docs/interface.md",
            "docs/design/04-pinning.md"
          ],
          "basis": "boundary"
        }
      ]
    }
  ],
  "collector": "dag/0.28",
  "base": "f6d09dae536d347972850f9231f586212bb702a4",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "items": [
    {
      "id": "S266",
      "title": "sync_core semaphore, mutex and waiter: concrete refinement and C trace conformance (#266)",
      "outcome": "Extend the P264/C265 concrete model and test-only C trace-conformance route to sync_core semaphore, mutex and waiter under explicit single-mutex/platform assumptions, with kernel-checked refinement/mutation proofs and bounded differential C traces; limits remain explicit and no C-source or weak-memory claim is made.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/RuntimeContract.lean",
        "c/sync_core.c",
        "tests/lower-layer-contract.md",
        "tests/lower-layer-contract.sh",
        "tests/sync-core-channel-trace-contract.md",
        "tests/sync-core-channel-trace-contract.sh",
        "tests/sync-core-channel-trace-driver.c",
        "tests/sync-core-semaphore-waiter-trace-contract.md",
        "tests/sync-core-semaphore-waiter-trace-contract.sh",
        "tests/sync-core-semaphore-waiter-trace-driver.c",
        "docs/design/13-runtime-contract.md",
        "docs/proof-strategy.md",
        "docs/primitive-theory.md",
        "docs/decisions.md",
        "docs/design/00-glossary.md",
        "docs/interface.md",
        "docs/design/03-synchronization.md",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 1,
      "overlapNote": "Formal/conformance slice; independent of the v0.27.x patch runtime work. Conductor integrates docs and pins.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "concrete Lean state/transition models and kernel-checked refinement/mutation controls for semaphore/mutex/waiter helpers under explicit assumptions",
        "C trace driver and bounded differential traces over the real sync_core exports, separated from the Lean concrete model",
        "lake build, LL1-LL6, CCT/contract checks, axiom audit with allowed axioms only and no sorry; docs/evidence state concrete-model and empirical limits"
      ],
      "commit": "model: extend sync_core concrete refinement and trace conformance to semaphore, mutex and waiter"
    },
    {
      "id": "L268",
      "title": "Lane-handoff SPSC arm/doorbell core: concrete refinement and C conformance (#268)",
      "outcome": "Define a pure-Lean concrete state/transition model for the lane-handoff SPSC arm/doorbell core under explicit single-thread/ordered-atomic assumptions, prove concrete obligations/mutations, and provide test-only C trace conformance over the real exports; no C-source, weak-memory or linearizability claim is added.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/LaneHandoffSpsc.lean",
        "c/lane_handoff_spsc.c",
        "c/lane_handoff_common.c",
        "tests/spsc-core-refinement-contract.md",
        "tests/spsc-core-refinement-contract.sh",
        "tests/spsc-core-refinement-driver.c",
        "docs/design/17-spsc-refinement.md"
      ],
      "overlap": "advisory",
      "order": 2,
      "overlapNote": "Unique model/test/design paths; conductor owns shared imports, README/AGENTS and pinned doc/test hashes.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "pure-Lean concrete model with kernel-checked refinement/mutation controls for SPSC arm/doorbell and ownership transitions",
        "bounded test-only C trace conformance over real lane_handoff_spsc exports with explicit ordered-atomic assumptions and limits",
        "lake build, LL1-LL6/contract controls, axiom audit with allowed axioms only and no sorry; standalone design page records assumptions/limits and conductor-owned index updates are reported"
      ],
      "commit": "model: add lane-handoff SPSC concrete refinement and C conformance"
    },
    {
      "id": "P270",
      "title": "Pinned-cell owner and foreign queue core: concrete refinement and C conformance (#270)",
      "outcome": "Define a pure-Lean concrete state/transition model for the pinned-cell owner/foreign queue handoff and ownership rules under explicit platform assumptions, with mutation/refinement proofs and bounded test-only C trace conformance over pinned_cell exports; no C-source or weak-memory claim is added.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/PinnedCellCore.lean",
        "c/pinned_cell.c",
        "tests/pinned-cell-core-refinement-contract.md",
        "tests/pinned-cell-core-refinement-contract.sh",
        "tests/pinned-cell-core-refinement-driver.c",
        "docs/design/18-pinned-cell-refinement.md",
        "tests/lock-executor-hotpath-contract.md",
        "tests/lock-executor-hotpath-contract.sh",
        "README.md",
        "docs/introduction.md",
        "docs/design/00-glossary.md",
        "AGENTS.md",
        "docs/design/13-runtime-contract.md",
        "docs/proof-strategy.md",
        "docs/decisions.md",
        "docs/interface.md",
        "docs/design/04-pinning.md"
      ],
      "overlap": "advisory",
      "order": 3,
      "overlapNote": "Unique model/test/design paths; conductor owns shared imports/docs/pins.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "pure-Lean concrete owner/foreign queue state model and kernel-checked refinement/mutation controls",
        "bounded differential C trace conformance over real pinned_cell exports with explicit assumptions/limits",
        "lake build, LL/contract controls, axiom audit with allowed axioms only and no sorry; standalone design page records scope/limits and conductor-owned index updates are reported"
      ],
      "commit": "model: add pinned-cell concrete refinement and C conformance"
    },
    {
      "id": "A271",
      "title": "Lean runtime ABI, GC/refcount, mark-MT and external-class boundary (#271)",
      "outcome": "Formalize a bounded concrete/contract model for the Lean runtime ABI, GC/refcount, mark-MT and external-class boundary and validate it with focused controls/assumption register, without claiming native/C or FFI implementation proof.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/RuntimeBoundary.lean",
        "tests/runtime-boundary-contract.md",
        "tests/runtime-boundary-contract.sh",
        "docs/design/19-runtime-boundary.md",
        "docs/introduction.md",
        "README.md",
        "docs/design/00-glossary.md"
      ],
      "overlap": "advisory",
      "order": 4,
      "overlapNote": "Unique model/test/design paths; conductor owns shared imports/docs/pins.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "bounded Lean model/contract for ownership/refcount/mark-MT/external-class boundary and named assumptions",
        "focused positive/negative controls including mutation controls and explicit unverified-native/FFI limits",
        "lake build, LL/contract controls, axiom audit with allowed axioms only and no sorry; standalone design page records assumptions/scope and conductor-owned index updates are reported"
      ],
      "commit": "model: formalize Lean runtime ABI and GC boundary assumptions"
    },
    {
      "id": "V272",
      "title": "Event-loop/libuv capability seam: mechanized assumptions and conformance (#272)",
      "outcome": "Mechanize the event-loop/libuv capability seam as a Lean spec/contract with explicit named platform assumptions and focused conformance controls, or a bounded decision note if an own-backend replacement is required; no libuv/OS proof claim.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/EventLoopSeam.lean",
        "tests/event-loop-seam-contract.md",
        "tests/event-loop-seam-contract.sh",
        "docs/design/20-event-loop-seam.md"
      ],
      "overlap": "advisory",
      "order": 5,
      "overlapNote": "Unique model/test/design paths; conductor owns shared imports/docs/pins.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "Lean capability-seam spec/model and named assumption register for loop/timer/IO callback/wake behavior",
        "focused conformance controls and a bounded own-backend/replace decision with explicit limits",
        "lake build, LL/contract controls, axiom audit with allowed axioms only and no sorry; standalone design page records scope/limits and conductor-owned index updates are reported"
      ],
      "commit": "model: mechanize event-loop capability seam assumptions"
    },
    {
      "id": "W283",
      "title": "Owner-lane wait-any-of arms over UDP receive, timer and control mailbox (#283)",
      "outcome": "Extend the owner-lane select surface so an owner actor can wait on an already-submitted retained UDP receive, a timer and a control/data mailbox wake with first-ready typed outcomes, preserving an already-completed datagram across a losing arm and never cancelling an accepted native read per command; include focused no-loss/owner-lane/close contracts and docs, with no public lossless-cancelable receive promise.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Async.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/owner-lane-arms-contract.md",
        "tests/owner-lane-arms-contract.sh",
        "tests/owner-lane-arms-contract.lean",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "docs/async-guide.md",
        "docs/interface.md",
        "docs/design/06-io-and-timers.md",
        "docs/design/12-machine-spec.md",
        "docs/design/13-runtime-contract.md",
        "docs/decisions.md",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 6,
      "overlapNote": "Runtime select/UDP owner-lane work; shares docs and awaitability pins with other tracks; conductor integrates shared docs/pins.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "owner-lane arms contract scenarios: datagram/timer/control wait-any-of, losing-arm no-loss, close/stop/cancel settlement, no stop-token cancel per command, owner-lane refusal",
        "existing recvFromWith?/Udp.PinnedClient and select contracts stay green; no new lossless-cancelable receive promise",
        "lake build, focused contract, axiom/census/doc pin checks green; docs state exact limits and public surface"
      ],
      "commit": "runtime: add owner-lane wait-any-of arms for UDP receive, timer and control mailbox"
    },
    {
      "id": "F284",
      "title": "ConnectedStream/BufferedWriter directional finish (write half-close) capability (#284)",
      "outcome": "Expose an optional idempotent finish/shutdownWrite capability on the ConnectedStream (and matching pinned stream) seam and a BufferedWriter finish path that drains, flushes and half-closes the write side while keeping the read side usable; keep close as full release, type unsupported/terminated refusals, document carrier semantics (TCP/TLS/QUIC/pipes/process), and add focused half-close contracts without changing existing stream/close behavior.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Net/Transport.lean",
        "LeanIn/Net/BufWriter.lean",
        "LeanIn/Net/BufReader.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Net/Pipe.lean",
        "LeanIn/Net/SelfStdio.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/connected-stream-finish-contract.md",
        "tests/connected-stream-finish-contract.sh",
        "tests/connected-stream-finish-contract.lean",
        "tests/stream-contract.md",
        "tests/stream-contract.sh",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/transport.md",
        "docs/design/06-io-and-timers.md",
        "docs/design/13-runtime-contract.md",
        "docs/decisions.md",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 7,
      "overlapNote": "Stream/net seam and docs; shares awaitability/pin files with other tracks; conductor integrates shared docs/pins.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused half-close contract: finish drains/flushes/write-half-closes and read side remains usable, idempotent repeat, finish-then-close, unsupported/terminated typed refusal, no hidden full close, existing stream/BufWriter contracts green",
        "TCP and pinned TCP/UDP/pipe carrier implementations and docs identify finish support honestly; QUIC-facing directional views can use the seam without adding QUIC-specific APIs",
        "lake build, focused contract, census/doc pin checks green; docs state limits and exact finish vs close semantics"
      ],
      "commit": "net: add directional finish capability to ConnectedStream and BufferedWriter"
    }
  ]
}
```

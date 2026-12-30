# Roadmap: Unix-domain socket peer credentials and long-lived pinned serve

Collector for the Unix-domain follow-up on v0.36.0: add fail-closed `SO_PEERCRED` peer credentials for filesystem-path Unix sockets (#337), a listener-generic long-lived pinned serve route sharing the IP and Unix lifecycle (#338 A2), and the Unix connection-abstraction decision for downstream HTTP client carriers (#338 A3). U1 and U2 serialize on the shared `LeanIn.Net.Unix`/`LeanIn.Runtime.Net` surface and its documentation and pin tests; U3 records the client-side design decision in a new design note without runtime changes. U4 (#339) fixes the independent `PipeTest` compile blocker so the pipe contract can run, and U5 (#340) resolves the formal-impact `file_core`/`np_file_*` seam after U1's formal-impact map update; U2 and U5 touch disjoint paths and may run in parallel once U1 lands.

```json
{
  "version": 2,
  "collector": "dag/unix-sockets",
  "base": "02b5feb520ee03e2a33eef7cb38591c84be6e70a",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build LeanIn controls",
  "interfaces": [],
  "settlements": [],
  "items": [
    {
      "id": "U1",
      "issue": 337,
      "title": "Unix peer credentials with fail-closed SO_PEERCRED accessor",
      "profile": "Assurance",
      "workflow": "build-first",
      "order": 1,
      "dependsOn": [],
      "overlap": "serialize",
      "overlapNote": "Shares LeanIn/Net/Unix.lean, LeanIn/Runtime/Net.lean, documentation and awaitability/census pin files with U2; both extend the Unix public surface and docs/interface table, so they land in order 1 then 2 rather than reconciling the same modules and pins concurrently.",
      "ownedPaths": [
        "LeanIn/Net/Unix.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "c/netuv.c",
        "tests/unix-peer-credentials-contract.md",
        "tests/unix-peer-credentials-contract.sh",
        "tests/unix-peer-credentials-contract.lean",
        "tests/chosen-worker-placement-contract.md",
        "tests/chosen-worker-placement-contract.sh",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "tests/rehomed-serve-contract.md",
        "tests/rehomed-serve-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "tests/effect-naming-contract.md",
        "tests/effect-naming-contract.sh",
        "tests/formal-impact-contract.md",
        "tests/formal-impact-contract.sh",
        "docs/interface.md",
        "docs/pinned-conn.md",
        "docs/transport.md",
        "docs/decisions.md",
        "docs/design/04-pinning.md",
        "docs/design/06-io-and-timers.md",
        "docs/proof-strategy.md",
        "docs/primitive-theory.md",
        "AGENTS.md",
        "README.md"
      ],
      "outcome": "LeanIn.Net.Unix exposes PeerCredentials (uid, gid, pid; immutable value, pid diagnostic only) and a fail-closed PeerCredentialsError (.unsupported on non-Linux/unsupported; .unavailable cause on closed, non-Unix-socket or getsockopt failure), with a generic Conn accessor and an owner-lane PinnedConn wrapper. The connected socket's SO_PEERCRED is read through the runtime's private handle/native shim; no raw FD, FFI handle or default/zero identity is exposed, shared Listener/Conn types are unchanged, and non-Linux/unsupported or unavailable paths never fabricate credentials.",
      "contract": "tests/unix-peer-credentials-contract.{md,sh,lean}: real local AF_UNIX success returns the connecting process uid/gid/pid checked against the fixture's own identity; fail-closed non-Unix/closed/non-Unix-socket returns typed .unsupported/.unavailable with no fallback; public access boundary exposes only PeerCredentials and no raw FD; owner-lane PinnedConn wrapper preserves the typed error and refuses foreign callers while preserving existing Unix listener/connector/pinned contracts.",
      "evidence": [
        "focused unix-peer-credentials-contract scenarios with base-absence/new-surface or red evidence and fix-green controls",
        "nix develop -c lake build LeanIn controls and affected Unix/pin/doc checks green; raw-registry control if the shim registry path is touched",
        "updated awaitability, census and documentation pins with recorded provenance"
      ],
      "commit": "runtime: add fail-closed Unix peer credentials accessor"
    },
    {
      "id": "U2",
      "issue": 338,
      "title": "Listener-generic long-lived pinned serve route for Unix listeners",
      "profile": "Standard",
      "workflow": "build-first",
      "order": 2,
      "dependsOn": [],
      "overlap": "serialize",
      "overlapNote": "Shares LeanIn/Net/Unix.lean, LeanIn/Runtime/Net.lean, documentation and awaitability/census pin files with U1; both extend the Unix public surface and docs/interface table, so they land in order 1 then 2 rather than reconciling the same modules and pins concurrently.",
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Net/Unix.lean",
        "tests/unix-long-lived-serve-contract.md",
        "tests/unix-long-lived-serve-contract.sh",
        "tests/unix-long-lived-serve-contract.lean",
        "tests/chosen-worker-placement-contract.md",
        "tests/chosen-worker-placement-contract.sh",
        "tests/compiled-item-guard-contract.md",
        "tests/compiled-item-guard-contract.sh",
        "tests/direct-machine-fast-path-contract.md",
        "tests/direct-machine-fast-path-contract.sh",
        "tests/machine-direct-connection-contract.md",
        "tests/machine-direct-connection-contract.sh",
        "tests/rehomed-serve-contract.md",
        "tests/rehomed-serve-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "tests/effect-naming-contract.md",
        "tests/effect-naming-contract.sh",
        "docs/interface.md",
        "docs/pinned-conn.md",
        "docs/transport.md",
        "docs/decisions.md",
        "docs/design/04-pinning.md",
        "docs/design/06-io-and-timers.md",
        "AGENTS.md",
        "README.md"
      ],
      "outcome": "A listener-generic long-lived pinned serve entry accepts connections on the calling owner carrier loop, announces the bound path and route, supports count? = none or a bound n, runs each accepted PinnedConn body on the accepting lane with existing stop/drain/close-once semantics, and lets IP and Unix listeners share one loop shape without fabricating an IP address for a path listener. Existing fixed-n Unix.servePinned and Runtime.servePinned contracts remain unchanged; the route shape decision is recorded in docs/decisions.md.",
      "contract": "tests/unix-long-lived-serve-contract.{md,sh,lean}: accepts on the owner carrier loop and delivers each body on that lane; connection closes on body return and body failure; listener close unlinks the bound path only when it still resolves to the bind's recorded identity; stop/failure path drains accepted bodies and closes the listener exactly once; existing IP servePinned and fixed-n Unix.servePinned scenarios remain green.",
      "evidence": [
        "focused unix-long-lived-serve-contract scenarios with base-absence/new-surface or red evidence and fix-green controls",
        "nix develop -c lake build LeanIn controls and affected IP/Unix serve and pin/doc checks green",
        "updated awaitability, census and documentation pins with recorded provenance"
      ],
      "commit": "runtime: add listener-generic long-lived pinned serve route"
    },
    {
      "id": "U3",
      "issue": 338,
      "title": "Unix connection abstraction decision for HTTP client carriers",
      "profile": "Focused",
      "workflow": "build-first",
      "order": 3,
      "dependsOn": [],
      "overlap": "advisory",
      "overlapNote": "Owns only a new docs/notes design record and shares no source or pin path with U1/U2; the note records the client abstraction decision without runtime code changes.",
      "ownedPaths": [
        "docs/notes/LeanIn_Unix_Connection_Abstraction.md"
      ],
      "outcome": "A reviewed design note records the Unix connection abstraction decision for downstream HTTP client carriers: whether transport-leanin abstracts a minimal connection capability over Runtime.PinnedConn or LeanIn factors a generic PinnedClient core with thin TCP/Unix constructors; rejects a near-duplicate Unix.PinnedClient clone; and states the contract obligations and follow-up owners. No runtime API changes in this item.",
      "contract": "Focused documentation check: the design note states the chosen option, compares the alternatives from #338 A3, records the no-duplicate constraint and the exact behavior-contract obligations (preserve existing Tcp.PinnedClient contract plus Unix connect/recv/send/close over a temporary path), and names downstream consumers; no runtime source or test behavior changes.",
      "evidence": [
        "reviewed docs/notes/LeanIn_Unix_Connection_Abstraction.md with option comparison, decision and follow-up contract obligations",
        "focused documentation/links check only; no runtime build or behavior change claimed"
      ],
      "commit": "docs: record Unix connection abstraction decision"
    },
    {
      "id": "U4",
      "issue": 339,
      "title": "Fix PipeTest snapshot syntax so pipe contract runs",
      "profile": "Focused",
      "workflow": "build-first",
      "order": 4,
      "dependsOn": [],
      "overlap": "advisory",
      "overlapNote": "Owns only LeanIn/Exe/PipeTest.lean and tests/pipe.sh/tests/pipe.md; shares no path with U1/U2/U5.",
      "ownedPaths": [
        "LeanIn/Exe/PipeTest.lean",
        "tests/pipe.sh",
        "tests/pipe.md"
      ],
      "outcome": "LeanIn/Exe/PipeTest.lean compiles at v0.36.0, nix develop -c lake build pipeTest succeeds, and tests/pipe.sh selectors C1, C8 and C9 run to their assertions instead of failing setup from a missing executable. The existing pipe-pair contract semantics remain unchanged.",
      "evidence": [
        "nix develop -c lake build pipeTest succeeds",
        "nix develop -c bash tests/pipe.sh C1, C8 and C9 exit 0 with their expected scenario records; nearby pipe selectors remain green",
        "focused diff inspection confirms only the PipeTest syntax correction and any required pipe contract documentation/license surface change"
      ],
      "commit": "net: fix PipeTest loop-hunt snapshot syntax"
    },
    {
      "id": "U5",
      "issue": 340,
      "title": "Register file_core/np_file_* seam in formal-impact coverage",
      "profile": "Standard",
      "workflow": "build-first",
      "order": 5,
      "dependsOn": [
        "U1"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares tests/formal-impact-contract.md and tests/formal-impact-contract.sh plus proof-strategy/primitive-theory documentation with U1; U1's np_uv_ctx_peer_credentials registry row and counts must land first, while U2 owns only serving/Unix/docs-interface paths and remains disjoint.",
      "ownedPaths": [
        "tests/formal-impact-contract.md",
        "tests/formal-impact-contract.sh",
        "docs/proof-strategy.md",
        "docs/primitive-theory.md"
      ],
      "outcome": "The formal-impact coverage map and primitive registry account for the existing file_core/np_file_* seam (leanin-core/c/file_core.c and leanin-core/LeanInCore/Native/FileCore.lean) using a documented map/registry treatment and supporting evidence, without hiding unrelated primitives; tests/formal-impact-contract.sh FI1 and FI2 pass on the current tree, and the formal-impact documentation states the updated surface/path/primitive counts and scope.",
      "contract": "tests/formal-impact-contract.sh FI1 and FI2: the coverage map and registry include the file_core seam or its explicit accepted disposition, every production native export and Lean extern resolves exactly once, FI1/FI2 return exit 0 on the current tree, and nearby fixture controls (including unregistered C export and Lean extern negatives) still reject their mutations.",
      "evidence": [
        "tests/formal-impact-contract.sh FI1 exit 0 and FI2 exit 0 on the current tree",
        "formal-impact map/registry and proof-strategy/primitive-theory counts match the updated seam inventory",
        "existing positive/negative fixture controls remain green and base observation records the previously missing seam"
      ],
      "commit": "tests: account for file_core seam in formal-impact coverage"
    }
  ]
}
```

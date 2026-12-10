# Roadmap: 0.11.0 removals and runtime backlog

0.11.0 removes the remaining HTTP server surface and TLS from LeanIn and lands the open
runtime, contract, and model work that is still scheduled. The thread-per-core track is
already closed and landed in 0.10.0; Windows is out of scope.

```json
{
 "version": 2,
 "collector": "dag/leanin-0.11",
 "base": "2279576d5d414360b5c4737f5b5999e71b31fc33",
 "merge": "merge",
 "delivery": "branch",
 "ci": "advisory",
 "gate": "nix develop -c lake build",
 "items": [
  {
   "id": "R0H",
   "title": "Remove the HTTP server surface",
   "outcome": "LeanIn no longer provides an HTTP server or handler layer; no tracked import or lake target reaches LeanIn.Http, and the non-HTTP runtime witnesses still run.",
   "dependsOn": [],
   "ownedPaths": [
    "LeanIn/Http.lean",
    "LeanIn/Http/",
    "LeanIn/Net.lean",
    "LeanIn/Test/Control.lean",
    "LeanIn/Test/HandlerContract.lean",
    "LeanIn/Exe/Controls.lean",
    "LeanIn.lean",
    "LeanIn/Async.lean",
    "LeanIn/Runtime/Net.lean",
    "lakefile.lean",
    "README.md",
    "AGENTS.md",
    "docs/interface.md",
    "docs/decisions.md",
    "docs/transport.md",
    "docs/PLAN.md",
    "docs/TODO.md",
    "docs/async-workplan.md",
    "docs/notes/",
    "tests/",
    "bench/",
    ".github/workflows/",
    "LeanIn/Exe/CompatProbe.lean",
    "LeanIn/Exe/DispatchBench.lean",
    "LeanIn/Exe/H1Bench.lean",
    "LeanIn/Exe/H1Target.lean",
    "LeanIn/Exe/Hello.lean",
    "LeanIn/Exe/Server.lean",
    "LeanIn/Exe/StdBench.lean",
    "LeanIn/Exe/StdEcho.lean",
    "LeanIn/Exe/StreamEcho.lean"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Net.lean, Test/Control, README, docs, tests and CI with R0T; R0H lands first.",
   "order": 10,
   "profile": "Standard",
   "workflow": "build-first",
   "branch": "wi/http-removal",
   "evidence": [
    "no tracked import or lake target reaches LeanIn.Http",
    "default lake build plus the surviving contract/model checks"
   ],
   "commit": "net: remove the HTTP server surface"
  },
  {
   "id": "R0T",
   "title": "Remove TLS from LeanIn",
   "outcome": "LeanIn no longer provides TLS; no tracked import or lake target reaches LeanIn.Net.Tls, and the TCP/pinned transport evidence still runs.",
   "dependsOn": [],
   "ownedPaths": [
    "LeanIn/Net/Tls.lean",
    "LeanIn/Exe/TlsClient.lean",
    "LeanIn/Net.lean",
    "LeanIn/Net/Error.lean",
    "LeanIn/Test/TransportContract.lean",
    "lakefile.lean",
    "lake-manifest.json",
    "flake.nix",
    "examples/handler-package/lake-manifest.json",
    "tests/tls-client-contract.md",
    "tests/tls-client-contract.sh",
    "tests/tls-fixture.py",
    "tests/tls-fixture.sh",
    "tests/multi-chunk-read-contract.md",
    "tests/multi-chunk-read-contract.sh",
    "tests/transport-acceptance.md",
    "tests/transport-acceptance.sh",
    "tests/tcp-claim-contract.md",
    ".github/workflows/ci.yml",
    "docs/interface.md",
    "docs/decisions.md",
    "docs/transport.md",
    "docs/nats-client-transport-requirements.md",
    "docs/nats-transport-plan.md",
    "README.md"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Net.lean, README, docs, tests, CI and lakefile with R0H; R0T lands after R0H.",
   "order": 20,
   "profile": "Standard",
   "workflow": "build-first",
   "branch": "wi/tls-removal",
   "evidence": [
    "no tracked import or lake target reaches LeanIn.Net.Tls",
    "TCP/pinned contract scripts and default lake build"
   ],
   "commit": "net: remove TLS from the runtime"
  },
  {
   "id": "C2",
   "title": "Wake Pinned.sleep through the owner path",
   "outcome": "A Pinned.sleep timer completion wakes the owner through a wakeable owner path rather than a park that can be missed.",
   "dependsOn": [
    "R0H",
    "R0T"
   ],
   "ownedPaths": [
    "LeanIn/Runtime/Io.lean",
    "LeanIn/Runtime/Net.lean"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Runtime/Io and Runtime/Net with C1/C5/F4.",
   "order": 40,
   "profile": "Standard",
   "workflow": "build-first",
   "evidence": [
    "a deterministic sleep-completion scenario, red before the fix"
   ],
   "commit": "runtime: wake Pinned.sleep through the owner path"
  },
  {
   "id": "C5",
   "title": "Cross-carrier cancellation",
   "outcome": "cancelShared is a defined cross-carrier surface (or explicitly narrowed with a documented boundary), with the owner-only default unchanged.",
   "dependsOn": [],
   "ownedPaths": [
    "LeanIn/Task/Basic.lean",
    "LeanIn/Task/Sync.lean",
    "LeanIn/Runtime/Net.lean",
    "LeanIn/Net/Tcp.lean"
   ],
   "overlap": "serialize",
   "overlapNote": "Independent of the removals; shares Runtime/Net with R0H (declared shared surface) and Test/Control with the other runtime items.",
   "order": 50,
   "profile": "Assurance",
   "workflow": "build-first",
   "evidence": [
    "the cross-carrier cancel contract red/green",
    "the existing owner-only controls unchanged"
   ],
   "commit": "runtime: define cross-carrier cancellation"
  },
  {
   "id": "D1",
   "title": "Record the allowed-axiom policy",
   "outcome": "AGENTS.md states the allowed-axiom policy and the proof-audit expectations.",
   "dependsOn": [
    "R0H"
   ],
   "ownedPaths": [
    "AGENTS.md"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares AGENTS.md with R0H.",
   "order": 60,
   "profile": "Focused",
   "workflow": "build-first",
   "evidence": [
    "a read-through of AGENTS.md confirming it names the policy (no check existed when D1 landed; the audit check landed later at LeanIn/Test/axiom-audit.sh)"
   ],
   "commit": "docs: record the allowed-axiom policy"
  },
  {
   "id": "M1",
   "title": "CM and test completeness batch",
   "outcome": "The C20 transition table and the #91/#92/#94/#89 contract gaps are closed with the model/test evidence they name.",
   "dependsOn": [
    "R0H",
    "C5"
   ],
   "ownedPaths": [
    "LeanIn/Model/",
    "LeanIn/Test/Control.lean",
    "tests/"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Test/Control and tests with the runtime items.",
   "order": 70,
   "profile": "Standard",
   "workflow": "build-first",
   "evidence": [
    "the named contract scenarios and model checks reach their Then"
   ],
   "commit": "model: close the CM and test completeness gaps"
  },
  {
   "id": "F1",
   "title": "Registry and finalizer surfaces",
   "outcome": "#87 and #86 land: registered-handle/Registry access for drain and public registration of a plain-Task finalizer for a race.",
   "dependsOn": [
    "C5"
   ],
   "ownedPaths": [
    "LeanIn/Task/Registry.lean",
    "LeanIn/Task/Basic.lean"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Task and Registry with C5/C1.",
   "order": 80,
   "profile": "Standard",
   "workflow": "build-first",
   "evidence": [
    "the registered-handle and finalizer scenarios"
   ],
   "commit": "task: add the registry and finalizer surfaces"
  },
  {
   "id": "F2",
   "title": "Clock probe and standalone contract gates",
   "outcome": "#83 and #82 land: the harness-clock probe refuses over cancelled schedule-wheel timers, and the standalone runtime contracts are gated, with PC1, RV1–RV6, PA1 and PA10 excluded.",
   "dependsOn": [
    "C2",
    "M1",
    "C5"
   ],
   "ownedPaths": [
    "LeanIn/Runtime/Clock.lean",
    "LeanIn/Test/Control.lean",
    "tests/"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Test/Control and Clock with C2/M1.",
   "order": 90,
   "profile": "Standard",
   "workflow": "build-first",
   "evidence": [
    "the clock-probe refusal, and the standalone contract gate: nix develop -c bash tests/transport-acceptance.sh STANDALONE; it excludes PC1, RV1–RV6, PA1 and PA10 — the RV caller signature is tracked in issue #110 — with every reason recorded in tests/transport-acceptance.md"
   ],
   "commit": "test: gate the standalone runtime contracts"
  },
  {
   "id": "F3",
   "title": "Std.Async driver and runFresh ownership",
   "outcome": "#81 and #78 land: a Std.Async driver for the compiled machine, and runFresh keeps the client loop on the caller when carriers are active.",
   "dependsOn": [
    "C2"
   ],
   "ownedPaths": [
    "LeanIn/Async.lean",
    "LeanIn/Runtime/Basic.lean"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Async and Runtime/Basic with the runtime items.",
   "order": 100,
   "profile": "Standard",
   "workflow": "build-first",
   "evidence": [
    "the driver scenario and the runFresh caller-loop scenario"
   ],
   "commit": "async: add the driver and caller-owned runFresh"
  },
  {
   "id": "F4",
   "title": "Off-carrier submit and native registration",
   "outcome": "#73 and #72 land: off-carrier submit-and-await for independent IO callers, and NR10/NR12 no longer setup-blocked by the owner binding.",
   "dependsOn": [
    "C2",
    "C5"
   ],
   "ownedPaths": [
    "LeanIn/Runtime/Io.lean",
    "c/netuv.c"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Runtime/Io with C2 and the shim with other native work.",
   "order": 110,
   "profile": "Standard",
   "workflow": "build-first",
   "evidence": [
    "the off-carrier submit scenario and the NR10/NR12 controls"
   ],
   "commit": "runtime: off-carrier submit and native registration"
  },
  {
   "id": "F5",
   "title": "Group-listener lifetime on a raw-exit carrier",
   "outcome": "#65 lands: a group listener's lifetime is defined when a carrier exits on a raw exception.",
   "dependsOn": [],
   "ownedPaths": [
    "LeanIn/Runtime/Net.lean"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Runtime/Net with C1/C5.",
   "order": 120,
   "profile": "Standard",
   "workflow": "build-first",
   "evidence": [
    "a raw-exit carrier scenario for the group listener"
   ],
   "commit": "runtime: define group-listener lifetime on carrier exit"
  },
  {
   "id": "D2",
   "outcome": "The last stale axiom-count comment at LeanIn/Theory/Bridge.lean:59 says the operation contracts, matching the file's own inventory and the D1 policy.",
   "dependsOn": [],
   "profile": "Focused",
   "workflow": "build-first",
   "ownedPaths": [
    "LeanIn/Theory/Bridge.lean"
   ],
   "evidence": [
    "a read-through of the corrected comment against the file's declaration inventory; no build"
   ],
   "commit": "proofs: correct the Bridge axiom-count comment",
   "order": 130
  },
  {
   "id": "F6",
   "outcome": "Confirm and, if required, make a cancelled Pinned.sleep invoke the retirement action returned by Clock.scheduleCancel; otherwise document the deliberate discard. Public behavior only if the contract says the timer must retire.",
   "ownedPaths": [
    "LeanIn/Runtime/Net.lean",
    "LeanIn/Runtime/Io.lean",
    "tests/"
   ],
   "dependsOn": [
    "C2"
   ],
   "order": 130,
   "workflow": "build-first",
   "evidence": [
    "a public Pinned.sleep cancellation scenario on the fake clock, or a documented discard decision with the clock contract anchors"
   ],
   "commit": "runtime: settle the Pinned.sleep cancel retirement",
   "profile": "Standard"
  }
 ]
}
```

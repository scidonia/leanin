# Roadmap: 0.10 runtime and pinned-transport release

0.10 is the explicit breaking release in which LeanIn becomes the runtime and transport package. It keeps the
executor, scheduler, TCP, the owner-loop pinned accepted/outbound handles, the mailbox and one-shot primitives,
and the cancellation/finalizer semantics. The HTTP server and TLS leave LeanIn; the HTTP engine and NATS own
their protocol layers, TLS, and certificate policy.

The collector is `dag/leanin-remaining`. Items land on it; the final pull request is #97. The 0.9.x line keeps
the old HTTP/TLS surfaces for existing users.

## 0.10 work

| Item | Outcome | Depends on | Branch |
|---|---|---|---|

The merged items P1, P2, N1, P3, P4, C1, X1, M1 and M2 are history on the collector. P3's original
"HTTP API unchanged" clause is superseded by the 0.10 removal; R0 removes that surface. The P3 item remains
as the record of the runtime primitives it landed.

A conservative P5 implementation lands first; the fast path follows in 0.10.x with no API change. The client
handle is owner-only: it is not `Shared`, and foreign cancel/close/timeout are deferred to 0.11.

## Deferred to 0.11 or downstream

- C2 cross-carrier cancellation (`Pinned.cancelShared`) - #68.
- C3 carrier owner records behind a real atomic - #103; the M1 model is landed, the implementation is not.
- R1 off-carrier submit-and-await - #73.
- F1 native-registration fixture binding - #72.
- S1 service handler affinity - #77; S2 caller-owned serve loop - #79.
- HTTP server/client and TLS migration: sc-http-lean#76; NATS: nats-lean#99.
- C1 follow-ups: #86-#94, #96; AGENTS allowed-axiom policy: #102.
- HTTP/TLS removal issues: #98, #99; accepted PinnedConn: #100; mailbox: #101.

## Evidence and trusted base

The cancellation and lifetime models are landed; no `sorry`. Model theorem axiom checks stay within the
`propext`/`Quot.sound` ceiling, with the bridge/primitive assumptions recorded in the proof documents. The
transport contracts drive the public boundary; the 0.10 gate is `nix develop -c lake build`, and the final
release runs the full suite and the model checks.

## Plan of record

```json
{
  "version": 2,
  "collector": "dag/leanin-remaining",
  "base": "origin/main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [
    {
      "id": "PINNED",
      "name": "the owner-only pinned lane, the two push verbs, and the worker index in the step context",
      "owner": "P2",
      "surface": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Io.lean"
      ]
    },
    {
      "id": "NATIVE1",
      "name": "opaque native context handles and ticketed raw-operation registrations",
      "owner": "N1",
      "surface": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean"
      ]
    },
    {
      "id": "CANCELLATION",
      "name": "typed cancellation: exactly-once settlement, the delivered error, and whether a cancelled body runs its finalizers",
      "owner": "C1",
      "surface": [
        "LeanIn/Task/Basic.lean",
        "LeanIn/Runtime/Net.lean"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P1",
      "title": "Remove the unused executor and carrier state",
      "outcome": "The executor and carrier bookkeeping carries no unreachable spare lanes and no per-drive duplicate reads, and the existing scenarios and the queue-scaling check pass unchanged.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Io.lean"
      ],
      "overlap": "serialize",
      "order": 1,
      "overlapNote": "Executor and loop bookkeeping shared with P2, N1, P3 and P4",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/pinned-removals",
      "evidence": [
        "tests/executor-contract.sh SC1-SC27",
        "tests/per-carrier-loop-contract.sh SC28-SC35",
        "tests/per-loop-listener-contract.sh PL1-PL4",
        "tests/queue-scaling.sh"
      ],
      "commit": "runtime: remove the unused executor and carrier state"
    },
    {
      "id": "P2",
      "title": "Owner-only pinned lane",
      "outcome": "A pinned push made by the owning carrier's loop callback takes only the owner's lane, and a foreign delivery takes the lane, readiness bit and broadcast; the delivery route selects the verb from the caller's identity against the connection's recorded worker, and the owner index travels in the step context.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Multi.lean",
        "tests/pinned-lane-contract.md",
        "tests/pinned-lane-contract.sh"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "Executor and loop bookkeeping shared with P1, N1, P3 and P4",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/pinned-lane",
      "evidence": [
        "tests/pinned-lane-contract.sh PL1-PL2: an owner-made push takes no readiness bit and wakes nobody; a timer-delivered foreign push wakes the owner",
        "tests/per-carrier-loop-contract.sh SC28-SC35",
        "tests/per-loop-listener-contract.sh PL1-PL3 and C4",
        "tests/executor-contract.sh SC24",
        "tests/transport-acceptance.sh"
      ],
      "commit": "runtime: make owner-made pinned pushes wake-free"
    },
    {
      "id": "N1",
      "title": "Lifetime-safe native contexts and ticketed raw registrations",
      "outcome": "Nonzero UInt64 context handles are opaque, monotone IDs and are never reused; every handle-taking export resolves and holds a live reference before touching context memory, so a stale ID cannot wake or mutate a later context. Off-owner free returns 0 before sealing and leaves owner retry possible; owner teardown excludes new users and waits for active uses to retire before releasing storage. Context 0 remains restartable, with an epoch fence preventing old work from reaching a restarted loop. Raw keys are injective; a unique ticket follows each registration through submission, pending reads/writes, queued results, timeout, cancellation and rollback. Only the matching ticket may claim or withdraw a registration; stale A cannot claim, erase, or consume B's replacement, and a successful read claim captures its payload in the same owner-side operation.",
      "dependsOn": [
        "P2"
      ],
      "consumes": [
        "PINNED"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Test/Control.lean",
        "tests/stale-wake-free-contract.md",
        "tests/stale-wake-free-contract.sh",
        "tests/stale-wake-free-driver.c",
        "tests/native-registration-contract.md",
        "tests/native-registration-contract.sh",
        "tests/native-registration-driver.c"
      ],
      "overlap": "serialize",
      "order": 3,
      "overlapNote": "Lean raw-registration state is shared with P2 and P3; c/netuv.c and the registry are shared with P4",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/native-safety",
      "evidence": [
        "tests/stale-wake-free-contract.sh SW1: stale A after completed free cannot wake same-slot successor B; same-run fresh-token control",
        "tests/native-registration-contract.sh NR1: stale completion A cannot claim or consume same-key replacement B; B receives its own payload once",
        "NETUV_RAW_CHECK=1 nix develop -c lake exe controls --raw-registry",
        "nix develop -c lake build LeanIn.Exe.Controls"
      ],
      "commit": "runtime: make native contexts and raw registrations lifetime-safe"
    },
    {
      "id": "P3",
      "title": "Carrier-pinned runtime primitives",
      "outcome": "After N1, LeanIn exposes the opaque carrier-pinned runtime/task and Scope-cancellation primitives for a future sc-http-lean server, while every existing LeanIn HTTP API, route, caller, help surface, and behavior remains unchanged; P3 advertises no new pinned HTTP route.",
      "dependsOn": [
        "P2",
        "N1"
      ],
      "consumes": [
        "PINNED",
        "NATIVE1"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Multi.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Runtime/Scope.lean",
        "LeanIn/Pinned.lean",
        "LeanIn/Test/Control.lean",
        "tests/pinned-api-contract.md",
        "tests/pinned-api-contract.sh"
      ],
      "overlap": "serialize",
      "order": 4,
      "overlapNote": "Runtime owner/connection and Scope state are shared with N1/P4; N1 precedes P3 and P4 follows P3. HTTP API and caller migration are deferred.",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/pinned-api",
      "evidence": [
        "public-consumer compile-time witness for PinnedConn, Pinned, Shared, PinnedTask, LeafResult, and awaitLeaf",
        "runtime owner/completion/cancellation controls at the public runtime boundary",
        "Scope timer-dequeue cancellation preserves the exact base sleep-specific abort reason, with same-run affirmative controls and a new own-Then red on the current base",
        "tests/pinned-api-contract.md/.sh: runtime-only C1-C4 outcomes; no HTTP or BodyReader PA9 selectors",
        "N1 accepted NATIVE1 interface and its native safety controls as a prerequisite",
        "nix develop -c lake build LeanIn.Exe.Controls",
        "nix develop -c bash tests/compat-handler.sh as an unchanged compatibility regression",
        "nix develop -c bash tests/http-stream.sh as an unchanged streaming regression"
      ],
      "commit": "runtime: add carrier-pinned runtime primitives"
    },
    {
      "id": "P4",
      "title": "The connection route behind a real atomic",
      "outcome": "The connection's delivery route is published once before the body's first step and read without a mutex, with a real atomic carrying the publication; a timer-delivered completion sees the route. The carrier's owner-record half was deferred here and is delivered by C3: the native record is published once with a release store, read by acquire loads, and carries its context reference; the Lean-level CarrierLoop.owner lock remains a separate record.",
      "dependsOn": [
        "P2",
        "N1",
        "P3"
      ],
      "consumes": [
        "PINNED",
        "NATIVE1"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean"
      ],
      "overlap": "serialize",
      "order": 5,
      "overlapNote": "C shim and runtime state shared with N1 and P3; serialized after them",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/pinned-oneshot",
      "evidence": [
        "the raw-registry check with NETUV_RAW_CHECK=1",
        "a timer-delivered completion in the pinned-lane contract",
        "tests/per-loop-listener-contract.sh PL1-PL3 and C4",
        "tests/transport-acceptance.sh"
      ],
      "commit": "runtime: publish the one-shot connection state atomically"
    },
    {
      "id": "C1",
      "title": "Cancellation runs the cancelled task's finalizers",
      "outcome": "Cancelling a task stops its body's steps and runs the computation's registered finalizers exactly once as a cleanup task on the owner's route, carrying its own token; the handle settles with the typed cancellation error after that cleanup completes. A request that loses to an already-completed task changes no value, and a cleanup failure is reported without replacing the cancellation. The cancellation state machine is modelled in Lean with machine-checked invariants: cleanup runs exactly once per registered finalizer; the cell never settles before counted cleanup completes; .ok () is never published while cleanup is pending; settlement observers fire only after cleanup; a cleanup failure never replaces the cancellation error; and no completion is accounted twice. Runtime scenario records are compared against model-computed transitions. The model-to-implementation gaps are part of the obligation: every abstract transition records the implementation anchors it stands for, the primitive semantics it assumes (Lean runtime scheduling, libuv, C memory ordering), and what a future mechanical refinement would still have to establish; the record states that the model proves the protocol, not the FFI implementation. The model's axiom ceiling is propext and Quot.sound: Classical.choice and sorryAx are forbidden, and a theorem whose audit exceeds the ceiling blocks rather than being waived.",
      "dependsOn": [
        "P3"
      ],
      "ownedPaths": [
        "LeanIn/Task/Basic.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Leaf.lean",
        "LeanIn/Task/Registry.lean",
        "LeanIn/Model/Cancel.lean",
        "LeanIn/Test/CancelModel.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "docs/interface.md",
        "docs/decisions.md",
        "tests/executor-contract.md",
        "tests/cancel-finalizer-contract.md",
        "tests/cancel-finalizer-contract.sh",
        "tests/cancel-model-contract.md",
        "tests/cancel-model-contract.sh",
        "tests/pinned-api-contract.md",
        "tests/pinned-api-contract.sh"
      ],
      "overlap": "serialize",
      "order": 8,
      "overlapNote": "Settlement and delivery live in Task/Basic and Runtime/Io, shared with C2, P5 and C3; serialized before them because they read the same settlement path",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/cancel-finalizers",
      "evidence": [
        "LeanIn/Model/Cancel.lean: the cancellation state machine with machine-checked invariants (exactly-once cleanup, settle-after-pending, no early .ok (), observers after cleanup, cleanup failure not replacing cancellation, no double completion), each theorem audited against the propext/Quot.sound ceiling with no Classical.choice or sorryAx, and each invariant reached by a transition-built non-vacuity witness",
        "tests/cancel-model-contract.md: a refinement-leaps section naming, per abstract transition, the implementation anchors in Task/Basic, Runtime/Leaf, Runtime/Net and Runtime/Io, the primitive semantics assumed (Lean runtime scheduling, libuv callbacks, C atomics/memory ordering), the observation or source review that currently supports the leap, and what a mechanical refinement proof would still need; it states what the model does not establish",
        "tests/cancel-model-contract.sh CM1-CM4: runtime scenario records are compared against independently computed model transitions and fail on the first mismatch, with a same-run mismatch control",
        "tests/cancel-finalizer-contract.sh CF1-CF9: cancelled body finalizer exactly once on the owner route; settle after cleanup; late cancellation preserves a completed value; cleanup failure observable on the cleanup handle while the cell keeps the cancellation error; registration-loss and ordinary-path races; the ordinary-path finalizer failure and first-wins cases",
        "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
        "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
        "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
        "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
      ],
      "commit": "runtime: run finalizers when a task is cancelled"
    },
    {
      "id": "X1",
      "title": "Extract the WebSocket client to sc-http-lean",
      "outcome": "The WebSocket client, its two executables, its scripted-transport harness, its contract and its documentation leave LeanIn. LeanIn.Net no longer exports a WebSocket module, Test.Control no longer depends on the scripted WebSocket transport, and transport-acceptance no longer builds wsClient or wsCheck. A consumer that needs WebSocket uses sc-http-lean's layer, which already provides one; LeanIn keeps the TCP transport it sits on.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Net/WebSocket.lean",
        "LeanIn/Net/WebSocket",
        "LeanIn/Exe/WsCheck.lean",
        "LeanIn/Exe/WsClient.lean",
        "LeanIn/Test/WebSocketScripted.lean",
        "LeanIn/Net.lean",
        "LeanIn/Test/Control.lean",
        "tests/websocket-client-contract.md",
        "tests/websocket-client-contract.sh",
        "tests/transport-acceptance.md",
        "tests/transport-acceptance.sh",
        "docs/transport.md",
        "docs/nats-client-transport-requirements.md",
        "docs/nats-transport-plan.md"
      ],
      "overlap": "advisory",
      "order": 16,
      "overlapNote": "No owned path is shared; the overlap is evidence-only - transport-acceptance.sh is cited by C1, C3 and P5, so the conductor re-gates those items on the merged script after X1 lands",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/websocket-extract",
      "evidence": [
        "lake build and lake build LeanIn.Http after the removal, with no WebSocket module in the import graph",
        "LeanIn.Exe.Controls builds and the signal contracts run without the scripted WebSocket transport",
        "tests/transport-acceptance.sh with wsClient and wsCheck removed, all remaining executables green",
        "a repository census: no tracked file imports LeanIn.Net.WebSocket, and no executable builds it"
      ],
      "commit": "net: move the WebSocket client out of LeanIn"
    },
    {
      "id": "M1",
      "title": "Model the delivery cell and owner-record lifetime",
      "outcome": "The P4 delivery cell and owner-record lifetime are modelled in Lean with machine-checked invariants: the first publication is permanent and a losing compare-exchange never replaces the winner; an early read yields none and never a descriptor; an acquired descriptor reference may outlive socket close and cell finalization while a live cell borrow prevents finalization between load and retain; bind and free serialize so a winning bind rules out off-owner sealing and a winning seal rules out publication; an admitted call blocks the drain until it releases its use; the drain excludes exactly the record's own credit, callbacks gate removal after loop retirement, and the record credit is released once after removal; a successful foreign enqueue leaves the ticket queued and ready with any parked target notified, or resolved, and an enqueue by a losing completion claimant is rejected; a matching release/acquire edge orders each field write before its read, and removing the edge admits a mixed observation; no reference decrement underflows. The record states the two refuted blanket claims (all readers released at cell finalization; unconditional exact-one publication) as scope limits, and every abstract transition carries a refinement-leaps entry (Lean runtime reference counting and FFI borrow rules, concrete mutex and atomic behaviour, stable live uv_thread_t, libuv callback and wake semantics). The proofs are audited against the axiom ceiling propext and Quot.sound only: Classical.choice and sorryAx are forbidden, and an over-ceiling theorem blocks rather than being waived.",
      "dependsOn": [
        "P4"
      ],
      "ownedPaths": [
        "LeanIn/Model/Cell.lean",
        "LeanIn/Model/OwnerLifetime.lean",
        "LeanIn/Model/Ordering.lean",
        "LeanIn/Test/LifetimeModel.lean",
        "tests/lifetime-model-contract.md",
        "tests/lifetime-model-contract.sh"
      ],
      "overlap": "serialize",
      "order": 20,
      "overlapNote": "New model and oracle files; if the oracle records touch LeanIn/Test/Control.lean it shares that file with C1's scenarios, so it is serialized after C1",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/lifetime-model",
      "evidence": [
        "LeanIn/Model/Cell.lean, OwnerLifetime.lean and Ordering.lean: the modelled transitions with machine-checked invariants, each theorem audited against the propext/Quot.sound ceiling with no Classical.choice or sorryAx, and every invariant reached by a transition-built non-vacuity witness including the checked witness that still holds one reader at cell finalization and the free-without-publication case",
        "tests/lifetime-model-contract.md: the refinement-leaps table - per transition, implementation anchors in c/netuv.c and LeanIn/Runtime/Io.lean, assumed primitive semantics, current support, and what a mechanical refinement would still need; it states the model proves the protocol, not the shipped implementation",
        "tests/lifetime-model-contract.sh LM1-LM4: model-computed transitions compared against the runtime records the existing fixtures can project (raw-registry exact-ticket ownership, PL1/PL2 lane and CV wake, C4 default/exclusive control), with the stated limits that publication, reference credits and reads-from are not directly observed, and a same-run mismatch control"
      ],
      "commit": "model: check the delivery cell and owner-record lifetime"
    },
    {
      "id": "M2",
      "title": "Fix the Multi model's park rule under stopping",
      "outcome": "The Multi model admits a park only while the carrier is not stopping and proves that a stopping carrier cannot gain a new park; the corrected transitions carry a reachable violation witness against the old rule, the Scheduler projection still type-checks, and every theorem is audited at the propext/Quot.sound ceiling with no Classical.choice, sorryAx or private helper names.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Model/Multi.lean",
        "tests/model-multi-contract.md",
        "tests/model-multi-contract.sh"
      ],
      "overlap": "serialize",
      "order": 22,
      "overlapNote": "A single model file, independent of the runtime items; serialized after M1 to keep one writer on the model oracle",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/model-multi-park",
      "evidence": [
        "LeanIn/Model/Multi.lean: the corrected park transition and the theorem that stopping forbids a new park, with the reachable violation witness against the old rule and every theorem audited at the propext/Quot.sound ceiling",
        "tests/model-multi-contract.sh MM1-MM2: the old rule is rejected on the witness trace and the corrected model passes the same trace, with a same-run control"
      ],
      "commit": "model: forbid a new park while stopping"
    },
    {
      "id": "S0",
      "title": "Accepted PinnedConn server contract",
      "outcome": "Accepted PinnedConn server contract for downstream server engines: server-side parse, owner-only methods, handler context, keep-alive, finalizers, and the public contract tests. After R2, SC6 asserts the owner-route lift; the foreign-step refusal is internal/private, not a public promise.",
      "dependsOn": [
        "P3"
      ],
      "consumes": [
        "PINNED"
      ],
      "ownedPaths": [
        "tests/pinned-conn-contract.md",
        "tests/pinned-conn-contract.sh",
        "docs/pinned-conn.md"
      ],
      "overlap": "advisory",
      "order": 2,
      "overlapNote": "Docs and tests only; the PinnedConn implementation remains owned by P3.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/pinned-conn-contract",
      "evidence": [
        "tests/pinned-conn-contract.md/.sh SC1-SC5: accepted-connection server path, owner-only operations, and cleanup",
        "SC6: owner-route lift after R2; foreign-step refusal internal/private, not a public contract",
        "docs/pinned-conn.md: the accepted contract"
      ],
      "commit": "runtime: document and test the accepted PinnedConn contract"
    },
    {
      "id": "C0",
      "title": "Public deterministic clock seam for connect and serve accept",
      "outcome": "The public client connect and serve-accept paths accept the same deterministic clock a test supplies, so the sc-http-lean same-loop handler client no longer needs an internal clock workaround; production keeps the live clock.",
      "dependsOn": [
        "P4"
      ],
      "consumes": [],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Net/Tcp.lean",
        "tests/clock-seam-contract.md",
        "tests/clock-seam-contract.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares Net/Tcp and Runtime/Io with P5a; serialized before the client.",
      "order": 7,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/clock-seam",
      "evidence": [
        "tests/clock-seam-contract: a supplied clock drives connect and serve-accept deadlines deterministically; a same-run live-clock control remains",
        "no internal clock workaround remains in the public adapter path"
      ],
      "commit": "runtime: add the deterministic connect and serve clock seam"
    },
    {
      "id": "S1",
      "title": "Keep service handler continuations on their carrier",
      "outcome": "The opt-in local handler path (Handler.machineLocal / LocalService) keeps the handler continuation on its carrier; the legacy Handler.machine and Service.new remain shared/non-affine. Local await/capability is explicit for the nats-lean handler path.",
      "dependsOn": [
        "P3",
        "R2"
      ],
      "consumes": [],
      "ownedPaths": [
        "LeanIn/Async/Service.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Async.lean",
        "docs/async-guide.md",
        "tests/service-affinity-contract.md",
        "tests/service-affinity-contract.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares LeanIn/Test/Control.lean with D0 and R0H; serialized before them.",
      "order": 11,
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/service-affinity",
      "evidence": [
        "tests/service-affinity-contract: the local handler continuation stays on its carrier across a shared service push; a same-run foreign-delivery control is rejected; the legacy shared path is distinguished",
        "LeanIn/Async/Service.lean: the public Local/LocalService capability is opaque and the local handler path is the affine resume route; the legacy path remains shared"
      ],
      "commit": "async: keep service handler continuations on their carrier"
    },
    {
      "id": "M0a",
      "title": "Opaque Channel and warning removal",
      "outcome": "Task.Sync.Channel becomes an opaque public type backed by a private implementation, exposing only the stated operations; the live single-carrier warning is removed. No exact-worker owner-route claim is made here.",
      "dependsOn": [],
      "consumes": [],
      "ownedPaths": [
        "LeanIn/Task/Sync.lean",
        "tests/channel-opacity-contract.md",
        "tests/channel-opacity-contract.sh",
        "LeanIn/Test/Control.lean",
        "docs/PERFORMANCE.md"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares Sync and Test/Control with R2/S1/D0/R0H; PERFORMANCE with docs; serialized before them.",
      "order": 9,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/channel-opaque",
      "evidence": [
        "tests/channel-opacity-contract: public Channel is abstract; no Std.Mutex/ChanState/cap exposed",
        "the live single-carrier warning is gone",
        "Control benchmark migrated off the private state; PERFORMANCE.md:635-659 numbers marked withdrawn/superseded"
      ],
      "commit": "channels: make the public Channel opaque"
    },
    {
      "id": "M0b",
      "title": "Document and test the mailbox fan-out pattern",
      "outcome": "The bounded opaque Channel and one-shot Join/Promise are documented and tested for one owner receiver and many worker senders: full/empty/close, backpressure, cancellation, cross-carrier wake, select, and one-shot request/reply; docs state only observed behavior.",
      "dependsOn": [
        "M0a",
        "R2"
      ],
      "consumes": [],
      "ownedPaths": [
        "tests/channel-mailbox-contract.md",
        "tests/channel-mailbox-contract.sh",
        "docs/channels.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Tests/docs only; reads the M0a opaque API.",
      "order": 4,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/mailbox-contract",
      "evidence": [
        "tests/channel-mailbox-contract: full/empty/close/backpressure/cancellation and one-shot paths; queue scaling",
        "docs/channels.md: the fan-out pattern, stated against M0a's opaque Channel"
      ],
      "commit": "docs: document and test the mailbox fan-out pattern"
    },
    {
      "id": "P5a",
      "title": "Owner-only pinned client (lock-retaining)",
      "outcome": "A typed owner-only TCP client can be opened pinned to its carrier; owner-only recv/send/sendAll/close with typed refusal on foreign access; multiple independent clients per owner loop; a Transport PinnedClient dictionary with lossless selectable recv? honoring stop and clock deadline; the narrow post-stop .closed claim; no TLS, no shared cancel, no per-write cancellation.",
      "dependsOn": [
        "P2",
        "N1",
        "P3",
        "C1",
        "C0"
      ],
      "consumes": [
        "PINNED",
        "CANCELLATION"
      ],
      "ownedPaths": [
        "LeanIn/Task/Basic.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Async.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Net/Transport.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Io.lean",
        "docs/interface.md",
        "tests/pinned-client-contract.md",
        "tests/pinned-client-contract.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares Runtime/Net/Io with C0 and D0; serialized after C0 and D0. Lock-elision is P5b, not this item.",
      "order": 13,
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/pinned-client",
      "evidence": [
        "tests/pinned-client-contract: owner-only connect/recv/send/sendAll/close, multiple clients per loop, foreign refusal, narrow .closed on a released loop, Transport recv? stop/deadline",
        "tests/tcp-client-contract.sh TC1-TC9 unchanged shared client behavior"
      ],
      "commit": "runtime: add the owner-only pinned TCP client"
    },
    {
      "id": "R0H",
      "title": "Remove the HTTP server surface",
      "outcome": "LeanIn no longer provides an HTTP server or handler layer; the optional HTTP target, its handler/serve layer, HTTP tests/examples/docs, and the LeanIn HTTP entry points are removed; no surviving import or build target refers to them.",
      "dependsOn": [],
      "consumes": [],
      "ownedPaths": [
        "LeanIn/Http.lean",
        "LeanIn/Http",
        "LeanIn/Net.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Exe/StdServer.lean",
        "LeanIn/Exe/HandlerContract.lean",
        "LeanIn/Exe/Examples.lean",
        "lakefile.lean",
        "README.md",
        "docs/interface.md",
        "docs/decisions.md",
        "docs/transport.md",
        "tests/http-target-contract.md",
        "tests/http-target-contract.sh",
        "tests/std-handler-contract.md",
        "tests/std-handler-contract.sh",
        "tests/std-date.sh",
        "tests/http-stream.sh",
        "tests/executor-contract.md",
        "tests/executor-contract.sh",
        "bench/",
        ".github/workflows/",
        "docs/PLAN.md",
        "docs/TODO.md",
        "docs/async-workplan.md",
        "docs/notes/LeanIn_Tcp_WebSocket_Client_Design.md",
        "tests/per-carrier-loop-contract.md",
        "tests/per-carrier-loop-contract.sh",
        "tests/per-loop-listener-contract.md",
        "tests/per-loop-listener-contract.sh",
        "tests/pinned-api-contract.md",
        "tests/pinned-api-contract.sh",
        "tests/effect-interface-contract.md",
        "tests/effect-interface-contract.sh",
        "LeanIn/Exe/CompatProbe.lean",
        "LeanIn/Exe/DispatchBench.lean",
        "LeanIn/Exe/H1Bench.lean",
        "LeanIn/Exe/H1Target.lean",
        "LeanIn/Exe/Server.lean",
        "LeanIn/Exe/StdBench.lean",
        "LeanIn/Exe/StdEcho.lean",
        "LeanIn/Exe/StreamEcho.lean",
        "LeanIn/Test/HandlerContract.lean",
        "LeanIn.lean",
        "LeanIn/Async.lean",
        "tests/effect-interface-contract.md",
        "tests/effect-interface-contract.sh",
        "tests/h1-core-contract.md",
        "tests/h1-core-contract.sh",
        "tests/per-carrier-loop-contract.md",
        "tests/pinned-api-contract.md",
        "tests/pinned-api-contract.sh",
        "AGENTS.md",
        "docs/PERFORMANCE.md",
        "docs/async-guide.md",
        "docs/async-vm.md",
        "docs/tokio-workplan.md",
        "docs/notes/LeanIO_to_LeanIn_Porting_Handoff.md",
        "docs/notes/LeanIn_Std_Shaped_HTTP_Surface_Plan.md",
        "LeanIn/Runtime/Net.lean",
        "tests/h1-target.sh",
        "tests/compat-handler.sh",
        "tests/handler-thread-contract.md",
        "tests/handler-thread-contract.sh",
        "tests/multi-server.sh",
        "LeanIn/Exe/Hello.lean",
        "tests/handler-service-contract.md",
        "tests/raw-vm-multi-carrier-contract.md"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares docs/interface/decisions/transport and Test/Control/executor with D0; serialized after D0. Downstream gate cleared: sc-http-lean v0.14.0 (HTTP/1.1 server) is released.",
      "order": 17,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/http-removal",
      "evidence": [
        "no tracked import or lake target reaches LeanIn.Http after removal",
        "the surviving transport/pinned tests and model checks pass"
      ],
      "commit": "http: remove the server surface"
    },
    {
      "id": "R0T",
      "title": "Remove TLS from the runtime",
      "outcome": "LeanIn no longer provides TLS; Net/Tls, TlsClient, TLS tests/docs and TLS-specific read-size paths are removed; downstream protocol packages own TLS and certificate policy.",
      "dependsOn": [
        "C0",
        "M0a",
        "P5a"
      ],
      "consumes": [],
      "ownedPaths": [
        "LeanIn/Net/Tls.lean",
        "LeanIn/Exe/TlsClient.lean",
        "LeanIn/Net.lean",
        "tests/tls-client-contract.md",
        "tests/tls-client-contract.sh",
        "docs/interface.md",
        "docs/decisions.md",
        "docs/transport.md",
        "README.md",
        "lakefile.lean",
        "lake-manifest.json",
        "tests/tls-fixture.py",
        "tests/tls-fixture.sh",
        "tests/multi-chunk-read-contract.md",
        "tests/multi-chunk-read-contract.sh",
        "tests/transport-acceptance.md",
        "tests/transport-acceptance.sh",
        ".github/workflows/ci.yml",
        "LeanIn/Net/Error.lean",
        "LeanIn/Test/TransportContract.lean",
        "docs/nats-client-transport-requirements.md",
        "docs/nats-transport-plan.md",
        "examples/handler-package/lake-manifest.json",
        "flake.nix",
        "tests/tcp-claim-contract.md"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares docs/Net with R0H and D0; serialized after them. TLS ownership is downstream (nats-lean/sc-http-lean); not a release gate per the release decision.",
      "order": 18,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/tls-removal",
      "evidence": [
        "no tracked import or lake target reaches LeanIn.Net.Tls after removal",
        "the surviving TCP/pinned transport and model checks pass"
      ],
      "commit": "net: remove TLS from the runtime"
    },
    {
      "id": "R2",
      "title": "Owner-targeted task route for the mailbox and pinned lift",
      "outcome": "The runtime exposes a safe owner-targeted wake route (not routeAt, not resumeShared, not resume) that wakes the recorded owner before dequeue; the mailbox and pinned lift use it with exact-worker evidence and cancel-before-retry.",
      "dependsOn": [
        "M0a"
      ],
      "consumes": [],
      "ownedPaths": [
        "LeanIn/Task/Basic.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Task/Sync.lean",
        "tests/channel-owner-route-contract.md",
        "tests/channel-owner-route-contract.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "Shares runtime/Task/Sync/Net with C0/P5a/D0/S1/R0H; serialized as the route owner.",
      "order": 10,
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/owner-route",
      "evidence": [
        "tests/channel-owner-route-contract: two-carrier exact-worker delivery and cancel-before-retry, with a live receiver control",
        "the owner-targeted route is the only wake used; no global push-route swap"
      ],
      "commit": "runtime: add the owner-targeted task route"
    },
    {
      "id": "D0a",
      "title": "Correct the cancellation and cleanup prose",
      "outcome": "The C1 cancellation, cleanup and publication prose is corrected in docs/decisions.md, docs/interface.md and the executor contract pages; source comments are out of this slice.",
      "dependsOn": [
        "C1",
        "S1"
      ],
      "consumes": [],
      "ownedPaths": [
        "docs/decisions.md",
        "docs/interface.md",
        "tests/executor-contract.md",
        "tests/executor-contract.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "Docs-only; shares docs/interface with R0H/R0T and C1. Serialized before P5a/R0H.",
      "order": 12,
      "profile": "Focused",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/c1-docs",
      "evidence": [
        "docs/decisions.md and docs/interface.md state the current cancellation/cleanup/publication behavior",
        "tests/executor-contract.md/.sh remain the executor documentation"
      ],
      "commit": "docs: correct the cancellation and cleanup prose"
    },
    {
      "id": "D0b",
      "title": "Correct the cancellation and cleanup source comments",
      "outcome": "The C1 cancellation, cleanup and publication source comments are corrected in Runtime/Leaf, Runtime/Net, Task/Basic, Task/Registry and Test/Control; no behavior change.",
      "dependsOn": [
        "C1",
        "S1",
        "P5a"
      ],
      "consumes": [],
      "ownedPaths": [
        "LeanIn/Runtime/Leaf.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Task/Registry.lean",
        "LeanIn/Test/Control.lean"
      ],
      "overlap": "serialize",
      "overlapNote": "Source comments only; shares Runtime/Net with P5a and Test/Control with S1/R0H. Serialized after P5a/S1, before R0H.",
      "order": 15,
      "profile": "Focused",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/c1-source-docs",
      "evidence": [
        "no behavior change; lake build passes",
        "the comments match the current cancellation/cleanup/publication behavior"
      ],
      "commit": "docs: correct the cancellation and cleanup source comments"
    }
  ]
}
```
















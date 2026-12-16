# Roadmap: 0.13.0 - lock fixes on the hot paths

0.13.0 is the current versioned release; v0.12.0 was the last tag before it. Its core is removing unnecessary synchronization and Lean marking from hot runtime paths. Landed in this collector (the merge ancestry is the record): the per-carrier start hook (A1), the pinned-lane atomic readiness bit (A2, kept on the component gate), the explicit `Task.JoinSet` (A5), the documentation rewrite, A3 (the Join fast path), A4 (the checked atomic task ids), L3 (the deque-backed owner ring), S1 (the pinned-lane stop/admission, partial: C1/C2/C4/C6/C9 recorded gaps), L1 (the lean owner cell) and L2 (the private pinned owner lane). The lock slate is complete, and the pre-promotion gate is closed: M1 landed (merge `3f74889`, the model/FIFO narrowing). Released as `v0.13.0`; the release record is [`docs/releases/0.13.0.md`](docs/releases/0.13.0.md). The release gate is met. After the release, the deferred documentation/test-doc workstream and the S1 C-gap decision remain. For the DAG frontier, the merged set is A1,A2,A3,A4,A5,L3,S1,L1,L2,M1. The item descriptions below are the slate's history:

- **S1** - the pinned-lane stop/admission gap (#139): an item accepted between an empty take and the stop flag is currently stranded, in the current lane and both alternatives.
- **L1** - the ordinary worker pool's lean owner cell: keep the same mutex semantics for thieves/flush, remove `Std.Mutex.atomically`'s wrapper from the owner path.
- **L2** - the private pinned owner lane (#138): a carrier-local C/FFI cell for the owner's own wins, a mutex submission queue for foreign producers, the owner drains; per-producer FIFO.
- **A3/A4** - the per-task Join fast path and the atomic spawn-id counter, queued behind A2.
- **L3** - the owner ring's capacity-scaled copy: measure and either replace it with a depth-independent representation or record the rejection.

Shared surfaces order the work. S1, L1 and L2 all edit `LeanIn/Sched/Executor.lean` and land in that order; L2 also depends on S1's stop/admission contract (interface T1) and follows L1 in the serialize component. A3 and A4 share `LeanIn/Task/Basic.lean` and `c/netuv.c` and land in that order. L3 owns `LeanIn/Sched/Pool.lean` and is independent. L2 uses a new C file, not `c/netuv.c`, so the pinned-lane work does not serialise behind A3/A4.

The private lane's ordering decision is recorded here: the owner's private lane preserves owner-push order, the foreign submission queue preserves submission order, and **global cross-producer oldest-first is not part of the contract** after L2; the current lane's implementation happens to be one FIFO per carrier, and the model/doc must be narrowed accordingly. SC1/SC2 and PLA/PLB do not observe the cross-producer order.

Measurement rules: paired or interleaved in one invocation, host load recorded, commit and command recorded, and no ratio from a single reading. The focused owner-pair numbers are mechanism attribution; the end-to-end continuation and bulk numbers are the claim. Performance records go to `docs/PERFORMANCE.md` with the commit each was measured on after the release.

The release is cut after the slate lands and the full gate is green; the final pull request is the existing draft against `main` (#124). The IO breadth line (0.14) is unchanged.

```json
{
  "version": 2,
  "collector": "dag/leanin-0.13.0",
  "base": "06bbbefdb66882f2592d033aac127150bbe187ed",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [
    {
      "id": "T1",
      "name": "pinned-lane stop/admission contract",
      "owner": "S1",
      "surface": [
        "LeanIn/Sched/Executor.lean"
      ]
    }
  ],
  "settlements": [
    {
      "interface": "T1",
      "commit": "081abb5",
      "reason": "S1 landed as partial (C1/C2/C4/C6/C9 unresolved evidence gaps); the T1 pinned-lane stop/admission surface is implemented in the landing and its SD39/SD42 behavior contracts are green"
    }
  ],
  "items": [
    {
      "id": "A1",
      "title": "runtime: per-carrier start hook (#122-A)",
      "outcome": "A public per-carrier start callback runs on each new carrier thread as its first act, before the carrier shift, so user code can set a thread name, TLS, profiling hooks, or CPU affinity from inside the thread it describes. The runtime claims no placement guarantee. A throwing hook fails that carrier and the error surfaces through Carriers.join instead of a silently unpinned carrier.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/carrier-start-hook-contract.md",
        "tests/carrier-start-hook-contract.sh"
      ],
      "order": 1,
      "commit": "runtime: add a per-carrier start hook",
      "evidence": [
        "tests/carrier-start-hook-contract.md and .sh: hook runs first on the carrier thread, distinct threads, throwing hook fails the carrier and surfaces through join"
      ]
    },
    {
      "id": "A2",
      "title": "runtime: pinned-lane atomic readiness bit (#125 stages 1-2)",
      "outcome": "The foreign pinned push and the draining take stop taking the shared inject lock only to publish the readiness bit: the bit is a single-cell AtomicUInt64 (release store under the lane lock, acquire read by the park, the route-cell and carrier-owner-record precedent), and the lane's bitSet mirror is gone. The component keep/revert gate measured the owner push+take pair before/after; the end-to-end owner-work retention arm is blocked by its placement instrument (#136), so no end-to-end claim is made. The lane lock and the notification path remain.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/AtomicUInt64.lean",
        "LeanIn/Exe/PinnedLaneBench.lean",
        "LeanIn/Test/Control.lean",
        "tests/pinned-lane-bench.sh",
        "tests/pinned-readiness-publication.sh",
        "tests/pinned-lane-contract.sh",
        "tests/pinned-api-contract.sh",
        "tests/pinned-cross-executor-cancel-contract.sh"
      ],
      "order": 2,
      "commit": "runtime: publish the pinned readiness bit atomically",
      "evidence": [
        "tests/pinned-readiness-publication.sh: 0 -> store1 -> 1 -> store0 -> 0, absence with an affirmative publication=1, fetch-add prior 10/11/12 -> 13, payload release/acquire edge",
        "tests/pinned-lane-contract.sh PL1-PL2: pinnedBroadcasts owner 0, foreign +1, wake worker1->owner0",
        "tests/pinned-api-contract.sh PA2-PA7 and SCR1; tests/pinned-cross-executor-cancel-contract.sh PCX1-PCX3; SC6; SC2",
        "tests/pinned-lane-bench.sh component entry (wall and callgrind) and the component keep/revert with distinct base/candidate digests"
      ]
    },
    {
      "id": "A5",
      "title": "runtime: Task.JoinSet - an explicit task group (#127)",
      "outcome": "A policy-free group mirroring tokio's JoinSet: spawn, joinNext/tryJoinNext returning one settled member with no ordering promise, abortAll (request cancellation, never closes), shutdown (close, take, cancel, drain), joinAll returning results in spawn order with errors as values. A closed set rejects spawn with a typed EAsync IO.Error failure without running the member body, and joinNext/tryJoinNext return none while joinAll returns []. No automatic failure propagation; the documented fail-fast recipe is joinNext plus abortAll/shutdown. Cancellation-request failure behavior is deliberately not contracted, and later asynchronous finalizer failures are outside it.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn.lean",
        "LeanIn/Task/Registry.lean",
        "LeanIn/Task/Set.lean",
        "LeanIn/Test/Control.lean",
        "tests/join-set-contract.md",
        "tests/join-set-contract.sh"
      ],
      "order": 3,
      "commit": "runtime: add an explicit task group",
      "evidence": [
        "tests/join-set-contract.sh JS1-JS6 and PARSER: settled-member positive, closed rejection tag, per-member cleanup counts, empty-set observations",
        "SC15 and CF-drain on the frozen bytes",
        "JS2 and JS6 mutation controls each failing only at its own Then, with the rest baseline-equivalent"
      ]
    },
    {
      "id": "S1",
      "title": "runtime: synchronize pinned-lane stop and admission (#139)",
      "outcome": "A stop requested after a foreign enqueue is accepted does not strand the item. Close and admission are synchronized so an item is either refused before acceptance or drained after it, the owner performs a final drain on the stop path, and the owner identity used for that decision is enforceable and not a transient OS thread id. The staged sequence empty take -> foreign enqueue completes -> stop -> owner checks stopping, plus the parked and quiet variants, are contracted; PL1/PL2, PCX1-PCX3 and the queue-scaling control stay green.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Task/Sync.lean",
        "LeanIn/Async/Service.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Test/Control.lean",
        "tests/stop-drain-contract.md",
        "tests/stop-drain-contract.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "LeanIn/Sched/Executor.lean is shared with L1 and L2; LeanIn/Test/Control.lean with L2",
      "order": 6,
      "commit": "runtime: synchronize pinned-lane stop and admission",
      "evidence": [
        "tests/stop-drain-contract.sh: the staged accepted-then-stopped sequence drains or refuses exactly once in the current lane",
        "PL1/PL2; PCX1-PCX3; tests/queue-scaling.sh",
        "the reproducer from the private-lane integration: empty take, completed foreign enqueue, stop, owner stops"
      ]
    },
    {
      "id": "L1",
      "title": "runtime: lean owner cell for the ordinary worker pool",
      "outcome": "The ordinary worker pool's owner submit/take path stops paying Std.Mutex.atomically's closure and try-finally while keeping the same mutex semantics for thieves and flush and the existing pool laws. A paired owner-cell measurement records the gain, and the queue-scaling and executor contracts are unchanged and green.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Sched/OwnerCell.lean",
        "tests/pool-owner-cell.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "LeanIn/Sched/Executor.lean is shared with S1 and L2",
      "order": 7,
      "commit": "runtime: use a lean owner cell for the worker pool",
      "evidence": [
        "tests/pool-owner-cell.sh: paired owner submit/take against the current cell, commit/command/load recorded",
        "tests/queue-scaling.sh: depth independence unchanged",
        "the existing executor and pool contracts"
      ]
    },
    {
      "id": "L2",
      "title": "runtime: private owner lane for pinned deliveries (#138)",
      "outcome": "The pinned lane's owner push and take use a carrier-local C/FFI cell outside Lean's marking traversal; foreign producers hand off through a mutex submission queue and the readiness word, and the owner alone drains it. The owner path no longer takes the lane mutex; the foreign interface is unchanged in kind. Per-producer FIFO is explicit; global cross-producer oldest-first is not promised. The owner cell's lifetime is tied to the executor/worker with an explicit destroy; items are RC-managed, never stored in a Lean container. The stop path includes S1's final drain and enforceable owner identity. PL1/PL2, PCX1-PCX3, the stop/drain contract and the existing executor contracts stay green, the private container is not marked, and the stress check shows no RC leaks.",
      "profile": "Assurance",
      "workflow": "plan-first",
      "dependsOn": [
        "S1"
      ],
      "consumes": [
        "T1"
      ],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/PinnedCell.lean",
        "LeanIn/Runtime/Io.lean",
        "c/pinned_cell.c",
        "lakefile.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/PinnedPrivateBench.lean",
        "tests/pinned-private-lane.md",
        "tests/pinned-private-lane.sh",
        "tests/pinned-lane-contract.sh",
        "tests/pinned-cross-executor-cancel-contract.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "LeanIn/Sched/Executor.lean is shared with S1 and L1; LeanIn/Test/Control.lean with S1",
      "order": 8,
      "commit": "runtime: give the pinned lane a private owner queue",
      "evidence": [
        "tests/pinned-private-lane.sh: owner-only pushes/takes, foreign timer into a busy and a parked owner, cross-carrier and cross-executor cancellation, drain/finalizer, 40,000-delivery stress, per-producer FIFO",
        "PL1/PL2; PCX1-PCX3; tests/stop-drain-contract.sh; the existing executor contracts",
        "RC/marking check: the private container is not marked or traversed; Valgrind or a counted finalizer shows no leak/double-free",
        "paired owner continuation, foreign bulk completion and parked-handoff measurements with commit/command/load; timer handoff reported unchanged"
      ]
    },
    {
      "id": "A3",
      "title": "runtime: per-task Join fast path - atomic published value",
      "outcome": "Join.value? on an already-resolved cell becomes an acquire load of an atomically published value instead of a mutex acquisition, so every Async.await of a finished handle stops paying a lock; the lock remains only for waiter registration and delivery. resolve stays loud on a second writer and resolveFirst? keeps first-wins semantics. Scheduled behind A2 because both items add to the same atomic extern family in c/netuv.c.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [
        "A2"
      ],
      "ownedPaths": [
        "LeanIn/Task/Basic.lean",
        "c/netuv.c",
        "LeanIn/Test/Control.lean",
        "tests/join-fast-path.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "c/netuv.c and Task/Basic.lean are shared with A4; Control.lean is a narrow comment correction shared with S1/L2, landing first",
      "order": 4,
      "commit": "runtime: publish a resolved join value atomically",
      "evidence": [
        "tests/join-fast-path.sh: paired await of a finished handle against the current lock path, commit/command/load recorded",
        "the existing Join/executor contracts; resolve and resolveFirst? loudness/first-wins controls",
        "the atomic published-value control with an acquire load and a second-writer refusal"
      ]
    },
    {
      "id": "A4",
      "title": "runtime: spawn id allocation - atomic counter",
      "outcome": "The global Std.Mutex counter that hands out task ids on every spawn is replaced by an atomic fetch-add in the same extern family; id uniqueness at one moment is argued and a control observes distinct ids across carriers. Depends on A3 because both edit LeanIn/Task/Basic.lean and c/netuv.c.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [
        "A2",
        "A3"
      ],
      "ownedPaths": [
        "LeanIn/Task/Basic.lean",
        "c/netuv.c",
        "tests/cancel-counter-visibility-contract.md",
        "tests/cancel-counter-visibility-contract.sh",
        "tests/caller-multicarrier-serve-contract.sh",
        "tests/channel-mailbox-contract.sh",
        "tests/channel-opacity-contract.sh",
        "tests/channel-owner-route-contract.sh",
        "tests/clock-seam-contract.sh",
        "tests/concurrent-driver-contract.sh",
        "tests/effect-interface-contract.sh",
        "tests/happy-eyeballs-contract.sh",
        "tests/join-fast-path.sh",
        "tests/multi-chunk-read-contract.sh",
        "tests/native-registration-contract.sh",
        "tests/off-carrier-submit-contract.sh",
        "tests/pinned-api-contract.sh",
        "tests/pinned-client-contract.sh",
        "tests/resolve-telemetry-contract.sh",
        "tests/resolver-cache-contract.sh",
        "tests/resolver-contract.sh",
        "tests/run-fresh-carriers-contract.sh",
        "tests/spawn-id.sh",
        "tests/std-async-contract.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "c/netuv.c and LeanIn/Task/Basic.lean are shared with A3; the listed shell contracts receive narrow test-only native-loader adaptations of their existing callers, every assertion/name/outcome preserved",
      "order": 9,
      "commit": "runtime: allocate task ids atomically",
      "evidence": [
        "tests/spawn-id.sh: distinct ids across carriers at one moment, exact count against spawns",
        "the existing spawn/executor contracts; the queue-scaling control",
        "the atomic fetch-add prior-value control"
      ]
    },
    {
      "id": "L3",
      "title": "runtime: make the owner ring independent of its capacity",
      "outcome": "The ordinary owner ring's cap-scaled copy is measured with a capacity sweep. Either a representation whose owner-path cost is independent of capacity is adopted and the queue-scaling control plus the pool laws stay green, or the change is rejected and recorded with the measurement and the reason; no unmeasured performance claim is made.",
      "profile": "Standard",
      "workflow": "build-first",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Pool.lean",
        "LeanIn/Data/Ring.lean",
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Sched/Basic.lean",
        "LeanIn/Task/Send.lean",
        "tests/ring-capacity.sh",
        "tests/queue-scaling.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "LeanIn/Sched/Executor.lean is a comment-only correction shared with S1/L1/L2; L3 lands first on that file",
      "order": 5,
      "commit": "runtime: remove the owner ring's capacity-scaled copy",
      "evidence": [
        "tests/ring-capacity.sh: paired owner ring pair at several capacities, commit/command/load recorded",
        "tests/queue-scaling.sh: depth independence preserved or the rejection recorded",
        "the adopted representation's contract or the recorded rejection"
      ]
    },
    {
      "id": "M1",
      "title": "model: narrow the pinned FIFO order promise (#138 follow-up)",
      "outcome": "The model and its documentation state the post-L2 order contract - owner pushes preserve owner-push order, each foreign producer's submissions preserve submission order, and global cross-producer oldest-first is not promised - and any model statement or theorem asserting the old one-FIFO-per-carrier order is narrowed or removed, with the kernel check and the axiom audit green and no sorry.",
      "profile": "Assurance",
      "workflow": "lean-proof",
      "dependsOn": ["L2"],
      "ownedPaths": [
        "LeanIn/Model/Multi.lean",
        "LeanIn/Model/Ordering.lean",
        "docs/proof-strategy.md"
      ],
      "order": 10,
      "commit": "model: narrow the pinned FIFO order promise",
      "evidence": [
        "the narrowed model definitions/statements in LeanIn/Model/Multi.lean (and Ordering if the FIFO order lives there)",
        "the model/theory build with the affected proof targets green",
        "the axiom audit and #print axioms on the narrowed theorems, with no sorry",
        "docs/proof-strategy.md and the design-series wording matching the narrowed contract",
        "SC1/SC2 and PLA/PLB unchanged (they do not observe the cross-producer order)"
      ]
    }
  ]
}
```

## Notes

- **A2's end-to-end gap.** The readiness bit is kept on the component gate (owner/foreign push+take pair). The owner-work retention arm was blocked by its placement instrument (#136); the release does not claim an end-to-end gain for A2 beyond what the component and the deep integration measured.
- **L2's design basis.** The deep integration spike gives the protocol: payload before the readiness word, the owner-only swap, clear only when the submission queue is empty inside that section, park re-check, exactly-once transfer, parked-submission-empty. The focused C/FFI cell spike gives the cell ownership/marking result. The item's plan reads both, plus #138 and #139.
- **L2's FFI details.** `BaseIO Bool` is an unboxed `uint8_t` in this toolchain; `BaseIO (Option α)` is an object; the submission queue is a list/deque, not a marked Lean `Array` (push copies O(n)). The private cell holds RC-managed Lean items, never in a Lean container.
- **A3/A4 placement.** Both are per-task locks and were queued behind A2; they do not depend on S1/L1/L2. The c/netuv.c and Task/Basic.lean overlap is serialized, and L2 uses a new C file to stay out of that chain.
- **Full gate.** The wave gates run the item's evidence; the release gate runs the full suite: `nix develop -c lake build`, `nix develop -c lake build controls`, and the contract shells (carrier-start-hook, pinned readiness/lane/API/cross-executor, join-set JS1-JS6 and PARSER, stop-drain, pool-owner-cell, join-fast-path, spawn-id, pinned-private-lane, queue-scaling, ring-capacity) on the collector tip.

## Next release (0.16.0 shipped)

The 0.16.0 line shipped scoped spawn (`Process.withSpawn`/`withSpawnPinned`, #171), the `select!` sugar (#167), the deadline race with full-protocol loser cancellation (#168), and the registry cancellation arm (#169); its record is [`docs/releases/0.16.0.md`](docs/releases/0.16.0.md). Follow-ups on file: #175 (foreign pinned push wake latency; the `pushPinnedOwnerRaw` maker invariant), the held native heterogeneous select (#170), the `interface.md` `Ctx.at` docstring repair. UDP (#128) has since shipped on the 0.17.0 line (shared and pinned datagram clients); QUIC belongs downstream.
The 0.17.0 line shipped the general-utility wave: CPU affinity (#122), executor wake hardening (#175), inherited-fd stdio (#145), signals as executor events (#177), and shared + pinned UDP (#128); its record is [`docs/releases/0.17.0.md`](docs/releases/0.17.0.md). Follow-ups on file: #178 (the cross-socket buffer recv family), #170 (held), and the 0.18.0 line under way with #179 landed (#180 pending).
The 0.18.0 line shipped the outbound pinned story (#179, the first downstream consumer's binding requirements), the stop-raced receive and pinned two-arm race with exactly-once losers (#180), async self-stdio (#182), `recvUntil` delimiter-delimited reads with a mandatory cap (#184), and the typed error channel for `async def` (#183 — `VMOf ε α`, `raises E`, compiled `try`/`catch`, the match-count collapse pinned by contract); its record is [`docs/releases/0.18.0.md`](docs/releases/0.18.0.md). Follow-ups on file: #178 (cross-socket buffer recv family), #170 (held), the recorded prose-register findings, and the 0.19.0 design-first items from the deferred list.

The 0.19.0 line shipped the async workplan's M4 milestone (#185 spawn/timers/channels as machine effects, with the dogfood pass #186 riding the compiled machine form and the cps-vs-Node gap closed on the echo benchmark #187), the effect-naming convention with its EN1/EN2 guardrail contracts (#194), the self-stdio line protocol (#192), the entry-form boundary table with the Join one-shot paragraph (#193, #200), the PHC pinned-host contract family (#202), and the async prose ledger cleared; its record is [`docs/releases/0.19.0.md`](docs/releases/0.19.0.md). Follow-ups on file: SD24's base-level timeout diagnosis, the residual stale anchors, #191 (trace-pairing harness, deferred with brief preserved). The 0.20.0 line is filed and shaped by the three-repo consultations: #195 (parked-lane attach, design-first), #197 (drain), #198 (refusal-message audit, sequenced behind 0.19.0's naming), #199 (loser-cell/wake-cell docs), #188 (CPS-to-spec, design-first — its constraint table and opening documents are staged), #170 (raceN, two named cases), #202's per-address accounting extension (fenced from #88's needs).

The 0.15.1 patch line shipped the stop-deadline abort across registered carrier loops with its fixture in CI for the first time (#163), the CF1 disposition (#164), and the CI flake recipe (#166); its record is [`docs/releases/0.15.1.md`](docs/releases/0.15.1.md). The 0.16.0 line — cancellation and lifecycle: scoped spawn (#171), the `select!` macro (#167), the deadline race with loser cancellation (#168), and the registry membership cancellation arm (#169) — is in progress under draft PR `#173`. UDP (#128) has since shipped on the 0.17.0 line (shared and pinned datagram clients); QUIC belongs downstream.

## Documentation

The design series is updated for the landed A1/A2/A5 work (commit `06bbbef`). The lock slate's performance records are in `docs/PERFORMANCE.md` section 8, each with the commit it was measured on. The reference/register pages and the `AGENTS.md` test decisions remain with the documentation workstream.

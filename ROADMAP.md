# Roadmap: 0.13.0 - the per-carrier start hook and evidence closures

0.13.0 is the next versioned release: the last tag is v0.12.0, and the unversioned 0.13
docs cycle did not consume the version number, so its content ships here. The unversioned 0.13 cycle (the first-principles docs) is
already on `main`; this cycle adds the per-carrier start hook (#122-A) and, if they fit, the
finalizer-control (#89) and raw-vm fixture (#110) evidence closures. Built-in CPU pinning
(#122-B) stays deferred: the hook is the Tokio-parity shape, a pinning helper is not.

```json
{
  "version": 2,
  "collector": "dag/leanin-0.13.0",
  "base": "7bce970ee96c195123d94e6ff2313e237b2f2d40",
  "merge": "merge",
  "items": [
    {
      "id": "A1",
      "title": "runtime: per-carrier start hook (#122-A)",
      "outcome": "A public per-carrier start callback runs on each new carrier thread as its first act, before the carrier shift, so user code can set a thread name, TLS, profiling hooks, or CPU affinity from inside the thread. The runtime claims no placement guarantee. A throwing hook fails that carrier and the error surfaces through Carriers.join instead of a silently unpinned carrier.",
      "profile": "standard",
      "workflow": "scidonia-build-first-review",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/"
      ],
      "overlap": [],
      "order": 1,
      "commit": "runtime: add a per-carrier start hook"
    },
    {
      "id": "A2",
      "title": "runtime: pinned-lane lock elision - atomic readiness bit and measurement (#125 stages 1-2)",
      "outcome": "The foreign-delivery path on a pinned lane stops taking the shared inject lock only to publish the readiness bit: the bit becomes a single-cell atomic (release store under the lane lock, acquire read by the park, the same precedent as the route cell and the carrier owner record), and the lane's bitSet mirror disappears. The targeted wake (Stage 2) is out of scope for this item: it changes the public `pinnedBroadcasts` metric and the contracts that read it, so it is a separate item carrying the counter/contract/docs migration. Fully lock-free lane and node reclamation stay out of scope unless the numbers justify them.",
      "profile": "standard",
      "workflow": "scidonia-build-first-review",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/AtomicUInt64.lean",
        "LeanIn/Exe/",
        "LeanIn/Test/Control.lean",
        "tests/"
      ],
      "overlap": [],
      "order": 2,
      "commit": "runtime: publish pinned readiness atomically"
    },
    {
      "id": "A3",
      "title": "runtime: per-task Join fast path - atomic published value",
      "outcome": "Join.value? on an already-resolved cell becomes an acquire load of an atomically published value instead of a mutex acquisition, so every Async.await of a finished handle stops paying a lock; the lock remains only for waiter registration and delivery. resolve stays loud on a second writer and resolveFirst? keeps first-wins semantics. Scheduled behind A2 because both items add to the same atomic extern family in c/netuv.c.",
      "profile": "standard",
      "workflow": "scidonia-build-first-review",
      "dependsOn": ["A2"],
      "ownedPaths": [
        "LeanIn/Task/Basic.lean",
        "c/netuv.c",
        "tests/"
      ],
      "overlap": ["c/netuv.c"],
      "order": 3,
      "commit": "runtime: publish a resolved join value atomically"
    },
    {
      "id": "A4",
      "title": "runtime: spawn id allocation - atomic counter",
      "outcome": "The global Std.Mutex counter that hands out task ids on every spawn is replaced by an atomic fetch-add in the same extern family; id uniqueness at one moment is argued and a control observes distinct ids across carriers. Depends on A3 because both edit LeanIn/Task/Basic.lean and c/netuv.c.",
      "profile": "standard",
      "workflow": "scidonia-build-first-review",
      "dependsOn": ["A2", "A3"],
      "ownedPaths": [
        "LeanIn/Task/Basic.lean",
        "c/netuv.c",
        "tests/"
      ],
      "overlap": ["c/netuv.c"],
      "order": 4,
      "commit": "runtime: allocate task ids atomically"
    },
    {
      "id": "A5",
      "title": "runtime: Task.JoinSet - a Tokio-shaped explicit task group (#127)",
      "outcome": "A policy-free group mirroring tokio's JoinSet: spawn, joinNext/tryJoinNext returning a completed member with no ordering promise (which member is scheduler-dependent; strict settlement order is not observable and is not promised), abortAll, shutdown (abort then drain), joinAll returning results in spawn order with errors as values, and binding to a Scope so scope exit cancels members (the explicit substitute for Drop). No automatic failure propagation: the supported fail-fast recipe is joinNext plus abortAll/shutdown on the first error, documented rather than built in. Built on Task.Registry and the existing per-task cancel protocol; no change to Async.spawn's fresh-token model.",
      "profile": "standard",
      "workflow": "scidonia-build-first-review",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn.lean",
        "LeanIn/Task/Registry.lean",
        "LeanIn/Task/Set.lean",
        "LeanIn/Test/Control.lean",
        "tests/"
      ],
      "overlap": [],
      "order": 5,
      "commit": "runtime: add an explicit task group"
    }
  ]
}
```

## Measurement note for A2

The `bench/` harness was removed with the HTTP layer in 0.11.0, so A2 creates a minimal reproducible
driver (a `lake exe` bench mode or a `tests/` fixture) rather than reusing one: paired/interleaved
in one invocation, commit + command + host load recorded, a few seconds per point. Performance
numbers stay in the item's plan and the pull request until the documentation workstream returns;
`PERFORMANCE.md`'s record is added then, not from this cycle.

## Next release (0.14.0 line, not this cycle)

The IO breadth work is scheduled for the release after 0.13.0, with the subprocess workstream
first because it is the capability with real demand (#130). Its stdio plumbing is uv_pipe, so the
pipe stream work (#129) is the enabling slice and lands with it; the Unix-socket surface follows
from the same plumbing. UDP (#128) stays unscheduled: QUIC belongs downstream, and LeanIn would
owe it only a datagram primitive when a real QUIC effort exists. None of this is part of 0.13.0.

## Candidates (not yet committed; add when the shape is decided)

- **#89** - the missing finalizer-control paths (CF4/CF6/CF7/CF9b-e,g): add control cases and drive
  the selectors. Standard, tests-shaped.
- **#110** - raw-vm multi-carrier fixture modernisation (RV2-RV4): move the callback to the current
  `PinnedConn`/accept-loop shape, re-enable the excluded scenarios, decide per scenario whether the
  fixture is stale or a behaviour changed.
- **#118** - owner-lane dispatch contract: `spawnCallerLane` is the supported owner-lane route,
  `runOn` roots stay stealable (C3), and a scenario pins the route with a competing carrier.
  Depends on sc-http-lean's #87 re-run to know whether more than a contract is needed.

## Note on the contract gate for A1

A1 is an additive public API: at the pre-fix revision the callback does not exist, so no contract
can be observed red there. The check is a focused one - the hook runs on the carrier's own thread
before any work, distinct threads for distinct carriers, and a throwing hook fails the carrier and
surfaces through `join` - with the reason the red-then-green path does not apply recorded here.

0.13.0 is a runtime release: no docs rewrites are in scope for this cycle. The docs cycle
shipped in the previous merge on `main`; this cycle does not revise those pages.

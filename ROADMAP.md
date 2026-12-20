# Roadmap: 0.29.0 - leanin-core split and downstream performance asks

This release lands the `leanin-core` / `leanin-core-proofs` package split (C285) and then prioritizes the sc-http-lean server-arm synthesis asks for the runtime/hot path: netuv event-ready/parked-only wake and owner-submit reductions, owner-origin commit + targeted wake + TLS lane identity, Pinned owner-lane primitives, chosen-worker/rehome/direct slots, and async/executor primitives.

The bounded sequential sync_core Sealean formalization (#278) is deferred to the release after 0.29.0 so the downstream asks stay on the current release. The v0.28.1 bug-fix patch lane (#286/#287, PR #288) is merged into this release at `4740b9a`.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "P292 needs append-only native symbols in c/pinned_cell.c for owner-lane non-MT cell; W291 owns c/netuv.c",
      "changes": [
        {
          "item": "P292",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn",
            "tests",
            "docs",
            "AGENTS.md",
            "README.md"
          ],
          "to": [
            "LeanIn",
            "tests",
            "docs",
            "AGENTS.md",
            "README.md",
            "c/pinned_cell.c"
          ],
          "basis": "shared-surface"
        }
      ]
    }
  ],
  "collector": "dag/0.29",
  "base": "b99e894f1af982c73e08485ae515a83efd967e69",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [
    {
      "id": "COREPKG",
      "name": "leanin-core package boundary and sync_core contract surface",
      "owner": "C285",
      "surface": [
        "leanin-core/",
        "leanin-core-proofs/"
      ]
    }
  ],
  "items": [
    {
      "id": "C285",
      "title": "Create leanin-core and leanin-core-proofs packages and migrate the sync_core slice",
      "outcome": "A Lake workspace contains a dependency-light leanin-core package (native primitive seam, contract types and assumption register) and a separate leanin-core-proofs package (concrete Lean models, refinement proofs, Sealean integration and C trace harnesses). The sync_core channel/semaphore/mutex/waiter family is moved into that split without duplicate paths or public shims; LeanIn depends on core, ordinary LeanIn builds do not resolve Sealean or proof modules, and downstream interpreter loading keeps one stable entry.",
      "dependsOn": [],
      "ownedPaths": [
        "leanin-core/",
        "leanin-core-proofs/",
        "LeanIn/",
        "c/",
        "tests/",
        "docs/",
        "bench/",
        "lakefile.lean",
        "lake-manifest.json",
        "flake.nix",
        "flake.lock",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 1,
      "overlapNote": "Foundational package split and sync_core migration; already landed on the collector (f12804b + b173536).",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "workspace manifests and builds show leanin-core and leanin-core-proofs as separate packages; normal LeanIn build has no Sealean/proof dependency",
        "sync_core family migration leaves no duplicate runtime/contract paths; existing runtime, trace, formal-impact, census and loader checks are re-pinned and green",
        "package boundary, dependency direction, ABI/GC non-isolation and stable interpreter-loader limits are documented; no public duplicate shim remains"
      ],
      "commit": "build: split leanin-core and leanin-core-proofs packages"
    },
    {
      "id": "W291",
      "title": "netuv event-ready return, parked-only wake, owner-submit and write/wake syscall reductions",
      "outcome": "The netuv loop returns from blocking wait when submissions are queued (no hidden 100ms wheel-timeout stall), uses a lifecycle-safe parked-only wake handshake across submit/write/writev/wheel/stop/abort/rehome, avoids owner-thread uv_async_send and owner-loop wheel wakes, avoids pre-uv_try_write request malloc, evaluates borrowed vectored write, and does not hold the global registry mutex across per-loop wakes. Focused wake/lifecycle contracts and paired measurements are recorded with exact limits.",
      "dependsOn": [],
      "ownedPaths": [
        "c/",
        "LeanIn/",
        "tests/",
        "docs/",
        "bench/",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 2,
      "overlapNote": "All five downstream performance items share LeanIn/Runtime/Io.lean, Net.lean, Sched/Executor.lean and docs/PERFORMANCE.md; they run concurrently and the conductor integrates textual conflicts and re-pins at acceptance.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused queued-submit, owner-thread submit, parked-only wake, stop/close/abort/rehome lifecycle contracts",
        "existing native-sync, raw-registry, owner-lane, stop-drain and loader contracts stay green",
        "paired before/after measurements and docs/PERFORMANCE.md record with exact limits; no unsupported timing claim"
      ],
      "commit": "runtime: add netuv event-ready wake and owner-submit reductions"
    },
    {
      "id": "O290",
      "title": "Owner-origin commit audit (all 11 sites), targeted wake and TLS lane identity",
      "outcome": "Owner-origin settlement commits are audited and implemented at all 11 commitStop sites including commitCallerItem, using registered-lane provenance with foreign fallback; Executor.tryPushPinnedRaw/Conn.deliverOn use an owner-lane fast path and owner-targeted single-loop wake instead of all-loop wakes; lane identity uses TLS lane binding/owner predicate without per-op gettid/global mutex scans. Stop/close/cancel/first-wins/owner-lane semantics remain contract-verified with paired n=1/n=8 measurements.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/",
        "c/",
        "tests/",
        "docs/",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 3,
      "overlapNote": "Shared Runtime/Net, Io, Executor and PERFORMANCE surfaces with the other downstream performance items; concurrent work is integrated by the conductor, with semantic conflicts sent back to the owning item.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "all 11 commitStop sites audited with provenance/stop-vs-commit/first-wins/close/cancel/post-R228 contracts",
        "owner-lane fast path and TLS lane identity preserve foreign fallback and no-loss semantics",
        "paired n=1/n=8 measurements and PERFORMANCE record; no cross-run ratio claim"
      ],
      "commit": "runtime: add owner-origin commits, targeted wake and TLS lane identity"
    },
    {
      "id": "P292",
      "title": "Pinned owner-lane primitives, owner-lane non-MT state and representation overhead",
      "outcome": "Contract-verified pinned owner-lane primitives are available or evaluated with explicit limits: PinnedConn.liftIO, direct recvWithPinned, no-controls receive fast path, owner-lane raw send/recv with deadline/stop/cancel/close settlement and borrowed vectored sendAll, owner-lane non-MT mutable cell/mark-on-publish, and Pinned combinator/representation overhead reductions. Focused owner-lane/lifetime/error-precedence contracts and paired measurements are recorded.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn",
        "tests",
        "docs",
        "AGENTS.md",
        "README.md",
        "c/pinned_cell.c"
      ],
      "overlap": "advisory",
      "order": 4,
      "overlapNote": "Shared Runtime/Net, Async.lean, Test/Control.lean and docs/PERFORMANCE.md with the other downstream asks; concurrent work is integrated by the conductor, with semantic conflicts sent back to the owning item.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "owner-lane affinity, stop/close/cancel/abort, no lost completion, buffer lifetime and error-precedence contracts",
        "no lossless-cancelable receive promise added; non-MT cell publication rules explicit",
        "paired measurements and PERFORMANCE record; limits documented"
      ],
      "commit": "runtime: add pinned owner-lane primitives and non-MT state"
    },
    {
      "id": "L293",
      "title": "Chosen-worker placement, connection rehome and direct raw-slot lanes",
      "outcome": "Public carrier loop handles and Spawn-on-worker placement exist with home-lane single-waiter/targeted wake; an accepted connection can be rehomed to a chosen worker loop, with a buffered body run on that worker's owner lane and direct raw-slot admission or general fallback. Typed refusals and owner-lane/stop/close/no-loss semantics are contract-verified with paired queued-placement measurements.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/",
        "tests/",
        "docs/",
        "bench/",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 5,
      "overlapNote": "Shared Runtime/Net, Io, Basic, Executor and docs/PERFORMANCE surfaces with the other downstream asks; concurrent work is integrated by the conductor, with semantic conflicts sent back to the owning item.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "chosen-worker/refusal/rehome/home-lane/direct-slot contracts preserving owner-lane/stop/close/no-loss",
        "paired queued-placement measurements distinguish placement correctness from throughput",
        "limitations and fallback behavior documented"
      ],
      "commit": "runtime: add chosen-worker placement and connection rehome lanes"
    },
    {
      "id": "A294",
      "title": "Async and executor bookkeeping, stream-job/mailbox and wake primitives",
      "outcome": "Bounded async/executor primitives reduce per-request bookkeeping while preserving Task/async/owner-lane/stop/cancel semantics: reusable await context/completion slot, lightweight native-ring stream job/mailbox, inline first-step completion for spawnShared/Task handlers, blocking-pool direct continuation, O(1) drain/ticket and allocation trimming, and condvar/cell wait replacing 1ms sleep polling. Focused lifecycle/cancellation contracts and paired measurements are recorded.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/",
        "tests/",
        "docs/",
        "bench/",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 6,
      "overlapNote": "Shared Task/Basic, Executor, Runtime/Basic, Io and docs/PERFORMANCE surfaces with the other downstream asks; concurrent work is integrated by the conductor, with semantic conflicts sent back to the owning item.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "await-context/stream-job/inline-completion/blocking-pool/drain/ticketing contracts preserve cancellation and owner-lane semantics",
        "no 1ms sleep polling remains on the targeted wait paths; limits documented",
        "paired measurements and PERFORMANCE record; no scheduler/progress proof claim"
      ],
      "commit": "runtime: add async and executor fast-path primitives"
    }
  ]
}
```

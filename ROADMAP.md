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
    }
  ]
}
```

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

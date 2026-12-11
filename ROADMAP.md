# Roadmap: 0.12.0 dependent-unblocking runtime and ownership work

0.12.0 prioritizes what dependent libraries need to ship a feature: owner atomics, the broader
cross-carrier cancellation, the multi-carrier caller-owned serve, the service placement answer,
and the contract/test gaps that pins depend on. Proof credibility (#114-#116) and Windows (#60)
are deferred by design: they cost dependent-unblocking capacity without shipping a dependent
feature.

```json
{
 "version": 2,
 "collector": "dag/leanin-0.12",
 "base": "fd0446f183c1b131c9f034a4af34c09de9fe8a5d",
 "merge": "merge",
 "delivery": "branch",
 "ci": "advisory",
 "gate": "nix develop -c lake build",
 "items": [
  {
   "id": "O1",
   "title": "Carrier owner records behind a real atomic (C3, #103)",
   "outcome": "The carrier owner records are published and read through a real atomic whose ordering is defined, so the owner check has a stated memory model rather than a tests-only assumption; the owner-only default is unchanged.",
   "dependsOn": [],
   "ownedPaths": [
    "LeanIn/Sched/Executor.lean",
    "LeanIn/Runtime/Net.lean",
    "LeanIn/Test/Control.lean",
    "tests/"
   ],
   "overlap": "serialize",
   "overlapNote": "Touches Net.lean and Test/Control, shared with O2/O3/O4.",
   "order": 10,
   "profile": "Assurance",
   "workflow": "build-first",
   "branch": "wi/o1-owner-atomics",
   "evidence": [
    "the owner atomic's ordering stated and exercised; the owner-only refusal contract unchanged",
    "the PC1/owner-loop Then that currently fails is re-checked against the changed publication"
   ],
   "commit": "runtime: publish carrier owner records through a real atomic"
  },
  {
   "id": "O2",
   "title": "Broader cross-carrier cancellation (#68, #88, #111)",
   "outcome": "Cross-executor and foreign Pinned.cancel are a defined surface with the wake, already-stopped, duplicate and exact-once outcomes asserted, or explicitly narrowed with a documented boundary; the same-executor non-owner route from 0.11.0 is unchanged.",
   "dependsOn": [],
   "ownedPaths": [
    "LeanIn/Task/Basic.lean",
    "LeanIn/Task/Sync.lean",
    "LeanIn/Runtime/Basic.lean",
    "LeanIn/Runtime/Net.lean",
    "LeanIn/Net/Tcp.lean",
    "LeanIn/Test/Control.lean",
    "tests/"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Task/Basic with O3 and Net.lean/Test/Control/tests with O1/O3/O4.",
   "order": 20,
   "profile": "Assurance",
   "workflow": "build-first",
   "branch": "wi/o2-cross-carrier-cancel",
   "evidence": [
    "the PA10 outcomes reach their own Then on the fixed tree (foreign wake, stopped route, duplicate, exact-once)",
    "the same-executor cancellation contracts still pass unchanged"
   ],
   "commit": "runtime: define the broader cross-carrier cancellation surface"
  },
  {
   "id": "O3",
   "title": "Multi-carrier caller-owned serve (#118)",
   "outcome": "With lp owned by the caller and carriers started at indices 1+, admitted bodies and their stored client-completion chain reach the caller's lane; the single-caller shape and the group routes are unchanged.",
   "dependsOn": [
    "O2"
   ],
   "ownedPaths": [
    "LeanIn/Runtime/Basic.lean",
    "LeanIn/Runtime/Net.lean",
    "LeanIn/Runtime/Io.lean",
    "LeanIn/Test/Control.lean",
    "tests/"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Runtime/Basic with O2; Net/Io/Test/Control/tests with O1/O2/O4.",
   "order": 30,
   "profile": "Assurance",
   "workflow": "build-first",
   "branch": "wi/o3-multi-carrier-serve",
   "evidence": [
    "the #78 caller/worker-0 observations plus at least one active carrier, bodies and same-loop clients reach lp",
    "the post-return and close behavior unchanged"
   ],
   "commit": "runtime: serve on a caller-owned loop with carriers active"
  },
  {
   "id": "O4",
   "title": "Service placement across carriers (#117)",
   "outcome": "Accepted service requests either dispatch across carriers or the public docs state the best-effort placement explicitly; the blocking-handler serialization is documented or removed.",
   "dependsOn": [
    "O3"
   ],
   "ownedPaths": [
    "LeanIn/Runtime/Basic.lean",
    "LeanIn/Runtime/Net.lean",
    "LeanIn/Async/Service.lean",
    "LeanIn/Test/Control.lean",
    "docs/interface.md",
    "tests/"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares the serve/placement machinery with O3; docs/interface.md with no other item.",
   "order": 40,
   "profile": "Assurance",
   "workflow": "build-first",
   "branch": "wi/o4-service-placement",
   "evidence": [
    "accepted requests dispatch (or the documented placement is exercised) with the stated guarantee"
   ],
   "commit": "runtime: state or implement service placement across carriers"
  },
  {
   "id": "O5",
   "title": "Contract/test gap set (#91, #89, #92, #109, #110)",
   "outcome": "The named stale or blocked checks either pass with corrected contracts or are recorded with precise, evidence-backed reasons; no excluded check is counted as a pass.",
   "dependsOn": [],
   "ownedPaths": [
    "LeanIn/Model/",
    "LeanIn/Test/Control.lean",
    "tests/",
    "README.md",
    "docs/PLAN.md",
    "docs/decisions.md"
   ],
   "overlap": "serialize",
   "overlapNote": "Shares Test/Control and tests with O1-O4; run after a runtime item if both touch Control.",
   "order": 50,
   "profile": "Standard",
   "workflow": "build-first",
   "branch": "wi/o5-contract-gaps",
   "evidence": [
    "each named check's status and its reason recorded; passing checks reach their Then"
   ],
   "commit": "tests: close the contract gaps between stale fixtures and the runtime"
  }
 ]
}
```

## Deferred

- #114-#116 proof credibility (state-or-prove; the multi-week part), #60 Windows.
- Downstream-owned work in sc-http-lean and nats-lean (h2, websocket, JetStream, service policy).
- #91 PA9-state is folded into O5; if its reference is already gone it closes without code.
- O5 also carries two pre-existing docs claims found during O1's wiki stage: README.md:185's
  "D0-D22, all closed" (decisions.md now has D0-D29), and the 0.12 ROADMAP/index absence in
  README.md's docs index and docs/PLAN.md; correct both under O5's Standard docs scope.
- The nats-lean P5-pinning (#91) and local-await (#94) questions are answered by O1/O2/O3's
  outcomes; no separate LeanIn item is opened until the downstream repins and reports a gap.

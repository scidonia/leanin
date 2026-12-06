# Roadmap: the pinned executor-local path

This roadmap covers the work after the 0.7.0 release: making the carrier-local (pinned) path the default for
server and service handlers, with cross-carrier work the explicit surface. The decision and its evidence are in
`docs/decisions.md` (D28) and issue #62.

The collector is `feat/pinned-local`; every item lands on it and the whole is one pull request to `main`.

## How to read this

- **P1 — the structural removals.** Executor and carrier bookkeeping that is unreachable or only protected by the
  join; no behavior change. The existing scenarios are the gate.
- **P2 — the owner-only pinned lane.** The push split into an owner verb (lane only, no readiness bit, no wake)
  and a foreign verb (lane, bit, broadcast); the worker index travels in the step context and the delivery route
  selects the verb by caller identity.
- **P3 — the pinned-by-default and shared-explicit surfaces.** `PinnedConn → Pinned α` as the ordinary handler;
  crossing by `Shared`/`SharedTask`; a foreign await fails loudly.
  P3 places the shared request scope in `LeanIn/Runtime/Scope.lean` to break the `Net`/`VM` import cycle. Scope remains opaque: its scheduling operation reuses the private cancellation token to preserve the base sleep-specific abort reason during timer-dequeue cancellation; no token accessor is exposed.
  The stock-handler compatibility adapter uses this pinned stream route and preserves its existing response behavior.
- **P4 — the one-shot cells behind a real atomic.** The connection route and the carrier owner record published
  once and read without a mutex, with a real atomic carrying the publication.

## Shared paths

The runtime loop files are shared by every item; the whole DAG is one serialize component, landed in order
P1 → P2 → P3 → P4. This is intentional: the same connection and executor surfaces are edited by each stage, and
concurrent edits to them would be resolved at every merge instead of once.

## Interfaces

| id | name | owner | surface |
|---|---|---|---|
| `PINNED` | the owner-only pinned lane, the two push verbs, and the worker index in the step context | P2 | `LeanIn/Sched/Executor.lean`, `LeanIn/Runtime/Io.lean` |

P3 and P4 consume `PINNED`; the lane's shape is settled when P2 lands.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#steering",
      "reason": "The per-loop-listener contract's executable scenarios are PL1-PL3 and C4; PL4 does not exist (P1 report).",
      "changes": [
        {
          "item": "P2",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "tests/pinned-lane-contract.sh PL1-PL2: an owner-made push takes no readiness bit and wakes nobody; a timer-delivered foreign push wakes the owner",
            "tests/per-carrier-loop-contract.sh SC28-SC35",
            "tests/per-loop-listener-contract.sh PL1-PL4",
            "tests/executor-contract.sh SC24",
            "tests/transport-acceptance.sh"
          ],
          "to": [
            "tests/pinned-lane-contract.sh PL1-PL2: an owner-made push takes no readiness bit and wakes nobody; a timer-delivered foreign push wakes the owner",
            "tests/per-carrier-loop-contract.sh SC28-SC35",
            "tests/per-loop-listener-contract.sh PL1-PL3 and C4",
            "tests/executor-contract.sh SC24",
            "tests/transport-acceptance.sh"
          ]
        },
        {
          "item": "P4",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "the raw-registry check with NETUV_RAW_CHECK=1",
            "a timer-delivered completion in the pinned-lane contract",
            "tests/per-loop-listener-contract.sh PL1-PL4",
            "tests/transport-acceptance.sh"
          ],
          "to": [
            "the raw-registry check with NETUV_RAW_CHECK=1",
            "a timer-delivered completion in the pinned-lane contract",
            "tests/per-loop-listener-contract.sh PL1-PL3 and C4",
            "tests/transport-acceptance.sh"
          ]
        }
      ]
    },
    {
      "revision": 3,
      "source": "#steering",
      "reason": "The outcome names the default server handler; the ordinary serving routes live in Runtime/Net.lean and their callers must follow the new default.",
      "changes": [
        {
          "item": "P3",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "docs/decisions.md"
          ]
        }
      ]
    },
    {
      "revision": 4,
      "source": "#steering",
      "reason": "The pinned default changes the server placement the HT1 and per-loop-listener contracts assert; they must observe the new route rather than fail. No outcome narrowing.",
      "changes": [
        {
          "item": "P3",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "docs/decisions.md"
          ]
        }
      ]
    },
    {
      "revision": 5,
      "source": "#steering",
      "reason": "The pinned default changes the SC34 server record; its parser must observe the route instead of rejecting it, and P1's stale per-carrier evidence must be re-run.",
      "changes": [
        {
          "item": "P3",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "docs/decisions.md"
          ]
        }
      ]
    },
    {
      "revision": 6,
      "source": "#steering",
      "reason": "The pinned routes replace the handler signature; the StdHandler adapter and the raw-vm contract drivers must observe it. The P2 pinned-lane contract is a conductor-granted shared surface this item also updates.",
      "changes": [
        {
          "item": "P3",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Http/StdHandler.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh",
            "docs/decisions.md"
          ]
        }
      ]
    },
    {
      "revision": 7,
      "source": "#user",
      "reason": "The user authorized extracting the shared Scope foundation to break the existing Net/VM import cycle, while preserving Scope opacity and not exposing its cancellation token.",
      "changes": [
        {
          "item": "P3",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Http/StdHandler.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Http/StdHandler.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh",
            "docs/decisions.md"
          ]
        }
      ]
    },
    {
      "revision": 8,
      "source": "#user",
      "reason": "The user chose exact preservation of the base sleep-cancellation reason and authorized one opaque Scope scheduling operation without exposing its token; SCR1 will prove the observable race behavior.",
      "changes": [
        {
          "item": "P3",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "a compile-time pinned/shared boundary witness",
            "tests/pinned-api-contract.sh: a foreign await is refused and a pinned handler's awaits stay on the carrier",
            "the handler, per-carrier and transport scenarios",
            "red-before-green for the refusal"
          ],
          "to": [
            "a compile-time pinned/shared boundary witness",
            "tests/pinned-api-contract.sh: a foreign await is refused and a pinned handler await stays on the carrier",
            "the handler, per-carrier and transport scenarios",
            "red-before-green for the refusal",
            "tests/pinned-api-contract.sh SCR1: a scoped sleep retains the base sleep-specific abort reason when scope cancellation races timer dequeue, with same-run affirmative controls and observed pre-fix red"
          ]
        },
        {
          "item": "P3",
          "field": "outcome",
          "kind": "criterion",
          "from": "The default server handler receives a pinned connection whose awaits, spawns and cancellation stay on its carrier, and crossing requires the explicit shared type and verb; a foreign await fails loudly.",
          "to": "The default server handler receives a pinned connection whose awaits, spawns and cancellation stay on its carrier, and crossing requires the explicit shared type and verb; a foreign await fails loudly, and a scoped sleep cancelled during timer dequeue retains the base sleep-specific abort reason."
        }
      ]
    },
    {
      "revision": 9,
      "source": "#user",
      "reason": "The user authorized the stock-handler compatibility adapter and its probe migration as part of P3.",
      "changes": [
        {
          "item": "P3",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Http/StdHandler.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Pinned.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Http/StdHandler.lean",
            "LeanIn/Http/Compat.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/StreamEcho.lean",
            "LeanIn/Exe/StdEcho.lean",
            "LeanIn/Exe/StdBench.lean",
            "LeanIn/Exe/DrainDeadline.lean",
            "LeanIn/Exe/CompatProbe.lean",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh",
            "tests/executor-contract.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh",
            "docs/decisions.md"
          ]
        }
      ]
    }
  ],
  "collector": "feat/pinned-local",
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
      "overlapNote": "Executor and loop bookkeeping shared with P2 and P4",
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
      "overlapNote": "Executor and loop bookkeeping shared with P1 and P4",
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
      "id": "P3",
      "title": "Pinned-by-default and shared-explicit surfaces",
      "outcome": "The default server handler receives a pinned connection whose awaits, spawns and cancellation stay on its carrier, and crossing requires the explicit shared type and verb; a foreign await fails loudly, and a scoped sleep cancelled during timer dequeue retains the base sleep-specific abort reason.",
      "dependsOn": [
        "P2"
      ],
      "consumes": [
        "PINNED"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Multi.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Runtime/Scope.lean",
        "LeanIn/Pinned.lean",
        "LeanIn/Http/Server.lean",
        "LeanIn/Http/StdHandler.lean",
        "LeanIn/Http/Compat.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Server.lean",
        "LeanIn/Exe/StreamEcho.lean",
        "LeanIn/Exe/StdEcho.lean",
        "LeanIn/Exe/StdBench.lean",
        "LeanIn/Exe/DrainDeadline.lean",
        "LeanIn/Exe/CompatProbe.lean",
        "tests/pinned-api-contract.md",
        "tests/pinned-api-contract.sh",
        "tests/executor-contract.md",
        "tests/handler-thread-contract.md",
        "tests/handler-thread-contract.sh",
        "tests/per-loop-listener-contract.md",
        "tests/per-loop-listener-contract.sh",
        "tests/per-carrier-loop-contract.md",
        "tests/per-carrier-loop-contract.sh",
        "tests/raw-vm-multi-carrier-contract.md",
        "tests/raw-vm-multi-carrier-contract.sh",
        "docs/decisions.md"
      ],
      "overlap": "serialize",
      "order": 3,
      "overlapNote": "Runtime loop and server surfaces shared with P2 and P4",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/pinned-api",
      "evidence": [
        "a compile-time pinned/shared boundary witness",
        "tests/pinned-api-contract.sh: a foreign await is refused and a pinned handler await stays on the carrier",
        "the handler, per-carrier and transport scenarios",
        "red-before-green for the refusal",
        "tests/pinned-api-contract.sh SCR1: a scoped sleep retains the base sleep-specific abort reason when scope cancellation races timer dequeue, with same-run affirmative controls and observed pre-fix red"
      ],
      "commit": "runtime: add the pinned-by-default and shared task surfaces"
    },
    {
      "id": "P4",
      "title": "One-shot cells behind a real atomic",
      "outcome": "The connection's delivery route and the carrier's owner record are written once before the body's first step and read without a mutex, with a real atomic primitive carrying the publication; a timer-delivered completion sees the route.",
      "dependsOn": [
        "P2"
      ],
      "consumes": [
        "PINNED"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean"
      ],
      "overlap": "serialize",
      "order": 4,
      "overlapNote": "Runtime loop state shared with P1-P3",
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
    }
  ]
}
```

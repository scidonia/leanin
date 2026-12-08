# Roadmap: the pinned executor-local path

This roadmap covers work after the 0.7.0 release: making carrier-local runtime primitives reusable by network
and service consumers, with cross-carrier work the explicit surface. HTTP behavior remains unchanged here;
server support stays in LeanIn's optional `LeanIn.Http` target, with the client in `sc-http-lean` (D27).

The collector is `dag/leanin-remaining`; every item lands on it. The collector is pushed as the work
proceeds, and no pull request is opened unless the user asks for one.

## How to read this

- **P1 — the structural removals.** Executor and carrier bookkeeping that is unreachable or only protected by the
  join; no behavior change. The existing scenarios are the gate.
- **P2 — the owner-only pinned lane.** The push split into an owner verb (lane only, no readiness bit, no wake)
  and a foreign verb (lane, bit, broadcast); the worker index travels in the step context and the delivery route
  selects the verb by caller identity.
- **N1 — native context identity and raw registration tickets.** Nonzero handles are opaque, monotone IDs; stale IDs cannot affect later contexts, and a completion can only claim the registration it belongs to. Same-key replacement, owner retry after an off-owner free refusal, and context-zero restart remain supported.

- **P3 — carrier-pinned runtime primitives.** Opaque `PinnedConn`, `Pinned`, `Shared`, and `PinnedTask` expose
  owner-affine task operations and leaf completion, explicit cross-carrier cancellation, foreign-await refusal,
  and opaque Scope cancellation. Existing LeanIn HTTP APIs, routes, callers, help, and behavior remain unchanged;
  this roadmap advertises no new pinned HTTP route.
- **P4 — the connection route behind a real atomic.** The delivery route published once and read
  without a mutex, with a real atomic carrying the publication. The carrier's owner-record half was deferred here
  and is delivered by **C3**: the native record is published once with a release store, read by acquire loads, and
  carries its context reference; the Lean-level `CarrierLoop.owner` lock remains a separate record.

- **P5 — the pinned typed client.** `connectPinned` returns a client handle owned by the carrier that opened it;
  `recv`, `send`, `sendAll` and `close` are `Pinned` operations over owner-only client state, suffix and slot, so
  the hot path takes no client-level cross-thread lock. Foreign cancellation, close and timeout cross explicitly
  through `Shared`, and the connection records its owning loop, so an operation resolves the loop directly instead
  of scanning the carrier registry. The shared typed client stays exactly as it is.
- **C1 — cancellation runs the cancelled task's finalizers.** The computation's own body steps stop as documented;
  its registered finalizers run exactly once as a cleanup task on the owner's route, carrying its own token, and
  the handle settles with the typed cancellation error after that cleanup completes. A task cancelled after
  completion keeps its value, and a cleanup failure is reported without replacing the cancellation. `race`'s
  immediate-settlement sentence, `docs/interface.md` and D29 move to the same semantics, and C1 is the designated
  sole writer of `tests/pinned-api-contract.md` and `.sh` — leaving PA7 asserting abort-style would turn the
  collector red the moment C1 merges.
- **C2 — cross-carrier cancellation.** A public `Pinned.cancelShared` cancels a task that left its carrier. The
  request travels to the owner's route, settles once, and a request that loses to an already-settled task changes
  nothing. PA1 and PA10, deferred from P3, are its evidence.
- **C3 — the carrier's owner records behind a real atomic.** The publication carries the context reference count
  rather than a bare pointer, so a reader cannot see a half-published owner or free the context under itself.
- **X1 — the WebSocket client leaves.** The client, its two executables, its scripted-transport harness, its
  contract and its documentation move to sc-http-lean, which already provides a WebSocket layer. LeanIn keeps the
  TCP transport underneath it and stops exporting a WebSocket module.
- **M1 - the lifetime protocol, checked.** The P4 delivery cell and the C3 owner record are modelled with proved
 invariants: a permanent first publication, no descriptor from an early read, a reader reference that outlives
 close and finalization, bind/free serialization, a drain that excludes only the record's own credit, and a
 foreign wake that is queued-and-ready or already resolved. The record states, transition by transition, which
 refinement leap to the C/Lean code is still reviewed rather than proved.
- **R1 - independent callers on one loop.** Two callers can submit an operation to one carrier loop and await it
 from outside without blocking the loop; deadline and cancellation are typed and cancel only their own operation,
 a released loop reports `.closed`, and one caller's failure leaves the loop and the other caller intact. A spike
 chooses the explicit submit entry or the service-primitive shape before implementation.
- **M2 - the Multi park rule.** The model stops admitting a park while the carrier is stopping, with a reachable
 violation witness against the old rule and the Scheduler projection re-checked under the same axiom ceiling.
- **F1 - the native-registration fixture.** NR10/NR12 stop being setup-blocked because the fixture binds the
 nonzero context it drives; the owner-binding refusal and its negative control stay, and no runtime code changes.
- **S1 - a service handler stays on its carrier.** The handler machine gets the firing step's local resume route
 (or an explicit handler-push parameter), while the shell's shared push remains for cross-thread acceptance,
 publication and cancellation. A carrier-bound handler resource survives an await, and the contract observes the
 continuation carrier on two carriers.
- **S2 - serving with a caller-owned loop.** A public serve/serveShared entry accepts a caller-owned
 `CarrierLoop` and drives it (or returns the loop it owns), so a handler context and its per-loop clients share
 the serving loop; simple serving keeps its internal-loop route. It lands after the handler-affinity work.

## Shared paths

The overlapping executor and loop paths are one serialize component, landed in order
P1 → P2 → N1 → P3 → P4 → C3 → C1 → C2 → P5. `LeanIn/Runtime/Io.lean` is shared across the component; `c/netuv.c`
is shared by N1, P4 and C3. C3 moved ahead of the cancellation chain because it consumes only P4 and was waiting
behind a decision that had not been made. X1 owns no path in that component; it runs alongside and lands on its own
evidence, but `transport-acceptance.sh` is cited by C1, C3 and P5, so those items are re-gated on the merged script.

One advisory finding is recorded rather than repaired: `LeanIn/Exe/WsClient.lean` imports `LeanIn/Net/Tcp.lean`,
which P5 owns, but X1 deletes that importer, so an edge into P5 would serialise X1 behind the whole cancellation
chain for a dependency that disappears with the file. If X1 ever has to *modify* `Tcp.lean`, it takes the edge.

P5 also needs the run-spanning loop entry points (`Runtime.withCarrierLoop` / `Runtime.runOn`, issue #69): a
pinned client is only meaningful when the loop that owns it outlives a single operation.

## Interfaces

| id | name | owner | surface |
|---|---|---|---|
| `PINNED` | the owner-only pinned lane, the two push verbs, and the worker index in the step context | P2 | `LeanIn/Sched/Executor.lean`, `LeanIn/Runtime/Io.lean` |
| `NATIVE1` | opaque native context handles and ticketed raw-operation registrations | N1 | `c/netuv.c`, `LeanIn/Runtime/Io.lean` |
| `CANCELLATION` | typed cancellation: exactly-once settlement, the delivered error, and whether a cancelled body runs its finalizers | C1 | `LeanIn/Task/Basic.lean`, `LeanIn/Runtime/Net.lean` |

N1, P3, P4 and P5 consume `PINNED`; P3 and P4 also consume `NATIVE1`; C2 and P5 consume `CANCELLATION`. Each
interface is settled when its owner lands.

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
    },
    {
      "revision": 10,
      "source": "#user",
      "reason": "Defer new LeanIn HTTP APIs and caller migration until sc-http-lean has server support; retain only reusable runtime outcomes.",
      "changes": [
        {
          "item": "P3",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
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
          "to": [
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
          "basis": "boundary"
        },
        {
          "item": "P3",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "a compile-time pinned/shared boundary witness",
            "tests/pinned-api-contract.sh: a foreign await is refused and a pinned handler await stays on the carrier",
            "the handler, per-carrier and transport scenarios",
            "red-before-green for the refusal",
            "tests/pinned-api-contract.sh SCR1: a scoped sleep retains the base sleep-specific abort reason when scope cancellation races timer dequeue, with same-run affirmative controls and observed pre-fix red"
          ],
          "to": [
            "public-consumer compile-time witness for PinnedConn, Pinned, Shared, PinnedTask, LeafResult, and awaitLeaf",
            "runtime owner/completion/cancellation controls at the public runtime boundary",
            "Scope timer-dequeue cancellation preserves the exact base sleep-specific abort reason, with same-run affirmative controls and a new own-Then red on the current base",
            "tests/pinned-api-contract.md/.sh: runtime-only C1-C4 outcomes; no HTTP or BodyReader PA9 selectors",
            "N1 accepted NATIVE1 interface and its native safety controls as a prerequisite",
            "nix develop -c lake build LeanIn.Exe.Controls",
            "nix develop -c bash tests/compat-handler.sh as an unchanged compatibility regression",
            "nix develop -c bash tests/http-stream.sh as an unchanged streaming regression"
          ]
        },
        {
          "item": "P3",
          "field": "outcome",
          "kind": "criterion",
          "from": "The default server handler receives a pinned connection whose awaits, spawns and cancellation stay on its carrier, and crossing requires the explicit shared type and verb; a foreign await fails loudly, and a scoped sleep cancelled during timer dequeue retains the base sleep-specific abort reason.",
          "to": "After N1, LeanIn exposes the opaque carrier-pinned runtime/task and Scope-cancellation primitives for a future sc-http-lean server, while every existing LeanIn HTTP API, route, caller, help surface, and behavior remains unchanged; P3 advertises no new pinned HTTP route."
        }
      ]
    },
    {
      "revision": 11,
      "source": "#user",
      "reason": "User chose the delivered-cancellation model: cleanup runs as its own owner-route task and the handle settles after it. Scope grows by Leaf.lean (the shared Runtime.cancel/race route), the two docs that state the old guarantee, and PA7.",
      "changes": [
        {
          "item": "C1",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh"
          ],
          "to": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Leaf.lean",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh"
          ],
          "basis": "boundary"
        },
        {
          "item": "C1",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "tests/cancel-finalizer-contract.sh CF1-CF4: a cancelled body's finalizer runs exactly once; a task cancelled after completion keeps its value; a failing finalizer does not mask the cancellation; the Pinned.finally hook is observed on the cancellation path",
            "tests/pinned-api-contract.sh PA7: the finalizer counts move to the new semantics with the same-run positive control",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work still settles once, closes, and now runs its cleanup"
          ],
          "to": [
            "tests/cancel-finalizer-contract.sh CF1-CF5: a cancelled body's finalizer runs exactly once as its own cleanup task; the handle settles after cleanup; a late cancellation preserves a completed value; a cleanup failure does not replace the cancellation; a cleanup that parks completes through the owner route",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ]
        },
        {
          "item": "C1",
          "field": "outcome",
          "kind": "criterion",
          "from": "Cancelling a task delivers the cancellation into the task body, so the body unwinds and runs its finalizer exactly once, while the task still settles exactly once with the typed cancellation error. A task cancelled after it completed keeps its value; a finalizer that fails does not replace or mask the cancellation. The abort-style behaviour is replaced, not offered alongside.",
          "to": "Cancelling a task stops its body's steps and runs the computation's registered finalizers exactly once as a cleanup task on the owner's route, carrying its own token; the handle settles with the typed cancellation error after that cleanup completes. A request that loses to an already-completed task changes no value, and a cleanup failure is reported without replacing the cancellation."
        }
      ]
    },
    {
      "revision": 12,
      "source": "#user",
      "reason": "User authorised correcting C3 to the native owner record only: the timer-route clause belonged to P4 and PL1/PL2 are its regression, and the new C3 contract files are added to the item's evidence.",
      "changes": [
        {
          "item": "C3",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean"
          ],
          "to": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "tests/native-owner-publication-contract.md",
            "tests/native-owner-publication-contract.sh"
          ]
        },
        {
          "item": "C3",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "the raw-registry check with NETUV_RAW_CHECK=1",
            "tests/pinned-lane-contract.sh PL1-PL2 and tests/per-loop-listener-contract.sh PL1-PL3 and C4",
            "tests/transport-acceptance.sh"
          ],
          "to": [
            "tests/native-owner-publication-contract.sh NO1-NO3: the publication property at its observable boundary, or the documented source-review record where no public boundary reaches it",
            "the raw-registry check with NETUV_RAW_CHECK=1",
            "tests/pinned-lane-contract.sh PL1-PL2: P4's route regression, not a C3 outcome",
            "tests/per-loop-listener-contract.sh PL1-PL3 and C4",
            "tests/transport-acceptance.sh"
          ]
        },
        {
          "item": "C3",
          "field": "outcome",
          "kind": "criterion",
          "from": "A carrier's owner record is published once before the body's first step and read without a mutex, through a publication that carries the context reference count rather than a bare pointer, so a reader cannot observe a half-published owner and cannot free the context under itself; a timer-delivered completion still sees the route.",
          "to": "A carrier's native per-carrier owner record is published once before the body's first step and read without a mutex, through a publication that carries the context reference count, so a reader cannot observe a half-published owner and cannot free the context under itself."
        }
      ]
    },
    {
      "revision": 13,
      "source": "#user",
      "reason": "User chose the handle-records-its-carrier model: same-carrier stays lock-free, a foreign operation is refused rather than migrated, crossing is explicit, and the driver entry names the worker it services.",
      "changes": [
        {
          "item": "P5",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "tests/pinned-client-contract.sh PC1-PC4: a client opened pinned to the opening carrier performs recv, send, sendAll and close on that carrier, with the carrier identity observed at each operation",
            "tests/pinned-client-contract.sh PC5: a foreign cancel and a foreign close cross through Shared and are each observed exactly once",
            "tests/tcp-client-contract.sh TC1-TC9: the shared client's behaviour is unchanged",
            "tests/transport-acceptance.sh"
          ],
          "to": [
            "tests/pinned-client-contract.sh PC1-PC4: a client opened pinned to the opening carrier performs recv, send, sendAll and close on that carrier, with the carrier identity observed at each operation",
            "tests/pinned-client-contract.sh PC5: a foreign cancel and a foreign close cross through Shared and are each observed exactly once",
            "tests/pinned-client-contract.sh PC6: a foreign data operation is refused rather than migrated",
            "tests/pinned-client-contract.sh PC7: a driver entry services a client owned by a non-zero worker",
            "tests/tcp-client-contract.sh TC1-TC9: the shared client's behaviour is unchanged",
            "tests/transport-acceptance.sh"
          ]
        },
        {
          "item": "P5",
          "field": "outcome",
          "kind": "criterion",
          "from": "A typed client can be opened pinned to the carrier that opens it: connectPinned returns a handle owned by that carrier, recv, send, sendAll and close are Pinned operations over owner-only client state, suffix and slot, the hot path takes no client-level cross-thread lock, foreign cancellation, close and timeout cross explicitly through Shared, and the connection records its owning loop so an operation resolves the loop directly instead of scanning the process-global carrier registry. The shared typed client keeps its current API and behaviour.",
          "to": "A typed client can be opened pinned to the carrier that opens it: connectPinned returns a handle that records its owning carrier, and recv, send, sendAll and close are Pinned operations over owner-only client state, suffix and slot, so the same-carrier path takes no client-level cross-thread lock. An operation from another carrier is refused rather than migrated; foreign cancellation, close and timeout cross explicitly through Shared; moving a handle is an explicit conversion. A driver entry names the worker it runs for, so a program can service any carrier, not only worker 0. The connection records its owning loop, so an operation resolves it directly instead of scanning the carrier registry. The shared typed client keeps its current API and behaviour."
        }
      ]
    },
    {
      "revision": 14,
      "source": "#user",
      "reason": "User chose B for cleanup-failure reporting: the cancelled handle exposes an awaitable cleanup handle, so a cleanup failure is observable without a global sink and without replacing the cancellation. One new CF scenario pins it.",
      "changes": [
        {
          "item": "C1",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "tests/cancel-finalizer-contract.sh CF1-CF5: a cancelled body's finalizer runs exactly once as its own cleanup task; the handle settles after cleanup; a late cancellation preserves a completed value; a cleanup failure does not replace the cancellation; a cleanup that parks completes through the owner route",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ],
          "to": [
            "tests/cancel-finalizer-contract.sh CF1-CF5: a cancelled body's finalizer runs exactly once as its own cleanup task; the handle settles after cleanup; a late cancellation preserves a completed value; a cleanup that parks completes through the owner route; the cancelled handle settles with the cancellation error even when cleanup fails",
            "tests/cancel-finalizer-contract.sh CF6: a failing cleanup is observable on the cleanup handle, while the cancelled handle reports the cancellation error unchanged, and a race loser's cleanup handle is dropped with that documented",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ]
        }
      ]
    },
    {
      "revision": 15,
      "source": "#proposal",
      "reason": "C3 creates only tests/native-owner-publication-contract.md; the unused .sh path is removed from its scope. The evidence line still permits the source-review record, so no criterion changes.",
      "changes": [
        {
          "item": "C3",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "tests/native-owner-publication-contract.md",
            "tests/native-owner-publication-contract.sh"
          ],
          "to": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "tests/native-owner-publication-contract.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 16,
      "source": "#user",
      "reason": "User requires modelling and machine-checked proofs for cancellation interleavings: an extremely reliable executor is the goal. C1 gains a Lean cancellation model with proved invariants, an axiom audit, reachable non-vacuity witnesses, and a differential oracle comparing runtime scenario records to model-computed transitions.",
      "changes": [
        {
          "item": "C1",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Leaf.lean",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh"
          ],
          "to": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Model/Cancel.lean",
            "LeanIn/Test/CancelModel.lean",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/cancel-model-contract.md",
            "tests/cancel-model-contract.sh",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh"
          ]
        },
        {
          "item": "C1",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "tests/cancel-finalizer-contract.sh CF1-CF5: a cancelled body's finalizer runs exactly once as its own cleanup task; the handle settles after cleanup; a late cancellation preserves a completed value; a cleanup that parks completes through the owner route; the cancelled handle settles with the cancellation error even when cleanup fails",
            "tests/cancel-finalizer-contract.sh CF6: a failing cleanup is observable on the cleanup handle, while the cancelled handle reports the cancellation error unchanged, and a race loser's cleanup handle is dropped with that documented",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ],
          "to": [
            "LeanIn/Model/Cancel.lean: the cancellation state machine with machine-checked invariants (exactly-once cleanup, settle-after-pending, no early .ok (), observers after cleanup, cleanup failure not replacing cancellation, no double completion), each theorem's #print axioms recorded and each invariant reached by a transition-built non-vacuity witness",
            "tests/cancel-model-contract.sh CM1-CM4: runtime scenario records are compared against independently computed model transitions and fail on the first mismatch, with a same-run mismatch control",
            "tests/cancel-finalizer-contract.sh CF1-CF9: cancelled body finalizer exactly once on the owner route; settle after cleanup; late cancellation preserves a completed value; cleanup failure observable on the cleanup handle while the cell keeps the cancellation error; registration-loss and ordinary-path races; the ordinary-path finalizer failure and first-wins cases",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ]
        },
        {
          "item": "C1",
          "field": "outcome",
          "kind": "criterion",
          "from": "Cancelling a task stops its body's steps and runs the computation's registered finalizers exactly once as a cleanup task on the owner's route, carrying its own token; the handle settles with the typed cancellation error after that cleanup completes. A request that loses to an already-completed task changes no value, and a cleanup failure is reported without replacing the cancellation.",
          "to": "Cancelling a task stops its body's steps and runs the computation's registered finalizers exactly once as a cleanup task on the owner's route, carrying its own token; the handle settles with the typed cancellation error after that cleanup completes. A request that loses to an already-completed task changes no value, and a cleanup failure is reported without replacing the cancellation. The cancellation state machine is modelled in Lean with machine-checked invariants: cleanup runs exactly once per registered finalizer; the cell never settles before counted cleanup completes; .ok () is never published while cleanup is pending; settlement observers fire only after cleanup; a cleanup failure never replaces the cancellation error; and no completion is accounted twice. Runtime scenario records are compared against model-computed transitions."
        }
      ]
    },
    {
      "revision": 17,
      "source": "#user",
      "reason": "The model is the primary underpinning and its limits must be part of the proof obligation: a refinement-leaps record for every abstract transition, with implementation anchors, assumed primitive semantics (Lean runtime, libuv, C memory model), and what a future mechanical refinement would still have to establish. The record states that the model proves the protocol, not the FFI implementation.",
      "changes": [
        {
          "item": "C1",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "LeanIn/Model/Cancel.lean: the cancellation state machine with machine-checked invariants (exactly-once cleanup, settle-after-pending, no early .ok (), observers after cleanup, cleanup failure not replacing cancellation, no double completion), each theorem's #print axioms recorded and each invariant reached by a transition-built non-vacuity witness",
            "tests/cancel-model-contract.sh CM1-CM4: runtime scenario records are compared against independently computed model transitions and fail on the first mismatch, with a same-run mismatch control",
            "tests/cancel-finalizer-contract.sh CF1-CF9: cancelled body finalizer exactly once on the owner route; settle after cleanup; late cancellation preserves a completed value; cleanup failure observable on the cleanup handle while the cell keeps the cancellation error; registration-loss and ordinary-path races; the ordinary-path finalizer failure and first-wins cases",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ],
          "to": [
            "LeanIn/Model/Cancel.lean: the cancellation state machine with machine-checked invariants (exactly-once cleanup, settle-after-pending, no early .ok (), observers after cleanup, cleanup failure not replacing cancellation, no double completion), each theorem's #print axioms recorded and each invariant reached by a transition-built non-vacuity witness",
            "tests/cancel-model-contract.md: a refinement-leaps section naming, per abstract transition, the implementation anchors in Task/Basic, Runtime/Leaf, Runtime/Net and Runtime/Io, the primitive semantics assumed (Lean runtime scheduling, libuv callbacks, C atomics/memory ordering), the observation or source review that currently supports the leap, and what a mechanical refinement proof would still need; it states what the model does not establish",
            "tests/cancel-model-contract.sh CM1-CM4: runtime scenario records are compared against independently computed model transitions and fail on the first mismatch, with a same-run mismatch control",
            "tests/cancel-finalizer-contract.sh CF1-CF9: cancelled body finalizer exactly once on the owner route; settle after cleanup; late cancellation preserves a completed value; cleanup failure observable on the cleanup handle while the cell keeps the cancellation error; registration-loss and ordinary-path races; the ordinary-path finalizer failure and first-wins cases",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ]
        },
        {
          "item": "C1",
          "field": "outcome",
          "kind": "criterion",
          "from": "Cancelling a task stops its body's steps and runs the computation's registered finalizers exactly once as a cleanup task on the owner's route, carrying its own token; the handle settles with the typed cancellation error after that cleanup completes. A request that loses to an already-completed task changes no value, and a cleanup failure is reported without replacing the cancellation. The cancellation state machine is modelled in Lean with machine-checked invariants: cleanup runs exactly once per registered finalizer; the cell never settles before counted cleanup completes; .ok () is never published while cleanup is pending; settlement observers fire only after cleanup; a cleanup failure never replaces the cancellation error; and no completion is accounted twice. Runtime scenario records are compared against model-computed transitions.",
          "to": "Cancelling a task stops its body's steps and runs the computation's registered finalizers exactly once as a cleanup task on the owner's route, carrying its own token; the handle settles with the typed cancellation error after that cleanup completes. A request that loses to an already-completed task changes no value, and a cleanup failure is reported without replacing the cancellation. The cancellation state machine is modelled in Lean with machine-checked invariants: cleanup runs exactly once per registered finalizer; the cell never settles before counted cleanup completes; .ok () is never published while cleanup is pending; settlement observers fire only after cleanup; a cleanup failure never replaces the cancellation error; and no completion is accounted twice. Runtime scenario records are compared against model-computed transitions. The model-to-implementation gaps are part of the obligation: every abstract transition records the implementation anchors it stands for, the primitive semantics it assumes (Lean runtime scheduling, libuv, C memory ordering), and what a future mechanical refinement would still have to establish; the record states that the model proves the protocol, not the FFI implementation."
        }
      ]
    },
    {
      "revision": 18,
      "source": "#proposal",
      "reason": "C1 now changes the Registry.drain doc comment (98-103) because delivered cancellation makes its already-ready/no-parking claim false. Comment-only; the path is added at the wave boundary for that correction.",
      "changes": [
        {
          "item": "C1",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Model/Cancel.lean",
            "LeanIn/Test/CancelModel.lean",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/cancel-model-contract.md",
            "tests/cancel-model-contract.sh",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh"
          ],
          "to": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Registry.lean",
            "LeanIn/Model/Cancel.lean",
            "LeanIn/Test/CancelModel.lean",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/cancel-model-contract.md",
            "tests/cancel-model-contract.sh",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 19,
      "source": "#proposal",
      "reason": "C1 is the conductor-designated writer of the prose-only race-loser correction at tests/executor-contract.md:527-529; the path is added for that span only.",
      "changes": [
        {
          "item": "C1",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Registry.lean",
            "LeanIn/Model/Cancel.lean",
            "LeanIn/Test/CancelModel.lean",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/cancel-model-contract.md",
            "tests/cancel-model-contract.sh",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh"
          ],
          "to": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Registry.lean",
            "LeanIn/Model/Cancel.lean",
            "LeanIn/Test/CancelModel.lean",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/executor-contract.md",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/cancel-model-contract.md",
            "tests/cancel-model-contract.sh",
            "tests/pinned-api-contract.md",
            "tests/pinned-api-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 20,
      "source": "#user",
      "reason": "User set the axiom ceiling for the cancellation model: propext and Quot.sound only; Classical.choice and sorryAx forbidden; an over-ceiling theorem blocks rather than being waived.",
      "changes": [
        {
          "item": "C1",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "LeanIn/Model/Cancel.lean: the cancellation state machine with machine-checked invariants (exactly-once cleanup, settle-after-pending, no early .ok (), observers after cleanup, cleanup failure not replacing cancellation, no double completion), each theorem's #print axioms recorded and each invariant reached by a transition-built non-vacuity witness",
            "tests/cancel-model-contract.md: a refinement-leaps section naming, per abstract transition, the implementation anchors in Task/Basic, Runtime/Leaf, Runtime/Net and Runtime/Io, the primitive semantics assumed (Lean runtime scheduling, libuv callbacks, C atomics/memory ordering), the observation or source review that currently supports the leap, and what a mechanical refinement proof would still need; it states what the model does not establish",
            "tests/cancel-model-contract.sh CM1-CM4: runtime scenario records are compared against independently computed model transitions and fail on the first mismatch, with a same-run mismatch control",
            "tests/cancel-finalizer-contract.sh CF1-CF9: cancelled body finalizer exactly once on the owner route; settle after cleanup; late cancellation preserves a completed value; cleanup failure observable on the cleanup handle while the cell keeps the cancellation error; registration-loss and ordinary-path races; the ordinary-path finalizer failure and first-wins cases",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ],
          "to": [
            "LeanIn/Model/Cancel.lean: the cancellation state machine with machine-checked invariants (exactly-once cleanup, settle-after-pending, no early .ok (), observers after cleanup, cleanup failure not replacing cancellation, no double completion), each theorem audited against the propext/Quot.sound ceiling with no Classical.choice or sorryAx, and each invariant reached by a transition-built non-vacuity witness",
            "tests/cancel-model-contract.md: a refinement-leaps section naming, per abstract transition, the implementation anchors in Task/Basic, Runtime/Leaf, Runtime/Net and Runtime/Io, the primitive semantics assumed (Lean runtime scheduling, libuv callbacks, C atomics/memory ordering), the observation or source review that currently supports the leap, and what a mechanical refinement proof would still need; it states what the model does not establish",
            "tests/cancel-model-contract.sh CM1-CM4: runtime scenario records are compared against independently computed model transitions and fail on the first mismatch, with a same-run mismatch control",
            "tests/cancel-finalizer-contract.sh CF1-CF9: cancelled body finalizer exactly once on the owner route; settle after cleanup; late cancellation preserves a completed value; cleanup failure observable on the cleanup handle while the cell keeps the cancellation error; registration-loss and ordinary-path races; the ordinary-path finalizer failure and first-wins cases",
            "tests/pinned-api-contract.sh PA7: finalizer counts moved to the delivered-cancellation semantics, with the same-run positive control kept",
            "tests/executor-contract.sh SC16 and the race contract: a loser is cancelled immediately and settles after its cleanup, and the docs state that sentence",
            "tests/tcp-client-contract.sh TC1-TC9 and tests/transport-acceptance.sh: cancelling socket work settles once, closes, and runs its cleanup",
            "a drain scenario: Registry.drain waits for cleanup through the handle cell without blocking the carrier"
          ]
        },
        {
          "item": "C1",
          "field": "outcome",
          "kind": "criterion",
          "from": "Cancelling a task stops its body's steps and runs the computation's registered finalizers exactly once as a cleanup task on the owner's route, carrying its own token; the handle settles with the typed cancellation error after that cleanup completes. A request that loses to an already-completed task changes no value, and a cleanup failure is reported without replacing the cancellation. The cancellation state machine is modelled in Lean with machine-checked invariants: cleanup runs exactly once per registered finalizer; the cell never settles before counted cleanup completes; .ok () is never published while cleanup is pending; settlement observers fire only after cleanup; a cleanup failure never replaces the cancellation error; and no completion is accounted twice. Runtime scenario records are compared against model-computed transitions. The model-to-implementation gaps are part of the obligation: every abstract transition records the implementation anchors it stands for, the primitive semantics it assumes (Lean runtime scheduling, libuv, C memory ordering), and what a future mechanical refinement would still have to establish; the record states that the model proves the protocol, not the FFI implementation.",
          "to": "Cancelling a task stops its body's steps and runs the computation's registered finalizers exactly once as a cleanup task on the owner's route, carrying its own token; the handle settles with the typed cancellation error after that cleanup completes. A request that loses to an already-completed task changes no value, and a cleanup failure is reported without replacing the cancellation. The cancellation state machine is modelled in Lean with machine-checked invariants: cleanup runs exactly once per registered finalizer; the cell never settles before counted cleanup completes; .ok () is never published while cleanup is pending; settlement observers fire only after cleanup; a cleanup failure never replaces the cancellation error; and no completion is accounted twice. Runtime scenario records are compared against model-computed transitions. The model-to-implementation gaps are part of the obligation: every abstract transition records the implementation anchors it stands for, the primitive semantics it assumes (Lean runtime scheduling, libuv, C memory ordering), and what a future mechanical refinement would still have to establish; the record states that the model proves the protocol, not the FFI implementation. The model's axiom ceiling is propext and Quot.sound: Classical.choice and sorryAx are forbidden, and a theorem whose audit exceeds the ceiling blocks rather than being waived."
        }
      ]
    },
    {
      "revision": 21,
      "source": "#user",
      "reason": "The user confirmed the two wording decisions are already settled by the landed work: P4's owner-record half was delivered by C3 (prose and D28 already say so), and C3's evidence is the Markdown source-review record (the shell path was dropped). Align the two criterion fields with those facts.",
      "changes": [
        {
          "item": "P4",
          "field": "outcome",
          "kind": "criterion",
          "from": "The connection's delivery route is published once before the body's first step and read without a mutex, with a real atomic carrying the publication; a timer-delivered completion sees the route. The carrier's owner records keep their existing mutex: their publication is coupled to the cross-context reference count that frees the context, which a single atomic word does not carry.",
          "to": "The connection's delivery route is published once before the body's first step and read without a mutex, with a real atomic carrying the publication; a timer-delivered completion sees the route. The carrier's owner-record half was deferred here and is delivered by C3: the native record is published once with a release store, read by acquire loads, and carries its context reference; the Lean-level CarrierLoop.owner lock remains a separate record."
        },
        {
          "item": "C3",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "tests/native-owner-publication-contract.sh NO1-NO3: the publication property at its observable boundary, or the documented source-review record where no public boundary reaches it",
            "the raw-registry check with NETUV_RAW_CHECK=1",
            "tests/pinned-lane-contract.sh PL1-PL2: P4's route regression, not a C3 outcome",
            "tests/per-loop-listener-contract.sh PL1-PL3 and C4",
            "tests/transport-acceptance.sh"
          ],
          "to": [
            "tests/native-owner-publication-contract.md: the source-review record with the five propositions, the per-proposition boundary argument, the explicit weaker-than-assertion-red limit, and the NR10/NR12/NR14d/NR24 exclusions under scidonia/leanin#72",
            "the raw-registry check with NETUV_RAW_CHECK=1",
            "tests/pinned-lane-contract.sh PL1-PL2: P4's route regression, not a C3 outcome",
            "tests/per-loop-listener-contract.sh PL1-PL3 and C4",
            "tests/transport-acceptance.sh"
          ]
        }
      ]
    },
    {
      "revision": 22,
      "source": "#user",
      "reason": "The user's axiom ceiling applies to the item's proofs: propext and Quot.sound only, no Classical.choice or sorryAx, over-ceiling blocks. M1's evidence must state and meet it.",
      "changes": [
        {
          "item": "M1",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "LeanIn/Model/Cell.lean, OwnerLifetime.lean and Ordering.lean: the modelled transitions with machine-checked invariants, each theorem's #print axioms recorded, no sorryAx, and every invariant reached by a transition-built non-vacuity witness including the checked witness that still holds one reader at cell finalization and the free-without-publication case",
            "tests/lifetime-model-contract.md: the refinement-leaps table - per transition, implementation anchors in c/netuv.c and LeanIn/Runtime/Io.lean, assumed primitive semantics, current support, and what a mechanical refinement would still need; it states the model proves the protocol, not the shipped implementation",
            "tests/lifetime-model-contract.sh LM1-LM4: model-computed transitions compared against the runtime records the existing fixtures can project (raw-registry exact-ticket ownership, PL1/PL2 lane and CV wake, C4 default/exclusive control), with the stated limits that publication, reference credits and reads-from are not directly observed, and a same-run mismatch control"
          ],
          "to": [
            "LeanIn/Model/Cell.lean, OwnerLifetime.lean and Ordering.lean: the modelled transitions with machine-checked invariants, each theorem audited against the propext/Quot.sound ceiling with no Classical.choice or sorryAx, and every invariant reached by a transition-built non-vacuity witness including the checked witness that still holds one reader at cell finalization and the free-without-publication case",
            "tests/lifetime-model-contract.md: the refinement-leaps table - per transition, implementation anchors in c/netuv.c and LeanIn/Runtime/Io.lean, assumed primitive semantics, current support, and what a mechanical refinement would still need; it states the model proves the protocol, not the shipped implementation",
            "tests/lifetime-model-contract.sh LM1-LM4: model-computed transitions compared against the runtime records the existing fixtures can project (raw-registry exact-ticket ownership, PL1/PL2 lane and CV wake, C4 default/exclusive control), with the stated limits that publication, reference credits and reads-from are not directly observed, and a same-run mismatch control"
          ]
        },
        {
          "item": "M1",
          "field": "outcome",
          "kind": "criterion",
          "from": "The P4 delivery cell and C3 owner-record lifetime are modelled in Lean with machine-checked invariants: the first publication is permanent and a losing compare-exchange never replaces the winner; an early read yields none and never a descriptor; an acquired descriptor reference may outlive socket close and cell finalization while a live cell borrow prevents finalization between load and retain; bind and free serialize so a winning bind rules out off-owner sealing and a winning seal rules out publication; an admitted call blocks the drain until it releases its use; the drain excludes exactly the record's own credit, callbacks gate removal after loop retirement, and the record credit is released once after removal; a successful foreign enqueue leaves the ticket queued and ready with any parked target notified, or resolved, and an enqueue by a losing completion claimant is rejected; a matching release/acquire edge orders each field write before its read, and removing the edge admits a mixed observation; no reference decrement underflows. The record states the two refuted blanket claims (all readers released at cell finalization; unconditional exact-one publication) as scope limits, and every abstract transition carries a refinement-leaps entry (Lean runtime reference counting and FFI borrow rules, concrete mutex and atomic behaviour, stable live uv_thread_t, libuv callback and wake semantics).",
          "to": "The P4 delivery cell and C3 owner-record lifetime are modelled in Lean with machine-checked invariants: the first publication is permanent and a losing compare-exchange never replaces the winner; an early read yields none and never a descriptor; an acquired descriptor reference may outlive socket close and cell finalization while a live cell borrow prevents finalization between load and retain; bind and free serialize so a winning bind rules out off-owner sealing and a winning seal rules out publication; an admitted call blocks the drain until it releases its use; the drain excludes exactly the record's own credit, callbacks gate removal after loop retirement, and the record credit is released once after removal; a successful foreign enqueue leaves the ticket queued and ready with any parked target notified, or resolved, and an enqueue by a losing completion claimant is rejected; a matching release/acquire edge orders each field write before its read, and removing the edge admits a mixed observation; no reference decrement underflows. The record states the two refuted blanket claims (all readers released at cell finalization; unconditional exact-one publication) as scope limits, and every abstract transition carries a refinement-leaps entry (Lean runtime reference counting and FFI borrow rules, concrete mutex and atomic behaviour, stable live uv_thread_t, libuv callback and wake semantics). The proofs are audited against the axiom ceiling propext and Quot.sound only: Classical.choice and sorryAx are forbidden, and an over-ceiling theorem blocks rather than being waived."
        }
      ]
    },
    {
      "revision": 23,
      "source": "#proposal",
      "reason": "C1's CF scenarios drive the controls executable and need their record modes there; the harness paths are owned by no current item (M1 is instructed not to touch Control.lean), so C1 takes them for the cancellation scenarios.",
      "changes": [
        {
          "item": "C1",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Registry.lean",
            "LeanIn/Model/Cancel.lean",
            "LeanIn/Test/CancelModel.lean",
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
          "to": [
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
          "basis": "boundary"
        }
      ]
    }
  ],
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
      "id": "P5",
      "title": "Pinned typed client",
      "outcome": "A typed client can be opened pinned to the carrier that opens it: connectPinned returns a handle that records its owning carrier, and recv, send, sendAll and close are Pinned operations over owner-only client state, suffix and slot, so the same-carrier path takes no client-level cross-thread lock. An operation from another carrier is refused rather than migrated; foreign cancellation, close and timeout cross explicitly through Shared; moving a handle is an explicit conversion. A driver entry names the worker it runs for, so a program can service any carrier, not only worker 0. The connection records its owning loop, so an operation resolves it directly instead of scanning the carrier registry. The shared typed client keeps its current API and behaviour.",
      "dependsOn": [
        "P2",
        "N1",
        "P3",
        "C2"
      ],
      "consumes": [
        "PINNED",
        "CANCELLATION"
      ],
      "ownedPaths": [
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Net/Transport.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Io.lean",
        "tests/pinned-client-contract.md",
        "tests/pinned-client-contract.sh"
      ],
      "overlap": "serialize",
      "order": 10,
      "overlapNote": "Consumes the pinned lane, P4's one-shot route cell and the loop recorded on the connection; serialized after them and after the run-spanning loop entry points (issue #69). The shared client path stays unchanged, so the two never share a value.",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/pinned-client",
      "evidence": [
        "tests/pinned-client-contract.sh PC1-PC4: a client opened pinned to the opening carrier performs recv, send, sendAll and close on that carrier, with the carrier identity observed at each operation",
        "tests/pinned-client-contract.sh PC5: a foreign cancel and a foreign close cross through Shared and are each observed exactly once",
        "tests/pinned-client-contract.sh PC6: a foreign data operation is refused rather than migrated",
        "tests/pinned-client-contract.sh PC7: a driver entry services a client owned by a non-zero worker",
        "tests/tcp-client-contract.sh TC1-TC9: the shared client's behaviour is unchanged",
        "tests/transport-acceptance.sh"
      ],
      "commit": "client: add the pinned typed client"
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
      "id": "C2",
      "title": "Cross-carrier cancellation",
      "outcome": "A public Pinned.cancelShared cancels a task that left its carrier from any carrier: the request is delivered to the owner's route, the task settles exactly once with the given error, a request that loses to an already-settled task leaves its value unchanged, and no canceller writes the owner's cell.",
      "dependsOn": [
        "C1"
      ],
      "consumes": [
        "CANCELLATION",
        "PINNED"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Io.lean",
        "tests/pinned-api-contract.md",
        "tests/pinned-api-contract.sh"
      ],
      "overlap": "serialize",
      "order": 9,
      "overlapNote": "Runtime/Net and Runtime/Io are shared with P5 and C3; the cancellation contract it consumes is fixed by C1",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/cancel-shared",
      "evidence": [
        "tests/pinned-api-contract.sh PA10: the crossing is served and exactly-one settlement is observed",
        "tests/pinned-api-contract.sh PA1: a generated consumer compiles and runs against the public surface",
        "a losing-request scenario: a cancel after settlement leaves the value unchanged and reports the loss"
      ],
      "commit": "runtime: cancel a detached task from another carrier"
    },
    {
      "id": "C3",
      "title": "Carrier owner records behind a real atomic",
      "outcome": "A carrier's native per-carrier owner record is published once before the body's first step and read without a mutex, through a publication that carries the context reference count, so a reader cannot observe a half-published owner and cannot free the context under itself.",
      "dependsOn": [
        "P4"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean",
        "tests/native-owner-publication-contract.md"
      ],
      "overlap": "serialize",
      "order": 7,
      "overlapNote": "c/netuv.c and Runtime/Io are shared with C2 and P5; serialized after them",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/owner-atomic",
      "evidence": [
        "tests/native-owner-publication-contract.md: the source-review record with the five propositions, the per-proposition boundary argument, the explicit weaker-than-assertion-red limit, and the NR10/NR12/NR14d/NR24 exclusions under scidonia/leanin#72",
        "the raw-registry check with NETUV_RAW_CHECK=1",
        "tests/pinned-lane-contract.sh PL1-PL2: P4's route regression, not a C3 outcome",
        "tests/per-loop-listener-contract.sh PL1-PL3 and C4",
        "tests/transport-acceptance.sh"
      ],
      "commit": "runtime: publish the carrier owner record once"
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
      "order": 11,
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
      "outcome": "The P4 delivery cell and C3 owner-record lifetime are modelled in Lean with machine-checked invariants: the first publication is permanent and a losing compare-exchange never replaces the winner; an early read yields none and never a descriptor; an acquired descriptor reference may outlive socket close and cell finalization while a live cell borrow prevents finalization between load and retain; bind and free serialize so a winning bind rules out off-owner sealing and a winning seal rules out publication; an admitted call blocks the drain until it releases its use; the drain excludes exactly the record's own credit, callbacks gate removal after loop retirement, and the record credit is released once after removal; a successful foreign enqueue leaves the ticket queued and ready with any parked target notified, or resolved, and an enqueue by a losing completion claimant is rejected; a matching release/acquire edge orders each field write before its read, and removing the edge admits a mixed observation; no reference decrement underflows. The record states the two refuted blanket claims (all readers released at cell finalization; unconditional exact-one publication) as scope limits, and every abstract transition carries a refinement-leaps entry (Lean runtime reference counting and FFI borrow rules, concrete mutex and atomic behaviour, stable live uv_thread_t, libuv callback and wake semantics). The proofs are audited against the axiom ceiling propext and Quot.sound only: Classical.choice and sorryAx are forbidden, and an over-ceiling theorem blocks rather than being waived.",
      "dependsOn": [
        "P4",
        "C3"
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
      "id": "R1",
      "title": "Off-carrier submit-and-await for independent callers on one loop",
      "outcome": "Two independent IO callers can submit an operation to one carrier loop and await it from outside the carrier without blocking the loop: the owner thread keeps driving, the two callers do not serialize behind each other beyond the operation, deadline and cancellation propagate as typed causes, a dead loop reports .closed, and one caller's failure does not kill the loop or the other caller. The plan chooses, with a spike before implementation, between an explicit submit-and-await entry and the service-primitive shape, and states the handle lifetime and the owner-affinity rule.",
      "dependsOn": [
        "P5"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/off-carrier-contract.md",
        "tests/off-carrier-contract.sh"
      ],
      "overlap": "serialize",
      "order": 21,
      "overlapNote": "Runtime Basic/Io and the controls harness are shared with P5 and C1; serialized after P5 and starts from the collector's post-C1 state",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/off-carrier",
      "evidence": [
        "tests/off-carrier-contract.md and .sh OC1-OC4: two independent callers each submit and await on one loop without blocking the carrier, deadline and cancellation are typed and cancel only their own operation, a released loop reports .closed, and one caller's failure leaves the loop and the other caller intact",
        "the spike's recorded choice of entry shape with its rejected alternative, and the stated handle lifetime and owner-affinity rule",
        "the existing transport regression set on the same tree, with the off-carrier path exercised alongside it"
      ],
      "commit": "runtime: submit and await independent callers on one loop"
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
      "id": "F1",
      "title": "Bind the owner context in the native-registration fixture",
      "outcome": "The native-registration fixture binds the nonzero context it drives before any driver use, so NR10/NR12 run and pass instead of being setup-blocked; the owner-binding refusal stays in the runtime, its existing negative controls still pass, and no runtime behaviour changes.",
      "dependsOn": [],
      "ownedPaths": [
        "tests/native-registration-contract.sh",
        "tests/native-registration-contract.md",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean"
      ],
      "overlap": "serialize",
      "order": 23,
      "overlapNote": "Fixture and controls harness shared with C1's CF modes; serialized after C1 and R1 to keep one writer on Control.lean",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/nr-fixture",
      "evidence": [
        "NR10 and NR12 pass after the fixture binds the context, with the same command their setup-blocked report cites",
        "the owner-binding refusal negative control still fails a driver use on an unbound nonzero context, in the same run",
        "no runtime source diff: the item touches only the fixture and its controls mode"
      ],
      "commit": "tests: bind the context the native-registration fixture drives"
    },
    {
      "id": "S1",
      "title": "Keep service handler continuations on their carrier",
      "outcome": "A service handler's own continuations stay on its carrier after an await: the handler machine receives the firing step's local resume route (or an explicit handler-push parameter), while the service shell's shared push remains for cross-thread acceptance, publication and cancellation. A carrier-bound handler resource (an HTTP pool, a pinned client) remains usable across the await; cross-thread acceptance still works; drain and cancellation are unchanged; the contract observes the handler's continuation carrier on two carriers and that no carrier blocks on a global mutex.",
      "dependsOn": [
        "P5"
      ],
      "ownedPaths": [
        "LeanIn/Async/Service.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/service-affinity-contract.md",
        "tests/service-affinity-contract.sh"
      ],
      "overlap": "serialize",
      "order": 24,
      "overlapNote": "Service.lean is new here; the controls harness is shared with C1 and F1, so the item is serialized after F1",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/service-affinity",
      "evidence": [
        "tests/service-affinity-contract.md and .sh SA1-SA3: a handler awaiting on its carrier resumes there, a carrier-bound resource stays usable across the await, cross-thread acceptance/publication still reaches the handler, and drain/cancellation behave; run on two carriers",
        "the plan's recorded choice between the firing step's local resume route and an explicit handler-push parameter, with the shell's shared push confined to cross-thread acceptance/publication/cancellation",
        "source review of the service shell's push selection, with no global mutex and no carrier-blocking wait"
      ],
      "commit": "runtime: keep service handler continuations on their carrier"
    },
    {
      "id": "S2",
      "title": "Compose serving with a caller-owned loop",
      "outcome": "A public serve/serveShared entry accepts a caller-owned CarrierLoop and drives it (or returns the loop it owns), so a handler context and its per-loop clients share the serving loop instead of creating a second one; simple serving keeps its internal-loop route; the contract observes the caller-owned loop being driven, the handler and client exchanging on that loop, the internal serve path unchanged, and no loop leakage.",
      "dependsOn": [
        "S1"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "tests/serve-loop-contract.md",
        "tests/serve-loop-contract.sh",
        "tests/serve-loop-contract.lean"
      ],
      "overlap": "serialize",
      "order": 25,
      "overlapNote": "Runtime/Net.lean is shared with the cancellation chain; lands after S1 to keep one serving/close writer",
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/serve-loop",
      "evidence": [
        "tests/serve-loop-contract.md/.lean/.sh: the caller-owned loop is driven by the serve entry, a handler and per-loop client exchange on that same loop, the internal serve route is unchanged, and no second/leaked loop remains",
        "source review of Net.lean's serve/serveShared entry and loop ownership/return",
        "the plan's recorded choice between accepting the loop and returning the owned loop, with the simple internal-loop route preserved"
      ],
      "commit": "runtime: compose serving with a caller-owned loop"
    }
  ]
}
```

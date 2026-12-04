# LeanIn network release roadmap

This roadmap covers the open LeanIn network issues in one dependency order:

- #32 — a cancelled resolve releases its parked entry and reports what is still in flight.
- #30 — a resolver seam, a TTL cache, Happy Eyeballs, and observable resolution. R2 of that note is #32; the rest is split below so each item has one reviewable outcome.
- #33 — the OpenSSL bridge and session move to `scidonia/sc-tls-lean`; LeanIn keeps its runtime pump.
- #29 — a published tag whose tree contains `LeanIn/Net`.
- #35-#43 — thread-per-core I/O and accept ownership.
- #44-#47 — the runtime-neutral H1 core, its effect interface, the optional HTTP target, and the server boundary.

The resolver items are ordered by the interface they share. D1 makes cancellation observable; D2
wraps the lookup in a `Resolver` seam; D3 adds the cache behind that seam; D4 adds Happy Eyeballs;
D5 reports what the connect path observed. D6 is independent of the DNS work and moves the TLS
transport to the shared session package. D7 is the release item and depends on the whole set.

The second track is thread-per-core I/O (#35-#43) and the HTTP boundary (#44-#47). It follows the
DNS work because it reshapes the same shim and loop state: D10 gives the shim a loop context, D11
drives one loop per carrier, D12 pins raw work, D13 gives each loop a listener, and D14-D15 add
IPv6 and the Windows accept mode. D16-D18 extract the runtime-neutral H1 core, its effect
interface, and an optional HTTP target; D19 records the server boundary. The TLS move (D6) is
independent and is already on the collector. D7 waits for both tracks.

Each item lands on the collector through its pull request; the release item publishes `v0.7.0`
after the final gate is green. Behaviour gates are the per-item contracts named in `evidence`. The collector gate is the
library build; a build alone is compilation evidence, not runtime evidence.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "The public server records only the handler TID; observing the pump TID needs a minimal diagnostic surface.",
      "changes": [
        {
          "item": "D9",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "to": [
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Exe/Server.lean"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 3,
      "source": "#proposal",
      "reason": "Issue #36 names docs/interface.md and LeanIn/Net/Tcp.lean; the item must own both.",
      "changes": [
        {
          "item": "D8",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "docs/decisions.md",
            "docs/transport.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "docs/decisions.md",
            "docs/transport.md",
            "docs/interface.md",
            "README.md",
            "AGENTS.md",
            "LeanIn/Net/Tcp.lean"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 4,
      "source": "#proposal",
      "reason": "Issue #46 names the root LeanIn.lean doc, and the optional target may need the root imports.",
      "changes": [
        {
          "item": "D18",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "lakefile.lean",
            "LeanIn/Http.lean",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "lakefile.lean",
            "LeanIn/Http.lean",
            "LeanIn.lean",
            "README.md",
            "AGENTS.md"
          ]
        }
      ]
    },
    {
      "revision": 5,
      "source": "#proposal",
      "reason": "Moving awaitOp to Async.lean makes the async guide's location line stale.",
      "changes": [
        {
          "item": "D17",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Http/Server.lean",
            "tests/effect-interface-contract.md",
            "tests/effect-interface-contract.sh"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Http/Server.lean",
            "tests/effect-interface-contract.md",
            "tests/effect-interface-contract.sh",
            "docs/async-guide.md"
          ]
        }
      ]
    },
    {
      "revision": 6,
      "source": "#proposal",
      "reason": "The awaitOp cutover needs its four importers, and the advertised optional target needs its own route contract.",
      "changes": [
        {
          "item": "D17",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Http/Server.lean",
            "tests/effect-interface-contract.md",
            "tests/effect-interface-contract.sh",
            "docs/async-guide.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Async/Service.lean",
            "LeanIn/Exe/HandlerService.lean",
            "tests/effect-interface-contract.md",
            "tests/effect-interface-contract.sh",
            "docs/async-guide.md",
            "examples/handler-package/HandlerCheck.lean",
            "examples/handler-package/HandlerPackage.lean"
          ]
        },
        {
          "item": "D18",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "lakefile.lean",
            "LeanIn/Http.lean",
            "LeanIn.lean",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "lakefile.lean",
            "LeanIn/Http.lean",
            "LeanIn.lean",
            "README.md",
            "AGENTS.md",
            "tests/http-target-contract.md",
            "tests/http-target-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 7,
      "source": "#proposal",
      "reason": "The new .cancelled Net.Error constructor requires the exhaustive consumer in the TCP client executable.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Net.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 8,
      "source": "#proposal",
      "reason": "A .cancelled Net.Error constructor requires every exhaustive consumer and the generated contract-driver helpers.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 9,
      "source": "#proposal",
      "reason": "The ws-echo example has another exhaustive Net.Error renderer.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 10,
      "source": "#proposal",
      "reason": "The outer task-cell settlement and loser cleanup need the minimal Task API, because Task.Ctx exposes no outer cell.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 11,
      "source": "#proposal",
      "reason": "Every Task constructor must participate in the cancellation settlement API, not only Async.spawn.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 12,
      "source": "#proposal",
      "reason": "The withTimeout first-wins constructor is another runnable Task settlement path.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Time.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 13,
      "source": "#proposal",
      "reason": "The nats transport plan's Net.Error example omits .cancelled; an unmarked stale example is not acceptable.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Time.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Time.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "docs/nats-transport-plan.md",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 14,
      "source": "#proposal",
      "reason": "The resolve-cancel contract text says the native and late readings are not asserted, while its control gates them.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Time.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "docs/nats-transport-plan.md",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Time.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "docs/nats-transport-plan.md",
            "tests/resolve-cancel-contract.md",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 15,
      "source": "#proposal",
      "reason": "The RC1 shell must enforce the native/late readings the control and amended contract gate.",
      "changes": [
        {
          "item": "D5",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Time.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "docs/nats-transport-plan.md",
            "tests/resolve-cancel-contract.md",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "to": [
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Net/Resolver.lean",
            "LeanIn/Net/ResolverCache.lean",
            "LeanIn/Net/Error.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Time.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Net/Tls.lean",
            "LeanIn/Net/WebSocket.lean",
            "LeanIn/Exe/TcpClaim.lean",
            "LeanIn/Exe/TlsClient.lean",
            "LeanIn/Exe/WsClient.lean",
            "examples/ws-echo/WsEcho.lean",
            "docs/nats-transport-plan.md",
            "tests/resolve-cancel-contract.md",
            "tests/resolve-cancel-contract.sh",
            "tests/resolve-telemetry-contract.md",
            "tests/resolve-telemetry-contract.sh",
            "tests/resolver-contract.sh",
            "tests/happy-eyeballs-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 16,
      "source": "#proposal",
      "reason": "The executor contract's SC23 note says the multi-carrier entry cannot serve its socket shape; the per-loop serving fix makes that stale.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md"
          ]
        }
      ]
    },
    {
      "revision": 17,
      "source": "#proposal",
      "reason": "Server and TODO describe the pump-thread serving mechanism the per-loop change replaces.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "docs/TODO.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 18,
      "source": "#proposal",
      "reason": "The per-carrier topology removes the separate pump thread, so HT1's pump-distinct assertion must follow the per-loop listener semantics.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "docs/TODO.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "docs/TODO.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 19,
      "source": "#proposal",
      "reason": "The fixed HarnessClock is nanoseconds; SC17's millisecond expectation is stale and lives in the test module.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "docs/TODO.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Test/Control.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "docs/TODO.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 20,
      "source": "#proposal",
      "reason": "The SC17 shell detector's millisecond literals must follow the nanoseconds clock record.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Test/Control.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "docs/TODO.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Test/Control.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "docs/TODO.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 21,
      "source": "#proposal",
      "reason": "The nanoseconds harness clock invalidated the millisecond expectations in TC1 and R2, whose test contracts must be normalized too.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Test/Control.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "docs/TODO.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Test/Control.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "tests/timeout-cancel-contract.md",
            "tests/timeout-cancel-contract.sh",
            "tests/service-runtime-contract.md",
            "tests/service-runtime-contract.sh",
            "docs/TODO.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 22,
      "source": "#proposal",
      "reason": "The nanoseconds harness clock invalidates the handler-service and handler-package CI gates and the public unit docs.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Test/Control.lean",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "tests/timeout-cancel-contract.md",
            "tests/timeout-cancel-contract.sh",
            "tests/service-runtime-contract.md",
            "tests/service-runtime-contract.sh",
            "docs/TODO.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/HandlerService.lean",
            "LeanIn/Test/Control.lean",
            "examples/handler-package/HandlerCheck.lean",
            "tests/handler-service-contract.md",
            "tests/handler-service-contract.sh",
            "tests/handler-package.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "tests/timeout-cancel-contract.md",
            "tests/timeout-cancel-contract.sh",
            "tests/service-runtime-contract.md",
            "tests/service-runtime-contract.sh",
            "docs/TODO.md",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 23,
      "source": "#proposal",
      "reason": "The accepted body delivery context is captured inside the existing serveBody method in Runtime/Net.lean.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/HandlerService.lean",
            "LeanIn/Test/Control.lean",
            "examples/handler-package/HandlerCheck.lean",
            "tests/handler-service-contract.md",
            "tests/handler-service-contract.sh",
            "tests/handler-package.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "tests/timeout-cancel-contract.md",
            "tests/timeout-cancel-contract.sh",
            "tests/service-runtime-contract.md",
            "tests/service-runtime-contract.sh",
            "docs/TODO.md",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/HandlerService.lean",
            "LeanIn/Test/Control.lean",
            "examples/handler-package/HandlerCheck.lean",
            "tests/handler-service-contract.md",
            "tests/handler-service-contract.sh",
            "tests/handler-package.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "tests/timeout-cancel-contract.md",
            "tests/timeout-cancel-contract.sh",
            "tests/service-runtime-contract.md",
            "tests/service-runtime-contract.sh",
            "docs/TODO.md",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 24,
      "source": "#proposal",
      "reason": "README's raw-inline delivery claim is inaccurate for carrier-bound Conn bodies.",
      "changes": [
        {
          "item": "D11",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/HandlerService.lean",
            "LeanIn/Test/Control.lean",
            "examples/handler-package/HandlerCheck.lean",
            "tests/handler-service-contract.md",
            "tests/handler-service-contract.sh",
            "tests/handler-package.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "tests/timeout-cancel-contract.md",
            "tests/timeout-cancel-contract.sh",
            "tests/service-runtime-contract.md",
            "tests/service-runtime-contract.sh",
            "docs/TODO.md",
            "docs/interface.md",
            "docs/decisions.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Clock.lean",
            "LeanIn/Runtime/Leaf.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Exe/HandlerService.lean",
            "LeanIn/Test/Control.lean",
            "examples/handler-package/HandlerCheck.lean",
            "tests/handler-service-contract.md",
            "tests/handler-service-contract.sh",
            "tests/handler-package.sh",
            "tests/per-carrier-loop-contract.md",
            "tests/per-carrier-loop-contract.sh",
            "tests/executor-contract.md",
            "tests/executor-contract.sh",
            "tests/timeout-cancel-contract.md",
            "tests/timeout-cancel-contract.sh",
            "tests/service-runtime-contract.md",
            "tests/service-runtime-contract.sh",
            "docs/TODO.md",
            "docs/interface.md",
            "docs/decisions.md",
            "README.md",
            "tests/handler-thread-contract.md",
            "tests/handler-thread-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 25,
      "source": "#proposal",
      "reason": "The existing multi-carrier serve fans out to per-loop listeners; the Server claim needs correction.",
      "changes": [
        {
          "item": "D13",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh"
          ],
          "to": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Exe/Server.lean",
            "tests/per-loop-listener-contract.md",
            "tests/per-loop-listener-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 26,
      "source": "#proposal",
      "reason": "Scoping pinning to the group-listener route makes the carrier-bound Conn delivery comments inaccurate.",
      "changes": [
        {
          "item": "D12",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Sched/Pool.lean",
            "LeanIn/Model/Multi.lean",
            "LeanIn/Http/Server.lean",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Sched/Pool.lean",
            "LeanIn/Model/Multi.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Exe/Server.lean",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 27,
      "source": "#proposal",
      "reason": "The cancellation flag is a plain IO.Ref read and written across carriers.",
      "changes": [
        {
          "item": "D12",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Sched/Pool.lean",
            "LeanIn/Model/Multi.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Exe/Server.lean",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Sched/Pool.lean",
            "LeanIn/Model/Multi.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Task/Basic.lean",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 28,
      "source": "#proposal",
      "reason": "The pinned body enqueue makes the Send.lean raw-push comment false.",
      "changes": [
        {
          "item": "D12",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Sched/Pool.lean",
            "LeanIn/Model/Multi.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Task/Basic.lean",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Sched/Pool.lean",
            "LeanIn/Model/Multi.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Send.lean",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 29,
      "source": "#proposal",
      "reason": "The pinned lane's take semantics need Control.lean and the ready docs corrected.",
      "changes": [
        {
          "item": "D12",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Sched/Pool.lean",
            "LeanIn/Model/Multi.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Send.lean",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Sched/Executor.lean",
            "LeanIn/Sched/Pool.lean",
            "LeanIn/Model/Multi.lean",
            "LeanIn/Http/Server.lean",
            "LeanIn/Exe/Server.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Send.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "tests/raw-vm-multi-carrier-contract.md",
            "tests/raw-vm-multi-carrier-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 30,
      "source": "#proposal",
      "reason": "The IPv6 bind makes the Net.lean wrapper policy doc stale.",
      "changes": [
        {
          "item": "D14",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "tests/ipv6-listener-contract.md",
            "tests/ipv6-listener-contract.sh"
          ],
          "to": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "tests/ipv6-listener-contract.md",
            "tests/ipv6-listener-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 31,
      "source": "#proposal",
      "reason": "The IPv6 peer primitive needs its theory record and trusted-base entry.",
      "changes": [
        {
          "item": "D14",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "tests/ipv6-listener-contract.md",
            "tests/ipv6-listener-contract.sh"
          ],
          "to": [
            "c/netuv.c",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "tests/ipv6-listener-contract.md",
            "tests/ipv6-listener-contract.sh"
          ]
        }
      ]
    },
    {
      "revision": 32,
      "source": "#proposal",
      "reason": "The single-reactor fallback route lives in the server executable.",
      "changes": [
        {
          "item": "D15",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "c/netuv.c",
            "flake.nix",
            "docs/transport.md",
            "tests/windows-accept-contract.md",
            "tests/windows-accept-contract.sh"
          ],
          "to": [
            "c/netuv.c",
            "LeanIn/Exe/Server.lean",
            "flake.nix",
            "docs/transport.md",
            "tests/windows-accept-contract.md",
            "tests/windows-accept-contract.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 33,
      "source": "#proposal",
      "reason": "Windows is documented unavailable; the fallback is a deferred follow-up issue.",
      "changes": [
        {
          "item": "D15",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "c/netuv.c",
            "LeanIn/Exe/Server.lean",
            "flake.nix",
            "docs/transport.md",
            "tests/windows-accept-contract.md",
            "tests/windows-accept-contract.sh"
          ],
          "to": [
            "c/netuv.c",
            "flake.nix",
            "docs/transport.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 34,
      "source": "#proposal",
      "reason": "The stale Windows-portability claims must be marked where the next reader meets them.",
      "changes": [
        {
          "item": "D15",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "c/netuv.c",
            "flake.nix",
            "docs/transport.md"
          ],
          "to": [
            "c/netuv.c",
            "flake.nix",
            "docs/transport.md",
            "docs/decisions.md",
            "docs/tokio-workplan.md",
            "LeanIn/Runtime/Multi.lean",
            "LeanIn/Runtime/Io.lean"
          ],
          "basis": "boundary"
        }
      ]
    }
  ],
  "collector": "dag/net-release",
  "base": "origin/main",
  "merge": "merge",
  "delivery": "pr",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [
    {
      "id": "RESOLVE-CANCEL",
      "name": "resolve cancellation and the parked/native readings",
      "owner": "D1",
      "surface": [
        "LeanIn/Runtime/Io.lean",
        "c/netuv.c"
      ]
    },
    {
      "id": "RESOLVER",
      "name": "Resolver seam and Resolved records",
      "owner": "D2",
      "surface": [
        "LeanIn/Net/Resolver.lean",
        "LeanIn/Net/Tcp.lean"
      ]
    },
    {
      "id": "RESOLVE-CACHE",
      "name": "TTL cache, single-flight and cache source",
      "owner": "D3",
      "surface": [
        "LeanIn/Net/ResolverCache.lean"
      ]
    },
    {
      "id": "NET-SURFACE",
      "name": "public Net module surface",
      "owner": "D2",
      "surface": [
        "LeanIn/Net.lean"
      ]
    },
    {
      "id": "NET-BUILD",
      "name": "TLS pump and build surface",
      "owner": "D6",
      "surface": [
        "LeanIn/Net/Tls.lean",
        "lakefile.lean"
      ]
    },
    {
      "id": "LOOP-CTX",
      "name": "per-loop shim context",
      "owner": "D10",
      "surface": [
        "c/netuv.c"
      ]
    },
    {
      "id": "PER-LOOP",
      "name": "per-carrier loop state",
      "owner": "D11",
      "surface": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Multi.lean"
      ]
    },
    {
      "id": "HANDLER-PLACEMENT",
      "name": "handler placement scenario",
      "owner": "D9",
      "surface": [
        "tests/handler-thread-contract.sh"
      ]
    },
    {
      "id": "ACCEPT-CTX",
      "name": "per-loop listener and accept handoff",
      "owner": "D13",
      "surface": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean"
      ]
    },
    {
      "id": "H1-CORE",
      "name": "runtime-neutral H1 core",
      "owner": "D16",
      "surface": [
        "LeanIn/Http/H1.lean",
        "LeanIn/Http/Core.lean"
      ]
    },
    {
      "id": "HTTP-TARGET",
      "name": "optional HTTP library target",
      "owner": "D18",
      "surface": [
        "lakefile.lean"
      ]
    },
    {
      "id": "TASK-SETTLE",
      "name": "task settlement and cancellation arbiter",
      "owner": "D5",
      "surface": [
        "LeanIn/Task/Basic.lean",
        "LeanIn/Runtime/Leaf.lean"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "D1",
      "title": "Resolution cancellation releases the parked lookup",
      "outcome": "A cancelled or deadline-raced name resolution withdraws its parked entry at cancellation, attempts uv_cancel for a lookup not yet executing, and reports parked entries and native requests as separate readings.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Leaf.lean",
        "c/netuv.c",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/resolve-cancel-contract.md",
        "tests/resolve-cancel-contract.sh"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/dns-cancel",
      "evidence": [
        "resolve-cancel contract scenarios red on the pre-item revision and green on the item",
        "parked and native counters after a cancelled submission, with a same-detector affirmative control",
        "the public controls executable reports the cancelled and uncancelled readings"
      ],
      "commit": "dns: release a cancelled resolution and expose in-flight lookups"
    },
    {
      "id": "D2",
      "title": "A resolver seam over the libuv lookup",
      "outcome": "Callers can supply a Resolver producing Resolved addresses to connectHost and the TCP entry points; the default resolver is the cancellation-aware libuv path, and the default's /etc/hosts and search-domain semantics are documented where the seam is defined.",
      "dependsOn": [
        "D1"
      ],
      "consumes": [
        "RESOLVE-CANCEL"
      ],
      "ownedPaths": [
        "LeanIn/Net/Resolver.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Net.lean",
        "tests/resolver-contract.md",
        "tests/resolver-contract.sh"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/dns-resolver",
      "evidence": [
        "resolver contract: an injected resolver's addresses reach connectAddr and connectHost",
        "the default resolver preserves the cancellation behaviour D1 established",
        "a focused check for the documented default-resolver semantics"
      ],
      "commit": "net: add a resolver seam and default libuv resolver"
    },
    {
      "id": "D3",
      "title": "TTL cache and single-flight behind the resolver seam",
      "outcome": "Repeated lookups for one (name, family) within a TTL perform one upstream resolve, concurrent lookups share one in-flight request, negative answers are cached briefly, expiry uses the injected clock, and a purge entry point exists.",
      "dependsOn": [
        "D2"
      ],
      "consumes": [
        "RESOLVER"
      ],
      "ownedPaths": [
        "LeanIn/Net/ResolverCache.lean",
        "LeanIn/Net/Resolver.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Net.lean",
        "tests/resolver-cache-contract.md",
        "tests/resolver-cache-contract.sh"
      ],
      "overlap": "serialize",
      "order": 1,
      "overlapNote": "shares LeanIn/Net/Tcp.lean with D4 and D5",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/dns-cache",
      "evidence": [
        "two connectHost calls within the TTL produce exactly one upstream lookup, and a second after expiry",
        "two concurrent lookups for one name produce exactly one upstream lookup",
        "negative caching and purge controls, with the injected clock"
      ],
      "commit": "net: cache resolver answers with TTLs and single-flight"
    },
    {
      "id": "D4",
      "title": "Happy Eyeballs as a connect option",
      "outcome": "connectHost can stagger attempts across address families under one total deadline with a configurable delay, and a dual-stack name whose first family refuses still connects before the first attempt would expire.",
      "dependsOn": [
        "D2"
      ],
      "consumes": [
        "RESOLVER"
      ],
      "ownedPaths": [
        "LeanIn/Net/Tcp.lean",
        "tests/happy-eyeballs-contract.md",
        "tests/happy-eyeballs-contract.sh"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "shares LeanIn/Net/Tcp.lean with D3 and D5",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/dns-happy-eyeballs",
      "evidence": [
        "a name whose first family refuses connects through the second within the total deadline",
        "with the option enabled the second family is attempted before the first attempt expires",
        "sequential default behaviour is unchanged"
      ],
      "commit": "net: stagger dual-stack connect attempts"
    },
    {
      "id": "D5",
      "title": "Observable resolution",
      "outcome": "The connect path reports resolve start and end, duration, source (cache, libuv or custom), in-flight count, and the address that won, and distinguishes explicit cancellation from a deadline.",
      "dependsOn": [
        "D1",
        "D2",
        "D3"
      ],
      "consumes": [
        "RESOLVE-CANCEL",
        "RESOLVER",
        "RESOLVE-CACHE"
      ],
      "ownedPaths": [
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Net/Resolver.lean",
        "LeanIn/Net/ResolverCache.lean",
        "LeanIn/Net/Error.lean",
        "LeanIn/Runtime/Leaf.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Multi.lean",
        "LeanIn/Runtime/Time.lean",
        "LeanIn/Net.lean",
        "LeanIn/Exe/TcpClient.lean",
        "LeanIn/Net/Tls.lean",
        "LeanIn/Net/WebSocket.lean",
        "LeanIn/Exe/TcpClaim.lean",
        "LeanIn/Exe/TlsClient.lean",
        "LeanIn/Exe/WsClient.lean",
        "examples/ws-echo/WsEcho.lean",
        "docs/nats-transport-plan.md",
        "tests/resolve-cancel-contract.md",
        "tests/resolve-cancel-contract.sh",
        "tests/resolve-telemetry-contract.md",
        "tests/resolve-telemetry-contract.sh",
        "tests/resolver-contract.sh",
        "tests/happy-eyeballs-contract.sh"
      ],
      "overlap": "serialize",
      "order": 3,
      "overlapNote": "shares LeanIn/Net/Tcp.lean with D4",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/dns-telemetry",
      "evidence": [
        "the resolver trace names duration, source and the winning address on a real connect",
        "in-flight count returns to zero after completion and after cancellation",
        "a cancelled connect reports cancellation, not a deadline, while an expired budget reports the deadline"
      ],
      "commit": "net: trace resolution and separate cancellation from deadline"
    },
    {
      "id": "D6",
      "title": "TLS bridge and session move to sc-tls-lean",
      "outcome": "LeanIn's TLS stream is a runtime pump over sc-tls-lean's Tls.Session; the leanin_tls_* bridge and c/tls.c are gone, the build links the package instead of OpenSSL directly, and the stream contract still passes.",
      "dependsOn": [],
      "ownedPaths": [
        "c/tls.c",
        "LeanIn/Net/Tls.lean",
        "LeanIn/Exe/TlsClient.lean",
        "LeanIn/Exe/WsClient.lean",
        "tests/tls-client-contract.md",
        "tests/tls-client-contract.sh",
        "tests/tls-fixture.py",
        "tests/tls-fixture.sh",
        "lakefile.lean",
        "flake.nix",
        "lake-manifest.json",
        "docs/transport.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/tls-session",
      "evidence": [
        "the stream contract and tlsClient modes pass with the pump over Tls.Session",
        "no leanin_tls_* symbol or direct -lssl/-lcrypto link remains in the tree",
        "session-level checks that move out of LeanIn are observed green in sc-tls-lean"
      ],
      "commit": "net: drive TLS through the sc-tls session"
    },
    {
      "id": "D7",
      "title": "Release a tag whose tree carries LeanIn/Net",
      "outcome": "Version 0.7.0 is tagged v0.7.0 on a pushed commit whose tree contains LeanIn/Net, and a fresh package requiring that tag builds a TCP client against LeanIn.Net.Tcp.",
      "dependsOn": [
        "D1",
        "D2",
        "D3",
        "D4",
        "D5",
        "D6",
        "D8",
        "D9",
        "D10",
        "D11",
        "D12",
        "D13",
        "D14",
        "D15",
        "D16",
        "D17",
        "D18",
        "D19"
      ],
      "consumes": [
        "NET-SURFACE",
        "NET-BUILD",
        "PER-LOOP",
        "ACCEPT-CTX",
        "H1-CORE",
        "HTTP-TARGET"
      ],
      "ownedPaths": [
        "lakefile.lean"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/net-release",
      "evidence": [
        "the version bump and the collector tip the tag names",
        "git ls-tree v0.7.0 LeanIn/Net/Tcp.lean is non-empty",
        "a fresh project requiring v0.7.0 builds a TCP client against LeanIn.Net.Tcp"
      ],
      "commit": "chore: release 0.7.0 with the Net modules"
    },
    {
      "id": "D8",
      "title": "Remove the legacy Std.Async TCP client",
      "outcome": "The legacy Std.Async TCP client and its test path are gone; docs name only the current runtime client, and the TCP and transport contracts still pass.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Test/Control.lean",
        "docs/decisions.md",
        "docs/transport.md",
        "docs/interface.md",
        "README.md",
        "AGENTS.md",
        "LeanIn/Net/Tcp.lean"
      ],
      "overlap": "serialize",
      "order": 4,
      "overlapNote": "shares LeanIn/Test/Control.lean with D1",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/legacy-tcp-client",
      "evidence": [
        "rg finds no legacy Std.Async TCP client call path",
        "tcp-client-contract.sh TC1-TC8 and transport-acceptance.sh pass",
        "docs name only the current client"
      ],
      "commit": "net: remove the legacy Std.Async TCP client"
    },
    {
      "id": "D9",
      "title": "A multi-carrier handler runs on a carrier",
      "outcome": "A workers=2 server scenario records the handler thread and loop thread and shows the handler runs on distinct carriers, not the pump thread; the scenario's own assertion is red on the current single-loop implementation.",
      "dependsOn": [],
      "ownedPaths": [
        "tests/handler-thread-contract.md",
        "tests/handler-thread-contract.sh",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Exe/Server.lean"
      ],
      "overlap": "serialize",
      "order": 5,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/handler-thread-red",
      "evidence": [
        "the scenario's own Then fails on the base revision",
        "the same detector shows the expected thread ids after D12",
        "an affirmative control records the pump thread on the single-loop path"
      ],
      "commit": "tests: pin handler placement on a carrier"
    },
    {
      "id": "D10",
      "title": "A per-loop context in the socket shim",
      "outcome": "The socket shim holds loop state in a context instead of process globals; two contexts can be created in one process with separate connection ids, submission queues and event queues, while the current single-loop API and contracts stay green. The Lean per-loop state is D11.",
      "dependsOn": [
        "D1"
      ],
      "consumes": [
        "RESOLVE-CANCEL"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/per-loop-context-contract.md",
        "tests/per-loop-context-contract.sh"
      ],
      "overlap": "serialize",
      "order": 6,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/per-loop-context",
      "evidence": [
        "two np_loop contexts in one process with distinct connection ids and queues",
        "the current single-loop resolver/cancellation contracts pass through the default context",
        "a context teardown releases only its own state"
      ],
      "commit": "runtime: give the socket shim a per-loop context"
    },
    {
      "id": "D11",
      "title": "One loop per carrier",
      "outcome": "Every carrier owns and drives a uv loop and the Lean loop state; runCarriers starts one loop per carrier and returns only after each is stopped and joined; the single-loop contracts pass on the multi-loop path.",
      "dependsOn": [
        "D10",
        "D5"
      ],
      "consumes": [
        "LOOP-CTX",
        "TASK-SETTLE"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Multi.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Clock.lean",
        "LeanIn/Runtime/Leaf.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Exe/Server.lean",
        "LeanIn/Exe/HandlerService.lean",
        "LeanIn/Test/Control.lean",
        "examples/handler-package/HandlerCheck.lean",
        "tests/handler-service-contract.md",
        "tests/handler-service-contract.sh",
        "tests/handler-package.sh",
        "tests/per-carrier-loop-contract.md",
        "tests/per-carrier-loop-contract.sh",
        "tests/executor-contract.md",
        "tests/executor-contract.sh",
        "tests/timeout-cancel-contract.md",
        "tests/timeout-cancel-contract.sh",
        "tests/service-runtime-contract.md",
        "tests/service-runtime-contract.sh",
        "docs/TODO.md",
        "docs/interface.md",
        "docs/decisions.md",
        "README.md",
        "tests/handler-thread-contract.md",
        "tests/handler-thread-contract.sh"
      ],
      "overlap": "serialize",
      "order": 7,
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/per-carrier-loop",
      "evidence": [
        "runCarriers p=2 starts two loops and joins both",
        "per-loop timer, close and cancellation contracts pass",
        "transport-acceptance and tcp-client contracts pass on the per-loop path"
      ],
      "commit": "runtime: drive one loop per carrier"
    },
    {
      "id": "D12",
      "title": "Raw and VM safety with pinned connections",
      "outcome": "Raw completion resumes on the owning loop's thread, RawCell/VM state is safe across carriers, accepted connections are pinned to their carrier, and the handler-placement scenario is green.",
      "dependsOn": [
        "D9",
        "D11"
      ],
      "consumes": [
        "PER-LOOP",
        "HANDLER-PLACEMENT"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Multi.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Sched/Pool.lean",
        "LeanIn/Model/Multi.lean",
        "LeanIn/Http/Server.lean",
        "LeanIn/Exe/Server.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Task/Send.lean",
        "LeanIn/Test/Control.lean",
        "docs/interface.md",
        "tests/raw-vm-multi-carrier-contract.md",
        "tests/raw-vm-multi-carrier-contract.sh"
      ],
      "overlap": "serialize",
      "order": 8,
      "overlapNote": "shares LeanIn/Runtime/Io.lean with D13",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/raw-vm-pinning",
      "evidence": [
        "handler-thread-contract is green with two carriers",
        "concurrent RawCell/VM control under two carriers",
        "pinned handler TID while generic tasks still steal"
      ],
      "commit": "runtime: pin accepted work and harden raw completion"
    },
    {
      "id": "D13",
      "title": "Per-loop listeners and accept handoff",
      "outcome": "Each loop owns its listener; Linux/BSD/macOS use SO_REUSEPORT and a portable acceptor-thread handoff exists elsewhere; N connections distribute across two loops and per-loop listener shutdown is clean.",
      "dependsOn": [
        "D11"
      ],
      "consumes": [
        "PER-LOOP"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Multi.lean",
        "LeanIn/Exe/Server.lean",
        "tests/per-loop-listener-contract.md",
        "tests/per-loop-listener-contract.sh"
      ],
      "overlap": "serialize",
      "order": 9,
      "overlapNote": "shares LeanIn/Runtime/Io.lean with D12",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/per-loop-listeners",
      "evidence": [
        "N connections land on two loops with a per-loop accepted id",
        "fallback handoff control with SO_REUSEPORT unavailable",
        "per-loop listener shutdown releases its handles"
      ],
      "commit": "net: give each loop its own listener"
    },
    {
      "id": "D14",
      "title": "IPv6 listener and peer address",
      "outcome": "A listener can bind IPv6, dual-stack flags are set, the peer address reports IPv6, and a v4-mapped peer is observed.",
      "dependsOn": [
        "D13"
      ],
      "consumes": [
        "ACCEPT-CTX"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "docs/primitive-theory.md",
        "docs/proof-strategy.md",
        "tests/ipv6-listener-contract.md",
        "tests/ipv6-listener-contract.sh"
      ],
      "overlap": "serialize",
      "order": 10,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/ipv6-listener",
      "evidence": [
        "IPv6 loopback listener and echo",
        "dual-stack bind control",
        "v4-mapped peer address reading"
      ],
      "commit": "net: serve IPv6 and report IPv6 peers"
    },
    {
      "id": "D15",
      "title": "Windows support boundary for per-carrier accept",
      "outcome": "Windows is documented as unavailable for LeanIn for now: the Linux/POSIX-only build boundary and the non-Windows per-carrier accept route are stated, and the follow-up is tracked in scidonia/leanin#60; no fallback is advertised.",
      "dependsOn": [
        "D13"
      ],
      "consumes": [
        "ACCEPT-CTX"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "flake.nix",
        "docs/transport.md",
        "docs/decisions.md",
        "docs/tokio-workplan.md",
        "LeanIn/Runtime/Multi.lean",
        "LeanIn/Runtime/Io.lean"
      ],
      "overlap": "serialize",
      "order": 11,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/windows-accept",
      "evidence": [
        "the docs state the Linux/POSIX-only build boundary and the non-Windows accept route",
        "the tracked follow-up is named",
        "no fallback or selector is advertised"
      ],
      "commit": "docs: document Windows unavailable"
    },
    {
      "id": "D16",
      "title": "Extract the runtime-neutral H1 core",
      "outcome": "The HTTP/1.1 codec and exchange core is a runtime-neutral module or package that LeanIn.Http consumes, with no LeanIn runtime import in the core.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Http/H1.lean",
        "LeanIn/Http/Core.lean",
        "LeanIn/Http.lean",
        "tests/h1-core-contract.md",
        "tests/h1-core-contract.sh"
      ],
      "overlap": "serialize",
      "order": 12,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/h1-core",
      "evidence": [
        "the core's import closure contains no LeanIn runtime module",
        "the H1 codec contracts pass through the core",
        "LeanIn.Http re-exports or consumes it without duplication"
      ],
      "commit": "http: extract the runtime-neutral H1 core"
    },
    {
      "id": "D17",
      "title": "A runtime-neutral effect interface for the compiled machine",
      "outcome": "The compiled HTTP machine targets a runtime-neutral effect interface, LeanIn supplies the runtime adapter, and the core imports no LeanIn runtime.",
      "dependsOn": [
        "D16"
      ],
      "consumes": [
        "H1-CORE"
      ],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Op.lean",
        "LeanIn/Http/Server.lean",
        "LeanIn/Async/Service.lean",
        "LeanIn/Exe/HandlerService.lean",
        "tests/effect-interface-contract.md",
        "tests/effect-interface-contract.sh",
        "docs/async-guide.md",
        "examples/handler-package/HandlerCheck.lean",
        "examples/handler-package/HandlerPackage.lean"
      ],
      "overlap": "serialize",
      "order": 13,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/effect-interface",
      "evidence": [
        "the machine's effect interface has no LeanIn import",
        "the LeanIn adapter drives the existing server contracts",
        "a runnable control exercises the interface"
      ],
      "commit": "async: give the compiled machine a neutral effect interface"
    },
    {
      "id": "D18",
      "title": "Make LeanIn.Http an optional library target",
      "outcome": "A plain lake build does not compile the HTTP server; the HTTP modules are an optional library target and the runtime build is unchanged.",
      "dependsOn": [],
      "ownedPaths": [
        "lakefile.lean",
        "LeanIn/Http.lean",
        "LeanIn.lean",
        "README.md",
        "AGENTS.md",
        "tests/http-target-contract.md",
        "tests/http-target-contract.sh"
      ],
      "overlap": "serialize",
      "order": 14,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/optional-http-target",
      "evidence": [
        "lake build does not build LeanIn.Http modules",
        "the optional target builds on demand",
        "the runtime contracts are unaffected"
      ],
      "commit": "build: make the HTTP server an optional target"
    },
    {
      "id": "D19",
      "title": "Decide the HTTP server package boundary",
      "outcome": "A recorded decision names where the HTTP server lives after the per-loop Conn/listener surface and the H1 core, and does not put the server into sc-http-lean's client package.",
      "dependsOn": [
        "D11",
        "D13",
        "D16"
      ],
      "consumes": [
        "PER-LOOP",
        "ACCEPT-CTX",
        "H1-CORE"
      ],
      "ownedPaths": [
        "docs/decisions.md"
      ],
      "overlap": "serialize",
      "order": 15,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "pr",
      "branch": "wi/http-boundary",
      "evidence": [
        "a decision record names the package and its dependency direction",
        "the record is consistent with the per-loop Conn/listener surface and the H1 core",
        "no server code moves into the client package"
      ],
      "commit": "docs: decide the HTTP server boundary"
    }
  ]
}
```

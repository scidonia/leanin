# LeanIn network release roadmap

This roadmap covers the open LeanIn network issues in one dependency order:

- #32 — a cancelled resolve releases its parked entry and reports what is still in flight.
- #30 — a resolver seam, a TTL cache, Happy Eyeballs, and observable resolution. R2 of that note is #32; the rest is split below so each item has one reviewable outcome.
- #33 — the OpenSSL bridge and session move to `scidonia/sc-tls-lean`; LeanIn keeps its runtime pump.
- #29 — a published tag whose tree contains `LeanIn/Net`.

The resolver items are ordered by the interface they share. D1 makes cancellation observable; D2
wraps the lookup in a `Resolver` seam; D3 adds the cache behind that seam; D4 adds Happy Eyeballs;
D5 reports what the connect path observed. D6 is independent of the DNS work and moves the TLS
transport to the shared session package. D7 is the release item and depends on the whole set.

Each item lands on the collector through its pull request; the release item publishes `v0.7.0`
after the final gate is green. Behaviour gates are the per-item contracts named in `evidence`. The collector gate is the
library build; a build alone is compilation evidence, not runtime evidence.

```json
{
  "version": 2,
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
      "surface": ["LeanIn/Runtime/Io.lean", "c/netuv.c"]
    },
    {
      "id": "RESOLVER",
      "name": "Resolver seam and Resolved records",
      "owner": "D2",
      "surface": ["LeanIn/Net/Resolver.lean", "LeanIn/Net/Tcp.lean"]
    },
    {
      "id": "RESOLVE-CACHE",
      "name": "TTL cache, single-flight and cache source",
      "owner": "D3",
      "surface": ["LeanIn/Net/ResolverCache.lean"]
    },
    {
      "id": "NET-SURFACE",
      "name": "public Net module surface",
      "owner": "D2",
      "surface": ["LeanIn/Net.lean"]
    },
    {
      "id": "NET-BUILD",
      "name": "TLS pump and build surface",
      "owner": "D6",
      "surface": ["LeanIn/Net/Tls.lean", "lakefile.lean"]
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
      "dependsOn": ["D1"],
      "consumes": ["RESOLVE-CANCEL"],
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
      "dependsOn": ["D2"],
      "consumes": ["RESOLVER"],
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
      "dependsOn": ["D2"],
      "consumes": ["RESOLVER"],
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
      "dependsOn": ["D1", "D2", "D3"],
      "consumes": ["RESOLVE-CANCEL", "RESOLVER", "RESOLVE-CACHE"],
      "ownedPaths": [
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Net/Resolver.lean",
        "LeanIn/Net/ResolverCache.lean",
        "LeanIn/Net/Error.lean",
        "LeanIn/Runtime/Leaf.lean",
        "LeanIn/Net.lean",
        "tests/resolve-telemetry-contract.md",
        "tests/resolve-telemetry-contract.sh"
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
      "dependsOn": ["D1", "D2", "D3", "D4", "D5", "D6"],
      "consumes": ["NET-SURFACE", "NET-BUILD"],
      "ownedPaths": ["lakefile.lean"],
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
    }
  ]
}
```

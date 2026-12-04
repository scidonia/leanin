# Resolver cache contract

`ResolverCache` wraps a `Resolver` and exposes the wrapper as a `Resolver` value, so a caller supplies it where it
would supply any resolver. These checks drive that public seam from a downstream Lean client and read the
records the client prints. Every scenario runs a fake upstream resolver inside the client process, supplies an
injected clock where lifetimes matter, and asserts on the upstream invocation count, the typed outcome, and the
addresses each call received. No external network service or model is involved, and no assertion depends on
elapsed time or on a live clock reading.

The fixture is `tests/resolver-cache-contract.sh`. It builds the existing `tcpClient` target so Lake refreshes
the native link response, writes a temporary Lean driver in its own temporary directory, compiles it to C with
`lake env lean --stdin -c`, and links it with `lake env leanc` against the refreshed
`.lake/build/bin/tcpClient.rsp`, with the executable's `main` object removed and the resolver objects added if
the response lacks them. The driver imports `LeanIn` for the public runtime and scheduler support and
`LeanIn.Net` for the network umbrella exports, including `LeanIn.Net.ResolverCache`; it imports no private
module, so the checks act at the public boundary. No executable target or repository file is added. `lean --run`
cannot link the socket shim's native externs, so it cannot carry these checks.

Each scenario runs on one scheduler carrier, so the order in which the driver, the caller tasks, and the
detached fill steps run is the executor's. Where a scenario holds an upstream request open, it does so on a join
cell that the driver resolves, never on a timer; the observation is the upstream call count and the addresses,
not elapsed time. A scenario that asserts one upstream request for two callers holds for every interleaving:
whether the second caller joins the in-flight request or reads the settled answer, it must not start a second
lookup, and the record reports which answer it received.

A failure before a scenario's own assertion — the target did not build, the driver did not compile or link, a
record is absent, repeated or malformed, or a required reading is missing or non-numeric — is a setup error with
exit 2. A scenario's own Then that does not hold exits 1. The two are never confused.

```sh
nix develop -c lake build tcpClient
nix develop -c bash tests/resolver-cache-contract.sh C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 C11
```

Records carry the addresses as `family/source/port`, where `family` is `v4` or `v6`, `source` is the optional
label the fake attached to that record, and `port` is the port on the address the caller received. An outcome is
`empty` for an empty success, `err:failed` for a resolver refusal, and `err:local` for a local failure.

## C1 — a warm answer reuses the configured fallback lifetime, keeps the resolver's order, is retargeted, and expires at that lifetime

**Actor.** A downstream Lean client holding a `Resolver` produced by `ResolverCache.Cache.resolver` over a fake
upstream.

**Given.** An injected upstream that constructs each address for the port it is asked for, whose first answer for
`mixed.example` is the array `v6/a`, `v4/b`, `v6/c`, `v4/d` and whose second answer is `v6/e`, `v4/f`, `v6/g`,
`v4/h`, with no lifetime on any record, a cache with a 1000 ms fallback lifetime and eight entries, and an
injected clock at 0.

**When.** The client resolves `mixed.example` for port 7001 at clock 0, advances the injected clock to 200 ms and
resolves the same name for port 7002, then advances it to exactly 1000 ms and resolves the name once more for
port 7003.

**Then.** The client's single `cache|c1|` record is parsed field by field:

- `firstCalls=1` — the first lookup misses and consults the upstream.
- `midCalls=1` — the lookup at 200 ms is inside the configured fallback lifetime, so the upstream has been
  consulted once in total.
- `afterCalls=2` — the lookup at exactly the 1000 ms fallback boundary misses and refills, so the upstream has
  been consulted twice.
- `first` is exactly `v6/a/7001,v4/b/7001,v6/c/7001,v4/d/7001` — the resolver's own order survives the
  per-family grouping, each address carries the first caller's port, and the miss keeps the upstream's own
  `source?` labels.
- `firstTtl` is exactly `-,-,-,-` — a miss carries no lifetime of its own when the upstream supplies none.
- `mid` is exactly `v6/cache/7002,v4/cache/7002,v6/cache/7002,v4/cache/7002` — the same records in the same
  order, each address retargeted to the second caller's port, with every record's `source?` replaced by `cache`
  so a caller can tell a hit from an upstream result.
- `midTtl` is exactly `800,800,800,800` — at the injected instant 200 ms into the 1000 ms fallback lifetime,
  each record reports the 800 ms that remain, so the hit exposes the lifetime the cache actually applied.
- `after` is exactly `v6/e/7003,v4/f/7003,v6/g/7003,v4/h/7003` — the lookup at the fallback boundary receives
  the upstream's second, distinguishable answer retargeted to the third caller's port, so an expired answer
  masquerading as fresh would be visible as the first labels at 7003.
- `afterTtl` is exactly `-,-,-,-` — the fresh miss preserves the upstream's absence of a lifetime.

**Why.** A cache that regroups by family loses the resolver's order, one that stores the caller's port returns an
address the second caller cannot connect through, and one that returns a hit indistinguishably from a fresh
answer gives the caller no way to observe that the answer was cached or how long it remains valid. The miss must
still carry the upstream's own provenance, so the tag identifies the hit rather than replacing every answer. When
the upstream supplies no lifetime, the configured fallback is the one the hit reports and the instant at which it
stops being served: a lookup at that boundary must refill rather than serve the expired answer.

## C2 — resolver-supplied lifetimes decide expiry per record, not the configured fallback

**Actor.** The same downstream client, with a cache configured by an injected clock.

**Given.** A fake upstream that constructs each address for the requested port; its first answer for
`ttl.example` is four records with `source?` labels `a`, `b`, `c`, `d` and `ttl?` values 1000, 1200, 1400, and
1600 ms in that order, and its second answer is four records labelled `e`, `f`, `g`, `h` with the same four
lifetimes. The configured fallback lifetime is 60000 ms, and the injected clock is at 0.

**When.** The client resolves `ttl.example` at clock 0, again at 201, and again at 1000.

**Then.** `cache|c2|` binds `firstCalls=1`, `midCalls=1`, `afterCalls=2`; `first` is
`v4/a/7001,v4/b/7001,v4/c/7001,v4/d/7001` with `firstTtl=1000,1200,1400,1600`; `mid` is `v4/cache/7001` four
times with `midTtl=799,999,1199,1399`; `after` is `v4/e/7001,v4/f/7001,v4/g/7001,v4/h/7001` with
`afterTtl=1000,1200,1400,1600`.

- The miss preserves each record's own upstream `source?` and `ttl?`, so the caller sees the provenance and
  lifetime the resolver supplied rather than the configured fallback.
- The hit at 201 ms reports `cache` and each record's own remaining lifetime (799, 999, 1199, and 1399 ms), so a
  single answer-wide lifetime or the 60000 ms fallback would be visible as a different reading.
- The lookup at 1000 ms misses because the earliest resolver-supplied lifetime in the answer expired, so the
  whole answer is stale even though the 60000 ms fallback would still have been serving it; the refill returns
  the upstream's second answer with its own sources and lifetimes.

**Why.** A lifetime is a promise about staleness: a lookup inside it must not consult the upstream, and one at
or after it must, with the fresh answer reaching the caller. When each record carries its own lifetime, the
earliest one decides when the answer must be refilled, and the configured fallback applies only to records that
carry none. C1 covers that fallback case directly.

## C3 — concurrent lookups of one name share a single upstream request

**Actor.** Two downstream callers resolving the same name through one cache.

**Given.** A fake upstream that constructs each address for the requested port; its first call signals that it
started and waits on a release cell, and its answers carry `source? = g1` and `ttl? = 1200 ms`. A long
configured lifetime.

**When.** The client starts caller A for `same.example` at port 7001 and waits for the upstream to start, starts
caller B for the same name at port 7002, waits for B to reach the cache, then releases the upstream and waits for
both callers.

**Then.** `cache|c3|` binds `calls=1`, `a=v4/g1/7001`, `b=v4/g1/7002`, `aTtl=1200`, `bTtl=1200`. B receives
the shared request's answer retargeted to its own port rather than starting a second lookup, and both callers
see the upstream's own `source? = g1` and `ttl? = 1200 ms` on that shared answer, not a `cache` tag and a
recomputed remaining lifetime.

**Why.** A cache without single-flight turns one slow name into as many upstream requests as simultaneous
callers, which is the load a cache exists to remove.

## C4 — a refusing resolver is consulted once within the negative lifetime, then again

**Actor.** The same downstream client, with a cache configured by an injected clock.

**Given.** A fake upstream that refuses with `.failed` and counts its invocations; a negative lifetime of 1000 ms
and an ordinary lifetime long enough not to matter; the injected clock at 0.

**When.** The client resolves `refused.example` at clock 0, again at 500, and again at 1000.

**Then.** `cache|c4|` binds `firstCalls=1`, `withinCalls=1`, `afterCalls=2`, and all three outcomes are
`err:failed`. The cached result is still the resolver's own refusal, and the fresh call after expiry is the
upstream's second invocation.

**Why.** A refusal is as expensive as a positive answer and is the case a retry loop hits repeatedly; caching it
for its own lifetime is what keeps a broken name from being retried on every lookup.

## C5 — an empty success is a negative answer with the same negative lifetime

**Actor.** The same downstream client, with a cache configured by an injected clock.

**Given.** A fake upstream that succeeds with an empty array and counts its invocations; a negative lifetime of
1000 ms and an ordinary lifetime long enough not to matter; the injected clock at 0.

**When.** The client resolves `empty.example` at clock 0, again at 500, and again at 1000.

**Then.** `cache|c5|` binds `firstCalls=1`, `withinCalls=1`, `afterCalls=2`, and all three outcomes are `empty`.
An empty success is stored under the negative lifetime, not the positive one and not forever.

**Why.** A name that resolves to no addresses is a negative answer: treating it as a positive answer caches it
for the wrong lifetime, and not caching it at all retries an empty lookup on every call.

## C6 — a local resolver failure is not cached

**Actor.** The same downstream client.

**Given.** A fake upstream that fails with `.local` and counts its invocations; long positive and negative
lifetimes.

**When.** The client resolves `local.example` twice in succession.

**Then.** `cache|c6|` binds `calls=2`, `first=err:local`, `second=err:local`. A local failure describes this
lookup, not a property of the name, so a later lookup must ask again.

**Why.** Caching an I/O or loop failure would keep a transient local condition alive for the whole lifetime.

## C7 — a disabled cache stores nothing and coalesces nothing

**Actor.** The same downstream client, with a cache whose configuration disables it.

**Given.** Two independent fake upstreams. The first is used for two sequential lookups of `seq.example`; the
second holds its first call on a release cell for a concurrent pair of `con.example` lookups. Both caches have
`enabled := false` and a one-entry bound.

**When.** The client performs the two sequential lookups, then starts two concurrent lookups of `con.example`,
releases the upstream, and waits for both.

**Then.** `cache|c7|` binds `seqCalls=2`, `conCalls=2`, `seq1=v4/s/7001`, `seq2=v4/s/7001`,
`conA=v4/g1/7001`, `conB=v4/g2/7001`. A disabled cache consults the upstream on every call, including two
concurrent calls of one name, and returns each upstream answer unchanged.

**Why.** A disable switch that still caches or still shares an in-flight request is not a bypass; a caller that
turns it off to avoid stale or shared answers must still get one upstream call per lookup.

## C8 — distinct names fill concurrently and an in-flight fill does not consume the entry bound

**Actor.** Two downstream callers resolving different names through one cache.

**Given.** A cache with a one-entry bound, a 60000 ms configured lifetime, and an injected clock fixed at 0; a
fake upstream whose first `alpha` call waits on a release cell while every other call returns immediately with
that name's label.

**When.** The client starts a lookup of `alpha` at port 7001, waits for the upstream to start, resolves `beta` at
port 7002 so that answer settles, resolves `beta` again at port 7003 without releasing `alpha`, then releases
`alpha` and waits for it.

**Then.** `cache|c8|` binds `calls=2`, `alpha=v4/alpha/7001`, `beta=v4/beta/7002`, `betaWarm=v4/cache/7003`:

- `beta`'s first lookup settles in the sole entry slot while `alpha`'s fill is still pending, so the in-flight
  request does not consume the settled bound.
- the second `beta` lookup is served from that retained answer: the upstream is consulted twice in total, and the
  warm answer is retargeted to the caller's port 7003 and tagged `cache`.
- releasing `alpha` then delivers its own upstream answer at its own port 7001, so the held distinct fill
  completes independently of the settled entry.

**Why.** An entry bound is about what the cache retains; counting an unfinished request against it keeps a
settled answer from being stored while another name is still running, and a second lookup of the settled name
then pays for an upstream request the cache was supposed to have removed.

## C9 — purge drops settled answers, keeps an in-flight cell for coalescing, and never publishes a pre-purge result

**Actor.** A downstream client holding a cache that has already stored one positive and one negative answer, two
callers resolving a gated name through that cache, and a purge by the client holding the cache.

**Given.** A fake upstream that numbers every invocation with one global counter and labels each answer from the
number that invocation drew: `seed-pos.example` answers with an address labelled `p<n>`, `seed-neg.example`
refuses with `.failed`, and `purge.example` answers with an address labelled `g<n>`, with that name's first
invocation waiting on a release cell. A long positive and negative lifetime, and a bound of eight entries.

**When.** The client resolves `seed-pos.example` at port 7001 and again at port 7002, resolves
`seed-neg.example` at port 7001 and again at port 7002, then starts caller A for `purge.example` at port 7001
and waits for the upstream to start, purges the cache, starts caller B for the same name at port 7002, waits for
B to reach the cache, releases the upstream, and waits for both callers. It then resolves `purge.example` at
port 7100 and once more at port 7100, resolves `seed-pos.example` at port 7103 and once more at port 7104, and
resolves `seed-neg.example` at port 7101 and once more at port 7102.

**Then.** `cache|c9|` is parsed field by field:

- `seedPosFirstCalls=1`, `seedPosFirst=v4/p1/7001` — the seeded positive lookup misses and consults the upstream,
  which labels its first answer `p1`.
- `seedPosWarmCalls=1`, `seedPosWarm=v4/cache/7002` — the second positive lookup is a warm hit: the upstream
  count is unchanged, the answer is retargeted to 7002, and its `source?` is exactly `some "cache"`.
- `seedNegFirstCalls=2`, `seedNegFirst=err:failed` — the seeded refusal is the upstream's second invocation.
- `seedNegWarmCalls=2`, `seedNegWarm=err:failed` — the second refusal lookup is a warm negative hit: the count
  is unchanged and the caller receives the resolver's own refusal.
- `inFlightCalls=3`, `a=v4/g3/7001`, `b=v4/g3/7002` — the purge did not start a duplicate fill: B joined the
  retained in-flight request, so one upstream call (the third overall) served A and B, each retargeted to its own
  port and carrying the same pre-purge label.
- `afterPurgeCalls=4`, `c=v4/g4/7100` — the pre-purge in-flight result was not published: once that request and
  the purge have completed, a fresh lookup still misses and consults the upstream a fourth time, receiving a new
  label rather than the one the retired fill produced.
- `finalCalls=4`, `d=v4/cache/7100` — the post-purge fill was stored once; the next lookup is served from it
  with the cache tag.
- `posAfterPurgeCalls=5`, `posAfterPurge=v4/p5/7103` — the purge dropped the seeded positive answer, so
  re-resolving that name consults the upstream again and receives a distinguishable fresh label.
- `posAfterWarmCalls=5`, `posAfterWarm=v4/cache/7104` — the post-purge positive answer is now stored: the next
  lookup hits it with the cache tag and no upstream call.
- `negAfterPurgeCalls=6`, `negAfterPurge=err:failed` — the purge dropped the seeded negative answer too, so
  re-resolving that name consults the upstream a sixth time.
- `negAfterWarmCalls=6`, `negAfterWarm=err:failed` — the post-purge refusal is stored: the next lookup is a warm
  negative hit with no upstream call.

Every observation carries the global counter's reading, and every upstream answer is labelled from the counter
draw that produced it. A warm hit therefore shows an unchanged count and the cache tag, while a refill shows an
incremented count and a label no earlier answer carried, so the two cannot be confused, and a seeded answer that
survived the purge cannot be mistaken for one the purge had dropped.

**Why.** A purge has to invalidate every settled positive and negative answer, not only the ones a caller
remembers, without abandoning the callers already attached to a running lookup: publishing the old result after
the purge silently restores the state the caller asked to drop, and dropping the in-flight cell would leave both
the running callers and the next callers to start duplicate work. A stored answer that is silently missing, or a
negative answer that is dropped but not refilled, has to be observable as a fresh upstream call rather than
hidden behind a hit; labelling each upstream answer and counting every invocation is what separates the two.

## C10 — cancelling one waiter neither stops the detached fill nor strands the other waiter

**Actor.** Two downstream callers resolving one name through a cache, plus the client holding the cache.

**Given.** A fake upstream whose first call signals that it started and waits on a release cell; a long
lifetime.

**When.** The client starts caller A for `detach.example` at port 7001 and waits for the upstream to start,
starts caller B for the same name at port 7002 and waits for B to reach the cache, cancels A's handle with a
local failure value, waits for A's result, then releases the upstream and waits for B.

**Then.** `cache|c10|` binds `calls=1`, `a=err:local`, `b=v4/g1/7002`. A stops waiting and returns the
cancellation value before the upstream is released; the shared request still runs to completion and B receives it
retargeted to its own port, so no second upstream request is started.

C10 asserts one cancelled waiter with a surviving caller: the cancelled waiter returns its cancellation value
while the survivor still receives the single shared upstream answer. It does not separately test the
all-waiters-cancelled case.

**Why.** Cancellation is a per-waiter decision. Cancelling a shared fill would abort work another caller is
still waiting for, and ending a caller's wait without eventually delivering its result would strand it.

## C11 — the entry bound evicts the oldest inserted settled name

**Actor.** A downstream Lean client holding a `Resolver` produced by `ResolverCache.Cache.resolver` over a fake
upstream.

**Given.** A cache with `maxEntries = 1`, a long lifetime, and a fixed injected clock; a fake upstream whose
answers are constructed for the requested port and labelled by the upstream invocation (`a<n>` for `alpha`,
`b<n>` for `beta`).

**When.** The client resolves `alpha` at port 7001 (miss), resolves `alpha` again at 7001 (the warm-hit
affirmative control), resolves `beta` at port 7002 (miss), then resolves `alpha` at port 7001 once more.

**Then.** `cache|c11|` binds `afterAlpha=1`, `afterWarm=1`, `afterBeta=2`, `final=3`,
`alphaFirst=v4/a1/7001`, `warm=v4/cache/7001`, `beta=v4/b2/7002`, `alphaFinal=v4/a3/7001`:

- the warm `alpha` lookup is served from the cache with no second upstream call and is tagged `cache`, so the
  cache is functioning before eviction is tested;
- `beta` fills the single settled slot with one new upstream call;
- the final `alpha` lookup is a miss because inserting `beta` evicted the oldest inserted settled name,
  `alpha`, despite `alpha` having been hit; the cache refills it from the upstream, so the total is three calls
  and the final answer carries the fresh upstream label.

**Why.** `maxEntries` bounds the settled names the cache retains. A hit is a read, not a fresh insertion, so it
must not protect a name from eviction; otherwise the bound would retain names that were never re-resolved while
evicting the ones that were, and the eviction order would depend on read traffic rather than insertion order.

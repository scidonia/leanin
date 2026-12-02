module

public import LeanIn.Runtime.Io

public section
/-!
# A resolver seam

`connectHost` takes a `Resolver`, so a caller can decide how a host name becomes addresses. `connectAddr` and
`connect` remain the pre-resolved entry points and never consult one.

A resolver returns `Resolved` records in the order they should be tried, and `connectHost` tries that order under
its own total connect deadline. A `Resolver` is an explicit value rather than an instance: `Resolver.default` is
used when the caller does not supply one, and a supplied resolver replaces the lookup for the connection it is
making.
`ResolverCache` is an explicit wrapper for callers that want caching; it is never enabled automatically.

**The default resolver is the runtime's cancellation-aware libuv lookup, and only the default carries the
platform's lookup semantics.** `Resolver.default` delegates to `Runtime.Io.resolveChecked`, which submits
`uv_getaddrinfo` to libuv's threadpool: the platform libc `getaddrinfo` runs off the event loop, the returned
addresses keep the resolver's A/AAAA order, and the lookup is registered under the cancellation token of the
computation that runs `resolve`. Because that lookup is the platform's, the default follows `/etc/hosts` and the
platform's search domains. A custom resolver promises only what its own implementation does, and one that wants
`/etc/hosts` or search-domain behaviour has to implement it itself. `connectHost` reports a resolver's `.failed`
result as `.dns` and its `.local` as `.io`, and keeps `.deadline` for the connection budget.
-/
namespace LeanIn.Net

/-- One address a resolver produced, with the family it belongs to. The family must agree with the address: the
default resolver derives it from the address, and `connectHost` connects to `address`. -/
structure Resolved where
  /-- The address to connect to, including the target port. -/
  address : Std.Net.SocketAddress
  /-- The address family `address` belongs to. -/
  family : Std.Net.AddressFamily
  /-- An optional lifetime the producer attaches to the answer, in milliseconds. A cache uses it when present,
  and reports the remaining lifetime on a completed hit. -/
  ttl? : Option Std.Time.Millisecond.Offset := none
  /-- An optional producer label for this answer. Completed cache hits label returned copies with `some "cache"`;
  fresh upstream answers preserve the producer's label. -/
  source? : Option String := none
  deriving Inhabited, DecidableEq

/-- A resolved address with its family taken from the address itself. -/
def Resolved.ofAddress (address : Std.Net.SocketAddress) : Resolved :=
  { address := address, family := address.family }

/-- How a host name and a target port become the addresses `connectHost` tries. `resolve` is called once per
connection and returns its addresses in the order they should be attempted. -/
structure Resolver where
  /-- Resolve `host` for the connection's target `port`, in the order the addresses should be tried. -/
  resolve : String → Nat → Task.EAsync Runtime.Io.ResolveFailure (Array Resolved)

/-- The default resolver: the runtime's cancellation-aware lookup over libuv. It submits the platform libc
`getaddrinfo` through libuv's threadpool, so it follows `/etc/hosts` and the platform's search domains; those are
this resolver's semantics, not the seam's. The lookup runs under the cancellation token of the computation that
runs `resolve`, and its refusal and local-failure cases stay `Runtime.Io.ResolveFailure.failed` and `.local`. -/
def Resolver.default : Resolver where
  resolve := fun host port => do
    let addrs ← Runtime.Io.resolveChecked host port.toUInt16
    return addrs.map Resolved.ofAddress

end LeanIn.Net

end

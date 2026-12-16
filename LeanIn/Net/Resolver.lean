module

public import LeanIn.Runtime.Io
public import LeanIn.Net.Error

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

**A resolver may carry a structured trace sink.** `Resolver.trace?` is optional and absent by default: with no
sink the connect path emits nothing, allocates no trace state and behaves as before. When it is present,
`connectHost` calls it with `TraceEvent` values for looking up, completion, failure, cancellation and the address
that won. `Resolver.withTrace` installs the sink together with that resolver's own in-flight gauge, and the
event's `inflight` value is that gauge's reading — it counts only lookups through this resolver and never mixes
another instance's. The runtime's process-wide native gauge remains separately `Runtime.Io.resolveStats`. The
sink runs inline on whichever thread produces the event, which may be outside a runtime carrier — a direct-root
cancellation may, for example, finalize through `Task.cancel` on an `IO.asTask` thread — so it should be cheap
and must not throw. A lookup that the caller explicitly cancels is traced as a `.caller` cancellation, not as
an expired budget; only the sink's presence installs the cancellation observer that withdraws the lookup child.

`Resolved.source` is the closed, typed origin of an answer (`libuv`, `cache`, or `custom`), while `source?` remains
the free-form producer label a cache and the D3 contract use. A trace's completed resolution reports the first
returned record's typed source; an outcome with no record (empty success, refusal, deadline or caller
cancellation) reports the source of the path that actually ran, through `resolveTracked?` when a resolver
implements it and otherwise through the resolver's declared `source`. A cache therefore reports `.cache` for its
own hits, including negative ones, and the wrapped resolver's source for work it forwarded upstream.
-/
namespace LeanIn.Net

/-- **Where a resolved answer came from.** `libuv` is the runtime's default lookup, `cache` a completed
`ResolverCache` hit, and `custom` any other resolver (the default for `Resolved.ofAddress`). -/
inductive ResolvedSource where
  | libuv
  | cache
  | custom
  deriving Repr, BEq, DecidableEq, Inhabited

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
  /-- The closed, typed origin of this answer. `Resolved.ofAddress` leaves it `.custom`, the default resolver
  labels its answers `.libuv`, and a completed cache hit labels returned copies `.cache`. -/
  source : ResolvedSource := .custom
  deriving Inhabited, DecidableEq

/-- A resolved address with its family taken from the address itself. The typed source stays `.custom`: a custom
resolver promises its own behaviour, and one whose answers have another origin sets `source` itself. -/
def Resolved.ofAddress (address : Std.Net.SocketAddress) : Resolved :=
  { address := address, family := address.family }

/-- The typed source of a lookup outcome: its first record's marker, or `fallback` when the outcome carried no
records. The fallback is the resolver's declared no-record source, which is what a completed cache miss reports
as upstream rather than as the cache. -/
def Resolved.sourceOf (fallback : ResolvedSource) (records : Array Resolved) : ResolvedSource :=
  match records[0]? with
  | some record => record.source
  | none        => fallback

/-- **A traced resolver's own in-flight gauge.** It counts only the lookups that run through the `Resolver`
this gauge belongs to, independent of any other resolver instance and of the runtime's process-wide native
gauge (`Runtime.Io.resolveStats`). A resolver constructed without `withTrace` carries no gauge and pays nothing;
a sink attached directly to the raw `trace?` field has no shared gauge, so that connect falls back to a gauge of
its own rather than sharing another resolver's count. -/
structure TraceGauge where
  private pending : Std.Mutex Nat

namespace TraceGauge

/-- A gauge for one traced resolver.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new : IO TraceGauge := return ⟨← Std.Mutex.new 0⟩

/-- Count one traced lookup and return the gauge's new reading.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def lookupStarted (g : TraceGauge) : IO Nat :=
  g.pending.atomically do
    let n ← get
    set (n + 1)
    return n + 1

/-- Retire one traced lookup and return the gauge's new reading.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def lookupFinished (g : TraceGauge) : IO Nat :=
  g.pending.atomically do
    let n ← get
    let n := if n == 0 then 0 else n - 1
    set n
    return n

/-- The gauge's current reading.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def current (g : TraceGauge) : IO Nat :=
  g.pending.atomically do return (← get)

end TraceGauge

/-- **Why a lookup ended without an answer.** `deadline` is the connect budget expiring and cancelling the
lookup; `caller` is the caller cancelling the connect itself. Keeping them apart is what lets a trace report an
explicit cancellation rather than an expired budget. -/
inductive TraceCancelReason where
  | deadline
  | caller
  deriving Repr, BEq, DecidableEq, Inhabited

/-- **One structured observation from the connect path.** `connectHost` emits these to `Resolver.trace?` when a
sink is present; every field is the value of that observation rather than a value recovered later.

`inflight` is the number of lookups outstanding **for this traced resolver** at that observation, including the
one starting (`resolveStart`) or excluding the one that just ended. It is read from the gauge `withTrace`
installs, so it never counts another resolver instance's lookups; the runtime's process-wide native gauge is the
separate `Runtime.Io.resolveStats`. A resolver without a sink has no gauge and emits nothing. The event durations
and instants are monotonic nanoseconds from `IO.monoNanosNow`, so `endNanos - startNanos` is the duration the
event reports. Every terminal event carries the actual `ResolvedSource` of the path that ran: a completed answer
uses the first record's marker or the resolver's tracked outcome, and an empty, failed, expired or
caller-cancelled lookup uses the source recorded before the outcome or the resolver's declared no-record source.
`connectWon` carries the address whose attempt produced the returned client. -/
inductive TraceEvent where
  /-- A lookup is starting. -/
  | resolveStart (host : String) (port : Nat) (atNanos inflight : Nat)
  /-- The lookup completed with `addresses` addresses from `source`. -/
  | resolveDone (host : String) (port : Nat) (startNanos endNanos inflight : Nat)
      (source : ResolvedSource) (addresses : Nat)
  /-- The lookup failed; `failure` is the resolver channel's own result and `source` the resolver that
  produced it. -/
  | resolveFailed (host : String) (port : Nat) (startNanos endNanos inflight : Nat)
      (failure : Runtime.Io.ResolveFailure) (source : ResolvedSource)
  /-- The lookup was cancelled and never produced an answer; `source` is the resolver that was withdrawn. -/
  | resolveCancelled (host : String) (port : Nat) (startNanos endNanos inflight : Nat)
      (reason : TraceCancelReason) (source : ResolvedSource)
  /-- An address attempt succeeded; `address` is the one that won and `startNanos` is the connect's start. -/
  | connectWon (host : String) (port : Nat) (address : Std.Net.SocketAddress)
      (startNanos endNanos : Nat)
  /-- The connect failed with `error`, after resolution; `source` is the resolution's actual path. -/
  | connectFailed (host : String) (port : Nat) (atNanos : Nat) (error : Error)
      (source : ResolvedSource)
  /-- The caller cancelled the connect itself; no client is delivered. -/
  | connectCancelled (host : String) (port : Nat) (atNanos : Nat) (source : ResolvedSource)

namespace TraceEvent

/-- **The duration an event reports**, derived from its own `startNanos` and `endNanos` rather than stored as a
separate field. Returns `none` for events that carry no start/end pair (`resolveStart`, `connectFailed`,
`connectCancelled`). -/
def durationNanos? : TraceEvent → Option Nat
  | .resolveDone _ _ startNanos endNanos _ _ _ => some (endNanos - startNanos)
  | .resolveFailed _ _ startNanos endNanos _ _ _ => some (endNanos - startNanos)
  | .resolveCancelled _ _ startNanos endNanos _ _ _ => some (endNanos - startNanos)
  | .connectWon _ _ _ startNanos endNanos => some (endNanos - startNanos)
  | .resolveStart _ _ _ _ => none
  | .connectFailed _ _ _ _ _ => none
  | .connectCancelled _ _ _ _ => none

end TraceEvent

/-- How a host name and a target port become the addresses `connectHost` tries. `resolve` is called once per
connection and returns its addresses in the order they should be attempted. -/
structure Resolver where
  /-- Resolve `host` for the connection's target `port`, in the order the addresses should be tried. -/
  resolve : String → Nat → Task.EAsync Runtime.Io.ResolveFailure (Array Resolved)
  /-- An optional structured trace sink. Absent by default, in which case the connect path emits nothing and
  behaves exactly as before; when present it receives `TraceEvent` values from `connectHost`, including failure
  and cancellation events. -/
  trace? : Option (TraceEvent → IO Unit) := none
  /-- **The resolver's declared source for an outcome that carries no record.** A completed answer reports its
  first record's `source`; this value covers a successful empty answer, a refusal and a lookup withdrawn before
  completion. The default resolver declares `.libuv`, a cache forwards the resolver it wraps (a cache miss that
  fails is upstream work, not a cache hit), and every other resolver is `.custom`. -/
  source : ResolvedSource := .custom
  /-- **An optional tracked lookup**: the same resolution as `resolve`, also reporting the typed source of the
  actual path for this call in both channels, so a cache can report a negative hit as `.cache` and a miss as
  upstream. Absent by default; `connectHost` uses it only when a trace sink is present, and falls back to
  `resolve` with `source` otherwise. -/
  resolveTracked? :
      Option (String → Nat →
        Task.EAsync (Runtime.Io.ResolveFailure × ResolvedSource)
          (Array Resolved × ResolvedSource)) := none
  /-- **This resolver's traced in-flight gauge**, installed by `withTrace` and absent otherwise. Its reading is
  the `inflight` value of a sink event for this resolver; it never mixes another resolver's lookups. The
  runtime's process-wide native gauge is separately `Runtime.Io.resolveStats`. -/
  traceGauge? : Option TraceGauge := none

/-- The default resolver: the runtime's cancellation-aware lookup over libuv. It submits the platform libc
`getaddrinfo` through libuv's threadpool, so it follows `/etc/hosts` and the platform's search domains; those are
this resolver's semantics, not the seam's. The lookup runs under the cancellation token of the computation that
runs `resolve`, and its refusal and local-failure cases stay `Runtime.Io.ResolveFailure.failed` and `.local`. Its
answers carry the typed `.libuv` source. -/
def Resolver.default : Resolver where
  source := .libuv
  resolve := fun host port => do
    let addrs ← Runtime.Io.resolveChecked host port.toUInt16
    return addrs.map fun addr => { Resolved.ofAddress addr with source := .libuv }
  resolveTracked? := some fun host port =>
    ⟨fun k ctx =>
      (Runtime.Io.resolveChecked host port.toUInt16).step
        (fun r ctx' => k (match r with
          | .ok addrs =>
              .ok (addrs.map fun addr => { Resolved.ofAddress addr with source := .libuv }, .libuv)
          | .error failure => .error (failure, .libuv)) ctx') ctx⟩

/-- Attach `sink` to `resolver`, keeping everything else and installing this resolver's own in-flight gauge.
The allocation is the only cost; a resolver without a sink carries neither the sink nor a gauge.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Resolver.withTrace (resolver : Resolver) (sink : TraceEvent → IO Unit) : IO Resolver := do
  let gauge ← TraceGauge.new
  return { resolver with trace? := some sink, traceGauge? := some gauge }

/-- Run a resolver's ordinary lookup and pair each outcome with the source that path declares, for an outcome
that carries no record. This is the no-trace path: it calls `resolve`, never an optional tracked implementation.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Resolver.resolveUntracked (resolver : Resolver) (host : String) (port : Nat) :
    Task.EAsync (Runtime.Io.ResolveFailure × ResolvedSource) (Array Resolved × ResolvedSource) :=
  ⟨fun k ctx =>
    (resolver.resolve host port).step
      (fun r ctx' => k (match r with
        | .ok records => .ok (records, Resolved.sourceOf resolver.source records)
        | .error failure => .error (failure, resolver.source)) ctx') ctx⟩

/-- Run a resolver's lookup with the actual source of this call when the resolver tracks it, and with its
declared no-record source otherwise. The trace path uses this; a resolver with no tracked implementation behaves
exactly as `resolveUntracked`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Resolver.resolveTraced (resolver : Resolver) (host : String) (port : Nat) :
    Task.EAsync (Runtime.Io.ResolveFailure × ResolvedSource) (Array Resolved × ResolvedSource) :=
  match resolver.resolveTracked? with
  | some tracked => tracked host port
  | none         => resolver.resolveUntracked host port

end LeanIn.Net

end

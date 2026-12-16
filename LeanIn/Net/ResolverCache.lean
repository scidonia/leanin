module

public import LeanIn.Net.Resolver
public import LeanIn.Runtime.Clock

public section
/-!
# A resolver cache

`ResolverCache.new` wraps an existing resolver only when a caller explicitly constructs the wrapper. Supply the
positive fallback `ttl`, `negativeTtl`, and `maxEntries` in `Config`, then pass `Cache.resolver cache` anywhere a
`Resolver` is accepted. This does not change `Resolver.default`, which remains the uncached libuv lookup. A cache
constructed over a traced resolver forwards that resolver's sink and in-flight gauge rather than replacing the
resolver identity the gauge is scoped to.

For positive answers, each record's `ttl?` takes precedence over the configured fallback. Records are retained
by name and address family, then merged back into the resolver's original array order; an expired family bucket
causes a fresh full-name lookup. Cache hits rewrite addresses to the current caller's port, set `source?` to
`some "cache"`, set the typed `source` to `.cache`, and report each record's remaining lifetime. A negative hit
is also `.cache`; a miss reports the typed source of the path that actually ran, including when it fails or
returns no addresses — so a miss over a resolver that is itself a cache reports the lower cache's `.cache` when
that cache answered from its own entry, not a label assumed from the outer resolver. Successful empty answers
and `.failed` refusals use `negativeTtl`; `.local` failures are not cached. `maxEntries` bounds settled positive
and negative answers in FIFO insertion order; hits do not refresh that order. Setting `enabled := false` bypasses
both storage and in-flight sharing. `clock` can supply a clock for expiry control; otherwise a live clock is used.

Concurrent lookups for the same name share one upstream request. Cancelling a caller ends only that caller's wait.
Implementation note: the shared fill is detached from caller cancellation and may continue after all waiters leave.
That all-waiters case is not separately tested by C10 and is not a public API guarantee; callers should not rely on
completion or cache publication after every waiter cancels. `purge` removes settled answers and prevents fills
started before the purge from repopulating them, while allowing those fills to satisfy existing and new waiters.
`maxEntries` does not bound distinct names currently filling; the wrapped resolver's own limits apply. The default
resolver's cancellation behavior is unchanged.
-/
namespace LeanIn.Net.ResolverCache

/-- Cache configuration. -/
structure Config where
  /-- Fallback positive lifetime for records without a resolver-supplied `ttl?`, in milliseconds. -/
  ttl : Std.Time.Millisecond.Offset
  /-- Lifetime for `.failed` refusals and successful empty answers, in milliseconds. -/
  negativeTtl : Std.Time.Millisecond.Offset
  /-- Maximum number of settled positive answers and negative answers retained. In-flight requests do not count. -/
  maxEntries : Nat
  /-- Disable both cache storage and in-flight sharing when `false`. -/
  enabled : Bool := true
  /-- Optional clock for expiry; `none` uses a live clock. -/
  clock : Option Runtime.Clock := none

/-- One cached record: the resolver's answer, the index it had in that answer's array, and the instant at which
the record stops being served. -/
private structure CachedRecord where
  resolved : Resolved
  index : Nat
  expiresAt : Nat

/-- The records of one family, and the instant at which the bucket stops being served. -/
private structure FamilyBucket where
  family : Std.Net.AddressFamily
  records : Array CachedRecord
  expiresAt : Nat

/-- One upstream answer: its name, every family it contains, and the bucket per family. `seq` orders answers for
eviction, newest first. -/
private structure CachedAnswer where
  name : String
  families : List Std.Net.AddressFamily
  buckets : List FamilyBucket
  seq : Nat

/-- What a negative entry records: an upstream success that carried no addresses, or an upstream refusal. -/
private inductive NegativeResult where
  | empty
  | failed (message : String)

/-- A briefly cached negative answer, either an empty success or a refusal. -/
private structure Negative where
  name : String
  result : NegativeResult
  expiresAt : Nat
  seq : Nat

/-- One shared upstream outcome: the wrapped resolver's result together with the typed source of the path that
produced it, on both channels, so every caller of a fill reports what actually ran. -/
private abbrev SharedOutcome :=
  Except (Runtime.Io.ResolveFailure × ResolvedSource) (Array Resolved × ResolvedSource)

/-- The join cell one in-flight upstream request fills, and the identity used to retire it. The cell carries the
tracked outcome so followers of a shared fill see the same per-call source the leader received. -/
private structure Inflight where
  name : String
  id : Nat
  cell : Task.Join SharedOutcome

/-- The cache's mutable state. Plain lists rather than a hash map: `Std.Net.AddressFamily` has no `Hashable`
instance, and the entry bound keeps these lists small. -/
private structure State where
  answers : List CachedAnswer := []
  negatives : List Negative := []
  /-- At most one entry per name in normal operation; distinct names may fill concurrently, bounded only by the
  wrapped resolver. A purge starts a new generation: a fill started before it still settles the callers already
  waiting, but its result is not published, and later lookups coalesce onto the retained entry until it retires. -/
  inflight : List Inflight := []
  nextId : Nat := 0
  nextSeq : Nat := 0
  generation : Nat := 0

/-- A cache over one resolver. -/
structure Cache where
  private inner : Resolver
  private config : Config
  private clock : Runtime.Clock
  private state : Std.Mutex State

/-- Create a `Cache` over `inner` with `config`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new (inner : Resolver) (config : Config) : IO Cache := do
  let clock ← match config.clock with
    | some clock => pure clock
    | none       => Runtime.Clock.live <$> Runtime.Hooks.new
  let state ← Std.Mutex.new ({} : State)
  return { inner := inner, config := config, clock := clock, state := state }

namespace Cache

private def dropLast {α : Type} (xs : List α) : List α :=
  xs.take (xs.length - 1)

/-- The resolver's own family sequence, first appearance first. -/
private def familyOrder (records : Array Resolved) : List Std.Net.AddressFamily :=
  records.foldl (fun acc r => if acc.elem r.family then acc else acc ++ [r.family]) []

/-- A record's lifetime in nanoseconds: its own `ttl?` when it has one, the configured fallback otherwise. -/
private def ttlNanos (config : Config) (r : Resolved) : Nat :=
  let ttl := match r.ttl? with
    | some ttl => ttl
    | none     => config.ttl
  ttl.toInt.toNat * 1000000

/-- Group an answer into one bucket per family. Each family expires at the earliest lifetime among its records. -/
private def buildAnswer (config : Config) (name : String) (now : Nat) (seq : Nat)
    (records : Array Resolved) : CachedAnswer :=
  let indexed := records.mapIdx fun i r =>
    ({ resolved := r, index := i, expiresAt := now + ttlNanos config r } : CachedRecord)
  let families := familyOrder records
  let buckets := families.map fun family =>
    let rs := indexed.filter (fun r => r.resolved.family == family)
    match rs[0]? with
    | none => ({ family := family, records := #[], expiresAt := now } : FamilyBucket)
    | some first =>
        let expiresAt := rs.foldl (fun acc r => Nat.min acc r.expiresAt) first.expiresAt
        { family := family, records := rs, expiresAt := expiresAt }
  { name := name, families := families, buckets := buckets, seq := seq }

/-- Drop answers and negative entries that can no longer be served. -/
private def prune (s : State) (now : Nat) : State :=
  { s with
      answers := s.answers.filter (fun a =>
        !a.buckets.isEmpty && a.buckets.all (fun b => b.expiresAt > now))
      negatives := s.negatives.filter (fun n => n.expiresAt > now) }

/-- Evict the oldest answers until the bound holds. Each step removes exactly one entry, so `fuel` of the current
count is enough; a single answer larger than the bound is itself evicted rather than left over it. -/
private def trimAux (s : State) (max fuel : Nat) : State :=
  match fuel with
  | 0 => s
  | fuel + 1 =>
      if s.answers.length + s.negatives.length <= max then s
      else
        match s.answers.getLast?, s.negatives.getLast? with
        | some a, some n =>
            if a.seq <= n.seq then trimAux { s with answers := dropLast s.answers } max fuel
            else trimAux { s with negatives := dropLast s.negatives } max fuel
        | some _, none => trimAux { s with answers := dropLast s.answers } max fuel
        | none, some _ => trimAux { s with negatives := dropLast s.negatives } max fuel
        | none, none => s

private def trim (s : State) (max : Nat) : State :=
  trimAux s max (s.answers.length + s.negatives.length)

/-- Store one positive answer, replacing any earlier answer or refusal for the same name. -/
private def putAnswer (config : Config) (s : State) (name : String) (now : Nat)
    (records : Array Resolved) : State :=
  let answer := buildAnswer config name now s.nextSeq records
  let s :=
    { s with
        answers := answer :: s.answers.filter (fun a => a.name != name)
        negatives := s.negatives.filter (fun n => n.name != name)
        nextSeq := s.nextSeq + 1 }
  trim (prune s now) config.maxEntries

/-- Store one negative answer, replacing any earlier answer or negative entry for the same name. -/
private def putNegative (config : Config) (s : State) (name : String) (now : Nat)
    (result : NegativeResult) : State :=
  let expiresAt := now + config.negativeTtl.toInt.toNat * 1000000
  let s :=
    { s with
        answers := s.answers.filter (fun a => a.name != name)
        negatives := { name := name, result := result, expiresAt := expiresAt, seq := s.nextSeq } ::
          s.negatives.filter (fun n => n.name != name)
        nextSeq := s.nextSeq + 1 }
  trim (prune s now) config.maxEntries

/-- The whole milliseconds left before `expiresAt` at `now`, as the lifetime reported by a hit. -/
private def remainingTtl (now expiresAt : Nat) : Std.Time.Millisecond.Offset :=
  Std.Time.Millisecond.Offset.ofNat ((expiresAt - now) / 1000000)

/-- A still-valid answer for `name`, merged back into the resolver's original order. Every family bucket must be
valid, so a partially expired answer is a miss. A hit is a copy of the cached records: each one is tagged with
the cache as its source and with the whole milliseconds left before its own expiry at `now`. -/
private def answerHit? (s : State) (now : Nat) (name : String) : Option (Array Resolved) :=
  match s.answers.find? (fun a => a.name == name) with
  | none => none
  | some a =>
      if a.families.isEmpty then none
      else if a.buckets.length == a.families.length &&
              a.buckets.all (fun b => b.expiresAt > now) then
        let records := a.buckets.foldl (fun acc b =>
          acc ++ b.records.map (fun r =>
            ({ r with resolved :=
                { r.resolved with
                    source? := some "cache"
                    source := .cache
                    ttl? := some (remainingTtl now r.expiresAt) } } : CachedRecord))) #[]
        some ((records.qsort (fun x y => x.index < y.index)).map (fun r => r.resolved))
      else none

/-- A still-valid negative answer for `name`, either an empty success or a refusal. -/
private def negativeHit? (s : State) (now : Nat) (name : String) : Option NegativeResult :=
  match s.negatives.find? (fun n => n.name == name && n.expiresAt > now) with
  | some n => some n.result
  | none   => none

/-- Which way one `resolve` call proceeds. The leader registers a fresh join cell before this decision returns;
the detached fill resolves it with the tracked outcome. -/
private inductive Lookup where
  | hit (records : Array Resolved)
  | negative (result : NegativeResult)
  | follow (cell : Task.Join SharedOutcome)
  | lead (id : Nat) (generation : Nat)
      (cell : Task.Join SharedOutcome)

/-- Read the cache and register this call as a follower or as the leader of one upstream request. -/
private def decide (cache : Cache) (name : String) (now : Nat)
    (cell : Task.Join SharedOutcome) : IO Lookup :=
  cache.state.atomically do
    let s ← get
    match answerHit? s now name with
    | some records => return (.hit records : Lookup)
    | none =>
        match negativeHit? s now name with
        | some result => return (.negative result : Lookup)
        | none =>
            match s.inflight.find? (fun i => i.name == name) with
            | some i => return (.follow i.cell : Lookup)
            | none =>
                let id := s.nextId
                let generation := s.generation
                set { s with
                  inflight := ({ name := name, id := id, cell := cell } : Inflight) :: s.inflight
                  nextId := id + 1 }
                return (.lead id generation cell : Lookup)

/-- Retire the in-flight entry and publish what the upstream request produced, unless a purge happened while it
was running. Only the records decide publication; the typed source is carried by the shared cell, not stored. -/
private def settle (cache : Cache) (name : String) (id : Nat) (generation : Nat) (now : Nat)
    (result : SharedOutcome) : IO Unit :=
  cache.state.atomically do
    let s ← get
    let s := { s with inflight := s.inflight.filter (fun i => i.id != id) }
    if s.generation != generation then
      set s
    else
      match result with
      | .ok (records, _) =>
          if records.isEmpty then set (putNegative cache.config s name now .empty)
          else set (putAnswer cache.config s name now records)
      | .error ((.failed message), _) => set (putNegative cache.config s name now (.failed message))
      | .error ((.local _), _) => set s

/-- The detached upstream request: resolve once through the wrapped resolver's tracked lookup, so the shared cell
carries the actual source of this call on both channels, publish the result and retire the in-flight entry, then
release every waiter on `cell` outside the state lock, and return the value to the (unobserved) spawned task. -/
private def fill (cache : Cache) (name : String) (port : Nat) (id : Nat) (generation : Nat)
    (cell : Task.Join SharedOutcome) :
    Task.EAsync (Runtime.Io.ResolveFailure × ResolvedSource) (Array Resolved × ResolvedSource) := do
  let captured : SharedOutcome ←
    ⟨fun k ctx => (cache.inner.resolveTraced name port).step
      (fun r ctx' => k (.ok r) ctx') ctx⟩
  let now ← Task.EAsync.ofAsync (Task.Async.ofIO cache.clock.now)
  Task.EAsync.ofAsync (Task.Async.ofIO (cache.settle name id generation now captured))
  let push ← Task.EAsync.ofAsync Task.Async.push
  Task.EAsync.ofAsync (Task.Async.ofIO (Task.Join.resolve cell push captured))
  match captured with
  | .ok outcome => return outcome
  | .error failure => throw failure

/-- Drop the typed source from a shared outcome for an ordinary `resolve` caller. -/
private def untrackedOutcome :
    SharedOutcome → Except Runtime.Io.ResolveFailure (Array Resolved)
  | .ok (records, _) => .ok records
  | .error (failure, _) => .error failure

/-- Await one shared cell without allocating a handle of its own: this is the same registration `Async.await`
performs, but the token on a per-caller handle is never read by `await` and a caller's cancellation must not
retire the shared fill. The cell's failure is rethrown on this caller's channel; the typed source is dropped
because an ordinary `resolve` caller has no field for it. -/
private def awaitCell (cell : Task.Join SharedOutcome) :
    Task.EAsync Runtime.Io.ResolveFailure (Array Resolved) :=
  ⟨fun k ctx => do
    match ← Task.Join.value? cell with
    | some outcome => k (untrackedOutcome outcome) ctx
    | none => Task.Join.onReady cell ctx (fun outcome ctx' => k (untrackedOutcome outcome) ctx')⟩

/-- Rewrite an address to the port of the current `resolve` call. The port is deliberately not part of the cache
key, so both a hit and a shared in-flight answer have to be re-targeted for each caller. -/
private def withPort (port : Nat) (address : Std.Net.SocketAddress) : Std.Net.SocketAddress :=
  match address with
  | .v4 a => .v4 { a with port := port.toUInt16 }
  | .v6 a => .v6 { a with port := port.toUInt16 }

private def rewritePort (port : Nat) (records : Array Resolved) : Array Resolved :=
  records.map fun r => { r with address := withPort port r.address }

/-- Await a shared fill and report the tracked outcome for this caller exactly as the fill recorded it: a cache
hit below reports `.cache`, and a forwarded miss reports the wrapped resolver's source, including for an empty
or failed outcome that carries no record. -/
private def awaitCellTracked (cell : Task.Join SharedOutcome) :
    Task.EAsync (Runtime.Io.ResolveFailure × ResolvedSource) (Array Resolved × ResolvedSource) :=
  ⟨fun k ctx => do
    match ← Task.Join.value? cell with
    | some outcome => k outcome ctx
    | none => Task.Join.onReady cell ctx k⟩

/-- The tracked lookup: identical resolution to `resolve`, also reporting the path that actually ran. A cache
hit (positive or negative) is `.cache`; a forwarded miss reports the source the shared fill observed, including
for an empty or failed outcome that carries no record. -/
private def resolveTracked (cache : Cache) (name : String) (port : Nat) :
    Task.EAsync (Runtime.Io.ResolveFailure × ResolvedSource) (Array Resolved × ResolvedSource) := do
  if !cache.config.enabled then
    Resolver.resolveTraced cache.inner name port
  else
    let now ← Task.EAsync.ofAsync (Task.Async.ofIO cache.clock.now)
    let cell ← Task.EAsync.ofAsync
      (Task.Async.ofIO (Task.Join.new : IO (Task.Join SharedOutcome)))
    let lookup ← Task.EAsync.ofAsync (Task.Async.ofIO (cache.decide name now cell))
    match lookup with
    | .hit records => return (rewritePort port records, .cache)
    | .negative (.empty) => return ((#[] : Array Resolved), .cache)
    | .negative (.failed message) => throw ((.failed message), .cache)
    | .follow cell =>
        let (records, source) ← awaitCellTracked cell
        return (rewritePort port records, source)
    | .lead id generation cell =>
        let _ ← Task.EAsync.ofAsync
          (Task.Async.spawn (cache.fill name port id generation cell))
        let (records, source) ← awaitCellTracked cell
        return (rewritePort port records, source)

/-- The `Resolver` value for `cache`. Its optional trace sink and in-flight gauge are the wrapped resolver's, so
constructing the cache does not silently drop telemetry or replace the count scope a caller attached below it.
Its declared no-record source is the wrapped resolver's, because an outcome with no record is forwarded upstream;
a cache's own hits report `.cache` through `resolveTracked?`, and a miss reports the source the shared fill
observed — the wrapped resolver's own, or `.cache` when that resolver's own hit produced the outcome. -/
def resolver (cache : Cache) : Resolver where
  trace? := cache.inner.trace?
  traceGauge? := cache.inner.traceGauge?
  source := cache.inner.source
  resolveTracked? := some (resolveTracked cache)
  resolve := fun name port => do
    if !cache.config.enabled then
      let result ← cache.inner.resolve name port
      return result
    let now ← Task.EAsync.ofAsync (Task.Async.ofIO cache.clock.now)
    let cell ← Task.EAsync.ofAsync
      (Task.Async.ofIO (Task.Join.new : IO (Task.Join SharedOutcome)))
    let lookup ← Task.EAsync.ofAsync (Task.Async.ofIO (cache.decide name now cell))
    match lookup with
    | .hit records => return rewritePort port records
    | .negative (.empty) => return (#[] : Array Resolved)
    | .negative (.failed message) => throw (.failed message)
    | .follow cell =>
        let records ← awaitCell cell
        return rewritePort port records
    | .lead id generation cell =>
        let _ ← Task.EAsync.ofAsync
          (Task.Async.spawn (cache.fill name port id generation cell))
        let records ← awaitCell cell
        return rewritePort port records

/-- Drop all cached answers. A new generation invalidates publication by fills already running; their in-flight
entries stay registered so later lookups coalesce onto them, and they still settle the callers already waiting.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def purge (cache : Cache) : IO Unit :=
  cache.state.atomically do
    let s ← get
    set { s with answers := [], negatives := [], generation := s.generation + 1 }

end Cache

end LeanIn.Net.ResolverCache

end

module

public import Std
public import LeanIn.Net.Error
public import LeanIn.Task.Error
public import LeanIn.Runtime.Leaf
public import LeanIn.Runtime.Clock

public section
/-!
# The transport interface and the one-slot read behind `recv?`

A carrier — TCP or TLS — is used through one record of four operations (plus an optional sized read),
mirroring `Std.Http.Transport`'s shape while reporting on `LeanIn.Net.Error`:

* `recv` is the ordinary read with no stop or deadline.
* `sendAll` writes buffers in the order given.
* `recv?` is the cancelable read: it races a caller's **readiness wait** against the caller's stop and an
  optional deadline, never a dequeue and never the socket read underneath.
* `recvSized?` is the optional size-aware form of `recv?`; `none` means the carrier cannot honor an explicit
  size, so a caller must refuse rather than read unsized.
* `close` releases the carrier.

**Why the read is a slot.** Cancelling a parked *socket* read loses whatever the read was about to consume: the
raw registration is not a task registration, so the race's cancellation cannot recover the bytes it took. So the
long-lived reader owns the parked read and publishes its completed outcome into a capacity-one `ReadSlot`; a
caller's stop or deadline cancels only the caller's **readiness wait**, which consumes nothing, and a completion
that races with that wait stays in the slot for the next caller. The caller dequeues atomically with `takeReady`
only after readiness has won, so no cancelled wait can remove bytes. That ownership rule is the decision
`docs/nats-transport-plan.md` §6.1 records.

The supported cancellation of a read is therefore the caller's stop or deadline. Explicit `Task.cancel` of the
outer computation has no cancellation-to-settlement observer here and no atomic ownership transfer, so releasing a
read admission after the carrier settles on cancellation is not implemented: a cancelled outer step neither waits
for the parked carrier read nor releases its slot admission.

**The slot's mechanism**, following `LeanIn.Task.Sync`'s waiter idiom: one `Std.Mutex` over the buffered outcome,
a closed bit and the three waiter lists — `space` for publishers, `ready` for `recv?` callers waiting on
readiness, `data` for the parking `take`; a publisher or a parking take registers a fresh one-shot `Join Unit` and
parks on it with `Join.onReady`, and a wake only re-enters the same step, which re-reads the state, while a
readiness registration instead hands its fresh `Join` cell out as the handle the race watches. A wake
transfers nothing, so a cancelled **readiness wait** consumes nothing: the buffered outcome is removed only by
`takeReady`, after readiness has won, or by `take`'s own step. `publish` parks while the slot is occupied and
never overwrites, and `close` is idempotent, refuses later publication, wakes every list, and leaves a buffered
outcome for a take to report before the closed result.

A readiness entry also carries the cancellation token of the handle it backs, and the list carries its own length,
`readyLen`, and the length it had at the last walk, `readyScanned`. `waitReady` takes a walk over the list — the
same bounded sweep `LeanIn.Task.Sync` uses — only when `readyLen` exceeds twice `readyScanned`, dropping the
entries whose token is set and resetting `readyScanned` to the survivors' length. So a cancelled readiness
registration is retired by a later `waitReady` rather than waiting for a publish or a close: the total walk cost
stays linear in the number of registrations, and the list stays within a constant factor of the waiters that are
still live, however many deadlines a stalled read absorbs. `publish` and `close` clear the list and reset both
counters, which is the same retirement in bulk.

The slot is used by one reader, one publisher and **one consumer**. It is a slot, not a queue: a second buffered
outcome is never stored, and a publisher that finds the slot occupied parks rather than growing it. The consumer
uses one style: the cancelable `recv?` (readiness wait, then `takeReady`) or the parking `take`, not both
against the same slot. A readiness wake is broadcast, so two concurrent `recv?` callers could both be woken for
one buffered outcome and the second would find an empty, open slot; `takeReady` reports that as a loud `.io`
violation of the single-consumer rule rather than as a silent end of stream.
-/

namespace LeanIn.Net

/-- **The maximum one sized read may return.** Zero and any value above the native 65,536-byte read cap
normalize to the cap; a caller's smaller maximum is kept. The cap is the one the TCP reader uses, so a sized
read never asks a carrier for more than an ordinary read already could. -/
def normalizeReadSize (size : UInt64) : UInt64 :=
  if size == 0 || size > 65536 then 65536 else size

/-- **The outcome of a delimiter-delimited read.** `found` carries the consumed slice ending with the
delimiter; `capped` reports that `maxLen` bytes were scanned without a delimiter; `eof` carries the bytes
collected before end of stream. `capped` is distinct from an empty read and from `eof`, so a caller can tell a
cap from end of stream or data. -/
inductive RecvUntilResult where
  /-- The delimiter was found: the consumed bytes, ending with the delimiter and no larger than `maxLen`. -/
  | found (bytes : ByteArray)
  /-- The scan reached `maxLen` bytes without a full delimiter occurrence; no bytes are returned. -/
  | capped
  /-- End of stream arrived before the delimiter: the bytes collected so far. -/
  | eof (bytes : ByteArray)

/-- Whether `delim` occurs in `bytes` starting at `i`, compared byte for byte. -/
private def delimiterMatchesAt (delim bytes : ByteArray) (i j : Nat) : Bool :=
  if j < delim.size then
    if i + j < bytes.size then
      if delim.get! j == bytes.get! (i + j) then delimiterMatchesAt delim bytes i (j + 1) else false
    else false
  else true
termination_by delim.size - j
decreasing_by omega

/-- **End index of the first full delimiter occurrence at or after `start`.** The scan is byte-exact — only
`ByteArray` bytes are compared, with no string or UTF-8 coercion — and returns the index just past the matched
delimiter, or `none` when no full occurrence fits within `bytes`. An empty delimiter matches at `start` when
`start` is within `bytes`. -/
def findDelimiter (delim bytes : ByteArray) (start : Nat := 0) : Option Nat :=
  let rec go (i fuel : Nat) : Option Nat :=
    match fuel with
    | 0 => none
    | fuel + 1 =>
        if i + delim.size > bytes.size then none
        else if delimiterMatchesAt delim bytes i 0 then some (i + delim.size)
        else go (i + 1) fuel
  go start (bytes.size + 1)

/-- **A carrier's four operations**, one dictionary passed explicitly. `α` is the carrier's own value — a
connected socket or a TLS stream — and every operation reports on `LeanIn.Net.Error`. -/
structure Transport (α : Type) where
  /-- Read up to the given number of bytes, or `none` at end of stream. The ordinary read: it does not race a
  stop or a deadline. -/
  recv : α → UInt64 → Task.EAsync LeanIn.Net.Error (Option ByteArray)
  /-- Write every buffer, in the array's order, completing when the last native write did. -/
  sendAll : α → Array ByteArray → Task.EAsync LeanIn.Net.Error Unit
  /-- **The cancelable read**: the slot's readiness wait raced against `stop` and an optional relative deadline.
  The buffered outcome is dequeued only after readiness wins, so a stop or deadline winner consumes nothing.
  The three read outcomes stay distinct: outer `none` is the caller's stop, `some none` is end of stream, and
  `some (some bytes)` is data; expiry reports `.error .deadline` and a closed slot `.error .closed`. The socket
  read underneath is not cancelled. `Hooks` and `Clock` are explicit because the race needs the runtime's
  registration bookkeeping and the caller's own clock; the carrier's `recv` owns the read size, so `recv?` takes
  no size argument. -/
  recv? : Runtime.Hooks → Runtime.Clock → α →
    Task.Task Unit → Option Std.Time.Millisecond.Offset →
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))
  /-- Release the carrier. Idempotent at the carrier's own implementation boundary. -/
  close : α → Task.EAsync LeanIn.Net.Error Unit
  /-- **The optional size-aware cancelable read.** `none` means the carrier cannot honor an explicit read size;
  a caller that wants one must refuse rather than silently using the unsized `recv?`. When present, the size is
  a maximum returned chunk: zero and values above 65,536 normalize to the cap, and any unreturned suffix stays
  buffered for the next read. The stop, deadline and result shapes are `recv?`'s. -/
  recvSized? : Option (Runtime.Hooks → Runtime.Clock → α → UInt64 →
    Task.Task Unit → Option Std.Time.Millisecond.Offset →
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))) := none

/-- **A connected byte stream**, parameterized by the carrier's own error type `ε` and its handle type `α`.
This is the connected-stream interface: a carrier implements `read`, `write`, `flush`, `close` and optionally
`finish?`; every operation reports on that carrier's own error channel rather than on one fixed channel.

`read` returns at most the requested number of bytes, or `none` at end of stream, so a caller loops. `write`
returns how many bytes the carrier accepted, which may be fewer than the buffer's length; a caller that must
send the whole buffer advances by that count and retries. A `write` error is terminal for the stream: the
accepted count of the failed call is unspecified (the TCP adapter accepts zero and reports all-or-error), and
the caller must abandon the stream rather than retry or flush it. `flush` pushes whatever the carrier holds; an
unbuffered carrier such as native TCP completes without native work. `close` releases the stream and reports a
refusal rather than reporting success for a stream that is still open.

The optional `finish?` field adds a write-side half-close: when present it is idempotent after success, orders
after already-accepted writes, completes on carrier acceptance rather than peer acknowledgement, leaves the
read side and the handle open, refuses after termination with its typed carrier error, and never closes the
carrier. `ConnectedStream.finish` reports `.unsupported` for a carrier that omits the field. `close` remains
the full release. -/
structure ConnectedStream (ε : Type) (α : Type) where
  /-- Read up to the given number of bytes, or `none` at end of stream. -/
  read : α → UInt64 → Task.EAsync ε (Option ByteArray)
  /-- Write a buffer, returning the number of bytes accepted. A short write leaves the rest to a later call; an
  error is terminal for the stream and must not be retried. -/
  write : α → ByteArray → Task.EAsync ε Nat
  /-- Push output the carrier holds. Unbuffered carriers complete without native work. -/
  flush : α → Task.EAsync ε Unit
  /-- Release the stream. A refusal is reported as a failure, not hidden as success. -/
  close : α → Task.EAsync ε Unit
  /-- `none` means the carrier offers no cancelable read: there is no field to call, so nothing is refused
  here — a caller-level wrapper over the record defines its own behavior for such a carrier (for example
  `BufReader` falls back to plain `read`). When present, the outcome shapes are `Transport.recv?`'s: outer
  `none` is the caller's stop, `some none` is end of stream, `some (some bytes)` is data, and expiry reports
  on the carrier's own error channel `ε` — a typed `.deadline` where the carrier's channel has one. -/
  recv? : Option (Runtime.Hooks → Runtime.Clock → α →
    Task.Task Unit → Option Std.Time.Millisecond.Offset →
    Task.EAsync ε (Option (Option ByteArray))) := none
  /-- **The optional delimiter-delimited cancelable read.** `none` means the carrier cannot honor a
  delimiter-delimited read: it has no put-back, so honoring one without dropping or double-buffering
  over-delivered bytes would need carrier-internal buffering like `recvSized?`'s suffix; a caller that
  requires one must refuse rather than silently looping unsized reads (`recvSized?`'s refusal rule). When
  present, the call reads bytes up to and including the first occurrence of the delimiter, never more than
  `maxLen`, and reports the shared `RecvUntilResult` outcomes: `found` carries the consumed slice ending with
  the delimiter, `capped` reports that `maxLen` bytes were scanned without a delimiter with every scanned
  byte restored ahead of the retained suffix, and `eof` carries the bytes collected before end of stream.
  The outer shape is `recv?`'s: outer `none` is the caller's stop with the scanned bytes restored, `some
  none` is end of stream with nothing collected, and `some (some r)` carries the result. Scanned-but-
  unreturned bytes stay in the carrier's own suffix, and a later read of either shape drains it first
  (`recvSized?`'s retention rule). A stop restores the scanned bytes, and expiry reports on `ε` like
  `recv?`'s. The delimiter and byte sequence are compared byte-exact. -/
  recvUntil? : Option (Runtime.Hooks → Runtime.Clock → α → ByteArray → UInt64 →
    Task.Task Unit → Option Std.Time.Millisecond.Offset →
    Task.EAsync ε (Option (Option RecvUntilResult))) := none
  /-- **The optional write-side half-close.** `none` means the carrier has no finish capability and
  `ConnectedStream.finish` reports `.unsupported`. When present, the operation submits or completes the
  carrier's write-side FIN after already-accepted writes in order, leaves the read side and the handle open,
  and completes when the carrier or engine accepts the shutdown rather than when the peer acknowledges it. It
  refuses after termination (reset, STOP_SENDING, close or idle timeout) with the carrier's own typed error on
  `ε`, and it is idempotent after success: repeating it performs no second carrier operation. It never calls
  `close` and never closes the carrier. -/
  finish? : Option (α → Task.EAsync ε Unit) := none

/-- **What a directional finish (write-side half-close) fails with.** `unsupported` is a seam without a
`finish?` field; `stream` preserves the carrier's own failure; `noProgress` is a carrier write that accepted no
bytes while draining; `closed` is a finish after close; `busy` is another writer operation already in flight.
-/
inductive FinishError (ε : Type) where
  /-- The carrier provides no finish capability (`ConnectedStream.finish? = none`). -/
  | unsupported
  /-- The carrier failed; the value is the carrier's own error, unchanged. -/
  | stream (error : ε)
  /-- A carrier write accepted no bytes from a submission that still has bytes to send. -/
  | noProgress
  /-- The stream has been closed; finish is refused. -/
  | closed
  /-- Another operation holds the stream; finish is refused without touching the carrier. -/
  | busy
deriving Repr

/-- **Typed seam-level finish (write-side half-close).** With no `finish?` field it reports `.unsupported`;
otherwise it calls the carrier's finish and maps a carrier failure to `.stream`, preserving the carrier's own
error unchanged. It never calls `close` and never closes the carrier. The helper holds no carrier state:
idempotence after success, ordering after accepted writes and read-side preservation are the carrier's
obligations, and `noProgress`, `closed` and `busy` are writer-level outcomes reported on the same typed
channel.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def ConnectedStream.finish {ε α : Type} (s : ConnectedStream ε α) (carrier : α) :
    Task.EAsync (FinishError ε) Unit :=
  match s.finish? with
  | none => throw .unsupported
  | some finish =>
      ⟨fun k ctx => (finish carrier).step (fun r ctx' => k (match r with
        | .ok v => .ok v
        | .error error => .error (.stream error)) ctx') ctx⟩

/-- **A parked computation's wake cell, and the shared route that can wake it from plain `IO`.**

`close` and `takeReady` are `IO` operations with no step context, so they cannot supply the delivering step's own
route the way `publish` and `take` do. What they can use is the runtime's shared route, which is a stable
function rather than a worker's own queue: the captured route enqueues an item on the inject, and the item's
action re-binds the waiter's context at the index it is fired with (`Task.Item.ofDeferred`). The same capture is
what `Runtime.Leaf.awaitSignal` does for an event resolved by another thread. -/
private structure SlotWaiter where
  /-- The cell this waiter parks on; a wake resolves it and transfers nothing. -/
  wake : Task.Join Unit
  /-- The waiting computation's shared route, for a wake issued by `close` or by `takeReady`. -/
  resumeShared : Task.Item → BaseIO Unit
  /-- The waiting computation's cancellation token, read when the readiness list is swept. A readiness waiter's
  token is the one its returned handle carries, so a wait cancelled by `Runtime.Leaf.race` is visible here. -/
  token : Task.Cancel

/-- **The slot's state**: at most one buffered outcome, the terminal bit, and the three waiter lists. -/
private structure SlotState where
  /-- The buffered read outcome, if the reader has published one. -/
  value : Option (Except Error (Option ByteArray)) := none
  /-- `close` has been requested. Later publication is refused; a buffered outcome is still takeable. -/
  closed : Bool := false
  /-- Publishers parked because the slot was occupied, newest first. -/
  space : List SlotWaiter := []
  /-- `recv?` callers parked for readiness — a buffered outcome or a close — newest first. A wake transfers
  nothing, so a readiness waiter never removes the buffered outcome. -/
  ready : List SlotWaiter := []
  /-- The length of `ready`, kept so a sweep can decide whether to walk without walking. -/
  readyLen : Nat := 0
  /-- The `ready` length at the previous sweep; the next walk is due when the list exceeds twice it. -/
  readyScanned : Nat := 0
  /-- Takers parked on the parking `take` because the slot was empty, newest first. -/
  data : List SlotWaiter := []

/-- **Resolve every taken waiter, outside the state lock.** The lists have already been cleared, so a resolution
here only delivers; running a continuation while holding the state lock would nest locks. `resolveFirst` because
a wake is a hint and a second wake for the same cell is not a defect. -/
private def wakeWaiters (push : Task.Item → BaseIO Unit) (ws : List SlotWaiter) : IO Unit :=
  for w in ws do Task.Join.resolveFirst w.wake push ()

/-- **The readiness waiters whose tokens are not yet set.** Polymorphic in the monad so it can run inside a
critical section without a lift at the call site. A cancelled readiness waiter is discovered the next time the
slot walks its list, because such a waiter holds no `Hooks` registration to retire. -/
private def liveReady {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    (ws : List SlotWaiter) : m (List SlotWaiter) :=
  ws.filterM fun w => do
    let gone ← liftM (w.token.isSet : BaseIO Bool)
    return !gone

/-- **The readiness list, with a walk taken only when it has earned one.** `liveReady` is the only thing that
discovers a cancelled readiness waiter, and it walks the whole list with a per-element `token.isSet` read; walking
on every registration would make a stalled read that absorbs `n` deadlines O(n²). Instead the list is walked only
when its length exceeds twice `readyScanned`, the length it had at the previous walk, so a walk of length L is
charged against at least L/2 registrations made since that previous walk and the total walk cost over any run
stays linear in the number of registrations. Between walks a cancelled waiter is left where it is, and that costs
nothing: its cell is already resolved and a resolution through `resolveFirst` is a no-op. A list that stops
growing is not walked again, and the next `publish` or `close` clears it. -/
private def sweepReady {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    (ws : List SlotWaiter) (len scanned : Nat) : m (Option (List SlotWaiter × Nat)) := do
  if len > 2 * scanned then
    let ws' ← liveReady ws
    return some (ws', ws'.length)
  else
    return none

/-- The slot state with a `sweepReady` over its readiness list, so a cancelled readiness registration is dropped
only when the list has grown enough to earn the walk. Polymorphic in the monad so it can run inside a critical
section without a lift at the call site. -/
private def pruneReady {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] (st : SlotState) : m SlotState := do
  let swept ← sweepReady st.ready st.readyLen st.readyScanned
  return match swept with
    | some (ws, len) => { st with ready := ws, readyLen := len, readyScanned := len }
    | none           => st

/-- **A capacity-one read slot.** One reader publishes a completed read's outcome; one caller at a time waits for
readiness — optionally racing that non-consuming wait against a stop and a deadline — and then takes the outcome.
The state is private and reachable only through the operations below. -/
structure ReadSlot where
  private mk ::
  private state : Std.Mutex SlotState

/-- The result of `take`'s first critical section: an outcome it settled. `none` at the call site means the slot
was empty and the second, parking check is due. -/
private inductive TakeStep where
  | taken (value : Except Error (Option ByteArray)) (space : List SlotWaiter)
  | closed

/-- The result of `publish`'s first critical section: an outcome it settled, with the takers and readiness
waiters woken by storing it. `none` at the call site means the slot was occupied and the second, parking check is
due. -/
private inductive PublishStep where
  | stored (data ready : List SlotWaiter)
  | closed

/-- The result of the second critical section: the outcome it settled, or the registration that must park. -/
private inductive Parked (α : Type) where
  | ready (result : α)
  | waiting

/-- The result of `takeReady`'s one critical section: the outcome it removed together with the publishers it
must wake, the closed slot, or the empty open slot that the single-consumer rule forbids. -/
private inductive ReadyStep where
  | taken (value : Except Error (Option ByteArray)) (space : List SlotWaiter)
  | closed
  | empty

/-- **Take an outcome, parking while the slot is empty.** The parking take, for a caller that does not cancel it:
freeing the slot wakes the parked publisher as a hint, and the publisher re-checks and stores only into an empty
slot.

The buffered outcome is removed in this computation's own step, but that step is not atomic with a `Task.cancel`
arriving from another carrier: a cancellation can win after the step began and before its completion is
committed, which would strand the removed outcome and could make the step's completion a second `Join.resolve`.
So `take` must not be raced against a stop or a deadline; the cancelable read races the non-consuming readiness
wait instead and dequeues with `takeReady` only after readiness has won. -/
private partial def takeStep (slot : ReadSlot)
    (k : Except Error (Option ByteArray) → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  let ready : Option TakeStep ← slot.state.atomically do
    let st ← get
    match st.value with
    | some v =>
      set { st with value := none, space := [] }
      return some (.taken v st.space)
    | none =>
      if st.closed then return some .closed else return none
  match ready with
  | some (.taken v ws) => wakeWaiters ctx.resume ws; k v ctx
  | some .closed       => k (.error .closed) ctx
  | none               =>
    -- The cell is made before the lock, so no lock is held while another is taken.
    let j : Task.Join Unit ← Task.Join.new
    let parked : Parked TakeStep ← slot.state.atomically do
      let st ← get
      match st.value with
      | some v =>
        set { st with value := none, space := [] }
        return .ready (.taken v st.space)
      | none =>
        if st.closed then return .ready .closed
        else
          set { st with data := ⟨j, ctx.resumeShared, ctx.cancel⟩ :: st.data }
          return .waiting
    match parked with
    | .ready (.taken v ws) => wakeWaiters ctx.resume ws; k v ctx
    | .ready .closed       => k (.error .closed) ctx
    | .waiting             => Task.Join.onReady j ctx (fun () ctx' => takeStep slot k ctx')

/-- **Publish a completed read's outcome, parking while the slot is occupied.** The value is stored only into an
empty slot, so a publisher never overwrites an outcome a take has not yet removed; storing wakes the parked
takers and every readiness waiter, each through `Join.resolveFirst`, so a wake that loses to a cancellation is
ignored rather than a defect. A closed slot refuses the publication with `.error .closed`. -/
private partial def publishStep (slot : ReadSlot) (outcome : Except Error (Option ByteArray))
    (k : Except Error Unit → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  let ready : Option PublishStep ← slot.state.atomically do
    let st ← get
    if st.closed then return some .closed
    else if st.value.isNone then
      set { st with value := some outcome, data := [], ready := [], readyLen := 0, readyScanned := 0 }
      return some (.stored st.data st.ready)
    else return none
  match ready with
  | some .closed          => k (.error .closed) ctx
  | some (.stored ws rws) =>
      wakeWaiters ctx.resume ws
      wakeWaiters ctx.resume rws
      k (.ok ()) ctx
  | none                  =>
    let j : Task.Join Unit ← Task.Join.new
    let parked : Parked PublishStep ← slot.state.atomically do
      let st ← get
      if st.closed then return .ready .closed
      else if st.value.isNone then
        set { st with value := some outcome, data := [], ready := [], readyLen := 0, readyScanned := 0 }
        return .ready (.stored st.data st.ready)
      else
        set { st with space := ⟨j, ctx.resumeShared, ctx.cancel⟩ :: st.space }
        return .waiting
    match parked with
    | .ready .closed         => k (.error .closed) ctx
    | .ready (.stored ws rws) =>
        wakeWaiters ctx.resume ws
        wakeWaiters ctx.resume rws
        k (.ok ()) ctx
    | .waiting               => Task.Join.onReady j ctx (fun () ctx' => publishStep slot outcome k ctx')

/-- **Register a readiness waiter and return its handle.** The returned `Task.Task Unit` is backed directly by its
own `Join` cell, not by a spawned completion, so the writers of that cell — `publish`, `close` and
`Runtime.Leaf.race`'s cancellation — all resolve it through `Join.resolveFirst`: the first writer wins and no
completion can second-resolve.

The registration happens under the slot's lock, and a publisher clears this list while holding the same lock, so
either a value is already present here and the handle is resolved at construction, or the publication that
follows sees this waiter and wakes it. Readiness is non-consuming: the handle reports that a value is buffered or
the slot is closed, and nothing has been removed yet.

A waiter whose wait was cancelled is retired by the bounded sweep this registration performs before appending:
when the list exceeds twice its last-scanned length it is walked and every waiter whose token — the token this
handle carries — is set is dropped, so repeated deadlines against a stalled read cannot grow the list without
bound. Resolving a cancelled waiter's cell while it is still listed is a no-op anyway, because `resolveFirst`
ignores an already-resolved cell. -/
private def ReadSlot.waitReady (slot : ReadSlot) (resumeShared : Task.Item → BaseIO Unit) :
    IO (Task.Task Unit) := do
  let cell : Task.Join Unit ← Task.Join.new
  let token ← Task.Cancel.new
  let parked : Bool ← slot.state.atomically do
    let st ← pruneReady (← get)
    if st.value.isSome || st.closed then
      set st
      return false
    else
      set { st with ready := ⟨cell, resumeShared, token⟩ :: st.ready, readyLen := st.readyLen + 1 }
      return true
  unless parked do Task.Join.resolveFirst cell resumeShared ()
  return ⟨cell, token⟩

/-- **Remove the buffered outcome, if readiness has said one is there.** Atomic and non-parking: one critical
section and no cell, so nothing can interleave with the dequeue. It is called only after a readiness wait has won,
in the caller's own step. Freeing the slot wakes any parked publisher with that waiter's captured shared route,
because this operation has no step context.

A closed slot still reports a buffered outcome before `.error .closed`. Readiness winning with an empty, open slot
means a second consumer took the outcome — the state the module's single-consumer rule forbids — so it is a loud
`.io` error rather than a silent end of stream. -/
private def ReadSlot.takeReady (slot : ReadSlot) : IO (Except Error (Option ByteArray)) := do
  let step : ReadyStep ← slot.state.atomically do
    let st ← get
    match st.value with
    | some v =>
      set { st with value := none, space := [] }
      return .taken v st.space
    | none => return if st.closed then .closed else .empty
  match step with
  | .taken v ws =>
    for w in ws do Task.Join.resolveFirst w.wake w.resumeShared ()
    return v
  | .closed => return .error .closed
  | .empty =>
    return .error (.io
      ("ReadSlot.takeReady: readiness won with an empty open slot; " ++
       "a slot has one consumer, which takes in one style"))

/-- **An `IO` action that also reads the running step's context.** `Async.ofIO` drops the context, and the
readiness registration needs the step's shared route, so the context is threaded through instead. -/
private def withCtx {α : Type} (f : Task.Ctx → IO α) : Task.Async α :=
  ⟨fun k ctx => do
    let v ← f ctx
    k v ctx⟩

/-- A slot with no outcome and nothing parked.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def ReadSlot.new : IO ReadSlot := return ⟨← Std.Mutex.new ({} : SlotState)⟩

/-- **The number of readiness registrations currently retained.** Diagnostic for the slot's runtime contract:
it lets a control assert that repeated cancelled waits do not grow the readiness list without bound. It is not
part of the carrier interface.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def ReadSlot.readyCount (slot : ReadSlot) : IO Nat :=
  slot.state.atomically do return (← get).readyLen

/-- Take the slot's one buffered outcome, parking while it is empty. A buffered `.error` is reported as that
error rather than as a value. The caller must not cancel this computation from another carrier: use the
cancelable `recv?`, which races the non-consuming readiness wait and dequeues only after it wins. Private
because `recv?` is the only safe consumer; the public surface is `new`, `publish`, `close`, `recv?`. -/
private def ReadSlot.take (slot : ReadSlot) : Task.EAsync Error (Option ByteArray) :=
  ⟨fun k ctx => takeStep slot k ctx⟩

/-- Publish a completed read's outcome into the slot, parking while it is occupied. A closed slot refuses the
publication.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def ReadSlot.publish (slot : ReadSlot) (outcome : Except Error (Option ByteArray)) :
    Task.EAsync Error Unit :=
  ⟨fun k ctx => publishStep slot outcome k ctx⟩

/-- **Close the slot.** Idempotent. Every parked publisher, readiness waiter and taker is woken, later
publication is refused, and an already-buffered outcome stays in the slot so a take still reports it before the
closed result. A wake uses each waiter's captured shared route, because this operation is plain `IO` and has no
step context.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def ReadSlot.close (slot : ReadSlot) : IO Unit := do
  let (space, data, ready) ← slot.state.atomically do
    let st ← get
    if st.closed then return (([], [], []) : List SlotWaiter × List SlotWaiter × List SlotWaiter)
    else
      set { st with closed := true, space := [], data := [], ready := [], readyLen := 0, readyScanned := 0 }
      return (st.space, st.data, st.ready)
  for w in space do Task.Join.resolveFirst w.wake w.resumeShared ()
  for w in data do Task.Join.resolveFirst w.wake w.resumeShared ()
  for w in ready do Task.Join.resolveFirst w.wake w.resumeShared ()

/-- **A cancelable read over the slot**, the shape a concrete transport's `recv?` field delegates to.

It builds the caller's **readiness handle** with `waitReady` — a `Task.Task Unit` backed directly by its own
`Join` cell and registered in the slot's readiness list under the slot's lock; if a value is already buffered or
the slot is closed, the handle is resolved at construction — and races it against two watchers with `Runtime.Leaf.race`
(the `race` in `LeanIn/Runtime/Leaf.lean`): one that awaits the caller's `stop` handle, and — only when a
deadline is given — one that sleeps on the injected clock. It never spawns or races a slot take, and the reader
task is not in the race either.

`waitReady`, `publish` and `close` all resolve the readiness cell through `Join.resolveFirst`, and the race's own
cancellation resolves it the same way, so the first writer wins and no completion can second-resolve. A
cancelled readiness wait consumes nothing, so a stop or deadline winner leaves a published outcome in the slot
for the next caller. Its registration is dropped by a later `waitReady`'s bounded sweep, or by a `publish` or
`close` that clears the list, so a caller retrying under repeated deadlines against a stalled read does not
accumulate registrations.

When readiness (index 0) wins, the dequeue happens *after* the race returned, in this same step, through the
atomic non-parking `takeReady`; the race's cancellation therefore cannot interleave with a removal. A stop winner
reports `.ok none`; end of stream `.ok (some none)`; data `.ok (some (some bytes))`; expiry
`.error .deadline`; a closed slot `.error .closed`. The carrier's own `recv` owns the read size, so this helper
takes no size bound. Each call allocates two watcher tasks and two Join cells; that cost is on the read path and
is to be measured before it is optimized.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def ReadSlot.recv? (slot : ReadSlot) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync Error (Option (Option ByteArray)) := do
  let hReady : Task.Task Unit ←
    Task.EAsync.ofAsync (withCtx fun ctx => slot.waitReady ctx.resumeShared)
  let stopTask : Task.Async Unit := do
    let _ ← Task.Async.await stop
    pure ()
  let hStop : Task.Task Unit ← Task.EAsync.ofAsync (Task.Async.spawn stopTask)
  let others : List (Task.Task Unit) ←
    match deadline with
    | none => pure [hStop]
    | some d =>
      let expiry : Task.Async Unit := do
        let _ ← clock.sleep d
        pure ()
      let hExpiry : Task.Task Unit ← Task.EAsync.ofAsync (Task.Async.spawn expiry)
      pure [hStop, hExpiry]
  -- Index 0 is readiness, 1 the stop watcher, 2 the deadline watcher when there is one. The loser value is
  -- irrelevant: a losing watcher's own result is discarded, and its cell is resolved through `resolveFirst`.
  let (winner, _) ← Task.EAsync.ofAsync (Runtime.Leaf.race hooks () hReady others)
  if winner = 0 then
    -- Readiness won: dequeue in this same step, after the race returned, so no cancellation can reach it. A
    -- `.closed` or invariant `.io` failure from `takeReady` short-circuits the read here.
    let buffered ← Task.Async.ofIO (ReadSlot.takeReady slot)
    return some buffered
  else if winner = 1 then return none
  else throw .deadline

end LeanIn.Net

end

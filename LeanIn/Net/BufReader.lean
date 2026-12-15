module

public import LeanIn.Net.Transport

public section
/-!
# A buffered reader over a connected stream

`ConnectedStream.read` returns at most the number of bytes it was asked for, so a caller that needs a fixed
number of bytes has to loop over short reads itself. `BufReader` moves that loop into the library: a read of `n`
bytes issues underlying reads until `n` bytes have arrived or the stream reports end of stream, and bytes the
stream delivered beyond the caller's request are kept for the next read instead of being discarded.

The retained suffix is one `ByteArray` per reader. It is consumed before any new underlying read, so the bytes a
caller receives are the stream's bytes in order regardless of how they were divided into reads. A reader is for
one consumer: the suffix cell is an ordinary `IO.Ref` and concurrent reads of the same `BufReader` are not
synchronized.

`none` means the stream ended with no bytes left to return, including no retained suffix. A read that reaches
end of stream after collecting some bytes returns those bytes rather than reporting `none`.

A carrier that answers a positive-size read with an empty `some` chunk makes no progress. Rather than spin on
it, the reader stops there with the bytes it has collected, reporting `none` if it has none. The
connected-stream contract calls for `none` at end of stream, so this describes only a carrier that violates its
own contract.
-/

namespace LeanIn.Net

/-- **A reader over a connected stream that returns what the caller asked for.** It reads the requested bytes
across however many short underlying reads the stream produces, and keeps bytes delivered past the request in
`unread` for the next read. -/
structure BufReader (ε : Type) (α : Type) where
  /-- The stream this reader draws bytes from. -/
  stream : ConnectedStream ε α
  /-- The carrier `stream` reads from. -/
  carrier : α
  /-- The one retained suffix: bytes the underlying stream delivered past a caller's request. -/
  unread : IO.Ref ByteArray

namespace BufReader

/-- The fewest bytes requested from the underlying stream in one refill. A small caller request still reads
ahead, so the bytes past that request are retained for the next read instead of costing another native read. -/
private def readAheadBytes : Nat := 4096

/-- An action without an error channel lifted into the reader's failure channel. Its result cannot fail, so
nothing is added to `ε`. -/
private def liftBase {ε α : Type} (act : BaseIO α) : Task.EAsync ε α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act))

/-- Start a reader over `stream` at `carrier`, with no retained bytes. -/
def create (stream : ConnectedStream ε α) (carrier : α) : BaseIO (BufReader ε α) := do
  let unread ← IO.mkRef ByteArray.empty
  return { stream, carrier, unread }

/-- Consume up to `count` bytes of the retained suffix, returning them and keeping the rest. This is the only
path that takes bytes out of `unread`; a refill is the only path that puts bytes back. -/
private def takeUnread (r : BufReader ε α) (count : Nat) : BaseIO ByteArray := do
  let suffix ← r.unread.get
  let n := min count suffix.size
  r.unread.set (suffix.extract n suffix.size)
  return suffix.extract 0 n

/-- Read `request` bytes into `acc`, looping over the underlying stream while it returns short reads. A
completed request returns exactly those bytes; end of stream returns the bytes collected so far, or `none` when
none were collected. A filled request is returned even when the stream has more bytes available; the remainder
was put in `unread` for the next call. -/
private def fill {ε α : Type} (r : BufReader ε α) (request : Nat) (acc : ByteArray) :
    Task.EAsync ε (Option ByteArray) := do
  let taken ← liftBase (takeUnread r (request - acc.size))
  let filled := acc ++ taken
  if _hfull : request ≤ filled.size then
    return some filled
  else
    let ask : UInt64 := (max (request - filled.size) readAheadBytes).toUInt64
    match ← r.stream.read r.carrier ask with
    | none => return (if filled.isEmpty then none else some filled)
    | some chunk =>
        if _hzero : chunk.size = 0 then
          return (if filled.isEmpty then none else some filled)
        else
          let room := request - filled.size
          let n := min room chunk.size
          let consumed := chunk.extract 0 n
          liftBase (r.unread.set (chunk.extract n chunk.size))
          let next := filled ++ consumed
          if _hnext : request ≤ next.size then
            return some next
          else
            fill r request next
termination_by request - acc.size
decreasing_by
  have hfilled : filled.size < request := Nat.lt_of_not_le _hfull
  have hacc : acc.size < request := by
    have hle : acc.size ≤ filled.size := by
      have hsz : filled.size = acc.size + taken.size := ByteArray.size_append
      omega
    omega
  have hn : 0 < n := by
    have hroom : 0 < room := Nat.sub_pos_of_lt hfilled
    have hpos : 0 < chunk.size := Nat.pos_of_ne_zero _hzero
    exact Nat.lt_min.mpr ⟨hroom, hpos⟩
  have hcons : consumed.size = n := by
    rw [ByteArray.size_extract]
    have hle : n ≤ chunk.size := Nat.min_le_right room chunk.size
    rw [Nat.min_eq_left hle, Nat.sub_zero]
  have hlt : acc.size < next.size := by
    have hle : acc.size ≤ filled.size := by
      have hsz : filled.size = acc.size + taken.size := ByteArray.size_append
      omega
    have hsz : next.size = filled.size + consumed.size := ByteArray.size_append
    have _hc : 0 < consumed.size := by omega
    omega
  exact Nat.sub_lt_sub_left hacc hlt

/-- Read up to `size` bytes. Fewer bytes are returned only when the stream ends first, and `none` only when it
ends with nothing left to return. Bytes the stream delivered past `size` remain available to the next read. -/
def read (r : BufReader ε α) (size : UInt64) : Task.EAsync ε (Option ByteArray) :=
  match size.toNat with
  | 0 => pure (some ByteArray.empty)
  | n + 1 => fill r (n + 1) ByteArray.empty

/-- Put collected bytes back ahead of the retained suffix, so a stopped or failed request leaves the suffix
intact for the next read. -/
private def restore {ε α : Type} (r : BufReader ε α) (bytes : ByteArray) : BaseIO Unit := do
  let rest ← r.unread.get
  r.unread.set (bytes ++ rest)

/-- The `fill` loop over the carrier's cancelable read: every refill is one bounded wait through `recv?`
carrying the caller's stop and deadline, while suffix handling, end-of-stream and zero-chunk stop rules are
`fill`'s. Collected bytes are restored to the suffix when the field reports the caller's stop or fails. -/
private def fill? {ε α : Type} (r : BufReader ε α)
    (recv? : Runtime.Hooks → Runtime.Clock → α → Task.Task Unit →
      Option Std.Time.Millisecond.Offset → Task.EAsync ε (Option (Option ByteArray)))
    (hooks : Runtime.Hooks) (clock : Runtime.Clock) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) (request : Nat) (acc : ByteArray) :
    Task.EAsync ε (Option (Option ByteArray)) := do
  let taken ← liftBase (takeUnread r (request - acc.size))
  let filled := acc ++ taken
  if _hfull : request ≤ filled.size then
    return some (some filled)
  else
    let step ← try
        recv? hooks clock r.carrier stop deadline
      catch e => do
        liftBase (restore r filled)
        throw e
    match step with
    | none => do
        liftBase (restore r filled)
        return none
    | some none =>
        return (if filled.isEmpty then some none else some (some filled))
    | some (some chunk) =>
        if _hzero : chunk.size = 0 then
          return (if filled.isEmpty then some none else some (some filled))
        else
          let room := request - filled.size
          let n := min room chunk.size
          let consumed := chunk.extract 0 n
          liftBase (r.unread.set (chunk.extract n chunk.size))
          let next := filled ++ consumed
          if _hnext : request ≤ next.size then
            return some (some next)
          else
            fill? r recv? hooks clock stop deadline request next
termination_by request - acc.size
decreasing_by
  have hfilled : filled.size < request := Nat.lt_of_not_le _hfull
  have hacc : acc.size < request := by
    have hle : acc.size ≤ filled.size := by
      have hsz : filled.size = acc.size + taken.size := ByteArray.size_append
      omega
    omega
  have hn : 0 < n := by
    have hroom : 0 < room := Nat.sub_pos_of_lt hfilled
    have hpos : 0 < chunk.size := Nat.pos_of_ne_zero _hzero
    exact Nat.lt_min.mpr ⟨hroom, hpos⟩
  have hcons : consumed.size = n := by
    rw [ByteArray.size_extract]
    have hle : n ≤ chunk.size := Nat.min_le_right room chunk.size
    rw [Nat.min_eq_left hle, Nat.sub_zero]
  have hlt : acc.size < next.size := by
    have hle : acc.size ≤ filled.size := by
      have hsz : filled.size = acc.size + taken.size := ByteArray.size_append
      omega
    have hsz : next.size = filled.size + consumed.size := ByteArray.size_append
    have _hc : 0 < consumed.size := by omega
    omega
  exact Nat.sub_lt_sub_left hacc hlt

/-- **A cancelable buffered read**: `read` over the carrier's optional `ConnectedStream.recv?` field.

When the field is present, the retained suffix serves the request first — bytes available come back
immediately with no carrier wait, so no stop or deadline is observed when the suffix alone suffices — and
each refill is one bounded wait through the field carrying the caller's `hooks`, `clock`, `stop` and
`deadline`. The field's outcome shape is preserved: outer `none` is the caller's stop, `some none` is end of
stream, `some (some bytes)` is data, and a carrier failure is thrown on `ε`. A stop or failure restores bytes
already collected for the request to the suffix, so the next read returns them. Suffix retention and the
end-of-stream and zero-chunk stop rules are `fill`'s.

When the carrier does not offer `recv?` (`none`), the request falls back to the plain `read` path
unconditionally: it serves the request regardless of whether a stop or deadline was supplied, and there is no
refusal branch. On such a carrier the stop and deadline are not observed until the underlying plain read
completes; outer `none` from a stop and a deadline failure are outcomes only a carrier offering the field
reports. The fallback returns `some` of whatever `read` returns (`some none` at end of stream with nothing
left, `some (some bytes)` for data, or the plain read's failure). -/
def read? (r : BufReader ε α) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) (size : UInt64) :
    Task.EAsync ε (Option (Option ByteArray)) :=
  match ConnectedStream.recv? r.stream with
  | none => do
      match ← r.read size with
      | none => return some none
      | some bytes => return some (some bytes)
  | some recv? =>
      match size.toNat with
      | 0 => pure (some (some ByteArray.empty))
      | n + 1 => fill? r recv? hooks clock stop deadline (n + 1) ByteArray.empty

end BufReader

end LeanIn.Net

end

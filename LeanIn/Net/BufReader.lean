module

public import LeanIn.Net.Transport
import LeanIn.Runtime.Net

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

A reader over a carrier whose write side was finished by `BufferedWriter.finish` stays readable: finish is a
write-side half-close that leaves the carrier handle open and never calls `close`, so the retained suffix and
later reads behave unchanged until the carrier is closed.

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

/-- An action without an error channel lifted into the reader's failure channel. Its result cannot fail, so
nothing is added to `ε`. -/
private def liftBase {ε α : Type} (act : BaseIO α) : Task.EAsync ε α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act))

/-- Start a reader over `stream` at `carrier`, with no retained bytes.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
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
  LeanIn.Runtime.fillCore
    (read := fun ask => r.stream.read r.carrier ask)
    (takeUnread := fun count => liftBase (takeUnread r count))
    (putBack := fun chunk => liftBase (r.unread.set chunk))
    request acc

/-- Read up to `size` bytes. Fewer bytes are returned only when the stream ends first, and `none` only when it
ends with nothing left to return. Bytes the stream delivered past `size` remain available to the next read.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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
left, `some (some bytes)` for data, or the plain read's failure).
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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

/-- The bounded scanner shared by `recvUntil` and `recvUntil?`. `refill room` supplies the next underlying
chunk, or a `β` halt (the caller's stop), or end of stream. Bytes are consumed from `unread` in windows of
`min (maxLen - acc.size) suffix.size`; a suffix beyond the cap window stays in `unread`. After each window the
search restarts at `acc.size - (delim.size - 1)` clamped at 0, so a delimiter straddling a fill boundary is found
without KMP. On `found` the bytes after the delimiter are put back ahead of the retained suffix; on `capped` all
scanned bytes are restored ahead of the retained suffix; on `eof` the collected bytes are returned without
restoration, and a stop or failure restores all scanned bytes. -/
private def scanUntil {ε α β : Type} (r : BufReader ε α) (delim : ByteArray) (maxLen : Nat)
    (refill : Nat → Task.EAsync ε (Except β (Option ByteArray)))
    (acc : ByteArray) : Task.EAsync ε (Except β RecvUntilResult) := do
  let room := maxLen - acc.size
  if hroom : room = 0 then
    liftBase (restore r acc)
    return .ok .capped
  else
    let suffix ← liftBase r.unread.get
    if hsuf : suffix.size = 0 then
      let outcome ← try
          refill room
        catch e => do
          liftBase (restore r acc)
          throw e
      match outcome with
      | .error b => do
          liftBase (restore r acc)
          return .error b
      | .ok none => return .ok (.eof acc)
      | .ok (some chunk) =>
          if hchunk : chunk.size = 0 then
            return .ok (.eof acc)
          else
            let n := min room chunk.size
            let consumed := chunk.extract 0 n
            let leftover := chunk.extract n chunk.size
            liftBase (r.unread.set leftover)
            let start := acc.size - (delim.size - 1)
            match findDelimiter delim (acc ++ consumed) start with
            | some e => do
                liftBase (restore r ((acc ++ consumed).extract e (acc ++ consumed).size))
                return .ok (.found ((acc ++ consumed).extract 0 e))
            | none =>
                if hnext : (acc ++ consumed).size < maxLen then
                  have hpos : 0 < n := by
                    have hroompos : 0 < room := Nat.pos_of_ne_zero hroom
                    have hsrcpos : 0 < chunk.size := Nat.pos_of_ne_zero hchunk
                    exact Nat.lt_min.mpr ⟨hroompos, hsrcpos⟩
                  have hcons : consumed.size = n := by
                    rw [ByteArray.size_extract]
                    have hle : n ≤ chunk.size := Nat.min_le_right room chunk.size
                    rw [Nat.min_eq_left hle, Nat.sub_zero]
                  have hnextgt : acc.size < (acc ++ consumed).size := by
                    have hsz : (acc ++ consumed).size = acc.size + consumed.size := ByteArray.size_append
                    omega
                  have hdecr : maxLen - (acc ++ consumed).size < maxLen - acc.size := by omega
                  scanUntil r delim maxLen refill (acc ++ consumed)
                else do
                  liftBase (restore r (acc ++ consumed))
                  return .ok .capped
    else
      let n := min room suffix.size
      let consumed := suffix.extract 0 n
      liftBase (r.unread.set (suffix.extract n suffix.size))
      let start := acc.size - (delim.size - 1)
      match findDelimiter delim (acc ++ consumed) start with
      | some e => do
          liftBase (restore r ((acc ++ consumed).extract e (acc ++ consumed).size))
          return .ok (.found ((acc ++ consumed).extract 0 e))
      | none =>
          if hnext : (acc ++ consumed).size < maxLen then
            have hpos : 0 < n := by
              have hroompos : 0 < room := Nat.pos_of_ne_zero hroom
              have hsrcpos : 0 < suffix.size := Nat.pos_of_ne_zero hsuf
              exact Nat.lt_min.mpr ⟨hroompos, hsrcpos⟩
            have hcons : consumed.size = n := by
              rw [ByteArray.size_extract]
              have hle : n ≤ suffix.size := Nat.min_le_right room suffix.size
              rw [Nat.min_eq_left hle, Nat.sub_zero]
            have hnextgt : acc.size < (acc ++ consumed).size := by
              have hsz : (acc ++ consumed).size = acc.size + consumed.size := ByteArray.size_append
              omega
            have hdecr : maxLen - (acc ++ consumed).size < maxLen - acc.size := by omega
            scanUntil r delim maxLen refill (acc ++ consumed)
          else do
            liftBase (restore r (acc ++ consumed))
            return .ok .capped
termination_by maxLen - acc.size
decreasing_by
  all_goals exact hdecr

/-- Render the optional result shape: an end of stream with nothing collected is `some none`, and every other
result is `some (some r)`. -/
private def recvUntilOption (res : RecvUntilResult) : Option (Option RecvUntilResult) :=
  match res with
  | .eof bytes => if bytes.isEmpty then some none else some (some (.eof bytes))
  | other => some (some other)

/-- **A delimiter-delimited buffered read**: read until `delim` appears inclusively, returning the consumed slice
including the delimiter, bounded by `maxLen` bytes including the delimiter. A completed hit returns `found` and
retains the over-delivered bytes after the delimiter ahead of the existing suffix. Reaching `maxLen` without a
delimiter returns `capped` after restoring every scanned byte ahead of the retained suffix, so a retry with a
larger `maxLen` continues from the original position and returns the complete span. End of stream returns `eof`
with the collected bytes, which are not restored.

The scan consumes the retained suffix first in bounded windows and refills through the stream's plain `read`
with the reader's read-ahead (a floor of 4096, `max room 4096`), so `maxLen` bounds the returned slice rather
than the underlying read size. A delimiter whose bytes straddle fill boundaries is found by rescanning the
bounded tail after each fill. An empty delimiter returns `found` with no bytes before any read; `maxLen = 0` with
a nonempty delimiter returns `capped` immediately without moving bytes; a delimiter longer than `maxLen` can
never fit, so a call with it never reports an error: it caps at `maxLen`, or reports `eof` if the stream ends
first. The scan compares bytes directly, with no string or UTF-8 coercion.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvUntil (r : BufReader ε α) (delim : ByteArray) (maxLen : Nat) :
    Task.EAsync ε RecvUntilResult := do
  if delim.size == 0 then
    return .found ByteArray.empty
  else if maxLen == 0 then
    return .capped
  else
    let result ← scanUntil (β := Empty) r delim maxLen
      (fun room => do
        let ask : UInt64 := (max room 4096).toUInt64
        match ← r.stream.read r.carrier ask with
        | none => return (.ok none : Except Empty (Option ByteArray))
        | some chunk => return (.ok (some chunk) : Except Empty (Option ByteArray)))
      ByteArray.empty
    match result with
    | .ok res => return res
    | .error e => nomatch e

/-- **A cancelable delimiter-delimited read**: `recvUntil` over the carrier's optional `ConnectedStream.recv?`
field, with the established three-outcome outer shape. When the field is present, the retained suffix serves the
scan first and each refill is one bounded wait through the field carrying the caller's `hooks`, `clock`, `stop`
and `deadline`; outer `none` is the caller's stop, with every scanned byte restored ahead of the retained
suffix, `some none` is end of stream with nothing collected, and `some (some r)` is the result. On `found` the
bytes after the delimiter are retained; on `capped` all scanned bytes are restored; on `eof` the collected bytes
are returned without restoration. A failed field call restores the scanned bytes and throws on `ε`.

When the carrier does not offer `recv?` (`none`), the read falls back to the plain `recvUntil` path
unconditionally, with no refusal branch: stop and deadline are not observed until the plain read completes. An
empty delimiter returns `found` immediately before any read; `maxLen = 0` with a nonempty delimiter returns
`capped` immediately.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvUntil? (r : BufReader ε α) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset)
    (delim : ByteArray) (maxLen : Nat) :
    Task.EAsync ε (Option (Option RecvUntilResult)) := do
  if delim.size == 0 then
    return some (some (.found ByteArray.empty))
  else if maxLen == 0 then
    return some (some .capped)
  else
    match ConnectedStream.recv? r.stream with
    | none => do
        let res ← r.recvUntil delim maxLen
        return recvUntilOption res
    | some recv? => do
        let result ← scanUntil (β := Unit) r delim maxLen
          (fun _room => do
            match ← recv? hooks clock r.carrier stop deadline with
            | none => return (.error () : Except Unit (Option ByteArray))
            | some none => return (.ok none : Except Unit (Option ByteArray))
            | some (some chunk) => return (.ok (some chunk) : Except Unit (Option ByteArray)))
          ByteArray.empty
        match result with
        | .error () => return none
        | .ok res => return recvUntilOption res

/-- Strip the line break from a `recvUntil` hit on the `\n` delimiter: drop the single trailing `\n`, then
drop at most one `\r` immediately preceding it (`\r\r\n` leaves one `\r`). A bare `\r` — one not followed by
`\n`, mid-line or at end of stream — is never stripped. -/
private def stripLineBreak (bytes : ByteArray) : ByteArray :=
  if bytes.size == 0 then
    bytes
  else if bytes.get! (bytes.size - 1) == 0x0A then
    let body := bytes.size - 1
    if body > 0 && bytes.get! (body - 1) == 0x0D then
      bytes.extract 0 (body - 1)
    else
      bytes.extract 0 body
  else
    bytes

/-- The line payload reading of `RecvUntilResult`: `found` carries the stripped line, `eof` carries the bytes
as-is (no `\n` to strip, so no `\r` stripped), and `capped` stays `capped`. -/
private def stripLineResult (res : RecvUntilResult) : RecvUntilResult :=
  match res with
  | .found bytes => .found (stripLineBreak bytes)
  | .eof bytes => .eof bytes
  | .capped => .capped

/-- **A line read**: `recvUntil` with the single-byte `\n` (`0x0A`) delimiter and the caller's `maxLen`. The
result reuses `RecvUntilResult`, with the payload reading for a line: `found` carries the line with the single
trailing `\n` dropped and at most one `\r` immediately preceding it dropped (`\r\r\n` leaves one `\r`); a bare
`\r` — mid-line or at end of stream — is never stripped; `eof` carries the bytes collected before end of stream
as-is; and `capped` is visible, with every scanned byte restored, so a partial line never masquerades as a
line. `maxLen` still bounds the underlying scan including the `\n`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def readLine (r : BufReader ε α) (maxLen : Nat) :
    Task.EAsync ε RecvUntilResult := do
  let res ← r.recvUntil (ByteArray.mk #[0x0A]) maxLen
  return stripLineResult res

/-- **A cancelable line read**: `readLine` over `recvUntil?`, passing the caller's `hooks`, `clock`, `stop`
and `deadline` through unchanged. The outer shape is `recvUntil?`'s: outer `none` is the caller's stop (all
scanned bytes restored), `some none` is end of stream with nothing collected, and `some (some r)` is the
result with the line payload reading — `found` carries the stripped line, `eof` carries the bytes as-is, and
`capped` stays `capped` (visible and restored). When the carrier has no `recv?`, the fallback rule is
`recvUntil?`'s.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def readLine? (r : BufReader ε α) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) (maxLen : Nat) :
    Task.EAsync ε (Option (Option RecvUntilResult)) := do
  match ← r.recvUntil? hooks clock stop deadline (ByteArray.mk #[0x0A]) maxLen with
  | none => return none
  | some none => return some none
  | some (some res) => return some (some (stripLineResult res))

end BufReader

end LeanIn.Net

end

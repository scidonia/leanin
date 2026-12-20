module

public import LeanIn.Net.Pipe
public import LeanIn.Net.BufReader
import LeanIn.Runtime.Net

public section
/-!
# The self-stdio line protocol

The process's own standard streams, adopted through `Runtime.selfStdout`/`Runtime.selfStdin`, driven as a
line protocol over the shared `ConnectedStream` dictionary (`Pipe.connectedStream`) and the buffered line read
(`BufReader.readLine`). Because that dictionary is `Pipe.connectedStream`, its optional write-side finish (`ConnectedStream.finish?`/`ConnectedStream.finish`) is present on adopted
self-stdio ends, but every adopted self-stdio `Conn` end (`selfStdout`/`selfStdin`/`selfStderr`) is finish-incapable by construction regardless of descriptor kind: `Runtime.Io.shutdown` returns the typed capability refusal
`connFinishUnsupportedError` (`Io: the connection does not support a write-side finish`, matched by `isConnFinishUnsupported`) before any lifecycle-state change or native `uv_shutdown` submission, and through
`ConnectedStream.finish` it surfaces as `FinishError.stream` carrying that typed `IO.Error`. The refusal leaves the connection unchanged, so ordinary I/O remains subject to each adopted descriptor's own direction (per adopted descriptor), and `close` completes full release; finish never reaches a native `ENOTSOCK` error or the shim's `SUB_CLOSE` drain path.

**Whole-send write.** `sendWhole` is one `stream.write` of the whole buffer over any `ConnectedStream IO.Error α`.
A carrier that accepts fewer bytes than the buffer's length is refused with the typed voice built by
`shortWriteMessage` and matched by `isShortWrite` — there is no retry and no flush after a refused write. Only
after the write completes with the full length does `sendWhole` issue `stream.flush`; it returns the accepted
count. `sendLine` appends `\n` to the line's UTF-8 bytes and sends the result the same way.

**Line read.** `stdinReader` awaits `Runtime.selfStdin` and wraps the adopted connection in
`BufReader.create Pipe.connectedStream conn`. The scan is `BufReader`'s, not reimplemented: `readLine` marks a
capped read visibly and restores every scanned byte so a bigger-`maxLen` retry returns the complete span; `found`
strips the single trailing `\n` and at most one preceding `\r`, and never strips a bare `\r`; `eof` carries the
bytes as-is. `maxLen` is mandatory at every call site.

**Carried across calls.** Adopting self-stdio under plain `Runtime.run` supports a complete single-run exchange
(the fresh branch registers and drives a loop for the calling thread, `Basic.lean:835-850`), but that loop is
released when `run` returns (`shutdownAndFree` in `finally`) while the adoption's singleton cell keeps returning
the stored connection — a later plain `run` re-returns it and its first operation fails with
`Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation
cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop`. Carrying the
adopted connection across calls requires `Runtime.withCarrierLoop` plus repeated `Runtime.runOn lp e` (loop
lifetime spans the continuation, `Basic.lean:926-935`).
-/

namespace LeanIn.Net.SelfStdio

/-- The typed short-write voice: a write accepted fewer bytes than the buffer's size. -/
def shortWriteMessage (accepted size : Nat) : String :=
  s!"Net.SelfStdio: write accepted {accepted} of {size} bytes"

private def isDecimalText (s : String) : Bool :=
  !s.isEmpty && s.toList.all (fun c => c >= '0' && c <= '9')

private def dropChars (s : String) (n : Nat) : String :=
  String.ofList (s.toList.drop n)

private def takeChars (s : String) (n : Nat) : String :=
  String.ofList (s.toList.take n)

/-- Whether `e` is the typed short-write refusal built by `shortWriteMessage`. -/
def isShortWrite (e : IO.Error) : Bool :=
  match e with
  | .userError m =>
      let voiceHead := "Net.SelfStdio: write accepted "
      let voiceTail := " bytes"
      match m.splitOn " of " with
      | [left, right] =>
          left.startsWith voiceHead && right.endsWith voiceTail &&
            isDecimalText (dropChars left voiceHead.length) &&
            isDecimalText (takeChars right (right.length - voiceTail.length))
      | _ => false
  | _ => false

/-- **Whole-send write**: one `stream.write conn bytes`. A short accept (`accepted != bytes.size`) throws the
typed short-write refusal and stops — no retry and no flush after the refused write. On a full accept the flush
follows the completed write (`stream.flush conn` is awaited only after `stream.write` returns in full), and the
accepted count is returned. -/
def sendWhole {α : Type} (stream : ConnectedStream IO.Error α) (conn : α)
    (bytes : ByteArray) : Task.EAsync IO.Error Nat := do
  let accepted ← stream.write conn bytes
  if accepted != bytes.size then
    throw (.userError (shortWriteMessage accepted bytes.size))
  stream.flush conn
  pure accepted

/-- **Line send**: `sendWhole stream conn (line.toUTF8 ++ "\n")`. The newline is appended unconditionally; the
caller owns the line's content. Whole delivery is the contract, so nothing is returned.

Adoption under plain `Runtime.run` supports a single-run exchange, but the loop is released when `run` returns
while the adoption singleton keeps returning the stored connection — a later plain `run` fails its first
operation with `Io: the handle's carrier loop has been released (for example after plain Runtime.run returned),
so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same
loop`; carrying the connection across calls requires
`Runtime.withCarrierLoop` plus repeated `Runtime.runOn lp e`. -/
def sendLine {α : Type} (stream : ConnectedStream IO.Error α) (conn : α)
    (line : String) : Task.EAsync IO.Error Unit := do
  let _ ← sendWhole stream conn (line.toUTF8 ++ "\n".toUTF8)
  pure ()

/-- **Self-stdin line reader**: awaits `Runtime.selfStdin` and wraps the adopted connection in
`BufReader.create Pipe.connectedStream conn`.

Adopting self-stdio under plain `Runtime.run` supports a complete single-run exchange (the fresh branch registers
and drives a loop for the calling thread, `Basic.lean:835-850`), but that loop is released when `run` returns
(`shutdownAndFree` in `finally`) while the adoption's singleton cell keeps returning the stored connection — a
later plain `run` re-returns it and its first operation fails with `Io: the handle's carrier loop has been
released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under
Runtime.withCarrierLoop and use Runtime.runOn on the same loop`. Carrying
the adopted connection across calls requires `Runtime.withCarrierLoop` plus repeated `Runtime.runOn lp e` (loop
lifetime spans the continuation, `Basic.lean:926-935`). -/
def stdinReader : Task.EAsync IO.Error (BufReader IO.Error Runtime.Conn) := do
  let conn ← Runtime.selfStdin
  monadLift (BufReader.create LeanIn.Net.Pipe.connectedStream conn)

end LeanIn.Net.SelfStdio

end

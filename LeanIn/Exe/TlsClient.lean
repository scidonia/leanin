module

import LeanIn
import LeanIn.Net.Tls
import LeanIn.Net.Tcp
import LeanIn.Task.Sync

/-! `lake exe tlsClient <mode> …`: drive the public TLS surface against a local fixture.

Every mode prints one `tlsClient|…` line and exits 0 when the observation it asked for holds, and 1 when the
stream failed. The shell fixtures in `tests/tls-client-contract.sh` own the assertions; this executable only
reports what the stream did.

Modes:
  exchange   <caFile> <port> <message>          verified exchange with `127.0.0.1`
  hostname   <caFile> <port> <host> <message>   verified exchange naming <host> (SNI when it is a name)
  preface    <caFile> <port>                    read the plaintext greeting, upgrade, exchange a CONNECT line
  tail       <caFile> <port>                    read the greeting and refuse a plaintext suffix
  cleanclose <caFile> <port>                    read `pong`, then report the peer's close_notify as EOF
  cut        <caFile> <port>                    read `pong`, then report a cut stream as a typed I/O failure
  stall      <caFile> <port> <timeoutMs>        bound a handshake against a peer that withholds its flight
  writes     <caFile> <port>                    one-writer admission and ordered writes
  readsize   <caFile> <port>                    read `pong` in at-most-two-byte cancelable sized chunks to EOF
  rawconnect <port>                             send a literal CONNECT line over plain TCP (a detector control)
-/

open LeanIn

namespace TlsClient

private def say (line : String) : Task.EAsync IO.Error Unit :=
  Task.EAsync.ofAsync (Task.Async.ofIO (IO.println line))

private def netWord : LeanIn.Net.Error → String
  | .connect m => s!"connect|{m}"
  | .dns m => s!"dns|{m}"
  | .deadline => "deadline|"
  | .cancelled => "cancelled|"
  | .busy => "busy|"
  | .closed => "closed|"
  | .io m => s!"io|{m}"

private def tlsWord : LeanIn.Net.Tls.Error → String
  | .connect m => s!"connect|{m}"
  | .timeout => "timeout|"
  | .io m => s!"io|{m}"

/-- The underlying `Except` of a transport computation, so a mode can print the constructor it observed. -/
private def captureNet {α : Type} (a : Task.EAsync LeanIn.Net.Error α) :
    Task.EAsync IO.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def captureTls {α : Type} (a : Task.EAsync LeanIn.Net.Tls.Error α) :
    Task.EAsync IO.Error (Except LeanIn.Net.Tls.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def captureIO {α : Type} (a : Task.EAsync IO.Error α) :
    Task.EAsync IO.Error (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexOf (bytes : ByteArray) : String :=
  bytes.toList.foldl
    (fun (s : String) (b : UInt8) =>
      s.push (hexDigit (b.toNat / 16)) |>.push (hexDigit (b.toNat % 16)))
    ""

private def configFor (ca : String) : LeanIn.Net.Tls.Config :=
  if ca == "-" then {} else { caFile := some ca }

private def connectPort (port : UInt16) : Task.EAsync IO.Error LeanIn.Net.Tcp.Client :=
  LeanIn.Net.Tcp.connect (Runtime.loopback port) 5000

private def failTls {α : Type} (e : LeanIn.Net.Tls.Error) : Task.EAsync IO.Error α := do
  say s!"tlsClient|error={tlsWord e}"
  throw (IO.userError s!"Tls.Error: {tlsWord e}")

private def failNet {α : Type} (e : LeanIn.Net.Error) : Task.EAsync IO.Error α := do
  say s!"tlsClient|error={netWord e}"
  throw (IO.userError s!"Net.Error: {netWord e}")

private def startStream (tcp : LeanIn.Net.Tcp.Client) (host ca : String)
    (timeout : Std.Time.Millisecond.Offset := 10000) :
    Task.EAsync IO.Error (Except LeanIn.Net.Tls.Error LeanIn.Net.Tls.Stream) :=
  captureTls (LeanIn.Net.Tls.start tcp host (configFor ca) timeout)

private def exchangeWith (port : UInt16) (host ca message : String) (label : String) :
    Task.EAsync IO.Error Unit := do
  let tcp ← connectPort port
  match ← startStream tcp host ca with
  | Except.error e => failTls e
  | Except.ok stream =>
      let tr := LeanIn.Net.Tls.Stream.transport stream
      match ← captureNet (tr.sendAll stream #[message.toUTF8]) with
      | Except.error e =>
          let _ ← captureNet (tr.close stream)
          failNet e
      | Except.ok () =>
          match ← captureNet (tr.recv stream 4096) with
          | Except.error e =>
              let _ ← captureNet (tr.close stream)
              failNet e
          | Except.ok none =>
              let _ ← captureNet (tr.close stream)
              say s!"tlsClient|{label}|eof"
          | Except.ok (some bytes) =>
              let _ ← captureNet (tr.close stream)
              let close2 := match (← captureNet (tr.close stream)) with
                | Except.ok () => "ok"
                | Except.error e => netWord e
              say s!"tlsClient|{label}|received={String.fromUTF8! bytes}|close2={close2}"

private def exchange (ca port message : String) : Task.EAsync IO.Error Unit :=
  exchangeWith (port.toNat?.getD 0).toUInt16 "127.0.0.1" ca message "exchange"

private def hostname (ca port host message : String) : Task.EAsync IO.Error Unit := do
  exchangeWith (port.toNat?.getD 0).toUInt16 host ca message "hostname"

private partial def recvExactly (tr : LeanIn.Net.Transport LeanIn.Net.Tls.Stream)
    (stream : LeanIn.Net.Tls.Stream) (want : Nat)
    (acc : ByteArray) : Task.EAsync IO.Error ByteArray := do
  if acc.size >= want then return acc
  match ← captureNet (tr.recv stream (want - acc.size).toUInt64) with
  | Except.error e => failNet e
  | Except.ok none => failNet .closed
  | Except.ok (some bytes) => recvExactly tr stream want (acc ++ bytes)

private def preface (ca port : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  match ← captureTls (LeanIn.Net.Tls.readPreface tcp) with
  | Except.error e => failTls e
  | Except.ok line =>
      match ← startStream tcp "127.0.0.1" ca with
      | Except.error e => failTls e
      | Except.ok stream =>
          let tr := LeanIn.Net.Tls.Stream.transport stream
          let connectLine := "CONNECT {\"verbose\":false}\r\n"
          match ← captureNet (tr.sendAll stream #[connectLine.toUTF8]) with
          | Except.error e =>
              let _ ← captureNet (tr.close stream)
              failNet e
          | Except.ok () =>
              match ← captureNet (tr.recv stream 4096) with
              | Except.error e => failNet e
              | Except.ok none => say s!"tlsClient|preface|eof"
              | Except.ok (some bytes) => do
                  let _ ← captureNet (tr.close stream)
                  say s!"tlsClient|prefaceBytes={line.size}|prefaceHex={hexOf line}|upgraded|received={String.fromUTF8! bytes}"

private def tail (ca port : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  match ← captureTls (LeanIn.Net.Tls.readPreface tcp) with
  | Except.error e => failTls e
  | Except.ok line =>
      let _ ← captureIO (LeanIn.Net.Tcp.close tcp)
      say s!"tlsClient|tail-not-refused|bytes={line.size}"
      throw (IO.userError "the plaintext suffix was accepted")

private def cleanclose (ca port : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  match ← startStream tcp "127.0.0.1" ca with
  | Except.error e => failTls e
  | Except.ok stream =>
      let tr := LeanIn.Net.Tls.Stream.transport stream
      match ← captureNet (tr.recv stream 4096) with
      | Except.error e => failNet e
      | Except.ok none => say "tlsClient|cleanclose|data="
      | Except.ok (some first) =>
          match ← captureNet (tr.recv stream 4096) with
          | Except.error e => failNet e
          | Except.ok (some more) =>
              say s!"tlsClient|data={String.fromUTF8! first}|extra={String.fromUTF8! more}"
          | Except.ok none =>
              let second ← captureNet (tr.recv stream 4096)
              let again := match second with
                | Except.ok none => "eof"
                | Except.ok (some _) => "extra"
                | Except.error e => netWord e
              say s!"tlsClient|data={String.fromUTF8! first}|eof|second={again}"

private def cut (ca port : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  match ← startStream tcp "127.0.0.1" ca with
  | Except.error e => failTls e
  | Except.ok stream =>
      let tr := LeanIn.Net.Tls.Stream.transport stream
      match ← captureNet (tr.recv stream 4096) with
      | Except.error e => failNet e
      | Except.ok none => say "tlsClient|cut|data="
      | Except.ok (some first) =>
          match ← captureNet (tr.recv stream 4096) with
          | Except.ok none => say s!"tlsClient|data={String.fromUTF8! first}|unexpected-eof"
          | Except.ok (some more) => say s!"tlsClient|data={String.fromUTF8! first}|extra={String.fromUTF8! more}"
          | Except.error e =>
              let second ← captureNet (tr.recv stream 4096)
              let again := match second with
                | Except.ok none => "eof"
                | Except.ok (some _) => "extra"
                | Except.error e2 => netWord e2
              say s!"tlsClient|data={String.fromUTF8! first}|error={netWord e}|second={again}"
    -- The stream is already truncated; a close reports the teardown, not the read failure.

private def stall (ca port timeout : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  let budget := (timeout.toNat?.getD 2000)
  let t0 ← monadLift IO.monoMsNow
  let outcome ← startStream tcp "127.0.0.1" ca (Std.Time.Millisecond.Offset.ofNat budget)
  let now ← monadLift IO.monoMsNow
  let elapsed := now - t0
  match outcome with
  | Except.error .timeout => say s!"tlsClient|error=timeout|elapsedMs={elapsed}"
  | Except.error e =>
      say s!"tlsClient|error={tlsWord e}|elapsedMs={elapsed}"
      throw (IO.userError s!"Tls.Error: {tlsWord e}")
  | Except.ok stream =>
      let tr := LeanIn.Net.Tls.Stream.transport stream
      let _ ← captureNet (tr.close stream)
      say s!"tlsClient|started|elapsedMs={elapsed}"
      throw (IO.userError "the stalled handshake completed")

private def writes (ca port : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  match ← startStream tcp "127.0.0.1" ca with
  | Except.error e => failTls e
  | Except.ok stream =>
      let tr := LeanIn.Net.Tls.Stream.transport stream
      let started ← Task.EAsync.ofAsync (Task.Async.ofIO (Task.Sync.Channel.new Unit 1))
      -- Larger than any kernel socket buffer. The writer signals and submits in the same step, so it is admitted
      -- before the probe runs; 16 MiB cannot have been drained by then, so the write is still in flight.
      let huge : ByteArray := ByteArray.mk (Array.replicate (16 * 1024 * 1024) (65 : UInt8))
      let writer : Task.EAsync IO.Error Unit := do
        match ← Task.EAsync.ofAsync (started.send ()) with
        | .sent => pure ()
        | .closed => throw (IO.userError "tlsClient: the signal channel closed")
        | .full => throw (IO.userError "tlsClient: the signal channel was full")
        let _ ← captureNet (tr.sendAll stream #[huge])
        pure ()
      let h : Task.Task (Except IO.Error Unit) ← Task.EAsync.ofAsync (Task.Async.spawn writer)
      match ← Task.EAsync.ofAsync (started.recv) with
      | .value () => pure ()
      | .closed => throw (IO.userError "tlsClient: the signal channel closed")
      | .empty => throw (IO.userError "tlsClient: the signal channel was empty")
      let busy ← captureNet (tr.sendAll stream #["a".toUTF8])
      let busyWord := match busy with
        | Except.error .busy => "busy"
        | Except.error e => netWord e
        | Except.ok () => "ok"
      let _ ← Task.Async.await h
      match ← captureNet (tr.sendAll stream #["a".toUTF8, "b".toUTF8, "c".toUTF8]) with
      | Except.error e => failNet e
      | Except.ok () =>
          let echo ← recvExactly tr stream 3 ByteArray.empty
          let _ ← captureNet (tr.close stream)
          say s!"tlsClient|busy={busyWord}|ordered={String.fromUTF8! echo}"

/-- A stop handle that is never resolved: the sized harness read has no caller stop. -/
private def neverStop : IO (Task.Task Unit) := do
  return ⟨← Task.Join.new, ← Task.Cancel.new⟩

/-- Read through the transport's sized capability until the verified end of stream, retaining every chunk and
the largest one observed. The stop handle stays unresolved and no deadline is given, so a chunk can only arrive
from a readiness win; `fuel` bounds the loop rather than the read. -/
private partial def readSizedChunks (tr : LeanIn.Net.Transport LeanIn.Net.Tls.Stream)
    (stream : LeanIn.Net.Tls.Stream) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (acc : ByteArray) (chunks maxChunk fuel : Nat) :
    Task.EAsync IO.Error (ByteArray × Nat × Nat × Bool) := do
  if fuel == 0 then throw (IO.userError "tlsClient: the sized read did not reach end of stream")
  let read ← match LeanIn.Net.Transport.recvSized? tr with
    | none => throw (IO.userError "tlsClient: the TLS transport has no sized read")
    | some read => pure read
  match ← captureNet (read hooks clock stream 2 stop none) with
  | Except.error e => failNet e
  | Except.ok none =>
      throw (IO.userError "tlsClient: the sized read reported a stop that was never signalled")
  | Except.ok (some none) => return (acc, chunks, maxChunk, true)
  | Except.ok (some (some bytes)) =>
      readSizedChunks tr stream hooks clock stop (acc ++ bytes) (chunks + 1)
        (max maxChunk bytes.size) (fuel - 1)

private def readsize (ca port : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  match ← startStream tcp "127.0.0.1" ca with
  | Except.error e => failTls e
  | Except.ok stream =>
      let tr := LeanIn.Net.Tls.Stream.transport stream
      let hooks ← Task.EAsync.ofAsync (Task.Async.ofIO Runtime.Hooks.new)
      let clock := Runtime.Clock.live hooks
      let stop ← Task.EAsync.ofAsync (Task.Async.ofIO neverStop)
      let (bytes, chunks, maxChunk, sawEof) ← readSizedChunks tr stream hooks clock stop
        ByteArray.empty 0 0 64
      let _ ← captureNet (LeanIn.Net.Transport.close tr stream)
      let bound : Bool := decide (maxChunk ≤ 2)
      say s!"tlsClient|readsize|payload={String.fromUTF8! bytes}|chunks={chunks}|maxChunk={maxChunk}|bound={bound}|eof={sawEof}"
      unless bound && sawEof && bytes == "pong".toUTF8 do
        throw (IO.userError "tlsClient: the sized read did not conserve pong within its bound")

/-- Send a real ClientHello and ignore what the peer does: the detector control for the tail scenario. -/
private def tlsprobe (ca port : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  let _ ← startStream tcp "127.0.0.1" ca (Std.Time.Millisecond.Offset.ofNat 500)
  say "tlsClient|probe|sent-client-hello"

private def rawconnect (port : String) : Task.EAsync IO.Error Unit := do
  let tcp ← connectPort (port.toNat?.getD 0).toUInt16
  let _ ← captureIO (LeanIn.Net.Tcp.send tcp "CONNECT {\"verbose\":false}\r\n".toUTF8)
  let _ ← captureIO (LeanIn.Net.Tcp.close tcp)
  say "tlsClient|rawconnect|sent=CONNECT"

end TlsClient

open TlsClient

public def main (args : List String) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let arg (n : Nat) : String := args[n]?.getD ""
  let mode := arg 0
  let prog : LeanIn.Task.EAsync IO.Error Unit :=
    match mode, args with
    | "exchange", _ :: ca :: port :: message :: _ => exchange ca port message
    | "hostname", _ :: ca :: port :: host :: message :: _ => hostname ca port host message
    | "preface", _ :: ca :: port :: _ => preface ca port
    | "tail", _ :: ca :: port :: _ => tail ca port
    | "cleanclose", _ :: ca :: port :: _ => cleanclose ca port
    | "cut", _ :: ca :: port :: _ => cut ca port
    | "stall", _ :: ca :: port :: timeout :: _ => stall ca port timeout
    | "writes", _ :: ca :: port :: _ => writes ca port
    | "readsize", _ :: ca :: port :: _ => readsize ca port
    | "tlsprobe", _ :: ca :: port :: _ => tlsprobe ca port
    | "rawconnect", _ :: port :: _ => rawconnect port
    | other, _ => throw (IO.userError s!"tlsClient: unknown mode {other}")
  let outcome : Except IO.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
    IO.eprintln s!"tlsClient|error={err}"
    return 1

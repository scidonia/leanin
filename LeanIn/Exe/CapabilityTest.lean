module

import LeanIn
import LeanIn.Net.Tcp

/-!
# `lake exe capabilityTest` — the listener, connector and stream-only surfaces

Each mode prints one `capabilityTest|...|field=value` record; `tests/capability.sh` owns the assertions.

* `listener-connector` (alias `c1`) — bind a TCP listener through the `Listener` capability on an ephemeral
  loopback port, learn the bound address through `sockName`, reach it through the separate `Connector`
  capability, and read exactly the connector's bytes from the accepted connection through the same
  `Tcp.connectedStream` dictionary. The record binds the connector's sent count to the accepted receive.
* `stream-only` (alias `c2`) — a scripted in-process fake that implements only `ConnectedStream`: it has no
  listener and no connector. It reads two short chunks, writes under a short-write cap, flushes, closes, and
  observes the refused read after close.

The TCP mode uses loopback only. No assertion depends on elapsed time or a live-clock deadline.
-/

open LeanIn
open LeanIn.Net

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def netAct {α : Type} (act : IO α) : Task.EAsync LeanIn.Net.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

/-- Lift an `IO.Error` channel action onto the transport channel, preserving the carrier's description. -/
private def toNet {α : Type} (a : Task.EAsync IO.Error α) : Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (LeanIn.Net.Error.ofIO e)) ctx') ctx⟩

/-- A computation's failure as a value, so a scenario can report the constructor it observed. -/
private def capture {ε α : Type} (a : Task.EAsync ε α) : Task.EAsync ε (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def netName : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

/-! ## Shared consumer steps over `ConnectedStream` -/

/-- Read until `count` bytes have arrived, recording how many reads it took and whether any read returned fewer
bytes than the requested maximum. `eof` is the failure value for an end of stream before `count`. -/
private def readExactlyAux {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (count : Nat) (request : UInt64) (eof : ε) :
    Nat → ByteArray → Nat → Bool → Task.EAsync ε (ByteArray × Nat × Bool)
  | 0, acc, reads, sawShort => pure (acc.extract 0 (min acc.size count), reads, sawShort)
  | fuel + 1, acc, reads, sawShort =>
      if acc.size >= count then
        pure (acc.extract 0 count, reads, sawShort)
      else do
        match ← stream.read carrier request with
        | none => throw eof
        | some chunk =>
            let short := chunk.size.toUInt64 < request
            readExactlyAux stream carrier count request eof fuel
              (acc ++ chunk) (reads + 1) (sawShort || short)

private def readExactly {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (count : Nat) (request : UInt64) (eof : ε) :
    Task.EAsync ε (ByteArray × Nat × Bool) :=
  readExactlyAux stream carrier count request eof 1024 ByteArray.empty 0 false

/-- Write the whole buffer, advancing by the count each call accepted. A zero-byte acceptance is the `zero`
failure. -/
private def writeAllAux {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (bytes : ByteArray) (zero : ε) : Nat → Nat → Nat → Task.EAsync ε (Nat × Nat)
  | 0, _, _ => throw zero
  | fuel + 1, offset, calls =>
      if offset >= bytes.size then pure (offset, calls)
      else do
        let n ← stream.write carrier (bytes.extract offset bytes.size)
        if n == 0 then throw zero
        else writeAllAux stream carrier bytes zero fuel (offset + n) (calls + 1)

private def writeAll {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (bytes : ByteArray) (zero : ε) : Task.EAsync ε (Nat × Nat) :=
  writeAllAux stream carrier bytes zero 1024 0 0

/-! ## A deterministic stream-only fake

The fake's state carries only what the four stream operations need. Nothing here names an endpoint or a
connection: this carrier is a `ConnectedStream` and nothing else. -/

private structure FakeState where
  /-- The scripted byte chunks, reported in order. -/
  pending : List ByteArray := []
  /-- The most bytes one read returns, so a larger request is forced to be short. -/
  readCap : Nat := 4
  /-- The most bytes one write accepts, so a larger buffer forces a short write. -/
  writeCap : Nat := 4
  /-- The bytes accepted so far. -/
  written : ByteArray := ByteArray.empty
  /-- How many write calls accepted bytes. -/
  writes : Nat := 0
  /-- How many flush calls succeeded. -/
  flushes : Nat := 0
  /-- The close has run; later operations are refused. -/
  closed : Bool := false

private structure Fake where
  state : IO.Ref FakeState

private def Fake.read (f : Fake) (size : UInt64) : Task.EAsync IO.Error (Option ByteArray) := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "capabilityTest fake: read on a closed stream")
  else
    match s.pending with
    | [] => return none
    | chunk :: rest =>
        let n := min s.readCap (min size.toNat chunk.size)
        if n == 0 then
          return some ByteArray.empty
        else
          let out := chunk.extract 0 n
          let remaining := chunk.extract n chunk.size
          let pending := if remaining.size == 0 then rest else remaining :: rest
          ioAct (f.state.set { s with pending := pending })
          return some out

private def Fake.write (f : Fake) (bytes : ByteArray) : Task.EAsync IO.Error Nat := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "capabilityTest fake: write on a closed stream")
  else
    let n := min s.writeCap bytes.size
    ioAct (f.state.set { s with
      written := s.written ++ bytes.extract 0 n
      writes := s.writes + 1 })
    return n

private def Fake.flush (f : Fake) : Task.EAsync IO.Error Unit := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "capabilityTest fake: flush on a closed stream")
  else
    ioAct (f.state.set { s with flushes := s.flushes + 1 })

private def Fake.close (f : Fake) : Task.EAsync IO.Error Unit := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "capabilityTest fake: close on a closed stream")
  else
    ioAct (f.state.set { s with closed := true })

private def fakeStream : ConnectedStream IO.Error Fake where
  read := Fake.read
  write := Fake.write
  flush := Fake.flush
  close := Fake.close

private def freshFake : IO FakeState :=
  return {
    pending := ["abcdefgh".toUTF8, "ijkl".toUTF8]
    readCap := 4
    writeCap := 4
  }

/-! ## C1: a connector reaches a listener and the accepted side receives its bytes -/

private def runListenerConnector : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync LeanIn.Net.Error Unit := do
    let listener : Listener IO.Error Runtime.Listener LeanIn.Net.Tcp.Client := LeanIn.Net.Tcp.listener
    let connector : Connector IO.Error LeanIn.Net.Tcp.Client := LeanIn.Net.Tcp.connector
    let stream : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.Client := LeanIn.Net.Tcp.connectedStream
    let l ← toNet (listener.bind (Runtime.loopback 0))
    let bound ← toNet (listener.sockName l)
    let port ← match bound with
      | .v4 a => pure a.port
      | .v6 _ => throw (LeanIn.Net.Error.io "capabilityTest: the loopback listener did not bind an IPv4 address")
    let payload := "capability".toUTF8
    let clientSide : Task.EAsync LeanIn.Net.Error Nat := do
      let c ← toNet (connector.connect (Runtime.loopback port))
      let accepted ← stream.write c payload
      stream.flush c
      stream.close c
      return accepted
    let sent ← Task.EAsync.ofAsync (Task.Async.spawn clientSide)
    let server ← toNet (listener.accept l)
    let eof := LeanIn.Net.Error.io "capabilityTest: the accepted connection ended before the payload arrived"
    let (received, reads, sawShort) ← readExactly stream server payload.size 64 eof
    let sentResult ← Task.EAsync.ofAsync (Task.Async.await (sent : Task.Task (Except LeanIn.Net.Error Nat)))
    let sentBytes ← match sentResult with
      | .ok n => pure n
      | .error err => throw err
    stream.close server
    toNet (listener.close l)
    unless sentBytes == payload.size do
      throw (LeanIn.Net.Error.io s!"capabilityTest: the connector accepted {sentBytes} bytes")
    unless received == payload do
      throw (LeanIn.Net.Error.io s!"capabilityTest: the listener accepted {received.size} bytes, not the connector's {payload.size}")
    netAct (IO.println s!"capabilityTest|listener-connector|listener=bind,sockName,accept,close|connector=connect|bound=v4|port={port}|sent={sentBytes}|received={received.size}|payload={String.fromUTF8! received}|match={yesNo (received == payload)}|reads={reads}|partial={yesNo sawShort}|close=ok")
  let outcome : Except LeanIn.Net.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err => IO.eprintln s!"capabilityTest|listener-connector|error={netName err}"; return 1

/-! ## C2: a stream-only fake satisfies `ConnectedStream` -/

private def runStreamOnly : IO UInt32 := do
  let state ← IO.mkRef (← freshFake)
  let fake : Fake := ⟨state⟩
  let stream : ConnectedStream IO.Error Fake := fakeStream
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.EAsync IO.Error Unit := do
    let eof := IO.userError "capabilityTest stream-only: the scripted read ended early"
    let zero := IO.userError "capabilityTest stream-only: write made no progress"
    let (data, reads, sawShort) ← readExactly stream fake 12 64 eof
    unless data == "abcdefghijkl".toUTF8 do
      throw (IO.userError s!"capabilityTest stream-only: read {String.fromUTF8! data}")
    let (accepted, writes) ← writeAll stream fake "hello world".toUTF8 zero
    unless accepted == 11 do
      throw (IO.userError s!"capabilityTest stream-only: accepted {accepted} bytes")
    stream.flush fake
    let s ← ioAct state.get
    unless s.written == "hello world".toUTF8 do
      throw (IO.userError "capabilityTest stream-only: the accepted bytes differ from the message")
    stream.close fake
    let readAfterClose ← match ← capture (stream.read fake 1) with
      | .error _ => pure "error"
      | .ok none => pure "eof"
      | .ok (some _) => pure "data"
    ioAct (IO.println s!"capabilityTest|stream-only|capabilities=stream|fields=read,write,flush,close|read={String.fromUTF8! data}|reads={reads}|partial={yesNo sawShort}|write={String.fromUTF8! s.written}|writes={writes}|shortWrite={yesNo (writes > 1)}|flush={s.flushes}|close=ok|readAfterClose={readAfterClose}")
  let outcome : Except IO.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err => IO.eprintln s!"capabilityTest|stream-only|error={err}"; return 1

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["c1"] => runListenerConnector
  | ["listener-connector"] => runListenerConnector
  | ["c2"] => runStreamOnly
  | ["stream-only"] => runStreamOnly
  | _ =>
      IO.eprintln "usage: capabilityTest (c1 | listener-connector | c2 | stream-only)"
      return 2

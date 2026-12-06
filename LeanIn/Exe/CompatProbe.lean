module

import LeanIn
import LeanIn.Http.Compat
import Std.Async.TCP

/-!
# A stock `Std.Http.Server.Handler` through the pinned streaming route

`lake exe compatProbe` binds one loopback connection and serves it with `Server.serveConnStream`, whose handler is
`Compat.ofStock`. The probe is its own client: it sends a request that asks the connection to close, reads the
response bytes, and prints `compat|status=…|body=…|x-stock=…|ok=…`. `tests/compat-handler.sh` reads the four
fields.
-/

open LeanIn

/-- A stock handler: read the request body, echo it, and add one response header. -/
def stockEcho : Std.Http.Server.Handler Unit :=
  Std.Http.Server.Handler.mk Std.Http.Body.Full (fun _ req => do
    let body ← Std.Http.Body.Stream.readAll (α := ByteArray) (m := Std.Async.ContextAsync) req.body
    let full ← Std.Http.Body.Full.ofByteArray body
    let name := (Std.Http.Header.Name.ofString? "x-stock").getD Std.Http.Header.Name.host
    let value := (Std.Http.Header.Value.ofString? "yes").getD (Std.Http.Header.Value.mk "yes")
    let headers := Std.Http.Headers.empty.insert name value
    return { line := { status := .ok, headers }, body := full })
    (fun _ _ => pure ()) (fun _ _ => pure true)

/-- The address the route bound, published to the client once the listener is listening. -/
private structure Announce where
  state : Std.Mutex (Option Std.Net.SocketAddress)
  cv    : Std.Condvar

private def Announce.new : IO Announce :=
  return ⟨← Std.Mutex.new none, ← Std.Condvar.new⟩

private def Announce.publish (a : Announce) (addr : Std.Net.SocketAddress) : IO Unit := do
  a.state.atomically do
    set (some addr)
    a.cv.notifyAll

private def Announce.wait (a : Announce) : IO Std.Net.SocketAddress :=
  a.state.atomicallyOnce a.cv
    (pred := do return (← get).isSome)
    (k := do
      match (← get) with
      | some addr => return addr
      | none =>
          throw (IO.userError "compat: the route woke without publishing an address"))

/-- One request/response exchange over a stock `Std.Async` client socket, read to the peer's close. -/
private def exchange (addr : Std.Net.SocketAddress) (request : ByteArray) : IO ByteArray :=
  Std.Async.Async.block do
    let c ← Std.Async.TCP.Socket.Client.mk
    c.connect addr
    c.send request
    let mut acc : ByteArray := .empty
    let mut more := true
    while more do
      match ← c.recv? 65536 with
      | none => more := false
      | some bs => acc := acc ++ bs
    c.shutdown
    return acc

/-- The parse failure, named without relying on a `ToString` instance. -/
private def headErrorText : LeanIn.Http.H1.HeadError → String
  | .badRequest => "badRequest"
  | .headersTooLarge => "headersTooLarge"
  | .bodyTooLarge => "bodyTooLarge"

/-- Whether the response head carries `x-stock: yes`. -/
private def hasStockHeader (head : LeanIn.Http.H1.ParsedResponseHead) : Bool :=
  head.headers.any fun (n, v) =>
    LeanIn.Http.H1.Slice.eqBytesCI head.buf n "x-stock".toUTF8 &&
    LeanIn.Http.H1.Slice.eqBytes head.buf v "yes".toUTF8

/-- Read and report one response from the adapter's route. -/
private def probe (addr : Std.Net.SocketAddress) (request : ByteArray) : IO Bool := do
  let got ← exchange addr request
  match LeanIn.Http.H1.parseResponseHead got 0 {} with
  | .ok head rest =>
      let body := got.extract rest got.size
      let hasHeader := hasStockHeader head
      let ok := head.status == 200 && body == "hello".toUTF8 && hasHeader
      let bodyText := (String.fromUTF8? body).getD ""
      IO.println s!"compat|status={head.status}|body={bodyText}|x-stock={hasHeader}|ok={ok}"
      return ok
  | .incomplete =>
      IO.eprintln "compat: the peer closed before a complete response head"
      return false
  | .failed err =>
      IO.eprintln s!"compat: the response head failed: {headErrorText err}"
      return false

public def main : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let cfg : LeanIn.Http.Server.Config := { clock := Runtime.Clock.live hooks }
  let handler := LeanIn.Http.Compat.ofStock stockEcho ()
  let announce ← Announce.new
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true
        (fun addr _ => announce.publish addr)
        (fun pc => LeanIn.Http.Server.serveConnStream cfg pc handler)
      match outcome with
      | .ok () => pure ()
      | .error err => throw err)
      _root_.Task.Priority.dedicated
  let request : ByteArray :=
    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello".toUTF8
  let addr ← announce.wait
  let responseOk ← probe addr request
  let served ← match ← IO.wait server with
    | .ok () => pure true
    | .error err =>
        IO.eprintln s!"compat: the serving task failed: {err}"
        pure false
  Runtime.Io.stop
  return if responseOk && served then 0 else 1

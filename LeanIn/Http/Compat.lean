module

public import Std.Http.Server
public import LeanIn.Http.Server
public import LeanIn.Http.H1
public import LeanIn.Http.StdHandler

public section
/-!
# Stock `Std.Http.Server.Handler` compatibility

Run a stock handler on LeanIn's pinned streaming route. The adapter is a `Server.StreamHandler` for
`Server.serveConnStream`: it reads the request body to completion through `BodyReader.readAll`, builds the stock
`Body.Stream` from those bytes (`Std.Http.Body.stream` + `Stream.send`), and drains the stock response body
through the `Std.Http.Body` interface before the pinned writer sends it.

This is a **compatibility** path, not a streaming one: the whole request body is buffered before the stock
handler starts, so the stream reader's `maxBody` ceiling applies to it, and the stock handler is run to completion
in one leaf registration on the connection. Its stock suspensions block the carrier running that step until it
answers, and the answer re-enters the pinned effect through the connection's owner route. Serving code written
for the pinned route belongs in a native `StreamHandler` instead.

The stock handler's `onContinue` and `onFailure` are **not** consulted. The body is complete before the handler
runs, so a refusal could not be honoured here; code that needs `Std`'s continue and failure contract uses
`StdHandler` and `Server.serveConnStd`.
-/

namespace LeanIn.Http.Compat

open LeanIn.Http
open LeanIn.Runtime

/- The head conversion is shared with the `Std`-shaped handler layer, which owns it. -/
export LeanIn.Http.StdHandler (methodToStock versionToStock headToStock)

/-- A stock body stream over bytes LeanIn has already buffered. -/
def bodyStream (body : ByteArray) : IO Std.Http.Body.Stream :=
  Std.Async.Async.block (Std.Http.Body.stream fun s => do
    unless body.isEmpty do s.send ⟨body, #[]⟩
    s.close)

/-- Drain a stock response body through its `Std.Http.Body` instance. -/
partial def readBody {α : Type} (inst : Std.Http.Body α) (body : α) (acc : ByteArray := .empty) :
    Std.Async.Async ByteArray := do
  match ← Std.Http.Body.recv (self := inst) body with
  | some chunk => readBody inst body (acc ++ chunk.data)
  | none => pure acc

/-- Convert a stock response to LeanIn's buffered response. The stock body is closed after its bytes are read
and also when reading them fails. A close failure after a successful read propagates unchanged. When the read
failed and the close then succeeds, the read error is rethrown unchanged; when the close fails as well, one
`userError` names the read failure first and the close failure after it, since `IO.Error` has no cause field. -/
def responseToLeanIn {α : Type} (inst : Std.Http.Body α) (r : Std.Http.Response α) :
    Std.Async.Async (H1.ResponseHead × ByteArray) := do
  let body ← try
      readBody inst r.body
    catch readError => do
      -- Only a close failure is captured here, so a successful close still leaves the read error as the one
      -- this conversion raises.
      let closed : Except IO.Error Unit ← try
          Std.Http.Body.close (self := inst) r.body
          pure (.ok ())
        catch closeError => pure (.error closeError)
      match closed with
      | .ok () => throw readError
      | .error closeError =>
          throw (.userError
            s!"Http.Compat: primary response body read failure: {readError}; additional cleanup failure while closing response body: {closeError}")
  Std.Http.Body.close (self := inst) r.body
  let headers := (r.line.headers.toList.map (fun (n, v) => (n.value, v.value))).toArray
  return ({ status := r.line.status.toCode.toNat, reason := r.line.status.reasonPhrase, headers }, body)

/-- Run one stock handler to completion as a fixed leaf action on the connection. A completed action is the
converted response, an ordinary raise stays on the pinned error channel, and a transport abort stays an abort. -/
private def runStockHandler {σ : Type} (pc : PinnedConn) (h : Std.Http.Server.Handler σ) (state : σ)
    (line : Std.Http.Request.Head) (body : ByteArray) :
    Server.HttpM (H1.ResponseHead × ByteArray) :=
  Pinned.bind
    (PinnedConn.awaitLeaf pc fun resume => do
      let act : IO (H1.ResponseHead × ByteArray) := do
        let stream ← bodyStream body
        let ctx ← BaseIO.toIO Std.CancellationContext.new
        let request : Std.Http.Request Std.Http.Body.Stream := { line, body := stream }
        let response ← Std.Async.Async.block (ReaderT.run (h.onRequest state request) ctx)
        Std.Async.Async.block (responseToLeanIn h.responseBodyInstance response)
      let r ← EIO.catchExceptions (Except.ok <$> act)
        (fun (e : IO.Error) =>
          (pure (Except.error e) : BaseIO (Except IO.Error (H1.ResponseHead × ByteArray))))
      resume (match r with
        | .ok v => .value v
        | .error e => .error e))
    fun
      | .value v => Pinned.ret (.ok v)
      | .error e => Pinned.fail e
      | .abort e => Pinned.ret (.error (.aborted e))

/-- Run a stock handler on the pinned route as a `Server.StreamHandler`. The request body is read to completion
through the route's `BodyReader` first, then the stock handler runs as one fixed leaf action on the connection.
The returned value is the handler argument of `Server.serveConnStream`; it is not wrapped or buffered further.
The stock handler's suspensions are run to completion by the stock async runtime inside that leaf registration. -/
def ofStock {σ : Type} (h : Std.Http.Server.Handler σ) (state : σ) : Server.StreamHandler :=
  fun pc head reader w => do
    let line ← match headToStock head with
      | .ok line => pure line
      | .error e => throw e
    let body ← Server.BodyReader.readAll reader
    let (rh, respBody) ← runStockHandler pc h state line body
    Server.Stream.respond w rh respBody

end LeanIn.Http.Compat
end

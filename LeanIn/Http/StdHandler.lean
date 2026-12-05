module

public import Std.Http.Server
public import LeanIn.Http.Server
public import LeanIn.Http.Contract
public import LeanIn.Http.H1

public section
/-!
# A `Std.Http`-shaped handler on the streaming driver

A `StdHandler` takes a `Std.Http.Request` and returns a `Std.Http.Response`, so code written against
`Std.Http.Server`'s request and response types runs on LeanIn with only its monad and body types changed. The
request body is LeanIn's `BodyReader` and the response body a `ResponseBody`; the monad is the pinned producer's
`HttpM`.

This is a **conversion at dispatch**, not a second driver: `StdHandler.toProcess` produces the request processor
the pinned connection loop runs, and `serveConnStd` serves it. The H1 machine and the native path are unchanged;
the stock header map and the parsed target are built only for a handler that asks for them by being a
`StdHandler`.
-/

namespace LeanIn.Http

open LeanIn.Runtime

/-- A response body as a `StdHandler` returns it: the whole body, or a writer that is handed a chunk sink and
runs once the head is sent. A streamed body with a known length declares it; otherwise it is chunked on
HTTP/1.1 and close-delimited on HTTP/1.0. -/
inductive ResponseBody where
  | bytes (data : ByteArray)
  | stream (length? : Option Nat) (write : (ByteArray → Server.HttpM Unit) → Server.HttpM Unit)

instance : Inhabited ResponseBody := ⟨.bytes .empty⟩

/-- A request handler over `Std.Http`'s request and response types, with `Std.Http.Server.Handler`'s two hooks.

`onFailure` is a **notification**, as in `Std`: it is told of an error the handler raises, of a request head
`Std` rejects, and of a transport failure (an abort), and the failure then takes its usual course — a raise
becomes the driver's `500` when no response has started, an abort ends the connection. An error `onFailure`
raises itself is discarded.

`onContinue` is asked when an HTTP/1.1 request carries `Expect: 100-continue`. `true` sends `100 Continue` and
runs the handler; `false` (or a raise) answers `417 Expectation Failed` without running it, and the connection
closes unless the request had no body to wait for. -/
abbrev StdHandler := HandlerM Server.HttpM Server.HttpM Server.BodyReader ResponseBody

/-- The native request body's `readAll`, as the shared body capability. -/
instance : BodyInput Server.HttpM Server.BodyReader where
  readAll := Server.BodyReader.readAll

namespace StdHandler

/-- H1's method to the stock method. An unclassified token goes through `Std.Http.Method.ofString?`. -/
def methodToStock (h : H1.Head) : Except IO.Error Std.Http.Method :=
  match h.method with
  | .get => .ok .get
  | .head => .ok .head
  | .post => .ok .post
  | .put => .ok .put
  | .delete => .ok .delete
  | .options => .ok .options
  | .patch => .ok .patch
  | .trace => .ok .trace
  | .connect => .ok .connect
  | .other =>
      match Std.Http.Method.ofString? h.methodTokenString with
      | some m => .ok m
      | none => .error (.userError s!"Http.StdHandler: unknown method {h.methodTokenString}")

def versionToStock (v : H1.Version) : Std.Http.Version :=
  match v with | .v10 => .v10 | .v11 => .v11

/-- The request head, with the header slices resolved to stock names and values. -/
def headToStock (h : H1.Head) : Except IO.Error Std.Http.Request.Head := do
  let method ← methodToStock h
  let uri ← match Std.Http.RequestTarget.parse? h.targetString with
    | some u => pure u
    | none => throw (.userError s!"Http.StdHandler: invalid request target {h.targetString}")
  let mut headers := Std.Http.Headers.empty
  for (n, v) in h.headers do
    let name ← match H1.Slice.toString? h.buf n with
      | some s => pure s
      | none => throw (.userError "Http.StdHandler: a header name is not UTF-8")
    let value ← match H1.Slice.toString? h.buf v with
      | some s => pure s
      | none => throw (.userError "Http.StdHandler: a header value is not UTF-8")
    let some stockName := Std.Http.Header.Name.ofString? name
      | throw (.userError s!"Http.StdHandler: invalid header name {name}")
    let some stockValue := Std.Http.Header.Value.ofString? value
      | throw (.userError s!"Http.StdHandler: invalid header value {value}")
    headers := headers.insert stockName stockValue
  return { method, version := versionToStock h.version, uri, headers }

/-- The response head LeanIn's writer sends for a stock response head. -/
def responseHead (line : Std.Http.Response.Head) : H1.ResponseHead :=
  { status := line.status.toCode.toNat
    reason := line.status.reasonPhrase
    headers := line.headers.toArray.map (fun (n, v) => (n.value, v.value)) }

/-- Whether a response head already carries `name` (ASCII case-insensitive). -/
private def hasHeader (rh : H1.ResponseHead) (name : String) : Bool :=
  rh.headers.any (fun (n, _) => n.toLower == name)

/-- Seconds since the Unix epoch as an IMF-fixdate. Kept here as the name the standard-handler checks use;
the formatter and its cache are the server's. -/
def imfFixdate (secs : Int) : String := Server.imfFixdate secs

/-- Write a stock response through the connection's writer. A `HEAD` response or a status that forbids a body
skips the producer; a known stream length is declared, and the writer enforces it. -/
def writeResponse (w : Server.ResponseWriter) (r : Std.Http.Response ResponseBody)
    (headOnly : Bool := false) : Server.HttpM Unit := do
  let rh := responseHead r.line
  let forbidden := Server.bodyForbidden r.line.status.toCode.toNat
  let withoutLength (rh : H1.ResponseHead) : H1.ResponseHead :=
    { rh with headers := rh.headers.filter (fun (n, _) => n.toLower != "content-length") }
  match r.body with
  | .bytes data =>
    if forbidden then
      w.start (withoutLength rh)
      w.finish
    else
      Server.Stream.respond w rh data
  | .stream length? write =>
    let rh := match length? with
      | some n => if hasHeader rh "content-length" then rh
                  else { rh with headers := rh.headers.push ("Content-Length", toString n) }
      | none => rh
    let rh := if forbidden then withoutLength rh else rh
    w.start rh
    if headOnly || forbidden then
      w.finish
    else do
      write w.write
      w.finish

/-- A response the layer answers itself, without the handler. The connection is closed (`Connection: close`, and
the unread body keeps the driver from reusing it) unless the body has already been read in full. -/
def refuse (reader : Server.BodyReader) (w : Server.ResponseWriter) (status : Nat) (reason : String) :
    Server.HttpM Unit := do
  let drained ← reader.drained
  let rh : H1.ResponseHead := { status, reason }
  let rh := if drained then rh else { rh with headers := rh.headers.push ("Connection", "close") }
  Server.Stream.respond w rh .empty

/-- The `Extensions` a request starts with: the peer's address as `Std.Http.Server.RemoteAddr`, where
`Std.Http.Server` puts it. -/
def extensionsOf (reader : Server.BodyReader) : Std.Http.Extensions :=
  match reader.peer with
  | some addr => Std.Http.Extensions.empty.insert (Std.Http.Server.RemoteAddr.mk addr)
  | none => Std.Http.Extensions.empty

/-- Tell `onFailure` of a failure, discarding any error it raises itself. -/
def notify (h : StdHandler) (e : IO.Error) : Server.HttpM Unit := do
  try h.onFailure e catch _ => pure ()

/-- The request processor that serves `h`: it converts the head, runs the continue decision, dispatches the
request, and writes the response. A failure is notified on `onFailure` and then takes its usual course — an
ordinary raise reaches the driver's `500`, a transport abort is re-emitted and ends the connection. -/
def toProcess (h : StdHandler) :
    H1.Head → Server.BodyReader → Server.ResponseWriter → Server.HttpM Unit :=
  fun head reader w => do
    let body : Server.HttpM Unit := do
      match headToStock head with
      | .error e =>
        notify h e
        refuse reader w 400 "Bad Request"
      | .ok line =>
        let proceed ← if head.version == .v11 && H1.expectsContinue head then do
            let answer? ← try pure (some (← h.onContinue line)) catch _ => pure none
            match answer? with
            | some true => w.sendContinue; pure true
            | _ => pure false
          else pure true
        if proceed then
          let response ← h.onRequest { line, body := reader, extensions := extensionsOf reader }
          writeResponse w response (line.method == .head)
        else
          refuse reader w 417 "Expectation Failed"
    match ← Server.HttpM.liftPinned (Server.HttpM.result body) with
    | .ok () => pure ()
    | .aborted a => do
      notify h a.reason
      Server.HttpM.raiseAbort a
    | .failed e => do
      notify h e
      throw e

end StdHandler

/-- Serve a `StdHandler` on one connection, pinned. The continue decision is the handler's `onContinue`, so
`cfg.continuePolicy` is overridden with `application`, and a missing `Date` is added when `cfg.generateDate`
is set. -/
def Server.serveConnStd (cfg : Server.Config) (pc : PinnedConn) (h : StdHandler) : Server.HttpM Unit := do
  unless cfg.continuePolicy == .application do
    throw (.userError "Server.serveConnStd: Config.continuePolicy must be .application")
  Server.serveRequests cfg pc cfg.generateDate (StdHandler.toProcess h)

end LeanIn.Http
end

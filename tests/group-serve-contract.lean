import LeanIn

/-!
# A group handler's typed error and the acceptance it ends

A standalone LeanIn application caller, run from `tests/group-serve-contract.sh`. It serves one listener group
through the public `Runtime.serveGroupCarriers` or `Runtime.serveGroupCarriersShared` entry, writes the bound
loopback address to a file, and reports the entry's own `Except IO.Error Unit` as one record. A deterministic
loopback client in the fixture drives the connections and reports what each one received.

The modes are the two public entries and the shapes the contract names, and the fixture runs one caller per
run:

* `finite` — `p=1`, `count? = some 1`, and the single handler returns `.userError "group-handler-error"`
  (GS1 pinned, GS2 shared);
* `unbounded` — `p=2`, `count? = none`, and the first handler returns the same typed error after reading the
  client's first request, while any later handler answers that connection's request with a marker derived
  from it (GS3 pinned, GS4 shared);
* `control` — `p=1`, `count? = some 2`, and every handler answers its request with the marker, so the same
  reply detector a scenario uses is observed working on a successful route (run first, in every invocation).

Nothing here reads a registry, a listener field, or an accept loop: the observation is the entry's return value
and the bytes a peer received. The retry per request is bounded by the fixture's watchdog only where a body
answers at all; the failing bodies answer nothing, so a connection that closes is the expected end.
-/

open LeanIn

namespace GroupServeContract

/-- The typed error every failing handler returns. Its constructor and text are what the contract compares. -/
private def handlerError : IO.Error := .userError "group-handler-error"

/-- The request whose handler fails. It names the mode rather than an ordinal, so the body's decision and the
fixture's premise are one value. -/
private def failRequest : String := "c1-request-fail"

/-- The response the successful handlers write for a request: derived from the request text itself, so a reply
cannot be mistaken for another request's. -/
private def markerOf (request : String) : String := s!"c1-marker:{request}"

/-- A record field holds one `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String := (text.replace "|" "/").replace "\n" " "

/-- The constructor word of an `IO.Error`, so the fixture can require the error's kind and not only its text. -/
private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

/-- The error's payload for a `userError`, and the rendering for any other constructor. -/
private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

/-- Print one record line and flush, so a caller stopped at the fixture's bound still leaves what it reached. -/
private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

/-- Read until one request line has arrived on a pinned connection. A handler that fails does so before any
reply, so the peer's send is the only input the body consumes. -/
private partial def recvPinnedLine (pc : Runtime.PinnedConn) (acc : String) :
    Runtime.Pinned String := do
  let lines := acc.splitOn "\n"
  if lines.length > 1 then
    return lines.headD acc
  match ← Runtime.PinnedConn.recv pc 4096 with
  | some bytes => recvPinnedLine pc (acc ++ String.fromUTF8! bytes)
  | none => return (acc.splitOn "\n").headD acc

/-- Read until one request line has arrived on a shared-route connection. -/
private partial def recvSharedLine (hooks : Runtime.Hooks) (c : Runtime.Conn) (acc : String) :
    LeanIn.Task.EAsync IO.Error String := do
  let lines := acc.splitOn "\n"
  if lines.length > 1 then
    return lines.headD acc
  match ← Runtime.Conn.recv c hooks 4096 with
  | some bytes => recvSharedLine hooks c (acc ++ String.fromUTF8! bytes)
  | none => return (acc.splitOn "\n").headD acc

/-- The finite shape's pinned handler: its first step is the typed failure. -/
private def finitePinnedBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun _ =>
  throw handlerError

/-- The unbounded shape's pinned handler: read the request, fail on the failing one, and answer any later one
with its own marker. The later answer is what the base revision serves after the first body failed. -/
private def unboundedPinnedBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  let request ← recvPinnedLine pc ""
  if request == failRequest then
    throw handlerError
  Runtime.PinnedConn.sendAll pc #[((markerOf request) ++ "\n").toUTF8]

/-- The control shape's pinned handler: answer the request with its own marker and return. -/
private def controlPinnedBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  let request ← recvPinnedLine pc ""
  Runtime.PinnedConn.sendAll pc #[((markerOf request) ++ "\n").toUTF8]

/-- The finite shape's shared handler: its first step is the typed failure. -/
private def finiteSharedBody :
    Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun _ =>
  Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from throw handlerError)

/-- The unbounded shape's shared handler: the same read, fail and answer shape as the pinned one. -/
private def unboundedSharedBody (hooks : Runtime.Hooks) :
    Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
  Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from do
    let request ← recvSharedLine hooks c ""
    if request == failRequest then
      throw handlerError
    Runtime.Conn.sendAll c hooks #[((markerOf request) ++ "\n").toUTF8])

/-- The control shape's shared handler: answer the request with its own marker and return. -/
private def controlSharedBody (hooks : Runtime.Hooks) :
    Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
  Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from do
    let request ← recvSharedLine hooks c ""
    Runtime.Conn.sendAll c hooks #[((markerOf request) ++ "\n").toUTF8])

/-- The carrier count and the finite bound each shape names. `none` is the unbounded acceptor. -/
private def shapeOf (shape : String) : Option (Nat × Option Nat) :=
  match shape with
  | "finite" => some (1, some 1)
  | "control" => some (1, some 2)
  | "unbounded" => some (2, none)
  | _ => none

/-- Serve the named shape through the named public entry, and report what that entry returned. -/
private def runCase (api shape announcePath : String) : IO UInt32 := do
  let some (p, count?) := shapeOf shape
    | IO.eprintln s!"group-serve-contract: unknown shape [{shape}]"
      return 2
  if api != "pinned" && api != "shared" then
    IO.eprintln s!"group-serve-contract: unknown api [{api}]"
    return 2
  say s!"c1|start|api={api}|shape={shape}|p={p}"
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 p
  -- The fixture reads the address from this file, which the group writes from the binding carrier before any
  -- accept starts. The loopback address is the only address the group binds.
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announcePath⟩ (toString addr ++ "\n")
  -- The outer layer records whether the call *returned* its `(Carriers × Except IO.Error Unit)` pair or an
  -- `IO` exception escaped instead. The two are different observations: only the inner `Except` of a returned
  -- pair is the contract's outcome, and an outer exception is reported on its own so it can never be read as
  -- the handler's error.
  let call : Except IO.Error (Except IO.Error Unit) ←
    try
      match api with
      | "pinned" =>
          let body : Runtime.PinnedConn → Runtime.Pinned Unit :=
            match shape with
            | "finite" => finitePinnedBody
            | "control" => controlPinnedBody
            | _ => unboundedPinnedBody
          pure (.ok (← Runtime.serveGroupCarriers e hooks p (Runtime.loopback 0) count? true announce body).2)
      | _ =>
          let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) :=
            match shape with
            | "finite" => finiteSharedBody
            | "control" => controlSharedBody hooks
            | _ => unboundedSharedBody hooks
          pure (.ok (← Runtime.serveGroupCarriersShared e hooks p (Runtime.loopback 0) count? true announce body).2)
    catch err => pure (.error err)
  match call with
  | .ok (.ok ()) =>
      say s!"c1|serve|api={api}|shape={shape}|disposition=returned|outcome=ok|kind=ok|text=-"
  | .ok (.error err) =>
      say s!"c1|serve|api={api}|shape={shape}|disposition=returned|outcome=error|kind={errorKind err}|text={errorText err}"
  | .error outer =>
      say s!"c1|serve|api={api}|shape={shape}|disposition=threw|outcome=threw|kind={errorKind outer}|text={errorText outer}"
  Runtime.Io.stop
  say "c1|done"
  return 0

end GroupServeContract

/-- `group-serve-contract <pinned|shared> <finite|unbounded|control> <announce-file>`. -/
def main (args : List String) : IO UInt32 :=
  match args with
  | api :: shape :: announcePath :: _ => GroupServeContract.runCase api shape announcePath
  | _ => do
      IO.eprintln "usage: group-serve-contract <pinned|shared> <finite|unbounded|control> <announce-file>"
      return 2

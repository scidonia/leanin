module

public import Std.Http.Data
public import LeanIn.Http.H1
public import LeanIn.Runtime.Net
public import LeanIn.Runtime.Io
public import LeanIn.Runtime.Clock
public import LeanIn.Runtime.Time
public import LeanIn.Runtime.VM
public import LeanIn.Async
public import LeanIn.Task.Error

public section

/-!
# The HTTP/1.1 service driver, pinned

The per-connection loop below (`serveConnStream`) is a **pinned producer**: its whole body is a `Pinned Unit`
computation over the `PinnedConn` the serving route handed it, and every read, write and bookkeeping step stays
in that effect. The protocol is `LeanIn.Http.H1` — our own parser and machine, in `LeanIn/Http/H1.lean` — so
nothing here scans bytes and there is no framer.

**A handler that raises** moves on Pinned's ordinary `IO.Error` channel; the driver answers it with `500` when
no response has started and then reports the failure.

**A transport failure is not a raise.** The body reader and the response writer treat the socket's own failures —
a peer that half-closes mid-body, a stall, a send that cannot reach the peer — as the `HttpAbort` value in
`HttpM`. It passes every `try` and every middleware untouched: the driver closes the connection and reports the
transport error, attempting **no further response** — no 500, no keep-alive. What was already written cannot be
retracted: a response head or body bytes sent before the failure, or the surviving prefix of a failed send, are
on the wire.

**What the deadline bounds.** `Config.stallTimeout` is passed to `PinnedConn.recvTimeout`, so the interval
between asking the socket for bytes and bytes-or-EOF arriving is bounded. On expiry the connection ends with
**nothing written**: the peer sent no byte within the bound, so a status line would be a claim about a request
that may never have arrived. What it does not bound is a handler that never returns, `Listener.accept`, or the
total time to a complete head — a peer that sends one byte before each deadline keeps the connection alive.
-/

namespace LeanIn.Http.Server

open LeanIn.Runtime
open LeanIn.Http

/-- The transport-abort channel of a native HTTP producer. It is a value on the producer's result channel,
distinct from a caught `IO.Error`: an ordinary error handler does not see it, and the serving adapter consumes it
at the route boundary. -/
inductive HttpAbort where
  /-- The connection failed while the request or response was in flight. -/
  | aborted (reason : IO.Error)

namespace HttpAbort
/-- The failure the connection reported. -/
def reason : HttpAbort → IO.Error
  | .aborted e => e
end HttpAbort

/-- A pinned HTTP producer's result: a pinned effect whose transport abort is a value, so an ordinary error
handler on the pinned channel cannot answer it. -/
abbrev HttpM (α : Type) : Type := Pinned (Except HttpAbort α)

namespace HttpM
/-- The producer's `pure`: a value on the success side. -/
instance : Monad HttpM where
  pure v := Pinned.ret (.ok v)
  bind a f := Pinned.bind a fun r => match r with
    | .ok v => f v
    | .error e => Pinned.ret (.error e)

/-- The pinned error channel stays the ordinary one: `throw`/`tryCatch` handle an application failure, while a
transport abort is carried as a value and passes through untouched. -/
instance : MonadExcept IO.Error HttpM where
  throw e := Pinned.fail e
  tryCatch a h := Pinned.handle a h

/-- Carry a transport failure as the abort value. -/
def abort {α : Type} (e : IO.Error) : HttpM α := Pinned.ret (.error (.aborted e))

/-- Lift one raw pinned step into the HTTP effect on its success side. Private: only this file's driver and
readers use it, and it adds no capability a caller can reach. -/
private def ofPinned {α : Type} (a : Pinned α) : Pinned (Except HttpAbort α) :=
  Pinned.bind a fun v => Pinned.ret (.ok v)
end HttpM

/-- A Shared HTTP producer's result: the shared effect whose transport abort is a value. -/
abbrev SharedHttp (α : Type) : Type := Shared (Except HttpAbort α)

namespace SharedHttp
/-- Sequence shared producer steps; a transport abort short-circuits without entering the shared continuation. -/
instance : Monad SharedHttp where
  pure v := Shared.ret (.ok v)
  bind a f := Shared.bind a fun r => match r with
    | .ok v => f v
    | .error e => Shared.ret (.error e)

/-- Carry a transport failure as the abort value. -/
def abort {α : Type} (e : IO.Error) : SharedHttp α := Shared.ret (.error (.aborted e))
end SharedHttp

/-- One `IO` action as an `EAsync` whose failure is on the error channel. Private: this is the bridge the
transport-scoped shared helpers are built from, not a general lift exposed to callers. -/
private def easyncOfIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    let r ← EIO.catchExceptions (Except.ok <$> act)
      (fun (e : IO.Error) => (pure (Except.error e) : BaseIO (Except IO.Error α)))
    k r ctx⟩

/-- Map one transport computation's `IO.Error` into the abort value. Private: only the Shared HTTP helpers
below use it, so an ordinary application failure cannot be reclassified by callers. -/
private def sharedTransport {α : Type} (a : Task.EAsync IO.Error α) : SharedHttp α :=
  Shared.bind (Shared.ofEAsync a) fun
    | .ok v => Shared.ret (.ok v)
    | .error e => Shared.ret (.error (.aborted e))

/-- A new state cell as a Shared HTTP step. Private and specific to `IO.Ref` bookkeeping; it is not a
general IO lift. -/
private def sharedRefNew {σ : Type} (v : σ) : SharedHttp (IO.Ref σ) :=
  sharedTransport (easyncOfIO (IO.mkRef v))

/-- Read a state cell as a Shared HTTP step. Private and specific to `IO.Ref` bookkeeping. -/
private def sharedRefGet {σ : Type} (r : IO.Ref σ) : SharedHttp σ :=
  sharedTransport (easyncOfIO (BaseIO.toIO r.get))

/-- Write a state cell as a Shared HTTP step. Private and specific to `IO.Ref` bookkeeping. -/
private def sharedRefSet {σ : Type} (r : IO.Ref σ) (v : σ) : SharedHttp Unit :=
  sharedTransport (easyncOfIO (BaseIO.toIO (r.set v)))

/-- An armed-clock read, awaited as one of ours. The swept-clock path uses the driver's own stall sweep; this
one arms the caller's clock and parks on a cell. Private to the shared driver. -/
private def easyncOfRecvArmed (c : Conn) (clock : Clock) (stall : Std.Time.Millisecond.Offset) :
    Task.EAsync IO.Error (Option (Option ByteArray)) :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error (Option (Option ByteArray)))))
    Io.recvTimeoutRaw c clock.schedule stall 65536 (fun r =>
      Task.Join.resolveFirst cell ctx.resumeShared (match r with
        | none => .ok none
        | some (.ok data) => .ok (some data)
        | some (.error e) => .error e))
    (Task.Async.await
      (show Task.Task (Except IO.Error (Option (Option ByteArray))) from ⟨cell, ctx.cancel⟩)).step
      (fun r ctx' => k r ctx') ctx⟩

/-- Who answers `Expect: 100-continue`. `automatic` is the safe default for handlers that cannot write an
interim response (the buffered handler); `application` turns the machine's own answer off so a stream handler
decides through `ResponseWriter.sendContinue`. -/
inductive ContinuePolicy where
  | automatic
  | application
deriving Inhabited, Repr, BEq

/-- **The driver's own configuration**: the protocol's limits, the clock the read deadline is read from, and the
deadline itself. `h1` is handed to the machine unchanged and is the only thing that reaches it, so no clock
value can enter the encoder. -/
structure Config where
  /-- The protocol's limits, defaults and all. -/
  h1           : H1.Limits := {}
  /-- The clock `stallTimeout` is measured on. -/
  clock        : Clock
  /-- The longest a single read may wait for bytes or EOF. -/
  stallTimeout : Std.Time.Millisecond.Offset := 12000
  /-- The single continue policy; it overrides `h1.autoContinue` so the two cannot disagree. -/
  continuePolicy : ContinuePolicy := .automatic
  /-- Called once per streamed request with its head and a fresh cancellation scope. A server may retain the
  scope and cancel the request (for a shutdown deadline or an application decision); the request's timers are
  retired and its cleanup runs exactly once. -/
  onScope      : H1.Head → Runtime.Scope → IO Unit := fun _ _ => pure ()
  /-- Whether `serveConnStd` adds a `Date` header to a response that has none, as `Std.Http.Server` does by
  default. The native handlers write their own heads and are not affected. -/
  generateDate : Bool := true

/-- The protocol limits this server actually uses. The continue decision is the explicit policy's, not a
second field in `h1`; the nested `autoContinue` is kept for users of the pure machine. -/
def Config.limits (cfg : Config) : H1.Limits :=
  match cfg.continuePolicy with
  | .automatic   => cfg.h1
  | .application => { cfg.h1 with autoContinue := false }

/-- Whether a step got anywhere: it wrote bytes, or handled an event other than `needMoreData`, which the
machine re-emits on every starved step. The loop reads only when this is false, so no iteration can return to
the same machine state without writing or reading. -/
def madeProgress (before after : H1.Machine) (encoded : Nat) (events : Array H1.Event) : Bool :=
  encoded > 0 ||
  before.pos != after.pos ||
  before.chunkState != after.chunkState ||
  before.bodyDone != after.bodyDone ||
  events.any fun e => match e with
    | .needMoreData => false
    | _ => true

/-- Which of three things the pure pump stopped for. -/
inductive Stop where
  | needHandler
  | needRead
  | done
deriving Inhabited, BEq, Repr

/-- What the pump stopped with: the machine to continue from, the bytes it wants written, and -- for
`needHandler` -- the head to hand the handler. -/
structure Pump where
  stop    : Stop := .done
  machine : H1.Machine := {}
  out     : Array ByteArray := #[]
  /-- A head that parsed: the head and the bytes already buffered behind it. -/
  req?    : Option (H1.Head × ByteArray) := none
deriving Inhabited

/-! ## Streaming session

The port's body boundary: the handler reads the request body incrementally (the bytes already in the machine's
buffer first, then the socket) and writes the response incrementally, so neither direction is bounded by
`Limits.maxBody`. Reads and writes are pinned effects on the same connection, which is what lets a handler park
on a body byte that only the peer can send without deadlocking the connection. The reader and writer are indexed
by their effect: the pinned producer carries `HttpAbort` as a value in `HttpM`, and the explicit shared producer
carries it in `SharedHttp`. In every case the transport failure is **not** a raise the handler can catch, so the
driver closes the connection and reports the transport error, attempting no further 500 or response. Bytes
already sent — a started head, body bytes, or the prefix of a failed send — are not retracted: a half-closed
peer can still read what reached it. -/

/-- The decoder's position in a request body. -/
structure BodyState where
  /-- Bytes not yet decoded; `pos` is how far the decoder has read. -/
  buf : ByteArray := .empty
  pos : Nat := 0
  /-- Fixed-length bytes still expected, when the body is `Content-Length` framed. -/
  remaining : Option Nat := none
  /-- The chunk decoder's state, when the body is chunked. -/
  chunk : Option H1.ChunkState := none
  /-- The body has ended. -/
  done : Bool := true
  /-- Bytes after the body's end: a pipelined next request, handed back to the machine. -/
  leftover : ByteArray := .empty
  /-- Body bytes already handed to the handler. -/
  seen : Nat := 0
  /-- The most body bytes this reader will hand over. -/
  limit : Nat := 1048576
  /-- A declared `Content-Length` already over the limit: fail on the first read. -/
  tooLarge : Bool := false
deriving Inhabited

/-- The error a body read raises when the request exceeds `Config.h1.maxBody`. The stream driver maps it
to `413 Payload Too Large` rather than its generic 500. -/
def bodyTooLarge : IO.Error := .userError "Http: request body exceeds maxBody"

/-- Whether a handler's failure is the body-limit error. -/
def isBodyTooLarge (e : IO.Error) : Bool := e.toString == bodyTooLarge.toString

/-- The operations a body reader's private state cell needs in the reader's own effect. Private so the public
reader has no generic IO lift and no eliminator reaches the cell. -/
private structure BodyReaderStateImpl (m : Type → Type) where
  /-- A fresh cell for a transformed reader's running state. -/
  newRef : {σ : Type} → σ → m (IO.Ref σ)
  /-- Read the running state. -/
  getRef : {σ : Type} → IO.Ref σ → m σ
  /-- Write the running state. -/
  setRef : {σ : Type} → IO.Ref σ → σ → m Unit

/-- The public name of a reader's private state operations. The underlying structure is private, so no
consumer can construct or eliminate one. -/
def BodyReaderState (m : Type → Type) : Type := BodyReaderStateImpl m

/-- A fresh cell in the reader's effect. Private: the public reader carries the capability, not this operation. -/
private def BodyReaderState.newRef {m : Type → Type} (s : BodyReaderState m) {σ : Type} (v : σ) :
    m (IO.Ref σ) :=
  (show BodyReaderStateImpl m from s).newRef v

/-- Read the reader's running state. -/
private def BodyReaderState.getRef {m : Type → Type} (s : BodyReaderState m) {σ : Type} (r : IO.Ref σ) :
    m σ :=
  (show BodyReaderStateImpl m from s).getRef r

/-- Write the reader's running state. -/
private def BodyReaderState.setRef {m : Type → Type} (s : BodyReaderState m) {σ : Type}
    (r : IO.Ref σ) (v : σ) : m Unit :=
  (show BodyReaderStateImpl m from s).setRef r v

/-- A request body as the handler sees it: `recv n` returns at most `n` bytes, then `none` at the end. The
reader enforces `Config.h1.maxBody` itself, so `readAll` cannot grow past the configured ceiling. A
transport failure, a stall or the peer closing mid-body **aborts** in the reader's effect: the handler's
`try`/`attempt` cannot see it, so a peer that disconnects mid-body ends the connection rather than looking like
an EOF or an application error the handler could answer.

The effect is a parameter, so a pinned producer reads through `HttpM` and a shared producer through
`SharedHttp`; every operation stays in that same `m`. -/
structure BodyReader (m : Type → Type) [Monad m] where
  /-- The private state operations a transform needs in this reader's effect. -/
  state : BodyReaderState m
  recv : Nat → m (Option ByteArray)
  /-- Whether the whole body has been consumed. An unread body closes the connection instead of being parsed as
  the next request. -/
  drained : m Bool
  /-- Bytes after the body: the machine resumes from these when the connection is reused. -/
  leftover : m ByteArray
  /-- The peer's address, when the shim can read it. -/
  peer : Option Std.Net.SocketAddress := none

namespace BodyReader

/-- Read the whole body through the reader. A stock `Body.Stream` client's `readAll` maps to this; it
accumulates, so it is for bounded bodies, while `recv` is the streaming path. -/
partial def readAllLoop {m : Type → Type} [Monad m] (r : BodyReader m) (acc : ByteArray) : m ByteArray := do
  match ← r.recv 65536 with
  | some chunk => readAllLoop r (acc ++ chunk)
  | none => pure acc

def readAll {m : Type → Type} [Monad m] (r : BodyReader m) : m ByteArray := readAllLoop r .empty

/-- A stateful chunk transform over a body: the native counterpart of `BodyExt.Transform`, without the stock
`Async`/`StateT` machinery. Each `recv` applies `f` to the chunk with the running state, and the callback and
its result share the reader's effect. -/
def mapState {m : Type → Type} [Monad m] {σ : Type} (r : BodyReader m)
    (f : σ → ByteArray → m (σ × ByteArray)) (init : σ) : m (BodyReader m) := do
  let st ← BodyReaderState.newRef r.state init
  let readState : m σ := BodyReaderState.getRef r.state st
  let writeState (s : σ) : m Unit := BodyReaderState.setRef r.state st s
  return {
    r with
    recv := fun n => do
      match ← r.recv n with
      | none => pure none
      | some chunk => do
        let s ← readState
        let (s', out) ← f s chunk
        writeState s'
        pure (some out)
  }

/-- A stateless chunk transform. -/
def map {m : Type → Type} [Monad m] (r : BodyReader m) (f : ByteArray → ByteArray) : m (BodyReader m) :=
  r.mapState (fun _ chunk => pure ((), f chunk)) ()

end BodyReader

/-- A response body as the handler writes it. `start` sends the head and fixes the framing: a declared
`Content-Length`, else chunked on HTTP/1.1, else close-delimited. A transport failure in any of the three sends
— the head, a body chunk, the terminating chunk of `finish` — aborts rather than raising: there is no peer left
to answer. The state checks (a body before its head, a body after `finish`) stay ordinary raises, because those
are the handler's mistakes, not the transport's. -/
structure ResponseWriter (m : Type → Type) [Monad m] where
  /-- Send an interim `100 Continue` (used when the driver's own `autoContinue` is off). -/
  sendContinue : m Unit
  /-- Send any 1xx interim response (for example `103 Early Hints`) before `start`. Only HTTP/1.1
  carries interim responses; on HTTP/1.0 this is a no-op. A status outside 100–199 is a handler
  mistake and raises. -/
  interim : H1.ResponseHead → m Unit
  start : H1.ResponseHead → m Unit
  write : ByteArray → m Unit
  finish : m Unit
  /-- Whether the response was started and finished, and whether it is chunked. -/
  status : m (Bool × Bool × Bool)
  /-- The status code of the head sent by `start`, if any. -/
  code : m (Option Nat)

/-- A buffered request handler of ours: the parsed head, its fully buffered body, and the connection's response
writer, in the pinned HTTP effect over the route's `PinnedConn`. -/
abbrev Handler := PinnedConn → H1.Head → ByteArray → ResponseWriter HttpM → HttpM Unit

/-- A streaming request handler of ours: the parsed head, the body reader, and the response writer, all in the
pinned HTTP effect over the route's `PinnedConn`. -/
abbrev StreamHandler := PinnedConn → H1.Head → BodyReader HttpM → ResponseWriter HttpM → HttpM Unit

/-- A shared streaming handler: the head, a `SharedHttp` body reader, and a `SharedHttp` response writer. It
stays in `SharedHttp` end to end; only the driver boundary maps a transport abort to the route's `IO.Error`. -/
abbrev SharedStreamHandler := H1.Head → BodyReader SharedHttp → ResponseWriter SharedHttp → SharedHttp Unit

/-- A status whose response cannot carry a body (RFC 9110 §6.4.1). -/
def bodyForbidden (status : Nat) : Bool :=
  status < 200 || status == 204 || status == 304

namespace Stream

def hexOf (n : Nat) : String :=
  String.mk (Nat.toDigits 16 n)

/-- `recv` over a body state, in any effect: decode from the buffer and read the socket only when it runs
out. `readChunk` performs one raw read and aborts on stall or close; `fail` raises a body-limit or framing
error in the same effect. -/
private partial def recvSomeWith {m : Type → Type} [Monad m]
    (getState : m BodyState) (setState : BodyState → m Unit)
    (readChunk : String → m ByteArray) (fail : {β : Type} → IO.Error → m β)
    (n : Nat) : m (Option ByteArray) := do
  let s ← getState
  if s.tooLarge then fail bodyTooLarge
  if s.done then
    setState { s with leftover := s.buf.extract s.pos s.buf.size }
    return none
  if s.pos >= s.buf.size then
    let bs ← readChunk "while sending a request body"
    let s ← getState
    setState { s with buf := s.buf ++ bs }
    recvSomeWith getState setState readChunk fail n
  else if let some rem := s.remaining then
    let avail := s.buf.size - s.pos
    let k := min (min n rem) avail
    let data := s.buf.extract s.pos (s.pos + k)
    let rem' := rem - k
    let done := rem' == 0
    let leftover := if done then s.buf.extract (s.pos + k) s.buf.size else .empty
    if s.seen + k > s.limit then fail bodyTooLarge
    setState { s with pos := s.pos + k, remaining := some rem', done, leftover, seen := s.seen + k }
    return some data
  else match s.chunk with
  | some H1.ChunkState.sizeLine =>
    match H1.findLF s.buf s.pos with
    | none =>
      let bs ← readChunk "in a chunk-size line"
      let s ← getState
      setState { s with buf := s.buf ++ bs }
      recvSomeWith getState setState readChunk fail n
    | some nl =>
      let lineStop := if nl > s.pos && s.buf.get! (nl - 1) == 0x0D then nl - 1 else nl
      match H1.chunkSize? s.buf s.pos lineStop with
      | none => fail (.userError "Http: malformed chunk size")
      | some 0 =>
        setState { s with pos := nl + 1, chunk := some .trailers }
        recvSomeWith getState setState readChunk fail n
      | some sz =>
        setState { s with pos := nl + 1, chunk := some (.data sz) }
        recvSomeWith getState setState readChunk fail n
  | some (.data rem) =>
    let avail := s.buf.size - s.pos
    if avail == 0 then
      let bs ← readChunk "in a chunk"
      let s ← getState
      setState { s with buf := s.buf ++ bs }
      recvSomeWith getState setState readChunk fail n
    else
      let k := min (min n rem) avail
      let data := s.buf.extract s.pos (s.pos + k)
      let rem' := rem - k
      if s.seen + k > s.limit then fail bodyTooLarge
      let st' := if rem' == 0 then { s with pos := s.pos + k, chunk := some .dataCRLF, seen := s.seen + k }
                 else { s with pos := s.pos + k, chunk := some (.data rem'), seen := s.seen + k }
      setState st'
      return some data
  | some .dataCRLF =>
    if s.buf.size - s.pos < 2 then
      let bs ← readChunk "after a chunk"
      let s ← getState
      setState { s with buf := s.buf ++ bs }
      recvSomeWith getState setState readChunk fail n
    else
      setState { s with pos := s.pos + 2, chunk := some .sizeLine }
      recvSomeWith getState setState readChunk fail n
  | some .trailers =>
    match H1.findLF s.buf s.pos with
    | none =>
      let bs ← readChunk "in trailers"
      let s ← getState
      setState { s with buf := s.buf ++ bs }
      recvSomeWith getState setState readChunk fail n
    | some nl =>
      let lineStop := if nl > s.pos && s.buf.get! (nl - 1) == 0x0D then nl - 1 else nl
      if lineStop == s.pos then
        setState { s with pos := nl + 1, chunk := some .done, done := true,
                            leftover := s.buf.extract (nl + 1) s.buf.size }
        return none
      else
        setState { s with pos := nl + 1 }
        recvSomeWith getState setState readChunk fail n
  | some .done =>
    setState { s with done := true, leftover := s.buf.extract s.pos s.buf.size }
    return none
  | none => fail (.userError "Http: body framing lost")

/-- Lift one `IO` action on the connection into the pinned HTTP effect. Private: the reader and writer state
cells need `IO.Ref`, and this is the only bridge, built from the public `awaitLeaf` escape. -/
private def httpLiftIO {α : Type} (c : PinnedConn) (act : IO α) : HttpM α :=
  Pinned.bind
    (PinnedConn.awaitLeaf c fun resume => do
      let r ← EIO.catchExceptions (Except.ok <$> act)
        (fun (e : IO.Error) => (pure (Except.error e) : BaseIO (Except IO.Error α)))
      resume (match r with
        | .ok v => .value v
        | .error e => .error e))
    fun
      | .value v => Pinned.ret (.ok v)
      | .error e => Pinned.fail e
      | .abort e => Pinned.ret (.error (.aborted e))

/-- The pinned reader's private state operations. -/
private def httpReaderState (c : PinnedConn) : BodyReaderState HttpM :=
  (show BodyReaderStateImpl HttpM from
    { newRef := fun v => httpLiftIO c (IO.mkRef v)
      getRef := fun r => httpLiftIO c (BaseIO.toIO r.get)
      setRef := fun r v => httpLiftIO c (BaseIO.toIO (r.set v)) })

/-- The Shared reader's private state operations: two specialized `IO.Ref` helpers, not a general IO lift. -/
private def sharedReaderState : BodyReaderState SharedHttp :=
  (show BodyReaderStateImpl SharedHttp from
    { newRef := fun v => sharedRefNew v
      getRef := fun r => sharedRefGet r
      setRef := fun r v => sharedRefSet r v })

/-- One raw read for the pinned decoder, aborting on a stall, a close or a transport error. -/
private def readChunkHttp (c : PinnedConn) (clock : Clock) (stall : Std.Time.Millisecond.Offset)
    (phase : String) : HttpM ByteArray :=
  try
    let rt ← HttpM.ofPinned (PinnedConn.recvTimeout c clock stall 65536)
    match rt with
    | none => HttpM.abort (.userError s!"Http: the peer stalled {phase}")
    | some none => HttpM.abort (.userError s!"Http: the peer closed {phase}")
    | some (some bs) => pure bs
  catch e => HttpM.abort e

/-- Build the pinned reader for a head and the bytes already buffered behind it. -/
private def httpBodyReader (c : PinnedConn) (head : H1.Head) (initial : ByteArray)
    (cfg : Config) : HttpM (BodyReader HttpM) := do
  let chunked := H1.chunked? head
  let cl := if chunked then 0 else (H1.contentLength? head.buf head.headers).getD 0
  let state := httpReaderState c
  let st ← BodyReaderState.newRef state ({ buf := initial
                                          remaining := if chunked then none else some cl
                                          chunk := if chunked then some .sizeLine else none
                                          done := !chunked && cl == 0
                                          limit := cfg.h1.maxBody
                                          tooLarge := !chunked && cl > cfg.h1.maxBody } : BodyState)
  let peer ← HttpM.ofPinned (PinnedConn.peerAddr c)
  return {
    state
    peer
    recv := fun n => recvSomeWith (BodyReaderState.getRef state st)
      (fun s => BodyReaderState.setRef state st s)
      (fun phase => readChunkHttp c cfg.clock cfg.stallTimeout phase)
      (fun {β : Type} (e : IO.Error) => (throw e : HttpM β)) n
    drained := (do
      let s ← BodyReaderState.getRef state st
      return s.done)
    leftover := (do
      let s ← BodyReaderState.getRef state st
      return s.leftover)
  }

/-- The framing decisions and progress of one response. -/
private structure WriterState where
  started  : Bool := false
  finished : Bool := false
  chunked  : Option Bool := none
  status   : Option Nat := none
deriving Inhabited

/-- Send one buffer as a pinned HTTP step: a transport failure is the abort value. -/
private def sendHttpOne (c : PinnedConn) (data : ByteArray) : HttpM Unit :=
  try HttpM.ofPinned (PinnedConn.send c data) catch e => HttpM.abort e

/-- Send several buffers as one pinned HTTP step: a transport failure is the abort value. -/
private def sendHttpAll (c : PinnedConn) (chunks : Array ByteArray) : HttpM Unit :=
  try HttpM.ofPinned (PinnedConn.sendAll c chunks) catch e => HttpM.abort e

/-- An ordinary handler mistake in the pinned writer: it stays on Pinned's error channel. -/
private def httpFail {β : Type} (e : IO.Error) : HttpM β := throw e

/-- An ordinary handler mistake in the shared writer. The shared route has only the abort channel, so a writer
state check is reported there rather than raising on an error channel it does not have. -/
private def sharedFail {β : Type} (e : IO.Error) : SharedHttp β := SharedHttp.abort e

/-- Build a response writer over the effect's own state and send operations. Framing is chosen once, at
`start`, and every operation stays in `m`. -/
private def responseWriterCore {m : Type → Type} [Monad m]
    (getState : m WriterState) (setState : WriterState → m Unit)
    (send : ByteArray → m Unit) (sendAll : Array ByteArray → m Unit)
    (fail : {β : Type} → IO.Error → m β)
    (version : H1.Version) (bodyAllowed : Bool) : m (ResponseWriter m) := do
  return {
    sendContinue := sendAll #[H1.continueBytes]
    interim := fun rh => do
      unless 100 ≤ rh.status && rh.status < 200 do
        fail (.userError s!"Http.ResponseWriter.interim: status {rh.status} is not 1xx")
      if version == .v11 then
        sendAll #[H1.encodeResponseHead rh]
    start := fun rh => do
      let declared := rh.headers.any (fun (n, _) => n.toLower == "content-length")
      let closeAsked := rh.headers.any (fun (n, v) =>
        n.toLower == "connection" && (v.splitOn ",").any (fun t => t.trimAscii.toString.toLower == "close"))
      let allowed := bodyAllowed && !bodyForbidden rh.status
      let chunked := allowed && !declared && version == .v11
      let rh := { rh with headers := rh.headers.filter (fun (n, _) => n.toLower != "transfer-encoding") }
      let rh := if chunked then { rh with headers := rh.headers.push ("Transfer-Encoding", "chunked") } else rh
      let rh := if closeAsked then { rh with headers := rh.headers.push ("Connection", "close") } else rh
      sendAll #[H1.encodeResponseHead rh]
      setState { started := true, finished := false, chunked := some chunked, status := some rh.status }
    write := fun bs => do
      let s ← getState
      let allowed := bodyAllowed && match s.status with
        | some status => !bodyForbidden status
        | none => true
      if !allowed then pure () else
      if !s.started then fail (.userError "Http: response body written before its head")
      else if s.finished then fail (.userError "Http: response body written after finish")
      else if s.chunked == some true then
        sendAll #[s!"{hexOf bs.size}\r\n".toUTF8, bs, "\r\n".toUTF8]
      else send bs
    finish := do
      let s ← getState
      let allowed := bodyAllowed && match s.status with
        | some status => !bodyForbidden status
        | none => true
      if !allowed then
        setState { s with finished := true }
      else if !s.started then pure ()
      else if s.finished then pure ()
      else if s.chunked == some true then do
        sendAll #["0\r\n\r\n".toUTF8]
        setState { s with finished := true }
      else
        setState { s with finished := true }
    status := do
      let s ← getState
      return (s.started, s.finished, s.chunked.getD false)
    code := do
      let s ← getState
      return s.status
  }

/-- The pinned writer for one response. -/
private def httpResponseWriter (c : PinnedConn) (version : H1.Version)
    (bodyAllowed : Bool) : HttpM (ResponseWriter HttpM) := do
  let st ← httpLiftIO c (IO.mkRef ({ } : WriterState))
  responseWriterCore (httpLiftIO c (BaseIO.toIO st.get)) (fun s => httpLiftIO c (BaseIO.toIO (st.set s)))
    (sendHttpOne c) (sendHttpAll c) httpFail version bodyAllowed

/-- One buffered response through the writer, for handlers that already hold the whole body. -/
def respond {m : Type → Type} [Monad m] (w : ResponseWriter m) (rh : H1.ResponseHead)
    (body : ByteArray) : m Unit := do
  let rh := if rh.headers.any (fun (n, _) => n.toLower == "content-length") then rh
            else { rh with headers := rh.headers.push ("Content-Length", toString body.size) }
  w.start rh
  w.write body
  w.finish

/-- A read as a shared HTTP step, aborting on a stall (the swept-clock slot or the armed deadline). -/
private def readShared (c : Conn) (clock : Clock) (stall : Std.Time.Millisecond.Offset) :
    SharedHttp (Option (Option ByteArray)) :=
  sharedTransport (if clock.swept then Io.recvStall c stall 65536 else easyncOfRecvArmed c clock stall)

/-- Send one buffer as a shared HTTP step. -/
private def sendOneShared (c : Conn) (data : ByteArray) : SharedHttp Unit :=
  sharedTransport (Io.send c data)

/-- Send an array of chunks as one shared HTTP step. -/
private def sendShared (c : Conn) (chunks : Array ByteArray) : SharedHttp Unit :=
  sharedTransport (Io.sendAll c chunks)

/-- Close the connection as a shared HTTP step. -/
private def closeShared (c : Conn) : SharedHttp Unit :=
  sharedTransport (easyncOfIO (Io.close c))

/-- One raw read for the shared decoder, aborting on a stall or a close. -/
private def readChunkShared (c : Conn) (clock : Clock) (stall : Std.Time.Millisecond.Offset)
    (phase : String) : SharedHttp ByteArray := do
  let rt ← readShared c clock stall
  match rt with
  | none => SharedHttp.abort (.userError s!"Http: the peer stalled {phase}")
  | some none => SharedHttp.abort (.userError s!"Http: the peer closed {phase}")
  | some (some bs) => pure bs

/-- Build the shared reader for a head and the bytes already buffered behind it. -/
private def sharedBodyReader (c : Conn) (head : H1.Head) (initial : ByteArray)
    (cfg : Config) : SharedHttp (BodyReader SharedHttp) := do
  let chunked := H1.chunked? head
  let cl := if chunked then 0 else (H1.contentLength? head.buf head.headers).getD 0
  let st ← sharedRefNew ({ buf := initial
                           remaining := if chunked then none else some cl
                           chunk := if chunked then some .sizeLine else none
                           done := !chunked && cl == 0
                           limit := cfg.h1.maxBody
                           tooLarge := !chunked && cl > cfg.h1.maxBody } : BodyState)
  let peer ← sharedTransport (easyncOfIO (LeanIn.Runtime.peerAddr c))
  return {
    state := sharedReaderState
    peer
    recv := fun n => recvSomeWith (sharedRefGet st) (fun s => sharedRefSet st s)
      (fun phase => readChunkShared c cfg.clock cfg.stallTimeout phase)
      (fun {β : Type} (e : IO.Error) => (SharedHttp.abort e : SharedHttp β)) n
    drained := (do
      let s ← sharedRefGet st
      return s.done)
    leftover := (do
      let s ← sharedRefGet st
      return s.leftover)
  }

/-- The shared writer for one response. -/
private def sharedResponseWriter (c : Conn) (version : H1.Version)
    (bodyAllowed : Bool) : SharedHttp (ResponseWriter SharedHttp) := do
  let st ← sharedRefNew ({ } : WriterState)
  responseWriterCore (sharedRefGet st) (fun s => sharedRefSet st s)
    (fun data => sendOneShared c data) (fun chunks => sendShared c chunks)
    sharedFail version bodyAllowed

end Stream

/-- The streaming pump: stop at the head, before the body is consumed, and hand the decoder the bytes already
read. The machine is left at the end of its buffer; the body decoder owns those bytes until the handler is done,
and returns the bytes after the body as the next request. -/
private partial def pumpStreamGo (m : H1.Machine) (acc : Array ByteArray) : Pump :=
  if m.halted then { stop := .done, machine := m, out := acc }
  else
    let (m', step) := H1.Machine.step m
    let acc := acc ++ step.output.data
    match step.events.find? (fun e => match e with | .failed _ => true | _ => false) with
    | some (.failed e) =>
      let (status, reason) : Nat × String := match e with
        | .bodyTooLarge    => (413, "Payload Too Large")
        | .headersTooLarge => (431, "Request Header Fields Too Large")
        | .badRequest      => (400, "Bad Request")
      pumpStreamGo ({ m'.closeWithError status reason with halted := false }) acc
    | _ =>
      if m'.head?.isSome then
        let head := m'.head?.getD default
        let initial := m'.buf.extract m'.pos m'.buf.size
        let acc := acc ++ m'.out                 -- an interim `100 Continue` queued at the head
        let m'' := { m' with head? := none, pos := m'.buf.size, bodyRemaining := 0, out := #[],
                             chunkState := none, bodyDone := true, reqBody := .empty }
        { stop := .needHandler, machine := m'', out := acc, req? := some (head, initial) }
      else if m'.halted then { stop := .done, machine := m', out := acc }
      else if madeProgress m m' step.output.size step.events then pumpStreamGo m' acc
      else { stop := .needRead, machine := m', out := acc }

/-- The state one request's exchange reports to the loop: whether the body was consumed, the bytes after it,
and whether the response was finished. -/
private structure Exchange where
  drained : Bool
  left : ByteArray
  finished : Bool

/-- One request's handler session in the pinned HTTP effect: construct the reader and writer, run the handler,
and report what the driver needs to decide reuse. A handler failure is answered with `413` or `500` when no
response has started and then re-raised; a transport abort is carried as the abort value. -/
private def serveExchange (cfg : Config) (c : PinnedConn) (head : H1.Head) (initial : ByteArray)
    (handler : StreamHandler) : HttpM Exchange := do
  let reader ← Stream.httpBodyReader c head initial cfg
  let writer ← Stream.httpResponseWriter c head.version (head.method != .head)
  let chunked := H1.chunked? head
  let declared := if chunked then 0 else (H1.contentLength? head.buf head.headers).getD 0
  if !chunked && declared > cfg.h1.maxBody then
    -- The head is the only place the driver learns the size before the handler writes; rejecting here means
    -- the 413 is not sent after a handler has already begun its response.
    let _ ← Stream.respond writer { status := 413, reason := "Payload Too Large" } "".toUTF8
    let st ← writer.status
    pure { drained := false, left := ByteArray.empty, finished := st.2.1 }
  else
    try
      handler c head reader writer
      let drained ← reader.drained
      let left ← reader.leftover
      let st ← writer.status
      if !st.1 then
        Stream.respond writer { status := 500, reason := "Internal Server Error" } "".toUTF8
      else pure ()
      let st' ← writer.status
      pure { drained, left, finished := st'.2.1 }
    catch e =>
      let _ ← (try
          let st ← writer.status
          if !st.1 then
            if isBodyTooLarge e then
              let _ ← Stream.respond writer { status := 413, reason := "Payload Too Large" } "".toUTF8
              pure ()
            else
              let _ ← Stream.respond writer { status := 500, reason := "Internal Server Error" } "".toUTF8
              pure ()
          else pure ()
        catch _ => pure ())
      throw e

/-- Run an HTTP producer step on the driver: a transport abort is reported as the pinned step's failure, which
is where the driver closes the connection. Ordinary errors pass through untouched. -/
private def abortAsError {α : Type} (a : HttpM α) : Pinned α :=
  Pinned.bind a fun
    | .ok v => pure v
    | .error (.aborted e) => Pinned.fail e

/-- Report a failure after attempting the connection's close; a refused close is reported with it. -/
private def closeThenThrow {α : Type} (c : PinnedConn) (e : IO.Error) : Pinned α := do
  let closed : Bool ← (try
      PinnedConn.close c
      pure true
    catch _ => pure false)
  throw (if closed then e else .userError s!"{e}; and the shim refused the cleanup close")

/-- The pinned streaming loop. The head is dispatched as soon as it parses; the body and the response are the
handler's to read and write, so neither is buffered. The connection is reused only when the body was fully read,
the response was started and finished, and the machine's disposition keeps it alive. -/
private partial def serveConnStreamGo (cfg : Config) (c : PinnedConn) (handler : StreamHandler)
    (m : H1.Machine) : Pinned Unit := do
  let r : Pump := pumpStreamGo m #[]
  let machine : H1.Machine := r.machine
  let out : Array ByteArray := r.out
  if out.size > 0 then
    try
      PinnedConn.sendAll c out
    catch e =>
      (closeThenThrow c e : Pinned Unit)
  else pure ()
  match r.stop with
  | .needHandler =>
    let req : H1.Head × ByteArray := r.req?.getD (default, .empty)
    let head : H1.Head := req.1
    let initial : ByteArray := req.2
    let ex ← try
        abortAsError (serveExchange cfg c head initial handler)
      catch e =>
        (closeThenThrow c e : Pinned Exchange)
    if ex.drained && ex.finished && machine.keepAlive then
      let m' := H1.Machine.feed { machine with buf := .empty, pos := 0 } ex.left
      serveConnStreamGo cfg c handler m'
    else
      pure ()
  | .needRead =>
    let rt ← try
        PinnedConn.recvTimeout c cfg.clock cfg.stallTimeout 65536
      catch e =>
        (closeThenThrow c e : Pinned (Option (Option ByteArray)))
    match rt with
    | none =>
      pure ()
    | some none =>
      serveConnStreamGo cfg c handler (H1.Machine.noMoreInput machine)
    | some (some bs) =>
      serveConnStreamGo cfg c handler (H1.Machine.feed machine bs)
  | .done =>
    pure ()

/-- Serve a streaming handler on one connection. The route has already installed the connection's owner
delivery route and supplies the `PinnedConn`; the driver returns when the connection is done, and the serving
route closes it. -/
def serveConnStream (cfg : Config) (c : PinnedConn) (handler : StreamHandler) : Pinned Unit :=
  serveConnStreamGo cfg c handler ({ limits := cfg.limits, buffered := false } : H1.Machine)

/-- The shared streaming loop. The head is dispatched as soon as it parses; the reader and writer stay in
`SharedHttp`, and a transport abort short-circuits to the outer boundary, which closes the connection. -/
private partial def serveConnSharedFrom (cfg : Config) (c : Conn) (handler : SharedStreamHandler)
    (m : H1.Machine) : SharedHttp Unit := do
  let r : Pump := pumpStreamGo m #[]
  let machine : H1.Machine := r.machine
  let out : Array ByteArray := r.out
  match r.stop with
  | .needHandler =>
    if out.size > 0 then
      let _ ← Stream.sendShared c out
      pure ()
    let req : H1.Head × ByteArray := r.req?.getD (default, .empty)
    let head : H1.Head := req.1
    let initial : ByteArray := req.2
    let reader ← Stream.sharedBodyReader c head initial cfg
    let writer ← Stream.sharedResponseWriter c head.version (head.method != .head)
    let chunked := H1.chunked? head
    let declared := if chunked then 0 else (H1.contentLength? head.buf head.headers).getD 0
    if !chunked && declared > cfg.h1.maxBody then
      let _ ← Stream.respond writer { status := 413, reason := "Payload Too Large" } "".toUTF8
      Stream.closeShared c
    else
      let _ ← handler head reader writer
      let drained ← reader.drained
      let left ← reader.leftover
      let st ← writer.status
      if !st.1 then
        let _ ← Stream.respond writer { status := 500, reason := "Internal Server Error" } "".toUTF8
        pure ()
      let st' ← writer.status
      if drained && st'.2.1 && machine.keepAlive then
        let m' := H1.Machine.feed { machine with buf := .empty, pos := 0 } left
        serveConnSharedFrom cfg c handler m'
      else
        Stream.closeShared c
  | .needRead =>
    if out.size > 0 then
      let _ ← Stream.sendShared c out
      pure ()
    let rt ← Stream.readShared c cfg.clock cfg.stallTimeout
    match rt with
    | none => Stream.closeShared c
    | some none => serveConnSharedFrom cfg c handler (H1.Machine.noMoreInput machine)
    | some (some bs) => serveConnSharedFrom cfg c handler (H1.Machine.feed machine bs)
  | .done =>
    if out.size > 0 then
      let _ ← Stream.sendShared c out
      pure ()
    Stream.closeShared c

/-- Serve a shared streaming handler on one connection. The handler stays in `SharedHttp`; a transport abort is
mapped to the route's `IO.Error` only at this boundary, after the connection is closed. -/
def serveConnStreamShared (cfg : Config) (c : Conn) (handler : SharedStreamHandler) :
    Shared (Except IO.Error Unit) :=
  Shared.bind
    (serveConnSharedFrom cfg c handler ({ limits := cfg.limits, buffered := false } : H1.Machine)) fun
    | .ok () => Shared.ret (.ok ())
    | .error a =>
      Shared.bind (Shared.ofEAsync (easyncOfIO (Io.close c))) fun
        | .ok () => Shared.ret (.error a.reason)
        | .error e => Shared.ret (.error e)

end LeanIn.Http.Server
end

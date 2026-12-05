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

The per-connection loop below is a `Pinned` computation: every suspension is a step of the carrier that owns
the connection, and a request costs a step and an owner-routed resume rather than a `bind`, a cell and a shared
item. The protocol is `LeanIn.Http.H1` — our own parser and machine, in `LeanIn/Http/H1.lean` — so nothing here
scans bytes and there is no framer. The accept loops in `LeanIn.Runtime.Net` are the callers.

**A handler that raises** is answered rather than re-raised: the request scope turns the raise into a value the
loop sees, and the machine puts `500` + `Connection: close` on the wire.

**A transport failure is not a raise.** Inside the streaming request scope the body reader and the response
writer carry the socket's own failures — a peer that half-closes mid-body, a stall, a send that cannot reach the
peer — as `HttpAbort`, a value on the producer's result channel that passes every `try` untouched. The driver
closes the connection and reports the transport error, attempting **no further response** — no 500, no
keep-alive. What was already written cannot be retracted: a response head or body bytes sent before the failure,
or the surviving prefix of a failed send, are on the wire. A failed send or read the driver makes outside that
scope likewise ends the connection with the transport error.
-/

namespace LeanIn.Http.Server

open LeanIn.Runtime
open LeanIn.Http

/-- The transport-abort channel of a native HTTP producer. It is a value on the result channel, distinct from
a caught `IO.Error`: a handler's `try`/`attempt` does not see it, and the serving adapter consumes it at the
route boundary. -/
inductive HttpAbort where
  /-- The connection failed while the request or response was in flight. -/
  | aborted (reason : IO.Error)

namespace HttpAbort

/-- The failure the connection reported. -/
def reason : HttpAbort → IO.Error
  | .aborted e => e

end HttpAbort

/-- A native HTTP producer's result: a pinned effect whose transport abort is a value, so an ordinary error
handler on the pinned channel cannot answer it. -/
abbrev HttpM (α : Type) : Type := Pinned (Except HttpAbort α)

namespace HttpM

/-- A producer's success. -/
def ret {α : Type} (v : α) : HttpM α := Pinned.ret (.ok v)

/-- Sequence two producer steps. A transport abort is a value, so it short-circuits the sequence without
entering the pinned error channel. -/
def bind {α β : Type} (a : HttpM α) (f : α → HttpM β) : HttpM β :=
  Pinned.bind a fun r => match r with
    | .ok v => f v
    | .error e => Pinned.ret (.error e)

instance : Monad HttpM where
  pure := ret
  bind := bind

/-- The pinned error channel stays the ordinary one: a `throw` is caught by `tryCatch`, while a transport abort
is carried as a value and passes through untouched. -/
instance : MonadExcept IO.Error HttpM where
  throw e := Pinned.fail e
  tryCatch a h := Pinned.handle a h

/-- Carry a transport failure as the abort value. -/
def abort {α : Type} (e : IO.Error) : HttpM α := Pinned.ret (.error (.aborted e))

/-- Carry an abort value itself. -/
def raiseAbort {α : Type} (a : HttpAbort) : HttpM α := Pinned.ret (.error a)

/-- Run one pinned effect as a producer step. -/
def liftPinned {α : Type} (a : Pinned α) : HttpM α :=
  Pinned.bind a fun v => Pinned.ret (.ok v)

/-- How a producer ended, with its two failure channels kept apart. -/
inductive Result (α : Type) where
  | ok (v : α)
  | aborted (a : HttpAbort)
  | failed (e : IO.Error)

/-- Observe a producer's outcome without answering it, so a caller can notify a failure channel before it
resumes the abort or rethrows the error. -/
def result {α : Type} (m : HttpM α) : Pinned (Result α) :=
  Pinned.handle
    (Pinned.bind m (fun r => Pinned.ret (match r with
      | .ok v => .ok v
      | .error a => .aborted a)))
    (fun e => Pinned.ret (.failed e))

end HttpM

/-- One owner-local IO step: the state reads and writes a body reader's or response writer's bookkeeping
needs. It is private because the only effect it exposes is running a bounded `IO` action on the connection the
value was built from. -/
private def leafIO (pc : PinnedConn) {α : Type} (act : IO α) : HttpM α :=
  HttpM.liftPinned (pinnedIO pc act)
where
  /-- Run `act` in one owner-routed leaf step, rethrowing its ordinary failure. -/
  pinnedIO (pc : PinnedConn) {α : Type} (act : IO α) : Pinned α := do
    match ← PinnedConn.awaitLeaf pc (fun resume => do
        let r ← try pure (.ok (← act)) catch e => pure (.error e)
        resume (match r with
          | .ok v => .value v
          | .error e => .error e)) with
    | .value v => pure v
    | .error e => throw e
    | .abort e => throw e

/-- Send bytes on the connection, a transport failure becoming the abort value. -/
private def sendAbort (pc : PinnedConn) (data : Array ByteArray) : HttpM Unit :=
  try
    HttpM.liftPinned Pinned.checkScope
    HttpM.liftPinned (PinnedConn.sendAll pc data)
  catch e => HttpM.abort e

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
  /-- Whether a standard-handler response that has no `Date` gets the current one, as `Std.Http.Server` does by
  default. -/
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
  /-- A complete request whose handler suspends: the head and the body bytes already buffered behind it. -/
  req?    : Option (H1.Head × ByteArray) := none
deriving Inhabited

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

/-! ## The request body

The reader below decodes the framing into the request's body as the handler asks for bytes. Reads come from
the bytes the machine buffered behind the head first, then from the socket through the pinned read deadline. A
transport failure is the abort value the driver reports; the decoder's own bookkeeping is a private state cell
reached through the connection's owner-routed leaf. -/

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

/-- A request body as the handler sees it: `recv n` returns at most `n` bytes, then `none` at the end. The
reader enforces `Config.h1.maxBody` itself, so `readAll` cannot grow past the configured ceiling. A
transport failure, a stall or the peer closing mid-body **aborts**: the handler's `try` cannot see it, so a peer
that disconnects mid-body ends the connection rather than looking like an EOF or an application error the
handler could answer. -/
structure BodyReader where
  recv : Nat → HttpM (Option ByteArray)
  /-- Whether the whole body has been consumed. An unread body closes the connection instead of being parsed as
  the next request. -/
  drained : HttpM Bool
  /-- Bytes after the body: the machine resumes from these when the connection is reused. -/
  leftover : HttpM ByteArray
  /-- The peer's address, when the shim can read it. -/
  peer : Option Std.Net.SocketAddress := none
  /-- The connection this reader decodes for, used by the state transforms below. It is absent on a reader a
  test builds without a serving route. -/
  conn? : Option PinnedConn := none

namespace BodyReader

/-- Read the whole body through the reader. A stock `Body.Stream` client's `readAll` maps to this; it
accumulates, so it is for bounded bodies, while `recv` is the streaming path. -/
partial def readAllLoop (r : BodyReader) (acc : ByteArray) : HttpM ByteArray := do
  match ← r.recv 65536 with
  | some chunk => readAllLoop r (acc ++ chunk)
  | none => pure acc

def readAll (r : BodyReader) : HttpM ByteArray := readAllLoop r .empty

/-- A stateful chunk transform over a body: the native counterpart of `BodyExt.Transform`, without the stock
`Async`/`StateT` machinery. Each `recv` applies `f` to the chunk with the running state. -/
def mapState (r : BodyReader) (f : σ → ByteArray → HttpM (σ × ByteArray)) (init : σ) :
    IO BodyReader := do
  let st ← IO.mkRef init
  let readState : HttpM σ :=
    match r.conn? with
    | some pc => leafIO pc (st.get : IO σ)
    | none => throw (.userError "Http.BodyReader.mapState: the reader has no connection")
  let writeState (s : σ) : HttpM Unit :=
    match r.conn? with
    | some pc => leafIO pc (st.set s : IO Unit)
    | none => throw (.userError "Http.BodyReader.mapState: the reader has no connection")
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
def map (r : BodyReader) (f : ByteArray → ByteArray) : IO BodyReader :=
  r.mapState (fun _ chunk => pure ((), f chunk)) ()

/-- Run one callback-registered `IO` step on the connection this body belongs to. This is the explicit
off-step escape: `register` receives the completion callback and is invoked once, and the producer resumes
through the connection's installed owner route. A transport failure is the reader's abort; the leaf's own
outcomes stay distinct. -/
def awaitLeaf {α : Type} (r : BodyReader)
    (register : (PinnedConn.LeafResult α → IO Unit) → IO Unit) : HttpM (PinnedConn.LeafResult α) :=
  match r.conn? with
  | some pc => HttpM.liftPinned (PinnedConn.awaitLeaf pc register)
  | none => throw (.userError "Http.BodyReader.awaitLeaf: the reader has no connection")

end BodyReader

/-! ## The response writer

The writer fixes the framing once, at `start`, and sends through the connection's pinned write. Its own state —
what was started, what the declared length was, how many bytes went out — is a private cell the operations read
and write on the owner. The value is an opaque token; a scripted writer is built with
`ResponseWriter.ofOps` from producer operations. -/

/-- The framing decisions and progress of one response. -/
private structure WriterState where
  started  : Bool := false
  finished : Bool := false
  chunked  : Bool := false
  status   : Option Nat := none
  declared : Option Nat := none
  sent     : Nat := 0
deriving Inhabited

/-- The operations behind a response writer: the native writer's connection-bound sends or a scripted
writer's own producer. Private so the public token has no eliminator. -/
private inductive WriterOps where
  | mk (sendContinue : HttpM Unit) (interim : H1.ResponseHead → HttpM Unit)
      (start : H1.ResponseHead → HttpM Unit) (write : ByteArray → HttpM Unit)
      (finish : HttpM Unit) (status : HttpM (Bool × Bool × Bool)) (code : HttpM (Option Nat))

/-- The operations behind a response writer, kept in a private spec so the public token has no eliminator. -/
private structure WriterSpec where
  ty : Type
  ofImpl : WriterOps → ty
  toImpl : ty → WriterOps

private def writerSpecImpl : WriterSpec where
  ty := WriterOps
  ofImpl := id
  toImpl := id

private opaque writerSpec : WriterSpec := writerSpecImpl

/-- A response body as the handler writes it. `start` sends the head and fixes the framing: a declared
`Content-Length`, else chunked on HTTP/1.1, else close-delimited. A transport failure in any of the three sends
— the head, a body chunk, the terminating chunk of `finish` — aborts rather than raising: there is no peer left
to answer. The state checks (a body before its head, a body after `finish`, a body past its declared length)
stay ordinary raises, because those are the handler's mistakes, not the transport's.

The value is an opaque Type0 token; the operations are the `ResponseWriter` definitions below, and a scripted
writer is built with `ResponseWriter.ofOps` from producer operations. -/
def ResponseWriter : Type := writerSpec.ty

namespace ResponseWriter

private def ofImpl (w : WriterOps) : ResponseWriter := writerSpec.ofImpl w
private def toImpl (w : ResponseWriter) : WriterOps := writerSpec.toImpl w

/-- Build a response writer from producer operations. `status` and `code` are themselves producers, so a
custom writer may compute them per call instead of fixing them at construction. -/
def ofOps
    (sendContinue : HttpM Unit) (interim : H1.ResponseHead → HttpM Unit)
    (start : H1.ResponseHead → HttpM Unit) (write : ByteArray → HttpM Unit)
    (finish : HttpM Unit) (status : HttpM (Bool × Bool × Bool))
    (code : HttpM (Option Nat)) : ResponseWriter :=
  ofImpl (.mk sendContinue interim start write finish status code)

/-- Send an interim `100 Continue` (used when the driver's own `autoContinue` is off). -/
def sendContinue (w : ResponseWriter) : HttpM Unit :=
  match toImpl w with | .mk sc _ _ _ _ _ _ => sc

/-- Send any 1xx interim response (for example `103 Early Hints`) before `start`. Only HTTP/1.1
carries interim responses; on HTTP/1.0 this is a no-op. A status outside 100–199 is a handler
mistake and raises. -/
def interim (w : ResponseWriter) (rh : H1.ResponseHead) : HttpM Unit :=
  match toImpl w with | .mk _ f _ _ _ _ _ => f rh

/-- Send the response head and fix the framing. -/
def start (w : ResponseWriter) (rh : H1.ResponseHead) : HttpM Unit :=
  match toImpl w with | .mk _ _ f _ _ _ _ => f rh

/-- Send one body chunk. -/
def write (w : ResponseWriter) (bs : ByteArray) : HttpM Unit :=
  match toImpl w with | .mk _ _ _ f _ _ _ => f bs

/-- Finish the response body. -/
def finish (w : ResponseWriter) : HttpM Unit :=
  match toImpl w with | .mk _ _ _ _ f _ _ => f

/-- Whether the response was started and finished, and whether it is chunked. -/
def status (w : ResponseWriter) : HttpM (Bool × Bool × Bool) :=
  match toImpl w with | .mk _ _ _ _ _ f _ => f

/-- The status code of the head sent by `start`, if any. -/
def code (w : ResponseWriter) : HttpM (Option Nat) :=
  match toImpl w with | .mk _ _ _ _ _ _ f => f

end ResponseWriter

/-- A buffered request handler: the connection, the parsed request head and its fully buffered body, and the
response sink. It writes its own response through the writer and returns when that response is complete. -/
abbrev Handler := PinnedConn → H1.Head → ByteArray → ResponseWriter → HttpM Unit

/-- A status whose response cannot carry a body (RFC 9110 §6.4.1). -/
def bodyForbidden (status : Nat) : Bool :=
  status < 200 || status == 204 || status == 304

/-- Whether a response head already carries `name` (ASCII case-insensitive). -/
private def hasHeader (rh : H1.ResponseHead) (name : String) : Bool :=
  rh.headers.any (fun (n, _) => n.toLower == name)

/-- Seconds since the Unix epoch as an IMF-fixdate (RFC 9110 §5.6.7), `Sun, 06 Nov 1994 08:49:37 GMT`. The
civil date is Hinnant's `civil_from_days`, so no time zone database is read. -/
def imfFixdate (secs : Int) : String :=
  let days := secs / 86400
  let rem := (secs % 86400).toNat
  let weekday := ((days + 4) % 7).toNat                     -- 1970-01-01 was a Thursday
  let z := days + 719468
  let era := (if z ≥ 0 then z else z - 146096) / 146097
  let doe := (z - era * 146097).toNat
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let day := doy - (153 * mp + 2) / 5 + 1
  let month := if mp < 10 then mp + 3 else mp - 9
  let year := yoe + era * 400 + (if month ≤ 2 then 1 else 0)
  let wd := #["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][weekday]!
  let mon := #["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][month - 1]!
  let pad2 (n : Nat) : String := if n < 10 then s!"0{n}" else toString n
  s!"{wd}, {pad2 day} {mon} {year} {pad2 (rem / 3600)}:{pad2 (rem % 3600 / 60)}:{pad2 (rem % 60)} GMT"

/-- The last `Date` value formatted, keyed by its second, so a busy server formats once a second. -/
initialize dateCache : IO.Ref (Int × String) ← IO.mkRef (-1, "")

/-- The current `Date` header value. -/
private def currentDate : IO String := do
  let secs := (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch.val
  let (at_, s) ← dateCache.get
  if at_ == secs then return s
  let s := imfFixdate secs
  dateCache.set (secs, s)
  return s

/-- A string header value as a number, for a declared `Content-Length`. -/
private def headerNat? (rh : H1.ResponseHead) (name : String) : Option Nat :=
  rh.headers.findSome? fun (n, v) =>
    if n.toLower == name then v.trimAscii.toString.toNat? else none

namespace Stream

def hexOf (n : Nat) : String :=
  String.mk (Nat.toDigits 16 n)

/-- Read a chunk from the socket under the request's stall deadline. A stall or EOF mid-body is a transport
abort: no further response is attempted. -/
private def recvChunk (pc : PinnedConn) (clock : Clock) (stall : Std.Time.Millisecond.Offset)
    (phase : String) : HttpM ByteArray := do
  let rt ← try
              HttpM.liftPinned Pinned.checkScope
              HttpM.liftPinned (PinnedConn.recvTimeout pc clock stall 65536)
            catch e => HttpM.abort e
  match rt with
  | none => HttpM.abort (.userError s!"Http: the peer stalled while {phase}")
  | some none => HttpM.abort (.userError s!"Http: the peer closed while {phase}")
  | some (some bs) => pure bs

/-- `recv` over a body state: decode from the buffer, reading the socket only when it runs out. -/
partial def recvSome (pc : PinnedConn) (st : IO.Ref BodyState) (clock : Clock)
    (stall : Std.Time.Millisecond.Offset) (n : Nat) : HttpM (Option ByteArray) := do
  let s ← leafIO pc (st.get : IO BodyState)
  if s.tooLarge then throw bodyTooLarge
  if s.done then
    leafIO pc (st.set { s with leftover := s.buf.extract s.pos s.buf.size })
    return none
  if s.pos >= s.buf.size then
    let bs ← recvChunk pc clock stall "sending a request body"
    let s ← leafIO pc (st.get : IO BodyState)
    leafIO pc (st.set { s with buf := s.buf ++ bs })
    recvSome pc st clock stall n
  else if let some rem := s.remaining then
    let avail := s.buf.size - s.pos
    let k := min (min n rem) avail
    let data := s.buf.extract s.pos (s.pos + k)
    let rem' := rem - k
    let done := rem' == 0
    let leftover := if done then s.buf.extract (s.pos + k) s.buf.size else .empty
    if s.seen + k > s.limit then throw bodyTooLarge
    leafIO pc (st.set { s with pos := s.pos + k, remaining := some rem', done, leftover,
                               seen := s.seen + k })
    return some data
  else match s.chunk with
  | some H1.ChunkState.sizeLine =>
    match H1.findLF s.buf s.pos with
    | none =>
      let bs ← recvChunk pc clock stall "reading a chunk-size line"
      let s ← leafIO pc (st.get : IO BodyState)
      leafIO pc (st.set { s with buf := s.buf ++ bs })
      recvSome pc st clock stall n
    | some nl =>
      let lineStop := if nl > s.pos && s.buf.get! (nl - 1) == 0x0D then nl - 1 else nl
      match H1.chunkSize? s.buf s.pos lineStop with
      | none => throw (.userError "Http: malformed chunk size")
      | some 0 =>
        leafIO pc (st.set { s with pos := nl + 1, chunk := some .trailers })
        recvSome pc st clock stall n
      | some sz =>
        leafIO pc (st.set { s with pos := nl + 1, chunk := some (.data sz) })
        recvSome pc st clock stall n
  | some (.data rem) =>
    let avail := s.buf.size - s.pos
    if avail == 0 then
      let bs ← recvChunk pc clock stall "reading a chunk"
      let s ← leafIO pc (st.get : IO BodyState)
      leafIO pc (st.set { s with buf := s.buf ++ bs })
      recvSome pc st clock stall n
    else
      let k := min (min n rem) avail
      let data := s.buf.extract s.pos (s.pos + k)
      let rem' := rem - k
      if s.seen + k > s.limit then throw bodyTooLarge
      let st' := if rem' == 0 then { s with pos := s.pos + k, chunk := some .dataCRLF, seen := s.seen + k }
                 else { s with pos := s.pos + k, chunk := some (.data rem'), seen := s.seen + k }
      leafIO pc (st.set st')
      return some data
  | some .dataCRLF =>
    if s.buf.size - s.pos < 2 then
      let bs ← recvChunk pc clock stall "reading a chunk terminator"
      let s ← leafIO pc (st.get : IO BodyState)
      leafIO pc (st.set { s with buf := s.buf ++ bs })
      recvSome pc st clock stall n
    else
      leafIO pc (st.set { s with pos := s.pos + 2, chunk := some .sizeLine })
      recvSome pc st clock stall n
  | some .trailers =>
    match H1.findLF s.buf s.pos with
    | none =>
      let bs ← recvChunk pc clock stall "reading trailers"
      let s ← leafIO pc (st.get : IO BodyState)
      leafIO pc (st.set { s with buf := s.buf ++ bs })
      recvSome pc st clock stall n
    | some nl =>
      let lineStop := if nl > s.pos && s.buf.get! (nl - 1) == 0x0D then nl - 1 else nl
      if lineStop == s.pos then
        leafIO pc (st.set { s with pos := nl + 1, chunk := some .done, done := true,
                                   leftover := s.buf.extract (nl + 1) s.buf.size })
        return none
      else
        leafIO pc (st.set { s with pos := nl + 1 })
        recvSome pc st clock stall n
  | some .done =>
    leafIO pc (st.set { s with done := true, leftover := s.buf.extract s.pos s.buf.size })
    return none
  | none => throw (.userError "Http: body framing lost")

/-- Build the reader for a head and the bytes already buffered behind it. -/
def bodyReader (pc : PinnedConn) (head : H1.Head) (initial : ByteArray)
    (clock : Clock) (stall : Std.Time.Millisecond.Offset) (limit : Nat) : HttpM BodyReader := do
  let chunked := H1.chunked? head
  let cl := if chunked then 0 else (H1.contentLength? head.buf head.headers).getD 0
  let st ← leafIO pc (IO.mkRef ({ buf := initial
                                  remaining := if chunked then none else some cl
                                  chunk := if chunked then some .sizeLine else none
                                  done := !chunked && cl == 0
                                  limit
                                  tooLarge := !chunked && cl > limit } : BodyState))
  let peer ← HttpM.liftPinned (PinnedConn.peerAddr pc)
  return {
    peer
    conn? := some pc
    recv := fun n => recvSome pc st clock stall n
    drained := (do
      let s ← leafIO pc (st.get : IO BodyState)
      return s.done)
    leftover := (do
      let s ← leafIO pc (st.get : IO BodyState)
      return s.leftover)
  }

/-- The native writer for one response: framing is chosen once, at `start`, and the declared length is
enforced across the body. -/
def nativeWriter (pc : PinnedConn) (version : H1.Version) (bodyAllowed : Bool)
    (generateDate : Bool) : HttpM ResponseWriter := do
  let st ← leafIO pc (IO.mkRef ({} : WriterState))
  let get : HttpM WriterState := leafIO pc (st.get : IO WriterState)
  let set (f : WriterState → WriterState) : HttpM Unit := leafIO pc (st.modify f)
  let send (bs : ByteArray) : HttpM Unit := sendAbort pc #[bs]
  let sendAll (bss : Array ByteArray) : HttpM Unit := sendAbort pc bss
  let addDate (rh : H1.ResponseHead) : HttpM H1.ResponseHead := do
    if generateDate && !hasHeader rh "date" then
      let d ← leafIO pc currentDate
      pure { rh with headers := rh.headers.push ("Date", d) }
    else pure rh
  return ResponseWriter.ofOps
    (sendAll #[H1.continueBytes])
    (fun rh => do
      unless 100 ≤ rh.status && rh.status < 200 do
        throw (.userError s!"Http.ResponseWriter.interim: status {rh.status} is not 1xx")
      if version == .v11 then
        send (H1.encodeResponseHead rh))
    (fun rh0 => do
      let rh ← addDate rh0
      let declared := rh.headers.any (fun (n, _) => n.toLower == "content-length")
      let declaredLen := headerNat? rh "content-length"
      let closeAsked := rh.headers.any (fun (n, v) =>
        n.toLower == "connection" && (v.splitOn ",").any (fun t => t.trimAscii.toString.toLower == "close"))
      let allowed := bodyAllowed && !bodyForbidden rh.status
      let chunked := allowed && !declared && version == .v11
      let rh := { rh with headers := rh.headers.filter (fun (n, _) => n.toLower != "transfer-encoding") }
      let rh := if chunked then { rh with headers := rh.headers.push ("Transfer-Encoding", "chunked") } else rh
      let rh := if closeAsked then { rh with headers := rh.headers.push ("Connection", "close") } else rh
      send (H1.encodeResponseHead rh)
      set (fun _ => { started := true, finished := false, chunked, status := some rh.status,
                      declared := declaredLen, sent := 0 }))
    (fun bs => do
      let s ← get
      let allowed := bodyAllowed && match s.status with
        | some status => !bodyForbidden status
        | none => true
      if !allowed then pure () else
      if !s.started then throw (.userError "Http: response body written before its head")
      else if s.finished then throw (.userError "Http: response body written after finish")
      else do
        match s.declared with
        | some n =>
          if s.sent + bs.size > n then
            throw (.userError s!"Http.ResponseWriter: streamed body exceeds Content-Length {n}")
        | none => pure ()
        if s.chunked then
          sendAll #[s!"{hexOf bs.size}\r\n".toUTF8, bs, "\r\n".toUTF8]
        else send bs
        set (fun s => { s with sent := s.sent + bs.size }))
    (do
      let s ← get
      let allowed := bodyAllowed && match s.status with
        | some status => !bodyForbidden status
        | none => true
      if !allowed then
        set (fun s => { s with finished := true })
      else if !s.started then pure ()
      else if s.finished then pure ()
      else do
        if s.chunked then send "0\r\n\r\n".toUTF8
        match s.declared with
        | some n =>
          unless s.sent == n do
            throw (.userError s!"Http.ResponseWriter: streamed body ended after {s.sent} of {n} bytes")
        | none => pure ()
        set (fun s => { s with finished := true }))
    (do
      let s ← get
      return (s.started, s.finished, s.chunked))
    (do
      let s ← get
      return s.status)

/-- One buffered response through the writer, for handlers that already hold the whole body. -/
def respond (w : ResponseWriter) (rh : H1.ResponseHead) (body : ByteArray) : HttpM Unit := do
  let rh := if hasHeader rh "content-length" then rh
            else { rh with headers := rh.headers.push ("Content-Length", toString body.size) }
  w.start rh
  w.write body
  w.finish

end Stream

namespace Handler

/-- Lift a pure handler to a buffered producer: it sends its response through the writer. -/
def ofPure (h : H1.Head → H1.ResponseHead × ByteArray) : Handler :=
  fun _pc head _body w => do
    let (rh, body) := h head
    Stream.respond w rh body

end Handler

/-! ## The per-connection loop

The loop parses requests, runs each one's producer inside a fresh cancellation scope, and decides whether the
connection is reusable from the body's drain state, the response's finish state, and the peer's keep-alive. The
producer owns the response from `start` to `finish`; the driver owns everything else. -/

private partial def serveRequestsFrom (cfg : Config) (pc : PinnedConn) (generateDate : Bool)
    (process : H1.Head → BodyReader → ResponseWriter → HttpM Unit) (m : H1.Machine) : HttpM Unit := do
  let r : Pump := pumpStreamGo m #[]
  match r.stop with
  | .needHandler =>
    if r.out.size > 0 then sendAbort pc r.out
    let req : H1.Head × ByteArray := r.req?.getD (default, .empty)
    let head : H1.Head := req.1
    let initial : ByteArray := req.2
    let machine : H1.Machine := r.machine
    let scoped : HttpM (Bool × ByteArray × (Bool × Bool × Bool)) := do
      let reader ← Stream.bodyReader pc head initial cfg.clock cfg.stallTimeout cfg.h1.maxBody
      let writer ← Stream.nativeWriter pc head.version (head.method != .head) generateDate
      let chunked := H1.chunked? head
      let declared := if chunked then 0 else (H1.contentLength? head.buf head.headers).getD 0
      if !chunked && declared > cfg.h1.maxBody then
        Stream.respond writer { status := 413, reason := "Payload Too Large" } "".toUTF8
        let st ← writer.status
        return (false, ByteArray.empty, st)
      try
        process head reader writer
      catch e =>
        if Pinned.isCancelled e then
          HttpM.abort e
        else do
          let st ← writer.status
          if !st.1 then
            if isBodyTooLarge e then
              Stream.respond writer { status := 413, reason := "Payload Too Large" } "".toUTF8
            else
              Stream.respond writer { status := 500, reason := "Internal Server Error" } "".toUTF8
          throw e
      let drained ← reader.drained
      let left ← reader.leftover
      let st ← writer.status
      if !st.1 then
        -- The handler answered nothing: the driver's own 500 is sent inside this request's scope, so a
        -- transport failure sending it takes the abort channel and still fails the connection.
        Stream.respond writer { status := 500, reason := "Internal Server Error" } "".toUTF8
      let st' ← writer.status
      return (drained, left, st')
    let res ← Pinned.withScope (cfg.onScope head) scoped
    let drained : Bool := res.1
    let left : ByteArray := res.2.1
    let st : Bool × Bool × Bool := res.2.2
    let finished : Bool := st.2.1
    if drained && finished && machine.keepAlive then
      let m' := H1.Machine.feed { machine with buf := .empty, pos := 0 } left
      serveRequestsFrom cfg pc generateDate process m'
    else pure ()
  | .needRead =>
    if r.out.size > 0 then sendAbort pc r.out
    let rt ← try HttpM.liftPinned (PinnedConn.recvTimeout pc cfg.clock cfg.stallTimeout 65536)
              catch e => HttpM.abort e
    match rt with
    | none => pure ()
    | some none => serveRequestsFrom cfg pc generateDate process (H1.Machine.noMoreInput r.machine)
    | some (some bs) => serveRequestsFrom cfg pc generateDate process (H1.Machine.feed r.machine bs)
  | .done =>
    if r.out.size > 0 then sendAbort pc r.out
    pure ()

/-- **Run one connection, dispatching each parsed request to `process`.** `process` owns the response from
`start` to `finish`; the driver owns parsing, the request scope, the body reader, the writer, the default error
answers, and the keep-alive decision. `generateDate` asks the writer to add a missing `Date` header. -/
def serveRequests (cfg : Config) (pc : PinnedConn) (generateDate : Bool)
    (process : H1.Head → BodyReader → ResponseWriter → HttpM Unit) : HttpM Unit :=
  serveRequestsFrom cfg pc generateDate process ({ limits := cfg.limits, buffered := false } : H1.Machine)

/-- The streaming request handler: the connection, the parsed head, the body reader, and the response sink. -/
abbrev StreamHandler := PinnedConn → H1.Head → BodyReader → ResponseWriter → HttpM Unit

namespace HttpM

/-- Consume a producer at the route boundary: a transport abort becomes the route's pinned error, carrying
the connection's underlying `IO.Error`. A producer's value is never assigned to a route body directly. -/
def toRoute (m : HttpM Unit) : Pinned Unit :=
  Pinned.bind m fun
    | .ok () => Pinned.ret ()
    | .error a => Pinned.fail a.reason

end HttpM

/-- Serve a streaming handler on one connection, pinned: each parsed request is handed to the handler together
with the connection, its body reader and its response writer. -/
def serveConnStream (cfg : Config) (pc : PinnedConn) (handler : StreamHandler) : HttpM Unit :=
  serveRequests cfg pc false (handler pc)

/-- Serve a buffered handler on one connection, pinned: each parsed request's body is read in full, then the
handler is handed the connection, its head, that body and a response writer. -/
def serveConn (cfg : Config) (pc : PinnedConn) (handler : Handler) : HttpM Unit :=
  serveRequests cfg pc false (fun head reader w => do
    let body ← BodyReader.readAll reader
    handler pc head body w)


end LeanIn.Http.Server
end

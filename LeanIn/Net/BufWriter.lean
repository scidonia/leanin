module

public import Std
public import LeanIn.Task.Error
public import LeanIn.Net.Transport

public section
/-!
# A buffered writer over the connected-stream contract

`ConnectedStream.write` reports how many bytes the carrier accepted, so a caller that wants one submission per
batch keeps the unaccepted suffix itself and advances by the accepted count. `BufferedWriter` is that caller: it
buffers what a writer hands it, submits the accumulated batch when the batch reaches a configured size, and
submits on demand for an explicit flush.

Three promises shape it.

* **The buffer is what `write` promises.** `write` reports the length it accepted into the buffer, and a batch
  that reaches the threshold is submitted whole: one carrier `write` for the accumulated bytes, retried by the
  accepted count when the carrier takes only a prefix. `flush` submits the buffer and then flushes the carrier,
  so its success means no byte is left in the buffer and the carrier has pushed what it held.

* **A stream failure is terminal; a zero-byte acceptance is retryable.** A carrier `write` or `flush` that
  fails with `.stream ε` is terminal: the carrier may have accepted an unknown prefix before it failed, so the
  submitted batch is not put back and no later attempt is made. The typed error is stored, and while the writer
  stays open every later `write` or `flush` reports it as `.stream` without touching the carrier or accepting
  new bytes. A zero-byte acceptance (`.noProgress`) is different: no byte of the submission was taken, so the
  exact unsent suffix is restored and an open writer stays retryable. `flush` and `close` cannot succeed while a
  byte remains unsent. A normal `close` drains the buffer, flushes the carrier and then closes it, so a close
  with an empty buffer still flushes and closes the carrier. A drain failure skips the carrier flush but not the
  carrier close, and a carrier flush failure is terminal yet still leaves the carrier close to run; the close
  attempt then marks the writer closed whatever those steps did. Once the writer is terminal on a stored stream
  failure, `close` skips both the drain and the carrier flush and closes the carrier once. The carrier's own
  close failure takes precedence over the earlier failure it releases the carrier from. A closed writer reports
  `.closed` to later `write` and `flush` even when it also stores a failure; a repeated close succeeds without
  another carrier close.

* **Finishing the write side is not closing.** `finish` drains the buffer through the same bounded submission
  loop, flushes the carrier and then invokes the carrier's optional `finish?` field, in that order, so it
  completes after the accepted bytes and does not skip the carrier's ordering point. A stream without `finish?`
  refuses with `.unsupported` before touching the buffer or the carrier. A zero-byte drain acceptance restores
  the exact unsent suffix and reports `.noProgress`; a carrier failure in the drain, the flush or the finish is
  terminal and stored as `.stream`. On success the writer is marked finished and a repeated `finish` returns
  success without a second carrier call. `finish` never calls the carrier's `close` and leaves the carrier
  handle open, so a reader over the same stream and carrier stays readable; later `write` and `flush` report
  `WriterError.closed`. `close` after a finish skips the drain and carrier flush and closes the carrier once,
  keeping the existing close-failure precedence and idempotent repeated close; `finish` after close reports
  `.closed`. `close` remains the full release.

* **One operation at a time.** The handle admits one `write`, `flush` or `close` and refuses a second with
  `.busy` rather than parking it, so two computations cannot interleave their bytes or reorder them. The lock is
  held only for each state change; no lock is held across a carrier operation. The writer is marked closed after
  a close attempt, and a repeated close succeeds without a second submission, carrier flush or carrier close.

The handle is the writer. The caller hands its carrier handle to `new` and must not operate on that handle
through another route while the writer owns it, because two writers over one carrier would interleave their
bytes.

Failures are on `WriterError ε` rather than `ε` so the writer's own states stay distinct from the carrier's: a
carrier failure keeps the carrier's typed value verbatim as `.stream`, and no new constructor is added to `ε`.

Every byte-accounting failure above either restores the exact unaccepted suffix (`.noProgress`) or transitions
the writer to a terminal stream failure (`.stream`) where the accepted prefix is unknown and is not guessed at.
Cancellation is outside that recovery: an operation abandoned while it is parked on a carrier `write`, `flush`
or `close` does not run its release or its restore, so the writer keeps the admission (later operations answer
`.busy`) and no byte is promised back. A caller that may abandon an operation must treat the writer as unusable
afterwards, exactly as it must treat a carrier whose operation was abandoned; no retry or restoration is
promised for a cancelled operation.
-/

namespace LeanIn.Net

/-- **What a buffered write operation fails with.** `stream` keeps the carrier's own failure, so the typed
channel underneath (`ε`) survives the wrapping; `noProgress` is a carrier write that accepted no bytes;
`closed` is an operation after a close; and `busy` is a second operation while one is already in flight. -/
inductive WriterError (ε : Type) where
  /-- The carrier failed; the value is the carrier's own error, unchanged. A `write` or `flush` stream failure
  is terminal for the writer: while the writer stays open, later `write` and `flush` report the stored value
  without touching the carrier. -/
  | stream (error : ε)
  /-- The carrier accepted no bytes from a submission that still has bytes to send. -/
  | noProgress
  /-- The writer has been closed; `write` and `flush` are refused. -/
  | closed
  /-- Another operation holds the writer; this one is refused without touching the buffer. -/
  | busy
deriving Repr

/-- The buffer, the admission bits, and the terminal stream failure, behind the handle's lock. -/
private structure State (ε : Type) where
  /-- The buffered chunks in the order they were written; each one is nonempty when present. -/
  chunks : Array ByteArray := #[]
  /-- The buffered total, kept beside `chunks` so the threshold check does not re-sum them. -/
  size : Nat := 0
  /-- One operation holds the writer; a second one is refused with `.busy`. -/
  busy : Bool := false
  /-- The writer has been closed; later writes and flushes are refused and a repeated close succeeds. -/
  closed : Bool := false
  /-- The carrier's stream failure once it is terminal; from then on no carrier call is made. -/
  failed : Option ε := none
  /-- The writer's write side has been finished successfully; later writes and flushes report closed and a
  repeated finish succeeds without carrier work. -/
  finished : Bool := false

/-- The representation behind a `BufferedWriter`: the carrier's four operations and its handle, the submission
threshold, and the buffer with its admission and terminal-failure bits. Private — a handle exposes none of it. -/
private structure BufferedWriterImpl (ε : Type) (α : Type) where
  /-- The carrier's four operations. -/
  stream : ConnectedStream ε α
  /-- The carrier's handle, owned by this writer. -/
  carrier : α
  /-- The buffered size at which a write submits the accumulated batch; `0` submits every nonempty write. -/
  threshold : Nat
  /-- The buffer, the admission bits, and the terminal stream failure. -/
  state : Std.Mutex (State ε)

/-- The operations behind a writer, kept in a private spec so the public type has no public eliminator: no
`cases` or `rec` can reach the carrier handle, the threshold or the buffer behind a handle, so the admission gate
cannot be bypassed by operating on the carrier through the writer. -/
private structure BufferedWriterSpec (ε : Type) (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : BufferedWriterImpl ε α → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → BufferedWriterImpl ε α

private def bufferedWriterSpecImpl (ε : Type) (α : Type) : BufferedWriterSpec ε α where
  ty := BufferedWriterImpl ε α
  ofImpl := id
  toImpl := id

private opaque bufferedWriterSpec (ε : Type) (α : Type) : BufferedWriterSpec ε α :=
  bufferedWriterSpecImpl ε α

/-- **A buffered writer over a `ConnectedStream`.**

A value of this type, not a record: the representation is the private spec above, so a holder can hand it to the
operations here but cannot construct one, read its fields, or pattern-match it. The carrier handle, the
threshold and the mutable buffer stay inside this module, and the admission gate cannot be stepped around by
reaching the carrier through the writer. `new` is the only producer.

Copying the value copies a name for the same writer, not a second writer: both names address one buffer and one
admission state. -/
def BufferedWriter (ε : Type) (α : Type) : Type := (bufferedWriterSpec ε α).ty

private def BufferedWriter.ofImpl {ε α : Type} (w : BufferedWriterImpl ε α) : BufferedWriter ε α :=
  (bufferedWriterSpec ε α).ofImpl w

private def BufferedWriter.toImpl {ε α : Type} (w : BufferedWriter ε α) : BufferedWriterImpl ε α :=
  (bufferedWriterSpec ε α).toImpl w

/-- The carrier's operations, for this file's own operations only. -/
private def BufferedWriter.stream {ε α : Type} (w : BufferedWriter ε α) : ConnectedStream ε α :=
  (BufferedWriter.toImpl w).stream

/-- The carrier's handle, for this file's own operations only. -/
private def BufferedWriter.carrier {ε α : Type} (w : BufferedWriter ε α) : α :=
  (BufferedWriter.toImpl w).carrier

/-- The submission threshold, for this file's own operations only. -/
private def BufferedWriter.threshold {ε α : Type} (w : BufferedWriter ε α) : Nat :=
  (BufferedWriter.toImpl w).threshold

/-- The buffer, the admission bits and the terminal failure, for this file's own operations only. -/
private def BufferedWriter.state {ε α : Type} (w : BufferedWriter ε α) : Std.Mutex (State ε) :=
  (BufferedWriter.toImpl w).state

namespace BufferedWriter

/-- An `IO` action on the writer's error channel. The task layer's own lift covers `EAsync IO.Error` only, so a
generic `ε` spells the lift out rather than carrying a second instance. -/
private def liftIO {ε α : Type} (act : IO α) : Task.EAsync ε α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

/-- Run a carrier action on the writer's channel, keeping the carrier's failure as `.stream`. -/
private def mapStream {ε β : Type} (a : Task.EAsync ε β) : Task.EAsync (WriterError ε) β :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (.stream e)) ctx') ctx⟩

/-- A failing computation's outcome as a value, so `close` can run its cleanup after a failed flush. -/
private def capture {ε α : Type} (a : Task.EAsync ε α) : Task.EAsync ε (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- A failing computation's outcome as a value on another error channel, for an operation that reports the
captured writer failure on its own channel. -/
private def captureValue {ε' ε α : Type} (a : Task.EAsync ε α) :
    Task.EAsync ε' (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- Store the carrier's stream failure as terminal. The first one is kept: once it is set the writer makes no
carrier call that could produce another. Run while the writer is admitted. -/
private def recordFailure (w : BufferedWriter ε α) (error : ε) : IO Unit :=
  w.state.atomically do
    let s ← get
    if s.failed.isSome then set s
    else set { s with failed := some error }

/-- The writer's finished bit and stored terminal failure, read while the writer is admitted. -/
private def closeState (w : BufferedWriter ε α) : IO (Bool × Option ε) :=
  w.state.atomically do
    let s ← get
    return (s.finished, s.failed)

/-- Run one carrier action, recording a `.stream` failure as terminal and re-throwing every failure unchanged. A
stream failure is not restored: the carrier may have accepted an unknown prefix, so the submitted bytes are
written off rather than guessed back into the buffer. -/
private def guardStream {β : Type} (w : BufferedWriter ε α) (a : Task.EAsync ε β) :
    Task.EAsync (WriterError ε) β := do
  match ← capture (mapStream a) with
  | .ok v => pure v
  | .error (.stream error) =>
      liftIO (w.recordFailure error)
      throw (.stream error)
  | .error e => throw e

/-- What the handle's lock answered to an operation that needs the whole writer. -/
private inductive Admission (ε : Type) where
  | admitted
  | closed
  | busy
  /-- The writer is terminal on a stored carrier failure; the operation must report it without carrier I/O. -/
  | failed (error : ε)

/-- Take the writer for one operation, or answer why not. The lock is held for this decision only; the
operation itself runs outside it, so a second operation is refused with `.busy` rather than parked on the lock.
A closed writer or one whose write side was finished is answered before a stored failure, so once a close has
completed the writer reports `.closed` rather than the terminal error that close itself reported. -/
private def admit (w : BufferedWriter ε α) : IO (Admission ε) :=
  w.state.atomically do
    let s ← get
    if s.closed || s.finished then return .closed
    else if s.busy then return .busy
    else
      match s.failed with
      | some error => return .failed error
      | none =>
          set { s with busy := true }
          return .admitted

/-- What the finish's admission answered. `admitted` carries the carrier's finish operation captured under the
lock, so the operation itself runs outside the lock. -/
private inductive FinishAdmission (ε α : Type) where
  /-- The writer's write side is already finished: an idempotent success with no carrier work. -/
  | done
  /-- The writer is closed; finish reports `.closed`. -/
  | closed
  /-- The carrier has no `finish?` field; finish reports `.unsupported` without touching the buffer. -/
  | unsupported
  /-- Another operation holds the writer; finish reports `.busy`. -/
  | busy
  /-- The writer is terminal on a stored carrier failure; finish reports it as `.stream`. -/
  | failed (error : ε)
  /-- The writer is admitted for finish and the carrier's finish operation is present. -/
  | admitted (finish : α → Task.EAsync ε Unit)

/-- Take the writer for a finish, or answer why not. The closed check precedes the capability check, so a
closed writer reports `.closed` even when the carrier offers no finish; an unsupported carrier is refused
before the buffer or carrier is touched; an already-finished writer succeeds without a second carrier call;
busy and stored terminal failure keep their existing meanings. -/
private def admitFinish (w : BufferedWriter ε α) : IO (FinishAdmission ε α) :=
  w.state.atomically do
    let s ← get
    if s.closed then return .closed
    else
      match w.stream.finish? with
      | none => return .unsupported
      | some finish =>
          if s.finished then return .done
          else if s.busy then return .busy
          else
            match s.failed with
            | some error => return .failed error
            | none =>
                set { s with busy := true }
                return .admitted finish

/-- What the close's admission answered. -/
private inductive CloseAdmission where
  /-- The writer was already closed: close is an idempotent success with no work. -/
  | done
  | busy
  | admitted

/-- Take the writer for a close. An already-closed writer answers `done` before the busy check, so a close
repeated after the first one finished is an idempotent success; a close that overlaps an in-flight operation is
still refused with `.busy`. -/
private def admitClose (w : BufferedWriter ε α) : IO CloseAdmission :=
  w.state.atomically do
    let s ← get
    if s.closed then return .done
    else if s.busy then return .busy
    else
      set { s with busy := true }
      return .admitted

/-- Give the writer back after an operation that did not close it. -/
private def release (w : BufferedWriter ε α) : IO Unit :=
  w.state.atomically do
    let s ← get
    set { s with busy := false }

/-- Mark the write side finished and free the writer's admission. Run only after the carrier's finish
succeeded. -/
private def markFinished (w : BufferedWriter ε α) : IO Unit :=
  w.state.atomically do
    let s ← get
    set { s with busy := false, finished := true }

/-- Finish a close: the writer is terminal and its lock is free. The closed bit is set on every close path,
including one that reports a carrier refusal, so the writer is never left looking open after its close ran. -/
private def finishClose (w : BufferedWriter ε α) : IO Unit :=
  w.state.atomically do
    let s ← get
    set { s with busy := false, closed := true }

/-- Buffer `bytes` and answer whether the accumulated batch has reached the threshold. An empty write buffers
nothing and never submits, so a zero threshold submits exactly the nonempty writes. -/
private def buffer (w : BufferedWriter ε α) (bytes : ByteArray) : IO Bool :=
  let threshold := w.threshold
  w.state.atomically do
    let s ← get
    if bytes.isEmpty then return false
    else
      let s := { s with chunks := s.chunks.push bytes, size := s.size + bytes.size }
      set s
      return s.size >= threshold

/-- Remove the buffered batch and flatten it into the one buffer a submission hands the carrier. Run with the
writer admitted, so nothing can be appended between the take and the submission. -/
private def takeBatch (w : BufferedWriter ε α) : IO ByteArray :=
  w.state.atomically do
    let s ← get
    set { s with chunks := #[], size := 0 }
    return s.chunks.foldl (fun acc chunk => acc ++ chunk) ByteArray.empty

/-- Put an unsent suffix back at the front of the buffer, where it keeps its place ahead of anything a later
write buffers. -/
private def restore (w : BufferedWriter ε α) (suffix : ByteArray) : IO Unit :=
  w.state.atomically do
    let s ← get
    if suffix.isEmpty then set s
    else set { s with chunks := #[suffix] ++ s.chunks, size := s.size + suffix.size }

/-- Submit `rest` to the carrier and report when nothing of it is left. Each carrier write is retried from the
accepted count, bounded by the bytes that were offered; a zero-byte acceptance puts the unsent suffix back in
the buffer and is returned, so the caller never reads success for a byte the carrier did not take. A carrier
stream failure is terminal instead: `rest` is not put back, because the carrier may have accepted an unknown
prefix, and the stored failure is returned. The recursion decreases with the remaining size, and a zero
acceptance stops it, so a carrier that never accepts cannot spin. -/
private def submit (w : BufferedWriter ε α) (rest : ByteArray) :
    Task.EAsync (WriterError ε) Unit := do
  if rest.isEmpty then
    pure ()
  else
    match ← capture (guardStream w (w.stream.write w.carrier rest)) with
    | .error e =>
        throw e
    | .ok accepted =>
        let step := min accepted rest.size
        if 0 < step then
          submit w (rest.extract step rest.size)
        else
          liftIO (w.restore rest)
          throw .noProgress
termination_by rest.size
decreasing_by
  rw [ByteArray.size_extract]
  simp only [Nat.min_self]
  have hle : step ≤ rest.size := Nat.min_le_right _ _
  omega

/-- Submit the whole buffer. Run with the writer admitted. -/
private def drain (w : BufferedWriter ε α) : Task.EAsync (WriterError ε) Unit := do
  w.submit (← liftIO w.takeBatch)

/-- **Open a buffered writer** over `stream`'s carrier handle, submitting the accumulated buffer once it holds
`threshold` bytes; `0` submits every nonempty write. The writer owns `carrier` from here: no other writer should
share it, because each writer tracks its own buffer and two would interleave their bytes.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new (stream : ConnectedStream ε α) (carrier : α) (threshold : Nat) : IO (BufferedWriter ε α) := do
  let state ← Std.Mutex.new ({} : State ε)
  return BufferedWriter.ofImpl ⟨stream, carrier, threshold, state⟩

/-- **Write into the buffer.** The bytes are appended and `bytes.size` is reported once they are buffered; when
the buffered total reaches the constructor's threshold, the whole accumulated batch is submitted as one carrier
write. A carrier `.stream` failure is terminal: the submitted batch is not put back, because the carrier may
have accepted an unknown prefix, and the stored error is reported by this call and by every later `write` or
`flush`. A zero-byte acceptance (`noProgress`) restores the exact unsent suffix and leaves the writer retryable,
so a failed buffered write's bytes can be submitted with `flush` rather than writing the same buffer again. A
closed writer, or one whose write side was finished by `finish`, is refused with `.closed` even when it also
stores a stream failure, an operation already in flight with `.busy`, and an open writer terminal on an
earlier stream failure with that stored `.stream`; none touches the buffer.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def write (w : BufferedWriter ε α) (bytes : ByteArray) : Task.EAsync (WriterError ε) Nat := do
  match ← liftIO (w.admit) with
  | .closed => throw .closed
  | .busy   => throw .busy
  | .failed error => throw (.stream error)
  | .admitted =>
      let atThreshold ← liftIO (w.buffer bytes)
      let result : Except (WriterError ε) Unit ←
        if atThreshold then capture (w.drain) else pure (.ok ())
      liftIO (w.release)
      match result with
      | .error e => throw e
      | .ok ()   => return bytes.size

/-- Map a writer-level failure onto the finish channel, keeping the carrier's typed error verbatim. -/
private def toFinishError {ε : Type} : WriterError ε → FinishError ε
  | .stream error => .stream error
  | .noProgress => .noProgress
  | .closed => .closed
  | .busy => .busy

/-- **Finish the write side.** A writer that is not yet finished drains its buffer through the bounded
submission loop, flushes the carrier and then invokes the carrier's `finish?` field, in that order, so the
finish orders after the accepted bytes and never calls `close`. A stream without `finish?` is refused with
`.unsupported` before any buffer or carrier work. A zero-byte drain acceptance restores the exact unsent
suffix and reports `.noProgress`; a carrier failure in the drain, the flush or the finish is stored terminal as
`.stream`. On success the writer is marked finished, and a repeated finish returns success without carrier
work. A closed writer reports `.closed`, an operation already in flight `.busy`, and an open writer terminal on
a stored stream failure its stored `.stream` without carrier calls.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def finish (w : BufferedWriter ε α) : Task.EAsync (FinishError ε) Unit := do
  match ← liftIO (w.admitFinish) with
  | .done => pure ()
  | .closed => throw .closed
  | .unsupported => throw .unsupported
  | .busy => throw .busy
  | .failed error => throw (.stream error)
  | .admitted carrierFinish =>
      let result : Except (WriterError ε) Unit ← captureValue (do
        w.drain
        guardStream w (w.stream.flush w.carrier)
        guardStream w (carrierFinish w.carrier))
      match result with
      | .ok () => liftIO (w.markFinished)
      | .error error =>
          liftIO (w.release)
          throw (toFinishError error)

/-- **Flush the buffer.** Submit every buffered byte, then flush the carrier; success means nothing is left in
the buffer and the carrier has pushed what it held. A carrier `.stream` failure is terminal and reported as
`.stream`; a zero-byte acceptance is reported as `.noProgress` with the exact unsent suffix restored. A closed
writer or one whose write side was finished reports `.closed`; an open writer already terminal on an earlier
stream failure reports that stored `.stream` without any carrier call.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def flush (w : BufferedWriter ε α) : Task.EAsync (WriterError ε) Unit := do
  match ← liftIO (w.admit) with
  | .closed => throw .closed
  | .busy   => throw .busy
  | .failed error => throw (.stream error)
  | .admitted =>
      let result ← capture (do
        w.drain
        guardStream w (w.stream.flush w.carrier))
      liftIO (w.release)
      match result with
      | .error e => throw e
      | .ok ()   => pure ()

/-- **Close the writer.** A writer that is not yet terminal submits its buffer, flushes the carrier and then
closes the carrier, in that order, so a close with an empty buffer still flushes and closes the carrier. The
later steps are attempted whatever the earlier ones did: only a buffer submission that failed skips the carrier
flush, and a carrier that refused the submission or the flush still gets its close, so it is released rather
than abandoned. A writer already terminal on a stored stream failure skips the submission and the carrier flush
entirely and closes the carrier once. A writer whose write side was finished by `finish` skips the submission
and the carrier flush as well — the write side is already finished and the buffer empty — and still closes the
carrier once. The reported failure is the carrier close's when it failed, and otherwise the first step's own
failure — the buffer submission's, the carrier flush's, or the stored stream failure when those steps were
skipped — so none is dropped by the cleanup; a submission's `.noProgress` is reported the same way. The writer
is marked closed after that attempt: later `write` and `flush` are refused with `.closed`, and a close repeated
after it finished succeeds without a second submission, carrier flush or carrier close.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def close (w : BufferedWriter ε α) : Task.EAsync (WriterError ε) Unit := do
  match ← liftIO (w.admitClose) with
  | .done   => pure ()
  | .busy   => throw .busy
  | .admitted =>
      let (finished, prior) ← liftIO (w.closeState)
      let pending : Option (WriterError ε) ←
        match prior with
        | some error => pure (some (.stream error))
        | none =>
            if finished then pure none
            else
              match ← capture (w.drain) with
              | .error e => pure (some e)
              | .ok () =>
                  match ← capture (guardStream w (w.stream.flush w.carrier)) with
                  | .error e => pure (some e)
                  | .ok ()   => pure none
      let carrier : Except (WriterError ε) Unit ←
        capture (guardStream w (w.stream.close w.carrier))
      liftIO (w.finishClose)
      match carrier with
      | .error e => throw e
      | .ok () =>
          match pending with
          | some e => throw e
          | none   => pure ()

end BufferedWriter

end LeanIn.Net

end
